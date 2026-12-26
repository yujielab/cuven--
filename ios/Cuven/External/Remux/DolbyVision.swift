import Foundation

/// 杜比视界的配置盒（dvcC / dvvC）和 RPU 改写。
/// 7 档（UHD 蓝光双层）→ 8.1 的改法和 dovi_tool 的 mode 2 逐位一致：去掉残差段和分区信息；
/// 增强层带画面的（FEL）映射曲线置成恒等，只带元数据的（MEL）保留；色彩矩阵换成 8.1 的标准系数；L1/L2/L6… 原样留着
enum RemuxDolby {
    struct Config: Equatable {
        var major = 1, minor = 0, profile: Int, level = 0, rpu = 1, el = 0, bl = 1, compatibility: Int
        /// 兼容编号后面那 12 位：dv_md_compression（2 位）+ dv_feature_flags（10 位）。
        /// 第二代（Dolby Vision 2）写在功能标志的最高一位；重写配置盒时一位都不能丢
        var extra = 0

        /// 配置盒里写明是第二代
        var isSecond: Bool { extra & 0x200 != 0 }

        init(profile: Int, compatibility: Int) {
            self.profile = profile
            self.compatibility = compatibility
        }

        init?(_ u: RemuxBytes) {
            guard u.count >= 5 else { return nil }
            major = u[0]
            minor = u[1]
            profile = u[2] >> 1
            level = (u[2] & 1) << 5 | u[3] >> 3
            rpu = (u[3] >> 2) & 1
            el = (u[3] >> 1) & 1
            bl = u[3] & 1
            compatibility = u[4] >> 4
            extra = (u[4] & 15) << 8 | u[5]
        }

        var data: Data {
            var out = Data(count: 24)
            out[0] = UInt8(truncatingIfNeeded: major == 0 ? 1 : major)
            out[1] = UInt8(truncatingIfNeeded: minor)
            out[2] = UInt8(truncatingIfNeeded: profile << 1 | (level >> 5) & 1)
            out[3] = UInt8(truncatingIfNeeded: (level & 31) << 3 | rpu << 2 | el << 1 | bl)
            out[4] = UInt8(truncatingIfNeeded: (compatibility & 15) << 4 | (extra >> 8) & 15)
            out[5] = UInt8(truncatingIfNeeded: extra)
            return out
        }
    }

    /// 按每秒像素数推 level（Dolby Vision Profiles and Levels 的表）
    static func level(width: Int, height: Int, fps: Double) -> Int {
        let pps = Double(width) * Double(height) * (fps > 0 ? fps : 24)
        let table: [(Double, Int)] = [(22118400, 1280), (27648000, 1280), (49766400, 1920), (62208000, 2560), (124416000, 3840),
                                      (199065600, 3840), (248832000, 3840), (398131200, 3840), (497664000, 3840), (995328000, 3840),
                                      (995328000, 7680), (1990656000, 7680), (3981312000, 7680)]
        for (i, row) in table.enumerated() where pps <= row.0 * 1.001 && width <= row.1 { return i + 1 }
        return 13
    }

    /// 整个 RPU NAL（带 7C01 头）→ 8.1 的 RPU NAL
    static func convert(_ nal: RemuxBytes) throws -> [UInt8] {
        var r = try RemuxRPU(nal: nal)
        if r.profile == 7 { r.to81() }
        return [0x7C, 0x01] + RemuxNal.escape(r.write())
    }
}

/// 一份 RPU，拆到能原样写回去
struct RemuxRPU {
    struct Coefficient { var i = 0, f = 0 }
    struct Piece { var kind = 0, order = 0, linear = 0; var constant = Coefficient(); var c: [Coefficient] = [] }
    struct Curve { var n = 0; var pivots: [Int] = []; var pieces: [Piece] = [] }
    struct Residual { var offset = 0, max = Coefficient(), slope = Coefficient(), threshold = Coefficient() }
    struct Mapping {
        var id = 0, colorSpace = 0, chromaFormat = 0
        var curves: [Curve] = []
        var residualPivots: [Int]?
        var residual: [Residual] = []
        var nx = 0, ny = 0
    }
    /// 一块扩展元数据（L1、L2…）：在原来那份里的位置
    struct Block { var length = 0, level = 0, at = 0 }
    struct Display {
        var compressed = false
        var ids: [Int] = []
        var fixed: [Int] = []
        var v29: [Block] = []
        var v40: [Block]?
    }

