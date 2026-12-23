// 连着真的 Emby / Jellyfin 把「观看状态和服务器互通」走一遍：电视上看、手机上拉，手机上看、补到服务器。用的是 App 自己的 AppModel、ExternalStore。
//   MAIN=state OUT=/tmp/cuven-state bash tools/typecheck/check.sh
//   BASE=http://127.0.0.1:18097 KIND=emby VIEWER_USER=… VIEWER_PASS=… OTHER_USER=… OTHER_PASS=… /tmp/cuven-state/app
// 服务器上要有：两个电影库各一份「Long One」（同一个 TMDB 编号），只有一份的「Plain」「Mid」，都是 6000 秒；没有片长的「Strm 1」～「Strm 6」（.strm）；
// 剧「Show」第 1 季 5 集、第 2 季 2 集，「Dup」第 1 季 3 集、每集 360p 和 1080p 两份，每集 2700 秒。LOG：前面垫一层转发时它记请求的文件（一行一个），给了就数请求
import Foundation
import Observation

@MainActor final class T {
    static var pass = 0, fail = 0
    static func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { if c { pass += 1 } else { fail += 1; print("✗", n, x.map { "\($0)".prefix(700) } ?? "") } }
    static func wait(_ s: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while !done() { if Date() > end { return false }; await rest(0.05) }
        return true
    }
    static func rest(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
}

/// 电视上的那个客户端：同一个账号、另一台设备
@MainActor struct TV {
    var c: EmbyClient, u: String, all: [[String: Any]] = []
    init(_ kind: ExternalKind, _ base: String, _ user: String, _ pass: String) async throws {
        let s = ExternalServer(id: "tv", kind: kind, name: "tv", base: base, username: user)
        c = EmbyClient(kind: kind, base: base, transport: ExternalHTTP(server: s, secret: ExternalSecret()), device: ExternalDevice(name: "TV", id: "state-tv-\(user)", version: "1"))
        let r = try await c.signIn(username: user, password: pass)
        c.userId = r.userId; c.token = r.token; u = r.userId
        all = try await get("/Users/\(u)/Items", [("Recursive", "true"), ("IncludeItemTypes", "Movie,Series,Episode"), ("Fields", "Path"), ("Limit", "500")])["Items"] as? [[String: Any]] ?? []
    }
    func get(_ p: String, _ q: [(String, String)] = []) async throws -> [String: Any] { try JSONSerialization.jsonObject(with: try await c.call("GET", p, q)) as? [String: Any] ?? [:] }
    func id(_ part: String, _ type: String) -> String { all.first { ($0["Type"] as? String) == type && (($0["Path"] as? String) ?? "").contains(part) }?["Id"] as? String ?? "?" }
    func state(_ id: String) async throws -> [String: Any] { (try await get("/Users/\(u)/Items", [("Ids", id), ("EnableUserData", "true")])["Items"] as? [[String: Any]])?.first?["UserData"] as? [String: Any] ?? [:] }          // 单问一条的，Jellyfin 12 标完整季以后给的是旧的
    func pos(_ id: String) async throws -> Double { (((try await state(id))["PlaybackPositionTicks"] as? NSNumber)?.doubleValue ?? -1) / 1e7 }
    func played(_ id: String) async throws -> Bool { (try await state(id))["Played"] as? Bool ?? false }
    func watch(_ id: String, to sec: Double) async {
        await T.rest(1.05)          // 服务器的时间比到秒
        let st = ExternalStream(url: URL(string: "http://x/x")!, headers: [:], container: "mkv", size: nil, transcode: nil, subtitles: [], playSession: "tv-\(id)", item: id, source: nil, duration: nil)
        for e in [EmbyClient.PlaybackEvent.started, .progress, .stopped] { await c.report(e, stream: st, position: e == .started ? 0 : sec, paused: false) }
    }
    func reset() async throws { for i in all where ["Movie", "Series"].contains(i["Type"] as? String ?? "") { try await c.call("DELETE", "/Users/\(u)/PlayedItems/\(i["Id"] as! String)") } }
}

@main struct Main {
    @MainActor static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        do { try await go(env) } catch { T.ok(false, "出错", error) }
        print("state:", T.pass, "passed,", T.fail, "failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    @MainActor static func add(_ store: ExternalStore, _ kind: ExternalKind, _ base: String, _ u: String?, _ p: String?) async throws -> ExternalServer {
        let f = try await ExternalConnect.find(kind, address: base, device: ExternalStore.device)
        let d = try await ExternalConnect.signIn(f, username: u ?? "", password: p ?? "", device: ExternalStore.device)
        store.add(d.server, secret: d.secret)
        T.ok(await T.wait(15) { store.status[d.server.id] == .idle }, "连上、取到清单", store.status[d.server.id] as Any)
        return store.server(d.server.id)!
    }

