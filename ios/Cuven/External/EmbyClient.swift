import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// Emby 和 Jellyfin 的客户端。Jellyfin 是从 Emby 3.5 分出来的，接口同出一源，一份代码都能用；不一样的地方写在各自用到的那一处。
/// 这里管认服务器、登录、发请求；翻库和找片在 +Browse，用过的那几部在 +Kept，文件名和规格在 +Names，取流和报进度在 +Stream，回应怎么解在 +Wire。
///
/// 地址、证书、跳转归 transport；令牌由这里放进请求头。出错一律抛 ExternalError（取消也是：.cancelled）
struct EmbyClient: Sendable {
    var kind: ExternalKind
    /// 结尾没有 /。Emby 带着 /emby，反代放在子目录里的带着那一段（identify 给出来的就是）
    var base: String
    var transport: ExternalTransport
    var device: ExternalDevice
    var userId: String?
    var token: String?
    /// 这个账户能做什么（ExternalStore 建的时候带上）：不许转码的不去问转码
    var policy: ExternalPolicy?
    /// 上次问到的：藏起来过几个库没有（这次没问成时用）
    var hid: Bool?
    /// 问到了用户自己的那一份（权限、藏没藏库）：交给 ExternalStore 记着
    var heard: (@Sendable (EmbyUser) -> Void)?
    /// 只是仿着 Emby 的接口写的（ExternalServer.loose）：不认的条件当没看见，回一批不相干的。
    /// 按编号问的改成一部部单独取；收藏、年份自己核对；类型拿编号筛（用户的公益服就是这样，2026-12-23 实测）
    var loose = false
    /// 一页页取清单时服务器忙、断了一下：隔这么多秒再试，往后翻倍
    var patience: Double = 1

    init(kind: ExternalKind, base: String, transport: ExternalTransport, device: ExternalDevice, userId: String? = nil, token: String? = nil) {
        self.kind = kind; self.transport = transport; self.device = device; self.userId = userId; self.token = token
        var b = base
        while b.hasSuffix("/") { b.removeLast() }
        self.base = b
    }

    // MARK: 认服务器

    struct Identity: Sendable, Equatable {
        /// 它其实是哪一种：当成 Emby 填进来的 Jellyfin 也认得出
        var kind: ExternalKind
        /// 往后都用这个：/emby、反代的那一段补好了，http 跳到 https 的已经是 https
        var base: String
        var name: String
        var serverId: String
        var version: String
    }

    /// 不用登录就能问的那一条。两种都不是抛 notServer；网络层的错（连不上、证书）原样抛
    static func identify(_ base: String, kind: ExternalKind, transport: ExternalTransport, device: ExternalDevice) async throws -> Identity {
        if kind == .plex {
            let i = try await PlexIdentity.ask(base, transport)
            return Identity(kind: .plex, base: base, name: "", serverId: i.id, version: i.version)
        }
        let probe = EmbyClient(kind: kind, base: base, transport: transport, device: device)
        let bare = probe.base.lowercased().hasSuffix("/emby") ? String(probe.base.dropLast(5)) : probe.base
        // Emby 自家的客户端都走 /emby，前面的反代规则也照这个写；Jellyfin 没有这一段
        var queue = kind == .jellyfin ? [bare, bare + "/emby"] : [bare + "/emby", bare]
        var seen = Set<String>(), worst = ExternalError.notServer, i = 0
        while i < queue.count, seen.count < 6 {
            let b = queue[i]
            i += 1
            guard seen.insert(b).inserted else { continue }
            let (data, res) = try await probe.ask(b, "/System/Info/Public")
            let landed = res.url?.absoluteString ?? ""
            if (200..<300).contains(res.statusCode), let info = try? JSONDecoder().decode(EmbyInfo.self, from: data), !info.id.isEmpty {
                var id = Identity(kind: try await probe.sort(info, b), base: moved(b, landed, "/System/Info/Public") ?? b,
                                  name: info.name ?? URL(string: b)?.host ?? "", serverId: info.id, version: info.version ?? "")
                // Emby 带着 /emby 用；Jellyfin 12 起没有这一段了，10.x 认也不用，不然它一升级就连不上了
                let tail = id.base.lowercased().hasSuffix("/emby"), other = tail ? String(id.base.dropLast(5)) : id.base + "/emby"
                if tail == (id.kind == .jellyfin), !seen.contains(other), let again = try? await probe.ask(other, "/System/Info/Public"),
                   again.1.statusCode == 200, (try? JSONDecoder().decode(EmbyInfo.self, from: again.0))?.id == info.id { id.base = other }
                return id
            }
            // 防火墙、只许指定的 App、人机验证：不是地址写错了
            if Self.isChallenge(res) { worst = .challenged } else if res.statusCode == 401 || res.statusCode == 403 { worst = .blocked }
            else if let e = problem(res.statusCode), case .server = e { worst = e }
            // 设了「基本 URL」的 Jellyfin：不认识的地址一律跳到 /jellyfin/web/，从那儿看得出真正的前缀
            if let web = moved(b, landed, "/web") { queue.insert(web, at: i) }
        }
        throw worst
    }

