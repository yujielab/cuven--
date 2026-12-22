// 请求添加：失败过一天的、就绪后又没了的能再请求；点哪一季开哪一季；别人的请求不变回去；片库里别的季能请求
export default ({ code, cut, ok, swift }) => {
  const rq = code('Cuven/Core/Requests.swift'), view = code('Cuven/UI/RequestViews.swift'), web = code('Cuven/UI/WebDetail.swift');
  const plain = s => s.replace(/@ObservationIgnored /g, '').replace(/private\(set\) /g, '');
  const store = cut(rq, 'final class RequestStore {');

  ok(/let status = raw\?\.closed == true \? nil : raw/.test(view), '请求页：取消了的、失败过了一天的当没请求过，按钮回到「请求添加」');
  ok(/RequestAPI\.detail\(CatalogTitle\(kind: \.tv, id: id/.test(web) && /L\("请求其他季"\)/.test(web), '剧集页：片库里没有的季有地方请求');

  // 停在哪一季：自己点的 → 点进来时说的 → 服务器挑的
  const key = /private var seasonKey: Int \{[^\n]*\}/.exec(view);
  ok(!!key, '请求页：看的是哪一季');
  swift.push([null, `
    func at(_ mine: Int, _ asked: Int, _ newest: Int?, tv: Bool = true) -> Int {
        Page(title: CatalogTitle(kind: tv ? .tv : .movie, id: 1, title: "", year: "", season: asked), season: mine, detail: newest.map { .init(season: $0) }).seasonKey
    }
    same(at(0, 2, 5), 2, "从请求中心第 2 季那一条点进来：停在第 2 季，不是最新的第 5 季")
    same(at(4, 2, 5), 4, "又点了第 4 季：听人的")
    same(at(0, 0, 5), 5, "从目录点进来：停在最新的一季")
    same(at(0, 0, nil), 0, "还没问到")
    same(at(3, 2, 1, tv: false), 0, "电影没有季")

    // 片库里没有的季
    func want(_ all: [Int], _ have: Set<Int>) -> [Int] { all.filter { $0 > 0 && !have.contains($0) }.sorted() }
    same(want([1, 2, 3, 0], [1]), [2, 3], "特别篇不算、已有的不算")
  `, `${cut(rq, 'struct CatalogTitle: Hashable, Sendable {')}
struct Page { struct D { var season: Int }
    var title: CatalogTitle, season: Int, detail: D?
    ${(key || [''])[0].replace('private ', '')} }`]);

  // 状态：真的那个结构体，从服务器的 JSON 解出来
  const status = cut(rq, 'struct RequestStatus: Decodable').replace('c.looseString(.year)', '((try? c.decode(String.self, forKey: .year)) ?? "")');
  swift.push([null, `
    let now = Date().timeIntervalSince1970 * 1000, h = 3_600_000.0
    func r(_ id: Int, _ tmdb: Int, _ state: String, ago hours: Double, hint: String? = nil, src: String = "movie", season: Int = 0) -> RequestStatus {
        var o: [String: Any] = ["id": id, "src": src, "tmdb": tmdb, "season": season, "title": "片\\(tmdb)", "state": state, "stage": state, "updated": now - hours * h]
        if let hint { o["hintCode"] = hint }
        return try! JSONDecoder().decode(RequestStatus.self, from: JSONSerialization.data(withJSONObject: o))
    }
    // 没能添加的：过了一天当没请求过（一天内服务器不收第二次）；服务器自己会接着找的不算
    ok(!r(1, 1, "failed", ago: 2).closed, "刚失败两小时：照旧说没能添加")
    ok(!r(1, 1, "failed", ago: 24).closed, "正好一天：服务器可能还不收，再等等")
    ok(r(1, 1, "failed", ago: 25).closed, "过了一天：能重新请求")
    ok(!r(1, 1, "failed", ago: 100, hint: "nores").closed, "没有片源、服务器自己会加的：不叫人再请求")
    ok(r(1, 1, "failed", ago: 100, hint: "nores_end").closed, "没有片源、服务器不再找了的：能重新请求")
    ok(!r(1, 1, "active", ago: 100).closed && !r(1, 1, "done", ago: 100).closed && r(1, 1, "cancelled", ago: 0).closed, "进行中、已就绪的不算；取消了的算")

    // 就绪过、片库里又没有了的
    let s = RequestStore()
    let old = r(4, 1613798, "done", ago: 100)
    same(s.shown(old).state, .done, "片库还没取全：说不准，照旧写已就绪")
    s.shelf = .init(keys: ["movie-7-0"], at: now)
    same(s.shown(old).state, .cancelled, "片库里已经没有了：能重新请求"); ok(s.shown(old).missing, "请求中心写「已不在片库」")
    same(s.shown(r(5, 9, "done", ago: 30)).state, .done, "刚就绪一天多：片库可能还没列出来，不算")
    same(s.shown(r(6, 7, "done", ago: 100)).state, .done, "片库里有：已就绪")
    s.wrong = ["movie-7-0"]
    same(s.shown(r(6, 7, "done", ago: 100)).state, .cancelled, "下错了的照旧能重新请求"); ok(!s.shown(r(6, 7, "done", ago: 100)).missing, "下错了的不写「已不在片库」")
    same(s.shown(r(8, 1613798, "active", ago: 100)).state, .active, "正在走的不管")
    s.shelf = .init(keys: ["tv-312493-2"], at: now)
    same(s.shown(r(9, 312493, "done", ago: 100, src: "tv", season: 1)).state, .cancelled, "剧集按季算：只有第 2 季，第 1 季能再请求")

    // 「我的请求」回来时，详情页正看着的别人的请求留着
    let m = RequestStore()
    m.merge(r(50, 500, "active", ago: 1))                                   // 别人的，详情页带回来的
    m.apply([r(60, 600, "active", ago: 1)])
    ok(m.status(src: "movie", id: 500, season: 0)?.state == .active, "别人正在走的那一条还在（以前变回「上滑请求添加」）")
    same(m.mine.map(\\.id), [60], "请求中心只有自己的")
    m.apply([r(60, 600, "done", ago: 0)])
    same(m.status(src: "movie", id: 600, season: 0)?.state, .done, "自己的照样更新")
    m.apply([])
    ok(m.status(src: "movie", id: 600, season: 0) == nil, "自己的在服务器上没了：这边也拿掉"); ok(m.status(src: "movie", id: 500, season: 0) != nil, "别人的还在")
    ok(m.items.filter { $0.id == 500 }.count <= 1, "不重复")
    m.merge(r(70, 700, "active", ago: 1)); same(m.hasActive, false, "别人的不让我的轮询变快")
    ok(s.status(src: "movie", id: 1, season: 0) == nil, "没请求过的没有")
  `, `
${cut(rq, 'struct CatalogTitle: Hashable, Sendable {')}
${status}
struct RequestFlowInfo {}
enum DeepLink { enum Destination { case title(CatalogTitle), requests, home } }
@MainActor enum RequestNotice { static func post(id: Int, body: String, open: DeepLink.Destination = .requests) {} }
@MainActor enum NewTitles { static func requested(_ l: [RequestStatus]) {} }
@MainActor final class RequestBasket { static let shared = RequestBasket(); func dropSubmitted(_ l: [RequestStatus]) {} }
@MainActor ${plain(`final class RequestStore {
    var items: [RequestStatus] = [], mine: [RequestStatus] = [], wrong: Set<String> = [], shelf: Shelf?, seen: [Int: String] = [:]
    static let seenKey = "x"
    func refreshLibraryAfterRelease() {}
    struct Shelf { var keys: Set<String>; var at: Double }
    var hasActive: Bool { mine.contains { $0.state == .active && $0.stage != "release" } }
` + ['func shown(_ s: RequestStatus)', 'private func left(_ s: RequestStatus)', 'func status(src: String', 'func merge(_ incoming', 'private static func newer(', 'private func apply(', 'private func notifyIfChanged(']
      .map(k => cut(store, k)).join('\n').replace(/private (static )?func apply/, 'func apply').replace(/UserDefaults\.standard\.set\([^\n]*/, ''))}
}`]);
  ok(/var hasActive: Bool \{ mine\.contains/.test(store), '轮询快慢只看自己的请求');
};
