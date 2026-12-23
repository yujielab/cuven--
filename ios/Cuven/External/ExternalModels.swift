import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 外接影片库：用户在「我的」里自己加的 WebDAV / Emby / Jellyfin 服务器，里面的电影和剧集并进片库。
/// 这个文件只有数据（只用 Foundation，Linux 上能单独编出来测）；连服务器的在 WebDAVClient / EmbyClient，
/// 并进片库的在 ExternalStore，播放的在 ExternalPlayback。
///
/// 口令只放钥匙串（ExternalVault），不进 UserDefaults、不进缓存、不进日志，也不同步。
/// 外接的影片只在这台设备和用户自己的服务器之间走：地址、路径都不发给 Cuven 的服务器
enum ExternalKind: String, Codable, CaseIterable, Sendable {
    case webdav, emby, jellyfin

    /// 产品名，两种语言一样
    var title: String {
        switch self {
        case .webdav: return "WebDAV"
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        }
    }

    /// Emby 和 Jellyfin 的接口同出一源：有账户、有现成的资料、能在服务器上转码
    var isMediaServer: Bool { self != .webdav }
}

/// 要收进来的一个媒体库（Emby / Jellyfin）或一个文件夹（WebDAV）
struct ExternalRoot: Codable, Hashable, Identifiable, Sendable {
    /// Emby / Jellyfin：媒体库编号；WebDAV：文件夹在服务器上的路径（没编码过的，以 / 开头，结尾没有 /）
    var id: String
    var name: String
    /// Emby / Jellyfin 的 CollectionType：movies / tvshows / mixed…；WebDAV 没有
    var type: String?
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
}

/// 外接影片的路径：「ext:<服务器编号>/<影片在服务器里的编号>」。不以 / 开头，片库自己的路径都以 / 开头，一眼分得开；
/// 不带 #（LibMoves 拿它分目录和剧集）。剧集的一季：「ext:<服务器编号>/tv/<剧的编号>/<第几季>」
enum ExternalPath {
    static let prefix = "ext:"

    static func isExternal(_ path: String) -> Bool { path.hasPrefix(prefix) }
    static func isExternal(_ path: String?) -> Bool { path.map { $0.hasPrefix(prefix) } ?? false }

    static func file(_ server: String, _ key: String) -> String { "\(prefix)\(server)/\(key)" }
    static func season(_ server: String, _ show: String, _ season: Int) -> String { "\(prefix)\(server)/tv/\(show)/\(season)" }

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
}

struct ExternalPerson: Codable, Hashable, Sendable {
    var name: String
    var role: String?
    var image: String?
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
    var people: [ExternalPerson]?
    var images: ExternalImages?
    /// 收进服务器的时间（ISO 8601）
    var added: String?
    var files: [ExternalFile]
}

struct ExternalEpisode: Codable, Hashable, Sendable {
    var number: Int
    var name: String?
    var overview: String?
    var still: String?
    var runtime: Int?
    var file: ExternalFile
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
    var people: [ExternalPerson]?
    var images: ExternalImages?
    var added: String?
    var seasons: [ExternalSeason]
}

/// 一台服务器的清单：存在本机（不含口令），下次打开先用它
struct ExternalCatalog: Codable, Equatable, Sendable {
    static let current = 1
    var version = ExternalCatalog.current
    var movies: [ExternalMovie] = []
    var shows: [ExternalShow] = []
    /// 太多、没收全（见 ExternalLimits）
    var truncated = false
    /// 服务器那边有没有变过的凭据：下次先比它，一样就不用整份重取。没有 = 每次都整份取
    var stamp: String?

    var isEmpty: Bool { movies.isEmpty && shows.isEmpty }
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
    case cancelled

    /// 写进诊断记录的：只有是哪一种，没有地址、没有服务器的原话
    var code: String {
        switch self {
        case .badAddress: return "address"
        case .unreachable: return "unreachable"
        case .localNetworkDenied: return "local network denied"
        case .untrusted: return "certificate"
        case .signIn: return "sign-in"
        case .forbidden: return "forbidden"
        case .notServer: return "not a server"
        case .notFound: return "not found"
        case .server(let c): return "http \(c)"
        case .badResponse: return "bad response"
        case .unsupported(let c): return "unsupported \(c)"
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

/// 要放的那份文件从哪儿取
struct ExternalStream: Sendable {
    /// 原文件的地址（能按 Range 取）；服务器只肯转码时是 nil
    var url: URL?
    /// 取它要带的请求头（只发给这台服务器：跳到别的主机时去掉）
    var headers: [String: String] = [:]
    /// 服务器自己的那几个地址（转码出来的、字幕）要带的。原文件指到别处（网盘直链）时，上面那份是空的，这一份照样有
    var access: [String: String] = [:]
    var container: String
    var size: Int64?
    /// 服务器转码 / 换封装出来的 HLS 主列表（地址里带令牌）；没有是 nil
    var transcode: URL?
    /// 外挂的、或服务器能给出文字的字幕
    var subtitles: [ExternalStreamSubtitle] = []
    /// 报进度用的会话编号
    var playSession: String?
    var item: String?
    var source: String?
    /// 整部的时长（秒）
    var duration: Double?
}

struct ExternalStreamSubtitle: Hashable, Sendable {
    var url: URL
    /// srt / ass / ssa / vtt
    var ext: String
    var lang: String?
    var name: String?
    var forced = false
    var isDefault = false
}
