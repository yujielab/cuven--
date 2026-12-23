import CryptoKit
import Foundation

/// 一个库「最新加入」的头一截在 Cuven Max Cloud 上的样子（用户 2026-12-23「因为库很大很大所以要用高明的方法尽量储存少的信息和内容，达到相同的效果」）。
/// 片名、海报、字标是公开的资料，片库服务按 TMDB 编号只有一份：这里只记有哪几部、怎么排，三百部一千五百字节上下。
/// 服务器没写编号、靠片名也认不出来的，才带片名和年份。
/// 写法和后台说好了的（watch/ 的 ServerPool），改了两边就对不上
struct ExternalPoolList: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        /// 服务器上的编号
        var key: String
        var show = false
        /// TMDB 编号。byName：靠片名认出来的，只拿来补封面和字标
        var tmdb: Int?
        var byName = false
        /// 没有编号的才有这三样
        var title: String?
        var year: Int?
        var poster = false
    }

    /// 最多这么多条；对不对得上看前这么多条（top）
    static let most = 300, head = 60
    private static let limit: UInt64 = 1 << 53

    let items: [Item]

    /// 不合写法的那几条不要：编号写得怪的、重了的，没有编号又没有片名的
    init(_ list: [Item]) {
        var seen = Set<String>(), out: [Item] = []
        for var i in list where Self.isKey(i.key) && out.count < Self.most {
            if let n = i.tmdb, n > 0, UInt64(n) < Self.limit {
                (i.title, i.year, i.poster) = (nil, nil, false)
            } else {
                (i.tmdb, i.byName, i.title, i.year) = (nil, false, Self.clean(i.title), i.year.flatMap { (1...9999).contains($0) ? $0 : nil })
                guard i.title != nil else { continue }
            }
            if seen.insert(i.key).inserted { out.append(i) }
        }
        items = out
    }

    /// 前 60 条的编号算出来的 8 个字：和云端的一样就不用再交
    var top: String { Self.top(items.map(\.key)) }

    static func top(_ keys: [String]) -> String {
        SHA256.hash(data: Data(keys.prefix(head).joined(separator: ",").utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 写

    var text: String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    var data: Data {
        var d = Data([1])
        func put(_ n: UInt64) {
            var n = n
            while n > 0x7f { d.append(UInt8(n & 0x7f) | 0x80); n >>= 7 }
            d.append(UInt8(n))
        }
        func bits(_ on: (Item) -> Bool) {
            var b = [UInt8](repeating: 0, count: (items.count + 7) / 8)
            for (i, x) in items.enumerated() where on(x) { b[i >> 3] |= 1 << UInt8(i & 7) }
            d.append(contentsOf: b)
        }
        put(UInt64(items.count))
        let keys = items.map(\.key), numbers = keys.compactMap(Self.decimal)
        if numbers.count == keys.count {
            d.append(0)
            var last: Int64 = 0
            for n in numbers {
                let step = n - last
                put(UInt64(bitPattern: (step << 1) ^ (step >> 63)))
                last = n
            }
        } else if keys.allSatisfy(Self.isHex) {
            d.append(1)
            for k in keys { d.append(contentsOf: Self.bytes(k)) }
        } else {
            d.append(2)
            for k in keys { put(UInt64(k.utf8.count)); d.append(contentsOf: k.utf8) }
        }
        bits(\.show)
        for i in items { put(UInt64(i.tmdb ?? 0)) }
        bits(\.byName)
        for i in items where i.tmdb == nil {
            put(UInt64(i.year ?? 0))
            d.append(i.poster ? 1 : 0)
            let t = Array((i.title ?? "").utf8)
            put(UInt64(t.count))
            d.append(contentsOf: t)
        }
        return d
    }

    // MARK: 读

    init?(text: String) {
        var t = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.utf8.count % 4 != 0 { t += "=" }
        guard text.utf8.count <= 400_000, let d = Data(base64Encoded: t) else { return nil }
        self.init(data: d)
    }

    /// 有一处不对就整个不要：别人交的，照不对的读下去不知道会读出什么
    init?(data: Data) {
        var r = Reader(bytes: [UInt8](data))
        guard r.byte() == 1, let n = r.number(), n <= UInt64(Self.most), let how = r.byte() else { return nil }
        let count = Int(n)
        var out: [Item] = [], last: Int64 = 0
        for _ in 0..<count {
            var key: String?
            switch how {
            case 0:
                guard let z = r.number(), z < Self.limit << 2 else { return nil }
                last += Int64(z >> 1) ^ -Int64(z & 1)
                key = last >= 0 && last < Int64(Self.limit) ? String(last) : nil
            case 1: key = r.take(16).map { $0.map { String(format: "%02x", $0) }.joined() }
            case 2: key = r.number().flatMap { $0 <= 64 ? r.take(Int($0)) : nil }.flatMap { String(bytes: $0, encoding: .utf8) }
            default: return nil
            }
            guard let key, Self.isKey(key) else { return nil }
            out.append(Item(key: key))
        }
        guard Set(out.map(\.key)).count == count, let shows = r.take((count + 7) / 8) else { return nil }
        for i in out.indices {
            guard let m = r.number(), m < Self.limit else { return nil }
            out[i].show = shows[i >> 3] >> UInt8(i & 7) & 1 == 1
            out[i].tmdb = m > 0 ? Int(m) : nil
        }
        guard let named = r.take((count + 7) / 8) else { return nil }
        for i in out.indices {
            out[i].byName = named[i >> 3] >> UInt8(i & 7) & 1 == 1
            guard out[i].tmdb == nil else { continue }
            guard !out[i].byName, let year = r.number(), let poster = r.byte(), poster <= 1, let size = r.number(), (1...600).contains(size),
                  let title = r.take(Int(size)).flatMap({ String(bytes: $0, encoding: .utf8) }), let plain = Self.clean(title) else { return nil }
            (out[i].title, out[i].year, out[i].poster) = (plain, (1...9999).contains(year) ? Int(year) : nil, poster == 1)
        }
        guard r.isDone else { return nil }
        items = out
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0
        var isDone: Bool { at == bytes.count }

        mutating func byte() -> UInt8? {
            guard at < bytes.count else { return nil }
            at += 1
            return bytes[at - 1]
        }

        mutating func take(_ n: Int) -> [UInt8]? {
            guard n >= 0, n <= bytes.count - at else { return nil }
            at += n
            return Array(bytes[(at - n)..<at])
        }

        /// 7 位一组、低位在前。超过 63 位的不认
        mutating func number() -> UInt64? {
            var n: UInt64 = 0
            for shift in stride(from: 0, to: 63, by: 7) {
                guard let b = byte() else { return nil }
                n |= UInt64(b & 0x7f) << UInt64(shift)
                if b < 0x80 { return n }
            }
            return nil
        }
    }

    // MARK: 编号、片名

    /// 媒体服务器上的编号：字母、数字、横线（后台也这样认）
    static func isKey(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) || $0 == 0x2d }
    }

    /// 写回去一字不差的十进制数
    private static func decimal(_ s: String) -> Int64? { Int64(s).flatMap { $0 >= 0 && $0 < Int64(limit) && String($0) == s ? $0 : nil } }

    private static func isHex(_ s: String) -> Bool { s.utf8.count == 32 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) } }

    private static func bytes(_ hex: String) -> [UInt8] {
        let n = hex.utf8.map { $0 < 0x3a ? $0 - 0x30 : $0 - 0x57 }
        return stride(from: 0, to: n.count - 1, by: 2).map { n[$0] << 4 | n[$0 + 1] }
    }

    /// 控制字符去掉；太长的截在一个字的边上。空的是 nil
    private static func clean(_ s: String?) -> String? {
        guard let s else { return nil }
        var out = String.UnicodeScalarView(), size = 0
        for c in s.unicodeScalars where c.properties.generalCategory != .control {
            size += String(c).utf8.count
            if size > 600 { break }
            out.append(c)
        }
        let t = String(out).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// 存在本机也用这个写法：一百多部一行字
extension ExternalPoolList: Codable {
    init(from decoder: Decoder) throws { self = ExternalPoolList(text: try decoder.singleValueContainer().decode(String.self)) ?? ExternalPoolList([]) }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(text)
    }
}
