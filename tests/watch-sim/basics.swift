import Foundation

@MainActor func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }

/// 真实的差（秒）：播放器的位置 − 房间这一刻该在的位置（用服务器真实的钟算，不经过引擎的校时）
@MainActor func trueDrift() -> Double? {
    guard let p = PlayerCoordinator.shared.player, FakeServer.shared.state["playing"] as? Bool == true else { return nil }
    return p.pos - FakeServer.shared.expected(FakeServer.shared.now)
}
@MainActor func report(_ what: String) {
    let d = trueDrift().map { String(format: "%+.0f ms", $0 * 1000) } ?? "（没在放）"
    print("    ▸ \(what)：真实差 \(d)｜\(WatchParty.shared.simInfo)")
}
@MainActor var failures: [String] = []
@MainActor func check(_ ok: Bool, _ what: String) {
    print(ok ? "    ✓ \(what)" : "    ✗ \(what)")
    if !ok { failures.append(what) }
}
@MainActor func within(_ limit: Double, _ what: String) {
    let d = trueDrift()
    check(d != nil && abs(d!) <= limit, "\(what)：真实差 \(d.map { String(format: "%+.0f", $0 * 1000) } ?? "?") 毫秒，要在 ±\(Int(limit * 1000)) 以内")
}
@MainActor func counts() -> [String: Int] { Sim.counts }
@MainActor func n(_ k: String, since c: [String: Int]) -> Int { Sim.counts[k, default: 0] - c[k, default: 0] }
@MainActor func breaks(since c: [String: Int]) -> Int { n("pause", since: c) }
@MainActor func starts(since c: [String: Int]) -> Int { n("playImmediately", since: c) + n("play", since: c) }
@MainActor enum Keep { static let model = AppModel() }
@MainActor var srv: FakeServer { FakeServer.shared }
@MainActor var party: WatchParty { WatchParty.shared }
@MainActor var p: AVPlayer { PlayerCoordinator.shared.player! }

