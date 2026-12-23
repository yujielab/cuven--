import Foundation

// MARK: - 系统搜索（聚焦）里找得到片库的影片
//
// 主屏幕往下拉的搜索里写片名，出来的就是这一部，点了打开它的详情页（DeepLink，和小组件、通知同一条路）。
// · 有哪些：片库的电影、剧，用户自己服务器上并进片库的那几部，新的在前，最多两千部。直播、短剧、自己拍的不进
// · 交给系统的只有片名、原名、年份、简介，和本机已经有的小海报。没有服务器的地址、账户、路径（编号是路径的散列，倒推不出来）
// · 什么时候：片库变了以后过一会儿在后台慢慢对一遍，只补多了的、改了的，去掉没有了的；退出登录、换了人马上全部去掉
// 交出去了哪些记在本机，「打开影片」这个快捷指令也从这里找（App/CuvenIntents.swift）

struct SpotlightEntry: Codable, Equatable, Sendable {
    /// 就是链接（cuven://movie/…），点了照它打开
    var id: String
    var isMovie: Bool
    var title: String
    /// 别的叫法：原名、英文名
    var names: [String] = []
    var year: Int?
    var text: String?
    /// 海报（TMDB 的、服务器上的地址，原样）。只用来看本机有没有，不交出去、不去下
    var art: [String] = []

    /// 主页、列表里常用的那几个尺寸，有哪张用哪张
    var posters: [URL] { art.flatMap { p in ["w342", "w500", "w185"].compactMap { TMDBImage.url(p, $0) } } }

    /// 内容变没变
    var mark: String { PrecacheFiles.id(for: ([title, year.map(String.init) ?? "", text ?? ""] + names).joined(separator: "\n")) }
}

/// 交给系统的那几件事（测试时换成假的）。回成没成
struct SpotlightDoor: Sendable {
    var put: @Sendable ([(entry: SpotlightEntry, poster: Data?)]) async -> Bool
    var drop: @Sendable ([String]) async -> Bool
    var wipe: @Sendable () async -> Bool
    /// 本机现成有的图
    var picture: @Sendable (URL) -> Data?
}

/// 交出去了哪些（存在本机）
struct SpotlightNote: Codable, Equatable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        var isMovie: Bool
        var title: String
        var names: [String]
        var year: Int?
        var mark: String
        /// 有没有带海报：那时本机还没有的，以后有了补上
        var pictured: Bool
    }

    /// 是谁的片库（账户编号的散列）
    var owner: String
    var rows: [String: Row] = [:]

    /// 要补的、要去掉的。海报后来有了的也补，一次最多看这么多部：每部都要去翻一下图片缓存
    func plan(_ now: [SpotlightEntry], look: Int = 200, picture: (URL) -> Data?) -> (put: [(entry: SpotlightEntry, poster: Data?)], drop: [String]) {
        var put: [(entry: SpotlightEntry, poster: Data?)] = [], left = look
        for e in now {
            let old = rows[e.id], same = old?.mark == e.mark
            if same, old?.pictured == true || left <= 0 { continue }
            if same { left -= 1 }
            let pic = e.posters.lazy.compactMap(picture).first
            if !same || pic != nil { put.append((e, pic)) }
        }
        let ids = Set(now.map(\.id))
        return (put, rows.keys.filter { !ids.contains($0) }.sorted())
    }
}

@MainActor
final class SpotlightIndex {
    static let shared = SpotlightIndex()

    /// 最多这么多部；一批交多少、歇多久
    nonisolated static let most = 2_000, batch = 100

    var door: SpotlightDoor? = .system
    /// 现在片库里有哪些。key：变没变过看它。还没读齐的是 nil（这时候对，会把还没读到的当成没有了）
    typealias Source = @MainActor () -> (key: String, list: @MainActor () -> [SpotlightEntry])?
    private var source: Source?
    /// 上一次对完的是哪一份
    private var done = ""
    private var user: String?
    private var note: SpotlightNote?
    private var job: Task<Void, Never>?
    /// 排着的那一次；换一次作废一次
    private var wait: Task<Void, Never>?
    private var serial = 0

