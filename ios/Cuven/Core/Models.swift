import Foundation

// 后端（Stream Worker，https://stream.cuven.online）回包的形状。
// 字段一律宽松解：后端多一个字段、某个字段换了类型，都不该让整份片库解不出来。

// MARK: - 宽松解码

struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

extension KeyedDecodingContainer {
    func str(_ key: Key) -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }
    func int(_ key: Key) -> Int? {
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int(exactly: d.rounded(.towardZero)) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int(s) }
        return nil
    }
    func int64(_ key: Key) -> Int64? {
        if let i = try? decodeIfPresent(Int64.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int64(exactly: d.rounded(.towardZero)) }
        return nil
    }
    func double(_ key: Key) -> Double? {
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return d }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Double(s) }
        return nil
    }
    func bool(_ key: Key) -> Bool? {
        if let b = try? decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        return nil
    }
}

/// 一个列表里坏了的那一项（null、类型不对）只丢那一项：以前一项解不出来，整个列表（整个片库）都是空的
fileprivate struct LossyItem<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

extension KeyedDecodingContainer {
    fileprivate func lossyList<T: Decodable>(_ type: T.Type, _ key: Key) -> [T] {
        ((try? decodeIfPresent([LossyItem<T>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
    }
}

// MARK: - 片库（/api/all）

struct Video: Codable, Hashable, Identifiable, Sendable {
    var name: String
    var path: String
    var size: Int64?
    var modified: String?
    var added: String?
    var id: String { path }

    enum CodingKeys: String, CodingKey { case name, path, size, modified, added }

    init(name: String, path: String, size: Int64? = nil, modified: String? = nil, added: String? = nil) {
        self.name = name; self.path = path; self.size = size; self.modified = modified; self.added = added
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = c.str(.path) ?? ""
        name = c.str(.name) ?? (path as NSString).lastPathComponent
        size = c.int64(.size)
        modified = c.str(.modified)
        added = c.str(.added)
    }

    /// 入库时间（排序用）：没有 added 就退到 modified
    var addedKey: String { added ?? modified ?? "" }
}

struct LibraryPayload: Codable, Sendable {
    var root: String?
    var videos: [Video]
    /// 根目录下一级的文件夹（网页版首页最后那排「文件夹」）
    var folders: [LibraryFolder]

    enum CodingKeys: String, CodingKey { case root, videos, folders }

    init(root: String?, videos: [Video], folders: [LibraryFolder] = []) { self.root = root; self.videos = videos; self.folders = folders }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        root = c.str(.root)
        videos = c.lossyList(Video.self, .videos).filter { !$0.path.isEmpty }
        folders = c.lossyList(LibraryFolder.self, .folders).filter { !$0.path.isEmpty }
    }
}

/// 片库里的一个文件夹（/api/all 的 folders、/api/list 里 type 为 folder 的那几项）
struct LibraryFolder: Codable, Hashable, Identifiable, Sendable {
    var name: String
    var path: String
    var id: String { path }

    enum CodingKeys: String, CodingKey { case name, path }

    init(name: String, path: String) { self.name = name; self.path = path }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = c.str(.path) ?? ""
        name = c.str(.name) ?? (path as NSString).lastPathComponent
    }
}

/// /api/list?path=… 的回包：{ folder, items: [{ name, path, type: "folder" | "file", size, modified, added }] }
struct FolderListing: Decodable, Sendable {
    var items: [Item]

    struct Item: Decodable, Sendable {
        var name: String
        var path: String
        var type: String?
        var size: Int64?
        var modified: String?
        var added: String?

        enum CodingKeys: String, CodingKey { case name, path, type, size, modified, added }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = c.str(.path) ?? ""
            name = c.str(.name) ?? (path as NSString).lastPathComponent
            type = c.str(.type)
            size = c.int64(.size)
            modified = c.str(.modified)
            added = c.str(.added)
        }
    }

    enum CodingKeys: String, CodingKey { case items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = c.lossyList(Item.self, .items).filter { !$0.path.isEmpty }
    }
}

// MARK: - TMDB 元数据（/api/tmdb、/api/tmdb-batch）

struct CastMember: Codable, Hashable, Sendable {
    var id: Int?
    var name: String
    var character: String?
    var profilePath: String?
    /// 从用户自己的服务器来的：他在那台上的编号（「ext:服务器/person/编号」）
    var place: String?

    enum CodingKeys: String, CodingKey { case id, name, character, place, profilePath = "profile_path" }

    init(id: Int? = nil, name: String, character: String? = nil, profilePath: String? = nil, place: String? = nil) {
        self.id = id; self.name = name; self.character = character; self.profilePath = profilePath; self.place = place
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.int(.id)
        name = c.str(.name) ?? ""
        character = c.str(.character)
        profilePath = c.str(.profilePath)
        place = c.str(.place)
    }

