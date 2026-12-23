import Foundation

/// 媒体服务器的页面上次看到的样子，存在这台设备上：有哪几个库，每个库「最新加入」的头几页。一点进去先画它，再问服务器。
/// 从 Cuven Max Cloud 拉来的（ExternalPool）也放在这里。
/// · 只有没筛过的「最新加入」，从头数连着的一段，一个库最多 300 部；看过没有、收藏了没有不记；
/// · 图不记服务器的地址：换一条线路照样有；
/// · 换了 Cuven 账户、换了在那台服务器上的账户，存着的就不算了；移除了服务器跟着删
@MainActor
final class ExternalPages {
    static let shared = ExternalPages()
    nonisolated static let most = ExternalPoolList.most
    /// 头一页接得上的，后面那些先信着；这么久以后不信了，翻到时重新取
    private static let trusted: Double = 3 * 86_400

    /// 一个库
    struct Row: Codable, Equatable, Sendable {
        /// 从头数，这台设备自己从服务器取来的。图的地址只有「/Items/…」这一截
        var own: [ExternalTitle] = []
        /// 其中服务器没写编号、靠片名认出来的：条目编号 → TMDB 编号
        var named: [String: Int] = [:]
        /// 接在后面的：从云端拉来的，多半只有编号
        var rest = ExternalPoolList([])
        /// 往下该从第几部取，照服务器的数法；nil = 这个库就这么多
        var next: Int?
        /// 头一页上次是什么时候从服务器取的，后面那些是什么时候的（秒）
        var seen = 0.0
        var at = 0.0

        var keys: [String] { own.map(\.key) + rest.items.map(\.key) }
        var count: Int { own.count + rest.items.count }
        /// 靠片名认出来的，连同云端说的
        var found: [String: Int] { named.merging(rest.items.filter(\.byName).compactMap { i in i.tmdb.map { (i.key, $0) } }) { a, _ in a } }
    }

    private struct Shelf: Codable {
        static let current = 1
        var version = Shelf.current
        /// 是谁的：Cuven 账户、在那台服务器上的账户
        var owner: String
        var account: String
        var libraries: [ExternalRoot] = []
        var rows: [String: Row] = [:]
    }

    private var shelves: [String: Shelf] = [:]
    private var loads: [String: Task<Shelf?, Never>] = [:]
    private var saves: [String: Task<Void, Never>] = [:]
    /// 每台：靠片名认出来过的，条目编号 → TMDB 编号（ExternalStore.join）
    private var named: [String: [String: Int]] = [:]

    private nonisolated static func file(_ id: String) -> String { "external-pages-\(id).json" }

    /// 记哪几种库：收藏跟着人变，合集、播放列表没有「最新加入」
    static func keeps(_ r: ExternalRoot) -> Bool { !r.id.isEmpty && (r.type.map { ["movies", "tvshows", "mixed", "homevideos", "musicvideos"].contains($0) } ?? true) }

    // MARK: 读进来、存、扔

    /// 这台的读进来。given：名单里还没有它（正在添加），登录上去的是哪个账户
    func open(_ id: String, as given: String? = nil) async {
        let store = ExternalStore.shared
        guard let owner = store.user, let account = given ?? store.server(id)?.userId else { return }
        func isMine(_ s: Shelf) -> Bool { s.owner == owner && s.account == account && s.version == Shelf.current }
        if let s = shelves[id] {
            if isMine(s) { return }
            drop(id)
        }
        let name = Self.file(id), job = loads[id] ?? Task.detached(priority: .userInitiated) { DiskCache.load(Shelf.self, name) }
        loads[id] = job
        let old = await job.value
        loads[id] = nil
        // 等着的这会儿别处先读好了；换了人、移除了
        guard shelves[id] == nil, store.user == owner, given != nil || store.server(id) != nil else { return }
        let s = old.flatMap { isMine($0) ? $0 : nil } ?? Shelf(owner: owner, account: account)
        shelves[id] = s
        gather(id)
    }

    private func gather(_ id: String) {
        var all: [String: Int] = [:]
        for r in shelves[id].map({ Array($0.rows.values) }) ?? [] { all.merge(r.found) { a, _ in a } }
        named[id] = all
    }

