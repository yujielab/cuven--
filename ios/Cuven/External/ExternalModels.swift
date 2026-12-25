import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 外接影片库：用户在「我的」里自己加的 WebDAV / Emby / Jellyfin / Plex 服务器，和「文件」里的文件夹，里面的电影和剧集并进片库。
/// 这个文件只有数据（只用 Foundation，Linux 上能单独编出来测）；连服务器的在 WebDAVClient / EmbyClient，
/// 并进片库的在 ExternalStore，播放的在 ExternalPlayback。
///
/// 口令只放钥匙串（ExternalVault），不进 UserDefaults、不进缓存、不进日志，也不同步。
/// 外接的影片只在这台设备和用户自己的服务器之间走：地址、路径都不发给 Cuven 的服务器
enum ExternalKind: String, Codable, CaseIterable, Sendable {
    case webdav, emby, jellyfin, plex, folder

    /// 产品名，两种语言一样；「文件夹」跟着界面语言
    var title: String {
        switch self {
        case .webdav: return "WebDAV"
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        case .plex: return "Plex"
        case .folder: return L("文件夹", "kind")
        }
    }

    /// Emby 和 Jellyfin 的接口同出一源：有账户、有现成的资料、能在服务器上转码
    var isMediaServer: Bool { self != .webdav && self != .folder }

    /// 能不能和 Cuven Max Cloud 有往来（存一份、看在不在线、快速添加、分享给朋友）。Plex 的使用条款不许替别人用它，外面看又要账户的订阅：都不碰。
    /// 「文件」里的文件夹只有这台设备进得去
    var joinsCloud: Bool { self != .plex && self != .folder }

    /// 能不能记「收藏」：Plex 没有
    var hasFavorites: Bool { self != .plex }
}

/// 要收进来的一个媒体库（Emby / Jellyfin）或一个文件夹（WebDAV）
struct ExternalRoot: Codable, Hashable, Identifiable, Sendable {
    /// Emby / Jellyfin：媒体库编号；WebDAV：文件夹在服务器上的路径（没编码过的，以 / 开头，结尾没有 /）
    var id: String
    var name: String
    /// Emby / Jellyfin 的 CollectionType：movies / tvshows / mixed / homevideos / musicvideos / boxsets；一个合集是 set；WebDAV 没有
    var type: String?

    /// 里面有没有电影、剧：找片子、最新加入只看这两种库
    func holds(movies: Bool) -> Bool {
        switch type {
        case "movies": return movies
        case "tvshows": return !movies
        case "homevideos", "musicvideos", "boxsets", "set", "playlists", "playlist": return false
        default: return true
        }
    }

    /// 自己拍的、音乐视频：没有海报，用 16:9 的画面
    var isClips: Bool { type == "homevideos" || type == "musicvideos" }
}

/// 管理员给这个账户的权限（服务器上的 Policy）。没说的当许可
struct ExternalPolicy: Codable, Hashable, Sendable {
    /// 能不能放、能不能下载、能不能请服务器转码
    var plays: Bool?
    var downloads: Bool?
    var converts: Bool?
}

/// 同一台服务器的一条线路：一个地址（人多的服务器常给好几条，哪条快用哪条）
struct ExternalLine: Codable, Hashable, Identifiable, Sendable {
    /// 和 ExternalServer.base 一样整理过的
    var base: String
    /// 服务器给它起的名字；没有的写主机名
    var name: String?
    /// 用户在这条上点过「信任」的自签证书
    var trusted: String?
    var id: String { base }
}

