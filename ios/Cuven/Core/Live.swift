import AVFoundation
import AVKit
import Foundation
import Observation

// 直播（用户要求 2026-12-15：「帮我在 Cuven Max 中添加 IPTV 源提供的节目或流媒体」「自研转播，支持尽可能多的 iptv」）。
// 频道表从账户服务来（security.cuven.us /v1/live/channels，只给控制台里开通了直播的账户）；放的时候要一组转播地址
// （/v1/live/play → https://live.cuven.us/v/<通行证>/index.m3u8，源站地址和账号都在后端）。
// 一个台有几条流：第一条放不出来（出错、12 秒还没起来）就自动换下一条。收藏、最近看过存本机，也同步到云端（集合 live，SavedSync.swift）。

struct LiveChannel: Codable, Identifiable, Hashable, Sendable {
    let id: String
    /// 台名
    let n: String
    /// 台标
    let l: String?
    /// 国家或地区（两个字母）
    let c: String?
    /// 分类
    let g: [String]?
    /// 画质（竖向像素，比如 1080）：只拿来挑精选，不给用户看（直播不显示清晰度，用户要求 2026-12-21）
    let q: Int?
    /// 能放的流有几条
    let s: Int

    var name: String { n }
    var logo: URL? { l.flatMap { URL(string: $0) } }
    var country: String? { c }
    var categories: [String] { g ?? [] }

    /// 国家或地区的名字（系统按界面语言给）
    static func regionName(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return L10n.locale.localizedString(forRegionCode: code) ?? code
    }

    /// 列表里第二行：国家 · 分类（分类照界面语言写名字，和卡片上一样；以前是表里的英文代码）。
    /// 不写清晰度：直播不给用户看清晰度和个数（用户要求 2026-12-21）
    var detail: String {
        [Self.regionName(c), categories.first.map(Self.categoryName)].compactMap { $0 }.joined(separator: " · ")
    }
}

struct LiveCatalog: Codable, Sendable {
    let at: Double
    let channels: [LiveChannel]
}

/// 国家或分类，和它下面有几个台
struct LiveCount: Identifiable, Hashable, Sendable {
    let key: String
    let count: Int
    var id: String { key }
}

/// 浏览的入口：某个国家、某个分类、收藏、最近
enum LiveFilter: Hashable, Sendable {
    case country(String)
    case category(String)
    case favorites
    case recents

    var title: String {
        switch self {
        case .country(let c): LiveChannel.regionName(c) ?? c
        case .category(let g): g
        case .favorites: L("收藏的频道")
        case .recents: L("最近看过")
        }
    }
}

/// 看某一个台；context 是从哪一串里点进来的（上一个 / 下一个台、旁边的频道列表）
struct LiveWatchTarget: Hashable, Sendable {
    let id: String
    let context: [String]
}

@MainActor
@Observable
final class LiveStore: SavedLists {
    static let shared = LiveStore()

    enum Access: Equatable { case unknown, allowed, denied }

    private(set) var access: Access = .unknown
    private(set) var channels: [LiveChannel] = []
    private(set) var loading = false
    private(set) var failure: String?
    private(set) var favorites: [String] = []
    private(set) var recents: [String] = []
    /// 国家和地区（台多的在前）、分类（台多的在前）：频道表换了才重算
    private(set) var regions: [LiveCount] = []
    private(set) var categories: [LiveCount] = []

    @ObservationIgnored private var byID: [String: LiveChannel] = [:]
    @ObservationIgnored private var loadedAt: Date?
    /// 收藏、最近看过是谁的
    @ObservationIgnored private(set) var owner: String?
    /// 上次和云端对齐时的样子（三方合并的底）；没对过、换了账户是 nil
    @ObservationIgnored private var base: Saved?
    /// 正要写上去的那一份
    @ObservationIgnored private var sent: Saved?
    private let sync = SavedSync("live")

