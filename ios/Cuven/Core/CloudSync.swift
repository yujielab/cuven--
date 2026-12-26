import Foundation
import UIKit

// MARK: - 云端同步（security.cuven.us → R2）
//
// 用户要求（2026-12-14）：收藏和观看进度、播放设置、个人资料、其他记录「全部保存在 R2 中」，再「预留一个接口方便后续扩展」。
// 后端一个集合一份 JSON（users/<账户编号>/data/<名字>.json），版本是 R2 的 etag（docs/design.md「云端数据」）。这里是 App 这一头：
// · watchlist（想看）、progress（继续观看的进度）：按条目合并。删掉 / 看完的记一笔（墓碑：路径 → 那一刻），
//   别的设备上还留着的那一份合进来时不复活；同一条两边都有，取更新的那一边。时间一律整毫秒（来回转不走样，不会一直以为有改动）。
// · playback（播放设置）、preferences（其余偏好）：本机 UserDefaults 里的几项，每一项各自记改的时间，谁新用谁。
// · profile（头像选择、网络速度、两张卡的展开）：ProfileStore 自己管（整份以这台为准）。
// · external（外接影片的进度和想看）：用户同意了「Cuven 云端」才写，关掉就写成空的；内容和合并在 ExternalCloud。
// · 加新的数据：在 Name 里加一个名字、写好本机那一份和合并的办法就行，后端不用改（集合名合规矩就收）。
// 什么时候同步：登录（或一打开 App 就是登录着的）先拉一遍、合并、需要的话写回；本机一改，等一会儿（放着时的进度一分钟、别的 2 秒）
// 带着版本写上去，被别的设备抢先改过（409）就拿那一份再合并再写；回到前台（离上次拉到超过一分钟）、收件箱连上再拉；退到后台把没写的写完。
// 写好了叫一声别的开着的设备，它们只拉这一份（CloudNudge）。
// 本机的数据是谁的：换了账户登录，上一位的片单、进度先清掉（不合进这个账户）；同步上线以前留在本机的（没有主人）归第一个登录的账户。
// 演示数据不同步。

/// 同步用的时间：整毫秒
enum CloudClock {
    static var now: Int64 { ms(Date()) }

    static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    /// 墓碑留半年就够（再久没联网的设备，删掉的那几条可能会回来）
    static func prune(_ tombs: inout [String: Int64]) {
        let cutoff = now - 180 * 86_400_000
        if tombs.values.contains(where: { $0 < cutoff }) { tombs = tombs.filter { $0.value >= cutoff } }
    }
}

// MARK: 集合的样子（和网页版共用：字段名、时间都按毫秒）

struct CloudWatchItem: Codable, Equatable, Sendable {
    var key: String
    var kind: String
    var added: Int64

    init(_ w: WatchItem) {
        key = w.key
        kind = w.kind.rawValue
        added = CloudClock.ms(w.added)
    }

    var item: WatchItem? {
        guard let k = WatchItem.Kind(rawValue: kind) else { return nil }
        return WatchItem(key: key, kind: k, added: CloudClock.date(added))
    }
}

struct WatchlistDoc: Codable, Equatable, Sendable {
    var items: [CloudWatchItem]
    var removed: [String: Int64]

    static let empty = WatchlistDoc(items: [], removed: [:])
}

struct CloudProgress: Codable, Equatable, Sendable {
    var path: String
    var name: String
    var title: String
    var subtitle: String?
    var artwork: String?
    var position: Double
    var duration: Double
    var updated: Int64
    var seriesPath: String?
    var episode: Int?
    /// 什么时候从「继续观看」拿掉的，不早于 updated 才算数。老版本的 App 不认得，重写时会弄丢它：拿掉过的设备会补回来
    var hidden: Int64?

    init(_ e: WatchEntry) {
        path = e.path
        name = e.name
        title = e.title
        subtitle = e.subtitle
        artwork = e.artwork
        position = e.position
        duration = e.duration
        updated = CloudClock.ms(e.updated)
        seriesPath = e.seriesPath
        episode = e.episode
        hidden = e.hidden == true ? e.hiddenAt ?? updated : nil
    }

