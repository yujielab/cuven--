import Foundation

/// 自己的几台设备互相叫一声：刚写过哪几份，别的开着的设备马上去拉那几份，不用等它们下次回到前台。
/// · 走收件箱那条长连接（WatchInboxStore），只说固定的几个词和服务器的 8 位编号，没有片名、路径、地址，云端也不存；
/// · 收件箱说还有几台别的设备连着（others）：一台都没有就不发。后台还是老的不会说，那就一直不发；
/// · 收到的攒一小会儿一起拉，同一份隔几秒才再拉；正放着影片时先记下，关了播放器再拉：不在看着的时候动它的进度；
/// · 漏了的（在后台、断着）：回到前台照旧自己拉
@MainActor
final class CloudNudge {
    static let shared = CloudNudge()

    /// 几秒（测试里缩短）：攒多久一起发、一起拉；同一份隔多久才再拉；关了播放器等多久
    var calm = 0.4, gap = 5.0, rest = 2.0
    /// 发出去的（WatchInboxStore 接上）
    var send: ([String]) -> Void = { _ in }

    /// 还有几台别的设备连着
    private(set) var others = 0
    /// 上次有别的设备一起连着是什么时候
    private(set) var met = Date.distantPast
    private var out = Set<String>()
    private var todo = Set<String>()
    private var done: [String: Date] = [:]
    private var sending: Task<Void, Never>?
    private var pulling: Task<Void, Never>?

    /// 最近有别的设备也开着：回到前台时拉得勤一点，在后台那一会儿它可能改过
    var isShared: Bool { others > 0 || Date().timeIntervalSince(met) < 3600 }

    // MARK: 收件箱（WatchInboxStore 叫）

    func peers(_ n: Int) {
        if n > 0 || others > 0 { met = Date() }
        others = max(0, n)
        if n <= 0 { out = [] }
    }

    /// 断开了
    func alone() { peers(0) }

    /// 换了人、退出登录
    func clear() {
        sending?.cancel()
        pulling?.cancel()
        (sending, pulling, out, todo, done, others, met) = (nil, nil, [], [], [:], 0, .distantPast)
    }

    // MARK: 这台改了

    /// 这一份写上去了：叫别的设备来拿
    func tell(_ what: String) {
        guard others > 0 else { return }
        out.insert(what)
        guard sending == nil else { return }
        sending = Task {
            try? await Task.sleep(nanoseconds: UInt64(calm * 1e9))
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    /// 在这台媒体服务器上看到哪儿变了（停了、标了已看）：别的设备直接去问那台服务器。没同意 Cuven Max Cloud 的、不进云端的（Plex）一句都不说
    func tell(state server: String) {
        guard ExternalCloud.shared.agreed, ExternalStore.shared.servers.first(where: { $0.id == server })?.kind.joinsCloud != false else { return }
        tell("state:" + server)
    }

    /// 攒着的马上发（退到后台）
    func flush() {
        sending?.cancel()
        sending = nil
        guard others > 0, !out.isEmpty else { return }
        let l = out.sorted()
        out = []
        send(l)
    }

    // MARK: 别的设备改了

    func heard(_ what: [String]) {
        todo.formUnion(what)
        wind(calm)
    }

    /// 停下来、关掉了播放器（CloudSync.progressSettled）、回到前台：等着的可以拉了
    func settled() {
        guard !todo.isEmpty else { return }
        pulling?.cancel()
        pulling = nil
        wind(rest)
    }

    private func wind(_ seconds: Double) {
        guard pulling == nil, !todo.isEmpty else { return }
        pulling = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            guard !Task.isCancelled else { return }
            pulling = nil
            pull()
        }
    }

    private func pull() {
        let now = Date(), open = PlayerCoordinator.shared.isOpen
        let free = todo.filter { !open || !Self.waits($0) }, due = free.filter { now.timeIntervalSince(done[$0] ?? .distantPast) >= gap }
        todo.subtract(due)
        for x in due { done[x] = now }
        CloudSync.shared.pull(CloudSync.Name.allCases.filter { due.contains($0.rawValue) })
        // 网络速度存在个人资料那一份里（ProfileStore）
        if due.contains("playback") { ProfileStore.shared.nudged() }
        if due.contains("servers") { ExternalCloud.shared.nudged() }
        if due.contains("shares"), ExternalShare.shared.sent != nil { Task { await ExternalShare.shared.refresh() } }
        if due.contains("gifts") { ExternalGifts.shared.refresh(force: true) }
        for x in due where x.hasPrefix("state:") { ExternalStore.shared.pullStates(least: 3, only: String(x.dropFirst(6))) }
        // 刚拉过的那几份再等等；只剩等播放器关的，等它来叫（settled）
        if free.count > due.count { wind(gap) }
    }

    /// 正放着影片时不动的：看到哪儿、播放设置
    private static func waits(_ x: String) -> Bool { ["progress", "external", "playback"].contains(x) || x.hasPrefix("state:") }
}
