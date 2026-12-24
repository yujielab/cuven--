import Foundation

/// 一条字幕都没有的综艺：手机从音轨里听写，再交去翻（用户要求 2026-12-24「语音做为最后的兜底手段，直接从设备端拉取音轨」）。
/// 声音只从播放器已经取回来的、往前多存着的数据里拿，不为它另开连接；听写在这台设备上做，声音不发出去，发出去的只有听出来的字。
/// 画面上本来就压着中文字幕的不听：先看几句话那时候的画面，有就到此为止

/// 单声道的一截声音
struct GlossSound: Sendable {
    var samples: [Float]
    var rate: Double
    /// 第一个采样在片子里的第几秒
    var start: Double
    var end: Double { start + Double(samples.count) / max(1, rate) }
}

/// 听出来的一个词
struct GlossWord: Equatable, Sendable {
    var text: String
    var start: Double
    var end: Double
}

/// 听写的那一头。真机上是系统自带的（GlossEars.swift），测试里换成别的
protocol GlossEar: AnyObject, Sendable {
    /// 接着上一截往下听。听得慢时在这儿等着，不让它堆起来
    func hear(_ s: GlossSound) async throws
    /// 到第 t 秒为止的马上定下来：播放器正等着，或者后面没有了
    func settle(through t: Double) async throws
    /// 拿走到现在定下来的词；through：到第几秒为止都定了
    func take() -> (words: [GlossWord], through: Double)
    func close()
}

/// 一个词一个词地攒成一句一句
struct GlossLines {
    /// 停这么久算一句完了；一句最多多宽（中日韩一个字算两格）、多久
    private static let pause = 0.65, widest = 76, longest = 7.0
    private var words: [GlossWord] = []

    /// 还没断句的从第几秒起
    var pending: Double? { words.first?.start }

    /// through：到第几秒为止不会再有新的词了
    mutating func add(_ new: [GlossWord], through: Double) -> [RemuxCue] {
        var out: [RemuxCue] = []
        for w in new where w.text.contains(where: { !$0.isWhitespace }) {
            if let l = words.last, w.start - l.end >= Self.pause { out += flush(until: w.start) }
            words.append(w)
            if Self.ends(w.text) { out += flush() } else if Self.width(words) > Self.widest || w.end - words[0].start > Self.longest { out += split() }
        }
        if let l = words.last, through - l.end >= Self.pause { out += flush(until: through) }
        return out
    }

    /// 剩下的也算一句
    mutating func flush(until next: Double? = nil) -> [RemuxCue] {
        defer { words = [] }
        guard let a = words.first, let b = words.last else { return [] }
        let t = words.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !t.isEmpty else { return [] }
        // 说完了多留一会儿，不盖到下一句上
        return [RemuxCue(start: a.start, end: min(max(b.end, a.start + 0.6) + 0.3, max(next ?? .infinity, b.end)), text: ExternalGloss.shown(t, two: false))]
    }

    /// 太长了：在后半截里找个逗号断开，没有逗号就在停得最久的地方
    private mutating func split() -> [RemuxCue] {
        let n = words.count
        guard n > 2 else { return flush() }
        let half = (n / 3)..<(n - 1)
        let comma = half.last { ",，、;；:：".contains(words[$0].text.last { !$0.isWhitespace } ?? " ") }
        let at = comma ?? half.max { words[$0 + 1].start - words[$0].end < words[$1 + 1].start - words[$1].end } ?? n - 2
        let rest = Array(words[(at + 1)...])
        words = Array(words[...at])
        let out = flush(until: rest.first?.start)
        words = rest
        return out
    }

    private static func ends(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\"'”’」』）)"))
        guard let c = s.last, ".?!。？！…".contains(c) else { return false }
        return !["mr.", "mrs.", "ms.", "dr.", "st.", "vs.", "no."].contains(s.lowercased())
    }

    private static func width(_ w: [GlossWord]) -> Int { w.reduce(0) { $0 + $1.text.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x1100 ? 2 : 1) } } }
}

/// 从音轨听出一句一句的原文（GlossLive 往下读的那一头）。只有它那一个任务在用，不用上锁
final class GlossHearing: @unchecked Sendable {
    /// 声音、画面从哪儿来
    struct Source: Sendable {
        /// 第 t 秒在第几段、这一段从哪儿到哪儿；过了片尾是 nil
        var segment: @Sendable (_ t: Double) -> (k: Int, from: Double, to: Double)?
        /// 第 k 段的声音；手上还没有的是 nil
        var sound: @Sendable (_ k: Int) async -> GlossSound?
        /// 第 k 段里第 t 秒的画面上写着什么字；手上没有的是 nil
        var sight: (@Sendable (_ k: Int, _ t: Double) async -> String?)?
    }

