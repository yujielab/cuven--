import Foundation
import Observation
import UserNotifications

// MARK: - 追剧：下一集到了说一声（「新片和新剧集通知」那个开关）
//
// NewTitles 只说全新的影片、全新的一季；正追着的剧多了一集，以前哪里都不说。
// · 追着的：最近 90 天看过、看到头了的剧。说的只有接着看的那一集（或者下一季的第 1 集），一次来了几集也只说头一集
// · 不另外去问：片库的，剧集表里集数多了才去取那一季的分集；用户自己服务器上的，看观看状态那一轮带回来的「下一集」（ExternalStore+Follow）
// · 头一次只记下，不说；一集在一台设备上只说一次；两周以前的、已经看到后面去了的、从「继续观看」拿掉的都不说
// · 说不说都把它排进「继续观看」，到的这一天排在最前（AppModel.continueWatching）

/// 记在这台设备上的。纯逻辑（tests/ios/follow.mjs）
struct EpisodeBook: Codable, Equatable {
    struct Step: Codable, Equatable { var from: Int, at: Double }

    /// 片库里每一季有几集（目录 → 集数）。nil：还没记过
    var counts: [String: Int]?
    /// 最近两周里多出来的：原来有几集、什么时候多的
    var steps: [String: [Step]] = [:]
    /// 说过的（哪一季 + 第几集 → 什么时候）
    var told: [String: Double] = [:]
    /// 刚到的（那一集的路径 → 什么时候知道的）
    var today: [String: Double] = [:]
    /// 在后台问过的（哪台服务器 → 什么时候）
    var asked: [String: Double] = [:]

    static let window: Double = 14 * 86_400
    static let following: Double = 90 * 86_400
    static let day: Double = 86_400
    /// 上一集还在放的时候到的也算：入库时间记的是传上来的那一刻，看完的时间记的是停下的那一刻
    static let slack: Double = 6 * 3_600

    /// 正追着、看到头了的：e 是这部剧最近看的那一集
    static func isCaughtUp(_ e: WatchEntry, now: Double) -> Bool {
        e.seriesPath != nil && e.hidden != true && e.fraction >= WatchEntry.seen && now - e.updated.timeIntervalSince1970 < following
    }

    /// 收下一份剧集表。只增不减：一时少列了一截、过后又回来的，不当成新的
    mutating func note(_ list: [(path: String, count: Int, added: Double?)], now: Double) {
        let had = counts
        var all = had ?? [:]
        for s in list {
            let old = had?[s.path] ?? 0
            guard s.count > old else { continue }
            all[s.path] = s.count
            if had != nil { steps[s.path, default: []].append(Step(from: old, at: min(now, s.added ?? now))) }
        }
        counts = all
        steps = steps.mapValues { $0.filter { now - $0.at < Self.window } }.filter { !$0.value.isEmpty }
    }

    /// 文件夹、WebDAV 的清单重收以后，原来就有的几集换了季（ExternalShift.flow）：算在新的那一季里早就有的
    mutating func refile(_ flow: [String: Int]) {
        guard var all = counts else { return }
        for (path, n) in flow { let c = (all[path] ?? 0) + n; all[path] = c > 0 ? c : nil }
        counts = all
    }

    /// 这一季里排在第 index 的那一集，是不是看完 e 以后才到的。
    /// skips：和看完的那一集之间缺着几集。一起传的几集后面的常常先到，说早了、排早了就把前面那集跳过去：等一阵再算
    func isNew(_ season: String, index: Int, after e: WatchEntry, skips: Bool = false, now: Double) -> Bool {
        steps[season]?.last { $0.from <= index }.map { $0.at > e.updated.timeIntervalSince1970 - Self.slack && (!skips || now - $0.at > Self.slack) } ?? false
    }