    @MainActor static func go(_ env: [String: String]) async throws {
        let base = env["BASE"]!, kind = ExternalKind(rawValue: env["KIND"] ?? "emby")!, emby = kind == .emby
        let model = AppModel(), store = ExternalStore.shared, play = model.playback
        store.attach(model, user: "t\(Int.random(in: 0..<1 << 40))")
        let tv = try await TV(kind, base, env["VIEWER_USER"]!, env["VIEWER_PASS"]!)
        try await tv.reset()
        let film = tv.id("movA/Long One", "Movie"), plain = tv.id("movA/Plain", "Movie"), mid = tv.id("movA/Mid", "Movie"), show = tv.id("tvA/Show", "Series"), dup = tv.id("tvA/Dup", "Series")
        let eps = (1...5).map { tv.id("Show S01E0\($0)", "Episode") }
        await tv.watch(film, to: 1200)
        await tv.watch(eps[0], to: 2690)
        let s = try await add(store, kind, base, env["VIEWER_USER"], env["VIEWER_PASS"]), sp = ExternalPath.season(s.id, show, 1)
        func path(_ i: String) -> String { ExternalPath.file(s.id, i) }
        func cards() -> [String] { model.continueWatching.map { "\($0.title) \($0.subtitle ?? "") \(Int($0.position))" } }
        func card(_ t: String) -> WatchEntry? { let l = model.continueWatching.filter { $0.title == t }; return l.count == 1 ? l[0] : nil }
        func asked() -> Int { env["LOG"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.split(separator: "\n").count ?? 0 }
        func pull() async { await store.pullState(s) }

        T.ok(await T.wait(15) { model.continueWatching.count == 2 }, "刚加好就拉回来：看到一半的片、剧各一张卡（两个库里各有一份的也只有一张）", cards())
        T.ok(card("Long One").map { Int($0.position) } == 1200, "看到第 20 分钟", cards())
        T.ok(play.lastEpisode(of: sp)?.episode == 2 && play.lastEpisode(of: sp)?.queued == true, "看完第 1 集：排上的是第 2 集", play.lastEpisode(of: sp) as Any)
        T.ok(model.continueWatching.first?.title == "Show", "后看的剧在前", cards())
        await T.rest(1)
        var n = asked()
        await pull()
        if env["LOG"] != nil { T.ok(asked() - n == (emby ? 1 : 2), "没有变化的一轮：Emby 一个请求，Jellyfin 两个", asked() - n) }

        // 详情页：在别处看完的集
        var files = try await store.episodeFiles(sp)
        T.ok(files.count == 5 && files[0].state?.played == true && play.mark(files[0], of: sp)?.fraction == 1, "分集带着服务器上的已看", files.map(\.state))
        T.ok(play.latest(files, of: sp).map { files[$0.index].ep } == 2, "接着第 2 集")
        await tv.watch(eps[1], to: 900)
        await pull()
        files = try await store.episodeFiles(sp)
        T.ok(files[1].state?.position == 900 && card("Show").map { Int($0.position) } == 900, "这部剧变了：分集重新取", files[1].state as Any)

        await tv.watch(film, to: 3000)
        await pull()
        T.ok(model.continueWatching.first?.title == "Long One" && Int(card("Long One")?.position ?? 0) == 3000, "电视上接着看：跟过来，排到最前", cards())

        // 本机没有网时看的
        guard let mine = card("Long One") else { return }
        let item = String(ExternalPath.split(mine.path)!.rest.prefix { $0 != "~" })
        func here(_ p: String, _ pos: Double, _ at: Date = Date(), title: String = "") { play.update(WatchEntry(path: p, name: "", title: title, subtitle: nil, artwork: nil, position: pos, duration: 6000, updated: at)) }
        await T.rest(1.1)
        store.owe(mine.path, item: item, position: 4000, length: 6000, began: Date().addingTimeInterval(ExternalLate.same + 2))
        here(mine.path, 4000, title: "Long One")
        await pull()
        var there = try await tv.pos(film)
        T.ok(there == 4000 && Int(play.entry(mine.path)?.position ?? 0) == 4000, "本机更新的：补上去了，没被旧位置盖掉", (there, play.entry(mine.path)?.position as Any))
        await tv.watch(film, to: 4400)
        store.owe(mine.path, item: item, position: 500, length: 6000, began: Date().addingTimeInterval(-5000))
        here(mine.path, 500, Date().addingTimeInterval(-4000), title: "Long One")
        await pull()
        there = try await tv.pos(film)
        T.ok(there == 4400 && Int(play.entry(mine.path)?.position ?? 0) == 4400, "很早以前的那一条：不补，本机跟着服务器", (there, play.entry(mine.path)?.position as Any))
        await tv.watch(film, to: 5900)
        await pull()
        T.ok(!model.continueWatching.contains { $0.title == "Long One" }, "在别处看完：不再列", cards())

        // 没有片长的
        let bare = tv.id("movA/Strm 1", "Movie")
        if bare != "?" {
            store.owe(path(bare), item: bare, position: 700, length: nil, began: Date())
            await pull()
            let seen = try await tv.played(bare)
            there = try await tv.pos(bare)
            T.ok(!seen && (there == 700 || kind == .jellyfin && there == 0), "没有片长的补上去：没有变成已看", try await tv.state(bare))
            try await tv.c.call("DELETE", "/Users/\(tv.u)/PlayedItems/\(bare)")
            store.owe(path(bare), item: bare, position: 5900, length: 6000, began: Date())
            await pull()
            T.ok(try await tv.played(bare), "没有片长的、本机看完了：标成已看", try await tv.state(bare))
            try await tv.c.call("DELETE", "/Users/\(tv.u)/PlayedItems/\(bare)")
            await pull()
        }

        // 在别处拿掉、在这里拿掉
        await tv.watch(plain, to: 3000)
        await pull()
        T.ok(card("Plain") != nil, "又看了一部：列出来", cards())
        if emby {
            try await tv.c.hide(plain)
            await pull()
            T.ok(card("Plain") == nil && play.resumePosition(path(plain)) == 3000, "在别处拿掉：不列，位置还在", cards())
            await tv.watch(plain, to: 3000)
            await pull()
            T.ok(card("Plain") != nil, "拿掉以后又放过（位置没变）：回来", cards())
        }
        if let e = card("Plain") { model.removeFromContinue(e) }
        T.ok(card("Plain") == nil && play.resumePosition(path(plain)) == 3000, "在这里移除：不列，位置还在", cards())
        await T.rest(0.8)
        there = try await tv.pos(plain)
        let left = try await tv.c.resuming(in: nil, limit: 30).list
        if emby { T.ok(left.allSatisfy { $0.item != plain } && there == 3000, "服务器上也拿掉了，位置没动") }
        await pull()
        T.ok(card("Plain") == nil, "再拉也不回来", cards())
        await tv.watch(plain, to: 3100)
        await pull()
        T.ok(Int(card("Plain")?.position ?? 0) == 3100, "后来又在别处看：回来", cards())
        // 本机看到 92% 关掉的：服务器过了 90% 就算看完
        await tv.watch(plain, to: 5520)
        here(path(plain), 5520, title: "Plain")
        await pull()
        T.ok(card("Plain") == nil, "看到 92% 的：跟着服务器算看完", cards())

        // 一季看完接下一季
        for e in eps.dropFirst() { await tv.watch(e, to: 2690) }
        await pull()
        T.ok(card("Show")?.seriesPath == ExternalPath.season(s.id, show, 2) && card("Show")?.episode == 1, "接到下一季第 1 集，一部剧一张卡", model.continueWatching.map { ($0.seriesPath, $0.episode) })

        // 标为已看 / 未看、收藏
        store.mark(path(eps[2]), series: sp, watched: false)
        await T.rest(1.5)
        T.ok(try await tv.played(eps[2]) == false, "标为未看")
        store.mark(sp, watched: true)
        await T.rest(1.5)
        T.ok(try await tv.played(eps[2]), "整季标为已看")
        files = try await store.episodeFiles(sp)
        T.ok(files.allSatisfy { $0.state?.played == true }, "分集跟着变", files.map(\.state))
        store.favorite(path(mid), true)
        await T.rest(0.5)
        var like = try await tv.state(mid)["IsFavorite"] as? Bool ?? false
        T.ok(like && store.isFavorite(path(mid)) == true, "收藏")
        store.favorite(path(mid), false)
        await T.rest(0.5)
        like = try await tv.state(mid)["IsFavorite"] as? Bool ?? false
        T.ok(!like && store.isFavorite(path(mid)) == false, "取消收藏")

        // 一集有两个版本
        let dp = ExternalPath.season(s.id, dup, 1), two = try await store.episodeFiles(dp)
        T.ok(two.count == 3, "两个版本并成一集", two.map(\.path))
        if two.count == 3 {
            play.absorb([WatchEntry(path: two[1].path, name: "", title: "Dup", subtitle: "第 2 集", artwork: nil, position: 500, duration: 2700, updated: Date(), seriesPath: dp, episode: 2)], dropping: [])
            let other = tv.all.first { ($0["Type"] as? String) == "Episode" && (($0["Path"] as? String) ?? "").contains("Dup S01E02") }!["Id"] as! String
            await tv.watch(other, to: 1200)
            await pull()
            let l = play.entries.values.filter { $0.seriesPath == dp && $0.episode == 2 }
            T.ok(l.count == 1 && l[0].path == two[1].path && Int(l[0].position) == 1200, "本机放的那一份、服务器记的条目：并成一条，沿用本机的路径", l.map { ($0.path, $0.position) })
        }

        // 清除
        await tv.watch(mid, to: 300)
        await pull()
        let was = model.continueWatching.count
        model.clearContinue()
        T.ok(was > 1 && model.continueWatching.isEmpty, "清除", was)
        await T.rest(1)
        await pull(); await pull()
        there = try await tv.pos(mid)
        T.ok(model.continueWatching.isEmpty && there == 300, "清掉的不回来，服务器上的位置没动", cards())
        await tv.watch(mid, to: 400)
        await pull()
        T.ok(cards().count == 1 && card("Mid") != nil, "清掉以后又在别处看的：照样出现", cards())

        // 同一台服务器换成另一个用户
        n = play.entries.count
        store.owe(path(mid), item: mid, position: 900, length: 6000, began: Date().addingTimeInterval(100))
        let b = try await add(store, kind, base, env["OTHER_USER"], env["OTHER_PASS"])
        await T.rest(1)
        T.ok(b.id == s.id && b.userId != s.userId && n > 0 && play.entries.isEmpty, "换了用户：前一个人的进度不留", play.entries.count)
        let them = try await TV(kind, base, env["OTHER_USER"]!, env["OTHER_PASS"]!)
        T.ok(try await them.pos(mid) == 0, "没补的不会补到另一个人名下", try await them.pos(mid))
        try await tv.reset()
    }
}
