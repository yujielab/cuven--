import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// Plex 账户：在 Plex 自己的网页上登录（App 里不输密码），登录以后列出能看的那几台服务器，每台有自己的令牌和几个地址。
/// 只有这里去 plex.tv；账户的令牌只发给它，不发给服务器（服务器用自己的那一个）
struct PlexAccount: Sendable {
    /// 测试时换成假的那一台
    nonisolated(unsafe) static var home = "https://plex.tv"

    /// 等人登录的那一次
    struct Pin: Sendable, Equatable {
        var id: String
        var code: String
        /// 到什么时候作废
        var until: Date
    }

    let headers: [String: String]
    private let http: ExternalHTTP

    init(headers: [String: String]) {
        self.headers = headers
        http = ExternalHTTP(base: Self.home, login: nil, trusted: nil)
    }

    init(device: ExternalDevice) { self.init(headers: PlexBridge.headers(device, token: nil)) }

    /// 用完要关
    func close() { http.shutdown() }

    // MARK: 登录

    func pin() async throws -> Pin {
        let p: PlexPin = try EmbyClient.decode(try await call("POST", "/api/v2/pins?strong=true", nil))
        guard let code = p.code else { throw ExternalError.badResponse }
        return Pin(id: p.id, code: code, until: Date().addingTimeInterval(min(max(p.lasts ?? 900, 60), 1800)))
    }

    /// 请人去登录的那一页
    static func page(_ p: Pin, _ headers: [String: String]) -> URL? {
        let q = [("clientID", headers["X-Plex-Client-Identifier"] ?? ""), ("code", p.code), ("context[device][product]", headers["X-Plex-Product"] ?? ""),
                 ("context[device][platform]", headers["X-Plex-Platform"] ?? ""), ("context[device][device]", headers["X-Plex-Device"] ?? "")]
        return URL(string: "https://app.plex.tv/auth#?" + q.map { "\(EmbyClient.escape($0.0))=\(EmbyClient.escape($0.1))" }.joined(separator: "&"))
    }

    func page(_ p: Pin) -> URL? { Self.page(p, headers) }

    /// 人登录好了没有：好了的是账户的令牌，还没有是 nil；这一次作废了抛 signIn
    func claimed(_ p: Pin) async throws -> String? {
        do { return (try EmbyClient.decode(try await call("GET", "/api/v2/pins/\(EmbyClient.escape(p.id))", nil)) as PlexPin).token } catch ExternalError.notFound { throw ExternalError.signIn }
    }

    /// 网页开着的时候隔一会儿问一次（wait 秒），到作废为止。断一下、忙一下的接着问；一直连不上的不等
    func wait(_ p: Pin, every wait: Double = 2) async throws -> String {
        var bad = 0
        while Date() < p.until {
            do { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) } catch { throw ExternalError.cancelled }
            do {
                if let t = try await claimed(p) { return t }
                bad = 0
            } catch let e as ExternalError {
                switch e {
                case .unreachable, .server, .badResponse:
                    bad += 1
                    if bad >= 15 { throw e }
                default: throw e
                }
            }
        }
        throw ExternalError.signIn
    }

    // MARK: 登录以后

    /// 是谁：编号和名字
    func user(_ token: String) async throws -> (id: String, name: String) {
        let u: PlexUser = try EmbyClient.decode(try await call("GET", "/api/v2/user", token))
        return (u.id, u.name)
    }

    /// 能看的那几台：自己的在前
    func servers(_ token: String) async throws -> [PlexServer] {
        let l: [PlexServerSlot] = try EmbyClient.decode(try await call("GET", "/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1", token))
        let all = l.compactMap(\.server)
        return all.filter(\.isOwned) + all.filter { !$0.isOwned }
    }

    /// 让账户的令牌作废（最后一台 Plex 服务器移除时）。连不上就算了
    func leave(_ token: String) async { _ = try? await call("DELETE", "/api/v2/users/signout", token) }

    private func call(_ method: String, _ path: String, _ token: String?) async throws -> Data {
        guard let u = URL(string: Self.home + path) else { throw ExternalError.badAddress }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.httpMethod = method
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if let token { r.setValue(token, forHTTPHeaderField: "X-Plex-Token") }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        let (d, res) = try await http.send(r, limit: 4 << 20)
        if let e = EmbyClient.problem(res.statusCode) { throw e }
        return d
    }
}

