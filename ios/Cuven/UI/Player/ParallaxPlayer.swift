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
// 这一步没有画面里的深度：前景、背景一起挪，只有「窗户感」。
//
// 第 2 步（用户要求「可以那就按照Apple 空间场景标准去做」）：空间场景——深度模型估出每一帧的远近，拆成前景、背景两层，
// 背景挖掉的地方补上，按头的位置各自错开（Core/Spatial/SpatialRenderer.swift）。模型第一次用时下载（约 50 MB），
// 没下载、这台设备不行、杜比视界、太热时回到上面的窗户效果。字幕改成这一页自己画（AVPlayerItemLegibleOutput），浮在玻璃前面那一层。
// iPhone Duo（用户提醒「注意iPhone Duo内外屏的摄像头位置」）：摄像头怎么选、画面怎么转见 HeadTracker.swift；
// 内屏的摄像头开着时屏上多出一块保留区，外屏的一直在角上，这一页的控件按 reservedRegions(kind: .occlusion) 让开（CameraClearance）。
//
// 「舒适光学系统」就是第 1 步的窗户效果（用户要求 2026-12-17「舒适光学系统就是窗户效果」）：界面上都叫这个名字，
// 打开时提示一句它怎么来的（按两眼的位置和眼睛离屏幕的远近）；增强了两处：离屏幕越近同样挪头错开得越多（看窗外的几何），
// 四边的「窗框内侧」跟着头露出来（头往右挪，左边那一面窗框内侧露出来，像隔着一扇有厚度的窗看出去）。
//
// 两个模式（用户要求 2026-12-17「有两个模式一个是目前的这个名字改成Cuven Optical Immersion，另外一个看我给你的参考图来实现这种假3d效果 系统名字: Cuven Optics Lite」）：
// · Cuven Optical Immersion：上面这套（头部追踪 + 窗户效果 / 深度分层）；
// · Cuven Optics Lite：分隔线式的假 3D（画面上下各留一截黑边、两条竖线，人像抠出来盖在上面、伸出画框；Core/Spatial/OpticsLite.swift），
//   不开前置摄像头、不用下载模型。
//
// 进出：系统播放器右边中间一个小按钮（立方体）。打开时照半折面板的做法——画面交给这一层、系统播放器放开播放器
// （同一时间只有一层画面，HDR 不乱），换成这里的简单控件；「退出视差」把播放器还给系统播放器。半折面板出来时视差自动关掉。

/// 视差观影的模式
enum ParallaxMode: String, CaseIterable, Identifiable {
    case immersion, lite

    var id: String { rawValue }
    var title: String {
        switch self {
        case .immersion: "Cuven Optical Immersion"
        case .lite: "Cuven Optics Lite"
        }
    }
    /// 菜单里那一行的说明
    var blurb: String {
        switch self {
        case .immersion: "舒适光学系统 + 深度分层（前置摄像头）"
        case .lite: "分隔线假 3D：人和飞机、车等主体跳出画框（不开摄像头）"
        }
    }
}

/// 强度（用户要求「我要全沉浸3D」：加了「沉浸」档并设成默认，各档的视差量也比第 1 版大了约 4 倍）
enum ParallaxStrength: String, CaseIterable, Identifiable {
    case low, mid, high, immersive

    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: "弱"
        case .mid: "中"
        case .high: "强"
        case .immersive: "沉浸"
        }
    }
    /// 窗户效果：画面放大多少（多出来的那一圈留给挪动）
    var overscan: CGFloat {
        switch self {
        case .low: 1.06
        case .mid: 1.10
        case .high: 1.16
        case .immersive: 1.22
        }
    }
    /// 空间场景的视差量：头挪到头时最近、最远两层在画面框里错开多少（占框宽）
    var depthAmount: CGFloat {
        // 离线验证台上看过：0.22 时离得最近的东西一挪就露出画面宽 10% 以上的洞，补得再好也糊；0.18 + 近处柔和地收最好
        switch self {
        case .low: 0.06
        case .mid: 0.10
        case .high: 0.14
        case .immersive: 0.18
        }
    }
    /// 浮在玻璃前面的控件反着挪多少点
    var front: CGFloat {
        switch self {
        case .low: 6
        case .mid: 10
        case .high: 16
        case .immersive: 22
        }
    }
}

/// 强度、方向反过来（追踪的方向在某台设备上反了时用）；本机记住
@MainActor
@Observable
final class ParallaxSettings {
    static let shared = ParallaxSettings()

    var mode: ParallaxMode { didSet { save() } }
    /// Lite：画两条分隔线（关掉时只剩「出框」）
    var liteBars: Bool { didSet { save() } }
    var strength: ParallaxStrength { didSet { save() } }
    var invertX: Bool { didSet { save() } }
    var invertY: Bool { didSet { save() } }
    /// 空间场景（深度分层）：默认开；模型没下载时照样是窗户效果
    var spatial: Bool { didSet { save() } }
    /// 把深度图画出来（看深度估得准不准）
    var showDepth: Bool { didSet { save() } }
    /// 舒适光学系统「全屏」（用户要求 2026-12-17「允许在舒适光学时全屏」）：画面铺满屏幕、不留黑边，长出来的那一截裁掉
    var comfortFill: Bool { didSet { save() } }

