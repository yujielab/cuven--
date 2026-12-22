import AVFoundation
import Foundation
import NaturalLanguage
import Observation
import QuartzCore
import Translation
import UIKit

// 短剧（用户要求 2026-12-15：「加入短剧支持 兼容 APIShort api」，用户说明有授权）。
// 平台表、片单、搜索、分集、每集的地址都从账户服务来（security.cuven.us /v1/shorts…；APIShort 的密钥只在后端，
// 只给控制台「直播 › 谁能看」里的账户）。一集给一串地址按顺序试：直连 → 转播（live.cuven.us）→ 次一档的直连。
// 收藏、看到第几集第几秒存本机，也同步到云端（集合 shorts，SavedSync.swift）。界面见 UI/ShortsViews.swift。

struct ShortPlatform: Codable, Identifiable, Hashable, Sendable {
    struct Lang: Codable, Hashable, Sendable {
        let id: String
        let name: String
    }

    struct Feed: Codable, Hashable, Sendable {
        let key: String
        let name: String
        let paged: Bool
    }

    let id: String
    let name: String
    let langs: [Lang]
    let feeds: [Feed]
    let note: String?
    /// 平台页有没有分类、横幅（用户要求 2026-12-16「确保所有平台的api接口都用上」；以前存下的平台表里没有，是 nil）
    let cats: Bool?
    let banner: Bool?

    var chinese: Bool { langs.contains { $0.id == "zh" || $0.id == "zht" } }
}

/// 平台页的一个分类；search：这家没有按分类取片单的接口，点了在这一家里按名字搜
struct ShortCategory: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let search: Bool?
}

/// 搜索页的热搜词（GoodShort 给的那几部热门剧）：带编号的点了直接看
struct ShortHotWord: Decodable, Hashable, Sendable {
    let text: String
    let platform: String
    let id: String?
}

/// 聚合搜索的结果（用户要求 2026-12-16「增强搜索为聚合统一搜索」）：搜到的按平台一组；没搜到的、出错的、
/// 为了省额度没搜的（App 上可以点「继续搜」）分开列；quota 是上游今天还剩几次（不知道就没有）
struct ShortSearchAll: Decodable, Sendable {
    struct Group: Decodable, Sendable {
        let platform: String
        let name: String
        let items: [ShortDrama]
    }

    struct Failure: Decodable, Sendable {
        let platform: String
        let message: String
    }

    struct Quota: Decodable, Sendable {
        let remaining: Double
        let limit: Double
    }

    var q: String
    var results: [Group]
    var empty: [String]
    var failed: [Failure]
    var skipped: [String]
    var quota: Quota?
}

/// 首页的两类（用户要求 2026-12-16「仅保留热门和发现，重新调整短剧分类逻辑，聚合资源」）：各家的片单在后端归进这两类，
/// 一次取齐所有开着的平台（GET /v1/shorts/home）
enum ShortHomeCat: String, CaseIterable, Identifiable, Sendable {
    case hot, discover

    var id: String { rawValue }
    var title: String { self == .hot ? L("热门") : L("发现") }
}

/// 首页一类：一家一组（后端排好了先后：有中文的在前）；这次没取到的（出错、为了省额度没取的）分开列
struct ShortHome: Decodable, Sendable {
    struct Group: Decodable, Sendable {
        let platform: String
        let name: String
        /// 实际给的语言（这家没有简体中文时后端往下退）
        let lang: String?
        let items: [ShortDrama]
    }

    var groups: [Group]
    var failed: [ShortSearchAll.Failure]
    var skipped: [String]
    var quota: ShortSearchAll.Quota?
}

struct ShortDrama: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let cover: String?
    let intro: String?
    let eps: Int?
    let tags: [String]?

    var coverURL: URL? { cover.flatMap { URL(string: $0) } }
}

/// 一部剧的分集表（不带地址；ok = 这一集有地址）
struct ShortEpisodes: Decodable, Sendable {
    struct Ep: Decodable, Hashable, Identifiable, Sendable {
        let n: Int
        let dur: Double?
        let ok: Bool
        var id: Int { n }
    }

    let title: String?
    let cover: String?
    let intro: String?
    let total: Int
    let episodes: [Ep]
}

/// 一集：按顺序试的地址、字幕、上一集 / 下一集
struct ShortPlayInfo: Decodable, Sendable {
    struct Sub: Decodable, Sendable {
        let lang: String
        let url: String
    }

    let n: Int
    let urls: [String]
    let quality: Int?
    let subs: [Sub]
    let prev: Int?
    let next: Int?
    let total: Int
}

/// 收藏、看过的：哪一部、看到第几集第几秒
struct ShortRef: Codable, Identifiable, Hashable, Sendable {
    let platform: String
    let drama: String
    var title: String
    var cover: String?
    var total: Int?
    var episode: Int = 1
    var position: Double = 0
    /// 最后看的时间（毫秒）
    var at: Double = 0

    var id: String { "\(platform):\(drama)" }
    var asDrama: ShortDrama { ShortDrama(id: drama, title: title, cover: cover, intro: nil, eps: total, tags: nil) }
}

/// 看某一部；episode 为空 = 接着上次看的那一集
struct ShortWatchTarget: Hashable, Sendable {
    let platform: String
    let drama: ShortDrama
    var episode: Int?
}

/// 收藏的、看过的整页
enum ShortSaved: String, Hashable, Sendable {
    case favorites, history

    var title: String { self == .favorites ? L("收藏的短剧") : L("看过的短剧") }
}

@MainActor
@Observable
final class ShortsStore: SavedLists {
    static let shared = ShortsStore()

    enum Access: Equatable { case unknown, allowed, denied }

    private(set) var access: Access = .unknown
    private(set) var platforms: [ShortPlatform] = []
    private(set) var failure: String?
    private(set) var loading = false
    /// 选中的平台（本机记住）；语言只用简体中文（用户要求 2026-12-16「移除语言设置默认为中文简体」），平台没有就由后端往下退
    private(set) var platformID: String
    private(set) var lang: String
    /// 外挂字幕开不开（有字幕的平台才有这个按钮）
    private(set) var subtitlesOn: Bool
    /// 字幕不是选的语言时，在本机翻成选的语言（用户要求 2026-12-16「加入翻译字幕」）
    private(set) var translateSubs: Bool
    /// 这次打开 App 以后翻不了（系统问下载语言包时关掉了、这对语言不支持）：不再一句一句地问（用户反馈「重复弹出」），
    /// 点「翻译」再试；不存
    private(set) var translationBlocked = false
    private(set) var speed: Float
    /// 最近用过的平台（按用的先后，最多 4 家）：选平台那个胶囊里叠着的圆章
    private(set) var recentPlatformIDs: [String]
    private(set) var favorites: [ShortRef] = []
    private(set) var history: [ShortRef] = []

