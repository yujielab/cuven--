// 本机（Linux）上跑一起看同步引擎用的替身：假的 AVFoundation / UIKit / App 里别的类型。只给模拟用，不进仓库。
@_exported import Foundation
@_exported import FoundationNetworking
import Glibc

func clock_gettime_nsec_np(_ id: Int32) -> UInt64 {
    var ts = timespec()
    clock_gettime(id, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}
func nowMS() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000 }

// MARK: 文案
func L(_ s: String) -> String { s }
func L(_ s: String, _ ctx: String) -> String { s }
enum L10n {
    static func t(_ s: String?) -> String? { s }
    static func t(_ s: String) -> String { s }
}

/// 邀请链接（WatchLink）用的前缀
enum DeepLink { static let scheme = "cuven" }

// MARK: CoreMedia
struct CMTime: Equatable {
    var seconds: Double
    init(seconds: Double, preferredTimescale: Int32) { self.seconds = seconds }
    static let zero = CMTime(seconds: 0, preferredTimescale: 600)
}
struct CMTimeRange { var start: CMTime; var end: CMTime }
struct RangeValue { var timeRangeValue: CMTimeRange }

// MARK: KVO
final class NSKeyValueObservation {
    private let onCancel: () -> Void
    init(_ c: @escaping () -> Void) { onCancel = c }
    deinit { onCancel() }
}
struct KVOOptions: OptionSet { let rawValue: Int; static let new = KVOOptions(rawValue: 1) }

// MARK: 模拟的参数
@MainActor enum Sim {
    static var startLatency = 0.07      // 按「放」到真的走起来
    static var startJitter = 0.012
    static var seekInBuffer = 0.10      // 已经下好的地方精确跳一下
    static var seekJitter = 0.03
    static var seekNetwork = 0.7        // 没下好的地方：到能出画面
    static var likelyAfterSeek = 0.25   // 之后到「数据够放」
    static var throughput = 3.0         // 下载比播放快几倍
    static var jumpOnStart = true       // 起步、卡完接着放时报「时间跳了」（真的系统会）
    static var jumpFirst = true         // 卡完接着放：先报「时间跳了」，再说「在放了」
    static var t0 = nowMS()
    static var verbose = true
    static var badRates: [Float] = []
    static var counts: [String: Int] = [:]
    static func log(_ s: String) {
        if verbose { print(String(format: "%7.2f  %@", (nowMS() - t0) / 1000, s)) }
    }
    static func count(_ k: String) { counts[k, default: 0] += 1 }
    static func rnd(_ j: Double) -> Double { Double.random(in: -j...j) }
    /// 起步要多久照这张单子一个个来（用完从头再来）；空着就用 startLatency ± startJitter
    static var startScript: [Double] = []
    static var startIndex = 0
    static func nextStart() -> Double {
        guard !startScript.isEmpty else { return startLatency + rnd(startJitter) }
        defer { startIndex += 1 }
        return startScript[startIndex % startScript.count]
    }
}

// MARK: AVPlayerItem
@MainActor final class AVPlayerItem {
    enum Status { case unknown, readyToPlay, failed }
    static let timeJumpedNotification = Notification.Name("AVPlayerItemTimeJumped")
    var status: Status = .unknown { didSet { for h in statusObs.values { h() } } }
    var duration = CMTime(seconds: 7200, preferredTimescale: 600)
    weak var player: AVPlayer?
    private var statusObs: [Int: () -> Void] = [:]
    private var obsID = 0
    var isPlaybackLikelyToKeepUp: Bool { player?.likely ?? false }
    var loadedTimeRanges: [RangeValue] {
        guard let p = player, p.dataReady else { return [] }
        return [RangeValue(timeRangeValue: CMTimeRange(start: CMTime(seconds: p.bufFrom, preferredTimescale: 600),
                                                       end: CMTime(seconds: p.bufTo, preferredTimescale: 600)))]
    }
    func observe<V>(_ kp: KeyPath<AVPlayerItem, V>, options: KVOOptions = [], changeHandler: @escaping @Sendable (AVPlayerItem, Any?) -> Void) -> NSKeyValueObservation {
        obsID += 1
        let id = obsID
        statusObs[id] = { [weak self] in if let self { changeHandler(self, nil) } }
        return NSKeyValueObservation { [weak self] in Task { @MainActor in self?.statusObs[id] = nil } }
    }
}

