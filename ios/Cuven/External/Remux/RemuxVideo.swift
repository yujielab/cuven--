import Foundation

/// 从序列参数集里拿的：尺寸、色彩、重排深度，重建配置盒时还要档次级别
struct RemuxSPS {
    var id = 0
    var profileSpace = 0, tier = 0, profile = 0, compatibility = 0, level = 0
    var constraints = [Int](repeating: 0, count: 6)
    var layers = 1, nested = 0
    var chroma = 1, lumaDepth = 8, chromaDepth = 8
    var width = 0, height = 0
    var reorder: Int?
    var sarWidth: Int?, sarHeight: Int?
    var full: Int?, primaries: Int?, transfer: Int?, matrix: Int?

    /// HEVC 和 AVC 的 VUI 开头几项完全一样：宽高比、过扫描、视频信号
    mutating func readVUI(_ b: inout RemuxBitReader) throws {
        if try b.flag() {
            let idc = try b.u(8)
            let table = [(1, 1), (12, 11), (10, 11), (16, 11), (40, 33), (24, 11), (20, 11), (32, 11),
                         (80, 33), (18, 11), (15, 11), (64, 33), (160, 99), (4, 3), (3, 2), (2, 1)]
            if idc == 255 {
                sarWidth = try b.u(16)
                sarHeight = try b.u(16)
            } else if idc > 0, idc < 17 {
                (sarWidth, sarHeight) = table[idc - 1]
            }
        }
        if try b.flag() { try b.skip(1) }
        if try b.flag() {
            try b.skip(3)
            full = try b.u(1)
            if try b.flag() {
                primaries = try b.u(8)
                transfer = try b.u(8)
                matrix = try b.u(8)
            }
        }
    }
}

/// 配置盒里装的参数集
struct RemuxParameterSet {
    var type: Int
    var data: RemuxBytes
}

enum RemuxHEVC {
    struct Config {
        var profileSpace: Int, tier: Int, profile: Int, compatibility: Int, constraints: [Int], level: Int
        var nalLength: Int
        var sets: [RemuxParameterSet]

        init?(_ u: RemuxBytes) {
            guard u.count >= 23 else { return nil }
            profileSpace = u[1] >> 6
            tier = (u[1] >> 5) & 1
            profile = u[1] & 31
            compatibility = u.be(2, 4)
            constraints = (6..<12).map { u[$0] }
            level = u[12]
            nalLength = (u[21] & 3) + 1
            sets = []
            var p = 23
            for _ in 0..<u[22] where p + 3 <= u.count {
                let type = u[p] & 0x3F, n = u.be(p + 1, 2)
                p += 3
                for _ in 0..<n {
                    guard p + 2 <= u.count else { break }
                    let len = u.be(p, 2)
                    p += 2
                    sets.append(RemuxParameterSet(type: type, data: u.sub(p, p + len)))
                    p += len
                }
            }
        }

        /// RFC 6381：hvc1.2.4.L153.B0
        var codecs: String {
            var reversed = 0
            for j in 0..<32 where (compatibility >> (31 - j)) & 1 == 1 { reversed |= 1 << j }
            var cons = constraints
            while cons.last == 0 { cons.removeLast() }
            return "hvc1.\(["", "A", "B", "C"][profileSpace])\(profile).\(hex(reversed)).\(tier == 1 ? "H" : "L")\(level)"
                + cons.map { "." + hex($0) }.joined()
        }

        private func hex(_ v: Int) -> String { String(v, radix: 16, uppercase: true) }
    }

    static func sps(_ nal: RemuxBytes) throws -> RemuxSPS {
        let d = RemuxNal.unescape(nal)
        var b = RemuxBitReader(d, from: 2)
        var s = RemuxSPS()
        try b.skip(4)
        let maxSub = try b.u(3)
        s.nested = try b.u(1)
        s.profileSpace = try b.u(2)
        s.tier = try b.u(1)
        s.profile = try b.u(5)
        s.compatibility = try b.u(32)
        for i in 0..<6 { s.constraints[i] = try b.u(8) }
        s.level = try b.u(8)
        var hasProfile: [Bool] = [], hasLevel: [Bool] = []
        for _ in 0..<maxSub {
            hasProfile.append(try b.flag())
            hasLevel.append(try b.flag())
        }
        if maxSub > 0 { for _ in maxSub..<8 { try b.skip(2) } }
        for i in 0..<maxSub {
            if hasProfile[i] { try b.skip(88) }
            if hasLevel[i] { try b.skip(8) }
        }
        s.id = try b.ue()
        s.chroma = try b.ue()
        if s.chroma == 3 { try b.skip(1) }
        s.layers = maxSub + 1
        s.width = try b.ue()
        s.height = try b.ue()
        // 一致性窗口：编码尺寸（如 1088）裁成显示尺寸（1080）
        if try b.flag() {
            let l = try b.ue(), r = try b.ue(), t = try b.ue(), bt = try b.ue()
            s.width -= (s.chroma == 1 || s.chroma == 2 ? 2 : 1) * (l + r)
            s.height -= (s.chroma == 1 ? 2 : 1) * (t + bt)
        }
        s.lumaDepth = try b.ue() + 8
        s.chromaDepth = try b.ue() + 8
        let log2Poc = try b.ue() + 4
        for _ in (try b.flag() ? 0 : maxSub)...maxSub {
            _ = try b.ue()
            s.reorder = try b.ue()
            _ = try b.ue()
        }
        // 后面只为了拿 VUI：读不通就算了，前面的照用
        try? tail(&b, &s, log2Poc)
        return s
    }

