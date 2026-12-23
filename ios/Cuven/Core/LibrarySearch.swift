import Foundation
import Observation

/// 片库的片名索引：每部片叫过的几个名字（中文、英文、原名、文件名里的），加上拼音。片库换了才重建，都在后台算
struct TitleIndex: Sendable {
    /// 主线程上抄下来的一部
    struct Raw: Sendable {
        var isMovie: Bool
        var path: String
        var names: [String?]
        /// 电影的文件名：里面的片名要跑正则，放到后台去读
        var file: String?
        var year: Int?
        var season: Int?
    }

    struct Row: Sendable {
        var isMovie: Bool
        var path: String
        var names: TitleText.Names
        var year: Int?
        var season: Int?
    }

    struct Match: Sendable {
        /// 第几行（rows）
        var row: Int
        var score: Int
    }

    private(set) var rows: [Row] = []

    init(_ list: [Raw] = []) {
        rows = list.map { r in Row(isMovie: r.isMovie, path: r.path, names: TitleText.Names(r.names + [r.file.map { FileName.title($0) }]), year: r.year, season: r.season) }
    }

    /// 补上拼音。known：以前算过的（片名 → 拼音）
    mutating func spell(_ known: inout [String: [(full: String, initials: String)]]) {
        for i in rows.indices {
            let key = rows[i].names.bare.joined(separator: "|")
            if known[key] == nil { known[key] = rows[i].names.bare.compactMap { TitleText.pinyin($0) } }
            rows[i].names.pinyin = known[key] ?? []
        }
    }

    func find(_ q: TitleText.Query) -> [Match] {
        rows.indices.compactMap { i in
            let s = TitleText.score(q, rows[i].names, year: rows[i].year)
            return s > 0 ? Match(row: i, score: s) : nil
        }
    }
}

/// 索引建一次用很久：片库、剧集表、剧集资料变了才重建。先给不带拼音的（马上就有），拼音在后面补
@MainActor
final class TitleIndexer {
    static let shared = TitleIndexer()

    private var key = ""
    private var index: Task<TitleIndex, Never>?
    private var spelled: Task<TitleIndex, Never>?
    private var known: [String: [(full: String, initials: String)]] = [:]

    /// wait：只写了英文字母的（可能是拼音）等拼音那一份
    func index(_ model: AppModel, spelled wait: Bool) async -> TitleIndex {
        if key != model.titleKey || index == nil {
            key = model.titleKey
            let raw = model.titleRows(), known = known
            let first = Task.detached(priority: .userInitiated) { TitleIndex(raw) }
            index = first
            spelled = Task.detached(priority: .utility) {
                var one = await first.value, known = known
                one.spell(&known)
                await self.keep(known)
                return one
            }
        }
        if wait, let s = spelled { return await s.value }
        return await index?.value ?? TitleIndex()
    }

    private func keep(_ k: [String: [(full: String, initials: String)]]) { known = k }
}

/// 搜索（用户要求 2026-12-23「改进聚合搜索」）：一句话同时问片库、用户的每台媒体服务器和影片库索引，同一部只出一张卡。
/// · 片库里的马上出；停下打字才去问服务器，谁先回话先并谁的，慢的、连不上的不耽误别的；
/// · 服务器只会按名字的开头找，换个叫法就找不到：影片库索引认出来的那几部，再拿 TMDB 编号去各台问一遍，有的放进结果，
///   哪儿都没有的才是「可请求添加」
@MainActor
@Observable
final class LibrarySearch {
    /// 一部。local：片库里的（同一部服务器上也有的，用片库这一张）
    struct Found {
        var entry: HomeEntry
        var names: TitleText.Names
        var year: Int
        var score: Int
        var local: Bool
    }

    private struct Hit {
        var found: Found
        var id: Int?
        var order: Int
    }

    /// 最像的在前
    private(set) var hits: [HomeEntry] = []
    /// 影片库索引里对得上的（已经有的由页面滤掉）
    private(set) var catalog: [CatalogItem] = []
    /// 影片库索引没问到
    private(set) var failed = false
    /// 还有没回话的
    private(set) var busy = false
    /// 没连上的服务器
    private(set) var silent: [String] = []
    /// 现在这些结果是哪句话的
    private(set) var shown = ""

    @ObservationIgnored private var list: [Hit] = []
    @ObservationIgnored private var slots: [String: Int] = [:]
    @ObservationIgnored private var turn = 0

    private var store: ExternalStore { .shared }

