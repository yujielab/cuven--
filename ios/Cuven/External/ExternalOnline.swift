import Foundation

/// 在线字幕（用户要求 2026-12-23「emby的字幕依然由Cuven代取 为用户提供字幕清洗」）：和片库的影片一样，由 Cuven 的片库服务去找、
/// 对好时间、清洗干净（Stream_v25.js 的 /api/subs/ext），加进播放器的字幕菜单。
///
/// 发过去的只有：TMDB / IMDb 编号、第几季第几集、文件的指纹（大小和开头、末尾各 64 KB 加起来的一个数）、片长、帧率、
/// 片源是哪一种（蓝光、网络版、加长版这几个通用的词）、文件自己的字幕每句是什么时候（没有字）。
/// 服务器的地址、文件夹、文件名、片名都不发
final class ExternalOnline: @unchecked Sendable {
    /// 是哪一部。认不出的空着：只按指纹找
    struct Work: Equatable, Sendable {
        var isMovie = true
        var tmdb: Int?
        var imdb: String?
        var season: Int?
        var episode: Int?
    }

    /// 菜单里的一条
    struct Line: Codable, Equatable, Sendable {
        /// 空的是主的那条（给它找的中文）；别的是语言代码，有人选了才去下载
        var code: String
        /// zh-Hans、en…
        var lang: String
        /// 「简体中文-(智能)」：和片库的影片同一种写法（播放器、「自动」靠它认出是在线找来的）
        var label: String
        var isMain: Bool { code.isEmpty }
    }

    /// 文件自己的字幕每句是什么时候（毫秒），那边拿来对齐。图形字幕只知道画面什么时候变，没有 e
    struct Times: Encodable, Sendable {
        var s: [Int]
        var e: [Int]?
    }

    /// 去问片库服务：路径、参数、正文（没有就是 GET）、最多等几秒。没连上是 nil
    typealias Ask = @Sendable (_ path: String, _ query: [(String, String)], _ body: Data?, _ seconds: Double) async -> (code: Int, data: Data)?

    private let work: Work
    private let kinds: [String]
    private let duration: Double?
    private let ask: Ask
    /// 没连上、那边还在下载时，隔多久再来（测试里调小）
    var pauses: [Double] = [2, 5, 15, 30]
    /// 打开影片时最多等列表这么久：没赶上的这一次不列，不拖住开播
    var patience = 3.0

    private let lock = NSLock()
    private var hash: String?
    private var looking: Task<[Line], Never>?
    private var ahead: Task<Data?, Never>?
    /// 上次放这一份时问到的（ExternalNotes）：先拿来用，不等；这回算出来的指纹、问到的几条交给 heard 记着
    private var saved: [Line]?
    /// 那边说查完了
    private var done = false
    var heard: (@Sendable (_ hash: String?, _ lines: [Line]?) -> Void)?

