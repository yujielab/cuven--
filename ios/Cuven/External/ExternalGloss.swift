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
        /// 有网、字幕服务也在。不是的，翻过的才列
        var online = true
        /// 打开时在线的中文还没说准的
        var better: Better?
        /// 这台设备听得懂节目说的话：一条字幕都没有时才用得上
        var ear: Ear?
        var keep: @Sendable (_ source: String) -> GlossKeep? = { _ in nil }
    }

    /// 是不是要翻，和打开影片同时在问：最多再等 seconds 秒，等不到这一次就不翻，不拖住开播。
    /// 在线的中文这会儿还没说准（那边没查完、没等到列表）的，让它接着查
    static func take(_ asking: Task<Setup?, Never>?, _ online: ExternalOnline?, duration: Double, within seconds: Double) async -> Setup? {
        guard let asking, var s = await ExternalOnline.value(of: asking, within: seconds) ?? nil else { return nil }
        if let online, !online.isSettled { s.better = { await online.late().map { RemuxSubtitles.parse($0, ext: "vtt", duration: duration) } } }
        return s
    }

    /// inside：片子里的第几条；loose：也是片子里的，文件没记每句在哪儿，要边放边拆；beside：旁边的（和在线找来的）第几条；
    /// heard：一条字幕都没有，听第几条音轨
    enum Source: Equatable, Sendable { case inside(Int), loose(Int), beside(Int), heard(Int) }

    /// 在线的中文还没查完的：接着查，找到了回人翻的那一整份；确定没有的是 nil
    typealias Better = @Sendable () async -> [RemuxCue]?

    /// 手机上的听写。lang：听哪种话；open：开一次，这会儿还开不了（模型在下）回 nil；sight：一段画面（fMP4）里第几秒写着什么字
    struct Ear: Sendable {
        var lang: String
        var open: GlossHearing.Open
        var sight: (@Sendable (_ data: Data, _ at: Double) async -> String?)?
    }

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
        /// 在线的中文还在查：这么久以内先不翻，免得白翻
        var seek = 8.0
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
    private let better: Better?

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
    private var reading: [Int: Task<Bool, Never>] = [:]
    /// 服务说今天先别问了、连着几回都没连上：到这时候再问
    private var rest = Date.distantPast
    /// 上一回没问成：播放器来要，不为它等
    private var troubled = false
    /// 在线找到的人翻的中文：有了就只放它。seeking：正在查；hold：到这时候还没查完就先翻着
    private var human: [RemuxCue]?
    private var seeking: Task<Void, Never>?
    private var hold = Date.distantPast
    private var closed = false

    init(_ text: GlossText, _ setup: Setup, keep: GlossKeep? = nil) {
        self.text = text
        show = setup.show
        ask = setup.ask
        early = setup.early
        self.keep = keep
        better = setup.online ? setup.better : nil
    }

    /// 列不列得出来：没有网（或者服务不在）、又没有翻过的不列，菜单里还是原来那几条
    static func lists(_ setup: Setup, _ source: String) -> Bool { setup.online || setup.keep(source)?.isEmpty == false }

    static func make(_ text: GlossText, _ setup: Setup, _ source: String) -> ExternalGloss? {
        lists(setup, source) ? ExternalGloss(text, setup, keep: setup.keep(source)) : nil
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func close() {
        let old = sync { () -> [Task<Void, Never>] in
            closed = true
            later = []
            for r in reading.values { r.cancel() }
            return Array(jobs.values) + [seeking].compactMap { $0 }
        }
        for t in old { t.cancel() }
        text.close()
        gate.open()
    }

    // MARK: 翻哪一条

    /// 有中文的（哪一种都算）、一条能用的都没有的是 nil。spoken：节目自己的语言；sounds：几条音轨是什么语言，默认放的在前
    /// ear：听得懂哪种话，听不了的是 nil
    static func pick(_ x: RemuxIndex?, beside: [ExternalReel.Sidecar], spoken: String?, sounds: [String] = [], ear: String? = nil) -> Source? {
        let inside = x?.subs ?? []
        // 强制字幕一部就几句，不算有中文；整条都标着强制的算
        func whole(_ forced: Bool, _ count: Int?) -> Bool { !forced || (count ?? 0) >= 200 }
        guard !inside.contains(where: { whole($0.forced, $0.positions.count / 4) && isChinese($0.lang, $0.name) }),
              !beside.contains(where: { whole($0.forced, $0.cues?.count) && isChinese($0.lang, $0.name) }) else { return nil }
        // 不知道是哪国的节目，放的又是中文音轨：多半是中文节目
        if spoken == nil, let s = sounds.first, isChinese(s) { return nil }
        func usable(_ name: String) -> Bool { !["comment", "评论", "評論", "解说"].contains { name.lowercased().contains($0) } }
        let own = ([spoken].compactMap { $0 } + sounds).map(base).first { !["", "und", "mul", "zxx", "mis"].contains($0) }
        // 没写语言的排最前：读过第一批就认得出，是中文的照原样放（read）
        func rank(_ lang: String) -> Int {
            let l = base(lang)
            return l == "und" || l.isEmpty ? 0 : l == own ? 1 : l == "en" ? 2 : l == "ko" || l == "ja" ? 3 : 4
        }
        var list: [(at: Source, order: [Int])] = []
        // 没几句的是片头的话、歌词
        for (i, s) in inside.enumerated() where s.format != .picture && !s.forced && s.hasCues && s.positions.count >= 160 && usable(s.name) {
            list.append((.inside(i), [0, rank(s.lang), s.hearingImpaired ? 1 : 0, i]))
        }
        for (j, s) in beside.enumerated() where !s.isPicture && !s.forced && usable(s.name) && s.cues.map({ $0.count >= 40 }) != false {
            // 旁边那条还没取回来、不知道是什么语言的，可能就是中文：先看它
            let unread = s.cues == nil && s.place != .more && rank(s.lang) == 0
            list.append((.beside(j), [unread ? -1 : s.place == .more ? 2 : 0, rank(s.lang), s.isHearing ? 1 : 0, inside.count + j]))
        }
        // 没记每句在哪儿的要边放边拆，刚开头那几句赶不上：有整份的先用整份的
        for (i, s) in inside.enumerated() where s.format != .picture && !s.forced && !s.hasCues && usable(s.name) {
            list.append((.loose(i), [1, rank(s.lang), s.hearingImpaired ? 1 : 0, i]))
        }
        if let best = list.min(by: { $0.order.lexicographicallyPrecedes($1.order) }) { return best.at }
        // 一条能用的都没有：听节目说的那种话的那条音轨，没标语言的听第一条。图形字幕没写语言的，说不定就是中文：不听
        guard let x, let ear, !inside.contains(where: { $0.format == .picture && !$0.forced && ["", "und"].contains(base($0.lang)) }) else { return nil }
        let voices = x.audio.indices.filter { x.audio[$0].mode == .copy && !x.audio[$0].commentary }
        return (voices.first { base(x.audio[$0].lang) == base(ear) } ?? voices.first { ["", "und"].contains(base(x.audio[$0].lang)) }).map { .heard($0) }
    }

    static func base(_ lang: String) -> String { lang.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? "" }

    /// 双语的那种里也有中文；没写语言的看名字
    static func isChinese(_ lang: String, _ name: String = "") -> Bool {
        if ["zh", "yue", "cmn", "chi", "zho"].contains(base(lang)) || ExternalTongue.isDual(name) { return true }
        guard ["", "und", "mul", "mis"].contains(base(lang)) else { return false }
        return name.range(of: #"中文|中字|[简簡繁][体體中]|国语|國語|粤|粵|chinese|(^|[^a-z])(chs|cht|chi|zho)([^a-z]|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 是不是综艺：TMDB 的类型、用户自己服务器上写的类型里有一个是就算
    static func isVariety(_ kinds: [String]) -> Bool {
        let words = ["真人秀", "脱口秀", "綜藝", "综艺", "選秀", "选秀", "reality", "talk show", "variety", "game show", "バラエティ", "リアリティ", "トーク番組", "예능", "버라이어티", "리얼리티", "토크쇼"]
        return kinds.contains { k in
            let k = k.lowercased().replacingOccurrences(of: "-", with: " ")
            return k == "talk" || words.contains { k.contains($0) }
        }
    }

    /// 文件名（连同它在哪几层文件夹里）写着带中文字幕的：多半压在画面上，字幕轨里看不出来。不再叠一条
    static func saysChinese(_ name: String) -> Bool {
        name.range(of: #"(?<!无|無|没|沒|没有|沒有|不含)(中文?(特效)?字|[简簡繁中][简簡繁中英日韩韓]{0,3}(双语|雙語|双|雙)?(特效)?字)|(?<![英韩韓日])[双雙][语語]?字|[简簡繁][中体體日英韩韓]|中[英日韩韓][双雙][语語]|[内內]嵌(?![英韩韓日])|[\[【\(（ ._-](CHS|CHT|BIG5|JPSC|JPTC)([_&+-][A-Z]+)*[\]】\)） ._-]|[\[【]GB([_&+-][A-Z]+)*[\]】]"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: 播放器要一段

    /// 从 t 起的先翻着，不等：打开影片时叫一声，等播放器来要时多半已经有了
    func warm(at t: Double) {
        guard early else { return }
        Task { [weak self] in
            self?.seek()
            await self?.text.ready(from: t, to: t + 1, within: 30)
            await self?.look(from: t, until: t + 100)
        }
    }

    /// 从 from 到 to 这一段。有定稿放定稿，等不到的放直译，再没有放原文；原文也读不到的抛出去，播放器过一会儿再来
    func cues(from: Double, to: Double) async throws -> [RemuxCue] {
        let began = Date(), calm = Self.rules.calm, patience = Self.rules.patience
        func cut(_ c: [RemuxCue]) -> [RemuxCue] { c.filter { $0.start < to && $0.end > from } }
        seek()
        // 在线的中文还在查：先等它一会儿
        while !Task.isCancelled {
            let mark = gate.mark, spent = Date().timeIntervalSince(began)
            guard sync({ human == nil && isHeld && !closed }), spent < patience * 0.6 else { break }
            _ = await gate.wait(since: mark, seconds: max(0.05, patience * 0.6 - spent))
        }
        if let h = sync({ human }) { return cut(h) }

        await text.ready(from: from, to: to, within: max(0.05, patience - Date().timeIntervalSince(began)))
        var list: [Int] = []
        if var n = await text.first(from: from, to: to) {
            while let at = await text.start(n), at < to {
                list.append(n)
                guard let m = text.next(n) else { break }
                n = m
            }
        }
        // 整批读完要好一会儿（几十个小请求）：这一段的几句先读来，等不到译文就放它
        let unread = sync { list.filter { works[$0] == nil } }, plain = unread.isEmpty ? [] : try await text.lines(from: from, to: to)
        sync {
            for n in list { needed[n, default: 0] += 1 }
            // 跳到别处来了：原来排着的不要了
            if !list.isEmpty, !later.contains(where: list.contains) { later = [] }
        }
        defer { sync { for n in list { needed[n] = needed[n].flatMap { $0 > 1 ? $0 - 1 : nil } } } }
        for n in unread { load(n) }
        pump()
        Task { [weak self] in await self?.look(from: to, until: to + Self.rules.lead) }
        while !Task.isCancelled {
            let mark = gate.mark, spent = Date().timeIntervalSince(began)
            let done = sync { () -> Bool in
                // 等满了一回还什么都没有的，后面几段不再这么等
                if spent >= patience { troubled = true }
                return closed || human != nil || spent >= patience || list.allSatisfy { n in
                    guard let w = works[n] else { return reading[n] == nil || troubled && spent >= calm }
                    if w.over || w.final != nil { return true }
                    let idle = !w.busy && Date() < rest
                    return w.draft != nil || troubled ? spent >= calm || idle : idle
                }
            }
            if done { break }
            // 只等定稿的那一会儿过了、等到头了，都要醒来再看一眼
            _ = await gate.wait(since: mark, seconds: max(0.05, (spent < calm ? calm : patience) - spent))
        }
        if let h = sync({ human }) { return cut(h) }
        var out: [RemuxCue] = []
        for n in list {
            if let w = sync({ works[n] }) { out += Self.compose(w, heard: text.heard); continue }
            if text.heard { continue }
            // 这一批还没读完：只有这一段的原文
            let a = await text.start(n) ?? from, next = text.next(n), b = next == nil ? nil : await text.start(next!)
            out += plain.filter { $0.start >= a - 0.001 && $0.start < (b ?? .infinity) - 0.001 }
        }
        return cut(out)
    }

    /// 后面几分钟的先排上。播放跳走了的，原来排着的不要了
    private func look(from: Double, until: Double) async {
        let mine = sync { () -> Int in turn += 1; return turn }
        guard var n = await text.first(from: from, to: until) else { return }
        var list: [Int] = []
        while mine == sync({ turn }), let at = await text.start(n), at < until {
            // 手上已经有的随便读；要为它另去用户的服务器读的，只先读眼看就要用的
            guard sync({ works[n] != nil || reading[n] != nil }) || at < from + Self.rules.near || text.isNear(n), await load(n).value else { break }
            list.append(n)
            guard let m = text.next(n) else { break }
            n = m
        }
        sync { if mine == turn { later = list } }
        pump()
    }

    /// 读一批原文，几处同时要的只读一遍。回读没读到
    @discardableResult
    private func load(_ n: Int) -> Task<Bool, Never> {
        sync {
            if works[n] != nil { return Task { true } }
            if let r = reading[n] { return r }
            let r = Task { [weak self] in await self?.read(n) ?? false }
            if !closed { reading[n] = r }
            return r
        }
    }

    private func read(_ n: Int) async -> Bool {
        let b = await text.batch(n)
        let w = b.map { b -> Work in
            var w = Work(batch: b, said: b.cues.map(Self.said))
            if let k = keep?.find(b, w.said) { (w.final, w.over) = (k, true) }
            // 没有标语言的，一看就是中文：照原样放
            if text.lang == "und", ExternalTongue.guess(w.said.joined(separator: "\n"))?.hasPrefix("zh") == true { w.over = true }
            if w.said.allSatisfy(\.isEmpty) { w.over = true }
            return w
        }
        sync {
            reading[n] = nil
            if let w, works[n] == nil { works[n] = w }
        }
        gate.open()
        pump()
        return b != nil
    }

    // MARK: 在线的中文

    /// 在 lock 里叫：还在查，先不翻
    private var isHeld: Bool { seeking != nil && human == nil && Date() < hold }

    /// 打开时那边说还没查完（或者没等到）：接着查。查到了人翻的，就不用机器翻的
    private func seek() {
        sync {
            guard let better, seeking == nil, human == nil, !closed, hold == .distantPast else { return }
            hold = Date().addingTimeInterval(Self.rules.seek)
            seeking = Task { [weak self] in
                let c = await better()
                guard let self else { return }
                self.sync {
                    if let c, !c.isEmpty { (self.human, self.later) = (c, []) }
                    (self.seeking, self.hold) = (nil, Date())
                }
                self.gate.open()
                self.pump()
            }
        }
        // 查得太久的先翻着
        if sync({ isHeld }) {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.rules.seek * 1e9))
                self?.gate.open()
                self?.pump()
            }
        }
    }

    // MARK: 去翻

    /// 有人等着的在前，后面几分钟的跟着；同时最多 most 批
    private func pump() {
        while sync({ () -> Bool in
            guard !closed, human == nil, !isHeld, Date() >= rest else { return false }
            func waits(_ n: Int) -> Bool { works[n].map { !$0.over && $0.final == nil && !$0.busy } ?? false }
            let first = needed.keys.sorted().first(where: waits)
            guard jobs.count < Self.rules.most else {
                // 位子都被播放跳走以前的那几批占着：让出一个来（finished 会接着叫这儿）。那边照样做完，回头再问直接就有
                if first != nil, let old = jobs.keys.first(where: { needed[$0] == nil && !later.contains($0) }) { jobs[old]?.cancel() }
                return false
            }
            guard let n = first ?? later.first(where: waits) else { return false }
            works[n]?.busy = true
            jobs[n] = Task { [weak self] in
                await self?.run(n)
                self?.finished(n)
            }
            return true
        }) {}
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
            let q = Question(lang: text.lang, lines: Array(w.said.prefix(Self.lines)), show: show.tmdb, prev: text.previous(n).flatMap { p in sync { works[p]?.key } }, heard: text.heard, want: want)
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
        let done = sync { () -> (GlossBatch, [String], [String?])? in
            guard var w = works[n] else { return nil }
            defer { works[n] = w }
            if let k = a.key { w.key = k }
            // 同一刻堆着几十句的（特效字幕），多出来的不翻
            let lines = a.lines.flatMap { $0.count == min(Self.lines, w.said.count) ? $0 + Array(repeating: nil, count: w.said.count - $0.count) : nil }
            if a.state == "final", let lines {
                (w.final, w.over) = (lines, true)
                return (w.batch, w.said, lines)
            }
            if let lines { w.draft = lines }
            if a.last == true {
                w.over = true
                // 直译也没有了：过一阵再问，别的几批也不问
                if w.draft == nil { rest = Date().addingTimeInterval(max(60, min(a.wait ?? 600, 3600))) }
            }
            return nil
        }
        if let (b, said, lines) = done { keep?.add(b, said, lines, to: text.end(n)) }
        gate.open()
        return sync { works[n]?.over ?? true }
    }

    // MARK: 字

    /// 拿去翻的那一句：没有标签，折成的几行接成一行。只有音效、音乐的是空的
    static func said(_ c: RemuxCue) -> String {
        let s = RemuxCue.plain(c.text).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard s.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        // 整句就是一个音效的才算：花字、人物介绍也爱写在括号里
        if let a = s.first, let b = s.last, "[(（【".contains(a), "])）】".contains(b), s.count <= 48 {
            let inner = s.dropFirst().dropLast().trimmingCharacters(in: CharacterSet(charactersIn: " ♪♫.…"))
            if inner.range(of: #"^(?:[\w'-]+ ){0,2}(?:music|laugh(?:s|ing|ter)?|applause|clapping|cheer(?:s|ing)|sigh(?:s|ing)?|gasp(?:s|ing)?|chuckl(?:es|ing)|clears? throat|grunt(?:s|ing)?|groan(?:s|ing)?|scream(?:s|ing)?|whistl(?:es|ing)|beep(?:s|ing)?|ringing|sob(?:s|bing)|cough(?:s|ing)?)(?: (?:playing|plays|continues|and \w+|loudly|softly))?$|^(?:웃음|웃음소리|음악|박수|박수 소리|환호|환호성|拍手|音楽|歓声|笑|笑い|笑い声)$"#,
                           options: [.regularExpression, .caseInsensitive]) != nil { return "" }
        }
        return s.utf16.count <= letters ? s : String(s.prefix(letters / 2))
    }

    /// 两个人各说一句的
    private static func isTwo(_ text: String) -> Bool {
        let l = RemuxCue.plain(text).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return l.count > 1 && l.allSatisfy { ["-", "–", "—"].contains($0.prefix(1)) }
    }

    private static func compose(_ w: Work, heard: Bool) -> [RemuxCue] {
        w.batch.cues.enumerated().compactMap { i, c in
            guard !w.said[i].isEmpty else { return nil }
            // 没译成的放原文；手机听写出来的原文没有人要看，空着
            guard let z = (w.final.flatMap { $0[i] }) ?? (w.draft.flatMap { $0[i] }) else { return heard ? nil : c }
            guard !z.isEmpty else { return nil }
            var c = c
            c.text = shown(z, two: isTwo(c.text))
            return c
        }
    }

    /// 放进 WebVTT 的写法。原来两个人各一行的，还是各一行：只认开头的、空格和句末标点后面的那一杠，G-Dragon、3-2 不动
    static func shown(_ z: String, two: Bool) -> String {
        var z = z.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        if two {
            let parts = z.replacingOccurrences(of: #"(^|[\s。！？!?…])[-–—]\s*"#, with: "$1\n", options: .regularExpression).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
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
    /// 和 from 到 to 有交集的头一批（前面一批里还挂在屏幕上的也算）；这会儿说不出来的是 nil
    func first(from: Double, to: Double) async -> Int?
    /// 这一批从哪一秒起。没有这一批、这会儿还说不出来的是 nil
    func start(_ n: Int) async -> Double?
    /// 接在后面、前面的那一批
    func next(_ n: Int) -> Int?
    func previous(_ n: Int) -> Int?
    /// 这一批管到第几秒。下次还照样这么分的（现成的整份字幕）是 nil
    func end(_ n: Int) -> Double?
    /// 没有这一批、没读到的是 nil
    func batch(_ n: Int) async -> GlossBatch?
    /// 只要从 from 到 to 的几句。读不到的抛出去
    func lines(from: Double, to: Double) async throws -> [RemuxCue]
    /// 这一批手上就有，不用为它去用户的服务器
    func isNear(_ n: Int) -> Bool
    func close()
}

extension GlossText {
    func end(_ n: Int) -> Double? { nil }
}

/// 现成的字幕：照开始的时间排好，32 句一批。同一份文件谁来分都一样，服务那边只翻一次
final class GlossWritten: GlossText, @unchecked Sendable {
    static let size = 32
    /// 差这么一点点算同一刻：时间在文件里、在列表里各算一遍
    private static let slack = 0.0005
    typealias Span = (start: Double, end: Double)

    let lang: String
    let heard = false
    /// 每句从哪一秒到哪一秒；还没取回来的是 nil
    private let times: @Sendable (_ seconds: Double) async -> [Span]?
    /// 从 from 到 to 的几句
    private let read: @Sendable (_ from: Double, _ to: Double) async throws -> [RemuxCue]
    /// 从 from 到 to 的手上就有
    private let near: @Sendable (_ from: Double, _ to: Double) -> Bool
    private let lock = NSLock()
    /// 每批从哪一秒起、里面最晚的一句挂到哪一秒
    private var edges: [Span]?

    init(lang: String, times: @escaping @Sendable (_ seconds: Double) async -> [Span]?, read: @escaping @Sendable (_ from: Double, _ to: Double) async throws -> [RemuxCue],
         near: @escaping @Sendable (_ from: Double, _ to: Double) -> Bool = { _, _ in true }) {
        self.lang = lang
        self.times = times
        self.read = read
        self.near = near
    }

    /// 旁边的、在线找来的：整份取回来再分
    convenience init(_ lang: String, _ texts: SidecarTexts, _ j: Int) {
        self.init(lang: lang) { seconds in
            guard case .cues(let c)? = await texts.got(j, within: seconds) else { return nil }
            return c.map { ($0.start, $0.end) }
        } read: { from, to in
            guard case .cues(let c)? = await texts.got(j, within: 5) else { return [] }
            return c.filter { $0.start < to && $0.end > from }
        }
    }

    static func cut(_ times: [Span]) -> [Span] {
        let s = times.sorted { $0.start < $1.start }
        var out: [Span] = []
        for i in s.indices {
            // 同一刻的几句不分到两批里
            if i % size == 0, out.last.map({ s[i].start > $0.start + slack }) ?? true { out.append(s[i]) }
            out[out.count - 1].end = max(out[out.count - 1].end, s[i].end)
        }
        return out
    }

    private func known(_ seconds: Double) async -> [Span] {
        if let e = lock.withLock({ edges }) { return e }
        guard let s = await times(seconds) else { return [] }
        let e = Self.cut(s)
        lock.withLock { edges = e }
        return e
    }

    private var have: [Span] { lock.withLock { edges } ?? [] }

    func ready(from: Double, to: Double, within seconds: Double) async { _ = await known(seconds) }

    func first(from: Double, to: Double) async -> Int? {
        await known(0).firstIndex { $0.end > from && $0.start < to }
    }

    func start(_ n: Int) async -> Double? {
        let e = await known(0)
        return e.indices.contains(n) ? e[n].start : nil
    }

    func next(_ n: Int) -> Int? { have.indices.contains(n + 1) ? n + 1 : nil }
    func previous(_ n: Int) -> Int? { n > 0 ? n - 1 : nil }

    func isNear(_ n: Int) -> Bool {
        let e = have
        return e.indices.contains(n) && near(e[n].start, n + 1 < e.count ? e[n + 1].start : e[n].start + 36_000)
    }

    func batch(_ n: Int) async -> GlossBatch? {
        let e = await known(0)
        guard e.indices.contains(n) else { return nil }
        let from = e[n].start, to = n + 1 < e.count ? e[n + 1].start : .greatestFiniteMagnitude
        guard let c = try? await read(from, min(to, from + 36_000)) else { return nil }
        return GlossBatch(from: from, cues: c.filter { $0.start >= from - Self.slack && $0.start < to - Self.slack }.sorted { $0.start < $1.start })
    }

    func lines(from: Double, to: Double) async throws -> [RemuxCue] { try await read(from, to) }

    func close() {}
}

/// 翻好的存在本机：一部一份。再看一遍、没有网时用得上。只留最近的几十部
final class GlossKeep: @unchecked Sendable {
    /// mark：原文是哪几句。换了一份字幕的，时间、句数一样也对不上。
    /// 手机听出来的、一截一截拆出来的（GlossLive）连原文和管到第几秒一起存：下次不用再听，也还照这么分
    private struct Span: Codable { var from: Double, lines: [String?], mark: String?, cues: [RemuxCue]?, to: Double? }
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

    /// 一截一截来的那种，上次翻好的几批
    var pieces: [(batch: GlossBatch, to: Double)] {
        lock.withLock { load().compactMap { s in s.cues.flatMap { c in s.to.map { (GlossBatch(from: s.from, cues: c), $0) } } } }
    }

    private static func mark(_ said: [String]) -> String { ExternalPath.hash(said.joined(separator: "\n")) }

    func find(_ b: GlossBatch, _ said: [String]) -> [String?]? {
        let m = Self.mark(said)
        return lock.withLock { load().first { abs($0.from - b.from) < 0.01 && $0.mark == m && $0.lines.count == b.cues.count }?.lines }
    }

    func add(_ b: GlossBatch, _ said: [String], _ lines: [String?], to: Double? = nil) {
        let m = Self.mark(said), first = lock.withLock { () -> Bool in
            var s = load()
            s.removeAll { abs($0.from - b.from) < 0.01 }
            s.append(Span(from: b.from, lines: lines, mark: m, cues: to == nil ? nil : b.cues, to: to))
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
