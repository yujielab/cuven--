import Foundation

/// 片库的「电影」「剧集」两页上次选的怎么排、只看哪些：每一页各记各的，只在这台设备上
@MainActor
final class LibraryMemory {
    static let shared = LibraryMemory()
    typealias Choice = ServerMemory.Choice

    private static let key = "cuven.library.choices", clearedKey = "cuven.library.cleared"
    private var choices: [String: Choice]
    /// 「清除继续观看」时只看了一半的电影 → 那一笔的时间：不当成看完了的
    private(set) var cleared: [String: Int64]

    private init() {
        func load<T: Decodable>(_ key: String) -> [String: T] {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: T].self, from: $0) } ?? [:]
        }
        choices = load(Self.key)
        cleared = load(Self.clearedKey)
    }

    /// own：这一页没动过时的样子
    func choice(_ page: String, own: Choice) -> Choice {
        guard let c = choices[page], LibraryOrder.sorts.contains(c.sort) else { return own }
        return c
    }

    func keep(_ c: Choice, _ page: String, own: Choice) {
        let now = c == own ? nil : c
        guard choices[page] != now else { return }
        choices[page] = now
        save(choices, Self.key)
    }

    func clear(_ paths: [String], _ removed: [String: Int64]) {
        for p in paths { cleared[p] = removed[p] }
        cleared = cleared.filter { removed[$0.key] == $0.value }
        save(cleared, Self.clearedKey)
    }

    private func save<T: Encodable>(_ v: [String: T], _ key: String) {
        if v.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: key) }
    }
}

extension AppModel {
    /// 每一部拿来排、拿来筛的几样，和 list 一一对着。几千部的隔一阵让一让主线程
    func libraryRows(_ list: [HomeEntry], for c: LibraryMemory.Choice, exact: Bool) async -> [LibraryRow] {
        let named = c.sort == .name, marks = c.filter.unplayed ? libraryMarks() : nil
        var out: [LibraryRow] = []
        out.reserveCapacity(list.count)
        for (i, e) in list.enumerated() {
            if i % 300 == 299 {
                await Task.yield()
                if Task.isCancelled { return [] }
            }
            switch e {
            case .movie(let v):
                let m = meta(v)
                out.append(LibraryRow(title: named ? title(v) : "", added: v.addedKey, released: LibraryOrder.released(m?.releaseDate, year: year(v), exact: exact),
                                      rating: m?.rating, genres: ExternalGenre.chinese(m?.genreNames) ?? [],
                                      seen: marks.map { k in k.films.contains(v.path) || m?.id.map(k.ids.contains) == true } ?? false))
            case .series(let s):
                let m = seriesMetas[s.path]
                out.append(LibraryRow(title: named ? s.displayTitle(m) : "", added: s.added ?? "", released: LibraryOrder.released(m?.releaseDate, year: Int(s.year ?? ""), exact: exact),
                                      rating: m?.rating, genres: ExternalGenre.chinese(m?.genreNames) ?? [], seen: marks.map { seen(s, $0.seasons) } ?? false))
            }
        }
        return out
    }

    /// 看过的电影（片库的按路径，自己服务器上的听服务器的）；同一部的别的版本看过也算。剧：每一季看到头的是第几集
    private func libraryMarks() -> (films: Set<String>, ids: Set<Int>, seasons: [String: Int]) {
        var films = LibraryOrder.seen(playback.removed, cleared: LibraryMemory.shared.cleared)
        for v in videos where v.isExternal && ExternalStore.shared.state(v.path)?.played == true { films.insert(v.path) }
        let ids = Set(films.compactMap { p in video(path: p).flatMap { meta($0)?.id } })
        let seasons = LibraryOrder.reached(playback.entries.values.compactMap { e in
            e.seriesPath.map { LibraryOrder.Watched(season: $0, episode: e.episode, fraction: e.fraction, updated: e.updated) }
        })
        return (films, ids, seasons)
    }

    /// 剧看过没有，按卡上的那一季：最后一集看完了才算，后来又出了新的一集就不算了
    private func seen(_ s: Series, _ reached: [String: Int]) -> Bool {
        if s.isExternal, ExternalStore.shared.state(s.path)?.played == true { return true }
        return reached[s.path].map { $0 >= s.episodes ?? 0 } ?? false
    }

    /// 剧的评分、类型平常是卡滑到了才取：要拿来排、拿来筛的，把还没有的取齐（取过的存着，不再问）
    func fillSeriesMetas(_ list: [HomeEntry]) async {
        let need = list.compactMap { (e: HomeEntry) -> Series? in
            guard case .series(let s) = e, !s.isExternal, seriesMetas[s.path] == nil else { return nil }
            return s
        }
        await withTaskGroup(of: Void.self) { g in
            var rest = need.makeIterator()
            for _ in 0..<4 { if let s = rest.next() { g.addTask { await self.ensureSeriesMeta(s) } } }
            while await g.next() != nil { if !Task.isCancelled, let s = rest.next() { g.addTask { await self.ensureSeriesMeta(s) } } }
        }
    }
}
