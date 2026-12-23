// 「文件」里的文件夹当片库（tests/folder.mjs 编、驱动）：选取 → 收清单 → 打开一部 → 在本机出播放列表，和同一份东西放在 WebDAV 上比。
// 一行一个 JSON 命令，一行一个 JSON 回答
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

struct Bad: Error { var what: String }

/// 系统那一头的替身：书签是「编号」，真正在哪儿记在表里——硬盘拔了、改了名、换了地方挂，都能装出来
final class FakeGate: FolderGate, @unchecked Sendable {
    private let lock = NSLock()
    private var places: [String: URL] = [:]
    private var seeds: [String: String] = [:]
    private var count = 0
    private(set) var entered = 0, left = 0, resolved = 0, fetched: [String] = []
    /// 拔了；书签旧了；书签坏了；一碰就这么多秒不回来
    var unplugged = false, stale = false, broken = false, hang = 0.0
    /// 内容还在网上的（路径结尾）；叫了去下以后几秒到
    var away: Set<String> = []
    var arrives = 0.3
    var fails = false

    private func sync<T>(_ f: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try f() }

    func resolve(_ mark: Data) throws -> (url: URL, stale: Bool) {
        let k = String(decoding: mark, as: UTF8.self)
        return try sync {
            resolved += 1
            if broken { throw NSError(domain: NSCocoaErrorDomain, code: 259) }
            guard !unplugged, let u = places[k] else { throw NSError(domain: NSCocoaErrorDomain, code: 4) }
            return (u, stale)
        }
    }
    func bookmark(_ url: URL) throws -> Data { try sync { if unplugged { throw NSError(domain: NSCocoaErrorDomain, code: 260) }; count += 1; places["mark-\(count)"] = url; stale = false; return Data("mark-\(count)".utf8) } }
    func enter(_ url: URL) -> Bool { sync { entered += 1; return true } }
    func leave(_ url: URL) { sync { left += 1 } }
    func seed(_ url: URL) -> String { sync { seeds[url.path] } ?? url.path }
    func name(_ url: URL) -> String { url.lastPathComponent }
    func isAway(_ url: URL) -> Bool {
        let (h, a) = sync { (hang, away.contains { url.path.hasSuffix($0) }) }
        if h > 0 { Thread.sleep(forTimeInterval: h) }
        return a
    }
    func fetch(_ url: URL) throws {
        sync { fetched.append(url.lastPathComponent) }
        if fails { return }
        let gone = arrives
        Task { try? await Task.sleep(nanoseconds: UInt64(gone * 1e9)); self.sync { self.away = self.away.filter { !url.path.hasSuffix($0) } } }
    }
    func isFailed(_ url: URL) -> Bool { fails }

    /// 改了名、换了地方挂
    func move(_ from: String, _ to: String, seed: String?) { sync { for (k, u) in places where u.path == from { places[k] = URL(fileURLWithPath: to) }; if let seed { seeds[to] = seed } } }
    var busy: Int { sync { entered - left } }
}

