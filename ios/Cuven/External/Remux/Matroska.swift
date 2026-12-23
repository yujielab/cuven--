import Foundation

enum MkvID {
    static let ebml = 0x1A45DFA3, docType = 0x4282, segment = 0x18538067
    static let seekHead = 0x114D9B74, seek = 0x4DBB, seekID = 0x53AB, seekPosition = 0x53AC
    static let info = 0x1549A966, timestampScale = 0x2AD7B1, duration = 0x4489
    static let tracks = 0x1654AE6B, trackEntry = 0xAE, trackNumber = 0xD7, trackType = 0x83
    static let flagEnabled = 0xB9, flagDefault = 0x88, flagForced = 0x55AA, flagHearingImpaired = 0x55AB, flagCommentary = 0x55AF
    static let defaultDuration = 0x23E383, name = 0x536E, language = 0x22B59C, languageBCP47 = 0x22B59D
    static let codecID = 0x86, codecPrivate = 0x63A2
    static let video = 0xE0, pixelWidth = 0xB0, pixelHeight = 0xBA, displayWidth = 0x54B0, displayHeight = 0x54BA, displayUnit = 0x54B2
    static let colour = 0x55B0, matrix = 0x55B1, range = 0x55B9, transfer = 0x55BA, primaries = 0x55BB, maxCLL = 0x55BC, maxFALL = 0x55BD
    static let mastering = 0x55D0, redX = 0x55D1, redY = 0x55D2, greenX = 0x55D3, greenY = 0x55D4, blueX = 0x55D5, blueY = 0x55D6
    static let whiteX = 0x55D7, whiteY = 0x55D8, lumMax = 0x55D9, lumMin = 0x55DA
    static let audio = 0xE1, samplingFrequency = 0xB5, outputSamplingFrequency = 0x78B5, channels = 0x9F, bitDepth = 0x6264
    static let contentEncodings = 0x6D80, contentEncoding = 0x6240, contentEncodingType = 0x5033
    static let contentCompression = 0x5034, contentCompAlgo = 0x4254, contentCompSettings = 0x4255
    static let blockAdditionMapping = 0x41E4, blockAddIDType = 0x41E7, blockAddIDExtraData = 0x41ED
    static let cues = 0x1C53BB6B, cuePoint = 0xBB, cueTime = 0xB3, cueTrackPositions = 0xB7, cueTrack = 0xF7
    static let cueClusterPosition = 0xF1, cueRelativePosition = 0xF0, cueDuration = 0xB2
    static let cluster = 0x1F43B675, timestamp = 0xE7, simpleBlock = 0xA3, blockGroup = 0xA0, block = 0xA1
    static let blockDuration = 0x9B, referenceBlock = 0xFB
    static let tags = 0x1254C367, chapters = 0x1043A770, attachments = 0x1941A469

    /// 这些顶层元素出现 = 簇区结束
    static func endsClusters(_ id: Int) -> Bool {
        switch id {
        case cues, tags, chapters, attachments, seekHead, info, tracks, ebml, segment: return true
        default: return false
        }
    }
}

struct MkvElement {
    var id: Int
    var pos: Int
    var data: Int
    var size: Int
    /// 照尺寸算的，可能超出手上的缓冲区（cut）
    var end: Int { data + size }
    var cut: Bool
}

/// EBML 的几个基本读法。nil = 字节不够；格式不对的抛
enum Ebml {
    static let invalidID = RemuxError.damaged("EBML id"), invalidSize = RemuxError.damaged("EBML size")

    /// 第一个字节里头一个 1 在第几位，就是一共几个字节；9 = 不合法
    static func width(_ b: Int) -> Int { UInt8(truncatingIfNeeded: b).leadingZeroBitCount + 1 }

    /// 保留长度标记位
    static func id(_ u: RemuxBytes, _ p: Int, _ end: Int) throws -> (value: Int, length: Int)? {
        if p >= end { return nil }
        let len = width(u[p])
        if len > 4 { throw invalidID }
        if p + len > end { return nil }
        return (u.be(p, len), len)
    }

    /// 未知尺寸是 -1
    static func size(_ u: RemuxBytes, _ p: Int, _ end: Int) throws -> (value: Int, length: Int)? {
        if p >= end { return nil }
        let len = width(u[p])
        if len > 8 { throw invalidSize }
        if p + len > end { return nil }
        let v = value(u, p, len)
        return (v == (1 << (7 * len)) - 1 ? -1 : v, len)
    }

    /// 不把全 1 当「未知尺寸」（EBML lacing 的有符号差值、块头的轨道号）
    static func vint(_ u: RemuxBytes, _ p: Int, _ end: Int) -> (value: Int, length: Int)? {
        if p >= end { return nil }
        let len = width(u[p])
        if len > 8 || p + len > end { return nil }
        return (value(u, p, len), len)
    }

