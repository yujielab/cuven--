import AVFoundation
import AVKit
import SwiftUI
import UIKit

// MARK: - 视差观影（Head-Coupled Perspective 第 1 步原型；用户要求 2026-12-16「做第一步原型」，只接电影播放器）
//
// 把屏幕当成一扇窗：整幅画面是窗外的一层，控件是贴在玻璃前面的一层，跟着头的位置做透视（头部追踪见 Core/HeadTracker.swift）：
// · 画面在玻璃后面：头往左，画面跟着往左挪（远处的东西跟着人走）；凑近时画面缩一点（像凑近窗户看得更多）；
//   为了挪的时候边上不露黑，画面先放大一圈（强度：弱 6% / 中 10% / 强 16%）；
// · 控件浮在玻璃前面：和画面反着挪几个点，两层一错开就有前后的感觉；
// · 四边一圈固定的暗边，像窗框，画面像是陷在屏幕后面；
// · 平滑：追踪一秒 30 次，显示链按 60–120 帧往目标靠（时间常数 70 毫秒），不跳。
// 这一步没有画面里的深度：前景、背景一起挪，只有「窗户感」；真正前后分层要第 2 步的实时深度。
//
// 进出：系统播放器右边中间一个小按钮（立方体）。打开时照半折面板的做法——画面交给这一层、系统播放器放开播放器
// （同一时间只有一层画面，HDR 不乱），换成这里的简单控件；「退出视差」把播放器还给系统播放器。半折面板出来时视差自动关掉。

enum ParallaxStrength: String, CaseIterable, Identifiable {
    case low, mid, high

    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: "弱"
        case .mid: "中"
        case .high: "强"
        }
    }
    /// 画面放大多少（多出来的那一圈留给挪动）
    var overscan: CGFloat {
        switch self {
        case .low: 1.06
        case .mid: 1.10
        case .high: 1.16
        }
    }
    /// 浮在玻璃前面的控件反着挪多少点
    var front: CGFloat {
        switch self {
        case .low: 6
        case .mid: 10
        case .high: 16
        }
    }
}

/// 强度、方向反过来（追踪的方向在某台设备上反了时用）；本机记住
@MainActor
@Observable
final class ParallaxSettings {
    static let shared = ParallaxSettings()

    var strength: ParallaxStrength { didSet { save() } }
    var invertX: Bool { didSet { save() } }
    var invertY: Bool { didSet { save() } }

    private static let key = "cuven_parallax"

    private init() {
        let d = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        strength = ParallaxStrength(rawValue: d["strength"] as? String ?? "") ?? .mid
        invertX = d["invertX"] as? Bool ?? false
        invertY = d["invertY"] as? Bool ?? false
    }

    private func save() {
        UserDefaults.standard.set(["strength": strength.rawValue, "invertX": invertX, "invertY": invertY], forKey: Self.key)
    }

    /// 头的偏移（按方向设置反过来以后）
    func head(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x * (invertX ? -1 : 1), y: p.y * (invertY ? -1 : 1))
    }
}

// MARK: 画面那一层

