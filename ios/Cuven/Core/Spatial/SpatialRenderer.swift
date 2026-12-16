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

/// 计算着色器的参数（和 SpatialScene.metal 的 SSPrep 一一对应）
struct SSPrep {
    var norm: SIMD4<Float>
    var bg: SIMD4<Float>
    var range: SIMD4<Float>
    var toR: SIMD4<Float>
    var toG: SIMD4<Float>
    var toB: SIMD4<Float>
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
        case window, preparing, spatial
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
    let minH: any MTLComputePipelineState
    let minV: any MTLComputePipelineState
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
    private var scenes: [UInt: any MTLRenderPipelineState] = [:]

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
        guard let k0 = kernel("ss_depth_norm"), let k1 = kernel("ss_min_h"), let k2 = kernel("ss_min_v"),
              let k3 = kernel("ss_range_down"), let k4 = kernel("ss_range_h"), let k5 = kernel("ss_range_v"),
              let k6 = kernel("ss_glow_build"), let k7 = kernel("ss_box_h"), let k8 = kernel("ss_box_v"),
              let k9 = kernel("ss_upsample"), let k10 = kernel("ss_bg_seed"), let k11 = kernel("ss_pull"),
              let k12 = kernel("ss_push") else { return nil }
        device = dev
        queue = q
        cache = c
        library = lib
        depthNorm = k0; minH = k1; minV = k2; rangeDown = k3; rangeH = k4; rangeV = k5; glowBuild = k6
        boxH = k7; boxV = k8; upsample = k9; bgSeed = k10; pull = k11; push = k12
        q.label = "cuven.spatial"
    }

    /// 逐像素画空间场景的管线（按层的像素格式建一次）
    func scene(_ format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        lock.lock()
        defer { lock.unlock() }
        if let p = scenes[format.rawValue] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "ss_quad")
        d.fragmentFunction = library.makeFunction(name: "ss_scene")
        d.colorAttachments[0].pixelFormat = format
        guard let p = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        scenes[format.rawValue] = p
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
        /// 画面缩成的一小张（框外柔光）
        let glow: any MTLTexture
        let cut: Bool
    }

    private struct Slot {
        let low: any MTLTexture
        let depth: any MTLTexture
        let back: any MTLTexture
        let color: any MTLTexture
        let range: any MTLTexture
        let glow: any MTLTexture
    }

    private let gpu: SpatialGPU
    private let queue = DispatchQueue(label: "us.cuven.spatial.depth", qos: .userInitiated)
    private var request: VNCoreMLRequest?
    private var slots: [Slot] = []
    private var ring = 0
    private var raw: (any MTLTexture)?
    private var rawFormat: MTLPixelFormat = .invalid
    private var tmpA: (any MTLTexture)?
    private var tmpB: (any MTLTexture)?
    private var rangeA: (any MTLTexture)?
    private var rangeB: (any MTLTexture)?
    private var seed: (any MTLTexture)?
    private var pulled: [any MTLTexture] = []
    private var filled: [any MTLTexture] = []
    private var width = 0
    private var height = 0
    private var glowAspect: CGFloat = 0
    private var lo: Float = 0
    private var hi: Float = 1
    private var haveRange = false
    private var thumb: [Float] = []
    private var previous: (any MTLTexture)?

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
                done("深度模型载入失败：先用窗户效果")
            }
        }
    }

    /// 拖过进度条、换了片源：时间上的平滑从头来
    func reset() {
        queue.async {
            self.haveRange = false
            self.thumb = []
            self.previous = nil
        }
    }

    func run(_ frame: CVPixelBuffer, pts: Double, color: SSColor, done: @escaping @Sendable (Result?) -> Void) {
        queue.async { self.work(frame, pts: pts, color: color, done: done) }
    }

    private func work(_ frame: CVPixelBuffer, pts: Double, color: SSColor, done: @escaping @Sendable (Result?) -> Void) {
        guard let request else { done(nil); return }
        do {
            try VNImageRequestHandler(cvPixelBuffer: frame, options: [:]).perform([request])
        } catch {
            done(nil)
            return
        }
        let aspect = CGFloat(CVPixelBufferGetHeight(frame)) / CGFloat(max(1, CVPixelBufferGetWidth(frame)))
        guard let out = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer,
              let stats = upload(out, aspect: aspect) else { done(nil); return }

        // 切镜头：小图（16 × 12 格的平均深度）差得多
        var cut = !haveRange || previous == nil
        if !cut, thumb.count == stats.thumb.count, !thumb.isEmpty {
            var diff: Float = 0
            for i in 0..<thumb.count { diff += abs(thumb[i] - stats.thumb[i]) }
            cut = diff / Float(thumb.count) > 0.16
        }
        thumb = stats.thumb
        if cut {
            lo = stats.lo
            hi = stats.hi
            haveRange = true
        } else {
            lo += (stats.lo - lo) * 0.3
            hi += (stats.hi - hi) * 0.3
        }
        let span = max(hi - lo, 1e-4)

        guard !slots.isEmpty, let raw, let tmpA, let tmpB, let rangeA, let rangeB, let seed, !pulled.isEmpty,
              let planes = gpu.planes(of: frame, tenBit: color.tenBit),
              let cb = gpu.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { done(nil); return }
        let slot = slots[ring]
        ring = (ring + 1) % slots.count
        let W = width
        let H = height
        var prep = SSPrep(norm: SIMD4(lo, 1 / span, cut ? 0 : 0.5, 0.04),
                          bg: SIMD4(0.025, 0.07, 0, 0),
                          range: color.range, toR: color.toR, toG: color.toG, toB: color.toB)
        let prepSize = MemoryLayout<SSPrep>.stride

        // 1. 拉到 0…1，和上一张混一点
        enc.setTexture(raw, index: 0)
        enc.setTexture(previous ?? raw, index: 1)
        enc.setTexture(slot.low, index: 2)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.depthNorm, W, H)

        // 2. 背景深度：周围最远的（半径约画面宽的 1/40），再抹平
        var reach = Int32(max(4, W / 40))
        enc.setTexture(slot.low, index: 0)
        enc.setTexture(tmpA, index: 1)
        enc.setBytes(&reach, length: 4, index: 0)
        gpu.dispatch(enc, gpu.minH, W, H)
        enc.setTexture(tmpA, index: 0)
        enc.setTexture(tmpB, index: 1)
        enc.setBytes(&reach, length: 4, index: 0)
        gpu.dispatch(enc, gpu.minV, W, H)
        var smooth: Int32 = 3
        enc.setTexture(tmpB, index: 0)
        enc.setTexture(tmpA, index: 1)
        enc.setBytes(&smooth, length: 4, index: 0)
        gpu.dispatch(enc, gpu.boxH, W, H)
        enc.setTexture(tmpA, index: 0)
        enc.setTexture(slot.low, index: 1)
        enc.setTexture(slot.back, index: 2)
        enc.setBytes(&smooth, length: 4, index: 0)
        gpu.dispatch(enc, gpu.boxV, W, H)

        // 3. 附近最近、最远的深度（1/4 分辨率，半径盖住最大的视差）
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

        // 4. 深度按画面亮度联合双边上采样到 2 倍
        enc.setTexture(slot.low, index: 0)
        enc.setTexture(planes.y, index: 1)
        enc.setTexture(slot.depth, index: 2)
        gpu.dispatch(enc, gpu.upsample, slot.depth.width, slot.depth.height)

        // 5. 框外柔光用的小图
        enc.setTexture(planes.y, index: 0)
        enc.setTexture(planes.c, index: 1)
        enc.setTexture(slot.glow, index: 2)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.glowBuild, slot.glow.width, slot.glow.height)

        // 6. 背景颜色（2 倍）：前景那些地方挖掉
        enc.setTexture(planes.y, index: 0)
        enc.setTexture(planes.c, index: 1)
        enc.setTexture(slot.depth, index: 2)
        enc.setTexture(slot.back, index: 3)
        enc.setTexture(seed, index: 4)
        enc.setBytes(&prep, length: prepSize, index: 0)
        gpu.dispatch(enc, gpu.bgSeed, seed.width, seed.height)

        // 7. 推拉补洞：一层层收到 1 × 1，再一层层放回来，挖掉的地方从粗一层补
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
            let out = l == 0 ? slot.color : filled[l - 1]
            enc.setTexture(coarse, index: 0)
            enc.setTexture(fineLevel, index: 1)
            enc.setTexture(out, index: 2)
            gpu.dispatch(enc, gpu.push, out.width, out.height)
            coarse = out
        }
        enc.endEncoding()

        previous = slot.low
        let result = Result(pts: pts, depth: slot.depth, back: slot.back, color: slot.color, range: slot.range, glow: slot.glow, cut: cut)
        let holders = planes.holders
        cb.addCompletedHandler { b in
            // 片源帧和它的纹理撑到 GPU 用完
            _ = holders
            _ = frame
            done(b.status == .completed ? result : nil)
        }
        cb.commit()
    }

    /// 模型的输出（518 × 392 的半精度 / 单精度）传进 GPU，顺手抽样算 2%、98% 分位和 16 × 12 的小图
    private func upload(_ pb: CVPixelBuffer, aspect: CGFloat) -> (lo: Float, hi: Float, thumb: [Float])? {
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
        for y in stride(from: 0, to: h, by: 2) {
            let row = base + y * bpr
            let ty = min(rows - 1, y * rows / h)
            for x in stride(from: 0, to: w, by: 2) {
                let v = half ? Float(row.load(fromByteOffset: x * 2, as: Float16.self)) : row.load(fromByteOffset: x * 4, as: Float.self)
                guard v.isFinite else { continue }
                values.append(v)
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
        return (p2, p98, small)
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
        tmpB = gpu.texture(.r16Float, w, h)
        rangeA = gpu.texture(.rg16Float, rw, rh)
        rangeB = gpu.texture(.rg16Float, rw, rh)
        seed = gpu.texture(.rgba16Float, hw, hh)
        slots = (0..<4).compactMap { _ in
            guard let l = gpu.texture(.r16Float, w, h), let d = gpu.texture(.r16Float, hw, hh),
                  let b = gpu.texture(.r16Float, w, h), let c = gpu.texture(.rgba16Float, hw, hh),
                  let r = gpu.texture(.rg16Float, rw, rh), let g = gpu.texture(.rgba16Float, gw, gh) else { return nil }
            return Slot(low: l, depth: d, back: b, color: c, range: r, glow: g)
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
        ring = 0
        previous = nil
        haveRange = false
        thumb = []
        return raw != nil && tmpA != nil && tmpB != nil && rangeA != nil && rangeB != nil && seed != nil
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

    private(set) var phase: Phase = .loading {
        didSet { if phase != oldValue { onPhase?(phase) } }
    }
    var onPhase: ((Phase) -> Void)?

    private let layer: CAMetalLayer
    private let gpu: SpatialGPU
    private let depth: SpatialDepth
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
    private var flat: (any MTLTexture)?
    private var reportStart: CFTimeInterval = 0
    private var reportDepths = 0
    private var reportDraws = 0

    private struct Frame {
        let pts: Double
        let buffer: CVPixelBuffer
    }

    init?(layer: CAMetalLayer, model: URL) {
        guard let gpu = SpatialGPU.shared else { return nil }
        self.gpu = gpu
        self.layer = layer
        depth = SpatialDepth(gpu: gpu)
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
            phase = .failed("杜比视界片源：先用窗户效果")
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
    func tick(host: CFTimeInterval, dt: CFTimeInterval, head: CGPoint, closeness: CGFloat, amount: CGFloat, debug: Bool,
              bounds: CGRect, scale: CGFloat) {
        guard modelReady, let output else { return }
        if case .failed = phase { return }
        let now = CACurrentMediaTime()
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .critical {
            phase = .failed("设备太热：先用窗户效果")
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
            phase = .failed("拿不到画面：先用窗户效果")
            return
        }
        submit(now: now, throttled: thermal == .serious)
        guard index != nil, let shown = frames.first else { return }
        let r = depthFor(shown.pts)
        let want: Float = r == nil ? 0 : 1
        depthMix += (want - depthMix) * Float(1 - exp(-max(0, dt) / 0.18))
        if phase != .live {
            guard r != nil else {
                if phase == .waiting, now - since > 15 { phase = .failed("深度估计跟不上：先用窗户效果") }
                return
            }
            phase = .live
        }
        if draw(shown, depth: r, head: head, closeness: closeness, amount: amount, debug: debug, bounds: bounds, scale: scale) {
            reportDraws += 1
        }
        report(now)
    }

    /// 平时只往前取（预取）；刚接上、刚拖过进度条时先把眼前这一张也取上，马上有东西画
    private func fetch(_ out: AVPlayerItemVideoOutput, at t: Double) {
        let targets = frames.isEmpty ? [t, t + lookahead] : [t + lookahead]
        for when in targets {
            let ct = CMTime(seconds: when, preferredTimescale: 600_000)
            guard out.hasNewPixelBuffer(forItemTime: ct) else { continue }
            var shown = CMTime.invalid
            guard let pb = out.copyPixelBuffer(forItemTime: ct, itemTimeForDisplay: &shown) else { continue }
            let pts = shown.isValid && shown.seconds.isFinite ? shown.seconds : when
            guard pts > lastFetched + 0.0005 else { continue }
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
            if videoSize.width < 2 || videoSize.height < 2 {
                videoSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            }
        }
        if frames.count > 8 { frames.removeFirst(frames.count - 8) }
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

    /// 深度这边闲着：把取到的最新一帧（离显示还有一段时间的那张）交过去
    private func submit(now: CFTimeInterval, throttled: Bool) {
        guard inflight == 0, let color, let job = frames.last, job.pts > lastSubmitted + 0.0005 else { return }
        if throttled, now - lastSubmitAt < 0.125 { return }
        inflight += 1
        lastSubmitted = job.pts
        lastSubmitAt = now
        let gen = generation
        depth.run(job.buffer, pts: job.pts, color: color) { [weak self] result in
            Task { @MainActor [weak self] in self?.finished(result, generation: gen, started: now) }
        }
    }

    private func finished(_ r: SpatialDepth.Result?, generation gen: Int, started: CFTimeInterval) {
        inflight = max(0, inflight - 1)
        guard gen == generation else { return }
        guard let r else {
            failures += 1
            if failures >= 30 { phase = .failed("深度估计出错：先用窗户效果") }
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
        generation += 1
        lastSubmitted = -.infinity
        lastFetched = -.infinity
        lastItemTime = nil
        depth.reset()
    }

    /// 屏幕所在的深度（0 远 … 1 近）：放在偏远处——背景大致稳在屏幕里，近处的东西反着走、浮在屏幕外面
    static let screenPlane: Float = 0.35

    private func draw(_ f: Frame, depth r: SpatialDepth.Result?, head: CGPoint, closeness: CGFloat, amount: CGFloat, debug: Bool,
                      bounds: CGRect, scale: CGFloat) -> Bool {
        guard let color, let pipeline = gpu.scene(layer.pixelFormat), let planes = gpu.planes(of: f.buffer, tenBit: color.tenBit),
              let flat else { return false }
        let pixels = CGSize(width: max(2, (bounds.width * scale).rounded()), height: max(2, (bounds.height * scale).rounded()))
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != pixels { layer.drawableSize = pixels }
        let video = videoSize.width > 1 && videoSize.height > 1
            ? videoSize : CGSize(width: CVPixelBufferGetWidth(f.buffer), height: CVPixelBufferGetHeight(f.buffer))
        let canvas = CGRect(origin: .zero, size: pixels)
        let fit = AVMakeRect(aspectRatio: video, insideRect: canvas)
        guard fit.width >= 2, fit.height >= 2, let drawable = layer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pixels.width), height: Double(pixels.height), znear: 0, zfar: 1))

        let a = Float(amount)
        let ws = Self.screenPlane
        let close = Float(max(-0.25, min(0.25, closeness)))
        let zoomTerm: Float = 0.35
        // 整体放大：只盖住最远那一层挪一半的量（再远、更大的头部动作露出来的边由柔光接上），比第 1 版少裁一大圈
        let overscan = 1 + 0.5 * a * ws + 0.012
        // 步进：整段（深度 1 → 0）在高分辨率深度上跨几格，就走几步（每次只走「附近最近 … 最远」那一段）
        let depthW = Float(r?.depth.width ?? 64)
        let depthH = Float(r?.depth.height ?? 36)
        let reach = max(abs(Float(head.x)) * depthW, abs(Float(head.y)) * depthH) * a / overscan
        let steps = min(96, ceil(reach) + 4)
        // 片源比屏幕大：4 点取样（一个屏幕像素在片源里的 1/4）
        let minify: Float = CGFloat(planes.y.width) > fit.width * 1.25 ? 1 : 0
        let foot = SIMD2<Float>(Float(0.25 / fit.width) / overscan, Float(0.25 / fit.height) / overscan)
        var d = SSDraw(head: SIMD4(Float(head.x), Float(head.y), close, r == nil ? 0 : depthMix),
                       shape: SIMD4(a, ws, zoomTerm, overscan),
                       march: SIMD4(steps, 5, 0.6, 2.0),
                       view: SIMD4(Float(fit.width), Float(fit.height), Float(14 * scale), debug ? 1 : 0),
                       rect: SIMD4(Float(fit.minX), Float(fit.minY), Float(fit.width), Float(fit.height)),
                       range: color.range, toR: color.toR, toG: color.toG, toB: color.toB,
                       flags: SIMD4(0.18, minify, 1, 0),
                       extra: SIMD4(foot.x, foot.y, 0.55, 5))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&d, length: MemoryLayout<SSDraw>.stride, index: 0)
        enc.setFragmentTexture(planes.y, index: 0)
        enc.setFragmentTexture(planes.c, index: 1)
        enc.setFragmentTexture(r?.depth ?? flat, index: 2)
        enc.setFragmentTexture(r?.back ?? flat, index: 3)
        enc.setFragmentTexture(r?.color ?? flat, index: 4)
        enc.setFragmentTexture(r?.range ?? flat, index: 5)
        enc.setFragmentTexture(r?.glow ?? lastGlow ?? flat, index: 6)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        if let g = r?.glow { lastGlow = g }
        let holders = planes.holders
        let buffer = f.buffer
        cb.addCompletedHandler { _ in
            _ = holders
            _ = buffer
        }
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
        SpatialStatus.shared.detail = String(format: "深度 %.0f 次/秒 · 每次 %.0f 毫秒 · 画面 %.0f 帧/秒", fps, latency * 1000, Double(reportDraws) / span)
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
