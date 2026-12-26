import Foundation

/// 两种语言一起看：影片已经有的一条中文、一条原声（没有就英文）的字幕，在本机并成一条，菜单里多一项「简体中文 + English」。
/// 不翻译。中文那句在上，原文在下，时间照中文的；播放器来要了才去取、才并，不耽误开播。
///
/// 系统的字幕菜单只按 LANGUAGE 起名字，写成 zh-Hans 会出现两条一样的「简体中文」：标成 mul（多种语言）。
/// 「自动」不会自己挑到它；首选字幕选了「双语」的才会（TrackPrefs）
///
/// 片库的影片由服务那边照同一套规则并（Stream_v25.js 的 hlsDuet…）：改一边另一边也要改，tests/duet.mjs 拿一样的字幕两边各跑一遍对着看
struct ExternalDuet: Equatable, Sendable {
    /// inside：影片里的第几条；beside：旁边的第几条
    enum Source: Equatable, Sendable { case inside(Int), beside(Int) }
    typealias Time = (start: Double, end: Double)

    static let tag = "mul", uri = "d0.m3u8"
    /// 中文的每句里，至少这么多句在另一条里找得到，才算是一对
    static let least = 0.6
    /// 一段前后多看这么多秒：跨着两段的那句，两段里并出来的要一样
    private static let reach = 12.0

    var chinese: Source
    var other: Source
    var name: String

    // MARK: 片库的影片

