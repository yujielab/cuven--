import Foundation

/// 攒视频样本的内存，自己管：前面留出写 moof 的地方，拼好的分片整块交出去，不用再拷一遍
final class RemuxPool {
    /// 约五百个样本的 moof 放得下；真放不下就老老实实拼一次
    private static let room = 8192

    private var base: UnsafeMutableRawPointer?
    private var capacity = 0
    private let initial: Int
    private(set) var count = 0

    /// 最多先要一片（6MB）加上几帧没定下来的：不够了再加，得连旧的一起占着搬一遍。没用到的那截不占内存
    init(expected: Int) { initial = max(256 << 10, min(expected, RemuxSegment.fragmentBytes + 4 << 20)) }

    deinit { free(base) }

    /// 腾出再放 more 个字节的地方
    private func grow(_ more: Int) throws -> UnsafeMutableRawPointer {
        if let base, count + more <= capacity { return base }
        let n = max(count + more, base == nil ? initial : capacity + capacity / 2)
        guard let p = realloc(base, Self.room + n) else { throw RemuxError.damaged("memory") }
        base = p
        capacity = n
        return p
    }

    func append(_ b: UnsafeRawBufferPointer) throws {
        guard let from = b.baseAddress, b.count > 0 else { return }
        memcpy(try grow(b.count) + Self.room + count, from, b.count)
        count += b.count
    }

    func append(_ b: [UInt8]) throws { try b.withUnsafeBytes { try append($0) } }

    /// 前 n 个字节，前面加上 header、后面加上 tail，交出去；剩下的挪进一块新的接着攒
    func take(_ n: Int, header: [UInt8], tail: [UInt8]) throws -> Data {
        let rest = RemuxPool(expected: initial), left = max(0, count - n)
        if left > 0, let base { try rest.append(UnsafeRawBufferPointer(start: base + Self.room + n, count: left)) }
        count -= left
        try append(tail)
        let old = try grow(0), used = count
        (base, capacity, count) = (rest.base, rest.capacity, rest.count)
        rest.base = nil
        guard header.count <= Self.room else {
            defer { free(old) }
            return Data(header) + Data(bytes: old + Self.room, count: used)
        }
        let lead = Self.room - header.count
        header.withUnsafeBytes { if let from = $0.baseAddress { memcpy(old + lead, from, header.count) } }
        return Data(bytesNoCopy: old + lead, count: header.count + used, deallocator: .custom { p, _ in free(p - lead) })
    }
}

/// 视频：显示时刻吸到帧网格上，解码时刻 = 第 (j − 重排深度) 小的显示时刻（不够时按帧长往前推）
final class RemuxPicture {
    private struct Sample { var pts: Int; var key: Bool; var size: Int }

    private let v: RemuxIndex.Video
    private let strip: [UInt8]
    private let depth: Int
    private let ticks: Int
    private let anchor: Int
    private let pool: RemuxPool
    private var sorted: [Int] = []
    private var pending: [Sample] = []
    private var emitted = 0
    private var last: Int?
    /// 相邻帧的 RPU 常常逐字节相同：改过的记着，不重算
    private var memo: (raw: [UInt8], out: [UInt8])?

    init(_ v: RemuxIndex.Video, expected: Int) {
        self.v = v
        strip = v.strip.map { [UInt8]($0) } ?? []
        depth = max(0, v.reorder)
        let fps = v.fps ?? 0
        ticks = v.frameTicks > 0 ? v.frameTicks : fps > 0 ? max(1, RemuxMath.rounded(Double(v.timescale) / fps)) : 3750
        anchor = RemuxMath.rounded(v.anchor * Double(v.timescale) / 1e9)
        pool = RemuxPool(expected: expected)
    }

    private func snap(_ ns: Double) -> Int {
        let u = ns * Double(v.timescale) / 1e9
        if v.frameTicks > 0 {
            let f = Double(v.frameTicks), s = Double(anchor) + RemuxMath.round((u - Double(anchor)) / f) * f
            if abs(s - u) <= f / 4 { return RemuxMath.int(s) }
        }
        return RemuxMath.rounded(u)
    }

