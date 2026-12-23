import Foundation

/// TS、VOB 没有索引：一边读一边记「文件的哪儿是片子的几分几秒」，要跳到某个时刻时照着猜位置。
/// 片子的时间一律是微秒，从第一个能看的画面算起；文件里写的是 90 kHz 的 33 位计数，26 个半小时绕一圈
final class EngineClock: @unchecked Sendable {
    struct Point: Equatable, Sendable { var pos: Int64; var t: Int64 }

    /// 从文件的哪儿起，写着的时间加多少才是片子的时间。几段录像接成的文件，每段各有各的起点
    private struct Piece { var pos: Int64; var offset: Int64 }

    private static let wrap: Int64 = 1 << 33
    /// 前后两包差这么多就不是正常的走法了
    static let jump: Int64 = 10_000_000

    private let lock = NSLock()
    private var pieces: [Piece]
    private var points: [Point]
    /// 蓝光的播放列表写明了每一段是片子的几分几秒到几分几秒：位置落在哪段就照哪段算，段外面的（切口两边多出来的几帧）不要
    private var spans: [Range<Int64>]?
    let isMapped: Bool

    /// first：第一个能看的画面，文件里写的时间和它在文件里的位置
    init(first raw: Int64, at pos: Int64) {
        pieces = [Piece(pos: 0, offset: -raw)]
        points = [Point(pos: max(0, pos), t: 0)]
        isMapped = false
    }

    /// 光盘镜像里的：接口、索引都现成（ExternalDisc）。没有的是 nil
    init?(_ disc: ExternalDisc) {
        guard let length = disc.duration.map({ Int64($0 * 1e6) }), let first = disc.joints.first, first.pos == 0 else { return nil }
        let size = disc.extents.reduce(0) { $0 + $1.count }, starts = disc.joints.map(\.t), ends = starts.dropFirst() + [length]
        guard zip(starts, ends).allSatisfy({ $0 < $1 }) else { return nil }
        pieces = disc.joints.map { Piece(pos: $0.pos, offset: Self.ticks($0.t) - $0.raw) }
        spans = zip(starts, ends).map { $0..<$1 }
        isMapped = true
        points = []
        var all = disc.joints.map { Point(pos: $0.pos, t: $0.t) } + [Point(pos: size, t: length)]
        all += stride(from: 0, to: disc.points.count - 1, by: 2).map { Point(pos: disc.points[$0], t: disc.points[$0 + 1]) }
        for p in all.sorted(by: { ($0.pos, $0.t) < ($1.pos, $1.t) }) where points.last.map({ $0.pos < p.pos && $0.t < p.t }) ?? true { points.append(p) }
    }

    /// 第一个能看的画面当 0
    func start(at t: Int64) {
        sync {
            for i in pieces.indices { pieces[i].offset -= Self.ticks(t) }
            for i in points.indices { points[i].t -= t }
            spans = spans?.map { $0.lowerBound - t..<$0.upperBound - t }
        }
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    static func us(_ ticks: Int64) -> Int64 { ticks * 100 / 9 }
    private static func ticks(_ us: Int64) -> Int64 { us * 9 / 100 }

    /// 接起来的几段（1 = 一整段）
    var pieceCount: Int { sync { pieces.count } }

    /// 文件里写的时刻 → 片子的时刻。near：画面走到哪儿了（刚跳过来的没有）。
    /// 突然跳走了的：turning 的话从这里起另算一段、接着前面往下走，不然回 nil（声音等画面先认）
    func time(_ raw: Int64, at pos: Int64, near: Int64?, turning: Bool) -> Int64? {
        sync {
            let i = pieces.lastIndex { $0.pos <= pos } ?? 0
            func closest(_ p: Piece, _ goal: Int64) -> Int64 {
                let t = Self.us(raw + p.offset), turn = Self.us(Self.wrap)
                return t + Int64((Double(goal - t) / Double(turn)).rounded()) * turn
            }
            if let spans {
                let i = pieces.lastIndex { $0.pos <= pos + 8 } ?? 0, t = closest(pieces[i], spans[i].lowerBound)
                // 离出点只差几毫秒的那一帧不算：出点写得不齐
                return t >= spans[i].lowerBound - 1_000 && t < spans[i].upperBound - 5_000 ? t : nil
            }
            guard let near else { return closest(pieces[i], guess(pos)) }
            let all = [i, i - 1, i + 1].filter(pieces.indices.contains).map { closest(pieces[$0], near) }
            if let t = all.min(by: { abs($0 - near) < abs($1 - near) }), abs(t - near) <= Self.jump { return t }
            guard turning, pieces.count < 4096 else { return nil }
            let t = near + 40_000
            pieces.insert(Piece(pos: pos, offset: Self.ticks(t) - raw), at: i + 1)
            points.removeAll { $0.pos >= pos }
            return t
        }
    }

    /// 两处之间隔着的时间（微秒），只看文件里写的
    static func span(_ a: Int64, _ b: Int64) -> Int64 { us(((b - a) % wrap + wrap) % wrap) }

    // MARK: 位置 ↔ 时刻

    /// 记下一处。离得太近的、和前后对不上的不记
    func learn(_ p: Point) {
        sync {
            let i = points.firstIndex { $0.pos > p.pos } ?? points.count
            if i > 0, p.pos - points[i - 1].pos < 1 << 20 || p.t <= points[i - 1].t { return }
            if i < points.count, p.t >= points[i].t { return }
            points.insert(p, at: i)
        }
    }

    /// t 前面最近的一处、后面最近的一处
    func around(_ t: Int64) -> (before: Point, after: Point?) {
        sync {
            let i = points.firstIndex { $0.t > t } ?? points.count
            return (points[max(0, i - 1)], i < points.count ? points[i] : nil)
        }
    }

    /// 照记下的几处推这个位置大概是几分几秒
    private func guess(_ pos: Int64) -> Int64 {
        let i = max(1, points.firstIndex { $0.pos > pos } ?? points.count - 1)
        guard i < points.count else { return points[0].t }
        let a = points[i - 1], b = points[i]
        return a.t + Int64(Double(pos - a.pos) / Double(max(1, b.pos - a.pos)) * Double(b.t - a.t))
    }
}
