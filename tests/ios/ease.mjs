// 网速撑不住原画：先换更快的线路，再看别处有没有同一部放得动的，都没有才请那台服务器压小一点。
// 播放器那几步在这里剪出来真的跑；压到多少、哪一份放得动在 tools/typecheck/src/live.swift；服务器真的压没压在 tests/live.mjs
export default ({ code, cut, ok, swift }) => {
  const pl = code('Cuven/Core/Player.swift'), watch = cut(pl, 'private func watch(_ item'), fail = cut(pl, 'private func failure(');
  ok(/if let pace = slow\?\.look\(got, at: now, gap: gap, need: ExternalPlayback\.shared\.need\(req\.path\)\) \{\s*self\.changeLineIfSlow\(pace\)/.test(watch), '等着的时候：量到的撑不住才算慢（ExternalEase.Wait）');
  ok(/slow\?\.stop\(\)\s*waitingSince = nil\s*stuckSince = nil/.test(watch), '没在等、挂起过：从头量');
  ok(/timeIntervalSince\(w\) >= 40, self\.backToOriginal\(req\)/.test(watch), '压小的那一份等了四十秒，看是不是服务器转不过来');
  const back = cut(pl, 'private func recover(');
  ok(back.indexOf('uneased(req.path)') > back.indexOf('self.healed(healID)') && back.indexOf('uneased(req.path)') < back.indexOf('self.resolve(req'), '接第三次才换回原来的：先看它自己好没好');
  ok(/if backToSlower\(req\) \{ return true \}/.test(cut(pl, 'private func alertIfPermanent(')) && /if backToSlower\(req\) \{ return \}\s*if playTwin\(/.test(cut(pl, 'private func giveUp(')) && /slower = nil/.test(cut(pl, 'func play(_ req')), '换过来的那一份打不开：先回原来那一份，再说别的');
  ok(fail.indexOf('isEased(req.path)') > 0 && fail.indexOf('uneased(req.path)') < fail.indexOf('switch kind {'), '压小的那一份放不了：换回原来的，不说放不了');
  ok(/stalls = \[\]\s*eased = 0/.test(cut(pl, 'private func begin(')), '换一部从头算');
  const group = cut(code('Cuven/UI/AccountView.swift'), 'private var playbackGroup'), own = cut(group, 'if ExternalStore.shared.servers.contains');
  ok(/account-auto-ease/.test(group) && own && !/autoEase/.test(own), '「自动降低画质」人人都有：片库的影片也用得上');
  ok(/ExternalEase\.key\) private var autoEase = true/.test(code('Cuven/UI/AccountView.swift')), '设置里默认开着');
  const playback = code('Cuven/External/ExternalPlayback.swift');
  ok(/noticeSpeed\(s\)/.test(cut(playback, 'func progress(')) && /timeIntervalSince\(slow\.at\) < 1200/.test(cut(playback, 'private func cap(')), '卡过一次只记二十分钟；放着时网好了就忘掉');
  ok(/setNotice\(Self\.lighter\)/.test(cut(pl, 'private func externalSource(')), '一打开就是压小的：加载画面上说一声');
  const body = ['private func noteStall()', 'private func stallPace()', 'private func changeLineIfSlow(', 'private func easeOff(', 'private func backToOriginal(', 'private func backToSlower(', 'private func capturePosition('].map(m => cut(pl, m).replace('private func', 'func')).join('\n');

  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalEase.swift', 'Cuven/Core/TitleText.swift'], `
    UserDefaults.standard.removeObject(forKey: ExternalEase.key)
    let store = ExternalStore.shared, still = ExternalPlayback.shared
    /// 正放着 60 Mbps 的一份，一分钟里卡了两回，放了 20 秒
    func make(_ path: String = "ext:a/f/1") -> Slow {
        (store.quick, store.copy, store.asked) = (false, nil, 0)
        (still.agrees, still.paces, still.dropped, still.fails, still.reserve, still.late, still.got, still.during) = (true, [], 0, false, false, false, nil, nil)
        let c = Slow()
        c.current = PlayRequest(path: path); c.beganPath = path; c.source = Source(external: true); c.player = Slow.P(); c.player!.t = 120
        c.stalls = twice()
        return c
    }
    /// 前两回卡：放到了哪儿、一共收了多少
    func twice(_ got: Int64? = nil) -> [(at: Date, media: Double, got: Int64?)] { [(Date(timeIntervalSinceNow: -60), 100, got), (Date(timeIntervalSinceNow: -30), 110, got)] }
    func settle(_ c: Slow) async { for _ in 0..<200 where c.reloadTask != nil { try? await Task.sleep(nanoseconds: 1_000_000) } }

    var c = make()
    c.stalls = [(Date(timeIntervalSinceNow: -200), 1, nil), (Date(timeIntervalSinceNow: -30), 110, nil)]
    c.noteStall(); same(c.reloadTask == nil, true, "两分钟里才两回：不动")
    c = make(); c.lastTimeJump = Date(); c.noteStall(); same(c.stalls.count, 2, "刚跳过位置：不算卡")

    c = make(); store.quick = true; c.noteStall(); await settle(c)
    same([c.shown, c.eased, store.asked], [1, 0, 0], "有更快的线路：换过去就好，不找别的"); same(c.fresh, [true], "从头打开")

    c = make(); c.noteStall(); await settle(c)
    same(still.paces.map { Int(($0 / 25000).rounded()) }, [100], "一分钟放了 20 秒：一秒来了三分之一")
    same([c.shown, c.eased, store.asked], [1, 1, 1], "没有更快的、别处也没有：服务器答应压，换上那一份"); same(c.resumeOverride, 120, "从卡住的这一秒起"); same([c.fresh, [c.resumePaused]], [[true], [false]], "从头打开，接着放")
    same(c.notes, ["更流畅的"], "说一声正在换"); same(c.told, 2, "量线路、问服务器以前先说网络较慢")
    // 压过了还是卡：再压一档；再卡就不动了
    c.source!.converted = true; c.recovering = false
    for n in 2...3 { c.stalls = twice(); c.noteStall(); await settle(c); c.recovering = false; same([c.shown, c.eased], [2, 2], "第 \\(n) 回") }

    c = make(); c.pausedAt = Date(); c.noteStall(); await settle(c); same(c.resumePaused, true, "这会儿人按了暂停：换上以后停着")
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); c.noteStall(); await settle(c)
    same([c.shown, still.paces.count], [0, 0], "别处有放得动的：换那一份，不麻烦服务器"); same(c.turned, ["ext:b/f/9 120.0"], "从这一秒接着放"); same(c.twinsTried, ["ext:a/f/1"], "不再换回来")
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); WatchParty.shared.phase = .watching; c.noteStall(); await settle(c); WatchParty.shared.phase = .none
    same([c.shown, store.asked], [1, 0], "一起看着：不换到别处去，只请自己这台压小")

    c = make(); still.agrees = false; c.noteStall(); await settle(c)
    same([c.shown, c.eased], [0, 2], "服务器不肯：接着放原来的，不重新打开，也不再问"); same(c.recovering, false, "没有在重连")
    c = make(); still.fails = true; c.noteStall(); await settle(c)
    same([c.shown, still.dropped, c.eased], [0, 1, 2], "答应了又打不开：换回原来的"); same(c.recovers, ["120.0"], "照断线接，位置不丢")
    c = make(); still.fails = true; still.during = { [unowned c] in c.recoverWantsPlay = false }; c.noteStall(); await settle(c)
    same([c.recovering, c.recoverWantsPlay], [true, false], "正在换的时候人按了暂停、又没换成：接上以后停着")

    // 真收了多少数得出来的，照它算：一分钟收了 240 MB，一秒 4 MB，不是照放了几秒折出来的三分之一
    c = make(); c.stalls = twice(0); still.got = 240_000_000; c.noteStall(); await settle(c)
    same(still.paces.map { Int(($0 / 100_000).rounded()) }, [40], "一秒真来了多少")
    c = make(); c.stalls = twice(0); still.got = 600_000_000; c.noteStall(); await settle(c)
    same([c.shown, c.eased, store.asked, still.paces.count], [0, 0, 0, 0], "只是这一段码率高，平均下来放得动：不换不压，真慢了还能压")
    c = make(); c.source!.converted = true; c.stalls = twice(0); still.got = 600_000_000; c.noteStall(); await settle(c)
    same(still.paces.map { Int(($0 / 25000).rounded()) }, [100], "本来就得服务器转的：转出来多大不知道，照放了几秒算")
    c = make(); still.reserve = true; c.noteStall(); await settle(c)
    same([c.shown, c.eased, store.asked, still.paces.count], [0, 0, 0, 0], "手上还攒着一截：是手机转得慢，不是网")
    // 压小的那一份，服务器转得比放的还慢
    c = make(); c.source!.converted = true; still.late = true; c.eased = 2; c.noteStall(); await settle(c)
    same([still.dropped, still.weary, c.eased, still.paces.count], [1, 1, 2, 0], "它转不过来：换回原来的，不再压一档"); same(c.recovers, ["120.0"], "位置照旧")

    // 压小的那一份放着，网好了没有
    same(ExternalEase.pace([(1_000_000, 0.5), (1_000_000, 0.5)]), nil, "才两段：不算数"); same(ExternalEase.pace([(1_000_000, 0.5), (2_000_000, 0.5), (3_000_000, 2)]), 2e6, "几段一起算")
    same(ExternalEase.pace([(900, 0.1), (900, 0.1), (1_000_000, 0.1), (1_000_000, 0.1)]), nil, "太小的段（片尾、只有声音）不算")
    same([ExternalEase.isBack(need: 1e6, pace: 1.2e6), ExternalEase.isBack(need: 1e6, pace: 1.3e6)], [false, true], "够放原画、还多三成：才算好了")
    // 真的那一段：忘掉慢的那一笔，只看放着的这一份
    let easy = Fast(), sending = Fast.Session()
    func after(_ pace: Double?, cap: Int? = 3_000_000) -> Bool { easy.slow = 1; sending.opened.stream.cap = cap; (sending.reel as! ExternalRelay).pace = pace; easy.noticeSpeed(sending); return easy.slow == nil }
    same([after(8e6), after(20e6), after(nil), after(20e6, cap: nil)], [false, true, false, false], "够快了才忘；放着的不是压小的，不管")

    // 等着的时候一眼一眼地看（五秒一眼，要 7.5 MB/s）
    func looks(_ l: [Double], need: Double? = 7.5e6) -> [Int?] {
        let t = Date(); var w = ExternalEase.Wait(1000, at: t), got: Int64 = 1000, out: [Int?] = []
        for (i, mb) in l.enumerated() { got += Int64(mb * 1e6); out.append(w.look(got, at: t.addingTimeInterval(Double(i + 1) * 5), gap: 5, need: need).map { Int($0 / 1e5) }) }
        return out
    }
    same(looks([10, 10, 10, 10]), [nil, nil, 20, nil], "一直在来、一秒才 2 MB：慢")
    same(looks([0, 0, 0, 0, 3]), [nil, nil, nil, nil, nil], "网盘二十秒才给头一个字节，刚开始来：不算慢")
    same(looks([0, 0, 3, 60, 60]), [nil, nil, nil, nil, nil], "来了就很快")
    same(looks([0, 0, 0, 2, 0, 0, 2, 0, 2]), [Int?](repeating: nil, count: 9), "转码的一段一段地来，中间在等服务器：不是网慢")
    same(looks([0, 5, 5, 5, 5]), [nil, nil, nil, 10, nil], "愣了一会儿，来得也慢：还是慢")
    same(looks([10, 10, 10, 10], need: nil), [nil, nil, nil, nil], "不知道多大、不归这里管的：不说")
    UserDefaults.standard.set(false, forKey: ExternalEase.key)
    c = make(); c.noteStall(); await settle(c); same([c.shown, c.eased, store.asked], [0, 0, 0], "设置里关了：只看线路")
    UserDefaults.standard.removeObject(forKey: ExternalEase.key)

    // 换到别处那一份，它打不开：回原来那一份，位置、后面几集都在
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); let first = c.current!; c.noteStall(); await settle(c)
    (c.beganPath, c.startedPlaying, c.resumeOverride) = ("ext:b/f/9", false, 120)
    same(c.backToSlower(PlayRequest(path: "ext:b/f/9")), true, "换回去"); same(c.began, [first], "原来那一份"); same([c.resumeOverride ?? 0, Double(c.eased)], [120, 1], "从那一秒起，还能请服务器压一回")
    same(c.twinsTried, ["ext:a/f/1", "ext:b/f/9"], "打不开的那一份不再换过去"); same(c.backToSlower(first), false, "只换回一次")
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); c.noteStall(); await settle(c); c.beganPath = "ext:b/f/9"
    same(c.backToSlower(PlayRequest(path: "ext:b/f/9")), false, "已经放起来的不算")
    // 找别处那一份的这会儿，人按了暂停
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); c.pausedAt = Date(); c.noteStall(); await settle(c)
    same([c.turned.count, c.eased, c.shown], [0, 0, 0], "停着：不换（换过去会自己放起来），接着放还卡再说")

    // 还没开播就慢（看门狗量出来的）：从要接着看的那一秒起
    c = make(); (c.startedPlaying, c.pendingSeek, c.stalls) = (false, 700, []); c.changeLineIfSlow(1e6); await settle(c)
    same([c.shown, c.eased], [1, 1], "还没开播：一样能压"); same(c.resumeOverride, 700, "从断点起")
    c = make(); (c.startedPlaying, c.stalls, c.savedAt, c.player!.t) = (false, [], ("ext:a/f/1", 700), 0); c.seekingItem = ObjectIdentifier(c.player!.currentItem!); c.changeLineIfSlow(1e6); await settle(c)
    same(c.resumeOverride, 700, "正往断点跳、还没落到：还是从断点起，不从头放")
    c = make(); c.beganPath = "ext:a/f/2"; c.changeLineIfSlow(1e6); same(c.reloadTask == nil, true, "已经在换下一部了：不为上一部忙")
    for k in 0..<3 { c = make(); if k == 0 { c.source!.precached = true } else if k == 1 { c.source!.lan = true } else { c.recovering = true }; c.changeLineIfSlow(1e6); same(c.reloadTask == nil, true, "下载好的、投在电视上的、正在重连的不动") }
  `, `struct PlayRequest: Equatable { var path: String, name = "x.mkv", part: Int? = nil, seriesPath: String? = nil, episode: Int? = nil }