    private static let prefsKey = "cuven_live_prefs"
    private static var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("live-catalog.json")
    }

    private struct Prefs: Codable {
        var owner: String?
        var fav: [String]
        var recent: [String]
        /// 上次改的时间（毫秒）
        var at: Double
        /// 上次和云端对齐时的样子（旧版存的没有这一项）
        var base: Saved?
        /// 正要写上去、还没收到回话的那一份（App 这时被关掉，下次也认得出云端那份是自己写的）
        var sent: Saved?
    }

    /// 云端那一份的样子（集合 live）。旧版 App 也读写它：格式别动，at 要比它手里那份晚它才认
    private struct Saved: Codable {
        var fav: [String]
        var recent: [String]
        var at: Double

        init(fav: [String], recent: [String], at: Double) {
            self.fav = fav
            self.recent = recent
            self.at = at
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fav = try c.decodeIfPresent([String].self, forKey: .fav) ?? []
            recent = try c.decodeIfPresent([String].self, forKey: .recent) ?? []
            at = try c.decodeIfPresent(Double.self, forKey: .at) ?? 0
        }
    }

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.prefsKey), let p = try? JSONDecoder().decode(Prefs.self, from: d) {
            owner = p.owner
            favorites = p.fav
            recents = p.recent
            prefsAt = p.at
            base = p.base
            sent = p.sent
        }
        // 上次的频道表先摆出来（同一个账户的），后台再刷新
        if let url = Self.cacheURL, let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(LiveCatalog.self, from: d),
           owner != nil, owner == TokenBroker.stored()?.userId {
            setChannels(c.channels)
            access = .allowed
        }
        sync.list = self
    }

    @ObservationIgnored private var prefsAt: Double = 0

    func channel(_ id: String) -> LiveChannel? { byID[id] }
    func isFavorite(_ id: String) -> Bool { favorites.contains(id) }

    // MARK: 国家和地区（用户要求 2026-12-18「进入直播页面需要先选择国家和地区 并允许更改」）

    /// 选「所有国家和地区」时存的值
    static let allRegions = "ALL"
    /// 选的国家或地区（两个字母的代码，或 allRegions）；还没选是 nil：直播页先请人选。存在本机（换账户不清）
    private(set) var region: String? = UserDefaults.standard.string(forKey: "cuven_live_region")

    func setRegion(_ code: String) {
        guard code != region else { return }
        region = code
        UserDefaults.standard.set(code, forKey: "cuven_live_region")
        homePicks = nil
        featuredPicks = nil
    }

    /// 选的地区里的台（没选、选了「所有国家和地区」：全部）
    var regionChannels: [LiveChannel] {
        guard let r = region, r != Self.allRegions else { return channels }
        return channels.filter { $0.c == r }
    }

    /// 能拿来推荐的：有台标（没台标的格子是空的），不是成人分类
    private static func showable(_ ch: LiveChannel) -> Bool {
        ch.l?.isEmpty == false && !ch.categories.contains { ["xxx", "adult"].contains($0.lowercased()) }
    }

    /// 主页「直播」那一排随机挑的频道（用户要求 2026-12-18「随机调选10个频道来展示」）：这次打开 App 挑一次，
    /// 来回切页面不换；频道表换了、换了国家和地区再挑。先从选的地区里挑，不够 10 个再从全部里补
    @ObservationIgnored private var homePicks: (key: String, ids: [String])?

    func homeChannels(_ n: Int = 10) -> [LiveChannel] {
        let key = "\(channels.count)|\(region ?? "-")"
        if let p = homePicks, p.key == key { return p.ids.compactMap { byID[$0] } }
        var ids = regionChannels.filter(Self.showable).shuffled().prefix(n).map(\.id)
        if ids.count < n {
            let have = Set(ids)
            ids += channels.filter { Self.showable($0) && !have.contains($0.id) }.shuffled().prefix(n - ids.count).map(\.id)
        }
        homePicks = (key, ids)
        return ids.compactMap { byID[$0] }
    }

    /// 直播页顶上的精选：这个地区里画质高、源多的前 30 个随机挑 n 个（这次打开 App 定一次，换地区再挑）
    @ObservationIgnored private var featuredPicks: (key: String, ids: [String])?

    func featuredChannels(_ n: Int = 7) -> [LiveChannel] {
        let key = "\(channels.count)|\(region ?? "-")"
        if let p = featuredPicks, p.key == key { return p.ids.compactMap { byID[$0] } }
        let ranked = regionChannels.filter(Self.showable).sorted { ($0.q ?? 0, $0.s) > ($1.q ?? 0, $1.s) }
        let ids = ranked.prefix(30).shuffled().prefix(n).map(\.id)
        featuredPicks = (key, ids)
        return ids.compactMap { byID[$0] }
    }

    private func setChannels(_ list: [LiveChannel]) {
        channels = list
        byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var rc: [String: Int] = [:]
        var gc: [String: Int] = [:]
        for ch in list {
            if let c = ch.c { rc[c, default: 0] += 1 }
            for g in ch.categories { gc[g, default: 0] += 1 }
        }
        regions = rc.map { LiveCount(key: $0.key, count: $0.value) }.sorted { $0.count > $1.count || ($0.count == $1.count && $0.key < $1.key) }
        categories = gc.map { LiveCount(key: $0.key, count: $0.value) }.sorted { $0.count > $1.count || ($0.count == $1.count && $0.key < $1.key) }
    }

    /// 打开主页、直播页时：半小时内刷新过就不再取（频道表一两兆）
    func refreshIfNeeded() async {
        let uid = TokenBroker.stored()?.userId
        if uid != owner {
            // 换了账户：上一个账户的东西不留
            owner = uid
            access = .unknown
            setChannels([])
            favorites = []
            recents = []
            prefsAt = 0
            base = nil
            sent = nil
            loadedAt = nil
            savePrefs(push: false)
        }
        if let t = loadedAt, Date().timeIntervalSince(t) < 1800, access != .unknown {
            // 频道表不用再取，收藏和最近看过还是对一下（别的设备可能刚改过；上次没写上去的也在这时补）
            sync.refresh()
            return
        }
        await refresh()
    }

    func refresh() async {
        guard !loading, let uid = TokenBroker.stored()?.userId else { return }
        loading = true
        defer { loading = false }
        let reply = await SecurityAPI.authed("GET", "/v1/live/channels", timeout: 40)
        // 等回复的时候换了人登录：这份是给上一个人的，不要，替现在这个人重新取（另开一个任务：叫这里的页面可能已经不在了）
        guard uid == TokenBroker.stored()?.userId else {
            Task { await refreshIfNeeded() }
            return
        }
        switch reply {
        case .success(let data):
            guard let c = try? JSONDecoder().decode(LiveCatalog.self, from: data) else {
                failure = "请稍后再试。"
                return
            }
            setChannels(c.channels)
            access = .allowed
            failure = nil
            loadedAt = Date()
            if let url = Self.cacheURL { try? data.write(to: url, options: .atomic) }
            await sync.run().value
        case .failure(let f):
            if f.status == 403, f.code == "live_not_enabled" {
                access = .denied
                setChannels([])
                loadedAt = Date()
                if let url = Self.cacheURL { try? FileManager.default.removeItem(at: url) }
            } else if !f.isNetwork {
                failure = "请稍后再试。"
            } else if channels.isEmpty {
                // 没联网、手里也没有存着的：别一直转圈，说清楚怎么办（有存着的就照旧显示存着的）
                failure = "无法连接网络。请检查网络连接后重试。"
            }
        }
    }

    struct PlayReply: Decodable, Sendable {
        let id: String
        let name: String
        let logo: String?
        let urls: [String]
    }

    func playURLs(_ id: String) async -> Result<[URL], SecurityAPI.Failure> {
        switch await SecurityAPI.authedJSON("POST", "/v1/live/play", ["id": id], as: PlayReply.self) {
        case .success(let r):
            let urls = r.urls.compactMap { URL(string: $0) }
            return urls.isEmpty ? .failure(SecurityAPI.Failure(status: 404, code: "no_stream", message: L("这个频道暂时无法播放。请尝试其他频道。"))) : .success(urls)
        case .failure(let f):
            return .failure(f)
        }
    }

    // MARK: 收藏、最近看过

    func toggleFavorite(_ id: String) {
        if let i = favorites.firstIndex(of: id) { favorites.remove(at: i) } else { favorites.insert(id, at: 0) }
        savePrefs(push: true)
    }

    func noteWatched(_ id: String) {
        recents.removeAll { $0 == id }
        recents.insert(id, at: 0)
        if recents.count > 30 { recents.removeLast(recents.count - 30) }
        savePrefs(push: true)
    }

    /// 存本机，连同上次对齐时的样子（重启以后还认得出别处拿掉过什么）。push：是这台改的，过一会儿和云端对一次（SavedSync）
    private func savePrefs(push: Bool) {
        if push { prefsAt = Date().timeIntervalSince1970 * 1000 }
        let p = Prefs(owner: owner, fav: favorites, recent: recents, at: prefsAt, base: base, sent: sent)
        if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: Self.prefsKey) }
        if push { sync.touch() }
    }

    var syncs: Bool { access == .allowed }

    func merge(cloud data: Data?) throws -> Data? {
        let cloud = try data.map { try JSONDecoder().decode(Saved.self, from: $0) }
        // 上次其实写上了、只是没收到回话：云端这份就是那时写的，拿它当底（不然这台后来取消的，会被当成别处新加的又放回来）
        if let cloud, let sent, sent.at == cloud.at { base = sent }
        // 云端还没有（第一次写、被清掉了）：不当成别处全取消了，本机的都留着
        let old = cloud == nil ? nil : base
        let there = cloud ?? Saved(fav: [], recent: [], at: 0)
        let newer = prefsAt >= there.at
        let fav = SavedMerge.ids(favorites, base: old?.fav, cloud: there.fav, newer: newer)
        let seen = Array(SavedMerge.ids(recents, base: old?.recent, cloud: there.recent, newer: newer).prefix(30))
        if fav != favorites { favorites = fav }
        if seen != recents { recents = seen }
        base = cloud
        if fav == there.fav, seen == there.recent {
            prefsAt = there.at
            sent = nil
        } else {
            // 比云端那份晚，旧版 App 才认（几台设备的钟差一点也不怕）
            prefsAt = max(Date().timeIntervalSince1970 * 1000, there.at + 1)
            sent = Saved(fav: fav, recent: seen, at: prefsAt)
        }
        savePrefs(push: false)
        return try sent.map { try JSONEncoder().encode($0) }
    }

    func mergeSaved() {
        base = sent
        sent = nil
        savePrefs(push: false)
    }
}

