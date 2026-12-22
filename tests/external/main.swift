// 外接影片库整条路在 Linux 上走一遍（tests/external.mjs 编、驱动）：找服务器 → 登录 → 取清单 → 打开一部 → 在本机出播放列表。
// App 里交给 AVPlayer 的那个地址，这里交给 ffmpeg / ffprobe。一行一个 JSON 命令，一行一个 JSON 回答
import Foundation
import FoundationNetworking
import Glibc

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

/// 一个最小的本机 HTTP 服务器：App 里是 PrecacheServer（NWListener），请求收下以后一样交给 ReelService
final class LocalServer: @unchecked Sendable {
    private let lock = NSLock()
    private var reels: [String: ReelService] = [:]
    private(set) var port: UInt16 = 0
    /// 正在答的连接数：播放器走了以后应该回到 0
    private var live = 0
    var busy: Int { lock.lock(); defer { lock.unlock() }; return live }

    func start() {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { s in
                guard bind(fd, s, n) == 0, listen(fd, 64) == 0, getsockname(fd, s, &n) == 0 else { fatalError("listen") }
            }
        }
        port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { continue }
                Thread.detachNewThread { self.handle(c) }
            }
        }
    }

    func mount(_ r: ReelService, token: String) { lock.lock(); reels[token] = r; lock.unlock() }
    func unmount(_ token: String) { lock.lock(); reels[token] = nil; lock.unlock() }

    private func handle(_ c: Int32) {
        var head = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil, head.count < 32 << 10 {
            let n = recv(c, &buf, buf.count, 0)
            guard n > 0 else { Glibc.close(c); return }
            head.append(contentsOf: buf[0..<n])
        }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        var range: String?
        for l in lines.dropFirst() where l.lowercased().hasPrefix("range:") { range = l.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        let target = first.count > 1 ? String(first[1]) : "/", cut = target.firstIndex(of: "?")
        let path = String(target[..<(cut ?? target.endIndex)]), query = cut.map { String(target[target.index(after: $0)...]) }
        let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
        lock.lock()
        let reel = parts.count == 3 && parts[0] == "e" ? reels[parts[1]] : nil
        live += 1
        lock.unlock()
        let reply = SocketReply(c, headOnly: first.first == "HEAD", range: range) { [self] in lock.lock(); live -= 1; lock.unlock() }
        guard let reel else {
            Task { try? await reply.begin(404, type: "text/plain", length: 0, extra: ""); await reply.finish() }
            return
        }
        let t = Task.detached { await reel.respond(parts[2], query: query, reply) }
        reply.watch(t)
    }
}

final class SocketReply: ReelReply, @unchecked Sendable {
    let headOnly: Bool
    let range: String?
    private let c: Int32
    private let q = DispatchQueue(label: "reply")
    private let lock = NSLock()
    private var gone = false
    private var chunked = false
    private let done: () -> Void

    init(_ c: Int32, headOnly: Bool, range: String?, done: @escaping () -> Void) {
        self.c = c; self.headOnly = headOnly; self.range = range; self.done = done
    }

    private func drop() {
        lock.lock()
        let was = gone
        gone = true
        lock.unlock()
        guard !was else { return }
        shutdown(c, Int32(SHUT_RDWR))
        q.async { [self] in Glibc.close(c); done() }
    }

    /// 播放器那头断了：正在读的也停
    func watch(_ t: Task<Void, Never>) {
        Thread.detachNewThread { [self] in
            var b = [UInt8](repeating: 0, count: 64)
            while true {
                let n = recv(c, &b, b.count, 0)
                if n <= 0 { t.cancel(); drop(); return }
            }
        }
    }

    private func send(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            q.async { [self] in
                lock.lock(); let dead = gone; lock.unlock()
                guard !dead else { return k.resume(throwing: ReelGone()) }
                let ok = d.withUnsafeBytes { p -> Bool in
                    var at = 0
                    while at < p.count {
                        let n = Glibc.send(c, p.baseAddress! + at, p.count - at, Int32(MSG_NOSIGNAL))
                        if n <= 0 { return false }
                        at += n
                    }
                    return true
                }
                if ok { k.resume() } else { k.resume(throwing: ReelGone()) }
            }
        }
    }

    func begin(_ code: Int, type: String, length: Int64?, extra: String) async throws {
        var h = "HTTP/1.1 \(code) X\r\n"
        if !type.isEmpty { h += "Content-Type: \(type)\r\n" }
        if let length { h += "Content-Length: \(length)\r\n" } else { h += "Transfer-Encoding: chunked\r\n"; chunked = true }
        h += "Connection: close\r\n\(extra)\r\n"
        try await send(Data(h.utf8))
    }

    func write(_ data: Data) async throws {
        guard !headOnly, !data.isEmpty else { return }
        guard chunked else { return try await send(data) }
        var d = Data((String(data.count, radix: 16) + "\r\n").utf8)
        d.append(data)
        d.append(Data("\r\n".utf8))
        try await send(d)
    }

    func finish() async {
        if chunked, !headOnly { try? await send(Data("0\r\n\r\n".utf8)) }
        q.async { [self] in drop() }
    }

    func abort() { drop() }
}

/// Linux 上没有 CryptoKit：Digest 要的两种摘要叫系统的命令算
func digestOnLinux(_ algorithm: String, _ s: String) -> String {
    let p = Process(), i = Pipe(), o = Pipe()
    p.executableURL = URL(fileURLWithPath: algorithm.hasPrefix("SHA-256") ? "/usr/bin/sha256sum" : "/usr/bin/md5sum")
    p.standardInput = i
    p.standardOutput = o
    try! p.run()
    i.fileHandleForWriting.write(Data(s.utf8))
    try! i.fileHandleForWriting.close()
    let d = o.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: d, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
}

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
            var stream = ExternalStream(url: URL(string: u), headers: c["headers"] as? [String: String] ?? [:], container: (u as NSString).pathExtension)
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
            let relay = ExternalRelay(http: http, master: master, headers: stream.headers, token: token, single: true,
                                      subtitles: await ExternalSubtitles.prepare(stream, files: files, inside: true, http: http), duration: stream.duration)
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
        switch reel.film {
        case .remux(let index):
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

DigestAuth.hasher = digestOnLinux
let driver = Driver()
driver.server.start()

/// 命令各自独立跑：一条在等服务器时，别的照样答
Thread.detachNewThread {
    while let line = readLine() { Task { print(await driver.reply(line)) } }
    exit(0)
}
dispatchMain()