    /// 第 n 集后面的那一集，和它在这一季里排第几。没写集号的（按日期播的）认不出先后，不算
    static func next(after n: Int, in files: [EpisodeFile]) -> (index: Int, file: EpisodeFile)? {
        var seen = Set<Int>()
        let l = files.filter { f in f.label == nil && f.ep.map { seen.insert($0).inserted } == true }.sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }
        return l.firstIndex { ($0.ep ?? 0) > n }.map { ($0, l[$0]) }
    }

    /// 没说过的记下、回 true。同一集有几个叫法（剧的编号、在哪台服务器的哪一季），有一个说过就算说过
    mutating func tell(_ keys: [String], now: Double) -> Bool {
        let new = !keys.contains { told[$0] != nil }
        for k in keys where told[k] == nil { told[k] = now }
        if told.count > 800 { told = Dictionary(uniqueKeysWithValues: told.sorted { $0.value > $1.value }.prefix(600).map { ($0.key, $0.value) }) }
        return new
    }

    mutating func arrive(_ path: String, now: Double) {
        today = today.filter { now - $0.value < Self.day }
        if today[path] == nil { today[path] = now }
    }

    /// 今天刚到、还没开始看
    static func isFresh(_ e: WatchEntry, _ today: [String: Double], now: Double) -> Bool { e.position <= 30 && today[e.path].map { now - $0 < day } == true }

    /// 今天刚到、还没开始看的排最前（后到的在前），别的先后不变
    static func lead(_ l: [WatchEntry], _ today: [String: Double], now: Double) -> [WatchEntry] {
        guard !today.isEmpty else { return l }
        func isNew(_ e: WatchEntry) -> Bool { isFresh(e, today, now: now) }
        return l.filter(isNew).sorted { today[$0.path] ?? 0 > today[$1.path] ?? 0 } + l.filter { !isNew($0) }
    }

    /// 按年份、按月份放的，不写「第 2023 季」
    static func text(_ title: String, season: Int, episode: Int) -> String {
        if let when = Series.yearText(season) { return L("《\(title)》\(when)第 \(episode) 集可以看了") }
        return L("《\(title)》第 \(season) 季第 \(episode) 集可以看了")
    }
}

@MainActor
@Observable
final class NewEpisodes {
    static let shared = NewEpisodes()

    /// 刚到的一集
    struct News {
        /// 哪一季第几集：跨服务器认得的那个叫法（知道的话），和它在这里的路径
        var keys: [String]
        /// 点了打开哪一季
        var season: String
        var title: String
        var number: Int
        var episode: Int
        /// 排进「继续观看」的那一条
        var path: String?
        /// 别处会说、说过的（新的一季由「新片上架」说）
        var quiet = false
    }

    /// 只有这一样画在界面上
    private(set) var today: [String: Double] = [:]
    @ObservationIgnored private var book = EpisodeBook()
    @ObservationIgnored private var busy = false
    /// 放在 Application Support：清掉缓存不会把说过的再说一遍
    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("new-episodes.json")

    init() {
        guard !DemoData.enabled, let d = try? Data(contentsOf: Self.file), let b = try? JSONDecoder().decode(EpisodeBook.self, from: d) else { return }
        book = b
        today = b.today
    }

    /// 马上写进去，和 NewTitles 一样。记不下来的回 false：不发，免得下次又说一遍
    private func change(_ body: (inout EpisodeBook) -> Void) -> Bool {
        var b = book
        body(&b)
        guard b != book else { return true }
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(b), (try? d.write(to: Self.file, options: .atomic)) != nil else { return false }
        book = b
        if today != b.today { today = b.today }
        return true
    }

    func refile(_ flow: [String: Int]) { if !flow.isEmpty { _ = change { $0.refile(flow) } } }

