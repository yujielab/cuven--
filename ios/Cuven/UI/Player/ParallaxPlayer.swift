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
// 名字叫 Cuven Optical Immersion（用户要求 2026-12-17）：上面这套（头部追踪 + 舒适光学系统 / 深度分层）。
// 同一天加过一个 Cuven Optics Lite（分隔线式的假 3D），后来用户要求「移除lite模式」，已经整个拿掉。
// 设置菜单精简（用户要求「移除绿色的选项」）：没有「重新校准」「左右反向」「上下反向」——开始追踪时自己校准，转屏、
// iPhone Duo 换摄像头时自己重新校准。深度分层标成「深度分层*(beta)」，打开时提示还在测试；杜比视界片源不接深度分层，那一项灰掉。
// 追踪（2026-12-17「直接完整的增强追踪」，HeadTracker.swift / HeadARSource.swift）：ARKit 面部追踪为主、Vision 后备；
// 设置里多一项「校准视线（7 点）」（GazeCalibrationView.swift），校准过以后深度分层把你正看着的东西放在屏幕那一层。
//
// 进出：系统播放器右边中间一个小按钮（立方体）。打开时照半折面板的做法——画面交给这一层、系统播放器放开播放器
// （同一时间只有一层画面，HDR 不乱），换成这里的简单控件；「退出视差」把播放器还给系统播放器。半折面板出来时视差自动关掉。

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
    /// 景深增强多强（深度分层：近处多一点局部对比和饱和、远处空气透视、近物旁的接触阴影；SpatialScene.metal）
    var pop: CGFloat {
        switch self {
        case .low: 0.4
        case .mid: 0.6
        case .high: 0.8
        case .immersive: 1.0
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

/// 强度、效果、全屏、显示深度图；本机记住。以前存过的「模式」（Lite）、「左右 / 上下反向」不再读（用户要求 2026-12-17 拿掉），
/// 下一次存的时候就从记录里去掉
@MainActor
@Observable
final class ParallaxSettings {
    static let shared = ParallaxSettings()

    var strength: ParallaxStrength { didSet { save() } }
    /// 空间场景（深度分层）：默认开；模型没下载时照样是窗户效果
    var spatial: Bool { didSet { save() } }
    /// 把深度图画出来（看深度估得准不准）
    var showDepth: Bool { didSet { save() } }
    /// 舒适光学系统「全屏」（用户要求 2026-12-17「允许在舒适光学时全屏」）：画面铺满屏幕、不留黑边，长出来的那一截裁掉
    var comfortFill: Bool { didSet { save() } }
    /// 轻微浮动（用户问「怎么让3D感更强 在手不动和头不动的情况下」）：头和手机都静着时，视点慢慢转一个小圈；默认开
    var drift: Bool { didSet { save() } }

    private static let key = "cuven_parallax"
    /// 设置的版本：2 起有「沉浸」档，旧版存的强度换成沉浸一次（用户要求全沉浸）
    private static let version = 2

    private init() {
        let d = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        let old = (d["v"] as? Int ?? 1) < Self.version
        strength = old ? .immersive : (ParallaxStrength(rawValue: d["strength"] as? String ?? "") ?? .immersive)
        spatial = d["spatial"] as? Bool ?? true
        showDepth = d["showDepth"] as? Bool ?? false
        comfortFill = d["comfortFill"] as? Bool ?? false
        drift = d["drift"] as? Bool ?? true
    }

    private func save() {
        UserDefaults.standard.set(["v": Self.version, "strength": strength.rawValue, "spatial": spatial, "showDepth": showDepth,
                                   "comfortFill": comfortFill, "drift": drift],
                                  forKey: Self.key)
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
    /// 四条边向内渐进的模糊（照 visionOS 窗口的边：越靠边越糊，画面像陷在一扇有厚度的窗后面；用户要求「边缘会有纵深感的向内渐近式模糊」）。
    /// 四块各管一条边、各带一个渐变遮罩（整块屏幕糊一遍太费，只糊边上那一条）。深度分层在着色器里自己糊，那时藏起来
    private let edgeBlurs: [UIVisualEffectView] = (0..<4).map { _ in UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark)) }
    private let edgeMasks: [CAGradientLayer] = (0..<4).map { _ in CAGradientLayer() }
    private var link: CADisplayLink?
    /// 显示链在跑（挂在窗口上）
    private var tracking = false
    /// 前置摄像头开着
    private var headOn = false
    private var hot = false
    private var lastRateCheck: CFTimeInterval = 0
    private var cur = CGPoint.zero
    private var curZ: CGFloat = 1
    /// 轻微浮动：上一帧的头、头和手机动得多快（平滑过，每秒）、静了多久、浮动用多少（0…1）、浮动走到哪了
    private var lastAim = CGPoint.zero
    private var motionLevel: CGFloat = 0
    private var stillFor: CFTimeInterval = 0
    private var driftWeight: CGFloat = 0
    private var driftClock: CFTimeInterval = 0
    private weak var player: AVPlayer?
    private var spatial: SpatialRenderer?
    private var spatialLive = false
    /// 这一集空间场景不行（杜比视界、拿不到帧、太热…）：换集以前不再试
    private var spatialRefused = false
    /// 要不要空间场景（设置开着、模型装好了）
    var wantsSpatial = false {
        didSet { if wantsSpatial != oldValue { syncSpatial() } }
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
        for (blur, mask) in zip(edgeBlurs, edgeMasks) {
            blur.isUserInteractionEnabled = false
            // 从边上（全糊）往里淡到透明，中间多一个停顿：越靠边越糊
            mask.colors = [UIColor.black.cgColor, UIColor.black.withAlphaComponent(0.55).cgColor, UIColor.clear.cgColor]
            mask.locations = [0, 0.35, 1]
            let holder = UIView()
            holder.layer.addSublayer(mask)
            blur.mask = holder
            addSubview(blur)
        }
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

    /// 前置摄像头跟着显示链开、关（这一页在屏幕上才追头）
    private func syncHead() {
        let want = tracking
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
        let want = wantsSpatial && !spatialRefused && window != nil && player != nil
        if want, spatial == nil {
            guard let url = DepthModelStore.shared.modelURL, let r = SpatialRenderer(layer: metalLayer, model: url) else {
                spatialRefused = true
                SpatialStatus.shared.show("这台设备开不了深度分层：先用舒适光学系统")
                return
            }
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
            for blur in edgeBlurs { blur.isHidden = true }
            playerLayer.player = nil
            SpatialStatus.shared.mode = .spatial
            Perf.log("parallax immersion live")
        case .failed(let why):
            spatialRefused = true
            SpatialStatus.shared.show(why)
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
        edges.isHidden = false
        CATransaction.commit()
        for blur in edgeBlurs { blur.isHidden = false }
        if playerLayer.player !== player {
            playerLayer.player = player
            if wasLive, let player { PlayerVideoSurface.resync(player) }
        }
        SpatialStatus.shared.mode = .window
    }

    /// 只有舒适光学系统在画的时候（没在准备也没在画深度分层）才铺满；别的时候照原样整幅放进屏幕。
    /// 用户点「全屏」时铺开 / 收回有 0.35 秒的过渡（AVPlayerLayer 的 videoGravity 能做隐式动画），模式切换时直接换
    private func syncGravity(animated: Bool = false) {
        let g: AVLayerVideoGravity = fill && spatial == nil ? .resizeAspectFill : .resizeAspect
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
        layoutEdgeBlur()
        apply()
        CATransaction.commit()
        if let o = window?.windowScene?.effectiveGeometry.interfaceOrientation { HeadTracker.shared.setOrientation(o) }
        HeadTracker.shared.noteScreen(bounds.size)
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

    /// 四条边的模糊各放在自己那条边上：带宽是短边的 7%
    private func layoutEdgeBlur() {
        let b = bounds
        let band = min(b.width, b.height) * 0.07
        let frames = [CGRect(x: 0, y: 0, width: b.width, height: band),
                      CGRect(x: 0, y: b.height - band, width: b.width, height: band),
                      CGRect(x: 0, y: 0, width: band, height: b.height),
                      CGRect(x: b.width - band, y: 0, width: band, height: b.height)]
        let directions: [(CGPoint, CGPoint)] = [(CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)), (CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)),
                                                (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)), (CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5))]
        for i in 0..<4 {
            let blur = edgeBlurs[i]
            blur.frame = frames[i]
            blur.mask?.frame = blur.bounds
            edgeMasks[i].frame = blur.bounds
            edgeMasks[i].startPoint = directions[i].0
            edgeMasks[i].endPoint = directions[i].1
        }
    }

    /// 显示链的一帧：往追踪到的位置靠（时间常数 15 毫秒：追踪那边已经按上屏的时刻推过了，这里只抹平 60 帧摄像头在 120 帧屏幕上的台阶；
    /// 以前是 25 毫秒）；空间场景开着时顺手取帧、画
    fileprivate func step(_ dt: CFTimeInterval, target: CFTimeInterval, frame: CFTimeInterval) {
        let t = HeadTracker.shared
        let k = CGFloat(1 - exp(-dt / 0.015))
        // 按这一帧上屏的时刻推过的头部位置（HeadTracker：头按速度往前推、手机转到哪用陀螺仪的）；静着时的小抖动压掉，
        // 追踪越稳死区越小。头和手机都静着时再加上轻微浮动
        let aim = Self.deadZone(t.predictedOffset(at: target), radius: Self.deadRadius(t.source))
        let goal = drift(aim, dt: dt, at: target)
        cur.x += (goal.x - cur.x) * k
        cur.y += (goal.y - cur.y) * k
        curZ += (t.distance - curZ) * k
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
            r.tick(host: target, dt: dt, frame: frame, head: cur, closeness: 1 - curZ, amount: s.strength.depthAmount,
                   debug: s.showDepth, bounds: bounds, scale: scale, gaze: t.gazeForRender(), look: t.gazeNow(), pop: s.strength.pop)
        }
        guard !spatialLive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply()
        CATransaction.commit()
    }

    /// 软死区：radius 以内按 smoothstep 压小（头静着时的细小抖动不带着画面晃），再往外照常
    private static func deadZone(_ p: CGPoint, radius: CGFloat) -> CGPoint {
        func f(_ v: CGFloat) -> CGFloat {
            let k = min(1, abs(v) / radius)
            return v * k * k * (3 - 2 * k)
        }
        return CGPoint(x: f(p.x), y: f(p.y))
    }

    /// 死区按追踪有多稳定：原深感 0.02（约 2.4 毫米）、面部追踪 0.035、摄像头关键点 0.06（以前一律 0.06）。
    /// 人从来不是完全不动的，头自然晃的那几毫米在稳的追踪上也带出一点真的视差，画面是「活的」
    private static func deadRadius(_ source: HeadTracker.Source?) -> CGFloat {
        switch source {
        case .some(.trueDepth): 0.02
        case .some(.faceTracking): 0.035
        default: 0.06
        }
    }

    /// 轻微浮动（用户问「怎么让3D感更强 在手不动和头不动的情况下」）：头和手机都静了 2 秒，视点慢慢转一个小圈
    /// （左右 9 秒、上下 13 秒一个来回，相当于头挪 2–3 厘米），近处、远处的层彼此滑开，人不动也看得出远近（动态深度效应；
    /// iOS 26 空间场景打开时那一下轻轻的晃动也是这个道理）。一动就淡掉（0.25 秒）、交回真的追踪；静下来再慢慢淡入（1.2 秒）。
    /// 刚切过镜头、镜头在大幅运动时按 SpatialRenderer.filmCalm 减弱；系统「减弱动态效果」开着时不浮；舒适光学系统（整幅一层）只浮一半
    private func drift(_ aim: CGPoint, dt: CFTimeInterval, at host: CFTimeInterval) -> CGPoint {
        let speed = hypot(aim.x - lastAim.x, aim.y - lastAim.y) / CGFloat(max(dt, 1e-3))
        lastAim = aim
        motionLevel += (speed - motionLevel) * CGFloat(1 - exp(-dt / 0.25))
        stillFor = motionLevel < 0.06 ? stillFor + dt : 0
        let want = ParallaxSettings.shared.drift && !UIAccessibility.isReduceMotionEnabled && stillFor > 2
        let goalWeight: CGFloat = want ? (spatial?.filmCalm(at: host) ?? 1) : 0
        let tau: CFTimeInterval = goalWeight > driftWeight ? 1.2 : 0.25
        driftWeight += (goalWeight - driftWeight) * CGFloat(1 - exp(-dt / tau))
        guard driftWeight > 0.001 else { return aim }
        driftClock += dt
        let amp: CGFloat = spatialLive ? 1 : 0.5
        let phase = driftClock * 2 * Double.pi
        let dx = 0.22 * CGFloat(sin(phase / 9)) * driftWeight * amp
        let dy = 0.10 * CGFloat(sin(phase / 13 + 1.1)) * driftWeight * amp
        return CGPoint(x: aim.x + dx, y: aim.y + dy)
    }

    private func apply() {
        let s = ParallaxSettings.shared
        let raw = cur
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
    /// 深度分层：设置开着、模型装好了、不是杜比视界片源
    let spatial: Bool
    /// 舒适光学系统「全屏」
    let fill: Bool

    func makeUIView(context: Context) -> ParallaxVideoView {
        let v = ParallaxVideoView()
        v.wantsSpatial = spatial
        v.fill = fill
        v.setPlayer(player)
        return v
    }

    func updateUIView(_ v: ParallaxVideoView, context: Context) {
        v.wantsSpatial = spatial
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

/// 视差的设置（菜单里）。用户要求 2026-12-17 精简：没有模式选择（Lite 拿掉了）、「重新校准」「左右反向」「上下反向」
struct ParallaxOptions: View {
    /// 这一集是杜比视界：深度分层不接，那一项灰掉
    let dolbyVision: Bool
    /// 打开视线校准（7 点）
    let calibrateGaze: () -> Void
    private let tracker = HeadTracker.shared
    private let settings = ParallaxSettings.shared
    private let store = DepthModelStore.shared
    private let spatial = SpatialStatus.shared

    var body: some View {
        Picker("强度", selection: Binding(get: { settings.strength }, set: { settings.strength = $0 })) {
            ForEach(ParallaxStrength.allCases) { Text($0.title).tag($0) }
        }
        Toggle(isOn: Binding(get: { settings.drift }, set: { settings.drift = $0 })) {
            Text("轻微浮动")
            Text("头和手都不动时，画面轻轻浮动，远近更明显")
        }
        effect
        if spatial.mode == .window {
            Toggle(isOn: Binding(get: { settings.comfortFill }, set: { settings.comfortFill = $0 })) {
                Text("全屏")
                Text("舒适光学会将画面铺满屏幕以提供沉浸效果")
            }
        }
        Section {
            // 视线校准（用户要求「直接完整的增强追踪」；GazeCalibrationView.swift）：下面一行写着用的哪一路追踪、眼睛离屏幕多远、校准过没有
            Button {
                calibrateGaze()
            } label: {
                Label {
                    Text("校准视线（7 点）")
                    Text(trackingSummary)
                } icon: {
                    Image(systemName: "eye")
                }
            }
        }
        if settings.spatial && !dolbyVision {
            depthModel
        }
    }

    /// 「原深感面部追踪 · 眼睛离屏幕约 38 厘米 · 视线已校准」
    private var trackingSummary: String {
        var parts: [String] = []
        if let s = tracker.source { parts.append(s.title) }
        if let cm = tracker.eyeDistanceCM { parts.append("眼睛离屏幕约 \(cm) 厘米") }
        parts.append(tracker.gazeCalibrated ? "视线已校准" : "视线未校准")
        return parts.joined(separator: " · ")
    }

    /// 效果二选一（用户要求「允许手动启用 舒适光学系统」）：深度分层，或者舒适光学系统（不分层、不要模型）。
    /// 深度分层还在测试，叫「深度分层*(beta)」（用户要求 2026-12-17）。杜比视界片源不接深度分层：那一项灰掉、勾在舒适光学系统上
    /// （存着的选择不动，换一部不是杜比视界的片子照旧）。两项是勾选的样子，一次只勾一个：点已经勾着的那一项不变。
    /// 选了深度分层但模型还没下载 / 这一集开不了时，照样自动退回舒适光学系统
    @ViewBuilder
    private var effect: some View {
        let depthOn = settings.spatial && !dolbyVision
        Section {
            Toggle(isOn: Binding(get: { depthOn }, set: { if $0 { settings.spatial = true } })) {
                Text(verbatim: "深度分层*(beta)")
                if dolbyVision {
                    Text("杜比视界片源不可用")
                }
            }
            .disabled(dolbyVision)
            Toggle(isOn: Binding(get: { !depthOn }, set: { if $0 { settings.spatial = false } })) {
                Text("舒适光学系统")
            }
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
    /// 这一集是杜比视界（深度分层不接）：播放器那边从片源信息、文件名知道的，或者轨道格式里写着的
    private(set) var dolbyVision = false
    /// 播放器那边说是不是杜比视界（CuvenPlayerViewController.parallax.dolbyVision，PlayerCoordinator 给）
    @ObservationIgnored var dolbyHint: (() -> Bool)?
    @ObservationIgnored private weak var dolbyCheckedItem: AVPlayerItem?
    @ObservationIgnored private var dolbyCheckedAt: CFTimeInterval = 0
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
        dolbyCheckedItem = nil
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
        // 杜比视界：换了一集马上看，同一集两秒看一次（片源信息、轨道格式可能晚一点才有）
        let item = p.currentItem
        let now = CACurrentMediaTime()
        if item !== dolbyCheckedItem || now - dolbyCheckedAt > 2 {
            dolbyCheckedItem = item
            dolbyCheckedAt = now
            let dv = (dolbyHint?() ?? false) || (item.map { SpatialRenderer.isDolbyVision($0) } ?? false)
            if dv != dolbyVision { dolbyVision = dv }
        }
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
    /// 深度分层*(beta) 的提示（打开深度分层时提一次，8 秒后收起；关掉再打开再提）
    @State private var betaHint = false
    @State private var betaHintShown = false
    @State private var betaHintTask: Task<Void, Never>?
    /// 视线校准页盖着；校准前在放的话，完了接着放
    @State private var gazeCalibrating = false
    @State private var resumeAfterGaze = false
    private let settings = ParallaxSettings.shared
    private let tracker = HeadTracker.shared
    private let store = DepthModelStore.shared
    private let spatial = SpatialStatus.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ParallaxSurface(player: model.player, spatial: settings.spatial && store.state == .ready && !model.dolbyVision,
                            fill: settings.comfortFill)
                .ignoresSafeArea()
            // 点画面：叫出 / 收起控件
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture {
                    chrome.toggle()
                    if chrome { scheduleHide() }
                }
            // 控件后面那一条：从屏幕边往里渐进的模糊（照 visionOS / iOS 26 的边缘效果），控件像浮在画面前面，底下的字幕也更清楚。
            // 钉在窗口的边上，不跟着控件那一层挪
            ZStack {
                if chrome {
                    VStack(spacing: 0) {
                        edgeFade(fromTop: true)
                            .frame(height: 118)
                        Spacer(minLength: 0)
                        edgeFade(fromTop: false)
                            .frame(height: 150)
                    }
                    .transition(.opacity)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.25), value: chrome)
            // 浮在玻璃前面的一层：和画面反着挪；iPhone Duo 的摄像头那一块让开
            GeometryReader { proxy in
                let cam = CameraClearance.insets(in: proxy)
                VStack(spacing: 0) {
                    if chrome { topBar }
                    Spacer(minLength: 8)
                    if showPrompt {
                        modelCard
                    } else if betaHint {
                        betaCard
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
            if gazeCalibrating {
                GazeCalibrationView { endGazeCalibration() }
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: tracker.status) { maybeComfortHint() }
        .onChange(of: spatial.mode) {
            // 深度分层没开成、退回舒适光学系统：测试提示收起，中间那一块让给退回的原因
            if spatial.mode == .window { hideBetaHint() }
            maybeBetaHint()
            maybeComfortHint()
        }
        // 手动换成舒适光学系统：再提一次那句说明；手动打开深度分层：再提一次还在测试
        .onChange(of: settings.spatial) {
            if settings.spatial {
                betaHintShown = false
            } else {
                comfortHintShown = false
                hideBetaHint()
            }
            maybeBetaHint()
            maybeComfortHint()
        }
        .onChange(of: model.dolbyVision) { dolbyNote() }
        .onAppear {
            scheduleHide()
            dolbyNote()
        }
        .onDisappear {
            hideTask?.cancel()
            betaHintTask?.cancel()
        }
    }

    /// 控件反着挪多少
    private var front: CGSize {
        let h = tracker.offset
        let k = settings.strength.front
        return CGSize(width: -h.x * k, height: -h.y * k)
    }

    private var showPrompt: Bool {
        settings.spatial && store.state != .ready && !promptDismissed && !model.dolbyVision
    }

    private var title: String {
        switch spatial.mode {
        case .spatial: return "Cuven Optical Immersion"
        case .preparing: return "Cuven Optical Immersion · 正在准备深度分层"
        case .window: return "Cuven Optical Immersion · 舒适光学系统"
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
            // 深度分层在准备 / 在画：一键切回舒适光学系统（用户要求「允许切回舒适光学系统」；以前要打开设置）。
            // 切回以后这个位置换成「全屏」，两颗不会同时出现
            if spatial.mode == .preparing || spatial.mode == .spatial {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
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
            if spatial.mode == .window {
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
                .accessibilityHint(settings.comfortFill ? "整幅画面放回屏幕里" : "舒适光学会将画面铺满屏幕以提供沉浸效果")
                .transition(.opacity)
            }
            Menu {
                ParallaxOptions(dolbyVision: model.dolbyVision, calibrateGaze: { beginGazeCalibration() })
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

    /// 一条从边往里渐进的模糊：材质的模糊 + 渐变遮罩（边上全糊、往里淡掉），暗色
    private func edgeFade(fromTop: Bool) -> some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .environment(\.colorScheme, .dark)
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0),
                                       .init(color: .black.opacity(0.55), location: 0.4),
                                       .init(color: .clear, location: 1)],
                               startPoint: fromTop ? .top : .bottom, endPoint: fromTop ? .bottom : .top)
            }
    }

    /// 视线校准（菜单里）：先停下片子、收起控件，盖上校准页；完了接着放
    private func beginGazeCalibration() {
        resumeAfterGaze = model.playing
        if model.playing { model.togglePlay() }
        hideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.25)) {
            chrome = false
            gazeCalibrating = true
        }
    }

    private func endGazeCalibration() {
        withAnimation(.easeInOut(duration: 0.25)) { gazeCalibrating = false }
        if resumeAfterGaze, !model.playing { model.togglePlay() }
        resumeAfterGaze = false
    }

    /// 舒适光学系统开着、头部追踪校准好了：提一句它是怎么来的（用户要求的说法）
    private func maybeComfortHint() {
        guard !comfortHintShown, spatial.mode == .window, tracker.status == .tracking, !showPrompt else { return }
        comfortHintShown = true
        withAnimation(.easeInOut(duration: 0.25)) { comfortHint = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.easeInOut(duration: 0.3)) { comfortHint = false }
        }
    }

    /// 深度分层打开（在准备 / 在画）：提示一次还在测试（用户要求 2026-12-17 的说法），8 秒后收起
    private func maybeBetaHint() {
        guard !betaHintShown, settings.spatial, spatial.mode == .preparing || spatial.mode == .spatial else { return }
        betaHintShown = true
        withAnimation(.easeInOut(duration: 0.25)) { betaHint = true }
        betaHintTask?.cancel()
        betaHintTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) { betaHint = false }
        }
    }

    private func hideBetaHint() {
        betaHintTask?.cancel()
        betaHintTask = nil
        guard betaHint else { return }
        withAnimation(.easeInOut(duration: 0.2)) { betaHint = false }
    }

    /// 杜比视界片源、设置里选着深度分层：说一声为什么是舒适光学系统（深度分层不接杜比视界，和以前深度渲染器自己退回时同一句）
    private func dolbyNote() {
        guard model.dolbyVision, settings.spatial else { return }
        SpatialStatus.shared.show("杜比视界片源：先用舒适光学系统")
    }

    private var betaCard: some View {
        VStack(spacing: 6) {
            Text(verbatim: "深度分层*(beta)")
                .font(.system(size: 15, weight: .semibold))
            Text("深度分层目前在测试阶段，打开会有画面不稳定和错误产生，并且设备可能会发热。")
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
            Text("按画面里的远近把前景和背景分开：头一动，前后错开，近处的东西像浮在屏幕外面。照 Apple 空间场景的做法，全部在这台设备上算。要先下载一个深度模型（\(DepthModelStore.sizeLabel)，只下载一次）。")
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

/// CuvenPlayerViewController 里挂的：系统播放器顶上那一排控件里一个玻璃圆钮；点了盖上视差观影那一页，画面交给那一层。
/// 每次播放时按钮下面挂一个新功能提示气泡（用户要求 2026-12-17，ParallaxTip.swift）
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
    /// 按钮下面的新功能提示气泡（ParallaxTip.swift；每次播放都出，点了「不再提醒」才不出）
    private lazy var tip = ParallaxFeatureTip()
    /// 现在的播放器（半折面板那边也挂着同一个）
    var currentPlayer: (() -> AVPlayer?)?
    /// 半折面板在用：不开
    var blocked: (() -> Bool)?
    /// 这部片子是不是杜比视界（PlayerCoordinator 按片源信息、文件名给）：视差那一页的深度分层不接
    var dolbyVision: (() -> Bool)?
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
        guard !active, !b.isHidden else {
            tip.conceal()
            return
        }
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
            // 提示气泡：加载画面拿掉了、第一帧出来了才出
            let ready = root.window != nil && vc.isReadyForDisplay && !PlayerLoadingOverlay.shared.isShowing
            tip.follow(button: frame, visibility: v, ready: ready, item: currentPlayer?()?.currentItem, in: vc, now: now)
        } else if anchorFoundOnce {
            // 找到过、这会儿找不到：系统控件收起来了
            if b.alpha != 0 { b.alpha = 0 }
            tip.conceal()
        } else {
            tip.conceal()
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
        tip.bringToFront(in: v)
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
        // 点了立方体按钮：这一次播放不再提示（下一次播放照样提示，只有「不再提醒」才以后都不出）
        tip.close(animated: false)
        model.dolbyHint = { [weak self] in self?.dolbyVision?() ?? false }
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
