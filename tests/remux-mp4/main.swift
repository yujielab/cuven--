import Foundation

// tests/remux-mp4.mjs 用的小程序：和 RemuxTypes.swift、RemuxMP4.swift 一起编。
//   run                          标准输入一行一个「原文件<TAB>虚拟文件写到哪（可以空着）<TAB>要加的字幕（JSON 文件，可以没有）」，一行回一份 JSON
//   fuzz <种子> <次数> <文件…>    随机改坏、截短，看崩不崩、卡不卡、给出来的字节对不对得上
//   edges <文件…>                读到一半出错、任务取消、大小报得离谱
//   time <文件>                  读一遍文件头要多久

/// 记下读过哪几段：文件头以外的不该读
final class Reads: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [[Int64]] = []
    func add(_ r: Range<Int64>) { lock.withLock { list.append([r.lowerBound, r.upperBound - r.lowerBound]) } }
    var all: [[Int64]] { lock.withLock { list } }
}

struct FileSource: RemuxSource {
    let size: Int64
    let fd: Int32
    let reads = Reads()

    init?(_ path: String) {
        fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        size = Int64(lseek(fd, 0, SEEK_END))
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        reads.add(range)
        return bytes(range)
    }

    func bytes(_ range: Range<Int64>) -> Data {
        var d = Data(count: range.count), got = 0
        while got < d.count {
            let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, $0.count - got, off_t(range.lowerBound) + off_t(got)) }
            if n <= 0 { break }
            got += n
        }
        return d.prefix(got)
    }
}

struct MemorySource: RemuxSource {
    let data: Data
    /// 报的大小可以和真的不一样
    let size: Int64
    func read(_ range: Range<Int64>) async throws -> Data {
        let r = range.clamped(to: 0..<Int64(data.count))
        // 故意不从 0 起：调用方不能假定 Data 的下标
        return data[(data.startIndex + Int(r.lowerBound))..<(data.startIndex + Int(r.upperBound))]
    }
}

/// 第几次读的时候出事：报错，或者任务被取消
final class TroubleSource: RemuxSource, @unchecked Sendable {
    struct Broken: Error {}
    let size: Int64
    private let data: Data
    private let at: Int, cancel: Bool
    private(set) var count = 0

    init(_ data: Data, at: Int, cancel: Bool) { self.data = data; self.at = at; self.cancel = cancel; size = Int64(data.count) }