    private static func tail(_ b: inout RemuxBitReader, _ s: inout RemuxSPS, _ log2Poc: Int) throws {
        for _ in 0..<6 { _ = try b.ue() }
        if try b.flag(), try b.flag() { try skipScalingLists(&b) }
        try b.skip(2)
        if try b.flag() {
            try b.skip(8)
            _ = try b.ue()
            _ = try b.ue()
            try b.skip(1)
        }
        let sets = try b.ue()
        var last = 0
        for i in 0..<sets {
            if i > 0, try b.flag() {
                try b.skip(1)
                _ = try b.ue()
                var n = 0
                for _ in 0...last where try (b.flag() || b.flag()) { n += 1 }
                last = n
            } else {
                last = try b.ue() + b.ue()
                for _ in 0..<last {
                    _ = try b.ue()
                    try b.skip(1)
                }
            }
        }
        if try b.flag() { for _ in 0..<(try b.ue()) { try b.skip(log2Poc + 1) } }
        try b.skip(2)
        if try b.flag() { try s.readVUI(&b) }
    }

    private static func skipScalingLists(_ b: inout RemuxBitReader) throws {
        for size in 0..<4 {
            for _ in stride(from: 0, to: 6, by: size == 3 ? 3 : 1) {
                guard try b.flag() else { _ = try b.ue(); continue }
                if size > 1 { _ = try b.se() }
                for _ in 0..<min(64, 1 << (4 + (size << 1))) { _ = try b.se() }
            }
        }
    }

    /// hvcC（ISO/IEC 14496-15 §8.3.3.1）：头上的字段按 SPS 现算，数组 VPS → SPS → PPS，都标成齐全
    static func build(_ s: RemuxSPS, _ arrays: [(type: Int, sets: [RemuxBytes])], nalLength: Int) -> Data {
        var w = RemuxBoxWriter()
        w.u8(1)
        w.u8(s.profileSpace << 6 | s.tier << 5 | s.profile)
        w.u32(s.compatibility)
        for c in s.constraints { w.u8(c) }
        w.u8(s.level)
        w.u16(0xF000)                                   // min_spatial_segmentation_idc：不知道
        w.u8(0xFC)                                      // parallelismType：不知道
        w.u8(0xFC | (s.chroma & 3))
        w.u8(0xF8 | ((s.lumaDepth - 8) & 7))
        w.u8(0xF8 | ((s.chromaDepth - 8) & 7))
        w.u16(0)
        w.u8((s.layers & 7) << 3 | s.nested << 2 | ((nalLength - 1) & 3))
        w.u8(arrays.count)
        for a in arrays {
            w.u8(0x80 | (a.type & 0x3F))
            w.u16(a.sets.count)
            for d in a.sets { w.u16(d.count); w.bytes(d.array) }
        }
        return w.data
    }
}

enum RemuxAVC {
    struct Config {
        var profile: Int, compatibility: Int, level: Int, nalLength: Int
        var sets: [RemuxParameterSet] = []

        init?(_ u: RemuxBytes) {
            guard u.count >= 7, u[0] == 1 else { return nil }
            profile = u[1]
            compatibility = u[2]
            level = u[3]
            nalLength = (u[4] & 3) + 1
            var p = 5
            func take(_ n: Int, _ type: Int) -> [RemuxParameterSet] {
                var out: [RemuxParameterSet] = []
                for _ in 0..<n where p + 2 <= u.count {
                    let len = u.be(p, 2)
                    p += 2
                    if len == 0 || p + len > u.count { p = u.count; break }
                    out.append(RemuxParameterSet(type: type, data: u.sub(p, p + len)))
                    p += len
                }
                return out
            }
            func count() -> Int { p += 1; return u[p - 1] }
            sets += take(count() & 0x1F, 7)
            if p < u.count { sets += take(count(), 8) }
            if p + 4 <= u.count, RemuxAVC.hasExtension(profile) { p += 3; sets += take(count(), 13) }
        }

