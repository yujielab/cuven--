import Foundation

// MARK: - Cuven Pass Pro（全自动，不再有开关）
//
// 用户要求：在设置中允许启用 Cuven Pass Pro 服务，提高速度；后来要求「智能优选最快的 Cloudflare 边缘节点」；
// 再后来要求「移除 Cuven Pass Pro 开关和测速对比，智能调整是否开 Pass、自动管理网络」：
// 现在一直是自动的。普通线路（Worker 直连）本身就是候选之一，优选出来是它就走普通线路，是别的入口就走那个入口——
// 「开不开 Pass」由测出来的速度决定，用户不用管。换了网络（Wi‑Fi / 蜂窝 / 热点）或者结果超过 6 小时，后台自己重新优选。
// 影片（HLS 主列表 / 二级列表 / 分段、直链）走「优选出来的那个入口」：
//   · Cloudflare 边缘入口：绑到同一个 stream Worker 的几个主机名（Worker 变量 EDGE_HOSTS；DNS 里各自指向一批优选 IP /
//     优选域名，见 Stream_v25.js 开头「优选」那一节）。/api/edge 会把这几个列出来（当前这个排第一）；
//     「获取软件更新」下发的 pass.edges 也算；
//   · 加速节点（VPS 上的 nginx，只转发影片、把分段缓存在本机磁盘，部署见 vps/pass-pro/）：「获取软件更新」下发的 pass.nodes。
// 签名只盖路径不盖主机名，同一条地址换成哪个入口的主机名都有效，不用重新签。资料、接口（小请求）照旧直连 Worker
// （签名接口直连问不到时改问 Cloudflare 边缘入口：apiFallbackBase；加速节点的 nginx 不转 /api/*）。
//
// 怎么优选（像 CloudflareSpeedTest，但只测自家的几个入口）：
//   1. 延迟：所有候选同时发空探针（/api/edge/ping?b=0，经入口转到 Worker 的那一条），各取两次里快的那次，3 秒不回的不要；
//   2. 速度：延迟最低的三个，一个接一个真下一段（NetworkProbe：256 KB 起、按需加大；Wi‑Fi 每个最多 1 MB，
//      按流量计费的网络、延迟 300 ms 以上的 256 KB），按 Mbps 比；差不到 8% 的算一样快，延迟低的胜；
//   3. 用赢的那个，记在本机：6 小时内、同一种网络（Wi‑Fi / 蜂窝 / 热点）直接用；过期或者换了网络，先照用、后台重新优选。
//      整轮的排名留在内存里：入口出错时马上换次优的，不用等下一轮。
// 稳：
// · 播放前确认入口能用（5 分钟内确认过就不再问；没确认过最多等 2.5 秒）；不能用就这一次走普通线路，这个入口记坏、换次优的
// · 播放中入口出错（Player.swift 调 markDown(base:)）：这个入口 10 分钟内不用、不参加优选，马上换上一轮排名里次优的
//   （没有就是普通线路；普通线路自己出错也还留着兜底）；播放器换线路问 alternateBase(excluding:)
// · 少测：播放器开着时只 ping、不测速（要测的等它关了再测）；换了网络等它稳 12 秒再看；没有 markDown 催，5 分钟最多测一轮
// · 一轮测到一半入口被记坏、换了节点表、换了网络：这一轮作废（gen），不拿旧数据选回出过错的入口
// · 只认 cuven.us / cuven.online 下面的主机名（RuntimeUpdate.allowedHost）；演示数据不走这条

@MainActor
@Observable
final class PassPro {
    static let shared = PassPro()

    /// 现在用的入口（主机名，可能带端口）：优选出来的那个；还没优选过是普通线路（Worker 直连）
    private(set) var host: String = PassPro.defaultHost
    var origin: String { "https://" + host }
    private static let bestKey = "cuven_pass_best"
    /// 还没优选过时用的：普通线路（Worker 直连）——不先把影片送去一个没测过的节点
    nonisolated static let defaultHost = URL(string: APIClient.base)?.host?.lowercased() ?? Backend.streamHost

