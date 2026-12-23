import Foundation

/// 转码音轨（DTS、TrueHD… → AC-3）的分段算术；编解码本身在 RemuxAudio。
/// 每段的起点落在全局的 AC-3 帧网格上，比视频的分段点晚约 0.35 秒：留给解码器从这一段第一帧开始热身
/// （TrueHD 要等到 major sync，DTS 的滤波器组要收敛）。末尾再多要一点，最后一帧的重叠区也用真的采样：
/// 相邻两段接缝两边算的是同一段声音，不出爆音
enum RemuxTranscode {
    /// longest：一段最多转这么多秒。索引坏了的文件能写出几年长的一段，编码器会一直编下去
    private static let frame = 1536, margin = 0.35, limit = 64 << 20, longest = 600

    private static func track(_ index: RemuxIndex, _ i: Int) -> (audio: RemuxIndex.Audio, source: RemuxIndex.Source)? {
        guard index.audio.indices.contains(i), index.audio[i].mode == .transcode, let s = index.audio[i].source else { return nil }
        return (index.audio[i], s)
    }

    /// 各段从第几个采样起，比段数多一个
    private static func bounds(_ index: RemuxIndex, _ a: RemuxIndex.Audio) -> [Int] {
        let n = index.segmentCount, rate = Double(a.timescale), start = Double(a.anchor)
        let lead = Double(1280 + RemuxMath.rounded(margin * rate))
        func grid(_ x: Double) -> Int { RemuxMath.int((x / Double(frame)).rounded(.up) * Double(frame)) }
        var out = [a.anchor]
        for k in 1..<max(1, n) {
            out.append(max(out[k - 1] + frame, a.anchor + grid(index.seconds(index.cuts[k * 3 + 2]) * rate - start + lead)))
        }
        out.append(max(out[out.count - 1] + frame, a.anchor + max(frame, grid(index.duration * rate - start))))
        return out
    }

    static func durations(_ index: RemuxIndex, _ i: Int) -> [Double] {
        guard let a = track(index, i)?.audio, index.segmentCount > 0 else { return [] }
        let b = bounds(index, a)
        return (0..<index.segmentCount).map { RemuxMath.round(Double(b[$0 + 1] - b[$0]) / Double(a.timescale) * 1000) / 1000 }
    }

    /// 源帧要到这个时刻（含）为止，单位纳秒；多半落在下一段开头
    static func until(_ index: RemuxIndex, _ i: Int, _ segment: Int) -> Int64 {
        guard let a = track(index, i)?.audio, (0..<index.segmentCount).contains(segment) else { return .min }
        let end = bounds(index, a)[segment + 1]
        return Int64(RemuxMath.int((Double(end + 256 + 2 * frame) / Double(a.timescale) * 1e9).rounded(.down)))
    }

    /// frames：这一段的源帧，后面接着下一段的，到 until 为止（多给了没关系）。
    /// even：各帧的时刻合起来算（见 times）。Worker 没有这一步，测试和它比的时候关掉
    static func job(_ index: RemuxIndex, _ i: Int, _ segment: Int, frames: [RemuxFrame], even: Bool = true) -> RemuxAudioJob {
        guard let (a, s) = track(index, i), (0..<index.segmentCount).contains(segment) else {
            return RemuxAudioJob(kind: 0, rate: 0, channels: 0, bits: 0, extra: nil, outChannels: 0, bitrate: 0, start: 0, frames: 0, units: [], payload: Data())
        }
        let b = bounds(index, a), last = until(index, i, segment)
        var units: [RemuxAudioJob.Unit] = [], payload = Data()
        payload.reserveCapacity(min(limit, frames.reduce(0) { $0 + $1.data.count }))
        let used = frames.prefix { $0.ns <= last }, exact = even ? times(s, used) : nil
        for (f, t) in zip(used, exact ?? used.map { Double($0.ns) }) {
            if payload.count > limit { break }
            var ns = t
            // 毫秒精度的时间戳吸回源帧自己的网格
            if exact == nil, s.frameNs > 0 { ns = s.anchorNs + RemuxMath.round((ns - s.anchorNs) / s.frameNs) * s.frameNs }
            let from = payload.count
            payload.append(f.data)
            units.append(RemuxAudioJob.Unit(t: Int64(RemuxMath.rounded(ns * Double(a.timescale) / 1e9)), key: f.key, range: from..<payload.count))
        }
        return RemuxAudioJob(kind: s.kind, rate: s.rate, channels: s.channels, bits: s.bits, extra: s.extra, outChannels: a.channels, bitrate: a.bitrate,
                             start: Int64(b[segment]), frames: min(longest * a.timescale, b[segment + 1] - b[segment] + frame / 2) / frame,
                             units: units, payload: payload)
    }

