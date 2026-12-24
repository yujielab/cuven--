import Foundation
import Observation

/// 「Cuven Smart Library」（以前叫「我的服务器」）交给 Cuven Max Cloud（以前叫「Cuven 云端」，注释里简写成云端）的那一份：换设备时自动恢复、后台监控、一起看都靠它。
///
/// 用户要求「一键同意不要分很多」：只问一次，点了「同意」对现在的、以后加的服务器都算数；
/// 「Cuven Smart Library」里只有一个开关，关掉就把云端存的全部删掉。
///
/// · 服务器（地址、登录凭证、挑过的库）和遥测交给房间服务的保管处（/v1/servers）；
/// · 看到哪儿、想看、同意的那一刻在账户数据的 external 里（CloudSync 读写，这里出内容、管合并）；
/// · 没同意以前只拿、不传：换了设备要先看这个账户同意过没有。
/// 后台没上线、没有网：一声不响，过后再试
@MainActor
@Observable
final class ExternalCloud {
    static let shared = ExternalCloud()

    /// 同意过，没关掉
    private(set) var agreed = false
    /// 同意的是第 2 版说明：影片列表能和同一台服务器的别的用户合着用（ExternalPool）。只有它看这一项，
    /// 以前那一版上同意过的，那时说好的几样（同步、监控、分享）照旧
    private(set) var pools = false
    /// 登录着的是谁。演示、没登录的是 nil：不问，也没有开关
    private(set) var user: String?
    /// 每台服务器在线没有：云端查的；只有家里连得上的是这台设备自己查的
    private(set) var health: [String: CloudHealth] = [:]
    /// 云端被它拦在外面、这台设备自己去看也被拦的
    private(set) var refused: Set<String> = []
    /// 换设备刚摆出来、正排着登录的
    private(set) var entering: [String: Entry] = [:]

    /// 按账户存在本机的。没有地址、口令
    struct State: Codable {
        var consent: Int64?
        var withdrawn: Int64?
        /// 同意的是哪一版说明；没有 = 第 1 版
        var terms: Int?
        /// 同意着以前那一版的，新的哪一版问过、说了「暂不」：不再自己弹出来问
        var passed: Int?
        /// 问过了；说了「暂不」或者关掉了（不再自己弹出来问）
        var asked = false
        var declined = false
        /// 关掉了、云端还没删成：是什么时候关的
        var erase: Int64?
        /// 保管处记下同意了
        var told = false
        /// 别的设备关掉的：到这时候（秒）替它看一眼云端真的清空了没有。那台可能没说成，也可能再没打开过
        var sweep: Double?
        /// 这次同意是在这台设备上点的：什么时候（秒，这台自己的钟，只拿来算过了多久）。从账户里来的没有
        var tapped: Double?
        /// 这台设备上移除了、还没告诉云端的
        var removals: [String: Int64] = [:]
        /// 云端说移除了的
        var gone: [String: Int64] = [:]
        /// 外接影片：看完、拿掉的，想看里拿掉的
        var tombs: [String: Int64] = [:]
        var dropped: [String: Int64] = [:]
        var health: [String: CloudHealth] = [:]
        /// 每台新加入的里见过哪些
        var seen: [String: [String]] = [:]
        var events: [CloudEvent] = []
        /// 云端说登录不认了、被拦了的，这台设备自己看过的是从什么时候起的那一次、结果怎样
        var looked: [String: Look]?
        /// 有新加入的、最新那一排还没重读的那几台
        var fresh: Set<String>?
        /// 上次拿、上次带口令拿是什么时候（秒）
        var pulled = 0.0
        var opened = 0.0
    }

    struct Look: Codable, Equatable {
        enum End: String, Codable { case looking, fine, refused, other }
        var since: Int64
        var end: End
    }

    /// 正登录着的这台：云端那一份是什么时候的；除了登录换来的那几项，内容是什么样子
    struct Entry: Equatable {
        var at: Int64
        var bare: String
    }

    /// 每台服务器这份内容是什么时候改的、交上去没有。指纹是连口令一起算的：放钥匙串
    struct Mark: Codable, Equatable {
        var content: String
        var at: Int64
        var sent: Bool
    }

    @ObservationIgnored private(set) var state = State()
    @ObservationIgnored private var marks: [String: Mark] = [:]
    @ObservationIgnored private weak var model: AppModel?
    /// 换了人、关掉了加一：手上那一轮做完眼前这个请求就停
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var again = false
    @ObservationIgnored private var wantsPull = false
    /// 后台没上线、连不上：到这时候以前不自己去试
    @ObservationIgnored private var quiet = Date.distantPast
    /// 看过这个账户在云端同意没有了
    @ObservationIgnored private var checked = false
    @ObservationIgnored private var asking: Task<Bool, Never>?
    /// 上次看到的：名单里有哪几台、外接影片的进度和想看。少了的就是这台设备上拿掉的
    @ObservationIgnored private var listed: Set<String> = []
    /// 名单看过一遍了：这以后多出来的是新加的，少了的是移除的
    @ObservationIgnored private var based = false
    @ObservationIgnored private var entries: [String: WatchEntry] = [:]
    @ObservationIgnored private var items: [String: WatchItem] = [:]
    /// 云端 external 现在的样子（上次合出来的）
    @ObservationIgnored private var copy = ExternalDoc()
    /// 发请求的（测试里换成假的）
    @ObservationIgnored var send: (_ user: String, _ method: String, _ path: String, _ body: Data?) async -> (Int, Data) = ExternalCloudAPI.send

    private static func key(_ user: String) -> String { "cuven.external.cloud.\(user)" }
    private static func marksItem(_ user: String) -> String { "external-cloud-\(user)" }
    /// 现在的说明是哪一版。2（2026-12-23）：影片列表给同一台服务器的别的用户用（ExternalPool）
    private static let version = 2
    /// 哪样功能从哪一版起能用：以后说明再出新的，以前同意过的那几样不跟着停
    private static let poolsSince = 2
    private var terms: Int { agreed ? state.terms ?? 1 : 0 }

    // MARK: 开始、停（CloudSync 叫）

    func begin(_ uid: String, _ m: AppModel) {
        stop()
        model = m
        user = uid
        if let d = UserDefaults.standard.data(forKey: Self.key(uid)), let s = try? JSONDecoder().decode(State.self, from: d) { state = s }
        if let d = Keychain.get(account: Self.marksItem(uid)), let l = try? JSONDecoder().decode([String: Mark].self, from: d) { marks = l }
        agreed = ExternalDoc.agreed(state.consent, state.withdrawn)
        pools = terms >= Self.poolsSince
        health = agreed ? state.health : [:]
        sum()
        (entries, items) = mine()
        watch()
        kick(pull: true, after: 1)
        freshen()
    }

