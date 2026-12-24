import Foundation

/// 一台服务器、一个用户的那一份账：没报上去的、拿掉的、标过的。存在本机，文件名里有用户的编号：绝不用甲的令牌补乙的
struct ExternalLedger: Codable, Equatable {
    /// 条目 → 没报上去的最后一次
    var late: [String: ExternalLate] = [:]
    /// 在这台设备上从「继续观看」拿掉的：条目 → 什么时候。再放过的才又收进来
    var gone: [String: Double] = [:]
    /// 其中还没告诉服务器的
    var hides: Set<String> = []
    /// 标成已看、未看，还没告诉服务器的
    var plays: [String: Mark] = [:]
    /// 收藏：在这里点过的；favors 是其中还没告诉服务器的
    var liked: [String: Bool] = [:]
    var favors: Set<String> = []
    /// 上一轮列表里有的：条目 → 本机的路径
    var shown: [String: String] = [:]
    /// 上一轮收哪几个库、什么时候
    var roots: [String] = []
    var pulled: Double = 0

    /// 在别处看完了、这台上还不知道是哪个条目的一集（「季的路径#第几集」）、一季（季的路径）→ 什么时候看完的
    var twins: [String: Double]?

    struct Mark: Codable, Equatable { var on: Bool; var at: Double }

    var owes: Bool { !late.isEmpty || !hides.isEmpty || !plays.isEmpty || !favors.isEmpty || twins?.isEmpty == false }
}

/// 几台服务器的账，和正在拉的
@MainActor
final class ExternalLedgers {
    static let shared = ExternalLedgers()
    private var open: [String: ExternalLedger] = [:]
    fileprivate var jobs: [String: Task<Void, Never>] = [:]
    /// 上一次去拉是什么时候（成没成都算）
    fileprivate var tried: [String: Date] = [:]
    /// 一会儿就去说的（copy）
    fileprivate var waiting = Set<String>()

    private static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("external-state", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func key(_ user: String, _ s: ExternalServer) -> String { "\(ExternalPath.hash(user))-\(s.id)-\(ExternalPath.hash(s.userId ?? ""))" }
    private static func file(_ key: String) -> URL { dir.appendingPathComponent(key + ".json") }

    subscript(_ key: String) -> ExternalLedger {
        get {
            if let l = open[key] { return l }
            let l = (try? Data(contentsOf: Self.file(key))).flatMap { try? JSONDecoder().decode(ExternalLedger.self, from: $0) } ?? ExternalLedger()
            open[key] = l
            return l
        }
        set {
            guard newValue != self[key] else { return }
            open[key] = newValue
            if let d = try? JSONEncoder().encode(newValue) { try? d.write(to: Self.file(key), options: .atomic) }
        }
    }

    /// 这台服务器别的用户的账（server：nil = 这个 Cuven 账户里已经没有了的服务器）
    func forget(_ user: String, keep: Set<String>, server: String?) {
        let mine = ExternalPath.hash(user) + "-" + (server.map { $0 + "-" } ?? "")
        for f in (try? FileManager.default.contentsOfDirectory(atPath: Self.dir.path)) ?? [] {
            let key = String(f.dropLast(5))
            guard f.hasSuffix(".json"), key.hasPrefix(mine), !keep.contains(key) else { continue }
            open[key] = nil
            try? FileManager.default.removeItem(at: Self.file(key))
        }
    }
}

/// 观看状态和服务器互通（Emby / Jellyfin）：看到哪儿、看完没有、收藏。
/// 打开 App、下拉、打开服务器那一页、回到前台各拉一轮，不定时去问。平时一个请求（Jellyfin 两个：它的「下一集」要另问），
/// 有不认识的片子、新的下一集、对不上的，各多一个
extension ExternalStore {
    private var books: ExternalLedgers { .shared }
    private func key(_ s: ExternalServer) -> String { ExternalLedgers.key(user ?? "", s) }

