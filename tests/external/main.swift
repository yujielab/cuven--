// 外接影片库整条路走一遍（tests/external.mjs 编、驱动）：找服务器 → 登录 → 取清单 → 打开一部 → 在本机出播放列表。
// App 里交给 AVPlayer 的那个地址，这里交给 ffmpeg / ffprobe；在 Mac 上跑时再交给真的 AVPlayer（player.swift）。
// 一行一个 JSON 命令，一行一个 JSON 回答
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif

setvbuf(stdout, nil, _IOLBF, 0)
#if canImport(CuvenVx) && !canImport(VideoToolbox)
EngineFilm.encoder = { try PlainEncoder($0) }
#endif
#if !canImport(Vision)
// Linux 上没有认字的：说图有多大、是什么语言，测试照这个对。
// 和系统的（Vision）一样堵着等，认一张要一会儿，自己的活儿又要借公用的线程：在那几条线程上几张一起认，就谁也走不下去
EngineCaptions.reader = { p, lang in
    let done = DispatchSemaphore(value: 0)
    Task.detached(priority: Task.currentPriority) {
        try? await Task.sleep(nanoseconds: 40_000_000)
        done.signal()
    }
    done.wait()
    return "\(p.width)x\(p.height) \(lang)"
}
#endif
#if canImport(CuvenVx)
if let make = EngineFilm.encoder { EngineFilm.encoder = { c in WatchedEncoder(try doing.during("开编码器") { try make(c) }) } }
#endif
if let read = EngineCaptions.reader { EngineCaptions.reader = { p, lang in doing.during("认字 \(p.width)x\(p.height) \(lang)") { read(p, lang) } } }
signal(SIGPIPE, SIG_IGN)

struct Bad: Error { var what: String }

/// 假的听写：一阵有声音的算一个词，写着它是第几秒开口的。静下来 0.3 秒才算说完
final class ToneEar: GlossEar, @unchecked Sendable {
    private let lock = NSLock()
    private var words: [GlossWord] = [], open: (start: Double, last: Double)?, told = 0.0

    private func end(_ t: Double) {
        guard let o = open, t - o.last >= 0.3 else { return }
        words.append(GlossWord(text: " 말\(Int((o.start * 10).rounded())).", start: o.start, end: o.last))
        open = nil
    }

    func hear(_ s: GlossSound) async throws {
        lock.withLock {
            // 10 毫秒看一眼响不响
            let n = Int(s.rate / 100)
            for i in stride(from: 0, to: s.samples.count - n, by: n) {
                let t = s.start + Double(i) / s.rate, loud = s.samples[i..<i + n].reduce(0) { $0 + abs($1) } / Float(n) > 0.02
                if loud { open = (open?.start ?? t, t + 0.01) } else { end(t) }
            }
            told = max(told, open?.start ?? s.end)
        }
    }

    func settle(through t: Double) async throws { lock.withLock { end(t + 1); told = max(told, t) } }

    func take() -> (words: [GlossWord], through: Double) { lock.withLock { defer { words = [] }; return (words, told) } }

    func close() {}
}