    private static func value(_ u: RemuxBytes, _ p: Int, _ len: Int) -> Int {
        var v = u[p] & (0xFF >> len)
        for i in 1..<max(1, len) { v = v << 8 | u[p + i] }
        return v
    }

    /// 超过 2^53 的一律封顶：那边是双精度，这么大的数本来就不对
    static func uint(_ u: RemuxBytes, _ p: Int, _ n: Int) -> Int {
        var v = 0
        for i in 0..<max(0, min(n, u.count)) {
            if v > 1 << 53 { return 1 << 53 }
            v = v << 8 | u[p + i]
        }
        return min(v, 1 << 53)
    }

    static func float(_ u: RemuxBytes, _ p: Int, _ n: Int) -> Double {
        guard p + n <= u.count else { return 0 }
        if n == 4 { return Double(Float(bitPattern: UInt32(u.be(p, 4)))) }
        if n == 8 { return Double(bitPattern: UInt64(u.be(p, 4)) << 32 | UInt64(u.be(p + 4, 4))) }
        return 0
    }

    static func string(_ u: RemuxBytes, _ p: Int, _ n: Int) -> String {
        var a = u.sub(p, p + n).array
        if a.starts(with: [0xEF, 0xBB, 0xBF]) { a.removeFirst(3) }
        while a.last == 0 { a.removeLast() }
        return String(decoding: a, as: UTF8.self)
    }
}

/// 缓冲区里的同级元素，一个一个给。末尾不完整的照样给出（cut），由调用方判断
struct MkvWalk {
    private let u: RemuxBytes
    private var p: Int
    let end: Int

    init(_ u: RemuxBytes, _ from: Int, _ to: Int) { self.u = u; p = from; end = min(to, u.count) }
    init(_ u: RemuxBytes) { self.init(u, 0, u.count) }
    init(_ u: RemuxBytes, in e: MkvElement) { self.init(u, e.data, e.end) }

    mutating func next() throws -> MkvElement? {
        guard p < end, let id = try Ebml.id(u, p, end), let sz = try Ebml.size(u, p + id.length, end) else { return nil }
        let data = p + id.length + sz.length
        let size = sz.value < 0 ? end - data : sz.value
        let e = MkvElement(id: id.value, pos: p, data: data, size: size, cut: data + size > end)
        p = data + size
        return e
    }
}

struct MkvTrack {
    struct Mastering { var values: [Int: Double] = [:] }
    struct Colour { var matrix: Int?, transfer: Int?, primaries: Int?, range: Int?, maxCLL: Int?, maxFALL: Int?, mastering: Mastering? }
    struct Video { var width = 0, height = 0; var displayWidth: Int?, displayHeight: Int?, displayUnit: Int?, colour: Colour? }
    struct Audio { var rate = 8000, channels = 1; var outRate: Int?, bits: Int? }

    var number = 0
    var type = 0
    var codec = ""
    var priv = RemuxBytes([])
    var name = ""
    var language = "eng"
    var bcp47 = ""
    var isDefault = true
    var forced = false
    var enabled = true
    var commentary = false
    var hearingImpaired = false
    /// 每帧多久（纳秒），0 = 没写
    var frameNs = 0
    var video: Video?
    var audio: Audio?
    /// 头部剥离：每帧开头相同的几个字节只在这儿存一份（老版 mkvmerge 对 AC-3 / DTS 默认这样）
    var strip: RemuxBytes?
    var zlib = false
    var encrypted = false
    /// 封装里写的 dvcC / dvvC
    var dolby: RemuxBytes?

    static func list(_ u: RemuxBytes) throws -> [MkvTrack] {
        var out: [MkvTrack] = []
        var walk = MkvWalk(u)
        while let te = try walk.next() {
            guard te.id == MkvID.trackEntry, !te.cut else { continue }
            var t = MkvTrack()
            var inner = MkvWalk(u, in: te)
            while let c = try inner.next() { try t.read(u, c) }
            out.append(t)
        }
        return out
    }

