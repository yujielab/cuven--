import Foundation

/// 片头、片尾、章节（取流时没给的，放起来以后补问），和分成几个文件的影片（CD1、CD2）有哪几段
extension EmbyClient {
    // MARK: 片头、片尾、章节

    /// 这一份文件时间线上的标记，按先后。Emby 4.10 取流时就给了（ExternalStream.chapters），不用再问；4.7、4.8 写在条目上。
    /// Jellyfin 的章节写在条目上，片头片尾在另一处（10.10 起），说有才去问
    func chapters(of item: String, source: String?) async throws -> [ExternalChapter] {
        let u = try account(), id = Self.escape(item)
        let d = kind == .jellyfin ? try await call("GET", "/Items/\(id)", [("userId", userId ?? "")], timeout: 20)
            : try await call("GET", "/Users/\(u)/Items/\(id)", [("Fields", "Chapters,MediaSources")], timeout: 20)
        let one: EmbyTimeline = try Self.decode(d)
        // 几个版本的片长、章节不一样：写在那一份上的先用。条目上的只是它自己打头那份的
        let own = one.sources.first { $0.id == source }
        var out = own?.chapters ?? []
        if out.isEmpty, own.map({ one.sources.count < 2 || $0.item == item || $0.id == item || $0.path != nil && $0.path == one.path }) ?? true { out = one.chapters }
        if kind == .jellyfin, own?.hasSegments ?? one.sources.contains(where: \.hasSegments) {
            // 片头片尾按那一份自己的编号记。没问成的，章节照样有
            let marks: EmbySegments? = try? Self.decode(try await call("GET", "/MediaSegments/\(Self.escape(source ?? item))", timeout: 20))
            out = out.filter { $0.kind == .chapter } + (marks?.chapters ?? [])
        }
        return out.sorted { $0.start < $1.start }
    }

    // MARK: 分成几个文件的影片

    /// 其中一段。length：几秒；服务器没说的是 nil
    struct Part: Sendable, Equatable {
        var file: ExternalFile
        var length: Double?
    }

    /// 按先后排好的几段，自己也在里面。只有自己的（没分段）是一段
    func parts(of item: String) async throws -> [Part] {
        let u = try account(), id = Self.escape(item)
        async let rest = call("GET", "/Videos/\(id)/AdditionalParts", [("UserId", userId ?? ""), ("Fields", "MediaSources,Path")], timeout: 20)
        async let own = kind == .jellyfin ? call("GET", "/Items/\(id)", [("userId", userId ?? "")], timeout: 20) : call("GET", "/Users/\(u)/Items/\(id)", timeout: 20)
        let all = [try Self.decode(try await own) as EmbyItem] + (try Self.decode(try await rest) as EmbyPage).items
        var seen = Set<String>()
        // 打头的不一定是第一段（Emby 4.8 上三段的，打头的是第二段）：照文件名排
        return all.filter { seen.insert($0.id).inserted && !$0.isVirtual }.map { i -> (name: String, part: Part) in
            let s = i.sources.first { ($0.item ?? $0.id) == i.id } ?? i.sources.first ?? i.own
            let stem = EmbyNaming.stem(s?.path ?? i.path), name = stem.isEmpty ? s?.name ?? i.name ?? "" : stem
            let ticks = i.ticks ?? s?.ticks, container = s.map(EmbyNaming.container) ?? "mkv"
            return (name, Part(file: ExternalFile(key: i.id, name: name + "." + container, size: s.flatMap(Self.size), container: container, item: s?.item ?? i.id, source: s?.id),
                               length: ticks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil }))
        }.sorted { ExternalParts.before($0.name, $1.name) }.map(\.part)
    }
}

/// 只要时间线的那几样
private struct EmbyTimeline: Decodable {
    struct Source: Decodable {
        var id: String?, item: String?, path: String?, chapters: [ExternalChapter], hasSegments: Bool
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            id = f.text("Id"); item = f.text("ItemId"); path = f.text("Path")
            chapters = (f.list("Chapters", most: 500) as [EmbyChapter]).compactMap(\.chapter)
            hasSegments = f.flag("HasSegments")
        }
    }
    var path: String?, chapters: [ExternalChapter], sources: [Source]

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard f.has("Id") else { throw ExternalError.badResponse }
        path = f.text("Path")
        chapters = (f.list("Chapters", most: 500) as [EmbyChapter]).compactMap(\.chapter)
        sources = f.list("MediaSources", most: 40)
    }
}