    /// 开一次听写。这会儿开不了（模型还在下）回 nil，过一会儿再来
    typealias Open = @Sendable () async -> GlossEar?

    private let source: Source
    private let open: Open
    private let spoken: String
    private var ear: GlossEar?
    private var lines = GlossLines()
    /// 该听第几秒了；听到第几秒了；交出去到第几秒了
    private var at = 0.0, fed = 0.0, told = 0.0
    private var over = false, failures = 0
    /// 后面的数据从什么时候起没跟上
    private var starved: Date?
    private static let wait = 2.5

    /// 画面上有没有中文：看过几句、几句有；没看完以前听出来的先留着
    private var looked = 0, seen = 0, clear: Bool
    private var held: [RemuxCue] = []
    private var began = 0.0
    private static let looks = 5, enough = 3

    init(_ source: Source, spoken: String, open: @escaping Open) {
        self.source = source
        self.spoken = spoken
        self.open = open
        clear = source.sight == nil
    }

    func close() {
        ear?.close()
        ear = nil
    }

    func read(_ from: Double?) async -> GlossLive.Step {
        if let from { restart(from) }
        if over { return .end }
        if ear == nil {
            guard failures < 4 else { return .never }
            guard let e = await open() else { return .later }
            ear = e
        }
        guard let ear else { return .later }
        do {
            guard let s = source.segment(at) else {
                over = true
                return try await tell(ear, settle: fed, last: true)
            }
            guard let sound = await source.sound(s.k) else {
                // 后面的还没到手上：多半马上就来，别把说到一半的那句断开。等了一会儿还不来，听过的先定下来，播放器可能正等着
                let since = starved ?? Date()
                starved = fed > told + 0.3 ? since : nil
                guard starved != nil, Date().timeIntervalSince(since) > Self.wait else { return .later }
                starved = nil
                return try await tell(ear, settle: fed, last: true)
            }
            starved = nil
            if !sound.samples.isEmpty { try await ear.hear(sound) }
            (fed, at) = (s.to, s.to + 0.001)
            return try await tell(ear)
        } catch {
            // 听写被系统打断了：从交出去的那儿重新来
            failures += 1
            let back = told
            restart(back)
            return .later
        }
    }

    private func restart(_ t: Double) {
        close()
        lines = GlossLines()
        // 从这一段的开头听起：多几秒上下文
        let s = source.segment(t)
        (at, fed, told, over, starved) = (s?.from ?? t, t, t, false, nil)
        if !clear { (held, began) = ([], t) }
    }

    /// 定下来的交出去。last：后面暂时没有了，没说完的那句也算
    private func tell(_ ear: GlossEar, settle: Double? = nil, last: Bool = false) async throws -> GlossLive.Step {
        if let settle { try await ear.settle(through: settle) }
        let (words, through) = ear.take()
        var new = lines.add(words, through: through)
        if last { new += lines.flush() }
        if !words.isEmpty { failures = 0 }
        let to = last ? fed : min(lines.pending ?? through, through)
        guard !clear else { return done(new, to) }
        // 先看看画面上是不是本来就有中文
        held += new
        for c in new where looked < Self.looks {
            guard let s = source.segment((c.start + c.end) / 2), let text = await source.sight?(s.k, (c.start + c.end) / 2) else { continue }
            looked += 1
            if Self.isChinese(text, spoken) { seen += 1 }
            if seen >= Self.enough { return .never }
            if looked - seen >= Self.enough { break }
        }
        // 听了好一阵都没有画面可看的，不再等
        guard looked - seen >= Self.enough || looked >= Self.looks || to - began > 60 || over else { return .lines([], through: told) }
        clear = true
        defer { held = [] }
        return done(held, to)
    }

    private func done(_ cues: [RemuxCue], _ to: Double) -> GlossLive.Step {
        told = max(told, to)
        return .lines(cues, through: told)
    }

    /// 画面上认出来的几行字里有没有中文的一句。日本节目的字幕条也用汉字：要有日文里不用的字才算
    static func isChinese(_ text: String, _ spoken: String) -> Bool {
        text.split(separator: "\n").contains { line in
            let u = line.unicodeScalars
            let han = u.filter { (0x3400...0x9FFF).contains($0.value) }.count
            guard han >= 4, !u.contains(where: { (0x3041...0x30FF).contains($0.value) && $0.value != 0x30FB || (0xAC00...0xD7A3).contains($0.value) }) else { return false }
            return ExternalGloss.base(spoken) != "ja" || line.contains { "你妳您她它们們这那哪吗嗎吧呢啊哦喔么麼很没沒还還说說让讓跟觉覺啦嘛呀对對怎谁个儿为从吃站找懂".contains($0) }
        }
    }
}