struct ExternalServer: Codable, Hashable, Identifiable, Sendable {
    /// 路径里用的编号（8 位十六进制，见 ExternalPath.serverID）。同一台服务器删掉再加，编号不变：看到哪儿了还对得上
    var id: String
    var kind: ExternalKind
    /// 给人看的名字：Emby / Jellyfin 用服务器自己的名字，WebDAV 用主机名；用户能改
    var name: String
    /// 整理过的地址，结尾没有 /：「https://nas.example.com:8096」「http://192.168.1.2:5244/dav」
    var base: String
    var username: String
    /// Emby / Jellyfin 的用户编号、服务器编号、版本
    var userId: String?
    var serverId: String?
    var version: String?
    /// 只收这几个库 / 文件夹；空的 = 全部
    var roots: [ExternalRoot]
    /// 用户点过「信任」的自签证书（SHA-256 指纹，小写十六进制）
    var trusted: String?
    var added: Date
    /// Emby / Jellyfin：这个账户能做什么
    var policy: ExternalPolicy?
    /// Emby / Jellyfin：有几条线路的全在这儿（base 是正在用的那条，也在里面）；只有一条的是 nil
    var lines: [ExternalLine]?
    /// Emby / Jellyfin：用户在服务器上藏起来过几个库。这一次没问成的照上次的
    var hides: Bool?
    /// 挑过库的：上次问权限是什么时候（一天问一次；没挑过的每次刷新顺手就有）
    var asked: Double?
    /// 只是仿着 Emby 的接口写的，按编号、按条件问都不认（EmbyClient.honors，加进来以后问一次）。nil 是还没问
    var loose: Bool?

    init(id: String, kind: ExternalKind, name: String, base: String, username: String, userId: String? = nil, serverId: String? = nil,
         version: String? = nil, roots: [ExternalRoot] = [], trusted: String? = nil, added: Date = Date()) {
        self.id = id; self.kind = kind; self.name = name; self.base = base; self.username = username; self.userId = userId
        self.serverId = serverId; self.version = version; self.roots = roots; self.trusted = trusted; self.added = added
    }

    var baseURL: URL? { URL(string: base) }
    var host: String { baseURL?.host ?? base }
}

/// 钥匙串里的那一份
struct ExternalSecret: Codable, Equatable, Sendable {
    /// WebDAV 的密码。Emby / Jellyfin 也留着：令牌被服务器作废时重新登录一次，不用用户再输
    var password: String?
    /// Emby / Jellyfin 登录换来的令牌
    var token: String?
    /// 存着的密码服务器不认了（在别处改过）：不再拿它去登录，等人重新输。反复试，Emby 会把账户锁住
    var stale: Bool?
    /// 「文件」里的文件夹：系统给的书签（ExternalFolder）
    var bookmark: Data?
}

/// 外接影片的路径：「ext:<服务器编号>/<影片在服务器里的编号>」。不以 / 开头，片库自己的路径都以 / 开头，一眼分得开；
/// 不带 #（LibMoves 拿它分目录和剧集）。剧集的一季：「ext:<服务器编号>/tv/<剧的编号>/<第几季>」；
/// 还没点开、不知道有哪几季的（媒体服务器上的）是整部剧：「ext:<服务器编号>/tv/<剧的编号>」
enum ExternalPath {
    static let prefix = "ext:"

    static func isExternal(_ path: String) -> Bool { path.hasPrefix(prefix) }
    static func isExternal(_ path: String?) -> Bool { path.map { $0.hasPrefix(prefix) } ?? false }

    static func file(_ server: String, _ key: String) -> String { "\(prefix)\(server)/\(key)" }
    static func season(_ server: String, _ show: String, _ season: Int) -> String { "\(prefix)\(server)/tv/\(show)/\(season)" }
    static func show(_ server: String, _ show: String) -> String { "\(prefix)\(server)/tv/\(show)" }

    /// 剧集的路径：哪台服务器、哪部剧、第几季（整部剧的是 nil）。不是剧集的是 nil
    static func tv(_ path: String) -> (server: String, show: String, season: Int?)? {
        guard let (server, rest) = split(path) else { return nil }
        let p = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 2 || p.count == 3, p[0] == "tv", !p[1].isEmpty else { return nil }
        if p.count == 2 { return (server, p[1], nil) }
        return Int(p[2]).map { (server, p[1], $0) }
    }

    /// 哪台服务器、剩下的那一截
    static func split(_ path: String) -> (server: String, rest: String)? {
        guard isExternal(path) else { return nil }
        let s = path.dropFirst(prefix.count)
        guard let i = s.firstIndex(of: "/") else { return nil }
        let rest = String(s[s.index(after: i)...])
        guard !rest.isEmpty else { return nil }
        return (String(s[..<i]), rest)
    }