    private func ask(_ base: String, _ path: String) async throws -> (Data, HTTPURLResponse) {
        guard let u = URL(string: base + path) else { throw ExternalError.badAddress }
        return try await send(request(u, "GET", timeout: 10), limit: 1 << 20)
    }

    /// 跟着跳转最后停在哪儿：去掉 tail 往后的就是服务器真正的地址。没跳是 nil。
    /// 从明文跳到别的主机不跟：半路上谁都能改这个跳转，密码不能跟着去
    private static func moved(_ base: String, _ landed: String, _ tail: String) -> String? {
        let path = landed.prefix { $0 != "?" && $0 != "#" }
        guard let r = path.range(of: tail, options: [.caseInsensitive, .backwards]) else { return nil }
        let to = String(path[..<r.lowerBound])
        guard to.lowercased() != base.lowercased(), let a = URL(string: base), let b = URL(string: to), let host = b.host, !host.isEmpty else { return nil }
        guard a.host?.lowercased() == host.lowercased() || a.scheme?.lowercased() == "https" else { return nil }
        return a.scheme?.lowercased() == "https" && b.scheme?.lowercased() != "https" ? nil : to
    }

    private func sort(_ info: EmbyInfo, _ base: String) async throws -> ExternalKind {
        let product = (info.product ?? "").lowercased()
        if product.contains("jellyfin") { return .jellyfin }
        if product.contains("emby") { return .emby }
        // Emby 不写产品名，版本是 4.x；Jellyfin 从 10 起。拿不准的再问一句（回的是产品名）
        if let major = info.version?.split(separator: ".").first.flatMap({ Int($0) }), major < 10 { return .emby }
        let (d, _) = try await ask(base, "/System/Ping")
        return String(decoding: d.prefix(200), as: UTF8.self).lowercased().contains("jellyfin") ? .jellyfin : .emby
    }

    // MARK: 登录

