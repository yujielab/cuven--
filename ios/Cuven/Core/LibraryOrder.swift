import Foundation

/// 片库的「电影」「剧集」两页（FilmCategoryPage）怎么排、只看哪些。只用 Foundation，Linux 上能单独编出来测（tests/ios/library.mjs）。
/// 几千部排一遍不便宜（片名还要算拼音）：放在后台，片库或选的变了才排，不在画的时候排

/// 一部片要拿来排、拿来筛的几样
struct LibraryRow: Sendable, Equatable {
    /// 按片名排时才填
    var title = ""
    var added = ""
    /// 20250502 这样的数；不知道是 0（见 LibraryOrder.released）
    var released = 0
    var rating: Double?
    var genres: [String] = []
    /// 只看没看过的时才填
    var seen = false
}

enum LibraryOrder {
    /// 菜单里的先后和服务器的页面一样。最近观看、片长片库没有现成的
    static let sorts: [ExternalSort] = [.added, .released, .rating, .name]

    /// 留下的是第几项，排好的。一样的照原来的先后；不知道的（没评分、没日期）正着反着都在最后
    static func list(_ rows: [LibraryRow], by sort: ExternalSort, ascending: Bool, unplayed: Bool = false, genres: [String] = [],
                     name: (String) -> String = Self.name) -> [Int] {
        let kept = rows.indices.filter { i in
            (!unplayed || !rows[i].seen) && (genres.isEmpty || rows[i].genres.contains(where: genres.contains))
        }
        func ranked<K: Comparable>(_ key: (LibraryRow) -> K?) -> [Int] {
            var known: [(at: Int, key: K)] = [], rest: [Int] = []
            known.reserveCapacity(kept.count)
            for i in kept { if let k = key(rows[i]) { known.append((i, k)) } else { rest.append(i) } }
            known.sort { a, b in a.key == b.key ? a.at < b.at : (a.key < b.key) == ascending }
            return known.map(\.at) + rest
        }
        switch sort {
        case .added: return ranked { $0.added.isEmpty ? nil : $0.added }
        case .released: return ranked { $0.released > 0 ? $0.released : nil }
        case .rating: return ranked { r in r.rating.flatMap { $0 > 0 ? $0 : nil } }
        case .name: return ranked { r in
            let k = name(r.title)
            return k.isEmpty ? nil : k
        }
        case .played, .runtime: return kept
        }
    }

    /// 片名排在哪儿：中文按拼音，和英文名混着排；里面的数字按大小（第 9 部在第 10 部前面）
    static func name(_ title: String) -> String {
        let s = TitleText.pinyin(title)?.full ?? TitleText.bare(title)
        var out = "", digits = ""
        func flush() {
            guard !digits.isEmpty else { return }
            out += String(repeating: "0", count: max(0, 8 - digits.count)) + digits
            digits = ""
        }
        for c in s { if c.isASCII, c.isNumber { digits.append(c) } else { flush(); out.append(c) } }
        flush()
        return out
    }

    /// 「上映日期」比的数。全部年份的那一页只比年份（卡上写的就是年份），同一年的新加入的在前，和这一页一直的先后一样；
    /// 只看一年的（exact）年份都一样，比到哪一天。资料上的日期和片子的年份对不上的不信
    static func released(_ date: String?, year: Int?, exact: Bool) -> Int {
        guard let year, year > 0 else { return 0 }
        guard exact, let p = date?.prefix(10).split(separator: "-").compactMap({ Int($0) }), p.count == 3, p[0] == year,
              (1...12).contains(p[1]), (1...31).contains(p[2]) else { return year * 10_000 }
        return year * 10_000 + p[1] * 100 + p[2]
    }

    /// 有哪几种类型，片子多的在前
    static func genres(_ rows: [LibraryRow]) -> [String] {
        var n: [String: Int] = [:]
        for r in rows { for g in r.genres where !g.isEmpty { n[g, default: 0] += 1 } }
        return n.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }

    /// 「随机」：不连着两次给同一部
    static func roll(_ n: Int, not last: Int?) -> Int? {
        guard n > 1, let last, (0..<n).contains(last) else { return n > 0 ? Int.random(in: 0..<n) : nil }
        let i = Int.random(in: 0..<(n - 1))
        return i < last ? i : i + 1
    }

    // MARK: 看过没有

    /// 看完的电影：进度清掉时记了一笔（PlaybackStore.removed）。「清除继续观看」清掉的只看了一半，不算
    static func seen(_ removed: [String: Int64], cleared: [String: Int64]) -> Set<String> {
        // 别的设备上清的，那一笔也跟过来了，cleared 没跟过来：一口气清掉的几部记的是同一刻，看完的一部是一部
        let at = Dictionary(removed.values.map { ($0, 1) }, uniquingKeysWith: +)
        return Set(removed.filter { cleared[$0.key] != $0.value && at[$0.value] == 1 }.keys)
    }

    struct Watched: Sendable { var season: String, episode: Int?, fraction: Double, updated: Date }

    /// 每一季最近看的那一集要是看到头了，是第几集。后面还有的，那时候已经排上了下一集，最近的就是它，不在里面
    static func reached(_ list: [Watched]) -> [String: Int] {
        var last: [String: Watched] = [:]
        for w in list where w.updated >= last[w.season]?.updated ?? .distantPast { last[w.season] = w }
        // 九成：和 WatchEntry.seen 是同一条线
        return last.compactMapValues { $0.fraction >= 0.9 ? $0.episode : nil }
    }
}

/// 后台排。片名的拼音一部要几十微秒，算过的留着
actor LibrarySorter {
    static let shared = LibrarySorter()
    private var names: [String: String] = [:]

    func list(_ rows: [LibraryRow], by sort: ExternalSort, ascending: Bool, unplayed: Bool, genres: [String]) -> [Int] {
        LibraryOrder.list(rows, by: sort, ascending: ascending, unplayed: unplayed, genres: genres) { title in
            if let k = names[title] { return k }
            let k = LibraryOrder.name(title)
            names[title] = k
            return k
        }
    }

    func genres(_ rows: [LibraryRow]) -> [String] { LibraryOrder.genres(rows) }
}
