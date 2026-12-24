import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 媒体服务器上有什么。**不整库读**（用户要求 2026-12-23「不要扫库应该用高效的办法对这种大型emby库」）：公开的大服务器动辄几十万部，
/// 一页页全取来要几分钟，片库也装不下，还把别人的服务器拖慢。和它们自家的客户端一样，用到什么问什么：
/// · 打开 App：最新加入的一小批（newest）；
/// · 翻一个库：翻到哪儿取到哪儿，先后交给服务器排（page）；
/// · 搜索：把字发过去，让它自己找（search）；想知道有没有某一部，拿 TMDB 编号问（matching）；
/// · 点开一部：这一部的全部资料，剧还有哪几季（movies、shows、seasons），点到哪一季再取那一季的集（episodes）。
/// 列表里的一条只要画卡片用得着的几样（brief）：每部的音视频轨、演员、简介服务器都得现查，一页几十部加起来就慢了
/// 一集排在第几（EmbyClient.numbered）
struct EmbyPlace {
    var number: Int
    var last: Int?
    /// 服务器和文件名里都没有集号的（按日期播的、只有名字的）：叫什么
    var label: String?
    /// 文件名里写着的这一集的名字
    var title: String?
}

extension EmbyClient {
    /// 一页几条
    static let pageSize = 60

    // MARK: 有哪些库

    /// 放电影、剧集的，不分种类的（混合），家庭视频、音乐视频，和合集。音乐、照片、直播不要
    func libraries() async throws -> [ExternalRoot] {
        let old = "/Users/\(try account())/Views"
        var d: Data
        if kind == .jellyfin {
            // 10.8 还没有 /UserViews
            do { d = try await call("GET", "/UserViews", [("userId", userId ?? "")]) } catch ExternalError.notFound { d = try await call("GET", old) }
        } else {
            d = try await call("GET", old)
        }
        let p: EmbyPage = try Self.decode(d)
        return p.items.compactMap { i in
            // 频道、播放列表也列在这里，没写种类的不一定是混合库
            guard ["CollectionFolder", "UserView", "Folder"].contains(i.type ?? "Folder") else { return nil }
            let type: String
            switch (i.collection ?? "").lowercased() {
            case "movies", "tvshows", "homevideos", "musicvideos", "boxsets": type = (i.collection ?? "").lowercased()
            case "", "mixed", "unknown": type = "mixed"
            default: return nil
            }
            return ExternalRoot(id: i.id, name: i.name ?? "", type: type)
        }
    }

    /// 选好的那几个库现在的编号：管理员把库删了重建，编号就变了，按名字认。一个都没有了是 notFound。
    /// 空的 = 全部，还是空的；用户在服务器上藏起来过几个库的，换成没藏的那几个——整台一起问会把藏起来的也带出来
    func resolve(_ roots: [ExternalRoot]) async throws -> [ExternalRoot] {
        try await rooms(roots).all
    }

    /// 最新加入的去哪儿取
    enum Fresh: Sendable {
        case roots([ExternalRoot])
        /// 照用户在 Emby 主页上的设置：服务器自己挑（/Items/Latest）
        case home
    }

    /// 同上，再加上最新加入的去哪儿取：有几个库用户不想在「最新」里看到的，不从那儿取。翻库、搜索不受影响
    func rooms(_ roots: [ExternalRoot]) async throws -> (all: [ExternalRoot], fresh: Fresh) {
        if roots.isEmpty {
            let me = try await tastes()
            guard me.hides || !me.skipped.isEmpty else { return ([], .roots([])) }
            // Emby 的那一句藏起来的、不想看到的都认，两个请求就够，不用一个个库去问
            if kind != .jellyfin, !me.hides { return ([], .home) }
            let now = try await libraries()
            // 全藏起来了：给空的就又成了「整台」
            if now.isEmpty { throw ExternalError.notFound }
            if kind != .jellyfin { return (now, .home) }
            // Jellyfin 的那一句不认藏起来的，剧还夹着单独的一集：挑出要的那几个库
            let out = Set(me.skipped.map(Self.plain)), left = now.filter { !out.contains(Self.plain($0.id)) }
            return (me.hides ? now : [], .roots(left.isEmpty ? now : left))
        }
        let now = try await libraries()
        var out: [ExternalRoot] = []
        for r in roots { if let m = now.first(where: { $0.id == r.id }) ?? now.first(where: { $0.name == r.name && $0.type == r.type }), !out.contains(m) { out.append(m) } }
        if out.isEmpty { throw ExternalError.notFound }
        return (out, .roots(out))
    }

    private static func plain(_ id: String) -> String { id.replacingOccurrences(of: "-", with: "").lowercased() }

    // MARK: 一小批、一页页

    /// 最新加入的电影、最近更新的剧，各最多 limit 部。roots 是空的 = 整台一起问，两个请求就够
    func newest(in roots: [ExternalRoot], limit: Int) async throws -> (movies: [ExternalMovie], shows: [ExternalShow]) {
        try await newest(.roots(roots), limit: limit)
    }

