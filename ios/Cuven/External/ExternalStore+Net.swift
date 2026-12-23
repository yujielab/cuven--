import Foundation

/// 现在连着的是哪个网络。只用来在本机记「在这儿哪条线路好用」，不发出去
enum ExternalNet {
    /// 蜂窝就是蜂窝；无线、有线的带上网段（只留搅过的几位）：家里的和公司的是两个网络
    static func mark(_ p: NetworkPath) -> String {
        guard p.kind != .cellular else { return p.kind.rawValue }
        let n = subnet()
        return p.kind.rawValue + (n.isEmpty ? "" : "-" + ExternalPath.hash(n).prefix(8))
    }

    static func isCellular(_ mark: String) -> Bool { mark == NetworkPath.Kind.cellular.rawValue }

    /// 在家才连得上的地址。Tailscale 这类虚拟内网的到哪儿都能用，不算
    static func isHome(_ base: String) -> Bool {
        guard let h = URL(string: base)?.host?.lowercased(), !ExternalAddress.isPlainPublic("http://" + (h.contains(":") ? "[\(h)]" : h)), !h.hasSuffix(".ts.net") else { return false }
        let n = h.split(separator: ".").compactMap { Int($0) }
        return !(n.count == 4 && n[0] == 100)
    }

    private static func subnet() -> String {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return "" }
        defer { freeifaddrs(list) }
        func v4(_ a: UnsafeMutablePointer<sockaddr>) -> UInt32 { a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) } }
        var nets = Set<UInt32>(), next = list
        while let one = next?.pointee {
            next = one.ifa_next
            guard String(cString: one.ifa_name).hasPrefix("en"), let a = one.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET), let m = one.ifa_netmask else { continue }
            let net = v4(a) & v4(m)
            if net >> 16 != 0xA9FE { nets.insert(net) }          // 没分到地址时自己编的那一段
        }
        return nets.sorted().map { String($0, radix: 16) }.joined(separator: ",")
    }
}

/// 一台服务器：在哪个网络上哪条线路好用。存在本机，不进云端
struct ExternalRoutes: Codable, Equatable, Sendable {
    struct Hand: Codable, Equatable, Sendable { var base: String; var net: String }
    /// 网络 → 在那儿第一条用通的、或者人挑过的
    var best: [String: String] = [:]
    /// 人挑的：在这个网络上不自己换掉它
    var hand: Hand?
    /// 「线路」那页量过的（毫秒）
    var took: [String: Int] = [:]

    /// 在 net 上最该用哪条。就是正在用的那条、说不准的，是 nil。missed：刚才在这儿问过、不通的
    func wish(_ lines: [ExternalLine], now: String, net: String, missed: Set<String> = []) -> ExternalLine? {
        guard hand?.net != net else { return nil }
        let away = ExternalNet.isCellular(net), known = best[net]
        // 能用的先后：在家的地址（用蜂窝时不试，除非在蜂窝上用通过：开着回家的 VPN）→ 这个网络上记着的 → 量过最快的
        var l = away ? [] : lines.filter { ExternalNet.isHome($0.base) }.sorted { a, b in a.base == known && b.base != known }
        l += lines.filter { $0.base == known }
        if known == nil || !lines.contains(where: { $0.base == known }) {
            let out = lines.filter { !ExternalNet.isHome($0.base) }, quick = out.filter { took[$0.base] != nil }.min { (took[$0.base] ?? 0) < (took[$1.base] ?? 0) }
            // 头一次用蜂窝、手上的是家里的地址：没量过也换到外面那条
            l += quick.map { [$0] } ?? (away && ExternalNet.isHome(now) ? Array(out.prefix(1)) : [])
        }
        for one in l {
            if one.base == now { return nil }
            if !missed.contains(one.base) { return one }
        }
        return nil
    }

    /// 不通了，挨个问别的：这个网络上好用的在前，用蜂窝时家里的地址在最后（要等上十秒才知道连不上）
    func order(_ lines: [ExternalLine], net: String?) -> [ExternalLine] {
        guard let net else { return lines }
        func place(_ l: ExternalLine) -> Int { l.base == best[net] ? 0 : ExternalNet.isCellular(net) && ExternalNet.isHome(l.base) ? 2 : 1 }
        return lines.enumerated().sorted { (place($0.element), $0.offset) < (place($1.element), $1.offset) }.map(\.element)
    }
}