        var codecs: String {
            "avc1." + [profile, compatibility, level].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        }
    }

    /// 配置盒末尾带色度 / 位深的几个档次
    static func hasExtension(_ profile: Int) -> Bool { [100, 110, 122, 144].contains(profile) }

    static func sps(_ nal: RemuxBytes) throws -> RemuxSPS {
        let d = RemuxNal.unescape(nal)
        var b = RemuxBitReader(d, from: 1)
        var s = RemuxSPS()
        s.profile = try b.u(8)
        try b.skip(16)
        s.id = try b.ue()
        try? tail(&b, &s)
        return s
    }

    private static func tail(_ b: inout RemuxBitReader, _ s: inout RemuxSPS) throws {
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(s.profile) {
            s.chroma = try b.ue()
            if s.chroma == 3 { try b.skip(1) }
            s.lumaDepth = try b.ue() + 8
            s.chromaDepth = try b.ue() + 8
            try b.skip(1)
            if try b.flag() {
                for i in 0..<(s.chroma != 3 ? 8 : 12) {
                    guard try b.flag() else { continue }
                    var last = 8, next = 8
                    for _ in 0..<(i < 6 ? 16 : 64) {
                        if next != 0 { next = (last + (try b.se()) + 256) % 256 }
                        if next != 0 { last = next }
                    }
                }
            }
        }
        _ = try b.ue()
        let poc = try b.ue()
        if poc == 0 {
            _ = try b.ue()
        } else if poc == 1 {
            try b.skip(1)
            _ = try b.se()
            _ = try b.se()
            for _ in 0..<(try b.ue()) { _ = try b.se() }
        }
        _ = try b.ue()
        try b.skip(1)
        _ = try b.ue()
        _ = try b.ue()
        if try !b.flag() { try b.skip(1) }
        try b.skip(1)
        if try b.flag() { for _ in 0..<4 { _ = try b.ue() } }
        guard try b.flag() else { return }
        try s.readVUI(&b)
        if try b.flag() { _ = try b.ue(); _ = try b.ue() }
        if try b.flag() { try b.skip(65) }
        let nal = try b.flag()
        if nal { try skipHRD(&b) }
        let vcl = try b.flag()
        if vcl { try skipHRD(&b) }
        if nal || vcl { try b.skip(1) }
        try b.skip(1)
        if try b.flag() {
            try b.skip(1)
            for _ in 0..<4 { _ = try b.ue() }
            s.reorder = try b.ue()
        }
    }

    private static func skipHRD(_ b: inout RemuxBitReader) throws {
        let n = try b.ue() + 1
        try b.skip(8)
        for _ in 0..<n { _ = try b.ue(); _ = try b.ue(); try b.skip(1) }
        try b.skip(20)
    }

    /// avcC（ISO/IEC 14496-15 §5.3.3.1）
    static func build(sps: [RemuxBytes], pps: [RemuxBytes], ext: [RemuxBytes], nalLength: Int) throws -> Data {
        guard let first = sps.first else { throw RemuxError.damaged("SPS") }
        let info = try Self.sps(first)
        var w = RemuxBoxWriter()
        w.u8(1); w.u8(first[1]); w.u8(first[2]); w.u8(first[3])
        w.u8(0xFC | ((nalLength - 1) & 3))
        w.u8(0xE0 | (sps.count & 31))
        for d in sps { w.u16(d.count); w.bytes(d.array) }
        w.u8(pps.count)
        for d in pps { w.u16(d.count); w.bytes(d.array) }
        if hasExtension(first[1]) {
            w.u8(0xFC | (info.chroma & 3))
            w.u8(0xF8 | ((info.lumaDepth - 8) & 7))
            w.u8(0xF8 | ((info.chromaDepth - 8) & 7))
            w.u8(ext.count)
            for d in ext { w.u16(d.count); w.bytes(d.array) }
        }
        return w.data
    }
}

enum RemuxAV1 {
    struct Sequence {
        var profile = 0, level = 0, tier = 0, width = 0, height = 0
        var highDepth = 0, twelve = 0, mono = 0
        var primaries = 2, transfer = 2, matrix = 2, full = 0
        var subX = 0, subY = 0, position = 0
    }

    /// av1C 前几个字节 → av01.0.08M.10
    static func codecs(_ c: RemuxBytes) -> String? {
        guard c.count >= 4, c[0] & 0x80 != 0 else { return nil }
        let depth = c[2] & 0x40 != 0 ? (c[2] & 0x20 != 0 ? 12 : 10) : 8
        func two(_ v: Int) -> String { (v < 10 ? "0" : "") + String(v) }
        return "av01.\(c[1] >> 5).\(two(c[1] & 0x1F))\(c[2] >> 7 == 1 ? "H" : "M").\(two(depth))"
    }

