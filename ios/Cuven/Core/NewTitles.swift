import Foundation
import UserNotifications

// MARK: - 新片上架通知（「我的 › 观看」里的开关「新片和新剧集通知」，剧集更新见 NewEpisodes）
//
// 以前打开这个开关只问了系统的通知权限，之后什么都不会发。现在片库里多了新的电影、新的一季剧集，就合成一条本机通知（不经服务器）。
// · 什么时候看：App 打开、片库载入完；App 不在前台时跟着请求添加的后台刷新（RequestStore.handleBackgroundRefresh），至少隔 3 小时
// · 什么算新：片库里没见过的编号（电影按 TMDB 编号，剧集按编号和季），而且是最近两周进来的。换成更好的版本、挪了文件夹，编号不变，
//   不会再提醒；老片子改认成别的编号，入库时间是老的，也不提醒
// · 第一次只记下片库里有什么，不发。开关关着也照记：打开以后只说打开以后来的
// · 自己请求的那几部另有「已就绪」的通知（RequestNotice），这里不再说一遍
enum NewTitles {
    static let key = "cuven_notify_new_titles"
    /// 只看最近两周进来的
    static let window: TimeInterval = 14 * 86_400
    /// 在后台至少隔多久看一次（请求在进行时系统一刻钟就可能叫醒一次，不用每次都把片库下载一遍）
    private static let gap: TimeInterval = 3 * 3_600

    static var wanted: Bool { UserDefaults.standard.bool(forKey: key) }