    @ObservationIgnored private var loadedAt: Date?
    /// 收藏、看过的是谁的
    @ObservationIgnored private(set) var owner: String?
    @ObservationIgnored private var prefsAt: Double = 0
    /// 上次和云端对齐时的样子（三方合并的底）；没对过、换了账户是 nil
    @ObservationIgnored private var base: Base?
    /// 正要写上去的那一份
    @ObservationIgnored private var sent: Saved?
    private let sync = SavedSync("shorts")
    @ObservationIgnored private var feedCache: [String: (at: Date, reply: FeedReply)] = [:]
    @ObservationIgnored private var homeCache: [String: (at: Date, home: ShortHome)] = [:]
    @ObservationIgnored private var episodeCache: [String: (at: Date, eps: ShortEpisodes)] = [:]
    @ObservationIgnored private var categoryCache: [String: (at: Date, list: [ShortCategory])] = [:]
    @ObservationIgnored private var bannerCache: [String: (at: Date, list: [ShortDrama])] = [:]
    @ObservationIgnored private var hotCache: (at: Date, words: [ShortHotWord])?

    private static let prefsKey = "cuven_shorts_prefs"
    private static let uiKey = "cuven_shorts_ui"
    private static var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("shorts-platforms.json")
    }

    private struct Prefs: Codable {
        var owner: String?
        var fav: [ShortRef]
        var hist: [ShortRef]
        var at: Double
        /// 上次和云端对齐时的样子（旧版存的没有这一项）
        var base: Base?
        /// 正要写上去、还没收到回话的那一份（App 这时被关掉，下次也认得出云端那份是自己写的）
        var sent: Saved?
    }

    /// 云端那一份的样子（集合 shorts）。旧版 App 也读写它：格式别动，at 要比它手里那份晚它才认
    private struct Saved: Codable {
        var fav: [ShortRef]
        var hist: [ShortRef]
        var at: Double

        init(fav: [ShortRef], hist: [ShortRef], at: Double) {
            self.fav = fav
            self.hist = hist
            self.at = at
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fav = try c.decodeIfPresent([ShortRef].self, forKey: .fav) ?? []
            hist = try c.decodeIfPresent([ShortRef].self, forKey: .hist) ?? []
            at = try c.decodeIfPresent(Double.self, forKey: .at) ?? 0
        }
    }

    /// 对齐时的样子只记编号：收藏了哪几部、看过的每一部那时记的是几点看的（播放时每 10 秒存一次，名字、封面不用再存一遍）
    private struct Base: Codable {
        var fav: [String]
        var hist: [String: Double]

        init(_ s: Saved) {
            fav = s.fav.map(\.id)
            hist = Dictionary(s.hist.map { ($0.id, $0.at) }, uniquingKeysWith: { a, b in max(a, b) })
        }
    }

    private struct UIPrefs: Codable {
        var platform: String
        var lang: String
        var subs: Bool
        var speed: Float
        var recent: [String]?
        var trans: Bool?
    }

    struct FeedReply: Decodable, Sendable {
        let items: [ShortDrama]
        let more: Bool?
        /// 实际用的语言（这家没有要的那种时，后端往下退）
        let lang: String?
    }

    private struct PlatformsReply: Decodable {
        let platforms: [ShortPlatform]
    }

    private struct SearchReply: Decodable {
        let items: [ShortDrama]
    }

    private struct CategoriesReply: Decodable {
        let categories: [ShortCategory]
    }

    private struct HotReply: Decodable {
        let words: [ShortHotWord]
    }

    init() {
        let ui = UserDefaults.standard.data(forKey: Self.uiKey).flatMap { try? JSONDecoder().decode(UIPrefs.self, from: $0) }
        platformID = ui?.platform ?? "shortmax"
        lang = "zh"
        subtitlesOn = ui?.subs ?? true
        translateSubs = ui?.trans ?? true
        speed = ui?.speed ?? 1
        recentPlatformIDs = ui?.recent ?? []
        if let d = UserDefaults.standard.data(forKey: Self.prefsKey), let p = try? JSONDecoder().decode(Prefs.self, from: d) {
            owner = p.owner
            favorites = p.fav
            history = p.hist
            prefsAt = p.at
            base = p.base
            sent = p.sent
        }
        // 上次的平台表先摆出来（同一个账户的），后台再刷新
        if let url = Self.cacheURL, let d = try? Data(contentsOf: url), let r = try? JSONDecoder().decode(PlatformsReply.self, from: d),
           owner != nil, owner == TokenBroker.stored()?.userId, !r.platforms.isEmpty {
            platforms = r.platforms
            access = .allowed
        }
        sync.list = self
    }

    var platform: ShortPlatform? { platforms.first { $0.id == platformID } ?? platforms.first }
    func platformName(_ id: String) -> String { platforms.first { $0.id == id }?.name ?? id }
    func isFavorite(_ platform: String, _ drama: String) -> Bool { favorites.contains { $0.platform == platform && $0.drama == drama } }
    func progress(_ platform: String, _ drama: String) -> ShortRef? { history.first { $0.platform == platform && $0.drama == drama } }

    func setSubtitles(_ on: Bool) {
        subtitlesOn = on
        saveUI()
    }

    func setTranslateSubs(_ on: Bool) {
        translateSubs = on
        translationBlocked = false
        saveUI()
    }

    func blockTranslation() {
        translationBlocked = true
    }

    func setSpeed(_ s: Float) {
        speed = s
        saveUI()
    }

    private func saveUI() {
        let p = UIPrefs(platform: platformID, lang: lang, subs: subtitlesOn, speed: speed, recent: recentPlatformIDs, trans: translateSubs)
        if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: Self.uiKey) }
    }

    // MARK: 平台表

    /// 打开主页、短剧页时：6 小时内取过就不再取
    func refreshIfNeeded() async {
        let uid = TokenBroker.stored()?.userId
        if uid != owner {
            // 换了账户：上一个账户的东西不留
            owner = uid
            access = .unknown
            platforms = []
            favorites = []
            history = []
            prefsAt = 0
            base = nil
            sent = nil
            loadedAt = nil
            feedCache = [:]
            homeCache = [:]
            episodeCache = [:]
            categoryCache = [:]
            bannerCache = [:]
            hotCache = nil
            savePrefs(push: false)
        }
        if let t = loadedAt, Date().timeIntervalSince(t) < 6 * 3600, access != .unknown {
            // 平台表不用再取，收藏和看过的还是对一下（别的设备可能刚看过；上次没写上去的也在这时补）
            sync.refresh()
            return
        }
        await refresh()
    }

    func refresh() async {
        guard !loading, let uid = TokenBroker.stored()?.userId else { return }
        loading = true
        defer { loading = false }
        let reply = await SecurityAPI.authed("GET", "/v1/shorts", timeout: 20)
        // 等回复的时候换了人登录：这份是给上一个人的，不要，替现在这个人重新取（另开一个任务：叫这里的页面可能已经不在了）
        guard uid == TokenBroker.stored()?.userId else {
            Task { await refreshIfNeeded() }
            return
        }
        switch reply {
        case .success(let data):
            guard let r = try? JSONDecoder().decode(PlatformsReply.self, from: data) else {
                failure = L("请稍后再试。")
                return
            }
            platforms = r.platforms
            access = .allowed
            failure = nil
            loadedAt = Date()
            // 第一次：胶囊里先放当前这家和几家有中文的
            if recentPlatformIDs.isEmpty, let cur = platform {
                var seed = [cur.id]
                for p in platforms where seed.count < 4 && p.chinese && !seed.contains(p.id) { seed.append(p.id) }
                recentPlatformIDs = seed
                saveUI()
            }
            if let url = Self.cacheURL { try? data.write(to: url, options: .atomic) }
            await sync.run().value
        case .failure(let f):
            if f.status == 403, f.code == "shorts_not_enabled" {
                access = .denied
                platforms = []
                loadedAt = Date()
                if let url = Self.cacheURL { try? FileManager.default.removeItem(at: url) }
            } else if !f.isNetwork {
                failure = L("请稍后再试。")
            } else if platforms.isEmpty {
                // 没联网、手里也没有存着的：别一直转圈，说清楚怎么办（有存着的就照旧显示存着的）
                failure = L("无法连接网络。请检查网络连接后重试。")
            }
        }
    }

    // MARK: 片单、搜索、分集、一集

    private static let queryAllowed: CharacterSet = {
        var s = CharacterSet.urlQueryAllowed
        s.remove(charactersIn: "&=+?#")
        return s
    }()

    private func q(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: Self.queryAllowed) ?? "" }

    /// 片单的一页（同一页 10 分钟内不再取）
    func feed(_ platform: String, _ feed: String, page: Int) async -> Result<FeedReply, SecurityAPI.Failure> {
        let key = "\(platform)|\(feed)|\(lang)|\(page)"
        if let c = feedCache[key], Date().timeIntervalSince(c.at) < 600 { return .success(c.reply) }
        let r = await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/feed/\(q(feed))?page=\(page)&lang=\(q(lang))", as: FeedReply.self)
        if case .success(let v) = r, !v.items.isEmpty { feedCache[key] = (Date(), v) }
        return r
    }

    /// 下拉刷新：片单不走本机的 10 分钟缓存
    func forgetFeeds() {
        feedCache = [:]
        bannerCache = [:]
    }

    // MARK: 平台页：分类、按分类的片单、横幅；搜索页的热搜词

    /// 一家的分类（30 分钟内不再取）
    func categories(_ platform: String) async -> Result<[ShortCategory], SecurityAPI.Failure> {
        let key = "\(platform)|\(lang)"
        if let c = categoryCache[key], Date().timeIntervalSince(c.at) < 1800 { return .success(c.list) }
        switch await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/categories?lang=\(q(lang))", as: CategoriesReply.self) {
        case .success(let r):
            if !r.categories.isEmpty { categoryCache[key] = (Date(), r.categories) }
            return .success(r.categories)
        case .failure(let f):
            return .failure(f)
        }
    }

    /// 一个分类的一页（和片单一样 10 分钟内不再取）
    func category(_ platform: String, _ cid: String, page: Int) async -> Result<FeedReply, SecurityAPI.Failure> {
        let key = "\(platform)|cat:\(cid)|\(lang)|\(page)"
        if let c = feedCache[key], Date().timeIntervalSince(c.at) < 600 { return .success(c.reply) }
        let r = await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/category/\(q(cid))?page=\(page)&lang=\(q(lang))", as: FeedReply.self)
        if case .success(let v) = r, !v.items.isEmpty { feedCache[key] = (Date(), v) }
        return r
    }

    /// 一家的横幅（30 分钟内不再取；取不到就是没有）
    func banner(_ platform: String) async -> [ShortDrama] {
        let key = "\(platform)|\(lang)"
        if let c = bannerCache[key], Date().timeIntervalSince(c.at) < 1800 { return c.list }
        guard case .success(let r) = await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/banner?lang=\(q(lang))", as: SearchReply.self) else { return [] }
        bannerCache[key] = (Date(), r.items)
        return r.items
    }

    /// 搜索页的热搜词（30 分钟内不再取；取不到就是没有）
    func hotWords() async -> [ShortHotWord] {
        if let c = hotCache, Date().timeIntervalSince(c.at) < 1800 { return c.words }
        guard case .success(let r) = await SecurityAPI.authedJSON("GET", "/v1/shorts/hot?lang=\(q(lang))", as: HotReply.self) else { return [] }
        hotCache = (Date(), r.words)
        return r.words
    }

    /// 首页一类 10 分钟内取过的（换页签时直接换上，不闪骨架屏）
    func cachedHome(_ cat: ShortHomeCat) -> ShortHome? {
        guard let c = homeCache["\(cat.rawValue)|\(lang)"], Date().timeIntervalSince(c.at) < 600 else { return nil }
        return c.home
    }

    /// 首页一类（同一类 10 分钟内不再取；下拉刷新 force：不走本机缓存，后端 30 分钟内取过的照旧给）
    func home(_ cat: ShortHomeCat, force: Bool = false) async -> Result<ShortHome, SecurityAPI.Failure> {
        let key = "\(cat.rawValue)|\(lang)"
        if !force, let c = homeCache[key], Date().timeIntervalSince(c.at) < 600 { return .success(c.home) }
        let r = await SecurityAPI.authedJSON("GET", "/v1/shorts/home?cat=\(cat.rawValue)&lang=\(q(lang))\(force ? "&force=1" : "")", as: ShortHome.self)
        if case .success(let v) = r, !v.groups.isEmpty { homeCache[key] = (Date(), v) }
        return r
    }

    func search(_ platform: String, _ text: String) async -> Result<[ShortDrama], SecurityAPI.Failure> {
        switch await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/search?q=\(q(text))&lang=\(q(lang))", as: SearchReply.self) {
        case .success(let r): return .success(r.items)
        case .failure(let f): return .failure(f)
        }
    }

    /// 聚合搜索：一次搜所有开着的平台（后端按当天剩下的额度省着搜，见 ShortSearchAll）。
    /// prefer：常用的几家（额度不够时先搜它们）；only：只搜这几家（「继续搜」「重试」）；force：自己点的「继续搜」
    func searchAll(_ text: String, prefer: [String], only: [String]? = nil, force: Bool = false) async -> Result<ShortSearchAll, SecurityAPI.Failure> {
        var path = "/v1/shorts/search?q=\(q(text))&lang=\(q(lang))&prefer=\(q(prefer.joined(separator: ",")))"
        if let only { path += "&only=\(q(only.joined(separator: ",")))" }
        if force { path += "&force=1" }
        return await SecurityAPI.authedJSON("GET", path, as: ShortSearchAll.self)
    }

    func episodes(_ platform: String, _ drama: String) async -> Result<ShortEpisodes, SecurityAPI.Failure> {
        let key = "\(platform)|\(drama)|\(lang)"
        if let c = episodeCache[key], Date().timeIntervalSince(c.at) < 900 { return .success(c.eps) }
        let r = await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/drama/\(q(drama))?lang=\(q(lang))", as: ShortEpisodes.self)
        if case .success(let v) = r { episodeCache[key] = (Date(), v) }
        return r
    }

    func play(_ platform: String, _ drama: String, _ n: Int) async -> Result<ShortPlayInfo, SecurityAPI.Failure> {
        await SecurityAPI.authedJSON("GET", "/v1/shorts/\(q(platform))/play/\(q(drama))/\(n)?lang=\(q(lang))", as: ShortPlayInfo.self)
    }

    // MARK: 收藏、看到哪儿

    func toggleFavorite(_ platform: String, _ d: ShortDrama) {
        if let i = favorites.firstIndex(where: { $0.platform == platform && $0.drama == d.id }) {
            favorites.remove(at: i)
        } else {
            favorites.insert(ShortRef(platform: platform, drama: d.id, title: d.title, cover: d.cover, total: d.eps, at: Date().timeIntervalSince1970 * 1000), at: 0)
        }
        savePrefs(push: true)
    }

    /// 看到第几集第几秒：放的时候隔一会儿记一次（只存本机），换集、离开时再同步到云端
    func noteProgress(_ platform: String, _ d: ShortDrama, episode: Int, position: Double, total: Int?, push: Bool) {
        var ref = history.first { $0.platform == platform && $0.drama == d.id }
            ?? ShortRef(platform: platform, drama: d.id, title: d.title, cover: d.cover, total: d.eps)
        ref.title = d.title
        if let c = d.cover { ref.cover = c }
        if let total, total > 0 { ref.total = total }
        ref.episode = episode
        ref.position = position
        ref.at = Date().timeIntervalSince1970 * 1000
        history.removeAll { $0.platform == platform && $0.drama == d.id }
        history.insert(ref, at: 0)
        if history.count > 60 { history.removeLast(history.count - 60) }
        savePrefs(push: push)
    }

    func removeHistory(_ ref: ShortRef) {
        history.removeAll { $0.id == ref.id }
        savePrefs(push: true)
    }

    /// 存本机，连同上次对齐时的样子（重启以后还认得出别处拿掉过什么）。push：过一会儿和云端对一次（SavedSync）
    private func savePrefs(push: Bool) {
        if push { prefsAt = Date().timeIntervalSince1970 * 1000 }
        let p = Prefs(owner: owner, fav: favorites, hist: history, at: prefsAt, base: base, sent: sent)
        if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: Self.prefsKey) }
        if push { sync.touch() }
    }

    var syncs: Bool { access == .allowed }

    func merge(cloud data: Data?) throws -> Data? {
        let cloud = try data.map { try JSONDecoder().decode(Saved.self, from: $0) }
        // 上次其实写上了、只是没收到回话：云端这份就是那时写的，拿它当底（不然这台后来取消的，会被当成别处新加的又放回来）
        if let cloud, let sent, sent.at == cloud.at { base = Base(sent) }
        // 云端还没有（第一次写、被清掉了）：不当成别处全取消了，本机的都留着
        let old = cloud == nil ? nil : base
        let there = cloud ?? Saved(fav: [], hist: [], at: 0)
        let ids = SavedMerge.ids(favorites.map(\.id), base: old?.fav, cloud: there.fav.map(\.id), newer: prefsAt >= there.at)
        // 同一部两边都有：取收藏得晚的那条，一样就用云端的（两台都各用各的，会你改一遍我改一遍）
        let refs = Dictionary((favorites + there.fav).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.at > b.at ? a : b })
        let fav = ids.compactMap { refs[$0] }
        let hist = Self.mergeHistory(history, base: old?.hist ?? [:], cloud: there.hist)
        if fav != favorites { favorites = fav }
        if hist != history { history = hist }
        base = cloud.map { Base($0) }
        if fav == there.fav, hist == there.hist {
            prefsAt = there.at
            sent = nil
        } else {
            // 比云端那份晚，旧版 App 才认（几台设备的钟差一点也不怕）
            prefsAt = max(Date().timeIntervalSince1970 * 1000, there.at + 1)
            sent = Saved(fav: fav, hist: hist, at: prefsAt)
        }
        savePrefs(push: false)
        return try sent.map { try JSONEncoder().encode($0) }
    }

    func mergeSaved() {
        base = sent.map { Base($0) }
        sent = nil
        savePrefs(push: false)
    }

    /// 看过的两边合成一份：同一部取看得晚的那条，最多 60 部。只有一边有的：上次对齐时两边都有，就是另一边移除了，
    /// 那之后没再看过就跟着移除；对齐以后才看的留着
    private static func mergeHistory(_ mine: [ShortRef], base: [String: Double], cloud: [ShortRef]) -> [ShortRef] {
        let a = Dictionary(mine.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let b = Dictionary(cloud.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        var all: [ShortRef] = []
        for id in Set(a.keys).union(b.keys) {
            if let x = a[id], let y = b[id] {
                all.append(x.at > y.at ? x : y)
            } else if let r = a[id] ?? b[id] {
                // 时间是小数，来回一趟可能差一丁点：差 1 毫秒以内算没再看过
                if let t = base[id], r.at <= t + 1 { continue }
                all.append(r)
            }
        }
        all.sort { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }
        return Array(all.prefix(60))
    }
}

// MARK: - 字幕（SRT / WebVTT）

/// 翻译字幕用的语言：App 里选的（zh / zht / en / ja / ko / id / th）、字幕文件标的（各家写法不一：zh-CN、zh_TW、chs、in…）
enum ShortTranslate {
    static func target(_ lang: String) -> Locale.Language? {
        switch lang {
        case "zh": return Locale.Language(identifier: "zh-Hans")
        case "zht": return Locale.Language(identifier: "zh-Hant")
        case "en", "ja", "ko", "id", "th": return Locale.Language(identifier: lang)
        default: return nil
        }
    }

    /// 认不出来是 nil（交给系统自己认）
    static func source(_ raw: String?) -> Locale.Language? {
        guard let r = raw?.lowercased().replacingOccurrences(of: "_", with: "-"), !r.isEmpty else { return nil }
        if r.hasPrefix("zh") || r == "chs" || r == "cht" || r == "cn" {
            let traditional = r == "cht" || r == "zht" || r.contains("hant") || r.contains("tw") || r.contains("hk") || r.contains("mo")
            return Locale.Language(identifier: traditional ? "zh-Hant" : "zh-Hans")
        }
        let base = String(r.prefix { $0.isLetter })
        switch base {
        case "in": return Locale.Language(identifier: "id")
        case "jp": return Locale.Language(identifier: "ja")
        case "kr": return Locale.Language(identifier: "ko")
        case "en", "ja", "ko", "id", "th", "es", "pt", "fr", "de", "it", "ru", "ar", "vi", "tr", "pl", "nl", "hi", "uk": return Locale.Language(identifier: base)
        default: return nil
        }
    }

    /// 认不出来就当英语（用户要求 2026-12-16「自动默认为英语翻译」：别让系统弹「无法自动检测语言」）
    static let english = Locale.Language(identifier: "en")

    /// 一段字是什么语言（本机认）：最可能的那种有八成把握、而且能翻，才算；不然 nil
    static func detect(_ text: String) -> Locale.Language? {
        let r = NLLanguageRecognizer()
        r.processString(text)
        guard let best = r.languageHypotheses(withMaximum: 2).max(by: { $0.value < $1.value }), best.value >= 0.8 else { return nil }
        switch best.key {
        case .simplifiedChinese: return Locale.Language(identifier: "zh-Hans")
        case .traditionalChinese: return Locale.Language(identifier: "zh-Hant")
        case .english, .japanese, .korean, .indonesian, .thai, .spanish, .portuguese, .french, .german, .italian,
             .russian, .arabic, .vietnamese, .turkish, .polish, .dutch, .hindi, .ukrainian:
            return Locale.Language(identifier: best.key.rawValue)
        default:
            return nil
        }
    }

    /// 同一种语言（中文还要看简繁）就不用翻
    static func same(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        guard let x = a.languageCode, x == b.languageCode else { return false }
        return x.identifier != "zh" || a.script == b.script
    }
}

struct ShortCue: Sendable {
    let start: Double
    let end: Double
    let text: String
}

enum ShortSubtitles {
    static func parse(_ raw: String) -> [ShortCue] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var out: [ShortCue] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[ti].components(separatedBy: "-->")
            guard parts.count == 2, let a = time(parts[0]), let b = time(parts[1]), b > a else { continue }
            let body = lines[(ti + 1)...].joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { out.append(ShortCue(start: a, end: b, text: body)) }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// 「00:01:02,345」「01:02.345」「00:01:02.345 align:start」→ 秒
    static func time(_ s: String) -> Double? {
        let token = s.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let comps = token.replacingOccurrences(of: ",", with: ".").split(separator: ":").map(String.init)
        guard (2...3).contains(comps.count) else { return nil }
        var total = 0.0
        for c in comps {
            guard let v = Double(c) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    static func load(_ url: URL) async -> [ShortCue] {
        guard url.scheme == "https", let (data, res) = try? await URLSession.shared.data(from: url),
              (res as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else { return [] }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(decoding: data, as: UTF8.self)
        return parse(text)
    }
}

// MARK: - 放

/// 短剧的播放器：一集的几条地址按顺序试（出错、10 秒还没放起来就换下一条），记看到哪儿，放完告诉界面翻下一集
@MainActor
@Observable
final class ShortPlayback {
    static let shared = ShortPlayback()

    enum State: Equatable { case idle, loading, playing, paused, ended, failed(String) }

    let player: AVPlayer = {
        let p = AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = true
        p.allowsExternalPlayback = true
        return p
    }()

    private(set) var state: State = .idle
    private(set) var platform: String?
    private(set) var drama: ShortDrama?
    private(set) var episode = 0
    private(set) var info: ShortPlayInfo?
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    /// 现在这一句字幕（没有或关着就是 nil）
    private(set) var cue: String?
    private(set) var hasSubtitles = false
    /// 这一集字幕文件标的语言（各家写法不一）、换了一份字幕就加一（翻译跟着重来）
    private(set) var subsLang: String?
    private(set) var subtitleVersion = 0
    /// 字幕文件里的字是什么语言（按字认的；文件标的认不出来时用）
    private(set) var cueLanguage: Locale.Language?
    /// 本机翻好的字幕（原文 → 译文；这一集的）、正在翻
    private(set) var translated: [String: String] = [:]
    private(set) var translating = false
    /// 画面宽高比（竖屏短剧多是 9:16；界面用它决定铺满还是留黑边）
    private(set) var videoAspect: CGFloat = 9.0 / 16.0
    /// 这一集加载到哪一步了（给加载动画的进度环）：要地址 0.08 → 拿到地址 0.35 → 播放器就绪 0.6 → 缓冲够 3 秒 0.96 → 放起来 1。
    /// 一集之内只增不减（换地址重试也不往回退）
    private(set) var loadProgress: Double = 0

    /// 一集放完：界面翻到下一集（参数是放完的那一集）
    @ObservationIgnored var onEnded: ((Int) -> Void)?

    @ObservationIgnored private var urls: [URL] = []
    @ObservationIgnored private var index = 0
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var cues: [ShortCue] = []
    /// 从正在放的画面取帧（认烧在画面里的字幕用，见 ShortScreenSubs）。只在点了「翻译」、认画面开着时才挂（默认不取帧）
    @ObservationIgnored private var frames: AVPlayerItemVideoOutput?
    @ObservationIgnored private var wantsFrames = false
    @ObservationIgnored private var resumeAt: Double = 0
    @ObservationIgnored private var statusObs: NSKeyValueObservation?
    @ObservationIgnored private var controlObs: NSKeyValueObservation?
    @ObservationIgnored private var rangesObs: NSKeyValueObservation?
    @ObservationIgnored private var failObs: NSObjectProtocol?
    @ObservationIgnored private var endObs: NSObjectProtocol?
    @ObservationIgnored private var timeObs: Any?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var lastSaved = Date.distantPast
    /// 该停着：人按的暂停，或者被别处叫停的（hush）。这时换上新的地址也不放
    @ObservationIgnored private var userPaused = false
    /// App 不在前台（切出去、锁屏、来电盖着）
    @ObservationIgnored private var away = false
    /// 离开前台时正在放（或者正在载入）：系统会把它停下，回来自己接着放。
    /// 摘耳机、闹钟这些人还在前台时停的不算：不自己把声音放出来，点一下再放
    @ObservationIgnored private var resumesOnReturn = false
    /// 这一集是谁开的（账户编号）：中途换了人登录，看到哪儿不记到新的人头上
    @ObservationIgnored private var viewer: String?
    /// 这条地址放起来以后查过有没有画面了
    @ObservationIgnored private var videoChecked = false
    /// 有一条地址是「只有声音、没有画面」（视频编码 iPhone 解不了）
    @ObservationIgnored private var sawNoPicture = false
    @ObservationIgnored private var prefetched: [String: (at: Date, info: ShortPlayInfo)] = [:]

    private let store = ShortsStore.shared

    init() {
        timeObs = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] t in
            let s = t.seconds
            Task { @MainActor [weak self] in self?.tick(s) }
        }
        let nc = NotificationCenter.default
        // 影片播放器盖上来了：这边先停（以前两边一起响）
        nc.addObserver(forName: .cuvenPlayerPresented, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hush() }
        }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.left() }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.returned() }
        }
    }

    // MARK: 让出声音、切出去再回来

    /// 别处要出声了（影片开播、一起看的等候室、维护那一屏）、退出登录了：先停下来不再出声，画面留着；
    /// 正在载入的也不会过一会儿又自己放出来。人再点播放接着放。没在放时什么都不做，可以重复叫
    func hush() {
        guard state != .idle else { return }
        // 系统已经停下它、等着回到前台自己接着放的，也别再放了
        userPaused = true
        resumesOnReturn = false
        guard state == .loading || state == .playing else { return }
        watchdog?.cancel()
        player.pause()
        state = .paused
        saveProgress(push: false)
    }

    /// 自己要出声了：影片的画中画、直播的小窗先停。要在自己开始放之前叫：停影片时会反过来把直播、短剧也停一下（hush）
    private func takeOver() {
        if PlayerCoordinator.shared.isOpen { PlayerCoordinator.shared.pauseForMaintenance() }
        LivePlayback.shared.hush()
    }

    /// 停着的接着放（人点了播放；切出去再回来）
    private func resume() {
        takeOver()
        userPaused = false
        resumesOnReturn = false
        guard let item = player.currentItem else {
            // 停下时地址还没要来：接着等，来了就放
            state = .loading
            return
        }
        // 停着的时候这条流断了（在后台久了）：重新要地址，从停下的地方接着放
        if item.status == .failed { return retry() }
        PlaybackAudio.open("short")
        player.playImmediately(atRate: store.speed)
        if item.status == .readyToPlay, loadProgress >= 1 {
            state = .playing
        } else {
            // 还没放起来过（载入时被停下的）：照载入算，放起来了 controlChanged 接着办，等太久照样换下一条
            state = .loading
            watch(index, token)
        }
    }

    private func left() {
        away = true
        resumesOnReturn = !userPaused && (state == .loading || state == .playing)
    }

    /// 回到前台：离开时在放、被系统停下的接着放（人按的暂停、被别处叫停的、摘耳机停的都不动）
    private func returned() {
        away = false
        guard resumesOnReturn else { return }
        resumesOnReturn = false
        switch state {
        case .playing where player.timeControlStatus != .paused:
            break
        case .playing, .paused, .loading:
            resume()
        case .failed:
            // 在后台断的网、没等到地址：回来再试一次
            retry()
        default:
            break
        }
    }

    /// 开一集（resume：从第几秒接着放；quiet：先停着，人点了再放——这一页自己又出来了、影片还开着小窗，不抢它的声音）
    func open(platform: String, drama: ShortDrama, episode n: Int, resume: Double = 0, quiet: Bool = false) {
        if self.platform == platform, self.drama?.id == drama.id, episode == n, state != .idle, !isFailed { return }
        // 遥测：打开短剧
        Telemetry.shared.event("open_shorts", "\(platform)/\(drama.id)")
        saveProgress(push: true)
        if !quiet { takeOver() }
        viewer = store.owner
        token += 1
        let mine = token
        self.platform = platform
        self.drama = drama
        episode = n
        info = nil
        position = 0
        duration = 0
        cue = nil
        cues = []
        hasSubtitles = false
        subsLang = nil
        cueLanguage = nil
        translated = [:]
        translating = false
        userPaused = quiet
        resumesOnReturn = false
        sawNoPicture = false
        resumeAt = resume
        loadProgress = 0.08
        state = quiet ? .paused : .loading
        stopItem()
        Task {
            let key = "\(platform)|\(drama.id)|\(n)"
            let r: Result<ShortPlayInfo, SecurityAPI.Failure>
            if let p = prefetched[key], Date().timeIntervalSince(p.at) < 600 {
                r = .success(p.info)
            } else {
                r = await store.play(platform, drama.id, n)
            }
            guard mine == token else { return }
            switch r {
            case .success(let i):
                info = i
                urls = i.urls.compactMap { URL(string: $0) }
                loadProgress = max(loadProgress, 0.35)
                start(0, mine)
                if let s = i.subs.first, let u = URL(string: s.url) {
                    hasSubtitles = true
                    subsLang = s.lang
                    let loaded = await ShortSubtitles.load(u)
                    guard mine == token else { return }
                    cues = loaded
                    hasSubtitles = !loaded.isEmpty
                    cueLanguage = ShortTranslate.detect(loaded.prefix(40).map(\.text).joined(separator: "\n"))
                    subtitleVersion += 1
                }
            case .failure(let f):
                state = .failed(f.isNetwork ? L("无法连接网络。请检查网络连接后重试。") : L("这一集暂时无法播放。请稍后再试。"))
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    /// 先把下一集的地址要来（翻过去就不用等）
    func prefetch(_ n: Int) {
        guard let platform, let d = drama else { return }
        let key = "\(platform)|\(d.id)|\(n)"
        if let p = prefetched[key], Date().timeIntervalSince(p.at) < 600 { return }
        Task {
            if case .success(let i) = await store.play(platform, d.id, n) { prefetched[key] = (Date(), i) }
        }
    }

    func retry() {
        guard let platform, let d = drama else { return }
        let n = episode
        // 还没放起来过：从本来要接着放的地方（以前续播时第一次没连上，点重试就从头放了）
        let from = position > 0 ? position : resumeAt
        state = .idle
        open(platform: platform, drama: d, episode: n, resume: from)
    }

    func togglePause() {
        switch state {
        case .playing:
            userPaused = true
            player.pause()
            state = .paused
            saveProgress(push: false)
        case .paused:
            resume()
        case .ended:
            takeOver()
            seek(to: 0)
            userPaused = false
            player.playImmediately(atRate: store.speed)
            // seek 把「放完」改成了「停着」：以前没改回来，画面在放，播放键一直盖在上面
            state = .playing
        default:
            break
        }
    }

    func seek(to s: Double) {
        let t = max(0, min(s, max(0, duration - 0.5)))
        position = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 4))
        if state == .ended { state = .paused }
    }

    func setSpeed(_ s: Float) {
        store.setSpeed(s)
        player.defaultRate = s
        if state == .playing { player.rate = s }
    }

    /// 把这一集的字幕整份交给系统的翻译（本机，第一次用某种语言系统会问要不要下载）：一次翻完，放的时候直接换成译文。
    /// 翻不了（不支持、没下载、出错）就照旧显示原文
    func translate(using session: TranslationSession) async {
        let mine = token
        var seen = Set<String>()
        let lines = cues.map(\.text).filter { seen.insert($0).inserted }
        guard !lines.isEmpty else { return }
        translating = true
        defer { if mine == token { translating = false } }
        let requests = lines.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
        guard let responses = try? await session.translations(from: requests), mine == token else { return }
        var out: [String: String] = [:]
        for r in responses {
            if let id = r.clientIdentifier, let i = Int(id), i < lines.count { out[lines[i]] = r.targetText }
        }
        translated = out
    }

    func stop() {
        saveProgress(push: true)
        token += 1
        stopItem()
        state = .idle
        platform = nil
        drama = nil
        episode = 0
        info = nil
        cue = nil
        translated = [:]
        onEnded = nil
        userPaused = false
        resumesOnReturn = false
    }

    private func saveProgress(push: Bool) {
        guard let platform, let d = drama, episode > 0, state != .idle, viewer == store.owner else { return }
        // 要接着上次放、还没放起来就停了：别把上次看到哪儿改成 0 秒
        if position == 0, resumeAt > 3 { return }
        // 放完了的那一集：下次从下一集开头接着看
        if state == .ended, let next = info?.next {
            store.noteProgress(platform, d, episode: next, position: 0, total: info?.total, push: push)
        } else {
            store.noteProgress(platform, d, episode: episode, position: position, total: info?.total, push: push)
        }
        lastSaved = Date()
    }

    private func tick(_ s: Double) {
        guard state == .playing || state == .paused, s.isFinite else { return }
        position = s
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
        if let size = player.currentItem?.presentationSize, size.width > 0, size.height > 0 {
            let a = size.width / size.height
            if abs(a - videoAspect) > 0.01 { videoAspect = a }
        }
        // 只有声音、画面是黑的（比如 HEVC 装在 TS 分段里，用户真机反馈：ReelShort）：放了 2.5 秒还量不出画面大小，
        // 就换下一条地址，从这一秒接着放
        if state == .playing, !videoChecked, s > 2.5 {
            videoChecked = true
            if player.currentItem?.presentationSize == CGSize.zero {
                sawNoPicture = true
                fail(index, token)
                return
            }
        }
        if store.subtitlesOn, !cues.isEmpty {
            let hit = cues.last { $0.start <= s && s < $0.end }
            if hit?.text != cue { cue = hit?.text }
        } else if cue != nil {
            cue = nil
        }
        if state == .playing, Date().timeIntervalSince(lastSaved) > 10 { saveProgress(push: false) }
    }

    private func stopItem() {
        clearObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        frames = nil
    }

    /// 正在放的这个地址（预读画面里的字幕用同一个，见 ShortScreenSubs）
    var currentURL: URL? { index < urls.count ? urls[index] : nil }

    /// 认画面开着才从正在放的画面取帧（用户 2026-12-19 选的「点了才认画面」：默认不取）
    func setFrameTap(_ on: Bool) {
        wantsFrames = on
        if on {
            if frames == nil, let item = player.currentItem { attachFrames(item) }
        } else if let out = frames {
            player.currentItem?.remove(out)
            frames = nil
        }
    }

    private func attachFrames(_ item: AVPlayerItem) {
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(out)
        frames = out
    }

    /// 正在放的这一帧（没有新的一帧、认画面没开就是 nil）
    func currentFrame() -> CVPixelBuffer? {
        guard let out = frames else { return nil }
        let t = out.itemTime(forHostTime: CACurrentMediaTime())
        guard out.hasNewPixelBuffer(forItemTime: t) else { return nil }
        return out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil)
    }

    private func clearObservers() {
        watchdog?.cancel()
        statusObs = nil
        controlObs = nil
        rangesObs = nil
        if let o = failObs { NotificationCenter.default.removeObserver(o) }
        if let o = endObs { NotificationCenter.default.removeObserver(o) }
        failObs = nil
        endObs = nil
    }

    private func fail(_ i: Int, _ mine: Int) {
        guard mine == token, index == i, state == .loading || state == .playing else { return }
        // 放到一半断了：换下一条地址，从断的地方接着放
        if position > 3 { resumeAt = position }
        start(i + 1, mine)
    }

    private func ready(_ i: Int, _ mine: Int) {
        guard mine == token, index == i else { return }
        loadProgress = max(loadProgress, 0.6)
        if resumeAt > 3 {
            let t = resumeAt
            resumeAt = 0
            if let d = player.currentItem?.duration.seconds, d.isFinite, t < d - 5 {
                position = t
                player.seek(to: CMTime(seconds: t, preferredTimescale: 600))
            }
        }
    }

    private func controlChanged(_ i: Int, _ mine: Int) {
        guard mine == token, index == i else { return }
        switch player.timeControlStatus {
        case .playing where state == .loading:
            loadProgress = 1
            state = .playing
            watchdog?.cancel()
            if let next = info?.next { prefetch(next) }
        case .playing where state == .paused && !userPaused:
            // 系统停过又自己放起来了
            state = .playing
        case .paused where state == .playing && !userPaused && !nearEnd:
            // 不是人按的：切出去、锁屏、来电、摘耳机时系统停的。以前还当在放：画面定着、中间没有播放键，要点三下才接着放
            state = .paused
            saveProgress(push: false)
        default:
            break
        }
    }

    /// 快放完了：放到头播放器也会自己停，那一下不算系统停的
    private var nearEnd: Bool { duration > 0 && position > duration - 1 }

    /// 10 秒还没放起来就换下一条地址（不在前台时不算：系统不让放，回来接着放时重新计）
    private func watch(_ i: Int, _ mine: Int) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.state == .loading, !self.away else { return }
            self.fail(i, mine)
        }
    }

    /// 缓冲了多少秒：3 秒算够（进度 0.6 → 0.96）
    private func buffered(_ secs: Double, _ i: Int, _ mine: Int) {
        guard mine == token, index == i, state == .loading, secs.isFinite else { return }
        loadProgress = max(loadProgress, min(0.96, 0.6 + 0.36 * min(1, secs / 3)))
    }

    private func ended(_ i: Int, _ mine: Int) {
        guard mine == token, index == i else { return }
        state = .ended
        saveProgress(push: true)
        onEnded?(episode)
    }

    private func start(_ i: Int, _ mine: Int) {
        guard mine == token else { return }
        guard i < urls.count else {
            if sawNoPicture {
                state = .failed(L("此设备无法显示这一集的画面。请换一集，或换个平台观看。"))
            } else {
                state = .failed(L("这一集暂时无法播放。请稍后再试。"))
            }
            return
        }
        index = i
        videoChecked = false
        clearObservers()
        let item = AVPlayerItem(url: urls[i])
        item.preferredForwardBufferDuration = 8
        frames = nil
        if wantsFrames { attachFrames(item) }
        if let d = drama {
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = L("\(d.title) · 第 \(episode) 集") as NSString
            title.extendedLanguageTag = "und"
            item.externalMetadata = [title]
        }
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let st = it.status
            Task { @MainActor [weak self] in
                if st == .failed { self?.fail(i, mine) } else if st == .readyToPlay { self?.ready(i, mine) }
            }
        }
        controlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.controlChanged(i, mine) }
        }
        rangesObs = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] it, _ in
            let secs = it.loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
            Task { @MainActor [weak self] in self?.buffered(secs, i, mine) }
        }
        failObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.fail(i, mine) }
        }
        endObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.ended(i, mine) }
        }
        // 要地址的时候被叫停了：先挂上，不放，也不算超时；人点了播放再放
        state = userPaused ? .paused : .loading
        player.replaceCurrentItem(with: item)
        player.defaultRate = store.speed
        guard !userPaused else { return }
        PlaybackAudio.open("short")
        player.playImmediately(atRate: store.speed)
        watch(i, mine)
    }
}