    static func server(of path: String) -> String? { split(path)?.server }

    /// 服务器编号：Emby / Jellyfin 拿服务器自己报的编号算（换了地址还是同一台），WebDAV 拿地址 + 用户名算
    static func serverID(kind: ExternalKind, base: String, username: String, serverId: String?) -> String {
        let seed: String
        if kind.isMediaServer, let s = serverId, !s.isEmpty { seed = "\(kind.rawValue)|\(s.lowercased())" }
        else { seed = "\(kind.rawValue)|\(base.lowercased())|\(username.lowercased())" }
        return String(hash(seed).prefix(8))
    }

    /// 64 位 FNV-1a 再搅一遍，写成 16 位十六进制：几万个文件撞上的机会约一千亿分之一
    static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.precomposedStringWithCanonicalMapping.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        h ^= h >> 33; h = h &* 0xff51_afd7_ed55_8ccd
        h ^= h >> 33; h = h &* 0xc4ce_b9fe_1a85_ec53
        h ^= h >> 33
        let x = String(h, radix: 16)
        return String(repeating: "0", count: 16 - x.count) + x
    }
}

// MARK: - 一台服务器上有什么

/// 一份能放的文件（同一部片子可以有好几份：4K、1080p…）
struct ExternalFile: Codable, Hashable, Sendable {
    /// 路径里用的编号（ExternalPath.file）。WebDAV：文件路径的 hash；Emby / Jellyfin：条目编号，不是第一份的再加「~<媒体源编号>」
    var key: String
    /// 文件名：详情页的规格（4K、杜比视界、音轨）从这里读，所以服务器没给文件名时要自己拼一个带规格的
    var name: String
    var size: Int64?
    /// 服务器没写 size，拿码率和片长算出来的大小：给「流量能效」、版本菜单用，不能照着它去读文件
    var about: Int64?
    /// 小写的扩展名：mkv、mp4…
    var container: String
    /// ISO 8601（「2026-12-17T10:00:00Z」）
    var modified: String?
    /// WebDAV：文件的地址（从 / 开始的路径，百分号编码过的）
    var href: String?
    /// Emby / Jellyfin：条目编号、媒体源编号
    var item: String?
    var source: String?
    /// WebDAV：同目录、同名的外挂字幕
    var subs: [ExternalSidecar]?
    /// Emby / Jellyfin：蓝光、DVD 的文件夹或者镜像，没有一个能整份取走的影片文件
    var disc: Bool?
}

struct ExternalSidecar: Codable, Hashable, Sendable {
    var href: String
    /// srt / ass / ssa / vtt
    var ext: String
    /// 从文件名里读出来的语言（BCP 47：zh-Hans、zh-Hant、en…）；读不出是 nil
    var lang: String?
    var name: String
}

/// 服务器自己给的图：完整地址，不带令牌（Emby / Jellyfin 的图不用登录就能取）
struct ExternalImages: Codable, Hashable, Sendable {
    var poster: String?
    var backdrop: String?
    var logo: String?
    /// 几张剧照（取全的那份才有）
    var stills: [String]?
}

struct ExternalPerson: Codable, Hashable, Sendable {
    var name: String
    var role: String?
    var image: String?
    /// 在那台服务器上的编号
    var id: String?
}

/// 出品方、播出平台，和它在那台服务器上的编号
struct ExternalStudio: Codable, Hashable, Sendable {
    var id: String
    var name: String
}

/// 服务器上记着的：看过没有、看到哪儿、收藏没有（Emby / Jellyfin 的 UserData）
struct ExternalState: Codable, Hashable, Sendable {
    var played: Bool?
    /// 看到第几秒
    var position: Double?
    /// 上次开始放是什么时候（ISO 8601）
    var at: String?
    var favorite: Bool?
    /// 剧、季：还有几集没看
    var unplayed: Int?

    /// 同一集、同一季在服务器上有几条的：后放的那条算数，都没放过的有一条看过就算看过
    static func newest(_ list: [ExternalState?]) -> ExternalState? {
        let l = list.compactMap { $0 }
        guard var s = l.max(by: { ($0.at ?? "", $0.position ?? 0) < ($1.at ?? "", $1.position ?? 0) }) else { return nil }
        if s.at == nil, l.contains(where: { $0.played == true }) { s.played = true }
        if l.contains(where: { $0.favorite == true }) { s.favorite = true }
        return s
    }
}

