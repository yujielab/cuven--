import Foundation
import Observation

/// 把自己服务器（Emby / Jellyfin；WebDAV 不做）上的影片分享给朋友。
///
/// 用户要求 2026-12-23「由分享人自行决定是否撤回分享令牌，令牌永久保存在Cuven云供用户分发，默认…5天有效期允许用户调整期限5天/7天/30天/永久」：
/// 分享存在 Cuven 云端，链接可以反复发；一起看结束不会跟着没有，停不停、多久有效都由分享的人决定。
///
/// 分享的人：一部电影、一季剧的清单交给云端；云端没有能用的登录时，在自己的服务器上另外登录一次（设备「Cuven Max Cloud」），把那个令牌交给它，
/// 由它去取影片、转给朋友。朋友看不到地址、账户、令牌；没同意过（ExternalCloud.consent）不交。
/// 停止分享、移除服务器、关掉云端时，云端把令牌登出；这边也登出一次兜底。
///
/// 收到分享的人：见 ExternalGift。自己也有这台服务器、连得上的，照自己的账户放；没有的从房间服务取（ExternalLoan）
@MainActor
@Observable
final class ExternalShare {
    static let shared = ExternalShare()

    /// 说给人听的一句
    struct Trouble: Error, Equatable { var text: String }

    /// 有效期可以选哪几种（天），默认头一种；0 是永久
    nonisolated static let terms = [5, 7, 30, 0]

    /// 自己分享出去的一份
    struct Sent: Decodable, Identifiable, Equatable, Sendable {
        var id: String
        /// 发给朋友的链接。同一份的每次给的不一样，都能用
        var url: String
        var server: String
        var film: ExternalGift.Film
        var days: Int
        /// 到什么时候（毫秒）；永久的是 nil
        var expires: Double?
        var created: Double
        /// 打开过的人
        var people: [String]
        /// 服务器不认分享用的那个登录了：重新登录以前，朋友放不了
        var relogin: Bool?

        var isOver: Bool { expires.map { $0 <= Date().timeIntervalSince1970 * 1000 } ?? false }
        var key: String? { URLComponents(string: url)?.queryItems?.first { $0.name == "key" }?.value }
    }

    /// 新的在前。还没问到过的是 nil
    private(set) var sent: [Sent]?

    /// 发请求的（测试里换成假的）
    @ObservationIgnored var send: (_ user: String, _ method: String, _ path: String, _ body: Data?) async -> (Int, Data) = ExternalCloudAPI.send

    /// 房间里放着的那一份
    private struct Room {
        var id: String
        var key: String
        /// 里面有哪些，照分集列表的先后。自己刚交的马上就知道，别的打开了才知道
        var files: [EpisodeFile] = []
        var job: Task<ExternalGift, Error>?
    }
    @ObservationIgnored private var room: Room?
    /// 房间放着的那一份停止分享了。是自己停的：换集时不能又悄悄分享出去
    @ObservationIgnored private(set) var isStopped = false
    /// 自己交过的那几份里各有哪些
    @ObservationIgnored private var handed: [String: [EpisodeFile]] = [:]
    /// 取分享来的影片的出口
    @ObservationIgnored private var http: ExternalHTTP?
    /// 自己也有、刚才连不上的服务器：朋友分享过的先从分享里放，不一遍遍试
    @ObservationIgnored private var lean: [String: Date] = [:]
    /// 正从分享里放着的
    @ObservationIgnored private var borrowed = Set<String>()
    /// 重新登录过的：一小时里不再来
    @ObservationIgnored private var relogged: [String: Date] = [:]

    private init() {}

    private var store: ExternalStore { .shared }
    private var gifts: ExternalGifts { .shared }

    /// 换了人（ExternalStore 叫）
    func close() {
        http?.shutdown()
        (http, room, sent) = (nil, nil, nil)
        (handed, lean, borrowed, relogged) = ([:], [:], [], [:])
    }