/// 窗外的那一层：AVPlayerLayer 放在一个裁边的容器里，按头的位置挪、缩；四边一圈固定的暗边当窗框。
/// 挂到窗口上就开始追踪头部，摘下来就停
final class ParallaxVideoView: UIView {
    let playerLayer = AVPlayerLayer()
    private let edges = CALayer()
    private var link: CADisplayLink?
    private var tracking = false
    private var cur = CGPoint.zero
    private var curZ: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
        for _ in 0..<4 {
            let g = CAGradientLayer()
            g.colors = [UIColor.black.withAlphaComponent(0.6).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
            edges.addSublayer(g)
        }
        layer.addSublayer(edges)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startTracking() } else { stopTracking() }
    }

    private func startTracking() {
        guard !tracking else { return }
        tracking = true
        HeadTracker.shared.start()
        let l = CADisplayLink(target: ParallaxTick(self), selector: #selector(ParallaxTick.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func stopTracking() {
        guard tracking else { return }
        tracking = false
        link?.invalidate()
        link = nil
        HeadTracker.shared.stop()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        playerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        edges.frame = bounds
        layoutEdges()
        apply()
        CATransaction.commit()
        if let o = window?.windowScene?.effectiveGeometry.interfaceOrientation { HeadTracker.shared.setOrientation(o) }
    }

    private func layoutEdges() {
        let d: CGFloat = 18
        let b = bounds
        let specs: [(CGRect, CGPoint, CGPoint)] = [
            (CGRect(x: 0, y: 0, width: b.width, height: d), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
            (CGRect(x: 0, y: b.height - d, width: b.width, height: d), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)),
            (CGRect(x: 0, y: 0, width: d, height: b.height), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: b.width - d, y: 0, width: d, height: b.height), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5)),
        ]
        for (g, s) in zip(edges.sublayers ?? [], specs) {
            guard let g = g as? CAGradientLayer else { continue }
            g.frame = s.0
            g.startPoint = s.1
            g.endPoint = s.2
        }
    }

    /// 显示链的一帧：往追踪到的位置靠（时间常数 70 毫秒）
    fileprivate func step(_ dt: CFTimeInterval) {
        let t = HeadTracker.shared
        let k = CGFloat(1 - exp(-dt / 0.07))
        cur.x += (t.offset.x - cur.x) * k
        cur.y += (t.offset.y - cur.y) * k
        curZ += (t.distance - curZ) * k
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply()
        CATransaction.commit()
    }

    private func apply() {
        let s = ParallaxSettings.shared
        let h = s.head(cur)
        // 凑近：缩一点（看得更多）；不小于留出挪动的余量
        let zoom = max(1.02, s.strength.overscan - 0.08 * (1 - curZ))
        let room = (zoom - 1) / 2
        playerLayer.setAffineTransform(CGAffineTransform(translationX: h.x * room * bounds.width, y: h.y * room * bounds.height)
            .scaledBy(x: zoom, y: zoom))
    }
}

/// 显示链的目标：弱引用画面那一层（显示链强引用它的目标）
@MainActor
private final class ParallaxTick: NSObject {
    weak var view: ParallaxVideoView?
    private var last: CFTimeInterval = 0

    init(_ v: ParallaxVideoView) {
        view = v
    }

    @objc func tick(_ l: CADisplayLink) {
        guard let view else {
            l.invalidate()
            return
        }
        let dt = last == 0 ? 1.0 / 60 : min(0.1, l.timestamp - last)
        last = l.timestamp
        view.step(dt)
    }
}

struct ParallaxSurface: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> ParallaxVideoView {
        let v = ParallaxVideoView()
        v.playerLayer.player = player
        if let player { PlayerVideoSurface.resync(player) }
        return v
    }

    func updateUIView(_ v: ParallaxVideoView, context: Context) {
        guard v.playerLayer.player !== player else { return }
        v.playerLayer.player = player
        if let player { PlayerVideoSurface.resync(player) }
    }

    static func dismantleUIView(_ v: ParallaxVideoView, coordinator: ()) {
        v.playerLayer.player = nil
    }
}

// MARK: 追踪的状态、设置

/// 追踪不正常时屏幕中间一小条字（正常时什么都没有）
struct ParallaxStatusBadge: View {
    private let tracker = HeadTracker.shared

    var body: some View {
        if let text {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
                .transition(.opacity)
        }
    }

    private var text: String? {
        switch tracker.status {
        case .off, .tracking: nil
        case .starting: "正在打开前置摄像头…"
        case .calibrating: "看着屏幕先别动，正在校准…"
        case .noFace: "没看到脸：正对屏幕，别离太远"
        case .denied: "要用前置摄像头追踪头部：到「设置 › Cuven」打开相机"
        case .unavailable(let m): m
        }
    }
}

/// 视差的设置（菜单里）
struct ParallaxOptions: View {
    private let settings = ParallaxSettings.shared

