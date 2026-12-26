import Foundation

/// 片子自带、文件里没记每句在哪儿的那条：一段一段拆出来（GlossLive 往下读的那一头，只有它那一个任务在用）
final class GlossLoose: @unchecked Sendable {
    private let index: RemuxIndex, sub: Int
    /// 第 k 段的字幕块；手上还没有的是 nil
    private let blocks: @Sendable (_ k: Int) async -> [RemuxSubtitleBlock]?
    private var at = 0

    init(_ index: RemuxIndex, _ sub: Int, blocks: @escaping @Sendable (_ k: Int) async -> [RemuxSubtitleBlock]?) {
        (self.index, self.sub, self.blocks) = (index, sub, blocks)
    }

    func read(_ from: Double?) async -> GlossLive.Step {
        if let from { at = ExternalReel.segment(index, at: from) ?? index.segmentCount }
        guard at < index.segmentCount else { return .end }
        guard let b = await blocks(at) else { return .later }
        defer { at += 1 }
        return .lines(RemuxSubtitles.cues(index, sub: sub, blocks: b), through: RemuxSubtitles.window(index, at).1)
    }
}

/// 原文不是现成一整份、要一截一截来的（ExternalGloss 翻的那一头照旧）：
/// · 片子自带、文件里却没记每句在哪儿的：从播放器已经取回来的数据里拆出来；
/// · 一条字幕都没有的：手机从音轨里听写（GlossHearing）。
///
/// 从播放器要的地方往下读，最多领先几分钟；人跳到别处，就从那儿另起一段，读过的不再读。
/// 二十几句或者一分钟收成一批交出去翻；播放器已经等着的，有几句先收几句。状态都在 lock 里动
final class GlossLive: GlossText, @unchecked Sendable {
    /// 往下读一截，回来的
    enum Step: Sendable {
        /// 几句原文；到第 through 秒为止都读过了，这以前不会再有新的
        case lines([RemuxCue], through: Double)
        /// 那儿的数据手上还没有：过一会儿再来
        case later
        /// 到片尾了
        case end
        /// 读不了（没有这种语言的听写、画面上本来就有中文）：以后都不用再来
        case never
    }

    /// from：从第几秒另起一段；nil = 接着上一截
    typealias Read = @Sendable (_ from: Double?) async -> Step

    struct Rules: Sendable {
        /// 最多领先播放器要到的地方这么多秒
        var lead = 240.0
        /// 一批多少句、多长
        var size = 26, span = 60.0
        /// 播放器这么久没来要，就歇着（暂停了、选了别的字幕）
        var idle = 60.0
        /// 手上没有数据时隔多久再看
        var nap = 1.0
    }
    nonisolated(unsafe) static var rules = Rules()

    /// 收好的一批，管到第 to 秒；reach：里面挂得最久的一句到什么时候。before、after：接在前面、后面的是第几批
    private struct Piece {
        var batch: GlossBatch
        var to: Double
        var before: Int?, after: Int?
        var reach: Double

        init(_ b: GlossBatch, to t: Double, before n: Int? = nil) {
            (batch, to, before) = (b, t, n)
            reach = max(t, b.cues.map(\.end).max() ?? t)
        }
    }

    /// 连着读过的一段
    private struct Stretch {
        var from: Double, through: Double
        /// 还没收成一批的，从 since 起
        var open: [RemuxCue] = []
        var since: Double
        var last: Int?
        var ended = false
    }

    let lang: String
    let heard: Bool
    private let read: Read
    private let shut: @Sendable () -> Void
    private let lock = NSLock()
    private let gate = ReelGate()
    private var pieces: [Piece] = []
    private var stretches: [Stretch] = []
    /// 播放器最近要的是哪一截、什么时候要的
    private var need: (from: Double, to: Double, at: Date)?
    private var job: Task<Void, Never>?
    private var hopeless = false
    private var closed = false
    /// 两段接上了：读的那头还停在原来的地方，要跳过去
    private var skipped = false