    var type = 0, format = 0, vdrProfile = 0, vdrLevel = 0, sequence = 0
    var chromaExplicit = 0, coefficientType = 0, log2Denominator = 0, normalizedIdc = 0, fullRange = 0
    var baseDepth = 0, enhancementDepth = 0, vdrDepth = 0
    var spatialResampling = 0, reserved = 0, enhancementResampling = 0, disableResidual = 0
    var displayPresent = 0, usePrevious = 0, previousID = 0
    var mapping: Mapping?
    var display: Display?
    private var extended = false
    private var coefficientBits = 0
    private var trailingZeros = 0
    private var rest: Range<Int>?
    private let data: RemuxBytes

    private static let ycc = [9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0]
    private static let offsets = [16777216, 134217728, 134217728]
    private static let lms = [7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962]
    /// vdr_dm_data 固定那一段各字段几位（没压缩时）
    private static let displayWidths = [16, 16, 16, 16, 16, 16, 16, 16, 16, 32, 32, 32,
                                        16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 32, 5, 2, 2, 2, 12, 12, 10]

    private func bad(_ s: String) -> RemuxError { .damaged("RPU " + s) }

    init(nal: RemuxBytes) throws {
        var p = 0
        if nal[0] == 0, nal[1] == 0, nal[2] == 0, nal[3] == 1 { p = 4 }
        else if nal[0] == 0, nal[1] == 0, nal[2] == 1 { p = 3 }
        if nal[p] == 0x7C, nal[p + 1] == 0x01 { p += 2 }
        try self.init(payload: RemuxNal.unescape(nal.from(p)))
    }

    init(payload: RemuxBytes) throws {
        data = payload
        var end = data.count
        while end > 0, data[end - 1] == 0 { end -= 1; trailingZeros += 1 }
        guard end >= 7, data[0] == 0x19, data[end - 1] == 0x80 else { throw bad("framing") }
        guard RemuxCRC.crc32(data.array[1..<end - 5]) == data.be(end - 5, 4) else { throw bad("CRC") }
        var b = RemuxBitReader(data, from: 1, to: end)
        type = try b.u(6)
        guard type == 2 else { throw bad("type") }
        format = try b.u(11)
        vdrProfile = try b.u(4)
        vdrLevel = try b.u(4)
        sequence = try b.u(1)
        if sequence == 1 {
            chromaExplicit = try b.u(1)
            coefficientType = try b.u(2)
            if coefficientType == 0 { log2Denominator = try b.ue() }
            normalizedIdc = try b.u(2)
            fullRange = try b.u(1)
            extended = format & 0x700 == 0
            if extended {
                baseDepth = try b.ue()
                enhancementDepth = try b.ue()
                vdrDepth = try b.ue()
                spatialResampling = try b.u(1)
                reserved = try b.u(3)
                enhancementResampling = try b.u(1)
                disableResidual = try b.u(1)
            }
            guard coefficientType <= 1 else { throw bad("coefficients") }
            coefficientBits = coefficientType == 0 ? log2Denominator : 32
            // 再宽就不是真的 RPU 了，位运算也放不下
            guard coefficientBits <= 32, depth <= 32, residualDepth <= 40 else { throw bad("depth") }
        }
        displayPresent = try b.u(1)
        usePrevious = try b.u(1)
        if usePrevious == 1 { previousID = try b.ue() } else { mapping = try readMapping(&b) }
        if displayPresent == 1 { display = try readDisplay(&b) }
        while !b.aligned { if try b.flag() { throw bad("alignment") } }
        // 末尾是 CRC 和 0x80，一共 40 位
        if b.left > 40 {
            rest = b.position..<b.end - 40
            try b.skip(b.left - 40)
        }
    }

    private var depth: Int { (baseDepth == 0 ? 2 : baseDepth) + 8 }
    private var residualDepth: Int { (enhancementDepth & 0xFF) + 8 }

    private func readCoefficient(_ b: inout RemuxBitReader) throws -> Coefficient {
        Coefficient(i: coefficientType == 0 ? try b.se() : 0, f: try b.u(coefficientBits))
    }

