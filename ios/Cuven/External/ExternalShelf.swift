import Foundation

extension Video {
    /// 外接影片库里的（用户自己加的 WebDAV / Emby / Jellyfin）
    var isExternal: Bool { ExternalPath.isExternal(path) }
    /// 在 AppModel.metas 里的键：片库自己的按文件名，外接的按路径
    var metaKey: String { isExternal ? path : name }
}

extension Series {
    var isExternal: Bool { ExternalPath.isExternal(path) }
    /// 在季菜单里排第几、和谁算同一季。片库自己的 0 是目录没写第几季（当第 1 季）；外接的 0 是特别篇，排在最后
    var seasonSlot: Int { isExternal && season == 0 ? .max : season ?? 0 }
}

/// 几台外接服务器的清单换成片库认得的样子（Video / Series / Meta），并进 AppModel。
/// 存在本机（external-shelf.json）：下次打开和片库自己的那份一起读，首页不会先少一截再补上
struct ExternalShelf: Codable, Equatable, Sendable {
    var videos: [Video] = []
    var series: [Series] = []
    /// 路径 → 资料。片库自己的按文件名记；外接的文件名可能重（几个文件夹里都叫 movie.mkv），一律按路径
    var metas: [String: Meta] = [:]
    var seriesMetas: [String: Meta] = [:]
    /// 没认出 TMDB 编号的电影有几份文件时：每一份 → 规格最高的那一份（卡片只放它，别的在详情页的版本里）。
    /// 认得出编号的不用记，片库本来就按编号归到一起
    var lead: [String: String] = [:]
    /// 是哪个 Cuven 账户的（ExternalStore.owner）：存在本机的那一份，换了人登录就不认
    var owner = ""

    static let file = "external-shelf.json"

    var isEmpty: Bool { videos.isEmpty && series.isEmpty }

    static func build(_ list: [(server: ExternalServer, catalog: ExternalCatalog)], book: ExternalBook, english: Bool) -> ExternalShelf {
        var out = ExternalShelf()
        for (server, catalog) in list {
            for m in catalog.movies {
                let meta = Self.meta(m, book: book, english: english)
                let files = m.files.map { f in
                    Video(name: f.name, path: ExternalPath.file(server.id, f.key), size: f.size, modified: f.modified, added: m.added ?? f.modified)
                }
                for v in files { out.metas[v.path] = meta }
                out.videos += files
                if (meta.id ?? 0) <= 0, files.count > 1 {
                    let best = files.dropFirst().reduce(files[0]) { AppModel.higherSpec($1, than: $0) ? $1 : $0 }
                    for v in files where v.path != best.path { out.lead[v.path] = best.path }
                }
            }
            for s in catalog.shows {
                let meta = Self.meta(s, book: book, english: english)
                for n in s.seasons where n.count > 0 {
                    let path = ExternalPath.season(server.id, s.key, n.number)
                    var one = Series(id: path, path: path, title: s.title, en: s.original, season: n.number,
                                     year: (n.year ?? s.year).map(String.init) ?? "", episodes: n.count, full: true, added: n.added ?? s.added ?? "")
                    // 界面按「第 N 季」认，英文界面再换（L10n.t）
                    one.seasonLabel = n.number == 0 ? "特别篇" : "第 \(n.number) 季"
                    one.tmdbId = meta.id
                    out.series.append(one)
                    out.seriesMetas[path] = meta
                }
            }
        }
        out.videos.sort { $0.addedKey > $1.addedKey }
        out.series.sort { ($0.added ?? "") > ($1.added ?? "") }
        return out
    }

    /// 片库自己已经有的季不再列一份：详情页的季菜单里会出现两个「第 1 季」。外接的集数更多才留着。
    /// 几台服务器都有同一季的，留集数多的那份（一样多留先加的服务器的）
    static func seasons(_ list: [Series], besides own: [Series]) -> [Series] {
        func key(_ s: Series) -> String? {
            guard let id = s.tmdbId, id > 0 else { return nil }
            // 片库自己的目录没写第几季时记的是 0，其实是第 1 季；外接的 0 是特别篇
            return "\(id)|\(s.isExternal ? s.season ?? 1 : max(1, s.season ?? 1))"
        }
        var best: [String: Int] = [:]
        for s in own { if let k = key(s) { best[k] = max(best[k] ?? 0, s.episodes ?? 0) } }
        var kept: [String: Int] = [:]
        for s in list {
            guard let k = key(s) else { continue }
            let n = s.episodes ?? 0
            if n > (best[k] ?? 0) { best[k] = n; kept[k] = kept[k] ?? 0 }
        }
        var taken = Set<String>()
        return list.filter { s in
            guard let k = key(s) else { return true }
            guard kept[k] != nil, (s.episodes ?? 0) == best[k] else { return false }
            return taken.insert(k).inserted
        }
    }

