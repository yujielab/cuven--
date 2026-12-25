import Foundation
import Observation
import SwiftUI

// MARK: - 本地缓存（Caches/cuven/*.json）：下次打开先用上次的，网络回来再换新

enum DiskCache {
    static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("cuven", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// 写盘的队列（串行）：转 JSON 也挪到这里——几千部片的资料在主线程上转一遍要几十毫秒，启动时滑动会顿一下；
    /// 串行：同一个文件先存的先写，旧的那份不会晚到、盖掉新的
    private static let queue = DispatchQueue(label: "us.cuven.disk-cache", qos: .utility)

    static func save<T: Encodable>(_ value: T, _ name: String) {
        let url = dir.appendingPathComponent(name)
        queue.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    static func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func remove(_ name: String) {
        let url = dir.appendingPathComponent(name)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    static func clear() {
        // 排在还没写完的后面：清掉以后不会又被之前排着的那一笔写回来
        let d = dir
        queue.sync { _ = try? FileManager.default.removeItem(at: d) }
    }

    static func size() -> Int64 {
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return items.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

// MARK: - 播放进度（继续观看）

struct WatchEntry: Codable, Hashable, Identifiable {
    var path: String
    var name: String
    var title: String
    var subtitle: String?
    var artwork: String?
    var position: Double
    var duration: Double
    var updated: Date
    var seriesPath: String?
    var episode: Int?
    /// 外接服务器排好的下一集，还没开始放
    var queued: Bool?
    /// 从「继续观看」里拿掉了：位置留着，详情页还能接着放
    var hidden: Bool?
    /// 什么时候拿掉的（毫秒）：片库的影片跟到别的设备（CloudMerge.progress）
    var hiddenAt: Int64?
    var id: String { path }

    /// 看到这么多就算看过：写「已看」、接下一集、追剧都照它。0.95 是另一回事：到那儿才当放完，不再接着放
    static let seen = 0.9

    var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 }
    var remaining: Double { max(0, duration - position) }
}

@MainActor
@Observable
final class PlaybackStore {
    private(set) var entries: [String: WatchEntry] = [:]
    private let key = "cuven_progress_v1"
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// 云同步（CloudSync，R2 的 progress 集合）：看完 / 删掉的路径和那一刻（毫秒）。别的设备上那一份合进来时，不让它复活
    @ObservationIgnored private(set) var removed: [String: Int64] = [:]
    private let removedKey = "cuven_progress_removed_v1"

    init() {
        // 演示数据模式：进度只在内存里，不读也不写本地（截图里不能混进真实的观看记录）
        if DemoData.enabled { return }
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([WatchEntry].self, from: data) {
            entries = Dictionary(list.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        }
        if let d = UserDefaults.standard.data(forKey: removedKey), let r = try? JSONDecoder().decode([String: Int64].self, from: d) {
            removed = r
        }
    }

    /// 从哪儿接着放：看过 30 秒以上、没看到 95%
    func resumePosition(_ path: String) -> Double? {
        guard let e = entries[path], e.position > 30, e.fraction < 0.95 else { return nil }
        return e.position
    }

    func entry(_ path: String) -> WatchEntry? { entries[path] }

    /// 同一部电影的几份里，最近看到一半的是哪一份。after：只算那以后看的
    func lastHalf(among paths: [String], after: Date? = nil) -> String? {
        paths.compactMap { p in resumePosition(p) == nil ? nil : entries[p] }
            .filter { e in after.map { e.updated > $0 } ?? true }
            .max { $0.updated < $1.updated }?.path
    }

    func update(_ e: WatchEntry) {
        // 时长是无穷大的（直播流、还没读出时长）不记：JSON 写不了无穷大，一条写不了，整份进度都存不下来
        guard e.duration > 0, e.duration.isFinite, e.position.isFinite, e.position >= 0 else { return }
        // 剧集看到头的留着：详情页靠最近看的那一集知道接着该放第几集。电影看完就清掉
        if e.fraction >= 0.95, e.seriesPath == nil { finish(e.path); return }
        put(e)
        persist(upload: !ExternalPath.isExternal(e.path))
    }

    /// 剧集的一集看完了：这一集留一条看到头的，后面还有就把下一集排上（「继续观看」列的就是它）。
    /// 以前看完就整条删掉：看到片尾字幕关掉的，再回来整部剧都没了进度，详情页又是「播放第 1 集」
    func watched(_ e: WatchEntry, next: WatchEntry?) {
        guard e.duration > 0, e.duration.isFinite, e.position.isFinite else { return }
        put(e)
        if var n = next {
            // 下一集以前看过一截的，从那儿接着
            if let have = entries[n.path], have.fraction < 0.95 { n.position = have.position; n.duration = have.duration }
            n.updated = e.updated.addingTimeInterval(0.001)
            put(n)
        }
        persist(upload: !ExternalPath.isExternal(e.path))
    }

    private func put(_ e: WatchEntry) {
        entries[e.path] = e
        if removed[e.path] != nil { removed[e.path] = nil; saveRemoved() }     // 看完了又重新看：那一笔作废
    }

    func finish(_ path: String) {
        guard entries[path] != nil else { return }
        entries[path] = nil
        tomb([path])
        persist(upload: !ExternalPath.isExternal(path))
    }

    /// 手动标成已看、未看的（LibraryMark）：记上的、不要了的一次改完，别的设备跟着
    func settle(_ list: [WatchEntry], dropping paths: [String]) {
        let gone = paths.filter { entries[$0] != nil }
        guard !list.isEmpty || !gone.isEmpty else { return }
        var next = entries
        for p in gone { next[p] = nil }
        for e in list {
            next[e.path] = e
            removed[e.path] = nil
        }
        entries = next
        tomb(gone)
        saveRemoved()
        persist()
    }

    /// 从服务器拉回来的（ExternalStore+State）：不是用户刚在这里看的，不叫云同步。片长不知道的（排着的下一集）也收
    func absorb(_ list: [WatchEntry], dropping: [String]) {
        var next = entries
        for p in dropping { next[p] = nil }
        for e in list where e.duration.isFinite && e.duration >= 0 && e.position.isFinite && e.position >= 0 { next[e.path] = e }
        guard next != entries else { return }
        entries = next
        persist(upload: false)
    }

    /// 从「继续观看」里拿掉，位置留着：详情页还能接着放，再放又回来
    func hide(_ paths: [String]) {
        var next = entries, shared = false
        for p in paths {
            guard var e = next[p], e.hidden != true else { continue }
            e.hidden = true
            // 自己服务器上的由那台服务器带到别的设备。别的设备的钟快一点，也算是看过以后才拿掉的
            if !ExternalPath.isExternal(p) { e.hiddenAt = max(CloudClock.now, CloudClock.ms(e.updated)); shared = true }
            next[p] = e
        }
        guard next != entries else { return }
        entries = next
        persist(upload: shared)
    }

    /// 一集看到哪儿：本机记的、服务器上记的，用新的。都没有是 nil。
    /// 同一集有几个版本的，按路径找不到就按集号找（没写集号的除外：那个号是编的）
    func mark(_ f: EpisodeFile, of series: String) -> WatchEntry? {
        let mine = entries[f.path] ?? (f.isExternal && f.label == nil && f.ep != nil ? entries.values.filter { $0.seriesPath == series && $0.episode == f.ep }.max { $0.updated < $1.updated } : nil)
        guard let s = f.state, s.played == true || s.position != nil else { return mine }
        let at = ExternalMark.time(s.at)
        if let mine, at.map({ mine.updated.timeIntervalSince1970 >= $0 }) ?? (mine.position > 30) { return mine }
        // 位置大于 0 优先于已看：正在重看
        let position = s.position ?? 0, length = max(Double(f.runtime ?? 0) * 60, position + 1)
        return WatchEntry(path: f.path, name: f.name, title: mine?.title ?? "", subtitle: f.text, artwork: mine?.artwork, position: position > 0 ? position : length, duration: length,
                          updated: at.map { Date(timeIntervalSince1970: $0) } ?? .distantPast, seriesPath: series, episode: f.ep)
    }

    /// 一集看到一半的，看到第几秒（本机记的、服务器上记的，用新的）；没看过、看完了的是 nil
    func half(_ f: EpisodeFile, of series: String) -> Double? {
        mark(f, of: series).flatMap { $0.position > 30 && $0.fraction < 0.95 ? $0.position : nil }
    }

    /// 这一季最近看的是哪一集（第几个文件、看到哪儿）
    func latest(_ files: [EpisodeFile], of series: String) -> (index: Int, entry: WatchEntry)? {
        var best = lastEpisode(of: series).flatMap { e in
            (files.firstIndex { $0.path == e.path } ?? files.firstIndex { $0.isExternal && $0.label == nil && $0.ep != nil && $0.ep == e.episode }).map { (index: $0, entry: e) }
        }
        for (i, f) in files.enumerated() where f.state != nil {
            // 一样新的（一整季一起标成已看）算后面那一集
            if let e = mark(f, of: series), e.updated >= best?.entry.updated ?? .distantPast { best = (i, e) }
        }
        return best
    }

    func clearAll() {
        tomb(Array(entries.keys))
        entries = [:]
        persist()
    }

    /// 记下「这几条没了」（云同步用）。外接的影片不同步，也就不用记
    private func tomb(_ all: [String]) {
        let paths = all.filter { !ExternalPath.isExternal($0) }
        guard !paths.isEmpty else { return }
        let now = CloudClock.now
        for p in paths { removed[p] = now }
        saveRemoved()
    }

    private func saveRemoved() {
        guard !DemoData.enabled else { return }
        CloudClock.prune(&removed)
        if let d = try? JSONEncoder().encode(removed) { UserDefaults.standard.set(d, forKey: removedKey) }
    }

    // MARK: 云同步（CloudSync）

    /// 本机这一份（时间都是整毫秒，来回转不走样）。外接影片（ext:…）只留在这台设备：片名、封面地址都不往账户服务传
    func cloudDoc() -> ProgressDoc {
        ProgressDoc(entries: entries.values.filter { !ExternalPath.isExternal($0.path) }.map(CloudProgress.init).sorted { $0.path < $1.path },
                    removed: removed)
    }

    /// 合并好的那一份写回本机（不再触发上传）
    func applyCloud(_ doc: ProgressDoc) {
        var next = entries.filter { ExternalPath.isExternal($0.key) }      // 云端没有的那几条照旧留着
        for c in doc.entries { next[c.path] = c.entry }
        if removed != doc.removed {
            removed = doc.removed
            saveRemoved()
        }
        guard next != entries else { return }
        entries = next
        persist(upload: false)
    }

    /// 外接影片的那几条换成合好的（ExternalCloud）。不是刚看的：不触发上传，也不用报给那台服务器
    func applyExternal(_ mine: [String: WatchEntry]) {
        let next = entries.filter { !ExternalPath.isExternal($0.key) }.merging(mine) { a, _ in a }
        guard next != entries else { return }
        entries = next
        persist(upload: false)
    }

    /// 换了账户：上一位的进度不留（不合进这个账户）
    func resetLocal() {
        entries = [:]
        removed = [:]
        saveRemoved()
        persist(upload: false)
    }

    /// 继续观看：每部剧只留最近那一集；最近那一集看到头了、后面又没有的不列。
    /// 刚排上的下一集还没看到 30 秒也列：这部剧已经在看了
    var continueWatching: [WatchEntry] {
        var seen = Set<String>(), known: [String: Int] = [:]
        for e in entries.values { if let s = e.seriesPath { known[s, default: 0] += 1 } }
        return entries.values
            .sorted { $0.updated > $1.updated }
            .filter { e in
                guard let s = e.seriesPath else { return e.position > 30 && e.fraction < 0.95 && e.hidden != true }
                guard seen.insert(s).inserted, e.hidden != true else { return false }
                return e.fraction < 0.95 && (e.position > 30 || e.queued == true || known[s, default: 0] > 1)
            }
            // 多留一些：片库里没有了的（移除了的服务器上的）由 AppModel.continueWatching 去掉，再取前 20
            .prefix(60)
            .map { $0 }
    }

    /// 某部剧最近看到哪一集
    func lastEpisode(of seriesPath: String) -> WatchEntry? {
        entries.values.filter { $0.seriesPath == seriesPath }.max { $0.updated < $1.updated }
    }

    /// 请求添加的片子名字里带追踪码（[auto-m550-r13]）：工作人员把它从 /auto 挪进片库以后路径变了、追踪码没变——
    /// 按追踪码把进度接到新路径上（「继续观看」不丢、接着放的位置也在）。只动旧路径已经不在片库里的。
    /// moves：服务器记着的「旧路径 → 新路径」（片库锁定整理过的、自动清掉多出来那份的）；没有追踪码的片子靠它接
    /// twin：前两样都没有的电影，同一部现在留着的是哪一份（AppModel.twin）
    func relink(videos: [Video], series: [Series], moves: [String: String] = [:], twin: ((String) -> String?)? = nil) {
        guard !entries.isEmpty else { return }
        let now = LibraryNow(videos: videos, series: series, moves: moves, twin: twin)
        var next = entries, changed = false
        // 新位置上已经看得更晚了（两份都看过）、或者后来已经看完了：听那边的，旧的这一条只是不要了
        func move(_ key: String, to ne: WatchEntry) {
            next[key] = nil
            changed = true
            if let have = next[ne.path], have.updated >= ne.updated { return }
            if let done = removed[ne.path], Double(done) >= ne.updated.timeIntervalSince1970 * 1000 { return }
            next[ne.path] = ne
        }
        for (key, e) in entries {
            var ne = e
            if let sp = e.seriesPath {
                guard let to = now.episode(e.path, in: sp) else { continue }
                ne.path = to.path
                ne.seriesPath = to.season
            } else {
                guard let to = now.movie(e.path) else { continue }
                ne.path = to
            }
            move(key, to: ne)
        }
        if changed {
            tomb(entries.keys.filter { next[$0] == nil })                   // 旧路径记一笔：别的设备上的旧路径不再回来
            entries = next
            persist()
        }
    }

    /// 文件夹、WebDAV 的清单重收以后，文件归到了别的季、别的集号（ExternalShift）：看到哪儿、什么时候看的都不动，只改归在哪儿
    func refile(_ spots: [String: ExternalSpot]) {
        var next = entries
        for (path, s) in spots {
            guard var e = next[path] else { continue }
            if let season = s.season {
                e.seriesPath = season
                e.episode = s.episode
                e.subtitle = EpisodeFile(ep: s.episode, path: path, name: e.name, last: s.last, label: s.label).text
            } else if e.seriesPath != nil {
                (e.seriesPath, e.episode, e.subtitle, e.queued) = (nil, nil, nil, nil)
            }
            next[path] = e
        }
        guard next != entries else { return }
        entries = next
        persist(upload: false)
    }

    /// upload：要不要让云同步传上去（刚从云端来的、外接影片的不用）
    private func persist(upload: Bool = true) {
        // 小组件（继续观看）跟着变：WidgetExport 自己防抖，内容没变不写
        WidgetExport.shared.schedule()
        if DemoData.enabled { return }
        if upload { CloudSync.shared.touch(.progress) }
        saveTask?.cancel()
        let list = Array(entries.values)
        let key = self.key
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
        }
    }
}

// MARK: - 想看（Apple TV 的「+」：加进来的电影 / 剧集，在首页有一排）

struct WatchItem: Codable, Hashable {
    enum Kind: String, Codable { case movie, series }
    var key: String          // 电影：文件路径；剧集：剧集目录
    var kind: Kind
    var added: Date
}

@MainActor
@Observable
final class WatchlistStore {
    private(set) var items: [WatchItem] = []
    private let storeKey = "cuven_watchlist_v1"
    /// 云同步（CloudSync，R2 的 watchlist 集合）：拿掉的片子和那一刻（毫秒）。别的设备上那一份合进来时，不让它复活
    @ObservationIgnored private(set) var removed: [String: Int64] = [:]
    private let removedKey = "cuven_watchlist_removed_v1"

    init() {
        // 演示数据模式：只在内存里（截图里不混进真实的片单）
        if DemoData.enabled { return }
        if let d = UserDefaults.standard.data(forKey: storeKey), let list = try? JSONDecoder().decode([WatchItem].self, from: d) {
            items = list
        }
        if let d = UserDefaults.standard.data(forKey: removedKey), let r = try? JSONDecoder().decode([String: Int64].self, from: d) {
            removed = r
        }
    }

    func contains(_ key: String) -> Bool { items.contains { $0.key == key } }

    func toggle(_ key: String, kind: WatchItem.Kind) {
        if let i = items.firstIndex(where: { $0.key == key }) {
            items.remove(at: i)
            if !ExternalPath.isExternal(key) { removed[key] = CloudClock.now }
        } else {
            items.insert(WatchItem(key: key, kind: kind, added: Date()), at: 0)
            removed[key] = nil
            // 媒体服务器上翻到的、搜到的：收进清单，下次打开还在
            if ExternalPath.isExternal(key) { ExternalStore.shared.adopt(key) }
        }
        saveRemoved()
        save(upload: !ExternalPath.isExternal(key))
    }

    private func saveRemoved() {
        guard !DemoData.enabled else { return }
        CloudClock.prune(&removed)
        if let d = try? JSONEncoder().encode(removed) { UserDefaults.standard.set(d, forKey: removedKey) }
    }

    // MARK: 云同步（CloudSync）

    /// 外接影片（ext:…）只留在这台设备，和 PlaybackStore 一样
    func cloudDoc() -> WatchlistDoc {
        WatchlistDoc(items: items.filter { !ExternalPath.isExternal($0.key) }.map(CloudWatchItem.init), removed: removed)
    }

    /// 合并好的那一份写回本机（不再触发上传）
    func applyCloud(_ doc: WatchlistDoc) {
        var next = doc.items.compactMap(\.item)
        let mine = items.filter { ExternalPath.isExternal($0.key) }        // 云端没有的那几部照旧留着，按加的先后插回去
        if !mine.isEmpty { next = (next + mine).sorted { $0.added > $1.added } }
        if removed != doc.removed {
            removed = doc.removed
            saveRemoved()
        }
        guard next != items else { return }
        items = next
        save(upload: false)
    }

    /// 外接影片的那几部换成合好的（ExternalCloud）
    func applyExternal(_ mine: [WatchItem]) {
        let next = (items.filter { !ExternalPath.isExternal($0.key) } + mine).sorted { $0.added > $1.added }
        guard Set(next) != Set(items) else { return }
        items = next
        save(upload: false)
    }

    /// 换了账户：上一位的片单不留（不合进这个账户）
    func resetLocal() {
        items = []
        removed = [:]
        saveRemoved()
        save(upload: false)
    }

    /// 和 PlaybackStore.relink 一样：片子换了位置、换了一份，片单跟到新路径
    func relink(videos: [Video], series: [Series], moves: [String: String] = [:], twin: ((String) -> String?)? = nil) {
        guard !items.isEmpty else { return }
        let now = LibraryNow(videos: videos, series: series, moves: moves, twin: twin)
        var changed = false
        let before = items
        items = items.map { it in
            guard let np = it.kind == .movie ? now.movie(it.key) : now.season(it.key) else { return it }
            changed = true
            var n = it
            n.key = np
            return n
        }
        if changed {
            for (old, new) in zip(before, items) where old.key != new.key { removed[old.key] = CloudClock.now }
            // 两份都加过「想看」的，换到一起以后只留一条
            var seen = Set<String>()
            items = items.filter { seen.insert($0.key).inserted }
            saveRemoved()
            save()
        }
    }

    /// 和 PlaybackStore.refile 一样：加过「想看」的那一季、那一部现在在哪儿（ExternalShift.moved）
    func refile(_ moved: [String: String]) {
        guard items.contains(where: { moved[$0.key] != nil }) else { return }
        var seen = Set<String>()
        items = items.map { it in
            guard let to = moved[it.key] else { return it }
            return WatchItem(key: to, kind: ExternalPath.tv(to) == nil ? .movie : .series, added: it.added)
        }.filter { seen.insert($0.key).inserted }
        save(upload: false)
    }

    private func save(upload: Bool = true) {
        guard !DemoData.enabled, let d = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(d, forKey: storeKey)
        if upload { CloudSync.shared.touch(.watchlist) }
    }
}

/// 服务器记着的「旧路径 → 新路径」：片库锁定整理过、按 Dropbox 文件 id 认出的挪动（Stream v25.18），
/// 自动清掉多出来那份的（v25.45：接到留下的那一份上）。进度、片单靠它接到新路径
enum LibMoves {
    /// 剧集表里一季的路径可能带「#S2」（一个文件夹混着几季时拆开的）：文件夹部分
    static func dir(_ seriesPath: String) -> String {
        seriesPath.split(separator: "#", maxSplits: 1).first.map(String.init) ?? seriesPath
    }
    /// 一个文件现在在剧集表的哪一季里（那一季的文件夹包含它）
    static func season(of file: String, in series: [Series]) -> String? {
        series.first { file.hasPrefix(dir($0.path) + "/") }?.path
    }
}

/// 片库现在的样子：记着的那个文件（那一季）不在了，现在是哪一份。先按追踪码，再按服务器的挪动表，电影最后按同一部（twin）认。
/// 还在片库里的、认不出的都回 nil
struct LibraryNow {
    private var movieAt: [String: String] = [:], seriesAt: [String: String] = [:]
    private let files: Set<String>, seasons: Set<String>
    private let series: [Series], moves: [String: String], twin: ((String) -> String?)?

    init(videos: [Video], series: [Series], moves: [String: String], twin: ((String) -> String?)?) {
        for v in videos { if let c = AutoTag.code(in: v.path) { movieAt[c] = v.path } }
        for s in series { if let c = AutoTag.code(in: s.path) { seriesAt[c] = s.path } }
        files = Set(videos.map(\.path))
        seasons = Set(series.map(\.path))
        self.series = series
        self.moves = moves
        self.twin = twin
    }

    func movie(_ path: String) -> String? {
        guard !files.contains(path) else { return nil }
        if let c = AutoTag.code(in: path), let p = movieAt[c] { return p }
        guard let p = moves[path] ?? twin?(path), files.contains(p) else { return nil }
        return p
    }

    /// 一季里的一集：文件和它所在的季
    func episode(_ path: String, in season: String) -> (path: String, season: String)? {
        guard !seasons.contains(season) else { return nil }
        if let c = AutoTag.code(in: season), let s = seriesAt[c] {
            let from = LibMoves.dir(season)
            return (path.hasPrefix(from + "/") ? LibMoves.dir(s) + path.dropFirst(from.count) : path, s)
        }
        guard let p = moves[path], let s = LibMoves.season(of: p, in: series) else { return nil }
        return (p, s)
    }

    /// 下载好的一集现在在哪儿（Precache.relink）：没动的原样回去，挪了、换了一份的回新位置，那一季真的没有了是 nil
    func place(of path: String, in season: String) -> (path: String, season: String)? {
        if let to = episode(path, in: season) { return to }
        // 季还在，这一集的文件挪了、换了一份
        if seasons.contains(season), let p = moves[path], moves[p] != path, let s = LibMoves.season(of: p, in: series) { return (p, s) }
        if seasons.contains(season) { return (path, season) }
        // 一个文件夹后来拆成了几季（路径后面多了「#S2」）：文件没动，在哪一季说不准的照原来的
        let homes = series.filter { path.hasPrefix(LibMoves.dir($0.path) + "/") }
        return homes.isEmpty ? nil : (path, homes.count == 1 ? homes[0].path : season)
    }

    /// 一季的路径是文件夹：这个文件夹里随便哪个文件挪去了哪儿，就看新位置在哪一季
    func season(_ path: String) -> String? {
        guard !seasons.contains(path) else { return nil }
        if let c = AutoTag.code(in: path), let s = seriesAt[c] { return s }
        let d = LibMoves.dir(path) + "/"
        return moves.first { $0.key.hasPrefix(d) }.flatMap { LibMoves.season(of: $0.value, in: series) }
    }
}

// MARK: - 片库

/// 文件夹那一份缓存：根目录 + 根下一级的文件夹
struct FolderCache: Codable {
    var root: String
    var folders: [LibraryFolder]
}

/// 启动时并行读本地缓存的结果：每一格只由一条线程写一次，写完（concurrentPerform 返回）才在主线程上读
private final class RestoreSlots: @unchecked Sendable {
    var videos: [Video]?
    var metas: [String: Meta]?
    var metasEn: [String: Meta]?
    var hidden: [String]?
    var series: [Series]?
    var seriesMetas: [String: Meta]?
    var seriesMetasEn: [String: Meta]?
    var heroes: [Hero]?
    var folders: FolderCache?
    var atvArt: AtvArtCache?
    var trailers: TrailerIndex?
    var shelf: ExternalShelf?
}

/// 片库给的资料（文件名 / 剧集目录 → TMDB）按内容的语言各存一份：zh 是不带 lang 问来的，en 是 lang=en 问来的英文那一份。
/// 界面读的是合好的（merged）：现在这种语言的在上，另一种垫底 —— 两份认的是同一部、片名（title）一样，垫着的只是简介、演职员的语言不对，
/// 换语言时不会整个片库先空掉再一部部长回来
struct MetaPair {
    var zh: [String: Meta] = [:]
    var en: [String: Meta] = [:]

    func merged(english: Bool) -> [String: Meta] {
        if english { return en.isEmpty ? zh : zh.merging(en) { _, e in e } }
        return en.isEmpty ? zh : en.merging(zh) { _, z in z }
    }

    /// 这一份按它自己的语言记号放进去（老 Worker 不认 lang、回的是中文那份，也就放进 zh）
    mutating func put(_ m: Meta, for key: String) {
        if m.isEnglish { en[key] = m } else { zh[key] = m }
    }

    /// 片库那边改认过的（见 AppModel.auditMetas）：两份的编号对不上，英文那份就是改之前存下的，不要了（下次再问英文的）
    mutating func dropStale() {
        let old = en.filter { key, m in zh[key].map { $0.id != nil && m.id != nil && $0.id != m.id } ?? false }
        for key in old.keys { en[key] = nil }
    }

    func has(_ key: String, english: Bool) -> Bool { (english ? en[key] : zh[key]) != nil }
    func pick(_ key: String, english: Bool) -> Meta? { english ? (en[key] ?? zh[key]) : (zh[key] ?? en[key]) }
}

/// 资料库要的：每部电影有没有 Apple TV 预告片（和详情页同一次查询），查过的时间也记下来，第二次打开直接知道
struct TrailerIndex: Codable {
    var known: [String: Bool] = [:]
    var stamps: [String: Double] = [:]
}

/// 全片库 Apple TV 素材的本地那一份：对上的素材、各自问到的时间、Apple TV 上没有的（记下时间，过几天再问）
struct AtvArtCache: Codable {
    var items: [String: AtvArt] = [:]
    var stamps: [String: Double] = [:]
    var misses: [String: Double] = [:]
}

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable { case idle, loading, ready, failed(String) }

    var phase: Phase = .idle
    var videos: [Video] = []
    var metas: [String: Meta] = [:]          // 文件名（外接的：路径，见 Video.metaKey）→ TMDB（给界面读的：按界面语言合好的，见 MetaPair）
    /// 两种语言各一份（metas / seriesMetas 是从它们合出来的）；英文那份只在英文界面时读进来
    @ObservationIgnored private var metaPair = MetaPair()
    @ObservationIgnored private var seriesPair = MetaPair()
    @ObservationIgnored private var englishLoaded = false
    var hidden: Set<String> = []             // 确定认不出 / 没有海报：不显示
    var series: [Series] = []
    /// 片库锁定整理过以后的挪动表（旧路径 → 新路径）：只给进度、片单接新路径用，不驱动界面
    @ObservationIgnored var libMoves: [String: String] = [:]
    /// 这一次打开 App 片库、剧集都从服务器取到过（不是本机缓存）：片库上报（LibraryReport）要等这两样
    @ObservationIgnored var libraryFetched = false
    @ObservationIgnored var seriesFetched = false
    /// 这两样上一次从服务器取到是什么时候
    @ObservationIgnored private var libraryAt: Date?
    @ObservationIgnored private var seriesAt: Date?
    /// 片库是哪一刻的样子（两样里早的那个；还没都取到 → nil）
    var shelfAt: Date? { libraryAt.flatMap { a in seriesAt.map { min(a, $0) } } }
    var seriesMetas: [String: Meta] = [:]    // 剧集目录 → TMDB（带字标）
    /// videos / series / metas / seriesMetas 是两份合出来的：片库自己的（ownVideos、ownSeries、metaPair、seriesPair），
    /// 和用户自己加的服务器上的（shelf：WebDAV / Emby / Jellyfin，见 External/ExternalStore.swift）。
    /// 取片库、核对资料、上报、「新」角标、接新路径都只看自己的那份
    @ObservationIgnored private(set) var ownVideos: [Video] = []
    @ObservationIgnored private(set) var ownSeries: [Series] = []
    @ObservationIgnored private var shelf = ExternalShelf()
    /// 翻服务器的库、搜索时看到的外接影片的资料（路径 → 资料）：没并进片库，只给它们的卡片和详情页用（host）。
    /// 剧集的另外也放进 seriesMetas（好些页直接按目录读它）
    private(set) var guestMetas: [String: Meta] = [:]
    @ObservationIgnored private var guestSeriesMetas: [String: Meta] = [:]
    var heroes: [Hero] = []
    var metaReady = false
    /// 演员弹层「在资料库中搜索」：要搜的词。根视图看到就换到「搜索」标签，搜索页填进搜索框后清掉
    var searchRequest: String?
    /// 打开分享来的链接（DeepLink）：要推进的那一页；主页推进去以后清掉
    var openRequest: Route?
    /// 分享来的链接在片库里找不到：说一声
    var linkMissing = false
    /// 片库、用户自己服务器上的清单还没载入时来的链接：载入了再找
    @ObservationIgnored private var pendingLink: DeepLink.Target?
    /// 正在去用户的服务器上问它是哪一部；已经替哪个账户问过了
    @ObservationIgnored private var linkSeek: Task<Void, Never>?
    @ObservationIgnored private var linkSought: String?
    /// 片库根下一级的文件夹（首页最后那排「文件夹」）；libraryRoot 是 /api/all 回包里的根目录，进文件夹时换成相对路径
    var folders: [LibraryFolder] = []
    @ObservationIgnored var libraryRoot = ""
    /// 「新」角标（网页版 Notify.freshSet）：上次看到的最新入库时间之后才进来的片子，只标首页「最新加入」那一排。
    /// 一次会话只算一次、算完立刻把水位抬到这一回的最新：从详情页回来角标不会当场消失，下次打开就没了
    private(set) var freshPaths: Set<String> = []
    @ObservationIgnored private var freshFrozen = false
    private static let seenKey = "cuven_lib_seen_v1"

    let playback = PlaybackStore()
    let watchlist = WatchlistStore()

    @ObservationIgnored private var started = false
    /// Apple TV 上对上的那一部（电影按文件路径、剧集按目录记）；对不上记 nil，一部只问一次
    @ObservationIgnored private var atvCache: [String: AtvLookup?] = [:]
    /// 全片库电影的 Apple TV 素材（POST /api/atv/art），键见 atvArtKey：同一部片的各个版本共用一份。
    /// 画面一律从下面几个取用函数拿：Apple TV 优先，TMDB 兜底
    private(set) var atvArtIndex: [String: AtvArt] = [:]
    @ObservationIgnored private var atvArtStamps: [String: Double] = [:]
    @ObservationIgnored private var atvArtMisses: [String: Double] = [:]
    /// 后端还没有这个接口（Worker 没重新部署）：这次打开不再问
    @ObservationIgnored private var atvArtUnavailable = false
    @ObservationIgnored private var atvArtLoading = false
    @ObservationIgnored private var seriesInflight: Set<String> = []
    /// 编号对不上、已经补问过一回的（见 ensureSeriesMeta）
    @ObservationIgnored private var seriesRecheck: Set<String> = []
    @ObservationIgnored private var metaRound = 0
    /// 片库 / 元数据每变一次加一：首页那几排（电影清单、按年份、今日推荐）按它缓存，不在每次重绘时重算
    @ObservationIgnored private var dataVersion = 0
    @ObservationIgnored private var derivedVersion = -1
    @ObservationIgnored private var cachedMovies: [Video] = []
    /// TMDB 编号 → cachedMovies 里第几张
    @ObservationIgnored private var cachedSlots: [Int: Int] = [:]
    @ObservationIgnored private var cachedYearGroups: [(year: Int, videos: [Video])] = []
    @ObservationIgnored private var cachedPicks: (version: Int, seed: UInt32, list: [Video])?

    // MARK: 启动 / 刷新

    func start() {
        guard !started else { return }
        started = true
        if DemoData.enabled {                       // 演示数据：不连服务器、不读写本地缓存
            DemoData.populate(self)
            freezeFresh()
            dataVersion &+= 1
            phase = .ready
            metaReady = true
            Task { await resolveHeroes() }
            Task { await scanTrailers() }
            return
        }
        restore()
        phase = videos.isEmpty ? .loading : .ready
        Task { await resolveHeroes() }
        Task { await refreshLibrary() }
        Task { await refreshSeries() }
        Task { await refreshHeroes() }
    }

    /// pulled：人在页上下拉的（外接的那几台跟着早一点重读）
    func refreshAll(pulled: Bool = false) async {
        if DemoData.enabled { return }
        async let a: Void = refreshLibrary()
        async let b: Void = refreshSeries()
        async let c: Void = refreshHeroes()
        ExternalStore.shared.refresh(pulled: pulled)          // 外接的在后台慢慢读（一台 WebDAV 可能要几分钟），不让这里等
        _ = await (a, b, c)
    }

    /// 上一次去取片库是什么时候、取成了没有
    @ObservationIgnored private var triedAt = Date.distantPast
    @ObservationIgnored private var libraryOK = false

    /// 回到前台：片库是十分钟以前取的，在后台重取一遍；上次没取成（没网）的过半分钟就再试。App 常常挂着几天不退，
    /// 以前只有一启动取一次：新片一直看不到，删掉、换了一份的点开放不出来。正在放片的时候不动
    func appBecameActive() {
        guard started, !DemoData.enabled, !PlayerCoordinator.shared.isOpen,
              Date().timeIntervalSince(triedAt) > (libraryOK && seriesFetched ? 600 : 30) else { return }
        Task { await refreshAll() }
    }

    /// 片库里的文件换了位置、换了一份：进度、片单、下载好的跟过去
    private func relink() {
        playback.relink(videos: ownVideos, series: ownSeries, moves: libMoves, twin: twin)
        watchlist.relink(videos: ownVideos, series: ownSeries, moves: libMoves, twin: twin)
        // 下载好的也跟过去。手上还是上次存的片库时不叫：少了哪一部说不准，会错当成「已不在片库」
        if libraryFetched { Precache.shared.relink(videos: ownVideos, moves: libMoves, twin: twin) }
        // 分集按剧集表认；挪动表是跟着片库清单来的，两样都取到了才说得准
        if libraryFetched, seriesFetched, !ownSeries.isEmpty {
            Precache.shared.relink(episodes: LibraryNow(videos: ownVideos, series: ownSeries, moves: libMoves, twin: nil))
        }
    }

    /// 进度、片单里记着的那个电影文件没有了：同一部现在留着的是哪一份（按资料里的 TMDB 编号认，那个文件名的资料还在本机）
    private func twin(_ path: String) -> String? {
        guard !ExternalPath.isExternal(path), let name = path.split(separator: "/").last, let id = metas[String(name)]?.id else { return nil }
        return movies.first { !$0.isExternal && meta($0)?.id == id }?.path
    }

    /// 放的时候服务器说这个文件不在片库里了：重取一遍片库，看现在是哪一份（后面几集也换过去）。真没有了 → nil
    func replaced(_ req: PlayRequest) async -> PlayRequest? {
        guard !ExternalPath.isExternal(req.path) else { return nil }
        async let films: Void = refreshLibrary()
        async let shows: Void = refreshSeries()
        _ = await (films, shows)
        let now = LibraryNow(videos: ownVideos, series: ownSeries, moves: libMoves, twin: twin)
        var r = req
        guard let sp = req.seriesPath else {
            guard let p = now.movie(req.path), let v = video(path: p) else { return nil }
            r.path = p
            r.name = v.name
            return r
        }
        // 整季换了地方的，到新的那一季里找这一集；季还在、只是这一集的文件换了的，也按集号找
        let season = now.episode(req.path, in: sp)?.season ?? sp
        guard let ep = req.episode, series.contains(where: { $0.path == season }),
              let files = try? await APIClient.shared.episodes(seriesPath: season) else { return nil }
        let list = files.sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }
        guard let i = list.firstIndex(where: { $0.ep == ep && $0.label == nil && $0.path != req.path }) else { return nil }
        func at(_ f: EpisodeFile) -> PlayRequest {
            PlayRequest(path: f.path, name: f.name, title: req.title, subtitle: f.text, artwork: req.artwork,
                        seriesPath: season, episode: f.ep)
        }
        r = at(list[i])
        r.queue = list[(i + 1)...].map(at)
        return r
    }

    /// 继续观看里放得出来的：片库从服务器取到以后，片库里没有了的不列（以前首页一直留着一张点了放不出来的卡）。
    /// 记录还在，片子回来了、接到换的那一份上了就又出现；没取到之前照记着的列。整部下载好的照样列：从本机放得出来
    var continueWatching: [WatchEntry] {
        let list = playback.continueWatching.filter { e in
            // 外接的：那台服务器删掉了、那一部没有了就不列（清单在本机，不用等取到）。下载好的照样列
            guard ExternalPath.isExternal(e.path) else { return true }
            let listed = e.seriesPath.map { season(path: $0) != nil } ?? (video(path: e.path) != nil)
            return listed || Precache.shared.item(path: e.path)?.isWhole == true
        }
        // 同一部片、同一季在几处都有的（两台服务器、片库和服务器）：只留最近看的那张
        // （不能用 lazy：那样筛选会跑两遍，第二遍全都「见过」了）
        func once(_ l: [WatchEntry]) -> [WatchEntry] {
            var seen = Set<String>()
            // 追着的剧今天刚到的下一集排最前（NewEpisodes）：只挪列出来的先后，记着的时间不动
            return Array(NewEpisodes.shared.lead(l.filter { seen.insert(continueKey($0)).inserted }).prefix(20))
        }
        guard libraryFetched, seriesFetched, !ownVideos.isEmpty, !ownSeries.isEmpty else { return once(list) }
        return once(list.filter { e in
            if ExternalPath.isExternal(e.path) { return true }
            if let sp = e.seriesPath { return self.series.contains { $0.path == sp } }
            return self.video(path: e.path) != nil || Precache.shared.item(path: e.path).map { $0.isFull && $0.phase == .done } == true
        })
    }

    /// 是哪一部：电影按 TMDB 编号，剧按哪部剧、第几季。认不出的按路径
    private func continueKey(_ e: WatchEntry) -> String {
        guard let sp = e.seriesPath else { return video(path: e.path).flatMap { meta($0)?.id }.map { "m\($0)" } ?? e.path }
        guard let s = season(path: sp) else { return sp }
        let n = ExternalPath.tv(sp)?.season ?? s.seasonSlot
        return "s\(ExternalPath.isExternal(sp) ? n : max(1, n))|\(showKey(s))"
    }

    /// 从「继续观看」移除：位置留着。同一部在别处的那几条一起拿掉，不然底下那张又露出来
    func removeFromContinue(_ e: WatchEntry) {
        let key = continueKey(e), all = playback.continueWatching.filter { continueKey($0) == key } + [e]
        ExternalStore.shared.hideWatching(all)
        playback.hide(all.map(\.path))
    }

    /// 清除「继续观看」。用户自己的服务器上，看到哪儿、看过没有都不动，只从那里的「继续观看」拿掉
    func clearContinue() {
        ExternalStore.shared.hideWatching(continueWatching.filter { ExternalPath.isExternal($0.path) }, everything: true)
        let half = playback.entries.values.filter { $0.seriesPath == nil }.map(\.path)
        playback.clearAll()
        LibraryMemory.shared.clear(half, playback.removed)
    }

    private func restore() {
        let t0 = Date()
        // 这些文件同时读、同时解（启动时第一帧在等这里：以前一个接一个，花的是加起来的时间，现在是最慢那一个的）。
        // 英文界面多读两份：英文那一份的资料（metas.en.json、series-metas.en.json）
        let r = RestoreSlots()
        let english = ContentLanguage.current != nil
        DispatchQueue.concurrentPerform(iterations: english ? 12 : 10) { i in
            switch i {
            case 0: r.videos = DiskCache.load([Video].self, "library.json")
            case 1: r.metas = DiskCache.load([String: Meta].self, "metas.json")
            case 2: r.hidden = DiskCache.load([String].self, "hidden.json")
            case 3: r.series = DiskCache.load([Series].self, "series.json")
            case 4: r.seriesMetas = DiskCache.load([String: Meta].self, "series-metas.json")
            case 5: r.heroes = DiskCache.load([Hero].self, "heroes.json")
            case 6: r.folders = DiskCache.load(FolderCache.self, "folders.json")
            case 7: r.atvArt = DiskCache.load(AtvArtCache.self, "atv-art.json")
            case 8: r.trailers = DiskCache.load(TrailerIndex.self, "trailer-index.json")
            case 9: r.shelf = DiskCache.load(ExternalShelf.self, ExternalShelf.file)
            case 10: r.metasEn = DiskCache.load([String: Meta].self, "metas.en.json")
            default: r.seriesMetasEn = DiskCache.load([String: Meta].self, "series-metas.en.json")
            }
        }
        // 换过账户的：上一位的那份不拿出来
        if let x = r.shelf, x.owner == ExternalStore.owner { shelf = x }
        if let v = r.videos { ownVideos = v }
        if let m = r.metas { metaPair.zh = m }
        if let m = r.metasEn { metaPair.en = m; metaPair.dropStale() }
        if let h = r.hidden { hidden = Set(h) }
        if let s = r.series { ownSeries = s }
        if let sm = r.seriesMetas { seriesPair.zh = sm }
        if let sm = r.seriesMetasEn { seriesPair.en = sm }
        englishLoaded = english
        videos = mergedVideos()
        series = mergedSeries()
        metas = mergedMetas(english: english)
        seriesMetas = mergedSeriesMetas(english: english)
        if let he = r.heroes { heroes = he }
        if let f = r.folders { folders = f.folders; libraryRoot = f.root }
        if let a = r.atvArt {
            atvArtIndex = a.items; atvArtStamps = a.stamps; atvArtMisses = a.misses
        }
        for c in OfflineKit.shared.cards.values {
            guard let v = c.film, let a = c.apple else { continue }
            let k = atvArtKey(v)
            if atvArtIndex[k] == nil { atvArtIndex[k] = a }
        }
        if let t = r.trailers {
            trailerKnown = t.known; trailerStamps = t.stamps
        }
        metaReady = !metas.isEmpty
        dataVersion &+= 1
        // 读本地缓存要多久（启动时在主线程上：CI 的二次启动看这一行）
        Perf.log("restore: \(videos.count) videos, \(metas.count) metas in \(Perf.ms(since: t0)) ms")
    }

    // MARK: 外接影片库（External/ExternalStore.swift）

    /// 片库这一次没取到。取到以前不算：有网时照旧先出占位，不闪一下只有两三部片的主页
    @ObservationIgnored private var isPadded = false

    private func mergedVideos() -> [Video] {
        // 存着的片库没了（清过缓存）、又没取到：先垫上下载好的那几部。取到了就不用它；上报、「新」角标、接新路径也不看它
        let own = ownVideos.isEmpty && isPadded ? OfflineKit.shared.films : ownVideos
        return shelf.videos.isEmpty ? own : (own + shelf.videos).sorted { $0.addedKey > $1.addedKey }
    }

    private func mergedSeries() -> [Series] {
        guard !shelf.series.isEmpty else { return ownSeries }
        // 剧集表里没写编号的，资料里认出来的也算（和 showID 一样）：不然季菜单里会出现两个「第 1 季」
        let own = ownSeries.map { s -> Series in
            guard s.tmdbId == nil, let id = seriesPair.pick(s.path, english: false)?.id else { return s }
            var n = s
            n.tmdbId = id
            return n
        }
        return (ownSeries + ExternalShelf.seasons(shelf.series, besides: own)).sorted { ($0.added ?? "") > ($1.added ?? "") }
    }

    private func mergedMetas(english: Bool) -> [String: Meta] {
        let own = metaPair.merged(english: english)
        return shelf.metas.isEmpty ? own : own.merging(shelf.metas) { a, _ in a }
    }

    /// 外接的剧集点开过的，问到的全量资料（字标、演员）也按路径存在 seriesPair 里；它没有的拿服务器自己给的补
    private func mergedSeriesMetas(english: Bool) -> [String: Meta] {
        var all = seriesPair.merged(english: english)
        if !shelf.seriesMetas.isEmpty { all.merge(shelf.seriesMetas) { ExternalShelf.merge($1, $0) } }
        if !guestSeriesMetas.isEmpty { all.merge(guestSeriesMetas) { a, _ in a } }
        // 下载了几集、哪儿都没有资料了的（清过缓存、服务器上删掉了）
        all.merge(OfflineKit.shared.shows) { a, _ in a }
        return all
    }

    /// 翻库、搜索时看到的（ExternalStore.host）：片库里没有的才记
    func host(_ s: ExternalShelf) {
        var films = guestMetas
        for (p, m) in s.metas where metas[p] == nil { films[p] = m }
        if films.count > 12_000 { films = s.metas }
        if films != guestMetas { guestMetas = films }
        guard !s.seriesMetas.isEmpty else { return }
        for (p, m) in s.seriesMetas { guestSeriesMetas[p] = m }
        var all = seriesMetas, changed = false
        // 片库里的、点开过问全了的不换；别的换成新的（字标后到）
        for (p, m) in s.seriesMetas where shelf.seriesMetas[p] == nil && seriesPair.zh[p] == nil && seriesPair.en[p] == nil && all[p] != m { all[p] = m; changed = true }
        if changed { seriesMetas = all }
    }

    // MARK: 同一部片、同一部剧在几处都有

    /// 片库里的一季（连同没有列出来的：别处有同一季，见 ExternalShelf.seasons）
    func season(path: String) -> Series? {
        if let s = series.first(where: { $0.path == path }) ?? shelf.series.first(where: { $0.path == path }) { return s }
        // 整部剧当一张卡时加进想看的，点开过以后换成了一季一季的
        guard let t = ExternalPath.tv(path) else { return nil }
        if t.season == nil { return season(ofShow: path) }
        // 还不知道有哪几季的（在别处看的，这里没点开过）：就是整部剧那张
        let show = ExternalPath.show(t.server, t.show)
        return shelf.series.contains { $0.path == show } ? season(ofShow: show) : nil
    }

    /// 媒体服务器上的一部剧（ext:…/tv/编号）在片库里是哪一张卡：同一部剧别处也有的，就是别处那张
    func season(ofShow path: String) -> Series? { Self.card(shelf.series.filter { $0.path == path || $0.path.hasPrefix(path + "/") }) { s in let key = showKey(s); return uniqueSeries.first { showKey($0) == key } } }
    /// 一次问很多部（一台服务器的整页，ExternalStore.listed）：先排成表再查，不用每一部都把片库过一遍
    func seasonsByShow() -> (String) -> Series? {
        var mine: [String: [Series]] = [:], cards: [String: Series] = [:]
        for s in shelf.series { if let t = ExternalPath.tv(s.path) { mine[ExternalPath.show(t.server, t.show), default: []].append(s) } }
        for s in uniqueSeries { let k = showKey(s); if cards[k] == nil { cards[k] = s } }
        return { path in Self.card(mine[path] ?? []) { cards[self.showKey($0)] } }
    }
    private static func card(_ mine: [Series], _ found: (Series) -> Series?) -> Series? {
        guard let first = mine.first else { return nil }
        return found(first) ?? mine.dropFirst().reduce(first) { preferredSeason($1, over: $0) ? $1 : $0 }
    }

    /// 同一季的几处来源：片库自己的、几台服务器上的。只有一处的就是它自己
    func sources(of s: Series) -> [Series] {
        guard !s.isWhole, !shelf.series.isEmpty else { return [s] }
        let key = showKey(s), slot = s.isExternal ? s.seasonSlot : max(1, s.seasonSlot)
        var seen = Set<String>()
        let all = (ownSeries + shelf.series).filter { x in
            !x.isWhole && (x.isExternal ? x.seasonSlot : max(1, x.seasonSlot)) == slot && showKey(x) == key && seen.insert(x.path).inserted
        }
        return all.contains { $0.path == s.path } ? all : [s] + all
    }

    /// 一处只留一份：同一部剧在一台服务器的几个库里可能各有一个条目。keep 那份在就是它，不然是集最全的；先后照第一次出现的
    nonisolated static func perPlace(_ list: [Series], keep: String? = nil) -> [Series] {
        var at: [String: Int] = [:], out: [Series] = []
        for s in list {
            let place = ExternalPath.server(of: s.path) ?? ""
            guard let i = at[place] else { at[place] = out.count; out.append(s); continue }
            if s.path == keep || out[i].path != keep && preferredSeason(s, over: out[i]) { out[i] = s }
        }
        return out
    }

    /// 这个文件在片库里由哪张卡代表：同一部片几份文件只出一张卡（derive）
    func lead(of v: Video) -> Video {
        derive()
        if let id = metas[v.metaKey]?.id, let i = cachedSlots[id], i < cachedMovies.count { return cachedMovies[i] }
        return shelf.lead[v.path].flatMap { video(path: $0) } ?? v
    }

    /// 外接的那份换了：加了、删了服务器，读到新的清单，资料问到了
    func setShelf(_ s: ExternalShelf) {
        // 等着打开的链接再找一次。和上次存的一样也算读好了
        defer { retryPendingLink() }
        guard s != shelf, !DemoData.enabled else { return }
        let gone = Set(shelf.series.map(\.path)).subtracting(s.series.map(\.path))
        shelf = s
        if s.isEmpty { DiskCache.remove(ExternalShelf.file) } else { DiskCache.save(s, ExternalShelf.file) }
        if !gone.isEmpty {
            for p in gone { seriesPair.zh[p] = nil; seriesPair.en[p] = nil }
            saveSeriesMetas()
        }
        let english = ContentLanguage.current != nil
        videos = mergedVideos()
        series = mergedSeries()
        metas = mergedMetas(english: english)
        seriesMetas = mergedSeriesMetas(english: english)
        dataVersion &+= 1
        if !videos.isEmpty { metaReady = metaReady || !metas.isEmpty }
        // 部数没变也可能换了：片名、海报后到，继续观看的那一部这时才找得到
        WidgetExport.shared.schedule()
        SpotlightIndex.shared.changed(after: 5)
    }

    func refreshLibrary() async {
        // 之前没连上、页上是「重试」：按下以后先回到载入中的样子（占位卡片），不然按了像没反应
        if case .failed = phase { phase = .loading }
        triedAt = Date()
        libraryOK = false
        do {
            let t0 = Date()
            // 片库锁定整理过的挪动表和片库一起取（取不到不要紧：按追踪码的照常接）
            async let movesTask = APIClient.shared.libraryMoves()
            let lib = try await APIClient.shared.library()
            let vids = lib.videos.filter { FileName.isVideo($0.name) }.sorted { $0.addedKey > $1.addedKey }
            if let m = try? await movesTask { libMoves = m }
            // 和手上的一样（回到前台时多半是这样）：不写，界面不用白重算一遍
            isPadded = false
            if !libraryFetched || vids != ownVideos || lib.folders != folders {
                ownVideos = vids
                videos = mergedVideos()
                folders = lib.folders
                libraryRoot = lib.root ?? ""
                dataVersion &+= 1
            }
            libraryFetched = true
            libraryAt = Date()
            libraryOK = true
            relink()
            freezeFresh()
            Perf.log("library: \(vids.count) videos, \(lib.folders.count) folders in \(Perf.ms(since: t0)) ms")
            phase = .ready
            DiskCache.save(vids, "library.json")
            DiskCache.save(FolderCache(root: libraryRoot, folders: lib.folders), "folders.json")
            metaRound = 0
            await loadMetas()
            relink()
            noteMisdelivered()
            // 片名、年份齐了再挑头图（要按英文名去 Apple TV 查无字背景和字标）。放到后台：挑头图要一部部去问 Apple TV，
            // 「立即播放」刚发行的片子、下拉刷新都在等这个函数返回，不该等头图
            Task { await self.resolveHeroes() }
            // 资料库：后台查哪些电影有预告片（只放有的）
            Task { await self.scanTrailers() }
            // 再去 Apple TV 对全片库的画面：放到后台，不让下拉刷新等它（一轮可能要一两分钟）
            Task { await self.loadAtvArt() }
        } catch {
            if ownVideos.isEmpty, !isPadded, !libraryFetched {
                isPadded = true
                // 资料也照旁边存着的那一份。取到以前不放：片库随后就到的，会先闪一下只有这几部片的主页，头图也只从它们里挑
                let english = ContentLanguage.current != nil, films = OfflineKit.shared.films
                for c in OfflineKit.shared.cards.values {
                    if let v = c.film, let m = c.meta, !v.isExternal, metaPair.pick(v.name, english: english) == nil { metaPair.put(m, for: v.name) }
                }
                videos = mergedVideos()
                if !films.isEmpty {
                    metas = mergedMetas(english: english)
                    metaReady = metaReady || !metas.isEmpty
                }
                dataVersion &+= 1
                if !films.isEmpty { Task { await self.resolveHeroes() } }
            }
            if videos.isEmpty { phase = .failed(FriendlyError.message(error)) } else if phase == .loading { phase = .ready }
            freezeFresh()   // 没连上：就按上次存下的片库算
            // 只有外接的那几部时页上不报错，片库自己的照样等网络回来再取
            if ownVideos.isEmpty { retryWhenOnline() }
        }
    }

    /// 一开始就没连上、页上是「无法连接服务器」：网络回来了自己再载入一次，不用人去按「重试」。
    /// 只在这种情况下看（两秒看一眼系统报的网络状态，最多看 10 分钟），载入成了、或者人按了「重试」就停
    private func retryWhenOnline() {
        guard onlineRetry == nil, !DemoData.enabled else { return }
        let wasOnline = NetworkAuto.shared.currentPath?.online
        onlineRetry = Task { [weak self] in
            var sawOffline = wasOnline == false
            for _ in 0..<300 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if case .loading = self.phase { break }
                guard self.ownVideos.isEmpty else { break }
                let online = NetworkAuto.shared.currentPath?.online
                if online == false { sawOffline = true; continue }
                // 网络一直是通的（服务器那头出错）：不在这里一直问，交给「重试」
                guard sawOffline, online == true else { continue }
                self.onlineRetry = nil
                await self.refreshAll()
                return
            }
            self?.onlineRetry = nil
        }
    }

    @ObservationIgnored private var onlineRetry: Task<Void, Never>?

    /// 查预告片、对 Apple TV 素材时网断了停下：系统报「断了又连上」以后自己接着来（不用等下一次下拉刷新）。
    /// 三秒看一眼，最多看 20 分钟；同时只有一个在等
    private func resumeWhenReconnected() {
        guard reconnectWait == nil, !DemoData.enabled else { return }
        let start = NetworkAuto.shared.reconnectCount
        reconnectWait = Task { [weak self] in
            for _ in 0..<400 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                guard NetworkAuto.shared.reconnectCount != start else { continue }
                guard let self else { return }
                self.reconnectWait = nil
                if self.trailerScanFailed { Task { await self.scanTrailers() } }
                Task { await self.loadAtvArt() }
                return
            }
            self?.reconnectWait = nil
        }
    }

