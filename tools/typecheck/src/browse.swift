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
        await PoolCheck.run(env, model)
        print("browse: \(T.pass) passed, \(T.fail) failed")
        exit(T.fail == 0 ? 0 : 1)
    }
}
