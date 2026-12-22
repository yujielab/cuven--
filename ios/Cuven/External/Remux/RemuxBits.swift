import Foundation

/// 一截字节，下标从 0 起；越界读到 0（长度字段都是文件里写的，信不过）。
/// 只用在文件头、参数集、字幕这类小东西上，整段视频不走它
struct RemuxBytes: Equatable, Sendable {
    private let raw: [UInt8]
    private let lo: Int
    let count: Int

    init(_ a: [UInt8]) { raw = a; lo = 0; count = a.count }
    init(_ d: Data) { self.init([UInt8](d)) }
    private init(raw: [UInt8], lo: Int, count: Int) { self.raw = raw; self.lo = lo; self.count = count }

    var isEmpty: Bool { count == 0 }
    var array: [UInt8] { count == raw.count ? raw : Array(raw[lo..<lo + count]) }
    var data: Data { Data(array) }

    /// 给 Int：拼位、比较时不用到处转
    subscript(_ i: Int) -> Int { i >= 0 && i < count ? Int(raw[lo + i]) : 0 }

    /// [a, b)，超出的截掉
    func sub(_ a: Int, _ b: Int) -> RemuxBytes {
        let from = min(max(0, a), count), to = min(max(from, b), count)
        return RemuxBytes(raw: raw, lo: lo + from, count: to - from)
    }

    func from(_ a: Int) -> RemuxBytes { sub(a, count) }

    /// 大端无符号整数，n ≤ 7
    func be(_ p: Int, _ n: Int) -> Int {
        var v = 0
        for i in 0..<max(0, n) { v = v << 8 | self[p + i] }
        return v
    }

    static func == (a: RemuxBytes, b: RemuxBytes) -> Bool {
        a.count == b.count && a.raw[a.lo..<a.lo + a.count] == b.raw[b.lo..<b.lo + b.count]
    }
}

/// 数字上和 Worker 对齐的几样：那边全是双精度，差一个单位时间戳就对不上
enum RemuxMath {
    /// JS 的 Math.round：.5 一律往正方向
    static func round(_ x: Double) -> Double {
        let f = x.rounded(.down)
        return x - f >= 0.5 ? f + 1 : f
    }

    /// 双精度 → 整数。封顶在 9e15：再大的数那边也不准了，后面几个加起来、乘个时基也不会溢出
    static func int(_ x: Double) -> Int {
        guard x.isFinite else { return 0 }
        return Int(min(max(x, -9e15), 9e15))
    }

    static func rounded(_ x: Double) -> Int { int(round(x)) }

    /// JS 的 toFixed(3)：正好在中间的往上进（printf 是进到偶数）。只给非负数用
    static func fixed3(_ x: Double) -> String {
        guard x.isFinite, x > 0, x < 1e12 else { return "0.000" }
        let f = (x * 1000).rounded(.down)
        // 乘完再比会先舍入一次；这样一步算出来的差，正负是准的
        let n = Int((-f - 0.5).addingProduct(x, 1000) >= 0 ? f + 1 : f), tail = String(n % 1000)
        return "\(n / 1000)." + String(repeating: "0", count: 3 - tail.count) + tail
    }
}

/// 位读取，高位在前；读过头就抛
struct RemuxBitReader {
    private let b: RemuxBytes
    private(set) var position: Int
    let end: Int

    init(_ bytes: RemuxBytes, from: Int = 0, to: Int? = nil) {
        b = bytes
        position = max(0, from) * 8
        end = max(0, min(to ?? bytes.count, bytes.count)) * 8
    }

    var left: Int { end - position }
    var aligned: Bool { position & 7 == 0 }

    /// n ≤ 32
    mutating func u(_ n: Int) throws -> Int {
        guard n >= 0, position + n <= end else { throw RemuxError.damaged("bits") }
        var v = 0, need = n
        while need > 0 {
            let have = 8 - (position & 7), take = min(have, need)
            v = v << take | (b[position >> 3] >> (have - take)) & ((1 << take) - 1)
            position += take
            need -= take
        }
        return v
    }

    mutating func flag() throws -> Bool { try u(1) == 1 }

    mutating func skip(_ n: Int) throws {
        guard n >= 0, position + n <= end else { throw RemuxError.damaged("bits") }
        position += n
    }

    mutating func ue() throws -> Int {
        var z = 0
        while try u(1) == 0 {
            z += 1
            if z > 31 { throw RemuxError.damaged("exp-golomb") }
        }
        return z > 0 ? (1 << z) - 1 + (try u(z)) : 0
    }

