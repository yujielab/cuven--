import Foundation

/// 同一部电影、同一集，在自己的片库、自己的几台服务器上各有一份的。
/// 两处用：一份打不开时接着放另一份；一处看完了，别处的也标成已看。
/// 只在这台设备已经知道的里头找（清单里的、翻到过的），按同一个 TMDB 编号认，不去搜、不去翻；朋友分享来的不算
struct ExternalTwin: Equatable, Sendable {
    var path: String
    var name: String
    /// 多长（秒），不知道的是 nil
    var seconds: Double?
    /// 剧集：在哪一季里、第几集
    var series: String?
    var episode: Int?
    /// 那一处现在连得上
    var reachable = true

    /// 找到的那一份；剧集连着后面几集
    struct Found: Sendable { var twin: ExternalTwin; var rest: [EpisodeFile] = [] }

    /// 这样的错换一处放：连不上、文件没了、没有能放的。限流、停用、不让这个账户放的不换：那是服务器定的规矩
    static func helps(_ e: Error?) -> Bool {
        switch e as? ExternalError {
        case .unreachable, .unplugged, .unpicked, .removed, .fetching, .notFound, .noStream: return true
        case .server(let code): return code >= 500
        default: return false
        }
    }

    /// 这样的错，同一台服务器上别的版本也一样打不开
    static func isDown(_ e: Error?) -> Bool {
        switch e as? ExternalError {
        case .notFound, .noStream, .removed, .fetching: return false
        default: return true
        }
    }

    /// 接着放哪一份，好的在前：片长都知道、差 2% 以上的是另一个剪辑，不要；画质一样的、低一些的在前，越接近越好。
    /// 分钟是取整过的：短的片子差一分钟以内也算一样长
    static func ranked(_ list: [ExternalTwin], like me: ExternalTwin) -> [ExternalTwin] {
        let mine = AppModel.specRank(me.name)
        func fits(_ t: ExternalTwin) -> Bool {
            guard let a = me.seconds, let b = t.seconds, a > 0, b > 0 else { return true }
            return abs(a - b) <= max(60, max(a, b) * 0.02)
        }
        func place(_ t: ExternalTwin) -> (Int, Int) {
            let r = AppModel.specRank(t.name)
            return r <= mine ? (0, mine - r) : (1, r - mine)
        }
        return list.filter { $0.path != me.path && $0.reachable && fits($0) }.enumerated().sorted { a, b in
            let x = place(a.element), y = place(b.element)
            return (x.0, x.1, a.offset) < (y.0, y.1, b.offset)
        }.map(\.element)
    }
}

extension ExternalStore {
    private func number(of path: String) -> Int? {
        if let v = model?.video(path: path), let id = ExternalShelf.known(model?.meta(v)?.id) { return id }
        guard let (id, key) = ExternalPath.split(path) else { return nil }
        let item = String(key.prefix { $0 != "~" })
        return ExternalShelf.known(catalogs[id]?.movie(item)?.tmdb ?? guests[ExternalPath.file(id, item)]?.tmdb)
    }

    private func answers(_ id: String) -> Bool { !needsHand(id) && status[id] != .failed(.unreachable) && status[id] != .failed(.unplugged) }

    // MARK: 电影

    /// 这部电影在别处的几份。自己拍的、音乐视频没有编号，自然找不到
    func twins(film path: String) -> [ExternalTwin] {
        guard let model, let want = number(of: path) else { return [] }
        var out: [ExternalTwin] = [], seen: Set<String> = [path]
        func add(_ p: String, _ name: String, _ minutes: Int?) {
            let id = ExternalPath.server(of: p)
            // 片库里的，或者自己加的服务器上的
            guard id == nil || server(id) != nil, !isSplit(p), seen.insert(p).inserted else { return }
            let long = model.playback.entry(p).flatMap { $0.duration > 0 ? $0.duration : nil } ?? minutes.map { Double($0) * 60 }
            out.append(ExternalTwin(path: p, name: name, seconds: long, reachable: id.map(answers) ?? true))
        }
        for v in model.videos where model.meta(v)?.id == want && model.meta(v)?.isClip != true {
            let film = ExternalPath.split(v.path).flatMap { id, key in catalogs[id]?.movie(String(key.prefix { $0 != "~" })) }
            add(v.path, v.name, film?.runtime)
        }
        for (slot, t) in guests {
            guard let m = t.movie, m.clip != true, m.tmdb == want, let id = ExternalPath.server(of: slot) else { continue }
            for f in m.files { add(ExternalPath.file(id, f.key), f.name, m.runtime) }
        }
        return out
    }

    // MARK: 剧集

    /// 这一季在别处的几份（路径）。还没点开过的剧不知道有没有这一季，也列着：要用时打开它看
    func twins(season path: String) -> [String] {
        guard let model else { return [] }
        let n: Int, own: Int?
        if let t = ExternalPath.tv(path) {
            guard let s = t.season else { return [] }
            n = s
            own = catalogs[t.server]?.show(t.show)?.tmdb ?? guests[ExternalPath.show(t.server, t.show)]?.tmdb
        } else {
            // 片库的目录没写第几季时记的是 0，其实是第 1 季
            n = max(1, model.season(path: path)?.season ?? 1)
            own = nil
        }
        guard let want = ExternalShelf.known(own ?? model.season(path: path).flatMap { model.tmdbID($0) }) else { return [] }
        var out = n == 0 ? [] : model.ownSeries.filter { max(1, $0.season ?? 1) == n && model.tmdbID($0) == want }.map(\.path)
        for s in servers where s.kind.isMediaServer || catalogs[s.id] != nil {
            var shows = (catalogs[s.id]?.shows ?? []).filter { $0.tmdb == want }
            shows += guests.compactMap { slot, t in ExternalPath.server(of: slot) == s.id && t.show?.tmdb == want ? t.show : nil }.filter { x in !shows.contains { $0.key == x.key } }
            let has = shows.filter { $0.seasons.contains { $0.number == n && $0.count > 0 } }
            out += (has.isEmpty && s.kind.isMediaServer ? shows.filter(\.seasons.isEmpty) : has).map { ExternalPath.season(s.id, $0.key, n) }
        }
        return out.filter { $0 != path }
    }

