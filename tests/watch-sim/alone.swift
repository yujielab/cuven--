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
@MainActor func join(alone: Bool, at pos: Double = 600, series: Bool = false) async {
    srv.alone = alone
    if series { srv.media = ["path": "/s/e1.mkv", "title": "剧", "kind": "episode", "seriesPath": "/s", "subtitle": "第 1 集"] }
    srv.setState(["playing": true, "pos": pos, "at": srv.now, "by": ["id": "me", "name": "我"], "cause": "play"])
    party.join(code: "ROOM", model: Keep.model)
    await sleep(4)
    srv.received.removeAll(); srv.commands.removeAll()
}
@MainActor func lock() { UIApplication.shared.applicationState = .background; p.pause(reason: .appBackgrounded) }
@MainActor func unlock() { UIApplication.shared.applicationState = .active; NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
@MainActor func cut() { TokenBroker.failWith = 0; party.simSocket?.cancel(with: .abnormalClosure, reason: nil) }
@MainActor func back() { TokenBroker.failWith = nil }
@MainActor func ep(_ n: Int) -> PlayRequest { PlayRequest(path: "/s/e\(n).mkv", name: "e\(n)", title: "剧", subtitle: "第 \(n) 集", seriesPath: "/s", episode: n) }

@MainActor let scenarios: [(Int, String, @MainActor () async -> Void)] = [
    (1, "只剩自己，锁屏 30 秒回来：停在原处，按播放从原处接着", {
        await join(alone: true)
        check(srv.commands.isEmpty, "进来跟上房间，没有乱发（\(srv.commands)）")
        let left = p.pos
        lock()
        await sleep(30)
        check(srv.received == ["pause"], "房间收到一次暂停（\(srv.commands)）")
        unlock()
        await sleep(3)
        show("解锁 3 秒后")
        near(p.pos, left, 0.3, "没有往前跳")
        check(p.rate == 0 && !roomPlaying, "停着，等人按播放")
        check(!UIApplication.shared.isIdleTimerDisabled, "只有自己、停着：照常自动锁屏")
        p.play()
        await sleep(3)
        show("按播放 3 秒后")
        check(p.rate != 0 && roomPlaying, "接着放了，房间也在放")
        near(p.pos, left + 3, 0.6, "从原处接着")
        near(p.pos, roomPos(), 0.15, "和房间一致")
    }),
    (2, "只剩自己，网络卡 25 秒：好了从卡住的地方接着，不往前跳", {
        await join(alone: true)
        let left = p.pos
        p.stall(25, bufferAfter: 30)
        await sleep(30)
        show("30 秒后")
        near(p.pos, left + 5, 0.6, "从卡住的地方接着")
        near(p.pos, roomPos(), 0.5, "房间跟着自己")
        check(!srv.received.contains("buffer-on"), "没有说「在缓冲」（没有人要等）")
        check(srv.received.count <= 2, "只说了一两下（\(srv.commands)）")
    }),
    (3, "两个人；断线 25 秒，断着时按了暂停：别人只是停下，不被拉回去", {
        await join(alone: false)
        cut()
        await sleep(1)
        p.pause()
        await sleep(24)
        back()
        await sleep(6)
        show("重新连上以后")
        check(srv.received.filter { $0 != "buffer-off" } == ["pause"], "发了一次暂停（\(srv.commands)）")
        near(roomPos(), 600 + 4 + 25, 3.5, "停在大家现在的位置，不是断着时的旧位置")
        near(p.pos, roomPos(), 0.1, "自己也停到那一格")
        check(UIApplication.shared.isIdleTimerDisabled, "停着等别人：屏幕亮着")
    }),
    (4, "两个人，房间停着；断线时按了播放看了 20 秒：从房间停的地方放", {
        await join(alone: false)
        srv.remote("pause")
        await sleep(2)
        let at = roomPos()
        cut()
        await sleep(1)
        p.play()
        await sleep(20)
        srv.commands.removeAll(); srv.received.removeAll()
        back()
        await sleep(6)
        show("重新连上以后")
        check(srv.commands.count == 1 && srv.commands[0].hasPrefix("play@"), "发了一次播放（\(srv.commands)）")
        check(roomPlaying && roomPos() < at + 10, "从房间停的地方放，不往前跳")
        near(p.pos, roomPos(), 0.15, "自己跟上了")
    }),
    (5, "还在加载，发起人结束了：好了自己接着放", {
        PlayerCoordinator.shared.loadDelay = 6
        srv.alone = false
        srv.setState(["playing": true, "pos": 600.0, "at": srv.now, "by": ["id": "other", "name": "小明"], "cause": "play"])
        party.join(code: "ROOM", model: Keep.model)
        await sleep(3)
        srv.send(["t": "ended", "by": ["id": "other", "name": "小明"]])
        await sleep(8)
        check(p.rate != 0 && p.pos > 601, "放起来了（在 \(String(format: "%.1f", p.pos))，\(p.rate != 0 ? "放" : "停")）")
        check(party.simLast == nil, "结束了的房间不记着")
        check(!UIApplication.shared.isIdleTimerDisabled, "屏幕常亮收回了")
        PlayerCoordinator.shared.loadDelay = 0.5
    }),
    (6, "两个人，断 25 秒什么都没按：不发操作，回来对上", {
        await join(alone: false)
        cut()
        await sleep(25)
        back()
        await sleep(6)
        show("重新连上以后")
        check(srv.commands.isEmpty, "没有发操作（\(srv.commands)）")
        near(p.pos, roomPos(), 0.12, "对上了")
    }),
    (7, "投到电视、手机锁屏：朋友缓冲完、拖进度条，电视都跟", {
        await join(alone: false)
        p.isExternalPlaybackActive = true; UIApplication.shared.applicationState = .background
        await sleep(2)
        let at = roomPos()
        srv.waitFrom = at
        srv.setState(["playing": false, "pos": at, "at": srv.now, "by": ["id": "other", "name": "小明"], "cause": "wait"])
        srv.broadcastState()
        await sleep(3)
        srv.resume("resume")
        await sleep(5)
        check(p.rate != 0, "朋友好了，电视接着放")
        near(p.pos, roomPos(), 0.12, "对着")
        srv.remote("seek", pos: 1200)
        await sleep(5)
        near(p.pos, roomPos(), 0.12, "朋友拖进度条，电视跟过去")
        check(srv.commands.isEmpty, "没有乱发（\(srv.commands)）")
        unlock()
    }),
    (9, "投屏、手机锁着，遥控器按暂停：当场就告诉大家", {
        await join(alone: false)
        p.isExternalPlaybackActive = true; UIApplication.shared.applicationState = .background
        await sleep(2)
        let at = p.pos
        p.pause()
        await sleep(3)
        check(srv.received == ["pause"], "房间当场收到（\(srv.commands)）")
        near(roomPos(), at, 0.3, "停在按的地方")
        unlock()
        await sleep(3)
        check(srv.received == ["pause"], "解锁以后没有再发（\(srv.commands)）")
    }),
    (10, "只剩自己、离片尾 20 秒，锁屏 30 秒：不当成看完", {
        await join(alone: true, at: 7176)
        let left = p.pos
        lock()
        await sleep(30)
        unlock()
        await sleep(2)
        check(PlayerCoordinator.shared.episodeOver == 0, "没有当成放完")
        near(p.pos, left, 0.3, "停在原处")
    }),
    (11, "只剩自己，来电打断 6 秒、系统自己接着放：房间也停、也接着，不跳", {
        await join(alone: true)
        let left = p.pos
        p.pause(reason: .audioSessionInterrupted)
        await sleep(6)
        check(!roomPlaying, "打断时房间也停着")
        p.play()
        await sleep(3)
        show("接着放 3 秒后")
        check(srv.received == ["pause", "play"], "停一次、放一次（\(srv.commands)）")
        near(p.pos, left + 3, 0.6, "从原处接着")
        near(p.pos, roomPos(), 0.3, "和房间一致")
    }),
    (12, "只剩自己，断线 15 秒、当中卡了 8 秒：连上以后房间跟着自己，不往前跳", {
        await join(alone: true)
        let left = p.pos
        cut()
        await sleep(2)
        p.stall(8, bufferAfter: 30)
        await sleep(13)
        back()
        await sleep(6)
        show("重新连上以后")
        near(p.pos, left + 21 - 8, 1.2, "没有往前跳")
        near(p.pos, roomPos(), 0.3, "房间跟着自己")
    }),
    (13, "只剩自己，断线时锁屏 20 秒再回来：停在原处", {
        await join(alone: true)
        cut()
        await sleep(1)
        let left = p.pos
        lock()
        await sleep(20)
        back()
        unlock()
        await sleep(5)
        show("回来 5 秒后")
        near(p.pos, left, 0.3, "停在原处")
        check(!roomPlaying && p.rate == 0, "都停着")
        p.play()
        await sleep(3)
        near(p.pos, left + 3, 0.6, "按播放从原处接着")
        check(roomPlaying, "房间也在放")
    }),
    (14, "两个人，正停着等人缓冲时断线：90 秒后自己先放；又连上了跟上大家", {
        await join(alone: false)
        let at = roomPos()
        srv.waitFrom = at
        srv.setState(["playing": false, "pos": at, "at": srv.now, "by": ["id": "other", "name": "小明"], "cause": "wait"])
        srv.broadcastState()
        await sleep(1)
        cut()
        srv.setState(["playing": true, "pos": at, "at": srv.now + 5000, "cause": "timeout"])
        await sleep(60)
        check(p.rate == 0, "一分钟时还停着等")
        check(party.reconnecting, "还显示着「正在重新连接」")
        await sleep(38)
        check(party.simLoosened, "过了 90 秒")
        check(!party.reconnecting, "不再一直挂着「正在重新连接」")
        check(p.rate != 0, "自己先放起来了")
        check(party.phase == .watching, "还在房间里")
        back()
        party.networkBack()
        await sleep(6)
        show("重新连上以后")
        near(p.pos, roomPos(), 0.12, "跟上大家")
        check(srv.commands.isEmpty, "没有拉大家（\(srv.commands)）")
    }),
    (15, "两个人，断了 100 秒，自己按了暂停去做别的；连上以后不停下大家，按播放跟上", {
        await join(alone: false)
        cut()
        await sleep(97)
        check(party.simLoosened, "过了 90 秒")
        p.pause()
        await sleep(2)
        back()
        party.networkBack()
        await sleep(5)
        show("重新连上以后")
        check(srv.commands.isEmpty && roomPlaying, "没有停下大家（\(srv.commands)）")
        check(p.rate == 0, "自己还停着")
        p.play()
        await sleep(4)
        show("按播放以后")
        near(p.pos, roomPos(), 0.15, "跟上大家")
        check(srv.commands.isEmpty, "没有把大家拉过来（\(srv.commands)）")
    }),
    (16, "连续剧只有自己，断线时接到下一集（刚断一会儿）：连上以后房间换到这一集，从头一起放", {
        await join(alone: true, series: true)
        cut()
        await sleep(3)
        PlayerCoordinator.shared.next(ep(2))
        await sleep(4)
        check(p.rate == 0, "先停着等房间")
        back()
        await sleep(6)
        show("重新连上以后")
        check(srv.received.contains("media"), "告诉了房间换集（\(srv.received)）")
        check(party.simAttached == "/s/e2.mkv" && party.media?.path == "/s/e2.mkv", "没有被拉回第 1 集")
        check(p.rate != 0 && p.pos < 8, "第 2 集放起来了（在 \(String(format: "%.1f", p.pos))）")
        near(p.pos, roomPos(), 0.15, "和房间一致")
    }),
    (17, "连续剧只有自己，断了 100 秒以后接到下一集：自己接着放，连上以后房间跟到自己这儿", {
        await join(alone: true, series: true)
        cut()
        await sleep(96)
        check(party.simLoosened, "过了 90 秒")
        PlayerCoordinator.shared.next(ep(2))
        await sleep(6)
        check(p.rate != 0 && p.pos > 2, "第 2 集自己放着（在 \(String(format: "%.1f", p.pos))）")
        let c = Sim.counts["pause", default: 0], left = p.pos
        back()
        party.networkBack()
        await sleep(5)
        show("重新连上以后")
        check(party.simAttached == "/s/e2.mkv" && party.media?.path == "/s/e2.mkv", "没有被拉回第 1 集")
        near(p.pos, left + 5, 0.6, "接着放，没有回到开头")
        near(p.pos, roomPos(), 0.5, "房间跟到自己这儿")
        check(Sim.counts["pause", default: 0] == c, "没有停顿")
    }),
    (18, "只剩自己锁屏停过以后，朋友回来了：两个人照常同步", {
        await join(alone: true)
        lock()
        await sleep(3)
        unlock()
        await sleep(1)
        srv.member("join")
        await sleep(0.5)
        check(!party.alone, "朋友回来了")
        srv.remote("play")
        await sleep(3)
        near(p.pos, roomPos(), 0.1, "朋友按播放，跟着放")
        srv.remote("seek", pos: 2000)
        await sleep(4)
        near(p.pos, roomPos(), 0.1, "朋友拖进度条，跟过去")
        srv.received.removeAll()
        p.stall(4, bufferAfter: 8)
        await sleep(7)
        check(srv.received.contains("buffer-on"), "两个人时卡住照样告诉房间（\(srv.received)）")
        near(p.pos, roomPos(), 0.1, "好了一起接着")
    }),
    (19, "朋友离开以后只剩自己：朋友走之前按的暂停照旧，自己按播放就放", {
        await join(alone: false)
        srv.remote("pause")
        await sleep(1.5)
        let at = p.pos
        srv.member("leave")
        await sleep(3)
        check(p.rate == 0, "还停着")
        check(srv.commands.isEmpty, "没有乱发（\(srv.commands)）")
        p.play()
        await sleep(3)
        near(p.pos, at + 3, 0.6, "从原处放")
        check(srv.received == ["play"], "发了一次播放（\(srv.commands)）")
        // 自己拖进度条
        srv.received.removeAll()
        p.userSeek(to: 3000)
        await sleep(4)
        near(p.pos, 3003.3, 1.2, "自己拖过去接着放")
        near(p.pos, roomPos(), 0.5, "房间跟着")
        check(srv.received == ["seek"], "只发了一次（\(srv.received)）")
    }),
    (20, "两个人各自锁屏（朋友还没显示断开）：不说暂停；回来跟上大家", {
        await join(alone: false)
        lock()
        await sleep(8)
        check(srv.commands.isEmpty, "没有停下大家（\(srv.commands)）")
        unlock()
        await sleep(4)
        near(p.pos, roomPos(), 0.12, "回来跟上了")
    }),
    (21, "记着房间：进去就记、离开以后能回去、朋友也走了就不提、换了片的不算", {
        check(party.simLast == nil, "一开始没有")
        await join(alone: false)
        check(party.simLast?.code == "ROOM" && party.simLast?.inside == true, "进去就记下来")
        srv.roomInfo = ["room": ["host": ["id": "other-u", "name": "小明"], "started": true, "media": srv.media], "members": [["id": "other", "name": "小明"]]]
        party.leave()
        await sleep(1)
        check(srv.received.contains("bye"), "说了离开（\(srv.received)）")
        check(party.returnable?.code == "ROOM" && party.returnable?.isAbout("/m/film.mkv") == true, "能回去")
        check(party.simLast?.inside == false, "是自己离开的：重开 App 不问")
        srv.roomInfo = ["room": ["host": ["id": "other-u", "name": "小明"], "started": true, "media": srv.media], "members": [[String: Any]]()]
        await party.lookForReturn()
        check(party.returnable == nil && party.simLast != nil, "里面没人了：不提（先记着）")
        srv.roomInfo = ["room": ["host": ["id": "x", "name": "别人"], "started": true, "media": ["path": "/m/other.mkv", "title": "另一部", "kind": "movie"]], "members": [["id": "x", "name": "别人"]]]
        await party.lookForReturn()
        check(party.returnable == nil && party.simLast == nil, "房间码被别的房间用了：不算")
        srv.roomInfo = nil
    }),
    (22, "发起人一个人离开：就是结束，不留「回去」；等候室里屏幕常亮、离开收回", {
        srv.started = false
        srv.alone = true
        srv.setState(["playing": false, "pos": 0.0, "at": srv.now, "cause": "created"])
        party.join(code: "ROOM", model: Keep.model)
        await sleep(1.5)
        check(party.phase == .lobby, "在等候室（\(party.phase)）")
        check(UIApplication.shared.isIdleTimerDisabled, "等候室里屏幕常亮")
        party.leave()
        await sleep(0.5)
        check(srv.received.contains("end"), "直接结束（\(srv.received)）")
        check(party.simLast == nil && party.returnable == nil, "没有可回去的")
        check(!UIApplication.shared.isIdleTimerDisabled, "屏幕常亮收回了")
    }),
    (23, "只剩自己，停了又放、连着卡几次：每次只说一下，不来回跳", {
        await join(alone: true)
        let c = Sim.counts
        let left = p.pos
        for _ in 0..<4 { p.stall(3.5, bufferAfter: 10); await sleep(5.5) }
        show("卡了 4 次以后")
        near(p.pos, left + 22 - 14, 1.0, "少放的就是卡掉的时间")
        check(srv.received.count <= 5, "一共说了 \(srv.received.count) 下（\(srv.commands)）")
        check((Sim.counts["pause", default: 0] - c["pause", default: 0]) == 0, "没有多停一下")
    }),
    (24, "App 被杀掉后重开：问一句要不要回去；自己离开的不问", {
        await join(alone: false)
        srv.roomInfo = ["room": ["host": ["id": "other-u", "name": "小明"], "started": true, "media": srv.media], "members": [["id": "other", "name": "小明"]]]
        let saved = UserDefaults.standard.data(forKey: "cuven_watch_last_room")
        check(saved != nil, "存在本机了")
        party.leave()
        await sleep(0.6)
        WatchLobby.opened = []
        party.offerReturn(user: "me-u", model: Keep.model)
        await sleep(0.6)
        check(WatchLobby.opened.isEmpty, "自己离开的不问（\(WatchLobby.opened)）")
        party.simSetInside()
        party.offerReturn(user: "me-u", model: Keep.model)
        await sleep(0.6)
        check(WatchLobby.opened == ["ROOM"], "被杀掉的问一次（\(WatchLobby.opened)）")
        party.offerReturn(user: "me-u", model: Keep.model)
        await sleep(0.6)
        check(WatchLobby.opened == ["ROOM"], "只问一次")
        party.simSetInside()
        party.offerReturn(user: "someone-else", model: Keep.model)
        await sleep(0.4)
        check(WatchLobby.opened == ["ROOM"] && party.simLast == nil, "换了账户：不问，也不留着")
        srv.roomInfo = nil
    }),
    (25, "两个人，来电横幅（没离开 App）打断 12 秒、系统自己接着放：别人不被拉回去，自己跟上", {
        await join(alone: false)
        p.pause(reason: .audioSessionInterrupted)
        await sleep(12)
        check(srv.commands.isEmpty && roomPlaying, "没有停下大家（\(srv.commands)）")
        p.play()
        await sleep(4)
        show("接着放 4 秒后")
        check(srv.commands.isEmpty, "没有把大家拉回来（\(srv.commands)）")
        near(p.pos, roomPos(), 0.12, "自己跟上了")
        // 接着人自己按暂停：照样发给大家
        p.pause()
        await sleep(1.5)
        check(srv.received == ["pause"], "再按暂停照样发（\(srv.commands)）")
        p.play()
        await sleep(2)
        check(srv.received == ["pause", "play"], "再按播放照样发（\(srv.commands)）")
    }),
    (26, "两个人，出错恢复期间（问「重试 / 关闭」）停着，再按播放：跟上大家", {
        await join(alone: false)
        party.holdForSystem()
        p.pause()
        await sleep(9)
        check(srv.commands.isEmpty && roomPlaying, "没有停下大家（\(srv.commands)）")
        p.play()
        await sleep(4)
        check(srv.commands.isEmpty, "没有把大家拉回来（\(srv.commands)）")
        near(p.pos, roomPos(), 0.12, "自己跟上了")
        // 马上拖进度条：是人拖的
        p.pause(reason: .audioSessionInterrupted)
        await sleep(3)
        p.play()
        await sleep(0.5)
        p.userSeek(to: 2000)
        await sleep(3)
        check(srv.received.contains("seek") && roomPos() > 1990, "接着放以后马上拖进度条：大家跟过去（\(srv.commands)）")
    }),
    (27, "两个人，断着时都按了暂停（朋友停得晚）：连上以后停在朋友那儿，不把他拉回来", {
        await join(alone: false)
        cut()
        await sleep(1)
        p.pause()
        await sleep(8)
        srv.remote("pause")
        let at = roomPos()
        await sleep(4)
        back()
        await sleep(6)
        show("重新连上以后")
        check(srv.commands.isEmpty, "没有发操作（\(srv.commands)）")
        near(roomPos(), at, 0.01, "朋友还停在原处")
        near(p.pos, at, 0.1, "自己也停到那一格")
        p.play()
        await sleep(3)
        check(srv.received == ["buffer-off", "play"] || srv.received == ["play"], "按播放照样发（\(srv.received)）")
    }),
    (28, "两个人，房间停着，断着时都按了播放（自己按得早）：连上以后跟着朋友，不把他往前拉", {
        await join(alone: false)
        srv.remote("pause")
        await sleep(2)
        cut()
        await sleep(1)
        p.play()
        await sleep(9)
        srv.remote("play")
        await sleep(3)
        srv.commands.removeAll(); srv.received.removeAll()
        back()
        await sleep(7)
        show("重新连上以后")
        check(srv.commands.isEmpty, "没有发操作（\(srv.commands)）")
        near(p.pos, roomPos(), 0.12, "跟上了朋友")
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