    /// 路径是媒体服务器上的：哪一台、哪个条目
    private func media(at path: String) -> (server: ExternalServer, item: String)? {
        guard let (id, key) = ExternalPath.split(path), let s = server(id), s.kind.isMediaServer, s.userId != nil else { return nil }
        guard let t = ExternalPath.tv(path) else { return (s, String(key.prefix { $0 != "~" })) }
        guard let n = t.season else { return (s, t.show) }
        // 一季在服务器上分成两个条目的，没有一个编号能代表它
        return catalogs[id]?.show(t.show)?.seasons.first { $0.number == n }?.key.map { (s, $0) }
    }

    // MARK: 什么时候拉

    /// least：离上一次不到这么多秒的不拉；only：只拉这一台
    func pullStates(least: Double = 60, only: String? = nil) {
        guard ready, model != nil, !DemoData.enabled, !PlayerCoordinator.shared.isOpen else { return }
        for s in reachable where s.userId != nil && (only == nil || s.id == only) {
            let k = key(s)
            guard books.jobs[k] == nil, Date().timeIntervalSince(books.tried[k] ?? .distantPast) >= least else { continue }
            books.tried[k] = Date()
            books.jobs[k] = Task {
                await pullState(s)
                books.jobs[k] = nil
            }
        }
    }

    /// 回到前台（CuvenApp）
    func appActive() {
        pullStates()
        homeward()
        ExternalLive.shared.wake()
    }

    /// 同一台服务器换了用户：前一个人的进度、没补的、拿掉的都不留。old 是 nil：删掉过又加回来的，看上次是谁
    func switched(_ s: ExternalServer) {
        guard let user, s.kind.isMediaServer, let now = s.userId else { return }
        let k = "cuven.external.watcher.\(ExternalPath.hash(user))", d = UserDefaults.standard
        var all = d.dictionary(forKey: k) as? [String: String] ?? [:]
        let mark = ExternalPath.hash(now)
        guard all[s.id] != mark else { return }
        if all[s.id] != nil {
            books.forget(user, keep: [key(s)], server: s.id)
            if let model { model.playback.absorb([], dropping: model.playback.entries.keys.filter { ExternalPath.server(of: $0) == s.id }) }
        }
        all[s.id] = mark
        d.set(all, forKey: k)
    }

    // MARK: 拉一轮

