import Foundation
import Metal

// MARK: - 解码网络（GPU）
//
// 极坐标图（2 × 24 × 192：归一过的蓝色程度 + 半径）→ 每个点的 D 软正负（24 × 192）。
// 两种结构，权重的 cpc1.json 里写着是哪种：
//   · 老的（version 1）：七层 3×3 空洞卷积 + ReLU，最后 1×1 + tanh；约 3.2 万个参数、一帧约 1.5 亿次乘加。
//   · 残差网络（version 2，kind = resnet）：stem 一层，再 N 个残差块（x = relu(x + c2(relu(c1(x))))），最后 1×1 + tanh。
//     训练时的 BatchNorm 已经折进卷积，这里只有卷积、加法、ReLU。res16x64：33 层、约 118 万参数、一帧约 54 亿次乘加。
//     目标是「理想几何」：网络自己把找框的偏差、斜着拍的透视纠正过来（pairing/py/render.py 的 target）。
// 权重：cpc1.bin（float32 小端，按层 [weight(cout, cin, 3, 3), bias(cout)]，最后 head），层的形状、角色在 cpc1.json。
// 在 Metal 上逐层跑（PairShaders.metal 的 pair_conv8 / pair_conv / pair_head）；没有 Metal 时退回 CPU（同一套算法，慢很多）。

final class PairNet {
    struct Layer: Decodable { let cin: Int; let cout: Int; let dr: Int; let da: Int; let offset: Int; let role: String? }
    private struct Meta: Decodable {
        struct Head: Decodable { let cin: Int; let offset: Int }
        let input: [Int]; let layers: [Layer]; let head: Head; let floats: Int
    }
    private struct ConvParams { var cin: UInt32; var cout: UInt32; var h: UInt32; var w: UInt32; var dr: Int32; var da: Int32; var woff: UInt32; var boff: UInt32; var res: UInt32 }

    let layers: [Layer]
    let h: Int, w: Int
    private let headCin: Int, headOff: Int
    private let weights: [Float]
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let conv: MTLComputePipelineState?
    private let conv8: MTLComputePipelineState?
    private let head: MTLComputePipelineState?
    private let wbuf: MTLBuffer?
    private let bufs: [MTLBuffer]                          // 三块轮换：当前、残差块的入口（skip）、输出
    private let outBuf: MTLBuffer?
    private(set) var usesGPU = false
    /// 最近一次推理用了多少毫秒；平均（指数平滑）
    private(set) var lastMs: Double = 0
    private(set) var avgMs: Double = 0

    /// 每次推理的乘加数（只算卷积）
    var macs: Int { layers.reduce(0) { $0 + $1.cin * $1.cout * 9 } * h * w + headCin * h * w }

    init?(bundle: Bundle = .main) {
        guard let mu = bundle.url(forResource: "cpc1", withExtension: "json"),
              let bu = bundle.url(forResource: "cpc1", withExtension: "bin"),
              let md = try? Data(contentsOf: mu), let meta = try? JSONDecoder().decode(Meta.self, from: md),
              let bd = try? Data(contentsOf: bu), bd.count == meta.floats * 4 else { return nil }
        layers = meta.layers; h = meta.input[1]; w = meta.input[2]
        headCin = meta.head.cin; headOff = meta.head.offset
        weights = bd.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let maxC = max(meta.input[0], layers.map(\.cout).max() ?? 1)
        let dev = MTLCreateSystemDefaultDevice()
        let lib = dev?.makeDefaultLibrary()
        device = dev
        queue = dev?.makeCommandQueue()
        conv = lib?.makeFunction(name: "pair_conv").flatMap { try? dev?.makeComputePipelineState(function: $0) }
        conv8 = lib?.makeFunction(name: "pair_conv8").flatMap { try? dev?.makeComputePipelineState(function: $0) }
        head = lib?.makeFunction(name: "pair_head").flatMap { try? dev?.makeComputePipelineState(function: $0) }
        wbuf = weights.withUnsafeBytes { dev?.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
        let plane = meta.input[1] * meta.input[2]                      // 闭包里不能碰 self（init 还没完）
        bufs = (0..<3).compactMap { _ in dev?.makeBuffer(length: maxC * plane * 4, options: .storageModeShared) }
        outBuf = dev?.makeBuffer(length: h * w * 4, options: .storageModeShared)
        usesGPU = queue != nil && conv != nil && conv8 != nil && head != nil && wbuf != nil && bufs.count == 3 && outBuf != nil
    }

    /// input：2 × h × w → h × w（-1…1）
    func run(_ input: [Float]) -> [Float] {
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            lastMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            avgMs = avgMs == 0 ? lastMs : avgMs * 0.9 + lastMs * 0.1
        }
        if usesGPU, let r = runGPU(input) { return r }
        return runCPU(input)
    }

