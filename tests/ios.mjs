// App（ios/）里几处「不看着就会悄悄坏掉」的地方：跨年时年份不少一节、令牌只给该给的服务器、说了会提醒的真的提醒……
// 这台机器上编不了整个 App（要 Xcode）：能单独编的那几个文件（只用 Foundation）用 swiftc 真的编出来跑，其余的对着源码查。
// 用法：node tests/ios.mjs [仓库目录]；找不到 swiftc 时跳过要编的那几项（环境变量 SWIFTC 可以指定在哪）。
// ONLY=external 只编 tests/ios/external.mjs 那一份；KEEP=1 编出来的留着，好看出错的是哪一行
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(process.argv[2] || path.join(path.dirname(fileURLToPath(import.meta.url)), '..'));
const read = f => { try { return fs.readFileSync(path.join(ROOT, 'ios', f), 'utf8'); } catch { return ''; } };
/** 去掉整行的注释：查的是代码，不是说明 */
const code = f => read(f).split('\n').filter(l => !/^\s*\/\//.test(l)).join('\n');

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 700) : ''); } };

/** 从源码里原样剪一段：从 mark 那一行起，到和它配对的右花括号 */
const cut = (src, mark) => {
  const at = src.indexOf(mark);
  if (at < 0) return '';
  for (let i = src.indexOf('{', at), n = 0; i >= 0 && i < src.length; i++) {
    if (src[i] === '{') n++;
    else if (src[i] === '}' && --n === 0) return src.slice(src.lastIndexOf('\n', at) + 1, i + 1);
  }
  return '';
};

/* 要编的：[用到的文件（剪一段出来编的写 null，几个写成数组）, 测试代码, 它要的替身和剪下来的代码, 放在最外层的]；
   前两样各在各的名字空间里，最后一起编一次。用到的文件里要的类型放最外层（同名的，各组自己的那份优先） */
const swift = [];

