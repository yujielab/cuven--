import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 本机代理 /e/<令牌>/ 后面接的是什么：在本机换封装的（ExternalReel），或者服务器转码的（ExternalRelay）
protocol ReelService: AnyObject, Sendable {
    /// rel：/e/<令牌>/ 后面那一截；query：问号后面的原样（没有是 nil）
    func respond(_ rel: String, query: String?, _ reply: ReelReply) async
    func close() async
}

/// 服务器（Emby / Jellyfin）转码出来的 HLS，经本机转一手：播放器认不了自签的证书，也不会照用户点过的「信任」走。
/// 列表里的地址换成本机的（/e/<令牌>/h/<服务器上的路径>），分段原样转；字幕取回来在本机切成段（x0.m3u8、x0/12.vtt）加进主列表。
///
/// 转码出来的只有一条声音。文件里的几条都列在主列表里，别的那几条写着 y3.m3u8：播放器来要它，就是人选了那一条，
/// 告诉外面（onSound）重新要一份带那条声音的，从现在的位置接上。
///
/// list：转的不是转码，是 .strm 指到的那份 m3u8。不带服务器的令牌；列表、分段、密钥不管在哪个主机上都经本机（o1/…），带上要的请求头
final class ExternalRelay: ReelService, @unchecked Sendable {
    private let http: ExternalHTTP
    private let master: URL
    private let headers: [String: String]
    /// 「https://nas.example.com:8920」：同一个来源的才经本机
    private let origin: String
    private let root: String
    private let single: Bool
    private let texts: SidecarTexts
    private var subtitles: [ExternalReel.Sidecar] { texts.list }
    /// 两种语言并成的那条
    private let duet: ExternalDuet?
    /// 没有中文字幕的综艺，翻成中文的那条
    let gloss: ExternalGloss?
    private let duration: Double?
    private let isList: Bool

    private let lock = NSLock()
    /// 列表里写过的地址（h/…）。只转这些：隔空播放时局域网里也连得上，拿到令牌的不能借用户的登录去问他的服务器别的事
    private var listed = Set<String>()
    /// 别的主机：第几个 → 「https://cdn.example.com」
    private var others: [String] = []
    private var chapters: [ExternalChapter]
    private var sounds: [ExternalStreamSound]
    /// 这一份里是哪一条声音
    private let sound: Int?
    private var pick: (@Sendable (Int) -> Void)?
    private var closed = false, lent = false
    /// 每个 TS 分段从影片的哪一秒起（列表里看来的）
    private var starts: [String: Double] = [:]
    /// 影片的 0 秒对着画面时间戳的哪儿（90 kHz）：fMP4 是 0；TS 要看分段里写的（Emby 从 10 秒起）。exact：从第一段看来的
    private var clock: (at: Int, exact: Bool)?
    /// fMP4 的分段：跳着看以后服务器写的时间不对，改回影片里的
    private let fragments = EmbyFragments()
    /// 那头是 Emby
    private let emby: Bool
    /// 最近几段各花了几秒：等那台服务器给出来的，和传过来的；各有多大
    private var spent: [(wait: Double, send: Double, bytes: Int)] = []
    /// 要一段，这么多秒还没有回应就再要一次（测试里调小）
    var patience = 20.0

    /// single：主列表里只留第一档（原样转出来的那一档）。后面几档是给放不了 HDR 的设备的，带宽写得和第一档一样；
    /// 播放器要是挑中了它们，服务器得把整部重新编码一遍
    /// texts、glossed：换音轨时接着用原来那一份取好的字幕、翻好的
    init(http: ExternalHTTP, master: URL, headers: [String: String], token: String, single: Bool, subtitles: [ExternalReel.Sidecar] = [], duration: Double? = nil,
         chapters: [ExternalChapter] = [], sounds: [ExternalStreamSound] = [], sound: Int? = nil, list: Bool = false, texts: SidecarTexts? = nil,
         gloss setup: ExternalGloss.Setup? = nil, glossed: ExternalGloss? = nil) {
        self.http = http
        self.master = master
        self.headers = headers
        self.single = single
        self.texts = texts ?? SidecarTexts(subtitles, http: http, duration: duration ?? 0)
        let beside = self.texts.list, all = self.texts
        let spoken = sounds.sorted { ($0.index == sound ? -1 : $0.index) < ($1.index == sound ? -1 : $1.index) }.compactMap(\.lang)
        gloss = glossed ?? setup.flatMap { s in
            guard case .beside(let j)? = ExternalGloss.pick(nil, beside: beside, spoken: s.show.spoken, sounds: spoken) else { return nil }
            return ExternalGloss.make(GlossWritten(beside[j].lang, all, j), s, "x" + beside[j].lang)
        }
        duet = ExternalDuet(nil, beside: beside, shown: ExternalReel.shown(ExternalReel.listed(beside), own: 0), spoken: spoken)
        self.duration = duration
        self.chapters = chapters
        self.sounds = sounds
        self.sound = sound
        isList = list
        emby = headers["X-Emby-Authorization"] != nil
        origin = Self.origin(master)
        root = "/e/\(token)/"
    }

