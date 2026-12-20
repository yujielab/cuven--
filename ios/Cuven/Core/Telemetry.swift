import Foundation
import UIKit
import CFNetwork

// MARK: - 用户分析遥测（报给账户服务 security.cuven.us）
//
// 统筹会话的后端写好了 POST /v1/me/telemetry（带登录令牌）：收这台设备的画像、这一段用了多少、开着哪些功能、
// 最近做了什么、以及量到各边缘 / 各区域的往返时延。只收 App 本来就看得到的信息（和「报告问题」Feedback 同一类），
// 不碰通讯录、相册、精确位置这些要授权的东西。演示模式（DemoData.enabled）一概不采、不写、不报；只有登录着才报。
//
// 原生网络信号（nativeSignals，2026-12-20）：判断有没有在翻墙、辅助估真实地区——只读设备自己的网络配置
// （隧道接口在不在场、系统代理开没开、系统级 VPN 活动没有），都不要权限、不发网络；拿不到就不带那个键。
//
// 怎么攒、怎么报（照 UsageReporter 的样子）：
//   · 别处几个关键点记一笔（Telemetry.shared.count(.play)、.event("search", "…")）；计数是「自上次上报以来的增量」，
//     事件是最近的操作（滚动留最近 60 条）。都落在 UserDefaults，App 被杀掉也不丢。
//   · 回到前台先报一次、之后每 6 分钟报一次、退到后台把没报的报掉（beginBackgroundTask）。
//   · 报成功（含被限流 throttled）就把报出去的那一截计数减掉、把报出去的事件去掉（报的时候又记的留着下次报）。
//   · RTT 一次会话量一轮就够：回前台时在后台量 stream.cuven.online/health（最近边缘）和 probe.cuven.us 各区域，
//     结果缓存、随每次遥测一起报；probe.cuven.us 连不上就整个 probes 不带（优雅降级，不报错、不卡启动）。

@MainActor
final class Telemetry {
    static let shared = Telemetry()

    /// 攒着的东西都存这一项（UserDefaults）
    private static let storeKey = "cuven_telemetry"
    /// 每安装一个稳定 id：优先 identifierForVendor，取不到就本机生成一个存下来
    private static let deviceIdKey = "cuven_telemetry_device_id"

    /// 两次上报之间最短间隔（后端另有 20 秒限流）
    private static let interval: TimeInterval = 360
    /// 久置后回前台算新会话的门槛
    private static let newSessionGap: TimeInterval = 1800
    private static let maxEvents = 60
    /// 量 RTT 的区域（和 probe worker 对齐）
    private static let regions = ["wnam", "enam", "sam", "weur", "eeur", "apac", "oc", "afr", "me"]

    // MARK: 记账用的几样

    enum Counter { case play, playSeconds, search, error }

    private struct Event: Codable {
        var at: Int64
        var event: String
        var detail: String
    }

    private struct Probe: Codable {
        var region: String
        var rtt: Int
    }

    /// 落盘的那一份（增量计数 + 最近事件 + 会话标记）
    private struct Store: Codable {
        var plays = 0
        var playSeconds = 0
        var searches = 0
        var errors = 0
        var events: [Event] = []
        /// 本次是不是新会话（冷启动 / 久置后回前台置真）
        var newSession = true
        /// 本段前台累计秒数（到上次上报为止没清掉的那部分）
        var fgAccum: Double = 0

        var hasCounts: Bool { plays != 0 || playSeconds != 0 || searches != 0 || errors != 0 }
    }

    private var store = Store()
    private var deviceId = ""

    private var sending = false
    private var loop: Task<Void, Never>?
    private var lastReport = Date.distantPast

    /// 前台这一段从什么时候起算（nil = 现在在后台）
    private var fgStart: Date?
    /// 最近一次退到后台的时刻（判断回来算不算新会话）
    private var lastBackground: Date?

    /// 量到的往返时延（毫秒），一次会话量一轮、缓存着随遥测一起报
    private var rttStarted = false
    private var edgeRtt: Int?
    private var probes: [Probe] = []

    private init() {
        load()
    }

    // MARK: 启动

    /// App 起来时一次（CuvenApp）：定 deviceId、冷启动算新会话
    func start() {
        guard !DemoData.enabled else { return }
        deviceId = Self.resolveDeviceId()
        store.newSession = true
        save()
    }

    // MARK: 记账（App 别处的关键点调）