    /// 一帧（OBU 流）里的序列头：整个 OBU 和它的内容
    static func sequenceHeader(_ f: RemuxBytes) -> (obu: RemuxBytes, payload: RemuxBytes)? {
        var p = 0
        while p < f.count {
            let h = f[p]
            if h & 0x80 != 0 { return nil }
            var q = p + 1 + ((h >> 2) & 1)
            var size = f.count - q
            if h & 2 != 0 {
                size = 0
                for i in 0..<8 where q < f.count {
                    let b = f[q]
                    size += (b & 0x7F) << (7 * i)
                    q += 1
                    if b & 0x80 == 0 { break }
                }
            }
            if size < 0 || q + size > f.count { return nil }
            if (h >> 3) & 15 == 1 { return (f.sub(p, q + size), f.sub(q, q + size)) }
            p = q + size
        }
        return nil
    }

    private static func skipUvlc(_ b: inout RemuxBitReader) throws {
        var z = 0
        while try !b.flag() { z += 1; if z >= 32 { return } }
        try b.skip(z)
    }

    /// 序列头（AV1 规范 5.5）
    static func sequence(_ payload: RemuxBytes) throws -> Sequence {
        var b = RemuxBitReader(payload)
        var o = Sequence()
        o.profile = try b.u(3)
        try b.skip(1)
        let reduced = try b.flag()
        if reduced {
            o.level = try b.u(5)
        } else {
            var model = false, delay = 0
            if try b.flag() {
                try b.skip(64)
                if try b.flag() { try skipUvlc(&b) }
                model = try b.flag()
                if model { delay = try b.u(5) + 1; try b.skip(42) }
            }
            let initial = try b.flag()
            for i in 0..<(try b.u(5) + 1) {
                try b.skip(12)
                let level = try b.u(5), tier = level > 7 ? try b.u(1) : 0
                if i == 0 { o.level = level; o.tier = tier }
                if model, try b.flag() { try b.skip(2 * delay + 1) }
                if initial, try b.flag() { try b.skip(4) }
            }
        }
        let wb = try b.u(4) + 1, hb = try b.u(4) + 1
        o.width = try b.u(wb) + 1
        o.height = try b.u(hb) + 1
        if !reduced, try b.flag() { try b.skip(7) }
        try b.skip(3)
        if !reduced {
            try b.skip(4)
            let orderHint = try b.flag()
            if orderHint { try b.skip(2) }
            let screen = try b.flag() ? 2 : try b.u(1)
            if screen > 0, try !b.flag() { try b.skip(1) }
            if orderHint { try b.skip(3) }
        }
        try b.skip(3)
        o.highDepth = try b.u(1)
        o.twelve = o.profile == 2 && o.highDepth == 1 ? try b.u(1) : 0
        o.mono = o.profile == 1 ? 0 : try b.u(1)
        if try b.flag() {
            o.primaries = try b.u(8)
            o.transfer = try b.u(8)
            o.matrix = try b.u(8)
        }
        if o.mono == 1 {
            o.full = try b.u(1)
            (o.subX, o.subY) = (1, 1)
        } else if o.primaries == 1, o.transfer == 13, o.matrix == 0 {
            o.full = 1
        } else {
            o.full = try b.u(1)
            if o.profile == 0 { (o.subX, o.subY) = (1, 1) }
            else if o.profile == 1 { (o.subX, o.subY) = (0, 0) }
            else if o.twelve == 1 {
                o.subX = try b.u(1)
                o.subY = o.subX == 1 ? try b.u(1) : 0
            } else { (o.subX, o.subY) = (1, 0) }
            if o.subX == 1, o.subY == 1 { o.position = try b.u(2) }
        }
        return o
    }

    /// av1C：头四个字节按序列头现算，后面原样放序列头 OBU
    static func build(_ o: Sequence, _ obu: RemuxBytes) -> Data {
        var w = RemuxBoxWriter()
        w.u8(0x81)
        w.u8((o.profile & 7) << 5 | (o.level & 31))
        w.u8(o.tier << 7 | o.highDepth << 6 | o.twelve << 5 | o.mono << 4 | o.subX << 3 | o.subY << 2 | (o.position & 3))
        w.u8(0)
        w.bytes(obu.array)
        return w.data
    }
}

/// 视频轨 → 出 fMP4 要的一切。
/// 苹果的解码器只认参数集齐全地放在配置盒里的 hvc1 / avc1；片源里常见三种不是这样的：参数集只在码流里、
/// 帧里用的是起始码（Annex B）、长度前缀的宽度和配置里写的对不上。都从前几帧里认出来，重建配置盒
enum RemuxVideoTrack {
    private struct Parameters {
        var config: Data
        var nalLength: Int
        var annexB: Bool
        var sps: RemuxBytes?
    }