    var profileURL: URL? {
        guard let p = profilePath, !p.isEmpty else { return nil }
        return URL(string: p.hasPrefix("http") || p.hasPrefix("demo:") ? p : "https://image.tmdb.org/t/p/w185" + p)
    }
}

struct Still: Codable, Hashable, Sendable {
    var url: String?
    var thumb: String?
}

struct Meta: Codable, Hashable, Sendable {
    var id: Int?
    var title: String?
    var en: String?
    var originalTitle: String?
    var year: String?
    var releaseDate: String?
    var poster: String?
    var posterClean: String?
    var backdrop: String?
    /// TMDB 上没有字的那张横版剧照（iso_639_1 为空的 backdrop；只在全量结果里，首页头图横拿时兜底用）
    var backdropClean: String?
    var logo: String?
    var logoChecked: Bool?
    var overview: String?
    var rating: Double?
    var type: String?
    var runtime: Int?
    /// 类型名，服务器给的原样（中文：「科幻」）。归类、查找、当键用的读这个；给人看的读 genres
    var genreNames: [String]?
    var cast: [CastMember]?
    var director: String?
    var stills: [Still]?
    /// TMDB 的原始语言（ISO 639-1；TMDB 把粤语记成 cn）：账户页「首选音轨 · 自然」按它挑原声。老 Worker / 存在本机的旧结果没有
    var originalLanguage: String?
    /// 出品国家 / 地区（ISO 3166-1；电影的只在全量结果里有）
    var originCountry: [String]?
    /// 这一份内容的语言：服务器照 lang=en 回的英文那一份带 "en"（简介、演职员、字标、海报是英文的；title、类型名仍是中文那份的）。
    /// 没有 = 中文那一份（老 Worker 不认 lang，回的也是这种）
    var lang: String?

    enum CodingKeys: String, CodingKey {
        case id, title, en, year, poster, posterClean, backdrop, backdropClean, logo, logoChecked, overview, rating, type, runtime, cast, director, stills, lang
        case genreNames = "genres"
        case originalTitle = "original_title"
        case releaseDate = "release_date"
        case originalLanguage = "original_language"
        case originCountry = "origin_country"
    }

    init(id: Int? = nil, title: String? = nil, en: String? = nil, year: String? = nil, poster: String? = nil, posterClean: String? = nil,
         backdrop: String? = nil, logo: String? = nil, overview: String? = nil, rating: Double? = nil, type: String? = nil,
         runtime: Int? = nil, genres: [String]? = nil, stills: [Still]? = nil) {
        self.id = id; self.title = title; self.en = en; self.year = year; self.poster = poster; self.posterClean = posterClean
        self.backdrop = backdrop; self.logo = logo; self.logoChecked = true; self.overview = overview; self.rating = rating
        self.type = type; self.runtime = runtime; self.genreNames = genres; self.stills = stills
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.int(.id)
        title = c.str(.title)
        en = c.str(.en)
        originalTitle = c.str(.originalTitle)
        year = c.str(.year)
        releaseDate = c.str(.releaseDate)
        poster = c.str(.poster)
        posterClean = c.str(.posterClean)
        backdrop = c.str(.backdrop)
        backdropClean = c.str(.backdropClean)
        logo = c.str(.logo)
        logoChecked = c.bool(.logoChecked)
        overview = c.str(.overview)
        rating = c.double(.rating)
        type = c.str(.type)
        runtime = c.int(.runtime)
        genreNames = try? c.decodeIfPresent([String].self, forKey: .genreNames)
        cast = try? c.decodeIfPresent([CastMember].self, forKey: .cast)
        director = c.str(.director)
        stills = try? c.decodeIfPresent([Still].self, forKey: .stills)
        originalLanguage = c.str(.originalLanguage)
        originCountry = try? c.decodeIfPresent([String].self, forKey: .originCountry)
        lang = c.str(.lang)
    }

    /// 是不是服务器给的英文那一份
    var isEnglish: Bool { lang == "en" }

    /// 有没有封面：海报或纯净海报，至少一张
    var hasArt: Bool { !(poster ?? "").isEmpty || !(posterClean ?? "").isEmpty }

    // MARK: 给人看的（跟界面语言走，见 L10n.swift）。title 存的是服务器给的中文名：查找、当键用的地方照旧读它

    /// 给人看的类型名：英文界面把服务器给的中文类型名查表换成英文（表里没有的原样）
    var genres: [String]? {
        get { L10n.isEnglish ? genreNames?.map { L10n.t($0) } : genreNames }
        set { genreNames = newValue }
    }

    /// 英文片名：TMDB 的英文名；没有、而原片就是英语片时用原名；都没有是 nil
    var englishTitle: String? {
        if let e = en, !e.isEmpty { return e }
        if originalLanguage == "en", let o = originalTitle, !o.isEmpty { return o }
        return nil
    }

