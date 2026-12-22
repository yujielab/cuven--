import AVFoundation
import CoreMotion
import Observation
import UIKit
import Vision
import os
import simd

// 头部追踪（用户要求 2026-12-16「动态视差渲染（Head-Coupled Perspective）」；2026-12-17「在没有原深感摄像头的机器上做到和
// 有原深感摄像头一样的头部追踪和眼睛追踪」「直接完整的增强追踪」）：算出眼睛相对「正中」往哪边挪了多少、离屏幕近了还是远了、
// 眼睛在看屏幕上的哪里。只在视差观影开着时开摄像头（会亮绿点，这是系统的）；画面不存、不传：每一帧只取几个数，用完就丢。
//
// 两路输入，后面共用一套：
// · ARKit 面部追踪（HeadARSource.swift，主力）：iOS 26 能装的机型都能跑。有原深感的用红外点阵量深度（毫米级的距离，暗处照样追；
//   iPhone、iPad Pro 都是这颗），没有的用前置摄像头 + 系统的神经网络估 3D 人脸；都给两眼的 3D 位置（按屏幕摆正，米）、视线、眨眼；
// · 前置摄像头 + Vision 人脸关键点（下面的 HeadCamera，后备）：ARKit 开不起来、或者开了 5 秒一直认不到脸（iPhone Duo 合上 / 翻开
//   以后它可能还盯着另一块屏的摄像头）就换过来，这次视差观影里一直用它；用系统的虚拟前置摄像头，换屏时自己跟着换那一颗。
// 每一帧：
// · 视点：两眼中点。Vision 这一路取两个眼角的中点（眼角长在骨头上：眨眼、表情、眼珠转都不动；以前取眼眶各点的平均，一眨眼就往下跳）；
// · 尺子：ARKit 这一路直接是米，偏移按 12 厘米一个单位、远近按距离比（摄像头装在哪条边、离屏幕中心多远都不影响）。
//   Vision 这一路：两眼距离折成脸宽（约 0.42 个脸宽），偏移按「几个脸宽」（约 12 厘米）算，离远离近都差不多；上下、左右都按画面的宽量
//   （Vision 的 0…1 是各按宽、高算的，横屏时上下会被放大）；左右转头时两眼距离按 cos 变短，按转头的角度补回来（不然一转头就当成离远了）；
// · 距离：ARKit 直接量；Vision 按平均瞳距 63 毫米 × 焦距 ÷ 两眼的像素距离估（焦距用每帧带的内参，没有就按视角算）；
// · 正中：开始时（转屏、换摄像头以后也一样）前 12 帧的平均。没有手动「重新校准」了（用户要求拿掉）：头稳着的时候正中慢慢跟着
//   新坐姿走（左右上下 20 秒、远近 30 秒），换个姿势坐着，画面过一会儿自己回正，挪头时的视差照样有；
// · 融合：陀螺仪积分出手机自己转了多少，乘上「眼睛离屏幕的距离 ÷ 一个单位」就是它让头在画面里挪了多少。先把拍这一帧时
//   手机自己转的那部分去掉，剩下「头在世界里」的位置再滤波（One Euro：慢的时候压抖、快的时候跟得上）；上屏时按那一帧的时刻推：
//   头按速度往前推（最多 60 毫秒）、手机这会儿转到哪直接用陀螺仪的——不再固定往前推 40 毫秒，转手机那一下立刻跟上，也不重复算。
//   陀螺仪换算到屏幕上的方向按设备、界面方向推出来，再拿摄像头量到的移动逐轴核对（一致才用，反了就翻过来；没核对前不用）；
// · 一帧里跳得太远（手挡了一下、认错一帧）丢掉，连着 3 帧都这样才当真；
// · 视线：校准过（GazeCalibration.swift，7 个点）就把每帧的视线特征换成屏幕上的位置（0…1），滤波、判断是不是正盯着一处看；
//   「跟着视线对焦」（ParallaxPlayer.swift）按它决定虚哪一层。眨眼的那几帧不算；
// · 单眼模式（用户要求 2026-12-17「其他全部实现」）：一只眼闭着、另一只睁着连着 0.35 秒，视点换到睁着的那只眼（两只眼各自的位置
//   和睁闭两路都给）；两只都睁开 0.25 秒换回中点；换的时候 0.12 秒滑过去。看平面画面时两只眼会一起告诉大脑「这是平的」，
//   闭上一只、视点又对准那只眼，是手机屏幕上最强的立体感；
// · 玻璃反光的光：ARKit 从脸上的明暗估房间里主光源的方向和亮度（换到屏幕坐标）；没有就按重力当成头顶的灯；
// · 设备热了：很热（thermalState 的 serious）降到 30 帧接着追，过热（critical）才停摄像头，凉下来再开（见 thermalChanged）；
//   退到后台系统会自己停摄像头。
//
// iPhone Duo（用户提醒「注意 iPhone Duo 内外屏的摄像头位置」，照 Apple 的《Choosing a camera by the direction it faces》）：
// · 两块屏各有一颗前置摄像头：外屏那颗在角上（侧边那一列顶上，一直露着）；内屏那颗藏在屏幕底下，开着时屏上出现一块
//   「保留区」（reservedRegions(kind: .occlusion)），界面要让开——视差观影的控件按它让（ParallaxPlayer.swift 的 CameraClearance）。
// · Vision 那一路用的是系统的「虚拟前置摄像头」（.builtInWideAngleCamera / .builtInUltraWideCamera、前置）：它从 App 所在那块屏
//   上面的那颗取画面，合上、翻开时自己换；activePrimaryConstituent 说现在是哪一颗。一换就重新校准（两颗离屏幕正中的位置、视角都不一样）。
// · 两颗的安装方向不一样，App 换屏时画面要转的角度也跟着变：不能再按「普通 iPhone 前置摄像头」写死。角度改由
//   AVCaptureDevice.RotationCoordinator 给（它按重力算：和界面方向不一致时——躺着看、锁了方向——按设备方向和界面方向的差补回来），
//   每换一次摄像头新建一个。万一还是不对：人脸会是横着、倒着的（roll 接近 ±90° / 180°），连着几帧这样就把画面再转 90° 试，
//   一直认不到脸也轮着试，直到认到正着的脸为止（ARKit 那一路不用这些：坐标由 ARKit 按界面方向摆正）。
// · 摄像头离屏幕正中多远不影响左右上下：偏移是相对正中的头算的，摄像头在角上、在屏下，只是正中时人脸在取景框里的位置不同。
//
// iPad（用户要求 2026-12-17「在iPadPro上支持原深感」）：
// · iPad Pro 的原深感（2024 以后在横边上，以前在竖边上）走 ARKit：坐标由 ARKit 按界面方向摆正，四个方向（含倒着竖拿）都对；
// · 「人物居中」（Center Stage）会跟着人脸裁画面，把头的移动抵消掉：追踪时改由 App 自己管，关掉；
// · 分屏、台前调度、来电时系统会收回摄像头：画面回正中、提示一句；还回来以后重新校准接着追（Vision 那一路能开「多任务时用摄像头」就开）。

@MainActor
@Observable
final class HeadTracker {
    static let shared = HeadTracker()

    enum Status: Equatable {
        case off, starting, calibrating, tracking, noFace, denied
        /// 停着，和为什么停着
        case unavailable(Stop)

        /// 停着时告诉人的话（没停着：nil）
        var stopText: String? {
            switch self {
            case .denied: L("视差需要使用相机。请前往「设置」>「Cuven」打开「相机」。")
            case .unavailable(let why): why.text
            default: nil
            }
        }
    }

    /// 停着的原因。过热、被系统收回的，好了会自己接着追
    enum Stop: Equatable {
        case tooHot
        /// 前置摄像头打不开
        case noCamera
        /// 前置摄像头被系统收回了（分屏、台前调度、通话）
        case taken

        var text: String {
            switch self {
            case .tooHot: L("设备温度过高，视差已暂停。温度降低后会自动恢复。")
            case .noCamera: L("无法打开前置摄像头。")
            case .taken: L("使用分屏浏览、台前调度或通话时，前置摄像头暂时不可用。恢复后会自动继续。")
            }
        }
    }

    /// 这会儿用的哪一路（设置里显示）
    enum Source: String, Equatable {
        /// ARKit 面部追踪 + 原深感（红外点阵）
        case trueDepth
        /// ARKit 面部追踪，普通前置摄像头
        case faceTracking
        /// 前置摄像头 + Vision 人脸关键点
        case vision

        var title: String {
            switch self {
            case .trueDepth: L("原深感面部追踪")
            case .faceTracking: L("面部追踪")
            case .vision: L("摄像头关键点")
            }
        }
    }

