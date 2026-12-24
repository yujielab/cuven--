import Foundation

/// 没有中文字幕的综艺：把别的语言的字幕翻成简体中文，字幕菜单里多一条「简体中文-(智能)」。
/// 用户要求 2026-12-24：「仅在综艺片并且没有中文字幕时生效」「直接从英文或其他语言字幕直接→中文」「语音做为最后的兜底手段」。
///
/// 原文照这个先后找：片子自带的、旁边的 → 在线找来的 → 一条字幕都没有，才由手机从正在放的音轨里听写（GlossHeard）。
/// 同一处里先要节目自己的语言，再要英文，再要别的。
///
/// 翻译在 Cuven 的字幕服务（captions/worker.js）：32 句一批，先回直译，再回定稿。播放器要到哪一段，就从那儿往后几分钟的先翻着。
/// 交出去的一段改不了：有定稿放定稿，等不到的放直译，再没有就放原文，不为它拖住画面。
/// 发过去的只有这几句话、是什么语言、节目在 TMDB 上的编号。服务器的地址、文件名、看到哪儿都不发。
///
/// 翻好的存在本机（GlossKeep）：再看一遍、没有网时不用再问。状态都在 lock 里动
final class ExternalGloss: @unchecked Sendable {
    /// 是哪部节目
    struct Show: Equatable, Sendable {
        var tmdb: Int?
        /// 节目自己的语言：ko、ja、en…
        var spoken: String?
    }

    /// 是综艺时才有：哪部节目、去哪儿翻、翻好的存在哪儿（source：翻的是哪一条）
    struct Setup: Sendable {
        var show: Show
        var ask: Ask
        /// 打开影片就会自己开着这一条：先翻着。选了不要字幕、要别的语言的，等人选了再翻
        var early = true
        /// 现在有没有网。没有的，翻过的才列
        var online = true
        var keep: @Sendable (_ source: String) -> GlossKeep? = { _ in nil }
    }

    /// inside：片子里的第几条；beside：旁边的（和在线找来的）第几条
    enum Source: Equatable, Sendable { case inside(Int), beside(Int) }

    /// 去问字幕服务，最多等几秒。没连上是 nil
    typealias Ask = @Sendable (_ body: Data, _ seconds: Double) async -> (code: Int, data: Data)?

    struct Rules: Sendable {
        /// 往后多少秒的先翻着；同时几批
        var lead = 240.0, most = 3
        /// 原文要为它另去用户的服务器读的，只先读这么多秒以内开始的
        var near = 45.0
        /// 一段最多等多久：有直译的只再等定稿这么一会儿；什么都没有的等到 patience
        var calm = 1.2, patience = 6.0
        /// 没连上的，隔多久再来；都没连上，歇这么久再说
        var pauses: [Double] = [2, 5, 15, 30], rest = 60.0
        /// 一批最多等定稿这么久：过了先不等，播放器再要到这儿时接着问
        var limit = 240.0
    }
    /// 服务一次最多收这么多句、一句这么长
    private static let lines = 40, letters = 400
    nonisolated(unsafe) static var rules = Rules()

    static let uri = "z0.m3u8"
    /// 和在线找来的同一个叫法：播放器、「自动」靠它认出不是片子自带的（TrackPrefs.isOnline）。两样不会同时有
    static let name = "简体中文-(智能)"
    static var listed: RemuxPlaylist.Subtitle {
        RemuxPlaylist.Subtitle(uri: uri, lang: "zh-Hans", name: name, forced: false, hearingImpaired: false, isDefault: false, place: .online)
    }

    let text: GlossText
    private let show: Show
    private let ask: Ask
    private let early: Bool
    private let keep: GlossKeep?

    private struct Work {
        var batch: GlossBatch
        /// 拿去翻的，和 batch.cues 一一对着；空的不用翻
        var said: [String]
        var draft: [String?]?
        var final: [String?]?
        var key: String?
        /// 不会有更好的了
        var over = false
        var busy = false
    }