    /// 回写进去几个字节。第一个关键帧之前的不要。rpu：双轨式杜比从增强层那条轨取来的（还没改写）
    func add(_ f: UnsafeRawBufferPointer, ns: Double, key: Bool, rpu: [UInt8]? = nil) throws -> Int {
        guard key || !sorted.isEmpty else { return 0 }
        let before = pool.count
        if strip.isEmpty { try write(f, rpu) } else { try (strip + [UInt8](f)).withUnsafeBytes { try write($0, rpu) } }
        let pts = snap(ns)
        var lo = 0, hi = sorted.count
        while lo < hi {
            let m = (lo + hi) / 2
            if sorted[m] < pts { lo = m + 1 } else { hi = m }
        }
        sorted.insert(pts, at: lo)
        pending.append(Sample(pts: pts, key: key, size: pool.count - before))
        return pool.count - before
    }

    // MARK: 时刻

    private func dts(_ j: Int) -> Int { j >= depth ? sorted[j - depth] : (sorted.first ?? 0) - (depth - j) * ticks }

    /// 能交出去几帧：这一帧和下一帧的解码时刻都定了才行（见过「重排深度 + 1」帧以后，后来的不会再改变它）
    private var settled: Int { sorted.count >= depth + 1 ? max(0, sorted.count - 1 - emitted) : 0 }

    var readySeconds: Double {
        let n = settled
        return n < 1 ? 0 : Double(dts(emitted + n) - dts(emitted)) / Double(v.timescale)
    }

    func run(final: Bool) -> RemuxRun? {
        let n = final ? pending.count : settled
        guard n > 0 else { return nil }
        var samples: [RemuxRun.Sample] = [], base = 0
        samples.reserveCapacity(n)
        for i in 0..<n {
            let f = pending[i], j = emitted + i
            let at = last.map { max(dts(j), $0 + 1) } ?? dts(j)
            let next = j + 1 < sorted.count ? max(dts(j + 1), at + 1) : at + ticks
            last = at
            if i == 0 { base = at }
            samples.append(RemuxRun.Sample(duration: max(1, next - at), size: f.size, flags: f.key ? RemuxRun.keyFrame : RemuxRun.otherFrame, offset: f.pts - at))
        }
        pending.removeFirst(n)
        emitted += n
        return RemuxRun(id: 1, video: true, base: base + RemuxIndex.shift * v.timescale, samples: samples)
    }

    func take(_ n: Int, header: [UInt8], tail: [UInt8]) throws -> Data { try pool.take(n, header: header, tail: tail) }

    // MARK: 帧的内容

    /// 「序列到此为止」「码流到此为止」：只有它们排在 RPU 后面
    private static func ends(_ type: UInt8) -> Bool { type == 36 || type == 37 }

    /// rpu 接在这一帧的最后
    private func write(_ f: UnsafeRawBufferPointer, _ rpu: [UInt8]?) throws {
        var rpu = rpu
        func attach(_ width: Int) throws {
            guard let r = rpu else { return }
            rpu = nil
            _ = try r.withUnsafeBytes { try rewrite($0, width) }
        }
        if v.annexB {
            for r in RemuxNal.annexB(f) {
                let nal = UnsafeRawBufferPointer(rebasing: f[r])
                if Self.ends((nal[0] >> 1) & 0x3F) { try attach(4) }
                if try v.rewrite == nil || !rewrite(nal, 4) {
                    try length(nal.count, 4)
                    try pool.append(nal)
                }
            }
            return try attach(4)
        }
        let width = v.nalLength
        guard v.rewrite != nil, (1...4).contains(width) else { return try pool.append(f) }
        // 要改的只有杜比那两种 NAL，别的连成一大截一次拷过去
        var p = 0, from = 0, changed = false
        while p + width <= f.count {
            var len = 0
            for i in 0..<width { len = len << 8 | Int(f[p + i]) }
            let s = p + width
            // 长度对不上：后面的原样留着
            if len < 1 || s + len > f.count { p = f.count; changed = true; break }
            let type = (f[s] >> 1) & 0x3F
            if type == 62 || type == 63 {
                try pool.append(UnsafeRawBufferPointer(rebasing: f[from..<p]))
                _ = try rewrite(UnsafeRawBufferPointer(rebasing: f[s..<s + len]), width)
                from = s + len
                changed = true
            } else if rpu != nil, Self.ends(type) {
                try pool.append(UnsafeRawBufferPointer(rebasing: f[from..<p]))
                try attach(width)
                from = p
                changed = true
            }
            p = s + len
        }
        // 后面要接东西的，和改过的一样：末尾不成形的那几个字节不留
        try pool.append(UnsafeRawBufferPointer(rebasing: f[from..<(changed || rpu != nil ? p : f.count)]))
        try attach(width)
    }

