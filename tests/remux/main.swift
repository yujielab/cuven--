// tests/remux.mjs 用的命令行：把 ios/Cuven/External/Remux 那几份 Swift 真的跑起来，结果写成一份份记录给 Node 去比。
//   dump <mkv> <out> <seed>     一个文件能出的全部东西（初始化分段、每段视频 / 音轨 / 字幕、转码单子、播放列表）；打印读字幕时同时最多几个请求
//   calls <in> <out>            一批小函数：字幕清洗、解析、RPU 改写、解压；film 是内存里的小文件，和 dump 一样全出一遍
//   fuzz <mkv> <份数> <seed>    改坏的文件：只许报错或者干净地停
//   perf <mkv>                  一段要多少 CPU、多少内存
// 记录：u32 名字长、名字、u32 内容长、内容（都是大端）
import Foundation

struct FileSource: RemuxSource {
    let handle: Int32
    let size: Int64

    init(_ path: String) {
        handle = open(path, O_RDONLY)
        size = handle < 0 ? 0 : Int64(lseek(handle, 0, SEEK_END))
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        var d = Data(count: Int(max(0, min(range.upperBound, size) - range.lowerBound)))
        var got = 0
        while got < d.count {
            let (from, left) = (got, d.count - got)
            let n = d.withUnsafeMutableBytes { pread(handle, $0.baseAddress! + from, left, off_t(range.lowerBound) + off_t(from)) }
            if n <= 0 { break }
            got += n
        }
        return d.prefix(got)
    }
}

struct MemorySource: RemuxSource {
    let data: Data
    var size: Int64 { Int64(data.count) }

    func read(_ range: Range<Int64>) async throws -> Data {
        let a = max(0, min(range.lowerBound, size)), b = max(a, min(range.upperBound, size))
        return data.subdata(in: Int(a)..<Int(b))
    }
}

/// 数一数同时有几个读在等着
final class CountingSource: RemuxSource, @unchecked Sendable {
    private let source: RemuxSource, lock = NSLock()
    private var waiting = 0, top = 0

    init(_ source: RemuxSource) { self.source = source }

    var size: Int64 { source.size }
    var most: Int { lock.withLock { top } }

    func read(_ range: Range<Int64>) async throws -> Data {
        lock.withLock { waiting += 1; top = max(top, waiting) }
        defer { lock.withLock { waiting -= 1 } }
        // 让别的读也有机会开始
        for _ in 0..<4 { await Task.yield() }
        return try await source.read(range)
    }
}

/// SplitMix64：给定种子每次都一样
struct Dice: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: Int) { state = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func pick(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
}

struct Records {
    private(set) var out = Data()
    /// 读字幕的时候同时最多开了几个请求
    var parallel = 0

    private mutating func word(_ n: Int) { for s in [24, 16, 8, 0] { out.append(UInt8(truncatingIfNeeded: n >> s)) } }

    mutating func add(_ name: String, _ d: Data) {
        word(name.utf8.count)
        out.append(contentsOf: name.utf8)
        word(d.count)
        out.append(d)
    }

    mutating func add(_ name: String, _ s: String) { add(name, Data(s.utf8)) }

    static func read(_ d: Data) -> [(String, Data)] {
        let b = [UInt8](d)
        var p = 0, out: [(String, Data)] = []
        func take() -> [UInt8] {
            let n = b[p..<p + 4].reduce(0) { $0 << 8 | Int($1) }
            defer { p += 4 + n }
            return Array(b[p + 4..<p + 4 + n])
        }
        while p < b.count { let name = take(), data = take(); out.append((String(decoding: name, as: UTF8.self), Data(data))) }
        return out
    }
}

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(Data("\(working) \(s)\n".utf8))
    exit(1)
}

func json<T: Encodable>(_ v: T) -> Data {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try! e.encode(v)
}

/// 一段按给定的切法喂完
struct Fed {
    var parts: [Data] = []
    let parser: RemuxSegment

    init(_ index: RemuxIndex, _ k: Int, _ bytes: Data, _ wants: RemuxSegment.Wants, chunk: () -> Int) throws {
        parser = RemuxSegment(index, k, wants: wants)
        var at = bytes.startIndex
        while at < bytes.endIndex, !parser.isDone {
            let n = min(max(1, chunk()), bytes.endIndex - at)
            parts += try parser.feed(bytes[at..<at + n])
            at += n
        }
        parts += try parser.finish()
    }

    var video: Data { parts.reduce(into: Data()) { $0.append($1) } }
}

/// 假的转码结果：第 k 段第 n 帧，大小和内容都定死，Node 那边照着造一份一样的
func fakeAC3(_ k: Int, _ n: Int) -> Data { Data(repeating: UInt8(truncatingIfNeeded: k * 31 + n), count: 200 + (k * 7 + n * 13) % 50) }