    func newest(_ from: Fresh, limit: Int) async throws -> (movies: [ExternalMovie], shows: [ExternalShow]) {
        var asks: [(root: String?, shows: Bool)] = [(nil, false), (nil, true)], home = !loose          // 仿的那种，「最新」里夹着人物、单独的一集
        if case .roots(let roots) = from {
            asks = Self.places(roots, true).map { ($0, false) } + Self.places(roots, false).map { ($0, true) }
            home = false
        }
        let got = try await two(asks) { [home] a in
            if home { return try await self.latest(shows: a.shows, limit: limit) }
            return try await self.list([("SortBy", a.shows ? "DateLastContentAdded,DateCreated,SortName" : "DateCreated,SortName"), ("SortOrder", "Descending")]
                + Self.within(a.root), a.shows ? "Series" : "Movie", limit: limit).titles
        }
        var seen = Set<String>(), movies: [ExternalMovie] = [], shows: [ExternalShow] = []
        for (a, l) in zip(asks, got) {
            for m in l.compactMap(\.movie) where seen.insert(m.key).inserted { movies.append(m) }
            guard a.shows else { continue }
            // 按最近添了集的排的，可是 Emby 不说是哪天添的：至少不比排在后面的早，照这个补上，和别处的片子合在一起时先后才对
            var latest = "", own: [ExternalShow] = []
            for var s in l.compactMap(\.show).reversed() {
                latest = max(latest, s.added ?? "")
                s.added = latest.isEmpty ? nil : latest
                own.append(s)
            }
            for s in own.reversed() where seen.insert(s.key).inserted { shows.append(s) }
        }
        // 一样早的、没写日期的（仿 Emby 的服务不给）：照服务器给的先后
        movies = Self.stable(movies) { ($0.added ?? "") > ($1.added ?? "") }
        shows = Self.stable(shows) { ($0.added ?? "") > ($1.added ?? "") }
        return (Array(movies.prefix(limit)), Array(shows.prefix(limit)))
    }

    /// Emby 主页上的「最新」。剧要按集问，它自己按剧并好；问 Series 的 4.7 是空的
    private func latest(shows: Bool, limit: Int) async throws -> [ExternalTitle] {
        let l: [EmbyItem] = try Self.decode(try await call("GET", "/Users/\(try account())/Items/Latest",
            [("IncludeItemTypes", shows ? "Episode" : "Movie"), ("GroupItems", "true"), ("Limit", String(limit)), ("Fields", Self.light),
             ("EnableUserData", "false"), ("EnableImageTypes", "Primary,Backdrop,Logo"), ("ImageTypeLimit", "1")], limit: Self.large, timeout: 40, turns: 2))
        return l.compactMap { title($0, [shows ? "Series" : "Movie"], false) }
    }

    /// 一个库（nil = 整台）里从第 at 部起的一页
    /// reversed：和平常的方向反着排
    func page(in root: ExternalRoot?, sort: ExternalSort, filter: ExternalFilter = ExternalFilter(), reversed: Bool = false, at: Int, limit: Int = EmbyClient.pageSize) async throws -> ExternalPage {
        if let root, root.isPlaylists { return try await playlists(at: at, limit: limit) }
        if let root, root.isPlaylist { return try await playlist(root.id, at: at, limit: limit) }
        if let root, root.isSection { return try await section(root.id, at: at, limit: limit) }
        let types = root?.kinds ?? "Movie,Series", within = root.map(Self.place) ?? []
        if let root, root.isSets { return try await sets(within, at: at, limit: limit) }
        // 一个合集：什么都不加才是里面原来的那几部、原来的先后。加了 Recursive、种类、次序的，4.8 会少，4.10 会把剧拆成一集集
        if let root, root.isSet { return try await list(within, types, whole: false, at: at, limit: limit) }
        var filter = filter
        if root?.isFavorites == true { filter.favorite = true }
        let by: String
        switch sort {
        case .added: by = types == "Series" ? "DateLastContentAdded,DateCreated,SortName" : "DateCreated,SortName"
        case .released: by = "PremiereDate,ProductionYear,SortName"
        case .rating: by = "CommunityRating,SortName"
        case .name: by = "SortName"
        // 剧自己没有放过的时间，看它的集
        case .played: by = types == "Series" ? "SeriesDatePlayed,SortName" : "DatePlayed,SortName"
        case .runtime: by = "Runtime,SortName"
        }
        let order = [("SortBy", by), ("SortOrder", sort.isAscending != reversed ? "Ascending" : "Descending")] + within
        if loose, !filter.isEmpty { return try await sieved(order, types, in: root, filter, at: at, limit: limit) }
        var p = try await list(order + filter.query, types, at: at, limit: limit)
        // 列表不带用户数据，问的就是收藏了的：记上，长按才写「取消收藏」
        if filter.favorite {
            p.titles = p.titles.map { t in
                switch t {
                case .movie(var m): m.state = ExternalState(favorite: true); return .movie(m)
                case .show(var s): s.state = ExternalState(favorite: true); return .show(s)
                }
            }
        }
        return p
    }

    /// 有哪几个合集
    private func sets(_ within: [(String, String)], at: Int, limit: Int) async throws -> ExternalPage {
        let p = try await ask(within + [("SortBy", "SortName"), ("SortOrder", "Ascending"), ("Recursive", "true"), ("IncludeItemTypes", "BoxSet")], at: at, limit: limit)
        return ExternalPage(sets: p.items.compactMap { i in
            guard i.type == "BoxSet", let name = i.name else { return nil }
            return ExternalSet(root: ExternalRoot(id: i.id, name: name, type: "set"), poster: image(i.id, "Primary", i.primary, 780))
        }, next: p.count > 0 ? at + p.count : nil)
    }

    /// 某一年的、某几种类型的（片库的年份页、类型页接着往下翻时用），新加入的在前
    func page(in root: ExternalRoot?, years: [Int], genres: [String], movies: Bool, shows: Bool, at: Int, limit: Int = EmbyClient.pageSize) async throws -> ExternalPage {
        var q = [("SortBy", "DateCreated,SortName"), ("SortOrder", "Descending")] + Self.within(root?.id)
        if loose, !years.isEmpty || !genres.isEmpty {
            var f = ExternalFilter()
            f.years = years; f.genres = genres
            return try await sieved(q, [movies ? "Movie" : nil, shows ? "Series" : nil].compactMap { $0 }.joined(separator: ","), in: root, f, at: at, limit: limit)
        }
        if !years.isEmpty { q.append(("Years", years.map(String.init).joined(separator: ","))) }
        if !genres.isEmpty { q.append(("Genres", genres.joined(separator: "|"))) }
        return try await list(q, [movies ? "Movie" : nil, shows ? "Series" : nil].compactMap { $0 }.joined(separator: ","), at: at, limit: limit)
    }

