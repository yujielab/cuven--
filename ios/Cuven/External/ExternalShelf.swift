import Foundation

extension Video {
    /// 外接影片库里的（用户自己加的 WebDAV / Emby / Jellyfin）
    var isExternal: Bool { ExternalPath.isExternal(path) }
    /// 在 AppModel.metas 里的键：片库自己的按文件名，外接的按路径
    var metaKey: String { isExternal ? path : name }
}

extension Meta {
    /// 自己拍的、音乐视频（ExternalMovie.clip）：不是电影，不进影片库
    static let clip = "clip"
    var isClip: Bool { type == Self.clip }
}

extension Series {
    var isExternal: Bool { ExternalPath.isExternal(path) }
    /// 媒体服务器上还没点开过的剧：不知道有哪几季，先拿整部剧当一张卡。点开问到了，换成要看的那一季
    var isWhole: Bool { season == nil && isExternal }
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
    /// 没认出 TMDB 编号的电影有几份文件时（几台服务器上同名、同年的也算同一部）：每一份 → 规格最高的那一份
    /// （卡片只放它，别的在详情页的版本里）。认得出编号的不用记，片库本来就按编号归到一起
    var lead: [String: String] = [:]
    /// 是哪个 Cuven 账户的（ExternalStore.owner）：存在本机的那一份，换了人登录就不认
    var owner = ""

    static let file = "external-shelf.json"

    var isEmpty: Bool { videos.isEmpty && series.isEmpty }

    /// films、shows：片库里已经有资料的。没有编号的，和其中哪一部同名同年就当成那一部
    static func build(_ list: [(server: ExternalServer, catalog: ExternalCatalog)], book: ExternalBook, english: Bool,
                      films: [String: Meta] = [:], shows: [String: Meta] = [:]) -> ExternalShelf {
        var out = ExternalShelf(), alike: [String: [Video]] = [:]
        let same = ExternalSame(list.map { ($0.server.kind.isMediaServer, $0.catalog) }, book, films, shows)
        for (server, catalog) in list {
            for m in catalog.movies {
                // 自己拍的、音乐视频：记着放得出来、看到哪儿了就行，不和同名的电影认成一部
                if m.clip == true {
                    var one = Meta(title: m.title, year: m.year.map(String.init), poster: m.images?.poster, backdrop: m.images?.backdrop ?? m.images?.poster, type: Meta.clip, runtime: m.runtime)
                    one.overview = m.overview
                    for f in m.files {
                        let v = Video(name: f.name, path: ExternalPath.file(server.id, f.key), size: f.size, modified: f.modified, added: m.added ?? f.modified)
                        out.metas[v.path] = one
                        out.videos.append(v)
                    }
                    continue
                }
                let named = known(m.tmdb) == nil ? book.id(.movie, m.title, m.year) : nil
                let id = known(m.tmdb) ?? (server.kind.isMediaServer ? nil : named) ?? same.id(.movie, m.title, m.original, m.year)
                var meta = Self.meta(m, id: id, book: book, english: english, on: server.id)
                if id == nil, let named { meta = Self.art(meta, book.meta(.movie, named, english: english)) }
                let files = m.files.map { f in
                    Video(name: f.name, path: ExternalPath.file(server.id, f.key), size: book.size(f, server.id), modified: f.modified, added: m.added ?? f.modified)
                }
                for v in files { out.metas[v.path] = meta }
                out.videos += files
                if id == nil { alike[m.year.map { "\(TitleText.bare(m.title))|\($0)" } ?? "\(server.id)/\(m.key)", default: []] += files }
            }
            // 同名不同年的两部（「射雕英雄传」1983、2003）：没认出来的按剧名归一张卡，同一季只列一份。名字上带着年份，才两部都看得到
            let twins = server.kind.isMediaServer ? [:] : Dictionary(grouping: catalog.shows.filter { $0.year != nil }) { TitleText.bare($0.title) }.filter { Set($0.value.map(\.year)).count > 1 }
            for s in catalog.shows {
                let named = known(s.tmdb) == nil ? book.id(.tv, s.title, s.year) : nil
                let id = known(s.tmdb) ?? (server.kind.isMediaServer ? nil : named) ?? same.id(.tv, s.title, s.original, s.year)
                var meta = Self.meta(s, id: id, book: book, english: english, on: server.id)
                if id == nil, let named { meta = Self.art(meta, book.meta(.tv, named, english: english)) }
                let title = id == nil && twins[TitleText.bare(s.title)] != nil ? s.year.map { "\(s.title) (\($0))" } ?? s.title : s.title
                if title != s.title { meta.title = title }
                let seasons = s.seasons.filter { $0.count > 0 }
                for n in seasons {
                    let path = ExternalPath.season(server.id, s.key, n.number)
                    var one = Series(id: path, path: path, title: title, en: s.original, season: n.number,
                                     year: (n.year ?? s.year).map(String.init) ?? "", episodes: n.count, full: true, added: n.added ?? s.added ?? "")
                    // 界面按「第 N 季」认，英文界面再换（L10n.t）
                    one.seasonLabel = n.number == 0 ? "特别篇" : "第 \(n.number) 季"
                    one.tmdbId = meta.id
                    out.series.append(one)
                    out.seriesMetas[path] = meta
                }
                if seasons.isEmpty, server.kind.isMediaServer {
                    let path = ExternalPath.show(server.id, s.key)
                    var one = Series(id: path, path: path, title: s.title, en: s.original, season: 0, year: s.year.map(String.init) ?? "",
                                     episodes: 0, full: true, added: s.added ?? "")
                    one.season = nil; one.seasonLabel = nil; one.episodes = nil; one.total = nil
                    one.tmdbId = meta.id
                    out.series.append(one)
                    out.seriesMetas[path] = meta
                }
            }
        }
        for files in alike.values where files.count > 1 {
            let best = files.dropFirst().reduce(files[0]) { AppModel.higherSpec($1, than: $0) ? $1 : $0 }
            for v in files where v.path != best.path { out.lead[v.path] = best.path }
        }
        out.videos.sort { $0.addedKey > $1.addedKey }
        out.series.sort { ($0.added ?? "") > ($1.added ?? "") }
        return out
    }

