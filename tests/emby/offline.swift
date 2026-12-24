// 不连服务器的测试。录下来的回应在 jellyfin.json、emby.json（怎么录见 tests/emby.mjs）；录不到的——翻好几页的库、坏掉的回应、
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
        var isConverted: Bool { body["EnableDirectPlay"] as? Bool == false }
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
        await codes()
        await rows()
        arranged()
        await account()
        lenient()
        for kind in [ExternalKind.jellyfin, .emby] { await recorded(kind, dir) }
        await roots()
        await newest()
        await pages()
        await search()
        await matching()
        await titles()
        await seasons()
        await light()
        await trouble()
        kept()
        await library()
        await home()
        stereo()
        await news()
        texts()
        await episodes()
        names()
        await streams()
        await subtitles()
        lists()
        await fragments()
        await reports()
        marks()
        await timeline()
        await discs()
        states()
        await talks()
        await errors()
        await imitators()
        await more()
        await lending()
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

    // MARK: 预告片、花絮、演员、剧照、下载的门

    private static func more() async {
        for (name, stereo) in [("Gravity.2013.1080p.3D.HSBS.BluRay.x264.mkv", true), ("Avatar (2009).3D.mkv", true), ("Avatar (2009) [3D] 1080p.mkv", true), ("Hugo.2011.Half-OU.1080p.mkv", true), ("Hugo.H-SBS.mkv", true),
                               ("Step.Up.3D.2010.1080p.mkv", false), ("Gravity.2013.1080p.BluRay.x264.mkv", false), ("Tab.Hunter.2015.720p.mkv", false), ("Vivre.ou.Mourir.2015.mkv", false), ("某剧.2013.SBS.720p.mkv", false)] { same(MediaSpec(name: name).isStereo, stereo, "3D：" + name) }
        ok(MediaSpec(name: "a.2013.2160p.3D.mkv").rank < MediaSpec(name: "a.2013.720p.mkv").rank, "3D 的排在 2D 后面")
        for kind in [ExternalKind.jellyfin, .emby] {
            let jf = kind == .jellyfin, n = { (s: String) in "\(kind) \(s)" }
            // 取全资料时带回来的：几张剧照、几段、几条预告片和花絮、演员的编号
            let raw = item("Movie", "7", "某片", 1, ["MediaSources": [["Id": "7", "Path": "/a.mkv"]], "BackdropImageTags": ["a", "b", "c"], "PartCount": 2, "LocalTrailerCount": 1, "SpecialFeatureCount": 3,
                                                 "People": [["Name": "甲", "Id": "p1", "Type": "Actor"]]])
            let f = Fake { _ in page([raw]) }, whole = (try? await client(kind, f).titles(["7"]))?.first?.movie, brief = (try? await client(kind, f).titles(["7"], brief: true))?.first?.movie
            ok(whole?.images?.stills?.map { $0.contains("/Images/Backdrop/1?tag=b") || $0.contains("/Images/Backdrop/2?tag=c") } == [true, true] && whole?.images?.backdrop?.contains("Backdrop/0?tag=a") == true, n("头一张背景图给头部，其余的是剧照"), whole?.images as Any)
            ok(whole?.parts == 2 && whole?.trailers == 1 && whole?.extras == 3 && whole?.people?.first?.id == "p1", n("几段、几条预告片和花絮、演员的编号"), whole as Any)
            same(f.asks.map { $0["ImageTypeLimit"] }.prefix(2).map { $0 }, ["10", "1"], n("取全的才要几张背景图"))
            ok(brief?.images?.stills == nil, n("列表里的没有剧照"))

            // 预告片直接是一个列表；Jellyfin 新的没有老的那条路，10.8 没有新的那条
            for old in jf ? [false, true] : [true] {
                let t = Fake { a in
                    guard a.line.contains("/Users/USER/Items/7/") == old else { return nil }
                    return .init([["Id": "t1", "Name": "Official", "Type": "Trailer", "RunTimeTicks": 900_000_000, "ImageTags": ["Primary": "x"]], ["Name": "坏的"], ["Id": "t1", "Name": "重的"]])
                }
                let l = (try? await client(kind, t).extras(of: "7", trailers: true)) ?? []
                ok(l.count == 1 && l.first?.key == "t1" && l.first?.duration == 90 && l.first?.isTrailer == true && l.first?.image?.contains("/Items/t1/Images/Primary?tag=x") == true, n("预告片（\(old ? "老" : "新")的那条路）"), (l, t.asks.map(\.line)))
            }
            let empty = Fake { a in a.line.hasSuffix("/SpecialFeatures") ? .init([Any]()) : nil }
            same((try? await client(kind, empty).extras(of: "7", trailers: false))?.count, 0, n("一条花絮都没有"))

            // 演员：按编号找，回来的再对一遍
            let who: [JSON] = [["Id": "p9", "Name": "同名", "Type": "Person", "ProviderIds": ["Tmdb": "5"]], ["Id": "p1", "Name": "甲", "Type": "Person", "ProviderIds": ["Tmdb": "77"], "Overview": "演员", "PremiereDate": "1975-02-22T00:00:00.0000000Z"]]
            let p = Fake { _ in page(who) }, c = client(kind, p), one = try? await c.artist(tmdb: 77, name: "甲")
            ok(one == ExternalArtist(key: "p1", name: "甲", tmdb: 77, overview: "演员", birthday: "1975-02-22"), n("按编号找到这个人"), one as Any)
            ok(p.asks.count == 1 && p.asks[0]["IncludeItemTypes"] == "Person" && (jf ? p.asks[0]["SearchTerm"] == "甲" : p.asks[0]["AnyProviderIdEquals"] == "tmdb.77"), n("怎么找的"), p.asks.map(\.url))
            ok((try? await c.artist(tmdb: 6, name: "甲")) == .some(nil), n("编号对不上的不要"))
            same((try? await c.artist("p9"))??.tmdb, 5, n("按服务器上的编号取，带着 TMDB 编号"))
            let w = Fake { _ in page([item("Movie", "1", "某片", 1), item("Series", "2", "某剧", 1), item("Person", "3", "甲", 1)]) }
            ok((try? await client(kind, w).works(of: "p1"))?.map(\.key) == ["1", "2"] && w.asks.first?["PersonIds"] == "p1", n("他的作品"), w.asks.map(\.url))

            // 同类的：老版本会乱给别的种类、把自己也给回来
            let s = (try? await client(kind, w).similar(to: "1", movie: false)) ?? []
            ok(s.map(\.key) == ["2"] && w.asks.last?.line.hasSuffix("/Items/1/Similar") == true, n("同类的只要同一种"), s)

            // 下载前敲的那扇门：版本靠什么分
            let st = ExternalStream(url: nil, container: "mkv", item: "7", source: "v 2")
            same(client(kind, f).door(st)?.absoluteString, jf ? "http://nas.local:8096/Items/v%202/Download" : "http://nas.local:8096/emby/Items/7/Download?mediaSourceId=v%202", n("下载的地址"))
        }
    }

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

    // MARK: 登录、权限

    private static func account() async {
        // 被挡在外面的：不说「没有找到服务器」
        func find(_ r: Fake.Reply) async -> String { await trap { try await EmbyClient.identify("http://nas.local", kind: .emby, transport: Fake { _ in r }, device: device) } }
        func challenge(_ code: Int) -> Fake.Reply { var r = Fake.Reply("<html>", code); r.headers["cf-mitigated"] = "challenge"; return r }
        same([await find(Fake.Reply("<html>", 403)), await find(Fake.Reply("", 401)), await find(challenge(403)), await find(challenge(503))], [ExternalError.blocked, .blocked, .challenged, .challenged].map(\.code), "认服务器：防火墙、人机验证")

        // 登录被拒：密码不对，还是账户、网络的事
        func enter(_ r: Fake.Reply) async -> String { await trap { try await client(.emby, Fake { _ in r }).signIn(username: "a", password: "b") } }
        same(await enter(Fake.Reply("Invalid username or password entered.", 401)), "sign-in", "密码不对")
        for (n, s) in ["The user account is currently disabled. Please consult with your administrator.", "User is not allowed access from this device.", "Forbidden."].enumerated() {
            same(await enter(Fake.Reply(s, 401)), ExternalError.denied.code, "4.7 停用、不许这台设备、不许外网 \(n)")
        }
        same([await enter(Fake.Reply("账户被暂时锁定", 403)), await enter(Fake.Reply("<html>nginx", 403)), await enter(challenge(403)), await enter(Fake.Reply("", 429))],
             [ExternalError.denied, .blocked, .challenged, .server(429)].map(\.code), "403 是谁说的")
        // 管理员只许指定的客户端：不说成账户的事，登录前后都一样
        let barred = Fake.Reply(#"{"ErrorCode":"CLIENT_BLOCKED","Message":"this client is disabled by server administrator"}"#, 403)
        same([await enter(barred), await enter(Fake.Reply("Client not allowed", 403)), await enter(Fake.Reply("管理员已禁用此客户端", 403)), await enter(Fake.Reply("不允许使用该客户端", 403)), await enter(Fake.Reply("client id missing", 403))],
             [ExternalError.blocked, .blocked, .blocked, .blocked, .denied].map(\.code), "不许这个客户端")
        same([await trap { try await client(.emby, Fake { _ in barred }).libraries() }, await trap { try await client(.emby, Fake { _ in Fake.Reply("Forbidden", 403) }).libraries() }], [ExternalError.blocked, .forbidden].map(\.code), "登录以后才说不许这个客户端")
        same(await trap { try await client(.emby, Fake { _ in challenge(403) }).libraries() }, ExternalError.challenged.code, "登录以后又要人机验证")

        // 用户自己的那一份：顺手记权限；服务器忙的时候照上次的
        func ask(_ hid: Bool?, _ busy: Int, _ code: Int = 502) async -> String {
            let left = Box(busy), told = Box<[Bool?]>([]), f = Fake { a in
                guard a.line.hasSuffix("/Users/USER") else { return page([]) }
                if left.value > 0 { left.value -= 1; return Fake.Reply("", code) }
                return Fake.Reply(["Id": "USER", "Configuration": ["MyMediaExcludes": ["x"]], "Policy": ["EnableMediaPlayback": false, "EnableContentDownloading": true]])
            }
            var c = client(.emby, f)
            c.hid = hid
            c.heard = { u in told.value.append(u.policy?.plays) }
            var got = false
            let e = await trap { got = try await c.hides() }
            return "\(e) \(got) \(told.value.map { $0.map(String.init) ?? "nil" }) \(f.asks.count)"
        }
        same(await ask(nil, 0), "- true [\"false\"] 1", "藏没藏库、许不许放")
        same(await ask(nil, 1), "- true [\"false\"] 2", "偶尔一个 502：再问一次")
        same(await ask(false, 9), "- false [] 2", "一直忙：照上次的")
        same(await ask(nil, 9), "http 502 false [] 2", "没有上次的：说服务器忙")
        same(await ask(false, 9, 401), "sign-in false [] 1", "令牌作废：不能当没藏")

        // 线路表：几种写法都认，没有的不算错
        func lines(_ r: Fake.Reply) async -> String { await client(.emby, Fake { $0.line == "GET /emby/System/Ext/ServerDomains" ? r : nil }).domains().map { "\($0.name)=\($0.url)" }.joined(separator: " ") }
        same([await lines(Fake.Reply(["data": [["name": "甲", "url": "https://a.example.com"], ["name": "没有地址"], ["url": "b.example.com:8096"]], "ok": true])), await lines(Fake.Reply(["https://c.example.com"])), await lines(Fake.Reply("<html>")), await lines(Fake.Reply("", 404))],
             ["甲=https://a.example.com =b.example.com:8096", "=https://c.example.com", "", ""], "服务器自己列的线路")
    }

    // MARK: 播放列表、推荐、随机、换着次序排

    private static func rows() async {
        func ask(_ kind: ExternalKind, _ root: ExternalRoot, _ sort: ExternalSort, _ reversed: Bool = false) async -> String {
            let f = Fake { _ in page([]) }
            _ = try? await client(kind, f).page(in: root, sort: sort, reversed: reversed, at: 0)
            return f.asks.map { "\($0["ParentId"]) \($0["StudioIds"]) \($0["SortBy"]) \($0["SortOrder"])" }.joined(separator: ";")
        }
        let films = ExternalRoot(id: "m", name: "电影", type: "movies"), shows = ExternalRoot(id: "t", name: "剧", type: "tvshows")
        same([await ask(.emby, films, .played), await ask(.jellyfin, shows, .played), await ask(.emby, films, .runtime, true), await ask(.emby, films, .name, true)],
             ["m  DatePlayed,SortName Descending", "t  SeriesDatePlayed,SortName Descending", "m  Runtime,SortName Ascending", "m  SortName Descending"], "最近观看、片长、反着排")
        same(await ask(.jellyfin, ExternalRoot(id: "9", name: "某厂", type: "studio"), .released), " 9 PremiereDate,ProductionYear,SortName Descending", "一家出品方")
        func on(_ kind: ExternalKind, _ v: String, _ loose: Bool? = nil) -> ExternalServer { var s = ExternalServer(id: "a", kind: kind, name: "", base: "http://a", username: "", version: v); s.loose = loose; return s }
        same([films.sorts(on: on(.emby, "4.7.14.0")).count, shows.sorts(on: on(.emby, "4.7.14.0")).count, shows.sorts(on: on(.emby, "4.10.3.0")).count, shows.sorts(on: on(.jellyfin, "10.11.0")).count, shows.sorts(on: on(.jellyfin, "12.4.0")).count,
              films.sorts(on: on(.emby, "4.9.0.0", true)).count, ExternalRoot.playlists.sorts(on: on(.emby, "4.9.0.0")).count], [6, 4, 5, 4, 5, 4, 0], "哪几种次序看服务器认不认")

        // 播放列表：歌单不要；Emby 不说是哪一种，各看一眼
        for kind in [ExternalKind.emby, .jellyfin] {
            let f = Fake { a in
                if a["IncludeItemTypes"] == "Playlist" {
                    return page([item("Playlist", "p1", "片单", nil, kind == .jellyfin ? ["MediaType": "Video", "ImageTags": ["Primary": "x"]] : ["ImageTags": ["Primary": "x"]]), item("Playlist", "p2", "歌单", nil, kind == .jellyfin ? ["MediaType": "Audio"] : [:]), item("Movie", "9", "乱回的")])
                }
                if a["Ids"] == "s" { return page([item("Series", "s", "剧")]) }
                if a["Limit"] == "1" { return page(a["ParentId"] == "p1" ? [item("Movie", "1", "甲")] : []) }
                if a["ParentId"] == "p1" {
                    return page(a["StartIndex"].isEmpty ? [item("Movie", "3", "丙"), item("Episode", "e1", "第一集", nil, ["SeriesId": "s"]), item("Audio", "a", "歌"), item("Movie", "1", "甲"), item("Episode", "e2", "第二集", nil, ["SeriesId": "s"]), item("Video", "v", "家里")] : [])
                }
                return nil
            }
            let l = try? await client(kind, f).page(in: .playlists, sort: .added, at: 0, limit: 20)
            same(l?.sets.map { "\($0.id) \($0.root.type ?? "") \($0.poster != nil)" }, ["p1 playlist true"], "\(kind) 放影片的播放列表")
            same(f.asks.count, kind == .jellyfin ? 1 : 3, "\(kind) 问了几句")
            f.forget()
            let p = try? await client(kind, f).page(in: l?.sets.first?.root, sort: .added, at: 0)
            same(p?.titles.map(\.key), ["3", "s", "1", "v"], "\(kind) 照列表的先后，一集集的换成那部剧，歌不要")
            ok(p?.next == 6 && f.asks[0]["SortBy"].isEmpty && f.asks[0]["Recursive"].isEmpty && f.asks[0]["IncludeItemTypes"].isEmpty, "\(kind) 不加次序，翻页照原来的条数", p as Any)
        }

        // 因为你看过
        func row(_ type: String, _ name: String, _ n: Int, seen: Int = 0) -> JSON {
            ["RecommendationType": type, "BaselineItemName": name, "Items": (0..<n).map { item("Movie", "\(name)\($0)", "片\($0)", nil, ["UserData": ["Played": $0 < seen]]) }]
        }
        let f = Fake { a in a.line.hasSuffix("/Movies/Recommendations") ? Fake.Reply([row("SimilarToRecentlyPlayed", "沙丘 (2021)", 6, seen: 1), row("HasDirectorFromRecentlyPlayed", "某导演", 5), row("SimilarToRecentlyPlayed", "太少", 4, seen: 2)]) : nil }
        let r = try? await client(.emby, f).picks(in: nil)
        same(r?.map { "\($0.name) \($0.titles.count)" }, ["沙丘 5"], "看过的不推，凑不满三部的、按导演的不出")
        ok(f.asks[0]["CategoryLimit"] == "2" && f.asks[0]["ItemLimit"] == "12" && f.asks[0]["ParentId"].isEmpty, "只要两类、各十二部")
        same(try? await client(.jellyfin, Fake { _ in nil }).picks(in: nil).count, 0, "没有这一样的服务器：空的")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply("<html>") }).picks(in: nil) }, "bad response", "回的是网页")

        // 随机
        var filter = ExternalFilter()
        filter.unplayed = true
        let g = Fake { _ in page([item("Movie", "7", "庚")]) }, one = try? await client(.emby, g).surprise(in: films, filter: filter)
        ok(one?.key == "7" && g.asks[0]["SortBy"] == "Random" && g.asks[0]["Limit"] == "1" && g.asks[0]["IsPlayed"] == "false" && g.asks[0]["ParentId"] == "m", "随机一部，照着筛的条件")
        _ = try? await client(.emby, g).surprise(in: .favorites, filter: ExternalFilter())
        ok(g.asks.last?["IsFavorite"] == "true" && g.asks.last?["ParentId"] == "", "收藏里随机一部")
        same(try? await client(.emby, Fake { _ in page([]) }).surprise(in: films, filter: filter)?.key, nil as String??, "一部都没有")
    }

    /// 用户在 Emby 主页上排过的
    private static func arranged() {
        let libs = [("3", "电影", "movies"), ("7", "混合", "mixed"), ("5", "剧集", "tvshows")].map { ExternalRoot(id: $0.0, name: $0.1, type: $0.2) }
        func rows(_ l: [JSON]) -> [String]? { EmbySection.arranged(decoded(l) ?? [], libs)?.map { "\($0.id.prefix(4)) \($0.name) \($0.type ?? "")" } }
        func latest(_ id: String, _ name: String? = nil) -> JSON { var o: JSON = ["Id": "latestmedia_" + id, "SectionType": "latestmedia", "Name": "最新", "ParentId": id]; o["CustomName"] = name; return o }
        let plain: [JSON] = [["Id": "smalllibrarytiles", "SectionType": "userviews", "Name": "我的媒体"], ["Id": "resume", "SectionType": "resume", "Name": "继续观看"], latest("3"), latest("7"), latest("5"), latest("9")]
        let own = String(repeating: "ab", count: 16)
        same(rows(plain), nil, "没动过：照原来的样子")
        same(rows([latest("3"), latest("5")]), nil, "只是有的库不看「最新」：不算排过")
        same(rows([]), nil, "空的")
        same(rows([latest("5"), latest("3")]), ["5 剧集 tvshows", "3 电影 movies", "7 混合 mixed"], "换了先后；没列的库接在后面")
        same(rows([["Id": own, "SectionType": "items", "Name": "Movies", "CustomName": "周末看", "ItemTypes": ["Movie"]], latest("3", "新片")] + plain.prefix(2)), ["abab 周末看 section", "3 新片 movies", "7 混合 mixed", "5 剧集 tvshows"], "自己加的一排、改了名字的")
        same(rows([["Id": own, "SectionType": "items", "Name": "电台", "CollectionType": "livetv"], ["Id": own, "SectionType": "resume", "Name": "接着看"], ["Id": own, "SectionType": "items"], latest("3")]), ["3 电影 movies", "7 混合 mixed", "5 剧集 tvshows"], "直播、音乐、没名字的不要")
    }

    // MARK: 使用代码登录

    private static func codes() async {
        let on = Box(true), yes = Box(false), old = Box(false)
        let f = Fake { a in
            switch a.line {
            case "GET /QuickConnect/Enabled": return Fake.Reply(on.value ? "true" : "false")
            case "POST /QuickConnect/Initiate" where !old.value, "GET /QuickConnect/Initiate" where old.value:
                return on.value ? Fake.Reply(["Code": "123456", "Secret": "s 1", "Authenticated": false] as JSON) : Fake.Reply("", 401)
            case "POST /QuickConnect/Initiate": return Fake.Reply("", 405)
            case "GET /QuickConnect/Connect": return a["secret"] == "s 1" ? Fake.Reply(["Authenticated": yes.value]) : Fake.Reply("Unknown secret", 404)
            case "POST /QuickConnect/Authorize": yes.value = a["code"] == "123456"; return Fake.Reply("true")
            case "POST /Users/AuthenticateWithQuickConnect" where yes.value: return Fake.Reply(["User": ["Id": "u1", "Name": "小明", "Policy": ["EnableContentDownloading": false]] as JSON, "AccessToken": "t9"] as JSON)
            default: return nil
            }
        }
        let c = client(.jellyfin, f)
        ok((try? await c.offersCode()) == true, "开着「快速连接」")
        guard let k = try? await c.newCode() else { return ok(false, "要到代码") }
        same([k.code, k.secret], ["123456", "s 1"], "代码")
        same(try? await c.isApproved(k), false, "还没批准")
        same(await trap { try await c.enter(k) }, "not found", "没批准的换不了")
        ok(!f.asks.contains { $0.headers["Authorization"]?.contains("Token=") == true }, "这几句都不带令牌")
        let twin = try? await c.enter(approvedBy: c)
        ok(twin?.userId == "u1" && twin?.name == "小明" && twin?.token == "t9" && twin?.policy?.downloads == false, "自己批准的另一次登录", twin as Any)
        ok(f.asks.last { $0.line == "POST /QuickConnect/Authorize" }?.headers["Authorization"]?.contains("Token=") == true, "批准要带着自己的令牌")
        same(try? await c.isApproved(k), true, "批准了")
        old.value = true
        same((try? await c.newCode())?.code, "123456", "老版本只认 GET")
        on.value = false
        same(try? await c.offersCode(), false, "没开")
        same(await trap { try await c.newCode() }, "sign-in", "没开还要")
        let none = Fake { _ in nil }
        same(try? await client(.jellyfin, none).offersCode(), false, "老得没有这一样")
        same(try? await client(.emby, none).offersCode(), false, "Emby 没有")
        same(none.asks.count, 1, "Emby 不去问")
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
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply("Locked", 403) }).signIn(username: "a", password: "b") }, ExternalError.denied.code, "停用了的用户")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply(["AccessToken": "t"]) }).signIn(username: "a", password: "b") }, "bad response", "回应里没有用户")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply("<html>") }).signIn(username: "a", password: "b") }, "bad response", "回的是网页")
        let f = Fake { _ in nil }
        var c = client(.emby, f)
        c.token = nil
        same([await trap { try await c.newest(in: [], limit: 60) }, await trap { try await c.resolve([]) }, await trap { try await c.seasons(of: "a") }], ["sign-in", "sign-in", "sign-in"], "没有令牌")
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
        ok(a?.year == 2021 && a?.ticks == 72_000_000_000 && a?.rating == 7.5 && a?.ids["tmdb"] == "438631" && a?.ids["imdb"] == "tt1160419" && a?.people.isEmpty == true && a?.genres == ["科幻"] && a?.primary == "pp" && a?.backdrops.first == "bb",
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

    /// 录下来的回应（一行一个：请求、状态、内容）。没录过的请求记下来：客户端问的话变了，要重录。
    /// 只是多要、少要了几样资料的，先拿原来那份顶着，后面的照样查
    final class Tape {
        private var answers: [String: Fake.Reply] = [:]
        let missing = Box<[String]>([])
        lazy var fake = Fake { [answers, missing] a in
            // 取流那一问的网址里只有是谁、什么客户端（带着令牌）：不录、不比
            let info = a.line.hasSuffix("/PlaybackInfo"), q = info ? "" : (a.url.query ?? "").removingPercentEncoding ?? "", kind = info ? a.isConverted ? " converted" : " original" : ""
            let key = a.line + (q.isEmpty ? "" : "?" + q) + kind
            if let r = answers[key] { return r }
            missing.value.append(key)
            let main = Self.main(key)
            return answers.filter { Self.main($0.key) == main }.min { $0.key < $1.key }?.value
        }

        /// 问的是什么（不管要哪几样资料、一页几条）
        private static func main(_ key: String) -> [String] {
            // 后来按编号取、搜索时连家庭视频、音乐视频一起要：录的时候还没有这两样
            key.replacingOccurrences(of: "=Movie,Series,Video,MusicVideo", with: "=Movie,Series").replacingOccurrences(of: "=Movie,Series,Video&", with: "=Movie,Series&")
                .split(whereSeparator: { "?& ".contains($0) }).map(String.init).filter { p in !["Fields=", "Enable", "Limit=", "ImageTypeLimit="].contains { p.hasPrefix($0) } }.sorted()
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
            ok(who.userId == "USER" && who.token == "TOKEN", n("登录"), who)
            let libs = try await c.libraries()
            same(Set(libs.map { "\($0.name) \($0.type ?? "")" }), ["电影 movies", "剧集 tvshows", "混合 mixed"], n("媒体库，没有音乐"))

            same(try await c.resolve([]), [], n("没藏过库：整台一起问"))

            f.forget()
            let new = try await c.newest(in: [], limit: EmbyClient.pageSize)
            ok(f.asks.count == 2 && new.movies.count == 11 && new.shows.count == 4, n("最新的，两句"), (f.asks.count, new.movies.map(\.title), new.shows.map(\.title)))
            ok(new.movies.map { $0.added ?? "" } == new.movies.map { $0.added ?? "" }.sorted(by: >) && new.movies.allSatisfy { $0.added != nil } && new.shows.allSatisfy { $0.added != nil }, n("新的在前"))
            // 翻到底
            var list: [ExternalTitle] = [], at: Int? = 0
            while let i = at, i < 100 { let p = try await c.page(in: nil, sort: .added, at: i); list += p.titles; at = p.next }
            same(list.map(\.slot).sorted(), (new.movies.map(\.key) + new.shows.map { "tv/" + $0.key }).sorted(), n("一页页翻到底"))
            let brief = Dictionary(list.compactMap(\.movie).map { ($0.key, $0) }) { a, _ in a }
            ok(list.allSatisfy(\.isBrief) && list.compactMap(\.movie).allSatisfy { $0.files.count == 1 && $0.files[0].key == $0.key && $0.files[0].source == nil }, n("列表里的是简要的"))
            ok(["Arrival.2016.720p.BluRay.DTS.x264.mkv", "Heat (1995) 720p.mp4", "Old.Film.1999.DVDRip.XviD-CUVEN 480p.avi", "Small.2022 720p.mkv", "流浪地球.2019 1080p.mkv"].allSatisfy { w in brief.values.contains { $0.files[0].name == w } },
               n("列表里的文件名，补上分辨率"), brief.values.map { $0.files[0].name })
            same(try await c.search("dune", in: []).map(\.title), ["沙丘"], n("按原名搜"))
            let asked = [ExternalWanted(isMovie: true, tmdb: 438_631, names: ["沙丘"], year: 2021), ExternalWanted(isMovie: false, tmdb: 95_396, names: ["人生切割术"], year: 2022), ExternalWanted(isMovie: true, tmdb: 1, names: ["没有这一部"], year: 1990)]
            same(try await c.matching(asked, in: []).map(\.title), ["沙丘", "人生切割术"], n("有没有这几部"))

            // 取全
            let whole = try await c.titles(list.map(\.key)), movies = whole.compactMap(\.movie)
            ok(whole.count == list.count && whole.allSatisfy { !$0.isBrief }, n("按编号取全"), whole.map(\.title))
            ok(movies.allSatisfy { m in brief[m.key].map { b in MediaSpec(name: b.files[0].name).resolution == MediaSpec(name: m.files[0].name).resolution && b.files[0].container == m.files[0].container } ?? false }, n("取全了，头一份还是列表里的那一份"),
               movies.map { ($0.files.map(\.name), brief[$0.key]?.files.map(\.name) ?? []) })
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
            let got = movies.map(line)
            for l in films { ok(got.map(bare).contains(bare(l)), n("电影 " + l.prefix { $0 != "/" }), got.filter { $0.hasPrefix(l.prefix(3)) }) }
            same(movies.count, 11, n("几部电影"))
            let dune = movies.first { $0.title == "沙丘" }
            ok(dune?.imdb == "tt1160419" && dune?.rating == 7.8 && dune?.genres == ["科幻", "冒险"] && dune?.people?.first == ExternalPerson(name: "Timothée Chalamet", role: "Paul Atreides", image: dune?.people?.first?.image, id: dune?.people?.first?.id), n("沙丘的资料"), dune as Any)
            ok(dune?.images?.poster?.hasPrefix(i.base + "/Items/") == true && dune?.images?.poster?.hasSuffix("&maxWidth=780&quality=90") == true && dune?.images?.backdrop?.contains("/Images/Backdrop/0?tag=") == true, n("图的地址"), dune?.images as Any)
            ok(movies.allSatisfy { m in m.files.first?.key == m.key && m.files.dropFirst().allSatisfy { $0.key.hasPrefix(m.key + "~") } && m.files.allSatisfy { $0.item != nil && $0.source != nil } }, n("编号"), movies.map { $0.files.map(\.key) })
            var shows = whole.compactMap(\.show)
            for i in shows.indices { shows[i].seasons = try await c.seasons(of: shows[i].key) }
            same(shows.map { s in "\(s.title) \(s.year ?? 0) \(s.tmdb ?? 0) " + s.seasons.map { "\($0.number):\($0.count)" }.joined(separator: " ") }.sorted(),
                 ["Chernobyl 2019 0 1:1", "Dark 2017 70523 1:2 2:1", "Flat 2018 0 1:2", "人生切割术 2022 95396 0:1 1:3 2:2"], n("剧、季、集数（分在两块盘上的并成一部）"))

            if let show = shows.first(where: { $0.title == "人生切割术" }), let one = show.seasons.first(where: { $0.number == 1 }) {
                let e = try await c.episodes(show: show, season: one)
                same(e.map { "\($0.number) \($0.name ?? "-") \($0.file.name)" }.first, "1 Good News About Hell Severance S01E01 720p H.264 DD5.1.mkv", n("第一集"))
                ok(e.map(\.number) == [1, 2, 3] && e.dropFirst().allSatisfy { $0.name == nil } && e.first?.overview == "马克升了职。" && e.first?.still?.contains("/Images/Primary?tag=") == true, n("一季的集"), e)
            } else { ok(false, n("一季的集")) }

            func open(_ title: String) async throws -> ExternalStream? {
                let files = movies.first { $0.title == title }?.files
                guard let one = files?.first(where: { $0.name.contains("2160p") }) ?? files?.first else { return nil }
                return try await c.stream(one)
            }
            let d = try await open("沙丘"), item = d?.item ?? "", source = d?.source ?? ""
            ok(d?.headers == c.headers && d?.size == 33_390_917 && d?.duration == 20.02 && d?.container == "mkv", n("取流"), d as Any)
            ok(d?.url?.absoluteString.hasPrefix(jf ? "\(i.base)/Videos/\(item)/stream.mkv?static=true&mediaSourceId=\(source)" : "\(i.base)/videos/\(item)/original.mkv?DeviceId=") == true, n("原文件的地址"), d?.url as Any)
            let turned = try await d?.master()
            ok(d?.transcode == nil && turned?.absoluteString.hasPrefix("\(i.base)/videos/") == true && turned?.path.hasSuffix("/master.m3u8") == true, n("转码的地址，要用时才问"), turned as Any)
            same(d?.subtitles.map { "\($0.ext) \($0.lang ?? "-") \($0.name ?? "-") \($0.isEmbedded)" }, ["srt en - true", "ass zh-Hans 简体中文 true"], n("文件里带的字幕"))
            let k = try await open("Concert")
            same(k?.subtitles.map { "\($0.ext) \($0.lang ?? "-") \($0.name ?? "-") \($0.isEmbedded)" }.sorted(),
                 ["ass zh-Hans 简体&英文 false", "ass zh-Hans 简体中文 true", "srt - - false", "srt en - true", "srt zh-Hant - false"], n("外挂的字幕"))
            f.forget()
            let r = try await open("Remote")
            ok(r?.url != nil && r?.mayConvert == true && r?.headers == c.headers && r?.container == "mp4", n(".strm"), r as Any)
            same(f.asks.filter { $0.line.hasSuffix("/PlaybackInfo") }.map { "\($0.isConverted)" }, ["false"], n(".strm 打开时只问一次"))
        } catch { ok(false, n("没有走完"), error) }
        ok(tape.missing.value.isEmpty, n("问的话和录的时候不一样了，要重录（RECORD=1）"), tape.missing.value)
    }

    // MARK: 收哪几个库

    private static let film = ExternalRoot(id: "m", name: "电影", type: "movies"), tv = ExternalRoot(id: "t", name: "剧集", type: "tvshows"), mix = ExternalRoot(id: "x", name: "混合", type: "mixed")

    private static func roots() async {
        for kind in [ExternalKind.jellyfin, .emby] {
            let head = kind == .emby ? "GET /emby" : "GET "
            /// me：问用户自己的那一句怎么回；views：看得见哪几个库。回来的是「编号 名字…」和问了几次，或者出了什么错
            func ask(_ roots: [ExternalRoot], _ views: [ExternalRoot], _ me: @escaping () throws -> Fake.Reply) async -> String {
                let f = Fake { a in
                    if a.line == head + "/Users/USER" { return try me() }
                    let l: [JSON] = views.map { ["Id": $0.id, "Name": $0.name, "CollectionType": $0.type == "mixed" ? "" : $0.type ?? "", "Type": "CollectionFolder"] }
                    return a.line.hasSuffix("Views") ? page(l + [["Id": "s", "Name": "音乐", "CollectionType": "music"]]) : nil
                }
                var got: [ExternalRoot] = []
                let e = await trap { got = try await client(kind, f).resolve(roots) }
                return e == "-" ? "\(got.map { "\($0.id) \($0.name)" }.joined(separator: ", ")) | \(f.asks.count)" : e
            }
            func user(_ hidden: [String]) -> Fake.Reply { Fake.Reply(["Id": "USER", "Name": "x", "Configuration": ["OrderedViews": ["m"], "MyMediaExcludes": hidden]]) }
            let all = [film, tv, mix], none: () -> Fake.Reply = { user([]) }

            same(await ask([], all, none), " | 1", "\(kind) 全部：还是空的，只问一句")
            same(await ask([], [film, tv]) { user(["x"]) }, "m 电影, t 剧集 | 2", "\(kind) 藏起来过的：换成没藏的那几个")
            // 换成空的就又是「全部」了，藏起来的都会带出来
            same(await ask([], []) { user(["m", "t", "x"]) }, "not found", "\(kind) 全藏起来了")
            same(await ask([], all) { Fake.Reply(["Id": "USER"]) }, " | 1", "\(kind) 用户的设置里没有这一项")
            var got: [String] = []
            for r in [Fake.Reply("", 404), Fake.Reply("", 403), Fake.Reply("<html>"), Fake.Reply("", 401), Fake.Reply("", 503)] { got.append(await ask([], all) { r }) }
            same(got, [" | 1", " | 1", " | 1", "sign-in", "http 503"], "\(kind) 不给看用户的设置：当没藏")
            same(await ask([], all) { throw ExternalError.unreachable }, "unreachable", "\(kind) 连不上的不能当没藏")

            func root(_ id: String, _ name: String, _ type: String = "movies") -> ExternalRoot { ExternalRoot(id: id, name: name, type: type) }
            same(await ask([mix, film], all, none), "x 混合, m 电影 | 1", "\(kind) 选了的几个")
            same(await ask([root("old", "电影")], all, none), "m 电影 | 1", "\(kind) 重建过的库按名字认")
            same(await ask([root("m", "旧名字")], all, none), "m 电影 | 1", "\(kind) 改了名字的按编号认")
            same(await ask([root("old", "没了"), tv], all, none), "t 剧集 | 1", "\(kind) 没了一个")
            same(await ask([film, root("old", "电影")], all, none), "m 电影 | 1", "\(kind) 认到同一个的只要一次")
            same([await ask([root("old", "没了"), root("old2", "也没了")], all, none), await ask([root("old", "剧集")], all, none)], ["not found", "not found"], "\(kind) 都没了；同名不同种类的不是它")
        }
    }

    // MARK: 最新的一小批

    /// 编一条。day：哪天收进来的
    private static func item(_ type: String, _ id: String, _ name: String, _ day: Int? = nil, _ more: JSON = [:]) -> JSON {
        var o: JSON = ["Id": id, "Type": type, "Name": name]
        o["DateCreated"] = day.map { String(format: "2026-01-%02dT08:00:00.1234567Z", $0) }
        return o.merging(more) { $1 }
    }

    private static func day(_ s: String?) -> String { s.map { String(Int($0.dropFirst(8).prefix(2)) ?? -1) } ?? "-" }
    private static func fields(_ a: Fake.Ask) -> Set<String> { Set(a["Fields"].split(separator: ",").map(String.init)) }
    /// 列表里不问的几样：服务器要逐部现查
    private static let heavy: Set<String> = ["MediaSources", "AlternateMediaSources", "MediaStreams", "People", "Overview", "ChildCount", "RecursiveItemCount"]

    private static func newest() async {
        for kind in [ExternalKind.jellyfin, .emby] {
            let line = kind == .emby ? "GET /emby/Users/USER/Items" : "GET /Items"
            // 「库 种类」→ 照服务器排好的次序；没写库的是整台一起问
            let shelf: [String: [JSON]] = [
                " Movie": [item("Movie", "1", "甲", 9), item("Movie", "2", "乙", 7), item("Movie", "3", "丙", 5)], " Series": [item("Series", "a", "剧甲", 3), item("Series", "b", "剧乙", 8)],
                "m Movie": [item("Movie", "1", "甲", 9), item("Movie", "3", "丙", 5)], "x Movie": [item("Movie", "2", "乙", 7), item("Movie", "1", "甲", 9)],
                "t Series": [item("Series", "a", "剧甲", 3), item("Series", "b", "剧乙", 8), item("Series", "c", "剧丙", 6)], "x Series": [item("Series", "d", "剧丁", 7)],
            ]
            func ask(_ roots: [ExternalRoot], _ limit: Int = 60, _ shelf: [String: [JSON]]) async -> (movies: String, shows: String, fake: Fake) {
                let f = Fake { a in
                    try await Task.sleep(nanoseconds: 3_000_000)
                    return shelf[a["ParentId"] + " " + a["IncludeItemTypes"]].map { page(Array($0.prefix(Int(a["Limit"]) ?? 0)), 0) }
                }
                let r = try? await client(kind, f).newest(in: roots, limit: limit)
                return (r?.movies.map(\.title).joined() ?? "取不到", r?.shows.map { "\($0.title)\(day($0.added))" }.joined(separator: " ") ?? "取不到", f)
            }

            var r = await ask([], 60, shelf)
            same(r.fake.asks.map { "\($0.line) \($0["IncludeItemTypes"]) \($0["ParentId"])\($0["StartIndex"])" }.sorted(), [line + " Movie ", line + " Series "], "\(kind) 最新：整台一起问，两句")
            ok(r.fake.asks.allSatisfy { $0["EnableTotalRecordCount"] == "false" && $0["EnableUserData"] == "false" && $0["Limit"] == "60" && $0["Recursive"] == "true" && $0["SortOrder"] == "Descending" }, "\(kind) 不数一共多少", r.fake.asks.map(\.url.query))
            ok(r.fake.asks.allSatisfy { fields($0).isDisjoint(with: heavy) && fields($0).isSuperset(of: ["ProviderIds", "DateCreated", "Path", "Width", "Height"]) }, "\(kind) 只要画卡片的几样", r.fake.asks.map { $0["Fields"] })
            same(r.fake.asks.map { $0["SortBy"] }.sorted(), ["DateCreated,SortName", "DateLastContentAdded,DateCreated,SortName"], "\(kind) 电影按收进来的时间，剧按添了集的时间")
            ok(r.fake.asks.allSatisfy { $0["IncludeItemTypes"] != "Series" || kind == .emby || fields($0).contains("DateLastMediaAdded") }, "\(kind) 剧最近添了集的时间要点名才给")
            same(r.movies, "甲乙丙", "\(kind) 最新的电影")
            // 剧甲刚添了集，可是只知道它 3 号建的：至少不比排在它后面的早
            same(r.shows, "剧甲8 剧乙8", "\(kind) 不知道哪天添了集的，照次序补上")

            r = await ask([film, mix, tv], 60, shelf)
            same(r.fake.asks.map { $0["ParentId"] + " " + $0["IncludeItemTypes"] }.sorted(), ["m Movie", "t Series", "x Movie", "x Series"], "\(kind) 选了库的：每个库一句，没有那一种的不问")
            same(r.fake.peak, 2, "\(kind) 最多两个同时")
            same([r.movies, r.shows], ["甲乙丙", "剧甲8 剧乙8 剧丁7 剧丙6"], "\(kind) 几个库的合起来按时间排，两边都有的一次")
            r = await ask([film, mix, tv], 2, shelf)
            same([r.movies, r.shows], ["甲乙", "剧甲8 剧乙8"], "\(kind) 各最多这么多部")
            let (one, two) = (await ask([tv], 60, shelf), await ask([film], 60, shelf))
            ok(one.movies.isEmpty && one.fake.asks.count == 1 && two.shows.isEmpty && two.fake.asks.count == 1, "\(kind) 只有剧、只有电影的库")

            let dated = [item("Series", "a", "剧甲", 3, ["DateLastMediaAdded": "2026-01-20T08:00:00Z"]), item("Series", "b", "剧乙", 8, ["DateLastMediaAdded": "2026-01-10T08:00:00Z"]), item("Series", "c", "剧丙")]
            same((await ask([], 60, [" Movie": [], " Series": dated])).shows, "剧甲20 剧乙10 剧丙-", "\(kind) 服务器说了哪天添的照它的")
        }
    }

    // MARK: 一页页翻

    private static func pages() async {
        /// 共 n 部的库，一次最多给 cap 部。不数一共多少的时候 Emby 说 0
        func walk(_ n: Int, cap: Int = .max, _ kind: ExternalKind = .emby) async -> (keys: [String], starts: String) {
            let f = Fake { a in
                let from = min(n, Int(a["StartIndex"]) ?? 0), to = min(n, from + min(cap, Int(a["Limit"]) ?? 0))
                return page((from..<to).map { item("Movie", "\($0)", "Film \($0)") }, 0)
            }
            var keys: [String] = [], at: Int? = 0
            while let i = at, f.asks.count < 50, let p = try? await client(kind, f).page(in: film, sort: .name, at: i) { keys += p.titles.map(\.key); at = p.next }
            ok(f.asks.allSatisfy { $0["EnableTotalRecordCount"] == "false" && $0["Limit"] == "60" && fields($0).isDisjoint(with: heavy) }, "一页 60 部，不数一共多少")
            return (keys, f.asks.map { $0["StartIndex"] }.joined(separator: ","))
        }
        var r = await walk(130)
        ok(r.keys == (0..<130).map(String.init) && r.starts == ",60,120,130", "翻到空的才算完", (r.keys.count, r.starts))
        r = await walk(130, cap: 50, .jellyfin)
        ok(r.keys == (0..<130).map(String.init) && r.starts == ",50,100,130", "反代限了一页的条数：照给的往后走", (r.keys.count, r.starts))
        r = await walk(0)
        ok(r.keys.isEmpty && r.starts == "", "空的库", r.starts)

        // 坏的几条跳过，往后翻时照样算
        let odd: [Any] = [item("Movie", "1", "甲"), ["Name": "没有编号"], NSNull(), "字", item("Episode", "2", "集"), item("Movie", "3", "还没上映", nil, ["LocationType": "Virtual"]), item("Series", "4", "剧"), item("Movie", "5", "")]
        var f = Fake { a in page(a["StartIndex"] == "8" ? [["坏": 1]] : a["StartIndex"] == "9" ? [] : odd) }
        var p = try? await client(.emby, f).page(in: nil, sort: .added, at: 0)
        ok(p?.titles.map { "\($0.key)\($0.isMovie ? "" : "剧")" } == ["1", "4剧"] && p?.next == 8, "坏的跳过，次序不变，算进条数", p as Any)
        p = try? await client(.emby, f).page(in: nil, sort: .added, at: 8)
        ok(p?.titles.isEmpty == true && p?.next == 9, "一整页都是坏的，还得往后翻", p as Any)
        p = try? await client(.emby, f).page(in: nil, sort: .added, at: 9)
        ok(p?.titles.isEmpty == true && p?.next == nil, "空的一页：没有了", p as Any)

        let sorts: [(ExternalRoot?, ExternalSort, String)] = [
            (film, .added, "Movie DateCreated,SortName Descending"), (tv, .added, "Series DateLastContentAdded,DateCreated,SortName Descending"), (mix, .added, "Movie,Series DateCreated,SortName Descending"),
            (film, .released, "Movie PremiereDate,ProductionYear,SortName Descending"), (tv, .released, "Series PremiereDate,ProductionYear,SortName Descending"), (mix, .released, "Movie,Series PremiereDate,ProductionYear,SortName Descending"),
            (film, .rating, "Movie CommunityRating,SortName Descending"), (tv, .rating, "Series CommunityRating,SortName Descending"), (mix, .rating, "Movie,Series CommunityRating,SortName Descending"),
            (film, .name, "Movie SortName Ascending"), (tv, .name, "Series SortName Ascending"), (mix, .name, "Movie,Series SortName Ascending"), (nil, .name, "Movie,Series SortName Ascending"),
        ]
        for (root, sort, want) in sorts {
            f = Fake { _ in page([]) }
            _ = try? await client(.jellyfin, f).page(in: root, sort: sort, at: 0, limit: 20)
            same(f.asks.map { "\($0["ParentId"])+\($0["Limit"]) \($0["IncludeItemTypes"]) \($0["SortBy"]) \($0["SortOrder"])" }, ["\(root?.id ?? "")+20 \(want)"], "翻库 \(root?.name ?? "整台") \(sort)")
        }

        /// 年份、类型的那一页怎么问的
        func by(_ root: ExternalRoot?, _ years: [Int], _ genres: [String], _ movies: Bool, _ shows: Bool, _ at: Int = 0) async -> String {
            let f = Fake { _ in page([]) }
            _ = try? await client(.emby, f).page(in: root, years: years, genres: genres, movies: movies, shows: shows, at: at)
            return f.asks.map { a in ["ParentId", "Years", "Genres", "IncludeItemTypes", "SortBy", "SortOrder", "StartIndex", "Limit"].map { a[$0] }.joined(separator: " ") }.joined(separator: ";")
        }
        same(await by(film, [2021, 2022], [], true, false, 60), "m 2021,2022  Movie DateCreated,SortName Descending 60 60", "某几年的")
        same(await by(nil, [], ["科幻", "Sci-Fi & Fantasy"], true, true), "  科幻|Sci-Fi & Fantasy Movie,Series DateCreated,SortName Descending  60", "某几种类型的")
        same(await by(tv, [1999], ["剧情"], false, true), "t 1999 剧情 Series DateCreated,SortName Descending  60", "年份和类型一起，只要剧")
    }

    // MARK: 家庭视频、音乐视频、合集、筛选

    private static func library() async {
        func root(_ type: String) -> ExternalRoot { ExternalRoot(id: "L", name: type, type: type) }
        let clip = item("Video", "v", "沙丘 (2021)", 1, ["ProductionYear": 2021, "ProviderIds": ["Tmdb": "438631"], "OriginalTitle": "Dune", "ImageTags": ["Primary": "p"], "Path": "/home/沙丘 (2021).mp4"])
        let song = item("MusicVideo", "s", "夜曲", 2, ["ProductionYear": 2005, "MediaSources": [["Id": "s", "Path": "/mv/夜曲.mkv"]]])
        for kind in [ExternalKind.jellyfin, .emby] {
            let views = Fake { a in
                a.line.hasSuffix("Views") ? page(["movies", "homevideos", "musicvideos", "boxsets", "music", "photos", "livetv", "playlists"].map { ["Id": $0, "Name": $0, "CollectionType": $0, "Type": "CollectionFolder"] }) : nil
            }
            same(try? await client(kind, views).libraries().map { $0.type ?? "" }, ["movies", "homevideos", "musicvideos", "boxsets"], "\(kind) 家庭视频、音乐视频、合集也列出来，音乐、照片、直播不要")

            // 每种库怎么问
            let f = Fake { a in
                a["IncludeItemTypes"] == "Video" ? page([clip, item("Video", "x", "花絮", 1, ["ExtraType": "BehindTheScenes"])]) : a["IncludeItemTypes"] == "MusicVideo" ? page([song]) : page([])
            }
            let c = client(kind, f)
            let home = try? await c.page(in: root("homevideos"), sort: .added, at: 0), mv = try? await c.page(in: root("musicvideos"), sort: .name, at: 0)
            same(f.asks.map { "\($0["ParentId"]) \($0["IncludeItemTypes"]) \($0["SortBy"])" }, ["L Video DateCreated,SortName", "L MusicVideo SortName"], "\(kind) 家庭视频、音乐视频各问各的种类")
            let v = home?.titles.first?.movie
            ok(home?.titles.count == 1 && v?.clip == true && v?.title == "沙丘 (2021)" && v?.tmdb == nil && v?.imdb == nil && v?.original == nil && v?.year == nil && v?.images?.poster != nil, "\(kind) 自己拍的：名字原样，不带编号、年份；花絮不算", home as Any)
            ok(mv?.titles.first?.movie?.clip == true && mv?.titles.first?.movie?.year == 2005, "\(kind) 音乐视频留着年份", mv as Any)
            ok(!ExternalWanted(isMovie: true, tmdb: 438_631, names: ["沙丘 (2021)"], year: 2021).isSame(.movie(ExternalMovie(key: "v", title: "沙丘 (2021)", year: 2021, files: [], clip: true))), "同名的不当成那部电影")

            // 找电影、取最新的：这几种库不问；搜索照问，合集不搜
            f.forget()
            let all = [root("homevideos"), root("musicvideos"), root("boxsets"), film]
            _ = try? await c.newest(in: all, limit: 5)
            _ = try? await c.matching([ExternalWanted(isMovie: true, tmdb: 1, names: ["甲"], year: 2000), ExternalWanted(isMovie: false, tmdb: 2, names: ["乙"], year: 2000)], in: all)
            same(Set(f.asks.map { $0["ParentId"] }), ["m"], "\(kind) 最新的、有没有这一部，只问放电影的")
            f.forget()
            _ = try? await c.newest(in: [root("homevideos")], limit: 5)
            ok(f.asks.isEmpty, "\(kind) 只收了家庭视频：最新的不用问")
            _ = try? await c.search("甲", in: all)
            same(f.asks.map { $0["IncludeItemTypes"] }.sorted(), ["Movie", "MusicVideo", "Video"], "\(kind) 搜索")

            // 筛选
            func asked(_ r: ExternalRoot?, _ x: ExternalFilter) async -> String {
                f.forget()
                _ = try? await c.page(in: r, sort: .added, filter: x, at: 0)
                return ["ParentId", "IsPlayed", "IsFavorite", "Is4K", "SeriesStatus", "Genres", "Years"].map { f.asks.first?[$0] ?? "?" }.joined(separator: ";")
            }
            same(await asked(film, ExternalFilter()), "m;;;;;;", "\(kind) 不筛的什么都不多带")
            same(await asked(film, ExternalFilter(unplayed: true, favorite: true, uhd: true, genres: ["科幻", "Sci-Fi & Fantasy"], years: [2021, 1994])), "m;false;true;true;;科幻|Sci-Fi & Fantasy;2021,1994", "\(kind) 筛选叠着用")
            same(await asked(tv, ExternalFilter(airing: true)), "t;;;;Continuing;;", "\(kind) 连载中")
            same(await asked(.favorites, ExternalFilter(unplayed: true)), ";false;true;;;;", "\(kind) 收藏：整台一起问")
            let liked = Fake { _ in page([["Id": "5", "Type": "Movie", "Name": "甲"], ["Id": "6", "Type": "Series", "Name": "乙"]]) }, marked = (try? await client(kind, liked).page(in: .favorites, sort: .added, at: 0))?.titles ?? []
            same(marked.map { $0.movie?.state?.favorite ?? $0.show?.state?.favorite }, [true, true], "\(kind) 收藏那一排：记着是收藏了的")
            same((try? await client(kind, liked).page(in: film, sort: .added, at: 0))?.titles.map { $0.movie?.state?.favorite }, [nil], "\(kind) 别的地方：不知道就不说")

            // 类型
            let g = Fake { a in a.line.hasSuffix("/Genres") ? page([["Id": "1", "Name": "科幻"], ["Id": "2", "Name": "Action"], ["Id": "3", "Name": "科幻"], ["Id": "4"]]) : nil }
            same(try? await client(kind, g).genres(in: tv), ["科幻", "Action"], "\(kind) 有哪几种类型")
            ok(g.asks.count == 1 && g.asks[0]["ParentId"] == "t" && g.asks[0]["IncludeItemTypes"] == "Series" && g.asks[0]["UserId"] == "USER", "\(kind) 类型怎么问的", g.asks.map(\.url))

            // 合集
            let b = Fake { a in
                a["IncludeItemTypes"] == "BoxSet" ? page([item("BoxSet", "b1", "系列", 1, ["ImageTags": ["Primary": "p"]]), item("BoxSet", "b2", "片单"), item("Movie", "9", "不是合集")])
                    : page([item("Series", "2", "剧"), item("Movie", "1", "甲"), item("BoxSet", "b3", "合集里的合集"), item("Episode", "3", "一集")])
            }
            let sets = try? await client(kind, b).page(in: root("boxsets"), sort: .added, at: 0), one = try? await client(kind, b).page(in: ExternalRoot(id: "b1", name: "系列", type: "set"), sort: .name, at: 60)
            ok(sets?.titles.isEmpty == true && sets?.sets.map(\.root) == [ExternalRoot(id: "b1", name: "系列", type: "set"), ExternalRoot(id: "b2", name: "片单", type: "set")] && sets?.sets.map { $0.poster != nil } == [true, false] && sets?.next == 3, "\(kind) 有哪几个合集", sets as Any)
            same(one?.titles.map(\.slot), ["tv/2", "1"], "\(kind) 合集里的：照服务器的先后，只要电影和剧")
            let q = b.asks[1]
            ok(q["ParentId"] == "b1" && q["StartIndex"] == "60" && ["Recursive", "IncludeItemTypes", "SortBy", "SortOrder"].allSatisfy { q[$0].isEmpty }, "\(kind) 取合集里的不带那三样", q.url)

            // 看了一半的：按编号取得到，不会当成没有了
            let t = Fake { a in
                a.line.hasSuffix("/Ancestors") ? Fake.Reply([["Id": "f", "Type": "Folder"], ["Id": "L", "Type": "CollectionFolder", "CollectionType": "homevideos"]])
                    : page([clip.merging(["MediaSources": [["Id": "v", "Path": "/home/沙丘 (2021).mp4"]]]) { $1 }, song])
            }
            let r = (try? await client(kind, t).titles(["v", "s"])) ?? []
            ok(r.count == 2 && r.allSatisfy { $0.isClip && !$0.isBrief } && r.first?.tmdb == nil && t.asks.count == (kind == .jellyfin ? 2 : 1), "\(kind) 按编号取自己拍的", (r, t.asks.map(\.line)))
        }
    }

    /// 立体片
    private static func stereo() {
        for (name, want) in [("Avatar (2009).3D.HSBS.mkv", true), ("Gravity.2013.1080p.3D.Half-SBS.x264.mkv", true), ("Gravity (2013) 3D.mkv", true), ("Gravity.2013.H-OU.mkv", true), ("Dredd [2012] [3D].mkv", true),
                             ("Saw 3D (2010) 1080p.mkv", false), ("Step Up 3D.mkv", false), ("沙丘.2021.2160p.DTS-HD.mkv", false), ("Couples.Retreat.2009.mkv", false)] {
            same(MediaSpec(name: name).isStereo, want, "立体片 \(name)")
        }
        ok(MediaSpec(name: "a.2013.2160p.3D.HSBS.mkv").rank < MediaSpec(name: "a.2013.720p.mkv").rank, "立体片排在平面版后面")
        func name(_ path: String, _ depth: String) -> String { (decoded(["Id": "1", "Path": path, "Container": "mkv", "Video3DFormat": depth]) as EmbySource?).map { EmbyNaming.file($0, label: "x", year: nil) } ?? "-" }
        same([name("/m/Gravity.mkv", "HalfSideBySide"), name("/m/Gravity.mkv", "FullTopAndBottom"), name("/m/Gravity.3D.HSBS.mkv", "HalfSideBySide")], ["Gravity 3D SBS.mkv", "Gravity 3D HOU.mkv", "Gravity.3D.HSBS.mkv"], "服务器说是立体片的补进名字")
    }

    /// 有几个库用户不想在「最新」里看到
    private static func home() async {
        for kind in [ExternalKind.jellyfin, .emby] {
            func ask(hidden: [String], skipped: [String], _ roots: [ExternalRoot] = []) async -> (all: [String], asks: [String], movies: [String], shows: [String]) {
                let f = Fake { a in
                    if a.line.hasSuffix("/Users/USER") { return Fake.Reply(["Id": "USER", "Configuration": ["MyMediaExcludes": hidden, "LatestItemsExcludes": skipped]]) }
                    if a.line.hasSuffix("Views") { return page([film, tv, mix].filter { !hidden.contains($0.id) }.map { ["Id": $0.id, "Name": $0.name, "CollectionType": $0.type == "mixed" ? "" : $0.type!, "Type": "CollectionFolder"] }) }
                    let shows = ["Series", "Episode"].contains(a["IncludeItemTypes"]), l = shows ? [item("Series", "a", "剧", 3)] : [item("Movie", "1", "甲", 9)]
                    return a.line.hasSuffix("/Items/Latest") ? Fake.Reply(l) : page(l)
                }
                let c = client(kind, f)
                guard let r = try? await c.rooms(roots), let n = try? await c.newest(r.fresh, limit: 40) else { return ([], ["没问成"], [], []) }
                return (r.all.map(\.id), f.asks.dropFirst().filter { !$0.line.hasSuffix("Views") }.map { ($0.line.hasSuffix("/Latest") ? "最新" : "") + $0["ParentId"] + $0["IncludeItemTypes"] }.sorted(), n.movies.map(\.key), n.shows.map(\.key))
            }
            let em = kind == .emby
            var r = await ask(hidden: [], skipped: [])
            same([r.all, r.asks, r.movies, r.shows], [[], ["Movie", "Series"], ["1"], ["a"]], "\(kind) 没设过的：照旧整台一起问")
            r = await ask(hidden: [], skipped: ["X"])
            same([r.all, r.asks, r.movies, r.shows], [[], em ? ["最新Episode", "最新Movie"] : ["mMovie", "tSeries"], ["1"], ["a"]], "\(kind) 不想在最新里看到混合库：只有最新的不从那儿取")
            r = await ask(hidden: ["x"], skipped: ["t"])
            same([r.all, r.asks, r.movies], [["m", "t"], em ? ["最新Episode", "最新Movie"] : ["mMovie"], ["1"]], "\(kind) 藏起来的、不想看到的都有")
            r = await ask(hidden: [], skipped: ["m"], [film])
            same([r.all, r.asks], [["m"], ["Movie"].map { "m" + $0 }], "\(kind) 自己挑了库的照挑的")
        }
    }

    // MARK: 找

    private static func search() async {
        for kind in [ExternalKind.jellyfin, .emby] {
            let f = Fake { a in
                try await Task.sleep(nanoseconds: 3_000_000)
                return page([item("Movie", a["ParentId"] + "1", "甲"), item("Series", a["ParentId"] + "2", "乙"), item("Movie", "both", "几个库里都有")].filter { a["IncludeItemTypes"].contains($0["Type"] as? String ?? "") })
            }
            var r = try? await client(kind, f).search("a&b=c 影#1", in: [])
            ok(f.asks.count == 1 && f.asks[0]["SearchTerm"] == "a&b=c 影#1" && f.asks[0]["IncludeItemTypes"] == "Movie,Series,Video,MusicVideo" && f.asks[0]["ParentId"].isEmpty && f.asks[0]["Limit"] == "30" && f.asks[0]["SortBy"].isEmpty, "\(kind) 整台搜一次", f.asks.map(\.url))
            ok(f.asks[0]["EnableTotalRecordCount"] == "false" && fields(f.asks[0]).isDisjoint(with: heavy) && r?.allSatisfy(\.isBrief) == true, "\(kind) 搜来的是简要的", f.asks.map { $0["Fields"] })
            same(r?.map(\.key) ?? [], ["1", "2", "both"], "\(kind) 照服务器给的次序")
            f.forget()
            r = try? await client(kind, f).search("甲", in: [tv, film, mix], limit: 5)
            same(f.asks.map { "\($0["ParentId"]) \($0["IncludeItemTypes"]) \($0["Limit"])" }.sorted(), ["m Movie 5", "t Series 5", "x Movie,Series 5"], "\(kind) 每个库搜一次")
            same(r?.map(\.key) ?? [], ["t2", "m1", "both", "x1", "x2"], "\(kind) 几个库的接起来，重的只要一次")
            same(f.peak, 2, "\(kind) 搜索最多两个同时")
        }
    }

    private static func matching() async {
        func want(_ movie: Bool, _ tmdb: Int?, _ names: [String], _ year: Int?) -> ExternalWanted { ExternalWanted(isMovie: movie, tmdb: tmdb, names: names, year: year) }
        func one(_ type: String, _ id: String, _ name: String, _ year: Int?, _ tmdb: Int?, _ more: JSON = [:]) -> JSON {
            var o = item(type, id, name, 1, ["MediaSources": [["Id": id, "Path": "/m/\(id).mkv"]], "Overview": "简介", "ProviderIds": tmdb.map { ["Tmdb": String($0)] } ?? [:]])
            o["ProductionYear"] = year
            return o.merging(more) { $1 }
        }
        let shelf = [one("Movie", "1", "沙丘", 2021, 438_631, ["OriginalTitle": "Dune: Part One"]), one("Movie", "2", "沙丘", 1984, 841), one("Series", "3", "沙丘", 2000, 438_631), one("Movie", "4", "流浪地球", 2019, nil),
                     one("Movie", "5", "沙丘", 2022, nil), one("Series", "6", "人生切割术", 2022, 95_396, ["OriginalTitle": "Severance"])]
        /// 假的服务器：按编号、按名字、按条目编号三种问法。deaf：不认按编号问的，整个库都给
        func fake(deaf: Bool = false) -> Fake {
            Fake { a in
                try await Task.sleep(nanoseconds: 3_000_000)
                let ids = a["AnyProviderIdEquals"], text = a["SearchTerm"], items = a["Ids"].split(separator: ",").map(String.init), types = a["IncludeItemTypes"].split(separator: ",").map(String.init)
                return page(shelf.filter { o in
                    let tmdb = (o["ProviderIds"] as? [String: String])?["Tmdb"] ?? "-", names = [o["Name"], o["OriginalTitle"]].compactMap { $0 as? String }
                    guard types.contains(o["Type"] as? String ?? "") else { return false }
                    if !items.isEmpty { return items.contains(o["Id"] as? String ?? "") }
                    return ids.isEmpty ? names.contains { $0.localizedCaseInsensitiveContains(text) } : deaf || ids.split(separator: ",").contains("tmdb.\(tmdb)")
                }, 0)
            }
        }
        let dune = want(true, 438_631, ["沙丘", "Dune: Part One"], 2021), earth = want(true, nil, ["流浪地球"], 2020), cut = want(false, 95_396, ["人生切割术", "Severance"], 2022)
        func keys(_ l: [ExternalTitle]?) -> String { l?.map(\.key).joined(separator: " ") ?? "取不到" }

        // Emby：按编号，电影一句、剧一句
        var f = fake(), r = try? await client(.emby, f).matching([dune, cut, want(true, 841, [], nil), want(true, 7, [], nil)], in: [])
        same(f.asks.map { "\($0["IncludeItemTypes"]) \($0["AnyProviderIdEquals"])\($0["ParentId"])\($0["SearchTerm"])" }.sorted(), ["Movie tmdb.438631,tmdb.841,tmdb.7", "Series tmdb.95396"], "Emby 有没有这几部：每种一句")
        ok(keys(r) == "1 2 6" && r?.allSatisfy(\.isBrief) == true && f.asks.allSatisfy { fields($0).isDisjoint(with: heavy) && $0["EnableTotalRecordCount"] == "false" }, "Emby 电影和剧的编号不混", keys(r))
        f = fake(); r = try? await client(.emby, f).matching([dune, cut], in: [film, tv, mix])
        same(f.asks.map { "\($0["ParentId"]) \($0["IncludeItemTypes"])" }.sorted(), ["m Movie", "t Series", "x Movie", "x Series"], "Emby 选了库的：放得了那一种的库各一句")
        ok(keys(r) == "1 6" && f.peak <= 2, "Emby 几个库里都有的只要一次", (keys(r), f.peak))
        f = fake(); _ = try? await client(.emby, f).matching((1...130).map { want(true, $0, [], nil) }, in: [])
        ok(f.asks.count == 1 && f.asks[0]["AnyProviderIdEquals"].split(separator: ",").count == 100 && f.asks[0]["AnyProviderIdEquals"].hasPrefix("tmdb.1,tmdb.2,"), "Emby 一次最多问一百个", f.asks.map { $0["AnyProviderIdEquals"].count })
        f = fake(deaf: true); r = try? await client(.emby, f).matching([dune, cut], in: [])
        same(keys(r), "1 6", "不认按编号问的服务器给回整个库：不是的不要")
        f = fake(); r = try? await client(.emby, f).matching([earth, dune], in: [])
        same([keys(r)] + f.asks.map { $0["AnyProviderIdEquals"] + $0["SearchTerm"] }.sorted(), ["1 4", "tmdb.438631", "流浪地球"], "Emby 没有编号的按名字找")
        f = fake(); r = try? await client(.emby, f).matching([dune], in: [], full: true)
        ok(f.asks.count == 1 && fields(f.asks[0]).isSuperset(of: ["MediaSources", "Overview", "People"]) && r?.first?.movie?.overview == "简介" && r?.first?.movie?.files.first?.source == "1" && r?.first?.isBrief == false, "Emby 要全的：一句就全了", r as Any)
        f = fake(); r = try? await client(.emby, f).matching([dune, earth], in: [], full: true)
        ok(keys(r) == "1 4" && r?.allSatisfy { !$0.isBrief && $0.movie?.overview == "简介" } == true && f.asks.filter { !$0["Ids"].isEmpty }.map { $0["Ids"] } == ["4"], "Emby 按名字找来的再取一次全的", (keys(r), f.asks.map { $0["Ids"] }))

        // Jellyfin：不能按编号问，拿名字去搜，只留是同一部的
        f = fake(); r = try? await client(.jellyfin, f).matching([dune], in: [])
        same(f.asks.map { $0["SearchTerm"] }.sorted(), ["Dune: Part One", "沙丘"], "Jellyfin 拿两个名字去搜")
        // 5 没有编号，名字一样、差一年
        ok(keys(r) == "1 5" && f.asks.allSatisfy { $0["AnyProviderIdEquals"].isEmpty && fields($0).isDisjoint(with: heavy) }, "Jellyfin 只留编号一样的；没有编号的看名字和年份", keys(r))
        same(keys(try? await client(.jellyfin, fake()).matching([want(true, nil, ["沙丘"], 1985)], in: [])), "2", "Jellyfin 要找的没有编号：名字一样、差一年")
        same(keys(try? await client(.jellyfin, fake()).matching([want(true, nil, ["沙丘"], 1990), want(true, nil, ["沙丘"], nil), want(true, 5, ["流浪地球"], 2023)], in: [])), "", "Jellyfin 年份差得多、说不准的不要")
        same(keys(try? await client(.jellyfin, fake()).matching([want(false, 438_631, ["沙丘"], 2000), cut], in: [])), "3 6", "Jellyfin 找剧的不给电影")
        f = fake(); _ = try? await client(.jellyfin, f).matching((1...6).map { (i: Int) in want(true, i, ["片\(i)"], 2000) }, in: [])
        same(f.asks.map { $0["SearchTerm"] }.sorted(), ["片1", "片2", "片3", "片4"], "Jellyfin 最多问四部")
        f = fake(); _ = try? await client(.jellyfin, f).matching([want(true, 1, ["Heat", "HEAT", "Heat 2"], 1995), want(true, 2, ["", "！"], 2000)], in: [])
        same(f.asks.map { $0["SearchTerm"] }.sorted(), ["Heat", "Heat 2"], "Jellyfin 一样的名字搜一次，空的不搜（会把整个库给回来）")
        f = fake(); r = try? await client(.jellyfin, f).matching([dune, earth, cut], in: [film, tv, mix])
        ok(f.peak <= 2, "Jellyfin 几个库、几部一起找，也最多两个同时", f.peak)
        ok(keys(r) == "1 5 4 6" && f.asks.allSatisfy { a in a["ParentId"] == "m" ? a["IncludeItemTypes"] == "Movie" : a["ParentId"] == "t" ? a["IncludeItemTypes"] == "Series" : a["ParentId"] == "x" }, "Jellyfin 选了库的每个库都找", (keys(r), f.asks.map { $0["ParentId"] + $0["IncludeItemTypes"] }))
        f = fake(); r = try? await client(.jellyfin, f).matching([dune], in: [], full: true)
        let last = f.asks.last
        ok(keys(r) == "1 5" && r?.allSatisfy { !$0.isBrief && $0.movie?.overview == "简介" && $0.movie?.files.first?.source == $0.key } == true, "Jellyfin 要全的", r as Any)
        ok(f.asks.count == 3 && Set((last?["Ids"] ?? "").split(separator: ",")) == ["1", "5"] && last.map(fields)?.isSuperset(of: ["MediaSources", "Overview", "People"]) == true, "Jellyfin 只把是的那几部取全", f.asks.map { $0["Ids"] })
        f = fake(); r = try? await client(.emby, f).matching([], in: [], full: true)
        ok(r?.isEmpty == true && f.asks.isEmpty, "没有要找的就不问")
    }

    // MARK: 按编号取

    private static func titles() async {
        for kind in [ExternalKind.jellyfin, .emby] {
            // 三的倍数的没有了
            let f = Fake { a in
                try await Task.sleep(nanoseconds: 3_000_000)
                return page(a["Ids"].split(separator: ",").filter { (Int($0) ?? 0) % 3 != 0 }.map { item((Int($0) ?? 0) % 2 == 0 ? "Series" : "Movie", String($0), "第 \($0) 部", 1, ["MediaSources": [["Id": String($0), "Path": "/a.mkv"]]]) }, 0)
            }
            let ids = (1...230).map(String.init), r = (try? await client(kind, f).titles(ids)) ?? [], asks = f.asks.filter { !$0["Ids"].isEmpty }, types = "Movie,Series,Video,MusicVideo"
            same(asks.map { "\($0["Ids"].split(separator: ",").count) \($0["Limit"]) \($0["IncludeItemTypes"])" }.sorted(), ["100 100 \(types)", "100 100 \(types)", "30 30 \(types)"] + (kind == .jellyfin ? [] : ["76 76 \(types)"]), "\(kind) 一次一百个，Emby 没给的一起再问一遍")
            ok(r.map(\.key) == ids.filter { Int($0)! % 3 != 0 } && f.peak == 2 && r.allSatisfy { !$0.isBrief && $0.isMovie == (Int($0.key)! % 2 == 1) }, "\(kind) 没有了的不在里面，次序不变", (r.count, f.peak))
            ok(asks.allSatisfy { fields($0).isSuperset(of: ["MediaSources", "AlternateMediaSources", "Overview", "People"]) && $0["EnableTotalRecordCount"] == "false" }, "\(kind) 按编号取的是全的")
            same(f.asks.count - asks.count, kind == .jellyfin ? 76 : 0, "\(kind) 没给的那几个：Jellyfin 一个个单独问")
            f.forget()
            let light = (try? await client(kind, f).titles(["1", "2"], brief: true)) ?? []
            ok(f.asks.count == 1 && fields(f.asks[0]).isDisjoint(with: heavy) && light.map(\.isBrief) == [true, true], "\(kind) 只看看还在不在的，要简要的", f.asks.map { $0["Fields"] })
            f.forget()
            ok((try? await client(kind, f).titles([]))?.isEmpty == true && f.asks.isEmpty, "\(kind) 一个编号都没有就不问")
        }

        // Emby 4.10：几个编号是同一部的（沙丘的两个版本、分在两块盘上的 Dark），一起问只回一个，单独问才都有
        let groups = [["23", "78", "79"], ["32", "80"], ["9"]]
        var g = Fake { a in
            let asked = a["Ids"].split(separator: ",").map(String.init)
            return page(groups.compactMap { l in l.first(where: asked.contains) }.map { item($0 == "32" || $0 == "80" ? "Series" : "Movie", $0, "第 \($0) 部", 1, ["Path": "/m/\($0).mkv"]) })
        }
        let both = (try? await client(.emby, g).titles(["78", "23", "80", "没了", "32", "9", "79"], brief: true)) ?? []
        ok(both.map(\.slot).sorted() == ["23", "78", "79", "9", "tv/32", "tv/80"] && g.asks.map { $0["Ids"] } == ["78,23,80,没了,32,9,79", "78,80,没了,79", "没了,79", "没了"], "几个编号是同一部的，一个都不能少", g.asks.map { $0["Ids"] })
        g = Fake { _ in page([item("Movie", "1", "不相干", 1)]) }
        _ = try? await client(.emby, g).titles(["2", "3"])
        same(g.asks.map(\.line).sorted(), ["GET /emby/Users/USER/Items", "GET /emby/Users/USER/Items/2", "GET /emby/Users/USER/Items/3"], "不认编号、总给那几部的：换成一部部单独取，不一直问下去")

        // Jellyfin 上看到一半的那一份，后来添了更清楚的，它就不当头了：列表里不给，单独问才有。10.8 列表里给，种类写的是 Video，没有单独问的那一句
        let (low, high): (JSON, JSON) = (["Id": "b2", "Path": "/m/HD.mkv"], ["Id": "a1", "Path": "/m/4K.mkv"])
        for old in [false, true] {
            let f = Fake { a in
                if !a["Ids"].isEmpty { return page([item("Movie", "a1", "沙丘", 1, ["MediaSources": [high, low]])] + (old ? [item("Video", "b2", "沙丘", 1, ["Path": "/m/HD.mkv", "MediaSources": [low]])] : [])) }
                return old ? Fake.Reply("", 405) : a.line == "GET /Items/b2" && a["userId"] == "USER" ? Fake.Reply(item("Movie", "b2", "沙丘", 1, ["Path": "/m/HD.mkv", "MediaSources": [low, high]])) : nil
            }
            for brief in [false, true] {
                let r = (try? await client(.jellyfin, f).titles(["a1", "b2", "没了"], brief: brief)) ?? []
                same(r.map { "\($0.key) \($0.movie?.files.first?.name ?? "")" }, brief ? ["a1 沙丘.mkv", "b2 HD.mkv"] : ["a1 4K.mkv", "b2 HD.mkv"], "Jellyfin\(old ? " 10.8" : "") 不当头的那个版本也还在\(brief ? "（简要的）" : "")")
                if !brief { ok(r.count == 2 && !r[0].isBrief && r[1].isBrief == old && r[1].movie?.files.count == (old ? 1 : 2), "Jellyfin\(old ? " 10.8" : "") 只说得出它自己的，不算取全了", r) }
            }
        }
        same(await trap { try await client(.jellyfin, Fake { $0["Ids"].isEmpty ? Fake.Reply("", 401) : page([]) }).titles(["1"]) }, "sign-in", "单独问的时候令牌作废了：不能当成没有了")

        /// 问 id 那个条目，几份文件：「键 名字 条目 媒体源」
        func files(_ kind: ExternalKind, _ id: String, _ path: String, _ sources: [JSON]) async -> [String] {
            let f = Fake { _ in page([item("Movie", id, "沙丘", 1, ["Path": path, "MediaSources": sources])]) }
            let m = try? await client(kind, f).titles([id]).first?.movie
            ok(m?.key == id && m?.files.first?.key == id, "\(kind) 路径里的编号是问的那个", m as Any)
            return m?.files.map { "\($0.key) \($0.name) \($0.item ?? "-") \($0.source ?? "-")" } ?? []
        }
        func source(_ id: String, _ name: String, _ item: String? = nil) -> JSON { ["Id": id, "ItemId": item.map { $0 as Any } ?? NSNull(), "Path": "/m/\(name).mkv"] }
        let em = [source("mediasource_23", "4K", "23"), source("mediasource_78", "HD", "78")], jf = [source("a1", "4K"), source("b2", "HD")]
        same(await files(.emby, "23", "/m/4K.mkv", em), ["23 4K.mkv 23 mediasource_23", "23~mediasource_78 HD.mkv 78 mediasource_78"], "Emby 问的是哪一份，哪一份在前")
        same(await files(.emby, "78", "/m/HD.mkv", em), ["78 HD.mkv 78 mediasource_78", "78~mediasource_23 4K.mkv 23 mediasource_23"], "Emby 问的是另一份")
        same(await files(.jellyfin, "b2", "/m/HD.mkv", jf), ["b2 HD.mkv b2 b2", "b2~a1 4K.mkv b2 a1"], "Jellyfin 问的是另一份")
        // Emby 4.7 不说哪一份是哪个条目：按文件认，不然列表里写着 HD、点开成了 4K
        same(await files(.emby, "19", "/m/HD.mkv", jf), ["19 HD.mkv 19 b2", "19~a1 4K.mkv 19 a1"], "老的 Emby 问的是另一份")
        same(await files(.emby, "19", "", jf), ["19 4K.mkv 19 a1", "19~b2 HD.mkv 19 b2"], "说不准是哪一份的照服务器的次序")
        same(await files(.emby, "23", "/m/4K.mkv", em + [source("mediasource_78", "HD", "78"), ["Path": "/m/没有编号.mkv"], source("mediasource_9", "壳", "9").merging(["Type": "Placeholder"]) { $1 }]).count, 2, "重的、没有编号的、空壳不要")
        let none = Fake { a in page([item("Movie", "1", "没有文件"), item("Movie", "2", "空壳", 1, ["MediaSources": [["Id": "2", "Type": "Placeholder"]]]), item("Series", "3", "剧")].filter { a["Ids"].split(separator: ",").map(String.init).contains($0["Id"] as? String ?? "") }) }
        same((try? await client(.emby, none).titles(["1", "2", "3"]))?.map(\.key), ["3"], "没有能放的文件的不要")
    }

    // MARK: 有哪几季

    private static func seasons() async {
        func ask(_ items: [JSON], _ kind: ExternalKind = .jellyfin) async -> (list: [ExternalSeason], ask: Fake.Ask?) {
            let f = Fake { $0.line.hasSuffix("/Shows/a b/Seasons") ? page(items) : nil }
            return ((try? await client(kind, f).seasons(of: "a b")) ?? [], f.asks.first)
        }
        func season(_ id: String, _ n: Int?, _ count: Int?, _ more: JSON = [:]) -> JSON {
            var o = item("Season", id, n.map { "第 \($0) 季" } ?? "别的", 2, more)
            o["IndexNumber"] = n; o["ChildCount"] = count
            return o
        }
        func text(_ l: [ExternalSeason]) -> String { l.map { "\($0.number):\($0.count)\($0.key == nil ? "*" : "")" }.joined(separator: " ") }
        for kind in [ExternalKind.jellyfin, .emby] {
            let r = await ask([season("s2", 2, 8), season("s0", 0, 1), season("s1", 1, 9, ["ImageTags": ["Primary": "t"], "ProductionYear": 2022, "ProviderIds": ["Tvdb": "1"]])], kind)
            same(text(r.list), "0:1 1:9 2:8", "\(kind) 每季几集，按季号排")
            ok(r.ask?["UserId"] == "USER" && r.ask.map(fields)?.contains("ChildCount") == true && r.ask?["IsMissing"] == "false" && r.ask?["EnableUserData"] == "true", "\(kind) 怎么问的", r.ask?.url as Any)
            let one = r.list.first { $0.number == 1 }
            ok(one?.key == "s1" && one?.name == "第 1 季" && one?.year == 2022 && day(one?.added) == "2" && one?.episodes.isEmpty == true && one?.poster?.hasSuffix("/Items/s1/Images/Primary?tag=t&maxWidth=780&quality=90") == true, "\(kind) 一季的资料", one as Any)
        }
        func list(_ items: [JSON]) async -> String { text(await ask(items).list) }
        same(await list([season("s1", 1, 3), season("s2", 2, 0), season("s3", 3, -1)]), "1:3", "没有集的季不要")
        same(await list([season("s1", 1, nil), season("s2", 2, nil)]), "1:1 2:1", "服务器不说几集：当有")
        same(await list([["Id": "s1", "IndexNumber": 1, "ChildCount": 2], item("Episode", "e", "集", 1, ["IndexNumber": 2])]), "1:2", "没写种类的算季，别的不算")
        same(await list([season("s1", 1, 3), season("s1b", 1, 2), season("s2", 2, 1)]), "1:5* 2:1", "同一季分成两个条目：并起来，按季号取集")
        same(await list([season("s1", 1, 3), season("s1b", 1, 0)]), "1:3", "另一个是空的就不用并")
        // 「Season 1」有海报、有资料，「Season 01」什么都没有：哪个在前都一样
        let rich = season("s1", 1, 3, ["ImageTags": ["Primary": "t"], "ProductionYear": 2022, "ProviderIds": ["Tvdb": "1"]]), poor = season("s1b", 1, 2, ["Name": NSNull(), "DateCreated": "2026-01-09T08:00:00Z"])
        for l in [[rich, poor], [poor, rich]] {
            let s = await ask(l).list.first
            ok(s?.poster != nil && s?.year == 2022 && s?.name == "第 1 季" && day(s?.added) == "9" && s?.count == 5, "并起来的一季，有的都留着", s as Any)
        }
        same(await list([season("u", nil, 4)]), "1:4", "没写第几季、只有它：第 1 季")
        same(await list([season("s1", 1, 3), season("u", nil, 4)]), "0:4 1:3", "没写第几季的放进特别篇")
        same(await list([season("s0", 0, 1), season("s2", 2, 3), season("u", nil, 4)]), "0:1 1:4 2:3", "特别篇那一格占了，放进第 1 季")
        same(await list([season("s0", 0, 1), season("s1", 1, 3), season("s2", 2, 3), season("u", nil, 4)]), "0:1 1:3 2:3 3:4", "都占了就排在最后")
        same(await list([]), "", "一季都没有")
        let year = await ask([season("s1", 1, 1, ["ProductionYear": 2026, "ProviderIds": JSON()])]).list
        ok(year.count == 1 && year[0].year == nil, "没有资料的季，年份是文件的日期：不要", year)
        same(await trap { try await client(.emby, Fake { _ in nil }).seasons(of: "x") }, "not found", "剧没了")

        // 服务器说一季都没有、每季都是 0 集，集却是有的：按集来归
        func episode(_ id: String, _ parent: Int?, _ n: Int?, _ season: String? = nil, _ more: JSON = [:]) -> JSON {
            var o: JSON = ["Id": id, "Type": "Episode", "Name": "集 \(id)"]
            o["ParentIndexNumber"] = parent; o["IndexNumber"] = n; o["SeasonId"] = season
            return o.merging(more) { $1 }
        }
        /// 「季 | 一共问了几句」
        func gather(_ seasons: [JSON], _ kind: ExternalKind = .emby, _ answer: @escaping () throws -> Fake.Reply) async -> (text: String, list: [ExternalSeason], asks: [Fake.Ask]) {
            let f = Fake { a in a.line.hasSuffix("/Shows/a b/Seasons") ? page(seasons) : a.line.hasSuffix("/Shows/a b/Episodes") ? try answer() : nil }
            var l: [ExternalSeason] = []
            let e = await trap { l = try await client(kind, f).seasons(of: "a b") }
            return ("\(e == "-" ? text(l) : e) | \(f.asks.count)", l, f.asks)
        }
        let empty = [season("s1", 1, 0), season("s2", 2, 0)], two = [episode("2", 1, 2, "s1"), episode("1", 1, 1, "s1"), episode("3", 2, 1, "s2")]
        for kind in [ExternalKind.jellyfin, .emby] {
            let r = await gather(empty, kind) { page(two) }, q = r.asks.last
            ok(r.text == "1:2 2:1 | 2" && r.list.map(\.key) == ["s1", "s2"], "\(kind) 每季都说是 0 集，集却是有的", r.list)
            ok(q?["UserId"] == "USER" && q?["IsMissing"] == "false" && q?["EnableUserData"] == "false" && q?["SeasonId"] == "" && q?["Season"] == "" && q?["Fields"] == "", "\(kind) 归季的那一句：不带季，只要最少的几样", q?.url as Any)
        }
        same(await gather([]) { page(two + [episode("s", 0, 1, "s0")]) }.text, "0:1 1:2 2:1 | 2", "没有季，集却是有的，带着特别篇")
        same(await gather([]) { page([episode("1", 1, 1, "s1"), episode("2", 1, 2, "s1b"), episode("3", 2, 1), episode("4", 3, 1, "s3")]) }.text, "1:2* 2:1* 3:1 | 2", "同一季的集写着两个季的编号、没写编号的：按季号取")
        same(await gather([]) { page([episode("1", 1, 1, "s1"), episode("1b", 1, 1, "s1"), episode("x", 1, nil, "s1"), episode("v", 1, 9, "s1", ["LocationType": "Virtual"]), item("Season", "s1", "季", 1, ["ParentIndexNumber": 5])]) }.text, "1:2 | 2", "同一集的两份算一集；还没播的、不是集的不算")
        same(await gather([]) { page([episode("1", nil, 1, "u"), episode("2", nil, 2, "u")]) }.text, "1:2 | 2", "集都没写第几季：第 1 季")
        same(await gather([]) { page([episode("1", nil, 1, "u"), episode("2", 1, 1, "s1")]) }.text, "0:1 1:1 | 2", "有几集没写第几季：放进特别篇")
        same(await gather(empty) { page([]) }.text, " | 2", "真的是空壳")
        same(await gather([season("s1", 1, 3), season("s2", 2, 0)]) { page(two) }.text, "1:3 | 1", "平常的剧不多问")
        same(await gather([season("u", nil, 4)]) { page(two) }.text, "1:4 | 1", "只有没写第几季的也不多问")
        var wrong: [String] = []
        for r in [Fake.Reply("", 404), Fake.Reply("", 403), Fake.Reply("<html>"), Fake.Reply("", 500)] { wrong.append(await gather(empty) { r }.text) }
        same(wrong, [" | 2", " | 2", " | 2", " | 3"], "归季的那一句出了错：当没有，不抛（服务器忙的再试一次）")
        same(await gather(empty) { throw ExternalError.unreachable }.text, " | 3", "归季的那一句断了：再试一次，还不行就当没有")
        same(await gather(empty) { throw ExternalError.cancelled }.text, "cancelled | 2", "取消了的不能当成没有")
    }

    // MARK: 列表里的一条

    private static func light() async {
        /// 「文件名 封装 大小 是不是光盘」
        func file(_ more: JSON, _ name: String = "沙丘") async -> String {
            let p = try? await client(.jellyfin, Fake { _ in page([item("Movie", "7", name, 1, ["ProductionYear": 2021].merging(more) { $1 })]) }).page(in: film, sort: .added, at: 0)
            guard let m = p?.titles.first?.movie, let f = m.files.first else { return "没有" }
            ok(m.brief == true && m.files.count == 1 && f.key == "7" && f.item == "7" && f.source == nil && m.overview == nil && m.people == nil && f.name.hasSuffix("." + f.container), "列表里的一条 \(f.name)", m)
            return "\(f.name) \(f.container) \(f.size.map(String.init) ?? "-")\(f.disc == true ? " 光盘" : "")"
        }
        let hd: JSON = ["Width": 1920, "Height": 804], list: [(JSON, String, String)] = [
            (["Path": "/m/Dune.2021.2160p.WEB-DL.DV.HEVC.mkv", "Container": "mkv", "Width": 3840, "Height": 1600], "Dune.2021.2160p.WEB-DL.DV.HEVC.mkv mkv -", "名字里有规格的原样"),
            (["Path": "D:\\Films\\Dune (2021)\\Dune (2021).MKV", "Width": 3840, "Height": 1600], "Dune (2021) 2160p.mkv mkv -", "名字里没有分辨率的补上"),
            (["Path": "/m/沙丘.2021.mp4", "Container": "mov,mp4,m4a,3gp,3g2,mj2", "Size": 5_000_000_000].merging(hd) { $1 }, "沙丘.2021 1080p.mp4 mp4 5000000000", "封装是 ffprobe 的原话"),
            (["Path": "/m/沙丘.2021.mkv", "Container": "mkv,webm"], "沙丘.2021.mkv mkv -", "没探过、不知道分辨率的"),
            (["Path": "/m/12345.mkv"].merging(hd) { $1 }, "沙丘 (2021) 1080p.mkv mkv -", "没有意义的文件名"),
            (["Path": "/m/Remote (2020)/Remote (2020).strm", "Container": "mov,mp4,m4a,3gp,3g2,mj2", "Size": 34].merging(hd) { $1 }, "Remote (2020) 1080p.mp4 mp4 -", ".strm 探过的：不要那个小文本文件的大小"),
            (["Path": "/m/Remote (2020)/Remote (2020).strm"], "Remote (2020).strm strm -", ".strm 没探过的"),
            (["Path": "/m/Remote (2020)/Remote (2020).strm", "Container": "strm"], "Remote (2020).strm strm -", ".strm 封装写着 strm 的"),
            (["Path": "/m/Dune (2021)", "VideoType": "BluRay", "Width": 1920, "Height": 1080], "Dune (2021) 1080p.m2ts m2ts - 光盘", "蓝光文件夹"),
            (["Path": "/m/Dune (2021)/BDMV", "Container": "bluray"], "沙丘 (2021).m2ts m2ts - 光盘", "蓝光文件夹，Emby 的写法"),
            (["Path": "/m/Dune (2021)", "VideoType": "Dvd", "Container": "dvd", "Width": 720, "Height": 576], "Dune (2021) 576p.vob vob - 光盘", "DVD 文件夹"),
            (["Path": "/m/Dune.2021.iso", "VideoType": "Iso", "Size": 40_000_000_000], "Dune.2021.iso iso 40000000000 光盘", "镜像"),
            (["Container": "mkv"].merging(hd) { $1 }, "沙丘 (2021) 1080p.mkv mkv -", "不给看路径的"),
            ([:], "沙丘 (2021).mkv mkv -", "什么都没说的"),
            (["ProductionYear": NSNull(), "PremiereDate": "0001-01-01T00:00:00Z"], "沙丘.mkv mkv -", "没有年份的"),
        ]
        for (o, want, name) in list { same(await file(o), want, "列表里：\(name)") }
        same(await file(["Path": NSNull()], "Face/Off"), "Face Off (2021).mkv mkv -", "列表里：片名里有斜杠")

        // 没写多大的（探过的 .strm）：码率 × 片长
        func about(_ o: JSON) -> Int64? {
            guard let d = try? JSONSerialization.data(withJSONObject: o), let s = try? JSONDecoder().decode(EmbySource.self, from: d) else { return -1 }
            return EmbyClient.about(s)
        }
        same([about(["Size": 34, "Bitrate": 3_185_396, "RunTimeTicks": 200_000_000]), about(["Bitrate": "8000000", "RunTimeTicks": 72_000_000_000]), about(["Size": 9_000_000, "Bitrate": 8_000_000, "RunTimeTicks": 72_000_000_000]),
              about(["Size": 0]), about(["Bitrate": 1_962_527]), about(["Bitrate": 0, "RunTimeTicks": 5]), about(["Bitrate": -3, "RunTimeTicks": 5]), about(["Bitrate": 1e18, "RunTimeTicks": 9e18])],
             [7_963_490, 7_200_000_000, nil, nil, nil, nil, nil, nil], "没写多大的拿码率算；写着的、算不出来的不算")

        let one = item("Movie", "7", "Dune (2021) {tmdb-438631}", 3, ["OriginalTitle": "Dune", "PremiereDate": "2021-09-15T00:00:00Z", "CommunityRating": 7.84, "Genres": ["科幻"], "RunTimeTicks": 93_000_000_000,
                                                                      "ImageTags": ["Primary": "p", "Logo": "l"], "BackdropImageTags": ["b"], "ProviderIds": ["Imdb": "tt1160419"]])
        let series = item("Series", "8", "Dark", 4, ["Path": "/tv/Dark (2017)", "ProviderIds": ["Tmdb": "70523"], "People": [["Name": "甲", "Type": "Actor"]]])
        let r = try? await client(.emby, Fake { _ in page([one, series]) }).page(in: mix, sort: .added, at: 0)
        let m = r?.titles.first?.movie, s = r?.titles.last?.show
        ok(m?.title == "Dune" && m?.original == nil && m?.year == 2021 && m?.tmdb == 438_631 && m?.imdb == "tt1160419" && m?.rating == 7.84 && m?.genres == ["科幻"] && m?.runtime == 155 && day(m?.added) == "3"
            && m?.images?.poster?.contains("/Items/7/Images/Primary?tag=p") == true && m?.images?.backdrop?.contains("Backdrop/0?tag=b") == true && m?.images?.logo?.contains("Logo?tag=l") == true, "画卡片的几样都有", m as Any)
        ok(s?.title == "Dark" && s?.year == 2017 && s?.tmdb == 70_523 && s?.brief == true && s?.seasons.isEmpty == true && day(s?.added) == "4", "列表里的一部剧", s as Any)
    }

    // MARK: 出了事

    private static func trouble() async {
        /// 前 first 次照 how 回，往后好好回：「出了什么错 一共问了几次」
        func run(_ first: Int, _ go: @escaping (EmbyClient) async throws -> Void, _ how: @escaping () throws -> Fake.Reply) async -> String {
            let left = Box(first), f = Fake { _ in
                if left.value > 0 { left.value -= 1; return try how() }
                return page([item("Movie", "1", "甲")])
            }
            let e = await trap { try await go(client(.jellyfin, f)) }
            return "\(e) \(f.asks.count)"
        }
        func slowDown(_ s: String) -> Fake.Reply { var r = Fake.Reply("slow down", 429); r.headers["Retry-After"] = s; return r }
        let turn: (EmbyClient) async throws -> Void = { _ = try await $0.page(in: nil, sort: .added, at: 0) }, look: (EmbyClient) async throws -> Void = { _ = try await $0.search("甲", in: []) }
        same(await run(1, turn) { Fake.Reply("busy", 503) }, "- 2", "忙的时候再试一次")
        same(await run(1, turn) { throw ExternalError.unreachable }, "- 2", "断了一下再试一次")
        same(await run(9, turn) { Fake.Reply("busy", 503) }, "http 503 2", "一直忙：试两次")
        same(await run(9, turn) { Fake.Reply("", 401) }, "sign-in 1", "令牌作废：不再试")
        same(await run(9, turn) { Fake.Reply("<html>") }, "bad response 1", "回了网页")
        same(await run(9, turn) { slowDown("120") }, "http 429 1", "让等两分钟的：先交差")
        same(await run(1, turn) { slowDown("0") }, "- 2", "让等一下的")
        same(await run(9, look) { Fake.Reply("busy", 503) }, "http 503 1", "搜索时人在看着：不再试")

        // 取消了马上停，还没问的不问
        let roots = (0..<6).map { ExternalRoot(id: "m\($0)", name: "库 \($0)", type: "movies") }
        let f = Fake { _ in try await Task.sleep(nanoseconds: 5_000_000_000); return page([]) }, t0 = Date()
        let job = Task { await trap { try await client(.jellyfin, f).newest(in: roots, limit: 60) } }
        while f.asks.count < 2, Date().timeIntervalSince(t0) < 3 { try? await Task.sleep(nanoseconds: 1_000_000) }
        job.cancel()
        let e = await job.value
        ok(e == "cancelled" && Date().timeIntervalSince(t0) < 3 && f.asks.count == 2, "取消了马上停", (e, Date().timeIntervalSince(t0), f.asks.count))
        // 有一个库出了错：别的不等了
        let g = Fake { a in
            if a["ParentId"] == "m0" { return Fake.Reply("", 401) }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return page([])
        }, t1 = Date()
        same(await trap { try await client(.emby, g).newest(in: roots, limit: 60) }, "sign-in", "有一个库出了错")
        ok(Date().timeIntervalSince(t1) < 3 && g.asks.count <= 3, "出了错别的不等了", (Date().timeIntervalSince(t1), g.asks.count))
    }

    // MARK: 留哪些

    private static func kept() {
        /// 别的版本写在 more 里。full：取全了的
        func movie(_ key: String, _ more: [String] = [], full: Bool = false, day: Int = 1) -> ExternalMovie {
            let files = ([key] + more).enumerated().map { n, i in ExternalFile(key: n == 0 ? key : "\(key)~s\(i)", name: "\(i).mkv", container: "mkv", item: i, source: full ? "s\(i)" : nil) }
            return ExternalMovie(key: key, title: "片 \(key)", overview: full ? "简介" : nil, added: String(format: "2026-01-%02dT08:00:00Z", day), files: files, brief: full ? nil : true)
        }
        func show(_ key: String, _ seasons: Int = 0, full: Bool = false, day: Int = 1) -> ExternalShow {
            ExternalShow(key: key, title: "剧 \(key)", overview: full ? "简介" : nil, added: String(format: "2026-01-%02dT08:00:00Z", day), seasons: (0..<seasons).map { ExternalSeason(number: $0 + 1, count: 1, episodes: []) }, brief: full ? nil : true)
        }
        /// 「1* 2 tv/a」：带 * 的是全的
        func text(_ c: ExternalCatalog) -> String { (c.movies.map { $0.key + ($0.brief == true ? "" : "*") } + c.shows.map { "tv/" + $0.key + ($0.brief == true ? "" : "*") }).joined(separator: " ") }
        func paths(_ m: ExternalMovie?) -> String { m?.files.map { "\($0.key)=\($0.item ?? "-")" }.joined(separator: " ") ?? "没有" }

        let a = "ext:aaaa0001/", b = "ext:bbbb0002/"
        same(ExternalCatalog.pins("aaaa0001", [(a + "12", nil), (a + "15~mediasource_16", nil), (a + "tv/7/2", nil), (a + "tv/8", nil), (a + "99", a + "tv/9/1"), (a + "98~s1", a + "tv/9/1"), (b + "13", nil), (b + "tv/5/1", nil), (b + "97", b + "tv/3/1"),
                                               ("/电影/片库自己的.mkv", nil), ("/剧集/片库自己的/01.mkv", "/剧集/片库自己的")]).sorted(), ["12", "15", "tv/7", "tv/8", "tv/9"], "用着哪些：几个版本算一部，集算它的剧，别的服务器的不算")
        same([ExternalTitle.movie(movie("1")).slot, ExternalTitle.show(show("1")).slot], ["1", "tv/1"], "电影和剧的键不会撞")

        // 最新的换掉旧的；用着的留下
        var c = ExternalCatalog()
        c.take(ExternalNews(movies: [movie("1"), movie("2")], shows: [show("a")]), pins: [], now: 100)
        ok(text(c) == "1 2 tv/a" && c.truncated && c.gone == nil && c.checked == nil, "头一轮", c)
        c.take(ExternalNews(movies: [movie("3"), movie("1")], shows: [show("b")], whole: true), pins: ["2", "tv/a"], now: 200)
        ok(text(c) == "3 1 2 tv/b tv/a" && c.checked == 200, "用着的不在最新里也留着，新的在前", text(c))
        c.take(ExternalNews(movies: [movie("4")]), pins: ["tv/a"], now: 300)
        ok(text(c) == "4 tv/a" && c.checked == 200, "用不着了的不留；没有都核对过的不算核对", text(c))
        same(c.missing(["4", "9", "tv/a", "tv/z", "8"]), ["8", "9", "tv/z"], "缺着哪些")

        // 点开过的：最近的八十部，电影和剧一起算
        c = ExternalCatalog()
        for i in 1...100 { c.put(i % 2 == 0 ? .movie(movie("\(i)", full: true)) : .show(show("\(i)", 1, full: true)), now: Double(i)) }
        c.take(ExternalNews(movies: [movie("new")]), pins: ["2"], now: 500)
        ok(c.movies.count + c.shows.count == 82 && c.movie("22") != nil && c.show("21") != nil && c.movie("20") == nil && c.show("19") == nil && c.movie("2") != nil, "只是点开过的留最近八十部，用着的另算", text(c))

        // 点开过的已经取全了：最新的那一批里是简要的，不能换回去
        c = ExternalCatalog()
        c.take(ExternalNews(movies: [movie("1")], shows: [show("a")]), pins: [], now: 1)
        c.put(.movie(movie("1", ["5"], full: true)), now: 50)
        c.put(.show(show("a", 2, full: true)), now: 60)
        c.take(ExternalNews(movies: [movie("2", day: 9), movie("1", day: 8)], shows: [show("a", day: 7)]), pins: [], now: 100)
        ok(text(c) == "2 1* tv/a*" && c.movie("1")?.files.count == 2 && c.show("a")?.seasons.count == 2 && day(c.movie("1")?.added) == "8" && day(c.show("a")?.added) == "7" && c.movie("1")?.opened == 50, "取全了的还是全的，只跟着改入库时间", c)
        // 简要的跟着换新的；只取了资料的剧，知道有哪几季的留着
        var fresh = movie("2", day: 9)
        fresh.title = "改了名字"
        c.take(ExternalNews(movies: [fresh]), pins: [], now: 200)
        ok(c.movie("2")?.title == "改了名字" && c.movie("1") != nil && c.show("a")?.opened == 60, "简要的跟着换", c)
        c.put(.show(show("a", full: true)), now: 70)
        ok(c.show("a")?.seasons.count == 2 && c.shows.count == 1 && c.show("a")?.opened == 70, "没问有哪几季的，原来知道的留着", c.shows)
        // 补回来的刚好也点开过：点开的时间不能抹掉，不然下一轮就当没点开过
        c.take(ExternalNews(found: [.movie(movie("1", ["5"], full: true)), .show(show("a", 2, full: true))]), pins: ["1", "tv/a"], now: 300)
        c.take(ExternalNews(), pins: [], now: 400)
        same(text(c), "1* tv/a*", "补回来的那一部也点开过")

        // 服务器上没有了的
        c = ExternalCatalog()
        c.take(ExternalNews(movies: [movie("1"), movie("2")], shows: [show("a")]), pins: [], now: 1)
        c.take(ExternalNews(asked: ["1", "2", "tv/a"], there: ["2"]), pins: ["1", "2", "tv/a"], now: 2)
        ok(text(c) == "2" && c.gone == ["1", "tv/a"], "没有了的拿掉，用着的记下来", (text(c), c.gone as Any))
        same(c.missing(["1", "2", "tv/a"]), ["1", "tv/a"], "没有了的还接着问：说不定又放回来")
        c.take(ExternalNews(), pins: ["1", "2", "tv/a"], now: 3)
        same(c.gone, ["1", "tv/a"], "这一轮没问的照旧")
        c.take(ExternalNews(found: [.movie(movie("1", full: true))], asked: ["1", "tv/a"], there: ["1"]), pins: ["1", "2", "tv/a"], now: 4)
        ok(c.gone == ["tv/a"] && c.movie("1") != nil, "又放回来的", (text(c), c.gone as Any))
        c.take(ExternalNews(shows: [show("a")]), pins: ["1", "2", "tv/a"], now: 5)
        ok(c.gone == nil && c.show("a") != nil, "在最新的那一批里又出现了", (text(c), c.gone as Any))
        c.take(ExternalNews(asked: ["1", "2", "tv/a"]), pins: ["2"], now: 6)
        ok(c.isEmpty && c.gone == ["2"], "用不着的没有了就没有了", (text(c), c.gone as Any))
        c.take(ExternalNews(), pins: [], now: 7)
        same(c.gone, nil, "用不着了，也就不记了")

        // 一部片的几个版本各有各的编号，从哪个编号来的都还是那一条，用过的键都不变：看到哪儿了是照它记的
        for (old, want) in [(movie("23"), "23=23 78=78"), (movie("23", ["78"], full: true), "23=23 23~s78=78")] {
            c = ExternalCatalog()
            c.take(ExternalNews(movies: [old]), pins: ["23"], now: 1)
            c.put(.movie(movie("78", ["23"], full: true)), now: 2)
            ok(text(c) == "23*" && paths(c.movies.first) == want && c.movies.first?.opened == 2, "从另一个版本的编号来的", (text(c), paths(c.movies.first)))
            ok(c.movie("78")?.key == "23" && c.missing(["23", "78"]).isEmpty, "哪个编号都找得到它")
            c.put(.movie(movie("23", ["78"], full: true)), now: 3)
            same(paths(c.movies.first), want, "再从原来的编号来，键还是那几个")
            c.take(ExternalNews(movies: [movie("78"), movie("23")]), pins: ["78"], now: 4)
            ok(text(c) == "23*" && c.movies.count == 1, "最新的那一批里换了代表的版本", text(c))
            c.take(ExternalNews(), pins: ["78"], now: 5)
            same(text(c), "23*", "用着的是另一个版本，也留着")
        }
        // 两个编号都先当成两部收着了（列表里的是简要的，看不出是一部），取全一看是同一部
        c = ExternalCatalog()
        c.take(ExternalNews(movies: [movie("78")]), pins: [], now: 1)
        c.put(.movie(movie("23")), now: 2)
        c.put(.movie(movie("78", ["23"], full: true)), now: 3)
        ok(c.movies.count == 1 && Set(c.movies.flatMap(\.files).map { "\($0.key)=\($0.item ?? "")" }) == ["23=23", "78=78"] && c.movies[0].files[0].key == c.movies[0].key, "两条并成一条，两个键都在", c.movies.map(paths))
        // 看着的是 78，清单里只有列表给的 23：补回来的那一份，78 这个键得在
        c = ExternalCatalog()
        c.take(ExternalNews(movies: [movie("23")]), pins: ["78"], now: 1)
        same(c.missing(["78"]), ["78"], "简要的看不出还有哪个版本")
        c.take(ExternalNews(movies: [movie("23")], found: [.movie(movie("78", ["23"], full: true))], asked: ["78"], there: ["78"]), pins: ["78"], now: 2)
        ok(c.movies.count == 1 && paths(c.movies.first) == "23=23 78=78" && c.missing(["78"]).isEmpty && c.gone == nil, "补回来的并进去，用着的键还在", c.movies.map(paths))
        c = ExternalCatalog()
        c.put(.movie(movie("23", ["78"], full: true)), now: 1)
        c.put(.movie(movie("78")), now: 2)
        ok(text(c) == "23*" && paths(c.movies.first) == "23=23 23~s78=78" && c.movies.first?.opened == 2, "只知道一份文件的，不换掉几份都知道的", c.movies)
        c.put(.movie(movie("78", full: true)), now: 3)
        same(paths(c.movies.first), "23=78", "原来那个版本删掉了：键还是原来的")
        for again in ["23", "78"] {
            var d = c
            d.put(.movie(movie(again, [again == "23" ? "78" : "23"], full: true)), now: 4)
            let keys = d.movies.flatMap(\.files).map(\.key)
            ok(d.movies.count == 1 && keys.count == 2 && Set(keys).count == 2 && d.movies[0].files[0].key == "23", "又放回来了（问的是 \(again)）：一个键只给一份文件", d.movies.map(paths))
        }
        // Emby 4.7 不说哪个版本是哪个条目：靠媒体源的编号认
        func old47(_ key: String, _ sources: [String]) -> ExternalMovie {
            ExternalMovie(key: key, title: "沙丘", files: sources.enumerated().map { ExternalFile(key: $0 == 0 ? key : "\(key)~\($1)", name: "\($1).mkv", container: "mkv", item: key, source: $1) })
        }
        c = ExternalCatalog()
        c.put(.movie(old47("19", ["hd", "4k"])), now: 1)
        for again in ["20", "19", "20"] {
            c.put(.movie(again == "20" ? old47("20", ["4k", "hd"]) : old47("19", ["hd", "4k"])), now: 2)
            ok(c.movies.map { $0.files.map { "\($0.key) \($0.source ?? "") \($0.item ?? "")" } } == [["19 hd 19", "19~4k 4k 20"]] && c.movie("20")?.key == "19", "老的 Emby 从 \(again) 来的", c.movies.map(\.files))
        }
        // Jellyfin 只说媒体源的编号：它就是那个版本的条目编号
        func jf(_ key: String, _ sources: [String]) -> ExternalMovie { old47(key, sources) }
        c = ExternalCatalog()
        c.put(.movie(jf("k", ["k"])), now: 1)
        c.put(.movie(jf("v", ["v", "k"])), now: 2)
        ok(paths(c.movies.first) == "k=k v=v" && c.movies.count == 1, "Jellyfin 添了一份更清楚的，当头的换了编号", c.movies.map(paths))
        // Jellyfin 10.8 的编号跟着种类走：添了一个版本、当头的换了，原来当头的那一份就换了编号。名字、大小都没变的还是它
        func sized(_ files: [(String, String, Int64)]) -> ExternalMovie {
            var m = jf(files[0].0, files.map(\.0))
            for i in files.indices { m.files[i].name = files[i].1; m.files[i].size = files[i].2 }
            return m
        }
        for (size, want) in [(Int64(33), ["25=25", "4e=af", "4e~9b=9b"]), (34, ["25=25", "25~af=af", "4e~9b=9b"])] {
            var d = ExternalCatalog()
            d.put(.movie(sized([("4e", "HD.mp4", 33), ("9b", "4K.mkv", 66)])), now: 1)
            d.take(ExternalNews(movies: [movie("25")]), pins: ["4e"], now: 2)
            d.put(.movie(sized([("25", "SD.mp4", 7), ("9b", "4K.mkv", 66), ("af", "HD.mp4", size)])), now: 3)
            ok(d.movies.count == 1 && d.movies[0].files.map { "\($0.key)=\($0.source ?? "")" }.sorted() == want, "换了编号，\(size == 33 ? "还是那一份" : "大小也变了，不是那一份")", d.movies.map(\.files))
            ok(d.movies.first?.files.allSatisfy { $0.item == "25" } == true, "没有了的那个编号不能留着：拿它放不了", d.movies.map(\.files))
            same(d.missing(["4e"]), size == 33 ? [] : ["4e"], "换了编号的，照原来的键\(size == 33 ? "找得到" : "找不到")")
            d.take(ExternalNews(), pins: ["4e"], now: 4)
            same(d.movies.count, 1, "换了编号的也留着")
        }
        // 不是一部的不能并
        c.put(.movie(jf("w", ["w", "x"])), now: 3)
        same(c.movies.map(\.key), ["k", "w"], "别的片子还是别的")

        // 老版本存着的整库的清单：认得出来，只留用着的
        let kept = "{\"version\":1,\"truncated\":false,\"stamp\":\"x|1\",\"movies\":[{\"key\":\"1\",\"title\":\"甲\",\"files\":[{\"key\":\"1\",\"name\":\"a.mkv\",\"container\":\"mkv\",\"item\":\"1\",\"source\":\"s1\"},{\"key\":\"1~s5\",\"name\":\"b.mkv\",\"container\":\"mkv\",\"item\":\"5\",\"source\":\"s5\"}]},"
            + "{\"key\":\"2\",\"title\":\"乙\",\"files\":[{\"key\":\"2\",\"name\":\"a.mkv\",\"container\":\"mkv\"}]},{\"key\":\"3\",\"title\":\"丙\",\"files\":[{\"key\":\"3\",\"name\":\"a.mkv\",\"container\":\"mkv\"}]}],"
            + "\"shows\":[{\"key\":\"1\",\"title\":\"剧\",\"seasons\":[]},{\"key\":\"2\",\"title\":\"剧\",\"seasons\":[{\"number\":1,\"count\":3,\"episodes\":[]}]}]}"
        guard var o = try? JSONDecoder().decode(ExternalCatalog.self, from: Data(kept.utf8)) else { return ok(false, "老版本存着的清单") }
        o.shrink(to: ["2", "5", "tv/2", "tv/9"])
        ok(text(o) == "1* 2* tv/2*" && o.truncated && o.stamp == nil && o.checked == 0 && o.show("2")?.seasons.count == 1, "老版本的清单只留用着的", o)
        same((try? JSONEncoder().encode(o)).flatMap { try? JSONDecoder().decode(ExternalCatalog.self, from: $0) }, o, "存下去读得回来")
    }

    // MARK: 问一轮

    /// 最新的一小批，加上用着的那几部还在不在（EmbyClient+Kept）：一轮几个请求，和服务器有多大没有关系
    private static func news() async {
        /// 服务器上有的，除了最新的那一批：编号 → 条目
        var more: [String: JSON] = ["9": item("Movie", "9", "用着的", 1, ["MediaSources": [["Id": "9", "Path": "/m/9.mkv"]]]), "b": item("Series", "b", "用着的剧", 1), "32": item("Series", "32", "Dark", 1), "80": item("Series", "80", "Dark", 1)]
        var c = ExternalCatalog(), now = 1_000_000.0
        /// 问一轮、并进清单：「Movie Series 9,b」，都问了些什么
        func turn(_ pins: Set<String>, after: Double = 600, _ kind: ExternalKind = .emby) async -> String {
            let f = Fake { [more] a in
                if a.line.hasSuffix("/Seasons") { return page([["Id": "s1", "Type": "Season", "IndexNumber": 1, "ChildCount": 2]]) }
                // Dark 分在两块盘上，有两个编号：一起问只回一个（Emby 4.10）
                let ids = a["Ids"].split(separator: ",").map(String.init), twin = ids.contains("32")
                if !ids.isEmpty { return page(ids.filter { !($0 == "80" && twin) }.compactMap { more[$0] }) }
                return a["IncludeItemTypes"].isEmpty ? nil : page(a["IncludeItemTypes"] == "Movie" ? [item("Movie", "1", "甲", 9), item("Movie", "2", "乙", 8)] : [item("Series", "a", "剧", 7)])
            }
            now += after
            do { c.take(try await client(kind, f).news(c, pins: pins, roots: [], limit: 40, now: now), pins: pins, now: now) } catch { return "\(error)" }
            return f.asks.map { a in a.line.hasSuffix("/Seasons") ? "季" : a["Ids"].isEmpty ? a["IncludeItemTypes"] : "\(a["Ids"])\(fields(a).contains("MediaSources") ? "*" : "")" }.sorted().joined(separator: " ")
        }
        func text() -> String { (c.movies.map { $0.key + ($0.brief == true ? "" : "*") } + c.shows.map { "tv/\($0.key):\($0.seasons.count)" }).joined(separator: " ") + (c.gone.map { " 没有了 " + $0.joined(separator: ",") } ?? "") }

        same([await turn([]), text()], ["Movie Series", "1 2 tv/a:0"], "什么都没用过：两句")
        same([await turn(["9", "tv/b"]), text()], ["9,b* Movie Series 季", "1 2 9* tv/a:0 tv/b:1"], "用着的、清单里没有的补回来，剧带着有哪几季")
        same(await turn(["9", "tv/b"]), "Movie Series", "都有了就不用再问")
        same([await turn(["9", "tv/b"], after: 90_000), text()], ["9,b Movie Series", "1 2 9* tv/a:0 tv/b:1"], "过了一天核对一遍还在不在，只要简要的；取全了的还是全的")
        let kept = more.removeValue(forKey: "9")
        same(await turn(["9", "tv/b"]), "Movie Series", "不到一天的不核对")
        same([await turn(["9", "tv/b"], after: 90_000), text()], ["9 9* 9,b Movie Series", "1 2 tv/a:0 tv/b:1 没有了 9"], "没有了的再确认一次，记下来")
        same([await turn(["9", "tv/b"]), text()], ["Movie Series", "1 2 tv/a:0 tv/b:1 没有了 9"], "说过没有了的，不每一轮都问")
        more["9"] = kept
        same([await turn(["9", "tv/b"], after: 90_000), text()], ["9* Movie Series b", "1 2 9* tv/a:0 tv/b:1"], "又放回来了的")
        // 一部剧的两个编号都用着
        c = ExternalCatalog()
        same([await turn(["tv/32", "tv/80"]), text()], ["32,80* 80* Movie Series 季 季", "1 2 tv/a:0 tv/32:1 tv/80:1"], "一部剧的两个编号，都补回来")
        same([await turn(["tv/32", "tv/80"], after: 90_000), text()], ["32,80 80 Movie Series", "1 2 tv/a:0 tv/32:1 tv/80:1"], "一部剧的两个编号，核对时一个都不能当成没有了")
        let was = c
        let f = Fake { a in a["Ids"].isEmpty ? page([]) : Fake.Reply("", 503) }
        same(await trap { _ = try await client(.emby, f).news(was, pins: ["tv/32"], roots: [], limit: 40, now: now + 90_000) }, "http 503", "没问成的不能当成没有了")
    }

    // MARK: 片名

    private static func texts() {
        let alike = [("ＤＵＮＥ：Ｐａｒｔ　Ｏｎｅ", "dune - part one"), ("復仇者聯盟：終局之戰", "复仇者联盟 终局之战"), ("Amélie", "AMELIE"), ("WALL·E", "wall-e"), ("你好，李焕英！", "你好李焕英"), ("Spider-Man: No Way Home", "spiderman no way home"), ("哈利・波特", "哈利·波特"), ("１９１７", "1917"), ("Pokémon", "pokemon")]
        for (a, b) in alike { ok(TitleText.bare(a) == TitleText.bare(b) && !TitleText.bare(a).isEmpty, "一样的片名 \(a)", (TitleText.bare(a), TitleText.bare(b))) }
        ok(TitleText.bare("沙丘") != TitleText.bare("沙丘2") && TitleText.bare("？！…").isEmpty && TitleText.bare("").isEmpty, "不一样的、只有标点的")
        same(["流浪地球", "唐人街探案3", "WALL·E 机器人", "復仇者", "重庆森林", "地心引力 Gravity"].map { TitleText.pinyin($0).map { "\($0.full) \($0.initials)" } ?? "-" }, ["liulangdiqiu lldq", "tangrenjietanan3 trjta3", "wallejiqiren wallejqr", "fuchouzhe fcz", "chongqingsenlin cqsl", "dixinyinligravity dxylgravity"], "拼音")
        ok(TitleText.pinyin("Dune") == nil && TitleText.pinyin("") == nil, "没有汉字的没有拼音")

        /// 「要找的字 | 年份 | 第几季」
        func ask(_ s: String) -> String { let q = TitleText.Query(s); return "\(q.text) | \(q.year.map(String.init) ?? "-") | \(q.season.map(String.init) ?? "-")" }
        let asks = [("沙丘 2021", "沙丘 | 2021 | -"), ("沙丘2021", "沙丘 | 2021 | -"), ("沙丘（2021）", "沙丘 | 2021 | -"), ("沙丘　２０２１年 ", "沙丘 | 2021 | -"), ("Dune [2021]", "Dune | 2021 | -"), ("人生切割术 第二季", "人生切割术 | - | 2"), ("人生切割术第 2 季", "人生切割术 | - | 2"),
                    ("Severance S02", "Severance | - | 2"), ("severance season 2", "severance | - | 2"), ("老友记 第十季", "老友记 | - | 10"), ("辛普森一家 第三十二季", "辛普森一家 | - | 32"), ("人生切割术 第二季 2025", "人生切割术 | 2025 | 2"), ("人生切割术 2025 第二季", "人生切割术 | 2025 | 2"),
                    ("第一季", "第一季 | - | -"), ("S1", "S1 | - | -"), ("S1m0ne", "S1m0ne | - | -"), ("2012", "2012 | 2012 | -"), ("  哈利   波特 ", "哈利 波特 | - | -"), ("Apollo 13", "Apollo 13 | - | -"), ("1080", "1080 | - | -"), ("x2019", "x2019 | - | -"),
                    // 乱写的季号不能崩
                    ("剧 第十二三季", "剧 第十二三季 | - | -"), ("剧 第二三十季", "剧 第二三十季 | - | -"), ("剧 第一二季", "剧 第一二季 | - | -")]
        for (s, want) in asks { same(ask(s), want, "搜索的话 \(s)") }
        ok(TitleText.Query(" ！ ").isEmpty && TitleText.Query("").isEmpty && !TitleText.Query("2012").isEmpty && !TitleText.Query("沙").isEmpty, "空的")

        func score(_ q: String, _ names: [String?], _ year: Int? = nil) -> Int {
            var n = TitleText.Names(names)
            n.pinyin = names.compactMap { $0.flatMap { TitleText.pinyin($0) } }
            return TitleText.score(TitleText.Query(q), n, year: year)
        }
        let dune: [String?] = ["沙丘", "Dune: Part One"], runner: [String?] = ["银翼杀手2049", "Blade Runner 2049"]
        let marks: [(String, [String?], Int?, Int)] = [
            ("沙丘", dune, 2021, 100), ("沙", dune, 2021, 90), ("dune", dune, 2021, 90), ("part", dune, 2021, 75), ("une", dune, 2021, 60), ("one dune", dune, 2021, 50), ("沙丘 one", dune, 2021, 48), ("星球", dune, 2021, 0), ("DUNE：PART ONE", dune, 2021, 100),
            ("沙丘 2021", dune, 2021, 100), ("沙丘 2022", dune, 2021, 100), ("沙丘 1984", dune, 2021, 0), ("沙丘 1984", ["沙丘", "Dune"], 1984, 100), ("沙丘 2021", ["沙丘"], nil, 100), ("沙丘 第二季", ["沙丘"], 2024, 100),
            ("shaqiu", dune, 2021, 70), ("sha", dune, 2021, 55), ("sq", dune, 2021, 55), ("shaqiu 2021", dune, 2021, 70), ("shaqiu 1984", dune, 2021, 0), ("s", dune, 2021, 0), ("lldq", ["流浪地球"], 2019, 55), ("lld", ["流浪地球"], 2019, 45), ("diqiu", ["流浪地球"], 2019, 42), ("流浪地球", ["流浪地球"], 2019, 100), ("流浪地球", ["流浪地球2"], 2023, 90),
            // 片名本身就是一个年份
            ("2012", ["2012"], 2009, 100), ("2012", dune, 2012, 40), ("2012", dune, 2021, 0), ("1917", ["1917"], 2019, 100), ("1917 2019", ["1917"], 2019, 100), ("1917 1980", ["1917"], 2019, 0), ("2019年", dune, 2019, 40), ("2019年", dune, 2021, 0),
            // 末尾的数字是片名里的，不是年份
            ("Blade Runner 2049", runner, 2017, 100), ("blade runner 2049", ["Blade Runner"], 1982, 0), ("银翼杀手 2049", runner, 2017, 100), ("银翼杀手2049", runner, 2017, 100), ("Blade Runner 2049 2017", runner, 2017, 100), ("Blade Runner 2049 (2017)", runner, 2017, 100),
            ("Blade Runner 2049 1990", runner, 2017, 0), ("Blade Runner 2017", runner, 2017, 90), ("runner 2049", runner, 2017, 60), ("2049", runner, 2017, 75), ("yinyishashou 2049", runner, 2017, 70), ("yyss 2049", runner, 2017, 55),
            ("Wonder Woman 1984", ["神奇女侠1984", "Wonder Woman 1984"], 2020, 100), ("Wonder Woman 1984", ["神奇女侠", "Wonder Woman"], 2017, 0), ("唐探1900", ["唐探1900"], 2025, 100), ("Space 1999 S02", ["Space: 1999"], 1975, 100),
        ]
        for (q, names, year, want) in marks { same(score(q, names, year), want, "像不像：\(q) → \(names.compactMap { $0 }.first ?? "") \(year ?? 0)") }
        ok(TitleText.Names(["沙丘", nil, "", "沙丘", "Dune"]).bare == ["沙丘", "dune"], "重的、空的名字不要")

        func wanted(_ tmdb: Int?, _ names: [String], _ year: Int?, _ t: (Int?, String, String?, Int?)) -> Bool {
            ExternalWanted(isMovie: true, tmdb: tmdb, names: names, year: year).isSame(.movie(ExternalMovie(key: "1", title: t.1, original: t.2, year: t.3, tmdb: t.0, files: [])))
        }
        same([wanted(1, ["甲"], 2000, (1, "乙", nil, 1950)), wanted(1, ["甲"], 2000, (2, "甲", nil, 2000)), wanted(1, ["復仇者聯盟"], 2012, (nil, "复仇者联盟", nil, 2013)), wanted(nil, ["Dune: Part One"], 2021, (9, "沙丘", "Dune - Part One", 2021)), wanted(nil, ["甲"], 2000, (nil, "甲", nil, 2002)),
              wanted(nil, ["甲"], nil, (nil, "甲", nil, 2000)), wanted(nil, ["！"], 2000, (nil, "？", nil, 2000)), wanted(1, ["甲"], 2000, (0, "甲", nil, 2000))], [true, false, true, true, false, false, false, true], "是不是同一部")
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

        // 服务器没写集号的：文件名里写着的照它；按日期播的、只有名字的排在后面，叫什么另外记着
        func loose(_ id: String, _ path: String, _ width: Int = 1920, _ more: JSON = [:]) -> JSON {
            more.merging(["Id": id, "Name": ((path as NSString).lastPathComponent as NSString).deletingPathExtension, "ParentIndexNumber": 1, "MediaSources": [file(id, width, path)]]) { a, _ in a }
        }
        func text(_ items: JSON...) async -> String {
            await list(items).list.map { "\($0.number)\($0.last.map { "–\($0)" } ?? "")\($0.label.map { "「\($0)」" } ?? "")\($0.name.map { " " + $0 } ?? "") \($0.file.key)" }.joined(separator: " | ")
        }
        same(await text(loose("b", "/tv/甲/第10集.mkv"), loose("a", "/tv/甲/第1集.mkv"), loose("c", "/tv/甲/甲 E11.1080p.mkv"), loose("d", "/tv/甲/甲.EP12-EP13.mkv")), "1 a | 10 b | 11 c | 12–13 d", "中文的集号、EP：照文件名")
        same(await text(loose("b", "/tv/甲/05.mkv"), loose("a", "/tv/甲/04.mkv"), loose("c", "/tv/甲/甲.S02E01.mkv")), "4 a | 5 b | 1001「S02E01」 c", "只有数字的当集号；写着别的季的不当")
        same(await text(loose("b", "/tv/甲/甲.2024.05.13.1080p.mkv"), loose("a", "/tv/甲/甲.2024.05.06.1080p.mkv"), loose("c", "/tv/甲/采访.mkv", 1920, ["PremiereDate": "2024-05-10T00:00:00.0000000Z", "Name": "采访主创"])), "1001「2024-05-06」 a | 1002「2024-05-10」 采访主创 c | 1003「2024-05-13」 b", "按日期播的：按日期排")
        same(await text(loose("2", "/tv/甲/甲 花絮之二.1080p.mkv"), loose("1", "/tv/甲/甲 花絮之一.1080p.mkv"), ["Id": "9", "Name": "大结局", "IndexNumber": 9, "ParentIndexNumber": 1, "MediaSources": [file("9", 1280)]]), "9 大结局 9 | 1001「花絮之二」 2 | 1002「花絮之一」 1", "只有名字的：照服务器给的先后，排在有集号的后面；片名、规格不写")
        same(await text(loose("b", "/tv/甲/甲 第3期 下.mkv"), loose("a", "/tv/甲/甲 第3期 上.mkv"), loose("c", "/tv/甲/甲 第4期.mkv")), "4 c | 1001「第3期 下」 b | 1002「第3期 上」 a", "一期分上下的是两集，不是两个版本")
        same(await text(loose("b", "/tv/甲/第1集.2160p.mkv", 3840), loose("a", "/tv/甲/第1集.1080p.mkv"), loose("c", "/tv/甲/第2集.mkv")), "1 b | 2 c", "同一集的两个版本：取清楚的那份")
        same(await text(["Id": "1", "Name": "双集", "IndexNumber": 1, "IndexNumberEnd": 2, "ParentIndexNumber": 1, "MediaSources": [file("1", 1280)]], ["Id": "3", "Name": "三", "IndexNumber": 3, "IndexNumberEnd": 900, "ParentIndexNumber": 1, "MediaSources": [file("3", 1280)]]), "1–2 双集 1 | 3 三 3", "一个文件两集")

        // 看到哪儿了（UserData）：同一集有几份的取最近看的那份
        func seen(_ o: JSON) -> JSON { ["UserData": o] }
        r = await list([
            ["Id": "1", "IndexNumber": 1, "ParentIndexNumber": 1, "MediaSources": [file("1", 3840)]].merging(seen(["Played": false, "PlaybackPositionTicks": 0])) { a, _ in a },
            ["Id": "1b", "IndexNumber": 1, "ParentIndexNumber": 1, "MediaSources": [file("1b", 1280)]].merging(seen(["Played": false, "PlaybackPositionTicks": 6_000_000_000, "LastPlayedDate": "2026-12-01T10:00:00.0000000Z", "IsFavorite": true])) { a, _ in a },
            ["Id": "2", "IndexNumber": 2, "ParentIndexNumber": 1, "MediaSources": [file("2", 1280)]].merging(seen(["Played": true])) { a, _ in a },
        ])
        same(r.list.map { "\($0.file.key) \($0.state?.position ?? -1) \($0.state?.played ?? false)" }, ["1 600.0 false", "2 -1.0 true"], "看到哪儿了")
        ok(r.ask?["EnableUserData"] == "true", "问了看到哪儿")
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
        same([EmbyNaming.shared("Dune (2021) - 1080p", "/m/Dune (2021)/Dune (2021) - 1080p.mkv"), EmbyNaming.shared("Dune (2021) - 1080p", "D:\\m\\Dune (2021)\\Dune (2021) - 1080p.mkv"),
              EmbyNaming.shared("沙丘", "/m/Dune (2021)/Dune (2021).mkv"), EmbyNaming.shared("Dune", "/m/Dune/Dune.mkv"), EmbyNaming.shared("Dune", "Dune.mkv"), EmbyNaming.shared("x", nil)],
             ["Dune (2021)", "Dune (2021)", nil, nil, nil, nil], "不当头的那个版本写的是文件名：取文件夹名")
        same([EmbyNaming.shared("Dune (2021) [tmdbid-438631] - 1080p", nil), EmbyNaming.shared("Dune (2021) - Director's Cut - 4K", nil), EmbyNaming.shared("Mission - Impossible", nil), EmbyNaming.shared("Alien 3", nil)],
             ["Dune (2021) [tmdbid-438631]", "Dune (2021)", nil, nil], "列表里没有路径：照名字的写法看")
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
        func run(_ kind: ExternalKind, _ a: JSON?, _ b: JSON?, file: ExternalFile = ExternalFile(key: "1", name: "a.mkv", size: 123_456, container: "mkv", item: "1", source: "src"), base: String? = nil, policy: ExternalPolicy? = nil,
                 more: ((Fake.Ask) -> Fake.Reply?)? = nil) async -> (stream: ExternalStream?, error: String, fake: Fake) {
            let f = Fake { q in
                if let r = more?(q) { return r }
                guard q.line.hasSuffix("/PlaybackInfo") else { return nil }
                return (q.isConverted ? b : a).map { Fake.Reply($0) } ?? Fake.Reply("error", 500)
            }
            var got: ExternalStream?
            let e = await trap {
                var c = client(kind, f, base: base)
                c.policy = policy
                got = try await c.stream(file)
            }
            return (got, e, f)
        }
        func info(_ s: JSON) -> JSON { ["MediaSources": [s], "PlaySessionId": "play1"] }
        let direct = "/videos/1/original.mkv?MediaSourceId=src&api_key=TOKEN", nas = "http://nas.local:8096"

        var r = await run(.emby, info(source(["DirectStreamUrl": direct, "ItemId": "1"])), info(source(["TranscodingUrl": hls])))
        ok(r.fake.asks.count == 1 && r.stream?.transcode == nil && r.stream?.mayConvert == true, "能直接取的，只问一次", r.fake.asks.map(\.line))
        var to = try? await r.stream?.master()
        ok(r.stream?.url?.absoluteString == nas + "/emby" + direct && to?.absoluteString == nas + "/emby" + hls, "服务器写的地址前面补上 /emby", [r.stream as Any, to as Any])
        ok(r.stream?.playSession == "play1" && r.stream?.duration == 60 && r.stream?.size == 123_456 && r.stream?.item == "1" && r.stream?.source == "src" && r.stream?.headers["X-Emby-Token"] == "TOKEN", "取流的几样", r.stream as Any)
        let asks = r.fake.asks, plain = asks.first { !$0.isConverted }?.body ?? [:], conv = asks.first { $0.isConverted }?.body ?? [:]
        ok(asks.count == 2 && r.fake.peak == 1 && plain["SubtitleStreamIndex"] == nil && conv["SubtitleStreamIndex"] as? Int == -1 && plain["MediaSourceId"] as? String == "src" && plain["UserId"] as? String == "USER", "问的两句", plain)
        let both = plain["DeviceProfile"] as? JSON ?? [:]
        ok(((conv["DeviceProfile"] as? JSON)?["DirectPlayProfiles"] as? [Any])?.isEmpty == true && conv["EnableDirectPlay"] as? Bool == false && plain["EnableTranscoding"] as? Bool == true
            && ["DirectPlayProfiles", "TranscodingProfiles"].allSatisfy { (both[$0] as? [Any])?.count == 1 } && (both["CodecProfiles"] as? [Any])?.isEmpty == true, "头一句三种都说能，要用时那一句只要转码", both)

        r = await run(.emby, info(source(["DirectStreamUrl": "/emby" + direct])), nil)
        var can1 = await r.stream?.converts()
        ok(r.stream?.url?.absoluteString == nas + "/emby" + direct && can1 == false, "已经带着前缀的不重复；转码那句报错就当不给转", r.stream as Any)
        r = await run(.emby, info(source(["DirectStreamUrl": "https://pan.example.com/f?sign=1"])), info(source(["TranscodingUrl": hls])))
        ok(r.stream?.url?.host == "pan.example.com" && r.stream?.headers == [:], "指到别的主机：不带令牌", r.stream as Any)
        to = try? await r.stream?.master()
        ok(to?.host == "nas.local" && r.stream?.access["X-Emby-Token"] == "TOKEN", "原文件指到别的主机：转码、字幕还在服务器上，照样带令牌", r.stream as Any)
        r = await run(.emby, info(source(["DirectStreamUrl": "HTTP://NAS.local:8096/emby/videos/1/original.mkv"])), nil)
        ok(r.stream?.headers.isEmpty == false, "同一台服务器的完整地址：带令牌", r.stream as Any)
        r = await run(.emby, info(source(["DirectStreamUrl": "file:///etc/passwd"])), nil)
        same(r.stream?.url?.absoluteString, nas + "/emby/Videos/1/stream.mkv?static=true&MediaSourceId=src", "别的协议不要，自己拼")
        r = await run(.jellyfin, info(source()), info(source(["TranscodingUrl": "/jf" + hls])), base: "https://m.example.com/jf")
        to = try? await r.stream?.master()
        ok(r.stream?.url?.absoluteString == "https://m.example.com/jf/Videos/1/stream.mkv?static=true&mediaSourceId=src" && to?.absoluteString == "https://m.example.com/jf" + hls, "放在子目录里的", r.stream as Any)
        r = await run(.jellyfin, info(source()), info(source(["TranscodingUrl": "/videos/1/stream.mkv?x=1"])))
        can1 = await r.stream?.converts()
        ok(r.stream?.url != nil && can1 == false, "转码给的不是 HLS：不要", r.stream as Any)

        let no: JSON = ["SupportsDirectPlay": false, "SupportsDirectStream": false], can = info(source(["TranscodingUrl": hls]))
        r = await run(.jellyfin, info(source(no.merging(["TranscodingUrl": hls, "SupportsTranscoding": true]) { a, _ in a })), nil)
        ok(r.stream?.url == nil && r.stream?.transcode != nil && r.stream?.headers.isEmpty == false && r.fake.asks.count == 1, "不让直接取的（限了码率）：照它转码，不多问", r.stream as Any)
        r = await run(.emby, info(source(["SupportsDirectStream": false, "DirectStreamUrl": hls, "TranscodingUrl": hls, "SupportsTranscoding": true])), nil)
        ok(r.stream?.url == nil && r.stream?.transcode != nil && r.fake.asks.count == 1, "Emby 限了码率：嘴上还说能直接放，地址是转码的", r.stream as Any)
        r = await run(.emby, info(source(no)), can)
        ok(r.error == "no stream" && r.fake.asks.count == 1, "两样都不给：停下，不硬取原文件", [r.error, r.fake.asks.count])
        // 默认的那条字幕它放不了：不给原文件，或者转码的画面里烧着字。说好不要字幕再问一次，选过哪条照头一次说的
        let texts: JSON = ["MediaStreams": video + [["Type": "Audio", "Index": 1], ["Type": "Subtitle", "Index": 2, "IsDefault": true, "Codec": "arib_caption"], ["Type": "Subtitle", "Index": 3, "Codec": "arib_caption"]], "DefaultSubtitleStreamIndex": 3]
        for burnt in [["TranscodingUrl": hls + "&SubtitleStreamIndex=3", "SupportsTranscoding": true], [:]] as [JSON] {
            for free in [true, false] {
                let calm = info(source(free ? texts : texts.merging(no) { _, b in b }.merging(["TranscodingUrl": hls]) { _, b in b }))
                r = await run(.jellyfin, info(source(texts.merging(no) { _, b in b }.merging(burnt) { _, b in b })), nil, more: { q in (q.body["SubtitleStreamIndex"] as? Int == -1 ? Fake.Reply(calm) : nil) })
                ok((r.stream?.url != nil) == free && r.stream?.transcode?.query?.contains("SubtitleStreamIndex") != true && r.stream?.picked?.subtitle == 3 && r.fake.asks.count == 2 && !r.fake.asks[1].isConverted, "字幕放不了的 \(burnt.count) \(free)", r.stream as Any)
            }
        }
        // 不许转码的账户、反代说不能转却留着地址的、限流
        r = await run(.emby, info(source(["DirectStreamUrl": direct])), can, policy: ExternalPolicy(converts: false))
        can1 = await r.stream?.converts()
        ok(r.stream?.url != nil && r.stream?.mayConvert == false && can1 == false && r.fake.asks.count == 1 && r.fake.asks[0].body["EnableTranscoding"] as? Bool == false, "不许转码的账户：一句都不提转码", r.fake.asks.map(\.body))
        r = await run(.emby, info(source()), info(source(["TranscodingUrl": hls, "SupportsTranscoding": false])))
        can1 = await r.stream?.converts()
        ok(r.stream?.url != nil && can1 == false, "说了不能转、地址还留着的：当不能转")
        for (code, after, times, want) in [(429, "0.01", 2, "-"), (429, "11", 1, "http 429"), (502, nil, 2, "-"), (500, nil, 1, "http 500")] as [(Int, String?, Int, String)] {
            let n = Box(0)
            r = await run(.emby, info(source()), can) { q in
                if q["Ids"] == "1" { return page([["Id": "1"]]) }
                guard q.line.hasSuffix("/PlaybackInfo") else { return nil }
                n.value += 1
                guard n.value == 1 else { return nil }
                var one = Fake.Reply("busy", code)
                one.headers["Retry-After"] = after
                return one
            }
            ok(r.error == want && n.value == times, "头一次回 \(code)（Retry-After \(after ?? "没写")）", [r.error, n.value])
        }
        // 网址里写着是谁、什么客户端：只有 Emby
        r = await run(.emby, info(source()), can)
        ok(r.fake.asks.first.map { $0["UserId"] == "USER" && $0["X-Emby-Token"] == "TOKEN" && $0["X-Emby-Device-Id"] == "dev-1" && $0["X-Emby-Client"] == device.client && $0["X-Emby-Device-Name"] == device.name && $0["X-Emby-Client-Version"] == "1.0" } == true, "Emby 的网址里有身份")
        r = await run(.jellyfin, info(source()), can)
        ok(r.fake.asks.first?.url.query == nil, "Jellyfin 的没有")
        // 直链写在回应里的，过期了再问一次；问到的转码地址看一眼、拿一次用的是同一个，再拿才重新问
        let turn = Box(0)
        r = await run(.emby, nil, nil) { q in
            guard q.line.hasSuffix("/PlaybackInfo") else { return nil }
            turn.value += 1
            return Fake.Reply(info(source(q.isConverted ? ["TranscodingUrl": hls + "\(turn.value)"] : ["DirectStreamUrl": "https://pan.example.com/f?n=\(turn.value)"])))
        }
        let newer = (try? await r.stream?.renew?()) ?? nil
        ok(r.stream?.url?.query == "n=1" && newer?.absoluteString == "https://pan.example.com/f?n=2", "直链过期了要个新的", newer as Any)
        can1 = await r.stream?.converts()
        let took = [(try? await r.stream?.master()) ?? nil, (try? await r.stream?.master()) ?? nil].map { $0?.absoluteString.hasSuffix("hls13") == true }
        ok(can1 == true && took == [true, false] && turn.value == 4, "转码的地址：看和拿是同一个，再拿是新的", [took, turn.value])
        r = await run(.emby, info(source(["DirectStreamUrl": direct])), can)
        ok(r.stream?.renew == nil, "自己服务器上的地址不用换新的")
        var bare = info(source())
        bare["PlaySessionId"] = nil
        r = await run(.emby, bare, can)
        ok(r.stream?.playSession?.count == 32, "服务器没给会话编号的：自己编一个", r.stream?.playSession as Any)
        let disc: JSON = ["VideoType": "BluRay", "Container": "bluray", "Path": "/m/Dune"]
        r = await run(.jellyfin, info(source(disc)), can)
        ok(r.stream?.url == nil && r.stream?.transcode != nil && r.stream?.container == "m2ts", "蓝光文件夹：只有转码", r.stream as Any)
        r = await run(.jellyfin, info(source(disc)), nil)
        same(r.error, "unsupported m2ts", "蓝光文件夹，又不给转码")
        // 镜像是一份文件：直接取来，正片本机自己找。仿 Emby 接口的那种不写 VideoType，大小写 0，只给不带参数的地址
        let image: JSON = ["VideoType": "Iso", "Path": "/m/Dune.2021.iso"], loose: JSON = ["Container": "iso", "Path": "/m/Dune.2021.iso", "Size": 0, "SupportsTranscoding": false, "DirectStreamUrl": "/videos/1/stream.iso"]
        for opens in [true, false] {
            EmbyClient.opensDiscs = opens
            r = await run(.emby, info(source(image)), can)
            ok(opens ? r.stream?.url?.path.hasSuffix("/stream.iso") == true && r.stream?.container == "iso" && r.stream?.transcode == nil && r.stream?.convert != nil : r.stream?.url == nil && r.stream?.transcode != nil,
               "镜像：\(opens ? "直接取，放不了再请服务器转" : "没带解码库的请服务器转")", r.stream as Any)
            r = await run(.emby, info(source(loose)), nil)
            if opens { ok(r.stream?.url?.absoluteString.hasSuffix("/videos/1/stream.iso") == true && r.stream?.container == "iso", "镜像，服务器不给转码", [r.stream as Any, r.error]) } else { same(r.error, "unsupported iso", "镜像，没带解码库、又不给转码") }
            // Jellyfin 说镜像不能直接取：原文件其实给；管理员限了码率的照它的
            let never: JSON = image.merging(["SupportsDirectPlay": false, "SupportsDirectStream": false]) { $1 }
            for (rate, takes) in [(399_808_000, opens), (8_000_000, false)] {
                r = await run(.jellyfin, info(source(never.merging(["TranscodingUrl": "/videos/1/master.m3u8?VideoBitrate=\(rate)&TranscodeReasons=VideoCodecNotSupported"]) { $1 })), can)
                ok(takes ? r.stream?.url?.path.hasSuffix("/stream.iso") == true && r.stream?.transcode == nil : r.stream?.url == nil && r.stream?.transcode != nil, "Jellyfin 的镜像：码率上限 \(rate)，\(takes ? "直接取" : "请它转")", r.stream as Any)
            }
            // 账户不许转码的，回应里没有转码的地址：看不出限没限码率，照它说的不能直接取
            r = await run(.jellyfin, info(source(never)), nil, policy: ExternalPolicy(converts: false))
            same(r.error, opens ? "no stream" : "unsupported iso", "Jellyfin 的镜像，账户不许转码：不越过去")
        }
        EmbyClient.opensDiscs = false
        for (code, want) in [("NotAllowed", "playback refused"), ("RateLimitExceeded", "stream limit"), ("PlanLimitExceeded", "stream limit"), ("SomethingNew", "playback refused")] {
            r = await run(.emby, ["MediaSources": [Any](), "ErrorCode": code], can)
            ok(r.error == want && r.fake.asks.count == 1, "不让放：\(code)", [r.error, r.fake.asks.count])
        }
        same((await run(.emby, ["MediaSources": [Any]()], can)).error, "not found", "条目没了")
        // 来源是空的：条目还在、那一份也在，是没有能放的；那一份不在了，是没了
        for (there, want) in [([["Id": "src"]], "no stream"), ([], "no stream"), ([["Id": "other"]], "not found")] as [([JSON], String)] {
            same((await run(.emby, ["MediaSources": [Any](), "ErrorCode": "NoCompatibleStream"], can) { q in q["Ids"] == "1" ? page([["Id": "1", "MediaSources": there]]) : nil }).error, want, "没有能放的：条目里还有 \(there)")
        }

        // 条目没了：Emby 回 500，Jellyfin 10.8 回 400，要另外问一句
        for (kind, code, last) in [(ExternalKind.emby, 500, "http 500"), (.jellyfin, 400, "bad response")] {
            for here in [false, true] {
                let e = await run(kind, nil, nil) { q in q["Ids"] == "1" ? page(here ? [["Id": "1"]] : []) : q.line.hasSuffix("/PlaybackInfo") ? Fake.Reply("x", code) : nil }.error
                same(e, here ? last : "not found", "\(kind) 回 \(code)，条目\(here ? "还在" : "没了")")
            }
        }
        // 只有路径里的编号
        r = await run(.jellyfin, info(source(["Id": "v2"])), can, file: ExternalFile(key: "1~v2", name: "a.mkv", container: "mkv"))
        ok(r.stream?.source == "v2" && r.fake.asks.first?.line == "POST /Items/1/PlaybackInfo" && r.fake.asks.first?.body["MediaSourceId"] as? String == "v2" && r.fake.asks.count == 1 && r.stream?.entry == "1", "只凭编号", r.fake.asks.map(\.line))
        r = await run(.emby, info(source(["Id": "mediasource_1", "ItemId": "1"])), can, file: ExternalFile(key: "1", name: "a.mkv", container: "mkv"))
        _ = await r.stream?.converts()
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
             ["Stream.ass 7 zh-Hans 简体&英文", "Stream.srt 8 zh-Hans - 强制", "Stream.srt 9 - -", "Stream.sup 10 - -", "Stream.vtt 12 en 导演评论", "Stream.srt 1 en - 默认 内封", "Stream.ass 3 zh-Hans 简体中文 内封", "Stream.srt 4 - - 内封", "Stream.srt 6 - - 内封"],
             "外挂的在前，图形的只要外挂的 .sup")
        same(s?.subtitles.first?.url.absoluteString, "http://nas.local:8096/Videos/1/s%2F1/Subtitles/7/0/Stream.ass", "字幕的地址")
        same(s?.subtitles.map(\.ext), ["ass", "srt", "srt", "sup", "vtt", "srt", "ass", "srt", "srt"], "按原来的格式要")
        await soundtracks()
    }

    /// 字幕音轨那一块：4.8 把 .sup 说成文字的；转码时换音轨；.strm 指到 m3u8 的
    private static func soundtracks() async {
        let tracks: [JSON] = [["Type": "Video", "Codec": "hevc", "Index": 0], ["Type": "Audio", "Codec": "truehd", "Index": 1, "Language": "eng", "Channels": 8, "Title": "TrueHD 7.1"],
                              ["Type": "Audio", "Codec": "ac3", "Index": 3, "Language": "chi", "Channels": 6], ["Type": "Subtitle", "Codec": "PGSSUB", "Index": 4, "IsExternal": true, "IsTextSubtitleStream": true]]
        let hls = "/videos/1/master.m3u8?api_key=TOKEN&PlaySessionId=hls1&AudioStreamIndex="
        let deaf = Box(false), refuse = Box(false)
        let f = Fake { q in
            guard q.line.hasSuffix("/PlaybackInfo") else { return nil }
            if refuse.value { return Fake.Reply(["MediaSources": [["Id": "src", "Container": "mkv", "MediaStreams": tracks] as JSON]]) }
            let i = deaf.value ? 1 : q.body["AudioStreamIndex"] as? Int ?? 1
            return Fake.Reply(["PlaySessionId": "p", "MediaSources": [["Id": "src", "ItemId": "1", "Path": "/m/a.mkv", "Container": "mkv", "SupportsDirectPlay": true, "MediaStreams": tracks, "TranscodingUrl": hls + "\(i)&x=a%2Cb"] as JSON]])
        }
        let c = client(.emby, f)
        guard let s = try? await c.stream(ExternalFile(key: "1", name: "a.mkv", size: 5, container: "mkv", item: "1", source: "src")) else { return ok(false, "几条音轨的取得到") }
        same(s.subtitles.map(\.ext), ["sup"], "4.8 说成文字的 .sup：照编码名认")
        same(s.sounds, [ExternalStreamSound(index: 1, lang: "en", name: "TrueHD 7.1", channels: 8), ExternalStreamSound(index: 3, lang: "zh", name: nil, channels: 6)], "文件里有哪几条音轨")
        same([EmbyClient.hearing("English SDH"), EmbyClient.hearing(".en.cc"), EmbyClient.hearing("Success"), EmbyClient.hearing(nil)], [true, true, false, false], "给听障的人看的")
        same(EmbyClient.sound(in: (try? await s.master()) ?? nil), 1, "转码的那一份里是哪一条")
        f.forget()
        var u = try? await c.converted(s, sound: 3, at: 61.5)
        let b = f.asks.first?.body ?? [:]
        ok(f.asks.count == 1 && b["MediaSourceId"] as? String == "src" && b["AudioStreamIndex"] as? Int == 3 && (b["StartTimeTicks"] as? NSNumber)?.int64Value == 615_000_000 && b["SubtitleStreamIndex"] as? Int == -1
            && b["EnableDirectPlay"] as? Bool == false && b["UserId"] as? String == "USER", "换音轨：带着媒体源、第几条、从哪儿起，只问一次", b)
        same(EmbyClient.sound(in: u), 3, "换过去了")
        deaf.value = true
        u = try? await c.converted(s, sound: 3, at: .nan)
        ok(EmbyClient.sound(in: u) == 3 && u?.absoluteString.contains("x=a%2Cb") == true && u?.absoluteString.contains("AudioStreamIndex=1") == false, "服务器没照着换的：地址里自己改过来，别的不动", u as Any)
        refuse.value = true
        same(await trap { _ = try await c.converted(s, sound: 3, at: 0) }, ExternalError.unsupported("mkv").code, "不给转的说得清")

        func listed(_ more: JSON) async -> ExternalStream? {
            let source = more.merging(["Id": "src", "Container": "hls", "Path": "https://cdn.example.com/live/a.m3u8?sign=1", "IsRemote": true, "SupportsDirectPlay": true]) { a, _ in a }
            let f = Fake { q in q.line.hasSuffix("/PlaybackInfo") ? Fake.Reply(["PlaySessionId": "p", "MediaSources": [source]]) : nil }
            return try? await client(.emby, f).stream(ExternalFile(key: "1", name: "a.strm", container: "strm", item: "1", source: "src"))
        }
        var l = await listed(["RequiredHttpHeaders": ["Referer": "https://ref.example/"]])
        ok(l?.isList == true && l?.url?.absoluteString == "https://cdn.example.com/live/a.m3u8?sign=1" && l?.headers == ["referer": "https://ref.example/"] && l?.playSession == "p", ".strm 指到 m3u8：直接去那儿取，带上要的头，不带令牌", l as Any)
        l = await listed(["Path": "/m/a.m3u8"])
        ok(l?.isList == false || l?.url?.host == "nas.local", "服务器磁盘上的 m3u8：还是问服务器要", l as Any)
    }

    // MARK: 分享出去的清单（EmbyClient+Share）

    private static func lending() async {
        let subs: [JSON] = [["Type": "Subtitle", "Codec": "ass", "Index": 7, "IsExternal": true, "Path": "/m/E1.简体.ass"], ["Type": "Subtitle", "Codec": "subrip", "Index": 1],
                            ["Type": "Subtitle", "Codec": "pgssub", "Index": 8, "IsExternal": true]]
        func source(_ id: String, _ more: JSON = [:]) -> JSON {
            ["Id": id, "Path": "/m/E1.mkv", "Container": "mkv", "Size": 5_000_000, "RunTimeTicks": 25_000_000_000, "MediaStreams": subs, "DirectStreamUrl": "/videos/1/x.mkv?api_key=TOKEN"].merging(more) { $1 }
        }
        let list: [JSON] = [["Id": "11", "Name": "第一章", "Type": "Episode", "MediaSources": [source("11"), source("b_2", ["Container": "mp4", "Path": "/m/E1.mp4"])]], ["Id": "14", "Name": "番外", "Type": "Episode", "MediaSources": [source("14")]], ["Id": "12", "Type": "Episode", "MediaSources": [source("12", ["VideoType": "BluRay"])]]]
        let f = Fake { q in q.line == "GET /Shows/9/Episodes" ? page(list) : nil }
        let season = ExternalSeason(number: 1, key: "S1", count: 3, episodes: [])
        let got = try? await client(.jellyfin, f).lendable(show: "9", season: season, on: "ab12cd34", wanted: [EpisodeFile(ep: 2, path: "ext:ab12cd34/11~b_2", name: "二.mp4", last: 3), EpisodeFile(ep: 1, path: "ext:ab12cd34/11", name: "一.mkv"),
                                                                                                                          EpisodeFile(ep: 1001, path: "ext:ab12cd34/14", name: "番外.mkv", label: "番外"), EpisodeFile(ep: 4, path: "ext:ab12cd34/12", name: "盘"), EpisodeFile(ep: 5, path: "ext:ab12cd34/13", name: "没了")])
        same(f.asks.count, 1, "一季只问一次"); same(f.asks.first?["SeasonId"], "S1", "按季的编号问")
        same(got?.map(\.path), ["ext:ab12cd34/11~b_2", "ext:ab12cd34/11", "ext:ab12cd34/14"], "照给的先后；光盘、没有了的不在里面")
        same(got?.map(\.file), ["/Videos/11/stream.mp4?static=true&MediaSourceId=b_2", "/Videos/11/stream.mkv?static=true&MediaSourceId=11", "/Videos/14/stream.mkv?static=true&MediaSourceId=14"], "地址自己拼，不带主机、令牌")
        let first = got?.first { $0.path == "ext:ab12cd34/11" }
        same(first?.subs, [.init(index: 7, ext: "ass", lang: "zh-Hans", name: first?.subs.first?.name)], "只有外挂的文字字幕")
        same(first?.duration, 2500, "片长"); same(first?.size, 5_000_000, "大小")
        // 对方没有这台服务器：分集列表照它排
        same(got?.map(\.ep), [2, 1, 1001], "第几集"); same(got?.map(\.last), [3, nil, nil], "到第几集为止"); same(got?.map(\.label), [nil, nil, "番外"], "没写集号的叫什么"); same(got?.map(\.title), ["第一章", "第一章", "番外"], "这一集的标题")
        same(got?.map { $0.json["ep"] as? Int }, [2, 1, nil], "没写集号的：编的那个号不交"); same(got?.map { $0.json["last"] as? Int }, [3, nil, nil], "交上去的也有到第几集"); same(got?.map { $0.json["label"] as? String }, [nil, nil, "番外"], "和它叫什么")
        let json = got.map { "\($0.map(\.json))" } ?? ""
        ok(!json.isEmpty && !json.contains("TOKEN") && !json.contains("nas.local") && !json.contains("/m/"), "交出去的清单里没有令牌、地址、文件夹")
        ok(got.map { JSONSerialization.isValidJSONObject($0.map(\.json)) } == true, "写得成 JSON")

        let base = "http://nas.local:8096"
        var s = ExternalStream(url: URL(string: base + "/Videos/5/stream.mkv?static=true"), container: "mkv", size: 9, item: "5", source: "m5", duration: 60)
        s.subtitles = [ExternalStreamSubtitle(url: URL(string: base + "/Videos/5/m5/Subtitles/3/0/Stream.srt")!, ext: "srt", lang: "en"),
                       ExternalStreamSubtitle(url: URL(string: base + "/Videos/5/m5/Subtitles/4/0/Stream.srt#embedded")!, ext: "srt")]
        same(ExternalShareItem(path: "ext:ab12cd34/5", name: "a.mkv", stream: s)?.subs, [.init(index: 3, ext: "srt", lang: "en")], "正要放的那一份：字幕的编号从地址里认，片子里带的不要")
        s.container = "iso"; ok(ExternalShareItem(path: "p", name: "a", stream: s)?.file.hasPrefix("/Videos/5/stream.iso?static=true") == true, "镜像是一份文件，借得出去")
        s.container = "bluray"; ok(ExternalShareItem(path: "p", name: "a", stream: s) == nil, "光盘的文件夹不借")
        s.container = "mkv"; s.url = nil; ok(ExternalShareItem(path: "p", name: "a", stream: s) == nil, "只肯转码的不借")
        same(ExternalShareItem(path: "p", item: "5", source: nil, name: "a", container: "strm").file, "/Videos/5/stream?static=true", "strm 不写扩展名")
        func fit(_ source: String?, _ c: String = "mkv") -> Bool { ExternalShareItem(path: "p", item: "5", source: source, name: "a", container: c).isFit }
        ok(fit("mediasource_5") && fit("ab-1", "") && !fit(nil) && !fit("a/b") && !fit("源") && !fit("a", "mkv,webm"), "后台不收的写法先挑出来")
        let many = (0..<400).map { ExternalShareItem(path: "ext:ab12cd34/\($0)", item: "\($0)", source: "\($0)", name: "第 \($0) 集 一个很长很长很长的中文名字.mkv", container: "mkv") }
        func size(_ l: [ExternalShareItem]) -> Int { (try? JSONSerialization.data(withJSONObject: l.map(\.json)))?.count ?? 0 }
        let mid = ExternalShareItem.fitting(many, around: 100), tail = ExternalShareItem.fitting(many, around: 399), few = Array(many.prefix(24))
        same(mid.first?.item, "97", "太长的一季：前面留三集"); ok(mid.count > 100 && mid.count <= 200 && size(mid) < 62_000, "后面能装多少装多少", (mid.count, size(mid)))
        ok(tail.last?.item == "399" && tail.count > 100, "最后一集：往前装"); same(ExternalShareItem.fitting(few, around: 5), few, "平常的一季全带上")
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
        a = await say(.jellyfin, .stopped, 9, converted: true, status: 500)
        ok(a.count == 2, "报不上去就算了")

        // 报片库里那个条目、片长；会话编号是自己编的；没真的转过码的不去停；没报上去说原因
        var second = ExternalStream(url: url, container: "mkv", playSession: ExternalStream.newSession(), item: "28", source: "mediasource_28", duration: 60)
        second.entry = "27"
        func tell(_ e: EmbyClient.PlaybackEvent, _ s: ExternalStream, _ length: Double? = nil, status: Int = 204) async -> (Fake.Ask?, String?) {
            let f = Fake { _ in Fake.Reply("", status) }
            let wrong = await client(.emby, f).report(e, stream: s, position: 30, paused: false, length: length)
            return (f.asks.first, wrong?.code)
        }
        var (q, wrong) = await tell(.started, second, 61.5)
        ok(q?.body["ItemId"] as? String == "27" && q?.body["MediaSourceId"] as? String == "mediasource_28" && (q?.body["PlaySessionId"] as? String)?.count == 32 && wrong == nil, "第二个版本：报片库里那个条目", q?.body ?? [:])
        ok(q?.body["RunTimeTicks"] as? Int64 == 615_000_000 || (q?.body["RunTimeTicks"] as? NSNumber)?.int64Value == 615_000_000, "片长：播放器读到的", q?.body ?? [:])
        for (length, want) in [(nil, 600_000_000), (Double.nan, 600_000_000), (.infinity, 600_000_000), (0, 600_000_000)] as [(Double?, Int64)] {
            (q, _) = await tell(.progress, second, length)
            ok((q?.body["RunTimeTicks"] as? NSNumber)?.int64Value == want, "片长：读不到的用服务器说的 \(String(describing: length))", q?.body ?? [:])
        }
        (q, _) = await tell(.stopped, second, 61.5)
        ok(q != nil && q?.body["RunTimeTicks"] == nil, "停的那一条不写片长")
        second.url = nil
        (q, _) = await tell(.progress, second, 12)
        ok((q?.body["RunTimeTicks"] as? NSNumber)?.int64Value == 600_000_000, "边转边放的：报整部的片长", q?.body ?? [:])
        for (code, want) in [(401, "sign-in"), (400, "bad response"), (503, "http 503")] {
            (_, wrong) = await tell(.progress, second, status: code)
            same(wrong, want, "没报上去：\(code)")
        }
        a = await say(.jellyfin, .stopped, 9)
        same(a.map(\.line), ["POST /Sessions/Playing/Stopped"], "放的是原文件：不去停转码")
        // 在放哪条音轨、字幕：对得准才写，三条都写（少写一条，服务器记着的就没了）
        for e in [EmbyClient.PlaybackEvent.started, .progress, .stopped] {
            let f = Fake { _ in Fake.Reply("", 204) }, s = ExternalStream(url: url, container: "mkv", item: "1", source: "s")
            await client(.emby, f).report(e, stream: s, position: 30, paused: false, audio: 2, subtitle: -1)
            await client(.emby, f).report(e, stream: s, position: 30, paused: false, subtitle: 4)
            ok(f.asks.first?.body["AudioStreamIndex"] as? Int == 2 && f.asks.first?.body["SubtitleStreamIndex"] as? Int == -1, "在放哪条 \(e)", f.asks.first?.body ?? [:])
            ok(f.asks.last?.body["AudioStreamIndex"] == nil && f.asks.last?.body["SubtitleStreamIndex"] as? Int == 4, "对不准的不写 \(e)", f.asks.last?.body ?? [:])
        }
        // 服务器说的默认，哪些是人选过的
        func pick(_ audio: Int?, _ sub: Int?, subs: [(Int, Bool, Bool)] = [(3, true, false), (4, false, false), (5, false, true)], beside: Set<Int> = []) -> ExternalServerPick? {
            var j: JSON = ["Id": "s", "MediaStreams": [["Type": "Audio", "Index": 1, "IsDefault": true, "Language": "eng"], ["Type": "Audio", "Index": 2, "IsDefault": true, "Language": "chi"]]
                + subs.map { ["Type": "Subtitle", "Index": $0.0, "IsDefault": $0.1, "IsForced": $0.2, "IsExternal": beside.contains($0.0), "IsTextSubtitleStream": true, "Codec": "subrip", "Language": "eng"] }]
            j["DefaultAudioStreamIndex"] = audio
            j["DefaultSubtitleStreamIndex"] = sub
            return (try? JSONDecoder().decode(EmbySource.self, from: JSONSerialization.data(withJSONObject: j))).flatMap(EmbyClient.picked)
        }
        same(pick(1, 3), nil, "和文件自己标的默认一样：看不出是人选的")
        same(pick(2, 4), ExternalServerPick(audio: 2, subtitle: 4), "两样都不是默认的")
        same(pick(nil, nil), nil, "没说")
        same(pick(9, 9), nil, "说的那条不在单子里")
        same(pick(1, 5), nil, "强制字幕不算")
        same(pick(1, -1), ExternalServerPick(audio: nil, subtitle: -1), "有默认的字幕、却说不开：人关的")
        let loose = [(3, false, true), (4, false, false), (5, false, false), (6, false, false)]
        same([4, 5, 6].map { pick(1, $0, subs: loose, beside: [3, 5, 6])?.subtitle }, [nil, nil, 6], "一条默认的都没标：服务器自己会开头一条外挂的，说的是它不算人选的")
        same(pick(1, 5, subs: loose + [(7, true, false)], beside: [3, 5, 6])?.subtitle, 5, "标了默认的，却说外挂的那条：人选的")
        same(pick(1, -1, subs: [(4, false, false)]), nil, "本来就没有默认的字幕：不开不是人关的")
        // 下载在本机的那一份：条目记得住，每打开一次一个新的会话编号；以前下载的没有这一项
        var copy = ExternalCopy(size: 5, container: "mkv")
        (copy.item, copy.source, copy.entry) = ("28", "s", "27")
        let again = (try? JSONEncoder().encode(copy)).flatMap { try? JSONDecoder().decode(ExternalCopy.self, from: $0) }, dir = URL(fileURLWithPath: "/nowhere")
        let one = again?.stream(in: dir), two = again?.stream(in: dir)
        ok(one?.entry == "27" && one?.item == "28" && one?.playSession?.count == 32 && one?.playSession != two?.playSession, "下载的那一份", one as Any)
        copy.entry = nil
        ok((try? JSONEncoder().encode(copy)).flatMap { try? JSONDecoder().decode(ExternalCopy.self, from: $0) }?.stream(in: dir).item == "28", "以前下载的")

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

    // MARK: 片头、片尾、章节，分成几个文件的影片（播放器那一块：EmbyClient+Chapters）

    private static func marks() {
        typealias C = ExternalChapter
        func intro(_ a: Double, _ b: Double) -> [C] { [C(kind: .introStart, start: a), C(kind: .introEnd, start: b)] }
        let m = ExternalMarks(intro(30, 95) + [C(kind: .credits, start: 2500)], duration: 2700)
        let want: [(Double, ExternalMarks.Prompt?)] = [(0, nil), (29.9, nil), (29.97, .intro(95)), (30, .intro(95)), (60, .intro(95)), (92.9, .intro(95)), (93, nil), (95, nil), (2499, nil),
                                                       (2500, .credits), (2697, .credits), (2698.5, nil), (.nan, nil)]
        for (t, p) in want { same(m.prompt(at: t), p, "放到 \(t) 秒") }
        same(m.edges, [30, 93, 2500, 2698], "要重新看一眼的几处")
        // 前情提要、广告、下集预告
        func part(_ a: C.Kind, _ b: C.Kind, _ x: Double, _ y: Double) -> [C] { [C(kind: a, start: x), C(kind: b, start: y)] }
        func recap(_ a: Double, _ b: Double) -> [C] { part(.recapStart, .recapEnd, a, b) }
        func ad(_ a: Double, _ b: Double) -> [C] { part(.adStart, .adEnd, a, b) }
        func preview(_ a: Double, _ b: Double) -> [C] { part(.previewStart, .previewEnd, a, b) }
        func prompts(_ l: [C], _ at: [Double]) -> [ExternalMarks.Prompt?] { let m = ExternalMarks(l, duration: 2700); return at.map { m.prompt(at: $0) } }
        same(prompts(recap(0, 60) + intro(60, 95), [0, 30, 59.5, 60, 80, 93, 95]), [.recap(95), .recap(95), .recap(95), .intro(95), .intro(95), nil, nil], "前情提要挨着片头：一次跳过两截")
        same(prompts(intro(10, 40) + recap(42.5, 80), [10, 41, 50, 78.5]), [.intro(80), .intro(80), .recap(80), nil], "片头在前，隔着两秒多也算挨着")
        same(prompts(recap(0, 60) + intro(70, 95), [30, 58.5, 65, 80]), [.recap(60), nil, nil, .intro(95)], "隔着十秒：各跳各的")
        same(prompts(recap(0, 100) + intro(40, 60), [10, 50, 99]), [.recap(100), .intro(100), nil], "叠在一起的")
        same(prompts(ad(600, 690) + ad(690, 780), [599, 600, 650, 689, 690, 700, 779]), [nil, .ad(690), .ad(690), nil, .ad(780), .ad(780), nil], "挨着的两段广告")
        same(prompts(intro(30, 95) + ad(94, 200), [100]), [nil], "和片头叠着的广告不要")
        same(prompts(preview(2600, 2690), [2599, 2600, 2697]), [nil, .credits, .credits], "片尾的下集预告：算片尾")
        same(ExternalMarks([C(kind: .credits, start: 2500)] + preview(2560, 2690), duration: 2700).credits, 2500, "片尾字幕在预告前面")
        same(ExternalMarks([C(kind: .credits, start: 2592)] + preview(2500, 2590), duration: 2700).credits, 2500, "预告接着就是片尾字幕")
        for l in [preview(10, 60), preview(1500, 1560), preview(2400, 2500)] { same(ExternalMarks(l, duration: 2700).credits, nil, "不在片尾的预告不管 \(l[0].start)") }

        // 自动跳过片头
        do {
            typealias R = ClosedRange<Double>
            let m = ExternalMarks(recap(20, 60) + intro(60, 95) + ad(600, 660), duration: 2700), head = ExternalMarks(intro(0, 60), duration: 2700)
            func go(_ m: ExternalMarks, _ f: (inout ExternalAutoSkip) -> R?) -> R? { var a = ExternalAutoSkip(); return f(&a) }
            same(go(m) { a in _ = a.skip(at: 5, m); return a.skip(at: 20.01, m) }, 20...95, "自己放到的：连着片头一起跳")
            same(go(m) { $0.skip(at: 40, m) }, nil, "从中间接着放的不跳")
            same(go(m) { a in a.jumped(to: 22); return a.skip(at: 22, m) }, nil, "人拖进去的不跳")
            same(go(m) { a in a.jumped(to: 10); return a.skip(at: 20, m) }, 20...95, "拖到前面一点，自己放到的照跳")
            same(go(m) { $0.skip(at: 600, m) }, nil, "广告不自己跳")
            same(go(m) { a in _ = a.skip(at: 20, m); a.refuse(); a.jumped(to: 20); return a.skip(at: 20, m) }, nil, "点了返回片头：不再跳")
            same(go(m) { a in _ = a.skip(at: 20, m); a.jumped(to: 0); return a.skip(at: 20, m) }, nil, "跳过以后自己拖回来：不再跳")
            same(go(m) { a in _ = a.skip(at: 20, m); a.jumped(to: 95); a.jumped(to: 800); return a.isOver ? 0...1 : nil }, nil, "跳过以后往后拖：不算回来")
            same(go(head) { a in a.jumped(to: 0); return a.skip(at: 0.1, head) }, 0...60, "一开头就是片头：开播那一下不算人拖的")
            same(go(head) { a in a.jumped(to: 0.9); return a.skip(at: 1, head) }, 0...60, "开播那一下，手机忙，过了快一秒才看")
            same(go(head) { a in _ = a.skip(at: 0.2, head); a.jumped(to: 0.3); return a.skip(at: 0.4, head) }, nil, "刚跳过又拖回最开头：想看")
            same(go(head) { a in a.jumped(to: 500); a.jumped(to: 0); return a.skip(at: 0.1, head) }, nil, "接着看的，拖回开头：想看")
            same(go(head) { a in _ = a.skip(at: 500, head); a.jumped(to: 0); return a.skip(at: 0.1, head) }, nil, "看到后面又拖回开头：想看")
            same(go(head) { $0.skip(at: 6, head, fresh: true) }, 0...60, "标记晚到几秒")
            same(go(head) { $0.skip(at: 6, head) }, nil, "不是刚到手的")
            same(go(head) { $0.skip(at: .nan, head) }, nil, "不是数")
        }
        // 离谱的当没有
        let bad: [(String, [C])] = [("只有起点", [C(kind: .introStart, start: 30)]), ("只有终点", [C(kind: .introEnd, start: 95)]), ("终点在起点前", intro(95, 30)), ("长得不像话", intro(10, 400)),
                                    ("短得没必要跳", intro(10, 13)), ("比片子还长", intro(2650, 2900)), ("不是数", intro(.nan, 90)), ("负的", intro(-5, 60)), ("片尾从头开始", [C(kind: .credits, start: 0)]),
                                    ("片尾在前半部", [C(kind: .credits, start: 900)]), ("片尾只剩一眨眼", [C(kind: .credits, start: 2698)]), ("片尾在片子外面", [C(kind: .credits, start: 9000)]), ("什么都没有", [])]
        for (n, l) in bad { let x = ExternalMarks(l, duration: 2700); ok(x.intros.isEmpty && x.credits == nil && x.edges.isEmpty, n, x) }
        same(ExternalMarks(intro(0, 60), duration: 2700).prompt(at: 0), .intro(60), "一开头就是片头")
        same(ExternalMarks([C(kind: .introStart, start: 5)] + intro(30, 95), duration: 2700).intros, [30...95], "两个起点：配近的那个")
        same(ExternalMarks(intro(30, 95) + intro(1300, 1360), duration: 2700).intros.count, 2, "两段片头（两集拼在一起的）")
        for d in [0, .nan, .infinity, -1] { ok(ExternalMarks(intro(30, 95), duration: d).edges.isEmpty, "不知道片长 \(d)") }
        // 章节
        func ch(_ l: [(Double, String?)], _ d: Double = 2700) -> ExternalMarks { ExternalMarks(l.map { C(kind: .chapter, start: $0.0, name: $0.1) }, duration: d) }
        let c = ch([(600, "决战"), (0, "Chapter 01"), (300, " "), (900, "第 4 章"), (1200, "00:20:00.000"), (1500, "1917"), (1500.2, "重的"), (9999, "片外")])
        same(c.chapters.map(\.start), [0, 300, 600, 900, 1200, 1500], "章节按先后，重的、片外的不要")
        same(c.chapters.map(\.name), [nil, nil, "决战", nil, nil, nil], "编号、时刻不是名字")
        same([-1, 0, 299, 300, 5000].map { c.chapter(at: $0) }, [nil, 0, 0, 1, 5], "正在放第几章")
        ok(ch([(0, "全片")]).chapters.isEmpty, "只有一章：不列")
        same(ExternalMarks(intro(30, 95) + [C(kind: .chapter, start: 0, name: "甲"), C(kind: .chapter, start: 95, name: "乙")], duration: 2700).chapters.count, 2, "片头片尾不混进章节")

        // 服务器没标的：照章节自己的名字认，一截到下一章为止
        func shows(_ l: [(Double, String?)], _ at: [Double]) -> [ExternalMarks.Prompt?] { let m = ch(l); return at.map { m.prompt(at: $0) } }
        func leaps(_ l: [(Double, String?)], _ t: Double) -> ClosedRange<Double>? { var a = ExternalAutoSkip(); return a.skip(at: t, ch(l)) }
        let anime: [(Double, String?)] = [(0, "Avant"), (60, "Opening"), (150, "Part A"), (1300, "Part B"), (2520, "Ending"), (2610, "Preview")]
        same(shows(anime, [59, 60, 147, 148.5, 1000, 2519, 2520, 2620]), [nil, .intro(150), .intro(150), nil, nil, nil, .credits, .credits], "章节叫 Opening、Ending、Preview")
        same(leaps(anime, 60), 60...150, "叫 Opening 的自己跳")
        for n in ["OP", "op1", "片头", "片头曲", "主题曲"] { same([ch([(0, "甲"), (60, n), (150, "乙")]).prompt(at: 60)], [.intro(150)], "片头：\(n)"); same(leaps([(0, "甲"), (60, n), (150, "乙")], 60), 60...150, "自己跳：\(n)") }
        let intro = [(0.0, "Intro" as String?), (90, "Act 1")]
        same(shows(intro, [1, 89]), [.intro(90), nil], "叫 Intro 的出按钮"); same(leaps(intro, 0), nil, "叫 Intro 的可能是引子：不自己跳")
        same(shows([(0, "前情提要"), (60, "片头"), (150, "正片")], [1]), [.recap(150)], "前情提要连着片头：一次跳过两截"); same(leaps([(0, "Previously On"), (60, "OP"), (150, "A")], 0), 0...150, "前情提要也自己跳")
        same(shows([(0, "Recap"), (60, "Intro"), (150, "A")], [1]), [.recap(150)], "连着 Intro 的照样一颗按钮"); same(leaps([(0, "Recap"), (60, "Intro"), (150, "A")], 0), nil, "一跳会跳过 Intro 的：等人点")
        same(shows([(0, "A"), (60, "OP"), (70, "B"), (300, "OP"), (500, "C"), (1400, "OP"), (1490, "D")], [60, 300, 1400]), [nil, nil, nil], "太短、太长、在后半部的不是片头")
        same(shows([(0, "The Opening"), (90, "Opening Night"), (180, "Intro to Physics"), (300, "B")], [1, 91, 181]), [nil, nil, nil], "名字里碰巧有这几个字的不算")
        same([ch([(0, "A"), (2400, "ED"), (2490, "Part C")]).credits, ch([(0, "A"), (2400, "ED"), (2490, "Part C"), (2670, "Preview")]).credits], [nil, 2670], "片尾曲后面还有正片：不当片尾，后面的下集预告才算")
        same([ch([(0, "A"), (2400, "End Credits")]).credits, ch([(0, "A"), (2400, "片尾")]).credits, ch([(0, "A"), (2100, "Ending")]).credits, ch([(0, "A"), (900, "Credits")]).credits], [2400, 2400, nil, nil], "最后一章叫片尾；太长的 Ending 是最后一场戏；前半部的不算")
        // 服务器标过的那一种照它的，没标的才补
        let marked = ExternalMarks([C(kind: .introStart, start: 30), C(kind: .introEnd, start: 95)] + anime.map { C(kind: .chapter, start: $0.0, name: $0.1) }, duration: 2700)
        same([marked.prompt(at: 40), marked.prompt(at: 100), marked.prompt(at: 2530)], [.intro(95), nil, .credits], "服务器标了片头：不再照名字另认一段，片尾没标的照样补")
    }

    private static func timeline() async {
        func at(_ s: Double, _ marker: String? = nil, _ name: String? = nil) -> JSON { ["StartPositionTicks": Int64(s * 10_000_000), "MarkerType": marker ?? "Chapter", "Name": name ?? ""] }
        // 4.7、4.8：写在条目上，给的先后是乱的
        var item: JSON = ["Id": "85", "Path": "/m/a.720p.mkv", "Chapters": [at(0), at(180), at(30, "IntroStart"), at(95, "IntroEnd"), at(650, "CreditsStart")],
                          "MediaSources": [["Id": "s4k", "Path": "/m/a.2160p.mkv"], ["Id": "s720", "Path": "/m/a.720p.mkv"]]]
        let f = Fake { _ in Fake.Reply(item) }, c = client(.emby, f)
        let l = (try? await c.chapters(of: "85", source: "s720")) ?? []
        same(l.map(\.start), [0, 30, 95, 180, 650], "条目上的章节，排好先后")
        same(l.map(\.kind), [.chapter, .introStart, .introEnd, .chapter, .credits], "哪个是片头片尾")
        ok(f.asks.count == 1 && f.asks[0].line == "GET /emby/Users/USER/Items/85" && f.asks[0]["Fields"].contains("Chapters"), "只问一次", f.asks.map(\.line))
        same((try? await c.chapters(of: "85", source: "s4k"))?.count, 0, "放的是别的版本：条目上的不是它的")
        item["MediaSources"] = [["Id": "s4k", "ItemId": "84", "Chapters": [at(7)]], ["Id": "s720", "ItemId": "85"]]
        same((try? await c.chapters(of: "85", source: "s4k"))?.map(\.start), [7], "写在那一份上的先用")
        same((try? await c.chapters(of: "85", source: "s720"))?.count, 5, "条目自己那一份")
        // Jellyfin：说有才去问片头片尾
        let has = Box(true), status = Box(200)
        let j = Fake { a in
            guard a.line.hasPrefix("GET /MediaSegments/") else { return Fake.Reply(["Id": "j1", "Chapters": [["StartPositionTicks": 0, "Name": "甲"]], "MediaSources": [["Id": "j1", "HasSegments": has.value]]]) }
            return Fake.Reply(["Items": [["Type": "Outro", "StartTicks": 6_500_000_000, "EndTicks": 7_000_000_000], ["Type": "Intro", "StartTicks": 300_000_000, "EndTicks": 950_000_000],
                                         ["Type": "Recap", "StartTicks": 0, "EndTicks": 300_000_000], ["Type": "Commercial", "StartTicks": 3_000_000_000, "EndTicks": 3_600_000_000],
                                         ["Type": "Preview", "StartTicks": 7_000_000_000, "EndTicks": 7_200_000_000], ["Type": "Unknown", "StartTicks": 1, "EndTicks": 9], ["Type": "Intro", "StartTicks": 5]]], status.value)
        }
        let k = client(.jellyfin, j)
        let all = (try? await k.chapters(of: "j1", source: "j1")) ?? []
        same(all.map { "\($0.start) \($0.kind.rawValue)" }.sorted(), ["0.0 chapter", "0.0 recapStart", "30.0 introStart", "30.0 recapEnd", "300.0 adStart", "360.0 adEnd", "650.0 credits", "700.0 previewStart", "720.0 previewEnd", "95.0 introEnd"], "Jellyfin 的几种标记")
        let m = ExternalMarks(all, duration: 725)
        ok(m.prompt(at: 5) == .recap(95) && m.prompt(at: 40) == .intro(95) && m.prompt(at: 310) == .ad(360) && m.credits == 650, "理好以后", m)
        same(j.asks.map(\.line), ["GET /Items/j1", "GET /MediaSegments/j1"], "两条都问")
        status.value = 500
        same((try? await k.chapters(of: "j1", source: "j1"))?.map(\.kind), [.chapter], "片头片尾没问成：章节照样有")
        has.value = false; j.forget()
        _ = try? await k.chapters(of: "j1", source: "j1")
        same(j.asks.count, 1, "没有片头片尾：不多问（10.10 以前没有这个接口）")
        same(await trap { try await client(.emby, Fake { _ in nil }).chapters(of: "1", source: nil) }, "not found", "问不到")
    }

    private static func discs() async {
        func one(_ id: String, _ n: Int, _ s: Double) -> JSON { ["Id": id, "Name": "Ben-Hur (1959)-part\(n)", "Type": id == "87" ? "Movie" : "Video", "RunTimeTicks": Int64(s * 10_000_000),
                                                                   "MediaSources": [["Id": "m\(id)", "ItemId": id, "Container": "mkv", "Path": "/m/Ben-Hur (1959)-part\(n).mkv", "Size": 5_000_000]]] }
        // 4.8：打头的是第二段
        let f = Fake { a in a.line.hasSuffix("/AdditionalParts") ? page([one("99", 10, 16), one("89", 1, 12)]) : Fake.Reply(one("87", 2, 14)) }
        let l = (try? await client(.emby, f).parts(of: "87")) ?? []
        same(l.map(\.file.key), ["89", "87", "99"], "照文件名排：1、2、10")
        same(l.map(\.length), [12, 14, 16], "各有多长")
        ok(l.first?.file.name == "Ben-Hur (1959)-part1.mkv" && l.first?.file.source == "m89", "是哪个文件", l.first ?? "")
        same(Set(f.asks.map(\.line)), ["GET /emby/Videos/87/AdditionalParts", "GET /emby/Users/USER/Items/87"], "问了哪两条")
        same(await trap { try await client(.emby, Fake { _ in Fake.Reply(["error": "x"]) }).parts(of: "87") }, "bad response", "回的不是一页")

        let x = ExternalParts(film: "ext:a/87", [("ext:a/89", "1", 3000), ("ext:a/87", "2", 2000), ("ext:a/99", "3", nil)])
        same(x.total, 8600, "一共多长；不知道的当一小时")
        same(x.parts.map(\.before), [0, 3000, 5000], "前面有多长")
        let at: [(Double, Int, Double)] = [(0, 0, 0), (2999, 0, 2999), (3000, 1, 0), (3600, 1, 600), (8000, 2, 3000), (99999, 2, 94999), (.nan, 0, 0), (-3, 0, 0)]
        for (p, i, s) in at { let g = x.place(p); ok(g.index == i && g.at == s, "整部的第 \(p) 秒", g) }
        for (a, b) in [("Kill Bill (2003) - cd1", "Kill Bill (2003)"), ("Ben-Hur (1959)-part2", "Ben-Hur (1959)"), ("Tora (Disc 1)", "Tora"), ("cd1", "cd1"), ("沙丘 第二部", "沙丘 第二部"), ("Dune", "Dune")] {
            same(ExternalParts.title(a), b, "片名 \(a)")
        }
        // 分了段的才去掉
        for (n, title) in [(2, "Kill Bill"), (1, "Kill Bill (2003) - cd1")] {
            let g = Fake { _ in page([["Id": "5", "Type": "Movie", "Name": "Kill Bill (2003) - cd1", "PartCount": n, "MediaSources": [["Id": "s5", "ItemId": "5", "Path": "/m/k - cd1.mkv", "Container": "mkv"]]]]) }
            let m = (try? await client(.emby, g).titles(["5"]))?.first?.movie
            ok(m?.title == title && m?.parts == (n > 1 ? n : nil), "\(n) 段的片名", m ?? "")
        }
    }

    // MARK: 观看状态和服务器互通

    private static let day = 86_400.0, t0 = 1_790_000_000.0

    /// 本机的一条。片 = 电影，剧 = 「甲」第 1 季
    private static func mine(_ i: String, _ pos: Double, _ dur: Double = 6000, at: Double, ep: Int? = nil, queued: Bool? = nil, hidden: Bool? = nil) -> WatchEntry {
        WatchEntry(path: ExternalPath.file("nas", i), name: "", title: "", position: pos, duration: dur, updated: Date(timeIntervalSince1970: t0 + at), seriesPath: ep == nil ? nil : ExternalPath.season("nas", "9", 1), episode: ep, queued: queued, hidden: hidden)
    }

    private static func far(_ i: String, _ pos: Double, at: Double?, ep: Int? = nil, played: Bool = false, dur: Double? = 6000) -> ExternalMark {
        ExternalMark(item: i, movie: ep == nil, position: pos, duration: dur, played: played, at: at.map { t0 + $0 }, show: ep == nil ? nil : "9", season: ep == nil ? nil : 1, episode: ep)
    }

    private static func merge(_ rows: [ExternalMark], _ have: [WatchEntry] = [], whole: Bool = true, late: [ExternalLate] = [], shown: [String: String] = [:], dates: [String: Double] = [:], gone: [String: Double] = [:],
                              split: Set<String> = [], since: Double = 0, now: Double = 2 * 86_400) -> ExternalMerge {
        ExternalMerge.rows(rows, whole: whole, have: have, late: Dictionary(uniqueKeysWithValues: late.map { ($0.path, $0) }), shown: shown, dates: dates.mapValues { t0 + $0 }, gone: gone.mapValues { t0 + $0 }, split: split, since: t0 + since, now: t0 + now) { r in
            // 同一集的别的版本，沿用本机那一条的路径
            let twin = have.first { $0.episode != nil && $0.episode == r.episode }?.path
            var e = mine(r.item, r.position, r.position > 0 ? r.duration ?? 0 : 0, at: 0, ep: r.episode, queued: r.position > 0 ? nil : true)
            e.path = twin ?? e.path
            return e
        }
    }

    private static func states() {
        func at(_ e: WatchEntry?) -> Double? { e.map { ($0.updated.timeIntervalSince1970 - t0).rounded() } }
        // 谁听谁的
        var m = merge([far("1", 3000, at: 100)], [mine("1", 1200, at: 50)])
        ok(m.put.first?.position == 3000 && at(m.put.first) == 100, "在别处接着看了：听服务器", m)
        m = merge([far("1", 3000, at: 100)], [mine("1", 1200, at: 900)])
        same(m.put.first?.position, 3000, "本机停下的时间晚，没有待补的：还是听服务器（那是开始的时间）")
        same(merge([far("1", 3000, at: 100)], [mine("1", 3010, at: 900)]), ExternalMerge(), "差 15 秒以内：不动")
        same(merge([far("1", 3000, at: 100)], [mine("1", 1200, at: day)]), ExternalMerge(), "差着半天以上：不是同一次，服务器不知道后来那一次")
        same(merge([far("1", 3000, at: 100)], [mine("1", 4000, at: 2 * day - 10)], now: 2 * day), ExternalMerge(), "刚停下的：「停了」那一条可能还在路上")
        same(merge([far("1", 3000, at: 100, played: true)]).put.first?.position, 3000, "重看一部看过的：位置大于 0 优先于已看")
        let late = ExternalLate(item: "1", path: "ext:nas/1", position: 4000, length: 6000, began: t0 + 500, saved: t0 + 900)
        m = merge([far("1", 3000, at: 100)], [mine("1", 4000, at: 900)], late: [late])
        ok(m.put.isEmpty && m.stale.isEmpty, "有待补的、本机更新：等着补", m)
        m = merge([far("1", 3000, at: 800)], [mine("1", 4000, at: 900)], late: [late])
        ok(m.put.first?.position == 3000 && m.stale == ["1"], "有待补的、服务器更新：不补了", m)
        same(merge([far("1", 3000, at: 505)], [mine("1", 4000, at: 900)], late: [late]).put.count, 0, "差几秒：是同一次")

        // 下一集
        m = merge([far("8", 500, at: 300), far("12", 0, at: nil, ep: 2)], dates: ["9": 200])
        ok(m.put.count == 2 && m.put[1].queued == true && at(m.put[1]) == 200, "下一集没有时间：用看完上一集的时间", m)
        ok(at(merge([far("8", 500, at: 300), far("12", 0, at: nil, ep: 2)]).put.last).map { $0 <= 300 } == true, "也问不到的：排在它前面那条的后面")
        same(merge([far("12", 0, at: nil, ep: 2)], [mine("12", 0, 0, at: 5, ep: 2)]), ExternalMerge(), "已经排着的：不动")
        same(merge([far("12", 900, at: 300, ep: 2), far("13", 0, at: nil, ep: 3)], dates: ["9": 300]).put.map(\.path), ["ext:nas/12"], "重看着第 2 集：第 3 集不顶掉它")
        same(merge([far("12", 900, at: 300, ep: 2), far("18", 0, at: nil, ep: 8)], dates: ["9": 900]).put.count, 2, "第 2 集是很早以前没看完的：后来看到的下一集照样排上")
        same(merge([far("12", 0, at: nil, ep: 2)], [mine("12", 900, at: 500, ep: 2)], dates: ["9": 200]), ExternalMerge(), "本机后来已经放过一截的：不清零")
        same(merge([far("76", 900, at: 100, ep: 2)], [mine("77", 30, at: 5, ep: 2)]).put.map(\.path), ["ext:nas/77"], "两处给的编号不一样：按集号沿用本机的路径")
        // 上一集是在这台设备上看完的：服务器记的是开始的时间（200），本机记的是停下的（2900）
        let done = mine("11", 6000, at: 2900, ep: 1)
        same(at(merge([far("12", 0, at: nil, ep: 2)], [done], dates: ["9": 200]).put.first), 2900, "下一集接在看完的那一集后面，不然这部剧还是停在看完的那一集")
        same(at(merge([far("12", 0, at: nil, ep: 2)], [done, mine("12", 0, 0, at: 200, ep: 2, queued: true)], dates: ["9": 200]).put.first), 2900, "以前排在前面、列不出来的：挪过来")
        same(merge([far("12", 0, at: nil, ep: 2)], [done, mine("12", 0, 0, at: 2901, ep: 2, queued: true)], dates: ["9": 200]), ExternalMerge(), "已经接上了：不动")
        same(merge([far("12", 0, at: nil, ep: 2)], [done, mine("12", 0, 0, at: 200, ep: 2, queued: true, hidden: true)], dates: ["9": 200]), ExternalMerge(), "拿掉了的：不挪回来")
        same(at(merge([far("12", 0, at: nil, ep: 2)], [mine("13", 6000, at: 2900, ep: 3)], dates: ["9": 200]).put.first), 200, "已经看到后面去了：不顶到前面")

        // 列表里没有的
        let one = [mine("1", 1200, at: 50)]
        same(merge([], one, since: 100).doubt, [:], "从没进过列表、上一轮就有的：不问，也不动")
        same(merge([], one, since: 10).doubt, ["1": "ext:nas/1"], "上一轮以后才放的：问一次")
        same(merge([], one, shown: ["4": "ext:nas/1"], since: 100).doubt, ["4": "ext:nas/1"], "上一轮还在列表里的：拿列表里的那个编号去问")
        same(merge([], one, whole: false, since: 10).doubt, [:], "列表没给全的：没有不说明什么")
        same(merge([], [mine("11", 2700, 2700, at: 50, ep: 1)], since: 10).doubt, [:], "看完的那一集留着，不问")
        func answer(_ m: ExternalMark, _ e: WatchEntry, listed: Bool = true, whole: Bool = true) -> ExternalMerge {
            ExternalMerge.answers([m], doubt: [m.item: e.path], have: [e.path: e], shown: listed ? [m.item: e.path] : [:], whole: whole)
        }
        same(answer(far("1", 0, at: 40, played: true), one[0]).drop, ["ext:nas/1"], "电影在别处看完：不再列")
        same(answer(far("1", 0, at: 40, played: true), one[0], listed: false).drop, ["ext:nas/1"], "看到 92% 关掉的，服务器算看完：跟着它")
        same(answer(far("1", 0, at: -2 * day, played: true), one[0], listed: false), ExternalMerge(), "很久以前看完的、现在本机在重看：不动")
        m = answer(far("11", 0, at: 60, ep: 1, played: true), mine("11", 900, 2700, at: 50, ep: 1))
        ok(m.put.first?.fraction == 1 && at(m.put.first) == 60, "一集在别处看完：记成看到头", m)
        same(answer(far("1", 0, at: nil), one[0]).drop, ["ext:nas/1"], "在别处标成没看过")
        same(answer(far("1", 0, at: nil), one[0], listed: false), ExternalMerge(), "没进过列表、服务器什么也没记着：本机的位置不丢")
        m = answer(far("1", 1500, at: 40), one[0])
        ok(m.put.first?.hidden == true && m.put.first?.position == 1500, "在别处从「继续观看」拿掉：不列，位置留着", m)
        same(answer(far("1", 1500, at: 40), one[0], listed: false), ExternalMerge(), "那个库不在首页显示：不当成拿掉了")
        same(answer(far("1", 1500, at: 40), one[0], whole: false), ExternalMerge(), "只是被挤出了前 30 条")

        // 分两张碟的：本机按整部记，服务器放完 CD1 就说看过了
        let two = [mine("1", 7000, 12000, at: 50)]
        same([merge([], two, split: ["ext:nas/1"], since: 10).doubt, merge([], two, shown: ["1": "ext:nas/1"], split: ["ext:nas/1"], since: 10).doubt], [[:], [:]], "停在 CD2 的：没列出来不去问，不会当成看完了删掉")
        m = merge([far("1", 1000, at: 100)], two, split: ["ext:nas/1"])
        ok(m.put.first?.position == 1000 && m.put.first?.duration == 12000, "在别处从 CD1 重新看了：位置听服务器，片长还是整部的", m)

        // 拿掉的不回来
        same(merge([far("1", 1200, at: 50)], gone: ["1": 100]).put.count, 0, "清掉的不回来")
        same(merge([far("1", 1300, at: 150)], gone: ["1": 100]).put.count, 1, "清掉以后又在别处看的：出现")
        same(merge([far("12", 0, at: nil, ep: 2)], dates: ["9": 200], gone: ["12": 100]).put.count, 0, "拿掉的下一集：没放过就不回来")
        same(merge([far("1", 1200, at: 150)], [mine("1", 1200, at: 50, hidden: true)]).put.first?.hidden, nil, "拿掉以后又放过、位置没变：回来")

        // 补不补、补到哪儿
        same(late.settled(far("1", 100, at: 90), nil), late, "服务器的旧：补")
        same(late.settled(far("1", 100, at: 600), nil), nil, "服务器的新：不补")
        same(late.settled(far("1", 5000, at: 501), mine("1", 5000, at: 2000))?.position, 5000, "断了一下又报得上去的：不拿旧位置盖掉")
        same(late.settled(far("1", 5000, at: 501), nil), nil, "同一次、后来报上去了的：不补")
        same(late.settled(far("1", 100, at: 501), nil)?.position, 4000, "同一次、后面的没报上去：补")

        // 老数据
        let old: WatchEntry? = decoded(["path": "/a", "name": "a", "title": "a", "position": 1, "duration": 2, "updated": 3])
        ok(old != nil && old?.queued == nil && old?.hidden == nil, "以前存的进度解得开")
    }

    private static func talks() async {
        func row(_ i: String, _ type: String, _ data: JSON, _ more: JSON = [:]) -> JSON { ["Id": i, "Type": type, "Name": "n", "RunTimeTicks": 60_000_000_000, "UserData": data].merging(more) { _, b in b } }
        let resume = page([row("1", "Movie", ["PlaybackPositionTicks": 12_000_000_000, "LastPlayedDate": "2026-12-22T20:00:00.1234567Z"]), row("7", "Movie", ["PlaybackPositionTicks": 0]), ["Name": "坏的"]])
        let next = page([row("12", "Episode", ["PlaybackPositionTicks": 0], ["SeriesId": "9", "SeasonId": "91", "ParentIndexNumber": 1, "IndexNumber": 2])])
        for kind in [ExternalKind.emby, .jellyfin] {
            let f = Fake { q in q.line.hasSuffix("/Items/Resume") ? resume : q.line.hasSuffix("/Shows/NextUp") ? next : nil }, r = try? await client(kind, f).resuming(in: "lib", limit: 30)
            ok(r?.list.first?.item == "1" && r?.list.first?.position == 1200 && r?.list.first?.duration == 6000 && r?.whole == true, "\(kind) 解得出，坏的只丢那一条", r as Any)
            same(r?.list.map(\.item), kind == .emby ? ["1"] : ["1", "12"], "\(kind) 位置是 0 的电影不要；Jellyfin 的下一集另问")
            let q = f.asks.first
            ok(q?["ParentId"] == "lib" && q?["Limit"] == "30" && q?["IncludeItemTypes"] == "Movie,Episode" && q?["EnableTotalRecordCount"] == "false" && q?["Fields"] == "UserDataLastPlayedDate,DateCreated", "\(kind) 怎么问的", f.asks.map(\.url))
            // 假服务器的钟停在 2026-12-22 21:00：换成本机的钟以后，还是「一小时以前」
            ok(r?.list.first?.at.map { abs(Date().timeIntervalSince1970 - $0 - 3600) < 5 } == true, "\(kind) 两边的钟差校正", r?.list.first?.at as Any)
        }
        // 最近看完的是哪一集；在后台只要下一集，一个请求
        func seen(_ i: String, _ show: String, _ n: Int, _ at: String) -> JSON { row(i, "Episode", ["Played": true, "LastPlayedDate": at], ["SeriesId": show, "ParentIndexNumber": 1, "IndexNumber": n]) }
        let ends = Fake { _ in page([seen("a", "9", 3, "2026-12-22T19:00:00Z"), seen("b", "9", 5, "2026-12-22T20:00:00Z"), seen("c", "9", 4, "2026-12-22T20:00:00Z"), seen("d", "8", 1, "2026-12-01T20:00:00Z")]) }
        let last = try? await client(.emby, ends).lately(30, show: "9")
        ok(last?["9"]?.episode == 5 && last?["8"]?.episode == 1 && ends.asks.first?["ParentId"] == "9", "每部剧最近看完的一集，一起标的算后面那一集", last as Any)
        let fresh = page([row("12", "Episode", ["PlaybackPositionTicks": 0], ["SeriesId": "9", "ParentIndexNumber": 1, "IndexNumber": 2, "DateCreated": "2026-12-22T20:00:00.0000000Z"]), row("13", "Episode", ["PlaybackPositionTicks": 9_000_000_000], ["SeriesId": "7"])])
        for kind in [ExternalKind.emby, .jellyfin] {
            let f = Fake { _ in fresh }, r = try? await client(kind, f).upNext(30)
            ok(r?.map(\.item) == ["12"] && r?.first?.added.map { abs(Date().timeIntervalSince1970 - $0 - 3600) < 5 } == true, "\(kind) 下一集带着进库的时间（换成本机的钟）", r as Any)
            same(f.asks.map(\.line), [kind == .emby ? "GET /emby/Users/USER/Items/Resume" : "GET /Shows/NextUp"], "\(kind) 一个请求")
        }
        let list = (1...23).map { ExternalLate(item: "\($0)", path: "ext:nas/\($0)", position: $0 == 23 ? 5900 : 700, length: $0 == 23 ? 6000 : nil, began: t0, saved: t0) }
        let f = Fake { q in Fake.Reply("", 204) }
        try? await client(.emby, f).late(list, known: Set(list.dropLast(2).map(\.item)), server: "S", ahead: 60)
        same(f.asks.map(\.line), ["POST /emby/Sync/OfflineActions", "POST /emby/Sync/OfflineActions", "POST /emby/Users/USER/Items/22/UserData", "POST /emby/Users/USER/PlayedItems/23"], "补报：20 条一个请求；没有片长的单独写位置，看完了的标已看")
        same(f.asks.last?["DatePlayed"].count, 14, "时间写成 yyyyMMddHHmmss")
        same(f.asks[2].body["LastPlayedDate"] as? String, "2026-09-21T14:14:20Z", "时间换成服务器的钟")
        let j = Fake { q in q.line.hasSuffix("/UserData") ? nil : Fake.Reply("", 204) }
        try? await client(.jellyfin, j).late(Array(list.prefix(1)), known: ["1"], server: "S", ahead: 0)
        same(j.asks.map(\.line), ["POST /Users/USER/Items/1/UserData", "POST /Sessions/Playing/Stopped"], "老的 Jellyfin：补一条「停了」")
        let g = Fake { _ in Fake.Reply("", 200) }, c = client(.emby, g)
        try? await c.hide("1"); try? await c.play("2", false, at: 0); try? await c.favorite("3", true); try? await c.favorite("3", false)
        same(g.asks.map(\.line), ["POST /emby/Users/USER/Items/1/HideFromResume", "DELETE /emby/Users/USER/PlayedItems/2", "POST /emby/Users/USER/FavoriteItems/3", "DELETE /emby/Users/USER/FavoriteItems/3"], "拿掉、标未看、收藏")
        same(g.asks[0]["Hide"], "true", "拿掉要写 Hide=true")
    }

    // MARK: 仿 Emby 接口的

    /// 有的服务器只是照着 Emby 的接口写的：Ids 不认，回一批不相干的；单独取一个条目是好的
    private static func imitators() async {
        let own: [String: JSON] = [
            "1": item("Movie", "1", "甲", 1, ["RunTimeTicks": 60_000_000_000, "UserData": ["PlaybackPositionTicks": 7_000_000_000, "LastPlayedDate": "2026-12-22T20:00:00.0000000Z"], "MediaSources": [["Id": "src"]]]),
            "2": item("Episode", "2", "乙", 1, ["UserData": ["Played": true]]),
            "p1": item("Person", "p1", "演员", 1, ["ProviderIds": ["Tmdb": "77"]]),
        ]
        func fake(_ more: @escaping (Fake.Ask) -> Fake.Reply? = { _ in nil }) -> Fake {
            Fake { q in
                if let r = more(q) { return r }
                if q.line == "GET /emby/Users/USER/Items" { return page([item(q["IncludeItemTypes"] == "Person" ? "Person" : "Episode", "88", "不相干", 1), item("Person", "89", "不相干", 1)]) }
                return own[q.url.lastPathComponent].map { Fake.Reply($0) }
            }
        }
        var f = fake()
        let m = try? await client(.emby, f).marks(of: ["1", "2", "没了"])
        same(m?.list.map(\.item), ["1", "2"], "不认 Ids：观看状态挨个取，不相干的不要，没了的不算")
        ok(m?.list.first?.position == 700 && m?.list.last?.played == true, "挨个取来的看到哪儿、看完没有", m as Any)
        // 编号对得上、只是少了一条的，是真的没有：不多问
        f = Fake { _ in page([own["1"]!]) }
        same((try? await client(.emby, f).marks(of: ["1", "没了"]))?.list.map(\.item), ["1"], "认 Ids 的：少一条就是没有")
        same(f.asks.count, 1, "认 Ids 的只问一句")

        // 详情、清单：单独取。没试过的先照按编号问，回来的不是它就改；已经知道的（loose）直接单独取
        let film = item("Movie", "1", "甲", 1, ["ProviderIds": ["Tmdb": "11"], "Overview": "简介", "MediaSources": [["Id": "src", "Container": "mkv"]]])
        let show = item("Series", "5", "丙", 1, ["ProviderIds": ["Tmdb": "55"]])
        func single(_ q: Fake.Ask) -> Fake.Reply? { ["1": film, "5": show][q.url.lastPathComponent].map { Fake.Reply($0) } }
        for known in [false, true] {
            f = fake(single)
            var c = client(.emby, f)
            c.loose = known
            let l = try? await c.titles(["1", "没了", "5"])
            same(l?.map(\.key), ["1", "5"], "不认 Ids（\(known ? "知道" : "头一次")）：一部部取，不相干的不要，没了的不算")
            same([l?.first?.tmdb, l?.last?.tmdb], [11, 55], "取来的有 TMDB 编号")
            same(f.asks.filter { $0.line.hasSuffix("/Items") }.count, known ? 0 : 1, "知道了的不再白问一句")
        }
        ok((try? await client(.emby, fake()).honors("1")) == false, "认得出它不认")
        ok((try? await client(.emby, Fake { q in page([item("Movie", q["Ids"], "甲", 1)]) }).honors("1")) == true, "真的 Emby：回的就是它")
        // 剧：资料单独取，季和集照常
        let whole = try? await client(.emby, fake { q in
            q.line == "GET /emby/Shows/5/Seasons" ? page([["Id": "s1", "Type": "Season", "IndexNumber": 1, "ChildCount": 0]])
                : q.line == "GET /emby/Shows/5/Episodes" ? page((1...40).map { ["Id": "e\($0)", "Type": "Episode", "Name": "第 \($0) 集", "IndexNumber": $0, "ParentIndexNumber": 1, "SeasonId": "s1"] }) : single(q)
        }).show("5")
        ok(whole?.tmdb == 55 && whole?.seasons.first?.count == 40, "点开剧：资料有，说 0 集的那一季按集数出来", whole as Any)
        // 收藏、看没看过、年份：它不理，自己核对。一部都对不上就停，不翻整个库
        var some: [JSON] = (1...60).map { n in item("Movie", "\(100 + n)", "片\(n)", 1, ["ProductionYear": n == 7 ? 2026 : 2001, "UserData": ["IsFavorite": n == 3, "Played": n <= 20]]) }
        some = some.map { var i = $0; i["DateCreated"] = nil; return i }
        let films = ExternalRoot(id: "f00d", name: "电影", type: "movies")
        f = Fake { q in
            if q.line == "GET /emby/Genres" { return page([["Id": "2148", "Name": "动作"], ["Id": "9", "Name": "爱情"]]) }
            return page(q["GenreIds"] == "2148" ? Array(some.prefix(5)) : some)
        }
        var c = client(.emby, f)
        c.loose = true
        func sieve(_ change: (inout ExternalFilter) -> Void) async -> ExternalPage? { var x = ExternalFilter(); change(&x); return try? await c.page(in: films, sort: .added, filter: x, at: 0) }
        var p = await sieve { $0.favorite = true }
        same(p?.titles.map(\.key), ["103"], "收藏：只留真的收藏了的")
        p = await sieve { $0.unplayed = true }
        same([p?.titles.count, p?.next], [40, 60], "没看过：接着能翻")
        p = await sieve { $0.years = [1999] }
        ok(p?.titles.isEmpty == true && p?.next == nil, "年份对不上的一页：停下，不翻整个库", p as Any)
        p = await sieve { $0.genres = ["Action", "动作"] }
        same(p?.titles.count, 5, "类型：换成它自己的编号")
        f.forget()
        p = await sieve { $0.genres = ["没有的类型"] }
        ok(p?.titles.isEmpty == true && f.asks.count == 1, "没有这种类型：不拿默认的那一批来充数")
        p = try? await c.page(in: nil, years: [2026], genres: [], movies: true, shows: true, at: 0)
        same(p?.titles.map(\.key), ["107"], "片库的年份页：不混进别的年份")
        // 最新：没写日期的照服务器的先后，不倒过来；不走「最新」那个接口（里面夹着人物、单独的一集）
        f = Fake { q in q.line.hasSuffix("/Latest") ? Fake.Reply([item("Person", "9", "人", 1)]) : page(q["IncludeItemTypes"] == "Movie" ? Array(some.prefix(5)) : []) }
        c = client(.emby, f)
        c.loose = true
        same((try? await c.newest(.home, limit: 5))?.movies.map(\.key), ["101", "102", "103", "104", "105"], "最新：先后照服务器的")
        // 一天核对一遍用过的：一轮只问几部，没轮到的不算没有了
        f = Fake { q in q.line.contains("/Items/") ? Fake.Reply("x", 404) : page([]) }
        c = client(.emby, f)
        c.loose = true
        var kept = ExternalCatalog()
        for n in 1...50 { kept.put(.movie(ExternalMovie(key: "k\(n)", title: "片", files: [ExternalFile(key: "k\(n)", name: "a.mkv", container: "mkv")])), now: Double(n)) }
        let news = try? await c.news(kept, pins: [], roots: [], limit: 5, now: 200_000)
        same([news?.asked.count, f.asks.filter { $0.line.contains("/Items/") }.count], [10, 10], "核对：一轮十部")
        if let news { kept.take(news, pins: [], now: 200_000) }
        same(kept.movies.count, 40, "问过、没有了的拿掉，没问的留着")

        same((try? await client(.emby, fake()).artist("p1"))??.tmdb, 77, "不认 Ids：演员单独取")
        ok((try? await client(.emby, fake()).artist("p2")) == .some(nil), "不认 Ids：没有这个人")
        ok((try? await client(.emby, fake()).artist("1")) == .some(nil), "不认 Ids：取来的不是人")

        for (id, code, want) in [("1", 500, "http 500"), ("没了", 500, "not found")] {
            let file = ExternalFile(key: id, name: "a.mkv", size: 5, container: "mkv", item: id, source: "src")
            same(await trap { try await client(.emby, fake { $0.line.hasSuffix("/PlaybackInfo") ? Fake.Reply("x", code) : nil }).stream(file) }, want, "不认 Ids：放的时候回 \(code)，条目 \(id)")
            let empty = fake { $0.line.hasSuffix("/PlaybackInfo") ? Fake.Reply(["MediaSources": [Any](), "ErrorCode": "NoCompatibleStream"]) : nil }
            same(await trap { try await client(.emby, empty).stream(file) }, id == "1" ? "no stream" : "not found", "不认 Ids：一份都没给，条目 \(id)")
        }
    }

    // MARK: 出错

    private static func errors() async {
        let show = ExternalShow(key: "a", title: "甲", seasons: []), season = ExternalSeason(number: 1, key: "s", count: 1, episodes: []), file = ExternalFile(key: "1", name: "a.mkv", size: 5, container: "mkv", item: "1", source: "1")
        for (code, want) in [(401, "sign-in"), (403, "forbidden"), (404, "not found"), (429, "http 429"), (503, "http 503"), (302, "bad response")] {
            let c = client(.jellyfin, Fake { q in q["Ids"] == "1" ? page([["Id": "1"]]) : Fake.Reply("x", code) })
            same([await trap { try await c.libraries() }, await trap { try await c.episodes(show: show, season: season) }, await trap { try await c.stream(file) }], [want, want, want], "状态 \(code)")
        }
        let web = client(.jellyfin, Fake { q in Fake.Reply("<html>") })
        same([await trap { try await web.libraries() }, await trap { try await web.episodes(show: show, season: season) }, await trap { try await web.newest(in: [], limit: 60) }], ["bad response", "bad response", "bad response"], "回的是网页")
        let gone = client(.emby, Fake { _ in throw URLError(.timedOut) }), stop = client(.emby, Fake { _ in throw URLError(.cancelled) }), odd = client(.emby, Fake { _ in throw ExternalError.localNetworkDenied })
        same([await trap { try await gone.libraries() }, await trap { try await stop.libraries() }, await trap { try await odd.libraries() }], ["unreachable", "cancelled", "local network denied"], "网络层的错")
        // 10.8 没有 /UserViews
        let old = Fake { $0.line == "GET /Users/USER/Views" ? page([["Id": "m", "Name": "电影", "CollectionType": "Movies", "Type": "CollectionFolder"], ["Id": "p", "Name": "播放列表", "Type": "ManualPlaylistsFolder"],
                                                                      ["Id": "b", "Name": "合集", "CollectionType": "boxsets"], ["Id": "l", "Name": "直播", "CollectionType": "livetv"], ["Id": "x", "Name": "混合", "CollectionType": NSNull()]]) : nil }
        same(try? await client(.jellyfin, old).libraries(), [ExternalRoot(id: "m", name: "电影", type: "movies"), ExternalRoot(id: "b", name: "合集", type: "boxsets"), ExternalRoot(id: "x", name: "混合", type: "mixed")], "老的 Jellyfin 的媒体库")
        let bad = client(.jellyfin, Fake { _ in nil }, base: "http://nas local:8096")
        ok(["address", "not found"].contains(await trap { try await bad.libraries() }), "地址不成样子")
    }
}