    /// 仿 Emby 的服务上筛：收藏、看没看过、年份它不理，照回来的条目自己核对（这几样每条都带着）；类型换成它自己的编号它才认。
    /// 核对下来一部都没有就停：不为了凑一页把整个库翻一遍。4K、连载中说不准，菜单里不列（UI/ServerViews.swift）
    private func sieved(_ asked: [(String, String)], _ types: String, in root: ExternalRoot?, _ f: ExternalFilter, at: Int, limit: Int) async throws -> ExternalPage {
        var q = asked
        if !f.genres.isEmpty {
            let all = try await genreList(in: root, kinds: types)
            // 几个编号怎么隔开没有把握：只用头一个
            guard let id = f.genres.lazy.compactMap({ n in all.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }?.id }).first else { return ExternalPage() }
            q.append(("GenreIds", id))
        }
        let p = try await ask(q + [("Recursive", "true"), ("IncludeItemTypes", types)], at: at, limit: limit), wanted = types.split(separator: ",").map(String.init)
        let titles = p.items.filter { i in
            (!f.favorite || i.state?.favorite == true) && (!f.unplayed || i.state?.played != true) && (f.years.isEmpty || i.year.map(f.years.contains) == true)
        }.compactMap { title($0, wanted, false) }
        return ExternalPage(titles: titles, next: titles.isEmpty ? nil : at + p.count)
    }

    // MARK: 找

    /// 按名字找。Emby 只认每个词的开头（搜「地球」找不到「流浪地球」），Jellyfin 中间的也认
    func search(_ text: String, in roots: [ExternalRoot], limit: Int = 30) async throws -> [ExternalTitle] {
        try await each(roots) { root, types in
            try await self.list([("SearchTerm", text)] + Self.within(root), types, limit: limit, patient: false).titles
        }
    }

    /// 这几部这台服务器上有没有：有 TMDB 编号的按编号找。Emby 一次能问几十个；Jellyfin 不能按编号问，拿片名去搜、再对编号，只问前几部
    func matching(_ wanted: [ExternalWanted], in roots: [ExternalRoot], full: Bool = false) async throws -> [ExternalTitle] {
        guard !wanted.isEmpty else { return [] }
        let known = wanted.filter { $0.tmdb != nil }
        var out: [ExternalTitle] = []
        if kind == .emby, !known.isEmpty {
            for movies in [true, false] {
                let ids = known.filter { $0.isMovie == movies }.compactMap(\.tmdb).prefix(100)
                guard !ids.isEmpty else { continue }
                // 电影和剧的编号是两本账，数字会一样：分开问。不认这样问的会把整个库给回来，再对一遍
                out += try await two(Self.places(roots, movies)) { root in
                    try await self.list([("AnyProviderIdEquals", ids.map { "tmdb.\($0)" }.joined(separator: ","))] + Self.within(root),
                                        movies ? "Movie" : "Series", limit: 100, full: full, patient: false).titles
                }.flatMap { $0 }.filter { t in t.tmdb.map(ids.contains) ?? false }
            }
        }
        // 只能按名字找的：Jellyfin、Plex，和没有编号的。每部、每个名字、每个库各一句，摊开来问：一样最多两个同时
        let named = (kind != .emby ? wanted : wanted.filter { $0.tmdb == nil }).prefix(4)
        let asks: [(ExternalWanted, String, String?)] = named.flatMap { w in Self.calls(w.names).flatMap { name in Self.places(roots, w.isMovie).map { (w, name, $0) } } }
        for l in try await two(asks, { w, name, root in
            try await self.list([("SearchTerm", name)] + Self.within(root), w.isMovie ? "Movie" : "Series", limit: 12, patient: false).titles.filter { w.isSame($0) }
        }) { out += l }
        var seen = Set<String>()
        out = out.filter { seen.insert($0.key).inserted }
        guard full, kind != .emby || !named.isEmpty else { return out }
        // 上面搜来的是简要的：再按编号取一次全的
        let brief = Set(out.filter(\.isBrief).map(\.key))
        guard !brief.isEmpty else { return out }
        let whole = Dictionary((try await titles(Array(brief))).map { ($0.key, $0) }) { a, _ in a }
        return out.compactMap { brief.contains($0.key) ? whole[$0.key] : $0 }
    }

    // MARK: 按编号取

    /// 这几部的资料。没有了的不在里面。brief：只要列表用的那几样（看看还在不在、改过没有）
    func titles(_ ids: [String], brief: Bool = false) async throws -> [ExternalTitle] {
        if loose { return try await singles(ids, full: !brief) }
        // 一部片有几个版本的，Jellyfin 的列表里只有当头的那个：10.8 上别的几个种类写的是 Video
        let types = Self.every
        var out: [ExternalTitle] = [], seen = Set<String>(), lack = ids
        while !lack.isEmpty {
            let chunks = stride(from: 0, to: lack.count, by: 100).map { [lack] i in Array(lack[i..<min(i + 100, lack.count)]) }
            let pages = try await two(chunks) { ids -> ExternalPage? in
                let p = try await self.ask([("Ids", ids.joined(separator: ",")), ("Recursive", "true"), ("IncludeItemTypes", types)], at: 0, limit: ids.count, full: !brief)
                // 回来的不是问的那几部：这台不认按编号问
                return self.kind != .jellyfin && !Set(p.items.map(\.id)).isSubset(of: ids) ? nil : try await self.parsed(p, types, full: !brief, at: 0)
            }
            guard pages.allSatisfy({ $0 != nil }) else { return out + (try await singles(lack, full: !brief)) }
            let got = pages.flatMap { $0?.titles ?? [] }.filter { seen.insert($0.key).inserted }
            out += got
            let left = lack.filter { !seen.contains($0) }, more = left.count < lack.count
            lack = left
            // 几个编号其实是同一部的（几个版本、分在两块盘上的剧），Emby 4.10 一起问只回一个：没回来的再问，问到没有新的为止
            if kind == .jellyfin || !more { break }
        }
        guard kind == .jellyfin else { return out }
        // 新的 Jellyfin 连这样也不给：看到一半的那一份，后来添了更清楚的、不当头了，得拿它的编号单独问，不然就当成没有了
        return out + (try await two(Array(lack.prefix(100))) { try await self.one($0, full: !brief) }).compactMap { $0 }
    }

    /// 一部一个请求，最多两个同时。没有了的不在里面
    private func singles(_ ids: [String], full: Bool) async throws -> [ExternalTitle] {
        let types = Self.every.components(separatedBy: ",")
        return try await two(ids) { id -> ExternalTitle? in
            guard let i = try await self.single(id), i.id == id else { return nil }
            return self.title(i, types, full)
        }.compactMap { $0 }
    }

    /// 认不认按编号问：item 是刚列出来的一部，真的 Emby 只会回它
    func honors(_ item: String) async throws -> Bool {
        try await ask([("Ids", item), ("Recursive", "true"), ("IncludeItemTypes", Self.every)], at: 0, limit: 1).items.allSatisfy { $0.id == item }
    }

    private func one(_ id: String, full: Bool) async throws -> ExternalTitle? {
        do {
            let i: EmbyItem = try Self.decode(try await call("GET", "/Items/\(Self.escape(id))", [("userId", try account())], limit: Self.large, turns: 2))
            return title(i, Self.every.components(separatedBy: ","), full, clips: full ? try await clips([i]) : nil)
        } catch ExternalError.notFound { return nil } catch ExternalError.badResponse { return nil }          // 10.8 没有这样问的
    }

    /// 一部剧有哪几季。没有能放的集的季不要
    func seasons(of show: String) async throws -> [ExternalSeason] {
        _ = try account()
        let d = try await call("GET", "/Shows/\(Self.escape(show))/Seasons",
                               [("UserId", userId ?? ""), ("Fields", "ChildCount,DateCreated,ProviderIds,ProductionYear"), ("EnableUserData", "true"),
                                ("EnableImageTypes", "Primary"), ("ImageTypeLimit", "1"), ("IsMissing", "false")], limit: Self.large, turns: 2)
        var out: [ExternalSeason] = [], unknown: ExternalSeason?
        for i in (try Self.decode(d) as EmbyPage).items where i.type == nil || i.type == "Season" {
            // 有的老版本不说几集：当有。没有资料的季，Jellyfin 写的年份是文件的日期，不要
            let one = ExternalSeason(number: i.number ?? 0, key: i.id, name: i.name, year: i.ids.isEmpty ? nil : i.year, added: Self.date(i.created),
                                     count: i.children ?? 1, episodes: [], poster: image(i.id, "Primary", i.primary, 780), state: i.state)
            guard one.count > 0 else { continue }
            if i.number == nil {
                if unknown == nil { unknown = one }
            } else if let k = out.firstIndex(where: { $0.number == one.number }) {
                // 同一季分成了两个条目（「Season 1」和「Season 01」）：并成一季，取集的时候按季号取。海报、年份哪个有用哪个的
                out[k].key = nil
                out[k].count += one.count
                out[k].name = out[k].name ?? one.name
                out[k].year = out[k].year ?? one.year
                out[k].poster = out[k].poster ?? one.poster
                out[k].added = [out[k].added, one.added].compactMap { $0 }.max()
                if var s = out[k].state, let t = one.state {
                    s.played = s.played == true && t.played == true
                    s.unplayed = s.unplayed.flatMap { a in t.unplayed.map { a &+ $0 } }
                    out[k].state = s
                }
            } else {
                out.append(one)
            }
        }
        // 服务器说一季都没有、每季都是 0 集，集却可能是有的：只有这时多问一句，按集来归
        if out.isEmpty, unknown == nil { (out, unknown) = try await gathered(show) }
        // 没写第几季的：只有它就当第 1 季，不然放进特别篇那一格
        if var one = unknown {
            let used = Set(out.map(\.number))
            one.number = used.isEmpty ? 1 : !used.contains(0) ? 0 : !used.contains(1) ? 1 : (used.max() ?? 0) &+ 1
            out.append(one)
        }
        return out.sorted { $0.number < $1.number }
    }

    /// 整部剧的集按季号归成几季，和没写第几季的那些。问不到就当没有：多问的这一句不能让本来好好的也出错（取消了的照样停）
    private func gathered(_ show: String) async throws -> ([ExternalSeason], ExternalSeason?) {
        let p: EmbyPage
        do {
            p = try Self.decode(try await call("GET", "/Shows/\(Self.escape(show))/Episodes", [("UserId", userId ?? ""), ("EnableUserData", "false"), ("EnableImages", "false"), ("IsMissing", "false")],
                                               limit: Self.large, turns: 2))
        } catch ExternalError.cancelled { throw ExternalError.cancelled } catch { return ([], nil) }
        var out: [ExternalSeason] = [], unknown: ExternalSeason?
        for (n, l) in Dictionary(grouping: p.items.filter { !$0.isVirtual && ($0.type == nil || $0.type == "Episode") }, by: \.parentNumber) {
            // 同一集有几份的算一集（episodes 里也是）。分在两块盘上的，同一季的集写着两个季的编号：按季号取
            let ids = Set(l.map(\.season)), count = Set(l.compactMap(\.number)).count + l.filter { $0.number == nil }.count
            let one = ExternalSeason(number: n ?? 0, key: ids.count == 1 ? l[0].season : nil, count: count, episodes: [])
            if n == nil { unknown = one } else { out.append(one) }
        }
        return (out, unknown)
    }

    /// 一季里的每一集
    func episodes(show: ExternalShow, season: ExternalSeason) async throws -> [ExternalEpisode] {
        _ = try account()
        var q = [("UserId", userId ?? ""), ("Fields", "Overview,MediaSources,AlternateMediaSources,Path,PremiereDate,UserDataLastPlayedDate"), ("EnableUserData", "true"),
                 ("EnableImageTypes", "Primary"), ("ImageTypeLimit", "1"), ("IsMissing", "false")]
        q.append(season.key.map { ("SeasonId", $0) } ?? ("Season", String(season.number)))
        let d = try await call("GET", "/Shows/\(Self.escape(show.key))/Episodes", q, limit: Self.large, timeout: 60, turns: 2)
        let all = (try Self.decode(d) as EmbyPage).items.filter { !$0.isVirtual && !Self.files($0).isEmpty }
        // 「在季里显示特别篇」开着时，这一季里还夹着第 0 季的几集，集号会撞
        let own = all.filter { $0.parentNumber == nil || $0.parentNumber == season.number || $0.season != nil && $0.season == season.key }
        var best: [Int: (item: EmbyItem, source: EmbySource, pixels: Int)] = [:], places: [Int: EmbyPlace] = [:], states: [Int: [ExternalState?]] = [:]
        for (i, p) in Self.numbered(own.isEmpty ? all : own, show.title) {
            // 同一集有几份的（几个版本，或者放重了）取清楚的那份；一个文件里有两集的按头一集算
            guard let s = Self.files(i).max(by: { Self.pixels($0) < Self.pixels($1) }) else { continue }
            states[p.number, default: []].append(i.state)
            if let b = best[p.number], b.pixels >= Self.pixels(s) { continue }
            best[p.number] = (i, s, Self.pixels(s))
            places[p.number] = p
        }
        return best.keys.sorted().compactMap { n in
            guard let (i, s, _) = best[n], let p = places[n] else { return nil }
            let first = kind == .jellyfin ? s.id == nil || s.id == i.id : s.item == nil || s.item == i.id
            // 没写集号的拿日期、名字当文件名里的那一截，不写成「S01E37」：找字幕会照着它找到别的集去
            let label = show.title + " " + (p.label ?? String(format: "S%02dE%02d", season.number, n))
            guard let f = file(s, item: i.id, key: i.id, first: first, label: label, year: nil) else { return nil }
            // 没有资料的，名字就是文件名（有几份的，是其中哪一份的说不准）
            let files = Self.files(i).flatMap { [$0.name ?? "", EmbyNaming.stem($0.path)] }
            let name = i.name.flatMap { files.contains($0) || $0 == p.label ? nil : $0 } ?? p.title
            return ExternalEpisode(number: n, name: name, overview: i.overview, still: image(i.id, "Primary", i.primary, 780), runtime: Self.minutes(i.ticks ?? s.ticks), file: f,
                                   last: p.last, label: p.label, state: ExternalState.newest(states[n] ?? []))
        }
    }

    /// 每一集是第几集。服务器没写集号的：文件名里写着的照它（「第10集」「EP03」，Emby、Jellyfin 都不认中文的写法）；
    /// 按日期播的、只有名字的排在后面，编的号只表示先后，叫什么另外记着（label）
    private static func numbered(_ list: [EmbyItem], _ show: String) -> [(item: EmbyItem, place: EmbyPlace)] {
        struct Loose { var item: EmbyItem, r: ExternalNaming.Reading, name: String, date: String?, number: Int?, order: Int }
        var out: [(item: EmbyItem, place: EmbyPlace)] = [], loose: [Loose] = []
        for (at, i) in list.enumerated() {
            if let n = i.number { out.append((i, EmbyPlace(number: n, last: i.numberEnd.flatMap { $0 > n && $0 - n < 50 ? $0 : nil }))); continue }
            let stem = EmbyNaming.stem(i.path ?? i.sources.first?.path), name = stem.isEmpty ? i.name ?? "" : stem, r = ExternalNaming.read(name + ".mkv")
            // 按日期播的：上面说的那一天；名字里的「05」在这种节目里多半是月份、日子
            let date = r.date.map { String(format: "%04d-%02d-%02d", $0 / 10_000, $0 / 100 % 100, $0 % 100) }
            let sure = r.sure == .yes || date == nil && r.sure == .guess, here = r.parsed.season.map { $0 == i.parentNumber || i.parentNumber == nil } ?? true
            loose.append(Loose(item: i, r: r, name: name, date: date ?? Self.date(i.premiere).map { String($0.prefix(10)) }, number: sure && here ? r.parsed.episode : nil, order: at))
        }
        // 「第3期 上」「第3期 下」是两集，不是一集的两个版本：这一季里凡是这样撞了号的，都照自己的名字
        let split = Set(Dictionary(grouping: loose.filter { $0.number != nil }, by: { $0.number! }).filter { _, l in Set(l.map { "\($0.r.part ?? "")|\($0.r.subtitle ?? "")" }).count > 1 }.keys)
        var rest: [Loose] = []
        for x in loose {
            guard let n = x.number, !split.contains(n) else { rest.append(x); continue }
            out.append((x.item, EmbyPlace(number: n, last: x.r.parsed.episodeEnd.flatMap { $0 > n && $0 - n < 50 ? $0 : nil }, title: x.r.subtitle)))
        }
        rest.sort { ($0.number ?? .max, $0.date ?? "9999", $0.order) < ($1.number ?? .max, $1.date ?? "9999", $1.order) }
        // 从整千开始编：前面有集号的又添了几集，编过的号不会变（看到哪儿了、下载了哪一集都记着它）
        let start = ((out.map(\.place.number).max() ?? 0) / 1000 + 1) * 1000
        for (n, x) in rest.enumerated() {
            let own = called(x.item, x.name, x.r, show)
            out.append((x.item, EmbyPlace(number: start + n + 1, label: x.number == nil ? x.date ?? own : own)))
        }
        return out
    }

    /// 没有集号的那一集叫什么：服务器起的名字；它拿文件名顶着的，去掉前面的片名和后面的规格
    private static func called(_ i: EmbyItem, _ file: String, _ r: ExternalNaming.Reading, _ show: String) -> String {
        if let n = i.name, n != file, !n.isEmpty { return String(n.prefix(60)) }
        var s = file.replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
        for w in r.specs { if let at = s.range(of: w, options: .caseInsensitive), at.lowerBound > s.startIndex { s = String(s[..<at.lowerBound]) } }
        if s.count > show.count, s.lowercased().hasPrefix(show.lowercased()) { s = String(s.dropFirst(show.count)) }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " -–—·[](){}【】（）"))
        return String((s.isEmpty ? file : s).prefix(60))
    }

    // MARK: 问一页

    /// Emby 要带着用户问（/Users/…/Items），不然几个版本不并在一起
    func items() throws -> String {
        let u = try account()
        return kind == .jellyfin ? "/Items" : "/Users/\(u)/Items"
    }

    /// 还没播的、缺的集是空壳，不要
    func user(_ q: [(String, String)]) -> [(String, String)] {
        q + (kind == .jellyfin ? [("userId", userId ?? ""), ("isMissing", "false"), ("collapseBoxSetItems", "false")] : [("GroupItemsIntoCollections", "false")])
    }

    static let light = "ProviderIds,Genres,OriginalTitle,DateCreated,DateLastMediaAdded,Path"
        + ",ProductionYear,PremiereDate,CommunityRating,Container,Width,Height"          // 这一行 Emby 要点名才给，Jellyfin 的几个本来就给
    private static let whole = light + ",Overview,People,Studios,MediaSources,AlternateMediaSources,UserDataLastPlayedDate"
        + ",PartCount,LocalTrailerCount,SpecialFeatureCount"          // 分成几段、有没有预告片和花絮

    private static func within(_ root: String?) -> [(String, String)] { root.map { [("ParentId", $0)] } ?? [] }

    /// 在哪儿找：一个库；收藏是整台；一家出品方是整台里它的那些
    static func place(_ r: ExternalRoot) -> [(String, String)] { r.isStudio ? [("StudioIds", r.id)] : within(r.id.isEmpty ? nil : r.id) }

    /// 要去哪几个库里找电影（剧）：放不了这一种的库不问。没选 = 整台问一次
    private static func places(_ roots: [ExternalRoot], _ movies: Bool) -> [String?] {
        roots.isEmpty ? [nil] : roots.filter { $0.holds(movies: movies) }.map(\.id)
    }

    /// 拿去搜的名字，最多两个：写法一样的（中文名就是原名）只搜一次；只有标点的不搜，服务器会把整个库给回来
    private static func calls(_ names: [String]) -> [String] {
        var seen = Set([""])
        return Array(names.filter { seen.insert(TitleText.bare($0)).inserted }.prefix(2))
    }

    /// 不数一共多少（EnableTotalRecordCount=false）：几十万部的库，数一遍比取这一页还慢
    /// patient：可以慢慢等、断了再试一次的；搜索时人在看着，连不上就快点说
    /// whole：不管放在哪一层、只要这几种；一个合集里的不这样问（page）
    func list(_ asked: [(String, String)], _ types: String, whole: Bool = true, at: Int = 0, limit: Int, full: Bool = false, patient: Bool = true) async throws -> ExternalPage {
        try await parsed(try await ask(asked + (whole ? [("Recursive", "true"), ("IncludeItemTypes", types)] : []), at: at, limit: limit, full: full, patient: patient), types, full: full, at: at)
    }

    private func parsed(_ p: EmbyPage, _ types: String, full: Bool, at: Int) async throws -> ExternalPage {
        let wanted = types.split(separator: ",").map(String.init), clips = full ? try await clips(p.items) : nil
        return ExternalPage(titles: p.items.compactMap { title($0, wanted, full, clips: clips) },
                            next: p.count > 0 ? at + p.count : nil)          // 有的反代限制一页的条数：按它给的往后走，取到空的才算完
    }

    func ask(_ asked: [(String, String)], at: Int, limit: Int, full: Bool = false, patient: Bool = true) async throws -> EmbyPage {
        var q = asked + [("Limit", String(limit)), ("Fields", full ? Self.whole : Self.light),
                         ("EnableUserData", full ? "true" : "false"), ("EnableTotalRecordCount", "false"), ("EnableImageTypes", "Primary,Backdrop,Logo"), ("ImageTypeLimit", full ? "10" : "1")]
        if at > 0 { q.append(("StartIndex", String(at))) }
        return try Self.decode(try await call("GET", try items(), user(q), limit: Self.large, timeout: patient ? 40 : 20, turns: patient ? 2 : 1))
    }

    /// 按编号取、搜索时要的：电影、剧，和家庭视频、音乐视频
    private static let every = "Movie,Series,Video,MusicVideo"

    /// clips：写着 Video 的里面哪几个真是自己拍的（nil = 没问过：都是，只有 Jellyfin 上某部片的另一个版本不是）
    func title(_ i: EmbyItem, _ wanted: [String], _ full: Bool, clips: Set<String>? = nil) -> ExternalTitle? {
        guard i.type.map(wanted.contains) ?? (wanted.count == 1) else { return nil }
        let type = i.type ?? wanted[0]
        if type == "Series" { return show(i, full).map { .show($0) } }
        // 花絮也写着 Video：不单独算一部
        guard type != "Video" || i.extra == nil else { return nil }
        // 只看编号不行：自己拍的，服务器也会认错
        let other = kind == .jellyfin && Self.tmdb(i) != nil && EmbyNaming.shared(i.name, i.path) != nil
        return movie(i, full, clip: type == "MusicVideo" || type == "Video" && clips?.contains(i.id) ?? !other).map { .movie($0) }
    }

    /// Jellyfin 上一部电影不当头的那几个版本，种类写的也是 Video：看它在哪种库里。只有按编号取全的时候才碰得到
    private func clips(_ l: [EmbyItem]) async throws -> Set<String>? {
        guard kind == .jellyfin else { return nil }
        return Set(try await two(l.filter { $0.type == "Video" }.map(\.id)) { id -> String? in
            do {
                let up: [EmbyItem] = try Self.decode(try await self.call("GET", "/Items/\(Self.escape(id))/Ancestors", [("userId", try self.account())], turns: 2))
                return up.contains { ["homevideos", "musicvideos"].contains($0.collection ?? "") } ? id : nil
            } catch ExternalError.notFound { return nil } catch ExternalError.badResponse { return nil }
        }.compactMap { $0 })
    }

    /// 每个库各问一次（没选 = 整台问一次），结果接起来
    private func each(_ roots: [ExternalRoot], _ ask: @escaping @Sendable (String?, String) async throws -> [ExternalTitle]) async throws -> [ExternalTitle] {
        guard !roots.isEmpty else { return try await ask(nil, Self.every) }
        var seen = Set<String>()
        return try await two(roots.filter { !$0.isSets }) { try await ask($0.id, $0.kinds) }
            .flatMap { $0 }.filter { seen.insert($0.key).inserted }
    }

    /// 最多两个同时：服务器常常就是家里的 NAS，一边还在放片
    func two<A: Sendable, B: Sendable>(_ list: [A], _ work: @escaping @Sendable (A) async throws -> B) async throws -> [B] {
        try await withThrowingTaskGroup(of: (Int, B).self) { g in
            var out = [B?](repeating: nil, count: list.count), next = 0
            for i in 0..<min(2, list.count) { g.addTask { (i, try await work(list[i])) }; next += 1 }
            while let (i, b) = try await g.next() {
                out[i] = b
                let j = next
                if j < list.count { g.addTask { (j, try await work(list[j])) }; next += 1 }
            }
            return out.compactMap { $0 }
        }
    }

    /// 一样大的照原来的先后
    private static func stable<T>(_ l: [T], _ before: (T, T) -> Bool) -> [T] {
        l.enumerated().sorted { before($0.element, $1.element) || !before($1.element, $0.element) && $0.offset < $1.offset }.map(\.element)
    }

    // MARK: 电影

    /// clip：自己拍的、音乐视频。名字原样用，不去认它是哪一部
    private func movie(_ i: EmbyItem, _ full: Bool, clip: Bool) -> ExternalMovie? {
        // 分成几个文件的：片名后面带着「- cd1」
        let parts = i.parts.flatMap { $0 > 1 ? $0 : nil }, name = (i.type == "Video" && !clip ? EmbyNaming.shared(i.name, i.path) : nil) ?? i.name ?? EmbyNaming.stem(i.path)
        let (title, year) = clip ? (name, i.type == "MusicVideo" ? i.year : nil)
            : EmbyNaming.title(parts == nil ? name : ExternalParts.title(name), year: i.year ?? Self.year(i.premiere) ?? EmbyNaming.year(in: i.path))
        guard !i.isVirtual, !title.isEmpty else { return nil }
        var out = ExternalMovie(key: i.id, title: title, original: clip || i.original == title ? nil : i.original, year: year, tmdb: clip ? nil : Self.tmdb(i), imdb: clip ? nil : Self.imdb(i),
                                rating: Self.rating(i), runtime: Self.minutes(i.ticks), genres: i.genres.isEmpty ? nil : i.genres,
                                images: images(i), added: Self.date(i.created), files: [])
        if clip { out.clip = true }
        guard full else {
            // 列表里不问有几个版本、是什么音视频轨：文件名和条目自己写着的分辨率先用着，点开再取全的
            out.brief = true
            out.files = [ExternalFile(key: i.id, name: EmbyNaming.file(i, label: title, year: year), size: i.own.flatMap(Self.size),
                                      about: i.own.flatMap { Self.about($0, i.ticks) }, container: i.own.map(EmbyNaming.container) ?? "mkv", item: i.id, disc: i.own?.isDisc == true ? true : nil)]
            return out
        }
        var sources = Self.files(i)
        guard !sources.isEmpty else { return nil }
        // 问的是哪一个条目，那个版本就在最前：路径（观看进度跟着它）认的是条目的编号。Emby 4.7 不说哪一份是哪个条目，看是哪个文件
        if let n = sources.firstIndex(where: { ($0.item ?? $0.id) == i.id }) ?? sources.firstIndex(where: { $0.item == nil && i.path != nil && $0.path == i.path }) {
            sources.insert(sources.remove(at: n), at: 0)
        }
        var seen = Set<String>()
        out.files = sources.enumerated().compactMap { n, s in file(s, item: i.id, key: i.id, first: n == 0, label: title, year: year) }.filter { seen.insert($0.key).inserted }
        out.runtime = Self.minutes(i.ticks ?? sources[0].ticks)
        out.overview = i.overview
        let director = i.people.first { $0.type == "Director" }
        (out.director, out.directorID, out.studios) = (director?.name, director?.id, i.studios.isEmpty ? nil : i.studios)
        out.people = people(i, 12)
        out.state = i.state
        (out.parts, out.trailers, out.extras) = (parts, i.trailers, i.extras)
        out.images?.stills = stills(i)
        // Jellyfin 10.8 上不当头的那个版本只说得出它自己：别的几份还有没有，不知道
        if i.type == "Video", !clip { out.brief = true }
        return out
    }

    /// 能放的那几份：光盘的空壳不算
    private static func files(_ i: EmbyItem) -> [EmbySource] { i.sources.filter { !$0.isPlaceholder } }

    private func file(_ s: EmbySource, item: String, key: String, first: Bool, label: String, year: Int?) -> ExternalFile? {
        guard first || s.id != nil else { return nil }
        return ExternalFile(key: first ? key : "\(key)~\(s.id ?? "")", name: EmbyNaming.file(s, label: label, year: year), size: Self.size(s),
                            about: Self.about(s), container: EmbyNaming.container(s), item: s.item ?? (first ? key : item), source: s.id, disc: s.isDisc ? true : nil)
    }

    /// .strm 的大小 Jellyfin 报的是那个小文本文件的
    static func size(_ s: EmbySource) -> Int64? { s.size.flatMap { $0 > 4096 ? $0 : nil } }

    /// 没写大小、但服务器探过的（放过一次的 .strm）：码率 × 片长
    static func about(_ s: EmbySource, _ ticks: Int64? = nil) -> Int64? {
        guard size(s) == nil, let r = s.rate, (1..<1_000_000_000).contains(r), let t = s.ticks ?? ticks, (1..<Int64(1e13)).contains(t) else { return nil }
        return Int64(Double(r) / 8 * Double(t) / 10_000_000)
    }

    private static func pixels(_ s: EmbySource) -> Int {
        guard let v = s.streams.first(where: { $0.type == "Video" }) else { return 0 }
        return min(max(v.width ?? 0, 0), 100_000) * min(max(v.height ?? 0, 0), 100_000)
    }

    // MARK: 剧

    /// 有哪几季不在这里：点开再问（seasons）
    private func show(_ i: EmbyItem, _ full: Bool) -> ExternalShow? {
        let (title, year) = EmbyNaming.title(i.name ?? EmbyNaming.last(i.path), year: i.year ?? Self.year(i.premiere) ?? EmbyNaming.year(in: i.path))
        guard !title.isEmpty else { return nil }
        var art = images(i)
        if full { art?.stills = stills(i) }
        return ExternalShow(key: i.id, title: title, original: i.original == title ? nil : i.original, year: year, tmdb: Self.tmdb(i), imdb: Self.imdb(i),
                            overview: i.overview, rating: Self.rating(i), genres: i.genres.isEmpty ? nil : i.genres, studios: i.studios.isEmpty ? nil : i.studios, people: people(i, 12), images: art,
                            added: Self.date(i.updated) ?? Self.date(i.created), seasons: [], brief: full ? nil : true, trailers: i.trailers, extras: i.extras, state: i.state)
    }

    // MARK: 零碎

    /// 图多半不用登录就能取，要登录的由取图的那头带上（ExternalImageTrust.fetch）：地址里不放令牌。要多宽的由用的地方改（ExternalImages.sized）
    func image(_ id: String, _ type: String, _ tag: String?, _ width: Int) -> String? {
        tag.map { "\(base)/Items/\(Self.escape(id))/Images/\(type)?tag=\(Self.escape($0))&maxWidth=\(width)&quality=90" }
    }

    private func images(_ i: EmbyItem) -> ExternalImages? {
        let m = ExternalImages(poster: image(i.id, "Primary", i.primary, 780), backdrop: image(i.id, "Backdrop/0", i.backdrops.first, 1280), logo: image(i.id, "Logo", i.logo, 500))
        return m.poster == nil && m.backdrop == nil && m.logo == nil ? nil : m
    }

    /// 头部用的是第一张，其余的当剧照
    private func stills(_ i: EmbyItem) -> [String]? {
        let l = i.backdrops.indices.dropFirst().compactMap { image(i.id, "Backdrop/\($0)", i.backdrops[$0], 1280) }
        return l.isEmpty ? nil : l
    }

    private func people(_ i: EmbyItem, _ most: Int) -> [ExternalPerson]? {
        let l = i.people.filter { $0.type == "Actor" }.prefix(most).map { p in ExternalPerson(name: p.name, role: p.role, image: p.id.flatMap { image($0, "Primary", p.tag, 300) }, id: p.id) }
        return l.isEmpty ? nil : Array(l)
    }

    /// 值里偶尔夹着别的（「438631-dune」）；TmdbCollection 是系列的编号，不能当成它
    private static func tmdb(_ i: EmbyItem) -> Int? {
        let own = (i.ids["tmdb"] ?? i.ids["themoviedb"]).flatMap { Int($0.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }) }
        return own.flatMap { $0 > 0 ? $0 : nil } ?? EmbyNaming.tmdb(in: i.path) ?? EmbyNaming.tmdb(in: i.name)
    }

    private static func imdb(_ i: EmbyItem) -> String? {
        i.ids["imdb"].flatMap { $0.hasPrefix("tt") && $0.count > 6 && $0.dropFirst(2).allSatisfy(\.isNumber) ? $0 : nil }
    }

    private static func rating(_ i: EmbyItem) -> Double? { i.rating.flatMap { $0 > 0 && $0 <= 10 ? $0 : nil } }
    static func minutes(_ ticks: Int64?) -> Int? { ticks.flatMap { $0 > 0 ? Int(($0 / 600_000_000) + ($0 % 600_000_000 >= 300_000_000 ? 1 : 0)) : nil }.flatMap { $0 > 0 ? $0 : nil } }
    private static func year(_ s: String?) -> Int? { s.flatMap { Int($0.prefix(4)) }.flatMap { $0 > 1870 ? $0 : nil } }

    // MARK: 时间

    /// 服务器给的带着 7 位小数（「2026-12-22T20:08:34.8006199Z」），App 的日期格式器不认：去掉
    static func date(_ s: String?) -> String? {
        guard let s, s.count >= 19, !s.hasPrefix("0001") else { return nil }
        let head = String(s.prefix(19)), tail = s.dropFirst(19).drop { $0 == "." || $0.isNumber }
        guard head.dropFirst(4).first == "-", head.dropFirst(10).first == "T" else { return nil }
        if tail.isEmpty || tail == "Z" || tail == "+00:00" { return head + "Z" }
        return formatter("yyyy-MM-dd'T'HH:mm:ssXXXXX").date(from: head + tail).map { formatter("yyyy-MM-dd'T'HH:mm:ss'Z'").string(from: $0) }
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = format
        return f
    }
}
