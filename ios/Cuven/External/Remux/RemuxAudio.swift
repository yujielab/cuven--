import Foundation
#if canImport(CuvenTx)
import CuvenTx
#endif

/// 苹果解不了的音轨（DTS、TrueHD、MLP、Opus、Vorbis、MP2、PCM…）在本机解开，编成 AC-3。
/// 解码和编码在 C 库 CuvenTx 里：云端用的同一份 audio-tx/tx.c + 精简的 FFmpeg（ios/Vendor/CuvenTx/build.sh）。
/// 这里是 audio-tx/worker.js 里 transcode() 那一段的 Swift 版，对齐、预热、补静音的规矩一条不差：
/// 改了一边，另一边也要跟着改（tests/remux-audio.mjs 逐段比对两边）。
/// 没链接那个库也编得过，只是 isAvailable 是 false
enum RemuxAudio {
    enum Failure: Error, Equatable, Sendable {
        /// 这一版没链接解码库
        case unavailable
        /// 单子不像话：不认识的编码、帧数或采样率离谱
        case badJob
        /// 解码器或编码器起不来（Vorbis、Opus 的头是坏的…）
        case codec
        case memory
    }

    static var isAvailable: Bool {
        #if canImport(CuvenTx)
        return true
        #else
        return false
        #endif
    }

    /// 一段声音 → 正好 job.frames 个 AC-3 帧。坏掉的帧跳过，源提前结束、一帧都解不出来的地方补静音：
    /// 时间轴不能断。只有什么都做不出来才抛错（Failure；任务取消了抛 CancellationError）。
    /// 要算几十到几百毫秒，别在主线程上叫；几段可以同时转，互不相干
    static func encode(_ job: RemuxAudioJob) throws -> [Data] {
        guard checks(job) else { throw Failure.badJob }
        #if canImport(CuvenTx)
        return try job.payload.withUnsafeBytes { try run(job, $0.bindMemory(to: UInt8.self)) }
        #else
        throw Failure.unavailable
        #endif
    }

    // MARK: - 动手之前

    /// 48 kHz 是 10 分钟出头。云端一次最多 2000 帧（那边按 CPU 时间收费），本机只防离谱的
    private static let maxFrames = 20000
    /// 音频比这一段早开始多少（平常不到半秒）：早得离谱的不解到底
    private static let maxLead = 60 * 48000
    /// 时刻都是从文件里读来的：夹在这个范围里，后面加减就不会溢出
    private static let maxTime: Int64 = 1 << 52

    /// PCM 一个采样几个字节；别的编码是 nil。和 tx.c 的 pick_decoder 对着
    private static func pcmBytes(_ kind: Int) -> Int? {
        switch kind {
        case 14: return 1
        case 6, 10: return 2
        case 7, 11: return 3
        case 8, 9: return 4
        default: return nil
        }
    }

    private static let rates = 4000...768_000

    private static func checks(_ job: RemuxAudioJob) -> Bool {
        guard (1...14).contains(job.kind), (1...maxFrames).contains(job.frames) else { return false }
        return pcmBytes(job.kind) == nil || rates.contains(job.rate)
    }

    /// 除了 PCM，采样率码流里自己写着，文件头里的离谱也不必拒。可是 MP2 / MP3 的头一帧是照文件头里的算的：
    /// 写着 1 Hz，一帧就要插成 19 分钟，占 2 GB
    private static func openRate(_ job: RemuxAudioJob) -> Int { rates.contains(job.rate) ? job.rate : 48000 }

    /// 一块声音最大几个字节，再大的当坏的跳过。看的是解出来有多长：4 kHz 单声道的 PCM，2 MB 是八分多钟，插成 48 kHz 5.1 要 800 MB 内存。
    /// PCM 平常一块不到一秒，这里最多 4 秒；MP2 / MP3 平常一块就一帧，可是塞几帧就一口气解几帧，16 KB 最多 16 秒；别的 256 KB 也就二十来秒
    private static func unitLimit(_ job: RemuxAudioJob) -> Int {
        if let bytes = pcmBytes(job.kind) {
            let channels = job.channels > 0 ? min(job.channels, 64) : 2
            return min(2 << 20, 4 * min(job.rate, 192_000) * bytes * channels)
        }
        return job.kind >= 12 ? 16 << 10 : 256 << 10
    }

