// 没有网时的主页和下载好的影片：
// 一 那一排什么时候出、什么时候收，有哪几张卡；二 图另存一份，同一张图的几个尺寸互相顶
// 三 简介、分集、图跟着下载来、跟着下载走，不重复问、按流量计费时少下；四 片库影片的字幕存哪一条
// 五 系统搜索：只补多了的、改了的，退出登录全部去掉；六 翻库、搜索时看到过的自己服务器上的电影也在里面
// OfflineKit、SpotlightIndex 原样剪出来跑，AppModel、网络、系统搜索换成假的
export default ({ read, code, cut, ok, swift }) => {
  const kit = code('Cuven/Core/OfflineKit.swift'), pc = code('Cuven/Core/Precache.swift'), art = code('Cuven/Core/OfflineArt.swift'), spot = code('Cuven/Core/SpotlightIndex.swift');
  const home = code('Cuven/UI/HomeView.swift'), row = code('Cuven/UI/OfflineRow.swift');
  ok(/OfflineRow\(gate: offline, metrics: m\)[^\n]*\n\s*shelfContent\(m/.test(home), '「已下载」在最上面，片库没载入成也在');
  ok(/if gate\.open \{/.test(row) && !/NetworkAuto/.test(cut(row, 'struct OfflineRow<')), '有网时这一排什么都不算');
  {
    const shelf = code('Cuven/UI/ShelfView.swift'), account = code('Cuven/UI/AccountView.swift'), menu = code('Cuven/UI/Motion.swift');
    ok(/route: \.shelf\(\.downloads\)/.test(row) && /Route\.shelf\(\.downloads\)/.test(account), '「已下载」那一页：「我的 › 观看」里进，断网时主页那一排的标题也进');
    ok(/case \.downloads:\s*return model\.entries\(offline: picks \?\? DownloadsWatch\.now\)/.test(shelf) && /servers\.map\(\\\.id\)\), partial: true\)/.test(shelf), '那一页连没下完的也列；下载进度不带着整页重算');
    ok((menu.match(/^ {8}DropDownloadButton\(entry: /gm) || []).length === 2 && /environment\(\\\.droppingDownload, isDownloads \? \$dropping : nil\)/.test(shelf) && /confirmationDialog/.test(cut(shelf, 'struct DropDownloadQuestion')), '长按删除下载：只在那一页有，先问一句');
  }
  ok(/OfflineKit\.shared\.changed\(\)/.test(cut(pc, 'private func save() {')), '下载的名单一变就去看要不要补、要不要删');
  const app = code('Cuven/App/CuvenApp.swift');
  ok(/onContinueUserActivity\(CSSearchableItemActionType\)[\s\S]{0,220}AppNav\.shared\.notice = u/.test(app), '系统搜索里点了一部：走点通知那条路');
  ok(/case \.resume:[\s\S]{0,200}!showsLogin, !MaintenanceLock\.shared\.isUp, !WatchParty\.shared\.inRoom/.test(app), '「继续观看」：没登录、整屏锁着、正在一起看的不动');
  const player = code('Cuven/Core/Player.swift');
  ok(/!MaintenanceLock\.shared\.isUp/.test(cut(player, 'var isSummonable: Bool')) && /guard isSummonable/.test(cut(player, 'func summoned(')) && /!MaintenanceLock\.shared\.isUp/.test(cut(player, 'private func carry(')) && (player.match(/func obey\([^\n]*\{\n[^\n]*guard let path = beganPath[^\n]*\n\s*carry\(o, path\)/g) || []).length === 2, '整屏锁着：别的设备点名、遥控都不听');
  ok(!/ExternalServerSheet\(mode: \.signIn/.test(code('Cuven/UI/ServerViews.swift')), '服务器页上的「登录信息」：Plex 去它自己的登录，不是填地址的那张');
  ok(!/case "resume"|\.resume/.test(cut(code('Cuven/Core/DeepLink.swift'), 'static func parse(')), '别处来的链接不能替人开播');

  const files = cut(pc, 'enum PrecacheFiles {').replace(cut(pc, 'static let root: URL = {'), 'static let root = Box.root').replace('Box.root()', 'Box.root');
  const card = cut(kit, 'struct OfflineCard').replace(cut(kit, 'static let root: URL = {'), 'static var root: URL { Box.root }').replace(/Box\.root \}\(\)/, 'Box.root }');
  const engine = cut(kit, 'final class OfflineKit {').replace('static let shared = OfflineKit()', 'static var shared = OfflineKit()').replace(cut(kit, 'private static let dir: URL = {'), 'static var dir: URL { let d = Box.root.appendingPathComponent("cards"); try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d }').replace('return d }()', 'return d }')
    .replace(/\bprivate(\(set\))? /g, '').replace(/Task\.sleep\(for: \.seconds\(s\)\)/, 'Task.sleep(nanoseconds: 1_000_000)').replace(/Self\.queue\.async/g, 'Self.queue.sync');
  const index = cut(spot, 'final class SpotlightIndex {').replace('static let shared = SpotlightIndex()', 'static var shared = SpotlightIndex()').replace(cut(spot, 'nonisolated private static let file: URL = {'), 'nonisolated static var file: URL { Box.root.appendingPathComponent("spotlight.json") }').replace('"spotlight.json") }()', '"spotlight.json") }')
    .replace(/\bprivate(\(set\))? /g, '').replace('Task.sleep(for: .seconds(s))', 'Task.sleep(nanoseconds: UInt64(s * 1e6))').replace('Task.sleep(for: .milliseconds(200))', 'Task.sleep(nanoseconds: 100_000)').replace('SpotlightDoor? = .system', 'SpotlightDoor?');

  swift.push([null, `
    // ── 一、出、收 ──
    var d = OfflineDoor(at: 0)
    same(d.settle(at: 0), nil, "还不知道有没有网：不动")
    d.network(offline: false, at: 0)
    ok(d.settle(at: 0) == nil && !d.open, "有网：没有这一排")
    d.network(offline: true, at: 10)
    same(d.settle(at: 10.2).map { ($0 * 10).rounded() }, 8, "刚断：再等一会儿")
    d.network(offline: false, at: 10.5)
    ok(d.settle(at: 10.6) == nil && !d.open, "一下子又回来了：不闪")
    d.network(offline: true, at: 20)
    d.page(busy: true, past: false)
    ok(d.settle(at: 30) == nil && !d.open, "手还在页上：先不动")
    d.page(busy: false, past: true)
    ok(d.settle(at: 30) == nil && !d.open, "已经翻到下面去了：不在头顶上塞一排")
    d.page(busy: false, past: false)
    ok(d.settle(at: 30) == nil && d.open, "停下来、回到上面：出来")
    d.network(offline: false, at: 40)
    ok(d.settle(at: 41) == 2 && d.open, "网回来：稳三秒再收")
    d.page(busy: true, past: false)
    ok(d.settle(at: 44) == nil && d.open, "正要点它：不收")
    d.page(busy: false, past: false)
    ok(d.settle(at: 44) == nil && !d.open, "手松开：收")
    var cold = OfflineDoor(at: 5)
    cold.network(offline: false, at: 5)
    cold.network(offline: true, at: 5.3)
    ok(cold.settle(at: 5.3) == nil && cold.open, "打开 App 时就没有网：马上出")

    func item(_ path: String, _ phase: Precache.Phase = .done, full: Bool? = true, now: String? = nil, series: String? = nil, ep: Int? = nil, at: Double = 1) -> Precache.Item {
        var i = Precache.Item(id: PrecacheFiles.id(for: path), path: path, name: path, size: 9, target: 9, start: 0, cursor: 0, phase: phase, created: at, used: at)
        (i.full, i.now, i.series, i.episode) = (full, now, series, ep)
        return i
    }
    let s1 = "ext:aaaa0001/tv/7/1", s2 = "ext:aaaa0001/tv/7/2"
    let all = [item("/a.mkv", at: 5), item("/b.mkv", .downloading, at: 9), item("/half.mkv", full: nil, at: 9), item("/old.mkv", now: "/new.mkv", at: 6),
               item("ext:aaaa0001/11", series: s1, ep: 1, at: 3), item("ext:aaaa0001/12", series: s1, ep: 2, at: 8), item("ext:aaaa0001/21", .queued, series: s2, ep: 1, at: 9),
               item("ext:bbbb0002/9", at: 9)]
    let picks = OfflinePick.all(all, servers: ["aaaa0001"])
    same(picks.map(\\.path), [s1, "/new.mkv", "/a.mkv"], "一季一张、新下的在前；没下齐的、预先缓存的、名单里没有的那台服务器上的不列；换过文件的打开现在那一页")
    same(picks.map(\\.isSeason), [true, false, false], "哪几张是剧")
    same(OfflinePick.all(all, servers: []).map(\\.path), ["/new.mkv", "/a.mkv"], "服务器移除了、换了账户：它的不列")
    same(OfflinePick.all(all, servers: ["aaaa0001"], partial: true).map(\\.path), [s2, "/b.mkv", s1, "/new.mkv", "/a.mkv"], "「我的 › 已下载」：正在下的也列；预先缓存的、名单里没有的那台服务器上的还是不列")

    // ── 二、图 ──
    Box.fresh()
    func u(_ s: String) -> URL { URL(string: s)! }
    let small = u("https://image.tmdb.org/t/p/w342/p1.jpg"), big = u("https://image.tmdb.org/t/p/w1280/p1.jpg"), other = u("https://image.tmdb.org/t/p/w342/p2.jpg")
    same([OfflineArt.has(small), OfflineArt.keep(Data([1, 2]), for: small), OfflineArt.has(big)], [false, true, true], "同一张图有一个尺寸就算有了")
    same([OfflineArt.data(small), OfflineArt.data(big), OfflineArt.near(big), OfflineArt.near(other)], [Data([1, 2]), nil, Data([1, 2]), nil], "尺寸不一样的只在取不到时顶上：有网照样取大的")
    OfflineArt.keep(Data([1, 2, 3]), for: big)
    same(OfflineArt.near(u("https://image.tmdb.org/t/p/w500/p1.jpg"))?.count, 3, "顶上的用最大的那份")
    let home = u("http://192.168.1.9:8096/emby/Items/42/Images/Primary?tag=abc&maxWidth=780&quality=90"), away = u("https://e.example/Items/42/Images/Primary?tag=abc&maxWidth=300")
    OfflineArt.keep(Data([7]), for: home)
    same([OfflineArt.near(away), OfflineArt.near(u("https://e.example/Items/42/Images/Primary?tag=zzz")), OfflineArt.near(u("https://e.example/Items/42/Images/Backdrop?tag=abc"))], [Data([7]), nil, nil], "换了线路还是那一张；换了图、别的图不是")
    ok(OfflineArt.family(u("https://is1-ssl.mzstatic.com/image/thumb/x/600x900bb.jpg")) == OfflineArt.family(u("https://is1-ssl.mzstatic.com/image/thumb/x/1290x2796.jpg")), "Apple 的也不看末尾的尺寸")
    ok(!OfflineArt.keep(Data(), for: other) && !OfflineArt.keep(Data(count: OfflineArt.largest + 1), for: other) && !OfflineArt.has(other), "空的、太大的不存")
    OfflineArt.move(to: Box.art)
    same(OfflineArt.near(small)?.count, 3, "重开 App：还在")
    OfflineArt.sweep(keeping: [other.absoluteString, away.absoluteString])
    same([OfflineArt.has(small), OfflineArt.has(home)], [false, true], "没人要的删掉；另一条线路写法的不误删")

    // ── 三、跟着下载来、跟着下载走 ──
    let store = AppModel()
    func settle() async { for _ in 0..<400 { try? await Task.sleep(nanoseconds: 1_000_000); if OfflineKit.shared.job == nil { return } } }
    func start(_ items: [Precache.Item]) {
        Precache.shared.items = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        OfflineKit.shared = OfflineKit()
        OfflineKit.shared.attach(store)
    }
    Box.fresh()
    store.films = ["/a.mkv": Meta(id: 1, title: "甲", poster: "/pa.jpg", backdrop: "/ba.jpg", logo: "/la.png")]
    store.stills = [1: "/e1.jpg", 2: "/e2.jpg", 3: "/e3.jpg"]
    start([])
    await settle()
    Net.asked = []
    var a = item("/a.mkv", .queued)
    Precache.shared.items[a.id] = a
    OfflineKit.shared.changed()
    await settle()
    ok(OfflineKit.shared.cards[a.id]?.film?.path == "/a.mkv" && OfflineKit.shared.full("/a.mkv")?.runtime == 99, "一开始下就记下片名、全量资料")
    same(Set(Net.asked.map { URL(string: $0)!.lastPathComponent }), ["pa.jpg", "ba.jpg", "la.png"], "海报、剧照、字标都取了")
    let n = Net.asked.count, f = store.asks
    a.bytes = 5; a.phase = .downloading
    Precache.shared.items[a.id] = a
    OfflineKit.shared.changed()
    a.phase = .done
    Precache.shared.items[a.id] = a
    OfflineKit.shared.changed()
    await settle()
    same([Net.asked.count, store.asks], [n, f], "边下边叫、下完了：不重复问")
    // 重开 App、清过缓存：从旁边那一份来
    start([a])
    same([OfflineKit.shared.films.map(\\.path), [OfflineKit.shared.full("/a.mkv")?.title ?? ""]], [["/a.mkv"], ["甲"]], "重开 App：片名、资料还在")
    // 一季：只记下载了的那几集
    let e1 = item("ext:aaaa0001/11", series: s1, ep: 1), e2 = item("ext:aaaa0001/12", .queued, series: s1, ep: 2)
    Net.asked = []; store.asks = 0
    for e in [e1, e2] { Precache.shared.items[e.id] = e }
    OfflineKit.shared.changed()
    await settle()
    same(OfflineKit.shared.episodes(s1).keys.sorted(), [1, 2], "整季一起按的：下载了的几集都有简介")
    same(store.asks, 1, "整季只问一次")
    ok(Net.asked.contains { $0.contains("e2.jpg") } && !Net.asked.contains { $0.contains("e3.jpg") }, "没下载的那几集不取图")
    same(ExternalStore.shared.marked, ["ext:aaaa0001/11"], "下齐了的那一集：片头片尾也记下")
    // 删一集、删整部
    Precache.shared.items[e2.id] = nil
    OfflineKit.shared.changed()
    await settle()
    ok(OfflineKit.shared.episodes(s1).keys.sorted() == [1] , "删了一集：它的不留")
    Precache.shared.items = [e1.id: e1]
    OfflineKit.shared.changed()
    await settle()
    ok(OfflineKit.shared.cards[a.id] == nil && !OfflineArt.has(u("https://image.tmdb.org/t/p/w500/pa.jpg")) && OfflineArt.has(u("https://image.tmdb.org/t/p/w780/e1.jpg")), "删了那一部：它的图跟着删，别人的不动")
    same((try? FileManager.default.contentsOfDirectory(atPath: OfflineKit.dir.path))?.count, 1, "文件也删了")
    // 一部下载都没有了、上次没来得及收拾的：打开时清掉
    start([])
    ok((try? FileManager.default.contentsOfDirectory(atPath: OfflineKit.dir.path))?.isEmpty == true && !OfflineArt.has(u("https://image.tmdb.org/t/p/w780/e1.jpg")), "下载全没了：剩下的打开时收拾干净")
    // 按流量计费：几百 KB 为止；低数据模式不下；看过的（缓存里有的）照抄
    for (path, expect) in [(NetworkPath(online: true, kind: .cellular, expensive: true, constrained: false), 3), (NetworkPath(online: true, kind: .wifi, expensive: false, constrained: true), 0)] {
        Box.fresh(); Net.asked = []; Net.subs = []; Net.bytes = 150 << 10; Net.path = path
        ImagePipeline.shared.local = [u("https://image.tmdb.org/t/p/w500/p7.jpg"): Data([1])]
        store.films = Dictionary(uniqueKeysWithValues: (1...9).map { (i: Int) in ("/m\\(i).mkv", Meta(id: i, title: "\\(i)", poster: "/p\\(i).jpg")) })
        start((1...9).map { item("/m\\($0).mkv") })
        await settle()
        same(Net.asked.count, expect, path.constrained ? "低数据模式：一张不下" : "按流量计费：下到几百 KB 为止")
        ok(OfflineArt.has(u("https://image.tmdb.org/t/p/w500/p7.jpg")) && OfflineKit.shared.cards.count == 9, "看过的那张照样抄过来，片名简介都有")
        same(Net.subs, Array(repeating: 9, count: 9), "字幕最后才存：不让别的几部等着")
    }
    // 片库的一季：字幕存在各集自己那里（按那一集的编号），一季算一部
    let ours = "/ram/剧.S01", o1 = item(ours + "/E1.mkv", series: ours, ep: 1), o2 = item(ours + "/E2.mkv", series: ours, ep: 2), o3 = item(ours + "/E3.mkv", .downloading, series: ours, ep: 3)
    Net.path = NetworkPath(online: true, kind: .wifi, expensive: false, constrained: false); Net.kept = []
    start([o1, o2, o3])
    await settle()
    let card9 = "s" + PrecacheFiles.id(for: ours)
    same(Net.kept, [o1.id + " " + card9, o2.id + " " + card9], "片库的分集：下齐了的每一集各存各的字幕")

    // 没有网：不去问，已经有的不动
    start((1...9).map { item("/m\\($0).mkv") })
    await settle()
    Net.path = NetworkPath(online: false, kind: .other, expensive: false, constrained: false)
    Net.asked = []; store.asks = 0
    Precache.shared.items["x"] = item("/m99.mkv")
    OfflineKit.shared.changed()
    await settle()
    ok(Net.asked.isEmpty && store.asks == 0 && OfflineKit.shared.cards.count == 9, "没有网：不去问")
    Net.path = NetworkPath(online: true, kind: .wifi, expensive: false, constrained: false)

    // ── 四、字幕存哪一条 ──
    func line(_ uri: String, _ lang: String, _ more: String = "DEFAULT=NO") -> String { "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\\"sub\\",LANGUAGE=\\"\\(lang)\\",NAME=\\"x\\",\\(more),URI=\\"\\(uri)\\"" }
    let master = ["#EXTM3U", "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\\"aud\\",LANGUAGE=\\"en\\",DEFAULT=YES,URI=\\"h/a.m3u8\\"", line("h/s0.m3u8", "en"), line("h/s1.m3u8", "zh-Hans", "DEFAULT=YES,FORCED=NO"), line("h/s2.m3u8", "zh-Hans", "DEFAULT=NO,FORCED=YES")].joined(separator: "\\n")
    same([OfflineSubs.pick(master, want: .auto), OfflineSubs.pick(master, want: .english), OfflineSubs.pick(master, want: .traditional), OfflineSubs.pick(master, want: .off), OfflineSubs.pick("#EXTM3U", want: .auto)],
         ["h/s1.m3u8", "h/s0.m3u8", "h/s1.m3u8", nil, nil], "首选字幕对得上的，不然默认的；关着字幕的不存")
    // 首选「双语」：本机并成的、片子自带的、在线找来的都算；没有就是平常的中文那条，不能变成没有字幕
    func named(_ uri: String, _ lang: String, _ name: String) -> String { line(uri, lang).replacingOccurrences(of: "NAME=\\"x\\"", with: "NAME=\\"\\(name)\\"") }
    func both(_ l: String...) -> String? { OfflineSubs.pick(l.joined(separator: "\\n"), want: .bilingual) }
    let en = named("en", "en", "English"), hant = named("hant", "zh-Hant", "繁体中文"), hans = named("hans", "zh-Hans", "简体中文")
    same([both(en, hans, named("d0", "mul", "简体中文 + English")), both(hans, named("o1", "zh-Hans", "简英双语-(智能)")), both(en, hant, hans), both(en, hant), both(en, line("def", "ja", "DEFAULT=YES"))],
         ["d0", "o1", "hans", "hant", "def"], "首选双语，没有时是中文那条")
    same([TrackPrefs.Subtitle.simplified, .traditional, .english].map { $0.rank("mul", name: "简体中文 + English") }, [nil, nil, nil], "别的首选项不会挑到并成的那条")

    var quick = OfflinePace(), slow = OfflinePace()
    ok(!(0..<40).contains { _ in quick.isSlow(after: 0.4) }, "字幕来得快：一直存下去")
    same((0..<4).map { _ in slow.isSlow(after: 5) }, [false, false, false, true], "一段要好几秒的：不让服务器把整部片再读一遍")

    // ── 五、系统搜索 ──
    Box.fresh()
    var lib = [SpotlightEntry(id: "cuven://movie/1?p=a", isMovie: true, title: "盗梦空间", names: ["Inception"], year: 2010, text: "甲", art: ["/pa.jpg"]),
               SpotlightEntry(id: "cuven://series/0?p=b", isMovie: false, title: "琅琊榜", year: 2015)]
    let sys = FakeSystem(), mark = Counter()
    let i = SpotlightIndex.shared
    i.door = SpotlightDoor(put: { await sys.put($0) }, drop: { await sys.drop($0) }, wipe: { await sys.wipe() }, count: { await sys.count() }, hold: { mark.holding += 1; return { mark.holding -= 1 } }, listen: { mark.listens += 1 },
                           picture: { mark.has.contains($0.absoluteString) ? Data([1]) : nil })
    var version = 0, ready = false
    func done() async { for _ in 0..<60 { try? await Task.sleep(nanoseconds: 2_000_000) }; await i.job?.value }
    typealias Now = (key: String, list: @MainActor () -> [SpotlightEntry])
    i.attach(user: "u1") { () -> Now? in ready ? Now(key: "\\(version)", list: { lib }) : nil }
    try? await Task.sleep(nanoseconds: 40_000_000)
    same(await sys.log, [], "片库还没读齐：不动")
    ready = true
    await done()
    same(await sys.log, ["wipe", "put 2"], "不用谁再来叫：片库一到就清干净、全交上去")
    ok(mark.holding == 0 && mark.listens == 1, "做的时候多要一会儿后台时间，做完就还；听着系统要不要重来")
    i.changed(after: 1)
    await done()
    same(await sys.log.count, 2, "没变：什么都不做")
    version += 1
    lib[0].text = "乙"
    lib[1] = SpotlightEntry(id: "cuven://movie/3?p=c", isMovie: true, title: "Heat", year: 1995)
    i.changed(after: 1)
    await done()
    same(await sys.log.suffix(2), ["drop 1", "put 2"], "改了的、多了的补上，没有了的去掉")
    same(await Set(sys.have.keys), ["cuven://movie/1?p=a", "cuven://movie/3?p=c"], "系统里就是现在这些")
    version += 1
    mark.has = ["https://image.tmdb.org/t/p/w500/pa.jpg"]
    i.changed(after: 1)
    await done()
    same([await sys.log.last, "\\(await sys.have["cuven://movie/1?p=a"] == true)"], ["put 1", "true"], "海报后来有了：补上那一部")
    // 重开 App：记着的还在，不重交
    SpotlightIndex.shared = SpotlightIndex()
    let j = SpotlightIndex.shared
    j.door = i.door
    j.attach(user: "u1") { () -> Now? in Now(key: "9", list: { lib }) }
    j.changed(after: 1)
    for _ in 0..<60 { try? await Task.sleep(nanoseconds: 2_000_000) }
    await j.job?.value
    same(await sys.log.last, "put 1", "重开 App：没变的不重交")
    // 恢复备份、系统重建了索引：记着交过，系统那边却没有了
    await sys.forget(); SpotlightIndex.shared = SpotlightIndex()
    let k = SpotlightIndex.shared; k.door = i.door
    k.attach(user: "u1") { () -> Now? in Now(key: "9", list: { lib }) }
    for _ in 0..<60 { try? await Task.sleep(nanoseconds: 2_000_000) }; await k.job?.value
    same([await sys.log.last, "\\(await sys.have.count)"], ["put 2", "2"], "打开时问系统一声还有几部：没有了的从头交")
    k.forgotten(["cuven://movie/3?p=c"]); for _ in 0..<60 { try? await Task.sleep(nanoseconds: 2_000_000) }; await k.job?.value; same(await sys.log.last, "put 1", "系统说这一部要重来：只交这一部")
    k.forgotten(nil); for _ in 0..<60 { try? await Task.sleep(nanoseconds: 2_000_000) }; await k.job?.value; same(await sys.log.last, "put 2", "说全部要重来：全部")
    // 打开几秒就走：排着的马上做
    let more = lib + [SpotlightEntry(id: "cuven://movie/5?p=e", isMovie: true, title: "Alien", year: 1979)]
    k.attach(user: "u1") { () -> Now? in Now(key: "10", list: { more }) }; k.changed(after: 1e6); k.leaving(); await k.job?.value; same(await sys.have.count, 3, "退到后台：不等，马上放进去")
    // 一批里有一部系统不收：别的照样放进去；一部都不收：过一会儿再来，不记成放过了
    let bad = (0..<30).map { SpotlightEntry(id: "x\\($0)", isMovie: true, title: $0 == 12 ? "坏的" : "好的\\($0)") }
    k.attach(user: "u1") { () -> Now? in Now(key: "11", list: { bad }) }; k.leaving(); await k.job?.value; same(await sys.have.keys.filter { $0.hasPrefix("x") }.count, 20, "三十部里一部不收：那一小份以外的都放进去了")
    await sys.shut(true); let good = bad.filter { $0.title != "坏的" } + lib; k.attach(user: "u1") { () -> Now? in Now(key: "12", list: { good }) }; k.leaving(); await k.job?.value; ok(k.done.isEmpty, "一部都不收：没算做完")
    await sys.shut(false); for _ in 0..<90 { try? await Task.sleep(nanoseconds: 2_000_000) }; await k.job?.value; same([k.done, "\\(await sys.have.count)"], ["12", "31"], "过一会儿自己再来，这回全了")
    // 换了人
    j.attach(user: "u2") { () -> Now? in Now(key: "1", list: { [SpotlightEntry(id: "z", isMovie: true, title: "别人的")] }) }
    await j.job?.value
    same(await sys.have.count, 0, "换了人：上一位的马上去掉，不等新的那位片库读齐")
    j.changed(after: 1)
    for _ in 0..<60 { try? await Task.sleep(nanoseconds: 2_000_000) }
    await j.job?.value
    same(await sys.have.keys.sorted(), ["z"], "换了人：上一位的全部去掉")
    // 正交着就退出登录：全部去掉，不会又交回来
    await sys.slow()
    j.attach(user: "u2") { () -> Now? in Now(key: "2", list: { (0..<500).map { SpotlightEntry(id: "n\\($0)", isMovie: true, title: "\\($0)") } }) }
    j.changed(after: 1)
    try? await Task.sleep(nanoseconds: 30_000_000)
    j.signedOut()
    await j.job?.value
    try? await Task.sleep(nanoseconds: 20_000_000)
    same(await sys.have.count, 0, "退出登录：一部不留")
    ok(!FileManager.default.fileExists(atPath: SpotlightIndex.file.path), "记着的也删了")
    let count = await sys.log.count
    SpotlightIndex.shared = SpotlightIndex()
    SpotlightIndex.shared.door = i.door
    SpotlightIndex.shared.attach(user: nil) { nil }
    await SpotlightIndex.shared.job?.value
    same(await sys.log.count, count, "没登录时打开 App：没交过的不用去")
    let many = (0..<3).map { SpotlightEntry(id: "\\($0)", isMovie: true, title: "\\($0)", art: ["/x.jpg"]) }
    var note = SpotlightNote(owner: "u"), looked = 0
    for e in many { note.rows[e.id] = .init(mark: e.mark, pictured: false) }
    var can = 2
    _ = note.fresh(many, left: &can) { _ in looked += 1; return nil }
    same([looked, can], [6, 0], "找海报一次只看几部")
  `, `
@MainActor enum Net {
    nonisolated(unsafe) static var path = NetworkPath(online: true, kind: .wifi, expensive: false, constrained: false)
    nonisolated(unsafe) static var asked: [String] = [], bytes = 10, subs: [Int] = [], kept: [String] = []
}
enum Box {
    nonisolated(unsafe) static var root = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-kit-\\(getpid())", isDirectory: true)
    static var art: URL { root.appendingPathComponent("art") }
    static func fresh() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: art, withIntermediateDirectories: true)
        OfflineArt.move(to: art)
    }
}
final class Counter: @unchecked Sendable { var has = Set<String>(), holding = 0, listens = 0 }
actor FakeSystem {
    var log: [String] = [], have: [String: Bool] = [:], pause: UInt64 = 0, isShut = false
    func slow() { pause = 5_000_000 }
    func shut(_ on: Bool) { isShut = on }
    func forget() { have = [:] }
    func count() -> Int? { have.count }
    func put(_ l: [(entry: SpotlightEntry, poster: Data?)]) async -> String? {
        if pause > 0 { try? await Task.sleep(nanoseconds: pause) }
        if isShut || l.contains(where: { $0.entry.title == "坏的" }) { return "CSIndexErrorDomain -1" }
        for x in l { have[x.entry.id] = x.poster != nil }
        log.append("put \\(l.count)"); return nil
    }
    func drop(_ l: [String]) -> Bool { for i in l { have[i] = nil }; log.append("drop \\(l.count)"); return true }
    func wipe() -> Bool { have = [:]; log.append("wipe"); return true }
}
struct NetworkPath { enum Kind { case wifi, wired, cellular, other }; var online: Bool, kind: Kind, expensive: Bool, constrained: Bool; var metered: Bool { expensive || kind == .cellular } }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var currentPath: NetworkPath? { Net.path } }
enum DemoData { static let enabled = false }
enum Perf { static func log(_ s: String) {} }
enum ContentLanguage { static var current: String? { nil } }
struct Video: Codable, Equatable { var name: String, path: String, size: Int64?; var addedKey: String { path }; var isExternal: Bool { ExternalPath.isExternal(path) } }
struct Series: Codable, Equatable { var path: String; var tmdbId: Int? = nil; var isExternal: Bool { ExternalPath.isExternal(path) } }
struct CastMember: Codable, Equatable {}
struct Meta: Codable, Equatable { var id: Int?, title: String?, lang: String?, poster: String?, posterClean: String?, backdrop: String?, logo: String?, runtime: Int?, stills: [Int]?, cast: [CastMember]? }
struct SeasonEpisode: Codable, Equatable { var ep: Int?, name: String?, still: String? }
struct AtvArt: Codable, Equatable {}
struct ExternalTitle: Codable, Equatable {}
enum ExternalPath {
    static func isExternal(_ p: String) -> Bool { p.hasPrefix("ext:") }
    static func server(of p: String) -> String? { isExternal(p) ? p.dropFirst(4).split(separator: "/").first.map(String.init) : nil }
}
@MainActor final class ExternalStore {
    static let shared = ExternalStore()
    static var owner: String { "u" }
    var marked: [String] = []
    func entry(of p: String) -> (title: ExternalTitle, fact: Meta?)? { (ExternalTitle(), nil) }
    func keepMarks(_ p: String) async { marked.append(p) }
}
enum ExternalImageTrust { static func http(for u: URL) -> Int? { nil } }
final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()
    var local: [URL: Data] = [:]
    func saved(_ u: URL) -> Data? { local[u] }
    @MainActor func data(_ u: URL) async -> Data? { Net.asked.append(u.absoluteString); return Data(count: Net.bytes) }
}
@MainActor final class AppModel {
    var films: [String: Meta] = [:], stills: [Int: String] = [:], asks = 0, seriesMetas: [String: Meta] = [:]
    func video(path: String) -> Video? { films[path] == nil ? nil : Video(name: path, path: path, size: 9) }
    func meta(_ v: Video) -> Meta? { films[v.path] }
    func fullMeta(for v: Video) async -> Meta? { asks += 1; var m = films[v.path]; m?.runtime = 99; return m }
    func appleArt(_ v: Video) -> AtvArt? { nil }
    func posterArt(_ v: Video, width: Double) -> (url: URL?, logo: URL?, bare: Bool) { (TMDBImage.url(films[v.path]?.poster, "w500"), nil, false) }
    func backgroundArtString(_ v: Video) -> String? { films[v.path]?.backdrop }
    func logoArtString(_ v: Video) -> String? { films[v.path]?.logo }
    func tallArtString(_ v: Video) -> String? { nil }
    func season(path: String) -> Series? { Series(path: path) }
    func ensureSeriesMeta(_ s: Series) async {}
    func seriesPosterArt(_ s: Series, width: Double) -> (url: URL?, logo: URL?, bare: Bool) { (nil, nil, false) }
    func episodeInfo(_ p: String, tmdb: Int?) async -> [Int: SeasonEpisode] { asks += 1; return stills.mapValues { SeasonEpisode(ep: 1, name: "集", still: $0) } }
}
@MainActor final class Precache {
    static let shared = Precache()
    var items: [String: Item] = [:]
    nonisolated static let readyFraction = 0.25
${cut(pc, 'enum Phase: String, Codable {')}
${cut(pc, 'struct Item: Codable, Equatable, Identifiable {')}
    func item(path: String) -> Item? { items.values.first { $0.path == path } }
}
enum TrackPrefs {
${cut(code('Cuven/Core/TrackPrefs.swift'), 'enum Subtitle: String')}
}
enum ExternalDuet { static let tag = "mul" }
enum ExternalTongue {
${cut(code('Cuven/External/ExternalText.swift'), 'static func isDual(')}
}
enum OfflineSubs {
${cut(kit, 'static func pick(_ master')}
    @MainActor static func keep(_ id: String, of card: String) async { Net.subs.append(OfflineKit.shared.cards.count); Net.kept.append(id + " " + card) }
}
${files}
${cut(pc, 'enum PrecacheHLS {')}
${cut(code('Cuven/Core/FileName.swift'), 'enum TMDBImage {')}
${cut(art, 'enum OfflineArt {')}
${card}
${cut(kit, 'struct OfflineWant')}
${cut(kit, 'struct OfflinePick')}
${cut(kit, 'struct OfflineDoor')}
${cut(kit, 'struct OfflinePace')}
@MainActor ${engine.trim()}
${cut(spot, 'struct SpotlightEntry')}
${cut(spot, 'struct SpotlightDoor')}
${cut(spot, 'struct SpotlightNote')}
@MainActor final class ExternalSeenFilms { static let shared = ExternalSeenFilms(); func flush() {} }
@MainActor ${index.trim()}
`]);

  // 六 翻库、搜索时看到过的自己服务器上的电影：也找得到，跟着服务器、账户走
  const titles = code('Cuven/Core/SpotlightTitles.swift'), xs = code('Cuven/External/ExternalStore.swift');
  ok(/model\.host\(shelf\)\s*model\.spotlightSaw\(shelf\.videos, on: s\)/.test(cut(code('Cuven/External/ExternalBrowse.swift'), 'func cards(')), '翻到、搜到的都记');
  ok(/ExternalSeenFilms\.shared\.signedOut\(\)/.test(cut(xs, 'func signedOut()')) && /ExternalSeenFilms\.shared\.keep\(servers\)/.test(cut(xs, 'func save()')) && /async let seen: Void = ExternalSeenFilms\.shared\.open\(uid\)[\s\S]*?await seen[\s\S]*?ExternalSeenFilms\.shared\.keep\(self\.servers\)[\s\S]*?self\.ready = true/.test(cut(xs, 'private func open(_ uid')), '登录时读进来；名单变了跟着去掉；退出登录全部删掉');
  ok(/onContinueUserActivity\(CSQueryContinuationActionType\)[\s\S]{0,160}CSSearchQueryString\] as\? String \{ AppNav\.shared\.notice = DeepLink\.url\(\.search\(q\)\)/.test(app) && /<key>CoreSpotlightContinuation<\/key>\s*<true\/>/.test(read('Cuven/Info.plist')), '系统搜索里「在 App 中搜索」：带着字到 App 的搜索页');
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    defer { try? FileManager.default.removeItem(at: Box.file) }
    func server(_ id: String, _ roots: [String] = []) -> ExternalServer { ExternalServer(id: id, kind: .emby, name: "", base: "", username: "", roots: roots.map { ExternalRoot(id: $0, name: $0, type: "movies") }) }
    func film(_ n: Int, on s: String = "aaaaaaaa", _ title: String? = nil) -> (id: Int, path: String, entry: SpotlightEntry) {
        let p = "ext:\\(s)/\\(n)"
        return (n, p, SpotlightEntry(id: "cuven://movie/\\(n)?p=" + PrecacheFiles.id(for: p), isMovie: true, title: title ?? "片\\(n)"))
    }
    func fresh() -> ExternalSeenFilms { let s = ExternalSeenFilms(); s.calm = 0.01; return s }
    func rest() async { try? await Task.sleep(nanoseconds: 60_000_000) }
    let a = server("aaaaaaaa"), b = server("bbbbbbbb")
    var s = fresh()
    s.saw([film(1)], on: a); same(s.entries(without: []).count, 0, "没登录：不记")
    await s.open("u1"); s.saw([film(1), film(2)], on: a); await rest()
    s.saw([film(3)], on: a)
    same(SpotlightIndex.shared.changes, 1, "停下来才叫系统搜索对，不是看到一页对一次"); await rest(); same(SpotlightIndex.shared.changes, 2, "又有新的")
    let t = s.turn; s.saw([film(3)], on: a); await rest(); same([SpotlightIndex.shared.changes, s.turn], [2, t], "又看到同一部：没有新的")
    same(s.entries(without: []).map(\\.title).first, "片3", "最近看到的在前"); same(s.entries(without: [3, 1]).map(\\.title), ["片2"], "片库里有的不重复交")
    same(s.path(of: PrecacheFiles.id(for: "ext:aaaaaaaa/2")), "ext:aaaaaaaa/2", "点了：知道在哪台的哪儿"); same(s.path(of: "0"), nil, "不认得的")
    // 重开
    s = fresh(); await s.open("u1"); same(s.entries(without: []).count, 3, "下次打开还在")
    // 两台都有的一部：移除一台还在，编号不换
    let old = s.rows[2]!.entry.id
    s.saw([film(2, on: "bbbbbbbb", "改了名"), film(4, on: "bbbbbbbb")], on: b); same(s.rows[2]!.entry.id, old, "同一部只有一条，编号照原来的"); same(s.rows[2]!.entry.title, "改了名", "名字用新的")
    s.keep([a, b]); same(s.rows.count, 4, "名单没少：都在")
    s.keep([b]); same(s.rows.keys.sorted(), [2, 4], "移除一台：只在它上面的去掉"); same(s.path(of: PrecacheFiles.id(for: "ext:aaaaaaaa/2")), "ext:bbbbbbbb/2", "另一台上还有：点了去那台")
    s.keep([server("bbbbbbbb", ["3"])]); same(s.rows.count, 0, "换了要看的库：原来看到的不留"); await rest()
    ok(!FileManager.default.fileExists(atPath: Box.file.path), "一部都没有了：文件也删了")
    // 最多一千部，留最近的
    for i in 0..<12 { s.saw((0..<100).map { film(10_000 + i * 100 + $0) }, on: a) }
    same(s.rows.count, 1_000, "最多一千部"); ok(s.rows[10_000] == nil && s.rows[11_199] != nil, "先去掉很久没看到的")
    // 换了人、退出登录
    s.flush(); await rest(); s = fresh(); await s.open("u1"); same(s.rows.count, 1_000, "存着的都在")
    s = fresh(); await s.open("u2"); await rest(); ok(s.rows.isEmpty && !FileManager.default.fileExists(atPath: Box.file.path), "换了人：上一位的不拿出来，也不留")
    s.saw([film(1)], on: a); s.flush(); await rest(); ok(FileManager.default.fileExists(atPath: Box.file.path), "这一位的存下了"); s.signedOut(); await rest()
    ok(s.rows.isEmpty && !FileManager.default.fileExists(atPath: Box.file.path), "退出登录：全部删掉")
  `, `
enum Box { static let file = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-seen-\\(UUID().uuidString).json") }
enum PrecacheFiles { ${cut(pc, 'static func id(for path: String)')} }
${cut(code('Cuven/Core/FileName.swift'), 'enum TMDBImage {')}
${cut(spot, 'struct SpotlightEntry')}
@MainActor final class SpotlightIndex { static let shared = SpotlightIndex(); var changes = 0; func changed(after s: Double = 20) { changes += 1 } }
@MainActor ${cut(code('Cuven/External/ExternalSeenFilms.swift'), 'final class ExternalSeenFilms {').replace(/nonisolated private static let file: URL = \{[\s\S]*?\n    \}\(\)/, 'nonisolated static var file: URL { Box.file }').replace(/\bprivate(\(set\))? /g, '').trim()}
`]);
  ok(/m\.isClip != true, let id = ExternalShelf\.known\(m\.id\)/.test(cut(titles, 'func spotlightSaw(')) && /entries\(without: have\)\)\.prefix\(SpotlightIndex\.most\)/.test(cut(titles, 'private func spotlightEntries()')), '自己拍的、没有编号的不记；接在片库后面，总数不变');
};
