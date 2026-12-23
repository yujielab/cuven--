import Foundation
import Observation

/// 朋友分享来的一份：一部电影，或者一季剧。对方服务器的地址、账户、令牌这边都没有，只知道影片叫什么、有哪几个文件
struct ExternalGift: Codable, Identifiable, Equatable, Sendable {
    struct Film: Codable, Equatable, Sendable {
        /// 电影的路径，或者一季的路径（ExternalPath）
        var path: String
        var title: String
        var original: String?
        var year: Int?
        var tmdb: Int?
        var overview: String?
        var poster: String?
    }

    var id: String
    /// 在哪台服务器上。同一台服务器的编号人人一样：自己也加过它的，就用自己的账户放
    var server: String
    var kind: ExternalKind
    /// 谁分享的；TA 没有名字的是 nil
    var by: String?
    var film: Film
    var items: [ExternalDesk.Item]
    /// 有效期几天（0 = 永久）、到什么时候（毫秒）
    var days = 0
    var expires: Double?
    /// 头一次在这台设备上收到是什么时候（秒）
    var at = 0.0
    /// 自己分享出去的那一份（点开了自己的链接）
    var own = false
    /// 链接里的钥匙：发起一起看、转给别人时要。不存在本机，每次问的时候云端会给
    var key: String?

    private enum CodingKeys: String, CodingKey { case id, server, kind, by, film, items, days, expires, at, own }

    var isOver: Bool { expires.map { $0 <= Date().timeIntervalSince1970 * 1000 } ?? false }
    var name: String { by ?? L("朋友") }

    /// 里面有没有它：影片、某一集、这一季，和整部剧
    func holds(_ path: String) -> Bool {
        if film.path == path || items.contains(where: { $0.path == path }) { return true }
        guard let p = ExternalPath.tv(path), p.season == nil, let t = ExternalPath.tv(film.path) else { return false }
        return t.server == p.server && t.show == p.show
    }

    /// 里面有哪些，照分集列表的样子和先后
    var files: [EpisodeFile] {
        guard let l = Self.shelves([self]).first?.catalog.shows.first?.seasons.first?.episodes else {
            return items.map { EpisodeFile(ep: nil, path: $0.path, name: $0.name, size: $0.size) }
        }
        return l.map { EpisodeFile(ep: $0.number, path: ExternalPath.file(server, $0.file.key), name: $0.file.name, size: $0.file.size, last: $0.last, label: $0.label, runtime: $0.runtime) }
    }

    /// 房间服务回的样子（GET /v1/share）。只有编号的：停止分享了、过期了（gone），或者这会儿问不到
    struct Wire: Decodable {
        struct Person: Decodable { var name: String? }
        var id: String
        var gone: String?
        var ticket: String?
        fileprivate var server: String?, kind: String?, by: Person?, film: Film?, items: [ExternalDesk.Item]?, days: Int?, expires: Double?, own: Bool?, key: String?

        /// 路径不在说好的那台服务器上的不要
        func gift(at: Double) -> ExternalGift? {
            guard let server, server.count == 8, let k = kind.flatMap(ExternalKind.init), k.isMediaServer, let film, let items, ExternalPath.server(of: film.path) == server else { return nil }
            let list = items.filter { ExternalPath.server(of: $0.path) == server && ExternalPath.tv($0.path) == nil }
            guard !list.isEmpty, !film.title.isEmpty else { return nil }
            // 没有名字的账户，房间服务写的是「朋友」
            let who = by?.name.flatMap { $0.isEmpty || $0 == "朋友" ? nil : $0 }
            var g = ExternalGift(id: id, server: server, kind: k, by: who, film: film, items: list, days: days ?? 0, expires: expires, at: at, own: own ?? false)
            g.key = key
            return g
        }
    }

