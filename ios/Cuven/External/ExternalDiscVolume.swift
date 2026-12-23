import Foundation

/// 镜像里的一截：从第几个字节起，多少个
struct DiscExtent: Codable, Equatable, Sendable {
    var at: Int64
    var count: Int64
    var end: Int64 { at + count }

    /// 接在后面：挨着的并成一截
    static func join(_ l: [DiscExtent]) -> [DiscExtent] {
        l.reduce(into: []) { out, e in
            guard e.count > 0 else { return }
            if let last = out.last, last.end == e.at { out[out.count - 1].count += e.count } else { out.append(e) }
        }
    }
}

/// 从镜像里读来的一小块。照哪个位置取都行，超出去的是 0：镜像坏了只会认不出来，不会读到外面去
struct DiscData: Sendable {
    let b: [UInt8]
    init<S: Sequence>(_ d: S) where S.Element == UInt8 { b = [UInt8](d) }

    var count: Int { b.count }
    subscript(_ i: Int) -> Int { i >= 0 && i < b.count ? Int(b[i]) : 0 }
    /// 低位在前（文件系统）
    func le(_ i: Int, _ n: Int) -> Int { (0..<n).reversed().reduce(0) { $0 << 8 | self[i + $1] } }
    /// 高位在前（蓝光、DVD 自己的那些表）
    func be(_ i: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 << 8 | self[i + $1] } }
    func text(_ i: Int, _ n: Int) -> String { String(decoding: part(i, n).b.prefix { $0 != 0 }, as: UTF8.self) }
    func part(_ i: Int, _ n: Int) -> DiscData {
        let from = min(max(0, i), b.count)
        return DiscData(b[from..<min(b.count, from + max(0, n))])
    }
    /// UTF-16，高位在前
    func wide(_ i: Int, _ n: Int) -> String { String(decoding: stride(from: i, to: i + n - 1, by: 2).map { UInt16(truncatingIfNeeded: be($0, 2)) }, as: UTF16.self) }
}

/// 从镜像里零零碎碎地读：一次多取一些留着，挨着的不再问第二趟（网盘上问一趟就是半秒）
actor DiscBytes {
    /// 大到装得下一张 4K 原盘的整个目录（两兆多）；手上最多留多少
    private static let window: Int64 = 5 << 19, most = 64 << 20
    /// 认一张盘最多取多少：再多的是坏的，或者有人存心做的
    private static let limit: Int64 = 160 << 20
    private let file: ExternalFileReader
    private var held: [(at: Int64, data: Data)] = []
    private var got: Int64 = 0

    let size: Int64

    /// 开头那半兆，打开文件时已经读回来了
    init(_ file: ExternalFileReader, head: Data) {
        self.file = file
        size = file.size
        held = [(0, head)]
    }

    func read(_ at: Int64, _ count: Int) async throws -> DiscData {
        guard at >= 0, count >= 0, at + Int64(count) <= size else { throw ExternalError.unsupported("disc: out of range") }
        if let d = look(at, count) { return d }
        let from = at & ~0xFFFF
        try await take(from..<min(size, max(at + Int64(count), from + Self.window)))
        guard let d = look(at, count) else { throw ExternalError.badResponse }
        return d
    }

    /// 马上要读的好几处：挨得近的并成一次，几次一起去
    func fetch(_ list: [DiscExtent]) async throws {
        var runs: [Range<Int64>] = []
        for e in list.filter({ $0.at >= 0 && $0.count > 0 && $0.end <= size && look($0.at, Int($0.count)) == nil }).sorted(by: { $0.at < $1.at }) {
            if let last = runs.last, e.at - last.upperBound < 256 << 10, max(e.end, last.upperBound) - last.lowerBound <= 4 << 20 {
                runs[runs.count - 1] = last.lowerBound..<max(e.end, last.upperBound)
            } else { runs.append(e.at..<e.end) }
        }
        for from in stride(from: 0, to: runs.count, by: 3) {
            try await withThrowingTaskGroup(of: Void.self) { g in
                for r in runs[from..<min(runs.count, from + 3)] { g.addTask { try await self.take(r) } }
                try await g.waitForAll()
            }
        }
    }

    private func take(_ r: Range<Int64>) async throws {
        got += r.upperBound - r.lowerBound
        guard got <= Self.limit else { throw ExternalError.unsupported("disc: too much to read") }
        let d = try await file.read(r)
        guard Int64(d.count) == r.upperBound - r.lowerBound else { throw ExternalError.badResponse }
        held.append((r.lowerBound, d))
        while held.count > 2, held.reduce(0, { $0 + $1.data.count }) > Self.most { held.remove(at: 1) }
    }

    private func look(_ at: Int64, _ count: Int) -> DiscData? {
        guard let w = held.last(where: { $0.at <= at && at + Int64(count) <= $0.at + Int64($0.data.count) }) else { return nil }
        let from = w.data.startIndex + Int(at - w.at)
        return DiscData(w.data[from..<from + count])
    }
}