    func signedOut() {
        stop()
        user = nil
    }

    private func stop() {
        epoch += 1
        watching += 1
        ExternalPool.shared.stop()
        timer?.cancel()
        (timer, again, wantsPull, checked, quiet) = (nil, false, false, false, .distantPast)
        (state, marks, agreed, pools, health) = (State(), [:], false, false, [:])
        (listed, based, entries, items, copy) = ([], false, [:], [:], ExternalDoc())
        refused = []
        halt()
    }

    func appActive() {
        ExternalGifts.shared.refresh()
        freshen()
        guard user != nil, state.erase != nil || state.sweep != nil || (Date().timeIntervalSince1970 - state.pulled > 600 && Date() >= quiet) else { return }
        kick(pull: true)
    }

    /// 别的设备改了名单，或者云端看到变了（CloudNudge）：马上去拿
    func nudged() {
        guard agreed, Date() >= quiet else { return }
        kick(pull: true)
    }

    /// 退到后台：没交的服务器、攒着的遥测一起发掉，再是影片列表
    func flush() async {
        if user != nil, agreed, !state.events.isEmpty || !state.removals.isEmpty || marks.values.contains(where: { !$0.sent }) {
            flushing = true
            kick(pull: false)
            await running?.value
        }
        await ExternalPool.shared.flush()
    }
    @ObservationIgnored private var flushing = false

    private func save() {
        guard let user, let d = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(d, forKey: Self.key(user))
    }

    private func saveMarks() {
        guard let user else { return }
        if marks.isEmpty { Keychain.delete(account: Self.marksItem(user)) }
        else if let d = try? JSONEncoder().encode(marks) { _ = Keychain.set(d, account: Self.marksItem(user)) }
    }

    // MARK: 同意、关掉

    /// 要用到云端的地方（一起看）先走这里：没同意过的问一次。回同意没有
    func consent() async -> Bool {
        guard let uid = user else { return false }
        if agreed { return true }
        await look()
        guard user == uid else { return false }
        return agreed ? true : await ask()
    }

    /// 「Cuven Smart Library」打开着、里面有服务器：没问过的问一次。同意着以前那一版的，新的一版也问一次
    func offer() async {
        guard user != nil, isUnasked else { return }
        await look()
        guard user != nil, checked, isUnasked, ExternalStore.shared.user == user, ExternalStore.shared.servers.contains(where: \.kind.joinsCloud) else { return }
        _ = await ask()
    }

    /// 问过了，不愿意（或者后来关掉了）：和服务器有关的什么都不交
    var isDeclined: Bool { !agreed && state.declined }

    private var isUnasked: Bool { agreed ? terms < Self.version && (state.passed ?? 0) < Self.version : !state.declined }

    /// 要交东西给云端之前（分享）：它记下同意了没有。刚点「同意」的那一下可能还在路上；again：它说没记着，再告诉它一次
    func confirmed(again: Bool = false) async -> Bool {
        guard agreed else { return false }
        if again { state.told = false; save() }
        if !state.told { kick(pull: true) }
        // 那一轮做完了还没记下：后台没上线、连不上
        while agreed, !state.told, running != nil, !Task.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
        return agreed && state.told
    }

    /// 刚登录：别的设备上也许同意过了，等一下
    private func look() async {
        for _ in 0..<20 where terms < Self.version && !checked && !Task.isCancelled { try? await Task.sleep(nanoseconds: 200_000_000) }
    }

    /// 开关打开了、要用「快速添加」：先给看交出去的是哪些，点了「同意」才算。同意着以前那一版的也再看一次（看 pools 变没变）
    func turnOn() async { if !pools { _ = await ask() } }

    private func ask() async -> Bool {
        if let asking { return await asking.value }
        let uid = user
        let job = Task { () -> Bool in
            // 没弹出来（上面盖着别的）：不算问过
            guard let yes = await ExternalCloudPrompt.ask(), user == uid, uid != nil else { return false }
            state.asked = true
            if yes { await agree() } else {
                // 同意着以前那一版的：照旧，只记下新的一版问过了
                if agreed { state.passed = Self.version } else { state.declined = true }
                save()
            }
            return agreed
        }
        asking = job
        defer { asking = nil }
        return await job.value
    }

    func agree() async {
        guard user != nil, terms < Self.version else { return }
        // 同意着以前那一版的：还是那一次同意，换成新的一版。时间不动，别的设备不当成关掉又打开的
        if !agreed { state.consent = max(CloudClock.now, (state.withdrawn ?? 0) + 1) }
        state.terms = Self.version
        (state.asked, state.declined, state.told, state.tapped) = (true, false, false, Date().timeIntervalSince1970)
        if agreed {
            save()
            pooled()
            kick(pull: true)
        } else { started() }
        CloudSync.shared.push(.external)
    }

    /// 同意的是哪一版变了：影片列表那一份跟着开、跟着停
    private func pooled() {
        let now = terms >= Self.poolsSince
        guard now != pools else { return }
        pools = now
        if now { ExternalPool.shared.agreed() } else { ExternalPool.shared.stop() }
    }

    /// 同意了（在这台点的，或者账户里本来就是）：现有的服务器都算进去
    private func started() {
        agreed = true
        health = state.health
        sum()
        (entries, items) = mine()
        stamp()
        save()
        kick(pull: true)
        // 服务器没写编号的那些，封面和字标这就可以补了
        ExternalStore.shared.ask()
        pooled()
    }

    /// 关掉：本机先停，再让云端把存的全部删掉。没删成的（没网）记着，连上了接着删
    func withdraw() async {
        guard user != nil, agreed else { return }
        let at = max(CloudClock.now, (state.consent ?? 0) + 1)
        ended(at)
        state.erase = at
        save()
        CloudSync.shared.push(.external)
        erasing = true
        kick(pull: false)
        await running?.value
    }
    /// 刚点的关掉：马上删，不用先看别处是不是又打开了
    @ObservationIgnored private var erasing = false

    /// 停下来：记着的、攒着的都不要了
    private func ended(_ at: Int64) {
        epoch += 1
        timer?.cancel()
        agreed = false
        (health, refused) = ([:], [])
        halt()
        marks = [:]
        saveMarks()
        var s = State()
        (s.consent, s.withdrawn, s.asked, s.declined, s.erase) = (state.consent, max(at, state.withdrawn ?? 0), true, true, state.erase)
        state = s
        copy = ExternalDoc()
        save()
        pooled()
        // 分享跟着停了
        ExternalShare.shared.withdrawn()
    }

    /// 云端说已经关掉了（别的设备关的，后台清掉的）：这台也停，账户数据里那一份跟着关
    private func closed(_ at: Int64) {
        ended(max(at, state.consent ?? 0))
        CloudSync.shared.push(.external)
    }