    var finished: Bool { duration > 0 && position / duration >= 0.95 }

    /// 位置、片长都没有的是排着的下一集：换一季时那一季只有它一条，不写明就不会列出来
    var entry: WatchEntry {
        WatchEntry(path: path, name: name, title: title, subtitle: subtitle, artwork: artwork, position: position,
                   duration: duration, updated: CloudClock.date(updated), seriesPath: seriesPath, episode: episode, queued: position <= 0 && duration <= 0 ? true : nil,
                   hidden: hidden == nil ? nil : true, hiddenAt: hidden)
    }
}

struct ProgressDoc: Codable, Equatable, Sendable {
    var entries: [CloudProgress]
    var removed: [String: Int64]

    static let empty = ProgressDoc(entries: [], removed: [:])
}

/// 一项设置：改的时间 + 值（布尔 / 整数 / 小数 / 字符串，哪一样有就是哪一样）
struct PrefEntry: Codable, Equatable, Sendable {
    var t: Int64
    var b: Bool?
    var i: Int?
    var d: Double?
    var s: String?

    func sameValue(_ o: PrefEntry?) -> Bool {
        guard let o else { return false }
        return b == o.b && i == o.i && d == o.d && s == o.s
    }
}

struct PrefsDoc: Codable, Equatable, Sendable {
    var values: [String: PrefEntry]

    static let empty = PrefsDoc(values: [:])
}

// MARK: 合并

enum CloudMerge {
    /// 想看：两边的并起来；同一部取后加的那一次；拿掉的时间晚于加的时间就不算
    static func watchlist(_ a: WatchlistDoc, _ b: WatchlistDoc) -> WatchlistDoc {
        var tombs = a.removed
        for (k, t) in b.removed { tombs[k] = max(tombs[k] ?? 0, t) }
        var byKey: [String: CloudWatchItem] = [:]
        for it in a.items + b.items {
            if let cur = byKey[it.key], cur.added >= it.added { continue }
            byKey[it.key] = it
        }
        let live = byKey.values.filter { $0.added > (tombs[$0.key] ?? Int64.min) }
        for it in live { tombs[it.key] = nil }                     // 拿掉以后又加回来了：那一笔不用留
        CloudClock.prune(&tombs)
        let items = live.sorted { $0.added != $1.added ? $0.added > $1.added : $0.key < $1.key }
        return WatchlistDoc(items: items, removed: tombs)
    }

    /// 进度：同一条取更新的那一边；哪一边从「继续观看」拿掉了、以后没再看过的，就是拿掉的；看完 / 删掉的时间不早于这一条的更新时间就不算；最多留最近 500 条（没看完的先留，看完的剧集再按新旧）
    static func progress(_ a: ProgressDoc, _ b: ProgressDoc) -> ProgressDoc {
        var tombs = a.removed
        for (k, t) in b.removed { tombs[k] = max(tombs[k] ?? 0, t) }
        var byPath: [String: CloudProgress] = [:]
        for var e in a.entries + b.entries {
            if let cur = byPath[e.path] {
                let hidden = [cur.hidden, e.hidden].compactMap { $0 }.max()
                if cur.updated >= e.updated { e = cur }
                e.hidden = hidden
            }
            byPath[e.path] = e
        }
        for (p, e) in byPath { if let h = e.hidden, h < e.updated { byPath[p]?.hidden = nil } }
        var live = byPath.values.filter { $0.updated > (tombs[$0.path] ?? Int64.min) }
        for e in live { tombs[e.path] = nil }
        if live.count > 500 {
            live = Array(live.sorted { $0.finished != $1.finished ? $1.finished : $0.updated > $1.updated }.prefix(500))
        }
        CloudClock.prune(&tombs)
        return ProgressDoc(entries: live.sorted { $0.path < $1.path }, removed: tombs)
    }

    /// 设置：每一项谁新用谁（一样新用 a，也就是本机的）。都没记着时间的（开始同步以前各自设过）用云端的：先写上去的那台算数
    static func prefs(_ a: PrefsDoc, _ b: PrefsDoc) -> PrefsDoc {
        var out = a.values
        for (k, e) in b.values {
            if let cur = out[k], cur.t > e.t || cur.t == e.t && cur.t > 0 { continue }
            out[k] = e
        }
        return PrefsDoc(values: out)
    }
}

