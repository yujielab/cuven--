import Foundation

/// 添加一台服务器：把人手打的地址变成一台真的服务器（协议、端口、/emby、/dav 都可以不写），再登录。
/// 只管连，不管界面（ExternalServersView）；Linux 上拿真的 Emby、Jellyfin、WebDAV 测
enum ExternalConnect {
    /// 找到了、还没登录的服务器
    struct Found: Equatable, Sendable {
        /// 它其实是哪一种：当成 Emby 填进来的 Jellyfin 也认得出
        var kind: ExternalKind
        var base: String
        var name: String
        var serverId: String?
        var version: String?
        var trusted: String?

        /// 没加密、又在外网上：密码会明文经过沿途的网络，登录前先问一句
        var exposed: Bool { ExternalAddress.isPlainPublic(base) }
    }

    /// 登录好了、还没收进来的服务器：挑媒体库、文件夹那一步用它自己的连接
    struct Draft: Sendable {
        var server: ExternalServer
        var secret: ExternalSecret
        let http: ExternalHTTP
        let device: ExternalDevice
        /// 令牌是从正在用的那台带过来的（ExternalStore.carried）：没收进来也不能让它作废
        var isCarried = false

        /// 有哪些媒体库；WebDAV 是一个文件夹里的文件夹（nil = 最上面那一层）
        func roots(in folder: String? = nil) async throws -> [ExternalRoot] {
            guard server.kind.isMediaServer else { return try await WebDAVClient(base: server.base, transport: http).folders(in: folder) }
            return try await EmbyClient(kind: server.kind, base: server.base, transport: http, device: device,
                                        userId: server.userId, token: secret.token).libraries()
        }

        /// 没收进来：登录换来的令牌在服务器那边也作废
        func discard() {
            let me = self
            Task {
                if me.server.kind.isMediaServer, !me.isCarried {
                    await EmbyClient(kind: me.server.kind, base: me.server.base, transport: me.http, device: me.device,
                                     userId: me.server.userId, token: me.secret.token).signOut()
                }
                me.http.shutdown()
            }
        }

        func close() { http.shutdown() }
    }

    /// 一个地址最多等多久；已经有一个通了以后，更该用的（加密的、端口更像的）再等多久
    private static let patience = 12.0, grace = 2.5

    /// 几种写法一起试，用最该用的那个
    static func find(_ kind: ExternalKind, address: String, trusted: String? = nil, device: ExternalDevice) async throws -> Found {
        let list = ExternalAddress.candidates(address, kind: kind)
        guard !list.isEmpty else { throw ExternalError.badAddress }
        var answers = [Result<Found, ExternalError>?](repeating: nil, count: list.count)
        await withTaskGroup(of: (at: Int, answer: Result<Found, ExternalError>)?.self) { g in
            for (i, base) in list.enumerated() {
                g.addTask { (i, await probe(kind, base, trusted: trusted, device: device)) }
            }
            var waiting = false
            while let r = await g.next() {
                guard let r else { break }                        // 等够了
                answers[r.at] = r.answer
                guard let best = answers.firstIndex(where: { (try? $0?.get()) != nil }) else { continue }
                if answers[..<best].allSatisfy({ $0 != nil }) { break }
                if !waiting {
                    waiting = true
                    g.addTask { try? await Task.sleep(nanoseconds: UInt64(grace * 1e9)); return nil }
                }
            }
            g.cancelAll()
        }
        guard !Task.isCancelled else { throw ExternalError.cancelled }
        var problems: [ExternalError] = []
        for case .failure(let e)? in answers { problems.append(e) }
        let worst = problems.min { rank($0) < rank($1) } ?? .unreachable
        if let found = answers.lazy.compactMap({ try? $0?.get() }).first {
            // 加密的那边是自签证书：宁可问一句信不信任，也不让密码明文走外网
            if found.exposed, case .untrusted = worst { throw worst }
            return found
        }
        throw worst
    }

    /// 用户名密码对不对；对了就是一台能收进来的服务器。WebDAV 两样都空着 = 不用登录的
    static func signIn(_ f: Found, username: String, password: String, device: ExternalDevice) async throws -> Draft {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = ExternalServer(id: ExternalPath.serverID(kind: f.kind, base: f.base, username: user, serverId: f.serverId), kind: f.kind,
                               name: f.name, base: f.base, username: user, serverId: f.serverId, version: f.version, trusted: f.trusted)
        var secret = ExternalSecret(password: password, token: nil)
        let http = ExternalHTTP(server: s, secret: secret)
        do {
            if f.kind.isMediaServer {
                let r = try await limited(30) {
                    try await EmbyClient(kind: f.kind, base: f.base, transport: http, device: device).signIn(username: user, password: password)
                }
                s.userId = r.userId
                s.policy = r.policy
                secret.token = r.token
            } else {
                try await limited(30) { try await WebDAVClient(base: f.base, transport: http).check() }
            }
        } catch {
            // 登录的那一下被指到了别的主机：密码不跟着去，把新地址给人看过再说
            let to = f.kind.isMediaServer ? http.takeStray() : nil
            http.shutdown()
            if let to { throw ExternalError.moved(to) }
            throw plain(error)
        }
        return Draft(server: s, secret: secret, http: http, device: device)
    }

    // MARK: 「文件」里的文件夹

