import AVFoundation
import Observation
import UIKit
import Vision
import os

// 头部追踪（用户要求 2026-12-16「动态视差渲染（Head-Coupled Perspective）」）：
// 前置摄像头 + Vision 认人脸框，算出头相对「校准时的位置」往哪边偏了多少、离屏幕近了还是远了。
// · 只在视差观影开着时开摄像头（会亮绿点，这是系统的）。画面不存、不传：每一帧只取人脸框的位置、大小、歪了多少，用完就丢；
// · 偏移按「几个脸宽」算（人脸框的宽当尺子），离远离近都差不多；One Euro 滤波压抖动——慢慢动时稳、快动时跟得上；
//   摄像头到屏幕约慢 40 毫秒，按滤出来的速度往前推这么多（跟手）；
// · 开始时（转屏、换摄像头以后也一样）把头的位置当作正中：前 12 帧（约 0.4 秒）取平均；「重新校准」再取一次；
// · 设备太热（thermalState 严重以上）先停，凉下来再开；退到后台系统会自己停摄像头。
//
// iPhone Duo（用户提醒「注意 iPhone Duo 内外屏的摄像头位置」，照 Apple 的《Choosing a camera by the direction it faces》）：
// · 两块屏各有一颗前置摄像头：外屏那颗在角上（侧边那一列顶上，一直露着）；内屏那颗藏在屏幕底下，开着时屏上出现一块
//   「保留区」（reservedRegions(kind: .occlusion)），界面要让开——视差观影的控件按它让（ParallaxPlayer.swift 的 CameraClearance）。
// · 这里用的是系统的「虚拟前置摄像头」（.builtInWideAngleCamera / .builtInUltraWideCamera、前置）：它从 App 所在那块屏上面的
//   那颗取画面，合上、翻开时自己换；activePrimaryConstituent 说现在是哪一颗。一换就重新校准（两颗离屏幕正中的位置、视角都不一样）。
// · 两颗的安装方向不一样，App 换屏时画面要转的角度也跟着变：不能再按「普通 iPhone 前置摄像头」写死。角度改由
//   AVCaptureDevice.RotationCoordinator 给（它按重力算：和界面方向不一致时——躺着看、锁了方向——按设备方向和界面方向的差补回来），
//   每换一次摄像头新建一个。万一还是不对：人脸框会是横着、倒着的（roll 接近 ±90° / 180°），连着几帧这样就把画面再转 90° 试，
//   一直认不到脸也轮着试，直到认到正着的脸为止。
// · 摄像头离屏幕正中多远不影响左右上下：偏移是相对校准那一刻的头算的，摄像头在角上、在屏下，只是校准时人脸在取景框里的位置不同。

@MainActor
@Observable
final class HeadTracker {
    static let shared = HeadTracker()

    enum Status: Equatable {
        case off, starting, calibrating, tracking, noFace, denied
        case unavailable(String)
    }

    private(set) var status: Status = .off
    /// 头偏了多少：x 向右、y 向下，−1…1（±1 ≈ 挪了 0.8 个脸宽，约 12 厘米）
    private(set) var offset: CGPoint = .zero
    /// 远近：校准时 1，凑近 < 1，离远 > 1
    private(set) var distance: CGFloat = 1
    /// iPhone Duo 上现在是哪一颗（「外屏摄像头」/「内屏摄像头」）；别的机型 nil
    private(set) var cameraLabel: String?

    @ObservationIgnored private var users = 0
    @ObservationIgnored private var camera: HeadCamera?
    @ObservationIgnored private var neutral: Sample?
    @ObservationIgnored private var samples: [Sample] = []
    @ObservationIgnored private var fx = OneEuro(minCutoff: 1.4, beta: 0.9)
    @ObservationIgnored private var fy = OneEuro(minCutoff: 1.4, beta: 0.9)
    @ObservationIgnored private var fz = OneEuro(minCutoff: 0.5, beta: 0.2)
    @ObservationIgnored private var lastFace: Double = 0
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
    @ObservationIgnored private var deviceObserver: NSObjectProtocol?

    private struct Sample {
        var x: Double
        var y: Double
        var w: Double
    }

    /// 挪多少算到头：0.8 个脸宽（约 12 厘米；全沉浸要头稍微一动就看得出来，用户要求「我要全沉浸3D」）
    private static let span = 0.8
    /// 摄像头 → 屏幕大约慢 40 毫秒（取景、认脸、滤波）：按速度往前推这么多
    private static let lead = 0.04
    /// 校准取几帧
    private static let calibrationFrames = 12

