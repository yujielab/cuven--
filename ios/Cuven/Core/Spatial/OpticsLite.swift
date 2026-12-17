import CoreVideo
import Metal
import QuartzCore
import Vision

// MARK: - Cuven Optics Lite（用户要求 2026-12-17：「另外一个看我给你的参考图来实现这种假3d效果 系统名字: Cuven Optics Lite」）
//
// 参考图是「分隔线」式的假 3D（split depth）：画面上下各留一截黑边，画面里竖着两条黑线；人物盖在黑线上面，
// 还伸出画面框、伸进黑边里——眼睛拿黑线和画框当参照，觉得人从屏幕里跳了出来。不用眼镜，不用摄像头追头。
// 做法：每一帧用系统自带的 Vision 人像分割（VNGeneratePersonSegmentationRequest，为实时视频做的，边是软的）抠出人，
// Metal 里先画「框里的画面 + 黑线」，再把人按抠图整个盖上去（框外、黑线上都盖）。不用下载模型、不开前置摄像头、很省电。
// 取帧、HDR、片源黑边、渲染分辨率自适应都和 Cuven Optical Immersion 共用 SpatialRenderer。
//
// 稳定性、副作用（用户要求「改进lite的抠图稳定性和抵押副作用，完善算法」）：
// · 每一帧按顺序各自抠图，只用这一帧（差一帧以内）的抠图——人的边和画面对得上，不借别的帧（借了人一动就错位）；
// · 时间稳定：和上一张差得少的地方（边上来回闪的那几格）混一半上一张，差得多（人真的动了）照用这一张，不拖影；
// · 盖到黑边、分隔线上的软边按局部抠图减掉原来的背景色，不带一圈天空、墙的光晕；伸到片源上下边的那一截往边上淡掉；
// · 人占画面太小（远处的小人）不跳出来，带迟滞、按时间渐变。
// 通用主体（用户要求「Lite 加上通用主体识别，战斗机也能跳出来」）：Vision 的「抠出主体」（VNGenerateForegroundInstanceMaskRequest），
// 飞机、车、动物都认。它比人像分割重，跟不上每一帧：自己一条队列，总是挑最新取到、还没显示的那一帧；显示时这一帧有就用，
// 没有就拿前后两张、按主体重心插出这一帧主体挪到哪，把抠图平移过去（只有前面的就按速度往前推）——飞得快的战斗机也对得上。
// 和人像那一路合起来取大的；主体太小、或者占了半个画面以上（多半不是主体）不算；设备热了、连着出错就停，只剩人像。

/// 一张人像抠图（0 背景 … 1 人），覆盖去掉黑边以后的画面
struct OpticsMatte: @unchecked Sendable {
    let pts: Double
    let texture: any MTLTexture
    /// 人占画面多大（0…1，抠图过半的格子占多少）
    let area: Float
}

/// 人像分割（自己的串行队列）：Vision 的 8 位抠图拷进纹理，GPU 上和上一张做时间稳定，结果 8 张轮流用（渲染那边最多留 5 张）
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
    private var raws: [any MTLTexture] = []
    private var rawNext = 0
    private var ring: [any MTLTexture] = []
    private var next = 0
    private var previous: (any MTLTexture)?

    init(gpu: SpatialGPU) {
        self.gpu = gpu
    }

    /// 拖过进度条、换了片源：时间稳定从头来
    func reset() {
        queue.async { self.previous = nil }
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
            raws = (0..<2).compactMap { _ in gpu.texture(.r8Unorm, w, h, shared: true) }
            ring = (0..<8).compactMap { _ in gpu.texture(.r8Unorm, w, h) }
            rawNext = 0
            next = 0
            previous = nil
        }
        guard raws.count == 2, ring.count == 8 else {
            done(nil)
            return
        }
        let raw = raws[rawNext]
        rawNext = (rawNext + 1) % raws.count
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        guard let base = CVPixelBufferGetBaseAddress(mask) else {
            CVPixelBufferUnlockBaseAddress(mask, .readOnly)
            done(nil)
            return
        }
        let bpr = CVPixelBufferGetBytesPerRow(mask)
        raw.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
        // 人占多大：隔一格数一格
        var on = 0
        var all = 0
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for y in stride(from: 0, to: h, by: 2) {
            let row = bytes + y * bpr
            for x in stride(from: 0, to: w, by: 2) {
                all += 1
                if row[x] > 127 { on += 1 }
            }
        }
        CVPixelBufferUnlockBaseAddress(mask, .readOnly)
        let area = all > 0 ? Float(on) / Float(all) : 0

        let out = ring[next]
        next = (next + 1) % ring.count
        guard let cb = gpu.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            done(nil)
            return
        }
        var keep: Float = previous == nil ? 0 : 0.5
        enc.setTexture(raw, index: 0)
        enc.setTexture(previous ?? raw, index: 1)
        enc.setTexture(out, index: 2)
        enc.setBytes(&keep, length: 4, index: 0)
        gpu.dispatch(enc, gpu.matteStabilize, w, h)
        enc.endEncoding()
        previous = out
        let matte = OpticsMatte(pts: pts, texture: out, area: area)
        cb.addCompletedHandler { _ in done(matte) }
        cb.commit()
    }
}