    enum State: Equatable {
        case off
        case checking
        case ready(rttMs: Int)
        case down
    }

    /// 存在本机的优选结果
    private struct Best: Codable {
        var host: String
        var network: String
        var at: Date
        var mbps: Double?
        var rtt: Int
    }

    /// 一轮优选里一个入口的成绩
    private struct Rank {
        var host: String
        var rtt: Int
        var mbps: Double?
    }

    private(set) var state: State = .off
    /// 赢的那个入口测出来的下载速度（账户页「加速节点」那一行写）
    private(set) var bestMbps: Double?
    /// 各入口最近一次确认能用的时刻（ping 通、优选时回了话）
    @ObservationIgnored private var okAt: [String: Date] = [:]
    @ObservationIgnored private var best: Best?
    /// 出过错的入口：到这个时刻之前不用、不参加优选
    @ObservationIgnored private var badUntil: [String: Date] = [:]
    @ObservationIgnored private var optimizing: Task<Void, Never>?
    /// /api/edge 列出来的 Cloudflare 入口：问到了 6 小时后再问；没问到 1 分钟后再问（先用上次问到的）
    @ObservationIgnored private var edgeList: (hosts: [String], at: Date, ok: Bool)?
    /// 上一轮优选的排名（好的在前）和它是在哪一种网络上测的：markDown / alternateBase 从这里挑次优的
    @ObservationIgnored private var ranking: [Rank] = []
    @ObservationIgnored private var rankNetwork = ""
    /// 每次记坏入口、换节点表加一：在这之前就开始的那一轮作废
    @ObservationIgnored private var gen = 0
    /// 排着的下一轮（同一时间只排一个）
    @ObservationIgnored private var pendingRound: Task<Void, Never>?
    /// markDown / 换节点表要的：不受「5 分钟一轮」的限制（自己也是过一会儿才跑）
    @ObservationIgnored private var urgentRound = false
    /// 上一轮跑完的时刻
    @ObservationIgnored private var lastRoundAt: Date?
    /// 连着作废了几轮：超过 3 轮不再自己排（等下一次有人要）
    @ObservationIgnored private var discards = 0
    /// 播放器开着（.cuvenPlayerPresented 到 .cuvenPlayerClosed）：只 ping、不测速
    @ObservationIgnored private var playerUp = false
    /// 播放器开着时攒下的一轮：关了再跑
    @ObservationIgnored private var deferredRound = false
    /// 换了网络：等它稳下来再看（每变一次重新计时）
    @ObservationIgnored private var netSettle: Task<Void, Never>?
    @ObservationIgnored private var lastNetwork = ""
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.bestKey), var b = try? JSONDecoder().decode(Best.self, from: d),
           RuntimeUpdate.allowedHost(b.host.lowercased()) {
            b.host = b.host.lowercased()
            best = b
            host = b.host
            bestMbps = b.mbps
        }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .cuvenPlayerPresented, object: nil, queue: .main) { _ in
                Task { @MainActor in PassPro.shared.playerShown(true) }
            },
            nc.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { _ in
                Task { @MainActor in PassPro.shared.playerShown(false) }
            },
        ]
        // 一开始就在后台优选一次（结果新的、同一种网络就不测）
        if isStale { requestRound(after: 0) } else if let b = best { state = .ready(rttMs: b.rtt) }
    }

    /// 优选结果多久算旧（换了网络也算旧）
    private static let freshFor: TimeInterval = 6 * 3600
    /// 没有 markDown 催时，两轮之间至少隔这么久
    private static let minRoundGap: TimeInterval = 300

    /// 现在是哪一种网络（Wi‑Fi / 有线 / 蜂窝 / 别的，带不带计费）：优选结果按它分开记
    private var networkKey: String {
        guard let p = NetworkAuto.shared.currentPath else { return "unknown" }
        return "\(p.kind.rawValue)\(p.expensive ? "-metered" : "")"
    }

    private var isStale: Bool {
        guard let b = best else { return true }
        if Date().timeIntervalSince(b.at) > Self.freshFor { return true }
        let k = networkKey
        return k != "unknown" && b.network != k
    }

    /// Worker 直连的那个主机名（优选出来是它，就当普通线路用：出错时不必改道）
    private static let directHost: String = defaultHost

    /// 影片地址的开头 → 主机名（可能带端口）："https://edge1.cuven.online" → "edge1.cuven.online"
    private static func hostOf(_ base: String) -> String {
        var s = base.lowercased()
        if s.hasPrefix("https://") { s.removeFirst(8) }
        if let i = s.firstIndex(of: "/") { s = String(s[..<i]) }
        return s
    }

    private func isBad(_ h: String, _ now: Date = Date()) -> Bool {
        (badUntil[h] ?? .distantPast) > now
    }

    /// 播放用哪个地址：优选出来的入口能用就用它（是普通线路就是普通线路）；不能用走普通线路
    func mediaBase() async -> (base: String, viaPass: Bool) {
        guard !DemoData.enabled else { return (APIClient.base, false) }
        // 优选结果旧了（6 小时、或者换了网络）：这一次先用着现在的，后台重新优选（播放器开着时等它关了再测速）
        if isStale { requestRound(after: 0) }
        // 出过错的入口不用：换上一轮排名里次优的（没有就是普通线路）
        if isBad(host) { adoptChoice(runnerUp(excluding: host)) }
        // 先抄下来：下面等 ping 的时候优选可能换了入口，记坏的、返回的都得是问过的这一个
        let h = host
        if h == Self.directHost { return (APIClient.base, false) }
        if let ok = okAt[h], Date().timeIntervalSince(ok) < 300 { return ("https://" + h, true) }
        let answered = await EdgeProbe.pingAll([h], timeout: 2.5)
        if answered[h] != nil, !isBad(h) {
            okAt[h] = Date()
            return ("https://" + h, true)
        }
        // 这个入口不通：这一次走普通线路；网是通的才记坏（断网时谁都不通），马上换次优的
        if answered[h] == nil, NetworkAuto.shared.currentPath?.online != false { markBad(h) }
        return (APIClient.base, false)
    }

    /// 现在用的入口通不通。还没点播放、先备着时问：App 刚打开、信号还没醒的那几秒常常不通，不是入口的错，不记坏
    func answers() async -> Bool {
        let h = host
        if DemoData.enabled || h == Self.directHost || isBad(h) { return true }
        if let ok = okAt[h], Date().timeIntervalSince(ok) < 300 { return true }
        guard await EdgeProbe.pingAll([h], timeout: 2.5)[h] != nil else { return false }
        okAt[h] = Date()
        return true
    }

    /// 播放中入口出错：这个入口 10 分钟内不用、不参加优选，马上换上一轮排名里次优的（没有就是普通线路），
    /// 1 分钟后再从别的入口里重新选（播放器开着就等它关了）。base：出错的那一项用的 mediaBase().base；nil = 现在用的这个
    func markDown(base: String? = nil) {
        let h = base.map { Self.hostOf($0) } ?? host
        state = .down
        markBad(h)
    }

    /// 播放器换线路用：除了 base 以外最好的、没出过错的入口（上一轮排名里排在普通线路前面的，同时 ping 一下，最多等 2.5 秒）；
    /// 没有就是普通线路（base 就是普通线路、别的也都不行时还是普通线路：播放器就再试一次直连）
    func alternateBase(excluding base: String) async -> (base: String, viaPass: Bool) {
        let direct: (base: String, viaPass: Bool) = (APIClient.base, false)
        guard !DemoData.enabled else { return direct }
        let failed = Self.hostOf(base)
        let now = Date()
        var picks: [String] = []
        let ranked = rankNetwork == networkKey && !ranking.isEmpty
        if ranked {
            // 排名里排在普通线路后面的，普通线路就比它们好
            for r in ranking where r.host != failed && !isBad(r.host, now) {
                if r.host == Self.directHost { break }
                picks.append(r.host)
            }
        } else if failed == Self.directHost || isBad(Self.directHost, now) {
            // 这种网络上还没排过名、普通线路自己就是出问题的那个：别的入口都问一下
            picks = knownCandidates().filter { $0 != failed && $0 != Self.directHost && !isBad($0, now) }
        }
        picks = Array(picks.prefix(3))
        guard !picks.isEmpty else { return direct }
        var pick: String?
        // 排第一的 1 分钟内刚确认过能用：不再问
        if let ok = okAt[picks[0]], now.timeIntervalSince(ok) < 60 {
            pick = picks[0]
        } else {
            let answered = await EdgeProbe.pingAll(picks, timeout: 2.5)
            let t = Date()
            for h in picks where answered[h] != nil { okAt[h] = t }
            let alive = picks.filter { answered[$0] != nil && !isBad($0, t) }
            // 排过名的按排名；没排过名的挑延迟最低的
            pick = ranked ? alive.first : alive.min(by: { (answered[$0] ?? .max) < (answered[$1] ?? .max) })
        }
        guard let h = pick else { return direct }
        // 现在用的就是出问题的那个（或者已经记坏了）：之后的播放也换到这个，直到下一轮优选
        if host == failed || isBad(host) { adoptChoice(h) }
        return ("https://" + h, true)
    }

    /// 签名接口（/api/stream-sign）直连没问到时改问的入口：Cloudflare 边缘入口（和直连绑在同一个 Worker 上）——
    /// 现在用的是边缘入口就用它，否则上一轮排名里最好的那个；加速节点（VPS 的 nginx 不转 /api/*）、普通线路本身、出过错的不算。没有：nil
    var apiFallbackBase: String? {
        var nodes = Set(RuntimeUpdate.shared.passNodes)
        for n in RuntimeConfig.builtIn.pass?.nodes ?? [] { nodes.insert(n.lowercased()) }
        let now = Date()
        var edges: [String] = []
        for raw in (edgeList?.hosts ?? []) + RuntimeUpdate.shared.passEdges {
            let h = raw.lowercased()
            if h != Self.directHost, !nodes.contains(h), RuntimeUpdate.allowedHost(h), !isBad(h, now), !edges.contains(h) {
                edges.append(h)
            }
        }
        guard !edges.isEmpty else { return nil }
        if edges.contains(host) { return "https://" + host }
        if rankNetwork == networkKey, let r = ranking.first(where: { edges.contains($0.host) }) { return "https://" + r.host }
        return "https://" + edges[0]
    }

    /// 马上优选一次
    func check() async {
        startOptimizing()
        await optimizing?.value
    }

    /// 网络变了（NetworkAuto 通知）：等它稳 12 秒（刚换过来常常还不稳，Wi‑Fi 边上会来回跳），还是换了一种网络、或者结果旧了，
    /// 后台重新优选（5 分钟最多一轮；播放器开着时等它关了）
    func networkChanged(online: Bool) {
        guard !DemoData.enabled else { return }
        let k = networkKey
        if k != lastNetwork {
            // 换了一种网络：之前确认过能用的不算数了（下次播放前再 ping 一下）
            if !lastNetwork.isEmpty { okAt = [:] }
            lastNetwork = k
        }
        netSettle?.cancel()
        netSettle = nil
        guard online else { return }
        netSettle = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled else { return }
            self.netSettle = nil
            if self.isStale { self.requestRound(after: 0) }
        }
    }

    /// 「获取软件更新」换了节点表：重新优选
    func nodesChanged() {
        best = nil
        okAt = [:]
        ranking = []
        gen += 1
        // 现在用的入口不在新的表里了：先回普通线路
        if !knownCandidates().contains(host) {
            adoptChoice(Self.directHost)
            UserDefaults.standard.removeObject(forKey: Self.bestKey)
        }
        requestRound(after: 1, urgent: true)
    }

    // MARK: 内部

    /// 记坏一个入口：10 分钟内不用、不参加优选；正在跑的那一轮作废；现在用的是它就马上换次优的
    private func markBad(_ h: String) {
        let now = Date()
        badUntil[h] = now.addingTimeInterval(600)
        okAt[h] = nil
        gen += 1
        if isBad(host, now) { adoptChoice(runnerUp(excluding: h)) }
        Perf.log("pass: \(h == Self.directHost ? "direct route" : h) down for 10 min, now \(host == Self.directHost ? "direct" : host)")
        requestRound(after: 60, urgent: true)
    }

    /// 上一轮排名里没出过错的第一个（排名得是这一种网络上测的）；没有：普通线路
    private func runnerUp(excluding failed: String) -> String {
        let now = Date()
        if rankNetwork == networkKey, let r = ranking.first(where: { $0.host != failed && !isBad($0.host, now) }) {
            return r.host
        }
        return Self.directHost
    }

    /// 换成另一个入口（不用等下一轮）：存在本机的那份也跟着改，下次启动接着用它
    private func adoptChoice(_ h: String) {
        guard h != host else { return }
        host = h
        let r = ranking.first(where: { $0.host == h })
        bestMbps = r?.mbps
        if var b = best {
            b.host = h
            b.mbps = r?.mbps
            if let rtt = r?.rtt { b.rtt = rtt }
            best = b
            save(b)
        }
    }

    private func save(_ b: Best) {
        if let d = try? JSONEncoder().encode(b) { UserDefaults.standard.set(d, forKey: Self.bestKey) }
    }

    private func playerShown(_ up: Bool) {
        playerUp = up
        if up {
            // 正在测速的那一轮停下（下载会和影片抢带宽），等播放器关了再测
            if let t = optimizing {
                t.cancel()
                deferredRound = true
                urgentRound = true
            }
        } else if deferredRound {
            deferredRound = false
            requestRound(after: 5)
        }
    }

    /// 过 delay 秒再看要不要优选一轮（已经排着一个就不再排）
    private func requestRound(after delay: TimeInterval, urgent: Bool = false) {
        guard !DemoData.enabled else { return }
        if urgent { urgentRound = true }
        guard pendingRound == nil else { return }
        pendingRound = Task { @MainActor in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            self.pendingRound = nil
            self.fireRound()
        }
    }

    private func fireRound() {
        guard !DemoData.enabled else { return }
        let urgent = urgentRound
        guard urgent || isStale else { return }
        // 断网：等网回来（networkChanged 会再看）
        guard NetworkAuto.shared.currentPath?.online != false else { return }
        if playerUp {
            deferredRound = true
            return
        }
        // 上一轮还在跑：跑完再看
        if optimizing != nil {
            requestRound(after: 15)
            return
        }
        if !urgent, let l = lastRoundAt {
            let wait = Self.minRoundGap - Date().timeIntervalSince(l)
            if wait > 0 {
                requestRound(after: wait + 1)
                return
            }
        }
        urgentRound = false
        startOptimizing()
    }

    /// 同一时间只跑一轮
    private func startOptimizing() {
        guard optimizing == nil, !DemoData.enabled else { return }
        optimizing = Task { @MainActor in
            await self.runOptimize()
            self.optimizing = nil
        }
    }

    private func runOptimize() async {
        guard !DemoData.enabled else { return }
        let g = gen
        let net = networkKey
        // 「5 分钟一轮」从开始算（作废了的也算）
        lastRoundAt = Date()
        // 已经有能用的入口时不把状态改成「正在检测」（账户页那一行不闪），只有第一次、或者不通了才显示
        if case .ready = state {} else { state = .checking }
        let hosts = await candidates()
        // 1. 延迟：同时问，每个两次取快的
        var rtts: [(host: String, rtt: Int)] = []
        await withTaskGroup(of: (String, Int?).self) { group in
            for h in hosts {
                group.addTask {
                    let a = await EdgeProbe.ping(h, timeout: 3)
                    guard a != nil else { return (h, nil) }
                    let b = await EdgeProbe.ping(h, timeout: 3)
                    return (h, [a, b].compactMap { $0 }.min())
                }
            }
            for await (h, r) in group {
                if let r { rtts.append((h, r)) }
            }
        }
        guard !Task.isCancelled, g == gen, net == networkKey else {
            roundDiscarded()
            return
        }
        let now = Date()
        for r in rtts { okAt[r.host] = now }
        guard !rtts.isEmpty else {
            // 一个都没回（网很差、或者刚断）：回普通线路，不留着可能坏了的入口；1 分钟后可以再测
            okAt = [:]
            if host != Self.directHost {
                host = Self.directHost
                bestMbps = nil
            }
            best = nil
            state = .down
            discards = 0
            lastRoundAt = now.addingTimeInterval(60 - Self.minRoundGap)
            Perf.log("pass optimize: 0/\(hosts.count) reachable, using the direct route")
            return
        }
        rtts.sort { $0.rtt < $1.rtt }
        // 2. 速度：延迟最低的三个，一个接一个下（同时下会互相抢带宽，测不准）
        // 测得省一点：Wi‑Fi 每个最多 1 MB；按流量计费的网络、或者延迟 300 ms 以上（下得再多也多半在测 TCP 慢启动）256 KB
        let cap = (NetworkAuto.shared.metered || rtts[0].rtt > 300) ? 256 << 10 : 1 << 20
        var tested: [Rank] = []
        for c in rtts.prefix(3) {
            // 播放器开了（这一轮已被取消）：不再下
            if Task.isCancelled || playerUp { break }
            let r = await NetworkProbe.run(maxBytes: cap, base: "https://" + c.host)
            let rtt = r.rttMs.map { Int($0.rounded()) } ?? c.rtt
            tested.append(Rank(host: c.host, rtt: rtt, mbps: r.mbps))
        }
        guard !Task.isCancelled, !playerUp, g == gen, net == networkKey else {
            roundDiscarded()
            return
        }
        // 赢的：快 8% 以上才算更快；差不到 8% 的看延迟
        var winner: Rank?
        for c in tested {
            guard let m = c.mbps else { continue }
            if let w = winner, let wm = w.mbps {
                if m > wm * 1.08 || (m >= wm * 0.92 && c.rtt < w.rtt) { winner = c }
            } else {
                winner = c
            }
        }
        let w = winner ?? Rank(host: rtts[0].host, rtt: rtts[0].rtt, mbps: nil)
        // 排名：赢的、其余测出速度的（按速度）、没测速的（按延迟）、测速没下成的放最后
        var ranked: [Rank] = [w]
        ranked += tested.filter { $0.host != w.host && $0.mbps != nil }.sorted { ($0.mbps ?? 0) > ($1.mbps ?? 0) }
        let probeFailed = tested.filter { $0.host != w.host && $0.mbps == nil }
        for c in rtts where !ranked.contains(where: { $0.host == c.host }) && !probeFailed.contains(where: { $0.host == c.host }) {
            ranked.append(Rank(host: c.host, rtt: c.rtt, mbps: nil))
        }
        ranked += probeFailed
        ranking = ranked
        rankNetwork = net
        discards = 0
        // 出过错的不选（全都出过错时也都测了一遍，但还是不用它们）；一个都不行：普通线路
        let pick = ranked.first(where: { !isBad($0.host) }) ?? Rank(host: Self.directHost, rtt: w.rtt, mbps: nil)
        host = pick.host
        bestMbps = pick.mbps
        state = .ready(rttMs: pick.rtt)
        let b = Best(host: pick.host, network: net, at: Date(), mbps: pick.mbps, rtt: pick.rtt)
        best = b
        save(b)
        Perf.log("pass optimize: \(rtts.count)/\(hosts.count) reachable, using \(pick.host) (\(pick.rtt) ms, \(pick.mbps.map { String(format: "%.1f", $0) } ?? "-") Mbps)")
    }

    /// 这一轮作废（播放器开了、中途记坏了入口 / 换了节点表、换了网络）：不改现在用的入口，过会儿再测
    private func roundDiscarded() {
        if case .checking = state { state = .off }
        discards += 1
        Perf.log("pass optimize: discarded")
        guard discards <= 3 else { return }
        urgentRound = true
        if playerUp { deferredRound = true } else { requestRound(after: 15) }
    }

    /// 知道的全部入口（不再去问 /api/edge）：Worker 列出来的（还没问到就是 Worker 直连）+ 下发的边缘入口 + 下发的加速节点
    private func knownCandidates() -> [String] {
        var out: [String] = []
        for raw in (edgeList?.hosts ?? [Self.directHost]) + RuntimeUpdate.shared.passEdges + RuntimeUpdate.shared.passNodes {
            let h = raw.lowercased()
            if RuntimeUpdate.allowedHost(h), !out.contains(h) { out.append(h) }
        }
        return out
    }

    /// 参加优选的入口（去重；最近出过错的先不要）
    private func candidates() async -> [String] {
        _ = await edgeHosts()
        let out = knownCandidates()
        let now = Date()
        let usable = out.filter { !isBad($0, now) }
        // 全都出过错：还是都试一遍（选的时候还是不用它们，只为排名）
        return usable.isEmpty ? out : usable
    }

    /// /api/edge 里的 hosts（Worker 变量 EDGE_HOSTS 配的那几个，当前这个排第一）。
    /// 问到了记 6 小时；没问到先用上次问到的（一次都没问到就只有 Worker 直连），1 分钟后再问
    private func edgeHosts() async -> [String] {
        if let e = edgeList, Date().timeIntervalSince(e.at) < (e.ok ? Self.freshFor : 60) { return e.hosts }
        if let hosts = await EdgeProbe.edgeHosts() {
            edgeList = (hosts, Date(), true)
            return hosts
        }
        let keep = edgeList?.hosts ?? [Self.directHost]
        edgeList = (keep, Date(), false)
        return keep
    }
}