    /// 给人看的片名：中文界面是中文名；英文界面优先英文片名，没有还是中文名
    var displayTitle: String? { L10n.isEnglish ? (englishTitle ?? title) : title }
}

// MARK: - 剧集（/api/tv、/api/tv/episodes、/api/tmdb/season）

struct Series: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var path: String
    var folder: String?
    var title: String?
    var zh: String?
    var en: String?
    var season: Int?
    var seasonLabel: String?
    var year: String?
    var res: String?
    var hdr: String?
    var tags: [String]?
    /// 目录名里读出来的音轨语种（「国语」「英语」）与音频格式（Atmos / TrueHD …）：详情页「语言」那一块用
    var langs: [String]?
    var audio: String?
    var full: Bool?
    var complete: Bool?
    var tmdbId: Int?
    var tmdbMiss: Bool?
    var episodes: Int?
    var total: Int?
    /// 目录名里写的集数（「[Full-8]」的 8）：片库上报拿它看这一季缺没缺集（LibraryReport）
    var declared: Int?
    var size: Int64?
    var added: String?

    enum CodingKeys: String, CodingKey {
        case id, path, folder, title, zh, en, season, seasonLabel, year, res, hdr, tags, langs, audio, full, complete, tmdbId, tmdbMiss, episodes, total, declared, size, added
    }

    init(id: String, path: String, title: String, en: String?, season: Int, year: String, episodes: Int, full: Bool, tags: [String] = [], added: String) {
        self.id = id; self.path = path; self.title = title; self.zh = title; self.en = en; self.season = season
        self.seasonLabel = "第 \(season) 季"; self.year = year; self.episodes = episodes; self.full = full; self.complete = full
        self.tags = tags; self.added = added; self.total = full ? episodes : episodes + 4
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = c.str(.path) ?? ""
        id = c.str(.id) ?? path
        folder = c.str(.folder)
        title = c.str(.title)
        zh = c.str(.zh)
        en = c.str(.en)
        season = c.int(.season)
        seasonLabel = c.str(.seasonLabel)
        year = c.str(.year)
        res = c.str(.res)
        hdr = c.str(.hdr)
        tags = try? c.decodeIfPresent([String].self, forKey: .tags)
        langs = try? c.decodeIfPresent([String].self, forKey: .langs)
        audio = c.str(.audio)
        full = c.bool(.full)
        complete = c.bool(.complete)
        tmdbId = c.int(.tmdbId)
        tmdbMiss = c.bool(.tmdbMiss)
        episodes = c.int(.episodes)
        total = c.int(.total)
        declared = c.int(.declared)
        size = c.int64(.size)
        added = c.str(.added)
    }

    var name: String { title ?? zh ?? en ?? folder ?? "剧集" }

    // MARK: 给人看的（跟界面语言走）。name / seasonLabel 当键、比较用的地方照旧

    /// 给人看的剧名（sm：这一季的元数据）。英文界面：元数据的英文名 → 目录名里的英文名 → 中文名
    func displayTitle(_ sm: Meta?) -> String {
        guard L10n.isEnglish else { return sm?.title ?? name }
        if let t = sm?.englishTitle { return t }
        if let e = en, !e.isEmpty { return e }
        return sm?.title ?? name
    }

    /// 给人看的季标签：服务器给的是「第 2 季」，英文界面是 "Season 2"
    var seasonText: String? {
        guard let label = seasonLabel else { return nil }
        if let n = season, let t = Self.yearText(n) { return t }
        guard L10n.isEnglish else { return label }
        if let n = season, n > 0 { return L("第 \(n) 季") }
        return L10n.t(label)
    }

    /// 几季排先后：「2024 年」和「2023 年 4 月」混着的，只写了年份的当那一年的年初
    static func rank(_ season: Int) -> Int { (1900...2100).contains(season) ? season * 100 : season }
    var seasonRank: Int { Self.rank(seasonSlot) }

    /// 季标签写的就是哪一年：旁边不用再写一遍年份
    var isYearly: Bool { season.flatMap(Self.yearText) != nil }

    /// 按日期播的、按年份放的，季号就是哪一年（2023），或者哪一年几月（202304）：写成「2023 年」「2023 年 4 月」，不写「第 2023 季」
    static func yearText(_ n: Int) -> String? {
        if (1900...2100).contains(n) { return L("\(n) 年") }
        guard (1900...2100).contains(n / 100), (1...12).contains(n % 100) else { return nil }
        return L10n.yearMonth(n / 100, n % 100)
    }
}

struct TVPayload: Codable, Sendable {
    var series: [Series]
    enum CodingKeys: String, CodingKey { case series }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        series = c.lossyList(Series.self, .series).filter { !$0.path.isEmpty }
    }
}

