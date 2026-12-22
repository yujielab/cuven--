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
// 两只眼睛的位置和朝向、视线看向哪（lookAtPoint）、眨眼。
//
// 坐标（用户要求 2026-12-17「在iPadPro上支持原深感」）：不再把人脸投到摄像头画面上、再按传感器装的方向转正——那样要猜摄像头
// 装在哪条边（iPad Pro 2024 以后的原深感在横边上，以前的在竖边上，iPhone 在顶上），画面横竖两个方向的「一格」也不一样长，
// 摄像头不在屏幕正中时（iPad 上离中心十几厘米）凑近、离远还会被当成上下左右挪。现在直接用 ARKit 的 3D：
// camera.viewMatrix(for: 界面方向) 把两眼换到「按屏幕摆正」的坐标里（摄像头怎么装的 ARKit 自己知道），单位是米：
// x 向右、y 向上、z 是离屏幕多远。HeadTracker 按米算偏移（12 厘米一个单位）、按距离比算远近：上下左右同一把尺子，
// 摄像头在哪条边、界面朝哪边都一样。
// 镜像自检：从摄像头那边看过来的坐标是反的（像照片，不像镜子）。按「左眼 → 右眼」叉乘「脸的上方向」的符号判断（镜子里是正的；
// 歪着头、躺着看也不变），连着几帧一致才定，定下来以前不报。
// 另外给：两只眼各自的位置和闭了多少（单眼模式）、ARKit 从脸上的明暗估的房间主光源（玻璃反光；同一套屏幕坐标）。

/// 一路追踪的输入（ARKit 或者摄像头 + Vision）：各在自己的队列上算，结果交回主线程的 HeadTracker
protocol HeadSource: AnyObject, Sendable {
    /// 给旋转协调器用（算画面要转的角度）；没有就按普通 iPhone 前置摄像头的规矩
    var rotationDevice: AVCaptureDevice? { get }
    /// iPhone Duo 上是哪一颗；别的机型 nil
    var label: String? { get }
    /// 交给 Vision 的画面方向（ARKit 那一路不用）
    func setOrientation(_ o: CGImagePropertyOrientation)
    /// 界面方向（ARKit 那一路按它摆正坐标）
    func setInterface(_ o: UIInterfaceOrientation)
    func start()
    func stop()
    /// 设备很热：降到 30 帧接着追（摄像头 + Vision 那一路自己看温度，不用叫）
    func easeOff()
}

extension HeadSource {
    func setInterface(_ o: UIInterfaceOrientation) {}
    func easeOff() {}
}

final class HeadARSource: NSObject, ARSessionDelegate, HeadSource, @unchecked Sendable {
    /// 这台机器能不能跑 ARKit 面部追踪
    static var supported: Bool { ARFaceTrackingConfiguration.isSupported }

    /// 不用旋转协调器：坐标按界面方向摆正由 ARKit 做（viewMatrix(for:)）
    let rotationDevice: AVCaptureDevice? = nil
    let label: String? = nil
    /// 有原深感（红外点阵）：iPhone、iPad Pro 都是这颗
    let depth: Bool
    private let session = ARSession()
    private let queue = DispatchQueue(label: "us.cuven.headtracker.ar", qos: .userInitiated)
    /// 界面方向（UIInterfaceOrientation 的 rawValue；还不知道时按横屏）
    private let interface = OSAllocatedUnfairLock(initialState: UIInterfaceOrientation.landscapeRight.rawValue)
    private let report: @Sendable (HeadFace?, Double) -> Void
    private let failed: @Sendable (String) -> Void
    private let paused: @Sendable (Bool) -> Void
    /// 降到 30 帧了没有。只降不升：换一次画面要断一下，凉一点就换回去会来回断（下次打开视差再按那时的温度来）
    private let slow: OSAllocatedUnfairLock<Bool>
    /// 镜像自检的票数（只在 queue 上动）：> 3 翻，< −3 不翻；定下来以前不报
    private var mirrorVotes = 0
    private var mirrored = false
    private var decided = false