    private(set) var status: Status = .off
    /// 头偏了多少（摄像头拍下那一刻、画面坐标里）：x 向右、y 向下，−1…1（±1 ≈ 0.8 个脸宽，约 12 厘米）。控件那一层用；
    /// 画面那一层用 predictedOffset(at:)（按上屏的时刻推过的）
    private(set) var offset: CGPoint = .zero
    /// 远近：正中时 1，凑近 < 1，离远 > 1
    private(set) var distance: CGFloat = 1
    /// iPhone Duo 上现在是哪一颗（「外屏摄像头」/「内屏摄像头」）；别的机型 nil
    private(set) var cameraLabel: String?
    /// 用的哪一路
    private(set) var source: Source?
    /// 眼睛离屏幕大约多少厘米（差 2 厘米以上才更新；设置里显示）
    private(set) var eyeDistanceCM: Int?
    /// 这一路、这颗摄像头、这个方向校准过视线
    private(set) var gazeCalibrated = false

    /// 视线校准页在收样本：每一帧（追踪着、没眨眼）的视线特征交给它
    @ObservationIgnored var gazeSink: ((GazeFeature) -> Void)?
    /// 收样本时当成眨眼丢掉了几帧（校准没成时写进日志，看得出是不是卡在这儿）
    @ObservationIgnored var gazeBlinks = 0
    /// 这个人的眼皮平时垂着多少（见 isBlink）
    @ObservationIgnored private var lidRest = 0.0
    @ObservationIgnored private var lidT = 0.0
    /// 单眼模式开着（ParallaxSettings.mono，视差那一页每一帧照设置给）
    @ObservationIgnored var monocularEnabled = true
    /// 单眼模式这会儿用的哪只眼：−1 左眼、1 右眼、0 两只眼的中点（提示用）
    private(set) var monoEye = 0
    @ObservationIgnored private var monoUsed = 0
    @ObservationIgnored private var monoBlend = 0.0
    @ObservationIgnored private var monoCandidate = 0
    @ObservationIgnored private var monoCandidateSince = 0.0
    @ObservationIgnored private var bothOpenSince: Double?
    @ObservationIgnored private var lastMonoT = 0.0
    /// 玻璃反光：ARKit 估到的主光源（屏幕坐标里光走的方向：x 向右、y 向上、z 朝人）、亮度（0…1）、最近一次的时刻
    @ObservationIgnored private var lightDir = SIMD3<Double>(0, -0.6, -0.8)
    @ObservationIgnored private var lightLevel = 0.5
    @ObservationIgnored private var lightT = 0.0
    /// 重力（设备坐标，陀螺仪那边给）：没有 ARKit 的光时当成头顶的灯
    @ObservationIgnored private var gravity = SIMD3<Double>(0, -1, 0)

    @ObservationIgnored private let motion = CMMotionManager()
    /// 陀螺仪积分出来的转角（设备坐标，弧度，慢慢漏掉）
    @ObservationIgnored private var turnX = 0.0
    @ObservationIgnored private var turnY = 0.0
    /// 换到界面坐标的转角（弧度），和最近 0.6 秒的记录：摄像头那一帧拍下时手机转到哪了
    @ObservationIgnored private var tiltAngle = CGPoint.zero
    @ObservationIgnored private var tiltHistory: [(t: Double, a: CGPoint)] = []
    /// 转角（弧度）→ 偏移：眼睛离屏幕的距离 ÷ 一个单位（约 120 毫米）；还没量到距离时按 35 厘米
    @ObservationIgnored private var tiltGain = 3.0
    /// 陀螺仪每个轴的方向（0：还没核对，不用；±1：核对过）
    @ObservationIgnored private var tiltSign = CGPoint.zero
    @ObservationIgnored private var evidence = CGPoint.zero
    @ObservationIgnored private var windowCam = CGPoint.zero
    @ObservationIgnored private var windowTilt = CGPoint.zero
    @ObservationIgnored private var windowStart: Double = 0
    @ObservationIgnored private var lastMotionT: Double = 0
    /// 头在「世界」里的位置（去掉手机自己转的那部分、滤过的）、速度（每秒）、那一帧拍下的时刻
    @ObservationIgnored private var world = CGPoint.zero
    @ObservationIgnored private var worldV = CGPoint.zero
    @ObservationIgnored private var worldT: Double = 0
    @ObservationIgnored private var jumps = 0
    @ObservationIgnored private var lastSampleT: Double = 0
    /// 找回脸（或者认定头真的到了别处）以后的过渡：从哪儿起、什么时候起、走多久（最小加加速度曲线，见 regainStart）
    @ObservationIgnored private var regain: (from: CGPoint, fromZ: CGFloat, start: Double, dur: Double)?
    /// 看不到脸时远近往正中（1）回的速度（弹簧的状态）
    @ObservationIgnored private var distanceV: CGFloat = 0
    /// 看不到脸的那一段里，上一帧的时刻（回正中的弹簧按真实的帧间隔走）
    @ObservationIgnored private var lostStepT: Double = 0
    /// 眼睛离摄像头（毫米，滤过的）
    @ObservationIgnored private var distanceMM: Double?
    @ObservationIgnored private var users = 0
    @ObservationIgnored private var input: (any HeadSource)?
    /// 每开一路加 1：换了一路以后，旧的那一路还在排队的帧不要
    @ObservationIgnored private var generation = 0
    /// 这一路（重新）开始认脸的时刻：开的时候、回到前台、画面换了尺寸（iPhone Duo 合上 / 翻开）都重来
    @ObservationIgnored private var sourceStart: Double = 0
    /// 上一帧的时刻（隔了 1 秒以上没帧：被打断了、退到过后台）
    @ObservationIgnored private var lastFrameT: Double = 0
    @ObservationIgnored private var screenSize: CGSize?
    /// ARKit 这一回开不起来、或者一直认不到脸：这次（关掉视差以前）就用 Vision
    @ObservationIgnored private var arkitOff = false
    @ObservationIgnored private var neutral: Sample?
    @ObservationIgnored private var samples: [Sample] = []
    @ObservationIgnored private var fx = OneEuro(minCutoff: 1.4, beta: 0.9)
    @ObservationIgnored private var fy = OneEuro(minCutoff: 1.4, beta: 0.9)
    @ObservationIgnored private var fz = OneEuro(minCutoff: 0.5, beta: 0.2)
    @ObservationIgnored private var lastFace: Double = 0
    /// 视线：校准好的模型、滤过的落点（0…1，左上为原点）、时刻、是不是正盯着一处
    @ObservationIgnored private var gazeModel: GazeModel?
    @ObservationIgnored private var gx = OneEuro(minCutoff: 0.8, beta: 0.6)
    @ObservationIgnored private var gy = OneEuro(minCutoff: 0.8, beta: 0.6)
    @ObservationIgnored private var gaze: CGPoint?
    @ObservationIgnored private var gazeT: Double = 0
    @ObservationIgnored private var stillSince: Double?
    @ObservationIgnored private var fixating = false
    @ObservationIgnored private var interface: UIInterfaceOrientation = .unknown
    /// 最近一次有效的设备方向（平放、未知时不算）
    @ObservationIgnored private var physical: UIDeviceOrientation = .unknown
    @ObservationIgnored private var coordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var angleObservation: NSKeyValueObservation?
    @ObservationIgnored private var captureAngle: CGFloat?
    /// 现在交给 Vision 的方向（换了就重新校准）
    @ObservationIgnored private var applied: CGImagePropertyOrientation?
    /// 按人脸歪的程度补转的角度（0 / 90 / 180 / 270）
    @ObservationIgnored private var fix = 0
    @ObservationIgnored private var rolled = 0
    @ObservationIgnored private var upright = 0
    @ObservationIgnored private var confirmed = false
    @ObservationIgnored private var searchFrom: Double = 0
    @ObservationIgnored private var lastTurn: Double = 0
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    /// 过热停下、凉下来以后，等着重新打开
    @ObservationIgnored private var coolDown: Task<Void, Never>?
    @ObservationIgnored private var deviceObserver: NSObjectProtocol?

    /// 一帧的视点：位置（x、y）、尺子（w：偏移按 w × span 一个单位）、远近（d：和正中时的比就是 distance）。
    /// ARKit：米（y 向上），w 固定 15 厘米，d 是离屏幕的距离；Vision：画面坐标（按宽量，y 向上），w 是脸宽，d 是脸宽的倒数
    private struct Sample {
        var x: Double
        var y: Double
        var w: Double
        var d: Double
    }

    /// 挪多少算到头：0.8 个脸宽（约 12 厘米；全沉浸要头稍微一动就看得出来，用户要求「我要全沉浸3D」）
    private static let span = 0.8
    /// ARKit 那一路（米）的「脸宽」：0.8 个就是 12 厘米，和 Vision 那一路一样
    private static let faceWidthM = 0.15
    /// 校准取几帧
    private static let calibrationFrames = 12
    /// 一帧里头挪这么远（单位同 offset，约 3.6 厘米）算认错了：人做不到
    private static let jumpLimit = 0.3
    /// ARKit 开了这么久一直认不到脸就换 Vision
    private static let arkitGiveUp = 5.0