// ── 全部影片：跨了年不少掉 2020 年 ─────────────────────────────────
{
  const all = code('Cuven/UI/AllFilmsView.swift'), cat = code('Cuven/UI/FilmCategoryPage.swift');
  ok(!/y - 6/.test(all) && !/y - 6/.test(cat), '不再按「今年往前数七年」算');
  ok(/FilmYears\.sections\(newest: model\.newestYear\)/.test(all), '全部影片的年份从 FilmYears 来');
  ok(/mode == \.playable \? years \+ \[FilmYears\.earlier\] : years/.test(all), '可立即播放的最后一节是「更早」，可请求的没有');
  ok(/RequestAPI\.years\(from: FilmYears\.firstAsked\(years\)/.test(all), '一次最多问八年（服务器的上限）');
  const max = +(/yearsMax:\s*(\d+)/.exec(fs.readFileSync(path.join(ROOT, 'request/worker.js'), 'utf8')) || [])[1];
  ok(max === +(/static let perAsk = (\d+)/.exec(read('Cuven/Core/FilmYears.swift')) || [])[1], 'App 一次问几年和服务器的 yearsMax 一样', max);
  swift.push([['Cuven/Core/FilmYears.swift', 'Cuven/Core/Obfuscation.swift'], `
    let utc = TimeZone(secondsFromGMT: 0)!
    func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = utc
        return c.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }
    same(FilmYears.sections(now: day(2026, 12, 22)), Array((2020...2026).reversed()), "2026 年：2026 … 2020，和以前一样")
    same(FilmYears.sections(now: day(2027, 1, 2)), Array((2020...2027).reversed()), "过了年：顶上多一节 2027，2020 还在")
    same(FilmYears.sections(now: day(2031, 6, 1)), Array((2020...2031).reversed()), "再过几年也不少")
    same(FilmYears.sections(newest: 2026, now: day(2027, 1, 2)).first, 2027, "片库里还没有今年的片子：今年照样有一节（没有片子的不画）")
    same(FilmYears.sections(newest: 2027, now: day(2026, 12, 22)).first, 2027, "明年的片子提前到了：顶上多一节明年")
    same(FilmYears.sections(newest: 2049, now: day(2026, 12, 22)).first, 2027, "片名里的数字当成的年份不认：最多到明年")
    same(FilmYears.sections(now: day(1970, 1, 2)), [2020], "手机的钟不对也不崩")
    same(FilmYears.firstAsked(FilmYears.sections(now: day(2026, 12, 22))), 2020, "2026 年从 2020 年问起")
    same(FilmYears.firstAsked(FilmYears.sections(now: day(2027, 1, 2))), 2020, "2027 年正好八年，还是从 2020 年问起")
    same(FilmYears.firstAsked(FilmYears.sections(now: day(2030, 1, 2))), 2023, "再往后只问最近八年")
  `]);
}

// ── 问请求添加时带登录的令牌，只给 tj.cuven.us ─────────────────────
{
  const req = code('Cuven/Core/Requests.swift');
  for (const [name, mark] of [['我的请求', 'static func mine('], ['整个请求篮', 'static func createBatch('], ['凑批进度', 'static func flow('], ['单独一部', 'static func create(']])
    ok(/await signed\(url\("\/app\/(requests|requests\/batch|flow)", \[\]\), as: user\)/.test(cut(req, mark)), name + '：带令牌');
  ok((req.match(/"x-cuven-user"/g) || []).length === 1 && (req.match(/"Authorization"/g) || []).length === 1, '写这两个头的只有一处');
  ok(!/as: user/.test(cut(req, 'static func years(') + cut(req, 'static func catalogPage(') + cut(req, 'static func detail(')), '看目录的接口不用说是谁，不带');
  swift.push([null, `
    func head(_ u: String, _ user: String) async -> (String?, String?) {
        let r = await RequestAPI.signed(URL(string: u)!, as: user)
        return (r.value(forHTTPHeaderField: "x-cuven-user"), r.value(forHTTPHeaderField: "Authorization"))
    }
    let here = "https://tj.cuven.us/app/requests"
    var h = await head(here, "u_12345678")
    ok(h.0 == "u_12345678" && h.1 == "Bearer t0", "登录着：编号照旧，再带上令牌")
    h = await head("https://example.com/app/requests", "u_12345678")
    ok(h.1 == nil, "别的服务器：不带令牌")
    h = await head("https://tj.cuven.us.example.com/app/requests", "u_12345678")
    ok(h.1 == nil, "名字像的服务器：不带令牌")
    h = await head("http://tj.cuven.us/app/requests", "u_12345678")
    ok(h.1 == nil, "没加密的地址：不带令牌")
    h = await head(here, "u_87654321")
    ok(h.0 == "u_87654321" && h.1 == nil, "正在换账户：不拿这个账户的令牌去问那个账户")
    TokenBroker.offline = true
    h = await head(here, "u_12345678")
    ok(h.0 == "u_12345678" && h.1 == nil, "一时换不到令牌：请求照样发")
    TokenBroker.user = nil
    h = await head(here, "小明")
    ok(h.0 == "%E5%B0%8F%E6%98%8E" && h.1 == nil, "没有令牌的（演示账户）：和以前一样")
  `, `struct RefreshState { var userId: String }
struct Down: Error {}
actor TokenBroker {
    static let shared = TokenBroker()
    nonisolated(unsafe) static var user: String? = "u_12345678"
    nonisolated(unsafe) static var offline = false
    static func stored() -> RefreshState? { user.map { RefreshState(userId: $0) } }
    func token(force: Bool = false) async -> Result<String, Down> { Self.offline ? .failure(Down()) : .success("t0") }
}
enum RequestAPI {
${(/static let host = .*/.exec(req) || [''])[0]}
${cut(req, 'static func userHeader(')}
${cut(req, 'static func signed(').replace('private ', '')}
}`]);
}

// ── 下错过的那几部：片库说是另一部的，不当成当初要的那一部 ─────────
// 2026-12-22：要动画版《凡人修仙传》，论坛的帖子挂错了种子，下来的是真人版。片库照真的认了，App 却先看文件夹名里的追踪码：
// 点开动画版还是「播放」、放出来还是真人版；自己请求过的一直写「已就绪」，再请求一次也会被从待确认里拿掉
{
  const views = code('Cuven/UI/RequestViews.swift'), req = code('Cuven/Core/Requests.swift'), st = code('Cuven/Core/Stores.swift');
  const movie = cut(views, 'static func movie(_ t: CatalogTitle'), series = cut(views, 'static func series(_ t: CatalogTitle');
  ok(/AutoTag\.info\(in: v\.path\), !i\.tv, i\.tmdb == t\.id else \{ return false \}\s*return i\.holds\(model\.meta\(v\)\?\.id\)/.test(movie), '电影：追踪码对上了还要片库没说是另一部');
  ok(/i\.tmdb == t\.id, i\.holds\(model\.tmdbID\(s\)\) else \{ return false \}/.test(series), '剧集：一样');
  ok(/func holds\(_ known: Int\?\) -> Bool \{ known == nil \|\| known == tmdb \}/.test(code('Cuven/Core/FileName.swift')), '片库还没认出来的照旧信追踪码');
  for (const f of ['func status(src', 'func anyStatus(src']) ok(/\.map \{ shown\(\$0\) \}/.test(cut(req, f)), f + '：下错了的不当已就绪');
  ok(/guard s\.state == \.done else \{ return s \}\s*let bad = wrong\.contains\(s\.key\)/.test(cut(req, 'func shown(_ s')) && /x\.state = \.cancelled/.test(cut(req, 'func shown(_ s')), '只动「已就绪」的那几条，当取消了的');
  ok(/dropSubmitted\(list\.map \{ shown\(\$0\) \}\)/.test(cut(req, 'private func apply(_ list')), '重新放进待确认的不被拿掉');
  ok(/store\.mine\.filter \{ \$0\.state != \.active \}\.map \{ store\.shown\(\$0\) \}/.test(code('Cuven/UI/RequestCenter.swift')), '请求中心：不列在「已就绪」里');
  for (const f of ['Cuven/UI/RequestViews.swift', 'Cuven/UI/AllFilmsView.swift']) ok(!/\?\? item\.req\s*$/m.test(code(f)), f + '：目录带回来的那条也过一遍');
  ok(/else if let st, !st\.closed \{/.test(cut(views, 'private func seasonChip(')) && /var closed: Bool \{ state == \.cancelled \|\| reopened \}/.test(req), '选季：取消了的那一季不写「100%」');
  ok((st.match(/^\s*noteMisdelivered\(\)$/gm) || []).length === 3, '片库、剧集表、资料核对，三处换过以后都重算');
  swift.push([null, `
    let a = AutoTag.info(in: "/ram2/The.Immortal.Ascension.S01.2160p.[Full-30][CN]-Cuven®.[auto-tv106449s1-r62]")!
    ok(a.tv && a.tmdb == 106449 && a.season == 1, "读得出追踪码")
    ok(!a.holds(243224), "片库说是真人版：不作数")
    ok(a.holds(106449) && a.holds(nil), "片库说的一样、还没认出来：作数")
  `, cut(read('Cuven/Core/FileName.swift'), 'enum AutoTag {')]);
}

// ── 新片上架通知：开关开着真的会发，不重复 ─────────────────────────
{
  const nt = code('Cuven/Core/NewTitles.swift'), st = code('Cuven/Core/Stores.swift'), req = code('Cuven/Core/Requests.swift');
  ok(/static let notifyKey = NewTitles\.key/.test(code('Cuven/UI/AccountView.swift')) && /forKey: key\)/.test(nt), '「我的」里那个开关就是 NewTitles 看的那一个');
  ok(/need\.isEmpty \{ metaReady = true; NewTitles\.check\(self\); auditMetas\(\); return \}/.test(st) && (st.match(/NewTitles\.check\(self\)/g) || []).length === 3, '片库、剧集载入完都看一眼（没有新文件名时也看）');
  // 资料定期核对：片库那边改认过的、以前认不出的，这台设备也看得到
  const audit = cut(st, 'private func auditMetas()'), take = cut(st, 'private func applyAudit(');
  ok(/guard !auditing, libraryFetched, !ownVideos\.isEmpty/.test(audit) && /else \{ return \}\s*changed \+= applyAudit/.test(audit) && /last\[0\] == SecurityAPI\.buildNumber/.test(audit) && audit.indexOf('stampAudit()') > audit.indexOf('applyAudit'), '资料核对：片库取到了才核对，中途没连上不算核对过，换了版本也核对一遍');
  ok(/guard let meta = value, meta\.hasArt, let id = meta\.id else \{ continue \}/.test(take) && /old\.id == nil \|\| old\.id == id \{ continue \}/.test(take) && /if englishLoaded \{ pair\.en\[name\] = nil/.test(take), '资料核对：服务器说没有的不当真，编号没变的不动，没读进来的英文那份不写空');
  ok((st.match(/metaPair\.dropStale\(\)/g) || []).length === 2, '资料核对：两种语言的编号对不上，不用旧的英文那份');
  ok(/guard save\(Seen\([^\n]*wanted, !new\.isEmpty else/.test(cut(nt, 'private static func settle(')), '先记下再发：记不下来就不发，关着只记不发');
  ok(/NewTitles\.requested\(/.test(cut(req, 'private func apply(_ list: [RequestStatus])')), '问到我的请求就告诉 NewTitles：这几部由「已就绪」说');
  swift.push([null, `
    typealias I = NewTitles.Item
    let now = Relative.date("2026-12-22T08:00:00Z")!
    func movie(_ id: Int, _ at: String) -> I { I(src: "movie", id: id, season: 0, title: "片\\(id)", added: at) }
    let a = movie(1, "2026-12-20T08:00:00Z"), b = movie(2, "2026-12-21T08:00:00.123Z"), old = movie(3, "2026-11-01T08:00:00Z")
    let s1 = I(src: "tv", id: 9, season: 1, title: "剧", added: "2026-12-19T00:00:00Z"), s2 = I(src: "tv", id: 9, season: 2, title: "剧", added: "2026-12-22T00:00:00Z")
    same(NewTitles.fresh([a, b, s1, s2], seen: ["tv-9-1"], now: now).map(\\.key), ["tv-9-2", "movie-2-0", "movie-1-0"], "没见过的才算，最新的在前；新的一季算新的")
    same(NewTitles.fresh([a, b], seen: ["movie-1-0", "movie-2-0"], now: now).count, 0, "说过的不再说")
    same(NewTitles.fresh([movie(1, "2026-12-22T07:00:00Z")], seen: ["movie-1-0"], now: now).count, 0, "换成更好的版本不算新片")
    same(NewTitles.fresh([old, movie(4, "")], seen: [], now: now).count, 0, "老片子改认了编号、没有入库时间的都不算")
    same(NewTitles.fresh([a, movie(1, "2026-12-21T00:00:00Z")], seen: [], now: now).count, 1, "同一部有两个文件只说一次")
    same(s2.name, "《剧》第 2 季", "剧集带第几季")
    same(NewTitles.text([a.name]), "《片1》已上架，现在可以观看。", "一部")
    same(NewTitles.text(["《甲》", "《乙》", "《丙》"]), "《甲》、《乙》、《丙》已上架，现在可以观看。", "三部全写")
    same(NewTitles.text(["《甲》", "《乙》", "《丙》", "《丁》"]), "《甲》、《乙》、《丙》等影片已上架，现在可以观看。", "再多写「等影片」，不写数")

    // 真的走一遍：第一次只记、多了才说、说过不再说；自己请求的由「已就绪」说
    let recent = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -3_600))
    func asked(_ id: Int, _ state: RequestStatus.State, _ hint: String? = nil) -> RequestStatus { RequestStatus(key: "movie-\\(id)-0", state: state, hintCode: hint) }
    func open(_ ids: [Int], mine: [RequestStatus] = []) -> [String] {
        NewTitles.posted = []
        RequestStore.shared.mine = mine
        NewTitles.settle(ids.map { movie($0, recent) })
        return NewTitles.posted
    }
    try? FileManager.default.createDirectory(at: DiskCache.dir, withIntermediateDirectories: true)
    NewTitles.requested([asked(7, .active)])
    same(open([1, 2]), [], "第一次只记下片库里有什么，不发（先问到了请求也一样）")
    same(open([1, 2, 3]), ["《片3》已上架，现在可以观看。"], "多了一部：说一声")
    same(open([1, 2, 3]), [], "说过了不再说")
    NewTitles.requested([asked(4, .active)])
    same(open([1, 2, 3, 4, 5]), ["《片5》已上架，现在可以观看。"], "以前请求的那部到了，「我的请求」这次还没取到：也不说两遍")
    same(open([1, 2, 3, 4, 5, 6, 7], mine: [asked(6, .done), asked(7, .failed, "nores")]), [], "「我的请求」里会说「已就绪」的，这里不说")
    NewTitles.requested([asked(8, .active)])
    NewTitles.requested([asked(8, .failed, "nores_end"), asked(9, .cancelled)])
    same(open([1, 2, 3, 4, 5, 6, 7, 8, 9]).count, 1, "请求没成、取消了的，后来片库自己有了：照说")
    NewTitles.wanted = false
    same(open([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]), [], "开关关着：只记不发")
    NewTitles.wanted = true
    same(open([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]), [], "再打开：只说打开以后来的")
    try? FileManager.default.removeItem(at: DiskCache.dir)
  `, `struct RequestStatus {
    enum State { case active, done, failed, cancelled }
    var key: String, state: State, hintCode: String?
${cut(req, 'static func key(src: String')}
}
enum Relative {
    static func date(_ s: String?) -> Date? {
        let f = ISO8601DateFormatter(), m = ISO8601DateFormatter()
        m.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return s.flatMap { m.date(from: $0) ?? f.date(from: $0) }
    }
}
enum DiskCache { static let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-new-titles-\\(UUID().uuidString)") }
@MainActor final class RequestStore { static let shared = RequestStore(); var mine: [RequestStatus] = [] }
enum NewTitles {
    nonisolated(unsafe) static var wanted = true
    nonisolated(unsafe) static var posted: [String] = []
    static func post(_ body: String, of new: [Item]) { posted.append(body) }
${(/static let window.*/.exec(nt) || [''])[0]}
    @MainActor static var noted: Set<String>?
${['struct Item:', 'static func fresh(', 'static func text(', 'static func requested(', 'private static func toldElsewhere(', 'private static func settle(', 'private struct Seen:', 'private static var file:',
    'private static func load()', 'private static func save('].map(m => (/settle|requested/.test(m) ? '@MainActor\n' : '') + cut(nt, m).replace(/private (static|struct)/, '$1')).join('\n')}
}`]);

  ok(/<key>BGTaskSchedulerPermittedIdentifiers<\/key>\s*<array>\s*<string>[^<]*\.requests<\/string>/.test(read('Cuven/Info.plist'))
    && /refreshTask: String = \(Bundle\.main\.object\(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers"\)/.test(req), '后台刷新的名字读包里写的（重签改了包名也对得上）');
  // 后台刷新：系统把 App 冷启动起来的那一次也要收得下结果；等片源的、开着新片通知的也接着排
  swift.push([null, `
    typealias S = RequestStatus
    func wake(_ list: [S]?, user: String? = nil, saved: String? = "u_1", on: Bool = false) async -> (RequestStore, Double?) {
        RequestAPI.answer = list
        UserDefaults.saved = saved
        NewTitles.wanted = on
        BGTaskScheduler.last = nil
        let s = RequestStore()
        s.user = user
        await s.handleBackgroundRefresh()
        return (s, BGTaskScheduler.last.map { ($0.timeIntervalSinceNow / 60).rounded() })
    }
    var (s, at) = await wake([S(stage: "copy", state: .active)])
    ok(s.mine.count == 1, "冷启动：问回来的不丢（通知在 apply 里发）")
    same(at, 15, "有在跑的：一刻钟后再看")
    (s, at) = await wake([S(stage: "failed", state: .failed, hintCode: "nores")])
    same(at, 240, "等片源的：说过会再次提醒，也接着看")
    (s, at) = await wake([S(stage: "queued", state: .active, resumes: Date(timeIntervalSinceNow: 5 * 86_400))])
    same(at, 240, "要等到以后哪一天的：不用一刻钟看一次")
    (s, at) = await wake([S(stage: "failed", state: .failed, hintCode: "nores_end"), S(stage: "done", state: .done)])
    same(at, nil, "都有结果了、新片通知关着：不再排")
    (s, at) = await wake([], on: true)
    ok(at == 240 && NewTitles.looked == 5, "开着新片上架通知：没有请求也接着排，每次都看一眼片库")
    (s, at) = await wake(nil)
    same(at, 240, "这一次没问成：过几个小时再看")
    (s, at) = await wake([S(stage: "copy", state: .active)], saved: nil, on: true)
    ok(s.mine.isEmpty && at == nil, "没登录：什么都不做")
  `, `struct RequestStatus: Sendable {
    enum State { case active, done, failed, cancelled }
    var stage: String, state: State, hintCode: String? = nil, resumes: Date? = nil
}
struct Down: Error {}
enum RequestAPI {
    nonisolated(unsafe) static var answer: [RequestStatus]?
    static func mine(user: String, etag: String?) async throws -> (items: [RequestStatus]?, etag: String?) {
        guard let answer else { throw Down() }
        return (answer, "t")
    }
}
final class UserDefaults: Sendable {
    static let standard = UserDefaults()
    nonisolated(unsafe) static var saved: String?
    func string(forKey: String) -> String? { Self.saved }
}
enum NewTitles {
    nonisolated(unsafe) static var wanted = false
    nonisolated(unsafe) static var looked = 0
    static func checkInBackground() async { looked += 1 }
}
final class BGAppRefreshTaskRequest { var earliestBeginDate: Date?; init(identifier: String) {} }
final class BGTaskScheduler: Sendable {
    static let shared = BGTaskScheduler()
    nonisolated(unsafe) static var last: Date?
    func submit(_ r: BGAppRefreshTaskRequest) throws { Self.last = r.earliestBeginDate }
}
@MainActor final class RequestStore {
    static let refreshTask = "t", userKey = "k"
    var items: [RequestStatus] = [], mine: [RequestStatus] = [], user: String?, etag: String?, refreshing = false, failures = 0
    func apply(_ list: [RequestStatus]) { items = list; mine = list }
${cut(req, 'var hasActive: Bool {')}
${cut(req, 'private var parked: Bool {')}
${cut(req, 'func refresh(user: String)')}
${cut(req, 'func scheduleBackgroundRefresh()')}
${cut(req, 'func handleBackgroundRefresh()')}
}`]);
}

// ── 重签的签名快到期：提前说，日期往后挪了不乱说 ─────────────────────
{
  const sg = code('Cuven/Core/SignatureExpiry.swift'), ws = code('Shared/WidgetShelf.swift');
  ok(/SignatureExpiry\.remind\(\)/.test(code('Cuven/App/CuvenApp.swift')), 'App 每次打开都重排那一条通知');
  ok(/if let end = SignatureExpiry\.soon\(\)/.test(code('Cuven/UI/AccountView.swift')), '「我的」页只在最后 48 小时出现那一行');
  swift.push([null, `
    let now = Date(timeIntervalSince1970: 1_798_000_000), h = 3600.0
    // embedded.mobileprovision：签名的二进制里包着一份 plist
    let plist = "<?xml version=\\"1.0\\" encoding=\\"UTF-8\\"?><plist version=\\"1.0\\"><dict><key>Entitlements</key><dict><key>g</key><array><string>x</string></array></dict><key>ExpirationDate</key><date>2026-12-29T10:05:33Z</date></dict></plist>"
    let file = Data([0x30, 0x82, 0x00, 0xff, 0x3c]) + Data(plist.utf8) + Data([0xa0, 0x82, 0x00])
    same(SignedEntitlements.plist(inProfile: file)?["ExpirationDate"] as? Date, Date(timeIntervalSince1970: 1_798_538_733), "到期的时刻读得出来")
    same((SignedEntitlements.plist(inProfile: file)?["Entitlements"] as? [String: Any])?["g"] as? [String], ["x"], "App Group 用的权限照样读得出来")
    ok(SignedEntitlements.plist(inProfile: Data([1, 2, 3])) == nil && SignatureExpiry.end == nil, "没有这份文件：没有到期这回事")
    same(SignatureExpiry.soon(now + 72 * h, now: now), nil, "还有三天：不说")
    same(SignatureExpiry.soon(now + 47 * h, now: now), now + 47 * h, "最后 48 小时：说")
    ok(SignatureExpiry.soon(now - h, now: now) == nil && SignatureExpiry.soon(nil, now: now) == nil, "日期过了还开得了（续过了）、没有日期：不说")
    ok(SignatureExpiry.selfRenewing(["ALTBundleIdentifier": "us.cuven.tv"])
      && SignatureExpiry.selfRenewing(["CFBundleURLTypes": [["CFBundleURLSchemes": ["cuven"]], ["CFBundleURLSchemes": ["sidestore-us.cuven.tv"]]]]), "AltStore / SideStore 装的认得出来")
    ok(!SignatureExpiry.selfRenewing(["CFBundleURLTypes": [["CFBundleURLSchemes": ["cuven"]]]]), "别的工具重签的照常说")
    let center = UNUserNotificationCenter.current()
    SignatureExpiry.remind(now + 7 * 24 * h, now: now)
    ok(center.pending.count == 1 && center.pending.values.first?.wait == 6 * 24 * h, "提前一天响一次")
    SignatureExpiry.remind(now + 9 * 24 * h, now: now)
    ok(center.pending.count == 1 && center.pending.values.first?.wait == 8 * 24 * h, "重签以后跟着新日期走，不会有两条")
    SignatureExpiry.remind(now + 20 * h, now: now)
    same(center.pending.count, 0, "只剩不到一天：不排（「我的」页已经在说）")
    SignatureExpiry.remind(now + 9 * 24 * h, now: now)
    SignatureExpiry.remind(nil, now: now)
    same(center.pending.count, 0, "换成没有这份文件的包：以前排的撤掉")
  `, `enum L10n {
    static let locale = Locale(identifier: "zh_CN")
    static func monthDay(_ d: Date) -> String { "12 月 29 日" }
    static func yearMonth(_ y: Int, _ m: Int) -> String { "\\(y) 年 \\(m) 月" }
}
final class UNUserNotificationCenter: @unchecked Sendable {
    static let shared = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { shared }
    var pending: [String: UNNotificationRequest] = [:]
    func add(_ r: UNNotificationRequest) { pending[r.id] = r }
    func removePendingNotificationRequests(withIdentifiers ids: [String]) { ids.forEach { pending[$0] = nil } }
}
enum UNNotificationSound { case \`default\` }
final class UNMutableNotificationContent { var title = "", body = "", threadIdentifier = "", sound: UNNotificationSound? }
struct UNTimeIntervalNotificationTrigger { var timeInterval: TimeInterval, repeats: Bool }
struct UNNotificationRequest {
    var id: String, wait: TimeInterval
    init(identifier: String, content: UNMutableNotificationContent, trigger: UNTimeIntervalNotificationTrigger) { id = identifier; wait = trigger.timeInterval }
}
enum SignedEntitlements {
${(/static func expiration\(\).*/.exec(ws) || [''])[0]}
${cut(ws, 'private static func provisioning()')}
${cut(ws, 'static func plist(inProfile')}
}
${cut(sg, 'enum SignatureExpiry {')}`]);
}

// ── 放不出来的要有人知道：频道全放不了、等太久自己关掉 ────────────────
{
  const lv = cut(code('Cuven/Core/Live.swift'), 'private func start(_ i: Int, _ mine: Int)');
  ok(/guard i < urls\.count else \{\s*if let c = current, [^\n]*online != false \{ Telemetry\.shared\.event\("live_fail", c\.id\) \}\s*state = \.failed/.test(lv)
    && !/count\(\.error\)|event\("error"/.test(lv), '频道的几条流都放不了：报频道编号，不算进影片的报错');
  swift.push([null, `
    @MainActor func close(after s: Double, playing: Bool = false, online: Bool? = true) -> [String] {
        Telemetry.shared.log = []
        NetworkAuto.shared.currentPath = online.map { NetworkAuto.P(online: $0) }
        let p = Player(tapAt: Date(timeIntervalSinceNow: -s), startedPlaying: playing)
        p.cancelLoading()
        ok(p.closed, "照样关得掉")
        return Telemetry.shared.log
    }
    same(close(after: 3), [], "点错了、几秒就关：不报")
    same(close(after: 12), ["count", "error"], "等了 8 秒以上没放出来：记一次、说一声")
    same(close(after: 12, online: nil), ["count", "error"], "网络情况还不知道：照报")
    same(close(after: 12, online: false), [], "手机自己没网：不报")
    same(close(after: 60, playing: true), [], "已经放起来了：不报")
    let pip = Player(tapAt: Date(), startedPlaying: false)
    pip.inPiP = true; pip.loadToken = 7; pip.beganPath = "新点的"; pip.current = .init(path: "小窗里的"); pip.player = .init(currentItem: 1)
    pip.cancelLoading()
    ok(pip.loadToken == 8 && !pip.closed, "画中画里点了取消：正在准备的那一部作废，过几秒不会自己放起来")
    ok(pip.beganAs == (nil, nil) && pip.turnNumber == 7, "说给别的设备听的也是小窗里这一部，不是取消了的那一集；遥控取消了的那一部的，管不到它")
    ok(pip.beganPath == "小窗里的" && pip.observed == 1 && pip.startedPlaying && TrackMemory.shared.keys == ["小窗里的"], "小窗里还是原来那一部，按得动；选过的音轨字幕也照它的")
    ok(PlayerSkip.shared.path == "小窗里的" && pip.trackWatch.on == nil, "「跳过片头」跟回小窗里这一部")
    (pip.aside, pip.external) = (("小窗里的", true, "它的片源", true, true, 9), false)
    pip.cancelLoading()
    ok(pip.external && pip.source == "它的片源" && pip.serverConvert && pip.bypassPrecache && pip.trackWatch.on == 9, "它是哪种、从哪儿来的换回来，换音轨字幕照旧记着")
    (pip.aside, pip.external) = (("别的", true, nil, false, false, nil), false)
    pip.cancelLoading()
    ok(!pip.external, "留着的不是小窗里这一部的不用")
  `, `@MainActor final class Telemetry {
    enum C { case error }
    static let shared = Telemetry()
    var log: [String] = []
    func count(_ c: C) { log.append("count") }
    func event(_ name: String, _ detail: String) { log.append(name) }
}
@MainActor final class NetworkAuto { struct P { var online: Bool }; static let shared = NetworkAuto(); var currentPath: P? }
@MainActor final class PlayerLoadingOverlay { static let shared = PlayerLoadingOverlay(); func hide() {} }
@MainActor final class VC { var presentingViewController: VC?; func dismiss(animated: Bool) {} }
@MainActor final class TrackMemory { static let shared = TrackMemory(); var keys: [String] = []; func begin(_ k: [String]) { keys = k } }
@MainActor final class PlayerSkip { static let shared = PlayerSkip(); var path: String?; func follow(_ p: Player.AV, item: Int, path n: String) { path = n } }
static func plog(_ s: String) {}
@MainActor final class Player {
    struct AV { var currentItem: Int? }
    final class Watch { var on: Int?; func follow(_ i: Int, _ p: Int) { on = p } }
    let trackWatch = Watch()
    var aside: (path: String, external: Bool, source: String?, convert: Bool, bypass: Bool, picks: Int?)?
    var source: String?, serverConvert = false, bypassPrecache = false
    struct Req { var path: String; var seriesPath: String? = nil; var episode: Int? = nil }
    var turnNumber = 6, beganAs: (series: String?, episode: Int?) = ("新点的那部剧", 4)
    var tapAt: Date, startedPlaying: Bool, closed = false, inPiP = false, controller: VC?, loadToken = 0
    var player: AV?, current: Req?, beganPath: String?, trackPicks: Int? = 1, observed: Int?, external = false
    func observe(_ i: Int) { observed = i }
    init(tapAt: Date, startedPlaying: Bool) { self.tapAt = tapAt; self.startedPlaying = startedPlaying }
    func closedByUser() { closed = true }
    func stopRecovery() {}
    func trackKeys(_ r: Req) -> [String] { [r.path] }
${cut(code('Cuven/Core/Player.swift'), 'private func cancelLoading()').replace('private func', 'func')}
}`]);
}

// ── 按块分开放的那几份（tests/ios/*.mjs）：每份 export default ({ ROOT, read, code, cut, ok, swift }) => { … } ──
{
  const dir = path.join(path.dirname(fileURLToPath(import.meta.url)), 'ios'), only = process.env.ONLY;
  if (only) swift.length = 0;
  for (const f of fs.existsSync(dir) ? fs.readdirSync(dir).filter(f => f.endsWith('.mjs') && (!only || f === only + '.mjs')).sort() : [])
    (await import(path.join(dir, f))).default({ ROOT, read, code, cut, ok, swift });
}

// ── 把能单独编的那几个文件编出来跑一遍 ─────────────────────────────
{
  const cc = [process.env.SWIFTC, 'swiftc'].filter(Boolean).find(c => spawnSync(c, ['--version']).status === 0);
  if (!cc) console.log('· 没有 swiftc：跳过要编的 ' + swift.length + ' 组');
  else {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-ios-'));
    const main = path.join(dir, 'main.swift'), top = path.join(dir, 'top.swift'), bin = path.join(dir, 't');
    // 几组要同一样东西的只放一份
    fs.writeFileSync(top, ['import Foundation', ...new Set(swift.map(t => t[3]).filter(Boolean))].join('\n') + '\n');
    fs.writeFileSync(main, `import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
nonisolated(unsafe) var pass = 0
nonisolated(unsafe) var fail = 0
func ok(_ c: Bool, _ n: String) { if c { pass += 1 } else { fail += 1; print("✗", n) } }
func same<T: Equatable>(_ a: T, _ b: T, _ n: String) { ok(a == b, a == b ? n : "\\(n)：要 \\(b)，得到 \\(a)") }
/// 界面文案：测试里不查英文表
func L(_ s: String) -> String { s }
func L(_ s: String, _ context: String) -> String { s }
${swift.map(([, body, top], i) => `enum T${i} {\n${top || ''}\n@MainActor static func run() async {${body}}\n}\nawait T${i}.run()`).join('\n')}
print("swift \\(pass) \\(fail)")
`);
    const files = [...new Set(swift.flatMap(([f]) => f || []))].map(f => path.join(ROOT, 'ios', f)).filter(f => fs.existsSync(f));
    const c = spawnSync(cc, ['-swift-version', '5', '-o', bin, main, top, ...files], { encoding: 'utf8' });
    // 一样的错只列一次：少一个替身，常常一口气报几十处
    const errors = [...new Set(((c.stderr || '') + (c.stdout || '')).split('\n').map(l => l.match(/^[^ ].*?(\w+\.swift):\d+:\d+: error: (.*)/)).filter(Boolean).map(m => `${m[1]} ${m[2]}`))];
    ok(c.status === 0, '能单独编的那几个文件编得过', errors.join('\n') || c.stderr);
    if (c.status === 0) {
      const r = spawnSync(bin, { encoding: 'utf8' });
      const m = /swift (\d+) (\d+)/.exec(r.stdout || '');
      process.stdout.write((r.stdout || '').replace(/swift \d+ \d+\n/, ''));
      ok(!!m, '跑得完', r.stderr);
      if (m) { pass += +m[1]; fail += +m[2]; }
    }
    if (process.env.KEEP) console.log('· 编的那一份留在 ' + dir);
    else fs.rmSync(dir, { recursive: true, force: true });
  }
}

console.log(`ios: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