    mutating func se() throws -> Int {
        let k = try ue()
        return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
    }
}

struct RemuxBitWriter {
    private(set) var bytes: [UInt8] = []
    private var current = 0
    private var filled = 0

    var aligned: Bool { filled == 0 }

    mutating func bit(_ b: Int) {
        current = current << 1 | (b & 1)
        filled += 1
        if filled == 8 {
            bytes.append(UInt8(truncatingIfNeeded: current))
            current = 0
            filled = 0
        }
    }

    /// 只写低 n 位（有符号字段直接传负数，低位就是补码）
    mutating func u(_ n: Int, _ v: Int) {
        var i = n - 1
        while i >= 0 { bit(i < 63 ? v >> i : (v < 0 ? 1 : 0)); i -= 1 }
    }

    mutating func ue(_ v: Int) {
        let x = v + 1
        var len = 0
        while len < 40, 1 << (len + 1) <= x { len += 1 }
        u(len, 0)
        u(len + 1, x)
    }

    mutating func se(_ v: Int) { ue(v <= 0 ? -2 * v : 2 * v - 1) }
    mutating func align() { while filled > 0 { bit(0) } }
}

/// CRC-32/MPEG-2：杜比 RPU 末尾那四个字节
enum RemuxCRC {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i) << 24
        for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        return c
    }

    static func crc32(_ b: ArraySlice<UInt8>) -> Int {
        var c: UInt32 = 0xFFFF_FFFF
        for x in b { c = (c << 8) ^ table[Int((c >> 24) ^ UInt32(x))] }
        return Int(c)
    }
}

/// NAL 单元的几件通用的事
enum RemuxNal {
    /// 去掉防竞争字节（00 00 03）
    static func unescape(_ b: RemuxBytes) -> RemuxBytes {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var zeros = 0
        for i in 0..<b.count {
            let x = b[i]
            if zeros >= 2, x == 3 { zeros = 0; continue }
            out.append(UInt8(x))
            zeros = x == 0 ? zeros + 1 : 0
        }
        return RemuxBytes(out)
    }

    static func escape(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count + b.count / 64 + 8)
        var zeros = 0
        for x in b {
            if zeros >= 2, x <= 3 { out.append(3); zeros = 0 }
            out.append(x)
            zeros = x == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// 按这个前缀宽度能把整帧切干净（每个 NAL 头的禁止位为 0），才算长度前缀
    static func lengthsFit(_ f: RemuxBytes, _ width: Int) -> Bool {
        guard (1...4).contains(width) else { return false }
        var p = 0, n = 0
        while p < f.count {
            if p + width > f.count { return false }
            let len = f.be(p, width)
            p += width
            if len < 1 || p + len > f.count || f[p] & 0x80 != 0 { return false }
            p += len
            n += 1
        }
        return n > 0
    }

    /// 帧以起始码开头
    static func looksAnnexB(_ f: RemuxBytes) -> Bool {
        f.count > 4 && f[0] == 0 && f[1] == 0 && (f[2] == 1 || (f[2] == 0 && f[3] == 1))
    }

    /// Annex B → 各 NAL 的位置（不含起始码，去掉末尾补的 0）
    static func annexB(_ b: UnsafeRawBufferPointer) -> [Range<Int>] {
        var out: [Range<Int>] = []
        let n = b.count
        var i = 0, start = -1
        func close(_ to: Int) {
            var e = to
            while e > start, b[e - 1] == 0 { e -= 1 }
            if e > start { out.append(start..<e) }
        }
        while i + 2 < n {
            // 第三个字节大于 1 的，这三个位置都不会是起始码的头
            if b[i + 2] > 1 { i += 3; continue }
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 { close(i) }
                i += 3
                start = i
                continue
            }
            i += 1
        }
        if start >= 0 { close(n) }
        return out
    }

    /// 一帧 → 各 NAL（不含前缀 / 起始码）
    static func units(_ f: RemuxBytes, _ width: Int, annexB isAnnexB: Bool) -> [RemuxBytes] {
        if isAnnexB {
            let a = f.array
            return a.withUnsafeBytes { annexB($0) }.map { f.sub($0.lowerBound, $0.upperBound) }
        }
        var out: [RemuxBytes] = []
        var p = 0
        while p + width <= f.count {
            let len = f.be(p, width)
            p += width
            if len < 1 || p + len > f.count { break }
            out.append(f.sub(p, p + len))
            p += len
        }
        return out
    }
}