    /// 片库自己已经有的季不再列一份：外接的集数更多才留着。几台服务器都有同一季的，留集数多的那份（一样多留先加的服务器的）。
    /// 没列的那几份在详情页的季菜单里还能换过去（AppModel.sources）
    static func seasons(_ list: [Series], besides own: [Series]) -> [Series] {
        func key(_ s: Series) -> String? {
            guard let id = s.tmdbId, id > 0, !s.isWhole else { return nil }
            // 片库自己的目录没写第几季时记的是 0，其实是第 1 季；外接的 0 是特别篇
            return "\(id)|\(s.isExternal ? s.season ?? 1 : max(1, s.season ?? 1))"
        }
        // 整部剧当一张卡的：这部剧的季别处已经有了就不用它；几台都有的只留一张
        let there = Set((own + list.filter { !$0.isWhole }).compactMap { s in s.tmdbId.flatMap { $0 > 0 ? $0 : nil } })
        var whole = Set<Int>()
        let list = list.filter { s in
            guard s.isWhole, let id = s.tmdbId, id > 0 else { return true }
            return !there.contains(id) && whole.insert(id).inserted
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

    static func meta(_ m: ExternalMovie, id: Int?, book: ExternalBook, english: Bool, on server: String? = nil) -> Meta {
        var own = Meta(id: id, title: m.title, en: m.original, year: m.year.map(String.init), poster: m.images?.poster,
                       backdrop: m.images?.backdrop, logo: m.images?.logo, overview: m.overview, rating: m.rating, type: "movie",
                       runtime: m.runtime, genres: ExternalGenre.chinese(m.genres))
        own.originalTitle = m.original
        own.director = m.director
        own.cast = people(m.people, server)
        own.stills = m.images?.stills?.map { Still(url: $0) }
        return merge(own, id.flatMap { book.meta(.movie, $0, english: english) })
    }

    static func meta(_ s: ExternalShow, id: Int?, book: ExternalBook, english: Bool, on server: String? = nil) -> Meta {
        var own = Meta(id: id, title: s.title, en: s.original, year: s.year.map(String.init), poster: s.images?.poster,
                       backdrop: s.images?.backdrop, logo: s.images?.logo, overview: s.overview, rating: s.rating, type: "tv",
                       genres: ExternalGenre.chinese(s.genres))
        own.originalTitle = s.original
        own.cast = people(s.people, server)
        own.stills = s.images?.stills?.map { Still(url: $0) }
        return merge(own, id.flatMap { book.meta(.tv, $0, english: english) })
    }

    /// 有的服务器没有编号时写 0：当没有，不然它们全都成了「同一部」
    static func known(_ id: Int?) -> Int? { id.flatMap { $0 > 0 ? $0 : nil } }

    private static func people(_ list: [ExternalPerson]?, _ server: String?) -> [CastMember]? {
        guard let list, !list.isEmpty else { return nil }
        // 不给编号：编号是 TMDB 的，演员页拿它去问作品。在那台服务器上的编号另外记着
        return list.map { p in CastMember(name: p.name, character: p.role, profilePath: p.image, place: p.id.flatMap { i in server.map { ExternalPath.file($0, "person/" + i) } }) }
    }

    /// 媒体服务器没写编号、靠片名认出来的（用户 2026-12-23「如果emby不提供改用Cuven Max Cloud提供」「Cuven Max Cloud仅补封面和海报logo」）：
    /// 服务器没给的封面、字标用认出来的那一部的；片名、简介、是不是片库里的哪一部都不看它，认错了也只是一张图
    static func art(_ own: Meta, _ found: Meta?) -> Meta {
        guard let f = found else { return own }
        var m = own
        m.poster = pick(own.poster, f.poster)
        m.backdrop = pick(own.backdrop, f.backdrop)
        m.logo = pick(own.logo, f.logo)
        m.posterClean = f.posterClean
        m.backdropClean = f.backdropClean
        m.logoChecked = f.logoChecked
        return m
    }

    private static func pick(_ a: String?, _ b: String?) -> String? { (a ?? "").isEmpty ? b : a }

    /// TMDB 有的用 TMDB 的（片名、简介跟着界面语言，和片库里别的一致），没有的拿服务器自己的补
    static func merge(_ own: Meta, _ found: Meta?) -> Meta {
        guard var m = found else { return own }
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
        if (m.stills ?? []).isEmpty { m.stills = own.stills }
        return m
    }
}

/// 没有编号的那几部是不是别处已经认得出的：同一种、同名（中文名、原名都算）、同一年（差一年也算）。
/// 名字和年份都一样、编号却有两个的，分不清，不认
struct ExternalSame {
    private var ids: [String: Int] = [:]
    private let isNeeded: Bool

    /// media：媒体服务器（Emby、Jellyfin）。那上面靠片名认出来的只补画面，不算有编号
    init(_ list: [(media: Bool, catalog: ExternalCatalog)], _ book: ExternalBook, _ films: [String: Meta], _ shows: [String: Meta]) {
        // 都有编号的（多半是这样）：不用算
        isNeeded = list.contains { media, c in
            c.movies.contains { $0.clip != true && ExternalShelf.known($0.tmdb) == nil && (media || book.id(.movie, $0.title, $0.year) == nil) }
                || c.shows.contains { ExternalShelf.known($0.tmdb) == nil && (media || book.id(.tv, $0.title, $0.year) == nil) }
        }
        guard isNeeded else { return }
        for (_, c) in list {
            for m in c.movies { add(.movie, [m.title, m.original], m.year, ExternalShelf.known(m.tmdb)) }
            for t in c.shows { add(.tv, [t.title, t.original], t.year, ExternalShelf.known(t.tmdb)) }
        }
        for m in films.values where m.type != "tv" { add(.movie, [m.title, m.en, m.originalTitle], m.year.flatMap { Int($0.prefix(4)) }, ExternalShelf.known(m.id)) }
        for m in shows.values { add(.tv, [m.title, m.en, m.originalTitle], m.year.flatMap { Int($0.prefix(4)) }, ExternalShelf.known(m.id)) }
    }

    private static func key(_ k: ExternalBook.Kind, _ name: String, _ year: Int) -> String { "\(k.rawValue)|\(name)|\(year)" }

    private mutating func add(_ k: ExternalBook.Kind, _ names: [String?], _ year: Int?, _ id: Int?) {
        guard let id, let year else { return }
        for n in Set(names.compactMap { $0.map(TitleText.bare) }) where !n.isEmpty {
            let key = Self.key(k, n, year)
            ids[key] = ids[key].map { $0 == id ? id : 0 } ?? id
        }
    }

    func id(_ k: ExternalBook.Kind, _ title: String, _ original: String?, _ year: Int?) -> Int? {
        guard isNeeded, let year else { return nil }
        let names = [title, original].compactMap { $0.map(TitleText.bare) }.filter { !$0.isEmpty }
        for y in [year, year - 1, year + 1] {
            for n in names { if let id = ids[Self.key(k, n, y)], id > 0 { return id } }
        }
        return nil
    }
}

/// 外接影片在 TMDB 上是哪一部、资料是什么：存在本机，不每次打开都重新问。
/// 有编号的只拿编号去问；没写编号的，只拿整理过的片名和年份去认（不发文件名、路径、服务器地址）：
/// WebDAV 上的都认；媒体服务器上的，同意过 Cuven Max Cloud 才认，而且只补封面和字标（ExternalShelf.art）
struct ExternalBook: Codable, Equatable, Sendable {
    enum Kind: String, Sendable { case movie, tv }

    /// 「movie:27205」→ 资料；中文、英文各一份（同 MetaPair）
    var zh: [String: Meta] = [:]
    var en: [String: Meta] = [:]
    /// 「movie|盗梦空间|2010」→ 编号；0 = 问过、认不出
    var named: [String: Int] = [:]
    /// 认不出的名字、确定没有的编号是什么时候问的
    var missed: [String: Double] = [:]
    /// 服务器没写多大、问来的（ExternalStore.weigh）：路径 → 字节
    var sizes: [String: Int64]?
    /// 翻库、搜索时看到过的（不在清单里）：哪几条、上次看到是什么时候。最近的一批留着，下次翻到封面和字标直接就有
    var seen: [String: Double]?
    private static let most = 2_000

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

    /// 字标还没问过的。先问来的那份只有片名和海报（快），TMDB 的主海报又常常是没有字的那张：没有字标就认不出是哪一部
    func wantsLogo(_ k: Kind, _ id: Int, english: Bool, now: Double) -> Bool {
        let key = Self.key(k, id)
        return (english ? en[key] : zh[key])?.logoChecked != true && now - (missed[key] ?? 0) > Self.again
    }

    /// 给人看的大小：服务器写的、算出来的、问来的
    func size(_ f: ExternalFile, _ server: String) -> Int64? { f.size ?? f.about ?? sizes?[ExternalPath.file(server, f.key)] }

    mutating func miss(_ k: Kind, _ id: Int, now: Double) { missed[Self.key(k, id)] = now }

    /// 还没问过名字的（问过、认不出的过两周再问）
    func wantsName(_ k: Kind, _ title: String, _ year: Int?, now: Double) -> Bool {
        let key = Self.key(k, title, year)
        guard let n = named[key] else { return true }
        return n == 0 && now - (missed[key] ?? 0) > Self.again
    }

    /// 演员、剧照不留：详情页自己会问全的，几百部存在一起太大。只有海报的那份来得晚了，不盖掉有字标的
    mutating func put(_ m: Meta, _ k: Kind, _ id: Int) {
        let key = Self.key(k, id)
        if m.logoChecked != true, (m.isEnglish ? en[key] : zh[key])?.logoChecked == true { return }
        var m = m
        m.cast = nil; m.stills = nil
        if m.isEnglish { en[key] = m } else { zh[key] = m }
    }

    mutating func name(_ k: Kind, _ title: String, _ year: Int?, is id: Int?, now: Double) {
        let key = Self.key(k, title, year)
        named[key] = id ?? 0
        missed[key] = id == nil ? now : nil
    }

    mutating func note(_ keys: [String], now: Double) {
        guard !keys.isEmpty else { return }
        var s = seen ?? [:]
        for k in keys { s[k] = now }
        seen = s
    }

    /// 只留还用得着的（删掉的服务器、换过的库不留一堆）：清单里的，和最近翻到过的
    mutating func keep(ids: Set<String>, names: Set<String>) {
        if let s = seen, s.count > Self.most { seen = Dictionary(uniqueKeysWithValues: s.sorted { $0.value > $1.value }.prefix(Self.most).map { ($0.key, $0.value) }) }
        let kept = ids.union(names).union((seen ?? [:]).keys)
        zh = zh.filter { kept.contains($0.key) }
        en = en.filter { kept.contains($0.key) }
        named = named.filter { kept.contains($0.key) }
        missed = missed.filter { kept.contains($0.key) }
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

    /// 去服务器上按类型找时用的：它的类型名跟着它自己的语言走，几种叫法都给
    static func names(_ chinese: String) -> [String] { [chinese] + table.filter { $0.value == chinese && $0.key != chinese }.keys.sorted().map(\.capitalized) }

    static func chinese(_ list: [String]?) -> [String]? {
        guard let list, !list.isEmpty else { return nil }
        var seen = Set<String>()
        return list.map { table[$0.lowercased()] ?? $0 }.filter { seen.insert($0).inserted }
    }
}
