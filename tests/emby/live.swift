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
            let u = request.url!
            // 取流那一问的网址里带着令牌：不记
            let q = u.path + (u.path.hasSuffix("/PlaybackInfo") ? "" : u.query.map { "?" + $0 } ?? "")
            let asked = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            keep(["method": request.httpMethod ?? "", "url": q, "status": h.statusCode, "bytes": d.count, "ms": Int(Date().timeIntervalSince(t0) * 1000)],
                 ["method": request.httpMethod ?? "", "url": q, "status": h.statusCode, "converted": asked?["EnableDirectPlay"] as? Bool == false, "body": String(decoding: d, as: UTF8.self)])
            return (d, h)
        } catch let e as ExternalError { throw e } catch { throw ExternalError.unreachable }
    }

    private func keep(_ a: [String: Any], _ b: [String: Any]) { lock.lock(); log.append(a); tape.append(b); lock.unlock() }
    func take() -> ([[String: Any]], [[String: Any]]) { lock.lock(); defer { log = []; tape = []; lock.unlock() }; return (log, tape) }
}

enum Live {
    static func run() async {
        let wire = Wire()
        var clients: [String: EmbyClient] = [:], streams: [String: ExternalStream] = [:]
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
                case "policy":
                    clients[who]?.policy = ExternalPolicy(converts: c["converts"] as? Bool)
                case "forge":
                    // 拿着作废的令牌
                    clients[who]?.token = s("token")
                case "libraries":
                    out["value"] = try json(try await need(clients[who]).libraries())
                case "resolve":
                    out["value"] = try json(try await need(clients[who]).resolve(try value(c["roots"]) ?? []))
                case "newest":
                    let r = try await need(clients[who]).newest(in: try value(c["roots"]) ?? [], limit: c["limit"] as? Int ?? EmbyClient.pageSize)
                    out["value"] = ["movies": try json(r.movies), "shows": try json(r.shows)]
                case "page":
                    // 按年份、类型的，或者按一种次序的
                    let e = try need(clients[who]), root: ExternalRoot? = try value(c["root"]), at = c["at"] as? Int ?? 0, limit = c["limit"] as? Int ?? EmbyClient.pageSize
                    let years = c["years"] as? [Int], genres = c["genres"] as? [String], p: ExternalPage
                    if years != nil || genres != nil {
                        p = try await e.page(in: root, years: years ?? [], genres: genres ?? [], movies: c["movies"] as? Bool ?? true, shows: c["shows"] as? Bool ?? true, at: at, limit: limit)
                    } else { p = try await e.page(in: root, sort: ExternalSort(rawValue: s("sort")) ?? .added, reversed: c["reversed"] as? Bool ?? false, at: at, limit: limit) }
                    out["value"] = try p.titles.map(flat)
                    out["next"] = p.next ?? NSNull()
                case "search":
                    // typed：人在搜索框里打的一句话，像 App 那样拆开去问、再认一遍
                    let q = TitleText.Query(s("text")), typed = c["typed"] as? Bool == true
                    let l = try await need(clients[who]).search(typed ? q.text : s("text"), in: try value(c["roots"]) ?? [])
                    out["value"] = try l.filter { !typed || TitleText.score(q, TitleText.Names([$0.title, $0.original]), year: $0.year) > 0 }.map(flat)
                case "matching":
                    let l = (c["wanted"] as? [[String: Any]] ?? []).map { ExternalWanted(isMovie: $0["movie"] as? Bool ?? true, tmdb: $0["tmdb"] as? Int, names: $0["names"] as? [String] ?? [], year: $0["year"] as? Int) }
                    out["value"] = try await need(clients[who]).matching(l, in: try value(c["roots"]) ?? [], full: c["full"] as? Bool ?? false).map(flat)
                case "titles":
                    out["value"] = try await need(clients[who]).titles(c["ids"] as? [String] ?? [], brief: c["brief"] as? Bool ?? false).map(flat)
                case "seasons":
                    out["value"] = try json(try await need(clients[who]).seasons(of: s("show")))
                case "keep":
                    // 依次点开的几部放进清单：同一部片的几个版本是一条，头一次的编号不变
                    var k = ExternalCatalog()
                    for t in c["titles"] as? [[String: Any]] ?? [] {
                        if let m: ExternalMovie = t["movie"] as? Bool == true ? try value(t) : nil { k.put(.movie(m), now: 1) } else if let s: ExternalShow = try value(t) { k.put(.show(s), now: 1) }
                    }
                    out["value"] = ["movies": try json(k.movies), "shows": try json(k.shows)]
                case "episodes":
                    guard let show: ExternalShow = try value(c["show"]), let season: ExternalSeason = try value(c["season"]) else { throw ExternalError.notFound }
                    out["value"] = try json(try await need(clients[who]).episodes(show: show, season: season))
                case "stream":
                    guard let f: ExternalFile = try value(c["file"]) else { throw ExternalError.notFound }
                    var t = try await need(clients[who]).stream(f)
                    // 转码的地址要用时才问：这里都问出来；plain 是只看打开时问了什么
                    if c["plain"] as? Bool != true, t.transcode == nil { t.transcode = try await t.master() }
                    streams[s("name")] = t
                    out["value"] = ["url": t.url?.absoluteString ?? NSNull(), "headers": t.headers, "container": t.container, "size": t.size ?? NSNull(),
                                    "transcode": t.transcode?.absoluteString ?? NSNull(), "session": t.playSession ?? NSNull(), "item": t.item ?? NSNull(), "entry": t.entry ?? NSNull(),
                                    "source": t.source ?? NSNull(), "duration": t.duration ?? NSNull(), "tracks": t.tracks.map { "\($0.isAudio ? "a" : "s")\($0.index)\($0.isExternal ? "x" : "") \($0.lang ?? "-")" },
                                    "picked": t.picked.map { [$0.audio ?? -9, $0.subtitle ?? -9] } ?? [],
                                    "subtitles": t.subtitles.map { ["url": $0.url.absoluteString, "ext": $0.ext, "lang": $0.lang ?? NSNull(), "name": $0.name ?? NSNull(),
                                                                    "forced": $0.forced, "default": $0.isDefault, "embedded": $0.isEmbedded] as [String: Any] }] as [String: Any]
                case "sound":
                    // 转码的那一份换音轨（字幕音轨那一块）
                    guard var t = streams[s("name")] else { throw ExternalError.notFound }
                    let u = try await need(clients[who]).converted(t, sound: c["index"] as? Int ?? 0, at: (c["at"] as? NSNumber)?.doubleValue ?? 0)
                    t.transcode = u
                    streams[s("name")] = t
                    out["value"] = ["transcode": u.absoluteString, "sound": EmbyClient.sound(in: u) ?? -1, "sounds": t.sounds.map(\.index)] as [String: Any]
                case "report":
                    guard var t = streams[s("name")] else { throw ExternalError.notFound }
                    if c["converted"] as? Bool == true { t.url = nil }
                    let e: EmbyClient.PlaybackEvent = s("event") == "started" ? .started : s("event") == "progress" ? .progress : .stopped
                    // bare：像下载在本机的那一份，没有服务器给的会话编号
                    if c["bare"] as? Bool == true { t.playSession = ExternalStream.newSession(); streams[s("name")] = t }
                    let wrong = await (try need(clients[who])).report(e, stream: t, position: (c["at"] as? NSNumber)?.doubleValue ?? 0, paused: c["paused"] as? Bool ?? false, length: (c["length"] as? NSNumber)?.doubleValue,
                                                                             audio: c["audio"] as? Int, subtitle: c["subtitle"] as? Int)
                    if let wrong { throw wrong }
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
                case "lists":
                    // 库以外的那几排：播放列表和里面的、推荐的、主页上排过的、随机一部
                    let e = try need(clients[who]), l = try await e.page(in: .playlists, sort: .added, at: 0, limit: 50).sets.map(\.root), one = l.first { $0.name == s("name") }
                    out["lists"] = l.map(\.name)
                    out["films"] = try await one.asyncMap { try await e.page(in: $0, sort: .added, at: 0).titles.map(\.title) } ?? []
                    out["picks"] = (try await e.picks(in: nil)).map(\.name)
                    out["random"] = try await e.surprise(in: ExternalRoot(id: "", name: "", type: "movies"), filter: ExternalFilter())?.isMovie ?? false
                    if e.kind == .emby { let all = try await e.sections(); out["home"] = all.map(\.type); out["mine"] = try json(EmbySection.arranged(all, try await e.libraries()) ?? []) }
                    if let id = c["section"] as? String { out["section"] = try await e.page(in: ExternalRoot(id: id, name: "", type: "section"), sort: .added, at: 0).titles.map(\.title) }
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

    /// 电影和剧混着来的一条：资料原样，加一项「movie」说是哪种
    private static func flat(_ t: ExternalTitle) throws -> Any {
        var o = (try t.movie.map { try json($0) } ?? json(t.show)) as? [String: Any] ?? [:]
        o["movie"] = t.isMovie
        return o
    }
}

private extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? { if let v = self { return try await f(v) } else { return nil } }
}