    @ObservationIgnored private var reconnectWait: Task<Void, Never>?

    /// 片库第一次拿到真数据时算一回「新」（网页版 renderHome 之后的 Notify.mount）：
    /// 入库时间（added，没有就 modified）晚于上次记下的水位的算新；第一次打开整个库都比 0 新——那不叫新片，叫片库，
    /// 所以首次只记水位、不标新。算完立刻把水位抬到这一回最新的入库时间
    private func freezeFresh() {
        let list = DemoData.enabled ? videos : ownVideos
        guard !freshFrozen, !list.isEmpty else { return }
        freshFrozen = true
        let stamps = list.map { (path: $0.path, t: Relative.date($0.addedKey)?.timeIntervalSince1970 ?? 0) }
        if DemoData.enabled {
            // 演示数据：当作上次是 4 天前打开的（最新入库的两部算新），不读写真实的水位
            let seen = Date().timeIntervalSince1970 - 4 * 86_400
            freshPaths = Set(stamps.filter { $0.t > seen }.map { $0.path })
            return
        }
        let seen = UserDefaults.standard.double(forKey: Self.seenKey)
        freshPaths = seen > 0 ? Set(stamps.filter { $0.t > seen }.map { $0.path }) : []
        let newest = stamps.map { $0.t }.max() ?? 0
        if newest > 0 { UserDefaults.standard.set(newest, forKey: Self.seenKey) }
    }

