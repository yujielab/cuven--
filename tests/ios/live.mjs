// 直播和短剧：收藏 / 看过在几台设备之间怎么合、画中画关掉以后停不停、别处出声时让不让、短剧被系统停下再回来、翻页器转屏后对不对得齐
export default ({ code, cut, ok, swift }) => {
  const live = code('Cuven/Core/Live.swift'), shorts = code('Cuven/Core/Shorts.swift'), sync = code('Cuven/Core/SavedSync.swift');
  const liveUI = code('Cuven/UI/LiveViews.swift'), shortsUI = code('Cuven/UI/ShortsViews.swift');
  /** 观察用的宏这里没有：去掉记号；要等几秒的换成几十毫秒 */
  const plain = s => s.replace(/@ObservationIgnored /g, '').replace(/\.seconds\((\d+)\)/g, (_, n) => `.milliseconds(${n * 6})`);
  const wait = `
@MainActor static func until(_ done: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<800 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
    return false
}
@MainActor static func nap(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }`;

  // ── 两边各改了一点，合成一份 ─────────────────────────────────────
  swift.push([null, `
    func m(_ mine: [String], _ base: [String]?, _ cloud: [String], _ newer: Bool = true) -> String { SavedMerge.ids(mine, base: base, cloud: cloud, newer: newer).joined() }
    same(m(["c", "a", "b"], ["a", "b"], ["d", "a", "b"]), "cdab", "两边各加一个：都留，这台的在前")
    same(m(["b"], ["a", "b"], ["d", "a", "b"]), "db", "这台取消一个、那边加一个：都算")
    same(m(["a", "b"], ["a", "b"], ["b"]), "b", "那边取消的跟着取消，不会又放回来")
    same(m(["b", "a"], ["a", "b"], ["c", "a", "b"]), "bca", "这台又看了一遍 b：挪到最前面")
    same(m(["b", "a"], ["a", "b"], ["a"]), "ba", "那边拿掉了 b、这台在那之后又看了：留着")
    same(m(["a", "b"], nil, ["b", "c"]), "abc", "没有底：两边都留，这台改得晚就在前")
    same(m(["a", "b"], nil, ["b", "c"], false), "bca", "没有底、那边改得晚：那边的在前")
    same(m([], nil, ["b", "c"]), "bc", "新设备：不会拿空的盖掉")
    same(m(["a"], ["a"], ["a"]), "a", "都没改")
  `, cut(sync, 'enum SavedMerge {')]);

  // ── 两台设备共用一份云端（账户服务按 baseVersion / 409 的规矩来）────────
  const world = `${wait}
enum Device {
    static let now = TaskLocal<String>(wrappedValue: "iPhone")
    nonisolated(unsafe) static var box: [String: [String: Any]] = [:]
    nonisolated(unsafe) static var who: [String: String] = [:]
}
final class UserDefaults: @unchecked Sendable {
    static let standard = UserDefaults()
    func data(forKey k: String) -> Data? { Device.box[Device.now.get()]?[k] as? Data }
    func string(forKey k: String) -> String? { Device.box[Device.now.get()]?[k] as? String }
    func set(_ v: Any?, forKey k: String) { Device.box[Device.now.get(), default: [:]][k] = v }
}
struct FileManager {
    static let \`default\` = FileManager()
    enum Dir { case cachesDirectory }
    enum Mask { case userDomainMask }
    static let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cuven-live-" + UUID().uuidString)
    func urls(for: Dir, in: Mask) -> [URL] {
        let u = Self.root.appendingPathComponent(Device.now.get())
        try? Foundation.FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return [u]
    }
    func removeItem(at u: URL) throws { try Foundation.FileManager.default.removeItem(at: u) }
}
enum UIApplication { static let didBecomeActiveNotification = "active" }
final class NotificationCenter: @unchecked Sendable {
    static let \`default\` = NotificationCenter()
    var list: [(String, String, (Int) -> Void)] = []
    @discardableResult func addObserver(forName n: String, object: Any?, queue: OperationQueue?, using f: @escaping (Int) -> Void) -> NSObjectProtocol {
        list.append((Device.now.get(), n, f)); return NSObject()
    }
    func post(_ n: String) { for (d, m, f) in list where d == Device.now.get() && m == n { f(0) } }
}
struct RefreshState { var userId: String }
enum TokenBroker { static func stored() -> RefreshState? { Device.who[Device.now.get()].map { RefreshState(userId: $0) } } }
enum L10n { static let locale = Locale(identifier: "zh-Hans") }
nonisolated(unsafe) static var gap = 60.0
@MainActor enum Cloud {
    static var docs: [String: (v: Int, value: Data)] = [:]
    static var failGets = 0, losesReply = false, gets = 0, puts = 0
    static var onGet: (() async -> Void)?, onPut: (() async -> Void)?, onList: (() async -> Void)?
    static func key(_ n: String) -> String { (TokenBroker.stored()?.userId ?? "-") + "/" + n }
    static func json(_ k: String) -> [String: Any] { docs[k].flatMap { (try? JSONSerialization.jsonObject(with: $0.value)) as? [String: Any] } ?? [:] }
    static func write(_ k: String, _ o: [String: Any]) { docs[k] = ((docs[k]?.v ?? 0) + 1, try! JSONSerialization.data(withJSONObject: o)) }
    static func doc(_ k: String) -> Any { docs[k].map { ["version": "v\\($0.v)", "value": json(k)] as [String: Any] } ?? ["version": NSNull(), "value": NSNull()] }
    static func handle(_ method: String, _ path: String, _ body: Data?) async -> Result<Data, SecurityAPI.Failure> {
        func out(_ o: Any) -> Result<Data, SecurityAPI.Failure> { .success(try! JSONSerialization.data(withJSONObject: o)) }
        if path == "/v1/live/channels" {
            let f = onList; onList = nil; await f?()
            return out(["at": 1, "channels": ["a", "b", "c", "d", "e"].map { ["id": $0, "n": $0, "s": 1] }])
        }
        if path == "/v1/shorts" { return out(["platforms": [["id": "p", "name": "P", "langs": [], "feeds": []]]]) }
        let k = key(String(path.dropFirst("/v1/data/".count)))
        if method == "GET" {
            gets += 1
            let f = onGet; onGet = nil; await f?()
            if failGets > 0 { failGets -= 1; return .failure(.init(status: 0, code: "network")) }
            return out(doc(k))
        }
        let f = onPut; onPut = nil; await f?()
        let o = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any] ?? [:]
        if let base = o["baseVersion"], (base as? String) != docs[k].map({ "v\\($0.v)" }) {
            return .failure(.init(status: 409, code: "conflict", body: try! JSONSerialization.data(withJSONObject: ["current": doc(k)])))
        }
        puts += 1
        write(k, o["value"] as? [String: Any] ?? [:])
        if losesReply { losesReply = false; return .failure(.init(status: 0, code: "network")) }
        return out(["version": "v\\(docs[k]!.v)"])
    }
}
enum SecurityAPI {
    struct Failure: Error, Sendable {
        var status: Int, code: String, message = "", body: Data? = nil
        static var badReply: Failure { .init(status: 200, code: "bad_reply") }
        var isNetwork: Bool { status == 0 }
    }
    static func authed(_ method: String, _ path: String, body: Data? = nil, timeout: Double = 20) async -> Result<Data, Failure> { await Cloud.handle(method, path, body) }
    static func authedJSON<T: Decodable>(_ method: String, _ path: String, _ o: [String: Any]? = nil, as: T.Type) async -> Result<T, Failure> { .failure(.badReply) }
}
${cut(code('Cuven/Core/CloudSync.swift'), 'enum CloudData {')}
@MainActor
${cut(sync, 'protocol SavedLists')}
@MainActor
${plain(cut(sync, 'final class SavedSync {')).replace('> 60 else', '> gap else')}
${cut(sync, 'enum SavedMerge {')}
/// 在某一台设备上做一件事
@MainActor static func at<T>(_ d: String, _ f: @MainActor () -> T) -> T { Device.now.withValue(d) { f() } }
@MainActor static func on<T>(_ d: String, _ f: @MainActor () async -> T) async -> T { await Device.now.withValue(d) { await f() } }`;

  // 短剧的那一份：取片单、搜索那些不用
  const whole = cut(shorts, 'final class ShortsStore: SavedLists {');
  const book = whole.slice(0, whole.indexOf('    private static let queryAllowed')) + whole.slice(whole.indexOf('    func toggleFavorite('));
  swift.push([null, `
    @MainActor func cloud(_ who: String = "u1") -> String { let o = Cloud.json(who + "/live"); return ((o["fav"] as? [String]) ?? []).joined() + "|" + ((o["recent"] as? [String]) ?? []).joined() }
    @MainActor func mine(_ s: LiveStore) -> String { s.favorites.joined() + "|" + s.recents.joined() }
    @MainActor func start(_ d: String, _ who: String = "u1") async -> LiveStore {
        Device.who[d] = who
        let s = at(d) { LiveStore() }
        await on(d) { await s.refreshIfNeeded() }
        return s
    }
    // 一、一阵没刷新过的那台点开一个台
    let phone = await start("iPhone"), pad = await start("iPad")
    at("iPhone") { phone.toggleFavorite("a"); phone.toggleFavorite("b") }
    ok(await until { cloud() == "ba|" } && Cloud.puts == 1, "收藏两个：连着改只写一次")
    same(Set(Cloud.json("u1/live").keys), ["fav", "recent", "at"], "云端的格式没变（旧版 App 照样读得了）")
    at("iPad") { pad.noteWatched("c") }
    ok(await until { cloud() == "ba|c" }, "另一台点开一个台：刚收藏的还在 → " + cloud())
    same(mine(pad), "ba|c", "那台自己也看到了刚收藏的")
    await on("iPhone") { await phone.refresh() }
    same(mine(phone), "ba|c", "这台刷新后收藏还在，也有那台看过的")
    // 二、一台取消、另一台收藏
    at("iPhone") { phone.toggleFavorite("a") }
    ok(await until { cloud() == "b|c" }, "取消传得上去")
    at("iPad") { pad.toggleFavorite("d") }
    ok(await until { cloud() == "db|c" } && mine(pad) == "db|c", "那台再收藏一个：取消了的不回来 → " + cloud())
    // 三、重启过：别处取消的还是不回来（上次对齐时的样子存在本机）
    await on("iPhone") { await phone.refresh() }
    at("iPhone") { phone.toggleFavorite("d") }
    ok(await until { cloud() == "b|c" }, "又取消一个")
    let pad2 = at("iPad") { LiveStore() }
    same(mine(pad2), "db|c", "重启后先摆出本机存着的")
    ok(pad2.access == .allowed && pad2.channels.count == 5, "频道表也是存着的，没连上网就能点")
    at("iPad") { pad2.noteWatched("e") }
    ok(await until { cloud() == "b|ec" } && mine(pad2) == "b|ec", "重启后点开一个台：取消了的不回来 → " + cloud())
    // 四、拿不到云端那一份：不写，改的都还在，下次补上
    Cloud.failGets = 1
    var tv = await start("TV")
    same(mine(tv), "|", "新设备，拉收藏的那一次断了")
    Cloud.failGets = 1
    var n = Cloud.puts
    at("TV") { tv.noteWatched("a") }
    await nap(60)
    ok(Cloud.puts == n && cloud() == "b|ec", "不拿空的去盖")
    await on("TV") { await tv.refreshIfNeeded() }
    ok(await until { cloud() == "b|aec" } && mine(tv) == "b|aec", "回到主页时补上 → " + cloud())
    // 五、写的时候别处刚好也写了（409）：拿那一份再合一次
    Cloud.onPut = { Cloud.write("u1/live", ["fav": ["c", "b"], "recent": ["d", "a", "e", "c"], "at": 1]) }
    at("TV") { tv.toggleFavorite("e") }
    ok(await until { cloud() == "ecb|daec" } && mine(tv) == "ecb|daec", "撞上了再合一次，两边的都在 → " + cloud())
    // 六、其实写上了、没收到回话；这台接着又取消了它
    Cloud.losesReply = true
    n = Cloud.puts
    at("TV") { tv.toggleFavorite("a") }
    ok(await until { Cloud.puts == n + 1 } && cloud() == "aecb|daec", "写上了，回话丢了")
    await nap(20)
    at("TV") { tv.toggleFavorite("a") }
    ok(await until { cloud() == "ecb|daec" } && mine(tv) == "ecb|daec", "再取消：不会当成别处加的又放回来 → " + mine(tv))
    // 六之二、写上了、没收到回话，App 就被关掉了；重启后取消刚加的那一个
    Cloud.losesReply = true
    n = Cloud.puts
    at("TV") { tv.toggleFavorite("d") }
    ok(await until { Cloud.puts == n + 1 } && cloud() == "decb|daec", "又写上了一次，回话又丢了")
    await nap(20)
    tv = at("TV") { LiveStore() }
    at("TV") { tv.toggleFavorite("d") }
    ok(await until { cloud() == "ecb|daec" } && mine(tv) == "ecb|daec", "重启过也认得出那份是自己写的：取消了的不回来 → " + mine(tv))
    // 七、写到一半又改了：正在写的不作废，新改的接着写
    n = Cloud.puts
    Cloud.onPut = { at("TV") { tv.toggleFavorite("c") }; await nap(40) }
    at("TV") { tv.toggleFavorite("d") }
    ok(await until { cloud() == "deb|daec" } && mine(tv) == "deb|daec" && Cloud.puts == n + 2, "写到一半又取消一个 → " + cloud())
    // 八、别的设备的钟快：写上去的时间照样比它晚（旧版 App 才认）
    Cloud.write("u1/live", ["fav": ["b"], "recent": ["a"], "at": 9e15])
    at("TV") { tv.toggleFavorite("c") }
    ok(await until { cloud() == "cb|a" } && (Cloud.json("u1/live")["at"] as? Double ?? 0) > 9e15, "at 总比上一份大 → " + cloud())
    n = Cloud.puts
    await on("TV") { await tv.refresh() }
    ok(Cloud.puts == n, "两边一样：不白写")
    // 九、云端那份被清掉了：不当成别处全取消了；读不懂的：不去动它
    Cloud.docs["u1/live"] = nil
    at("TV") { tv.noteWatched("b") }
    ok(await until { cloud() == "cb|ba" }, "云端没有了：本机的写回去 → " + cloud())
    Cloud.write("u1/live", ["fav": "乱的", "at": 5])
    n = Cloud.puts
    at("TV") { tv.noteWatched("c") }
    await nap(60)
    ok(Cloud.puts == n && mine(tv) == "cb|cba", "云端那份读不懂：不盖掉它，本机的还在")
    // 十、回到前台：别的设备刚改过的也看得到（一分钟内不重复问）
    Cloud.write("u1/live", ["fav": ["e"], "recent": [], "at": 9e15])
    n = Cloud.gets
    at("iPad") { NotificationCenter.default.post("active") }
    await nap(30)
    ok(Cloud.gets == n, "刚对过：不问")
    gap = 0
    at("iPad") { NotificationCenter.default.post("active") }
    ok(await until { pad2.favorites == ["e"] }, "隔一阵回到前台：跟上别处改的")
    gap = 60
    // 十一、换人登录：上一个人的不写进这个人的账户
    Cloud.write("u2/live", ["fav": ["e"], "recent": ["d"], "at": 7])
    Device.who["iPad"] = "u2"
    n = Cloud.puts
    at("iPad") { pad2.noteWatched("a") }
    await nap(60)
    ok(Cloud.puts == n && cloud("u2") == "e|d", "被踢下线换个人登录、主页还没换过来就点了一个台：不写 → " + cloud("u2"))
    await on("iPad") { await pad2.refreshIfNeeded() }
    same(mine(pad2), "e|d", "换过来以后是这个人自己的")
    // 十二、对到一半换了人：这一轮作废
    Cloud.onGet = { Device.who["iPad"] = "u3" }
    at("iPad") { pad2.toggleFavorite("b") }
    await nap(60)
    ok(Cloud.puts == n && cloud("u2") == "e|d" && cloud("u3") == "|", "拿云端那份时换了人：谁的都不写")
    Cloud.write("u3/live", ["fav": ["c"], "recent": [], "at": 7])
    Device.who["iPad"] = "u2"
    let pad3 = await start("iPad", "u2")
    Cloud.onList = { Device.who["iPad"] = "u3" }
    await on("iPad") { await pad3.refresh() }
    ok(await until { mine(pad3) == "c|" } && pad3.owner == "u3" && cloud("u3") == "c|", "取频道表时换了人：换成新的人的 → " + mine(pad3))
    // 十三、旧版存的（没有底）：升上来第一次两边都留
    Device.box["old"] = ["cuven_live_prefs": Data(#"{"owner":"u1","fav":["d"],"recent":["d"],"at":1}"#.utf8)]
    Cloud.write("u1/live", ["fav": ["e"], "recent": ["a"], "at": 5])
    let old = await start("old")
    ok(mine(old) == "ed|ad" && cloud() == "ed|ad", "旧版升上来：两边都留 → " + cloud())

    // ── 短剧：收藏、看到第几集第几秒 ──
    @MainActor func drama(_ id: String) -> ShortDrama { ShortDrama(id: id, title: id, cover: nil, intro: nil, eps: 60, tags: nil) }
    @MainActor func shows(_ s: ShortsStore) -> String {
        s.favorites.map(\\.drama).joined() + "|" + s.history.map { "\\($0.drama)\\($0.episode)" }.joined(separator: " ")
    }
    @MainActor func there(_ who: String = "s1") -> String {
        let o = Cloud.json(who + "/shorts")
        let f = (o["fav"] as? [[String: Any]]) ?? [], h = (o["hist"] as? [[String: Any]]) ?? []
        return f.map { $0["drama"] as! String }.joined() + "|" + h.map { "\\($0["drama"]!)\\($0["episode"]!)" }.joined(separator: " ")
    }
    @MainActor func open(_ d: String, _ who: String = "s1") async -> ShortsStore {
        Device.who[d] = who
        let s = at(d) { ShortsStore() }
        await on(d) { await s.refreshIfNeeded() }
        return s
    }
    let ph = await open("短iPhone"), pd = await open("短iPad")
    at("短iPhone") {
        ph.toggleFavorite("p", drama("a"))
        ph.noteProgress("p", drama("a"), episode: 45, position: 30, total: 60, push: true)
    }
    ok(await until { there() == "a|a45" }, "收藏一部、看到第 45 集 → " + there())
    same(Set(Cloud.json("s1/shorts").keys), ["fav", "hist", "at"], "短剧：云端的格式没变")
    await nap(3)
    at("短iPad") { pd.noteProgress("p", drama("b"), episode: 1, position: 5, total: 60, push: true) }
    ok(await until { there() == "a|b1 a45" } && shows(pd) == "a|b1 a45", "一阵没刷新过的那台点开另一部：收藏和第 45 集都还在 → " + there())
    // 同一部两边都看过：看得晚的那条赢，不看谁先写
    at("短iPad") { pd.noteProgress("p", drama("a"), episode: 46, position: 9, total: 60, push: false) }
    await nap(3)
    at("短iPhone") { ph.noteProgress("p", drama("a"), episode: 47, position: 0, total: 60, push: true) }
    ok(await until { there() == "a|a47 b1" }, "这台看到 47 集")
    at("短iPad") { pd.toggleFavorite("p", drama("b")) }
    ok(await until { there() == "ba|a47 b1" } && shows(pd) == "ba|a47 b1", "那台手里的 46 集不会盖掉 47 集 → " + there())
    // 移除看过的：别处不把它放回来；移除以后又看了的留着
    await on("短iPhone") { await ph.refresh() }
    at("短iPhone") { ph.removeHistory(ph.history[1]); ph.removeHistory(ph.history[0]) }
    ok(await until { there() == "ba|" }, "这台把看过的两部都移除 → " + there())
    var pd2 = at("短iPad") { ShortsStore() }
    at("短iPad") { pd2.noteProgress("p", drama("b"), episode: 2, position: 0, total: 60, push: true) }
    ok(await until { there() == "ba|b2" } && shows(pd2) == "ba|b2", "那台重启过、又看了 b：b 留着，a 不回来 → " + there())
    // 写上了、没收到回话，App 就被关掉了；重启后移除刚看的那一部、取消刚收藏的那一部
    var puts = Cloud.puts
    Cloud.losesReply = true
    at("短iPad") {
        pd2.toggleFavorite("p", drama("c"))
        pd2.noteProgress("p", drama("c"), episode: 3, position: 0, total: 60, push: true)
    }
    ok(await until { Cloud.puts == puts + 1 } && there() == "cba|c3 b2", "写上了，回话丢了 → " + there())
    await nap(20)
    pd2 = at("短iPad") { ShortsStore() }
    at("短iPad") { pd2.toggleFavorite("p", drama("c")); pd2.removeHistory(pd2.history[0]) }
    ok(await until { there() == "ba|b2" } && shows(pd2) == "ba|b2", "重启过也认得出那份是自己写的：取消、移除了的不回来 → " + there())
    // 取消收藏、换人登录
    at("短iPad") { pd2.toggleFavorite("p", drama("a")) }
    ok(await until { there() == "b|b2" }, "取消一部 → " + there())
    puts = Cloud.puts
    Device.who["短iPad"] = "s2"
    at("短iPad") { pd2.noteProgress("p", drama("c"), episode: 3, position: 0, total: 60, push: true) }
    await nap(60)
    ok(Cloud.puts == puts && there("s2") == "|", "换了人登录：上一个人看过的不写进来 → " + there("s2"))
    await on("短iPad") { await pd2.refreshIfNeeded() }
    ok(shows(pd2) == "|", "换过来以后是这个人自己的（还没有）")
    try? Foundation.FileManager.default.removeItem(at: FileManager.root)
  `, `${world}
static func L(_ a: String, _ b: String = "") -> String { a }
${cut(live, 'struct LiveChannel:').replace(/\n[^\n]*static func regionName[\s\S]*$/, '\n}')}
${cut(live, 'struct LiveCatalog')}
${cut(live, 'struct LiveCount')}
@MainActor
${plain(cut(live, 'final class LiveStore: SavedLists {'))}
${['struct ShortPlatform:', 'struct ShortCategory', 'struct ShortHotWord', 'struct ShortSearchAll', 'enum ShortHomeCat', 'struct ShortHome:', 'struct ShortDrama', 'struct ShortEpisodes', 'struct ShortPlayInfo', 'struct ShortRef'].map(t => cut(shorts, t)).join('\n')}
@MainActor
${plain(book)}`]);

  // ── 放：画中画、让出声音、被系统停下、续播 ─────────────────────────
  // 直播和短剧两个播放器都是真的，系统播放器是假的（行为照系统的：delegate 弱引用；放到头先停下再说放完了；进后台自己停）
  const captions = live.slice(live.indexOf('    struct Caption: Identifiable'), live.indexOf('    @ObservationIgnored private var urls: [URL] = []'));
  const playback = cut(shorts, 'final class ShortPlayback {');
  const watch = cut(liveUI, 'struct LiveWatchView: View {');
  const still = cut(live, 'func stillOpen()').replace('milliseconds(50)', 'milliseconds(5)');
  ok(captions.length > 500 && playback.length > 5000, '剪得到直播的字幕那一段、短剧的播放器');
  swift.push([null, `
    let live = LivePlayback.shared, short = ShortPlayback.shared, film = PlayerCoordinator.shared, store = ShortsStore.shared
    let bbc = LiveChannel(id: "bbc", name: "BBC"), cnn = LiveChannel(id: "cnn", name: "CNN")
    /// 打开一个看台页：编号、它的系统播放器
    @MainActor func watch(_ ch: LiveChannel) -> (UUID, AVPlayerViewController) {
        let id = UUID(), vc = AVPlayerViewController()
        vc.player = live.player
        vc.delegate = live.pip
        live.pageShown(id, context: ["bbc", "cnn"]) { t in Nav.pushed.append(t) }
        live.play(ch)
        return (id, vc)
    }
    @MainActor func on() async -> Bool { let r = await until { live.player.currentItem != nil }; live.player.ready(); return await until { live.state == .playing } && r }
    @MainActor func attached() async -> Bool { let r = await until { live.player.currentItem != nil }; live.player.ready(); await nap(120); return r }
    @MainActor func showing() async -> Bool { let r = await until { short.player.currentItem != nil }; short.player.ready(); return await until { short.state == .playing } && r }

    // ── 直播的画中画 ──
    do {
        var (page, vc): (UUID, AVPlayerViewController?) = { let w = watch(bbc); return (w.0, w.1) }()
        ok(await on(), "放起来了")
        vc!.startPiP()
        weak let first = vc
        vc = nil
        live.pageHidden(page)
        ok(live.inPiP && live.state == .playing && live.player.rate == 1 && first != nil, "开着小窗离开看台页：接着放，小窗有人拿着")
        first?.closePiP()
        ok(!live.inPiP && live.state == .idle && live.player.currentItem == nil && first == nil, "页面走了以后点小窗的叉：停下来，标志放掉")
        (page, vc) = watch(cnn)
        ok(await on(), "再看一个台")
        live.pageHidden(page)
        ok(live.state == .idle && live.player.rate == 0, "看完按返回：声音停得下来")
        // 人还在看台页里就叉掉：不算离开
        (page, vc) = watch(bbc)
        ok(await on(), "再看一个台（二）")
        vc!.startPiP()
        vc!.closePiP()
        ok(!live.inPiP && live.state == .playing && live.current?.id == "bbc", "人还在看台页里叉掉小窗：这一页照旧")
        // 小窗开着又换台、又进了别的看台页
        vc!.startPiP()
        live.play(cnn)
        ok(live.inPiP, "小窗开着换台：小窗还算开着")
        ok(await on(), "换过来了")
        let (page2, vc2) = watch(bbc)
        live.pageHidden(page)
        ok(await on(), "先进新的一页、旧的一页后走：不误停")
        live.pageHidden(page2)
        ok(live.state == .playing, "小窗还开着：离开了也接着放")
        // 小窗点「还原」：看台页都关了，推一页回来
        var done: Bool?
        Nav.pushed = []
        vc!.restorePiP { done = $0 }
        ok(await until { !Nav.pushed.isEmpty }, "还原：看台页推回来")
        same(Nav.pushed, [LiveWatchTarget(id: "bbc", context: ["bbc", "cnn"])], "推的是正在放的这个台，还在原来那一串里")
        ok(Nav.tab == "home" && done == nil, "先切回主页那一栈；页面没出来之前小窗先别收")
        let back = UUID()
        live.pageShown(back, context: []) { _ in }
        ok(await until { done == true } && !live.inPiP && live.state == .playing, "页面出来了：小窗收回去，接着放")
        live.pageHidden(back)
        ok(live.state == .idle, "再按返回：停得下来")
        // 没开小窗，新的一页先出来、旧的一页后走：不能把新的当成也没了
        let (pageA, _) = watch(cnn), pageB = UUID()
        ok(await on(), "再看一个台（四）")
        live.pageShown(pageB, context: []) { _ in }
        live.pageHidden(pageA)
        ok(live.state == .playing, "新的一页先出来、旧的后走：接着放")
        live.pageHidden(pageB)
        ok(live.state == .idle, "新的也走了：停")
        // 看台页还在主页那一栈里、人在别的标签：切回去就有了，不再推一页
        let (page3, vc3) = watch(bbc)
        ok(await on(), "再看一个台（三）")
        vc3.startPiP()
        live.pageHidden(page3)
        Nav.pushed = []
        Nav.onHome = { Task { await nap(20); live.pageShown(page3, context: []) { t in Nav.pushed.append(t) } } }
        done = nil
        vc3.restorePiP { done = $0 }
        ok(await until { done == true } && Nav.pushed.isEmpty && live.state == .playing, "切回主页那一栈页面就出来了：不重复推")
        Nav.onHome = nil
        // 开不起来的小窗不算开着
        vc3.startPiP(fails: true)
        live.pageHidden(page3)
        ok(!live.inPiP && live.state == .idle, "小窗没开成：离开照样停")
        _ = vc2
    }

    // ── 让出声音 ──
    do {
        live.hush(); short.hush()
        ok(live.state == .idle && short.state == .idle, "没在放：什么都不做")
        let (page, _) = watch(bbc)
        ok(await on(), "直播放着")
        NotificationCenter.default.post(.cuvenPlayerPresented)
        ok(live.state == .paused && live.player.rate == 0 && live.player.currentItem != nil, "影片播放器盖上来了：直播停下，画面留着")
        live.hush(); live.hush()
        ok(live.state == .paused, "重复叫没事")
        await nap(120)
        ok(live.state == .paused && live.streamNumber == 1, "停着不算放不出来，不去换下一条")
        live.player.play()
        ok(await until { live.state == .playing }, "人在系统播放器里点播放：接着放")
        live.hush()
        live.resume()
        ok(await until { live.state == .playing } && live.player.rate == 1, "在频道列表里再点这个台：接着放")
        // 载入中被叫停
        live.play(cnn)
        ok(await until { live.player.currentItem != nil }, "正在载入")
        live.hush()
        await nap(120)
        ok(live.state == .paused && live.streamNumber == 1, "载入到一半被叫停：不算等太久，不去换下一条")
        Gate.close()
        live.play(cnn)
        live.hush()
        ok(live.state == .paused, "还在要地址就被叫停")
        Gate.open()
        ok(await until { live.player.currentItem != nil }, "地址来了")
        live.player.ready()
        await nap(120)
        ok(live.state == .paused && live.player.rate == 0 && live.streamNumber == 1, "地址后来才到：不自己放出来，也不去换下一条")
        live.player.play()
        ok(await until { live.state == .playing }, "人点了再放")
        Gate.close()
        live.play(bbc)
        live.hush()
        live.resume()
        Gate.open()
        ok(await on(), "还在要地址时停了又点：地址来了就放")
        // 开始放：影片的小窗先停；停影片时反过来叫的那一下不能把自己刚开的又停掉
        film.isOpen = true
        film.sounding = true
        live.play(cnn)
        ok(!film.sounding && live.state == .loading, "直播开始放：影片的小窗停下，自己不受影响")
        ok(await on(), "直播放起来了")
        // 看台页自己又出来了，不是人点的
        live.pageHidden(page)
        let tab = Page("cnn")
        tab.appear()
        ok(film.isOpen && live.state == .loading, "点开一个台：照放")
        ok(await on(), "放起来了（看台页）")
        film.sounding = true
        tab.disappear()
        tab.appear()
        ok(await attached() && live.state == .paused && live.player.rate == 0 && live.streamNumber == 1 && film.sounding, "影片还开着小窗，从别的标签回来：先停着，不抢它的声音，也不去换下一条")
        live.player.play()
        ok(await until { live.state == .playing } && !film.sounding, "点了播放：放起来，影片停下")
        film.sounding = true
        tab.disappear()
        tab.appear()
        tab.start("cnn", tapped: true)
        ok(!film.sounding && live.state == .loading, "刚回来就点了这个台：马上放")
        await nap(130)
        ok(await on(), "不会又被停下")
        tab.disappear()
        tab.appear()
        tab.disappear()
        await nap(130)
        ok(live.state == .idle && live.current == nil, "刚回来又走了：不在看不见的地方开播")
        // 影片正在收起来：底下这一页先出来，等它收完接着放
        film.sounding = true
        tab.appear()
        await nap(20)
        film.isOpen = false
        ok(await on() && live.current?.id == "cnn", "影片关掉了：接着放")
        // 直播和短剧之间
        let n = film.pauses
        short.open(platform: "p", drama: Drama.a, episode: 1)
        ok(live.state == .paused && live.player.rate == 0 && short.state == .loading, "短剧开始放：直播停下")
        ok(await showing(), "短剧放起来了")
        ok(film.pauses == n, "没有影片开着：不去动它")
        live.player.play()
        ok(await until { live.state == .playing } && short.state == .paused && short.player.rate == 0, "再点直播：短剧停下")
        tab.disappear()
        film.isOpen = true
        film.sounding = true
        short.togglePause()
        ok(!film.sounding && short.state == .playing && short.player.rate == 1, "短剧点了接着放：影片的小窗停下，自己照放")
        film.isOpen = false
        short.player.tick(3)
        short.player.systemPause()
        ok(await until { short.state == .paused }, "停影片时反过来停的那一下不留下痕迹：之后摘耳机照样认得出")
        // 影片还开着小窗、自己又回到看短剧的那一页：先停着
        film.isOpen = true
        film.sounding = true
        short.stop()
        short.open(platform: "p", drama: Drama.a, episode: 1, resume: 12, quiet: true)
        ok(await until { short.player.currentItem != nil }, "短剧：挂上了")
        short.player.ready()
        await nap(100)
        ok(film.sounding && short.state == .paused && short.player.rate == 0 && short.player.at == 12 && short.currentURL?.lastPathComponent == "1-0", "短剧：先停着，不抢影片的声音，画面停在接着放的地方")
        short.togglePause()
        ok(!film.sounding && short.player.rate == 1 && short.player.at == 12, "短剧：点一下从那儿接着放，影片停下")
        ok(await until { short.state == .playing }, "短剧：放起来了")
        film.isOpen = false
        // 短剧载入中被叫停
        Gate.close()
        short.open(platform: "p", drama: Drama.a, episode: 2)
        NotificationCenter.default.post(.cuvenPlayerPresented)
        Gate.open()
        ok(await until { short.player.currentItem != nil }, "短剧：地址来了")
        short.player.ready()
        await nap(100)
        ok(short.state == .paused && short.player.rate == 0 && short.currentURL?.lastPathComponent == "2-0", "短剧：载入中被叫停，不自己放出来，也不去换下一条")
        short.togglePause()
        ok(await until { short.state == .playing }, "短剧：点一下接着放")
        // 停着、等回到前台自己接着放的，也别放了
        short.player.tick(5)
        NotificationCenter.default.post("resign")
        short.player.systemPause()
        ok(await until { short.state == .paused }, "切出去，系统停下")
        short.hush()
        NotificationCenter.default.post("active")
        await nap(20)
        ok(short.state == .paused && short.player.rate == 0, "这期间别处要出声了：回来不自己放")
        short.stop()
    }

    // ── 短剧：被系统停下、放完、断流、续播 ──
    do {
        store.log = []
        short.open(platform: "p", drama: Drama.a, episode: 1)
        ok(await showing(), "放起来了（短剧）")
        short.player.tick(4)
        ok(await until { short.position == 4 }, "放了 4 秒")
        NotificationCenter.default.post("resign")
        short.player.systemPause()
        ok(await until { short.state == .paused }, "切出去、系统停下：界面知道是停着的（有播放键）")
        ok(store.log.last == "1@4", "停下时记一次看到哪儿")
        NotificationCenter.default.post("active")
        ok(await until { short.state == .playing } && short.player.rate == 1, "回来自己接着放")
        // 只拉了一下控制中心：没停过，不动它
        NotificationCenter.default.post("resign")
        NotificationCenter.default.post("active")
        ok(short.state == .playing && short.player.plays == 2, "没被停下的：不多此一举")
        // 摘耳机：人还在前台
        short.player.systemPause()
        ok(await until { short.state == .paused }, "摘耳机：停下，有播放键")
        await nap(20)
        ok(short.player.rate == 0, "不自己放出声")
        NotificationCenter.default.post("resign")
        NotificationCenter.default.post("active")
        await nap(10)
        ok(short.state == .paused && short.player.rate == 0, "之后切出去再回来也不放")
        short.togglePause()
        ok(short.state == .playing && short.player.rate == 1, "点一下就接着放")
        // 人按的暂停
        short.togglePause()
        NotificationCenter.default.post("resign")
        NotificationCenter.default.post("active")
        await nap(10)
        ok(short.state == .paused && short.player.rate == 0, "自己按的暂停：切出去再回来不会放起来")
        // 停着的时候这条流坏了：从停的地方重新取
        short.player.tick(20)
        ok(await until { short.position == 20 }, "看到 20 秒")
        short.player.currentItem?.status = .failed
        await nap(5)
        ok(short.state == .paused, "停着时流断了：先不管")
        short.togglePause()
        ok(await showing() && short.player.at == 20 && short.currentURL?.lastPathComponent == "1-0", "点播放：马上重新要地址，从 20 秒接着放")
        // 载入时切出去：不算超时；回来接着载
        Gate.close()
        short.open(platform: "p", drama: Drama.a, episode: 2)
        Gate.open()
        ok(await until { short.player.currentItem != nil }, "第 2 集的地址来了")
        NotificationCenter.default.post("resign")
        short.player.systemPause()
        await nap(100)
        ok(short.state == .loading && short.currentURL?.lastPathComponent == "2-0", "在后台不算「等太久」，不去换下一条")
        NotificationCenter.default.post("active")
        ok(short.player.rate == 1, "回来接着载")
        ok(await showing(), "放起来了（第 2 集）")
        await nap(100)
        ok(short.currentURL?.lastPathComponent == "2-0", "放起来以后不再算超时")
        // 载入太久：换下一条地址，照旧
        short.open(platform: "p", drama: Drama.a, episode: 3)
        ok(await until { short.currentURL?.lastPathComponent == "3-1" }, "等太久：换下一条地址")
        ok(await showing(), "放起来了（第 3 集，也是最后一集）")
        // 放到头照样算放完；最后一集再点一下从头重看
        var ended = 0
        short.onEnded = { ended = $0 }
        short.player.finish()
        ok(await until { short.state == .ended } && ended == 3 && store.log.filter { $0 == "3@60" }.count == 1, "放到头：算放完，不算被系统停下")
        short.togglePause()
        ok(short.state == .playing && short.player.rate == 1 && short.player.at == 0, "点一下从头重看：正在放（播放键收起来）")
        short.togglePause()
        ok(short.state == .paused && short.player.rate == 0, "再点一下是暂停")
        short.stop()
        // 接着上次看：还没放起来就离开、第一次没连上又重试，都不把上次的位置丢掉
        store.log = []
        short.open(platform: "p", drama: Drama.a, episode: 1, resume: 33)
        short.stop()
        same(store.log, [], "还没放起来就走了：不把看到 33 秒改成 0 秒")
        store.fails = true
        short.open(platform: "p", drama: Drama.a, episode: 1, resume: 33)
        ok(await until { if case .failed = short.state { return true } else { return false } }, "没连上")
        store.fails = false
        short.retry()
        ok(await showing() && short.player.at == 33, "点重试：还是从 33 秒接着放")
        // 中途换了人登录
        store.owner = "u2"
        store.log = []
        short.player.tick(40)
        await nap(5)
        short.stop()
        same(store.log, [], "看到一半换了人登录：不记到这个人头上")
        store.owner = "u1"
    }
  `, `${wait}
static func L(_ a: String, _ b: String = "") -> String { a }
typealias NSString = String
struct CMTime { var seconds: Double
    init(value: Int, timescale: Int) { seconds = Double(value) / Double(timescale) }
    init(seconds: Double, preferredTimescale: Int) { self.seconds = seconds }
    static let zero = CMTime(value: 0, timescale: 1) }
final class NSKeyValueObservation { let end: () -> Void; init(_ e: @escaping () -> Void) { end = e }; deinit { end() } }
enum KVO { case new }
struct Name: Hashable, ExpressibleByStringLiteral { let s: String; init(stringLiteral v: String) { s = v }
    static let cuvenPlayerPresented: Name = "film", AVPlayerItemDidPlayToEndTime: Name = "end", AVPlayerItemFailedToPlayToEndTime: Name = "fail" }
enum UIApplication { static let willResignActiveNotification: Name = "resign", didBecomeActiveNotification: Name = "active" }
final class NotificationCenter: @unchecked Sendable {
    final class Token: NSObject { var name: Name = "", f: (Int) -> Void = { _ in }; weak var object: AnyObject? }
    static let \`default\` = NotificationCenter()
    var list: [Token] = []
    @discardableResult func addObserver(forName n: Name, object: AnyObject?, queue: OperationQueue?, using f: @escaping (Int) -> Void) -> NSObjectProtocol {
        let t = Token(); t.name = n; t.f = f; t.object = object; list.append(t); return t
    }
    func removeObserver(_ o: NSObjectProtocol) { list.removeAll { $0 === o } }
    func post(_ n: Name, _ o: AnyObject? = nil) { for t in list where t.name == n && t.object === o { t.f(0) } }
}
struct Range { var timeRangeValue: (duration: CMTime, start: CMTime) }
final class AVMutableMetadataItem { enum ID { case commonIdentifierTitle }; var identifier: ID?, value: NSString?, extendedLanguageTag: String? }
final class CVPixelBuffer {}
static let kCVPixelBufferPixelFormatTypeKey = "f", kCVPixelFormatType_32BGRA = 1
static func CACurrentMediaTime() -> Double { 0 }
/// 声音的类别（PlaybackAudio.swift）：这里不管
@MainActor enum PlaybackAudio { static func open(_ what: String) {} }
final class AVPlayerItemVideoOutput { init(pixelBufferAttributes: [String: Any]) {}
    func itemTime(forHostTime: Double) -> CMTime { .zero }
    func hasNewPixelBuffer(forItemTime: CMTime) -> Bool { false }
    func copyPixelBuffer(forItemTime: CMTime, itemTimeForDisplay: Int?) -> CVPixelBuffer? { nil } }
final class AVPlayerItem {
    enum Status { case unknown, readyToPlay, failed }
    var status = Status.unknown { didSet { fire() } }
    var preferredForwardBufferDuration = 0.0, externalMetadata: [AVMutableMetadataItem] = [], loadedTimeRanges: [Range] = []
    var duration = CMTime(value: 60, timescale: 1), presentationSize = CGSize(width: 9, height: 16)
    var watchers: [Int: () -> Void] = [:]
    init(url: URL) {}
    func fire() { for w in watchers.values { w() } }
    func observe<V>(_ k: KeyPath<AVPlayerItem, V>, options: [KVO], changeHandler f: @escaping (AVPlayerItem, Int) -> Void) -> NSKeyValueObservation {
        let id = Int.random(in: 0..<Int.max)
        if k == \\AVPlayerItem.status { watchers[id] = { [unowned self] in f(self, 0) } }
        return NSKeyValueObservation { [weak self] in self?.watchers[id] = nil }
    }
    func add(_ o: AVPlayerItemVideoOutput) {}
    func remove(_ o: AVPlayerItemVideoOutput) {}
}
final class AVPlayer: @unchecked Sendable {
    enum TimeControlStatus { case paused, waitingToPlayAtSpecifiedRate, playing }
    var automaticallyWaitsToMinimizeStalling = true, allowsExternalPlayback = true, defaultRate: Float = 1
    var rate: Float = 0 { didSet { settle() } }
    var timeControlStatus = TimeControlStatus.paused { didSet { if oldValue != timeControlStatus { for w in watchers.values { w() } } } }
    var currentItem: AVPlayerItem?, at = 0.0, plays = 0
    var watchers: [Int: () -> Void] = [:], clock: ((CMTime) -> Void)?
    func observe<V>(_ k: KeyPath<AVPlayer, V>, options: [KVO], changeHandler f: @escaping (AVPlayer, Int) -> Void) -> NSKeyValueObservation {
        let id = Int.random(in: 0..<Int.max)
        watchers[id] = { [unowned self] in f(self, 0) }
        return NSKeyValueObservation { [weak self] in self?.watchers[id] = nil }
    }
    func addPeriodicTimeObserver(forInterval: CMTime, queue: DispatchQueue, using f: @escaping (CMTime) -> Void) -> Any { clock = f; return 0 }
    func replaceCurrentItem(with i: AVPlayerItem?) { currentItem = i; at = 0; plays = 0; settle() }
    func playImmediately(atRate r: Float) { plays += 1; rate = r }
    func play() { playImmediately(atRate: 1) }
    func pause() { rate = 0 }
    func seek(to t: CMTime) { at = t.seconds }
    func seek(to t: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime) { at = t.seconds }
    private func settle() { timeControlStatus = rate == 0 || currentItem == nil ? .paused : currentItem!.status == .readyToPlay ? .playing : .waitingToPlayAtSpecifiedRate }
    // 下面是测试里拨的
    func ready() { if currentItem?.status == .unknown { currentItem?.status = .readyToPlay }; settle() }
    func tick(_ s: Double) { at = s; clock?(CMTime(value: Int(s), timescale: 1)) }
    func systemPause() { rate = 0 }
    func finish() { tick(60); let i = currentItem; Task { @MainActor in await nap(3); self.rate = 0; NotificationCenter.default.post(.AVPlayerItemDidPlayToEndTime, i) } }
}
@MainActor protocol AVPlayerViewControllerDelegate: AnyObject {
    func playerViewControllerWillStartPictureInPicture(_ c: AVPlayerViewController)
    func playerViewController(_ c: AVPlayerViewController, failedToStartPictureInPictureWithError: any Error)
    func playerViewControllerDidStopPictureInPicture(_ c: AVPlayerViewController)
    func playerViewController(_ c: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: @escaping (Bool) -> Void)
}
@MainActor final class AVPlayerViewController {
    struct Nope: Error {}
    var player: AVPlayer?
    weak var delegate: (any AVPlayerViewControllerDelegate)?
    func startPiP(fails: Bool = false) {
        delegate?.playerViewControllerWillStartPictureInPicture(self)
        if fails { delegate?.playerViewController(self, failedToStartPictureInPictureWithError: Nope()) }
    }
    func closePiP() { player?.pause(); delegate?.playerViewControllerDidStopPictureInPicture(self) }
    func restorePiP(_ done: @escaping (Bool) -> Void) {
        delegate?.playerViewController(self, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { ok in
            done(ok)
            self.delegate?.playerViewControllerDidStopPictureInPicture(self)
        })
    }
}
/// 网络那一头：关上闸，地址就先不来
@MainActor enum Gate {
    static var shut = false
    static func close() { shut = true }
    static func open() { shut = false }
    static func pass() async { while shut { await nap(1) } }
}
@MainActor enum Nav { static var tab = "", pushed: [LiveWatchTarget] = [], onHome: (() -> Void)? }
enum Tab { case home }
@MainActor final class AppNav { static let shared = AppNav(); func go(_ t: Tab) { Nav.tab = "\\(t)"; Nav.onHome?() } }
@MainActor final class PlayerCoordinator {
    static let shared = PlayerCoordinator()
    var isOpen = false, sounding = false, pauses = 0
    /// 停影片时顺带把直播、短剧也停了（维护那一屏要的）
    func pauseForMaintenance() { pauses += 1; sounding = false; LivePlayback.shared.hush(); ShortPlayback.shared.hush() }
${still}
}
@MainActor final class Telemetry { static let shared = Telemetry(); func event(_ a: String, _ b: String) {} }
@MainActor final class NetworkAuto { struct P { var online = true }; static let shared = NetworkAuto(); var currentPath: P? = P() }
enum SecurityAPI { struct Failure: Error { var isNetwork = true } }
struct LiveChannel { let id: String, name: String }
${cut(live, 'struct LiveWatchTarget')}
@MainActor final class LiveStore {
    static let shared = LiveStore()
    func channel(_ id: String) -> LiveChannel? { LiveChannel(id: id, name: id) }
    func noteWatched(_ id: String) {}
    func playURLs(_ id: String) async -> Result<[URL], SecurityAPI.Failure> { await Gate.pass(); return .success([URL(string: "https://x/0")!, URL(string: "https://x/1")!]) }
}
@MainActor
${plain(cut(live, 'final class LivePlayback {').replace(captions, `    private func loadCaptions(_ item: AVPlayerItem, _ i: Int, _ mine: Int) {}
    private func clearCaptions() {}
`))}
@MainActor
${plain(cut(live, 'final class LivePiP: NSObject'))}
/// 看台页：出来、离开时做的那几件事是原样的
@MainActor final class Page {
    struct Target { let context = ["bbc", "cnn"] }
    final class Model { enum Ask { case liveWatch(LiveWatchTarget) }; var openRequest: Ask? }
    let page = UUID(), target = Target(), model = Model(), playback = LivePlayback.shared, store = LiveStore.shared
    var currentID: String, opened = false
    init(_ id: String) { currentID = id }
${cut(watch, '.onAppear {').replace('.onAppear {', 'func appear() {')}
${cut(watch, '.onDisappear {').replace('.onDisappear {', 'func disappear() {')}
${[cut(watch, 'private func comeBack()'), cut(watch, 'private func start(_ id')].join('\n').replace(/private /g, '')}
}
struct ShortDrama { let id: String, title: String }
enum Drama { static let a = ShortDrama(id: "a", title: "甲") }
struct ShortCue { let start: Double, end: Double, text: String }
enum ShortSubtitles { static func load(_ u: URL) async -> [ShortCue] { [] } }
enum ShortTranslate { static func detect(_ s: String) -> Locale.Language? { nil } }
${cut(shorts, 'struct ShortPlayInfo')}
@MainActor final class ShortsStore {
    static let shared = ShortsStore()
    var owner: String? = "u1", speed: Float = 1, subtitlesOn = true, fails = false, log: [String] = []
    func setSpeed(_ s: Float) { speed = s }
    func noteProgress(_ p: String, _ d: ShortDrama, episode: Int, position: Double, total: Int?, push: Bool) { log.append("\\(episode)@\\(Int(position))") }
    func play(_ p: String, _ d: String, _ n: Int) async -> Result<ShortPlayInfo, SecurityAPI.Failure> {
        await Gate.pass()
        if fails { return .failure(.init()) }
        return .success(ShortPlayInfo(n: n, urls: ["https://x/\\(n)-0", "https://x/\\(n)-1"], quality: nil, subs: [], prev: nil, next: n < 3 ? n + 1 : nil, total: 3))
    }
}
@MainActor
${plain(playback.replace(cut(playback, 'func translate(using session'), ''))}`]);

  // ── 看短剧的那一页：转屏 / 折起 / 展开后对齐，被盖住再回来，搜索返回 ────────
  const watchUI = cut(shortsUI, 'struct ShortWatchView: View {'), homeUI = cut(shortsUI, 'struct ShortsHomeView: View {');
  const changed = cut(watchUI, '.onChange(of: current) { old, n in');
  ok(/onScreen, let n = paging\.moved/.test(changed), '剪得到翻页那一下');
  swift.push([null, `
    var m = ShortPager()
    m.jump(to: 3)
    ok(!m.resized(to: 100) && !m.aligning && m.moved(to: 4, height: 100) == 4 && m.moved(to: nil, height: 100) == nil && m.episode == 4, "一页的高没变：翻到哪集就是哪集，写成 nil 也还记得")
    ok(m.moved(to: 9, height: 200) == nil, "高已经变了、还没轮到对齐：写进来的就不算（不靠谁先谁后）")
    ok(m.resized(to: 200) && m.aligning && m.moved(to: 9, height: 200) == nil && m.moved(to: 4, height: 200) == 4, "正在对齐：只认记住的那一集")
    ok(m.resized(to: 100) && m.moved(to: 9, height: 100) == nil, "对到一半又变回原来那么高：照样要对")
    m.aligned(100)
    ok(!m.aligning && m.moved(to: 5, height: 100) == 5 && !m.resized(to: 100), "对齐好了：又翻得动")
    let p = Page()
    p.size = CGSize(width: 426, height: 951)
    p.appear()
    ok(await until { p.current != nil }, "分集表来了")
    p.render()
    same(p.playback.opened, ["1+0"], "第一次进来：从第 1 集开，只开一次")
    await nap(5)
    p.swipe(to: 12)
    same(p.playback.opened.last, "12+0", "往上翻到第 12 集")
    p.playback.watched(12, 88)
    let n = p.playback.opened.count
    // iPhone Duo 展开、竖拿转横拿，再折起……一页的高变了，滚到的位置还停在原来的点数上
    for (h, nothing) in [(669.0, false), (951.0, true), (402.0, false), (678.0, true)] {
        p.resize(h, writesNothing: nothing)
        p.render()
        ok(p.playback.opened.count == n, "一页的高变成 \\(Int(h))：系统写进来的位置不算换集")
        ok(await until { p.top == 12 && p.current == 12 }, "变成 \\(Int(h))：第 12 集重新对齐 → \\(p.top)")
        ok(await p.settled(), "核对完了")
        p.touch()
        p.render()
        ok(p.current == 12 && p.playback.opened.count == n && p.playback.episode == 12, "手指碰一下：还是第 12 集，不换集、不从头放")
    }
    // 拖分屏：高度变个不停，来回变
    for h in [900.0, 860, 800, 860, 900, 951] { p.resize(h, writesNothing: false); p.render(); await nap(1) }
    ok(await p.settled() && p.top == 12 && p.current == 12, "变个不停：最后还是对齐在第 12 集")
    ok(p.playback.opened.count == n, "一次都没换集")
    // 还没排出来过的那几页，第一次不一定滚得准
    p.sloppy = 2
    p.resize(669, writesNothing: true)
    p.render()
    ok(await p.settled() && p.top == 12 && p.sloppy == 0 && p.playback.opened.count == n, "没滚准：看一眼再对一次 → \\(p.top)")
    // 还在核对，人已经上手翻了
    p.resize(951, writesNothing: false)
    p.render()
    ok(await until { p.top == 12 }, "先对齐了")
    p.swipe(to: 13)
    ok(p.playback.opened.last == "13+0" && p.playback.episode == 13, "人翻到哪集就是哪集")
    await nap(60)
    p.render()
    ok(p.top == 13 && p.playback.episode == 13 && p.playback.opened.count == n + 1, "不拉回去")
    // 转屏那一下正好放完：翻到下一集，不被拉回来
    p.playback.watched(13, 60)
    p.resize(669, writesNothing: false)
    p.current = 14
    p.render()
    p.playback.onEnded?(13)
    p.render()
    same(p.playback.opened.last, "14+0", "转屏那一下正好放完、滚动位置碰巧已经写成了下一集：照样放下一集")
    ok(await p.settled() && p.top == 14 && p.playback.episode == 14, "对齐到新的这一集 → \\(p.top)")
    // 转屏那一下点了选集：去点的那一集
    p.resize(951, writesNothing: true)
    p.current = 20
    p.render()
    p.go(20)
    ok(await p.settled() && p.playback.opened.last == "20+0" && p.top == 20, "转屏那一下选了第 20 集（滚动位置碰巧也是它）：去第 20 集 → \\(p.top)")
    p.resize(669, writesNothing: true)
    p.go(14)
    ok(await p.settled() && p.top == 14, "又选回第 14 集")
    // 被别的页盖住再回来：接着放离开时的那一集，从刚才的地方
    p.playback.watched(14, 45)
    p.disappear()
    ok(p.playback.episode == 0, "离开就停了")
    p.appear()
    ok(await until { p.playback.episode == 14 }, "回来：又放起来了（以前只剩封面）")
    p.render()
    same(p.playback.opened.last, "14+45", "从刚才那一秒接着放")
    // 盖着的时候转屏：不在看不见的地方开播，回来还是那一集
    p.playback.watched(14, 50)
    p.disappear()
    let c = p.playback.opened.count
    p.resize(951, writesNothing: false)
    p.render()
    await nap(40)
    p.render()
    ok(p.playback.opened.count == c && p.playback.episode == 0, "盖着的时候转屏：不开播")
    p.appear()
    ok(await until { p.playback.opened.count == c + 1 } && p.playback.opened.last == "14+50", "回来还是第 14 集 50 秒")
    ok(await p.settled() && p.top == 14 && p.playback.opened.count == c + 1, "也对齐在第 14 集 → \\(p.top)")
    // 影片还开着小窗时自己回到这一页：先停着，不抢它的声音；影片正在收起来就等它收完
    let film = PlayerCoordinator.shared
    p.disappear()
    film.isOpen = true
    p.appear()
    ok(await until { p.playback.opened.count == c + 2 } && p.playback.opened.last == "14+50停" && film.isOpen, "影片还开着小窗：回来停在那一集 50 秒")
    p.disappear()
    p.appear()
    await nap(20)
    film.isOpen = false
    ok(await until { p.playback.opened.count == c + 3 } && p.playback.opened.last == "14+50", "影片正在收起来：等它收完，接着放")
    p.disappear()
    film.isOpen = true
    p.appear()
    await nap(20)
    p.swipe(to: 15)
    same(p.playback.opened.last, "15+0", "等的时候自己翻了一集：马上放那一集")
    await nap(150)
    p.render()
    ok(p.playback.opened.count == c + 4 && p.playback.episode == 15 && p.top == 15, "等完了不拉回去")
    p.disappear()
    p.appear()
    await nap(20)
    p.disappear()
    await nap(150)
    ok(p.playback.opened.count == c + 4 && p.playback.episode == 0, "等的时候又走了：不开播")
    let v = Page()
    v.appear()
    ok(await until { v.playback.opened == ["1+0"] }, "影片开着小窗、人点开一部短剧：照放")
    film.isOpen = false
    // 从指定的一集进来的：回来放离开时的那一集，不是当初那一集
    let q = Page(episode: 3)
    q.playback.watched(9, 30)
    q.appear()
    ok(await until { q.playback.episode == 3 } && q.playback.opened == ["3+0"], "指定从第 3 集看")
    q.render()
    q.go(7)
    q.render()
    same(q.playback.opened.last, "7+0", "选集跳到第 7 集")
    q.playback.watched(7, 21)
    q.disappear()
    q.appear()
    ok(await until { q.playback.opened.last == "7+21" }, "回来是第 7 集 21 秒，不是第 3 集")
    // 接着上次看的
    let r = Page()
    r.playback.watched(9, 30)
    r.appear()
    ok(await until { r.playback.opened == ["9+30"] }, "接着上次看：第 9 集 30 秒")
    // 等分集表的时候离开了：不在看不见的地方开播，也不说没联网；回来照常
    let w = Page()
    w.store.shut = true
    w.appear()
    await nap(5)
    w.disappear()
    w.store.shut = false
    await nap(20)
    ok(w.playback.opened.isEmpty && w.loadError == nil && w.current == nil, "等的时候就走了：不开播")
    w.appear()
    ok(await until { w.playback.opened == ["1+0"] }, "回来照常打开")
    // 没连上，点重试
    let e = Page()
    e.store.fails = true
    e.appear()
    ok(await until { e.loadError != nil }, "没连上：说清楚")
    e.store.fails = false
    e.retry()
    ok(await until { e.playback.opened == ["1+0"] } && e.loadError == nil, "重试：放起来了")
  `, `${wait}
struct ShortDrama { let id: String }
struct ShortWatchTarget { let platform = "p", drama = ShortDrama(id: "a"); var episode: Int? }
struct ShortEpisodes { struct Ep { let n: Int, ok: Bool }; let episodes: [Ep] }
struct Failure: Error { var isNetwork = true }
struct Ref { var episode: Int, position: Double }
@MainActor final class Store {
    var saved: Ref?, shut = false, fails = false
    func progress(_ p: String, _ d: String) -> Ref? { saved }
    func episodes(_ p: String, _ d: String) async -> Result<ShortEpisodes, Failure> {
        while shut { if Task.isCancelled { return .failure(Failure()) }; await nap(1) }
        return fails ? .failure(Failure()) : .success(ShortEpisodes(episodes: (1...60).map { .init(n: $0, ok: true) }))
    }
}
@MainActor final class Playback {
    let store: Store
    init(_ s: Store) { store = s }
    var platform: String?, drama: ShortDrama?, episode = 0, onEnded: ((Int) -> Void)?, opened: [String] = []
    func open(platform: String, drama: ShortDrama, episode n: Int, resume: Double, quiet: Bool) {
        if self.platform == platform, episode == n { return }
        self.platform = platform; self.drama = drama; episode = n
        opened.append("\\(n)+\\(Int(resume))\\(quiet ? "停" : "")")
    }
    func stop() { platform = nil; drama = nil; episode = 0; onEnded = nil }
    func watched(_ n: Int, _ s: Double) { store.saved = Ref(episode: n, position: s) }
}
@MainActor final class PlayerCoordinator { static let shared = PlayerCoordinator(); var isOpen = false
${still} }
enum Haptics { static func selection() {} }
enum Smooth { case smooth(duration: Double) }
static func withAnimation(_ a: Smooth, _ f: () -> Void) { f() }
struct Transaction { var disablesAnimations = false }
static func withTransaction(_ t: Transaction, _ f: () -> Void) { f() }
enum Edge { case top }
/// 滚动条：位置记的是点数
@MainActor final class ScrollViewProxy { unowned let page: Page; init(_ p: Page) { page = p }
    func scrollTo(_ n: Int, anchor: Edge) {
        page.offset = (Double(n - 1) - (page.sloppy > 0 ? 0.4 : 0)) * page.size.height
        page.sloppy = max(0, page.sloppy - 1)
    } }
enum Phase { case idle, interacting }
final class Scrolled { var y: CGFloat = 0 }
${cut(shortsUI, 'struct ShortPager {')}
@MainActor final class Page {
    let target: ShortWatchTarget, store = Store(), playback: Playback, reduceMotion = false
    var drama: ShortDrama { target.drama }
    var meta: ShortEpisodes?, loadError: String?, current: Int?, paging = ShortPager(), onScreen = false, attempt = 0
    var resumeEpisode: Int?, resumePosition = 0.0, watchedUpTo = 0
    /// sloppy：接下来几次滚不准
    var size = CGSize(width: 1, height: 100), scrolled = Scrolled(), sloppy = 0
    var offset = 0.0 { didSet { scrolled.y = offset } }
    private var seen: Int?, laid: Double?, task: Task<Void, Never>?, aligner: Task<Void, Never>?
    init(episode: Int? = nil) { target = ShortWatchTarget(episode: episode); playback = Playback(store) }
    func showChrome() {}
    /// 屏上最上面那一页（没对齐是小数，算 0）
    var top: Int { let t = offset / size.height; return t == t.rounded() ? Int(t) + 1 : 0 }
    // 系统和手指做的事
    func appear() { onScreen = true; task = Task { await load() } }
    func disappear() { onScreen = false; task?.cancel(); aligner?.cancel(); laid = nil; playback.stop() }
    func retry() { loadError = nil; attempt += 1; task = Task { await load() } }
    func resize(_ h: Double, writesNothing: Bool) { size.height = h; current = writesNothing ? nil : Int((offset / h).rounded()) + 1 }
    func swipe(to n: Int) { phase(.interacting); offset = Double(n - 1) * size.height; current = n; render() }
    func touch() { phase(.interacting); let n = Int((offset / size.height).rounded()) + 1; offset = Double(n - 1) * size.height; current = n }
    /// 等它对齐完（.task 要下一轮才跑起来）
    func settled() async -> Bool { render(); await nap(5); return await until { render(); return !paging.aligning } }
    /// 界面重算一遍：变了的才叫（和 onChange 一样，中间来回变的不算）
    func render() {
        let h = Double(size.height)
        if current != seen { let old = seen; seen = current; changed(old, current) }
        if onScreen, meta != nil, laid != h { laid = h; aligner?.cancel(); aligner = Task { await align(ScrollViewProxy(self), h) } }
    }
${changed.replace('.onChange(of: current) { old, n in', 'func changed(_ old: Int?, _ n: Int?) {')}
${cut(watchUI, '.onScrollPhaseChange { _, phase in').replace('.onScrollPhaseChange { _, phase in', 'func phase(_ phase: Phase) {')}
${['private var episodes:', 'private var isCurrent:', 'private func nextEpisode(after', 'private func align(', 'private func turned(to n: Int', 'private func load() async', 'private func open(_ n: Int', 'private func go(_ n: Int)', 'private func advance(after n: Int)'].map(f => cut(watchUI, f).replace('private ', '')).join('\n').replace('[0, 100, 300, 400]', '[0, 8, 12, 12]').replace('in advance(', 'in self.advance(')}
}`]);

  // 搜索：点进一部再返回，.task 会重跑一遍
  swift.push([null, `
    let h = Home()
    h.submitted = "总裁"
    await h.runSearch()
    ok(h.found?.q == "总裁" && h.asked == ["总裁"], "搜一个词")
    h.searchFilter = "p2"
    h.found!.n += 5
    await h.runSearch()
    ok(h.asked.count == 1 && h.searchFilter == "p2" && h.found!.n == 6, "点进一部再返回：不重搜，选的平台、「继续搜」补来的都还在")
    h.submitted = "战神"
    await h.runSearch()
    ok(h.asked.count == 2 && h.found?.q == "战神" && h.searchFilter == nil, "换了词：重新搜")
    h.fails = true
    h.submitted = "重生"
    await h.runSearch()
    ok(h.searchError != nil && h.asked.count == 3, "没搜成：说清楚")
    h.fails = false
    await h.runSearch()
    ok(h.searchError == nil && h.asked.count == 4 && h.found?.q == "重生", "没搜成的，返回时再试一次")
    h.fails = true
    h.submitted = "闪婚"
    let leaving = Task { await h.runSearch() }
    leaving.cancel()
    await leaving.value
    ok(h.searchError == nil && h.asked.count == 5, "搜到一半点进了别的页：不说成搜不了")
    h.fails = false
    await h.runSearch()
    ok(h.asked.count == 6 && h.found?.q == "闪婚", "回来再搜一次")
    h.submitted = ""
    await h.runSearch()
    ok(h.found == nil && h.asked.count == 6, "清空了：结果收起来")
    h.submitted = "重生"
    await h.runSearch()
    ok(h.asked.count == 7 && h.found != nil, "清空以后再搜同一个词：照样搜")
  `, `struct Failure: Error { var isNetwork = true }
struct ShortSearchAll { struct One {}; var q: String, results: [One] = [], empty: [One] = [], failed: [One] = [], skipped: [One] = [], quota: One? = nil, n = 1 }
enum Ease { case easeOut(duration: Double) }
static func withAnimation(_ a: Ease, _ f: () -> Void) { f() }
@MainActor final class Home {
    struct Ref { let platform: String }
    var history = [Ref(platform: "p1")]
    var store: Home { self }
    var submitted = "", searched = "", found: ShortSearchAll?, searchFilter: String?, searchError: String?, asked: [String] = [], fails = false
    func searchAll(_ q: String, prefer: [String]) async -> Result<ShortSearchAll, Failure> { asked.append(q); return fails ? .failure(Failure()) : .success(ShortSearchAll(q: q)) }
${cut(homeUI, 'private func runSearch() async').replace('private ', '')}
}`]);

  // ── 接线（纯界面的，对着源码看）───────────────────────────────────
  ok(!/\.overwrite/.test(live + shorts + sync) && (live + shorts).match(/sync\.touch\(\)/g)?.length === 2, '直播、短剧的收藏不再整份盖上云端');
  ok(!/CloudData\./.test(live + shorts), '写云端的只有 SavedSync 一处');
  ok(/vc\.delegate = LivePlayback\.shared\.pip/.test(liveUI) && !/makeCoordinator|context\.coordinator/.test(liveUI), '看台页的系统播放器：delegate 是单例拿着的那个，不会跟着页面没了');
  ok(/playback\.pageShown\(page, context: target\.context\) \{ \[model\] t in model\.openRequest = \.liveWatch\(t\) \}\s*if opened \|\| playback\.pip\.restoring \{ comeBack\(\) \} else \{ start\(currentID, tapped: true\) \}\s*opened = true/.test(watch)
    && /\.onDisappear \{ playback\.pageHidden\(page\) \}/.test(watch) && !/playback\.stop\(\)/.test(watch), '看台页出来、离开都报到；离开停不停由 LivePlayback 定');
  ok(/if tapped \{ playback\.resume\(\) \}/.test(cut(watch, 'private func start(_ id')) && /start\(ids\[[^\n]*, tapped: true\)/.test(watch) && /Button \{ start\(ch\.id, tapped: true\) \}/.test(watch), '人点的才接着放，页面自己回来时不放');
  ok(/\.onDisappear \{\s*onScreen = false/.test(watchUI) && /\.onAppear \{\s*onScreen = true/.test(watchUI) && /\.task\(id: attempt\) \{ await load\(\) \}/.test(watchUI)
    && /\.task\(id: size\.height\) \{ await align\(proxy, size\.height\) \}/.test(watchUI) && /\} action: \{ _, y in\s*scrolled\.y = y/.test(watchUI) && /failure\(e\) \{\s*loadError = nil\s*attempt \+= 1/.test(watchUI), '看短剧的那一页：高度一变就重新对齐；重试跟着这一页走');
  ok(/previousEpisode\(before: paging\.episode\)/.test(watchUI) && !/Episode\((before|after): current\)|current: current|if let current/.test(watchUI), '上一集 / 下一集、选集表都认记住的那一集（滚动位置可能被系统写成 nil）');
  ok(/state == \.loading else \{\s*if reader\.rate != 0 \{ reader\.pause\(\) \}\s*return/.test(code('Cuven/Core/ShortScreenSubs.swift')), '停着的时候，认字幕的预读也停下');
  for (const [name, src] of [['直播', cut(live, 'final class LivePlayback {')], ['短剧', playback]])
    ok(/forName: \.cuvenPlayerPresented[^\n]*\n\s*MainActor\.assumeIsolated \{ self\?\.hush\(\) \}/.test(src) && /@MainActor\s+@Observable\s+final class (Live|Short)Playback/.test(live + shorts), name + '：影片播放器盖上来就让出声音');
};