    nonisolated private static let file: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("spotlight.json")
    }()

    /// App 起来了、登录了。没有登录的：上次的都去掉
    func attach(user u: String?, source s: @escaping Source) {
        guard !DemoData.enabled else { return }
        source = s
        guard let u else { return signedOut() }
        user = PrecacheFiles.id(for: u)
        done = ""
        changed(after: 15)
    }

    /// 片库、语言变了：过一会儿对一遍（连着变只对最后一次）
    func changed(after s: Double = 20) {
        guard user != nil, door != nil else { return }
        wait?.cancel()
        wait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(s))
            guard !Task.isCancelled else { return }
            self?.start()
        }
    }

    /// 退出登录：排着的不做了，交出去的全部去掉。先把记着的删了：没去干净就被关掉的，下次打开接着去
    func signedOut() {
        user = nil
        wait?.cancel()
        serial += 1
        let was = Self.load() != nil || note != nil
        note = nil
        guard was, let door else { return }
        Self.save(SpotlightNote(owner: ""))
        let before = job
        job = Task {
            await before?.value
            if await door.wipe(), self.user == nil { Self.save(nil) }
        }
    }

    private func start() {
        guard let user, let door, let now = source?(), now.key != done else { return }
        let list = now.list()
        serial += 1
        let mine = serial, before = job
        // 一次一件：前一次还在交的停下来，等它停稳
        job = Task(priority: .background) { [weak self] in
            await before?.value
            if await self?.run(Array(list.prefix(Self.most)), user, door, mine) == true { self?.done = now.key }
        }
    }

    /// 回对完了没有
    private func run(_ list: [SpotlightEntry], _ who: String, _ door: SpotlightDoor, _ mine: Int) async -> Bool {
        guard mine == serial else { return false }
        if note == nil { note = await Task.detached(priority: .background) { Self.load() }.value }
        guard mine == serial else { return false }
        // 换了人、不知道以前交过什么：从头来
        if note?.owner != who {
            guard await door.wipe(), mine == serial else { return false }
            note = SpotlightNote(owner: who)
        }
        guard let old = note else { return false }
        let plan = await Task.detached(priority: .background) { old.plan(list, picture: door.picture) }.value
        var whole = true
        for i in stride(from: 0, to: plan.drop.count, by: Self.batch) {
            let some = Array(plan.drop[i..<min(i + Self.batch, plan.drop.count)])
            guard mine == serial, await door.drop(some) else { whole = false; break }
            for id in some { note?.rows[id] = nil }
        }
        for i in stride(from: 0, to: plan.put.count, by: Self.batch) {
            let some = Array(plan.put[i..<min(i + Self.batch, plan.put.count)])
            guard mine == serial, await door.put(some) else { whole = false; break }
            for (e, pic) in some {
                note?.rows[e.id] = .init(isMovie: e.isMovie, title: e.title, names: e.names, year: e.year, mark: e.mark, pictured: pic != nil)
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // 半路停下的也记着交过哪些
        guard user == who, let now = note else { return false }
        guard now != old else { return whole }
        Self.save(now)
        Perf.log("spotlight: +\(plan.put.count) -\(plan.drop.count) → \(now.rows.count)")
        return whole
    }

    // MARK: 照片名找（快捷指令、Siri）

    /// 记着的那些：片库还没读进来、App 是被系统在后台叫起来的，也找得到
    private func rows() -> [String: SpotlightNote.Row] {
        guard let n = note ?? Self.load(), !n.owner.isEmpty else { return [:] }
        return n.rows
    }

    func titles(ids: [String]) -> [(id: String, row: SpotlightNote.Row)] {
        let all = rows()
        return ids.compactMap { id in all[id].map { (id, $0) } }
    }

    /// 像的在前，最多几部。空的话是片名靠前的几部
    func titles(like text: String, most n: Int = 12) -> [(id: String, row: SpotlightNote.Row)] {
        let all = rows().map { (id: $0.key, row: $0.value) }.sorted { ($0.row.year ?? 0, $0.id) > ($1.row.year ?? 0, $1.id) }
        let q = TitleText.Query(text)
        guard !q.isEmpty else { return Array(all.prefix(n)) }
        let index = TitleIndex(all.map { TitleIndex.Raw(isMovie: $0.row.isMovie, path: $0.id, names: [$0.row.title] + $0.row.names, file: nil, year: $0.row.year, season: nil) })
        return index.find(q).sorted { ($0.score, -$0.row) > ($1.score, -$1.row) }.prefix(n).map { all[$0.row] }
    }

    // MARK: 存

    nonisolated private static func load() -> SpotlightNote? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SpotlightNote.self, from: $0) }
    }

    nonisolated private static func save(_ n: SpotlightNote?) {
        guard let n else { try? FileManager.default.removeItem(at: file); return }
        if let d = try? JSONEncoder().encode(n) { try? d.write(to: file, options: .atomic) }
    }
}
