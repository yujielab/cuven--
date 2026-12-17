import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import UIKit

// MARK: - 播放器诊断
//
// 用户要求「加一个播放器诊断 hud 设置」：几部片在同一帧画面停住、声音照走（服务器那边的数据查过是好的），
// 拖回去重放又停在同一帧，之后画面一直落后声音——要在真机上拿到能截图的证据。账户页「播放 › 播放器诊断」：
//   · 基本：画面左上角一小块字——时间与状态、片源走哪条线、视频格式、音轨字幕、缓冲、码率与丢帧、错误日志、自动恢复、
//     机身温度，和最近的播放器事件（plog 写进来的）
//   · 基本 + 画面帧检测：再往 item 上挂一路取帧输出，看解码出来的最新一帧是哪个时刻——画面落后声音时一眼看出落后多少、
//     多久没有新帧（杜比视界不挂：挂上会改变屏上的画面，见 CuvenLighting 的 VideoFrameProcessor）
// 关着的时候什么都不挂：没有计时器、不取帧，plog 只看一眼缓存的开关。
// 不显示片名、路径、带签名的地址和账户信息；线路只写主机名。

enum PlayerDiagnostics {
    static let key = "player_diagnostics_v1"

    enum Level: String, CaseIterable, Identifiable {
        /// audio：Personal Audio 的验证包（用户要求 2026-12-17「先出这个验证包」，AudioTapProbe.swift）
        case off, basic, frames, audio
        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: return "关闭"
            case .basic: return "基本"
            case .frames: return "基本 + 画面帧检测"
            case .audio: return "基本 + 声音处理检测"
            }
        }
        var hint: String {
            switch self {
            case .off, .basic: return "播放时在画面上显示片源、缓冲、码率、丢帧和最近的事件，方便截图反馈"
            case .frames: return "会多取一路解码帧来判断画面是否在走，可能略增耗电"
            case .audio: return "挂一个原样直通的声音处理，看系统让不让 App 处理这部片的声音（Personal Audio 用），再显示声音从哪出来"
            }
        }
    }

    static var level: Level { Level(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .off }

    /// 最近的播放器事件（Player.swift 的 plog 写进来，画面上那块显示）
    static let events = PlayerEventRing()

    /// 播放器的时间：「46:00.583」，过了一小时「1:46:00.583」；decimals 0 只到秒（总长）
    static func clock(_ t: Double, decimals: Int = 3) -> String {
        guard t.isFinite, t < 10_000_000 else { return "--:--" }
        let v = max(0, t)
        let whole = Int(v)
        let h = whole / 3600, m = whole % 3600 / 60, s = whole % 60
        let base = h > 0 ? String(format: "%ld:%02ld:%02ld", h, m, s) : String(format: "%02ld:%02ld", m, s)
        guard decimals > 0 else { return base }
        // 小数往下取整（59.9996 写成 59.999，不进位成 59.1000）
        let scale = decimals == 1 ? 10.0 : 1000.0
        let frac = min(Int((v - Double(whole)) * scale), Int(scale) - 1)
        return base + (decimals == 1 ? String(format: ".%ld", frac) : String(format: ".%03ld", frac))
    }
}

/// 最近的播放器事件，最多 12 条。plog 不一定在主线程上调：一把锁护着。
/// 开关缓存着、最多一秒重新读一次设置：关着的时候 append 只是拿一下锁、比一下时间
final class PlayerEventRing: @unchecked Sendable {
    static let capacity = 12
    private let lock = NSLock()
    private var lines: [String] = []
    private var enabled = false
    private var checkedAt: CFTimeInterval = -1000
    /// 画面上那块每 0.5 秒报一次播放器的时间：事件按它往后推算当时放到哪儿（离报的那一刻 1.5 秒以上就不写）
    private var anchor: (time: Double, rate: Double, host: CFTimeInterval)?

    func append(_ message: String) {
        let now = CACurrentMediaTime()
        lock.lock()
        defer { lock.unlock() }
        if now - checkedAt > 1 {
            checkedAt = now
            enabled = PlayerDiagnostics.level != .off
        }
        guard enabled else {
            if !lines.isEmpty { lines.removeAll() }
            return
        }
        var line = Self.wallClock()
        if let a = anchor, now - a.host < 1.5 {
            line += " " + PlayerDiagnostics.clock(a.time + a.rate * (now - a.host), decimals: 1)
        }
        lines.append(line + " " + message)
        if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
    }