    // 失去追踪 / 恢复（用户要求 2026-12-19「失去追踪又恢复时自动处理，带自然阻尼和平滑自然眼动运动曲线不要突然跳变」）。
    // 依据：最小加加速度曲线（Flash & Hogan 1985：人自己动的时候走的就是这条五次曲线，起止的速度、加速度都是 0）；
    // 时长随距离变长（眼跳的「主序列」：幅度越大用时越长）；临界阻尼弹簧（Lowe 2004：最快到位、不过冲、不来回晃，和帧率无关）；
    // 画面自己动的时候不能来回晃——0.2～0.4 Hz 的晃动最容易晕（Diels & Howarth 2013），临界阻尼只走一趟、没有振荡；
    // 头动视差的深度感在约 265 毫秒的延迟以内基本不受影响（Yuan et al. 2000），半秒左右的过渡不丢 3D 感

    /// 看不到脸以后先停在原地这么久：眨眼、手挡一下、低头看一眼都不该让画面动
    private static let holdTime = 0.6
    /// 停够了慢慢回正中：临界阻尼弹簧的 ω（每秒）；3.2 约 1.5 秒基本到位
    private static let homeOmega = 3.2
    /// 隔了这么久才又认到脸 = 找回来了：不跳，从画面现在的位置过渡到真的位置
    private static let regainGap = 0.25

    /// 很热：降帧率接着追
    private static var hot: Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// 过热：停下摄像头
    private static var tooHot: Bool { ProcessInfo.processInfo.thermalState == .critical }

    /// 过热停下、降下来以后再等这么久才重新打开：不在那条线上来回开关
    private static let coolTime = 20.0