    /// 增强层（63）不要；RPU（62）改写成 8.1，改不了的原样留着。true = 这个 NAL 处理掉了
    private func rewrite(_ nal: UnsafeRawBufferPointer, _ width: Int) throws -> Bool {
        let type = (nal[0] >> 1) & 0x3F
        if type == 63 || (type == 62 && v.rewrite == .drop) { return true }
        guard type == 62 else { return false }
        if let m = memo, m.raw.count == nal.count, m.raw.elementsEqual(nal) {
            try length(m.out.count, width)
            try pool.append(m.out)
            return true
        }
        let raw = [UInt8](nal)
        if let out = try? RemuxDolby.convert(RemuxBytes(raw)) {
            memo = (raw, out)
            try length(out.count, width)
            try pool.append(out)
        } else {
            try length(raw.count, width)
            try pool.append(raw)
        }
        return true
    }

    private func length(_ n: Int, _ width: Int) throws {
        try pool.append((0..<width).map { UInt8(truncatingIfNeeded: n >> (8 * (width - 1 - $0))) })
    }
}

/// 双轨式杜比：基础层的一帧等增强层同一时刻的那一帧，拿它的 RPU。两条轨的解码顺序一样，在文件里却可能错开几帧
/// （封装器按时间排，B 帧一多就一串一串地走；原盘的 TS 里也是各走各的）。增强层里少了的，拿旁边那帧的顶上
struct RemuxLayerSync {
    /// layer：增强层的那一整帧。要合成两层的（EngineFusion）才带着，别的只要 RPU
    struct Frame { var time: Int; var key: Bool; var data: [UInt8]; var rpu: [UInt8]?; var layer: [UInt8]? }

    /// 一帧最多等后面多少帧：增强层断了、少了的，不能一直等下去
    private static let patience = 32
    private var hold: [Frame] = []
    /// 增强层先到了的
    private var early: [(time: Int, rpu: [UInt8]?, layer: [UInt8]?)] = []
    /// 刚交出去的那一帧用的
    private var last: [UInt8]?

    var isEmpty: Bool { hold.isEmpty }

    /// 基础层来了一帧；回这会儿可以交出去的几帧
    mutating func base(_ frame: Frame) -> [Frame] {
        var f = frame
        // 时刻差 1 个单位的也算同一帧：两条轨各自取整，可能差一点
        for t in [f.time, f.time - 1, f.time + 1] {
            guard let i = early.firstIndex(where: { $0.time == t }) else { continue }
            let e = early.remove(at: i)
            (f.rpu, f.layer) = (e.rpu, e.layer)
            break
        }
        hold.append(f)
        // 它的增强层已经到了，排在前面还没等到的不会再来了
        if f.rpu != nil || f.layer != nil { return rest() }
        return hold.count > Self.patience ? settle(1) : []
    }

    /// 增强层来了一帧
    mutating func layer(_ time: Int, _ rpu: [UInt8]?, data: [UInt8]? = nil) -> [Frame] {
        guard let i = hold.firstIndex(where: { abs($0.time - time) <= 1 }) else {
            if let j = early.firstIndex(where: { $0.time == time }) { early[j] = (time, rpu, data) } else { early.append((time, rpu, data)) }
            if early.count > 512 { early.removeFirst() }
            return []
        }
        (hold[i].rpu, hold[i].layer) = (rpu, data)
        return settle(i + 1)
    }

    mutating func rest() -> [Frame] { settle(hold.count) }

    /// 前 n 帧交出去。增强层里没有的用上一帧的；开头就没有的（它在上一个簇里）用后面最近的那一帧的
    private mutating func settle(_ n: Int) -> [Frame] {
        var out = Array(hold[..<n])
        hold.removeFirst(n)
        for i in out.indices {
            last = out[i].rpu ?? last ?? out[i...].first { $0.rpu != nil }?.rpu
            out[i].rpu = last
        }
        return out
    }

    /// 增强层那条轨的一帧里只要 RPU（原样，还没改写）
    static func rpu(_ frame: UnsafeRawBufferPointer, _ l: RemuxIndex.Video.Layer) -> [UInt8]? {
        let f = RemuxBytes((l.strip.map { [UInt8]($0) } ?? []) + [UInt8](frame))
        return RemuxNal.units(f, l.nalLength, annexB: l.annexB).first { $0.count > 1 && ($0[0] >> 1) & 0x3F == 62 }?.array
    }
}

