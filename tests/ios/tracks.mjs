// 音轨、字幕：亲手选过的一部一部记着（TrackMemory），播放器里的「跳过片头」「自动跳过片头」（PlayerSkip）
export default ({ read, code, cut, ok, swift }) => {
  const prefs = code('Cuven/Core/TrackPrefs.swift'), player = code('Cuven/Core/Player.swift'), skip = code('Cuven/UI/Player/PlayerSkip.swift'), memory = read('Cuven/Core/TrackMemory.swift');

  swift.push([null, `
    func a(_ tag: String, _ name: String = "", _ m: TrackLabel.Marks = .init()) -> TrackLabel { TrackLabel(tag: tag, name: name, audio: true, m) }
    func s(_ tag: String, _ name: String = "", _ m: TrackLabel.Marks = .init()) -> TrackLabel { TrackLabel(tag: tag, name: name, audio: false, m) }
    // 认是哪一种
    same([a("zh", "国语 · 5.1"), a("zh", "粤语"), a("yue"), a("chi", "台配"), a("cmn-TW"), a("eng"), a("und", "原声")].map(\\.lang), ["zh", "yue", "yue", "zh-TW", "zh-TW", "en", ""], "音轨的语言")
    same([s("zh-Hans"), s("zh", "繁體"), s("chi", "简体中文"), s("zh_HK"), s("zh"), s("yue-Hans"), s("zh-Hans", "粤语（简体）"), s("mul", "繁体中文 + English"), s("eng")].map(\\.lang), ["zh-Hans", "zh-Hant", "zh-Hans", "zh-Hant", "zh", "yue-Hans", "yue-Hans", "zh-Hant", "en"], "字幕的语言")
    same([a("en", "Director's Commentary"), a("en", "", .init(described: true)), a("en", "", .init(auxiliary: true)), a("en")].map(\\.kind), [.commentary, .described, .commentary, nil], "音轨：评论、口述影像")
    same([s("en", "SDH"), s("en", "", .init(hearing: true)), s("en", "", .init(forced: true)), s("en", "英语（强制）"), s("zh-Hans", "简英双语"), s("mul", "简体中文 + English"), s("en", "Success")].map(\\.kind), [.hearing, .hearing, .forced, .forced, .dual, .dual, nil], "字幕：听障、强制、双语；词里碰巧有 cc 的不算")
    // 换一集找同一种
    same(a("ja", "日语").best([a("en"), a("ja", "解说"), a("ja", "日语 · 2.0"), a("ja", "日语")]), 3, "同名的先")
    same(a("ja", "日语").best([a("en"), a("ja", "评论"), a("ja", "日语 · 2.0")]), 2, "没有同名的：同语言，不要评论")
    same(a("en", "Commentary").best([a("en", "English"), a("ja")]), nil, "选过评论音轨，这一集没有：不硬凑")
    same(a("yue").best([a("zh", "国语"), a("zh", "粤语 5.1")]), 1, "粤语")
    same(a("yue").best([a("zh", "国语")]), nil, "粤语不拿国语顶")
    same(a("und", "原声").best([a("und", "国配"), a("und", "原声")]), 1, "没写语言的只认名字")
    same(a("und").best([a("und")]), nil, "什么都没写的不认")
    same(s("zh-Hans").best([s("zh-Hant"), s("zh"), s("en")]), 1, "简体：没写简繁的也行，繁体不行")
    same(s("zh-Hans").best([s("zh-Hant"), s("en")]), nil, "只有繁体：照首选项")
    same(s("en", "SDH").best([s("en", "", .init(forced: true)), s("en")]), 1, "听障的没有：普通的")
    same(s("mul", "简体中文 + English").best([s("en"), s("zh-Hans"), s("mul", "简体中文 + 日本語")]), 2, "并成的那条")
    same(s("mul", "简体中文 + English").best([s("en"), s("zh-Hans")]), 1, "这一集凑不成双语：中文那条")
    // 记几百部
    var b = TrackBook()
    b.change(["tv1", "ext:a/tv/9"], now: 1) { $0.audio = a("ja") }
    same(b.choice(["ext:a/tv/9"])?.audio?.lang, nil, "只记在准的那个名下")
    same(b.choice(["tv1"])?.audio?.lang, "ja", "记住了")
    b.change(["ext:a/tv/9"], now: 1) { $0.off = true }
    b.change(["tv2", "ext:a/tv/9"], now: 2) { $0.audio = a("en") }
    same([b.choice(["tv2"])?.off, b.choice(["ext:a/tv/9"])?.off], [true, nil], "后来才认出编号：以前按路径记的搬过去")
    b.change(["tv1"], now: 3) { $0.audio = nil }
    same(b.choice(["tv1"]), nil, "选回首选项那条：忘掉")
    b.change([], now: 3) { $0.off = true }
    for i in 0..<400 { b.change(["m\\(i)"], now: Double(10 + i)) { $0.off = true } }
    same(b.list.count, TrackBook.limit, "最多记这么多")
    same([b.choice(["tv2"]) == nil, b.choice(["m99"]) == nil, b.choice(["m399"])?.off == true], [true, true, true], "丢最早的")
    b.change(["ext:a/7"], now: 999) { $0.off = true }
    b.drop(prefix: "ext:a/")
    same(b.choice(["ext:a/7"]), nil, "移除了那台服务器")
    let again = (try? JSONEncoder().encode(b)).flatMap { try? JSONDecoder().decode(TrackBook.self, from: $0) }
    same(again, b, "存得下、读得回")

    // 谁后说的听谁的：手动换过以后又改了首选项
    for k in [TrackPrefs.audioKey, TrackPrefs.subtitleKey] { UserDefaults.standard.removeObject(forKey: k + "_at") }
    let m = TrackMemory(); m.forgetAll()
    m.begin(["tv7"]); m.audio(a("ja")); m.subtitle(s("en"))
    m.begin(["tv7"]); same([m.current?.audio?.lang, m.current?.subtitle?.lang], ["ja", "en"], "没改过首选项：照旧")
    TrackPrefs.touch(TrackPrefs.subtitleKey)
    m.begin(["tv7"]); same([m.current?.audio?.lang, m.current?.subtitle?.lang], ["ja", nil], "后来改了首选字幕：以前手动选的字幕不算数，音轨还算")
    m.audio(a("en")); same([m.current?.audio?.lang, m.current?.subtitle?.lang], ["en", nil], "又换了一次音轨：早就作废的字幕不跟着活过来")
    m.subtitle(nil, off: true); m.begin(["tv7"]); same([m.current?.audio?.lang, m.current?.off.map { _ in "off" }], ["en", "off"], "改了首选项以后再手动换：听手动的")
    TrackPrefs.touch(TrackPrefs.audioKey); TrackPrefs.touch(TrackPrefs.subtitleKey)
    m.begin(["tv7"]); same(m.current, nil, "两样都改了：当没记过")
    m.forgetAll()
  `, `${cut(memory, 'struct TrackLabel')}
${cut(memory, 'struct TrackChoice')}
${cut(memory, 'struct TrackBook')}
${cut(memory, 'final class TrackMemory').replace(/private(\(set\))? /g, '')}
enum ExternalPath { static func file(_ s: String, _ k: String) -> String { "ext:" + s + "/" + k } }
enum TrackPrefs {
${prefs.match(/ *static let (audio|subtitle)Key = .*/g).join('\n')}
${cut(prefs, 'static func touch(')}
${cut(prefs, 'static func changed(')}
${cut(prefs, 'static func canonical(')}
${prefs.slice(prefs.indexOf('    private static let iso639_2'), prefs.indexOf('    ]\n', prefs.indexOf('    private static let iso639_2')) + 6)}
}
enum ExternalTongue {
${cut(code('Cuven/External/ExternalText.swift'), 'static func isDual(')}
}`]);

  const account = code('Cuven/UI/AccountView.swift');
  ok(/audioPref = \$0; TrackPrefs\.touch\(TrackPrefs\.audioKey\)/.test(account) && /subtitlePref = \$0; TrackPrefs\.touch\(TrackPrefs\.subtitleKey\)/.test(account), '账户页改首选项时记下时间');
  // 片库的影片也有双语：主列表带上 duo=1；旁边的 info.json、still.mp4 从不带的那个推
  const film = cut(player, 'private func hlsSource(');
  ok(/video: video, master: master\)/.test(film) && /var url = ExternalDuet\.asking\(master\)/.test(film) && /compatible\(url\)/.test(film), '片库的影片：放的主列表说了认得双语');

  // 系统、App 自己换的，一起看里换的，不当成人选的
  const watch = code('Cuven/Core/TrackWatch.swift');
  ok(/guard armed else \{ return \}/.test(watch) && /guard !isBusy\(\)/.test(watch), '放起来以后才看；重连、一起看时变了不记');
  ok(/trackWatch\.isBusy = .*recovering.*reloadTask != nil.*WatchParty\.shared\.inRoom/.test(player), '什么时候不算人选的');
  ok(/trackWatch\.stop\(flush: true\)[\s\S]{0,400}TrackMemory\.shared\.begin\(trackKeys\(req\)\)/.test(cut(player, 'private func begin(')) || cut(player, 'private func begin(').indexOf('trackWatch.stop(flush: true)') < cut(player, 'private func begin(').indexOf('TrackMemory.shared.begin('), '换集：先把上一集刚选的记完，再换到这一集名下');
  ok(/isExtra\(req\.path\)/.test(cut(player, 'private func trackKeys(')), '预告片、花絮不记');
  ok(/TrackMemory\.shared\.forgetAll\(\)/.test(cut(code('Cuven/Core/Account.swift'), 'private func clearLocal(')), '退出登录就清掉');
  ok(/TrackMemory\.shared\.forget\(server: id\)/.test(cut(code('Cuven/External/ExternalStore.swift'), 'func remove(')), '移除服务器：它的那几部不留');
  const sync = code('Cuven/Core/CloudSync.swift');
  ok(!/cuven_track_choices/.test(sync), '记着的只在这台设备上');

  // 自动跳过片头
  ok(/AppStorage\(PlayerSkip\.autoKey\) private var autoSkipIntro = false/.test(code('Cuven/UI/AccountView.swift')), '默认关着');
  const check = cut(skip, 'func check(');
  ok(/bool\(forKey: Self\.autoKey\), !WatchParty\.shared\.inRoom/.test(check) && check.indexOf('isInPictureInPicture') < check.indexOf('auto.skip'), '一起看里不自己跳；看不见「返回片头」的地方也不跳');

  // 小窗里放着、点了别的又不要了：小窗里那一部是哪种、从哪儿来的都换回来
  const begin = cut(player, 'private func begin('), drop = cut(player, 'private func cancelLoading(');
  ok(begin.indexOf('aside = (cur.path, external, source') > 0 && begin.indexOf('aside = (cur.path') < begin.indexOf('external = ExternalPath.isExternal(req.path)'), '点了别的：清掉以前先留着');
  ok(drop.indexOf('(external, source, serverConvert, bypassPrecache) = ') > 0 && drop.indexOf('trackWatch.follow(') < drop.indexOf('observe(item)') && drop.indexOf('PlayerSkip.shared.follow(') < drop.indexOf('observe(item)'), '不要了：换回来再接着看它');
  ok(/aside = nil/.test(cut(player, 'private func show(')), '换上了就不留');
  // 靠手上存着的放到片尾、那会儿没有网：下一集、下一季等网回来再问
  ok(/prefetchTask == nil, asks\(next\.path\)/.test(player) && /seasonAsked != cur\.path, asks\(cur\.path\)/.test(player), '没有网时不问，不然网回来也不再问');

  // 被别的设备遥控着：正在换片、重新接的那一会儿里说的也算数，不动手上马上要换掉的那一部
  swift.push([null, `
    let c = Remote()
    func now(_ path: String, _ s: Remote.Item.S = .readyToPlay) { c.reset(); c.current = PlayRequest(path: path); c.beganPath = path; c.player = Remote.Player(.init(s)); c.observedItem = c.player!.currentItem; c.startedPlaying = true }
    now("ext:a/1"); c.player!.timeControlStatus = .playing
    c.obey(.seek(300), from: "a"); c.obey(.pause, from: "a"); c.obey(.seek(9), from: "b")
    same([c.player!.at, c.resumeOverride], [300, nil], "放着时：跳就是跳，别的服务器说的不听"); same(c.player!.timeControlStatus, .paused, "停")
    c.obey(.toggle, from: "a"); same(c.player!.timeControlStatus, .playing, "接着放")
    // 点名了下一部，片源还没挂上
    now("ext:a/1"); (c.beganPath, c.observedItem, c.startedPlaying) = ("ext:a/2", nil, false)
    c.obey(.seek(700), from: "a"); c.obey(.resume, from: "a"); c.obey(.toggle, from: "a")
    same([c.player!.at, c.resumeOverride], [0, 700], "正在换片：上一部不动，新的从那儿放起"); same(c.player!.timeControlStatus, .paused, "上一部不出声")
    // 挂上了，还没准备好
    now("ext:a/2", .unknown); (c.startedPlaying, c.pendingSeek) = (false, 100)
    c.obey(.seek(700), from: "a"); c.obey(.pause, from: "a")
    same([c.player!.at, c.pendingSeek], [0, 700], "准备好了跳到新说的那一处"); same(c.holdPaused, false, "还没开播的不停：加载画面收不起来")
    // 正在重新接
    now("ext:a/1", .failed); (c.recovering, c.reloadTask, c.resumeOverride) = (true, Task {}, 50)
    c.obey(.seek(700), from: "a"); c.obey(.pause, from: "a")
    same([c.resumeOverride], [700], "正在重新接：接上以后从新说的那一处放"); same(c.recoverWantsPlay, false, "接上以后停着")
    c.obey(.toggle, from: "a"); same(c.recoverWantsPlay, true, "又说接着放")
    // 分成两段的，放着第二段
    now("ext:a/1p2"); c.current!.part = FilmPart(before: 3600)
    c.obey(.seek(600), from: "a"); same(c.player!.at, 600, "第二段在服务器上是另一个条目：说的就是这一段里的")
    now("ext:a/9"); (c.beganPath, c.observedItem) = ("ext:a/split", nil)
    c.obey(.seek(4000), from: "a"); same(c.resumeOverride, nil, "还不知道从哪一段放起的不管")
    MaintenanceLock.shared.isUp = true
    now("ext:a/1"); c.player!.timeControlStatus = .playing
    c.obey(.pause, from: "a"); same(c.player!.timeControlStatus, .playing, "整屏锁着：遥控不听")
    MaintenanceLock.shared.isUp = false

    // 自己的另一台 Cuven Max 遥控：说的是第几次播放；问它放到哪儿了
    now("/ram/一.mkv"); c.player!.timeControlStatus = .playing; c.remoteSeek = nil
    c.obey(.pause, turn: 4); same(c.player!.timeControlStatus, .playing, "说的是上一次的：不听"); c.obey(.pause, turn: 5); same(c.player!.timeControlStatus, .paused, "这一次的：停")
    c.current!.seriesPath = "/tv/剧"; c.current!.episode = 3
    same(c.showing, Remote.Showing(path: "/ram/一.mkv", series: "/tv/剧", episode: 3, at: 40, length: 7200, isPaused: true, turn: 5), "放着什么、到哪儿、停没停")
    // 放着放着换成了规格低一点的那个文件：还是这一部，照样遥控得动
    c.current!.path = "/ram/一.1080p.mkv"; same([c.showing?.path, c.showing.map { String(Int($0.at)) }], ["/ram/一.mkv", "40"], "还说是叫它放的那一部，时间对得上"); c.player!.timeControlStatus = .playing; c.obey(.pause, turn: 5); same(c.player!.timeControlStatus, .paused, "也停得住"); c.current!.path = "/ram/一.mkv"
    c.kept = 41; c.obey(.seek(900), turn: 5); same(c.showing?.at, 900, "刚跳：还没落到也说要去的那一处")
    c.player!.land?(true); try? await Task.sleep(nanoseconds: 30_000_000); same(c.showing?.at, 41, "落到了：播放器说在哪儿就是哪儿")
    (c.recovering, c.recoverWantsPlay) = (true, true); same(c.showing?.isPaused, false, "正在重新接、接上会接着放的不算停着"); (c.recovering, c.gaveUp) = (false, true)
    same([c.showing?.isFailed, c.showing?.isStarting], [true, false], "打不开、正问着人"); c.gaveUp = false
    // 自己接了下一集：片源还没挂上，手上的还是上一集
    (c.beganPath, c.beganAs, c.startedPlaying, c.observedItem) = ("/ram/2", ("/tv/剧", 4), false, nil)
    same(c.showing, Remote.Showing(path: "/ram/2", series: "/tv/剧", episode: 4, at: 77, isStarting: true, turn: 5), "正在打开下一集：是哪一集、会从哪儿起；还是这一次播放")
    c.resumeOverride = 12; same(c.showing?.at, 12, "叫它从哪儿起就说哪儿"); c.partStart = ("/ram/2", 0); same(c.showing?.isPart, true, "分成几段的")
    // 小窗里放着别的、正在打开这一部时叫停：这一部不要了，不是去停小窗里的
    c.inPiP = true; c.player!.timeControlStatus = .playing; c.obey(.stop, turn: 5); same(c.cancelled, 1, "小窗里放着别的：不要正在打开的这一部"); ok(c.holdPaused && c.player!.timeControlStatus == .paused, "已经挂上的也不会自己放起来"); (c.inPiP, c.holdPaused) = (false, false)
    let vc = Remote.Screen(); (c.controller, vc.presentingViewController, vc.isBeingPresented) = (vc, 1, true); c.obey(.stop, turn: 5); same(vc.dismissed, 0, "正弹出来：这会儿收，系统当没听见"); vc.isBeingPresented = false; try? await Task.sleep(nanoseconds: 700_000_000); same(vc.dismissed, 1, "弹好了再收"); c.obey(.stop, turn: 5); same(vc.dismissed, 2, "平时马上收"); c.controller = nil
    c.beganPath = nil; same(c.showing, nil, "什么都没开着")
  `, `struct FilmPart { var before: Double }
struct PlayRequest { var path: String, part: FilmPart? = nil, seriesPath: String? = nil, episode: Int? = nil }
enum EmbyClient { enum RemoteOrder { case pause, resume, toggle, stop, seek(Double) } }
enum ExternalPath { static func server(of p: String) -> String? { p.hasPrefix("ext:") ? String(p.dropFirst(4).prefix { $0 != "/" }) : nil } }
@MainActor final class ExternalStore { static let shared = ExternalStore(); func isSplit(_ p: String) -> Bool { p.hasSuffix("split") } }
@MainActor final class WatchParty { static let shared = WatchParty(); var inRoom = false }
@MainActor final class MaintenanceLock { static let shared = MaintenanceLock(); var isUp = false }
struct CMTime { static let zero = CMTime(seconds: 0, preferredTimescale: 1); var seconds: Double; init(seconds: Double, preferredTimescale: Int32) { self.seconds = seconds } }
@MainActor final class Remote {
    final class Item { enum S { case unknown, readyToPlay, failed }; var status: S, duration = CMTime(seconds: 7200, preferredTimescale: 1); init(_ s: S) { status = s } }
    @MainActor final class Player {
        enum S { case paused, playing }
        var currentItem: Item?, timeControlStatus = S.paused, at = 0.0, land: (@Sendable (Bool) -> Void)?
        init(_ i: Item) { currentItem = i }
        func play() { timeControlStatus = .playing }
        func pause() { timeControlStatus = .paused }
        func seek(to t: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: @escaping @Sendable (Bool) -> Void) { at = t.seconds; land = completionHandler }
    }
    final class Screen { var presentingViewController: Int?, isBeingPresented = false, dismissed = 0; func dismiss(animated: Bool) { dismissed += 1 } }
    var inPiP = false, cancelled = 0
    func cancelLoading() { cancelled += 1 }
    var player: Player?, controller: Screen?, current: PlayRequest?, beganPath: String?, observedItem: Item?, reloadTask: Task<Void, Never>?
    var gaveUp = false, startedPlaying = false, recovering = false, recoverWantsPlay = true, holdPaused = false, pendingSeek: Double?, resumeOverride: Double?
    func reset() { (reloadTask, recovering, recoverWantsPlay, holdPaused, pendingSeek, resumeOverride) = (nil, false, true, false, nil, nil) }
    func saveProgress() {}
    func plog(_ s: String) {}
    var turnNumber = 5, remoteSeek: Double?, partStart: (path: String, at: Double)?, beganAs: (series: String?, episode: Int?) = (nil, nil), kept: Double? = 40, model: Model? = Model()
    @MainActor final class Model { @MainActor final class P { func resumePosition(_ p: String) -> Double? { p.hasSuffix("2") ? 77 : nil } }; let playback = P() }
    func capturePosition() -> Double? { kept }
${cut(player, 'struct Showing')}
${cut(player, 'var showing: Showing?')}
${cut(player, 'func obey(_ o: EmbyClient.RemoteOrder, from')}
${cut(player, 'func obey(_ o: EmbyClient.RemoteOrder, turn')}
${cut(player, 'private func carry(').replace('private func', 'func')}
}`]);
  const summon = cut(player, 'func summoned(');
  ok(summon.indexOf('resumeOverride = e.position') > summon.indexOf('resume(e, model: model)'), '叫它放的就是手上这一部：从说的那一处放，不被现在的位置盖掉');
  ok(/onFetching = \{ \[weak self\] path, on in\s*guard let self, self\.beganPath == path/.test(player), '头一次打开、片源还没挂上时，也说正在下载到此设备');
};