    /// 开（几个画面在用就开着，最后一个关掉才关摄像头）
    func start() {
        users += 1
        guard users == 1 else { return }
        status = .starting
        neutral = nil
        samples = []
        arkitOff = false
        resetMono()
        if thermalObserver == nil {
            thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HeadTracker.shared.thermalChanged() }
            }
        }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        notePhysical(UIDevice.current.orientation)
        if deviceObserver == nil {
            deviceObserver = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let me = HeadTracker.shared
                    me.notePhysical(UIDevice.current.orientation)
                    me.applyOrientation()
                }
            }
        }
        startMotion()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            launch()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                Task { @MainActor in
                    let me = HeadTracker.shared
                    guard me.users > 0 else { return }
                    if ok { me.launch() } else { me.status = .denied }
                }
            }
        default:
            status = .denied
        }
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        shutCamera()
        coolDown?.cancel()
        coolDown = nil
        motion.stopDeviceMotionUpdates()
        status = .off
        offset = .zero
        distance = 1
        cameraLabel = nil
        source = nil
        screenSize = nil
        resetWorld()
        distanceMM = nil
        tiltGain = 3.0
        gaze = nil
        fixating = false
        resetMono()
        lightT = 0
        if let t = thermalObserver {
            NotificationCenter.default.removeObserver(t)
            thermalObserver = nil
        }
        if let d = deviceObserver {
            NotificationCenter.default.removeObserver(d)
            deviceObserver = nil
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
    }

    /// 画面换了尺寸（iPhone Duo 合上 / 翻开、转屏、iPad 分屏）：ARKit 从现在起再给 5 秒认脸，认不到换 Vision
    func noteScreen(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        if let last = screenSize, abs(last.width - size.width) < last.width * 0.1, abs(last.height - size.height) < last.height * 0.1 {
            return
        }
        let first = screenSize == nil
        screenSize = size
        if !first { sourceStart = CACurrentMediaTime() }
    }

    /// 界面转了：画面方向跟着换，重新校准；视线换成这个方向的那份校准
    func setOrientation(_ o: UIInterfaceOrientation) {
        guard o != .unknown, o != interface else { return }
        interface = o
        input?.setInterface(o)
        resetSearch()
        applyOrientation()
        loadGaze()
    }

    // MARK: 开、关摄像头

    private func launch() {
        guard input == nil, users > 0 else { return }
        if Self.tooHot {
            status = .unavailable(.tooHot)
            return
        }
        let gen = generation + 1
        Self.disableCenterStage()
        let paused: @Sendable (Bool) -> Void = { on in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { HeadTracker.shared.sourcePaused(on, generation: gen) }
            }
        }
        if !arkitOff, HeadARSource.supported {
            let s = HeadARSource(slow: Self.hot, report: { face, t in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.ingest(face, at: t, generation: gen) }
                }
            }, failed: { why in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.arkitFailed(why) }
                }
            }, paused: paused)
            begin(s, as: s.depth ? .trueDepth : .faceTracking, generation: gen)
            return
        }
        do {
            let c = try HeadCamera(report: { face, t in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.ingest(face, at: t, generation: gen) }
                }
            }, switched: { label in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.cameraSwitched(label) }
                }
            }, paused: paused)
            begin(c, as: .vision, generation: gen)
        } catch {
            status = .unavailable(.noCamera)
        }
    }

    private func begin(_ s: any HeadSource, as kind: Source, generation gen: Int) {
        generation = gen
        input = s
        source = kind
        lastFrameT = 0
        cameraLabel = s.label
        if interface != .unknown { s.setInterface(interface) }
        sourceStart = CACurrentMediaTime()
        lastFace = 0
        applied = nil
        neutral = nil
        samples = []
        resetWorld()
        resetSearch()
        watchRotation()
        applyOrientation()
        loadGaze()
        s.start()
        status = .calibrating
        Perf.log("parallax tracker → \(kind.rawValue)")
    }

    private func shutCamera() {
        angleObservation?.invalidate()
        angleObservation = nil
        coordinator = nil
        captureAngle = nil
        input?.stop()
        input = nil
        applied = nil
    }

    /// ARKit 开不起来 / 一直认不到脸：这次换 Vision
    private func fallBackToVision(_ why: String) {
        guard users > 0, source == .trueDepth || source == .faceTracking else { return }
        Perf.log("parallax tracker: ARKit off (\(why))")
        arkitOff = true
        shutCamera()
        launch()
    }

    private func arkitFailed(_ why: String) {
        fallBackToVision(why)
    }

    /// iPad 的「人物居中」（Center Stage）跟着人脸裁画面，头挪了、画面里的脸却不动：追踪时由 App 自己管，关掉（控制中心改不了它）
    private static func disableCenterStage() {
        if AVCaptureDevice.centerStageControlMode != .app { AVCaptureDevice.centerStageControlMode = .app }
        if AVCaptureDevice.isCenterStageEnabled { AVCaptureDevice.isCenterStageEnabled = false }
    }

    /// 摄像头被系统收回了（iPad 分屏、台前调度、来电）/ 还回来了。收回时画面回正中、提示一句；还回来以后重新校准
    private func sourcePaused(_ on: Bool, generation gen: Int) {
        guard users > 0, input != nil, gen == generation else { return }
        if on {
            status = .unavailable(.taken)
            resetWorld()
            offset = .zero
            distance = 1
            gaze = nil
            fixating = false
        } else {
            neutral = nil
            samples = []
            resetWorld()
            sourceStart = CACurrentMediaTime()
            status = .calibrating
        }
    }

    /// 设备的温度换档了。苹果给 App 的说法：很热（serious）——帧率从 60 降到 30、少算；过热（critical）——能停就停下摄像头这些。
    /// 以前很热就把摄像头关了，还一直挂着「温度过高」；可手机摸着不烫也会到这一档（用户反馈 2026-12-23，iPhone 13 Pro Max：
    /// 「一直提示温度过高，但设备没有很明显的发热」），视差跟着停、视线也校准不了。现在很热时降到 30 帧接着追、什么也不说，过热才停
    private func thermalChanged() {
        guard users > 0 else { return }
        Perf.log("parallax tracker: thermal \(ProcessInfo.processInfo.thermalState.rawValue), \(status)")
        if Self.tooHot {
            coolDown?.cancel()
            coolDown = nil
            // 没给相机权限的本来就没开，那句话留着
            guard status != .denied else { return }
            shutCamera()
            status = .unavailable(.tooHot)
            return
        }
        if Self.hot { input?.easeOff() }
        guard input == nil, case .unavailable = status, coolDown == nil else { return }
        coolDown = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.coolTime))
            guard !Task.isCancelled else { return }
            let me = HeadTracker.shared
            me.coolDown = nil
            guard me.input == nil, case .unavailable = me.status else { return }
            me.neutral = nil
            me.samples = []
            me.launch()
        }
    }

    /// iPhone Duo 合上 / 翻开：虚拟前置摄像头换了一颗。角度要重新拿、重新校准，视线换成那一颗的校准
    private func cameraSwitched(_ label: String?) {
        guard input != nil else { return }
        cameraLabel = label
        resetSearch()
        watchRotation()
        applied = nil
        applyOrientation()
        loadGaze()
        Perf.log("parallax camera → \(label ?? "front")")
    }

    /// 正中作废（换方向、换摄像头）：「世界」里的头、滤波都从头来
    private func resetWorld() {
        world = .zero
        worldV = .zero
        worldT = 0
        jumps = 0
        lastSampleT = 0
        regain = nil
        lostStepT = 0
        distanceV = 0
        fx.reset()
        fy.reset()
        fz.reset()
    }

    // MARK: 上屏时的预测

    /// 显示链每一帧要的偏移：按这一帧上屏的时刻推——头按滤出来的速度往前推（最多 60 毫秒，再长多半是掉了帧），
    /// 手机这会儿转到哪直接用陀螺仪的
    func predictedOffset(at host: CFTimeInterval) -> CGPoint {
        guard worldT > 0 else { return offset }
        let lead = CGFloat(min(max(host - worldT, 0), 0.06))
        let gain = CGFloat(tiltGain)
        let x: CGFloat = world.x + worldV.x * lead + tiltSign.x * gain * tiltAngle.x
        let y: CGFloat = world.y + worldV.y * lead + tiltSign.y * gain * tiltAngle.y
        return CGPoint(x: min(1.2, max(-1.2, x)), y: min(1.2, max(-1.2, y)))
    }

    // MARK: 玻璃反光、单眼

    /// 眼睛离屏幕多远（米）；还没量到时按 35 厘米
    var eyeDistanceM: Double { (distanceMM ?? 350) / 1000 }

    /// 玻璃反光用的光：屏幕坐标（x 向右、y 向上、z 朝人）里光走的方向（单位向量）和亮度（0…1）。
    /// ARKit 估到的房间主光源（1.5 秒内的）；没有时按重力当成头顶的灯、从人身后斜着照到屏幕上，亮度按一般的室内
    func glareLight() -> (dir: SIMD3<Double>, level: Double) {
        if lightT > 0, CACurrentMediaTime() - lightT < 1.5 { return (lightDir, lightLevel) }
        let g = Self.toInterface(CGPoint(x: gravity.x, y: gravity.y), interface == .unknown ? .landscapeRight : interface)
        // toInterface 给的是 y 向下；这里 y 向上
        var d = SIMD3<Double>(Double(g.x), -Double(g.y), gravity.z - 0.7)
        let n = Self.length(d)
        d = n > 1e-6 ? d / n : SIMD3(0, -0.6, -0.8)
        return (d, 0.45)
    }

    /// ARKit 那一帧估到的光（屏幕坐标里光走的方向 + 亮度，流明）：慢慢跟过去
    private func noteLight(_ l: SIMD4<Double>, at t: Double) {
        var d = SIMD3(l.x, l.y, l.z)
        let n = Self.length(d)
        guard n > 0.1, l.w.isFinite else { return }
        d /= n
        let fresh = lightT == 0 || t - lightT > 1.5
        let k = fresh ? 1.0 : 0.08
        let mixed = lightDir + (d - lightDir) * k
        let m = Self.length(mixed)
        if m > 1e-6 { lightDir = mixed / m }
        let level = min(1, max(0, (l.w - 100) / 1600))
        lightLevel += (level - lightLevel) * k
        lightT = t
    }

    private static func length(_ v: SIMD3<Double>) -> Double {
        (v * v).sum().squareRoot()
    }

    private func resetMono() {
        if monoEye != 0 { monoEye = 0 }
        monoUsed = 0
        monoBlend = 0
        monoCandidate = 0
        bothOpenSince = nil
        lastMonoT = 0
    }

    /// 单眼模式：一只眼闭着（> 0.6）、另一只睁着（< 0.35）连着 0.35 秒，视点换到睁着的那只眼；两只都睁开 0.25 秒换回中点；
    /// 两只都闭（眨眼）不变。换的时候 0.12 秒滑过去，不跳
    private func monoAdjust(_ s: Sample, _ face: HeadFace, at t: Double) -> Sample {
        let dt = lastMonoT > 0 ? min(0.2, max(0, t - lastMonoT)) : 0
        lastMonoT = t
        var eye = monoEye
        if monocularEnabled, let l = face.lidL, let r = face.lidR, face.sideL != nil, face.sideR != nil {
            // 左眼闭着就用右眼（1），右眼闭着就用左眼（−1）
            let want = l > 0.6 && r < 0.35 ? 1 : (r > 0.6 && l < 0.35 ? -1 : 0)
            if want != 0 {
                bothOpenSince = nil
                if want != monoCandidate {
                    monoCandidate = want
                    monoCandidateSince = t
                }
                if t - monoCandidateSince >= 0.35 { eye = want }
            } else if l < 0.35, r < 0.35 {
                monoCandidate = 0
                if bothOpenSince == nil { bothOpenSince = t }
                if let since = bothOpenSince, t - since >= 0.25 { eye = 0 }
            }
        } else {
            eye = 0
        }
        if eye != monoEye { monoEye = eye }
        if eye != 0 { monoUsed = eye }
        let goal: Double = eye != 0 ? 1 : 0
        monoBlend += (goal - monoBlend) * (dt > 0 ? 1 - exp(-dt / 0.12) : 1)
        guard monoBlend > 0.001, let side = monoUsed == 1 ? face.sideR : face.sideL else { return s }
        var o = s
        o.x += (side.x - s.x) * monoBlend
        o.y += (side.y - s.y) * monoBlend
        return o
    }

    // MARK: 视线

    /// 校准过、正盯着一处看时，视线落在屏幕哪（0…1，左上为原点）；「跟着视线对焦」按它决定虚哪一层。不然 nil
    func gazeForRender() -> CGPoint? {
        guard gazeModel != nil, status == .tracking, fixating, CACurrentMediaTime() - gazeT < 0.3, let gaze,
              (0...1).contains(gaze.x), (0...1).contains(gaze.y) else { return nil }
        return gaze
    }

    /// 视线测试用：这会儿的落点（不管是不是盯着）
    func gazeNow() -> CGPoint? {
        guard gazeModel != nil, status == .tracking, CACurrentMediaTime() - gazeT < 0.3 else { return nil }
        return gaze
    }

    /// 视线校准页拟合好了：存起来（这一路、这颗摄像头、这个方向）
    func saveGaze(_ model: GazeModel) {
        guard let key = gazeKey else { return }
        GazeStore.save(model, for: key)
        gazeModel = model
        gazeCalibrated = true
        gx.reset()
        gy.reset()
        gaze = nil
    }

    private var gazeKey: String? {
        guard let source else { return nil }
        // 末尾的 2：2026-12-17 起 ARKit 的视线特征按屏幕摆正、头的偏移按米算，Vision 的上下按画面宽量，以前存的那份不能再用
        return "\(source.rawValue)|\(cameraLabel ?? "front")|\(interface.rawValue)|2"
    }

    private func loadGaze() {
        gazeModel = gazeKey.flatMap { GazeStore.load($0) }
        gazeCalibrated = gazeModel != nil
        gaze = nil
        fixating = false
        stillSince = nil
        gx.reset()
        gy.reset()
    }

    private func updateGaze(_ face: HeadFace, head: CGPoint, at t: Double) {
        guard !isBlink(face, at: t) else {
            if gazeSink != nil { gazeBlinks += 1 }
            return
        }
        guard let g = face.gaze, g.x.isFinite, g.y.isFinite else { return }
        let feature = GazeFeature(g0: g.x, g1: g.y, ex: Double(head.x), ey: Double(head.y))
        gazeSink?(feature)
        guard let model = gazeModel else { return }
        let p = model.apply(feature)
        let x = gx.filter(Double(p.x), at: t)
        let y = gy.filter(Double(p.y), at: t)
        // 盯着一处：落点每秒挪不到半个屏幕、稳了 0.15 秒以上（扫视的时候不算）
        if hypot(gx.velocity, gy.velocity) < 0.5 {
            if stillSince == nil { stillSince = t }
        } else {
            stillSince = nil
        }
        fixating = stillSince.map { t - $0 > 0.15 } ?? false
        gaze = CGPoint(x: x, y: y)
        gazeT = t
    }

    /// 这一帧是不是在眨眼。ARKit 给的「闭了多少」（0…1）因人而异：眼睛细的、拿得低往下看的，没眨也可能过半，
    /// 按一条固定的线（0.55）整段都算眨眼，校准时一帧样本也收不到。所以跟这个人平时垂着多少比：多闭了三成以上才算
    /// （平时睁得大的人还是 0.55 那条线）。单眼模式时只看睁着的那只（闭着的那只一直是「闭」）
    private func isBlink(_ face: HeadFace, at t: Double) -> Bool {
        guard source != .vision, let l = face.lidL, let r = face.lidR else {
            if monoEye != 0, let l = face.lidL, let r = face.lidR { return (monoEye == 1 ? r : l) > 0.55 }
            return face.blink
        }
        let lid = monoEye == 0 ? max(l, r) : (monoEye == 1 ? r : l)
        // 睁得更大马上跟过去，垂下来慢慢跟（1.5 秒）：眨一下眼不会把「平时」带高
        let dt = lidT > 0 ? min(0.2, max(0, t - lidT)) : 0
        lidT = t
        lidRest += (lid - lidRest) * (lid < lidRest ? 0.3 : 1 - exp(-dt / 1.5))
        return lid > min(0.85, max(0.55, lidRest + 0.3))
    }

    // MARK: 陀螺仪

    private func startMotion() {
        turnX = 0
        turnY = 0
        tiltAngle = .zero
        tiltHistory = []
        lastMotionT = 0
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 100
        motion.startDeviceMotionUpdates(to: .main) { m, _ in
            guard let m else { return }
            MainActor.assumeIsolated { HeadTracker.shared.motionUpdate(m) }
        }
    }

    /// 绕设备 x 轴转（上沿朝人倾）：人相对屏幕像是往上挪了；绕 y 轴转（屏幕朝右偏）：人像是往左挪了
    private func motionUpdate(_ m: CMDeviceMotion) {
        let t = m.timestamp
        let dt = lastMotionT == 0 ? 0.01 : min(0.1, max(0.001, t - lastMotionT))
        lastMotionT = t
        gravity = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
        let leak = exp(-dt / 4)
        turnX = turnX * leak + m.rotationRate.x * dt
        turnY = turnY * leak + m.rotationRate.y * dt
        tiltAngle = Self.toInterface(CGPoint(x: -turnY, y: turnX), interface == .unknown ? .landscapeRight : interface)
        tiltHistory.append((t: t, a: tiltAngle))
        while let first = tiltHistory.first, t - first.t > 0.6 { tiltHistory.removeFirst() }
    }

    /// 某一时刻（摄像头那一帧拍下时）手机转到哪了：在记录里插值
    private func tilt(at t: Double) -> CGPoint {
        guard let last = tiltHistory.last, let first = tiltHistory.first else { return tiltAngle }
        if t >= last.t { return last.a }
        if t <= first.t { return first.a }
        var prev = first
        for e in tiltHistory {
            if e.t >= t {
                let span = e.t - prev.t
                let k = CGFloat(span > 0 ? (t - prev.t) / span : 1)
                return CGPoint(x: prev.a.x + (e.a.x - prev.a.x) * k, y: prev.a.y + (e.a.y - prev.a.y) * k)
            }
            prev = e
        }
        return last.a
    }

    /// 设备坐标（x 向右、y 向上，竖拿时）→ 界面坐标（x 向右、y 向下）
    private static func toInterface(_ d: CGPoint, _ o: UIInterfaceOrientation) -> CGPoint {
        switch o {
        // 界面 landscapeLeft：设备顶朝右
        case .landscapeLeft: CGPoint(x: d.y, y: d.x)
        case .landscapeRight: CGPoint(x: -d.y, y: -d.x)
        case .portraitUpsideDown: CGPoint(x: -d.x, y: d.y)
        default: CGPoint(x: d.x, y: -d.y)
        }
    }

    /// 摄像头量到的移动和陀螺仪算出来的，每 0.25 秒对一次：同向就加分，反向就减分；分数够了才用，反了就翻过来
    private func checkTilt(_ camDelta: CGPoint, tilt now: CGPoint, at t: Double) {
        let gain = CGFloat(tiltGain)
        let tiltNow = CGPoint(x: now.x * gain, y: now.y * gain)
        windowCam.x += camDelta.x
        windowCam.y += camDelta.y
        if windowStart == 0 {
            windowStart = t
            windowTilt = tiltNow
            return
        }
        guard t - windowStart >= 0.25 else { return }
        let dTilt = CGPoint(x: tiltNow.x - windowTilt.x, y: tiltNow.y - windowTilt.y)
        evidence.x = evidence.x * 0.96 + windowCam.x * dTilt.x
        evidence.y = evidence.y * 0.96 + windowCam.y * dTilt.y
        if abs(evidence.x) > 0.03 { tiltSign.x = evidence.x > 0 ? 1 : -1 }
        if abs(evidence.y) > 0.03 { tiltSign.y = evidence.y > 0 ? 1 : -1 }
        windowCam = .zero
        windowTilt = tiltNow
        windowStart = t
    }

    /// 眼睛离屏幕多远（毫米）：滤一下；陀螺仪的换算跟着变（离得越远，手机转同样的角度，头在画面里挪得越多）
    private func noteDistance(_ mm: Double) {
        let d = distanceMM.map { $0 + (mm - $0) * 0.15 } ?? mm
        distanceMM = d
        tiltGain = min(6, max(1.5, d / 120))
        let cm = Int((d / 10).rounded())
        if eyeDistanceCM.map({ abs($0 - cm) >= 2 }) ?? true { eyeDistanceCM = cm }
    }

    // MARK: 画面方向

    /// 新建一个旋转协调器（每换一颗摄像头一个），盯着它给的「按重力摆正」的角度
    private func watchRotation() {
        angleObservation?.invalidate()
        angleObservation = nil
        coordinator = nil
        captureAngle = nil
        guard let device = input?.rotationDevice else { return }
        let c = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        coordinator = c
        captureAngle = c.videoRotationAngleForHorizonLevelCapture
        angleObservation = c.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { co, _ in
            let a = co.videoRotationAngleForHorizonLevelCapture
            Task { @MainActor in
                let me = HeadTracker.shared
                guard me.coordinator === co else { return }
                me.captureAngle = a
                me.applyOrientation()
            }
        }
    }

    private func notePhysical(_ o: UIDeviceOrientation) {
        if o.isValidInterfaceOrientation { physical = o }
    }

    /// 算出交给 Vision 的方向：画面转正（对着界面，不是对着重力）再左右翻（像镜子：人往自己的左边挪，人脸框也往屏幕左边挪）。
    /// 协调器给的是「按重力摆正」要转的角度；界面方向和设备方向不一致时（躺着看、锁了方向），差多少补多少。
    /// 前置（对着人的）摄像头：设备往一个方向转，画面要转的角度往反方向变，所以是「+ 设备 − 界面」
    private func applyOrientation() {
        guard let input else { return }
        let ui = interface == .unknown ? UIInterfaceOrientation.landscapeRight : interface
        var angle: Int
        if let a = captureAngle, a.isFinite {
            let device = physical.isValidInterfaceOrientation ? Self.turn(physical) : Self.turn(ui)
            angle = Int(a.rounded()) + device - Self.turn(ui)
        } else {
            // 还没拿到角度：普通 iPhone 前置摄像头的那一套（竖拿 90°，界面 landscapeLeft 0°…）
            angle = 90 - Self.turn(ui)
        }
        angle += fix
        let o = Self.mirrored(angle)
        guard o != applied else { return }
        applied = o
        input.setOrientation(o)
        // 方向换了，校准作废；没看到脸时状态不变（轮着试方向时提示不来回闪）
        neutral = nil
        samples = []
        resetWorld()
        if status == .tracking { status = .calibrating }
    }

    /// 界面方向相对竖拿转了多少（度）
    private static func turn(_ o: UIInterfaceOrientation) -> Int {
        switch o {
        case .landscapeLeft: 90
        case .landscapeRight: 270
        case .portraitUpsideDown: 180
        default: 0
        }
    }

    /// 设备方向（设备的 landscapeRight 就是界面的 landscapeLeft）
    private static func turn(_ o: UIDeviceOrientation) -> Int {
        switch o {
        case .landscapeRight: 90
        case .landscapeLeft: 270
        case .portraitUpsideDown: 180
        default: 0
        }
    }

    /// 顺时针转多少度再左右翻
    private static func mirrored(_ angle: Int) -> CGImagePropertyOrientation {
        switch ((angle % 360) + 360) % 360 {
        case 45..<135: .leftMirrored
        case 135..<225: .downMirrored
        case 225..<315: .rightMirrored
        default: .upMirrored
        }
    }

    /// 换了摄像头、转了屏：方向重新找（补转清零，重新等正着的脸）
    private func resetSearch() {
        fix = 0
        rolled = 0
        upright = 0
        confirmed = false
        searchFrom = CACurrentMediaTime()
        lastTurn = searchFrom
    }

    /// 再转 90° 试一次
    private func turnFurther() {
        fix = (fix + 90) % 360
        rolled = 0
        upright = 0
        applyOrientation()
        Perf.log("parallax camera turn → \(fix)°")
    }

    // MARK: 一帧

    /// 追踪那边认完一帧（人脸框、两眼都是 Vision 坐标：0…1、原点在左下；没认到是 nil）。captured：那一帧拍下的时刻（主机时钟）
    private func ingest(_ face: HeadFace?, at captured: Double, generation gen: Int) {
        guard users > 0, input != nil, gen == generation else { return }
        let now = CACurrentMediaTime()
        // 万一给的不是同一个钟：按收到的时刻
        let t = abs(captured - now) < 2 ? captured : now
        // 隔了 1 秒以上才来帧（被打断、退到过后台）：认脸从现在重新算时间，不当成「一直认不到」
        if lastFrameT > 0, t - lastFrameT > 1 { sourceStart = now }
        lastFrameT = t
        guard let face, face.metric != nil || face.box.width > 0.03 else {
            if t - lastFace > 0.5, status == .tracking || status == .calibrating { status = .noFace }
            // 看不到脸：先停在原地（holdTime 内不动、不往前推），再按临界阻尼弹簧慢慢回正中（不过冲、不来回晃、按真实帧间隔走）。
            // 手机转动（陀螺仪）照常算进去，画面不会「死」住
            if neutral != nil, worldT > 0, lastFace > 0 {
                let dt = lostStepT > 0 ? min(0.1, max(0, t - lostStepT)) : 0
                lostStepT = t
                regain = nil
                if t - lastFace <= Self.holdTime {
                    worldV = .zero
                    distanceV = 0
                } else if dt > 0 {
                    let sx = Self.spring(world.x, worldV.x, omega: Self.homeOmega, dt: dt)
                    let sy = Self.spring(world.y, worldV.y, omega: Self.homeOmega, dt: dt)
                    world = CGPoint(x: sx.x, y: sy.x)
                    worldV = CGPoint(x: sx.v, y: sy.v)
                    // 远近也一样慢慢回正中（1），画面的缩放不会一下子变
                    let sz = Self.spring(distance - 1, distanceV, omega: Self.homeOmega, dt: dt)
                    distance = 1 + sz.x
                    distanceV = sz.v
                }
                worldT = t
                let gain = CGFloat(tiltGain), tc = tilt(at: t)
                offset = CGPoint(x: min(1, max(-1, world.x + tiltSign.x * gain * tc.x)),
                                 y: min(1, max(-1, world.y + tiltSign.y * gain * tc.y)))
                fixating = false
            }
            if source == .trueDepth || source == .faceTracking {
                // ARKit 从（重新）开始到现在一张脸都没认到（iPhone Duo 合上 / 翻开以后它可能还盯着另一块屏的摄像头）：换 Vision。
                // 认到过又看不到了（人走开了）不算
                if lastFace < sourceStart, now - sourceStart > Self.arkitGiveUp {
                    fallBackToVision("\(Int(Self.arkitGiveUp)) 秒没认到脸")
                }
            } else if !confirmed, t - searchFrom > 2.5, t - lastTurn > 1.2 {
                // 这颗摄像头还没认到过正着的脸、又一直认不到：可能是方向不对，轮着转 90° 试
                lastTurn = t
                turnFurther()
            }
            return
        }
        // 隔了 regainGap 以上又认到脸：找回来了（已经校准过、有过位置才算）
        let regained = lastFace > 0 && t - lastFace > Self.regainGap && neutral != nil && worldT > 0
        lastFace = t
        lostStepT = 0
        if let roll = face.roll {
            if abs(roll) > 1.1 {
                // 人脸是横着 / 倒着的：画面方向不对。连着 6 帧这样就再转 90°
                upright = 0
                rolled += 1
                if rolled >= 6 {
                    lastTurn = t
                    turnFurther()
                }
                return
            }
            rolled = 0
            upright += 1
            if upright >= 10 { confirmed = true }
        }
        var s: Sample
        if let m = face.metric {
            // ARKit：两眼中点（米，按屏幕摆正）；尺子固定（12 厘米一个单位）；远近直接按离屏幕的距离
            s = Sample(x: m.x, y: m.y, w: Self.faceWidthM, d: max(m.z, 0.05))
        } else {
            // 视点：两眼中点（认不到五官时按人脸框估：眼睛约在 62% 高）；尺子：两眼距离折成脸宽，转头时按 cos 补回来
            let yawCos = face.yaw.map { max(0.5, cos($0)) } ?? 1
            let eye = face.eyes ?? CGPoint(x: face.box.midX, y: face.box.minY + face.box.height * 0.62)
            let width = face.eyeSpan.map { Double($0) / 0.42 / yawCos } ?? Double(face.box.width)
            s = Sample(x: Double(eye.x), y: Double(eye.y), w: width, d: 1 / max(width, 0.01))
        }
        if let mm = face.distanceMM, mm.isFinite, mm > 80, mm < 3000 { noteDistance(mm) }
        if let l = face.light { noteLight(l, at: t) }
        s = monoAdjust(s, face, at: t)
        guard let n = neutral else {
            status = .calibrating
            samples.append(s)
            if samples.count >= Self.calibrationFrames {
                let k = Double(samples.count)
                neutral = Sample(x: samples.map(\.x).reduce(0, +) / k,
                                 y: samples.map(\.y).reduce(0, +) / k,
                                 w: samples.map(\.w).reduce(0, +) / k,
                                 d: samples.map(\.d).reduce(0, +) / k)
                samples = []
                resetWorld()
            }
            return
        }
        status = .tracking
        let frameDt = lastSampleT > 0 ? min(0.2, max(0, t - lastSampleT)) : 0
        lastSampleT = t
        let unit = max(n.w, 0.05) * Self.span
        let gain = CGFloat(tiltGain)
        // 摄像头这一帧量到的（画面坐标；Vision 的 y 向上，屏幕的 y 向下）
        let cam = CGPoint(x: CGFloat((s.x - n.x) / unit), y: CGFloat(-(s.y - n.y) / unit))
        // 去掉拍这一帧时手机自己转的那部分：剩下的是头在「世界」里的位置
        let tc = tilt(at: t)
        let raw = CGPoint(x: cam.x - tiltSign.x * gain * tc.x, y: cam.y - tiltSign.y * gain * tc.y)
        if regained {
            // 找回来了：从画面现在的位置（停着的、正在回正中的那一处）按最小加加速度曲线过渡到真的位置，不跳
            regainStart(to: raw, at: t)
        } else if worldT > 0, regain == nil {
            // 一帧里跳得太远：先不信，连着 3 帧都这样才当真——也不跳，和找回来一样过渡过去（换了一张脸、头一下挪远了）
            let h = CGFloat(min(max(t - worldT, 0), 0.1))
            let jump = hypot(raw.x - (world.x + worldV.x * h), raw.y - (world.y + worldV.y * h))
            if jump > CGFloat(Self.jumpLimit) {
                jumps += 1
                if jumps < 3 { return }
                regainStart(to: raw, at: t)
            }
        }
        jumps = 0
        let wx = CGFloat(fx.filter(Double(raw.x), at: t))
        let wy = CGFloat(fy.filter(Double(raw.y), at: t))
        let vx = CGFloat(fx.velocity), vy = CGFloat(fy.velocity)
        if let g = regain, t - g.start < g.dur {
            // 过渡中：起点 →（一直在跟的）真实位置，按最小加加速度曲线的进度混；速度也按曲线算（上屏预测用）
            let u = (t - g.start) / g.dur
            let prog = CGFloat(Self.minJerk(u)), rate = CGFloat(Self.minJerkRate(u) / g.dur)
            world = CGPoint(x: g.from.x + (wx - g.from.x) * prog, y: g.from.y + (wy - g.from.y) * prog)
            worldV = CGPoint(x: vx * prog + (wx - g.from.x) * rate, y: vy * prog + (wy - g.from.y) * rate)
        } else {
            regain = nil
            world = CGPoint(x: wx, y: wy)
            worldV = CGPoint(x: vx, y: vy)
        }
        worldT = t
        var dz = CGFloat(fz.filter(s.d / max(n.d, 1e-6), at: t))
        if let g = regain, t - g.start < g.dur {
            // 过渡中远近也按同一条曲线混过去
            dz = g.fromZ + (dz - g.fromZ) * CGFloat(Self.minJerk((t - g.start) / g.dur))
        }
        // 画面坐标里的（拍下那一刻）：控件那一层用
        let next = CGPoint(x: min(1, max(-1, world.x + tiltSign.x * gain * tc.x)),
                           y: min(1, max(-1, world.y + tiltSign.y * gain * tc.y)))
        // 过渡中画面的挪动不是摄像头量到的：不拿来核对陀螺仪的方向
        if regain == nil { checkTilt(CGPoint(x: next.x - offset.x, y: next.y - offset.y), tilt: tc, at: t) }
        offset = next
        distance = min(1.6, max(0.6, dz))
        // 换了坐姿：头稳着的时候，正中慢慢跟过去（左右上下 20 秒、远近 30 秒）
        if frameDt > 0, hypot(worldV.x, worldV.y) < 0.25 {
            let k = min(1, frameDt / 20)
            let kz = min(1, frameDt / 30)
            neutral = Sample(x: n.x + (s.x - n.x) * k, y: n.y + (s.y - n.y) * k, w: n.w + (s.w - n.w) * kz, d: n.d + (s.d - n.d) * kz)
        }
        updateGaze(face, head: cam, at: t)
    }

    /// 开始一段过渡：从画面现在的位置到 target（时长随距离：0.35～0.9 秒，像眼跳——幅度越大用时越长）。
    /// 滤波从 target 重新开始（不把丢之前的速度带过来）
    private func regainStart(to target: CGPoint, at t: Double) {
        // 上一段还没走完也一样：world 就是画面这会儿走到的地方，从这儿接着来
        let from = world
        fx.reset()
        fy.reset()
        let d = Double(hypot(target.x - from.x, target.y - from.y))
        regain = (from: from, fromZ: distance, start: t, dur: min(0.9, max(0.35, 0.35 + 0.5 * d)))
        // 远近的滤波也从新的地方重新开始（隔了很久，旧的状态只会让它一下子跳过去）
        fz.reset()
        distanceV = 0
        jumps = 0
    }

    /// 最小加加速度曲线（Flash & Hogan 1985）：进度 0…1 → 0…1，两头的速度、加速度都是 0
    private static func minJerk(_ u: Double) -> Double {
        let u = min(1, max(0, u))
        return u * u * u * (10 + u * (-15 + 6 * u))
    }

    /// 上面那条曲线对进度的导数（30u²(1−u)²）
    private static func minJerkRate(_ u: Double) -> Double {
        let u = min(1, max(0, u))
        return 30 * u * u * (1 - u) * (1 - u)
    }

    /// 临界阻尼弹簧往 0 走一步（精确解，和帧率无关）：x'' = −2ωx' − ω²x
    private static func spring(_ x: CGFloat, _ v: CGFloat, omega: Double, dt: Double) -> (x: CGFloat, v: CGFloat) {
        let x0 = Double(x), v0 = Double(v)
        let e = exp(-omega * dt)
        let b = v0 + omega * x0
        return (CGFloat((x0 + b * dt) * e), CGFloat((v0 - omega * b * dt) * e))
    }
}