    /// kept：上次听出来的，存在本机
    init(lang: String, heard: Bool, kept: [(batch: GlossBatch, to: Double)] = [], read: @escaping Read, close: @escaping @Sendable () -> Void = {}) {
        self.lang = lang
        self.heard = heard
        self.read = read
        shut = close
        for k in kept.sorted(by: { $0.batch.from < $1.batch.from }) where k.to > k.batch.from {
            let n = pieces.count
            if let s = stretches.indices.last, abs(stretches[s].through - k.batch.from) < 0.05 {
                pieces.append(Piece(k.batch, to: k.to, before: stretches[s].last))
                if let b = stretches[s].last { pieces[b].after = n }
                (stretches[s].through, stretches[s].since, stretches[s].last) = (k.to, k.to, n)
            } else if stretches.last.map({ $0.through <= k.batch.from }) ?? true {
                pieces.append(Piece(k.batch, to: k.to))
                stretches.append(Stretch(from: k.batch.from, through: k.to, since: k.to, last: n))
            }
        }
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func close() {
        let old = sync { () -> Task<Void, Never>? in
            closed = true
            defer { job = nil }
            return job
        }
        old?.cancel()
        gate.open()
        shut()
    }

    // MARK: 要

    func ready(from: Double, to: Double, within seconds: Double) async {
        let until = Date().addingTimeInterval(seconds)
        sync {
            need = (from, to, Date())
            if job == nil, !closed, !hopeless { job = Task { [weak self] in await self?.run() } }
        }
        gate.open()
        while !Task.isCancelled {
            let m = gate.mark, left = until.timeIntervalSinceNow
            if left <= 0 || sync({ closed || hopeless || covers(from, to) }) { break }
            _ = await gate.wait(since: m, seconds: left)
        }
        // 播放器等着的：有几句先收几句
        sync { if let s = stretch(at: from), stretches[s].since < to { cut(s) } }
    }

    func first(from: Double, to: Double) async -> Int? {
        sync { pieces.indices.filter { pieces[$0].reach > from && pieces[$0].batch.from < to }.min { pieces[$0].batch.from < pieces[$1].batch.from } }
    }

    /// 没收成一批的也算
    func lines(from: Double, to: Double) async throws -> [RemuxCue] {
        sync { (pieces.flatMap(\.batch.cues) + stretches.flatMap(\.open)).filter { $0.start < to && $0.end > from }.sorted { $0.start < $1.start } }
    }

    func start(_ n: Int) async -> Double? { sync { pieces.indices.contains(n) ? pieces[n].batch.from : nil } }
    func batch(_ n: Int) async -> GlossBatch? { sync { pieces.indices.contains(n) ? pieces[n].batch : nil } }
    func next(_ n: Int) -> Int? { sync { pieces.indices.contains(n) ? pieces[n].after : nil } }
    func previous(_ n: Int) -> Int? { sync { pieces.indices.contains(n) ? pieces[n].before : nil } }
    func isNear(_ n: Int) -> Bool { true }

    func end(_ n: Int) -> Double? { sync { pieces.indices.contains(n) ? pieces[n].to : nil } }

    // MARK: 往下读

    /// 在 lock 里叫
    private func stretch(at t: Double) -> Int? { stretches.firstIndex { $0.from - 0.5 <= t && t <= $0.through + 0.5 } }
    private func covers(_ from: Double, _ to: Double) -> Bool { stretch(at: from).map { stretches[$0].through >= to || stretches[$0].ended } ?? false }

    /// 该去读哪一段：第几段，要不要另起。没有要读的是 nil。在 lock 里叫
    private func pick(_ now: Int?) -> (at: Int, restart: Bool)? {
        guard let need, Date().timeIntervalSince(need.at) < Self.rules.idle else { return nil }
        guard let s = stretch(at: need.from) else {
            stretches.append(Stretch(from: need.from, through: need.from, since: need.from))
            return (stretches.count - 1, true)
        }
        guard !stretches[s].ended, stretches[s].through < need.to + Self.rules.lead else { return nil }
        defer { skipped = false }
        return (s, s != now || skipped)
    }

    private func run() async {
        var now: Int?
        while !Task.isCancelled {
            let m = gate.mark
            guard let next = sync({ pick(now) }) else {
                _ = await gate.wait(since: m, seconds: 30)
                continue
            }
            now = next.at
            let from = next.restart ? sync { stretches[next.at].through } : nil
            switch await read(from) {
            case .lines(let c, let through): sync { take(next.at, c, through) }
            case .end:
                sync {
                    cut(next.at)
                    stretches[next.at].ended = true
                }
            case .never:
                sync { hopeless = true }
                gate.open()
                return
            case .later:
                if Task.isCancelled { return }
                _ = await gate.wait(since: gate.mark, seconds: Self.rules.nap)
                continue
            }
            gate.open()
        }
    }

    /// 在 lock 里叫
    private func take(_ s: Int, _ cues: [RemuxCue], _ through: Double) {
        var end = max(through, stretches[s].through)
        // 接上了后面读过的那一段：重的不要，两段并成一段
        let after = stretches.indices.filter { $0 != s && stretches[$0].from > stretches[s].from && stretches[$0].from <= end }.min { stretches[$0].from < stretches[$1].from }
        if let a = after { end = stretches[a].from }
        for c in cues.sorted(by: { $0.start < $1.start }) where c.start >= stretches[s].since - 0.05 && c.start < end {
            if let l = stretches[s].open.last, l.start == c.start, l.text == c.text { continue }
            stretches[s].open.append(c)
            stretches[s].through = max(stretches[s].through, c.start)
            if stretches[s].open.count >= Self.rules.size { cut(s) }
        }
        stretches[s].through = end
        if end - stretches[s].since >= Self.rules.span { cut(s) }
        guard let a = after else { return }
        cut(s)
        let b = stretches[a]
        if let l = stretches[s].last, let first = pieces.indices.first(where: { pieces[$0].before == nil && abs(pieces[$0].batch.from - b.from) < 0.01 && $0 != l }) {
            (pieces[l].after, pieces[first].before) = (first, l)
        }
        (stretches[s].through, stretches[s].open, stretches[s].since, stretches[s].last, stretches[s].ended) = (b.through, b.open, b.since, b.last ?? stretches[s].last, b.ended)
        // 那一段并过来了：留个空位，别人的下标不动
        (stretches[a].from, stretches[a].through, stretches[a].open) = (-.greatestFiniteMagnitude, -.greatestFiniteMagnitude, [])
        skipped = true
    }

    /// 攒着的收成一批。一句都没有的也收：说明这一截没人说话。在 lock 里叫
    private func cut(_ s: Int) {
        let x = stretches[s], to = max(x.through, (x.open.last?.start ?? x.since) + 0.01)
        guard to > x.since + 0.05 else { return }
        // 前一句还没到时候，后一句已经开口了：不叠在一起
        var cues = x.open
        for i in cues.indices.dropLast() where heard && cues[i].end > cues[i + 1].start { cues[i].end = max(cues[i].start + 0.2, cues[i + 1].start) }
        let n = pieces.count
        pieces.append(Piece(GlossBatch(from: x.since, cues: cues), to: to, before: x.last))
        if let l = x.last { pieces[l].after = n }
        (stretches[s].open, stretches[s].since, stretches[s].last) = ([], to, n)
        stretches[s].through = max(stretches[s].through, to)
    }
}