    /// 转好的 AC-3 帧 → 媒体分段（前后各半，两个 moof）
    static func fragments(_ index: RemuxIndex, _ i: Int, _ segment: Int, ac3: [Data]) -> Data {
        guard let a = track(index, i)?.audio, (0..<index.segmentCount).contains(segment), !ac3.isEmpty else { return Data() }
        let start = bounds(index, a)[segment] + RemuxIndex.shift * a.timescale, half = (ac3.count + 1) / 2
        var out = Data()
        for (n, part) in [0..<half, half..<ac3.count].enumerated() where !part.isEmpty {
            let samples = part.map { RemuxRun.Sample(duration: frame, size: ac3[$0].count) }
            let run = RemuxRun(id: 1, video: false, base: start + part.lowerBound * frame, samples: samples)
            out.append(contentsOf: RemuxRun.header(segment * 10000 + 1 + n, [run]))
            for j in part { out.append(ac3[j]) }
        }
        return out
    }

    /// 每一帧准确的时刻（纳秒）。文件里写的多半只精确到毫秒，TrueHD 一帧才 0.83 毫秒：拿单独一帧去认，几帧里就有一帧认错，
    /// 编码时整段跟着错开，接缝上一声轻响。这里把一段里的帧首尾接起来，开头取每一帧推出来的平均。
    /// 对不上的（中间缺了几帧、看不出一帧多长）是 nil，照文件里写的来
    private static func times(_ s: RemuxIndex.Source, _ frames: ArraySlice<RemuxFrame>) -> [Double]? {
        guard let first = frames.first.map({ Double($0.ns) }) else { return nil }
        var at = 0.0, out: [Double] = [], off = 0.0
        out.reserveCapacity(frames.count)
        for f in frames {
            guard let d = length(s, RemuxBytes(f.data.prefix(16)), f.data.count) else { return nil }
            out.append(at)
            off += Double(f.ns) - first - at
            at += d
        }
        off /= Double(out.count)
        guard zip(frames, out).allSatisfy({ abs(Double($0.ns) - first - $1 - off) <= 1.05e6 }) else { return nil }
        return out.map { first + off + $0 }
    }

    /// 一帧准确多长（纳秒）：看它开头几个字节，或者看多大。Vorbis 和没有核心的 DTS 看不出来
    private static func length(_ s: RemuxIndex.Source, _ d: RemuxBytes, _ size: Int) -> Double? {
        switch s.kind {
        case 1:
            // DTS 核心：同步字、FTYPE 1 位、SHORT 5、CPF 1、NBLKS 7、FSIZE 14、AMODE 6、SFREQ 4
            let rate = [0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 96000, 192_000][(d[8] >> 2) & 15]
            guard d.be(0, 4) == 0x7FFE_8001, rate > 0 else { return nil }
            return Double((((d[4] & 1) << 6 | d[5] >> 2) + 1) * 32) * 1e9 / Double(rate)
        case 2, 3: return 1e9 / (s.rate % 44100 == 0 ? 1102.5 : 1200)
        case 4: return size > 0 ? Double(opusSamples(d.data)) * 1e9 / 48000 : nil
        case 6...11, 14: return Double(size / max(1, s.channels * ((s.bits == 0 ? 16 : s.bits) >> 3))) * 1e9 / Double(s.rate)
        case 12, 13: return 1152 * 1e9 / Double(s.rate)
        default: return nil
        }
    }

    /// 一帧多久（纳秒）：一个块里装了几帧时，后面几帧的时间靠它推
    static func advance(_ s: RemuxIndex.Source, _ d: Data) -> Double {
        switch s.kind {
        case 4: return Double(opusSamples(d)) * 1e9 / 48000
        case 6...11, 14: return Double(d.count) / Double(max(1, s.channels * ((s.bits == 0 ? 16 : s.bits) >> 3))) * 1e9 / Double(s.rate)
        default: return s.frameNs > 0 ? s.frameNs : 20e6
        }
    }

    /// 引擎拆出来的（TS、VOB）没写一帧多长：看这一帧自己（纳秒）。DTS 是 10.67 毫秒，当成 20 毫秒的话每段都对不齐，接缝上「嗒」的一声
    static func span(_ s: RemuxIndex.Source, _ d: Data) -> Double {
        length(s, RemuxBytes(d.prefix(16)), d.count) ?? (s.kind == 1 ? 512e9 / Double(max(1, s.rate)) : advance(s, d))
    }

    /// Opus 一个包几个采样（48k），看第一个字节
    private static func opusSamples(_ d: Data) -> Int {
        guard let toc = d.first.map(Int.init) else { return 960 }
        let c = toc >> 3
        let one = c < 12 ? [480, 960, 1920, 2880][c & 3] : c < 16 ? [480, 960][c & 1] : [120, 240, 480, 960][c & 3]
        let n = [1, 2, 2, Int(d.dropFirst().first ?? 0) & 0x3F][toc & 3]
        return one * n
    }
}