struct EpisodeFile: Codable, Hashable, Identifiable, Sendable {
    var ep: Int?
    var path: String
    var name: String
    var size: Int64?
    /// 外接的才有。一个文件里有几集的：到第几集为止
    var last: Int?
    /// 没写集号的：播出日期（「2024-05-06」），或者它自己的名字。这时 ep 只表示先后，不给人看
    var label: String?
    /// 外接的：服务器上记着的看到哪儿、看完没有；多少分钟
    var state: ExternalState?
    var runtime: Int?
    var id: String { path }

    /// 「第 5 集」「第 2–3 集」，没写集号的是日期、名字。它是数据（存进观看记录、发给一起看的人），写中文，显示的地方过 L10n.t
    var text: String? { label ?? ep.map { n in last.map { "第 \(n)–\($0) 集" } ?? "第 \(n) 集" } }

    enum CodingKeys: String, CodingKey { case ep, path, name, size }
    init(ep: Int?, path: String, name: String, size: Int64? = nil, last: Int? = nil, label: String? = nil, state: ExternalState? = nil, runtime: Int? = nil) {
        self.state = state; self.runtime = runtime
        self.ep = ep; self.path = path; self.name = name; self.size = size; self.last = last; self.label = label
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ep = c.int(.ep)
        path = c.str(.path) ?? ""
        name = c.str(.name) ?? (path as NSString).lastPathComponent
        size = c.int64(.size)
    }
}

struct EpisodesPayload: Codable, Sendable {
    var episodes: [EpisodeFile]
    enum CodingKeys: String, CodingKey { case episodes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        episodes = c.lossyList(EpisodeFile.self, .episodes).filter { !$0.path.isEmpty }
    }
}

struct SeasonEpisode: Codable, Hashable, Sendable {
    var ep: Int?
    var name: String?
    var overview: String?
    var still: String?
    var runtime: Int?
    var airDate: String?

    enum CodingKeys: String, CodingKey { case ep, name, overview, still, runtime, airDate = "air_date" }
    init(ep: Int?, name: String?, overview: String?, still: String?, runtime: Int?) {
        self.ep = ep; self.name = name; self.overview = overview; self.still = still; self.runtime = runtime; self.airDate = nil
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ep = c.int(.ep)
        name = c.str(.name)
        overview = c.str(.overview)
        still = c.str(.still)
        runtime = c.int(.runtime)
        airDate = c.str(.airDate)
    }
}

struct SeasonPayload: Codable, Sendable {
    var episodes: [SeasonEpisode]
    enum CodingKeys: String, CodingKey { case episodes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        episodes = c.lossyList(SeasonEpisode.self, .episodes)
    }
}

/// 头图里的一部（首页最上面那张轮播）：无字的横图和字标两样都要有才上；竖版无字图可能没有（竖着的屏就把横图居中裁）
struct HeroPick: Identifiable, Hashable {
    let video: Video
    var hero: Hero?
    let wide: String
    var tall: String?
    let logo: String
    var id: String { video.path }
}

// MARK: - 首页大图（/api/atv/hero：Apple TV 商店最新发行里、库里有的那些）

struct Hero: Codable, Hashable, Identifiable, Sendable {
    var path: String
    var name: String?
    var title: String?
    var type: String?
    var year: Int?
    var background: String?
    var poster: String?
    var logo: String?
    var id: String { path }

    enum CodingKeys: String, CodingKey { case path, name, title, type, year, background, poster, logo }
    init(path: String, name: String? = nil, title: String? = nil, year: Int? = nil, background: String?, poster: String?, logo: String? = nil) {
        self.path = path; self.name = name; self.title = title; self.type = "Movie"; self.year = year
        self.background = background; self.poster = poster; self.logo = logo
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = c.str(.path) ?? ""
        name = c.str(.name)
        title = c.str(.title)
        type = c.str(.type)
        year = c.int(.year)
        background = c.str(.background)
        poster = c.str(.poster)
        logo = c.str(.logo)
    }
}

struct HeroPayload: Codable, Sendable {
    var heroes: [Hero]
    enum CodingKeys: String, CodingKey { case heroes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        heroes = c.lossyList(Hero.self, .heroes).filter { !$0.path.isEmpty }
    }
}

// MARK: - 播放（/api/stream-sign 与 HLS 的 info.json）

struct StreamSign: Codable, Sendable {
    var exp: String?
    var sig: String?
    var hls: String?

    enum CodingKeys: String, CodingKey { case exp, sig, hls }
    init(exp: String? = nil, sig: String? = nil, hls: String? = nil) { self.exp = exp; self.sig = sig; self.hls = hls }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exp = c.str(.exp)
        sig = c.str(.sig)
        hls = c.str(.hls)
    }
}

