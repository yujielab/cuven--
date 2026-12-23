// 本机音频转码（ios/Cuven/External/Remux/RemuxAudio.swift）的测试壳：由 tests/remux-audio.mjs 编译、调用。
// 单子就是主 Worker 发给转码 Worker 的那份请求：u32 头长度 | 头 JSON | 各帧首尾相接；结果也写成转码 Worker 回的样子
import Foundation

struct Head: Decodable {
    var kind: Int, rate: Int, ch: Int, bits: Int?, extra: String?, outCh: Int, bitrate: Int, s0: Int64, frames: Int, aus: [[Int64]]
}

func load(_ path: String) throws -> RemuxAudioJob {
    let d = try Data(contentsOf: URL(fileURLWithPath: path))
    let n = d.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    let h = try JSONDecoder().decode(Head.self, from: d.subdata(in: 4..<4 + n))
    var at = 0
    let units = h.aus.map { a -> RemuxAudioJob.Unit in
        defer { at += Int(a[2]) }
        return .init(t: a[0], key: a[1] != 0, range: at..<at + Int(a[2]))
    }
    return RemuxAudioJob(kind: h.kind, rate: h.rate, channels: h.ch, bits: h.bits ?? 0, extra: h.extra.flatMap { Data(base64Encoded: $0) },
                         outChannels: h.outCh, bitrate: h.bitrate, start: h.s0, frames: h.frames, units: units, payload: d.subdata(in: 4 + n..<d.count))
}

func pack(_ frames: [Data]) -> Data {
    var out = Data()
    func u32(_ v: Int) { out.append(contentsOf: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }) }
    u32(frames.count)
    frames.forEach { u32($0.count) }
    frames.forEach { out.append($0) }
    return out
}

func ms(_ body: () throws -> Void) rethrows -> Double {
    let t = DispatchTime.now().uptimeNanoseconds
    try body()
    return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
}

/// 常驻内存（MB）。Linux 的 /proc，这个壳只在 Linux 上跑
func resident() -> Double {
    let s = (try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8)) ?? ""
    return Double(s.split(separator: " ").dropFirst().first ?? "0")! * 4096 / 1_048_576
}

/// 几条线程往里记
final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ s: String) { lock.withLock { list.append(s) } }
    var all: [String] { lock.withLock { list } }
}

/// 到现在为止最多占过多少（MB）；先把这个数清掉就是「从这里起」
func forgetPeak() { try? Data("5".utf8).write(to: URL(fileURLWithPath: "/proc/self/clear_refs")) }
func peak() -> Double {
    let s = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
    let line = s.split(separator: "\n").first { $0.hasPrefix("VmHWM") }
    return Double(line?.split(whereSeparator: { " \t".contains($0) }).dropFirst().first ?? "0")! / 1024
}

struct Random: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9e37_79b9_7f4a_7c15
        var z = s
        z = (z ^ z >> 30) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ z >> 27) &* 0x94d0_49bb_1331_11eb
        return z ^ z >> 31
    }
}