    var body: some View {
        Button("重新校准（现在的位置当正中）", systemImage: "scope") { HeadTracker.shared.recalibrate() }
        Picker("强度", selection: Binding(get: { settings.strength }, set: { settings.strength = $0 })) {
            ForEach(ParallaxStrength.allCases) { Text($0.title).tag($0) }
        }
        Toggle("左右反向", isOn: Binding(get: { settings.invertX }, set: { settings.invertX = $0 }))
        Toggle("上下反向", isOn: Binding(get: { settings.invertY }, set: { settings.invertY = $0 }))
    }
}

// MARK: 视差观影那一页（盖在系统播放器上）

/// 播放状态：直接看 AVPlayer（一秒 4 次）
@MainActor
@Observable
final class ParallaxMovieModel {
    private(set) var playing = false
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    @ObservationIgnored weak var player: AVPlayer?
    @ObservationIgnored private var token: Any?
    @ObservationIgnored private weak var tokenPlayer: AVPlayer?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?

    func bind(_ p: AVPlayer) {
        unbind()
        player = p
        tokenPlayer = p
        token = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        statusObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }

    func unbind() {
        if let token, let tokenPlayer { tokenPlayer.removeTimeObserver(token) }
        token = nil
        tokenPlayer = nil
        statusObservation?.invalidate()
        statusObservation = nil
    }

    func refresh() {
        guard let p = player else { return }
        playing = p.timeControlStatus != .paused
        let t = p.currentTime().seconds
        position = t.isFinite ? max(0, t) : 0
        let d = p.currentItem?.duration.seconds ?? 0
        duration = d.isFinite ? max(0, d) : 0
    }

    func togglePlay() {
        guard let p = player else { return }
        if p.timeControlStatus == .paused { p.play() } else { p.pause() }
        refresh()
    }

    func skip(_ s: Double) {
        seek(to: position + s)
    }

    func seek(to t: Double) {
        guard let p = player else { return }
        let x = max(0, duration > 1 ? min(t, duration - 1) : t)
        p.seek(to: CMTime(seconds: x, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        position = x
    }
}

struct ParallaxMovieScreen: View {
    let model: ParallaxMovieModel
    let onExit: () -> Void
    @State private var chrome = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrub: Double?
    private let settings = ParallaxSettings.shared
    private let tracker = HeadTracker.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ParallaxSurface(player: model.player)
                .ignoresSafeArea()
            // 点画面：叫出 / 收起控件
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture {
                    chrome.toggle()
                    if chrome { scheduleHide() }
                }
            // 浮在玻璃前面的一层：和画面反着挪
            VStack(spacing: 0) {
                if chrome { topBar }
                Spacer()
                ParallaxStatusBadge()
                Spacer()
                if chrome { bottomBar }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .offset(front)
            .animation(.linear(duration: 0.12), value: tracker.offset)
            .animation(.easeInOut(duration: 0.2), value: chrome)
            .animation(.easeInOut(duration: 0.2), value: tracker.status)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { scheduleHide() }
        .onDisappear { hideTask?.cancel() }
    }

    /// 控件反着挪多少
    private var front: CGSize {
        let h = settings.head(tracker.offset)
        let k = settings.strength.front
        return CGSize(width: -h.x * k, height: -h.y * k)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: onExit) {
                Label("退出视差", systemImage: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 14)
                    .frame(height: 40)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .glassEffect(.regular.interactive(), in: Capsule())
            Spacer()
            Text("视差观影 · 实验")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
            Spacer()
            Menu {
                ParallaxOptions()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .accessibilityLabel("视差设置")
        }
        .transition(.opacity)
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            iconButton("gobackward.10", "后退 10 秒") { model.skip(-10) }
            iconButton(model.playing ? "pause.fill" : "play.fill", model.playing ? "暂停" : "播放") {
                model.togglePlay()
                scheduleHide()
            }
            iconButton("goforward.10", "前进 10 秒") { model.skip(10) }
            Text(clock(scrub ?? model.position))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
            Slider(value: Binding(get: { min(scrub ?? model.position, max(1, model.duration)) }, set: { scrub = $0 }),
                   in: 0...max(1, model.duration),
                   onEditingChanged: { editing in
                       if editing {
                           hideTask?.cancel()
                       } else {
                           if let s = scrub { model.seek(to: s) }
                           scrub = nil
                           scheduleHide()
                       }
                   })
                   .tint(.white)
            Text(clock(model.duration))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .glassEffect(.regular, in: Capsule())
        .transition(.opacity)
    }

    private func iconButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 放着的时候 4 秒没动就收起控件
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, model.playing, scrub == nil else { return }
            chrome = false
        }
    }