    private static let key = "cuven_parallax"
    /// 设置的版本：2 起有「沉浸」档，旧版存的强度换成沉浸一次（用户要求全沉浸）
    private static let version = 2

    private init() {
        let d = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        let old = (d["v"] as? Int ?? 1) < Self.version
        mode = ParallaxMode(rawValue: d["mode"] as? String ?? "") ?? .immersion
        liteBars = d["liteBars"] as? Bool ?? true
        strength = old ? .immersive : (ParallaxStrength(rawValue: d["strength"] as? String ?? "") ?? .immersive)
        invertX = d["invertX"] as? Bool ?? false
        invertY = d["invertY"] as? Bool ?? false
        spatial = d["spatial"] as? Bool ?? true
        showDepth = d["showDepth"] as? Bool ?? false
        comfortFill = d["comfortFill"] as? Bool ?? false
    }

    private func save() {
        UserDefaults.standard.set(["v": Self.version, "mode": mode.rawValue, "liteBars": liteBars, "strength": strength.rawValue,
                                   "invertX": invertX, "invertY": invertY, "spatial": spatial, "showDepth": showDepth,
                                   "comfortFill": comfortFill],
                                  forKey: Self.key)
    }

    /// 头的偏移（按方向设置反过来以后）
    func head(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x * (invertX ? -1 : 1), y: p.y * (invertY ? -1 : 1))
    }
}

// MARK: 画面那一层