    /// layers：别的 HEVC 视频轨，里面可能有双轨式杜比的增强层（头几帧在 probe.layers 里）
    static func config(_ t: MkvTrack, _ probe: RemuxProbe, layers: [MkvTrack] = []) throws -> RemuxIndex.Video {
        if t.encrypted { throw RemuxError.encrypted }
        // 压过的帧连 NAL 都切不开
        if t.zlib { throw RemuxError.unsupportedVideo("compressed track") }
        var v = RemuxIndex.Video(number: t.number)
        v.width = t.video?.width ?? 0
        v.height = t.video?.height ?? 0
        var sps = RemuxSPS()
        switch t.codec {
        case "V_MPEGH/ISO/HEVC":
            let p = try parameters(hevc: true, t, probe)
            if let d = p.sps, let s = try? RemuxHEVC.sps(d) { sps = s }
            guard let c = RemuxHEVC.Config(RemuxBytes(p.config)) else { throw RemuxError.damaged("hvcC") }
            (v.codec, v.entry, v.configBox, v.codecs) = (.hevc, "hvc1", "hvcC", c.codecs)
            (v.config, v.nalLength, v.annexB) = (p.config, p.nalLength, p.annexB)
        case "V_MPEG4/ISO/AVC":
            let p = try parameters(hevc: false, t, probe)
            if let d = p.sps, let s = try? RemuxAVC.sps(d) { sps = s }
            guard let c = RemuxAVC.Config(RemuxBytes(p.config)) else { throw RemuxError.damaged("avcC") }
            switch sps.profile {
            case 110: throw RemuxError.unsupportedVideo("H.264 10-bit")
            case 122: throw RemuxError.unsupportedVideo("H.264 4:2:2")
            case 244: throw RemuxError.unsupportedVideo("H.264 4:4:4")
            default: break
            }
            (v.codec, v.entry, v.configBox, v.codecs) = (.avc, "avc1", "avcC", c.codecs)
            (v.config, v.nalLength, v.annexB) = (p.config, p.nalLength, p.annexB)
        case "V_AV1":
            (v.codec, v.entry, v.configBox, v.nalLength) = (.av1, "av01", "av1C", 0)
            try av1(t, probe, &v, &sps)
        default:
            throw RemuxError.unsupportedVideo(unsupported(t))
        }
        v.strip = t.strip.map(\.data)
        if v.width == 0 { v.width = sps.width }
        if v.height == 0 { v.height = sps.height }
        clock(t, probe, sps, &v)
        colour(t, sps, &v)
        aspect(t, sps, &v)
        if v.codec == .hevc { dolby(t, probe, layers, &v) }
        return v
    }

    /// 帧的封装：按配置盒里的前缀宽度切得开就是长度前缀；切不开而以起始码开头就是 Annex B
    private static func layout(_ width: Int, _ frames: [RemuxBytes]) -> (nalLength: Int, annexB: Bool) {
        let sample = frames.prefix(6)
        if sample.isEmpty || sample.allSatisfy({ RemuxNal.lengthsFit($0, width) }) { return (width, false) }
        if sample.contains(where: RemuxNal.looksAnnexB) { return (width, true) }
        return ([4, 2, 1].first { n in n != width && sample.allSatisfy { RemuxNal.lengthsFit($0, n) } } ?? width, false)
    }