    /// 片库里每个文件名问一次 TMDB（批接口一次 80 个，两路并发）。没回答的过一会儿再问，最多三轮
    func loadMetas() async {
        // 缺的按现在要的那种语言算：英文界面里只有中文那份的也算缺（先拿中文那份垫着显示，英文的问到了换上）
        let lang = ContentLanguage.current
        let need = ownVideos.map(\.name).filter { !metaPair.has($0, english: lang != nil) && !hidden.contains($0) }
        SpotlightIndex.shared.changed()
        if need.isEmpty { metaReady = true; NewTitles.check(self); auditMetas(); return }
        // 本机一份都没有（刚装好）：这一轮问到的就是最新的，不用再核对一遍
        if metaPair.zh.isEmpty, metaPair.en.isEmpty { stampAudit() }
        let chunks = stride(from: 0, to: need.count, by: 80).map { Array(need[$0..<min($0 + 80, need.count)]) }
        var i = 0
        while i < chunks.count {
            let group = Array(chunks[i..<min(i + 2, chunks.count)])
            i += 2
            let t0 = Date()
            let results = await withTaskGroup(of: [String: Meta?].self, returning: [[String: Meta?]].self) { g in
                for c in group { g.addTask { (try? await APIClient.shared.metaBatch(c, lang: lang)) ?? [:] } }
                var out: [[String: Meta?]] = []
                for await r in g { out.append(r) }
                return out
            }
            let t1 = Date()
            apply(results)
            metaReady = true
            Perf.log("metas: +\(results.reduce(0) { $0 + $1.count }) → \(metas.count) (fetch \(Perf.ms(t0, t1)) ms, apply \(Perf.ms(since: t1)) ms)")
        }
        let t2 = Date()
        saveMetas()
        DiskCache.save(Array(hidden), "hidden.json")
        Perf.log("metas saved in \(Perf.ms(since: t2)) ms")
        let nowEnglish = ContentLanguage.current != nil
        let left = ownVideos.contains { !metaPair.has($0.name, english: nowEnglish) && !hidden.contains($0.name) }
        SpotlightIndex.shared.changed()
        // 看要不要把片库报给后台（自动拉片、片库体检用；LibraryReport.swift）：还有文件名没问到资料的它自己不报
        LibraryReport.maybeSend(self)
        // 「新片上架通知」：多了哪几部（NewTitles.swift；没取齐时它自己等下一次）
        NewTitles.check(self)
        if !left { auditMetas() }
        if left && metaRound < 3 && !metaRetryPending {
            metaRound += 1
            // 没回答的过 8 秒再问：在后台等，不让调用的地方（下拉刷新、「立即播放」刚发行的片子）跟着多等 8 秒、三轮就是半分钟
            metaRetryPending = true
            Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                self.metaRetryPending = false
                await self.loadMetas()
            }
        }
    }

    /// 已经排好一轮「过 8 秒再问」：不再另排
    @ObservationIgnored private var metaRetryPending = false

    // MARK: 资料定期核对

    /// 上次把资料从头核对一遍是什么时候："build|时间"。换了新版本的 App 也核对一遍
    private static let auditKey = "cuven.metas.audited"
    @ObservationIgnored private var auditing = false

    private func stampAudit() {
        UserDefaults.standard.set("\(SecurityAPI.buildNumber)|\(Date().timeIntervalSince1970)", forKey: Self.auditKey)
    }

    /// 资料是按文件名存在本机的，问到过一次就一直用着；认不出的也一直不再问。可片库那边认错的会改回来，
    /// 当时认不出的后来会认得 —— 不再问，这台设备就永远看不到（2026-12-22：标着《末世行者》的其实是《白雪公主》）。
    /// 所以每 7 天在后台从头问一遍（一批 80 个，一批接一批，不和前面的抢）：编号变了的换掉，以前认不出的补上，
    /// 没变的不动。服务器说「没有」的不当真，本机那份照旧留着；中途没连上就下次再来
    private func auditMetas() {
        guard !auditing, libraryFetched, !ownVideos.isEmpty else { return }
        let last = (UserDefaults.standard.string(forKey: Self.auditKey) ?? "").split(separator: "|")
        if last.count == 2, last[0] == SecurityAPI.buildNumber, let at = Double(last[1]) {
            let age = Date().timeIntervalSince1970 - at
            if age >= 0, age < 7 * 86_400 { return }
        }
        auditing = true
        Task(priority: .utility) {
            defer { auditing = false }
            let lang = ContentLanguage.current
            let names = ownVideos.map(\.name)
            var changed = 0
            for start in stride(from: 0, to: names.count, by: 80) {
                let chunk = Array(names[start..<min(start + 80, names.count)])
                guard let r = try? await APIClient.shared.metaBatch(chunk, lang: lang) else { return }
                changed += applyAudit(r, english: lang != nil)
            }
            stampAudit()
            guard changed > 0 else { return }
            noteMisdelivered()
            saveMetas()
            DiskCache.save(Array(hidden), "hidden.json")
            Perf.log("metas audited: \(changed) changed")
        }
    }

    /// 核对的一批：只收真变了的，回有几个。换掉的那部，另一种语言存着的也是旧的，一起不要
    private func applyAudit(_ r: [String: Meta?], english: Bool) -> Int {
        var pair = metaPair, h = hidden, gone = Set<String>()
        for (name, value) in r {
            guard let meta = value, meta.hasArt, let id = meta.id else { continue }
            if let old = pair.pick(name, english: english), old.id == nil || old.id == id { continue }
            pair.zh[name] = nil
            if englishLoaded { pair.en[name] = nil; metasEnDirty = true }
            pair.put(meta, for: name)
            metasZhDirty = true
            fullMetaCache[name] = nil
            h.remove(name)
            gone.insert(name)
        }
        let n = gone.count
        guard n > 0 else { return 0 }
        // 「有没有预告片」是按文件记的，记的是改认之前那一部的：重查
        for v in ownVideos where gone.contains(v.name) { trailerKnown[v.path] = nil; trailerStamps[v.path] = nil }
        metaPair = pair
        metas = mergedMetas(english: ContentLanguage.current != nil)
        hidden = h
        dataVersion &+= 1
        return n
    }

    /// 一批结果改在副本上、最后各写回一次：观察者只收到一次变更，也不会每改一条就把整张表复制一遍。
    /// 每条按它自己的语言记号放进那一份（问的时候是英文界面、回来时换成了中文，或者片库不认 lang，都放得对）
    private func apply(_ results: [[String: Meta?]]) {
        var pair = metaPair, h = hidden
        for r in results {
            for (name, value) in r {
                if let meta = value, meta.hasArt {
                    pair.put(meta, for: name)
                    if meta.isEnglish { metasEnDirty = true } else { metasZhDirty = true }
                    h.remove(name)
                } else {
                    h.insert(name)       // 后端确定认不出，或认出来了却没有海报
                }
            }
        }
        metaPair = pair
        metas = mergedMetas(english: ContentLanguage.current != nil)
        hidden = h
        dataVersion &+= 1
    }

    /// 哪一份有新东西还没存
    @ObservationIgnored private var metasZhDirty = false
    @ObservationIgnored private var metasEnDirty = false

    /// 片库的资料存本机：两种语言各一个文件（metas.json 一直是中文那份，老版本读的也是它），只存变过的那份
    private func saveMetas() {
        if metasZhDirty { DiskCache.save(metaPair.zh, "metas.json"); metasZhDirty = false }
        if metasEnDirty { DiskCache.save(metaPair.en, "metas.en.json"); metasEnDirty = false }
    }

    /// 剧集的资料存本机（两种语言各一个文件）
    private func saveSeriesMetas() {
        if !seriesPair.zh.isEmpty { DiskCache.save(seriesPair.zh, "series-metas.json") }
        if !seriesPair.en.isEmpty { DiskCache.save(seriesPair.en, "series-metas.en.json") }
    }

    /// 换了界面语言（「我的 › 语言」）：片库的资料换成那种语言的那一份 —— 本机存着的先读进来、合好给界面，缺的去问服务器
    /// （问到之前另一种语言的垫着，片库不会空）。剧集先补最新的 24 部，其余的卡片出现、进详情页时各自补
    func contentLanguageChanged() {
        guard !DemoData.enabled, started else { return }
        Task {
            let english = ContentLanguage.current != nil
            if english, !englishLoaded {
                englishLoaded = true
                let loaded = await Task.detached(priority: .userInitiated) {
                    (DiskCache.load([String: Meta].self, "metas.en.json"), DiskCache.load([String: Meta].self, "series-metas.en.json"))
                }.value
                // 读的这一会儿里已经问到的新结果优先
                if let m = loaded.0 { metaPair.en = m.merging(metaPair.en) { _, new in new }; metaPair.dropStale() }
                if let sm = loaded.1 { seriesPair.en = sm.merging(seriesPair.en) { _, new in new } }
            }
            let now = ContentLanguage.current != nil
            metas = mergedMetas(english: now)
            seriesMetas = mergedSeriesMetas(english: now)
            dataVersion &+= 1
            metaRound = 0
            ExternalStore.shared.languageChanged()
            await loadMetas()
            await withTaskGroup(of: Void.self) { g in
                for s in ownSeries.prefix(24) { g.addTask { await self.ensureSeriesMeta(s) } }
            }
            saveSeriesMetas()
        }
    }

    func refreshSeries() async {
        guard let list = try? await APIClient.shared.tvList() else { return }
        let now = list.filter { $0.tmdbMiss != true && ($0.episodes ?? 0) > 0 }
            .sorted { ($0.added ?? "") > ($1.added ?? "") }
        if now != ownSeries {
            ownSeries = now
            series = mergedSeries()
        }
        seriesFetched = true
        seriesAt = Date()
        DiskCache.save(ownSeries, "series.json")
        relink()
        noteMisdelivered()
        // 首页那排要先知道谁有字标：最新的 24 部先取
        await withTaskGroup(of: Void.self) { g in
            for s in ownSeries.prefix(24) { g.addTask { await self.ensureSeriesMeta(s) } }
        }
        saveSeriesMetas()
        SpotlightIndex.shared.changed()
        LibraryReport.maybeSend(self)
        NewTitles.check(self)
        Task { await NewEpisodes.shared.library(ownSeries, self) }
    }

    /// 片库上报里的片名一律用中文那份资料（后台控制台是中文的；英文界面里 metas 是英文的）
    func reportTitle(video name: String) -> String? { metaPair.zh[name]?.title ?? metas[name]?.title }
    func reportTitle(series s: Series) -> String? { seriesPair.zh[s.path]?.title ?? s.zh ?? seriesMetas[s.path]?.title ?? s.title }

    func refreshHeroes() async {
        guard let list = try? await APIClient.shared.heroes(), !list.isEmpty else { return }
        heroes = list
        DiskCache.save(list, "heroes.json")
        await resolveHeroes()
    }

    // MARK: 首页头图（只放拿到了无字背景 + 字标的，最多 5 部）

    /// 挑好的头图（resolveHeroes 填）
    private(set) var heroPicks: [HeroPick] = []
    /// 至少挑过一轮了：之前头图位置先占着，不先放一张不合格的再换掉
    private(set) var heroResolved = false
    @ObservationIgnored private var heroResolving = false

    /// 头图每一部的预告片（视频路径 → hls）：头图挑好以后去问（和详情页同一次 Apple TV 查询），问到的交给 TrailerCache 在后台下到本机
    private(set) var heroTrailers: [String: String] = [:]
    /// 这一轮头图是哪一个 6 小时（heroSlotNow）
    @ObservationIgnored private var heroSlot: Int?
    /// 这回打开 App 里试过、拿不到无字横图或字标的（不再算进头图池）
    @ObservationIgnored private var heroMisses: Set<String> = []
    @ObservationIgnored private var heroTimer: Task<Void, Never>?

    /// 一轮 6 小时，按钟点切（时间戳整除 21600：同一轮里重开 App 还是那几部）
    static let heroSlotLength: Double = 21_600
    static var heroSlotNow: Int { Int(Date().timeIntervalSince1970 / heroSlotLength) }

    /// 记在本机的轮换：这一轮挑了哪几部、之前几轮放过哪些（seen，放过的先不再上，池子快轮完了才清）、上一轮那几部（清的时候也躲开）
    private struct HeroRotation: Codable {
        var slot: Int
        var picks: [String]
        var seen: [String]
        var previous: [String]
    }

    private static let heroRotationKey = "hero-rotation.v1"

    /// 挑头图（用户要求「每 6 小时更新一次，从高分的影片池中随机挑选，按照年份排序，尽可能不要在轮换中出现相同的影片」）：
    /// 池子是 TMDB 评分 7 分以上的电影（不到 15 部就放宽到 6.5 分；Apple TV 头图池里的片子也在里面，用它带的素材），
    /// 每一部都要有无字的横图（Apple TV 无字背景 → TMDB 没有字的剧照）和字标（Apple → TMDB），两样缺一就不上。
    /// 每一轮（6 小时）按这一轮的编号当种子打乱，放过的往后排：先挑没放过的，再挑早先放过的，上一轮那几部排最后；
    /// 没放过的不到 5 部就把记录清掉（只留上一轮的照样躲开）。挑出 5 部按年份新的在前。
    /// 片名要先认出来（Apple TV 按英文名查），所以元数据到了以后才挑
    func resolveHeroes() async {
        guard metaReady, !heroResolving else { return }
        heroResolving = true
        defer { heroResolving = false }
        let slot = Self.heroSlotNow
        if DemoData.enabled {
            // 演示数据：合成的头图本来就是无字背景 + 字标（照旧按头图池的顺序，不轮换、不读写本机记录）
            var seen = Set<String>()
            var cands: [(video: Video, hero: Hero?)] = []
            for h in heroes { if let v = video(path: h.path), seen.insert(v.path).inserted { cands.append((v, h)) } }
            heroPicks = Array(cands.compactMap { c -> HeroPick? in
                guard let h = c.hero, let w = h.background, let l = h.logo else { return nil }
                return HeroPick(video: c.video, hero: h, wide: w, tall: h.poster, logo: l)
            }.prefix(5))
            heroResolved = true
            heroSlot = slot
            return
        }
        var heroArt: [String: Hero] = [:]
        for h in heroes where heroArt[h.path] == nil { heroArt[h.path] = h }

        // 池子：Apple TV 头图池里的片子 + 全片库电影（同一部片的几个版本只算一次），评分够、知道有字标的
        var keys = Set<String>()
        var all: [Video] = []
        for h in heroes { if let v = video(path: h.path), keys.insert(atvArtKey(v)).inserted { all.append(v) } }
        // 外接的不上头图：那台服务器可能没开着，头图一点就要放得出来
        for v in movies where !v.isExternal && keys.insert(atvArtKey(v)).inserted { all.append(v) }
        func rated(_ least: Double) -> [Video] {
            all.filter { v in
                guard !heroMisses.contains(v.path), let r = meta(v)?.rating, r >= least else { return false }
                return Self.nonEmpty(heroArt[v.path]?.logo) != nil || Self.nonEmpty(appleArt(v)?.logo) != nil
                    || Self.nonEmpty(meta(v)?.logo) != nil
            }
        }
        var pool = rated(7.0)
        if pool.count < 15 { pool = rated(6.5) }

        // 这一轮的记录：换了一轮，上一轮挑的记进「放过的」
        var rot = Self.loadHeroRotation() ?? HeroRotation(slot: slot, picks: [], seen: [], previous: [])
        if rot.slot != slot {
            rot = HeroRotation(slot: slot, picks: [], seen: rot.seen + rot.picks, previous: rot.picks)
        }
        let poolPaths = Set(pool.map(\.path))
        var seenSet = Set(rot.seen)
        let prevSet = Set(rot.previous)
        // 池子里没放过的不到 5 部：从头再轮（上一轮那几部照样躲开）
        if poolPaths.subtracting(seenSet).subtracting(prevSet).count < 5 {
            rot.seen = rot.previous
            seenSet = prevSet
        }

        // 候选顺序：这一轮已经挑好的（同一轮里重开 App 不变）→ 没放过的 → 早先放过的 → 上一轮的
        let shuffled = Self.shuffle(pool, seed: UInt32(truncatingIfNeeded: slot &* 7919 &+ 17))
        var order: [Video] = rot.picks.compactMap { p in pool.first { $0.path == p } ?? video(path: p) }
        order += shuffled.filter { !seenSet.contains($0.path) && !prevSet.contains($0.path) }
        order += shuffled.filter { seenSet.contains($0.path) && !prevSet.contains($0.path) }
        order += shuffled.filter { prevSet.contains($0.path) }
        // 池子里凑不够 5 部（池子太小、元数据还不全、素材拿不到）：照旧拿头图池和最新加入的补上，排在最后
        order += heroes.compactMap { video(path: $0.path) }
        order += newest
        var orderSeen = Set<String>()
        order = order.filter { orderSeen.insert($0.path).inserted }

        // 按顺序一批 8 部去拿素材，凑够 5 部就停（池子可能有上百部，不一口气全查）
        var picks: [HeroPick] = []
        var misses: [String] = []
        var i = 0
        while picks.count < 5 && i < order.count && i < 60 {
            let batch = Array(order[i..<min(i + 8, order.count)])
            i += batch.count
            let got = await withTaskGroup(of: (Int, HeroPick?).self) { g in
                for (j, v) in batch.enumerated() {
                    let h = heroArt[v.path]
                    g.addTask { (j, await self.heroPick(v, hero: h)) }
                }
                var out = [HeroPick?](repeating: nil, count: batch.count)
                for await (j, p) in g { out[j] = p }
                return out
            }
            for (j, p) in got.enumerated() {
                if let p { if picks.count < 5 { picks.append(p) } } else { misses.append(batch[j].path) }
            }
        }
        // 拿得到别的素材（网是通的）才把拿不到的记下来：断网时一部都拿不到，不能把整个池子都记成「没有」
        if !picks.isEmpty { heroMisses.formUnion(misses) }

        // 按年份排，新的在前（同一年的按挑出来的先后）
        var ranked: [(i: Int, p: HeroPick, y: Int)] = []
        for (n, p) in picks.enumerated() { ranked.append((n, p, p.hero?.year ?? year(p.video) ?? 0)) }
        ranked.sort { a, b in a.y != b.y ? a.y > b.y : a.i < b.i }
        picks = ranked.map { $0.p }

        // 片库还没取到（只有下载好的那几部）：不记这一轮，放过哪些的记录还要用
        if !picks.isEmpty, !ownVideos.isEmpty {
            rot.picks = picks.map(\.video.path)
            // 记录别越记越长：只留还在片库里的，最多 300 部
            let known = Set(ownVideos.map(\.path))
            rot.seen = Array(rot.seen.filter { known.contains($0) && !rot.picks.contains($0) }.suffix(300))
            Self.saveHeroRotation(rot)
        }
        if picks != heroPicks { heroPicks = picks }
        heroResolved = true
        heroSlot = slot
        scheduleHeroSlot()
        Perf.log("hero: slot \(slot), \(picks.count) picks from a pool of \(pool.count) (\(seenSet.count) shown recently)")
        let chosen = picks
        Task { await self.loadHeroTrailers(chosen) }
    }

    /// 换轮了（App 开着跨过了 6 小时的整点、或者从后台回来）：重新挑
    func heroSlotCheck() async {
        guard heroResolved, let s = heroSlot, s != Self.heroSlotNow else { return }
        await resolveHeroes()
    }

    /// 到下一轮的整点叫一次 heroSlotCheck（App 在后台时睡着的不算：回到前台时 HomeView 再叫一次）
    private func scheduleHeroSlot() {
        guard heroTimer == nil, !DemoData.enabled else { return }
        heroTimer = Task { [weak self] in
            while !Task.isCancelled {
                let now = Date().timeIntervalSince1970
                let len = AppModel.heroSlotLength
                let next = (floor(now / len) + 1) * len
                try? await Task.sleep(nanoseconds: UInt64(max(1, next - now + 2) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.heroSlotCheck()
            }
        }
    }

    /// 头图每一部的预告片：问到的交给 TrailerCache 在后台下到本机（只在 Wi-Fi、空闲时）；头图只放本机下好的那份
    private func loadHeroTrailers(_ picks: [HeroPick]) async {
        let found = await withTaskGroup(of: (String, String?).self, returning: [String: String].self) { g in
            for p in picks {
                let v = p.video
                g.addTask { (v.path, await self.trailers(for: v).first?.hls) }
            }
            var out: [String: String] = [:]
            for await (k, h) in g { if let h { out[k] = h } }
            return out
        }
        guard picks == heroPicks else { return }
        if found != heroTrailers { heroTrailers = found }
        TrailerCache.shared.wantHeroes(picks.compactMap { p in found[p.video.path].map { (key: p.video.path, hls: $0) } })
    }

    private static func loadHeroRotation() -> HeroRotation? {
        guard let data = UserDefaults.standard.data(forKey: heroRotationKey) else { return nil }
        return try? JSONDecoder().decode(HeroRotation.self, from: data)
    }

    private static func saveHeroRotation(_ r: HeroRotation) {
        if let data = try? JSONEncoder().encode(r) { UserDefaults.standard.set(data, forKey: heroRotationKey) }
    }

    /// 一部能不能上头图：无字横图 + 字标都拿到才算（Apple TV 素材表 → 这一部的 Apple TV 查询 → TMDB 全量结果）
    private func heroPick(_ v: Video, hero h: Hero?) async -> HeroPick? {
        let a = appleArt(v)
        var wide = Self.nonEmpty(a?.background)
        var logo = Self.nonEmpty(h?.logo) ?? Self.nonEmpty(a?.logo)
        var tall = Self.nonEmpty(h?.poster) ?? Self.nonEmpty(a?.tall)
        // 片名还没认出来就先不查（Apple TV 按英文名查；查不到会记成「没有」，等元数据到了再挑）
        if wide == nil || logo == nil || tall == nil, meta(v) != nil, let r = await atv(for: v) {
            wide = wide ?? Self.nonEmpty(r.background)
            logo = logo ?? Self.nonEmpty(r.logo)
            tall = tall ?? Self.nonEmpty(r.imageTall)
        }
        if wide == nil || logo == nil {
            let m = await fullMeta(for: v)
            wide = wide ?? Self.nonEmpty(m?.backdropClean)
            logo = logo ?? Self.nonEmpty(m?.logo)
        }
        guard let w = wide, let l = logo else { return nil }
        return HeroPick(video: v, hero: h, wide: AppleImage.sized(w, width: 1920) ?? w,
                        tall: tall.map { AppleImage.sized($0, width: 1290) ?? $0 }, logo: l)
    }

    /// 剧集的卡片滑到了：片库自己的问一次字标。外接的由 ExternalStore 一批批问，不一部部问
    func ensureCardMeta(_ s: Series) async { if !s.isExternal { await ensureSeriesMeta(s) } }

    /// 剧集的 TMDB（按剧集表认好的编号取，带字标 / 纯净海报 / 剧照）
    func ensureSeriesMeta(_ s: Series, force: Bool = false) async {
        if DemoData.enabled { return }
        // 外接的只按编号问（剧名、目录名不发出去）；没认出编号的就用那台服务器自己给的资料
        if s.isExternal, (s.tmdbId ?? 0) <= 0 { return }
        // 有没有按现在要的那种语言算：英文界面里只有中文那份的再问一次英文的（问到之前中文那份照样显示）
        let lang = ContentLanguage.current
        // 本机那份的编号和剧集表给的对不上（片库那边改认过）：也再问一次，这一次打开 App 只补问一回
        let known = seriesPair.has(s.path, english: lang != nil)
        let stale = known && s.tmdbId != nil && seriesPair.pick(s.path, english: lang != nil).map { $0.id != nil && $0.id != s.tmdbId } ?? false
        if !force, known, !(stale && seriesRecheck.insert(s.path).inserted) { return }
        if seriesInflight.contains(s.path) { return }
        seriesInflight.insert(s.path)
        defer { seriesInflight.remove(s.path) }
        let q = s.isExternal ? "" : s.en ?? s.zh ?? s.title ?? s.folder ?? ""
        if let m = try? await APIClient.shared.tmdb(query: q, year: s.isExternal ? nil : s.year, type: "tv", id: s.tmdbId, full: true, lang: lang) {
            seriesPair.put(m, for: s.path)
            let now = seriesPair.pick(s.path, english: ContentLanguage.current != nil)
            seriesMetas[s.path] = shelf.seriesMetas[s.path].map { ExternalShelf.merge($0, now) } ?? now
            if (seriesPair.zh.count + seriesPair.en.count) % 8 == 0 { saveSeriesMetas() }
        }
    }

    /// 文件夹页（网页版 enterFolder）：子文件夹与视频。演示数据里是合成的，不请求接口
    func folderContents(_ f: LibraryFolder) async throws -> (folders: [LibraryFolder], videos: [Video]) {
        if DemoData.enabled { return DemoData.folderContents(f, videos: videos) }
        let root = libraryRoot
        let rel = !root.isEmpty && f.path.lowercased().hasPrefix(root.lowercased()) ? String(f.path.dropFirst(root.count)) : f.path
        let r = try await APIClient.shared.list(path: rel)
        let subs = r.items.filter { $0.type == "folder" }.map { LibraryFolder(name: $0.name, path: $0.path) }
        let vids = r.items.filter { $0.type != "folder" && FileName.isVideo($0.name) }
            .map { Video(name: $0.name, path: $0.path, size: $0.size, modified: $0.modified, added: $0.added) }
        return (subs, vids)
    }

    /// 片库总表之外临时出现的文件（文件夹页）：没问过 TMDB 的补问一次，一批 80 个
    func ensureMetas(for list: [Video]) async {
        if DemoData.enabled { return }
        let lang = ContentLanguage.current
        let need = Array(Set(list.map(\.name).filter { !metaPair.has($0, english: lang != nil) && !hidden.contains($0) }))
        guard !need.isEmpty else { return }
        for start in stride(from: 0, to: need.count, by: 80) {
            let chunk = Array(need[start..<min(start + 80, need.count)])
            if let r = try? await APIClient.shared.metaBatch(chunk, lang: lang) { apply([r]) }
        }
    }

    /// 电影详情：全量结果（字标、演员、纯净海报）
    func fullMeta(for v: Video) async -> Meta? {
        if DemoData.enabled { return metas[v.name] }
        let lang = ContentLanguage.current
        if let hit = fullMetaCache[v.metaKey], hit.lang == lang { return hit }
        if v.isExternal {
            // 外接的只按编号问；没有编号的就是那台服务器自己给的那份
            guard let base = meta(v), let id = base.id, id > 0,
                  let found = try? await APIClient.shared.tmdb(query: "", year: nil, type: "movie", id: id, full: true, lang: lang)
            else { return fullMetaCache[v.path] ?? OfflineKit.shared.full(v.path) ?? meta(v) }
            let m = ExternalShelf.merge(base, found)
            fullMetaCache[v.path] = m
            return m
        }
        if let m = try? await APIClient.shared.metaBatch([v.name], full: true, lang: lang), let hit = m[v.name], let meta = hit {
            fullMetaCache[v.name] = meta
            return meta
        }
        // 没问成：另一种语言问到过的那份（演员、剧照都有，只是语言不对）比简要结果强
        return fullMetaCache[v.name] ?? OfflineKit.shared.full(v.path) ?? metas[v.name]
    }

    /// 全量结果（演员、剧照、字标）记在内存里：资料库一章章滑过去、来回看详情页，不再重复问。
    /// 一部记一份，是哪种语言的看它自己的记号（lang）：换了界面语言再问一次、换上
    @ObservationIgnored private var fullMetaCache: [String: Meta] = [:]

    // MARK: 「首选音轨 · 自然」：原声语种

    /// 这一部的原声语种：先看详情页取过的全量结果，再看片库的简要结果（剧集看剧集的结果），TMDB 给了原始语言的那份优先。
    /// settled = 是 TMDB 给的原始语言；不是（按原名猜的、或者不知道：老 Worker、存在本机的旧结果）就值得重新问一次
    /// key：Video.metaKey（片库自己的是文件名，外接的是路径）
    func audioOrigin(name key: String, seriesPath: String?) -> (origin: TrackPrefs.Origin?, settled: Bool) {
        let found: [Meta?] = seriesPath.map { [seriesMetas[$0]] } ?? [fullMetaCache[key], metas[key] ?? guestMetas[key]]
        for m in found { if let o = TrackPrefs.origin(of: m), o.fromTMDB { return (o, true) } }
        for m in found { if let o = TrackPrefs.origin(of: m) { return (o, false) } }
        return (nil, false)
    }

    /// 手上没有 TMDB 原始语言时重新问一次（电影问全量结果，剧集强制重取；这回打开 App 每部只问一次），问完再算
    func refreshAudioOrigin(name: String, seriesPath: String?) async -> TrackPrefs.Origin? {
        if !DemoData.enabled, originAsked.insert(seriesPath ?? name).inserted {
            if let sp = seriesPath {
                if let s = season(path: sp) { await ensureSeriesMeta(s, force: true) }
            } else if ExternalPath.isExternal(name) {
                if let v = video(path: name) { _ = await fullMeta(for: v) }
            } else if let r = try? await APIClient.shared.metaBatch([name], full: true, lang: ContentLanguage.current), let hit = r[name], let meta = hit {
                fullMetaCache[name] = meta
            }
        }
        return audioOrigin(name: name, seriesPath: seriesPath).origin
    }

    /// 这回打开 App 已经为「自然」重新问过的（电影的文件名 / 剧集的目录）
    @ObservationIgnored private var originAsked: Set<String> = []

    // MARK: 取用

    func meta(_ v: Video) -> Meta? { metas[v.metaKey] ?? (v.isExternal ? guestMetas[v.path] ?? OfflineKit.shared.meta(v.path) : nil) }

    /// 给人看的片名（跟界面语言走：英文界面优先英文片名）
    func title(_ v: Video) -> String {
        if let t = meta(v)?.displayTitle, !t.isEmpty { return t }
        return FileName.title(v.name)
    }

    /// 服务器给的中文片名，和界面语言无关。存进观看记录、发给一起看的人的用这个：老版本、别的设备、别人那边认的都是它
    func rawTitle(_ v: Video) -> String {
        if let t = meta(v)?.title, !t.isEmpty { return t }
        return FileName.title(v.name)
    }

    /// 要存下来、发出去的片名：按路径在片库里找到那一部，用它的中文名；找不到用给的那个
    func storedTitle(path: String, seriesPath: String?, fallback: String) -> String {
        if let sp = seriesPath {
            if let s = season(path: sp) { return seriesMetas[sp]?.title ?? s.name }
        } else if let v = video(path: path) {
            return rawTitle(v)
        }
        return fallback
    }

    /// 反过来：存下来的、别人发来的片名换成现在界面语言的。片库里找不到（被移走了、对方的片库不一样）用给的那个
    func displayTitle(path: String, seriesPath: String?, fallback: String) -> String {
        if let sp = seriesPath {
            if let s = season(path: sp) { return s.displayTitle(seriesMetas[sp]) }
        } else if let v = video(path: path) {
            return title(v)
        }
        return fallback
    }

    /// 「继续观看」里那一条给人看的片名
    func displayTitle(_ e: WatchEntry) -> String {
        displayTitle(path: e.path, seriesPath: e.seriesPath, fallback: e.title)
    }

    func year(_ v: Video) -> Int? {
        if let y = meta(v)?.year, let n = Int(y.prefix(4)) { return n }
        return FileName.year(v.name)
    }

    /// 按路径找一部：主页「想看」「继续观看」每次重画都要对片库找一遍，以前每次都从头翻几千部。
    /// 按路径建一张索引，片库换了才重建（没换时两份共用一块存储，比一下是 O(1)）；同一路径有几项时和以前一样取第一项
    func video(path: String) -> Video? {
        let list = videos
        if list != indexedVideos {
            var idx: [String: Int] = [:]
            idx.reserveCapacity(list.count)
            for (i, v) in list.enumerated() where idx[v.path] == nil { idx[v.path] = i }
            pathIndex = idx
            indexedVideos = list
        }
        guard let i = pathIndex[path], i < list.count else { return nil }
        return list[i]
    }

    @ObservationIgnored private var indexedVideos: [Video] = []
    @ObservationIgnored private var pathIndex: [String: Int] = [:]

    /// 小组件、通知、分享来的链接（cuven://movie/…、cuven://series/…）：找到这一部就推进它的详情页；还说不准有没有的先记着
    func openLink(_ url: URL) {
        guard let t = DeepLink.parse(url) else { return }
        dropLink()
        linkSought = nil
        pendingLink = t
        retryPendingLink()
    }

    private func dropLink() {
        pendingLink = nil
        linkSeek?.cancel()
        linkSeek = nil
    }

    /// 片库载入了、用户自己服务器上的并进来了：记着的链接再找一次。都看过了还没有，才说找不到
    func retryPendingLink() {
        guard let t = pendingLink else { return }
        let path = usedPath(t), store = ExternalStore.shared
        if let r: Route = t.series ? resolveSeriesLink(t, path).map({ .series($0) }) : resolveLink(t, path).map({ .movie($0) }) {
            dropLink()
            openRequest = r
            return
        }
        // 还没登录的等登录；片库自己的还没到的接着等（知道是用户服务器上的不用等它）
        guard DemoData.enabled || store.user != nil, ExternalPath.isExternal(path) || !isLoading(t) else { return }
        // 用户自己服务器上的：存着的清单过一会儿才读得进来，大的服务器上多半的影片也不在清单里。去问一遍，最多等 12 秒：
        // 再久人已经在看别的了，不能忽然把他带走
        if !store.servers.isEmpty, linkSought != store.user {
            guard linkSeek == nil else { return }
            linkSeek = Task { [weak self] in
                _ = try? await ExternalStore.first(Task { await store.seek(path, film: t.series ? nil : t.tmdbID) }, within: 12)
                guard let self, !Task.isCancelled else { return }
                self.linkSeek = nil
                self.linkSought = store.user
                self.retryPendingLink()
            }
            return
        }
        dropLink()
        linkMissing = true
    }

    /// 片库自己的那份还没到（只有用户服务器上的也算没到）：这时候说不准有没有
    private func isLoading(_ t: DeepLink.Target) -> Bool {
        if DemoData.enabled { return t.series ? series.isEmpty : movies.isEmpty }
        return t.series ? ownSeries.isEmpty && !seriesFetched : movies.isEmpty || ownVideos.isEmpty && !libraryFetched
    }

    /// 链接里只有路径的编号，倒推不回去：小组件上的、在看的、想看的、下载了的、交给系统搜索的里面有没有它。
    /// 片库里一时没有这一部时（清单还没读好、剧还没点开过）才用得着
    private func usedPath(_ t: DeepLink.Target) -> String? {
        guard let id = t.pathID else { return nil }
        // 下载了的：编号是下载那时的，文件后来挪过也认
        if let p = Precache.shared.items[id]?.path { return p }
        var all = WidgetExport.shared.paths + watchlist.items.map(\.key)
        for e in playback.entries.values { all.append(e.seriesPath ?? e.path) }
        for i in Precache.shared.items.values { if let s = i.series { all.append(s) } }
        all += all.compactMap { ExternalPath.tv($0) }.map { ExternalPath.show($0.server, $0.show) }
        return all.first { PrecacheFiles.id(for: $0) == id } ?? ExternalSeenFilms.shared.path(of: id)
    }

    private func resolveSeriesLink(_ t: DeepLink.Target, _ path: String?) -> Series? {
        guard let id = t.pathID else { return nil }
        func isIt(_ p: String) -> Bool { PrecacheFiles.id(for: p) == id }
        // 片库里有同一季的，用户服务器上的那一季不另出一张卡，照样打开它
        if let s = series.first(where: { isIt($0.path) }) ?? shelf.series.first(where: { isIt($0.path) }) { return s }
        if let path, let s = season(path: path) ?? ExternalPath.tv(path).flatMap({ season(ofShow: ExternalPath.show($0.server, $0.show)) }) { return s }
        // 整部剧的那张卡，点开过以后换成了一季一季的；链接说的是某一季、这里还没点开过的反过来
        for s in shelf.series {
            guard let x = ExternalPath.tv(s.path) else { continue }
            let show = ExternalPath.show(x.server, x.show)
            if isIt(show) || s.isWhole && (0...60).contains(where: { isIt(ExternalPath.season(x.server, x.show, $0)) }) { return season(ofShow: show) }
        }
        return nil
    }

    private func resolveLink(_ t: DeepLink.Target, _ path: String?) -> Video? {
        if let id = t.tmdbID, let v = movies.first(where: { meta($0)?.id == id }) { return v }
        if let p = t.pathID, let v = videos.first(where: { PrecacheFiles.id(for: $0.path) == p }) { return v }
        guard let path else { return nil }
        if let v = video(path: path) { return v }
        // 用户服务器上的一部片，链接说的那个版本没有了：还是这一部
        guard ExternalPath.isExternal(path) else { return nil }
        let film = String(path.prefix { $0 != "~" })
        return video(path: film) ?? videos.first { $0.path.hasPrefix(film + "~") }
    }

    /// 派生清单按 dataVersion 缓存。先读一下 videos / metas：调用它的视图照样会跟着这两样刷新
    private func derive() {
        _ = videos.count
        _ = metas.count
        guard derivedVersion != dataVersion else { return }
        derivedVersion = dataVersion
        let t0 = Date()
        // 能显示的电影：有 TMDB、有海报。同一部片（同一个 TMDB 编号）有几个文件时只放规格最高的那一个
        // （用户要求「有重复影片时自动隐藏，仅展示较高规格」：分辨率 → 动态范围 → 音轨 → REMUX → 文件大；都一样的留最新入库的）。
        // 排在这部片最新入库的那个文件的位置上（「最新加入」的先后不跟着变）；别的版本在详情页里照样找得到（versions）
        // 片库里有的，外接的那几份只在它的详情页里当别的版本：卡片、先后都照片库的来
        let owned: Set<Int> = shelf.videos.isEmpty ? [] : Set(ownVideos.compactMap { v -> Int? in
            guard let m = metas[v.name], m.hasArt, m.type != "tv" else { return nil }
            return m.id
        })
        var slot: [Int: Int] = [:]
        var out: [Video] = []
        for v in videos {
            // 外接的没有海报也放（用户自己的片子，不能不见了）
            guard let m = metas[v.metaKey], m.hasArt || v.isExternal, m.type != "tv", !m.isClip else { continue }
            if v.isExternal, m.id.map({ owned.contains($0) }) ?? (shelf.lead[v.path] != nil) { continue }
            if let id = m.id {
                if let i = slot[id] {
                    if Self.higherSpec(v, than: out[i]) { out[i] = v }
                    continue
                }
                slot[id] = out.count
            }
            out.append(v)
        }
        cachedMovies = out
        cachedSlots = slot
        var by: [Int: [Video]] = [:]
        for v in out { if let y = year(v) { by[y, default: []].append(v) } }
        cachedYearGroups = by.keys.sorted(by: >).map { ($0, by[$0]!) }
        Perf.log("derive: \(out.count) movies, \(by.count) years in \(Perf.ms(since: t0)) ms")
    }

    var movies: [Video] {
        derive()
        return cachedMovies
    }

    /// 同一部片的两个文件比规格：a 比 b 高才换（一样高的不换：留着先排到的、最新入库的那个）
    nonisolated static func higherSpec(_ a: Video, than b: Video) -> Bool {
        let ra = specRank(a.name), rb = specRank(b.name)
        if ra != rb { return ra > rb }
        return (a.size ?? 0) > (b.size ?? 0)
    }

    nonisolated static func specRank(_ name: String) -> Int {
        MediaSpec(name: name).rank + (name.localizedCaseInsensitiveContains("remux") ? 1 : 0)
    }

    /// 同一部片的所有文件（4K / 1080p 等不同版本）
    func versions(of v: Video) -> [Video] {
        guard let id = meta(v)?.id else {
            // 没认出来的外接影片：同一部的几份是一起记着的
            guard v.isExternal else { return [v] }
            let lead = shelf.lead[v.path] ?? v.path
            let all = shelf.videos.filter { $0.path == lead || shelf.lead[$0.path] == lead }
            return all.isEmpty ? [v] : all
        }
        let all = videos.filter { metas[$0.metaKey]?.id == id }
        return all.isEmpty ? [v] : all
    }

    var newest: [Video] { Array(movies.prefix(15)) }

    /// 去 Apple TV 找这部片：拿英文名（或原名）搜，片名要对得上、年份差一年以内才算同一部（免得是同名的别的片）。
    /// 预告片和官方素材（无字背景、竖版全屏图、字标）都从这一次里来；结果记在内存里，一部只问一次
    func atv(for v: Video) async -> AtvLookup? {
        if DemoData.enabled { return nil }
        if let hit = atvCache[v.path] { return hit }
        let m = meta(v)
        // 外接的：片名是 TMDB 给的才去问，用户服务器上自己写的名字不发出去
        if v.isExternal, (m?.id ?? 0) <= 0 { return nil }
        let (r, transient) = await atvFetch(names: [m?.en, m?.originalTitle], year: year(v), type: "Movie")
        // 网络断了 / 后端出错：这次算没有，但不记下来（下次再问）；确定没有（404、对不上）才记
        if !transient { atvCache[v.path] = .some(r) }
        return r
    }

    /// 这一部（电影或剧集，按路径）的 Apple TV 这次打开 App 里已经问过了：.some(nil) 是问过、没有；nil 是还没问
    func atvCached(path: String) -> AtvLookup?? { atvCache[path] }

    // MARK: 资料库：只放有预告片的电影（Apple TV 上的公开预告，和详情页同一次查询）

    /// path → 有没有预告片。查过的存在本地（trailer-index.json）：有的 30 天、没有的 7 天后再查一次
    private(set) var trailerKnown: [String: Bool] = [:]
    @ObservationIgnored private var trailerStamps: [String: Double] = [:]
    /// 正在后台查（资料库空着的时候显示转圈）
    private(set) var trailerScanning = false
    /// 全片库都查过一轮了（本地记着的那份已经覆盖全片库，也算）：资料库这时开始首尾相接地循环；
    /// 之后再查到新入库的，按顺序插进去，不会把整个资料库清空重来
    private(set) var trailerScanDone = false
    /// 上一轮查到一半连着出错（断网、后端出错），停下了：资料库空着的话要说清楚、给一颗重试
    private(set) var trailerScanFailed = false

    /// 资料库的顺序（网页版 lib-showcase 的 sortOrder）：上映新的在前；同一天按入库时间；再按片名。
    /// 按 dataVersion 缓存（资料库每换一章都要读一次，全片库排一遍不便宜）
    /// 外接的不算：全片库一部部去问一遍 Apple TV，用户自己那几千部不跟着问（点开详情页时照样有预告片）
    var showcaseOrder: [Video] {
        let list = movies.filter { !$0.isExternal }
        if showcaseOrderVersion == dataVersion { return showcaseOrderCache }
        let sorted = list.sorted { a, b in
            let ra = releaseKey(a), rb = releaseKey(b)
            if ra != rb { return ra > rb }
            if a.addedKey != b.addedKey { return a.addedKey > b.addedKey }
            return title(a).localizedCompare(title(b)) == .orderedAscending
        }
        showcaseOrderCache = sorted
        showcaseOrderVersion = dataVersion
        return sorted
    }

    @ObservationIgnored private var showcaseOrderCache: [Video] = []
    @ObservationIgnored private var showcaseOrderVersion = -1

    // MARK: 片段合集（主页「探索片段合集」那一排、刷视频式浏览：ClipCollections.swift）

    /// 一个片段合集里的片子（ClipCollections.swift）。两层缓存：
    /// · 哪几部（认迪士尼 / 漫威 / DC 要把片名过一遍）：片库、剧集、剧集资料变了才重算；
    /// · 排序（查到有预告片的在前）：预告片索引一变就重排，只是分三档，便宜
    func clipEntries(_ c: ClipCollection) -> [HomeEntry] {
        let list = movies
        let membersKey = "\(dataVersion)-\(series.count)-\(seriesMetas.count)"
        if clipMembersKey != membersKey {
            clipMembers = [:]
            clipOrdered = [:]
            clipMembersKey = membersKey
        }
        let tier = trailerKnown.count
        if clipOrderedTier != tier {
            clipOrdered = [:]
            clipOrderedTier = tier
        }
        if let hit = clipOrdered[c] { return hit }
        let members: [HomeEntry]
        if let m = clipMembers[c] {
            members = m
        } else {
            // 同一部剧的几季 / 两份只出一张（用户反馈重复影片）；这一层有缓存，片库变了才重算
            members = uniqueShows(ClipCollection.members(c, model: self, movies: list))
            clipMembers[c] = members
        }
        let out = ClipCollection.ordered(members, model: self)
        clipOrdered[c] = out
        return out
    }

    @ObservationIgnored private var clipMembers: [ClipCollection: [HomeEntry]] = [:]
    @ObservationIgnored private var clipMembersKey = ""
    @ObservationIgnored private var clipOrdered: [ClipCollection: [HomeEntry]] = [:]
    @ObservationIgnored private var clipOrderedTier = -1

    private func releaseKey(_ v: Video) -> String {
        if let d = meta(v)?.releaseDate, !d.isEmpty { return d }
        if let y = year(v) { return String(y) + "-07-01" }
        return ""
    }

    /// 资料库里放的：按顺序，只要查到有预告片的。
    /// 第一轮还在查的时候，还没查到的那一部后面先不放——查到了再往后接，不会插进已经滑过的位置；
    /// 一轮查完以后，这次没问成的先跳过（下次再问）
    var showcaseMovies: [Video] {
        let order = showcaseOrder, known = trailerKnown, done = trailerScanDone
        // 探索每次重画都要读一遍（exploreMovies 先算它才看自己的缓存）：片库、预告片索引、查没查完都没变就给上次的
        if let c = showcaseMoviesCache, c.version == showcaseOrderVersion, c.done == done, c.known == known { return c.list }
        var out: [Video] = []
        for v in order {
            guard let has = known[v.path] else {
                if done { continue } else { break }
            }
            if has { out.append(v) }
        }
        showcaseMoviesCache = (showcaseOrderVersion, done, known, out)
        return out
    }

    @ObservationIgnored private var showcaseMoviesCache: (version: Int, done: Bool, known: [String: Bool], list: [Video])?

    // MARK: 探索（标签栏第二格，以前叫「资料库」）的顺序

    /// 这一轮探索的种子（用户要求「每次打开都不一样，像 Netflix 一样」）：每次启动换一个；
    /// 回到前台隔了 30 分钟以上换一个；在「探索」上再点一下「探索」也换。同一轮里顺序不变（切到别的标签再回来，还在原来那一部）
    private(set) var exploreSeed = UInt64.random(in: 1...UInt64.max)
    @ObservationIgnored private var exploreAwayAt: Date?
    @ObservationIgnored private var exploreCache: (key: String, list: [Video])?

    func reshuffleExplore() {
        exploreSeed = UInt64.random(in: 1...UInt64.max)
    }

    /// App 进后台 / 回到前台（RootView 的 scenePhase）：离开超过 30 分钟就换一轮
    func exploreScene(active: Bool) {
        if active {
            if let t = exploreAwayAt, Date().timeIntervalSince(t) > 30 * 60 { reshuffleExplore() }
            exploreAwayAt = nil
        } else if exploreAwayAt == nil {
            exploreAwayAt = Date()
        }
    }

    /// 探索里放的：有预告片的电影（showcaseMovies），按这一轮的种子加权随机排（ExploreOrder）：
    /// 分高、值得一看的大概率在前，年份混着来，同一类型、同一年不连着出
    var exploreMovies: [Video] {
        let base = showcaseMovies
        let key = "\(exploreSeed)-\(dataVersion)-\(base.count)-\(watchlist.items.count)-\(metas.count)"
        if let c = exploreCache, c.key == key { return c.list }
        let list = ExploreOrder.order(base, seed: exploreSeed, score: { exploreScore($0) },
                                      genre: { meta($0)?.genreNames?.first }, year: { year($0) })
        exploreCache = (key, list)
        return list
    }

    /// 值不值得先看：TMDB 评分为主（没有评分的按 6.5 算）；7.5 分以上（高分）再加一点，近两年上映的加一点，
    /// 在「想看」里的加一点；看了一部分的（主页「继续观看」里已经有）往后放一点
    private func exploreScore(_ v: Video) -> Double {
        var s = meta(v)?.rating.flatMap { $0 > 0 ? $0 : nil } ?? 6.5
        if s >= 7.5 { s += 0.6 }
        if let y = year(v), y >= FilmYears.current() - 1 { s += 0.4 }
        if watchlist.contains(v.path) { s += 0.5 }
        if let e = playback.entry(v.path), e.fraction > 0.03 { s -= 0.8 }
        return s
    }

    /// 后台按资料库的顺序一部一部查有没有预告片（4 部一起），边查边放出来
    func scanTrailers() async {
        if trailerScanning { return }
        if DemoData.enabled {
            // 演示数据不连网：都当有（画幅停在合成的剧照上，慢推镜）
            for v in movies { trailerKnown[v.path] = true }
            trailerScanDone = true
            return
        }
        let order = showcaseOrder
        // 片库还没载入：没什么可查的，也不算查完（不然资料库会拿半截清单开始循环）
        guard !order.isEmpty else { return }
        trailerScanning = true
        trailerScanFailed = false
        defer { trailerScanning = false }
        // 本地记着的那份已经覆盖全片库（有的过期了也先照用，后台再问）：资料库直接按它放
        if order.allSatisfy({ trailerKnown[$0.path] != nil }) { trailerScanDone = true }
        let now = Date().timeIntervalSince1970
        let todo = order.filter { v in
            guard let has = trailerKnown[v.path], let t = trailerStamps[v.path] else { return true }
            return now - t > (has ? 30 : 7) * 86_400
        }
        var i = 0, streak = 0
        while i < todo.count {
            let chunk = Array(todo[i..<min(i + 4, todo.count)])
            let results = await withTaskGroup(of: (String, Bool?).self) { g in
                for v in chunk { g.addTask { (v.path, await self.trailerProbe(v)) } }
                var r: [(String, Bool?)] = []
                for await x in g { r.append(x) }
                return r
            }
            let stamp = Date().timeIntervalSince1970
            for (p, has) in results {
                guard let has else { streak += 1; continue }
                if trailerKnown[p] != has { trailerKnown[p] = has }
                trailerStamps[p] = stamp
                streak = 0
            }
            i += chunk.count
            if i % 24 == 0 { saveTrailerIndex() }
            // 连着出错（断网、后端出错）：先停，下次打开资料库 / 刷新再接着查
            if streak >= 8 || Task.isCancelled { break }
        }
        saveTrailerIndex()
        // 被取消的（App 退出这一轮）不算出错，也不算查完
        if Task.isCancelled { return }
        trailerScanFailed = streak >= 8
        if trailerScanFailed { resumeWhenReconnected() }
        trailerScanDone = true
        Perf.log("trailers: \(trailerKnown.values.filter { $0 }.count) of \(trailerKnown.count) movies have one")
    }

    /// 这部有没有预告片：nil = 这次没问成（网络 / 后端出错），下次再问
    private func trailerProbe(_ v: Video) async -> Bool? {
        if v.isExternal { return false }
        if let hit = atvCache[v.path] { return !Self.playable(hit?.trailers).isEmpty }
        let m = meta(v)
        let (r, transient) = await atvFetch(names: [m?.en, m?.originalTitle], year: year(v), type: "Movie")
        if transient { return nil }
        atvCache[v.path] = .some(r)
        return !Self.playable(r?.trailers).isEmpty
    }

    static func playable(_ t: [Trailer]?) -> [Trailer] {
        (t ?? []).filter { !$0.hls.isEmpty && !$0.hls.contains("/subscription/") }
    }

    private func saveTrailerIndex() {
        DiskCache.save(TrailerIndex(known: trailerKnown, stamps: trailerStamps), "trailer-index.json")
    }

    /// 剧集：同样按英文名找，类型要是 Show。那边写的是首播那一年，自己服务器上的一季写的是这一季的
    func atv(for s: Series) async -> AtvLookup? {
        if DemoData.enabled { return nil }
        if let hit = atvCache[s.path] { return hit }
        let m = seriesMetas[s.path]
        if s.isExternal, (m?.id ?? 0) <= 0 { return nil }
        let (r, transient) = await atvFetch(names: [s.isExternal ? nil : s.en, m?.en, m?.originalTitle], year: (s.isExternal ? m?.year.flatMap { Int($0.prefix(4)) } : nil) ?? Int(s.year ?? "") ?? m?.year.flatMap { Int($0.prefix(4)) }, type: "Show")
        // 和电影一样：网络断了 / 后端出错只算这次没有，不记下来（以前也记成「没有」，这回打开 App 这部剧就再也没有预告片）
        if !transient { atvCache[s.path] = .some(r) }
        return r
    }

    /// 同上，另外说清楚「没有」是确定的（404、对不上）还是这次没问成（transient：网络断了、后端出错）
    private func atvFetch(names: [String?], year: Int?, type: String) async -> (AtvLookup?, transient: Bool) {
        let latin = names.compactMap { $0 }
            .first { !$0.isEmpty && $0.range(of: "\\p{Han}", options: .regularExpression) == nil }
        guard let name = latin else { return (nil, false) }
        let r: AtvLookup
        do { r = try await APIClient.shared.atvLookup(title: name) }
        catch APIError.http(let code, _) where code == 404 { return (nil, false) }
        catch { return (nil, true) }
        return (atvValidate(r, name: name, year: year, type: type), false)
    }

    private func atvValidate(_ r: AtvLookup, name: String, year: Int?, type: String) -> AtvLookup? {
        if let t = r.type, t != type { return nil }
        if let y = year, let ry = r.year, abs(y - ry) > 1 { return nil }
        // 搜索层同名的优先，没有同名就给排序第一条：片名得对得上才敢用它的图
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let a = norm(name), b = norm(r.title ?? "")
        guard !a.isEmpty, !b.isEmpty, a == b || ((a.hasPrefix(b) || b.hasPrefix(a)) && year != nil && r.year == year) else { return nil }
        Perf.log("atv: matched (trailers \(r.trailers?.count ?? 0), tall \(r.imageTall != nil), bg \(r.background != nil))")
        return r
    }

    /// 资料库展映的预告片：Apple TV 上这部片的公开预告（订阅才看得了的花絮不要）
    func trailers(for v: Video) async -> [Trailer] {
        if DemoData.enabled { return DemoData.trailers(for: v) }
        guard let r = await atv(for: v) else { return [] }
        return Self.playable(r.trailers)
    }

    // MARK: 全片库的 Apple TV 素材（Apple TV 优先，TMDB 兜底）

    /// 素材表的键：认出了 TMDB 编号的按编号（同一部片的 4K / 1080p 等版本共用一份），没认出的按文件路径
    func atvArtKey(_ v: Video) -> String {
        if let id = meta(v)?.id { return "m\(id)" }
        return v.path
    }

    /// 这部电影在 Apple TV 上的素材（还没问到 / Apple TV 上没有就是 nil）
    func appleArt(_ v: Video) -> AtvArt? { atvArtIndex[atvArtKey(v)] }

    /// 去 Apple TV 对全片库的电影：片名、年份齐了以后在后台跑，一批 100 部；
    /// 后端每次有预算，问不完的放在 pending 里，过一秒接着问。对上的、没有的都记在本地：
    /// 没有的过 3 天再问，对上的 14 天后刷新一次（Apple 换图）。后端还没这个接口（404）就这次打开不再问
    func loadAtvArt() async {
        if DemoData.enabled || atvArtUnavailable || atvArtLoading { return }
        atvArtLoading = true
        defer { atvArtLoading = false }
        let now = Date().timeIntervalSince1970
        let missTTL: Double = 3 * 86_400, refreshAfter: Double = 14 * 86_400

        // 先问首页上看得见的（今日推荐、最新加入），再按入库新旧问其余的；没问过的在前，要刷新的在后
        var fresh: [AtvArtQuery] = [], stale: [AtvArtQuery] = []
        var seen = Set<String>(), outside = 0
        for v in todayPicks + movies {
            let k = atvArtKey(v)
            guard seen.insert(k).inserted else { continue }
            if v.isExternal {
                // 用户自己服务器上的：认出了是 TMDB 上哪一部的才问，只问最新的这些（一台 WebDAV 可能有几千部）
                guard outside < 120, (meta(v)?.id ?? 0) > 0 else { continue }
                outside += 1
            }
            if let t = atvArtMisses[k], now - t < missTTL { continue }
            let known = atvArtIndex[k] != nil
            if known, let t = atvArtStamps[k], now - t < refreshAfter { continue }
            guard let q = atvArtQuery(v, key: k) else { continue }
            if known { stale.append(q) } else { fresh.append(q) }
        }
        var queue = fresh + stale
        guard !queue.isEmpty else { return }
        Perf.log("atv-art: asking for \(queue.count) movies (\(fresh.count) new)")

        // 结果攒在副本上，隔几轮才写回一次：看着这张表的视图（首页每一张卡）不至于每秒都重画。
        // 第一轮马上写回——那一批就是首页上看得见的几部
        var index = atvArtIndex
        func publish() { if index != atvArtIndex { atvArtIndex = index } }
        var rounds = 0, stalls = 0
        while !queue.isEmpty && rounds < 40 {
            rounds += 1
            let batch = Array(queue.prefix(100))
            let resp: AtvArtResponse
            do {
                resp = try await APIClient.shared.atvArt(batch)
            } catch is APIClient.AtvArtUnavailable {
                atvArtUnavailable = true
                Perf.log("atv-art: endpoint not deployed, TMDB art only")
                break
            } catch {
                resumeWhenReconnected()
                break      // 网络断了：网回来了（或者下次刷新）再接着问
            }
            let pending = Set(resp.pending)
            let stamp = Date().timeIntervalSince1970
            for q in batch where !pending.contains(q.k) {
                if let art = resp.items[q.k] {
                    index[q.k] = art
                    atvArtStamps[q.k] = stamp
                    atvArtMisses[q.k] = nil
                } else if index[q.k] == nil {
                    atvArtMisses[q.k] = stamp            // Apple TV 上没有：过 3 天再问
                } else {
                    atvArtStamps[q.k] = stamp            // 以前对上过、这次没回：留着旧的，过 14 天再刷新
                }
            }
            if rounds == 1 || rounds % 4 == 0 { publish() }
            let done = batch.count - pending.count
            queue = batch.filter { pending.contains($0.k) } + Array(queue.dropFirst(batch.count))
            if rounds % 8 == 0 { saveAtvArt() }
            if done == 0 {
                stalls += 1
                if stalls >= 2 { break }        // 后端这会儿一部也问不动：下次再来
            } else {
                stalls = 0
            }
            if !pending.isEmpty { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        publish()
        saveAtvArt()
        Perf.log("atv-art: \(atvArtIndex.count) matched, \(atvArtMisses.count) not on Apple TV, \(queue.count) left after \(rounds) rounds")
    }

    /// 问一部用的片名：TMDB 的英文名、原名、文件名里的片名，只留拉丁字母的（Apple TV 美区目录按英文名搜），最多三个
    private func atvArtQuery(_ v: Video, key: String) -> AtvArtQuery? {
        // 用户自己服务器上的：文件名、那台服务器写的片名都不发，只用 TMDB 上的（还没问到就先不问）
        let m = v.isExternal ? meta(v)?.id.flatMap { ExternalStore.shared.book.meta(.movie, $0, english: false) } : meta(v)
        var names: [String] = []
        for raw in [m?.en, m?.originalTitle, v.isExternal ? nil : FileName.title(v.name)] {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty,
                  s.range(of: "\\p{Han}", options: .regularExpression) == nil,
                  s.range(of: "[A-Za-z]", options: .regularExpression) != nil,
                  !names.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) else { continue }
            names.append(s)
            if names.count == 3 { break }
        }
        guard !names.isEmpty else { return nil }
        return AtvArtQuery(k: key, t: names, y: year(v))
    }

    private func saveAtvArt() {
        DiskCache.save(AtvArtCache(items: atvArtIndex, stamps: atvArtStamps, misses: atvArtMisses), "atv-art.json")
    }

    /// 海报卡（2:3）：纯净画面 + 字标优先（卡下不写片名，画面自己说明是哪一部：T20）——
    /// Apple 无字的竖版主视觉 + 字标 → TMDB 纯净海报 + 字标 → Apple 印着片名的海报 → TMDB 海报（印着片名）。
    /// 字标先用 Apple 的、没有再用 TMDB 的；两样都没有就用印着片名的那张，免得卡上一个字都没有、认不出是哪一部。
    /// bare：没有字标，画面上也没有片名（或者根本没有画面）：卡上写出片名。
    /// width 是卡宽（点）：Apple 的图按 点 × 3 要像素（F62），TMDB 的取 w342 / w500
    func posterArt(_ v: Video, width: CGFloat = 0) -> (url: URL?, logo: URL?, bare: Bool) {
        let m = meta(v)
        let a = appleArt(v)
        let px = width > 0 ? Int(min(1200, max(342, width * 3)).rounded()) : 0
        let size = width * 3 > 342 ? "w500" : "w342"
        let logo = (Self.nonEmpty(a?.logo) ?? Self.nonEmpty(m?.logo)).flatMap { TMDBImage.url($0, "w500") }
        if let t = Self.nonEmpty(a?.tall), let logo { return (URL(string: AppleImage.sized(t, width: px) ?? t), logo, false) }
        if let c = Self.nonEmpty(m?.posterClean), let logo { return (TMDBImage.url(c, size), logo, false) }
        if let p = Self.nonEmpty(a?.poster) { return (URL(string: AppleImage.sized(p, width: px) ?? p), nil, false) }
        if v.isExternal, let c = Self.untitled(m) { return (TMDBImage.url(c, size), nil, true) }
        return (TMDBImage.url(m?.poster ?? m?.posterClean, size), nil, Self.isBare(m))
    }

    /// 用户服务器上的、问过了没有字标的：TMDB 的主海报印没印片名说不准（没有当地语言的海报时，给的常常是没有字的那张），
    /// 用确实没有字的那张，片名写上去。不然卡上什么字都没有，认不出是哪一部（用户真机 2026-12-23 IMG_4340）
    private static func untitled(_ m: Meta?) -> String? { m?.logoChecked == true && nonEmpty(m?.logo) == nil ? nonEmpty(m?.posterClean) : nil }

    /// 没有海报，或者主海报就是没有字的那张（TMDB 上没有当地语言的海报时，给的常常是它）
    private static func isBare(_ m: Meta?) -> Bool {
        guard let p = nonEmpty(m?.poster) else { return true }
        return nonEmpty(m?.posterClean).map { ($0 as NSString).lastPathComponent == (p as NSString).lastPathComponent } ?? false
    }

    /// 精选卡的画面：无字的竖版画面 + 字标，两样都有才算（和头图同一个门槛：没有字标、只有印着片名的海报的不上）。
    /// Apple TV 的竖版主视觉 → TMDB 纯净海报；卡大，要的图也大一档
    func featuredArt(_ v: Video, width: CGFloat = 0) -> (url: URL?, logo: URL?)? {
        let m = meta(v)
        let a = appleArt(v)
        guard let logo = (Self.nonEmpty(a?.logo) ?? Self.nonEmpty(m?.logo)).flatMap({ TMDBImage.url($0, "w500") }) else { return nil }
        let px = Int(min(1600, max(600, width * 3)).rounded())
        if let t = Self.nonEmpty(a?.tall) { return (URL(string: AppleImage.sized(t, width: px) ?? t), logo) }
        if let c = Self.nonEmpty(m?.posterClean) { return (TMDBImage.url(c, "w780"), logo) }
        return nil
    }

    /// 做得成精选卡吗（featuredArt 的便宜版：只看有没有，不拼地址；主页每次刷新都要对全片库问一遍）
    private func featuredReady(_ v: Video) -> Bool {
        let m = meta(v), a = appleArt(v)
        guard Self.nonEmpty(a?.logo) != nil || Self.nonEmpty(m?.logo) != nil else { return false }
        return Self.nonEmpty(a?.tall) != nil || Self.nonEmpty(m?.posterClean) != nil
    }

    /// 主页「精选电影」：评分高的在前（同分的新上映在前、再按入库），只要做得成精选卡的、评分 6 分以上的
    func featuredMovies(limit: Int = .max) -> [Video] {
        memoized("featured-\(limit)", art: true) { computeFeaturedMovies(limit: limit) }
    }

    private func computeFeaturedMovies(limit: Int) -> [Video] {
        var list: [(video: Video, rating: Double, release: String)] = []
        for v in movies {
            guard let r = meta(v)?.rating, r >= 6, featuredReady(v) else { continue }
            list.append((v, r, meta(v)?.releaseDate ?? year(v).map { String($0) } ?? ""))
        }
        list.sort { a, b in
            if a.rating != b.rating { return a.rating > b.rating }
            if a.release != b.release { return a.release > b.release }
            return a.video.addedKey > b.video.addedKey
        }
        return list.prefix(limit).map(\.video)
    }

    /// 主页「精选电影」那一排每隔多久换一批（用户要求 2026-12-19「精选电影每5个小时轮换一次」）
    static let featuredEvery: TimeInterval = 5 * 3600

    /// 现在是第几批：从 1970 年起每 5 小时一批（所有人同一时间看到同一批）
    static func featuredSlot(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 / featuredEvery).rounded(.down))
    }

    /// 这一批从什么时候开始（主页按它排下一次换批的时间）
    static func featuredSlotStart(_ date: Date) -> Date {
        Date(timeIntervalSince1970: Double(featuredSlot(date)) * featuredEvery)
    }

    /// 主页「精选电影」那一排：每 5 小时换一批。候选还是做得成精选卡、6 分以上的（featuredMovies）；
    /// 每一批拿这一批的编号当种子加权随机排（ExploreOrder：分高的更常出现，同一类型、同一年不挨着），
    /// 去掉上一批排在前面的那几部（同一部不连着两批出），取前 limit 部。同一批里所有人、每次打开看到的都一样
    func featuredRotation(limit: Int, at date: Date = .now) -> [Video] {
        let slot = Self.featuredSlot(date)
        return memoized("featured-rot-\(limit)-\(slot)", art: true) {
            let pool = featuredMovies()
            guard pool.count > limit else { return pool }
            let prev = Set(featuredOrder(pool, slot: slot - 1).prefix(limit).map(\.path))
            let order = featuredOrder(pool, slot: slot)
            let fresh = order.filter { !prev.contains($0.path) }
            return Array((fresh.count >= limit ? fresh : order).prefix(limit))
        }
    }

    /// 某一批的排法：种子由批号散开（相邻两批的种子差得远）
    private func featuredOrder(_ pool: [Video], slot: Int) -> [Video] {
        let seed = (UInt64(bitPattern: Int64(slot)) &* 0x9E37_79B9_7F4A_7C15) | 1
        return ExploreOrder.order(pool, seed: seed, score: { meta($0)?.rating ?? 6 },
                                  genre: { meta($0)?.genreNames?.first }, year: { year($0) })
    }

    /// 精选区顶上的立体海报封面：印着片名的海报（一眼认得出是哪一部）——Apple 海报 → TMDB 海报 → Apple 竖版主视觉
    func coverArt(_ v: Video) -> URL? {
        let a = appleArt(v)
        if let p = Self.nonEmpty(a?.poster) { return URL(string: AppleImage.sized(p, width: 450) ?? p) }
        let m = meta(v)
        if let p = Self.nonEmpty(m?.poster) ?? Self.nonEmpty(m?.posterClean) { return TMDBImage.url(p, "w500") }
        if let t = Self.nonEmpty(a?.tall) { return URL(string: AppleImage.sized(t, width: 450) ?? t) }
        return nil
    }

    // MARK: 演员个人页

    /// 键：演员编号 + 内容的语言（换了界面语言再问一次那种语言的）
    @ObservationIgnored private var personCache: [String: PersonInfo] = [:]

    /// 演员的简介、出生、作品编号：问一次记在内存里；演示数据给一份本地编的（不连网）；
    /// 老 Worker 没有这个接口、或者出错，是 nil（页面照样出来：照片、名字、库中作品按演员表找）
    func person(_ m: CastMember) async -> PersonInfo? {
        guard let id = m.id else { return nil }
        let lang = ContentLanguage.current
        let key = "\(id)|\(lang ?? "")"
        if let hit = personCache[key] { return hit }
        if DemoData.enabled {
            let p = DemoData.person(m)
            personCache[key] = p
            return p
        }
        guard let p = try? await APIClient.shared.person(id: id, lang: lang) else { return nil }
        personCache[key] = p
        return p
    }

    /// 这位演员在片库里的作品，日期新的在前、一部只出一次：
    /// 有作品编号（新 Worker）就按编号对——电影对 TMDB 电影编号、剧集对剧集编号，全片库都对得上；
    /// 没有就翻片库里的演员表（看过的详情页、简要结果里带的）
    func works(of m: CastMember, info: PersonInfo?) -> [ActorWork] {
        var out: [ActorWork] = []
        var seen = Set<String>()
        if let credits = info?.credits, !credits.isEmpty {
            var movieIndex: [Int: Video] = [:]
            for v in movies { if let id = meta(v)?.id, movieIndex[id] == nil { movieIndex[id] = v } }
            // 同一部剧有几季 / 两份时留哪一季，和主页的卡同一条规矩（preferredSeason）
            var seriesIndex: [Int: Series] = [:]
            for s in series {
                guard let id = Self.showID(s, meta: seriesMetas[s.path]) else { continue }
                if let cur = seriesIndex[id], !Self.preferredSeason(s, over: cur) { continue }
                seriesIndex[id] = s
            }
            for c in credits {
                if c.mediaType == "movie", let v = movieIndex[c.id], seen.insert("m\(c.id)").inserted {
                    out.append(ActorWork(entry: .movie(v), character: c.character, date: c.date))
                } else if c.mediaType == "tv", let s = seriesIndex[c.id], seen.insert("t\(c.id)").inserted {
                    out.append(ActorWork(entry: .series(s), character: c.character, date: c.date))
                }
            }
            return out
        }
        func role(_ cast: [CastMember]?) -> CastMember? {
            cast?.first { c in
                if let id = m.id, let cid = c.id { return id == cid }
                return !m.name.isEmpty && c.name == m.name
            }
        }
        for v in movies {
            let mm = fullMetaCache[v.metaKey] ?? meta(v)
            if let c = role(mm?.cast), seen.insert("m:" + v.path).inserted {
                out.append(ActorWork(entry: .movie(v), character: c.character, date: mm?.releaseDate ?? mm?.year))
            }
        }
        // 剧集：先挑出有这位演员的季，再一部只留一张（和主页同一条去重规矩）
        var shows: [ActorWork] = []
        for s in series {
            let sm = seriesMetas[s.path]
            if let c = role(sm?.cast) {
                shows.append(ActorWork(entry: .series(s), character: c.character, date: sm?.releaseDate ?? sm?.year ?? s.year))
            }
        }
        out += dedupeShows(shows) { w in
            if case .series(let s) = w.entry { return s }
            return nil
        }
        out.sort { ($0.date ?? "") > ($1.date ?? "") }
        return out
    }

    /// 这一项有没有字标（Apple TV 的或 TMDB 的）：主页年份那两排只放有字标的（用户要求）
    func hasLogo(_ e: HomeEntry) -> Bool {
        switch e {
        case .movie(let v): return wideLockupArt(v).logo != nil
        case .series(let s): return seriesWideArt(s).logo != nil
        }
    }

    // MARK: 主页「编辑推荐」与结尾的字标卡

    @ObservationIgnored private var editorsPickCache: (day: Int, path: String)?

    /// 主页「编辑推荐」：每天换一部——评分 6.5 分以上、做得成精选卡（有字标和竖版画面）的电影，不和头图那几部撞车；
    /// 查到有预告片的在前（没查过的也行：展示区自己去问，问不到就停在画面上），在排得最靠前的 12 部里按日子轮着挑。
    /// 同一天打开几次都是同一部（头图定下来以后才记住，免得和后来定的头图撞车）
    func editorsPick() -> Video? {
        let day = Int(Date().timeIntervalSince1970 / 86_400)
        if let c = editorsPickCache, c.day == day, let v = video(path: c.path) { return v }
        let heroPaths = Set(heroPicks.map { $0.video.path })
        var pool: [(video: Video, rating: Double, known: Int)] = []
        for v in movies {
            guard !heroPaths.contains(v.path), let r = meta(v)?.rating, r >= 6.5, featuredReady(v),
                  trailerKnown[v.path] != false else { continue }
            pool.append((v, r, trailerKnown[v.path] == true ? 1 : 0))
        }
        pool.sort { a, b in a.known != b.known ? a.known > b.known : a.rating > b.rating }
        let top = Array(pool.prefix(12))
        guard !top.isEmpty else { return nil }
        let pick = top[day % top.count].video
        if heroResolved { editorsPickCache = (day, pick.path) }
        return pick
    }

    /// 主页最底下那两排横着走的 16:9 卡（用户要求照 Apple TV+ 那一页的结尾：横版、带片名字标）：最新入库的电影，
    /// Apple 带片名排版的 16:9 成品图优先（字标印在图上，排得最好看）；没有就用无字背景 + 字标；两样都没有的不放。最多 limit 张
    func finaleTiles(limit: Int = 24) -> [FinaleTile] {
        memoized("finale-\(limit)", art: true) { computeFinaleTiles(limit: limit) }
    }

    private func computeFinaleTiles(limit: Int) -> [FinaleTile] {
        var out: [FinaleTile] = []
        for v in movies {
            let a = appleArt(v), m = meta(v)
            if let w = Self.nonEmpty(a?.wide) {
                out.append(FinaleTile(id: v.path, art: URL(string: AppleImage.sized(w, width: 960) ?? w), logo: nil))
            } else if let logo = (Self.nonEmpty(a?.logo) ?? Self.nonEmpty(m?.logo)).flatMap({ TMDBImage.url($0, "w500") }),
                      let bg = Self.nonEmpty(a?.background).flatMap({ URL(string: AppleImage.sized($0, width: 960) ?? $0) })
                        ?? TMDBImage.url(Self.nonEmpty(m?.backdropClean) ?? Self.nonEmpty(m?.backdrop), "w780") {
                out.append(FinaleTile(id: v.path, art: bg, logo: logo))
            }
            if out.count >= limit { break }
        }
        return out
    }

    /// 主页「精选剧集」：评分 6 分以上、有海报也有剧照的剧，评分高的在前（同分的新的在前）；同一部剧的几季只出一次
    func featuredSeries(limit: Int = .max) -> [Series] {
        memoized("featured-series-\(limit)") { computeFeaturedSeries(limit: limit) }
    }

    private func computeFeaturedSeries(limit: Int) -> [Series] {
        var list: [(series: Series, rating: Double, year: String)] = []
        for s in series {
            let m = seriesMetas[s.path]
            guard let r = m?.rating, r >= 6,
                  Self.nonEmpty(m?.poster) != nil || Self.nonEmpty(m?.posterClean) != nil,
                  Self.nonEmpty(m?.backdrop) != nil else { continue }
            list.append((s, r, s.year ?? m?.year ?? ""))
        }
        // 和其它几排同一条去重规矩（showKey / preferredSeason）：留哪一季不再看谁先排到
        list = dedupeShows(list, by: { $0.series })
        list.sort { a, b in a.rating != b.rating ? a.rating > b.rating : a.year > b.year }
        return list.prefix(limit).map(\.series)
    }

    /// 剧集的海报卡：TMDB 纯净海报 + 字标 → 印着剧名的海报
    func seriesPosterArt(_ s: Series, width: CGFloat = 0) -> (url: URL?, logo: URL?, bare: Bool) {
        let m = seriesMetas[s.path]
        let size = width * 3 > 342 ? "w500" : "w342"
        if let c = Self.nonEmpty(m?.posterClean), let l = Self.nonEmpty(m?.logo) { return (TMDBImage.url(c, size), TMDBImage.url(l, "w500"), false) }
        if s.isExternal, let c = Self.untitled(m) { return (TMDBImage.url(c, size), nil, true) }
        return (TMDBImage.url(m?.poster ?? m?.posterClean, size), nil, Self.isBare(m))
    }

    /// 16:9 卡：Apple 无字背景 + 字标 → TMDB 剧照 + 字标 → Apple 带片名排版的 16:9 → TMDB 剧照（bare：同 posterArt）
    func wideLockupArt(_ v: Video) -> (url: URL?, logo: URL?, bare: Bool) {
        let m = meta(v)
        let a = appleArt(v)
        let logo = (Self.nonEmpty(a?.logo) ?? Self.nonEmpty(m?.logo)).flatMap { TMDBImage.url($0, "w500") }
        if let b = Self.nonEmpty(a?.background), let logo { return (URL(string: b), logo, false) }
        if let b = Self.nonEmpty(m?.backdrop), let logo { return (TMDBImage.url(b, "w780"), logo, false) }
        if let w = Self.nonEmpty(a?.wide) { return (URL(string: w), nil, false) }
        return (TMDBImage.url(m?.backdrop ?? m?.posterClean ?? m?.poster, "w780"), nil, Self.nonEmpty(m?.backdrop ?? m?.posterClean) != nil || Self.isBare(m))
    }

    /// 剧集的 16:9 卡：TMDB 剧照 + 字标
    func seriesWideArt(_ s: Series) -> (url: URL?, logo: URL?, bare: Bool) {
        let m = seriesMetas[s.path]
        let logo = Self.nonEmpty(m?.logo).flatMap { TMDBImage.url($0, "w500") }
        return (TMDBImage.url(m?.backdrop ?? m?.posterClean ?? m?.poster, "w780"), logo,
                logo == nil && (Self.nonEmpty(m?.backdrop ?? m?.posterClean) != nil || Self.isBare(m)))
    }

    /// 小海报（列表行、合集卡和年份卡的底条、编辑推荐的面板）：Apple 海报 → TMDB 海报 → TMDB 纯净海报 → Apple 竖版主视觉。
    /// 竖版主视觉排到最后（用户截图：小海报上半截是画、下半截是一大块纯色——那种图下面是给字留的空，裁成 2:3 只剩那一块）
    func thumbArt(_ v: Video) -> URL? {
        let a = appleArt(v), m = meta(v)
        if let p = Self.nonEmpty(a?.poster) { return URL(string: AppleImage.sized(p, width: 200) ?? p) }
        if let p = Self.nonEmpty(m?.poster) ?? Self.nonEmpty(m?.posterClean) { return TMDBImage.url(p, "w185") }
        if let t = Self.nonEmpty(a?.tall) { return URL(string: AppleImage.sized(t, width: 200) ?? t) }
        return nil
    }

    /// 16:9 卡：Apple 带片名排版的 16:9 → Apple 无字背景 → TMDB 横版剧照 → TMDB 海报
    func wideArt(_ v: Video) -> URL? {
        if let a = appleArt(v), let s = Self.nonEmpty(a.wide) ?? Self.nonEmpty(a.background) { return URL(string: s) }
        let m = meta(v)
        return TMDBImage.url(m?.backdrop ?? m?.posterClean ?? m?.poster, "w780")
    }

    /// 无字的大画面（详情页横拿、资料库画幅、头图、播放器封面）：Apple 无字背景 → Apple 16:9 → TMDB 剧照。
    /// 原样的地址字符串（这些地方自己用 TMDBImage.url 换尺寸）；Apple 的要大一号，铺满展开的屏也清楚
    func backgroundArtString(_ v: Video) -> String? {
        if let a = appleArt(v), let s = Self.nonEmpty(a.background) ?? Self.nonEmpty(a.wide) {
            return AppleImage.sized(s, width: 1920)
        }
        let m = meta(v)
        return Self.nonEmpty(m?.backdrop) ?? Self.nonEmpty(m?.poster)
    }

    /// 竖版全屏图（详情页竖拿、头图）：只有 Apple TV 有；要大图
    func tallArtString(_ v: Video) -> String? {
        AppleImage.sized(Self.nonEmpty(appleArt(v)?.tall), width: 1290)
    }

    /// 字标：Apple → TMDB（原样的地址字符串，交给 LogoImage 前用 TMDBImage.url 换尺寸）
    func logoArtString(_ v: Video) -> String? {
        Self.nonEmpty(appleArt(v)?.logo) ?? Self.nonEmpty(meta(v)?.logo)
    }

    func backgroundArt(_ v: Video) -> URL? { TMDBImage.url(backgroundArtString(v), "w1280") }

    func logoArt(_ v: Video) -> URL? { TMDBImage.url(logoArtString(v), "w500") }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    /// 片库里的类型（电影 + 剧集都算），片子多的在前：搜索页「浏览」的格子
    var genres: [(name: String, count: Int)] {
        memoized("genres") { computeGenres() }
    }

    private func computeGenres() -> [(name: String, count: Int)] {
        var n: [String: Int] = [:]
        for v in movies { for g in meta(v)?.genreNames ?? [] { n[g, default: 0] += 1 } }
        for s in series { for g in seriesMetas[s.path]?.genreNames ?? [] { n[g, default: 0] += 1 } }
        return n.map { (name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    // MARK: 同一部剧只出一张卡（用户反馈：「严苛品质区」里「铁拳教育 · 第 1 季」出了两张一模一样的卡）

    /// 剧集的 TMDB 编号，和详情页季菜单（SeriesDetailView.seasons）同一个取法：剧集表里记了就用它，没记才看剧集资料的。
    /// 剧集表记的 0（还没认出来）不再拿资料的编号顶上：详情页认它是 0，主页要是把它并进别的季又留了它，
    /// 点进去季菜单里没有被并掉的那几季，那几季就哪儿都点不到了。0 也不算编号（不然没认出来的剧会全并成一部）
    nonisolated static func showID(_ s: Series, meta: Meta?) -> Int? {
        guard let id = s.tmdbId ?? meta?.id, id > 0 else { return nil }
        return id
    }

    /// 同一部剧的认法：同一个 TMDB 编号；没有编号的按剧名。
    /// 几季各一个目录、同一季有两份（/auto 里请求添加来的那份和整理进剧集目录的那份）都算同一部。
    /// 详情页的季菜单还是自己认（编号相同；记 0 的是所有记 0 的季；没编号的是同名的季），和这里不完全一样，
    /// 所以记 0 的和完全没编号的分开按剧名认：这里每一组都落在详情页的一组里，留下哪张卡，季菜单里都有被并掉的那几季。
    /// 这几个是纯函数（nonisolated）：详情页改成直接用 showKey 认最好（记 0 的季菜单就不会混进别的剧）
    nonisolated static func showKey(_ s: Series, meta: Meta?) -> String {
        if let id = Self.showID(s, meta: meta) { return "t\(id)" }
        return ((s.tmdbId ?? meta?.id) == nil ? "n" : "z") + s.name
    }

    func showKey(_ s: Series) -> String { Self.showKey(s, meta: seriesMetas[s.path]) }

    /// 这一季在 /auto 里（请求添加传进来、还没整理进剧集目录的那份）
    nonisolated static func inAutoFolder(_ s: Series) -> Bool { s.path.localizedCaseInsensitiveContains("/auto/") }

    /// 同一部剧几张卡留哪一张（用户要求）：季新的；同一季留 /auto 外面的、集数多的、最新入库的；
    /// 再都一样按路径（留哪张不随剧集表的先后变）
    nonisolated static func preferredSeason(_ a: Series, over b: Series) -> Bool {
        let sa = Series.rank(a.season ?? 0), sb = Series.rank(b.season ?? 0)
        if sa != sb { return sa > sb }
        let aa = Self.inAutoFolder(a), ab = Self.inAutoFolder(b)
        if aa != ab { return ab }
        let ea = a.episodes ?? 0, eb = b.episodes ?? 0
        if ea != eb { return ea > eb }
        let da = a.added ?? "", db = b.added ?? ""
        if da != db { return da > db }
        return a.path < b.path
    }

    /// list 里同一部剧只留一项（showKey 认、preferredSeason 挑），留下的占这部剧第一次出现的位置，别的先后不动；
    /// 取不出剧集的（电影）原样留着。只过一遍字典：主页每次重画都跑也不费
    func dedupeShows<T>(_ list: [T], by seriesOf: (T) -> Series?) -> [T] {
        var slot: [String: Int] = [:]
        var out: [T] = []
        out.reserveCapacity(list.count)
        for x in list {
            guard let s = seriesOf(x) else { out.append(x); continue }
            let k = showKey(s)
            if let i = slot[k] {
                if let cur = seriesOf(out[i]), Self.preferredSeason(s, over: cur) { out[i] = x }
                continue
            }
            slot[k] = out.count
            out.append(x)
        }
        return out
    }

    func uniqueShows(_ list: [Series]) -> [Series] { dedupeShows(list) { $0 } }

    func uniqueShows(_ list: [HomeEntry]) -> [HomeEntry] {
        dedupeShows(list) { e in
            if case .series(let s) = e { return s }
            return nil
        }
    }

    /// 全部剧集，一部一张卡（剧集表的顺序：最新入库的在前）
    var uniqueSeries: [Series] { memoized("unique-series") { uniqueShows(series) } }

    // MARK: 主页的分区：今年、去年的电影和剧集，然后四个大类

    /// 剧集能上主页的卡：TMDB 取到了（有海报或剧照）
    func seriesCardReady(_ s: Series) -> Bool {
        guard let m = seriesMetas[s.path] else { return false }
        return m.hasArt || !(m.backdrop ?? "").isEmpty
    }

    /// 某一年的电影和剧集，最新入库的在前（主页「2026」「2025」两排，年份页一样的顺序）。
    /// 剧集先挑能上卡的再去重：只有一份取到了 TMDB 的时候，这部剧不至于被另一份挤掉
    func homeYear(_ y: Int, limit: Int = .max) -> [HomeEntry] {
        memoized("year-\(y)-\(limit)") { computeHomeYear(y, limit: limit) }
    }

    private func computeHomeYear(_ y: Int, limit: Int) -> [HomeEntry] {
        var out: [(key: String, entry: HomeEntry)] = movies(inYear: y).map { ($0.addedKey, .movie($0)) }
        let shows = uniqueShows(series.filter { Int($0.year ?? "") == y && seriesCardReady($0) })
        for s in shows { out.append((s.added ?? "", .series(s))) }
        out.sort { $0.key > $1.key }
        return out.prefix(limit).map(\.entry)
    }

    /// 最新入库的几部，电影和剧集一起（小组件的「最新加入」）。电影已经是新的在前，只拿最前面几部去和剧集排
    func newestEntries(_ limit: Int) -> [HomeEntry] {
        var out: [(key: String, entry: HomeEntry)] = movies.prefix(limit).map { ($0.addedKey, .movie($0)) }
        for s in uniqueShows(series.filter { seriesCardReady($0) }) { out.append((s.added ?? "", .series(s))) }
        out.sort { $0.key > $1.key }
        return out.prefix(limit).map(\.entry)
    }

    /// 四个大类之一：电影和剧集都算。动画、动作、喜剧按主分类认（一部片只进一个区，HomeCategory.primary），
    /// 新的年份在前、同一年按入库时间；严苛品质区见 premiumEntries
    func categoryEntries(_ c: HomeCategory, limit: Int = .max) -> [HomeEntry] {
        if c == .premium { return premiumEntries(limit: limit) }
        return memoized("cat-\(c.rawValue)-\(limit)") { computeCategoryEntries(c, limit: limit) }
    }

    private func computeCategoryEntries(_ c: HomeCategory, limit: Int) -> [HomeEntry] {
        var out: [(year: Int, key: String, entry: HomeEntry)] = []
        for v in movies where HomeCategory.primary(meta(v)?.genreNames) == c { out.append((year(v) ?? 0, v.addedKey, .movie(v))) }
        // 同一部剧只出一张卡（用户反馈重复影片）；也只进它的主分类那一个区
        let shows = uniqueShows(series.filter { seriesCardReady($0) && HomeCategory.primary(seriesMetas[$0.path]?.genreNames) == c })
        for s in shows { out.append((Int(s.year ?? "") ?? 0, s.added ?? "", .series(s))) }
        out.sort { $0.year != $1.year ? $0.year > $1.year : $0.key > $1.key }
        return out.prefix(limit).map(\.entry)
    }

    /// 「全部影片 › 可立即播放」的「电影 ›」「剧集 ›」那两页（FilmCategoryPage）：片库里的全部电影（movies 已经一部一张）/
    /// 全部剧集（一部剧一张卡：showKey / preferredSeason；没取到资料的也放，卡出现了再取，和全部影片一样全面放开），
    /// 新的年份在前、同一年最新入库的在前（和专区页同一个先后）。
    /// 几千部的片库每次重画都排一遍太费：电影按 dataVersion 缓存；剧集分两层缓存（见下）
    func playableEntries(series wantSeries: Bool) -> [HomeEntry] {
        if wantSeries {
            // 第一层：排序。refreshSeries 整个换掉剧集表、不动 dataVersion：认剧集表本身，不认部数和第一部
            // （中间换了一部、年份入库日期集数变了都认得出）。没变时两份共用一块存储，比一下是 O(1)；
            // 一样也换成新的这一份（刷新回来一模一样的另一块），往后再比还是 O(1)
            let list = series
            if list != playableSeriesSource {
                var keyed: [(year: Int, key: String, show: Series)] = []
                keyed.reserveCapacity(list.count)
                for s in list { keyed.append((Int(s.year ?? "") ?? 0, s.added ?? "", s)) }
                keyed.sort { $0.year != $1.year ? $0.year > $1.year : $0.key > $1.key }
                playableSeriesSorted = keyed.map(\.show)
                playableSeriesMetaCount = -1
            }
            playableSeriesSource = list
            // 第二层：一部剧一张卡。剧集资料是一张卡一张卡到的（卡出现了才取），到一份只重新去重一遍（过一遍字典），不重排。
            // 先排后去重：同一部剧占它排得最前那一季的位置、换成 preferredSeason 挑的那一季，还是新的年份在前
            let mc = seriesMetas.count
            if mc != playableSeriesMetaCount {
                playableSeriesCache = uniqueShows(playableSeriesSorted).map { HomeEntry.series($0) }
                playableSeriesMetaCount = mc
            }
            return playableSeriesCache
        }
        // 先读 movies：调用它的视图跟着片库、元数据刷新（derive 也在这里跑完，dataVersion 是新的）
        let list = movies
        if playableMoviesVersion == dataVersion { return playableMoviesCache }
        var out: [(year: Int, key: String, entry: HomeEntry)] = list.map { (year($0) ?? 0, $0.addedKey, .movie($0)) }
        out.sort { $0.year != $1.year ? $0.year > $1.year : $0.key > $1.key }
        playableMoviesCache = out.map(\.entry)
        playableMoviesVersion = dataVersion
        return playableMoviesCache
    }

    @ObservationIgnored private var playableMoviesCache: [HomeEntry] = []
    @ObservationIgnored private var playableMoviesVersion = -1
    @ObservationIgnored private var playableSeriesSource: [Series] = []
    @ObservationIgnored private var playableSeriesSorted: [Series] = []
    @ObservationIgnored private var playableSeriesMetaCount = -1
    @ObservationIgnored private var playableSeriesCache: [HomeEntry] = []

    /// 严苛品质区（用户要求「规格高评价好」）：片源规格够格（PremiumBar：4K 以上，再有杜比视界 / HDR、全景声 / 无损音轨或 REMUX）、
    /// TMDB 评分 7.5 以上的电影和剧集。评分高的在前，同分规格高的在前，再按年份新的在前。
    /// 电影看这部片的所有文件（同一个 TMDB 编号的各个版本），有一个版本够格就算；卡还是平常那张（规格最高的那个版本）
    func premiumEntries(limit: Int = .max) -> [HomeEntry] {
        memoized("premium-\(limit)") { computePremiumEntries(limit: limit) }
    }

    private func computePremiumEntries(limit: Int) -> [HomeEntry] {
        var best: [Int: Int] = [:]
        for v in videos {
            guard let id = metas[v.metaKey]?.id else { continue }
            let sc = specScore(file: v.name)
            if sc > best[id, default: 0] { best[id] = sc }
        }
        var out: [(rating: Double, score: Int, year: Int, entry: HomeEntry)] = []
        for v in movies {
            guard let m = meta(v), let r = m.rating, r >= PremiumBar.minRating else { continue }
            let sc = m.id.flatMap { best[$0] } ?? specScore(file: v.name)
            guard sc > 0 else { continue }
            out.append((r, sc, year(v) ?? 0, .movie(v)))
        }
        // 剧集：先挑出够格的季，再一部只留一张卡（用户反馈：同一季在 /auto 和剧集目录里各一份，出了两张一样的卡）
        var shows: [(series: Series, rating: Double, score: Int)] = []
        for s in series where seriesCardReady(s) {
            guard let r = seriesMetas[s.path]?.rating, r >= PremiumBar.minRating else { continue }
            let remux = ([s.path] + (s.tags ?? [])).contains { $0.localizedCaseInsensitiveContains("remux") }
            let sc = PremiumBar.score(MediaSpec.series(s, firstFile: nil), remux: remux)
            guard sc > 0 else { continue }
            shows.append((s, r, sc))
        }
        for x in dedupeShows(shows, by: { $0.series }) {
            out.append((x.rating, x.score, Int(x.series.year ?? "") ?? 0, .series(x.series)))
        }
        out.sort { a, b in
            if a.rating != b.rating { return a.rating > b.rating }
            if a.score != b.score { return a.score > b.score }
            return a.year > b.year
        }
        return out.prefix(limit).map(\.entry)
    }

    /// 文件名 → 规格分（PremiumBar）。文件名不会变，读一次记下来（要跑十几个正则，主页每次重画都算一遍太费）
    @ObservationIgnored private var specScores: [String: Int] = [:]

    private func specScore(file name: String) -> Int {
        if let sc = specScores[name] { return sc }
        let sc = PremiumBar.score(MediaSpec(name: name), remux: name.localizedCaseInsensitiveContains("remux"))
        specScores[name] = sc
        return sc
    }

    func movies(inGenre g: String) -> [Video] {
        memoized("genre-m-\(g)") { movies.filter { meta($0)?.genreNames?.contains(g) == true } }
    }
    /// 同一部剧的几季 / 两份只出一张卡（用户反馈重复影片）
    func series(inGenre g: String) -> [Series] {
        memoized("genre-s-\(g)") { uniqueShows(series.filter { seriesMetas[$0.path]?.genreNames?.contains(g) == true }) }
    }

    /// 详情页「你可能还喜欢」：和这部片同类型的几部，同的类型越多越靠前，再按评分；不含它自己（同一个 TMDB 编号的别的版本也不算）
    func related(to video: Video, limit: Int = 12) -> [Video] {
        guard let mine = meta(video), let g = mine.genreNames, !g.isEmpty else { return [] }
        let wanted = Set(g)
        var scored: [(video: Video, shared: Int, rating: Double)] = []
        for v in movies where v.path != video.path {
            guard let m = meta(v), let gs = m.genreNames else { continue }
            if let id = mine.id, m.id == id { continue }
            let shared = gs.reduce(0) { $0 + (wanted.contains($1) ? 1 : 0) }
            if shared > 0 { scored.append((v, shared, m.rating ?? 0)) }
        }
        scored.sort { $0.shared != $1.shared ? $0.shared > $1.shared : $0.rating > $1.rating }
        return scored.prefix(limit).map(\.video)
    }

    var yearGroups: [(year: Int, videos: [Video])] {
        derive()
        return cachedYearGroups
    }

    func movies(inYear y: Int) -> [Video] { yearGroups.first { $0.year == y }?.videos ?? [] }

    /// 这一年的剧集（全部影片、年份页）：同一部剧一张卡（用户反馈重复影片）
    func seriesInYear(_ y: Int) -> [Series] {
        memoized("series-year-\(y)") { uniqueShows(series.filter { Int($0.year ?? "") == y }) }
    }

    /// 片库里最新的是哪一年的（电影、剧集一起看）；一部都没有是 nil
    var newestYear: Int? {
        let shows: Int = memoized("series-newest-year") { series.compactMap { Int($0.year ?? "") }.max() ?? 0 }
        let top = max(yearGroups.first?.year ?? 0, shows)
        return top > 0 ? top : nil
    }

    /// 2020 年以前的电影（全部影片最后那一节「更早」）：新的年份在前，同一年最新入库的在前
    var earlierMovies: [Video] {
        memoized("earlier-movies") {
            var out: [Video] = []
            for g in yearGroups where g.year < FilmYears.oldest { out += g.videos.sorted { $0.addedKey > $1.addedKey } }
            return out
        }
    }

    /// 2020 年以前的剧集，先后同上；同一部剧一张卡。没有年份的不算（多半是新剧，只是文件夹名里没写）
    var earlierSeries: [Series] {
        memoized("earlier-series") {
            var old: [(year: Int, added: String, show: Series)] = []
            for s in series {
                if let y = Int(s.year ?? ""), y < FilmYears.oldest { old.append((y, s.added ?? "", s)) }
            }
            old.sort { $0.year != $1.year ? $0.year > $1.year : $0.added > $1.added }
            let shows: [Series] = old.map(\.show)
            return uniqueShows(shows)
        }
    }

    // MARK: 主页几排的缓存

    /// 主页、专区页每次重画都要的几排（大类、年份、精选、类型）：以前每次都把全片库扫一遍，资料一批批到的时候整个主页跟着一遍遍重扫。
    /// 结果按「片库、资料、剧集、剧集资料（精选还看 Apple TV 素材）」缓存：这几样没变（两份共用一块存储，比一下是 O(1)）就直接给上次的，
    /// 变了（哪怕只改了一条）整份清掉重算。照旧先把这几样读一遍：调用它的视图照样跟着它们刷新
    private func memoized<T>(_ key: String, art: Bool = false, _ make: () -> T) -> T {
        let v = videos, m = metas, s = series, sm = seriesMetas
        if v != memoVideos || m != memoMetas || s != memoSeries || sm != memoSeriesMetas {
            memo = [:]
            memoArt = [:]
            memoVideos = v; memoMetas = m; memoSeries = s; memoSeriesMetas = sm
        }
        if art {
            let a = atvArtIndex
            if a != memoArtIndex {
                memoArt = [:]
                memoArtIndex = a
            }
            if let hit = memoArt[key] as? T { return hit }
            let out = make()
            memoArt[key] = out
            return out
        }
        if let hit = memo[key] as? T { return hit }
        let out = make()
        memo[key] = out
        return out
    }

    @ObservationIgnored private var memo: [String: Any] = [:]
    @ObservationIgnored private var memoArt: [String: Any] = [:]
    @ObservationIgnored private var memoVideos: [Video] = []
    @ObservationIgnored private var memoMetas: [String: Meta] = [:]
    @ObservationIgnored private var memoSeries: [Series] = []
    @ObservationIgnored private var memoSeriesMetas: [String: Meta] = [:]
    @ObservationIgnored private var memoArtIndex: [String: AtvArt] = [:]

    /// 首页只出有字标的剧集（与网页版同一条规矩）；先挑有字标的再去重，同一部剧一张卡
    var homeSeries: [Series] {
        memoized("home-series") { computeHomeSeries() }
    }

    private func computeHomeSeries() -> [Series] {
        uniqueShows(series.filter { s in
            guard let m = seriesMetas[s.path], let logo = m.logo, !logo.isEmpty else { return false }
            return m.hasArt || !(m.backdrop ?? "").isEmpty
        })
    }

    /// 今日推荐：上午 / 下午 / 晚上 每日三换；同一个种子打乱（与网页版同一个算法），取 15 部按评分排
    var todayPicks: [Video] {
        let now = Date()
        let cal = Calendar.current
        let h = cal.component(.hour, from: now)
        var ref = now
        let period: Int
        if h >= 5 && h < 12 { period = 0 } else if h >= 12 && h < 18 { period = 1 } else {
            period = 2
            if h < 5 { ref = cal.date(byAdding: .day, value: -1, to: now) ?? now }
        }
        let c = cal.dateComponents([.year, .month, .day], from: ref)
        let dayKey = (c.year ?? 2026) * 10000 + (c.month ?? 1) * 100 + (c.day ?? 1)
        let seed = UInt32(truncatingIfNeeded: dayKey * 3 + period)
        let pool0 = movies
        if let c = cachedPicks, c.version == derivedVersion, c.seed == seed { return c.list }
        var seen = Set<String>()
        let pool = pool0.filter { seen.insert(title($0).lowercased()).inserted }
        let picks = Array(Self.shuffle(pool, seed: seed).prefix(15))
        let list = picks.sorted { a, b in
            let ra = metas[a.metaKey]?.rating ?? 0, rb = metas[b.metaKey]?.rating ?? 0
            if ra != rb { return ra > rb }
            let ya = year(a) ?? 0, yb = year(b) ?? 0
            if ya != yb { return ya > yb }
            return a.name < b.name
        }
        cachedPicks = (derivedVersion, seed, list)
        return list
    }

    static func shuffle<T>(_ arr: [T], seed: UInt32) -> [T] {
        var t: UInt32 = seed == 0 ? 1 : seed
        func rnd() -> Double {
            t = t &+ 0x6D2B79F5
            var r = (t ^ (t >> 15)) &* (1 | t)
            r ^= r &+ ((r ^ (r >> 7)) &* (61 | r))
            return Double(r ^ (r >> 14)) / 4294967296.0
        }
        var a = arr
        var i = a.count - 1
        while i > 0 {
            let j = min(i, Int(rnd() * Double(i + 1)))
            a.swapAt(i, j)
            i -= 1
        }
        return a
    }

    // MARK: 搜索（LibrarySearch.swift）

    /// 片名索引（TitleIndexer）是照哪一份片库建的
    var titleKey: String {
        derive()
        return "\(dataVersion)-\(series.count)-\(seriesMetas.count - guestSeriesMetas.count)"
    }

    /// 清除缓存：片库清单与影片信息（Caches/cuven）、接口回包（URLCache.shared）、海报和剧照（图片管线的磁盘缓存，以前漏了）。
    /// 顺手把播放用的也修一遍（放不了时用户会点这个）：本机代理自检一下（接不上就在同一个端口重开）、改好的初始化分段丢掉；
    /// 预先缓存 / 下载里空的、坏的文件删掉（之后重新下），签名和线路重新取。下好的、完好的不动，也不算在这里的大小里
    func clearCaches() {
        DiskCache.clear()
        URLCache.shared.removeAllCachedResponses()
        // 接口回包实际存在 APIClient 自己那份 URLCache 里（以前只清了 URLCache.shared，这一份一直没清）
        APIClient.shared.session.configuration.urlCache?.removeAllCachedResponses()
        ImagePipeline.shared.clearDisk()
        PrecacheServer.shared.reset()
        Precache.shared.verify()
        ExternalStore.shared.cachesCleared()
    }

    /// 缓存一共占了多少：和 clearCaches 清的是同几样
    static var cacheUsage: Int64 {
        DiskCache.size() + Int64(URLCache.shared.currentDiskUsage) + ImagePipeline.shared.diskUsage
            + Int64(APIClient.shared.session.configuration.urlCache?.currentDiskUsage ?? 0)
    }
}

/// 探索的排法（用户要求「随机排序，高分和值得一看的影片优先，允许不同年份，每次打开都不一样」）：
/// · 加权随机（Efraimidis–Spirakis）：每部一个 ln(u) / w，从大到小排；w = e^((分 − 7) / 0.9)：
///   8.5 分的大约是 6.5 分的 9 倍机会排在它前面，但不是每次都在最前。u 由种子和这一部的路径算出来：
///   同一轮里稳定，后台再查到的新片按同一个规矩插进来，不会把已经排好的打乱
/// · 打散：同一类型（第一个类型）、同一年不挨着；往后 6 部里找一部不撞的换上来，找不到就照原样
enum ExploreOrder {
    static func order(_ list: [Video], seed: UInt64, score: (Video) -> Double,
                      genre: (Video) -> String?, year: (Video) -> Int?) -> [Video] {
        var keyed: [(key: Double, video: Video)] = []
        keyed.reserveCapacity(list.count)
        for v in list {
            let w = exp((score(v) - 7) / 0.9)
            let u = max(1e-12, unit(seed, v.path))
            keyed.append((log(u) / w, v))
        }
        keyed.sort { $0.key > $1.key }
        var pool = keyed.map(\.video)
        var out: [Video] = []
        out.reserveCapacity(pool.count)
        while !pool.isEmpty {
            var pick = 0
            if let last = out.last {
                let lg = genre(last), ly = year(last)
                let pg = out.count >= 2 ? genre(out[out.count - 2]) : nil
                for j in 0..<min(6, pool.count) {
                    let g = genre(pool[j]), y = year(pool[j])
                    let clash = (g != nil && (g == lg || g == pg)) || (y != nil && y == ly)
                    if !clash { pick = j; break }
                }
            }
            out.append(pool.remove(at: pick))
        }
        return out
    }

    /// 种子 + 路径 → [0, 1)：FNV-1a 64 再过一遍 SplitMix64 的收尾
    private static func unit(_ seed: UInt64, _ path: String) -> Double {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 ^ seed
        for b in path.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        h = (h ^ (h >> 30)) &* 0xbf58_476d_1ce4_e5b9
        h = (h ^ (h >> 27)) &* 0x94d0_49bb_1331_11eb
        h ^= h >> 31
        return Double(h >> 11) / Double(1 << 53)
    }
}