    /// Opus 的头（OpusHead）写着几个声道、分成几路，每一路要一份解码器：正经的都不超过 8
    static func opusHeaderOK(_ extra: Data) -> Bool {
        let b = [UInt8](extra.prefix(20))
        return (b.count < 10 || b[9] <= 8) && (b.count < 20 || b[18] == 0 || b[19] <= 8)
    }

    /// Vorbis 的头能藏炸弹：一个码本写下来二十个字节、展开 1 MB，5 KB 的头就能撑到近 300 MB（云端靠 WASM 的内存上限挡，本机没有那道墙）；
    /// 采样率写成 1 Hz 的话，一小块也要插成一个多小时。照 FFmpeg 的读法先数一遍，不像话的不交给它。
    /// 上限放到 4 MB：libvorbis 各种码率、声道、采样率的头里，最多的不到 350 KB
    static func vorbisHeaderOK(_ extra: Data) -> Bool {
        let b = [UInt8](extra)
        guard let parts = xiphHeaders(b) else { return false }
        let id = parts.0, setup = parts.1
        // \x01vorbis、版本 4 字节、声道数 1 字节、采样率 4 字节
        guard id.count >= 16, b[id.lowerBound] == 1 else { return false }
        let p = id.lowerBound + 11
        let rate = (0..<4).reduce(0) { $0 | Int(b[p + 1 + $1]) << (8 * $1) }
        guard (1...8).contains(b[p]), rates.contains(rate) else { return false }

        guard setup.count > 8, setup.count <= 1 << 20, b[setup.lowerBound] == 5 else { return false }
        var bits = Bits(bytes: b, pos: (setup.lowerBound + 7) * 8, end: setup.upperBound * 8)
        guard let books = bits.read(8) else { return false }
        var floats = 0
        for _ in 0...books {
            guard bits.read(24) == 0x564342, let dims = bits.read(16), (1...16).contains(dims),
                  let entries = bits.read(24), entries <= 65536, let ordered = bits.read(1) else { return false }
            var used = entries
            if ordered == 1 {
                guard var length = bits.read(5) else { return false }
                var at = 0
                while at < entries, length < 32 {
                    guard let n = bits.read(Int.bitWidth - (entries - at).leadingZeroBitCount) else { return false }
                    at += n; length += 1
                }
            } else if bits.read(1) == 1 {
                used = 0
                for _ in 0..<entries {
                    guard let flag = bits.read(1) else { return false }
                    if flag == 1 { used += 1; bits.pos += 5 }
                }
            } else {
                bits.pos += entries * 5
            }
            guard let lookup = bits.read(4), lookup <= 1 else { return false }
            guard lookup == 1 else { continue }
            floats += used * dims
            guard floats <= 1 << 20 else { return false }
            bits.pos += 64
            guard let width = bits.read(4) else { return false }
            bits.pos += 1 + (width + 1) * root(entries, dims)
        }
        return true
    }

    /// n 次方不超过 x 的最大整数
    private static func root(_ x: Int, _ n: Int) -> Int {
        var r = 1
        while (0..<n).reduce(1, { p, _ in min(p * r, x + 1) }) <= x { r += 1 }
        return r - 1
    }

    /// Vorbis 的三个头连在一起放（MKV 的 CodecPrivate）：第一个和第三个在哪儿。两种写法都认，和 FFmpeg 一样
    private static func xiphHeaders(_ b: [UInt8]) -> (Range<Int>, Range<Int>)? {
        if b.count >= 6, b[0] == 0, b[1] == 30 {
            var at = 0, out: [Range<Int>] = []
            for _ in 0..<3 {
                guard at + 2 <= b.count else { return nil }
                let n = Int(b[at]) << 8 | Int(b[at + 1])
                guard at + 2 + n <= b.count else { return nil }
                out.append(at + 2..<at + 2 + n)
                at += 2 + n
            }
            return (out[0], out[2])
        }
        guard b.count >= 3, b[0] == 2 else { return nil }
        var at = 1, lengths: [Int] = []
        for _ in 0..<2 {
            var n = 0
            while at < b.count, b[at] == 255 { n += 255; at += 1 }
            guard at < b.count else { return nil }
            lengths.append(n + Int(b[at])); at += 1
        }
        let second = at + lengths[0], third = second + lengths[1]
        guard third <= b.count else { return nil }
        return (at..<second, third..<b.count)
    }