struct ExternalMovie: Codable, Hashable, Sendable {
    var key: String
    var title: String
    var original: String?
    var year: Int?
    var tmdb: Int?
    var imdb: String?
    var overview: String?
    var rating: Double?
    /// 分钟
    var runtime: Int?
    var genres: [String]?
    var director: String?
    /// 他在那台服务器上的编号
    var directorID: String?
    /// 出品方（取全的那份才有）
    var studios: [ExternalStudio]?
    var people: [ExternalPerson]?
    var images: ExternalImages?
    /// 收进服务器的时间（ISO 8601）
    var added: String?
    var files: [ExternalFile]
    /// 列表里来的：没有简介、演员，文件只知道一份（媒体服务器不整库读，点开才取全的）
    var brief: Bool?
    /// 媒体服务器上的：上次点开是什么时候（ExternalKept）
    var opened: Double?
    /// 自己拍的、音乐视频：不是电影，不进影片库，也不拿名字去认是哪一部
    var clip: Bool?
    /// WebDAV、文件夹里的：没有片名，标题是拿文件名、文件夹名顶上的，或者文件是手机、相机自己起的名字（IMG_1234）。
    /// 只在这台设备上显示，不拿去认是哪一部（ExternalStore.wanted）
    var bare: Bool?
    /// 分成几个文件的（cd1、cd2）一共几段；没分的没有
    var parts: Int?
    /// 服务器上有几条预告片、花絮
    var trailers: Int?
    var extras: Int?
    var state: ExternalState?
}

struct ExternalEpisode: Codable, Hashable, Sendable {
    /// 第几集。没写集号的（有 label）排在有集号的后面，只表示先后
    var number: Int
    var name: String?
    var overview: String?
    var still: String?
    var runtime: Int?
    var file: ExternalFile
    /// 一个文件里有几集的：到第几集为止
    var last: Int?
    /// 没写集号的叫什么：播出日期（「2024-05-06」），或者它自己的名字
    var label: String?
    var state: ExternalState?
}

struct ExternalSeason: Codable, Hashable, Sendable {
    /// 第几季（特别篇是 0）
    var number: Int
    /// Emby / Jellyfin 的季编号
    var key: String?
    var name: String?
    var year: Int?
    var added: String?
    /// 一共几集。episodes 是空的时候（Emby / Jellyfin：点开才去取）靠它
    var count: Int
    var episodes: [ExternalEpisode]
    var poster: String?
    var state: ExternalState?
}

struct ExternalShow: Codable, Hashable, Sendable {
    var key: String
    var title: String
    var original: String?
    var year: Int?
    var tmdb: Int?
    var imdb: String?
    var overview: String?
    var rating: Double?
    var genres: [String]?
    var studios: [ExternalStudio]?
    var people: [ExternalPerson]?
    var images: ExternalImages?
    var added: String?
    /// 媒体服务器上的是空的：点开才问有哪几季
    var seasons: [ExternalSeason]
    /// 没有片名的（见 ExternalMovie.bare）
    var bare: Bool?
    var brief: Bool?
    var opened: Double?
    var trailers: Int?
    var extras: Int?
    var state: ExternalState?
}

/// 电影或者剧（翻一个库、搜索时两样混着来）
enum ExternalTitle: Codable, Hashable, Sendable {
    case movie(ExternalMovie), show(ExternalShow)

