// 播放器：断了网等网回来，网慢、放不了时换一份
export default ({ read, code, cut, ok, swift }) => {
  const pl = code('Cuven/Core/Player.swift'), open = s => s.replace(/private (static )?func/, '$1func');

  // ── 断网：放空了马上说，网什么时候回来什么时候接 ──
  ok(/let limit = Self\.patience\(/.test(cut(pl, 'private func watch(_ item')) && !/"播放中断"/.test(pl), '看门狗按有没有网定等多久；出错的标题是「无法……」');
  const fake = s => s.replace(/Task\.sleep\(nanoseconds:/g, 'Clock.sleep(').replace(/Date\(\)/g, 'Clock.now');
  swift.push([null, `
    let c = Waiting()
    func wait(back: Double?, close: Double? = nil, jump: Double = 1) async -> Bool {
        Clock.now = Date(timeIntervalSince1970: 0); (c.reloadGen, c.notes) = (1, [])
        Clock.jump = jump
        Clock.tick = { t in
            NetworkAuto.shared.currentPath!.online = back.map { t >= $0 } ?? false
            if let close, t >= close { c.reloadGen = 2 }
        }
        Clock.tick(0)
        return await c.waitForNetwork(gen: 1)
    }
    same(await wait(back: 0), true, "有网：不等"); same(c.notes, [], "也不说")
    same(await wait(back: 40), true, "四十秒回来"); same(c.notes, ["没网", "正在接"], "先说没网，回来了说正在接")
    same(await wait(back: 600), true, "断了十分钟，回来照样自己接上")
    same(await wait(back: nil), false, "一直没有：半小时停下来问人"); same(Int(Clock.now.timeIntervalSince1970), 1800, "等了多久")
    same(await wait(back: nil, close: 100), false, "等着的时候关掉了"); same(Int(Clock.now.timeIntervalSince1970), 100, "马上就不等")
    same(await wait(back: 5000, jump: 7200), true, "锁着屏过了两小时，醒来网已经好了：接上")

    same([Waiting.patience(started: true, converted: false, starved: false), Waiting.patience(started: false, converted: false, starved: false), Waiting.patience(started: true, converted: true, starved: false)], [20, 25, 60], "有网：照旧")
    same([Waiting.patience(started: true, converted: false, starved: true), Waiting.patience(started: false, converted: true, starved: true)], [5, 5], "没有网：不等满")
    NetworkAuto.shared.currentPath!.online = false
    let film = PlayRequest(path: "片")
    same(c.starved(film), true, "没有网，手上也没有")
    ExternalPlayback.shared.reserve = true; same(c.starved(film), true, "片库的不看那一截"); c.external = true; same(c.starved(film), false, "往前多读着的还够放"); ExternalPlayback.shared.reserve = false
    Precache.shared.full = true; same(c.starved(film), false, "整部下载好的"); Precache.shared.full = false
    ExternalStore.shared.folder = true; same(c.starved(film), false, "硬盘上的"); ExternalStore.shared.folder = false
    NetworkAuto.shared.currentPath!.online = true; same(c.starved(film), false, "有网")
  `, `struct PlayRequest { var path: String }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); struct P { var online = true }; var currentPath: P? = P() }
@MainActor final class ExternalStore { static let shared = ExternalStore(); var folder = false; func isInFolder(_ p: String) -> Bool { folder } }
@MainActor final class ExternalPlayback { static let shared = ExternalPlayback(); var reserve = false; func hasReserve(_ p: String) -> Bool { reserve } }
@MainActor final class Precache { static let shared = Precache(); struct I { var isFull: Bool }; var full = false; func item(path: String) -> I? { full ? I(isFull: true) : nil } }
/// 假的钟：睡多久就过多久，不真的等。jump：睡一下真的过了几秒（挂起过）
@MainActor enum Clock {
    static var now = Date(), jump = 1.0, tick: (Double) -> Void = { _ in }
    static func sleep(_ ns: UInt64) async throws { now += Double(ns) / 1e9 * jump; tick(now.timeIntervalSince1970) }
}
static func plog(_ s: String) {}
@MainActor final class Waiting {
    static let offline = "没网", unstable = "正在接"
    var reloadGen = 1, notes: [String] = [], external = false
    func reconnecting(_ s: String) { notes.append(s) }
${['private func waitForNetwork(', 'private func starved(', 'private static func patience('].map(m => open(fake(cut(pl, m)))).join('\n')}
}`]);

  // ── 片库影片往前存多少 ──
  const usage = code('Cuven/Core/Usage.swift');
  ok(/deepen\(item\)/.test(cut(pl, 'private func tick()')) && /s\.precached \? 0 : NetworkSpeed\.ahead\(\)/.test(cut(pl, 'private func show(_ s: Source')), '挂上时按「网络速度」，放着时再看要不要多存');
  swift.push([null, `
    typealias S = NetworkSpeed
    same([0, 80, 90, 100, 250].map { S.forwardBuffer($0) }, [10, 90, 100, 110, 110], "网越好存得越多：100% 也有数，不是交给系统")
    same([20, 80, 100].map { S.ahead(percent: $0) }, [60, 90, 110], "刚开播：至少一分钟")
    same([S.ahead(steady: 179, thrifty: false, percent: 80), S.ahead(steady: 180, thrifty: false, percent: 80), S.ahead(steady: 900, thrifty: false, percent: 100)], [90, 180, 180], "放稳了三分钟：多存")
    same([S.ahead(steady: 900, thrifty: true, percent: 80), S.ahead(steady: 900, thrifty: false, percent: 40)], [90, 60], "计费的网、自己调低了的：不多存")

    let d = Deep(), net = NetworkAuto.shared
    func s(_ seconds: Double) -> Date { Date(timeIntervalSinceNow: -seconds) }
    func now() -> Double { d.deepen(d.item); return d.item.preferredForwardBufferDuration }
    d.item.preferredForwardBufferDuration = 90; d.healthySince = s(60); same(now(), 90, "刚放一分钟")
    d.healthySince = s(300); same(now(), 180, "放稳了"); d.lastTimeJump = s(20); same(now(), 90, "刚跳过位置：放回去")
    d.lastTimeJump = s(200); same(now(), 180, "跳了以后又放稳了"); d.healthySince = nil; same(now(), 90, "停了、卡了：放回去")
    d.healthySince = s(300); _ = now(); net.currentPath!.online = false; d.healthySince = nil; same(now(), 180, "断着网：不动手上的"); net.currentPath!.online = true
    d.healthySince = s(300); net.currentPath!.metered = true; same(now(), 90, "换到蜂窝：放回去"); net.currentPath!.metered = false
    d.item.preferredForwardBufferDuration = 0; d.source!.precached = true; same(now(), 0, "从本机放的不管"); (d.source!.precached, d.source!.external) = (false, true); same(now(), 0, "自己服务器上的有另外那一截，不管")
  `, `${cut(usage, 'enum NetworkSpeed {').replace(/= current\)/g, '= 80)').replace(/percent: Int = current/g, 'percent: Int = 80')}
struct Source { var external = false, precached = false }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); struct P { var online = true, metered = false, constrained = false }; var currentPath: P? = P() }
static func plog(_ s: String) {}
@MainActor final class Deep {
    final class AVPlayerItem { var preferredForwardBufferDuration = 0.0 }
    var source: Source? = Source(), healthySince: Date?, lastTimeJump: Date?, item = AVPlayerItem()
${open(cut(pl, 'private func deepen('))}
}`]);

  // ── 网慢时先说一句，换了一份的说换到了哪儿 ──
  const loading = code('Cuven/UI/PlayerLoading.swift'), control = cut(pl, 'private func controlChanged('), turn = cut(pl, 'private func turn(to found');
  ok(/if let n = model\.notice, n != tipText \{ break \}/.test(cut(loading, 'private func rotateTips()')), '加载画面上有实话要说：马上换字，不等满两秒多');
  ok(turn.indexOf('begin(next)') < turn.indexOf('movedNotice = text') && /movedNotice = nil/.test(cut(pl, 'private func begin(')) && /finish\(\)\s*sayMoved\(\)/.test(control) && (control.match(/slowOver\(\)/g) || []).length === 2, '换一份：开播以后再说一遍；放起来了、人停下了，「网络较慢」收掉');
  swift.push([null, `
    let c = Told(), hud = PlayerReconnectHUD.shared
    c.tellSlow(); same(hud.log, ["网络较慢，正在缓冲…"], "卡着：先说一句"); c.slowOver(); c.slowOver(); same(hud.log.count, 2, "放起来了：收掉，只收一次")
    hud.log = []; c.player!.timeControlStatus = .playing; c.tellSlow(); c.player!.timeControlStatus = .waitingToPlayAtSpecifiedRate; c.startedPlaying = false; c.tellSlow(); c.startedPlaying = true; c.recovering = true; c.tellSlow(); c.recovering = false; c.inPiP = true; c.tellSlow(); c.inPiP = false
    same(hud.log, [], "放着的、还没开播的、已经在重连的、小窗里的不说")
    c.tellSlow(); c.recovering = true; c.slowOver(); same(hud.log.count, 1, "已经换成别的话了：不替它收"); c.recovering = false
    hud.log = []; c.sayMoved(); await c.settle(); same(hud.log, [], "没换过：不说")
    c.movedNotice = "已改从"; c.sayMoved(); await c.settle(); same(hud.log, ["闪 已改从"], "换过的：说一遍"); c.sayMoved(); await c.settle(); same(hud.log.count, 1, "只说一遍")
    c.movedNotice = "已改从"; c.sayMoved(); c.loadToken += 1; await c.settle(); same(hud.log.count, 1, "这会儿里又换了一部：不说了")
  `, `@MainActor final class PlayerReconnectHUD { static let shared = PlayerReconnectHUD(); var log: [String] = []; func show(_ t: String, in v: Pane) { log.append(t) }; func flash(_ t: String, in v: Pane) { log.append("闪 " + t) }; func hide() { log.append("收") } }
final class Pane { var window: Int? = 1 }
@MainActor final class Told {
    enum S { case playing, paused, waitingToPlayAtSpecifiedRate }
    final class P { var timeControlStatus = S.waitingToPlayAtSpecifiedRate }
    final class V { var viewIfLoaded: Pane? = Pane() }
    var startedPlaying = true, recovering = false, inPiP = false, slowTold = false, movedNotice: String?, loadToken = 1, player: P? = P(), controller: V? = V()
    /// 等那 0.8 秒的都轮到
    func settle() async { for _ in 0..<50 { try? await Task.sleep(nanoseconds: 1_000_000) } }
${['private func tellSlow()', 'private func slowOver()', 'private func sayMoved()'].map(m => open(cut(pl, m))).join('\n').replace(/800_000_000/, '1_000_000')}
}`]);

  // ── 片库的影片网速撑不住：先换线路，再换小一点的一份 ──
  const st = code('Cuven/Core/Stores.swift');
  ok(/if current\?\.path != req\.path \{ giveBack\(\) \}/.test(cut(pl, 'private func show(_ s: Source')) && /saveProgress\(\)\s*giveBack\(\)/.test(cut(pl, 'private func closedByUser()')) && /reroutes = 0/.test(cut(pl, 'private func begin(')) && /shrunk = false/.test(cut(pl, 'func play(_ req')), '进度记回去；换了一部从头算');
  swift.push([['Cuven/External/ExternalEase.swift', 'Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    UserDefaults.standard.removeObject(forKey: ExternalEase.key)
    let pass = PassPro.shared
    /// 两小时、36 GB（一秒 5 MB）的一份，一分钟里收了 mb MB，卡了两回；第三回这就来
    func make(_ mb: Double = 120) -> Lib {
        (pass.other, pass.asked, WatchParty.shared.phase, UIApplication.shared.applicationState) = (nil, 0, .none, .active)
        let c = Lib(); c.current = PlayRequest(path: "/片库/4K", name: "A.2160p.mkv"); c.source = Source()
        c.model!.videos = [Video(name: "A.2160p.mkv", path: "/片库/4K", size: 36_000_000_000), Video(name: "A.1080p.mkv", path: "/片库/1080", size: 10_000_000_000), Video(name: "A.1080p.REMUX.mkv", path: "/片库/原盘", size: 30_000_000_000), Video(name: "A.720p.mkv", path: "/片库/720", size: 4_000_000_000), Video(name: "A.480p.mkv", path: "/片库/没写多大"), Video(name: "A.1080p.a.mkv", path: "ext:a/f/1", size: 9_000_000_000)]
        c.model!.playback.update(WatchEntry(path: "/片库/4K", name: "A.2160p.mkv", position: 100))
        c.again(mb); return c
    }
    func stall(_ c: Lib) async { c.player!.currentItem!.got += 0; c.noteStall(); for _ in 0..<300 where c.reloadTask != nil { try? await Task.sleep(nanoseconds: 1_000_000) } }

    var c = make(); await stall(c)
    same([c.shown.map(\\.path), c.notes], [["/片库/1080"], ["更流畅的"]], "没有别的线路：一秒来 2 MB，换放得动的里规格最高的（按大小算，原盘太大；不知道多大的、自己服务器上的不要）")
    same(c.resumeOverride, 120, "从这一秒接着放"); same([c.resumePaused, c.shrunk], [false, true], "接着放，一次只换一回")
    same(c.model!.playback.entries.keys.sorted(), ["/片库/1080"], "「继续观看」只留一张")
    c.recovering = false; c.lastReroute = nil; c.again(30); await stall(c); same(c.shown.count, 1, "换过一回还卡：不再换")
    c.giveBack(); c.giveBack(); same(Set(LibraryMemory.shared.cleared), ["/片库/4K", "/片库/1080"], "挪来挪去的两笔都不算看完：「没看过」里照样找得到"); same(c.model!.playback.entries.mapValues(\\.name), ["/片库/4K": "A.2160p.mkv"], "关掉了：进度记回原来那一份，下回网好了还放它")

    c = make(); c.pausedAt = Date(); await stall(c); same(c.resumePaused, true, "这会儿停着的，换上还停着")
    c = make(340); await stall(c); same([c.shown.count, pass.asked], [0, 1], "平均下来放得动，只是这一段码率高：只看线路")
    c = make(20); await stall(c); same(c.shown.count, 0, "再小的也放不动：不换")
    c = make(); c.fails = true; await stall(c); same([c.shown.count, c.model!.playback.entries["/片库/4K"] == nil ? 1 : 0], [0, 0], "取不到那一份：接着放现在的"); same([c.recovering, c.shrunkFrom != nil], [false, false], "收干净")
    for k in 0..<5 {
        c = make()
        switch k { case 0: WatchParty.shared.phase = .watching; case 1: UserDefaults.standard.set(false, forKey: ExternalEase.key); case 2: c.source!.precached = true; case 3: c.current!.seriesPath = "/剧"; default: c.inPiP = true }
        await stall(c); same(c.shown.count, 0, "一起看着、设置里关了、本机存着的、剧集、小窗里：不换（\\(k)）"); UserDefaults.standard.removeObject(forKey: ExternalEase.key)
    }

    // 有别的线路：先换线路。换过了还是卡，才换小的
    c = make(); pass.other = "B"; await stall(c); same([c.shown.map(\\.path), [c.source!.base]], [["/片库/4K"], ["B"]], "先换线路，还是这一份"); same(c.reroutes, 1, "记一回")
    c.again(120); await stall(c); same(c.shown.last?.path, "/片库/1080", "换过线路还卡：换小的，不等五分钟")
    c = make(); c.shrunk = true
    for n in 1...4 { pass.other = "线路\\(n)"; c.lastReroute = nil; c.again(120); await stall(c) }
    same(c.reroutes, 2, "没有小的可换：线路一部也最多换两次"); same(pass.asked, 2, "往后不再问")
  `, `struct PlayRequest { var path: String, name = "x", seriesPath: String? = nil }
struct Source { var external = false, precached = false, base = "A", viaPass = false, url = "" }
typealias MediaRoute = (base: String, viaPass: Bool)
struct WatchEntry { var path: String, name: String, position: Double, updated = Date() }
struct Video { var name: String, path: String, size: Int64? = nil; var isExternal: Bool { path.hasPrefix("ext:") } }
@MainActor final class Store { var entries: [String: WatchEntry] = [:]; func entry(_ p: String) -> WatchEntry? { entries[p] }; func finish(_ p: String) { entries[p] = nil; removed[p] = 1 }; func update(_ e: WatchEntry) { entries[e.path] = e }; var removed: [String: Int64] = [:] }
@MainActor final class LibraryMemory { static let shared = LibraryMemory(); var cleared: [String] = []; func clear(_ paths: [String], _ removed: [String: Int64]) { cleared += paths.filter { removed[$0] != nil } } }
@MainActor final class AppModel {
    var videos: [Video] = [], playback = Store()
    func video(path: String) -> Video? { videos.first { $0.path == path } }
    func versions(of v: Video) -> [Video] { videos }
${cut(st, 'static func higherSpec(')}
    nonisolated static func specRank(_ n: String) -> Int { (n.contains("2160p") ? 400 : n.contains("1080p") ? 300 : n.contains("720p") ? 200 : 100) + (n.contains("REMUX") ? 1 : 0) }
}
@MainActor final class PassPro { static let shared = PassPro(); var other: String?, asked = 0; func alternateBase(excluding b: String) async -> MediaRoute { asked += 1; return (other ?? b, false) }; func markDown(base: String) {} }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var justChanged = false }
@MainActor final class ExternalPlayback { static let shared = ExternalPlayback(); func received(_ p: String) -> Int64? { nil } }
@MainActor final class WatchParty { enum Phase { case none, watching }; static let shared = WatchParty(); var phase = Phase.none }
@MainActor final class UIApplication { enum S { case active, background }; static let shared = UIApplication(); var applicationState = S.active }
@MainActor final class PlayerReconnectHUD { static let shared = PlayerReconnectHUD(); func hide() {} }
enum UsageTap { static func bytes(_ i: Lib.Item) -> Int64 { i.got } }
enum PlayerErrorText { static func code(_ e: Error) -> String { "" } }
static func plog(_ s: String) {}
@MainActor final class Lib {
    struct T { var seconds: Double }
    final class Item { var got: Int64 = 0, duration = T(seconds: 7200) }
    final class P { enum S { case playing, waiting }; var timeControlStatus = S.waiting, currentItem: Item? = Item(); func currentTime() -> T { T(seconds: 120) } }
    final class Tab { func show(_ r: PlayRequest) {} }; final class Inter { func prepare(name: String) {} }
    final class V { let tabletop = Tab(), interpolation = Inter() }
    static let lighter = "更流畅的"
    static func bufferedAhead(_ i: Item, at t: Double) -> Double { 0 }
    var model: AppModel? = AppModel(), player: P? = P(), current: PlayRequest?, source: Source?, controller: V? = V(), inPiP = false
    var stalls: [(at: Date, media: Double, got: Int64?)] = [], lastTimeJump: Date?, pendingReroute: (source: Source, at: Date)?, lastReroute: Date?, reroutes = 0, shrunk = false, shrunkFrom: (now: String, path: String, name: String)?
    var reloadTask: Task<Void, Never>?, reloadGen = 0, recovering = false, gaveUp = false, startedPlaying = true, recoverWantsPlay = true, versionsTried: Set<String> = []
    var resumeOverride: Double?, resumePaused = false, pausedAt: Date?, bypassPrecache = false, formatRetryUsed = false
    var shown: [PlayRequest] = [], notes: [String] = [], fails = false
    /// 一分钟里又卡了两回，中间收了 mb MB
    func again(_ mb: Double) { player!.currentItem!.got = Int64(mb * 1e6); stalls = [(Date(timeIntervalSinceNow: -60), 100, 0), (Date(timeIntervalSinceNow: -30), 110, 1)] }
    func changeLineIfSlow(_ p: Double?) {}
    func stallPace() -> Double? { nil }
    func capturePosition() -> Double? { 120 }
    func reloadEnded() { reloadTask = nil }
    func reconnecting(_ s: String) { notes.append(s) }
    func show(_ s: Source, _ r: PlayRequest) { shown.append(r); (source, current, player!.currentItem) = (s, r, Item()) }
    func resolve(_ r: PlayRequest, route: MediaRoute? = nil, usePrecache: Bool = true) async throws -> Source { if fails { throw URLError(.timedOut) }; return Source(base: route?.base ?? "A") }
${['private func noteStall()', 'private func gotSoFar()', 'private func ownPace()', 'private func rerouteIfSlow()', 'private func change(to', 'private func shrink(', 'private func affordable(', 'private func giveBack()'].map(m => open(cut(pl, m))).join('\n')}
}`]);

  // ── 诊断里看得到另外存着的那一截 ──
  ok(/d\.reserve = ExternalPlayback\.shared\.reserve\(path\)/.test(cut(pl, 'private func diagState(')) && /if let reserve, reserve >= 1 \{[\s\S]{0,60}text \+= L\(" · 本机另存/.test(cut(code('Cuven/Core/PlayerDiagnostics.swift'), 'private func bufferLine(')), '往前多存了几秒，写在缓冲那一行后面');

  // ── 详情页先备好：蜂窝、热点上只备 MKV ──
  const still = code('Cuven/External/ExternalPlayback.swift'), ready = cut(still, 'func ready(_ path');
  ok(!/metered/.test(ready) && /!net\.constrained/.test(ready) && /!Self\.makesEarly\(opened\.stream\.container, metered: NetworkAuto\.shared\.currentPath\?\.metered == true\)/.test(cut(still, 'private func make(')), '按流量计费的也备，备哪几种另外说；低数据模式不备');
  swift.push([null, `
    same(["mkv", "WEBM", "mp4", "mov", "avi"].map { K.makesEarly($0, metered: false) }, [true, true, true, true, false], "无线局域网")
    same(["MKV", "webm", "mp4", "mov", "ts"].map { K.makesEarly($0, metered: true) }, [true, true, false, false, false], "蜂窝、热点")
  `, `enum K {
${open(cut(still, 'private static func makesEarly('))}
}`]);

  // ── 格式放不了的，也换别处那一份 ──
  const twin = code('Cuven/External/ExternalStore+Twin.swift'), fail = cut(pl, 'private func failure(');
  ok(/backToSlower\(req\) \|\| playTwin\(req, ExternalError\.unsupported\("player"\), otherwise: \{ \[weak self\] in self\?\.closeThenAlert\(L\("无法播放"\), message\) \}\) \{ return \}\s*closeThenAlert\(/.test(fail), '播放器说格式放不了：先回换之前的、再找别处的，都没有才弹');
  ok(fail.indexOf('playTwin(') > fail.indexOf('bypassPrecache = true\n                recover("\\(why) from precache"'), '兼容、转码、绕开下载好的都试过了才换');
  swift.push([null, `
    typealias T = ExternalTwin
    same([T.helps(E.unsupported("av1")), T.isDown(E.unsupported("av1"))], [true, false], "这一份的格式放不了：换；同一台上别的版本也算"); same([T.helps(E.server(503)), T.isDown(E.server(503)), T.helps(E.server(429)), T.helps(E.refused), T.helps(nil)], [true, true, false, false, false], "别的照旧")
    func t(_ p: String, _ name: String) -> T { T(path: p, name: name) }
    let l = [t("ext:b/f/1", "A.2160p"), t("/片库/A", "A.1080p")]
    same(T.best(l, E.unsupported("x"), pace: nil), "/片库/A", "格式放不了：片库里有的先试片库的"); same(T.best(l, E.unreachable, pace: nil), "ext:b/f/1", "连不上：照画质的先后"); same(T.best(l, nil, pace: 1), "ext:b/f/1", "网慢：照放不放得动"); same(T.best([l[0]], E.unsupported("x"), pace: nil), "ext:b/f/1", "只有别的服务器上有：也试")
  `, `typealias E = ExternalError
enum ExternalError: Error { case unreachable, unplugged, unpicked, removed, fetching, notFound, noStream, refused, server(Int), unsupported(String) }
enum ExternalPath { static func isExternal(_ p: String) -> Bool { p.hasPrefix("ext:") } }
struct ExternalTwin {
    var path: String, name: String
    static func lighter(_ l: [ExternalTwin], than me: ExternalTwin, pace: Double) -> [ExternalTwin] { l }
    static func ranked(_ l: [ExternalTwin], like me: ExternalTwin) -> [ExternalTwin] { l }
    static func best(_ l: [ExternalTwin], _ error: Error?, pace: Double?) -> String? {
        let me = l[0]
${cut(twin, 'func best(_ l')}
        return best(l)?.path
    }
${cut(twin, 'static func helps(')}
${cut(twin, 'static func isDown(')}
}`]);
};