// MARK: AVPlayer（真实时间里跑的假播放器）
@MainActor final class AVPlayer {
    enum TimeControlStatus { case paused, waitingToPlayAtSpecifiedRate, playing }
    enum WaitingReason { case toMinimizeStalls, evaluatingBufferingRate, noItemToPlay }
    struct RateDidChangeReason: Equatable {
        var rawValue: String
        static let setRateCalled = RateDidChangeReason(rawValue: "setRateCalled")
        static let setRateFailed = RateDidChangeReason(rawValue: "setRateFailed")
        static let audioSessionInterrupted = RateDidChangeReason(rawValue: "audioSessionInterrupted")
        static let appBackgrounded = RateDidChangeReason(rawValue: "appBackgrounded")
    }
    static let rateDidChangeNotification = Notification.Name("AVPlayerRateDidChange")
    static let rateDidChangeReasonKey = "AVPlayerRateDidChangeReasonKey"

    var currentItem: AVPlayerItem?
    var isExternalPlaybackActive = false
    var defaultRate: Float = 1
    private(set) var timeControlStatus: TimeControlStatus = .paused { didSet { if oldValue != timeControlStatus { fire(\AVPlayer.timeControlStatus) } } }
    private(set) var reasonForWaitingToPlay: WaitingReason? { didSet { if oldValue != reasonForWaitingToPlay { fire(\AVPlayer.reasonForWaitingToPlay) } } }
    private var _rate: Float = 0
    var rate: Float {
        get { _rate }
        set {
            if newValue == 0 { pause() } else if _rate == 0 { _rate = newValue; noteRate(); begin(immediately: false) } else if newValue != _rate {
                let p = pos; _rate = newValue; basePos = p; baseAt = nowMS(); noteRate()
            }
        }
    }
    // 时间
    private var basePos = 0.0, baseAt = 0.0, moving = false
    var pos: Double { moving ? basePos + (nowMS() - baseAt) / 1000 * Double(_rate) : basePos }
    // 数据
    var bufFrom = 0.0
    private var bufBase = 0.0, bufAt = 0.0, readyAt = 0.0, likelyAt = 0.0
    var stalledNet = false          // 网络停了：不再下
    var dataReady: Bool { nowMS() >= readyAt }
    var bufTo: Double {
        guard dataReady else { return bufFrom }
        if stalledNet { return bufBase }
        return min(bufBase + (nowMS() - max(bufAt, readyAt)) / 1000 * Sim.throughput, max(pos, bufFrom) + 40)
    }
    var likely: Bool { dataReady && nowMS() >= likelyAt && bufTo - pos >= 0.8 }
    private var epoch = 0
    private var seekEpoch = 0
    private var pendingSeek: ((Bool) -> Void)?
    private var observers: [Int: (AnyKeyPath, () -> Void)] = [:]
    private var obsID = 0

    init(at start: Double) {
        basePos = start
        bufFrom = start
        bufBase = start + 1
        bufAt = nowMS()
    }

    func currentTime() -> CMTime { CMTime(seconds: pos, preferredTimescale: 600) }