    var movie: ExternalMovie? { if case .movie(let m) = self { return m } else { return nil } }
    var show: ExternalShow? { if case .show(let s) = self { return s } else { return nil } }
    var isMovie: Bool { movie != nil }
    var key: String { switch self { case .movie(let m): return m.key; case .show(let s): return s.key } }
    var title: String { switch self { case .movie(let m): return m.title; case .show(let s): return s.title } }
    var original: String? { switch self { case .movie(let m): return m.original; case .show(let s): return s.original } }
    var year: Int? { switch self { case .movie(let m): return m.year; case .show(let s): return s.year } }
    var tmdb: Int? { switch self { case .movie(let m): return m.tmdb; case .show(let s): return s.tmdb } }
    var added: String? { switch self { case .movie(let m): return m.added; case .show(let s): return s.added } }
    var images: ExternalImages? { switch self { case .movie(let m): return m.images; case .show(let s): return s.images } }
    /// 自己拍的、音乐视频
    var isClip: Bool { movie?.clip == true }
    var isBrief: Bool { switch self { case .movie(let m): return m.brief == true; case .show(let s): return s.brief == true } }
}

/// 服务器上的一个合集：点进去当一个库翻（type 是 set）
struct ExternalSet: Hashable, Identifiable, Sendable {
    var root: ExternalRoot
    var poster: String?
    var id: String { root.id }
}

/// 媒体服务器上的一页。next：下一页从第几部起；没有了是 nil
struct ExternalPage: Sendable {
    var titles: [ExternalTitle] = []
    /// 翻的是放合集的那个库
    var sets: [ExternalSet] = []
    var next: Int?
}

/// 翻一个库时怎么排
enum ExternalSort: String, Codable, CaseIterable, Sendable {
    case added, released, rating, name, played, runtime

    /// 平常从小到大：只有片名。别的新的、高的、长的在前
    var isAscending: Bool { self == .name }
}

/// 去问一台媒体服务器「这一部你有没有」
struct ExternalWanted: Hashable, Sendable {
    var isMovie: Bool
    var tmdb: Int?
    /// 叫过的几个名字（中文、原名）：不能按编号问的拿它去搜
    var names: [String]
    var year: Int?

    /// 是不是同一部：两边都有编号的看编号；有一边没有的，名字一样、年份一样（差一年也算：首映和上映常常跨年）
    func isSame(_ t: ExternalTitle) -> Bool {
        guard t.isMovie == isMovie, !t.isClip else { return false }
        if let a = tmdb, let b = t.tmdb, b > 0 { return a == b }
        guard let a = year, let b = t.year, abs(a - b) <= 1 else { return false }
        let mine = Set(names.map(TitleText.bare).filter { !$0.isEmpty })
        return mine.contains(TitleText.bare(t.title)) || t.original.map { mine.contains(TitleText.bare($0)) } ?? false
    }
}

/// 一台服务器的清单：存在本机（不含口令），下次打开先用它
struct ExternalCatalog: Codable, Equatable, Sendable {
    static let current = 1
    var version = ExternalCatalog.current
    var movies: [ExternalMovie] = []
    var shows: [ExternalShow] = []
    /// 不是全部：WebDAV 太多、没收全（见 ExternalLimits）；媒体服务器一向只有最新的一小批和用过的
    var truncated = false
    /// WebDAV：有没有变过的凭据，下次先比它，一样就不用整份重取。没有 = 每次都整份取
    var stamp: String?
    /// 媒体服务器：用过的（在看、想看、下载了）里服务器上已经没有了的（电影的编号，剧的是「tv/编号」）
    var gone: [String]?
    /// 媒体服务器：用过的那几部上次核对是什么时候
    var checked: Double?
    /// WebDAV、文件夹：按第几版规矩认的名字（ExternalNaming.version）
    var naming: Int?

    var isEmpty: Bool { movies.isEmpty && shows.isEmpty }
}

/// 一个文件在清单里归在哪儿：哪一季的第几集；电影是哪一部
struct ExternalSpot: Equatable, Sendable {
    /// 季的路径（ExternalPath.season）；电影没有
    var season: String?
    var episode: Int?
    var last: Int?
    var label: String?
    /// 电影的路径
    var film: String?

    var home: String { season ?? film ?? "" }
}

/// WebDAV、文件夹的清单重收了一遍：文件还是那些（编号是路径的 hash），归到哪一部、哪一季、第几集可能变了
/// （认名字的规矩改了，或者多放进来几个）。进度、想看、下载好的、追剧记的是季和集号，照文件跟过去
struct ExternalShift: Equatable, Sendable {
    /// 问的那几个文件（路径）现在在哪儿
    var spots: [String: ExternalSpot] = [:]
    /// 原来的季、电影到哪儿去了：里面大多数文件去了哪儿就是哪儿。没变的不列
    var moved: [String: String] = [:]
    /// 原来就有的文件挪来挪去，每一季因此多了、少了几集：不是新到的
    var flow: [String: Int] = [:]