    /// 设置变了（画面上那块看到的）：马上生效，不等一秒
    func setEnabled(_ on: Bool) {
        lock.lock()
        enabled = on
        checkedAt = CACurrentMediaTime()
        if !on {
            lines.removeAll()
            anchor = nil
        }
        lock.unlock()
    }

    func setClock(time: Double, rate: Float) {
        lock.lock()
        anchor = (time, Double(rate), CACurrentMediaTime())
        lock.unlock()
    }

    func clearClock() {
        lock.lock()
        anchor = nil
        lock.unlock()
    }

    /// 新点了一部：上一部的事件不留
    func clear() {
        lock.lock()
        lines.removeAll()
        anchor = nil
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    /// 墙上的时间「21:04:37」（localtime_r：哪个线程上都能用，不用 DateFormatter）
    private static func wallClock() -> String {
        var now = time(nil)
        var parts = tm()
        _ = localtime_r(&now, &parts)
        return String(format: "%02d:%02d:%02d", parts.tm_hour, parts.tm_min, parts.tm_sec)
    }
}

/// 播放协调器那边给的（Player.swift 填）：这个文件不碰 PlayerCoordinator 的内部
struct PlayerDiagState {
    /// 片源走哪条线：「直连」「入口 <主机名>」「加速节点 <主机名>」「取片源中」（只有主机名）
    var route = "—"
    /// 从本机预先缓存放（127.0.0.1 /c/）
    var precached = false
    /// 经本机代理改过标记（127.0.0.1 /x/）的那一档；nil：没改
    var compat: String?
    /// info.json 里视频轨的摘要（编码、动态范围、尺寸、杜比视界档位）
    var video: String?
    /// 杜比视界（info.json 带档位，或文件名写着）：不挂取帧输出
    var dolbyVision = false
    /// HDR10 / HLG：取帧要 10 bit
    var hdr = false
    /// 片源是 HLS（MKV 在服务器上实时转的那种）；false：直连的文件
    var hls = false
    var recovering = false
    /// 这一轮恢复用掉了几次（共 4 次）
    var attempt = 0
    var gaveUp = false
    /// 正在换片源（恢复、兼容升级、换线路、换版本）
    var reloading = false
    /// 看门狗：在等、一点没往前走了几秒（nil：没在等）
    var stuckSeconds: Double?
}

// MARK: - 画面上那一小块

/// 画面上那一小块诊断字（不接点按）：装在系统播放器的 contentOverlayView 里、插帧那一层上面，左上角（安全区里）；
/// 插帧诊断那块（也在左上角）开着时挪到右上角。不挡画面正中：横着时宽度收在正中那块的一侧，竖着时高度收在它上面，
/// 放不下的先少显示几条旧事件。0.5 秒刷新一次（主线程 run loop 的 common 模式：拖进度条时也走）；
/// 画中画、半折（画面在面板那一层，这一块被盖住）、退到后台、收起时停下、藏起来、摘掉取帧输出
final class PlayerDiagnosticsHUD: UIView {
    /// 现在接着画面的播放器（半折时在面板那一层）
    var player: () -> AVPlayer? = { nil }
    /// 播放协调器那边的（Player.swift 填）
    var diagState: () -> PlayerDiagState = { PlayerDiagState() }

    private enum Tone { case normal, warn, dim }
    private struct Line: Equatable {
        var text: String
        var tone: Tone
    }

    private let box = UIView()
    private let label = UILabel()
    private lazy var ticker = PlayerDiagnosticsTicker(owner: self)
    private var timer: Timer?
    /// 取帧输出要常取（0.1 秒）：攒着不取，输出那边的帧排着不放
    private var probeTimer: Timer?
    private var appObservers: [NSObjectProtocol] = []
    private var level: PlayerDiagnostics.Level = .off
    private var visible = false
    private var pictureInPicture = false
    private var suspended = false
    private var inBackground = false
    /// 插帧诊断那块开着：挪到右上角
    private var trailing = false
    /// 选着字幕：横着时不伸到底下字幕那一条
    private var subtitlesShown = false

    private weak var item: AVPlayerItem?
    private var groups: (audible: AVMediaSelectionGroup?, legible: AVMediaSelectionGroup?) = (nil, nil)
    private var groupsTask: Task<Void, Never>?
    /// 访问日志里累计丢的帧（时刻、累计数），留 5 秒多：算「5 秒 +n」
    private var dropSamples: [(t: CFTimeInterval, n: Int)] = []
    private let probe = FrameProbe()
    /// 声音处理检测（level == .audio 时挂）
    private lazy var audioProbe = AudioTapProbe()