    func pullState(_ s: ExternalServer) async {
        guard let model, let uid = user else { return }
        let k = key(s), kind = s.kind, t0 = Date()
        switched(s)
        // 刚打开时正在读清单：那里要问的（收哪几个库）等它问好，不各问一遍
        for _ in 0..<40 where status[s.id] == .syncing && rooms[s.id] == nil { try? await Task.sleep(nanoseconds: 200_000_000) }
        /// 等着服务器的这会儿里换了人、删掉了、换了用户
        func still() -> Bool { !Task.isCancelled && user == uid && server(s.id).map { key($0) == k } == true }
        func have() -> [WatchEntry] { model.playback.entries.values.filter { ExternalPath.server(of: $0.path) == s.id } }
        do {
            await settlePlays(s, k)
            let roots = try await room(s), places: [String?] = roots.isEmpty ? [nil] : roots.filter { $0.holds(movies: true) || $0.holds(movies: false) }.map(\.id)
            guard still() else { return }
            // 头一次拉、换了要收的库：排着的都是早就有的，不算刚更新
            let first = books[k].pulled == 0 || books[k].roots != roots.map(\.id)
            if books[k].roots != roots.map(\.id) { books[k].roots = roots.map(\.id); books[k].shown = [:] }
            let started = Date().timeIntervalSince1970
            var rows: [ExternalMark] = [], whole = true
            for p in places {
                let r = try await media(s) { try await $0.resuming(in: p, limit: 30) }
                rows += r.list
                whole = whole && r.whole
            }
            // 不认识的片子、剧：一次问回来，只要画卡片的那几样
            let c = catalogs[s.id] ?? ExternalCatalog()
            let lack = Set(rows.compactMap { r in r.movie ? (c.movie(r.item) == nil ? r.item : nil) : r.show.flatMap { c.show($0) == nil ? $0 : nil } })
            let found = lack.isEmpty ? [] : try await media(s) { try await $0.titles(lack.sorted(), brief: true) }
            // 新的「下一集」：看完的上一集是哪一集、什么时候
            var seen: [String: ExternalMark] = [:]
            let mine = Set(have().compactMap { ExternalPath.split($0.path)?.rest }.map { String($0.prefix { $0 != "~" }) }), known = Set(books[k].shown.keys), gone = books[k].gone
            if rows.contains(where: { r in r.position <= 0 && gone[r.item] == nil && !known.contains(r.item) && !mine.contains(r.item) }) {
                seen = try await media(s) { try await $0.lately(30) }
            }
            guard still() else { return }

            // 从这里到并进去不能停：清单正好在这会儿换新的话，刚收进来、还没有进度的剧会被它去掉
            for t in found { catalogs[s.id, default: ExternalCatalog()].put(t, now: 0) }
            let grown = grow(s.id, rows)
            let cat = catalogs[s.id] ?? ExternalCatalog(), all = have(), book = books[k], split = Set(all.map(\.path).filter(isSplit))
            var paths: [String: String] = [:]
            var m = ExternalMerge.rows(rows, whole: whole, have: all, late: Dictionary(book.late.values.map { ($0.path, $0) }) { a, b in a.saved > b.saved ? a : b }, shown: book.shown, dates: seen.compactMapValues(\.at),
                                       gone: book.gone, split: split, since: book.pulled, now: Date().timeIntervalSince1970) { r in
                let e = Self.entry(r, s.id, cat, all)
                paths[r.item] = e?.path ?? ""          // 认不出的也记着：不每一轮都去问它的时间
                return e
            }
            model.playback.absorb(m.put, dropping: [])
            var touched = m.put
            for i in m.stale { books[k].late[i] = nil }
            if !found.isEmpty || grown { changed(s.id); await shelve(); ask() }

            if !m.doubt.isEmpty {
                let ids = Array(m.doubt.keys), l = try await media(s) { try await $0.marks(of: ids) }
                guard still() else { return }
                let a = ExternalMerge.answers(l.list, doubt: m.doubt, have: model.playback.entries, shown: book.shown, whole: whole)
                model.playback.absorb(a.put, dropping: a.drop)
                touched += a.put
                m.drop = a.drop
            }
            for t in Set(touched.compactMap { $0.seriesPath.flatMap { ExternalPath.tv($0) }?.show }) { forgetEpisodes(of: t, on: s.id) }
            let new = first ? ([], []) : await arrivals(rows, on: s, book, paths, seen)
            guard still() else { return }
            announce(new.0)
            // 没问成是不是刚到的：先不记，下一轮再看
            for i in new.1 { paths[i] = nil }
            books[k].shown = paths.filter { books[k].gone[$0.key] == nil }
            books[k].pulled = started
            // 又放过的：那一笔用不着了
            for r in rows { if let g = books[k].gone[r.item], r.position > 0, let at = r.at, at > g { books[k].gone[r.item] = nil; books[k].hides.remove(r.item) } }
            try await settleLate(s, k)
            await settleHides(s, k)
            Perf.log("external \(kind.rawValue) state in \(Perf.ms(since: t0)) ms")
        } catch {
            Perf.log("external \(kind.rawValue) state failed: \(Self.plain(error).code)")
        }
    }