    func run(_ raw: String, _ model: AppModel) async {
        let q = TitleText.Query(raw)
        turn &+= 1
        let mine = turn
        guard !q.isEmpty else { reset([], []); shown = raw; busy = false; return }
        busy = true
        let local = await model.titles(like: q)
        guard mine == turn, !Task.isCancelled else { return }
        // 接着打字：别处找来的里还对得上的先留着，不闪一下又回来
        let kept = list.filter { !$0.found.local }.compactMap { h -> Found? in
            var f = h.found
            f.score = TitleText.score(q, f.names, year: f.year == 0 ? nil : f.year)
            return f.score > 0 ? f : nil
        }
        reset(local + kept, catalog.filter { TitleText.score(q, TitleText.Names([$0.title]), year: Int($0.year.prefix(4))) > 0 }, model)
        shown = raw
        guard !DemoData.enabled else { busy = false; return }
        // 打字时不每个字都去问
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard mine == turn, !Task.isCancelled else { return }
        await withTaskGroup(of: Void.self) { g in
            for s in store.reachable { g.addTask { await self.ask(s, q, model, mine) } }
            g.addTask { await self.askIndex(raw, q, model, mine) }
        }
        guard mine == turn, !Task.isCancelled else { return }
        busy = false
    }

    /// 片库刚读好、刚更新（冷启动直接来搜的、服务器这会儿才回来的）：片库里的补进来，别的不动
    func refresh(_ model: AppModel) async {
        let q = TitleText.Query(shown), mine = turn
        guard !q.isEmpty else { return }
        let local = await model.titles(like: q)
        guard mine == turn else { return }
        add(local, model)
    }

    private func reset(_ found: [Found], _ items: [CatalogItem], _ model: AppModel? = nil) {
        list = []; slots = [:]
        failed = false
        if !silent.isEmpty { silent = [] }
        if catalog != items { catalog = items }
        if let model, !found.isEmpty { add(found, model) } else if !hits.isEmpty { hits = [] }
    }

    /// 一台服务器
    private func ask(_ s: ExternalServer, _ q: TitleText.Query, _ model: AppModel, _ mine: Int) async {
        do {
            let titles = try await store.search(q, on: s)
            guard mine == turn, !Task.isCancelled else { return }
            let cards = await store.cards(s.id, titles)
            guard mine == turn, !Task.isCancelled else { return }
            add(cards.compactMap { Self.found($0.title, $0.entry, q, model, sure: false) }, model)
        } catch {
            guard mine == turn, !Task.isCancelled, ExternalStore.plain(error) != .cancelled else { return }
            silent.append(s.name)
        }
    }

    /// 影片库索引：它认得别的叫法。里面片库没有的，再按编号去服务器上问
    private func askIndex(_ raw: String, _ q: TitleText.Query, _ model: AppModel, _ mine: Int) async {
        let r = try? await RequestAPI.catalog(src: "all", query: raw)
        guard mine == turn, !Task.isCancelled else { return }
        failed = r == nil
        let items = r ?? []
        for i in items { if let s = i.req { RequestStore.shared.merge(s) } }
        let movies = model.ownedMovieIDs, shows = model.ownedSeasons
        let lack = items.filter { !model.owns($0, movies: movies, shows: shows) && !has($0) }.prefix(40)
        let servers = store.reachable
        guard !lack.isEmpty, !servers.isEmpty else { catalog = items; return }
        let wanted = lack.map { ExternalWanted(isMovie: $0.src != "tv", tmdb: $0.id, names: [$0.title], year: Int($0.year.prefix(4))) }
        let job = Task {
            await withTaskGroup(of: Void.self) { g in
                for s in servers {
                    g.addTask {
                        guard let titles = try? await self.store.matching(wanted, on: s, full: false), !titles.isEmpty else { return }
                        await self.take(await self.store.cards(s.id, titles), q, model, mine)
                    }
                }
            }
        }
        // 先等一下服务器：不先列进「可请求添加」又拿走。等不到就先列着
        let waited: Void? = try? await ExternalStore.first(Task { await job.value }, within: 1.5)
        guard mine == turn, !Task.isCancelled else { job.cancel(); return }
        catalog = items
        if waited == nil { await job.value }
    }

    private func take(_ cards: [(title: ExternalTitle, entry: HomeEntry)], _ q: TitleText.Query, _ model: AppModel, _ mine: Int) {
        guard mine == turn else { return }
        // 是索引按别的叫法认出来的：名字对不上也算
        add(cards.compactMap { Self.found($0.title, $0.entry, q, model, sure: true) }, model)
    }

    /// 服务器说像的，名字上再看一眼有多像；写了年份的，年份对不上的不要。sure：已经认定就是要找的
    private static func found(_ t: ExternalTitle, _ e: HomeEntry, _ q: TitleText.Query, _ model: AppModel, sure: Bool) -> Found? {
        let m = model.meta(of: e), names = TitleText.Names([t.title, t.original, m?.title, m?.en, m?.originalTitle])
        var s = TitleText.score(q, names, year: t.year)
        if s <= 0 {
            // 剧的年份是首播那一年：后面几季的年份也算对得上
            if !sure, let y = q.year, let own = t.year, t.isMovie ? abs(own - y) > 1 : own > y + 1 { return nil }
            s = sure ? 35 : 30
        }
        return Found(entry: e, names: names, year: t.year ?? 0, score: s, local: false)
    }