    /// 几份并成一台台「服务器」的清单，和自己加的服务器一样进片库。名字写分享的人；同一台服务器上有几个人分享过的写最近的那个
    static func shelves(_ gifts: [ExternalGift]) -> [(server: ExternalServer, catalog: ExternalCatalog)] {
        var order: [String] = [], by: [String: (server: ExternalServer, catalog: ExternalCatalog)] = [:]
        for g in gifts {
            if by[g.server] == nil {
                order.append(g.server)
                by[g.server] = (ExternalServer(id: g.server, kind: g.kind, name: g.name, base: "", username: "", added: Date(timeIntervalSince1970: g.at)), ExternalCatalog())
            }
            g.fill(&by[g.server]!.catalog)
        }
        return order.compactMap { by[$0] }
    }

    private func fill(_ c: inout ExternalCatalog) {
        let since = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: at)), art = film.poster.map { ExternalImages(poster: $0) }
        func file(_ i: ExternalDesk.Item) -> ExternalFile {
            let key = ExternalPath.split(i.path)?.rest ?? "", ids = key.split(separator: "~", maxSplits: 1).map(String.init)
            return ExternalFile(key: key, name: i.name, size: i.size, container: i.container, item: ids.first, source: ids.count > 1 ? ids[1] : nil)
        }
        guard let t = ExternalPath.tv(film.path) else {
            let key = ExternalPath.split(film.path)?.rest ?? "", files = items.map(file)
            // 两个人分享过同一部：几个版本并在一起
            if let n = c.movies.firstIndex(where: { $0.key == key }) {
                c.movies[n].files += files.filter { f in !c.movies[n].files.contains { $0.key == f.key } }
            } else {
                c.movies.append(ExternalMovie(key: key, title: film.title, original: film.original, year: film.year, tmdb: film.tmdb, overview: film.overview,
                                              runtime: items.first?.duration.map { max(1, Int($0 / 60)) }, images: art, added: since, files: files))
            }
            return
        }
        guard let number = t.season else { return }
        var list: [ExternalEpisode] = []
        for (n, i) in items.enumerated() {
            // 没写集号的排在后面（同 ExternalEpisode.number）
            let read = i.ep ?? (i.label == nil ? ExternalNaming.parse(i.name).episode : nil), title = i.title.flatMap { $0.isEmpty ? nil : $0 }
            list.append(ExternalEpisode(number: read ?? 1001 + n, name: title, runtime: i.duration.map { max(1, Int($0 / 60)) }, file: file(i), last: i.last,
                                        label: i.label ?? (read == nil ? title ?? i.name : nil)))
        }
        var season = ExternalSeason(number: number, added: since, count: 0, episodes: [])
        if let s = c.shows.firstIndex(where: { $0.key == t.show }) {
            if let had = c.shows[s].seasons.first(where: { $0.number == number }) { season = had }
            season.merge(list)
            c.shows[s].seasons = (c.shows[s].seasons.filter { $0.number != number } + [season]).sorted { $0.number < $1.number }
        } else {
            season.merge(list)
            c.shows.append(ExternalShow(key: t.show, title: film.title, original: film.original, year: film.year, tmdb: film.tmdb, overview: film.overview,
                                        images: art, added: since, seasons: [season]))
        }
    }
}

private extension ExternalSeason {
    mutating func merge(_ more: [ExternalEpisode]) {
        episodes = (episodes + more.filter { e in !episodes.contains { $0.file.key == e.file.key } }).sorted { ($0.number, $0.file.name) < ($1.number, $1.file.name) }
        count = episodes.count
    }
}

/// 收到过的分享：打开链接、进了放着它的房间就收进来，分享有效期内和自己服务器上的一样用——在片库里、「继续观看」里、小组件里。
///
/// · 收到过哪几份记在 Cuven 云端（跟着账户走），这里存一份清单，一打开先用它；票只在内存里，要放的时候现换。
/// · 过期了的先藏起来，对方改了有效期又会出来；停止分享了的、自己不要了的就没有了。
/// · 自己也加了那台服务器的，用自己的，不另外列（ExternalStore.shelve）
@MainActor
@Observable
final class ExternalGifts {
    static let shared = ExternalGifts()