    func observe<V>(_ kp: KeyPath<AVPlayer, V>, options: KVOOptions = [], changeHandler: @escaping @Sendable (AVPlayer, Any?) -> Void) -> NSKeyValueObservation {
        obsID += 1
        let id = obsID
        observers[id] = (kp, { [weak self] in if let self { changeHandler(self, nil) } })
        return NSKeyValueObservation { [weak self] in Task { @MainActor in self?.observers[id] = nil } }
    }
    private func fire(_ kp: AnyKeyPath) { for (k, h) in observers.values where k == kp { h() } }
    private func noteRate(_ reason: RateDidChangeReason = .setRateCalled) {
        if _rate != 0, _rate != 1 { Sim.badRates.append(_rate); Sim.log("!! RATE \(_rate)") }
        NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: self, userInfo: [AVPlayer.rateDidChangeReasonKey: reason])
    }
    private func freeze() { basePos = pos; moving = false }
    private func move(after d: Double) {
        let e = epoch
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, d)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, e == self.epoch, self._rate != 0, !self.moving else { return }
                self.baseAt = nowMS()
                self.moving = true
                self.postJump()
            }
        }
    }
    private func postJump() {
        guard Sim.jumpOnStart else { return }
        NotificationCenter.default.post(name: AVPlayerItem.timeJumpedNotification, object: currentItem)
    }

    func pause() { pause(reason: .setRateCalled) }
    func pause(reason: RateDidChangeReason) {
        guard _rate != 0 else { return }
        freeze()
        epoch += 1
        _rate = 0
        Sim.count("pause")
        Sim.log("player PAUSE at \(f(pos))")
        timeControlStatus = .paused
        reasonForWaitingToPlay = nil
        noteRate(reason)
    }
    func play() {
        guard _rate == 0 else { return }
        _rate = defaultRate
        noteRate()
        begin(immediately: false)
    }
    func playImmediately(atRate r: Float) {
        let was = _rate
        _rate = r
        if was != r { noteRate() }
        begin(immediately: true)
    }
    private func begin(immediately: Bool) {
        epoch += 1
        let e = epoch
        Sim.count(immediately ? "playImmediately" : "play")
        Sim.log("player \(immediately ? "PLAY-IMMEDIATELY" : "PLAY") at \(f(pos)) likely=\(likely)")
        if immediately {
            reasonForWaitingToPlay = nil
            timeControlStatus = .playing
            move(after: Sim.nextStart())
            return
        }
        reasonForWaitingToPlay = .evaluatingBufferingRate
        timeControlStatus = .waitingToPlayAtSpecifiedRate
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, e == self.epoch else { return }
                self.waitForData(e)
            }
        }
    }
    private func waitForData(_ e: Int) {
        guard e == epoch, _rate != 0 else { return }
        if likely, pendingSeek == nil {
            reasonForWaitingToPlay = nil
            timeControlStatus = .playing
            move(after: Sim.nextStart())
            return
        }
        reasonForWaitingToPlay = .toMinimizeStalls
        timeControlStatus = .waitingToPlayAtSpecifiedRate
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            MainActor.assumeIsolated { self?.waitForData(e) }
        }
    }

    func seek(to t: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: @escaping @Sendable (Bool) -> Void) {
        if let old = pendingSeek { pendingSeek = nil; old(false) }
        seekEpoch += 1
        let se = seekEpoch
        let target = t.seconds
        let inside = dataReady && target >= bufFrom - 0.05 && target + 0.3 <= bufTo
        let delay = inside ? max(0.02, Sim.seekInBuffer + Sim.rnd(Sim.seekJitter)) : Sim.seekNetwork
        Sim.count(inside ? "seekIn" : "seekNet")
        Sim.log("player SEEK \(f(pos)) -> \(f(target)) \(inside ? "(已下好)" : "(要等网络)")")
        let wasMoving = moving
        freeze()
        epoch += 1
        if _rate != 0 {
            reasonForWaitingToPlay = .toMinimizeStalls
            timeControlStatus = .waitingToPlayAtSpecifiedRate
        }
        _ = wasMoving
        pendingSeek = completionHandler
        if !inside {
            // 换到没下好的地方：从那儿重新下
            readyAt = nowMS() + delay * 1000
            likelyAt = readyAt + Sim.likelyAfterSeek * 1000
            bufFrom = target
            bufBase = target + 0.3
            bufAt = readyAt
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, se == self.seekEpoch else { return }
                self.basePos = target
                self.pendingSeek = nil
                NotificationCenter.default.post(name: AVPlayerItem.timeJumpedNotification, object: self.currentItem)
                completionHandler(true)
                if self._rate != 0 { self.waitForData(self.epoch) }
            }
        }
    }

    // —— 模拟里「外面」发生的事 ——
    /// 卡住 secs 秒（网络停了），之后前面只下好了 after 秒
    func stall(_ secs: Double, bufferAfter after: Double) {
        guard moving else { return }
        Sim.log("== 卡住 \(secs) 秒")
        freeze()
        epoch += 1
        let e = epoch
        stalledNet = true
        bufBase = pos
        reasonForWaitingToPlay = .toMinimizeStalls
        timeControlStatus = .waitingToPlayAtSpecifiedRate
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stalledNet = false
                self.bufBase = self.pos + after
                self.bufAt = nowMS()
                guard e == self.epoch, self._rate != 0 else { return }
                Sim.log("== 数据到了")
                // 系统两种顺序都可能：先报「时间跳了」再说「在放了」，或者反过来
                if Sim.jumpFirst { self.postJump() }
                self.reasonForWaitingToPlay = nil
                self.timeControlStatus = .playing
                self.baseAt = nowMS()
                self.moving = true
                if !Sim.jumpFirst { self.postJump() }
            }
        }
    }
    /// 前面的数据没了：过 secs 秒才又够放
    func simStarve(_ secs: Double) {
        bufBase = pos + 0.1
        bufAt = nowMS() + secs * 1000 - 300
        likelyAt = nowMS() + secs * 1000
    }
    /// 人在播放器上拖了进度条（系统播放器自己跳）
    func userSeek(to target: Double) {
        Sim.log("== 人拖到 \(f(target))")
        seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
    }
}
func f(_ x: Double) -> String { String(format: "%.3f", x) }