/// 一张通用主体抠图（Vision 的「抠出主体」：飞机、车、动物……用户要求「Lite 加上通用主体识别，战斗机也能跳出来」）
struct OpticsSubject: @unchecked Sendable {
    let pts: Double
    /// 没认出主体时 nil
    let texture: (any MTLTexture)?
    /// 主体占画面多大（0…1）
    let area: Float
    /// 主体的重心（去掉黑边以后的画面里，0…1）：抠图跟不上帧率时，前后两张之间按它插出这一帧主体挪到哪
    let center: SIMD2<Float>
}

/// 通用主体抠图（VNGenerateForegroundInstanceMaskRequest，iOS 17 起；比人像分割重，自己一条队列，不挡人像那一路）。
/// 结果是低分辨率的软边抠图（所有主体合在一起），转成 8 位拷进纹理，8 张轮流用；顺手算面积和重心
final class OpticsSubjects: @unchecked Sendable {
    private let gpu: SpatialGPU
    private let queue = DispatchQueue(label: "us.cuven.optics.subject", qos: .userInitiated)
    private let request = VNGenerateForegroundInstanceMaskRequest()
    private var ring: [any MTLTexture] = []
    private var next = 0
    private var bytes: [UInt8] = []

    init(gpu: SpatialGPU) {
        self.gpu = gpu
    }

    func run(_ frame: CVPixelBuffer, pts: Double, crop: SIMD4<Float>, done: @escaping @Sendable (OpticsSubject?) -> Void) {
        queue.async { self.work(frame, pts: pts, crop: crop, done: done) }
    }

    private func work(_ frame: CVPixelBuffer, pts: Double, crop: SIMD4<Float>, done: @escaping @Sendable (OpticsSubject?) -> Void) {
        request.regionOfInterest = CGRect(x: CGFloat(crop.x), y: CGFloat(1 - crop.y - crop.w), width: CGFloat(crop.z), height: CGFloat(crop.w))
        do {
            try VNImageRequestHandler(cvPixelBuffer: frame, options: [:]).perform([request])
        } catch {
            done(nil)
            return
        }
        // 没有主体：明确告诉渲染那边（别再用旧的）
        guard let obs = request.results?.first, !obs.allInstances.isEmpty,
              let mask = try? obs.generateMask(forInstances: obs.allInstances) else {
            done(OpticsSubject(pts: pts, texture: nil, area: 0, center: SIMD2(0.5, 0.5)))
            return
        }
        let w = CVPixelBufferGetWidth(mask)
        let h = CVPixelBufferGetHeight(mask)
        let format = CVPixelBufferGetPixelFormatType(mask)
        guard w > 0, h > 0, format == kCVPixelFormatType_OneComponent32Float || format == kCVPixelFormatType_OneComponent8 else {
            done(nil)
            return
        }
        if ring.first.map({ $0.width != w || $0.height != h }) ?? true {
            ring = (0..<8).compactMap { _ in gpu.texture(.r8Unorm, w, h, shared: true) }
            next = 0
        }
        guard ring.count == 8 else {
            done(nil)
            return
        }
        if bytes.count != w * h { bytes = [UInt8](repeating: 0, count: w * h) }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        guard let base = CVPixelBufferGetBaseAddress(mask) else {
            CVPixelBufferUnlockBaseAddress(mask, .readOnly)
            done(nil)
            return
        }
        let bpr = CVPixelBufferGetBytesPerRow(mask)
        var sum: Float = 0
        var sx: Float = 0
        var sy: Float = 0
        var on = 0
        for y in 0..<h {
            let row = base + y * bpr
            for x in 0..<w {
                let v: Float = format == kCVPixelFormatType_OneComponent8
                    ? Float(row.load(fromByteOffset: x, as: UInt8.self)) / 255
                    : min(1, max(0, row.load(fromByteOffset: x * 4, as: Float.self)))
                bytes[y * w + x] = UInt8(v * 255 + 0.5)
                if v > 0.5 { on += 1 }
                sum += v
                sx += v * (Float(x) + 0.5)
                sy += v * (Float(y) + 0.5)
            }
        }
        CVPixelBufferUnlockBaseAddress(mask, .readOnly)
        let tex = ring[next]
        next = (next + 1) % ring.count
        bytes.withUnsafeBytes { p in
            if let a = p.baseAddress { tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: a, bytesPerRow: w) }
        }
        let center = sum > 0 ? SIMD2(sx / sum / Float(w), sy / sum / Float(h)) : SIMD2<Float>(0.5, 0.5)
        done(OpticsSubject(pts: pts, texture: tex, area: Float(on) / Float(w * h), center: center))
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