    /// 用户名密码换令牌。Jellyfin 上同一台设备、同一个用户再登录一次，前一个令牌当场作废：换来的要马上存、各处都换成新的
    func signIn(username: String, password: String) async throws -> (userId: String, token: String, policy: ExternalPolicy?) {
        var c = self
        c.token = nil
        guard let u = URL(string: base + "/Users/AuthenticateByName") else { throw ExternalError.badAddress }
        let (d, res) = try await c.send(c.request(u, "POST", timeout: 30, body: try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])), limit: Self.small)
        if let e = Self.refusal(res, d) { throw e }
        let r: EmbySignIn = try Self.decode(d)
        guard let user = r.user, let token = r.token, !user.isEmpty, !token.isEmpty else { throw ExternalError.badResponse }
        return (user, token, r.policy)
    }

    func account() throws -> String {
        guard let u = userId, !u.isEmpty, let t = token, !t.isEmpty else { throw ExternalError.signIn }
        return Self.escape(u)
    }

    // MARK: 请求头

    /// 每个请求都带。Jellyfin 12 起只认标准的 Authorization，别的写法一律 401；
    /// Emby 的老版本和它前面的反代脚本认的是 X-Emby-Token，两种都给
    var headers: [String: String] {
        if kind == .plex { return PlexIdentity.headers(device, token: token) }
        var v = "MediaBrowser Client=\"\(Self.quoted(device.client))\", Device=\"\(Self.quoted(device.name))\", "
            + "DeviceId=\"\(Self.quoted(device.id))\", Version=\"\(Self.quoted(device.version))\""
        if let t = token, !t.isEmpty { v += ", Token=\"\(Self.quoted(t))\"" }
        var h = ["Authorization": v]
        if kind != .jellyfin {
            h["X-Emby-Authorization"] = v
            if let t = token, !t.isEmpty { h["X-Emby-Token"] = t }
        }
        return h
    }

    /// 引号里的值：两家都按百分号编码解。只编非编不可的——Emby 不解客户端的名字，全编了控制台里会显示「Cuven%20max」
    static func quoted(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            if b > 0x1F, b < 0x7F, !"%\"\\,+".utf8.contains(b) { out.unicodeScalars.append(Unicode.Scalar(b)) } else { out += percent(b) }
        }
        return out
    }

    /// 放进路径、查询串里的值
    static func escape(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: out.unicodeScalars.append(Unicode.Scalar(b))
            default: out += percent(b)
            }
        }
        return out
    }

    private static func percent(_ b: UInt8) -> String { "%" + (b < 16 ? "0" : "") + String(b, radix: 16, uppercase: true) }

    // MARK: 发请求

    /// 一页清单带着每部的音视频轨和演员，大的有十几 MB；别的回应都很小
    static let large = 64 << 20, small = 8 << 20

    private func request(_ url: URL, _ method: String, timeout: Double, body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = method
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    private func send(_ r: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        do {
            try Task.checkCancellation()
            return try await transport.send(r, limit: limit)
        } catch let e as ExternalError { throw e } catch is CancellationError { throw ExternalError.cancelled } catch {
            throw (error as? URLError)?.code == .cancelled ? ExternalError.cancelled : ExternalError.unreachable
        }
    }

    /// path 从 base 往后写。turns：服务器忙、断了一下时一共试几次（只有取清单的才多试）。
    /// brisk：人在等着放片：只在服务器说忙时再试，最多等 10 秒；500 不试（Emby 拿它表示片子没了）
    @discardableResult
    func call(_ method: String, _ path: String, _ query: [(String, String)] = [], body: [String: Any]? = nil,
              limit: Int = small, timeout: Double = 30, turns: Int = 1, brisk: Bool = false) async throws -> Data {
        try await reply(method, path, query, body: body, limit: limit, timeout: timeout, turns: turns, brisk: brisk).0
    }

    func reply(_ method: String, _ path: String, _ query: [(String, String)] = [], body: [String: Any]? = nil,
               limit: Int = small, timeout: Double = 30, turns: Int = 1, brisk: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let q = query.map { "\($0.0)=\(Self.escape($0.1))" }.joined(separator: "&")
        guard let u = URL(string: base + path + (q.isEmpty ? "" : "?" + q)) else { throw ExternalError.badAddress }
        let r = request(u, method, timeout: timeout, body: try body.map { try JSONSerialization.data(withJSONObject: $0) })
        var wait = patience
        for turn in 1... {
            var asked: Double?
            do {
                let (d, res) = try await send(r, limit: limit)
                guard let e = Self.isChallenge(res) ? .challenged : res.statusCode == 403 && Self.isBarred(String(decoding: d.prefix(600), as: UTF8.self)) ? .blocked : Self.problem(res.statusCode) else { return (d, res) }
                asked = res.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                throw e
            } catch let e as ExternalError {
                switch e {
                case .unreachable, .server: break
                default: throw e
                }
                // 让等太久的不等：先交差，下次再来
                guard turn < turns, (asked ?? 0) <= (brisk ? 10 : 30), !brisk || (e != .unreachable && e != .server(500)) else { throw e }
            }
            do { try await Task.sleep(nanoseconds: UInt64(max(asked ?? 0, wait) * 1e9)) } catch { throw ExternalError.cancelled }
            wait *= 2
        }
        throw ExternalError.unreachable
    }

    /// 状态码换成错；2xx 是 nil
    static func problem(_ code: Int) -> ExternalError? {
        switch code {
        case 200..<300: return nil
        case 401: return .signIn
        case 403: return .forbidden
        case 404, 410: return .notFound
        case 429, 500...: return .server(code)
        default: return .badResponse        // 没跟着走的跳转、400：问的和答的对不上
        }
    }

    static func decode<T: Decodable>(_ d: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: d) } catch { throw ExternalError.badResponse }
    }
}
