// 观看进度：追剧看完一集不丢、换了文件接得上、停着的旧播放器不盖掉新的、放着时也写上云端
export default ({ read, code, cut, ok, swift }) => {
  const st = code('Cuven/Core/Stores.swift'), pl = code('Cuven/Core/Player.swift'), cs = code('Cuven/Core/CloudSync.swift');
  const web = code('Cuven/UI/WebDetail.swift'), panel = code('Cuven/UI/Player/PlayerPanelData.swift');
  const plain = s => s.replace(/@ObservationIgnored /g, '');

  ok(/override var player: AVPlayer\? \{ didSet \{ followRemote\(\) \} \}/.test(pl) && /handedOff: player == nil/.test(pl) && /func attach\(_ p: AVPlayer\) \{[\s\S]*?followRemote\(\)\s*\}/.test(pl),
    '半折面板、3D 模式拿走播放器的那一段：耳机、控制中心的播放键有人接');
  // 界面上「继续观看」的几处都过一遍片库（片库里没有了的不列）
  for (const f of ['Cuven/UI/HomeView.swift', 'Cuven/UI/ShelfView.swift', 'Cuven/UI/Player/PlayerPanelData.swift'])
    ok(!/playback\.continueWatching/.test(code(f)) && /model\.continueWatching/.test(code(f)), f + '：继续观看只列片库里还有的');
  ok(/func pauseForMaintenance\(\) \{[^}]*LivePlayback\.shared\.hush\(\)\s*ShortPlayback\.shared\.hush\(\)/.test(pl), '去一起看、维护屏盖上来：直播、短剧也停');
  ok(/if tapped \|\| !inPiP \{ PlayerLoadingOverlay\.shared\.show/.test(cut(pl, 'private func begin(')) && /begin\(req, tapped: true\)/.test(cut(pl, 'func play(_ req: PlayRequest, model: AppModel)')),
    '画中画里自己接下一集不盖加载画面；人点的照盖');
  ok(/model\.appBecameActive\(\)/.test(code('Cuven/App/CuvenApp.swift')), '回到前台：隔了一阵就重取片库');
  ok(/model\.episodeInfo\(path/.test(web) && /model\.episodeInfo\(sp\)/.test(panel) && /let n = mine \? s\?\.season \?\? 1 : max\(1, s\?\.season \?\? 1\)/.test(cut(code('Cuven/External/ExternalStore.swift'), 'func episodeInfo(_ seriesPath: String, tmdb:')),
    '没写第几季的剧：按第 1 季取集名，不是特别篇');

  const model = `
struct WatchEntry: Equatable {
    var path: String, name = "", title = "", subtitle: String? = nil, artwork: String? = nil
    var position: Double, duration: Double, updated: Date, seriesPath: String? = nil, episode: Int? = nil, queued: Bool? = nil, hidden: Bool? = nil
    var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 }
    var remaining: Double { max(0, duration - position) }
}
enum DemoData { static let enabled = false }
struct Video { var path: String; var name: String { path.split(separator: "/").last.map(String.init) ?? path } }
struct Series { var path: String, season: Int? = nil }
struct EpisodeFile { var path: String; var ep: Int?; var last: Int? = nil, label: String? = nil, state: ExternalState? = nil, runtime: Int? = nil
    var name: String { path }
    var text: String? { nil }
    var isExternal: Bool { ExternalPath.isExternal(path) } }
enum ExternalMark { ${(/static func time\(_ iso: String\?\)[^\n]*/.exec(read('Cuven/External/EmbyClient+State.swift')) || [''])[0]} }
@MainActor final class WidgetExport { static let shared = WidgetExport(); func schedule() {} }
@MainActor final class CloudSync { enum N { case progress }; static let shared = CloudSync(); var n = 0; func touch(_ x: N) { n += 1 } }
${cut(cs, 'enum CloudClock {')}
${cut(st, 'enum LibMoves {')}
${cut(st, 'struct LibraryNow {')}
${cut(read('Cuven/Core/FileName.swift'), 'enum AutoTag {')}
@MainActor ${plain(cut(st, 'final class PlaybackStore {'))
    .replace(cut(st, 'func cloudDoc() -> ProgressDoc'), '').replace(cut(st, 'func applyCloud(_ doc: ProgressDoc)'), '')
    .replace(/extension Encodable/, '')
    .replace(cut(st, 'private func persist('), 'private func persist(upload: Bool = true) { if upload { CloudSync.shared.touch(.progress) } }')
    .replace(/if let data = UserDefaults[\s\S]*?\n        \}\n        if let d = UserDefaults[\s\S]*?\n        \}/, '')
    .replace(cut(st, 'private func saveRemoved() {'), 'private func saveRemoved() {}')}
`;
  const nextUp = cut(web, 'fileprivate static func nextUp(').replace('fileprivate ', '') + '\n' + ['playLabel', 'resumeLabel', 'replayLabel'].map(f => cut(web, `private static func ${f}(`)).join('\n');
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    let S = "/ram/剧.S01", t0 = Date(timeIntervalSince1970: 1_780_000_000)
    func ep(_ n: Int, _ pos: Double, _ dur: Double = 2700, at: Double) -> WatchEntry {
        WatchEntry(path: "\\(S)/E\\(n).mkv", subtitle: "第 \\(n) 集", position: pos, duration: dur, updated: t0.addingTimeInterval(at), seriesPath: S, episode: n)
    }
    func plan(_ n: Int) -> WatchEntry { ep(n, 0, 0, at: 0) }
    let files = (1...6).map { (n: Int) -> EpisodeFile in EpisodeFile(path: "\\(S)/E\\(n).mkv", ep: n) }
    func label(_ p: PlaybackStore) -> String { nextUp(files: files, playback: p, seriesPath: S)!.label }

    // 看到片尾就关掉
    let a = PlaybackStore()
    for n in 1...5 { a.watched(ep(n, 2600, at: Double(n) * 100), next: plan(n + 1)) }
    same(label(a), "播放第 6 集", "看完第 5 集就关掉：详情页接着第 6 集")
    same(a.continueWatching.map(\\.path), ["\\(S)/E6.mkv"], "继续观看里是第 6 集，不是整部剧没了")
    same(a.resumePosition("\\(S)/E6.mkv"), nil, "没放过的从头放")
    same(a.entry("\\(S)/E5.mkv")!.fraction >= 0.9, true, "看完的那一集写「已看」")
    // 没有排上下一集的（从主页点进来、分集列表还没回来）
    let b = PlaybackStore()
    b.watched(ep(5, 2700, at: 1), next: nil)
    same(label(b), "播放第 6 集", "不知道后面是哪一集：详情页照样知道")
    same(b.continueWatching.count, 0, "继续观看里没有放得出来的就不列")
    // 前面有一集没看完、后面几集看完了
    let c = PlaybackStore()
    c.update(ep(2, 1080, at: 1)); for n in 3...5 { c.watched(ep(n, 2700, at: Double(n)), next: plan(n + 1)) }
    same(label(c), "播放第 6 集", "第 2 集没看完、第 3 到 5 集看完了：接着第 6 集")
    // 看到最后一集
    let d = PlaybackStore()
    d.watched(ep(6, 2700, at: 1), next: nil)
    same(label(d), "重看第 6 集", "全看完了：重看")
    same(d.continueWatching.count, 0, "全看完了不再列")
    // 下一集以前看过一截：从那儿接着；以前看完过的：重新来
    let e = PlaybackStore()
    e.update(ep(6, 900, at: 1)); e.watched(ep(5, 2700, at: 10), next: plan(6))
    same(e.resumePosition("\\(S)/E6.mkv"), 900, "下一集以前看过一截的位置还在")
    same(label(e), "继续播放第 6 集", "写「继续播放」")
    let f = PlaybackStore()
    f.watched(ep(4, 2700, at: 1), next: nil); f.watched(ep(3, 2700, at: 5), next: plan(4))
    same(label(f), "播放第 4 集", "从头再看一遍：看完第 3 集接着第 4 集，不跳到第 5 集")
    let u = PlaybackStore()
    u.update(ep(5, 2690, at: 1)); same(label(u), "播放第 6 集", "剧集看到头的留着，不当电影清掉")
    // 从片尾拖回去接着看
    let g = PlaybackStore()
    g.watched(ep(5, 2690, at: 1), next: plan(6)); g.update(ep(5, 1300, at: 9))
    same(label(g), "继续播放第 5 集", "从片尾拖回去看：还是这一集")
    // 刚点开几秒
    let h = PlaybackStore()
    h.update(ep(1, 8, at: 1))
    same(h.continueWatching.count, 0, "第一集只看了几秒：不列（和以前一样）")
    same(label(h), "播放第 1 集", "只看了几秒：写「播放」")
    // 电影照旧：看完就清掉
    let m = PlaybackStore()
    m.update(WatchEntry(path: "/ram/甲.mkv", position: 3000, duration: 7200, updated: t0)); same(m.continueWatching.count, 1, "电影看到一半：列")
    m.update(WatchEntry(path: "/ram/甲.mkv", position: 7000, duration: 7200, updated: t0)); same(m.entries.count, 0, "电影看完：清掉")
    ok(m.removed["/ram/甲.mkv"] != nil, "电影看完：记一笔，别的设备不复活")
    // 看完了又重看：那一笔作废
    m.update(WatchEntry(path: "/ram/甲.mkv", position: 100, duration: 7200, updated: t0)); same(m.removed.count, 0, "重看：那一笔作废")

    // 片库换了文件
    let lib = [Video(path: "/ram2/甲.2160p.mkv"), Video(path: "/ram/乙.mkv")]
    func movie(_ p: String, _ pos: Double, _ at: Double) -> WatchEntry { WatchEntry(path: p, position: pos, duration: 7200, updated: t0.addingTimeInterval(at)) }
    let r = PlaybackStore()
    r.update(movie("/ram/甲.1080p.mkv", 2880, 1))
    r.relink(videos: lib, series: [])
    same(r.continueWatching.map(\\.path), ["/ram/甲.1080p.mkv"], "认不出换成了哪一份：不动")
    r.relink(videos: lib, series: [], moves: ["/ram/甲.1080p.mkv": "/ram2/甲.2160p.mkv"])
    same(r.resumePosition("/ram2/甲.2160p.mkv"), 2880, "服务器说换成了哪一份：从 48 分接着放")
    let r2 = PlaybackStore()
    r2.update(movie("/ram/甲.1080p.mkv", 2880, 1))
    r2.relink(videos: lib, series: [], twin: { $0 == "/ram/甲.1080p.mkv" ? "/ram2/甲.2160p.mkv" : nil })
    same(r2.entries.keys.sorted(), ["/ram2/甲.2160p.mkv"], "服务器没记的：按同一部片接上")
    let r3 = PlaybackStore()
    r3.update(movie("/ram/甲.1080p.mkv", 600, 1)); r3.update(movie("/ram2/甲.2160p.mkv", 4000, 50))
    r3.relink(videos: lib, series: [], moves: ["/ram/甲.1080p.mkv": "/ram2/甲.2160p.mkv"])
    same(r3.resumePosition("/ram2/甲.2160p.mkv"), 4000, "两份都看过：听看得晚的那一份")
    let r4 = PlaybackStore()
    r4.update(movie("/ram/甲.1080p.mkv", 600, 1)); r4.update(movie("/ram2/甲.2160p.mkv", 4000, 50)); r4.finish("/ram2/甲.2160p.mkv")
    r4.relink(videos: lib, series: [], moves: ["/ram/甲.1080p.mkv": "/ram2/甲.2160p.mkv"])
    same(r4.entries.count, 0, "新的那一份后来已经看完了：旧位置不冒出来")
    let r5 = PlaybackStore()
    r5.update(ep(3, 900, at: 5))
    r5.relink(videos: lib, series: [Series(path: "/ram2/剧.S01.4K")], moves: ["\\(S)/E3.mkv": "/ram2/剧.S01.4K/E3.mkv"])
    same(r5.entry("/ram2/剧.S01.4K/E3.mkv")?.seriesPath, "/ram2/剧.S01.4K", "剧集：这一集接到留下的那一季上")

    // 观看状态和服务器互通：拉回来的、从「继续观看」拿掉的、详情页用哪一边的
    let X = ExternalPath.season("nas", "9", 1), touched = CloudSync.shared.n
    func ext(_ i: String, _ n: Int?, _ pos: Double, _ dur: Double = 2700, at: Double, queued: Bool? = nil) -> WatchEntry {
        WatchEntry(path: "ext:nas/\\(i)", position: pos, duration: dur, updated: t0.addingTimeInterval(at), seriesPath: n == nil ? nil : X, episode: n, queued: queued)
    }
    func iso(_ at: Double) -> String { ISO8601DateFormatter().string(from: t0.addingTimeInterval(at)) }
    let q = PlaybackStore()
    q.absorb([ext("12", 2, 0, 0, at: 5, queued: true)], dropping: [])
    same(q.continueWatching.map(\\.path), ["ext:nas/12"], "服务器排好的下一集：只有这一条、位置是 0 也列")
    q.absorb([ext("50", nil, 900, 6000, at: 9)], dropping: ["ext:nas/12"])
    same(q.continueWatching.map(\\.path), ["ext:nas/50"], "拉回来的电影列，去掉的不列")
    q.hide(["ext:nas/50"])
    same(q.continueWatching.count, 0, "拿掉的不列"); same(q.resumePosition("ext:nas/50"), 900, "位置还在，详情页接着放")
    q.update(ext("50", nil, 950, 6000, at: 20)); same(q.continueWatching.count, 1, "又放了：回来")
    same(CloudSync.shared.n, touched, "这几步都不叫云同步")
    let two = PlaybackStore()
    two.absorb([ext("11", 1, 900, at: 1), ext("12", 2, 0, 0, at: 5, queued: true)], dropping: []); two.hide(["ext:nas/12"])
    same(two.continueWatching.count, 0, "一部剧拿掉了：前面那一集不冒出来顶替")

    func far(_ n: Int, _ s: ExternalState? = nil) -> EpisodeFile { EpisodeFile(path: "ext:nas/2\\(n)", ep: n, state: s, runtime: 45) }
    func next(_ l: [EpisodeFile], _ p: PlaybackStore) -> SeriesNextUp { nextUp(files: l, playback: p, seriesPath: X)! }
    let none = PlaybackStore(), seen = (1...4).map { far($0, $0 < 3 ? ExternalState(played: true, at: iso(Double($0))) : nil) }
    same(next(seen, none).label, "播放第 3 集", "在别处看完前两集：接着第 3 集")
    let half = [far(1, ExternalState(played: true, at: iso(1))), far(2, ExternalState(played: true, position: 600, at: iso(9))), far(3)]
    same(next(half, none).label, "继续播放第 2 集", "在别处看到一半（重看，也写着已看）：接着放"); ok(next(half, none).resumable, "有「从头播放」")
    let mine = PlaybackStore()
    mine.update(ext("23", 3, 700, at: 50)); same(next(half, mine).label, "继续播放第 3 集", "本机后看的：听本机")
    mine.update(ext("23", 3, 700, at: 5)); same(next(half, mine).label, "继续播放第 2 集", "别处后看的：听服务器")
    let other = PlaybackStore()
    other.absorb([ext("72", 2, 800, at: 50)], dropping: []); same(next([far(1), far(2), far(3)], other).label, "继续播放第 2 集", "同一集另一个版本的编号：按集号对")
    let all = (1...3).map { far($0, ExternalState(played: true, at: iso(7))) }
    same(next(all, none).label, "重看第 3 集", "一整季一起标成已看")
    var dated = far(2); dated.label = "2026-12-01"
    ok(other.mark(dated, of: X) == nil, "没写集号的：那个号是编的，不按它对")
  `, `${model}
struct SeriesNextUp { var path: String, label: String, resumable: Bool }
@MainActor ${nextUp}`]);

  // 「想看」跟着换；点了放不出来的那一部换成留下的那一份
  const wl = cut(st, 'final class WatchlistStore {');
  swift.push([null, `
    let w = WatchlistStore()
    w.items = [.init(key: "/ram/甲.1080p.mkv", kind: .movie), .init(key: "/ram/剧.S01", kind: .series), .init(key: "/ram/乙.mkv", kind: .movie), .init(key: "/ram2/甲.2160p.mkv", kind: .movie)]
    w.relink(videos: [Video(path: "/ram2/甲.2160p.mkv"), Video(path: "/ram/乙.mkv")], series: [Series(path: "/ram2/剧.S01.4K")],
             moves: ["/ram/甲.1080p.mkv": "/ram2/甲.2160p.mkv", "/ram/剧.S01/E3.mkv": "/ram2/剧.S01.4K/E3.mkv"])
    same(w.items.map(\\.key), ["/ram2/甲.2160p.mkv", "/ram2/剧.S01.4K", "/ram/乙.mkv"], "片单接到新的那一份上；两份都加过的只留一条")
    ok(w.removed["/ram/甲.1080p.mkv"] != nil && w.removed["/ram/剧.S01"] != nil, "旧的记一笔，别的设备上的不回来")

    let code = LibraryNow(videos: [Video(path: "/ram/甲.[auto-m550-r13].mkv")], series: [Series(path: "/ram/剧.[auto-tv9s2-r14]#S2")], moves: [:], twin: nil)
    same(code.movie("/auto/甲.[auto-m550-r13].mkv"), "/ram/甲.[auto-m550-r13].mkv", "带追踪码的挪了地方：照追踪码认")
    same(code.movie("/ram/甲.[auto-m550-r13].mkv"), nil, "还在原地：不动")
    let e = code.episode("/auto/剧.[auto-tv9s2-r14]/E1.mkv", in: "/auto/剧.[auto-tv9s2-r14]")
    same(e?.path, "/ram/剧.[auto-tv9s2-r14]/E1.mkv", "整季挪了地方：文件名照旧"); same(e?.season, "/ram/剧.[auto-tv9s2-r14]#S2", "季也跟着")
    same(code.movie("/ram/别的.mkv"), nil, "认不出的不动")

    let m = AppModel()
    m.after = { m in m.videos = [Video(path: "/ram2/甲.2160p.mkv")]; m.libMoves = ["/ram/甲.1080p.mkv": "/ram2/甲.2160p.mkv"]
        m.series = [Series(path: "/ram2/剧.S01.4K"), Series(path: "/ram/季还在")] }
    let film = await m.replaced(PlayRequest(path: "/ram/甲.1080p.mkv", name: "甲.1080p.mkv", title: "甲"))
    same(film?.path, "/ram2/甲.2160p.mkv", "电影换了一份：接着放留下的那一份"); same(film?.name, "甲.2160p.mkv", "文件名也换（判断格式、兼容都看它）")
    let none = await m.replaced(PlayRequest(path: "/ram/丙.mkv", name: "丙.mkv", title: "丙")); same(none?.path, nil, "真没有了：说一声")
    let stale = await m.replaced(PlayRequest(path: "/ram2/甲.2160p.mkv", name: "", title: "")); same(stale?.path, nil, "列表里还写着、文件却没了：不会转圈")
    APIClient.shared.files = ["/ram2/剧.S01.4K": [3, 2, 1].map { (n: Int) -> EpisodeFile in EpisodeFile(path: "/ram2/剧.S01.4K/E\\(n).mkv", name: "E\\(n).mkv", ep: n) },
                              "/ram/季还在": [EpisodeFile(path: "/ram/季还在/E2.新.mkv", name: "E2.新.mkv", ep: 2)]]
    m.after = { m in m.libMoves["/ram/剧.S01/E2.mkv"] = "/ram2/剧.S01.4K/E2.mkv" }
    let ep = await m.replaced(PlayRequest(path: "/ram/剧.S01/E2.mkv", name: "E2.mkv", title: "剧", seriesPath: "/ram/剧.S01", episode: 2))
    same(ep?.path, "/ram2/剧.S01.4K/E2.mkv", "剧集换了一季：还是这一集"); same(ep?.queue.map(\\.path), ["/ram2/剧.S01.4K/E3.mkv"], "后面几集也排上新的"); same(ep?.subtitle, "第 2 集", "集号")
    let one = await m.replaced(PlayRequest(path: "/ram/季还在/E2.mkv", name: "E2.mkv", title: "剧", seriesPath: "/ram/季还在", episode: 2))
    same(one?.path, "/ram/季还在/E2.新.mkv", "季还在、只有这一集换了文件：按集号找")
    let last = await m.replaced(PlayRequest(path: "/ram/季还在/E2.新.mkv", name: "", title: "", seriesPath: "/ram/季还在", episode: 2)); same(last?.path, nil, "新文件也没了：不来回跳")
  `, `
struct Video { var path: String; var name: String { path.split(separator: "/").last.map(String.init) ?? path } }
struct Series { var path: String }
struct EpisodeFile { var path: String, name: String, ep: Int?, last: Int? = nil, label: String? = nil
${cut(read('Cuven/Core/Models.swift'), 'var text: String? { label')}}
struct PlayRequest { var path: String, name: String, title: String, subtitle: String? = nil, artwork: String? = nil, seriesPath: String? = nil, episode: Int? = nil, queue: [PlayRequest] = [] }
struct WatchItem { enum Kind { case movie, series }; var key: String, kind: Kind }
@MainActor final class APIClient { static let shared = APIClient(); var files: [String: [EpisodeFile]] = [:]; func episodes(seriesPath: String) async throws -> [EpisodeFile] { files[seriesPath] ?? [] } }
${cut(cs, 'enum CloudClock {')}
${cut(st, 'enum LibMoves {')}
${cut(st, 'struct LibraryNow {')}
${cut(read('Cuven/Core/FileName.swift'), 'enum AutoTag {')}
@MainActor final class WatchlistStore { var items: [WatchItem] = [], removed: [String: Int64] = [:]
    func saveRemoved() {}
    func save() {}
${cut(wl, 'func relink(videos: [Video]')}
}
@MainActor final class AppModel {
    var videos: [Video] = [], series: [Series] = [], libMoves: [String: String] = [:], after: (AppModel) -> Void = { _ in }
    var ownVideos: [Video] { videos }
    var ownSeries: [Series] { series }
    func refreshLibrary() async { after(self) }
    func refreshSeries() async {}
    func twin(_ p: String) -> String? { nil }
    func video(path: String) -> Video? { videos.first { $0.path == path } }
${cut(st, 'func replaced(_ req: PlayRequest)')}
}`]);
  const res = cut(pl, 'private func resolve(_ req: PlayRequest');
  ok(/r\.status == 404, r\.info\?\.error == "moved" \{[\s\S]{0,260}throw PlayError\.removed/.test(res) && res.indexOf('error == "moved"') < res.indexOf('if isMKV { return await hlsSource'),
    '服务器说文件不在片库里了：不当成网络不好去重试');
  ok(/case \.removed = e \{ replace\(req\); return true \}/.test(cut(pl, 'private func alertIfPermanent(')) && /self\.play\(now, model: model\)\s*\(self\.resumeOverride, self\.turnNumber\) = \(position, turn\)/.test(cut(pl, 'private func replace(')),
    '换成了哪一份就接着放哪一份，位置照旧');

  // 自己服务器上的那一份打不开，换到别处去放：没开播的才换，原来那几套恢复照旧（怎么挑在 tests/live.mjs）
  const twin = cut(pl, 'private func playTwin(');
  ok(/guard external, !startedPlaying, req\.part == nil, WatchParty\.shared\.phase != \.watching, ExternalTwin\.helps\(error\)/.test(twin) && /self\.turn\(to: found, from: req, at: position\)/.test(twin) && /resumeOverride = position\s*begin\(next\)/.test(cut(pl, 'private func turn(to found')), '开播以后、一起看、服务器不让放的不换；换了从原来的位置接着放');
  ok(/if playTwin\(/.test(cut(pl, 'private func giveUp(')) && !/playTwin/.test(cut(pl, 'private func recover(')), '能恢复的先恢复，不行了才换');

  // 播放器：记进度的那几步
  const player = ['private func saveProgress()', 'private func entry(_ req', 'private func nextEntry(', 'private func finished()'].map(m => cut(pl, m).replace('private func', 'func')).join('\n');
  swift.push([null, `
    func req(_ n: Int, _ rest: Int = 6) -> PlayRequest { PlayRequest(path: "E\\(n)", seriesPath: "S", episode: n, queue: n < rest ? [req(n + 1, rest)] : []) }
    let p = Player(), s = p.model!.playback
    // 停在 60 分的播放器：别的设备接着看以后回来关掉它
    p.current = PlayRequest(path: "电影"); p.player = AV(3600, 7200)
    p.saveProgress(); same(s.log, ["电影 3600"], "停下那一刻记一次")
    p.saveProgress(); p.saveProgress(); same(s.log.count, 1, "没动过的不再记（旧位置不盖掉别的设备上新的）")
    p.player = AV(3605, 7200); p.saveProgress(); same(s.log.last, "电影 3605", "接着放了：照记")
    p.current = PlayRequest(path: "花絮"); p.player = AV(30, 60); p.saveProgress(); same(s.log.last, "电影 3605", "用户服务器上的花絮：不进「继续观看」")
    p.current = PlayRequest(path: "电影"); p.player = AV(3605, 7200)
    // 从 60 分接着放、还没动就关
    s.log = []; p.savedAt = ("电影", 3600); p.player = AV(3600.4, 7200); p.saveProgress(); same(s.log, [], "点开没看就关：不记")
    // 剧集看到片尾
    s.log = []; p.current = req(5); p.player = AV(2650, 2700); p.saveProgress()
    same(s.log, ["看完 E5 接 E6"], "看到片尾：记成看完、排上下一集")
    s.log = []; p.current = req(6); p.player = AV(2690, 2700); p.saveProgress()
    same(s.log, ["看完 E6 接 -"], "最后一集：后面没有")
    s.log = []; p.current = req(3); p.player = AV(1000, 2700); p.saveProgress()
    same(s.log, ["E3 1000"], "看到一半：照旧")
    // 放到头
    p.autoplayNext = true; s.log = []; p.current = req(5); p.player = AV(2700, 2700); p.finished()
    same(s.log, ["看完 E5 接 E6"], "放到头：这一集留着、排上下一集"); same(p.begun, "E6", "接着放下一集")
    p.autoplayNext = false; p.begun = nil; s.log = []; p.current = PlayRequest(path: "电影"); p.player = AV(7200, 7200); p.finished()
    same(s.log, ["清掉 电影"], "电影放到头：清掉"); same(p.begun, nil, "电影后面没有")
    // 朋友分享来的：和自己的一样记（分享有效期内接着看），放完一样清掉；剧集一样排上下一集
    s.log = []; p.current = PlayRequest(path: "ext:friend01/10"); p.player = AV(3000, 7200); p.saveProgress()
    same(s.log, ["ext:friend01/10 3000"], "朋友分享来的：记进度"); s.log = []; p.finished(); same(s.log, ["清掉 ext:friend01/10"], "看完了清掉")
    s.log = []; p.current = PlayRequest(path: "ext:friend01/701", seriesPath: "ext:friend01/tv/77/1", episode: 1, queue: [PlayRequest(path: "ext:friend01/702", seriesPath: "ext:friend01/tv/77/1", episode: 2)]); p.player = AV(2600, 2700); p.saveProgress()
    same(s.log, ["看完 ext:friend01/701 接 ext:friend01/702"], "分享来的剧集：看到片尾接下一集")
    // 预告片、花絮不记
    s.log = []; p.current = PlayRequest(path: "花絮"); p.player = AV(50, 100); p.saveProgress(); same(s.log, [], "预告片、花絮：不进「继续观看」")
    // 混在一起的队列（不是同一部剧）不当下一集
    s.log = []; p.current = PlayRequest(path: "E5", seriesPath: "S", episode: 5, queue: [PlayRequest(path: "别的", seriesPath: "T")]); p.player = AV(2700, 2700); p.finished()
    same(s.log, ["看完 E5 接 -"], "队列里是别的剧：不排")
    // 播放器那一块：分成几个文件的影片（CD1 一小时、CD2 四十分钟），进度记在整部上
    func disc(_ n: Int) -> PlayRequest {
        PlayRequest(path: "CD\\(n)", name: "cd\\(n).mkv", queue: n == 1 ? [disc(2)] : [], part: FilmPart(film: "片", name: "片.mkv", before: n == 1 ? 0 : 3600, length: n == 1 ? 3600 : 2400, total: 6000))
    }
    p.autoplayNext = false; p.begun = nil; p.savedAt = nil
    s.log = []; p.current = disc(1); p.player = AV(3500, 3600); p.saveProgress(); same(s.log, ["片 3500"], "第一段快放完：整部还没看完")
    s.log = []; p.player = AV(3600, 3600); p.finished(); same(s.log, ["片 3600"], "第一段放完：停在第二段开头"); same(p.begun, "CD2", "没开自动播放也接着放下一段")
    ok(!ExternalStore.shared.seen.contains { $0 == "片" || $0.hasPrefix("CD") }, "放完一段不叫看完：别的服务器上不标")
    s.log = []; p.begun = nil; p.current = disc(2); p.player = AV(600, 2400); p.saveProgress(); same(s.log, ["片 4200"], "第二段的第 10 分钟")
    s.log = []; p.player = AV(2400, 2400); p.finished(); same(s.log, ["清掉 片"], "最后一段放完：整部看完"); same(p.begun, nil, "后面没有了")
    same(ExternalStore.shared.seen.last, "片", "整部看完：别的服务器上也标"); ok(["E5", "E6", "电影", "ext:friend01/701"].allSatisfy(ExternalStore.shared.seen.contains) && !ExternalStore.shared.seen.contains { ["E3", "花絮"].contains($0) }, "看到头的才标")
  `, `
struct WatchEntry { var path: String, name: String, title: String, subtitle: String?, artwork: String?, position: Double, duration: Double, updated: Date, seriesPath: String?, episode: Int?
    var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 } }
${cut(pl, 'struct FilmPart')}
struct PlayRequest { var path: String, name = "", title = "", subtitle: String? = nil, artwork: String? = nil, seriesPath: String? = nil, episode: Int? = nil, queue: [PlayRequest] = [], part: FilmPart? = nil }
struct Sec { var seconds: Double }
struct Item { var duration: Sec, isPlaybackLikelyToKeepUp = true }
struct AV { var t: Double, d: Double, rate: Float = 0; init(_ t: Double, _ d: Double) { self.t = t; self.d = d }
    var currentItem: Item? { Item(duration: Sec(seconds: d)) }; func currentTime() -> Sec { Sec(seconds: t) } }
@MainActor final class Store { var log: [String] = []
    func update(_ e: WatchEntry) { log.append("\\(e.path) \\(Int(e.position))") }
    func watched(_ e: WatchEntry, next: WatchEntry?) { log.append("看完 \\(e.path) 接 \\(next?.path ?? "-")") }
    func finish(_ p: String) { log.append("清掉 \\(p)") } }
@MainActor final class Model { var playback = Store(); func storedTitle(path: String, seriesPath: String?, fallback: String) -> String { fallback } }
@MainActor final class WatchParty { static let shared = WatchParty(); var staysAtEnd = false }
@MainActor final class VC { func dismiss(animated: Bool) {} }
@MainActor final class Usage { func flush(_ i: Item?) {} }
@MainActor final class ExternalMore { static let shared = ExternalMore(); func isExtra(_ p: String) -> Bool { p == "花絮" } }
/// 看完了，自己别的服务器上的也标上（tests/live.mjs 里连着真的查）
@MainActor final class ExternalStore { static let shared = ExternalStore(); var seen: [String] = []; func seen(_ path: String, series: String? = nil, episode n: Int? = nil) { seen.append(path) } }
@MainActor final class ExternalPlayback { static let shared = ExternalPlayback(); func progress(_ path: String, position: Double, paused: Bool, length: Double? = nil) {}; func finished(_ path: String, position: Double) {} }
static func plog(_ s: String) {}
@MainActor final class Player {
    var current: PlayRequest?, player: AV?, model: Model? = Model(), savedAt: (path: String, position: Double)?, autoplayNext = false, begun: String?
    var resumeOverride: Double?, endedPath: String?, controller: VC?, usage = Usage()
    func begin(_ r: PlayRequest) { begun = r.path }
${player}
}`]);

  // 云端：放着时 5 秒一次地改，也按时写；停下马上写
  const timers = ['func touch(_ n: Name)', 'func progressSettled()', 'private func write(_ n: Name'].map(m => cut(cs, m)).join('\n')
    .replace('.sleep(for: .seconds(seconds))', '.sleep(nanoseconds: UInt64(seconds * 2_000_000))');
  swift.push([null, `
    let c = Sync()
    // 时间快放 500 倍：5 秒一次 = 10 毫秒
    for _ in 0..<60 { c.touch(.progress); try? await Task.sleep(nanoseconds: 10_000_000) }
    ok(c.wrote >= 3, "一直放着五分钟：写了 \\(c.wrote) 次（以前一次都没有）")
    ok(c.wrote <= 6, "也不会每 5 秒写一次（\\(c.wrote)）")
    try? await Task.sleep(nanoseconds: 200_000_000)
    let n = c.wrote
    c.touch(.progress); c.progressSettled(); try? await Task.sleep(nanoseconds: 60_000_000)
    same(c.wrote, n + 1, "停下来：马上写，不等一分钟")
    c.dirty = []; c.progressSettled(); try? await Task.sleep(nanoseconds: 60_000_000)
    same(c.wrote, n + 1, "没有要写的就不写")
    c.touch(.watchlist); c.touch(.watchlist); try? await Task.sleep(nanoseconds: 60_000_000)
    same(c.wrote, n + 2, "片单照旧：连着改只写一次")
  `, `
enum DemoData { static let enabled = false }
@MainActor final class CloudNudge { static let shared = CloudNudge(); func tell(_ what: String) {}; func settled() {} }
@MainActor final class Sync {
    enum Name { case watchlist, progress, external }
    var user: String? = "u", dirty: Set<Name> = [], edits: [Name: Int] = [:], timers: [Name: Task<Void, Never>] = [:], wrote = 0
    func schedule(_ n: Name) { wrote += 1; dirty.remove(n) }
${timers}
}`]);
  ok(/timers\[n\]\?\.cancel\(\)\s*timers\[n\] = nil\s*await runNow\(n\)/.test(cut(cs, 'func appBackground()')), '退到后台写完以后，放着时照样还会再写');

  // 合并：超过 500 条时没看完的先留
  swift.push([null, `
    func e(_ i: Int, done: Bool, at: Int64) -> CloudProgress { CloudProgress(path: "p\\(i)", position: done ? 100 : 40, duration: 100, updated: at) }
    let old = (0..<20).map { e($0, done: false, at: 1_000 + Int64($0)) }
    let watched = (100..<700).map { e($0, done: true, at: 5_000 + Int64($0)) }
    let m = CloudMerge.progress(ProgressDoc(entries: old + watched, removed: [:]), .empty)
    same(m.entries.count, 500, "最多 500 条")
    same(m.entries.filter { !$0.finished }.count, 20, "没看完的一条不丢")
    ok(m.entries.contains { $0.path == "p699" } && !m.entries.contains { $0.path == "p100" }, "看完的留最近的")
    let big = CloudClock.now
    let tomb = CloudMerge.progress(ProgressDoc(entries: [e(1, done: false, at: big - 10)], removed: [:]), ProgressDoc(entries: [], removed: ["p1": big]))
    same(tomb.entries.count, 0, "别的设备上清掉的不复活")
  `, `
${cut(cs, 'enum CloudClock {')}
struct CloudWatchItem: Equatable { var key: String, added: Int64 }
struct WatchlistDoc: Equatable { var items: [CloudWatchItem], removed: [String: Int64] }
struct PrefEntry: Equatable { var t: Int64 }
struct PrefsDoc: Equatable { var values: [String: PrefEntry] }
struct CloudProgress: Equatable { var path: String, position: Double, duration: Double, updated: Int64
    ${(/var finished: Bool \{[^\n]*\}/.exec(cs) || [''])[0]} }
struct ProgressDoc: Equatable { var entries: [CloudProgress], removed: [String: Int64]; static let empty = ProgressDoc(entries: [], removed: [:]) }
${cut(cs, 'enum CloudMerge {')}`]);
};
