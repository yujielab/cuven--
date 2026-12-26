import Foundation

// MARK: - 系统搜索（聚焦）里找得到片库的影片
//
// 主屏幕往下拉的搜索里写片名，出来的就是这一部，点了打开它的详情页（DeepLink，和小组件、通知同一条路）。
// · 有哪些：片库的电影、剧，用户自己服务器上并进片库的那几部，新的在前；后面接着在自己服务器上翻到、搜到过的电影（ExternalSeenFilms），最多两千部。直播、短剧、自己拍的不进
// · 交给系统的只有片名、原名、年份、简介，和本机已经有的小海报。没有服务器的地址、账户、路径（编号是路径的散列，倒推不出来）
// · 什么时候：打开 App、片库一到就对一遍（退到后台也接着做完）；以后变了过一会儿再对。只补多了的、改了的，去掉没有了的；
//   退出登录、换了人马上全部去掉
// 交出去了哪些记在本机：只有编号和内容的散列。光记着不算数：每次打开问系统一声还有几部，少了的从头交
// （用户 2026-12-24「好像没有生效」：以前等十五秒才开始、用最低的优先级、只认自己记的。恢复备份、系统重建过索引以后，
//   系统里一部都没有，这里还以为都交过了，再也不交）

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

    /// 内容变没变。前面的数是写法的版本：交给系统的样子改了就加一，全部重交一遍
    var mark: String { PrecacheFiles.id(for: (["2", title, year.map(String.init) ?? "", text ?? ""] + names).joined(separator: "\n")) }
}

