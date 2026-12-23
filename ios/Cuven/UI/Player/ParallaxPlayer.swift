import AVFoundation
import AVKit
import SwiftUI
import UIKit

// MARK: - 视差观影（Head-Coupled Perspective；用户要求 2026-12-16「做第一步原型」，只接电影播放器）
//
// 把屏幕当成一扇窗：整幅画面是窗外的一层，控件是贴在玻璃前面的一层，跟着头的位置做透视（头部追踪见 Core/HeadTracker.swift）：
// · 画面在玻璃后面：头往左，画面跟着往左挪（远处的东西跟着人走）；凑近时画面缩一点（像凑近窗户看得更多）；
//   为了挪的时候边上不露黑，画面先放大一圈（强度：弱 6% … 沉浸 22%）；
// · 控件浮在玻璃前面：和画面反着挪几个点，两层一错开就有前后的感觉；
// · 四边一圈暗边像窗框，四条边向内渐进的模糊，画面像是陷在屏幕后面；
// · 平滑：追踪一秒 60 次，显示链按 60–120 帧往目标靠，不跳。
// 名字叫 Cuven Optical Immersion，效果叫「舒适光学系统」（用户要求 2026-12-17「舒适光学系统就是窗户效果」）：离屏幕越近，
// 同样挪头错开得越多（看窗外的几何）；四边的「窗框内侧」跟着头露出来。字幕由这一页自己画（AVPlayerItemLegibleOutput）。
// 拿掉过的：Cuven Optics Lite（分隔线式假 3D，用户要求「移除lite模式」）、深度分层（按深度模型拆前景背景，用户要求「移除深度分层模式」）。
//
// 用户要求 2026-12-17「移除深度分层模式，其他全部实现」（让 3D 感更强的几条），都在舒适光学系统上：
// · 画面破框（人像抠图见 Core/ParallaxMatte.swift）：画面里的人走到边上时，窗框的暗边、边上的模糊、玻璃反光在人那里让开，
//   人像伸出了窗外。以前 Lite 的破框闪、抖（用户提醒），这次：只在四边那一窄条起作用、人本来就在画面里显示着；只用系统为视频做的
//   人像抠图、每一帧用正在显示的那一帧；抠图按时间平滑、边很软；破框的强弱慢慢淡入淡出、有迟滞；切镜头、大特写、人太小时整体淡掉；
// · 单眼模式（HeadTracker.swift）：闭上一只眼，视点换到睁着的那只眼；
// · 字幕和按钮浮在画面前面：影子落在画面上，头一动跟着画面错开；
// · 跟着视线对焦：校准过视线、正盯着一处时，看人时背景微微虚，看背景时人微微虚（同一张人像抠图）；
// · 玻璃反光：画面边上的「玻璃」按房间里主光源的方向反光（ARKit 从脸上的明暗估），头一动、设备一转，反光跟着走；
// · iPad Pro（M 系列芯片的 iPad）抠人更精细：抠图的分辨率更高。
// iPhone Duo（用户提醒「注意iPhone Duo内外屏的摄像头位置」）：摄像头怎么选、画面怎么转见 HeadTracker.swift；
// 内屏的摄像头开着时屏上多出一块保留区，外屏的一直在角上，这一页的控件按 reservedRegions(kind: .occlusion) 让开（CameraClearance）。
// 设置菜单（用户要求精简）：没有「重新校准」「左右反向」「上下反向」——开始追踪时自己校准，转屏、iPhone Duo 换摄像头时自己重新校准。
//
// 进出：系统播放器顶上那一排控件里的立方体按钮。打开时照半折面板的做法——画面交给这一层、系统播放器放开播放器
// （同一时间只有一层画面，HDR、杜比视界照原样），换成这里的简单控件；「退出 3D 光学重建」把播放器还给系统播放器。半折面板出来时视差自动关掉。

/// 强度（用户要求「我要全沉浸3D」：加了「沉浸」档并设成默认，各档的视差量也比第 1 版大了约 4 倍）
enum ParallaxStrength: String, CaseIterable, Identifiable {
    case low, mid, high, immersive

    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: L("弱", "strength")
        case .mid: L("中")
        case .high: L("强", "strength")
        case .immersive: L("沉浸")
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

/// 强度、全屏、跟着视线对焦；本机记住。轻微浮动、画面破框、单眼模式、玻璃反光一直开着、不能关
/// （用户要求 2026-12-18「移除设置不再允许关闭」，以前存过的开关不再读）。以前存过的「模式」（Lite）、「左右 / 上下反向」、
/// 深度分层的开关、「显示深度图」不再读（用户要求拿掉），下一次存的时候就从记录里去掉
@MainActor
@Observable
final class ParallaxSettings {
    static let shared = ParallaxSettings()

    var strength: ParallaxStrength { didSet { save() } }
    /// 舒适光学系统「全屏」（用户要求 2026-12-17「允许在舒适光学时全屏」）：画面铺满屏幕、不留黑边，长出来的那一截裁掉
    var comfortFill: Bool { didSet { save() } }
    /// 轻微浮动（用户问「怎么让3D感更强 在手不动和头不动的情况下」）：头和手机都静着时，视点慢慢转一个小圈。一直开着
    var drift: Bool { true }
    /// 画面破框：人走到画面边上时压在窗框上面。一直开着
    var breakout: Bool { true }
    /// 单眼模式：闭上一只眼时，视点换到睁着的那只眼。一直开着
    var mono: Bool { true }
    /// 玻璃反光：画面边上的玻璃按房间里的灯反光。一直开着
    var glare: Bool { true }
    /// 跟着视线对焦：校准过视线后，没在看的那一层微微虚；默认开
    var gazeFocus: Bool { didSet { save() } }

    private static let key = "cuven_parallax"
    /// 设置的版本：2 起有「沉浸」档，旧版存的强度换成沉浸一次（用户要求全沉浸）
    private static let version = 2

    private init() {
        let d = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        let old = (d["v"] as? Int ?? 1) < Self.version
        strength = old ? .immersive : (ParallaxStrength(rawValue: d["strength"] as? String ?? "") ?? .immersive)
        comfortFill = d["comfortFill"] as? Bool ?? false
        gazeFocus = d["gazeFocus"] as? Bool ?? true
    }

    private func save() {
        UserDefaults.standard.set(["v": Self.version, "strength": strength.rawValue, "comfortFill": comfortFill, "gazeFocus": gazeFocus],
                                  forKey: Self.key)
    }
}

/// 画面最下面一小条字（几秒后自己消失），留给偶尔要说一声的事（单眼模式那一句按用户要求「不再提醒」拿掉了）
@MainActor
@Observable
final class ParallaxNote {
    static let shared = ParallaxNote()