    // MARK: 服务器加了、改了、删了

    /// ExternalStore 存名单、换令牌时叫：该交的重新交
    func serversChanged() {
        guard agreed, ready else { return }
        if stamp() { kick(pull: false, after: 2) }
    }

    private var ready: Bool { user != nil && ExternalStore.shared.user == user }

    /// 保管处里有没有这一台（ExternalPool 拿它的编号去说是哪台）
    func holds(_ id: String) -> Bool { agreed && state.told && marks[id]?.sent == true }

    /// 和上次比：哪几台的内容变了、哪几台没有了。回有没有要交的
    @discardableResult
    private func stamp() -> Bool {
        guard agreed, ready, let user else { return false }
        let store = ExternalStore.shared, now = CloudClock.now, before = marks, ids = Set(store.servers.filter(\.kind.joinsCloud).map(\.id))
        for id in listed.subtracting(ids) {
            state.removals[id] = max(now, (marks[id]?.at ?? 0) + 1)
            (marks[id], state.health[id], state.seen[id], health[id]) = (nil, nil, nil, nil)
            entering[id] = nil
            state.looked?[id] = nil
            state.fresh?.remove(id)
        }
        for s in store.servers where s.kind.joinsCloud {
            let secret = ExternalVault.load(user, s.id) ?? ExternalSecret(), one = CloudServer(s, secret), content = one.mark
            state.removals[s.id] = nil
            // 换设备刚登录好的：换来的令牌是这台自己的，不用又交一遍。这当中人改过的照样交
            if let e = entering[s.id], e.bare == one.bare {
                marks[s.id] = Mark(content: content, at: e.at, sent: true)
                continue
            }
            if let m = marks[s.id] {
                // 密码不对、等人重新输的：手上这份口令是坏的，不拿它盖掉云端的
                guard m.content != content, secret.stale != true else { continue }
                marks[s.id] = Mark(content: content, at: max(now, m.at + 1), sent: false)
            } else {
                // 移除以后又加回来的，要比移除的那一刻晚
                let fresh = based && !listed.contains(s.id)
                marks[s.id] = Mark(content: content, at: max(CloudClock.ms(s.added), fresh ? (state.gone[s.id] ?? 0) + 1 : 0), sent: false)
            }
        }
        (listed, based) = (ids, true)
        if marks != before { saveMarks() }
        save()
        return !state.removals.isEmpty || marks.values.contains { !$0.sent }
    }

    // MARK: 一轮：该删的删、该交的交、该拿的拿

