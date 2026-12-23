import Foundation

/// 交给 Cuven 云端的东西长什么样、两边怎么合（ExternalCloud 用）。只有数据，不碰网络和界面。
/// 字段名和后台说好了的（watch/ 的 ServerVault），改了两边就对不上

// MARK: 账户数据里的 external：外接影片看到哪儿、想看，和同意、关掉的那一刻

struct CloudExternalEntry: Codable, Equatable, Sendable {
    var path: String
    var name: String
    var title: String
    var subtitle: String?
    var artwork: String?
    var position: Double
    var duration: Double
    var updated: Int64
    var seriesPath: String?
    var episode: Int?
    var queued: Bool?
    var hidden: Bool?

    init(_ e: WatchEntry) {
        path = e.path; name = e.name; title = e.title; subtitle = e.subtitle
        // 用户服务器上的图带着服务器的地址：不往这一份里写，别的设备自己从清单里找
        artwork = e.artwork.flatMap { $0.hasPrefix("https://image.tmdb.org/") ? $0 : nil }
        position = e.position; duration = e.duration; updated = CloudClock.ms(e.updated)
        seriesPath = e.seriesPath; episode = e.episode; queued = e.queued; hidden = e.hidden
    }

    /// 封面这一份里没有的，用本机原来的
    func entry(over old: WatchEntry?) -> WatchEntry {
        WatchEntry(path: path, name: name, title: title, subtitle: subtitle, artwork: artwork ?? old?.artwork, position: position, duration: duration,
                   updated: CloudClock.date(updated), seriesPath: seriesPath, episode: episode, queued: queued, hidden: hidden)
    }

    var finished: Bool { duration > 0 && position / duration >= 0.95 }

    /// 同一刻的两份：拿掉了的那一份算数
    func isNewer(than o: CloudExternalEntry) -> Bool { (updated, hidden == true ? 1 : 0) > (o.updated, o.hidden == true ? 1 : 0) }
}

struct ExternalDoc: Codable, Equatable, Sendable {
    static let current = 1
    var version = ExternalDoc.current
    /// 同意、关掉各是什么时候：后来的那一次算数
    var consent: Int64?
    var withdrawn: Int64?
    /// 同意的是哪一版说明。老版本的 App 不写这一项，重写时也会弄丢它：没有就当第 1 版
    var terms: Int?
    var entries: [CloudExternalEntry] = []
    var removed: [String: Int64] = [:]
    var items: [CloudWatchItem] = []
    var dropped: [String: Int64] = [:]

    init(consent: Int64? = nil, withdrawn: Int64? = nil, terms: Int? = nil) { self.consent = consent; self.withdrawn = withdrawn; self.terms = terms }

    /// 少了哪一项当空的；有却看不懂的抛出去（不能当空的，不然会把云端那份冲掉）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        consent = try c.decodeIfPresent(Int64.self, forKey: .consent)
        withdrawn = try c.decodeIfPresent(Int64.self, forKey: .withdrawn)
        terms = try c.decodeIfPresent(Int.self, forKey: .terms)
        // 新版本写的：别的都可能变了样，只认同意和关掉
        guard version <= Self.current else { return }
        entries = try c.decodeIfPresent([CloudExternalEntry].self, forKey: .entries) ?? []
        removed = try c.decodeIfPresent([String: Int64].self, forKey: .removed) ?? [:]
        items = try c.decodeIfPresent([CloudWatchItem].self, forKey: .items) ?? []
        dropped = try c.decodeIfPresent([String: Int64].self, forKey: .dropped) ?? [:]
    }

    var agreed: Bool { Self.agreed(consent, withdrawn) }
    static func agreed(_ consent: Int64?, _ withdrawn: Int64?) -> Bool { consent.map { $0 > withdrawn ?? 0 } ?? false }

    /// 两份合起来。没同意、关掉了的是空的，只留关掉的那一刻
    static func merge(_ a: ExternalDoc, _ b: ExternalDoc) -> ExternalDoc {
        var out = ExternalDoc(consent: [a.consent, b.consent].compactMap { $0 }.max(), withdrawn: [a.withdrawn, b.withdrawn].compactMap { $0 }.max())
        guard out.agreed else {
            out.consent = nil
            return out
        }
        // 还作数的那几次里同意过的最新一版：老版本的 App 写回来的没有这一项，不能把它弄丢
        out.terms = [a, b].filter { agreed($0.consent, out.withdrawn) }.compactMap(\.terms).max()
        var tombs = a.removed.merging(b.removed) { max($0, $1) }, byPath: [String: CloudExternalEntry] = [:]
        for e in a.entries + b.entries where byPath[e.path].map({ e.isNewer(than: $0) }) ?? true { byPath[e.path] = e }
        var live = byPath.values.filter { $0.updated > tombs[$0.path] ?? Int64.min }
        for e in live { tombs[e.path] = nil }
        if live.count > 500 { live = Array(live.sorted { $0.finished != $1.finished ? $1.finished : $0.updated > $1.updated }.prefix(500)) }
        CloudClock.prune(&tombs)
        out.entries = live.sorted { $0.path < $1.path }
        out.removed = tombs
        let list = CloudMerge.watchlist(WatchlistDoc(items: a.items, removed: a.dropped), WatchlistDoc(items: b.items, removed: b.dropped))
        out.items = list.items
        out.dropped = list.removed
        return out
    }
}

// MARK: 保管的服务器

struct CloudHealth: Codable, Equatable, Sendable {
    /// up / down / signin / blocked / lan / unknown
    var state: String
    /// 从什么时候起（毫秒）
    var since: Int64?
    /// 主要的那条地址不通，云端试过还通的是哪一条（地址的散列，ExternalPath.hash）
    var line: String?
}

