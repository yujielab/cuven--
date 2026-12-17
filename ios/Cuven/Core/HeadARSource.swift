import ARKit
import AVFoundation
import os
import simd
import UIKit

// MARK: - ARKit 面部追踪（头部追踪的主力）
//
// 用户要求 2026-12-17「在没有原深感摄像头的机器上做到和有原深感摄像头一样的头部追踪和眼睛追踪」，「直接完整的增强追踪」：
// iOS 26 能装的机型都是 A12 以后的，ARKit 的面部追踪在这些机型上都能跑——有原深感的用红外点阵量深度（毫米级的距离，
// 暗处照样追），没有的用前置摄像头 + 系统的神经网络估 3D 人脸。两种给的是同一套东西：头在摄像头前面的 3D 位置和朝向、
// 两只眼睛的位置和朝向、视线看向哪（lookAtPoint）、眨眼。这里把它换算成和 Vision 那一路（HeadTracker.swift 的 HeadCamera）
// 一样的「画面里的两眼中点」，后面的校准、滤波、预测、视线校准共用一套；另外直接给眼睛离摄像头的距离（毫米）和视线的原始特征。
//
// 画面方向：ARKit 的画面（capturedImage）是传感器原本的横向、不翻转，和 HeadCamera 交给 Vision 的一样，所以投到画面上以后
// 照同一个 CGImagePropertyOrientation（RotationCoordinator 算的、转正再左右翻成镜子）换到「转正的镜像」里。
// 两个自检，不靠猜坐标系：
// · 正不正：人脸的「上」方向投到画面上，应该朝上；不朝上（横着、倒着）把 roll 报给 HeadTracker，它会再转 90° 试；
// · 是不是镜子：镜子里，你的左眼在左边。投出来左眼在右边（坐标系和猜的反了）就把横坐标翻过来；连着几帧一致才改，有迟滞。

/// 一路追踪的输入（ARKit 或者摄像头 + Vision）：各在自己的队列上算，结果交回主线程的 HeadTracker
protocol HeadSource: AnyObject, Sendable {
    /// 给旋转协调器用（算画面要转的角度）；没有就按普通 iPhone 前置摄像头的规矩
    var rotationDevice: AVCaptureDevice? { get }
    /// iPhone Duo 上是哪一颗；别的机型 nil
    var label: String? { get }
    func setOrientation(_ o: CGImagePropertyOrientation)
    func start()
    func stop()
}

final class HeadARSource: NSObject, ARSessionDelegate, HeadSource, @unchecked Sendable {
    /// 这台机器能不能跑 ARKit 面部追踪
    static var supported: Bool { ARFaceTrackingConfiguration.isSupported }

    let rotationDevice: AVCaptureDevice?
    let label: String? = nil
    /// 有原深感（红外点阵）
    let depth: Bool
    private let session = ARSession()
    private let queue = DispatchQueue(label: "us.cuven.headtracker.ar", qos: .userInitiated)
    private let orientation = OSAllocatedUnfairLock(initialState: CGImagePropertyOrientation.leftMirrored)
    private let report: @Sendable (HeadFace?, Double) -> Void
    private let failed: @Sendable (String) -> Void
    /// 镜像自检的票数（只在 queue 上动）：> 3 翻，< −3 不翻
    private var mirrorVotes = 0
    private var mirrored = false