    nonisolated static func key(_ show: String, _ season: Int, _ episode: Int) -> String { "\(show)|\(season)|\(episode)" }
    /// 上次在后台问这台服务器是什么时候
    func asked(_ server: String) -> Double { book.asked[server] ?? 0 }
    func ask(_ server: String) -> Bool { change { $0.asked[server] = Date().timeIntervalSince1970 } }
    func lead(_ l: [WatchEntry]) -> [WatchEntry] { EpisodeBook.lead(l, today, now: Date().timeIntervalSince1970) }
    /// 「继续观看」那张卡上写不写「新一集」
    func isFresh(_ e: WatchEntry) -> Bool { EpisodeBook.isFresh(e, today, now: Date().timeIntervalSince1970) }
    /// 服务器上新的一季的第 1 集已经说过：片库随后也有了，不再说一遍
    func opened(_ id: Int, season: Int) -> Bool { book.told[Self.key("t\(id)", season, 1)] != nil }

    // MARK: 片库

    /// 片库的剧集表刚取到（AppModel.refreshSeries、后台刷新）。WebDAV 上的分集就在清单里，一起看
    func library(_ own: [Series], _ model: AppModel?) async {
        let store = ExternalStore.shared
        // 头一次还没读完的先不记：剩下的那些读到了，不能当成刚更新的
        let files = model?.series.filter { s in s.isExternal && !s.isWhole && ExternalPath.server(of: s.path).flatMap { store.server($0) }.map { !$0.kind.isMediaServer && !store.partly.contains($0.id) } == true } ?? []
        let list = own + files
        // 取空了的多半是没取成，不当成记过一遍
        guard !DemoData.enabled, !busy, !own.isEmpty else { return }
        busy = true
        defer { busy = false }
        let now = Date().timeIntervalSince1970
        // 刚加进来的那一台：上面的都算早就有的，和头一次一样只记下
        let met = Set((book.counts ?? [:]).keys.compactMap { ExternalPath.server(of: $0) })
        let seen = list.map { s in
            let isFirst = ExternalPath.server(of: s.path).map { !met.contains($0) } ?? false
            return (path: s.path, count: s.episodes ?? 0, added: isFirst ? 0 : Relative.date(s.added)?.timeIntervalSince1970)
        }
        _ = change { $0.note(seen, now: now) }
        guard !book.steps.isEmpty else { return }

        // 每部剧最近看的那一集：几处都有的放在一起比
        let play = model?.playback ?? PlaybackStore()
        var shows: [String: [Series]] = [:], names: [String: String] = [:], last: [String: WatchEntry] = [:]
        for s in list {
            let k = AppModel.showKey(s, meta: model?.seriesMetas[s.path])
            shows[k, default: []].append(s)
            names[s.path] = k
        }
        for e in play.entries.values {
            guard let sp = e.seriesPath, let k = names[sp] ?? model?.season(path: sp).flatMap({ model?.showKey($0) }) else { continue }
            if let have = last[k], have.updated >= e.updated { continue }
            last[k] = e
        }
        var news: [News] = []
        for (k, e) in last.sorted(by: { $0.value.updated > $1.value.updated }) where EpisodeBook.isCaughtUp(e, now: now) {
            guard let sp = e.seriesPath, let n = e.episode, let all = shows[k], let here = all.first(where: { $0.path == sp }),
                  let (s, f) = await next(after: e, n, here, all) else { continue }
            // 取分集的这一会儿里又看了别的、换了账户，或者这一集早就看过
            guard play.entries[e.path] == e, play.lastEpisode(of: sp) == e, (play.entry(f.path)?.fraction ?? 0) < WatchEntry.seen, let ep = f.ep else { continue }
            let number = max(1, s.seasonSlot)
            if model != nil { queue(f, in: s, after: e, play) }
            news.append(News(keys: [Self.key(k, number, ep), Self.key(s.path, number, ep)], season: s.path,
                             title: model?.displayTitle(path: f.path, seriesPath: s.path, fallback: e.title) ?? s.displayTitle(nil),
                             number: number, episode: ep, quiet: !s.isExternal && number != max(1, here.seasonSlot)))
        }
        tell(news)
    }