    // MARK: 能不能分享、能不能一起看

    /// 详情页有没有「一起看」：片库里有同一部的照老办法；自己服务器上的，要是 Emby / Jellyfin 上的电影、剧集；朋友分享来的也行
    func invites(_ v: Video, _ model: AppModel) -> Bool {
        !v.isExternal || isGift(v.path) || lends(v.path, series: nil) || model.versions(of: v).contains { !$0.isExternal }
    }

    func invites(_ s: Series, _ model: AppModel) -> Bool {
        !s.isExternal || isGift(s.path) || store.server(ExternalPath.server(of: s.path)).map { $0.kind.isMediaServer && $0.kind.joinsCloud } == true || model.sources(of: s).contains { !$0.isExternal }
    }

    /// 这一部能不能分享出去：在自己的 Emby / Jellyfin 上，云端连得上那台服务器
    func shares(_ path: String, series: String?) -> Bool {
        lends(path, series: series) && store.server(ExternalPath.server(of: path)).map { Self.line($0) != nil && $0.serverId?.isEmpty == false } == true
    }

    /// 家庭视频、音乐视频，光盘的文件夹和镜像不行；不知道是什么的也不行
    private func lends(_ path: String, series: String?) -> Bool {
        guard let (id, key) = ExternalPath.split(path), let s = store.server(id), s.kind.isMediaServer, s.kind.joinsCloud, s.policy?.plays != false, store.hasOriginal(path) else { return false }
        if let series { return ExternalPath.tv(series)?.server == id }
        let item = String(key.prefix { $0 != "~" })
        guard let m = store.catalogs[id]?.movie(item) ?? store.guests[ExternalPath.file(id, item)]?.movie else { return false }
        return m.clip != true
    }

    /// 不能一起看的说一句；能的是 nil。只看本机知道的，不发请求
    func refusal(_ req: PlayRequest) -> String? {
        if isGift(req.path) { return nil }
        guard lends(req.path, series: req.seriesPath), let s = store.server(ExternalPath.server(of: req.path)) else { return L("无法一起看这部影片。") }
        return Self.line(s) == nil ? L("无法一起看这部影片。此服务器只能在本地网络中使用。") : nil
    }

    /// 要不要先问同意：自己服务器上的要；朋友分享来的没有自己的东西要交
    func allowed(_ req: PlayRequest) async -> Bool {
        if isGift(req.path) { return true }
        return await ExternalCloud.shared.consent()
    }