struct HLSInfo: Decodable, Sendable {
    var ok: Bool?
    var error: String?
    /// 视频轨的格式（诊断日志用：放不了的时候知道是哪种格式；不含片名与地址）
    var video: HLSVideoInfo?
    enum CodingKeys: String, CodingKey { case ok, error, video }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.bool(.ok)
        error = c.str(.error)
        video = try? c.decodeIfPresent(HLSVideoInfo.self, forKey: .video)
    }
}

/// info.json 里视频轨的几样：编码（HLS 的 CODECS）、动态范围（SDR / PQ / HLG）、尺寸、杜比视界档位
struct HLSVideoInfo: Decodable, Sendable {
    var codecs: String?
    var range: String?
    var width: Int?
    var height: Int?
    var dvProfile: Int?

    private enum Keys: String, CodingKey { case codecs, range, width, height, dolbyVision }
    private enum DVKeys: String, CodingKey { case profile }

    init(codecs: String?, range: String?, width: Int?, height: Int?, dvProfile: Int?) {
        self.codecs = codecs; self.range = range; self.width = width; self.height = height; self.dvProfile = dvProfile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        codecs = c.str(.codecs)
        range = c.str(.range)
        width = c.int(.width)
        height = c.int(.height)
        dvProfile = (try? c.nestedContainer(keyedBy: DVKeys.self, forKey: .dolbyVision)).flatMap { $0.int(.profile) }
    }

    /// 诊断日志里的一段：「hvc1.2.4.L153.B0 PQ 3840x2160 dv8」
    var summary: String {
        var parts: [String] = []
        if let codecs, !codecs.isEmpty { parts.append(codecs) }
        if let range, !range.isEmpty { parts.append(range) }
        if let width, let height { parts.append("\(width)x\(height)") }
        if let dvProfile { parts.append("dv\(dvProfile)") }
        return parts.joined(separator: " ")
    }
}

// MARK: - 导航

enum Route: Hashable {
    /// 网页版的文件夹页（首页最后那排「文件夹」点进去）
    case folder(LibraryFolder)
    case movie(Video)
    case series(Series)
    case year(Int)
    case shelf(Shelf)
    /// 演员个人页（照 Apple Music 的艺人页）
    case person(CastMember)
    /// 影片库索引里有、片库里没有的那部：详情页的「播放」换成「请求添加」（RequestViews.swift）
    case catalog(CatalogTitle)
    /// 「全部影片」的分类页：可立即播放 / 可申请 × 电影 / 剧集（FilmCategoryPage.swift）
    case filmCategory(FilmCategory)
    /// 同一种分类页，只看某一年的：全部影片里那一年的「电影 ›」「剧集 ›」（用户要求：按钮挪到每一年的小标题上）；
    /// 年份是 FilmYears.earlier 时是最后那一节「更早」
    case filmYear(FilmCategory, Int)
    /// 直播（UI/LiveViews.swift）：首页、某个国家 / 分类 / 收藏 / 最近的频道列表、看某个台
    case live
    case liveList(LiveFilter)
    case liveWatch(LiveWatchTarget)
    /// 短剧（UI/ShortsViews.swift）：首页、收藏的 / 看过的、看某一部
    case shorts
    case shortsSaved(ShortSaved)
    case shortWatch(ShortWatchTarget)
    /// 一家平台的整页：全部片单、分类、横幅（用户要求 2026-12-16「确保所有平台的api接口都用上」）
    case shortPlatform(String)
    /// 自己的媒体服务器（UI/ServerViews.swift）：一台、它的一个媒体库
    case server(String)
    case serverLibrary(String, ExternalRoot)
}

/// 「全部影片」下面「电影 ›」「剧集 ›」打开的分类页（用户要求：可立即播放、可申请各自一页，电视剧和电影分开，UI 和布局照专区）。
/// rawValue 也是用户那三张卡片图的名字的一段（CategoryCard-<rawValue>-1…3，见 FilmCategoryPage.swift）
enum FilmCategory: String, CaseIterable, Hashable, Sendable {
    case playableMovie, playableSeries, requestableMovie, requestableSeries

    init(playable: Bool, series: Bool) {
        switch (playable, series) {
        case (true, false): self = .playableMovie
        case (true, true): self = .playableSeries
        case (false, false): self = .requestableMovie
        case (false, true): self = .requestableSeries
        }
    }

    /// 片库里的（按下去就放）；否则是影片库索引里有、片库里还没有的（点开是「请求添加」）
    var playable: Bool { self == .playableMovie || self == .playableSeries }
    /// 电影 / 剧集
    var kind: String { series ? L("剧集") : L("电影") }

