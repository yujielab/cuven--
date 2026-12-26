import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 播放器那头的一个请求，回应往这儿写。真机上是本机代理的一个连接（ExternalRoute.swift），测试里换成别的
protocol ReelReply: AnyObject, Sendable {
    var headOnly: Bool { get }
    /// 「bytes=a-b」原样
    var range: String? { get }
    /// length 不给 = 分块发
    func begin(_ code: Int, type: String, length: Int64?, extra: String) async throws
    /// 等那头收下才回来：播放器收得慢，这边读得也慢
    func write(_ data: Data) async throws
    func finish() async
    /// 中途断开：播放器知道这一段没发完，会自己再要（不让半截分段被当成完整的）
    func abort()
}

/// 播放器那头断了
struct ReelGone: Error {}

/// 记着头发出去没有。发到一半断了的只能掐断：再写一个头，会被当成影片的内容收下
private final class ReelOnce: ReelReply, @unchecked Sendable {
    private let to: ReelReply
    private let lock = NSLock()
    private var flag = false

    init(_ r: ReelReply) { to = r }

    var began: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    private func mark() { lock.lock(); flag = true; lock.unlock() }

    var headOnly: Bool { to.headOnly }
    var range: String? { to.range }
    func begin(_ code: Int, type: String, length: Int64?, extra: String) async throws {
        mark()
        try await to.begin(code, type: type, length: length, extra: extra)
    }
    func write(_ data: Data) async throws { try await to.write(data) }
    func finish() async { await to.finish() }
    func abort() { to.abort() }
}

/// 等「有变化了」：改完的那边叫一声 open，等着的醒来自己再看一眼。任务取消了也醒
final class ReelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var last = 0
    private var version = 0

    var mark: Int { lock.lock(); defer { lock.unlock() }; return version }

    func open() {
        lock.lock()
        version &+= 1
        let w = waiters
        waiters = [:]
        lock.unlock()
        for c in w.values { c.resume() }
    }

    /// mark 以后已经变过就马上回
    func wait(since mark: Int) async {
        let id = ticket()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                let now = version != mark || Task.isCancelled
                if !now { waiters[id] = c }
                lock.unlock()
                if now { c.resume() }
            }
        } onCancel: {
            lock.lock()
            let c = waiters.removeValue(forKey: id)
            lock.unlock()
            c?.resume()
        }
    }

    private func ticket() -> Int { lock.lock(); defer { lock.unlock() }; last &+= 1; return last }
}

/// 把一段（对应的那几个簇）读一遍：视频、音轨、字幕同时拆出来。视频分段、换了的音轨、字幕要的是同一段时共用这一遍，不各读一次
final class SegmentPass: @unchecked Sendable {
    let segment: Int
    let wants: RemuxSegment.Wants

    /// 拆完以后留下的
    struct Output: Sendable {
        var audio: [Int: Data] = [:]
        var raw: [Int: [RemuxFrame]] = [:]
        var subs: [Int: [RemuxSubtitleBlock]] = [:]
    }

    /// 视频没人拿时最多先堆这么多；总共不超过 keep 的整段留着（播放器断开重要一次时从头给，不用重读）
    private static let limit = 24 << 20, keep = 16 << 20

    private let lock = NSLock()
    private let gate = ReelGate()
    private var video: [Data] = []
    private var cursor = 0
    /// 视频正有人在拿：一份只给一个人
    private var taken = false
    private var total = 0
    private var queued = 0
    private var dropped = false
    private var output: Output?
    /// 视频都出完了（音轨可能还没有）
    private var ended = false
    private var failure: Error?
    /// 有几个在等音轨 / 字幕：这时视频先堆着，不等播放器来拿（不然互相等）
    private var pressing = 0
    private var users = 0
    private(set) var task: Task<Void, Never>?