    private(set) var text: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func show(_ t: String, seconds: Double = 3) {
        text = t
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: t)
        }
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            ParallaxNote.shared.text = nil
        }
    }
}

/// 深度分层拿掉以后（用户要求「移除深度分层模式」）：以前下载到本机的深度模型（约 50 MB）删掉，省空间。每次启动看一次，在后台删
@MainActor
enum ParallaxLegacy {
    private static var cleaned = false

    static func removeDepthModel() {
        guard !cleaned else { return }
        cleaned = true
        Task.detached(priority: .background) {
            let fm = FileManager.default
            guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
            let folder = base.appendingPathComponent("Models", isDirectory: true)
            let name = "depth-anything-v2-small-f16"
            for leftover in ["\(name).mlmodelc", "\(name).ok"] {
                let url = folder.appendingPathComponent(leftover)
                if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
            }
            if let rest = try? fm.contentsOfDirectory(atPath: folder.path), rest.isEmpty { try? fm.removeItem(at: folder) }
        }
    }
}

// MARK: 画面那一层

/// 窗外的那一层：AVPlayerLayer 整张按头的位置挪、缩；四边一圈暗边当窗框、四条边向内渐进的模糊、边上那一圈玻璃反光。
/// 画面破框、跟着视线对焦按人像抠图（ParallaxMatte）：窗框、模糊、反光在人那里让开；对焦时只虚没在看的那一层。
/// 挂到窗口上就开始追踪头部，摘下来就停
final class ParallaxVideoView: UIView {
    let playerLayer = AVPlayerLayer()
    /// 窗框的暗边（四条渐变）。遮罩是「人那里挖空」（画面破框）
    private let edges = CALayer()
    private let edgesHole = CALayer()
    /// 四条边向内渐进的模糊（照 visionOS 窗口的边：越靠边越糊，画面像陷在一扇有厚度的窗后面；用户要求「边缘会有纵深感的向内渐近式模糊」）。
    /// 四块各管一条边、各带一个渐变遮罩（整块屏幕糊一遍太费，只糊边上那一条）；渐变遮罩再套一层「人那里挖空」（画面破框）
    private let edgeBlurs: [UIVisualEffectView] = (0..<4).map { _ in UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark)) }
    private let edgeMasks: [CAGradientLayer] = (0..<4).map { _ in CAGradientLayer() }
    private let blurHoles: [CALayer] = (0..<4).map { _ in CALayer() }
    /// 跟着视线对焦：一整块模糊，遮罩只露出没在看的那一层（看人时是背景，看背景时是人），最多露 55%
    private let focusBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let focusMask = CALayer()
    /// 玻璃反光：一大片柔和的白色径向渐变，只在四边那一圈显出来（glareRing）；人那里挖空（人在玻璃前面）。
    /// 挖空的遮罩在画面外面也要是实的（反光在玻璃上，不管下面是不是黑边）：画面那一块用抠图，四周四块补实
    private let glareLayer = CALayer()
    private let glareHole = CALayer()
    private let glareHoleImage = CALayer()
    private let glareHolePads: [CALayer] = (0..<4).map { _ in CALayer() }
    private let glareBand = CALayer()
    private let glareRing = CALayer()
    private let glare = CAGradientLayer()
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
    /// 画面这会儿实际画在哪（这一层的坐标）：挖空、对焦的遮罩按它摆
    private var videoShown = CGRect.zero
    /// 人像抠图（画面破框、对焦用；两样都用不上时不开，不取帧、不算）
    private var matte: ParallaxMatte?
    private var person: ParallaxMatte.Mask?
    private var maskVersion = 0
    private var maskAt: CFTimeInterval = 0
    private var cutAt: CFTimeInterval = 0
    /// 画面破框：人的大小合适时开（带迟滞），强弱 0…1 慢慢变；上一次做挖空图时用的抠图、强弱
    private var breakOn = false
    private var breakS: CGFloat = 0
    private var builtBreak: (version: Int, strength: CGFloat) = (-1, -1)
    /// 跟着视线对焦：强弱、看的是不是人、要换成什么（稳 0.3 秒才换，换的时候先淡出）、最近一次看到视线、上一次做图时的状态
    private var focusS: CGFloat = 0
    private var focusOnPerson = true
    private var focusPending: Bool?
    private var focusPendingSince: CFTimeInterval = 0
    private var focusSeenAt: CFTimeInterval = 0
    private var builtFocus: (version: Int, strength: CGFloat, person: Bool) = (-1, -1, true)
    /// 舒适光学系统「全屏」：画面铺满（ParallaxSettings.comfortFill）
    var fill = false {
        didSet { if fill != oldValue { syncGravity(animated: true) } }
    }

    /// 正接着播放器的那一层：退出视差时马上放开播放器（不等 SwiftUI 拆这一层），系统播放器接回去时同一时间只有一层接着播放器
    private static weak var current: ParallaxVideoView?

    static func releaseCurrent() {
        current?.setPlayer(nil)
    }

    /// iPad Pro（M 系列芯片的 iPad，内存 8 GB 起）：抠图分辨率更高（用户要求的「iPad Pro 抠人更精细」）
    private static let fineMatte = UIDevice.current.userInterfaceIdiom == .pad && ProcessInfo.processInfo.physicalMemory >= 7_500_000_000
    /// 屏幕上一米大约多少点（按每英寸 160 点）
    private static let pointsPerMeter = 160 / 0.0254

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
        // 对焦的模糊：在画面上面、窗框下面
        focusBlur.isUserInteractionEnabled = false
        focusBlur.isHidden = true
        let focusHolder = UIView()
        focusHolder.layer.addSublayer(focusMask)
        focusBlur.mask = focusHolder
        addSubview(focusBlur)
        for _ in 0..<4 {
            let g = CAGradientLayer()
            g.colors = [UIColor.black.withAlphaComponent(0.6).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
            edges.addSublayer(g)
        }
        Self.solid(edgesHole)
        edges.mask = edgesHole
        layer.addSublayer(edges)
        for i in 0..<4 {
            let blur = edgeBlurs[i]
            let gradient = edgeMasks[i]
            blur.isUserInteractionEnabled = false
            // 从边上（全糊）往里淡到透明，中间多一个停顿：越靠边越糊
            gradient.colors = [UIColor.black.cgColor, UIColor.black.withAlphaComponent(0.55).cgColor, UIColor.clear.cgColor]
            gradient.locations = [0, 0.35, 1]
            Self.solid(blurHoles[i])
            gradient.mask = blurHoles[i]
            let holder = UIView()
            holder.layer.addSublayer(gradient)
            blur.mask = holder
            addSubview(blur)
        }
        // 玻璃反光：最上面一层
        glare.type = .radial
        glare.colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0.35).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
        glare.locations = [0, 0.35, 1]
        glare.startPoint = CGPoint(x: 0.5, y: 0.5)
        glare.endPoint = CGPoint(x: 1, y: 1)
        glare.opacity = 0
        glareBand.addSublayer(glare)
        for _ in 0..<4 {
            let g = CAGradientLayer()
            g.colors = [UIColor.black.cgColor, UIColor.black.withAlphaComponent(0).cgColor]
            glareRing.addSublayer(g)
        }
        glareBand.mask = glareRing
        glareLayer.addSublayer(glareBand)
        Self.solid(glareHoleImage)
        glareHole.addSublayer(glareHoleImage)
        for pad in glareHolePads {
            pad.backgroundColor = UIColor.black.cgColor
            glareHole.addSublayer(pad)
        }
        glareLayer.mask = glareHole
        layer.addSublayer(glareLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setPlayer(_ p: AVPlayer?) {
        guard p !== player else { return }
        player = p
        if p != nil { Self.current = self }
        playerLayer.player = p
        // 抠图的输出先挂上，下面那一跳之后帧马上开始来
        syncMatte(resync: false)
        matte?.attach(p)
        if let p { PlayerVideoSurface.resync(p) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startTracking() } else { stopTracking() }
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

    // MARK: 人像抠图

    /// 要不要抠人：画面破框开着，或者跟着视线对焦开着、视线校准过
    private var matteWanted: Bool {
        let s = ParallaxSettings.shared
        return player != nil && (s.breakout || (s.gazeFocus && HeadTracker.shared.gazeCalibrated))
    }

    /// resync：中途打开时原地精确跳一下，帧马上开始来（打开视差时 setPlayer 自己会跳一次，那时不跳）
    private func syncMatte(resync: Bool) {
        let want = matteWanted
        if want, matte == nil {
            let m = ParallaxMatte(fine: Self.fineMatte)
            m.onMask = { [weak self] mk in self?.received(mk) }
            matte = m
            m.attach(player)
            if resync, let p = player { PlayerVideoSurface.resync(p) }
        } else if !want, let m = matte {
            m.detach()
            matte = nil
            person = nil
            maskVersion += 1
        }
    }

    private func received(_ m: ParallaxMatte.Mask) {
        person = m
        maskVersion += 1
        maskAt = CACurrentMediaTime()
        // 切镜头、拖进度条：破框先藏起来（新镜头头几张的抠图不稳），再慢慢出来
        if m.cut {
            cutAt = maskAt
            breakS = 0
        }
    }

    /// 「全屏」时铺满；点「全屏」时铺开 / 收回有 0.35 秒的过渡（AVPlayerLayer 的 videoGravity 能做隐式动画）
    private func syncGravity(animated: Bool = false) {
        let g: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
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
        edges.frame = bounds
        focusBlur.frame = bounds
        focusBlur.mask?.frame = focusBlur.bounds
        glareLayer.frame = bounds
        glareHole.frame = bounds
        glareBand.frame = bounds
        glareRing.frame = bounds
        layoutGlareRing()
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

    /// 反光只在四边那一圈（短边的 10%）：四条从边上往里淡掉的渐变
    private func layoutGlareRing() {
        let b = bounds
        let band = min(b.width, b.height) * 0.1
        let specs: [(CGRect, CGPoint, CGPoint)] = [
            (CGRect(x: 0, y: 0, width: b.width, height: band), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
            (CGRect(x: 0, y: b.height - band, width: b.width, height: band), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)),
            (CGRect(x: 0, y: 0, width: band, height: b.height), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: b.width - band, y: 0, width: band, height: b.height), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5)),
        ]
        for (g, s) in zip(glareRing.sublayers ?? [], specs) {
            guard let g = g as? CAGradientLayer else { continue }
            g.frame = s.0
            g.startPoint = s.1
            g.endPoint = s.2
        }
    }

    /// 显示链的一帧：往追踪到的位置靠（时间常数 15 毫秒：追踪那边已经按上屏的时刻推过了，这里只抹平 60 帧摄像头在 120 帧屏幕上的台阶）；
    /// 顺手取帧抠人、更新破框、对焦、反光
    fileprivate func step(_ dt: CFTimeInterval, target: CFTimeInterval) {
        let t = HeadTracker.shared
        let s = ParallaxSettings.shared
        t.monocularEnabled = s.mono
        let k = CGFloat(1 - exp(-dt / 0.015))
        // 按这一帧上屏的时刻推过的头部位置（HeadTracker：头按速度往前推、手机转到哪用陀螺仪的）；静着时的小抖动压掉，
        // 追踪越稳死区越小。头和手机都静着时再加上轻微浮动
        let aim = Self.deadZone(t.predictedOffset(at: target), radius: Self.deadRadius(t.source))
        let goal = drift(aim, dt: dt)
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
        syncMatte(resync: true)
        matte?.tick(host: target)
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateBreakout(dt: dt, now: now)
        apply()
        updateFocus(dt: dt, now: now)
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

    /// 死区按追踪有多稳定：原深感 0.02（约 2.4 毫米）、面部追踪 0.035、摄像头关键点 0.06。
    /// 人从来不是完全不动的，头自然晃的那几毫米在稳的追踪上也带出一点真的视差，画面是「活的」
    private static func deadRadius(_ source: HeadTracker.Source?) -> CGFloat {
        switch source {
        case .some(.trueDepth): 0.02
        case .some(.faceTracking): 0.035
        default: 0.06
        }
    }

    /// 轻微浮动（用户问「怎么让3D感更强 在手不动和头不动的情况下」）：头和手机都静了 2 秒，视点慢慢转一个小圈
    /// （左右 9 秒、上下 13 秒一个来回），人不动也看得出远近（动态深度效应）。一动就淡掉（0.25 秒）、交回真的追踪；
    /// 静下来再慢慢淡入（1.2 秒）。刚切过镜头（抠人那一路看得出来时）弱一些；系统「减弱动态效果」开着时不浮；整幅一层只浮一半
    private func drift(_ aim: CGPoint, dt: CFTimeInterval) -> CGPoint {
        let speed = hypot(aim.x - lastAim.x, aim.y - lastAim.y) / CGFloat(max(dt, 1e-3))
        lastAim = aim
        motionLevel += (speed - motionLevel) * CGFloat(1 - exp(-dt / 0.25))
        stillFor = motionLevel < 0.06 ? stillFor + dt : 0
        let want = ParallaxSettings.shared.drift && !UIAccessibility.isReduceMotionEnabled && stillFor > 2
        let calm: CGFloat = matte != nil && CACurrentMediaTime() - cutAt < 1.2 ? 0.3 : 1
        let goalWeight: CGFloat = want ? calm : 0
        let tau: CFTimeInterval = goalWeight > driftWeight ? 1.2 : 0.25
        driftWeight += (goalWeight - driftWeight) * CGFloat(1 - exp(-dt / tau))
        guard driftWeight > 0.001 else { return aim }
        driftClock += dt
        let amp: CGFloat = 0.5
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
        // 画面实际画在哪：挖空、对焦的遮罩都按它摆（每一帧跟着画面挪，不会错开）
        let v = shownVideoRect()
        videoShown = v
        edgesHole.frame = v
        for i in 0..<4 {
            let f = edgeBlurs[i].frame
            blurHoles[i].frame = v.offsetBy(dx: -f.minX, dy: -f.minY)
        }
        focusMask.frame = v
        layoutGlareHole(v)
        updateGlare()
    }

    /// 画面在这一层里实际画在哪：AVPlayerLayer 的 videoRect（层自己的坐标）按层的缩放、平移换过来；还不知道片子尺寸时按整块
    private func shownVideoRect() -> CGRect {
        let b = playerLayer.bounds
        var r = playerLayer.videoRect
        if r.width < 1 || r.height < 1 { r = b }
        let t = playerLayer.affineTransform()
        let p = playerLayer.position
        // 层的锚点在中间：先按中心缩放、再平移
        let x = p.x + t.a * (r.minX - b.midX) + t.tx
        let y = p.y + t.d * (r.minY - b.midY) + t.ty
        return CGRect(x: x, y: y, width: r.width * t.a, height: r.height * t.d)
    }

    /// 反光的挖空遮罩：画面那一块是抠图，画面外面（黑边）四块补实
    private func layoutGlareHole(_ v: CGRect) {
        let b = bounds
        glareHoleImage.frame = v
        let top = max(0, v.minY)
        let bottom = max(0, b.height - v.maxY)
        let left = max(0, v.minX)
        let right = max(0, b.width - v.maxX)
        let midY = max(0, v.minY)
        let midH = max(0, min(b.height, v.maxY) - midY)
        glareHolePads[0].frame = CGRect(x: 0, y: 0, width: b.width, height: top)
        glareHolePads[1].frame = CGRect(x: 0, y: b.height - bottom, width: b.width, height: bottom)
        glareHolePads[2].frame = CGRect(x: 0, y: midY, width: left, height: midH)
        glareHolePads[3].frame = CGRect(x: b.width - right, y: midY, width: right, height: midH)
    }

    /// 玻璃反光：屏幕当成一块玻璃，房间里的主光源（HeadTracker.glareLight）照上去，从眼睛看过去亮在哪：
    /// 光走的方向 d、眼睛在 (ex, ey)、离屏幕 z，亮点在 (ex, ey) − z·(dx, dy) / (−dz)。头一动、设备一转，亮点跟着走；
    /// 只在四边那一圈显出来（glareRing），亮点离屏幕越近越亮；房间暗就淡
    private func updateGlare() {
        guard ParallaxSettings.shared.glare, bounds.width > 1 else {
            if glare.opacity != 0 { glare.opacity = 0 }
            return
        }
        let t = HeadTracker.shared
        let light = t.glareLight()
        let d = light.dir
        guard d.z < -0.05 else {
            glare.opacity = 0
            return
        }
        let ex = Double(cur.x) * 0.12
        let eyUp = -Double(cur.y) * 0.12
        let z = t.eyeDistanceM
        let px = ex - z * d.x / -d.z
        let pyUp = eyUp - z * d.y / -d.z
        let b = bounds
        let diag = Double(hypot(b.width, b.height))
        var dx = px * Self.pointsPerMeter
        var dy = -pyUp * Self.pointsPerMeter
        let off = hypot(dx, dy)
        let reach = 0.6 * diag
        if off > reach {
            dx *= reach / off
            dy *= reach / off
        }
        let near = exp(-off / max(diag, 1))
        let r = CGFloat(diag * 0.9)
        glare.frame = CGRect(x: b.midX + CGFloat(dx) - r, y: b.midY + CGFloat(dy) - r, width: 2 * r, height: 2 * r)
        glare.opacity = Float(light.level * (0.10 + 0.16 * near))
    }

    /// 画面破框：人的大小合适（占画面 1.2%–45%，带迟滞）、抠图是新的、离上次切镜头 0.25 秒以上，才让窗框、模糊、反光在人那里让开；
    /// 强弱慢慢变（出来 0.35 秒、收 0.2 秒），不会一帧有一帧没有。抠图换了、强弱变了不少才重做挖空图
    private func updateBreakout(dt: CFTimeInterval, now: CFTimeInterval) {
        var want = false
        if ParallaxSettings.shared.breakout, let m = person {
            let cov = m.coverage
            if breakOn {
                if cov < 0.006 || cov > 0.6 { breakOn = false }
            } else if cov > 0.012, cov < 0.45 {
                breakOn = true
            }
            let stale = (player?.rate ?? 0) != 0 && now - maskAt > 0.5
            want = breakOn && !stale && now - cutAt > 0.25
        } else {
            breakOn = false
        }
        let goal: CGFloat = want ? 1 : 0
        let tau: CFTimeInterval = goal > breakS ? 0.35 : 0.2
        breakS += (goal - breakS) * CGFloat(1 - exp(-dt / tau))
        if breakS < 0.005 { breakS = 0 }
        let rebuild = breakS == 0
            ? builtBreak.strength != 0
            : (maskVersion != builtBreak.version || abs(breakS - builtBreak.strength) > 0.03 || builtBreak.strength <= 0)
        guard rebuild else { return }
        builtBreak = (maskVersion, breakS)
        let image = breakS > 0 ? person.flatMap { Self.holeImage($0, strength: breakS) } : nil
        Self.hole(edgesHole, image)
        for h in blurHoles { Self.hole(h, image) }
        Self.hole(glareHoleImage, image)
    }

    /// 跟着视线对焦：校准过视线、正盯着画面里一处时，按抠图看那一点是人还是背景，虚另一层（最多 55%）。
    /// 视线一会儿没了（扫视、眨眼）0.8 秒内不收；看的那一层换了要稳 0.3 秒才换，换的时候先淡出、再淡入
    private func updateFocus(dt: CFTimeInterval, now: CFTimeInterval) {
        let s = ParallaxSettings.shared
        if s.gazeFocus, let g = HeadTracker.shared.gazeForRender(), let m = person,
           now - maskAt < 0.5 || (player?.rate ?? 0) == 0 {
            let v = videoShown
            let u = (g.x * bounds.width - v.minX) / max(v.width, 1)
            let w = (g.y * bounds.height - v.minY) / max(v.height, 1)
            if u >= 0, u <= 1, w >= 0, w <= 1 {
                focusSeenAt = now
                let px = min(m.width - 1, max(0, Int(u * CGFloat(m.width))))
                let py = min(m.height - 1, max(0, Int(w * CGFloat(m.height))))
                let p = CGFloat(m.bytes[py * m.width + px]) / 255
                let onPerson = focusOnPerson ? p > 0.35 : p > 0.65
                if onPerson == focusOnPerson {
                    focusPending = nil
                } else if focusPending != onPerson {
                    focusPending = onPerson
                    focusPendingSince = now
                }
            }
        }
        var want = s.gazeFocus && person != nil && now - focusSeenAt < 0.8
        if let pending = focusPending, now - focusPendingSince > 0.3 {
            want = false
            if focusS < 0.04 {
                focusOnPerson = pending
                focusPending = nil
            }
        }
        let goal: CGFloat = want ? 1 : 0
        let tau: CFTimeInterval = goal > focusS ? 0.4 : 0.25
        focusS += (goal - focusS) * CGFloat(1 - exp(-dt / tau))
        if focusS < 0.01 { focusS = 0 }
        let hidden = focusS == 0
        if focusBlur.isHidden != hidden { focusBlur.isHidden = hidden }
        guard !hidden, let m = person else { return }
        guard maskVersion != builtFocus.version || abs(focusS - builtFocus.strength) > 0.03 || focusOnPerson != builtFocus.person else { return }
        builtFocus = (maskVersion, focusS, focusOnPerson)
        focusMask.contents = Self.focusImage(m, strength: focusS, person: focusOnPerson)
    }

    // MARK: 遮罩图

    /// 遮罩层「不挖」：整块实的
    private static func solid(_ l: CALayer) {
        l.contents = nil
        l.backgroundColor = UIColor.black.cgColor
    }

    private static func hole(_ l: CALayer, _ image: CGImage?) {
        if let image {
            l.contents = image
            l.backgroundColor = nil
        } else {
            solid(l)
        }
    }

    /// 挖空图：人那里透明（按强弱），别处实的
    private static func holeImage(_ m: ParallaxMatte.Mask, strength: CGFloat) -> CGImage? {
        let k = Int(max(0, min(1, strength)) * 256)
        let bytes = m.bytes
        return alphaImage(m.width, m.height) { i in UInt8(255 - (Int(bytes[i]) * k >> 8)) }
    }

    /// 对焦图：看着人时露出背景（虚背景），看着背景时露出人（虚人）；最多 55%
    private static func focusImage(_ m: ParallaxMatte.Mask, strength: CGFloat, person: Bool) -> CGImage? {
        let k = Int(max(0, min(1, strength)) * 0.55 * 256)
        let bytes = m.bytes
        return alphaImage(m.width, m.height) { i in
            let p = Int(bytes[i])
            return UInt8((person ? 255 - p : p) * k >> 8)
        }
    }

    /// 只有透明度的图（白色、预乘）：当遮罩用
    private static func alphaImage(_ w: Int, _ h: Int, _ value: (Int) -> UInt8) -> CGImage? {
        guard w > 0, h > 0 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBufferPointer { p in
            for i in 0..<(w * h) {
                let a = value(i)
                p[i * 4] = a
                p[i * 4 + 1] = a
                p[i * 4 + 2] = a
                p[i * 4 + 3] = a
            }
        }
        guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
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
        view.step(dt, target: l.targetTimestamp)
    }
}

struct ParallaxSurface: UIViewRepresentable {
    let player: AVPlayer?
    /// 舒适光学系统「全屏」
    let fill: Bool

    func makeUIView(context: Context) -> ParallaxVideoView {
        let v = ParallaxVideoView()
        v.fill = fill
        v.setPlayer(player)
        return v
    }

    func updateUIView(_ v: ParallaxVideoView, context: Context) {
        v.fill = fill
        v.setPlayer(player)
    }

    static func dismantleUIView(_ v: ParallaxVideoView, coordinator: ()) {
        v.setPlayer(nil)
    }
}

// MARK: 追踪的状态、设置

/// 画面最下面一小条字（用户要求 2026-12-19「提示应该出现在下方不遮挡内容，不再提醒用户未检测到面容等等」）：
/// 打开摄像头、校准、看不到脸都不出字——追踪自己处理（看不到脸先停住、再慢慢回正中，找回来平滑过渡，见 HeadTracker）。
/// 只剩用户得自己动手、或者得知道为什么停了的：没给相机权限、打不开、分屏时摄像头被收回。
/// 过热停下的只在刚停时说一句，几秒后自己消失（ParallaxNote），不一直挂着（用户反馈 2026-12-23「一直提示温度过高」）
struct ParallaxStatusBadge: View {
    private let tracker = HeadTracker.shared
    private let note = ParallaxNote.shared

    var body: some View {
        if let text {
            Text(text)
                .font(.footnote.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
                .padding(.top, 8)
                .transition(.opacity)
        }
    }

    private var text: String? {
        switch tracker.status {
        case .off, .tracking, .unavailable(.tooHot):
            return note.text
        case .starting, .calibrating, .noFace:
            return nil
        case .denied, .unavailable:
            return tracker.status.stopText
        }
    }
}

/// 视差的设置（菜单里）。用户要求精简：没有模式选择、「重新校准」「左右反向」「上下反向」；深度分层拿掉了（用户要求「移除深度分层模式」）。
/// 轻微浮动、画面破框、单眼模式、玻璃反光四个开关拿掉了：先挪到设置里（「移动至设置界面 这里不再出现」），
/// 后来用户要求「移除设置不再允许关闭」，现在一直开着（ParallaxSettings）；这里留强度、全屏、校准视线、跟着视线对焦
struct ParallaxOptions: View {
    /// 打开视线校准（7 点）
    let calibrateGaze: () -> Void
    private let tracker = HeadTracker.shared
    private let settings = ParallaxSettings.shared

    var body: some View {
        Picker(L("强度"), selection: Binding(get: { settings.strength }, set: { settings.strength = $0 })) {
            ForEach(ParallaxStrength.allCases) { Text($0.title).tag($0) }
        }
        Toggle(isOn: Binding(get: { settings.comfortFill }, set: { settings.comfortFill = $0 })) {
            Text(L("全屏"))
            Text(L("舒适光学会将画面铺满屏幕以提供沉浸效果"))
        }
        Section {
            // 视线校准（用户要求「直接完整的增强追踪」；GazeCalibrationView.swift）：下面一行写着用的哪一路追踪、眼睛离屏幕多远、校准过没有
            Button {
                calibrateGaze()
            } label: {
                Label {
                    Text(L("校准视线"))
                    Text(trackingSummary)
                } icon: {
                    Image(systemName: "eye")
                }
            }
            Toggle(isOn: Binding(get: { settings.gazeFocus }, set: { settings.gazeFocus = $0 })) {
                Text(L("跟着视线对焦"))
                Text(L("校准视线后，看人物时背景微微虚化，看背景时人物微微虚化"))
            }
        }
    }

    /// 「原深感面部追踪 · 眼睛离屏幕约 38 厘米 · 视线已校准」
    private var trackingSummary: String {
        var parts: [String] = []
        // 「摄像头关键点」是术语：设置里说成「前置摄像头追踪」（HeadTracker 只读，这里换）
        if let s = tracker.source { parts.append(s == .vision ? L("前置摄像头追踪") : s.title) }
        if let cm = tracker.eyeDistanceCM { parts.append(L("眼睛离屏幕约 \(cm) 厘米")) }
        parts.append(tracker.gazeCalibrated ? L("视线已校准") : L("视线未校准"))
        return parts.joined(separator: " · ")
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
        // 画面那一层之后再更新也拿不到这个播放器（不会在系统播放器接回去以后又接上）
        player = nil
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
        // 拖进度条时为了预览先停下了：按钮照旧显示「暂停」（松手会接着放），位置听手指的
        playing = scrubbing ? resumeAfterScrub : p.timeControlStatus != .paused
        if !scrubbing {
            let t = p.currentTime().seconds
            position = t.isFinite ? max(0, t) : 0
        }
        let d = p.currentItem?.duration.seconds ?? 0
        duration = d.isFinite ? max(0, d) : 0
    }

    // MARK: 拖进度条（用户要求 2026-12-19「优化在舒适光学状态下的进度条拖动」）
    // 拖着的时候先停下（在放的话记下，松手接着放），画面跟着手指走：一次只发一个粗略的跳转（落在附近的关键帧上，快），
    // 跳完了看手指又到哪了再跳下一个（「追着跳」，不排一长串跳转）；松手时精确跳到松手的地方

    @ObservationIgnored private var scrubbing = false
    @ObservationIgnored private var resumeAfterScrub = false
    @ObservationIgnored private var chaseTarget: Double?
    @ObservationIgnored private var chasing = false

    func beginScrub() {
        guard let p = player, !scrubbing else { return }
        resumeAfterScrub = p.timeControlStatus != .paused
        scrubbing = true
        p.pause()
    }

    func scrub(to t: Double) {
        guard scrubbing else { return }
        let x = clamped(t)
        position = x
        chaseTarget = x
        chase()
    }

    private func chase() {
        guard !chasing, scrubbing, let p = player, let target = chaseTarget else { return }
        chasing = true
        chaseTarget = nil
        let tolerance = CMTime(seconds: 0.4, preferredTimescale: 600)
        Task { @MainActor [weak self] in
            _ = await p.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance)
            guard let self else { return }
            self.chasing = false
            self.chase()
        }
    }

    func endScrub(at t: Double) {
        guard scrubbing else { return }
        scrubbing = false
        chaseTarget = nil
        let resume = resumeAfterScrub
        resumeAfterScrub = false
        guard let p = player else { return }
        let x = clamped(t)
        position = x
        Task { @MainActor [weak self] in
            _ = await p.seek(to: CMTime(seconds: x, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            if resume { p.play() }
            self?.refresh()
        }
    }

    private func clamped(_ t: Double) -> Double {
        max(0, duration > 1 ? min(t, duration - 1) : t)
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
    /// 拖进度条时控件那一层停在按下那一刻的位置（不跟着头反着挪：手指底下的进度条不能动）；松手再慢慢接回去
    @State private var frozenFront: CGSize?
    /// 舒适光学系统的一句说明（这一次打开里提一次，6 秒后收起）
    @State private var comfortHint = false
    @State private var comfortHintShown = false
    /// 过热停下那一句说过了（这次打开只说一遍）
    @State private var heatNoted = false
    /// 视线校准页盖着；校准前在放的话，完了接着放
    @State private var gazeCalibrating = false
    @State private var resumeAfterGaze = false
    private let settings = ParallaxSettings.shared
    private let tracker = HeadTracker.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ParallaxSurface(player: model.player, fill: settings.comfortFill)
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
            // 浮在玻璃前面的一层：和画面反着挪；影子落在画面上、跟着画面错开；iPhone Duo 的摄像头那一块让开
            GeometryReader { proxy in
                let cam = CameraClearance.insets(in: proxy)
                VStack(spacing: 0) {
                    if chrome { topBar.floatingShadow(shadowShift) }
                    Spacer(minLength: 8)
                    // 「跳过片头」「下一集」：控件收起时也在，在字幕上面
                    if PlayerSkip.shared.kind != nil {
                        PlayerSkipButton()
                            .floatingShadow(shadowShift)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.bottom, 10)
                            .transition(.opacity)
                    }
                    if let s = model.subtitle { subtitle(s, width: proxy.size.width) }
                    // 提示在最下面（字幕下面、控件上面），不盖画面（用户要求「提示应该出现在下方不遮挡内容」）
                    if comfortHint {
                        comfortCard
                    } else {
                        ParallaxStatusBadge()
                    }
                    if chrome { bottomBar.floatingShadow(shadowShift).padding(.top, 10) }
                }
                .padding(.top, cam.top)
                .padding(.bottom, cam.bottom)
                .padding(.leading, cam.leading)
                .padding(.trailing, cam.trailing)
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .offset(frozenFront ?? front)
                .animation(.linear(duration: 0.12), value: tracker.offset)
                .animation(.easeInOut(duration: 0.2), value: chrome)
                .animation(.easeInOut(duration: 0.25), value: PlayerSkip.shared.kind)
                .animation(.easeInOut(duration: 0.2), value: tracker.status)
            }
            // iPad 接键盘：系统播放器那一层这时放开了播放器，它自带的空格、← → 不管用了，这里补上（控件收起时也能按）
            if !gazeCalibrating { keyboardKeys }
            if gazeCalibrating {
                GazeCalibrationView { endGazeCalibration() }
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: tracker.status) {
            maybeComfortHint()
            if tracker.status == .unavailable(.tooHot), !heatNoted {
                heatNoted = true
                ParallaxNote.shared.show(HeadTracker.Stop.tooHot.text, seconds: 5)
            }
        }
        .onAppear { scheduleHide() }
        .onDisappear { hideTask?.cancel() }
    }

    /// 控件反着挪多少
    private var front: CGSize {
        let h = tracker.offset
        let k = settings.strength.front
        return CGSize(width: -h.x * k, height: -h.y * k)
    }

    /// 浮在玻璃前面的东西投在画面上的影子：头一动，影子跟着画面（在玻璃后面）往同一边错开，控件和画面之间像隔着一段
    private var shadowShift: CGSize {
        let h = tracker.offset
        let k = settings.strength.front * 0.8
        return CGSize(width: h.x * k, height: 6 + h.y * k)
    }

    private var title: String { L("Cuven Optical Immersion · 舒适光学系统") }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: onExit) {
                // 用户要求 2026-12-18：「退出视差」改成「退出 3D 光学重建」
                Label(L("退出 3D 光学重建"), systemImage: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .contentShape(Capsule())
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
            // 一起看时：系统控件这会儿不在，「一起看」按钮在这一排（不在一起看时不出现）
            WatchPartyControl()
            // 「全屏」铺满屏幕 / 收回整幅（用户要求「允许在舒适光学时全屏」）
            Button {
                // 动画只给图标换形用（画面那一层是 UIKit，不跟着 SwiftUI 的动画走）
                withAnimation(.snappy(duration: 0.25)) { settings.comfortFill.toggle() }
                scheduleHide()
            } label: {
                Image(systemName: settings.comfortFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(settings.comfortFill ? L("退出全屏") : L("全屏"))
            .accessibilityHint(settings.comfortFill ? L("显示完整画面") : L("舒适光学会将画面铺满屏幕以提供沉浸效果", "hint"))
            Menu {
                ParallaxOptions(calibrateGaze: { beginGazeCalibration() })
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .accessibilityLabel(L("视差设置"))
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

    /// 头部追踪校准好了：提一句舒适光学系统是怎么来的（用户要求的说法）
    private func maybeComfortHint() {
        guard !comfortHintShown, tracker.status == .tracking else { return }
        comfortHintShown = true
        withAnimation(.easeInOut(duration: 0.25)) { comfortHint = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.easeInOut(duration: 0.3)) { comfortHint = false }
        }
    }

    /// 放在最下面的一小块（用户要求「提示应该出现在下方不遮挡内容」）：左边一个图标，右边标题和一行说明
    private var comfortCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 17, weight: .semibold))
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("舒适光学系统"))
                    .font(.footnote.weight(.semibold))
                Text(L("舒适光学系统根据你的瞳孔和眼睛与屏幕的距离量身定制体验，提供空间纵深感"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 420, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.top, 8)
        .allowsHitTesting(false)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }

    /// 字幕浮在玻璃前面那一层（跟控件一起反着挪，像在屏幕前面）：贴身那一圈深色描边保证看得清，再加一层落在画面上的淡影子
    private func subtitle(_ s: String, width: CGFloat) -> some View {
        Text(s)
            .font(.system(size: min(28, max(16, width * 0.024)), weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.85), radius: 3, x: 0, y: 1)
            .floatingShadow(shadowShift)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .padding(.bottom, chrome ? 0 : 10)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            // 前进 / 后退：按了就重新计时，控件不会刚按完就收起
            iconButton("gobackward.10", L("后退 10 秒")) {
                model.skip(-10)
                scheduleHide()
            }
            iconButton(model.playing ? "pause.fill" : "play.fill", model.playing ? L("暂停") : L("播放")) {
                model.togglePlay()
                scheduleHide()
            }
            iconButton("goforward.10", L("前进 10 秒")) {
                model.skip(10)
                scheduleHide()
            }
            // 拖着的时候时间变亮、加粗（看得清拖到哪了）
            Text(clock(scrub ?? model.position))
                .font(.system(size: 12, weight: scrub == nil ? .medium : .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(scrub == nil ? 0.85 : 1))
            ComfortScrubber(position: model.position, duration: model.duration,
                            didBegin: {
                                hideTask?.cancel()
                                frozenFront = front
                                model.beginScrub()
                            },
                            didMove: { v in
                                scrub = v
                                model.scrub(to: v)
                            },
                            didEnd: { v in
                                model.endScrub(at: v)
                                scrub = nil
                                withAnimation(.smooth(duration: 0.45)) { frozenFront = nil }
                                scheduleHide()
                            },
                            didStep: { s in
                                model.skip(s)
                                scheduleHide()
                            })
                .accessibilityValue(L("\(clock(scrub ?? model.position))，共 \(clock(model.duration))"))
            Text(clock(model.duration))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .glassEffect(.regular, in: Capsule())
        .transition(.opacity)
    }

    /// 看不见的三个键：空格 播放 / 暂停，← → 后退 / 前进 10 秒（按住 ⌘ 的快捷键面板里也列出来）
    private var keyboardKeys: some View {
        ZStack {
            Button(L("播放 / 暂停")) {
                model.togglePlay()
                scheduleHide()
            }
            .keyboardShortcut(.space, modifiers: [])
            Button(L("后退 10 秒")) { model.skip(-10) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button(L("前进 10 秒")) { model.skip(10) }
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func iconButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(label)
    }

    /// 放着的时候 4 秒没动就收起控件
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            // 旁白开着时不自动收：控件收起来旁白就找不到了（HIG：别让要操作的东西自己消失）
            guard !Task.isCancelled, model.playing, scrub == nil, !UIAccessibility.isVoiceOverRunning else { return }
            chrome = false
        }
    }

    private func clock(_ s: Double) -> String {
        let t = Int(max(0, s.isFinite ? s : 0))
        let h = t / 3600, m = t / 60 % 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

/// 舒适光学的进度条（用户要求 2026-12-19「优化在舒适光学状态下的进度条拖动」）：
/// · 整条 44 点高都能拖，不用先对准小圆点；按着时轨道变粗。跟着手指相对挪（点一下不会跳，也不会误触收起控件）
/// · 手指往上离开进度条越远拖得越细：一倍、半速、四分之一、八分之一（以前 iOS 的「精细拖动」），换档时轻轻震一下、上面写着哪一档
/// · 旁白：上下轻扫前进 / 后退 10 秒
private struct ComfortScrubber: View {
    let position: Double
    let duration: Double
    let didBegin: () -> Void
    let didMove: (Double) -> Void
    let didEnd: (Double) -> Void
    let didStep: (Double) -> Void
    @State private var value: Double?
    @State private var lastX: CGFloat = 0
    @State private var tier = 0

    /// 手指往上离开多远（点）换到哪一档：速度、写在上面的字（这里放中文原文，显示时 L10n.t 换成界面语言）
    private static let tiers: [(lift: CGFloat, rate: Double, name: String?)] = [
        (0, 1, nil), (48, 0.5, "半速拖动"), (96, 0.25, "四分之一速度拖动"), (144, 0.125, "精细拖动"),
    ]

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let total = max(duration, 1)
            let shown = min(1, max(0, (value ?? position) / total))
            let active = value != nil
            let h: CGFloat = active ? 10 : 5
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(active ? 0.32 : 0.26))
                Capsule().fill(Color.white).frame(width: max(h, w * CGFloat(shown)))
            }
            .frame(height: h)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { g in
                        if value == nil {
                            value = min(total, max(0, position))
                            lastX = g.startLocation.x
                            tier = 0
                            didBegin()
                        }
                        let lift = max(0, -g.translation.height)
                        let t = Self.tiers.lastIndex { lift >= $0.lift } ?? 0
                        if t != tier {
                            tier = t
                            Haptics.selection()
                        }
                        // 一段一段累加（换档时不跳）：这一小段手指挪了多少 × 这一档的速度
                        let dx = g.location.x - lastX
                        lastX = g.location.x
                        let v = min(total, max(0, (value ?? position) + Double(dx / w) * total * Self.tiers[t].rate))
                        value = v
                        didMove(v)
                    }
                    .onEnded { _ in
                        let v = value ?? position
                        value = nil
                        tier = 0
                        didEnd(v)
                    }
            )
            .overlay(alignment: .top) {
                if active, let name = Self.tiers[tier].name {
                    Text(L10n.t(name))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .fixedSize()
                        .offset(y: -16)
                        .transition(.opacity)
                }
            }
        }
        .frame(height: 44)
        .animation(.snappy(duration: 0.18), value: value != nil)
        .animation(.easeInOut(duration: 0.15), value: tier)
        .accessibilityElement()
        .accessibilityLabel(L("播放进度"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: didStep(10)
            case .decrement: didStep(-10)
            @unknown default: break
            }
        }
    }
}

