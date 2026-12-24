// 网速撑不住原画：先换更快的线路，再看别处有没有同一部放得动的，都没有才请那台服务器压小一点。
// 播放器那几步在这里剪出来真的跑；压到多少、哪一份放得动在 tools/typecheck/src/live.swift；服务器真的压没压在 tests/live.mjs
export default ({ code, cut, ok, swift }) => {
  const pl = code('Cuven/Core/Player.swift'), watch = cut(pl, 'private func watch(_ item'), fail = cut(pl, 'private func failure(');
  ok(/took >= 12, got - f\.got >= 256 \* 1024, let need = ExternalPlayback\.shared\.need\(req\.path\), pace < need \* 0\.9/.test(watch) && /pace = max\(Double\(got - f\.got\) \/ max\(took, 1\), recent\)/.test(watch), '等着的时候：量到的撑不住才算慢，刚刚快起来的不算');
  ok(watch.indexOf('slowFrom = nil') < watch.indexOf('stuckSince = nil'), '没在等、挂起过：从头量');
  ok(fail.indexOf('isEased(req.path)') > 0 && fail.indexOf('uneased(req.path)') < fail.indexOf('switch kind {'), '压小的那一份放不了：换回原来的，不说放不了');
  ok(/stalls = \[\]\s*eased = 0/.test(cut(pl, 'private func begin(')), '换一部从头算');
  ok(/ExternalEase\.key\) private var autoEase = true/.test(code('Cuven/UI/AccountView.swift')), '设置里默认开着');
  const body = ['private func noteStall()', 'private func stallPace()', 'private func changeLineIfSlow(', 'private func easeOff('].map(m => cut(pl, m).replace('private func', 'func')).join('\n');

  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalEase.swift', 'Cuven/Core/TitleText.swift'], `
    UserDefaults.standard.removeObject(forKey: ExternalEase.key)
    let store = ExternalStore.shared, still = ExternalPlayback.shared
    /// 正放着 60 Mbps 的一份，一分钟里卡了两回，放了 20 秒
    func make(_ path: String = "ext:a/f/1") -> Slow {
        (store.quick, store.copy, store.asked) = (false, nil, 0)
        (still.agrees, still.paces, still.dropped, still.fails) = (true, [], 0, false)
        let c = Slow()
        c.current = PlayRequest(path: path); c.beganPath = path; c.source = Source(external: true); c.player = Slow.P(); c.player!.t = 120
        c.stalls = [(Date(timeIntervalSinceNow: -60), 100), (Date(timeIntervalSinceNow: -30), 110)]
        return c
    }
    func settle(_ c: Slow) async { for _ in 0..<200 where c.reloadTask != nil { try? await Task.sleep(nanoseconds: 1_000_000) } }

    var c = make()
    c.stalls = [(Date(timeIntervalSinceNow: -200), 1), (Date(timeIntervalSinceNow: -30), 110)]
    c.noteStall(); same(c.reloadTask == nil, true, "两分钟里才两回：不动")
    c = make(); c.lastTimeJump = Date(); c.noteStall(); same(c.stalls.count, 2, "刚跳过位置：不算卡")

    c = make(); store.quick = true; c.noteStall(); await settle(c)
    same([c.shown, c.eased, store.asked], [1, 0, 0], "有更快的线路：换过去就好，不找别的"); same(c.fresh, [true], "从头打开")

    c = make(); c.noteStall(); await settle(c)
    same(still.paces.map { Int(($0 / 25000).rounded()) }, [100], "一分钟放了 20 秒：一秒来了三分之一")
    same([c.shown, c.eased, store.asked], [1, 1, 1], "没有更快的、别处也没有：服务器答应压，换上那一份"); same(c.resumeOverride, 120, "从卡住的这一秒起"); same([c.fresh, [c.resumePaused]], [[true], [false]], "从头打开，接着放")
    same(c.notes, ["更流畅的"], "说一声正在换")
    // 压过了还是卡：再压一档；再卡就不动了
    c.source!.converted = true; c.recovering = false
    for n in 2...3 { c.stalls = [(Date(timeIntervalSinceNow: -60), 100), (Date(timeIntervalSinceNow: -30), 110)]; c.noteStall(); await settle(c); c.recovering = false; same([c.shown, c.eased], [2, 2], "第 \\(n) 回") }

    c = make(); c.pausedAt = Date(); c.noteStall(); await settle(c); same(c.resumePaused, true, "这会儿人按了暂停：换上以后停着")
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); c.noteStall(); await settle(c)
    same([c.shown, still.paces.count], [0, 0], "别处有放得动的：换那一份，不麻烦服务器"); same(c.turned, ["ext:b/f/9 120.0"], "从这一秒接着放"); same(c.twinsTried, ["ext:a/f/1"], "不再换回来")
    c = make(); store.copy = ExternalTwin.Found(twin: ExternalTwin(path: "ext:b/f/9")); WatchParty.shared.phase = .watching; c.noteStall(); await settle(c); WatchParty.shared.phase = .none
    same([c.shown, store.asked], [1, 0], "一起看着：不换到别处去，只请自己这台压小")

    c = make(); still.agrees = false; c.noteStall(); await settle(c)
    same([c.shown, c.eased], [0, 2], "服务器不肯：接着放原来的，不重新打开，也不再问"); same(c.recovering, false, "没有在重连")
    c = make(); still.fails = true; c.noteStall(); await settle(c)
    same([c.shown, still.dropped, c.eased], [0, 1, 2], "答应了又打不开：换回原来的"); same(c.recovers, ["120.0"], "照断线接，位置不丢")
    UserDefaults.standard.set(false, forKey: ExternalEase.key)
    c = make(); c.noteStall(); await settle(c); same([c.shown, c.eased, store.asked], [0, 0, 0], "设置里关了：只看线路")
    UserDefaults.standard.removeObject(forKey: ExternalEase.key)

    // 还没开播就慢（看门狗量出来的）：从要接着看的那一秒起
    c = make(); (c.startedPlaying, c.pendingSeek, c.stalls) = (false, 700, []); c.changeLineIfSlow(1e6); await settle(c)
    same([c.shown, c.eased], [1, 1], "还没开播：一样能压"); same(c.resumeOverride, 700, "从断点起")
    c = make(); c.beganPath = "ext:a/f/2"; c.changeLineIfSlow(1e6); same(c.reloadTask == nil, true, "已经在换下一部了：不为上一部忙")
    for k in 0..<3 { c = make(); if k == 0 { c.source!.precached = true } else if k == 1 { c.source!.lan = true } else { c.recovering = true }; c.changeLineIfSlow(1e6); same(c.reloadTask == nil, true, "下载好的、投在电视上的、正在重连的不动") }
  `, `struct PlayRequest: Equatable { var path: String, name = "x.mkv", part: Int? = nil, seriesPath: String? = nil, episode: Int? = nil }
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
    func need(_ path: String) -> Double? { 7.5e6 }
    func ease(_ path: String, pace: Double) async -> Bool { paces.append(pace); return agrees }
    func uneased(_ path: String) { dropped += 1 }
}
@MainActor final class WatchParty { enum Phase { case none, watching }; static let shared = WatchParty(); var phase = Phase.none; func holdForSystem() {} }
static func plog(_ s: String) {}
@MainActor final class Slow {
    struct T { var seconds: Double }
    final class P { var t = 0.0; func currentTime() -> T { T(seconds: t) } }
    static let lighter = "更流畅的"
    static func code(_ e: Error) -> String { "" }
    var player: P?, current: PlayRequest?, source: Source?, beganPath: String?, controller: Int? = 1, inPiP = false
    var stalls: [(at: Date, media: Double)] = [], lastTimeJump: Date?, pendingReroute: (source: Source, at: Date)?
    var reloadTask: Task<Void, Never>?, reloadGen = 0, recovering = false, gaveUp = false, startedPlaying = true, recoverWantsPlay = true
    var lineTried: String?, lineMoved = false, eased = 0, twinsTried: Set<String> = [], pendingSeek: Double?, resumeOverride: Double?, resumePaused = false, pausedAt: Date?
    var shown = 0, fresh: [Bool] = [], turned: [String] = [], recovers: [String] = [], notes: [String] = []
    func capturePosition() -> Double? { player?.t }
    func startPosition(_ r: PlayRequest) -> Double? { nil }
    func rerouteIfSlow() { changeLineIfSlow(stallPace()) }
    func reloadEnded() { reloadTask = nil }
    func reconnecting(_ s: String) { notes.append(s) }
    func show(_ s: Source, _ r: PlayRequest) { shown += 1 }
    func turn(to f: ExternalTwin.Found, from r: PlayRequest, at p: Double?) { turned.append("\\(f.twin.path) \\(p ?? -1)") }
    func recover(_ why: String, error: Error?, position: Double?) { recovers.append("\\(position ?? -1)") }
    func resolve(_ r: PlayRequest) async throws -> Source { fresh.append(lineMoved); if ExternalPlayback.shared.fails { throw ExternalError.unreachable }; return Source(external: true, converted: true) }
${body}
}`]);
};