// MARK: - 放

/// 直播的播放器：一个台的几条流按顺序试；出错或者 12 秒还没放起来就换下一条，全不行就说一声
@MainActor
@Observable
final class LivePlayback {
    static let shared = LivePlayback()

    /// paused：被别处叫停的（hush）。人在系统播放器里自己按的暂停不算，还是 playing
    enum State: Equatable { case idle, loading, playing, paused, failed(String) }

    let player: AVPlayer = {
        let p = AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = true
        p.allowsExternalPlayback = true
        return p
    }()

    private(set) var current: LiveChannel?
    private(set) var state: State = .idle
    /// 第几条流（从 1 数，给界面说「换到第 2 条」）
    private(set) var streamNumber = 0
    private(set) var streamCount = 0
    /// 画中画开着：离开看台的页面也接着放（LivePiP 写）
    fileprivate(set) var inPiP = false
    let pip = LivePiP()

    // MARK: 字幕（用户要求 2026-12-18「为直播接入字幕」）
    //
    // 频道自己带的字幕：HLS 里的字幕轨（WebVTT），电视台的隐藏式字幕（CEA-608 / 708，HLS 里声明成 CLOSED-CAPTIONS）。
    // 字幕的样子交给系统播放器，照用户在「设置 › 辅助功能 › 字幕与隐藏式字幕」里选的画。
    // 没选过：交给播放器按系统设置自动选（开了「隐藏式字幕 + SDH」就自动出）。
    // 选过一次（这里的菜单、系统播放器自己的字幕菜单、键盘 C）就记住开 / 关和语言，换台、换线路照这个来。
    // 台里没有字幕就说没有：HLS 的声音 App 拿不到，没法现场转成文字。