struct CloudNews: Codable, Equatable, Sendable {
    var key: String
    var kind: String
    var tmdb: Int?
    var title: String
    var year: Int?
    var added: Int64?
}

/// 一台服务器：交上去的、拿回来的都是它。平时问的那一条里只有编号、种类、名字、时间、状态和新加入的
struct CloudServer: Codable, Equatable, Sendable {
    var id: String?
    var kind: String
    var name: String?
    var base: String?
    var lines: [ExternalLine]?
    var username: String?
    var password: String?
    var token: String?
    var userId: String?
    var serverId: String?
    var version: String?
    var trusted: String?
    var roots: [ExternalRoot]?
    var added: Int64?
    var updated: Int64?
    /// 只有家里连得上的：云端不去查
    var lan: Bool?
    var status: CloudHealth?
    var news: [CloudNews]?
    /// 分享用的那个登录，服务器不认了（只有拿回来的有）
    var relogin: Bool?
    /// 刚拿这个令牌问过，服务器认（只有交上去时写）：云端说过不认的，再用它查
    var proved: Bool?

    init(_ s: ExternalServer, _ secret: ExternalSecret, updated: Int64 = 0) {
        kind = s.kind.rawValue; name = s.name; username = s.username; password = secret.password; token = secret.token
        userId = s.userId; serverId = s.serverId; version = s.version; added = CloudClock.ms(s.added)
        // 后台收多少就交多少：超了的整台都不收
        roots = Array(s.roots.prefix(200)); lines = s.lines.map { Array($0.prefix(10)) }
        // 有几条线路的：写头一条外面连得上的。手机换到哪条快就用哪条，不能换一次就交一次；云端也查得到
        let all = (s.lines ?? []).isEmpty ? [ExternalLine(base: s.base, name: nil, trusted: s.trusted)] : s.lines ?? []
        let one = all.first { !Self.isHome($0) } ?? all[0]
        base = one.base
        trusted = one.trusted ?? (one.base == s.base ? s.trusted : nil)
        lan = Self.isHome(ExternalLine(base: one.base, name: nil, trusted: trusted))
        self.updated = updated
    }

    /// 内容变没变就比它：时间不算
    var mark: String {
        var c = self
        (c.updated, c.proved) = (nil, nil)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return ((try? e.encode(c)).map { ExternalPath.hash(String(decoding: $0, as: UTF8.self)) }) ?? ""
    }

    /// 除了登录换来的那几项（令牌、用户编号、版本）是什么样子
    var bare: String {
        var c = self
        (c.token, c.userId, c.version) = (nil, nil, nil)
        return c.mark
    }

    /// 云端连不上的：家里的地址、直接写 IP 的、证书没有人认的
    static func isHome(_ l: ExternalLine) -> Bool {
        guard l.trusted == nil, let h = URL(string: l.base)?.host?.lowercased(), !h.isEmpty else { return true }
        if h.contains(":") || !h.contains(".") || h.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        return !ExternalAddress.isPlainPublic("http://" + h)
    }

    /// 换设备时照它加回来。看不懂的种类、没有地址的是 nil
    var server: ExternalServer? {
        guard let id, let k = ExternalKind(rawValue: kind), let base, URL(string: base)?.host != nil else { return nil }
        var s = ExternalServer(id: id, kind: k, name: name ?? URL(string: base)?.host ?? base, base: base, username: username ?? "", userId: userId,
                               serverId: serverId, version: version, roots: roots ?? [], trusted: trusted, added: added.map(CloudClock.date) ?? Date())
        s.lines = lines
        return s
    }
}

struct CloudServers: Decodable, Sendable {
    struct Consent: Decodable, Sendable { var at: Int64; var version: Int? }
    /// 一台看不懂的不耽误别的
    private struct One: Decodable {
        var server: CloudServer?
        init(from d: Decoder) throws { server = try? CloudServer(from: d) }
    }

    var consent: Int64?
    /// 同意的是哪一版说明
    var terms: Int?
    var withdrawn: Int64?
    var servers: [CloudServer]
    var removed: [String: Int64]

    private enum Keys: String, CodingKey { case consent, withdrawn, servers, removed }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let agreed = try c.decodeIfPresent(Consent.self, forKey: .consent)
        (consent, terms) = (agreed?.at, agreed?.version)
        withdrawn = try c.decodeIfPresent(Int64.self, forKey: .withdrawn)
        servers = try c.decode([One].self, forKey: .servers).compactMap(\.server)
        removed = try c.decodeIfPresent([String: Int64].self, forKey: .removed) ?? [:]
    }
}

// MARK: 遥测

/// 一件事成没成、多久、哪种格式。没有片名、文件名、地址、用户名
struct CloudEvent: Codable, Equatable, Sendable {
    enum What: String, Codable, Sendable { case login, browse, open, play, download }
    var server: String
    var kind: String
    var version: String?
    var at: Int64
    var what: What
    var ok: Bool
    var ms: Int
    var code: String?
    var how: String?
    var container: String?
    var video: String?
    var audio: String?

    /// 格式的名字只有这几个字：别的（文件名写错成了扩展名）不要
    static func plain(_ s: String?) -> String? {
        guard let s = s?.lowercased(), (1...12).contains(s.count), s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else { return nil }
        return s
    }

    /// 「hvc1.2.4.L153」→ hevc
    static func video(_ codecs: String?) -> String? {
        guard let c = codecs?.lowercased() else { return nil }
        for (tag, name) in [("dvh", "hevc"), ("hvc", "hevc"), ("hev", "hevc"), ("avc", "h264"), ("av01", "av1"), ("dav1", "av1")] where c.contains(tag) { return name }
        return nil
    }
}