    private mutating func read(_ u: RemuxBytes, _ c: MkvElement) throws {
        let n = Ebml.uint(u, c.data, min(c.size, 16))
        switch c.id {
        case MkvID.trackNumber: number = n
        case MkvID.trackType: type = n
        case MkvID.codecID: codec = Ebml.string(u, c.data, c.size)
        case MkvID.codecPrivate: priv = u.sub(c.data, c.end)
        case MkvID.name: name = Ebml.string(u, c.data, c.size)
        case MkvID.language: language = Ebml.string(u, c.data, c.size)
        case MkvID.languageBCP47: bcp47 = Ebml.string(u, c.data, c.size)
        case MkvID.flagDefault: isDefault = n != 0
        case MkvID.flagForced: forced = n != 0
        case MkvID.flagEnabled: enabled = n != 0
        case MkvID.flagCommentary: commentary = n != 0
        case MkvID.flagHearingImpaired: hearingImpaired = n != 0
        case MkvID.defaultDuration: frameNs = n
        case MkvID.video: video = try Self.video(u, c)
        case MkvID.audio: audio = try Self.audio(u, c)
        case MkvID.contentEncodings: try encodings(u, c)
        case MkvID.blockAdditionMapping:
            var type = 0, extra: RemuxBytes?
            var w = MkvWalk(u, in: c)
            while let x = try w.next() {
                if x.id == MkvID.blockAddIDType { type = Ebml.uint(u, x.data, x.size) }
                else if x.id == MkvID.blockAddIDExtraData { extra = u.sub(x.data, x.end) }
            }
            // 'dvcC' / 'dvvC' / 'dvwC'
            if [0x64766343, 0x64767643, 0x64767743].contains(type), let extra { dolby = extra }
        default: break
        }
    }

    private static func video(_ u: RemuxBytes, _ c: MkvElement) throws -> Video {
        var v = Video()
        var w = MkvWalk(u, in: c)
        while let x = try w.next() {
            let n = Ebml.uint(u, x.data, min(x.size, 16))
            switch x.id {
            case MkvID.pixelWidth: v.width = n
            case MkvID.pixelHeight: v.height = n
            case MkvID.displayWidth: v.displayWidth = n
            case MkvID.displayHeight: v.displayHeight = n
            case MkvID.displayUnit: v.displayUnit = n
            case MkvID.colour:
                var col = Colour()
                var inner = MkvWalk(u, in: x)
                while let y = try inner.next() {
                    let k = Ebml.uint(u, y.data, min(y.size, 16))
                    switch y.id {
                    case MkvID.matrix: col.matrix = k
                    case MkvID.transfer: col.transfer = k
                    case MkvID.primaries: col.primaries = k
                    case MkvID.range: col.range = k
                    case MkvID.maxCLL: col.maxCLL = k
                    case MkvID.maxFALL: col.maxFALL = k
                    case MkvID.mastering:
                        var m = Mastering()
                        var z = MkvWalk(u, in: y)
                        while let e = try z.next() { m.values[e.id] = Ebml.float(u, e.data, e.size) }
                        col.mastering = m
                    default: break
                    }
                }
                v.colour = col
            default: break
            }
        }
        return v
    }

    private static func audio(_ u: RemuxBytes, _ c: MkvElement) throws -> Audio {
        var a = Audio()
        var w = MkvWalk(u, in: c)
        while let x = try w.next() {
            switch x.id {
            case MkvID.samplingFrequency: a.rate = RemuxMath.rounded(Ebml.float(u, x.data, x.size))
            case MkvID.outputSamplingFrequency: a.outRate = RemuxMath.rounded(Ebml.float(u, x.data, x.size))
            case MkvID.channels: a.channels = Ebml.uint(u, x.data, x.size)
            case MkvID.bitDepth: a.bits = Ebml.uint(u, x.data, x.size)
            default: break
            }
        }
        return a
    }

    private mutating func encodings(_ u: RemuxBytes, _ c: MkvElement) throws {
        var w = MkvWalk(u, in: c)
        while let ce = try w.next() {
            guard ce.id == MkvID.contentEncoding else { continue }
            var type = 0, algo = 0, settings: RemuxBytes?
            var inner = MkvWalk(u, in: ce)
            while let x = try inner.next() {
                if x.id == MkvID.contentEncodingType { type = Ebml.uint(u, x.data, x.size) }
                else if x.id == MkvID.contentCompression {
                    var deep = MkvWalk(u, in: x)
                    while let y = try deep.next() {
                        if y.id == MkvID.contentCompAlgo { algo = Ebml.uint(u, y.data, y.size) }
                        else if y.id == MkvID.contentCompSettings { settings = u.sub(y.data, y.end) }
                    }
                }
            }
            if type != 0 { encrypted = true }
            else if algo == 3 { strip = settings }
            else { zlib = true }
        }
    }

    /// 头部剥离的补回去
    func whole(_ frame: RemuxBytes) -> RemuxBytes {
        guard let strip, !strip.isEmpty else { return frame }
        return RemuxBytes(strip.array + frame.array)
    }
}

/// Cues 里的一条：什么时候、在哪个簇、簇里哪个位置（-1 = 没写）、多久（-1 = 没写）
struct MkvCue {
    var time: Int
    var cluster: Int
    var relative: Int
    var duration: Int

