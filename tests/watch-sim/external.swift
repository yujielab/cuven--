import Foundation

@MainActor func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }
@MainActor enum Keep { static let model = AppModel() }
@MainActor var srv: FakeServer { FakeServer.shared }
@MainActor var party: WatchParty { WatchParty.shared }
@MainActor var p: AVPlayer { PlayerCoordinator.shared.player! }
@MainActor var failures: [String] = []
@MainActor func check(_ ok: Bool, _ what: String) { print(ok ? "    ✓ \(what)" : "    ✗ \(what)"); if !ok { failures.append(what) } }
@MainActor func near(_ a: Double, _ b: Double, _ tol: Double, _ what: String) { check(abs(a - b) <= tol, "\(what)（\(String(format: "%.1f", a))，该在 \(String(format: "%.1f", b)) ± \(tol)）") }
@MainActor func roomPos() -> Double { srv.expected(srv.now) }
@MainActor var roomPlaying: Bool { srv.state["playing"] as? Bool ?? false }
@MainActor func show(_ what: String) {
    print(String(format: "    ▸ %@：我 %.1f（%@），房间 %.1f（%@）收到 \(srv.commands)", what, p.pos, p.rate != 0 ? "放" : "停", roomPos(), roomPlaying ? "放" : "停"))
}
let film = "ext:srv00001/101", show1 = "ext:srv00001/tv/9/1", show2 = "ext:srv00001/tv/9/2"
func e(_ s: Int, _ n: Int) -> String { "ext:srv00001/s\(s)e\(n)" }
@MainActor var share: ExternalShare { ExternalShare.shared }
@MainActor func ep(_ s: Int, _ n: Int) -> PlayRequest { PlayRequest(path: e(s, n), name: "x.mkv", title: "剧", subtitle: "第 \(n) 集", seriesPath: s == 1 ? show1 : show2, episode: n) }
@MainActor func cut() { TokenBroker.failWith = 0; party.simSocket?.cancel(with: .abnormalClosure, reason: nil) }
@MainActor func back() { TokenBroker.failWith = nil }
/// 被邀请进一个正在放的房间：朋友的服务器，自己没有
@MainActor func guest(series: Bool = false) async {
    srv.media = series ? ["path": e(1, 1), "title": "剧", "kind": "episode", "seriesPath": show1, "subtitle": "第 1 集"] : ["path": film, "title": "电影", "kind": "movie"]
    srv.put("s1", series ? [e(1, 1), e(1, 2), e(1, 3)] : [film])
    srv.setState(["playing": true, "pos": 600.0, "at": srv.now, "by": ["id": "other", "name": "小明"], "cause": "play"])
    party.join(code: "ROOM", model: Keep.model)
    await sleep(3)
    srv.received.removeAll(); srv.commands.removeAll()
}
/// 自己发起，开始放
@MainActor func host(_ r: PlayRequest, poster: String? = nil, mine: Bool = true) async -> String? {
    if mine { share.servers = ["srv00001"] }
    return await party.hostAndInvite(r, poster: poster.flatMap { URL(string: $0) }, model: Keep.model, to: "@xiaohong")
}
/// 发给房间服务的里面没有服务器的地址和令牌（分享那一头另外交，见 tests/ios/share.mjs）
@MainActor func clean() -> Bool {
    !(srv.posted.map { "\($0.body)" } + srv.sent + srv.urls).contains { $0.contains("example.com") || $0.lowercased().contains("token") }
}

