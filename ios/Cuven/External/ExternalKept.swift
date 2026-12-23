import Foundation

/// 媒体服务器（Emby / Jellyfin）的清单里留哪些。不整库读：最新加入的一小批，加上用过的
/// （在看、想看、下载了的一直留着；只是点开过的留最近的几十部）。别的翻到、搜到、点开时现问。
/// 纯逻辑，不碰网络和界面（tests/emby/offline.swift）
extension ExternalTitle {
    /// 清单里用的键：电影是编号，剧是「tv/编号」
    var slot: String { isMovie ? key : "tv/" + key }
}

/// 问一轮回来的
struct ExternalNews: Sendable {
    var movies: [ExternalMovie] = []
    var shows: [ExternalShow] = []
    /// 用过的、清单里缺着的：补回来的
    var found: [ExternalTitle] = []
    /// 核对过还在不在的（slot），和其中还在的
    var asked: Set<String> = []
    var there: Set<String> = []
    /// 用过的都核对过一遍了
    var whole = false
}

extension ExternalCatalog {
    /// 只是点开过的，留最近这么多部
    static let recent = 80

    /// 这几条路径（进度、想看、下载）用着哪些条目：电影的编号、「tv/剧的编号」。
    /// series：那一条是哪部剧的哪一季（分集自己的编号不在清单里）
    static func pins(_ server: String, _ paths: [(path: String, series: String?)]) -> Set<String> {
        var out = Set<String>()
        for p in paths {
            if let s = p.series ?? (ExternalPath.tv(p.path) == nil ? nil : p.path) {
                if let t = ExternalPath.tv(s), t.server == server { out.insert("tv/" + t.show) }
            } else if let (id, key) = ExternalPath.split(p.path), id == server {
                out.insert(String(key.prefix { $0 != "~" }))
            }
        }
        return out
    }

    /// 是清单里的哪一部。一部片的几个版本在服务器上各有各的编号，问哪个都是它
    func movie(_ id: String) -> ExternalMovie? {
        movies.first { $0.key == id } ?? movies.first { $0.files.contains { $0.key == id || $0.item == id || $0.source == id } }
    }

    func show(_ id: String) -> ExternalShow? { shows.first { $0.key == id } }

    private func has(_ slot: String) -> Bool { slot.hasPrefix("tv/") ? show(String(slot.dropFirst(3))) != nil : movie(slot) != nil }

    /// 用着的、清单里还没有的，和核对过没有了的（说不定又放回来了）
    func missing(_ pins: Set<String>) -> [String] { pins.filter { !has($0) }.sorted() }

    /// 老版本整库读来的那一份：只留用着的
    mutating func shrink(to pins: Set<String>) {
        movies = movies.filter { !$0.ids.isDisjoint(with: pins) }
        shows = shows.filter { pins.contains("tv/" + $0.key) }
        truncated = true
        stamp = nil
        checked = 0
    }

    /// 点开的一部：取全了的换掉简要的
    mutating func put(_ t: ExternalTitle, now: Double) {
        switch t {
        case .movie(var m):
            // 一部片的几个版本各有各的编号，从哪个编号来问的都是它：清单里只留一条
            let ids = m.ids, same = movies.filter { !$0.ids.isDisjoint(with: ids) }
            m.opened = max(now, same.compactMap(\.opened).max() ?? 0)
            if let old = same.first(where: { $0.key == m.key }) ?? same.first, let i = movies.firstIndex(where: { $0.key == old.key }) {
                // 只知道一份文件的，不换掉几份都知道的
                if m.brief == true, old.brief != true { movies[i].opened = m.opened } else {
                    movies[i] = m.keeping(old.key, same)
                    movies.removeAll { x in x.key != old.key && same.contains { $0.key == x.key } }
                }
            } else { movies.append(m) }
            gone = gone?.filter { !ids.contains($0) }
        case .show(var s):
            let i = shows.firstIndex { $0.key == s.key }
            s.opened = max(now, i.flatMap { shows[$0].opened } ?? 0)
            if let i {
                // 只取了资料、没问有哪几季的：原来知道的留着
                if s.seasons.isEmpty { s.seasons = shows[i].seasons }
                shows[i] = s
            } else { shows.append(s) }
        }
        gone = gone?.filter { $0 != t.slot }
        truncated = true
    }

