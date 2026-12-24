import Foundation

/// 没有网时，下载好的影片还差的那几样：片名、简介、分集、海报、字标、片头片尾、字幕。
///
/// 影片自己在 Precache 的目录里，这些却在各处的缓存里：图片满了会丢，「清除缓存」会清掉，全量资料、分集的简介干脆只在内存里。
/// 下载开始、下完时另存一份在旁边，删掉下载时跟着删；取用的地方先看平常的那几处，没有的才来这里拿。
/// 手上有的直接抄；缺的有网时补问一次，图一张张来，按流量计费的网络上一次打开 App 最多几百 KB，低数据模式不下

/// 一部电影，或者下载了几集的一季
struct OfflineCard: Codable, Equatable, Sendable {
    /// 系统不会清的地方，不进 iCloud 备份
    static let root: URL = {
        var d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? d.setResourceValues(v)
        return d
    }()

    /// 电影是下载的编号，一季是「s」加上路径的编号
    var key: String
    /// 用户自己服务器上的：是哪个 Cuven 账户加的那台
    var owner: String?
    var film: Video?
    var season: Series?
    var meta: Meta?
    /// 电影的全量资料（演员、字标、片长）
    var full: Meta?
    var apple: AtvArt?
    /// 下载了的那几集
    var episodes: [Int: SeasonEpisode] = [:]
    /// 用户自己服务器上的：清单里的那一条，和按编号问来的资料（ExternalStore.refill）
    var title: ExternalTitle?
    var fact: Meta?
    /// 用得着的图，要紧的在前（OfflineArt）
    var art: [String] = []

    var path: String? { season?.path ?? film?.path }
}

/// 该留着哪些：整部下载的，一部电影一份、一季一份。只记会让它变的几样，进度不算
struct OfflineWant: Equatable, Sendable {
    var path: String
    var name = ""
    var size: Int64 = 0
    var isSeason = false
    var episodes: Set<Int> = []
    /// 下齐了的那几份（路径）
    var whole: Set<String> = []

    static func all(_ items: [Precache.Item]) -> [String: OfflineWant] {
        var out: [String: OfflineWant] = [:]
        for it in items where it.isFull {
            let key = it.series.map { "s" + PrecacheFiles.id(for: $0) } ?? it.id
            // 片库里换了一份的，页上列的是现在的那一份
            var w = out[key] ?? OfflineWant(path: it.series ?? it.now ?? it.path, name: it.series == nil ? it.name : "", size: it.series == nil ? it.size : 0, isSeason: it.series != nil)
            if let n = it.episode { w.episodes.insert(n) }
            if it.isWhole { w.whole.insert(it.path) }
            out[key] = w
        }
        return out
    }
}

@MainActor
final class OfflineKit {
    static let shared = OfflineKit()

    private(set) var cards: [String: OfflineCard] = [:]
    private weak var model: AppModel?
    private var seen: [String: OfflineWant] = [:]
    private var job: Task<Void, Never>?
    /// 名单又变了，做完手上这一件重来
    private(set) var again = false
    /// 这次打开 App 问过的（问不到的不反复问）、没取到的图
    private var asked = Set<String>(), missed = Set<String>()
    /// 按流量计费时下了多少
    private var spent = 0

    /// 按流量计费的网络上，一次打开 App 最多下这么多图
    static let allowance = 400 << 10