/// 交给系统的那几件事（测试时换成假的）
struct SpotlightDoor: Sendable {
    /// 交一批。回错在哪（只有域和代码）；nil：成了
    var put: @Sendable ([(entry: SpotlightEntry, poster: Data?)]) async -> String?
    var drop: @Sendable ([String]) async -> Bool
    var wipe: @Sendable () async -> Bool
    /// 系统里现在有几部；问不出来是 nil
    var count: @Sendable () async -> Int? = { nil }
    /// 退到后台以后还让做一会儿；回来的那个叫一声就放开
    var hold: @MainActor @Sendable () -> (@MainActor () -> Void) = { {} }
    /// 系统说它那边的要重来（SpotlightIndex.forgotten）
    var listen: @MainActor @Sendable () -> Void = {}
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
    /// 排着的那一次，和头一回说要对是什么时候；换一次作废一次
    private var wait: Task<Void, Never>?
    private var since: Date?
    private var serial = 0
    /// 这次打开 App 问过系统还有几部了；系统说要重来的（nil 是全部）
    private var checked = false
    private var lost: [String]? = []
    /// 片库还没到、系统不收：过一会儿再来，来过几回了
    private var tries = 0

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
        (done, tries) = ("", 0)
        door?.listen()
        changed(after: 3)
    }

    /// 片库、语言变了：过一会儿对一遍（连着变只对最后一次，最多往后推半分钟）。这次打开还没对完过的，三秒就对
    func changed(after s: Double = 20) {
        guard user != nil, door != nil else { return }
        let first = since ?? Date()
        since = first
        arm(min(done.isEmpty ? min(s, 3) : s, max(0, 30 - Date().timeIntervalSince(first))))
    }

    private func arm(_ s: Double) {
        wait?.cancel()
        wait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(s))
            guard !Task.isCancelled else { return }
            self?.start()
        }
    }

    /// 退到后台：排着的马上做，不等下次打开（打开几秒就走的人也找得到）
    func leaving() {
        ExternalSeenFilms.shared.flush()
        guard since != nil, user != nil else { return }
        wait?.cancel()
        start()
    }

    /// 系统说这几部（nil 是全部）它那边没有了
    func forgotten(_ ids: [String]?) {
        if let ids, let old = lost { lost = old + ids } else { lost = nil }
        done = ""
        changed(after: 1)
    }

    /// 过一会儿再来；一直不行的这次打开就算了
    private func later(_ s: Double) {
        guard tries < 12 else { return }
        tries += 1
        since = Date()
        arm(s)
    }

    /// 退出登录：排着的不做了，交出去的全部去掉。先把记着的删了：没去干净就被关掉的，下次打开接着去
    func signedOut() {
        user = nil
        wait?.cancel()
        (since, checked, lost) = (nil, false, [])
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
        since = nil
        guard let user, let door else { return }
        guard let now = source?() else { return later(10) }
        guard now.key != done else { return }
        let list = now.list()
        serial += 1
        let mine = serial, before = job, release = door.hold()
        // 一次一件：前一次还在交的停下来，等它停稳。不用最低的那档优先级（.background）：手机忙、省电的时候它几乎排不上
        job = Task(priority: .utility) { [weak self] in
            await before?.value
            let whole = await self?.run(Array(list.prefix(Self.most)), user, door, mine)
            if whole == true { self?.done = now.key } else if let self, mine == self.serial, self.user == user { self.later(60) }
            release()
        }
    }

    /// 回对完了没有
    private func run(_ list: [SpotlightEntry], _ who: String, _ door: SpotlightDoor, _ mine: Int) async -> Bool {
        guard mine == serial else { return false }
        if note == nil { note = await Task.detached(priority: .utility) { Self.load() }.value }
        guard mine == serial else { return false }
        // 换了人、不知道以前交过什么：从头来
        if note?.owner != who {
            guard await door.wipe(), mine == serial else { return false }
            note = SpotlightNote(owner: who)
            // 先记下是谁的：头一次交到一半被关掉、接着就退出登录的，也知道有东西要去掉
            Self.save(SpotlightNote(owner: who))
        }
        // 记着交过、系统那边却没有了的：从头交
        if let lost { for id in lost { note?.rows[id] = nil } } else { note?.rows = [:] }
        lost = []
        if !checked, let had = note?.rows.count, had > 0, let have = await door.count() {
            guard mine == serial else { return false }
            Perf.log("spotlight: system has \(have) of \(had)")
            if have < had / 2 { note?.rows = [:] }
        }
        checked = true
        guard let old = note else { return false }
        let gone = await Task.detached(priority: .utility) { old.gone(list) }.value
        var whole = true, left = 200, added = 0
        for i in stride(from: 0, to: gone.count, by: Self.batch) {
            let some = Array(gone[i..<min(i + Self.batch, gone.count)])
            guard mine == serial, await door.drop(some) else { whole = false; break }
            for id in some { note?.rows[id] = nil }
        }
        // 一批一批地对：海报的原图也跟着一批读一批放，不把两千张一起读进内存
        for i in stride(from: 0, to: list.count, by: Self.batch) where whole {
            let part = Array(list[i..<min(i + Self.batch, list.count)]), can = left
            let (some, rest) = await Task.detached(priority: .utility) {
                var n = can
                return (old.fresh(part, left: &n, picture: door.picture), n)
            }.value
            left = rest
            if some.isEmpty { continue }
            guard mine == serial else { whole = false; break }
            let taken = await put(some, door)
            for (e, pic) in taken {
                note?.rows[e.id] = .init(mark: e.mark, pictured: pic != nil)
            }
            added += taken.count
            if taken.isEmpty { whole = false; break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // 半路停下的也记着交过哪些
        guard user == who, let now = note else { return false }
        guard now != old else { return whole }
        Self.save(now)
        let have = await door.count()
        Perf.log("spotlight: +\(added) -\(gone.count) → \(now.rows.count), system has \(have.map(String.init) ?? "?")")
        return whole
    }

    /// 交一批，回收下了的。整批不收的分成小份再交：里面有一部不对的，不连累别的
    private func put(_ some: [(entry: SpotlightEntry, poster: Data?)], _ door: SpotlightDoor) async -> [(entry: SpotlightEntry, poster: Data?)] {
        guard let wrong = await door.put(some) else { return some }
        Perf.log("spotlight: \(some.count) refused, \(wrong)")
        guard some.count > 1 else { return [] }
        var taken: [(entry: SpotlightEntry, poster: Data?)] = [], refused = 0
        for i in stride(from: 0, to: some.count, by: 10) {
            let few = Array(some[i..<min(i + 10, some.count)])
            if await door.put(few) == nil { taken += few } else { refused += 1 }
            // 头三份都不收：不是哪一部的事，是现在交不了
            if refused == 3, taken.isEmpty { break }
        }
        return taken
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