    /// 片库的主列表带上 duo=1，服务才列并成的那条：老版本 App、网页版要到的和以前一样。签名只盖路径和到期时间，问号后面加东西照样有效
    static func asking(_ master: URL) -> URL {
        guard var c = URLComponents(url: master, resolvingAgainstBaseURL: false) else { return master }
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "duo" } + [URLQueryItem(name: "duo", value: "1")]
        return c.url ?? master
    }

    // MARK: 挑哪两条

    /// inside：影片里的（引擎拆的、没有索引的也在里面，用不了的这里不挑）；beside：旁边的；shown：默认开着的是哪条（先 inside 后 beside 地数）；
    /// spoken：几条音轨的语言，默认放的在前。凑不成一对的是 nil
    init?(_ x: RemuxIndex?, beside: [ExternalReel.Sidecar], shown: Int?, spoken: [String]) {
        struct One { var at: Source, order: Int, lang: String, hearing: Bool, times: [Time]? }
        func usable(_ name: String) -> Bool { !ExternalTongue.isDual(name) && !["comment", "评论", "評論", "解说"].contains { name.lowercased().contains($0) } }
        var list: [One] = []
        for (i, s) in (x?.subs ?? []).enumerated() where s.format != .picture && !s.forced && s.hasCues && usable(s.name) {
            // 没几句的是字幕组的话、歌词
            let t = x.map { Self.times($0, i) } ?? []
            if t.count >= 20 { list.append(One(at: .inside(i), order: i, lang: s.lang, hearing: s.hearingImpaired, times: t)) }
        }
        for (j, s) in beside.enumerated() where !s.isPicture && !s.forced && s.place != .more && usable(s.name) {
            if let c = s.cues, c.count < 20 || Self.isDual(c) { continue }
            list.append(One(at: .beside(j), order: (x?.subs.count ?? 0) + j, lang: s.lang, hearing: s.isHearing, times: s.cues.map { $0.map { ($0.start, $0.end) } }))
        }
        func base(_ l: String) -> String { l.lowercased().split(separator: "-").first.map(String.init) ?? "" }
        func isChinese(_ l: String) -> Bool { ["zh", "yue"].contains(base(l)) }
        func rank(_ o: One) -> Int { o.order == shown ? 0 : base(o.lang) == "yue" ? 4 : o.lang == "zh-Hans" ? 1 : o.lang == "zh" ? 2 : 3 }
        let wanted = [spoken.map(base).first { !["", "und", "mul", "zxx", "zh", "yue"].contains($0) }, "en"].compactMap { $0 }
        guard let c = list.filter({ isChinese($0.lang) }).min(by: { (rank($0), $0.order) < (rank($1), $1.order) }) else { return nil }
        for l in wanted {
            // 不带音效说明的在前
            let same = list.filter { base($0.lang) == l }.sorted { ($0.hearing ? 1 : 0, $0.order) < ($1.hearing ? 1 : 0, $1.order) }
            guard let o = same.first(where: { o in
                // 有一条还没取，时间对不对得上还不知道：先列着，取来了再看（cues）
                guard let a = c.times, let b = o.times else { return true }
                return Self.fit(a, b) >= Self.least
            }) else { continue }
            (chinese, other) = (c.at, o.at)
            name = ExternalTrackName.language(c.lang) + " + " + Self.own(o.lang)
            return
        }
        return nil
    }

    /// 一种语言用它自己的话怎么说：English、日本語
    private static func own(_ lang: String) -> String {
        let code = lang.split(separator: "-").first.map(String.init) ?? lang
        guard let n = Locale(identifier: code).localizedString(forLanguageCode: code), let f = n.first else { return ExternalTrackName.language(lang) }
        return f.uppercased() + n.dropFirst()
    }

    /// 菜单里的那一条
    var listed: RemuxPlaylist.Subtitle {
        RemuxPlaylist.Subtitle(uri: Self.uri, lang: Self.tag, name: name, forced: false, hearingImpaired: false, isDefault: false)
    }

    /// 在菜单里排第几：紧跟着它那条中文，不排在一长串别的语言后面。own：影片里的有几条（旁边的接在它们后面）
    func slot(own: Int) -> Int {
        switch chinese {
        case .inside(let i): return i + 1
        case .beside(let j): return own + j + 1
        }
    }

    // MARK: 并

    /// 从 from 到 to 这一段。read：取一条里的几句（会多要前后一点）；times：一条里每句是什么时候，不知道是 nil。
    /// 两条的时间对不上的，只给中文
    func cues(from: Double, to: Double, read: @escaping @Sendable (Source, Double, Double) async throws -> [RemuxCue], times: @Sendable (Source) async -> [Time]?) async throws -> [RemuxCue] {
        let a = max(0, from - Self.reach), b = to + Self.reach, (one, two) = (chinese, other)
        // 一条读完再读下一条：两条一起要，占着服务器两份连接。这一段没有中文，原文也不用读了
        let zh = try await read(one, a, b)
        guard zh.contains(where: { $0.start < to && $0.end > from }) else { return [] }
        let more = try await read(two, a, b)
        var out = zh
        if !more.isEmpty, let x = await times(one), let y = await times(two), Self.fit(x, y) >= Self.least { out = Self.join(zh, more) }
        return out.filter { $0.start < to && $0.end > from }
    }

    /// 两条整份的
    static func join(_ chinese: [RemuxCue], _ other: [RemuxCue]) -> [RemuxCue] {
        let zh = chinese.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        var said = [[String]](repeating: [], count: zh.count), from = 0
        let longest = zh.map { $0.end - $0.start }.max() ?? 0
        for o in other.sorted(by: { $0.start < $1.start }) where !o.text.isEmpty {
            while from < zh.count, zh[from].start + longest <= o.start { from += 1 }
            var hits: [(i: Int, share: Double)] = [], i = from
            while i < zh.count, zh[i].start < o.end {
                if Self.pairs((zh[i].start, zh[i].end), (o.start, o.end)) { hits.append((i, min(zh[i].end, o.end) - max(zh[i].start, o.start))) }
                i += 1
            }
            // 同一刻有两句中文的（对白，和画面上方的说明）：原文只跟着对白。一句原文管着前后两句中文的，两句都跟
            hits.sort { (zh[$0.i].settings.isEmpty ? 0 : 1, -$0.share, $0.i) < (zh[$1.i].settings.isEmpty ? 0 : 1, -$1.share, $1.i) }
            var taken: [Int] = []
            for h in hits where !taken.contains(where: { Self.pairs((zh[$0].start, zh[$0].end), (zh[h.i].start, zh[h.i].end)) }) {
                taken.append(h.i)
                let line = Self.flat(o.text)
                if !said[h.i].contains(line) { said[h.i].append(line) }
            }
        }
        return zh.enumerated().map { i, c in
            // 这一句自己就带着原文的，不再加
            guard !said[i].isEmpty, !Self.isDual(c.text) else { return c }
            var c = c
            c.text += "\n" + said[i].joined(separator: "\n")
            return c
        }
    }

    /// 中文的每句里，有多少句在另一条里有对得上的
    static func fit(_ a: [Time], _ b: [Time]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let x = a.sorted { $0.start < $1.start }, y = b.sorted { $0.start < $1.start }, longest = min(y.map { $0.end - $0.start }.max() ?? 0, 30)
        var from = 0, hit = 0
        for t in x {
            while from < y.count, y[from].start + longest <= t.start { from += 1 }
            var i = from
            while i < y.count, y[i].start < t.end {
                if pairs(t, y[i]) { hit += 1; break }
                i += 1
            }
        }
        return Double(hit) / Double(x.count)
    }

    /// 重叠的那截，至少是短的那句的一半
    private static func pairs(_ a: Time, _ b: Time) -> Bool {
        let both = min(a.end, b.end) - max(a.start, b.start), short = min(a.end - a.start, b.end - b.start)
        return both > 0 && both >= short * 0.5
    }

    /// 原文折成的几行接回一行；两个人各说一句的（「- 」开头）照旧分行
    private static func flat(_ s: String) -> String {
        let lines = s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.joined(separator: lines.count > 1 && lines.dropFirst().contains { ["-", "–", "—"].contains($0.prefix(1)) } ? "\n" : " ")
    }

    /// 这一句里已经有两种语言：一行有汉字，另一行是好几个外文的词
    static func isDual(_ text: String) -> Bool {
        let lines = text.split(separator: "\n")
        guard lines.count > 1 else { return false }
        func han(_ l: Substring) -> Bool { l.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }
        func foreign(_ l: Substring) -> Bool {
            !han(l) && (l.split { !$0.isLetter }.filter { $0.count > 1 }.count >= 2 || l.unicodeScalars.contains { (0x3041...0x30FF).contains($0.value) || (0xAC00...0xD7A3).contains($0.value) })
        }
        return lines.contains(where: han) && lines.contains(where: foreign)
    }

    /// 整份里有三成是这样的，就是双语字幕
    static func isDual(_ cues: [RemuxCue]) -> Bool {
        let some = cues.prefix(600)
        return !some.isEmpty && some.filter { isDual($0.text) }.count * 10 >= some.count * 3
    }

    /// 索引里写着的：影片里那条字幕每句是什么时候
    static func times(_ x: RemuxIndex, _ i: Int) -> [Time] {
        guard x.subs.indices.contains(i) else { return [] }
        let p = x.subs[i].positions
        return stride(from: 0, to: p.count - 3, by: 4).map { k in
            let at = x.seconds(p[k])
            return (at, at + (p[k + 1] > 0 ? x.seconds(p[k + 1]) : 3))
        }
    }
}