/// Jellyfin 的 /MediaSegments：片头（Intro）、片尾（Outro）、前情提要（Recap）、广告（Commercial）、下集预告（Preview）
private struct EmbySegments: Decodable {
    private struct One: Decodable {
        var type: String?, from: Int64?, to: Int64?
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            type = f.text("Type"); from = f.long("StartTicks"); to = f.long("EndTicks")
        }
    }
    var chapters: [ExternalChapter]

    init(from d: Decoder) throws {
        chapters = (try EmbyFields(d).list("Items", most: 200) as [One]).flatMap { s -> [ExternalChapter] in
            guard let a = s.from, a >= 0 else { return [] }
            let start = Double(a) / 10_000_000
            func both(_ a: ExternalChapter.Kind, _ b: ExternalChapter.Kind) -> [ExternalChapter] {
                s.to.map { [ExternalChapter(kind: a, start: start), ExternalChapter(kind: b, start: Double($0) / 10_000_000)] } ?? []
            }
            switch s.type {
            case "Intro": return both(.introStart, .introEnd)
            case "Outro": return [ExternalChapter(kind: .credits, start: start)]
            case "Recap": return both(.recapStart, .recapEnd)
            case "Commercial": return both(.adStart, .adEnd)
            case "Preview": return both(.previewStart, .previewEnd)
            default: return []
            }
        }
    }
}

// MARK: - 什么时候出「跳过片头」「跳过片尾」

/// 一部片的标记理好以后的样子：片头、前情提要、广告从哪儿到哪儿，片尾从哪儿起，有哪几章。标记是服务器猜的，也有人手写：离谱的当没有
struct ExternalMarks: Equatable, Sendable {
    enum Prompt: Equatable, Sendable {
        /// 点了跳到第几秒
        case intro(Double), recap(Double), ad(Double)
        case credits
    }

    /// 能跳过的一截
    struct Skip: Equatable, Sendable {
        enum Kind: Sendable { case intro, recap, ad }
        var kind: Kind
        var from: Double
        /// 放到这儿就收起按钮
        var until: Double
        /// 点了跳到哪儿：前情提要和片头挨着的，一次跳过两截
        var to: Double
        /// 只出按钮，不自己跳：章节只叫「Intro」的，有的是正片前的引子
        var tapOnly = false
    }

    struct Chapter: Equatable, Sendable {
        var start: Double
        /// 没起名字的是 nil（给人看「第 n 章」）
        var name: String?
    }

    /// 到终点前这么多秒就收起来：这时候再点，跳不跳都一样
    static let lead = 2.0
    /// 片头最长五分钟：再长的多半是认错了
    static let longest = 300.0
    /// 录下来的节目，一段广告最长一刻钟
    static let longestAds = 900.0
    /// 前情提要和片头隔着不到这么多秒的，算挨着
    static let near = 3.0
    /// 下集预告放完，离结束不到这么多秒：是片尾的一部分
    static let tail = 90.0
    /// 照章节的名字认的片头：平常的一首片头曲这么长。比这短的、长的多半是正片
    static let song = 15.0...150.0

    /// 服务器没标的，看章节自己叫什么：整个名字就是这些的才算
    private enum Title {
        static let opening: Set = ["opening", "op", "op1", "片头", "片頭", "片头曲", "片頭曲", "主题曲", "主題曲"]
        static let intro: Set = ["intro"]
        static let recap: Set = ["recap", "previously on", "前情提要"]
        static let credits: Set = ["credits", "end credits", "outro", "片尾"]
        /// 片尾曲。电影最后一场戏也有叫「Ending」的：太长的不算
        static let ending: Set = ["ending", "ed", "片尾曲"]
        static let preview: Set = ["preview", "next episode", "下集预告", "下集預告"]
    }

    private(set) var intros: [ClosedRange<Double>] = []
    /// 按先后，不重叠
    private(set) var skips: [Skip] = []
    private(set) var credits: Double?
    private(set) var chapters: [Chapter] = []
    private(set) var duration: Double

