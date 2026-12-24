import Foundation

/// 每台媒体服务器的页面上记着的几样，只在这台设备上：每个库怎么排、只看哪些；用户在 Emby 主页上排过的先后；
/// 服务器推荐的那几排（一天最多问一次）。按 Cuven 账户、在那台服务器上的账户分开，移除了服务器跟着删
@MainActor
final class ServerMemory {
    static let shared = ServerMemory()

    /// 一个库怎么排、只看哪些
    struct Choice: Codable, Hashable {
        var sort = ExternalSort.added, filter = ExternalFilter()
        /// 和平常的方向反着
        var reversed = false

        /// 又点了一下正用着的：反过来；点别的：换成它平常的方向
        mutating func pick(_ s: ExternalSort) {
            reversed = s == sort ? !reversed : false
            sort = s
        }
        var isAscending: Bool { sort.isAscending != reversed }
    }

    /// 「因为你看过《…》」的一排。图的地址只有「/Items/…」这一截
    struct Pick: Codable, Hashable { var name: String, titles: [ExternalTitle] }

    private struct Page: Codable {
        var home: [ExternalRoot]?
        var picks: [Pick] = []
        /// 上次问推荐是什么时候（秒）
        var asked = 0.0
    }

    private static let file = "external-memory.json", key = "cuven.external.choices", day = 86_400.0

    private var pages: [String: Page]
    private var choices: [String: Choice]
    /// 正在问的，和这回打开 App 没问成的
    private var asking: [String: Task<[Pick], Never>] = [:]

    private init() {
        pages = DiskCache.load([String: Page].self, Self.file) ?? [:]
        choices = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? [:]
    }

    private var store: ExternalStore { .shared }

    private func key(_ id: String) -> String { "\(ExternalPath.hash(store.user ?? ""))/\(id)/\(ExternalPath.hash(store.server(id)?.userId ?? ""))" }

    // MARK: 怎么排、只看哪些

    func choice(_ id: String, _ root: ExternalRoot) -> Choice {
        guard !root.isStudio, var c = choices[key(id) + "/" + slot(root)] else { return Choice() }
        let s = store.server(id), sorts = root.sorts(on: s)
        // 服务器换过版本、后来才知道是仿的：不认的不拿去问
        if !sorts.contains(c.sort) { (c.sort, c.reversed) = (.added, false) }
        if s?.loose == true { (c.filter.favorite, c.filter.uhd, c.filter.airing, c.filter.years) = (false, false, false, []) }
        return c
    }

    func keep(_ c: Choice, _ id: String, _ root: ExternalRoot) {
        guard store.server(id) != nil, !root.isStudio, !root.sorts(on: store.server(id)).isEmpty else { return }
        let k = key(id) + "/" + slot(root)
        guard choices[k] != c else { return }
        choices[k] = c == Choice() ? nil : c
        saveChoices()
    }

    private func slot(_ r: ExternalRoot) -> String { r.id.isEmpty ? r.type ?? "" : r.id }