    /// 变了的攒一下再写：一页上几排一起来
    private func save(_ id: String) {
        guard saves[id] == nil else { return }
        saves[id] = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { write(id) }
        }
    }

    private func write(_ id: String) {
        saves[id]?.cancel()
        saves[id] = nil
        if let s = shelves[id] { DiskCache.save(s, Self.file(id)) }
    }

    /// 退到后台：等着写的马上写
    func flush() { for id in Array(saves.keys) { write(id) } }

    func drop(_ id: String) {
        saves[id]?.cancel()
        (saves[id], shelves[id], loads[id], named[id]) = (nil, nil, nil, nil)
        DiskCache.remove(Self.file(id))
    }

    /// 换了人。清掉了缓存的（kept: false）连没写的也不写了
    func close(kept: Bool = true) {
        if kept { flush() }
        for j in saves.values { j.cancel() }
        (saves, shelves, loads, named) = ([:], [:], [:], [:])
    }

    /// 名单里没有的不留：拉来了却没有添加的，在别的设备上移除的
    nonisolated static func sweep(keeping ids: [String]) {
        let mine = Set(ids.map(file))
        for f in (try? FileManager.default.contentsOfDirectory(atPath: DiskCache.dir.path)) ?? [] where f.hasPrefix("external-pages-") && !mine.contains(f) { DiskCache.remove(f) }
    }

    // MARK: 有哪些

    /// 上次列着的那几个库。只收几个库的：没挑的不列
    func libraries(_ s: ExternalServer) -> [ExternalRoot]? {
        guard let l = shelves[s.id]?.libraries else { return nil }
        let out = s.roots.isEmpty ? l : l.filter { r in s.roots.contains { $0.id == r.id || $0.name == r.name && $0.type == r.type } }
        return out.isEmpty ? nil : out
    }

    func row(_ id: String, _ root: ExternalRoot) -> Row? { shelves[id]?.rows[root.id] }

    func numbers(_ id: String) -> [String: Int] { named[id] ?? [:] }

    /// 服务器说看得见的是这几个（藏起来的、没挑的不在里面）：别的那几排扔掉
    func keep(libraries l: [ExternalRoot], _ id: String) {
        guard var s = shelves[id] else { return }
        let ids = Set(l.map(\.id)), rows = s.rows.filter { ids.contains($0.key) }
        guard s.libraries != l || rows.count != s.rows.count else { return }
        (s.libraries, s.rows) = (l, rows)
        shelves[id] = s
        save(id)
    }

    // MARK: 收

    /// 服务器自己给的一页（从第 at 部起）：接到原来那份上
    func take(_ p: ExternalPage, at: Int, _ id: String, _ root: ExternalRoot) {
        guard Self.keeps(root), let s = shelves[id] else { return }
        let page = p.titles.map(\.bare), old = s.rows[root.id] ?? Row(), now = Date().timeIntervalSince1970
        guard let row = at == 0 ? old.led(by: page, next: p.next, now: now, trusted: Self.trusted) : old.adding(page, from: at, next: p.next) else { return }
        shelves[id]?.rows[root.id] = row
        save(id)
        ExternalPool.shared.note(id)
    }

    /// 又认出来了几部（ExternalPool：交之前先认）
    func name(_ found: [String: Int], _ id: String, _ root: ExternalRoot) {
        guard !found.isEmpty, shelves[id]?.rows[root.id] != nil else { return }
        shelves[id]?.rows[root.id]?.named.merge(found) { _, new in new }
        named[id, default: [:]].merge(found) { _, new in new }
        save(id)
    }

    /// 从云端拉来的。自己从服务器取过的那几个库不动
    func fill(_ id: String, _ l: [(root: ExternalRoot, list: ExternalPoolList?, at: Double)]) {
        guard var s = shelves[id] else { return }
        if s.libraries.isEmpty { s.libraries = l.map(\.root) }
        for x in l {
            guard let list = x.list, !list.items.isEmpty, s.rows[x.root.id]?.own.isEmpty != false else { continue }
            s.rows[x.root.id] = Row(rest: list, next: list.items.count, at: x.at)
        }
        shelves[id] = s
        gather(id)
        save(id)
    }
}

private extension ExternalPages.Row {
    /// 头一页来了：放最前面，原来那份里接得上的留在后面。
    /// 剧添了集会从很后面挪到最前面，不能见到一部原来有的就从它那儿接：看这一页最后三部，在原来那份里也是挨着排的，才从那儿接下去。
    /// 接不上的（隔了一整页以上的新片、一整页都挪过位置）后面那些不要；接得上、这一页该有却没有的，已经从服务器上拿掉了
    func led(by page: [ExternalTitle], next to: Int?, now: Double, trusted: Double) -> Self {
        let old = keys, new = Set(page.map(\.key))
        var out = Self(own: page, named: found.filter { new.contains($0.key) }, next: to, seen: now, at: now)
        let ends = page.suffix(3).compactMap { t in old.firstIndex(of: t.key) }
        guard now - at < trusted, let first = ends.first, let last = ends.last, ends.count == min(3, page.count), ends == ends.sorted(), last - first < 10 else { return out }
        let mine = own.dropFirst(last + 1).filter { !new.contains($0.key) }, others = rest.items.dropFirst(max(0, last + 1 - own.count)).filter { !new.contains($0.key) }
        let room = max(0, ExternalPages.most - page.count), left = mine.count + others.count, kept = min(room, left)
        for t in mine.prefix(room) {
            out.own.append(t)
            if let n = named[t.key] { out.named[t.key] = n }
        }
        out.rest = ExternalPoolList(Array(others.prefix(max(0, room - mine.count))))
        if kept > 0 { out.at = at }
        out.next = next == nil && kept == left ? nil : (to ?? page.count) + kept
        return out
    }