    /// 只留用得着的轨（图形字幕的索引常有十几万条）
    static func table(_ u: RemuxBytes, tracks: Set<Int>) throws -> [Int: [MkvCue]] {
        var by: [Int: [MkvCue]] = [:]
        var walk = MkvWalk(u)
        while let cp = try walk.next() {
            guard cp.id == MkvID.cuePoint, !cp.cut else { continue }
            var time = 0
            var found: [(Int, MkvCue)] = []
            var inner = MkvWalk(u, in: cp)
            while let c = try inner.next() {
                if c.id == MkvID.cueTime { time = Ebml.uint(u, c.data, c.size); continue }
                guard c.id == MkvID.cueTrackPositions else { continue }
                var track = 0, cue = MkvCue(time: 0, cluster: -1, relative: -1, duration: -1)
                var deep = MkvWalk(u, in: c)
                while let d = try deep.next() {
                    let v = Ebml.uint(u, d.data, min(d.size, 16))
                    switch d.id {
                    case MkvID.cueTrack: track = v
                    case MkvID.cueClusterPosition: cue.cluster = v
                    case MkvID.cueRelativePosition: cue.relative = v
                    case MkvID.cueDuration: cue.duration = v
                    default: break
                    }
                }
                if cue.cluster >= 0, tracks.contains(track) { found.append((track, cue)) }
            }
            for (track, cue) in found {
                by[track, default: []].append(MkvCue(time: time, cluster: cue.cluster, relative: cue.relative, duration: cue.duration))
            }
        }
        // 同一时刻同一个簇的保持原来的先后
        return by.mapValues { list in
            list.enumerated().sorted {
                ($0.element.time, $0.element.cluster, $0.offset) < ($1.element.time, $1.element.cluster, $1.offset)
            }.map(\.element)
        }
    }
}

/// 块头：轨道号、相对簇的时间、标志、数据从哪儿起
struct MkvBlockHead {
    var track: Int
    var relative: Int
    var flags: Int
    var data: Int

    init?(_ u: RemuxBytes, _ p: Int, _ end: Int) {
        guard let tv = Ebml.vint(u, p, end) else { return nil }
        let q = p + tv.length
        guard q + 3 <= end else { return nil }
        track = tv.value
        relative = Int(Int16(truncatingIfNeeded: u[q] << 8 | u[q + 1]))
        flags = u[q + 2]
        data = q + 3
    }

    /// 一个块里装了几帧（lacing）：每帧的 [起, 止)
    static func laces(_ u: RemuxBytes, _ p: Int, _ end: Int, _ flags: Int) throws -> [Range<Int>] {
        let bad = RemuxError.damaged("lacing"), mode = (flags >> 1) & 3
        if mode == 0 { return [p..<max(p, end)] }
        guard p < end else { throw bad }
        let n = u[p] + 1
        var q = p + 1
        var sizes: [Int] = []
        switch mode {
        case 1:
            for _ in 0..<n - 1 {
                var s = 0, b = 255
                while b == 255 {
                    guard q < end else { throw bad }
                    b = u[q]
                    q += 1
                    s += b
                }
                sizes.append(s)
            }
        case 3:
            var last = 0
            for i in 0..<n - 1 {
                guard let v = Ebml.vint(u, q, end) else { throw bad }
                q += v.length
                last = i == 0 ? v.value : last + v.value - ((1 << (7 * v.length - 1)) - 1)
                guard last >= 0, last <= end else { throw bad }
                sizes.append(last)
            }
        default:
            sizes = Array(repeating: max(0, end - q) / n, count: n - 1)
        }
        var out: [Range<Int>] = []
        for s in sizes {
            guard s >= 0, s <= end - q else { throw bad }
            out.append(q..<q + s)
            q += s
        }
        guard q <= end else { throw bad }
        out.append(q..<end)
        return out
    }
}

/// 整个块元素都在缓冲区里时用（探测、字幕）
struct MkvBlock {
    var track: Int
    var relative: Int
    /// BlockDuration，-1 = 没写
    var duration: Int
    var key: Bool
    var frames: [RemuxBytes]

    init?(_ u: RemuxBytes, _ el: MkvElement) throws {
        var blk: MkvElement? = el
        duration = -1
        var ref = false
        if el.id == MkvID.blockGroup {
            blk = nil
            var w = MkvWalk(u, in: el)
            while let c = try w.next() {
                if c.id == MkvID.block { blk = c }
                else if c.id == MkvID.blockDuration { duration = Ebml.uint(u, c.data, c.size) }
                else if c.id == MkvID.referenceBlock { ref = true }
            }
        }
        guard let b = blk, let h = MkvBlockHead(u, b.data, b.end) else { return nil }
        track = h.track
        relative = h.relative
        key = el.id == MkvID.simpleBlock ? h.flags & 0x80 != 0 : !ref
        frames = try MkvBlockHead.laces(u, h.data, b.end, h.flags).map { u.sub($0.lowerBound, $0.upperBound) }
    }
}
