// 不连服务器的测试。录下来的回应在 jellyfin.json、emby.json（怎么录见 tests/emby.mjs）；录不到的——几千部的片库、坏掉的回应、
// 老版本的怪脾气——当场编一台假的服务器来回话
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 假的服务器：来一个请求照测试写的回一个（nil 是 404）。来过什么、同时最多几个都记着
final class Fake: ExternalTransport, @unchecked Sendable {
    struct Ask {
        /// 「GET /emby/Items」：解过码，不带查询
        var line: String
        var url: URL
        var headers: [String: String]
        var body: [String: Any]
        private let query: [String: String]

        init(_ r: URLRequest, _ u: URL) {
            line = "\(r.httpMethod ?? "") \(u.path)"
            url = u
            headers = r.allHTTPHeaderFields ?? [:]
            body = r.httpBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
            let q = URLComponents(url: u, resolvingAgainstBaseURL: true)?.queryItems ?? []
            query = Dictionary(q.map { ($0.name.lowercased(), $0.value ?? "") }) { a, _ in a }
        }

        subscript(_ k: String) -> String { query[k.lowercased()] ?? "" }
        var isConverted: Bool { body["EnableTranscoding"] as? Bool ?? false }
        /// 问的是「从某个时间起存过几条」
        var isSince: Bool { !self["MinDateLastSaved"].isEmpty || !self["MinDateLastSavedForUser"].isEmpty }
    }

    struct Reply {
        var body: Any, status: Int, headers = ["Date": "Tue, 22 Dec 2026 21:00:00 GMT"]
        /// 跟着跳转停在了哪儿
        var landed: String?
        init(_ body: Any, _ status: Int = 200, landed: String? = nil) { self.body = body; self.status = status; self.landed = landed }
    }

    private let lock = NSLock(), answer: (Ask) async throws -> Reply?
    private var log: [Ask] = [], busy = 0, most = 0

    init(_ a: @escaping (Ask) async throws -> Reply?) { answer = a }

    var asks: [Ask] { lock.lock(); defer { lock.unlock() }; return log }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return most }
    func forget() { lock.lock(); log = []; lock.unlock() }
    private func enter(_ a: Ask) { lock.lock(); log.append(a); busy += 1; most = max(most, busy); lock.unlock() }
    private func leave() { lock.lock(); busy -= 1; lock.unlock() }

    func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        guard let u = request.url else { throw ExternalError.badAddress }
        let ask = Ask(request, u)
        enter(ask)
        defer { leave() }
        let r = try await answer(ask) ?? Reply("Not Found", 404)
        let d = try (r.body as? String).map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject: r.body)
        guard d.count <= limit, let h = HTTPURLResponse(url: r.landed.flatMap { URL(string: $0) } ?? u, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers)
        else { throw ExternalError.badResponse }
        return (d, h)
    }
}

/// 回话的闭包里要改、测试也要改的一个数
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
}

enum Offline {
    typealias JSON = [String: Any]
    private static var passed = 0, failed = 0
    private static let device = ExternalDevice(name: "小明的 iPhone", id: "dev-1", version: "1.0")

    static func run(_ dir: String) async {
        addresses()
        await identify()
        await signIn()
        lenient()
        for kind in [ExternalKind.jellyfin, .emby] { await recorded(kind, dir) }
        await big()
        await trouble()
        await stamps()
        await shows()
        await episodes()
        names()
        await streams()
        await subtitles()
        lists()
        await fragments()
        await reports()
        await errors()
        print("offline: \(passed) passed, \(failed) failed")
    }

    // MARK: 小工具

    private static func ok(_ c: Bool, _ name: String, _ more: @autoclosure () -> Any = "") {
        if c { passed += 1 } else { failed += 1; print("✗ \(name)", String(String(describing: more()).prefix(1200))) }
    }

    private static func same<T: Equatable>(_ got: T, _ want: T, _ name: String) { ok(got == want, name, "得到 \(got)，应是 \(want)") }

    /// 出了什么错；没出错是「-」
    private static func trap<T>(_ body: () async throws -> T) async -> String {
        do { _ = try await body(); return "-" } catch let e as ExternalError { return e.code } catch { return "别的错 \(error)" }
    }

    private static func client(_ kind: ExternalKind, _ t: Fake, base: String? = nil) -> EmbyClient {
        var c = EmbyClient(kind: kind, base: base ?? (kind == .emby ? "http://nas.local:8096/emby" : "http://nas.local:8096"), transport: t, device: device, userId: "USER", token: "TOKEN")
        c.patience = 0.005
        return c
    }

    private static func page(_ items: [Any], _ total: Int? = nil) -> Fake.Reply { Fake.Reply(["Items": items, "TotalRecordCount": total ?? items.count]) }

    private static func decoded<T: Decodable>(_ v: Any) -> T? { (try? JSONSerialization.data(withJSONObject: v)).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }

    // MARK: 地址

    private static func addresses() {
        let list: [(String, ExternalKind, String)] = [
            ("192.168.1.5", .emby, "http://192.168.1.5:8096 https://192.168.1.5:8920 http://192.168.1.5 https://192.168.1.5"),
            ("nas", .jellyfin, "http://nas:8096 https://nas:8920 http://nas https://nas"),
            ("emby.example.com", .emby, "https://emby.example.com https://emby.example.com:8920 http://emby.example.com:8096 http://emby.example.com"),
            ("Emby.Example.com:12345", .emby, "https://emby.example.com:12345 http://emby.example.com:12345"),
            ("nas.local:8096", .emby, "http://nas.local:8096 https://nas.local:8096"),
            ("https://emby.example.com/web/index.html#!/home?serverId=1", .emby, "https://emby.example.com https://emby.example.com:8920"),
            ("https://nas.local", .emby, "https://nas.local:8920 https://nas.local"),
            ("http://emby.example.com", .emby, "http://emby.example.com http://emby.example.com:8096 https://emby.example.com https://emby.example.com:8920"),
            ("http://nas.local:8096/emby/", .emby, "http://nas.local:8096/emby https://nas.local:8096/emby"),
            ("https://media.example.com/jellyfin/web/", .jellyfin, "https://media.example.com/jellyfin https://media.example.com:8920/jellyfin"),
            ("https://media.example.com:443", .jellyfin, "https://media.example.com"),
            // 打字、粘贴里常见的毛病
            ("  http：／／192。168。1。5：8096／emby  ", .emby, "http://192.168.1.5:8096/emby https://192.168.1.5:8096/emby"),
            ("https://https://emby.example.com:8443", .emby, "https://emby.example.com:8443"),
            ("http//nas.local:8096", .emby, "http://nas.local:8096 https://nas.local:8096"),
            ("\u{200B}nas.local:8096\n", .emby, "http://nas.local:8096 https://nas.local:8096"),
            ("[FE80::1]:8096", .emby, "http://[fe80::1]:8096 https://[fe80::1]:8096"),
            ("http://小明:p%40ss@nas.local:8096", .emby, "http://nas.local:8096 https://nas.local:8096"),
            // WebDAV：路径留着
            ("https://dav.example.com/dav/影视（4K）/", .webdav, "https://dav.example.com/dav/%E5%BD%B1%E8%A7%86%EF%BC%884K%EF%BC%89"),
            ("nas.local:5005/a b/%E5%BD%B1", .webdav, "https://nas.local:5005/a%20b/%E5%BD%B1 http://nas.local:5005/a%20b/%E5%BD%B1"),
            ("http://192.168.1.2:5244/dav", .webdav, "http://192.168.1.2:5244/dav https://192.168.1.2:5244/dav"),
            ("http://dav.example.com", .webdav, "https://dav.example.com http://dav.example.com"),
            ("davs://dav.example.com/web/index.html", .webdav, "https://dav.example.com/web/index.html"),
        ]
        for (raw, kind, want) in list { same(ExternalAddress.candidates(raw, kind: kind).joined(separator: " "), want, "地址 \(raw)") }
        for bad in ["", "   ", "http://", "smb://nas/film", "ftp://nas", "nas:99999", "nas:abc", "300.1.1.1", "a..b", "a b?", "[fe80::zz]", "/film", "http://:8096"] {
            let got = ExternalAddress.candidates(bad, kind: .emby)
            ok(got.isEmpty || bad == "a b?" && got.allSatisfy { !$0.contains(" ") }, "不成样子的地址 \(bad)", got)
        }
        ok(ExternalAddress.candidates(String(repeating: "a", count: 100_000), kind: .emby).isEmpty, "长得离谱的地址")

        func login(_ s: String) -> String { ExternalAddress.credentials(s).map { "\($0.username)|\($0.password)" } ?? "-" }
        same(login("http://user:p%40ss@nas.local:5244/dav"), "user|p@ss", "地址里的用户名密码")
        same(login("https://小明:密：码@nas.local"), "小明|密：码", "全角的密码原样")
        same(login("user@nas.local"), "user|", "只写了用户名")
        same(login("http://nas.local/@home"), "-", "路径里的 @ 不是")

        let plain = ["http://a.example.com", "http://8.8.8.8:8096", "http://172.32.0.1", "http://10.evil.example.com", "http://192.168.1.1.evil.example", "http://134744072", "http://[2001:db8::1]:8096", "??"]
        let safe = ["https://a.example.com", "http://192.168.1.2:8096", "http://10.0.0.8", "http://172.16.3.4", "http://100.100.1.1", "http://nas", "http://nas.local", "http://nas.tail1234.ts.net", "http://[fe80::1]",
                    "http://[fd00::5]:8096", "http://127.0.0.1"]
        for a in plain { ok(ExternalAddress.isPlainPublic(a), "明文去外网 \(a)") }
        for a in safe { ok(!ExternalAddress.isPlainPublic(a), "不算明文去外网 \(a)") }
    }

    // MARK: 认服务器

    private static func identify() async {
        let jf: JSON = ["ServerName": "客厅", "Version": "12.4.0", "ProductName": "Jellyfin Server", "Id": "J1"], em: JSON = ["ServerName": "NAS", "Version": "4.10.3.0", "Id": "E1"]
        let html = "<!DOCTYPE html><title>NAS</title>"
        /// 「种类 地址 问了几次」，或者出了什么错
        func ask(_ base: String, _ kind: ExternalKind, _ answer: @escaping (Fake.Ask) throws -> Fake.Reply?) async -> String {
            let f = Fake { try answer($0) }
            do {
                let i = try await EmbyClient.identify(base, kind: kind, transport: f, device: device)
                return "\(i.kind.rawValue) \(i.base) \(i.serverId) \(f.asks.count)"
            } catch let e as ExternalError { return e.code } catch { return "\(error)" }
        }
        func at(_ path: String, _ v: Any) -> (Fake.Ask) -> Fake.Reply? { { $0.line == "GET \(path)/System/Info/Public" ? Fake.Reply(v) : nil } }
        let home = "http://nas.local:8096"

        same(await ask(home + "/", .jellyfin, at("", jf)), "jellyfin \(home) J1 1", "Jellyfin")
        same(await ask(home, .emby, at("/emby", em)), "emby \(home)/emby E1 1", "Emby")
        same(await ask(home, .emby, at("", jf)), "jellyfin \(home) J1 2", "Jellyfin 当成 Emby 填的")
        let both: (Fake.Ask) -> Fake.Reply? = { $0.line.hasSuffix("/System/Info/Public") ? Fake.Reply(em) : nil }
        same(await ask(home, .jellyfin, both), "emby \(home)/emby E1 2", "Emby 当成 Jellyfin 填的")
        same(await ask(home + "/emby", .jellyfin, both), "emby \(home)/emby E1 2", "地址里带着 /emby 的")
        let old: (Fake.Ask) -> Fake.Reply? = { $0.line.hasSuffix("/System/Info/Public") ? Fake.Reply(jf) : nil }
        same(await ask(home, .emby, old), "jellyfin \(home) J1 2", "老的 Jellyfin 也认 /emby：不用那一段")
        same(await ask(home, .emby, at("", em)), "emby \(home) E1 2", "反代没转 /emby 的 Emby")
        same(await ask("https://m.example.com/tv", .emby, at("/tv/emby", em)), "emby https://m.example.com/tv/emby E1 1", "反代放在子目录里")
        // 设了基本 URL 的 Jellyfin：别的地址都跳到它的网页
        same(await ask(home, .jellyfin) { a in
            a.line == "GET /jellyfin/System/Info/Public" ? Fake.Reply(jf) : Fake.Reply(html, landed: home + "/jellyfin/web/index.html")
        }, "jellyfin \(home)/jellyfin J1 2", "从网页的地址看出前缀")
        // 跳转
        same(await ask("http://m.example.com", .jellyfin) { _ in Fake.Reply(jf, landed: "https://m.example.com/System/Info/Public") }, "jellyfin https://m.example.com J1 1", "跳到 https 的跟着去")
        same(await ask("http://m.example.com", .jellyfin) { _ in Fake.Reply(jf, landed: "https://evil.example.net/System/Info/Public") }, "jellyfin http://m.example.com J1 1", "明文跳到别的主机：不跟")
        same(await ask("https://m.example.com", .jellyfin) { _ in Fake.Reply(jf, landed: "http://m.example.com/System/Info/Public") }, "jellyfin https://m.example.com J1 1", "跳回明文的：不跟")
        same(await ask("https://m.example.com", .jellyfin) { _ in Fake.Reply(jf, landed: "https://m2.example.com:8443/jf/System/Info/Public") }, "jellyfin https://m2.example.com:8443/jf J1 1", "加密的跳到别处：跟着去")
        // 没写产品名、版本的
        same(await ask(home, .jellyfin) { a in a.line == "GET /System/Info/Public" ? Fake.Reply(["Id": "X", "Version": "10.7.0"]) : a.line == "GET /System/Ping" ? Fake.Reply("\"Jellyfin Server\"") : nil },
             "jellyfin \(home) X 2", "拿不准的再问一句")
        // 都不是
        same(await ask(home, .emby) { _ in Fake.Reply(html) }, "not a server", "路由器的网页")
        same(await ask(home, .emby) { _ in Fake.Reply(["code": 0]) }, "not a server", "别的服务的 JSON")
        same(await ask(home, .emby) { _ in Fake.Reply("Bad Gateway", 502) }, "http 502", "反代后面的服务器没开")
        same(await ask(home, .emby) { _ in throw ExternalError.unreachable }, "unreachable", "连不上")
        same(await ask(home, .emby) { _ in throw ExternalError.untrusted("ab") }, "certificate", "证书不受信任的原样抛")
        same(await ask(home, .emby) { a in Fake.Reply(html, landed: home + "/" + UUID().uuidString + "/web/") }, "not a server", "没完没了地跳")
    }

