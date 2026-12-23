// 连真的服务器：tests/emby.mjs 一行一条命令（JSON）送进来，这里拿 EmbyClient 去做，结果一行一条送回去
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 只有 URLSession 的那一层；顺带记下发了什么、各回了多少字节（令牌都在请求头里，不记）
final class Wire: ExternalTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [[String: Any]] = []
    /// 录下来当离线测试的样本：请求 → 回应
    private var tape: [[String: Any]] = []
    let session: URLSession

    init() {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        session = URLSession(configuration: c)
    }

    func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        do {
            let t0 = Date()
            let (d, r) = try await session.data(for: request)
            guard let h = r as? HTTPURLResponse, d.count <= limit else { throw ExternalError.badResponse }
            let u = request.url!, q = u.path + (u.query.map { "?" + $0 } ?? "")
            let asked = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            keep(["method": request.httpMethod ?? "", "url": q, "status": h.statusCode, "bytes": d.count, "ms": Int(Date().timeIntervalSince(t0) * 1000)],
                 ["method": request.httpMethod ?? "", "url": q, "status": h.statusCode, "converted": asked?["EnableTranscoding"] as? Bool ?? false, "body": String(decoding: d, as: UTF8.self)])
            return (d, h)
        } catch let e as ExternalError { throw e } catch { throw ExternalError.unreachable }
    }

    private func keep(_ a: [String: Any], _ b: [String: Any]) { lock.lock(); log.append(a); tape.append(b); lock.unlock() }
    func take() -> ([[String: Any]], [[String: Any]]) { lock.lock(); defer { log = []; tape = []; lock.unlock() }; return (log, tape) }
}