/// 直通的音轨：时刻吸到「第一帧 + n × 帧长」的网格上，跨分段无缝；断了档另起一串，重叠的丢掉
final class RemuxVoice {
    struct Run {
        var base: Int
        var end: Int
        var samples: [RemuxRun.Sample] = []
        var payload: [UInt8] = []

        func run(id: Int, _ a: RemuxIndex.Audio) -> RemuxRun {
            RemuxRun(id: id, video: false, base: base + RemuxIndex.shift * a.timescale, samples: samples)
        }
    }

    let audio: RemuxIndex.Audio
    /// 自己单独出的那份分段拼到哪儿了
    private(set) var segment = Data()
    private var sequence: Int
    private let strip: [UInt8]
    private var current: Run?
    private var closed: [Run] = []
    private var bytes = 0

    init(_ audio: RemuxIndex.Audio, sequence: Int) {
        self.audio = audio
        self.sequence = sequence
        strip = audio.strip.map { [UInt8]($0) } ?? []
    }

    private func snap(_ ns: Double, _ n: Int) -> Int {
        let u = RemuxMath.rounded(ns * Double(audio.timescale) / 1e9)
        return n > 0 ? audio.anchor + RemuxMath.rounded(Double(u - audio.anchor) / Double(n)) * n : u
    }

    /// 一个块里的几帧；回收下几个字节
    func add(_ w: UnsafeRawBufferPointer, _ frames: [Range<Int>], _ ns: Double) -> Int {
        let rate = Double(audio.timescale), fixed = audio.frameSamples > 0 ? Double(audio.frameSamples) * 1e9 / rate : 0
        var total = 0
        for (i, r) in frames.enumerated() {
            let f = UnsafeRawBufferPointer(rebasing: w[r]), size = strip.count + f.count
            var n = audio.frameSamples
            if n == 0 {
                // 块长不固定的 FLAC：每帧多长写在帧头里
                n = RemuxLossless.flacSamples(RemuxBytes(strip + [UInt8](f.prefix(16))))
                if n == 0 { n = 4096 }
            }
            let t = snap(ns + Double(i) * (fixed > 0 ? fixed : Double(n) * 1e9 / rate), n)
            if let c = current, abs(t - c.end) * 2 > n {
                if t < c.end { continue }
                closed.append(c)
                current = nil
            }
            if current == nil { current = Run(base: t, end: t) }
            current?.samples.append(RemuxRun.Sample(duration: n, size: size))
            current?.payload.append(contentsOf: strip)
            current?.payload.append(contentsOf: f)
            current?.end += n
            total += size
        }
        bytes += total
        return total
    }

    func drain() -> [Run] {
        if let c = current { closed.append(c) }
        current = nil
        bytes = 0
        defer { closed = [] }
        return closed
    }

    /// 单独出分段时：两秒、断了档、或者攒够 6MB 就封一片
    func publish(final: Bool) {
        let long = current.map { $0.end - $0.base >= 2 * audio.timescale } ?? false
        guard final || long || !closed.isEmpty || bytes >= RemuxSegment.fragmentBytes else { return }
        for r in drain() {
            segment.append(contentsOf: RemuxRun.header(sequence, [r.run(id: 1, audio)]))
            segment.append(contentsOf: r.payload)
            sequence += 1
        }
    }
}

/// 要转码的音轨：源帧原样留着。一个块里装了几帧的，后面几帧没有自己的时间，按每帧多长往后推
final class RemuxRaw {
    private(set) var frames: [RemuxFrame] = []
    private let source: RemuxIndex.Source
    private let strip: [UInt8]

    init?(_ audio: RemuxIndex.Audio) {
        guard let s = audio.source else { return nil }
        source = s
        strip = audio.strip.map { [UInt8]($0) } ?? []
    }

    func add(_ w: UnsafeRawBufferPointer, _ parts: [Range<Int>], _ start: Double, _ key: Bool) {
        var ns = start
        for r in parts {
            var d = Data(capacity: strip.count + r.count)
            d.append(contentsOf: strip)
            d.append(contentsOf: UnsafeRawBufferPointer(rebasing: w[r]))
            // 往上取整：后面吸网格时，正好压在两格中间的要往后走，舍下来会和前一帧撞在同一格（减的那点是浮点累加的毛刺）
            frames.append(RemuxFrame(ns: Int64(RemuxMath.int((ns - 0.01).rounded(.up))), key: key, data: d))
            ns += RemuxTranscode.advance(source, d)
        }
    }
}