private struct PlexPin: Decodable {
    var id: String, code: String?, token: String?, lasts: Double?
    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let i = f.text("id") else { throw ExternalError.badResponse }
        id = i
        code = f.text("code"); token = f.text("authToken"); lasts = f.number("expiresIn")
    }
}

private struct PlexUser: Decodable {
    var id: String, name: String
    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let i = f.text("uuid") ?? f.text("id") else { throw ExternalError.badResponse }
        id = i
        name = f.text("friendlyName") ?? f.text("username") ?? f.text("title") ?? ""
    }
}

private struct PlexServerSlot: Decodable {
    var server: PlexServer?
    init(from d: Decoder) throws { server = try? PlexServer(from: d) }
}

/// 账户能看的一台服务器
struct PlexServer: Decodable, Identifiable, Sendable, Equatable {
    /// machineIdentifier
    var id: String, name: String, version: String?, token: String
    /// 是自己的；朋友共享来的写着是谁的
    var isOwned: Bool, owner: String?
    var connections: [Connection]

    struct Connection: Decodable, Sendable, Equatable {
        var uri: String, address: String?, port: Int?, isLocal: Bool, isRelay: Bool
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            guard let u = f.text("uri"), URL(string: u)?.host != nil else { throw ExternalError.badResponse }
            uri = u
            address = f.text("address"); port = f.int("port"); isLocal = f.on("local"); isRelay = f.on("relay")
        }
    }

    private var securely: Bool, isNear: Bool

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        // 播放器、控制器也列在这里
        guard (f.text("provides") ?? "").split(separator: ",").contains("server"), let i = f.text("clientIdentifier"), let t = f.text("accessToken") else { throw ExternalError.badResponse }
        (id, token) = (i, t)
        name = f.text("name") ?? ""; version = f.text("productVersion"); isOwned = f.on("owned"); owner = f.text("sourceTitle")
        securely = f.on("httpsRequired"); isNear = f.on("publicAddressMatches")
        connections = f.list("connections", most: 40)
    }

    /// 几条线路，最该用的在前：家里的、外网的，Plex 中转的最后（只有 2 Mbps）。
    /// 别人家的内网地址在这儿连不上，不列，除非这会儿就在同一个网络里。家里的路由器有时不让域名指到内网，留一条直接写 IP 的
    var lines: [ExternalLine] {
        let near = isOwned || isNear
        func tidy(_ u: String) -> String { u.hasSuffix("/") ? String(u.dropLast()) : u }
        func safe(_ c: Connection) -> Bool { c.uri.lowercased().hasPrefix("https:") }
        let home = near ? connections.filter { $0.isLocal && !$0.isRelay } : []
        var out = home.filter(safe).map { ExternalLine(base: tidy($0.uri)) }
        // 明文只在自己家的内网里走：令牌不能明着经过外面
        out += home.filter { !safe($0) && Self.isHome($0.uri) }.map { ExternalLine(base: tidy($0.uri)) }
        if !securely {
            out += home.compactMap { c in c.address.flatMap { a in a.contains(":") || !Self.isPrivate(a) ? nil : ExternalLine(base: "http://\(a):\(c.port ?? 32400)") } }
        }
        out += connections.filter { !$0.isLocal && !$0.isRelay && safe($0) }.map { ExternalLine(base: tidy($0.uri)) }
        out += connections.filter { $0.isRelay && safe($0) }.map { ExternalLine(base: tidy($0.uri), name: Self.relay) }
        var seen = Set<String>()
        return out.filter { seen.insert($0.base).inserted }
    }

    /// 中转那条的名字：产品自己的叫法，两种语言一样
    static let relay = "Plex Relay"

    // MARK: 地址

    /// 「192-168-1-10.<一串>.plex.direct」里写着的 IP；别的原样
    static func host(_ base: String) -> String {
        let h = (URL(string: base)?.host ?? "").lowercased()
        guard h.hasSuffix(".plex.direct"), let first = h.split(separator: ".").first else { return h }
        let four = first.split(separator: "-", omittingEmptySubsequences: false)
        return four.count == 4 && four.allSatisfy { Int($0) != nil } ? four.joined(separator: ".") : first.replacingOccurrences(of: "-", with: ":")
    }

    static func isPrivate(_ host: String) -> Bool {
        // 100.64 那一段是虚拟内网（Tailscale），Plex 当成外面的
        !host.hasPrefix("100.") && !ExternalAddress.isPlainPublic("http://" + (host.contains(":") ? "[\(host)]" : host))
    }

    static func isHome(_ base: String) -> Bool { isPrivate(host(base)) }

    // MARK: 哪条通

    /// 一起问，编号对得上的里面取最靠前的；已经有一条通了的，再等更靠前的 grace 秒。一条都不通是 nil
    static func reach(_ lines: [ExternalLine], machine: String, patience: Double = 6, grace: Double = 1.2) async -> ExternalLine? {
        guard !lines.isEmpty else { return nil }
        var said = [Bool?](repeating: nil, count: lines.count)
        return await withTaskGroup(of: (Int, Bool)?.self) { g in
            for (i, l) in lines.enumerated() { g.addTask { (i, await answers(l, machine, patience)) } }
            var waiting = false
            while let r = await g.next() {
                guard let r else { break }
                said[r.0] = r.1
                guard let best = said.firstIndex(of: true) else { if said.allSatisfy({ $0 != nil }) { break }; continue }
                if said[..<best].allSatisfy({ $0 != nil }) { break }
                if !waiting {
                    waiting = true
                    g.addTask { try? await Task.sleep(nanoseconds: UInt64(grace * 1e9)); return nil }
                }
            }
            g.cancelAll()
            return said.firstIndex(of: true).map { lines[$0] }
        }
    }

    private static func answers(_ l: ExternalLine, _ machine: String, _ patience: Double) async -> Bool {
        let http = ExternalHTTP(base: l.base, login: nil, trusted: nil)
        defer { http.shutdown() }
        return (try? await identity(l.base, http, patience).id) == machine
    }

    /// 不用登录就能问的那一条：是哪台、什么版本。不带令牌
    static func identity(_ base: String, _ http: ExternalTransport, _ patience: Double = 10) async throws -> (id: String, version: String) {
        guard let u = URL(string: base + "/identity") else { throw ExternalError.badAddress }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patience)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        let (d, res) = try await http.send(r, limit: 1 << 16)
        if let e = EmbyClient.problem(res.statusCode) { throw e == .forbidden || e == .signIn ? ExternalError.blocked : e == .notFound ? .notServer : e }
        guard let box: PlexIdentity = try? EmbyClient.decode(d) else { throw ExternalError.notServer }
        return (box.id, box.version)
    }

    // MARK: 收进来

    /// 连上了的一台，照别的服务器那样收进来。口令那一格放账户的令牌：服务器的令牌不认了，拿它再要一个（PlexBridge.signIn）
    func draft(_ line: ExternalLine, account: String, user: (id: String, name: String), device: ExternalDevice) -> ExternalConnect.Draft {
        var s = ExternalServer(id: ExternalPath.serverID(kind: .plex, base: line.base, username: user.name, serverId: id), kind: .plex, name: name.isEmpty ? Self.host(line.base) : name,
                               base: line.base, username: user.name, userId: user.id, serverId: id, version: version)
        s.lines = lines.count > 1 ? lines : nil
        s.policy = ExternalPolicy(plays: true, downloads: false, converts: true)
        let secret = ExternalSecret(password: account, token: token)
        return ExternalConnect.Draft(server: s, secret: secret, http: ExternalHTTP(server: s, secret: secret), device: device)
    }
}

private struct PlexIdentity: Decodable {
    var id: String, version: String
    private struct Box: Decodable {
        var id: String?, version: String?
        init(from d: Decoder) throws { let f = try EmbyFields(d); id = f.text("machineIdentifier"); version = f.text("version") }
    }
    init(from d: Decoder) throws {
        guard let b: Box = try EmbyFields(d).one("MediaContainer"), let i = b.id else { throw ExternalError.notServer }
        (id, version) = (i, b.version ?? "")
    }
}