    private static let dir: URL = {
        let d = OfflineCard.root.appendingPathComponent("cards", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    /// 写、删排成一队：先删后写的不会反过来
    private static let queue = DispatchQueue(label: "us.cuven.offline", qos: .utility)

    private init() {
        // 没下载过的不去翻目录
        guard !DemoData.enabled, Precache.shared.items.values.contains(where: \.isFull) else { return }
        for f in (try? FileManager.default.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? [] {
            if let d = try? Data(contentsOf: f), let c = try? JSONDecoder().decode(OfflineCard.self, from: d) { cards[c.key] = c }
        }
    }

    // MARK: 什么时候看一眼

    /// App 起来了：等片库读回来再对一遍（以前下载的、上次没补齐的）
    func attach(_ m: AppModel) {
        guard !DemoData.enabled else { return }
        model = m
        seen = OfflineWant.all(Array(Precache.shared.items.values))
        if !seen.isEmpty || !cards.isEmpty { return start(after: 8) }
        // 一部下载都没有了：上次删完马上被关掉的，剩下的在这里收拾
        Self.queue.async {
            for f in (try? FileManager.default.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) }
            OfflineArt.sweep(keeping: [])
        }
    }

    /// 下载的名单变了（Precache.save）。边下边叫的，没有增减、没有新下完的就不管
    func changed() {
        guard model != nil else { return }
        let now = OfflineWant.all(Array(Precache.shared.items.values))
        guard now != seen else { return }
        seen = now
        start(after: 2)
    }

    private func start(after s: Double) {
        guard job == nil else { again = true; return }
        job = Task { [weak self] in
            try? await Task.sleep(for: .seconds(s))
            guard let self else { return }
            repeat {
                self.again = false
                await self.run()
            } while self.again
            self.job = nil
        }
    }

    private func run() async {
        let gone = cards.keys.filter { seen[$0] == nil }
        for k in gone {
            cards[k] = nil
            Self.queue.async { try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(k + ".json")) }
        }
        if !gone.isEmpty {
            let keep = cards.values.flatMap(\.art)
            Self.queue.async { OfflineArt.sweep(keeping: keep) }
        }
        guard Self.online else { return }
        for (k, w) in seen.sorted(by: { $0.key < $1.key }) {
            if w.isSeason { await season(k, w) } else { await film(k, w) }
            guard Self.online else { return }
        }
        // 片头、字幕放最后：一部的字幕可能要好几分钟，刚按下载的那一部不能等它
        for (k, w) in seen.sorted(by: { $0.key < $1.key }) {
            for p in w.whole.sorted() {
                if ExternalPath.isExternal(p) { await ExternalStore.shared.keepMarks(p) } else if let id = Precache.shared.item(path: p)?.id { await OfflineSubs.keep(id, of: k) }
                guard Self.online, !again else { return }
            }
        }
    }

    private static var online: Bool { NetworkAuto.shared.currentPath?.online != false }

    /// 问的这一会儿里可能删掉了
    private func put(_ c: OfflineCard) {
        guard seen[c.key] != nil, cards[c.key] != c else { return }
        cards[c.key] = c
        Self.queue.async {
            guard let d = try? JSONEncoder().encode(c) else { return }
            try? d.write(to: Self.dir.appendingPathComponent(c.key + ".json"), options: .atomic)
        }
    }

    // MARK: 抄一份

    private func film(_ k: String, _ w: OfflineWant) async {
        guard let model else { return }
        var c = cards[k] ?? OfflineCard(key: k)
        // 片库里已经没有它了的：资料还认得（按文件名记的）也留
        let v = model.video(path: w.path) ?? c.film ?? Video(name: w.name, path: w.path, size: w.size)
        guard let m = model.meta(v) ?? c.meta else { return }
        c.film = v
        c.meta = Self.slim(m)
        c.apple = model.appleArt(v) ?? c.apple
        note(&c, v.path)
        put(c)
        if c.full == nil || c.full?.id != m.id || c.full?.lang != ContentLanguage.current, asked.insert("full\(k)").inserted,
           let f = await model.fullMeta(for: v), f != model.meta(v) { c.full = Self.slim(f) }
        let card = model.posterArt(v, width: 170)
        c.art = Self.list([card.url, card.logo, TMDBImage.url(model.backgroundArtString(v), "w1280"),
                           TMDBImage.url(model.logoArtString(v) ?? c.full?.logo, "w500"),
                           TMDBImage.url(m.poster ?? m.posterClean, "w500"), TMDBImage.url(model.tallArtString(v), "w1280")])
        put(c)
        await draw(c)
    }

    private func season(_ k: String, _ w: OfflineWant) async {
        guard let model else { return }
        var c = cards[k] ?? OfflineCard(key: k)
        let found = model.season(path: w.path)
        guard let s = found?.path == w.path ? found : c.season else { return }
        c.season = s
        await model.ensureSeriesMeta(s)
        c.meta = model.seriesMetas[s.path].map(Self.slim) ?? c.meta
        note(&c, s.path)
        c.episodes = c.episodes.filter { w.episodes.contains($0.key) }
        put(c)
        let lacking = w.episodes.subtracting(c.episodes.keys).sorted()
        if !lacking.isEmpty, asked.insert("\(k)\(lacking)").inserted {
            let got = await model.episodeInfo(s.path, tmdb: s.tmdbId)
            for n in lacking { c.episodes[n] = got[n] }
        }
        let card = model.seriesPosterArt(s, width: 170), m = c.meta
        c.art = Self.list([card.url, card.logo, TMDBImage.url(m?.backdrop ?? m?.poster, "w1280"), TMDBImage.url(m?.logo, "w500"),
                           TMDBImage.url(m?.poster ?? m?.posterClean, "w500")]
                          + c.episodes.sorted { $0.key < $1.key }.map { TMDBImage.url($0.value.still, "w780") })
        put(c)
        await draw(c)
    }

    private func note(_ c: inout OfflineCard, _ path: String) {
        guard ExternalPath.isExternal(path), let e = ExternalStore.shared.entry(of: path) else { return }
        (c.owner, c.title, c.fact) = (ExternalStore.owner, e.title, e.fact.map(Self.slim) ?? c.fact)
    }

    /// 剧照不留：没存图的，没有网时是一排灰格子
    private static func slim(_ m: Meta) -> Meta {
        var m = m
        m.stills = nil
        m.cast = m.cast.map { Array($0.prefix(12)) }
        return m
    }

    /// 同一张图只要一份
    static func list(_ all: [URL?]) -> [String] {
        var seen = Set<String>()
        return all.compactMap { $0 }.filter { ($0.scheme == "https" || $0.scheme == "http") && seen.insert(OfflineArt.family($0)).inserted }.map(\.absoluteString)
    }

    /// 图一张张来：看过的图片缓存里就有，直接抄过来
    private func draw(_ c: OfflineCard) async {
        var deaf = false
        for s in c.art {
            guard seen[c.key] != nil else { return }
            guard let u = URL(string: s), !missed.contains(s), !OfflineArt.has(u) else { continue }
            var d = ImagePipeline.shared.saved(u)
            if d == nil {
                let mine = ExternalImageTrust.http(for: u) != nil
                guard let p = NetworkAuto.shared.currentPath, p.online, !p.constrained, !p.metered || spent < Self.allowance, !(mine && deaf) else { continue }
                d = await ImagePipeline.shared.data(u)
                if p.metered { spent += d?.count ?? 0 }
                // 用户自己的服务器没有回应：别的也不等了，下次再来
                if d == nil { if mine { deaf = true } else { missed.insert(s) } }
            }
            if let d, seen[c.key] != nil { OfflineArt.keep(d, for: u) }
        }
    }

    // MARK: 取用

    /// 片库自己的那几部：存着的片库没了（清过缓存）、又没有网时垫上（AppModel）。用户自己服务器上的走 ExternalStore.refill
    var films: [Video] { cards.values.compactMap(\.film).filter { !$0.isExternal }.sorted { $0.addedKey > $1.addedKey } }

    /// 哪儿都没有它的资料了的（服务器上删掉了、清过缓存）：照存着的
    func meta(_ path: String) -> Meta? { cards.values.first { $0.film?.path == path }?.meta }

    /// 剧集目录 → 资料。换过账户的，上一位的不拿出来
    var shows: [String: Meta] {
        cards.values.reduce(into: [:]) { out, c in
            guard let s = c.season, let m = c.meta, !s.isExternal || c.owner == ExternalStore.owner else { return }
            out[s.path] = m
        }
    }

    func full(_ path: String) -> Meta? { cards.values.first { $0.film?.path == path }?.full }

    func episodes(_ series: String) -> [Int: SeasonEpisode] { cards["s" + PrecacheFiles.id(for: series)]?.episodes ?? [:] }
}

// MARK: - 主页「已下载」那一排

/// 没有网时有哪几张卡：电影一部一张，下载了几集的一季一张，新下的在前。要整部下齐了的；「我的 › 已下载」那一页连没下完的也列（partial）
struct OfflinePick: Equatable, Sendable {
    /// 点开哪一页（电影的路径，或者哪一季）
    var path: String
    var key: String
    var isSeason: Bool
    var at: Double