    private func readUnsigned(_ b: inout RemuxBitReader) throws -> Coefficient {
        Coefficient(i: coefficientType == 0 ? try b.ue() : 0, f: try b.u(coefficientBits))
    }

    private func readMapping(_ b: inout RemuxBitReader) throws -> Mapping {
        guard sequence == 1 else { throw bad("sequence") }
        var m = Mapping()
        m.id = try b.ue()
        m.colorSpace = try b.ue()
        m.chromaFormat = try b.ue()
        for _ in 0..<3 {
            var c = Curve()
            c.n = try b.ue()
            guard c.n < 8 else { throw bad("pivots") }
            for _ in 0..<c.n + 2 { c.pivots.append(try b.u(depth)) }
            m.curves.append(c)
        }
        if extended, disableResidual == 0 {
            guard try b.u(3) == 0 else { throw bad("NLQ") }
            m.residualPivots = [try b.u(depth), try b.u(depth)]
        }
        m.nx = try b.ue()
        m.ny = try b.ue()
        for i in m.curves.indices {
            for _ in 0...m.curves[i].n {
                var p = Piece()
                p.kind = try b.ue()
                switch p.kind {
                case 0:
                    p.order = try b.ue()
                    guard p.order <= 1 else { throw bad("polynomial") }
                    if p.order == 0 { p.linear = try b.u(1) }
                    guard p.linear == 0 else { throw bad("polynomial") }
                    for _ in 0..<p.order + 2 { p.c.append(try readCoefficient(&b)) }
                case 1:
                    p.order = try b.u(2)
                    guard p.order <= 2 else { throw bad("MMR") }
                    p.constant = try readCoefficient(&b)
                    for _ in 0..<(p.order + 1) * 7 { p.c.append(try readCoefficient(&b)) }
                default: throw bad("mapping")
                }
                m.curves[i].pieces.append(p)
            }
        }
        if m.residualPivots != nil {
            for _ in 0..<3 {
                var r = Residual()
                r.offset = try b.u(residualDepth)
                r.max = try readUnsigned(&b)
                r.slope = try readUnsigned(&b)
                r.threshold = try readUnsigned(&b)
                m.residual.append(r)
            }
        }
        return m
    }

    private func readDisplay(_ b: inout RemuxBitReader) throws -> Display {
        var d = Display()
        d.compressed = reserved == 1
        for _ in 0..<3 { d.ids.append(try b.ue()) }
        if !d.compressed { for n in Self.displayWidths { d.fixed.append(try b.u(n)) } }
        d.v29 = try readBlocks(&b)
        if b.left >= 56 { d.v40 = try readBlocks(&b) }
        return d
    }

    private func readBlocks(_ b: inout RemuxBitReader) throws -> [Block] {
        let n = try b.ue()
        while !b.aligned { if try b.flag() { throw bad("alignment") } }
        var out: [Block] = []
        for _ in 0..<n {
            var k = Block()
            k.length = try b.ue()
            k.level = try b.u(8)
            k.at = b.position
            try b.skip(k.length * 8)
            out.append(k)
        }
        return out
    }

    // MARK: 判断与改写

    /// 按码流判是几档；0 = 认不出
    var profile: Int {
        if vdrProfile == 0, fullRange == 1 { return 5 }
        if vdrProfile == 1 {
            if enhancementResampling == 1, disableResidual == 0 { return vdrDepth == 4 ? 7 : 4 }
            return 8
        }
        return 0
    }

    /// 第二代的记号：CM v4.0 那组扩展元数据里有 L15。语法没有公开，只认有没有，内容原样带着走
    var isSecond: Bool { display?.v40?.contains { $0.level == 15 } == true }

    /// 增强层只带元数据、没有画面
    var isMinimal: Bool {
        guard let m = mapping, !m.residual.isEmpty else { return false }
        return m.residual.allSatisfy {
            $0.offset == 0 && $0.max.i == 1 && $0.max.f == 0 && $0.slope.i == 0 && $0.slope.f == 0
                && $0.threshold.i == 0 && $0.threshold.f == 0
        }
    }

    /// 增强层带着画面（FEL）
    var isFull: Bool { profile == 7 && mapping.map { !$0.residual.isEmpty } == true && !isMinimal }

