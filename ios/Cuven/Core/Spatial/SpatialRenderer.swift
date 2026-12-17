import AVFoundation
import CoreML
import Metal
import Observation
import QuartzCore
import UIKit
import Vision

// MARK: - 空间场景（视差观影第 2 步；用户要求 2026-12-16「可以那就按照Apple 空间场景标准去做」）
//
// Apple 的空间场景只给照片用，视频没有现成的接口，这里照它的做法自己来，全部在设备上：
//   1. 深度：每张片源帧交给 Depth Anything V2（Core ML，神经网络引擎，约 30 毫秒；模型见 DepthModel.swift），
//      出来的相对逆深度按这一帧的分位拉到 0（远）…1（近），和上一张按差异加权混一点压闪烁，切镜头不混；
//      画面里有人时，断层按同一帧的人像抠图重新分界（深度模型的边糊、还往人里面吃 → 人边上拉丝、留描边）；
//      再按画面亮度联合双边上采样到 2 倍，深度的边贴着画面里真正的轮廓；
//   2. 分层：背景层 = 把前景的轮廓用四周最远的深度吃掉（取最小值再抹平），颜色用推拉补洞从四周的背景补上（2 倍分辨率）；
//   3. 视角：按头的位置（HeadTracker），比屏幕远的跟着头走、比屏幕近的反着走；凑近时近的变大远的变小；
//   4. 渲染（逐像素，SpatialScene.metal 的 ss_scene）：每个屏幕像素沿视差方向由近到远找第一个对得上的面，
//      落在「断层的墙」上（本来被挡着、这一刻露出来）才换成补好的背景，按拉开的像素平滑混——没有台阶状的锯齿；
//      画面框外面（黑边）用画面边上延伸出来的柔光铺满，整块屏幕都是场景（全沉浸）。
// 第 1 版前景是一张按深度起伏的网格、跨断层的三角形整格丢掉：用户截图里尾翼一级一级的锯齿、发动机一带糊，就是那样来的
// （「使用算法抵抗锯齿和减少画面损失」）；3D 感也不够（「我要全沉浸3D」）：视差量加大约 5 倍、屏幕平面挪到偏远处。
// 时间对齐：深度要几十毫秒，所以从 AVPlayerItemVideoOutput 往前多取一点（预取 ≈ 深度耗时 × 1.4，60–150 毫秒），
// 先拿到的帧先做深度，轮到它显示时深度已经好了，前景的边和画面的边对得上；做不过来的帧借时间上最近的那张深度。
// 刚打开、拖过进度条、深度还没好：整张当最远的一层（就是第 1 步的窗户效果），深度到了以后 0.2 秒左右鼓起来。
// HDR（PQ / HLG）：10 位 YUV 直接进着色器，层按 PQ / HLG 色彩空间 + EDR 显示（和自研插帧同一套）；杜比视界不接，回窗户效果。
// 设备太热（critical）、拿不到帧、深度一直出错：回窗户效果，屏幕中间说一声。

/// GPU 那边的账：画一帧在 GPU 上花多久、真正显示出来的间隔（掉没掉帧）。
/// 回调在别的线程，加锁攒着，主线程每半秒取一次（按它调渲染分辨率）
final class SpatialFrameClock: @unchecked Sendable {
    private let lock = NSLock()
    private var gpu = 0.0
    private var gpuCount = 0
    private var shown = 0
    private var dropped = 0
    private var lastShown: CFTimeInterval = 0
    private var nominal: CFTimeInterval = 1.0 / 120

    /// 显示链这会儿一帧多长（120 / 60 帧，低电量模式也跟着）
    func setNominal(_ t: CFTimeInterval) {
        lock.lock()
        nominal = t
        lock.unlock()
    }

    func gpuTime(_ t: Double) {
        guard t > 0, t < 0.5 else { return }
        lock.lock()
        gpu += t
        gpuCount += 1
        lock.unlock()
    }

    /// 一张画好的真正显示出来的时刻（0 = 没显示就被丢了）
    func presented(at t: CFTimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        guard t > 0 else {
            dropped += 1
            return
        }
        if lastShown > 0 {
            let gap = t - lastShown
            if gap < 0.25 {
                shown += 1
                if gap > nominal * 1.5 { dropped += 1 }
            }
        }
        lastShown = t
    }

    /// 这一段：GPU 平均每帧几秒、显示了几帧、掉了几帧；取完清零
    func take() -> (gpu: Double, shown: Int, dropped: Int) {
        lock.lock()
        defer {
            gpu = 0
            gpuCount = 0
            shown = 0
            dropped = 0
            lock.unlock()
        }
        return (gpuCount > 0 ? gpu / Double(gpuCount) : 0, shown, dropped)
    }
}

/// 计算着色器的参数（和 SpatialScene.metal 的 SSPrep 一一对应）
struct SSPrep {
    var norm: SIMD4<Float>
    var bg: SIMD4<Float>
    var range: SIMD4<Float>
    var toR: SIMD4<Float>
    var toG: SIMD4<Float>
    var toB: SIMD4<Float>
    var crop: SIMD4<Float>
}

/// 渲染的参数（和 SSDraw 一一对应）
struct SSDraw {
    var head: SIMD4<Float>
    var shape: SIMD4<Float>
    var march: SIMD4<Float>
    var view: SIMD4<Float>
    var rect: SIMD4<Float>
    var range: SIMD4<Float>
    var toR: SIMD4<Float>
    var toG: SIMD4<Float>
    var toB: SIMD4<Float>
    var flags: SIMD4<Float>
    var extra: SIMD4<Float>
    var crop: SIMD4<Float>
}

/// 片源的 YUV 怎么换成 RGB
struct SSColor: Sendable {
    var range: SIMD4<Float>
    var toR: SIMD4<Float>
    var toG: SIMD4<Float>
    var toB: SIMD4<Float>
    var tenBit: Bool
}

// MARK: - 状态（给界面看）

@MainActor
@Observable
final class SpatialStatus {
    static let shared = SpatialStatus()

    enum Mode: Equatable {
        /// window：Immersion 的窗户效果 / Lite 没开成时的正常播放；spatial：Immersion 深度分层在画；lite：Cuven Optics Lite 在画
        case window, preparing, spatial, lite
    }

    var mode: Mode = .window
    /// 屏幕中间一小条字（几秒后自己消失）
    private(set) var note: String?
    /// 设置里那一行：深度每秒几次、延迟
    var detail: String?

    @ObservationIgnored private var noteTask: Task<Void, Never>?

    func show(_ text: String) {
        note = text
        noteTask?.cancel()
        noteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            SpatialStatus.shared.note = nil
        }
    }
}

// MARK: - GPU

final class SpatialGPU: @unchecked Sendable {
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let cache: CVMetalTextureCache
    let depthNorm: any MTLComputePipelineState
    let fgSeed: any MTLComputePipelineState
    let plateau: any MTLComputePipelineState
    let blurRGH: any MTLComputePipelineState
    let blurRGV: any MTLComputePipelineState
    let blur4H: any MTLComputePipelineState
    let blur4V: any MTLComputePipelineState
    /// Lite：抠图的时间稳定（OpticsLite.swift）
    let matteStabilize: any MTLComputePipelineState
    /// 深度分层：人像抠图对齐深度的断层（7 × 7 最小最大、17 × 17 两边平均、按抠图重新分界）
    let snapMinMaxH: any MTLComputePipelineState
    let snapMinMaxV: any MTLComputePipelineState
    let snapBoxH: any MTLComputePipelineState
    let snapBoxV: any MTLComputePipelineState
    let snapApply: any MTLComputePipelineState
    let rangeDown: any MTLComputePipelineState
    let rangeH: any MTLComputePipelineState
    let rangeV: any MTLComputePipelineState
    let glowBuild: any MTLComputePipelineState
    let boxH: any MTLComputePipelineState
    let boxV: any MTLComputePipelineState
    let upsample: any MTLComputePipelineState
    let bgSeed: any MTLComputePipelineState
    let pull: any MTLComputePipelineState
    let push: any MTLComputePipelineState
    private let library: any MTLLibrary
    private let lock = NSLock()
    private var scenes: [String: any MTLRenderPipelineState] = [:]

    /// 建一次就一直留着
    static let shared: SpatialGPU? = SpatialGPU()

