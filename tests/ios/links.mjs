// 用户自己服务器上的影片（ext:…）在 App 外面也和片库里的一样：小组件、通知、分享来的链接点了打得开，小组件上有最新加入的、有图。
// 从源码里原样剪出来、配上替身真的跑
export default ({ read, code, cut, ok, swift }) => {
  const st = code('Cuven/Core/Stores.swift'), xs = code('Cuven/External/ExternalStore.swift'), xb = code('Cuven/External/ExternalBrowse.swift');
  const pre = code('Cuven/Core/Precache.swift'), widget = code('Cuven/Core/WidgetExport.swift'), detail = code('Cuven/UI/WebDetail.swift');
  const open = s => s.replace(/@ObservationIgnored /g, '').replace(/\bprivate(\(set\))? /g, '');
  const from = (src, marks) => marks.map(m => { const s = cut(src, m); ok(s, '找得到：' + m); return open(s); }).join('\n');

  // ── 什么时候再找一次、再写一次 ──
  const set = cut(st, 'func setShelf(_ s: ExternalShelf)');
  ok(/^\s*defer \{ retryPendingLink\(\) \}\s*guard s != shelf/m.test(set), '外接的并进来了：等着的链接再找一次，和上次存的一样也算读好了');
  ok(/WidgetExport\.shared\.schedule\(\)/.test(set) && set.indexOf('schedule()') > set.indexOf('dataVersion'), '外接的换了：小组件跟着写，部数没变也写');
  ok(/WidgetExport\.shared\.schedule\(\)/.test(cut(st, 'private func persist(upload')), '继续观看变了：外接的也写');

  // ── 链接 ──
  const links = ['func openLink(_ url: URL)', 'private func dropLink()', 'func retryPendingLink()', 'private func isLoading(_ t', 'private func usedPath(', 'private func resolveSeriesLink(', 'private func resolveLink(',
    'func season(path: String)', 'func season(ofShow path: String)', 'private static func card('];
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    let store = ExternalStore.shared
    func settle(_ c: () -> Bool) async { for _ in 0..<2000 where !c() { try? await Task.sleep(for: .milliseconds(2)) } }
    /// 片库已经在了；用户有一台服务器，清单还没读进来
    func model(servers: [String] = ["s"]) -> AppModel {
        store.user = "u"; store.servers = servers; store.asked = []; store.answer = nil
        Precache.shared.items = [:]; WidgetExport.shared.paths = []
        let m = AppModel()
        m.ownVideos = [Video(path: "/a.mkv", id: 1)]; m.ownSeries = [Series(path: "/tv/甲", show: "甲")]
        m.libraryFetched = true; m.seriesFetched = true
        return m
    }
    func film(_ p: String, _ id: Int? = nil) -> URL { DeepLink.movie(path: p, tmdbID: id) }

    var m = model()
    m.openLink(film("/a.mkv", 1))
    same(m.openRequest, .movie("/a.mkv"), "片库里的：马上打开"); same(store.asked, [], "不去问服务器")

    // 片库载入了，外接的还没有：以前这时就说「没有找到这部影片」
    m = model()
    store.answer = { await settle { !m.shelf.videos.isEmpty } }
    m.openLink(film("ext:s/9"))
    ok(m.openRequest == nil && !m.linkMissing, "外接的清单还没读进来：先等着")
    await settle { !store.asked.isEmpty }
    m.arrive([Video(path: "ext:s/9", id: 9)])
    same(m.openRequest, .movie("ext:s/9"), "读进来了：打开它"); ok(!m.linkMissing && m.pendingLink == nil, "不说找不到")
    try? await Task.sleep(for: .milliseconds(30))
    ok(!m.linkMissing, "问完了也不再说")

    // 清单里没有它（大的服务器只记着最新的和用过的）：小组件上写着是哪一部，只问那一部
    m = model()
    WidgetExport.shared.paths = ["/x.mkv", "ext:s/77"]
    store.answer = { m.arrive([Video(path: "ext:s/77", id: 7)]) }
    m.openLink(film("ext:s/77", 7))
    await settle { m.openRequest != nil }
    same(m.openRequest, .movie("ext:s/77"), "问到了：打开"); same(store.asked, ["ext:s/77 7"], "只问了一次，问的就是它")

    // 系统搜索里点的，是翻库时看到过的：片库里没有，记着它在哪儿，也只问那一部（按编号问不了的服务器也打得开）
    m = model(); ExternalSeenFilms.shared.paths = ["ext:s/老片"]
    store.answer = { m.arrive([Video(path: "ext:s/老片", id: 78)]) }
    m.openLink(film("ext:s/老片", 78))
    await settle { m.openRequest != nil }
    same(m.openRequest, .movie("ext:s/老片"), "翻到过的老片：打开"); same(store.asked, ["ext:s/老片 78"], "问的就是它"); ExternalSeenFilms.shared.paths = []

    // 分享来的：对方的路径不认得，拿编号去问
    m = model()
    store.answer = { m.arrive([Video(path: "ext:s/别的", id: 42)]) }
    m.openLink(film("ext:t/1", 42))
    await settle { m.openRequest != nil }
    same(m.openRequest, .movie("ext:s/别的"), "自己服务器上有同一部：打开自己的"); same(store.asked, ["- 42"], "路径不认得，只有编号")

    // 真没有
    m = model()
    m.openLink(film("ext:s/404", 404))
    await settle { m.linkMissing }
    ok(m.linkMissing && m.openRequest == nil && m.pendingLink == nil, "都问过了还没有：说找不到")
    m.linkMissing = false; m.arrive([Video(path: "ext:s/404", id: 404)])
    ok(m.openRequest == nil && !m.linkMissing, "说过就完了：后来有了也不忽然把人带走"); same(store.asked.count, 1, "没有一遍遍问")
    m = model()
    store.answer = { try? await Task.sleep(for: .seconds(9)) }
    let t0 = Date()
    m.openLink(film("ext:s/9"))
    await settle { m.linkMissing }
    ok(m.linkMissing && Date().timeIntervalSince(t0) < 5, "服务器不回话：到点就说，不一直等")
    m = model(servers: [])
    m.openLink(film("/没有.mkv", 5))
    ok(m.linkMissing && store.asked.isEmpty, "没加过服务器的：和以前一样马上说")

    // 换一条链接
    m = model()
    store.answer = { try? await Task.sleep(for: .milliseconds(40)) }
    m.openLink(film("ext:s/1")); m.openLink(film("/a.mkv", 1))
    try? await Task.sleep(for: .milliseconds(80))
    ok(m.openRequest == .movie("/a.mkv") && !m.linkMissing, "又点了一条：前一条作废，不再说找不到")

    // 片库自己的还没到
    m = model(); m.ownVideos = []; m.libraryFetched = false; m.shelf.videos = [Video(path: "ext:s/2", id: 2)]
    m.openLink(film("/a.mkv", 1))
    try? await Task.sleep(for: .milliseconds(20))
    ok(!m.linkMissing && store.asked.isEmpty, "只有外接的先到了：片库里的还说不准，接着等")
    m.ownVideos = [Video(path: "/a.mkv", id: 1)]; m.libraryFetched = true; m.retryPendingLink()
    same(m.openRequest, .movie("/a.mkv"), "片库到了：打开")
    m = model(); m.ownVideos = []; m.libraryFetched = false; WidgetExport.shared.paths = ["ext:s/3"]
    store.answer = { m.arrive([Video(path: "ext:s/3", id: 3)]) }
    m.openLink(film("ext:s/3")); await settle { m.openRequest != nil }
    same(m.openRequest, .movie("ext:s/3"), "知道是自己服务器上的：片库连不上也打得开")

    // 没登录
    m = model(); store.user = nil; store.servers = []
    m.openLink(film("ext:s/9"))
    ok(!m.linkMissing && m.pendingLink != nil, "没登录：不在登录页上说找不到，登录了再找")
    store.user = "u"; m.arrive([Video(path: "ext:s/9", id: 9)])
    same(m.openRequest, .movie("ext:s/9"), "登录以后打开")

    // 几个版本
    m = model(); m.shelf.videos = [Video(path: "ext:s/9~4k", id: nil), Video(path: "ext:s/9", id: nil), Video(path: "ext:s/99", id: nil)]
    m.openLink(film("ext:s/9~4k")); same(m.openRequest, .movie("ext:s/9~4k"), "链接说的那个版本")
    m = model(); m.shelf.videos = [Video(path: "ext:s/99", id: nil), Video(path: "ext:s/9~new", id: nil)]; m.watchlist.items = [.init(key: "ext:s/9~old")]
    m.openLink(film("ext:s/9~old")); same(m.openRequest, .movie("ext:s/9~new"), "那个版本换掉了：还是这一部，不认成编号像的")
    // 下载好了那条通知：编号是下载那时的
    m = model(); Precache.shared.items = ["d1": .init(path: "/a.mkv", series: nil)]
    m.openLink(DeepLink.movie(pathID: "d1")); same(m.openRequest, .movie("/a.mkv"), "下载以后文件挪过：照样打得开")

    // 剧
    let whole = Series(path: "ext:s/tv/x", show: "乙"), one = Series(path: "ext:s/tv/y/1", show: "丙"), two = Series(path: "ext:s/tv/y/2", show: "丙")
    func show(_ link: String, _ have: [Series], known: String? = nil) async -> Route? {
        let m = model(); m.shelf.series = have
        if let known { m.playback.entries["e"] = .init(path: known + "/e", seriesPath: known) }
        m.openLink(DeepLink.series(path: link))
        await settle { m.openRequest != nil || m.linkMissing }
        return m.linkMissing ? nil : m.openRequest
    }
    var to = await show("ext:s/tv/y/2", [one, two]); same(to, .series("ext:s/tv/y/2"), "某一季")
    to = await show("ext:s/tv/x", [whole, one]); same(to, .series("ext:s/tv/x"), "整部剧")
    to = await show("ext:s/tv/x/3", [one, whole]); same(to, .series("ext:s/tv/x"), "某一季，可这里还没点开过、不知道有哪几季：打开这部剧")
    to = await show("ext:s/tv/y", [one, two]); same(to, .series("ext:s/tv/y/1"), "整部剧的链接，后来点开过了：这部剧那张卡")
    to = await show("ext:s/tv/y/7", [one, two], known: "ext:s/tv/y/7"); same(to, .series("ext:s/tv/y/1"), "正在看的那一季没有了：还是这部剧")
    to = await show("ext:s/tv/z/1", [one, two, whole]); same(to, nil, "别的剧：不乱开")
    to = await show("ext:s/tv/k/1", [Series(path: "ext:s/tv/k/1", show: "甲")]); same(to, .series("ext:s/tv/k/1"), "片库里有同一季、没另出卡的：照样打开它")
    to = await show("/tv/甲", [one]); same(to, .series("/tv/甲"), "片库里的剧和以前一样")

    // 去服务器上问什么
    let s = Seeker()
    await s.seek("ext:m/9~2", film: 5); same(s.log, ["读好存着的", "film ext:m/9~2"], "媒体服务器上的：只问那一部")
    s.log = []; await s.seek("ext:m/tv/x/2", film: nil); same(s.log, ["读好存着的", "show ext:m/tv/x/2"], "剧也是")
    s.log = []; await s.seek("ext:w/ab", film: nil); same(s.log, ["读好存着的", "等读完"], "WebDAV 没有按编号问的：等清单读完")
    s.log = []; await s.seek(nil, film: 5); same(s.log, ["读好存着的", "look 5", "等读完"], "只有编号的：每台问一句")
  `, `
${cut(code('Cuven/Core/Requests.swift'), 'struct CatalogTitle: Hashable, Sendable')}
${cut(code('Cuven/Core/DeepLink.swift'), 'enum DeepLink {')}
enum PrecacheFiles { ${cut(pre, 'static func id(for path: String)')} }
enum DemoData { static let enabled = false }
struct Video: Equatable { var path: String, id: Int? }
struct Meta { var id: Int? }
struct Series: Equatable { var path: String, show: String, episodes = 1; var isWhole: Bool { ExternalPath.tv(path).map { $0.season == nil } ?? false } }
struct Route: Equatable { var path: String; static func movie(_ v: Video) -> Route { movie(v.path) }; static func series(_ s: Series) -> Route { series(s.path) }
    static func movie(_ p: String) -> Route { Route(path: "m:" + p) }; static func series(_ p: String) -> Route { Route(path: "s:" + p) } }
@MainActor final class Precache { struct Item { var path: String, series: String? }; static let shared = Precache(); var items: [String: Item] = [:] }
@MainActor final class WidgetExport { static let shared = WidgetExport(); var paths: [String] = [] }
@MainActor final class ExternalSeenFilms { static let shared = ExternalSeenFilms(); var paths: [String] = []; func path(of link: String) -> String? { paths.first { PrecacheFiles.id(for: $0) == link } } }
@MainActor final class ExternalStore {
    static let shared = ExternalStore()
    var user: String?, servers: [String] = [], asked: [String] = [], answer: (@MainActor () async -> Void)?
    func seek(_ path: String?, film tmdb: Int?) async { asked.append("\\(path ?? "-") \\(tmdb ?? 0)"); await answer?() }
${from(xs, ['static func first<T: Sendable>('])}
}
@MainActor final class AppModel {
    struct Shelf { var videos: [Video] = [], series: [Series] = [] }
    struct Entry { var path: String, seriesPath: String? }
    struct Wish { var key: String }
    final class Playback { var entries: [String: Entry] = [:] }
    final class Watchlist { var items: [Wish] = [] }
    let playback = Playback(), watchlist = Watchlist()
    var ownVideos: [Video] = [], ownSeries: [Series] = [], shelf = Shelf(), libraryFetched = false, seriesFetched = false
    var openRequest: Route?, linkMissing = false, pendingLink: DeepLink.Target?, linkSeek: Task<Void, Never>?, linkSought: String?
    var videos: [Video] { ownVideos + shelf.videos }
    var movies: [Video] { videos }
    /// 片库里有同一部的，外接的不另出卡
    var series: [Series] { ownSeries + shelf.series.filter { s in !ownSeries.contains { $0.show == s.show } } }
    var uniqueSeries: [Series] { var seen = Set<String>(); return series.filter { seen.insert($0.show).inserted } }
    func showKey(_ s: Series) -> String { s.show }
    static func preferredSeason(_ a: Series, over b: Series) -> Bool { false }
    func meta(_ v: Video) -> Meta? { Meta(id: v.id) }
    func video(path: String) -> Video? { videos.first { $0.path == path } }
    func arrive(_ v: [Video]) { shelf.videos = v; retryPendingLink() }
${from(st, links).replace('within: 12)', 'within: 0.5)')}
}
@MainActor final class Seeker {
    var log: [String] = []
    func waitReady() async { log.append("读好存着的") }
    func waitRead() async { log.append("等读完") }
    func server(_ id: String?) -> ExternalServer? { id == "m" ? ExternalServer(id: "m", kind: .emby, name: "", base: "", username: "") : id == "w" ? ExternalServer(id: "w", kind: .webdav, name: "", base: "", username: "") : nil }
    func open(film path: String) async { log.append("film " + path) }
    func open(show path: String) async throws { log.append("show " + path) }
    func look(for w: ExternalWanted) async { log.append("look \\(w.tmdb ?? 0)\\(w.isMovie ? "" : " 剧")\\(w.names.isEmpty ? "" : " 带了名字")") }
${from(xb, ['func seek(_ path: String?'])}
}`]);

  // ── 小组件：写出去的那一份 ──
  const parts = ['func schedule(after seconds', 'func flush()', 'var paths: [String]', 'private struct Pick {', 'private func export()', 'private static func picks(', 'private static func newLine(', 'private static func bytes(',
    'private static func store(', 'private static func storeLogo(', 'nonisolated private static func digest(', 'private static func copy(', 'private static func prune('];
  ok(!/URLSession/.test(widget), '小组件的图不自己去下：用户自己服务器上的要走认得它证书的那个出口');
  swift.push([null, `
    func settle(_ c: () -> Bool) async { for _ in 0..<2000 where !c() { try? await Task.sleep(for: .milliseconds(2)) } }
    // 最新加入：电影、剧集一起，片库的和用户自己服务器上的一起，新的在前
    let m = AppModel()
    m.movies = [Video(path: "ext:s/9", added: "2026-12-22"), Video(path: "/a.mkv", added: "2026-12-20"), Video(path: "/b.mkv", added: "2026-12-01")]
    m.series = [Series(path: "/tv/s/2", show: "甲", added: "2026-12-10"), Series(path: "ext:s/tv/x", show: "乙", added: "2026-12-21", year: "2025"), Series(path: "/tv/s/1", show: "甲", added: "2026-12-09"), Series(path: "/tv/没资料", show: "丙", added: "2026-12-30", ready: false)]
    same(m.newestEntries(4).map(\\.id), ["m:ext:s/9", "s:ext:s/tv/x", "m:/a.mkv", "s:/tv/s/2"], "新的在前；一部剧一张；没有海报的不放")
    let only = AppModel(); only.series = [m.series[1]]
    same(only.newestEntries(6).map(\\.id), ["s:ext:s/tv/x"], "只有剧集的也有")
    let w = WidgetExport(); w.model = m
    var got = WidgetExport.picks(m).1.map(\\.item)
    same(got.map(\\.link).prefix(2).map { String($0.prefix(15)) }, ["cuven://movie/0", "cuven://series/"], "点了去哪儿：电影、剧各走各的")
    same(got.map(\\.line).prefix(3), ["最新加入", "最新加入 · 2025", "最新加入"], "下面那一行带年份")

    // 用户自己的服务器没开着：别的照样写出去，不一张张等
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-widget-\\(UUID().uuidString)")
    WidgetStore.writeDirectories = [dir]
    defer { try? FileManager.default.removeItem(at: dir) }
    m.pictures = ["ext:s/9": "http://nas.example.com:8096/9.jpg", "ext:s/tv/x": "http://nas.example.com:8096/x.jpg", "/a.mkv": "https://img.example.com/a.jpg", "/b.mkv": "https://img.example.com/b.jpg", "/tv/s/2": "https://img.example.com/s.jpg"]
    ExternalImageTrust.own = ["nas.example.com"]
    ImagePipeline.shared.stuck = ["nas.example.com"]
    w.schedule(after: 0)
    await settle { w.shelf != nil }
    same(w.shelf?.items.map { $0.image != nil }, [false, false, true, true, true], "它的图没有，别的都有")
    same(ImagePipeline.shared.asked.filter { $0.contains("nas") }.count, 1, "等不到一张就不再向它要第二张")
    ok(w.shelf?.items.first?.hero == nil && w.shelf?.kind == .newest && WidgetCenter.shared.n == 1, "整份写出去了")
    same(w.paths, ["ext:s/9", "ext:s/tv/x", "/a.mkv", "/tv/s/2", "/b.mkv"], "上面是哪几部：点开时靠它认")

    // 开着了
    ImagePipeline.shared.stuck = []; WidgetExport.asleep = [:]
    w.schedule(after: 0)
    await settle { w.shelf?.items.first?.image != nil }
    same(w.shelf?.items.map { $0.image != nil }, [true, true, true, true, true], "开着了：图补上"); ok(w.shelf?.items.first?.hero != nil, "大画面也有")
    let first = w.shelf?.items.first, writes = WidgetCenter.shared.n
    ok((try? Data(contentsOf: dir.appendingPathComponent(first?.image ?? "-"))) == Data("http://nas.example.com:8096/9.jpg".utf8), "存的就是那一张")
    w.schedule(after: 0); await settle { !w.writing && w.again == nil }; try? await Task.sleep(for: .milliseconds(20))
    same(WidgetCenter.shared.n, writes, "没变的不写、不叫刷新")
    // 换了线路（地址变了），新的那条这会儿连不上：还用原来那张
    m.pictures["ext:s/9"] = "http://out.example.com/9.jpg"; ExternalImageTrust.own.insert("out.example.com"); ImagePipeline.shared.missing = ["out.example.com"]
    m.names["ext:s/9"] = "改了名"
    w.schedule(after: 0); await settle { w.shelf?.items.first?.title == "改了名" }
    same(w.shelf?.items.first?.image, first?.image, "图没取到：还用上次那一张")
    ok(first?.image.map { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) } == true, "也没被清掉")

    // 正写着又变了：写完这一份再补一次，不从头来
    ImagePipeline.shared.slow = 0.03
    m.pictures = m.pictures.mapValues { $0.replacingOccurrences(of: ".jpg", with: "-2.jpg") }
    ImagePipeline.shared.missing = []; ImagePipeline.shared.asked = []
    w.schedule(after: 0); await settle { w.writing }
    for i in 0..<5 { m.names["/b.mkv"] = "第\\(i)次"; w.schedule(after: 0) }
    ok(w.writing && w.again == 0, "正写着：记着还要一次")
    await settle { w.shelf?.items.last?.title == "第4次" }
    same(w.shelf?.items.last?.title, "第4次", "最后写出去的是新的")
    same(Set(ImagePipeline.shared.asked).count, ImagePipeline.shared.asked.count, "一张图没有下两遍")
    try? await Task.sleep(for: .milliseconds(30))
    ok(!w.writing && w.again == nil, "写完就停")
  `, `