    /// duration：播放器量出来的片长（秒）
    init(_ given: [ExternalChapter], duration: Double) {
        self.duration = duration.isFinite ? duration : 0
        guard self.duration > 0 else { return }
        // 同一刻一截完了、下一截开始：先收前一截
        func ends(_ k: ExternalChapter.Kind) -> Bool { [.introEnd, .recapEnd, .adEnd, .previewEnd].contains(k) }
        let all = given.filter { $0.start.isFinite && $0.start >= 0 && $0.start < self.duration + 1 }.sorted { ($0.start, ends($0.kind) ? 0 : 1) < ($1.start, ends($1.kind) ? 0 : 1) }
        // 一个起点配它后面最近的终点；中间又来一个起点的，前面那个作废
        func ranges(_ start: ExternalChapter.Kind, _ end: ExternalChapter.Kind, before last: Double, most: Double = ExternalMarks.longest) -> [ClosedRange<Double>] {
            var out: [ClosedRange<Double>] = [], from: Double?
            for c in all {
                if c.kind == start { from = c.start } else if c.kind == end {
                    if let a = from, c.start - a > Self.lead * 2, c.start - a <= most, c.start < last { out.append(a...c.start) }
                    from = nil
                }
            }
            return out
        }
        var last = -1.0
        for c in all where c.kind == .chapter && c.start < self.duration - 1 && c.start - last >= 1 {
            chapters.append(Chapter(start: c.start, name: Self.name(c.name)))
            last = c.start
        }
        // 只有一章的不成其为章节
        if chapters.count < 2 { chapters = [] }
        // 哪一种服务器一个都没标，才照章节的名字补；一截到下一章的开头为止
        func isMarked(_ k: ExternalChapter.Kind...) -> Bool { all.contains { k.contains($0.kind) } }
        func called(_ names: Set<String>, _ i: Int) -> Bool { chapters[i].name.map { names.contains($0.lowercased()) } ?? false }
        func spans(_ names: Set<String>) -> [ClosedRange<Double>] {
            chapters.indices.filter { called(names, $0) }.map { chapters[$0].start...($0 + 1 < chapters.count ? chapters[$0 + 1].start : self.duration) }
        }
        func early(_ r: ClosedRange<Double>) -> Bool { r.upperBound <= self.duration / 2 }
        func isSong(_ r: ClosedRange<Double>) -> Bool { early(r) && Self.song.contains(r.upperBound - r.lowerBound) }
        let byName = !isMarked(.introStart, .introEnd)
        let openings = byName ? spans(Title.opening).filter(isSong) : [], soft = byName ? spans(Title.intro).filter(isSong) : []
        let recaps = isMarked(.recapStart, .recapEnd) ? [] : spans(Title.recap).filter { r in
            let length = r.upperBound - r.lowerBound
            return early(r) && length > Self.lead * 2 && length <= Self.longest
        }
        let previews = isMarked(.previewStart, .previewEnd) ? [] : spans(Title.preview)
        // 片尾要是最后一章，或者后面只剩下集预告：动画的片尾曲后面常常还有一段正片
        var ending: Double?
        if !isMarked(.credits), let i = chapters.indices.last(where: { !called(Title.preview, $0) }) {
            let next = i + 1 < chapters.count ? chapters[i + 1].start : self.duration
            if called(Title.credits, i) || called(Title.ending, i) && next - chapters[i].start <= Self.longest { ending = chapters[i].start }
        }
        let end = self.duration - Self.lead
        var list: [(kind: Skip.Kind, at: ClosedRange<Double>, tapOnly: Bool)] = []
        for r in ranges(.introStart, .introEnd, before: end) + openings { list.append((.intro, r, false)) }
        for r in soft { list.append((.intro, r, true)) }
        intros = list.map(\.at).sorted { $0.lowerBound < $1.lowerBound }
        for r in ranges(.recapStart, .recapEnd, before: end) + recaps { list.append((.recap, r, false)) }
        for r in ranges(.adStart, .adEnd, before: end, most: Self.longestAds) { list.append((.ad, r, false)) }
        skips = Self.joined(list)
        // 前半部就开始的不是片尾；离结束只剩几秒的不值得跳
        func late(_ t: Double) -> Bool { t > self.duration / 2 && t < self.duration - Self.lead * 2 }
        credits = all.first { $0.kind == .credits && late($0.start) }?.start ?? ending.flatMap { late($0) ? $0 : nil }
        // 片尾那儿的下集预告：放完就到头了，或者接着就是片尾字幕
        for p in ranges(.previewStart, .previewEnd, before: .infinity) + previews where late(p.lowerBound) {
            if p.upperBound >= self.duration - Self.tail || credits.map({ $0 >= p.lowerBound && $0 - p.upperBound <= Self.near }) ?? false { credits = min(credits ?? p.lowerBound, p.lowerBound) }
        }
    }