/// 窗外的那一层。两种画法：
/// · 窗户效果（第 1 步）：AVPlayerLayer 整张按头的位置挪、缩，四边一圈固定的暗边当窗框；
/// · 空间场景（第 2 步）：CAMetalLayer，按深度分层画（SpatialRenderer）。深度好了才换过去（换之前一直是窗户效果），
///   不行了换回来。同一时间只有一层接着播放器的画面（HDR 不乱）。
/// 挂到窗口上就开始追踪头部，摘下来就停
final class ParallaxVideoView: UIView {
    let playerLayer = AVPlayerLayer()
    private let metalLayer = CAMetalLayer()
    private let edges = CALayer()
    private var link: CADisplayLink?
    /// 显示链在跑（挂在窗口上）
    private var tracking = false
    /// 前置摄像头开着（只在 Immersion）
    private var headOn = false
    private var hot = false
    private var lastRateCheck: CFTimeInterval = 0
    private var cur = CGPoint.zero
    private var curZ: CGFloat = 1
    private weak var player: AVPlayer?
    private var spatial: SpatialRenderer?
    private var spatialLive = false
    /// 这一集空间场景不行（杜比视界、拿不到帧、太热…）：换集以前不再试
    private var spatialRefused = false
    /// 要不要空间场景（设置开着、模型装好了）
    var wantsSpatial = false {
        didSet { if wantsSpatial != oldValue { syncSpatial() } }
    }
    /// 模式：Lite 不开前置摄像头、不做窗户效果的平移，画面交给 Lite 的渲染（分隔线 + 人像抠图）
    var mode: ParallaxMode = .immersion {
        didSet {
            guard mode != oldValue else { return }
            spatialRefused = false
            if spatial != nil { endSpatial() }
            edges.isHidden = mode == .lite || spatialLive
            syncHead()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply()
            CATransaction.commit()
            syncSpatial()
            syncGravity()
        }
    }
    /// Lite：画不画两条分隔线
    var liteBars = true {
        didSet { spatial?.liteBars = liteBars }
    }
    /// 舒适光学系统「全屏」：画面铺满（ParallaxSettings.comfortFill）
    var fill = false {
        didSet { if fill != oldValue { syncGravity(animated: true) } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
        metalLayer.isHidden = true
        layer.addSublayer(metalLayer)
        for _ in 0..<4 {
            let g = CAGradientLayer()
            g.colors = [UIColor.black.withAlphaComponent(0.6).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
            edges.addSublayer(g)
        }
        layer.addSublayer(edges)
        SpatialStatus.shared.mode = .window
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setPlayer(_ p: AVPlayer?) {
        guard p !== player else { return }
        player = p
        spatialRefused = false
        if !spatialLive { playerLayer.player = p }
        if let p { PlayerVideoSurface.resync(p) }
        spatial?.attach(p)
        syncSpatial()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startTracking() } else { stopTracking() }
        syncSpatial()
    }

    private func startTracking() {
        guard !tracking else { return }
        tracking = true
        let l = CADisplayLink(target: ParallaxTick(self), selector: #selector(ParallaxTick.tick(_:)))
        // ProMotion：120 帧（头一动画面跟得最顺）；设备热了降到 60（step 里每 2 秒看一次）
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        syncHead()
    }

    private func stopTracking() {
        guard tracking else { return }
        tracking = false
        link?.invalidate()
        link = nil
        syncHead()
    }

    /// 前置摄像头只在 Immersion 开（Lite 用不着追头）
    private func syncHead() {
        let want = tracking && mode == .immersion
        if want, !headOn {
            headOn = true
            HeadTracker.shared.start()
        } else if !want, headOn {
            headOn = false
            HeadTracker.shared.stop()
        }
    }

    // MARK: 空间场景开关

    private func syncSpatial() {
        let want = (mode == .lite || wantsSpatial) && !spatialRefused && window != nil && player != nil
        if want, spatial == nil {
            let made: SpatialRenderer?
            if mode == .lite {
                made = SpatialRenderer(layer: metalLayer, model: nil, style: .lite)
            } else if let url = DepthModelStore.shared.modelURL {
                made = SpatialRenderer(layer: metalLayer, model: url, style: .immersion)
            } else {
                made = nil
            }
            guard let r = made else {
                spatialRefused = true
                SpatialStatus.shared.show(mode == .lite ? "这台设备开不了 Cuven Optics Lite：先正常播放"
                                                        : "这台设备开不了深度分层：先用舒适光学系统")
                return
            }
            r.liteBars = liteBars
            spatial = r
            syncGravity()
            SpatialStatus.shared.mode = .preparing
            r.onPhase = { [weak self] p in self?.spatialPhase(p) }
            r.attach(player)
        } else if !want, spatial != nil {
            endSpatial()
        }
    }

    private func spatialPhase(_ p: SpatialRenderer.Phase) {
        switch p {
        case .live:
            spatialLive = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.isHidden = false
            playerLayer.isHidden = true
            edges.isHidden = true
            CATransaction.commit()
            playerLayer.player = nil
            SpatialStatus.shared.mode = mode == .lite ? .lite : .spatial
            Perf.log("parallax \(mode.rawValue) live")
        case .failed(let why):
            spatialRefused = true
            // Lite 没开成时是正常播放（没有窗户效果那一步）
            SpatialStatus.shared.show(mode == .lite ? why.replacingOccurrences(of: "先用舒适光学系统", with: "先正常播放") : why)
            Perf.log("parallax spatial off: \(why)")
            endSpatial()
        case .loading, .waiting:
            SpatialStatus.shared.mode = .preparing
        }
    }

    /// 回到窗户效果：播放器还给 AVPlayerLayer（中途接上的话原地精确跳一下）
    private func endSpatial() {
        let r = spatial
        spatial = nil
        r?.detach()
        syncGravity()
        let wasLive = spatialLive
        spatialLive = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.isHidden = true
        playerLayer.isHidden = false
        edges.isHidden = mode == .lite
        CATransaction.commit()
        if playerLayer.player !== player {
            playerLayer.player = player
            if wasLive, let player { PlayerVideoSurface.resync(player) }
        }
        SpatialStatus.shared.mode = .window
    }

    /// 只有舒适光学系统在画的时候（Immersion、没在准备也没在画深度分层）才铺满；别的时候照原样整幅放进屏幕。
    /// 用户点「全屏」时铺开 / 收回有 0.35 秒的过渡（AVPlayerLayer 的 videoGravity 能做隐式动画），模式切换时直接换
    private func syncGravity(animated: Bool = false) {
        let g: AVLayerVideoGravity = fill && mode == .immersion && spatial == nil ? .resizeAspectFill : .resizeAspect
        guard playerLayer.videoGravity != g else { return }
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.35)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        playerLayer.videoGravity = g
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        playerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        metalLayer.frame = bounds
        edges.frame = bounds
        layoutEdges()
        apply()
        CATransaction.commit()
        if let o = window?.windowScene?.effectiveGeometry.interfaceOrientation { HeadTracker.shared.setOrientation(o) }
    }

    /// 四边的窗框（上、下、左、右各多宽）：头正着时一圈 14 点的暗边；头往哪边挪，对面那一面「窗框内侧」露出来
    /// （头往右，左边那一面露出来；头往下，上边那一面露出来——隔着一扇有厚度的窗看出去就是这样）
    private func layoutEdges(_ h: CGPoint = .zero) {
        let base: CGFloat = 14
        let b = bounds
        let wall = min(b.width, b.height) * 0.07
        let top = base + wall * max(0, h.y)
        let bottom = base + wall * max(0, -h.y)
        let left = base + wall * max(0, h.x)
        let right = base + wall * max(0, -h.x)
        let specs: [(CGRect, CGPoint, CGPoint)] = [
            (CGRect(x: 0, y: 0, width: b.width, height: top), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
            (CGRect(x: 0, y: b.height - bottom, width: b.width, height: bottom), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)),
            (CGRect(x: 0, y: 0, width: left, height: b.height), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: b.width - right, y: 0, width: right, height: b.height), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5)),
        ]
        for (g, s) in zip(edges.sublayers ?? [], specs) {
            guard let g = g as? CAGradientLayer else { continue }
            g.frame = s.0
            g.startPoint = s.1
            g.endPoint = s.2
        }
    }