    mutating func to81() {
        let full = mapping.map { !$0.residual.isEmpty } == true && !isMinimal
        enhancementResampling = 0
        disableResidual = 1
        if var m = mapping {
            m.residualPivots = nil
            m.residual = []
            m.nx = 0
            m.ny = 0
            if full {
                let identity = Piece(c: [Coefficient(i: 0, f: 0), Coefficient(i: 1, f: 0)])
                m.curves = m.curves.map { _ in Curve(n: 0, pivots: [0, 1023], pieces: [identity]) }
            }
            mapping = m
        }
        if var d = display, !d.compressed {
            for i in 0..<9 { d.fixed[i] = Self.ycc[i] & 0xFFFF }
            for i in 0..<3 { d.fixed[9 + i] = Self.offsets[i] }
            for i in 0..<9 { d.fixed[12 + i] = Self.lms[i] & 0xFFFF }
            display = d
        }
    }

    /// 写回成 0x19 开头的负载（没有防竞争字节），CRC 重算
    func write() -> [UInt8] {
        var w = RemuxBitWriter()
        w.u(8, 0x19)
        w.u(6, type); w.u(11, format); w.u(4, vdrProfile); w.u(4, vdrLevel)
        w.u(1, sequence)
        if sequence == 1 {
            w.u(1, chromaExplicit)
            w.u(2, coefficientType)
            if coefficientType == 0 { w.ue(log2Denominator) }
            w.u(2, normalizedIdc)
            w.u(1, fullRange)
            if extended {
                w.ue(baseDepth); w.ue(enhancementDepth); w.ue(vdrDepth)
                w.u(1, spatialResampling); w.u(3, reserved)
                w.u(1, enhancementResampling); w.u(1, disableResidual)
            }
        }
        w.u(1, displayPresent)
        w.u(1, usePrevious)
        if usePrevious == 1 { w.ue(previousID) }
        if let m = mapping { write(m, &w) }
        if let d = display {
            for v in d.ids { w.ue(v) }
            if !d.compressed { for (n, v) in zip(Self.displayWidths, d.fixed) { w.u(n, v) } }
            write(d.v29, &w)
            if let more = d.v40 { write(more, &w) }
        }
        w.align()
        if let rest { copy(rest, &w) }
        w.align()
        let body = w.bytes, crc = RemuxCRC.crc32(body[min(1, body.count)...])
        return body + [UInt8(crc >> 24 & 255), UInt8(crc >> 16 & 255), UInt8(crc >> 8 & 255), UInt8(crc & 255), 0x80]
            + [UInt8](repeating: 0, count: trailingZeros)
    }

    private func write(_ m: Mapping, _ w: inout RemuxBitWriter) {
        func signed(_ c: Coefficient) {
            if coefficientType == 0 { w.se(c.i) }
            w.u(coefficientBits, c.f)
        }
        func unsigned(_ c: Coefficient) {
            if coefficientType == 0 { w.ue(c.i) }
            w.u(coefficientBits, c.f)
        }
        w.ue(m.id); w.ue(m.colorSpace); w.ue(m.chromaFormat)
        for c in m.curves {
            w.ue(c.n)
            for p in c.pivots { w.u(depth, p) }
        }
        if extended, disableResidual == 0, let p = m.residualPivots, p.count == 2 {
            w.u(3, 0); w.u(depth, p[0]); w.u(depth, p[1])
        }
        w.ue(m.nx); w.ue(m.ny)
        for c in m.curves {
            for p in c.pieces {
                w.ue(p.kind)
                if p.kind == 0 {
                    w.ue(p.order)
                    if p.order == 0 { w.u(1, p.linear) }
                } else {
                    w.u(2, p.order)
                    signed(p.constant)
                }
                for k in p.c { signed(k) }
            }
        }
        if extended, disableResidual == 0 {
            for r in m.residual {
                w.u(residualDepth, r.offset)
                unsigned(r.max); unsigned(r.slope); unsigned(r.threshold)
            }
        }
    }

    private func write(_ blocks: [Block], _ w: inout RemuxBitWriter) {
        w.ue(blocks.count)
        w.align()
        for k in blocks {
            w.ue(k.length)
            w.u(8, k.level)
            copy(k.at..<k.at + k.length * 8, &w)
        }
    }

    /// 元数据块原样按位搬
    private func copy(_ bits: Range<Int>, _ w: inout RemuxBitWriter) {
        for p in bits { w.bit(data[p >> 3] >> (7 - (p & 7))) }
    }
}