    private static var tooHot: Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// 开（几个画面在用就开着，最后一个关掉才关摄像头）
    func start() {
        users += 1
        guard users == 1 else { return }
        status = .starting
        neutral = nil
        samples = []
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
        status = .off
        offset = .zero
        distance = 1
        cameraLabel = nil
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

    /// 把现在的位置当正中
    func recalibrate() {
        neutral = nil
        samples = []
        if status == .tracking || status == .noFace { status = .calibrating }
    }

    /// 界面转了：画面方向跟着换，重新校准
    func setOrientation(_ o: UIInterfaceOrientation) {
        guard o != .unknown, o != interface else { return }
        interface = o
        resetSearch()
        applyOrientation()
    }

    private func launch() {
        guard camera == nil, users > 0 else { return }
        if Self.tooHot {
            status = .unavailable("设备太热，视差先停了")
            return
        }
        do {
            let c = try HeadCamera(report: { box, roll, t in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.ingest(box, roll: roll, at: t) }
                }
            }, switched: { label in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.cameraSwitched(label) }
                }
            })
            camera = c
            cameraLabel = c.label
            applied = nil
            resetSearch()
            watchRotation()
            applyOrientation()
            c.start()
            status = .calibrating
        } catch {
            status = .unavailable("前置摄像头打不开")
        }
    }

    private func shutCamera() {
        angleObservation?.invalidate()
        angleObservation = nil
        coordinator = nil
        captureAngle = nil
        camera?.stop()
        camera = nil
        applied = nil
    }

    private func thermalChanged() {
        guard users > 0 else { return }
        if Self.tooHot {
            shutCamera()
            status = .unavailable("设备太热，视差先停了")
        } else if camera == nil, case .unavailable = status {
            neutral = nil
            samples = []
            launch()
        }
    }

    /// iPhone Duo 合上 / 翻开：虚拟前置摄像头换了一颗。角度要重新拿、重新校准
    private func cameraSwitched(_ label: String?) {
        guard camera != nil else { return }
        cameraLabel = label
        resetSearch()
        watchRotation()
        applied = nil
        applyOrientation()
        Perf.log("parallax camera → \(label ?? "front")")
    }

    // MARK: 画面方向

    /// 新建一个旋转协调器（每换一颗摄像头一个），盯着它给的「按重力摆正」的角度
    private func watchRotation() {
        angleObservation?.invalidate()
        angleObservation = nil
        coordinator = nil
        captureAngle = nil
        guard let device = camera?.device else { return }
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
        guard let camera else { return }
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
        camera.setOrientation(o)
        // 方向换了，校准作废；没看到脸时状态不变（轮着试方向时提示不来回闪）
        neutral = nil
        samples = []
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

    /// 摄像头那边认完一帧（box：Vision 的人脸框，0…1、原点在左下；没认到是 nil。roll：人脸歪了多少，弧度）
    private func ingest(_ box: CGRect?, roll: Double?, at t: Double) {
        guard users > 0, camera != nil else { return }
        guard let box, box.width > 0.03 else {
            if t - lastFace > 0.5, status == .tracking || status == .calibrating { status = .noFace }
            // 看不到脸：慢慢回正中
            if status == .noFace { offset = CGPoint(x: offset.x * 0.9, y: offset.y * 0.9) }
            // 这颗摄像头还没认到过正着的脸、又一直认不到：可能是方向不对，轮着转 90° 试
            if !confirmed, t - searchFrom > 2.5, t - lastTurn > 1.2 {
                lastTurn = t
                turnFurther()
            }
            return
        }
        lastFace = t
        if let roll {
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
        let s = Sample(x: Double(box.midX), y: Double(box.midY), w: Double(box.width))
        guard let n = neutral else {
            status = .calibrating
            samples.append(s)
            if samples.count >= Self.calibrationFrames {
                let k = Double(samples.count)
                neutral = Sample(x: samples.map(\.x).reduce(0, +) / k,
                                 y: samples.map(\.y).reduce(0, +) / k,
                                 w: samples.map(\.w).reduce(0, +) / k)
                samples = []
                fx.reset()
                fy.reset()
                fz.reset()
            }
            return
        }
        status = .tracking
        let unit = max(n.w, 0.05) * Self.span
        let dx = fx.filter((s.x - n.x) / unit, at: t) + fx.velocity * Self.lead
        let dy = fy.filter((s.y - n.y) / unit, at: t) + fy.velocity * Self.lead
        let dz = fz.filter(n.w / max(s.w, 0.01), at: t)
        // Vision 的 y 向上，屏幕的 y 向下
        offset = CGPoint(x: min(1, max(-1, dx)), y: min(1, max(-1, -dy)))
        distance = CGFloat(min(1.6, max(0.6, dz)))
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

/// 前置摄像头 + Vision（自己的串行队列上跑；一秒 30 帧左右，VGA 大小就够认人脸框）
final class HeadCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let device: AVCaptureDevice
    /// iPhone Duo：现在从哪一颗取画面（开始时）
    let label: String?
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "us.cuven.headtracker", qos: .userInitiated)
    private let request: VNDetectFaceRectanglesRequest = {
        let r = VNDetectFaceRectanglesRequest()
        // 第 3 版才给人脸的 roll（用来发现画面方向不对）
        r.revision = VNDetectFaceRectanglesRequestRevision3
        return r
    }()
    private let orientation = OSAllocatedUnfairLock(initialState: CGImagePropertyOrientation.leftMirrored)
    private let report: @Sendable (CGRect?, Double?, Double) -> Void
    private var constituent: NSKeyValueObservation?

    init(report: @escaping @Sendable (CGRect?, Double?, Double) -> Void, switched: @escaping @Sendable (String?) -> Void) throws {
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
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw HeadCameraError.noCamera
        }
        session.addInput(input)
        session.addOutput(output)
        // 画面原样（不让连接自己翻）：转正、翻成镜子都交给 Vision 的方向参数，算法里只有一套规矩
        if let c = output.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        session.commitConfiguration()
        output.setSampleBufferDelegate(self, queue: queue)
        if device.isVirtualDevice {
            constituent = device.observe(\.activePrimaryConstituent, options: [.new]) { d, _ in
                switched(HeadCamera.label(of: d.activePrimaryConstituent))
            }
        }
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
        let best = request.results?.max { $0.boundingBox.width < $1.boundingBox.width }
        report(best?.boundingBox, best?.roll?.doubleValue, t)
    }
}
