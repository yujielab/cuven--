import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 清单：有哪些库、每个库里的电影和剧。
///
/// 每个库分开取，不图省事整台一起要：用户在服务器上藏起来的库、没选的库不能混进来。
/// 剧先取季、再取全部分集的最少几个字段来数集数：季上自带的集数（ChildCount）两家都要逐季现算，季一多很慢，只在集数太多时才用它
extension EmbyClient {
    /// 清单里的东西换了收法就加一：存着的旧清单不再算「没变过」
    static let edition = 1
    /// 一次要多少条。电影带着音视频轨，一条几 KB 到几十 KB；数集数的一条不到 1 KB
    static let page = 300, thin = 1000
    /// 一个库的集数不超过这么多就一集集数（每千集一个请求）；最多翻多少季
    static let countable = 8000, mostSeasons = 12_000

    // MARK: 有哪些库

    /// 只要放电影、剧集的，和不分种类的（混合）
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
            case "movies": type = "movies"
            case "tvshows": type = "tvshows"
            case "", "mixed", "unknown": type = "mixed"
            default: return nil
            }
            return ExternalRoot(id: i.id, name: i.name ?? "", type: type)
        }
    }

    // MARK: 整份清单

    /// roots 是空的 = 全部。没变过的原样还回 previous，只花两三个小请求
    func catalog(roots: [ExternalRoot], previous: ExternalCatalog?, progress: (@Sendable (Double) -> Void)?) async throws -> ExternalCatalog {
        var mark = try await look(roots), now: [ExternalRoot]?, picked = roots
        if roots.count == 1, mark.total <= 0 {
            // 管理员把库删了重建，编号就变了：按名字认。旧编号 Emby 不报错，回的是空的
            now = try await libraries()
            picked = Self.match(roots, now ?? [])
            if picked != roots, !picked.isEmpty { mark = try await look(picked) }
        }
        if let p = previous, p.version == ExternalCatalog.current, let s = p.stamp, try await same(s, mark, picked) { return p }

        if now == nil { now = try await libraries() }
        let chosen = roots.isEmpty ? now ?? [] : Self.match(roots, now ?? [])
        if chosen.isEmpty, !roots.isEmpty { throw ExternalError.notFound }
        let films = chosen.filter { $0.type != "tvshows" }, series = chosen.filter { $0.type != "movies" }
        let meter = Meter(films.count + series.count * 3, progress)
        var out = ExternalCatalog()

        let heads = try await two(films) { r in
            try await self.head(r.id, "Movie", Self.films, Self.page, meter) { self.movie($0) }
        }
        var seen = Set<String>()
        for (h, most) in zip(heads, Self.share(heads.map(\.total), ExternalLimits.movies)) {
            if most < h.total { out.truncated = true }
            out.movies += try await rest(h, most, meter).filter { seen.insert($0.key).inserted }
        }

        let first = try await two(series) { r in
            try await self.head(r.id, "Series", Self.shows, Self.page, meter) { self.show($0) }
        }
        seen = []
        for (i, most) in Self.share(first.map(\.total), ExternalLimits.shows).enumerated() {
            if most < first[i].total { out.truncated = true }
            let list = try await rest(first[i], most, meter)
            out.shows += try await fill(list, series[i].id, meter).filter { seen.insert($0.key).inserted }
        }

        out.movies.sort { ($0.added ?? "", $1.key) > ($1.added ?? "", $0.key) }
        out.shows.sort { ($0.added ?? "", $1.key) > ($1.added ?? "", $0.key) }
        out.stamp = mark.text
        meter.finish()
        return out
    }

    private static func match(_ roots: [ExternalRoot], _ now: [ExternalRoot]) -> [ExternalRoot] {
        var out: [ExternalRoot] = []
        for r in roots { if let m = now.first(where: { $0.id == r.id }) ?? now.first(where: { $0.name == r.name && $0.type == r.type }), !out.contains(m) { out.append(m) } }
        return out
    }

    /// 几个库各收多少：加起来不超的全收；超了按各自的多少分，哪个库都不会一部没有
    static func share(_ totals: [Int], _ cap: Int) -> [Int] {
        let all = totals.reduce(0, +)
        return all <= cap ? totals : totals.map { $0 == 0 ? 0 : max(1, $0 * cap / all) }
    }

    // MARK: 变过没有

    private struct Mark { var text: String, total: Int, files: Int }

    /// 只选了一个库的只看那个库；几个的看整台（每个库都问一遍就不便宜了）：多取一次总比漏了好
    private func scope(_ roots: [ExternalRoot]) -> [(String, String)] {
        let films = roots.isEmpty || roots.contains { $0.type != "tvshows" }, shows = roots.isEmpty || roots.contains { $0.type != "movies" }
        var q = [("Recursive", "true"), ("IncludeItemTypes", ((films ? ["Movie"] : []) + (shows ? ["Series", "Season", "Episode"] : [])).joined(separator: ",")), ("Limit", "0")]
        if roots.count == 1 { q.append(("ParentId", roots[0].id)) }
        return q
    }

    private func look(_ roots: [ExternalRoot]) async throws -> Mark {
        let q = scope(roots)
        var total = -1, clock: Date?
        do {
            let (d, res) = try await reply("GET", items(), user(q), timeout: 60)
            total = (try Self.decode(d) as EmbyPage).total ?? -1
            clock = Self.clock(res.value(forHTTPHeaderField: "Date"))
        } catch let e as ExternalError where e.isAnswer { }        // 选的那个库没了，或者这一版不会答：当作不知道
        var files = 0
        if kind != .jellyfin {
            // Emby 把同一部的几个版本并成一条，删掉其中一个版本时条数、修改时间都不动；不带用户问的总数是按文件算的，会变
            let c: EmbyCounts? = try? Self.decode(try await call("GET", "/Items/Counts"))
            if let c { files = (roots.isEmpty || roots.contains { $0.type != "tvshows" } ? c.movies : 0) + (roots.isEmpty || roots.contains { $0.type != "movies" } ? c.shows + c.episodes : 0) }
        }
        // 用服务器自己的钟，往前让两分钟：正在写库的那几条可能稍后才落下时间
        let at = Self.iso(clock.map { $0.addingTimeInterval(-120) } ?? Date().addingTimeInterval(-900))
        let sign = ExternalPath.hash(([String(Self.edition), kind.rawValue, base, userId ?? ""] + roots.map(\.id).sorted()).joined(separator: "|"))
        return Mark(text: "\(sign)|\(total)|\(files)|\(at)", total: total, files: files)
    }

    /// 条数一样、从上次到现在没有一条存过（改资料、换图、换文件都会存；看过、放到哪儿不算）
    private func same(_ old: String, _ now: Mark, _ roots: [ExternalRoot]) async throws -> Bool {
        let a = old.components(separatedBy: "|"), b = now.text.components(separatedBy: "|")
        guard a.count == 4, b.count == 4, a[0] == b[0], a[1] == b[1], a[2] == b[2], now.total >= 0 else { return false }
        // 不带 ForUser 的那一个，Jellyfin 10.8 永远回 0 条、10.10 直接报 500；带的那一个，Emby 4.7 把看过的也算进来
        let since = kind == .jellyfin ? "minDateLastSavedForUser" : "MinDateLastSaved"
        do {
            let d = try await call("GET", items(), user(scope(roots) + [(since, a[3])]), timeout: 60)
            return (try Self.decode(d) as EmbyPage).total == 0
        } catch let e as ExternalError where e.isAnswer { return false }        // 答不上来就当变过了：整份取一次，不能从此不更新
    }

    // MARK: 一页页取

    /// Emby 要带着用户问（/Users/…/Items），不然几个版本不并在一起
    func items() throws -> String {
        let u = try account()
        return kind == .jellyfin ? "/Items" : "/Users/\(u)/Items"
    }

    /// 还没播的、缺的集是空壳，数总数时也不要
    func user(_ q: [(String, String)]) -> [(String, String)] {
        q + (kind == .jellyfin ? [("userId", userId ?? ""), ("isMissing", "false"), ("collapseBoxSetItems", "false")] : [("GroupItemsIntoCollections", "false")])
    }

    private static let films = "ProviderIds,Overview,Genres,People,OriginalTitle,DateCreated,MediaSources,Path"
        + ",AlternateMediaSources,ProductionYear,PremiereDate,CommunityRating"          // 这一行 Emby 要点名才给，Jellyfin 本来就给
    private static let shows = "ProviderIds,Overview,Genres,People,OriginalTitle,DateCreated,Path,ProductionYear,PremiereDate,CommunityRating"

    /// 取到一半的一种条目
    private struct Run<T: Sendable>: Sendable {
        var total: Int
        var list: [T]
        /// 下一页从第几条起；一页多少条
        var next: Int, size: Int
        var load: @Sendable (Int, Int) async throws -> (list: [T], count: Int, total: Int?)
    }

    /// 头一页，顺带知道一共多少。convert 当场就把整条换成要留下的样子：原始的一页有好几 MB，不攒着
    private func head<T: Sendable>(_ root: String, _ type: String, _ fields: String, _ size: Int, _ meter: Meter,
                                   _ convert: @escaping @Sendable (EmbyItem) -> T?) async throws -> Run<T> {
        let path = try items()
        var q = [("ParentId", root), ("Recursive", "true"), ("IncludeItemTypes", type), ("SortBy", "DateCreated,SortName"), ("SortOrder", "Descending"),
                 ("Fields", fields), ("EnableUserData", "false")]
        q += type == "Episode" ? [("EnableImages", "false")] : [("EnableImageTypes", "Primary,Backdrop,Logo"), ("ImageTypeLimit", "1")]
        let query = user(q)
        let load: @Sendable (Int, Int) async throws -> (list: [T], count: Int, total: Int?) = { at, n in
            let d = try await self.call("GET", path, query + [("StartIndex", String(at)), ("Limit", String(n))], limit: Self.large, timeout: 60, turns: 3)
            let p: EmbyPage = try Self.decode(d)
            meter.tick()
            return (p.items.compactMap { $0.type == nil || $0.type == type ? convert($0) : nil }, p.count, p.total)
        }
        let p = try await load(0, size)
        // 有的反代限制一页的条数：往后按它给的来
        return Run(total: max(p.total ?? p.count, p.count), list: p.list, next: p.count, size: p.count > 0 ? min(size, p.count) : size, load: load)
    }

    /// 剩下的页，一共最多 most 条
    private func rest<T: Sendable>(_ run: Run<T>, _ most: Int, _ meter: Meter) async throws -> [T] {
        let end = min(run.total, most), load = run.load, size = run.size
        guard run.next > 0, run.next < end else { return Array(run.list.prefix(most)) }
        let starts = Array(stride(from: run.next, to: end, by: size))
        meter.expect(starts.count)
        return run.list + (try await two(starts) { try await load($0, min(size, end - $0)).list }).flatMap { $0 }
    }

    /// 最多两个同时：服务器常常就是家里的 NAS，一边还在放片
    private func two<A: Sendable, B: Sendable>(_ list: [A], _ work: @escaping @Sendable (A) async throws -> B) async throws -> [B] {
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

    /// 进度只往前走：要取多少页是边取边知道的
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock(), report: (@Sendable (Double) -> Void)?
        private var all: Int, done = 0, shown = 0.0

        init(_ n: Int, _ r: (@Sendable (Double) -> Void)?) { all = max(n, 1); report = r }

        func expect(_ n: Int) { lock.lock(); all += n; lock.unlock() }

        func tick() {
            lock.lock()
            done += 1
            shown = max(shown, min(0.99, Double(done) / Double(all)))
            let v = shown
            lock.unlock()
            report?(v)
        }

        func finish() { report?(1) }
    }

    // MARK: 电影

    private func movie(_ i: EmbyItem) -> ExternalMovie? {
        let (title, year) = EmbyNaming.title(i.name ?? EmbyNaming.stem(i.path), year: i.year ?? Self.year(i.premiere) ?? EmbyNaming.year(in: i.path))
        guard !i.isVirtual, !title.isEmpty else { return nil }
        var sources = Self.files(i)
        guard !sources.isEmpty else { return nil }
        // Emby 的每个版本是一个条目，拿哪个当代表跟着排序变：一律认编号最小的，路径（观看进度跟着它）才不会变。
        // Jellyfin 的代表就是条目自己
        let key = kind == .jellyfin ? i.id : sources.compactMap(\.item).min { ($0.count, $0) < ($1.count, $1) } ?? i.id
        if let n = sources.firstIndex(where: { ($0.item ?? $0.id) == key }) { sources.insert(sources.remove(at: n), at: 0) }
        var seen = Set<String>()
        let files = sources.enumerated().compactMap { n, s in file(s, item: i.id, key: key, first: n == 0, label: title, year: year) }.filter { seen.insert($0.key).inserted }
        let cast = people(i, 12)
        return ExternalMovie(key: key, title: title, original: i.original == title ? nil : i.original, year: year, tmdb: Self.tmdb(i), imdb: Self.imdb(i),
                             overview: i.overview, rating: Self.rating(i), runtime: Self.minutes(i.ticks ?? sources[0].ticks), genres: i.genres.isEmpty ? nil : i.genres,
                             director: i.people.first { $0.type == "Director" }?.name, people: cast, images: images(i), added: Self.date(i.created), files: files)
    }

    /// 能放的那几份：光盘的空壳不算
    private static func files(_ i: EmbyItem) -> [EmbySource] { i.sources.filter { !$0.isPlaceholder } }

    private func file(_ s: EmbySource, item: String, key: String, first: Bool, label: String, year: Int?) -> ExternalFile? {
        guard first || s.id != nil else { return nil }
        return ExternalFile(key: first ? key : "\(key)~\(s.id ?? "")", name: EmbyNaming.file(s, label: label, year: year), size: Self.size(s),
                            container: EmbyNaming.container(s), item: s.item ?? (first ? key : item), source: s.id, disc: s.isDisc ? true : nil)
    }

    /// .strm 的大小 Jellyfin 报的是那个小文本文件的
    static func size(_ s: EmbySource) -> Int64? { s.size.flatMap { $0 > 4096 ? $0 : nil } }

    // MARK: 剧

    /// 服务器原来的剧名：认季和集是谁的要用（见 fill）
    private struct Row: Sendable { var show: ExternalShow, name: String }

    private func show(_ i: EmbyItem) -> Row? {
        let (title, year) = EmbyNaming.title(i.name ?? EmbyNaming.last(i.path), year: i.year ?? Self.year(i.premiere) ?? EmbyNaming.year(in: i.path))
        guard !title.isEmpty else { return nil }
        return Row(show: ExternalShow(key: i.id, title: title, original: i.original == title ? nil : i.original, year: year, tmdb: Self.tmdb(i), imdb: Self.imdb(i),
                                      overview: i.overview, rating: Self.rating(i), genres: i.genres.isEmpty ? nil : i.genres, people: people(i, 12), images: images(i),
                                      added: Self.date(i.created), seasons: []),
                   name: i.name ?? "")
    }

    /// 数集数、配季用的，只有最少的几样
    private struct Episode: Sendable { var id: String, series: String?, name: String?, home: String?, season: Int?, number: Int?, added: String? }
    private struct Season: Sendable { var one: ExternalSeason, series: String?, name: String?, number: Int? }
    private struct Slot: Hashable { var show: Int, season: Int? }

    /// 给这个库的剧配上季和每季的集数。没有能放的集的季不要，一季都没有的剧也不要
    private func fill(_ rows: [Row], _ root: String, _ meter: Meter) async throws -> [ExternalShow] {
        guard !rows.isEmpty else { return [] }
        // 新的在前：集数太多、不全取的时候，头一页也够知道哪几季最近添了集
        let recent = try await head(root, "Episode", "DateCreated", Self.thin, meter) { i in
            i.isVirtual ? nil : Episode(id: i.id, series: i.series, name: i.seriesName, home: i.season, season: i.parentNumber, number: i.number, added: Self.date(i.created))
        }
        let exact = recent.total <= Self.countable
        let episodes = exact ? try await rest(recent, recent.total, meter) : recent.list
        let h = try await head(root, "Season", "DateCreated,ProviderIds,ProductionYear" + (exact ? "" : ",ChildCount"), exact ? Self.thin : Self.page, meter) { i in
            // 没有资料的季，Jellyfin 写的年份是文件的日期，不要
            Season(one: ExternalSeason(number: i.number ?? 0, key: i.id, name: i.name, year: i.ids.isEmpty ? nil : i.year, added: Self.date(i.created),
                                       count: i.children ?? 0, episodes: [], poster: self.image(i.id, "Primary", i.primary, 780)),
                   series: i.series, name: i.seriesName, number: i.number)
        }
        let seasons = try await rest(h, Self.mostSeasons, meter)

        // 一部剧分在两块盘上时服务器并成一条，可是另一块盘上的季和集还写着自己那边的剧编号，列表里没有：只好按剧名认。
        // 几部同名的分不清是谁的，不认
        var owner: [String: Int] = [:], named: [String: Int] = [:]
        for (n, r) in rows.enumerated() {
            owner[r.show.key] = n
            named[r.name] = named[r.name] == nil ? n : -1
        }
        func direct(_ series: String?) -> Int? { series.flatMap { owner[$0] } }
        func byName(_ name: String?) -> Int? { name.flatMap { named[$0] }.flatMap { $0 >= 0 ? $0 : nil } }

        var place: [String: Slot] = [:]
        for s in seasons { if let n = direct(s.series) ?? byName(s.name), let k = s.one.key { place[k] = Slot(show: n, season: s.number) } }
        // 同一集放重了的（1080p 和 4K 各一个文件）只算一集
        var numbers: [Slot: Set<Int>] = [:], loose: [Slot: Int] = [:], newest: [Slot: String] = [:], seen = Set<String>()
        for e in episodes where seen.insert(e.id).inserted {
            guard let slot = e.home.flatMap({ place[$0] }) ?? (direct(e.series) ?? byName(e.name)).map({ Slot(show: $0, season: e.season) }) else { continue }
            if let n = e.number { numbers[slot, default: []].insert(n) } else { loose[slot, default: 0] += 1 }
            newest[slot] = max(newest[slot] ?? "", e.added ?? "")
        }

        var out = rows.map(\.show), unknown: [Int: ExternalSeason] = [:]
        // 自己名下的先来；靠名字认的后来，那个季号已经有了的不再加
        for own in [true, false] {
            for s in seasons {
                let mine = direct(s.series)
                guard (mine != nil) == own, let n = mine ?? byName(s.name) else { continue }
                let slot = Slot(show: n, season: s.number)
                var one = s.one
                if exact { one.count = (numbers[slot]?.count ?? 0) + (loose[slot] ?? 0) }
                guard one.count > 0 else { continue }
                // 添了新的一集，这一季就算刚更新
                if let d = newest[slot], !d.isEmpty { one.added = d }
                if s.number == nil {
                    if unknown[n] == nil { unknown[n] = one }
                } else if let k = out[n].seasons.firstIndex(where: { $0.number == one.number }) {
                    guard own else { continue }
                    // 同一季分成了两个条目（「Season 1」和「Season 01」）：并成一季，取集的时候按季号取
                    out[n].seasons[k].key = nil
                    if !exact { out[n].seasons[k].count += one.count }
                } else {
                    out[n].seasons.append(one)
                }
            }
        }
        // 没写第几季的：只有它就当第 1 季，不然放进特别篇那一格
        for (n, s) in unknown {
            var one = s
            let used = Set(out[n].seasons.map(\.number))
            one.number = used.isEmpty ? 1 : !used.contains(0) ? 0 : !used.contains(1) ? 1 : (used.max() ?? 0) &+ 1
            out[n].seasons.append(one)
        }
        for n in out.indices {
            out[n].seasons.sort { $0.number < $1.number }
            out[n].added = out[n].seasons.compactMap(\.added).max() ?? out[n].added
        }
        return out.filter { !$0.seasons.isEmpty }
    }

    // MARK: 一季里的每一集

    func episodes(show: ExternalShow, season: ExternalSeason) async throws -> [ExternalEpisode] {
        _ = try account()
        var q = [("UserId", userId ?? ""), ("Fields", "Overview,MediaSources,AlternateMediaSources,Path"), ("EnableUserData", "false"),
                 ("EnableImageTypes", "Primary"), ("ImageTypeLimit", "1"), ("IsMissing", "false")]
        q.append(season.key.map { ("SeasonId", $0) } ?? ("Season", String(season.number)))
        let d = try await call("GET", "/Shows/\(Self.escape(show.key))/Episodes", q, limit: Self.large, timeout: 60, turns: 2)
        let all = (try Self.decode(d) as EmbyPage).items.filter { !$0.isVirtual && !Self.files($0).isEmpty }
        // 「在季里显示特别篇」开着时，这一季里还夹着第 0 季的几集，集号会撞
        let own = all.filter { $0.parentNumber == nil || $0.parentNumber == season.number || $0.season != nil && $0.season == season.key }
        var best: [Int: (item: EmbyItem, source: EmbySource, pixels: Int)] = [:], order: [Int] = []
        var spare = (all.compactMap(\.number).max() ?? 0) &+ 1
        for i in own.isEmpty ? all : own {
            // 同一集有几份的（几个版本，或者放重了）取清楚的那份；一个文件里有两集的按头一集算
            guard let s = Self.files(i).max(by: { Self.pixels($0) < Self.pixels($1) }) else { continue }
            let n = i.number ?? spare
            if i.number == nil { spare &+= 1 }
            if let b = best[n], b.pixels >= Self.pixels(s) { continue }
            if best[n] == nil { order.append(n) }
            best[n] = (i, s, Self.pixels(s))
        }
        return order.sorted().compactMap { n in
            guard let (i, s, _) = best[n] else { return nil }
            let first = kind == .jellyfin ? s.id == nil || s.id == i.id : s.item == nil || s.item == i.id
            let label = show.title + String(format: " S%02dE%02d", season.number, n)
            guard let f = file(s, item: i.id, key: i.id, first: first, label: label, year: nil) else { return nil }
            // 没有资料的，名字就是文件名（有几份的，是其中哪一份的说不准）
            let files = Self.files(i).flatMap { [$0.name ?? "", EmbyNaming.stem($0.path)] }
            let name = i.name.flatMap { files.contains($0) ? nil : $0 }
            return ExternalEpisode(number: n, name: name, overview: i.overview, still: image(i.id, "Primary", i.primary, 780), runtime: Self.minutes(i.ticks ?? s.ticks), file: f)
        }
    }

    private static func pixels(_ s: EmbySource) -> Int {
        guard let v = s.streams.first(where: { $0.type == "Video" }) else { return 0 }
        return min(max(v.width ?? 0, 0), 100_000) * min(max(v.height ?? 0, 0), 100_000)
    }

    // MARK: 零碎

    /// 图不用登录就能取，地址里不放令牌
    private func image(_ id: String, _ type: String, _ tag: String?, _ width: Int) -> String? {
        tag.map { "\(base)/Items/\(Self.escape(id))/Images/\(type)?tag=\(Self.escape($0))&maxWidth=\(width)&quality=90" }
    }

    private func images(_ i: EmbyItem) -> ExternalImages? {
        let m = ExternalImages(poster: image(i.id, "Primary", i.primary, 780), backdrop: image(i.id, "Backdrop/0", i.backdrop, 1280), logo: image(i.id, "Logo", i.logo, 500))
        return m.poster == nil && m.backdrop == nil && m.logo == nil ? nil : m
    }

    private func people(_ i: EmbyItem, _ most: Int) -> [ExternalPerson]? {
        let l = i.people.filter { $0.type == "Actor" }.prefix(most).map { p in ExternalPerson(name: p.name, role: p.role, image: p.id.flatMap { image($0, "Primary", p.tag, 300) }) }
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
        return formatter("yyyy-MM-dd'T'HH:mm:ssXXXXX").date(from: head + tail).map(iso)
    }

    static func iso(_ d: Date) -> String { formatter("yyyy-MM-dd'T'HH:mm:ss'Z'").string(from: d) }
    /// HTTP 的 Date 头
    private static func clock(_ s: String?) -> Date? { s.flatMap { formatter("EEE, dd MMM yyyy HH:mm:ss 'GMT'").date(from: $0) } }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = format
        return f
    }
}

private extension ExternalError {
    /// 服务器答了话，只是这一句它不会（不是断了网、登录过期、取消了）
    var isAnswer: Bool {
        switch self {
        case .notFound, .badResponse, .server, .forbidden: return true
        default: return false
        }
    }
}
