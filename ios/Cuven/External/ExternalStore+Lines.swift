import Foundation

/// 一台服务器的几条线路（用户 2026-12-23 要求完整兼容 Emby）：人多的服务器常给好几个地址，哪条通用哪条。只给 Emby / Jellyfin。
/// · 平时只用 base 那一条，不去碰别的；它不通了（连不上、反代后面没人应）才按先后问别的，编号对得上的换上；
/// · 换了网络、回到前台时，看手上的是不是这个网络上最该用的，不是就换回去（ExternalStore+Net）；人在「线路」那页挑的，换了网络才不算；
/// · 正在放的不动：断了，播放器自己恢复时在新线路上接着放
extension ExternalServer {
    /// 每条线路；只有一个地址的就是它
    var routes: [ExternalLine] { lines ?? [ExternalLine(base: base, trusted: trusted)] }

    /// 正在用的那条的地址改成了 l（重新登录、升到 https、搬了家）：名单里跟着改
    func lines(changing l: ExternalLine) -> [ExternalLine]? {
        guard var all = lines else { return nil }
        if let i = all.firstIndex(where: { $0.base == l.base }) {
            all[i].trusted = l.trusted
            return all
        }
        if let i = all.firstIndex(where: { $0.base == base }) { all[i] = ExternalLine(base: l.base, name: all[i].name, trusted: l.trusted) } else { all.append(l) }
        return all
    }
}

extension ExternalStore {
    // MARK: 不通了换一条

    /// 是线路的事，换一条说不定就通。401、403、404、429 是服务器自己说的，换了也一样
    static func isLineDown(_ e: ExternalError) -> Bool {
        switch e {
        case .unreachable: return true
        case .server(let code): return (502...504).contains(code) || (520...530).contains(code)
        default: return false
        }
    }

    /// s 那一刻用的线路不通：按先后问别的，头一条通的、还是这台服务器的换上。同时来的等同一次；一分钟最多问一轮
    func reroute(_ s: ExternalServer) async -> ExternalServer? {
        guard let now = server(s.id) else { return nil }
        if now.base != s.base { return now }                    // 别处刚换过
        if let job = rerouting[s.id] { return await job.value }
        if s.kind == .plex { return await replex(now) }
        // 云端刚试过还通的那条先试，再是这个网络里通过的
        let others = ExternalCloud.shared.leading(ordered(now.routes.filter { $0.base != s.base }, on: s.id), on: s.id)
        guard !others.isEmpty, Date().timeIntervalSince(rerouted[s.id] ?? .distantPast) > 60 else { return nil }
        rerouted[s.id] = Date()
        let uid = user, job = Task { () -> ExternalServer? in
            for l in others {
                guard let to = await self.check(l, s) else { continue }
                // 这会儿里删掉了、改过了、换了人
                guard !Task.isCancelled, uid == self.user, let i = self.servers.firstIndex(where: { $0.id == s.id }), self.servers[i].base == s.base,
                      self.servers[i].routes.contains(l) else { return nil }
                // 别的通、它不通，才是它的事：断着网时哪条都不通，人挑的留着
                self.failed(s.base, on: s.id)
                self.adopt(s.id, l, landing: to)
                Perf.log("external \(s.kind.rawValue) switched address")
                return self.server(s.id)
            }
            return nil
        }
        rerouting[s.id] = job
        let r = await job.value
        if rerouting[s.id] == job { rerouting[s.id] = nil }
        return r
    }

    /// 这条通不通、是不是这台服务器：往后该用的地址（跳到 https 的是 https 的那个）
    func check(_ l: ExternalLine, _ s: ExternalServer) async -> String? {
        let h = ExternalHTTP(base: l.base, login: nil, trusted: l.trusted)
        defer { h.shutdown() }
        guard let i = try? await EmbyClient.identify(l.base, kind: s.kind, transport: h, device: Self.device), let id = s.serverId, i.serverId == id else { return nil }
        return i.base
    }

    // MARK: 换地址

