import Foundation
import Observation

/// 一起看借用自己的服务器（Emby / Jellyfin；WebDAV 不做）。
///
/// 发起的人：在自己的服务器上另外登录一次（设备「Cuven 一起看」），把这个令牌和这一季的清单交给 Cuven 的房间服务，
/// 由它去取影片、转给一起看的人。只交给 Cuven 后台，一起看的人看不到地址、账户、令牌；没同意过（ExternalCloud.consent）不交。
/// 一起看结束，后台把令牌登出；这边也登出一次兜底。令牌不存在本机：App 被杀掉过的，下次打开拿同一个设备编号重新登录再登出。
///
/// 被邀请的人：自己也有这台服务器、连得上的，照自己的账户放；没有的从房间服务借（ExternalLoan）。借来的不留痕：
/// 不写进「继续观看」，不往任何服务器报进度
@MainActor
final class ExternalShare {
    static let shared = ExternalShare()

    /// 说给人听的一句
    struct Trouble: Error { var text: String }

    /// 房间里借来的清单（自己借出去的，房间服务也发回来一份）
    let desk = ExternalDesk()

    /// 自己借出去的
    private struct Lent {
        var server: String
        var client: EmbyClient
        let http: ExternalHTTP
        /// 交上去的那一份里有哪些
        var paths = Set<String>()
    }

    /// 记在本机的：借出去过、还没确定登出。没有地址、令牌
    private struct Mark: Codable {
        var user: String
        var server: String
        var room: String
        var at: Date
    }

    private var lent: Lent?
    /// 正在登出：再借之前等它走完，免得把新的一起登出了
    private var parting: Task<Void, Never>?
    private var isHost = false
    private var http: ExternalHTTP?
    /// 自己也有、这一次连不上的服务器：不再一遍遍试
    private var lean = Set<String>()
    /// 正从房间服务借着放的（自己放完、关掉以后还认得出：最后一次记进度在离开房间以后）
    private var borrowed = Set<String>()
    /// 借过的服务器：房间没了以后再来取的，说「一起看已结束。」
    private var past = Set<String>()

    private static let markKey = "cuven.external.lent"

    private init() {}

    private var store: ExternalStore { .shared }

    // MARK: 能不能邀请

    /// 详情页有没有「一起看」：片库里有同一部的照老办法；自己服务器上的，要是 Emby / Jellyfin 上的电影、剧集
    func invites(_ v: Video, _ model: AppModel) -> Bool {
        !v.isExternal || lends(v.path, series: nil) || model.versions(of: v).contains { !$0.isExternal }
    }

    func invites(_ s: Series, _ model: AppModel) -> Bool {
        !s.isExternal || store.server(ExternalPath.server(of: s.path))?.kind.isMediaServer == true || model.sources(of: s).contains { !$0.isExternal }
    }

    /// 家庭视频、音乐视频，光盘的文件夹和镜像不行；不知道是什么的也不行
    private func lends(_ path: String, series: String?) -> Bool {
        guard let (id, key) = ExternalPath.split(path), let s = store.server(id), s.kind.isMediaServer, s.policy?.plays != false, store.hasOriginal(path) else { return false }
        if let series { return ExternalPath.tv(series)?.server == id }
        let item = String(key.prefix { $0 != "~" })
        guard let m = store.catalogs[id]?.movie(item) ?? store.guests[ExternalPath.file(id, item)]?.movie else { return false }
        return m.clip != true
    }