    /// 接着看的那一集，刚到的才算：先看这一季（同一季有两份的都看），再看下一季的头一集。集数没多的不去问
    private func next(after e: WatchEntry, _ n: Int, _ here: Series, _ all: [Series]) async -> (Series, EpisodeFile)? {
        let slot = max(1, here.seasonSlot), same = [here] + all.filter { $0.path != here.path && max(1, $0.seasonSlot) == slot }, now = Date().timeIntervalSince1970
        // 特别篇没有先后
        guard slot != .max else { return nil }
        func files(_ s: Series) async -> [EpisodeFile] { book.steps[s.path] == nil ? [] : (try? await APIClient.shared.episodes(seriesPath: s.path)) ?? [] }
        for s in same {
            // 看完的那个文件里有两集的，接着的是后面那一集的后面
            let l = await files(s), end = l.first { $0.path == e.path }?.last ?? n
            if let r = EpisodeBook.next(after: end, in: l), book.isNew(s.path, index: r.index, after: e, skips: (r.file.ep ?? 0) > end + 1, now: now) { return (s, r.file) }
        }
        guard slot < 1_000, let after = all.map({ max(1, $0.seasonSlot) }).filter({ $0 > slot && $0 < 1_000 }).min() else { return nil }
        for s in all where max(1, s.seasonSlot) == after {
            if let r = EpisodeBook.next(after: 0, in: await files(s)), book.isNew(s.path, index: r.index, after: e, skips: (r.file.ep ?? 0) > 1, now: now) { return (s, r.file) }
        }
        return nil
    }

    /// 排进「继续观看」：时间接在看完的那一集后面（别的设备上看得更新的盖得过它），今天排最前另外记着
    private func queue(_ f: EpisodeFile, in s: Series, after e: WatchEntry, _ play: PlaybackStore) {
        guard change({ $0.arrive(f.path, now: Date().timeIntervalSince1970) }) else { return }
        let old = play.entry(f.path)
        play.absorb([WatchEntry(path: f.path, name: f.name, title: e.title, subtitle: f.text, artwork: e.artwork, position: old?.position ?? 0, duration: old?.duration ?? 0,
                                updated: e.updated.addingTimeInterval(0.001), seriesPath: s.path, episode: f.ep, queued: true)], dropping: [])
    }

    // MARK: 用户自己的服务器

    /// 观看状态那一轮里刚排上来的下一集（已经在「继续观看」里了）：今天排最前
    func arrived(_ paths: [String]) {
        let now = Date().timeIntervalSince1970
        _ = change { b in for p in paths { b.arrive(p, now: now) } }
        // 进度早就并进去了，小组件可能已经照原来的先后写过一遍
        if !paths.isEmpty { WidgetExport.shared.schedule() }
    }

    /// 先记后发。开关关着也照记：打开以后只说打开以后来的
    func tell(_ news: [News]) {
        let now = Date().timeIntervalSince1970
        var new: [News] = []
        // 「新片上架」会说的不记成说过：两边都让，就没人说了
        guard change({ b in for n in news where !n.quiet && b.tell(n.keys, now: now) { new.append(n) } }), NewTitles.wanted, !new.isEmpty else { return }
        guard new.count <= 3 else {
            return post(L("《\(new[0].title)》、《\(new[1].title)》、《\(new[2].title)》等剧集更新了"), DeepLink.url(.home))
        }
        for n in new { post(EpisodeBook.text(n.title, season: n.number, episode: n.episode), DeepLink.series(path: n.season)) }
    }

    private func post(_ body: String, _ link: URL) {
        let c = UNMutableNotificationContent()
        c.title = L("剧集更新")
        c.body = body
        c.sound = .default
        c.threadIdentifier = "new-episodes"
        c.userInfo = [DeepLink.noticeKey: link.absoluteString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "new-episodes-\(UUID().uuidString.prefix(6))", content: c, trigger: nil))
    }
}