actor Driver {
    nonisolated let server = LocalServer(), gate = FakeGate()
    let device = ExternalDevice(name: "测试机", id: "cuven-test-device", version: "9.9")
    var draft: [String: ExternalConnect.Draft] = [:]
    var catalog: [String: ExternalCatalog] = [:]
    var open: [String: ReelService] = [:]
    var renewed: [String] = []
    var count = 0
    var job: Task<ExternalCatalog, Error>?

    private func json<T: Encodable>(_ v: T) -> Any { (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(v), options: [.fragmentsAllowed])) ?? NSNull() }
    private func note(_ s: String) { renewed.append(s) }

    func reply(_ line: String) async -> String {
        guard let c = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return "{\"error\":\"bad json\"}" }
        let t0 = Date()
        var out: [String: Any]
        do { out = try await run(c) } catch let e as ExternalError { out = ["error": e.code, "says": e.message, "playing": e.playbackMessage, "brief": e.brief] }
        catch let e as Bad { out = ["error": e.what] } catch { out = ["error": "\(error)"] }
        (out["id"], out["took"]) = (c["id"], Date().timeIntervalSince(t0))
        return String(decoding: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), as: UTF8.self)
    }

    private func run(_ c: [String: Any]) async throws -> [String: Any] {
        func s(_ k: String) -> String { c[k] as? String ?? "" }
        let who = c["who"] as? String ?? "folder"
        func mine() throws -> ExternalConnect.Draft { if let d = draft[who] { return d } else { throw Bad(what: "pick first") } }
        func client() throws -> WebDAVClient { let d = try mine(); return WebDAVClient(base: d.server.base, transport: d.http) }
        switch s("op") {
        case "pick":
            // 加过的几个：看它认不认得出同一个
            let known = draft.values.filter { $0.server.kind == .folder }.map { (server: $0.server, bookmark: $0.secret.bookmark!) }
            var d = try await ExternalConnect.folder(URL(fileURLWithPath: s("dir")), gate: gate, known: known, device: device)
            d.http.disk?.close()
            d.http.disk = FolderDisk(d.secret.bookmark, gate: gate) { old, new in Task { await self.note("\(String(decoding: old, as: UTF8.self)) \(String(decoding: new, as: UTF8.self))") } }
            if let n = c["name"] as? String { d.server.name = n }
            draft[who] = d
            return ["server": json(d.server), "id8": d.server.id, "kind": d.server.kind.rawValue]
        case "dav":
            let f = try await ExternalConnect.find(.webdav, address: s("address"), device: device)
            draft[who] = try await ExternalConnect.signIn(f, username: s("user"), password: s("password"), device: device)
            return [:]
        case "roots": return ["roots": json(try await mine().roots(in: c["in"] as? String))]
        case "check": try await client().check(); return [:]
        case "catalog":
            var roots: [ExternalRoot] = []
            if let r = c["roots"] { roots = try JSONDecoder().decode([ExternalRoot].self, from: JSONSerialization.data(withJSONObject: r)) }
            let got = try await client().catalog(roots: roots, previous: c["fresh"] as? Bool == true ? nil : catalog[who], progress: nil), same = catalog[who] == got
            catalog[who] = got
            return ["catalog": json(got), "same": same]
        case "start":
            // 收着的时候别的事照做
            let x = try client(), old = catalog[who]
            job = Task { try await x.catalog(roots: [], previous: old, progress: nil) }
            return [:]
        case "stop": job?.cancel(); return [:]
        case "end":
            guard let job else { throw Bad(what: "start first") }
            let got = try await job.value
            catalog[who] = got
            return ["catalog": json(got)]
        case "read":
            let f = try JSONDecoder().decode(ExternalFile.self, from: JSONSerialization.data(withJSONObject: c["file"]!)), d = try mine()
            let r = try await ExternalFileReader.open(http: d.http, url: try client().stream(f).url!, headers: [:])
            var ends: [String] = []
            for x in c["ranges"] as? [[Int]] ?? [] {
                var got = Data()
                if x.count == 3 { let b = try await r.open(from: Int64(x[0]), to: Int64(x[1])); while let p = try await b.next() { got.append(p) } } else { got = try await r.read(Int64(x[0])..<Int64(x[1])) }
                ends.append(ExternalPath.hash(got.base64EncodedString()))
            }
            return ["size": Int(r.size), "hash": ends, "print": try await r.fingerprint() ?? ""]
        case "text":
            let d = try mine(), f = try JSONDecoder().decode(ExternalFile.self, from: JSONSerialization.data(withJSONObject: c["file"]!))
            guard let t = try client().stream(f).subtitles.first else { throw Bad(what: "no subtitle") }
            let (data, r) = try await d.http.send(URLRequest(url: t.url), limit: 1 << 20)
            return ["code": r.statusCode, "text": String(decoding: data, as: UTF8.self), "lang": t.lang ?? "", "ext": t.ext]
        case "open":
            let f = try JSONDecoder().decode(ExternalFile.self, from: JSONSerialization.data(withJSONObject: c["file"]!)), d = try mine(), stream = try client().stream(f)
            let film = try await ExternalFilm.open("x", stream, files: true, http: d.http, transcoding: false) { try await RemuxIndex.build(from: $0) } decodes: { _, _ in }
            count += 1
            let t = "t\(count)"
            server.mount(film.reel, token: t)
            open[t] = film.reel
            return ["url": "http://127.0.0.1:\(server.port)/e/\(t)/\(film.entry)", "token": t, "hls": film.isHLS]
        case "close":
            server.unmount(s("token"))
            if let r = open.removeValue(forKey: s("token")) { await r.close() }
            return [:]
        case "away":
            let d = try mine(), f = try JSONDecoder().decode(ExternalFile.self, from: JSONSerialization.data(withJSONObject: c["file"]!)), u = try client().stream(f).url!
            guard let disk = d.http.disk else { throw Bad(what: "not a folder") }
            let was = try await disk.isHere(u)
            if c["fetch"] as? Bool == true { try await disk.fetch(u) }
            return ["here": was, "failed": try await disk.isFailed(u)]
        case "gate":
            if let v = c["unplugged"] as? Bool { gate.unplugged = v }
            if let v = c["stale"] as? Bool { gate.stale = v }
            if let v = c["broken"] as? Bool { gate.broken = v }
            if let v = c["hang"] as? Double { gate.hang = v }
            if let v = c["away"] as? [String] { gate.away = Set(v) }
            if let v = c["fails"] as? Bool { gate.fails = v }
            if let v = c["move"] as? [String] { gate.move(v[0], v[1], seed: v.count > 2 ? v[2] : nil) }
            return ["busy": gate.busy, "entered": gate.entered, "resolved": gate.resolved, "fetched": gate.fetched, "renewed": renewed]
        case "drop":
            draft[who]?.close()
            if c["forget"] as? Bool == true { draft[who] = nil; catalog[who] = nil }
            return [:]
        default: throw Bad(what: "unknown op")
        }
    }
}

let driver = Driver()
driver.server.start()
let out = NSLock()
while let line = readLine() {
    Task.detached {
        let r = await driver.reply(line)
        out.withLock { print(r) }
    }
}
