import Foundation

/// 双层的杜比视界（7 档，UHD 蓝光）把第二层真正用上。
///
/// 基础层是一份 10 位的 HDR10，增强层是四分之一大小的残差。照 RPU 里的曲线把基础层映射过去，再加上残差，就是母版那一份 12 位的画面。
/// 苹果的解码器只认单层，所以在手机上两层各自解开、合成一幅（FusionHardware：VideoToolbox + 显卡），再编成单层的 8.1 交给播放器；
/// 逐场景的亮度那些（RPU 里的 L1、L2…）一帧一帧原样带着走。只带元数据的增强层（MEL）没有残差，换封装就无损，用不着这一套。
///
/// 算法照公开的规范：ETSI GS CCM 001 V1.1.1 的 5.4 节和附录 B。
///
/// 这里是一帧怎么合：映射、反量化都先算成表，显卡照着查（EngineFusion.metal）
struct FusionRecipe: Equatable, Sendable {
    /// 基础层的值有几种；放大了的增强层会冒过 1023，多留一倍
    static let codes = 1024, reach = 2048
    /// parts 里的这个数 = 查 curves
    static let table: UInt8 = 255
    /// 一段多元回归（MMR）几个系数：常数项，一次到三次的各 7 个
    static let terms = 22

    /// 系数的小数部分几位
    let fraction: Int
    /// 三个分量各 1024 个：基础层的值 → 映射出来的 16 位的值
    private(set) var curves: [UInt16] = []
    /// 三个分量各 1024 个：这个值归第几段 MMR
    private(set) var parts: [UInt8] = []
    /// 三个分量各有哪几段 MMR（三个分量一起算出一个）。没写到的次数，系数是 0
    private(set) var mixes: [[[Int]]] = []
    /// 算 MMR 时三个分量各收在哪个范围里
    private(set) var bounds: [ClosedRange<Int>] = []
    /// 三个分量各 2048 个：增强层的值 → 残差（16 位里的，有正有负）
    private(set) var residual: [Int32] = []

    /// 只会合 UHD 蓝光那一种：10 位 + 10 位 → 12 位，增强层四分之一大小
    init?(_ r: RemuxRPU, _ m: RemuxRPU.Mapping) {
        let isFixed = r.coefficientType == 0, bits = isFixed ? r.log2Denominator : 23
        guard r.baseDepth == 2, r.enhancementDepth & 0xFF == 2, r.vdrDepth == 4, r.spatialResampling == 0, (15...32).contains(bits),
              m.curves.count == 3, m.curves.allSatisfy({ $0.pivots.count == $0.pieces.count + 1 && !$0.pieces.isEmpty }),
              m.curves[0].pieces.allSatisfy({ $0.kind == 0 }) else { return nil }
        fraction = bits
        func fixed(_ c: RemuxRPU.Coefficient) -> Int {
            if isFixed { return c.i << bits &+ c.f }
            let x = Double(Float(bitPattern: UInt32(truncatingIfNeeded: c.f)))
            return x.isFinite ? Int((min(max(x, -1e6), 1e6) * Double(1 << bits)).rounded()) : 0
        }

        for curve in m.curves {
            // 文件里写的是和前一个差多少
            var at = 0
            let pivots = curve.pivots.map { d -> Int in at += d; return min(at, Self.codes - 1) }
            let low = pivots[0], high = max(low, pivots[pivots.count - 1])
            bounds.append(low...high)
            var own: [[Int]] = [], kinds: [(poly: [Int]?, part: UInt8)] = []
            for p in curve.pieces {
                if p.kind == 0 { kinds.append((p.c.map(fixed), Self.table)); continue }
                let c = [fixed(p.constant)] + p.c.map(fixed)
                kinds.append((nil, UInt8(own.count)))
                own.append(c + [Int](repeating: 0, count: max(0, Self.terms - c.count)))
            }
            mixes.append(own)
            var i = 0
            for s in 0..<Self.codes {
                while i + 1 < kinds.count, s >= pivots[i + 1] { i += 1 }
                parts.append(kinds[i].part)
                curves.append(kinds[i].poly.map { Self.predict(min(max(s, low), high), $0, bits) } ?? 0)
            }
        }

        for i in 0..<3 {
            guard r.disableResidual == 0, m.residual.count == 3 else { residual += [Int32](repeating: 0, count: Self.reach); continue }
            let q = m.residual[i], slope = fixed(q.slope), dead = fixed(q.threshold) &* 2, most = max(0, fixed(q.max) &* 2)
            for e in 0..<Self.reach {
                let d = e - q.offset, sign = d.signum()
                let v = (2 * d - sign) &* slope &+ sign &* dead
                residual.append(Int32(clamping: min(max(v, -most), most) >> (bits - 15)))
            }
        }
    }