private extension View {
    /// 浮在玻璃前面的东西落在画面上的淡影子（ParallaxMovieScreen.shadowShift：头一动跟着画面错开）
    func floatingShadow(_ shift: CGSize) -> some View {
        shadow(color: .black.opacity(0.4), radius: 12, x: shift.width, y: shift.height)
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
    /// 这部片子是杜比视界 / HDR（PlayerCoordinator 按片源信息、文件名给）：人像抠图不碰（挂取帧输出会改变屏上的画面）
    var hdrHint: (() -> Bool)?
    var onActiveChange: ((Bool) -> Void)?
    /// 立方体按钮右边那一格（和它一样高、同一行），和系统控件一起显示 / 淡出的程度（0…1）：「一起看」按钮放这里（WatchChromeButton）。
    /// nil = 这会儿没有那一格（视差开着、系统控件没找到）
    var companion: ((CGRect?, CGFloat) -> Void)?
    /// 那一格里放的按钮本身：找系统那一组控件时跳过它。不跳的话它会被当成系统按钮（左上半边、最靠右），
    /// 立方体贴到它右边、它又贴到立方体右边，一帧一帧往右跑出屏幕，每次重找又闪回来
    /// （用户 2026-12-19「一起看时 3D 和打开聊天按钮会向右漂移闪现消失」）
    var companionView: (() -> UIView?)?
    private(set) var active = false

    func install(in vc: AVPlayerViewController) {
        self.vc = vc
        // 深度分层拿掉了：以前下载的深度模型顺手删掉（只看一次）
        ParallaxLegacy.removeDepthModel()
        // 和系统控件一样的玻璃圆钮（iOS 26 的 Liquid Glass）
        var cfg = UIButton.Configuration.glass()
        cfg.image = UIImage(systemName: "cube.transparent", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium))
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        let b = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in self?.start() })
        b.accessibilityLabel = L("视差观影")
        b.accessibilityHint = L("画面会随头部移动，带来空间纵深感")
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
            companion?(nil, 0)
            return
        }
        if anchor?.window == nil || now - lastScan > 1 {
            lastScan = now
            // 自己加的都跳过：立方体、视差那一页、提示气泡、旁边的「一起看」
            let skip: [UIView] = [b, host?.view, tip.view, companionView?()].compactMap { $0 }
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
            companion?(CGRect(x: frame.maxX + 12, y: frame.minY, width: frame.height, height: frame.height), v)
        } else if anchorFoundOnce {
            // 找到过、这会儿找不到：系统控件收起来了
            if b.alpha != 0 { b.alpha = 0 }
            tip.conceal()
            companion?(nil, 0)
        } else {
            tip.conceal()
            // 一直找不到（系统改了结构）：右边中间、一直显示
            let safe = root.safeAreaInsets
            let frame = CGRect(x: root.bounds.width - safe.right - 12 - 48, y: root.bounds.midY - 24, width: 48, height: 48)
            if b.frame != frame { b.frame = frame }
            if b.alpha != 1 { b.alpha = 1 }
            // 「一起看」放在它下面
            companion?(CGRect(x: frame.minX, y: frame.maxY + 12, width: 48, height: 48), 1)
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
        ParallaxMatte.sourceHint = { [weak self] in self?.hdrHint?() ?? false }
        model.bind(p)
        // 同一时间只有一层画面接着播放器（和半折面板一样）：系统播放器那一层先放开
        vc.player = nil
        vc.showsPlaybackControls = false
        let h = UIHostingController(rootView: ParallaxMovieScreen(model: model, onExit: { [weak self] in self?.stop() }))
        h.view.backgroundColor = .black
        vc.addChild(h)
        h.view.frame = vc.view.bounds
        h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 进来时从黑里淡入（系统播放器那一层已经放开，底下本来就是黑的）；只动透明度，播放器的交接不变。退出照旧立即拿掉
        h.view.alpha = 0
        vc.view.addSubview(h.view)
        h.didMove(toParent: vc)
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { h.view.alpha = 1 }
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
        // 这一层马上放开播放器，再还给系统播放器（不等 SwiftUI 拆它：两层同时接着播放器时，HDR、杜比视界可能只有一层出画面）
        ParallaxVideoView.releaseCurrent()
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
