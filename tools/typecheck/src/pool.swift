// 存在这台设备上的那几排（ExternalPages）、「快速添加」（ExternalPool、ExternalPoolList）：
// App 自己的 ExternalStore、ExternalCloud 对着假的 Emby、假的片库服务、假的云端（tests/browse.mjs）走一遍
import Foundation
import FoundationNetworking
import Observation

@MainActor enum PoolCheck {
    static func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, n, "得到 \(x)，应是 \(y)") }
    static var env: [String: String] = [:]
    static var store: ExternalStore { .shared }
    static var pool: ExternalPool { .shared }
    static var pages: ExternalPages { .shared }

    struct Seen: Decodable { var calls: [String], asked: [String], cloud: [String], bodies: String }
    struct Lib: Decodable, Equatable { var end: Bool, items: [String] }

    static func control<X: Decodable>(_ q: String, _ t: X.Type) async -> X {
        let (d, _) = try! await URLSession.shared.data(from: URL(string: env["BROWSE"]! + "/" + q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(["?"]))!)!)
        return try! JSONDecoder().decode(X.self, from: d)
    }
    /// 改那几台、云端的样子；回来的是上次以后都问过谁什么
    @discardableResult static func set(_ q: String = "") async -> Seen { await control("pool?" + q, Seen.self) }
    static func add(_ q: String) async { _ = await control("add?" + q, Int.self) }
    static func inside(_ id: String) async -> [String: Lib] { await control("list?id=" + id, [String: Lib].self) }
    static func rest(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    static func until(_ s: Double, _ done: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while !(await done()) { if Date() > end { return false }; await rest(0.1) }
        return true
    }

    // MARK: 说好的写法、地址

    static func list() {
        let l = ExternalPoolList([.init(key: "1204", tmdb: 27205), .init(key: "1198", show: true, tmdb: 101, byName: true), .init(key: "990017", title: "Film é"), .init(key: "12", tmdb: 550)])
        let v = try! JSONDecoder().decode([String].self, from: Data(env["VECTOR"]!.utf8))
        same(l.text, v[0], "写出来和后台说好的一字不差"); same(l.top, v[1], "top 也是")
        print("vector \(l.text) top \(l.top)")
        same(ExternalPoolList(text: l.text), l, "读得回来")
        let hex = (0..<300).map { (i: Int) -> ExternalPoolList.Item in
            var x = ExternalPoolList.Item(key: String(format: "%032x", i * 7 + 1))
            x.show = i % 3 == 0
            if i % 2 == 0 { x.tmdb = i + 1; return x }
            (x.title, x.poster) = ("片\(i)", i % 5 == 0)
            if i % 4 == 1 { x.year = 1990 + i % 30 }
            return x
        }
        let mixed = [ExternalPoolList.Item(key: "007", tmdb: 1), .init(key: "a-b-C", title: "片\u{0}名\n", year: 2020, poster: true), .init(key: "9007199254740991", tmdb: 9_007_199_254_740_991)]
        for (n, x) in [("Jellyfin 的编号", hex), ("混着的", mixed), ("空的", [])] {
            let a = ExternalPoolList(x)
            same(a.items.count, x.count, n + "：一条不少"); same(ExternalPoolList(text: a.text), a, n + "：读得回来")
        }
        same(ExternalPoolList(mixed).items[1].title, "片名", "片名里的控制字符去掉")
        same(ExternalPoolList([.init(key: "1", title: String(repeating: "片", count: 400))]).items[0].title?.utf8.count, 600, "太长的片名截在一个字的边上")
        let big = ExternalPoolList((0..<300).map { .init(key: String(1_400_000 - $0 * 3), tmdb: 300_000 + $0 * 977 % 90_000) })
        T.ok(big.text.utf8.count < 2_000, "三百部两千个字以内", big.text.utf8.count)
        // 不合写法的那几条不要，别的照留
        same(ExternalPoolList([.init(key: "../x", tmdb: 1), .init(key: "5", tmdb: 2), .init(key: "5", tmdb: 3), .init(key: "6"), .init(key: "7", tmdb: 0, title: " ")]).items.map(\.key), ["5"], "怪的、重的、什么都没有的不交")
        same(ExternalPoolList((0..<400).map { .init(key: "\($0)", tmdb: 1) }).items.count, 300, "最多三百部")
        // 别人交的、坏掉的：不崩，整个不要
        let good = l.data
        var bad: [Data] = (0..<good.count).map { Data(good.prefix($0)) }
        // 多一个字节、别的版本、数字没完没了、编号重了、编号是负的、片名不是 UTF-8、没有编号却说是认出来的、片名是空的
        let broken: [[UInt8]] = [[UInt8](good) + [0], [2] + [UInt8](good.dropFirst()), [1] + [UInt8](repeating: 0xff, count: 10) + [1],
            [1, 2, 0, 2, 0, 0, 1, 1, 0], [1, 1, 0, 1, 0, 1, 0], [1, 1, 0, 2, 0, 0, 0, 0, 0, 1, 0xff], [1, 1, 0, 2, 0, 0, 1, 0, 0, 1, 65], [1, 1, 0, 2, 0, 0, 0, 0, 0, 0]]
        bad += broken.map { Data($0) }
        same(bad.filter { ExternalPoolList(data: $0) != nil }.count, 0, "坏掉的一份都不收")
        same(ExternalPoolList(data: Data([1, 1, 0, 2, 0, 0, 0, 0, 0, 1, 65]))?.items, [.init(key: "1", title: "A")], "差一点点的好的那份收")
        var seed: UInt64 = 7
        for _ in 0..<5_000 {
            var d = [UInt8](good)
            for _ in 0..<3 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; d[Int(seed >> 33) % d.count] = UInt8(truncatingIfNeeded: seed >> 17) }
            _ = ExternalPoolList(data: Data(d))
        }
        same(ExternalPoolList(text: "不是 base64"), nil, "看不懂的字")

        for a in ["emby.example.com", "https://emby.example.com", "https://emby.example.com:8443/emby", "emby.example.com:8096", " Emby.Example.COM/web/index.html ", "emby.example.com.", "https://影视.例子.中国"] { T.ok(ExternalPool.isPublic(a), "外面的域名：" + a) }
        for a in ["", "http://emby.example.com", "192.168.1.2", "https://8.8.8.8:8920", "[2001:db8::1]:8096", "nas", "localhost", "nas.local", "https://nas.lan", "box.ts.net", "a.home.arpa", "watch.cuven.us", "smb://nas.example.com", "https://1.2.3"] {
            same(ExternalPool.isPublic(a), false, "不算：" + a)
        }
        same(["https://a.example.com/emby", "http://a.example.com", "https://10.0.0.2", "https://a.local"].map { ExternalPool.isOutside($0, nil) }, [true, false, false, false], "收不收这个地址")
        same(ExternalPool.isOutside("https://a.example.com", "ab"), false, "自签证书的云端验不了")
    }

    // MARK: 走一遍

    static func run(_ e: [String: String], _ model: AppModel) async {
        env = e
        list()
        (pool.calm, pool.pause, pool.patience) = (0.5, 0.02, 3)
        pool.accepts = { _, _ in true }
        ExternalCloud.shared.send = { user, method, path, body in
            var r = URLRequest(url: URL(string: env["CLOUD"]! + path)!, timeoutInterval: 20)
            (r.httpMethod, r.httpBody) = (method, body)
            r.setValue(user, forHTTPHeaderField: "x-user")
            // Linux 的 URLSession：已经取消了的再去发会崩
            guard !Task.isCancelled else { return (0, Data()) }
            guard let (d, res) = try? await URLSession.shared.data(for: r) else { return (0, Data()) }
            return ((res as? HTTPURLResponse)?.statusCode ?? 0, d)
        }
        func sign(_ user: String) { store.signedIn(user); ExternalCloud.shared.begin(user, model) }
        /// 换一台设备：存在本机的都没有了
        func anew(_ user: String) async {
            ExternalCloud.shared.signedOut(); store.signedOut()
            await rest(0.05)
            DiskCache.clear()
            for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven.external") && d != "cuven.external.device" { UserDefaults.standard.removeObject(forKey: d) }
            Keychain.delete(account: "external-cloud-\(user)")
            sign(user)
            await store.waitReady()
        }
        func found(_ which: String) async -> ExternalConnect.Found { try! await ExternalConnect.find(.emby, address: env[which]!, device: ExternalStore.device) }
        func login(_ which: String) async -> ExternalConnect.Draft { try! await store.signIn(await found(which), username: "xiaoming", password: "hunter2", editing: nil)! }
        func synced(_ id: String) async { _ = await T.wait(20) { store.status[id] != .syncing } }
        func feed(_ id: String, _ r: ExternalRoot, _ size: Int = 20) -> ServerFeed { ServerFeed(.library(server: id, root: r, sort: .added), size: size) }
        func names(_ l: [HomeEntry]) -> [String] {
            l.map { e in switch e { case .movie(let v): return model.meta(v)?.title ?? v.name; case .series(let s): return model.seriesMetas[s.path]?.title ?? s.title ?? "" } }
        }
        func art(_ e: HomeEntry) -> (url: URL?, logo: URL?, bare: Bool) { switch e { case .movie(let v): return model.posterArt(v); case .series(let s): return model.seriesPosterArt(s) } }
        func paths(_ l: [HomeEntry]) -> [String] { l.map { e in switch e { case .movie(let v): return v.path; case .series(let s): return s.path } } }
        func film(_ id: String, _ key: Int) -> String { ExternalPath.file(id, String(key)) }
        func films(_ r: Range<Int>, on id: String) -> [String] { r.map { film(id, 5000 + $0 * 7) } }
        func root(_ l: [ExternalRoot], _ n: String) -> ExternalRoot { l.first { $0.name == n }! }

        // ── 没同意过：一个字都不说 ──
        await anew("a"); await set()
        same([await pool.has(await found("EMBY2")), await pool.pull(await login("EMBY2")) != nil], [false, false], "没同意过：没有快速添加")
        var d = await login("EMBY2")
        let id = d.server.id
        store.add(d.server, secret: d.secret); await synced(id)
        var roots = try! await store.libraries(id)
        same(roots.count, 8, "八个库")
        var f = feed(id, root(roots, "电影"))
        await f.more()
        same(paths(f.entries), films(0..<20, on: id), "头一排")
        await rest(1)
        same(await set().cloud, [], "没同意过：一个请求都没发给云端")
        same(pages.row(id, root(roots, "电影"))?.count, 20, "这台设备上照样存着")

        // ── 只在以前那一版说明上同意过：别的照旧，影片列表的事一句都不说 ──
        _ = ExternalCloud.shared.merge(try! CloudData.encoder.encode(ExternalDoc(consent: CloudClock.now)))
        T.ok(await until(10) { ExternalCloud.shared.holds(id) }, "服务器照样交给保管处")
        f = feed(id, root(roots, "剧集")); await f.more()
        await ExternalCloud.shared.flush(); await rest(1)
        same([ExternalCloud.shared.agreed, ExternalCloud.shared.pools, await pool.has(await found("EMBY2")), await pool.pull(await login("EMBY2")) != nil], [true, false, false, false], "同意着，没有快速添加")
        same(await set().cloud.filter { $0.contains("/v1/pool") }, [], "影片列表：一个请求都没有")

        // ── 同意了：翻到过的交上去，没翻到过的各取一页；自己拍的、收藏、合集、看过没有都不交 ──
        await ExternalCloud.shared.agree()
        f = feed(id, root(roots, "电影"), 60)
        while !f.done, f.failed == nil { await f.more() }
        same(paths(f.entries), films(0..<90, on: id), "整个库翻到底")
        for n in ["剧集", "家里的录像", "演唱会", "合集"] { await feed(id, root(roots, n)).more() }
        await feed(id, .favorites).more()
        T.ok(await until(15) { await inside("E2").count == 5 }, "交上去了", await inside("E2").keys.sorted())
        await rest(0.8)
        var seen = await set()
        let up = await inside("E2")
        same(up.keys.sorted(), ["100", "200", "600", "700", "800"], "交上去的只有放电影、剧集的库")
        same(up["100"], Lib(end: true, items: (0..<90).map { "影 \(5000 + $0 * 7) \(10000 + $0)" }), "有编号的只有编号，翻到底了")
        same(up["200"]?.items, ["剧 61 101~", "剧 62 0 没人认得的剧 2020 1", "剧 63 777"], "认出来的记编号；认不出来的才带片名、年份")
        same(up["600"].map { [$0.items.count, $0.end ? 1 : 0] }, [60, 0], "没翻到过的只取了头一页")
        same(up["700"]?.items, ["影 81 40001", "剧 82 40002"], "混着的库")
        let forbidden = ["127.0.0.1", "http", "tok-secret", "xiaoming", "hunter2", "user-7", "宝宝一岁", "某某演唱会", "家里的录像", "电影", "某系列", "Played", "4242", "favorite", "/mnt", "secret", ".mkv", "影片", "8.1", "Action", "p5000", "Primary"]
        same(forbidden.filter { seen.bodies.contains($0) }, [], "交上去的原文里没有地址、令牌、账户、路径、图、看过没有，也没有自己拍的")
        same(seen.calls.filter { $0.hasPrefix("600") || $0.hasPrefix("700") || $0.hasPrefix("800") }.sorted(), ["600 0+60", "700 0+60", "800 0+60"], "为云端多问的只有这三页")
        T.ok(seen.cloud.filter { $0.contains("PUT /v1/pool") }.count <= 3 && seen.cloud.filter { $0.contains("GET /v1/pool") }.count == 1, "攒在一起交", seen.cloud)
        // 再翻一遍、再等一会儿：没有变的不再交
        for n in ["电影", "剧集", "纪录片"] { await feed(id, root(roots, n)).more() }
        await rest(1.2)
        same(await set().cloud.filter { $0.contains("PUT") }, [], "没有变的只交一次")
        // 退到后台：不等那二十秒
        await add("lib=100&id=9999&name=新来的&tmdb=20001")
        pool.calm = 30
        await feed(id, root(roots, "电影")).more()
        await ExternalCloud.shared.flush()
        pool.calm = 0.5
        let after = await inside("E2")["100"]?.items ?? []
        same([after.count, after.first == "影 9999 20001" ? 1 : 0], [91, 1], "退到后台时马上交；接在原来那些前面")
        await set()

        // ── 存着的先画，服务器回话了再对 ──
        await set("hold=1")
        same(await store.shelved(id)?.map(\.name), roots.map(\.name), "上次有哪几个库")
        f = feed(id, root(roots, "电影"), 60)
        var ask = Task { await f.more() }
        T.ok(await T.wait(5) { !f.isEmpty }, "服务器还没回话就有了")
        same([f.entries.count, f.loading ? 1 : 0, f.isOld ? 1 : 0], [91, 1, 1], "上次翻到过的都在")
        let changed = Flag()
        withObservationTracking { _ = f.entries } onChange: { changed.on = true }
        T.ok(await until(5) { await set().calls.contains("100 0+60") }, "同时去问着")
        await set("hold="); await ask.value
        same([changed.on, f.isOld], [false, false], "一样的不动")
        same(f.entries.count, 91, "后面的也还在")
        // 变了：来了新的、拿掉了旧的
        await add("lib=100&id=9998&name=更新的&tmdb=20002&gone=5007")
        await set("hold=1")
        f = feed(id, root(roots, "电影")); ask = Task { await f.more() }
        T.ok(await T.wait(5) { !f.isEmpty }, "先是上次的")
        same(Array(paths(f.entries).prefix(3)), [9999, 5000, 5007].map { film(id, $0) }, "上次的样子")
        await set("hold="); await ask.value
        same(Array(paths(f.entries).prefix(4)), [9998, 9999, 5000, 5014].map { film(id, $0) }, "换成服务器现在的")
        same(f.entries.count, 20, "一排还是二十部")
        same(pages.row(id, root(roots, "电影"))?.count, 91, "存着的接上了：多一部、少一部")
        // 连不上：存着的照旧，不说
        await set("down=1")
        f = feed(id, root(roots, "电影"), 60)
        await f.more()
        T.ok(f.entries.count == 91 && f.failed == nil && f.done, "连不上：用着上次的，不说", (f.entries.count, f.failed as Any))
        let none = feed(id, ExternalRoot(id: "404", name: "没看过的", type: "movies"))
        await none.more()
        T.ok(none.isEmpty && none.failed != nil, "什么都没有的才说")
        await set("down=")
        await f.more()
        T.ok(!f.isOld && f.failed == nil && f.entries.count == 91, "又连上了：再翻到时对一遍")
        // 换一条线路：图照样有
        let other = env["EMBY2"]!.replacingOccurrences(of: "127.0.0.1", with: "localhost") + "/emby"
        store.add(line: ExternalLine(base: other), to: id); store.use(line: other, on: id); await synced(id)
        await set("hold=1")
        f = feed(id, root(roots, "剧集")); ask = Task { await f.more() }
        T.ok(await T.wait(5) { f.entries.count == 3 }, "剧集也是先画的")
        let old = pages.row(id, root(roots, "剧集")).map { store.kept($0, on: id).titles } ?? []
        same(old.compactMap { $0.images?.poster }.filter { $0.hasPrefix(other + "/Items/") && $0.contains("tag=p") }.count, 3, "换了线路，图的地址跟着换")
        T.ok(old.allSatisfy { $0.movie?.state == nil && $0.show?.state == nil }, "没有看过没有")
        await set("hold="); await ask.value
        // 藏起来的、没挑的
        await set("no=800")
        roots = try! await store.libraries(id)
        T.ok(!roots.contains { $0.name == "藏着的" } && pages.row(id, ExternalRoot(id: "800", name: "藏着的", type: "movies")) == nil, "藏起来的库：那一排不留")
        var s = store.server(id)!
        s.roots = [root(roots, "电影"), root(roots, "剧集")]
        store.update(s); await synced(id)
        same(await store.shelved(id)?.map(\.name), ["电影", "剧集"], "只收两个的：别的不画")
        s.roots = []; store.update(s); await synced(id)
        await set("no=")

        // ── 第二个人，另一台设备：不等服务器就有 ──
        await rest(1); await anew("b"); await ExternalCloud.shared.agree()
        T.ok(await pool.has(await found("EMBY2")), "云端有这台")
        same(await pool.has(await found("EMBY3")), false, "没人接入过的那台没有")
        d = await login("EMBY2")
        await set("hold=1")
        let got = await pool.pull(d) ?? []
        same(got.map(\.name), ["电影", "剧集", "纪录片", "杂的", "藏着的"], "拉来了：有哪几个库")
        // 片名不等它：「已添加」停的那一下（0.9 秒）里回来
        await rest(0.9)
        seen = await set()
        same(seen.calls, [], "没有问服务器")
        T.ok(!seen.asked.contains { !$0.contains(":") || $0.contains("logo") } && (1...160).contains(seen.asked.count), "只按编号问了头几排的片名", seen.asked.count)
        guard got.count == 5 else { return }
        store.add(d.server, secret: d.secret)
        same(await store.shelved(id)?.map(\.name), got.map(\.name), "收进来以后还在")
        f = feed(id, root(got, "电影")); ask = Task { await f.more() }
        T.ok(await T.wait(5) { f.entries.count == 20 }, "一排马上就有", f.entries.count)
        T.ok(f.loading, "服务器还没回话")
        same(Array(names(f.entries).prefix(3)), ["TMDB 20002", "TMDB 20001", "TMDB 10000"], "片名按编号问来的")
        for e in f.entries.prefix(3) { store.showing(e) }
        T.ok(await T.wait(8) { f.entries.prefix(3).allSatisfy { art($0).logo?.lastPathComponent.hasPrefix("l") == true } }, "字标也有了", f.entries.prefix(3).map { "\(art($0))" })
        let g = feed(id, root(got, "剧集")), ask2 = Task { await g.more() }
        T.ok(await T.wait(5) { g.entries.count == 3 }, "剧集也是")
        same(names(g.entries), ["TMDB 101", "没人认得的剧", "TMDB 777"], "靠片名认出来的先写 TMDB 的片名；认不出来的带着自己的")
        T.ok(art(g.entries[1]).url?.path.hasSuffix("/Items/62/Images/Primary") == true, "没编号的用服务器上的那张", art(g.entries[1]).url as Any)
        same(g.entries.filter { if case .series(let s) = $0 { return ExternalShelf.known(model.tmdbID(s)) == 101 }; return false }.count, 0, "靠片名认出来的不当成它的编号")
        await set("hold="); await ask.value; await ask2.value
        same(names(g.entries), ["剧一", "没人认得的剧", "TMDB 777"], "服务器自己的到了：换成它的片名")
        same(store.book.id(.tv, "剧一", 2026), 101, "是哪一部也记下了")
        await synced(id); await rest(1.2)
        seen = await set()
        T.ok(!seen.asked.contains { $0.hasPrefix("剧一") }, "不用再拿片名认一次", seen.asked)
        same(seen.cloud.filter { $0.contains("PUT /v1/pool") }, [], "和云端一样：不交")
        // 整页：存着的都在，翻到底接着问服务器
        f = feed(id, root(got, "电影"), 60)
        while !f.done, f.failed == nil { await f.more() }
        same([f.entries.count, Set(paths(f.entries)).count], [91, 91], "整页翻到底，不重不漏")
        roots = try! await store.libraries(id)

        // ── 云端说没记着同意（别处的老版本 App 把它改回了第 1 版）：再说一次就好 ──
        _ = await control("told?version=1", [String: Int].self); await set()
        T.ok(await pool.has(await found("EMBY2")), "再告诉它一次，照样有")
        same(await set().cloud.filter { $0.hasSuffix("/find") || $0.hasSuffix("PUT /v1/servers") }, ["b POST /v1/pool/find", "b PUT /v1/servers", "b POST /v1/pool/find"], "只多说一次")

        // ── 云端出什么岔子都不碍事 ──
        for (m, how) in ["404", "503", "422", "429", "400", "403", "junk", "none"].enumerated() {
            pool.stop(); UserDefaults.standard.removeObject(forKey: "cuven.external.pool.b")
            await set("pool=\(how)")
            let t0 = Date()
            same([await pool.has(await found("EMBY2")), await pool.pull(await login("EMBY2")) != nil], [false, false], how + "：当没有")
            T.ok(Date().timeIntervalSince(t0) < 8, how + "：不耽误")
            await set()
            for n in 1...3 {
                await add("lib=100&id=\(70000 + m * 10 + n)&name=又来的&tmdb=\(60000 + m * 10 + n)")
                f = feed(id, root(roots, "电影")); await f.more()
                same([f.entries.count, f.failed == nil ? 0 : 1], [20, 0], how + "：照旧从服务器读")
                await rest(0.8)
            }
            let tries = await set().cloud.filter { $0.contains("/v1/pool") }.count
            T.ok(how == "none" ? (1...3).contains(tries) : tries == 1, how + "：歇着，不一遍遍去", tries)
        }
        await set("pool="); pool.stop(); UserDefaults.standard.removeObject(forKey: "cuven.external.pool.b")
        // 太慢的也不等
        let send = ExternalCloud.shared.send, there = await found("EMBY2"), draft = await login("EMBY2")
        ExternalCloud.shared.send = { u, m, p, b in if p.contains("pool") { try? await Task.sleep(nanoseconds: 2_000_000_000) }; return await send(u, m, p, b) }
        pool.patience = 0.3
        let t1 = Date()
        same([await pool.has(there), await pool.pull(draft) != nil], [false, false], "太慢：当没有")
        T.ok(Date().timeIntervalSince(t1) < 1.5, "不等它")
        pool.patience = 3; ExternalCloud.shared.send = send

        // ── 只是样子像 Emby 的那种：列表里一个编号都没有 ──
        d = await login("EMBY3")
        let odd = d.server.id
        store.add(d.server, secret: d.secret); await synced(odd)
        let hot = try! await store.libraries(odd)
        f = feed(odd, hot[0]); await f.more()
        T.ok(await until(12) { await inside("E3").count == 2 }, "也交上去了")
        same(await inside("E3")[hot[0].id]?.items, ["影 700 201~", "影 701 202~", "影 702 0 谁也不认得 2022 1"], "靠片名认出来的只记编号，标明是认出来的")
        same(await inside("E3")[hot[1].id]?.items, ["剧 800 102~", "剧 801 103~", "剧 802 0 没名堂 2024 1"], "没翻到过的那个库也先认一遍再交")
        same(pages.numbers(odd).count, 4, "认出来的跟着存下来")

        // ── 换设备，从保管处恢复：影片列表也跟着来 ──
        let at = CloudClock.now
        await rest(1); await anew("b")
        await set("hold=1")
        _ = ExternalCloud.shared.merge(try! CloudData.encoder.encode(ExternalDoc(consent: at, terms: 2)))
        T.ok(await T.wait(15) { store.servers.count == 2 }, "两台都回来了", store.servers.count)
        T.ok(await T.wait(10) { pages.row(id, root(got, "电影")) != nil && pages.row(odd, hot[0]) != nil }, "影片列表也拉来了")
        same(await set().cloud.filter { $0.contains("open") }.count, 2, "一台一次")
        f = feed(odd, hot[0]); ask = Task { await f.more() }
        T.ok(await T.wait(5) { f.entries.count == 3 }, "一点进去就有")
        await set("hold="); await ask.value
        same(names(f.entries), ["片一", "片二", "谁也不认得"], "服务器自己的到了")
        await synced(odd); await rest(2)
        T.ok(!(await set()).asked.contains { $0.hasPrefix("片一") || $0.hasPrefix("片二") }, "不用再认一次")

        // ── 云端说这台的登录不认了：这台设备自己看一眼 ──
        await set()
        var kept = store.secret(id)
        same(await store.look(id), nil, "令牌还行：没有事"); same(await set().calls, ["/Users/user-7"], "只问一句")
        kept.token = "tok-gone"; ExternalVault.save(kept, "b", id)
        same(await store.look(id), nil, "不认了：用存着的密码悄悄登录好"); same(store.secret(id).token, "tok-secret", "换上了新的")
        kept.password = "changed"; ExternalVault.save(kept, "b", id)
        same(await store.look(id), .signIn, "密码也不对了"); same(store.status[id], .failed(.signIn), "名单里写要重新登录"); same(store.secret(id).stale, true, "不再拿它去试")
        (kept.token, kept.password, store.status[id]) = ("tok-secret", "hunter2", .idle); ExternalVault.save(kept, "b", id)

        await rows()

        // ── 关掉：攒着的不要了；移除服务器：存着的跟着删 ──
        await add("lib=100&id=9900&name=再来的&tmdb=20009")
        await feed(id, root(got, "电影")).more()
        await ExternalCloud.shared.withdraw()
        await set(); await rest(1)
        same(await set().cloud, [], "关掉以后什么都不再说")
        same(await pool.has(there), false, "也不问")
        pages.flush(); await rest(0.2)
        let file = DiskCache.dir.appendingPathComponent("external-pages-\(id).json"), text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        T.ok(text.contains("9900"), "存在盘上")
        same(["127.0.0.1", "localhost", "tok-secret", "Played", "favorite", "4242"].filter { text.contains($0) }, [], "存着的里面没有服务器的地址、看过没有")
        store.remove(id); await rest(0.3)
        same([pages.row(id, root(got, "电影")) == nil, FileManager.default.fileExists(atPath: file.path)], [true, false], "移除了：不留")
        // 换了在那台服务器上的账户：上一个的不算
        await feed(odd, hot[0]).more()
        T.ok(pages.row(odd, hot[0]) != nil, "先有着")
        store.servers[0].userId = "user-8"
        await pages.open(odd)
        T.ok(pages.row(odd, hot[0]) == nil, "换了账户：不算了")
    }

    /// 一页一页怎么接起来
    static func rows() async {
        let id = "ffffffff", r = ExternalRoot(id: "1", name: "库", type: "movies"), now = Date().timeIntervalSince1970
        await pages.open(id, as: "x")
        func page(_ l: [Int], next: Int?) -> ExternalPage { ExternalPage(titles: l.map { .movie(ExternalMovie(key: String($0), title: "片\($0)", year: 2000, tmdb: $0, files: [])) }, next: next) }
        func take(_ l: [Int], at: Int, next: Int?) { pages.take(page(l, next: next), at: at, id, r) }
        func check(_ n: String, own: [Int], rest: [Int] = [], next: Int?) {
            let row = pages.row(id, r)
            same(row?.own.compactMap { Int($0.key) } ?? [], own, n); same(row?.rest.items.compactMap { Int($0.key) } ?? [], rest, n + "：拉来的"); same(row?.next, next, n + "：往下从哪儿取")
        }
        let a = Array(1000..<1060), b = Array(1060..<1120)
        take(b, at: 60, next: 120); same(pages.row(id, r), nil, "没有头一页的不收")
        take(a, at: 0, next: 60); take(b, at: 60, next: 120); check("一页接一页", own: a + b, next: 120)
        take([5000], at: 200, next: 201); check("不挨着的不收", own: a + b, next: 120)
        take([1, 2, 3] + a.prefix(57), at: 0, next: 60); check("来了三部新的", own: [1, 2, 3] + a + b, next: 123)
        take([1, 3] + a.prefix(18), at: 0, next: 20); check("拿掉了一部", own: [1, 3] + a + b, next: 122)
        take([], at: 122, next: nil); check("到底了", own: [1, 3] + a + b, next: nil)
        take([4, 1, 3] + a.prefix(17), at: 0, next: 20); check("到过底的还是到底", own: [4, 1, 3] + a + b, next: nil)
        take([1100] + [4, 1, 3] + a.prefix(16), at: 0, next: 20); check("后面的一部挪到了最前面：别的一部不少", own: [1100, 4, 1, 3] + a + b.filter { $0 != 1100 }, next: nil)
        take([1080, 1015, 1090, 1003, 1070, 1041], at: 0, next: 6); check("一整页都挪过位置：不知道后面是谁，不接", own: [1080, 1015, 1090, 1003, 1070, 1041], next: 6)
        take(Array(1...60), at: 0, next: 60); check("一整页都是新的：后面接不上，不留", own: Array(1...60), next: 60)
        for k in 0..<5 { take(Array((2000 + k * 60)..<(2060 + k * 60)), at: 60 + k * 60, next: 120 + k * 60) }
        same([pages.row(id, r)?.count, pages.row(id, r)?.next], [300, 300], "最多三百部")
        // 从云端拉来的
        let c = Array(3000..<3100)
        for (n, at, left) in [("昨天的", now - 86_400, 80), ("四天前的", now - 4 * 86_400, 0)] {
            pages.drop(id); await pages.open(id, as: "x")
            pages.fill(id, [(r, ExternalPoolList(c.map { .init(key: String($0), tmdb: $0) }), at)])
            check(n, own: [], rest: c, next: 100)
            take([9] + c.prefix(20), at: 0, next: 21)
            check(n + "，自己取了一页", own: [9] + c.prefix(20), rest: left > 0 ? Array(c.dropFirst(20)) : [], next: 21 + left)
        }
        pages.drop(id); await pages.open(id, as: "x")
        pages.fill(id, [(r, ExternalPoolList(c.map { .init(key: String($0), tmdb: $0) }), now)])
        take(Array(c.prefix(60)), at: 0, next: 60); take(Array(3090..<3150), at: 90, next: 150)
        check("接在拉来的后面", own: Array(c.prefix(60)), rest: Array(3060..<3150), next: 150)
        pages.fill(id, [(r, ExternalPoolList([.init(key: "1", tmdb: 1)]), now)])
        same(pages.row(id, r)?.own.count, 60, "自己取过的不拿拉来的换")
        pages.drop(id)
    }

    final class Flag: @unchecked Sendable { var on = false }
}