    struct Caption: Identifiable, Hashable {
        let id: String
        let name: String
        let language: String?
    }

    /// 这一路流里能选的字幕（空的：这个台没有，或者还没读到）
    private(set) var captions: [Caption] = []
    /// 开着的那一条（nil：关）
    private(set) var captionID: String?
    /// 这一路流的字幕已经读过了（读过还是空的，才说「没有字幕」）
    private(set) var captionsLoaded = false
    @ObservationIgnored private var captionGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var captionOptions: [String: AVMediaSelectionOption] = [:]
    @ObservationIgnored private var selectionObs: NSObjectProtocol?

    private static let captionsKey = "cuven_live_captions"
    private static let captionLanguageKey = "cuven_live_caption_language"

    /// 选一条（nil：关），记住开 / 关和语言
    func selectCaption(_ id: String?) {
        guard let item = player.currentItem, let group = captionGroup else { return }
        let opt = id.flatMap { captionOptions[$0] }
        item.select(opt, in: group)
        captionID = opt == nil ? nil : id
        rememberCaption(opt)
    }

    private func rememberCaption(_ opt: AVMediaSelectionOption?) {
        UserDefaults.standard.set(opt == nil ? "off" : "on", forKey: Self.captionsKey)
        if let lang = opt?.extendedLanguageTag ?? opt?.locale?.identifier {
            UserDefaults.standard.set(lang, forKey: Self.captionLanguageKey)
        }
    }