    /// servers：现在的名单。已经移除了的、别的账户加的那几台上的不列（账户页里照样找得到、删得掉）
    static func all(_ items: [Precache.Item], servers: Set<String>, partial: Bool = false) -> [OfflinePick] {
        var out: [String: OfflinePick] = [:]
        for it in items where partial ? it.isFull : it.isWhole {
            if it.isExternal, ExternalPath.server(of: it.path).map(servers.contains) != true { continue }
            let key = it.series.map { "s" + PrecacheFiles.id(for: $0) } ?? it.id
            out[key] = OfflinePick(path: it.series ?? it.now ?? it.path, key: key, isSeason: it.series != nil, at: max(it.created, out[key]?.at ?? 0))
        }
        return out.values.sorted { ($0.at, $0.key) > ($1.at, $1.key) }
    }
}

extension AppModel {
    /// 换成主页的卡。片库里找不到的（清过缓存、已经不在片库）用下载时存着的那一份；同一部下载了两份的只出一张
    func entries(offline picks: [OfflinePick]) -> [HomeEntry] {
        var seen = Set<String>()
        return picks.compactMap { p in
            let kept = OfflineKit.shared.cards[p.key]
            if p.isSeason {
                let found = season(path: p.path)
                guard let s = found?.path == p.path ? found : kept?.season else { return nil }
                return seen.insert("\(showKey(s))|\(s.seasonSlot)").inserted ? .series(s) : nil
            }
            guard let v = video(path: p.path) ?? kept?.film else { return nil }
            return seen.insert(meta(v)?.id.map { "m\($0)" } ?? v.path).inserted ? .movie(v) : nil
        }
    }
}

/// 那一排什么时候出、什么时候收：跟着网络，可是人的手在页上、已经翻到下面去的时候先不动，不然正看着的东西忽然挪走
struct OfflineDoor: Equatable, Sendable {
    private(set) var open = false
    private let born: Double
    private var offline = false, busy = false, past = false
    private var ripe = 0.0