    /// 不能一起看的说一句；能的是 nil。只看本机知道的，不发请求
    func refusal(_ req: PlayRequest) -> String? {
        guard lends(req.path, series: req.seriesPath), let s = store.server(ExternalPath.server(of: req.path)) else { return L("无法一起看这部影片。") }
        return Self.line(s) == nil ? L("无法一起看这部影片。此服务器只能在本地网络中使用。") : nil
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

    // MARK: 借出去

    /// Cuven 云端连得上的那条线路：加密的、正在用的在前。只有家里连得上的是 nil
    nonisolated static func line(_ s: ExternalServer) -> ExternalLine? {
        let all = [ExternalLine(base: s.base, name: nil, trusted: s.trusted)] + (s.lines ?? []).filter { $0.base != s.base }
        func rank(_ l: ExternalLine) -> Int { (l.trusted == nil ? 0 : 2) + (l.base.lowercased().hasPrefix("https:") ? 0 : 1) }
        return all.enumerated().filter { !isHome($0.element.base) }.min { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }?.element
    }

    /// 只在家里连得上的地址：直接写的 IP、没有点的主机名、.local 这些
    nonisolated static func isHome(_ base: String) -> Bool {
        guard let host = URLComponents(string: base)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[].")), !host.isEmpty else { return true }
        if host.contains(":") || !host.contains(".") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        return [".local", ".lan", ".home", ".internal", ".localdomain", ".intranet", ".private", ".home.arpa", ".ts.net", ".localhost"].contains { host.hasSuffix($0) }
    }

    /// 要交给房间服务的那一份（建房、换季时的 share）。里面有令牌：只放进那一个请求，不存、不写日志。先问过同意才叫它
    func lend(_ req: PlayRequest) async throws -> [String: Any] {
        await store.waitReady()
        if let no = refusal(req) { throw Trouble(text: no) }
        guard let (id, key) = ExternalPath.split(req.path), let s = store.server(id), let line = Self.line(s) else { throw Trouble(text: L("无法一起看这部影片。")) }
        do {
            var c = try await signedIn(s, line)
            let stream: ExternalStream
            do { stream = try await c.stream(Self.file(key, req.name)) } catch let e as ExternalError where e == .signIn {
                // 手上的令牌被服务器作废了：重新登录一次
                lent = nil
                c = try await signedIn(s, line)
                stream = try await c.stream(Self.file(key, req.name))
            }
            guard let film = ExternalShareItem(path: req.path, name: req.name, stream: stream), film.isFit else { throw Trouble(text: L("无法一起看这部影片。")) }
            var items = [film]
            if let sp = req.seriesPath, let all = try? await season(sp, c), let i = all.firstIndex(where: { $0.path == req.path }) {
                items = all
                items[i] = film
                items[i].name = all[i].name
                items = ExternalShareItem.fitting(items, around: i)
            }
            guard let user = c.userId, let token = c.token else { throw ExternalError.signIn }
            var server: [String: Any] = ["kind": s.kind.rawValue, "base": c.base, "userId": user, "token": token]
            server["serverId"] = s.serverId
            lent?.paths = Set(items.map(\.path))
            return ["consent": 1, "server": server, "items": items.map(\.json)]
        } catch let e as Trouble {
            throw e
        } catch {
            let e = ExternalStore.plain(error)
            Perf.log("watch share failed: \(e.code)")
            switch e {
            case .unsupported, .noStream, .badResponse: throw Trouble(text: L("无法一起看这部影片。"))
            default: throw Trouble(text: e == .cancelled ? L("已取消。") : e.playbackMessage)
            }
        }
    }

    private static func file(_ key: String, _ name: String) -> ExternalFile {
        let ids = key.split(separator: "~", maxSplits: 1).map(String.init)
        return ExternalFile(key: key, name: name, size: nil, container: (name as NSString).pathExtension.lowercased(), modified: nil, item: ids.first, source: ids.count > 1 ? ids[1] : nil)
    }

    private func season(_ path: String, _ c: EmbyClient) async throws -> [ExternalShareItem] {
        let files = try await store.episodeFiles(path)
        guard let t = ExternalPath.tv(path), let season = store.catalogs[t.server]?.show(t.show)?.seasons.first(where: { $0.number == t.season }) else { throw ExternalError.notFound }
        return try await c.lendable(show: t.show, season: season, on: t.server, wanted: files.compactMap { f in
            ExternalPath.split(f.path).map { ($0.rest, Self.named(f, season: season.number)) }
        })
    }

    /// 借出去的文件名里要读得出是第几集：对方没有这台服务器，「下一集」是第几集只能从这里看
    nonisolated static func named(_ f: EpisodeFile, season: Int) -> String {
        guard f.label == nil, let n = f.ep, ExternalNaming.parse(f.name).episode != n else { return f.name }
        return String(format: "S%02dE%02d ", season, n) + f.name
    }

    /// 另外登录的那一份。同一次一起看里接着用
    private func signedIn(_ s: ExternalServer, _ line: ExternalLine) async throws -> EmbyClient {
        if let l = lent, l.server == s.id, l.client.base == line.base { return l.client }
        await parting?.value
        guard let user = store.user, let secret = ExternalVault.load(user, s.id), let password = secret.password, secret.stale != true else { throw ExternalError.signIn }
        var c = Self.guest(s, line)
        let r = try await c.signIn(username: s.username, password: password)
        (c.userId, c.token, c.policy) = (r.userId, r.token, r.policy)
        // 不用服务器转码
        c.policy = ExternalPolicy(plays: r.policy?.plays, downloads: r.policy?.downloads, converts: false)
        guard let h = c.transport as? ExternalHTTP else { throw ExternalError.cancelled }
        lent = Lent(server: s.id, client: c, http: h)
        mark = Mark(user: user, server: s.id, room: mark?.room ?? "", at: Date())
        return c
    }

    private static func guest(_ s: ExternalServer, _ line: ExternalLine) -> EmbyClient {
        var d = ExternalStore.device
        d.name = "Cuven 一起看"
        d.id += "-watch"
        return EmbyClient(kind: s.kind, base: line.base, transport: ExternalHTTP(base: line.base, login: nil, trusted: line.trusted), device: d)
    }

    private var mark: Mark? {
        get { UserDefaults.standard.data(forKey: Self.markKey).flatMap { try? JSONDecoder().decode(Mark.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.markKey) }
    }

    /// 房间建好了
    func placed(in room: String) { mark?.room = room }

    /// 离开了房间。over：一起看结束了，或者自己走了（只是连不上的不算：房间还在，朋友还在看）
    func release(over: Bool) {
        desk.clear()
        http?.shutdown()
        http = nil
        lean = []
        isHost = false
        guard let l = lent else { return }
        lent = nil
        guard over else { return l.http.shutdown() }
        mark = nil
        let before = parting
        parting = Task {
            await before?.value
            await l.client.signOut()
            l.http.shutdown()
        }
    }

    /// App 重开以后：上次借出去的，房间没了就把那个令牌登出（平时后台已经登出了，这里兜底）。
    /// 令牌没存：拿同一个设备编号再登录一次，换回来的（或者换掉旧的）那个登出。gone：这个房间是不是没了
    func sweep(gone: (String) async -> Bool) async {
        guard let m = mark, lent == nil, store.user == m.user, !DemoData.enabled else { return }
        if !m.room.isEmpty, Date().timeIntervalSince(m.at) < 12 * 3600 {
            guard await gone(m.room) else { return }
        }
        guard lent == nil, mark?.at == m.at else { return }
        guard let s = store.server(m.server), let line = Self.line(s), let secret = ExternalVault.load(m.user, s.id), let password = secret.password, secret.stale != true else {
            mark = nil
            return
        }
        var c = Self.guest(s, line)
        defer { (c.transport as? ExternalHTTP)?.shutdown() }
        do {
            let r = try await c.signIn(username: s.username, password: password)
            // 这会儿里又开了一次一起看：令牌可能就是那一个，留给它
            guard lent == nil, mark?.at == m.at else { return }
            (c.userId, c.token) = (r.userId, r.token)
            await c.signOut()
            mark = nil
        } catch {
            // 只是连不上的下次再来；别的（密码改过了）不反复试
            if ExternalStore.plain(error) != .unreachable { mark = nil }
        }
    }

    // MARK: 借来放

    /// 房间服务发来的清单（nil：收回了）。host：自己是发起人
    func take(_ share: [String: Any]?, room: String, host: Bool) {
        isHost = host
        guard desk.put(share, room: room) else { return }
        if !host { past.formUnion(desk.items.compactMap { ExternalPath.server(of: $0.path) }) }
    }

    /// 在不在房间的清单里。清单太长时房间服务只发正在放的前后一截：自己交上去的都算
    func has(_ path: String) -> Bool { desk.item(path) != nil || (!desk.items.isEmpty && lent?.paths.contains(path) == true) }

    /// 自己放得了：自己也有这台服务器
    func owns(_ path: String) -> Bool { store.server(ExternalPath.server(of: path)) != nil }

    /// 正从房间服务借着放的：不记进度、不进「继续观看」
    func isBorrowed(_ path: String?) -> Bool { path.map { borrowed.contains($0) } ?? false }

    func name(of path: String) -> String? { desk.item(path)?.name }

    /// 房间里这一集后面的几集，照清单排。没有这台服务器的人问不到分集，「下一集」就靠它
    func queue(after req: PlayRequest) -> [PlayRequest] {
        guard req.seriesPath != nil else { return [] }
        let all = desk.items
        guard let i = all.firstIndex(where: { $0.path == req.path }) else { return [] }
        return all[(i + 1)...].map { it in
            let p = ExternalNaming.read(it.name), n = p.parsed.episode
            return PlayRequest(path: it.path, name: it.name, title: req.title, subtitle: n.map { "第 \($0) 集" }, artwork: req.artwork, seriesPath: req.seriesPath, episode: n)
        }
    }

    /// 要放的那一份（ExternalPlayback）：不在一起看里、自己发起的，就是自己服务器上的
    func open(_ path: String, name: String) async throws -> ExternalStore.Opened {
        await store.waitReady()
        let id = ExternalPath.server(of: path) ?? "", mine = owns(path)
        guard let it = desk.item(path), !isHost else {
            if !mine, past.contains(id) { throw Trouble(text: L("一起看已结束。")) }
            let o = try await store.open(path, name: name)
            borrowed.remove(path)
            return o
        }
        if mine, !lean.contains(id) {
            let store = store, job = Task { try await store.open(path, name: name) }
            do {
                if let o = try await ExternalStore.first(job, within: 8) {
                    borrowed.remove(path)
                    return o
                }
                job.cancel()
            } catch {
                switch ExternalStore.plain(error) {
                case .unreachable, .localNetworkDenied, .untrusted, .signIn, .server, .badResponse, .blocked, .challenged: break
                // 服务器不让这个账户放的，不从别人那儿绕过去
                default: throw error
                }
            }
            Perf.log("watch share: own server unavailable, borrowing")
            lean.insert(id)
            // 等的这会儿里可能已经散了
            guard desk.item(path) != nil else { throw ExternalError.unreachable }
        }
        borrowed.insert(path)
        return opened(it)
    }

    private func opened(_ it: ExternalDesk.Item) -> ExternalStore.Opened {
        let loan = ExternalLoan(desk: desk, base: Backend.watchBase)
        let h: ExternalHTTP
        if let http { h = http } else {
            h = ExternalHTTP(base: Backend.watchBase, login: nil, trusted: nil)
            h.loan = loan
            http = h
        }
        var s = ExternalStream(url: loan.url(it.path), container: it.container, size: it.size, item: "loan", duration: it.duration)
        s.subtitles = it.subs.compactMap { x in loan.url(it.path, sub: x.n).map { ExternalStreamSubtitle(url: $0, ext: x.ext, lang: x.lang, name: x.name) } }
        return ExternalStore.Opened(http: h, file: ExternalFile(key: String(it.n), name: it.name, size: it.size, container: it.container), stream: s, client: nil)
    }
}