/// One Euro 滤波（Casiez 2012）：慢的时候截止频率低（压抖动），快的时候跟着速度升高（不拖）
struct OneEuro {
    var minCutoff: Double
    var beta: Double
    var dCutoff = 1.0
    private var x: Double?
    private var dx = 0.0
    private var t: Double?

    init(minCutoff: Double = 1.0, beta: Double = 0.4) {
        self.minCutoff = minCutoff
        self.beta = beta
    }

    /// 平滑过的速度（每秒）：拿来往前预测一点
    var velocity: Double { dx }

    mutating func reset() {
        x = nil
        t = nil
        dx = 0
    }

    mutating func filter(_ v: Double, at now: Double) -> Double {
        guard let px = x, let pt = t, now > pt else {
            x = v
            t = now
            return v
        }
        let dt = now - pt
        func alpha(_ cutoff: Double) -> Double {
            let tau = 1 / (2 * Double.pi * cutoff)
            return 1 / (1 + tau / dt)
        }
        dx += alpha(dCutoff) * ((v - px) / dt - dx)
        let nx = px + alpha(minCutoff + beta * abs(dx)) * (v - px)
        x = nx
        t = now
        return nx
    }
}

enum HeadCameraError: Error {
    case noCamera
}

/// 一帧认到的：人脸框、歪了多少、两眼的中点和距离（Vision 坐标，0…1、原点在左下），还有离摄像头多远、视线、眨眼
struct HeadFace: Sendable {
    var box: CGRect
    /// 人脸歪了多少（弧度；正着是 0，横着 / 倒着说明画面方向不对）
    var roll: Double?
    /// 左右转头（弧度）：两眼距离按 cos 变短，补回来
    var yaw: Double? = nil
    var eyes: CGPoint?
    var eyeSpan: CGFloat?
    /// 眼睛离摄像头多远（毫米）
    var distanceMM: Double? = nil
    /// 视线的原始特征（GazeCalibration.swift）
    var gaze: SIMD2<Double>? = nil
    /// 闭着眼（眨眼）：这一帧的视线不用
    var blink = false
    /// ARKit：两眼中点（米，按屏幕摆正：x 向右、y 向上、z 离屏幕多远）。有它就不看上面的人脸框、两眼
    var metric: SIMD3<Double>? = nil
    /// 单眼模式：左、右眼闭了多少（0 睁开 … 1 闭上）
    var lidL: Double? = nil
    var lidR: Double? = nil
    /// 单眼模式：左、右眼各自的位置（和视点同一套单位：ARKit 是米，Vision 是按画面宽量的坐标；y 向上）
    var sideL: SIMD2<Double>? = nil
    var sideR: SIMD2<Double>? = nil
    /// ARKit 估到的房间主光源：屏幕坐标里光走的方向（x 向右、y 向上、z 朝人）+ 亮度（流明）
    var light: SIMD4<Double>? = nil
}