// MARK: AVAudioSession
final class AVAudioSession: @unchecked Sendable {
    struct Port { var rawValue: String }
    struct PortDescription { var portType: Port; var uid: String }
    struct Route { var outputs: [PortDescription] }
    static let routeChangeNotification = Notification.Name("AVAudioSessionRouteChange")
    nonisolated(unsafe) static var route = "Speaker"
    private static let one = AVAudioSession()
    static func sharedInstance() -> AVAudioSession { one }
    nonisolated(unsafe) static var uid = "builtin"
    var currentRoute: Route { Route(outputs: [PortDescription(portType: Port(rawValue: AVAudioSession.route), uid: AVAudioSession.uid)]) }
}

// MARK: UIKit
@MainActor final class UIApplication {
    enum State { case active, inactive, background }
    static let shared = UIApplication()
    nonisolated static let didBecomeActiveNotification = Notification.Name("UIApplicationDidBecomeActive")
    var applicationState: State = .active
    var isIdleTimerDisabled = false { didSet { if oldValue != isIdleTimerDisabled { Sim.log("屏幕常亮 \(isIdleTimerDisabled)") } } }
}
final class UIImage {
    var size = CGSize(width: 1, height: 1)
    init?(data: Data) { return nil }
    func draw(in r: CGRect) {}
    func jpegData(compressionQuality: CGFloat) -> Data? { nil }
}
final class UIGraphicsImageRendererFormat { var scale: CGFloat = 1 }
final class UIGraphicsImageRenderer {
    init(size: CGSize, format: UIGraphicsImageRendererFormat) {}
    func image(_ draw: (Any) -> Void) -> UIImage { fatalError() }
}
@MainActor final class UIDevice { static let current = UIDevice(); var model = "SimPhone" }
enum UIAccessibility {
    enum Note { case screenChanged, announcement }
    static func post(notification: Note, argument: Any?) {}
}