/// 一个文件能出的全部东西
func everything(_ source: RemuxSource, _ seed: Int) async throws -> Records {
    var r = Records(), dice = Dice(seed)
    let built: RemuxIndex
    do { built = try await RemuxIndex.build(from: source) } catch let e as RemuxError {
        r.add("error", "\(e)")
        return r
    }
    // 存盘再读回来的那一份接着用
    let index = try JSONDecoder().decode(RemuxIndex.self, from: json(built))
    if index != built { fail("索引存成 JSON 再读回来变了") }
    r.add("index", json(index))
    r.add("ranges", "[" + (0..<index.segmentCount).map { let x = index.range(of: $0); return "[\(x.lowerBound),\(x.upperBound)]" }.joined(separator: ",") + "]")
    r.add("init.v", RemuxInit.video(index))
    for i in index.audio.indices where index.audio[i].mode != .none { r.add("init.\(i)", RemuxInit.audio(index, i)) }
    // 名字照 Worker 的写法起：强制字幕后面补一句（App 里归界面层管）
    let subs = index.subs.enumerated().map { i, s in
        var name = s.name.isEmpty ? s.lang : s.name
        if s.forced, !name.contains("强制"), !name.lowercased().contains("forced") { name += "（强制）" }
        return RemuxPlaylist.Subtitle(uri: "s\(i).m3u8", lang: s.lang, name: name, forced: s.forced, hearingImpaired: s.hearingImpaired, isDefault: false)
    }
    var chosen = subs
    if let i = RemuxPlaylist.preferredSubtitle(subs) { chosen[i].isDefault = true }
    for on in [false, true] {
        let t = on ? 1 : 0
        r.add("master.\(t)", RemuxPlaylist.master(index, transcoding: on, audioName: { $0.name.isEmpty ? $0.lang : $0.name }, subtitles: chosen))
        r.add("v.\(t)", RemuxPlaylist.video(index, transcoding: on))
        for i in index.audio.indices where index.audio[i].mode != .none { r.add("a\(i).\(t)", RemuxPlaylist.audio(index, i, transcoding: on)) }
        r.add("s.\(t)", RemuxPlaylist.subtitles(index, transcoding: on) { "s/\($0).vtt" })
    }

    var all = RemuxSegment.Wants()
    all.audio = Set(index.audio.indices.filter { index.audio[$0].mode == .copy })
    all.raw = Set(index.audio.indices.filter { index.audio[$0].mode == .transcode })
    all.subs = Set(index.subs.indices)
    var raw: [Int: [[RemuxFrame]]] = [:]
    let counted = CountingSource(source)
    for k in 0..<index.segmentCount {
        let range = index.range(of: k), bytes = try await source.read(range)
        // 一口气喂完的，和切得很碎、一次出齐所有东西的，要一模一样
        let whole = try Fed(index, k, bytes, .init()) { bytes.count }
        let video = whole.video
        r.add("v.\(k).m4s", video)
        let styles = [1 << 20, 65536, 4096, 300, 40] + (bytes.count < 300_000 ? [1] : [])
        let most = styles[dice.pick(styles.count)]
        let mixed = try Fed(index, k, bytes, all) { 1 + dice.pick(most) }
        if mixed.video != video { fail("第 \(k) 段：切成最多 \(most) 字节一块喂，视频不一样") }
        if mixed.parser.isDamaged || whole.parser.isDamaged { fail("第 \(k) 段：好文件报坏") }
        for i in all.audio.sorted() {
            let d = mixed.parser.audioSegment(i)
            r.add("a\(i).\(k).m4s", d)
            var one = RemuxSegment.Wants()
            one.video = false
            one.audio = [i]
            if try Fed(index, k, bytes, one, chunk: { 1 + dice.pick(200_000) }).parser.audioSegment(i) != d { fail("第 \(k) 段：音轨 \(i) 单独出的不一样") }
        }
        for i in all.raw { raw[i, default: []].append(mixed.parser.rawFrames(i)) }
        for i in index.subs.indices {
            r.add("s\(i).\(k).scan", RemuxSubtitles.segment(index, sub: i, k, blocks: mixed.parser.subtitleBlocks(i)))
            r.add("s\(i).\(k).read", try await RemuxSubtitles.segment(index, sub: i, k, from: counted))
        }
    }
    r.parallel = counted.most
    if r.parallel > 4 { fail("读字幕同时开了 \(r.parallel) 个请求") }
    for (i, list) in raw.sorted(by: { $0.key < $1.key }) {
        for k in list.indices {
            let until = RemuxTranscode.until(index, i, k)
            var frames = list[k], n = k + 1
            while n < list.count, (frames.last?.ns ?? .min) < until { frames += list[n]; n += 1 }
            // 时刻合起来算的那一份：帧还是那些帧，只是时间挪了一点点。拿去和 Worker 比的是没挪的
            let j = RemuxTranscode.job(index, i, k, frames: frames, even: false), e = RemuxTranscode.job(index, i, k, frames: frames)
            if e.payload != j.payload || e.units.map(\.range) != j.units.map(\.range) || (e.start, e.frames) != (j.start, j.frames)
                || zip(e.units, j.units).contains(where: { abs(Double($0.t - $1.t)) > 0.002 * Double(index.audio[i].timescale) + 1 }) { fail("第 \(k) 段：转码音轨 \(i) 的时刻不对") }
            let units = j.units.map { "[\($0.t),\($0.key ? 1 : 0),\($0.range.count)]" }.joined(separator: ",")
            r.add("t\(i).\(k).job", "[\(j.kind),\(j.rate),\(j.channels),\(j.bits),\"\(j.extra?.base64EncodedString() ?? "")\",\(j.outChannels),\(j.bitrate),\(j.start),\(j.frames),[\(units)]]")
            r.add("t\(i).\(k).payload", j.payload)
            // 真的编码器多半给够，偶尔少几帧
            let count = max(0, min(j.frames, 400) - (k % 3 == 2 ? 1 : 0))
            r.add("t\(i).\(k).m4s", RemuxTranscode.fragments(index, i, k, ac3: (0..<count).map { fakeAC3(k, $0) }))
        }
    }
    return r
}

