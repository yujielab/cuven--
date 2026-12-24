// 服务器的页面：榜单那样拼出来的库（列表上有、按编号问却没有）、没写编号的影片的封面和字标。
// App 自己的 ExternalStore 对着假的 Emby 和假的片库服务（tests/browse.mjs）走一遍
import Foundation
import FoundationNetworking

@MainActor enum BrowseCheck {
    static func run(_ env: [String: String]) async {
        let ctl = env["BROWSE"]!, store = ExternalStore.shared, model = AppModel()
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        /// 改两边的样子；回来的是上次以后问过片库服务什么
        func set(_ q: String) async -> [String] {
            let (d, _) = try! await URLSession.shared.data(from: URL(string: "\(ctl)/?\(q)")!)
            return (try? JSONDecoder().decode([String].self, from: d)) ?? []
        }
        func code<X>(_ body: () async throws -> X) async -> String { do { _ = try await body(); return "-" } catch { return ExternalStore.plain(error).code } }
        func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, n, "得到 \(x)，应是 \(y)") }
        ExternalCloud.shared.send = { _, _, _, _ in (404, Data()) }
        store.attach(model, user: "u1")
        guard let found = try? await ExternalConnect.find(.emby, address: env["EMBY"]!, device: ExternalStore.device),
              let draft = try? await store.signIn(found, username: "me", password: "p", editing: nil) else { T.ok(false, "连上"); exit(1) }
        store.add(draft.server, secret: draft.secret)
        let id = draft.server.id
        _ = await T.wait(20) { store.status[id] != .syncing }
        let roots = (try? await store.libraries(id)) ?? []
        same(roots.map(\.name), ["热门剧", "热门电影", "剧集", "电影"], "有哪几个库")
        func row(_ i: Int) async -> [HomeEntry] {
            let f = ServerFeed(.library(server: id, root: roots[i], sort: .added), size: 20)
            await f.more()
            for e in f.entries { store.showing(e) }
            return f.entries
        }
        func art(_ e: HomeEntry) -> (url: URL?, logo: URL?, bare: Bool) {
            switch e { case .movie(let v): return model.posterArt(v); case .series(let s): return model.seriesPosterArt(s) }
        }
        func logos(_ l: [HomeEntry]) -> [String] { l.map { art($0).logo?.lastPathComponent ?? (art($0).bare ? "写片名" : "没有") } }
        func title(_ e: HomeEntry) -> String? {
            switch e { case .movie(let v): return model.meta(v)?.title; case .series(let s): return model.seriesMetas[s.path]?.title }
        }
        func shows(_ l: [HomeEntry]) -> [Series] { l.compactMap { if case .series(let s) = $0 { return s }; return nil } }
        func films(_ l: [HomeEntry]) -> [Video] { l.compactMap { if case .movie(let v) = $0 { return v }; return nil } }

        // ── 没接入 Cuven Max Cloud：片名不发出去，用服务器自己的海报 ──
        _ = await set("")
        var list = await row(0)
        same([list.count, list.filter { art($0).url?.path.contains("/Images/Primary") == true }.count], [4, 4], "榜单里的四部")
        try? await Task.sleep(nanoseconds: 400_000_000)
        same(await set(""), [], "没同意过：一个片名都不发")

        // ── 接入了：按片名认，只补封面和字标。第一回问字标没问成，自己再问 ──
        ExternalCloud.shared.begin("u1", model)
        await ExternalCloud.shared.agree()
        _ = await set("fail=1")
        list = await row(0)
        T.ok(await T.wait(12) { logos(list) == ["l101.png", "写片名", "l103.png", "没有"] }, "字标补上了，没有字标的写片名", logos(list))
        same(list.map { art($0).url?.lastPathComponent ?? "" }, ["c101.jpg", "c102.jpg", "c103.jpg", "Primary"], "没有字的那张海报；认不出的还是服务器自己的")
        same(list.map { title($0) ?? "" }, ["剧一", "剧二", "剧三", "剧四"], "片名还是服务器自己的")
        same(shows(list).filter { model.seriesMetas[$0.path]?.overview != nil }.count, 0, "简介也不拿别处的")
        same(shows(list).filter { ExternalShelf.known(model.tmdbID($0)) != nil }.count, 0, "不当成认出来了")
        let asked = await set("")
        T.ok(asked.contains("剧一 (2026) - S01E01.mkv") && !asked.contains { $0.contains("http") || $0.contains("Items") || $0.contains("v1") }, "发出去的只有片名、年份和编号", asked)
        // 收拾过册子（刷新清单以后都要收拾）再翻到：不用再问，封面和字标直接就有
        store.ask()
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        _ = await set("")
        let again = await row(0)
        same(logos(again), logos(list), "再翻到同一排：直接有字标")
        same(await set(""), [], "一个都不用再问")
        var movies = await row(1)
        T.ok(await T.wait(12) { logos(movies) == ["l201.png", "l202.png", "l303.png"] }, "电影也是；写了编号的照旧", logos(movies))
        same(movies.map { title($0) ?? "" }, ["片一", "片二", "TMDB 303"], "写了编号的照旧用 TMDB 的片名")

        // ── 点开 ──
        func open(_ s: Series) async -> (String, [String]) {
            var got: [Series] = []
            let c = await code { got = try await store.seasons(opening: s.path, ExternalWanted(s, model)) }
            return (c, got.map(\.path))
        }
        let l = shows(list)
        var r = await open(l[0])
        same(r.0, "-", "榜单里的剧一：找到了真的那一部"); same(r.1, [ExternalPath.season(id, "r1", 1)], "停在它的那一季")
        same(await code { let n = try await store.episodeFiles(r.1.first ?? "").count; T.ok(n == 2, "取得到集", n) }, "-", "有集")
        r = await open(l[1])
        same(r.0, ExternalError.notFound.code, "哪个库里都没有的剧二"); same(r.1, [], "没有季")
        r = await open(l[2])
        same(r.0, "-", "剧三：按编号问不到资料，季问得到"); same(r.1, [ExternalPath.season(id, "v3", 1)], "用列表上的那一份")
        // 找的时候服务器正忙：说忙，不说没有；过后再点就再找一次
        _ = await set("search=503")
        r = await open(l[3])
        same(r.0, "http 503", "找的时候服务器说忙")
        _ = await set("search=")
        r = await open(l[3])
        same(r.0, ExternalError.notFound.code, "不忙了再找：真的没有")

        movies = await row(1)
        let v = films(movies)
        await store.open(film: v[0].path)
        same(store.real(of: v[0].path), ExternalPath.file(id, "m1"), "榜单里的片一：真的那一份在别的库里")
        T.ok(model.video(path: ExternalPath.file(id, "m1")) != nil && model.video(path: v[0].path) == nil, "进片库的是真的那一份")
        await store.open(film: v[1].path)
        T.ok(store.real(of: v[1].path) == nil && model.video(path: v[1].path) == nil, "哪个库里都没有的片二：不进片库")
        await store.open(film: v[2].path)
        T.ok(store.real(of: v[2].path) == nil && model.video(path: v[2].path) != nil, "真有的照旧")
        await rows(id, roots, model, set, same)
        await PoolCheck.run(env, model)
        print("browse: \(T.pass) passed, \(T.fail) failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    /// 库以外的那几排、记着的次序、点进去看出品方
    private static func rows(_ id: String, _ roots: [ExternalRoot], _ model: AppModel, _ set: (String) async -> [String], _ same: (String, String, String) -> Void) async {
        let store = ExternalStore.shared, memory = ServerMemory.shared
        func loose(_ on: Bool?) { if let i = store.servers.firstIndex(where: { $0.id == id }) { store.servers[i].loose = on } }
        let was = store.server(id)?.loose
        loose(false)
        defer { loose(was) }
        // ── 怎么排、只看哪些：记在本机，又点一下反过来 ──
        let films = roots[1]
        var c = memory.choice(id, films)
        T.ok(c == ServerMemory.Choice(), "没选过的是平常的")
        c.pick(.runtime); same("\(c.sort) \(c.isAscending)", "runtime false", "长的在前")
        c.pick(.runtime); same("\(c.sort) \(c.isAscending)", "runtime true", "又点一下反过来")
        c.filter.unplayed = true; c.filter.years = [2024]
        memory.keep(c, id, films)
        T.ok(memory.choice(id, films) == c && memory.choice(id, roots[3]) == ServerMemory.Choice(), "一个库一份")
        T.ok(UserDefaults.standard.data(forKey: "cuven.external.choices").map { !String(decoding: $0, as: UTF8.self).contains(store.server(id)!.host) } == true, "存下来了，里面没有地址")
        loose(true)
        let plain = memory.choice(id, films)
        T.ok(plain.sort == .added && plain.filter.years.isEmpty && plain.filter.unplayed, "后来才知道是仿的：不认的不拿去问", plain)
        loose(false)
        memory.keep(ServerMemory.Choice(), id, films)
        T.ok(memory.choice(id, films) == ServerMemory.Choice() && UserDefaults.standard.data(forKey: "cuven.external.choices") == nil, "改回平常的就不记了")

        // ── 哪一排在哪儿 ──
        func order(_ home: [ExternalRoot]?, _ extras: Bool = true, _ n: Int = 9) -> String {
            ServerRow.rows(Array(roots.prefix(n)), home: home, extras: extras).map { if case .library(let r) = $0 { return r.name }; return $0.id }.joined(separator: ",")
        }
        same(order(nil), "playlists,热门剧,热门电影,picks,剧集,电影", "播放列表挨着收藏，推荐在头两个库后面")
        same(order([roots[3], roots[1], roots[0]]), "电影,热门电影,picks,playlists,热门剧", "自己排过的照他的，两样接在第二排后面")
        same(order([roots[3]]) + " " + order(nil, true, 1), "电影,picks,playlists playlists,热门剧,picks", "只有一排的")
        same(order(nil, false), "热门剧,热门电影,剧集,电影", "仿的只有库")

        // ── 推荐：问到了的一天问一次；没有的半小时、没问成的五分钟、看完一部电影以后再问 ──
        var ahead = 0.0
        memory.clock = { Date().timeIntervalSince1970 + ahead }
        defer { memory.clock = { Date().timeIntervalSince1970 } }
        func asked() async -> Int { await set("").filter { $0 == "推荐" }.count }
        _ = await set("picks=503")
        T.ok(await memory.picks(id).isEmpty, "没问成")
        _ = await set("picks=0")
        same("\(await memory.picks(id).count)", "0", "刚没问成的先不问")
        same("\(await asked())", "0", "没去问")
        ahead = 301
        _ = await memory.picks(id)
        ahead = 1200
        _ = await memory.picks(id)
        same("\(await asked())", "1", "五分钟后再问一次；问到没有的，一刻钟后不问")
        ahead = 2200
        _ = await set("picks=")
        _ = await set("")
        async let one = memory.picks(id)
        async let two = memory.picks(id)
        let l = await one, again = await two
        same(l.map { "\($0.name) \($0.titles.count)" }.joined(), "片甲 3", "因为你看过《片甲》")
        T.ok(l == again && l.first?.titles.first?.images?.poster?.hasPrefix("http") == true, "两处一起要的一样，图接上了地址", l)
        _ = await memory.picks(id)
        same("\(await set("").filter { $0 == "推荐" }.count)", "1", "只问了一次")
        T.ok(await store.host(id, l.first?.titles ?? []).count == 3, "换得成卡片")
        store.seen(ExternalPath.file(id, "e1-r1"), series: ExternalPath.season(id, "r1", 1), episode: 1)
        _ = await memory.picks(id)
        same("\(await asked())", "0", "看完一集：不重问")
        store.seen(ExternalPath.file(id, "w3"))
        _ = await set("picks=503")
        T.ok(await memory.picks(id) == l, "看完一部电影：重问；没问成，上次的先摆着")
        _ = await set("picks=")
        store.seen(ExternalPath.file(id, "w3"))
        T.ok(await memory.picks(id) == l, "再看完一部，问到了")
        same("\(await asked())", "1", "又问了一次")
        loose(true); T.ok(await memory.picks(id).isEmpty, "仿的不问"); loose(false)

        // ── 用户在 Emby 上排过的主页 ──
        let home = await memory.arrange(id, roots)
        same(home?.map(\.name).joined(separator: ",") ?? "没有", "周末看,电影,热门剧,热门电影,剧集", "照他的先后和名字，别的库接在后面")
        T.ok(memory.home(id) == home, "记着，下次先画它")
        let week = ServerFeed(.library(server: id, root: home?.first, sort: .added), size: 20)
        await week.more()
        await week.more()
        same("\(week.entries.count) \(week.done)", "2 true", "自己加的那一排")
        // 播放列表
        let sets = ServerFeed(.library(server: id, root: .playlists, sort: .added), size: 20)
        await sets.more()
        same(sets.sets.map(\.root.name).joined(), "片单", "播放列表")

        // ── 往下拉：来了再换，问不到的留着 ──
        for sort in [ExternalSort.added, .name] {
            let f = ServerFeed(.library(server: id, root: roots[3], sort: sort))
            await f.more()
            let had = f.entries.map(\.id)
            _ = await set("new=1")
            await f.renew()
            T.ok(f.entries.count == had.count + 1 && Set(f.entries.map(\.id)).isSuperset(of: had) && f.done == false, "\(sort)：新放进来的那一部出来了", f.entries.map(\.id))
            await f.more()
            T.ok(f.entries.count == had.count + 1, "\(sort)：接着往下翻，不重", f.entries.count)
            _ = await set("list=503")
            await f.renew()
            T.ok(f.entries.count == had.count + 1 && f.failed == nil, "\(sort)：问不到：手上的留着，不说")
            let bare = ServerFeed(.library(server: id, root: roots[3], sort: .rating))
            await bare.renew()
            T.ok(bare.failed != nil, "\(sort)：本来就什么都没有的，说一声")
            _ = await set("list=&new=")
        }

        // ── 继续观看：只有这一台上的 ──
        let film = ExternalPath.file(id, "w3")
        model.playback.update(WatchEntry(path: film, name: "w3.mkv", title: "片三", subtitle: nil, artwork: nil, position: 900, duration: 6000, updated: Date()))
        model.playback.update(WatchEntry(path: "/ram/别的.mkv", name: "别的.mkv", title: "别的", subtitle: nil, artwork: nil, position: 900, duration: 6000, updated: Date()))
        same(store.watching(id).map(\.path).joined(separator: ","), film, "继续观看里只有这台的")

        // ── 导演、出品方 ──
        let m = store.makers(of: film)
        same(m?.studio ?? "没有", "某厂", "出品方")
        T.ok(m?.studioRoute == .serverLibrary(id, ExternalRoot(id: "77", name: "某厂", type: "studio")) && m?.director == .person(CastMember(name: "某导演", place: ExternalPath.file(id, "person/88"))), "点进去看这台服务器上的", m as Any)
        loose(true); T.ok(store.makers(of: film) == nil, "仿的不给点"); loose(false)
        // 随机
        let r = try? await store.surprise(id, roots[3], ExternalFilter())
        T.ok(r?.id == "m:" + ExternalPath.file(id, "m1"), "随机一部", r as Any)
        // 整台的：没挑过库的问一句，挑过的只在那几个里挑
        let had = store.rooms[id]
        store.rooms[id] = []
        _ = await set("")
        T.ok(try! await store.surprise(id) != nil, "整台里随机一部")
        same(await set("").filter { $0.hasPrefix("随机") }.joined(), "随机 Movie,Series ", "电影和剧一起，只问一句")
        store.rooms[id] = [ExternalRoot(id: "x", name: "合集", type: "boxsets"), roots[3]]
        T.ok(try! await store.surprise(id)?.id == "m:" + ExternalPath.file(id, "m1"), "挑过库的")
        same(await set("").filter { $0.hasPrefix("随机") }.joined(), "随机 Movie m", "合集里不挑")
        store.rooms[id] = had
        memory.keep({ var c = ServerMemory.Choice(); c.pick(.name); return c }(), id, films)
        memory.forget(id)
        T.ok(memory.home(id) == nil && memory.choice(id, films) == ServerMemory.Choice(), "移除了服务器：都不留")
    }
}