    /// 有人打开开关时（「我的」里那一行、分集最后那张卡）：系统还没问过就弹系统的询问，问过了只看结果。
    /// 回系统里是不是关着的：拒绝过的只能到「设置」里开
    @MainActor
    static func ask() async -> Bool {
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        }
        return await blocked()
    }

    @MainActor
    static func blocked() async -> Bool { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied }

    /// 片库里的一部电影，或者一季剧集
    struct Item: Sendable {
        /// movie / tv
        var src: String
        /// TMDB 编号
        var id: Int
        /// 哪一季（电影 0）
        var season: Int
        var title: String
        /// 入库时间
        var added: String

        var key: String { RequestStatus.key(src: src, id: id, season: season) }
        /// 通知里怎么叫它
        var name: String { src == "tv" ? L("《\(title)》第 \(season) 季") : L("《\(title)》") }
    }

    /// 哪几个是新的：没见过、最近两周进来的，最新的在前；同一部有几个文件只算一次
    static func fresh(_ items: [Item], seen: Set<String>, now: Date = Date()) -> [Item] {
        var have = seen
        let since = now.addingTimeInterval(-window)
        var out: [(item: Item, at: Date)] = []
        for i in items {
            guard have.insert(i.key).inserted, let at = Relative.date(i.added), at > since else { continue }
            out.append((i, at))
        }
        out.sort { $0.at > $1.at }
        return out.map(\.item)
    }

    /// 通知里的那一句：最多写三部的名字，再多写「等影片」，不写一共几部（App 里哪里都不写数）
    static func text(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return L("\(names[0])已上架，现在可以观看。")
        case 2: return L("\(names[0])、\(names[1])已上架，现在可以观看。")
        case 3: return L("\(names[0])、\(names[1])、\(names[2])已上架，现在可以观看。")
        default: return L("\(names[0])、\(names[1])、\(names[2])等影片已上架，现在可以观看。")
        }
    }

    // MARK: 看一眼

    /// App 里片库载入完时（AppModel 载入完片库资料、剧集时调）。还有文件名在问资料就等问齐了再看：不然一次来的几部要分两条说
    @MainActor
    static func check(_ model: AppModel) {
        guard !DemoData.enabled, model.libraryComplete else { return }
        var items: [Item] = []
        // 只说片库自己的：用户自己往服务器里放了什么，不用通知他
        for v in model.movies where !v.isExternal {
            guard let id = model.meta(v)?.id else { continue }
            items.append(Item(src: "movie", id: id, season: 0, title: model.title(v), added: v.addedKey))
        }
        for s in model.ownSeries {
            guard let id = s.tmdbId ?? model.seriesMetas[s.path]?.id, !NewEpisodes.shared.opened(id, season: s.season ?? 1) else { continue }
            items.append(Item(src: "tv", id: id, season: s.season ?? 1, title: s.displayTitle(model.seriesMetas[s.path]), added: s.added ?? ""))
        }
        settle(items)
    }

    /// 后台刷新叫醒时：自己取一遍片库，只问最近进来的那几部的资料。没打开过 App（还没记过片库里有什么）、离上次看不到 3 小时就不看
    @MainActor
    static func checkInBackground() async {
        await ExternalCloud.shared.checkInBackground()
        if wanted { await ExternalStore.shared.peek() }
        guard !DemoData.enabled, wanted, let last = load(), Date().timeIntervalSince1970 - last.at >= gap else { return }
        let since = Date().addingTimeInterval(-window)
        var items: [Item] = []
        if let list = try? await APIClient.shared.tvList() {
            // 和 AppModel.refreshSeries 收下的一样：认得出是哪部剧、至少有一集
            let known = list.filter { $0.tmdbMiss != true && ($0.episodes ?? 0) > 0 }
            // 追着的剧多了一集（NewEpisodes）
            await NewEpisodes.shared.library(known, ExternalStore.shared.model)
            for s in known {
                guard let id = s.tmdbId, !NewEpisodes.shared.opened(id, season: s.season ?? 1) else { continue }
                items.append(Item(src: "tv", id: id, season: s.season ?? 1, title: s.displayTitle(nil), added: s.added ?? ""))
            }
        }
        if let lib = try? await APIClient.shared.library() {
            let videos = lib.videos.filter { FileName.isVideo($0.name) && (Relative.date($0.addedKey) ?? .distantPast) > since }
            let recent = Array(videos.sorted { $0.addedKey > $1.addedKey }.prefix(80))
            let metas: [String: Meta?] = (try? await APIClient.shared.metaBatch(recent.map(\.name), lang: ContentLanguage.current)) ?? [:]
            for v in recent {
                // 和片库里显示的一样：认得出、有海报、不是剧集（AppModel.derive）
                guard let m = metas[v.name] ?? nil, m.hasArt, m.type != "tv", let id = m.id else { continue }
                items.append(Item(src: "movie", id: id, season: 0, title: m.displayTitle ?? FileName.title(v.name), added: v.addedKey))
            }
        }
        if !items.isEmpty { settle(items) }
    }

    /// 记下见过的，开着开关就把新的合成一条发出去。先记后发：记不下来就不发，免得下次又说一遍
    @MainActor
    private static func settle(_ items: [Item]) {
        let last = load()
        // App 一打开，片库常常比「我的请求」先取到：那时用上次记下的
        let asked = RequestStore.shared.mine
        let mine = asked.isEmpty ? (last?.mine ?? []) : toldElsewhere(asked)
        let keys = last?.keys ?? []
        let new = last == nil ? [] : fresh(items, seen: keys.union(mine))
        let all = keys.union(items.map(\.key))
        guard save(Seen(keys: all, at: Date().timeIntervalSince1970, mine: mine)), wanted, !new.isEmpty else { return }
        post(text(new.map(\.name)), of: new)
    }

    /// 用户自己的服务器上新加入的（云端看到的，ExternalCloud）：开关、写法和片库的一样。
    /// 三部以内一部一条，多的只说哪台服务器有新的
    @MainActor
    static func arrived(on server: String, _ list: [CloudNews]) {
        let since = Date().addingTimeInterval(-window)
        var last = load(), have = last?.keys ?? [], items: [Item] = [], told = Set<String>()
        for n in list {
            guard let at = n.added, CloudClock.date(at) > since else { continue }
            let id = n.tmdb ?? 0, movie = n.kind == "movie"
            // 剧只知道是哪一部，不知道是哪一季：和片库的分开记
            let key = RequestStatus.key(src: movie ? "movie" : "tv", id: id, season: movie ? 0 : -1)
            // 片库里有的、另一台服务器上刚说过的
            if id > 0 { guard have.insert(key).inserted else { continue }; told.insert(key) }
            items.append(Item(src: movie ? "movie" : "tv", id: id, season: 0, title: n.title, added: ""))
        }
        // 片库还没记过有什么时不新开一份：不然它下一次会把整个片库当成新的
        if last != nil, !told.isEmpty { last?.keys.formUnion(told); _ = last.map(save) }
        guard wanted, !items.isEmpty else { return }
        guard items.count <= 3 else { return post(L("\(server)有新的影片"), of: []) }
        for i in items { post(text([L("《\(i.title)》")]), of: i.id > 0 ? [i] : []) }
    }

    /// 自己的请求里，到了会由「已就绪」的通知说的那几部：在跑的、已经好了的、等片源的。
    /// 没能添加、取消了的不会再有那条通知，哪天片库里自己有了，照样算新片
    private static func toldElsewhere(_ list: [RequestStatus]) -> Set<String> {
        Set(list.filter { $0.state == .active || $0.state == .done || $0.hintCode == "nores" }.map(\.key))
    }

    /// 问到了我的请求（RequestStore）：记下来，下次打开 App 用。还没记过片库里有什么时不记：不然下一次会把整个片库当成新的
    @MainActor
    static func requested(_ list: [RequestStatus]) {
        let mine = toldElsewhere(list)
        guard mine != noted, var s = load() else { return }
        noted = mine
        guard s.mine != mine else { return }
        s.mine = mine
        _ = save(s)
    }
    /// 这一次打开 App 记到哪儿了：进度一直在变、请求没多没少的，不用每次都翻文件
    @MainActor private static var noted: Set<String>?

    /// 片库里有这一季：由这里说，或者说过了（用户自己服务器上又有了，NewEpisodes 不再说一遍）
    @MainActor
    static func knows(_ id: Int, season: Int) -> Bool { load()?.keys.contains(RequestStatus.key(src: "tv", id: id, season: season)) == true }

    /// 和请求添加、预先缓存的通知一个样子
    private static func post(_ body: String, of new: [Item]) {
        let c = UNMutableNotificationContent()
        c.title = L("新片上架")
        c.body = body
        c.sound = .default
        c.threadIdentifier = "new-titles"
        c.userInfo = [DeepLink.noticeKey: DeepLink.url(opens(new)).absoluteString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "new-titles-\(UUID().uuidString.prefix(6))", content: c, trigger: nil))
    }

    /// 点了去哪儿：只说了一部的打开那一部；几部的去主页，新来的都排在那儿
    static func opens(_ new: [Item]) -> DeepLink.Destination {
        guard new.count == 1, let i = new.first else { return .home }
        return .title(CatalogTitle(kind: i.src == "tv" ? .tv : .movie, id: i.id, title: i.title, year: "", poster: nil, season: i.season))
    }

    // MARK: 见过哪些

    /// 只增不减：片库一时少列了一截、过后又回来，不会当成新的
    private struct Seen: Codable {
        var keys: Set<String>
        /// 上次看的时候
        var at: Double
        /// 上次问到的、会由「已就绪」说的那几部请求
        var mine: Set<String>
    }

    /// 和片库清单放在一起；「清除缓存」清掉了就从头记（那一次不发）
    private static var file: URL { DiskCache.dir.appendingPathComponent("new-titles.json") }

    private static func load() -> Seen? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Seen.self, from: data)
    }

    /// 马上写进去（不走 DiskCache 的写盘队列）：后台刷新一结束 App 就可能被挂起，还没写的那一笔就丢了
    private static func save(_ s: Seen) -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        return (try? data.write(to: file, options: .atomic)) != nil
    }
}