// MARK: - 中文分类（用户要求 2026-12-16「改成中文分类」：各家给的类型英文、繁体、简体混着，「类型」里统一成一套简体中文的）

@MainActor
enum ShortGenre {
    /// 分类和认它的词（先具体后笼统：「Revenge drama」归复仇、「Contract marriage」归先婚后爱，不落到别的里）。
    /// 英文的按整词认（小写），中文的按包含认（简繁都写上）。
    /// 分类名是数据（筛选时拿来比），不包 L()：英文记在英文表里，显示的地方用 L10n.t(名字)
    private static let table: [(name: String, keys: [String])] = [
        ("先婚后爱", ["contract marriage", "flash marriage", "marriage first", "arranged marriage", "marriage", "先婚后爱", "先婚後愛", "闪婚", "閃婚", "契约", "契約"]),
        ("隐藏身份", ["hidden identity", "secret identity", "identity", "disguise", "disguised", "隐藏身份", "隱藏身份", "马甲", "馬甲", "掉马", "掉馬", "身份"]),
        ("复仇", ["revenge", "vengeance", "clapback", "payback", "复仇", "復仇", "打脸", "打臉", "反击", "反擊"]),
        ("逆袭", ["comeback", "underdog", "counterattack", "逆袭", "逆襲", "翻身"]),
        ("霸总", ["ceo", "billionaire", "tycoon", "boss", "president", "霸总", "霸總", "总裁", "總裁"]),
        ("豪门", ["high society", "wealthy", "rich", "heiress", "heir", "豪门", "豪門", "世家", "千金", "名门", "名門"]),
        ("萌宝", ["baby", "babies", "cute baby", "kid", "kids", "child", "children", "single mom", "single mother", "萌宝", "萌寶", "带球跑", "帶球跑", "宝宝", "寶寶"]),
        ("重生", ["rebirth", "reborn", "reincarnation", "second chance", "重生"]),
        ("穿越", ["time travel", "time traveling", "transmigration", "transmigrated", "穿越", "穿书", "穿書"]),
        ("狼人吸血鬼", ["werewolf", "werewolves", "alpha", "luna", "lycan", "vampire", "vampires", "狼人", "吸血鬼"]),
        ("奇幻", ["fantasy", "magic", "supernatural", "xianxia", "cultivation", "immortal", "奇幻", "玄幻", "仙侠", "仙俠", "修仙", "魔法", "异能", "異能"]),
        ("古装", ["historical", "costume", "ancient", "palace", "dynasty", "古装", "古裝", "宫斗", "宮鬥", "宫廷", "宮廷", "古代"]),
        ("动漫", ["anime", "animation", "animated", "cartoon", "动漫", "動漫", "漫剧", "漫劇", "动画", "動畫"]),
        ("战神", ["war god", "martial arts", "warrior", "soldier", "kung fu", "战神", "戰神", "武侠", "武俠", "兵王"]),
        ("悬疑", ["mystery", "thriller", "suspense", "crime", "detective", "悬疑", "懸疑", "推理", "犯罪"]),
        ("虐恋", ["angst", "heartbreak", "tragic", "虐恋", "虐戀", "虐心"]),
        ("甜宠", ["sweet", "romance", "romantic", "love", "甜宠", "甜寵", "恋爱", "戀愛", "爱情", "愛情", "言情"]),
        ("家庭", ["family", "家庭", "亲情", "親情", "婆媳"]),
        ("都市", ["modern", "contemporary", "urban", "city", "都市", "现代", "現代", "职场", "職場"]),
        ("救赎", ["redemption", "救赎", "救贖", "治愈", "治癒"]),
        ("喜剧", ["comedy", "funny", "喜剧", "喜劇", "搞笑"]),
        ("青春", ["youth", "campus", "school", "teen", "青春", "校园", "校園"]),
    ]