    /// 排好先后；前情提要和片头挨着的连成一串，在哪一截点都跳到整串的后面。和前面那截重叠着的广告不要
    private static func joined(_ list: [(kind: Skip.Kind, at: ClosedRange<Double>, tapOnly: Bool)]) -> [Skip] {
        var out: [Skip] = [], chain = 0
        for (kind, at, tapOnly) in list.sorted(by: { ($0.at.lowerBound, $0.at.upperBound) < ($1.at.lowerBound, $1.at.upperBound) }) {
            if let last = out.last, at.lowerBound - last.to <= near {
                if kind != .ad, last.kind != .ad, kind != last.kind {
                    let to = max(last.to, at.upperBound), soft = last.tapOnly || tapOnly
                    out[out.count - 1].until = at.lowerBound
                    out.append(Skip(kind: kind, from: at.lowerBound, until: to - lead, to: to))
                    // 一跳就是一整串：里面有一截不自己跳的，整串都等人点
                    for i in chain..<out.count { (out[i].to, out[i].tapOnly) = (to, soft) }
                    continue
                }
                if at.lowerBound < last.to { continue }
            }
            chain = out.count
            out.append(Skip(kind: kind, from: at.lowerBound, until: at.upperBound - lead, to: at.upperBound, tapOnly: tapOnly))
        }
        return out
    }

    /// 正在哪一截里（挨着的几截算一截）：从哪儿起、到哪儿
    func stretch(at t: Double) -> (skip: Skip, from: Double)? {
        guard t.isFinite, let s = skips.first(where: { t + 0.05 >= $0.from && t + 0.05 < $0.until }) else { return nil }
        return (s, skips.first { $0.to == s.to }?.from ?? s.from)
    }

    /// 放到这儿该出哪个按钮
    func prompt(at t: Double) -> Prompt? {
        guard t.isFinite else { return nil }
        if let s = stretch(at: t)?.skip {
            switch s.kind {
            case .intro: return .intro(s.to)
            case .recap: return .recap(s.to)
            case .ad: return .ad(s.to)
            }
        }
        // 按时刻叫醒的，早到一点点也算到了
        let t = t + 0.05
        if let c = credits, t >= c, t < duration - Self.lead { return .credits }
        return nil
    }

    /// 正在放第几章
    func chapter(at t: Double) -> Int? {
        guard t.isFinite else { return nil }
        return chapters.lastIndex { $0.start <= t + 0.05 }
    }

    /// 放到这几处时要重新看一眼
    var edges: [Double] {
        var out = skips.flatMap { [$0.from, $0.until] } + chapters.map(\.start)
        if let c = credits { out += [c, duration - Self.lead] }
        return Set(out.filter { $0 > 0 }).sorted()
    }

    /// 「Chapter 3」「第 3 章」和写成时刻的（蓝光上常见）不是名字：照界面语言另写
    private static func name(_ raw: String?) -> String? {
        guard let n = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        for p in ["^(chapter|chap|kapitel|chapitre|scene)?[ ._-]*[0-9]+$", "^第 *[0-9]+ *章$", "^[0-9]+(:[0-9]+)+([.,][0-9]+)?$"]
        where n.range(of: p, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        return n
    }
}

// MARK: - 分成几个文件的影片：几段连起来算

/// 几段排成一条长的时间线：进度记在整部上（在第二段的第 10 分钟 = 第一段的长度 + 10 分钟），接着放时再换算回是哪一段
struct ExternalParts: Equatable, Sendable {
    struct Part: Equatable, Sendable {
        var path: String
        var name: String
        var length: Double
        /// 前面几段一共多长
        var before: Double
    }

    /// 片库里那张卡的路径（打头的那一份）：进度记在它上面
    let film: String
    private(set) var parts: [Part] = []
    let total: Double

    /// 不知道多长的当一小时：只影响显示的剩余时间
    init(film: String, _ list: [(path: String, name: String, length: Double?)]) {
        self.film = film
        var at = 0.0
        for p in list {
            let l = p.length.flatMap { $0.isFinite && $0 > 1 ? $0 : nil } ?? 3600
            parts.append(Part(path: p.path, name: p.name, length: l, before: at))
            at += l
        }
        total = at
    }

    /// 整部的第几秒在哪一段的第几秒
    func place(_ position: Double) -> (index: Int, at: Double) {
        let p = position.isFinite ? max(0, position) : 0
        let i = parts.lastIndex { $0.before <= p + 0.5 } ?? 0
        return (i, parts.isEmpty ? 0 : max(0, p - parts[i].before))
    }

    /// 文件名里的数按大小排：cd2 在 cd10 前面
    static func before(_ a: String, _ b: String) -> Bool { a.compare(b, options: [.numeric, .caseInsensitive]) == .orderedAscending }

    /// 片名结尾的「- cd1」「part 2」「(disc 1)」去掉。只用在服务器说分了几段的片子上
    static func title(_ t: String) -> String {
        guard let r = t.range(of: "[ ._-]*[(\\[]?(cd|dvd|part|pt|disc|disk)[ ._-]*([0-9]+|[a-d])[)\\]]?$", options: [.regularExpression, .caseInsensitive]),
              r.lowerBound > t.startIndex else { return t }
        return String(t[..<r.lowerBound])
    }
}