    private func kick(pull: Bool, after seconds: Double = 0) {
        wantsPull = wantsPull || pull
        timer?.cancel()
        timer = nil
        guard seconds > 0 else { return start() }
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            guard !Task.isCancelled else { return }
            self?.start()
        }
    }

    /// 一次只跑一轮：正在跑的时候又来了，跑完再来。关掉时靠它：手上那个「交上去」做完了才发「全部删掉」
    private func start() {
        guard running == nil else { again = true; return }
        running = Task {
            var turns = 0
            repeat {
                again = false
                await round()
                turns += 1
            } while again && turns < 8
            running = nil
        }
    }

    private func round() async {
        let mine = epoch
        guard let uid = user else { return }
        func live() -> Bool { mine == epoch && user == uid }
        if let t = state.sweep, Date().timeIntervalSince1970 >= t {
            state.sweep = nil
            if !agreed, state.erase == nil { state.erase = state.withdrawn }
            save()
        }
        if state.erase != nil {
            guard await erase(uid, live), live() else { return }
        }
        stamp()
        let pull = wantsPull, now = flushing
        wantsPull = false
        flushing = false
        held = nil
        guard agreed, pull || now || Date() >= quiet else { return }
        if !state.told, pull, state.tapped == nil {
            guard await glance(uid, live), live() else { return }
        }
        if !state.told {
            guard await tell(uid, live), live() else { return held = nil }
        }
        // 正要移除的：刚拿来的名单里还有它，不能照着又加回来
        held?.all.servers.removeAll { s in s.id.map { state.removals[$0] != nil } ?? false }
        for (id, at) in state.removals {
            let (code, _) = await send(uid, "DELETE", "/v1/servers/\(id)?at=\(at)", nil)
            guard live() else { return }
            if (200..<300).contains(code) || code == 409 { state.removals[id] = nil; save() } else if rest(code) { return }
        }
        if pull {
            guard await self.pull(uid, live), live() else { return }
            // 名单、清单读进来以前说不准的那几条，这时候补上
            if agreed, ExternalDoc.merge(localDoc(), copy) != copy { CloudSync.shared.touch(.external) }
        }
        guard await hand(uid, live), live() else { return }
        await report(uid, live)
    }

    /// 后台没上线、限流、连不上：歇十分钟
    private func rest(_ code: Int) -> Bool {
        guard code == 0 || code == 401 || code == 404 || code == 429 || code >= 500 else { return false }
        quiet = Date().addingTimeInterval(600)
        return true
    }

    private static func json(_ o: [String: Any]) -> Data? { try? JSONSerialization.data(withJSONObject: o) }

    private struct Trouble: Decodable { var error: String?; var withdrawn: Int64?; var now: Int64? }
    private static func trouble(_ d: Data) -> Trouble { (try? JSONDecoder().decode(Trouble.self, from: d)) ?? Trouble() }

    /// 全部删掉。隔了一阵再试的：先看看别的设备是不是又打开了，是的话那边后来的那一次算数
    private func erase(_ uid: String, _ live: () -> Bool) async -> Bool {
        guard let at = state.erase else { return true }
        if !erasing {
            let (code, d) = await send(uid, "GET", "/v1/servers", nil)
            guard live(), code == 200, let s = try? JSONDecoder().decode(CloudServers.self, from: d) else { return false }
            guard let c = s.consent, c <= at else { state.erase = nil; save(); return true }
        }
        erasing = false
        let (code, d) = await send(uid, "DELETE", "/v1/servers", nil)
        guard live(), code == 200 else { return false }
        state.erase = nil
        state.told = false
        // 云端的钟快一些：这台再同意时要比它记的晚
        if let w = Self.trouble(d).withdrawn, w > state.withdrawn ?? 0 {
            state.withdrawn = w
            if agreed { state.consent = max(state.consent ?? 0, w + 1) }
            CloudSync.shared.push(.external)
        }
        save()
        return true
    }

    /// 同意是从账户里来的（刚换了设备）：保管处多半早就记着，名单也正要拿。先拿，记着的就不用再说一遍；
    /// 这台设备上还一台都没有的，连口令一起拿，省两趟。回 false：没连上，先别往下做了
    private func glance(_ uid: String, _ live: () -> Bool) async -> Bool {
        let bare = ready && ExternalStore.shared.servers.isEmpty && state.opened == 0, now = Date().timeIntervalSince1970
        if bare { state.opened = now; save() }
        let (code, d) = await send(uid, "GET", bare ? "/v1/servers?secrets=1" : "/v1/servers", nil)
        guard live() else { return false }
        if bare, code == 429 { state.opened = now + 6 * 3600; save(); return true }
        guard code == 200, let all = try? JSONDecoder().decode(CloudServers.self, from: d) else { return !rest(code) }
        if let c = all.consent {
            held = (all, bare)
            // 记着的是更早的那一次、以前那一版的：名单照用，同意还要说一遍
            if c >= state.consent ?? 0, all.terms ?? 1 >= state.terms ?? 1 { state.told = true }
        } else if bare { state.opened = 0 }              // 没有同意，也就没给口令，不算拿过
        save()
        return true
    }
    /// 刚拿来、这一轮还没用的名单；full：带着口令
    @ObservationIgnored private var held: (all: CloudServers, full: Bool)?

    /// 告诉保管处同意了。它关掉过的话，要说得出最后一次是什么时候关的才算数（几台设备的钟不一样，不拿时刻比先后）
    private func tell(_ uid: String, _ live: () -> Bool) async -> Bool {
        var seen = state.withdrawn
        for turn in 0..<2 {
            guard let at = state.consent else { return false }
            var version = state.terms ?? 1, consent: [String: Any] = ["version": version, "at": at]
            if let seen { consent["withdrawn"] = seen }
            var (code, d) = await send(uid, "PUT", "/v1/servers", Self.json(["consent": consent]))
            while code == 400, version > 1, live() {
                // 后台还是老的，不认这么新的：一版一版往回，说到它认得的，那一版的几样照常能用。要用到影片列表时再说一次（ExternalPool.ask）
                version -= 1
                consent["version"] = version
                (code, d) = await send(uid, "PUT", "/v1/servers", Self.json(["consent": consent]))
            }
            guard live() else { return false }
            if (200..<300).contains(code) { state.told = true; save(); return true }
            let why = Self.trouble(d)
            guard code == 409, let w = why.withdrawn else { _ = rest(code); return false }
            // 等回话的这会儿，别的设备新点的同意到了：按新的那次再来
            guard state.consent == at else { again = true; return false }
            guard let tapped = state.tapped else {
                // 从账户里来的同意：点的那台可能正要告诉云端，过一阵再看；比关掉的还早的就是关掉了
                if w < at { quiet = Date().addingTimeInterval(600) } else { closed(w) }
                return false
            }
            // 在这台点的，按点了多久算：关掉以后才点的，只是这台还不知道它是什么时候关的，说对了再来一次；关掉以前点的不算
            let age = max(0, Date().timeIntervalSince1970 - tapped) * 1000
            guard turn == 0, Double(why.now ?? CloudClock.now) - age > Double(w) - 5000 else { closed(w); return false }
            seen = w
            if w >= at { state.consent = w + 1; save(); CloudSync.shared.push(.external) }
        }
        return false
    }

    /// 改过的交上去。回 false：先别往下做了
    private func hand(_ uid: String, _ live: () -> Bool) async -> Bool {
        guard ready else { return true }
        stamp()
        var clash = false
        for s in ExternalStore.shared.servers.filter(\.kind.joinsCloud).prefix(20) {
            guard let m = marks[s.id], !m.sent, let secret = ExternalVault.load(uid, s.id), secret.stale != true else { continue }
            var one = CloudServer(s, secret, updated: m.at)
            // 等着的这会儿又改了：下一轮再交
            guard one.mark == m.content else { continue }
            let proved = proving.contains(s.id)
            if proved { one.proved = true }
            guard let body = try? JSONEncoder().encode(one) else { continue }
            let (code, d) = await send(uid, "PUT", "/v1/servers/\(s.id)", body)
            guard live() else { return false }
            let why = Self.trouble(d)
            switch (code, why.error) {
            case (200..<300, _):
                break
            case (403, "consent_required"):
                if state.told, let w = why.withdrawn { closed(w); return false }
                state.told = false
                save()
                quiet = Date().addingTimeInterval(600)
                return false
            case (409, "older"), (409, "removed"):
                // 别的设备刚改过、移除了：去拿它那一份
                clash = true
                continue
            default:
                if rest(code) { return false }
                // 不收的（太多了、太大了）：改过以前不再交
            }
            if proved { proving.remove(s.id) }
            if marks[s.id] == m { marks[s.id]?.sent = true; saveMarks(); ExternalPool.shared.handed(s.id) }
        }
        // 拿了一次还对不上的不接着试
        clashed = clash && !clashed
        if clashed { wantsPull = true; again = true }
        return true
    }
    @ObservationIgnored private var clashed = false

    // MARK: 拿回来：别的设备加的、改的、移除的，在线没有，新加入的

    private func pull(_ uid: String, _ live: () -> Bool) async -> Bool {
        let given = held
        held = nil
        guard let all = await fetch(uid, live, given?.all) else { return false }
        guard ready else { return true }
        let store = ExternalStore.shared
        await store.waitReady()
        guard live(), ready else { return false }
        stamp()
        for (id, at) in all.removed {
            guard store.servers.contains(where: { $0.id == id }), let m = marks[id], m.at <= at else { continue }
            // 不是在这台移除的：不用再告诉云端
            listed.remove(id)
            marks[id] = nil
            saveMarks()
            store.remove(id)
        }
        state.gone = all.removed
        save()
        attend(uid)
        freshen()
        func wanted(_ c: CloudServer) -> Bool {
            guard let id = c.id, state.removals[id] == nil, ExternalKind(rawValue: c.kind) != nil else { return false }
            guard store.servers.contains(where: { $0.id == id }) else { return true }
            return c.updated ?? 0 > marks[id]?.at ?? 0
        }
        let now = Date().timeIntervalSince1970
        guard all.servers.contains(where: wanted) else { return true }
        var full = given?.full == true ? given?.all : nil
        if full == nil {
            // 带口令的一天只给拿十次
            guard now - state.opened > 60 else { return true }
            state.opened = now
            save()
            let (code, d) = await send(uid, "GET", "/v1/servers?secrets=1", nil)
            guard live() else { return false }
            guard code == 200, let got = try? JSONDecoder().decode(CloudServers.self, from: d) else {
                // 今天的次数用完了
                if code == 429 { state.opened = now + 6 * 3600; save() }
                return true
            }
            full = got
        }
        let list = (full?.servers ?? []).filter(wanted), had = Set(store.servers.map(\.id))
        restore(list.filter { !had.contains($0.id ?? "") })
        for c in list where had.contains(c.id ?? "") {
            await take(c, uid, live)
            guard live() else { return false }
        }
        return true
    }

    /// 平时只问这一条：没有地址和口令
    private func fetch(_ uid: String, _ live: () -> Bool, _ given: CloudServers? = nil) async -> CloudServers? {
        var got = given
        if got == nil {
            let (code, d) = await send(uid, "GET", "/v1/servers", nil)
            guard live() else { return nil }
            got = code == 200 ? try? JSONDecoder().decode(CloudServers.self, from: d) : nil
            if got == nil { _ = rest(code) }
        }
        guard let all = got else { return nil }
        // 记下过这次同意（told）、现在却关着：是后来关掉的，不管两边的钟
        if all.consent == nil, let w = all.withdrawn {
            if state.told { closed(w) } else { again = true }
            return nil
        }
        quiet = .distantPast
        state.pulled = Date().timeIntervalSince1970
        // 云端那边没有记着同意（以前没交成）：下一轮补上
        if all.consent == nil, all.withdrawn == nil, state.told { state.told = false; again = true }
        for c in all.servers {
            guard let id = c.id else { continue }
            // 分享用的那个登录，服务器不认了：重新登录一次
            if c.relogin == true { Task { await ExternalShare.shared.relogin(id) } }
            if let h = c.status, h.state != "lan" {
                // 云端说不行、这台设备刚看过是好的：照这台的
                let fine = h.since != nil && state.looked?[id] == Look(since: h.since ?? 0, end: .fine)
                state.health[id] = fine ? CloudHealth(state: "up", since: h.since) : h
            }
            if let n = c.news { arrived(n, id, c.name ?? "") }
        }
        if health != state.health { health = state.health }
        sum()
        save()
        return all
    }

    // MARK: 换设备：几台一起摆出来、一起登录

    /// 行先全摆出来；要登录的最多三台同时登录，一台连不上不耽误别的，一台只登录一次
    private func restore(_ list: [CloudServer]) {
        let store = ExternalStore.shared
        var queue: [String] = []
        for c in list {
            guard let s = c.server, let at = c.updated, !store.servers.contains(where: { $0.id == s.id }) else { continue }
            // 在别的设备上用代码登录的：没有密码，这台等人自己登录，不拿空的去试
            let bare = c.password == nil && s.kind.isMediaServer
            let secret = bare ? ExternalSecret(stale: true) : ExternalSecret(password: c.password ?? "", token: nil), one = CloudServer(s, secret)
            marks[s.id] = Mark(content: one.mark, at: at, sent: true)
            listed.insert(s.id)
            saveMarks()
            guard s.kind.isMediaServer, !bare else { store.add(s, secret: secret); continue }
            entering[s.id] = Entry(at: at, bare: one.bare)
            store.place(s, secret: secret)
            queue.append(s.id)
        }
        waits += queue
        let mine = epoch
        while lanes < 3, !waits.isEmpty {
            let id = waits.removeFirst()
            lanes += 1
            Task { await lane(mine, id) }
        }
    }
    /// 还没轮到登录的；几台正登录着
    @ObservationIgnored private var waits: [String] = []
    @ObservationIgnored private var lanes = 0

    private func lane(_ mine: Int, _ first: String) async {
        var next: String? = first
        while let id = next {
            let e = await ExternalStore.shared.enter(id)
            guard mine == epoch else {
                // 这当中关掉了：登录好了的照样读，不停在「正在更新」
                if e == nil { ExternalStore.shared.entered(id) }
                return
            }
            entering[id] = nil
            if e == nil {
                ExternalStore.shared.entered(id)
                // 影片列表也从云端拿一份，一点进去就有
                ExternalPool.shared.fill(id)
            }
            next = waits.isEmpty ? nil : waits.removeFirst()
        }
        lanes -= 1
    }

    /// 换了人、关掉了：没轮到的不登录了，等平常刷新时自己登
    private func halt() {
        for id in waits where ExternalStore.shared.status[id] == .syncing { ExternalStore.shared.status[id] = .idle }
        (waits, lanes, entering, held, proving) = ([], 0, [:], nil, [])
    }

    /// 正排着登录、正登录着：别处先别去问它
    func isEntering(_ id: String) -> Bool { entering[id] != nil }

    private func take(_ c: CloudServer, _ uid: String, _ live: () -> Bool) async {
        guard let s = c.server, let at = c.updated else { return }
        let store = ExternalStore.shared, given = c.password ?? ""
        // 在别的设备上用代码登录的：没有密码，这台等人自己登录，不拿空的去试
        let bare = c.password == nil && s.kind.isMediaServer
        if var mine = store.servers.first(where: { $0.id == s.id }) {
            // 本来就有的：名字、线路、挑过的库照新的。登录的那一份不动，除非它已经登录不上了
            mine.name = s.name
            mine.roots = s.roots
            if s.kind.isMediaServer {
                var l = s.lines ?? [ExternalLine(base: s.base, name: nil, trusted: s.trusted)]
                if !l.contains(where: { $0.base == mine.base }) { l.append(ExternalLine(base: mine.base, name: nil, trusted: mine.trusted)) }
                mine.lines = l.count > 1 ? l : nil
            }
            var secret = ExternalVault.load(uid, s.id) ?? ExternalSecret(), broken = secret.stale == true
            if case .failed(let e)? = store.status[s.id], e.needsSignIn { broken = true }
            if broken, !bare, given != secret.password ?? "" || c.username != mine.username {
                var next = mine
                next.username = s.username
                let r = await signIn(next, given)
                guard live() else { return }
                if r.secret.stale != true {
                    (mine, secret) = (r.server, r.secret)
                    marks[s.id] = Mark(content: CloudServer(mine, secret).mark, at: at, sent: true)
                    saveMarks()
                    return store.add(mine, secret: secret)
                }
            }
            guard store.servers.contains(where: { $0.id == s.id }) else { return }
            marks[s.id] = Mark(content: CloudServer(mine, secret).mark, at: at, sent: true)
            saveMarks()
            return store.take(mine)
        }
    }

    /// 这台设备自己登录一次。服务器不认的记下来等人重新输，不反复试（会把账户锁住）；只是连不上的，以后连上了再登录
    private func signIn(_ s: ExternalServer, _ password: String) async -> (server: ExternalServer, secret: ExternalSecret) {
        var s = s, secret = ExternalSecret(password: password, token: nil)
        guard s.kind.isMediaServer else { return (s, secret) }
        let http = ExternalHTTP(server: s, secret: secret), t0 = Date()
        defer { http.shutdown() }
        do {
            let r = try await EmbyClient(kind: s.kind, base: s.base, transport: http, device: ExternalStore.device).signIn(username: s.username, password: password)
            (s.userId, s.policy, secret.token) = (r.userId, r.policy, r.token)
            note(.login, on: s, since: t0)
        } catch {
            let e = ExternalStore.plain(error)
            switch e {
            case .unreachable, .server, .localNetworkDenied, .cancelled: break
            default: secret.stale = true
            }
            note(.login, on: s, since: t0, e)
        }
        return (s, secret)
    }

    // MARK: 在线没有、新加入的

    /// 后台刷新叫醒时（NewTitles）：只拿状态和新加入的，不加不删服务器。只有家里连得上的由这台设备自己看一眼
    func checkInBackground() async {
        guard let uid = user, agreed, Date().timeIntervalSince1970 - state.pulled >= 3 * 3600 else { return }
        let mine = epoch
        func live() -> Bool { mine == epoch && user == uid && agreed }
        _ = await fetch(uid, live)
        guard live(), ready, NetworkAuto.shared.currentPath?.kind != .cellular else { return }
        for s in ExternalStore.shared.servers where s.kind.isMediaServer && s.kind.joinsCloud && CloudServer(s, ExternalSecret()).lan == true {
            guard let u = URL(string: s.base + "/System/Info/Public") else { continue }
            let http = ExternalHTTP(server: s, secret: ExternalSecret())
            let up = (try? await http.send(URLRequest(url: u, timeoutInterval: 3), limit: 1 << 16)) != nil
            http.shutdown()
            guard live() else { return }
            heard(s.id, up: up)
        }
        save()
    }

    /// 这台设备自己连上了、没连上：记从什么时候起
    private func heard(_ id: String, up: Bool) {
        let now = up ? "up" : "down"
        guard state.health[id]?.state != now else { return }
        // 云端还会接着说被拦了：同一次的不再信
        if up, state.health[id]?.state == "blocked", let since = state.health[id]?.since { state.looked = (state.looked ?? [:]).merging([id: Look(since: since, end: .fine)]) { $1 } }
        state.health[id] = CloudHealth(state: now, since: CloudClock.now)
        health[id] = state.health[id]
        sum()
    }

    private func sum() {
        let now = Set(state.health.filter { $0.value.state == "blocked" && state.looked?[$0.key]?.end == .refused }.keys)
        if now != refused { refused = now }
    }

    /// 云端说登录不认了、被拦了的那几台，这台设备自己看一眼（同一次只看一回）：令牌还行的交给云端接着用，不行的用存着的密码悄悄登录一次；
    /// 主要的那条地址不通、这台设备正连不上的，照云端说的那条再试
    private func attend(_ uid: String) {
        let store = ExternalStore.shared, mine = epoch
        for (id, h) in state.health where store.servers.contains(where: { $0.id == id }) && entering[id] == nil {
            if h.state == "down", h.line != nil, store.status[id] == .failed(.unreachable), state.looked?[id]?.since != h.since {
                state.looked = (state.looked ?? [:]).merging([id: Look(since: h.since ?? 0, end: .other)]) { $1 }
                store.rerouted[id] = nil
                store.refresh(id)
                continue
            }
            guard h.state == "signin" || h.state == "blocked", let since = h.since, state.looked?[id]?.since != since else { continue }
            state.looked = (state.looked ?? [:]).merging([id: Look(since: since, end: .looking)]) { $1 }
            Task {
                let e = await store.look(id)
                guard mine == epoch, user == uid, state.looked?[id]?.since == since else { return }
                switch e {
                case nil:
                    state.looked?[id]?.end = .fine
                    if h.state == "signin" { prove(id) }
                    heard(id, up: true)
                case .forbidden, .blocked, .challenged, .denied: state.looked?[id]?.end = .refused
                // 这会儿没连上：下次再看
                case .unreachable, .server, .localNetworkDenied, .cancelled: state.looked?[id] = nil
                default: state.looked?[id]?.end = .other
                }
                sum()
                save()
            }
        }
        save()
    }

    /// 这台设备的令牌是好的：交一次，让云端用它
    private func prove(_ id: String) {
        guard agreed, marks[id] != nil else { return }
        marks[id]?.sent = false
        proving.insert(id)
        saveMarks()
        kick(pull: false)
    }
    @ObservationIgnored private var proving: Set<String> = []

    /// 云端试过还通的那条线路排到最前面
    func leading(_ l: [ExternalLine], on id: String) -> [ExternalLine] {
        guard let line = health[id]?.line, let i = l.firstIndex(where: { ExternalPath.hash($0.base) == line }) else { return l }
        var l = l
        l.insert(l.remove(at: i), at: 0)
        return l
    }

    /// 有新加入的那几台重读最新的一小批：点通知进来，看到的那一排就是新的
    private func freshen() {
        guard state.fresh?.isEmpty == false, !waking else { return }
        waking = true
        let mine = epoch
        Task {
            let store = ExternalStore.shared
            await store.waitReady()
            waking = false
            guard mine == epoch, ready, let ids = state.fresh else { return }
            state.fresh = nil
            save()
            for id in ids where store.reachable.contains(where: { $0.id == id }) { store.refresh(id) }
        }
    }
    @ObservationIgnored private var waking = false

    /// 新加入的：没见过、清单里也没有的发通知。头一次只记下，不发
    private func arrived(_ news: [CloudNews], _ id: String, _ name: String) {
        let store = ExternalStore.shared
        // 这台设备上还没有它（刚登录，马上就加进来）：先不记
        if ready, !store.servers.contains(where: { $0.id == id }) { return }
        let known = state.seen[id], seen = Set(known ?? [])
        let new = news.filter { !seen.contains($0.key) && ["movie", "show"].contains($0.kind) }
        state.seen[id] = Array((news.map(\.key).filter { !seen.contains($0) } + (known ?? [])).prefix(400))
        guard known != nil, !new.isEmpty else { return }
        let c = store.catalogs[id] ?? DiskCache.load(ExternalCatalog.self, "external-\(id).json")
        let lacks = new.filter { n in n.kind == "movie" ? c?.movie(n.key) == nil : c?.show(n.key) == nil }
        if !lacks.isEmpty { state.fresh = (state.fresh ?? []).union([id]) }
        NewTitles.arrived(on: name, lacks)
    }

    // MARK: 遥测

    private func note(_ what: CloudEvent.What, on s: ExternalServer, since: Date, _ error: ExternalError? = nil, how: String? = nil, container: String? = nil,
                      video: String? = nil, audio: String? = nil) {
        guard error != .cancelled, s.kind.joinsCloud else { return }
        // 云端说离线、被拦了，或者只在家里的那一台，这台设备刚连上：不算了
        if error == nil, let h = health[s.id]?.state, h == "down" || h == "blocked" { heard(s.id, up: true) }
        guard agreed, user != nil else { return }
        var code = error?.code
        if case .unsupported(let c)? = error { code = CloudEvent.plain(c).map { "unsupported " + $0 } ?? "unsupported" }
        state.events.append(CloudEvent(server: s.id, kind: s.kind.rawValue, version: s.version, at: CloudClock.now, what: what, ok: error == nil,
                                       ms: max(0, Int(Date().timeIntervalSince(since) * 1000)), code: code, how: how, container: CloudEvent.plain(container),
                                       video: video, audio: CloudEvent.plain(audio)))
        if state.events.count > 200 { state.events.removeFirst(state.events.count - 200) }
        save()
        if state.events.count >= 20 { kick(pull: false, after: 2) }
    }

    /// 一件事成没成（没同意不记）。path：影片的路径，只拿它认是哪台服务器
    func note(_ what: CloudEvent.What, _ path: String, since: Date, _ error: ExternalError? = nil, how: String? = nil, container: String? = nil,
              video: String? = nil, audio: String? = nil) {
        let id = ExternalPath.server(of: path) ?? path
        guard let s = ExternalStore.shared.servers.first(where: { $0.id == id }) else { return }
        note(what, on: s, since: since, error, how: how, container: container, video: video, audio: audio)
    }

    /// 做一件事，顺手记下成没成。failures：只记没成的
    func noting<T>(_ what: CloudEvent.What, _ path: String, failures: Bool = false, _ body: () async throws -> T) async throws -> T {
        let t0 = Date()
        do {
            let r = try await body()
            if !failures { note(what, path, since: t0) }
            return r
        } catch {
            note(what, path, since: t0, ExternalStore.plain(error))
            throw error
        }
    }

    /// 放起来了：怎么放的、哪种格式。film 是空的：那台服务器转码出来的，或者一份 HLS 列表（原样转）
    func played(_ path: String, _ stream: ExternalStream, _ film: ExternalFilm?, since: Date) {
        var how = stream.isList ? "direct" : "server"
        if let film { if case .engine = film.reel.film { how = "engine" } else { how = film.isHLS ? "remux" : "direct" } }
        let index = film?.reel.film.index
        note(.play, path, since: since, how: how, container: stream.container, video: CloudEvent.video(film?.video.codecs), audio: index?.audio.first?.codec)
    }

    private func report(_ uid: String, _ live: () -> Bool) async {
        while !state.events.isEmpty {
            struct Body: Encodable { var app: String, events: [CloudEvent] }
            let some = Array(state.events.prefix(50)), app = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
            guard let body = try? JSONEncoder().encode(Body(app: app, events: some)) else { return }
            let (code, _) = await send(uid, "POST", "/v1/servers/events", body)
            guard live() else { return }
            if code == 403 { wantsPull = true; quiet = Date().addingTimeInterval(600); return }
            if !(200..<300).contains(code), rest(code) { return }
            // 发着的时候又来了新的、最旧的几条被挤掉了：按内容去掉发过的
            state.events.removeAll { some.contains($0) }
            save()
        }
    }

    // MARK: 看到哪儿、想看（账户数据的 external，CloudSync 叫）

    /// 本机现在的外接影片
    private func mine() -> ([String: WatchEntry], [String: WatchItem]) {
        guard let m = model else { return ([:], [:]) }
        return (m.playback.entries.filter { ExternalPath.isExternal($0.key) },
                Dictionary(m.watchlist.items.filter { ExternalPath.isExternal($0.key) }.map { ($0.key, $0) }) { a, _ in a })
    }

    /// 进度、想看一变就来看一眼：不用在那两处各处都插一句
    private func watch() {
        watching += 1
        let turn = watching
        withObservationTracking {
            _ = model?.playback.entries
            _ = model?.watchlist.items
        } onChange: { [weak self] in
            // 叫的这一刻还是旧的，轮到下面时才是新的
            Task { @MainActor in
                guard let self, self.watching == turn else { return }
                self.filmsChanged()
                self.watch()
            }
        }
    }
    @ObservationIgnored private var watching = 0

    /// 和上次比：少了的是看完、拿掉的，记一笔，别的设备上那一份合进来时不复活
    func filmsChanged() {
        guard user != nil, model != nil else { return }
        let now = mine()
        guard now.0 != entries || now.1 != items else { return }
        let at = CloudClock.now
        if agreed {
            // Plex、文件夹上的不记。已经移除了的分不出是哪一种：云端那一份里有它的才记
            let joined = Set(ExternalStore.shared.servers.filter(\.kind.joinsCloud).map(\.id)), held = Set(copy.entries.map(\.path) + copy.items.map(\.key))
            func ours(_ k: String) -> Bool { joined.contains(ExternalPath.server(of: k) ?? "") || held.contains(k) || ExternalShare.shared.isGift(k) }
            for (k, e) in entries where now.0[k] == nil && ours(k) { state.tombs[k] = max(at, CloudClock.ms(e.updated)) }
            for (k, i) in items where now.1[k] == nil && ours(k) { state.dropped[k] = max(at, CloudClock.ms(i.added)) }
            for k in now.0.keys where state.tombs[k] != nil { state.tombs[k] = nil }
            for k in now.1.keys where state.dropped[k] != nil { state.dropped[k] = nil }
            save()
        }
        // 点了「想看」、拿掉了几条的马上写；看到哪儿变了的慢慢来（CloudSync.touch）
        let soon = now.1 != items || entries.keys.contains { now.0[$0] == nil }
        (entries, items) = now
        if agreed { CloudSync.shared.touch(.external, soon: soon) }
    }

    /// 自己拍的、音乐视频的名字哪儿都不发；还说不准是不是的（清单没读到）先不交
    private func shares(_ path: String, _ series: String?) -> Bool {
        // 朋友分享来的：那边只收得进电影和剧集，不是自己拍的
        if ExternalShare.shared.isGift(path) { return true }
        guard let (id, key) = ExternalPath.split(path), let s = ExternalStore.shared.servers.first(where: { $0.id == id }) else { return false }
        guard s.kind.joinsCloud else { return false }
        if !s.kind.isMediaServer || series != nil || ExternalPath.tv(path) != nil { return true }
        guard let m = ExternalStore.shared.catalogs[id]?.movie(String(key.prefix { $0 != "~" })) else { return false }
        return m.clip != true
    }

    /// 本机这一份
    private func localDoc() -> ExternalDoc {
        var d = ExternalDoc(consent: state.consent, withdrawn: state.withdrawn, terms: state.terms)
        d.entries = entries.values.filter { shares($0.path, $0.seriesPath) }.map(CloudExternalEntry.init).sorted { $0.path < $1.path }
        d.items = items.values.filter { shares($0.key, nil) }.map(CloudWatchItem.init).sorted { $0.key < $1.key }
        d.removed = state.tombs
        d.dropped = state.dropped
        return d
    }

    /// 要写上去的那一份（云端的版本没变过时）。没同意过的是 nil：不写
    func upload() -> Data? {
        filmsChanged()
        guard user != nil, agreed || state.withdrawn != nil else { return nil }
        let d = ExternalDoc.merge(localDoc(), copy)
        copy = d
        return try? CloudData.encoder.encode(d)
    }

    /// 云端那一份来了：同意、关掉照后来的那一次；同意着的合进本机。回合好的那一份、要不要写回去。
    /// nil：不写（没同意过，或者云端那份是新版本的、看不懂的：不拿自己的冲掉它）
    func merge(_ remote: Data?) -> (Data, Bool)? {
        guard user != nil else { return nil }
        filmsChanged()
        let theirs = remote.flatMap { try? CloudData.decoder.decode(ExternalDoc.self, from: $0) }
        let readable = remote == nil || theirs.map { $0.version <= ExternalDoc.current } == true
        checked = true
        let was = agreed, d = ExternalDoc.merge(localDoc(), theirs ?? ExternalDoc())
        if d.agreed {
            // 别的设备重新点的同意：云端清空过，说过没有、交过没有都从头算
            let anew = d.consent != state.consent
            if anew {
                (state.told, state.tapped) = (false, nil)
                for id in marks.keys { marks[id]?.sent = false }
                saveMarks()
            }
            (state.consent, state.withdrawn, state.declined, state.erase, state.sweep) = (d.consent, d.withdrawn, false, nil, nil)
            // 在这台同意过的新一版，老版本的 App 写回来的那一份弄不丢它（ExternalDoc.merge）
            state.terms = d.terms
            if was { save(); pooled() } else { started() }
            if was, anew { kick(pull: true) }
        } else if was, let w = d.withdrawn {
            ended(w)
            state.sweep = Date().timeIntervalSince1970 + 600
            save()
        } else if let w = d.withdrawn, w > state.withdrawn ?? 0 {
            // 别的设备关掉了：这台也不再自己弹出来问
            (state.withdrawn, state.declined, state.asked) = (w, true, true)
            save()
        }
        // 看不懂的不写。关掉的例外：写成空的就是要删掉它
        guard readable || (!d.agreed && d.withdrawn != nil) else { return nil }
        guard d.agreed || (d.withdrawn != nil && remote != nil), let raw = try? CloudData.encoder.encode(d) else { return nil }
        copy = d
        if d.agreed { apply(d) }
        return (raw, d != theirs || !readable)
    }

    /// 合好的写回本机。媒体服务器上的以服务器自己的状态为准：本机已经有的（多半是从服务器拉回来的）不动，只补没有的
    private func apply(_ d: ExternalDoc) {
        guard let m = model else { return }
        let store = ExternalStore.shared
        var next = entries, list = items, fresh = Set<String>()
        for (k, t) in d.removed { if let e = next[k], CloudClock.ms(e.updated) <= t { next[k] = nil } }
        for e in d.entries {
            let old = next[e.path], id = ExternalPath.server(of: e.path)
            if let old {
                if store.servers.first(where: { $0.id == id })?.kind.isMediaServer == true || !e.isNewer(than: CloudExternalEntry(old)) { continue }
            } else if let id { fresh.insert(id) }
            next[e.path] = e.entry(over: old)
        }
        for (k, t) in d.dropped { if let i = list[k], CloudClock.ms(i.added) <= t { list[k] = nil } }
        for i in d.items.compactMap(\.item) where list[i.key].map({ CloudClock.ms($0.added) < CloudClock.ms(i.added) }) ?? true {
            if list[i.key] == nil, let id = ExternalPath.server(of: i.key) { fresh.insert(id) }
            list[i.key] = i
        }
        (state.tombs, state.dropped) = (d.removed, d.dropped)
        save()
        // 先记成见过的：写回去引起的那一下变化不当成这台设备上改的
        (entries, items) = (next, list)
        m.playback.applyExternal(next)
        m.watchlist.applyExternal(Array(list.values))
        // 清单里还没有它们的：那几台各重读一轮，「继续观看」才列得出来
        for s in store.reachable where fresh.contains(s.id) { store.refresh(s.id) }
    }
}