    /// 那一季里的这一集，和它后面的几集
    private func episode(_ n: Int, in season: String) async throws -> (file: EpisodeFile, rest: [EpisodeFile])? {
        let all = try await APIClient.shared.episodes(seriesPath: season).sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }
        guard let i = all.firstIndex(where: { $0.ep == n && $0.label == nil }) else { return nil }
        return (all[i], Array(all[(i + 1)...]))
    }

    // MARK: 接着放另一份

    /// 另有一份的线索有没有（真打得开要问过才知道）
    func hasTwin(_ path: String, series: String?, _ error: Error?) -> Bool {
        let here = ExternalTwin.isDown(error) ? ExternalPath.server(of: path) : nil
        func other(_ p: String) -> Bool { here == nil || ExternalPath.server(of: p) != here }
        guard let series else { return twins(film: path).contains { $0.reachable && other($0.path) } }
        return twins(season: series).contains { p in other(p) && ExternalPath.server(of: p).map(answers) ?? true }
    }

    /// 接着放哪一份。tried：这一次试过的。人在等着：最多找十秒
    func twin(of path: String, name: String, series: String?, episode n: Int?, _ error: Error?, tried: Set<String>) async -> ExternalTwin.Found? {
        let job = Task<ExternalTwin.Found?, Error> { await self.other(path, name, series, n, error, tried) }
        guard let found = try? await Self.first(job, within: 10) else { return nil }
        return found
    }

    private func other(_ path: String, _ name: String, _ series: String?, _ n: Int?, _ error: Error?, _ tried: Set<String>) async -> ExternalTwin.Found? {
        let here = ExternalTwin.isDown(error) ? ExternalPath.server(of: path) : nil
        func other(_ p: String) -> Bool { !tried.contains(p) && (here == nil || ExternalPath.server(of: p) != here) }
        var me = ExternalTwin(path: path, name: name)
        me.seconds = model?.playback.entry(path).flatMap { $0.duration > 0 ? $0.duration : nil }
        guard let series else {
            if me.seconds == nil, let (id, key) = ExternalPath.split(path) { me.seconds = catalogs[id]?.movie(String(key.prefix { $0 != "~" }))?.runtime.map { Double($0) * 60 } }
            return ExternalTwin.ranked(twins(film: path).filter { other($0.path) }, like: me).first.map { ExternalTwin.Found(twin: $0) }
        }
        // 没写集号的，编的那个号到别处对不上
        guard let n = number(episode: path, n) else { return nil }
        var found: [ExternalTwin] = [], rest: [String: [EpisodeFile]] = [:]
        for season in twins(season: series) where other(season) && ExternalPath.server(of: season).map(answers) ?? true {
            guard let e = try? await episode(n, in: season), other(e.file.path) else { continue }
            found.append(ExternalTwin(path: e.file.path, name: e.file.name, seconds: e.file.runtime.map { Double($0) * 60 }, series: season, episode: n))
            rest[e.file.path] = e.rest
        }
        return ExternalTwin.ranked(found, like: me).first.map { ExternalTwin.Found(twin: $0, rest: rest[$0.path] ?? []) }
    }

    /// 真的集号；服务器没写、我们自己编的是 nil
    private func number(episode path: String, _ n: Int?) -> Int? {
        guard let (id, key) = ExternalPath.split(path), let o = opened(episode: key, on: id) else { return n }
        return o.number
    }

    // MARK: 看完了，别处的也标上

    /// 在这里放完的、手动标成已看的（片库里的也算）：自己别的服务器上的同一部、同一集也标成已看。
    /// 只标「已看」，不标未看、不动收藏。走 ExternalStore+State 那一本账：没网记着，连上了补
    func seen(_ path: String, series: String? = nil, episode n: Int? = nil) {
        guard ready, !DemoData.enabled, !ExternalMore.shared.isExtra(path), servers.contains(where: { $0.kind.isMediaServer && $0.id != ExternalPath.server(of: path) }) else { return }
        let slot = path + "|" + (series ?? "")
        // 放到片尾那几十秒里会来好几次
        guard Date().timeIntervalSince(ExternalSeen.at[slot] ?? .distantPast) > 600 else { return }
        ExternalSeen.at[slot] = Date()
        let here = ExternalPath.server(of: path)
        func others(_ l: [String]) -> [String] { l.filter { p in ExternalPath.server(of: p).map { $0 != here } ?? false } }
        guard let series else { return copy(others(twins(film: path).map(\.path)), nil) }
        guard let n = number(episode: path, n) else { return }
        copy(others(twins(season: series)), n)
    }

    /// 一整季手动标成已看
    func seen(season path: String) {
        guard ready, !DemoData.enabled else { return }
        copy(twins(season: path).filter { p in ExternalPath.server(of: p).map { $0 != ExternalPath.server(of: path) } ?? false }, nil)
    }
}

@MainActor
private enum ExternalSeen {
    static var at: [String: Date] = [:]
}