    /// 显示链的一帧：往追踪到的位置靠（时间常数 25 毫秒：摄像头 60 帧以后一步更小，少平滑一点、跟手更紧）；空间场景开着时顺手取帧、画
    fileprivate func step(_ dt: CFTimeInterval, target: CFTimeInterval, frame: CFTimeInterval) {
        if mode == .immersion {
            let t = HeadTracker.shared
            let k = CGFloat(1 - exp(-dt / 0.025))
            // 摄像头的头部位置 + 陀螺仪补上的「刚转的那一下」；静着时的小抖动压掉
            let aim = Self.deadZone(t.fusedOffset)
            cur.x += (aim.x - cur.x) * k
            cur.y += (aim.y - cur.y) * k
            curZ += (t.distance - curZ) * k
        }
        if target - lastRateCheck > 2 {
            lastRateCheck = target
            let nowHot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            if nowHot != hot {
                hot = nowHot
                link?.preferredFrameRateRange = nowHot
                    ? CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                    : CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            }
        }
        if let r = spatial {
            let s = ParallaxSettings.shared
            let scale = window?.windowScene?.screen.nativeScale ?? contentScaleFactor
            if mode == .lite {
                r.tick(host: target, dt: dt, frame: frame, head: .zero, closeness: 0, amount: 0, debug: false, bounds: bounds, scale: scale)
            } else {
                r.tick(host: target, dt: dt, frame: frame, head: s.head(cur), closeness: 1 - curZ, amount: s.strength.depthAmount,
                       debug: s.showDepth, bounds: bounds, scale: scale)
            }
        }
        guard !spatialLive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply()
        CATransaction.commit()
    }

    /// 软死区：0.06 以内按 smoothstep 压小（头静着时的细小抖动不带着画面晃），再往外照常
    private static func deadZone(_ p: CGPoint) -> CGPoint {
        func f(_ v: CGFloat) -> CGFloat {
            let k = min(1, abs(v) / 0.06)
            return v * k * k * (3 - 2 * k)
        }
        return CGPoint(x: f(p.x), y: f(p.y))
    }

    private func apply() {
        // Lite（或 Lite 没开成、正常播放）：画面不挪
        guard mode == .immersion else {
            playerLayer.setAffineTransform(.identity)
            return
        }
        let s = ParallaxSettings.shared
        let raw = s.head(cur)
        // 离屏幕越近，同样挪一下头、窗外的景错开得越多（窗外景深 Z 处：错开 ∝ Z /（眼到屏 + Z），这里 Z 取眼到屏的正常距离）
        let near = 2 / (max(0.6, min(1.6, curZ)) + 1)
        let h = CGPoint(x: max(-1, min(1, raw.x * near)), y: max(-1, min(1, raw.y * near)))
        // 凑近：缩一点（看得更多）；不小于留出挪动的余量
        let zoom = max(1.02, s.strength.overscan - 0.08 * (1 - curZ))
        let room = (zoom - 1) / 2
        playerLayer.setAffineTransform(CGAffineTransform(translationX: h.x * room * bounds.width, y: h.y * room * bounds.height)
            .scaledBy(x: zoom, y: zoom))
        layoutEdges(h)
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
        view.step(dt, target: l.targetTimestamp, frame: l.targetTimestamp - l.timestamp)
    }
}

struct ParallaxSurface: UIViewRepresentable {
    let player: AVPlayer?
    /// 深度分层：设置开着、模型装好了（Immersion）
    let spatial: Bool
    let mode: ParallaxMode
    let liteBars: Bool
    /// 舒适光学系统「全屏」
    let fill: Bool

    func makeUIView(context: Context) -> ParallaxVideoView {
        let v = ParallaxVideoView()
        v.wantsSpatial = spatial
        v.mode = mode
        v.liteBars = liteBars
        v.fill = fill
        v.setPlayer(player)
        return v
    }

    func updateUIView(_ v: ParallaxVideoView, context: Context) {
        // 先给「要不要深度分层」再给模式：从 Lite 一键切回舒适光学系统时两样一起变，模式先到的话会拿着旧的
        // 「要深度分层」白建一个深度渲染器、白载一遍模型，下一句又拆掉（审查发现）
        v.wantsSpatial = spatial
        v.mode = mode
        v.liteBars = liteBars
        v.fill = fill
        v.setPlayer(player)
    }

    static func dismantleUIView(_ v: ParallaxVideoView, coordinator: ()) {
        v.wantsSpatial = false
        v.setPlayer(nil)
    }
}

// MARK: 追踪的状态、设置

/// 追踪不正常、空间场景退回窗户效果时屏幕中间一小条字（正常时什么都没有）
struct ParallaxStatusBadge: View {
    private let tracker = HeadTracker.shared
    private let spatial = SpatialStatus.shared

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
        case .off, .tracking:
            return spatial.note
        case .starting:
            return "正在打开前置摄像头…"
        case .calibrating:
            return "看着屏幕先别动，正在校准" + (tracker.cameraLabel.map { "（\($0)）" } ?? "") + "…"
        case .noFace:
            return "没看到脸：正对屏幕，别离太远"
        case .denied:
            return "要用前置摄像头追踪头部：到「设置 › Cuven」打开相机"
        case .unavailable(let m):
            return m
        }
    }
}

/// 视差的设置（菜单里）
struct ParallaxOptions: View {
    private let settings = ParallaxSettings.shared
    private let store = DepthModelStore.shared
    private let spatial = SpatialStatus.shared

