import Foundation

/// 用户自己服务器上追着的剧：下一集到了（怎么说、怎么记在 Core/NewEpisodes）。
/// 看的是观看状态那一轮本来就带回来的「下一集」；进库比看完上一集晚的，才是刚到的
extension ExternalStore {
    /// 这一轮里刚到的，和没问成的那几条。paths：条目 → 本机的那一条；seen：每部剧最近看完的一集（问过的话）
    func arrivals(_ rows: [ExternalMark], on s: ExternalServer, _ book: ExternalLedger, _ paths: [String: String], _ seen: [String: ExternalMark]) async -> ([NewEpisodes.News], [String]) {
        let now = Date().timeIntervalSince1970
        var out: [NewEpisodes.News] = [], unsure: [String] = [], asked = 0, down = false
        // 上一轮就排着的那一集换了文件（更好的版本）：服务器给了新的编号、新的进库时间，本机还是那一条
        let known = Set(book.shown.values)
        for r in rows where Self.isFresh(r, book, now: now) {
            guard let show = r.show, let path = paths[r.item], !known.contains(path), let e = model?.playback.entry(path), e.queued == true, let sp = e.seriesPath else { continue }
            var last = seen[show]
            // 很久没看的那部不在最近看的里面：单独问一句。Plex 没有这么问的，照本机记的
            if last == nil, s.kind != .plex, asked < 5 {
                // 刚才那一句就没问成：剩下的也下次再问，不一句句等它超时
                guard !down else { unsure.append(r.item); continue }
                asked += 1
                do { last = try await media(s) { try await $0.lately(30, show: show) }[show] } catch {
                    down = true
                    unsure.append(r.item)
                    continue
                }
            }
            guard var one = news(r, after: last ?? ended(show, on: s.id), season: sp, title: e.title, now: now) else { continue }
            one.path = path
            out.append(one)
        }
        return (out, unsure)
    }

    /// 已经排进「继续观看」了：今天排最前，再说一声
    func announce(_ news: [NewEpisodes.News]) {
        guard !news.isEmpty, let model else { return }
        let l = news.filter { !isPast($0, model) }
        NewEpisodes.shared.arrived(l.compactMap(\.path))
        NewEpisodes.shared.tell(l)
    }

    /// 在别处（片库、另一台服务器）已经看到它或者后面去了的，最近那一集被从「继续观看」拿掉的：不说，也不往前排
    private func isPast(_ n: NewEpisodes.News, _ model: AppModel) -> Bool {
        guard let show = model.season(path: n.season).map({ model.showKey($0) }) else { return false }
        let mine = model.playback.entries.values.compactMap { e -> (entry: WatchEntry, season: Int)? in
            guard let s = e.seriesPath.flatMap({ model.season(path: $0) }), model.showKey(s) == show else { return nil }
            return (e, e.seriesPath.flatMap { ExternalPath.tv($0)?.season } ?? max(1, s.seasonSlot))
        }
        if mine.max(by: { $0.entry.updated < $1.entry.updated })?.entry.hidden == true { return true }
        return mine.contains { $0.entry.position > 30 && ($0.season, $0.entry.episode ?? 0) >= (n.number, n.episode) }
    }

    /// 上一轮没有、没有拿掉过、最近两周进库的「下一集」
    private static func isFresh(_ r: ExternalMark, _ book: ExternalLedger, now: Double) -> Bool {
        !r.movie && r.position <= 0 && book.shown[r.item] == nil && book.gone[r.item] == nil && r.added.map { now - $0 < EpisodeBook.window } == true
    }

    /// 看完上一集以后才进库的。last：最近看完的一集；没写集号的（按日期播的）说不清是哪一集，不说
    private func news(_ r: ExternalMark, after last: ExternalMark?, season path: String, title: String, now: Double) -> NewEpisodes.News? {
        guard let last, let at = last.at, let added = r.added, added > at, now - at < EpisodeBook.following, let n = r.episode, let number = ExternalPath.tv(path)?.season, number > 0,
              (last.season ?? number, last.episode ?? 0) < (number, n) else { return nil }
        let s = model?.season(path: path), id = s.flatMap { x in AppModel.showID(x, meta: model?.seriesMetas[x.path]) }
        let show = s.flatMap { x in model?.showKey(x) }
        return NewEpisodes.News(keys: [show, path].compactMap { $0 }.map { NewEpisodes.key($0, number, n) }, season: path,
                                title: model?.displayTitle(path: r.item, seriesPath: path, fallback: title) ?? title, number: number, episode: n,
                                quiet: n == 1 && id.map { NewTitles.knows($0, season: number) } == true)
    }