    /// 多项式：值在 16 位里
    private static func predict(_ s: Int, _ c: [Int], _ bits: Int) -> UInt16 {
        var v = 0, power = 1, shift = 20
        for k in c.prefix(3) {
            v = v &+ k &* (power << shift)
            power *= s
            shift -= 10
        }
        return UInt16(min(0xFFFF, max(0, v) >> (4 + bits)))
    }
}

/// 配方摊平了给显卡的几张表（EngineFusion.metal 照着读）
struct FusionTables: Sendable {
    let curves: [UInt16], parts: [UInt8], residual: [Int32]
    /// 两个色度各八段、每段 22 个系数；三个分量各收在哪个范围里
    private(set) var mixes = [Float](repeating: 0, count: 2 * 8 * FusionRecipe.terms), bounds: [Float] = []

    /// 没有配方的：原样
    init(_ r: FusionRecipe?) {
        guard let r else {
            curves = (0..<3).flatMap { _ in (0..<FusionRecipe.codes).map { UInt16($0 << 6) } }
            parts = [UInt8](repeating: FusionRecipe.table, count: 3 * FusionRecipe.codes)
            residual = [Int32](repeating: 0, count: 3 * FusionRecipe.reach)
            bounds = [0, 1023, 0, 1023, 0, 1023]
            return
        }
        (curves, parts, residual) = (r.curves, r.parts, r.residual)
        for i in 0..<2 {
            for (j, m) in r.mixes[i + 1].prefix(8).enumerated() {
                for (k, c) in m.prefix(FusionRecipe.terms).enumerated() { mixes[(i * 8 + j) * FusionRecipe.terms + k] = Float(Double(c) / Double(1 << r.fraction)) }
            }
        }
        bounds = r.bounds.flatMap { [Float($0.lowerBound), Float($0.upperBound)] }
    }
}

/// 一层的一帧：要解的那几片（每片前面四个字节的长度），和跟着它来的参数集
struct FusionUnit {
    private(set) var data: [UInt8] = []
    private(set) var sets: [RemuxParameterSet] = []
    /// 头一片是哪一种，-1 = 一片都没有
    private(set) var type = -1
    /// 序列到此为止：后面那个关键帧像片头一样从头来
    private(set) var isLast = false

    /// 能从它解起
    var isKey: Bool { (16...23).contains(type) }
    /// 排在关键帧后面、却要参考它前面那些帧的（RASL）：从那个关键帧解起时解不出来
    var isOrphan: Bool { type == 8 || type == 9 }

    mutating func add(_ nal: RemuxBytes) {
        let t = (nal[0] >> 1) & 0x3F
        guard (nal[0] & 1) << 5 | nal[1] >> 3 == 0 else { return }
        if t < 32 {
            if type < 0 { type = t }
            for shift in [24, 16, 8, 0] { data.append(UInt8(truncatingIfNeeded: nal.count >> shift)) }
            data += nal.array
        } else if t <= 34 {
            sets.append(RemuxParameterSet(type: t, data: nal))
        } else if t == 36 || t == 37 {
            isLast = true
        }
    }
}