    // MARK: 资料

    static func meta(_ m: ExternalMovie, book: ExternalBook, english: Bool) -> Meta {
        let id = known(m.tmdb) ?? book.id(.movie, m.title, m.year)
        var own = Meta(id: id, title: m.title, en: m.original, year: m.year.map(String.init), poster: m.images?.poster,
                       backdrop: m.images?.backdrop, logo: m.images?.logo, overview: m.overview, rating: m.rating, type: "movie",
                       runtime: m.runtime, genres: ExternalGenre.chinese(m.genres))
        own.originalTitle = m.original
        own.director = m.director
        own.cast = people(m.people)
        return merge(own, id.flatMap { book.meta(.movie, $0, english: english) })
    }

    static func meta(_ s: ExternalShow, book: ExternalBook, english: Bool) -> Meta {
        let id = known(s.tmdb) ?? book.id(.tv, s.title, s.year)
        var own = Meta(id: id, title: s.title, en: s.original, year: s.year.map(String.init), poster: s.images?.poster,
                       backdrop: s.images?.backdrop, logo: s.images?.logo, overview: s.overview, rating: s.rating, type: "tv",
                       genres: ExternalGenre.chinese(s.genres))
        own.originalTitle = s.original
        own.cast = people(s.people)
        return merge(own, id.flatMap { book.meta(.tv, $0, english: english) })
    }

    /// 有的服务器没有编号时写 0：当没有，不然它们全都成了「同一部」
    static func known(_ id: Int?) -> Int? { id.flatMap { $0 > 0 ? $0 : nil } }

    private static func people(_ list: [ExternalPerson]?) -> [CastMember]? {
        guard let list, !list.isEmpty else { return nil }
        // 不给编号：编号是 TMDB 的，演员页拿它去问作品
        return list.map { CastMember(name: $0.name, character: $0.role, profilePath: $0.image) }
    }

    /// TMDB 有的用 TMDB 的（片名、简介跟着界面语言，和片库里别的一致），没有的拿服务器自己的补
    static func merge(_ own: Meta, _ found: Meta?) -> Meta {
        guard var m = found else { return own }
        func pick(_ a: String?, _ b: String?) -> String? { (a ?? "").isEmpty ? b : a }
        m.id = own.id ?? m.id
        m.title = pick(m.title, own.title)
        m.en = pick(m.en, own.en)
        m.originalTitle = pick(m.originalTitle, own.originalTitle)
        m.year = pick(m.year, own.year)
        m.poster = pick(m.poster, own.poster)
        m.backdrop = pick(m.backdrop, own.backdrop)
        m.logo = pick(m.logo, own.logo)
        m.overview = pick(m.overview, own.overview)
        m.director = pick(m.director, own.director)
        if (m.rating ?? 0) == 0 { m.rating = own.rating }
        if (m.runtime ?? 0) == 0 { m.runtime = own.runtime }
        if (m.genreNames ?? []).isEmpty { m.genreNames = own.genreNames }
        if (m.cast ?? []).isEmpty { m.cast = own.cast }
        return m
    }
}

/// 外接影片在 TMDB 上是哪一部、资料是什么：存在本机，不每次打开都重新问。
/// 有编号的只拿编号去问；WebDAV 上没写编号的，只拿整理过的片名和年份去认（不发文件名、路径、服务器地址）
struct ExternalBook: Codable, Equatable, Sendable {
    enum Kind: String, Sendable { case movie, tv }

    /// 「movie:27205」→ 资料；中文、英文各一份（同 MetaPair）
    var zh: [String: Meta] = [:]
    var en: [String: Meta] = [:]
    /// 「movie|盗梦空间|2010」→ 编号；0 = 问过、认不出
    var named: [String: Int] = [:]
    /// 认不出的名字、确定没有的编号是什么时候问的
    var missed: [String: Double] = [:]

