import Foundation

// MARK: - 分享出去的链接（用户要求「分享仅让对方打开相同的详情页就可以了」）
//
// cuven://movie/<TMDB 编号>?p=<路径编号>：对方装了 Cuven max（Info.plist 里登记了 cuven 这个前缀），
// 隔空投送过来一点就打开 App、切到主页、推进同一部的详情页（RootView 的 onOpenURL → AppModel.openLink → HomeView）。
// 先按 TMDB 编号在对方的片库里找（同一部片的不同文件也对得上），找不到再按路径编号（同一个片库）；
// 片库还没载入就先记着，载入了再找；都找不到就说一声「没有找到这部影片」。
// 链接里没有签名地址、片库路径（路径编号是路径的散列，倒推不出路径）

enum DeepLink {
    static let scheme = "cuven"

    struct Target: Equatable {
        var tmdbID: Int?
        var pathID: String?
        /// 剧集（cuven://series/…：小组件里继续观看的剧）
        var series = false
    }

    static func movie(path: String, tmdbID: Int?) -> URL {
        movie(pathID: PrecacheFiles.id(for: path), tmdbID: tmdbID)
    }

    /// 手上只有路径编号的（预先缓存那条通知）
    static func movie(pathID: String, tmdbID: Int? = nil) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "movie"
        c.path = "/" + String(tmdbID ?? 0)
        c.queryItems = [URLQueryItem(name: "p", value: pathID)]
        return c.url ?? URL(string: "cuven://movie/0")!
    }

    /// 剧集：只带路径编号（小组件里点继续观看的剧，打开这部剧的详情页）
    static func series(path: String) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "series"
        c.path = "/0"
        c.queryItems = [URLQueryItem(name: "p", value: PrecacheFiles.id(for: path))]
        return c.url ?? URL(string: "cuven://series/0")!
    }

    static func parse(_ url: URL) -> Target? {
        let host = url.host?.lowercased()
        guard url.scheme?.lowercased() == scheme, host == "movie" || host == "series" else { return nil }
        let id = Int(url.lastPathComponent).flatMap { $0 > 0 ? $0 : nil }
        let p = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "p" }?.value
        guard id != nil || !(p ?? "").isEmpty else { return nil }
        return Target(tmdbID: id, pathID: p, series: host == "series")
    }

    // MARK: 点了通知去哪儿

    /// 本机通知的 userInfo 里写去处的那一格（一条链接）。没有这一格的（旧版发的、签名到期那条）点了只打开 App
    static let noticeKey = "link"

    /// 通知、快捷指令里除了片子的链接，还有这几种去处（RootView.openNotice）
    enum Destination: Equatable {
        /// 就绪的、新上架的那一部（那一季）。发通知时片库多半还没刷新到它，手上只有 TMDB 编号；
        /// 片名、年份、海报也带着：片库里一时找不到，就先开它的申请页
        case title(CatalogTitle)
        /// 「请求」：没能添加的、等片源的、几部合成一条的
        case requests
        /// 主页：几部新片合成一条的
        case home
        /// 接着放「继续观看」的头一部：快捷指令来的（CuvenIntents），别处来的链接不认（RootView.openLink 只认片子的）
        case resume
        /// App 里的搜索：系统搜索里点了「在 App 中搜索」，带着搜的字
        case search(String)
    }

    static func url(_ d: Destination) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        switch d {
        case .title(let t):
            c.host = "title"
            c.path = "/\(t.kind.rawValue)/\(t.id)"
            c.queryItems = [URLQueryItem(name: "n", value: t.title), URLQueryItem(name: "y", value: t.year), URLQueryItem(name: "s", value: String(t.season))]
                + (t.poster.map { [URLQueryItem(name: "i", value: $0)] } ?? [])
        case .requests:
            c.host = "requests"
        case .home:
            c.host = "home"
        case .resume:
            c.host = "resume"
        case .search(let q):
            c.host = "search"
            c.queryItems = [URLQueryItem(name: "q", value: q)]
        }
        return c.url ?? URL(string: "cuven://home")!
    }

    /// 不是上面几种的（片子的链接）回 nil：照平常的链接打开
    static func destination(of url: URL) -> Destination? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        switch url.host?.lowercased() {
        case "requests": return .requests
        case "home": return .home
        case "resume": return .resume
        case "search": return .search(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? "")
        case "title":
            let parts = url.pathComponents.filter { $0 != "/" }
            guard parts.count == 2, let kind = CatalogTitle.Kind(rawValue: parts[0]), let id = Int(parts[1]), id > 0 else { return nil }
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { q.first { $0.name == name }?.value }
            return .title(CatalogTitle(kind: kind, id: id, title: value("n") ?? "", year: value("y") ?? "",
                                       poster: value("i"), season: value("s").flatMap { Int($0) } ?? 0))
        default: return nil
        }
    }
}
