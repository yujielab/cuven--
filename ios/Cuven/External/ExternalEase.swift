import Foundation

/// 网速撑不住原画的时候。先换更快的线路（ExternalStore+Net），再看别处有没有同一部、放得动的（ExternalStore+Twin.lighter），
/// 都没有才请那台服务器压小一点再传（ExternalPlayback.ease）。
/// 播放器只管数卡了几回；一秒来了多少、压不压、压到多少，在这里算。「我的 › 播放 › 自动降低画质」关掉就不换也不压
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

    /// 从头一回卡到现在，一秒来了几个字节：每一回卡，手上的都放空了，中间放掉的正好是收到的。
    /// played：放了几秒；took：过了几秒。中间跳过位置的算不出来，当它只有一半
    static func pace(need: Double, played: Double, took: Double, jumped: Bool = false) -> Double {
        guard !jumped, took > 5, played.isFinite, played >= 0 else { return need / 2 }
        return need * min(max(played / took, 0.05), 0.95)
    }

    /// 压到哪一档：这个网速的七成半以内最高的，还要比现在少三成（少不了多少的白转一遍）。放得动的不压
    static func cap(need: Double, pace: Double) -> Int? {
        guard need > pace * 0.9 else { return nil }
        let top = min(pace * 0.75, need * 0.7) * 8
        return steps.first { Double($0) <= top } ?? steps.last.flatMap { Double($0) <= need * 0.7 * 8 ? $0 : nil }
    }

    /// 压过以后颜色还对不对。HDR 的画面压成普通的，要先换算颜色：Jellyfin、Plex 装好就会；Emby 的要主人另外开，
    /// 没开的压出来颜色是错的，又问不出来它开没开，所以不压
    static func keepsColor(_ kind: ExternalKind, hdr: Bool?) -> Bool { kind != .emby || hdr == false }
}

extension ExternalStream {
    /// 平均一秒要几个字节。压过的照说好的算；有的（远端的文件）服务器不说多大，照它说的码率
    var need: Double? {
        if let cap { return Double(cap) / 8 }
        return ExternalEase.need(size, duration) ?? rate.flatMap { $0 > 0 ? Double($0) / 8 : nil }
    }
}
