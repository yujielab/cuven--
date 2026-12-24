// 自己的服务器会自己说话（ExternalLive）、一处看完别处也标上、打不开时找另一份（ExternalTwin）：App 自己的 ExternalStore 连着真的 Emby / Jellyfin 走一遍。
//   MAIN=live OUT=/tmp/cuven-live bash tools/typecheck/check.sh
//   再由 tests/live.mjs 带着跑：它当场建两个临时用户、在前面垫一层能关掉的转发，跑完删掉
import Foundation
import Observation

@MainActor final class T {
    static var pass = 0, fail = 0
    static func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { if c { pass += 1 } else { fail += 1; print("✗", n, x.map { "\($0)".prefix(700) } ?? "") } }
    static func wait(_ s: Double, _ done: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while !(await done()) { if Date() > end { return false }; await rest(0.05) }
        return true
    }
    static func rest(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
}

/// 电视上的那个客户端：同一个账号、另一台设备
@MainActor struct TV {
    var c: EmbyClient, u: String
    init(_ kind: ExternalKind, _ base: String, _ user: String, _ pass: String) async throws {
        let s = ExternalServer(id: "tv", kind: kind, name: "tv", base: base, username: user)
        c = EmbyClient(kind: kind, base: base, transport: ExternalHTTP(server: s, secret: ExternalSecret()), device: ExternalDevice(name: "TV", id: "live-tv-\(user)", version: "1"))
        let r = try await c.signIn(username: user, password: pass)
        c.userId = r.userId; c.token = r.token; u = r.userId
    }
    /// 电影、剧按编号（没认出编号的按名字），集按剧、季、集
    func find(_ tmdb: String, _ type: String, _ name: String) async throws -> String {
        let l = try await items([("IncludeItemTypes", type), ("Fields", "ProviderIds")])
        return (l.first { ($0["ProviderIds"] as? [String: Any])?.contains { $0.key.lowercased() == "tmdb" && "\($0.value)" == tmdb } == true } ?? l.first { ($0["Name"] as? String)?.hasPrefix(name) == true })?["Id"] as? String ?? "?"
    }
    func episode(_ show: String, _ s: Int, _ e: Int) async throws -> String { try await items([("IncludeItemTypes", "Episode")]).first { $0["SeriesId"] as? String == show && $0["ParentIndexNumber"] as? Int == s && $0["IndexNumber"] as? Int == e }?["Id"] as? String ?? "?" }
    func items(_ q: [(String, String)]) async throws -> [[String: Any]] {
        (try JSONSerialization.jsonObject(with: try await c.call("GET", "/Users/\(u)/Items", [("Recursive", "true"), ("EnableUserData", "true")] + q)) as? [String: Any])?["Items"] as? [[String: Any]] ?? []
    }
    func played(_ id: String) async -> Bool { ((try? await items([("Ids", id)]))?.first?["UserData"] as? [String: Any])?["Played"] as? Bool ?? false }
    func watch(_ id: String, to sec: Double) async {
        let st = ExternalStream(url: URL(string: "http://x/x")!, headers: [:], container: "mkv", size: nil, transcode: nil, subtitles: [], playSession: "tv-\(id)", item: id, source: nil, duration: nil)
        for e in [EmbyClient.PlaybackEvent.started, .progress, .stopped] { await c.report(e, stream: st, position: e == .started ? 0 : sec, paused: false) }
    }
}

@main struct Main {
    @MainActor static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        words()
        ranks()
        do { try await go(env) } catch { T.ok(false, "出错", error) }
        print("live:", T.pass, "passed,", T.fail, "failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    // MARK: 不连网的

    @MainActor static func words() {
        T.ok(ExternalWord(#"{"MessageType":"UserDataChanged","Data":{"UserId":"u","UserDataList":[{"PlaybackPositionTicks":600000000,"PlayCount":1,"IsFavorite":true,"LastPlayedDate":"2026-12-23T20:05:18.8835703Z","Played":false,"ItemId":"25"},{"UnplayedItemCount":2,"Played":false,"ItemId":"33"},{"Played":true}]}}"#)
            == .marks(user: "u", ["25": ExternalState(played: false, position: 60, at: EmbyClient.date("2026-12-23T20:05:18.8835703Z"), favorite: true, unplayed: nil), "33": ExternalState(played: false, position: nil, at: nil, favorite: nil, unplayed: 2)]), "看到哪儿了")
        T.ok(ExternalWord(#"{"MessageType":"LibraryChanged","Data":{"ItemsAdded":["1"],"ItemsUpdated":["2"],"ItemsRemoved":[],"FoldersAddedTo":["9"]}}"#) == .library(["1", "2"], grown: true), "新加的")
        T.ok(ExternalWord(#"{"MessageType":"LibraryChanged","Data":{"ItemsUpdated":["2"]}}"#) == .library(["2"], grown: false), "只改了资料")
        T.ok(ExternalWord(#"{"MessageType":"ForceKeepAlive","Data":60}"#) == .alive(30) && ExternalWord(#"{"MessageType":"ForceKeepAlive","Data":"x"}"#) == .alive(30), "要人说还在")
        T.ok(ExternalWord(#"{"MessageType":"Play","Data":{"Id":"s","ItemIds":[25,26],"StartIndex":1,"StartPositionTicks":600000000,"PlayCommand":"PlayNow","ControllingUserId":"u"}}"#) == .play("26", at: 60, by: "u")
             && ExternalWord(#"{"MessageType":"Play","Data":{"ItemIds":["ab"],"PlayCommand":"PlayNow"}}"#) == .play("ab", at: 0, by: nil) && ExternalWord(#"{"MessageType":"Play","Data":{"ItemIds":["ab"],"PlayCommand":"PlayLast"}}"#) == nil
             && ExternalWord(#"{"MessageType":"Play","Data":{"ItemIds":[],"PlayCommand":"PlayNow"}}"#) == nil, "点名放片")
        T.ok(ExternalWord(#"{"MessageType":"Playstate","Data":{"Command":"Seek","SeekPositionTicks":900000000,"ControllingUserId":"u"}}"#) == .order(.seek(90), by: "u")
             && ExternalWord(#"{"MessageType":"Playstate","Data":{"Command":"PlayPause"}}"#) == .order(.toggle, by: nil) && ExternalWord(#"{"MessageType":"Playstate","Data":{"Command":"NextTrack"}}"#) == nil, "暂停、跳")
        T.ok(["", "x", "[]", #"{"MessageType":"Sessions","Data":[]}"#, #"{"MessageType":"UserDataChanged"}"#, #"{"MessageType":"UserDataChanged","Data":3}"#, #"{"MessageType":7}"#].allSatisfy { ExternalWord($0) == nil }, "别的、写坏的不理")
    }

    @MainActor static func ranks() {
        func t(_ n: String, _ s: Double? = nil, on: Bool = true) -> ExternalTwin { ExternalTwin(path: "p" + n, name: n, seconds: s, reachable: on) }
        let me = ExternalTwin(path: "me", name: "A.1080p.BluRay.x264.mkv", seconds: 7200)
        let all = [t("A.2160p.HDR10.mkv", 7200), t("A.720p.mkv", 7190), t("A.1080p.WEB.mkv"), t("A.1080p.Director.mkv", 7900), t("A.1080p.NAS.mkv", 7200, on: false)]
        T.ok(ExternalTwin.ranked(all, like: me).map(\.name) == ["A.1080p.WEB.mkv", "A.720p.mkv", "A.2160p.HDR10.mkv"], "画质一样的、低的在前，再到高的；另一个剪辑、连不上的不要", ExternalTwin.ranked(all, like: me).map(\.name))
        T.ok(ExternalTwin.ranked([t("B.1080p.mkv", 1260)], like: ExternalTwin(path: "me", name: "B.mkv", seconds: 1300)).count == 1, "分钟取整差出来的不算")
        T.ok(([.unreachable, .notFound, .noStream, .server(503)] as [ExternalError]).allSatisfy(ExternalTwin.helps), "这几样换一处放")
        T.ok(([.server(429), .refused, .limited, .forbidden, .signIn, .denied, .blocked, .challenged, .unsupported("av1"), .cancelled, .untrusted("x"), .localNetworkDenied] as [ExternalError]).allSatisfy { !ExternalTwin.helps($0) } && !ExternalTwin.helps(nil), "服务器不让的不换")
    }

    // MARK: 连着真的

    @MainActor static func add(_ store: ExternalStore, _ kind: ExternalKind, _ base: String, _ u: String, _ p: String) async throws -> ExternalServer {
        let d = try await ExternalConnect.signIn(try await ExternalConnect.find(kind, address: base, device: ExternalStore.device), username: u, password: p, device: ExternalStore.device)
        store.add(d.server, secret: d.secret)
        T.ok(await T.wait(15) { store.status[d.server.id] == .idle }, "连上、取到清单", store.status[d.server.id] as Any)
        return store.server(d.server.id)!
    }

    @MainActor static func go(_ env: [String: String]) async throws {
        let model = AppModel(), store = ExternalStore.shared, play = model.playback, live = ExternalLive.shared
        store.attach(model, user: "t\(Int.random(in: 0..<1 << 40))")
        live.patience = (marks: 0.3, library: 0.5, apart: 3)
        let ka = ExternalKind(rawValue: env["KIND_A"]!)!, kb = ExternalKind(rawValue: env["KIND_B"]!)!, tag = env["TAG"]!
        func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { T.ok(c, "\(tag)：\(n)", x) }
        /// 改中间那层转发：down=A 关掉、down= 都开。回来的是上次以后来过什么
        func set(_ q: String) async -> [String] { (try? await URLSession.shared.data(from: URL(string: "\(env["KNOB"]!)/?\(q)")!)).flatMap { try? JSONDecoder().decode([String].self, from: $0.0) } ?? [] }
        let ta = try await TV(ka, env["BASE_A"]!, env["USER"]!, env["PASS"]!), tb = try await TV(kb, env["BASE_B"]!, env["USER"]!, env["PASS"]!)
        // 两轮用的是同一个用户：上一轮标的先去掉
        for t in [ta, tb] { for i in [try await t.find("949", "Movie", "Heat"), try await t.find("95396", "Series", "人生切割术")] { try await t.c.play(i, false, at: 0) } }
        let a = try await add(store, ka, env["BASE_A"]!, env["USER"]!, env["PASS"]!)
        let film = try await ta.find("949", "Movie", "Heat"), show = try await ta.find("95396", "Series", "人生切割术"), e1 = try await ta.episode(show, 1, 1), e2 = try await ta.episode(show, 1, 2)
        func path(_ i: String) -> String { ExternalPath.file(a.id, i) }
        let sp = ExternalPath.season(a.id, show, 1)
        await T.rest(1)

        // ── 听它说话 ──
        ok(!live.isListening(a.id), "没有页面开着：不连")
        _ = await set("")
        live.hold(a.id)
        ok(await T.wait(8) { live.isListening(a.id) }, "页面开着：连上")
        let shook = await set("")
        ok(shook.filter { $0.contains("socket") }.count == 1, "只连一次", shook)
        live.hold(a.id); live.release(a.id)
        ok(live.isListening(a.id), "两页都开着，关一页还听着")
        try await ta.c.favorite(film, true)
        ok(await T.wait(6) { store.isFavorite(path(film)) == true }, "电视上收藏了")
        try await ta.c.play(film, true, at: Date().timeIntervalSince1970)
        ok(await T.wait(6) { store.state(path(film))?.played == true }, "电视上看完了：标成已看", store.state(path(film)) as Any)
        try await ta.c.play(film, false, at: 0)
        ok(await T.wait(6) { store.state(path(film))?.played != true }, "电视上标成未看")
        let long = try await ta.items([("SearchTerm", "Arrival"), ("IncludeItemTypes", "Movie")]).first?["Id"] as? String ?? "?"
        await ta.watch(long, to: 300)
        ok(await T.wait(6) { model.continueWatching.contains { $0.path == path(long) && Int($0.position) == 300 } }, "电视上看到一半：进「继续观看」", model.continueWatching.map { ($0.path, $0.position) })
        try await ta.c.play(long, true, at: Date().timeIntervalSince1970)
        ok(await T.wait(6) { !model.continueWatching.contains { $0.path == path(long) } }, "看完了就不列")
        // 这里看到一半、那台服务器从来不知道的（别的设备上从别处看的，经云端来的）：电视上只是收藏，进度不能没了
        let quiet = try await ta.find("438631", "Movie", "沙丘")
        try await ta.c.play(quiet, false, at: 0); await T.rest(0.8)
        play.absorb([WatchEntry(path: path(quiet), name: "Dune.mkv", title: "沙丘", subtitle: nil, artwork: nil, position: 1200, duration: 9000, updated: Date(timeIntervalSinceNow: -86400))], dropping: [])
        _ = await set("")
        try await ta.c.favorite(quiet, true)
        ok(await T.wait(6) { await set("").contains { $0.hasSuffix("/Items") } }, "收藏了另一部：问了一句"); await T.rest(1)
        ok(play.entry(path(quiet))?.position == 1200, "那台不知道的进度留着", play.entry(path(quiet)) as Any)
        play.absorb([], dropping: [path(quiet)]); try await ta.c.favorite(quiet, false); await T.rest(0.8)
        try await ta.c.play(e1, true, at: Date().timeIntervalSince1970)
        ok(await T.wait(8) { play.lastEpisode(of: sp)?.episode == 2 }, "电视上看完一集：接下来是第 2 集", play.lastEpisode(of: sp) as Any)
        var files = try await store.episodeFiles(sp)
        ok(files.first { $0.ep == 1 }?.state?.played == true, "那一集标成已看")

        // 后台、回来
        live.sleep()
        ok(!live.isListening(a.id), "去了后台：关掉")
        try await ta.c.favorite(film, false)
        await T.rest(1)
        ok(store.isFavorite(path(film)) == true, "后台里不听")
        live.wake()
        ok(await T.wait(8) { live.isListening(a.id) }, "回来接着听")
        // 断了
        _ = await set("down=A")
        ok(await T.wait(8) { !live.isListening(a.id) }, "断了")
        _ = await set("down="); await T.rest(1)
        ok(await set("").filter { $0.contains("socket") }.isEmpty, "断了不自己重连")
        live.wake()
        ok(await T.wait(8) { live.isListening(a.id) }, "下次回到前台再试")
        // 库变了：攒一下只重读一遍，刚读过的隔一阵才再读
        for _ in 0..<3 { live.heard(.library(["x"], grown: true), on: a.id); await T.rest(0.1) }
        _ = await set(""); await T.rest(1.6)
        let once = await set("").filter { $0.hasSuffix("/Views") || $0.contains("Items") }.count
        live.heard(.library(["x"], grown: true), on: a.id); await T.rest(1)
        let soon = await set("").count
        live.heard(.library(["nobody"], grown: false), on: a.id); await T.rest(3)
        let again = await set("").count
        ok(once > 0 && once < 12 && soon == 0 && again > 0, "库变了：只重读一遍，一分钟里不再读", (once, soon, again))
        live.heard(.library(["nobody"], grown: false), on: a.id); await T.rest(3.5)
        ok(await set("").isEmpty, "手上没有的改了资料：不理")
        // 仿的不连
        if let i = store.servers.firstIndex(where: { $0.id == a.id }) {
            live.drop(a.id); store.servers[i].loose = true; store.servers[i].kind = .emby
            live.wake(); await T.rest(0.5)
            ok(!live.isListening(a.id), "只是仿着写的：不连")
            store.servers[i].kind = ka
            store.servers[i].loose = ka == .emby ? false : nil
        }
        live.wake(); _ = await T.wait(8) { live.isListening(a.id) }

        // ── 一处看完，别处也标上 ──
        try await ta.c.play(film, false, at: 0); try await ta.c.play(show, false, at: 0)
        let b = try await add(store, kb, env["BASE_B"]!, env["USER"]!, env["PASS"]!)
        let film2 = try await tb.find("949", "Movie", "Heat"), show2 = try await tb.find("95396", "Series", "人生切割术"), f1 = try await tb.episode(show2, 1, 1), f2 = try await tb.episode(show2, 1, 2), dune = try await tb.find("438631", "Movie", "沙丘")
        func other(_ i: String) -> String { ExternalPath.file(b.id, i) }
        ok(a.id != b.id && film2 != "?" && f2 != "?", "两台服务器", [film2, show2, f1, f2, dune])
        await T.rest(1)
        ok(store.twins(film: path(film)).map(\.path) == [other(film2)], "另一台上的同一部", store.twins(film: path(film)))
        ok(store.twins(season: sp) == [ExternalPath.season(b.id, show2, 1)], "另一台上的同一季", store.twins(season: sp))
        store.seen(path(film))
        ok(await T.wait(6) { await tb.played(film2) }, "电影放完：另一台也标成已看")
        let same = await ta.played(film), rest = await tb.played(dune)
        ok(!same && !rest, "自己那台归它自己报，别的片子不动")
        files = try await store.episodeFiles(sp)
        store.seen(files.first { $0.ep == 1 }?.path ?? "", series: sp, episode: 1)
        ok(await T.wait(8) { await tb.played(f1) }, "一集放完：另一台的同一集")
        ok(await tb.played(f2) == false, "只那一集")
        // 另一台关着：记着，开了再说
        _ = await set("down=B")
        store.mark(files.first { $0.ep == 2 }?.path ?? "", series: sp, watched: true)
        ok(await T.wait(6) { await ta.played(e2) }, "手动标的，自己那台")
        await T.rest(2)
        _ = await set("down=")
        ok(await tb.played(f2) == false, "另一台关着")
        await store.pullState(store.server(b.id)!)
        ok(await T.wait(6) { await tb.played(f2) }, "开了就补上")
        store.mark(files.first { $0.ep == 2 }?.path ?? "", series: sp, watched: false)
        ok(await T.wait(6) { await ta.played(e2) == false }, "标成未看")
        await T.rest(1.5)
        ok(await tb.played(f2), "未看只管自己那台")

        // ── 打不开时找另一份 ──
        let x = await store.twin(of: path(film), name: "Heat.mp4", series: nil, episode: nil, ExternalError.unreachable, tried: [path(film)])
        ok(x?.twin.path == other(film2) && store.hasTwin(path(film), series: nil, ExternalError.unreachable), "电影", x as Any)
        let y = await store.twin(of: path(e1), name: "S01E01.mkv", series: sp, episode: 1, ExternalError.notFound, tried: [path(e1)])
        ok(y?.twin.path == other(f1) && y?.twin.series == ExternalPath.season(b.id, show2, 1) && y?.rest.first?.path == other(f2), "一集，连着后面几集", y as Any)
        store.status[b.id] = .failed(.unreachable)
        ok(!store.hasTwin(path(film), series: nil, ExternalError.unreachable) && !store.hasTwin(path(e1), series: sp, ExternalError.unreachable), "那一处也连不上：没有")
        store.status[b.id] = .idle

        // ── 叫电视放，手机当遥控器 ──
        struct Told: Decodable { var orders: [String]?, item: String?, pos: Double?, paused: Bool?, found: Bool? }
        func box(_ q: String) async -> Told { (try? await URLSession.shared.data(from: URL(string: "\(env["KNOB"]!)/?tv=\(q)")!)).flatMap { try? JSONDecoder().decode(Told.self, from: $0.0) } ?? Told() }
        let screens = ExternalScreens.shared, rc = ExternalRemote(path(film), title: "Heat")!
        ok(!screens.offers(path(film)), "没见过能遥控的：菜单里没有这一项")
        _ = await box("on")
        rc.pace = 0.4
        let eyes = Task { await rc.watch() }
        ok(await T.wait(8) { rc.screens?.first?.name == "Living Room" } && rc.screens?.count == 1, "看得见那台电视，只有它", rc.screens as Any)
        ok(screens.offers(path(film)) && !screens.offers(sp) && !screens.offers(ExternalPath.file(b.id, film2)), "见过以后菜单里有了；一季没有，另一台服务器没有")
        if let s = rc.screens?.first { await rc.start(on: s, at: 5) }
        ok(rc.isStarting && rc.current?.name == "Living Room", "叫了，等它放起来")
        ok(await T.wait(10) { !rc.isStarting && rc.current?.playing?.item == film }, "放起来了", [rc.current as Any, rc.problem as Any])
        var told = await box("now")
        ok(told.item == film && Int(told.pos ?? 0) == 5, "放的就是它，从第 5 秒起", told)
        rc.toggle()
        ok(rc.current?.playing?.isPaused == true, "手机上马上变")
        ok(await T.wait(5) { await box("now").paused == true }, "电视暂停了")
        rc.seek(to: 12)
        ok(await T.wait(5) { Int(await box("now").pos ?? 0) == 12 }, "电视跳过去了")
        await T.rest(3)
        ok(rc.current?.playing?.isPaused == true && Int(rc.position(at: Date())) == 12, "它报上来的对得上", rc.current as Any)
        rc.toggle()
        ok(await T.wait(5) { await box("now").paused == false }, "电视接着放")
        await T.rest(1.2)
        ok(rc.position(at: Date()) > 12.5, "手机上的时间自己往前走", rc.position(at: Date()))
        let left = await rc.stop()
        ok(left > 12 && rc.current == nil, "停下来，记得停在哪儿", left)
        ok(await T.wait(5) { await box("now").item == nil }, "电视停了")
        // 电视那边自己停了的：手机回到挑设备那一步
        if let s = rc.screens?.first { await rc.start(on: s, at: 0) }
        _ = await T.wait(10) { !rc.isStarting }
        try? await store.media(store.server(a.id)!) { c in if let s = try await c.screens().first { try await c.tell(.stop, on: s.id) } }
        ok(await T.wait(8) { rc.current == nil }, "那边停了，这边跟着", rc.current as Any)
        // 遥控着的时候那台服务器移除了、要重新登录了：不再装作还在遥控
        if let s = rc.screens?.first { await rc.start(on: s, at: 0) }
        _ = await T.wait(10) { !rc.isStarting }
        let held = rc.current != nil
        store.status[a.id] = .failed(.signIn)
        ok(await T.wait(5) { rc.current == nil && rc.problem == .notFound } && held, "服务器用不了了：遥控也停", [rc.current as Any, rc.problem as Any])
        store.status[a.id] = .idle
        try? await store.media(store.server(a.id)!) { c in if let s = try await c.screens().first { try await c.tell(.stop, on: s.id) } }
        // 叫了没动静的
        rc.patience = 1
        await rc.start(on: ExternalScreen(id: "nobody", name: "x", app: nil), at: 0)
        ok(await T.wait(8) { rc.current == nil && (rc.isSilent || rc.problem != nil) }, "没有动静：说一声", [rc.isSilent, rc.problem as Any])
        eyes.cancel()

        // ── 反过来：别的设备叫这台放 ──
        let me = PlayerCoordinator.shared
        func order(_ q: String) async -> Told { await box("now&order=" + EmbyClient.escape(q)) }
        ok(await T.wait(8) { live.isListening(a.id) }, "长连接开着")
        await T.rest(0.5)
        told = await order("?ItemIds=\(film)&StartPositionTicks=70000000&PlayCommand=PlayNow")
        ok(told.found == true, "别的设备看得见这一台")
        ok(await T.wait(8) { me.summons.last?.path == path(film) && me.summons.last?.position == 7 }, "叫它放电影，从第 7 秒起", me.summons)
        _ = await order("?ItemIds=\(e2)&StartPositionTicks=0&PlayCommand=PlayNow")
        ok(await T.wait(8) { me.summons.last?.seriesPath == sp && me.summons.last?.episode == 2 && me.summons.last?.position == 0 }, "叫它放一集：是哪一季第几集", me.summons.last as Any)
        _ = await order("?ItemIds=\(film)&PlayCommand=PlayNext")
        for q in ["/Pause", "/Unpause", "/Seek?SeekPositionTicks=90000000", "/Stop"] { _ = await order(q) }
        ok(await T.wait(6) { me.orders == ["pause", "resume", "seek(9.0)", "stop"] } && me.summons.count == 2, "暂停、接着放、跳、停；「排在下一个」的不理", [me.orders, me.summons.count] as [Any])
        // 正一起看着、整屏锁着：不放，看到哪儿了也不能照它说的改
        me.isSummonable = false
        play.absorb([WatchEntry(path: path(quiet), name: "Dune.mkv", title: "沙丘", subtitle: nil, artwork: nil, position: 1200, duration: 9000, updated: Date(timeIntervalSinceNow: -86400))], dropping: [])
        _ = await order("?ItemIds=\(quiet)&StartPositionTicks=0&PlayCommand=PlayNow"); await T.rest(1.5)
        ok(me.summons.count == 2 && play.entry(path(quiet))?.position == 1200, "不听的时候：进度不动", play.entry(path(quiet)) as Any)
        play.absorb([], dropping: [path(quiet)])
        me.isSummonable = true
        told = await box("off")

        // ── 页面开着时重新登录、换账户 ──
        store.add(store.server(a.id)!, secret: store.secret(a.id))
        ok(await T.wait(8) { live.isListening(a.id) }, "页面开着重新登录：接着听")
        let mine = store.user!
        store.signedIn("someone else")
        ok(!live.isListening(a.id), "换了人：关掉")
        store.signedIn(mine)
        ok(await T.wait(8) { live.isListening(a.id) }, "又是自己：页面没动过也接着听")

        // ── 移除 ──
        live.hold(b.id)
        ok(await T.wait(8) { live.isListening(a.id) && live.isListening(b.id) }, "一台一条")
        store.remove(b.id)
        ok(!live.isListening(b.id), "移除了就关掉")
        ok(store.twins(film: path(film)).isEmpty, "那一份也不算了")
        store.signedOut()
        ok(!live.isListening(a.id), "退出登录就关掉")
    }
}