    private func clock(_ s: Double) -> String {
        let t = Int(max(0, s.isFinite ? s : 0))
        let h = t / 3600, m = t / 60 % 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

// MARK: 挂进系统播放器

/// CuvenPlayerViewController 里挂的：右边中间一个小按钮；点了盖上视差观影那一页，画面交给那一层
@MainActor
final class ParallaxPlayerHost {
    private weak var vc: AVPlayerViewController?
    private var button: UIButton?
    private var host: UIHostingController<ParallaxMovieScreen>?
    private let model = ParallaxMovieModel()
    /// 现在的播放器（半折面板那边也挂着同一个）
    var currentPlayer: (() -> AVPlayer?)?
    /// 半折面板在用：不开
    var blocked: (() -> Bool)?
    var onActiveChange: ((Bool) -> Void)?
    private(set) var active = false

    func install(in vc: AVPlayerViewController) {
        self.vc = vc
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: "cube.transparent", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        cfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.45)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        let b = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in self?.start() })
        b.accessibilityLabel = "视差观影（实验）"
        b.translatesAutoresizingMaskIntoConstraints = false
        vc.view.addSubview(b)
        NSLayoutConstraint.activate([
            b.trailingAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            b.centerYAnchor.constraint(equalTo: vc.view.centerYAnchor),
            b.widthAnchor.constraint(equalToConstant: 44),
            b.heightAnchor.constraint(equalToConstant: 44),
        ])
        button = b
    }

    /// 系统播放器自己也往 view 里加东西：每次排版把按钮和这一页放回最上面
    func keepOnTop() {
        guard let v = vc?.view else { return }
        if let b = button { v.bringSubviewToFront(b) }
        if let h = host?.view { v.bringSubviewToFront(h) }
    }

    /// 半折面板出来 / 收起：出来时关掉视差（播放器那时已经交给面板，这里不还给系统播放器）、藏起按钮
    func setBlocked(_ on: Bool) {
        if on { stop(restore: false) }
        button?.isHidden = on || active
    }

    func start() {
        guard !active, let vc, let p = currentPlayer?(), !(blocked?() ?? false) else { return }
        active = true
        model.bind(p)
        // 同一时间只有一层画面接着播放器（和半折面板一样）：系统播放器那一层先放开
        vc.player = nil
        vc.showsPlaybackControls = false
        let h = UIHostingController(rootView: ParallaxMovieScreen(model: model, onExit: { [weak self] in self?.stop() }))
        h.view.backgroundColor = .black
        vc.addChild(h)
        h.view.frame = vc.view.bounds
        h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        vc.view.addSubview(h.view)
        h.didMove(toParent: vc)
        host = h
        button?.isHidden = true
        onActiveChange?(true)
    }

    /// 关掉视差。restore：把播放器还给系统播放器（半折面板接手时不还）
    func stop(restore: Bool = true) {
        guard active else { return }
        active = false
        if let h = host {
            h.willMove(toParent: nil)
            h.view.removeFromSuperview()
            h.removeFromParent()
        }
        host = nil
        model.unbind()
        if restore, let vc, let p = currentPlayer?() {
            vc.player = p
            vc.showsPlaybackControls = true
            PlayerVideoSurface.resync(p)
        }
        button?.isHidden = blocked?() ?? false
        onActiveChange?(false)
    }

    /// 换了片源（下一集）：视差开着时接到这一层
    func rebind(_ p: AVPlayer) {
        guard active else { return }
        model.bind(p)
        host?.rootView = ParallaxMovieScreen(model: model, onExit: { [weak self] in self?.stop() })
    }
}
