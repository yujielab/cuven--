import Foundation

// MARK: - 系统搜索（聚焦）里找得到片库的影片
//
// 主屏幕往下拉的搜索里写片名，出来的就是这一部，点了打开它的详情页（DeepLink，和小组件、通知同一条路）。
// · 有哪些：片库的电影、剧，用户自己服务器上并进片库的那几部，新的在前，最多两千部。直播、短剧、自己拍的不进
// · 交给系统的只有片名、原名、年份、简介，和本机已经有的小海报。没有服务器的地址、账户、路径（编号是路径的散列，倒推不出来）
// · 什么时候：片库变了以后过一会儿在后台慢慢对一遍，只补多了的、改了的，去掉没有了的；退出登录、换了人马上全部去掉
// 交出去了哪些记在本机：只有编号和内容的散列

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
        var mark: String
        /// 有没有带海报：那时本机还没有的，以后有了补上
        var pictured: Bool
    }

    /// 是谁的片库（账户编号的散列）
    var owner: String
    var rows: [String: Row] = [:]

    /// 要补的。海报后来有了的也补，left：还能再看几部（每部都要去翻一下图片缓存）
    func fresh(_ now: [SpotlightEntry], left: inout Int, picture: (URL) -> Data?) -> [(entry: SpotlightEntry, poster: Data?)] {
        var put: [(entry: SpotlightEntry, poster: Data?)] = []
        for e in now {
            let old = rows[e.id], same = old?.mark == e.mark
            if same, old?.pictured == true || left <= 0 { continue }
            if same { left -= 1 }
            let pic = e.posters.lazy.compactMap(picture).first
            if !same || pic != nil { put.append((e, pic)) }
        }
        return put
    }

    /// 没有了的
    func gone(_ now: [SpotlightEntry]) -> [String] {
        let ids = Set(now.map(\.id))
        return rows.keys.filter { !ids.contains($0) }.sorted()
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
        let who = PrecacheFiles.id(for: u)
        // 没经过退出登录就换成了别人：上一位的马上去掉，不等片库读齐
        if let user, user != who { signedOut() }
        user = who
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
            // 先记下是谁的：头一次交到一半被关掉、接着就退出登录的，也知道有东西要去掉
            Self.save(SpotlightNote(owner: who))
        }
        guard let old = note else { return false }
        let gone = await Task.detached(priority: .background) { old.gone(list) }.value
        var whole = true, left = 200, added = 0
        for i in stride(from: 0, to: gone.count, by: Self.batch) {
            let some = Array(gone[i..<min(i + Self.batch, gone.count)])
            guard mine == serial, await door.drop(some) else { whole = false; break }
            for id in some { note?.rows[id] = nil }
        }
        // 一批一批地对：海报的原图也跟着一批读一批放，不把两千张一起读进内存
        for i in stride(from: 0, to: list.count, by: Self.batch) where whole {
            let part = Array(list[i..<min(i + Self.batch, list.count)]), can = left
            let (some, rest) = await Task.detached(priority: .background) {
                var n = can
                return (old.fresh(part, left: &n, picture: door.picture), n)
            }.value
            left = rest
            if some.isEmpty { continue }
            guard mine == serial, await door.put(some) else { whole = false; break }
            for (e, pic) in some {
                note?.rows[e.id] = .init(mark: e.mark, pictured: pic != nil)
            }
            added += some.count
            try? await Task.sleep(for: .milliseconds(200))
        }
        // 半路停下的也记着交过哪些
        guard user == who, let now = note else { return false }
        guard now != old else { return whole }
        Self.save(now)
        Perf.log("spotlight: +\(added) -\(gone.count) → \(now.rows.count)")
        return whole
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