    var body: some View {
        Picker(selection: Binding(get: { settings.mode }, set: { settings.mode = $0 })) {
            ForEach(ParallaxMode.allCases) { m in
                VStack {
                    Text(m.title)
                    Text(m.blurb)
                }
                .tag(m)
            }
        } label: {
            Text("模式")
        }
        .pickerStyle(.inline)
        if settings.mode == .lite {
            Toggle("分隔线", isOn: Binding(get: { settings.liteBars }, set: { settings.liteBars = $0 }))
            if spatial.mode == .lite, let d = spatial.detail {
                Text(d)
            }
        } else {
            immersion
        }
    }

    @ViewBuilder
    private var immersion: some View {
        Button("重新校准（现在的位置当正中）", systemImage: "scope") { HeadTracker.shared.recalibrate() }
        Picker("强度", selection: Binding(get: { settings.strength }, set: { settings.strength = $0 })) {
            ForEach(ParallaxStrength.allCases) { Text($0.title).tag($0) }
        }
        Toggle("左右反向", isOn: Binding(get: { settings.invertX }, set: { settings.invertX = $0 }))
        Toggle("上下反向", isOn: Binding(get: { settings.invertY }, set: { settings.invertY = $0 }))
        // 效果二选一（用户要求「允许手动启用 舒适光学系统」）：深度分层，或者手动用舒适光学系统（不分层、不要模型）。
        // 选了深度分层但模型还没下载 / 这一集开不了时，照样自动退回舒适光学系统
        Picker(selection: Binding(get: { settings.spatial }, set: { settings.spatial = $0 })) {
            VStack {
                Text("深度分层")
                Text("按画面远近把前景、背景分开（要下载深度模型）")
            }
            .tag(true)
            VStack {
                Text("舒适光学系统")
                Text("按你的瞳孔和眼睛离屏幕的远近，整幅画面像隔窗看出去")
            }
            .tag(false)
        } label: {
            Text("效果")
        }
        .pickerStyle(.inline)
        if spatial.mode == .window {
            Toggle(isOn: Binding(get: { settings.comfortFill }, set: { settings.comfortFill = $0 })) {
                Text("全屏")
                Text("舒适光学系统时画面铺满屏幕，长出来的那一截裁掉")
            }
        }
        if settings.spatial {
            depthModel
        }
    }

    /// 深度模型：下载、准备、删除；显示深度图
    @ViewBuilder
    private var depthModel: some View {
        Section("深度模型") {
            switch store.state {
            case .ready:
                Toggle("显示深度图", isOn: Binding(get: { settings.showDepth }, set: { settings.showDepth = $0 }))
                if spatial.mode == .spatial, let d = spatial.detail {
                    Text(d)
                }
                Button("删除深度模型", systemImage: "trash", role: .destructive) { store.remove() }
            case .downloading(let p):
                Text(verbatim: "正在下载深度模型 \(Int(p * 100))%")
                Button("取消下载", systemImage: "xmark") { store.cancel() }
            case .preparing:
                Text("正在准备深度模型…")
            case .absent, .failed:
                Button("下载深度模型（\(DepthModelStore.sizeLabel)）", systemImage: "arrow.down.circle") { store.download() }
            }
        }
    }
}

/// iPhone Duo：摄像头盖住的那一块（外屏那颗一直在角上；内屏那颗开着时才有，系统会让出一块）。
/// 控件按它让开：哪条边离它最近，就从哪条边让出这么多（frame 已经含着系统要求的边距）
@MainActor
enum CameraClearance {
    static func insets(in proxy: GeometryProxy) -> EdgeInsets {
        var e = EdgeInsets()
        if #available(iOS 27.1, *) {
            let size = proxy.size
            let bounds = CGRect(origin: .zero, size: size)
            for r in proxy.reservedRegions(kind: .occlusion) {
                let f = r.frame
                guard !f.isEmpty, f.intersects(bounds) else { continue }
                let top = f.maxY
                let bottom = size.height - f.minY
                let leading = f.maxX
                let trailing = size.width - f.minX
                let m = min(top, bottom, leading, trailing)
                // 不贴着哪条边的（占了半个屏那种）不管
                guard m < max(size.width, size.height) * 0.4 else { continue }
                if m == top {
                    e.top = max(e.top, top)
                } else if m == bottom {
                    e.bottom = max(e.bottom, bottom)
                } else if m == leading {
                    e.leading = max(e.leading, leading)
                } else {
                    e.trailing = max(e.trailing, trailing)
                }
            }
        }
        return e
    }
}

// MARK: 视差观影那一页（盖在系统播放器上）

/// 字幕：系统播放器那一层不接画面了，字幕由这一页自己画
private final class ParallaxLegibleRelay: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    var onText: (@MainActor (String?) -> Void)?

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let text = strings.map(\.string).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        MainActor.assumeIsolated { self.onText?(text.isEmpty ? nil : text) }
    }
}