/// 几台服务器的线路：记着的、这会儿在哪个网络上、刚问过谁
@MainActor
final class ExternalTrips {
    fileprivate var routes: [String: ExternalRoutes] = [:]
    fileprivate var owner: String?
    /// 现在的网络；还没收到系统的第一条通知、断着网是 nil
    fileprivate(set) var net: String?
    /// 上次问是在哪个网络上、什么时候
    fileprivate var asked: [String: (net: String, at: Date)] = [:]
    /// 连着几次不通的（「网络 地址」），只记到 App 关掉
    fileprivate var misses: [String: Int] = [:]
    /// 正放着片，等播放器关了再看
    fileprivate var owed = false
    fileprivate var settle: Task<Void, Never>?
    fileprivate var watching: NSObjectProtocol?

    /// 从头再来（测试用）。asked：只忘掉刚问过谁
    func reset(asked only: Bool = false) {
        asked = [:]
        if !only { (net, misses) = (nil, [:]) }
    }
}

extension ExternalStore {
    private static func routesKey(_ user: String) -> String { "cuven.external.routes.\(ExternalPath.hash(user))" }

    private func routes(_ id: String) -> ExternalRoutes {
        if trips.owner != user {
            trips.owner = user
            trips.routes = user.flatMap { UserDefaults.standard.data(forKey: Self.routesKey($0)) }.flatMap { try? JSONDecoder().decode([String: ExternalRoutes].self, from: $0) } ?? [:]
            trips.asked = [:]
            trips.misses = [:]
        }
        return trips.routes[id] ?? ExternalRoutes()
    }

    private func remember(_ id: String, _ change: (inout ExternalRoutes) -> Void) {
        guard let user else { return }
        let old = routes(id)
        var r = old
        change(&r)
        if r.best.count > 30 { r.best = r.best.filter { $0.key == trips.net || ExternalNet.isCellular($0.key) } }
        guard r != old else { return }
        trips.routes[id] = r
        trips.routes = trips.routes.filter { server($0.key) != nil }
        if let d = try? JSONEncoder().encode(trips.routes) { UserDefaults.standard.set(d, forKey: Self.routesKey(user)) }
    }

    // MARK: 记着

    /// 在这个网络上用通了。第一条记下来；后来因为它不通才换过去的不盖掉它，好了还回去
    func worked(_ s: ExternalServer) {
        guard s.kind != .plex, s.lines != nil, let net = trips.net else { return }
        let old = routes(s.id).best[net]
        guard old == nil || !s.routes.contains(where: { $0.base == old }) else { return }
        remember(s.id) { $0.best[net] = s.base }
    }

    /// 人挑的
    func picked(_ base: String, on id: String) {
        remember(id) { r in
            r.hand = ExternalRoutes.Hand(base: base, net: trips.net ?? "")
            if let net = trips.net { r.best[net] = base }
        }
    }

    /// 这条不通了：是人挑的也不留着
    func failed(_ base: String, on id: String) { if routes(id).hand?.base == base { remember(id) { $0.hand = nil } } }

    /// 「线路」那页量到的
    func timed(_ base: String, _ ms: Int, on id: String) {
        remember(id) { $0.took[base] = ms }
        if let net = trips.net { trips.misses["\(net) \(base)"] = nil }
    }

    /// 挨个问的先后
    func ordered(_ lines: [ExternalLine], on id: String) -> [ExternalLine] { routes(id).order(lines, net: trips.net) }

    // MARK: 换回去