    static func origin(_ u: URL) -> String {
        "\((u.scheme ?? "").lowercased())://\((u.host ?? "").lowercased())" + (u.port.map { ":\($0)" } ?? "")
    }

    func close() async {
        if sync({ closed = true; return !lent }) { texts.close(); gloss?.close() }
    }

    /// 取好的字幕，换音轨时交给下一份接着用：这一份关掉时不停它
    func lend() -> SidecarTexts { sync { lent = true }; return texts }

    /// 人选了别的音轨
    func onSound(_ f: @escaping @Sendable (Int) -> Void) { sync { pick = f } }

    /// 这一条服务器给不了：不再列
    func drop(sound i: Int) { sync { sounds.removeAll { $0.index == i } } }

    /// 时间多半花在等它转出来，不是花在传：那台服务器转不过来，网不慢（ExternalEase）
    var isLate: Bool { sync { spent.count > 2 && spent.filter { $0.wait > max($0.send, 1) }.count * 2 > spent.count } }

    /// 最近几段来得有多快：一秒几个字节，量不准的是 nil
    var pace: Double? { ExternalEase.pace(sync { spent }.map { ($0.bytes, $0.wait + $0.send) }) }

    var marks: [ExternalChapter] { sync { chapters } }
    var voices: [ExternalStreamSound] { sync { sounds } }
    func setChapters(_ list: [ExternalChapter]) { sync { chapters = list } }

    /// 菜单里的几条是服务器上的第几条
    func tracks(_ server: [ExternalServerTrack]) -> ExternalTracks {
        ExternalTracks(RemuxPlaylist.media(listing(voices)) + RemuxPlaylist.media(ExternalReel.listed(subtitles)), index: nil, beside: subtitles, sound: sound, server: server)
    }