/// 两层合成跟不跟得上、断没断。放映的那边看着它：不行了就换成只换封装的那种，从同一个地方接着放
final class FusionWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var rate = 0.0, late = 0, reason: String?
    private var callback: (@Sendable (String) -> Void)?

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// 最近合得比放快几倍
    var speed: Double { sync { rate } }
    /// 合不下去了是为什么
    var failure: String? { sync { reason } }

    /// 合不下去了叫一声，只叫一次
    func onFail(_ f: @escaping @Sendable (String) -> Void) {
        if let r = sync({ () -> String? in callback = f; return reason }) { f(r) }
    }

    /// 合好了一段：多长、花了多久。连着三段都比放得慢，后面只会越落越远
    func note(length: Double, spent: Double) {
        let isLate = sync { () -> Bool in
            let r = length / max(0.001, spent)
            rate = rate == 0 ? r : rate * 0.5 + r * 0.5
            late = r < 1.05 ? late + 1 : 0
            return late >= 3
        }
        if isLate { fail("slow") }
    }

    func fail(_ why: String) {
        let f = sync { () -> (@Sendable (String) -> Void)? in
            guard reason == nil else { return nil }
            reason = why
            return callback
        }
        f?(why)
    }
}

#if canImport(CuvenVx)
/// 做合成的机器要知道的
struct FusionSetup {
    var width: Int, height: Int
    /// 两层开头的参数集
    var base: [RemuxParameterSet], extra: [RemuxParameterSet]
    /// 合好的交给它
    var encoder: EngineEncoder
}

/// 合成要机器做的：两层各自解出来、合成一幅、交给编码器。真机上是 VideoToolbox 和显卡（FusionHardware），Linux 上测的时候换成软的。
/// 一帧一个编号（id），两层的一起交、一起合
protocol FusionStage: AnyObject {
    /// 换个地方从头解：手上的都不要了，下一帧是关键帧
    func reset()
    /// 按解码的先后交一帧去解。extra：增强层，这一帧没有的是 nil
    func decode(_ id: Int, _ base: FusionUnit, _ extra: FusionUnit?) throws
    /// 这一帧两层都解好了：合成一幅，交给编码器。没有配方的只有基础层，原样。基础层没解出来的回 false
    func compose(_ id: Int, _ recipe: FusionRecipe?, at t: Int64, key: Bool) throws -> Bool
    /// 只是给别的帧参考的，画面不要了
    func drop(_ id: Int) throws
}

/// 码流按解码的先后进来，拆成两层交去解；按显示的先后合成、出去
final class EngineFusion {
    /// 拿什么合；没有的话，双层的照旧只换封装（8.1）
    #if canImport(VideoToolbox)
    static var stage: ((FusionSetup) throws -> FusionStage)? = { try FusionHardware($0) }
    #else
    static var stage: ((FusionSetup) throws -> FusionStage)?
    #endif

    /// 解码器让系统收走了（切到了后台）：得从关键帧重新来
    struct Lost: Error {}
    /// 不是合得了的那一种
    struct Unfit: Error {}
    /// 这台设备跟不上
    struct Slow: Error {}

    /// 至少要比放快这么多倍才合。测试里不管快慢
    static var least = 1.25

    /// 等着出的一幅
    struct Shot {
        let id: Int
        var t: Int64
        fileprivate var recipe: FusionRecipe?
        /// 原来那份，还没改写成 8.1
        var rpu: [UInt8]?
    }

    /// 除了重排要的，多压几帧再出：两个解码器、显卡、编码器才能同时忙
    static let ahead = 4

    private let stage: FusionStage
    /// 原来的画面轨：NAL 怎么切、增强层在哪儿
    private let video: RemuxIndex.Video
    private var shots: [Shot] = []
    private var count = 0
    /// 找到能解起的那一帧了；还在它后面那几帧里；增强层接得上
    private var isOpen = false, isEntering = false, isPaired = false
    /// 相邻几帧的 RPU 常常一样：算过的记着
    private var memo: (rpu: [UInt8], recipe: FusionRecipe)?
    private var mapping: RemuxRPU.Mapping?

    init(_ stage: FusionStage, _ video: RemuxIndex.Video) {
        self.stage = stage
        self.video = video
    }

    func reset() {
        stage.reset()
        shots = []
        (isOpen, isEntering, isPaired) = (false, false, false)
    }