    /// 接着往下的一页。不挨着的、满了的不收
    func adding(_ page: [ExternalTitle], from: Int, next to: Int?) -> Self? {
        guard count > 0, let next, from <= next, count < ExternalPages.most else { return nil }
        let there = Set(keys), room = ExternalPages.most - count, all = page.filter { !there.contains($0.key) }, more = all.prefix(room)
        var out = self
        // 前面还有从云端拉来的：跟着记成那种写法，「自己取来的」要从头连着
        if rest.items.isEmpty { out.own += more } else { out.rest = ExternalPoolList(rest.items + more.map { ExternalPoolList.Item($0) }) }
        out.next = all.count > room ? next + room : to.map { max($0, next) }
        return out
    }
}

extension ExternalPoolList.Item {
    /// named：服务器没写编号的，靠片名认出来的是哪一部
    init(_ t: ExternalTitle, named: Int? = nil) {
        let own = ExternalShelf.known(t.tmdb)
        self.init(key: t.key, show: !t.isMovie, tmdb: own ?? named, byName: own == nil && named != nil, title: t.title, year: t.year, poster: t.images?.poster != nil)
    }
}

private extension ExternalImages {
    func map(_ f: (String) -> String) -> ExternalImages { ExternalImages(poster: poster.map(f), backdrop: backdrop.map(f), logo: logo.map(f)) }
}

extension ExternalTitle {
    /// 存起来的样子：图去掉服务器的地址，看过没有不留
    var bare: ExternalTitle {
        with { i in i.map { u in u.range(of: "/Items/", options: .backwards).map { String(u[$0.lowerBound...]) } ?? u } }
    }

    /// 图接上现在这条线路的地址
    func on(_ base: String) -> ExternalTitle { with { i in i.map { $0.hasPrefix("/") ? base + $0 : $0 } } }

    private func with(_ f: (ExternalImages) -> ExternalImages) -> ExternalTitle {
        switch self {
        case .movie(var m): (m.images, m.state) = (m.images.map(f), nil); return .movie(m)
        case .show(var s): (s.images, s.state) = (s.images.map(f), nil); return .show(s)
        }
    }
}

extension ExternalStore {
    /// 存着的那几部换成列表上的样子，先后不变。从云端拉来的只有编号，片名用 TMDB 的；册子里还没有的先不出，编号在 lack 里
    func kept(_ row: ExternalPages.Row, on id: String, most: Int = .max) -> (titles: [ExternalTitle], lack: [(kind: ExternalBook.Kind, id: Int)]) {
        let base = server(id)?.base ?? "", english = ContentLanguage.current != nil
        var out = row.own.prefix(most).map { $0.on(base) }, lack: [(kind: ExternalBook.Kind, id: Int)] = []
        for i in row.rest.items.prefix(max(0, most - out.count)) {
            let k: ExternalBook.Kind = i.show ? .tv : .movie
            var (title, original, year) = (i.title, String?.none, i.year)
            if let n = i.tmdb {
                guard let m = book.meta(k, n, english: english), let t = m.title, !t.isEmpty else { lack.append((k, n)); continue }
                // 英文界面照 original 显示（Meta.displayTitle）
                let other = english ? m.englishTitle ?? m.originalTitle : m.originalTitle
                (title, original, year) = (t, other == t ? nil : other, m.year.flatMap { Int($0.prefix(4)) })
                // 靠片名认出来的只补封面和字标（ExternalShelf.art）：画的时候按片名去册子里找
                if i.byName { book.name(k, t, year, is: n, now: Date().timeIntervalSince1970) }
            }
            guard let title else { continue }
            let art = i.poster ? ExternalImages(poster: "\(base)/Items/\(i.key)/Images/Primary?maxWidth=780&quality=90") : nil, own = i.byName ? nil : i.tmdb
            if i.show {
                out.append(.show(ExternalShow(key: i.key, title: title, original: original, year: year, tmdb: own, images: art, seasons: [], brief: true)))
            } else {
                let name = title.replacingOccurrences(of: "/", with: " ") + (year.map { " (\($0))" } ?? "") + ".mkv"
                out.append(.movie(ExternalMovie(key: i.key, title: title, original: original, year: year, tmdb: own, images: art,
                                                files: [ExternalFile(key: i.key, name: name, container: "mkv", item: i.key)], brief: true)))
            }
        }
        return (out, lack)
    }

    /// 服务器自己的那一份来了，按条目编号和云端说过的对上：是哪一部记进册子，不用再拿片名认一次
    func join(_ id: String, _ titles: [ExternalTitle]) {
        let all = ExternalPages.shared.numbers(id)
        guard !all.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        for t in titles where ExternalShelf.known(t.tmdb) == nil && !t.isClip && !t.title.isEmpty {
            let k: ExternalBook.Kind = t.isMovie ? .movie : .tv
            if let n = all[t.key], book.id(k, t.title, t.year) == nil { book.name(k, t.title, t.year, is: n, now: now) }
        }
    }
}