    private let lock = NSLock()
    private let gate = ReelGate()
    private var works: [Int: Work] = [:]
    /// 正有人等着的是哪几批、各有几个人；后面几分钟的
    private var needed: [Int: Int] = [:]
    private var later: [Int] = []
    private var turn = 0
    private var jobs: [Int: Task<Void, Never>] = [:]
    /// 正在读原文的
    private var reading: [Int: Task<GlossBatch?, Never>] = [:]
    /// 服务说今天先别问了、连着几回都没连上：到这时候再问
    private var rest = Date.distantPast
    /// 上一回没问成：播放器来要，不为它等
    private var troubled = false
    private var closed = false

    init(_ text: GlossText, _ setup: Setup, keep: GlossKeep? = nil) {
        self.text = text
        show = setup.show
        ask = setup.ask
        early = setup.early
        self.keep = keep
    }

    /// 没有网、又没有翻过：不列，菜单里还是原来那几条
    static func make(_ text: GlossText, _ setup: Setup, _ source: String) -> ExternalGloss? {
        let keep = setup.keep(source)
        return setup.online || keep?.isEmpty == false ? ExternalGloss(text, setup, keep: keep) : nil
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func close() {
        let old = sync { () -> [Task<Void, Never>] in
            closed = true
            later = []
            for r in reading.values { r.cancel() }
            return Array(jobs.values)
        }
        for t in old { t.cancel() }
        text.close()
        gate.open()
    }

    // MARK: 翻哪一条

    /// 有中文的（哪一种都算）、一条能用的都没有的是 nil。spoken：节目自己的语言；sounds：几条音轨是什么语言，默认放的在前
    static func pick(_ x: RemuxIndex?, beside: [ExternalReel.Sidecar], spoken: String?, sounds: [String] = []) -> Source? {
        let inside = x?.subs ?? []
        // 强制字幕一部就几句，不算有中文
        guard !inside.contains(where: { !$0.forced && isChinese($0.lang, $0.name) }), !beside.contains(where: { !$0.forced && isChinese($0.lang, $0.name) }) else { return nil }
        func usable(_ name: String) -> Bool { !["comment", "评论", "評論", "解说"].contains { name.lowercased().contains($0) } }
        let own = ([spoken].compactMap { $0 } + sounds).map(base).first { !["", "und", "mul", "zxx", "mis"].contains($0) }
        func rank(_ lang: String) -> Int {
            let l = base(lang)
            return l == own ? 0 : l == "en" ? 1 : l == "ko" || l == "ja" ? 2 : l == "und" || l.isEmpty ? 4 : 3
        }
        var list: [(at: Source, order: [Int])] = []
        // 没几句的是片头的话、歌词
        for (i, s) in inside.enumerated() where s.format != .picture && !s.forced && s.hasCues && s.positions.count >= 160 && usable(s.name) {
            list.append((.inside(i), [0, rank(s.lang), s.hearingImpaired ? 1 : 0, i]))
        }
        for (j, s) in beside.enumerated() where !s.isPicture && !s.forced && usable(s.name) && s.cues.map({ $0.count >= 40 }) != false {
            list.append((.beside(j), [s.place == .own || s.place == .beside ? 0 : 1, rank(s.lang), s.isHearing ? 1 : 0, inside.count + j]))
        }
        return list.min { $0.order.lexicographicallyPrecedes($1.order) }?.at
    }

    static func base(_ lang: String) -> String { lang.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? "" }

    /// 双语的那种里也有中文
    static func isChinese(_ lang: String, _ name: String = "") -> Bool { ["zh", "yue", "cmn", "chi", "zho"].contains(base(lang)) || ExternalTongue.isDual(name) }

    /// 是不是综艺：TMDB 的类型、用户自己服务器上写的类型和库名里有一个是就算
    static func isVariety(_ kinds: [String]) -> Bool {
        let words = ["真人秀", "脱口秀", "綜藝", "综艺", "選秀", "选秀", "reality", "talk show", "variety", "game show", "バラエティ", "リアリティ", "トーク番組", "예능", "버라이어티", "리얼리티", "토크쇼"]
        return kinds.contains { k in
            let k = k.lowercased()
            return k == "talk" || words.contains { k.contains($0) }
        }
    }

    /// 文件名里写着带中文字幕的：多半压在画面上，字幕轨里看不出来。不再叠一条
    static func saysChinese(_ name: String) -> Bool {
        name.range(of: #"中字|中文字幕|[简繁中韩日英]{1,3}(双语)?字幕|双语字幕|(简|繁)(中|体|日|英)|内嵌|[\[【\(（ ._-](CHS|CHT|GB|BIG5|JPSC|JPTC)([_&+-][A-Z]+)*[\]】\)） ._-]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: 播放器要一段

    /// 从 t 起的先翻着，不等：打开影片时叫一声，等播放器来要时多半已经有了
    func warm(at t: Double) {
        guard early else { return }
        Task { [weak self] in
            await self?.text.ready(from: t, to: t + 1, within: 30)
            await self?.look(from: t, until: t + 100)
        }
    }

    /// 从 from 到 to 这一段
    func cues(from: Double, to: Double) async -> [RemuxCue] {
        let began = Date()
        await text.ready(from: from, to: to, within: Self.rules.patience)
        // 从前一点看起：有的句子跨着两段
        var list: [Int] = []
        if var n = await text.index(at: max(0, from - 10)) {
            while let b = await load(n), b.from < to { list.append(n); n += 1 }
        }
        sync { for n in list { needed[n, default: 0] += 1 } }
        defer { sync { for n in list { needed[n] = needed[n].flatMap { $0 > 1 ? $0 - 1 : nil } } } }
        pump()
        Task { [weak self] in await self?.look(from: to, until: to + Self.rules.lead) }
        while !Task.isCancelled {
            let mark = gate.mark, spent = Date().timeIntervalSince(began), calm = Self.rules.calm
            let done = sync { () -> Bool in
                // 等满了一回还什么都没有的，后面几段不再这么等
                if spent >= Self.rules.patience { troubled = true }
                return closed || spent >= Self.rules.patience || list.allSatisfy { n in
                    guard let w = works[n], !w.over, w.final == nil else { return true }
                    return w.draft != nil || troubled ? spent >= calm || !w.busy && Date() < rest : !w.busy && Date() < rest
                }
            }
            if done { break }
            // 只等定稿的那一会儿过了、等到头了，都要醒来再看一眼
            _ = await gate.wait(since: mark, seconds: max(0.05, (spent < calm ? calm : Self.rules.patience) - spent))
        }
        return sync { list.compactMap { works[$0] } }.flatMap(Self.compose).filter { $0.start < to && $0.end > from }
    }

    /// 后面几分钟的先排上。播放跳走了的，原来排着的不要了
    private func look(from: Double, until: Double) async {
        let mine = sync { () -> Int in turn += 1; return turn }
        guard var n = await text.index(at: from) else { return }
        var list: [Int] = []
        while mine == sync({ turn }), let at = await text.start(n), at < until {
            // 手上已经有的随便读；要为它另去用户的服务器读的，只先读眼看就要用的
            guard sync({ works[n] != nil || reading[n] != nil }) || at < from + Self.rules.near || text.isNear(n), await load(n) != nil else { break }
            list.append(n)
            n += 1
        }
        sync { if mine == turn { later = list } }
        pump()
    }

    private func load(_ n: Int) async -> GlossBatch? {
        let job = sync { () -> Task<GlossBatch?, Never> in
            if let b = works[n]?.batch { return Task { b } }
            if let r = reading[n] { return r }
            let r = Task { [weak self] in await self?.read(n) }
            if !closed { reading[n] = r }
            return r
        }
        return await job.value
    }

    private func read(_ n: Int) async -> GlossBatch? {
        defer { sync { reading[n] = nil } }
        guard let b = await text.batch(n) else { return nil }
        var w = Work(batch: b, said: b.cues.map(Self.said))
        if let k = keep?.find(b) { (w.final, w.over) = (k, true) }
        // 没有标语言的，一看就是中文：照原样放
        if text.lang == "und", ExternalTongue.guess(w.said.joined(separator: "\n"))?.hasPrefix("zh") == true { w.over = true }
        if w.said.allSatisfy(\.isEmpty) { w.over = true }
        sync { if works[n] == nil { works[n] = w } }
        return b
    }

    // MARK: 去翻

    /// 有人等着的在前，后面几分钟的跟着；同时最多 most 批
    private func pump() {
        while let n = sync({ () -> Int? in
            guard !closed, jobs.count < Self.rules.most, Date() >= rest,
                  let n = (needed.keys.sorted() + later).first(where: { works[$0].map { !$0.over && $0.final == nil && !$0.busy } ?? false }) else { return nil }
            works[n]?.busy = true
            jobs[n] = Task { [weak self] in
                await self?.run(n)
                self?.finished(n)
            }
            return n
        }) { _ = n }
    }

    private func finished(_ n: Int) {
        sync {
            works[n]?.busy = false
            jobs[n] = nil
        }
        gate.open()
        pump()
    }

    private struct Question: Encodable {
        var lang: String, lines: [String], show: Int?, prev: String?, heard: Bool, want: String
    }

    private struct Answer: Decodable {
        var key: String?
        var state: String
        var lines: [String?]?
        var wait: Double?
        var last: Bool?
    }

    /// 先要直译，再要定稿
    private func run(_ n: Int) async {
        guard let w = sync({ works[n] }) else { return }
        let until = Date().addingTimeInterval(Self.rules.limit)
        var want = w.draft == nil ? "draft" : "final", misses = 0
        while !Task.isCancelled, Date() < until {
            let q = Question(lang: text.lang, lines: Array(w.said.prefix(Self.lines)), show: show.tmdb, prev: sync { works[n - 1]?.key }, heard: text.heard, want: want)
            guard let body = try? JSONEncoder().encode(q) else { return }
            let r = await ask(body, want == "draft" ? 15 : 65)
            if Task.isCancelled { return }
            if let r, r.code == 200 || r.code == 429, let a = try? JSONDecoder().decode(Answer.self, from: r.data) {
                misses = 0
                sync { troubled = false }
                if take(n, a) { return }
                if want == "draft" { want = "final"; continue }
                guard (try? await Task.sleep(nanoseconds: UInt64(max(1, min(a.wait ?? 5, 30)) * 1e9))) != nil else { return }
            } else if let r, (400...499).contains(r.code), r.code != 401, r.code != 408, r.code != 429 {
                // 它不收的：再问也一样
                sync { works[n]?.over = true }
                return
            } else {
                // 没连上、服务出错、令牌刚过期。几回都不行的歇一阵：播放器再要到这儿时接着问
                sync {
                    troubled = true
                    if misses >= Self.rules.pauses.count { rest = Date().addingTimeInterval(Self.rules.rest) }
                }
                gate.open()
                guard misses < Self.rules.pauses.count else { return }
                misses += 1
                guard (try? await Task.sleep(nanoseconds: UInt64(Self.rules.pauses[misses - 1] * 1e9))) != nil else { return }
            }
        }
    }

    /// 回的记上。true：这一批到此为止
    private func take(_ n: Int, _ a: Answer) -> Bool {
        let done = sync { () -> (GlossBatch, [String?])? in
            guard var w = works[n] else { return nil }
            defer { works[n] = w }
            if let k = a.key { w.key = k }
            // 同一刻堆着几十句的（特效字幕），多出来的不翻
            let lines = a.lines.flatMap { $0.count == min(Self.lines, w.said.count) ? $0 + Array(repeating: nil, count: w.said.count - $0.count) : nil }
            if a.state == "final", let lines {
                (w.final, w.over) = (lines, true)
                return (w.batch, lines)
            }
            if let lines { w.draft = lines }
            if a.last == true {
                w.over = true
                // 直译也没有了：过一阵再问，别的几批也不问
                if w.draft == nil { rest = Date().addingTimeInterval(max(60, min(a.wait ?? 600, 3600))) }
            }
            return nil
        }
        if let (b, lines) = done { keep?.add(b, lines) }
        gate.open()
        return sync { works[n]?.over ?? true }
    }

    // MARK: 字

    /// 拿去翻的那一句：没有标签，折成的几行接成一行。只有音效、音乐的是空的
    static func said(_ c: RemuxCue) -> String {
        let s = RemuxCue.plain(c.text).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard s.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        if let a = s.first, let b = s.last, "[(（【".contains(a), "])）】".contains(b), s.count <= 48 {
            let inner = s.lowercased()
            if ["music", "laugh", "applau", "cheer", "sigh", "gasp", "chuckl", "clears throat", "grunt", "groan", "scream", "whistl", "beep", "ringing", "웃음", "음악", "박수", "拍手", "音楽", "歓声", "笑い", "♪"]
                .contains(where: { inner.contains($0) }) { return "" }
        }
        return s.utf16.count <= letters ? s : String(s.prefix(letters / 2))
    }

    /// 两个人各说一句的
    private static func isTwo(_ text: String) -> Bool {
        let l = RemuxCue.plain(text).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return l.count > 1 && l.allSatisfy { ["-", "–", "—"].contains($0.prefix(1)) }
    }

    private static func compose(_ w: Work) -> [RemuxCue] {
        w.batch.cues.enumerated().compactMap { i, c in
            guard !w.said[i].isEmpty else { return nil }
            // 没译成的放原文
            guard let z = (w.final.flatMap { $0[i] }) ?? (w.draft.flatMap { $0[i] }) else { return c }
            guard !z.isEmpty else { return nil }
            var c = c
            c.text = shown(z, two: isTwo(c.text))
            return c
        }
    }

    /// 放进 WebVTT 的写法。原来两个人各一行的，还是各一行
    static func shown(_ z: String, two: Bool) -> String {
        var z = z.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        if two {
            let parts = z.components(separatedBy: CharacterSet(charactersIn: "-–—")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if parts.count == 2 { z = parts.map { "- " + $0 }.joined(separator: "\n") }
        }
        return z
    }
}

/// 一批原文：从哪一秒起、哪几句。start 在 [from, 下一批的 from) 里的都归它
struct GlossBatch: Sendable {
    var from: Double
    var cues: [RemuxCue]
}

/// 一批一批的原文
protocol GlossText: AnyObject, Sendable {
    /// 是什么语言（BCP 47），不知道是 und
    var lang: String { get }
    /// 听写出来的：会有听错的字
    var heard: Bool { get }
    /// 等到这一段的原文有了，最多等几秒
    func ready(from: Double, to: Double, within seconds: Double) async
    /// 第 t 秒归第几批；这会儿说不出来的是 nil
    func index(at t: Double) async -> Int?
    /// 这一批从哪一秒起。没有这一批、这会儿还说不出来的是 nil
    func start(_ n: Int) async -> Double?
    /// 没有这一批、这会儿还没有的是 nil
    func batch(_ n: Int) async -> GlossBatch?
    /// 这一批手上就有，不用为它去用户的服务器
    func isNear(_ n: Int) -> Bool
    func close()
}

/// 现成的字幕：照开始的时间排好，32 句一批。同一份文件谁来分都一样，服务那边只翻一次
final class GlossWritten: GlossText, @unchecked Sendable {
    static let size = 32
    /// 差这么一点点算同一刻：时间在文件里、在列表里各算一遍
    private static let slack = 0.0005

    let lang: String
    let heard = false
    /// 每句从哪一秒起；还没取回来的是 nil
    private let starts: @Sendable (_ seconds: Double) async -> [Double]?
    /// 从 from 到 to 的几句
    private let read: @Sendable (_ from: Double, _ to: Double) async throws -> [RemuxCue]
    /// 从 from 到 to 的手上就有
    private let near: @Sendable (_ from: Double, _ to: Double) -> Bool
    private let lock = NSLock()
    private var edges: [Double]?

    init(lang: String, starts: @escaping @Sendable (_ seconds: Double) async -> [Double]?, read: @escaping @Sendable (_ from: Double, _ to: Double) async throws -> [RemuxCue],
         near: @escaping @Sendable (_ from: Double, _ to: Double) -> Bool = { _, _ in true }) {
        self.lang = lang
        self.starts = starts
        self.read = read
        self.near = near
    }

    /// 旁边的、在线找来的：整份取回来再分
    convenience init(_ lang: String, _ texts: SidecarTexts, _ j: Int) {
        self.init(lang: lang) { seconds in
            guard case .cues(let c)? = await texts.got(j, within: seconds) else { return nil }
            return c.map(\.start)
        } read: { from, to in
            guard case .cues(let c)? = await texts.got(j, within: 5) else { return [] }
            return c.filter { $0.start < to && $0.end > from }
        }
    }

    static func cut(_ starts: [Double]) -> [Double] {
        let s = starts.sorted()
        var out: [Double] = []
        // 同一刻的几句不分到两批里
        for i in stride(from: 0, to: s.count, by: size) where out.last.map({ s[i] > $0 + slack }) ?? true { out.append(s[i]) }
        return out
    }

    private func known(_ seconds: Double) async -> [Double] {
        if let e = lock.withLock({ edges }) { return e }
        guard let s = await starts(seconds) else { return [] }
        let e = Self.cut(s)
        lock.withLock { edges = e }
        return e
    }

    func ready(from: Double, to: Double, within seconds: Double) async { _ = await known(seconds) }

    func index(at t: Double) async -> Int? {
        let e = await known(0)
        return e.isEmpty ? nil : e.lastIndex { $0 <= t + Self.slack } ?? 0
    }

    func start(_ n: Int) async -> Double? {
        let e = await known(0)
        return e.indices.contains(n) ? e[n] : nil
    }

    func isNear(_ n: Int) -> Bool {
        let e = lock.withLock { edges } ?? []
        return e.indices.contains(n) && near(e[n], n + 1 < e.count ? e[n + 1] : e[n] + 36_000)
    }

    func batch(_ n: Int) async -> GlossBatch? {
        let e = await known(0)
        guard e.indices.contains(n) else { return nil }
        let from = e[n], to = n + 1 < e.count ? e[n + 1] : .greatestFiniteMagnitude
        guard let c = try? await read(from, min(to, from + 36_000)) else { return nil }
        return GlossBatch(from: from, cues: c.filter { $0.start >= from - Self.slack && $0.start < to - Self.slack }.sorted { $0.start < $1.start })
    }

    func close() {}
}

/// 翻好的存在本机：一部一份。再看一遍、没有网时用得上。只留最近的几十部
final class GlossKeep: @unchecked Sendable {
    private struct Span: Codable { var from: Double, lines: [String?] }
    private static let most = 80

    private let file: URL
    private let lock = NSLock()
    private var spans: [Span]?
    private var saving = false

    init(_ file: URL) { self.file = file }

    /// id：哪一部的哪一条字幕（不带服务器地址的散列）
    static func open(_ id: String, in root: URL) -> GlossKeep {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let all = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        if all.count > most {
            func at(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
            for u in all.map({ ($0, at($0)) }).sorted(by: { $0.1 < $1.1 }).prefix(all.count - most) { try? fm.removeItem(at: u.0) }
        }
        return GlossKeep(root.appendingPathComponent(id + ".json"))
    }

    /// 在 lock 里叫
    private func load() -> [Span] {
        if let spans { return spans }
        let s = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Span].self, from: $0) } ?? []
        spans = s
        return s
    }

    var isEmpty: Bool { lock.withLock { load().isEmpty } }

    func find(_ b: GlossBatch) -> [String?]? {
        lock.withLock { load().first { abs($0.from - b.from) < 0.01 && $0.lines.count == b.cues.count }?.lines }
    }

    func add(_ b: GlossBatch, _ lines: [String?]) {
        let first = lock.withLock { () -> Bool in
            var s = load()
            s.removeAll { abs($0.from - b.from) < 0.01 }
            s.append(Span(from: b.from, lines: lines))
            spans = s
            defer { saving = true }
            return !saving
        }
        guard first else { return }
        // 几批常常挨着来：攒一下一起写
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            save()
        }
    }

    func save() {
        let s = lock.withLock { () -> [Span] in
            saving = false
            return spans ?? []
        }
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: file, options: .atomic) }
    }
}