/// 房间服务（watch.cuven.us）的 /v1/servers、/v1/shares、/v1/share、/v1/pool
enum ExternalCloudAPI {
    /// 这台设备在房间服务里的编号（一起看也用它）：装上 App 时生成一次，放在钥匙串，只留在这一台。
    /// 以前放在 UserDefaults，会跟着备份走：拿旧手机的备份设好的新手机和旧的成了同一个编号，两台互相看不见、叫一台放两台一起放。
    /// 旧的那个不接着用，它可能已经是两台共用的了；钥匙串用不了的才照旧
    static let device: String = {
        let key = "cuven.watch.device", old = "cuven_watch_device", d = UserDefaults.standard
        if let mine = Keychain.get(account: key).flatMap({ String(data: $0, encoding: .utf8) }), !mine.isEmpty { return mine }
        let v = UUID().uuidString
        if Keychain.set(Data(v.utf8), account: key) { d.removeObject(forKey: old); return v }
        if let had = d.string(forKey: old), !had.isEmpty { return had }
        d.set(v, forKey: old)
        return v
    }()

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    static func send(_ user: String, _ method: String, _ path: String, _ body: Data?) async -> (Int, Data) {
        // 分享、交影片列表时云端要先连过去验一遍，慢的服务器得等一等
        await reach(Backend.watchBase, user, method, path, body, seconds: method == "POST" && path == "/v1/shares" || method != "GET" && path.hasPrefix("/v1/pool/") ? 45 : 20)
    }

    /// 带着登录去问 base 那个服务，最多等 seconds 秒。回状态码（0 = 没连上）和回来的字节。换了账户的不发：手上是上一个人的东西
    static func reach(_ base: String, _ user: String, _ method: String, _ path: String, _ body: Data?, seconds: Double) async -> (Int, Data) {
        guard !DemoData.enabled, !Hardening.blocksNetwork, let url = URL(string: base + path) else { return (0, Data()) }
        for force in [false, true] {
            guard case .success(let token) = await TokenBroker.shared.token(force: force), TokenBroker.stored()?.userId == user else { return (0, Data()) }
            var r = URLRequest(url: url, timeoutInterval: seconds)
            r.httpMethod = method
            r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            // 改了什么，云端去叫别的设备来拿（CloudNudge），不叫这一台
            if base == Backend.watchBase { r.setValue(device, forHTTPHeaderField: "X-Watch-Device") }
            if let body {
                r.httpBody = body
                r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            guard let (d, res) = try? await session.data(for: r), let code = (res as? HTTPURLResponse)?.statusCode else { return (0, Data()) }
            // 令牌刚到期：换一张新的再来一次
            if code == 401, !force { continue }
            return (code, d)
        }
        return (0, Data())
    }
}