    init(_ segment: Int, _ wants: RemuxSegment.Wants) {
        self.segment = segment
        self.wants = wants
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var finished: Bool { sync { output != nil } }
    var failed: Bool { sync { failure != nil } }
    var heldBytes: Int { sync { dropped ? queued : total } }
    var idle: Bool { sync { users == 0 } }

    func start(_ body: @escaping @Sendable () async -> Void) { task = Task.detached(priority: .userInitiated) { await body() } }
    func retain() { sync { users += 1 } }
    /// 放手。没人要了又还没读完：回 true
    func release() -> Bool { sync { users -= 1; return users <= 0 && output == nil && failure == nil } }
    func cancel() { task?.cancel(); fail(ExternalError.cancelled) }

    // MARK: 拆的那边

    func add(_ parts: [Data]) {
        guard !parts.isEmpty else { return }
        sync {
            video.append(contentsOf: parts)
            for p in parts { total += p.count; queued += p.count }
            trim()
        }
        gate.open()
    }

    var isFull: Bool { sync { queued > Self.limit } }

    func push(_ parts: [Data]) async throws {
        add(parts)
        while true {
            try Task.checkCancellation()
            let m = gate.mark
            if sync({ queued <= Self.limit || pressing > 0 }) { return }
            await gate.wait(since: m)
        }
    }

    /// 视频给完了，音轨还在拆的先别让播放器等
    func endVideo() { sync { ended = true }; gate.open() }
    func finish(_ o: Output) { sync { output = o }; gate.open() }
    func fail(_ e: Error) { sync { if output == nil, failure == nil { failure = e } }; gate.open() }

    /// 太大的不整段留着：给过播放器的丢掉
    private func trim() {
        guard total > Self.keep, cursor > 0 else { return }
        for i in 0..<cursor where !video[i].isEmpty { video[i] = Data(); dropped = true }
    }

    // MARK: 要的那边

    /// 从头拿视频。前面的已经丢掉了、正有别人在拿、读坏了的：false（得另读一遍）。fresh：刚开始读的，读坏了由 next 说为什么
    func claim(fresh: Bool = false) -> Bool {
        sync {
            guard wants.video, !dropped, !taken, fresh || failure == nil else { return false }
            taken = true
            cursor = 0
            queued = total
            return true
        }
    }

    /// 拿完了，或者那头断了
    func leave() { sync { taken = false } }

    /// 下一块视频；nil = 这一段完了
    func next() async throws -> Data? {
        while true {
            try Task.checkCancellation()
            let m = gate.mark
            let r: Result<Data?, Error>? = sync {
                if cursor < video.count {
                    let d = video[cursor]
                    cursor += 1
                    queued -= d.count
                    trim()
                    return .success(d)
                }
                if ended || output != nil { return .success(nil) }
                return failure.map { .failure($0) }
            }
            if let r {
                gate.open()
                return try r.get()
            }
            await gate.wait(since: m)
        }
    }

    /// 等整段拆完（音轨、字幕要的）
    func result() async throws -> Output {
        sync { pressing += 1 }
        gate.open()
        defer { sync { pressing -= 1 } }
        while true {
            try Task.checkCancellation()
            let m = gate.mark
            let r: Result<Output, Error>? = sync { output.map { .success($0) } ?? failure.map { .failure($0) } }
            if let r { return try r.get() }
            await gate.wait(since: m)
        }
    }
}

/// 翻字幕、听写那头要手上的数据时找它：放映建好了才接上
private final class ReelTap: @unchecked Sendable { weak var reel: ExternalReel? }

/// 除了 MKV、MP4 的片子怎么拆（Engine/）：分好了段，一段一段地要
protocol ReelEngine: AnyObject, Sendable {
    var index: RemuxIndex { get }
    /// 这台设备解得比放快几倍；不用解的是无穷大
    var speed: Double { get }
    /// 视频边出边推给 pass，音轨、字幕最后一起回
    func run(_ pass: SegmentPass) async throws -> SegmentPass.Output
    /// 听写、看画面用的：第 k 段，只用手上已经有的数据，不碰播放那几条线。一会儿拆不出来的是 nil
    func take(_ k: Int, _ wants: RemuxSegment.Wants) async -> (output: SegmentPass.Output, video: Data)?
    func close()
}

/// 一部外接影片在本机的「放映」：播放器要主列表、分段、字幕，都从这里出。
/// MKV 边读边改装成 fMP4（Remux/，和 Worker 对片库里的 MKV 做的是同一件事）；MP4 原样转给播放器，只改几个标记；
/// 别的（TS、AVI、WMV…）由引擎拆成一样的 fMP4
actor ExternalReel: ReelService {
    enum Film: Sendable {
        case remux(RemuxIndex), file(RemuxMP4), engine(ReelEngine)

        /// 分段放的；整份原样转的没有
        var index: RemuxIndex? {
            switch self {
            case .remux(let i): return i
            case .engine(let e): return e.index
            case .file: return nil
            }
        }
    }

    /// 文件旁边的（或者服务器另给的、Cuven 在线找来的）字幕
    struct Sidecar: Sendable {
        /// 片子自带的（服务器抽出来的）、放在旁边的、找来的中文、找来的别的语言（ExternalOnline.join）
        enum Place: Sendable { case own, beside, online, more }

        /// 在线找来的没有
        var url: URL?
        var headers: [String: String] = [:]
        var ext: String
        var lang: String
        var name: String
        var forced = false
        var isDefault = false
        /// 给听障的人看的：系统在名字后面自己标出来
        var isHearing = false
        /// 已经取回来的（认语言时读过一遍）
        var cues: [RemuxCue]?
        var place = Place.beside
        /// 在用户服务器上的编号（ExternalTracks）
        var index: Int?
        /// 在线找来的：不去用户的服务器取，问 Cuven 要（ExternalOnline.text）
        var fetch: (@Sendable () async -> Data?)?
    }

    /// 默认开哪条和片库的影片一样：中文的，片子自带的在前。一条中文都没有时，放在文件旁边、看不出语言的那条多半就是给它配的
    static func shown(_ subs: [RemuxPlaylist.Subtitle], own: Int) -> Int? {
        RemuxPlaylist.preferredSubtitle(subs) ?? subs.indices.first { $0 >= own && !subs[$0].forced && subs[$0].lang == "und" && subs[$0].place != .online }
    }

    static func listed(_ sidecars: [Sidecar]) -> [RemuxPlaylist.Subtitle] {
        sidecars.enumerated().map { j, s in
            RemuxPlaylist.Subtitle(uri: "x\(j).m3u8", lang: s.lang, name: s.name, forced: s.forced, hearingImpaired: s.isHearing, isDefault: false, picture: s.isPicture,
                                   place: s.place == .own ? .own : s.place == .beside ? .beside : .online)
        }
    }

    nonisolated let path: String
    nonisolated let film: Film
    private nonisolated let file: ExternalFileReader
    private nonisolated let sidecars: [Sidecar]
    private nonisolated let master: String
    /// MP4 的文件头，看过的那几截（RemuxHead）
    private nonisolated let head: RemuxHead?
    /// 章节（setChapters 以后可能才有）
    private var chapters: [ExternalChapter]
    private nonisolated let texts: SidecarTexts
    /// 两种语言并成的那条
    private nonisolated let duet: ExternalDuet?
    /// 没有中文字幕的综艺，翻成中文的那条
    nonisolated let gloss: ExternalGloss?
    /// 没有任何字幕、要听写的是第几条音轨：读视频时顺手把它也单独拆出来
    private nonisolated let listened: Int?
    /// 并那一条、翻那一条时读过的句子
    private nonisolated let said: RemuxSubtitles.Book
    /// 默认开着的是旁边那几条里的哪一条
    private nonisolated let first: Int?
    /// 能不能在本机把 DTS / TrueHD 转成 AC-3
    private nonisolated let transcoding: Bool

    private var closed = false
    private var passes: [SegmentPass] = []
    /// 播放器最近要过的视频分段：音轨要的比它靠后，说明那一段的视频马上也要来
    private var lastVideo = -1
    /// 哪几条转码音轨最近有人要
    private var activeRaw: [Int: Date] = [:]
    /// 拆好、转好的音轨分段（「a1/12」）
    private var shelf: [String: Data] = [:]
    private var shelfOrder: [String] = []
    private var shelfBytes = 0
    /// 没有索引位置的字幕：每段拆出来的记着。文字的很小；图形的大，只留最近拆的那些
    private var blocks: [Int: [Int: [RemuxSubtitleBlock]]] = [:]
    private var pictures: [(sub: Int, segment: Int, bytes: Int)] = []
    /// 图形字幕认字的，一条轨一个
    private var captions: [Int: EngineCaptions] = [:]
    private var encoding: Task<Data, Error>?
    private var feeds: [Feed] = []

    private final class Feed {
        let feed: ExternalFeed
        var busy = true
        /// 这条连接手上有的：从哪儿到哪儿
        var window: Range<Int64> = 0..<0
        var used = Date()
        /// 最近读完的是第几段视频，连着读了几段
        var last = -1
        var run = 0
        init(_ f: ExternalFeed) { feed = f }
    }

    init(path: String, file: ExternalFileReader, film: Film, sidecars: [Sidecar], transcoding: Bool,
         audioName: (RemuxIndex.Audio) -> String, subtitleName: (RemuxIndex.Subtitle) -> String, chapters: [ExternalChapter] = [], head: RemuxHead? = nil,
         gloss setup: ExternalGloss.Setup? = nil) {
        self.chapters = chapters
        self.head = head
        let texts = SidecarTexts(sidecars, http: file.http, duration: film.index?.duration ?? 0)
        self.texts = texts
        let said = RemuxSubtitles.Book()
        self.said = said
        self.path = path
        self.file = file
        self.film = film
        self.sidecars = sidecars
        self.transcoding = transcoding
        if let index = film.index {
            var subs = index.subs.enumerated().map { i, s in
                RemuxPlaylist.Subtitle(uri: "s\(i).m3u8", lang: s.lang, name: subtitleName(s), forced: s.forced,
                                       hearingImpaired: s.hearingImpaired, isDefault: false, picture: s.format == .picture)
            }
            subs += Self.listed(sidecars)
            // 能放的几条音轨，默认的在前
            let main = RemuxPlaylist.defaultAudio(index, transcoding: transcoding), sounds = index.audio.enumerated().filter { !$0.element.commentary }.sorted { ($0.offset == main ? -1 : $0.offset) < ($1.offset == main ? -1 : $1.offset) }
            let spoken = sounds.map(\.element.lang), tap = ReelTap()
            let source = setup.flatMap { ExternalGloss.pick(index, beside: sidecars, spoken: $0.show.spoken, sounds: spoken, ear: $0.ear?.lang) }
            gloss = setup.flatMap { s in
                switch source {
                case .inside(let i)?:
                    return ExternalGloss.make(GlossWritten(lang: index.subs[i].lang) { _ in ExternalDuet.times(index, i) } read: {
                        try await RemuxSubtitles.cues(index, sub: i, from: $0, to: $1, file, book: said) ?? []
                    } near: { RemuxSubtitles.span(index, sub: i, from: $0, to: $1).map(file.holds) ?? false }, s, "s\(i)")
                case .beside(let j)?: return ExternalGloss.make(GlossWritten(sidecars[j].lang, texts, j), s, "x" + sidecars[j].lang)
                case .loose(let i)?:
                    let reader = GlossLoose(index, i) { k in await tap.reel?.loose(i, k) ?? nil }
                    return ExternalGloss.make(GlossLive(lang: index.subs[i].lang, heard: false, kept: s.keep("l\(i)")?.pieces ?? []) { await reader.read($0) }, s, "l\(i)")
                case .heard(let i)?:
                    guard let ear = s.ear else { return nil }
                    let from = GlossHearing.Source(segment: { t in
                        Self.segment(index, at: t).map { k in let w = RemuxSubtitles.window(index, k); return (k, w.0, w.1) }
                    }, sound: { k in await tap.reel?.voice(i, k) ?? nil }, sight: ear.sight.map { look in { k, t in
                        guard let d = await tap.reel?.picture(k) ?? nil else { return nil }
                        return await look(d, t + Double(RemuxIndex.shift))
                    } })
                    let hearing = GlossHearing(from, spoken: ear.lang, open: ear.open)
                    return ExternalGloss.make(GlossLive(lang: ear.lang, heard: true, kept: s.keep("v\(i)")?.pieces ?? [], read: { await hearing.read($0) }, close: { hearing.close() }), s, "v\(i)")
                case nil: return nil
                }
            }
            if case .heard(let i)? = source, gloss != nil { listened = i } else { listened = nil }
            // 有翻的那条，就是一条中文都没有：默认开着的是它
            let shown = gloss == nil ? Self.shown(subs, own: index.subs.count) : nil
            if let shown { subs[shown].isDefault = true }
            duet = ExternalDuet(index, beside: sidecars, shown: shown, spoken: spoken)
            if let duet { subs.insert(duet.listed, at: duet.slot(own: index.subs.count)) }
            if gloss != nil {
                var z = ExternalGloss.listed
                z.isDefault = true
                subs.insert(z, at: 0)
            }
            first = shown.flatMap { $0 >= index.subs.count ? $0 - index.subs.count : nil }
            master = RemuxPlaylist.master(index, transcoding: transcoding, audioName: audioName, subtitles: subs)
            tap.reel = self
        } else {
            master = ""
            first = nil
            duet = nil
            gloss = nil
            listened = nil
        }
    }

    /// 真的在放了 / 不放了：往前多读的那一截（ExternalAhead）跟着开、跟着丢
    nonisolated func follow(_ on: Bool) {
        guard on else { return file.ahead.close() }
        let length: Double?
        if case .file(let mp4) = film { length = mp4.duration } else { length = film.index?.duration }
        file.follow(length)
        Task { await settle() }
    }

    nonisolated var ahead: ExternalAhead { file.ahead }

    func close() {
        closed = true
        file.ahead.close()
        for p in passes { p.cancel() }
        passes = []
        shelf = [:]
        shelfOrder = []
        (blocks, pictures, captions) = ([:], [], [:])
        texts.close()
        gloss?.close()
        encoding?.cancel()
        let open = feeds
        feeds = []
        for f in open { Task { await f.feed.close() } }
        if case .engine(let e) = film { e.close() }
    }

    /// 关了以后值得留一会儿的：引擎拆的占着解码器，不留
    nonisolated var keeps: Bool { if case .engine = film { return false }; return true }

    /// 播放器关了，一会儿可能又点开：索引、字幕、章节留着，读到一半的、拆好的分段和连接都放掉
    func rest() {
        for p in passes { p.cancel() }
        passes = []
        (shelf, shelfOrder, shelfBytes) = ([:], [], 0)
        activeRaw = [:]
        let open = feeds
        feeds = []
        for f in open { Task { await f.feed.close() } }
    }

    // MARK: 从哪儿起

    /// 接着放的：地址里带上位置，主列表就叫播放器从那儿起（EXT-X-START），那一段也先读着。
    /// 不带的话它先把开头下一遍才算准备好，再跳过去：片子大、服务器远的，白等好几秒
    static func url(_ u: URL, from t: Double?) -> URL {
        guard let t, t.isFinite, t > 1, u.lastPathComponent == "master.m3u8", var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return u }
        // 片库的主列表还带着 duo（ExternalDuet.asking）：留着
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "t" } + [URLQueryItem(name: "t", value: RemuxMath.fixed3(t))]
        return c.url ?? u
    }

    /// 主列表里写上从哪一秒起。服务器转码的那种（ExternalRelay）尤其要：不写的话它先从头转一段，跳过去又从头转起
    /// 别处的列表（.strm）自己写了的照它的：一份列表里写两行，播放器整个不认
    static func starting(_ list: String, _ query: String?) -> String {
        guard let t = start(query), !list.contains("#EXT-X-START"), let r = list.range(of: "#EXT-X-INDEPENDENT-SEGMENTS") ?? list.range(of: "#EXTM3U") else { return list }
        return list.replacingCharacters(in: r, with: list[r] + "\n#EXT-X-START:TIME-OFFSET=" + RemuxMath.fixed3(t))
    }

    static func start(_ query: String?) -> Double? {
        query.flatMap { URLComponents(string: "?" + $0)?.queryItems?.first { $0.name == "t" }?.value }.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// 第 t 秒在哪一段
    static func segment(_ index: RemuxIndex, at t: Double) -> Int? {
        var end = 0.0
        for (k, d) in index.durations.enumerated() {
            end += d
            if t < end { return k }
        }
        return nil
    }

    // MARK: 播放器要什么

    /// rel：/e/<编号>/ 后面的那一截
    func respond(_ rel: String, query: String?, _ to: ReelReply) async {
        let reply = ReelOnce(to)
        do {
            guard !closed else { throw ExternalError.notFound }
            // 从哪儿放起，那几分钟的先翻着
            if rel == "master.m3u8", !reply.headOnly { gloss?.warm(at: Self.start(query) ?? 0) }
            if rel == "master.m3u8", !reply.headOnly, let index = film.index, let t = Self.start(query), let k = Self.segment(index, at: t), k > 0 {
                if case .remux = film, !passes.contains(where: { $0.segment == k && !$0.failed }) { _ = begin(index, k, wants(index, k, video: true)) }
                return try await Self.send(Data(Self.starting(try playlist("master", index), query).utf8), Self.m3u8, reply)
            }
            try await serve(rel, reply)
        } catch {
            await Self.fail(error, reply)
        }
    }

    /// 头还没发的给个状态码；已经在发的只能断开
    private static func fail(_ error: Error, _ reply: ReelOnce) async {
        if error is ReelGone || reply.began { return reply.abort() }
        let code: Int
        switch error as? ExternalError {
        case .cancelled: return reply.abort()
        case .signIn, .forbidden: code = 403
        case .notFound: code = 404
        // 文件本身的毛病，再要一遍也一样；别的（网断了…）过会儿再来
        default: code = error is RemuxError || error is RemuxAudio.Failure ? 500 : 503
        }
        do {
            try await reply.begin(code, type: "text/plain", length: 0, extra: "")
            await reply.finish()
        } catch {
            reply.abort()
        }
    }

    private static let m3u8 = "application/vnd.apple.mpegurl"

    private func serve(_ rel: String, _ reply: ReelReply) async throws {
        guard let index = film.index else {
            guard case .file(let mp4) = film, rel.hasPrefix("file.") else { throw ExternalError.notFound }
            return try await direct(mp4, reply)
        }
        if rel == ExternalChapters.file { return try await Self.send(ExternalChapters.json(chapters, duration: index.duration), "application/json", reply) }
        let parts = rel.split(separator: "/").map(String.init)
        // 列表：master、v、a1、t2、s0、x0
        if parts.count == 1, let name = parts.first, name.hasSuffix(".m3u8") {
            return try await Self.send(Data(try playlist(String(name.dropLast(5)), index).utf8), Self.m3u8, reply)
        }
        guard parts.count == 2, let dot = parts[1].firstIndex(of: ".") else { throw ExternalError.notFound }
        let dir = parts[0], stem = String(parts[1][..<dot])
        let kind = dir.first ?? " ", track = Int(dir.dropFirst())
        if stem == "init" {
            switch kind {
            case "v" where dir == "v": return try await Self.send(RemuxInit.video(index), "video/mp4", reply)
            case "a", "t":
                guard let i = track, index.audio.indices.contains(i) else { throw ExternalError.notFound }
                if kind == "t" { activeRaw[i] = Date() }
                return try await Self.send(RemuxInit.audio(index, i), "audio/mp4", reply)
            default: throw ExternalError.notFound
            }
        }
        guard let k = Int(stem), k >= 0, k < index.segmentCount else { throw ExternalError.notFound }
        switch kind {
        case "v" where dir == "v":
            try await video(index, k, reply)
        case "a", "t":
            guard let i = track, index.audio.indices.contains(i) else { throw ExternalError.notFound }
            try await Self.send(kind == "a" ? try await audio(index, i, k) : try await converted(index, i, k), "audio/mp4", reply)
        case "s":
            guard let i = track, index.subs.indices.contains(i) else { throw ExternalError.notFound }
            try await Self.send(try await subtitle(index, i, k), "text/vtt", reply)
        case "x":
            guard let j = track, sidecars.indices.contains(j) else { throw ExternalError.notFound }
            try await Self.send(await sidecar(index, j, k), "text/vtt", reply)
        case "d":
            guard let duet, track == 0 else { throw ExternalError.notFound }
            try await Self.send(try await both(duet, index, k), "text/vtt", reply)
        case "z":
            guard let gloss, track == 0 else { throw ExternalError.notFound }
            let (from, to) = RemuxSubtitles.window(index, k)
            try await Self.send(RemuxSubtitles.vtt(try await gloss.cues(from: from, to: to)), "text/vtt", reply)
        default:
            throw ExternalError.notFound
        }
    }

    private func playlist(_ name: String, _ index: RemuxIndex) throws -> String {
        if name == "master" {
            // 默认开着的那条要是在线找来的，先去取着：等播放器来要时多半已经有了
            if let j = first, sidecars[j].fetch != nil { texts.start(j) }
            return ExternalChapters.mark(master, chapters)
        }
        if name == "v" { return RemuxPlaylist.video(index, transcoding: transcoding) }
        guard let i = Int(name.dropFirst()), i >= 0 else { throw ExternalError.notFound }
        switch name.first {
        case "a", "t":
            guard index.audio.indices.contains(i) else { throw ExternalError.notFound }
            if name.first == "t" { activeRaw[i] = Date() }
            return RemuxPlaylist.audio(index, i, transcoding: transcoding)
        case "s" where index.subs.indices.contains(i), "x" where sidecars.indices.contains(i), "d" where duet != nil && i == 0, "z" where gloss != nil && i == 0:
            let dir = name
            return RemuxPlaylist.subtitles(index, transcoding: transcoding) { "\(dir)/\($0).vtt" }
        default:
            throw ExternalError.notFound
        }
    }

    // MARK: 视频

    private func video(_ index: RemuxIndex, _ k: Int, _ reply: ReelReply) async throws {
        lastVideo = k
        if reply.headOnly {
            try await reply.begin(200, type: "video/mp4", length: nil, extra: "")
            return await reply.finish()
        }
        let pass: SegmentPass
        if let p = passes.last(where: { $0.segment == k && $0.claim() }) { pass = p } else {
            pass = begin(index, k, wants(index, k, video: true))
            guard pass.claim(fresh: true) else { throw ExternalError.cancelled }
        }
        pass.retain()
        defer {
            pass.leave()
            letGo(pass)
        }
        // 第一块出来了才回头：读不到的还能给播放器一个状态码
        guard let first = try await pass.next() else { throw ExternalError.badResponse }
        try await reply.begin(200, type: "video/mp4", length: nil, extra: "")
        try await reply.write(first)
        while let d = try await pass.next() { try await reply.write(d) }
        await reply.finish()
    }

    /// 这一遍顺手拆哪些：别的直通音轨都拆出来（人换音轨时前面缓冲过的那几段不用重读），转码的只拆最近有人要的（很大）
    private func wants(_ index: RemuxIndex, _ k: Int, video: Bool, audio i: Int? = nil) -> RemuxSegment.Wants {
        var w = RemuxSegment.Wants()
        w.video = video
        let copies = index.audio.indices.filter { index.audio[$0].mode == .copy && $0 != index.muxed }
        w.audio = Set(video ? Array(copies.prefix(6)) : [])
        if transcoding {
            w.raw = Set(activeRaw.filter { Date().timeIntervalSince($0.value) < 90 }.keys)
        }
        if let i {
            if index.audio[i].mode == .copy { w.audio.insert(i) } else { w.raw.insert(i) }
        }
        if !video, let i, index.audio[i].mode == .copy { w.raw = [] }
        w.subs = Set(index.subs.indices.filter { !index.subs[$0].hasCues && blocks[$0]?[k] == nil })
        if video, let i = listened { w.audio.insert(i) }
        return w
    }

    // MARK: 手上已有的数据（听写、没记位置的字幕）

    /// 第 k 段的字幕块：跟着视频拆出来过的直接给
    func loose(_ i: Int, _ k: Int) async -> [RemuxSubtitleBlock]? {
        if let b = blocks[i]?[k] { return b }
        var w = RemuxSegment.Wants()
        (w.video, w.subs) = (false, [i])
        guard !closed, let b = await take(k, w)?.output.subs[i] else { return nil }
        blocks[i, default: [:]][k] = b
        return b
    }

    /// 第 k 段的声音，单声道。拆不出、解不开的当这一段没有声音，不卡在这儿
    func voice(_ i: Int, _ k: Int) async -> GlossSound? {
        guard !closed, let index = film.index, index.audio.indices.contains(i) else { return nil }
        let d: Data
        if let have = shelf["a\(i)/\(k)"] { d = have } else {
            var w = RemuxSegment.Wants()
            (w.video, w.audio) = (false, [i])
            guard let got = await take(k, w)?.output.audio[i] else { return nil }
            d = got
        }
        let silence = GlossSound(samples: [], rate: 48000, start: RemuxSubtitles.window(index, k).0)
        #if canImport(CuvenVx)
        guard !d.isEmpty else { return silence }
        guard var s = await Task.detached(priority: .utility, operation: { EngineVoice.mono(RemuxInit.audio(index, i) + d) }).value else { return silence }
        // 分段里的时间整体往后挪过
        s.start -= Double(RemuxIndex.shift)
        return s
        #else
        return silence
        #endif
    }

    /// 第 k 段的画面，装好的 fMP4：看一眼上面写着什么字
    func picture(_ k: Int) async -> Data? {
        guard !closed, let index = film.index, let v = await take(k, RemuxSegment.Wants())?.video, !v.isEmpty else { return nil }
        return RemuxInit.video(index) + v
    }

    /// 播放器取回来过的、往前多存着的数据里有第 k 段才拆，不为它去服务器
    private nonisolated func take(_ k: Int, _ wants: RemuxSegment.Wants) async -> (output: SegmentPass.Output, video: Data)? {
        guard let index = film.index, (0..<index.segmentCount).contains(k) else { return nil }
        if case .engine(let e) = film { return await e.take(k, wants) }
        let range = index.range(of: k)
        // 一段几十 MB 的（4K 原盘）不为听写去拆
        guard range.count < 48 << 20, file.holds(range) else { return nil }
        return await Task.detached(priority: .utility) { [file] in
            let parser = RemuxSegment(index, k, wants: wants)
            var at = range.lowerBound, video = Data()
            func add(_ l: [Data]) { if wants.video { for d in l { video.append(d) } } }
            while at < range.upperBound, !parser.isDone {
                guard let d = try? await file.read(at..<min(range.upperBound, at + 1 << 20)), !d.isEmpty, let l = try? parser.feed(d) else { return nil }
                add(l)
                at += Int64(d.count)
            }
            guard let l = try? parser.finish() else { return nil }
            add(l)
            var out = SegmentPass.Output()
            for i in wants.audio { out.audio[i] = parser.audioSegment(i) }
            for i in wants.subs { out.subs[i] = parser.subtitleBlocks(i) }
            return (out, video)
        }.value
    }

    /// 开始读一段
    private func begin(_ index: RemuxIndex, _ k: Int, _ wants: RemuxSegment.Wants) -> SegmentPass {
        let pass = SegmentPass(k, wants)
        passes.append(pass)
        prune()
        pass.start { [weak self] in await self?.run(pass, index) }
        return pass
    }

    /// 留最近几遍：正有人用的不动，别的按先后丢（视频没人来拿的一段可能几十 MB）
    private func prune() {
        var bytes = passes.reduce(0) { $0 + $1.heldBytes }
        while passes.count > 2, passes.count > 6 || bytes > 96 << 20,
              let i = passes.dropLast().firstIndex(where: { $0.idle }) {
            bytes -= passes[i].heldBytes
            passes[i].cancel()
            passes.remove(at: i)
        }
    }

    private func letGo(_ pass: SegmentPass) {
        guard pass.release() else { return }
        // 播放器跳走了：等一小会儿没人接着要就不读了（重连一下又来要的不用从头来）
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await self?.drop(pass)
        }
    }

    private func drop(_ pass: SegmentPass) {
        guard pass.idle, !pass.finished else { return }
        pass.cancel()
        passes.removeAll { $0 === pass }
    }

    private nonisolated func run(_ pass: SegmentPass, _ index: RemuxIndex) async {
        if case .engine(let e) = film {
            do { await done(pass, try await e.run(pass)) } catch { pass.fail(error) }
            return
        }
        let k = pass.segment, range = index.range(of: k)
        var feed: ExternalFeed?
        // 往前多读的那一截里有的从那儿拿，没有的借一条连接
        func read(_ at: Int64, _ limit: Int64) async throws -> Data {
            if feed == nil, let d = try await file.ahead.next(at: at, limit: limit, lead: pass.wants.video) { return d }
            let f: ExternalFeed
            if let have = feed { f = have } else { f = await borrow(at: at) }
            feed = f
            return try await f.next(at: at, limit: limit)
        }
        var at = range.lowerBound
        do {
            let parser = RemuxSegment(index, k, wants: pass.wants)
            while at < range.upperBound, !parser.isDone {
                try Task.checkCancellation()
                let d = try await read(at, range.upperBound)
                if d.isEmpty { break }
                at += Int64(d.count)
                try await pass.push(try parser.feed(d))
            }
            try await pass.push(try parser.finish())
            var out = SegmentPass.Output()
            for i in pass.wants.audio { out.audio[i] = parser.audioSegment(i) }
            for i in pass.wants.subs { out.subs[i] = parser.subtitleBlocks(i) }
            for i in pass.wants.raw {
                var frames = parser.rawFrames(i)
                // 转码音轨的分界比视频的晚一点点：差的那几帧在下一段开头的簇里
                let until = RemuxTranscode.until(index, i, k)
                var n = k + 1
                while n < index.segmentCount, (frames.last?.ns ?? .min) < until {
                    var w = RemuxSegment.Wants()
                    (w.video, w.raw) = (false, [i])
                    let more = RemuxSegment(index, n, wants: w), r = index.range(of: n)
                    var p = r.lowerBound
                    while p < r.upperBound, !more.isDone, (more.rawFrames(i).last?.ns ?? .min) < until {
                        try Task.checkCancellation()
                        let d = try await read(p, r.upperBound)
                        if d.isEmpty { break }
                        p += Int64(d.count)
                        _ = try more.feed(d)
                    }
                    // 两段的帧不重叠，直接接上。时间一样的也要：TrueHD 一帧不到 1 毫秒，文件里的时间只精确到毫秒
                    frames += more.rawFrames(i)
                    n += 1
                }
                out.raw[i] = frames
            }
            // 先还连接再交差：播放器一收完就来要下一段，得借得到这一条
            if let f = feed { feed = nil; await giveBack(f, after: pass.wants.video ? k : nil) }
            await done(pass, out)
        } catch {
            pass.fail(error)
            if let feed { await giveBack(feed) }
        }
    }

    private func done(_ pass: SegmentPass, _ out: SegmentPass.Output) {
        for (i, d) in out.audio { put("a\(i)/\(pass.segment)", d) }
        for (i, b) in out.subs {
            blocks[i, default: [:]][pass.segment] = b
            if film.index?.subs[i].format == .picture { pictures.append((i, pass.segment, b.reduce(0) { $0 + $1.data.count })) }
        }
        var bytes = pictures.reduce(0) { $0 + $1.bytes }
        while bytes > 24 << 20, pictures.count > 1 {
            let old = pictures.removeFirst()
            bytes -= old.bytes
            blocks[old.sub]?[old.segment] = nil
        }
        pass.finish(out)
        prune()
    }

    // MARK: 音轨

    private func audio(_ index: RemuxIndex, _ i: Int, _ k: Int) async throws -> Data {
        guard index.audio[i].mode == .copy else { throw ExternalError.notFound }
        if let d = shelf["a\(i)/\(k)"] { return d }
        let out = try await output(index, i, k) { $0.wants.audio.contains(i) }
        guard let d = out.audio[i] else { throw ExternalError.badResponse }
        return d
    }

    /// 转成 AC-3 的那几条
    private func converted(_ index: RemuxIndex, _ i: Int, _ k: Int) async throws -> Data {
        guard transcoding, index.audio[i].mode == .transcode else { throw ExternalError.notFound }
        activeRaw[i] = Date()
        let key = "t\(i)/\(k)"
        if let d = shelf[key] { return d }
        let frames = try await output(index, i, k) { $0.wants.raw.contains(i) }.raw[i] ?? []
        // 一个一个转：几段同时转会把手机的几个核占满
        let before = encoding
        let t = Task.detached(priority: .userInitiated) { () throws -> Data in
            _ = await before?.result
            try Task.checkCancellation()
            let job = RemuxTranscode.job(index, i, k, frames: frames)
            return RemuxTranscode.fragments(index, i, k, ac3: try RemuxAudio.encode(job))
        }
        encoding = t
        let d = try await t.value
        put(key, d)
        return d
    }

    /// 拆这一段的结果：正在拆的、拆好的里头有要的那条就用它，没有才另读一遍
    private func output(_ index: RemuxIndex, _ i: Int, _ k: Int, has: (SegmentPass) -> Bool) async throws -> SegmentPass.Output {
        let pass: SegmentPass
        if let p = passes.last(where: { $0.segment == k && !$0.failed && has($0) }) {
            pass = p
        } else {
            // 视频还没要到这一段：多半马上就来要，一遍里把视频也拆出来；已经要过了的只拆音轨
            pass = begin(index, k, wants(index, k, video: k > lastVideo && k <= lastVideo + 2, audio: i))
        }
        pass.retain()
        defer { letGo(pass) }
        return try await pass.result()
    }

    private func put(_ key: String, _ d: Data) {
        guard shelf[key] == nil else { return }
        shelf[key] = d
        shelfOrder.append(key)
        shelfBytes += d.count
        while shelfBytes > 48 << 20, shelfOrder.count > 1 {
            let old = shelfOrder.removeFirst()
            shelfBytes -= shelf.removeValue(forKey: old)?.count ?? 0
        }
    }

    // MARK: 字幕

    private func subtitle(_ index: RemuxIndex, _ i: Int, _ k: Int) async throws -> Data {
        if index.subs[i].format == .picture { return try await picture(index, i, k) }
        if index.subs[i].hasCues { return try await RemuxSubtitles.segment(index, sub: i, k, from: file) }
        await follow(i, k)
        try Task.checkCancellation()
        return RemuxSubtitles.segment(index, sub: i, k, blocks: blocks[i]?[k] ?? [])
    }

    /// 图形的：解开、认成文字
    private func picture(_ index: RemuxIndex, _ i: Int, _ k: Int) async throws -> Data {
        let key = "s\(i)/\(k)"
        if let d = shelf[key] { return d }
        let reader = captions[i] ?? EngineCaptions(), d: Data?
        captions[i] = reader
        if index.subs[i].hasCues {
            d = try await RemuxSubtitles.pictures(index, sub: i, k, from: file, reader)
        } else {
            await follow(i, k)
            try Task.checkCancellation()
            // 拆出来过又丢掉了，或者一直没人读到这一段：不等了，这次没有
            guard let now = blocks[i]?[k] else { return RemuxSubtitles.vtt([]) }
            d = await RemuxSubtitles.pictures(index, sub: i, k, before: blocks[i]?[k - 1] ?? [], blocks: now, reader)
        }
        // 没认出来的不记：下次要再认
        guard let d else { return RemuxSubtitles.vtt([]) }
        put(key, d)
        return d
    }

    /// 文件里没记这条字幕在哪儿
    private func follow(_ i: Int, _ k: Int) async {
        // 跟着视频那一遍拆出来的。那一段还没人读过就等一会儿，等不到先给空的
        let until = Date().addingTimeInterval(8)
        while blocks[i]?[k] == nil, Date() < until, !closed {
            if let p = passes.last(where: { $0.segment == k && $0.wants.subs.contains(i) && !$0.failed }) {
                p.retain()
                defer { letGo(p) }
                _ = try? await p.result()
                if p.failed || Task.isCancelled { break }
            } else {
                guard (try? await Task.sleep(nanoseconds: 200_000_000)) != nil else { break }
            }
        }
    }

    /// 两种语言并成的那条：影片里的只读这一段前后那几句，旁边的整份都在
    private nonisolated func both(_ duet: ExternalDuet, _ index: RemuxIndex, _ k: Int) async throws -> Data {
        // 两条加起来也只等这么久
        let (from, to) = RemuxSubtitles.window(index, k), until = Date().addingTimeInterval(10)
        return RemuxSubtitles.vtt(try await duet.cues(from: from, to: to) { [file, texts, sidecars, said] s, a, b in
            switch s {
            case .inside(let i): return try await RemuxSubtitles.cues(index, sub: i, from: a, to: b, file, book: said) ?? []
            case .beside(let j):
                let left = max(0, until.timeIntervalSinceNow)
                guard case .cues(let c)? = await texts.got(j, within: sidecars[j].fetch == nil ? left : min(left, 5)) else { return [] }
                return c.filter { $0.start < b && $0.end > a }
            }
        } times: { [texts] s in
            switch s {
            case .inside(let i): return ExternalDuet.times(index, i)
            case .beside(let j):
                guard case .cues(let c)? = await texts.got(j, within: 0) else { return nil }
                return c.map { ($0.start, $0.end) }
            }
        })
    }

    /// 旁边的一条、这一段的。还没取回来的先等一会儿，等不到这一段就空着，不把画面拖住
    private nonisolated func sidecar(_ index: RemuxIndex, _ j: Int, _ k: Int) async -> Data {
        switch await texts.got(j, within: sidecars[j].fetch == nil ? 10 : 5) {
        case .cues(let c)?: return RemuxSubtitles.segment(index, k, cues: c)
        case .pictures(let p)?:
            let (from, to) = RemuxSubtitles.window(index, k)
            return RemuxSubtitles.vtt(await p.cues(from: from, to: to))
        default: return RemuxSubtitles.vtt([])
        }
    }

    func setChapters(_ list: [ExternalChapter]) { chapters = list }

    /// 菜单里的几条是服务器上的第几条
    nonisolated func tracks(_ server: [ExternalServerTrack]) -> ExternalTracks {
        ExternalTracks(master.components(separatedBy: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:") }, index: film.index, beside: sidecars, server: server)
    }

    // MARK: MP4：原样转

    private nonisolated func direct(_ mp4: RemuxMP4, _ reply: ReelReply) async throws {
        let size = mp4.virtualSize, type = mp4.quicktime ? "video/quicktime" : "video/mp4"
        guard let r = Self.resolve(reply.range, size) else {
            try await reply.begin(416, type: type, length: 0, extra: "Content-Range: bytes */\(size)\r\n")
            return await reply.finish()
        }
        let extra = "Accept-Ranges: bytes\r\n" + (r.partial ? "Content-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(size)\r\n" : "")
        try await reply.begin(r.partial ? 206 : 200, type: type, length: Int64(r.range.count), extra: extra)
        if !reply.headOnly {
            for piece in mp4.pieces(r.range) {
                switch piece {
                case .memory(let d): try await reply.write(d)
                case .file(let part):
                    // 文件头看过了，在手上：不再去要一遍
                    let have = head?.prefix(part)
                    if let have { try await reply.write(have) }
                    let from = part.lowerBound + Int64(have?.count ?? 0)
                    if from < part.upperBound { try await copy(from..<part.upperBound, reply) }
                }
            }
        }
        await reply.finish()
    }

    /// 一截文件直接转给播放器；服务器那头断了从断的地方接着要。
    /// 播放器要一大截、放了手、又从差不多的地方要：和 MKV 一样借连接，往前多读的那一截里有的从那儿拿，不每次另开
    private nonisolated func copy(_ range: Range<Int64>, _ reply: ReelReply) async throws {
        if range.count > 512 << 10 { return try await flow(range, reply) }
        var failures = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await reply.write(try await file.read(range))
            } catch {
                guard failures < 4, ExternalFileReader.worthRetry(error) else { throw error }
                failures += 1
                try await Task.sleep(nanoseconds: [200, 800, 1_600, 3_000][failures - 1] * 1_000_000)
            }
        }
    }

    private nonisolated func flow(_ range: Range<Int64>, _ reply: ReelReply) async throws {
        var at = range.lowerBound, sent: Int64 = 0, feed: ExternalFeed?
        do {
            while at < range.upperBound {
                try Task.checkCancellation()
                let d: Data
                if let have = try await file.ahead.next(at: at, limit: range.upperBound, lead: true) {
                    d = have
                    if let f = feed { feed = nil; await giveBack(f) }
                } else {
                    let f: ExternalFeed
                    if let have = feed { f = have } else { f = await borrow(at: at) }
                    feed = f
                    d = try await f.next(at: at, limit: range.upperBound)
                    sent += Int64(d.count)
                }
                guard !d.isEmpty else { throw ExternalError.unreachable }
                try await reply.write(d)
                at += Int64(d.count)
                if let f = feed, sent >= ExternalAhead.rules.lead, file.ahead.wants(calm: Self.calm), await hand(f) { feed = nil }
            }
            if let feed { await giveBack(feed) }
        } catch {
            // 播放器走了：这条先按住。不然它自己收满一截才停，和播放器新要的那一处抢网速
            if let feed { await feed.halt(); await giveBack(feed) }
            throw error
        }
    }

    // MARK: 内存里的一块

    static func send(_ d: Data, _ type: String, _ reply: ReelReply) async throws {
        let size = Int64(d.count)
        guard reply.range != nil else {
            try await reply.begin(200, type: type, length: size, extra: "")
            if !reply.headOnly, size > 0 { try await reply.write(d) }
            return await reply.finish()
        }
        guard let r = resolve(reply.range, size) else {
            try await reply.begin(416, type: type, length: 0, extra: "Content-Range: bytes */\(size)\r\n")
            return await reply.finish()
        }
        let at = d.startIndex
        let part = r.partial ? d.subdata(in: (at + Int(r.range.lowerBound))..<(at + Int(r.range.upperBound))) : d
        let extra = r.partial ? "Accept-Ranges: bytes\r\nContent-Range: bytes \(r.range.lowerBound)-\(r.range.upperBound - 1)/\(size)\r\n" : ""
        try await reply.begin(r.partial ? 206 : 200, type: type, length: Int64(part.count), extra: extra)
        if !reply.headOnly { try await reply.write(part) }
        await reply.finish()
    }

    /// 「bytes=0-1023」「bytes=100-」「bytes=-500」；看不懂的当成没给。nil = 要的范围不在文件里
    static func resolve(_ header: String?, _ size: Int64) -> (range: Range<Int64>, partial: Bool)? {
        guard let h = header?.trimmingCharacters(in: .whitespaces).lowercased(), h.hasPrefix("bytes="), !h.contains(",") else { return (0..<size, false) }
        let p = h.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { Int64($0.trimmingCharacters(in: .whitespaces)) }
        guard p.count == 2, p[0] != nil || p[1] != nil else { return (0..<size, false) }
        guard size > 0 else { return nil }
        if let from = p[0] {
            let to = min(p[1] ?? size - 1, size - 1)
            return from >= 0 && from <= to ? (from..<(to + 1), true) : nil
        }
        guard let n = p[1], n > 0 else { return nil }
        return (max(0, size - n)..<size, true)
    }

    // MARK: 读文件的连接

    /// 连同往前多读的那一条，最多留三条
    private var most: Int { file.ahead.live ? 2 : 3 }

    /// 挑一条手上正好有（或者马上读到）这个位置的；没有就开新的
    private func borrow(at offset: Int64) -> ExternalFeed {
        let near = feeds.first { !$0.busy && $0.window.lowerBound <= offset && offset <= $0.window.upperBound + 3 << 20 && !$0.window.isEmpty }
        if let f = near ?? (feeds.count >= most ? feeds.filter { !$0.busy }.min { $0.used < $1.used } : nil) {
            f.busy = true
            return f.feed
        }
        let f = Feed(ExternalFeed(file))
        feeds.append(f)
        return f.feed
    }

    /// after：刚读完的是第几段视频
    private func giveBack(_ feed: ExternalFeed, after k: Int? = nil) async {
        let window = await feed.window
        guard let f = feeds.first(where: { $0.feed === feed }) else { return await feed.close() }
        f.busy = false
        f.window = window
        f.used = Date()
        if let k { (f.run, f.last) = (k == f.last + 1 ? f.run + 1 : 1, k) }
        if settle(f) { return }
        while feeds.count > most, let i = feeds.firstIndex(where: { !$0.busy && $0 !== f }) {
            let old = feeds.remove(at: i)
            await old.feed.close()
        }
        // 二十秒没人接着读就断开：不占着人家服务器的连接（网盘常常限制同时开几个）
        let stamp = f.used
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            await self?.rest(feed, since: stamp)
        }
    }

    /// 连着读了两段视频的就是跟着播放的那条：正放着的话交给 ExternalAhead 接着往前收
    private func settle(_ f: Feed) -> Bool {
        guard !closed, !f.busy, f.run >= 2, file.ahead.adopt(f.feed, f.window, size: file.size) else { return false }
        feeds.removeAll { $0 === f }
        return true
    }

    /// 刚开始放：前几段早出去了的，不等下一段
    private func settle() {
        if let f = feeds.filter({ !$0.busy }).max(by: { $0.used < $1.used }) { _ = settle(f) }
    }

    /// 一部 MP4 可能有两处同时在读（画面和声音不挨着的）：手上那份这么久没人来要，才换成别处的
    private static let calm = 15.0

    /// 原样转的那条，正用着就交过去
    private func hand(_ feed: ExternalFeed) async -> Bool {
        let window = await feed.window
        guard !closed, file.ahead.adopt(feed, window, size: file.size, calm: Self.calm) else { return false }
        feeds.removeAll { $0.feed === feed }
        return true
    }

    private func rest(_ feed: ExternalFeed, since stamp: Date) async {
        guard let i = feeds.firstIndex(where: { $0.feed === feed }), !feeds[i].busy, feeds[i].used == stamp else { return }
        feeds.remove(at: i)
        await feed.close()
    }
}