    func push(_ f: RemuxLayerSync.Frame) throws {
        var base = FusionUnit(), extra = FusionUnit(), rpu = f.rpu
        for nal in RemuxNal.units(RemuxBytes(f.data), video.nalLength, annexB: video.annexB) where nal.count > 2 {
            switch (nal[0] >> 1) & 0x3F {
            case 62: if rpu == nil { rpu = nal.array }
            // 单轨的：增强层的每个 NAL 外面包着两个字节
            case 63: extra.add(nal.from(2))
            default: base.add(nal)
            }
        }
        if let layer = video.layer, let d = f.layer {
            for nal in RemuxNal.units(RemuxBytes(d), layer.nalLength, annexB: layer.annexB) where nal.count > 2 { extra.add(nal) }
        }
        guard base.type >= 0 else { return }
        if base.isKey {
            isEntering = !isOpen || base.type <= 18
            isOpen = true
        }
        guard isOpen, !(isEntering && base.isOrphan) else { return }
        // 增强层断了一帧的，后面参考它的都不对：等它的下一个关键帧
        isPaired = extra.isKey || isPaired && extra.type >= 0
        let recipe = try recipe(rpu)
        count += 1
        try stage.decode(count, base, isPaired ? extra : nil)
        let t = Int64(f.time), i = shots.firstIndex { $0.t > t } ?? shots.count
        shots.insert(Shot(id: count, t: t, recipe: recipe, rpu: rpu ?? memo?.rpu), at: i)
        if base.isLast { isOpen = false }
    }

    /// 按显示的先后，该出的下一幅；还得再送几帧进来的是 nil。final：后面没有了
    func next(final: Bool) -> Shot? {
        guard !shots.isEmpty, final || shots.count > max(0, video.reorder) + Self.ahead else { return nil }
        return shots.removeFirst()
    }

    func compose(_ s: Shot, at t: Int64, key: Bool) throws -> Bool { try stage.compose(s.id, s.recipe, at: t, key: key) }
    func drop(_ s: Shot) throws { try stage.drop(s.id) }

    /// 少了 RPU 的、读不通的，照上一帧的合
    private func recipe(_ rpu: [UInt8]?) throws -> FusionRecipe? {
        guard let rpu, rpu != memo?.rpu, let r = try? RemuxRPU(nal: RemuxBytes(rpu)) else { return memo?.recipe }
        if let m = r.mapping { mapping = m }
        guard let mapping else { return nil }
        guard let x = FusionRecipe(r, mapping) else { throw Unfit() }
        memo = (rpu, x)
        return x
    }

    // MARK: 合不合得了

    /// 开头那一帧里两层的参数集。增强层的：单轨的包在这一帧里，双轨的在它自己那条流的配置盒里、它的头几帧里。
    /// 不是四分之一大小、10 位的，合不了：回 nil
    static func sets(_ v: RemuxIndex.Video, first: RemuxBytes, layer: (extra: Data, frames: [RemuxBytes])?) -> (base: [RemuxParameterSet], extra: [RemuxParameterSet])? {
        var extra = FusionUnit()
        for nal in RemuxNal.units(first, v.nalLength, annexB: v.annexB) where nal.count > 4 && (nal[0] >> 1) & 0x3F == 63 { extra.add(nal.from(2)) }
        var found = extra.sets
        if let l = v.layer, let layer {
            for f in layer.frames where !isWhole(found) {
                var u = FusionUnit()
                for nal in RemuxNal.units(f, l.nalLength, annexB: l.annexB) where nal.count > 4 { u.add(nal) }
                found = u.sets
            }
            if !isWhole(found) { found = RemuxHEVC.Config(RemuxBytes(layer.extra))?.sets ?? [] }
        }
        guard isWhole(found), let base = RemuxHEVC.Config(RemuxBytes(v.config))?.sets, isWhole(base),
              let big = base.first(where: { $0.type == 33 }).flatMap({ try? RemuxHEVC.sps($0.data) }), let small = found.first(where: { $0.type == 33 }).flatMap({ try? RemuxHEVC.sps($0.data) }),
              big.lumaDepth == 10, small.lumaDepth == 10, big.chroma == 1, small.chroma == 1, small.width * 2 == big.width, small.height * 2 == big.height else { return nil }
        return (base, found)
    }

    private static func isWhole(_ s: [RemuxParameterSet]) -> Bool { [32, 33, 34].allSatisfy { t in s.contains { $0.type == t } } }
}
#endif