    /// 开 / 关（外接键盘的 C）
    func toggleCaptions() {
        if captionID != nil {
            selectCaption(nil)
        } else if let c = preferredCaption() {
            selectCaption(c.id)
        }
    }

    /// 上次选的语言 → 系统语言 → 第一条
    private func preferredCaption() -> Caption? {
        func same(_ c: Caption, _ lang: String?) -> Bool {
            guard let lang, let l = c.language else { return false }
            return l.lowercased().prefix(2) == lang.lowercased().prefix(2)
        }
        let saved = UserDefaults.standard.string(forKey: Self.captionLanguageKey)
        let system = Locale.preferredLanguages.first
        return captions.first { same($0, saved) } ?? captions.first { same($0, system) } ?? captions.first
    }

    /// 这一路流的字幕：读出来，按偏好开 / 关；系统播放器自己的字幕菜单换了也跟上
    private func loadCaptions(_ item: AVPlayerItem, _ i: Int, _ mine: Int) {
        Task { @MainActor [weak self] in
            let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            guard let self, mine == self.token, self.index == i, self.player.currentItem === item else { return }
            self.captionGroup = group
            var list: [Caption] = []
            var map: [String: AVMediaSelectionOption] = [:]
            for (n, opt) in (group?.options ?? []).enumerated() where !opt.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
                let id = "\(n)"
                map[id] = opt
                list.append(Caption(id: id, name: Self.captionName(opt), language: opt.extendedLanguageTag ?? opt.locale?.identifier))
            }
            self.captions = list
            self.captionOptions = map
            self.captionsLoaded = true
            if let o = self.selectionObs { NotificationCenter.default.removeObserver(o) }
            self.selectionObs = NotificationCenter.default.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification,
                                                                      object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.syncCaption(item, byUser: true) }
            }
            // 没有能选的（只有「强制字幕」或者根本没有）：不动，留给播放器
            guard let group, !list.isEmpty else { return }
            switch UserDefaults.standard.string(forKey: Self.captionsKey) {
            case "on":
                if let c = self.preferredCaption(), let opt = map[c.id] {
                    item.select(opt, in: group)
                    self.captionID = c.id
                }
            case "off":
                item.select(nil, in: group)
                self.captionID = nil
            default:
                // 没选过：播放器按系统设置自动选
                self.syncCaption(item, byUser: false)
            }
        }
    }

    /// 播放器里的字幕变了：跟上；放起来以后变的（多半是用户在系统播放器的字幕菜单里换的）也记住
    private func syncCaption(_ item: AVPlayerItem, byUser: Bool) {
        guard item === player.currentItem, let group = captionGroup else { return }
        let selected = item.currentMediaSelection.selectedMediaOption(in: group)
        let id = selected.flatMap { s in captionOptions.first { $0.value == s }?.key }
        guard id != captionID else { return }
        captionID = id
        if byUser, state == .playing, selected == nil || id != nil {
            rememberCaption(selected)
        }
    }

    private func clearCaptions() {
        captions = []
        captionID = nil
        captionsLoaded = false
        captionGroup = nil
        captionOptions = [:]
        if let o = selectionObs { NotificationCenter.default.removeObserver(o) }
        selectionObs = nil
    }

    /// 菜单里的名字：语言 +（隐藏式字幕 / 听障），按界面语言
    private static func captionName(_ opt: AVMediaSelectionOption) -> String {
        let lang = (opt.extendedLanguageTag ?? opt.locale?.identifier).flatMap { L10n.locale.localizedString(forIdentifier: $0) }
        if opt.mediaType == .closedCaption { return lang.map { L("\($0)（隐藏式字幕）") } ?? L("隐藏式字幕") }
        let name = opt.displayName(with: L10n.locale)
        if opt.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) { return L("\(name)（听障）") }
        return name
    }

    /// 界面上显示的名字：用的时候再算，换了界面语言跟着变（Caption.name 是读到字幕那一刻的语言）
    func displayName(_ c: Caption) -> String {
        captionOptions[c.id].map { Self.captionName($0) } ?? c.name
    }

    @ObservationIgnored private var urls: [URL] = []
    @ObservationIgnored private var index = 0
    @ObservationIgnored private var statusObs: NSKeyValueObservation?
    @ObservationIgnored private var controlObs: NSKeyValueObservation?
    @ObservationIgnored private var failObs: NSObjectProtocol?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var token = 0

    init() {
        // 影片播放器盖上来了：这边先停（以前开着小窗看直播时点开一部片，两边一起响）
        NotificationCenter.default.addObserver(forName: .cuvenPlayerPresented, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hush() }
        }
    }

    // MARK: 让出声音

    /// 别处要出声了（影片开播、一起看的等候室、维护那一屏）、退出登录了：先停下来不再出声，画面留着；
    /// 正在载入的也不会过一会儿又自己放出来。人再点播放接着放。没在放时什么都不做，可以重复叫
    func hush() {
        guard state == .loading || state == .playing else { return }
        watchdog?.cancel()
        player.pause()
        state = .paused
    }

    /// 自己要出声了：影片的画中画、短剧先停。要在自己开始放之前叫：停影片时会反过来把直播、短剧也停一下（hush）
    private func takeOver() {
        if PlayerCoordinator.shared.isOpen { PlayerCoordinator.shared.pauseForMaintenance() }
        ShortPlayback.shared.hush()
    }

    /// 被叫停以后人又点了这个台：接着放（系统播放器、小窗上的播放键走 controlChanged）
    func resume() {
        guard state == .paused, let c = current else { return }
        // 停着的时候这条流断了：重新要地址
        if player.currentItem?.status == .failed { return play(c) }
        takeOver()
        state = .loading
        // 停下时地址还没要来：接着等，来了就放
        guard player.currentItem != nil else { return }
        PlaybackAudio.open("live")
        player.play()
        watch(index, token)
    }

    // MARK: 看台页在不在屏上

    /// 在屏上的看台页，每页一个编号：换页时新的一页可能比旧的先报到，只记「在 / 不在」会把新的当成没了
    @ObservationIgnored private var pages: Set<UUID> = []
    /// 最近那一页是从哪一串里点进来的、怎么把看台页推回来（小窗点「还原」时看台页可能已经关了）
    @ObservationIgnored private var lastPage: (context: [String], open: (LiveWatchTarget) -> Void)?

    func pageShown(_ page: UUID, context: [String], open: @escaping (LiveWatchTarget) -> Void) {
        pages.insert(page)
        lastPage = (context, open)
    }

    /// 看台页走了：画中画开着就让它接着放
    func pageHidden(_ page: UUID) {
        pages.remove(page)
        stopIfUnseen()
    }

    func isShown(_ page: UUID) -> Bool { pages.contains(page) }

    fileprivate var pageVisible: Bool { !pages.isEmpty }

    /// 没有看台页、也没有小窗了：停播（不然只剩声音，屏幕上没有地方能停）
    fileprivate func stopIfUnseen() {
        if pages.isEmpty, !inPiP { stop() }
    }

    /// 把正在放的这个台的看台页推回来
    fileprivate func reopenPage() {
        guard let ch = current, let p = lastPage else { return }
        p.open(LiveWatchTarget(id: ch.id, context: p.context))
    }

    // MARK: 放

    /// quiet：先停着，人点了播放再放（看台页自己又出来了、影片还开着小窗：不抢它的声音）
    func play(_ ch: LiveChannel, quiet: Bool = false) {
        if !quiet { takeOver() }
        // 遥测：打开直播频道
        Telemetry.shared.event("open_live", ch.id)
        token += 1
        let mine = token
        current = ch
        state = quiet ? .paused : .loading
        streamNumber = 0
        streamCount = 0
        stopItem()
        LiveStore.shared.noteWatched(ch.id)
        Task {
            let r = await LiveStore.shared.playURLs(ch.id)
            guard mine == token else { return }
            switch r {
            case .success(let list):
                urls = list
                streamCount = list.count
                start(0, mine)
            case .failure(let f):
                state = .failed(f.isNetwork ? "无法连接网络。请检查网络连接后重试。" : "这个频道暂时无法播放。请稍后再试，或尝试其他频道。")
            }
        }
    }

    func retry() {
        if let c = current { play(c) }
    }

    func stop() {
        token += 1
        stopItem()
        current = nil
        state = .idle
    }

    private func stopItem() {
        clearObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func clearObservers() {
        watchdog?.cancel()
        statusObs = nil
        controlObs = nil
        if let o = failObs { NotificationCenter.default.removeObserver(o) }
        failObs = nil
        clearCaptions()
    }

    /// 这条流放不了：还是这一条的话换下一条
    private func fail(_ i: Int, _ mine: Int) {
        guard mine == token, index == i else { return }
        start(i + 1, mine)
    }

    private func controlChanged(_ i: Int, _ mine: Int) {
        guard mine == token, index == i else { return }
        switch player.timeControlStatus {
        case .playing:
            // 被叫停以后人点了播放（系统播放器、小窗上的键）：这时才又轮到这边出声
            if state == .paused { takeOver() }
            state = .playing
            watchdog?.cancel()
        case .waitingToPlayAtSpecifiedRate where state == .paused:
            // 点了播放、还要等数据：照载入算，等太久照样换下一条
            takeOver()
            state = .loading
            watch(i, mine)
        default:
            break
        }
    }

    /// 12 秒还没放起来就换下一条
    private func watch(_ i: Int, _ mine: Int) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, self.state == .loading else { return }
            self.fail(i, mine)
        }
    }

    private func start(_ i: Int, _ mine: Int) {
        guard mine == token else { return }
        guard i < urls.count else {
            // 遥测：这个频道的几条流都放不了（写的是频道编号，和 open_live 一样）。名字单独一个，不混进影片的报错里：
            // 频道自己停播是常有的事，不等于 App 放不出片。手机自己没网的不算
            if let c = current, NetworkAuto.shared.currentPath?.online != false { Telemetry.shared.event("live_fail", c.id) }
            state = .failed("这个频道暂时无法播放。请稍后再试，或尝试其他频道。")
            return
        }
        index = i
        streamNumber = i + 1
        clearObservers()
        let item = AVPlayerItem(url: urls[i])
        item.preferredForwardBufferDuration = 6
        if let c = current {
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = c.name as NSString
            title.extendedLanguageTag = "und"
            item.externalMetadata = [title]
        }
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard it.status == .failed else { return }
            Task { @MainActor [weak self] in self?.fail(i, mine) }
        }
        controlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.controlChanged(i, mine) }
        }
        failObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.fail(i, mine) }
        }
        // 要地址的时候被叫停了：先挂上，不放，也不算超时；人点了播放再放
        let hold = state == .paused
        if !hold { state = .loading }
        player.replaceCurrentItem(with: item)
        PlaybackAudio.open("live")
        if !hold { player.play() }
        loadCaptions(item, i, mine)
        if !hold { watch(i, mine) }
    }
}