enum NetworkAuto { struct P { var online = true }; struct S { var currentPath: P? = P() }; static let shared = S() }
struct Source { var external = false, precached = false, converted = false, lan = false }
struct ExternalTwin { struct Found { var twin: ExternalTwin }; var path: String }
@MainActor final class ExternalStore {
    static let shared = ExternalStore()
    var quick = false, copy: ExternalTwin.Found?, asked = 0
    func quicker(for path: String) async -> Bool { quick }
    func lighter(than path: String, name: String, series: String?, episode: Int?, pace: Double, tried: Set<String>) async -> ExternalTwin.Found? { asked += 1; return tried.contains(path) ? copy : nil }
}
@MainActor final class ExternalPlayback {
    static let shared = ExternalPlayback()
    var agrees = true, paces: [Double] = [], dropped = 0, fails = false
    /// 手上攒着的够放一阵；压小的那一份服务器转不过来、因此收掉了几回；一共收了多少；重新打开的那会儿里出的事
    var reserve = false, late = false, small = false, weary = 0, got: Int64?, during: (() -> Void)?
    func need(_ path: String) -> Double? { 7.5e6 }
    func received(_ path: String) -> Int64? { got }
    func hasReserve(_ path: String) -> Bool { reserve }
    func isLate(_ path: String) -> Bool { late }
    func isEased(_ path: String) -> Bool { small }
    func ease(_ path: String, pace: Double, at: Double) async -> Bool { paces.append(pace); return agrees }
    func uneased(_ path: String, late l: Bool = false) { dropped += 1; weary = l ? 1 : 0; late = false }
}
@MainActor final class WatchParty { enum Phase { case none, watching }; static let shared = WatchParty(); var phase = Phase.none; func holdForSystem() {} }
static func plog(_ s: String) {}
enum Perf { static func log(_ s: String) {} }
final class ExternalRelay { var pace: Double? }
@MainActor final class Fast {
    struct Stream { var cap: Int?, whole: Double? = 7.5e6 }
    struct Opened { var stream = Stream() }
    final class Session { var opened = Opened(), reel: AnyObject = ExternalRelay() }
    var slow: Int?
${cut(playback, 'private func noticeSpeed(').replace('private func', 'func')}
}
@MainActor final class Slow {
    struct T { var seconds: Double }
    final class Item {}
    final class P { var t = 0.0, currentItem: Item? = Item(); func currentTime() -> T { T(seconds: t) } }
    static let lighter = "更流畅的"
    static func code(_ e: Error) -> String { "" }
    var player: P?, current: PlayRequest?, source: Source?, beganPath: String?, controller: Int? = 1, inPiP = false
    var stalls: [(at: Date, media: Double, got: Int64?)] = [], slower: (path: String, back: PlayRequest, at: Double?)?, savedAt: (path: String, position: Double)?, seekingItem: ObjectIdentifier?, lastGoodTime: Double?, began: [PlayRequest] = [], lastTimeJump: Date?, pendingReroute: (source: Source, at: Date)?
    var reloadTask: Task<Void, Never>?, reloadGen = 0, recovering = false, gaveUp = false, startedPlaying = true, recoverWantsPlay = true
    var lineTried: String?, lineMoved = false, eased = 0, twinsTried: Set<String> = [], pendingSeek: Double?, resumeOverride: Double?, resumePaused = false, pausedAt: Date?
    var shown = 0, fresh: [Bool] = [], turned: [String] = [], recovers: [String] = [], notes: [String] = []
    func begin(_ r: PlayRequest) { began.append(r); (beganPath, eased, startedPlaying) = (r.path, 0, false) }
    func startPosition(_ r: PlayRequest) -> Double? { nil }
    func gotSoFar() -> Int64? { current.flatMap { ExternalPlayback.shared.received($0.path) } }
    func rerouteIfSlow() { changeLineIfSlow(stallPace()) }
    func reloadEnded() { reloadTask = nil }
    func reconnecting(_ s: String) { notes.append(s) }
    var told = 0
    func tellSlow() { told += 1 }
    func show(_ s: Source, _ r: PlayRequest) { shown += 1 }
    func turn(to f: ExternalTwin.Found, from r: PlayRequest, at p: Double?) { turned.append("\\(f.twin.path) \\(p ?? -1)") }
    func recover(_ why: String, error: Error? = nil, position: Double? = nil) { recovers.append("\\(position ?? -1)") }
    func resolve(_ r: PlayRequest) async throws -> Source { fresh.append(lineMoved); ExternalPlayback.shared.during?(); if ExternalPlayback.shared.fails { throw ExternalError.unreachable }; return Source(external: true, converted: true) }
${body}
}`]);
};