    /// 每一层的输入、输出、残差落在哪块缓冲（0–2）上：res_a 记下入口当 skip；res_b 输出到既不是当前也不是 skip 的那块，再加上 skip
    private func plan() -> [(src: Int, dst: Int, skip: Int?)] {
        var cur = 0, skip = 0, out: [(Int, Int, Int?)] = []
        for l in layers {
            switch l.role {
            case "res_a":
                skip = cur
                let d = [0, 1, 2].first { $0 != cur }!
                out.append((cur, d, nil)); cur = d
            case "res_b":
                let d = [0, 1, 2].first { $0 != cur && $0 != skip }!
                out.append((cur, d, skip)); cur = d
            default:
                let d = [0, 1, 2].first { $0 != cur }!
                out.append((cur, d, nil)); cur = d
            }
        }
        return out
    }

    private func runGPU(_ input: [Float]) -> [Float]? {
        guard let queue, let conv, let conv8, let head, let wbuf, let outBuf, bufs.count == 3,
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        input.withUnsafeBytes { src in bufs[0].contents().copyMemory(from: src.baseAddress!, byteCount: src.count) }
        var last = 0
        for (l, s) in zip(layers, plan()) {
            var p = ConvParams(cin: UInt32(l.cin), cout: UInt32(l.cout), h: UInt32(h), w: UInt32(w), dr: Int32(l.dr), da: Int32(l.da),
                               woff: UInt32(l.offset), boff: UInt32(l.offset + l.cout * l.cin * 9), res: s.skip == nil ? 0 : 1)
            let fast = l.cout % 8 == 0
            enc.setComputePipelineState(fast ? conv8 : conv)
            enc.setBuffer(bufs[s.src], offset: 0, index: 0)
            enc.setBuffer(bufs[s.dst], offset: 0, index: 1)
            enc.setBuffer(wbuf, offset: 0, index: 2)
            enc.setBytes(&p, length: MemoryLayout<ConvParams>.stride, index: 3)
            enc.setBuffer(bufs[s.skip ?? s.src], offset: 0, index: 4)         // 不加残差时不读，随便给一块
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: fast ? l.cout / 8 : l.cout), threadsPerThreadgroup: MTLSize(width: 32, height: 4, depth: 1))
            last = s.dst
        }
        var hp = ConvParams(cin: UInt32(headCin), cout: 1, h: UInt32(h), w: UInt32(w), dr: 0, da: 0, woff: UInt32(headOff), boff: UInt32(headOff + headCin), res: 0)
        enc.setComputePipelineState(head)
        enc.setBuffer(bufs[last], offset: 0, index: 0)
        enc.setBuffer(outBuf, offset: 0, index: 1)
        enc.setBuffer(wbuf, offset: 0, index: 2)
        enc.setBytes(&hp, length: MemoryLayout<ConvParams>.stride, index: 3)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 4, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }
        let p = outBuf.contents().bindMemory(to: Float.self, capacity: h * w)
        return Array(UnsafeBufferPointer(start: p, count: h * w))
    }

    /// CPU 参考实现（和着色器同一套算法）
    func runCPU(_ input: [Float]) -> [Float] {
        let h = self.h, w = self.w, weights = self.weights
        var cur = input, skip: [Float] = []
        func convLayer(_ l: Layer, _ xin: [Float], _ res: [Float]?) -> [Float] {
            var y = [Float](repeating: 0, count: l.cout * h * w)
            let boff = l.offset + l.cout * l.cin * 9
            y.withUnsafeMutableBufferPointer { ybuf in
            let yout = ybuf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: l.cout) { co in
                var plane = [Float](repeating: weights[boff + co], count: h * w)
                for ci in 0..<l.cin {
                    for ky in 0..<3 {
                        for kx in 0..<3 {
                            let wv = weights[l.offset + ((co * l.cin + ci) * 3 + ky) * 3 + kx]
                            let oy = (ky - 1) * l.dr, ox = (kx - 1) * l.da
                            for yy in 0..<h {
                                let sy = yy + oy
                                if sy < 0 || sy >= h { continue }
                                let srow = (ci * h + sy) * w
                                for xx in 0..<w {
                                    var sx = (xx + ox) % w
                                    if sx < 0 { sx += w }
                                    plane[yy * w + xx] += wv * xin[srow + sx]
                                }
                            }
                        }
                    }
                }
                let base = co * h * w
                for i in 0..<(h * w) { yout[base + i] = max(plane[i] + (res?[base + i] ?? 0), 0) }
            }
            }
            return y
        }
        for l in layers {
            switch l.role {
            case "res_a": skip = cur; cur = convLayer(l, cur, nil)
            case "res_b": cur = convLayer(l, cur, skip)
            default: cur = convLayer(l, cur, nil)
            }
        }
        var out = [Float](repeating: weights[headOff + headCin], count: h * w)
        for ci in 0..<headCin {
            let wv = weights[headOff + ci]
            for i in 0..<(h * w) { out[i] += wv * cur[ci * h * w + i] }
        }
        return out.map { tanh($0) }
    }
}