// MARK: 一份集合的读写（/v1/data）

enum CloudData {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()

    /// 一份集合：版本（R2 的 etag；云端还没有这一份是 nil）和 value 原样的 JSON 字节（没有是 nil）
    struct Doc: Sendable {
        var version: String?
        var value: Data?
    }

    static func parse(_ obj: Any?) -> Doc? {
        guard let o = obj as? [String: Any] else { return nil }
        var value: Data?
        if let v = o["value"], !(v is NSNull) {
            value = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])
        }
        return Doc(version: o["version"] as? String, value: value)
    }

    static func get(_ name: String) async -> Result<Doc, SecurityAPI.Failure> {
        switch await SecurityAPI.authed("GET", "/v1/data/" + name) {
        case .success(let d):
            guard let doc = parse(try? JSONSerialization.jsonObject(with: d)) else { return .failure(.badReply) }
            return .success(doc)
        case .failure(let f):
            return .failure(f)
        }
    }

    /// 一次取几份（App 启动、登录时）
    static func getMany(_ names: [String]) async -> Result<[String: Doc], SecurityAPI.Failure> {
        switch await SecurityAPI.authed("GET", "/v1/data?include=" + names.joined(separator: ",")) {
        case .success(let d):
            guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return .failure(.badReply) }
            let data = o["data"] as? [String: Any] ?? [:]
            var out: [String: Doc] = [:]
            for n in names { out[n] = parse(data[n]) ?? Doc(version: nil, value: nil) }
            return .success(out)
        case .failure(let f):
            return .failure(f)
        }
    }

    /// 写的条件：只在还是这个版本时写 / 只在云端还没有这一份时写 / 直接盖
    enum Base { case version(String), absent, overwrite }
    enum PutResult { case saved(String), conflict(Doc), failed(SecurityAPI.Failure) }

    static func put(_ name: String, raw: Data, base: Base) async -> PutResult {
        var body = Data("{\"value\":".utf8)
        body.append(raw)
        switch base {
        case .version(let v):
            body.append(Data(",\"baseVersion\":".utf8))
            body.append((try? JSONEncoder().encode(v)) ?? Data("null".utf8))
        case .absent:
            body.append(Data(",\"baseVersion\":null".utf8))
        case .overwrite:
            break
        }
        body.append(Data("}".utf8))
        switch await SecurityAPI.authed("PUT", "/v1/data/" + name, body: body) {
        case .success(let d):
            let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            return .saved(o?["version"] as? String ?? "")
        case .failure(let f):
            if f.status == 409, f.code == "conflict" {
                let o = f.body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                return .conflict(parse(o?["current"]) ?? Doc(version: nil, value: nil))
            }
            return .failed(f)
        }
    }
}

// MARK: 同步

@MainActor
final class CloudSync {
    static let shared = CloudSync()

    /// 同步的集合（加新的：在这里加名字，再在 localDoc / merge 里写它的样子）
    enum Name: String, CaseIterable, Sendable {
        case watchlist, progress, playback, preferences
        /// 外接影片看到哪儿、想看，和「Cuven 云端」同意没有。只在同意以后写（ExternalCloud）
        case external
    }

    /// 播放设置：音轨字幕偏好、自动播放下一集、自动跳过片头、自动降低画质、插帧、网络速度自动调整（网络速度本身在 profile 里）。
    /// 「改进兼容性」的档位不同步（2026-12-21）：它跟着这台机器走（只有旧机型能选），iPad（第 9 代）选的「标准」不该跟到新手机上
    static let playbackKeys = ["cuven_pref_audio", "cuven_pref_subtitle", "autoplay_next",
                               "frame_interpolation_v2", "frame_interpolation_hdr_v2", "frame_interpolation_neural_v2",
                               "cuven_network_speed_auto", "auto_skip_intro", "cuven_auto_ease"]
    /// 其余偏好：晃动报告问题
    static let preferenceKeys = ["cuven_shake_feedback"]

    private static let ownerKey = "cuven_sync_owner"
    private static let timesKey = "cuven_sync_pref_times"