/// 入口探针：不在主线程上（优选时同时问好几个入口）
enum EdgeProbe {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    /// 经这个入口转到 Worker 的那一条通不通：通了回延迟（毫秒）
    static func ping(_ host: String, timeout: TimeInterval) async -> Int? {
        guard let url = URL(string: "https://" + host + "/api/edge/ping?b=0") else { return nil }
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        let t0 = Date()
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return max(1, Int(Date().timeIntervalSince(t0) * 1000))
    }

    /// 同时问几个入口，总共最多等 timeout 秒（单个请求的超时只管「多久没动静」，这里把总时间也收住）：回通了的那些和延迟
    static func pingAll(_ hosts: [String], timeout: TimeInterval) async -> [String: Int] {
        guard !hosts.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, Int?)?.self, returning: [String: Int].self) { group in
            for h in hosts {
                group.addTask {
                    let ms = await EdgeProbe.ping(h, timeout: timeout)
                    return (h, ms)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            var out: [String: Int] = [:]
            var left = hosts.count
            while left > 0, let next = await group.next() {
                // 到点了：没回的算不通
                guard let r = next else { break }
                left -= 1
                if let ms = r.1 { out[r.0] = ms }
            }
            group.cancelAll()
            return out
        }
    }

    private struct EdgeInfo: Decodable {
        let hosts: [String]?
    }

    /// Worker 列出来的入口（/api/edge 的 hosts）
    static func edgeHosts() async -> [String]? {
        guard let url = URL(string: APIClient.base + "/api/edge") else { return nil }
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let info = try? JSONDecoder().decode(EdgeInfo.self, from: data),
              let hosts = info.hosts, !hosts.isEmpty else { return nil }
        return hosts
    }
}