    /// 服务器说这几条变了（ExternalLive）：只问这几条，并的规矩和拉一轮一样（新的盖旧的，本机没报上去的不动）。
    /// 它说的里头有收藏、整部剧看没看完，这几样不用问
    func freshen(_ s: ExternalServer, _ said: [String: ExternalState]) async {
        let k = key(s)
        await books.jobs[k]?.value
        guard let model, let uid = user, ready, !said.isEmpty else { return }
        // 一下子变了很多：和平常一样拉一轮
        guard said.count <= 100 else { return pullStates(least: 0, only: s.id) }
        let owed = books[k]
        var mine: [String: ExternalState] = [:]
        for (i, x) in said {
            let film = ExternalPath.file(s.id, i), show = ExternalPath.show(s.id, i), path = catalogs[s.id]?.movie(i) != nil || guests[film] != nil ? film : show
            guard owed.plays[i] == nil, owed.late[i] == nil else { continue }
            note(path) { have in
                var next = x
                if owed.favors.contains(i) { next.favorite = have?.favorite }
                next.unplayed = x.unplayed ?? have?.unplayed
                have = next
            }
            mine[film] = x
        }
        NotificationCenter.default.post(name: ExternalLive.marked, object: mine)
        func still() -> Bool { !Task.isCancelled && user == uid && server(s.id).map { key($0) == k } == true }
        do {
            let l = try await media(s) { try await $0.marks(of: said.keys.sorted()) }.list
            guard still() else { return }
            // 位置是 0、没看过，却有时间的：那边刚开始放，还没报位置。标成没看过的没有时间
            let half = l.filter { $0.position > 0 }, over = l.filter { $0.position <= 0 && ($0.played || $0.at == nil) }
            let c = catalogs[s.id] ?? ExternalCatalog()
            let lack = Set(half.compactMap { r in r.movie ? (c.movie(r.item) == nil ? r.item : nil) : r.show.flatMap { c.show($0) == nil ? $0 : nil } })
            let found = lack.isEmpty ? [] : try await media(s) { try await $0.titles(lack.sorted(), brief: true) }
            guard still() else { return }
            for t in found { catalogs[s.id, default: ExternalCatalog()].put(t, now: 0) }
            let grown = grow(s.id, half)
            let cat = catalogs[s.id] ?? ExternalCatalog(), book = books[k], all = model.playback.entries.values.filter { ExternalPath.server(of: $0.path) == s.id }
            var paths: [String: String] = [:]
            let late = Dictionary(book.late.values.map { ($0.path, $0) }) { a, b in a.saved > b.saved ? a : b }
            let m = ExternalMerge.rows(half, whole: false, have: all, late: late, gone: book.gone, split: Set(all.map(\.path).filter(isSplit)), now: Date().timeIntervalSince1970) { r in
                let e = Self.entry(r, s.id, cat, all)
                if let e { paths[r.item] = e.path }
                return e
            }
            model.playback.absorb(m.put, dropping: [])
            for i in m.stale { books[k].late[i] = nil }
            // 看完了的、标成没看过的：本机这一条跟着
            let known = Dictionary(book.shown.map { ($0.value, $0.key) }) { a, _ in a }, ended = Set(over.map(\.item))
            var doubt: [String: String] = [:]
            for e in all where late[e.path] == nil && !isSplit(e.path) {
                let i = known[e.path] ?? ExternalPath.split(e.path).map { String($0.rest.prefix { $0 != "~" }) } ?? ""
                if ended.contains(i) { doubt[i] = e.path }
            }
            // 没进过它的列表的，进度是从别处来的：电视上只点了收藏也会说一声，不能当成「在那边清掉了」
            let a = ExternalMerge.answers(over, doubt: doubt, have: model.playback.entries, shown: book.shown, whole: false)
            model.playback.absorb(a.put, dropping: a.drop)
            books[k].shown.merge(paths.filter { book.gone[$0.key] == nil }) { _, new in new }
            for t in Set(l.compactMap(\.show)) { forgetEpisodes(of: t, on: s.id) }
            if !found.isEmpty || grown { changed(s.id); await shelve(); ask() }
            Perf.log("external \(s.kind.rawValue) heard \(said.count) changes")
            // 看完了一集：接下来是哪一集，服务器知道
            if over.contains(where: { !$0.movie && $0.played }) { pullStates(least: 3, only: s.id) }
        } catch {
            Perf.log("external \(s.kind.rawValue) changes failed: \(Self.plain(error).code)")
        }
    }