/// 光盘镜像里的文件系统（UDF：DVD 是 1.02，蓝光是 2.50，目录另放在一个 metadata 分区里）。
/// 只看有哪些文件、每个在镜像的哪几截。照 ECMA-167 和 OSTA UDF 写的
struct DiscVolume: Sendable {
    fileprivate struct Place: Sendable { var block: Int; var part: Int }
    struct Entry: Sendable {
        var name: String
        var isFolder: Bool
        fileprivate var place: Place
    }
    struct Node: Sendable {
        var isFolder: Bool
        var size: Int64
        var extents: [DiscExtent]
        /// 小文件、小目录的内容就写在描述里
        fileprivate var inside: DiscData?
    }

    /// 分区：从第几个扇区起的一整块；或者（metadata）自己也是一个文件，散在几截里
    private enum Part: Sendable { case plain(Int64), file([DiscExtent]) }

    private static let sector: Int64 = 2048
    private static let bad = ExternalError.unsupported("disc: no file system")

    let bytes: DiscBytes
    private var parts: [Part] = []
    private var top = Place(block: 0, part: 0)

    /// 是不是光盘镜像：16 扇区起写着用的是哪种文件系统
    static func isImage(_ head: Data) -> Bool {
        let d = DiscData(head.prefix(24 * 2048))
        return (16..<24).contains { ["BEA01", "NSR02", "NSR03", "TEA01", "CD001"].contains(d.text($0 * 2048 + 1, 5)) }
    }

    /// 认不出来的当没有；断网、取消了的照样往外抛：不然会说成「不支持这种格式」，认到一半的还会被当成认全了存下来
    static func maybe<T>(_ f: () async throws -> T) async throws -> T? {
        do { return try await f() } catch ExternalError.unsupported { return nil }
    }

    /// 卷的描述：每样留编号最大的那一份
    private struct Marks {
        var starts: [Int: Int64] = [:]
        var volume: DiscData?
        private var turn = -1
        var isWhole: Bool { volume != nil && !starts.isEmpty }

        mutating func take(_ d: DiscData, at sector: Int) {
            guard DiscVolume.tag(d) != nil, d.le(12, 4) == sector else { return }
            switch d.le(0, 2) {
            case 5: starts[d.le(22, 2)] = Int64(d.le(188, 4))
            case 6 where d.le(16, 4) > turn: (volume, turn) = (d, d.le(16, 4))
            default: break
            }
        }
    }

    init(_ bytes: DiscBytes) async throws {
        self.bytes = bytes
        var marks = Marks()
        // 多半就在开头那半兆里；不在的照 256 扇区（或者末尾）的锚点去找
        for s in 17..<256 where Int64(s + 1) * Self.sector <= bytes.size { marks.take(try await bytes.read(Int64(s) * Self.sector, 2048), at: s) }
        if !marks.isWhole {
            let last = Int(bytes.size / Self.sector) - 1
            for a in [256, last, last - 256] where a > 255 && !marks.isWhole {
                guard let d = try await Self.maybe({ try await bytes.read(Int64(a) * Self.sector, 512) }), Self.tag(d) == 2 else { continue }
                for i in [16, 24] where !marks.isWhole {
                    let n = min(64, d.le(i, 4) / 2048), from = d.le(i + 4, 4)
                    for s in from..<from + n { if let x = try await Self.maybe({ try await bytes.read(Int64(s) * Self.sector, 2048) }) { marks.take(x, at: s) } }
                }
            }
        }
        guard let v = marks.volume, marks.isWhole, v.le(212, 4) == 2048 else { throw Self.bad }
        var table: [Part] = [], at = 440
        for _ in 0..<min(8, v.le(268, 4)) {
            let kind = v[at], length = v[at + 1], number = v.le(at + (kind == 1 ? 4 : 38), 2)
            guard length >= 6, let start = marks.starts[number] else { throw Self.bad }
            if kind == 2, v.text(at + 5, 23).contains("Metadata") {
                // 它自己的描述在外面那个分区里。正的那份读不出来就用备份的
                parts = [.plain(start)]
                let outside = self
                var found: Node?
                for i in [40, 44] where found == nil {
                    let p = Place(block: v.le(at + i, 4), part: 0)
                    found = try await Self.maybe { try await outside.node(try await outside.block(p, 2048), part: 0) }
                }
                guard let found else { throw Self.bad }
                table.append(.file(found.extents))
            } else { table.append(.plain(start)) }
            at += length
        }
        parts = table
        let set = try await block(Place(block: v.le(252, 4), part: v.le(256, 2)), 512)
        guard Self.tag(set) == 256 else { throw Self.bad }
        top = Self.place(set, 400)
    }

    // MARK: 目录、文件

    func root() async throws -> [Entry] { try await list(top) }

    func list(_ e: Entry) async throws -> [Entry] { try await list(e.place) }

    func node(_ e: Entry) async throws -> Node { try await node(try await block(e.place, 2048), part: e.place.part) }

