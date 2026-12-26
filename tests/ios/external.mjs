// 外接影片库（用户自己加的 WebDAV / Emby / Jellyfin）：并进片库的规矩、只留在本机的几样、口令放在哪儿。
// 连服务器、换封装、字幕那些另有测试：tests/{external,emby,webdav,remux,remux-mp4,remux-audio}.mjs
/** 片库那几样类型（放最外层，ExternalShelf.swift 要用）和并片库的那个 Model：AppModel 里合并的那几步原样剪出来。share.mjs 也用 */
export const shelfKit = ({ code, cut }) => {
  const st = code('Cuven/Core/Stores.swift'), md = code('Cuven/Core/Models.swift');
  const plain = s => s.replace(/@ObservationIgnored /g, '').replace(/private(\(set\))? /g, '');
  const model = ['private func mergedVideos()', 'private func mergedSeries()', 'private func mergedMetas(', 'private func mergedSeriesMetas(', 'private func derive()',
    'var movies: [Video] {', 'func versions(of v: Video)', 'func year(_ v: Video)', 'func meta(_ v: Video)', 'func lead(of v: Video)', 'func video(path: String)', 'func host(_ s: ExternalShelf)',
    'func season(path: String)', 'func season(ofShow path: String)', 'func seasonsByShow()', 'private static func card(', 'func sources(of s: Series)', 'func showKey(_ s: Series)', 'func dedupeShows<T>(', 'func uniqueShows(_ list: [Series])', 'var uniqueSeries: [Series]'].map(m => plain(cut(st, m))).join('\n');
  return { model: `${plain(cut(st, 'struct MetaPair {'))}
@MainActor final class Model {
    var ownVideos: [Video] = [], ownSeries: [Series] = [], shelf = ExternalShelf(), metaPair = MetaPair(), seriesPair = MetaPair()
    var videos: [Video] = [], series: [Series] = [], metas: [String: Meta] = [:], seriesMetas: [String: Meta] = [:]
    var isPadded = false, dataVersion = 0, derivedVersion = -1, cachedMovies: [Video] = [], cachedYearGroups: [(Int, [Video])] = [], cachedSlots: [Int: Int] = [:]
    var guestMetas: [String: Meta] = [:], guestSeriesMetas: [String: Meta] = [:], indexedVideos: [Video] = [], pathIndex: [String: Int] = [:]
    func memoized(_ key: String, _ f: () -> [Series]) -> [Series] { f() }
    static func preferredSeason(_ a: Series, over b: Series) -> Bool { AppModel.preferredSeason(a, over: b) }
    static func showKey(_ s: Series, meta: Meta?) -> String { AppModel.showKey(s, meta: meta) }
    func refresh() { videos = mergedVideos(); series = mergedSeries(); metas = mergedMetas(english: false); seriesMetas = mergedSeriesMetas(english: false); dataVersion += 1 }
    static func higherSpec(_ a: Video, than b: Video) -> Bool { AppModel.higherSpec(a, than: b) }
${model}
}`, types: `
${cut(md, 'struct AnyKey')}
${cut(md, 'extension KeyedDecodingContainer {')}
${['struct Video:', 'struct CastMember:', 'struct Still:', 'struct Meta:', 'struct Series:'].map(m => cut(md, m)).join('\n')}
enum L10n { static let isEnglish = false; static func t(_ s: String) -> String { s }; static func yearMonth(_ y: Int, _ m: Int) -> String { "\\(y) 年 \\(m) 月" } }
@MainActor final class OfflineKit { static let shared = OfflineKit(); var films: [Video] = [], shows: [String: Meta] = [:]; func meta(_ p: String) -> Meta? { nil } }
enum FileName { static func year(_ s: String) -> Int? { nil } }
struct MediaSpec { var rank: Int; init(name: String) { rank = name.contains("2160p") ? 40 : name.contains("1080p") ? 20 : 0 } }
enum AppModel {
${cut(st, 'nonisolated static func higherSpec(')}
${['specRank(', 'showID(', 'showKey(', 'inAutoFolder(', 'preferredSeason(', 'perPlace('].map(m => cut(st, 'nonisolated static func ' + m)).join('\n')}
}` };
};

