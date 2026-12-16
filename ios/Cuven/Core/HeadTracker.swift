import AVFoundation
import Observation
import UIKit
import Vision
import os

// 头部追踪（用户要求 2026-12-16「动态视差渲染（Head-Coupled Perspective）」，先做第 1 步原型）：
// 前置摄像头 + Vision 认人脸框，算出头相对「校准时的位置」往哪边偏了多少、离屏幕近了还是远了。
// · 只在视差观影开着时开摄像头（顶上会亮绿点，这是系统的）。画面不存、不传：每一帧只取人脸框的位置和大小，用完就丢；
// · 偏移按「几个脸宽」算（人脸框的宽当尺子），离远离近都差不多；One Euro 滤波压抖动——慢慢动时稳、快动时跟得上；
// · 开始时（和转屏以后）把头的位置当作正中：前 12 帧（约 0.4 秒）取平均；「重新校准」再取一次；
// · 设备太热（thermalState 严重以上）先停，凉下来再开；退到后台系统会自己停摄像头。
// 前置摄像头的画面方向：按界面方向换成「立着、像镜子那样」交给 Vision（和 Apple 人脸追踪示例同一套对应关系），
// 所以人往自己的左边挪，人脸框也往左挪，正好是屏幕上的左。

@MainActor
@Observable
final class HeadTracker {
    static let shared = HeadTracker()

    enum Status: Equatable {
        case off, starting, calibrating, tracking, noFace, denied
        case unavailable(String)
    }

    private(set) var status: Status = .off
    /// 头偏了多少：x 向右、y 向下，−1…1（±1 ≈ 挪了 1.2 个脸宽，约 18 厘米）
    private(set) var offset: CGPoint = .zero
    /// 远近：校准时 1，凑近 < 1，离远 > 1
    private(set) var distance: CGFloat = 1

    @ObservationIgnored private var users = 0
    @ObservationIgnored private var camera: HeadCamera?
    @ObservationIgnored private var neutral: Sample?
    @ObservationIgnored private var samples: [Sample] = []
    @ObservationIgnored private var fx = OneEuro()
    @ObservationIgnored private var fy = OneEuro()
    @ObservationIgnored private var fz = OneEuro(minCutoff: 0.5, beta: 0.2)
    @ObservationIgnored private var lastFace: Double = 0
    @ObservationIgnored private var orientation: UIInterfaceOrientation = .unknown
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?

    private struct Sample {
        var x: Double
        var y: Double
        var w: Double
    }

    /// 挪多少算到头：1.2 个脸宽
    private static let span = 1.2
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
        camera?.stop()
        camera = nil
        status = .off
        offset = .zero
        distance = 1
        if let t = thermalObserver {
            NotificationCenter.default.removeObserver(t)
            thermalObserver = nil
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
        guard o != .unknown, o != orientation else { return }
        orientation = o
        camera?.setOrientation(Self.visionOrientation(o))
        if camera != nil { recalibrate() }
    }

    private func launch() {
        guard camera == nil, users > 0 else { return }
        if Self.tooHot {
            status = .unavailable("设备太热，视差先停了")
            return
        }
        do {
            let c = try HeadCamera { box, t in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HeadTracker.shared.ingest(box, at: t) }
                }
            }
            c.setOrientation(Self.visionOrientation(orientation == .unknown ? .landscapeRight : orientation))
            camera = c
            c.start()
            status = .calibrating
        } catch {
            status = .unavailable("前置摄像头打不开")
        }
    }

    private func thermalChanged() {
        guard users > 0 else { return }
        if Self.tooHot {
            camera?.stop()
            camera = nil
            status = .unavailable("设备太热，视差先停了")
        } else if camera == nil, case .unavailable = status {
            neutral = nil
            samples = []
            launch()
        }
    }

    /// 摄像头那边认完一帧（box：Vision 的人脸框，0…1、原点在左下；没认到是 nil）
    private func ingest(_ box: CGRect?, at t: Double) {
        guard users > 0, camera != nil else { return }
        guard let box, box.width > 0.03 else {
            if t - lastFace > 0.5, status == .tracking || status == .calibrating { status = .noFace }
            // 看不到脸：慢慢回正中
            if status == .noFace { offset = CGPoint(x: offset.x * 0.9, y: offset.y * 0.9) }
            return
        }
        lastFace = t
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
        let dx = fx.filter((s.x - n.x) / unit, at: t)
        let dy = fy.filter((s.y - n.y) / unit, at: t)
        let dz = fz.filter(n.w / max(s.w, 0.01), at: t)
        // Vision 的 y 向上，屏幕的 y 向下
        offset = CGPoint(x: min(1, max(-1, dx)), y: min(1, max(-1, -dy)))
        distance = CGFloat(min(1.6, max(0.6, dz)))
    }

    /// 前置摄像头：按界面方向，把画面转成「立着、像镜子那样」
    static func visionOrientation(_ o: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch o {
        case .portraitUpsideDown: .rightMirrored
        // 界面的 landscapeLeft 是设备的 landscapeRight
        case .landscapeLeft: .upMirrored
        case .landscapeRight: .downMirrored
        default: .leftMirrored
        }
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
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "us.cuven.headtracker", qos: .userInitiated)
    private let request = VNDetectFaceRectanglesRequest()
    private let orientation = OSAllocatedUnfairLock(initialState: CGImagePropertyOrientation.leftMirrored)
    private let report: @Sendable (CGRect?, Double) -> Void

    init(report: @escaping @Sendable (CGRect?, Double) -> Void) throws {
        self.report = report
        super.init()
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw HeadCameraError.noCamera
        }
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
        session.commitConfiguration()
        output.setSampleBufferDelegate(self, queue: queue)
    }

    func setOrientation(_ o: CGImagePropertyOrientation) {
        orientation.withLock { $0 = o }
    }

    func start() {
        queue.async { self.session.startRunning() }
    }

    func stop() {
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
        report(best?.boundingBox, t)
    }
}