    /// 下一集在清单里还没有的那一季（刚更新的新一季）：补上，点开时再取全
    func grow(_ id: String, _ rows: [ExternalMark]) -> Bool {
        var any = false
        for r in rows {
            guard let show = r.show, let n = r.season, let i = catalogs[id]?.shows.firstIndex(where: { $0.key == show }), let seasons = catalogs[id]?.shows[i].seasons,
                  !seasons.isEmpty, !seasons.contains(where: { $0.number == n }) else { continue }
            catalogs[id]?.shows[i].seasons = (seasons + [ExternalSeason(number: n, key: r.seasonKey, count: 1, episodes: [])]).sorted { $0.number < $1.number }
            catalogs[id]?.shows[i].opened = 1
            any = true
        }
        return any
    }

    /// 换成本机的一条。同一部片、同一集的别的版本，本机已经有一条的沿用它的路径：服务器的几个接口给的编号不一样
    nonisolated static func entry(_ r: ExternalMark, _ id: String, _ cat: ExternalCatalog, _ have: [WatchEntry]) -> WatchEntry? {
        func newest(_ l: [WatchEntry]) -> String? { l.max { $0.updated < $1.updated }?.path }
        if r.movie {
            guard let m = cat.movie(r.item) else { return nil }
            let paths = m.files.map { ExternalPath.file(id, $0.key) } + [ExternalPath.file(id, m.key)]
            return WatchEntry(path: newest(have.filter { paths.contains($0.path) }) ?? paths[0], name: m.files.first?.name ?? m.title, title: m.title, subtitle: m.year.map(String.init),
                              artwork: m.images?.backdrop, position: r.position, duration: r.duration ?? 0, updated: .distantPast)
        }
        guard let show = r.show, let t = cat.show(show) else { return nil }
        // 没写第几季的：认季的编号；只有它的话就是第 1 季（EmbyClient.seasons 也是这么编的）
        guard let n = r.season ?? t.seasons.first(where: { $0.key != nil && $0.key == r.seasonKey })?.number ?? (t.seasons.isEmpty ? 1 : nil) else { return nil }
        let sp = ExternalPath.season(id, show, n), path = ExternalPath.file(id, r.item)
        let mine = have.contains { $0.path == path } ? path : newest(have.filter { $0.seriesPath == sp && r.episode != nil && $0.episode == r.episode })
        var e = WatchEntry(path: mine ?? path, name: r.name ?? "", title: t.title, subtitle: r.episode.map { "第 \($0) 集" }, artwork: t.images?.backdrop,
                           position: r.position, duration: r.position > 0 ? r.duration ?? 0 : 0, updated: .distantPast, seriesPath: sp, episode: r.episode)
        if r.position <= 0 { e.queued = true }
        return e
    }

    // MARK: 补上

    /// 没报上去的一次（没网、登录失效、服务器忙）：记着，连上了再补。
    /// path：在看的是哪一份（ext:…）；item：服务器上的条目；position、length：停在第几秒、片长；began：这一次什么时候开始放的
    func owe(_ path: String, item: String, position: Double, length: Double?, began: Date) {
        guard position.isFinite, position >= 1, let s = server(ExternalPath.server(of: path)), s.kind.isMediaServer, s.userId != nil else { return }
        books[key(s)].late[item] = ExternalLate(item: item, path: path, position: position, length: length.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                                                began: began.timeIntervalSince1970, saved: Date().timeIntervalSince1970)
    }

    /// 先看服务器上现在记着什么：更新的不动它，剩下的补上
    private func settleLate(_ s: ExternalServer, _ k: String) async throws {
        let list = Array(books[k].late.values.sorted { $0.began < $1.began }.prefix(100))
        guard !list.isEmpty, let serverId = s.serverId, let model else { return }
        let now = try await media(s) { try await $0.marks(of: list.map(\.item)) }, got = Dictionary(now.list.map { ($0.item, $0) }) { a, _ in a }
        let send = list.compactMap { l in got[l.item].flatMap { l.settled($0, isSplit(l.path) ? nil : model.playback.entry(l.path)) } }, known = Set(now.list.filter { $0.duration != nil }.map(\.item))
        if !send.isEmpty {
            do { try await media(s) { try await $0.late(send, known: known, server: serverId, ahead: now.ahead) } } catch {
                // 服务器不认这一条、不许的：再补也一样，不留着每一轮都试
                guard [.notFound, .forbidden, .badResponse].contains(Self.plain(error)) else { throw error }
            }
        }
        // 这会儿里又记了新的：那条留着
        for l in list where books[k].late[l.item] == l { books[k].late[l.item] = nil }
    }