    private weak var model: AppModel?
    /// 现在同步的是谁（账户编号）
    private var user: String?
    /// 每份集合最后一次和云端对齐时的版本：.absent = 云端还没有；没有这一项 = 还不知道（先拉）
    private enum Known { case absent, version(String) }
    private var known: [Name: Known] = [:]
    private var dirty: Set<Name> = []
    /// 本机改的次数：写上去那一刻要是又改了，就还算没写完
    private var edits: [Name: Int] = [:]
    private var timers: [Name: Task<Void, Never>] = [:]
    private var busy: Set<Name> = []
    private var again: Set<Name> = []
    /// 拿来的那一份没用上（正忙着写）：写完重新拿
    private var stale: Set<Name> = []
    /// 上次拉到的那一份是什么时候去拿的。没拉到的不算：刚唤醒、网还没接上时那一次不能挡住后面的
    private var lastPull = Date.distantPast
    /// 正在整份拉的那一次（换了人的作废，按次数认）
    private var pulling: Task<Void, Never>?
    private var pulls = 0
    /// 拉到了、还没合进本机的
    private var unmerged: Set<Name> = []
    /// 设置那几项上一次看到的值（UserDefaults 一变就比一下，看是哪一项变了）
    private var snapshot: [String: PrefEntry] = [:]
    private var times: [String: Int64] = [:]
    private var observer: NSObjectProtocol?

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.timesKey), let t = try? JSONDecoder().decode([String: Int64].self, from: d) {
            times = t
        }
    }

    // MARK: 开始、停

    /// App 一打开（CuvenApp）：接上片单和进度；登录着就开始
    func attach(_ m: AppModel) {
        guard model == nil else { return }
        model = m
        for k in Self.playbackKeys + Self.preferenceKeys { snapshot[k] = Self.read(k) }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsChanged() }
        }
        if let uid = user ?? TokenBroker.stored()?.userId { begin(uid) }
    }

    func signedIn(_ uid: String) {
        user = uid
        if model != nil { begin(uid) }
    }

    func signedOut() {
        user = nil
        forgetPulls()
        known = [:]
        dirty = []
        for t in timers.values { t.cancel() }
        timers = [:]
        ExternalCloud.shared.signedOut()
    }

    private func begin(_ uid: String) {
        guard !DemoData.enabled, let m = model else { return }
        // 本机的数据是谁的：换了人 → 上一位的片单、进度清掉；设置是这台设备的，只是改的时间清零（这个账户云端的为准）
        let owner = UserDefaults.standard.string(forKey: Self.ownerKey)
        if let owner, owner != uid {
            m.watchlist.resetLocal()
            m.playback.resetLocal()
            times = [:]
            saveTimes()
        }
        UserDefaults.standard.set(uid, forKey: Self.ownerKey)
        user = uid
        forgetPulls()
        known = [:]
        dirty.remove(.external)
        ExternalCloud.shared.begin(uid, m)
        pullAll()
    }

    /// 回到前台：离上次拉超过一分钟就再拉
    func appActive() {
        ExternalCloud.shared.appActive()
        CloudNudge.shared.settled()
        guard user != nil, Date().timeIntervalSince(lastPull) > (CloudNudge.shared.isShared ? 10 : 60) else { return }
        pullAll()
    }

    /// 收件箱刚连上（WatchInboxStore）：网是通的。断着的那一会儿别的设备可能改过、这台没写成的也还欠着，
    /// 不看离上次多久，再拉一遍（合并时顺手补写）。正在拉的等它，拉到了的不重来。
    /// 正放着影片：和别的设备叫来的一样，看到哪儿、播放设置等关了播放器再动
    func reconnected() {
        ExternalCloud.shared.appActive()
        guard user != nil, !DemoData.enabled else { return }
        if PlayerCoordinator.shared.isOpen { return CloudNudge.shared.heard(Name.allCases.map(\.rawValue)) }
        Task {
            await pulling?.value
            guard Date().timeIntervalSince(lastPull) > 1 else { return }
            pullAll()
        }
    }

    /// 要接着放「最后看的那一部」之前：离上次拉到超过十秒的再拉一次，等它合进来，最多等 seconds 秒。
    /// 刚拿起来的 iPad 记着的还是它自己上一次看到的：拿旧的去放，另一台上新的位置会被盖回去。
    /// 没有网的不等；网刚接上、这一次没拉到的隔半秒再试
    func caughtUp(within seconds: Double) async {
        guard user != nil, !DemoData.enabled else { return }
        let until = Date().addingTimeInterval(seconds)
        func behind() -> Bool { pulling != nil || Date().timeIntervalSince(lastPull) > 10 || !unmerged.isDisjoint(with: [.progress, .external]) }
        var again = Date.distantPast
        while behind(), !NetworkAuto.shared.offline, Date() < until {
            if pulling == nil, Date().timeIntervalSince(lastPull) > 10, Date() >= again {
                pullAll()
                again = Date().addingTimeInterval(0.5)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 退到后台：没写上去的马上写（向系统多要一点时间）
    func appBackground() {
        guard user != nil else { return }
        let bg = BackgroundTask()
        bg.id = UIApplication.shared.beginBackgroundTask(withName: "cuven-sync") {
            MainActor.assumeIsolated { bg.end() }
        }
        let names = Array(dirty)
        Task {
            for n in names {
                timers[n]?.cancel()
                timers[n] = nil
                await runNow(n)
            }
            await ExternalCloud.shared.flush()
            bg.end()
        }
    }

    // MARK: 本机改了

    /// 片单、进度改了（Stores 调）：等一会儿再写，连着改只写一次。
    /// 进度放着时每 5 秒来一次：已经有一个在等的就不重新计时 —— 以前每次都从头等，一直放着就一次也写不上去，
    /// 换设备接着看会退回几十分钟以前。放着时一分钟写一次，停下、关掉播放器马上写（progressSettled）
    /// 不在放片时改的进度（清除、移除）只等 2 秒：人正看着另一台。
    /// 外接的分不出是不是放着：别的设备放片时，这台也会从服务器收到进度，照旧一分钟；soon：点了「想看」、拿掉了几条，马上写
    func touch(_ n: Name, soon: Bool = false) {
        guard user != nil, !DemoData.enabled else { return }
        dirty.insert(n)
        edits[n, default: 0] += 1
        let slow = n == .progress ? PlayerCoordinator.shared.isOpen : n == .external && !soon
        if slow, timers[n] != nil { return }
        write(n, after: slow ? 60 : 2)
    }

    /// 影片停下来、关掉了：换设备接着看多半就在这时候，进度马上写上去
    func progressSettled() {
        guard user != nil, !DemoData.enabled else { return }
        write(.progress, after: 1.5)
        write(.external, after: 1.5)
        CloudNudge.shared.settled()
    }

    /// 要写的写完了没有（退到后台、断开收件箱之前）：最多等五秒
    func wrote() async {
        for _ in 0..<25 where user != nil && !(dirty.isEmpty && busy.isEmpty) { try? await Task.sleep(for: .milliseconds(200)) }
    }

    /// 马上写（同意、关掉「Cuven 云端」）
    func push(_ n: Name) {
        guard user != nil, !DemoData.enabled else { return }
        timers[n]?.cancel()
        timers[n] = nil
        dirty.insert(n)
        edits[n, default: 0] += 1
        schedule(n)
    }

    private func write(_ n: Name, after seconds: Double) {
        timers[n]?.cancel()
        timers[n] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.timers[n] = nil
            if self.dirty.contains(n) { self.schedule(n) }
        }
    }

    /// UserDefaults 变了：同步的那几项哪一项变了，就记下改的时间
    private func defaultsChanged() {
        guard user != nil else { return }
        let now = CloudClock.now
        var touched: Set<Name> = []
        for (n, keys) in [(Name.playback, Self.playbackKeys), (Name.preferences, Self.preferenceKeys)] {
            for k in keys {
                let cur = Self.read(k)
                if cur == nil && snapshot[k] == nil { continue }
                if let cur, cur.sameValue(snapshot[k]) { continue }
                snapshot[k] = cur
                times[k] = now
                touched.insert(n)
            }
        }
        guard !touched.isEmpty else { return }
        saveTimes()
        for n in touched { touch(n) }
    }

    // MARK: 拉、合并、写

    private func pullAll() {
        guard let uid = user, pulling == nil else { return }
        let at = Date(), turn = pulls
        pulling = Task {
            let got = await CloudData.getMany(Name.allCases.map(\.rawValue))
            guard turn == pulls, user == uid else { return }
            pulling = nil
            guard case .success(let docs) = got else { return }
            lastPull = at
            unmerged = Set(Name.allCases)
            for n in Name.allCases {
                let doc = docs[n.rawValue] ?? CloudData.Doc(version: nil, value: nil)
                schedule(n, remote: doc)
            }
        }
    }

    /// 换了人、退出登录：还没回来的那一次不要了
    private func forgetPulls() {
        pulls += 1
        pulling = nil
        unmerged = []
        lastPull = .distantPast
    }

    /// 别的设备刚写过这几份（CloudNudge）：只拉它们
    func pull(_ names: [Name]) {
        guard let uid = user, !DemoData.enabled, !names.isEmpty else { return }
        Task {
            guard case .success(let docs) = await CloudData.getMany(names.map(\.rawValue)), user == uid else { return }
            for n in names { schedule(n, remote: docs[n.rawValue] ?? CloudData.Doc(version: nil, value: nil), nudged: true) }
        }
    }

    /// 同一份集合一次只做一件事；正在做的时候又来了，做完再来一遍
    private func schedule(_ n: Name, remote: CloudData.Doc? = nil, nudged: Bool = false) {
        if busy.contains(n) {
            again.insert(n)
            if remote != nil { stale.insert(n) }
            return
        }
        busy.insert(n)
        Task {
            await work(n, remote: remote, nudged: nudged)
            busy.remove(n)
            guard again.remove(n) != nil else { return }
            if stale.remove(n) != nil { known[n] = nil }
            schedule(n)
        }
    }

    private func runNow(_ n: Name) async {
        guard !busy.contains(n) else { return }
        busy.insert(n)
        await work(n, remote: nil)
        busy.remove(n)
    }

    /// nudged：别的设备叫来拿的。合并以后顺手写回去的不再叫它：两边对不齐时会没完没了地互相叫
    private func work(_ n: Name, remote first: CloudData.Doc?, nudged: Bool = false) async {
        guard let uid = user else { return }
        let quiet = nudged && !dirty.contains(n)
        var remote = first
        if remote == nil, known[n] == nil {
            // 还不知道云端那一份：先拉
            guard case .success(let d) = await CloudData.get(n.rawValue), user == uid else { return }
            remote = d
        }
        for _ in 0..<4 {
            guard user == uid, model != nil else { return }
            let gen = edits[n, default: 0]
            let raw: Data
            let base: CloudData.Base
            if let r = remote {
                let done = merge(n, r.value)
                unmerged.remove(n)
                guard let (merged, push) = done else { return }
                known[n] = r.version.map { Known.version($0) } ?? Known.absent
                guard push else {
                    if edits[n, default: 0] == gen { dirty.remove(n) }
                    return
                }
                raw = merged
                base = r.version.map { CloudData.Base.version($0) } ?? CloudData.Base.absent
            } else {
                // 本机改了、云端的版本知道：直接带着版本写（被抢先了再合并）
                guard dirty.contains(n), let local = localDoc(n), let k = known[n] else { return }
                raw = local
                switch k {
                case .absent: base = .absent
                case .version(let v): base = .version(v)
                }
            }
            switch await CloudData.put(n.rawValue, raw: raw, base: base) {
            case .saved(let v):
                guard user == uid else { return }
                known[n] = v.isEmpty ? nil : Known.version(v)
                if edits[n, default: 0] == gen { dirty.remove(n) }
                if !quiet { CloudNudge.shared.tell(n.rawValue) }
                return
            case .conflict(let cur):
                remote = cur                                     // 别的设备刚改过：拿它那一份再合并
            case .failed:
                return                                           // 断网之类：还算没写，下次改动 / 回到前台再来
            }
        }
    }

    // MARK: 每份集合的样子

    /// 本机这一份（编好的 JSON）
    private func localDoc(_ n: Name) -> Data? {
        guard let m = model else { return nil }
        switch n {
        case .watchlist: return try? CloudData.encoder.encode(m.watchlist.cloudDoc())
        case .progress: return try? CloudData.encoder.encode(m.playback.cloudDoc())
        case .playback: return try? CloudData.encoder.encode(localPrefs(Self.playbackKeys))
        case .preferences: return try? CloudData.encoder.encode(localPrefs(Self.preferenceKeys))
        case .external: return ExternalCloud.shared.upload()
        }
    }

    /// 云端那一份合进本机（写回本机，不再触发上传）；回合并好的那一份、要不要写回云端（和云端的不一样才写）
    private func merge(_ n: Name, _ remote: Data?) -> (Data, Bool)? {
        guard let m = model else { return nil }
        switch n {
        case .watchlist:
            let r = remote.flatMap { try? CloudData.decoder.decode(WatchlistDoc.self, from: $0) }
            let merged = CloudMerge.watchlist(m.watchlist.cloudDoc(), r ?? .empty)
            m.watchlist.applyCloud(merged)
            guard let raw = try? CloudData.encoder.encode(merged) else { return nil }
            return (raw, merged != r)
        case .progress:
            let r = remote.flatMap { try? CloudData.decoder.decode(ProgressDoc.self, from: $0) }
            let merged = CloudMerge.progress(m.playback.cloudDoc(), r ?? .empty)
            m.playback.applyCloud(merged)
            guard let raw = try? CloudData.encoder.encode(merged) else { return nil }
            return (raw, merged != r)
        case .external:
            return ExternalCloud.shared.merge(remote)
        case .playback, .preferences:
            let keys = n == .playback ? Self.playbackKeys : Self.preferenceKeys
            let r = remote.flatMap { try? CloudData.decoder.decode(PrefsDoc.self, from: $0) }
            let merged = CloudMerge.prefs(localPrefs(keys), r ?? .empty)
            applyPrefs(merged, keys: keys)
            guard let raw = try? CloudData.encoder.encode(merged) else { return nil }
            return (raw, merged != r)
        }
    }

    // MARK: 设置那几项

    private func localPrefs(_ keys: [String]) -> PrefsDoc {
        var values: [String: PrefEntry] = [:]
        for k in keys {
            guard var e = Self.read(k) else { continue }
            e.t = times[k] ?? 0
            values[k] = e
        }
        return PrefsDoc(values: values)
    }

    /// 合并好的写回 UserDefaults（先改快照：UserDefaults 的变更通知晚一点才到，到了也不当成本机改的）
    private func applyPrefs(_ doc: PrefsDoc, keys: [String]) {
        var changed = false
        for k in keys {
            guard let e = doc.values[k] else { continue }
            if times[k] != e.t {
                times[k] = e.t
                changed = true
            }
            let cur = Self.read(k)
            guard !e.sameValue(cur) else { continue }
            snapshot[k] = e
            let d = UserDefaults.standard
            if let b = e.b { d.set(b, forKey: k) }
            else if let i = e.i { d.set(i, forKey: k) }
            else if let v = e.d { d.set(v, forKey: k) }
            else if let s = e.s { d.set(s, forKey: k) }
        }
        if changed { saveTimes() }
    }

    private func saveTimes() {
        if let d = try? JSONEncoder().encode(times) { UserDefaults.standard.set(d, forKey: Self.timesKey) }
    }

    /// UserDefaults 里这一项现在的值（时间填 0）。没设过是 nil
    private static func read(_ k: String) -> PrefEntry? {
        guard let o = UserDefaults.standard.object(forKey: k) else { return nil }
        if let s = o as? String { return PrefEntry(t: 0, s: s) }
        if let n = o as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return PrefEntry(t: 0, b: n.boolValue) }
            if CFNumberIsFloatType(n as CFNumber) { return PrefEntry(t: 0, d: n.doubleValue) }
            return PrefEntry(t: 0, i: n.intValue)
        }
        return nil
    }
}

/// 退到后台时向系统多要的那一点时间（到点或写完就交回去）
@MainActor
private final class BackgroundTask {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