actor Driver {
    nonisolated let server = LocalServer()
    let device = ExternalDevice(name: "测试机 iPhone", id: "cuven-test-device", version: "9.9")
    var found: ExternalConnect.Found?
    var draft: ExternalConnect.Draft?
    var catalog: ExternalCatalog?
    var open: [String: (reel: ReelService, stream: ExternalStream?)] = [:]
    var count = 0
    var picked: [Int] = []
    private func pick(_ i: Int) { picked.append(i) }

    func client(_ d: ExternalConnect.Draft) -> EmbyClient {
        EmbyClient(kind: d.server.kind, base: d.server.base, transport: d.http, device: device, userId: d.server.userId, token: d.secret.token)
    }

    private func json<T: Encodable>(_ v: T) -> Any {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return (try? JSONSerialization.jsonObject(with: e.encode(v), options: [.fragmentsAllowed])) ?? NSNull()
    }

    /// 一条命令 → 回答（JSON）
    func reply(_ line: String) async -> String {
        guard let c = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return "{\"error\":\"bad json\"}" }
        var out: [String: Any]
        do { out = try await run(c) } catch let e as ExternalError {
            out = ["error": e.code]
            if case .untrusted(let mark) = e { out["mark"] = mark }
        } catch let e as RemuxError { out = ["error": "remux \(e)"] } catch let e as Bad { out = ["error": e.what] } catch { out = ["error": "\(error)"] }
        out["id"] = c["id"]
        return String(decoding: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), as: UTF8.self)
    }

    private func run(_ c: [String: Any]) async throws -> [String: Any] {
        func s(_ k: String) -> String { c[k] as? String ?? "" }
        switch s("op") {
        case "unit":
            let r = Unit.run(), g = Unit.gloss()
            return ["passed": r.passed + g.passed, "wrong": r.wrong + g.wrong]
        case "find":
            let f = try await ExternalConnect.find(ExternalKind(rawValue: s("kind"))!, address: s("address"), trusted: c["trusted"] as? String, device: device)
            found = f
            return ["kind": f.kind.rawValue, "base": f.base, "name": f.name, "serverId": f.serverId ?? "", "version": f.version ?? "", "exposed": f.exposed]
        case "signin":
            guard let found else { throw Bad(what: "find first") }
            let d = try await ExternalConnect.signIn(found, username: s("user"), password: s("password"), device: device)
            draft = d
            return ["id": d.server.id, "base": d.server.base, "username": d.server.username, "userId": d.server.userId ?? "",
                    "token": !(d.secret.token ?? "").isEmpty]
        case "roots":
            guard let draft else { throw Bad(what: "sign in first") }
            return ["roots": json(try await draft.roots(in: c["in"] as? String))]
        case "catalog":
            guard var d = draft else { throw Bad(what: "sign in first") }
            if let r = c["roots"] { d.server.roots = try JSONDecoder().decode([ExternalRoot].self, from: JSONSerialization.data(withJSONObject: r)) }
            var got = ExternalCatalog()
            if d.server.kind.isMediaServer {
                // 媒体服务器不整库读：最新加入的那一批，每部再取全的，剧问有哪几季
                let c = client(d), new = try await c.newest(in: try await c.resolve(d.server.roots), limit: 100)
                for t in try await c.titles((new.movies.map(\.key)) + new.shows.map(\.key)) {
                    if case .movie(let m) = t { got.movies.append(m) }
                    if case .show(var s) = t { s.seasons = try await c.seasons(of: s.key); got.shows.append(s) }
                }
            } else {
                got = try await WebDAVClient(base: d.server.base, transport: d.http).catalog(roots: d.server.roots, previous: nil, progress: nil)
            }
            catalog = got
            return ["catalog": json(got)]
        case "episodes":
            guard let d = draft, let show = catalog?.shows.first(where: { $0.key == s("show") }),
                  let season = show.seasons.first(where: { $0.number == c["season"] as? Int }) else { throw Bad(what: "no such season") }
            return ["episodes": json(try await client(d).episodes(show: show, season: season))]
        case "open":
            guard let d = draft else { throw Bad(what: "sign in first") }
            return try await play(try await original(c, d), files: !d.server.kind.isMediaServer, http: d.http, convert: c["convert"] as? Bool ?? false, transcoding: c["transcoding"] as? Bool ?? false,
                                  online: online(c, duration: nil))
        case "raw":
            // 直接给一个地址：不经过哪台服务器的清单
            let u = s("url")
            let http = ExternalHTTP(base: c["base"] as? String ?? (u.isEmpty ? s("transcode") : u), login: s("user").isEmpty ? nil : (s("user"), s("password")), trusted: nil)
            let headers = c["headers"] as? [String: String] ?? [:]
            var stream = ExternalStream(url: URL(string: u), headers: headers, access: headers, container: (u as NSString).pathExtension)
            stream.transcode = URL(string: s("transcode"))
            stream.duration = c["duration"] as? Double
            if u.isEmpty { stream.url = nil }
            // 直链写在回应里的：作废了换成这一个
            if let n = c["renew"] as? String { stream.renew = { URL(string: n) } }
            for x in c["subtitles"] as? [[String: String]] ?? [] {
                stream.subtitles.append(ExternalStreamSubtitle(url: URL(string: x["url"]!)!, ext: x["ext"]!, lang: x["lang"], name: x["name"]))
            }
            // 字幕音轨那一块：章节、几条音轨、转发 m3u8
            stream.chapters = (c["chapters"] as? [[String: Any]] ?? []).map { ExternalChapter(kind: ExternalChapter.Kind(rawValue: $0["kind"] as? String ?? "chapter")!, start: $0["start"] as! Double, name: $0["name"] as? String) }
            stream.sounds = (c["sounds"] as? [[String: Any]] ?? []).map { ExternalStreamSound(index: $0["index"] as! Int, lang: $0["lang"] as? String, name: $0["name"] as? String, channels: $0["channels"] as? Int) }
            if c["list"] as? Bool == true { stream.container = "hls" }
            if let p = c["pauses"] as? [Double] { SidecarTexts.pauses = p }
            stream.size = (c["size"] as? Int).map(Int64.init)
            return try await play(stream, files: true, http: http, convert: false, transcoding: c["transcoding"] as? Bool ?? false, online: online(c, duration: stream.duration), notes: c["notes"] as? Bool ?? false, gloss: gloss(c), late: (c["gloss"] as? [String: Any])?["late"] as? Double ?? 0)
        case "keep":
            guard let d = draft else { throw Bad(what: "sign in first") }
            var stream = try await original(c, d)
            // 像 Emby 那样，令牌另有一个头
            for (k, v) in c["headers"] as? [String: String] ?? [:] { stream.headers[k] = v; stream.access[k] = v }
            return try await keep(stream, http: d.http, dir: URL(fileURLWithPath: s("dir")), piece: Int64(c["piece"] as? Int ?? 0), limit: c["limit"] as? Int ?? .max)
        case "alike":
            guard let d = draft else { throw Bad(what: "sign in first") }
            return ["different": try await different(try await original(c, d), d.http, URL(fileURLWithPath: s("dir")))]
        case "kept":
            // 和 App 里那台服务器已经移除了的时候一样：手上没有地址，也没有口令
            let dir = URL(fileURLWithPath: s("dir"))
            guard let film = ExternalCopy.load(in: dir), film.isWhole(in: dir) else { throw Bad(what: "not whole") }
            let stream = film.stream(in: dir)
            return try await play(stream, files: stream.item == nil, http: ExternalHTTP(base: "", login: nil, trusted: nil), convert: false, transcoding: c["transcoding"] as? Bool ?? false, online: online(c, duration: nil))
        case "found":
            // 下载完了，找来的中文字幕也存一份
            ExternalCopy.Found(lang: s("lang"), label: s("label")).save(Data(s("text").utf8), in: URL(fileURLWithPath: s("dir")))
            return [:]
        case "warm":
            return ["ready": await online(c, duration: nil)?.warm() ?? false]
        case "report":
            guard let d = draft, let o = open[s("token")], let stream = o.stream else { throw Bad(what: "open first") }
            let e: EmbyClient.PlaybackEvent = s("event") == "started" ? .started : s("event") == "progress" ? .progress : .stopped
            await client(d).report(e, stream: stream, position: c["position"] as? Double ?? 0, paused: c["paused"] as? Bool ?? false)
            return [:]
        case "picked":
            return ["picked": picked]
        case "choose":
            // 换音轨：像 ExternalPlayback.choose 那样，换一份新的转发，字幕接着用
            guard let old = open[s("token")], let r = old.reel as? ExternalRelay else { throw Bad(what: "open first") }
            count += 1
            let next = ExternalRelay(http: ExternalHTTP(base: s("transcode"), login: nil, trusted: nil), master: URL(string: s("transcode"))!, headers: [:], token: "t\(count)", single: true, duration: old.stream?.duration,
                                     chapters: r.marks, sounds: r.voices, sound: EmbyClient.sound(in: URL(string: s("transcode"))), texts: r.lend())
            await r.close()
            server.mount(next, token: "t\(count)")
            open["t\(count)"] = (next, old.stream)
            return ["url": "http://127.0.0.1:\(server.port)/e/t\(count)/master.m3u8"]
        case "drop":
            (open[s("token")]?.reel as? ExternalRelay)?.drop(sound: c["sound"] as? Int ?? 0)
            return [:]
        case "late":
            return ["late": (open[s("token")]?.reel as? ExternalRelay)?.isLate ?? false]
        case "close":
            let t = s("token")
            server.unmount(t)
            if let o = open.removeValue(forKey: t) { await o.reel.close() }
            return ["busy": server.busy]
        case "busy":
            return ["busy": server.busy]
        case "ahead":
            // 往前多读的那一截（ahead.mjs）：换规矩、开始放、不放了、网回来了；回手上有什么
            if let r = c["rules"] as? [String: Double] {
                var x = ExternalAhead.Rules()
                if let v = r["seconds"] { x.seconds = v }
                if let v = r["bytes"] { x.bytes = Int64(v) }
                if let v = r["floor"] { x.floor = Int64(v) }
                if let v = r["empty"] { x.empty = Int64(v) }
                if let v = r["lead"] { x.lead = Int64(v) }
                if let v = r["idle"] { x.idle = v }
                if let v = r["part"] { x.part = Int64(v) }
                ExternalAhead.rules = x
            }
            if let v = c["thrifty"] as? Bool { ExternalAhead.thrifty = v }
            if let v = c["root"] as? String { ExternalAhead.root = URL(fileURLWithPath: v) }
            if let v = c["free"] as? Double { ExternalAhead.free = { Int64(v) } }
            #if canImport(Glibc)
            // 写到这么大就写不进去了：和磁盘满了一样，pwrite 回 -1
            if let v = c["quota"] as? Int { signal(SIGXFSZ, SIG_IGN); var l = rlimit(rlim_cur: rlim_t(v), rlim_max: rlim_t.max); setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &l) }
            #endif
            guard let reel = open[s("token")]?.reel as? ExternalReel else { return [:] }
            if let on = c["on"] as? Bool { reel.follow(on) }
            if c["rest"] as? Bool == true { await reel.rest() }
            if c["wake"] as? Bool == true { reel.ahead.wake() }
            let x = reel.ahead.state
            return ["start": x.start, "end": x.end, "reader": x.reader, "disk": x.disk, "memory": x.memory, "live": x.live, "reserve": reel.ahead.reserve]
        #if canImport(AVFoundation)
        case "screen":
            return await Screening.run(c)
        case "eyes":
            return Eyes.check()
        #endif
        case "signout":
            if let d = draft { if d.server.kind.isMediaServer { await client(d).signOut() }; d.close() }
            draft = nil
            return [:]
        default:
            throw Bad(what: "unknown op")
        }
    }

    /// 在线字幕去哪儿问：测试里装的片库服务
    private func online(_ c: [String: Any], duration: Double?) -> ExternalOnline? {
        guard let o = c["online"] as? [String: Any], let base = o["url"] as? String else { return nil }
        let w = ExternalOnline.Work(isMovie: o["season"] == nil, tmdb: o["tmdb"] as? Int, imdb: o["imdb"] as? String, season: o["season"] as? Int, episode: o["episode"] as? Int)
        let out = ExternalOnline(w, name: o["name"] as? String ?? "", duration: duration ?? o["duration"] as? Double) { path, query, body, seconds in
            var u = URLComponents(string: base + path)!
            u.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
            var r = URLRequest(url: u.url!, timeoutInterval: seconds)
            if let body { (r.httpMethod, r.httpBody) = ("POST", body) }
            guard let (d, h) = try? await URLSession.shared.data(for: r) else { return nil }
            return ((h as! HTTPURLResponse).statusCode, d)
        }
        out.pauses = [0.2, 0.3, 0.5]
        return out
    }

    /// 没有中文字幕的综艺：翻译去问 url 那个假的服务
    private func gloss(_ c: [String: Any]) -> ExternalGloss.Setup? {
        guard let g = c["gloss"] as? [String: Any], let url = (g["url"] as? String).flatMap(URL.init) else { return nil }
        if let r = g["rules"] as? [String: Double] {
            var x = ExternalGloss.Rules()
            (x.calm, x.patience, x.lead, x.most) = (r["calm"] ?? 0.2, r["patience"] ?? 1.5, r["lead"] ?? 240, Int(r["most"] ?? 3))
            x.pauses = [0.05, 0.1, 0.1]
            ExternalGloss.rules = x
        }
        let root = (g["keep"] as? String).map { URL(fileURLWithPath: $0) }
        if let r = g["live"] as? [String: Double] {
            var x = GlossLive.Rules()
            (x.size, x.span, x.nap) = (Int(r["size"] ?? 26), r["span"] ?? 60, r["nap"] ?? 0.1)
            GlossLive.rules = x
        }
        var out = ExternalGloss.Setup(show: .init(tmdb: g["tmdb"] as? Int, spoken: g["spoken"] as? String), ask: { body, seconds in
            var r = URLRequest(url: url, timeoutInterval: seconds)
            (r.httpMethod, r.httpBody) = ("POST", body)
            guard let (d, h) = try? await URLSession.shared.data(for: r) else { return nil }
            return ((h as! HTTPURLResponse).statusCode, d)
        }, early: g["early"] as? Bool ?? true, online: g["online"] as? Bool ?? true) { source in root.map { GlossKeep.open("film-" + source, in: $0) } }
        if let lang = g["ear"] as? String {
            let screen = g["screen"] as? String
            out.ear = .init(lang: lang, open: { ToneEar() }, sight: screen.map { s in { @Sendable d, t in d.isEmpty ? nil : s } })
        }
        return out
    }

    private func original(_ c: [String: Any], _ d: ExternalConnect.Draft) async throws -> ExternalStream {
        let f = try JSONDecoder().decode(ExternalFile.self, from: JSONSerialization.data(withJSONObject: c["file"] ?? [:]))
        return d.server.kind.isMediaServer ? try await client(d).stream(f) : WebDAVClient(base: d.server.base, transport: d.http).stream(f)
    }

    /// 下到本机：地址问 ExternalSource，一截一截照 ExternalCopy.check 收，不收的重新问地址 —— Precache 就是这么做的。
    /// 取的时候用一个普通的会话：和系统的后台会话一样，碰上跳转自己跟过去
    private func keep(_ stream: ExternalStream, http: ExternalHTTP, dir: URL, piece: Int64, limit: Int) async throws -> [String: Any] {
        let fm = FileManager.default, plain = URLSession(configuration: .default)
        var said: [String] = [], got = 0, finds = 0
        while finds < 40 {
            let from = try await ExternalSource.find(stream, http: http, was: ExternalCopy.load(in: dir), piece: piece), film = from.film
            finds += 1
            try fm.createDirectory(at: dir.appendingPathComponent(film.version), withIntermediateDirectories: true)
            guard film.save(in: dir) else { throw Bad(what: "can't save") }
            var good = true
            for p in film.pieces where good && got < limit && !film.has(p, in: dir) {
                let (d, r) = try await plain.data(for: from.request(p.from..<p.to)), h = r as! HTTPURLResponse
                let v = film.check(p, status: h.statusCode, bytes: Int64(d.count)) { h.value(forHTTPHeaderField: $0) }
                good = v == .ok
                if good { try d.write(to: dir.appendingPathComponent(p.rel)); got += 1 } else { said.append("\(h.statusCode) \(v)") }
            }
            guard good else { continue }
            for t in film.subtitles {
                guard let d = await from.text(t.file) else { continue }
                try fm.createDirectory(at: dir.appendingPathComponent(t.file).deletingLastPathComponent(), withIntermediateDirectories: true)
                try d.write(to: dir.appendingPathComponent(t.file))
            }
            return ["version": film.version, "pieces": film.pieces.count, "got": got, "finds": finds, "said": said, "away": from.away, "whole": film.isWhole(in: dir)]
        }
        throw Bad(what: "gave up: \(said)")
    }

    /// 同一份文件，从服务器读和从本机读，哪几处不一样：大小、随便一段、跨几截的、过了文件尾的、顺着读到底
    private func different(_ stream: ExternalStream, _ http: ExternalHTTP, _ dir: URL) async throws -> [String] {
        let film = ExternalCopy.load(in: dir)!
        let there = try await ExternalFileReader.open(http: http, url: stream.url!, headers: stream.headers)
        let here = try await ExternalFileReader.open(http: ExternalHTTP(base: "", login: nil, trusted: nil), url: film.stream(in: dir).url!, headers: [:])
        var out = there.size == here.size ? [] : ["size \(there.size) \(here.size)"]
        func collect(_ f: ExternalFileReader, _ from: Int64, _ to: Int64?) async -> (Data, String) {
            var d = Data()
            do {
                let b = try await f.open(from: from, to: to)
                if ExternalFileReader.contentRange(b.response)?.start != from { return (d, "wrong start") }
                while let c = try await b.next() { d.append(c) }
                return (d, "")
            } catch { return (d, "\(error)") }
        }
        let n = there.size, p = film.piece
        var ranges: [Range<Int64>] = [0..<16, 0..<1, p - 3..<p + 3, p..<p * 2, p * 2 - 1..<p * 2, 10..<p * 3 + 7, n - 9..<n, n - 5..<n + 900, n..<n + 4, 600_000..<600_000, -4..<9]
        for _ in 0..<12 { let a = Int64.random(in: 0..<n); ranges.append(a..<a + Int64.random(in: 1..<2_000_000)) }
        for r in ranges {
            if try await there.read(r) != here.read(r) { out.append("read \(r)") }
            guard r.lowerBound >= 0, !r.isEmpty else { continue }
            let a = await collect(there, r.lowerBound, r.upperBound), b = await collect(here, r.lowerBound, r.upperBound)
            if a != b { out.append("open \(r): \(a.0.count) \(a.1) / \(b.0.count) \(b.1)") }
        }
        let a = await collect(there, 0, nil), b = await collect(here, 0, nil)
        if a != b || Int64(b.0.count) != n { out.append("whole: \(a.0.count) \(a.1) / \(b.0.count) \(b.1)") }
        return out
    }

    /// MP4 的文件头，像 App 那样存着（只在内存里）
    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String: RemuxHead] = [:]
        func get(_ k: String, _ n: Int64) -> RemuxHead? { lock.lock(); defer { lock.unlock() }; return all["\(k) \(n)"] }
        func put(_ k: String, _ x: RemuxHead) { lock.lock(); defer { lock.unlock() }; all["\(k) \(x.size)"] = x }
        func drop(_ k: String, _ n: Int64) { lock.lock(); defer { lock.unlock() }; all["\(k) \(n)"] = nil }
    }
    private let kept = Kept()

    private func play(_ stream: ExternalStream, files: Bool, http: ExternalHTTP, convert: Bool, transcoding: Bool, online: ExternalOnline? = nil, notes: Bool = false, gloss setup: ExternalGloss.Setup? = nil, late: Double = 0) async throws -> [String: Any] {
        // 是不是综艺，和打开影片同时在问：late 秒以后才有回音
        let gloss = setup.map { g in Task { () -> ExternalGloss.Setup? in try? await Task.sleep(nanoseconds: UInt64(late * 1e9)); return g } }
        count += 1
        let token = "t\(count)"
        var out: [String: Any] = ["token": token, "container": stream.container]
        out["transcode"] = await stream.converts()
        out["subtitles"] = stream.subtitles.map { ["ext": $0.ext, "lang": $0.lang ?? "", "name": $0.name ?? "", "forced": $0.forced] as [String: Any] }
        if let d = stream.duration { out["duration"] = d }
        if stream.isList, let list = stream.url {
            let relay = ExternalRelay(http: http, master: list, headers: stream.headers, token: token, single: false, subtitles: await ExternalSubtitles.prepare(stream, files: files, inside: false, http: http),
                                      duration: stream.duration, chapters: stream.chapters, list: true)
            server.mount(relay, token: token)
            open[token] = (relay, stream)
            out["url"] = "http://127.0.0.1:\(server.port)/e/\(token)/master.m3u8"
            out["how"] = "list"
            return out
        }
        if convert || stream.url == nil {
            guard let master = try await stream.master() else { throw ExternalError.unsupported(stream.container) }
            let beside = await ExternalSubtitles.prepare(stream, files: files, inside: true, http: http)
            let relay = ExternalRelay(http: http, master: master, headers: stream.access, token: token, single: true,
                                      subtitles: ExternalSubtitles.add(await online?.lines(nil) ?? [], from: online, to: beside, inside: []), duration: stream.duration,
                                      chapters: stream.chapters, sounds: stream.sounds, sound: EmbyClient.sound(in: master),
                                      gloss: await ExternalGloss.take(gloss, online, duration: stream.duration ?? 0, within: 1))
            relay.onSound { i in Task { await self.pick(i) } }
            relay.patience = 1
            server.mount(relay, token: token)
            open[token] = (relay, stream)
            out["url"] = "http://127.0.0.1:\(server.port)/e/\(token)/master.m3u8"
            out["how"] = "server"
            return out
        }
        let kept = kept, name = stream.url?.path ?? ""
        let film = try await ExternalFilm.open("x", stream, files: files, http: http, transcoding: transcoding && RemuxAudio.isAvailable, online: online, gloss: gloss,
                                               heads: notes ? RemuxHeads(find: { kept.get(name, $0) }, save: { kept.put(name, $0) }) : nil, changed: { kept.drop(name, $0) }) {
            try await RemuxIndex.build(from: $0)
        } decodes: { _, _ in }
        let reel = film.reel
        if case .engine = reel.film { out["engine"] = true }
        switch reel.film {
        case .remux, .engine:
            guard let index = reel.film.index else { break }
            out["index"] = ["duration": index.duration, "segments": index.segmentCount, "video": index.video.codecs, "range": index.video.range,
                            "audio": index.audio.map { ["codec": $0.codec, "mode": $0.mode.rawValue, "lang": $0.lang] },
                            "subs": index.subs.map { ["lang": $0.lang, "name": $0.name, "cues": $0.hasCues] as [String: Any] }] as [String: Any]
        case .file(let mp4):
            out["virtualSize"] = mp4.virtualSize
        }
        out["url"] = "http://127.0.0.1:\(server.port)/e/\(token)/\(film.entry)"
        out["how"] = film.isHLS ? "remux" : "file"
        server.mount(reel, token: token)
        open[token] = (reel, stream)
        return out
    }
}

#if canImport(Glibc)
DigestAuth.hasher = digestOnLinux
#endif
let driver = Driver()
driver.server.start()

/// 命令各自独立跑：一条在等服务器时，别的照样答。问手上有什么的就在这条线程上答：公用的线程全堵死了也问得出来
Thread.detachNewThread {
    while let line = readLine() {
        if let c = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], c["op"] as? String == "state" {
            let out: [String: Any] = ["id": c["id"] ?? 0, "doing": doing.list, "asks": driver.server.asks]
            print(String(decoding: try! JSONSerialization.data(withJSONObject: out), as: UTF8.self))
        } else {
            Task { print(await driver.reply(line)) }
        }
    }
    exit(0)
}
#if canImport(AVFoundation)
RunLoop.main.run()
#else
dispatchMain()
#endif