    /// 一轮问完：最新的那一批换成新的，用过的留着
    mutating func take(_ n: ExternalNews, pins: Set<String>, now: Double) {
        for t in n.found { put(t, now: 0) }
        // 核对过、服务器说没有了的。最新的那一批里有的，当然还在
        let there = n.there.union(n.movies.map(\.key)).union(n.shows.map { "tv/" + $0.key }), lost = n.asked.subtracting(there)
        if !lost.isEmpty {
            movies.removeAll { lost.contains($0.key) }
            shows.removeAll { lost.contains("tv/" + $0.key) }
        }
        let dead = Set(gone ?? []).subtracting(there).union(lost).intersection(pins)
        gone = dead.isEmpty ? nil : dead.sorted()

        // 最新的那一批。已经取全过的用取全的那份，只跟着改入库时间：剧又添了集的往前挪
        var movies: [ExternalMovie] = [], shows: [ExternalShow] = [], used = Set<String>()
        for m in n.movies {
            guard var old = movie(m.key) else { movies.append(m); continue }
            guard used.insert(old.key).inserted else { continue }
            if old.brief == true, old.key == m.key { old = m.with(opened: old.opened) } else if old.key == m.key { old.added = m.added ?? old.added }
            movies.append(old)
        }
        for s in n.shows {
            guard var old = show(s.key) else { shows.append(s); continue }
            guard used.insert("tv/" + old.key).inserted else { continue }
            if old.brief == true, old.seasons.isEmpty { old = s.with(opened: old.opened) } else { old.added = s.added ?? old.added }
            shows.append(old)
        }
        // 用过的：在看、想看、下载了的都留；只是点开过的留最近的
        func pinned(_ m: ExternalMovie) -> Bool { !m.ids.isDisjoint(with: pins) }
        var rest: [(at: Double, slot: String)] = self.movies.filter { !used.contains($0.key) && !pinned($0) }.map { ($0.opened ?? 0, $0.key) }
        rest += self.shows.filter { !used.contains("tv/" + $0.key) && !pins.contains("tv/" + $0.key) }.map { ($0.opened ?? 0, "tv/" + $0.key) }
        let keep = Set(rest.filter { $0.at > 0 }.sorted { ($0.at, $0.slot) > ($1.at, $1.slot) }.prefix(Self.recent).map(\.slot))
        movies += self.movies.filter { !used.contains($0.key) && (pinned($0) || keep.contains($0.key)) }
        shows += self.shows.filter { !used.contains("tv/" + $0.key) && (pins.contains("tv/" + $0.key) || keep.contains("tv/" + $0.key)) }
        self.movies = movies
        self.shows = shows
        truncated = true
        stamp = nil
        if n.whole { checked = now }
    }
}

private extension ExternalMovie {
    func with(opened: Double?) -> ExternalMovie { var m = self; m.opened = opened; return m }

    /// 它的几个版本在服务器上的编号（条目的、媒体源的），和用过的键
    var ids: Set<String> { Set(files.flatMap { [$0.key, $0.item, $0.source] }.compactMap { $0 } + [key]) }

    /// 换进清单，键（old）照旧。路径是照键记的（看到哪儿了、下载了哪一份），几个版本用过的键也都不变。
    /// same：清单里的同一部，可能有几条（几个版本的编号各来过一次）
    func keeping(_ old: String, _ same: [ExternalMovie]) -> ExternalMovie {
        // 一份文件自己的编号。不是头一份、又写着头一份的条目编号的，是服务器没说它是哪个条目（Jellyfin、Emby 4.7）
        func own(_ f: ExternalFile, _ m: ExternalMovie) -> Set<String> {
            Set([f.source, f.key == m.files.first?.key || f.item != m.files.first?.item ? f.item : nil].compactMap { $0 })
        }
        let now = files.map { own($0, self) }, known = same.flatMap { m in m.files.map { (file: $0, ids: own($0, m)) } }
        // 编号已经不在了的那几份
        let left = known.filter { k in now.allSatisfy { $0.isDisjoint(with: k.ids) } }.map(\.file)
        var m = self, used = Set<String>()
        m.key = old
        m.files = zip(files, now).map { f, ids in
            var f = f
            let mine = known.filter { !$0.ids.isDisjoint(with: ids) }
            var was = mine.map(\.file)
            // 服务器没说这一份是哪个条目、以前知道的：照以前的。以前也不知道的不能照搬，那个编号可能已经没有了
            if let i = f.item, !ids.contains(i), let k = mine.first(where: { k in k.file.item.map(k.ids.contains) ?? false }) { f.item = k.file.item }
            // 编号换了，名字和大小都没变的还是那一份：Jellyfin 10.8 上添了一个版本、当头的换了，原来当头的那一份就换了编号
            if was.isEmpty, f.size != nil { was = left.filter { $0.name == f.name && $0.size == f.size } }
            // 先是用过的键；就是拿来问的那个编号的，照它自己的：人可能正停在它的详情页上。一个键只给一份
            let keys = [was.filter { $0.key == old }, was.filter { $0.key != old && !$0.key.contains("~") }, was.filter { $0.key.contains("~") }].flatMap { $0.map(\.key) } + (f.key == key ? [key] : [])
            f.key = keys.first { !used.contains($0) } ?? "\(old)~\(f.source ?? "")"
            used.insert(f.key)
            return f
        }
        if let i = m.files.firstIndex(where: { $0.key == old }) { m.files.insert(m.files.remove(at: i), at: 0) }
        else if !m.files.isEmpty { m.files[0].key = old }          // 原来那个版本没有了：新的头一份顶上
        return m
    }
}

private extension ExternalShow {
    func with(opened: Double?) -> ExternalShow { var s = self; s.opened = opened; return s }
}