    /// 低位在前的位读取（Vorbis 的写法）；读过了头是 nil
    private struct Bits {
        let bytes: [UInt8]
        var pos: Int
        let end: Int
        mutating func read(_ n: Int) -> Int? {
            guard n >= 0, n <= 32, pos >= 0, pos <= end - n else { return nil }
            var v = 0
            for i in 0..<n { v |= Int(bytes[(pos + i) >> 3] >> UInt8((pos + i) & 7) & 1) << i }
            pos += n
            return v
        }
    }

    // MARK: - 解码、对齐、编码

    #if canImport(CuvenTx)
    private static func run(_ job: RemuxAudioJob, _ payload: UnsafeBufferPointer<UInt8>) throws -> [Data] {
        // 只有 Opus 和 Vorbis 的头要交给解码器
        let extra = job.kind == 4 || job.kind == 5 ? job.extra ?? Data() : Data()
        guard extra.count <= 16 << 20, job.kind != 4 || opusHeaderOK(extra), job.kind != 5 || vorbisHeaderOK(extra) else { throw Failure.codec }
        let opened = extra.withUnsafeBytes {
            tx_open(Int32(job.kind), Int32(openRate(job)), Int32(clamping: job.channels), Int32(clamping: job.bits),
                    $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count), Int32(clamping: job.outChannels), Int32(clamping: job.bitrate))
        }
        guard let tx = opened else { throw Failure.codec }
        defer { tx_close(tx) }

        let size = Int(tx_frame_size(tx))                        // 1536
        guard size > 0 else { throw Failure.codec }
        let need = job.frames + 1                                // 多编一帧预热，最后丢掉
        // 编码器自己有 256 个采样的延迟，再加一整帧预热：从网格起点之前 1280 个采样开始喂，丢掉第一帧，后面每帧正好落在网格上
        let target = clamp(job.start) - 1280
        let limit = unitLimit(job)
        var made = 0, got = 0, lead = 0, started = false

        /// 补静音凑满一帧，马上编掉。攒几百帧一起编的话，编码器每吃一帧都把队列里剩下的往前挪一遍：帧数翻一倍，时间翻四倍
        func quiet() throws {
            try Task.checkCancellation()
            guard tx_tail(tx, Int32(max(0, size - Int(tx_pcm_len(tx))))) >= 0 else { throw Failure.memory }
            guard tx_encode(tx, 1) == 1 else { throw Failure.codec }
            made += 1
        }

        for unit in job.units {
            try Task.checkCancellation()
            if made >= need { break }
            // TrueHD / MLP 只能从 major sync（MKV 的关键帧）开始解
            if !started, job.kind == 2 || job.kind == 3, !unit.key { continue }
            let t = clamp(unit.t)
            // 声音比这一段晚开始（中间缺了一截）：整帧的静音先编掉，剩下不到一帧的下面补在前头
            while !started, made < need, t - target - Int64(made * size) >= Int64(size) { try quiet() }
            if made >= need { break }

            let r = unit.range
            guard !r.isEmpty, r.count <= limit, r.lowerBound >= 0, r.upperBound <= payload.count, let base = payload.baseAddress else { continue }
            let n = Int(tx_decode(tx, base + r.lowerBound, Int32(r.count)))
            guard n >= 0 else { throw Failure.memory }
            if !started {
                if n == 0 { continue }
                started = true
                let d = target + Int64(made * size) - t          // 正：先丢掉多出来的采样；负：前面补静音
                if d >= 0 { lead = Int(min(d, 1_000_000_000)) }
                else if tx_pad(tx, Int32(-d)) < 0 { throw Failure.memory }
            }
            if lead > 0 { lead -= Int(tx_skip(tx, Int32(lead))) }
            if lead == 0 {
                let m = Int(tx_encode(tx, Int32(need - made)))
                guard m >= 0 else { throw Failure.codec }
                made += m
            }
            got += n
            if got > need * size + maxLead { break }
        }
        if lead > 0 { _ = tx_skip(tx, Int32(lead)) }
        while made < need { try quiet() }

        guard Int(tx_nframes(tx)) == need, let sizes = tx_sizes(tx), let out = tx_out(tx) else { throw Failure.codec }
        let total = Int(tx_out_len(tx))
        var frames: [Data] = [], at = Int(sizes[0])              // 第一帧是预热的
        frames.reserveCapacity(job.frames)
        for i in 1..<need {
            let n = Int(sizes[i])
            guard n > 0, at + n <= total else { throw Failure.codec }
            frames.append(Data(bytes: out + at, count: n))
            at += n
        }
        return frames
    }

    private static func clamp(_ t: Int64) -> Int64 { min(max(t, -maxTime), maxTime) }
    #endif
}
