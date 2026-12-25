// 片名索引（TitleIndex）、搜索结果怎么并成一张卡（LibrarySearch.add）、筛选菜单里的年份，和家庭视频、音乐视频不混进电影（媒体库）；
// 片库「电影」「剧集」两页怎么排、只看哪些（LibraryOrder、LibraryMemory）
import { fileURLToPath } from 'node:url';

export default ({ read, code, cut, ok, swift }) => {
  const ls = code('Cuven/Core/LibrarySearch.swift'), st = code('Cuven/Core/Stores.swift'), xb = code('Cuven/External/ExternalBrowse.swift'), xs = code('Cuven/External/ExternalStore.swift');
  const cls = cut(ls, 'final class LibrarySearch {'), plain = s => s.replace(/@ObservationIgnored /g, '').replace(/private(\(set\))? /g, '');

  // ── 自己拍的、音乐视频 ──
  ok(/!m\.isClip else \{ continue \}/.test(cut(st, 'private func derive()')), '影片库里没有家庭视频、音乐视频');
  ok(/listed\(on: s\.id/.test(cut(xs, 'private func welcome()')) && /c\.movies\.filter \{ \$0\.clip != true \}/.test(cut(xs, 'func listed(on id')) && /for m in c\.movies where m\.clip != true/.test(cut(xs, 'private func wanted()')), '主页那一排没有它们，也不拿它们的名字去问资料');
  const xo = code('Cuven/External/ExternalStore+Online.swift');
  ok(/if isClip\(path\) \|\| raw\.map\(\{ isOurs\(path, \$0\) \}\) == true \{ return ExternalOnline\(\.init\(\), name: "", duration: nil\)/.test(cut(xo, 'func online(_ path: String, _ o: Opened)')), '在线字幕：自己拍的（媒体服务器标着的、文件名不是人起的）什么都不发');
  // ── 隐私说明（UI/PrivacyGate.swift）里答应了的几样 ──
  ok(/if tmdb == nil, marked, bare != true,/.test(cut(xs, 'private func wanted()')) && /if tmdb == nil, !marked \{ held\.insert\(/.test(cut(xs, 'private func wanted()')) && /\.union\(w\.held\)/.test(cut(xs, 'private func prune()')), '整理不出片名的，名称不发送');
  ok(/guard !sending, !DemoData\.enabled, loggedIn, PrivacyGate\.agreed else/.test(cut(code('Cuven/Core/Telemetry.swift'), 'private func send() async')) && /if PrivacyGate\.agreed \{ startRTTIfNeeded\(\) \}/.test(cut(code('Cuven/Core/Telemetry.swift'), 'func appActive()')), '点了同意以后才量网络、才报使用情况');
  ok(/PrivacyGate\.agreed else/.test(cut(code('Cuven/Core/Usage.swift'), 'private func send() async')), '点了同意以后才报流量');
  const pg = code('Cuven/UI/PrivacyGate.swift');
  ok(/\.onChange\(of: account\.isLoggedIn\) \{ _, now in if !now \{ leave\(\) \} \}/.test(cut(pg, 'struct PrivacyGateView: View')) && /PrivacyGate\.record\(user: account\.session\?\.userId,/.test(cut(pg, 'private func agree()')), '说明盖着时被登出：收起来，不挡登录页；同意记在点的那个账户上');
  ok(/Telemetry\.shared\.forget\(\)\s*UsageReporter\.shared\.forget\(\)/.test(cut(code('Cuven/Core/Account.swift'), 'private func clearLocal()')) && /account\.signOut\(\)/.test(cut(pg, 'private func decline()')), '退出登录：没报出去的不留给下一个登录的人');
  ok(!/TMDB|OpenSubtitles/.test(pg) && !/TMDB|OpenSubtitles/.test(read('Shared/L10n/L10n.en.json')), '界面文案里不写影片资料从哪家来');
  ok(/ask: \{ body, seconds in\s*guard await ExternalCloud\.shared\.agreed else \{ return nil \}/.test(cut(code('Cuven/External/ExternalStore+Online.swift'), 'func gloss(')), '关掉 Cuven Max Cloud：正在放的那一部，字幕文字也不再发');

  // 同意按账户记；自己拍的不去找字幕：真的编出来跑
  swift.push([[], `await gate()`, `
    struct Refresh { var userId: String }
    enum TokenBroker { nonisolated(unsafe) static var me: String?; static func stored() -> Refresh? { me.map { Refresh(userId: $0) } } }
    struct Session { var userId: String }
    @MainActor final class AccountStore { var loginRequired = true; var session: Session?; var isLoggedIn: Bool { session != nil } }
    ${cut(pg, 'enum PrivacyGate')}
    @MainActor static func gate() {
        let a = AccountStore(), d = UserDefaults.standard
        d.removeObject(forKey: PrivacyGate.key)
        func sign(_ u: String?) { a.session = u.map { Session(userId: $0) }; TokenBroker.me = u }
        func agree() { d.set(PrivacyGate.record(user: a.session?.userId, terms: true, privacy: true, crossBorder: true, age: true, notifications: false), forKey: PrivacyGate.key) }
        ok(!PrivacyGate.shouldShow(a) && !PrivacyGate.agreed, "没登录：不问，也不算同意")
        sign("a"); ok(PrivacyGate.shouldShow(a) && !PrivacyGate.agreed, "登录了、没同意过：要问")
        agree(); ok(!PrivacyGate.shouldShow(a) && PrivacyGate.agreed, "同意以后不再问")
        TokenBroker.me = nil; ok(!PrivacyGate.shouldShow(a), "令牌正在换、一时读不到：不会又弹出来"); TokenBroker.me = "a"
        sign("b"); ok(PrivacyGate.shouldShow(a) && !PrivacyGate.agreed, "同一台设备换一个人登录：重新问")
        agree(); sign("a"); ok(!PrivacyGate.shouldShow(a) && PrivacyGate.agreed, "第一个人回来：不用再问")
        sign(nil); agree(); sign("b"); ok(!PrivacyGate.shouldShow(a), "没有账户时记的那一下，不把别人的冲掉")
        d.set(#"{"v":"2026-07-18","at":"x","scopes":{"privacy":true,"crossBorder":true,"age":true,"notifications":false},"users":["a"]}"#, forKey: PrivacyGate.key)
        sign("a"); ok(PrivacyGate.shouldShow(a) && !PrivacyGate.agreed, "说明换了一版：重新问")
        d.removeObject(forKey: PrivacyGate.key)
    }`]);
  // ── 服务协议（Resources/Terms.json，从官网抄来）：和同意页是同一版，中英对得上，App 真的读得进去 ──
  {
    const at = fileURLToPath(new URL('../../ios/Cuven/Resources/Terms.json', import.meta.url)), deal = JSON.parse(read('Cuven/Resources/Terms.json')), v = /static let terms = "([\d-]+)"/.exec(pg)?.[1];
    const shape = e => e.parts.map(p => [p.id, p.items.map(i => [i.text.length, i.rows?.length ?? 0])]), runs = e => e.parts.flatMap(p => p.items.flatMap(i => i.text.flat())), words = e => [e.date, ...e.parts.flatMap(p => [p.title, ...p.items.flatMap(i => [i.name, ...(i.rows ?? []).flat()])]), ...runs(e).map(r => r.t)].join('\n');
    ok(deal.v === v && deal.zh.date.replace(/\D+/g, '-').replace(/-(\d)(?=-)/g, '-0$1').startsWith(v), '服务协议和同意页写的是同一版', [deal.v, v, deal.zh.date]);
    ok(deal.zh.parts.length >= 13 && JSON.stringify(shape(deal.zh)) === JSON.stringify(shape(deal.en)), '中英两份：节、条、段、表都对得上');
    ok(!/\[\[|\]\]|<\/?\w|&\w+;|undefined|TMDB|OpenSubtitles|tv\.cuven\.us|片源/.test(words(deal.zh) + words(deal.en)) && !/[\u4e00-\u9fff]/.test(words(deal.en)), '没有漏拆的标签，英文那份没有漏译的，也没有不该出现的名字');
    ok([...runs(deal.zh), ...runs(deal.en)].every(r => r.t && (!r.a || /^(?:mailto:customer@cuven\.us|https:\/\/www\.cuven\.us\/)/.test(r.a))), '点得开的只有官网和公开的邮箱');
    ok(['refund', 'pay', 'gift', 'limits'].every(id => deal.zh.parts.some(p => p.id === id)) && deal.zh.parts.find(p => p.id === 'refund').items[0].rows.every(r => r.length === 3 && r.every(Boolean)), '退款那张表三列都在');
    const gate = cut(pg, 'struct PrivacyGateView: View');
    ok(/\[terms, privacy, crossBorder, age\]\.filter/.test(gate) && /checkRow\(isOn: \$terms, title: L\("我已阅读并同意服务协议"\)/.test(gate) && /PrivacyGate\.record\(user: account\.session\?\.userId, terms: terms,/.test(gate), '不勾服务协议，按钮不亮；勾了记下来');
    ok(/paper\(L\("服务协议"\), \.terms,/.test(gate) && /paper\(L\("隐私说明"\), \.privacy,/.test(gate) && /\.sheet\(item: \$reading\)/.test(gate) && /reading = nil/.test(cut(gate, 'private func leave()')), '两份文件点开看；登出、同意以后跟着收起来');
    ok(/profileSheet = \.terms/.test(code('Cuven/UI/AccountView.swift')) && /case \.terms: ProfileSheetFrame\(title: L\("服务协议"\)\) \{ TermsNotice\(\) \}/.test(code('Cuven/UI/AccountProfile.swift')), '「我的」里随时能再看');
    swift.push([[], `deal()`, `
      ${cut(code('Cuven/UI/TermsNotice.swift'), 'struct Agreement: Decodable').replace(/\n\s*static let whole[\s\S]*?self, from: \$0\) \}/, '')}
      static func deal() {
          guard let d = try? Data(contentsOf: URL(fileURLWithPath: ${JSON.stringify(at)})), let a = try? JSONDecoder().decode(Agreement.self, from: d) else { ok(false, "服务协议读不进来"); return }
          same(a.v, ${JSON.stringify(v)}, "读进来是这一版")
          for e in [a.zh, a.en] {
              ok(e.parts.count == ${deal.zh.parts.length} && e.parts.map(\\.items.count).reduce(0, +) == ${deal.zh.parts.flatMap(p => p.items).length}, "节、条一样不少")
              ok(e.parts.flatMap(\\.items).allSatisfy { !$0.name.isEmpty && (!$0.text.isEmpty || $0.rows?.isEmpty == false) && $0.text.allSatisfy { !$0.isEmpty } }, "每一条都有名字，有正文或者有表")
              ok(e.parts.flatMap(\\.items).flatMap(\\.text).flatMap { $0 }.compactMap(\\.a).allSatisfy { URL(string: $0) != nil }, "链接都是好的")
          }
      }`]);
  }
  // 按日期播的、按年份放的：季号就是哪一年，写成「2023 年」
  swift.push([[], `
    same(yearText(2023), "2023 年", "2023 季写成哪一年"); same(yearText(202304), "2023 年 4 月", "202304 写成哪一年几月")
    ok([0, 1, 12, 1899, 2101, 202300, 202313, 20230401].allSatisfy { yearText($0) == nil }, "第几季的照旧")`, `
    enum L10n { static func yearMonth(_ y: Int, _ m: Int) -> String { "\\(y) 年 \\(m) 月" } }
    ${cut(code('Cuven/Core/Models.swift'), 'static func yearText(_ n: Int)')}`]);
  ok(/if let n = season, let t = Self\.yearText\(n\) \{ return t \}/.test(cut(code('Cuven/Core/Models.swift'), 'var seasonText: String?')) && /Series\.yearText\(n\) \?\? /.test(code('Cuven/UI/ExternalShareViews.swift')), '季标签、分享里写的都是哪一年');
  // 名字是哪一种（ExternalNaming.auto）在 tests/webdav 里真的跑过，这里给个简单的
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalKept.swift', 'Cuven/Core/TitleText.swift'], `await ours()`, `
    enum ExternalNaming {
        enum Auto { case camera, time, code, dated }
        struct Reading { var specs: [String] = [] }
        static func read(_ n: String) -> Reading { Reading() }
        static func auto(_ n: String, _ specs: [String]) -> Auto? { n.hasPrefix("IMG_") || n.hasPrefix("VID_") ? .camera : n.hasPrefix("2024") ? .time : n.hasPrefix("3f2a") ? .code : nil }
    }
    @MainActor final class Store {
        var c = ExternalCatalog()
        func catalog(_ id: String) -> ExternalCatalog? { id == "nas00001" ? c : nil }
        ${plain(cut(xo, 'private func isOurs(_ path'))}
    }
    @MainActor static func ours() {
        let s = Store(), hex = "3f2a9c0d1e2b3a4c5d6e7f8091a2b3c4.mp4"
        func film(_ k: String, _ bare: Bool?) -> ExternalMovie { ExternalMovie(key: k, title: k, files: [ExternalFile(key: k, name: k, size: 1, container: "mp4", modified: nil)], bare: bare) }
        s.c = ExternalCatalog(movies: [film("a", true), film("b", nil)], shows: [ExternalShow(key: "t", title: "t", seasons: [ExternalSeason(number: 1, count: 1, episodes: [ExternalEpisode(number: 1, file: ExternalFile(key: "e", name: "e", size: 1, container: "mp4", modified: nil))])], bare: true)])
        func p(_ k: String) -> String { ExternalPath.file("nas00001", k) }
        ok(s.isOurs(p("b"), "IMG_0001.MOV") && s.isOurs(p("zz"), "VID_20240101_120000.mp4"), "手机、相机起的名字：不找字幕")
        ok(s.isOurs(p("a"), "20240103_120000.mp4") && s.isOurs(p("a"), hex) && s.isOurs(p("e"), "20240103_120000(0).mp4"), "三星的时间名、一串编号，清单里也没有片名：不找")
        ok(!s.isOurs(p("b"), hex) && !s.isOurs(p("b"), "20240103_120000.mp4") && !s.isOurs(p("zz"), hex), "清单里认得出是哪部片的：照样找")
        ok(!s.isOurs(p("a"), "沙丘.2021.mkv") && !s.isOurs("/Movies/x.mkv", hex), "人起的名字、不在这几台服务器上的：照样找")
    }`]);

  swift.push([['Cuven/Core/TitleText.swift'], `
    func raw(_ path: String, _ names: [String?], _ year: Int?, movie: Bool = true, season: Int? = nil) -> TitleIndex.Raw { .init(isMovie: movie, path: path, names: names, file: nil, year: year, season: season) }
    let index = TitleIndex([raw("/84", ["沙丘", "Dune"], 1984), raw("/21", ["沙丘", "Dune"], 2021), raw("/heat", ["盗火线", "Heat"], 1995), raw("/tv", ["沙丘：预言", "Dune: Prophecy"], 2024, movie: false, season: 1)])
    func find(_ s: String) -> [String] { index.find(TitleText.Query(s)).sorted { ($0.score, $1.row) > ($1.score, $0.row) }.map { index.rows[$0.row].path } }
    same(find("沙丘"), ["/84", "/21", "/tv"], "同名不同年的两部都在，一模一样的排在前面")
    same(Array(find("沙丘 2021").prefix(1)), ["/21"], "写了年份：那一年的")
    ok(!find("沙丘 2021").contains("/84"), "写了年份：别的年份的不要")
    same(find("heat"), ["/heat"], "英文名，大小写不管")
    same(find("没有这一部"), [], "没有")
    var spelled = index, known: [String: [(full: String, initials: String)]] = [:]
    spelled.spell(&known)
    same(known.count, 3, "一样的名字拼音只算一次")

    // 几处来的结果
    let m = AppModel()
    func film(_ path: String, _ title: String, _ id: Int?, _ year: Int, local: Bool = false, clip: Bool = false, score: Int = 50) -> LibrarySearch.Found {
        m.metas[path] = Meta(id: id, title: title, clip: clip)
        return .init(entry: .movie(Video(path: path)), names: TitleText.Names([title]), year: year, score: score, local: local)
    }
    func hits(_ l: [LibrarySearch.Found]...) -> [String] { let s = LibrarySearch(); for x in l { s.add(x, m) }; return s.hits.map(\\.path) }
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("/r/沙丘", "沙丘", 438631, 2021, local: true)]), ["/r/沙丘"], "编号一样：一张，用片库里的那份")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:b/1", "Dune", 438631, 2021)]), ["ext:a/1"], "编号一样、名字不一样：一张")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021), film("ext:a/2", "沙丘", 841, 1984)]).count, 2, "同名不同年：两张")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:b/9", "沙丘", nil, 2021)]), ["ext:a/1"], "一边没有编号：名字、年份一样的是一部")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:b/9", "沙丘", nil, 1984)]).count, 2, "一边没有编号、年份不一样：两张")
    same(hits([film("ext:a/1", "沙丘", 1, 2021)], [film("ext:b/1", "沙丘", 2, 2021)]).count, 2, "编号不一样：两张")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:a/v", "沙丘", nil, 2021, clip: true), film("ext:a/w", "沙丘", nil, 2021, clip: true)]).sorted(), ["ext:a/1", "ext:a/v", "ext:a/w"], "自己拍的同名视频不并进电影，彼此也不并")

    same(ServerYears.recent(2026), [2026, 2025, 2024, 2023, 2022, 2021, 2020, 2019], "近几年一年一行")
    same(ServerYears.decades(2026), [2010, 2000, 1990, 1980, 1970, 1960, 1950], "再往前按年代")
    for y in 2024...2045 {
        let all = Set(ServerYears.recent(y)).union(ServerYears.decades(y).flatMap { Array($0...($0 + 9)) }).union(ServerYears.earlier)
        ok((1900...y).allSatisfy(all.contains), "\\(y) 年：哪一年都选得到")
    }
  `, `
enum FileName { static func title(_ s: String) -> String { s } }
struct Video: Hashable { var path: String }
struct Series: Hashable { var path: String, name = "" }
struct Meta { var id: Int?, title: String?, en: String? = nil, originalTitle: String? = nil, clip = false }
enum HomeEntry: Hashable { case movie(Video), series(Series); var path: String { switch self { case .movie(let v): return v.path; case .series(let s): return s.path } } }
enum ExternalShelf { ${cut(code('Cuven/External/ExternalShelf.swift'), 'static func known(')} }
final class AppModel {
    var metas: [String: Meta] = [:]
    func meta(_ v: Video) -> Meta? { metas[v.path] }
    func isClip(_ v: Video) -> Bool { metas[v.path]?.clip == true }
    func rawTitle(_ v: Video) -> String { metas[v.path]?.title ?? "" }
    func tmdbID(_ s: Series) -> Int? { nil }
}
final class LibrarySearch {
    var hits: [HomeEntry] = [], list: [Hit] = [], slots: [String: Int] = [:]
${['struct Found {', 'private struct Hit {', 'private func add('].map(m => plain(cut(cls, m))).join('\n')}
}
${cut(ls, 'struct TitleIndex:')}
${cut(xb, 'enum ServerYears {')}`]);

  // ── 片库「电影」「剧集」两页：排序、反过来、没看过、类型、随机 ──
  const page = cut(code('Cuven/UI/FilmCategoryPage.swift'), 'private struct PlayableCategoryPage'), mem = code('Cuven/Core/LibraryMemory.swift');
  const body = cut(page, 'var body: some View'), menu = cut(page, 'private func menu('), theirs = cut(code('Cuven/UI/ServerViews.swift'), 'private var menu: some View');
  ok(body && !/\.sorted|\.filter \{|LibraryOrder\.list|libraryRows/.test(body) && /\.task\(id: job\) \{ await arrange\(job\) \}/.test(body), '不在画的时候排');
  ok(/let head = Array\(entries\.prefix\(3\)\)/.test(body), '顶上三张卡照原来的先后，不跟着换');
  ok((body.match(/ToolbarItem\(/g) || []).length === 1 && /ToolbarItem\(placement: \.topBarTrailing\) \{ menu/.test(body), '右上角只放一颗（iPhone Duo 折起时不挤导航）');
  // 和服务器的页面同一颗：图标、先后、字
  const words = m => [...m.matchAll(/L\("([^"]+)"|\bgenres$|"(line\.3[^"]+|chevron[^"]+|shuffle|xmark)"/gm)].map(x => (x[1] || x[2] || '类型')).filter(x => !['收藏', '连载中', '随机', 'shuffle'].includes(x));
  ok(menu && words(menu.replace('{ genres }', '{\ngenres\n}')).join() === words(theirs).join(), '菜单里的先后、图标、字和服务器的页面一样', [words(menu.replace('{ genres }', '{\ngenres\n}')), words(theirs)]);
  ok(menu.includes('L("随机")') && !/count/.test(menu + cut(page, 'private var genres: some View')), '随机在菜单里；菜单里没有数');
  ok(/let half = playback\.entries\.values\.filter \{ \$0\.seriesPath == nil \}[^\n]*\n\s*playback\.clearAll\(\)\n\s*LibraryMemory\.shared\.clear\(half, playback\.removed\)/.test(cut(st, 'func clearContinue()')), '清除继续观看：看了一半的记下来，不当成看完了');

  swift.push([['Cuven/Core/LibraryOrder.swift', 'Cuven/Core/TitleText.swift', 'Cuven/External/ExternalModels.swift'], `
    typealias O = LibraryOrder
    func rows(_ l: [(String, String, Int, Double?)]) -> [LibraryRow] { l.map { LibraryRow(title: $0.0, added: $0.1, released: $0.2, rating: $0.3) } }
    let r = rows([("沙丘", "2026-02", 20210000, 7.8), ("Alien", "2026-03", 19790000, 8.2), ("没认出来", "", 0, nil), ("安家", "2026-01", 20260000, 7.8), ("霸王别姬", "2025-12", 19930000, 0)])
    func go(_ s: ExternalSort, _ up: Bool) -> [String] { O.list(r, by: s, ascending: up).map { r[$0].title } }
    same(go(.added, false), ["Alien", "沙丘", "安家", "霸王别姬", "没认出来"], "最新加入：新的在前")
    same(go(.added, true), ["霸王别姬", "安家", "沙丘", "Alien", "没认出来"], "反过来：不知道的还在最后")
    same(go(.released, false), ["安家", "沙丘", "霸王别姬", "Alien", "没认出来"], "上映日期")
    same(go(.rating, false), ["Alien", "沙丘", "安家", "没认出来", "霸王别姬"], "评分：一样的照原来的先后，没评分的在最后")
    same(go(.rating, true), ["沙丘", "安家", "Alien", "没认出来", "霸王别姬"], "评分反过来：没评分的、0 分的不跑到最前")
    same(go(.name, true), ["Alien", "安家", "霸王别姬", "没认出来", "沙丘"], "片名：中文按拼音，和英文名混着排")
    same(go(.name, false), go(.name, true).reversed(), "片名反过来")
    let n = rows([("速度与激情10", "", 0, nil), ("速度与激情9", "", 0, nil), ("速度与激情", "", 0, nil), ("9号秘事", "", 0, nil)])
    same(O.list(n, by: .name, ascending: true), [3, 2, 1, 0], "片名里的数字按大小")

    // 只看哪些
    let f = [LibraryRow(genres: ["剧情", "科幻"], seen: true), LibraryRow(genres: ["喜剧"]), LibraryRow(genres: ["科幻"]), LibraryRow()]
    same(O.list(f, by: .added, ascending: false, unplayed: true), [1, 2, 3], "没看过")
    same(O.list(f, by: .added, ascending: false, genres: ["科幻"]), [0, 2], "类型")
    same(O.list(f, by: .added, ascending: false, unplayed: true, genres: ["科幻"]), [2], "两样叠着")
    same(O.list(f, by: .added, ascending: false, unplayed: true, genres: ["西部"]), [], "一部都不剩")
    same(O.genres(f), ["科幻", "剧情", "喜剧"].sorted { a, b in a == "科幻" || (b != "科幻" && a < b) }, "有哪几种类型：多的在前")
    same(O.sorts, [.added, .released, .rating, .name], "能换的几种")

    // 上映日期
    same([O.released("2025-05-02", year: 2025, exact: true), O.released("2025-05-02", year: 2025, exact: false)], [20250502, 20250000], "只看一年的比到哪一天，全部的只比年份")
    same([O.released("2019-05-02", year: 2025, exact: true), O.released(nil, year: 2025, exact: true), O.released("2025", year: 2025, exact: true), O.released("2025-05-02", year: nil, exact: true)], [20250000, 20250000, 20250000, 0], "日期和年份对不上、没写全的只算年份")

    // 随机
    same([O.roll(0, not: nil), O.roll(1, not: 0)], [nil, 0], "没有、只有一部")
    var got = Set<Int>()
    for _ in 0..<400 { got.insert(O.roll(4, not: 2)!) }
    same(got, [0, 1, 3], "不连着给同一部，别的都给得到")

    // 看过没有
    same(O.seen(["/a": 5, "/b": 7, "/c": 9], cleared: ["/b": 7, "/c": 8]), ["/a", "/c"], "清除继续观看时只看了一半的不算；后来又看完了的算")
    same(O.seen(["/a": 5, "/b": 7, "/c": 7, "/d": 9], cleared: [:]), ["/a", "/d"], "别的设备上一口气清掉的几部（记的是同一刻）：不算看完")
    let t = Date(timeIntervalSince1970: 1_780_000_000)
    func w(_ s: String, _ e: Int?, _ x: Double, _ at: Double) -> O.Watched { O.Watched(season: s, episode: e, fraction: x, updated: t.addingTimeInterval(at)) }
    same(O.reached([w("甲", 1, 1, 0), w("甲", 8, 0.97, 9), w("乙", 3, 1, 5), w("乙", 4, 0, 5.001), w("丙", 2, 0.4, 1), w("丁", nil, 1, 1)]), ["甲": 8], "最近一集看到头、后面没有了的才算")

    // 几千部
    let many = (0..<6000).map { i in LibraryRow(title: "第\\(i % 700)部影片", added: "2026-\\(i % 97)", released: i % 80 * 10_000, rating: Double(i % 90) / 10) }
    let t0 = Date()
    for s in [ExternalSort.added, .released, .rating] { ok(O.list(many, by: s, ascending: false).count == many.count, "一部不少") }
    ok(Date().timeIntervalSince(t0) < 2, "六千部排三遍用不了多久")
    let a = await LibrarySorter.shared.list(many, by: .name, ascending: true, unplayed: false, genres: [])
    let t1 = Date()
    let b = await LibrarySorter.shared.list(many, by: .name, ascending: true, unplayed: false, genres: [])
    ok(a == b && Date().timeIntervalSince(t1) < 1, "片名第二回不再算拼音")
  `]);

  // 每一部的那几样从哪儿来、记着的（剪出来跑，片库是假的）
  swift.push([['Cuven/Core/LibraryOrder.swift', 'Cuven/Core/TitleText.swift', 'Cuven/External/ExternalModels.swift'], `
    let m = AppModel(), M = LibraryMemory.shared, own = LibraryMemory.Choice(sort: .released)
    m.videos = ["/a.4k", "/a.hd", "/b", "/c", "ext:s/1", "ext:s/2"].map { Video(path: $0) }
    m.metas = ["/a.4k": Meta(id: 1, title: "甲", releaseDate: "2025-03-04", rating: 7, genreNames: ["Action"]), "/a.hd": Meta(id: 1), "/b": Meta(id: 2), "/c": Meta(id: 3)]
    m.playback.removed = ["/a.hd": 10, "/b": 20, "/gone": 30]
    ExternalStore.shared.played = ["ext:s/2", "ext:s/tv/9/1"]
    M.clear(["/b"], m.playback.removed)
    var c = own
    c.filter.unplayed = true
    let films = ["/a.4k", "/b", "/c", "ext:s/1", "ext:s/2"].map { HomeEntry.movie(Video(path: $0)) }
    var r = await m.libraryRows(films, for: c, exact: true)
    same(r.map(\\.seen), [true, false, false, false, true], "看过别的版本也算；清除继续观看的不算；自己服务器上的听服务器的")
    same(r[0], LibraryRow(added: "2026", released: 20250304, rating: 7, genres: ["动作"], seen: true), "评分、类型（写成中文的）、哪一天上映")
    c = own; c.sort = .name
    r = await m.libraryRows(films, for: c, exact: false)
    ok(r[0].title == "甲" && r[0].released == 20250000 && !r.contains(where: \\.seen), "按片名排才要片名；不筛没看过就不去算")
    // 剧
    let t = Date(timeIntervalSince1970: 1_780_000_000)
    m.playback.entries = ["/s1/8": .init(seriesPath: "/s1", episode: 8, fraction: 1, updated: t), "/s2/8": .init(seriesPath: "/s2", episode: 8, fraction: 1, updated: t), "/f": .init(seriesPath: nil, episode: nil, fraction: 0.4, updated: t)]
    c = own; c.filter.unplayed = true
    r = await m.libraryRows([Series(path: "/s1", episodes: 8), Series(path: "/s2", episodes: 9), Series(path: "/s3", episodes: 2), Series(path: "ext:s/tv/9/1", episodes: 3)].map { .series($0) }, for: c, exact: false)
    same(r.map(\\.seen), [true, false, false, true], "剧：最后一集看完了算，又出了新的一集就不算")
    // 资料取齐：有了的、外接的不问
    m.seriesMetas["/s1"] = Meta(id: 9)
    await m.fillSeriesMetas(["/s1", "/s2", "/s3", "/s4", "/s5", "/s6", "/s7", "ext:s/tv/9/1"].map { .series(Series(path: $0, episodes: 1)) })
    same(m.asked.sorted(), ["/s2", "/s3", "/s4", "/s5", "/s6", "/s7"], "没有的都问一遍")
    ok(m.most <= 4, "一次最多四个")

    // 记着
    c = own; c.pick(.released)
    ok(c.reversed && c.isAscending, "又点一下：反过来")
    M.keep(c, "playableMovie", own: own)
    M.keep(LibraryMemory.Choice(), "playableMovie-2025", own: LibraryMemory.Choice(sort: .added))
    let again = LibraryMemory()
    same([again.choice("playableMovie", own: own), again.choice("playableSeries", own: own)], [c, own], "重开 App 还在，每一页各记各的")
    same(UserDefaults.all.keys.sorted(), ["cuven.library.choices", "cuven.library.cleared"], "记在这台设备上")
    M.keep(own, "playableMovie", own: own)
    M.clear([], ["/b": 21])
    ok(UserDefaults.all.isEmpty && LibraryMemory().cleared.isEmpty, "换回原来的、后来看完了的：不留")
  `, `
final class UserDefaults: Sendable {
    static let standard = UserDefaults()
    nonisolated(unsafe) static var all: [String: Data] = [:]
    func data(forKey k: String) -> Data? { Self.all[k] }
    func set(_ d: Data, forKey k: String) { Self.all[k] = d }
    func removeObject(forKey k: String) { Self.all[k] = nil }
}
${cut(code('Cuven/External/EmbyClient+Library.swift'), 'struct ExternalFilter:').replace(cut(code('Cuven/External/EmbyClient+Library.swift'), 'var query: [(String, String)] {'), '')}
enum ServerMemory { ${cut(code('Cuven/External/ExternalStore+Memory.swift'), 'struct Choice:')} }
${cut(code('Cuven/External/ExternalShelf.swift'), 'enum ExternalGenre {')}
struct Video: Hashable { var path: String; var addedKey: String { "2026" }; var isExternal: Bool { path.hasPrefix("ext:") } }
struct Series: Hashable { var path: String, episodes: Int?, added: String? = nil, year: String? = nil; var isExternal: Bool { path.hasPrefix("ext:") }; func displayTitle(_ m: Meta?) -> String { path } }
struct Meta { var id: Int?, title: String?, releaseDate: String? = nil, rating: Double? = nil, genreNames: [String]? = nil }
enum HomeEntry { case movie(Video), series(Series) }
struct Entry { var seriesPath: String? = nil, episode: Int? = nil, fraction = 0.0, updated = Date.distantPast }
@MainActor final class ExternalStore { static let shared = ExternalStore(); var played = Set<String>(); func state(_ p: String) -> ExternalState? { played.contains(p) ? ExternalState(played: true) : nil } }
@MainActor final class PlaybackStore { var entries: [String: Entry] = [:], removed: [String: Int64] = [:] }
@MainActor final class AppModel {
    var videos: [Video] = [], metas: [String: Meta] = [:], seriesMetas: [String: Meta] = [:], asked: [String] = [], now = 0, most = 0
    let playback = PlaybackStore()
    func meta(_ v: Video) -> Meta? { metas[v.path] }
    func title(_ v: Video) -> String { metas[v.path]?.title ?? "" }
    func year(_ v: Video) -> Int? { 2025 }
    func video(path: String) -> Video? { videos.first { $0.path == path } }
    func ensureSeriesMeta(_ s: Series) async { asked.append(s.path); now += 1; most = max(most, now); try? await Task.sleep(nanoseconds: 2_000_000); now -= 1 }
${['func libraryRows(', 'private func libraryMarks()', 'private func seen(', 'func fillSeriesMetas('].map(f => cut(mem, f)).join('\n')}
}
@MainActor ${cut(mem, 'final class LibraryMemory {').replace('private init()', 'init()')}
`]);
};
