import Foundation

/// 同一部电影、同一集，在自己的片库、自己的几台服务器上各有一份的。
/// 三处用：一份打不开时接着放另一份；网速撑不住时换放得动的那一份；一处看完了，别处的也标成已看。
/// 只在这台设备已经知道的里头找（清单里的、翻到过的），按同一个 TMDB 编号认，不去搜、不去翻；朋友分享来的不算。
/// 看完了的那一样例外：每台问一次有没有这一部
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
    /// 多大（字节），不知道的是 nil
    var size: Int64?

    /// 找到的那一份；剧集连着后面几集
    struct Found: Sendable { var twin: ExternalTwin; var rest: [EpisodeFile] = [] }

    /// 这样的错换一处放：连不上、文件没了、没有能放的、这台设备放不了这种格式。限流、停用、不让这个账户放的不换：那是服务器定的规矩
    static func helps(_ e: Error?) -> Bool {
        switch e as? ExternalError {
        case .unreachable, .unplugged, .unpicked, .removed, .fetching, .notFound, .noStream, .unsupported: return true
        case .server(let code): return code >= 500
        default: return false
        }
    }

    /// 这样的错，同一台服务器上别的版本也一样打不开
    static func isDown(_ e: Error?) -> Bool {
        switch e as? ExternalError {
        case .notFound, .noStream, .removed, .fetching, .unsupported: return false
        default: return true
        }
    }

    /// 接着放哪一份，好的在前：片长都知道、差 2% 以上的是另一个剪辑，不要；画质一样的、低一些的在前，越接近越好。
    /// 分钟是取整过的：短的片子差一分钟以内也算一样长
    static func ranked(_ list: [ExternalTwin], like me: ExternalTwin) -> [ExternalTwin] {
        let mine = AppModel.specRank(me.name)
        func place(_ t: ExternalTwin) -> (Int, Int) {
            let r = AppModel.specRank(t.name)
            return r <= mine ? (0, mine - r) : (1, r - mine)
        }
        return list.filter { $0.path != me.path && $0.reachable && $0.matches(me) }.enumerated().sorted { a, b in
            let x = place(a.element), y = place(b.element)
            return (x.0, x.1, a.offset) < (y.0, y.1, b.offset)
        }.map(\.element)
    }

    private func matches(_ me: ExternalTwin) -> Bool {
        guard let a = me.seconds, let b = seconds, a > 0, b > 0 else { return true }
        return abs(a - b) <= max(60, max(a, b) * 0.02)
    }

    /// 网速撑不住 me（一秒只来 pace 个字节）时换哪一份：七成半以内的一定放得动，规格高的在前；
    /// 片库里的不走那台服务器的上行，只要不比现在这一份大也算，排在后面。不知道多大的不换
    static func lighter(_ list: [ExternalTwin], than me: ExternalTwin, pace: Double) -> [ExternalTwin] {
        let mine = ExternalEase.need(me.size, me.seconds)
        func place(_ t: ExternalTwin) -> Int? {
            guard t.path != me.path, t.reachable, t.matches(me), let need = ExternalEase.need(t.size, t.seconds ?? me.seconds) else { return nil }
            if need <= pace * 0.75 { return 0 }
            return !ExternalPath.isExternal(t.path) && mine.map { need <= $0 } ?? false ? 1 : nil
        }
        return list.enumerated().compactMap { i, t in place(t).map { (at: $0, rank: AppModel.specRank(t.name), i: i, twin: t) } }
            .sorted { ($0.at, -$0.rank, $0.i) < ($1.at, -$1.rank, $1.i) }.map(\.twin)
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

    /// 这一份现在放得了吗：片库里的都算，服务器上的看它连没连上
    func canPlay(_ path: String) -> Bool { ExternalPath.server(of: path).map(answers) ?? true }

    // MARK: 电影

    /// 这部电影在别处的几份。自己拍的、音乐视频没有编号，自然找不到
    func twins(film path: String) -> [ExternalTwin] {
        guard let model, let want = number(of: path) else { return [] }
        var out: [ExternalTwin] = [], seen: Set<String> = [path]
        func add(_ p: String, _ name: String, _ minutes: Int?, _ size: Int64?) {
            let id = ExternalPath.server(of: p)
            // 片库里的，或者自己加的服务器上的
            guard id == nil || server(id) != nil, !isSplit(p), seen.insert(p).inserted else { return }
            let long = model.playback.entry(p).flatMap { $0.duration > 0 ? $0.duration : nil } ?? minutes.map { Double($0) * 60 }
            out.append(ExternalTwin(path: p, name: name, seconds: long, reachable: id.map(answers) ?? true, size: size))
        }
        for v in model.videos where model.meta(v)?.id == want && model.meta(v)?.isClip != true {
            let film = ExternalPath.split(v.path).flatMap { id, key in catalogs[id]?.movie(String(key.prefix { $0 != "~" })) }
            add(v.path, v.name, film?.runtime, v.size)
        }
        for (slot, t) in guests {
            guard let m = t.movie, m.clip != true, m.tmdb == want, let id = ExternalPath.server(of: slot) else { continue }
            for f in m.files { add(ExternalPath.file(id, f.key), f.name, m.runtime, f.size ?? f.about) }
        }
        return out
    }

    /// 这部电影在自己哪台服务器上还有一份没标成已看的（只看手上知道的）。长按菜单里用：不去数整个片库
    func hasUnseenCopy(film path: String) -> Bool {
        guard servers.contains(where: { $0.kind.isMediaServer }), let want = number(of: path) else { return false }
        func unseen(_ m: ExternalMovie) -> Bool { m.tmdb == want && m.clip != true && m.state?.played != true }
        return servers.contains { s in s.kind.isMediaServer && catalogs[s.id]?.movies.contains(where: unseen) == true }
            || guests.contains { slot, t in t.movie.map(unseen) == true && server(ExternalPath.server(of: slot))?.kind.isMediaServer == true }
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

    /// 正在放的这一份网速撑不住（一秒只来 pace 个字节）：换放得动的哪一份。同一台服务器上小一点的版本也算
    func lighter(than path: String, name: String, series: String?, episode n: Int?, pace: Double, tried: Set<String>) async -> ExternalTwin.Found? {
        let job = Task<ExternalTwin.Found?, Error> { await self.other(path, name, series, n, nil, tried, pace: pace) }
        guard let found = try? await Self.first(job, within: 10) else { return nil }
        return found
    }

    private func other(_ path: String, _ name: String, _ series: String?, _ n: Int?, _ error: Error?, _ tried: Set<String>, pace: Double? = nil) async -> ExternalTwin.Found? {
        let here = pace == nil && ExternalTwin.isDown(error) ? ExternalPath.server(of: path) : nil
        func other(_ p: String) -> Bool { !tried.contains(p) && (here == nil || ExternalPath.server(of: p) != here) }
        var me = ExternalTwin(path: path, name: name)
        me.seconds = model?.playback.entry(path).flatMap { $0.duration > 0 ? $0.duration : nil }
        if pace != nil, let f = ExternalPlayback.shared.opened(path)?.stream { (me.size, me.seconds) = (f.size, me.seconds ?? f.duration) }
        func best(_ l: [ExternalTwin]) -> ExternalTwin? {
            let all = pace.map { ExternalTwin.lighter(l, than: me, pace: $0) } ?? ExternalTwin.ranked(l, like: me)
            // 格式放不了的，别的服务器上多半也是那一种：片库里有就先试片库的
            if pace == nil, case .unsupported? = error as? ExternalError, let own = all.first(where: { !ExternalPath.isExternal($0.path) }) { return own }
            return all.first
        }
        guard let series else {
            if me.seconds == nil, let (id, key) = ExternalPath.split(path) { me.seconds = catalogs[id]?.movie(String(key.prefix { $0 != "~" }))?.runtime.map { Double($0) * 60 } }
            return best(twins(film: path).filter { other($0.path) }).map { ExternalTwin.Found(twin: $0) }
        }
        // 没写集号的，编的那个号到别处对不上
        guard let n = number(episode: path, n) else { return nil }
        var found: [ExternalTwin] = [], rest: [String: [EpisodeFile]] = [:]
        for season in twins(season: series) where other(season) && ExternalPath.server(of: season).map(answers) ?? true {
            guard let e = try? await episode(n, in: season), other(e.file.path) else { continue }
            found.append(ExternalTwin(path: e.file.path, name: e.file.name, seconds: e.file.runtime.map { Double($0) * 60 }, series: season, episode: n, size: e.file.size))
            rest[e.file.path] = e.rest
        }
        return best(found).map { ExternalTwin.Found(twin: $0, rest: rest[$0.path] ?? []) }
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
        // 这台的「因为你看过」照刚看过的电影来：重问
        if series == nil, let id = ExternalPath.server(of: path), !ExternalMore.shared.isExtra(path) { ServerMemory.shared.stale(id) }
        guard ready, !DemoData.enabled, !ExternalMore.shared.isExtra(path), hasOthers(than: path) else { return }
        let slot = path + "|" + (series ?? "")
        // 放到片尾那几十秒里会来好几次
        guard Date().timeIntervalSince(ExternalSeen.at[slot] ?? .distantPast) > 600 else { return }
        ExternalSeen.at[slot] = Date()
        let find: () -> [String], want: ExternalWanted?, at: Int?
        if let series {
            guard let n = number(episode: path, n) else { return }
            (find, want, at) = ({ self.twins(season: series) }, wanted(season: series), n)
        } else {
            (find, want, at) = ({ self.twins(film: path).map(\.path) }, wanted(film: path), nil)
        }
        Task {
            // 这一次没问成的，过一分钟还可以再来
            if await !spread(from: path, want, at, find) { ExternalSeen.at[slot] = Date().addingTimeInterval(-540) }
        }
    }

    /// 一整季手动标成已看
    func seen(season path: String) {
        guard ready, !DemoData.enabled, hasOthers(than: path) else { return }
        let want = wanted(season: path)
        Task { _ = await spread(from: path, want, nil) { self.twins(season: path) } }
    }

    /// 除了它自己那台，还有没有别的媒体服务器
    private func hasOthers(than path: String) -> Bool { servers.contains { $0.kind.isMediaServer && $0.id != ExternalPath.server(of: path) } }

    /// 手上知道的先标；还有哪台说不准的去问一遍（和点开详情页问的是同一句，十分钟里问过的不重问），问到的补上。
    /// 从「继续观看」直接放的没经过详情页，大的服务器上多半的影片又不在清单里，以前就标不上。回标了没有
    private func spread(from path: String, _ want: ExternalWanted?, _ n: Int?, _ find: () -> [String]) async -> Bool {
        let here = ExternalPath.server(of: path)
        func others() -> [String] { find().filter { p in ExternalPath.server(of: p).map { $0 != here } ?? false } }
        let known = others(), held = Set(known.compactMap { ExternalPath.server(of: $0) })
        copy(known, n)
        guard let want, reachable.contains(where: { $0.id != here && !held.contains($0.id) }) else { return !known.isEmpty }
        await look(for: want)
        let more = others().filter { !known.contains($0) }
        copy(more, n)
        return !known.isEmpty || !more.isEmpty
    }

    /// 按编号认得出的才去问
    private func wanted(film path: String) -> ExternalWanted? {
        guard let model, let id = number(of: path) else { return nil }
        guard let v = model.video(path: path) else {
            // 翻到的、清单里没有的：照手上那张卡
            let film = ExternalPath.split(path).flatMap { s, key in guests[ExternalPath.file(s, String(key.prefix { $0 != "~" }))] }
            return ExternalWanted(isMovie: true, tmdb: id, names: film.map { [$0.title, $0.original].compactMap { $0 } } ?? [], year: film?.year)
        }
        let m = model.meta(v)
        return ExternalWanted(isMovie: true, tmdb: id, names: [m?.title, m?.originalTitle, m?.en].compactMap { $0 }, year: model.year(v))
    }

    private func wanted(season path: String) -> ExternalWanted? {
        guard let model, let s = model.season(path: path) else { return nil }
        let w = ExternalWanted(s, model)
        return w.tmdb == nil ? nil : w
    }
}

@MainActor
private enum ExternalSeen {
    static var at: [String: Date] = [:]
}
