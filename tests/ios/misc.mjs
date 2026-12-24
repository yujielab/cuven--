// 界面框架、登录、通知、小组件：从 App 外面进来（链接、小组件、点通知）、退出登录、片段合集、登录页、详情页断网重取。
// 能跑的从源码里原样剪出来、配上替身真的跑；纯界面的对着源码查那一句还在不在

export default ({ read, code, cut, ok, swift }) => {
  const app = code('Cuven/App/CuvenApp.swift'), link = code('Cuven/Core/DeepLink.swift'), pre = code('Cuven/Core/Precache.swift');
  const req = code('Cuven/Core/Requests.swift'), nt = code('Cuven/Core/NewTitles.swift'), widget = code('Cuven/Core/WidgetExport.swift');
  const home = code('Cuven/UI/HomeView.swift'), motion = code('Cuven/UI/Motion.swift'), clips = code('Cuven/UI/ClipCollections.swift');
  const detail = code('Cuven/UI/WebDetail.swift'), arc = code('Cuven/UI/DetailArcMenu.swift'), design = code('Cuven/UI/Design.swift');
  const login = code('Cuven/UI/Login.swift'), landing = code('Cuven/UI/LoginLanding.swift'), early = code('Cuven/UI/EarlyAccess.swift');
  const devices = code('Cuven/UI/AccountDevices.swift'), actor = code('Cuven/UI/ActorPage.swift');
  /** 剪下来的方法放进替身里用：private 去掉，测试才叫得到 */
  const open = s => s.replace(/\bprivate(\(set\))? /g, '');

  /** 链接、那部片：几组都要用 */
  const titles = `
enum PrecacheFiles { static func id(for p: String) -> String { "id" + p.replacingOccurrences(of: "/", with: "-") } }
${cut(req, 'struct CatalogTitle: Hashable, Sendable')}
${cut(link, 'enum DeepLink {')}`;

  // ── 点通知：去处写在通知里，点了真的到那一部 ───────────────────────
  // 发通知（三处）→ 系统收着 → 点一下（代理）→ 界面拿到链接 → 认出是哪一部，从头到尾走一遍
  {
    ok(/PrecacheNotice\.install\(\)/.test(cut(cut(app, 'struct CuvenApp: App'), 'init() {')), '通知的代理在 App 一启动就装上（冷启动点进来的那一条才收得到）');
    swift.push([null, `
    // 链接写出去再认回来
    let odd = "A & B = C? 100% +《你好，李焕英》#2／3 / 4"
    func back(_ d: DeepLink.Destination) -> DeepLink.Destination? { DeepLink.destination(of: URL(string: DeepLink.url(d).absoluteString)!) }
    for t in [CatalogTitle(kind: .movie, id: 550, title: odd, year: "1999", poster: "/a b&c.jpg"),
              CatalogTitle(kind: .tv, id: 1399, title: "权力的游戏", year: "", poster: nil, season: 2),
              CatalogTitle(kind: .movie, id: 7, title: "", year: "", poster: nil)] {
        same(back(.title(t)), Optional(.title(t)), "片名、年份、海报、哪一季都带得过去")
    }
    same(back(.requests), Optional(.requests), "「请求」")
    same(back(.home), Optional(.home), "主页")
    same(back(.resume), Optional(.resume), "快捷指令")
    ok(DeepLink.parse(DeepLink.url(.resume)) == nil, "别的 App、网页来的链接不能替人开播")
    for u in [DeepLink.movie(path: "/a/片子.mkv", tmdbID: 550), DeepLink.series(path: "/tv/剧"), DeepLink.movie(pathID: "abc")] {
        same(DeepLink.destination(of: u), nil, "片子的链接不当成那三种去处：照旧走 openLink")
        ok(DeepLink.parse(u) != nil, "片子的链接照旧认得出")
    }
    same(DeepLink.movie(path: "/a/b.mkv", tmdbID: 550).absoluteString, "cuven://movie/550?p=id-a-b.mkv", "分享出去的链接没变（旧版 App 也认）")
    same(DeepLink.parse(DeepLink.movie(pathID: "abc")), Optional(DeepLink.Target(tmdbID: nil, pathID: "abc")), "预先缓存那条：按路径编号找")
    for s in ["cuven://title/movie/0", "cuven://title/book/5", "cuven://title/movie", "https://title/movie/5", "cuven://watch/abc"] {
        same(DeepLink.destination(of: URL(string: s)!), nil, "不认识的不乱去：" + s)
    }

    // 发一条，再点它
    let tap = PrecacheNoticePresenter()
    func open(_ n: UNNotificationRequest?, _ action: String = UNNotificationDefaultActionIdentifier) async -> URL? {
        AppNav.shared.notice = nil
        guard let n else { ok(false, "没发出通知"); return nil }
        var done = 0
        tap.userNotificationCenter(UNUserNotificationCenter.current(), didReceive: UNNotificationResponse(actionIdentifier: action, notification: UNNotification(request: n))) { done += 1 }
        same(done, 1, "每次都告诉系统处理完了，只说一次")
        for _ in 0..<50 where AppNav.shared.notice == nil { try? await Task.sleep(for: .milliseconds(1)) }
        return AppNav.shared.notice
    }
    let t = CatalogTitle(kind: .tv, id: 1399, title: "权力的游戏", year: "2011", poster: "/p.jpg", season: 2)
    RequestNotice.post(id: 1, body: "已就绪", open: .title(t))
    var url = await open(UNUserNotificationCenter.log.last)
    same(url.flatMap { DeepLink.destination(of: $0) }, Optional(.title(t)), "「已就绪」：打开那一部的那一季")
    RequestNotice.post(id: 2, body: "未能添加")
    url = await open(UNUserNotificationCenter.log.last)
    same(url.flatMap { DeepLink.destination(of: $0) }, Optional(.requests), "没能添加的、合成一条的：去「请求」")
    PrecacheNotice.ready(id: "abc", title: "片子")
    url = await open(UNUserNotificationCenter.log.last)
    same(url.flatMap { DeepLink.parse($0) }, Optional(DeepLink.Target(tmdbID: nil, pathID: "abc")), "「现已可供观看」：打开预先缓存的那一部")
    PrecacheNotice.ready(id: "abc", title: "剧", whole: true, series: "ext:nas/tv/剧/1")
    url = await open(UNUserNotificationCenter.log.last)
    ok(url == DeepLink.series(path: "ext:nas/tv/剧/1") && UNUserNotificationCenter.log.last?.content.body == "已下载", "下载好的一集：打开那一季")
    let film = NewTitles.Item(src: "movie", id: 550, season: 0, title: "搏击俱乐部", added: ""), show = NewTitles.Item(src: "tv", id: 1399, season: 3, title: "剧", added: "")
    NewTitles.post("一部", of: [film])
    url = await open(UNUserNotificationCenter.log.last)
    same(url.flatMap { DeepLink.destination(of: $0) }, Optional(.title(CatalogTitle(kind: .movie, id: 550, title: "搏击俱乐部", year: "", poster: nil))), "新片上架，只有一部：打开它")
    same(NewTitles.opens([show]), .title(CatalogTitle(kind: .tv, id: 1399, title: "剧", year: "", poster: nil, season: 3)), "新来的是一季剧：打开那一季")
    NewTitles.post("两部", of: [film, show])
    url = await open(UNUserNotificationCenter.log.last)
    same(url.flatMap { DeepLink.destination(of: $0) }, Optional(.home), "几部合成一条的：去主页")

    // 不该动的
    let old = UNNotificationRequest(identifier: "x", content: UNMutableNotificationContent(), trigger: nil)
    url = await open(old)
    same(url, nil, "旧版发的、签名到期那条（没写去处）：只打开 App")
    RequestNotice.post(id: 1, body: "已就绪", open: .title(t))
    url = await open(UNUserNotificationCenter.log.last, "dismiss")
    same(url, nil, "划掉通知不算点了")
  `, `static func L(_ s: String, _ context: String = "") -> String { s }
${titles}
protocol UNUserNotificationCenterDelegate {}
struct UNNotificationPresentationOptions: OptionSet {
    let rawValue: Int
    static let banner = Self(rawValue: 1), list = Self(rawValue: 2), sound = Self(rawValue: 4)
}
enum UNNotificationSound { case \`default\` }
final class UNMutableNotificationContent {
    var title = "", body = "", threadIdentifier = "", sound: UNNotificationSound?, userInfo: [AnyHashable: Any] = [:]
}
struct UNNotificationRequest { let identifier: String, content: UNMutableNotificationContent, trigger: Int? }
struct UNNotification { let request: UNNotificationRequest }
struct UNNotificationResponse { let actionIdentifier: String, notification: UNNotification }
static let UNNotificationDefaultActionIdentifier = "tap"
final class UNUserNotificationCenter {
    nonisolated(unsafe) static let one = UNUserNotificationCenter()
    nonisolated(unsafe) static var log: [UNNotificationRequest] = []
    static func current() -> UNUserNotificationCenter { one }
    func add(_ r: UNNotificationRequest) { Self.log.append(r) }
}
@MainActor final class AppNav { static let shared = AppNav(); var notice: URL? }
${cut(pre, 'final class PrecacheNoticePresenter')}
enum PrecacheNotice {
${cut(pre, 'static func ready(id: String, title: String')}
}
enum RequestNotice {
${cut(req, 'static func post(id: Int, body: String')}
}
struct RequestStatus {
${cut(req, 'static func key(src: String')}
}
enum NewTitles {
${cut(nt, 'struct Item:')}
${open(cut(nt, 'static func post(_ body: String'))}
${cut(nt, 'static func opens(')}
}`]);
  }

  // ── 几条请求一起变了：每条通知带的是它自己那一部 ───────────────────
  swift.push([null, `
    func r(_ id: Int, _ state: RequestStatus.State, src: String = "movie", season: Int = 0, hint: String? = nil) -> RequestStatus {
        RequestStatus(id: id, src: src, tmdb: id * 100, season: season, title: "片\\(id)", year: "2026", poster: nil, stage: "x", state: state, hintCode: hint)
    }
    func fresh(_ n: Int) -> RequestStore {
        let s = RequestStore()
        s.seen = Dictionary(uniqueKeysWithValues: (1...n).map { ($0, "queued|active") })
        RequestNotice.log = []
        return s
    }
    let list = [r(1, .failed), r(2, .done), r(3, .active), r(4, .failed, hint: "nores"), r(5, .done, src: "tv", season: 2)]
    fresh(5).apply(list)
    func sent(_ id: Int) -> [DeepLink.Destination] { RequestNotice.log.filter { $0.id == id }.map(\\.open) }
    same(RequestNotice.log.filter { $0.id == 1 }.map(\\.body), ["《片2》已就绪，现在可以观看。", "《片5》第 2 季已就绪，现在可以观看。"], "两条「已就绪」")
    same(sent(1), [.title(list[1].catalogTitle), .title(list[4].catalogTitle)], "各自打开自己那一部（夹在没能添加的中间也不串）")
    same(sent(2), [.requests], "没能添加的：去「请求」")
    same(sent(4), [.requests], "暂时没有片源的：去「请求」")
    fresh(6).apply((1...6).map { r($0, .done) })
    same(RequestNotice.log.count, 1, "超过三部照旧合成一条")
    same(sent(1), [.requests], "合成一条的：去「请求」")
    fresh(3).apply((1...3).map { r($0, .done) })
    same(sent(1).count, 3, "三部以内一部一条")
    ok(!sent(1).contains(.requests), "每条都有自己的去处")
    UserDefaults.standard.removeObject(forKey: RequestStore.seenKey)
  `, `${titles}
struct RequestStatus: Equatable {
    enum State: String { case active, done, failed, cancelled }
    var id: Int, src: String, tmdb: Int, season: Int, title: String, year: String, poster: String?, stage: String, state: State, hintCode: String?
${cut(req, 'var catalogTitle: CatalogTitle')}
}
enum RequestNotice {
    nonisolated(unsafe) static var log: [(id: Int, body: String, open: DeepLink.Destination)] = []
    static func post(id: Int, body: String, open: DeepLink.Destination = .requests) { log.append((id, body, open)) }
}
@MainActor enum NewTitles { static func requested(_ l: [RequestStatus]) {} }
@MainActor final class RequestBasket { static let shared = RequestBasket(); func dropSubmitted(_ l: [RequestStatus]) {} }
@MainActor final class RequestStore {
    static let seenKey = "cuven-test-misc-seen"
    var seen: [Int: String] = [:], items: [RequestStatus] = [], mine: [RequestStatus] = []
    func shown(_ s: RequestStatus) -> RequestStatus { s }
    func refreshLibraryAfterRelease() {}
${open(cut(req, 'private func apply(_ list'))}
${open(cut(req, 'private func notifyIfChanged('))}
}`]);

  // ── 从外面进来：先收起盖着的，再去那一页；退出登录：都停下来 ───────
  {
    const root = cut(app, 'struct RootView: View');
    ok(/WatchParty\.shared\.openInvite\(.*model: model\)\s*return\s*\}\s*if let key = WatchLink\.share\(from: url\) \{\s*SharedFilm\.shared\.open\(key, model: model\)\s*return\s*\}\s*openLink\(url\)\s*\}/.test(root), '一起看的邀请、朋友分享的影片各走各的，小组件、别的链接都走 openLink');
    ok(/SharedFilmOpener\(go: openShared\)/.test(root) && /openFromOutside \{\s*switchQuietly\(\.home\)\s*model\.openRequest = r\s*\}/.test(cut(root, 'private func openShared(')), '打开了朋友分享的影片：先收起盖着的，再推进它的详情页');
    // 全屏放着的是哪一部：用源码里那一行真的算
    swift.push([null, `
    let p = Player()
    ok(p.onScreen == nil, "没开播放器")
    p.current = "片"; p.controller = Screen()
    ok(p.onScreen == "片", "全屏放着（刚弹出来的也算）")
    p.controller!.isBeingDismissed = true
    ok(p.onScreen == nil, "人刚点了关闭、正在收起：不算，照常打开详情页")
    p.controller!.isBeingDismissed = false
    p.inPiP = true
    ok(p.onScreen == nil, "画中画里的不算")
  `, `typealias PlayRequest = String
@MainActor final class Screen { var isBeingDismissed = false }
@MainActor final class Player {
    var inPiP = false, current: PlayRequest?, controller: Screen?
${(/^\s*var onScreen: PlayRequest\? .*$/m.exec(code('Cuven/Core/Player.swift')) || ['var onScreen: PlayRequest?'])[0]}
}`]);
    ok(/\} else \{\s*signedOut\(\)\s*\}/.test(root), '退出登录、被踢下线都走 signedOut');
    ok(/onChange\(of: AppNav\.shared\.notice, initial: true\)/.test(cut(app, 'private struct BasketOpensRequests')), '冷启动时点的那一条比界面先到，也接得住');
    ok(/onChange\(of: model\.openRequest, initial: true\)/.test(home) && /if case \.liveWatch = r \{ path\.append\(r\) \} else \{ path = NavigationPath\(\[r\]\) \}/.test(home),
      '主页：整条路径换成那一部，连点同一部不往上叠');
    ok(/navigationDestination\(for: Route\.self\) \{ RouteView\(route: \$0\)\.id\(\$0\)/.test(motion), '同一层换了一部：那一页整个重建，不留上一部的画面');
    ok(/\.task\(id: account\.session\?\.key\) \{\s*await LiveStore\.shared\.refreshIfNeeded\(\)\s*await ShortsStore\.shared\.refreshIfNeeded\(\)/.test(home), '换了登录的人：直播、短剧那两排重取');
    swift.push([null, `
    let t = CatalogTitle(kind: .movie, id: 550, title: "片", year: "1999", poster: nil)
    let tv = CatalogTitle(kind: .tv, id: 1399, title: "剧", year: "", poster: nil, season: 2)
    func root() -> Root { log = []; WatchParty.shared.inRoom = false; RequestPlayback.films = []; RequestPlayback.shows = []; return Root() }

    var r = root()
    RequestPlayback.films = [550]
    r.openNotice(DeepLink.url(.title(t)))
    same(log, ["收起", "主页"], "就绪的：先收起盖着的，再到主页")
    same(r.model.openRequest, Optional(.movie(Video(path: "550"))), "片库里有：它的详情页")
    r = root()
    RequestPlayback.shows = ["1399s2"]
    r.openNotice(DeepLink.url(.title(tv)))
    same(r.model.openRequest, Optional(.series(Series(path: "1399s2"))), "剧集：那一季的详情页")
    r = root()
    r.openNotice(DeepLink.url(.title(t)))
    same(r.model.openRequest, Optional(.catalog(t)), "刚就绪、片库还没刷新到：先开它的申请页")
    ok(log.contains("刷新片库"), "顺便看一眼片库")
    r = root()
    r.openNotice(DeepLink.url(.requests))
    same(log, ["收起", "请求"], "没能添加的：到「请求」")
    same(r.roots[.requests], 1, "停在里面某一部的也回到清单")
    r = root()
    r.openNotice(DeepLink.url(.home))
    same(r.roots[.home], 1, "几部新片：主页回到最上面")
    r = root()
    let film = DeepLink.movie(pathID: "abc")
    r.openNotice(film)
    same(r.model.links, [film], "预先缓存那条：和小组件的链接一样走")
    same(log, ["收起", "主页"], "先收起盖着的，再去那一部")

    let one = PlayRequest(path: "/a.mkv", seriesPath: nil), ep = PlayRequest(path: "/tv/s/3.mkv", seriesPath: "/tv/s")
    func tap(_ u: URL, while on: PlayRequest?) -> Int {
        r = root()
        PlayerCoordinator.shared.onScreen = on
        r.openLink(u)
        PlayerCoordinator.shared.onScreen = nil
        return r.model.links.count
    }
    ok(tap(DeepLink.movie(path: "/a.mkv", tmdbID: 550), while: one) == 0 && log.isEmpty, "点的就是正看着的那一部：播放器留着，接着看")
    ok(tap(DeepLink.series(path: "/tv/s"), while: ep) == 0 && log.isEmpty, "正看着的那部剧也一样")
    ok(tap(DeepLink.movie(path: "/b.mkv", tmdbID: 551), while: one) == 1 && log == ["收起", "主页"], "点的是另一部：收起播放器再去")
    ok(tap(DeepLink.movie(path: "ext:s/9", tmdbID: 9), while: PlayRequest(path: "ext:s/9-cd2", seriesPath: nil, part: FilmPart(film: "ext:s/9"))) == 0 && log.isEmpty, "分成几段的，正放着第二段：也是同一部")
    ok(tap(DeepLink.series(path: "/tv/s"), while: one) == 1 && log == ["收起", "主页"], "看着电影点一部剧：也收起来")
    ok(tap(DeepLink.movie(path: "/a.mkv", tmdbID: 550), while: nil) == 1, "没在全屏放（画中画、没开播放器）：照常打开详情页")

    func notice(_ d: DeepLink.Destination, while on: PlayRequest) -> Route? {
        r = root()
        RequestPlayback.films = [550]
        RequestPlayback.shows = ["1399s2"]
        PlayerCoordinator.shared.onScreen = on
        r.openNotice(DeepLink.url(d))
        PlayerCoordinator.shared.onScreen = nil
        return r.model.openRequest
    }
    ok(notice(.title(t), while: PlayRequest(path: "550", seriesPath: nil)) == nil && log.isEmpty, "通知说的就是正看着的那一部：播放器留着")
    ok(notice(.title(tv), while: PlayRequest(path: "/e3.mkv", seriesPath: "1399s2")) == nil && log.isEmpty, "通知说的是正看着的那部剧：也留着")
    ok(notice(.title(tv), while: PlayRequest(path: "/e3.mkv", seriesPath: "1399s1")) == .series(Series(path: "1399s2")) && log == ["收起", "主页"], "别的一季：收起播放器再去")
    ok(notice(.title(t), while: one) == .movie(Video(path: "550")) && log == ["收起", "主页"], "另一部：收起播放器再去")
    ok(notice(.home, while: one) == nil && log == ["收起", "主页"], "几部新片的那条：照旧收起来去主页")

    r = root()
    WatchParty.shared.inRoom = true
    r.openNotice(DeepLink.url(.requests))
    same(log, ["请求"], "正在一起看：不收播放器，底下照样换过去")
    r = root()
    r.showsLogin = true
    r.openNotice(DeepLink.url(.home))
    ok(!log.contains("收起"), "没登录：不去动登录页")

    // 快捷指令
    r = root()
    r.openNotice(DeepLink.url(.resume))
    same(log, ["收起", "主页", "接着放"], "「继续观看」：回主页，接着放头一部")
    ok(notice(.resume, while: one) == nil && log.isEmpty, "正全屏放着：不动它")
    r = root()
    WatchParty.shared.inRoom = true
    r.openNotice(DeepLink.url(.resume))
    same(log, ["主页"], "正在一起看：不替大家换片")
    r = root()
    MaintenanceLock.shared.isUp = true
    r.openNotice(DeepLink.url(.resume))
    same(log, ["收起", "主页"], "整屏锁着：不在底下放起来")
    MaintenanceLock.shared.isUp = false
    r = root()
    r.showsLogin = true
    r.openNotice(DeepLink.url(.resume))
    same(log, ["主页"], "没登录：不在登录页底下放起来")

    // 系统搜索里「在 App 中搜索」
    for q in ["星际", "Tom & Jerry + 1? #2", ""] {
        r = root()
        r.openNotice(DeepLink.url(.search(q)))
        same(r.model.searchRequest, q, "搜的字原样带到搜索页"); same(log, ["收起", "别的"], "先收起盖着的，再到搜索")
    }

    r = root()
    r.signedOut()
    same(log, ["直播停", "短剧停", "离开一起看", "影片停", "都收起", "主页", "小组件 0.0"], "退出登录：声音都停下，先离开房间再停影片，再收起播放器和提示框")
    same(r.roots.count, 5, "五个标签页都回到最外面")
    r = root()
    r.model.openRequest = nil
    r.signedOut()
    r.signedOut()
    same(r.roots[.home], 2, "退出两次也不出事")
  `, `${titles}
nonisolated(unsafe) static var log: [String] = []
enum AppTab: Hashable { case home, library, requests, account, search }
struct Video: Equatable { var path: String }
struct Series: Equatable { var path: String }
enum Route: Equatable { case movie(Video), series(Series), catalog(CatalogTitle) }
@MainActor final class Model {
    var openRequest: Route?, links: [URL] = [], searchRequest: String?
    func openLink(_ u: URL) { links.append(u) }
    func appBecameActive() { log.append("刷新片库") }
    func resumeFirst() { log.append("接着放") }
}
@MainActor enum RequestPlayback {
    static var films: Set<Int> = [], shows: Set<String> = []
    static func movie(_ t: CatalogTitle, model: Model) -> Video? { t.kind == .movie && films.contains(t.id) ? Video(path: "\\(t.id)") : nil }
    static func series(_ t: CatalogTitle, season: Int, model: Model) -> Series? { t.kind == .tv && shows.contains("\\(t.id)s\\(season)") ? Series(path: "\\(t.id)s\\(season)") : nil }
}
@MainActor final class LivePlayback { static let shared = LivePlayback(); func hush() { log.append("直播停") } }
@MainActor final class ShortPlayback { static let shared = ShortPlayback(); func hush() { log.append("短剧停") } }
@MainActor final class WatchParty { static let shared = WatchParty(); var inRoom = false; func leave() { log.append("离开一起看") } }
@MainActor final class MaintenanceLock { static let shared = MaintenanceLock(); var isUp = false }
struct FilmPart { var film: String }
struct PlayRequest { var path: String, seriesPath: String?, part: FilmPart? = nil }
@MainActor final class PlayerCoordinator { static let shared = PlayerCoordinator(); var onScreen: PlayRequest?; func pauseForMaintenance() { log.append("影片停") } }
@MainActor enum CoverCloser { static func clear(questions: Bool = false, then go: @escaping @MainActor () -> Void) { log.append(questions ? "都收起" : "收起"); go() } }
@MainActor final class WidgetExport { static let shared = WidgetExport(); func schedule(after s: Double) { log.append("小组件 \\(s)") } }
/// 和 @State 一样：结构体自己不变，写的是它指着的那一份
@MainActor final class Box { var showsLogin = false, roots: [AppTab: Int] = [:] }
@MainActor struct Root {
    let model = Model(), box = Box()
    var showsLogin: Bool { get { box.showsLogin } nonmutating set { box.showsLogin = newValue } }
    var roots: [AppTab: Int] { get { box.roots } nonmutating set { box.roots = newValue } }
    func switchQuietly(_ t: AppTab) { log.append(t == .home ? "主页" : t == .requests ? "请求" : "别的") }
${['private func openFromOutside(', 'private func openLink(', 'private func openNotice(', 'private func isOnScreen(', 'private func page(of t: CatalogTitle)', 'private func signedOut()'].map(m => open(cut(root, m))).join('\n')}
}`]);

    // 快捷指令「继续观看」：等别的设备的进度合进来，再看头一部是哪一部
    swift.push([null, `
    let m = AppModel(), p = PlayerCoordinator.shared
    func ask(_ during: () -> Void = {}) async -> String? {
        p.played = nil
        CloudSync.shared.open = false
        m.resumeFirst()
        for _ in 0..<200 where !CloudSync.shared.asked { try? await Task.sleep(for: .milliseconds(1)) }
        during()
        CloudSync.shared.open = true
        try? await Task.sleep(for: .milliseconds(20))
        CloudSync.shared.asked = false
        return p.played
    }
    m.continueWatching = [.init(path: "旧")]
    same(await ask { m.continueWatching = [.init(path: "手机上刚看的"), .init(path: "旧")] }, "手机上刚看的", "放的是等完以后的头一部")
    same(await ask { p.showing = .init(turn: 7) }, nil, "等的时候人点了别的片：不抢")
    same(await ask(), "手机上刚看的", "画中画里本来就放着的：照样换过去")
    p.showing = nil
    same(await ask { WatchParty.shared.inRoom = true }, nil, "等的时候进了一起看：不替大家换片"); WatchParty.shared.inRoom = false
    NetworkAuto.shared.offline = true; same(await ask(), "旧", "没有网：放得了的头一部"); NetworkAuto.shared.offline = false
    m.continueWatching = []; same(await ask(), nil, "一部都没有：停在主页")
  `, `
struct WatchEntry { var path: String }
struct Showing { var turn: Int }
@MainActor final class PlayerCoordinator { static let shared = PlayerCoordinator(); var showing: Showing?, played: String?; func resume(_ e: WatchEntry, model: AppModel) { played = e.path } }
@MainActor final class MaintenanceLock { static let shared = MaintenanceLock(); var isUp = false }
@MainActor final class WatchParty { static let shared = WatchParty(); var inRoom = false }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var offline = false }
@MainActor final class ExternalStore { static let shared = ExternalStore(); func playsOffline(_ p: String) -> Bool { p == "旧" } }
@MainActor final class CloudSync { static let shared = CloudSync(); var open = true, asked = false
    func caughtUp(within s: Double) async { asked = true; while !open { try? await Task.sleep(for: .milliseconds(1)) } } }
@MainActor final class AppModel { var continueWatching: [WatchEntry] = []
${cut(code('Cuven/App/CuvenIntents.swift'), 'func resumeFirst()')}
}`]);

    // 真的收：一层一层从上往下，正在升起的先等它升完
    swift.push([null, `
    func settle(_ c: () -> Bool) async { for _ in 0..<800 where !c() { try? await Task.sleep(for: .milliseconds(1)) } }
    var went = 0
    func stack(_ names: [String]) -> [UIViewController] {
        log = []
        went = 0
        let base = UIViewController("主页")
        UIApplication.shared.window.rootViewController = base
        var all = [base]
        for n in names {
            let v = n.hasPrefix("?") ? UIAlertController(String(n.dropFirst())) : n == "播放器" ? CuvenPlayerViewController(n) : UIViewController(n)
            all.last!.present(v)
            all.append(v)
        }
        return all
    }
    _ = stack([])
    CoverCloser.clear { went += 1 }
    same(went, 1, "什么都没盖着：马上去")

    _ = stack(["片段合集", "播放器", "?提示框"])
    CoverCloser.clear { went += 1; log.append("去") }
    same(went, 0, "盖着东西：收完再去")
    await settle { went > 0 }
    same(log, ["收 提示框", "知道 提示框", "收 播放器", "知道 播放器", "收 片段合集", "知道 片段合集", "去"], "从最上面一层一层收，每一层都告诉弹它的那一边，全收完才去")

    var all = stack(["播放器"])
    all[1].isBeingPresented = true
    CoverCloser.clear { went += 1 }
    try? await Task.sleep(for: .milliseconds(30))
    same(log, [], "正在升起：先不收（这时叫它收，系统不理）")
    all[1].isBeingPresented = false
    await settle { went > 0 }
    same(log.first, "收 播放器", "升完了就收")

    _ = stack(["播放器"])
    var first = 0
    CoverCloser.clear { first += 1 }
    CoverCloser.clear { went += 1 }
    await settle { went > 0 }
    try? await Task.sleep(for: .milliseconds(20))
    ok(first == 0 && went == 1, "连着点了两部：只去后点的那一部，只去一次")

    all = stack(["播放器"])
    all[1].isBeingDismissed = true
    CoverCloser.clear { went += 1 }
    try? await Task.sleep(for: .milliseconds(30))
    ok(log.isEmpty && went == 0, "正在收起（人刚点了关闭）：等它收完，不再叫它收一遍")
    all[0].presentedViewController = nil
    await settle { went > 0 }
    ok(log.isEmpty && went == 1, "收完了就去")

    all = stack(["播放器"])
    PlayerCoordinator.shared.onScreen = nil
    CoverCloser.clear { went += 1 }
    await settle { went > 0 }
    ok(log.isEmpty && all[0].presentedViewController != nil, "画中画开着、播放器那一层还没走：不碰它，小窗口接着放")
    _ = stack(["播放器", "弹层"])
    CoverCloser.clear { went += 1 }
    await settle { went > 0 }
    same(log, ["收 弹层", "知道 弹层"], "画中画开着：别的弹层照收，播放器那一层照样不碰")
    PlayerCoordinator.shared.isOpen = false
    _ = stack(["播放器"])
    CoverCloser.clear { went += 1 }
    await settle { went > 0 }
    same(log.first, "收 播放器", "什么都没在放、播放器那一层却还在：照收")
    PlayerCoordinator.shared.isOpen = true
    PlayerCoordinator.shared.onScreen = "片"

    _ = stack(["?退出登录？"])
    CoverCloser.clear { went += 1 }
    ok(went == 1 && log.isEmpty, "只有一个提示框：不替人收掉，马上去（它不挡着底下那一页）")
    CoverCloser.clear(questions: true) { went += 1 }
    await settle { went > 1 }
    same(log.first, "收 退出登录？", "退出登录：底下的页面都要重建，提示框也收")

    all = stack(["收不掉的"])
    all[1].stuck = true
    CoverCloser.clear { went += 1 }
    await settle { went > 0 }
    same(went, 1, "怎么都收不掉的：等一阵照样去，不会卡住")
  `, `nonisolated(unsafe) static var log: [String] = []
@MainActor final class Teller { var presentationControllerDidDismiss: ((UIPresentationController) -> Void)? }
@MainActor final class UIPresentationController { var delegate: Teller? = Teller() }
@MainActor final class PlayerCoordinator { static let shared = PlayerCoordinator(); var isOpen = true, onScreen: String? = "片" }
@MainActor final class UIAlertController: UIViewController {}
@MainActor final class CuvenPlayerViewController: UIViewController {}
@MainActor class UIViewController {
    let name: String, presentationController: UIPresentationController? = UIPresentationController()
    var presentedViewController: UIViewController?, isBeingPresented = false, isBeingDismissed = false, transitionCoordinator: Int?, stuck = false
    weak var presentingViewController: UIViewController?
    init(_ n: String) {
        name = n
        presentationController?.delegate?.presentationControllerDidDismiss = { _ in log.append("知道 " + n) }
    }
    func present(_ v: UIViewController) { presentedViewController = v; v.presentingViewController = self }
    func dismiss(animated: Bool, completion: (@MainActor () -> Void)? = nil) {
        guard let p = presentedViewController, !p.stuck else { return }
        log.append("收 " + p.name)
        p.isBeingDismissed = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(4))
            p.isBeingDismissed = false
            self.presentedViewController = nil
            completion?()
        }
    }
}
enum Level { case normal, alert }
@MainActor final class UIWindow { var windowLevel = Level.normal, rootViewController: UIViewController? }
enum Active { case foregroundActive, background }
@MainActor class UIScene {}
@MainActor final class UIWindowScene: UIScene {
    var activationState = Active.foregroundActive, windows: [UIWindow]
    init(_ w: [UIWindow]) { windows = w }
}
@MainActor final class UIApplication {
    static let shared = UIApplication()
    let window = UIWindow(), connectedScenes: [UIScene]
    init() {
        let party = UIWindow()
        party.windowLevel = .alert
        party.rootViewController = UIViewController("一起看那一层")
        party.rootViewController!.present(UIViewController("一起看那一层的弹层"))
        connectedScenes = [UIWindowScene([party, window])]
    }
}
@MainActor
${cut(app, 'enum CoverCloser {').replace('.milliseconds(50)', '.milliseconds(1)')}`]);
  }

  // ── 小组件：没登录时不写他在看什么 ─────────────────────────────────
  swift.push([null, `
    let m = AppModel()
    m.continueWatching = [WatchEntry(path: "/a.mkv", seriesPath: nil), WatchEntry(path: "/tv/s/1.mkv", seriesPath: "/tv/s")]
    TokenBroker.user = "u"
    var got = WidgetExport.picks(m)
    same(got.0, .continueWatching, "登录着：继续观看")
    same(got.1.map(\\.item.id), ["m:/a.mkv", "s:/tv/s"], "看到一半的那几部")
    TokenBroker.user = nil
    got = WidgetExport.picks(m)
    same(got.0, .newest, "退出登录以后：最新加入")
    same(got.1.map(\\.item.id), ["m:/new.mkv", "m:/a.mkv"], "不写他看到哪儿了")
    DemoData.enabled = true
    same(WidgetExport.picks(m).0, .continueWatching, "演示数据照旧")
    DemoData.enabled = false
  `, `${titles}
enum DemoData { nonisolated(unsafe) static var enabled = false }
struct RefreshState {}
enum TokenBroker { nonisolated(unsafe) static var user: String?; static func stored() -> RefreshState? { user.map { _ in RefreshState() } } }
enum WidgetShelfKind { case continueWatching, newest }
struct WidgetItem { var id: String, title: String, line: String, link: String }
struct WatchEntry { var path: String, seriesPath: String? }
struct Video { var path: String }
struct Series { var path: String, year: String? = nil; func displayTitle(_ m: Meta?) -> String { path } }
struct Meta { var id: Int, year: String? = nil }
enum HomeEntry { case movie(Video), series(Series) }
enum PlayerPanelData { static func remainingLabel(_ e: WatchEntry) -> String { "还剩" } }
enum TMDBImage { static func url(_ s: String?, _ w: String) -> URL? { nil } }
@MainActor final class AppModel {
    var continueWatching: [WatchEntry] = [], movies = [Video(path: "/new.mkv"), Video(path: "/a.mkv")], series = [Series(path: "/tv/s")], seriesMetas: [String: Meta] = [:]
    func newestEntries(_ n: Int) -> [HomeEntry] { movies.prefix(n).map { .movie($0) } }
    func video(path: String) -> Video? { movies.first { $0.path == path } }
    func season(path: String) -> Series? { series.first { $0.path == path } }
    func seriesWideArt(_ s: Series) -> (url: URL?, logo: URL?) { (nil, nil) }
    func wideLockupArt(_ v: Video) -> (url: URL?, logo: URL?) { (nil, nil) }
    func displayTitle(_ e: WatchEntry) -> String { e.path }
    func title(_ v: Video) -> String { v.path }
    func meta(_ v: Video) -> Meta? { nil }
    func wideArt(_ v: Video) -> URL? { nil }
    func backgroundArtString(_ v: Video) -> String? { nil }
    func year(_ v: Video) -> Int? { nil }
}
@MainActor enum WidgetExport {
${open(cut(widget, 'private struct Pick {'))}
${open(cut(widget, 'private static func picks('))}
${open(cut(widget, 'private static func newLine('))}
}`]);

  // ── 片段合集 ─────────────────────────────────────────────────────
  {
    const feed = cut(clips, 'struct ClipFeedView: View'), shelf = cut(clips, 'struct ClipCollectionsShelf: View');
    ok(/\.environment\(\\\.zoomNamespace, nil\)/.test(cut(feed, 'var body: some View')), '合集里的详情页：点演员、同类型页的片子推得进去（这一栈没登记缩放推进）');
    ok(/onChange\(of: model\.searchRequest\) \{ _, q in if q != nil \{ open = nil \} \}/.test(shelf), '合集里点了搜索：收起合集');
    ok(/onChange\(of: model\.openRequest\) \{ _, r in if r != nil, !WatchParty\.shared\.inRoom \{ open = nil \} \}/.test(shelf), '从外面打开了别的片子：收起合集；正在一起看的不收');
    ok(/active: shown == e\.id/.test(feed) && /entries\.firstIndex \{ \$0\.id == shown \}/.test(feed), '正对着哪一部、页码点看的是真的停在哪');
    ok(/\.task\(id: page\) \{ await realign\(page, proxy\) \}/.test(feed) && /\.onChange\(of: current\) \{ _, id in settle\(on: id, page: page\) \}/.test(feed), '一页的高变了就重新对齐');
    // 关闭钮放哪一边：用源码里那一行真的算
    const duo = code('Cuven/UI/DuoNav.swift');
    swift.push([null, `
    func at(_ l: CGFloat, _ t: CGFloat) -> Bool { column(EdgeInsets(leading: l, trailing: t)) }
    ok(at(0, 84), "iPhone Duo 折起（状态栏在右边那一列）：放进那一列")
    ok(!at(62, 62) && !at(59, 59), "普通 iPhone 横拿：两边一样宽，叉在右上角，不会被灵动岛盖住")
    ok(!at(84, 0), "那一列在左边：叉还在右上角")
    ok(!at(0, 0), "竖拿的 iPhone")
    UIDevice.current.userInterfaceIdiom = .pad
    ok(!at(0, 84), "iPad 没有这一列")
  `, `struct EdgeInsets { var leading: CGFloat, trailing: CGFloat }
enum Idiom { case phone, pad }
@MainActor final class UIDevice { static let current = UIDevice(); var userInterfaceIdiom = Idiom.phone }
@MainActor enum DuoLayout {
${cut(duo, 'static func hasSideColumn(leading: CGFloat')}
}
@MainActor static func column(_ ins: EdgeInsets) -> Bool {
${(/^\s*let column = .*$/m.exec(feed) || ['let column = false'])[0]}
    return column
}`]);
    // 折起 / 展开 / 转屏：系统把滚动位置报成 nil、报成按旧位置算出来的另一部
    swift.push([null, `
    let f = Feed(), proxy = ScrollViewProxy()
    f.current = "1"; f.shown = "1"
    await f.realign(669, proxy)
    ok(proxy.log.isEmpty && f.aligned == 669, "第一次排版：记下一页多高，不用对齐")
    func report(_ id: String?, _ page: CGFloat) { f.current = id; f.settle(on: id, page: page) }
    report("5", 669)
    ok(f.shown == "5" && f.mounts == 1 && f.taps == 1, "刷到第五部：换上它的预告片，震一下")
    report("5", 669)
    ok(f.mounts == 1 && f.taps == 1, "同一部报两次只算一次")

    let turn = Task { @MainActor in await f.realign(951, proxy) }
    report(nil, 951)
    report("3", 951)
    ok(f.shown == "5" && f.mounts == 1 && f.taps == 1, "窗口刚变：报的 nil、第三部都不认，预告片接着放第五部的")
    await turn.value
    same(proxy.log, ["5 顶 不动画"], "重新对齐的是刚才那一部")
    ok(f.shown == "5" && f.aligned == 951 && f.mounts == 1 && f.taps == 1, "对齐好了：没换、没震；系统没再报、手上还是那个第三部，也不认它")
    report("5", 951)
    ok(f.shown == "5" && f.mounts == 1 && f.taps == 1, "系统补报第五部：不算换")
    report("6", 951)
    ok(f.shown == "6" && f.mounts == 2, "对齐以后照常认")
    report(nil, 951)
    ok(f.shown == "6" && f.mounts == 2 && f.taps == 2, "窗口没变、系统也报了一下 nil：不震、不换预告片，页码点不跳回第一颗")
    f.current = "6"

    f.held = true
    let quick = Task { @MainActor in await f.realign(669, proxy) }
    for _ in 0..<20 { await Task.yield() }
    report("7", 669)
    ok(f.shown == "6" && proxy.log.last == "6 顶 不动画", "还在对齐")
    f.held = false
    await quick.value
    ok(f.shown == "7" && f.mounts == 3, "这一会儿里人自己滑了一部：对齐完补认")

    f.held = true
    let half = Task { @MainActor in await f.realign(500, proxy) }
    for _ in 0..<20 { await Task.yield() }
    half.cancel()
    report("2", 700)
    await half.value
    ok(f.shown == "7", "窗口接着又变（拖着分屏的边）：前一次作废，不会认错")
    f.held = false
    await f.realign(700, proxy)
    ok(proxy.log.last == "7 顶 不动画" && f.aligned == 700, "最后那一次对齐的还是原来那一部")

    f.held = true
    let there = Task { @MainActor in await f.realign(500, proxy) }
    for _ in 0..<20 { await Task.yield() }
    there.cancel()
    await there.value
    f.held = false
    report("4", 700)
    ok(f.shown == "7", "变过去又马上变回来（退到后台时系统横竖各截一张图）：报的也不认")
    proxy.log = []
    await f.realign(700, proxy)
    ok(proxy.log == ["7 顶 不动画"] && f.aligned == 700, "回到原来的大小也重新对一次")
    report("8", 700)
    ok(f.shown == "8", "对好了照常认")
  `, `struct UnitPoint { var name: String; static let top = UnitPoint(name: "顶") }
struct Transaction { var disablesAnimations = false }
nonisolated(unsafe) static var quiet = false
static func withTransaction(_ t: Transaction, _ f: () -> Void) { quiet = t.disablesAnimations; f(); quiet = false }
@MainActor final class ScrollViewProxy { var log: [String] = []; func scrollTo(_ id: String, anchor: UnitPoint) { log.append(id + " " + anchor.name + (quiet ? " 不动画" : " 动画")) } }
@MainActor final class Feed {
    var current: String?, shown: String?, aligned: CGFloat = 0, mounts = 0, taps = 0
    func mountCurrent() { mounts += 1 }
    /// 等那 300 毫秒的替身：什么时候放行由测试说
    var held = false
    func wait() async { while held, !Task.isCancelled { await Task.yield() } }
    @MainActor struct Haptics { static var feed: Feed?; static func selection() { feed?.taps += 1 } }
    init() { Haptics.feed = self }
${open(cut(feed, 'private func settle(on id: String?'))}
${open(cut(feed, 'private func realign(').replace(/try\? await Task\.sleep\(for: \.milliseconds\(\d+\)\)/, 'await wait()'))}
}`]);
  }

  // ── 详情页：「+」菜单开着时窗口变了；断网以后重取 ──────────────────
  {
    const chrome = cut(detail, 'private struct MovieDetailChrome');
    ok(/onChange\(of: arc\) \{ _, on in if !on \{ folded\(\) \} \}/.test(chrome) && /onGeometryChange\(for: CGSize\.self\) \{ \$0\.size \} action: \{ _ in if arcOpen \{ folded\(\) \} \}/.test(chrome),
      '「+」菜单开着时转屏、展开：收起来，页面不再一直糊着');
    ok(/arcOpen = false\s*anchor\.frozen = false/.test(cut(chrome, 'private func folded()')), '收起时「+」马上跟到新的位置');
    ok(!/arcAnchor\.rect = |arcAnchor\.leading = /.test(detail), '「+」的位置只经 place 写');
    swift.push([null, `
    let a = DetailArcAnchor()
    func box(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y, width: 48, height: 48) }
    a.place(box(300, 500)); a.place(leading: 20)
    ok(a.rect == box(300, 500) && a.leading == 20, "平常：跟着那一格")
    a.frozen = true
    a.place(box(280, 480)); a.place(leading: 40)
    a.place(box(700, 300)); a.place(leading: 60)
    ok(a.rect == box(300, 500) && a.leading == 20, "菜单开着：不跟着后面的页面挪")
    a.frozen = false
    ok(a.rect == box(700, 300) && a.leading == 60, "收起来：补到最后挪到的地方（以前留在旧坐标，要滚动一下才归位）")
    a.place(box(700, 100))
    a.frozen = true
    a.frozen = false
    ok(a.rect == box(700, 100), "开了又收、中间没挪过：不会跳回上次记着的")
    a.frozen = false
    ok(a.rect == box(700, 100), "没开着时再收一次：不动")
    a.place(box(700, -100))
    ok(a.rect == box(700, -100), "滚出屏幕顶上的那一下照写（「+」跟着藏起来）")
    a.place(box(700, -400))
    ok(a.rect == box(700, -100), "滚出去以后不再每帧写")
    a.place(box(700, -20))
    ok(a.rect == box(700, -20), "一露头就接着写")
  `, `${cut(arc, 'final class DetailArcAnchor').replace(/@ObservationIgnored /g, '').replace('final class', '@MainActor final class').replace(/\}\s*$/, '')}
${['func place(_ r: CGRect)', 'func place(leading x', 'func catchUp()'].map(m => cut(detail, m)).join('\n')}
}`]);
    const movie = cut(detail, 'struct MovieDetailView: View'), hero = cut(detail, 'struct DetailHeroBackdrop: View');
    ok(/\.task\(id: NetworkAuto\.shared\.reconnectCount\) \{\s*let m = await model\.fullMeta\(for: given\)\s*if !Task\.isCancelled \{ full = m \}/.test(movie), '没网时打开的详情页：网回来了，演员、剧照那几段重问');
    ok(/askKey: String \{ "\\\(given\.path\)@\\\(NetworkAuto\.shared\.reconnectCount\)" \}/.test(movie) && /\.task\(id: askKey\) \{/.test(movie), '预告片也重问');
    ok(/if !Task\.isCancelled \{ trailers = t \}/.test(movie), '被换下的那一次不拿空的盖掉预告片');
    ok(/let ask = "\\\(key\)@\\\(NetworkAuto\.shared\.reconnectCount\)"/.test(hero) && /\.task\(id: ask\)/.test(hero), '头图没取到的重取');
    ok(/reconnect: NetworkAuto\.shared\.reconnectCount/.test(cut(design, 'struct DSBlurFadeImage: View')), '主页头图没取到的重取');
  }

  // ── 登录页 ───────────────────────────────────────────────────────
  {
    const flow = cut(login, 'final class LoginFlow');
    swift.push([null, `
    let f = LoginFlow()
    func settle() async { for _ in 0..<500 where f.said == "正在查找账户…" { try? await Task.sleep(for: .milliseconds(1)) } }
    ok(f.primaryTitle == "继续" && !f.primaryEnabled, "还没输：「继续」，点不了")
    f.input = "a@b.co"
    f.resolveAccount()
    await settle()
    ok(f.primaryTitle == "重试" && f.primaryEnabled, "没网、查不到账户：按钮换成「重试」，点得了")
    ok(f.said.contains("无法连接") && f.asked == nil, "说清楚没连上，不动光标")
    await f.signinSubmit()
    await settle()
    ok(SecurityAPI.asks == 2 && f.primaryTitle == "重试", "再点一次真的又问了一次，还是没网就还能再点")
    SecurityAPI.reply = .success(.init(exists: true, name: "小明"))
    await f.signinSubmit()
    ok(f.primaryTitle == "继续" && !f.primaryEnabled, "正在查的那一会儿点不了，不会连着问好几次")
    await settle()
    ok(f.mode == .login && f.primaryTitle == "登录", "网回来了：认出账户，变回「登录」")
    ok(f.asked == .password && !f.primaryEnabled && f.logins == 0, "光标到密码框；没输密码还是点不了，也没有替人登录")
    f.password = "x"
    ok(f.primaryEnabled, "输了密码就能登录")
    await f.signinSubmit()
    ok(f.logins == 1 && SecurityAPI.asks == 3, "这时按下去是登录，不是重查")
    SecurityAPI.reply = .failure(.init(status: 503, message: "服务暂时不可用"))
    f.resolveAccount()
    await settle()
    ok(f.primaryTitle == "重试" && f.said == "服务暂时不可用", "服务器出错也一样能重试")
    f.input = ""
    f.resolveAccount()
    ok(f.primaryTitle == "继续" && !f.primaryEnabled, "清空了就变回去")
    SecurityAPI.reply = .success(.init(exists: false))
    f.input = "a@b.co"
    f.resolveAccount()
    await settle()
    ok(f.primaryTitle == "继续" && !f.primaryEnabled, "查到了、没有这个账户：不是没连上，不叫人重试")
  `, `enum LoginFocus { case password }
@MainActor enum SecurityAPI {
    struct Found { var exists: Bool, disabled: Bool? = nil, name: String? = nil }
    struct Failure: Error { var status = 0, message = ""; var isNetwork: Bool { status == 0 } }
    static var reply: Result<Found, Failure> = .failure(Failure()), asks = 0
    static func lookup(_ e: String) async -> Result<Found, Failure> {
        asks += 1
        try? await Task.sleep(for: .milliseconds(3))
        return reply
    }
}
@MainActor final class LoginFlow {
    enum Pane { case signin }
    enum Mode { case idle, login }
    enum Tone { case plain, found, good, bad }
    var mode: Mode = .idle, input = "", password = "", accountFound = false, faceIDUnavailable = false, busy = false
    var user = "", userEmail = "", notice: String?, lastResolved = "", seq = 0, checkTask: Task<Void, Never>?
    var said = "", asked: LoginFocus?, logins = 0
    func set(_ p: Pane, _ text: String, _ tone: Tone = .plain) { said = text }
    func request(_ f: LoginFocus?) { asked = f }
    func passwordLogin() async { logins += 1 }
${(/^\s*private\(set\) var lookupFailed = false$/m.exec(flow) || [''])[0].replace('private(set) ', '')}
${['static func isEmail(', 'private func resetSignin()', 'func resolveAccount(', 'private func resolve(', 'var primaryTitle: String', 'var primaryEnabled: Bool', 'func signinSubmit()'].map(m => open(cut(flow, m))).join('\n')}
}`]);

    // 落地页：为什么要重新登录
    ok(/notice: L10n\.t\(why \?\? account\.signOutNotice\)/.test(login) && /why = account\.signOutNotice\s*let f = LoginFlow\(account: account\)/.test(login), '落地页说为什么要重新登录；进了账号密码再退回来还在');
    ok(/a\.notice == b\.notice/.test(landing) && /if let notice \{\s*Text\(notice\)/.test(landing), '前景按这句话重画');
    ok(/fitted\(titleHeight: titleHeight, noticeHeight: notice == nil \? 0 : noticeHeight\)/.test(landing), '排版给它留位置');
    swift.push([null, `
    let phones: [(String, CGSize, EdgeInsets)] = [
        ("SE", CGSize(width: 375, height: 667), EdgeInsets(top: 20, leading: 0, bottom: 0, trailing: 0)),
        ("iPhone", CGSize(width: 402, height: 874), EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)),
        ("Pro Max", CGSize(width: 440, height: 956), EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)),
        ("Duo 折起", CGSize(width: 458, height: 669), EdgeInsets(top: 0, leading: 0, bottom: 21, trailing: 84)),
        ("Duo 折起横拿", CGSize(width: 669, height: 458), EdgeInsets(top: 0, leading: 0, bottom: 21, trailing: 84)),
        ("Duo 展开竖拿", CGSize(width: 669, height: 951), EdgeInsets(top: 40, leading: 0, bottom: 21, trailing: 0)),
        ("Duo 展开横拿", CGSize(width: 951, height: 669), EdgeInsets(top: 0, leading: 0, bottom: 21, trailing: 90)),
        ("iPhone 横拿", CGSize(width: 874, height: 402), EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62)),
        ("iPad", CGSize(width: 1024, height: 1366), EdgeInsets(top: 32, leading: 0, bottom: 20, trailing: 0)),
    ]
    for (name, size, safe) in phones {
        let base = LoginLandingLayout(size: size, safe: safe)
        for big in [CGFloat(1), 1.35] {
            let title = base.titleSize * 1.2 * big
            let bare = base.fitted(titleHeight: title)
            same(bare, base.fitted(titleHeight: title, noticeHeight: 0), name + "：没有那句话时和以前一样")
            for lines in [CGFloat(1), 2] {
                let h = base.linkSize * 1.2 * big * lines
                let l = base.fitted(titleHeight: title, noticeHeight: h)
                let n = name + "，字 \\(big) 倍，\\(Int(lines)) 行"
                ok(l.noticeTop >= l.textTop + title, n + "：在标题下面，不压着标题")
                ok(l.linkCenterY - l.linkHeight / 2 >= l.noticeTop + h, n + "：不压着「还没有资格？」那一行")
                ok(l.linkCenterY + l.linkHeight / 2 <= l.primaryTop, n + "：那一行也不压着按钮")
                ok(l.iconRect.maxY < l.textTop, n + "：图标在标题上面")
                ok(l.iconRect.minY >= safe.top, n + "：图标不顶出去（\\(l.iconRect.minY)）")
                ok(l.primaryTop == bare.primaryTop && l.secondaryTop == bare.secondaryTop, n + "：按钮不动")
            }
        }
    }
    let l = LoginLandingLayout(size: phones[1].1, safe: phones[1].2)
    same(l.fitted(titleHeight: 34, noticeHeight: 18).textTop, l.fitted(titleHeight: 34).textTop, "普通手机上放得下：标题不挪地方")
  `, `struct EdgeInsets { var top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat }
${cut(landing, 'struct LoginLandingLayout: Equatable')}`]);

    // 申请早期访问：网慢，人已经走了才失败
    const page = cut(early, 'struct EarlyAccessView: View');
    ok(/if trip\.left \{ Self\.tell\(why\) \} else \{ complain\(why\) \}/.test(page), '申请没交上：人还在这一页写红字，走了用弹窗说');
    ok(/trip\?\.left = true\s*onBack\(\)/.test(cut(page, 'private func leave()')) && (page.match(/onBack\(\)/g) || []).length === 1 && !/onBack: onBack/.test(page), '每一条离开的路都记下人走了');
    ok(!/L\("|[一-鿿]/.test((/UIAlertController\([^\n]*/.exec(page) || ['一'])[0]), '那一页只有英文，弹窗也是');
  }

  // ── 登录的设备：「更改密码」真的能改 ───────────────────────────────
  {
    const sheet = cut(devices, 'private struct ChangePasswordSheet: View');
    ok(/Button\(L\("更改密码"\)\) \{ changingPassword = true \}/.test(devices) && /\.sheet\(isPresented: \$changingPassword\) \{\s*ChangePasswordSheet/.test(devices), '清单下面有「更改密码」');
    swift.push([null, `
    var changed = 0
    func sheet(_ c: String, _ n: String, _ a: String) -> Sheet { SecurityAPI.sent = []; changed = 0; let s = Sheet { changed += 1 }; s.current = c; s.new = n; s.again = a; return s }
    func settle(_ s: Sheet) async { for _ in 0..<200 where s.saving { try? await Task.sleep(for: .milliseconds(1)) } }
    ok(!sheet("", "Abcdef12", "Abcdef12").ready, "没输现在的密码：点不了")
    ok(!sheet("old", "abcdef12", "abcdef12").ready, "新密码不够强：点不了")
    same(sheet("old", "abcdef12", "").status, .info("还需要一个大写字母或符号"), "说缺哪一样（和登录页「设定新密码」同一条规矩）")
    same(sheet("old", "Abcdef12", "Abcdef1").status, .info("两次输入的密码不一致。"), "两遍不一样")
    same(sheet("old", "", "").status, .empty, "还没输：不说什么")

    var s = sheet("old", "Abcdef12", "Abcdef12")
    ok(s.ready, "都对了")
    s.save()
    s.save()
    await settle(s)
    same(SecurityAPI.sent, ["old>Abcdef12"], "连点两下只交一次")
    ok(changed == 1 && s.closed && s.failure == nil, "改好了：收起来，外面说一声、重取清单")

    SecurityAPI.reply = .failure(.init(status: 401, message: "当前密码不对"))
    s = sheet("bad", "Abcdef12", "Abcdef12")
    s.save()
    await settle(s)
    same(s.status, .error("当前密码不对"), "输错了：说清楚，留在这里再输")
    ok(!s.closed && changed == 0 && s.ready, "没改成不关")
    SecurityAPI.reply = .failure(.init())
    s.save()
    await settle(s)
    same(s.status, .error("未接入互联网。请检查网络连接后重试。"), "没网")
  `, `enum L10n { static func t(_ s: String) -> String { s } }
enum ProfileStatus: Equatable { case empty, info(String), success(String), error(String) }
@MainActor enum Haptics { static func success() {}; static func error() {} }
${cut(code('Cuven/Core/Account.swift'), 'enum PasswordRule {')}
@MainActor enum SecurityAPI {
    struct OK {}
    struct Failure: Error { var status = 0, message = ""; var isNetwork: Bool { status == 0 } }
    static var reply: Result<OK, Failure> = .success(OK()), sent: [String] = []
    static func changePassword(current: String, new: String) async -> Result<OK, Failure> {
        sent.append(current + ">" + new)
        try? await Task.sleep(for: .milliseconds(3))
        return reply
    }
}
@MainActor final class Sheet {
    enum Field { case current, new, again }
    let onChanged: () -> Void
    var current = "", new = "", again = "", saving = false, failure: String?, focus: Field?, closed = false
    init(_ f: @escaping () -> Void) { onChanged = f }
    func dismiss() { closed = true }
${['private var ready: Bool', 'private var status: ProfileStatus', 'private func save()'].map(m => open(cut(sheet, m))).join('\n')}
}`]);
  }

  // ── 演员页：没网时不再一直转圈 ─────────────────────────────────────
  ok(/\.task\(id: askKey\)/.test(actor) && /askKey: String \{ "[^\n]*tries[^\n]*NetworkAuto\.shared\.reconnectCount/.test(actor), '演员资料：按了「重试」、网回来了再问一次');
  ok(/if state == \.failed \{\s*Button\(L\("重试"\)\) \{ tries \+= 1 \}/.test(actor), '没问到的给「重试」');
  swift.push([null, `
    same(ActorNoWorks(asked: false, found: false, hasID: true), .loading, "还在问：转圈")
    same(ActorNoWorks(asked: true, found: false, hasID: true), .failed, "没问到：说没载入，不再一直转圈")
    same(ActorNoWorks(asked: true, found: true, hasID: true), .empty, "问到了：片库里没有他的作品")
    same(ActorNoWorks(asked: false, found: false, hasID: false), .empty, "没有编号、问不了的：不转圈，也不给没用的「重试」")
  `, cut(actor, 'enum ActorNoWorks: Equatable')]);

  // ── 年份：系统日历选了佛历、日本历的手机 ───────────────────────────
  for (const f of ['Cuven/UI/HomeView.swift', 'Cuven/UI/HomeShowcases.swift', 'Cuven/UI/LoginCoverPlane.swift', 'Cuven/Core/Stores.swift'])
    ok(!/Calendar\.current\.component\(\.year/.test(code(f)) && /FilmYears\.current\(\)/.test(code(f)), f + '：今年是公历的今年');
};