    enum Trouble: Error, Equatable {
        case gone(expired: Bool), full, busy, offline

        var text: String {
            switch self {
            case .gone(let expired): return ExternalError.lent(expired: expired).message
            case .full: return L("打开这个分享的人太多了。")
            case .busy: return L("尝试次数过多。请过几分钟再试。")
            case .offline: return L("无法打开这个分享。请检查网络连接后重试。")
            }
        }
    }

    /// 新的在前。过期了的也在里面
    private(set) var list: [ExternalGift] = []
    @ObservationIgnored let desk = ExternalDesk()
    /// 发请求的（测试里换成假的）
    @ObservationIgnored var send: (_ user: String, _ method: String, _ path: String, _ body: Data?) async -> (Int, Data) = ExternalCloudAPI.send

    private struct Kept: Codable {
        var user = ""
        var list: [ExternalGift] = []
        /// 上次全部问一遍是什么时候；到什么时候以前不自己去问（秒）
        var asked = 0.0
        var quiet = 0.0
        /// 不要了的，还没告诉云端
        var left: [String] = []
    }

    @ObservationIgnored private var kept = Kept()
    @ObservationIgnored private var user: String?
    /// 换了人加一：手上那一个请求回来就不算了
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var asking: Task<Bool, Never>?
    @ObservationIgnored private var opening: [String: Task<ExternalGift, Error>] = [:]
    @ObservationIgnored private var renewing: [String: Task<ExternalLoan.Renewed, Never>] = [:]
    /// 停止分享了的那几份里有哪些：正放着、再点开的，说得出是为什么
    @ObservationIgnored private var ended = Set<String>()
    /// 手上的票各是什么时候拿的
    @ObservationIgnored private var stamped: [String: Date] = [:]
    /// 还有效的，换成一台台服务器的样子
    @ObservationIgnored private(set) var shelves: [(server: ExternalServer, catalog: ExternalCatalog)] = []

    private static let file = "external-gifts.json"

    private init() {}

    // MARK: 谁登录着（ExternalStore 叫）