    private init?() {
        guard let dev = MTLCreateSystemDefaultDevice(), dev.supportsFamily(.apple4),
              let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary() else { return nil }
        var c: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &c) == kCVReturnSuccess, let c else { return nil }
        func kernel(_ name: String) -> (any MTLComputePipelineState)? {
            guard let f = lib.makeFunction(name: name) else { return nil }
            return try? dev.makeComputePipelineState(function: f)
        }
        guard let k0 = kernel("ss_depth_norm"), let k1 = kernel("ss_fg_seed"), let k2 = kernel("ss_plateau"),
              let k3 = kernel("ss_range_down"), let k4 = kernel("ss_range_h"), let k5 = kernel("ss_range_v"),
              let k6 = kernel("ss_glow_build"), let k7 = kernel("ss_box_h"), let k8 = kernel("ss_box_v"),
              let k9 = kernel("ss_upsample"), let k10 = kernel("ss_bg_seed"), let k11 = kernel("ss_pull"),
              let k12 = kernel("ss_push"), let k13 = kernel("ss_blur_rg_h"), let k14 = kernel("ss_blur_rg_v"),
              let k16 = kernel("ss_blur4_h"), let k17 = kernel("ss_blur4_v"),
              let k19 = kernel("ol_stabilize"), let k20 = kernel("ss_snap_minmax_h"), let k21 = kernel("ss_snap_minmax_v"),
              let k22 = kernel("ss_snap_box_h"), let k23 = kernel("ss_snap_box_v"), let k24 = kernel("ss_snap_apply") else { return nil }
        device = dev
        queue = q
        cache = c
        library = lib
        depthNorm = k0; fgSeed = k1; plateau = k2; rangeDown = k3; rangeH = k4; rangeV = k5; glowBuild = k6
        boxH = k7; boxV = k8; upsample = k9; bgSeed = k10; pull = k11; push = k12; blurRGH = k13; blurRGV = k14; blur4H = k16; blur4V = k17; matteStabilize = k19
        snapMinMaxH = k20; snapMinMaxV = k21; snapBoxH = k22; snapBoxV = k23; snapApply = k24
        q.label = "cuven.spatial"
    }

    /// 逐像素画空间场景的管线（按层的像素格式建一次）
    func scene(_ format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        pipeline("ss_scene", format)
    }

    /// Cuven Optics Lite 的管线（框里的画面 + 分隔线 + 人盖在上面）
    func lite(_ format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        pipeline("ss_lite", format)
    }

    private func pipeline(_ fragment: String, _ format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(fragment)/\(format.rawValue)"
        if let p = scenes[key] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "ss_quad")
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = format
        guard let p = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        scenes[key] = p
        return p
    }

    func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int, shared: Bool = false) -> (any MTLTexture)? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, width), height: max(1, height), mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = shared ? .shared : .private
        return device.makeTexture(descriptor: d)
    }

    /// 片源帧的两个平面（8 位 / 10 位）
    func planes(of buffer: CVPixelBuffer, tenBit: Bool) -> (y: any MTLTexture, c: any MTLTexture, holders: [CVMetalTexture])? {
        guard CVPixelBufferGetPlaneCount(buffer) >= 2 else { return nil }
        func plane(_ index: Int, _ format: MTLPixelFormat) -> (any MTLTexture, CVMetalTexture)? {
            var cv: CVMetalTexture?
            let w = CVPixelBufferGetWidthOfPlane(buffer, index)
            let h = CVPixelBufferGetHeightOfPlane(buffer, index)
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, nil, format, w, h, index, &cv)
                    == kCVReturnSuccess, let cv, let t = CVMetalTextureGetTexture(cv) else { return nil }
            return (t, cv)
        }
        guard let y = plane(0, tenBit ? .r16Unorm : .r8Unorm), let c = plane(1, tenBit ? .rg16Unorm : .rg8Unorm) else { return nil }
        return (y.0, c.0, [y.1, c.1])
    }

    func dispatch(_ enc: any MTLComputeCommandEncoder, _ pipeline: any MTLComputePipelineState, _ width: Int, _ height: Int) {
        enc.setComputePipelineState(pipeline)
        enc.dispatchThreads(MTLSize(width: max(1, width), height: max(1, height), depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    }
}

// MARK: - 深度（自己的串行队列：Vision + Core ML，再在 GPU 上分层、补背景）

final class SpatialDepth: @unchecked Sendable {
    /// 一张做好的深度（纹理在 4 组里轮流用，渲染那边最多留 3 张）
    struct Result: @unchecked Sendable {
        let pts: Double
        /// 高分辨率（2 倍）的深度，按画面亮度对齐了边
        let depth: any MTLTexture
        /// 背景深度（低分辨率，平滑）
        let back: any MTLTexture
        /// 补好的背景颜色（2 倍）
        let color: any MTLTexture
        /// 附近最近、最远的深度（1/4 分辨率，rg）
        let range: any MTLTexture
        /// 画面缩成的一小张（框外柔光）和它再模糊一遍的那张
        let glow: any MTLTexture
        let soft: any MTLTexture
        /// 附近的前景平台（r，最近）和断层远侧（g，最远）深度（低分辨率）
        let plateau: any MTLTexture
        /// 主体所在的深度（零视差放在这里：主体基本不动，背景在后面挪；时间上平滑过，切镜头重来）
        let plane: Float
        /// 这张深度对应片源里的哪一块（去掉烧进去的黑边）
        let crop: SIMD4<Float>
        let cut: Bool
    }

    private struct Slot {
        let low: any MTLTexture
        let depth: any MTLTexture
        let back: any MTLTexture
        let color: any MTLTexture
        let range: any MTLTexture
        let glow: any MTLTexture
        let soft: any MTLTexture
        let plateau: any MTLTexture
    }

    private let gpu: SpatialGPU
    private let queue = DispatchQueue(label: "us.cuven.spatial.depth", qos: .userInitiated)
    private var request: VNCoreMLRequest?
    /// 同一帧的人像抠图（对齐深度的断层用，见 SpatialScene.metal 的 ss_snap_*）：balanced、8 位。
    /// 这个请求是有状态的（VNStatefulRequest：前后帧的平滑记在请求对象里，换处理器不会清掉——审查发现）。
    /// 连着跑的时候留着它（边更稳）；中间断过——切镜头、拖进度条、没人时隔几帧才探、发热停跑——下一次先换一个新的，
    /// 不让上一个镜头 / 好几帧以前的抠图带进来。万一还是落后于画面，ss_snap_apply 的护栏也把它限在 1 格以内
    private var person = SpatialDepth.makePersonRequest()
    /// 上一次深度那一帧跑过人像分割、中间没断
    private var personContinuous = false

    private static func makePersonRequest() -> VNGeneratePersonSegmentationRequest {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }
    /// 抠图纹理 3 张轮流用（CPU 写进去时，前一两张可能还在给 GPU 读）
    private var mattes: [any MTLTexture] = []
    private var matteNext = 0
    /// 时间稳定后的抠图（和 Lite 同一个 ol_stabilize：和上一张差得少混一半、差得多照用这一张），3 张轮流用
    private var stable: [any MTLTexture] = []
    private var stableNext = 0
    private var previousMatte: (any MTLTexture)?
    /// 接连几帧没看到人（风景、空镜）：之后每 6 帧才探一次，看到人再每帧跑（省电）
    private var personMisses = 0
    private var personSkips = 0
    /// 诊断（报告问题时带上）：每 240 次深度记一行——多少次对齐了、人像分割平均多少毫秒
    private var snapJobs = 0
    private var snapUsed = 0
    private var personMillis: Double = 0
    private var slots: [Slot] = []
    private var ring = 0
    private var raw: (any MTLTexture)?
    private var rawFormat: MTLPixelFormat = .invalid
    private var tmpA: (any MTLTexture)?
    private var rangeA: (any MTLTexture)?
    private var rangeB: (any MTLTexture)?
    private var seed: (any MTLTexture)?
    private var pulled: [any MTLTexture] = []
    private var filled: [any MTLTexture] = []
    /// 背景深度的推拉（低分辨率）
    private var seedLow: (any MTLTexture)?
    private var pulledLow: [any MTLTexture] = []
    private var filledLow: [any MTLTexture] = []
    private var bgLow: (any MTLTexture)?
    private var rgA: (any MTLTexture)?
    private var rgB: (any MTLTexture)?
    private var glowTmp: (any MTLTexture)?
    private var plane: Float = 0.5
    private var width = 0
    private var height = 0
    private var glowAspect: CGFloat = 0
    private var lo: Float = 0
    private var hi: Float = 1
    private var haveRange = false
    private var thumb: [Float] = []
    private var previous: (any MTLTexture)?
    /// 上一帧输出的小图（钉住背景用，见 anchor）
    private var anchorThumb: [Float] = []
    /// 上一次深度那一帧的亮度小图、时间（切镜头判定用，见 lumaThumb）
    private var lastLuma: [Float] = []
    private var lastPts: Double = -1

    private static let thumbColumns = 16
    private static let thumbRows = 12
    /// 最大的视差（「沉浸」档 0.22 + 凑近缩放），按它定「附近」有多大
    static let maxReach = 0.27

    init(gpu: SpatialGPU) {
        self.gpu = gpu
    }

    /// 载入编译好的模型（第一次在神经网络引擎上准备要一两秒）
    func load(_ url: URL, done: @escaping @Sendable (String?) -> Void) {
        queue.async {
            do {
                let config = MLModelConfiguration()
                config.computeUnits = .all
                let model = try MLModel(contentsOf: url, configuration: config)
                let r = VNCoreMLRequest(model: try VNCoreMLModel(for: model))
                r.imageCropAndScaleOption = .scaleFill
                self.request = r
                done(nil)
            } catch {
                done("深度模型载入失败：先用舒适光学系统")
            }
        }
    }

    /// 拖过进度条、换了片源：时间上的平滑从头来
    func reset() {
        queue.async {
            self.haveRange = false
            self.thumb = []
            self.previous = nil
            self.anchorThumb = []
            self.lastLuma = []
            self.personMisses = 0
            self.personSkips = 0
            self.personContinuous = false
            self.previousMatte = nil
        }
    }

    /// 同一帧的人像抠图（只覆盖 crop 那块，和深度一样）；画面里没人、出错时 nil（这一帧不对齐，照原深度）
    private func personMatte(_ handler: VNImageRequestHandler, roi: CGRect) -> (any MTLTexture)? {
        // 发热降频时（深度每秒只剩 8 次）先不对齐，省下这一份让设备凉下来
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            personContinuous = false
            return nil
        }
        if personMisses >= 3 {
            personSkips += 1
            if personSkips % 6 != 0 {
                personContinuous = false
                return nil
            }
        }
        if !personContinuous { person = Self.makePersonRequest() }
        person.regionOfInterest = roi
        guard (try? handler.perform([person])) != nil,
              let mask = person.results?.first?.pixelBuffer,
              CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 else {
            personContinuous = false
            return nil
        }
        personContinuous = true
        let w = CVPixelBufferGetWidth(mask)
        let h = CVPixelBufferGetHeight(mask)
        // 有没有人：隔 4 格数一格，人占不到 0.2% 当没有（这一帧不对齐，GPU 那几步也省了）
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        var on = 0
        var all = 0
        if let base = CVPixelBufferGetBaseAddress(mask) {
            let bpr = CVPixelBufferGetBytesPerRow(mask)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in stride(from: 0, to: h, by: 4) {
                let row = bytes + y * bpr
                for x in stride(from: 0, to: w, by: 4) {
                    all += 1
                    if row[x] > 127 { on += 1 }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(mask, .readOnly)
        guard all > 0, Float(on) / Float(all) >= 0.002 else {
            personMisses += 1
            return nil
        }
        personMisses = 0
        personSkips = 0
        if mattes.first.map({ $0.width != w || $0.height != h }) ?? true {
            mattes = (0..<3).compactMap { _ in gpu.texture(.r8Unorm, w, h, shared: true) }
            stable = (0..<3).compactMap { _ in gpu.texture(.r8Unorm, w, h) }
            matteNext = 0
            stableNext = 0
            previousMatte = nil
        }
        guard mattes.count == 3, stable.count == 3 else { return nil }
        let tex = mattes[matteNext]
        matteNext = (matteNext + 1) % mattes.count
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: CVPixelBufferGetBytesPerRow(mask))
        return tex
    }


    func run(_ frame: CVPixelBuffer, pts: Double, color: SSColor, crop: SIMD4<Float>, done: @escaping @Sendable (Result?) -> Void) {
        queue.async { self.work(frame, pts: pts, color: color, crop: crop, done: done) }
    }

    private func work(_ frame: CVPixelBuffer, pts: Double, color: SSColor, crop: SIMD4<Float>,
                      done: @escaping @Sendable (Result?) -> Void) {
        guard let request else { done(nil); return }
        // 只估真正的画面（Vision 的坐标原点在左下）
        let roi = CGRect(x: CGFloat(crop.x), y: CGFloat(1 - crop.y - crop.w), width: CGFloat(crop.z), height: CGFloat(crop.w))
        request.regionOfInterest = roi
        // 同一个处理器：两个请求共用这一帧的预处理
        let handler = VNImageRequestHandler(cvPixelBuffer: frame, options: [:])
        do {
            try handler.perform([request])
        } catch {
            done(nil)
            return
        }
        let aspect = CGFloat(CVPixelBufferGetHeight(frame)) * CGFloat(crop.w) / CGFloat(max(1, CVPixelBufferGetWidth(frame))) / CGFloat(max(0.01, crop.z))
        guard let out = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer,
              let stats = upload(out, aspect: aspect) else { done(nil); return }

        // 切镜头：小图（16 × 12 格的平均深度）差得多，或者画面亮度的小图「长得不一样」（lumaMatch：各自标准化、
        // 再试着平移几格以后还差得多）。只看深度会漏掉一成的切镜头；钉住背景以后漏判更伤（新镜头的深度会被对到
        // 旧镜头上），误判的代价是那一帧不做时间稳定、范围和主体平面重来。
        // 第一版拿亮度小图的原始差（> 0.08）：审查和压测发现它把闪光、淡入淡出（整体变亮 1.5 倍：24 / 24 张误判，一闪
        // 重来两次）、快摇（每帧 40 像素：9 / 24）都当成切镜头，HDR（PQ 码值）下门槛又等于高了一倍。
        // 现在这一版在同一批画面上：摇到每帧 80 像素、竖摇 40、人每帧走 80 像素、亮度 ×0.5…×1.8、淡到近黑都是 0 误判
        // （只有每帧推近 25% 的急推 7 / 24）；552 对真切镜头漏 4 对（原来 2 对，其中 2 对是同一张图），深度那一条照旧兜着。
        // 两次深度隔了 3 帧以上（跟不上、降频）时画面本来就差得多，门槛放宽到 0.7
        let luma = Self.lumaThumb(frame, crop: crop, tenBit: color.tenBit)
        let match = Self.lumaMatch(luma, lastLuma)
        var cut = !haveRange || previous == nil
        if !cut, thumb.count == stats.thumb.count, !thumb.isEmpty {
            var diff: Float = 0
            for i in 0..<thumb.count { diff += abs(thumb[i] - stats.thumb[i]) }
            cut = diff / Float(thumb.count) > 0.16
        }
        if !cut, let match {
            cut = match.diff > (pts - lastPts > 0.13 ? 0.7 : 0.55)
        }
        // 亮度小图找到的平移，要深度小图也「平移以后更像」才拿去对齐（钉住背景用）。压测核查发现：人一直在画面
        // 中间、背景快摇时，平移对背景是对的，却把人在深度小图里错开一格，增益反而掉到下限（人和背景的深度差少 16%）
        var shiftX = 0
        var shiftY = 0
        if !cut, let match, match.dx != 0 || match.dy != 0, thumb.count == stats.thumb.count,
           thumb.count == Self.thumbColumns * Self.thumbRows {
            let C = Self.thumbColumns
            let R = Self.thumbRows
            var plain: Float = 0
            for i in 0..<thumb.count { plain += abs(stats.thumb[i] - thumb[i]) }
            plain /= Float(thumb.count)
            var aligned: Float = 0
            var n: Float = 0
            for r in max(0, -match.dy)..<(R - max(0, match.dy)) {
                for c in max(0, -match.dx)..<(C - max(0, match.dx)) {
                    aligned += abs(stats.thumb[r * C + c] - thumb[(r + match.dy) * C + c + match.dx])
                    n += 1
                }
            }
            if n > 0, aligned / n < plain {
                shiftX = match.dx
                shiftY = match.dy
            }
        }
        lastLuma = luma
        lastPts = pts
        thumb = stats.thumb
        // 新镜头：人像那边也重来（上一个镜头没人不代表这个没人；有状态的请求换新的）
        if cut {
            personMisses = 0
            personSkips = 0
            personContinuous = false
        }
        let personStart = CACurrentMediaTime()
        let matte = personMatte(handler, roi: roi)
        personMillis += (CACurrentMediaTime() - personStart) * 1000
        snapJobs += 1
        if matte != nil { snapUsed += 1 }
        if snapJobs >= 240 {
            Perf.log(String(format: "spatial snap %d%% of depth frames, person %.1f ms", snapUsed * 100 / snapJobs, personMillis / Double(snapJobs)))
            snapJobs = 0
            snapUsed = 0
            personMillis = 0
        }
        if cut {
            lo = stats.lo
            hi = stats.hi
            haveRange = true
        } else {
            lo += (stats.lo - lo) * 0.3
            hi += (stats.hi - hi) * 0.3
        }
        let span = max(hi - lo, 1e-4)
        // 钉住背景：深度模型给的是相对深度，画面里有东西在动时，它给背景的深度也跟着变，整片背景前后「呼吸」。
        // 这一帧的小图（换到平滑后的 lo / hi 下）和上一帧输出的小图对一个「缩放 + 偏移」（两遍最小二乘，去掉在动的三成格子），
        // 只留八成、慢慢回到这一帧自己的归一化（不累积漂移）。验证台的合成视频（人走过、背景不动）：
        // 背景逐帧的变化 5.37 → 2.89‰、整段起伏 40 → 22.5‰，人和背景的深度差只少 2%。
        // 镜头在摇：压测（46 段合成视频）里每帧 16 像素以内照样有用（按镜头运动对齐后量，背景的抖少两到三成）；
        // 再快，两张小图错开大半格，最小二乘的斜率被稀释、增益一路掉到下限（深度被压扁 16%）。所以快摇时先按亮度
        // 小图找到的平移 (dx, dy) 把两张小图对上、只拿重叠的格子来对
        var gain: Float = 1
        var shift: Float = 0
        let cur = stats.thumb.map { (stats.lo + $0 * (stats.hi - stats.lo) - lo) / span }
        if !cut, anchorThumb.count == cur.count, cur.count > 8 {
            (gain, shift) = Self.anchor(cur, to: anchorThumb, dx: shiftX, dy: shiftY)
        }
        anchorThumb = cur.map { min(1, max(0, gain * $0 + shift)) }
        // 主体平面：中间 60% 里深度的 75 分位（换到和上面同一套归一化下），往后让一点（主体略微浮出屏幕），夹在 0.3…0.55
        // （验证台上比过：放到 0.7 以上时背景挪得太多，画面边上会拉丝；0.55 以下主体照样稳、边上干净）
        let subject = gain * ((stats.lo + stats.subject * (stats.hi - stats.lo) - lo) / span) + shift
        let target = min(0.55, max(0.3, subject - 0.05))
        if cut {
            plane = target
        } else {
            plane += (target - plane) * 0.12
        }
        // 折进着色器的归一化：gain ·（raw − lo）/ span + shift =（raw − lo′）· inv′
        let inv = gain / span
        let anchoredLo = lo - shift / inv

        guard !slots.isEmpty, let raw, let tmpA, let rangeA, let rangeB, let seed, !pulled.isEmpty,
              let seedLow, !pulledLow.isEmpty, let bgLow, let rgA, let rgB, let glowTmp,
              let planes = gpu.planes(of: frame, tenBit: color.tenBit),
              let cb = gpu.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { done(nil); return }
        let slot = slots[ring]
        ring = (ring + 1) % slots.count
        let W = width
        let H = height
        // 和上一张混 0.7（验证台的合成视频：背景逐帧的抖比 0.55 时少 19–28%，移动的边只多偏 0.06 格；
        // 人边在后面按同一帧的抠图对齐，不受影响）
        var prep = SSPrep(norm: SIMD4(anchoredLo, inv, cut ? 0 : 0.7, 0.04),
                          bg: SIMD4(0.03, 0.08, plane, SpatialRenderer.nearSqueeze),
                          range: color.range, toR: color.toR, toG: color.toG, toB: color.toB, crop: crop)
        let prepSize = MemoryLayout<SSPrep>.stride

        // 1. 拉到 0…1（比屏幕近的那一段柔和地收），和上一张混一点
        enc.setTexture(raw, index: 0)
        enc.setTexture(previous ?? raw, index: 1)
        let snapping = matte != nil && stable.count == 3
        enc.setTexture(snapping ? tmpA : slot.low, index: 2)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.depthNorm, W, H)
        // 1½. 画面里有人：断层按同一帧的人像抠图重新分界（深度模型的边糊、而且往人里面吃，人边上会拉丝、留描边）。
        //     抠图每帧独立算（不落后于画面），先和上一张做时间稳定（静止的边不抖、动的地方照用这一张；切镜头不混）。
        //     临时纹理借后面第 3 步才用的 rgA / rgB / seedLow / bgLow（同一个编码器里按顺序执行）
        var snapMatte: (any MTLTexture)?
        if snapping, let fresh = matte {
            let out = stable[stableNext]
            stableNext = (stableNext + 1) % stable.count
            var keep: Float = cut || previousMatte == nil ? 0 : 0.5
            enc.setTexture(fresh, index: 0)
            enc.setTexture(previousMatte ?? fresh, index: 1)
            enc.setTexture(out, index: 2)
            enc.setBytes(&keep, length: 4, index: 0)
            gpu.dispatch(enc, gpu.matteStabilize, out.width, out.height)
            previousMatte = out
            snapMatte = out
        } else {
            previousMatte = nil
        }
        if let matte = snapMatte {
            enc.setTexture(matte, index: 0)
            enc.setTexture(rgA, index: 1)
            gpu.dispatch(enc, gpu.snapMinMaxH, W, H)
            enc.setTexture(rgA, index: 0)
            enc.setTexture(rgB, index: 1)
            gpu.dispatch(enc, gpu.snapMinMaxV, W, H)
            enc.setTexture(rgB, index: 0)
            enc.setTexture(tmpA, index: 1)
            enc.setTexture(seedLow, index: 2)
            gpu.dispatch(enc, gpu.snapBoxH, W, H)
            enc.setTexture(seedLow, index: 0)
            enc.setTexture(bgLow, index: 1)
            gpu.dispatch(enc, gpu.snapBoxV, W, H)
            enc.setTexture(tmpA, index: 0)
            enc.setTexture(bgLow, index: 1)
            enc.setTexture(rgB, index: 2)
            enc.setTexture(matte, index: 3)
            enc.setTexture(slot.low, index: 4)
            // 护栏要这一帧没混过的深度：原始输出 + 同一套归一化参数（0 号缓冲刚才被时间稳定的 keep 占了，重新绑）
            enc.setTexture(raw, index: 5)
            enc.setBytes(&prep, length: prepSize, index: 0)
            gpu.dispatch(enc, gpu.snapApply, W, H)
        }

        // 2. 附近最近、最远的深度（1/4 分辨率，半径盖住最大的视差）：步进的范围，也是「前景」的判据
        enc.setTexture(slot.low, index: 0)
        enc.setTexture(rangeA, index: 1)
        gpu.dispatch(enc, gpu.rangeDown, rangeA.width, rangeA.height)
        var around = Int32(Double(rangeA.width) * Self.maxReach) + 2
        enc.setTexture(rangeA, index: 0)
        enc.setTexture(rangeB, index: 1)
        enc.setBytes(&around, length: 4, index: 0)
        gpu.dispatch(enc, gpu.rangeH, rangeA.width, rangeA.height)
        enc.setTexture(rangeB, index: 0)
        enc.setTexture(slot.range, index: 1)
        enc.setBytes(&around, length: 4, index: 0)
        gpu.dispatch(enc, gpu.rangeV, rangeA.width, rangeA.height)

        // 3. 背景深度：比周围最远处近得多的当前景、挖掉，推拉补上（前景后面那一面的延续），抹平，且不比原深度近
        enc.setTexture(slot.low, index: 0)
        enc.setTexture(slot.range, index: 1)
        enc.setTexture(seedLow, index: 2)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.fgSeed, W, H)
        encodePushPull(enc, seed: seedLow, pulled: pulledLow, filled: filledLow, out: bgLow)
        var smooth: Int32 = 2
        enc.setTexture(bgLow, index: 0)
        enc.setTexture(tmpA, index: 1)
        enc.setBytes(&smooth, length: 4, index: 0)
        gpu.dispatch(enc, gpu.boxH, W, H)
        enc.setTexture(tmpA, index: 0)
        enc.setTexture(slot.low, index: 1)
        enc.setTexture(slot.back, index: 2)
        enc.setBytes(&smooth, length: 4, index: 0)
        gpu.dispatch(enc, gpu.boxV, W, H)

        // 4. 附近的前景平台和断层远侧（9 × 9 最大 / 最小，再 7 × 7 抹平）：补洞时算洞宽、判定来源
        enc.setTexture(slot.low, index: 0)
        enc.setTexture(rgA, index: 1)
        gpu.dispatch(enc, gpu.plateau, W, H)
        enc.setTexture(rgA, index: 0)
        enc.setTexture(rgB, index: 1)
        gpu.dispatch(enc, gpu.blurRGH, W, H)
        enc.setTexture(rgB, index: 0)
        enc.setTexture(slot.plateau, index: 1)
        gpu.dispatch(enc, gpu.blurRGV, W, H)

        // 5. 深度按画面颜色联合双边上采样到 2 倍。边上不再吸成「非近即远」：留着的那点中间值就是亚格子的边位置，
        //    渲染时轮廓按半高等值线走、不走台阶（以前吸成二值，轮廓跟着格子一级一级，手机上一级约 2.5 像素）
        enc.setTexture(slot.low, index: 0)
        enc.setTexture(planes.y, index: 1)
        enc.setTexture(planes.c, index: 2)
        enc.setTexture(slot.depth, index: 3)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.upsample, slot.depth.width, slot.depth.height)

        // 6. 框外柔光用的小图
        enc.setTexture(planes.y, index: 0)
        enc.setTexture(planes.c, index: 1)
        enc.setTexture(slot.glow, index: 2)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.glowBuild, slot.glow.width, slot.glow.height)
        // 再模糊一遍（半径约小图宽的 1/10）：黑边里离画面远的地方用，渲染时每个像素只取一次
        var spread = Int32(max(2, slot.glow.width / 10))
        enc.setTexture(slot.glow, index: 0)
        enc.setTexture(glowTmp, index: 1)
        enc.setBytes(&spread, length: 4, index: 0)
        gpu.dispatch(enc, gpu.blur4H, slot.glow.width, slot.glow.height)
        enc.setTexture(glowTmp, index: 0)
        enc.setTexture(slot.soft, index: 1)
        enc.setBytes(&spread, length: 4, index: 0)
        gpu.dispatch(enc, gpu.blur4V, slot.glow.width, slot.glow.height)

        // 7. 背景颜色（2 倍）：前景那些地方挖掉，推拉补上（墙上实在找不到真实画面时用）
        enc.setTexture(planes.y, index: 0)
        enc.setTexture(planes.c, index: 1)
        enc.setTexture(slot.depth, index: 2)
        enc.setTexture(slot.back, index: 3)
        enc.setTexture(seed, index: 4)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.bgSeed, seed.width, seed.height)
        encodePushPull(enc, seed: seed, pulled: pulled, filled: filled, out: slot.color)
        enc.endEncoding()

        previous = slot.low
        let result = Result(pts: pts, depth: slot.depth, back: slot.back, color: slot.color, range: slot.range, glow: slot.glow,
                            soft: slot.soft, plateau: slot.plateau, plane: plane, crop: crop, cut: cut)
        let holders = planes.holders
        cb.addCompletedHandler { b in
            // 片源帧和它的纹理撑到 GPU 用完
            _ = holders
            _ = matte
            _ = snapMatte
            _ = frame
            done(b.status == .completed ? result : nil)
        }
        cb.commit()
    }

    /// 推拉补洞：一层层收到 1 × 1，再一层层放回来，挖掉（权重 0）的地方从粗一层补
    private func encodePushPull(_ enc: any MTLComputeCommandEncoder, seed: any MTLTexture, pulled: [any MTLTexture],
                                filled: [any MTLTexture], out: any MTLTexture) {
        var fine: any MTLTexture = seed
        for coarse in pulled {
            enc.setTexture(fine, index: 0)
            enc.setTexture(coarse, index: 1)
            gpu.dispatch(enc, gpu.pull, coarse.width, coarse.height)
            fine = coarse
        }
        let n = pulled.count
        var coarse: any MTLTexture = pulled[n - 1]
        for l in stride(from: n - 1, through: 0, by: -1) {
            let fineLevel = l == 0 ? seed : pulled[l - 1]
            let dst = l == 0 ? out : filled[l - 1]
            enc.setTexture(coarse, index: 0)
            enc.setTexture(fineLevel, index: 1)
            enc.setTexture(dst, index: 2)
            gpu.dispatch(enc, gpu.push, dst.width, dst.height)
            coarse = dst
        }
    }

    /// 模型的输出（518 × 392 的半精度 / 单精度）传进 GPU，顺手抽样算 2%、98% 分位和 16 × 12 的小图
    private func upload(_ pb: CVPixelBuffer, aspect: CGFloat) -> (lo: Float, hi: Float, thumb: [Float], subject: Float)? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pb)
        let half: Bool
        switch pixelFormat {
        case kCVPixelFormatType_OneComponent16Half: half = true
        case kCVPixelFormatType_OneComponent32Float: half = false
        default: return nil
        }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w >= 16, h >= 16 else { return nil }
        let format: MTLPixelFormat = half ? .r16Float : .r32Float
        if w != width || h != height || format != rawFormat || raw == nil || abs(aspect - glowAspect) > 0.01 {
            guard allocate(w, h, format, aspect: aspect) else { return nil }
        }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb), let raw else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        raw.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)

        let cols = Self.thumbColumns
        let rows = Self.thumbRows
        var sums = [Float](repeating: 0, count: cols * rows)
        var counts = [Int](repeating: 0, count: cols * rows)
        var values: [Float] = []
        values.reserveCapacity((w / 2 + 1) * (h / 2 + 1))
        var vmin = Float.greatestFiniteMagnitude
        var vmax = -Float.greatestFiniteMagnitude
        // 主体：画面中间 60% 那一块
        var middle: [Float] = []
        middle.reserveCapacity(values.capacity / 2)
        let x0 = w / 5, x1 = w - w / 5, y0 = h / 5, y1 = h - h / 5
        for y in stride(from: 0, to: h, by: 2) {
            let row = base + y * bpr
            let ty = min(rows - 1, y * rows / h)
            let inRows = y >= y0 && y < y1
            for x in stride(from: 0, to: w, by: 2) {
                let v = half ? Float(row.load(fromByteOffset: x * 2, as: Float16.self)) : row.load(fromByteOffset: x * 4, as: Float.self)
                guard v.isFinite else { continue }
                values.append(v)
                if inRows, x >= x0, x < x1 { middle.append(v) }
                vmin = min(vmin, v)
                vmax = max(vmax, v)
                let cell = ty * cols + min(cols - 1, x * cols / w)
                sums[cell] += v
                counts[cell] += 1
            }
        }
        guard values.count > 256, vmax > vmin else { return nil }
        let bins = 1024
        var hist = [Int](repeating: 0, count: bins)
        let scale = Float(bins - 1) / (vmax - vmin)
        for v in values { hist[min(bins - 1, max(0, Int((v - vmin) * scale)))] += 1 }
        func percentile(_ q: Float) -> Float {
            let target = Int(Float(values.count) * q)
            var acc = 0
            for (i, c) in hist.enumerated() {
                acc += c
                if acc > target { return vmin + Float(i) / scale }
            }
            return vmax
        }
        let p2 = percentile(0.02)
        let p98 = max(percentile(0.98), p2 + 1e-4)
        var small = [Float](repeating: 0, count: cols * rows)
        for i in 0..<small.count where counts[i] > 0 {
            small[i] = min(1, max(0, (sums[i] / Float(counts[i]) - p2) / (p98 - p2)))
        }
        var subject: Float = 0.6
        if middle.count > 64 {
            middle.sort()
            subject = min(1, max(0, (middle[middle.count * 3 / 4] - p2) / (p98 - p2)))
        }
        return (p2, p98, small, subject)
    }

    /// 画面亮度的 16 × 12 小图（只看真正的画面那块，短边上取约 120 个点；Y 平面 8 位或 10 位）
    private static func lumaThumb(_ frame: CVPixelBuffer, crop: SIMD4<Float>, tenBit: Bool) -> [Float] {
        let cols = 16
        let rows = 12
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard CVPixelBufferGetPlaneCount(frame) >= 2, let base = CVPixelBufferGetBaseAddressOfPlane(frame, 0) else { return [] }
        let w = CVPixelBufferGetWidthOfPlane(frame, 0)
        let h = CVPixelBufferGetHeightOfPlane(frame, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let x0 = min(w - 1, max(0, Int(Float(w) * crop.x)))
        let y0 = min(h - 1, max(0, Int(Float(h) * crop.y)))
        let cw = max(cols, min(w - x0, Int(Float(w) * crop.z)))
        let ch = max(rows, min(h - y0, Int(Float(h) * crop.w)))
        let step = max(1, min(cw, ch) / 120)
        var sums = [Float](repeating: 0, count: cols * rows)
        var counts = [Float](repeating: 0, count: cols * rows)
        var y = 0
        while y < ch {
            let row = base + min(h - 1, y0 + y) * bpr
            let cy = min(rows - 1, y * rows / ch)
            var x = 0
            while x < cw {
                let px = min(w - 1, x0 + x)
                let v = tenBit ? Float(row.loadUnaligned(fromByteOffset: px * 2, as: UInt16.self)) / 65535
                               : Float(row.load(fromByteOffset: px, as: UInt8.self)) / 255
                let i = cy * cols + min(cols - 1, x * cols / cw)
                sums[i] += v
                counts[i] += 1
                x += step
            }
            y += step
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }

    /// 两张亮度小图像不像同一个镜头。各自先标准化（减平均、除标准差）：整体变亮变暗（闪光、淡入淡出）不算差别，
    /// 码值的尺度（SDR 的视频范围、HDR 的 PQ）也不影响门槛；再试着平移 ±2 列、±1 行，取差最小的——镜头在摇不算差别。
    /// 返回那个最小的平均差，和明显更像（比不平移少三成以上）时的平移量（钉住背景时对齐深度小图用，否则 0、0）。
    /// 哪一张几乎一片平（全黑、淡到头）时亮度说明不了什么：nil
    private static func lumaMatch(_ cur: [Float], _ old: [Float]) -> (diff: Float, dx: Int, dy: Int)? {
        let C = thumbColumns
        let R = thumbRows
        guard cur.count == C * R, old.count == cur.count else { return nil }
        func standardized(_ v: [Float]) -> [Float]? {
            var mean: Float = 0
            for x in v { mean += x }
            mean /= Float(v.count)
            var spread: Float = 0
            for x in v { spread += (x - mean) * (x - mean) }
            let sd = (spread / Float(v.count)).squareRoot()
            guard sd.isFinite, sd > 0.004 else { return nil }
            return v.map { ($0 - mean) / sd }
        }
        guard let a = standardized(cur), let b = standardized(old) else { return nil }
        func difference(_ dx: Int, _ dy: Int) -> Float {
            var sum: Float = 0
            var n: Float = 0
            for r in max(0, -dy)..<(R - max(0, dy)) {
                for c in max(0, -dx)..<(C - max(0, dx)) {
                    sum += abs(a[r * C + c] - b[(r + dy) * C + c + dx])
                    n += 1
                }
            }
            return sum / max(1, n)
        }
        let still = difference(0, 0)
        var best = still
        var bx = 0
        var by = 0
        for dy in -1...1 {
            for dx in -2...2 where dx != 0 || dy != 0 {
                let v = difference(dx, dy)
                if v < best {
                    best = v
                    bx = dx
                    by = dy
                }
            }
        }
        if !(best < 0.7 * still) {
            bx = 0
            by = 0
        }
        return (best, bx, by)
    }

    /// 「缩放 + 偏移」把这一帧的小图对到上一帧输出的小图上：两遍最小二乘（第二遍去掉残差最大的三成：在动的东西），
    /// 缩放夹在 0.8…1.25、偏移 ±0.15，只留八成
    private static func anchor(_ cur: [Float], to prev: [Float], dx: Int, dy: Int) -> (Float, Float) {
        var x = cur
        var y = prev
        let C = thumbColumns
        let R = thumbRows
        if dx != 0 || dy != 0, cur.count == C * R, abs(dx) < C, abs(dy) < R {
            // 镜头摇了 (dx, dy) 格：这一帧的 [r][c] 对上一帧的 [r + dy][c + dx]，只用重叠的那一块
            x = []
            y = []
            for r in max(0, -dy)..<(R - max(0, dy)) {
                for c in max(0, -dx)..<(C - max(0, dx)) {
                    x.append(cur[r * C + c])
                    y.append(prev[(r + dy) * C + c + dx])
                }
            }
        }
        var use = [Bool](repeating: true, count: x.count)
        var a: Float = 1
        var b: Float = 0
        for pass in 0..<2 {
            var n: Float = 0
            var sx: Float = 0
            var sy: Float = 0
            var sxx: Float = 0
            var sxy: Float = 0
            for i in x.indices where use[i] {
                n += 1
                sx += x[i]
                sy += y[i]
                sxx += x[i] * x[i]
                sxy += x[i] * y[i]
            }
            let det = n * sxx - sx * sx
            guard n >= 8, abs(det) > 1e-6 else { return (1, 0) }
            a = (n * sxy - sx * sy) / det
            b = (sy - a * sx) / n
            if pass == 0 {
                let r = x.indices.map { abs(a * x[$0] + b - y[$0]) }
                let cutoff = r.sorted()[min(r.count - 1, Int(Float(r.count) * 0.7))]
                for i in x.indices { use[i] = r[i] <= cutoff }
            }
        }
        a = min(1.25, max(0.8, a))
        b = min(0.15, max(-0.15, b))
        return (1 + (a - 1) * 0.8, b * 0.8)
    }

    /// 低分辨率 = 模型的输出（518 × 392），高分辨率 = 2 倍，范围图 = 1/4，柔光小图 64 宽、按片源的宽高比
    private func allocate(_ w: Int, _ h: Int, _ format: MTLPixelFormat, aspect: CGFloat) -> Bool {
        width = w
        height = h
        rawFormat = format
        glowAspect = aspect
        let hw = w * 2
        let hh = h * 2
        let rw = (w + 3) / 4
        let rh = (h + 3) / 4
        let gw = 64
        let gh = max(8, min(96, Int((CGFloat(gw) * aspect).rounded())))
        raw = gpu.texture(format, w, h, shared: true)
        tmpA = gpu.texture(.r16Float, w, h)
        rgA = gpu.texture(.rg16Float, w, h)
        rgB = gpu.texture(.rg16Float, w, h)
        seedLow = gpu.texture(.rgba16Float, w, h)
        bgLow = gpu.texture(.rgba16Float, w, h)
        glowTmp = gpu.texture(.rgba16Float, gw, gh)
        rangeA = gpu.texture(.rg16Float, rw, rh)
        rangeB = gpu.texture(.rg16Float, rw, rh)
        seed = gpu.texture(.rgba16Float, hw, hh)
        slots = (0..<4).compactMap { _ in
            guard let l = gpu.texture(.r16Float, w, h), let d = gpu.texture(.r16Float, hw, hh),
                  let b = gpu.texture(.r16Float, w, h), let c = gpu.texture(.rgba16Float, hw, hh),
                  let r = gpu.texture(.rg16Float, rw, rh), let g = gpu.texture(.rgba16Float, gw, gh),
                  let p = gpu.texture(.rg16Float, w, h), let sg = gpu.texture(.rgba16Float, gw, gh) else { return nil }
            return Slot(low: l, depth: d, back: b, color: c, range: r, glow: g, soft: sg, plateau: p)
        }
        pulled = []
        filled = []
        var lw = hw
        var lh = hh
        while lw > 1 || lh > 1 {
            lw = (lw + 1) / 2
            lh = (lh + 1) / 2
            guard let t = gpu.texture(.rgba16Float, lw, lh) else { return false }
            pulled.append(t)
        }
        for t in pulled.dropLast() {
            guard let f = gpu.texture(.rgba16Float, t.width, t.height) else { return false }
            filled.append(f)
        }
        pulledLow = []
        filledLow = []
        lw = w
        lh = h
        while lw > 1 || lh > 1 {
            lw = (lw + 1) / 2
            lh = (lh + 1) / 2
            guard let t = gpu.texture(.rgba16Float, lw, lh) else { return false }
            pulledLow.append(t)
        }
        for t in pulledLow.dropLast() {
            guard let f = gpu.texture(.rgba16Float, t.width, t.height) else { return false }
            filledLow.append(f)
        }
        ring = 0
        previous = nil
        haveRange = false
        thumb = []
        return raw != nil && tmpA != nil && rgA != nil && rgB != nil && seedLow != nil && bgLow != nil && glowTmp != nil
            && rangeA != nil && rangeB != nil && seed != nil && !pulledLow.isEmpty
            && slots.count == 4 && !pulled.isEmpty
    }
}

// MARK: - 渲染（主线程，跟着显示链）

@MainActor
final class SpatialRenderer {
    enum Phase: Equatable {
        case loading, waiting, live
        case failed(String)
    }

    /// immersion：Cuven Optical Immersion（深度分层 + 头部追踪）；lite：Cuven Optics Lite（分隔线 + 人像抠图，见 OpticsLite.swift）
    enum Style {
        case immersion, lite
    }

    private(set) var phase: Phase = .loading {
        didSet { if phase != oldValue { onPhase?(phase) } }
    }
    var onPhase: ((Phase) -> Void)?

    let style: Style
    /// Lite：画不画两条分隔线（设置里那个开关）
    var liteBars = true
    private let layer: CAMetalLayer
    private let gpu: SpatialGPU
    private let depth: SpatialDepth
    private let matter: OpticsMatter
    private var mattes: [OpticsMatte] = []
    /// Lite：人够大才跳出来（远处的小人不跳）；按时间渐变，抠图时有时无也不一闪一闪
    private var popEase: Float = 0
    /// Lite 的通用主体（飞机、车、动物……）：自己一路，慢于帧率
    private let subjects: OpticsSubjects
    private var subjectResults: [OpticsSubject] = []
    private var subjectInflight = false
    private var subjectSubmitted = -Double.infinity
    private var subjectLatency = 0.08
    private var subjectFailures = 0
    private var subjectOff = false
    private var subjectEase: Float = 0
    private var modelReady = false
    private weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var itemObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var color: SSColor?
    private var hdr = false
    private var videoSize = CGSize.zero
    private var frames: [Frame] = []
    private var lastFetched = -Double.infinity
    /// 片源的帧间隔（相邻两次取到的帧的时间差，慢慢跟）；往前取多少帧按它封顶
    private var sourceInterval = 1.0 / 24
    private var lastItemTime: Double?
    private var inflight = 0
    private var generation = 0
    private var lastSubmitted = -Double.infinity
    private var lastSubmitAt: CFTimeInterval = 0
    private var results: [SpatialDepth.Result] = []
    private var depthMix: Float = 0
    private var lookahead = 0.1
    private var latency = 0.06
    private var configuredAt: CFTimeInterval = 0
    private var modelReadyAt: CFTimeInterval = 0
    private var failures = 0
    /// 最近一张柔光小图（拖过进度条、深度还没好时框外先用它）
    private var lastGlow: (any MTLTexture)?
    private var lastSoft: (any MTLTexture)?
    /// 片源里真正的画面（去掉烧进去的黑边；x、y、宽、高，0…1）
    private var crop = SIMD4<Float>(0, 0, 1, 1)
    /// 黑边检测：前 2.5 秒里每 3 帧看一次，取最小的那次（亮的镜头会把误判的行排除掉）
    private var barSamples = 0
    private var barMin: (top: Int, bottom: Int, left: Int, right: Int, w: Int, h: Int)?
    private var barsDone = false
    /// 主体平面（零视差）：跟着深度那边给的慢慢挪
    private var planeEase: Float = 0.5
    private var flat: (any MTLTexture)?
    private var reportStart: CFTimeInterval = 0
    private var reportDepths = 0
    private var reportDraws = 0
    /// 渲染分辨率（相对屏幕原生像素）：先用原生；掉帧且 GPU 吃紧时降一档，连续 2 秒很闲再升回去
    private static let renderLevels: [CGFloat] = [1, 0.86, 0.74, 0.64, 0.55]
    private var renderLevel = 0
    private var calmWindows = 0
    private var loadCheckAt: CFTimeInterval = 0
    private var frameDuration: CFTimeInterval = 1.0 / 120
    private var gpuMillis = 0.0
    private let clock = SpatialFrameClock()

    private struct Frame {
        let pts: Double
        let buffer: CVPixelBuffer
    }

    /// model：深度模型（Immersion 要；Lite 不用模型，传 nil）
    init?(layer: CAMetalLayer, model: URL?, style: Style = .immersion) {
        guard let gpu = SpatialGPU.shared, style == .lite || model != nil else { return nil }
        self.gpu = gpu
        self.layer = layer
        self.style = style
        depth = SpatialDepth(gpu: gpu)
        matter = OpticsMatter(gpu: gpu)
        subjects = OpticsSubjects(gpu: gpu)
        layer.device = gpu.device
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        let fd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 1, height: 1, mipmapped: false)
        fd.usage = .shaderRead
        fd.storageMode = .shared
        if let t = gpu.device.makeTexture(descriptor: fd) {
            var zero = Float16(0)
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 2)
            flat = t
        }
        guard style == .immersion, let model else {
            // Lite：系统自带的人像分割，不用等模型；第一张画面到了就能画
            modelReady = true
            modelReadyAt = CACurrentMediaTime()
            phase = .waiting
            return
        }
        depth.load(model) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.phase = .failed(error)
                    return
                }
                self.modelReady = true
                self.modelReadyAt = CACurrentMediaTime()
                if self.phase == .loading { self.phase = .waiting }
            }
        }
    }

    /// 接上播放器（换集、自动恢复换了 item 都跟着走）
    func attach(_ p: AVPlayer?) {
        guard p !== player || itemObservation == nil else { return }
        player = p
        itemObservation?.invalidate()
        itemObservation = p?.observe(\.currentItem, options: [.initial, .new]) { [weak self] pl, _ in
            let it = pl.currentItem
            Task { @MainActor [weak self] in self?.use(it) }
        }
        if p == nil { use(nil) }
    }

    func detach() {
        itemObservation?.invalidate()
        itemObservation = nil
        use(nil)
        player = nil
        onPhase = nil
        CVMetalTextureCacheFlush(gpu.cache, 0)
    }

    private func use(_ it: AVPlayerItem?) {
        if it === item, output != nil { return }
        if let out = output, let old = item, old.outputs.contains(where: { $0 === out }) { old.remove(out) }
        output = nil
        statusObservation?.invalidate()
        statusObservation = nil
        item = it
        color = nil
        videoSize = .zero
        crop = SIMD4(0, 0, 1, 1)
        barSamples = 0
        barMin = nil
        barsDone = false
        flush()
        guard let it else { return }
        if it.status == .readyToPlay {
            configure(it)
        } else {
            statusObservation = it.observe(\.status, options: [.new]) { [weak self] i, _ in
                guard i.status == .readyToPlay else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.item === i, self.output == nil else { return }
                    self.configure(i)
                }
            }
        }
    }

    private func configure(_ it: AVPlayerItem) {
        let formats = Self.formats(it)
        if formats.contains(where: Self.isDolbyVision) {
            phase = .failed("杜比视界片源：先用舒适光学系统")
            return
        }
        hdr = formats.contains(where: Self.isHDR)
        let hlg = formats.contains { Self.transfer(of: $0) == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) }
        videoSize = it.presentationSize
        addOutput(to: it, hlg: hlg, formats: formats)
    }

    /// 挂上视频输出（SDR 8 位 / HDR 10 位），层按片源的色彩空间显示
    private func addOutput(to it: AVPlayerItem, hlg: Bool, formats: [CMFormatDescription]) {
        var attrs: [String: Any] = [:]
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        it.add(out)
        output = out
        configuredAt = CACurrentMediaTime()
        layer.pixelFormat = hdr ? .bgr10a2Unorm : .bgra8Unorm
        if hdr {
            layer.colorspace = CGColorSpace(name: hlg ? CGColorSpace.itur_2100_HLG : CGColorSpace.itur_2100_PQ)
            layer.wantsExtendedDynamicRangeContent = true
            if CAEDRMetadata.isAvailable { layer.edrMetadata = hlg ? CAEDRMetadata.hlg : Self.hdr10(formats) }
        } else {
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
            layer.wantsExtendedDynamicRangeContent = false
            layer.edrMetadata = nil
        }
        // 输出中途接上：原地精确跳一下，帧马上开始来
        if let p = player { PlayerVideoSurface.resync(p) }
        Perf.log("spatial attach \(Int(videoSize.width))x\(Int(videoSize.height))\(hdr ? (hlg ? " HLG" : " PQ") : "")")
    }

    // MARK: 每次刷新

    /// 显示链的一帧：取帧、排深度、画。head：头的偏移（已按设置反过向），closeness：凑近多少（1 − 远近），amount：视差量
    func tick(host: CFTimeInterval, dt: CFTimeInterval, frame: CFTimeInterval, head: CGPoint, closeness: CGFloat, amount: CGFloat,
              debug: Bool, bounds: CGRect, scale: CGFloat) {
        guard modelReady, let output else { return }
        if frame > 0.002, frame < 0.1, abs(frame - frameDuration) > 0.0005 {
            frameDuration = frame
            clock.setNominal(frame)
        }
        if case .failed = phase { return }
        let now = CACurrentMediaTime()
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .critical {
            phase = .failed("设备太热：先用舒适光学系统")
            return
        }
        let t = output.itemTime(forHostTime: host).seconds
        guard t.isFinite else { return }
        // 拖过进度条、跳过片头：队列、深度都作废
        if let last = lastItemTime, t < last - 0.25 || t > last + 2 { flush() }
        lastItemTime = t
        fetch(output, at: t)

        var index: Int?
        for (i, f) in frames.enumerated() where f.pts <= t + 0.004 { index = i }
        if let i = index, i > 0 { frames.removeFirst(i) }
        // 计时从「接上片源」和「模型载好」里晚的那个算（模型第一次在神经网络引擎上准备可能要十几秒）
        let since = max(configuredAt, modelReadyAt)
        if phase == .waiting, now - since > 8, frames.isEmpty, (player?.rate ?? 0) != 0 {
            phase = .failed("拿不到画面：先用舒适光学系统")
            return
        }
        if style == .lite {
            submitMatte(now: now, at: t, throttled: thermal == .serious)
            // 通用主体：设备热了不跑
            if thermal.rawValue < ProcessInfo.ThermalState.serious.rawValue { submitSubject() }
            guard index != nil, let shown = frames.first else { return }
            // 抠图还没好（刚打开、刚拖过进度条）也先画：框和分隔线照常，人等抠图到了再盖上来
            if phase != .live { phase = .live }
            let m = matteFor(shown.pts)
            if let m {
                // 迟滞：人占画面 1.2% 以上才跳出来，0.6% 以下才收回去
                let target: Float = m.area > 0.012 ? 1 : (m.area < 0.006 ? 0 : (popEase > 0.5 ? 1 : 0))
                popEase += (target - popEase) * Float(1 - exp(-max(0, dt) / 0.25))
            }
            let sub = subjectFor(shown.pts)
            // 主体：占画面 0.4% 以上、一半以下才算（太小看不清，太大多半是整片背景），按时间渐变
            let subTarget: Float = sub.map { $0.area > 0.004 && $0.area < 0.5 ? 1 : 0 } ?? 0
            subjectEase += (subTarget - subjectEase) * Float(1 - exp(-max(0, dt) / 0.2))
            if drawLite(shown, matte: m, subject: sub, bounds: bounds, scale: scale) {
                reportDraws += 1
            }
            adapt(now)
            report(now)
            return
        }
        submit(now: now, throttled: thermal == .serious)
        guard index != nil, let shown = frames.first else { return }
        let r = depthFor(shown.pts)
        let want: Float = r == nil ? 0 : 1
        depthMix += (want - depthMix) * Float(1 - exp(-max(0, dt) / 0.18))
        if let r {
            planeEase += (r.plane - planeEase) * Float(1 - exp(-max(0, dt) / 0.4))
        }
        if phase != .live {
            guard r != nil else {
                if phase == .waiting, now - since > 15 { phase = .failed("深度估计跟不上：先用舒适光学系统") }
                return
            }
            phase = .live
        }
        if draw(shown, depth: r, head: head, closeness: closeness, amount: amount, debug: debug, bounds: bounds, scale: scale) {
            reportDraws += 1
        }
        adapt(now)
        report(now)
    }

    /// 每半秒看一次：掉帧（> 8%）而且 GPU 吃紧（画一帧超过帧长的一半），或者 GPU 已经顶满（> 90%）→ 降一档；
    /// 一帧不掉、GPU 不到 45% 连着 2 秒 → 升一档（升一档像素多约 35%，不会马上又降回去）
    private func adapt(_ now: CFTimeInterval) {
        guard now - loadCheckAt >= 0.5 else { return }
        loadCheckAt = now
        let s = clock.take()
        guard s.shown + s.dropped >= 10, s.gpu > 0 else { return }
        gpuMillis = s.gpu * 1000
        let load = s.gpu / max(frameDuration, 1.0 / 240)
        let dropRate = Double(s.dropped) / Double(s.shown + s.dropped)
        if (dropRate > 0.08 && load > 0.5) || load > 0.9 {
            calmWindows = 0
            if renderLevel < Self.renderLevels.count - 1 {
                renderLevel += 1
                Perf.log(String(format: "spatial render %.0f%% (gpu %.1f ms, drop %.0f%%)",
                                Self.renderLevels[renderLevel] * 100, gpuMillis, dropRate * 100))
            }
        } else if s.dropped == 0, load < 0.45, renderLevel > 0 {
            calmWindows += 1
            if calmWindows >= 4 {
                calmWindows = 0
                renderLevel -= 1
                Perf.log(String(format: "spatial render %.0f%% (gpu %.1f ms)", Self.renderLevels[renderLevel] * 100, gpuMillis))
            }
        } else {
            calmWindows = 0
        }
    }

    /// 平时只往前取（预取）；刚接上、刚拖过进度条时先把眼前这一张也取上，马上有东西画
    private func fetch(_ out: AVPlayerItemVideoOutput, at t: Double) {
        // 往前取最多 6 个片源帧间隔：队列留 8 张，50 / 60 帧的片源按秒数往前取会超过 8 张（深度慢的时候 0.15 秒 = 9 张），
        // 超出去的会把轮到显示的那一帧挤掉、画面停住（审查发现）。深度赶不上的帧照旧借时间上最近的那张深度
        let ahead = min(lookahead, 6 * sourceInterval)
        let targets = frames.isEmpty ? [t, t + ahead] : [t + ahead]
        for when in targets {
            let ct = CMTime(seconds: when, preferredTimescale: 600_000)
            guard out.hasNewPixelBuffer(forItemTime: ct) else { continue }
            var shown = CMTime.invalid
            guard let pb = out.copyPixelBuffer(forItemTime: ct, itemTimeForDisplay: &shown) else { continue }
            let pts = shown.isValid && shown.seconds.isFinite ? shown.seconds : when
            guard pts > lastFetched + 0.0005 else { continue }
            let gap = pts - lastFetched
            if gap > 0.004, gap < 0.1 { sourceInterval += (gap - sourceInterval) * 0.2 }
            if color == nil {
                // HLS 的轨道常常不给格式：第一张帧上写着 PQ / HLG 才知道是 HDR，换成 10 位的输出重来
                if !hdr, let hlg = Self.hdrTransfer(of: pb) {
                    switchToHDR(hlg: hlg)
                    return
                }
                color = Self.colorSpec(pb, hdr: hdr)
            }
            frames.append(Frame(pts: pts, buffer: pb))
            lastFetched = pts
            detectBars(pb)
            if videoSize.width < 2 || videoSize.height < 2 {
                videoSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            }
        }
        if frames.count > 8 {
            // 只丢已经过去的：轮到显示的那一帧（最后一张 pts ≤ t 的）和它后面的留着；实在太多（> 12 张）才硬砍
            var due = 0
            for (i, f) in frames.enumerated() where f.pts <= t + 0.004 { due = i }
            let drop = max(min(frames.count - 8, due), frames.count - 12)
            if drop > 0 { frames.removeFirst(drop) }
        }
    }

    /// 帧上的传递函数：PQ → false，HLG → true，SDR → nil
    private static func hdrTransfer(of pb: CVPixelBuffer) -> Bool? {
        guard let t = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String else { return nil }
        if t == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) { return false }
        if t == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) { return true }
        return nil
    }

    private func switchToHDR(hlg: Bool) {
        guard let it = item else { return }
        if let out = output, it.outputs.contains(where: { $0 === out }) { it.remove(out) }
        output = nil
        flush()
        color = nil
        hdr = true
        addOutput(to: it, hlg: hlg, formats: [])
        Perf.log("spatial switch to \(hlg ? "HLG" : "PQ") output")
    }

    /// 电影常把 2.39 : 1 的画面加黑边存成 16 : 9：黑边要先去掉再估深度、再画（不然黑边自己就成了一层，画面边上一挪就露）
    private func detectBars(_ pb: CVPixelBuffer) {
        guard !barsDone else { return }
        barSamples += 1
        let elapsed = CACurrentMediaTime() - configuredAt
        if barSamples % 3 == 0, let b = Self.blackBars(pb) {
            if let m = barMin {
                barMin = (min(m.top, b.top), min(m.bottom, b.bottom), min(m.left, b.left), min(m.right, b.right), b.w, b.h)
            } else {
                barMin = b
            }
        }
        guard barSamples >= 36 || elapsed > 2.5 else { return }
        barsDone = true
        guard let m = barMin else { return }
        // 一边至少 1%、上下（左右）加起来至少 3% 才算；往里多让 2 像素（黑边和画面之间常有一条过渡）
        let vertical = m.top >= m.h / 100 && m.bottom >= m.h / 100 && m.top + m.bottom >= m.h * 3 / 100
        let horizontal = m.left >= m.w / 100 && m.right >= m.w / 100 && m.left + m.right >= m.w * 3 / 100
        guard vertical || horizontal else { return }
        let top = vertical ? m.top + 2 : 0
        let bottom = vertical ? m.bottom + 2 : 0
        let left = horizontal ? m.left + 2 : 0
        let right = horizontal ? m.right + 2 : 0
        let w = Float(m.w)
        let h = Float(m.h)
        crop = SIMD4(Float(left) / w, Float(top) / h, Float(m.w - left - right) / w, Float(m.h - top - bottom) / h)
        flush()
        Perf.log("spatial letterbox \(top)/\(bottom)/\(left)/\(right) of \(m.w)x\(m.h)")
    }

    /// 一帧里上下左右的黑边各有几行（列）：一行里所有取样点都接近黑才算；整帧都暗（淡入淡出）的不算数
    private static func blackBars(_ pb: CVPixelBuffer) -> (top: Int, bottom: Int, left: Int, right: Int, w: Int, h: Int)? {
        guard CVPixelBufferGetPlaneCount(pb) >= 1 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        guard w >= 64, h >= 64 else { return nil }
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let format = CVPixelBufferGetPixelFormatType(pb)
        let wide = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        func luma(_ x: Int, _ y: Int) -> Float {
            let row = base + y * bpr
            if wide { return Float(row.load(fromByteOffset: x * 2, as: UInt16.self)) / 65535 }
            return Float(row.load(fromByteOffset: x, as: UInt8.self)) / 255
        }
        let limit: Float = 0.11
        func rowBlack(_ y: Int) -> Bool {
            stride(from: w / 40, to: w - w / 40, by: max(1, w / 48)).allSatisfy { luma($0, y) < limit }
        }
        func colBlack(_ x: Int) -> Bool {
            stride(from: h / 40, to: h - h / 40, by: max(1, h / 48)).allSatisfy { luma(x, $0) < limit }
        }
        if rowBlack(h / 2) || colBlack(w / 2) { return nil }
        var top = 0
        while top < h / 3, rowBlack(top) { top += 1 }
        var bottom = 0
        while bottom < h / 3, rowBlack(h - 1 - bottom) { bottom += 1 }
        var left = 0
        while left < w / 3, colBlack(left) { left += 1 }
        var right = 0
        while right < w / 3, colBlack(w - 1 - right) { right += 1 }
        return (top, bottom, left, right, w, h)
    }

    /// 深度这边闲着：把取到的最新一帧（离显示还有一段时间的那张）交过去
    private func submit(now: CFTimeInterval, throttled: Bool) {
        guard inflight == 0, let color, let job = frames.last, job.pts > lastSubmitted + 0.0005 else { return }
        if throttled, now - lastSubmitAt < 0.125 { return }
        inflight += 1
        lastSubmitted = job.pts
        lastSubmitAt = now
        let gen = generation
        depth.run(job.buffer, pts: job.pts, color: color, crop: crop) { [weak self] result in
            Task { @MainActor [weak self] in self?.finished(result, generation: gen, started: now) }
        }
    }

    /// Lite：按顺序把取到的帧交给人像分割（上一张还没好就不交）——每一张要显示的帧都有自己的抠图，人的边和画面对得上；
    /// 已经过去的不交（跟不上时往后跳）
    private func submitMatte(now: CFTimeInterval, at t: Double, throttled: Bool) {
        guard inflight == 0,
              let job = frames.first(where: { $0.pts > lastSubmitted + 0.0005 && $0.pts > t - 0.03 }) else { return }
        if throttled, now - lastSubmitAt < 0.125 { return }
        inflight += 1
        lastSubmitted = job.pts
        lastSubmitAt = now
        let gen = generation
        matter.run(job.buffer, pts: job.pts, crop: crop) { [weak self] m in
            Task { @MainActor [weak self] in self?.finishedMatte(m, generation: gen, started: now) }
        }
    }

    /// Lite 的通用主体：挑最新取到、还没交过的那一帧（它慢，挑新的才赶得上显示）
    private func submitSubject() {
        guard !subjectOff, !subjectInflight, let job = frames.last, job.pts > subjectSubmitted + 0.0005 else { return }
        subjectInflight = true
        subjectSubmitted = job.pts
        let gen = generation
        let started = CACurrentMediaTime()
        subjects.run(job.buffer, pts: job.pts, crop: crop) { [weak self] r in
            Task { @MainActor [weak self] in self?.finishedSubject(r, generation: gen, started: started) }
        }
    }

    private func finishedSubject(_ r: OpticsSubject?, generation gen: Int, started: CFTimeInterval) {
        subjectInflight = false
        guard gen == generation else { return }
        guard let r else {
            subjectFailures += 1
            // 这台设备上跑不了（或者一直出错）：只剩人像那一路
            if subjectFailures >= 10 {
                subjectOff = true
                Perf.log("optics lite: subject masks off")
            }
            return
        }
        subjectFailures = 0
        subjectLatency = subjectLatency * 0.8 + (CACurrentMediaTime() - started) * 0.2
        subjectResults.append(r)
        if subjectResults.count > 6 { subjectResults.removeFirst(subjectResults.count - 6) }
    }

    /// 这一帧的主体抠图，和要平移多少（画面坐标）：这一帧有就直接用；没有就拿前后两张按重心插出主体挪到哪，
    /// 只有前面的就按前两张的速度往前推（最多推 0.25 秒）
    private func subjectFor(_ pts: Double) -> (texture: any MTLTexture, shift: SIMD2<Float>, area: Float)? {
        guard !subjectResults.isEmpty else { return nil }
        let before = subjectResults.last { $0.pts <= pts + 0.004 }
        let after = subjectResults.first { $0.pts > pts + 0.004 }
        if let b = before, pts - b.pts < 0.012 {
            return b.texture.map { ($0, .zero, b.area) }
        }
        if let b = before, let a = after, a.pts - b.pts < 0.35 {
            let k = Float((pts - b.pts) / max(0.001, a.pts - b.pts))
            let c = b.center + (a.center - b.center) * k
            // 离得近的那一张平移过去；没认出主体的那一张不用
            if k < 0.5, let tb = b.texture { return (tb, c - b.center, b.area) }
            if let ta = a.texture { return (ta, c - a.center, a.area) }
            if let tb = b.texture { return (tb, c - b.center, b.area) }
            return nil
        }
        if let b = before, pts - b.pts < 0.25, let tb = b.texture {
            var shift = SIMD2<Float>(0, 0)
            if let i = subjectResults.lastIndex(where: { $0.pts == b.pts }), i > 0 {
                let p = subjectResults[i - 1]
                if p.texture != nil, b.pts - p.pts < 0.35, b.pts - p.pts > 0.001 {
                    let v = (b.center - p.center) / Float(b.pts - p.pts) * Float(pts - b.pts)
                    shift = SIMD2(max(-0.15, min(0.15, v.x)), max(-0.15, min(0.15, v.y)))
                }
            }
            return (tb, shift, b.area)
        }
        if let a = after, a.pts - pts < 0.1, let ta = a.texture {
            return (ta, .zero, a.area)
        }
        return nil
    }

    private func finishedMatte(_ m: OpticsMatte?, generation gen: Int, started: CFTimeInterval) {
        inflight = max(0, inflight - 1)
        guard gen == generation, let m else { return }
        reportDepths += 1
        latency = latency * 0.8 + (CACurrentMediaTime() - started) * 0.2
        // 往前取多少：人像、通用主体里慢的那一路做完时这一帧还没显示
        lookahead = min(0.18, max(0.04, max(latency, subjectOff ? 0 : subjectLatency) * 1.3 + 0.02))
        mattes.append(m)
        // 正在显示的那张到往前取的几张都要留着（纹理 8 张轮流用，留 5 张不会被改写）
        if mattes.count > 5 { mattes.removeFirst(mattes.count - 5) }
    }

    /// 这一帧的抠图（差一帧以内；人动得快，借别的帧的会对不上：宁可这一帧人不跳出来）
    private func matteFor(_ pts: Double) -> OpticsMatte? {
        var best: OpticsMatte?
        var gap = Double.infinity
        for m in mattes {
            let g = abs(m.pts - pts)
            if g < gap {
                gap = g
                best = m
            }
        }
        return gap < 0.045 ? best : nil
    }

    private func finished(_ r: SpatialDepth.Result?, generation gen: Int, started: CFTimeInterval) {
        inflight = max(0, inflight - 1)
        guard gen == generation else { return }
        guard let r else {
            failures += 1
            if failures >= 30 { phase = .failed("深度估计出错：先用舒适光学系统") }
            return
        }
        failures = 0
        reportDepths += 1
        latency = latency * 0.8 + (CACurrentMediaTime() - started) * 0.2
        lookahead = min(0.15, max(0.06, latency * 1.4 + 0.02))
        results.append(r)
        if results.count > 3 { results.removeFirst(results.count - 3) }
    }

    /// 时间上离这张最近的深度（半秒以内）
    private func depthFor(_ pts: Double) -> SpatialDepth.Result? {
        var best: SpatialDepth.Result?
        var gap = Double.infinity
        for r in results {
            let g = abs(r.pts - pts)
            if g < gap {
                gap = g
                best = r
            }
        }
        return gap < 0.5 ? best : nil
    }

    private func flush() {
        frames.removeAll()
        results.removeAll()
        mattes.removeAll()
        matter.reset()
        subjectResults.removeAll()
        subjectSubmitted = -.infinity
        generation += 1
        lastSubmitted = -.infinity
        lastFetched = -.infinity
        lastItemTime = nil
        depth.reset()
    }

    /// 屏幕所在的深度（0 远 … 1 近）：放在偏远处——背景大致稳在屏幕里，近处的东西反着走、浮在屏幕外面
    nonisolated static let screenPlane: Float = 0.35
    /// 比屏幕近的那一段柔和地收多少（tanh 的 k）：离得最近的东西不会一挪就露出一大片
    nonisolated static let nearSqueeze: Float = 0.5

    private func draw(_ f: Frame, depth r: SpatialDepth.Result?, head: CGPoint, closeness: CGFloat, amount: CGFloat, debug: Bool,
                      bounds: CGRect, scale: CGFloat) -> Bool {
        guard let color, let pipeline = gpu.scene(layer.pixelFormat), let planes = gpu.planes(of: f.buffer, tenBit: color.tenBit),
              let flat else { return false }
        // 渲染分辨率按 GPU 的负载调（adapt）；层按原生比例摆，画好的那张由系统放大到整块
        let px = scale * Self.renderLevels[renderLevel]
        let pixels = CGSize(width: max(2, (bounds.width * px).rounded()), height: max(2, (bounds.height * px).rounded()))
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != pixels { layer.drawableSize = pixels }
        let full = videoSize.width > 1 && videoSize.height > 1
            ? videoSize : CGSize(width: CVPixelBufferGetWidth(f.buffer), height: CVPixelBufferGetHeight(f.buffer))
        // 深度对应的那一块（去掉黑边）；画面框按它的宽高比放进屏幕
        let cr = r?.crop ?? crop
        let video = CGSize(width: full.width * CGFloat(cr.z), height: full.height * CGFloat(cr.w))
        let canvas = CGRect(origin: .zero, size: pixels)
        let fit = AVMakeRect(aspectRatio: video, insideRect: canvas)
        guard fit.width >= 2, fit.height >= 2, let drawable = layer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pixels.width), height: Double(pixels.height), znear: 0, zfar: 1))

        // 系统「减弱动态效果」开着：视差减半
        let a = Float(amount) * (UIAccessibility.isReduceMotionEnabled ? 0.5 : 1)
        let ws = r == nil ? Self.screenPlane : planeEase
        let close = Float(max(-0.25, min(0.25, closeness)))
        let zoomTerm: Float = 0.35
        // 不再整体放大裁掉一圈：头挪动时片源外面露出来的地方照着边镜像延伸、再变成柔光（画面一点不少）
        let overscan: Float = 1.004
        // 步进：整段（深度 1 → 0）在高分辨率深度上跨几格，就走几步（每次只走「附近最近 … 最远」那一段）
        let depthW = Float(r?.depth.width ?? 64)
        let depthH = Float(r?.depth.height ?? 36)
        let reach = max(abs(Float(head.x)) * depthW, abs(Float(head.y)) * depthH) * a / overscan
        let steps = min(96, ceil(reach) + 4)
        // 片源比屏幕大：4 点取样（一个屏幕像素在片源里的 1/4）
        let minify: Float = CGFloat(planes.y.width) * CGFloat(cr.z) > fit.width * 1.25 ? 1 : 0
        let foot = SIMD2<Float>(Float(0.25 / fit.width) / overscan, Float(0.25 / fit.height) / overscan)
        // 「墙」：断层两边这一刻被拉开多少才换成补的背景（按画面宽度算：验证台上 1280 宽时 1.2 … 4 像素；
        // 更窄的缝照常连着，看不出来）
        let wallScale = Float(fit.width) / 1280
        var d = SSDraw(head: SIMD4(Float(head.x), Float(head.y), close, r == nil ? 0 : depthMix),
                       shape: SIMD4(a, ws, zoomTerm, overscan),
                       march: SIMD4(steps, 5, 1.2 * wallScale, 4.0 * wallScale),
                       view: SIMD4(Float(fit.width), Float(fit.height), Float(14 * px), debug ? 1 : 0),
                       rect: SIMD4(Float(fit.minX), Float(fit.minY), Float(fit.width), Float(fit.height)),
                       range: color.range, toR: color.toR, toG: color.toG, toB: color.toB,
                       flags: SIMD4(0.12, minify, 1, 0),
                       extra: SIMD4(foot.x, foot.y, 0.55, 5),
                       crop: cr)
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&d, length: MemoryLayout<SSDraw>.stride, index: 0)
        enc.setFragmentTexture(planes.y, index: 0)
        enc.setFragmentTexture(planes.c, index: 1)
        enc.setFragmentTexture(r?.depth ?? flat, index: 2)
        enc.setFragmentTexture(r?.back ?? flat, index: 3)
        enc.setFragmentTexture(r?.color ?? flat, index: 4)
        enc.setFragmentTexture(r?.range ?? flat, index: 5)
        enc.setFragmentTexture(r?.glow ?? lastGlow ?? flat, index: 6)
        enc.setFragmentTexture(r?.plateau ?? flat, index: 7)
        enc.setFragmentTexture(r?.soft ?? lastSoft ?? flat, index: 8)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        if let g = r?.glow { lastGlow = g }
        if let g = r?.soft { lastSoft = g }
        let holders = planes.holders
        let buffer = f.buffer
        let clock = self.clock
        cb.addCompletedHandler { b in
            _ = holders
            _ = buffer
            clock.gpuTime(b.gpuEndTime - b.gpuStartTime)
        }
        drawable.addPresentedHandler { d in clock.presented(at: d.presentedTime) }
        cb.present(drawable)
        cb.commit()
        return true
    }

    /// Lite 画的参数（和 SpatialScene.metal 的 SSLite 一一对应）
    private struct SSLite {
        var rect: SIMD4<Float>
        var window: SIMD4<Float>
        var bars: SIMD4<Float>
        var range: SIMD4<Float>
        var toR: SIMD4<Float>
        var toG: SIMD4<Float>
        var toB: SIMD4<Float>
        var crop: SIMD4<Float>
        var flags: SIMD4<Float>
        var extra: SIMD4<Float>
        var subject: SIMD4<Float>
    }

    /// Cuven Optics Lite：框里的画面（上下各缩进一截）+ 两条分隔线，人按抠图整个盖在上面（伸进黑边、压过分隔线）
    private func drawLite(_ f: Frame, matte m: OpticsMatte?, subject sub: (texture: any MTLTexture, shift: SIMD2<Float>, area: Float)?,
                          bounds: CGRect, scale: CGFloat) -> Bool {
        guard let color, let pipeline = gpu.lite(layer.pixelFormat), let planes = gpu.planes(of: f.buffer, tenBit: color.tenBit),
              let flat else { return false }
        let px = scale * Self.renderLevels[renderLevel]
        let pixels = CGSize(width: max(2, (bounds.width * px).rounded()), height: max(2, (bounds.height * px).rounded()))
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != pixels { layer.drawableSize = pixels }
        let full = videoSize.width > 1 && videoSize.height > 1
            ? videoSize : CGSize(width: CVPixelBufferGetWidth(f.buffer), height: CVPixelBufferGetHeight(f.buffer))
        let cr = crop
        let video = CGSize(width: full.width * CGFloat(cr.z), height: full.height * CGFloat(cr.w))
        let fit = AVMakeRect(aspectRatio: video, insideRect: CGRect(origin: .zero, size: pixels))
        guard fit.width >= 2, fit.height >= 2, let drawable = layer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pixels.width), height: Double(pixels.height), znear: 0, zfar: 1))
        let minify: Float = CGFloat(planes.y.width) * CGFloat(cr.z) > fit.width * 1.25 ? 1 : 0
        let inset = OpticsLiteLayout.inset
        let bars = OpticsLiteLayout.bars
        var d = SSLite(rect: SIMD4(Float(fit.minX), Float(fit.minY), Float(fit.width), Float(fit.height)),
                       window: SIMD4(0, inset, 1, 1 - inset),
                       bars: SIMD4(bars.0, bars.1, OpticsLiteLayout.barHalfWidth, liteBars ? 1 : 0),
                       range: color.range, toR: color.toR, toG: color.toG, toB: color.toB,
                       crop: cr,
                       flags: SIMD4(m == nil ? 0 : 1, 0, minify, popEase),
                       extra: SIMD4(Float(0.25 / fit.width), Float(0.25 / fit.height), 0, 0),
                       subject: SIMD4(sub == nil ? 0 : 1, sub?.shift.x ?? 0, sub?.shift.y ?? 0, subjectEase))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&d, length: MemoryLayout<SSLite>.stride, index: 0)
        enc.setFragmentTexture(planes.y, index: 0)
        enc.setFragmentTexture(planes.c, index: 1)
        enc.setFragmentTexture(m?.texture ?? flat, index: 2)
        enc.setFragmentTexture(sub?.texture ?? flat, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        let holders = planes.holders
        let buffer = f.buffer
        let clock = self.clock
        cb.addCompletedHandler { b in
            _ = holders
            _ = buffer
            clock.gpuTime(b.gpuEndTime - b.gpuStartTime)
        }
        drawable.addPresentedHandler { d in clock.presented(at: d.presentedTime) }
        cb.present(drawable)
        cb.commit()
        return true
    }

    /// 每 2 秒给设置里那一行报一次：深度每秒几次、从交过去到做好多久
    private func report(_ now: CFTimeInterval) {
        if reportStart == 0 { reportStart = now }
        let span = now - reportStart
        guard span >= 2 else { return }
        let fps = Double(reportDepths) / span
        SpatialStatus.shared.detail = String(format: "%@ %.0f 次/秒 · 每次 %.0f 毫秒 · 画面 %.0f 帧/秒 · 渲染 %.0f%% · GPU %.1f 毫秒",
                                             style == .lite ? "抠像" : "深度", fps, latency * 1000, Double(reportDraws) / span,
                                             Self.renderLevels[renderLevel] * 100, gpuMillis)
        reportStart = now
        reportDepths = 0
        reportDraws = 0
    }

    // MARK: 片源格式

    private static func formats(_ item: AVPlayerItem) -> [CMFormatDescription] {
        item.tracks.compactMap(\.assetTrack)
            .filter { $0.mediaType == .video }
            .flatMap { $0.formatDescriptions.map { $0 as! CMFormatDescription } }
    }

    private static func transfer(of fd: CMFormatDescription) -> String? {
        CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    }

    private static func isDolbyVision(_ fd: CMFormatDescription) -> Bool {
        let dolbyVision: Set<FourCharCode> = [0x6476_6831, 0x6476_6865, 0x6476_6131, 0x6476_6176]   // dvh1 dvhe dva1 dvav
        return dolbyVision.contains(CMFormatDescriptionGetMediaSubType(fd))
    }

    private static func isHDR(_ fd: CMFormatDescription) -> Bool {
        guard let t = transfer(of: fd) else { return false }
        return t == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || t == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
    }

    /// HDR10 的母版信息（片源带着就用，没有按 1000 尼特）
    private static func hdr10(_ formats: [CMFormatDescription]) -> CAEDRMetadata {
        for fd in formats {
            let display = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data
            let content = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data
            if display != nil || content != nil {
                return CAEDRMetadata.hdr10(displayInfo: display, contentInfo: content, opticalOutputScale: 10000)
            }
        }
        return CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 10000)
    }

    private static func colorSpec(_ pb: CVPixelBuffer, hdr: Bool) -> SSColor {
        let format = CVPixelBufferGetPixelFormatType(pb)
        let ten = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let s: Float = ten ? 65535.0 / 65472.0 : 1
        let range: SIMD4<Float>
        if full {
            range = SIMD4(s, 0, s, (ten ? 512.0 / 1023.0 : 128.0 / 255.0) / s)
        } else if ten {
            range = SIMD4(s * 1023.0 / 876.0, 64.0 / 1023.0 / s, s * 1023.0 / 896.0, 512.0 / 1023.0 / s)
        } else {
            range = SIMD4(255.0 / 219.0, 16.0 / 255.0, 255.0 / 224.0, 128.0 / 255.0)
        }
        let rows = matrix(pb, hdr: hdr)
        return SSColor(range: range, toR: rows.0, toG: rows.1, toB: rows.2, tenBit: ten)
    }

    private static func matrix(_ pb: CVPixelBuffer, hdr: Bool) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        if let name = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String {
            if name == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) { return MotionEngine.matrixRows(.bt2020) }
            if name == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) { return MotionEngine.matrixRows(.bt601) }
            if name == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) { return MotionEngine.matrixRows(.bt709) }
        }
        if hdr { return MotionEngine.matrixRows(.bt2020) }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        return MotionEngine.matrixRows(h >= 720 || w >= 1280 ? .bt709 : .bt601)
    }
}