    /// 几条音轨怎么列
    private func listing(_ sounds: [ExternalStreamSound]) -> [RemuxPlaylist.Sound] {
        sounds.map { s in
            RemuxPlaylist.Sound(uri: s.index == sound ? nil : "y\(s.index).m3u8", lang: s.lang ?? "und", name: ExternalTrackName.sound(s),
                                channels: s.channels.map { min($0, 6) }, isDefault: s.index == sound)
        }
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func respond(_ rel: String, query: String?, _ reply: ReelReply) async {
        if rel.hasPrefix("x") || duet != nil && rel.hasPrefix("d0") || gloss != nil && rel.hasPrefix("z0") { return await text(rel, reply) }
        if rel.hasPrefix("y") { return await other(rel, reply) }
        if rel == ExternalChapters.file {
            do { return try await ExternalReel.send(ExternalChapters.json(sync { chapters }, duration: duration), "application/json", reply) } catch { return reply.abort() }
        }
        let url = rel == "master.m3u8" ? master : target(rel, query)
        guard let url else { return await refuse(404, reply) }
        var began = false
        do {
            if let kept = fragments.header(url) { return try await ExternalReel.send(kept, "video/mp4", reply) }
            var list = url.path.lowercased().hasSuffix(".m3u8")
            // 刚开始转码，第一段常常要等上好一会儿（NAS 上十几二十秒）
            var req = request(url, timeout: 75)
            if !list, let r = reply.range, !fragments.whole(url) { req.setValue(r, forHTTPHeaderField: "Range") }
            await fragments.turn(url)
            defer { fragments.done(url) }
            let asked = Date()
            var body = try await emby && !list ? open(req, again: patience) : http.open(req)
            defer { body.cancel() }
            // 老的 Emby（4.7）转到片尾，最后一段刚开始写就去要，回的是空的：等一下再要
            var tries = 0
            while emby, !list, tries < 60, body.response.statusCode == 200, body.response.value(forHTTPHeaderField: "Content-Length") == "0" {
                tries += 1
                body.cancel()
                try await Task.sleep(nanoseconds: 500_000_000)
                body = try await open(req, again: patience)
            }
            let code = body.response.statusCode, given = Date()
            guard (200...299).contains(code) else { return await refuse(code == 404 ? 404 : (code >= 500 ? 503 : 502), reply) }
            var head: Data?
            // 别处的列表，地址不一定写着 .m3u8：看回来的是什么
            if isList, !list, code == 200 {
                head = try await body.next()
                list = head?.starts(with: Data("#EXTM3U".utf8)) == true || head?.starts(with: [0xEF, 0xBB, 0xBF] + Data("#EXTM3U".utf8)) == true
            }
            if list {
                var data = head ?? Data()
                while let d = try await body.next() {
                    data.append(d)
                    guard data.count <= 8 << 20 else { throw ExternalError.badResponse }
                }
                var text = String(decoding: data, as: UTF8.self)
                if isList, rel == "master.m3u8" {
                    guard text.contains("#EXTM3U") else { throw ExternalError.badResponse }
                    // 指到的就是分段列表：字幕、章节要写在主列表里，外面包一层
                    if text.contains("#EXTINF"), !subtitles.isEmpty || !ExternalChapters.shown(sync { chapters }).isEmpty {
                        text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-STREAM-INF:BANDWIDTH=8000000\n" + (body.url ?? url).absoluteString + "\n"
                    }
                }
                if rel != "master.m3u8" { text = fragments.list(text, at: body.url ?? url) } else if single { text = Self.first(text) }
                text = rewrite(text, at: body.url ?? url)
                if rel == "master.m3u8" {
                    text = ExternalReel.starting(add(text), query)
                    // 片子的列表自己带着字幕的，没有列翻的那条
                    if text.contains(ExternalGloss.uri) { gloss?.warm(at: ExternalReel.start(query) ?? 0) }
                }
                if text.contains("#EXTINF") { note(text) }
                let out = Data(text.utf8)
                began = true
                try await reply.begin(200, type: "application/vnd.apple.mpegurl", length: Int64(out.count), extra: "")
                try await reply.write(out)
                return await reply.finish()
            }
            let type = body.response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            // 压缩过的（有的反向代理什么都压）：收到的是解开以后的，长度对不上，按不知道长度发
            let packed = !["", "identity"].contains((body.response.value(forHTTPHeaderField: "Content-Encoding") ?? "").lowercased())
            let length = packed ? nil : body.response.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
            let part = body.response.value(forHTTPHeaderField: "Content-Range").map { "Content-Range: \($0)\r\n" } ?? ""
            began = true
            try await reply.begin(code == 206 ? 206 : 200, type: type, length: length, extra: part)
            if !reply.headOnly {
                var probe = subtitles.isEmpty ? nil : Data()
                let filter = code == 200 ? fragments.filter(url) { [http] u in
                    let (d, r) = try await http.send(self.request(u, timeout: 10), limit: 1 << 20)
                    guard r.statusCode == 200 else { throw ExternalError.badResponse }
                    return d
                } : nil
                func piece() async throws -> Data? {
                    if let d = head { head = nil; return d }
                    return try await body.next()
                }
                var bytes = 0
                while var d = try await piece() {
                    bytes += d.count
                    if probe != nil {
                        probe?.append(d)
                        if learn(probe ?? d, rel) || probe?.count ?? 0 > 512 << 10 { probe = nil }
                    }
                    if let filter { d = await filter.feed(d) }
                    if !d.isEmpty { try await reply.write(d) }
                }
                if let rest = filter?.finish(), !rest.isEmpty { try await reply.write(rest) }
                sync { spent = spent.suffix(4) + [(given.timeIntervalSince(asked), Date().timeIntervalSince(given), bytes)] }
            }
            await reply.finish()
        } catch {
            if began { reply.abort() } else { await refuse((error as? ExternalError) == .notFound ? 404 : 503, reply) }
        }
    }

    /// 跳的那一下，Emby 的 ffmpeg 要是刚好写完退出，那一次请求它就永远不回：等一会儿还没有回应，收掉再要一次就有了。
    /// Jellyfin 没有这个毛病，而且头一段还没写出来就再要的话，它会把 ffmpeg 重起一遍，慢的机器上越催越慢
    private func open(_ req: URLRequest, again seconds: Double) async throws -> ExternalBody {
        let ask = Task { [http] in try await http.open(req) }
        let clock = Task { if (try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))) != nil { ask.cancel() } }
        defer { clock.cancel() }
        do {
            return try await withTaskCancellationHandler { try await ask.value } onCancel: { ask.cancel() }
        } catch {
            guard ask.isCancelled, !Task.isCancelled else { throw error }
            return try await http.open(req)
        }
    }

    private func request(_ url: URL, timeout: Double) -> URLRequest {
        var r = URLRequest(url: url)
        // 列表里指到别的主机去的：口令、Cookie 不跟过去，别的（Referer、User-Agent）那边也认
        let away = isList && Self.origin(url) != origin
        for (k, v) in headers where !(away && ExternalHTTP.isSecret(k)) { r.setValue(v, forHTTPHeaderField: k) }
        r.timeoutInterval = timeout
        return r
    }

    private func refuse(_ code: Int, _ reply: ReelReply) async {
        try? await reply.begin(code, type: "", length: 0, extra: "")
        await reply.finish()
    }

    /// 本机的地址（h/…、o1/…）指到哪儿。只转列表里写过的
    private func target(_ rel: String, _ query: String?) -> URL? {
        let host = sync { () -> String? in
            guard listed.contains(rel) else { return nil }
            if rel.hasPrefix("h/") { return origin }
            guard rel.hasPrefix("o"), let i = Int(rel.dropFirst().prefix { $0 != "/" }), others.indices.contains(i) else { return nil }
            return others[i]
        }
        return host.flatMap { URL(string: $0 + rel.drop { $0 != "/" } + (query.map { "?" + $0 } ?? "")) }
    }

    // MARK: 别的音轨

    /// y3.m3u8：人选了那一条。这一份里没有它，外面重新要一份换上来；等的这会儿不回话，换好了这个连接就断了
    private func other(_ rel: String, _ reply: ReelReply) async {
        guard rel.hasSuffix(".m3u8"), let i = Int(rel.dropFirst().dropLast(5)), let f = sync({ sounds.contains { $0.index == i } && i != sound ? pick : nil }) else { return await refuse(404, reply) }
        f(i)
        for _ in 0..<150 where !sync({ closed || !sounds.contains { $0.index == i } }) {
            guard (try? await Task.sleep(nanoseconds: 200_000_000)) != nil else { break }
        }
        await refuse(404, reply)
    }

    // MARK: 字幕

    /// 一段多少秒
    private static let step = 30.0

    /// 主列表里的字幕换成我们的（服务器自己列的那些时间常常对不上，名字也是英文的），几条音轨都列上，章节也写上。
    /// 别处的列表自己带着字幕的照它的来
    private func add(_ text: String) -> String {
        let (sounds, chapters) = sync { (self.sounds, self.chapters) }
        let voices = sounds.count > 1 && sounds.contains { $0.index == sound }
        let keeps = subtitles.isEmpty || (isList && text.contains("TYPE=SUBTITLES"))
        var list = ExternalReel.listed(subtitles)
        if !keeps, gloss == nil, let i = ExternalReel.shown(list, own: 0) {
            list[i].isDefault = true
            // 先去取着：等播放器来要时多半已经有了
            if !subtitles[i].isPicture { texts.start(i) }
        }
        if !keeps, let duet { list.insert(duet.listed, at: duet.slot(own: 0)) }
        if !keeps, gloss != nil {
            var z = ExternalGloss.listed
            z.isDefault = true
            list.insert(z, at: 0)
        }
        guard !keeps || voices else { return ExternalChapters.mark(text, chapters) }
        var out: [String] = [], added = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("#EXT-X-MEDIA:"), !keeps && line.contains("TYPE=SUBTITLES") || voices && line.contains("TYPE=AUDIO") { continue }
            guard line.hasPrefix("#EXT-X-STREAM-INF:") else { out.append(line); continue }
            if !added {
                if voices {
                    out += RemuxPlaylist.media(listing(sounds))
                }
                if !keeps { out += RemuxPlaylist.media(list) }
            }
            added = true
            func set(_ line: String, _ key: String, _ group: String) -> String {
                line.replacingOccurrences(of: ",\(key)=\"[^\"]*\"", with: "", options: .regularExpression) + ",\(key)=\"\(group)\""
            }
            var l = line.hasSuffix("\r") ? String(line.dropLast()) : line
            if voices { l = set(l, "AUDIO", "aud") }
            if !keeps { l = set(l, "SUBTITLES", "sub") }
            out.append(l)
        }
        return ExternalChapters.mark(out.joined(separator: "\n"), chapters)
    }

    /// 分段列表：记下每一段从哪一秒起
    private func note(_ text: String) {
        guard !subtitles.isEmpty else { return }
        var at = 0.0, length = 0.0, found: [String: Double] = [:], mapped = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("#EXT-X-MAP") { mapped = true }
            if line.hasPrefix("#EXTINF:") { length = Double(line.dropFirst(8).prefix { $0 != "," }) ?? 0 }
            if line.isEmpty || line.hasPrefix("#") { continue }
            found[Self.path(line)] = at
            at += length
        }
        sync {
            if mapped { clock = (0, true) } else { starts.merge(found) { $1 } }
        }
    }

    private static func path(_ s: String) -> String { String(s.prefix { $0 != "?" }) }

    /// 看一眼 TS 分段的时间戳。看出来了（或者用不着看）：true
    private func learn(_ data: Data, _ rel: String) -> Bool {
        let known = sync { (clock, starts[root + rel]) }
        guard known.0?.exact != true, let start = known.1 else { return true }
        guard let pts = Self.stamp(data) else { return false }
        // 服务器切的地方和它列表里写的差一两秒是常事，只有第一段说得准。别的段看着像从 10 秒起的（Emby）就按 10 秒
        let at = pts - Int(start * 90_000), usual = 900_000
        sync { if start == 0 || clock == nil { clock = (start > 0 && abs(at - usual) < 540_000 ? usual : at, start == 0) } }
        return true
    }

    /// TS 里第一帧画面的时间戳；前面这些里还没有就是 nil
    static func stamp(_ data: Data) -> Int? {
        let b = [UInt8](data)
        guard let first = b.indices.prefix(188).first(where: { b[$0] == 0x47 && $0 + 188 < b.count && b[$0 + 188] == 0x47 }) else { return nil }
        for p in stride(from: first, through: b.count - 188, by: 188) where b[p] == 0x47 && b[p + 1] & 0x40 != 0 && b[p + 3] & 0x10 != 0 {
            let q = p + 4 + (b[p + 3] & 0x20 != 0 ? 1 + Int(b[p + 4]) : 0)
            guard q + 14 <= p + 188, b[q] == 0, b[q + 1] == 0, b[q + 2] == 1, b[q + 3] & 0xF0 == 0xE0, b[q + 7] & 0x80 != 0 else { continue }
            let t = b[(q + 9)..<(q + 14)].map(Int.init)
            return (t[0] >> 1 & 7) << 30 | t[1] << 22 | (t[2] >> 1) << 15 | t[3] << 7 | t[4] >> 1
        }
        return nil
    }

    /// x0.m3u8、x0/12.vtt；d0 是两种语言并成的那条，z0 是翻成中文的那条
    private func text(_ rel: String, _ reply: ReelReply) async {
        let parts = rel.dropFirst().split(separator: "/").map(String.init), kind = rel.prefix(1), both = kind != "x"
        guard let j = parts.first.flatMap({ Int($0.replacingOccurrences(of: ".m3u8", with: "")) }), subtitles.indices.contains(j) else { return await refuse(404, reply) }
        do {
            if parts.count == 1 {
                // 不知道片子多长时，按最后一句
                var end = duration ?? 0
                if end <= 0, !both, case .cues(let c)? = await texts.got(j, within: 10) { end = c.map(\.end).max().map { $0 + 60 } ?? 0 }
                if end <= 0 { end = 6 * 3600 }
                let n = max(1, Int((end / Self.step).rounded(.up)))
                let list = (0..<n).map { k in "#EXTINF:\(String(format: "%.3f", min(Self.step, max(0.1, end - Double(k) * Self.step)))),\n\(kind)\(j)/\(k).vtt" }
                let out = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(Int(Self.step))\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n" + list.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
                return try await ExternalReel.send(Data(out.utf8), "application/vnd.apple.mpegurl", reply)
            }
            guard parts.count == 2, let k = Int(parts[1].replacingOccurrences(of: ".vtt", with: "")), k >= 0 else { return await refuse(404, reply) }
            let from = Double(k) * Self.step, to = from + Self.step
            let (list, at) = kind == "z" ? (try await gloss?.cues(from: from, to: to) ?? [], await tick(Date().addingTimeInterval(5))) : both ? await ready(from, to) : await ready(j, from, to)
            try await ExternalReel.send(RemuxSubtitles.vtt(list.filter { $0.start < from + Self.step && $0.end > from }, clock: at), "text/vtt", reply)
        } catch { reply.abort() }
    }

    /// 这一段的字幕取回来了、画面的时间也看出来了。最多等 10 秒：等不到这一段就先没有字幕，不把画面也拖住
    private func ready(_ j: Int, _ from: Double, _ to: Double) async -> ([RemuxCue], Int) {
        let until = Date().addingTimeInterval(subtitles[j].fetch == nil ? 10 : 5), list: [RemuxCue]
        switch await texts.got(j, within: until.timeIntervalSinceNow) {
        case .cues(let c)?: list = c
        case .pictures(let p)?: list = await p.cues(from: from, to: to)
        // 没有的、还没取回来的：这一段先空着
        default: return ([], sync { clock }?.at ?? usual)
        }
        return (list, await tick(until))
    }

    /// 并成的那条：两份都取回来再并
    private func ready(_ from: Double, _ to: Double) async -> ([RemuxCue], Int) {
        let until = Date().addingTimeInterval(10)
        @Sendable func whole(_ s: ExternalDuet.Source, _ seconds: Double) async -> [RemuxCue]? {
            guard case .beside(let j) = s, case .cues(let c)? = await self.texts.got(j, within: seconds) else { return nil }
            return c
        }
        let list = (try? await duet?.cues(from: from, to: to) { s, a, b in (await whole(s, max(0, until.timeIntervalSinceNow)) ?? []).filter { $0.start < b && $0.end > a } }
            times: { s in await whole(s, 0)?.map { ($0.start, $0.end) } }) ?? []
        return (list, await tick(until))
    }

    /// 画面的时间从哪儿起；到点还看不出来就按平常的
    private func tick(_ until: Date) async -> Int {
        while Date() < until, !Task.isCancelled {
            if let c = sync({ clock }) { return c.at }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return sync { clock }?.at ?? usual
    }

    /// 一直看不出来时按这个：Emby 的 TS 从 10 秒起；别处的（加了密的分段看不进去）多半是 ffmpeg 切的，从 1.4 秒起
    private var usual: Int { isList ? 126_000 : 900_000 }

    // MARK: 列表

    /// 主列表只留第一个 #EXT-X-STREAM-INF 和它的地址
    static func first(_ text: String) -> String {
        var seen = 0, skip = false
        return text.components(separatedBy: "\n").filter { line in
            if line.hasPrefix("#EXT-X-STREAM-INF") { seen += 1; skip = seen > 1; return !skip }
            if line.hasPrefix("#") { return !(seen > 1 && line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF")) }
            let keep = !skip || line.trimmingCharacters(in: .whitespaces).isEmpty
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { skip = false }
            return keep
        }.joined(separator: "\n")
    }

    private func number(_ host: String) -> Int {
        sync {
            if let i = others.firstIndex(of: host) { return i }
            others.append(host)
            return others.count - 1
        }
    }

    /// 列表里的每个地址：同一台服务器的换成本机的，别处的写成完整地址（isList 的都经本机）
    func rewrite(_ text: String, at base: URL) -> String {
        var found = Set<String>()
        func local(_ s: String) -> String {
            guard let u = URL(string: s, relativeTo: base)?.absoluteURL else { return s }
            let host = Self.origin(u), c = URLComponents(url: u, resolvingAgainstBaseURL: true)
            guard host == origin || isList && (host.hasPrefix("http://") || host.hasPrefix("https://")) else { return u.absoluteString }
            // 令牌在请求头里带着，地址里的去掉：播放器会把地址记进它自己的访问日志
            let query = c?.percentEncodedQuery?.split(separator: "&").filter { p in
                let name = p.prefix { $0 != "=" }.lowercased()
                return isList || name != "apikey" && name != "api_key"
            }.joined(separator: "&") ?? ""
            var path = c?.percentEncodedPath ?? u.path
            if !path.hasPrefix("/") { path = "/" + path }
            let rel = (host == origin ? "h" : "o\(number(host))") + path
            found.insert(rel)
            return root + rel + (query.isEmpty ? "" : "?" + query)
        }
        let out = text.components(separatedBy: "\n").map { raw -> String in
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.isEmpty { return line }
            guard line.hasPrefix("#") else { return local(line) }
            guard let r = line.range(of: "URI=\"") else { return line }
            guard let e = line[r.upperBound...].firstIndex(of: "\"") else { return line }
            return line[..<r.upperBound] + local(String(line[r.upperBound..<e])) + line[e...]
        }.joined(separator: "\n")
        sync { listed.formUnion(found) }
        return out
    }
}