    /// 只看某一年的那一页（全部影片里那一年的「电影 ›」「剧集 ›」）：大标题；nil 就是全部年份的那一页
    func title(year: Int?) -> String {
        guard let year else { return title }
        // 全部影片最后那一节「更早」（只有可立即播放的有）
        if year == FilmYears.earlier { return series ? L("更早 · 剧集") : L("更早 · 电影") }
        // 一种一句整话（不拿「电影 / 剧集」去拼）：英文的词序、大小写和中文不一样
        switch self {
        case .playableMovie: return L("\(year) · 电影")
        case .playableSeries: return L("\(year) · 剧集")
        case .requestableMovie: return L("\(year) · 可请求电影")
        case .requestableSeries: return L("\(year) · 可请求剧集")
        }
    }

    /// 大标题下那一句灰字（只看某一年的那一页）
    func blurb(year: Int?) -> String {
        guard let year else { return blurb }
        if year == FilmYears.earlier {
            return series ? L("片库中 \(FilmYears.oldest) 年以前上映的全部剧集，新上映的在前。")
                : L("片库中 \(FilmYears.oldest) 年以前上映的全部电影，新上映的在前。")
        }
        switch self {
        case .playableMovie: return L("片库中 \(year) 年上映的全部电影，新加入的在前。")
        case .playableSeries: return L("片库中 \(year) 年上映的全部剧集，新加入的在前。")
        case .requestableMovie: return L("\(year) 年上映、片库中还没有的电影。轻点即可请求添加。")
        case .requestableSeries: return L("\(year) 年上映、片库中还没有的剧集。轻点即可请求添加。")
        }
    }
    var series: Bool { self == .playableSeries || self == .requestableSeries }
    /// 影片库索引的类别（/app/catalog 的 src）
    var src: String { series ? "tv" : "movie" }

    var title: String {
        switch self {
        case .playableMovie: return L("可立即播放 · 电影")
        case .playableSeries: return L("可立即播放 · 剧集")
        case .requestableMovie: return L("可请求 · 电影")
        case .requestableSeries: return L("可请求 · 剧集")
        }
    }

    /// 大标题下那一句灰字（专区的说明那一句）
    var blurb: String {
        switch self {
        case .playableMovie: return L("片库中的全部电影，新上映的在前。")
        case .playableSeries: return L("片库中的全部剧集，新上映的在前。")
        case .requestableMovie: return L("片库中还没有、可请求添加的电影。")
        case .requestableSeries: return L("片库中还没有、可请求添加的剧集。")
        }
    }
}

/// 演员个人页（/api/tmdb/person）：简介、出生、出生地、全部作品的编号（App 拿去和片库对，列出「库中作品」）
struct PersonInfo: Codable, Hashable, Sendable {
    var id: Int
    var name: String?
    var biography: String?
    var birthday: String?
    var deathday: String?
    var placeOfBirth: String?
    var knownFor: String?
    var profilePath: String?
    var credits: [PersonCredit]?

    enum CodingKeys: String, CodingKey {
        case id, name, biography, birthday, deathday, credits
        case placeOfBirth = "place_of_birth"
        case knownFor = "known_for_department"
        case profilePath = "profile_path"
    }
}

/// 演员的一部作品（只要编号、类型、片名、角色、日期）
struct PersonCredit: Codable, Hashable, Sendable {
    var id: Int
    var mediaType: String
    var title: String?
    var character: String?
    var date: String?

    enum CodingKeys: String, CodingKey {
        case id, title, character, date
        case mediaType = "media_type"
    }
}

/// 演员在片库里的一部作品：哪一部、演的谁、上映 / 首播日期
struct ActorWork: Identifiable, Hashable {
    let entry: HomeEntry
    let character: String?
    let date: String?
    var id: String { entry.id }
}

/// Apple TV 上这部片的预告片（/api/atv/lookup?video=1，HLS，系统播放器直接能放）
/// /api/atv/lookup 的回包：Apple TV 上的那一部（预告片 + 官方素材）。图都是 Apple 图床（mzstatic）现成的地址
struct AtvLookup: Decodable, Sendable {
    var title: String?
    var year: Int?
    var type: String?
    var trailers: [Trailer]?
    /// 16:9 带片名排版的成品图（搜索层的 shelfImage；id 直查时是 posterArt）
    var image: String?
    /// 16:9 无字的干净背景（只有按片名搜才有）
    var background: String?
    /// 4:3 内容图
    var image43: String?
    /// 竖版全屏图（TV app 手机端 hero 用的那张，约 0.46 宽高比）
    var imageTall: String?
    /// 片名字标（PNG）
    var logo: String?
}

struct Trailer: Decodable, Hashable, Identifiable, Sendable {
    var title: String?
    var hls: String
    /// 时长（秒）和这一段自己的画面：Apple 给了才有（Worker 原样带过来）
    var duration: Double? = nil
    var image: String? = nil
    /// 用户自己的服务器上的：不是网址，交给播放器放（ExternalMore）
    var path: String? = nil
    /// 花絮，不是预告片
    var isExtra: Bool? = nil
    var id: String { path ?? hls }
}