    /// 小文件的全部内容
    func data(_ n: Node, most: Int = 8 << 20) async throws -> DiscData {
        if let d = n.inside { return d }
        guard n.size <= Int64(most) else { throw ExternalError.unsupported("disc: too big") }
        if n.extents.count == 1 { return try await bytes.read(n.extents[0].at, Int(n.extents[0].count)) }
        var out: [UInt8] = []
        for e in n.extents {
            let d = try await bytes.read(e.at, Int(e.count))
            out += d.b
        }
        return DiscData(out)
    }

    private func list(_ p: Place) async throws -> [Entry] {
        let n = try await node(try await block(p, 2048), part: p.part)
        guard n.isFolder else { return [] }
        let d = try await data(n)
        var out: [Entry] = [], at = 0
        while at + 38 <= d.count, d.le(at, 2) == 257, out.count < 10_000 {
            let flags = d[at + 18], long = d[at + 19], more = d.le(at + 36, 2), from = at + 38 + more
            // 指回上一层的、删掉了的不算
            if flags & 0x0C == 0, long > 1 {
                let name = d[from] == 16 ? d.wide(from + 1, long - 1) : String(String.UnicodeScalarView((1..<long).compactMap { UnicodeScalar(d[from + $0]) }))
                out.append(Entry(name: name, isFolder: flags & 2 != 0, place: Self.place(d, at + 20)))
            }
            at += (38 + more + long + 3) & ~3
        }
        return out
    }

    // MARK: 描述

    /// 描述的头：第几种；头自己的校验和对不上的不认
    private static func tag(_ d: DiscData) -> Int? {
        let sum = (0..<16).reduce(0) { $1 == 4 ? $0 : $0 + d[$1] }
        return d.count >= 16 && sum & 0xFF == d[4] && d.le(0, 2) != 0 ? d.le(0, 2) : nil
    }

    /// 「长的分配描述」里写的位置
    private static func place(_ d: DiscData, _ i: Int) -> Place { Place(block: d.le(i + 4, 4), part: d.le(i + 8, 2)) }

    private func block(_ p: Place, _ count: Int) async throws -> DiscData {
        guard let e = span(p.block, p.part, Int64(count))?.first, e.count == Int64(count) else { throw Self.bad }
        return try await bytes.read(e.at, count)
    }

    /// 分区里的一段在镜像的哪儿
    private func span(_ block: Int, _ part: Int, _ count: Int64) -> [DiscExtent]? {
        guard parts.indices.contains(part) else { return nil }
        switch parts[part] {
        case .plain(let start):
            return [DiscExtent(at: (start + Int64(block)) * Self.sector, count: count)]
        case .file(let list):
            var skip = Int64(block) * Self.sector, left = count, out: [DiscExtent] = []
            for e in list where left > 0 {
                if skip >= e.count { skip -= e.count; continue }
                let n = min(left, e.count - skip)
                out.append(DiscExtent(at: e.at + skip, count: n))
                (skip, left) = (0, left - n)
            }
            return left == 0 ? out : nil
        }
    }

    /// 一个文件（目录也是）：多大、在哪几截
    private func node(_ d: DiscData, part: Int) async throws -> Node {
        let kind = Self.tag(d), long = kind == 266
        guard kind == 261 || long else { throw Self.bad }
        let size = Int64(d.le(56, 8)), form = d.le(34, 2) & 7, from = (long ? 216 : 176) + d.le(long ? 208 : 168, 4), used = d.le(long ? 212 : 172, 4)
        guard size >= 0, size <= bytes.size else { throw Self.bad }
        var out = Node(isFolder: d[27] == 4, size: size, extents: [])
        if form == 3 {
            let inside = d.part(from, min(used, Int(min(size, 2048))))
            (out.inside, out.size) = (inside, Int64(inside.count))
            return out
        }
        // 短的只写位置（和描述在同一个分区），长的写明哪个分区
        let step = [8, 16, 20][min(2, form)]
        var table = d, i = from, end = from + used, left = size, hops = 0
        while left > 0, i + step <= end {
            let raw = table.le(i, 4), type = raw >> 30, n = Int64(raw & 0x3FFF_FFFF)
            let p = form == 0 ? Place(block: table.le(i + 4, 4), part: part) : form == 1 ? Self.place(table, i) : Place(block: table.le(i + 12, 4), part: table.le(i + 16, 2))
            i += step
            if n == 0 { break }
            if type == 3 {
                // 一块里写不下，接在别处
                hops += 1
                try Task.checkCancellation()
                guard hops < 400, out.extents.count < 20_000 else { throw Self.bad }
                table = try await block(p, 2048)
                guard Self.tag(table) == 258 else { throw Self.bad }
                (i, end) = (24, 24 + table.le(20, 4))
                continue
            }
            guard type == 0, let s = span(p.block, p.part, min(n, left)) else { throw Self.bad }
            out.extents += s
            left -= min(n, left)
        }
        guard left <= 0 else { throw Self.bad }
        out.extents = DiscExtent.join(out.extents)
        return out
    }
}