enum DemoData { nonisolated(unsafe) static var enabled = false }
enum L10n { static let code = "zh-Hans" }
enum TokenBroker { static func stored() -> Int? { nil } }
enum PlayerPanelData { static func remainingLabel(_ e: Entry) -> String { "" } }
enum TMDBImage { static func url(_ s: String?, _ w: String) -> URL? { s.flatMap { URL(string: $0) } } }
enum DeepLink { static func movie(path: String, tmdbID: Int?) -> URL { URL(string: "cuven://movie/\\(tmdbID ?? 0)")! }; static func series(path: String) -> URL { URL(string: "cuven://series/0")! } }
struct Entry { var path: String, seriesPath: String? }
struct Video: Hashable { var path: String, added: String; var addedKey: String { added } }
struct Meta { var id: Int?, year: String? }
struct Series: Hashable { var path: String, show: String, added: String?, year: String? = nil, ready = true; func displayTitle(_ m: Meta?) -> String { show } }
${cut(code('Cuven/Core/Models.swift'), 'enum HomeEntry: Identifiable, Hashable {')}
${['enum WidgetShelfKind:', 'struct WidgetItem:', 'struct WidgetShelf:'].map(m => cut(read('Shared/WidgetShelf.swift'), m)).join('\n')}
enum WidgetStore { static let kind = "k", shelfFile = "shelf.json"; nonisolated(unsafe) static var writeDirectories: [URL] = [] }
@MainActor final class WidgetCenter { static let shared = WidgetCenter(); var n = 0; func reloadTimelines(ofKind: String) { n += 1 } }
struct UIImage: Sendable { var data: Data; init?(data: Data) { self.data = data }; func jpegData(compressionQuality: Double) -> Data? { data }; func pngData() -> Data? { data } }
enum LogoTone { static func measure(_ d: Data) -> Int { 0 } }
enum LogoHDR { static func process(_ i: UIImage, ink: Int, hdr: Bool) -> UIImage? { i } }
enum SHA256 { static func hash(data: Data) -> [UInt8] { (0..<10).map { n in data.reduce(UInt8(n)) { ($0 &* 31) ^ $1 } } } }
@MainActor enum ExternalImageTrust { static var own: Set<String> = []; static func http(for u: URL) -> Int? { own.contains(u.host ?? "") ? 1 : nil } }
@MainActor enum ExternalStore {
${from(xs, ['static func first<T: Sendable>('])}
}
@MainActor final class ImagePipeline {
    static let shared = ImagePipeline()
    var asked: [String] = [], stuck: Set<String> = [], missing: Set<String> = [], slow = 0.0
    func data(_ u: URL) async -> Data? {
        asked.append(u.absoluteString)
        if slow > 0 { try? await Task.sleep(for: .seconds(slow)) }
        if stuck.contains(u.host ?? "") { try? await Task.sleep(for: .seconds(9)); return nil }
        return missing.contains(u.host ?? "") ? nil : Data(u.absoluteString.utf8)
    }
}
@MainActor final class AppModel {
    var movies: [Video] = [], series: [Series] = [], continueWatching: [Entry] = [], seriesMetas: [String: Meta] = [:], pictures: [String: String] = [:], names: [String: String] = [:]
    func seriesCardReady(_ s: Series) -> Bool { s.ready }
    func uniqueShows(_ l: [Series]) -> [Series] { var seen = Set<String>(); return l.filter { seen.insert($0.show).inserted } }
    func season(path: String) -> Series? { nil }
    func video(path: String) -> Video? { nil }
    func displayTitle(_ e: Entry) -> String { "" }
    func title(_ v: Video) -> String { names[v.path] ?? v.path }
    func year(_ v: Video) -> Int? { nil }
    func meta(_ v: Video) -> Meta? { nil }
    func wideArt(_ v: Video) -> URL? { pictures[v.path].flatMap { URL(string: $0) } }
    func backgroundArtString(_ v: Video) -> String? { pictures[v.path].map { $0 + "?big" } }
    func wideLockupArt(_ v: Video) -> (url: URL?, logo: URL?) { (nil, nil) }
    func seriesWideArt(_ s: Series) -> (url: URL?, logo: URL?) { (pictures[s.path].flatMap { URL(string: $0) }, nil) }
${from(st, ['func newestEntries(_ limit: Int)'])}
}
@MainActor final class WidgetExport {
    static let shared = WidgetExport()
    var shelf: WidgetShelf?, model: AppModel?, pending: Task<Void, Never>?, writing = false, again: Double?, playerUp = false, deferred = false
    static var asleep: [String: Date] = [:]
    nonisolated static func downscale(_ i: UIImage, width: Double, opaque: Bool = true) -> UIImage { i }
${from(widget, parts).replace('within: 6)', 'within: 0.5)').replace(/CGFloat/g, 'Double')}
}`]);

  // ── 不出这台设备的 ──
  swift.push([null, `
    let m = Asker()
    ExternalStore.shared.book.all = [1: Meta(en: "Dune", originalTitle: nil), 2: Meta(en: nil, originalTitle: "沙丘")]
    same(m.atvArtQuery(Video(name: "My.Home.Folder.Dune.2021.mkv", isExternal: true, m: Meta(id: 1, en: "Named On My Server", originalTitle: nil)), key: "m1")?.t, ["Dune"], "用户服务器上的：只拿 TMDB 的名字去问画面，文件名、服务器上写的片名都不发")
    same(m.atvArtQuery(Video(name: "My.Home.Folder.mkv", isExternal: true, m: Meta(id: 2, en: "Named On My Server", originalTitle: nil)), key: "m1")?.t, nil, "没有能问的名字：不问")
    same(m.atvArtQuery(Video(name: "My.Home.Folder.mkv", isExternal: true, m: Meta(id: 3, en: "Named On My Server", originalTitle: nil)), key: "m1")?.t, nil, "TMDB 的资料还没问到：先不问")
    same(m.atvArtQuery(Video(name: "Dune Part One", isExternal: false, m: Meta(en: "Dune", originalTitle: nil)), key: "m1")?.t, ["Dune", "Dune Part One"], "片库里的照旧")
  `, `