// MARK: - 全片库的 Apple TV 素材（POST /api/atv/art）
//
// 电影的画面一律 Apple TV 优先、TMDB 兜底（片名、简介、类型这些字仍是 TMDB 的中文）。
// 后端按英文名 + 年份在 Apple TV 上对片（片名对得上、年份差一年以内才算），成品存在 R2，一次回一批。

/// 一部电影在 Apple TV 上的素材：都是 Apple 图床（mzstatic）现成的地址，没有的项是 nil
struct AtvArt: Codable, Hashable, Sendable {
    var id: String?
    var title: String?
    var year: Int?
    /// 2:3 带片名的海报（Apple 有才有），pw 宽
    var poster: String?
    /// 竖版无字主视觉（宽高比约 0.46），pw 宽：放进 2:3 的卡里居中裁，再压上字标
    var tall: String?
    /// 16:9 带片名排版的成品图，w 宽
    var wide: String?
    /// 16:9 无字背景，w 宽
    var background: String?
    /// 片名字标（PNG，1000 宽）
    var logo: String?

    enum CodingKeys: String, CodingKey { case id, title, year, poster, tall, wide, background, logo }

    init(id: String? = nil, title: String? = nil, year: Int? = nil, poster: String? = nil, tall: String? = nil,
         wide: String? = nil, background: String? = nil, logo: String? = nil) {
        self.id = id; self.title = title; self.year = year; self.poster = poster; self.tall = tall
        self.wide = wide; self.background = background; self.logo = logo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.str(.id)
        title = c.str(.title)
        year = c.int(.year)
        poster = c.str(.poster)
        tall = c.str(.tall)
        wide = c.str(.wide)
        background = c.str(.background)
        logo = c.str(.logo)
    }
}

/// 回包：items 是对上的；pending 是这一轮还没来得及问（后端每次有预算），过一秒再问；两边都没有的键 = Apple TV 上没有
struct AtvArtResponse: Decodable, Sendable {
    var items: [String: AtvArt]
    var pending: [String]

    enum CodingKeys: String, CodingKey { case items, pending }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 值写成 null 的键也当「没有」
        let raw = (try? c.decode([String: AtvArt?].self, forKey: .items)) ?? [:]
        items = raw.compactMapValues { $0 }
        pending = (try? c.decode([String].self, forKey: .pending)) ?? []
    }
}

/// 问一部：k 是客户端自己的键（同一部片的各个版本共用），t 是拉丁字母的片名（最好的在前，最多三个），y 是年份
struct AtvArtQuery: Encodable, Hashable, Sendable {
    var k: String
    var t: [String]
    var y: Int?
}

/// 整页清单：首页分区标题「›」进去的，和搜索页「浏览」里的某一类
enum Shelf: Hashable {
    case newest, picks, series, watchlist, continueWatching, downloads
    case genre(String)
    /// 主页的四个大类之一（动画片区、动作片区、喜剧片区、严苛品质区）：电影和剧集都在里面
    case category(HomeCategory)
    /// 精选电影：评分高的在前（主页今年 / 去年下面那排大号竖卡的全部）
    case featured
    /// 精选剧集：评分高的剧，一部剧只出一次（主页「精选剧集」那一块的全部）
    case featuredSeries
    /// 全部影片（主页最底下「查看全部影片」）：按年份、电影 / 剧集、可立即播放 / 可申请分开的那一页（AllFilmsView）
    case all

    var title: String {
        switch self {
        case .newest: return L("最新加入")
        case .picks: return L("今日推荐")
        case .series: return L("Cuven TV · 剧集")
        case .watchlist: return L("想看")
        case .continueWatching: return L("继续观看")
        case .downloads: return L("已下载")
        case .genre(let g): return L10n.t(g)
        case .category(let c): return c.title
        case .featured: return L("精选电影")
        case .featuredSeries: return L("精选剧集")
        case .all: return L("全部影片")
        }
    }

    /// 合集式的整页（照游戏 App 的合集页：立体海报 + 大标题 + 这句说明 + 一列大卡）才有的那句说明；
    /// 别的清单（想看、继续观看……）是 nil，仍是海报网格
    var blurb: String? {
        switch self {
        case .category(let c): return c.blurb
        case .genre(let g): return L("\(L10n.t(g))电影和剧集，最新加入的在前。")
        case .featured: return L("片库中评分最高的电影。")
        case .featuredSeries: return L("片库中评分最高的剧集。")
        default: return nil
        }
    }