/// 前置摄像头 + Vision（后备的那一路；自己的串行队列上跑；能 60 帧就 60 帧，小尺寸就够认人脸框）
final class HeadCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, HeadSource, @unchecked Sendable {
    let device: AVCaptureDevice
    /// iPhone Duo：现在从哪一颗取画面（开始时）
    let label: String?
    var rotationDevice: AVCaptureDevice? { device }
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "us.cuven.headtracker", qos: .userInitiated)
    private let request: VNDetectFaceRectanglesRequest = {
        let r = VNDetectFaceRectanglesRequest()
        // 第 3 版才给人脸的 roll（用来发现画面方向不对）和 yaw
        r.revision = VNDetectFaceRectanglesRequestRevision3
        return r
    }()
    private let orientation = OSAllocatedUnfairLock(initialState: CGImagePropertyOrientation.leftMirrored)
    private let landmarks: VNDetectFaceLandmarksRequest = {
        let r = VNDetectFaceLandmarksRequest()
        r.revision = VNDetectFaceLandmarksRequestRevision3
        return r
    }()
    private let report: @Sendable (HeadFace?, Double) -> Void
    private var constituent: NSKeyValueObservation?
    /// 选中的那档帧率范围（60 帧那种格式里的）；没有就是 nil，照预设的 30 帧
    private var rates: AVFrameRateRange?
    private var thermal: NSObjectProtocol?
    private var interruptions: [NSObjectProtocol] = []

    init(report: @escaping @Sendable (HeadFace?, Double) -> Void, switched: @escaping @Sendable (String?) -> Void,
         paused: @escaping @Sendable (Bool) -> Void) throws {
        self.report = report
        // iPhone Duo 上这两种都给「虚拟前置摄像头」（跟着 App 所在的那块屏换）；别的机型就是那颗前置摄像头
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera],
                                                     mediaType: .video, position: .front).devices.first
        guard let device = found ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw HeadCameraError.noCamera
        }
        self.device = device
        label = HeadCamera.label(of: device.isVirtualDevice ? device.activePrimaryConstituent : device)
        super.init()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        // 只取画面，不碰 App 的声音（放片子的那一类见 PlaybackAudio）
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw HeadCameraError.noCamera
        }
        session.addInput(input)
        session.addOutput(output)
        // 一秒 60 帧：头动起来采样间隔减半、跟得更紧（输入加进会话以后再换格式，不然会被会话改回去）
        rates = HeadCamera.preferFast(device)
        // 画面原样（不让连接自己翻）：转正、翻成镜子都交给 Vision 的方向参数，算法里只有一套规矩
        if let c = output.connection(with: .video) {
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = false
            }
            // 每帧带上内参（焦距）：按平均瞳距估眼睛离屏幕多远
            if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }
        // iPad 分屏、台前调度时也接着用摄像头（系统允许这个 App 这么做时）；不允许就会被收回，下面的通知里回正中、提示一句
        if session.isMultitaskingCameraAccessSupported { session.isMultitaskingCameraAccessEnabled = true }
        session.commitConfiguration()
        output.setSampleBufferDelegate(self, queue: queue)
        if device.isVirtualDevice {
            constituent = device.observe(\.activePrimaryConstituent, options: [.new]) { d, _ in
                switched(HeadCamera.label(of: d.activePrimaryConstituent))
            }
        }
        // 设备热了（serious 以上）降回 30 帧，凉下来再回 60
        thermal = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                                         queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.applyRate() }
        }
        applyRate()
        interruptions = [
            NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session,
                                                   queue: nil) { _ in paused(true) },
            NotificationCenter.default.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session,
                                                   queue: nil) { _ in paused(false) },
        ]
    }

    /// 能到 60 帧、也能降到 30 帧（暗处自动曝光要更长的曝光时间：看电影常在暗处）的格式里尺寸最小的
    private static func preferFast(_ device: AVCaptureDevice) -> AVFrameRateRange? {
        var best: (format: AVCaptureDevice.Format, range: AVFrameRateRange, pixels: Int)?
        for f in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            // 不小于 VGA（人坐得远时脸小，太小的画面五官点会抖），也不要大的（白费 Vision 的时间）
            guard d.width >= 640, d.width <= 1920, d.height <= 1440 else { continue }
            for r in f.videoSupportedFrameRateRanges where r.maxFrameRate >= 59 && r.minFrameRate <= 30 {
                let px = Int(d.width) * Int(d.height)
                if best == nil || px < best!.pixels { best = (f, r, px) }
            }
        }
        guard let best, (try? device.lockForConfiguration()) != nil else { return nil }
        device.activeFormat = best.format
        device.unlockForConfiguration()
        return best.range
    }

    /// 帧率：凉的时候最快 60（不快过这一档支持的），暗处可以慢到 30；热了就固定最快 30。暗处能开系统的低光增强就开
    private func applyRate() {
        guard let r = rates, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        // 都夹在这一档支持的范围里（超出去会抛 Objective-C 异常）
        let fastest = r.minFrameDuration
        let slowest = r.maxFrameDuration
        func clamp(_ t: CMTime) -> CMTime { CMTimeMaximum(fastest, CMTimeMinimum(slowest, t)) }
        let thirty = clamp(CMTime(value: 1, timescale: 30))
        device.activeVideoMinFrameDuration = hot ? thirty : clamp(CMTime(value: 1, timescale: 60))
        device.activeVideoMaxFrameDuration = thirty
        if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = true }
    }

    /// iPhone Duo 的两颗前置摄像头
    static func label(of d: AVCaptureDevice?) -> String? {
        guard let d else { return nil }
        if #available(iOS 27.1, *) {
            if d.deviceType == .builtInInnerUltraWideCamera { return "内屏摄像头" }
            if d.deviceType == .builtInOuterUltraWideCamera { return "外屏摄像头" }
        }
        return nil
    }

    deinit {
        constituent?.invalidate()
        if let thermal { NotificationCenter.default.removeObserver(thermal) }
        interruptions.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func setOrientation(_ o: CGImagePropertyOrientation) {
        orientation.withLock { $0 = o }
    }

    func start() {
        queue.async { self.session.startRunning() }
    }

    func stop() {
        constituent?.invalidate()
        constituent = nil
        queue.async { self.session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let t = pts.isFinite ? pts : CACurrentMediaTime()
        let o = orientation.withLock { $0 }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: o, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }
        // 好几张脸：取最大的（离得最近的那个人）
        guard let best = request.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else {
            report(nil, t)
            return
        }
        // 转正以后的画面宽高：五官的几何（眼宽、睁开多少、瞳孔位置）按真实比例算，不按 0…1 各自拉伸；
        // 位置、两眼距离也都按画面的宽量（Vision 的 0…1 是各按宽、高算的：不换算的话横屏时上下被放大、竖屏时被缩小）
        let w = CGFloat(CVPixelBufferGetWidth(pixels))
        let h = CGFloat(CVPixelBufferGetHeight(pixels))
        let sideways = [CGImagePropertyOrientation.left, .right, .leftMirrored, .rightMirrored].contains(o)
        let ow = sideways ? h : w
        let oh = sideways ? w : h
        let box = best.boundingBox
        var face = HeadFace(box: box, roll: best.roll?.doubleValue, yaw: best.yaw?.doubleValue)
        // 认不到五官时按人脸框估：眼睛约在 62% 高
        face.eyes = CGPoint(x: box.midX, y: (box.minY + box.height * 0.62) * oh / ow)
        // 再认这张脸的五官：两只眼睛各取两个眼角（眼眶上离得最远的两点）的中点，瞳孔在眼角之间的位置当视线特征
        landmarks.inputFaceObservations = [best]
        if (try? handler.perform([landmarks])) != nil, let f = landmarks.results?.first, let lm = f.landmarks,
           let le = lm.leftEye, let re = lm.rightEye, le.pointCount > 2, re.pointCount > 2 {
            let b = f.boundingBox
            func pixel(_ p: CGPoint) -> CGPoint {
                CGPoint(x: (b.minX + p.x * b.width) * ow, y: (b.minY + p.y * b.height) * oh)
            }
            let lEye = Self.eye(le.normalizedPoints.map(pixel), pupil: lm.leftPupil?.normalizedPoints.first.map(pixel))
            let rEye = Self.eye(re.normalizedPoints.map(pixel), pupil: lm.rightPupil?.normalizedPoints.first.map(pixel))
            let l = lEye.center
            let r = rEye.center
            face.eyes = CGPoint(x: (l.x + r.x) / 2 / ow, y: (l.y + r.y) / 2 / ow)
            face.eyeSpan = hypot((l.x - r.x) / ow, (l.y - r.y) / ow)
            // 单眼模式：两只眼各自在哪、闭了多少（睁开 ≈ 0.25，闭上 ≈ 0.08：0.2 以上算睁开，0.1 以下算闭上）
            face.sideL = SIMD2(Double(l.x / ow), Double(l.y / ow))
            face.sideR = SIMD2(Double(r.x / ow), Double(r.y / ow))
            face.lidL = Double(min(1, max(0, (0.2 - lEye.openness) / 0.1)))
            face.lidR = Double(min(1, max(0, (0.2 - rEye.openness) / 0.1)))
            face.blink = (lEye.openness + rEye.openness) / 2 < 0.13
            if let lg = lEye.gaze, let rg = rEye.gaze {
                face.gaze = SIMD2(Double(lg.x + rg.x) / 2, Double(lg.y + rg.y) / 2)
            }
            // 离摄像头多远：平均瞳距 63 毫米 × 焦距 ÷ 两眼的像素距离（转头时两眼距离按 cos 变短，补回来）
            let px = hypot(l.x - r.x, l.y - r.y)
            let yawCos = max(0.5, cos(face.yaw ?? 0))
            if px > 4, let fpx = focal(sampleBuffer, width: w) {
                face.distanceMM = Double(fpx) * 63 / (Double(px) / yawCos)
            }
        }
        report(face, t)
    }

    /// 一只眼（像素坐标）：两个眼角的中点、睁开多少（上下宽 ÷ 眼宽）、瞳孔在两眼角之间的位置（沿眼角连线、垂直它，按眼宽算）
    private static func eye(_ pts: [CGPoint], pupil: CGPoint?) -> (center: CGPoint, openness: CGFloat, gaze: CGPoint?) {
        var a = pts[0]
        var b = pts[pts.count - 1]
        var widest: CGFloat = -1
        for i in 0..<pts.count {
            for j in (i + 1)..<pts.count {
                let d = hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y)
                if d > widest {
                    widest = d
                    a = pts[i]
                    b = pts[j]
                }
            }
        }
        // 统一从左往右
        if a.x > b.x { swap(&a, &b) }
        let center = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let width = max(widest, 1e-4)
        let axis = CGPoint(x: (b.x - a.x) / width, y: (b.y - a.y) / width)
        var lo: CGFloat = 0
        var hi: CGFloat = 0
        for p in pts {
            let across = axis.x * (p.y - center.y) - axis.y * (p.x - center.x)
            lo = min(lo, across)
            hi = max(hi, across)
        }
        var gaze: CGPoint?
        if let p = pupil {
            let dx = p.x - center.x
            let dy = p.y - center.y
            gaze = CGPoint(x: (axis.x * dx + axis.y * dy) / width, y: (axis.x * dy - axis.y * dx) / width)
        }
        return (center, (hi - lo) / width, gaze)
    }

    /// 焦距（像素）：每帧带的内参；没带就按这一档格式的水平视角算
    private func focal(_ sb: CMSampleBuffer, width: CGFloat) -> CGFloat? {
        if let data = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
            let m = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) }
            if m.columns.0.x > 1 { return CGFloat(m.columns.0.x) }
        }
        let fov = Double(device.activeFormat.videoFieldOfView)
        guard fov > 1, fov < 179 else { return nil }
        return width / 2 / CGFloat(tan(fov * .pi / 360))
    }
}