    /// t：主页是什么时候出来的
    init(at t: Double) { born = t }

    /// 断了稳一秒、回来了稳三秒才算：电梯里、换网络时来回跳，不跟着闪。打开 App 时就没有网的马上出（系统说一声要一小会儿）
    mutating func network(offline now: Bool, at t: Double) {
        guard now != offline else { return }
        ripe = now && t - born < 3 ? t : t + (now ? 1 : 3)
        offline = now
    }

    /// busy：手按着、还在滑；past：那一排的位置已经滑到屏幕上面去了
    mutating func page(busy b: Bool, past p: Bool) { (busy, past) = (b, p) }

    /// 该变就变。还差几秒才到时候的回几秒；不用等的、要等人停手的是 nil
    mutating func settle(at t: Double) -> Double? {
        guard open != offline else { return nil }
        if t < ripe { return ripe - t }
        if !busy, !past { open = offline }
        return nil
    }
}

// MARK: - 片库影片的字幕

/// 片库的影片下下来的只有画面和默认的声音，字幕是播放器放到哪儿要到哪儿：没有网时菜单里有，放出来是空的。
/// 整部下好以后，把会用的那一条也一段段存在旁边（本机代理先看本机的）。没有对白的几段是空的，不用存
enum OfflineSubs {
    /// 存哪一条：首选字幕对得上的 → 标了默认的 → 中文的 → 头一条。选了「关闭」的不存。
    /// 两种语言并成的那条（d-…）不存：没有网时菜单里不列它，选了「双语」的放的是平常的中文那条
    static func pick(_ master: String, want: TrackPrefs.Subtitle) -> String? {
        guard want != .off else { return nil }
        let all = master.split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=SUBTITLES") && !$0.contains("FORCED=YES") && !$0.contains("/d-") }
            .compactMap { l in PrecacheHLS.attr(l, "URI").map { (uri: $0, lang: PrecacheHLS.attr(l, "LANGUAGE") ?? "", name: PrecacheHLS.attr(l, "NAME") ?? "", main: l.contains("DEFAULT=YES")) } }
        let ranked = all.compactMap { s in want.rank(s.lang, name: s.name).map { (s.uri, $0) } }.min { $0.1 < $1.1 }?.0
        return ranked ?? all.first(where: \.main)?.uri ?? all.first { $0.lang.lowercased().hasPrefix("zh") }?.uri ?? all.first?.uri
    }