    /// 网络变了（NetworkAuto 听着系统的通知）。刚换过来常常还不稳：缓一下再看
    func networkChanged(_ p: NetworkPath) {
        let now = p.online ? ExternalNet.mark(p) : nil
        guard now != trips.net else { return }
        trips.net = now
        trips.settle?.cancel()
        trips.settle = now == nil ? nil : Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            // 刚连上时可能还没分到地址，网段这会儿再看一次：认错了网络，人挑的那条会被当成换了地方
            self.trips.net = ExternalNet.mark(p)
            self.homeward()
        }
    }

    /// 换了网络、回到前台、下拉时：手上这条不是这个网络上最该用的，就问那条一声，通、还是这台服务器的换回去。
    /// 每台一次只问一条，同一个网络上五分钟里不再问；正放着片不换，关了再看；人挑的，换了网络才不算
    func homeward() {
        guard ready, let net = trips.net else { return }
        guard !PlayerCoordinator.shared.isOpen else {
            trips.owed = true
            if trips.watching == nil {
                trips.watching = NotificationCenter.default.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { _ in
                    Task { @MainActor in
                        guard ExternalStore.shared.trips.owed else { return }
                        ExternalStore.shared.trips.owed = false
                        ExternalStore.shared.homeward()
                    }
                }
            }
            return
        }
        // Plex 的线路由账户给，另有一套挑法（near）
        for s in servers where s.kind != .plex && s.lines != nil && !needsHand(s.id) && rerouting[s.id] == nil {
            let r = routes(s.id)
            if let h = r.hand, h.net != net { remember(s.id) { $0.hand = nil } }
            if let a = trips.asked[s.id], a.net == net, Date().timeIntervalSince(a.at) < 300 { continue }
            let missed = Set(s.routes.map(\.base).filter { trips.misses["\(net) \($0)", default: 0] >= 3 })
            guard let to = routes(s.id).wish(s.routes, now: s.base, net: net, missed: missed) else { continue }
            trips.asked[s.id] = (net, Date())
            Task { await self.back(to, s, net) }
        }
    }

    // MARK: 放着放着老是卡

    /// 正在放的这一份老是卡：每条线路各读它中间的一小截，明显快的（两倍以上）换过去，回 true。
    /// 人挑的线路不动；影片其实在别处的（网盘直链）换线路没有用
    func quicker(for path: String) async -> Bool {
        guard let s = server(ExternalPath.server(of: path)), s.kind != .plex, let o = ExternalPlayback.shared.opened(path) else { return false }
        // 别处已经换过线路了，放着的还是原来那条上的：照新的重开就行
        if let u = o.stream.url?.absoluteString, !u.hasPrefix(s.base + "/"), s.routes.contains(where: { u.hasPrefix($0.base + "/") }) { return true }
        return await quicker(s, o.stream)
    }

    func quicker(_ s: ExternalServer, _ f: ExternalStream) async -> Bool {
        guard s.lines != nil, let net = trips.net, routes(s.id).hand?.net != net, let u = f.url?.absoluteString, u.hasPrefix(s.base + "/") else { return false }
        // 人正卡着等，播放器这会儿不管别的：线路多、又都不通的，不一条条等到底
        let uid = user, from = max(0, (f.size ?? 0) / 2), until = Date().addingTimeInterval(20)
        let own = await speed(u, ExternalLine(base: s.base, trusted: s.trusted), f.headers, from)
        var best: (line: ExternalLine, landing: String, speed: Double)?
        for l in s.routes where l.base != s.base {
            guard !Task.isCancelled, Date() < until else { break }
            guard let landing = await check(l, s) else { continue }
            let v = await speed(landing + u.dropFirst(s.base.count), ExternalLine(base: landing, trusted: l.trusted), f.headers, from)
            if v > best?.speed ?? 0 { best = (l, landing, v) }
        }
        guard !Task.isCancelled, let best, best.speed > own * 2, uid == user, trips.net == net, let now = server(s.id), now.base == s.base, now.routes.contains(best.line) else { return false }
        // 这个网络上往后都用它；原来那条先不再试着回去
        remember(s.id) { $0.best[net] = best.landing }
        trips.misses["\(net) \(s.base)"] = 3
        adopt(s.id, best.line, landing: best.landing)
        Perf.log("external \(s.kind.rawValue) moved to a quicker address")
        return true
    }

    /// 一秒给几个字节：读 1 MB，最多读六秒。读不到是 0
    private func speed(_ url: String, _ l: ExternalLine, _ headers: [String: String], _ from: Int64) async -> Double {
        guard let u = URL(string: url) else { return 0 }
        let h = ExternalHTTP(base: l.base, login: nil, trusted: l.trusted)
        defer { h.shutdown() }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("bytes=\(from)-\(from + (1 << 20) - 1)", forHTTPHeaderField: "Range")
        let t = Date()
        var n = 0
        guard let body = try? await h.open(r), (200..<300).contains(body.response.statusCode) else { return 0 }
        while n < 1 << 20, Date().timeIntervalSince(t) < 6, let d = try? await body.next() { n += d.count }
        body.cancel()
        return Double(n) / max(Date().timeIntervalSince(t), 0.001)
    }

    private func back(_ l: ExternalLine, _ s: ExternalServer, _ net: String) async {
        let uid = user, key = "\(net) \(l.base)", landing = await check(l, s)
        guard uid == user, trips.net == net else { return }
        guard let landing else { trips.misses[key, default: 0] += 1; return }
        trips.misses[key] = nil
        guard !PlayerCoordinator.shared.isOpen else { trips.asked[s.id] = nil; return homeward() }
        // 这会儿里删掉了、换过了、人又挑了一条
        guard let now = server(s.id), now.base == s.base, now.routes.contains(l), routes(s.id).hand?.net != net else { return }
        adopt(s.id, l, landing: landing)
        rerouted[s.id] = nil
        Perf.log("external \(s.kind.rawValue) back on the usual address")
        if status[s.id] == .failed(.unreachable) { refresh(s.id) }
    }
}
