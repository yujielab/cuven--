import Foundation

/// Plex 服务器的线路是账户给的（家里的、外网的、中转的，IP 一变地址就变），不用人填：
/// · 换了网络（出门、回家）先看一眼现在该走哪条：Plex 不在家时放片要订阅，在家走了外网那条也放不了（near）；
/// · 哪条都不通了，拿账户的令牌再要一次现在的地址（replex）。
/// 都只在要用的时候问（打开 App、下拉、点播放），不定时去试
extension ExternalStore {
    /// 上次挑线路是什么时候、在什么网络上
    private static var chosen: [String: (at: Date, net: String)] = [:]
    private static var renewed: [String: Date] = [:]
    private static var choosing: [String: Task<ExternalServer, Never>] = [:]

    private var net: String {
        let p = NetworkAuto.shared.currentPath
        return "\(p.map { "\($0.kind)" } ?? "") \(p?.metered == true)"
    }

    /// 该走哪条。刚打开、换了网络：几条一起问，取最靠前的；同一个网络里，有比现在这条更靠前的十分钟看一次，已经是最靠前的不用看。
    /// 都不通的照旧，由 replex 去想办法
    func near(_ given: ExternalServer) async -> ExternalServer {
        let s = server(given.id) ?? given
        if let job = Self.choosing[s.id] { return await job.value }
        guard let machine = s.serverId, s.routes.count > 1, let now = s.routes.firstIndex(where: { $0.base == s.base }) else { return s }
        let last = Self.chosen[s.id], same = last?.net == net
        if same, now == 0 || Date().timeIntervalSince(last?.at ?? .distantPast) < 600 { return s }
        Self.chosen[s.id] = (Date(), net)
        let uid = user, lines = same ? Array(s.routes[..<now]) : s.routes
        let job = Task { () -> ExternalServer in
            let l = await PlexServer.reach(lines, machine: machine, patience: 4, grace: 0.6)
            // 一条都不通：不等手上那条超时，马上去要新的地址
            if l == nil, !same, uid == self.user, self.server(s.id)?.base == s.base { return await self.replex(s) ?? self.server(s.id) ?? s }
            guard let l, l.base != s.base, !Task.isCancelled, uid == self.user, self.server(s.id)?.base == s.base else { return self.server(s.id) ?? s }
            self.adopt(s.id, l)
            Perf.log("external plex switched address")
            return self.server(s.id) ?? s
        }
        Self.choosing[s.id] = job
        let r = await job.value
        Self.choosing[s.id] = nil
        return r
    }

    /// 人在「线路」里挑的那条：换网络以前不自己换回去
    func hold(plex id: String) { Self.chosen[id] = (.distantFuture, net) }

    /// 现在这条不通：先问存着的那几条，都不通再问账户现在是哪几个地址。同时来的等同一次；一分钟最多一轮
    func replex(_ s: ExternalServer) async -> ExternalServer? {
        guard let machine = s.serverId, Date().timeIntervalSince(rerouted[s.id] ?? .distantPast) > 60 else { return nil }
        rerouted[s.id] = Date()
        let uid = user, account = secret(s.id).password, device = Self.device, renews = Date().timeIntervalSince(Self.renewed[s.id] ?? .distantPast) > 300
        let job = Task { () -> ExternalServer? in
            @MainActor func still() -> Bool { !Task.isCancelled && uid == self.user && self.server(s.id)?.base == s.base }
            async let busy = PlexServer.isBusy(s.base)
            if let l = await PlexServer.reach(s.routes.filter { $0.base != s.base }, machine: machine) {
                guard still() else { return nil }
                self.adopt(s.id, l)
                return self.server(s.id)
            }
            // 有回应，只是正在启动、太忙：地址没变
            guard renews, await !busy, let account, !account.isEmpty, still() else { return nil }
            Self.renewed[s.id] = Date()
            let plex = PlexAccount(device: device)
            defer { plex.close() }
            guard let lines = try? await plex.servers(account).first(where: { $0.id == machine })?.lines, lines != s.routes,
                  let l = await PlexServer.reach(lines, machine: machine), still(), let i = self.servers.firstIndex(where: { $0.id == s.id }) else { return nil }
            self.servers[i].lines = lines
            if l.base == s.base { self.save(); return nil }
            self.adopt(s.id, l)
            Perf.log("external plex got new addresses")
            return self.server(s.id)
        }
        rerouting[s.id] = job
        let r = await job.value
        if rerouting[s.id] == job { rerouting[s.id] = nil }
        return r
    }

    /// 最后一台 Plex 移除了：账户的令牌也作废。还有别的在时不动：同一台设备上的几个令牌，Plex 是一起收回的
    func leavePlex(_ account: String?) {
        guard let account, !account.isEmpty, !servers.contains(where: { $0.kind == .plex }) else { return }
        let plex = PlexAccount(device: Self.device)
        Task { await plex.leave(account); plex.close() }
    }

    /// 从 Plex 登录的那一页收进来：同一台再加一次就是换掉令牌，名字、挑过的库都留着
    func add(plex d: ExternalConnect.Draft) {
        var s = d.server
        d.close()
        if let i = servers.firstIndex(where: { $0.id == s.id }) {
            (s.name, s.roots) = (servers[i].name, servers[i].roots)
            // 线路以账户刚给的为准：旧的先去掉，add 不把它们并回来
            servers[i].lines = nil
        }
        add(s, secret: d.secret)
        guard let i = servers.firstIndex(where: { $0.id == s.id }), servers[i].lines != s.lines else { return }
        servers[i].lines = s.lines
        save()
    }
}