    /// 一次打开 App 最多补几部（一季算一部）：以前下载好的一堆，不一口气全要
    @MainActor private static var begun = Set<String>()

    /// 只在不按流量计费的网络上、没有在放片时存；断在半路的下次接着来。card：是哪部电影、哪一季的（OfflineCard.key）
    @MainActor static func keep(_ id: String, of card: String) async {
        guard !DemoData.enabled, begun.contains(card) || begun.count < 2, let master = try? String(contentsOf: PrecacheFiles.file(id, "master.m3u8"), encoding: .utf8),
              let rel = pick(master, want: TrackPrefs.subtitle), PrecacheFiles.safe(rel), rel.hasSuffix(".m3u8") else { return }
        let mark = PrecacheFiles.file(id, String(rel.dropLast(5)) + ".done")
        guard !FileManager.default.fileExists(atPath: mark.path), ready(id), let base = await Precache.shared.renewBase(id, like: nil),
              let list = await text(base.appendingPathComponent(rel))?.body, PrecacheCheck.playlist(list, master: false) else { return }
        begun.insert(card)
        let parts = PrecacheHLS.media(list, dir: PrecacheHLS.dir(of: rel)).segments.map(\.rel)
            .filter { PrecacheFiles.safe($0) && PrecacheFiles.size(PrecacheFiles.file(id, $0)) <= 0 }
        var pace = OfflinePace()
        for i in stride(from: 0, to: parts.count, by: 2) {
            guard ready(id) else { return }
            let t0 = Date()
            let good = await withTaskGroup(of: Bool.self) { g in
                for r in parts[i..<min(i + 2, parts.count)] { g.addTask { await save(id, r, base) } }
                return await g.reduce(true) { $0 && $1 }
            }
            guard good else { return }
            // 这部片的字幕没有索引，服务器要为每一段把影片重读一遍：不值得，不要了
            if pace.isSlow(after: Date().timeIntervalSince(t0)) { break }
        }
        guard Precache.shared.items[id]?.isWhole == true else { return }
        try? Data("1".utf8).write(to: mark, options: .atomic)
        Perf.log("offline: subtitles \(pace.gaveUp ? "skipped" : "kept") (\(parts.count) parts)")
    }

    @MainActor private static func ready(_ id: String) -> Bool {
        guard let p = NetworkAuto.shared.currentPath, p.online, !p.metered, !p.constrained else { return false }
        // 又按了下载、删了哪一部：先去做那个，回来接着存
        return Precache.shared.items[id]?.isWhole == true && !PlayerCoordinator.shared.isOpen && !OfflineKit.shared.again
    }

    private static func save(_ id: String, _ rel: String, _ base: URL) async -> Bool {
        // 服务器自己没读成时也回一份空的，只是说了别存（no-store）：下次再要
        guard let t = await text(base.appendingPathComponent(rel)) else { return false }
        guard t.body.contains("-->") else { return t.isFinal }
        let to = PrecacheFiles.file(id, rel)
        // 目录没了：这一部刚删掉
        guard FileManager.default.fileExists(atPath: PrecacheFiles.dir(id).path) else { return false }
        try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? Data(t.body.utf8).write(to: to, options: .atomic)) != nil
    }

    private static func text(_ url: URL) async -> (body: String, isFinal: Bool)? {
        var r = URLRequest(url: url)
        r.timeoutInterval = 20
        guard let (d, resp) = try? await URLSession.shared.data(for: r), let h = resp as? HTTPURLResponse, h.statusCode == 200 else { return nil }
        return (String(decoding: d, as: UTF8.self), h.value(forHTTPHeaderField: "Cache-Control")?.contains("no-store") != true)
    }
}

/// 一段字幕要等多久：头几段平均两秒以上的，是服务器在整段整段地读影片
struct OfflinePace {
    private var spent = 0.0, count = 0
    private(set) var gaveUp = false

    mutating func isSlow(after s: Double) -> Bool {
        spent += s
        count += 1
        if count >= 4, spent / Double(count) > 2 { gaveUp = true }
        return gaveUp
    }
}