    /// name：文件名，只在这里看出是蓝光还是网络版，不发
    init(_ work: Work, name: String, duration: Double?, ask: @escaping Ask) {
        self.work = work
        self.duration = duration
        self.ask = ask
        kinds = Self.kinds(name)
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// 指纹不会变；几条里有给它找的中文的，才不等这回的
    func recall(hash: String?, lines: [Line]) {
        sync {
            self.hash = hash
            if lines.contains(where: \.isMain) { saved = lines }
        }
    }

    // MARK: 有哪几条

    /// 和打开影片同时问。file：算指纹用的，没有原文件可读的（服务器转码）是 nil。
    /// now：开放之前就要内容的（MP4：做成文件里的轨道），一知道有中文那条就去取
    func lines(_ file: ExternalFileReader?, now: Bool = false, within seconds: Double? = nil) async -> [Line] {
        let job = sync { () -> Task<[Line], Never> in
            if let looking { return looking }
            let t = Task {
                let list = await self.look(file)
                if now, let main = list.first(where: \.isMain) { self.sync { if self.ahead == nil { self.ahead = Task { await self.get(main, fps: nil, times: nil) } } } }
                return list
            }
            looking = t
            return t
        }
        if let saved = sync({ saved }) {
            if now, let main = saved.first(where: \.isMain) { sync { if ahead == nil { ahead = Task { await self.get(main, fps: nil, times: nil) } } } }
            return saved
        }
        return await Self.value(of: job, within: seconds ?? patience) ?? []
    }

    private struct Answer: Decodable {
        struct Sub: Decodable {
            var id: String?
            var srclang: String?
            var label: String?
            var main: Bool?
        }
        var subs: [Sub]?
        /// 还没查完
        var pending: Bool?
    }

    /// 有没有找来的中文，说得准了没有：没问到、那边还没查完的是 false
    var isSettled: Bool { sync { done } }

    /// 打开时没说准的：接着问到说准为止。有中文的回那一份（清洗好的整份 WebVTT）；没有、一直问不到的是 nil
    func late() async -> Data? {
        var list = await lines(nil, within: 20), left = [2.0, 4, 8, 15]
        while true {
            if let main = list.first(where: \.isMain) { return await text(main) }
            if isSettled || left.isEmpty || Task.isCancelled { return nil }
            guard (try? await Task.sleep(nanoseconds: UInt64(left.removeFirst() * 1e9))) != nil else { return nil }
            list = await look(nil)
        }
    }

    private func look(_ file: ExternalFileReader?) async -> [Line] {
        if let file, sync({ hash }) == nil {
            // 末尾那 64 KB 要另读一次：服务器慢的不等它，先按编号找
            let h = await Self.value(of: Task { try? await file.fingerprint() }, within: 1.5) ?? nil
            sync { hash = h }
            if h != nil { heard?(h, nil) }
        }
        // 认不出是哪一部的，没有地方可问
        guard sync({ hash }) != nil || work.tmdb != nil || work.imdb != nil else { sync { done = true }; return [] }
        guard let r = await ask("/api/subs/ext", query, nil, 8) else { return [] }
        // 片库服务还没有这个接口：不用再问
        if r.code == 404 { sync { done = true } }
        guard r.code == 200, let a = try? JSONDecoder().decode(Answer.self, from: r.data) else { return [] }
        if a.pending != true { sync { done = true } }
        let l = (a.subs ?? []).compactMap { s -> Line? in
            guard let lang = s.srclang, !lang.isEmpty, let label = s.label, !label.isEmpty else { return nil }
            let code = s.main == true ? "" : s.id ?? ""
            guard s.main == true || !code.isEmpty else { return nil }
            return Line(code: code, lang: lang, label: label)
        }
        heard?(sync { hash }, l)
        return l
    }

    /// 打开详情页时先让那边去找着（不下载、不等）。true：已经找好了，以后不用再问
    func warm() async -> Bool {
        guard work.tmdb != nil || work.imdb != nil, let r = await ask("/api/subs/ext", query + [("warm", "1")], nil, 15), r.code == 200,
              let a = try? JSONDecoder().decode(Answer.self, from: r.data) else { return false }
        return a.subs?.contains { $0.main == true } == true
    }

    private var query: [(String, String)] {
        var q = [("kind", work.isMovie ? "movie" : "tv")]
        if let t = work.tmdb { q.append(("id", String(t))) }
        if let i = work.imdb { q.append(("imdb", i)) }
        if !work.isMovie, let s = work.season, let e = work.episode { q += [("s", String(s)), ("e", String(e))] }
        if let h = sync({ hash }) { q.append(("hash", h)) }
        if let d = duration, d > 0 { q.append(("dur", String(Int(d.rounded())))) }
        if !kinds.isEmpty { q.append(("rel", kinds.joined(separator: ","))) }
        return q
    }

    // MARK: 取一条

    /// 清洗好的整份 WebVTT。找过、没有能用的是空的；一直没取到是 nil
    func text(_ line: Line, fps: Double? = nil, times: Times? = nil) async -> Data? {
        if line.isMain, let ahead = sync({ ahead }) { return await ahead.value }
        return await get(line, fps: fps, times: times)
    }

    private func get(_ line: Line, fps: Double?, times: Times?) async -> Data? {
        var q = query, left = pauses
        if let fps, fps > 0 { q.append(("fps", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), fps))) }
        if !line.isMain { q.append(("lang", line.code)) }
        let body = times.flatMap { try? JSONEncoder().encode($0) }
        if body != nil { q.append(("own", "1")) }
        struct No: Decodable { var pending: Bool? }
        while true {
            if let r = await ask("/api/subs/ext/vtt", q, body, 25) {
                if r.code == 200 { return r.data }
                // 404 带着 pending：那边还在下载、对时间；不带的是找过了、没有
                let busy = r.code == 404 && (try? JSONDecoder().decode(No.self, from: r.data))?.pending == true
                guard busy || r.code == 429 || r.code >= 500 else { return Data() }
            }
            guard !left.isEmpty, !Task.isCancelled else { return nil }
            guard (try? await Task.sleep(nanoseconds: UInt64(left.removeFirst() * 1e9))) != nil else { return nil }
        }
    }

    /// 从文件的索引里看自己的字幕每句是什么时候。文字的、写着多久的最好；强制字幕一部片就几句，不用它
    static func times(_ x: RemuxIndex) -> Times? {
        func count(_ s: RemuxIndex.Subtitle) -> Int { s.positions.count / 4 }
        let usable = x.subs.filter { !$0.forced && (40...12_000).contains(count($0)) }
        guard let s = usable.first(where: { $0.format != .picture }) ?? usable.first else { return nil }
        func ms(_ t: Int) -> Int { Int((x.seconds(t) * 1000).rounded()) }
        let at = stride(from: 0, to: s.positions.count - 3, by: 4), starts = at.map { max(0, ms(s.positions[$0])) }
        guard s.format != .picture, at.allSatisfy({ s.positions[$0 + 1] > 0 }) else { return Times(s: starts, e: nil) }
        return Times(s: starts, e: at.map { max(0, ms(s.positions[$0] + s.positions[$0 + 1])) })
    }

    // MARK: 片源是哪一种

    private static let words: [(String, String)] = [
        ("bluray", #"blu[ ._-]?ray|\bb[dr]-?(?:rip|remux)\b|\bbd\b|\buhd\b"#), ("web", #"\bweb(?:[ ._-]?(?:dl|rip))?\b"#), ("hdtv", #"\b(?:hd|pd|uhd)tv(?:rip)?\b"#),
        ("dvd", #"\bdvd(?:[ ._-]?(?:rip|scr|[59]))?\b"#), ("extended", #"\bextended\b|加长"#), ("uncut", #"\b(?:uncut|unrated)\b|未删减|未分级"#),
        ("theatrical", #"\btheatrical\b"#), ("director", #"\bdirector'?s?[ ._-]?(?:cut|edition)\b|导演剪辑"#), ("remastered", #"\bremastered\b"#), ("imax", #"\bimax\b"#),
    ]

    /// 片名里也会有这几个词（「Unrated」）：多说一个只是排先后时的参考
    static func kinds(_ name: String) -> [String] {
        let n = name.replacingOccurrences(of: "_", with: " ")
        return words.filter { n.range(of: $0.1, options: [.regularExpression, .caseInsensitive]) != nil }.map(\.0)
    }

    // MARK: 排进菜单

    /// 和片库的影片一样的先后：自带的 → 找来的中文 → 旁边的（只当备用）→ 找来的别的语言（已经有的语言不再列）。
    /// inside：片子自带的那几条是什么语言（不在 list 里的）；fetch：那一条的内容怎么取。
    /// list 里已经有找来的那条（下载时一起存着的）就用它
    static func join(_ list: [ExternalReel.Sidecar], _ lines: [Line], inside: [String], fetch: (Line) -> @Sendable () async -> Data?) -> [ExternalReel.Sidecar] {
        let stored = list.first { $0.place == .online }
        guard stored != nil || !lines.isEmpty else { return list }
        func one(_ l: Line, _ place: ExternalReel.Sidecar.Place) -> ExternalReel.Sidecar {
            var s = ExternalReel.Sidecar(ext: "vtt", lang: l.lang, name: l.label)
            (s.place, s.fetch) = (place, fetch(l))
            return s
        }
        var own = list.filter { $0.place == .own }, spare = list.filter { $0.place == .beside }, have = inside + own.filter { !$0.forced }.map(\.lang)
        // 找来的不是简体中文、片子自带里已经有同一种语言：不再列，系统的菜单只按语言起名字，两条分不出来
        if let s = stored ?? lines.first(where: \.isMain).map({ one($0, .online) }), s.lang == "zh-Hans" || !have.contains(where: { same($0, s.lang) }) {
            own.append(s)
            have.append(s.lang)
            for i in spare.indices { spare[i].name += L("（备用）") }
        }
        have += spare.filter { !$0.forced }.map(\.lang)
        var more: [ExternalReel.Sidecar] = []
        for l in lines where !l.isMain && !have.contains(where: { same($0, l.lang) }) {
            more.append(one(l, .more))
            have.append(l.lang)
        }
        return own + spare + more
    }

    /// 中文分简繁，别的语言只看是哪一种
    private static func same(_ a: String, _ b: String) -> Bool {
        let a = a.lowercased(), b = b.lowercased()
        func base(_ s: String) -> String { s.hasPrefix("zh") || s.hasPrefix("yue") ? s : String(s.prefix { $0 != "-" }) }
        return a == b || base(a) == base(b)
    }

    // MARK: 等一会儿

    /// 最多等这么久；到点没好、自己被取消了是 nil，那件事接着做（下次来要就有了）
    static func value<T: Sendable>(of job: Task<T, Never>, within seconds: Double) async -> T? {
        let once = Once<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                once.set(c)
                Task { once.resume(await job.value) }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                    once.resume(nil)
                }
            }
        } onCancel: { once.resume(nil) }
    }

    private final class Once<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<T?, Never>?
        private var done = false

        func set(_ c: CheckedContinuation<T?, Never>) {
            lock.lock()
            let late = done
            if !late { waiting = c }
            lock.unlock()
            if late { c.resume(returning: nil) }
        }

        func resume(_ v: T?) {
            lock.lock()
            let c = waiting
            (waiting, done) = (nil, true)
            lock.unlock()
            c?.resume(returning: v)
        }
    }
}