/// 把一份好单子改坏：翻几个比特、砍短、换编码、挪时刻、改头、对不上的范围
func spoil(_ good: RemuxAudioJob, _ r: inout Random) -> RemuxAudioJob {
    var j = good
    for _ in 0..<Int.random(in: 1...3, using: &r) {
        switch Int.random(in: 0..<13, using: &r) {
        case 0, 1, 2:                       // 负载里翻比特（少到几处，多到处处）
            guard !j.payload.isEmpty else { break }
            for _ in 0..<[3, 50, 2000, 20000][Int.random(in: 0..<4, using: &r)] {
                j.payload[Int.random(in: 0..<j.payload.count, using: &r)] ^= 1 << UInt8.random(in: 0..<8, using: &r)
            }
        case 3:                             // 整段换成乱数
            j.payload = Data((0..<j.payload.count).map { _ in UInt8.random(in: 0...255, using: &r) })
        case 4: j.payload = j.payload.prefix(Int.random(in: 0...j.payload.count, using: &r)); j.payload = Data(j.payload)
        case 5: j.kind = Int.random(in: -1...16, using: &r)
        case 6: j.rate = [0, -1, 1, 3999, 8000, 11025, 44100, 96000, 192000, 768000, .max, .min].randomElement(using: &r)!
        case 7: j.channels = [0, -3, 1, 3, 5, 7, 8, 9, 64, 255, 100_000, .max].randomElement(using: &r)!
        case 8:                             // 时刻乱掉
            for i in j.units.indices where Int.random(in: 0..<8, using: &r) == 0 {
                j.units[i].t = [Int64.min, .max, 0, j.start, j.units[i].t &+ 5_000_000, j.units[i].t &- 5_000_000].randomElement(using: &r)!
            }
        case 9:                             // 帧的边界切错：解码器拿到半帧、两帧半
            for i in j.units.indices where Int.random(in: 0..<6, using: &r) == 0 {
                let a = Int.random(in: 0...max(1, j.payload.count), using: &r)
                j.units[i].range = a..<a + Int.random(in: 0...9000, using: &r)
            }
        case 10:                            // 解码器的头
            var e = j.extra ?? Data((0..<64).map { _ in UInt8.random(in: 0...255, using: &r) })
            for _ in 0..<Int.random(in: 1...12, using: &r) where !e.isEmpty { e[e.startIndex + Int.random(in: 0..<e.count, using: &r)] = .random(in: 0...255, using: &r) }
            j.extra = Bool.random(using: &r) ? e : Data(e.prefix(Int.random(in: 0...e.count, using: &r)))
        case 11:                            // 浮点 PCM 里的不是数、无穷大、大得离谱的数：一直带进编码器
            let odd: [Float] = [.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -1e30, 1e10, -300, 2, .leastNonzeroMagnitude, 0]
            let few = Int.random(in: 1...200, using: &r)
            j.kind = 9
            j.payload = (0..<j.payload.count / 4).map { _ in Int.random(in: 0..<few, using: &r) == 0 ? odd.randomElement(using: &r)! : Float.random(in: -1...1, using: &r) }
                .withUnsafeBufferPointer { Data(buffer: $0) }
        default:
            j.bits = [0, 1, 7, 16, 24, 63, -5, .max].randomElement(using: &r)!
            j.outChannels = [0, 1, 2, 3, 6, 8, -1, .max].randomElement(using: &r)!
            j.bitrate = [0, -1, 32000, 640_000, 641_000, .max].randomElement(using: &r)!
            j.start = [j.start, j.start &+ 777, 0, .min, .max].randomElement(using: &r)!
            j.frames = [1, 2, j.frames, 400].randomElement(using: &r)!
        }
    }
    return j
}

/// 一帧 AC-3 该有的样子：同步字对，长度和帧头里写的一样
func framed(_ d: Data) -> Bool {
    let kbps = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
    guard d.count > 6, d[0] == 0x0b, d[1] == 0x77, Int(d[4] & 63) >> 1 < kbps.count else { return false }
    let k = kbps[Int(d[4] & 63) >> 1], odd = Int(d[4] & 1)
    switch d[4] >> 6 {
    case 0: return d.count == k * 4
    case 1: return d.count == (k * 1000 * 1536 / 8 / 44100 / 2 + odd) * 2
    case 2: return d.count == k * 6
    default: return false
    }
}

let args = CommandLine.arguments
func files(_ dir: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".job") }.sorted().map { dir + "/" + $0 }
}

switch args[1] {
case "all":                                 // all <目录>：每份 x.job 转成 x.swift，打出各用了多少毫秒
    var out: [String: Double] = [:]
    for f in try files(args[2]) {
        let job = try load(f)
        var frames: [Data] = []
        let t = try ms { frames = try RemuxAudio.encode(job) }
        try pack(frames).write(to: URL(fileURLWithPath: String(f.dropLast(3)) + "swift"))
        out[String(f.split(separator: "/").last!.dropLast(4))] = t
    }
    print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)