export default ({ read, code, cut, ok, swift }) => {
  const st = code('Cuven/Core/Stores.swift'), cs = code('Cuven/Core/CloudSync.swift'), pl = code('Cuven/Core/Player.swift');
  const md = code('Cuven/Core/Models.swift'), xs = code('Cuven/External/ExternalStore.swift'), xm = code('Cuven/External/ExternalModels.swift');
  const plain = s => s.replace(/@ObservationIgnored /g, '').replace(/private(\(set\))? /g, '');

  // ── 不出这台设备的 ──
  const report = code('Cuven/Core/LibraryReport.swift');
  ok(report.includes('for v in ownVideos') && report.includes('for s in ownSeries') && !/in (videos|series)\b/.test(report), '片库上报：只报片库自己的，用户服务器上有什么一概不报');
  ok(/for v in model\.movies where !v\.isExternal/.test(code('Cuven/Core/NewTitles.swift')), '新片上架通知：不说用户自己放进去的');
  ok(/usage\.flush\(item, reports: !s\.external\)/.test(pl) && /if category != \.data, report \{ UsageReporter\.note/.test(code('Cuven/Core/Usage.swift')), '外接影片的流量不报给账户服务（报多了会停用账户）');
  ok(/guard !ExternalPath\.isExternal\(path\)/.test(cut(code('Cuven/Core/PGSText.swift'), 'static func kick(')), '图形字幕认字：不拿外接影片的路径去问片库');
  ok(/ExternalPath\.isExternal\(seriesPath\) \{ return try await ExternalStore/.test(cut(code('Cuven/Core/API.swift'), 'func episodes(seriesPath:')), '一季有哪几集：外接的问用户自己的服务器');
  ok(!/password|token/i.test(cut(xm, 'struct ExternalServer:')) && !/UserDefaults|DiskCache/.test(cut(xs, 'enum ExternalVault')) && /Keychain\.set/.test(cut(xs, 'enum ExternalVault')), '口令只放钥匙串：名单里没有');
  ok(!/Perf\.log\([^\n]*\\\((s|server|gone|old)\.(name|base|host|username)/.test(xs), '诊断里不写服务器的名字、地址');
  ok(/coverings > 0 \? nil : Self\.snapshot/.test(code('Cuven/Core/Feedback.swift')), '填地址、口令的那几页：「报告问题」不带截图');

  // ── 系统那一层 ──
  const plist = read('Cuven/Info.plist').replace(/<!--[\s\S]*?-->/g, '');
  ok(/NSAllowsArbitraryLoads<\/key>\s*<true\/>/.test(plist) && !/NSAllowsLocalNetworking|NSAllowsArbitraryLoadsForMedia/.test(plist), 'http 的服务器连得上（另外两条在的话这一条不作数）');
  for (const h of ['cuven.us', 'stream.cuven.online', 'tmdb.org']) ok(plist.includes(`<key>${h}</key>`), '自己的域名照旧只走 https：' + h);
  ok(/NSLocalNetworkUsageDescription/.test(plist) && ['zh-Hans', 'en'].every(l => read(`Cuven/Resources/${l}.lproj/InfoPlist.strings`).includes('NSLocalNetworkUsageDescription')), '本地网络的权限说明，中英都有');

  // ── 隔空播放：电视来取的那个监听（AirPlayServer）──
  const air = code('Cuven/Core/AirPlayServer.swift'), show = cut(pl, 'private func show(_ s: Source'), at = s => show.indexOf(s);
  ok(at('if proxied { p.allowsExternalPlayback = false }') > 0 && at('if proxied { p.allowsExternalPlayback = false }') < at('p.replaceCurrentItem(with: item)')
    && at('p.replaceCurrentItem(with: item)') < at('if !proxied { p.allowsExternalPlayback = true }'), '投屏：新的地址挂上了才放开，127.0.0.1 不会交到电视手里');
  ok(/if s\.lan \{ watchAirPlay\(item\) \} else \{ AirPlayServer\.shared\.close\(\) \}/.test(show) && /AirPlayServer\.shared\.close\(\)/.test(cut(pl, 'private func closedByUser()')), '不用局域网地址了、播放器关了：监听跟着关');
  ok(/host: \.ipv4\(\.loopback\), port: fixed/.test(code('Cuven/Core/PrecacheServer.swift')) && /host: \.ipv4\(at\), port: again/.test(air), '平时的代理只听本机；给电视的只听局域网那一个地址');
  ok(!/Perf\.log\([^\n]*\\\(/.test(air), '诊断里不写地址、端口、令牌');
  swift.push([null, `
    let on = Int32(IFF_UP) | Int32(IFF_RUNNING) | Int32(IFF_BROADCAST), line = Int32(IFF_UP) | Int32(IFF_RUNNING) | Int32(IFF_POINTOPOINT)
    func card(_ n: String, _ ip: String, _ flags: Int32? = nil) -> AirPlayServer.Address { .init(card: n, ip: ip, flags: flags ?? on) }
    let rest = [card("lo0", "127.0.0.1", Int32(IFF_UP) | Int32(IFF_RUNNING) | Int32(IFF_LOOPBACK)), card("pdp_ip0", "10.9.8.7", line), card("utun3", "10.8.0.2", line)]
    let wired = card("en2", "10.0.0.3"), hotspot = card("bridge100", "172.20.10.1")
    func pick(_ more: AirPlayServer.Address...) -> String? { AirPlayServer.pick(rest + more, wifi: ["en0"], wired: ["en2"]) }
    same(pick(hotspot, wired, card("en0", "192.168.1.5")), "192.168.1.5", "电视连哪个地址：Wi‑Fi 在前")
    same(pick(hotspot, wired), "10.0.0.3", "没有 Wi‑Fi：有线"); same(pick(hotspot), "172.20.10.1", "开着个人热点：那一块")
    same(pick(card("en0", "169.254.3.4"), card("en1", "192.168.1.6", Int32(IFF_UP) | Int32(IFF_BROADCAST))), nil, "只有蜂窝、VPN，没分到地址的、没连上的：没有")

    same(AirPlayServer.Place(ip: "192.168.1.5", port: 5001).url(URL(string: "http://127.0.0.1:8123/e/ab12/h/a%20b.m3u8?x=1")!)?.absoluteString, "http://192.168.1.5:5001/e/ab12/h/a%20b.m3u8?x=1", "只换主机和端口")
    same(AirPlayServer.ask("GET /e/ab12/h/a%20b.ts?x=1 HTTP/1.1\\r\\nHost: tv\\r\\nrange: bytes=5-9"), .init(token: "ab12", rel: "h/a%20b.ts", query: "x=1", range: "bytes=5-9", headOnly: false), "片子的一截：原样交过去")
    for bad in ["GET /", "GET /ping", "GET /c/ab12/master.m3u8", "GET /x/ab12/master.m3u8", "GET /e/ab12", "GET /e/ab12/", "GET /e/../x", "GET /e/ab12/../../c/ab/x", "GET /e/ab12/%2E%2e/x", "GET //e/ab12/x", "POST /e/ab12/x"] {
        ok(AirPlayServer.ask(bad + " HTTP/1.1\\r\\nHost: tv") == nil, "局域网里只认片子那一条路：" + bad)
    }

    func needed(_ route: String?, tv: Bool = false, _ skip: AirPlayServer.Skip? = nil, now: Bool = false) -> Bool { AirPlayServer.needed(route: route, onTV: tv, skip: skip, now: now) }
    let pod = AirPlayServer.Skip(route: "pod", unreachable: false), far = AirPlayServer.Skip(route: "tv", unreachable: true)
    ok(needed("tv") && needed(nil, tv: true, now: true) && !needed(nil) && !needed(nil, now: true), "在隔空播放才用局域网地址，断开就换回来")
    ok(!needed("pod", pod) && needed("pod", pod, now: true) && needed("tv", pod), "只有声音的：不再为它换，换过去了的也不换回来；换到电视照换")
    ok(!needed("tv", far) && !needed("tv", tv: true, far, now: true), "连不到手机的电视：换回来，不再试")
  `, `
enum AirPlayServer {
${['struct Place:', 'struct Skip:', 'static func needed(', 'struct Address:', 'static func pick(', 'struct Ask:', 'static func ask('].map(m => cut(air, m)).join('\n')}
}`]);

  // ── 路径 ──
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    let f = ExternalPath.file("1a2b3c4d", "99~2"), s = ExternalPath.season("1a2b3c4d", "77", 0)
    ok(ExternalPath.isExternal(f) && !ExternalPath.isExternal("/ram/甲.mkv") && !ExternalPath.isExternal(nil), "外接的和片库自己的一眼分得开")
    same(ExternalPath.split(f)?.rest, "99~2", "编号原样取得回来"); same(ExternalPath.server(of: s), "1a2b3c4d", "哪台服务器")
    ok(!f.contains("#") && !s.contains("#"), "路径里没有 #（片库拿它分目录和季）")
    let nas = ExternalPath.serverID(kind: .jellyfin, base: "http://192.168.1.2:8096", username: "a", serverId: "ABC")
    same(ExternalPath.serverID(kind: .jellyfin, base: "https://nas.example.com", username: "b", serverId: "abc"), nas, "同一台换了地址：编号不变，进度接得上")
    ok(ExternalPath.serverID(kind: .webdav, base: "http://nas/dav", username: "a", serverId: nil) != ExternalPath.serverID(kind: .webdav, base: "http://nas/dav", username: "b", serverId: nil), "WebDAV 换了用户是另一台")
    same(nas.count, 8, "8 位")
    same(ExternalPath.hash("é"), ExternalPath.hash("e\\u{301}"), "同一个名字的两种写法（Mac 和别的系统）算同一个")
  `]);

  // ── 进度、想看：外接的只留在本机 ──
  swift.push([null, `
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    func e(_ p: String, _ pos: Double, _ at: Double, series: String? = nil) -> WatchEntry {
        WatchEntry(path: p, name: "n", title: "t", subtitle: nil, artwork: nil, position: pos, duration: 7200, updated: t0.addingTimeInterval(at), seriesPath: series, episode: nil)
    }
    let p = PlaybackStore()
    p.update(e("ext:nas/1", 900, 1))
    same(CloudSync.shared.n, 0, "放外接影片：不叫云同步")
    p.update(e("/ram/甲.mkv", 900, 2)); same(CloudSync.shared.n, 1, "放片库里的：照旧同步")
    same(p.cloudDoc().entries.map(\\.path), ["/ram/甲.mkv"], "传上去的那份里没有外接的")
    p.applyCloud(ProgressDoc(entries: [CloudProgress(e("/ram/乙.mkv", 60, 3))], removed: [:]))
    same(p.entries.keys.sorted(), ["/ram/乙.mkv", "ext:nas/1"], "云端来的盖下来：外接的还在")
    same(CloudSync.shared.n, 1, "云端来的不再传回去")
    p.finish("ext:nas/1"); same(p.removed.count, 0, "外接的看完清掉：不记给别的设备"); same(CloudSync.shared.n, 1, "也不叫同步")
    p.update(e("ext:nas/2", 900, 9)); p.clearAll()
    ok(p.entries.isEmpty && !p.removed.keys.contains { $0.hasPrefix("ext:") }, "清除继续观看：一起清，删除的记录里没有外接的")

    let w = WatchlistStore()
    w.toggle("ext:nas/1", kind: .movie); same(CloudSync.shared.n, 2, "（清除那一次）加外接的想看：不同步")
    w.toggle("/ram/甲.mkv", kind: .movie)
    same(ExternalStore.shared.adopted, ["ext:nas/1"], "翻库时看到的加进想看：收进清单，下次打开还在")
    same(w.cloudDoc().items.map(\\.key), ["/ram/甲.mkv"], "想看传上去的那份里没有外接的")
    w.applyCloud(WatchlistDoc(items: [CloudWatchItem(WatchItem(key: "/ram/丙.mkv", kind: .movie, added: t0))], removed: [:]))
    same(w.items.map(\\.key), ["ext:nas/1", "/ram/丙.mkv"], "云端来的盖下来：外接的按加的先后插回去")
    w.toggle("ext:nas/1", kind: .movie); same(w.removed.count, 0, "拿掉外接的：不记给别的设备")

    // 清单重收以后，文件归到了别的季：看到哪儿、什么时候看的不动，只改归在哪儿
    let n = CloudSync.shared.n
    p.absorb([e("ext:nas/a", 900, 5, series: "ext:nas/tv/鬼灭/1"), e("ext:nas/b", 60, 6, series: "ext:nas/tv/片段/2023"), e("ext:nas/c", 60, 7)], dropping: [])
    p.refile(["ext:nas/a": ExternalSpot(season: "ext:nas/tv/鬼灭/202301", episode: 2), "ext:nas/b": ExternalSpot(film: "ext:nas/b"), "ext:nas/c": ExternalSpot(season: "ext:nas/tv/说法/2023", episode: 3, label: "2023-05-08 12:38"), "ext:nas/没看过": ExternalSpot(film: "ext:nas/x")])
    let a = p.entries["ext:nas/a"]!, b = p.entries["ext:nas/b"]!, c = p.entries["ext:nas/c"]!
    ok(a.seriesPath == "ext:nas/tv/鬼灭/202301" && a.episode == 2 && a.subtitle == "第 2 集" && a.position == 900 && a.updated == t0.addingTimeInterval(5), "换了季：接着看的位置还在（\\(a)）")
    ok(b.seriesPath == nil && b.episode == nil && b.subtitle == nil && b.position == 60, "现在认出是一部电影（\\(b)）")
    ok(c.seriesPath == "ext:nas/tv/说法/2023" && c.episode == 3 && c.subtitle == "2023-05-08 12:38", "现在认出是一集，写着哪一天（\\(c)）")
    ok(p.entries["ext:nas/没看过"] == nil && CloudSync.shared.n == n, "没看过的不添，也不叫云同步")
    w.items = [WatchItem(key: "ext:nas/tv/鬼灭/1", kind: .series, added: t0), WatchItem(key: "ext:nas/s1", kind: .movie, added: t0), WatchItem(key: "ext:nas/tv/鬼灭/202301", kind: .series, added: t0), WatchItem(key: "/ram/甲.mkv", kind: .movie, added: t0)]
    w.refile(["ext:nas/tv/鬼灭/1": "ext:nas/tv/鬼灭/202301", "ext:nas/s1": "ext:nas/tv/说法/2023"])
    same(w.items.map { "\\($0.key) \\($0.kind.rawValue)" }, ["ext:nas/tv/鬼灭/202301 series", "ext:nas/tv/说法/2023 series", "/ram/甲.mkv movie"], "想看的跟过去，两份并成一条；片库里的不动")
  `, `
${cut(st, 'struct WatchEntry:')}
${cut(st, 'struct WatchItem:')}
enum DemoData { static let enabled = false }
struct Video { var path: String }
struct Series { var path: String, season: Int? = nil }
struct EpisodeFile { var ep: Int?; var path: String; var name: String; var last: Int? = nil; var label: String? = nil; ${/var text: String\? \{[^\n]*/.exec(read('Cuven/Core/Models.swift'))[0]} }
@MainActor final class WidgetExport { static let shared = WidgetExport(); func schedule() {} }
@MainActor final class ExternalStore { static let shared = ExternalStore(); var adopted: [String] = []; func adopt(_ p: String) { adopted.append(p) } }
@MainActor final class CloudSync { enum N { case progress, watchlist }; static let shared = CloudSync(); var n = 0; func touch(_ x: N) { n += 1 } }
${cut(cs, 'enum CloudClock {')}
${cut(cs, 'struct CloudWatchItem:')}
${cut(cs, 'struct WatchlistDoc:')}
${cut(cs, 'struct CloudProgress:')}
${cut(cs, 'struct ProgressDoc:')}
@MainActor final class PlaybackStore {
    var entries: [String: WatchEntry] = [:], removed: [String: Int64] = [:]
    func saveRemoved() {}
    func persist(upload: Bool = true) { if upload { CloudSync.shared.touch(.progress) } }
${['func update(_ e: WatchEntry)', 'private func put(_ e', 'func finish(_ path', 'func clearAll()', 'private func tomb(', 'func cloudDoc() -> ProgressDoc', 'func applyCloud(_ doc: ProgressDoc)', 'func absorb(', 'func refile('].map(m => plain(cut(cut(st, 'final class PlaybackStore {'), m))).join('\n')}
}
@MainActor final class WatchlistStore {
    var items: [WatchItem] = [], removed: [String: Int64] = [:]
    func saveRemoved() {}
    func save(upload: Bool = true) { if upload { CloudSync.shared.touch(.watchlist) } }
${['func toggle(', 'func cloudDoc() -> WatchlistDoc', 'func applyCloud(_ doc: WatchlistDoc)', 'func refile('].map(m => plain(cut(cut(st, 'final class WatchlistStore {'), m))).join('\n')}
}`]);

  // ── 令牌作废了：拿存着的密码重新登录，几处一起发现的也只登录一次 ──
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    let s = ExternalStore(), nas = ExternalServer(id: "a", kind: .jellyfin, name: "NAS", base: "http://nas:8096", username: "me", userId: "u0")
    func both() async -> [String] {
        let now = s.servers.first ?? nas
        async let a = s.media(now) { try await $0.list() }
        async let b = s.media(now) { try await $0.list() }
        var out: [String] = []
        do { out.append(try await a) } catch { out.append("\\(error)") }
        do { out.append(try await b) } catch { out.append("\\(error)") }
        return out
    }
    s.servers = [nas]
    same(await both(), ["u1", "u1"], "读清单和开影片同时发现：都接得上"); same(await Server.shared.logins, 1, "只登录了一次")
    same(s.servers[0].userId, "u1", "服务器重装过、用户编号变了：记下新的"); same(s.saves, 1, "存一次")
    same(ExternalVault.kept, ExternalSecret(password: "p", token: "t1"), "新令牌存好了，密码还在")
    same(await both(), ["u1", "u1"], "接着用新的"); same(await Server.shared.logins, 1, "不再登录")
    await Server.shared.change("new")
    same(await both(), ["signIn", "signIn"], "服务器上改了密码：说登录信息不对"); same(await Server.shared.logins, 2, "错的密码只试一回")
    same(ExternalVault.kept.stale, true, "记在钥匙串里：重开 App 也不再试"); ok(s.status["a"] == .failed(.signIn), "名单里写着要重新登录")
    same(await both(), ["signIn", "signIn"], "再来"); same(await Server.shared.logins, 2, "一次都不再试：反复错会把账户锁住")
    ExternalVault.kept = ExternalSecret(password: "new", token: "t1")
    let gone = Task { await both() }
    try? await Task.sleep(nanoseconds: 60_000_000)
    s.servers = []
    same(await gone.value, ["cancelled", "cancelled"], "登录到一半把它删了：作罢"); same(ExternalVault.kept.token, "t1", "不再往钥匙串里写")
    // 用代码登录的没有密码：令牌不认了就等人来，不拿空的去试；一时的 401（令牌其实还认）不当成作废
    s.servers = [nas]; s.status = [:]
    await Server.shared.change("x")
    ExternalVault.kept = ExternalSecret(password: nil, token: "t0")
    let before = await Server.shared.logins
    same(await both(), ["signIn", "signIn"], "代码登录的令牌作废了"); same(await Server.shared.logins, before, "没有密码，一次都不登录")
    same(ExternalVault.kept, ExternalSecret(password: nil, token: "t0", stale: true), "记下来"); ok(s.status["a"] == .failed(.signIn), "要重新登录")
    ExternalVault.kept = ExternalSecret(password: nil, token: "ok"); await Server.shared.give("ok")
    same(await { do { return try await s.media(nas) { _ in throw ExternalError.signIn } as String } catch { return "\\(error)" } }(), "signIn", "只是这一句不让问")
    same(ExternalVault.kept.stale, nil, "令牌还认：不算作废")
  `, `
@MainActor final class ExternalStore {
    enum Status: Equatable { case failed(ExternalError) }
    struct Link { func takeStray() -> String? { nil } }
    var servers: [ExternalServer] = [], user: String? = "me", status: [String: Status] = [:], barred: [String: (until: Date, why: ExternalError)] = [:], logins: [String: Task<EmbyClient, Error>] = [:], saves = 0
    func save() { saves += 1 }
    func secret(_ id: String) -> ExternalSecret { ExternalVault.kept }
    func client(_ s: ExternalServer) -> EmbyClient { EmbyClient(userId: s.userId, token: ExternalVault.kept.token) }
    func server(_ id: String) -> ExternalServer? { servers.first { $0.id == id } }
    func http(_ s: ExternalServer) -> Link { Link() }
    // 换线路、搬家在 tests/login.mjs 里对着假的服务器走
    static func isLineDown(_ e: ExternalError) -> Bool { false }
    func worked(_ s: ExternalServer) {}
    func reroute(_ s: ExternalServer) async -> ExternalServer? { nil }
    func near(_ s: ExternalServer) async -> ExternalServer { s }
    func trustImages() {}
    func relocate(_ s: ExternalServer, _ to: String) async throws -> ExternalServer? { nil }
${['func media<T: Sendable>(', 'private func attempt<T: Sendable>(', 'private func rejected(', 'private func login('].map(m => plain(cut(xs, m))).join('\n')}
}
/// 云端那边（cloud.mjs 里测）：这里只要照做那件事
@MainActor final class ExternalCloud { enum W { case login }; static let shared = ExternalCloud(); func serversChanged() {}; func noting<T>(_ w: W, _ p: String, _ body: () async throws -> T) async throws -> T { try await body() } }
@MainActor enum ExternalVault { static var kept = ExternalSecret(password: "p", token: "t0"); static func save(_ s: ExternalSecret, _ user: String, _ id: String) { kept = s } }
/// 和 Jellyfin 一样：再登录一次，前一个令牌当场作废
actor Server {
    static let shared = Server()
    var valid = "", password = "p", logins = 0
    func change(_ p: String) { password = p; valid = "" }
    func give(_ t: String) { valid = t }
    func signIn(_ p: String) throws -> (userId: String, token: String) {
        logins += 1
        guard p == password else { throw ExternalError.signIn }
        valid = "t\\(logins)"
        return ("u1", valid)
    }
    func list(_ token: String?, _ user: String?) throws -> String { guard token == valid else { throw ExternalError.signIn }; return user ?? "" }
}
struct EmbyClient: Sendable {
    var userId: String?, token: String?, policy: ExternalPolicy?
    func signIn(username: String, password: String) async throws -> (userId: String, token: String, policy: ExternalPolicy?) {
        try await Task.sleep(nanoseconds: 80_000_000)
        let r = try await Server.shared.signIn(password)
        return (r.userId, r.token, ExternalPolicy(downloads: false))
    }
    func me() async throws { _ = try await Server.shared.list(token, userId) }
    func list() async throws -> String {
        try await Task.sleep(nanoseconds: 10_000_000)
        return try await Server.shared.list(token, userId)
    }
}`]);

  // ── 并进片库 ──
  // 片库自己的那几样类型放在最外层（ExternalShelf.swift 要用）；AppModel 里合并的那几步原样剪出来
  const { model, types } = shelfKit({ code, cut });
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalShelf.swift', 'Cuven/Core/TitleText.swift'], `
    func file(_ key: String, _ name: String, _ gb: Double = 1) -> ExternalFile { ExternalFile(key: key, name: name, size: Int64(gb * 1e9), container: "mkv", modified: "2026-01-01T00:00:00Z") }
    func film(_ key: String, _ title: String, _ year: Int? = 2020, tmdb: Int? = nil, added: String = "2026-05-01T00:00:00Z", poster: String? = nil, _ files: ExternalFile...) -> ExternalMovie {
        ExternalMovie(key: key, title: title, year: year, tmdb: tmdb, images: poster.map { ExternalImages(poster: $0) }, added: added, files: files)
    }
    func show(_ key: String, _ title: String, tmdb: Int? = nil, _ seasons: (Int, Int)...) -> ExternalShow {
        ExternalShow(key: key, title: title, year: 2019, tmdb: tmdb, added: "2026-05-01T00:00:00Z", seasons: seasons.map { ExternalSeason(number: $0.0, count: $0.1, episodes: []) })
    }
    let nas = ExternalServer(id: "nas00001", kind: .webdav, name: "NAS", base: "http://nas/dav", username: "u"), jelly = ExternalServer(id: "jelly001", kind: .jellyfin, name: "J", base: "http://nas:8096", username: "u")
    func shelf(_ list: [(ExternalServer, ExternalCatalog)], _ book: ExternalBook = ExternalBook()) -> ExternalShelf { ExternalShelf.build(list.map { (server: $0.0, catalog: $0.1) }, book: book, english: false) }

    let m = Model()
    m.ownVideos = [Video(name: "沙丘.2160p.mkv", path: "/ram/沙丘.2160p.mkv", size: 60_000_000_000, modified: nil, added: "2026-01-01T00:00:00Z")]
    m.metaPair.zh = ["沙丘.2160p.mkv": Meta(id: 438631, title: "沙丘", year: "2021", poster: "p", type: "movie")]
    m.ownSeries = [Series(id: "/ram/剧S1", path: "/ram/剧S1", title: "剧", en: nil, season: 1, year: "2019", episodes: 8, full: true, added: "2026-02-01T00:00:00Z")]
    m.seriesPair.zh = ["/ram/剧S1": Meta(id: 700, title: "剧", type: "tv")]
    m.refresh()
    let before = m.movies

    m.shelf = shelf([(nas, ExternalCatalog(movies: [
        film("a", "沙丘", 2021, tmdb: 438631, added: "2026-12-01T00:00:00Z", file("a1", "Dune.2021.2160p.REMUX.mkv", 90)),
        film("b", "降临", 2016, tmdb: 329865, poster: "x", file("b1", "Arrival.1080p.mkv", 8), file("b2", "Arrival.2160p.mkv", 40)),
        film("c", "家庭录像", nil, file("c1", "家庭录像.1080p.mkv", 2), file("c2", "家庭录像.2160p.mkv", 9)),
    ])), (jelly, ExternalCatalog(movies: [film("d", "降临", 2016, tmdb: 329865, poster: "y", file("d1", "Arrival.2160p.mkv", 70)), film("e", "没编号", 2001, tmdb: 0, file("e1", "e.mkv")), film("f", "也没编号", 2002, tmdb: 0, file("f1", "f.mkv"))]))])
    m.refresh()
    same(m.movies.first { $0.name.hasPrefix("沙丘") }?.path, before[0].path, "片库里有的：卡片还是片库那一份，哪怕外接的规格更高")
    same(m.movies.filter { m.metas[$0.metaKey]?.id == 438631 }.count, 1, "不出两张卡")
    same(m.versions(of: before[0]).map(\\.path), ["ext:nas00001/a1", "/ram/沙丘.2160p.mkv"], "详情页的版本里两份都有")
    same(m.movies.filter { m.metas[$0.metaKey]?.id == 329865 }.map(\\.path), ["ext:jelly001/d1"], "几台服务器都有的：一张卡，规格最高的那份")
    same(m.versions(of: m.movies.first { $0.path == "ext:jelly001/d1" }!).count, 3, "三份都在版本里")
    same(m.movies.filter { $0.path.hasPrefix("ext:nas00001/c") }.map(\\.path), ["ext:nas00001/c2"], "没海报、认不出的也有卡；几份文件只放最好的那份")
    same(m.versions(of: m.movies.first { $0.path == "ext:nas00001/c2" }!).map(\\.path).sorted(), ["ext:nas00001/c1", "ext:nas00001/c2"], "它的别的几份在版本里")
    ok(m.movies.contains { $0.path == "ext:jelly001/e1" } && m.movies.contains { $0.path == "ext:jelly001/f1" }, "服务器写着编号 0 的：当没有，不会混成一部")
    same(m.ownVideos.count, 1, "片库自己的那份没被动过")

    // 多大（流量能效）：服务器写的、拿码率算出来的、打开详情页时问来的，按这个先后
    var asked = ExternalBook(), some = [file("w1", "w1.mkv", 3), file("w2", "w2.mkv"), file("w3", "w3.strm"), file("w4", "w4.strm")]
    some[1].size = nil; some[1].about = 7_000; some[2].size = nil; some[3].size = nil
    asked.sizes = ["ext:nas00001/w1": 1, "ext:nas00001/w2": 2, "ext:nas00001/w3": 9_000, "ext:jelly001/w4": 5]
    same(shelf([(nas, ExternalCatalog(movies: some.map { film($0.key, $0.name, 2020, $0) }))], asked).videos.sorted { $0.path < $1.path }.map(\\.size), [3_000_000_000, 7_000, 9_000, nil], "文件多大：写着的 → 算出来的 → 问来的（只认同一台、同一份的）")

    // 剧集
    m.shelf = shelf([(nas, ExternalCatalog(shows: [show("s", "剧", tmdb: 700, (0, 2), (1, 8), (2, 10)), show("u", "没认出的剧", (1, 3))])), (jelly, ExternalCatalog(shows: [show("t", "剧", tmdb: 700, (1, 12), (2, 10))]))])
    m.refresh()
    let seasons = m.series.filter { ($0.tmdbId ?? m.seriesMetas[$0.path]?.id) == 700 }.map(\\.path).sorted()
    same(seasons, ["/ram/剧S1", "ext:jelly001/tv/t/1", "ext:nas00001/tv/s/0", "ext:nas00001/tv/s/2"], "同一季：集数更多的外接那份才留，几台一样多留先加的；特别篇不当第 1 季")
    ok(m.series.contains { $0.path == "ext:nas00001/tv/u/1" }, "没认出编号的剧照样有")
    same(m.series.first { $0.path == "ext:nas00001/tv/s/0" }?.seasonLabel, "特别篇", "第 0 季写「特别篇」")
    same(m.series.filter { $0.path.hasPrefix("ext:nas00001/tv/s") }.sorted { $0.seasonSlot < $1.seasonSlot }.map(\\.season), [2, 0], "季菜单里特别篇排最后")

    // 同名不同年的两部：没认出来的名字带上年份，不然界面上归成一张卡，有一部看不到；认出来的用资料里的名字
    do {
        func old(_ k: String, _ y: Int?, _ id: Int? = nil) -> ExternalShow {
            var s = show(k, "射雕英雄传", (1, 5)); s.year = y; s.tmdb = id; return s
        }
        let web = ExternalServer(id: "dav00001", kind: .webdav, name: "NAS", base: "http://nas:5244", username: "")
        func titles(_ l: [ExternalShow]) -> [String] { ExternalShelf.build([(server: web, catalog: ExternalCatalog(shows: l))], book: ExternalBook(), english: false).series.map(\\.name).sorted() }
        same(titles([old("a", 1983), old("b", 2003)]), ["射雕英雄传 (1983)", "射雕英雄传 (2003)"], "同名不同年、没认出来的：带上年份")
        same(titles([old("a", 1983)]), ["射雕英雄传"], "只有一部的不带")
        same(titles([old("a", 1983), old("b", 1983)]), ["射雕英雄传", "射雕英雄传"], "同一年的不带（那是一部的两份）")
        same(titles([old("a", 1983, 1111), old("b", 2003)]), ["射雕英雄传", "射雕英雄传 (2003)"], "认出来的那部不带")
        func s(_ n: Int) -> Series { Series(id: "\\(n)", path: "\\(n)", title: "剧", en: nil, season: n, year: "", episodes: 4, full: true, added: "") }
        ok(AppModel.preferredSeason(s(2024), over: s(202304)) && AppModel.preferredSeason(s(202304), over: s(2023)) && !AppModel.preferredSeason(s(1), over: s(2)), "「2024 年」比「2023 年 4 月」新")
    }

    // 没列出来的那几季也找得到，来源里几处都有；同一台上有两个条目的，留集最全的
    same(m.season(path: "ext:nas00001/tv/s/1")?.episodes, 8, "别处有同一季、没列出来的：照样找得到")
    same(m.sources(of: m.season(path: "/ram/剧S1")!).map(\\.path), ["/ram/剧S1", "ext:nas00001/tv/s/1", "ext:jelly001/tv/t/1"], "同一季的几处来源")
    same(m.season(ofShow: "ext:jelly001/tv/t").map { m.showKey($0) }, "t700", "整部剧的路径：找到片库里的那张卡")
    // 一台服务器的整页一次问几千部：排成表查，和一部一部问的一样
    let card = m.seasonsByShow(), shows = ["ext:jelly001/tv/t", "ext:nas00001/tv/s", "ext:nas00001/tv/u", "ext:nas00001/tv/没有"]
    same(shows.map { card($0)?.path ?? "没有" }, shows.map { m.season(ofShow: $0)?.path ?? "没有" }, "一次问很多部和一部一部问的一样")
    let two = [("ext:nas00001/tv/x/1", 1), ("/ram/a", 5), ("ext:nas00001/tv/y/1", 9), ("ext:jelly001/tv/z/1", 2)].map { p, n in Series(id: p, path: p, title: "剧", en: nil, season: 1, year: "", episodes: n, full: true, added: "") }
    same(AppModel.perPlace(two).map(\\.path), ["ext:nas00001/tv/y/1", "/ram/a", "ext:jelly001/tv/z/1"], "一台服务器上同一部剧有两个条目：留集多的那个，先后不变")
    same(AppModel.perPlace(two, keep: "ext:nas00001/tv/x/1").map(\\.path).first, "ext:nas00001/tv/x/1", "正开着的那个不换掉")

    // 媒体服务器上还没点开过的剧：不知道有哪几季，整部剧一张卡；别处已经有了的不另出一张
    m.shelf = shelf([(jelly, ExternalCatalog(shows: [show("w", "新剧", tmdb: 900), show("t", "剧", tmdb: 700)])), (nas, ExternalCatalog(shows: [show("v", "新剧", tmdb: 900), show("empty", "空文件夹")]))])
    m.refresh()
    same(m.series.filter(\\.isExternal).map(\\.path), ["ext:jelly001/tv/w"], "整部剧一张卡；片库里有的、WebDAV 上没有集的不出")
    ok(m.series.first { $0.isExternal }?.isWhole == true, "是整部剧的那种卡")

    // 清过缓存、又没有网：先垫上下载好的那几部；片库取到了、存着的还在，就不用它
    do {
        let c = Model()
        OfflineKit.shared.films = [Video(name: "x.mkv", path: "/x.mkv")]
        c.refresh()
        same(c.videos.count, 0, "还在取：不垫，照旧先出占位")
        c.isPadded = true
        c.refresh()
        same(c.videos.map(\\.path), ["/x.mkv"], "没取到：有下载好的")
        c.ownVideos = [Video(name: "y.mkv", path: "/y.mkv")]
        c.refresh()
        same(c.videos.map(\\.path), ["/y.mkv"], "存着的片库还在：照它的")
        OfflineKit.shared.films = []
    }

    // 没有编号的：和片库里同名同年的是同一部（中文名、原名、差一年都算）；分不清的不认
    let films = ["a.mkv": Meta(id: 11, title: "英雄", en: "Hero", year: "2002", poster: "p", type: "movie"), "b.mkv": Meta(id: 21, title: "同名", year: "2010", type: "movie"), "c.mkv": Meta(id: 22, title: "同名", year: "2010", type: "movie")]
    // 家庭视频、音乐视频：同名同年也不并进电影、不拿名字去认，影片库里没有；按路径找得到（「继续观看」要用）
    do {
        let c = Model()
        c.ownVideos = m.ownVideos; c.metaPair.zh = ["沙丘.2160p.mkv": Meta(id: 438631, title: "沙丘", year: "2021", poster: "p", type: "movie")]
        var mine = film("v", "沙丘", 2021, poster: "http://nas/p", file("v", "沙丘.mp4")), book = ExternalBook()
        mine.clip = true
        book.name(.movie, "沙丘", 2021, is: 438631, now: 1)
        c.shelf = shelf([(jelly, ExternalCatalog(movies: [mine]))], book)
        c.videos = c.mergedVideos(); c.metas = c.mergedMetas(english: false); c.dataVersion += 1
        let v = c.video(path: "ext:jelly001/v")
        ok(v.flatMap { c.meta($0) }?.isClip == true && v.flatMap { c.meta($0) }?.id == nil && v.flatMap { c.meta($0) }?.backdrop == "http://nas/p", "自己拍的：不认成同名的电影，画面当横图用")
        same(c.movies.map(\\.path), ["/ram/沙丘.2160p.mkv"], "影片库里没有自己拍的")
        same(v.map { c.versions(of: $0).count }, 1, "也不是那部电影的一个版本")
    }

    let named = ExternalShelf.build([(server: nas, catalog: ExternalCatalog(movies: [film("h", "Hero", 2003, file("h1", "h.mkv")), film("i", "同名", 2010, file("i1", "i.mkv")), film("j", "英雄", 1990, file("j1", "j.mkv"))]))], book: ExternalBook(), english: false, films: films)
    same(["h1", "i1", "j1"].map { named.metas["ext:nas00001/" + $0]?.id }, [11, nil, nil], "没编号的：同名、同年（差一年也算）的当成那一部；有两部对得上的、年份差得远的不认")

    // 翻库、搜索时看到的：只拿来画卡，不进片库；片库里有的不记
    m.shelf = ExternalShelf(); m.refresh()
    m.host(shelf([(jelly, ExternalCatalog(movies: [film("g", "路过", 2024, tmdb: 5, poster: "p", file("g1", "g.mkv"))], shows: [show("q", "路过的剧", tmdb: 6)]))]))
    let passing = Video(name: "g.mkv", path: "ext:jelly001/g1", size: nil, modified: nil, added: nil)
    same(m.meta(passing)?.title, "路过", "翻到的：画得出卡"); same(m.seriesMetas["ext:jelly001/tv/q"]?.id, 6, "剧也是")
    ok(m.video(path: passing.path) == nil && m.movies == before, "不进片库")
    same(m.lead(of: before[0]).path, before[0].path, "这个文件由哪张卡代表")
    // 字标是后来才问到的：画着的卡跟着换；片库里有的、点开过问全了的不动
    var dressed = ExternalBook(), full = Meta(id: 5, title: "路过", poster: "p", posterClean: "p", logo: "l")
    dressed.put(full, .movie, 5); full.id = 6; full.type = "tv"; dressed.put(full, .tv, 6)
    m.seriesPair.zh["ext:jelly001/tv/r"] = Meta(id: 7, title: "点开过的", logo: "own")
    m.seriesMetas["ext:jelly001/tv/r"] = m.seriesPair.zh["ext:jelly001/tv/r"]
    m.host(shelf([(jelly, ExternalCatalog(movies: [film("g", "路过", 2024, tmdb: 5, poster: "p", file("g1", "g.mkv"))], shows: [show("q", "路过的剧", tmdb: 6), show("r", "点开过的", tmdb: 7)]))], dressed))
    same([m.meta(passing)?.logo, m.meta(passing)?.posterClean, m.seriesMetas["ext:jelly001/tv/q"]?.logo, m.seriesMetas["ext:jelly001/tv/r"]?.logo], ["l", "p", "l", "own"], "字标后到：卡上换成有字标的")

    // 全拿掉：和没加过一样
    m.shelf = ExternalShelf(); m.refresh()
    same(m.movies, before, "移除服务器：片库回到原样"); same(m.series.count, 1, "剧集也是")

    // 资料：问到的在前，服务器自己的补；认不出的过两周再问
    var book = ExternalBook()
    book.put(Meta(id: 329865, title: "降临（TMDB）", poster: "tmdb"), .movie, 329865)
    let one = shelf([(nas, ExternalCatalog(movies: [film("b", "降临", 2016, tmdb: 329865, poster: "x", file("b1", "a.mkv"))]))], book)
    same(one.metas["ext:nas00001/b1"]?.title, "降临（TMDB）", "TMDB 问到的片名在前"); same(one.metas["ext:nas00001/b1"]?.year, "2016", "它没有的拿服务器的补")
    let now = 1_800_000_000.0
    ok(book.wantsName(.movie, "家庭录像", nil, now: now), "没问过的名字要问")
    book.name(.movie, "家庭录像", nil, is: nil, now: now)
    ok(!book.wantsName(.movie, "家庭录像", nil, now: now + 86_400) && book.wantsName(.movie, "家庭录像", nil, now: now + 15 * 86_400), "认不出的过两周再问")
    book.name(.movie, "沙丘", 2021, is: 438631, now: now)
    same(shelf([(nas, ExternalCatalog(movies: [film("a", "沙丘", 2021, file("a1", "a.mkv"))]))], book).metas["ext:nas00001/a1"]?.id, 438631, "按片名和年份认出来的编号用得上")
    // 字标另外问：先问来的那份只有片名、海报
    var plain = Meta(id: 8, title: "素", poster: "p"); plain.logoChecked = nil
    ok(book.wantsLogo(.movie, 8, english: false, now: now), "没问过的要问")
    book.put(plain, .movie, 8); ok(!book.wants(.movie, 8, english: false, now: now) && book.wantsLogo(.movie, 8, english: false, now: now), "只有海报的那份：字标还要问")
    var whole = Meta(id: 8, title: "全", poster: "p", logo: "l", stills: [Still(url: "s", thumb: nil)]); whole.cast = []
    book.put(whole, .movie, 8); ok(!book.wantsLogo(.movie, 8, english: false, now: now) && book.wantsLogo(.movie, 8, english: true, now: now), "问过的不再问；另一种语言另算")
    book.put(plain, .movie, 8); same(book.zh["movie:8"]?.logo, "l", "只有海报的那份晚到：不盖掉有字标的"); ok(book.zh["movie:8"]?.stills == nil && book.zh["movie:8"]?.cast == nil, "演员、剧照不留")
    book.miss(.tv, 9, now: now); ok(!book.wantsLogo(.tv, 9, english: false, now: now + 60), "TMDB 上没有的不追着问")
    book.keep(ids: [], names: []); ok(book.zh.isEmpty && book.named.isEmpty && book.missed.isEmpty, "移除以后不留着")
    same(ExternalBook.query(.movie, "沙丘 [IMAX] a/b", 2021), "沙丘 IMAX a b (2021).mkv", "拿去认的只有片名和年份")
    same(ExternalBook.query(.tv, "剧", nil), "剧 - S01E01.mkv", "剧集写成剧集的样子")
    // 存回来还是同一份
    let copy = try? JSONDecoder().decode(ExternalShelf.self, from: JSONEncoder().encode(one)); same(copy, one, "存在本机再读回来一样")
  `, `
enum Perf { static func log(_ s: String) {}; static func ms(since: Date) -> Int { 0 } }
${model}`, types]);
};