    /// 正在用的地址换成这一条。landing：它其实落在哪儿；replacing：原来那条没有了（升到 https、搬了家），不是换一条
    func adopt(_ id: String, _ line: ExternalLine, landing: String? = nil, replacing: Bool = false) {
        guard let i = servers.firstIndex(where: { $0.id == id }) else { return }
        let old = servers[i].base, to = landing ?? line.base
        guard old != to else { return }
        var s = servers[i]
        if replacing { s.lines = s.lines(changing: ExternalLine(base: to, trusted: line.trusted)) }
        else if to != line.base, let k = s.lines?.firstIndex(where: { $0.base == line.base }) { s.lines?[k].base = to }
        var seen = Set<String>()
        s.lines = s.lines?.filter { seen.insert($0.base).inserted }
        if (s.lines?.count ?? 0) < 2 { s.lines = nil }
        s.base = to
        s.trusted = line.trusted
        servers[i] = s
        // 不停掉：正在放的还从那条取
        links[id]?.retire()
        links[id] = nil
        ExternalLive.shared.drop(id, again: true)
        forgetSeasons(id)
        Precache.shared.moved(server: id)
        if s.kind.isMediaServer, let c = catalogs[id] {
            catalogs[id] = Self.rebased(c, old, to)
            changed(id)
            Task { await shelve() }
        }
        save()
    }

    /// 清单里图片的地址写的是全的：换掉前面那一截
    static func rebased(_ c: ExternalCatalog, _ from: String, _ to: String) -> ExternalCatalog {
        let e = JSONEncoder()
        e.outputFormatting = .withoutEscapingSlashes
        guard from != to, let d = try? e.encode(c), let s = String(data: d, encoding: .utf8), s.contains("\"\(from)/") else { return c }
        return (try? JSONDecoder().decode(ExternalCatalog.self, from: Data(s.replacingOccurrences(of: "\"\(from)/", with: "\"\(to)/").utf8))) ?? c
    }

    // MARK: 搬了家

    /// 服务器把请求指到了别的主机（to），那边不认我们。两头都加密、编号对得上的跟过去，回换好的那台；不是它的回 nil。
    /// 原来是明文的不自动跟：半路上谁都能改这个跳转，把密码引走。记下新地址，等人看过
    func relocate(_ s: ExternalServer, _ to: String) async throws -> ExternalServer? {
        guard to.lowercased().hasPrefix("https:"), s.base.lowercased().hasPrefix("https:") else {
            if s.base.lowercased().hasPrefix("https:") { return nil }     // 从加密的跳回明文：不理
            status[s.id] = .failed(.moved(to))
            throw ExternalError.moved(to)
        }
        let line = ExternalLine(base: s.base, trusted: s.trusted)
        guard let base = await check(line, s), base.lowercased().hasPrefix("https:"), let now = server(s.id) else { return nil }
        if now.base != s.base { return now }
        guard base != s.base else { return nil }
        adopt(s.id, ExternalLine(base: base), replacing: true)
        return server(s.id)
    }

    // MARK: 「线路」那一页

    /// 一条要多久（毫秒）：开一条新连接问一句。连不上、不是这台的是 nil
    func time(_ l: ExternalLine, on id: String) async -> Int? {
        guard let s = server(id) else { return nil }
        let t = Date()
        guard await check(l, s) != nil else { return nil }
        let ms = max(1, Int(Date().timeIntervalSince(t) * 1000))
        timed(l.base, ms, on: id)
        return ms
    }

    /// 服务器自己列着、名单里还没有的。这个接口只有 Emby 的插件给
    func offered(_ id: String) async -> [ExternalLine] {
        guard let s = server(id), s.kind == .emby, let l = try? await media(s, { await $0.domains() }) else { return [] }
        var seen = Set((server(id) ?? s).routes.map { Self.place($0.base) })
        return l.compactMap { one in
            guard let base = ExternalAddress.candidates(one.url, kind: s.kind).first, seen.insert(Self.place(base)).inserted else { return nil }
            return ExternalLine(base: one.url, name: one.name.isEmpty ? nil : one.name)
        }
    }

    /// 主机和端口：同一条线路写法不一样的（带不带 /emby）只算一条
    static func place(_ base: String) -> String {
        guard let u = URL(string: base), let h = u.host else { return base.lowercased() }
        return "\(h.lowercased()):\(u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80))"
    }

    /// 收一条验过的（ExternalConnect.find 找到、编号对得上）
    func add(line: ExternalLine, to id: String) {
        guard let i = servers.firstIndex(where: { $0.id == id }), servers[i].kind.isMediaServer else { return }
        var all = servers[i].routes
        if let k = all.firstIndex(where: { $0.base == line.base }) {
            all[k].name = line.name ?? all[k].name
            all[k].trusted = line.trusted
        } else { all.append(line) }
        servers[i].lines = all.count > 1 ? all : nil
        save()
    }