@MainActor let scenarios: [(Int, String, @MainActor () async -> Void)] = [
    (1, "加入一个正在放的房间", {
        srv.setState(["playing": true, "pos": 600.0, "at": srv.now, "by": ["id": "other", "name": "小明"], "cause": "play"])
        party.join(code: "ROOM", model: Keep.model)
        await sleep(3.5)
        report("加入 3.5 秒后")
        within(0.12, "加入后对上")
        check(abs(party.simOffsetError) < 12, "校时误差 \(String(format: "%.1f", party.simOffsetError)) 毫秒，要在 12 以内")
        check(Sim.counts["attach", default: 0] == 1, "播放器只开了一遍（\(Sim.counts["attach", default: 0]) 遍）")
    }),
    (2, "放着不动 20 秒：不该有任何动作", {
        let c = counts()
        await sleep(20)
        report("20 秒后")
        check(breaks(since: c) == 0, "20 秒里没有停顿（停了 \(breaks(since: c)) 次）")
        within(0.12, "还对着")
    }),
    (3, "别人暂停，再继续", {
        srv.remote("pause")
        await sleep(1.5)
        check(p.rate == 0, "跟着停了")
        check(abs(p.pos - (srv.state["pos"] as? Double ?? 0)) < 0.04, "停在同一格（差 \(String(format: "%.0f", (p.pos - (srv.state["pos"] as? Double ?? 0)) * 1000)) 毫秒）")
        let c = counts()
        srv.remote("play")
        await sleep(2.5)
        report("继续 2.5 秒后")
        within(0.08, "继续播放后对上")
        check(starts(since: c) == 1, "只开播了一次")
    }),
    (4, "别人拖到没下好的地方（跳一下要等网络）", {
        let c = counts()
        srv.remote("seek", pos: 1800)
        await sleep(4)
        report("拖动 4 秒后")
        within(0.08, "跟过去并对上")
        check(starts(since: c) == 1, "声音只起了一次（没有先放起来再重对）")
        check(n("seekNet", since: c) == 1, "要等网络的跳转只有一次（\(n("seekNet", since: c)) 次）")
    }),
    (5, "自己卡 0.8 秒（数据充足）：卡完马上对齐，只断这一下", {
        await sleep(3)
        let c = counts()
        srv.received.removeAll()
        p.stall(0.8, bufferAfter: 8)
        await sleep(3)
        report("卡完 2 秒后")
        within(0.08, "卡完对上了")
        check(breaks(since: c) == 1, "只多停了一次（\(breaks(since: c)) 次）")
        check(!srv.received.contains("buffer-on"), "短的卡顿没有让大家等")
    }),
    (6, "自己卡 0.8 秒、数据只下了一点（跳过去又要卡）：先差着放，下够了再对", {
        await sleep(9)
        let c = counts()
        p.stall(0.8, bufferAfter: 0.9)
        await sleep(1.2)
        report("卡完 0.4 秒后（应该差着接着放）")
        check(breaks(since: c) == 0, "刚卡完没有硬跳（停了 \(breaks(since: c)) 次）")
        await sleep(12)
        report("又过 12 秒")
        within(0.08, "数据够了以后对上了")
        check(breaks(since: c) == 1, "总共只多停了一次（\(breaks(since: c)) 次）")
    }),
    (7, "自己卡 4 秒：告诉房间，大家等；好了一起接着放", {
        await sleep(9)
        srv.received.removeAll()
        p.stall(4, bufferAfter: 8)
        await sleep(7)
        report("恢复后")
        check(srv.received.contains("buffer-on") && srv.received.contains("buffer-off"), "告诉了房间卡住、好了（\(srv.received)）")
        within(0.08, "大家一起接着放，对着")
    }),
    (8, "自己按暂停、再按播放（自己是发起的人）", {
        await sleep(3)
        srv.received.removeAll()
        p.pause()
        await sleep(1)
        check(srv.received == ["pause"], "发出了暂停（\(srv.received)）")
        let c = counts()
        p.play()
        await sleep(2.5)
        report("自己按播放 2.5 秒后")
        check(srv.received == ["pause", "play"], "发出了播放（\(srv.received)）")
        within(0.08, "自己按的也在线上")
        check(breaks(since: c) == 0, "按播放以后没有再被停下重对（停了 \(breaks(since: c)) 次）")
    }),
    (9, "自己拖进度条到没下好的地方", {
        await sleep(2)
        srv.received.removeAll()
        let c = counts()
        p.userSeek(to: 3000)
        await sleep(5)
        report("自己拖动 5 秒后")
        check(srv.received == ["seek"], "发出了一次跳转（\(srv.received)）")
        within(0.08, "拖完以后在线上")
        check(breaks(since: c) <= 1, "拖完以后最多再对一次（停了 \(breaks(since: c)) 次）")
    }),
    (10, "换成蓝牙耳机（起步要 0.25 秒）：第一次差得多会补一次，之后记住", {
        Sim.startLatency = 0.25
        AVAudioSession.route = "BluetoothA2DPOutput"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
        srv.remote("pause")
        await sleep(1.5)
        srv.remote("play")
        await sleep(3.5)
        report("蓝牙第一次开播后")
        within(0.08, "补了一次以后对上")
        srv.remote("pause")
        await sleep(1.5)
        let c = counts()
        srv.remote("play")
        await sleep(3)
        report("蓝牙第二次开播后")
        within(0.08, "第二次直接对上")
        check(starts(since: c) == 1, "第二次只开播了一次")
        Sim.startLatency = 0.07
        AVAudioSession.route = "Speaker"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
    }),
    (11, "正在对齐时别人又拖了一下：照新的来", {
        srv.remote("seek", pos: 4000)
        await sleep(0.25)
        srv.remote("seek", pos: 4300)
        await sleep(4)
        report("连拖两下 4 秒后")
        within(0.08, "跟上了第二下")
    }),
    (12, "连接悄悄断了（不报错）：应该发现并重连", {
        let before = FakeSession.sockets
        let t = nowMS()
        party.simSocket?.blackhole = true
        var took: Double?
        for _ in 0..<60 {
            await sleep(0.5)
            if FakeSession.sockets > before { took = (nowMS() - t) / 1000; break }
        }
        check(took != nil && took! <= 21, "发现连接没反应并重连（用了 \(took.map { String(format: "%.1f", $0) } ?? "30+") 秒，要在 21 秒以内）")
        await sleep(3)
        check(party.simConnected, "重新连上了")
        within(0.12, "重连以后还对着")
    }),
    (13, "网络很慢、房间不等了：不该反复换位置重下", {
        Sim.seekNetwork = 3.0
        Sim.likelyAfterSeek = 1.5
        Sim.throughput = 1.3
        srv.waitBudget = 0
        let c = counts()
        srv.remote("seek", pos: 5000)
        await sleep(30)
        report("慢网络 30 秒后")
        check(n("seekNet", since: c) <= 3, "要等网络的跳转 \(n("seekNet", since: c)) 次（不该一直重来）")
        check(p.rate != 0 && p.timeControlStatus == .playing, "放起来了")
        within(0.12, "最后对上了")
        Sim.seekNetwork = 0.7
        Sim.likelyAfterSeek = 0.25
        Sim.throughput = 3.0
        srv.waitBudget = 2
    }),
    (14, "对齐当中自己点了「播放」（播放器这时停着）：接着对齐，不把大家拉过来", {
        await sleep(2)
        srv.received.removeAll()
        srv.remote("seek", pos: 5600)
        await sleep(0.45)
        check(party.simPlanning, "这时正在对齐")
        Sim.log("== 人点了播放")
        p.play()
        await sleep(4)
        report("4 秒后")
        check(srv.received.isEmpty, "没有发出操作（\(srv.received)）")
        within(0.08, "对上了")
    }),
    (15, "切到别的 App（系统把播放器停了）20 秒，回来：自己跟上，不拉大家", {
        await sleep(2)
        srv.received.removeAll()
        UIApplication.shared.applicationState = .background
        p.pause(reason: .appBackgrounded)
        await sleep(20)
        check(p.rate == 0, "后台没有自己放起来")
        UIApplication.shared.applicationState = .active
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await sleep(3.5)
        report("回来 3.5 秒后")
        check(srv.received.isEmpty, "没有把停顿 / 位置发给大家（\(srv.received)）")
        within(0.08, "回来跟上了")
    }),
    (16, "在播放器里把速度选成 1.5 倍：改回正常速度，不当成拖进度条", {
        await sleep(2)
        srv.received.removeAll()
        p.rate = 1.5
        await sleep(2)
        check(p.rate == 1, "速度改回 1 了（现在 \(p.rate)）")
        Sim.badRates.removeAll { $0 == 1.5 }
        await sleep(12)
        report("12 秒后")
        check(srv.received.isEmpty, "没有发出操作（\(srv.received)）")
        within(0.08, "还对着（多走的那一点对回来了）")
    }),
    (17, "网络抖得厉害（来回 60～400 毫秒乱跳）30 秒：不该有动作，校时也不该被带偏", {
        srv.upJitter = 0.17
        srv.downJitter = 0.17
        let c = counts()
        await sleep(30)
        report("30 秒后")
        check(breaks(since: c) == 0, "没有停顿（停了 \(breaks(since: c)) 次）")
        check(abs(party.simOffsetError) < 15, "校时误差 \(String(format: "%.1f", party.simOffsetError)) 毫秒，要在 15 以内")
        within(0.08, "还对着")
        srv.upJitter = 0.010
        srv.downJitter = 0.015
    }),
    (18, "起步很慢但每次都一样的输出（1 秒，像有的蓝牙音箱）：头一回多对两次就学会，之后一次就准", {
        Sim.startLatency = 1.0
        AVAudioSession.route = "BluetoothA2DPOutput"
        AVAudioSession.uid = "slow-speaker"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
        srv.remote("pause")
        await sleep(1.5)
        var c = counts()
        srv.remote("play")
        await sleep(9)
        report("头一回 9 秒后")
        check(starts(since: c) <= 3, "头一回开播 \(starts(since: c)) 次（要在 3 次以内）")
        within(0.12, "学会以后对上")
        check(abs(party.simStartLat - 1.0) < 0.15, "记住了起步要多久（记的是 \(String(format: "%.2f", party.simStartLat)) 秒，实际 1 秒）")
        srv.remote("pause")
        await sleep(1.5)
        c = counts()
        srv.remote("play")
        await sleep(5)
        report("第二回 5 秒后")
        check(starts(since: c) == 1, "第二回只开播了一次（\(starts(since: c)) 次）")
        within(0.08, "第二回直接对上")
        Sim.startLatency = 0.07
        AVAudioSession.route = "Speaker"
        AVAudioSession.uid = "builtin"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
    }),
    (19, "自己按播放，可播放器要等 0.6 秒数据才走：自己落后的那一点趁刚起步对回来", {
        await sleep(1)
        srv.remote("seek", pos: 6500)
        await sleep(4)
        srv.received.removeAll()
        p.pause()
        await sleep(1)
        // 停着时数据被丢了一些：再放要先等 0.6 秒
        p.simStarve(0.6)
        let c = counts()
        p.play()
        await sleep(4)
        report("自己按播放 4 秒后")
        check(srv.received == ["pause", "play"], "发出了播放（\(srv.received)）")
        within(0.08, "自己也在线上")
        check(breaks(since: c) <= 1, "最多停下对一次（\(breaks(since: c)) 次）")
    }),
    (20, "隔空播放那样起步要 2 秒的：也学得会", {
        Sim.startLatency = 2.0
        AVAudioSession.route = "AirPlay"
        AVAudioSession.uid = "living-room"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
        srv.remote("pause")
        await sleep(1.5)
        var c = counts()
        srv.remote("play")
        await sleep(14)
        report("头一回 14 秒后")
        check(starts(since: c) <= 3, "头一回开播 \(starts(since: c)) 次（要在 3 次以内）")
        within(0.12, "学会以后对上")
        srv.remote("pause")
        await sleep(1.5)
        c = counts()
        srv.remote("play")
        await sleep(6)
        report("第二回 6 秒后")
        check(starts(since: c) == 1, "第二回只开播了一次（\(starts(since: c)) 次）")
        within(0.1, "第二回直接对上")
        Sim.startLatency = 0.07
        AVAudioSession.route = "Speaker"
        AVAudioSession.uid = "builtin"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
    }),
    (21, "起步时快时慢的输出（0.5～1.4 秒，还老是碰巧连着两次差不多）：怎么都对不准，试几次就停手，不再断个不停", {
        // 照这张单子起步：第 3、4 次一样慢，第 5、6 次一样快……（碰巧连着两次差不多时，以前会把没对上的次数清零、马上又重对）
        Sim.startScript = [1.0, 0.5, 1.4, 1.4, 0.6, 0.6, 1.3, 1.3, 0.5, 0.5, 1.2, 1.2]
        Sim.startIndex = 0
        AVAudioSession.route = "BluetoothA2DPOutput"
        AVAudioSession.uid = "erratic"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
        srv.remote("pause")
        await sleep(1.5)
        var c = counts()
        srv.remote("play")
        await sleep(75)
        report("75 秒后")
        let first = starts(since: c)
        check(first <= 6, "75 秒里开播 \(first) 次（要在 6 次以内：头一次、马上补一次、隔 8、16、32 秒各一次，认出起步慢时多给一次）")
        c = counts()
        await sleep(75)
        report("再过 75 秒")
        check(starts(since: c) == 0, "之后的 75 秒里又开播 \(starts(since: c)) 次（停手以后应该是 0）")
        Sim.startScript = []
        Sim.startLatency = 0.07
        Sim.startJitter = 0.012
        AVAudioSession.route = "Speaker"
        AVAudioSession.uid = "builtin"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        srv.remote("pause")
        await sleep(1.5)
        srv.remote("play")
        await sleep(3)
        within(0.08, "换回扬声器以后又对上了")
    }),
    (22, "这边正在对齐（播放器停着）时自己拖了进度条：发「跳到」，大家接着放，不是都停下", {
        await sleep(1)
        srv.received.removeAll()
        srv.remote("seek", pos: 3600)
        await sleep(0.3)
        check(party.simPlanning, "这时正在对齐")
        p.userSeek(to: 3900)
        await sleep(6)
        report("6 秒后")
        check(srv.received == ["seek"], "发出的是一次「跳到」（\(srv.received)）")
        check(srv.state["playing"] as? Bool == true, "房间还在放")
        check(abs(p.pos - 3906) < 3, "大家到了自己拖去的地方（现在 \(String(format: "%.1f", p.pos))）")
        within(0.08, "自己也对着")
    }),
    (23, "对齐到位、等着到点开播的那一小会儿里拖了进度条：同样发「跳到」", {
        await sleep(1)
        srv.remote("pause")
        await sleep(1.5)
        srv.received.removeAll()
        // 房间定一个 1.2 秒以后的开始时刻：这边跳到位以后要等一会儿
        srv.setState(["playing": true, "pos": srv.state["pos"] as? Double ?? 0, "at": srv.now + 1200, "by": ["id": "other", "name": "小明"], "cause": "play"])
        srv.broadcastState()
        await sleep(0.6)
        check(party.simPlanning, "这时正在等着到点")
        p.userSeek(to: p.pos + 30)
        await sleep(5)
        report("5 秒后")
        check(srv.received == ["seek"], "发出的是一次「跳到」（\(srv.received)）")
        check(srv.state["playing"] as? Bool == true, "房间还在放")
        within(0.08, "对着")
    }),
    (24, "断线重连时正赶上令牌到期、换不到新的（网络没通）：过一会儿再连，不被请出房间", {
        await sleep(1)
        TokenBroker.failWith = 0
        let before = FakeSession.sockets
        party.simSocket?.cancel(with: .abnormalClosure, reason: nil)
        await sleep(6)
        check(party.phase == .watching, "还在房间里（\(party.phase)）")
        check(FakeSession.sockets == before, "换不到令牌时没有去连")
        TokenBroker.failWith = nil
        await sleep(5)
        check(party.simConnected, "令牌换到以后连上了")
        await sleep(3)
        within(0.12, "重连以后还对着")
    }),
    (25, "卡了 1.2 秒、系统先说「在放了」再报「时间跳了」：一样不当成拖进度条", {
        Sim.jumpFirst = false
        await sleep(1)
        srv.received.removeAll()
        let c = counts()
        p.stall(1.2, bufferAfter: 30)
        await sleep(6)
        report("6 秒后")
        check(srv.received.isEmpty, "没有把自己落后的位置发给大家（\(srv.received)）")
        check(breaks(since: c) <= 1, "只断了这一下（停了 \(breaks(since: c)) 次）")
        within(0.08, "对回来了")
        Sim.jumpFirst = true
    }),
    (26, "停着等大家走到自己这儿（自己只快一点）时点了「播放」：接着等，不把大家拉过来", {
        await sleep(1)
        srv.received.removeAll()
        srv.remote("seek", pos: p.pos - 0.7)
        await sleep(0.25)
        check(party.simPlanning, "这时正在等大家走到这儿")
        p.play()
        await sleep(4)
        report("4 秒后")
        check(srv.received.isEmpty, "没有发出操作（\(srv.received)）")
        within(0.08, "对着")
    }),
    (27, "卡了 2 秒（还不到让大家等的时候）、「时间跳了」晚到：不发「跳到」", {
        Sim.jumpFirst = false
        await sleep(1)
        srv.received.removeAll()
        let c = counts()
        p.stall(2.0, bufferAfter: 30)
        await sleep(6)
        report("6 秒后")
        check(srv.received.isEmpty, "没有发出操作（\(srv.received)）")
        check(breaks(since: c) <= 1, "只断了这一下（停了 \(breaks(since: c)) 次）")
        within(0.08, "对回来了")
        Sim.jumpFirst = true
    }),
    (28, "房间停着时自己把进度条往回拖了 0.3 秒（很小的一下）：照样发给大家", {
        await sleep(1)
        srv.remote("pause")
        await sleep(2)
        srv.received.removeAll()
        let target = p.pos - 0.3
        p.userSeek(to: target)
        await sleep(2)
        check(srv.received == ["seek"], "发出了一次「跳到」（\(srv.received)）")
        check(abs((srv.state["pos"] as? Double ?? 0) - target) < 0.05, "房间停到了拖去的那一格")
        check(abs(p.pos - target) < 0.05, "自己没有被拉回去")
        srv.remote("play")
        await sleep(3)
        within(0.08, "接着放以后对着")
    }),
    (29, "起步时快时慢的输出，这回真的乱跳（0.3～1.5 秒随机）：怎么抽都不该断个不停", {
        Sim.startLatency = 0.9
        Sim.startJitter = 0.6
        AVAudioSession.route = "BluetoothA2DPOutput"
        AVAudioSession.uid = "erratic-random"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await sleep(1)
        srv.remote("pause")
        await sleep(1.5)
        var c = counts()
        srv.remote("play")
        await sleep(75)
        report("75 秒后")
        let first = starts(since: c)
        check(first <= 6, "75 秒里开播 \(first) 次（要在 6 次以内）")
        c = counts()
        await sleep(75)
        report("再过 75 秒")
        // 差到 1 秒以上的不算停手：一分钟最多再对一次（碰上认出起步慢再多一次）
        check(starts(since: c) <= 2, "之后的 75 秒里又开播 \(starts(since: c)) 次（要在 2 次以内）")
        Sim.startLatency = 0.07
        Sim.startJitter = 0.012
        AVAudioSession.route = "Speaker"
        AVAudioSession.uid = "builtin"
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil)
        srv.remote("pause")
        await sleep(1.5)
        srv.remote("play")
        await sleep(3)
        within(0.08, "换回扬声器以后又对上了")
    }),
]

@MainActor func run() async {
    for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("cuven_watch_start_lat_") {
        UserDefaults.standard.removeObject(forKey: k)
    }
    let which = CommandLine.arguments.dropFirst().first ?? "all"
    let picked = Set(which.split(separator: ",").compactMap { Int($0) })
    for (num, title, body) in scenarios where num == 1 || picked.isEmpty || picked.contains(num) {
        print("\n━━ \(num). \(title) ━━")
        await body()
        if PlayerCoordinator.shared.player == nil { print("没有播放器"); exit(1) }
    }
    print("\n━━ 结果 ━━")
    check(Sim.badRates.isEmpty, "全程没有把速度改成 1 以外的值（\(Sim.badRates)）")
    print("    计数：\(Sim.counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
    print(failures.isEmpty ? "\n全部通过" : "\n没通过的 \(failures.count) 项：\n  - " + failures.joined(separator: "\n  - "))
    exit(failures.isEmpty ? 0 : 1)
}

Task { @MainActor in await run() }
RunLoop.main.run()