// MARK: App 里别的东西
extension Notification.Name {
    static let cuvenPlayerPresented = Notification.Name("cuvenPlayerPresented")
    static let cuvenPlayerClosed = Notification.Name("cuvenPlayerClosed")
}
@MainActor final class AppModel {
    func storedTitle(path: String, seriesPath: String?, fallback: String) -> String? { fallback }
    func displayTitle(path: String, seriesPath: String?, fallback: String) -> String { fallback }
}
struct PlayRequest {
    var path: String
    var name: String
    var title: String
    var subtitle: String?
    var artwork: String?
    var seriesPath: String?
    var episode: Int?
    var queue: [PlayRequest] = []
    init(path: String, name: String, title: String, subtitle: String? = nil, artwork: String? = nil, seriesPath: String? = nil, episode: Int? = nil, queue: [PlayRequest] = []) {
        self.queue = queue
        self.path = path; self.name = name; self.title = title; self.subtitle = subtitle
        self.artwork = artwork; self.seriesPath = seriesPath; self.episode = episode
    }
}
struct WatchJoinTicket { var code = "" }
enum DemoData { static let enabled = false }
@MainActor final class Telemetry { static let shared = Telemetry(); func event(_ a: String, _ b: String) {} }
@MainActor enum Haptics { static func light() {}; static func selection() {}; static func error() {} }
@MainActor final class WatchOverlay { static let shared = WatchOverlay(); func update() {} }
@MainActor final class AvatarCache { static let shared = AvatarCache(); var image: UIImage? { nil } }
@MainActor final class WatchInboxStore {
    static let shared = WatchInboxStore()
    func restore(code: String) {}
    func drop(code: String) {}
    func joined(code: String) {}
    var closed = 0
    func sheetClosed() { closed += 1 }
    struct Invite { let id: String; let code: String; var fromID: String?; let fromName: String }
}
@MainActor final class PlayerLoadingOverlay {
    static let shared = PlayerLoadingOverlay()
    var isShowing = false
    func setNotice(_ s: String?) {}
    func finish() { isShowing = false }
}
@MainActor enum WatchLobby {
    static var isShowing = false
    static var isUp = false
    static var opened: [String] = []
    static func present(joining: WatchJoinTicket? = nil, invite: String? = nil, entry: Bool = false) { if let invite { opened.append(invite) } }
    static func dismiss(_ done: @escaping () -> Void) { done() }
}
struct EpisodeFile { var path: String; var name: String; var ep: Int?; var text: String? { ep.map { "第 \($0) 集" } } }
final class APIClient: Sendable {
    static let shared = APIClient()
    func episodes(seriesPath: String) async throws -> [EpisodeFile] { [] }
}
final class TokenBroker: Sendable {
    struct Failure: Error { var status: Int }
    static let shared = TokenBroker()
    /// 换不到令牌：0 = 连不上，401 = 登录没了
    nonisolated(unsafe) static var failWith: Int?
    static func stored() -> String? { "tok" }
    func token() async -> Result<String, Failure> {
        if let st = Self.failWith { return .failure(Failure(status: st)) }
        return .success("tok")
    }
}

enum ExternalCloudAPI { static let device = "sim-device" }
enum ExternalGifts {
    enum Trouble: Error, Equatable {
        case gone(expired: Bool), full
        var text: String { switch self { case .gone(let e): return e ? "这个分享已过期。" : "对方已停止分享这部影片。"; case .full: return "打开这个分享的人太多了。" } }
    }
}

/// 分享那一头（真的在 External/ExternalShare.swift、ExternalGift.swift，另外测）。云端存着的几份在 FakeServer.shares
@MainActor final class ExternalShare {
    static let shared = ExternalShare()
    struct Trouble: Error { var text: String }
    enum Entered: Equatable { case none, open, gone(String), unknown }
    /// 自己有哪几台服务器；朋友分享来、已经收着的
    var servers = Set<String>()
    var gifts: [String: String] = [:]
    var shareDelay = 0.3, openDelay = 0.2
    var trouble: String?
    /// 分享过哪几部、离开过几次房间
    var shared: [String] = [], left = 0
    private var room: (id: String, key: String, paths: [String])?, job: Task<Entered, Never>?
    private var handed: [String: [String]] = [:], borrowed = Set<String>()