case "fuzz":                                // fuzz <目录> <几份> <种子>
    let good = try files(args[2]).map(load)
    var r = Random(s: UInt64(args[4])!), ok = 0, refused: [String: Int] = [:], bad = 0, slow = 0.0, most = 0.0
    for i in 0..<Int(args[3])! {
        let job = spoil(good[i % good.count], &r), before = resident()
        forgetPeak()
        slow = max(slow, ms {
            do {
                let f = try RemuxAudio.encode(job)
                if f.count == job.frames, f.allSatisfy(framed) { ok += 1 } else { bad += 1 }
            } catch { refused["\(error)", default: 0] += 1 }
        })
        most = max(most, peak() - before)
    }
    print(String(data: try JSONSerialization.data(withJSONObject: ["ok": ok, "refused": refused, "bad": bad, "slowest": slow, "most": most, "mb": resident()] as [String: Any]), encoding: .utf8)!)

case "soak":                                // soak <目录> <几份>：来回转，看常驻内存
    let jobs = try files(args[2]).map(load)
    var at: [Double] = []
    for i in 0..<Int(args[3])! {
        _ = try RemuxAudio.encode(jobs[i % jobs.count])
        if i % 20 == 19 { at.append(resident()) }
    }
    print(at)

case "race":                                // race <目录> <几条线程>：进程一起来就同时转（公共表都还没填），和 all 写下的比
    let all = try files(args[2]).map { ($0, try load($0)) }, n = Int(args[3])!
    let wrong = Log(), gate = DispatchSemaphore(value: 0), done = DispatchGroup()
    for k in 0..<n {
        done.enter()
        Thread {
            gate.wait()
            for i in all.indices {
                let (f, job) = all[(i + k * all.count / n) % all.count]
                let got = (try? RemuxAudio.encode(job)).map(pack)
                if got != (try? Data(contentsOf: URL(fileURLWithPath: String(f.dropLast(3)) + "swift"))) { wrong.add(f) }
            }
            done.leave()
        }.start()
    }
    for _ in 0..<n { gate.signal() }
    done.wait()
    print(String(data: try JSONSerialization.data(withJSONObject: ["wrong": wrong.all, "jobs": all.count * n] as [String: Any]), encoding: .utf8)!)

case "speed":                               // speed <单子> <几遍>：取最快的一遍
    let job = try load(args[2])
    var best = Double.infinity
    for _ in 0..<Int(args[3])! { best = min(best, try ms { _ = try RemuxAudio.encode(job) }) }
    print(best)