/// 直播的画中画。系统播放器的 delegate 是弱引用：以前挂的是看台页自己的那个，页面一关它跟着没了，小窗关没关再也没人说，
/// inPiP 一直是 true——从此看完哪个台按返回都不停播，屏幕上又没有地方能停，要重启 App。现在由 LivePlayback 这个单例拿着
@MainActor
final class LivePiP: NSObject, AVPlayerViewControllerDelegate {
    /// 开着小窗的那个系统播放器：看台页关了也留着它，小窗才有着落
    private var held: AVPlayerViewController?
    /// 点了「还原」，正在把看台页请回来：这期间小窗没了不算没人看
    private(set) var restoring = false

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        held = playerViewController
        LivePlayback.shared.inPiP = true
    }

    func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: any Error) {
        closed(playerViewController)
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        closed(playerViewController)
    }

    private func closed(_ vc: AVPlayerViewController) {
        // 开着小窗又在另一个看台页里开了一个：旧的那个收起来不算
        guard held === vc else { return }
        held = nil
        LivePlayback.shared.inPiP = false
        if !restoring { LivePlayback.shared.stopIfUnseen() }
    }

    /// 小窗点了「还原」：看台页在屏上就直接收；不在的先请回来，等它出来了再收（以前什么都不发生，小窗没了、声音还在）
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        let live = LivePlayback.shared
        guard !live.pageVisible else {
            completionHandler(true)
            return
        }
        restoring = true
        Task { @MainActor in
            // 看台页只在主页那一栈里。人在别的标签时它可能还在那儿：切回去就出来了；一会儿没出来，是已经关了，再推一页
            AppNav.shared.go(.home)
            await self.pageAppears(within: 4)
            if !live.pageVisible {
                live.reopenPage()
                await self.pageAppears(within: 20)
            }
            self.restoring = false
            completionHandler(true)
            // 小窗已经没了、页面却没出来：照关掉收拾
            live.stopIfUnseen()
        }
    }

    /// 等看台页出来，最多等几个 50 毫秒
    private func pageAppears(within n: Int) async {
        for _ in 0..<n where !LivePlayback.shared.pageVisible { try? await Task.sleep(for: .milliseconds(50)) }
    }
}

extension PlayerCoordinator {
    /// 影片还开着吗（缩成小窗也算）。它正在收起来时，底下那一页就已经又出来了：先等它收完（最多一秒）。
    /// 看台页、看短剧的那一页自己又出来时问一下：不然影片刚缩成小窗，就被底下那一页又放起来、把它停掉
    func stillOpen() async -> Bool {
        for _ in 0..<20 where isOpen { try? await Task.sleep(for: .milliseconds(50)) }
        return isOpen
    }
}
