import Foundation
import Observation
import UIKit

/// 服务器的口令：只放钥匙串，只留在这台设备上（换设备、从备份恢复都要重新登录）。按 Cuven 账户分开
enum ExternalVault {
    private static func item(_ user: String, _ id: String) -> String { "external-\(user)-\(id)" }

    static func load(_ user: String, _ id: String) -> ExternalSecret? {
        Keychain.get(account: item(user, id)).flatMap { try? JSONDecoder().decode(ExternalSecret.self, from: $0) }
    }

    static func save(_ s: ExternalSecret, _ user: String, _ id: String) {
        if let d = try? JSONEncoder().encode(s) { _ = Keychain.set(d, account: item(user, id)) }
    }

    static func delete(_ user: String, _ id: String) { Keychain.delete(account: item(user, id)) }
}

/// 外接影片库：用户在「我的」里加的 WebDAV / Emby / Jellyfin / Plex，和「文件」里的文件夹（ExternalStore+Folder）。
/// 这里管服务器的名单、登录、后台读清单、问资料，然后并进片库（AppModel.setShelf）；放片在 ExternalPlayback。
///
/// · 服务器的名单按 Cuven 账户存在这台设备上，不同步；退出登录后片库里就没有它们了，同一个人再登录又回来。
/// · 清单存在缓存目录：一打开先用上次的，隔一阵在后台重取。WebDAV 要一个个文件夹翻，隔得久一点；
///   媒体服务器只取最新的一小批，别的翻到、搜到、点开时现问（ExternalBrowse）。
/// · 片子是哪一部、简介和海报是什么，照片库的一样问 TMDB（经片库服务）：只发 TMDB 编号；WebDAV 上没写编号的，只发整理过的片名和年份。
///   服务器地址、文件夹、文件名都不发
@MainActor
@Observable
final class ExternalStore {
    static let shared = ExternalStore()

    enum Status: Equatable { case idle, syncing, failed(ExternalError) }

    var servers: [ExternalServer] = []
    var status: [String: Status] = [:]