    /// 缩放转场的来源标记（同一部片出现在不同清单里，各算各的）
    var key: String {
        switch self {
        case .newest: return "newest"
        case .picks: return "picks"
        case .series: return "series"
        case .watchlist: return "watchlist"
        case .continueWatching: return "continue"
        case .downloads: return "downloads"
        case .genre(let g): return "genre-" + g
        case .category(let c): return "cat-" + c.rawValue
        case .featured: return "featured"
        case .featuredSeries: return "featured-tv"
        case .all: return "all"
        }
    }
}

/// 主页一排里的一项：电影或剧集（今年、去年那两排，和四个大类，两样都有）
enum HomeEntry: Identifiable, Hashable {
    case movie(Video)
    case series(Series)

    var id: String {
        switch self {
        case .movie(let v): return "m:" + v.path
        case .series(let s): return "s:" + s.path
        }
    }
}

/// 主页的四个大类（用户要求「分类更新：动画片区、动作片区、喜剧片区、严苛品质区（规格高评价好）」）：标题、说明，和它认的 TMDB 类型名。
/// 前三类按类型认：电影和剧集的类型名写法不一样（剧集是「动作冒险」这种合写的，有时还是英文），按「含这几个字」认；
/// 严苛品质区不看类型，看片源规格和评分（PremiumBar、AppModel.premiumEntries）
enum HomeCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case animation, action, comedy, premium

    var id: String { rawValue }

    var title: String {
        switch self {
        case .animation: return L("动画片区")
        case .action: return L("动作片区")
        case .comedy: return L("喜剧片区")
        case .premium: return L("严苛品质区")
        }
    }

    /// 合集页标题下那一句灰字（参考图「試試這些輕鬆的小品遊戲」那一行）
    var blurb: String {
        switch self {
        case .animation: return L("一笔一画造出来的世界，大人小孩都能看。")
        case .action: return L("追车、格斗、爆破，一场接一场。")
        case .comedy: return L("轻松一下，笑着看完。")
        case .premium: return L("4K 画质，评分 \(PremiumBar.ratingLabel) 分以上。")
        }
    }

    /// 认哪些 TMDB 类型名（严苛品质区不按类型，是空的）
    var keywords: [String] {
        switch self {
        case .animation: return ["动画", "Animation"]
        case .action: return ["动作", "Action"]
        case .comedy: return ["喜剧", "Comedy"]
        case .premium: return []
        }
    }

    func matches(_ genres: [String]?) -> Bool {
        guard let genres, !genres.isEmpty else { return false }
        return genres.contains { g in keywords.contains { g.localizedCaseInsensitiveContains($0) } }
    }

    /// 这部片的主分类：一部片只进一个类型区（用户要求 2026-12-18「避免出现相同的 影片遵循主分类」：
    /// 以前同时带动画、动作的片子，动画片区、动作片区各出一次）。
    /// 动画是形式不是题材：带动画类型的一律进动画片区；其余按这部片自己的类型顺序（TMDB 给的，主要的在前），
    /// 第一个对得上动作 / 喜剧的就是它的区。一个都对不上的不进类型区（严苛品质区不按类型，不受影响）
    static func primary(_ genres: [String]?) -> HomeCategory? {
        guard let genres, !genres.isEmpty else { return nil }
        if HomeCategory.animation.matches(genres) { return .animation }
        for g in genres {
            for c in [HomeCategory.action, .comedy] where c.keywords.contains(where: { g.localizedCaseInsensitiveContains($0) }) {
                return c
            }
        }
        return nil
    }
}

/// 严苛品质区的门槛（用户：「规格高评价好」）。规格从文件名读（MediaSpec，和详情页「影片详细信息」同一套认法），评分是 TMDB 的
enum PremiumBar {
    /// TMDB 评分（满分 10）不低于这个
    static let minRating = 7.5
    static var ratingLabel: String { String(format: "%.1f", minRating) }

    /// 规格分：0 是不够格。要 4K 以上，再有高动态范围（杜比视界 / HDR10+ / HDR10 / HLG）、
    /// 全景声或无损音轨（杜比全景声 / DTS:X / TrueHD / DTS-HD MA）、REMUX 至少一样；分越高规格越高（同分时排在前面）
    static func score(_ spec: MediaSpec, remux: Bool) -> Int {
        let base: Int
        switch spec.resolution {
        case "8K": base = 3
        case "4K": base = 2
        default: return 0
        }
        var extra = 0
        switch spec.range {
        case "杜比视界": extra += 3
        case "HDR10+", "HDR10": extra += 2
        case "HLG": extra += 1
        default: break
        }
        let a = (spec.audio ?? "").lowercased()
        if a.contains("全景声") || a.contains("atmos") || a.contains("dts:x") { extra += 2 }
        else if a.contains("truehd") || a.contains("dts-hd") { extra += 1 }
        if remux { extra += 1 }
        return extra > 0 ? base + extra : 0
    }
}