/// 一批小函数，名字是「编号 哪个函数 参数」
func calls(_ input: String, _ out: String) async throws {
    var r = Records()
    for (name, d) in Records.read(try Data(contentsOf: URL(fileURLWithPath: input))) {
        working = name
        let p = name.split(separator: " ", omittingEmptySubsequences: false).map(String.init), text = Array(String(decoding: d, as: UTF8.self).utf16)
        func line(_ l: RemuxText.Line) -> String { (l.top ? "^" : "-") + RemuxText.string(l.text) }
        switch p[1] {
        case "rules":
            let list = SubtitleClean.rules + [SubtitleClean.roleColon, SubtitleClean.roleHead, SubtitleClean.roleGap, SubtitleClean.roleNames, SubtitleClean.group,
                                              SubtitleClean.drawing, SubtitleClean.talk, SubtitleClean.mark, SubtitleClean.spacedOnly, SubtitleClean.stop,
                                              SubtitleClean.say, SubtitleClean.staff]
            r.add(name, json(list.map { [$0.source, $0.flags, String($0.weight), $0.opening ? "1" : "0", $0.pattern.isValid ? "ok" : "bad"] }))
        case "match":
            // 每条规则在这一行上中不中：直接比正则，不经过打分
            r.add(name, SubtitleClean.rules.map { $0.pattern.test(RemuxText.string(text)) ? "1" : "0" }.joined())
        case "score":
            let x = SubtitleClean.score(text, continued: p[2] == "1")
            r.add(name, "\(x.score) \(x.role) \(x.head) \(RemuxText.string(x.text))")
        case "escape": r.add(name, RemuxText.string(RemuxText.escape(text)))
        case "ass": r.add(name, line(RemuxText.ass(text)))
        case "plain": r.add(name, line(RemuxText.leftover(text) ?? .init(text: text, top: false)))
        case "parse":
            let cues = RemuxSubtitles.parse(d, ext: p[2], duration: Double(p[3]) ?? 0)
            r.add(name, cues.map { "\(Int(($0.start * 1000).rounded())) \(Int(($0.end * 1000).rounded())) [\($0.settings)] \($0.text)\n" }.joined())
        case "rpu":
            r.add(name, (try? RemuxDolby.convert(RemuxBytes(d))).map { Data($0) } ?? Data("x".utf8))
        case "inflate":
            r.add(name, RemuxInflate.zlib(RemuxBytes(d))?.data ?? Data("x".utf8))
        case "film": r.add(name, try await everything(MemorySource(data: d), Int(p[2]) ?? 1).out)
        case "fixed":
            r.add(name, String(decoding: d, as: UTF8.self).split(separator: " ").map { RemuxMath.fixed3(Double($0) ?? 0) }.joined(separator: " "))
        default: fail("不认识 \(name)")
        }
    }
    try r.out.write(to: URL(fileURLWithPath: out))
}

let args = CommandLine.arguments
switch args.count > 2 ? args[1] : "" {
case "dump" where args.count > 4:
    let r = try await everything(FileSource(args[2]), Int(args[4]) ?? 1)
    try r.out.write(to: URL(fileURLWithPath: args[3]))
    print(r.parallel)
case "calls" where args.count > 3: try await calls(args[2], args[3])
case "fuzz" where args.count > 4: try await fuzz(args[2], Int(args[3]) ?? 100, Int(args[4]) ?? 1)
case "perf": try await perf(args[2])
default: fail("用法见文件开头")
}