    private func settleHides(_ s: ExternalServer, _ k: String) async {
        // 最多两个同时：服务器常常就是家里的 NAS
        for two in Self.chunks(books[k].hides.sorted(), 2) {
            await withTaskGroup(of: (String, Bool).self) { g in
                for i in two { g.addTask { (i, await self.told(s) { try await $0.hide(i) }) } }
                for await (i, ok) in g where ok { books[k].hides.remove(i) }
            }
        }
    }

    /// 别处的同一部（paths）标成已看：电影、一集（episode：季的路径里的第几集）、一整季。只标还没看过的
    func copy(_ paths: [String], _ episode: Int?) {
        let now = Date().timeIntervalSince1970
        for (id, list) in Dictionary(grouping: paths, by: { ExternalPath.server(of: $0) ?? "" }) {
            guard let s = server(id), s.kind.isMediaServer, s.userId != nil else { continue }
            let k = key(s)
            for p in list {
                if ExternalPath.tv(p) != nil {
                    // 一集是哪个条目，要打开那一季才知道
                    if episode == nil, state(p)?.played == true { continue }
                    books[k].twins = (books[k].twins ?? [:]).merging([episode.map { "\(p)#\($0)" } ?? p: now]) { _, new in new }
                } else if state(p)?.played != true, let (_, item) = media(at: p) { tick(s, k, item, p, now) }
            }
            // 整部剧一起标的会一季季进来：攒一下，一次说完
            guard books.waiting.insert(k).inserted else { continue }
            Task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                books.waiting.remove(k)
                await settlePlays(s, k)
            }
        }
    }