    /// wanted：记着进度的、下载了的那几个文件的路径
    init(from old: ExternalCatalog, to new: ExternalCatalog, on server: String, wanted: Set<String>) {
        var now: [String: ExternalSpot] = [:], numbers: [String: Set<Int>] = [:]
        new.places(on: server) { path, spot in
            now[path] = spot
            if let s = spot.season, let n = spot.episode { numbers[s, default: []].insert(n) }
        }
        var votes: [String: [String: Int]] = [:], renumbered = Set<String>(), before: [String: ExternalSpot] = [:]
        old.places(on: server) { path, was in
            if wanted.contains(path) { before[path] = was }
            guard let spot = now[path] else { return }
            votes[was.home, default: [:]][spot.home, default: 0] += 1
            if was.episode != spot.episode { renumbered.insert(was.home) }
            guard was.home != spot.home else { return }
            if was.season != nil { flow[was.home, default: 0] -= 1 }
            if spot.season != nil { flow[spot.home, default: 0] += 1 }
        }
        for (home, to) in votes {
            guard let most = to.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), most.key != home, to[home] ?? 0 < most.value else { continue }
            moved[home] = most.key
        }
        for path in wanted {
            if let s = now[path] { spots[path] = s; continue }
            // 换成了更好的一份、这一份不列了：那一季搬了家、集号没动的，跟着走
            guard let was = before[path], let season = was.season, let to = moved[season], !renumbered.contains(season), let n = was.episode, numbers[to]?.contains(n) == true else { continue }
            spots[path] = ExternalSpot(season: to, episode: n, last: was.last, label: was.label)
        }
        flow = flow.filter { $0.value != 0 }
    }
}

extension ExternalCatalog {
    /// 每一个文件归在哪儿
    func places(on server: String, _ body: (String, ExternalSpot) -> Void) {
        for m in movies {
            let film = ExternalPath.file(server, m.key)
            for f in m.files { body(ExternalPath.file(server, f.key), ExternalSpot(film: film)) }
        }
        for s in shows {
            for n in s.seasons {
                let season = ExternalPath.season(server, s.key, n.number)
                for e in n.episodes { body(ExternalPath.file(server, e.file.key), ExternalSpot(season: season, episode: e.number, last: e.last, label: e.label)) }
            }
        }
    }
}

/// 一台服务器最多收多少：片库是整份放在内存里的，公开的大服务器动辄几万部
enum ExternalLimits {
    static let movies = 6000
    static let shows = 2000
    /// WebDAV 最多翻多少个文件夹、多深
    static let folders = 6000
    static let depth = 8
}

// MARK: - 出错

enum ExternalError: Error, Equatable, Sendable {
    /// 地址写得不对
    case badAddress
    /// 连不上：超时、拒绝连接、域名解析不了、断网
    case unreachable
    /// 系统设置里没给「本地网络」权限
    case localNetworkDenied
    /// 证书不受信任（自签的）。带指纹：问过用户可以记下来
    case untrusted(String)
    /// 用户名或密码不对 / 令牌作废
    case signIn
    /// 登录了但没权限
    case forbidden
    /// 那边不是这种服务器
    case notServer
    /// 文件、文件夹或条目不见了
    case notFound
    /// 服务器报错（5xx、限流）
    case server(Int)
    /// 回来的东西看不懂
    case badResponse
    /// 这种格式放不了（编码名）
    case unsupported(String)
    /// 服务器不让这个账户登录：停用了、锁住了、不许这台设备
    case denied
    /// 还没登录就被挡在外面：防火墙、只许指定的 App；challenged 是要人机验证
    case blocked
    case challenged
    /// 不让这个账户放、不让下载
    case refused
    case noDownload
    /// 现在不让放：同时放的设备到上限了，不在允许的时间里
    case limited
    /// 服务器说没有一份能放的
    case noStream
    /// 服务器搬到了别的地址（带着新的）。原来那条没加密：半路上谁都能改这个跳转，要人看过才跟
    case moved(String)
    /// 朋友分享来的影片，对方停止分享了（expired：只是过了有效期）
    case lent(expired: Bool)
    /// Plex：不在家里时，服务器的主人和看的人都没有相应的订阅
    case away
    /// 服务器的主人把这一次播放停掉了（带着给人看的那句话）
    case ended(String)
    /// 「文件」里的文件夹：现在找不到（硬盘拔了、共享断了、移走了）
    case unplugged
    /// 书签用不了了：要人重新选取一次
    case unpicked
    /// 文件夹还在，里面这部影片没了
    case removed
    /// 影片的内容还没下到这台设备上（iCloud 云盘、别家的网盘）
    case fetching
    case cancelled

