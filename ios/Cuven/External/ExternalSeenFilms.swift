import Foundation

/// 翻库、搜索时看到过的自己服务器上的电影，留给系统搜索（SpotlightIndex）：清单里每台只有最新的几十部，
/// 老片在 App 里翻到过、点开过服务器页，主屏幕上却搜不到。
/// · 只记本来就画在屏幕上的，不为它多问服务器一句；只有电影（剧没点开过的，凭链接打不开），按 TMDB 编号一部一条，没有编号的、自己拍的不记
/// · 存在本机，只留最近看到的一千部；那台服务器移除了、换了要看的库就去掉，退出登录全部删掉。不同步，不发到任何地方
@MainActor
final class ExternalSeenFilms {
    static let shared = ExternalSeenFilms()

    nonisolated static let most = 1_000

    struct Row: Codable, Equatable, Sendable {
        /// 在哪几台上：服务器的编号 → 路径
        var paths: [String: String]
        var at: Double
        var entry: SpotlightEntry
    }

    private struct Kept: Codable, Sendable {
        var owner: String
        var rows: [Int: Row]
        /// 看到的时候那台服务器挑了哪几个库
        var places: [String: [String]]
    }

    private(set) var rows: [Int: Row] = [:]
    /// 换过几次内容：系统搜索看它知不知道要重新对
    private(set) var turn = 0
    private var places: [String: [String]] = [:]
    private var owner: String?
    private var unsaved = false, untold = false
    private var wait: Task<Void, Never>?
    /// 等多久没有新的才存、才去对（测试里缩短）
    var calm = 10.0

    // MARK: 登录、退出（ExternalStore 叫）

    /// 存着的读进来。不是这个人的不要；读的这一会儿里刚看到的比存着的新
    func open(_ user: String) async {
        let who = PrecacheFiles.id(for: user)
        if owner != who { clear(); owner = who }
        let kept = await Task.detached(priority: .utility) { Self.load() }.value
        guard owner == who, let kept else { return }
        // 没经过退出登录就换了人：上一位的删掉
        guard kept.owner == who else { return Self.save(nil) }
        rows = kept.rows.merging(rows) { _, new in new }
        places = kept.places.merging(places) { _, new in new }
        trim()
        turn += 1
    }

    func signedOut() {
        clear()
        owner = nil
        Self.save(nil)
    }

    private func clear() {
        wait?.cancel()
        (rows, places, wait, unsaved, untold) = ([:], [:], nil, false, false)
        turn += 1
    }

    // MARK: 记

    func saw(_ list: [(id: Int, path: String, entry: SpotlightEntry)], on s: ExternalServer) {
        guard owner != nil, !list.isEmpty else { return }
        places[s.id] = Self.place(s)
        let now = Date().timeIntervalSince1970
        for f in list {
            var row = rows[f.id] ?? Row(paths: [:], at: now, entry: f.entry), e = f.entry
            // 编号照第一次的：换来换去系统那边就得删了重交
            e.id = row.entry.id
            if rows[f.id]?.entry != e { untold = true }
            // 同一部有几个版本的，留头一个
            if row.paths[s.id] == nil { row.paths[s.id] = f.path }
            (row.at, row.entry) = (now, e)
            rows[f.id] = row
        }
        unsaved = true
        trim()
        later()
    }

    /// 名单变了（ExternalStore.save）：移除了的、换了要看的库的，上面的去掉
    func keep(_ servers: [ExternalServer]) {
        guard !rows.isEmpty else { return }
        let now = Dictionary(servers.map { ($0.id, Self.place($0)) }) { a, _ in a }
        let gone = Set(rows.values.flatMap(\.paths.keys)).filter { now[$0] == nil || places[$0] != now[$0] }
        guard !gone.isEmpty else { return }
        for (id, var r) in rows {
            r.paths = r.paths.filter { !gone.contains($0.key) }
            rows[id] = r.paths.isEmpty ? nil : r
        }
        for g in gone { places[g] = nil }
        (unsaved, untold) = (true, true)
        // 去掉的不等：没存下就被关掉，下次打开又都回来了
        flush()
    }

    private static func place(_ s: ExternalServer) -> [String] { s.roots.map(\.id).sorted() }

    private func trim() {
        guard rows.count > Self.most else { return }
        for (id, _) in rows.sorted(by: { ($0.value.at, $0.key) > ($1.value.at, $1.key) }).dropFirst(Self.most) { rows[id] = nil }
    }

    private func later() {
        wait?.cancel()
        wait = Task { [weak self] in
            guard let s = self?.calm else { return }
            try? await Task.sleep(nanoseconds: UInt64(s * 1e9))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// 存下，有新的就叫系统搜索对一遍。停下来一会儿才做：正翻着的时候不去算
    func flush() {
        wait?.cancel()
        wait = nil
        if unsaved, let owner { Self.save(Kept(owner: owner, rows: rows, places: places)) }
        unsaved = false
        guard untold else { return }
        untold = false
        turn += 1
        SpotlightIndex.shared.changed(after: 1)
    }

    // MARK: 用

    /// 交给系统的，最近看到的在前。have：片库里已经有的那几部
    func entries(without have: Set<Int>) -> [SpotlightEntry] {
        rows.filter { !have.contains($0.key) }.sorted { ($0.value.at, $0.key) > ($1.value.at, $1.key) }.map(\.value.entry)
    }

    /// 点了系统搜索里的一部：链接里只有路径的编号，它在哪台的哪儿
    func path(of link: String) -> String? {
        guard let r = rows.values.first(where: { $0.entry.id.hasSuffix("p=" + link) }) else { return nil }
        return r.paths.values.first { PrecacheFiles.id(for: $0) == link } ?? r.paths.min { $0.key < $1.key }?.value
    }

    // MARK: 存

    nonisolated private static let file: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("seen-films.json")
    }()

    /// 一个接一个写：先存的不会盖掉后来的
    nonisolated private static let queue = DispatchQueue(label: "us.cuven.seen-films", qos: .utility)

    nonisolated private static func load() -> Kept? {
        queue.sync { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } }
    }

    nonisolated private static func save(_ k: Kept?) {
        queue.async {
            guard let k, !k.rows.isEmpty else { try? FileManager.default.removeItem(at: file); return }
            if let d = try? JSONEncoder().encode(k) { try? d.write(to: file, options: .atomic) }
        }
    }
}