    /// 本机记着的：这部剧最近看完的一集
    private func ended(_ show: String, on id: String) -> ExternalMark? { Self.ended(model?.playback.entries.values.map { $0 } ?? [], on: id)[show] }

    /// 这台服务器上正追着、看到头了的剧 → 最近看完的那一集
    private static func ended(_ all: [WatchEntry], on id: String) -> [String: ExternalMark] {
        var last: [String: WatchEntry] = [:]
        for e in all {
            guard let t = e.seriesPath.flatMap({ ExternalPath.tv($0) }), t.server == id, last[t.show].map({ $0.updated < e.updated }) ?? true else { continue }
            last[t.show] = e
        }
        let now = Date().timeIntervalSince1970
        return last.filter { EpisodeBook.isCaughtUp($0.value, now: now) }.mapValues { e in
            ExternalMark(item: "", movie: false, played: true, at: e.updated.timeIntervalSince1970, season: e.seriesPath.flatMap { ExternalPath.tv($0)?.season }, episode: e.episode, name: e.title)
        }
    }

    // MARK: 后台

    /// 后台刷新叫醒时（NewTitles）：有剧看到头了的服务器各问一个请求，至少隔 6 小时。只说一声，排进「继续观看」等打开 App 那一轮。
    /// 问不成就算了：不重新登录、不换线路、不重试
    func peek() async {
        let uid = user ?? Self.owner, now = Date().timeIntervalSince1970
        guard !DemoData.enabled, !uid.isEmpty, !PlayerCoordinator.shared.isOpen else { return }
        let play = model?.playback ?? PlaybackStore(), all = Array(play.entries.values), away = NetworkAuto.shared.currentPath?.kind == .cellular
        var asks: [(s: ExternalServer, key: String, room: String?, client: EmbyClient, http: ExternalHTTP, ended: [String: ExternalMark])] = []
        for s in user == nil ? Self.stored(uid) : reachable where s.kind.isMediaServer && s.userId != nil {
            // 挑过库的：没挑剧集库的不问；只挑了一个的只问那个库
            let rooms = s.roots.filter { $0.holds(movies: false) }
            guard s.roots.isEmpty || !rooms.isEmpty else { continue }
            let k = ExternalLedgers.key(uid, s), ended = Self.ended(all, on: s.id), pulled = ExternalLedgers.shared[k].pulled
            guard !ended.isEmpty, pulled > 0, now - max(pulled, NewEpisodes.shared.asked(k)) >= 6 * 3600,
                  let secret = ExternalVault.load(uid, s.id), secret.stale != true, secret.token != nil, !(away && CloudServer(s, ExternalSecret()).lan == true) else { continue }
            guard NewEpisodes.shared.ask(k) else { continue }
            let http = ExternalHTTP(server: s, secret: secret)
            asks.append((s, k, rooms.count == 1 ? rooms[0].id : nil, EmbyClient(kind: s.kind, base: s.base, transport: http, device: Self.device, userId: s.userId, token: secret.token), http, ended))
        }
        guard !asks.isEmpty else { return }
        let jobs = asks.map { a in Task { try await a.client.upNext(30, in: a.room) } }
        // 几台一共等 10 秒：系统只给半分钟，后面还要看片库
        let end = Date().addingTimeInterval(10)
        var out: [NewEpisodes.News] = []
        for (a, job) in zip(asks, jobs) {
            let rows = (try? await Self.first(job, within: max(0.2, end.timeIntervalSinceNow))) ?? []
            job.cancel()
            a.http.shutdown()
            // 等的这会儿里登录了别人、删掉了这一台、打开了 App 已经拉过一轮
            let book = ExternalLedgers.shared[a.key]
            guard uid == user ?? Self.owner, user == nil || server(a.s.id) != nil, book.pulled < now else { continue }
            for r in rows where Self.isFresh(r, book, now: now) {
                guard let show = r.show, let last = a.ended[show], let n = r.season,
                      let one = news(r, after: last, season: ExternalPath.season(a.s.id, show, n), title: last.name ?? "", now: now) else { continue }
                out.append(one)
            }
        }
        if let model { out.removeAll { isPast($0, model) } }
        NewEpisodes.shared.tell(out)
    }
}
