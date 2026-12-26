import Foundation

/// 网速撑不住原画的时候。先换更快的线路（ExternalStore+Net），再看别处有没有同一部、放得动的（ExternalStore+Twin.lighter），
/// 都没有才请那台服务器压小一点再传（ExternalPlayback.ease）。
/// 播放器只管数卡了几回；一秒来了多少、压不压、压到多少，在这里算。「我的 › 播放 › 自动降低画质」关掉就不换也不压。
/// 片库的影片也用这里的算法：换同一部小一点的一份（PlayerCoordinator.shrink）
enum ExternalEase {
    static let key = "cuven_auto_ease"
    /// 没动过的是开着
    static var isOn: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    /// 能压到的几档：连声音，一秒多少 bit。再低就看不清了
    static let steps = [20, 15, 12, 10, 8, 6, 5, 4, 3, 2, 1.5, 1].map { Int($0 * 1_000_000) }

    /// 平均一秒要几个字节。不知道多大、多长的是 nil
    static func need(_ size: Int64?, _ seconds: Double?) -> Double? {
        guard let size, size > 0, let seconds, seconds.isFinite, seconds > 1 else { return nil }
        return Double(size) / seconds
    }

    /// 从头一回卡到现在，一秒来了几个字节。got：这中间真收了多少，数得出的照它算：卡的多半是码率高出平均两三倍的那一段，
    /// 照放了几秒折回去，网速会少算一大截。数不出的（换过线路）：每一回卡，手上的都放空了，中间放掉的正好是收到的。
    /// played：放了几秒；took：过了几秒。中间跳过位置的算不出来，当它只有一半
    static func pace(need: Double, played: Double, took: Double, jumped: Bool = false, got: Int64? = nil) -> Double {
        if let got, got > 0, took > 5 { return Double(got) / took }
        guard !jumped, took > 5, played.isFinite, played >= 0 else { return need / 2 }
        return need * min(max(played / took, 0.05), 0.95)
    }

    /// 压到哪一档：这个网速的七成半以内最高的，还要比现在少三成（少不了多少的白转一遍）。放得动的不压
    static func cap(need: Double, pace: Double) -> Int? {
        guard need > pace * 0.9 else { return nil }
        let top = min(pace * 0.75, need * 0.7) * 8
        return steps.first { Double($0) <= top } ?? steps.last.flatMap { Double($0) <= need * 0.7 * 8 ? $0 : nil }
    }

    /// 压小的那一份放着，最近几段来得有多快：一秒几个字节。等它给的时间也算进去，只会量少、不会量多。
    /// 不到三段、段太小的（一来一回就占去大半）量不准，是 nil
    static func pace(_ parts: [(bytes: Int, took: Double)]) -> Double? {
        let l = parts.filter { $0.bytes >= 64 * 1024 }, took = l.reduce(0) { $0 + $1.took }
        guard l.count > 2, took > 0 else { return nil }
        return Double(l.reduce(0) { $0 + $1.bytes }) / took
    }

    /// 网好了：量到的比原画要的多三成以上
    static func isBack(need: Double, pace: Double) -> Bool { pace >= need * 1.3 }

    /// 播放器一直在等的时候，隔几秒看一眼一共收了多少：连着十几秒都在来、又不够它放的，才是线路慢。
    /// 几乎什么都没来的那几秒不算，从头量：那是服务器还没给（网盘开文件、刚开始转码、在等它转出下一段），线路可能快得很
    struct Wait {
        private var from: (at: Date, got: Int64)?
        private var last: Int64

        init(_ got: Int64, at: Date) { (from, last) = ((at, got), got) }

        /// 没在等、挂起过
        mutating func stop() { from = nil }

        /// gap：离上一眼几秒。真的慢才有：现在一秒来几个字节
        mutating func look(_ got: Int64, at now: Date, gap: Double, need: Double?) -> Double? {
            let recent = Double(got - last) / max(gap, 1), idle = got - last < 32 * 1024
            last = got
            guard let f = from, !idle else { from = (now, got); return nil }
            let took = now.timeIntervalSince(f.at), pace = max(Double(got - f.got) / max(took, 1), recent)
            guard took >= 12, got - f.got >= 256 * 1024, let need, pace < need * 0.9 else { return nil }
            from = nil
            return pace
        }
    }
}

extension ExternalStream {
    /// 画面是不是 HDR。服务器没写范围的（老的 Emby、没探过的）不知道
    var hdr: Bool? {
        guard let range else { return nil }
        if ["hdr", "hlg", "dovi", "dolby", "hyperloggamma"].contains(where: { range.contains($0) }) { return true }
        return range.contains("sdr") ? false : nil
    }

    /// 平均一秒要几个字节。压过的照说好的算；有的（远端的文件）服务器不说多大，照它说的码率
    var need: Double? {
        cap.map { Double($0) / 8 } ?? whole
    }

    /// 原画平均一秒要几个字节，不管压没压过
    var whole: Double? { ExternalEase.need(size, duration) ?? rate.flatMap { $0 > 0 ? Double($0) / 8 : nil } }
}