    static let file = "external-book.json"
    /// 认不出的过这么久再问一次
    private static let again: Double = 14 * 86_400

    static func key(_ k: Kind, _ id: Int) -> String { "\(k.rawValue):\(id)" }
    static func key(_ k: Kind, _ title: String, _ year: Int?) -> String { "\(k.rawValue)|\(title.lowercased())|\(year ?? 0)" }

    func id(_ k: Kind, _ title: String, _ year: Int?) -> Int? {
        guard let n = named[Self.key(k, title, year)], n > 0 else { return nil }
        return n
    }

    func meta(_ k: Kind, _ id: Int, english: Bool) -> Meta? {
        let key = Self.key(k, id)
        return english ? (en[key] ?? zh[key]) : (zh[key] ?? en[key])
    }

    /// 这个编号还没有这种语言的资料（问过、确定没有的过两周再问）
    func wants(_ k: Kind, _ id: Int, english: Bool, now: Double) -> Bool {
        let key = Self.key(k, id)
        return (english ? en[key] : zh[key]) == nil && now - (missed[key] ?? 0) > Self.again
    }

    mutating func miss(_ k: Kind, _ id: Int, now: Double) { missed[Self.key(k, id)] = now }

    /// 还没问过名字的（问过、认不出的过两周再问）
    func wantsName(_ k: Kind, _ title: String, _ year: Int?, now: Double) -> Bool {
        let key = Self.key(k, title, year)
        guard let n = named[key] else { return true }
        return n == 0 && now - (missed[key] ?? 0) > Self.again
    }

    mutating func put(_ m: Meta, _ k: Kind, _ id: Int) {
        if m.isEnglish { en[Self.key(k, id)] = m } else { zh[Self.key(k, id)] = m }
    }

    mutating func name(_ k: Kind, _ title: String, _ year: Int?, is id: Int?, now: Double) {
        let key = Self.key(k, title, year)
        named[key] = id ?? 0
        missed[key] = id == nil ? now : nil
    }

    /// 只留还用得着的（删掉的服务器、换过的库不留一堆）
    mutating func keep(ids: Set<String>, names: Set<String>) {
        zh = zh.filter { ids.contains($0.key) }
        en = en.filter { ids.contains($0.key) }
        named = named.filter { names.contains($0.key) }
        missed = missed.filter { names.contains($0.key) || ids.contains($0.key) }
    }

    /// 拿片名去问时写成的「文件名」：片库的接口按文件名认，年份放括号里最认得准
    static func query(_ k: Kind, _ title: String, _ year: Int?) -> String {
        let clean = title.replacingOccurrences(of: "[\\[\\]{}【】/\\\\]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        let y = year.map { " (\($0))" } ?? ""
        return k == .movie ? "\(clean)\(y).mkv" : "\(clean)\(y) - S01E01.mkv"
    }
}

/// 类型名：片库一律用 TMDB 的中文名当键（归类、查找），显示时再换。Emby / Jellyfin 给的跟着服务器的语言走，常见的是英文
enum ExternalGenre {
    private static let table: [String: String] = [
        "action": "动作", "adventure": "冒险", "animation": "动画", "anime": "动画", "comedy": "喜剧", "crime": "犯罪",
        "documentary": "纪录", "drama": "剧情", "family": "家庭", "children": "儿童", "kids": "儿童", "fantasy": "奇幻",
        "history": "历史", "horror": "恐怖", "music": "音乐", "musical": "音乐", "mystery": "悬疑", "romance": "爱情",
        "science fiction": "科幻", "sci-fi": "科幻", "tv movie": "电视电影", "thriller": "惊悚", "suspense": "惊悚", "war": "战争",
        "western": "西部", "action & adventure": "动作冒险", "news": "新闻", "reality": "真人秀", "sci-fi & fantasy": "科幻奇幻",
        "soap": "肥皂剧", "talk": "脱口秀", "talk show": "脱口秀", "war & politics": "战争政治",
        "纪录片": "纪录", "传记": "历史", "科学幻想": "科幻", "记录": "纪录",
    ]

    static func chinese(_ list: [String]?) -> [String]? {
        guard let list, !list.isEmpty else { return nil }
        var seen = Set<String>()
        return list.map { table[$0.lowercased()] ?? $0 }.filter { seen.insert($0).inserted }
    }
}
