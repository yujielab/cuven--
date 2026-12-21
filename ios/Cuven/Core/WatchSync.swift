import Foundation

// MARK: - 一起看的校时
//
// 要知道的是「服务器时间 − 本机时间」差多少毫秒（本机用单调时钟）。量法：发 ping 时记下本机时间 c，服务器回它那一刻的
// 时间 s，收到时又过了 rtt 毫秒。服务器回的那一刻，本机时间一定在 c 和 c + rtt 之间，所以差值落在 [s − (c + rtt), s − c]
// 这一段里——上行快的那几次把上限压低，下行快的那几次把下限抬高。把最近几分钟的这些段取交集、用中点：
//   · 比「取来回最快的那一次的中点」准（上行、下行各用最快的那次，不用同一次都快）；
//   · 平稳：新量的一次只会把交集收窄，估计值在原来的范围里动一点；以前最快的那次滚出窗口时会跳一下。
// 两边的时钟走得不一样快（晶振差几十 ppm），旧的那些段按过了多久放宽一点；还是对不上（时钟被调过）就不要更旧的了。

struct WatchClock {
    private struct Sample {
        /// 量到这一次时的本机时间（毫秒）
        var at: Double
        /// 这一次说明差值在 lo…hi 之间
        var lo: Double
        var hi: Double
    }

    /// 只用最近 5 分钟、最多 48 次的
    private static let window: Double = 300_000
    private static let maxSamples = 48
    /// 两边时钟的快慢最多差这么多（万分之一）：旧的段每过 1 秒两头各放宽 0.1 毫秒
    private static let skew = 0.0001

    private var samples: [Sample] = []
    /// 服务器时间 − 本机时间（毫秒）
    private(set) var offset: Double = 0

    /// 量过没有（没量过时 offset 只是连上那一下粗估的）
    var isSynced: Bool { !samples.isEmpty }

    mutating func reset() {
        samples = []
        offset = 0
    }

    /// 连上时服务器给的时间（没算路上花的时间，差一个单程）：还没量过时先用它
    mutating func seed(server s: Double, now: Double) {
        guard samples.isEmpty else { return }
        offset = s - now
    }

    /// 量到一次：c 是发 ping 时的本机时间，rtt 是来回用了多久，s 是服务器回它那一刻的时间（都是毫秒）
    mutating func add(sent c: Double, rtt: Double, server s: Double) {
        guard c.isFinite, s.isFinite, rtt.isFinite, rtt >= 0 else { return }
        let now = c + rtt
        samples.append(Sample(at: now, lo: s - now, hi: s - c))
        samples.removeAll { now - $0.at > Self.window || $0.at > now }
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
        // 从最新的往回取交集；碰到对不上的（两边时钟差得比放宽的还多：有一边被调过），它和更旧的都不要了
        var lo = -Double.infinity, hi = Double.infinity
        for i in stride(from: samples.count - 1, through: 0, by: -1) {
            let x = samples[i]
            let slack = (now - x.at) * Self.skew
            let l = max(lo, x.lo - slack), h = min(hi, x.hi + slack)
            if l > h {
                samples.removeFirst(i + 1)
                break
            }
            lo = l
            hi = h
        }
        offset = (lo + hi) / 2
    }
}