    nonisolated static func sameShow(_ a: String?, _ b: String?) -> Bool {
        guard let x = a.flatMap(ExternalPath.tv), let y = b.flatMap(ExternalPath.tv) else { return false }
        return x.server == y.server && x.show == y.show
    }
    func library(for r: PlayRequest, _ m: AppModel) async -> PlayRequest? { nil }
    nonisolated static func publicArt(_ s: String?) -> String? { s.flatMap { $0.hasPrefix("https://image.tmdb.org/") ? $0 : nil } }
    func refusal(_ r: PlayRequest) -> String? { owns(r.path) || isGift(r.path) ? nil : "不行" }
    func allowed(_ r: PlayRequest) async -> Bool { isGift(r.path) ? true : await ExternalCloud.shared.consent() }
    /// 自己服务器上的先分享（一季一份），朋友分享来的用收着的那一把
    func key(for r: PlayRequest) async throws -> String {
        if let id = gifts[r.path], !owns(r.path) { return FakeServer.key(id) }
        shared.append(r.path)
        try? await Task.sleep(for: .milliseconds(Int(shareDelay * 1000)))
        if let trouble { throw Trouble(text: trouble) }
        let season = r.seriesPath.flatMap { ExternalPath.tv($0)?.season }, id = "mine" + (season.map(String.init) ?? "")
        handed[id] = season.map { s in (1...3).map { "ext:srv00001/s\(s)e\($0)" } } ?? [r.path]
        FakeServer.shared.shares[id] = handed[id]
        return FakeServer.key(id)
    }
    func enter(_ s: [String: Any]?) {
        guard let id = s?["id"] as? String, let key = s?["key"] as? String else { isStopped = room != nil; room = nil; job = nil; return }
        isStopped = false
        if room?.id == id, room?.paths.isEmpty == false { room?.key = key; return }
        job = nil
        if let mine = handed[id] { room = (id, key, mine); return }
        room = (id, key, [])
        FakeServer.shared.opened.append(id)
        job = Task {
            try? await Task.sleep(for: .milliseconds(Int(openDelay * 1000)))
            guard let paths = FakeServer.shared.shares[id] else { return .gone("对方已停止分享这部影片。") }
            if room?.id == id { room?.paths = paths }
            return .open
        }
    }
    func entered() async -> Entered { room == nil ? .none : await job?.value ?? .open }
    var isEntered: Bool { room != nil }
    private(set) var isStopped = false
    func leave() { left += 1; room = nil; job = nil; isStopped = false }
    func has(_ p: String) -> Bool { room?.paths.contains(p) == true }
    func owns(_ p: String) -> Bool { ExternalPath.server(of: p).map { servers.contains($0) } ?? false }
    func isGift(_ p: String) -> Bool { !owns(p) && gifts[p] != nil }
    func isBorrowed(_ p: String?) -> Bool { p.map { borrowed.contains($0) } ?? false }
    func opening(_ p: String) { if ExternalPath.isExternal(p), !owns(p) { borrowed.insert(p) } else { borrowed.remove(p) } }
    func name(of p: String) -> String? { has(p) ? (p as NSString).lastPathComponent + ".mkv" : nil }
    func queue(after r: PlayRequest) -> [PlayRequest] {
        guard r.seriesPath != nil, let all = room?.paths, let i = all.firstIndex(of: r.path) else { return [] }
        return all[(i + 1)...].map { PlayRequest(path: $0, name: ($0 as NSString).lastPathComponent + ".mkv", title: r.title, seriesPath: r.seriesPath) }
    }
}
@MainActor final class ExternalCloud { static let shared = ExternalCloud(); var agreed = true; var asked = 0; func consent() async -> Bool { asked += 1; return agreed } }
@MainActor final class ExternalPlayback {
    static let shared = ExternalPlayback()
    var warmed: [String] = [], closes = 0
    func prepare(_ p: String, name: String) { warmed.append(p) }
    func closed() { closes += 1 }
}

/// 播放器那一头：一起看要开播时造一个假播放器交给引擎（照 Player.swift 的 show() 的顺序）
@MainActor final class PlayerCoordinator {
    static let shared = PlayerCoordinator()
    var isPreparingStart = false
    var isOpen: Bool { player != nil }
    /// 朋友停止分享了：播放器关掉时说的
    var ended: [String] = []
    func shareEnded(_ why: String) { ended.append(why); player?.pause(); player = nil }
    var last: PlayRequest?
    var player: AVPlayer?
    var released = false
    /// 改法里新加的：片源还没好就散了，好了照常放
    func releaseHold() { if player?.currentItem?.status == .readyToPlay { player?.play() } else { released = true } }
    var loadDelay = 0.5
    var episodeOver = 0
    func play(_ r: PlayRequest, model: AppModel) { show(r) }
    func follow(_ r: PlayRequest, model: AppModel) { show(r) }
    func partyEpisodeOver() { episodeOver += 1 }
    /// 自己接到下一集（自动接着放）
    func next(_ r: PlayRequest) { show(r) }
    private func show(_ r: PlayRequest) {
        last = r
        ExternalShare.shared.opening(r.path)
        let party = WatchParty.shared.startPoint(for: r)
        let p = AVPlayer(at: party?.pos ?? 0)
        let item = AVPlayerItem()
        item.player = p
        p.currentItem = item
        player = p
        Sim.count("attach")
        Sim.log("coordinator: 换上片源，从 \(f(party?.pos ?? 0)) 开始，hold=\(party?.hold ?? false)")
        WatchParty.shared.attached(player: p, item: item, request: r)
        DispatchQueue.main.asyncAfter(deadline: .now() + loadDelay) {
            MainActor.assumeIsolated { item.status = .readyToPlay; if self.released { self.released = false; p.play() } }
        }
        if party?.hold != true { p.play() }
    }
}