    /// CodecPrivate 里参数集齐全、帧也是标准的长度前缀：原样用，一个字节都不动
    private static func parameters(hevc: Bool, _ t: MkvTrack, _ probe: RemuxProbe) throws -> Parameters {
        let need = hevc ? [32, 33, 34] : [7, 8], spsType = hevc ? 33 : 7
        let extra = hevc ? need : need + [13]
        var own: [RemuxParameterSet] = [], width: Int?
        if hevc, let c = RemuxHEVC.Config(t.priv) { own = c.sets; width = c.nalLength }
        if !hevc, let c = RemuxAVC.Config(t.priv) { own = c.sets; width = c.nalLength }

        let frames = probe.video.map(\.data).filter { $0.count > 4 }
        let (nalLength, annexB) = layout(width ?? 4, frames)
        let complete = width != nil && need.allSatisfy { ty in own.contains { $0.type == ty } }
        if complete, !annexB, nalLength == width {
            return Parameters(config: t.priv.data, nalLength: nalLength, annexB: false, sps: own.first { $0.type == spsType }?.data)
        }

        // 码流里的优先（那才是真在用的）；同一类型同一编号只能留一份
        var keep: [Int: [(id: Int, data: RemuxBytes)]] = [:]
        func add(_ type: Int, _ data: RemuxBytes) {
            let list = keep[type] ?? []
            if list.contains(where: { $0.data == data }) { return }
            let id = parameterID(hevc: hevc, type, data)
            if id >= 0, list.contains(where: { $0.id == id }) { return }
            keep[type] = list + [(id, data)]
        }
        for f in frames.prefix(48) {
            for d in RemuxNal.units(f, nalLength, annexB: annexB) {
                let ty = hevc ? (d[0] >> 1) & 0x3F : d[0] & 0x1F
                if extra.contains(ty) { add(ty, d) }
            }
        }
        for s in own where extra.contains(s.type) { add(s.type, s.data) }
        func list(_ type: Int) -> [RemuxBytes] { (keep[type] ?? []).map(\.data) }
        guard need.allSatisfy({ !list($0).isEmpty }) else { throw RemuxError.damaged("parameter sets") }
        let out = annexB ? 4 : nalLength
        let config: Data
        if hevc {
            config = RemuxHEVC.build(try RemuxHEVC.sps(list(33)[0]), need.map { ($0, list($0)) }, nalLength: out)
        } else {
            config = try RemuxAVC.build(sps: list(7), pps: list(8), ext: list(13), nalLength: out)
        }
        return Parameters(config: config, nalLength: out, annexB: annexB, sps: list(spsType).first)
    }

    static func parameterID(hevc: Bool, _ type: Int, _ d: RemuxBytes) -> Int {
        if hevc, type == 32 { return d[2] >> 4 }
        if hevc, type == 33 { return (try? RemuxHEVC.sps(d).id) ?? -1 }
        var b = RemuxBitReader(RemuxNal.unescape(d), from: hevc ? 2 : type == 7 ? 4 : 1)
        return (try? b.ue()) ?? -1
    }

    /// 序列头：av1C 里有就用它，没有就从片头几帧里找。av1C 缺了据此重建；MKV 没写色彩时据此判 PQ / HLG
    private static func av1(_ t: MkvTrack, _ probe: RemuxProbe, _ v: inout RemuxIndex.Video, _ sps: inout RemuxSPS) throws {
        var header = t.priv.count > 4 ? RemuxAV1.sequenceHeader(t.priv.from(4)) : nil
        if header == nil {
            for f in probe.video { header = RemuxAV1.sequenceHeader(f.data); if header != nil { break } }
        }
        let s = header.flatMap { try? RemuxAV1.sequence($0.payload) }
        if let c = RemuxAV1.codecs(t.priv) {
            v.codecs = c
            v.config = t.priv.data
        } else {
            guard let s, let header else { throw RemuxError.damaged("av1C") }
            v.config = RemuxAV1.build(s, header.obu)
            v.codecs = RemuxAV1.codecs(RemuxBytes(v.config)) ?? ""
        }
        guard let s else { return }
        sps.width = s.width
        sps.height = s.height
        sps.primaries = s.primaries
        sps.transfer = s.transfer
        sps.matrix = s.matrix
        sps.full = s.full
    }

    /// 标准帧率用精确的有理数时基（23.976 → 24000/1001），时间戳能吸到网格上；认不出的用 90000，不吸
    private static func clock(_ t: MkvTrack, _ probe: RemuxProbe, _ sps: RemuxSPS, _ v: inout RemuxIndex.Video) {
        v.timescale = 90000
        if t.frameNs > 0 {
            let fps = 1e9 / Double(t.frameNs)
            v.fps = fps
            let standard = [(24000, 1001), (24, 1), (25, 1), (30000, 1001), (30, 1), (48000, 1001), (48, 1),
                            (50, 1), (60000, 1001), (60, 1), (100, 1), (120000, 1001), (120, 1), (15, 1), (12, 1)]
            for (n, d) in standard {
                let f = Double(n) / Double(d)
                guard abs(fps - f) / f < 0.0005 else { continue }
                v.fps = f
                (v.timescale, v.frameTicks) = d == 1001 ? (n, 1001) : (90000, 90000 / n)
                break
            }
        }
        let pts = probe.video.map(\.ns)
        if v.fps == nil, pts.count > 2 {
            let s = pts.sorted()
            var d = Double.infinity
            for i in 1..<s.count where s[i] > s[i - 1] { d = min(d, s[i] - s[i - 1]) }
            if d.isFinite { v.fps = 1e9 / d }
        }
        // 解码顺序和显示顺序差几帧：DTS 靠它往前推
        v.reorder = v.codec == .av1 ? 0 : min(96, max(sps.reorder ?? 0, reorderDepth(pts)))
        v.anchor = pts.prefix(32).min() ?? 0
    }