@MainActor let scenarios: [(Int, String, @MainActor () async -> Void)] = [
    (1, "被邀请看朋友服务器上的电影：从分享里放，跟上大家；朋友结束了，自己接着看", {
        await guest()
        check(srv.urls.allSatisfy { $0.contains("x=2") }, "连接带着 x=2（\(srv.urls)）")
        check(srv.opened == ["s1"] && share.isBorrowed(film), "打开那一份分享，从它放（\(srv.opened)）")
        check(PlayerCoordinator.shared.last?.name == "101.mkv", "文件名从清单来，认得出规格（\(PlayerCoordinator.shared.last?.name ?? "-")）")
        near(p.pos, roomPos(), 0.15, "对着")
        srv.remote("pause"); await sleep(1.5)
        near(p.pos, roomPos(), 0.05, "朋友暂停，停在同一格")
        srv.remote("play"); await sleep(1.5)
        srv.send(["t": "ended", "by": ["id": "other", "name": "小明"]])
        await sleep(1)
        check(PlayerCoordinator.shared.ended.isEmpty && p.rate != 0, "播放器不关，接着放")
        check(party.notice == "小明 结束了一起看。你可以继续观看。", "说一声（\(party.notice ?? "-")）")
        check(party.phase == .idle && share.left > 0, "房间那一份放下了")
    }),
    (2, "朋友停止分享：离开，不留「回到一起看」", {
        await guest()
        srv.revoke(); await sleep(1)
        check(PlayerCoordinator.shared.ended == ["对方已停止分享这部影片。"], "说一声（\(PlayerCoordinator.shared.ended)）")
        check(party.phase == .idle && party.simLast == nil && party.returnable == nil, "离开了，不记着")
    }),
    (3, "自己也有这台服务器：照自己的账户放；朋友停止分享了照样看", {
        share.servers = ["srv00001"]
        await guest()
        check(!share.isBorrowed(film), "不是从分享里放的")
        srv.revoke(); await sleep(1)
        check(party.phase == .watching && PlayerCoordinator.shared.ended.isEmpty, "还在一起看")
        srv.send(["t": "ended", "by": ["id": "other", "name": "小明"]]); await sleep(0.5)
        check(party.notice != nil && PlayerCoordinator.shared.ended.isEmpty, "结束以后自己接着看")
    }),
    (4, "断线重连：还是那一份分享，不用再打开；断着的时候没有乱动；链接照后台给的带着钥匙", {
        await guest()
        cut(); await sleep(8); back(); await sleep(6)
        check(srv.opened == ["s1"] && share.has(film), "没有再问一遍（\(srv.opened)）")
        check(srv.urls.count > 1 && srv.urls.last!.contains("key=" + FakeServer.key("s1")), "带着后台给的那把钥匙（\(srv.urls.last ?? "-")）")
        check(srv.commands.isEmpty, "没有乱发（\(srv.commands)）")
        near(p.pos, roomPos(), 0.15, "对着")
    }),
    (5, "剧集：客人的「下一集」从那一份的清单里来，换集发给大家", {
        await guest(series: true)
        check(PlayerCoordinator.shared.last?.queue.map(\.path) == [e(1, 2), e(1, 3)], "后面两集排着")
        PlayerCoordinator.shared.next(PlayerCoordinator.shared.last!.queue[0]); await sleep(2.5)
        check(srv.received.contains("media") && srv.media["path"] as? String == e(1, 2), "房间换到第 2 集（\(srv.received)）")
        check(p.rate != 0, "放起来了"); near(p.pos, roomPos(), 0.15, "从头一起")
        srv.received.removeAll()
        PlayerCoordinator.shared.next(ep(1, 7)); await sleep(1)
        check(srv.received == ["bye"] && party.phase == .idle, "清单里没有的那一集：离开，不拿去换（\(srv.received)）")
    }),
    (6, "朋友换了季：先换成另一份，再换集；等那一份打开了才跟过去", {
        await guest(series: true)
        share.openDelay = 0.6
        srv.put("s2", [e(2, 1), e(2, 2)]); srv.send(["t": "share", "share": srv.share])
        srv.media = ["path": e(2, 1), "title": "剧", "kind": "episode", "seriesPath": show2, "subtitle": "第 1 集"]
        srv.setState(["playing": false, "pos": 0.0, "at": srv.now, "by": ["id": "other", "name": "小明"], "cause": "media"])
        srv.waitFrom = 0; srv.loading = true
        srv.send(["t": "media", "media": srv.media, "state": srv.state, "by": ["id": "other", "name": "小明"]])
        await sleep(3.5)
        check(party.phase == .watching && party.simAttached == e(2, 1) && PlayerCoordinator.shared.ended.isEmpty, "换到新的一季")
        check(PlayerCoordinator.shared.last?.queue.map(\.path) == [e(2, 2)], "后面的照新的清单排（\(PlayerCoordinator.shared.last?.queue.map(\.path) ?? [])）")
        near(p.pos, roomPos(), 0.15, "对着")
    }),
    (7, "自己发起：先分享、再拿钥匙建房；发出去的没有地址和令牌；结束了分享照旧", {
        let why = await host(ep(1, 1), poster: "https://secret.example.com/Items/1/Images/Primary")
        check(why == nil, "邀请发出去了（\(why ?? "-")）")
        check(srv.posted.map(\.line) == ["POST /v1/rooms", "POST /v1/rooms/ROOM/invite"] && srv.posted[0].body["key"] as? String == FakeServer.key("mine1"), "先建房、后邀请")
        check((srv.posted[0].body["media"] as? [String: Any])?["poster"] == nil, "自己服务器上的海报不发")
        check(ExternalPlayback.shared.warmed == [e(1, 1)], "等候室里先打开好")
        check(party.inviteURL?.absoluteString == srv.link, "发给别人的链接原样用后台给的（\(party.inviteURL?.absoluteString ?? "-")）")
        party.start(from: 0); await sleep(3)
        check(party.phase == .watching && !share.isBorrowed(e(1, 1)), "自己照自己的账户放")
        check(srv.opened.isEmpty, "自己那一份里有哪些本来就知道，不去问（\(srv.opened)）")
        check(clean(), "没有地址、令牌")
        party.endForAll(); await sleep(0.5)
        check(srv.shares["mine1"] != nil && party.phase == .idle, "分享还在")
    }),
    (8, "自己换季：先分享那一季，房间换成那一份，成了再告诉大家；当中房间说的旧状态不听", {
        _ = await host(ep(1, 1)); party.start(from: 0); await sleep(3)
        srv.posted.removeAll(); srv.received.removeAll(); share.shareDelay = 1
        PlayerCoordinator.shared.next(ep(2, 1)); await sleep(0.4)
        srv.remote("play", pos: 900); await sleep(0.4)
        check(srv.received.filter { $0 != "loaded" }.isEmpty, "还没换好，不说换集（\(srv.received)）")
        check(p.pos < 1 && p.rate == 0, "停在开头等")
        await sleep(2.5)
        check(srv.posted.map(\.line) == ["PUT /v1/rooms/ROOM/share"] && srv.posted[0].body["key"] as? String == FakeServer.key("mine2"), "换了一份（\(srv.posted.map(\.line))）")
        check(srv.received.contains("media") && srv.media["path"] as? String == e(2, 1), "然后换集（\(srv.received)）")
        check(p.rate != 0, "放起来了"); near(p.pos, roomPos(), 0.2, "对着")
        check(party.inviteURL?.absoluteString == srv.link && clean(), "链接换成新的那一份，没有地址、令牌")
    }),
    (9, "换季当中断线：连上以后还是新的那一集", {
        _ = await host(ep(1, 1)); party.start(from: 0); await sleep(3)
        srv.received.removeAll(); share.shareDelay = 1
        PlayerCoordinator.shared.next(ep(2, 1)); await sleep(0.3)
        cut(); await sleep(2); back(); await sleep(8)
        check(srv.media["path"] as? String == e(2, 1) && party.simAttached == e(2, 1), "房间换到了新的一季（\(srv.received)）")
        check(p.rate != 0, "放起来了")
    }),
    (10, "换季没分享成：说一声，离开，自己接着看", {
        _ = await host(ep(1, 1)); party.start(from: 0); await sleep(3)
        share.trouble = "连不上"
        PlayerCoordinator.shared.next(ep(2, 1)); await sleep(1.5)
        check(party.phase == .idle && party.notice == "连不上", "离开了（\(party.notice ?? "-")）")
        check(PlayerCoordinator.shared.player != nil && PlayerCoordinator.shared.ended.isEmpty, "播放器不关")
    }),
    (11, "没同意：停在那儿，什么都不交", {
        ExternalCloud.shared.agreed = false
        let why = await host(PlayRequest(path: film, name: "a.mkv", title: "电影"))
        check(why == "已取消。" && share.shared.isEmpty && srv.posted.isEmpty && srv.urls.isEmpty, "一个请求都没有（\(why ?? "-")）")
    }),
    (12, "没分享成、那一份刚好停了、后台还不会放分享的影片：说一声，不邀请", {
        let r = PlayRequest(path: film, name: "a.mkv", title: "电影")
        share.trouble = "Cuven Max Cloud 无法连接此服务器，无法分享。"
        var why = await host(r)
        check(why == share.trouble && srv.posted.isEmpty && party.phase == .idle, "说清楚，不建房（\(why ?? "-")）")
        share.trouble = nil; srv.refuse = "share_gone"
        why = await host(r)
        check(why == "对方已停止分享这部影片。" && party.phase == .idle, "刚好停了（\(why ?? "-")）")
        srv.refuse = nil; srv.knowsShare = false; srv.playing = nil
        why = await host(r)
        check(why != nil && party.phase == .idle, "没收下：不算建成（\(why ?? "-")）")
        check(!srv.posted.contains { $0.line.hasSuffix("/invite") }, "没有邀请人")
    }),
    (13, "版本太旧、房间没说是哪一份、那一份打不开：说一声，不一直重连", {
        srv.media = ["path": film, "title": "电影", "kind": "movie"]
        party.join(code: "ROOM", model: Keep.model)
        await sleep(1.5)
        check(party.phase == .idle && party.lastError == "对方已停止分享这部影片。", "放不了的不进去（\(party.lastError ?? "-")）")
        srv.playing = "s9"
        party.join(code: "ROOM", model: Keep.model)
        await sleep(2)
        check(party.phase == .idle && srv.opened == ["s9"] && (party.lastError ?? PlayerCoordinator.shared.ended.last) == "对方已停止分享这部影片。", "打不开的也是（\(party.lastError ?? "-")、\(PlayerCoordinator.shared.ended)）")
        srv.put("s1", [film])
        srv.tooOld = true
        party.join(code: "ROOM", model: Keep.model)
        await sleep(3)
        check(party.phase == .idle && party.lastError == "请先更新 Cuven，再加入这次一起看。", "请更新（\(party.lastError ?? "-")）")
    }),
    (14, "发起人断了很久、离开了：分享都在", {
        _ = await host(PlayRequest(path: film, name: "a.mkv", title: "电影"))
        cut(); await sleep(5)
        check(party.inRoom && srv.shares["mine"] != nil, "断着时还在")
        back(); await sleep(4)
        check(share.has(film), "连上接着来")
        party.leave(); await sleep(0.3)
        check(srv.shares["mine"] != nil && share.shared == [film], "离开了也不撤（\(share.shared)）")
    }),
    (15, "拿朋友分享来的影片发起一起看：用收着的那把钥匙，不问同意、不另外分享", {
        ExternalCloud.shared.agreed = false
        srv.shares["s1"] = [film]; share.gifts[film] = "s1"
        let why = await host(PlayRequest(path: film, name: "a.mkv", title: "电影"), mine: false)
        check(why == nil && ExternalCloud.shared.asked == 0 && share.shared.isEmpty, "邀请发出去了（\(why ?? "-")）")
        check(srv.posted.first?.body["key"] as? String == FakeServer.key("s1"), "用的是那一把")
        party.start(from: 0); await sleep(3)
        check(party.phase == .watching && share.isBorrowed(film) && p.rate != 0, "从分享里放")
        srv.revoke(); await sleep(1)
        check(party.phase == .watching && PlayerCoordinator.shared.ended.isEmpty, "分享停了：发起人自己的播放器照自己的来（取不到时另说）")
    }),
    (16, "自己停止分享以后换集：不又悄悄分享出去，离开一起看", {
        _ = await host(ep(1, 1)); party.start(from: 0); await sleep(3)
        srv.revoke(); await sleep(0.5)
        check(party.phase == .watching && PlayerCoordinator.shared.ended.isEmpty, "自己接着看")
        srv.posted.removeAll(); share.shared.removeAll()
        PlayerCoordinator.shared.next(ep(1, 2)); await sleep(1.5)
        check(share.shared.isEmpty && srv.posted.isEmpty, "没有再分享（\(share.shared)、\(srv.posted.map(\.line))）")
        check(party.phase == .idle && PlayerCoordinator.shared.player != nil && p.rate != 0, "离开了，自己接着放")
    }),
]

@MainActor func run() async {
    for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("cuven_watch_") { UserDefaults.standard.removeObject(forKey: k) }
    let which = CommandLine.arguments.dropFirst().first ?? "1"
    Sim.verbose = CommandLine.arguments.contains("-v")
    for (num, title, body) in scenarios where which.split(separator: ",").contains(Substring(String(num))) {
        print("\n━━ \(num). \(title) ━━")
        await body()
    }
    print(failures.isEmpty ? "通过" : "没过 \(failures.count) 项")
    exit(failures.isEmpty ? 0 : 1)
}
setvbuf(stdout, nil, _IOLBF, 0)
Task { @MainActor in await run() }
RunLoop.main.run()
