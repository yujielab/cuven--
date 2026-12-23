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
// Linux 上没有认字的：说图有多大、是什么语言，测试照这个对
EngineCaptions.reader = { "\($0.width)x\($0.height) \($1)" }
#endif
signal(SIGPIPE, SIG_IGN)

struct Bad: Error { var what: String }

actor Driver {
    nonisolated let server = LocalServer()
    let device = ExternalDevice(name: "测试机 iPhone", id: "cuven-test-device", version: "9.9")
    var found: ExternalConnect.Found?
    var draft: ExternalConnect.Draft?
    var catalog: ExternalCatalog?
    var open: [String: (reel: ReelService, stream: ExternalStream?)] = [:]
    var count = 0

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
            let got = d.server.kind.isMediaServer
                ? try await client(d).catalog(roots: d.server.roots, previous: nil, progress: nil)
                : try await WebDAVClient(base: d.server.base, transport: d.http).catalog(roots: d.server.roots, previous: nil, progress: nil)
            catalog = got
            return ["catalog": json(got)]
        case "episodes":
            guard let d = draft, let show = catalog?.shows.first(where: { $0.key == s("show") }),
                  let season = show.seasons.first(where: { $0.number == c["season"] as? Int }) else { throw Bad(what: "no such season") }
            return ["episodes": json(try await client(d).episodes(show: show, season: season))]
        case "open":
            guard let d = draft else { throw Bad(what: "sign in first") }
            let f = try JSONDecoder().decode(ExternalFile.self, from: JSONSerialization.data(withJSONObject: c["file"] ?? [:]))
            let stream = d.server.kind.isMediaServer ? try await client(d).stream(f) : WebDAVClient(base: d.server.base, transport: d.http).stream(f)
            return try await play(stream, files: !d.server.kind.isMediaServer, http: d.http, convert: c["convert"] as? Bool ?? false, transcoding: c["transcoding"] as? Bool ?? false)
        case "raw":
            // 直接给一个地址：不经过哪台服务器的清单
            let u = s("url")
            let http = ExternalHTTP(base: u.isEmpty ? s("transcode") : u, login: s("user").isEmpty ? nil : (s("user"), s("password")), trusted: nil)
            let headers = c["headers"] as? [String: String] ?? [:]
            var stream = ExternalStream(url: URL(string: u), headers: headers, access: headers, container: (u as NSString).pathExtension)
            stream.transcode = URL(string: s("transcode"))
            stream.duration = c["duration"] as? Double
            if u.isEmpty { stream.url = nil }
            for x in c["subtitles"] as? [[String: String]] ?? [] {
                stream.subtitles.append(ExternalStreamSubtitle(url: URL(string: x["url"]!)!, ext: x["ext"]!, lang: x["lang"], name: x["name"]))
            }
            return try await play(stream, files: true, http: http, convert: false, transcoding: c["transcoding"] as? Bool ?? false)
        case "report":
            guard let d = draft, let o = open[s("token")], let stream = o.stream else { throw Bad(what: "open first") }
            let e: EmbyClient.PlaybackEvent = s("event") == "started" ? .started : s("event") == "progress" ? .progress : .stopped
            await client(d).report(e, stream: stream, position: c["position"] as? Double ?? 0, paused: c["paused"] as? Bool ?? false)
            return [:]
        case "close":
            let t = s("token")
            server.unmount(t)
            if let o = open.removeValue(forKey: t) { await o.reel.close() }
            return ["busy": server.busy]
        case "busy":
            return ["busy": server.busy]
        #if canImport(AVFoundation)
        case "screen":
            return await Screening.run(c)
        #endif
        case "signout":
            if let d = draft { if d.server.kind.isMediaServer { await client(d).signOut() }; d.close() }
            draft = nil
            return [:]
        default:
            throw Bad(what: "unknown op")
        }
    }

    private func play(_ stream: ExternalStream, files: Bool, http: ExternalHTTP, convert: Bool, transcoding: Bool) async throws -> [String: Any] {
        count += 1
        let token = "t\(count)"
        var out: [String: Any] = ["token": token, "container": stream.container]
        out["transcode"] = stream.transcode != nil
        out["subtitles"] = stream.subtitles.map { ["ext": $0.ext, "lang": $0.lang ?? "", "name": $0.name ?? "", "forced": $0.forced] as [String: Any] }
        if let d = stream.duration { out["duration"] = d }
        if convert || stream.url == nil {
            guard let master = stream.transcode else { throw ExternalError.unsupported(stream.container) }
            let relay = ExternalRelay(http: http, master: master, headers: stream.access, token: token, single: true,
                                      subtitles: await ExternalSubtitles.prepare(stream, files: files, inside: true, http: http), duration: stream.duration)
            relay.patience = 1
            server.mount(relay, token: token)
            open[token] = (relay, stream)
            out["url"] = "http://127.0.0.1:\(server.port)/e/\(token)/master.m3u8"
            out["how"] = "server"
            return out
        }
        let film = try await ExternalFilm.open("x", stream, files: files, http: http, transcoding: transcoding && RemuxAudio.isAvailable) {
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

/// 命令各自独立跑：一条在等服务器时，别的照样答
Thread.detachNewThread {
    while let line = readLine() { Task { print(await driver.reply(line)) } }
    exit(0)
}
#if canImport(AVFoundation)
RunLoop.main.run()
#else
dispatchMain()
#endif