    private func tick(_ s: ExternalServer, _ k: String, _ item: String, _ path: String, _ at: Double, series: String? = nil) {
        books[k].late[item] = nil
        books[k].plays[item] = ExternalLedger.Mark(on: true, at: at)
        note(path) { x in x = ExternalState(played: true, position: nil, at: ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: at)), favorite: x?.favorite, unplayed: 0) }
        guard let model else { return }
        // 那边看到一半的不再接着；后来又从头看的不动
        let old = model.playback.entries.values.filter { e in e.updated.timeIntervalSince1970 <= at && (e.path == path || series == nil && e.seriesPath == nil && media(at: e.path)?.item == item) }
        model.playback.absorb([], dropping: old.map(\.path))
        if let show = series.flatMap({ ExternalPath.tv($0)?.show }) { forgetEpisodes(of: show, on: s.id) }
        if series == nil, ExternalPath.tv(path) == nil { ServerMemory.shared.stale(s.id) }
    }

    /// 先弄清是哪个条目：只打开早就知道的那一季，不去搜。没问成的留着下次，没有这一集的、一个月还没弄清的算了
    private func settleTwins(_ s: ExternalServer, _ k: String) async {
        for (slot, at) in (books[k].twins ?? [:]).sorted(by: { $0.value < $1.value }).prefix(20) {
            let p = slot.split(separator: "#", maxSplits: 1).map(String.init), season = p[0], n = p.count > 1 ? Int(p[1]) : nil
            do {
                let files = Date().timeIntervalSince1970 - at < 30 * 86400 ? try await episodeFiles(season) : []
                guard server(s.id).map({ key($0) == k }) == true else { return }
                if let n {
                    if let f = files.first(where: { $0.ep == n && $0.label == nil }), f.state?.played != true, let (_, item) = media(at: f.path) { tick(s, k, item, f.path, at, series: season) }
                } else if !files.isEmpty, state(season)?.played != true, let (_, item) = media(at: season) { tick(s, k, item, season, at, series: season) }
            } catch {
                guard [.notFound, .forbidden, .badResponse].contains(Self.plain(error)) else { return }
            }
            if books[k].twins?[slot] == at { books[k].twins?[slot] = nil }
        }
        if books[k].twins?.isEmpty == true { books[k].twins = nil }
    }

    private func settlePlays(_ s: ExternalServer, _ k: String) async {
        if books[k].twins != nil { await settleTwins(s, k) }
        // 记了很久才说得上的：这会儿里在那边又从头看起来了，就不说了
        let long = books[k].plays.filter { $0.value.on && Date().timeIntervalSince1970 - $0.value.at > 3600 }
        if !long.isEmpty, let now = try? await media(s, { try await $0.marks(of: Array(long.keys)) }) {
            for m in now.list { if let p = long[m.item], let at = m.at, at > p.at + ExternalLate.same, books[k].plays[m.item] == p { books[k].plays[m.item] = nil } }
        }
        for (i, p) in books[k].plays { if await told(s, { try await $0.play(i, p.on, at: p.at) }), books[k].plays[i] == p { books[k].plays[i] = nil } }
        for i in books[k].favors { if let on = books[k].liked[i], await told(s, { try await $0.favorite(i, on) }), books[k].liked[i] == on { books[k].favors.remove(i) } }
    }

    /// 说到了没有。服务器说没有这一条、不许的也算说到了：再说也一样
    private func told(_ s: ExternalServer, _ body: @Sendable (EmbyClient) async throws -> Void) async -> Bool {
        do { try await media(s, body); CloudNudge.shared.tell(state: s.id); return true } catch {
            switch Self.plain(error) {
            case .notFound, .forbidden, .badResponse: return true
            default: return false
            }
        }
    }

    // MARK: 从「继续观看」移除

    /// 几条记录从「继续观看」里拿掉（本机的那一份由调用的人改）：服务器上的也拿掉，位置留着。没网记着，下次补。
    /// everything：整个清空，上一轮列表里有的都不再收进来
    func hideWatching(_ entries: [WatchEntry], everything: Bool = false) {
        var sent = 0
        for s in servers where s.kind.isMediaServer && s.userId != nil {
            let k = key(s), now = Date().timeIntervalSince1970, back = Dictionary(books[k].shown.map { ($0.value, $0.key) }) { a, _ in a }
            var l = books[k]
            for e in entries where ExternalPath.server(of: e.path) == s.id {
                // 服务器的列表里认的是哪个编号就说哪个
                guard let i = back[e.path] ?? media(at: e.path)?.item else { continue }
                l.gone[i] = now
                l.shown[i] = nil
                if sent < 20 { l.hides.insert(i); sent += 1 }
            }
            if everything {
                for i in l.shown.keys { l.gone[i] = now }
                l.shown = [:]
            }
            // 记一阵子就够：那时候早说到了
            if l.gone.count > 500 { l.gone = Dictionary(uniqueKeysWithValues: l.gone.sorted { $0.value > $1.value }.prefix(300).map { ($0.key, $0.value) }) }
            guard l != books[k] else { continue }
            books[k] = l
            // 没报上去的先补：后补的会让它又回到列表里
            Task { if books[k].late.isEmpty { await settleHides(s, k) } else { pullStates(least: 0, only: s.id) } }
        }
    }

    // MARK: 标为已看、收藏

    /// 能不能标：媒体服务器上的，认得出是哪个条目
    func canMark(_ path: String) -> Bool { media(at: path) != nil }

    /// 服务器上记着的（取全过的才知道）；nil = 不知道
    func state(_ path: String) -> ExternalState? {
        guard let (id, key) = ExternalPath.split(path), let c = catalogs[id] else { return nil }
        guard let t = ExternalPath.tv(path) else {
            var s = c.movie(String(key.prefix { $0 != "~" }))?.state ?? guests[path]?.movie?.state
            // 放完 CD1 服务器就说看过了：这边还没看到头的不算
            if isSplit(path), model?.playback.entries[path] != nil { s?.played = nil }
            return s
        }
        guard let n = t.season else { return c.show(t.show)?.state ?? guests[path]?.show?.state }
        return c.show(t.show)?.seasons.first { $0.number == n }?.state
    }

    /// 标为已看 / 未看：一集（series：它是哪一季的）、一季、整部剧、一部电影。发不出去的下次补
    func mark(_ path: String, series: String? = nil, watched on: Bool) {
        guard let (s, item) = media(at: path) else { return }
        if on { spread(path, series) }          // 要趁这一季的分集还记着：下面会忘掉
        let k = key(s), now = Date().timeIntervalSince1970
        books[k].late[item] = nil
        books[k].plays[item] = ExternalLedger.Mark(on: on, at: now)
        note(path) { x in
            x = ExternalState(played: on, position: nil, at: on ? ISO8601DateFormatter().string(from: Date()) : nil, favorite: x?.favorite, unplayed: on ? 0 : nil)
        }
        if let model {
            // 一季、整部剧的：每一集各自的那条不算数了，下一轮把该看的那一集排回来
            let t = ExternalPath.tv(path)
            let old = model.playback.entries.values.filter { e in
                guard let t else { return e.path == path || e.seriesPath == nil && media(at: e.path)?.item == item }
                return e.seriesPath.flatMap { ExternalPath.tv($0) }.map { $0.server == t.server && $0.show == t.show && (t.season == nil || $0.season == t.season) } ?? false
            }
            for e in old { if let i = media(at: e.path)?.item { books[k].late[i] = nil } }
            model.playback.absorb([], dropping: old.map(\.path))
            if let show = t?.show ?? series.flatMap({ ExternalPath.tv($0)?.show }) { forgetEpisodes(of: show, on: s.id) }
        }
        push(s)
    }

    /// 自己别的服务器上的也标上
    private func spread(_ path: String, _ series: String?) {
        guard let t = ExternalPath.tv(path) else { return seen(path, series: series, episode: series.flatMap { _ in ExternalPath.split(path).flatMap { opened(episode: $0.rest, on: $0.server)?.number } }) }
        if t.season != nil { return seen(season: path) }
        // 整部剧：这里有哪几季就标哪几季，别处多出来的不动
        for n in catalogs[t.server]?.show(t.show)?.seasons ?? [] { seen(season: ExternalPath.season(t.server, t.show, n.number)) }
    }

    /// 收藏了没有；nil = 不知道（当没有）
    func isFavorite(_ path: String) -> Bool? {
        guard let (s, item) = media(at: path) else { return nil }
        let l = books[key(s)]
        return l.favors.contains(item) ? l.liked[item] : state(path)?.favorite ?? l.liked[item]
    }

    func favorite(_ path: String, _ on: Bool) {
        guard let (s, item) = media(at: path) else { return }
        let k = key(s)
        books[k].liked[item] = on
        books[k].favors.insert(item)
        note(path) { x in x = x ?? ExternalState(); x?.favorite = on }
        Task { await settlePlays(s, k) }
    }

    /// 手上的那一份跟着改
    private func note(_ path: String, _ change: (inout ExternalState?) -> Void) {
        // 翻出来、还没点开过的
        switch guests[path] {
        case .movie(var m): change(&m.state); guests[path] = .movie(m)
        case .show(var s): change(&s.state); guests[path] = .show(s)
        case nil: break
        }
        guard let (id, key) = ExternalPath.split(path), catalogs[id] != nil else { return }
        if let t = ExternalPath.tv(path) {
            guard let i = catalogs[id]?.shows.firstIndex(where: { $0.key == t.show }) else { return }
            if let n = t.season {
                guard let j = catalogs[id]?.shows[i].seasons.firstIndex(where: { $0.number == n }) else { return }
                change(&catalogs[id]!.shows[i].seasons[j].state)
            } else { change(&catalogs[id]!.shows[i].state) }
        } else if let m = catalogs[id]?.movie(String(key.prefix { $0 != "~" })), let i = catalogs[id]?.movies.firstIndex(where: { $0.key == m.key }) {
            change(&catalogs[id]!.movies[i].state)
        }
    }

    /// 说一声，再拉一轮：服务器知道接下来该看哪一集
    private func push(_ s: ExternalServer) {
        Task {
            await books.jobs[key(s)]?.value
            pullStates(least: 0, only: s.id)
        }
    }
}
