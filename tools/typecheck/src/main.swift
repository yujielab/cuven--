// 连着真的 Emby / Jellyfin 把「登录 → 取最新的 → 搜 → 点开剧」走一遍。用的是 App 自己的 AppModel、ExternalStore、LibrarySearch：
//   SERVERS="emby|http://127.0.0.1:18097/emby|A" A_USER=viewer A_PASS=… SHOWS="剧名 另一部" NEWEST=1 /tmp/cuven-typecheck/app
// 几台用空格隔开，每台写「种类|地址|环境变量的前缀」。SIZES=1：服务器没写多大的每一份都问一次（详情页的「流量能效」）。
// WEIGH="地址 另一个"：照那样问这几个地址有多大，不连服务器。要查别的事照着加
import Foundation
import Observation

@MainActor final class T {
    static var pass = 0, fail = 0
    static func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { if c { pass += 1 } else { fail += 1; print("✗", n, x.map { "\($0)".prefix(600) } ?? "") } }
    static func wait(_ s: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while !done() { if Date() > end { return false }; try? await Task.sleep(nanoseconds: 50_000_000) }
        return true
    }
    static func search(_ q: String, _ m: AppModel) async -> [HomeEntry] { let s = LibrarySearch(); await s.run(q, m); _ = await wait(8) { !s.busy }; return s.hits }
    static func name(_ e: HomeEntry) -> String { switch e { case .movie(let v): return "电影 " + v.path; case .series(let s): return "剧 " + s.path; default: return "?" } }
}

@main struct Main {
    @MainActor static func main() async {
        let env = ProcessInfo.processInfo.environment
        if env["LOGIN"] != nil { await LoginCheck.run(env) }       // tests/login.mjs
        if env["BROWSE"] != nil { await BrowseCheck.run(env) }     // tests/browse.mjs
        if env["PLEX"] != nil { await PlexCheck.run(env) }         // tests/plex.mjs
        if env["FOLLOW"] != nil { await FollowCheck.run(env) }     // tests/follow.mjs
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        for u in (env["WEIGH"] ?? "").split(separator: " ").compactMap({ URL(string: String($0)) }) {
            let h = ExternalHTTP(base: u.absoluteString, login: nil, trusted: nil)
            do { print(u.path, try await h.weigh(u, ["X-Emby-Token": "t"]).map(String.init) ?? "不知道") } catch { print(u.path, "\(error)") }
        }
        if env["SERVERS"] == nil { exit(0) }
        let model = AppModel(), store = ExternalStore.shared
        store.attach(model, user: "t\(Int.random(in: 0..<1 << 40))")
        for one in (env["SERVERS"] ?? "").split(separator: " ").map(String.init) {
            let p = one.split(separator: "|", omittingEmptySubsequences: false).map(String.init), kind: ExternalKind = p[0] == "emby" ? .emby : .jellyfin
            do {
                let f = try await ExternalConnect.find(kind, address: p[1], device: ExternalStore.device)
                let d = try await ExternalConnect.signIn(f, username: env[p[2] + "_USER"] ?? "", password: env[p[2] + "_PASS"] ?? "", device: ExternalStore.device)
                store.add(d.server, secret: d.secret)
                let s = d.server.id
                T.ok(await T.wait(15) { store.status[s] == .idle }, "\(p[2]) 清单取好了", store.status[s] as Any)
            } catch { T.ok(false, "\(p[2]) 连上", error) }
        }
        print("片库里：", model.series.map(\.path).count, "部剧", model.videos.count, "部电影")
        // 真的 Emby 不能认成仿的（EmbyClient.loose）
        for s in store.servers { T.ok(s.loose != true && (s.kind != .emby || s.loose == false), "认得出是真的 Emby", s.loose as Any) }
        for q in (env["SHOWS"] ?? "丁剧").split(separator: " ").map(String.init) {
            var hits = await T.search(q, model)
            // PICK：不管搜索把哪一个条目放在前面，点服务器上同名的第几个
            if let k = env["PICK"].flatMap({ Int($0) }), let one = store.servers.first {
                let all = ((try? await store.search(TitleText.Query(q), on: one)) ?? []).filter { $0.title == q }.sorted { $0.key < $1.key }
                hits = k < all.count ? await store.host(one.id, [all[k]]) : []
                if hits.isEmpty { continue }
            }
            for h in hits {
                if env["SIZES"] != nil, case .movie(let v) = h, v.isExternal {
                    await store.open(film: v.path)
                    await sizes(q, model.versions(of: v).filter(\.isExternal).map { ($0.path, $0.size) })
                    T.ok(model.versions(of: v).allSatisfy { ($0.size ?? 0) > 4096 }, "\(q) 问到的并进片库了")
                }
                guard case .series(let s) = h else { continue }
                let was = s.isWhole
                var list: [Series] = [], wrong: Error?
                do { list = try await store.seasons(opening: s.path, ExternalWanted(s, model)) } catch { wrong = error }
                var n = -1
                if let one = list.first {
                    let files = try? await store.episodeFiles(one.path)
                    n = files?.count ?? -2
                    if env["SIZES"] != nil { await sizes(q, (files ?? []).map { ($0.path, $0.size) }) }
                }
                print(q, "点", T.name(h), was ? "整部" : "一季", "→", list.map { "\($0.path) \($0.episodes ?? -1) 集" }, "取到", n, wrong.map { "\($0)" } ?? "")
                T.ok(n > 0 || q == "辛剧" && n == -1 && wrong == nil, "\(q) 点开有集")
            }
            T.ok(!hits.isEmpty, "\(q) 搜得到")
        }
        print("run:", T.pass, "passed,", T.fail, "failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    /// 写着多大的不用问；没写的问得到
    @MainActor static func sizes(_ q: String, _ files: [(path: String, size: Int64?)]) async {
        for f in files {
            var n = f.size, how = "写着"
            if (n ?? 0) <= 0 { n = await ExternalStore.shared.weigh(f.path); how = "问来" }
            print("  ", q, f.path, how, n ?? -1)
            T.ok((n ?? 0) > 4096, "\(q) 知道多大", f.path)
        }
    }
}