    private var bodyLines: [Line] = []
    private var eventLines: [String] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isHidden = true
        // 读屏不念它：0.5 秒变一次
        accessibilityElementsHidden = true
        // 比插帧诊断那块（0.55）深：HDR 的亮处比界面的白还亮，0.55 压不住，字看不清
        box.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        box.layer.cornerRadius = 8
        box.layer.cornerCurve = .continuous
        box.clipsToBounds = true
        box.isUserInteractionEnabled = false
        label.numberOfLines = 0
        label.isUserInteractionEnabled = false
        box.addSubview(label)
        addSubview(box)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 装进 contentOverlayView：在插帧那一层之后装，盖在它上面
    func install(in container: UIView) {
        frame = container.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(self)
    }

    /// 播放器弹出来（含画中画还原）：设置开着就开始刷新；设置改了（iPad 另一个窗口里）跟着变
    func activate() {
        visible = true
        if appObservers.isEmpty {
            let nc = NotificationCenter.default
            appObservers = [
                nc.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.defaultsChanged() }
                },
                // 退到后台（只剩声音）：不刷新、摘掉取帧输出——不让播放器为它在后台接着解画面
                nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.setBackground(true) }
                },
                nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.setBackground(false) }
                },
            ]
        }
        inBackground = UIApplication.shared.applicationState == .background
        apply()
    }

    /// 播放器收起：全部停掉
    func shutdown() {
        visible = false
        for o in appObservers { NotificationCenter.default.removeObserver(o) }
        appObservers = []
        apply()
    }

    func setPictureInPicture(_ on: Bool) {
        pictureInPicture = on
        apply()
    }

    /// 半折：画面在面板那一层，这一块被盖住，停下
    func setSuspended(_ on: Bool) {
        suspended = on
        apply()
    }

    private func defaultsChanged() {
        guard PlayerDiagnostics.level != level else { return }
        apply()
    }

    private func setBackground(_ on: Bool) {
        guard on != inBackground else { return }
        inBackground = on
        apply()
    }

    private func apply() {
        level = PlayerDiagnostics.level
        PlayerDiagnostics.events.setEnabled(level != .off)
        let run = visible && !pictureInPicture && !suspended && !inBackground && level != .off
        if run {
            isHidden = false
            if timer == nil {
                let t = Timer(timeInterval: 0.5, target: ticker, selector: #selector(PlayerDiagnosticsTicker.fire(_:)),
                              userInfo: nil, repeats: true)
                t.tolerance = 0.05
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            tick()
        } else {
            timer?.invalidate()
            timer = nil
            switchItem(to: nil)
            bodyLines = []
            eventLines = []
            isHidden = true
            PlayerDiagnostics.events.clearClock()
        }
    }

    // MARK: 刷新

    fileprivate func tick() {
        guard timer != nil else { return }
        // 系统播放器自己也往 contentOverlayView 里加东西：保持在最上面
        if let s = superview, s.subviews.last !== self { s.bringSubviewToFront(self) }
        let p = player()
        let current = p?.currentItem
        if current !== item { switchItem(to: current) }
        if level != .frames { detachProbe() }
        if level != .audio { audioProbe.detach() }
        let s = diagState()
        var out: [Line] = []
        if let p, let item = current {
            let t = p.currentTime().seconds
            if t.isFinite { PlayerDiagnostics.events.setClock(time: t, rate: p.rate) }
            out.append(timeLine(p, item, t))
            if level == .frames { out.append(frameLine(p, item, s)) }
            out.append(sourceLine(s))
            out.append(videoLine(item, s))
            out.append(tracksLine(item))
            if level == .audio {
                audioProbe.attach(to: item)
                out.append(audioLine(p, s))
                out.append(Line(text: AudioTapProbe.routeText(), tone: .dim))
            }
            out.append(bufferLine(p, item, t))
            out.append(rateLine(item))
            out.append(contentsOf: errorLines(item))
            out.append(recoveryLine(s, p))
            out.append(deviceLine(p))
        } else {
            PlayerDiagnostics.events.clearClock()
            out.append(Line(text: "播放器：等待片源", tone: .dim))
            out.append(sourceLine(s))
            out.append(recoveryLine(s, nil))
            out.append(deviceLine(nil))
        }
        bodyLines = out
        eventLines = PlayerDiagnostics.events.snapshot()
        trailing = FrameInterpolation.diagnostics != .off && FrameInterpolation.mode != .off
        if let item = current, let legible = groups.legible {
            subtitlesShown = item.currentMediaSelection.selectedMediaOption(in: legible) != nil
        } else {
            subtitlesShown = false
        }
        setNeedsLayout()
    }

    private func timeLine(_ p: AVPlayer, _ item: AVPlayerItem, _ t: Double) -> Line {
        var tone = Tone.normal
        let status: String
        switch p.timeControlStatus {
        case .playing:
            status = "播放中"
        case .paused:
            status = "暂停"
        case .waitingToPlayAtSpecifiedRate:
            status = "等待：" + Self.waitReason(p.reasonForWaitingToPlay)
            tone = .warn
        @unknown default:
            status = "状态 \(p.timeControlStatus.rawValue)"
        }
        let itemStatus: String
        switch item.status {
        case .readyToPlay:
            itemStatus = "就绪"
        case .failed:
            itemStatus = "失败"
            tone = .warn
        case .unknown:
            itemStatus = "未就绪"
        @unknown default:
            itemStatus = "\(item.status.rawValue)"
        }
        let d = item.duration.seconds
        let total = d.isFinite ? PlayerDiagnostics.clock(d, decimals: 0) : "—"
        return Line(text: "时间 \(PlayerDiagnostics.clock(t)) / \(total) · 速率 \(String(format: "%.2f", Double(p.rate))) · \(status) · item \(itemStatus)",
                    tone: tone)
    }

    /// 画面帧：解码出来的最新一帧是哪个时刻、比播放器的时间落后多少、多久没有新帧
    private func frameLine(_ p: AVPlayer, _ item: AVPlayerItem, _ s: PlayerDiagState) -> Line {
        let formats = Self.videoFormats(item)
        if s.dolbyVision || formats.contains(where: { Self.isDolbyVision($0) }) {
            detachProbe()
            return Line(text: "画面帧：杜比视界不取帧（取帧会改变画面颜色）", tone: .dim)
        }
        if !probe.attached {
            guard item.status == .readyToPlay else { return Line(text: "画面帧：等片源就绪", tone: .dim) }
            // 不知道是不是杜比视界 / HDR 之前不挂（挂错格式会改变屏上的画面）
            guard !formats.isEmpty || s.video != nil else { return Line(text: "画面帧：等画面格式", tone: .dim) }
            attachProbe(to: item, tenBit: s.hdr || formats.contains(where: { Self.isHDRFormat($0) }))
        }
        let host = CACurrentMediaTime()
        guard let now = probe.sample(host) else { return Line(text: "画面帧：等播放器的时间", tone: .dim) }
        let playing = p.timeControlStatus == .playing
        guard let pts = probe.lastPTS, let at = probe.lastNewAt else {
            let waited = host - probe.attachedAt
            return Line(text: String(format: "画面帧：等第一帧（已挂上 %.1fs）", waited), tone: playing && waited > 2 ? .warn : .dim)
        }
        let lag = now - pts
        let since = host - at
        // 往回拖了：新位置的帧还没出来
        if lag < -0.25 { return Line(text: "画面帧：跳转后等新帧 · 上一帧 \(PlayerDiagnostics.clock(pts))", tone: .dim) }
        let bad = playing && (lag > 0.5 || since > 1.0)
        return Line(text: "画面帧：最新解码帧 \(PlayerDiagnostics.clock(pts)) · 落后 \(String(format: "%.2f", max(0, lag)))s · "
                        + String(format: "%.1fs 前更新", since),
                    tone: bad ? .warn : .normal)
    }

    private func sourceLine(_ s: PlayerDiagState) -> Line {
        var parts = [s.route]
        if s.precached { parts.append("本机缓存") }
        if let c = s.compat { parts.append("兼容代理 \(c)") }
        return Line(text: "片源：" + parts.joined(separator: " · "), tone: .normal)
    }

    private func videoLine(_ item: AVPlayerItem, _ s: PlayerDiagState) -> Line {
        var text = "视频：\(s.video ?? "—")"
        let size = item.presentationSize
        if size.width > 0, size.height > 0 { text += " · 画面 \(Int(size.width))×\(Int(size.height))" }
        if let track = item.tracks.first(where: { $0.assetTrack?.mediaType == .video }), track.currentVideoFrameRate > 0 {
            text += String(format: " · 实时 %.2f fps", Double(track.currentVideoFrameRate))
        }
        return Line(text: text, tone: .normal)
    }

    private func tracksLine(_ item: AVPlayerItem) -> Line {
        let selection = item.currentMediaSelection
        let audio = groups.audible.map { g in selection.selectedMediaOption(in: g).map { Self.trackName($0) } ?? "无" } ?? "—"
        let subs = groups.legible.map { g in selection.selectedMediaOption(in: g).map { Self.trackName($0) } ?? "关" } ?? "—"
        return Line(text: "音轨：\(audio) · 字幕：\(subs)", tone: .normal)
    }

    private func bufferLine(_ p: AVPlayer, _ item: AVPlayerItem, _ t: Double) -> Line {
        let ahead = Self.bufferedAhead(item, at: t)
        let setting = item.preferredForwardBufferDuration
        let keepUp = item.isPlaybackLikelyToKeepUp
        let empty = item.isPlaybackBufferEmpty
        let full = item.isPlaybackBufferFull
        // 一个字符串里插值（一长串 + 拼接会让类型检查很慢）
        let aheadText = String(format: "%.1f", ahead)
        let settingText = setting > 0 ? "\(Int(setting))s" : "系统"
        let yes = "是", no = "否"
        let text = "缓冲：前方 \(aheadText)s · 设定 \(settingText) · 跟得上 \(keepUp ? yes : no) · 见底 \(empty ? yes : no) · 已满 \(full ? yes : no)"
        let warn = empty || (!keepUp && p.timeControlStatus != .paused)
        return Line(text: text, tone: warn ? .warn : .normal)
    }

    /// 码率（访问日志最后一条）、这个 item 一共收到多少、卡了几次、丢了几帧（和 5 秒内新丢的）
    private func rateLine(_ item: AVPlayerItem) -> Line {
        let log = item.accessLog()?.events ?? []
        let indicated = log.last?.indicatedBitrate ?? -1
        let observed = log.last?.observedBitrate ?? -1
        let bytes = log.reduce(Int64(0)) { $0 + max(0, $1.numberOfBytesTransferred) }
        let stalls = log.reduce(0) { $0 + max(0, $1.numberOfStalls) }
        let dropped = log.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) }
        let now = CACurrentMediaTime()
        dropSamples = dropSamples.filter { now - $0.t <= 5.25 } + [(t: now, n: dropped)]
        let recent = max(0, dropped - (dropSamples.first?.n ?? dropped))
        let text = "码率：标称 \(Self.mbps(indicated)) · 实测 \(Self.mbps(observed)) Mbps · 已下 \(Self.megabytes(bytes))"
            + " · 卡顿 \(stalls) · 丢帧 \(dropped)（5 秒 +\(recent)）"
        return Line(text: text, tone: recent >= 12 ? .warn : .normal)
    }

    /// 错误日志最后两条：状态码、域、简短说明（地址、文件名去掉）、多久以前
    private func errorLines(_ item: AVPlayerItem) -> [Line] {
        guard let errors = item.errorLog()?.events.suffix(2), !errors.isEmpty else {
            return [Line(text: "错误日志：无", tone: .dim)]
        }
        return errors.map { (e: AVPlayerItemErrorLogEvent) -> Line in
            let age = e.date.map { Date().timeIntervalSince($0) }
            let domain = e.errorDomain.replacingOccurrences(of: "ErrorDomain", with: "")
            let comment = Self.cleanComment(e.errorComment)
            var text = "错误：\(e.errorStatusCode) \(domain)"
            if !comment.isEmpty { text += " " + comment }
            if let age { text += String(format: " · %.0fs 前", max(0, age)) }
            return Line(text: text, tone: (age ?? 999) < 30 ? .warn : .dim)
        }
    }

    private func recoveryLine(_ s: PlayerDiagState, _ p: AVPlayer?) -> Line {
        var parts: [String] = []
        var warn = false
        if s.recovering { parts.append("正在重连"); warn = true }
        if s.attempt > 0 { parts.append("第 \(s.attempt)/4 次") }
        if s.reloading { parts.append("在换片源"); warn = true }
        if s.gaveUp { parts.append("已停下"); warn = true }
        if let stuck = s.stuckSeconds, stuck >= 1, p?.timeControlStatus != .playing {
            parts.append(String(format: "看门狗 %.0fs 没进展", stuck))
            warn = true
        }
        return Line(text: "恢复：" + (parts.isEmpty ? "无" : parts.joined(separator: " · ")), tone: warn ? .warn : .dim)
    }

    /// 声音处理检测（Personal Audio 的验证包）：原样直通的处理挂没挂上、回调来没来、系统给的格式
    private func audioLine(_ p: AVPlayer, _ s: PlayerDiagState) -> Line {
        let kind = s.hls ? "HLS" : "直连"
        let source = audioProbe.sourceFormat.map { " · 音轨 \($0)" } ?? ""
        switch audioProbe.state {
        case .idle, .looking:
            return Line(text: "声音处理：等片子就绪再找音轨…（\(kind)）", tone: .dim)
        case .noTrack(let tries):
            return Line(text: "声音处理：拿不到音轨，挂不上（找了 \(tries) 次，\(kind)）", tone: .warn)
        case .failed(let status):
            return Line(text: "声音处理：建不成（错误 \(status)，\(kind)）", tone: .warn)
        case .attached:
            guard let r = audioProbe.read(at: CACurrentMediaTime(), playing: p.timeControlStatus == .playing) else {
                return Line(text: "声音处理：正在找音轨…（\(kind)）", tone: .dim)
            }
            if r.callbacks > 0 {
                var text = "声音处理：已生效（\(kind)）"
                if r.sampleRate > 0 { text += " · " + String(format: "%g", Double(r.sampleRate) / 1000) + " kHz" }
                if r.channels > 0 { text += " \(r.channels) 声道" }
                text += " · 每秒 " + String(format: "%.0f", r.perSecond) + " 次"
                if r.errors > 0 { text += " · 出错 \(r.errors) 次" }
                return Line(text: text + source, tone: .normal)
            }
            if r.played < 4 {
                return Line(text: "声音处理：已挂上，等声音…（\(kind)）" + source, tone: .dim)
            }
            let waited = String(format: "%.0f", r.played)
            let prepared = r.prepared > 0 ? "，系统准备过 \(r.prepared) 次" : ""
            return Line(text: "声音处理：没生效（放了 \(waited) 秒没收到声音\(prepared)，\(kind)）" + source, tone: .warn)
        }
    }

    private func deviceLine(_ p: AVPlayer?) -> Line {
        let info = ProcessInfo.processInfo
        let thermal = info.thermalState
        var text = "设备：温度 \(Self.thermalName(thermal)) · 低电量模式 \(info.isLowPowerModeEnabled ? "开" : "关")"
        if p?.isExternalPlaybackActive == true { text += " · 隔空播放中" }
        return Line(text: text, tone: thermal == .serious || thermal == .critical ? .warn : .dim)
    }

    // MARK: 换 item、取帧输出

    private func switchItem(to new: AVPlayerItem?) {
        detachProbe()
        audioProbe.detach()
        item = new
        dropSamples = []
        groups = (nil, nil)
        groupsTask?.cancel()
        groupsTask = nil
        guard let new else { return }
        // 音轨、字幕的组要异步载（同步的旧接口已经弃用）：载好以前写「—」
        let asset = new.asset
        groupsTask = Task { @MainActor [weak self, weak new] in
            let audible = try? await asset.loadMediaSelectionGroup(for: .audible)
            let legible = try? await asset.loadMediaSelectionGroup(for: .legible)
            guard !Task.isCancelled, let self, let new, self.item === new else { return }
            self.groups = (audible, legible)
        }
    }

    private func attachProbe(to item: AVPlayerItem, tenBit: Bool) {
        probe.attach(to: item, tenBit: tenBit)
        if probeTimer == nil {
            let t = Timer(timeInterval: 0.1, target: ticker, selector: #selector(PlayerDiagnosticsTicker.sample(_:)),
                          userInfo: nil, repeats: true)
            t.tolerance = 0.02
            RunLoop.main.add(t, forMode: .common)
            probeTimer = t
        }
    }

    private func detachProbe() {
        probeTimer?.invalidate()
        probeTimer = nil
        probe.detach()
    }

    fileprivate func sampleFrames() {
        guard probe.attached else { detachProbe(); return }
        _ = probe.sample(CACurrentMediaTime())
    }

    // MARK: 排版

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isHidden, !bodyLines.isEmpty else { return }
        let limit = limits()
        let pad: CGFloat = 7
        let maxText = CGSize(width: limit.width - pad * 2, height: .greatestFiniteMagnitude)
        // 每条事件只占一行（放不下的尾巴在排版时截掉），这里只防特别长的
        var shown = eventLines.map { Self.clip($0, 120) }
        label.attributedText = compose(bodyLines, shown)
        var size = label.sizeThatFits(maxText)
        // 放不下：先少显示几条旧事件
        while size.height > limit.height - pad * 2, !shown.isEmpty {
            shown.removeFirst(min(2, shown.count))
            label.attributedText = compose(bodyLines, shown)
            size = label.sizeThatFits(maxText)
        }
        let w = min(ceil(size.width), maxText.width)
        let h = min(ceil(size.height), limit.height - pad * 2)
        let insets = safeAreaInsets
        let x = trailing ? bounds.maxX - insets.right - 12 - (w + pad * 2) : bounds.minX + insets.left + 12
        box.frame = CGRect(x: x, y: bounds.minY + insets.top + 12, width: w + pad * 2, height: h + pad * 2)
        label.frame = CGRect(x: pad, y: pad, width: w, height: h)
    }

    /// 这一块最大多宽多高：安全区里（折起的 Duo 侧边那一列也在安全区外），最宽 380；
    /// 画面正中那一块（宽高各 20%）不挡——横着时宽度收在它一侧，竖着时高度收在它上面。
    /// 横着、选着字幕时不伸到底下 24% 那一条（开着它看一整部片等卡住的那一刻，字幕不能被挡）；
    /// 竖着、插帧诊断也开着时两块都在上面并排（插帧那块在左边），这一块只占右半边
    private func limits() -> CGSize {
        let insets = safeAreaInsets
        let top = bounds.minY + insets.top + 12
        var w = min(380, bounds.width - insets.left - insets.right - 32)
        var h = bounds.height - insets.top - insets.bottom - 24
        let middle = CGRect(x: bounds.midX - bounds.width * 0.1, y: bounds.midY - bounds.height * 0.1,
                            width: bounds.width * 0.2, height: bounds.height * 0.2)
        if bounds.width > bounds.height {
            let side = trailing ? (bounds.maxX - insets.right - 12) - middle.maxX : middle.minX - (bounds.minX + insets.left + 12)
            w = min(w, side - 8)
            if subtitlesShown { h = min(h, bounds.maxY - bounds.height * 0.24 - top) }
        } else {
            h = min(h, middle.minY - top - 8)
            if trailing { w = min(w, (bounds.width - insets.left - insets.right) / 2 - 12 - 6) }
        }
        return CGSize(width: max(180, w), height: max(120, h))
    }

    private func compose(_ lines: [Line], _ events: [String]) -> NSAttributedString {
        let font = UIFont.monospacedDigitSystemFont(ofSize: traitCollection.horizontalSizeClass == .regular ? 11 : 10.5, weight: .medium)
        // 上面的数据放不下就折行（一个字都不能少）；最近事件一条一行、尾巴截成「…」：
        // 折成两三行的话，横着的 iPhone 上只剩三四条事件
        let wrap = NSMutableParagraphStyle()
        wrap.lineBreakMode = .byWordWrapping
        wrap.lineSpacing = 1
        let single = NSMutableParagraphStyle()
        single.lineBreakMode = .byTruncatingTail
        single.lineSpacing = 1
        let out = NSMutableAttributedString()
        var previous: NSParagraphStyle = wrap
        func add(_ text: String, _ tone: Tone, _ paragraph: NSParagraphStyle) {
            let color: UIColor
            switch tone {
            case .normal: color = UIColor.white.withAlphaComponent(0.95)
            case .warn: color = UIColor(red: 1, green: 0.5, blue: 0.45, alpha: 1)
            case .dim: color = UIColor.white.withAlphaComponent(0.7)
            }
            // 换行符是上一段的结尾：段落格式跟上一段（不然最后一行数据会被当成「一行截断」）；同一种字，行高不跳
            if out.length > 0 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: previous]))
            }
            out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
            previous = paragraph
        }
        for l in lines { add(l.text, l.tone, wrap) }
        if !events.isEmpty {
            add("最近事件", .dim, single)
            for e in events { add(e, .dim, single) }
        }
        return out
    }

    // MARK: 小工具

    nonisolated private static func waitReason(_ r: AVPlayer.WaitingReason?) -> String {
        guard let r else { return "—" }
        if r == .toMinimizeStalls { return "防卡顿缓冲" }
        if r == .evaluatingBufferingRate { return "评估缓冲速度" }
        if r == .noItemToPlay { return "没有片源" }
        return r.rawValue.replacingOccurrences(of: "AVPlayerWaiting", with: "").replacingOccurrences(of: "Reason", with: "")
    }

    nonisolated private static func thermalName(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "很热"
        case .critical: return "过热"
        @unknown default: return "\(t.rawValue)"
        }
    }

    /// 轨道名（截短）+ 语种标签
    private static func trackName(_ o: AVMediaSelectionOption) -> String {
        let name = clip(o.displayName, 22)
        let tag = TrackPrefs.tag(o)
        return tag.isEmpty || name.localizedCaseInsensitiveContains(tag) ? name : "\(name)（\(tag)）"
    }

    /// 错误日志的说明：带地址、路径、查询串、文件名的词去掉（说明文字里可能带着地址），再截短
    nonisolated private static func cleanComment(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "" }
        // 一串 contains("x") || … 每个都有好几种重载，类型检查慢：换成一次查字符表
        let marks: Set<Character> = ["/", "?", "=", "%", "&", "@"]
        var out = ""
        for w in s.split(whereSeparator: { $0.isWhitespace }) {
            let word = String(w)
            if word.contains(where: { marks.contains($0) }) { continue }
            // 中间带点的（a.mkv、主机名）：可能是文件名
            if let dot = word.firstIndex(of: "."), word.index(after: dot) != word.endIndex { continue }
            if !out.isEmpty { out += " " }
            out += word
        }
        return clip(out, 40)
    }

    nonisolated private static func clip(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) + "…" : s
    }

    nonisolated private static func mbps(_ bitsPerSecond: Double) -> String {
        bitsPerSecond > 0 ? String(format: "%.1f", bitsPerSecond / 1_000_000) : "—"
    }

    nonisolated private static func megabytes(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? String(format: "%.2f GB", Double(bytes) / 1_073_741_824) : String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }

    /// 当前位置往后已经缓冲了多少秒
    private static func bufferedAhead(_ item: AVPlayerItem, at t: Double) -> Double {
        guard t.isFinite else { return 0 }
        for v in item.loadedTimeRanges {
            let r = v.timeRangeValue
            let start = r.start.seconds, end = CMTimeRangeGetEnd(r).seconds
            if start.isFinite, end.isFinite, t >= start - 0.5, t <= end + 0.5 { return max(0, end - t) }
        }
        return 0
    }

    /// 播放器轨道上的视频格式（同步的旧接口：播放器的轨道已经载好了；和 FrameInterpolation 一样）
    private static func videoFormats(_ item: AVPlayerItem) -> [CMFormatDescription] {
        item.tracks.compactMap(\.assetTrack)
            .filter { $0.mediaType == .video }
            .flatMap { $0.formatDescriptions.map { $0 as! CMFormatDescription } }
    }

    nonisolated private static func isDolbyVision(_ fd: CMFormatDescription) -> Bool {
        let dolbyVision: Set<FourCharCode> = [0x6476_6831, 0x6476_6865, 0x6476_6131, 0x6476_6176]   // dvh1 dvhe dva1 dvav
        return dolbyVision.contains(CMFormatDescriptionGetMediaSubType(fd))
    }

    /// PQ / HLG 传递函数
    nonisolated private static func isHDRFormat(_ fd: CMFormatDescription) -> Bool {
        guard let t = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else {
            return false
        }
        return t == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || t == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
    }
}