    /// 先用存着的，过一会儿再问云端
    func begin(_ uid: String) {
        stop()
        user = uid
        kept = DiskCache.load(Kept.self, Self.file).flatMap { $0.user == uid ? $0 : nil } ?? Kept(user: uid)
        list = kept.list
        shelves = ExternalGift.shelves(list.filter { !$0.isOver })
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            refresh()
        }
    }

    func signedOut() {
        stop()
        DiskCache.remove(Self.file)
    }

    private func stop() {
        epoch += 1
        asking?.cancel()
        for j in opening.values { j.cancel() }
        for j in renewing.values { j.cancel() }
        (asking, opening, renewing, user, list, shelves, kept) = (nil, [:], [:], nil, [], [], Kept())
        (stamped, ended) = ([:], [])
        desk.clear()
    }

    private func save() {
        guard user != nil else { return }
        kept.list = list.filter { !$0.own }
        DiskCache.save(kept, Self.file)
    }

    /// 清掉缓存以后：手上的再存一份
    func cachesCleared() { if !list.isEmpty || !kept.left.isEmpty { save() } }

    /// 名单变了、有的到期了：片库跟着变
    private func settle() async {
        save()
        await tick()
    }

    private func tick() async {
        let now = ExternalGift.shelves(list.filter { !$0.isOver })
        guard now.map(\.server) != shelves.map(\.server) || now.map(\.catalog) != shelves.map(\.catalog) else { return }
        shelves = now
        await ExternalStore.shared.shelve()
        ExternalStore.shared.ask()
    }

    // MARK: 有哪些

    func catalog(_ server: String) -> ExternalCatalog? { shelves.first { $0.server.id == server }?.catalog }

    /// 谁分享的（详情页的版本菜单）
    func name(_ server: String) -> String? { shelves.first { $0.server.id == server }?.server.name }

    /// 有效的哪一份里有它
    func gift(of path: String) -> ExternalGift? { list.first { !$0.isOver && $0.holds(path) } }

    /// 收到过它：过期了的、刚停止分享了的也算
    func knows(_ path: String) -> Bool { ended.contains(path) || list.contains { $0.holds(path) } }

    // MARK: 问云端

    /// 到时候了就全部问一遍：有的一小时一次；没有的一天一次（也许在别的设备上打开过）。pulled：人下拉的
    func refresh(force: Bool = false, pulled: Bool = false) {
        guard user != nil, !DemoData.enabled else { return }
        let now = Date().timeIntervalSince1970, some = list.contains { !$0.own } || !kept.left.isEmpty
        guard force || now >= kept.quiet && now - kept.asked >= (!some ? 86_400 : pulled ? 60 : 3_600) else {
            Task { await tick() }
            return
        }
        Task { await ask() }
    }

    /// 正在问的等那一遍。回问成没有
    @discardableResult
    func ask() async -> Bool {
        if let asking { return await asking.value }
        guard let uid = user, !DemoData.enabled else { return false }
        let mine = epoch, job = Task { await self.round(uid, mine) }
        asking = job
        let ok = await job.value
        if asking == job { asking = nil }
        return ok
    }

    private struct Answer: Decodable { var shares: [ExternalGift.Wire]?; var share: ExternalGift.Wire?; var error: String?; var expired: Bool? }

    private func round(_ uid: String, _ mine: Int) async -> Bool {
        let t0 = Date().timeIntervalSince1970
        for id in kept.left {
            let (code, _) = await send(uid, "DELETE", "/v1/share/\(id)", nil)
            guard mine == epoch else { return false }
            guard (200..<300).contains(code) || code == 404 else { return rest(code) }
            kept.left.removeAll { $0 == id }
        }
        let (code, d) = await send(uid, "GET", "/v1/share?d=" + ExternalCloudAPI.device, nil)
        guard mine == epoch else { return false }
        guard code == 200, let all = (try? JSONDecoder().decode(Answer.self, from: d))?.shares else { return rest(code) }
        kept.asked = t0
        kept.quiet = 0
        let had = Dictionary(list.map { ($0.id, $0) }) { a, _ in a }
        // 自己的那一份、问着的这会儿里刚打开的，回来的里面没有
        var next = list.filter { g in g.own || g.at >= t0 && !all.contains { $0.id == g.id } }
        for w in all where !kept.left.contains(w.id) {
            if let g = w.gift(at: had[w.id]?.at ?? t0) {
                next.removeAll { $0.id == g.id }
                next.append(g)
            } else if var g = had[w.id], !g.own, w.gone != "stopped" {
                if w.gone != nil, !g.isOver { g.expires = t0 * 1000 }
                next.append(g)
            }
        }
        for w in all.reversed() {
            if let t = w.ticket, let g = next.first(where: { $0.id == w.id }) { take(g, t) } else if w.gone != nil { desk.drop(w.id) }
        }
        for (id, g) in had where !next.contains(where: { $0.id == id }) {
            desk.drop(id)
            ended.formUnion(g.items.map(\.path))
        }
        if next != list { list = next }
        await settle()
        return true
    }

    private func take(_ g: ExternalGift, _ ticket: String) {
        desk.put(g.id, ticket: ticket, items: g.items)
        stamped[g.id] = Date()
    }

    /// 后台没上线、连不上：歇一阵
    private func rest(_ code: Int) -> Bool {
        kept.quiet = Date().timeIntervalSince1970 + (code == 404 || code == 503 ? 6 * 3_600 : 600)
        save()
        return false
    }

    /// 打开一份：点开了链接，或者进了放着它的房间。成了就收进来
    @discardableResult
    func open(_ key: String) async throws -> ExternalGift {
        if let job = opening[key] { return try await job.value }
        guard let uid = user, !DemoData.enabled else { throw Trouble.offline }
        let mine = epoch, job = Task { try await self.fetch(key, uid, mine) }
        opening[key] = job
        defer { if opening[key] == job { opening[key] = nil } }
        return try await job.value
    }

    private func fetch(_ key: String, _ uid: String, _ mine: Int) async throws -> ExternalGift {
        let (code, d) = await send(uid, "GET", "/v1/share?key=\(key)&d=" + ExternalCloudAPI.device, nil), a = try? JSONDecoder().decode(Answer.self, from: d)
        guard mine == epoch else { throw Trouble.offline }
        if code == 200, let w = a?.share, let t = w.ticket, let g = w.gift(at: list.first(where: { $0.id == w.id })?.at ?? Date().timeIntervalSince1970) {
            take(g, t)
            ended.subtract(g.items.map(\.path))
            kept.left.removeAll { $0 == g.id }
            if let i = list.firstIndex(where: { $0.id == g.id }) { list[i] = g } else { list.insert(g, at: 0) }
            await settle()
            return g
        }
        switch code {
        case 410:
            let e = a?.expired == true
            if let old = list.first(where: { $0.key == key }) { await lost(old.id, expired: e) }
            // 链接上的钥匙和手上记着的不是同一把（云端每次给的都不一样）：对不上是哪一份，全部问一遍
            else if list.contains(where: { !$0.own }) { Task { await ask() } }
            throw Trouble.gone(expired: e)
        case 403 where a?.error == "share_full": throw Trouble.full
        case 429: throw Trouble.busy
        default: throw Trouble.offline
        }
    }

    /// 没得放了：过期的留着，停止分享了的拿掉
    private func lost(_ id: String, expired: Bool) async {
        desk.drop(id)
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        if !expired { ended.formUnion(list.remove(at: i).items.map(\.path)) } else if !list[i].isOver { list[i].expires = Date().timeIntervalSince1970 * 1000 }
        await settle()
    }

    /// 票不认了：换一张（ExternalLoan 叫）。几个请求一起来的只换一次
    func renew(_ id: String) async -> ExternalLoan.Renewed {
        if let job = renewing[id] { return await job.value }
        let job = Task { await self.again(id) }
        renewing[id] = job
        let r = await job.value
        if renewing[id] == job { renewing[id] = nil }
        return r
    }

    private func again(_ id: String) async -> ExternalLoan.Renewed {
        if let key = list.first(where: { $0.id == id })?.key {
            do {
                _ = try await open(key)
                return .fresh
            } catch Trouble.gone(let expired) { return .gone(expired: expired) } catch { return .offline }
        }
        let t0 = Date()
        // 头一遍等到的，可能是早先开始问的
        for _ in 0..<2 {
            guard await ask() else { return .offline }
            if let at = stamped[id], at >= t0 { return .fresh }
            guard let g = list.first(where: { $0.id == id }) else { return .gone(expired: false) }
            if g.isOver { return .gone(expired: true) }
        }
        return .offline
    }

    /// 要放它了：手上有票就用，没有的去换。回清单里的那一条
    func ready(_ path: String) async throws -> ExternalDesk.Item {
        if let i = desk.item(path) { return i }
        var why = ExternalError.lent(expired: false)
        // 过期了的也问一次：对方可能刚改了有效期
        for g in list where g.items.contains(where: { $0.path == path }) {
            switch await renew(g.id) {
            case .fresh: if let i = desk.item(path) { return i }
            case .gone(let expired): why = .lent(expired: expired)
            case .offline: throw Task.isCancelled ? ExternalError.cancelled : ExternalError.unreachable
            }
        }
        throw why
    }

    /// 不要了：从这台设备上拿掉，再告诉云端（没网的下次再说）
    func remove(_ id: String) {
        guard let g = list.first(where: { $0.id == id }) else { return }
        list.removeAll { $0.id == id }
        desk.drop(id)
        if !g.own { kept.left.append(id) }
        Task {
            await settle()
            await ask()
        }
    }
}