case "rules":                               // 不碰样片的规矩：每条打一行 true / false
    func say(_ name: String, _ ok: Bool) { print(ok, name) }
    func fails(_ job: RemuxAudioJob, _ want: RemuxAudio.Failure) -> Bool {
        guard case .failure(let e) = Result(catching: { try RemuxAudio.encode(job) }) else { return false }
        return e as? RemuxAudio.Failure == want
    }
    let base = RemuxAudioJob(kind: 6, rate: 48000, channels: 2, bits: 16, extra: nil, outChannels: 2, bitrate: 256_000, start: 153_600, frames: 10,
                             units: [], payload: Data())
    func with(_ f: (inout RemuxAudioJob) -> Void) -> RemuxAudioJob { var j = base; f(&j); return j }
    say("链接了库", RemuxAudio.isAvailable)
    say("没有声音：整段静音", try RemuxAudio.encode(base).count == 10)
    say("编码编号不认识", fails(with { $0.kind = 0 }, .badJob) && fails(with { $0.kind = 15 }, .badJob))
    say("帧数不像话", fails(with { $0.frames = 0 }, .badJob) && fails(with { $0.frames = -3 }, .badJob) && fails(with { $0.frames = .max }, .badJob))
    say("PCM 采样率不像话", fails(with { $0.rate = 1 }, .badJob) && fails(with { $0.rate = .max }, .badJob))
    say("Vorbis 没有头", fails(with { $0.kind = 5; $0.extra = nil }, .codec))
    say("时刻是最大、最小的整数", try RemuxAudio.encode(with { $0.start = .min; $0.units = [.init(t: .max, key: true, range: 0..<4)]; $0.payload = Data(count: 4) }).count == 10
        && RemuxAudio.encode(with { $0.start = .max; $0.units = [.init(t: .min, key: true, range: 0..<4)]; $0.payload = Data(count: 4) }).count == 10)
    say("范围出了负载：跳过", try RemuxAudio.encode(with { $0.units = [.init(t: 153_600, key: true, range: 0..<4000), .init(t: 153_600, key: true, range: -8..<4)] }).count == 10)
    // Vorbis 的头：256 个码本，每个 2^14 项 × 16 维（写下来二十个字节，展开 1 MB）
    func vorbis(rate: Int, books: Int, bits n: Int) -> Data {
        var out: [UInt8] = [], cur = 0, have = 0
        func put(_ v: Int, _ n: Int) { cur |= v << have; have += n; while have >= 8 { out.append(UInt8(cur & 255)); cur >>= 8; have -= 8 } }
        put(books - 1, 8)
        for _ in 0..<books {
            put(0x564342, 24); put(16, 16); put(1 << n, 24); put(1, 1); put(n - 1, 5); put(1 << n, n + 1); put(1, 4)
            put(0, 32); put(0, 32); put(0, 4); put(0, 1); put(0, 1)
        }
        put(0, 48)
        let id = [1] + Array("vorbis".utf8) + [0, 0, 0, 0, 2] + (0..<4).map { UInt8(truncatingIfNeeded: rate >> ($0 * 8)) } + [UInt8](repeating: 0, count: 12) + [0xb8, 1]
        return Data([2, UInt8(id.count), 7] + id + [3] + Array("vorbis".utf8) + [5] + Array("vorbis".utf8) + out)
    }
    say("Vorbis 的头：平常的收，展开几百 MB 的、采样率离谱的不收", RemuxAudio.vorbisHeaderOK(vorbis(rate: 48000, books: 3, bits: 14)) && !RemuxAudio.vorbisHeaderOK(vorbis(rate: 48000, books: 256, bits: 14))
        && !RemuxAudio.vorbisHeaderOK(vorbis(rate: 1, books: 3, bits: 14)) && !RemuxAudio.vorbisHeaderOK(vorbis(rate: 48000, books: 3, bits: 14).prefix(60)))
    say("Opus 的头：六声道的收，两百路的不收", RemuxAudio.opusHeaderOK(Data(Array("OpusHead".utf8) + [1, 6, 0, 0, 0x80, 0xbb, 0, 0, 0, 0, 1, 4, 2, 0, 4, 1, 2, 3, 5]))
        && !RemuxAudio.opusHeaderOK(Data(Array("OpusHead".utf8) + [1, 2, 0, 0, 0x80, 0xbb, 0, 0, 0, 0, 255, 200, 55, 0, 1])))
    // 负载是切出来的一截（开头的下标不是 0）：范围照样从它的头算起
    let pcm = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 * 7) }), cut = (Data(count: 100) + pcm)[100...]
    let units = [RemuxAudioJob.Unit(t: 152_000, key: true, range: 0..<40_000)]
    say("负载是切片", try RemuxAudio.encode(with { $0.units = units; $0.payload = pcm }) == RemuxAudio.encode(with { $0.units = units; $0.payload = cut }))
    // 取消：开着转、马上取消
    let long = with { $0.frames = 20000 }
    let end = Log(), gate = DispatchSemaphore(value: 0)
    let task = Task.detached {
        do { _ = try RemuxAudio.encode(long); end.add("转完了") } catch { end.add("\(error)") }
        gate.signal()
    }
    Thread.sleep(forTimeInterval: 0.03)
    let took = ms { task.cancel(); gate.wait() }
    say("取消了马上停（\(String(format: "%.1f", took)) 毫秒）", end.all == ["\(CancellationError())"] && took < 50)

default: exit(64)
}