/// 计时器的 target（不让计时器反过来留住画面上那一块；那一块没了，计时器自己停）
@MainActor
private final class PlayerDiagnosticsTicker: NSObject {
    weak var owner: PlayerDiagnosticsHUD?
    init(owner: PlayerDiagnosticsHUD) { self.owner = owner }

    @objc func fire(_ timer: Timer) {
        guard let owner else { timer.invalidate(); return }
        owner.tick()
    }

    @objc func sample(_ timer: Timer) {
        guard let owner else { timer.invalidate(); return }
        owner.sampleFrames()
    }
}

/// 「画面帧检测」：往 item 上挂一路取帧输出（系统画面照常画：suppressesPlayerRendering = false），
/// 只看解码出来的最新一帧是哪个时刻，帧本身马上放掉。SDR 要 8 bit、HDR10 / HLG 要 10 bit（和插帧那一路一样），
/// 杜比视界不挂（调用的那边管）
@MainActor
private final class FrameProbe {
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private(set) var lastPTS: Double?
    private(set) var lastNewAt: CFTimeInterval?
    private(set) var attachedAt: CFTimeInterval = 0
    var attached: Bool { output != nil }

    func attach(to item: AVPlayerItem, tenBit: Bool) {
        detach()
        let format = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attrs: [String: any Sendable] = [kCVPixelBufferPixelFormatTypeKey as String: format]
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        out.suppressesPlayerRendering = false
        item.add(out)
        self.item = item
        output = out
        attachedAt = CACurrentMediaTime()
    }

    func detach() {
        if let output, let item, item.outputs.contains(where: { $0 === output }) { item.remove(output) }
        output = nil
        item = nil
        lastPTS = nil
        lastNewAt = nil
    }

    /// 取一下：有新的帧就记下它的时刻。返回播放器这一刻的时间
    func sample(_ host: CFTimeInterval) -> Double? {
        guard let output else { return nil }
        let now = output.itemTime(forHostTime: host)
        guard now.isNumeric else { return nil }
        if output.hasNewPixelBuffer(forItemTime: now) {
            var shown = CMTime.invalid
            if output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &shown) != nil {
                lastPTS = shown.isNumeric ? shown.seconds : now.seconds
                lastNewAt = host
            }
        }
        return now.seconds
    }
}
