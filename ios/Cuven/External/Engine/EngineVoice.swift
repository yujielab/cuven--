#if canImport(CuvenVx)
import CuvenVx
import Foundation

/// 一截装好的 fMP4 声音解成单声道的 PCM，给听写用（GlossHearing）。整截都在内存里，开完就关
enum EngineVoice {
    private final class Tap {
        let data: Data
        init(_ d: Data) { data = d }
    }

    /// data：开头带着 init 的 fMP4，时间是片子自己的。解不了的是 nil
    static func mono(_ data: Data) -> GlossSound? {
        let tap = Tap(data)
        var s = VXSource(read: { o, pos, to, len in
            guard let o, let to, pos >= 0, len > 0 else { return -1 }
            let d = Unmanaged<Tap>.fromOpaque(o).takeUnretainedValue().data
            guard pos < d.count else { return 0 }
            let n = min(Int(len), d.count - Int(pos))
            d.copyBytes(to: to, from: (d.startIndex + Int(pos))..<(d.startIndex + Int(pos) + n))
            return Int32(n)
        }, stop: { _ in 0 }, opaque: Unmanaged.passUnretained(tap).toOpaque(), size: Int64(data.count))
        return withExtendedLifetime(tap) {
            var error: Int32 = 0
            guard let v = vx_open(&s, "voice.mp4", 0, &error) else { return nil }
            defer { vx_close(v) }
            var x = VXStream()
            guard let i = (0..<vx_count(v)).first(where: { vx_stream(v, $0, &x); return x.kind == 2 }), let d = vx_audio_open(v, i) else { return nil }
            defer { vx_audio_close(d) }
            vx_stream(v, i, &x)
            let tick = Double(max(1, x.tb_num)) / Double(max(1, x.tb_den))
            var pick = [i]
            vx_select(v, &pick, 1)
            var out: [Float] = [], rate = 0.0, start: Double?, p = VXPacket()
            while vx_read(v, &p) == 1 {
                if start == nil, p.pts != Int64.min { start = Double(p.pts) * tick }
                var pcm: UnsafePointer<Float>?, channels: Int32 = 0, hz: Int32 = 0
                let n = Int(vx_audio_decode(d, &p, &pcm, &channels, &hz)), c = Int(channels)
                guard n > 0, c > 0, hz > 0, let pcm else { continue }
                if rate == 0 { rate = Double(hz) }
                guard Double(hz) == rate else { continue }
                out.reserveCapacity(out.count + n)
                for k in 0..<n {
                    let f = pcm + k * c
                    // 说话多半在中间那一声道：左右的压低一点。两声道的平均一下
                    out.append(c >= 3 ? f[2] * 0.7 + (f[0] + f[1]) * 0.25 : c == 2 ? (f[0] + f[1]) * 0.5 : f[0])
                }
            }
            guard rate > 0, !out.isEmpty else { return nil }
            return GlossSound(samples: out, rate: rate, start: start ?? 0)
        }
    }
}
#endif