    /// 计一笔（play / search / error 各加一；playSeconds 用 by: 指定）
    func count(_ counter: Counter, by n: Int = 1) {
        guard !DemoData.enabled, n > 0 else { return }
        switch counter {
        case .play: store.plays += n
        case .playSeconds: store.playSeconds += n
        case .search: store.searches += n
        case .error: store.errors += n
        }
        save()
    }

    /// 记一条最近操作（短名 + 短描述）：滚动留最近 60 条
    func event(_ name: String, _ detail: String = "") {
        guard !DemoData.enabled else { return }
        let e = Event(at: Int64(Date().timeIntervalSince1970 * 1000),
                      event: String(name.prefix(32)),
                      detail: String(detail.prefix(120)))
        store.events.append(e)
        if store.events.count > Self.maxEvents {
            store.events.removeFirst(store.events.count - Self.maxEvents)
        }
        save()
    }

    /// 搜索框打字：防抖——同一次输入停下 1.2 秒才算一次搜索（逐字过滤会把计数冲爆）
    private var searchDebounce: Task<Void, Never>?
    func searchTyped(_ raw: String) {
        guard !DemoData.enabled else { return }
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        searchDebounce?.cancel()
        guard q.count >= 2 else { return }
        searchDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            if Task.isCancelled { return }
            self?.count(.search)
            self?.event("search", String(q.prefix(40)))
        }
    }

    // MARK: 生命周期（CuvenApp 的 scenePhase 里挂）

    /// 回到前台：久置回来算新会话；量一轮 RTT（只量一次）；没报的先报，之后每隔一阵报一次
    func appActive() {
        guard !DemoData.enabled else { return }
        if let last = lastBackground, Date().timeIntervalSince(last) > Self.newSessionGap {
            store.newSession = true
            save()
        }
        fgStart = Date()
        startRTTIfNeeded()
        Task { await self.send() }
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.interval))
                if Task.isCancelled { return }
                await self?.send()
            }
        }
    }

    /// 退到后台：结掉前台计时、停掉定时，没报的马上报（向系统多要一点时间）
    func appBackground() {
        guard !DemoData.enabled else { return }
        lastBackground = Date()
        if let s = fgStart {
            store.fgAccum += Date().timeIntervalSince(s)
            fgStart = nil
            save()
        }
        loop?.cancel()
        loop = nil
        guard loggedIn else { return }
        let bg = TelemetryBackgroundTask()
        bg.id = UIApplication.shared.beginBackgroundTask(withName: "cuven-telemetry") {
            MainActor.assumeIsolated { bg.end() }
        }
        Task {
            await self.send()
            bg.end()
        }
    }

    // MARK: 上报

    private var loggedIn: Bool { TokenBroker.stored() != nil }

    private func send() async {
        guard !sending, !DemoData.enabled, loggedIn else { return }
        // 没新会话、没计数、没事件，而且离上次没多久：不打扰后端
        if !store.newSession, !store.hasCounts, store.events.isEmpty,
           Date().timeIntervalSince(lastReport) < Self.interval { return }
        sending = true
        defer { sending = false }

        // 快照：报出去的那一截，成了再减掉（报的时候又记的留着下次）
        let sentPlays = store.plays, sentSeconds = store.playSeconds
        let sentSearches = store.searches, sentErrors = store.errors
        let sentEvents = store.events.count
        let fg = store.fgAccum + (fgStart.map { Date().timeIntervalSince($0) } ?? 0)
        let wasNew = store.newSession

        let body = reportBody(plays: sentPlays, playSeconds: sentSeconds, searches: sentSearches,
                              errors: sentErrors, events: Array(store.events.prefix(sentEvents)),
                              newSession: wasNew, fg: fg)

        struct Reply: Decodable { var ok: Bool?; var throttled: Bool? }
        switch await SecurityAPI.authedJSON("POST", "/v1/me/telemetry", body, as: Reply.self) {
        case .success:
            // 成功（含被限流 throttled：当成功，不重试）：把报出去的减掉
            store.plays = max(0, store.plays - sentPlays)
            store.playSeconds = max(0, store.playSeconds - sentSeconds)
            store.searches = max(0, store.searches - sentSearches)
            store.errors = max(0, store.errors - sentErrors)
            if sentEvents > 0 { store.events.removeFirst(min(sentEvents, store.events.count)) }
            store.newSession = false
            store.fgAccum = 0
            if fgStart != nil { fgStart = Date() }
            lastReport = Date()
            save()
        case .failure:
            // 没登录 / 登录失效 / 账户停用 / 连不上 / 被挡：攒着下次再报（事件最多 60 条，计数是小数字，不会涨没边）
            break
        }
    }

    private func reportBody(plays: Int, playSeconds: Int, searches: Int, errors: Int,
                            events: [Event], newSession: Bool, fg: TimeInterval) -> [String: Any] {
        var body: [String: Any] = [
            "deviceId": deviceId.isEmpty ? Self.resolveDeviceId() : deviceId,
            "device": deviceProfile(),
            "session": ["new": newSession, "fg": Int(max(0, fg))],
            "counts": ["plays": plays, "playSeconds": playSeconds, "searches": searches, "errors": errors],
            "features": features(),
            "events": events.map { ["at": $0.at, "event": $0.event, "detail": $0.detail] as [String: Any] }
        ]
        if let edgeRtt { body["edgeRtt"] = edgeRtt }
        if !probes.isEmpty { body["probes"] = probes.map { ["region": $0.region, "rtt": $0.rtt] as [String: Any] } }
        for (k, v) in nativeSignals() { body[k] = v }
        return body
    }

    // MARK: 设备画像（都是 App 本来就看得到的）

    private func deviceProfile() -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = Int(info["CFBundleVersion"] as? String ?? "") ?? 0
        let device = UIDevice.current
        let win = FeedbackCenter.keyWindow()
        let screen = win?.windowScene?.screen.bounds.size ?? win?.bounds.size ?? .zero
        let mem = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return [
            "model": Self.modelIdentifier(),
            "os": "\(device.systemName) \(device.systemVersion)",
            "form": form(),
            "appBuild": build,
            "appVersion": SecurityAPI.appVersion,
            "locale": Locale.current.identifier,
            "tz": TimeZone.current.identifier,
            "offset": TimeZone.current.secondsFromGMT() / 60,
            "screen": "\(Int(screen.width))x\(Int(screen.height))",
            "network": NetworkAuto.shared.currentPath?.kind.rawValue ?? "other",
            "memGB": (mem * 100).rounded() / 100
        ]
    }

    /// iPhone Duo（可折叠）→ "duo"；别的 iPad → "ipad"、iPhone → "iphone"（参考 DuoLayout）
    private func form() -> String {
        if UIDevice.current.userInterfaceIdiom == .pad { return "ipad" }
        let size = FeedbackCenter.keyWindow()?.bounds.size ?? DuoLayout.initialWindowSize
        if DuoLayout.isFolded(window: size) || DuoLayout.isColumn(window: size) { return "duo" }
        return "iphone"
    }

    /// 这台设备开着哪些功能（读得到就读，读不到就不带那个键）
    private func features() -> [String: Int] {
        let d = UserDefaults.standard
        var f: [String: Int] = [:]
        // 插帧（自研 / 系统）开着没有
        f["fi"] = FrameInterpolation.mode != .off ? 1 : 0
        f["fi_hdr"] = FrameInterpolation.hdr ? 1 : 0
        f["fi_neural"] = FrameInterpolation.neural ? 1 : 0
        // 自动预缓存（随 Wi‑Fi 下载）
        f["download"] = AutoDownload.enabled ? 1 : 0
        // 自动接下一集
        f["autoplay"] = (d.object(forKey: PlayerCoordinator.autoplayKey) as? Bool ?? true) ? 1 : 0
        // 晃动报告问题
        f["shake"] = FeedbackCenter.shakeEnabled ? 1 : 0
        // 直播字幕
        f["live_cc"] = d.bool(forKey: "cuven_live_captions") ? 1 : 0
        return f
    }

    // MARK: 原生网络信号（判断有没有在翻墙：本机即时读，不要权限、不发网络、读不到就省）
    //
    // 都是设备自己的网络配置（和「设置 › 通用 › VPN 与设备管理」看得到的同一类）：
    //   · 网络接口里有没有在用的隧道口（utun / ipsec / ppp / tap / tun 在场且 up）——第三方 VPN 常建这些；
    //   · 系统代理开没开、系统级 VPN 在不在活动（CFNetworkCopySystemProxySettings 的 __SCOPED__）。
    // 不碰 STUN 真实 IP、装机 App、字体这些。
    private func nativeSignals() -> [String: Any] {
        var out: [String: Any] = [:]

        // 1) 网络接口：有没有在用的隧道口
        var vpnIfaces: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0 {
            var p = ifap
            while let cur = p {
                let name = String(cString: cur.pointee.ifa_name)
                let low = name.lowercased()
                if low.hasPrefix("utun") || low.hasPrefix("ipsec") || low.hasPrefix("ppp")
                    || low.hasPrefix("tap") || low.hasPrefix("tun") {
                    if (cur.pointee.ifa_flags & UInt32(IFF_UP)) != 0, !vpnIfaces.contains(name) {
                        vpnIfaces.append(name)
                    }
                }
                p = cur.pointee.ifa_next
            }
            freeifaddrs(ifap)
        }
        if !vpnIfaces.isEmpty {
            out["vpnIface"] = true
            out["ifaces"] = Array(vpnIfaces.prefix(6))
            if let proto = Self.vpnProtoGuess(vpnIfaces) { out["vpnProto"] = proto }
        }

        // 2) 系统代理 / 系统级 VPN 活动
        if let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
           let cf = raw as? [String: Any] {
            let httpOn = (cf["HTTPEnable"] as? Int ?? 0) != 0
            let httpsOn = (cf["HTTPSEnable"] as? Int ?? 0) != 0
            let pac = (cf["ProxyAutoConfigEnable"] as? Int ?? 0) != 0 || cf["ProxyAutoConfigURLString"] != nil
            if httpOn || httpsOn || pac { out["proxyCfg"] = true }
            if let scoped = cf["__SCOPED__"] as? [String: Any] {
                let active = scoped.keys.contains { k in
                    let l = k.lowercased()
                    return l.hasPrefix("utun") || l.hasPrefix("ipsec") || l.hasPrefix("ppp") || l.hasPrefix("tap") || l.hasPrefix("tun")
                }
                if active { out["vpnActive"] = true }
            }
        }

        return out
    }

    /// 从隧道接口名粗分 VPN 协议（后端 geoVpnProto 再细分）
    private static func vpnProtoGuess(_ ifaces: [String]) -> String? {
        for n in ifaces.map({ $0.lowercased() }) {
            if n.hasPrefix("ipsec") { return "IPsec" }
            if n.hasPrefix("ppp") { return "PPP" }
            if n.hasPrefix("tap") || n.hasPrefix("tun") { return "OpenVPN" }
            if n.hasPrefix("utun") { return "utun" }
        }
        return nil
    }

    // MARK: RTT（一次会话量一轮）

    private func startRTTIfNeeded() {
        guard !rttStarted, !DemoData.enabled else { return }
        rttStarted = true
        Task { await self.measureRTT() }
    }

    private func measureRTT() async {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let session = URLSession(configuration: config)

        if let edge = URL(string: "https://stream.cuven.online/health"),
           let ms = await Self.minRTT(session, url: edge, tries: 3) {
            edgeRtt = Int(ms.rounded())
        }

        var out: [Probe] = []
        for r in Self.regions {
            guard let url = URL(string: "https://probe.cuven.us/p?r=\(r)") else { continue }
            if let ms = await Self.minRTT(session, url: url, tries: 2) {
                out.append(Probe(region: r, rtt: Int(ms.rounded())))
            }
        }
        // probe.cuven.us 整个连不上：不带 probes（优雅降级）
        if !out.isEmpty { probes = out }
    }

    /// 发几次轻请求、取最小的往返毫秒（减噪）；一次都没成就 nil
    private static func minRTT(_ session: URLSession, url: URL, tries: Int) async -> Double? {
        var best: Double?
        for _ in 0..<tries {
            var r = URLRequest(url: url, timeoutInterval: 6)
            r.httpMethod = "GET"
            r.cachePolicy = .reloadIgnoringLocalCacheData
            let t = Date()
            guard let (_, resp) = try? await session.data(for: r),
                  let http = resp as? HTTPURLResponse, http.statusCode < 500 else { continue }
            let ms = Date().timeIntervalSince(t) * 1000
            best = best.map { Swift.min($0, ms) } ?? ms
        }
        return best
    }

    // MARK: deviceId、机型

    private static func resolveDeviceId() -> String {
        let d = UserDefaults.standard
        if let saved = d.string(forKey: deviceIdKey), !saved.isEmpty { return saved }
        let id = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        d.set(id, forKey: deviceIdKey)
        return id
    }

    /// 机型代号（iPhone17,1 这种；参考 Feedback.modelIdentifier）
    private static func modelIdentifier() -> String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // MARK: 存取

    private func load() {
        guard !DemoData.enabled,
              let data = UserDefaults.standard.data(forKey: Self.storeKey),
              let s = try? JSONDecoder().decode(Store.self, from: data) else { return }
        store = s
    }

    private func save() {
        guard !DemoData.enabled, let data = try? JSONEncoder().encode(store) else { return }
        UserDefaults.standard.set(data, forKey: Self.storeKey)
    }
}

@MainActor
private final class TelemetryBackgroundTask {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