enum Live {
    static func run() async {
        let wire = Wire()
        var clients: [String: EmbyClient] = [:], catalogs: [String: ExternalCatalog] = [:], streams: [String: ExternalStream] = [:]
        while let line = readLine() {
            guard let c = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            func s(_ k: String) -> String { c[k] as? String ?? "" }
            let who = s("as"), kind = ExternalKind(rawValue: s("kind")) ?? .emby
            let device = ExternalDevice(name: "小明的 iPhone", id: s("device").isEmpty ? "cuven-test" : s("device"), version: "1.0")
            var out: [String: Any] = [:]
            do {
                switch s("do") {
                case "identify":
                    let i = try await EmbyClient.identify(s("base"), kind: kind, transport: wire, device: device)
                    out["value"] = ["kind": i.kind.rawValue, "base": i.base, "name": i.name, "id": i.serverId, "version": i.version]
                case "signin":
                    let e = EmbyClient(kind: kind, base: s("base"), transport: wire, device: device)
                    let r = try await e.signIn(username: s("user"), password: s("pass"))
                    clients[who] = EmbyClient(kind: kind, base: s("base"), transport: wire, device: device, userId: r.userId, token: r.token)
                    out["value"] = ["user": r.userId, "headers": clients[who]!.headers]
                case "forge":
                    // 拿着作废的令牌
                    clients[who]?.token = s("token")
                case "libraries":
                    out["value"] = try json(try await need(clients[who]).libraries())
                case "catalog":
                    let roots: [ExternalRoot] = try value(c["roots"]) ?? [], steps = Steps()
                    let before = c["again"] as? Bool == true ? catalogs[who + s("name")] : nil
                    let t0 = Date()
                    let r = try await need(clients[who]).catalog(roots: roots, previous: before) { steps.add($0) }
                    catalogs[who + s("name")] = r
                    out["same"] = before.map { $0 == r } ?? false
                    out["value"] = try json(r)
                    out["progress"] = steps.all
                    out["ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                case "episodes":
                    guard let show: ExternalShow = try value(c["show"]), let season: ExternalSeason = try value(c["season"]) else { throw ExternalError.notFound }
                    out["value"] = try json(try await need(clients[who]).episodes(show: show, season: season))
                case "stream":
                    guard let f: ExternalFile = try value(c["file"]) else { throw ExternalError.notFound }
                    let t = try await need(clients[who]).stream(f)
                    streams[s("name")] = t
                    out["value"] = ["url": t.url?.absoluteString ?? NSNull(), "headers": t.headers, "container": t.container, "size": t.size ?? NSNull(),
                                    "transcode": t.transcode?.absoluteString ?? NSNull(), "session": t.playSession ?? NSNull(), "item": t.item ?? NSNull(),
                                    "source": t.source ?? NSNull(), "duration": t.duration ?? NSNull(),
                                    "subtitles": t.subtitles.map { ["url": $0.url.absoluteString, "ext": $0.ext, "lang": $0.lang ?? NSNull(), "name": $0.name ?? NSNull(),
                                                                    "forced": $0.forced, "default": $0.isDefault, "embedded": $0.isEmbedded] as [String: Any] }] as [String: Any]
                case "report":
                    guard var t = streams[s("name")] else { throw ExternalError.notFound }
                    if c["converted"] as? Bool == true { t.url = nil }
                    let e: EmbyClient.PlaybackEvent = s("event") == "started" ? .started : s("event") == "progress" ? .progress : .stopped
                    await (try need(clients[who])).report(e, stream: t, position: (c["at"] as? NSNumber)?.doubleValue ?? 0, paused: c["paused"] as? Bool ?? false)
                case "trim":
                    out["value"] = EmbyClient.trimmed(s("list"))
                case "mend":
                    // 和转发的那一头一样：列表 → init → 按给的次序一段一段要。每一段连同 init 落成文件，给 ffprobe 看
                    let t = streams[s("name")], f = EmbyFragments()
                    guard let list = URL(string: s("list")), let map = URL(string: s("map")), let order = c["order"] as? [Int] else { throw ExternalError.notFound }
                    let parts = f.list(s("text"), at: list).split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.compactMap { URL(string: String($0), relativeTo: list)?.absoluteURL }
                    // 跳的那一下，Emby 的 ffmpeg 要是刚好写完退出，这一次请求就永远没有回应；再要一次就有
                    let fetch: EmbyFragments.Fetch = { u in
                        var r = URLRequest(url: u, timeoutInterval: 20)
                        for (k, v) in t?.headers ?? [:] { r.setValue(v, forHTTPHeaderField: k) }
                        for _ in 0..<2 { if let (d, h) = try? await wire.send(r, limit: 64 << 20), h.statusCode == 200 { return d } }
                        let (d, h) = try await wire.send(r, limit: 64 << 20)
                        guard h.statusCode == 200 else { throw ExternalError.server(h.statusCode) }
                        return d
                    }
                    func take(_ u: URL) async throws -> Data {
                        await f.turn(u)
                        defer { f.done(u) }
                        let d = try await fetch(u)
                        guard let x = f.filter(u, fetch: fetch) else { return d }
                        var out = Data()
                        for i in stride(from: 0, to: d.count, by: 50_000) { out += await x.feed(d[(d.startIndex + i)..<(d.startIndex + min(d.count, i + 50_000))]) }
                        return out + x.finish()
                    }
                    let head = try await take(map)
                    for (k, i) in order.enumerated() where parts.indices.contains(i) { try (head + (await take(parts[i]))).write(to: URL(fileURLWithPath: s("dir") + "/mend\(k).mp4")) }
                default: break
                }
            } catch let e as ExternalError { out["error"] = e.code } catch { out["error"] = "other: \(error)" }
            let (log, tape) = wire.take()
            out["requests"] = log
            if c["tape"] as? Bool == true { out["tape"] = tape }
            print(String(decoding: try! JSONSerialization.data(withJSONObject: out, options: [.withoutEscapingSlashes]), as: UTF8.self))
            fflush(stdout)
        }
    }

    private static func need(_ c: EmbyClient?) throws -> EmbyClient { if let c { return c } else { throw ExternalError.signIn } }
    private static func json<T: Encodable>(_ v: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(v), options: .fragmentsAllowed) }
    private static func value<T: Decodable>(_ v: Any?) throws -> T? { try v.map { try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: $0)) } }

    final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Double] = []
        func add(_ v: Double) { lock.lock(); list.append(v); lock.unlock() }
        var all: [Double] { lock.lock(); defer { lock.unlock() }; return list }
    }
}