    private func saveChoices() {
        if choices.isEmpty { UserDefaults.standard.removeObject(forKey: Self.key) }
        else if let d = try? JSONEncoder().encode(choices) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    // MARK: 用户在 Emby 主页上排过的

    /// 在 App 里挑过库的，听这边的；仿 Emby 的没有
    private func arranges(_ s: ExternalServer) -> Bool { s.kind == .emby && s.loose != true && s.roots.isEmpty }

    /// 上次问到的
    func home(_ id: String) -> [ExternalRoot]? { store.server(id).map(arranges) == true ? pages[key(id)]?.home : nil }

    /// 问一次。没有这一样的、没排过的是 nil；没问成的照上次的
    func arrange(_ id: String, _ libraries: [ExternalRoot]) async -> [ExternalRoot]? {
        let k = key(id)
        guard let s = store.server(id), arranges(s) else { return nil }
        let now: [ExternalRoot]?
        do { now = EmbySection.arranged(try await store.media(s) { try await $0.sections() }, libraries) } catch {
            guard ExternalStore.plain(error) == .notFound else { return home(id) }
            now = nil
        }
        guard k == key(id), store.server(id) != nil else { return nil }
        if pages[k]?.home != now {
            pages[k, default: Page()].home = now
            DiskCache.save(pages, Self.file)
        }
        return now
    }

    // MARK: 服务器推荐的

    /// 一天最多问一次，没有也记着；没问成的这回打开 App 不再问
    func picks(_ id: String) async -> [Pick] {
        let k = key(id), now = Date().timeIntervalSince1970
        guard let s = store.server(id), s.kind.isMediaServer, s.loose != true, store.reachable.contains(s) else { return [] }
        if let p = pages[k], p.asked <= now, now - p.asked < Self.day { return on(p.picks, s) }
        if let job = asking[k] { return await on(job.value, s) }
        let job = Task { () -> [Pick] in
            guard let roots = try? await store.room(s) else { return [] }
            // 挑过库、藏过库的只在那几个里推，最多问两个
            let places: [ExternalRoot?] = roots.isEmpty ? [nil] : Array(roots.filter { $0.type == "movies" }.prefix(2))
            var out: [Pick] = []
            for p in places {
                guard let l = try? await store.media(s, { try await $0.picks(in: p) }) else { return [] }
                for x in l where !out.contains(where: { $0.name == x.name }) { out.append(Pick(name: x.name, titles: x.titles.map(\.bare))) }
            }
            guard k == key(id), store.server(id) != nil else { return [] }
            pages[k, default: Page()].picks = Array(out.prefix(2))
            pages[k, default: Page()].asked = Date().timeIntervalSince1970
            DiskCache.save(pages, Self.file)
            return Array(out.prefix(2))
        }
        asking[k] = job
        let out = await job.value
        // 问成了的往后看存着的
        if pages[k].map({ $0.asked >= now }) == true { asking[k] = nil }
        return on(out, s)
    }

    private func on(_ l: [Pick], _ s: ExternalServer) -> [Pick] {
        let base = store.server(s.id)?.base ?? s.base
        return l.map { p in Pick(name: p.name, titles: p.titles.map { $0.on(base) }) }
    }

    // MARK: 扔

    func forget(_ id: String) {
        // 只删这个 Cuven 账户的：这台设备上别的账户也加着同一台的，留着它的
        let mark = "\(ExternalPath.hash(store.user ?? ""))/\(id)/"
        asking = asking.filter { !$0.key.hasPrefix(mark) }
        if pages.contains(where: { $0.key.hasPrefix(mark) }) {
            pages = pages.filter { !$0.key.hasPrefix(mark) }
            DiskCache.save(pages, Self.file)
        }
        if choices.contains(where: { $0.key.hasPrefix(mark) }) {
            choices = choices.filter { !$0.key.hasPrefix(mark) }
            saveChoices()
        }
    }
}

extension ExternalStore {
    /// 这台服务器上看到一半的、下一集：手上现成的（pullStates），不另外去问
    func watching(_ id: String) -> [WatchEntry] {
        guard let model else { return [] }
        var seen = Set<String>()
        return Array(model.playback.continueWatching.filter { e in
            guard ExternalPath.server(of: e.path) == id, e.seriesPath.map({ model.season(path: $0) != nil }) ?? (model.video(path: e.path) != nil) else { return false }
            return seen.insert(e.seriesPath ?? e.path).inserted
        }.prefix(20))
    }

    /// 「随机」：这个库里随便一部，照着筛的条件。一部都没有的是 nil
    func surprise(_ id: String, _ root: ExternalRoot, _ filter: ExternalFilter) async throws -> HomeEntry? {
        guard let s = server(id) else { throw ExternalError.notFound }
        do {
            guard let t = try await media(s, { try await $0.surprise(in: root, filter: filter) }) else { return nil }
            return await host(id, [t]).first
        } catch { throw Self.plain(error) }
    }
}