    init(slow: Bool, report: @escaping @Sendable (HeadFace?, Double) -> Void, failed: @escaping @Sendable (String) -> Void,
         paused: @escaping @Sendable (Bool) -> Void) {
        self.slow = OSAllocatedUnfairLock(initialState: slow)
        self.report = report
        self.failed = failed
        self.paused = paused
        depth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    func setOrientation(_ o: CGImagePropertyOrientation) {}

    func setInterface(_ o: UIInterfaceOrientation) {
        guard o != .unknown else { return }
        interface.withLock { $0 = o.rawValue }
    }

    func start() {
        session.run(configuration(), options: [.resetTracking, .removeExistingAnchors])
    }

    /// 换成 30 帧接着追：不重来，认着的脸、正中都留着
    func easeOff() {
        let already = slow.withLock { (on: inout Bool) -> Bool in
            let was = on
            on = true
            return was
        }
        guard !already else { return }
        let c = configuration()
        // 这台机器没有更慢的一档：换了也白换
        guard let now = session.configuration?.videoFormat.framesPerSecond, c.videoFormat.framesPerSecond < now else { return }
        session.run(c)
    }

    private func configuration() -> ARFaceTrackingConfiguration {
        let c = ARFaceTrackingConfiguration()
        c.maximumNumberOfTrackedFaces = 1
        // 玻璃反光要房间主光源的方向（面部追踪按脸上的明暗估，给 ARDirectionalLightEstimate）
        c.isLightEstimationEnabled = true
        // 能 60 帧就 60 帧（设备很热时 30 帧），同样帧率里挑画面最小的（省电；人脸在近处，够用）
        let formats = ARFaceTrackingConfiguration.supportedVideoFormats
        let wanted = slow.withLock { $0 } ? formats.filter { $0.framesPerSecond <= 30 } : formats.filter { $0.framesPerSecond >= 60 }
        if let f = (wanted.isEmpty ? formats : wanted).min(by: { $0.imageResolution.width < $1.imageResolution.width }) {
            c.videoFormat = f
        }
        return c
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

    func sessionWasInterrupted(_ session: ARSession) {
        // 摄像头被系统收回了（iPad 分屏、台前调度、来电、退到后台）：画面回正中，等它还回来
        paused(true)
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        // 还回来了：重新开、重新校准
        paused(false)
        start()
    }

    // MARK: 一帧

    private func process(_ frame: ARFrame) {
        let t = frame.timestamp
        guard let anchor = frame.anchors.lazy.compactMap({ $0 as? ARFaceAnchor }).first(where: { $0.isTracked }) else {
            report(nil, t)
            return
        }
        let ui = UIInterfaceOrientation(rawValue: interface.withLock { $0 }) ?? .landscapeRight
        // 人脸在「按屏幕摆正」的坐标里（米）：x 向右、y 向上（按这会儿的界面方向），摄像头朝 −z 看
        let view = frame.camera.viewMatrix(for: ui)
        let face = view * anchor.transform
        let leftEye = Self.position(face * anchor.leftEyeTransform)
        let rightEye = Self.position(face * anchor.rightEyeTransform)
        let mid = (leftEye + rightEye) / 2
        guard mid.z < -0.05 else {
            report(nil, t)
            return
        }
        // 镜像自检：「左眼 → 右眼」叉乘「脸的上方向」（只看屏幕那个平面）。镜子里是正的；负的说明是从摄像头那边看过来的，横坐标翻过来。
        // 脸侧过去太多（两眼在屏幕上几乎叠在一起）的那几帧不投票
        let across = rightEye - leftEye
        let up = SIMD3<Float>(face.columns.1.x, face.columns.1.y, face.columns.1.z)
        let turn = across.x * up.y - across.y * up.x
        if abs(turn) > 0.01 {
            mirrorVotes = min(10, max(-10, mirrorVotes + (turn < 0 ? 1 : -1)))
            if mirrorVotes > 3 {
                mirrored = true
                decided = true
            } else if mirrorVotes < -3 {
                mirrored = false
                decided = true
            }
        }
        guard decided else {
            // 还没定下来（刚开始那几帧）：先不报，免得翻没翻错的几帧混进「正中」的平均里
            report(nil, t)
            return
        }
        let sx: Float = mirrored ? -1 : 1
        // 两眼中点（米）：x 向右、y 向上、z 离屏幕多远（摄像头就在屏幕那个平面上）
        let eye = SIMD3<Double>(Double(sx * mid.x), Double(mid.y), Double(-mid.z))
        // 视线：lookAtPoint（人脸坐标）换到同一套坐标里，从两眼中点射出去，打到屏幕所在的平面（z = 0）上的点（米）
        var gaze: SIMD2<Double>?
        let target4 = face * SIMD4<Float>(anchor.lookAtPoint.x, anchor.lookAtPoint.y, anchor.lookAtPoint.z, 1)
        let dir = simd_normalize(SIMD3<Float>(target4.x, target4.y, target4.z) - mid)
        if dir.z > 0.05 {
            let hit = mid + dir * (-mid.z / dir.z)
            gaze = SIMD2(Double(sx * hit.x), Double(hit.y))
        }
        let blinkL = anchor.blendShapes[.eyeBlinkLeft]?.floatValue ?? 0
        let blinkR = anchor.blendShapes[.eyeBlinkRight]?.floatValue ?? 0
        // 房间主光源：光走的方向（世界坐标）换到同一套屏幕坐标
        var light: SIMD4<Double>?
        if let est = frame.lightEstimate as? ARDirectionalLightEstimate {
            let d = est.primaryLightDirection
            let dv = view * SIMD4<Float>(d.x, d.y, d.z, 0)
            light = SIMD4(Double(sx * dv.x), Double(dv.y), Double(-dv.z), Double(est.primaryLightIntensity))
        }
        report(HeadFace(box: .zero, distanceMM: eye.z * 1000, gaze: gaze, blink: max(blinkL, blinkR) > 0.55, metric: eye,
                        lidL: Double(blinkL), lidR: Double(blinkR),
                        sideL: SIMD2(Double(sx * leftEye.x), Double(leftEye.y)), sideR: SIMD2(Double(sx * rightEye.x), Double(rightEye.y)),
                        light: light), t)
    }

    private static func position(_ m: simd_float4x4) -> SIMD3<Float> {
        SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }
}