    /// 写进诊断记录的：只有是哪一种，没有地址、没有服务器的原话
    var code: String {
        switch self {
        case .badAddress: return "address"
        case .unreachable: return "unreachable"
        case .localNetworkDenied: return "local network denied"
        case .untrusted: return "certificate"
        case .signIn: return "sign-in"
        case .moved: return "moved"
        case .lent(let expired): return expired ? "share expired" : "share ended"
        case .forbidden: return "forbidden"
        case .notServer: return "not a server"
        case .notFound: return "not found"
        case .server(let c): return "http \(c)"
        case .badResponse: return "bad response"
        case .unsupported(let c): return "unsupported \(c)"
        case .denied: return "sign-in denied"
        case .blocked: return "blocked"
        case .challenged: return "challenge"
        case .refused: return "playback refused"
        case .noDownload: return "download refused"
        case .limited: return "stream limit"
        case .noStream: return "no stream"
        case .away: return "remote playback refused"
        case .ended: return "ended by the owner"
        case .unplugged: return "folder not connected"
        case .unpicked: return "folder access lost"
        case .removed: return "file removed"
        case .fetching: return "not on this device"
        case .cancelled: return "cancelled"
        }
    }
}

/// 发请求的那一层。真的在 ExternalHTTP（证书、本地网络、跳转时不把口令带到别的主机）；测试里换成别的
protocol ExternalTransport: Sendable {
    /// 小请求：整个回应收进内存，超过 limit 字节算出错（badResponse）。
    /// 网络层的错换成 ExternalError；HTTP 状态不管（401、404 都照样返回，由调用方看）。
    /// WebDAV 的用户名密码由它带；Emby / Jellyfin 的令牌由调用方放进请求头
    func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
}

/// 登录时报给 Emby / Jellyfin 的「这是哪台设备」
struct ExternalDevice: Sendable {
    var client = "Cuven max"
    var name: String
    var id: String
    var version: String
}

/// 服务器标在时间线上的一处：章节，片头、前情提要、广告、下集预告从哪儿到哪儿，片尾字幕从哪儿起
struct ExternalChapter: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case chapter, introStart, introEnd, credits, recapStart, recapEnd, adStart, adEnd, previewStart, previewEnd }
    var kind: Kind
    /// 第几秒
    var start: Double
    var name: String?
}