    private static func reorderDepth(_ pts: [Double]) -> Int {
        var r = 0
        for j in pts.indices { r = max(r, pts[..<j].reduce(0) { $0 + ($1 > pts[j] ? 1 : 0) }) }
        return r
    }

    private static func colour(_ t: MkvTrack, _ sps: RemuxSPS, _ v: inout RemuxIndex.Video) {
        let c = t.video?.colour ?? MkvTrack.Colour()
        let transfer = c.transfer ?? sps.transfer
        let full = c.range == 2 ? 1 : c.range == 1 ? 0 : (sps.full ?? 0)
        if let transfer, let p = c.primaries ?? sps.primaries, let m = c.matrix ?? sps.matrix, transfer != 2 {
            v.colour = [p, transfer, m, full]
        }
        v.range = transfer == 16 ? "PQ" : transfer == 18 ? "HLG" : "SDR"
        if let m = c.mastering?.values, let top = m[MkvID.lumMax], top != 0, !top.isNaN {
            func level(_ id: Int) -> Int { max(0, min(65535, RemuxMath.rounded((m[id] ?? 0) / 0.00002))) }
            func nits(_ id: Int) -> Int { RemuxMath.rounded((m[id] ?? 0) * 10000) }
            var w = RemuxBoxWriter()
            for id in [MkvID.greenX, MkvID.greenY, MkvID.blueX, MkvID.blueY, MkvID.redX, MkvID.redY, MkvID.whiteX, MkvID.whiteY] { w.u16(level(id)) }
            w.u32(nits(MkvID.lumMax))
            w.u32(nits(MkvID.lumMin))
            v.mastering = w.data
        }
        let cll = c.maxCLL ?? 0, fall = c.maxFALL ?? 0
        if cll != 0 || fall != 0 {
            var w = RemuxBoxWriter()
            w.u16(cll)
            w.u16(fall)
            v.light = w.data
        }
    }

    private static func aspect(_ t: MkvTrack, _ sps: RemuxSPS, _ v: inout RemuxIndex.Video) {
        // 尺寸要放进 16 位字段
        v.width = max(0, min(65535, v.width))
        v.height = max(0, min(65535, v.height))
        func some(_ x: Int?) -> Int { (x ?? 0) == 0 ? 1 : x ?? 1 }
        var w = some(sps.sarWidth), h = some(sps.sarHeight)
        if let d = t.video, let dw = d.displayWidth, let dh = d.displayHeight, dw > 0, dh > 0, d.displayUnit ?? 0 == 0, v.width > 0, v.height > 0 {
            if dw < 1 << 31, dh < 1 << 31 {
                w = dw * v.height
                h = dh * v.width
                var (a, b) = (w, h)
                while b != 0 { (a, b) = (b, a % b) }
                w /= max(1, a)
                h /= max(1, a)
            } else { w = 65536 }
            if w > 65535 || h > 65535 { (w, h) = (1, 1) }
        }
        v.sarWidth = w
        v.sarHeight = h
        let shown = RemuxMath.rounded(Double(v.width * w) / Double(h))
        v.displayWidth = shown == 0 ? v.width : shown
    }

    private static func scan(_ f: RemuxBytes, _ width: Int, annexB: Bool) -> (rpu: RemuxBytes?, el: Bool) {
        var out: (rpu: RemuxBytes?, el: Bool) = (nil, false)
        for d in RemuxNal.units(f, width, annexB: annexB) where d.count >= 2 {
            let type = (d[0] >> 1) & 0x3F
            if type == 62, out.rpu == nil { out.rpu = d }
            if type == 63 { out.el = true }
        }
        return out
    }

    /// 双轨式的杜比 7 档：基础层、增强层各占一条视频轨（UHD 蓝光本来就是两路，早年的 MakeMKV / mkvmerge 原样拆成两条），
    /// RPU 在增强层那条里。只认真带着 7 档 RPU 的：碟里的花絮、别的机位也是第二条视频轨，不能拿来用
    private static func layer(_ probe: RemuxProbe, _ layers: [MkvTrack]) -> (rpu: RemuxBytes, layer: RemuxIndex.Video.Layer)? {
        for t in layers {
            let frames = (probe.layers[t.number] ?? []).map(\.data).filter { $0.count > 4 }
            let (width, annexB) = layout(RemuxHEVC.Config(t.priv)?.nalLength ?? 4, frames)
            for f in frames {
                guard let rpu = scan(f, width, annexB: annexB).rpu else { continue }
                guard (try? RemuxRPU(nal: rpu))?.profile == 7 else { break }
                return (rpu, .init(number: t.number, nalLength: width, annexB: annexB, strip: t.strip.map(\.data)))
            }
        }
        return nil
    }