    init(report: @escaping @Sendable (HeadFace?, Double) -> Void, failed: @escaping @Sendable (String) -> Void) {
        self.report = report
        self.failed = failed
        let trueDepth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        depth = trueDepth != nil
        rotationDevice = trueDepth ?? AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera],
                                                                       mediaType: .video, position: .front).devices.first
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    func setOrientation(_ o: CGImagePropertyOrientation) {
        orientation.withLock { $0 = o }
    }

    func start() {
        let c = ARFaceTrackingConfiguration()
        c.maximumNumberOfTrackedFaces = 1
        c.isLightEstimationEnabled = false
        // 能 60 帧就 60 帧，同样帧率里挑画面最小的（省电；人脸在近处，够用）
        let formats = ARFaceTrackingConfiguration.supportedVideoFormats
        let fast = formats.filter { $0.framesPerSecond >= 60 }
        if let f = (fast.isEmpty ? formats : fast).min(by: { $0.imageResolution.width < $1.imageResolution.width }) {
            c.videoFormat = f
        }
        session.run(c, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        session.pause()
    }

    // MARK: ARSessionDelegate（delegateQueue 上）

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        process(frame)
    }

    func session(_ session: ARSession, didFailWithError error: any Error) {
        failed(error.localizedDescription)
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        // 被别的 App 抢了摄像头、回来以后：重新开
        start()
    }

    // MARK: 一帧

    private func process(_ frame: ARFrame) {
        let t = frame.timestamp
        guard let anchor = frame.anchors.lazy.compactMap({ $0 as? ARFaceAnchor }).first(where: { $0.isTracked }) else {
            report(nil, t)
            return
        }
        let camera = frame.camera
        // 人脸在摄像头坐标里的位姿（摄像头朝 −z 看；x 向右、y 向上，按传感器原本的横向）
        let face = camera.transform.inverse * anchor.transform
        let leftEye = Self.position(face * anchor.leftEyeTransform)
        let rightEye = Self.position(face * anchor.rightEyeTransform)
        let mid = (leftEye + rightEye) / 2
        guard mid.z < -0.05 else {
            report(nil, t)
            return
        }
        let o = orientation.withLock { $0 }
        let K = camera.intrinsics
        let size = camera.imageResolution
        // 投到画面上（0…1，左上为原点），再按交给 Vision 的方向换到「转正的镜像」里
        func project(_ p: SIMD3<Float>) -> CGPoint {
            let d = max(-p.z, 0.01)
            let u = (K.columns.0.x * p.x / d + K.columns.2.x) / Float(max(size.width, 1))
            let v = (K.columns.1.y * -p.y / d + K.columns.2.y) / Float(max(size.height, 1))
            return Self.oriented(CGPoint(x: CGFloat(u), y: CGFloat(v)), o)
        }
        var l = project(leftEye)
        var r = project(rightEye)
        var m = project(mid)
        let upAxis = SIMD3<Float>(face.columns.1.x, face.columns.1.y, face.columns.1.z)
        var up = project(mid + upAxis * 0.06)
        // 正不正：「上」投出来朝哪（Vision 坐标 y 向上；正着是 0）
        var upVec = CGPoint(x: up.x - m.x, y: up.y - m.y)
        let roll = atan2(Double(upVec.x), Double(upVec.y))
        // 镜像自检（只在脸大致正着时投票）：镜子里你的左眼在左边
        if abs(roll) < 0.6 {
            // 按没翻之前的投影投票：左眼投到了右边，就该翻
            let leftIsRight = l.x > r.x
            mirrorVotes = min(10, max(-10, mirrorVotes + (leftIsRight ? 1 : -1)))
            if mirrorVotes > 3, !mirrored { mirrored = true }
            if mirrorVotes < -3, mirrored { mirrored = false }
            // 还没定下来（刚开始那几帧）：先不报，免得翻没翻错的几帧混进「正中」的平均里
            if abs(mirrorVotes) <= 3 {
                report(nil, t)
                return
            }
        }
        if mirrored {
            l.x = 1 - l.x
            r.x = 1 - r.x
            m.x = 1 - m.x
            up.x = 1 - up.x
            upVec = CGPoint(x: up.x - m.x, y: up.y - m.y)
        }
        let span = hypot(r.x - l.x, r.y - l.y)
        let faceWidth = span / 0.42
        let box = CGRect(x: m.x - faceWidth / 2, y: m.y - faceWidth * 0.62, width: faceWidth, height: faceWidth)
        // 左右转头：人脸朝前的方向（+z）在摄像头坐标里偏了多少
        let forward = SIMD3<Float>(face.columns.2.x, face.columns.2.y, face.columns.2.z)
        let yaw = Double(atan2(forward.x, forward.z))
        // 视线：lookAtPoint（人脸坐标）换到摄像头坐标，从两眼中点射出去，打到摄像头所在的那个平面（z = 0）上的点（米）
        var gaze: SIMD2<Double>?
        let target4 = face * SIMD4<Float>(anchor.lookAtPoint.x, anchor.lookAtPoint.y, anchor.lookAtPoint.z, 1)
        let dir = simd_normalize(SIMD3<Float>(target4.x, target4.y, target4.z) - mid)
        if dir.z > 0.05 {
            let k = -mid.z / dir.z
            let hit = mid + dir * k
            gaze = SIMD2(Double(hit.x), Double(hit.y))
        }
        let blinkL = anchor.blendShapes[.eyeBlinkLeft]?.floatValue ?? 0
        let blinkR = anchor.blendShapes[.eyeBlinkRight]?.floatValue ?? 0
        report(HeadFace(box: box, roll: atan2(Double(upVec.x), Double(upVec.y)), yaw: yaw, eyes: m, eyeSpan: span,
                        distanceMM: Double(simd_length(mid)) * 1000, gaze: gaze, blink: max(blinkL, blinkR) > 0.55), t)
    }

    private static func position(_ m: simd_float4x4) -> SIMD3<Float> {
        SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    /// 传感器画面上的点（0…1，左上为原点）→ 按 EXIF 方向转正（镜像的方向就是转正以后左右翻）以后的 Vision 坐标（原点在左下）
    static func oriented(_ p: CGPoint, _ o: CGImagePropertyOrientation) -> CGPoint {
        let u = p.x
        let v = p.y
        let x: CGFloat
        let top: CGFloat
        switch o {
        case .up: (x, top) = (u, v)
        case .upMirrored: (x, top) = (1 - u, v)
        case .down: (x, top) = (1 - u, 1 - v)
        case .downMirrored: (x, top) = (u, 1 - v)
        case .leftMirrored: (x, top) = (v, u)
        case .right: (x, top) = (1 - v, u)
        case .rightMirrored: (x, top) = (1 - v, 1 - u)
        case .left: (x, top) = (v, 1 - u)
        @unknown default: (x, top) = (u, v)
        }
        return CGPoint(x: x, y: 1 - top)
    }
}