/// 要放的那份文件从哪儿取
struct ExternalStream: Sendable {
    /// 原文件的地址（能按 Range 取）；服务器只肯转码时是 nil
    var url: URL?
    /// 取它要带的请求头（只发给这台服务器：跳到别的主机时去掉）
    var headers: [String: String] = [:]
    /// url 本身就是别处的直链时：过期了问服务器再要一个
    var renew: (@Sendable () async throws -> URL?)?
    /// 服务器自己的那几个地址（转码出来的、字幕）要带的。原文件指到别处（网盘直链）时，上面那份是空的，这一份照样有
    var access: [String: String] = [:]
    var container: String
    var size: Int64?
    /// 服务器转码 / 换封装出来的 HLS 主列表（地址里带令牌）；没有是 nil。能直接取原文件的先不问，要用时走 convert
    var transcode: URL?
    /// 请服务器转码：真要用时才去问。明说了不许转码的没有
    var convert: ExternalConversion?
    /// 网速撑不住，请它压到一秒这么多 bit 以内的（ExternalEase）。换音轨时照旧
    var cap: Int?
    /// 画面的动态范围（EmbyTrack.range 的写法）、一秒多少 bit，服务器说的；没说的是 nil
    var range: String?
    var rate: Int64?
    /// 外挂的、或服务器能给出文字的字幕
    var subtitles: [ExternalStreamSubtitle] = []
    /// 报进度用的会话编号
    var playSession: String?
    /// 这一份文件自己的条目编号、媒体源编号：取流、取字幕的地址里用
    var item: String?
    var source: String?
    /// 片库里列着的那个条目：报进度报它（几个版本各是一个条目的服务器上，和 item 不一样）。没有的照 item
    var entry: String?
    /// 整部的时长（秒）
    var duration: Double?
    /// 片头、片尾、章节，按先后。有的服务器打开时不给，放起来以后再问
    var chapters: [ExternalChapter] = []
    /// 文件里有哪几条音轨：服务器转码出来的只有一条，换别的要重新要一份
    var sounds: [ExternalStreamSound] = []
    /// 服务器上的音轨、字幕怎么编号，和它记着人选过哪条（EmbyClient+Tracks）
    var tracks: [ExternalServerTrack] = []
    var picked: ExternalServerPick?

    /// 不是文件，是一份 HLS 列表（.strm 指到 m3u8 的）
    var isList: Bool { container == "hls" && url?.isFileURL == false }

    /// 说不定能转码（问了才知道）
    var mayConvert: Bool { transcode != nil || convert != nil }

    /// 真的能转码：没问过的去问一声
    func converts() async -> Bool {
        if transcode != nil { return true }
        return ((try? await convert?.url()) ?? nil) != nil
    }

    /// 转码的那一份，拿去放。不给转是 nil
    func master() async throws -> URL? {
        if let transcode { return transcode }
        return try await convert?.take()
    }

    /// 服务器没给会话编号的（下载在本机的、它没写的）自己编一个：Emby 4.8 起没有它就不收
    static func newSession() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
}

/// 转码的地址，要用时才问。「能不能转」和真拿去放是前后脚的两下，问到的先留着；拿走了的不给第二次：停掉的那一份服务器不认了
actor ExternalConversion {
    /// 一秒最多多少 bit；nil：画面能不动就不动
    private let ask: @Sendable (Int?) async throws -> URL?
    private var job: Task<URL?, Error>?

    init(_ ask: @escaping @Sendable (Int?) async throws -> URL?) { self.ask = ask }

    /// 压小一点的那一份：每次现要
    nonisolated func eased(_ cap: Int) async throws -> URL? { try await ask(cap) }

    func url() async throws -> URL? {
        let j = job ?? Task { [ask] in try await ask(nil) }
        job = j
        do { return try await j.value } catch {
            if job == j { job = nil }
            throw error
        }
    }

    func take() async throws -> URL? {
        let u = try await url()
        job = nil
        return u
    }
}

struct ExternalStreamSound: Hashable, Sendable {
    /// 在服务器上的编号
    var index: Int
    var lang: String?
    /// 轨道自己的名字
    var name: String?
    var channels: Int?
}

struct ExternalStreamSubtitle: Hashable, Sendable {
    var url: URL
    /// srt / ass / ssa / vtt
    var ext: String
    var lang: String?
    var name: String?
    var forced = false
    var isDefault = false
    /// Cuven 在线找来的，下载时一起存着的（ExternalCopy.Found）：名字原样用
    var isOnline = false
    /// 给听障的人看的（SDH、CC）：连音效也写着
    var isHearing = false
    /// 在服务器上的编号
    var index: Int?
}

/// 服务器列出来的一条（图形的、放不了的也在里面：几条、第几条都要数得对）
struct ExternalServerTrack: Hashable, Sendable {
    var index: Int
    var isAudio: Bool
    /// BCP 47；没写的是 nil
    var lang: String?
    /// 旁边单独的文件，不在影片里面
    var isExternal = false
}

/// 记着的是哪条；字幕的 -1 是关着
struct ExternalServerPick: Hashable, Sendable {
    var audio: Int?
    var subtitle: Int?
}