    /// 已经在结果里了（「可请求添加」不再列）
    func has(_ i: CatalogItem) -> Bool { slots["\(i.src == "tv" ? "t" : "m")\(i.id)"] != nil }

    private func add(_ new: [Found], _ model: AppModel) {
        guard !new.isEmpty else { return }
        for x in new {
            let isMovie: Bool, own: Int?, name: String
            switch x.entry {
            case .movie(let v): (isMovie, own, name) = (true, model.meta(v)?.id, model.rawTitle(v))
            case .series(let s): (isMovie, own, name) = (false, model.tmdbID(s), s.name)
            }
            let id = ExternalShelf.known(own), k = isMovie ? "m" : "t"
            // 自己拍的、音乐视频：名字一样也不是那部电影
            var clip: String?
            if case .movie(let v) = x.entry, model.isClip(v) { clip = "clip|" + v.path }
            let byID = id.map { "\(k)\($0)" }, byName = clip ?? "\(k)|\(TitleText.bare(name))|\(x.year)"
            // 编号一样就是同一部；有一边没有编号的，看名字和年份
            let at = byID.flatMap { slots[$0] } ?? slots[byName].flatMap { i in id == nil || list[i].id == nil ? i : nil }
            if let at {
                if x.local, !list[at].found.local { list[at].found.entry = x.entry; list[at].found.local = true }
                list[at].found.score = max(list[at].found.score, x.score)
                if list[at].id == nil, let id { list[at].id = id }
                if let byID { slots[byID] = at }
                continue
            }
            if let byID { slots[byID] = list.count }
            if slots[byName] == nil { slots[byName] = list.count }
            list.append(Hit(found: x, id: id, order: list.count))
        }
        let sorted = list.sorted { a, b in
            if a.found.score != b.found.score { return a.found.score > b.found.score }
            if a.found.year != b.found.year { return a.found.year > b.found.year }
            return a.order < b.order
        }.prefix(80).map(\.found.entry)
        if sorted != hits { hits = sorted }
    }
}

extension AppModel {
    func meta(of e: HomeEntry) -> Meta? {
        switch e {
        case .movie(let v): return meta(v)
        case .series(let s): return seriesMetas[s.path]
        }
    }

    /// 建索引要的：每部片叫过的名字
    func titleRows() -> [TitleIndex.Raw] {
        movies.map { v in
            let m = meta(v)
            return TitleIndex.Raw(isMovie: true, path: v.path, names: [m?.title, m?.en, m?.originalTitle], file: v.isExternal ? nil : v.name, year: year(v))
        } + series.map { s in
            let m = seriesMetas[s.path]
            return TitleIndex.Raw(isMovie: false, path: s.path, names: [s.title, s.zh, s.en, m?.title, m?.en, m?.originalTitle, s.isExternal ? nil : s.folder],
                                  year: s.year.flatMap { Int($0.prefix(4)) } ?? m?.year.flatMap { Int($0.prefix(4)) }, season: s.season)
        }
    }

    /// 片库里像的。一部剧只出一张：写了「第二季」就是那一季，没写的和主页一样（preferredSeason）
    func titles(like q: TitleText.Query) async -> [LibrarySearch.Found] {
        let latin = q.whole.count >= 2 && q.whole.unicodeScalars.allSatisfy(\.isASCII)
        var index = await TitleIndexer.shared.index(self, spelled: false), found = index.find(q)
        if latin, found.count < 6 {
            index = await TitleIndexer.shared.index(self, spelled: true)
            found = index.find(q)
        }
        var out: [LibrarySearch.Found] = [], shows: [String: (series: Series, row: TitleIndex.Row, score: Int)] = [:]
        for m in found.sorted(by: { $0.score > $1.score }).prefix(400) {
            let row = index.rows[m.row]
            if row.isMovie {
                if let v = video(path: row.path) {
                    out.append(LibrarySearch.Found(entry: .movie(v), names: row.names, year: row.year ?? 0, score: m.score, local: true))
                }
                continue
            }
            guard let s = season(path: row.path) else { continue }
            let key = showKey(s)
            guard let have = shows[key] else { shows[key] = (s, row, m.score); continue }
            let better = q.season.map { n in s.season == n && have.series.season != n } ?? false
            let worse = q.season.map { n in have.series.season == n } ?? false
            let take = better || !worse && Self.preferredSeason(s, over: have.series)
            shows[key] = (take ? s : have.series, take ? row : have.row, max(have.score, m.score))
        }
        // 同样像的，剧排在电影前面一点（和以前一样）
        return out + shows.values.map {
            LibrarySearch.Found(entry: .series($0.series), names: $0.row.names, year: $0.row.year ?? 0, score: $0.score + 1, local: true)
        }
    }
}
