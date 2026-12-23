import Foundation
import Observation

/// 「快速添加」（用户要求 2026-12-23「用户接入某个emby时这个emby的所有电影列表和logo列表和缓存和其它信息均要上传Cuven Max Cloud，
/// 当其它某个用户再填入相同的服务器域名时可以选择从Cuven Max Cloud直接拉取以达到快速添加」）：
/// 同一台 Emby / Jellyfin、同一个域名，在 Cuven Max Cloud 上有一份大家合着用的影片列表（只有编号，见 ExternalPoolList）。
/// · 交：翻库时本来就取到的那几页（ExternalPages 里自己从服务器取来的），静下来以后一起交，云端已经有的不交。不为它去翻整个库
///   （用户 2026-12-23「不要扫库」）；只有云端没有、这个人也没翻到过的那些库，各取头一页，一台一星期最多一回；
/// · 拉：添加服务器时、换了设备恢复服务器时。拉来的放进 ExternalPages，页面一点进去就有。
/// 地址、账户、文件、看过没有都不交；家庭视频、音乐视频、合集、收藏不交；WebDAV 和朋友分享来的不沾边。
/// 没在第 2 版说明上同意过的（ExternalCloud.pools）什么都不做；后台没上线、连不上、验不过：一声不响，照旧从服务器读
@MainActor
@Observable
final class ExternalPool {
    static let shared = ExternalPool()

    /// 几秒（测试里缩短）：静多久再交；没翻到过的库隔多久取下一页；拉的时候最多等多久
    @ObservationIgnored var calm = 20.0
    @ObservationIgnored var pause = 0.6
    @ObservationIgnored var patience = 12.0
    /// 云端收不收这个地址（测试里换掉：假的服务器在本机）
    @ObservationIgnored var accepts: (_ base: String, _ trusted: String?) -> Bool = ExternalPool.isOutside

    /// 按账户存在本机：到什么时候为止先别去（秒）。没有地址
    private struct Rest: Codable {
        /// 后台没上线、今天的次数用完了
        var until = 0.0
        /// 这一台云端连不上、不收
        var servers: [String: Double] = [:]
        /// 没翻到过的那些库，上次各取一页是什么时候
        var swept: [String: Double] = [:]
    }

    /// 云端的池里一个库是什么样子：什么时候交的、几部、头一截对不对得上
    private struct Held: Decodable {
        struct One: Decodable { var at: Double?, n: Int?, top: String? }
        var libraries: [String: One]
    }

    /// 要交的一个库
    private struct Due {
        var root: ExternalRoot, list: ExternalPoolList, end: Bool
        /// 存着的整串的编号，连同从云端拉来的
        var keys: [String]
        var mark: String { "\(list.top) \(list.items.count) \(end)" }
    }

    @ObservationIgnored private var rest = Rest()
    @ObservationIgnored private var owner: String?
    /// 换了人、关掉了加一：手上那一个请求回来就不算了
    @ObservationIgnored private var epoch = 0
    /// 有新取到的页、还没交的是哪几台
    @ObservationIgnored private var waiting = Set<String>()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var sweeping: Task<Void, Never>?
    @ObservationIgnored private var filling: [String: Task<Void, Never>] = [:]
    /// 云端有什么（问来的记一小时）；交过的、云端已经有了的是什么样子
    @ObservationIgnored private var held: [String: (at: Double, libraries: [String: Held.One])] = [:]
    @ObservationIgnored private var sent: [String: [String: String]] = [:]

    private init() {}

    private var cloud: ExternalCloud { .shared }
    private var store: ExternalStore { .shared }
    private var pages: ExternalPages { .shared }
    private var now: Double { Date().timeIntervalSince1970 }

    // MARK: 云端收不收

    /// 填的是不是一个外面的域名（只看写法，不连网）。协议、端口、路径不写也行；写明了 http:// 的不算：云端只收加密的
    nonisolated static func isPublic(_ address: String) -> Bool {
        guard let a = ExternalAddress.parts(address), a.scheme != "http" else { return false }
        return isDomain(a.host)
    }

    /// 加密的、证书没问题的外面的域名
    nonisolated static func isOutside(_ base: String, _ trusted: String?) -> Bool {
        guard trusted == nil, let u = URL(string: base), u.scheme?.lowercased() == "https", let h = u.host else { return false }
        return isDomain(h.lowercased())
    }