    @ObservationIgnored private(set) weak var model: AppModel?
    @ObservationIgnored private(set) var user: String?
    @ObservationIgnored var catalogs: [String: ExternalCatalog] = [:]
    /// 媒体服务器：要去哪几个库里找（空的 = 整台）；翻库、搜索时看到过的；刚去各台问过的
    @ObservationIgnored var rooms: [String: [ExternalRoot]] = [:]
    @ObservationIgnored var guests: [String: ExternalTitle] = [:]
    @ObservationIgnored var looked: [ExternalWanted: Date] = [:]
    @ObservationIgnored var looking: [ExternalWanted: Task<Void, Never>] = [:]
    /// 电影：服务器的列表上有、按编号问却说没有的 → 同一台上真有的那一份（空的 = 没找到）
    @ObservationIgnored var vacant: [String: String] = [:]
    /// 找的时候没问成的：为什么
    @ObservationIgnored var unlooked: [ExternalWanted: ExternalError] = [:]
    /// 翻库、搜索时看到的那些，字标排队问（ExternalBrowse.dress）：还没问的；排着、问着、刚没问成的；几批在问
    @ObservationIgnored var logoQueue: [(kind: ExternalBook.Kind, id: Int)] = []
    @ObservationIgnored var logoAsked: [String: Date] = [:]
    @ObservationIgnored var logoTries: [String: Int] = [:]
    /// 其中在清单里的：问到了片库那边也要跟着换
    @ObservationIgnored var logoShelf = Set<String>()
    @ObservationIgnored var logoWait: Task<Void, Never>?
    @ObservationIgnored var logoJobs = 0
    /// 正在问的、刚问过的文件大小（ExternalStore+Size）
    @ObservationIgnored var weighing: [String: Task<Int64?, Never>] = [:]
    @ObservationIgnored var weighed: [String: Date] = [:]
    /// 每台最新加入的（主页那一排），文件夹、WebDAV 的也有
    private(set) var newcomers: [String: [HomeEntry]] = [:]
    @ObservationIgnored var links: [String: ExternalHTTP] = [:]
    /// 取图的出口：每条线路一个（认各自的证书），不和清单、影片挤
    @ObservationIgnored private var pictures: [String: ExternalHTTP] = [:]
    /// 登录被挡了（锁定、停用、防火墙）：到这个时候为止不再试
    @ObservationIgnored private var barred: [String: (until: Date, why: ExternalError)] = [:]
    /// 连着几次清单回 403、最近一次是什么时候：隔得越来越久再试
    @ObservationIgnored private var refusals: [String: (count: Int, at: Double)] = [:]
    /// 正在问别的线路的；上次问是什么时候（ExternalStore+Lines）
    @ObservationIgnored var rerouting: [String: Task<ExternalServer?, Never>] = [:]
    @ObservationIgnored var rerouted: [String: Date] = [:]
    /// 在哪个网络上哪条线路好用（ExternalStore+Net）
    @ObservationIgnored let trips = ExternalTrips()
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]
    /// 正在重新登录的
    @ObservationIgnored private var logins: [String: Task<EmbyClient, Error>] = [:]
    /// 上一次整份读成是什么时候
    @ObservationIgnored private var synced: [String: Double] = [:]
    /// 文件夹、WebDAV 头一次读，手上的只是一部分：不存本机，也不算整份；正在读的是哪一回
    @ObservationIgnored private(set) var partly = Set<String>()
    @ObservationIgnored private var reading: [String: UUID] = [:]
    /// 「文件」里的文件夹：上一次整份读了多久
    @ObservationIgnored private var spent: [String: Double] = [:]
    @ObservationIgnored var book = ExternalBook()
    /// 从本机把上次的清单读进来
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private(set) var ready = false
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var askAgain = false
    @ObservationIgnored private var building = false
    /// 正在并的时候又来的：等手上这一轮（连同再来的那一轮）并完
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var buildAgain = false
    /// Emby / Jellyfin 一季里的每一集：点开才取，记十分钟
    @ObservationIgnored private var seasons: [String: (at: Date, list: [ExternalEpisode])] = [:]
    /// WebDAV：路径里的编号 → 文件
    @ObservationIgnored private var files: [String: [String: ExternalFile]] = [:]

    private nonisolated static let syncFile = "external-sync.json"
    private nonisolated static func catalogFile(_ id: String) -> String { "external-\(id).json" }
    private nonisolated static func listKey(_ user: String) -> String { "cuven.external.servers.\(user)" }
    /// Plex、「文件」里的文件夹另放一份：以前的版本不认得这两种，名单里有一条看不懂就整份读不出来，再存一次别的几台也没了
    private nonisolated static func newerKey(_ user: String) -> String { "cuven.external.newer.\(user)" }
    /// at：在整份名单里排第几
    private struct Newer: Codable { var at: Int; var server: ExternalServer }
    private nonisolated static let ownerKey = "cuven.external.owner"

    /// 片库里那几部外接的是谁的。存在 UserDefaults 里：片库从本机读回来时（AppModel.restore）比这里早，得马上查得到
    nonisolated static var owner: String {
        get { UserDefaults.standard.string(forKey: ownerKey) ?? "" }
        set { if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: ownerKey) } else { UserDefaults.standard.set(newValue, forKey: ownerKey) } }
    }

    /// 登录时报给服务器的这台设备。编号是随机的，看不出是哪个 Cuven 账户；每个账户一个：
    /// 同一个编号、同一个用户再登录一次，Jellyfin 会让上一次登录的失效
    static var device: ExternalDevice {
        return ExternalDevice(name: UIDevice.current.name, id: ExternalPath.hash("\(install)|\(owner)"),
                              version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1")
    }

    /// 这台设备的编号放在钥匙串：重装以后还是同一台，管理员按设备放行的不用重来。以前放在 UserDefaults 的搬过去
    private static let install: String = {
        let key = "cuven.external.device", d = UserDefaults.standard, old = d.string(forKey: key)
        if let mine = Keychain.get(account: key).flatMap({ String(data: $0, encoding: .utf8) }), !mine.isEmpty { return mine }
        let id = old ?? UUID().uuidString
        if Keychain.set(Data(id.utf8), account: key) { d.removeObject(forKey: key) } else { d.set(id, forKey: key) }
        return id
    }()

    /// 后台下载的回调（不在主线程上）问：这台主机的这张自签证书，用户点过「信任」没有。那时名单不一定读进来了，直接看存着的
    nonisolated static func trusts(_ host: String, _ mark: String) -> Bool {
        stored(owner).contains { $0.routes.contains { $0.trusted == mark && URL(string: $0.base)?.host?.lowercased() == host.lowercased() } }
    }

    // MARK: 开始、停

    /// App 一打开（CuvenApp）。user：现在登录的是谁
    func attach(_ m: AppModel, user: String?) {
        guard model == nil, !DemoData.enabled else { return }
        model = m
        if let user { open(user) } else { signedOut() }
    }

    func signedIn(_ uid: String) {
        guard !DemoData.enabled, uid != user else { return }
        open(uid)
    }

    func signedOut() {
        guard !DemoData.enabled else { return }
        close()
        ExternalSeenFilms.shared.signedOut()
        ExternalGifts.shared.signedOut()
        user = nil
        Self.owner = ""
        DiskCache.remove(ExternalShelf.file)
        DiskCache.remove(Self.glossFolder)
        model?.setShelf(ExternalShelf())
    }

    private func close() {
        ExternalShare.shared.close()
        ExternalPlayback.shared.forget()
        for j in jobs.values { j.cancel() }
        for j in logins.values { j.cancel() }
        for j in looking.values { j.cancel() }
        for j in rerouting.values { j.cancel() }
        for l in links.values { l.shutdown() }
        loading?.cancel()
        asking?.cancel()
        ExternalPages.shared.close()
        ExternalLive.shared.close()
        jobs = [:]; logins = [:]; links = [:]; loading = nil; asking = nil; askAgain = false
        servers = []; status = [:]; catalogs = [:]; synced = [:]; seasons = [:]; files = [:]
        barred = [:]; refusals = [:]; rerouting = [:]; rerouted = [:]
        partly = []; reading = [:]
        rooms = [:]; guests = [:]; looked = [:]; looking = [:]; unlooked = [:]; vacant = [:]; newcomers = [:]; logoQueue = []; logoAsked = [:]; logoTries = [:]; logoShelf = []
        book = ExternalBook()
        ready = false
        trustImages()
    }

    private func open(_ uid: String) {
        close()
        user = uid
        Self.owner = uid
        servers = Self.stored(uid)
        let mine = servers.map(\.id)
        Task.detached(priority: .utility) { ExternalPages.sweep(keeping: mine) }
        // 上次就知道密码不对了：等人来改
        for s in servers where s.kind.isMediaServer && secret(s.id).stale == true { status[s.id] = .failed(.signIn) }
        trustImages()
        ExternalLive.shared.resume()
        ExternalGifts.shared.begin(uid)
        guard hasAny else {
            // 一台都没有了：以前看到过的也不留。以后加进来的照样记
            Task { await ExternalSeenFilms.shared.open(uid); ExternalSeenFilms.shared.keep(servers) }
            ready = true
            model?.setShelf(ExternalShelf())
            review()
            return
        }
        let ids = servers.map(\.id)
        loading = Task { [weak self] in
            async let seen: Void = ExternalSeenFilms.shared.open(uid)
            let r = await Task.detached(priority: .utility) {
                var c: [String: ExternalCatalog] = [:]
                for id in ids {
                    if let one = DiskCache.load(ExternalCatalog.self, Self.catalogFile(id)), one.version == ExternalCatalog.current { c[id] = one }
                }
                return (c, DiskCache.load(ExternalBook.self, ExternalBook.file), DiskCache.load([String: Double].self, Self.syncFile))
            }.value
            await seen
            guard let self, !Task.isCancelled, self.user == uid else { return }
            ExternalSeenFilms.shared.keep(self.servers)
            // 老版本把媒体服务器整库读了下来（几千部）：只留用着的，新的马上重取一批
            var old = r.0, at = r.2 ?? [:]
            for s in self.servers where s.kind.isMediaServer && old[s.id] != nil && old[s.id]?.checked == nil {
                old[s.id]?.shrink(to: self.pins(s.id))
                at[s.id] = nil
            }
            // 这一会儿里刚读到的新清单比存着的新
            self.catalogs = old.merging(self.catalogs) { _, new in new }
            if let b = r.1 { self.book = b }
            self.synced = at.filter { self.catalogs[$0.key] != nil }.merging(self.synced) { _, new in new }
            self.refill()
            self.ready = true
            await self.shelve()
            self.refresh()
        }
    }

    /// 存着的名单。系统在后台把 App 重新启动起来、还没有谁登录进来时也照它
    nonisolated static func stored(_ user: String) -> [ExternalServer] {
        func read<T: Decodable>(_ key: String) -> [T] { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([T].self, from: $0) } ?? [] }
        var l: [ExternalServer] = read(listKey(user))
        for x in read(newerKey(user)) as [Newer] where !l.contains(where: { $0.id == x.server.id }) { l.insert(x.server, at: min(x.at, l.count)) }
        return l
    }

    func save() {
        guard let user else { return }
        func write<T: Encodable>(_ l: [T], _ key: String) {
            if l.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: key) }
        }
        let isNewer = { (s: ExternalServer) in s.kind == .plex || s.kind == .folder }
        write(servers.filter { !isNewer($0) }, Self.listKey(user))
        write(servers.enumerated().filter { isNewer($0.element) }.map { Newer(at: $0.offset, server: $0.element) }, Self.newerKey(user))
        trustImages()
        ExternalCloud.shared.serversChanged()
        ExternalSeenFilms.shared.keep(servers)
    }

    /// 有没有要并进片库的：自己加的服务器，或者朋友分享来的
    private var hasAny: Bool { !servers.isEmpty || !ExternalGifts.shared.list.isEmpty }

    /// 朋友分享来的：自己没有那台服务器的几份，各当成一台
    private var given: [(server: ExternalServer, catalog: ExternalCatalog)] { ExternalGifts.shared.shelves.filter { s in server(s.server.id) == nil } }

    /// 这台服务器的清单；自己没有它、有朋友分享过上面的影片的，是分享来的那几部
    func catalog(_ id: String) -> ExternalCatalog? { server(id) == nil ? ExternalGifts.shared.catalog(id) : catalogs[id] }

    /// 存着的清单读好了没有（刚打开就点继续观看时等一下）
    func waitReady() async { await loading?.value }
    /// 正在读的那几台读完没有
    func waitRead() async { for j in Array(jobs.values) { await j.value } }

    // MARK: 加、改、删

    /// 连好了（ExternalConnect），收进来。同一台再加一次就是换掉原来那条
    func add(_ server: ExternalServer, secret: ExternalSecret) {
        guard let user else { return }
        ExternalVault.save(secret, user, server.id)
        var s = server
        if let i = servers.firstIndex(where: { $0.id == s.id }) {
            s.added = servers[i].added
            s.lines = servers[i].lines(changing: ExternalLine(base: s.base, trusted: s.trusted))
            servers[i] = s
        } else {
            servers.append(s)
        }
        reset(s.id)
        barred[s.id] = nil
        refusals[s.id] = nil
        rerouted[s.id] = nil
        save()
        switched(s)
        sync(s)
        pullStates(least: 0, only: s.id)
        ExternalLive.shared.resume(s.id)
        ExternalShare.shared.signedInAgain(s.id)
    }

    /// 改名字、改要收哪几个库
    func update(_ server: ExternalServer) {
        guard let i = servers.firstIndex(where: { $0.id == server.id }) else { return }
        let old = servers[i]
        // 只收这两样：界面手上那份可能旧了，这会儿里换过线路、权限的不能盖回去
        servers[i].name = server.name
        servers[i].roots = server.roots
        guard servers[i] != old else { return }
        save()
        guard old.roots != server.roots else { return }
        reset(server.id)
        sync(servers[i])
        ExternalLive.shared.resume(server.id)
    }

    func remove(_ id: String) {
        guard let user, let i = servers.firstIndex(where: { $0.id == id }) else { return }
        ExternalShare.shared.forget(id)
        let gone = servers.remove(at: i)
        if gone.kind == .plex { leavePlex(secret(id).password) } else if gone.kind.isMediaServer {
            // 换一条连接去说：手上那条马上要停
            let old = EmbyClient(kind: gone.kind, base: gone.base, transport: ExternalHTTP(server: gone, secret: secret(id)), device: Self.device,
                                 userId: gone.userId, token: secret(id).token)
            Task { await old.signOut(); (old.transport as? ExternalHTTP)?.shutdown() }
        }
        reset(id)
        // 翻到过的没记是哪一台上的：都不留，别的服务器上的翻到时再问
        book.seen = nil
        catalogs[id] = nil
        partly.remove(id)
        status[id] = nil
        barred[id] = nil
        refusals[id] = nil
        ExternalPages.shared.drop(id)
        ServerMemory.shared.forget(id)
        ExternalPool.shared.forget(id)
        TrackMemory.shared.forget(server: id)
        ExternalVault.delete(user, id)
        DiskCache.remove(Self.catalogFile(id))
        save()
        prune()
        Task { await shelve() }
    }

    /// 换了地址、口令、要收的库：手上连着的、记着的都不算了（清单先留着，读到新的再换）
    private func reset(_ id: String) {
        jobs[id]?.cancel()
        jobs[id] = nil
        reading[id] = nil
        logins[id]?.cancel()
        logins[id] = nil
        rerouting[id]?.cancel()
        rerouting[id] = nil
        ExternalPlayback.shared.forget(id)
        links[id]?.shutdown()
        links[id] = nil
        synced[id] = nil
        files[id] = nil
        rooms[id] = nil
        ExternalLive.shared.drop(id)
        forgetSeasons(id)
    }

    /// 点开时记着的不算了（图片、地址里写着原来那条线路）
    func forgetSeasons(_ id: String) {
        looked = [:]
        seasons = seasons.filter { ExternalPath.server(of: $0.key) != id }
        guests = guests.filter { ExternalPath.server(of: $0.key) != id }
    }

    // MARK: 连过去

    func http(_ s: ExternalServer) -> ExternalHTTP {
        if let l = links[s.id] { return l }
        let l = ExternalHTTP(server: s, secret: secret(s.id))
        if s.kind == .folder { l.disk = disk(s) }
        links[s.id] = l
        return l
    }

    func secret(_ id: String) -> ExternalSecret { user.flatMap { ExternalVault.load($0, id) } ?? ExternalSecret() }

    func client(_ s: ExternalServer) -> EmbyClient {
        var c = EmbyClient(kind: s.kind, base: s.base, transport: http(s), device: Self.device, userId: s.userId, token: secret(s.id).token)
        c.policy = s.policy
        c.hid = s.hides
        c.loose = s.loose == true
        let id = s.id, uid = user
        c.heard = { [weak self] u in Task { @MainActor in self?.heard(u, id, uid) } }
        return c
    }

    /// 刷新时顺手问到的：管理员改过权限、用户藏过库
    private func heard(_ u: EmbyUser, _ id: String, _ uid: String?) {
        guard uid == user, let i = servers.firstIndex(where: { $0.id == id }) else { return }
        var s = servers[i]
        s.policy = u.policy ?? s.policy
        s.hides = u.hides
        if !s.roots.isEmpty { s.asked = Date().timeIntervalSince1970 }
        guard s != servers[i] else { return }
        servers[i] = s
        save()
    }

    /// 要人来改的（口令、证书、地址），自己再试也没用。登录被挡的只算一阵子：可能是临时锁定
    func needsHand(_ id: String) -> Bool {
        guard case .failed(let e)? = status[id], e.needsSignIn else { return false }
        return e != .denied || (barred[id]?.until ?? .distantPast) > Date()
    }

    /// 媒体服务器：令牌被作废了（服务器那边登出、改过设置）拿存着的密码重新登录一次再来；这条线路不通就换一条再来
    func media<T: Sendable>(_ s: ExternalServer, _ body: @Sendable (EmbyClient) async throws -> T) async throws -> T {
        // 传进来的那份可能旧了：这会儿里换过线路
        let s = s.kind == .plex ? await near(s) : server(s.id) ?? s
        do {
            let r = try await attempt(s, body)
            worked(s)
            return r
        } catch let e as ExternalError where Self.isLineDown(e) {
            guard let now = await reroute(s) else { throw e }
            return try await attempt(now, body)
        }
    }

    private func attempt<T: Sendable>(_ s: ExternalServer, _ body: @Sendable (EmbyClient) async throws -> T) async throws -> T {
        // 存着的密码已经被拒过：不再去试，反复错会把账户锁住
        if secret(s.id).stale == true { throw ExternalError.signIn }
        if let b = barred[s.id], b.until > Date() { throw b.why }
        let h = http(s), c = client(s)
        do {
            guard c.token != nil else { throw ExternalError.signIn }
            return try await body(c)
        } catch let e as ExternalError where e == .signIn || e == .badResponse {
            // 搬到别的域名去了：令牌没跟过去，那边才不认
            if let to = h.takeStray(), let now = try await relocate(s, to) { return try await attempt(now, body) }
            guard e == .signIn else { throw e }
            return try await body(try await login(s, instead: c.token))
        }
    }

    /// 登录被拒了：密码不对的记进钥匙串（重开 App 也不再试），别的歇一刻钟
    private func rejected(_ id: String, _ e: ExternalError) {
        guard let user else { return }
        switch e {
        case .signIn:
            var k = secret(id)
            k.stale = true
            ExternalVault.save(k, user, id)
        case .denied, .blocked, .challenged:
            barred[id] = (Date().addingTimeInterval(900), e)
        default: return
        }
        status[id] = .failed(e)
    }

    // MARK: 改登录信息

    /// 存着能用的密码（用代码登录的是令牌）：改地址时可以留空
    func keepsPassword(_ id: String) -> Bool {
        let k = secret(id)
        return k.stale != true && !(k.password ?? k.token ?? "").isEmpty
    }

    /// 登录填好的那台。old：改的是哪一台。密码留空、用户名没改、还是同一台服务器的，用钥匙串里存着的那个，不交给界面；
    /// 换了服务器、换了用户的回 nil：要重新输
    func signIn(_ f: ExternalConnect.Found, username: String, password: String, editing old: ExternalServer?) async throws -> ExternalConnect.Draft? {
        guard password.isEmpty, let old, old.kind.isMediaServer, keepsPassword(old.id) else {
            return try await ExternalConnect.signIn(f, username: username, password: password, device: Self.device)
        }
        guard username.trimmingCharacters(in: .whitespacesAndNewlines) == old.username, let id = f.serverId, !id.isEmpty, id == old.serverId, f.kind == old.kind else { return nil }
        guard let mine = secret(old.id).password else { return try await carried(f, old) }
        do { return try await ExternalConnect.signIn(f, username: username, password: mine, device: Self.device) } catch let e as ExternalError {
            // 存着的也不对了：再点一次不能又拿它去试
            if e == .signIn, server(old.id) != nil { rejected(old.id, e) }
            throw e
        }
    }

    /// 几处同时发现令牌不认了（读清单的、开影片的），只登录一次：Jellyfin 上再登录一次，前一个令牌当场作废
    private func login(_ s: ExternalServer, instead old: String?) async throws -> EmbyClient {
        if let job = logins[s.id] { return try await job.value }
        let c = client(servers.first { $0.id == s.id } ?? s)
        // 别处刚换过新的
        if let t = c.token, t != old { return c }
        guard let user else { throw ExternalError.signIn }
        // 用代码登录的没有密码：问一句令牌到底还认不认，真不认了就记下来等人重新登录，不一遍遍去碰
        guard let password = secret(s.id).password else {
            // 连令牌也没有：钥匙串这会儿读不出来（重启后还没解锁）、换了手机没带过来。什么都不写，免得把存着的密码盖掉
            guard c.token != nil else { throw ExternalError.signIn }
            do { try await c.me(); return c } catch let e as ExternalError {
                if e == .signIn, self.user == user, server(s.id) != nil, secret(s.id).token == c.token { rejected(s.id, e) }
                throw e
            }
        }
        let job = Task {
            let r: (userId: String, token: String, policy: ExternalPolicy?)
            do {
                r = try await ExternalCloud.shared.noting(.login, s.id) { try await c.signIn(username: s.username, password: password) }
                // 账户给的还是服务器刚说不认的那一个：再要也一样，歇一会儿
                if s.kind == .plex, r.token == old { throw ExternalError.denied }
            } catch let e as ExternalError {
                if !Task.isCancelled, self.user == user, secret(s.id).password == password { rejected(s.id, e) }
                throw e
            }
            // 这会儿里改过、删掉了，或者换了人
            guard !Task.isCancelled, self.user == user, let i = servers.firstIndex(where: { $0.id == s.id }) else { throw ExternalError.cancelled }
            ExternalVault.save(ExternalSecret(password: password, token: r.token), user, s.id)
            ExternalCloud.shared.serversChanged()
            if servers[i].userId != r.userId || servers[i].policy != r.policy {
                servers[i].userId = r.userId
                servers[i].policy = r.policy ?? servers[i].policy
                save()
            }
            var fresh = c
            fresh.userId = r.userId
            fresh.token = r.token
            fresh.policy = r.policy
            trustImages()          // 取图也用这个令牌
            return fresh
        }
        logins[s.id] = job
        defer { if logins[s.id] == job { logins[s.id] = nil } }
        return try await job.value
    }

    /// 编辑页要的：这台服务器上有哪些媒体库 / 文件夹
    func roots(_ s: ExternalServer, in folder: String? = nil) async throws -> [ExternalRoot] {
        guard s.kind.isMediaServer else { return try await WebDAVClient(base: s.base, transport: http(s)).folders(in: folder) }
        return try await media(s) { try await $0.libraries() }
    }

    // MARK: 读清单

    /// 到时候了的重读一遍。pulled：人在首页、影片库里下拉的；force：设置里点了「更新」
    func refresh(pulled: Bool = false, force: Bool = false) {
        guard ready, model != nil, !DemoData.enabled else { return }
        ExternalGifts.shared.refresh(pulled: pulled)
        let now = Date().timeIntervalSince1970
        for s in servers {
            let age = now - (synced[s.id] ?? 0)
            var least: Double = s.kind.isMediaServer || s.kind == .folder ? (pulled ? 60 : 900) : (pulled ? 600 : 6 * 3600)
            // 移动硬盘几秒就收完；又大又慢的共享要几分钟：隔得久一点
            if !pulled, let t = spent[s.id] { least = max(least, t * 20) }
            // 口令不对、证书没人认：等人来改。自己一遍遍试，有的服务器（Alist）会把这个网络整个锁住
            if !force, needsHand(s.id) { continue }
            // 换设备刚摆出来的，正排着登录
            if ExternalCloud.shared.isEntering(s.id) { continue }
            // 连着回 403：多半是防火墙、限流，一次比一次隔得久（一刻钟起，最长两小时）
            if !force, let r = refusals[s.id], now - r.at < (pulled ? 60 : min(900 * pow(2, Double(r.count - 1)), 7200)) { continue }
            // 认名字的规矩换了新的：不等到时候，现在就重新收一遍
            let old = !s.kind.isMediaServer && catalogs[s.id].map { $0.naming != ExternalNaming.version } ?? false
            if force || old || age > least { sync(s) }
        }
        pullStates(least: pulled ? 10 : 60)
        homeward()
        ask()
    }

    func refresh(_ id: String) {
        if let s = servers.first(where: { $0.id == id }) { sync(s) }
    }

    /// 清掉缓存以后（设置 › 移除缓存）：存着的清单没了，手上的先用着，重取一遍存回去
    func cachesCleared() {
        ExternalGifts.shared.cachesCleared()
        ExternalPages.shared.close(kept: false)
        guard ready, !servers.isEmpty else { return }
        synced = [:]
        looked = [:]
        refresh(force: true)
    }

    /// 界面语言换了：片名、简介换成那种语言的
    func languageChanged() {
        guard ready, hasAny else { return }
        Task { await shelve() }
        ask()
    }

    private func sync(_ s: ExternalServer) {
        guard jobs[s.id] == nil else { return }
        status[s.id] = .syncing
        looked = [:]
        let previous = synced[s.id] == nil ? nil : catalogs[s.id]
        let t0 = Date(), turn = UUID(), isFirst = !s.kind.isMediaServer && (catalogs[s.id] == nil || partly.contains(s.id))
        reading[s.id] = turn
        jobs[s.id] = Task { [weak self] in
            guard let self else { return }
            @Sendable func hand(_ c: ExternalCatalog) { Task { @MainActor in await self.take(c, of: s.id, turn) } }
            let r: Result<ExternalCatalog, ExternalError>
            do {
                if s.kind.isMediaServer {
                    r = .success(try await self.latest(s))
                } else {
                    r = .success(try await WebDAVClient(base: s.base, transport: self.http(s)).catalog(roots: s.roots, previous: previous, progress: nil, partial: isFirst ? hand : nil))
                }
            } catch {
                r = .failure(Self.plain(error))
            }
            // 这会儿里改过、删掉了：这一份不要了
            guard !Task.isCancelled else { return }
            self.jobs[s.id] = nil
            self.reading[s.id] = nil
            if case .failure(let e) = r { ExternalCloud.shared.note(.browse, s.id, since: t0, e) } else { ExternalCloud.shared.note(.browse, s.id, since: t0) }
            // 诊断里只有服务器的种类和用时：地址、名字、片名都不写
            switch r {
            case .success(var c):
                self.refusals[s.id] = nil
                // 服务器强制 https，刚才已经从那边读成了：往后直接去，令牌不再先走一遍明文
                if let up = self.links[s.id]?.upgraded, let now = self.server(s.id), up != now.base {
                    self.adopt(s.id, ExternalLine(base: up, trusted: now.trusted), replacing: true)
                    c = Self.rebased(c, now.base, up)
                }
                // 读到一半换了线路（回到前台时两件事一起做）：图片写的还是原来那条的地址
                if let now = self.server(s.id), now.base != s.base { c = Self.rebased(c, s.base, now.base) }
                Perf.log("external \(s.kind.rawValue) read in \(Perf.ms(since: t0)) ms\(c.truncated && !s.kind.isMediaServer ? ", truncated" : "")")
                self.status[s.id] = .idle
                self.synced[s.id] = Date().timeIntervalSince1970
                if s.kind == .folder { self.spent[s.id] = Date().timeIntervalSince(t0) }
                DiskCache.save(self.synced, Self.syncFile)
                self.partly.remove(s.id)
                if self.catalogs[s.id] != c {
                    await self.replace(s.id, c)
                    self.changed(s.id)
                    await self.shelve()
                } else if previous == nil {
                    DiskCache.save(c, Self.catalogFile(s.id))
                }
                self.ask()
                // 挑过库的，刷新时不问用户自己的那一份：一天另问一次权限
                if s.kind.isMediaServer, let now = self.server(s.id), !now.roots.isEmpty, Date().timeIntervalSince1970 - (now.asked ?? 0) > 86400 {
                    Task { _ = try? await self.media(now) { try await $0.me() } }
                }
            case .failure(let e):
                Perf.log("external \(s.kind.rawValue) failed in \(Perf.ms(since: t0)) ms: \(e.code)")
                self.status[s.id] = e == .cancelled ? .idle : .failed(e)
                switch e {
                case .forbidden, .blocked, .challenged: self.refusals[s.id] = ((self.refusals[s.id]?.count ?? 0) + 1, Date().timeIntervalSince1970)
                default: self.refusals[s.id] = nil
                }
            }
        }
    }

    /// 头一次还没读完，先交出来的一部分：片库、主页、它的页面先有得看。上回读到一半断了的，比手上多才换
    private func take(_ c: ExternalCatalog, of id: String, _ turn: UUID) async {
        func count(_ c: ExternalCatalog) -> Int { c.movies.count + c.shows.reduce(0) { $0 + $1.seasons.reduce(0) { $0 + $1.count } } }
        guard reading[id] == turn, count(c) > (catalogs[id].map(count) ?? 0) else { return }
        partly.insert(id)
        await replace(id, c)
        files[id] = nil
        await shelve()
        ask()
    }

    /// 换上新的一份清单。文件夹、WebDAV 的：季号、第几集是照文件名认的，重收一遍可能变了——看到哪儿、想看、下载好的、追剧照文件跟过去
    private func replace(_ id: String, _ c: ExternalCatalog) async {
        if let old = catalogs[id], server(id)?.kind.isMediaServer == false, let model {
            let wanted = remembered(id, model)
            let shift = await Task.detached(priority: .userInitiated) { ExternalShift(from: old, to: c, on: id, wanted: wanted) }.value
            // 这一会儿里把这台删了：下面记着的都不要了
            guard server(id) != nil else { return }
            model.playback.refile(shift.spots)
            model.watchlist.refile(shift.moved)
            Precache.shared.refile(shift.spots)
            NewEpisodes.shared.refile(shift.flow)
        }
        catalogs[id] = c
    }

    /// 这台上记着的文件：看过的、下载了的
    private func remembered(_ id: String, _ model: AppModel) -> Set<String> {
        Set(model.playback.entries.keys.filter { ExternalPath.server(of: $0) == id } + Precache.shared.items.values.map(\.path).filter { ExternalPath.server(of: $0) == id })
    }

    /// 别的设备上看的合进来了：那边可能还是照旧版本的规矩分的季，照这台的清单归好
    func refile() {
        guard let model else { return }
        for s in servers where !s.kind.isMediaServer {
            guard let c = catalogs[s.id] else { continue }
            let wanted = remembered(s.id, model)
            guard !wanted.isEmpty else { continue }
            var spots: [String: ExternalSpot] = [:]
            c.places(on: s.id) { path, spot in if wanted.contains(path) { spots[path] = spot } }
            model.playback.refile(spots)
        }
    }

    static func plain(_ e: Error) -> ExternalError {
        if let x = e as? ExternalError { return x }
        if e is CancellationError { return .cancelled }
        return e is URLError ? .unreachable : .badResponse
    }

    /// 清单变了：存一次，按编号找文件的那张表重建
    func changed(_ id: String) {
        files[id] = nil
        if let c = catalogs[id] { DiskCache.save(c, Self.catalogFile(id)) }
    }

    // MARK: 并进片库

    func shelve() async {
        // 存着的还没读进来：这时候算出来的是空的，片库里会先少一截
        guard ready, model != nil else { return }
        if building {
            buildAgain = true
            await withCheckedContinuation { waiting.append($0) }
            return
        }
        building = true
        defer { building = false; for w in waiting { w.resume() }; waiting = [] }
        repeat {
            buildAgain = false
            let list = servers.compactMap { s in catalogs[s.id].map { (server: s, catalog: $0) } } + given
            let b = book, english = ContentLanguage.current != nil, uid = user, films = model?.metas ?? [:], shows = model?.seriesMetas ?? [:]
            var shelf = await Task.detached(priority: .userInitiated) { ExternalShelf.build(list, book: b, english: english, films: films, shows: shows) }.value
            guard uid == user, ready else { return }
            shelf.owner = uid ?? ""
            if !buildAgain { model?.setShelf(shelf); welcome() }
        } while buildAgain
        review()
    }

    /// 每台最新加入的那一排。文件夹、WebDAV 里什么都没有的是空的，不出
    private func welcome() {
        guard model != nil else { return }
        var out: [String: [HomeEntry]] = [:]
        for s in servers where catalogs[s.id] != nil { out[s.id] = listed(on: s.id, most: 20) }
        if out != newcomers { newcomers = out }
    }

    /// 清单里有的电影和剧合在一起，新的在前。片库里本来就有的，放片库的那张卡。
    /// 文件夹、WebDAV 的清单就是全部（它的页面画这个）；媒体服务器的只有最新的一小批
    func listed(on id: String, most: Int = .max) -> [HomeEntry] {
        guard let model, let c = catalogs[id] else { return [] }
        var all: [(at: String, path: String, isMovie: Bool)] = c.movies.filter { $0.clip != true }.map { ($0.added ?? "", ExternalPath.file(id, $0.key), true) }
        all += c.shows.map { ($0.added ?? "", ExternalPath.show(id, $0.key), false) }
        all.sort { $0.at > $1.at }
        var seen = Set<String>(), out: [HomeEntry] = []
        let card = c.shows.isEmpty ? { _ in nil } : model.seasonsByShow()
        for x in all where out.count < most {
            guard let e = x.isMovie ? model.video(path: x.path).map({ HomeEntry.movie(model.lead(of: $0)) }) : card(x.path).map({ .series($0) }) else { continue }
            if seen.insert(e.id).inserted { out.append(e) }
        }
        return out
    }

    // MARK: 问资料

    /// 哪些片子还没问过资料：在后台一批批问，问到一些就并一次
    func ask() {
        guard ready, hasAny else { return }
        if asking != nil { askAgain = true; return }
        asking = Task { [weak self] in
            // 和片库自己的几个请求错开
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await self?.askAll()
            guard let self, !Task.isCancelled else { return }
            self.asking = nil
            if self.askAgain { self.askAgain = false; self.ask() }
        }
    }

    private struct Title: Hashable { var kind: ExternalBook.Kind; var title: String; var year: Int? }

    /// 用得着的编号、要拿片名去认的，新的在前。held：现在还不去认、以前认出来的先留着的（ExternalBook.key）
    private func wanted() -> (ids: [(kind: ExternalBook.Kind, id: Int)], names: [Title], held: Set<String>) {
        var ids: [(kind: ExternalBook.Kind, id: Int, at: String)] = [], names: [Title: String] = [:], held = Set<String>()
        for (s, c) in servers.compactMap({ s in catalogs[s.id].map { (s, $0) } }) + given.map({ ($0.server, $0.catalog) }) {
            // 旧版本收的清单没记下哪些没有片名：重新收过一遍才拿去认（朋友分享来的不是自己收的，照旧）
            let marked = s.kind.isMediaServer || c.naming == ExternalNaming.version || given.contains { $0.server.id == s.id }
            func note(_ k: ExternalBook.Kind, _ given: Int?, _ title: String, _ year: Int?, _ added: String?, _ bare: Bool?) {
                let tmdb = ExternalShelf.known(given)
                if let id = tmdb ?? book.id(k, title, year) { ids.append((k, id, added ?? "")) }
                if tmdb == nil, !marked { held.insert(ExternalBook.key(k, title, year)) }
                // 媒体服务器自己有资料：没编号的，同意过 Cuven Max Cloud 才拿片名、年份去认，只为补画面和字标（ExternalShelf.art）。
                // WebDAV、文件夹里没有片名的（手机拍的、拿文件名顶上的）不拿去认：文件名、文件夹名不出这台设备（隐私说明里这样写着）
                if tmdb == nil, marked, bare != true, !s.kind.isMediaServer || year != nil && ExternalCloud.shared.agreed { names[Title(kind: k, title: title, year: year)] = added ?? "" }
            }
            for m in c.movies where m.clip != true { note(.movie, m.tmdb, m.title, m.year, m.added, m.bare) }
            for t in c.shows { note(.tv, t.tmdb, t.title, t.year, t.added, t.bare) }
        }
        var seen = Set<String>()
        let sorted = ids.sorted { $0.at > $1.at }.filter { seen.insert(ExternalBook.key($0.kind, $0.id)).inserted }
        return (sorted.map { ($0.kind, $0.id) }, names.sorted { $0.value > $1.value }.map(\.key), held)
    }

    private func askAll() async {
        let lang = ContentLanguage.current, uid = user
        var dirty = false, round = 0
        // 问到第 1、3、8 批并一次，以后每 10 批一次：每并一次整个界面都要重算
        func settle() async {
            round += 1
            guard dirty, round == 1 || round == 3 || round == 8 || round % 10 == 0 else { return }
            dirty = false
            await shelve()
        }
        // 先认片名：认出来的顺带就有资料。云端说过是哪一部的不用认（ExternalPool）
        let now = Date().timeIntervalSince1970
        for s in servers where s.kind.isMediaServer { if let c = catalogs[s.id] { join(s.id, c.movies.map { .movie($0) } + c.shows.map { .show($0) }) } }
        let names = wanted().names.filter { book.wantsName($0.kind, $0.title, $0.year, now: now) }
        for chunk in Self.chunks(names, 80) {
            let asked = Dictionary(chunk.map { (ExternalBook.query($0.kind, $0.title, $0.year), $0) }) { a, _ in a }
            guard let got = try? await APIClient.shared.metaBatch(Array(asked.keys), lang: lang) else { break }
            guard !Task.isCancelled, uid == user else { return }
            for (q, t) in asked {
                guard let answer = got[q] else { continue }              // 这次没问成
                let hit = answer.flatMap { m in (m.type == "tv") == (t.kind == .tv) && (m.id ?? 0) > 0 ? m : nil }
                book.name(t.kind, t.title, t.year, is: hit?.id, now: now)
                if let hit, let id = hit.id { book.put(hit, t.kind, id) }
                dirty = true
            }
            await settle()
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        // 片名、海报先来（一次 80 部，快），字标跟着补（每部要多问几样，一次 40 部）
        for logo in [false, true] {
            let ids = wanted().ids.filter { logo ? book.wantsLogo($0.kind, $0.id, english: lang != nil, now: now) : book.wants($0.kind, $0.id, english: lang != nil, now: now) }
            for chunk in Self.chunks(ids, logo ? 40 : 80) {
                guard let got = try? await APIClient.shared.metaByID(chunk.map { (type: $0.kind.rawValue, id: $0.id) }, logo: logo, lang: lang), got.byId else { break }
                guard !Task.isCancelled, uid == user else { return }
                for k in chunk {
                    guard let answer = got.items[ExternalBook.key(k.kind, k.id)] else { continue }
                    if let m = answer { book.put(m, k.kind, k.id); dirty = true } else { book.miss(k.kind, k.id, now: now) }
                }
                await settle()
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        guard !Task.isCancelled, uid == user else { return }
        // 手上只有一部分时，没读到的那些的资料不能当成用不着的
        if partly.isEmpty { prune() } else { saveBook() }
        if dirty { await shelve() }
    }

    /// 用不着的资料不留，存一次
    private func prune() {
        let w = wanted()
        book.sizes = book.sizes?.filter { server(ExternalPath.server(of: $0.key)) != nil }
        book.keep(ids: Set(w.ids.map { ExternalBook.key($0.kind, $0.id) }), names: Set(w.names.map { ExternalBook.key($0.kind, $0.title, $0.year) }).union(w.held))
        if servers.isEmpty { DiskCache.remove(Self.syncFile) }
        saveBook()
    }

    func saveBook() {
        if hasAny { DiskCache.save(book, ExternalBook.file) } else { DiskCache.remove(ExternalBook.file) }
    }

    static func chunks<T>(_ l: [T], _ n: Int) -> [[T]] { stride(from: 0, to: l.count, by: n).map { Array(l[$0..<min($0 + n, l.count)]) } }

    // MARK: 一季里的每一集

    private func find(_ seriesPath: String) -> (server: ExternalServer, show: ExternalShow, season: ExternalSeason)? {
        guard let t = ExternalPath.tv(seriesPath), let n = t.season, let s = server(t.server), let show = catalogs[t.server]?.show(t.show),
              let season = show.seasons.first(where: { $0.number == n }) else { return nil }
        return (s, show, season)
    }

    private func episodes(_ seriesPath: String) async throws -> [ExternalEpisode] {
        await waitReady()
        // 朋友分享来的：全在清单里，那台服务器问不到
        if let t = ExternalPath.tv(seriesPath), server(t.server) == nil {
            guard let s = catalog(t.server)?.show(t.show)?.seasons.first(where: { $0.number == t.season }) else { throw ExternalError.notFound }
            return s.episodes
        }
        // 清单里没有的（清过缓存、从别处点进来的）：先问有哪几季
        if find(seriesPath) == nil { try await open(show: seriesPath) }
        guard let f = find(seriesPath) else { throw ExternalError.notFound }
        guard f.server.kind.isMediaServer else { return f.season.episodes }
        if let hit = seasons[seriesPath], Date().timeIntervalSince(hit.at) < 600 { return hit.list }
        do {
            let list = try await media(f.server) { try await $0.episodes(show: f.show, season: f.season) }
            seasons[seriesPath] = (Date(), list)
            review()
            return list
        } catch {
            // 这会儿连不上：刚才取过的先用着
            if let old = seasons[seriesPath] { return old.list }
            throw Self.plain(error)
        }
    }

    /// 点开过的那几季里有没有这一集：在哪一季、第几集
    func opened(episode key: String, on id: String) -> (series: String, number: Int?)? {
        for (series, s) in seasons where ExternalPath.server(of: series) == id {
            // 没写集号的，编的那个号不能拿去问别处
            if let e = s.list.first(where: { $0.file.key == key }) { return (series, e.label == nil ? e.number : nil) }
        }
        return nil
    }

    /// 这部剧在别处看过了：记着的分集不算数，下次点开重取
    func forgetEpisodes(of show: String, on id: String) {
        seasons = seasons.filter { k, _ in ExternalPath.tv(k).map { $0.server != id || $0.show != show } ?? true }
        if let i = catalogs[id]?.shows.firstIndex(where: { $0.key == show }), catalogs[id]?.shows[i].opened != nil { catalogs[id]?.shows[i].opened = 1 }
    }

    /// 换成分集列表认得的样子（APIClient.episodes 遇到外接的路径走这里）。
    /// 有下载好的：服务器连不上、半天没有回应，就先列它们（接着等，读到了下次用得上）
    func episodeFiles(_ seriesPath: String) async throws -> [EpisodeFile] {
        let kept = Precache.shared.episodes(of: seriesPath)
        let list: [ExternalEpisode]
        if kept.isEmpty {
            list = try await episodes(seriesPath)
        } else if NetworkAuto.shared.offline {
            // 没有网：放得出来的就是它们，不用等
            return kept
        } else {
            let job = Task { try await self.episodes(seriesPath) }
            guard let got = try? await Self.first(job, within: 8) else { return kept }
            list = got
        }
        guard let server = ExternalPath.server(of: seriesPath) else { return [] }
        // 一个文件里有两集的只列一次：列表按路径认
        var seen = Set<String>()
        return list.map { EpisodeFile(ep: $0.number, path: ExternalPath.file(server, $0.file.key), name: $0.file.name, size: book.size($0.file, server), last: $0.last, label: $0.label, state: $0.state, runtime: $0.runtime) }
            .filter { seen.insert($0.path).inserted }
    }

    /// 服务器自己给的分集标题、简介、剧照。TMDB 上问得到的先用 TMDB 的（跟着界面语言），这里补它没有的
    func episodeInfo(_ seriesPath: String) async -> [Int: SeasonEpisode] {
        guard let list = try? await episodes(seriesPath) else { return [:] }
        return Dictionary(list.map { e in
            var one = SeasonEpisode(ep: e.number, name: e.name, overview: e.overview, still: e.still, runtime: e.runtime)
            one.airDate = e.label
            return (e.number, one)
        }) { a, _ in a }
    }

    // MARK: 放哪个文件

    /// 要放的那一份：从哪儿取、怎么报进度
    struct Opened {
        var http: ExternalHTTP
        var file: ExternalFile
        var stream: ExternalStream
        /// 报进度的（媒体服务器才有）
        var client: EmbyClient?
    }

    /// ahead：还没点播放，先打开着的（ExternalPlayback.ready）：不算进运行情况，也不收进清单，真的放了再补（took）
    func open(_ path: String, name: String, ahead: Bool = false) async throws -> Opened {
        await waitReady()
        guard let (id, key) = ExternalPath.split(path), let s = servers.first(where: { $0.id == id }) else { throw ExternalError.notFound }
        guard s.kind.isMediaServer else {
            guard let f = webdavFile(id, key) else { throw partly.contains(id) ? ExternalError.unreachable : s.kind == .folder ? ExternalError.removed : .notFound }
            let h = http(s)
            let o = Opened(http: h, file: f, stream: WebDAVClient(base: s.base, transport: h).stream(f), client: nil)
            if s.kind == .folder { try await arrive(o, path, ahead: ahead) }
            return o
        }
        // 管理员不许这个账户播放：服务器自己不拦，由客户端照办
        if s.policy?.plays == false { throw ExternalError.refused }
        let f = listed(id, key) ?? Self.guess(key, name), ask = { try await self.media(s) { try await $0.stream(f) } }
        let stream = ahead ? try await ask() : try await ExternalCloud.shared.noting(.open, id, ask)
        if !ahead { took(path) }
        // 问的时候可能换过线路
        let now = server(id) ?? s
        return Opened(http: http(now), file: f, stream: stream, client: client(now))
    }

    /// 服务器知道这份文件是什么、多大。.strm 没放过的不知道；这里看到一半的，服务器放的时候探过了
    func isProbed(_ path: String) -> Bool {
        guard let (id, key) = ExternalPath.split(path) else { return false }
        if model?.playback.entries[path] != nil { return true }
        guard let f = listed(id, key) else { return false }
        return f.container != "strm" && (f.size ?? 0) > 0
    }

    /// 服务器没探过的那一份，原文件从哪儿取（和 weigh 同一个地址）。探过的、不许放的、朋友分享来的没有；Plex 要先问让不让放，也没有
    func unprobed(_ path: String) -> (http: ExternalHTTP, url: URL, headers: [String: String], modified: String?)? {
        guard let (id, key) = ExternalPath.split(path), let s = server(id), s.kind.isMediaServer, s.kind != .plex, s.policy?.plays != false, !isProbed(path),
              !ExternalShare.shared.isBorrowed(path), !ExternalMore.shared.isExtra(path) else { return nil }
        let f = listed(id, key), c = client(s), ids = key.split(separator: "~", maxSplits: 1).map(String.init)
        guard let item = f?.item ?? ids.first, let u = c.raw(item, f?.source ?? (ids.count > 1 ? ids[1] : nil)) else { return nil }
        return (http(s), u, c.headers, f?.modified)
    }

    /// 从翻库、搜索那里直接放的：收进清单，「继续观看」才有它
    func took(_ path: String) {
        guard let (id, key) = ExternalPath.split(path), listed(id, key) == nil, server(id)?.kind.isMediaServer == true,
              !isPart(path), !ExternalMore.shared.isExtra(path), model?.playback.entries[path]?.seriesPath == nil else { return }
        adopt(path)
    }

    /// 媒体服务器上的一份：清单里的，点开过的那几季里的
    func listed(_ id: String, _ key: String) -> ExternalFile? {
        catalogs[id]?.movies.lazy.flatMap(\.files).first { $0.key == key } ?? seasons.values.lazy.flatMap(\.list).first { $0.file.key == key }?.file
    }

    /// 都没有的：路径里的编号就够了（条目编号，或者「条目~媒体源」）
    static func guess(_ key: String, _ name: String) -> ExternalFile {
        let ids = key.split(separator: "~", maxSplits: 1).map(String.init)
        return ExternalFile(key: key, name: name, size: nil, container: (name as NSString).pathExtension.lowercased(), modified: nil,
                            item: ids.first, source: ids.count > 1 ? ids[1] : nil)
    }

    /// 清单里的那一份。Emby / Jellyfin 的分集不在清单里
    func webdavFile(_ id: String, _ key: String) -> ExternalFile? {
        if files[id] == nil, let c = catalogs[id] {
            var all: [String: ExternalFile] = [:]
            for m in c.movies { for f in m.files { all[f.key] = f } }
            for t in c.shows { for s in t.seasons { for e in s.episodes { all[e.file.key] = e.file } } }
            files[id] = all
        }
        return files[id]?[key]
    }

    // MARK: 下载

    /// 有没有一份能整份取走的原文件（给不给「下载」）：光盘的文件夹没有（镜像是一份文件，有）；服务器不让下、分成几段的也不给。清单里没有它的说不准，先当有
    func hasOriginal(_ path: String) -> Bool {
        guard mayDownload(path), !isSplit(path) else { return false }
        guard let (id, key) = ExternalPath.split(path), let f = webdavFile(id, key) else { return true }
        return f.disc != true || f.container == "iso"
    }

    /// 下载要的：这份文件现在什么样、从哪儿取（Precache 排队时叫）。was、doubt 见 ExternalSource.find
    func locate(_ path: String, name: String, was: ExternalCopy?, doubt: Bool) async throws -> ExternalSource {
        // 系统为后台下载叫醒 App 时界面还没起来（attach 没走到）：名单自己读
        if model == nil, user == nil, !Self.owner.isEmpty, !DemoData.enabled { open(Self.owner) }
        await waitReady()
        // 没登录、WebDAV 的清单还没读到：说不准，过一会儿再问
        guard user != nil, let id = ExternalPath.server(of: path) else { throw ExternalError.unreachable }
        if let s = servers.first(where: { $0.id == id }), !s.kind.isMediaServer, catalogs[id] == nil { throw ExternalError.unreachable }
        guard mayDownload(path) else { throw ExternalError.noDownload }
        let o = try await open(path, name: name)
        return try await ExternalSource.find(o.stream, http: o.http, door: o.client?.door(o.stream), was: was, doubt: doubt)
    }

    /// 下载好的那一份：从本机放，不问服务器（服务器还在名单里的，进度照样报给它）。没下完、缺了文件的是 nil
    func kept(_ path: String) async -> Opened? {
        guard let dir = Precache.shared.folder(of: path) else { return nil }
        let film = await Task.detached(priority: .userInitiated) { ExternalCopy.load(in: dir).flatMap { $0.isWhole(in: dir) ? $0 : nil } }.value
        guard let film, let (id, key) = ExternalPath.split(path) else { return nil }
        let s = servers.first { $0.id == id }
        return Opened(http: s.map { http($0) } ?? ExternalHTTP(base: "", login: nil, trusted: nil),
                      file: ExternalFile(key: key, name: "", size: film.size, container: film.container, modified: film.version),
                      stream: film.stream(in: dir), client: s.flatMap { $0.kind.isMediaServer ? client($0) : nil })
    }

    /// 下载了的，那台服务器上还有没有：没有了的记下来（Precache.orphans），照样放得了、删得掉
    private func review() { Precache.shared.review(servers: Set(servers.map(\.id))) { self.isGone($0, of: $1) } }

    /// nil = 说不准（清单还没读到、没收全，这一季还没点开过），照原来的
    private func isGone(_ path: String, of series: String?) -> Bool? {
        guard let (id, key) = ExternalPath.split(path), let s = servers.first(where: { $0.id == id }), let c = catalogs[id] else { return nil }
        guard s.kind.isMediaServer else {
            let there = webdavFile(id, key) != nil
            return !there && c.truncated ? nil : !there
        }
        // 媒体服务器的清单不是全部：核对过说没有了的才算没有了（ExternalKept）
        let slot = series.flatMap { ExternalPath.tv($0) }.map { "tv/" + $0.show } ?? String(key.prefix { $0 != "~" })
        if c.gone?.contains(slot) == true { return true }
        if let series { return seasons[series].map { l in !l.list.contains { $0.file.key == key } } }
        return c.movie(slot).flatMap { m in m.brief == true ? nil : !m.files.contains { $0.key == key || $0.item == slot || $0.source == slot } }
    }

    /// 等它，最多这么多秒；到点还没好是 nil，那件事接着做
    static func first<T: Sendable>(_ job: Task<T, Error>, within seconds: Double) async throws -> T? {
        let (results, out) = AsyncStream.makeStream(of: Result<T, Error>?.self)
        Task { out.yield(await job.result) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            out.yield(nil)
        }
        for await r in results { return try r?.get() }
        return nil
    }

    // MARK: 图

    /// 外接服务器上的海报：交给认得它、认得它证书的出口。每条线路都认：换线路以前画上的还写着原来的地址
    private func trustImages() {
        var now: [String: ExternalHTTP] = [:], list: [ExternalImageTrust.Door] = []
        for (s, l) in servers.filter({ $0.kind != .folder }).flatMap({ s in s.routes.map { (s, $0) } }) {
            // Plex 的图要带令牌才给：换了令牌的重开一个
            let own = s.kind.isMediaServer ? secret(s.id).token : nil, token = s.kind == .plex ? own : nil, key = "\(l.base) \(l.trusted ?? "") \(token.map(ExternalPath.hash) ?? "")"
            let h = now[key] ?? pictures[key] ?? ExternalHTTP(base: l.base, login: nil, trusted: l.trusted)
            if s.kind == .plex, h.plex == nil { h.plex = PlexBridge(base: l.base, machine: s.serverId, user: s.userId, own: PlexIdentity.headers(Self.device, token: token)) }
            now[key] = h
            // Emby、Jellyfin 平时空着手要图，不给的才带上（ExternalImageTrust.fetch）
            let login = s.kind == .plex || own?.isEmpty != false ? [:] : EmbyClient(kind: s.kind, base: l.base, transport: h, device: Self.device, userId: s.userId, token: own).headers
            list.append((l.base, h, login))
        }
        for (k, h) in pictures where now[k] == nil { h.shutdown() }
        pictures = now
        ExternalImageTrust.set(list)
    }
}

extension EpisodeFile {
    var isExternal: Bool { ExternalPath.isExternal(path) }
}

extension Precache {
    /// 下载好了的外接影片放在哪个目录；没下、没下完的是 nil
    func folder(of path: String) -> URL? { item(path: path).flatMap { $0.isWhole ? PrecacheFiles.dir($0.id) : nil } }

    /// 这一季里下载好了的
    func episodes(of series: String) -> [EpisodeFile] {
        items.values.filter { $0.series == series && $0.isWhole }.sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
            .map { EpisodeFile(ep: $0.episode, path: $0.path, name: $0.name, size: $0.size, last: $0.last, label: $0.label) }
    }
}

extension AppModel {
    /// 一季里每一集的标题、简介、剧照、时长：按编号问 TMDB；外接的那几季，TMDB 没有的拿那台服务器自己给的补。
    /// 问不到就是空的
    func episodeInfo(_ seriesPath: String, tmdb: Int? = nil) async -> [Int: SeasonEpisode] {
        let s = season(path: seriesPath), mine = ExternalPath.isExternal(seriesPath), kept = OfflineKit.shared.episodes(seriesPath)
        // 没有网：照下载时存着的那一份
        if NetworkAuto.shared.offline, !kept.isEmpty { return kept }
        var out = mine ? await ExternalStore.shared.episodeInfo(seriesPath) : [:]
        // 片库的目录没写第几季时记的是 0：当第 1 季问（TMDB 的第 0 季是特别篇，集名、剧照会配成特别篇的）。外接的 0 就是特别篇
        let n = mine ? s?.season ?? 1 : max(1, s?.season ?? 1)
        guard let id = tmdb ?? s?.tmdbId ?? seriesMetas[seriesPath]?.id, id > 0,
              let list = try? await APIClient.shared.season(tmdbId: id, season: n, lang: ContentLanguage.current) else { return out.merging(kept) { a, b in (a.name ?? "").isEmpty ? b : a } }
        // 没写集号、按日期播的那几集：拿日期去对是哪一集
        let dated = Dictionary(out.values.compactMap { e in e.airDate.flatMap { d in e.ep.map { (d, $0) } } }) { a, _ in a }
        for e in list {
            for k in Set([e.ep, e.airDate.flatMap { dated[String($0.prefix(10))] }].compactMap { $0 }) {
                var e = e
                if let own = out[k] {
                    if (e.name ?? "").isEmpty { e.name = own.name }
                    if (e.overview ?? "").isEmpty { e.overview = own.overview }
                    if (e.still ?? "").isEmpty { e.still = own.still }
                    if (e.runtime ?? 0) == 0 { e.runtime = own.runtime }
                }
                e.ep = k
                out[k] = e
            }
        }
        return out
    }
}
