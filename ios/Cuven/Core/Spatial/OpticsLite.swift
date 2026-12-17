import CoreVideo
import Metal
import QuartzCore
import Vision

// MARK: - Cuven Optics Lite（用户要求 2026-12-17：「另外一个看我给你的参考图来实现这种假3d效果 系统名字: Cuven Optics Lite」）
//
// 参考图是「分隔线」式的假 3D（split depth）：画面上下各留一截黑边，画面里竖着两条黑线；人物盖在黑线上面，
// 还伸出画面框、伸进黑边里——眼睛拿黑线和画框当参照，觉得人从屏幕里跳了出来。不用眼镜，不用摄像头追头。
// 做法：每一帧用系统自带的 Vision 人像分割（VNGeneratePersonSegmentationRequest，为实时视频做的，边是软的）抠出人，
// Metal 里先画「框里的画面 + 黑线」，再把人按抠像整个盖上去（框外、黑线上都盖）。不用下载模型、不开前置摄像头、很省电。
// 取帧、HDR、片源黑边、渲染分辨率自适应都和 Cuven Optical Immersion 共用 SpatialRenderer。

/// 一张人像抠图（0 背景 … 1 人），覆盖去掉黑边以后的画面
struct OpticsMatte: @unchecked Sendable {
    let pts: Double
    let texture: any MTLTexture
}

/// 人像分割（自己的串行队列；输出是 8 位单通道，拷进 Metal 纹理，4 张轮流用：渲染那边最多留 3 张）
final class OpticsMatter: @unchecked Sendable {
    private let gpu: SpatialGPU
    private let queue = DispatchQueue(label: "us.cuven.optics.matte", qos: .userInitiated)
    private let request: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        // balanced：为实时视频调的（fast 边太糊，accurate 给照片用、一帧要几十毫秒）
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    /// 人像分割是「有状态」的请求（前后帧连着看，边更稳）：视频要用序列处理器，一直用同一个
    private let sequence = VNSequenceRequestHandler()
    private var ring: [any MTLTexture] = []
    private var next = 0

    init(gpu: SpatialGPU) {
        self.gpu = gpu
    }

    /// crop：片源里真正的画面（x、y、宽、高，0…1，左上原点）；抠图只覆盖这一块
    func run(_ frame: CVPixelBuffer, pts: Double, crop: SIMD4<Float>, done: @escaping @Sendable (OpticsMatte?) -> Void) {
        queue.async { self.work(frame, pts: pts, crop: crop, done: done) }
    }

    private func work(_ frame: CVPixelBuffer, pts: Double, crop: SIMD4<Float>, done: @escaping @Sendable (OpticsMatte?) -> Void) {
        // Vision 的坐标原点在左下
        request.regionOfInterest = CGRect(x: CGFloat(crop.x), y: CGFloat(1 - crop.y - crop.w), width: CGFloat(crop.z), height: CGFloat(crop.w))
        do {
            try sequence.perform([request], on: frame)
        } catch {
            done(nil)
            return
        }
        guard let mask = request.results?.first?.pixelBuffer else {
            done(nil)
            return
        }
        let w = CVPixelBufferGetWidth(mask)
        let h = CVPixelBufferGetHeight(mask)
        if ring.first.map({ $0.width != w || $0.height != h }) ?? true {
            ring = (0..<4).compactMap { _ in gpu.texture(.r8Unorm, w, h, shared: true) }
            next = 0
        }
        guard ring.count == 4 else {
            done(nil)
            return
        }
        let tex = ring[next]
        next = (next + 1) % ring.count
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else {
            done(nil)
            return
        }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(mask))
        done(OpticsMatte(pts: pts, texture: tex))
    }
}

/// Lite 的版面：画面框里留多少给「出框」、分隔线放哪、多宽（都按画面框的比例）
enum OpticsLiteLayout {
    /// 窗口（看得见背景的那一块）上下各缩进画面高的多少：人可以伸进这两截黑边里
    static let inset: Float = 0.09
    /// 两条分隔线的中心（画面宽的 1/3、2/3）
    static let bars: (Float, Float) = (1.0 / 3.0, 2.0 / 3.0)
    /// 分隔线的半宽（画面宽的比例；参考图里约 1.2% 宽）
    static let barHalfWidth: Float = 0.006
}
