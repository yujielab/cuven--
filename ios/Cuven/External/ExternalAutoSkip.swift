import Foundation

/// 「自动跳过片头」：放到片头、前情提要时，这一次该不该自己跳。一集一份。
///
/// 自己放到开头的才跳。人把进度拖进片头里的，是想看它；跳过以后又回来的（点了「返回片头」、自己拖回来），这一集不再跳
struct ExternalAutoSkip: Equatable, Sendable {
    /// 离开头不到这么多秒，才算刚放到
    static let arrive = 1.5
    /// 标记是开播以后才问到的：一开头就是片头的，放了这么多秒以内照样跳
    static let late = 10.0

    /// 人最近一次把进度拖到哪儿
    private var landed: Double?
    private var furthest = 0.0
    /// 跳过的那一截
    private(set) var last: ClosedRange<Double>?
    /// 这一集不再自己跳
    private(set) var isOver = false

    /// 进度跳到了 t，不是这里跳的
    mutating func jumped(to t: Double) {
        guard t.isFinite else { return }
        // 开播那一下也算「跳到 0」
        if t < Self.arrive, furthest < 1, last == nil { return }
        landed = t
        furthest = max(furthest, t)
        if let l = last, t < l.upperBound - 1 { isOver = true }
    }

    /// 点了「返回片头」
    mutating func refuse() { isOver = true }

    /// 放到 t 了：该跳就说跳哪一截。fresh：标记刚到手，头一次看
    mutating func skip(at t: Double, _ m: ExternalMarks, fresh: Bool = false) -> ClosedRange<Double>? {
        guard t.isFinite else { return nil }
        defer { furthest = max(furthest, t) }
        guard !isOver, let (s, from) = m.stretch(at: t), s.kind != .ad, !s.tapOnly else { return nil }
        if let l = landed, l > from - 0.5, l < s.to { return nil }
        guard t - from < (fresh && from < 1 ? Self.late : Self.arrive) else { return nil }
        last = from...s.to
        return last
    }
}