    /// 片库里的同一部、同一集：一起看用它，不借服务器
    func library(for req: PlayRequest, _ model: AppModel) async -> PlayRequest? {
        guard let sp = req.seriesPath else {
            let own = model.video(path: req.path).map { model.versions(of: $0).filter { !$0.isExternal } } ?? []
            guard let first = own.first else { return nil }
            let v = own.dropFirst().reduce(first) { AppModel.higherSpec($1, than: $0) ? $1 : $0 }
            var r = req
            (r.path, r.name, r.queue) = (v.path, v.name, [])
            return r
        }
        // 没写集号的（1001 往后只表示先后）对不上
        guard let n = req.episode, n < 1000, let s = model.season(path: sp), let own = model.sources(of: s).first(where: { !$0.isExternal }),
              let files = try? await APIClient.shared.episodes(seriesPath: own.path) else { return nil }
        let list = files.sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }
        guard let i = list.firstIndex(where: { $0.ep == n && $0.label == nil }) else { return nil }
        func at(_ f: EpisodeFile) -> PlayRequest {
            PlayRequest(path: f.path, name: f.name, title: req.title, subtitle: f.text, artwork: req.artwork, seriesPath: own.path, episode: f.ep)
        }
        var r = at(list[i])
        r.subtitle = req.subtitle
        r.queue = list[(i + 1)...].map(at)
        return r
    }

    /// 同一台服务器上的同一部剧（季可以不同）
    nonisolated static func sameShow(_ a: String?, _ b: String?) -> Bool {
        guard let x = a.flatMap(ExternalPath.tv), let y = b.flatMap(ExternalPath.tv) else { return false }
        return x.server == y.server && x.show == y.show
    }

    /// 用户自己服务器上的海报、剧照：地址不发给别人。只有 TMDB、Apple 和 Cuven 自己的能发
    nonisolated static func publicArt(_ s: String?) -> String? {
        guard let s, let u = URL(string: s), u.scheme == "https", u.user == nil, let h = u.host?.lowercased(),
              h == "image.tmdb.org" || h == "cuven.us" || h.hasSuffix(".cuven.us") || h.hasSuffix(".mzstatic.com") else { return nil }
        return s
    }

    // MARK: 分享出去

    /// Cuven 云端连得上的那几条线路：加密的、证书没问题的在前，一样的照名单的先后。手机这会儿用的是哪条不算：
    /// 云端认得的是上次那条，换一次就要重新登录一次
    nonisolated static func lines(_ s: ExternalServer) -> [ExternalLine] {
        let all = (s.lines ?? []).isEmpty ? [ExternalLine(base: s.base, name: nil, trusted: s.trusted)] : s.lines ?? []
        func rank(_ l: ExternalLine) -> Int { (l.trusted == nil ? 0 : 2) + (l.base.lowercased().hasPrefix("https:") ? 0 : 1) }
        return all.enumerated().filter { !isHome($0.element.base) }.sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    nonisolated static func line(_ s: ExternalServer) -> ExternalLine? { lines(s).first }

    /// 只在家里连得上的地址：直接写的 IP、没有点的主机名、.local 这些
    nonisolated static func isHome(_ base: String) -> Bool {
        guard let host = URLComponents(string: base)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[].")), !host.isEmpty else { return true }
        if host.contains(":") || !host.contains(".") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        return [".local", ".lan", ".home", ".internal", ".localdomain", ".intranet", ".private", ".home.arpa", ".ts.net", ".localhost"].contains { host.hasSuffix($0) }
    }

    /// 分享一部电影、一季剧，链接在回来的里面。先问过同意才叫它（ExternalCloud.consent）。
    /// 同一部还有效的接着用原来那一份：链接照旧能用，有效期取长的
    @discardableResult
    func share(_ req: PlayRequest, days: Int? = nil) async throws -> Sent {
        await store.waitReady()
        guard let (id, key) = ExternalPath.split(req.path), let s = store.server(id), lends(req.path, series: req.seriesPath), s.serverId?.isEmpty == false else {
            throw Trouble(text: L("无法分享这部影片。"))
        }
        guard Self.line(s) != nil else { throw Trouble(text: L("无法分享这部影片。此服务器只能在本地网络中使用。")) }
        do {
            let items = try await listing(req, s, key), film = film(req, s, key)
            guard let one = try await hand(s, ["film": film, "items": items.map(\.json)], days: days) else { throw Trouble(text: L("暂时无法分享。请稍后再试。")) }
            let files = items.map { EpisodeFile(ep: $0.ep, path: $0.path, name: $0.name, size: $0.size, last: $0.last, label: $0.label) }
            handed[one.id] = files + (handed[one.id] ?? []).filter { f in !files.contains { $0.path == f.path } }
            sent = [one] + (sent ?? []).filter { $0.id != one.id && $0.film.path != one.film.path }
            return one
        } catch { throw Self.said(error) }
    }

    /// 给人看的那几样。片名用中文名（和界面语言无关，同一起看里传的）；有 TMDB 编号的，对方的 App 自己去问资料
    private func film(_ req: PlayRequest, _ s: ExternalServer, _ key: String) -> [String: Any] {
        let model = store.model, m: Meta?, path: String, year: Int?, tmdb: Int?, original: String?, about: String?
        if let sp = req.seriesPath, let t = ExternalPath.tv(sp) {
            let show = store.catalogs[s.id]?.show(t.show)
            (m, path, year, tmdb, original, about) = (model?.seriesMetas[sp], sp, show?.year, show?.tmdb, show?.original, show?.overview)
        } else {
            let item = String(key.prefix { $0 != "~" }), film = store.catalogs[s.id]?.movie(item) ?? store.guests[ExternalPath.file(s.id, item)]?.movie
            (m, path, year, tmdb, original, about) = (model.flatMap { a in a.video(path: req.path).flatMap { a.meta($0) } }, ExternalPath.file(s.id, film?.key ?? item),
                                                      film?.year, film?.tmdb, film?.original, film?.overview)
        }
        var d: [String: Any] = ["path": path, "title": model?.storedTitle(path: req.path, seriesPath: req.seriesPath, fallback: req.title) ?? req.title]
        d["original"] = m?.originalTitle ?? original
        d["year"] = m?.year.flatMap { Int($0.prefix(4)) } ?? year
        d["tmdb"] = ExternalShelf.known(m?.id) ?? ExternalShelf.known(tmdb)
        d["overview"] = (m?.overview ?? about).map { String($0.prefix(1000)) }
        d["poster"] = Self.publicArt(m?.poster) ?? Self.publicArt(req.artwork)
        return d
    }

    /// 要交的那几个文件：电影是选着的这一份，剧是这一季
    private func listing(_ req: PlayRequest, _ s: ExternalServer, _ key: String) async throws -> [ExternalShareItem] {
        let file = store.listed(s.id, key) ?? ExternalStore.guess(key, req.name)
        let stream = try await store.media(s) { try await $0.stream(file) }
        guard var film = ExternalShareItem(path: req.path, name: req.name, stream: stream), film.isFit else { throw ExternalError.noStream }
        guard let sp = req.seriesPath, let t = ExternalPath.tv(sp) else { return [film] }
        let files = (try? await store.episodeFiles(sp)) ?? []
        guard let season = store.catalogs[s.id]?.show(t.show)?.seasons.first(where: { $0.number == t.season }),
              let all = try? await store.media(s, { try await $0.lendable(show: t.show, season: season, on: s.id, wanted: files) }), let i = all.firstIndex(where: { $0.path == req.path }) else {
            // 一季的清单没问成：先交这一集
            let f = files.first { $0.path == req.path }
            (film.ep, film.last, film.label) = (f?.ep ?? req.episode, f?.last, f?.label)
            return [film]
        }
        // 正要放的那一集，取流时问到的最准
        (film.name, film.ep, film.last, film.label, film.title) = (all[i].name, all[i].ep, all[i].last, all[i].label, all[i].title)
        var items = all
        items[i] = film
        return ExternalShareItem.fitting(items, around: i)
    }

    private struct Answer: Decodable { var share: Sent?; var shares: [Sent]?; var error: String? }

    private func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) async -> (code: Int, answer: Answer) {
        guard let user = store.user else { return (0, Answer()) }
        let (code, d) = await send(user, method, path, body.flatMap { try? JSONSerialization.data(withJSONObject: $0) })
        guard store.user == user else { return (0, Answer()) }
        return (code, (try? JSONDecoder().decode(Answer.self, from: d)) ?? Answer())
    }

    /// 交上去。先不带登录：云端存着能用的就用它；它说要，才另外登录一次、带上令牌再来。令牌只放进那一个请求，不写日志。
    /// what 是空的：只换一个新的登录
    private func hand(_ s: ExternalServer, _ what: [String: Any]?, days: Int? = nil) async throws -> Sent? {
        guard await ExternalCloud.shared.confirmed() else { throw Trouble(text: L("暂时无法分享。请稍后再试。")) }
        var why = Trouble(text: L("暂时无法分享。请稍后再试。")), retold = false
        lines: for line in Self.lines(s).prefix(3) {
            var login: EmbyClient?, need = what == nil
            defer { (login?.transport as? ExternalHTTP)?.shutdown() }
            while true {
                if need, login == nil {
                    do { login = try await signedIn(s, line) } catch let e as ExternalError where ExternalStore.isLineDown(e) {
                        // 名单里有几条线路的：这条手机也连不上，换下一条
                        why = Trouble(text: e.playbackMessage)
                        continue lines
                    }
                }
                var server: [String: Any] = ["id": s.id, "kind": s.kind.rawValue, "base": line.base]
                server["serverId"] = s.serverId
                server["userId"] = login?.userId ?? s.userId
                server["token"] = login?.token
                var body: [String: Any] = ["share": (what ?? [:]).merging(["consent": 1, "server": server]) { $1 }]
                body["days"] = days
                let (code, a) = await call("POST", "/v1/shares", body)
                if (200..<300).contains(code) {
                    // 停掉的时候自己也登出一次
                    if let login, let user = store.user { ExternalVault.lend(.init(kind: s.kind, base: line.base, trusted: line.trusted, userId: login.userId, token: login.token), user, s.id) }
                    relogged[s.id] = Date()
                    return a.share
                }
                if a.error == "login_needed", !need { need = true; continue }
                // 云端说没记着同意（刚清空过）：再告诉它一次。带去的那个登录不要了，它不一定登出了
                if a.error == "consent_required", !retold {
                    retold = true
                    await login?.signOut()
                    (login?.transport as? ExternalHTTP)?.shutdown()
                    login = nil
                    guard await ExternalCloud.shared.confirmed(again: true) else { break lines }
                    continue
                }
                // 没收下：新登录的那个没人用了
                if let login, code != 403, code != 410 { await login.signOut() }
                why = Trouble(text: Self.text(code, a.error))
                // 这条线路云端连不上、被拦了：换下一条
                guard ["share_unreachable", "share_refused"].contains(a.error ?? "") else { break lines }
                continue lines
            }
        }
        throw why
    }

    private static func text(_ code: Int, _ error: String?) -> String {
        switch error {
        case "share_unreachable": return L("Cuven Max Cloud 无法连接此服务器，无法分享。")
        case "share_refused": return L("服务器拒绝了 Cuven Max Cloud 的访问，无法分享。")
        case "share_mismatch": return L("此地址上的服务器已更换，无法分享。请在「Cuven Smart Library」中重新登录。")
        case "share_invalid": return L("无法分享这部影片。")
        case "too_many": return L("分享的影片太多了。请先停止分享其中一部。")
        default: break
        }
        if code == 0 { return L("无法连接 Cuven Max Cloud。请检查网络连接后重试。") }
        return code == 429 ? L("尝试次数过多。请过几分钟再试。") : L("暂时无法分享。请稍后再试。")
    }

    private static func said(_ error: Error) -> Trouble {
        if let t = error as? Trouble { return t }
        let e = ExternalStore.plain(error)
        Perf.log("share failed: \(e.code)")
        switch e {
        case .unsupported, .noStream, .badResponse: return Trouble(text: L("无法分享这部影片。"))
        case .cancelled: return Trouble(text: L("已取消。"))
        default: return Trouble(text: e.playbackMessage)
        }
    }

    /// 在用户的服务器上另外登录一次，给云端用。密码不对的记着，换过以前不再拿它去试：错几次账户会被锁住
    private func signedIn(_ s: ExternalServer, _ line: ExternalLine) async throws -> EmbyClient {
        guard let user = store.user, let secret = ExternalVault.load(user, s.id), secret.stale != true,
              secret.password == nil || ExternalVault.lent(user, s.id)?.refused != secret.password else { throw ExternalError.signIn }
        var c = EmbyClient(kind: s.kind, base: line.base, transport: ExternalHTTP(base: line.base, login: nil, trusted: line.trusted), device: Self.device)
        // 用代码登录的没有密码：这一次也走代码，由手上这个登录批准
        guard let password = secret.password else {
            do {
                let r = try await c.enter(approvedBy: store.client(s))
                (c.userId, c.token) = (r.userId, r.token)
                return c
            } catch {
                (c.transport as? ExternalHTTP)?.shutdown()
                throw error
            }
        }
        do {
            let r = try await c.signIn(username: s.username, password: password)
            (c.userId, c.token) = (r.userId, r.token)
            return c
        } catch {
            (c.transport as? ExternalHTTP)?.shutdown()
            if ExternalStore.plain(error) == .signIn {
                var l = ExternalVault.lent(user, s.id) ?? .init(kind: s.kind, base: line.base)
                l.refused = password
                ExternalVault.lend(l, user, s.id)
            }
            throw error
        }
    }

    /// 服务器的设备列表里看得到的那一台：和 App 自己的登录分开，停掉分享不影响自己看
    private static var device: ExternalDevice {
        var d = ExternalStore.device
        d.name = "Cuven Max Cloud"
        d.id += "-watch"
        return d
    }

    // MARK: 我分享的

    /// 问一遍（设置页打开时）。没同意过的没有
    func refresh() async {
        guard ExternalCloud.shared.agreed else { sent = nil; return }
        let (code, a) = await call("GET", "/v1/shares")
        guard code == 200, let l = a.shares else { return }
        if l != sent { sent = l }
        for id in Set(l.filter { $0.relogin == true && !$0.isOver }.map(\.server)) { await relogin(id) }
    }

    /// 改有效期：从现在算起。过期了的又能看，链接照旧
    func change(_ id: String, days: Int) async throws {
        let (code, a) = await call("PUT", "/v1/shares/\(id)", ["days": days])
        if code == 410 { sent?.removeAll { $0.id == id } }
        guard let one = a.share, (200..<300).contains(code) else {
            throw Trouble(text: code == 0 ? L("无法连接 Cuven Max Cloud。请检查网络连接后重试。") : L("无法更改有效期。请稍后再试。"))
        }
        if let i = sent?.firstIndex(where: { $0.id == id }) { sent?[i] = one }
    }

    /// 停止分享：朋友那边马上放不了
    func stop(_ id: String) async throws {
        let (code, _) = await call("DELETE", "/v1/shares/\(id)")
        guard (200..<300).contains(code) || code == 410 else {
            throw Trouble(text: code == 0 ? L("无法连接 Cuven Max Cloud。请检查网络连接后重试。") : L("无法停止分享。请稍后再试。"))
        }
        sent?.removeAll { $0.id == id }
        handed[id] = nil
    }

    /// 服务器不认分享用的那个登录了（云端说的）：重新登录一次，只换令牌
    func relogin(_ id: String) async {
        guard let s = store.server(id), Date().timeIntervalSince(relogged[id] ?? .distantPast) > 3_600 else { return }
        relogged[id] = Date()
        do {
            _ = try await hand(s, nil)
            for i in (sent ?? []).indices where sent?[i].server == id { sent?[i].relogin = nil }
        } catch { Perf.log("share: sign-in not renewed") }
    }

    /// 人刚重新登录过这台服务器（ExternalStore.add）：不用等满一小时，上面有分享等着的马上换一次
    func signedInAgain(_ id: String) {
        relogged[id] = nil
        guard sent?.contains(where: { $0.server == id && $0.relogin == true && !$0.isOver }) == true else { return }
        Task { await relogin(id) }
    }

    /// 移除了这台服务器、关掉了云端：上面的分享都停了，云端会把那个令牌登出，这边也登出一次兜底
    func forget(_ id: String) {
        sent?.removeAll { $0.server == id }
        guard let user = store.user, let l = ExternalVault.lent(user, id) else { return }
        ExternalVault.reclaim(user, id)
        guard l.token != nil else { return }
        let c = EmbyClient(kind: l.kind, base: l.base, transport: ExternalHTTP(base: l.base, login: nil, trusted: l.trusted), device: Self.device, userId: l.userId, token: l.token)
        Task {
            await c.signOut()
            (c.transport as? ExternalHTTP)?.shutdown()
        }
    }

    /// 关掉了云端：全部没有了
    func withdrawn() {
        for s in store.servers { forget(s.id) }
        sent = nil
        handed = [:]
    }

    // MARK: 一起看

    /// 交给房间的钥匙：自己服务器上的先分享（有现成的接着用）；朋友分享来的用收到的那一把
    func key(for req: PlayRequest) async throws -> String {
        if !owns(req.path), let g = gifts.gift(of: req.path) {
            if let k = g.key { return k }
            _ = await gifts.renew(g.id)
            guard let k = gifts.gift(of: req.path)?.key else { throw Trouble(text: ExternalGifts.Trouble.offline.text) }
            return k
        }
        let one = try await share(req)
        guard let k = one.key else { throw Trouble(text: L("暂时无法使用一起看。")) }
        return k
    }

    /// 房间里放着的是哪一份（房间服务说的 { id, key }）。nil：没有，或者对方停止分享了
    func enter(_ share: [String: Any]?) {
        guard let id = share?["id"] as? String, let key = share?["key"] as? String else {
            guard let r = room else { return }
            (room, isStopped) = (nil, true)
            // 朋友停的：片库里那一部跟着拿掉
            if handed[r.id] == nil { Task { _ = await gifts.renew(r.id) } }
            return
        }
        isStopped = false
        if room?.id == id, room?.files.isEmpty == false { room?.key = key; return }
        if let mine = handed[id] { return room = Room(id: id, key: key, files: mine) }
        room = Room(id: id, key: key, job: Task { try await gifts.open(key) })
    }

    func leave() { (room, isStopped) = (nil, false) }

    /// 房间里放着的是自己分享的哪一份（等候室里改有效期用）。朋友分享的、片库里的是 nil
    var playing: Sent? { room.flatMap { r in sent?.first { $0.id == r.id } } }

    enum Entered: Equatable { case none, open, gone(String), unknown }

    /// 等房间里那一份打开。gone：没得放了，说这一句；unknown：这会儿问不到，真要放的时候再问
    func entered() async -> Entered {
        guard let r = room else { return .none }
        guard let job = r.job else { return .open }
        do {
            let g = try await job.value
            if room?.id == r.id { room?.files = g.files; room?.job = nil }
            return .open
        } catch let e as ExternalGifts.Trouble {
            switch e {
            case .gone, .full: return .gone(e.text)
            default: return .unknown
            }
        } catch { return .unknown }
    }

    /// 在不在房间放着的那一份里
    func has(_ path: String) -> Bool { room?.files.contains { $0.path == path } == true }

    /// 房间说了放的是哪一份（里面有哪些可能还没问到）
    var isEntered: Bool { room != nil }

    /// 自己也有这台服务器
    func owns(_ path: String) -> Bool { store.server(ExternalPath.server(of: path)) != nil }

    /// 朋友分享来的，自己没有那台服务器
    func isGift(_ path: String) -> Bool { ExternalPath.isExternal(path) && !owns(path) && gifts.gift(of: path) != nil }

    /// 正从分享里放着的
    func isBorrowed(_ path: String?) -> Bool { path.map { borrowed.contains($0) } ?? false }

    func name(of path: String) -> String? { room?.files.first { $0.path == path }?.name ?? gifts.desk.item(path)?.name }

    /// 房间里这一集后面的几集。没有这台服务器的人，「下一集」就靠它
    func queue(after req: PlayRequest) -> [PlayRequest] {
        guard req.seriesPath != nil, let all = room?.files, let i = all.firstIndex(where: { $0.path == req.path }) else { return [] }
        return all[(i + 1)...].map {
            PlayRequest(path: $0.path, name: $0.name, title: req.title, subtitle: $0.text, artwork: req.artwork, seriesPath: req.seriesPath, episode: $0.ep)
        }
    }

    // MARK: 放

    /// 要放的那一份（ExternalPlayback）：自己服务器上的，或者朋友分享来的
    func open(_ path: String, name: String) async throws -> ExternalStore.Opened {
        await store.waitReady()
        let id = ExternalPath.server(of: path) ?? "", mine = owns(path)
        // 刚进房间、清单还在路上
        if !mine, !gifts.knows(path) { _ = await entered() }
        let given = gifts.list.contains { g in !g.own && !g.isOver && g.items.contains { $0.path == path } }
        let skipped = mine && given && Date().timeIntervalSince(lean[id] ?? .distantPast) <= 600
        if mine, !skipped {
            guard given else { return try await own(path, name) }
            let job = Task { try await self.own(path, name) }
            do {
                if let o = try await ExternalStore.first(job, within: 8) { return o }
                job.cancel()
            } catch {
                switch ExternalStore.plain(error) {
                case .unreachable, .localNetworkDenied, .untrusted, .signIn, .server, .badResponse, .blocked, .challenged: break
                // 服务器不让这个账户放的，不从别人那儿绕过去
                default: throw error
                }
            }
            Perf.log("share: own server unavailable, using the shared copy")
            lean[id] = Date()
        }
        // 从来没收到过它：照没有这台服务器说
        guard gifts.knows(path) || room != nil else { return try await own(path, name) }
        if !gifts.knows(path), let key = room?.key { _ = try? await gifts.open(key) }
        do {
            let it = try await gifts.ready(path)
            borrowed.insert(path)
            return opened(it)
        } catch {
            // 刚才跳过了自己的：分享来的放不了，回去试自己的
            guard skipped, !Task.isCancelled else { throw error }
            lean[id] = nil
            return try await own(path, name)
        }
    }

    private func own(_ path: String, _ name: String) async throws -> ExternalStore.Opened {
        let o = try await store.open(path, name: name)
        borrowed.remove(path)
        return o
    }

    private func opened(_ it: ExternalDesk.Item) -> ExternalStore.Opened {
        let loan = ExternalLoan(desk: gifts.desk, base: Backend.watchBase) { await ExternalGifts.shared.renew($0) }
        let h: ExternalHTTP
        if let http { h = http } else {
            h = ExternalHTTP(base: Backend.watchBase, login: nil, trusted: nil)
            h.loan = loan
            http = h
        }
        var s = ExternalStream(url: loan.url(it.path), container: it.container, size: it.size, item: "loan", duration: it.duration)
        s.subtitles = it.subs.compactMap { x in loan.url(it.path, sub: x.n).map { ExternalStreamSubtitle(url: $0, ext: x.ext, lang: x.lang, name: x.name) } }
        return ExternalStore.Opened(http: h, file: ExternalFile(key: ExternalPath.split(it.path)?.rest ?? "", name: it.name, size: it.size, container: it.container), stream: s, client: nil)
    }
}

extension ExternalVault {
    /// 另外登录、交给云端的那一份：停止分享时自己也登出一次
    struct Lent: Codable, Equatable {
        var kind: ExternalKind
        var base: String
        var trusted: String?
        var userId: String?
        var token: String?
        /// 服务器不认的那个密码
        var refused: String?
    }

    private static func item(lent user: String, _ id: String) -> String { "external-lent-\(user)-\(id)" }
    static func lent(_ user: String, _ id: String) -> Lent? { Keychain.get(account: item(lent: user, id)).flatMap { try? JSONDecoder().decode(Lent.self, from: $0) } }
    static func lend(_ l: Lent, _ user: String, _ id: String) { if let d = try? JSONEncoder().encode(l) { _ = Keychain.set(d, account: item(lent: user, id)) } }
    static func reclaim(_ user: String, _ id: String) { Keychain.delete(account: item(lent: user, id)) }
}