    func read(_ range: Range<Int64>) async throws -> Data {
        count += 1
        if count == at {
            guard cancel else { throw Broken() }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return try await MemorySource(data: data, size: size).read(range)
    }
}

struct Random: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9e37_79b9_7f4a_7c15
        var z = s
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

func fail(_ s: String) -> Never { print("FAIL \(s)"); exit(1) }

/// 把几截拼起来
func join(_ pieces: [RemuxMP4.Piece], _ file: (Range<Int64>) -> Data) -> Data {
    var out = Data()
    for p in pieces {
        switch p {
        case .memory(let d): out.append(d)
        case .file(let r): out.append(file(r))
        }
    }
    return out
}

/// 随便取一段，都要和整份里的那一段一样
func checkRanges(_ f: RemuxMP4, _ rng: inout Random, count: Int, _ file: (Range<Int64>) -> Data) -> String? {
    let whole = join(f.pieces(0..<f.virtualSize), file)
    guard Int64(whole.count) == f.virtualSize else { return "整份 \(whole.count) 字节，说好的 \(f.virtualSize)" }
    var marks: [Int64] = [0, f.virtualSize]
    if let p = f.patch { marks += [p.at, p.at + Int64(p.data.count)] }
    if let t = f.tail { marks += [f.virtualSize - Int64(t.count)] }
    for _ in 0..<count {
        // 一半挑在接缝附近
        func pick() -> Int64 {
            Bool.random(using: &rng) ? Int64.random(in: 0...(f.virtualSize + 40), using: &rng)
                : max(0, marks.randomElement(using: &rng)! + Int64.random(in: -20...20, using: &rng))
        }
        let a = pick(), b = pick(), r = min(a, b)..<max(a, b)
        let pieces = f.pieces(r)
        for case .file(let x) in pieces where x.isEmpty || x.lowerBound < 0 || x.upperBound > f.size { return "\(r)：原文件里没有 \(x)" }
        for case .memory(let d) in pieces where d.isEmpty { return "\(r)：空的一截" }
        let want = r.clamped(to: 0..<f.virtualSize)
        guard join(pieces, file) == whole[Int(want.lowerBound)..<Int(want.upperBound)] else { return "\(r)：接起来和整份里的不一样" }
    }
    return nil
}

/// [{"lang":"zh-Hans","name":"简体","forced":false,"isDefault":true,"lines":[[1.5,3,"一句"]]}]
func texts(_ path: String) -> [RemuxMP4.Text] {
    let list = (FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [[String: Any]] ?? []
    return list.map { t in
        RemuxMP4.Text(lines: (t["lines"] as! [[Any]]).map { .init(start: ($0[0] as! NSNumber).doubleValue, end: ($0[1] as! NSNumber).doubleValue, text: $0[2] as! String) },
                      lang: t["lang"] as! String, name: t["name"] as! String, forced: t["forced"] as? Bool ?? false, isDefault: t["isDefault"] as? Bool ?? false)
    }
}

func run() async {
    var rng = Random(s: 1)
    while let line = readLine() {
        let part = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let src = FileSource(part[0]) else { fail("打不开 \(part[0])") }
        defer { close(src.fd) }
        var out: [String: Any] = ["file": part[0]]
        do {
            let f = try await RemuxMP4.inspect(src, texts: part.count > 2 ? texts(part[2]) : [])
            let json = try JSONEncoder().encode(f)
            guard try JSONDecoder().decode(RemuxMP4.self, from: json) == f else { fail("存下来再读回来不一样 \(part[0])") }
            var bare = f
            bare.patch?.data = Data()
            bare.tail = nil
            out = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bare)) as! [String: Any]
            out["file"] = part[0]
            out["memory"] = f.patch?.data.count
            out["tail"] = f.tail?.count
            out["playable"] = f.playable
            out["audioPlayable"] = f.audioPlayable
            out["needsAV1"] = f.needsAV1
            out["pieces"] = f.pieces(0..<f.virtualSize).map { p -> String in
                switch p {
                case .memory(let d): return "m\(d.count)"
                case .file(let r): return "f\(r.lowerBound)-\(r.upperBound)"
                }
            }
            if f.size < 64 << 20, let bad = checkRanges(f, &rng, count: 400, src.bytes) { out["ranges"] = bad }
            if part.count > 1, !part[1].isEmpty { write(f, src, part[1]) }
        } catch {
            out["error"] = "\(error)"
        }
        out["reads"] = src.reads.all
        print(String(decoding: try! JSONSerialization.data(withJSONObject: out, options: .sortedKeys), as: UTF8.self))
    }
}

/// 一兆一兆地要，像本机的小服务器那样。全是 0 的跳过去：几个 GB 的稀疏文件不真的占地方
func write(_ f: RemuxMP4, _ src: FileSource, _ path: String) {
    let out = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard out >= 0, ftruncate(out, off_t(f.virtualSize)) == 0 else { fail("写不了 \(path)") }
    defer { close(out) }
    var at: Int64 = 0
    let zeros = Data(count: 1 << 20)
    while at < f.virtualSize {
        let end = min(at + 1 << 20, f.virtualSize)
        let d = join(f.pieces(at..<end), src.bytes)
        guard d.count == Int(end - at) else { fail("\(path)：\(at)..<\(end) 只给了 \(d.count) 字节") }
        if d != zeros { d.withUnsafeBytes { p in if pwrite(out, p.baseAddress!, p.count, off_t(at)) != p.count { fail("写不了 \(path)") } } }
        at = end
    }
}