struct Meta { var id: Int? = nil, en: String?, originalTitle: String? }
struct ExternalBook { enum Kind { case movie, tv }; var all: [Int: Meta] = [:]; func meta(_ k: Kind, _ id: Int, english: Bool) -> Meta? { all[id] } }
@MainActor final class ExternalStore { static let shared = ExternalStore(); var book = ExternalBook() }
struct Video { var name: String, isExternal: Bool, m: Meta }
struct AtvArtQuery { var k: String, t: [String], y: Int? }
enum FileName { static func title(_ s: String) -> String { s } }
@MainActor final class Asker {
    func meta(_ v: Video) -> Meta? { v.m }
    func year(_ v: Video) -> Int? { nil }
${from(st, ['private func atvArtQuery('])}
}`]);
  const art = cut(st, 'func loadAtvArt()'), asks = cut(detail, 'private func askSeason()'), finds = cut(detail, 'private func findWanted()');
  ok(/if v\.isExternal \{\s*guard outside < 120, \(meta\(v\)\?\.id \?\? 0\) > 0 else \{ continue \}/.test(art), '去问画面的：认出了编号的、最新的那些，不把几千部都问一遍');
  ok(/CatalogTitle\(kind: \.tv, id: id, title: "", year: "", poster: nil\)/.test(finds) && !/series\.name/.test(finds), '缺哪几季：问的只有编号');
  ok(/if series\.isExternal \{\s*ask = CatalogTitle\(kind: \.tv, id: id, title: listed\?\.title \?\? "", year: listed\?\.year \?\? "", poster: listed\?\.poster, season: season\)\s*return/.test(asks), '请求其他季：用户服务器上的片名、海报不写进请求');
};