    private static func dolby(_ t: MkvTrack, _ probe: RemuxProbe, _ layers: [MkvTrack], _ v: inout RemuxIndex.Video) {
        var config = t.dolby.flatMap { RemuxDolby.Config($0) }
        var rpu: RemuxBytes?, el = false, second = config?.isSecond == true, other: RemuxIndex.Video.Layer?
        for f in probe.video.prefix(8) {
            let s = scan(f.data, v.nalLength, annexB: v.annexB)
            if rpu == nil { rpu = s.rpu }
            if s.el { el = true }
            // 第二代：配置盒里没写（好些封装器不认得那几位）的，看 RPU 里有没有 L15
            if !second, let r = s.rpu, (try? RemuxRPU(nal: r))?.isSecond == true { second = true }
        }
        if rpu == nil, !el, config == nil || config?.profile == 7, let l = layer(probe, layers) { (rpu, other) = (l.rpu, l.layer) }
        if config == nil, let rpu, let r = try? RemuxRPU(nal: rpu), r.profile != 0 {
            let p = r.profile
            config = RemuxDolby.Config(profile: p, compatibility: p == 5 ? 0 : p == 7 ? 6 : v.range == "HLG" ? 4 : v.range == "SDR" ? 2 : 1)
        }
        guard var c = config, [5, 7, 8].contains(c.profile) else { return }
        v.dvProfile = c.profile
        v.dvVersion = second ? 2 : nil
        if c.level == 0 { c.level = RemuxDolby.level(width: v.width, height: v.height, fps: v.fps ?? 0) }
        let level = (c.level < 10 ? "0" : "") + String(c.level)
        c.el = 0
        if c.profile == 5 {
            // 5 档的基础层是 IPTPQc2，当普通画面放是偏色的：只能走杜比
            (v.dolbyBox, v.dolby) = ("dvcC", c.data)
            v.entry = "dvh1"
            v.codecs = "dvh1.05." + level
            v.range = "PQ"
            v.colour = nil
            return
        }
        if c.profile == 7 {
            // 先拿第一帧的 RPU 试转一次：转不动就整条退回 HDR10，不出半坏的杜比
            guard let rpu, (try? RemuxDolby.convert(rpu)) != nil else { v.rewrite = .drop; return }
            v.rewrite = .convert
            v.layer = other
            v.fullLayer = (try? RemuxRPU(nal: rpu))?.isFull == true ? true : nil
            c.compatibility = 1
        }
        c.profile = 8
        c.rpu = 1
        c.bl = 1
        v.range = c.compatibility == 4 ? "HLG" : c.compatibility == 2 ? "SDR" : "PQ"
        (v.dolbyBox, v.dolby) = ("dvvC", c.data)
        v.supplemental = "dvh1.08.\(level)/" + (c.compatibility == 4 ? "db4h" : c.compatibility == 2 ? "db2g" : "db1p")
    }

    /// 系统播放器解不了的是什么（技术名，说法归界面）
    private static func unsupported(_ t: MkvTrack) -> String {
        let id = t.codec
        let names = [("V_MPEG2", "MPEG-2"), ("V_MPEG1", "MPEG-1"), ("V_MPEG4/ISO/ASP", "MPEG-4 Part 2"), ("V_MPEG4/ISO/SP", "MPEG-4 Part 2"),
                     ("V_MPEG4/ISO/AP", "MPEG-4 Part 2"), ("V_MPEG4/MS/", "MS MPEG-4"), ("V_VP8", "VP8"), ("V_VP9", "VP9"), ("V_THEORA", "Theora"),
                     ("V_REAL/", "RealVideo"), ("V_PRORES", "ProRes"), ("V_QUICKTIME", "QuickTime"), ("V_UNCOMPRESSED", "Uncompressed"),
                     ("V_FFV1", "FFV1"), ("V_DIRAC", "Dirac"), ("V_MJPEG", "Motion JPEG")]
        if let n = names.first(where: { id.hasPrefix($0.0) }) { return n.1 }
        guard id == "V_MS/VFW/FOURCC", t.priv.count >= 20 else { return id }
        let cc = String(decoding: (16..<20).map { UInt8(t.priv[$0]) }.filter { (0x20...0x7E).contains($0) }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        switch cc.uppercased() {
        case "WVC1", "WMV3", "WMVA": return "VC-1"
        case "XVID", "DIVX", "DX50", "FMP4", "MP4V", "DIV3", "MP43": return "MPEG-4 Part 2"
        case "MJPG", "AVRN", "JPEG": return "Motion JPEG"
        case "H264", "X264", "AVC1": return "H.264 (VfW)"
        default: return cc.isEmpty ? "VfW" : cc
        }
    }
}
