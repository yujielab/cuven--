import Foundation

/// zlib 解压：MKV 里压过的字幕块用，一块几百字节。系统现成的（NSData.decompressed）只有苹果平台有，Linux 上测不了
enum RemuxInflate {
    private struct Broken: Error {}

    /// 一张霍夫曼表：每种长度几个码、按码序排的符号
    private struct Table {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int]

        init(_ lengths: ArraySlice<Int>) {
            for n in lengths { counts[n] += 1 }
            var offsets = [Int](repeating: 0, count: 17)
            for n in 1..<16 { offsets[n + 1] = offsets[n] + counts[n] }
            symbols = [Int](repeating: 0, count: lengths.count)
            for (s, n) in lengths.enumerated() where n > 0 { symbols[offsets[n]] = s; offsets[n] += 1 }
            counts[0] = 0
        }
    }

    private struct Reader {
        let b: RemuxBytes
        var position = 0
        var held = 0, bits = 0

        mutating func take(_ n: Int) throws -> Int {
            while bits < n {
                guard position < b.count else { throw Broken() }
                held |= b[position] << bits
                position += 1
                bits += 8
            }
            defer { held >>= n; bits -= n }
            return held & ((1 << n) - 1)
        }

        mutating func symbol(_ t: Table) throws -> Int {
            var code = 0, first = 0, index = 0
            for n in 1..<16 {
                code |= try take(1)
                let count = t.counts[n]
                if code - first < count { return t.symbols[index + code - first] }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            throw Broken()
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthBits = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                                       4097, 6145, 8193, 12289, 16385, 24577]
    private static let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
    private static let fixed = (Table(([Int](repeating: 8, count: 144) + [Int](repeating: 9, count: 112) + [Int](repeating: 7, count: 24)
                                       + [Int](repeating: 8, count: 8))[...]), Table([Int](repeating: 5, count: 30)[...]))

    /// nil = 坏的，或者解出来超过 limit（几十字节能解出几个 G）
    static func zlib(_ b: RemuxBytes, limit: Int = 4 << 20) -> RemuxBytes? {
        guard b.count >= 2, b[0] & 15 == 8, b.be(0, 2) % 31 == 0, b[1] & 0x20 == 0 else { return nil }
        var r = Reader(b: b, position: 2), out: [UInt8] = []
        do {
            while true {
                let last = try r.take(1)
                switch try r.take(2) {
                case 0:
                    (r.held, r.bits) = (0, 0)
                    let n = b[r.position] | b[r.position + 1] << 8
                    guard r.position + 4 + n <= b.count, n ^ 0xFFFF == b[r.position + 2] | b[r.position + 3] << 8, out.count + n <= limit else { return nil }
                    out += b.sub(r.position + 4, r.position + 4 + n).array
                    r.position += 4 + n
                case 1: try block(&r, &out, fixed.0, fixed.1, limit)
                case 2:
                    let literals = try r.take(5) + 257, distances = try r.take(5) + 1
                    var lengths = [Int](repeating: 0, count: 19)
                    for i in 0..<(try r.take(4) + 4) { lengths[order[i]] = try r.take(3) }
                    let codes = Table(lengths[...])
                    lengths = []
                    while lengths.count < literals + distances {
                        let s = try r.symbol(codes)
                        switch s {
                        case 16:
                            guard let p = lengths.last else { return nil }
                            lengths += [Int](repeating: p, count: try r.take(2) + 3)
                        case 17: lengths += [Int](repeating: 0, count: try r.take(3) + 3)
                        case 18: lengths += [Int](repeating: 0, count: try r.take(7) + 11)
                        default: lengths.append(s)
                        }
                    }
                    guard lengths.count == literals + distances else { return nil }
                    try block(&r, &out, Table(lengths[..<literals]), Table(lengths[literals...]), limit)
                default: return nil
                }
                if last == 1 { break }
            }
        } catch { return nil }
        // 末尾四个字节是 Adler-32
        var x = 1, y = 0
        for c in out { x = (x + Int(c)) % 65521; y = (y + x) % 65521 }
        let end = r.position - r.bits / 8
        return end + 4 <= b.count && b.be(end, 4) == y << 16 | x ? RemuxBytes(out) : nil
    }

    private static func block(_ r: inout Reader, _ out: inout [UInt8], _ literals: Table, _ distances: Table, _ limit: Int) throws {
        while true {
            let s = try r.symbol(literals)
            if s < 256 {
                guard out.count < limit else { throw Broken() }
                out.append(UInt8(s))
                continue
            }
            if s == 256 { return }
            guard s - 257 < lengthBase.count else { throw Broken() }
            let n = lengthBase[s - 257] + (try r.take(lengthBits[s - 257])), d = try r.symbol(distances)
            guard d < distanceBase.count else { throw Broken() }
            let back = distanceBase[d] + (try r.take(max(0, d / 2 - 1)))
            guard back <= out.count, out.count + n <= limit else { throw Broken() }
            for _ in 0..<n { out.append(out[out.count - back]) }
        }
    }
}