    // MARK: 登录

    private static func signIn() async {
        let answer: JSON = ["User": ["Id": "u1", "Name": "x"], "AccessToken": "t1", "ServerId": "s"]
        for kind in [ExternalKind.jellyfin, .emby] {
            let f = Fake { _ in Fake.Reply(answer) }, r = try? await client(kind, f).signIn(username: "小明", password: "p\"1"), a = f.asks.first
            ok(r?.userId == "u1" && r?.token == "t1", "登录 \(kind)")
            ok(a?.line.hasSuffix("/Users/AuthenticateByName") == true && a?.body["Username"] as? String == "小明" && a?.body["Pw"] as? String == "p\"1", "登录发的 \(kind)", a?.body ?? "")
            ok(a?.headers["Authorization"]?.contains("Token=") == false && a?.headers["X-Emby-Token"] == nil, "登录时不带旧令牌 \(kind)", a?.headers ?? "")
            ok(a?.headers["Content-Type"] == "application/json", "登录的内容类型 \(kind)")
        }
        let h = client(.jellyfin, Fake { _ in nil }).headers
        same(h, ["Authorization": "MediaBrowser Client=\"Cuven max\", Device=\"%E5%B0%8F%E6%98%8E%E7%9A%84 iPhone\", DeviceId=\"dev-1\", Version=\"1.0\", Token=\"TOKEN\""], "Jellyfin 的请求头")
        let e = client(.emby, Fake { _ in nil }).headers
        ok(e["X-Emby-Token"] == "TOKEN" && e["X-Emby-Authorization"] == e["Authorization"] && e.count == 3, "Emby 的请求头", e)
        same(EmbyClient.quoted("a\"b\\c,d%e+f\r\ng"), "a%22b%5Cc%2Cd%25e%2Bf%0D%0Ag", "引号里的值")
        same(EmbyClient.escape("a b&c=d/影"), "a%20b%26c%3Dd%2F%E5%BD%B1", "查询串里的值")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply("Invalid username", 401) }).signIn(username: "a", password: "b") }, "sign-in", "密码不对")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply("Locked", 403) }).signIn(username: "a", password: "b") }, "forbidden", "停用了的用户")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply(["AccessToken": "t"]) }).signIn(username: "a", password: "b") }, "bad response", "回应里没有用户")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply("<html>") }).signIn(username: "a", password: "b") }, "bad response", "回的是网页")
        let f = Fake { _ in nil }
        var c = client(.emby, f)
        c.token = nil
        same(await trap { try await c.catalog(roots: [], previous: nil, progress: nil) }, "sign-in", "没有令牌")
        ok(f.asks.isEmpty, "没有令牌就不去问")
    }

    // MARK: 宽松地读

    private static func lenient() {
        let p: EmbyPage? = decoded(["TotalRecordCount": "7", "Items": [
            ["Id": 12, "Name": "数字的编号", "ProductionYear": "2021", "RunTimeTicks": "72000000000", "CommunityRating": "7.5", "ProviderIds": ["TMDB": 438631, "ImDb": "tt1160419", "x": NSNull()], "People": NSNull(),
             "Genres": [1, "科幻", NSNull()], "MediaSources": [["Id": "a", "Size": 1.5e10, "MediaStreams": [["Type": "Video", "Width": "3840"], 5]], "坏的"], "BackdropImageTags": [NSNull(), "bb"], "ImageTags": ["Primary": "pp"]],
            ["Name": "没有编号"], NSNull(), "字", ["Id": "b", "ProductionYear": 1e300, "RunTimeTicks": -5, "GenreItems": [["Name": "动作"]], "UserData": ["a": [1, 2]]],
        ] as [Any]] as JSON)
        ok(p?.items.map(\.id) == ["12", "b"] && p?.count == 5 && p?.total == 7, "坏的几条跳过，翻页还按原来的条数", p.map { ($0.items.map(\.id), $0.count, $0.total as Any) } ?? "解不出来")
        let a = p?.items.first
        ok(a?.year == 2021 && a?.ticks == 72_000_000_000 && a?.rating == 7.5 && a?.ids["tmdb"] == "438631" && a?.ids["imdb"] == "tt1160419" && a?.people.isEmpty == true && a?.genres == ["科幻"] && a?.primary == "pp" && a?.backdrop == "bb",
           "数字写成字符串、null、键的大小写", a as Any)
        ok(a?.sources.count == 1 && a?.sources.first?.size == 15_000_000_000 && a?.sources.first?.streams.first?.width == 3840, "媒体源里坏的几处", a?.sources as Any)
        ok(p?.items.last?.year == nil && p?.items.last?.genres == ["动作"] && EmbyClient.minutes(p?.items.last?.ticks) == nil, "大得离谱的、负的数")
        ok((decoded(["error": "x"]) as EmbyPage?) == nil, "没有 Items 的不是空片库")
        ok((decoded(["Items": [JSON](), "TotalRecordCount": -3]) as EmbyPage?)?.total == 0, "负的总数")
        same(["2026-12-22T20:08:34.8006199Z", "2026-12-22T20:08:34Z", "2026-12-22T20:08:34.1+08:00", "2026-12-22T20:08:34", "0001-01-01T00:00:00Z", "昨天", nil].map { EmbyClient.date($0) },
             ["2026-12-22T20:08:34Z", "2026-12-22T20:08:34Z", "2026-12-22T12:08:34Z", "2026-12-22T20:08:34Z", nil, nil, nil], "日期")
        same([Int64.max, 72_000_000_000, 100, 0].map { EmbyClient.minutes($0) }, [15_372_286_728, 120, nil, nil], "时长")
    }

    // MARK: 录下来的

    /// 录下来的回应（一行一个：请求、状态、内容）。没录过的请求记下来：客户端问的话变了，要重录
    final class Tape {
        private var answers: [String: Fake.Reply] = [:]
        let missing = Box<[String]>([])
        lazy var fake = Fake { [answers, missing] a in
            if a.isSince { return Fake.Reply(["Items": [JSON](), "TotalRecordCount": 0]) }
            let q = (a.url.query ?? "").removingPercentEncoding ?? "", kind = a.line.hasSuffix("/PlaybackInfo") ? a.isConverted ? " converted" : " original" : ""
            let key = a.line + (q.isEmpty ? "" : "?" + q) + kind
            if let r = answers[key] { return r }
            missing.value.append(key)
            return nil
        }

        init(_ file: String) {
            let all = (FileManager.default.contents(atPath: file).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[Any]]) ?? []
            for l in all { if l.count == 3, let k = l[0] as? String, let s = l[1] as? Int { answers[k] = Fake.Reply(l[2], s) } }
        }
    }

    private static func recorded(_ kind: ExternalKind, _ dir: String) async {
        let tape = Tape("\(dir)/\(kind.rawValue).json"), f = tape.fake, jf = kind == .jellyfin, n = { (s: String) in "\(kind.rawValue) 录音：\(s)" }
        do {
            let i = try await EmbyClient.identify("http://127.0.0.1:1", kind: .emby, transport: f, device: device)
            ok(i.kind == kind && i.serverId == "SERVER" && i.base == (jf ? "http://127.0.0.1:1" : "http://127.0.0.1:1/emby") && !i.name.isEmpty, n("认服务器"), i)
            let who = try await EmbyClient(kind: kind, base: i.base, transport: f, device: device).signIn(username: "viewer", password: "x")
            let c = client(kind, f, base: i.base)
            ok(who == ("USER", "TOKEN"), n("登录"), who)
            let libs = try await c.libraries()
            same(Set(libs.map { "\($0.name) \($0.type ?? "")" }), ["电影 movies", "剧集 tvshows", "混合 mixed"], n("媒体库，没有音乐"))

            f.forget()
            let steps = Box<[Double]>([]), cat = try await c.catalog(roots: [], previous: nil) { steps.value.append($0) }
            ok(f.asks.count <= 11 && f.peak <= 2, n("整份几个请求"), (f.asks.count, f.peak))
            ok(steps.value.last == 1 && steps.value == steps.value.sorted(), n("进度"), steps.value)
            // 片名 / 原名 / 年份 / 编号 / 分钟 / 导演 / 演员几个 / 有哪些图 / 文件
            func line(_ m: ExternalMovie) -> String {
                let i = m.images, art = [i?.poster.map { _ in "海报" }, i?.backdrop.map { _ in "剧照" }, i?.logo.map { _ in "标志" }].compactMap { $0 }.joined()
                let names = m.files.map(\.name).sorted()
                return ([m.title, m.original ?? "-", m.year.map(String.init) ?? "-", m.tmdb.map(String.init) ?? "-", m.runtime.map(String.init) ?? "-", m.director ?? "-", "\(m.people?.count ?? 0)", art] + names).joined(separator: " / ")
            }
            let films = ["Arrival / - / 2016 / - / 12 / - / 0 /  / Arrival.2016.720p.BluRay.DTS.x264.mkv",
                         "Blade Runner 2049 / - / 2017 / - / - / - / 0 /  / Blade.Runner.2049.2017.1080p.BluRay.DTS.x264-CUVEN.mkv",
                         "Concert / - / 2005 / - / 12 / - / 0 /  / Concert.2005.720p.HDTV.MPEG-2 DD2.0.mkv",
                         "Heat / - / 1995 / 949 / - / - / 0 /  / Heat (1995) 720p H.264 AAC 2.0.mp4",
                         "Old Film / - / 1999 / - / - / - / 0 /  / Old.Film.1999.DVDRip.XviD-CUVEN 480p MP3 2.0.avi",
                         "Small / - / 2022 / - / - / - / 0 /  / Small.2022 720p AV1 Opus 2.0.mkv",
                         "沙丘 / Dune: Part One / 2021 / 438631 / - / Denis Villeneuve / 12 / 海报剧照标志 / Dune (2021) [tmdbid-438631] - 1080p H.264 AAC 2.0.mp4 / Dune (2021) [tmdbid-438631] - 2160p HDR HEVC DDP5.1.mkv",
                         "流浪地球 / - / 2019 / - / - / - / 0 /  / 流浪地球.2019 1080p HDR HEVC TrueHD 5.1.mkv"]
            // 只比资料，样片有没有截到图、时长四舍五入两家不一样
            let bare = { (s: String) in s.split(separator: "/", omittingEmptySubsequences: false).enumerated().filter { ![4, 7].contains($0.offset) || s.hasPrefix("沙丘") && $0.offset == 7 }.map { String($0.element) }.joined(separator: "/") }
            let got = cat.movies.map(line)
            for l in films { ok(got.map(bare).contains(bare(l)), n("电影 " + l.prefix { $0 != "/" }), got.filter { $0.hasPrefix(l.prefix(3)) }) }
            ok(cat.movies.count == 11 && !cat.truncated, n("几部电影"), got)
            let dune = cat.movies.first { $0.title == "沙丘" }
            ok(dune?.imdb == "tt1160419" && dune?.rating == 7.8 && dune?.genres == ["科幻", "冒险"] && dune?.people?.first == ExternalPerson(name: "Timothée Chalamet", role: "Paul Atreides", image: dune?.people?.first?.image), n("沙丘的资料"), dune as Any)
            ok(dune?.images?.poster?.hasPrefix(i.base + "/Items/") == true && dune?.images?.poster?.hasSuffix("&maxWidth=780&quality=90") == true && dune?.images?.backdrop?.contains("/Images/Backdrop/0?tag=") == true, n("图的地址"), dune?.images as Any)
            ok(cat.movies.allSatisfy { m in m.files.first?.key == m.key && m.files.dropFirst().allSatisfy { $0.key.hasPrefix(m.key + "~") } && m.files.allSatisfy { $0.item != nil && $0.source != nil } }, n("编号"), cat.movies.map { $0.files.map(\.key) })
            ok(cat.movies.map { $0.added ?? "" } == cat.movies.map { $0.added ?? "" }.sorted(by: >), n("新的在前"))
            same(cat.shows.map { s in "\(s.title) \(s.year ?? 0) \(s.tmdb ?? 0) " + s.seasons.map { "\($0.number):\($0.count)" }.joined(separator: " ") }.sorted(),
                 ["Chernobyl 2019 0 1:1", "Dark 2017 70523 1:2 2:1", "Flat 2018 0 1:2", "人生切割术 2022 95396 0:1 1:3 2:2"], n("剧、季、集数（分在两块盘上的并成一部）"))

            // 没变过：原样还回来
            f.forget()
            let again = try await c.catalog(roots: [], previous: cat, progress: nil)
            ok(again == cat && f.asks.count == (jf ? 2 : 3), n("没变过的只问两三句"), f.asks.map(\.line))

            if let show = cat.shows.first(where: { $0.title == "人生切割术" }), let one = show.seasons.first(where: { $0.number == 1 }) {
                let e = try await c.episodes(show: show, season: one)
                same(e.map { "\($0.number) \($0.name ?? "-") \($0.file.name)" }.first, "1 Good News About Hell Severance S01E01 720p H.264 DD5.1.mkv", n("第一集"))
                ok(e.map(\.number) == [1, 2, 3] && e.dropFirst().allSatisfy { $0.name == nil } && e.first?.overview == "马克升了职。" && e.first?.still?.contains("/Images/Primary?tag=") == true, n("一季的集"), e)
            } else { ok(false, n("一季的集")) }

            func open(_ title: String) async throws -> ExternalStream? {
                let files = cat.movies.first { $0.title == title }?.files
                guard let one = files?.first(where: { $0.name.contains("2160p") }) ?? files?.first else { return nil }
                return try await c.stream(one)
            }
            let d = try await open("沙丘"), item = d?.item ?? "", source = d?.source ?? ""
            ok(d?.headers == c.headers && d?.size == 33_390_917 && d?.duration == 20.02 && d?.container == "mkv", n("取流"), d as Any)
            ok(d?.url?.absoluteString.hasPrefix(jf ? "\(i.base)/Videos/\(item)/stream.mkv?static=true&mediaSourceId=\(source)" : "\(i.base)/videos/\(item)/original.mkv?DeviceId=") == true, n("原文件的地址"), d?.url as Any)
            ok(d?.transcode?.absoluteString.hasPrefix("\(i.base)/videos/") == true && d?.transcode?.path.hasSuffix("/master.m3u8") == true, n("转码的地址"), d?.transcode as Any)
            same(d?.subtitles.map { "\($0.ext) \($0.lang ?? "-") \($0.name ?? "-") \($0.isEmbedded)" }, ["srt en - true", "ass zh-Hans 简体中文 true"], n("文件里带的字幕"))
            let k = try await open("Concert")
            same(k?.subtitles.map { "\($0.ext) \($0.lang ?? "-") \($0.name ?? "-") \($0.isEmbedded)" }.sorted(),
                 ["ass zh-Hans 简体&英文 false", "ass zh-Hans 简体中文 true", "srt - - false", "srt en - true", "srt zh-Hant - false"], n("外挂的字幕"))
            f.forget()
            let r = try await open("Remote")
            ok(r?.url != nil && r?.transcode != nil && r?.headers == c.headers && r?.container == "mp4", n(".strm"), r as Any)
            // Emby 探过一次就记着多大了，不用再去连网盘；Jellyfin 每次都要去连
            if jf { same(f.asks.prefix(2).map { "\($0.isConverted)" }, ["false", "true"], n(".strm 一个一个问")) }
        } catch { ok(false, n("没有走完"), error) }
        ok(tape.missing.value.isEmpty, n("问的话和录的时候不一样了，要重录（RECORD=1）"), tape.missing.value)
    }

    // MARK: 大片库

    /// 当场编的片库：几个电影库、剧集库各多少部，剧每部几季、每季几集
    struct Shelf: Sendable {
        var films: [Int] = [], shows: [Int] = [], seasons = 1, episodes = 2
        /// 一页最多给几条（有的反代会限）
        var cap = Int.max

        static func date(_ i: Int) -> String { EmbyClient.iso(Date(timeIntervalSince1970: 1_780_000_000 - Double(i) * 60)) }

        func answer(_ a: Fake.Ask) -> Fake.Reply? {
            if a.line == "GET /UserViews" {
                let l: [JSON] = films.indices.map { ["Id": "m\($0)", "Name": "电影 \($0)", "CollectionType": "movies", "Type": "CollectionFolder"] }
                    + shows.indices.map { ["Id": "t\($0)", "Name": "剧集 \($0)", "CollectionType": "tvshows", "Type": "CollectionFolder"] }
                return Offline.page(l)
            }
            guard a.line == "GET /Items" else { return nil }
            let root = a["ParentId"], at = Int(root.dropFirst()) ?? 0
            let film = root.hasPrefix("m") ? films[at] : root.isEmpty ? films.reduce(0, +) : 0, show = root.hasPrefix("t") ? shows[at] : root.isEmpty ? shows.reduce(0, +) : 0
            if a["Limit"] == "0" { return Offline.page([], a.isSince ? 0 : film + show * (1 + seasons * (1 + episodes))) }
            let total: Int, make: (Int) -> JSON
            switch a["IncludeItemTypes"] {
            case "Movie":
                total = film
                make = { i in ["Id": "\(root)-\(i)", "Type": "Movie", "Name": "Film \(i)", "ProductionYear": 2000, "DateCreated": Self.date(i), "MediaSources": [["Id": "\(root)-\(i)", "Path": "/m/Film \(i) (2000)/a.mkv", "Size": 5000]]] }
            case "Series":
                total = show
                make = { i in ["Id": "\(root)-\(i)", "Type": "Series", "Name": "Show \(i)", "DateCreated": Self.date(i)] }
            case "Season":
                total = show * seasons
                make = { i in
                    let s = i / seasons
                    var o: JSON = ["Id": "\(root)-\(s)-\(i % seasons + 1)", "Type": "Season", "Name": "Season", "IndexNumber": i % seasons + 1, "SeriesId": "\(root)-\(s)", "SeriesName": "Show \(s)"]
                    if a["Fields"].contains("ChildCount") { o["ChildCount"] = episodes }
                    return o
                }
            default:
                total = show * seasons * episodes
                make = { i in
                    let s = i / (seasons * episodes), n = i / episodes % seasons + 1
                    return ["Id": "\(root)-\(s)-\(n)-\(i % episodes)", "Type": "Episode", "SeriesId": "\(root)-\(s)", "SeasonId": "\(root)-\(s)-\(n)", "ParentIndexNumber": n, "IndexNumber": i % episodes + 1, "DateCreated": Self.date(i)]
                }
            }
            let from = min(Int(a["StartIndex"]) ?? 0, total), to = min(from + min(Int(a["Limit"]) ?? 0, cap), total)
            return Offline.page((from..<to).map(make), total)
        }
    }

    /// 隔一毫秒再回：看得出同时有几个
    private static func slow(_ s: Shelf) -> Fake { Fake { a in try await Task.sleep(nanoseconds: 1_000_000); return s.answer(a) } }
    private static func pages(_ f: Fake, _ type: String) -> [String] {
        f.asks.filter { $0["IncludeItemTypes"] == type && $0["Limit"] != "0" }.map { "\($0["StartIndex"])+\($0["Limit"])" }.sorted { (Int($0.prefix { $0 != "+" }) ?? 0) < (Int($1.prefix { $0 != "+" }) ?? 0) }
    }

    private static func big() async {
        func load(_ s: Shelf, _ f: Fake, roots: [ExternalRoot] = []) async -> ExternalCatalog {
            do { return try await client(.jellyfin, f).catalog(roots: roots, previous: nil, progress: nil) } catch { ok(false, "大片库 \(s)", error); return ExternalCatalog() }
        }
        var s = Shelf(films: [750]), f = slow(s), c = await load(s, f)
        same(pages(f, "Movie"), ["0+300", "300+300", "600+150"], "一页页取")
        ok(c.movies.count == 750 && Set(c.movies.map(\.key)).count == 750 && !c.truncated && c.movies.first?.key == "m0-0", "全收", c.movies.count)
        same(f.peak, 2, "最多两个同时")

        s = Shelf(films: [450], cap: 100); f = slow(s); c = await load(s, f)
        ok(c.movies.count == 450 && pages(f, "Movie") == ["0+300", "100+100", "200+100", "300+100", "400+50"], "反代限了一页的条数", (c.movies.count, pages(f, "Movie")))
        s = Shelf(films: [6000]); f = slow(s); c = await load(s, f)
        ok(c.movies.count == 6000 && !c.truncated && pages(f, "Movie").count == 20, "正好到顶")
        s = Shelf(films: [9000, 1000, 1]); f = slow(s); c = await load(s, f)
        func part(_ r: String) -> Int { c.movies.filter { $0.key.hasPrefix(r + "-") }.count }
        ok(c.truncated && part("m0") == 5399 && part("m1") == 599 && part("m2") == 1, "几个库按多少分", ["m0", "m1", "m2"].map(part))
        ok(c.movies.contains { $0.key == "m0-5398" } && !c.movies.contains { $0.key == "m0-5399" }, "超了的留新的")

        s = Shelf(shows: [30], seasons: 3, episodes: 4); f = slow(s); c = await load(s, f)
        ok(c.shows.count == 30 && c.shows.allSatisfy { $0.seasons.map { "\($0.number):\($0.count)" } == ["1:4", "2:4", "3:4"] }, "每季几集", c.shows.first as Any)
        ok(c.shows.allSatisfy { $0.seasons.allSatisfy { $0.episodes.isEmpty && $0.key != nil } }, "集点开才取")
        s = Shelf(shows: [2500]); f = slow(s); c = await load(s, f)
        ok(c.shows.count == 2000 && c.truncated && c.shows.allSatisfy { $0.seasons.count == 1 && $0.seasons[0].count == 2 }, "剧太多", (c.shows.count, c.truncated))
        same(pages(f, "Episode").count, 5, "每千集一个请求")
        s = Shelf(shows: [300], seasons: 1, episodes: 30); f = slow(s); c = await load(s, f)
        ok(c.shows.count == 300 && c.shows.allSatisfy { $0.seasons.first?.count == 30 } && pages(f, "Episode") == ["0+1000"] && f.asks.contains { $0["Fields"].contains("ChildCount") }, "集太多的不一集集数", pages(f, "Episode"))
        s = Shelf(films: [3], shows: [2]); f = slow(s); c = await load(s, f, roots: [ExternalRoot(id: "t0", name: "剧集 0", type: "tvshows")])
        ok(c.movies.isEmpty && c.shows.count == 2 && pages(f, "Movie").isEmpty, "只收选了的库")
        s = Shelf(); f = slow(s); c = await load(s, f)
        ok(c.isEmpty && !c.truncated && c.stamp != nil, "什么都没有的服务器")
        same(EmbyClient.share([0, 5, 0], 10), [0, 5, 0], "没超的全收")
        ok(EmbyClient.share([10_000_000, 10_000_000, 1], 6000).reduce(0, +) <= 6001, "几千万部的也算得过来")
    }

    // MARK: 取到一半出了事

    private static func trouble() async {
        let s = Shelf(films: [750])
        /// 第 300 条起的那一页前几次怎么回
        func run(_ first: Int, _ how: @escaping () throws -> Fake.Reply) async -> (String, Int) {
            let left = Box(first), f = Fake { a in
                if a["StartIndex"] == "300", left.value > 0 { left.value -= 1; return try how() }
                return s.answer(a)
            }
            let e = await trap { let c = try await client(.jellyfin, f).catalog(roots: [], previous: nil, progress: nil); ok(c.movies.count == 750, "重试以后一部不少") }
            return (e, pages(f, "Movie").filter { $0 == "300+300" }.count)
        }
        ok(await run(2) { Fake.Reply("busy", 503) } == ("-", 3), "忙的时候再试")
        ok(await run(1) { throw ExternalError.unreachable } == ("-", 2), "断了一下再试")
        ok(await run(9) { Fake.Reply("busy", 503) } == ("http 503", 3), "一直忙：试三次")
        ok(await run(9) { Fake.Reply("", 401) } == ("sign-in", 1), "令牌半路作废：不再试")
        ok(await run(9) { Fake.Reply("<html>") } == ("bad response", 1), "半路回了网页")
        ok(await run(9) { var r = Fake.Reply("slow down", 429); r.headers["Retry-After"] = "120"; return r } == ("http 429", 1), "让等两分钟的：先交差")
        ok(await run(1) { var r = Fake.Reply("slow down", 429); r.headers["Retry-After"] = "0"; return r } == ("-", 2), "让等一下的")

        let f = Fake { a in
            if a["StartIndex"] == "0" { return s.answer(a) }
            if a["StartIndex"].isEmpty { return s.answer(a) }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        }
        let t0 = Date(), job = Task { await trap { try await client(.jellyfin, f).catalog(roots: [], previous: nil, progress: nil) } }
        while pages(f, "Movie").count < 3, Date().timeIntervalSince(t0) < 3 { try? await Task.sleep(nanoseconds: 1_000_000) }
        job.cancel()
        let e = await job.value
        ok(e == "cancelled" && Date().timeIntervalSince(t0) < 3, "取消了马上停", (e, Date().timeIntervalSince(t0)))
        ok(await trap { throw ExternalError.cancelled } == "cancelled" && f.asks.count == 5, "取消以后不再问", f.asks.count)
    }

    // MARK: 变过没有

    private static func stamps() async {
        for kind in [ExternalKind.jellyfin, .emby] {
            // 会变的几样：条数、不带用户的总数、从上次到现在存过几条；since 是那一问的状态码
            struct State { var total = 9, counts = 5, saved = 0, since = 200 }
            let state = Box(State()), f = Fake { a in
                let s = state.value
                if a.line.hasSuffix("/Items/Counts") { return Fake.Reply(["MovieCount": s.counts, "SeriesCount": 0, "EpisodeCount": 0]) }
                if a.isSince { return s.since == 200 ? page([], s.saved) : Fake.Reply("Error processing request.", s.since) }
                if a["Limit"] == "0" { return page([], s.total) }
                if a.line.hasSuffix("Views") { return page([["Id": "m0", "Name": "电影", "CollectionType": "movies"], ["Id": "m1", "Name": "动画", "CollectionType": "movies"]]) }
                return page([["Id": "f", "Name": "Film", "MediaSources": [["Id": "f", "Path": "/a.mkv"]]]])
            }
            let c = client(kind, f), n = { (s: String) in "\(kind.rawValue) \(s)" }
            func fetch(_ old: ExternalCatalog?, _ c: EmbyClient, _ roots: [ExternalRoot] = []) async -> (again: Bool, ExternalCatalog?) {
                f.forget()
                let r = try? await c.catalog(roots: roots, previous: old, progress: nil)
                return (f.asks.contains { $0["IncludeItemTypes"] == "Movie" && $0["Limit"] != "0" }, r)
            }
            guard let a = await fetch(nil, c).1 else { ok(false, n("头一次")); continue }
            ok(a.stamp?.hasSuffix("|2026-12-22T20:58:00Z") == true, n("用服务器的钟，往前让两分钟"), a.stamp as Any)
            var r = await fetch(a, c)
            ok(!r.again && r.1 == a, n("没变过"), f.asks.map(\.line))
            ok(f.asks.contains { $0.isSince && ($0["MinDateLastSaved"] + $0["MinDateLastSavedForUser"]) == "2026-12-22T20:58:00Z" }, n("从上次的时间问起"))
            state.value.saved = 1; r = await fetch(a, c); ok(r.again, n("有一条存过"))
            state.value = State(total: 10); r = await fetch(a, c); ok(r.again, n("多了一条"))
            state.value = State(total: 8); r = await fetch(a, c); ok(r.again, n("少了一条"))
            if kind == .emby { state.value = State(counts: 4); r = await fetch(a, c); ok(r.again, n("少了一个版本")) }
            // 有的版本不会答这一问：整份取一次，不能报错，也不能从此不更新
            state.value = State(since: 500); r = await fetch(a, c); ok(r.again && r.1?.movies.count == 1, n("那一问报错"))
            state.value = State(since: 401); ok(await trap { try await c.catalog(roots: [], previous: a, progress: nil) } == "sign-in", n("那一问说要登录"))
            state.value = State()
            var other = c; other.userId = "SOMEONE"
            r = await fetch(a, other); ok(r.again, n("换了用户"))
            r = await fetch(a, c, [ExternalRoot(id: "m0", name: "电影", type: "movies")]); ok(r.again, n("换了要收的库"))
            var old = a; old.version = 0
            r = await fetch(old, c); ok(r.again, n("旧格式的清单"))
            old = a; old.stamp = nil
            r = await fetch(old, c); ok(r.again, n("没有凭据的"))
            old.stamp = "乱写的"
            r = await fetch(old, c); ok(r.again, n("凭据看不懂"))
        }

        // 管理员把库删了重建：编号变了，按名字认；从此还能认出「没变过」。真的没了的报「不见了」
        let f = Fake { a in
            if a.line == "GET /emby/Users/USER/Views" { return page([["Id": "new", "Name": "电影", "CollectionType": "movies"]]) }
            if a.line == "GET /emby/Items/Counts" { return Fake.Reply(["MovieCount": 1]) }
            if a["ParentId"] != "new" || a.isSince { return page([]) }
            return a["Limit"] == "0" ? page([], 1) : page([["Id": "f", "Name": "Film", "MediaSources": [["Id": "f", "Path": "/a.mkv"]]]])
        }
        let c = client(.emby, f), root = ExternalRoot(id: "old", name: "电影", type: "movies")
        let a = try? await c.catalog(roots: [root], previous: nil, progress: nil)
        ok(a?.movies.count == 1, "重建过的库按名字认", a as Any)
        f.forget()
        let b = try? await c.catalog(roots: [root], previous: a, progress: nil)
        ok(b == a && !f.asks.contains { $0["IncludeItemTypes"] == "Movie" && $0["Limit"] != "0" }, "重建过的库，没变过", f.asks.map(\.url.query))
        same(await trap { try await c.catalog(roots: [ExternalRoot(id: "old", name: "别的", type: "movies")], previous: nil, progress: nil) }, "not found", "库没了")
        same(await trap { try await c.catalog(roots: [ExternalRoot(id: "a", name: "甲", type: "movies"), ExternalRoot(id: "b", name: "乙", type: "movies")], previous: nil, progress: nil) }, "not found", "几个库都没了")
    }

    // MARK: 剧

    private static func shows() async {
        /// 「剧名 季号:集数…」
        func fill(_ series: [JSON], _ seasons: [JSON], _ episodes: [JSON]) async -> [String] {
            let f = Fake { a in
                if a.line == "GET /UserViews" { return page([["Id": "t", "Name": "剧", "CollectionType": "tvshows"]]) }
                if a["Limit"] == "0" { return page([], 1) }
                return page(a["IncludeItemTypes"] == "Series" ? series : a["IncludeItemTypes"] == "Season" ? seasons : episodes)
            }
            guard let c = try? await client(.jellyfin, f).catalog(roots: [], previous: nil, progress: nil) else { return ["取不到"] }
            return c.shows.map { s in "\(s.title) " + s.seasons.map { "\($0.number):\($0.count)\($0.key == nil ? "*" : "")" }.joined(separator: " ") }.sorted()
        }
        func show(_ id: String, _ name: String) -> JSON { ["Id": id, "Name": name] }
        func season(_ id: String, _ of: String, _ n: Int?, _ name: String = "") -> JSON { ["Id": id, "SeriesId": of, "SeriesName": name, "IndexNumber": n.map { $0 as Any } ?? NSNull()] }
        func ep(_ id: String, _ season: String?, _ n: Int?, show: String = "a", number: Int? = nil, virtual: Bool = false, name: String = "") -> JSON {
            ["Id": id, "SeasonId": season.map { $0 as Any } ?? NSNull(), "SeriesId": show, "SeriesName": name, "IndexNumber": n.map { $0 as Any } ?? NSNull(), "ParentIndexNumber": number.map { $0 as Any } ?? NSNull(),
             "LocationType": virtual ? "Virtual" : "FileSystem"]
        }
        let a = show("a", "甲"), s1 = season("s1", "a", 1), s2 = season("s2", "a", 2)
        same(await fill([a, show("b", "乙")], [s1, s2], [ep("1", "s1", 1), ep("2", "s1", 2), ep("3", "s2", 1, virtual: true)]), ["甲 1:2"], "没播的集、没有集的季和剧不要")
        same(await fill([a], [s1], [ep("1", "s1", 1), ep("2", "s1", 1), ep("3", "s1", nil), ep("4", "s1", nil)]), ["甲 1:3"], "放重了的算一集，没有集号的各算各的")
        same(await fill([a], [s1], [ep("1", "s1", 1), ep("1", "s1", 1), ep("2", nil, 2, number: 1)]), ["甲 1:2"], "没写在哪一季的按季号认")
        // 分在两块盘上的：另一半写着自己那边的剧编号
        let x = season("x2", "x", 2, "甲"), xe = [ep("1", "s1", 1), ep("9", "x2", 1, show: "x", name: "甲")]
        same(await fill([a], [s1, x], xe), ["甲 1:1 2:1"], "并到一起的剧，另一半按剧名认")
        same(await fill([a, show("b", "甲")], [s1, x], xe), ["甲 1:1"], "同名的有两部：分不清，不认")
        same(await fill([a], [s1, season("x1", "x", 1, "甲")], [ep("1", "s1", 1), ep("9", "x1", 2, show: "x", name: "甲")]), ["甲 1:2"], "两边都有第 1 季")
        same(await fill([a], [s1, season("s1b", "a", 1)], [ep("1", "s1", 1), ep("2", "s1b", 2)]), ["甲 1:2*"], "同一季分成两个条目：并起来，按季号取")
        same(await fill([a], [season("u", "a", nil)], [ep("1", "u", 1)]), ["甲 1:1"], "没写第几季、只有它：第 1 季")
        same(await fill([a], [s1, season("u", "a", nil)], [ep("1", "s1", 1), ep("2", "u", 1)]), ["甲 0:1 1:1"], "没写第几季的放进特别篇")
    }

    // MARK: 一季的集

    private static func episodes() async {
        func file(_ id: String, _ width: Int, _ path: String? = nil) -> JSON { ["Id": id, "Path": path ?? "/tv/\(id).mkv", "MediaStreams": [["Type": "Video", "Codec": "h264", "Width": width, "Height": width * 9 / 16]]] }
        func list(_ items: [JSON], season: ExternalSeason = ExternalSeason(number: 1, key: "s1", count: 9, episodes: [])) async -> (list: [ExternalEpisode], ask: Fake.Ask?) {
            let f = Fake { $0.line == "GET /Shows/a/Episodes" ? page(items) : nil }
            return ((try? await client(.jellyfin, f).episodes(show: ExternalShow(key: "a", title: "甲", seasons: []), season: season)) ?? [], f.asks.first)
        }
        var r = await list([
            ["Id": "2", "Name": "第二集", "IndexNumber": 2, "ParentIndexNumber": 1, "MediaSources": [file("2", 1280)], "RunTimeTicks": 27_000_000_000],
            ["Id": "1", "Name": "a.s01e01", "IndexNumber": 1, "ParentIndexNumber": 1, "MediaSources": [file("1", 1280, "/tv/a.s01e01.mkv"), file("1b", 3840)], "ImageTags": ["Primary": "t"]],
            ["Id": "2b", "Name": "第二集", "IndexNumber": 2, "ParentIndexNumber": 1, "MediaSources": [file("2b", 1920)]],
            ["Id": "sp", "Name": "特别篇", "IndexNumber": 1, "ParentIndexNumber": 0, "MediaSources": [file("sp", 3840)]],
            ["Id": "3", "Name": "没有集号", "ParentIndexNumber": 1, "MediaSources": [file("3", 1280)]],
            ["Id": "4", "Name": "还没播", "IndexNumber": 4, "ParentIndexNumber": 1, "LocationType": "Virtual", "MediaSources": [file("4", 1)]],
            ["Id": "5", "Name": "没有文件", "IndexNumber": 5, "ParentIndexNumber": 1],
        ])
        same(r.list.map { "\($0.number) \($0.name ?? "-") \($0.file.key) \($0.runtime ?? 0)" }, ["1 - 1~1b 0", "2 第二集 2b 0", "3 没有集号 3 0"], "取清楚的那份；夹着的特别篇、没播的、没有文件的不要；没有集号的排在后面")
        same(r.list.first?.still, "http://nas.local:8096/Items/1/Images/Primary?tag=t&maxWidth=780&quality=90", "剧照")
        ok(r.ask?["SeasonId"] == "s1" && r.ask?["Season"] == "", "按季的编号取")
        r = await list([["Id": "1", "IndexNumber": 1, "ParentIndexNumber": 2, "MediaSources": [file("1", 1280)]]], season: ExternalSeason(number: 2, key: nil, count: 1, episodes: []))
        ok(r.ask?["Season"] == "2" && r.ask?["SeasonId"] == "" && r.list.count == 1, "没有编号的季按季号取")
        // 整季都写着别的季号（服务器认错了）：总比空着好
        r = await list([["Id": "1", "IndexNumber": 1, "ParentIndexNumber": 7, "MediaSources": [file("1", 1280)]]])
        same(r.list.count, 1, "季号对不上的")
    }

    // MARK: 文件名

    private static func names() {
        func v(_ codec: String, _ w: Int, _ h: Int, _ more: JSON = [:]) -> JSON { more.merging(["Type": "Video", "Codec": codec, "Width": w, "Height": h]) { a, _ in a } }
        func a(_ codec: String, _ ch: Int, _ more: JSON = [:]) -> JSON { more.merging(["Type": "Audio", "Codec": codec, "Channels": ch]) { a, _ in a } }
        func name(_ path: String?, _ streams: [JSON], _ more: JSON = [:], label: String = "沙丘", year: Int? = 2021) -> String {
            var o = more
            o["Path"] = path
            o["MediaStreams"] = streams
            guard let s: EmbySource = decoded(o) else { return "解不出来" }
            return EmbyNaming.file(s, label: label, year: year)
        }
        let dv = v("hevc", 3840, 1600, ["VideoRange": "HDR", "VideoRangeType": "DOVIWithHDR10"]), hd = v("h264", 1920, 804)
        let atmos = a("truehd", 8, ["Profile": "Dolby TrueHD + Dolby Atmos"]), jocAtmos = a("eac3", 6, ["Profile": "Dolby Digital Plus + Dolby Atmos"])
        // 期望的名字，和 App 从里面读出来的规格（MediaSpec 的几样，FileName.specs）
        let list: [(String, String, String)] = [
            (name("/m/Dune.2021.2160p.UHD.BluRay.REMUX.DV.HDR.HEVC.TrueHD.7.1.Atmos-X.mkv", [dv, atmos]), "Dune.2021.2160p.UHD.BluRay.REMUX.DV.HDR.HEVC.TrueHD.7.1.Atmos-X.mkv", "4K 杜比视界 HEVC 杜比全景声（TrueHD 7.1）"),
            (name("D:\\Films\\Dune (2021)\\Dune (2021).mkv", [dv, atmos]), "Dune (2021) 2160p DV HEVC TrueHD Atmos 7.1.mkv", "4K 杜比视界 HEVC 杜比全景声（TrueHD 7.1）"),
            (name(nil, [dv, atmos], ["Container": "mkv"]), "沙丘 (2021) 2160p DV HEVC TrueHD Atmos 7.1.mkv", "4K 杜比视界 HEVC 杜比全景声（TrueHD 7.1）"),
            (name(nil, [hd, a("dts", 6, ["Profile": "DTS-HD MA"])], ["Container": "mkv", "Name": "1080p"]), "沙丘 (2021) 1080p H.264 DTS-HD MA 5.1.mkv", "1080p - H.264 DTS-HD MA 5.1"),
            (name("/m/a.mp4", [v("hevc", 3840, 2160, ["ExtendedVideoType": "DolbyVision", "ExtendedVideoSubType": "DoviProfile81"]), jocAtmos]), "a 2160p DV HEVC DDP5.1 Atmos.mp4", "4K 杜比视界 HEVC 杜比全景声（杜比数字+ 5.1）"),
            (name("/m/a.mkv", [v("hevc", 3840, 2160, ["VideoRangeType": "HDR10Plus"]), a("eac3", 6)]), "a 2160p HDR10+ HEVC DDP5.1.mkv", "4K HDR10+ HEVC 杜比数字+ 5.1"),
            (name("/m/a.mkv", [v("hevc", 3840, 2160, ["VideoRange": "HDR 10"]), a("ac3", 6)]), "a 2160p HDR HEVC DD5.1.mkv", "4K HDR10 HEVC 杜比数字 5.1"),
            (name("/m/a.mkv", [v("hevc", 1920, 1080, ["VideoRangeType": "HLG"]), a("aac", 2)]), "a 1080p HLG HEVC AAC 2.0.mkv", "1080p HLG HEVC AAC 2.0"),
            (name("/m/a.mkv", [v("av1", 7680, 4320), a("opus", 2)]), "a 4320p AV1 Opus 2.0.mkv", "8K - AV1 Opus 2.0"),
            (name("/m/a.mkv", [hd, a("dts", 8, ["Profile": "DTS-HD MA + DTS:X"]), a("ac3", 6)]), "a 1080p H.264 DTS-X 7.1.mkv", "1080p - H.264 DTS:X 7.1"),
            (name("/m/a.mkv", [hd, a("ac3", 6), a("flac", 2)]), "a 1080p H.264 FLAC 2.0.mkv", "1080p - H.264 FLAC 2.0"),
            // 名字里已经有的不再补；只差「Atmos」的补它
            (name("/m/Film.4K.WEB-DL.DDP5.1.H265.mkv", [v("hevc", 3840, 2160), jocAtmos]), "Film.4K.WEB-DL.DDP5.1.H265 Atmos.mkv", "4K - HEVC 杜比全景声（杜比数字+ 5.1）"),
            (name("/m/竖着拍的.mov", [v("h264", 1080, 1920)]), "竖着拍的 1080p H.264.mov", "1080p - H.264 -"),
            // 没有意义的名字：换成片名
            (name("/m/Dune/BDMV/index.bdmv", [hd], ["Container": "m2ts", "VideoType": "BluRay"]), "沙丘 (2021) 1080p H.264.m2ts", "1080p - H.264 -"),
            (name("https://pan.example.com/d/12345?sign=abc", [hd], ["Container": "strm", "Name": "沙丘 (2021) 国语", "IsRemote": true]), "沙丘 (2021) 国语 1080p H.264.strm", "1080p - H.264 -"),
            (name(nil, [], label: "", year: nil), ".mkv", "- - - -"),
        ]
        for (got, want, spec) in list {
            same(got, want, "文件名")
            let s = MediaSpec(name: want)
            same([s.resolution, s.range, s.video, s.audio].map { $0 ?? "-" }.joined(separator: " "), spec, "从名字里读出来的规格 \(want)")
        }
        ok(FileName.specs("沙丘 (2021) 2160p DV HEVC TrueHD Atmos 7.1.mkv").starts(with: ["4K", "杜比视界"]) && FileName.year("沙丘 (2021) 2160p.mkv") == 2021 && FileName.title("沙丘 (2021) 2160p DV.mkv") == "沙丘", "片库认得出拼的名字")
        ok(name("/m/" + String(repeating: "长", count: 5000) + ".mkv", []).count < 300, "长得离谱的名字")

        func box(_ o: JSON) -> String { (decoded(o) as EmbySource?).map { EmbyNaming.container($0) } ?? "" }
        same([box(["Container": "mov,mp4,m4a,3gp,3g2,mj2"]), box(["Container": "matroska"]), box(["Path": "/a.MKV", "Container": "mp4"]), box(["Container": "../../etc"]), box(["Container": "strm", "IsRemote": true]),
              box(["Path": "/a/Film.2021", "Container": "mpegts"]), box(["VideoType": "Iso", "Path": "/a.iso"]), box(["VideoType": "Dvd", "Container": "dvd"])], ["mp4", "mkv", "mkv", "mkv", "strm", "ts", "iso", "vob"], "封装")

        func title(_ s: String, _ y: Int? = nil) -> String { let t = EmbyNaming.title(s, year: y); return "\(t.title)|\(t.year.map(String.init) ?? "-")" }
        same([title("沙丘", 2021), title("Dune (2021) [tmdbid-438631]"), title("Dune.Part.Two.2024", 2024), title("S.W.A.T."), title("1917 (2019)"), title("(500) Days of Summer (2009)", 2009), title("Film (1999)", 2001), title("(2019)"), title("流浪地球（2019）"), title("")],
             ["沙丘|2021", "Dune|2021", "Dune Part Two 2024|2024", "S.W.A.T.|-", "1917|2019", "(500) Days of Summer|2009", "Film (1999)|2001", "(2019)|-", "流浪地球|2019", "|-"], "片名")
        same([EmbyNaming.tmdb(in: "/m/Dune {tmdb-438631}/a.mkv"), EmbyNaming.tmdb(in: "/m/Dune [tmdbid=12]/a.mkv"), EmbyNaming.tmdb(in: "/m/Dune (tmdb 5)/a.mkv"), EmbyNaming.tmdb(in: "/m/tmdb/5.mkv"), EmbyNaming.tmdb(in: nil)], [438631, 12, 5, nil, nil], "文件夹名里的编号")
        same([EmbyNaming.year(in: "/tv/Dark (2017)"), EmbyNaming.year(in: "D:\\tv\\Dark (2017).mkv"), EmbyNaming.year(in: "/tv/Dark"), EmbyNaming.year(in: nil)], [2017, 2017, nil, nil], "文件夹名里的年份")

        func lang(_ c: String?, _ h: String?...) -> String { EmbyNaming.language(c, hints: h) ?? "-" }
        same([lang("eng"), lang("chi"), lang("zho", "简体中文"), lang("chi", "繁體"), lang("zh-CN"), lang("zh-TW"), lang("chs"), lang("zh-Hant-HK"), lang("chi", nil, ".cht"), lang("yue"), lang("jpn"), lang("pt-BR"), lang("pt_br"), lang("fil")],
             ["en", "zh", "zh-Hans", "zh-Hant", "zh-Hans", "zh-Hant", "zh-Hans", "zh-Hant", "zh-Hant", "yue", "ja", "pt-BR", "pt-BR", "fil"], "语言代码")
        same([lang(nil, "简体&英文"), lang("简体&英文"), lang("und", "English SDH"), lang(nil, ".zh-CN"), lang(nil, "中英双语"), lang(nil, "Commentary"), lang("", nil), lang(nil, "The Cat"), lang("mul", ".jpn")],
             ["zh-Hans", "zh-Hans", "en", "zh-Hans", "zh", "-", "-", "-", "ja"], "从标题、文件名里认")
        same([EmbyNaming.label("简体&英文"), EmbyNaming.label("chs"), EmbyNaming.label(".zh-CN.forced"), EmbyNaming.label("English"), EmbyNaming.label("导演评论"), EmbyNaming.label("Commentary by Denis"), EmbyNaming.label(nil)],
             ["简体&英文", nil, nil, nil, "导演评论", "Commentary by Denis", nil], "字幕自己的名字")
    }

    // MARK: 取流

    private static func streams() async {
        let video: [JSON] = [["Type": "Video", "Codec": "hevc", "Index": 0]]
        func source(_ more: JSON = [:]) -> JSON {
            more.merging(["Id": "src", "Path": "/m/a.mkv", "Container": "mkv", "Size": 123_456, "RunTimeTicks": 600_000_000, "SupportsDirectPlay": true, "MediaStreams": video]) { a, _ in a }
        }
        let hls = "/videos/1/master.m3u8?api_key=TOKEN&PlaySessionId=hls1"
        /// a：问原文件的回应；b：问转码的
        func run(_ kind: ExternalKind, _ a: JSON?, _ b: JSON?, file: ExternalFile = ExternalFile(key: "1", name: "a.mkv", size: 123_456, container: "mkv", item: "1", source: "src"), base: String? = nil,
                 more: ((Fake.Ask) -> Fake.Reply?)? = nil) async -> (stream: ExternalStream?, error: String, fake: Fake) {
            let f = Fake { q in
                if let r = more?(q) { return r }
                guard q.line.hasSuffix("/PlaybackInfo") else { return nil }
                return (q.isConverted ? b : a).map { Fake.Reply($0) } ?? Fake.Reply("error", 500)
            }
            var got: ExternalStream?
            let e = await trap { got = try await client(kind, f, base: base).stream(file) }
            return (got, e, f)
        }
        func info(_ s: JSON) -> JSON { ["MediaSources": [s], "PlaySessionId": "play1"] }
        let direct = "/videos/1/original.mkv?MediaSourceId=src&api_key=TOKEN", nas = "http://nas.local:8096"

        var r = await run(.emby, info(source(["DirectStreamUrl": direct, "ItemId": "1"])), info(source(["TranscodingUrl": hls])))
        ok(r.stream?.url?.absoluteString == nas + "/emby" + direct && r.stream?.transcode?.absoluteString == nas + "/emby" + hls, "服务器写的地址前面补上 /emby", r.stream as Any)
        ok(r.stream?.playSession == "play1" && r.stream?.duration == 60 && r.stream?.size == 123_456 && r.stream?.item == "1" && r.stream?.source == "src" && r.stream?.headers["X-Emby-Token"] == "TOKEN", "取流的几样", r.stream as Any)
        let asks = r.fake.asks, plain = asks.first { !$0.isConverted }?.body ?? [:], conv = asks.first { $0.isConverted }?.body ?? [:]
        ok(asks.count == 2 && r.fake.peak <= 2 && plain["SubtitleStreamIndex"] as? Int == -1 && conv["SubtitleStreamIndex"] as? Int == -1 && plain["MediaSourceId"] as? String == "src" && plain["UserId"] as? String == "USER", "问的两句", plain)
        ok(((conv["DeviceProfile"] as? JSON)?["DirectPlayProfiles"] as? [Any])?.isEmpty == true && conv["EnableDirectPlay"] as? Bool == false && ((plain["DeviceProfile"] as? JSON)?["TranscodingProfiles"] as? [Any])?.isEmpty == true, "一句要原文件，一句要转码")

        r = await run(.emby, info(source(["DirectStreamUrl": "/emby" + direct])), nil)
        ok(r.stream?.url?.absoluteString == nas + "/emby" + direct && r.stream?.transcode == nil, "已经带着前缀的不重复；转码那句报错就当不给转", r.stream as Any)
        r = await run(.emby, info(source(["DirectStreamUrl": "https://pan.example.com/f?sign=1"])), info(source(["TranscodingUrl": hls])))
        ok(r.stream?.url?.host == "pan.example.com" && r.stream?.headers == [:], "指到别的主机：不带令牌", r.stream as Any)
        ok(r.stream?.transcode?.host == "nas.local" && r.stream?.access["X-Emby-Token"] == "TOKEN", "原文件指到别的主机：转码、字幕还在服务器上，照样带令牌", r.stream as Any)
        r = await run(.emby, info(source(["DirectStreamUrl": "HTTP://NAS.local:8096/emby/videos/1/original.mkv"])), nil)
        ok(r.stream?.headers.isEmpty == false, "同一台服务器的完整地址：带令牌", r.stream as Any)
        r = await run(.emby, info(source(["DirectStreamUrl": "file:///etc/passwd"])), nil)
        same(r.stream?.url?.absoluteString, nas + "/emby/Videos/1/stream.mkv?static=true&mediaSourceId=src", "别的协议不要，自己拼")
        r = await run(.jellyfin, info(source()), info(source(["TranscodingUrl": "/jf" + hls])), base: "https://m.example.com/jf")
        ok(r.stream?.url?.absoluteString == "https://m.example.com/jf/Videos/1/stream.mkv?static=true&mediaSourceId=src" && r.stream?.transcode?.absoluteString == "https://m.example.com/jf" + hls, "放在子目录里的", r.stream as Any)
        r = await run(.jellyfin, info(source()), info(source(["TranscodingUrl": "/videos/1/stream.mkv?x=1"])))
        ok(r.stream?.url != nil && r.stream?.transcode == nil, "转码给的不是 HLS：不要", r.stream as Any)

        let no: JSON = ["SupportsDirectPlay": false, "SupportsDirectStream": false], can = info(source(["TranscodingUrl": hls]))
        r = await run(.jellyfin, info(source(no)), can)
        ok(r.stream?.url == nil && r.stream?.transcode != nil && r.stream?.headers.isEmpty == false, "不让直接取的：只有转码", r.stream as Any)
        r = await run(.jellyfin, info(source(no)), nil)
        ok(r.stream?.url != nil && r.stream?.transcode == nil, "两样都不给：还是试原文件")
        let disc: JSON = ["VideoType": "BluRay", "Container": "bluray", "Path": "/m/Dune"]
        r = await run(.jellyfin, info(source(disc)), can)
        ok(r.stream?.url == nil && r.stream?.transcode != nil && r.stream?.container == "m2ts", "蓝光文件夹：只有转码", r.stream as Any)
        r = await run(.jellyfin, info(source(disc)), nil)
        same(r.error, "unsupported m2ts", "蓝光文件夹，又不给转码")
        same((await run(.jellyfin, ["MediaSources": [Any](), "ErrorCode": "NotAllowed"], can)).error, "forbidden", "不许放")
        same((await run(.emby, ["MediaSources": [Any](), "ErrorCode": "RateLimitExceeded"], can)).error, "http 429", "同时放的太多")
        same((await run(.emby, ["MediaSources": [Any]()], can)).error, "not found", "那一份没了")

        // 条目没了：Emby 回 500，Jellyfin 10.8 回 400，要另外问一句
        for (kind, code, last) in [(ExternalKind.emby, 500, "http 500"), (.jellyfin, 400, "bad response")] {
            for here in [false, true] {
                let e = await run(kind, nil, nil) { q in q["Ids"] == "1" ? page(here ? [["Id": "1"]] : []) : q.line.hasSuffix("/PlaybackInfo") ? Fake.Reply("x", code) : nil }.error
                same(e, here ? last : "not found", "\(kind) 回 \(code)，条目\(here ? "还在" : "没了")")
            }
        }
        // 只有路径里的编号
        r = await run(.jellyfin, info(source(["Id": "v2"])), can, file: ExternalFile(key: "1~v2", name: "a.mkv", container: "mkv"))
        ok(r.stream?.source == "v2" && r.fake.asks.first?.line == "POST /Items/1/PlaybackInfo" && r.fake.asks.first?.body["MediaSourceId"] as? String == "v2" && r.fake.peak == 1, "只凭编号；不知道大小的一句一句问", r.fake.asks.map(\.line))
        r = await run(.emby, info(source(["Id": "mediasource_1", "ItemId": "1"])), can, file: ExternalFile(key: "1", name: "a.mkv", container: "mkv"))
        ok(r.stream?.source == "mediasource_1" && r.fake.asks.first?.body["MediaSourceId"] == nil && r.fake.asks.last?.body["MediaSourceId"] as? String == "mediasource_1", "Emby 只凭条目编号", r.fake.asks.map(\.body))

        // .strm：看服务器转手时认不认 Range
        let strm = source(["Protocol": "Http", "IsRemote": true, "Path": "https://pan.example.com/d/a.mkv", "Size": 40]), file = ExternalFile(key: "1", name: "a.mkv", container: "mkv", item: "1", source: "src")
        func remote(_ s: JSON, _ mine: Int, _ there: Int) async -> (ExternalStream?, Fake) {
            let r = await run(.jellyfin, info(s), can, file: file) { q in q.url.host == "pan.example.com" ? Fake.Reply("ab", there) : q.line == "GET /Videos/1/stream.mkv" ? Fake.Reply("ab", mine) : nil }
            return (r.stream, r.fake)
        }
        var (s, f) = await remote(strm, 206, 206)
        ok(s?.url?.host == "nas.local" && s?.size == nil && !f.asks.contains { $0.url.host == "pan.example.com" }, ".strm：服务器认的就走服务器；小文本文件的大小不算", s as Any)
        (s, f) = await remote(strm, 200, 206)
        ok(s?.url?.absoluteString == "https://pan.example.com/d/a.mkv" && s?.headers == [:] && f.asks.filter { $0.url.host == "pan.example.com" }.allSatisfy { $0.headers["Authorization"] == nil && $0.headers["Range"] == "bytes=0-1" }, ".strm：不认的直接去它指的地方，不带令牌", s as Any)
        (s, f) = await remote(strm, 200, 403)
        ok(s?.url?.host == "nas.local" && s?.headers.isEmpty == false, ".strm：两边都不行还走服务器")
        (s, f) = await remote(strm.merging(["MediaStreams": [["Type": "Video", "Codec": "mpeg2video"]]]) { $1 }, 200, 206)
        ok(s?.url?.host == "nas.local" && s?.headers.isEmpty == false, ".strm：反正要转码的不去别处")
    }

    // MARK: 字幕

    private static func subtitles() async {
        func t(_ i: Int, _ codec: String, _ more: JSON = [:]) -> JSON { more.merging(["Type": "Subtitle", "Codec": codec, "Index": i]) { a, _ in a } }
        let film = "/m/Film.2021.mkv", out: JSON = ["IsExternal": true]
        func ext(_ i: Int, _ codec: String, _ tail: String, _ more: JSON = [:]) -> JSON { t(i, codec, out.merging(["Path": "/m/Film.2021" + tail]) { a, _ in a }.merging(more) { $1 }) }
        let tracks: [JSON] = [
            ["Type": "Video", "Codec": "h264", "Index": 0], t(1, "subrip", ["Language": "eng", "IsDefault": true]), t(2, "PGSSUB", ["Language": "chi"]), t(3, "ass", ["Language": "chi", "Title": "简体中文"]), t(4, "mov_text"), t(5, "dvd_subtitle"),
            t(6, "ttml", ["IsTextSubtitleStream": true]), ext(7, "ass", ".简体&英文.ass"), ext(8, "srt", ".zh-CN.forced.srt", ["Language": "chi", "IsForced": true]), ext(9, "srt", ".srt"), ext(10, "sup", ".sup"), t(-1, "srt", out),
            ext(12, "webvtt", ".commentary.vtt", ["Title": "导演评论", "Language": "eng"]), ["Type": "Subtitle", "Codec": "srt"],
        ]
        let f = Fake { q in Fake.Reply(["MediaSources": [["Id": "s/1", "Path": film, "Container": "mkv", "SupportsDirectPlay": true, "MediaStreams": tracks] as JSON]]) }
        let s = try? await client(.jellyfin, f).stream(ExternalFile(key: "1", name: "a.mkv", size: 5, container: "mkv", item: "1", source: "s/1"))
        same(s?.subtitles.map { "\($0.url.lastPathComponent) \($0.url.pathComponents.dropLast(2).last ?? "") \($0.lang ?? "-") \($0.name ?? "-")\($0.forced ? " 强制" : "")\($0.isDefault ? " 默认" : "")\($0.isEmbedded ? " 内封" : "")" },
             ["Stream.ass 7 zh-Hans 简体&英文", "Stream.srt 8 zh-Hans - 强制", "Stream.srt 9 - -", "Stream.vtt 12 en 导演评论", "Stream.srt 1 en - 默认 内封", "Stream.ass 3 zh-Hans 简体中文 内封", "Stream.srt 4 - - 内封", "Stream.srt 6 - - 内封"],
             "外挂的在前，图形的不要")
        same(s?.subtitles.first?.url.absoluteString, "http://nas.local:8096/Videos/1/s%2F1/Subtitles/7/0/Stream.ass", "字幕的地址")
        same(s?.subtitles.map(\.ext), ["ass", "srt", "srt", "vtt", "srt", "ass", "srt", "srt"], "按原来的格式要")
    }

    // MARK: 分段列表

    private static func lists() {
        func list(_ n: Int, _ ext: String, map: Bool = true, end: Bool = true, at: String = "hls1/main/") -> String {
            "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:7\n" + (map ? "#EXT-X-MAP:URI=\"\(at)init.mp4?PlaySessionId=a\"\n" : "")
                + (0..<n).map { "#EXTINF:6.0000, nodesc\n\(at)\($0).\(ext)?PlaySessionId=a\n" }.joined() + (end ? "#EXT-X-ENDLIST\n" : "")
        }
        same(EmbyClient.trimmed(list(4, "m4s")), list(3, "m4s"), "Emby 的 fMP4：去掉最后一段，别的一字不动")
        same(EmbyClient.trimmed(list(4, "m4s", at: "/e/t1/h/emby/videos/47/hls1/main/")), list(3, "m4s", at: "/e/t1/h/emby/videos/47/hls1/main/"), "地址换成本机的以后也认得")
        same(EmbyClient.trimmed(list(4, "m4s").replacingOccurrences(of: "\n", with: "\r\n")), list(3, "m4s"), "回车换行的列表")
        for (l, name) in [(list(4, "mp4"), "Jellyfin 的 fMP4"), (list(4, "ts", map: false), "TS"), (list(4, "m4s", end: false), "还在往下长的列表"), (list(1, "m4s"), "只有一段的"),
                          (list(0, "m4s"), "没有分段的"), ("", "空的"), ("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nmain.m3u8?a=b.m4s\n", "主列表"),
                          ("#EXTM3U\n#EXT-X-MAP:URI=\"i.mp4\"\n#EXTINF:6,\n0.m4s\n1.m4s\n#EXT-X-ENDLIST\n", "写得不对的（一段没有时长）")] {
            same(EmbyClient.trimmed(l), l, "原样回来：\(name)")
        }
    }

    // MARK: 分段里的时间

    /// 拼最小的 fMP4：只有用得着的那几个盒子
    private enum MP4 {
        static func be<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.bigEndian) { Array($0) } }
        static func box(_ t: String, _ body: [UInt8]) -> [UInt8] { be(UInt32(body.count + 8)) + Array(t.utf8) + body }

        /// empty：开头空着多少毫秒；media：从媒体的哪一刻起
        static func head(_ tracks: [(id: UInt32, scale: UInt32, empty: UInt32, media: Int32)]) -> Data {
            let zero = [UInt8](repeating: 0, count: 12)
            let traks = tracks.map { t -> [UInt8] in
                let edits = (t.empty > 0 ? be(t.empty) + be(Int32(-1)) + be(UInt32(0x10000)) : []) + be(UInt32(0)) + be(t.media) + be(UInt32(0x10000))
                return box("trak", box("tkhd", zero + be(t.id) + zero) + box("edts", box("elst", be(UInt32(0)) + be(UInt32(t.empty > 0 ? 2 : 1)) + edits))
                    + box("mdia", box("mdhd", zero + be(t.scale) + zero) + box("hdlr", zero)))
            }
            return Data(box("ftyp", Array("iso5".utf8)) + box("moov", box("mvhd", zero + be(UInt32(1000)) + zero) + traks.flatMap { $0 }))
        }

        static func part(_ times: [(UInt32, Int64)], wide: Bool = true, rounds: Int = 1, step: Int64 = 0, body: Int = 3000) -> Data {
            func n(_ v: Int64) -> [UInt8] { wide ? be(v) : be(UInt32(v)) }
            let v: [UInt8] = [wide ? 1 : 0, 0, 0, 0]
            var out = box("styp", Array("msdh".utf8))
            for r in 0..<rounds {
                let at = Int64(r) * step
                for (id, t) in times { out += box("sidx", v + be(id) + be(UInt32(1000)) + n(max(t, 0) + at) + n(0) + be(UInt32(1)) + zero(12)) }
                out += box("moof", box("mfhd", zero(8)) + times.flatMap { box("traf", box("tfhd", zero(4) + be($0.0)) + box("tfdt", v + n($0.1 + at)) + box("trun", zero(40))) })
                out += box("mdat", (0..<body).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ r) })
            }
            return Data(out)
        }

        static func zero(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }

        /// 每条轨的编辑列表：各条从媒体的哪一刻起（-1 是空着）。大小对不上的给 nil
        static func edits(_ d: Data) -> [[Int32]]? {
            let b = [UInt8](d)
            func u(_ i: Int) -> Int { b[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) } }
            return b.indices.dropLast(16).filter { Array(b[$0..<($0 + 4)]) == Array("elst".utf8) }.reduce([] as [[Int32]]?) { out, i in
                let n = u(i + 8), size = u(i - 4), end = i - 4 + size
                guard size == 16 + n * 12, u(i - 12) == size + 8, end + 8 <= b.count else { return nil }
                return out.map { $0 + [(0..<n).map { Int32(truncatingIfNeeded: u(i + 12 + $0 * 12 + 4)) }] }
            }
        }

        /// 里面写着的时间：（tfdt，sidx 的最早时间）
        static func times(_ d: Data) -> (tfdt: [Int64], sidx: [Int64]) {
            let b = [UInt8](d)
            func read(_ t: String, _ skip: Int) -> [Int64] {
                b.indices.dropLast(24).filter { Array(b[$0..<($0 + 4)]) == Array(t.utf8) }.map { i in
                    let at = i + 8 + skip, n = b[i + 4] == 1 ? 8 : 4
                    return b[at..<(at + n)].reduce(Int64(0)) { $0 << 8 | Int64($1) }
                }
            }
            return (read("tfdt", 0), read("sidx", 8))
        }
    }

    /// 服务器这一刻的 init.mp4
    private final class Tap: @unchecked Sendable {
        /// later：第二次起换成这一份
        var now: Data?, later: Data?, asked = 0
        init(_ d: Data?) { now = d }
        func get(_ u: URL) throws -> Data {
            asked += 1
            if asked > 1, let later { now = later }
            if let now { return now }
            throw ExternalError.unreachable
        }
    }

    private static func fragments() async {
        let at = URL(string: "http://nas:8096/emby/videos/47/main.m3u8?api_key=k")!
        @Sendable func url(_ name: String) -> URL { URL(string: "http://nas:8096/emby/videos/47/hls1/main/\(name)?PlaySessionId=a")! }
        @Sendable func text(_ ext: String, _ n: Int = 100) -> String {
            "#EXTM3U\n#EXT-X-MAP:URI=\"hls1/main/init.mp4?PlaySessionId=a&api_key=k\"\n" + (0..<n).map { "#EXTINF:6.0000, nodesc\nhls1/main/\($0).\(ext)?PlaySessionId=a&api_key=k\n" }.joined() + "#EXT-X-ENDLIST\n"
        }
        /// 一个回应喂进去（一截 n 个字节），回来的拼起来
        @Sendable func pass(_ f: EmbyFragments, _ u: URL, _ d: Data, _ tap: Tap, _ n: Int = 1 << 20) async -> Data {
            guard let x = f.filter(u, fetch: { try tap.get($0) }) else { return d }
            var out = Data(), i = 0
            while i < d.count { out += await x.feed(d.subdata(in: i..<min(d.count, i + n))); i += n }
            return out + x.finish()
        }
        let zero = MP4.head([(1, 24_000, 0, 1992), (2, 48_000, 0, 256)])
        /// 播放器先要了 init 的
        func ready(_ ext: String = "m4s", _ tap: Tap) async -> EmbyFragments {
            let f = EmbyFragments()
            f.patience = 0.001
            _ = f.list(text(ext), at: at)
            _ = await pass(f, url("init.mp4"), zero, tap)
            return f
        }

        // 列表和 init
        var tap = Tap(zero), f = EmbyFragments()
        same(f.list(text("m4s"), at: at), text("m4s", 99), "列表：Emby 的去掉最后一段")
        same(EmbyFragments().list(text("mp4"), at: at), text("mp4"), "列表：Jellyfin 的一字不动")
        ok(f.header(url("init.mp4")) == nil, "init 还没来过")
        same(await pass(f, url("init.mp4"), zero, tap, 7), zero, "init 原样过去")
        same(f.header(url("init.mp4")), zero, "再要 init 给头一份，地址里有没有令牌都认得")
        tap = Tap(MP4.head([(1, 24_000, 364_359, 1992), (2, 48_000, 364_147, 0)]))
        ok(f.filter(url("99.m4s"), fetch: { try tap.get($0) }) == nil && f.filter(url("5.ts"), fetch: { try tap.get($0) }) == nil, "列表里没有的不管")

        // 跳到第 61 段：时间从 0 算起的
        let first = MP4.part([(1, 0), (2, 0)])
        same(await pass(f, url("0.m4s"), first, tap), first, "头一段不动")
        same(tap.asked, 0, "头一段不用再要 init")
        // 画面 364.359 秒，声音 364.147 秒；播放器手里那份 init 让声音少 256
        let v = Int64(364.359 * 24_000), a = Int64((364.147 * 48_000).rounded()) + 256
        var got = await pass(f, url("61.m4s"), first, tap)
        same(MP4.times(got).tfdt, [v, a], "跳过去的那一段：声音和画面各加各的")
        same(MP4.times(got).sidx, [v, a], "sidx 里的一起改")
        ok(got.count == first.count && zip(got, first).filter { $0 != $1 }.count <= 32, "别的字节不动，总长不变")
        same(tap.asked, 1, "再要了一次 init")
        got = await pass(f, url("62.m4s"), MP4.part([(1, 141_120), (2, 288_768)]), tap)
        same(MP4.times(got).tfdt, [v + 141_120, a + 288_768], "同一次的下一段接着加")
        same(tap.asked, 1, "同一次的不再要 init")
        tap.now = MP4.head([(1, 24_000, 118_117, 1992), (2, 48_000, 117_906, 0)])
        got = await pass(f, url("20.m4s"), first, tap)
        same(MP4.times(got).tfdt, [Int64(118.117 * 24_000), Int64((117.906 * 48_000).rounded()) + 256], "再跳一次，照新的来")
        got = await pass(f, url("63.m4s"), MP4.part([(1, 285_216), (2, 576_000)]), tap)
        same(MP4.times(got).tfdt, [v + 285_216, a + 576_000], "前一次的还认得")
        same(tap.asked, 2, "一共又要了两次")

        // 怎么切着到都一样
        tap.now = MP4.head([(1, 24_000, 364_359, 1992), (2, 48_000, 364_147, 0)])
        let two = MP4.part([(1, 0), (2, 0)], rounds: 3, step: 48_000), whole = await pass(await ready("m4s", tap), url("61.m4s"), two, tap)
        same(MP4.times(whole).tfdt, [v, a, v + 48_000, a + 48_000, v + 96_000, a + 96_000], "一段里有几个 moof 的都改")
        for n in [1, 3, 8, 100, 257, 4096] { same(await pass(await ready("m4s", tap), url("61.m4s"), two, tap, n), whole, "一次到 \(n) 个字节") }
        got = await pass(await ready("m4s", tap), url("61.m4s"), MP4.part([(1, 0), (2, 0)], wide: false), tap)
        same(MP4.times(got).tfdt, [v, a], "32 位的时间")
        got = await pass(await ready("mp4", tap), url("61.mp4"), first, tap)
        same(MP4.times(got).tfdt, [v, a], "Jellyfin 老版本的一样")

        // 时间本来就对的：只是从早一点的关键帧切起
        tap = Tap(zero)
        f = await ready("mp4", tap)
        let right = MP4.part([(1, Int64(361.2 * 24_000)), (2, Int64(361.2 * 48_000))])
        same(await pass(f, url("61.mp4"), right, tap), right, "时间对的不动")
        let next = MP4.part([(1, Int64(367.2 * 24_000)), (2, Int64(367.2 * 48_000))])
        same(await pass(f, url("62.mp4"), next, tap), next, "时间对的不动（下一段）")
        same(tap.asked, 1, "看明白了就不再问")
        let minus = MP4.part([(1, 0), (2, -256)])
        same(await pass(f, url("0.mp4"), minus, tap), minus, "时间写成负的（Jellyfin 12）")

        // init 要不来、里面没写
        for (name, d) in [("要不来", nil), ("里面没写起点", zero), ("是别的一次的", MP4.head([(1, 24_000, 900_000, 1992), (2, 48_000, 900_000, 0)]))] as [(String, Data?)] {
            tap = Tap(d)
            f = await ready("m4s", tap)
            got = await pass(f, url("61.m4s"), first, tap)
            same(MP4.times(got).tfdt, [Int64(366 * 24_000), Int64(366 * 48_000)], "init \(name)：按列表里的来")
            // 差得不多：可能是它自己切早了，不敢动；init 里写着别的起点的，说明它是从 0 算的
            got = await pass(f, url("3.m4s"), first, tap)
            same(MP4.times(got).tfdt, name == "是别的一次的" ? [18 * 24_000, 18 * 48_000] : [0, 0], "init \(name)：差得不多的")
        }
        tap = Tap(MP4.head([(1, 24_000, 364_359, 1992), (2, 48_000, 0, 0)]))
        got = await pass(await ready("m4s", tap), url("61.m4s"), first, tap)
        same(MP4.times(got).tfdt, [v, Int64((364.359 * 48_000).rounded())], "有一条轨没写起点：跟着画面走")

        // 刚重起时拿到的还是前一次的：过一会儿再看
        tap = Tap(MP4.head([(1, 24_000, 900_000, 1992), (2, 48_000, 900_000, 0)]))
        tap.later = MP4.head([(1, 24_000, 364_359, 1992), (2, 48_000, 364_147, 0)])
        got = await pass(await ready("m4s", tap), url("61.m4s"), first, tap)
        ok(MP4.times(got).tfdt == [v, a] && tap.asked == 2, "init 晚一点才换成这一次的", tap.asked)
        // 播放器跳走了的那一段：看来的不记下
        tap = Tap(MP4.head([(1, 24_000, 118_117, 1992), (2, 48_000, 117_906, 0)]))
        f = await ready("m4s", tap)
        let left = f, late1 = tap
        let gone = Task { await pass(left, url("61.m4s"), first, late1) }
        gone.cancel()
        same(await gone.value.count, first.count, "跳走了的那一段")
        got = await pass(f, url("61.m4s"), first, Tap(MP4.head([(1, 24_000, 364_359, 1992), (2, 48_000, 364_147, 0)])))
        same(MP4.times(got).tfdt, [v, a], "再跳回来，按这一次的来")

        // 续播：init 和半中间的一段前后脚要，头一份 init 里就写着那一次的起点
        f = EmbyFragments()
        _ = f.list(text("m4s"), at: at)
        let late = MP4.head([(1, 24_000, 364_359, 1992), (2, 48_000, 364_147, 0)]), g = f, x = Tap(late)
        async let waiting = pass(g, url("61.m4s"), first, x)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let plain = await pass(f, url("init.mp4"), late, x, 100)
        ok(plain.count == late.count && plain != late && f.header(url("init.mp4")) == plain, "init 里的起点去掉，总长不变")
        same(MP4.edits(plain), [[1992], [0]], "去掉以后只剩从哪儿起的那一条")
        // 播放器手里的那份 init 不让声音少 256 了
        same(MP4.times(await waiting).tfdt, [v, a - 256], "init 晚一步到的等它")
        x.now = MP4.head([(1, 24_000, 118_117, 1992), (2, 48_000, 117_906, 0)])
        got = await pass(f, url("20.m4s"), first, x)
        same(MP4.times(got).tfdt, [Int64(118.117 * 24_000), Int64((117.906 * 48_000).rounded())], "续播以后往回跳")

        // 要一段之前等 init 到手
        let h = EmbyFragments(), y = Tap(zero)
        _ = h.list(text("m4s"), at: at)
        let t0 = Date()
        await h.turn(url("5.ts"))
        ok(Date().timeIntervalSince(t0) < 0.04, "不认得的地址不等")
        async let turn: Void = h.turn(url("61.m4s"))
        try? await Task.sleep(nanoseconds: 200_000_000)
        _ = await pass(h, url("init.mp4"), zero, y)
        await turn
        let waited = Date().timeIntervalSince(t0)
        ok(waited > 0.19 && waited < 2, "init 没到手时先等着", waited)
        let quick = Date()
        await h.turn(url("62.m4s"))
        ok(Date().timeIntervalSince(quick) < 0.04, "到手以后不等")
        let stop = Task { () -> Double in let t = Date(), z = EmbyFragments(); _ = z.list(text("m4s"), at: at); await z.turn(url("3.m4s")); return Date().timeIntervalSince(t) }
        stop.cancel()
        ok(await stop.value < 1, "取消了就不等了")
        let odd = EmbyFragments(), t1 = Date()
        _ = odd.list(text("m4s"), at: at)
        same(await pass(odd, url("init.mp4"), Data("not a header".utf8), y), Data("not a header".utf8), "看不懂的 init 原样过")
        await odd.turn(url("61.m4s"))
        same(await pass(odd, url("61.m4s"), first, Tap(late)), first, "看不懂 init 的，分段原样过")
        ok(odd.header(url("init.mp4")) == nil && Date().timeIntervalSince(t1) < 1, "看不懂的 init 不用再等", Date().timeIntervalSince(t1))
        _ = await pass(odd, url("init.mp4"), zero, y)
        ok(odd.header(url("init.mp4")) != nil, "后来拿到看得懂的就换上")
        // 没有人在要 init 的只等 3 秒；有人在要就等到有结果
        let idle = EmbyFragments(), busy = EmbyFragments(), t2 = Date()
        _ = idle.list(text("m4s"), at: at)
        _ = busy.list(text("m4s"), at: at)
        ok(idle.whole(url("init.mp4")) && idle.whole(url("61.m4s")) && !idle.whole(url("5.ts")), "init 和它的分段要整份的，别的不用")
        await busy.turn(url("init.mp4"))
        async let nobody: Double = { await idle.turn(url("61.m4s")); return Date().timeIntervalSince(t2) }()
        async let someone: Double = { await busy.turn(url("61.m4s")); return Date().timeIntervalSince(t2) }()
        try? await Task.sleep(nanoseconds: 3_800_000_000)
        busy.done(url("init.mp4"))
        let waits = await (nobody, someone)
        ok(waits.0 > 2.9 && waits.0 < 3.8 && waits.1 > 3.8 && waits.1 < 8, "没有人在要 init 的只等 3 秒", waits)

        // 乱的：不崩，长度不变，一截一截喂的和整个喂的一样
        var seed: UInt64 = 7
        func roll(_ n: Int) -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int(seed >> 33) % n }
        tap = Tap(late)
        var bad = 0
        for i in 0..<500 {
            var d = MP4.part([(1, 0), (2, 0)], wide: i % 2 == 0, rounds: 1 + i % 2, body: 200)
            for _ in 0..<(1 + roll(6)) { d[roll(min(d.count, i % 3 == 0 ? 60 : d.count))] = UInt8(roll(256)) }
            if i % 5 == 0 { d = d.prefix(roll(d.count)) }
            let one = await pass(await ready("m4s", tap), url("61.m4s"), d, tap), other = await pass(await ready("m4s", tap), url("61.m4s"), d, tap, 1 + roll(90))
            if one.count != d.count || one != other { bad += 1 }
        }
        same(bad, 0, "500 份改坏了的分段")
        bad = 0
        for i in 0..<500 {
            var h = late
            for _ in 0..<(1 + roll(8)) { h[roll(h.count)] = UInt8(roll(256)) }
            if i % 4 == 0 { h = h.prefix(roll(h.count)) }
            let t = Tap(h), g = EmbyFragments()
            g.patience = 0.001
            _ = g.list(text("m4s"), at: at)
            _ = await pass(g, url("init.mp4"), i % 2 == 0 ? h : zero, t)
            if g.header(url("init.mp4")) != nil, await pass(g, url("61.m4s"), first, t).count != first.count { bad += 1 }
        }
        same(bad, 0, "500 份改坏了的 init")
    }

    // MARK: 报进度

    private static func reports() async {
        let url = URL(string: "http://nas.local:8096/Videos/1/stream.mkv"), hls = URL(string: "http://nas.local:8096/videos/1/master.m3u8?ApiKey=TOKEN&PlaySessionId=hls1")
        func say(_ kind: ExternalKind, _ e: EmbyClient.PlaybackEvent, _ at: Double, paused: Bool = false, converted: Bool = false, status: Int = 204) async -> [Fake.Ask] {
            let f = Fake { _ in Fake.Reply("", status) }
            await client(kind, f).report(e, stream: ExternalStream(url: converted ? nil : url, container: "mkv", transcode: hls, playSession: "play1", item: "1", source: "s"), position: at, paused: paused)
            return f.asks
        }
        func text(_ v: JSON) -> String { (try? JSONSerialization.data(withJSONObject: v, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        func has(_ a: Fake.Ask?, _ want: JSON) -> Bool { a.map { text($0.body) == text(want) } ?? false }
        var a = await say(.jellyfin, .started, 0)
        ok(a.count == 1 && a[0].line == "POST /Sessions/Playing" && has(a[0], ["ItemId": "1", "MediaSourceId": "s", "PlaySessionId": "play1", "PlayMethod": "DirectPlay", "PositionTicks": 0, "IsPaused": false, "CanSeek": true]), "开始放", a.first?.body ?? "")
        a = await say(.emby, .progress, 131.5, paused: true)
        ok(a.count == 1 && a[0].line == "POST /emby/Sessions/Playing/Progress" && has(a[0], ["ItemId": "1", "MediaSourceId": "s", "PlaySessionId": "play1", "PlayMethod": "DirectStream", "PositionTicks": 1_315_000_000, "IsPaused": true, "CanSeek": true]), "放到哪儿", a.first?.body ?? "")
        a = await say(.jellyfin, .progress, 0.4)
        ok(a.first?.body["PositionTicks"] == nil && a.first?.body["ItemId"] as? String == "1", "还没跳到上次的位置：不报 0", a.first?.body ?? "")
        a = await say(.jellyfin, .stopped, 0)
        ok(a.first?.line == "POST /Sessions/Playing/Stopped" && a.first?.body["Failed"] as? Bool == true, "没放起来就关了", a.first?.body ?? "")
        a = await say(.jellyfin, .stopped, 245, converted: true)
        ok(a.count == 2 && a[0].body["PlayMethod"] as? String == "Transcode" && a[0].body["PlaySessionId"] as? String == "hls1" && a[0].body["Failed"] == nil && a[1].line == "DELETE /Videos/ActiveEncodings"
            && a[1]["deviceId"] == "dev-1" && a[1]["playSessionId"] == "hls1", "放的是转码的那一份：停了就别转了", a.map(\.line))
        for v in [Double.nan, .infinity, -5, 1e300] {
            a = await say(.emby, .started, v)
            let t = (a.first?.body["PositionTicks"] as? NSNumber)?.int64Value ?? -1
            ok((0...100_000_000_000_000).contains(t), "离谱的位置 \(v)", t)
        }
        a = await say(.jellyfin, .stopped, 9, status: 500)
        ok(a.count == 2, "报不上去就算了")

        // 关播放器时任务已经取消了：照样要发出去
        let f = Fake { _ in Fake.Reply("", 204) }, c = client(.jellyfin, f), stream = ExternalStream(url: url, container: "mkv", item: "1", source: "s"), gate = Box(false)
        let job = Task { while !gate.value { await Task.yield() }; await c.report(.stopped, stream: stream, position: 60, paused: false) }
        job.cancel()
        gate.value = true
        await job.value
        same(f.asks.map(\.line), ["POST /Sessions/Playing/Stopped"], "任务取消了也发得出去")
        var out = c
        out.token = nil
        f.forget()
        await out.report(.started, stream: stream, position: 0, paused: false)
        ok(f.asks.isEmpty, "没登录就不报")
    }

    // MARK: 出错

    private static func errors() async {
        let show = ExternalShow(key: "a", title: "甲", seasons: []), season = ExternalSeason(number: 1, key: "s", count: 1, episodes: []), file = ExternalFile(key: "1", name: "a.mkv", size: 5, container: "mkv", item: "1", source: "1")
        for (code, want) in [(401, "sign-in"), (403, "forbidden"), (404, "not found"), (429, "http 429"), (503, "http 503"), (302, "bad response")] {
            let c = client(.jellyfin, Fake { q in q["Ids"] == "1" ? page([["Id": "1"]]) : Fake.Reply("x", code) })
            same([await trap { try await c.libraries() }, await trap { try await c.episodes(show: show, season: season) }, await trap { try await c.stream(file) }], [want, want, want], "状态 \(code)")
        }
        let web = client(.jellyfin, Fake { q in Fake.Reply("<html>") })
        same([await trap { try await web.libraries() }, await trap { try await web.episodes(show: show, season: season) }, await trap { try await web.catalog(roots: [], previous: nil, progress: nil) }], ["bad response", "bad response", "bad response"], "回的是网页")
        let gone = client(.emby, Fake { _ in throw URLError(.timedOut) }), stop = client(.emby, Fake { _ in throw URLError(.cancelled) }), odd = client(.emby, Fake { _ in throw ExternalError.localNetworkDenied })
        same([await trap { try await gone.libraries() }, await trap { try await stop.libraries() }, await trap { try await odd.libraries() }], ["unreachable", "cancelled", "local network denied"], "网络层的错")
        // 10.8 没有 /UserViews
        let old = Fake { $0.line == "GET /Users/USER/Views" ? page([["Id": "m", "Name": "电影", "CollectionType": "Movies", "Type": "CollectionFolder"], ["Id": "p", "Name": "播放列表", "Type": "ManualPlaylistsFolder"],
                                                                      ["Id": "b", "Name": "合集", "CollectionType": "boxsets"], ["Id": "l", "Name": "直播", "CollectionType": "livetv"], ["Id": "x", "Name": "混合", "CollectionType": NSNull()]]) : nil }
        same(try? await client(.jellyfin, old).libraries(), [ExternalRoot(id: "m", name: "电影", type: "movies"), ExternalRoot(id: "x", name: "混合", type: "mixed")], "老的 Jellyfin 的媒体库")
        let bad = client(.jellyfin, Fake { _ in nil }, base: "http://nas local:8096")
        ok(["address", "not found"].contains(await trap { try await bad.libraries() }), "地址不成样子")
    }
}