    /// 和后台（watch/ 的 publicURL）一样：不收 IP、只在家里的名字、Cuven 自己的服务
    private nonisolated static func isDomain(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, !host.contains(":"), !host.contains("["), parts.allSatisfy({ !$0.isEmpty }), parts.last?.contains(where: \.isLetter) == true else { return false }
        return !["local", "internal", "lan", "home.arpa", "localhost", "localdomain", "home", "corp", "intranet", "private", "ts.net", "cuven.us", "cuven.online", "workers.dev"]
            .contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private nonisolated static func shares(_ r: ExternalRoot) -> Bool { [nil, "movies", "tvshows", "mixed"].contains(r.type) && ExternalPoolList.isKey(r.id) }

    /// 这一台能不能合着用：保管处有它、云端连得上它，这会儿也没歇着
    private func fits(_ s: ExternalServer) -> Bool {
        guard s.kind.isMediaServer, cloud.holds(s.id) else { return false }
        let c = CloudServer(s, ExternalSecret())
        load()
        return accepts(c.base ?? "", c.trusted) && now >= max(rest.until, rest.servers[s.id] ?? 0)
    }

    // MARK: 问

    private struct Trouble: Decodable { var error: String? }

    /// 没同意、换了人的当没连上。云端说没记着同意（刚清空过，记着的是以前那一版）：再告诉它一次
    private func ask(_ method: String, _ path: String, _ body: [String: Any]? = nil) async -> (code: Int, data: Data, why: String?) {
        let mine = epoch
        guard cloud.pools, let uid = cloud.user, await cloud.confirmed() else { return (0, Data(), nil) }
        let raw = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        for again in [false, true] {
            guard mine == epoch, cloud.pools, cloud.user == uid else { break }
            let (code, d) = await cloud.send(uid, method, path, raw), why = (try? JSONDecoder().decode(Trouble.self, from: d))?.error
            if code == 403, why == "consent_required", !again, mine == epoch, await cloud.confirmed(again: true) { continue }
            return mine == epoch ? (code, d, why) : (0, Data(), nil)
        }
        return (0, Data(), nil)
    }

    /// 云端有没有这台服务器的影片列表。说不准的都是没有
    func has(_ found: ExternalConnect.Found) async -> Bool {
        guard cloud.pools, found.kind.isMediaServer, accepts(found.base, found.trusted), let id = found.serverId, !id.isEmpty else { return false }
        struct Answer: Decodable { var found: Bool }
        let job = Task<Bool, Error> {
            let r = await ask("POST", "/v1/pool/find", ["server": ["kind": found.kind.rawValue, "base": found.base, "serverId": id]])
            return r.code == 200 && (try? JSONDecoder().decode(Answer.self, from: r.data))?.found == true
        }
        defer { job.cancel() }
        return (try? await ExternalStore.first(job, within: patience / 2)) == true
    }

    // MARK: 拉

    private struct Opened: Decodable {
        struct Library: Decodable { var id: String, name: String?, type: String?, at: Double?, list: String? }
        /// 一个看不懂的不耽误别的
        private struct One: Decodable {
            var library: Library?
            init(from d: Decoder) throws { library = try? Library(from: d) }
        }
        private enum Keys: String, CodingKey { case libraries }
        var libraries: [Library]
        init(from d: Decoder) throws { libraries = try d.container(keyedBy: Keys.self).decode([One].self, forKey: .libraries).compactMap(\.library) }
    }

    /// 登录好了、还没收进来的那台：云端有的影片列表放进这台设备上存着的，回有哪几个库（云端只有放电影、剧集的）。
    /// 没有、不给、太慢都是 nil，照老办法从服务器读
    func pull(_ d: ExternalConnect.Draft) async -> [ExternalRoot]? {
        let s = d.server
        guard cloud.pools, s.kind.isMediaServer, accepts(s.base, s.trusted), let id = s.serverId, !id.isEmpty, let user = s.userId, let token = d.secret.token else { return nil }
        let job = Task<[ExternalRoot]?, Error> {
            await open(["kind": s.kind.rawValue, "base": s.base, "serverId": id, "userId": user, "token": token], into: s.id, as: user)
        }
        guard let got = try? await ExternalStore.first(job, within: patience), let roots = got else {
            job.cancel()
            return nil
        }
        // 头几排的片名这就去问，不等它：「已添加」停的那一下里就回来了，点进去马上有。别的露出来时再问
        var seen = Set<String>()
        let want = roots.compactMap { pages.row(s.id, $0) }.filter { !$0.rest.items.isEmpty }.prefix(8).flatMap { $0.rest.items.prefix(20) }
            .compactMap { i in i.tmdb.map { (kind: i.show ? ExternalBook.Kind.tv : .movie, id: $0) } }.filter { seen.insert(ExternalBook.key($0.kind, $0.id)).inserted }
        Task { _ = await store.learn(want) }
        return roots
    }

    private func open(_ server: [String: Any], into id: String, as account: String) async -> [ExternalRoot]? {
        let r = await ask("POST", "/v1/pool/open", ["server": server])
        guard !Task.isCancelled, r.code == 200, let all = (try? JSONDecoder().decode(Opened.self, from: r.data))?.libraries else {
            if r.code != 0 { Perf.log("pool: open \(r.code)") }
            return nil
        }
        let now = now, l = all.compactMap { x -> (root: ExternalRoot, list: ExternalPoolList?, at: Double)? in
            let root = ExternalRoot(id: x.id, name: x.name ?? "", type: ["movies", "tvshows"].contains(x.type) ? x.type : "mixed")
            guard Self.shares(root) else { return nil }
            return (root, x.list.flatMap(ExternalPoolList.init(text:)), x.at.map { min(now, $0 > 1e11 ? $0 / 1000 : $0) } ?? now)
        }
        guard l.contains(where: { $0.list?.items.isEmpty == false }) else { return nil }
        await pages.open(id, as: account)
        guard !Task.isCancelled else { return nil }
        pages.fill(id, l)
        return l.map(\.root)
    }

    /// 换了设备，这台是从保管处恢复的（ExternalCloud.enter）：存着的是空的，拉一次。登录好一台拉一台，慢的不耽误别的
    func fill(_ id: String) {
        guard filling[id] == nil else { return }
        let mine = epoch
        filling[id] = Task {
            if cloud.pools, let s = store.server(id), fits(s), let user = s.userId { _ = await open(["id": id], into: id, as: user) }
            if mine == epoch { filling[id] = nil }
        }
    }

    // MARK: 交

    /// 从服务器自己取到了一页（ExternalPages.take）：等静下来再交
    func note(_ id: String) {
        guard cloud.pools else { return }
        waiting.insert(id)
        wind()
    }

    /// 保管处记下这一台了（ExternalCloud.hand）：等着的接着交
    func handed(_ id: String) { if waiting.contains(id) { wind() } }

    /// 刚同意：今天已经取到的那些也算
    func agreed() {
        for s in store.servers where s.kind.isMediaServer { note(s.id) }
    }

    private func wind() {
        timer?.cancel()
        timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(calm * 1e9))
            guard !Task.isCancelled else { return }
            timer = nil
            await run()
        }
    }

    /// 退到后台（ExternalCloud.flush）：攒着的马上交，这时候不再去问服务器
    func flush() async {
        pages.flush()
        guard cloud.pools, running != nil || !waiting.isEmpty else { return }
        timer?.cancel()
        timer = nil
        await run(quick: true)
    }

    /// 一次只跑一轮
    private func run(quick: Bool = false) async {
        while let running { await running.value }
        guard !waiting.isEmpty else { return }
        let ids = waiting.sorted(), mine = epoch
        waiting = []
        let job = Task {
            for id in ids where !Task.isCancelled { await hand(id, quick) }
            if mine == epoch { running = nil }
        }
        running = job
        await job.value
    }

    private func hand(_ id: String, _ quick: Bool) async {
        guard let s = store.server(id), s.kind.isMediaServer, cloud.pools else { return }
        // 刚加的，保管处还没记下：等它（handed）
        guard cloud.holds(id) else { waiting.insert(id); return }
        guard fits(s) else { return }
        let mine = epoch
        await pages.open(id)
        guard mine == epoch else { return }
        let roots = (pages.libraries(s) ?? []).filter(Self.shares), all = roots.compactMap { due(id, $0) }.filter { sent[id]?[$0.root.id] != $0.mark }
        let sweeps = !quick && now - (rest.swept[id] ?? 0) > 7 * 86_400
        guard !all.isEmpty || sweeps && !roots.isEmpty, let there = await look(id), mine == epoch else { return }
        let wanted = all.filter { needs($0, there[$0.root.id]) }.map(\.root), ids = Set(wanted.map(\.id))
        for x in all where !ids.contains(x.root.id) { sent[id, default: [:]][x.root.id] = x.mark }
        for some in ExternalStore.chunks(wanted, 10) {
            var ready: [Due] = []
            for r in some {
                guard await identify(id, r, quick), mine == epoch else { continue }
                if let x = due(id, r) { ready.append(x) }
            }
            for l in Self.batches(ready) { guard mine == epoch, await put(id, l), mine == epoch else { return } }
        }
        if sweeps, mine == epoch { sweep(s, roots.filter { there[$0.id] == nil && pages.row(id, $0)?.own.isEmpty != false }) }
    }

    /// 只交今天从服务器取到的：旧的样子不去换掉别人刚交的
    private func due(_ id: String, _ r: ExternalRoot) -> Due? {
        guard let row = pages.row(id, r), now - row.seen < 86_400 else { return nil }
        let list = ExternalPoolList(row.own.filter { !$0.isClip }.map { .init($0, named: row.named[$0.key]) })
        return list.items.isEmpty ? nil : Due(root: r, list: list, end: row.next == nil && row.rest.items.isEmpty, keys: row.keys)
    }

    /// 服务器没写编号的先拿片名认一遍：云端能只记编号就不记片名。这会儿认不成的回 false，这个库下次再交
    private func identify(_ id: String, _ r: ExternalRoot, _ quick: Bool) async -> Bool {
        guard let row = pages.row(id, r) else { return false }
        let own = row.own.filter { ExternalShelf.known($0.tmdb) == nil && !$0.isClip && row.named[$0.key] == nil }, bare = store.unnamed(own)
        if !bare.isEmpty {
            guard !quick, let found = await store.recognise(bare) else { return false }
            pages.name(found, id, r)
        }
        // 翻到时认过的也跟着这一排存下来：册子只留最近的
        pages.name(Dictionary(own.compactMap { t in store.book.id(t.isMovie ? .movie : .tv, t.title, t.year).map { (t.key, $0) } }) { a, _ in a }, id, r)
        return true
    }

    /// 云端没有的、多出一大截的、头一截对不上的才交
    private func needs(_ x: Due, _ c: Held.One?) -> Bool {
        guard let c else { return true }
        let n = c.n ?? 0, mine = x.list.items.count, head = min(n, ExternalPoolList.head)
        if mine > n + ExternalPoolList.head { return true }
        if x.list.top == c.top { return false }
        guard mine < head, !x.end else { return true }
        // 手上只有一小截（一排二十部），云端的长：接上存着的那些比；存着的也不够长，隔了一天再交
        if x.keys.count >= head { return ExternalPoolList.top(Array(x.keys.prefix(head))) != c.top }
        let at = c.at ?? 0
        return now - (at > 1e11 ? at / 1000 : at) > 86_400
    }

    /// 一次最多 40 个库、200 KB
    private static func batches(_ l: [Due]) -> [[Due]] {
        var out: [[Due]] = [], size = 0
        for x in l {
            let n = x.list.text.utf8.count + 150
            if out.isEmpty || out[out.count - 1].count >= 40 || size + n > 190_000 { out.append([]); size = 0 }
            out[out.count - 1].append(x)
            size += n
        }
        return out
    }

    private func look(_ id: String) async -> [String: Held.One]? {
        if let h = held[id], now - h.at < 3_600 { return h.libraries }
        let r = await ask("GET", "/v1/pool/\(id)")
        if r.code == 404, r.why == "pool_empty" { held[id] = (now, [:]); return [:] }
        guard r.code == 200, let h = try? JSONDecoder().decode(Held.self, from: r.data) else { refused(r.code, r.why, id); return nil }
        held[id] = (now, h.libraries)
        return h.libraries
    }

    private func put(_ id: String, _ l: [Due]) async -> Bool {
        // 库叫什么不交：拉的人从自己那边知道
        let r = await ask("PUT", "/v1/pool/\(id)", ["libraries": l.map { ["id": $0.root.id, "end": $0.end, "list": $0.list.text] as [String: Any] }])
        guard r.code == 200, let h = try? JSONDecoder().decode(Held.self, from: r.data) else { refused(r.code, r.why, id); return false }
        held[id] = (now, h.libraries)
        for x in l { sent[id, default: [:]][x.root.id] = x.mark }
        return true
    }

    /// 没成的歇多久再去
    private func refused(_ code: Int, _ why: String?, _ id: String) {
        // 没网、换了人：下次翻到时再说
        guard code != 0 else { return }
        Perf.log("pool: \(code)")
        switch code {
        case 429: rest.until = (floor(now / 86_400) + 1) * 86_400 + Double.random(in: 0..<1_800)      // 后台照格林尼治的一天数
        case 403 where why == "pool_restricted": rest.servers[id] = now + 7 * 86_400
        case 400, 413, 422: rest.servers[id] = now + 86_400
        default: rest.until = now + 6 * 3_600
        }
        save()
    }

    /// 云端没有、这个人也没翻到过的库：各取头一页，两个两个来。除了这一回，不为云端多问服务器一句
    private func sweep(_ s: ExternalServer, _ roots: [ExternalRoot]) {
        guard sweeping == nil, !roots.isEmpty else { return }
        rest.swept[s.id] = now
        save()
        let mine = epoch
        sweeping = Task {
            for two in ExternalStore.chunks(Array(roots.prefix(40)), 2) {
                async let a = first(two[0], s)
                async let b = two.count > 1 ? first(two[1], s) : true
                let ok = await (a, b)
                guard mine == epoch, ok.0 || ok.1 else { break }          // 两个都没取成：服务器这会儿不行
                try? await Task.sleep(nanoseconds: UInt64(pause * 1e9))
                guard !Task.isCancelled, mine == epoch else { break }
            }
            if mine == epoch { sweeping = nil }
        }
    }

    private func first(_ r: ExternalRoot, _ s: ExternalServer) async -> Bool {
        guard let p = try? await store.media(s, { try await $0.page(in: r, sort: .added, at: 0, limit: EmbyClient.pageSize) }) else { return false }
        pages.take(p, at: 0, s.id, r)
        return true
    }

    // MARK: 停、存

    /// 关掉了、换了人：攒着的不要了
    func stop() {
        epoch += 1
        for t in [timer, running, sweeping] { t?.cancel() }
        for t in filling.values { t.cancel() }
        (timer, running, sweeping, filling) = (nil, nil, nil, [:])
        (waiting, held, sent, owner, rest) = ([], [:], [:], nil, Rest())
    }

    /// 移除了这一台
    func forget(_ id: String) {
        waiting.remove(id)
        (held[id], sent[id]) = (nil, nil)
    }

    private static func key(_ user: String) -> String { "cuven.external.pool.\(user)" }

    private func load() {
        guard let user = cloud.user, owner != user else { return }
        owner = user
        rest = UserDefaults.standard.data(forKey: Self.key(user)).flatMap { try? JSONDecoder().decode(Rest.self, from: $0) } ?? Rest()
    }

    private func save() {
        guard let owner, let d = try? JSONEncoder().encode(rest) else { return }
        UserDefaults.standard.set(d, forKey: Self.key(owner))
    }
}