    /// 选取器给的那个文件夹：记下书签就能收进来，没有地址、没有登录。known：已经加过的几个，挑的是同一个的，编号、名字、挑过的都照旧
    static func folder(_ url: URL, gate: FolderGate = FolderSystem.gate, known: [(server: ExternalServer, bookmark: Data)] = [], device: ExternalDevice) async throws -> Draft {
        let got: (mark: Data, seed: String, name: String)
        do {
            got = try await FolderLane().run(within: 30) { _ in
                let spot = FolderSpot(url, gate)
                return try withExtendedLifetime(spot) { (try gate.bookmark(url), gate.seed(url), gate.name(url)) }
            }
        } catch { throw error as? ExternalError ?? (error is CancellationError ? .cancelled : .unpicked) }
        var host = ExternalPath.hash("folder|" + got.seed), s: ExternalServer?
        let name = got.name.replacingOccurrences(of: "/", with: ":")
        // 编号对得上的先问。改过名、换了地方挂的，编号对不上：照书签找一遍。没插着的那几个问不到，不等
        for k in known.filter({ $0.server.host == host }) + known.filter({ $0.server.host != host }) {
            let at = try? await FolderLane().run(within: 5) { _ -> String in
                let spot = FolderSpot(try gate.resolve(k.bookmark).url, gate)
                return withExtendedLifetime(spot) { gate.seed(spot.url) }
            }
            // 编号对得上、可是重新选取过，现在指着别处：那一条不能动，这个另起一条
            guard at == got.seed || at == nil && k.server.host == host else { continue }
            s = k.server
            break
        }
        if s == nil { while known.contains(where: { $0.server.host == host }) { host = ExternalPath.hash("folder|" + host) } }
        if Task.isCancelled { throw ExternalError.cancelled }
        let base = "folder://\(host)/" + WebDAVClient.encode(name.isEmpty ? "Folder" : name)
        let server = s ?? ExternalServer(id: ExternalPath.serverID(kind: .folder, base: "folder://" + host, username: "", serverId: nil), kind: .folder, name: name, base: base, username: "")
        let http = ExternalHTTP(base: server.base, login: nil, trusted: nil)
        http.disk = FolderDisk(got.mark, gate: gate)
        return Draft(server: server, secret: ExternalSecret(bookmark: got.mark), http: http, device: device)
    }

    // MARK: 一个地址

    private static func probe(_ kind: ExternalKind, _ base: String, trusted: String?, device: ExternalDevice) async -> Result<Found, ExternalError> {
        let http = ExternalHTTP(base: base, login: nil, trusted: trusted)
        defer { http.shutdown() }
        let mark: @Sendable (String) -> String? = { $0.lowercased().hasPrefix("https:") ? trusted : nil }
        do {
            return .success(try await limited(patience) {
                if kind.isMediaServer {
                    let i = try await EmbyClient.identify(base, kind: kind, transport: http, device: device)
                    return Found(kind: i.kind, base: i.base, name: i.name, serverId: i.serverId, version: i.version, trusted: mark(i.base))
                }
                let at = try await folder(base, http)
                return Found(kind: .webdav, base: at, name: URL(string: at)?.host ?? at, trusted: mark(at))
            })
        } catch { return .failure(plain(error)) }
    }

    /// WebDAV 常在一个路径下面：没写路径的，几家常用的挨个问一遍（Alist / OpenList 是 /dav，Nextcloud 是 /remote.php/webdav）。
    /// 先空着手问：回「要密码」的就是找到了
    private static func folder(_ base: String, _ http: ExternalHTTP) async throws -> String {
        func ask(_ b: String) async throws {
            do { try await WebDAVClient(base: b, transport: http).check() } catch let e as ExternalError where e == .signIn || e == .forbidden {}
        }
        do {
            try await ask(base)
            return base
        } catch let e as ExternalError {
            guard e == .notServer || e == .notFound, URL(string: base)?.path.isEmpty == true else { throw e }
            for p in ["/dav", "/webdav", "/remote.php/webdav"] where (try? await ask(base + p)) != nil { return base + p }
            throw e
        }
    }

    // MARK: 小工具

    /// 到时间还没好就当连不上
    private static func limited<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            defer { g.cancelAll() }
            g.addTask { try await body() }
            g.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                throw ExternalError.unreachable
            }
            guard let r = try await g.next() else { throw ExternalError.unreachable }
            return r
        }
    }

    private static func plain(_ e: Error) -> ExternalError {
        if let x = e as? ExternalError { return x }
        return e is CancellationError ? .cancelled : .unreachable
    }

    /// 几个地址各有各的错：说最有用的那个（要信任证书、密码不对，比「连不上」有用）
    private static func rank(_ e: ExternalError) -> Int {
        switch e {
        case .untrusted: return 0
        case .signIn, .denied, .moved: return 1
        case .forbidden, .blocked, .challenged: return 2
        case .localNetworkDenied: return 3
        case .server: return 4
        case .notServer: return 5
        case .notFound: return 6
        case .badResponse: return 7
        case .unreachable: return 8
        case .badAddress, .unsupported, .refused, .noDownload, .limited, .noStream, .lent, .away, .ended, .unplugged, .unpicked, .removed, .fetching, .cancelled: return 9
        }
    }
}

extension EmbyClient {
    /// 让手上的令牌作废（移除服务器时）。连不上就算了
    func signOut() async {
        guard token != nil else { return }
        _ = try? await call("POST", "/Sessions/Logout", timeout: 10)
    }
}