    /// 认过的标签（一个标签只算一次）；认不出的英文标签是 ""
    private static var memo: [String: String] = [:]

    /// 一个类型标签 → 中文分类。表里没有的中文标签转成简体原样用；认不出的英文标签不要
    static func category(_ tag: String) -> String? {
        if let hit = memo[tag] { return hit.isEmpty ? nil : hit }
        let found = lookup(tag)
        memo[tag] = found ?? ""
        return found
    }

    private static func lookup(_ tag: String) -> String? {
        let raw = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        // 英文按整词：前后补空格，标点当空格
        let words = " " + lower.map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined() + " "
        for (name, keys) in table {
            for k in keys {
                let ascii = k.unicodeScalars.allSatisfy(\.isASCII)
                if (ascii ? words.contains(" \(k) ") : raw.contains(k)) { return name }
            }
        }
        let cjk = raw.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        guard cjk else { return nil }
        return raw.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? raw
    }

    /// 一部剧属于哪几类
    static func of(_ d: ShortDrama) -> Set<String> {
        Set((d.tags ?? []).compactMap { category($0) })
    }

    /// 出现最多的几类（一部剧一类只算一次）
    static func top(_ list: [ShortDrama], _ n: Int) -> [String] {
        var count: [String: Int] = [:]
        for d in list { for c in of(d) { count[c, default: 0] += 1 } }
        return count.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(n).map(\.key)
    }
}