/// 改坏一份：随机字节、大小字段写成极端值、删几个字节、插几个字节、截短、报的大小和真的不一样
func spoil(_ seed: [UInt8], moov: Int, mdat: Int, _ rng: inout Random) -> (Data, Int64) {
    var d = seed
    let edges: [UInt32] = [0, 1, 2, 7, 8, 9, 15, 16, 0x7fff_ffff, 0x8000_0000, 0xffff_fff8, 0xffff_ffff]
    for _ in 0..<Int.random(in: 1...6, using: &rng) {
        // 坏在 moov 里才有意思；偶尔坏在文件头、第一帧（参数集在那儿）
        let from = [moov, moov, moov, mdat, 0].randomElement(using: &rng)!
        let zone = min(d.count, from)..<min(d.count, from + (from == moov ? 6000 : from == mdat ? 200 : 80))
        guard zone.count > 60 else { break }
        let at = Int.random(in: zone, using: &rng)
        switch Int.random(in: 0..<6, using: &rng) {
        case 0: d[at] = UInt8.random(in: 0...255, using: &rng)
        case 1: d[at] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
        case 2:
            // 盒子的大小、表的项数：找一个像盒子的地方，写成极端值
            let boxes = zone.dropLast(12).filter { i in d[(i + 4)..<(i + 8)].allSatisfy { (0x61...0x7a).contains($0) } }
            let v = Bool.random(using: &rng) ? edges.randomElement(using: &rng)! : UInt32.random(in: 0...70000, using: &rng)
            let o = (boxes.randomElement(using: &rng) ?? at) + [0, 0, 12, 8].randomElement(using: &rng)!
            for k in 0..<4 where o + k < d.count { d[o + k] = UInt8(truncatingIfNeeded: v >> (24 - 8 * k)) }
        case 3: d.removeSubrange(at..<min(d.count, at + Int.random(in: 1...64, using: &rng)))
        case 4: d.insert(contentsOf: (0..<Int.random(in: 1...64, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }, at: at)
        default:
            let v: UInt8 = [0, 0xff, 1].randomElement(using: &rng)!
            for k in at..<min(d.count, at + Int.random(in: 1...200, using: &rng)) { d[k] = v }
        }
    }
    if Int.random(in: 0..<4, using: &rng) == 0 { d.removeLast(Int.random(in: 0...d.count, using: &rng)) }
    let odd = Int.random(in: 0..<20, using: &rng) == 0
    return (Data(d), max(0, Int64(d.count) + (odd ? Int64.random(in: -100...100_000, using: &rng) : 0)))
}

func fuzz(_ first: UInt64, _ count: Int, _ files: [String]) async {
    let seeds = files.map { f -> (bytes: [UInt8], moov: Int, mdat: Int) in
        guard let d = FileManager.default.contents(atPath: f), let at = d.range(of: Data("moov".utf8)), let m = d.range(of: Data("mdat".utf8)) else { fail("打不开 \(f)") }
        return ([UInt8](d), at.lowerBound, m.lowerBound)
    }
    var ok = 0, fixed = 0, refused = 0, slowest = 0.0
    for i in 0..<count {
        var rng = Random(s: first &+ UInt64(i))
        let seed = seeds.randomElement(using: &rng)!
        let (d, size) = spoil(seed.bytes, moov: seed.moov, mdat: seed.mdat, &rng)
        // 崩了的话，最后一行就是哪一个：fuzz <种子 + i> 1 重来
        if i % 500 == 0 { FileHandle.standardError.write(Data("\(first &+ UInt64(i))\n".utf8)) }
        let t = Date()
        do {
            // 一半顺便加两条字幕
            func line(_ k: Int) -> RemuxMP4.Text.Line {
                let s = Double.random(in: -5...40, using: &rng)
                return .init(start: [s, .nan, .infinity].randomElement(using: &rng)!, end: s + Double.random(in: -1...6, using: &rng), text: String(repeating: "字幕\n", count: k))
            }
            let more = Bool.random(using: &rng) ? [] : [RemuxMP4.Text(lines: (0..<8).map(line), lang: "zh-Hans", name: "简", isDefault: true), .init(lines: (0..<3).map(line), lang: "x", name: "", forced: true)]
            let f = try await RemuxMP4.inspect(MemorySource(data: d, size: size), texts: more)
            let honest = size == Int64(d.count)
            if f.patch == nil, f.virtualSize != size { fail("种子 \(first &+ UInt64(i))：没修，大小却变了") }
            if honest, let bad = checkRanges(f, &rng, count: 6, { d[Int($0.lowerBound)..<Int($0.upperBound)] }) { fail("种子 \(first &+ UInt64(i))：\(bad)") }
            _ = (f.playable, f.audioPlayable, f.needsAV1, f.video)
            ok += 1
            if f.patch != nil { fixed += 1 }
        } catch is RemuxError {
            refused += 1
        } catch {
            fail("种子 \(first &+ UInt64(i))：\(error)")
        }
        slowest = max(slowest, Date().timeIntervalSince(t))
    }
    print("fuzz \(ok) \(fixed) \(refused) \(Int(slowest * 1000))")
}

func edges(_ files: [String]) async {
    var n = 0
    for f in files {
        guard let d = FileManager.default.contents(atPath: f) else { fail("打不开 \(f)") }
        let calm = TroubleSource(d, at: 0, cancel: false)
        guard let good = try? await RemuxMP4.inspect(calm) else { fail("\(f)：读不出来") }
        for k in 1...calm.count {
            // 读文件时出的错原样抛出来，不能说成文件坏了
            do { _ = try await RemuxMP4.inspect(TroubleSource(d, at: k, cancel: false)); fail("\(f)：第 \(k) 次读出了错，没抛") }
            catch is TroubleSource.Broken { n += 1 }
            catch { fail("\(f)：第 \(k) 次读出了错，抛的却是 \(error)") }
            // 取消了就不再往下读。最后一次读完才取消的，照样给结果也行
            let bad = TroubleSource(d, at: k, cancel: true)
            switch await Task(operation: { try await RemuxMP4.inspect(bad) }).result {
            case .failure(is CancellationError): n += 1
            case .success where k == calm.count: n += 1
            case .success: fail("\(f)：第 \(k) 次读的时候取消了，还是读完了")
            case .failure(let e): fail("\(f)：第 \(k) 次读的时候取消了，抛的却是 \(e)")
            }
            guard bad.count == k else { fail("\(f)：第 \(k) 次读的时候取消了，又读了 \(bad.count - k) 次") }
        }
        for size in [Int64.max, .max - 1, 1 << 60, (1 << 60) - 1, 1 << 59, 1 << 32, 65, 64, 9, 8, 1, 0, -1, .min] {
            do {
                let g = try await RemuxMP4.inspect(MemorySource(data: d, size: size))
                var all: Int64 = 0
                for p in g.pieces(.min ..< .max) {
                    switch p {
                    case .memory(let d): all += Int64(d.count)
                    case .file(let r): all += r.upperBound - r.lowerBound
                    }
                }
                guard size > 64, size < 1 << 60, all == g.virtualSize, g.virtualSize - g.size == good.virtualSize - good.size else { fail("\(f)：大小报成 \(size)，\(all) \(g.virtualSize)") }
            } catch is RemuxError {} catch { fail("\(f)：大小报成 \(size)，\(error)") }
            n += 1
        }
        let v = good.virtualSize
        guard good.pieces(.min ..< .max) == good.pieces(0..<v), good.pieces(5..<5).isEmpty, good.pieces(v..<(.max)).isEmpty, good.pieces(-9..<0).isEmpty else { fail("\(f)：离谱的范围") }
        n += 1
    }
    print("edges \(n)")
}

let args = CommandLine.arguments
switch args.dropFirst().first {
case "run": await run()
case "fuzz": await fuzz(UInt64(args[2])!, Int(args[3])!, Array(args[4...]))
case "edges": await edges(Array(args[2...]))
case "time":
    guard let src = FileSource(args[2]) else { fail("打不开") }
    for _ in 0..<5 {
        let t = Date()
        let f = try await RemuxMP4.inspect(src)
        print(f.patch?.data.count ?? 0, Int(Date().timeIntervalSince(t) * 1e6), "µs")
    }
default: fail("run | fuzz | edges | time")
}