    /// 删一条。正在用的不能删
    func remove(line base: String, from id: String) {
        guard let i = servers.firstIndex(where: { $0.id == id }), servers[i].base != base, let all = servers[i].lines?.filter({ $0.base != base }) else { return }
        servers[i].lines = all.count > 1 ? all : nil
        save()
    }

    /// 人挑的那条：换上，读一遍
    func use(line base: String, on id: String) {
        guard let s = server(id), s.base != base, let l = s.routes.first(where: { $0.base == base }) else { return }
        rerouted[id] = nil
        if s.kind == .plex { hold(plex: id) } else { picked(base, on: id) }
        adopt(id, l)
        if !needsHand(id) { refresh(id) }
    }
}

/// 图片管线（不在主线程上）问：这个地址是不是用户自己的服务器，是的话走哪个出口；取不到的歇多久
enum ExternalImageTrust {
    /// login：用户自己在这台服务器的登录（请求头），取图要登录的才用得上
    typealias Door = (base: String, http: ExternalHTTP, login: [String: String])

    private static let lock = NSLock()
    private nonisolated(unsafe) static var list: [(origin: String, http: ExternalHTTP, login: [String: String])] = []
    /// 没有这张图的（按地址）、让等一等的（按主机）：到什么时候为止不再要。只记在内存里
    private nonisolated(unsafe) static var resting: [String: Date] = [:]
    /// 取图要登录的几台；带着登录去要也不给的，到什么时候为止不再带着试
    private nonisolated(unsafe) static var locked: Set<String> = []
    private nonisolated(unsafe) static var shut: [String: Date] = [:]

    static func set(_ l: [Door]) {
        let now = l.compactMap { b in URL(string: b.base).flatMap(origin).map { (origin: $0, http: b.http, login: b.login) } }
        lock.lock()
        // 登录可能换了：以前不给的再试一次
        (list, shut) = (now, [:])
        locked.formIntersection(now.map(\.origin))
        if now.isEmpty { resting = [:] }
        lock.unlock()
    }

    /// 取一张图。原版的 Emby、Jellyfin 不用登录就给；有的服务端要（空手去要回 401、403）：带上用户自己的登录再要一次，以后这台都直接带着。
    /// 登录只写在请求头里，只发给这台服务器：不进网址，不进缓存，跳到别的主机时 ExternalHTTP 会去掉
    static func fetch(_ url: URL, limit: Int) async -> (Data, HTTPURLResponse)? {
        guard let o = origin(url), !isResting(url),
              let (http, login, held, barred) = lock.withLock({ list.first { $0.origin == o }.map { ($0.http, $0.login, locked.contains(o), (shut[o] ?? .distantPast) > Date()) } }) else { return nil }
        func ask(_ signed: Bool) async -> (Data, HTTPURLResponse)? {
            var r = URLRequest(url: url)
            if signed { for (k, v) in login { r.setValue(v, forHTTPHeaderField: k) } }
            return try? await http.send(r, limit: limit)
        }
        func refused(_ r: HTTPURLResponse) -> Bool { r.statusCode == 401 || r.statusCode == 403 }
        guard var got = await ask(held) else { return nil }
        if !held, !barred, !login.isEmpty, refused(got.1), let again = await ask(true) {
            got = again
            lock.withLock { if refused(again.1) { shut[o] = Date().addingTimeInterval(600) } else if (200..<300).contains(again.1.statusCode) { locked.insert(o) } }
        }
        note(url, got.1)
        return got
    }

    static func http(for url: URL) -> ExternalHTTP? {
        guard let o = origin(url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return list.first { $0.origin == o }?.http
    }

    static func isResting(_ url: URL) -> Bool {
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        return (resting[url.absoluteString] ?? now) > now || (origin(url).flatMap { resting[$0] } ?? now) > now
    }

    static func note(_ url: URL, _ r: HTTPURLResponse) {
        let key: String?, wait: Double
        switch r.statusCode {
        case 404, 410: (key, wait) = (url.absoluteString, 600)
        case 429: (key, wait) = (origin(url), min(max(r.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 10, 1), 600))
        default: return
        }
        guard let key else { return }
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        if resting.count > 2000 { resting = resting.filter { $0.value > now } }
        resting[key] = now.addingTimeInterval(wait)
    }

    private static func origin(_ u: URL) -> String? {
        guard let h = u.host?.lowercased(), let s = u.scheme?.lowercased(), s == "https" || s == "http" else { return nil }
        return "\(s)://\(h):\(u.port ?? (s == "https" ? 443 : 80))"
    }
}