/// 播放状态：直接看 AVPlayer（一秒 4 次）；字幕从当前 item 的字幕输出拿
@MainActor
@Observable
final class ParallaxMovieModel {
    private(set) var playing = false
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var subtitle: String?
    @ObservationIgnored weak var player: AVPlayer?
    @ObservationIgnored private var token: Any?
    @ObservationIgnored private weak var tokenPlayer: AVPlayer?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var legible: AVPlayerItemLegibleOutput?
    @ObservationIgnored private weak var legibleItem: AVPlayerItem?
    @ObservationIgnored private let legibleRelay = ParallaxLegibleRelay()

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
        legibleRelay.onText = { [weak self] text in self?.subtitle = text }
        itemObservation = p.observe(\.currentItem, options: [.initial, .new]) { [weak self] pl, _ in
            let it = pl.currentItem
            Task { @MainActor [weak self] in self?.attachLegible(it) }
        }
        refresh()
    }

    func unbind() {
        if let token, let tokenPlayer { tokenPlayer.removeTimeObserver(token) }
        token = nil
        tokenPlayer = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemObservation?.invalidate()
        itemObservation = nil
        attachLegible(nil)
    }

    /// 字幕输出挂到这个 item 上（系统那一层不再画字幕）；收起时摘掉，系统播放器照常
    private func attachLegible(_ item: AVPlayerItem?) {
        if item === legibleItem, legible != nil { return }
        if let l = legible, let old = legibleItem, old.outputs.contains(where: { $0 === l }) { old.remove(l) }
        legible = nil
        legibleItem = item
        subtitle = nil
        guard let item else { return }
        let l = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
        l.suppressesPlayerRendering = true
        l.setDelegate(legibleRelay, queue: .main)
        item.add(l)
        legible = l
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
    /// 「先用舒适光学系统」：这一次不再提下载
    @State private var promptDismissed = false
    /// 舒适光学系统的一句说明（这一次打开里提一次，6 秒后收起）
    @State private var comfortHint = false
    @State private var comfortHintShown = false
    private let settings = ParallaxSettings.shared
    private let tracker = HeadTracker.shared
    private let store = DepthModelStore.shared
    private let spatial = SpatialStatus.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ParallaxSurface(player: model.player, spatial: settings.spatial && store.state == .ready,
                            mode: settings.mode, liteBars: settings.liteBars, fill: settings.comfortFill)
                .ignoresSafeArea()
            // 点画面：叫出 / 收起控件
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture {
                    chrome.toggle()
                    if chrome { scheduleHide() }
                }
            // 浮在玻璃前面的一层：和画面反着挪；iPhone Duo 的摄像头那一块让开
            GeometryReader { proxy in
                let cam = CameraClearance.insets(in: proxy)
                VStack(spacing: 0) {
                    if chrome { topBar }
                    Spacer(minLength: 8)
                    if showPrompt {
                        modelCard
                    } else if comfortHint {
                        comfortCard
                    } else {
                        ParallaxStatusBadge()
                    }
                    Spacer(minLength: 8)
                    if let s = model.subtitle { subtitle(s, width: proxy.size.width) }
                    if chrome { bottomBar.padding(.top, 10) }
                }
                .padding(.top, cam.top)
                .padding(.bottom, cam.bottom)
                .padding(.leading, cam.leading)
                .padding(.trailing, cam.trailing)
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .offset(front)
                .animation(.linear(duration: 0.12), value: tracker.offset)
                .animation(.easeInOut(duration: 0.2), value: chrome)
                .animation(.easeInOut(duration: 0.2), value: tracker.status)
                .animation(.easeInOut(duration: 0.2), value: store.state)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: tracker.status) { maybeComfortHint() }
        .onChange(of: spatial.mode) { maybeComfortHint() }
        // 手动换成舒适光学系统：再提一次那句说明
        .onChange(of: settings.spatial) {
            if !settings.spatial { comfortHintShown = false }
            maybeComfortHint()
        }
        .onAppear { scheduleHide() }
        .onDisappear { hideTask?.cancel() }
    }

    /// 控件反着挪多少（Lite 不追头：不挪）
    private var front: CGSize {
        guard settings.mode == .immersion else { return .zero }
        let h = settings.head(tracker.offset)
        let k = settings.strength.front
        return CGSize(width: -h.x * k, height: -h.y * k)
    }

    private var showPrompt: Bool {
        settings.mode == .immersion && settings.spatial && store.state != .ready && !promptDismissed
    }

    private var title: String {
        switch settings.mode {
        case .lite:
            switch spatial.mode {
            case .preparing: return "Cuven Optics Lite · 正在准备"
            case .window: return "Cuven Optics Lite · 正常播放"
            case .spatial, .lite: return "Cuven Optics Lite"
            }
        case .immersion:
            switch spatial.mode {
            case .spatial, .lite: return "Cuven Optical Immersion"
            case .preparing: return "Cuven Optical Immersion · 正在准备深度分层"
            case .window: return "Cuven Optical Immersion · 舒适光学系统"
            }
        }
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
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .layoutPriority(-1)
            Spacer()
            // 不在舒适光学系统（深度分层在准备 / 在画，或者在用 Cuven Optics Lite）：一键切回舒适光学系统
            // （用户要求「允许切回舒适光学系统」；以前要打开设置，从 Lite 回来还得先切模式再选效果）。
            // 切回以后这个位置换成「全屏」，两颗不会同时出现
            if settings.mode == .lite || spatial.mode == .preparing || spatial.mode == .spatial {
                Button {
                    // 切回来再提示一次那句说明（从 Lite 回来、效果本来就选着舒适光学系统时，settings.spatial 没变，
                    // 靠 onChange 重置不到——审查发现）
                    comfortHintShown = false
                    withAnimation(.easeInOut(duration: 0.2)) {
                        settings.mode = .immersion
                        settings.spatial = false
                    }
                    scheduleHide()
                } label: {
                    Label("舒适光学系统", systemImage: "eye")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .glassEffect(.regular.interactive(), in: Capsule())
                .accessibilityLabel("切回舒适光学系统")
                .accessibilityHint("不分层，整幅画面跟着头像隔窗看出去")
                .transition(.opacity)
            }
            // 舒适光学系统在画的时候：「全屏」铺满屏幕 / 收回整幅（用户要求「允许在舒适光学时全屏」）
            if settings.mode == .immersion && spatial.mode == .window {
                Button {
                    settings.comfortFill.toggle()
                    scheduleHide()
                } label: {
                    Image(systemName: settings.comfortFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .glassEffect(.regular.interactive(), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(settings.comfortFill ? "退出全屏" : "全屏")
                .accessibilityHint(settings.comfortFill ? "整幅画面放回屏幕里" : "画面铺满屏幕，长出来的那一截裁掉")
                .transition(.opacity)
            }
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

    /// 舒适光学系统开着、头部追踪校准好了：提一句它是怎么来的（用户要求的说法）
    private func maybeComfortHint() {
        guard !comfortHintShown, settings.mode == .immersion, spatial.mode == .window, tracker.status == .tracking,
              !showPrompt else { return }
        comfortHintShown = true
        withAnimation(.easeInOut(duration: 0.25)) { comfortHint = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.easeInOut(duration: 0.3)) { comfortHint = false }
        }
    }

    private var comfortCard: some View {
        VStack(spacing: 6) {
            Text("舒适光学系统")
                .font(.system(size: 15, weight: .semibold))
            Text("舒适光学系统根据你的瞳孔和眼睛与屏幕的距离量身定制体验，提供空间纵深感")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: 380)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// 第一次开、还没有深度模型：说一下是什么、要下载多大
    private var modelCard: some View {
        VStack(spacing: 10) {
            Text("Cuven Optical Immersion")
                .font(.system(size: 16, weight: .semibold))
            Text("按画面里的远近把前景和背景分开：头一动，前后错开，近处的东西像浮在屏幕外面。照 Apple 空间场景的做法，全部在这台设备上算。要先下载一个深度模型（\(DepthModelStore.sizeLabel)，只下载一次）。不想下载可以在设置里换成 Cuven Optics Lite。")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            switch store.state {
            case .downloading(let p):
                ProgressView(value: p)
                    .tint(.white)
                    .frame(width: 220)
                Text(verbatim: "正在下载 \(Int(p * 100))%")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
            case .preparing:
                ProgressView()
                    .tint(.white)
                Text("正在准备模型…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.8))
            case .failed(let m):
                Text(m)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                cardButtons(retry: true)
            case .absent, .ready:
                cardButtons(retry: false)
            }
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(maxWidth: 380)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .transition(.opacity)
    }

    private func cardButtons(retry: Bool) -> some View {
        HStack(spacing: 10) {
            Button {
                promptDismissed = true
            } label: {
                Text("先用舒适光学系统")
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 14)
                    .frame(height: 36)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Capsule())
            Button {
                store.download()
            } label: {
                Text(retry ? "重试" : "下载")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 20)
                    .frame(height: 36)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.white.opacity(0.25)).interactive(), in: Capsule())
        }
        .padding(.top, 4)
    }

    /// 字幕浮在玻璃前面那一层（跟控件一起反着挪，像在屏幕前面）
    private func subtitle(_ s: String, width: CGFloat) -> some View {
        Text(s)
            .font(.system(size: min(28, max(16, width * 0.024)), weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.85), radius: 3, x: 0, y: 1)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .padding(.bottom, chrome ? 0 : 10)
            .allowsHitTesting(false)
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

    /// 放着的时候 4 秒没动就收起控件（下载卡片在的时候不收）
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

/// 系统播放器顶上那一排控件（用户要求 2026-12-17：按钮「放置在这 做为播放器控件的一部分」——画中画 / 隔空播放那一组右边）。
/// iOS 没有往系统播放器控件条里加按钮的接口（tvOS 才有 transportBarCustomMenuItems），只能在运行时找到那一组：
/// 顶上左半边、最靠右的那个系统按钮，再往上找它外面那个玻璃胶囊；按钮贴在胶囊右边，透明度每一帧跟着系统控件
/// （系统点一下显示、几秒后淡出，按钮跟着一起）。找不到（系统改了结构）就回到右边中间、一直显示
@MainActor
private enum PlayerChromeAnchor {
    /// 左上那一组（关闭、画中画、隔空播放）里最靠右的按钮外面的胶囊（在 root 的坐标里）
    static func find(in root: UIView, excluding: [UIView]) -> UIView? {
        let b = root.bounds
        guard b.width > 100, b.height > 100 else { return nil }
        var best: (view: UIView, frame: CGRect)?
        func walk(_ v: UIView) {
            if v.isHidden || excluding.contains(where: { v === $0 }) { return }
            // 只认按钮（音量条那种滑块不算：iPhone 横屏时它可能也在左半边）
            if v is UIControl, !(v is UISlider) {
                let f = v.convert(v.bounds, to: root)
                if f.width >= 18, f.height >= 18, f.width <= 90, f.height <= 90, f.minY < b.height * 0.22,
                   f.midX < b.width * 0.5, best.map({ f.maxX > $0.frame.maxX }) ?? true {
                    best = (v, f)
                }
            }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        guard let best else { return nil }
        // 外面的胶囊：往上第一个明显更宽、但不怎么更高的
        var cur = best.view.superview
        while let c = cur, c !== root {
            let f = c.convert(c.bounds, to: root)
            if f.height > best.frame.height * 1.8 || f.width > b.width * 0.5 { break }
            if f.width >= best.frame.width * 1.4 { return c }
            cur = c.superview
        }
        return best.view
    }

    /// 屏幕上实际看得见多少（一路往上乘透明度；动画中按正在显示的那个值）
    static func visibility(_ v: UIView, root: UIView) -> CGFloat {
        var a: CGFloat = 1
        var cur: UIView? = v
        while let c = cur {
            if c.isHidden { return 0 }
            a *= CGFloat(c.layer.presentation()?.opacity ?? c.layer.opacity)
            if c === root { break }
            cur = c.superview
        }
        return a
    }
}

/// 显示链的目标：弱引用（显示链强引用它的目标）
@MainActor
private final class ParallaxButtonTick: NSObject {
    weak var host: ParallaxPlayerHost?

    init(_ h: ParallaxPlayerHost) {
        host = h
    }

    @objc func tick(_ l: CADisplayLink) {
        guard let host else {
            l.invalidate()
            return
        }
        host.followChrome(at: l.timestamp)
    }
}

/// CuvenPlayerViewController 里挂的：系统播放器顶上那一排控件里一个玻璃圆钮；点了盖上视差观影那一页，画面交给那一层
@MainActor
final class ParallaxPlayerHost {
    private weak var vc: AVPlayerViewController?
    private var button: UIButton?
    private var host: UIHostingController<ParallaxMovieScreen>?
    private var link: CADisplayLink?
    private weak var anchor: UIView?
    private var anchorFoundOnce = false
    private var lastScan: CFTimeInterval = 0
    private let model = ParallaxMovieModel()
    /// 现在的播放器（半折面板那边也挂着同一个）
    var currentPlayer: (() -> AVPlayer?)?
    /// 半折面板在用：不开
    var blocked: (() -> Bool)?
    var onActiveChange: ((Bool) -> Void)?
    private(set) var active = false

    func install(in vc: AVPlayerViewController) {
        self.vc = vc
        // 和系统控件一样的玻璃圆钮（iOS 26 的 Liquid Glass）
        var cfg = UIButton.Configuration.glass()
        cfg.image = UIImage(systemName: "cube.transparent", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium))
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        let b = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in self?.start() })
        b.accessibilityLabel = "视差观影"
        b.frame = CGRect(x: 0, y: 0, width: 48, height: 48)
        b.alpha = 0
        vc.view.addSubview(b)
        button = b
        let l = CADisplayLink(target: ParallaxButtonTick(self), selector: #selector(ParallaxButtonTick.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// 每一帧：找到系统顶上那一组控件，按钮贴在它右边、跟着它显示 / 淡出
    fileprivate func followChrome(at now: CFTimeInterval) {
        guard let vc, let b = button, let root = vc.view else { return }
        guard !active, !b.isHidden else { return }
        if anchor?.window == nil || now - lastScan > 1 {
            lastScan = now
            let skip: [UIView] = [b, host?.view].compactMap { $0 }
            if let a = PlayerChromeAnchor.find(in: root, excluding: skip) {
                anchor = a
                anchorFoundOnce = true
            } else {
                anchor = nil
            }
        }
        if let a = anchor {
            let f = a.convert(a.bounds, to: root)
            let side = max(40, min(56, f.height))
            let frame = CGRect(x: f.maxX + 12, y: f.midY - side / 2, width: side, height: side)
            if b.frame != frame { b.frame = frame }
            let v = PlayerChromeAnchor.visibility(a, root: root)
            if abs(b.alpha - v) > 0.01 { b.alpha = v }
        } else if anchorFoundOnce {
            // 找到过、这会儿找不到：系统控件收起来了
            if b.alpha != 0 { b.alpha = 0 }
        } else {
            // 一直找不到（系统改了结构）：右边中间、一直显示
            let safe = root.safeAreaInsets
            let frame = CGRect(x: root.bounds.width - safe.right - 12 - 48, y: root.bounds.midY - 24, width: 48, height: 48)
            if b.frame != frame { b.frame = frame }
            if b.alpha != 1 { b.alpha = 1 }
        }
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