private extension ExternalStore {
    /// 还没拿片名去认过的（没有年份的认不准，不认）
    func unnamed(_ l: [ExternalTitle]) -> [ExternalTitle] {
        let now = Date().timeIntervalSince1970
        return l.filter { t in t.year != nil && book.wantsName(t.isMovie ? .movie : .tv, t.title, t.year, now: now) }
    }

    /// 拿片名和年份去认是哪一部（一次 80 部）：条目编号 → TMDB 编号。没问成是 nil
    func recognise(_ l: [ExternalTitle]) async -> [String: Int]? {
        let lang = ContentLanguage.current, uid = user
        var out: [String: Int] = [:]
        for some in Self.chunks(l, 80) {
            let asked = Dictionary(grouping: some) { ExternalBook.query($0.isMovie ? .movie : .tv, $0.title, $0.year) }
            guard let got = try? await APIClient.shared.metaBatch(Array(asked.keys), lang: lang), uid == user, !Task.isCancelled else { return nil }
            for (q, same) in asked {
                guard let answer = got[q] else { continue }              // 这次没问成
                for t in same {
                    let k: ExternalBook.Kind = t.isMovie ? .movie : .tv, hit = answer.flatMap { m in (m.type == "tv") == (k == .tv) && (m.id ?? 0) > 0 ? m : nil }
                    book.name(k, t.title, t.year, is: hit?.id, now: Date().timeIntervalSince1970)
                    out[t.key] = hit?.id
                }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return out
    }
}
