import Foundation

enum APIError: LocalizedError {
    case http(Int, String?)
    case badResponse

    var errorDescription: String? {
        switch self {
        // 版本太旧（强制更新开着、低于门槛）：服务端回 426。播放器的「无法播放」提示用的就是这一句
        case .http(426, _): return L("这个版本已经停止支持。请更新到最新版 Cuven Max 后继续观看。")
        case .http: return L("服务暂时不可用。请稍后再试。")
        case .badResponse: return L("出现问题。请稍后再试。")
        }
    }
}

/// 给人看的错误说明：发行版不露技术细节（HTTP 状态码、服务器的原话、系统的英文错误），只说怎么了、该怎么办
enum FriendlyError {
    static func message(_ error: Error) -> String {
        let e = error as NSError
        if e.domain == NSURLErrorDomain {
            switch e.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
                 NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive:
                return L("未接入互联网。请检查网络连接后重试。")
            case NSURLErrorTimedOut:
                return L("连接超时。请稍后再试。")
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                return L("无法连接服务器。请稍后再试。")
            // 连上了要先登录的无线局域网（酒店、机场）时常见：证书对不上
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorServerCertificateHasUnknownRoot:
                return L("无法安全连接服务器。如果正在使用公共无线局域网，请先在浏览器中完成登录，然后重试。")
            default:
                break
            }
        }
        // 用户自己加的服务器（外接影片库）
        if let x = error as? ExternalError, !x.message.isEmpty { return x.message }
        // 版本太旧（强制更新开着、低于门槛）
        if let api = error as? APIError, case .http(426, _) = api {
            return api.errorDescription ?? L("请更新到最新版 Cuven Max。")
        }
        // 服务器出错（5xx 等）：「服务暂时不可用。请稍后再试。」
        if let api = error as? APIError, case .http(let code, _) = api, code >= 500 {
            return api.errorDescription ?? L("请稍后再试。")
        }
        return L("请稍后再试。")
    }
}

/// 直连 Stream Worker 的接口。生产环境没开签名（AUTH_SECRET 为空），不需要登录态。
final class APIClient: @unchecked Sendable {
    static let shared = APIClient()
    static let base = Backend.streamBase

    let session: URLSession
    private let decoder = JSONDecoder()

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 120
        cfg.waitsForConnectivity = false
        // 每个请求带上 build 号（X-Cuven-Build）：片库服务按它做强制更新的门槛（开始播放的签名要过）
        cfg.httpAdditionalHeaders = ["Accept": "application/json", SecurityAPI.buildHeader: SecurityAPI.buildNumber]
        // 自己一个目录：不写目录时几份 URLCache（这里、图片管线、URLCache.shared）都落在同一个默认的库里，
        // 容量最小的这一份（64 MB）清理时会把海报、剧照（图片管线那 600 MB）一起清掉，滑回来又要重新下载
        cfg.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 64 << 20, directory: APIClient.cacheDirectory("cuven-api"))
        session = URLSession(configuration: cfg)
    }

    /// Caches 下给某一份 URLCache 用的目录（建不了就是 nil：交给系统放在默认的地方）
    private static func cacheDirectory(_ name: String) -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent(name, isDirectory: true)
        do { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) } catch { return nil }
        return d
    }

    /// 拼 URL。查询值里的「+」要转成 %2B：后端按 URLSearchParams 解，裸的 + 会被当成空格
    func url(_ path: String, _ query: [(String, String)] = [], base: String = APIClient.base) -> URL {
        // 路径里有空格、中文等没编码的字（扩展名、入口地址异常时）也不崩：先原样拼，拼不出来再按路径规则编码一遍
        let raw = base + path
        guard var comps = URLComponents(string: raw)
                ?? raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap({ URLComponents(string: $0) }) else {
            return URL(string: APIClient.base)!
        }
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
            comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return comps.url ?? URL(string: APIClient.base)!
    }

    private func check(_ resp: URLResponse, _ data: Data) throws {
        guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            var msg: String?
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                msg = obj["error"] as? String
            }
            // 版本太旧（强制更新开着、低于门槛）：马上问一次 App 状态，「前往更新」那一屏立刻出来
            if http.statusCode == 426 { Task { @MainActor in MaintenanceLock.shared.refreshNow() } }
            throw APIError.http(http.statusCode, msg)
        }
    }

    /// 发请求；回包的字节数记进流量（账户页「流量概览」的「图片与资料」，按解压后的大小，略偏大）
    private func load(_ req: URLRequest) async throws -> (Data, URLResponse) {
        // 被注入 / 挂钩（破解 / 拆包）时就地当作连不上（Hardening.swift）：复用「连不上」那条路，界面不崩
        if Hardening.blocksNetwork { throw URLError(.notConnectedToInternet) }
        let (data, resp) = try await session.data(for: req)
        UsageMeter.shared.add(data.count, to: .data)
        return (data, resp)
    }

    func get<T: Decodable>(_ path: String, _ query: [(String, String)] = [], timeout: TimeInterval = 25, fresh: Bool = false) async throws -> T {
        var req = URLRequest(url: url(path, query), timeoutInterval: timeout)
        if fresh { req.cachePolicy = .reloadIgnoringLocalCacheData }
        let (data, resp) = try await load(req)
        try check(resp, data)
        return try decoder.decode(T.self, from: data)
    }

    func post<T: Decodable>(_ path: String, json: [String: Any], timeout: TimeInterval = 40) async throws -> T {
        var req = URLRequest(url: url(path), timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (data, resp) = try await load(req)
        try check(resp, data)
        return try decoder.decode(T.self, from: data)
    }

    // MARK: 片库

    func library() async throws -> LibraryPayload {
        try await get("/api/all", timeout: 30, fresh: true)
    }

    /// 片库锁定整理过以后，服务器按 Dropbox 的文件 id 认出来的挪动：旧路径 → 新路径（留 90 天）
    func libraryMoves() async throws -> [String: String] {
        struct Payload: Decodable { let moves: [[String]] }
        let p: Payload = try await get("/api/lib/moves", timeout: 15)
        var out: [String: String] = [:]
        for m in p.moves where m.count == 2 && m[0] != m[1] { out[m[0]] = m[1] }
        return out
    }

    /// 一个文件夹里的子文件夹与视频（网页版 enterFolder）：path 是相对片库根目录的路径
    func list(path: String) async throws -> FolderListing {
        try await get("/api/list", [("path", path)], timeout: 15)
    }

    /// 一批文件名 → TMDB 结果。回包里：值为 null = 后端确定认不出（不显示）；没有这个键 = 这次没问成（过会儿再问）。
    /// full = true 时带字标、演员、剧照（详情页用）。lang：要哪种语言的内容（ContentLanguage.current；nil = 中文）
    func metaBatch(_ names: [String], full: Bool = false, lang: String? = nil) async throws -> [String: Meta?] {
        let queries: [[String: Any]] = names.map { full ? ["name": $0, "logo": true] : ["name": $0] }
        let batch: MetaBatch = try await post("/api/tmdb-batch", json: Self.batchBody(queries, lang))
        await ContentLanguage.check(asked: lang, got: batch.lang)
        return batch.items
    }

    private static func batchBody(_ queries: [[String: Any]], _ lang: String?) -> [String: Any] {
        var body: [String: Any] = ["queries": queries]
        if let lang { body["lang"] = lang }
        return body
    }

    /// 一批 TMDB 编号 → 资料（v25.6：{id, type, logo}，回包的键是 "movie:123" / "tv:456"）。
    /// 「全部影片 › 可申请」一排二十几部的剧照、字标一次取完。byId：回包带 __byId 记号（后端认得这种问法，没回的键 = 这次没问成）；
    /// 老版本不认：没有记号、回包里一个这样的键都没有。v25.6 全批编号都没答出来回 503 → 抛错（这次没问成，不是老版本）
    func metaByID(_ keys: [(type: String, id: Int)], logo: Bool = true, lang: String? = nil) async throws -> (items: [String: Meta?], byId: Bool) {
        let queries: [[String: Any]] = keys.map { logo ? ["id": $0.id, "type": $0.type, "logo": true] : ["id": $0.id, "type": $0.type] }
        let batch: MetaBatch = try await post("/api/tmdb-batch", json: Self.batchBody(queries, lang))
        // 老版本不认按编号问时回包是空的，也没有语言记号：那不算「不认 lang」，等认得编号的回包再看
        if batch.byId { await ContentLanguage.check(asked: lang, got: batch.lang) }
        return (batch.items, batch.byId)
    }

    /// 单条 TMDB（剧集按剧集表认好的编号取，详情页要字标 / 纯净海报 / 剧照）。lang：要哪种语言的内容（nil = 中文）
    func tmdb(query: String, year: String?, type: String?, id: Int?, full: Bool, lang: String? = nil) async throws -> Meta? {
        var q: [(String, String)] = [("query", query), ("language", "zh-CN")]
        if full { q += [("logo", "1"), ("include_image_language", "zh,en,null")] }
        if let year, !year.isEmpty { q.append(("year", year)) }
        if let type { q.append(("type", type)) }
        if let id { q.append(("id", String(id))) }
        if let lang { q.append(("lang", lang)) }
        let m: Meta? = try await get("/api/tmdb", q, timeout: 20)
        if let m { await ContentLanguage.check(asked: lang, got: m.lang) }
        return m
    }

    // MARK: 剧集

    /// 请片库马上重看一眼 /auto（请求添加刚自动通过最终审核、片库清单里还没有这一部时）。后端 10 秒内最多真列一次；出错不管
    func autoSync() async {
        if DemoData.enabled { return }
        var req = URLRequest(url: url("/api/auto/sync", [("tv", "1")]), timeoutInterval: 20)
        req.httpMethod = "POST"
        _ = try? await load(req)
    }

    /// 剧集表：不用本机缓存（后端回 max-age=60）——请求添加刚就绪、还在 /auto 里的那一季要马上能「立即播放」
    func tvList() async throws -> [Series] {
        let p: TVPayload = try await get("/api/tv", timeout: 30, fresh: true)
        return p.series
    }

    func episodes(seriesPath: String) async throws -> [EpisodeFile] {
        // 外接的那几季：问用户自己的服务器，路径不发给片库
        if ExternalPath.isExternal(seriesPath) { return try await ExternalStore.shared.episodeFiles(seriesPath) }
        // 有下载好的（和外接的一样）：没有网就列它们，问不到、半天没有回应也先列它们
        let kept = await Precache.shared.episodes(of: seriesPath)
        if kept.isEmpty { return try await ownEpisodes(seriesPath) }
        if await NetworkAuto.shared.offline { return kept }
        let job = Task { try await self.ownEpisodes(seriesPath) }
        return (try? await ExternalStore.first(job, within: 8)) ?? kept
    }

    /// 片库那边的整季，不拿下载好的顶替
    func ownEpisodes(_ seriesPath: String) async throws -> [EpisodeFile] {
        let p: EpisodesPayload = try await get("/api/tv/episodes", [("path", seriesPath)], timeout: 25)
        return p.episodes
    }

    /// lang：要哪种语言的集名、简介（nil = 中文；老 Worker 不认，照旧回中文）
    func season(tmdbId: Int, season: Int, lang: String? = nil) async throws -> [SeasonEpisode] {
        var q = [("id", String(tmdbId)), ("season", String(season))]
        if let lang { q.append(("lang", lang)) }
        let p: SeasonPayload = try await get("/api/tmdb/season", q, timeout: 20)
        return p.episodes
    }

    // MARK: 演员

    /// 演员个人页：简介、出生、出生地、全部作品的编号（老 Worker 没有这个接口：抛错，调用的地方当没有）
    func person(id: Int, lang: String? = nil) async throws -> PersonInfo {
        var q = [("id", String(id))]
        if let lang { q.append(("lang", lang)) }
        return try await get("/api/tmdb/person", q, timeout: 15)
    }

    // MARK: 首页大图

    func heroes() async throws -> [Hero] {
        let p: HeroPayload = try await get("/api/atv/hero", timeout: 20)
        return p.heroes
    }

    // MARK: 预告片

    /// 按片名（英文名）在 Apple TV 上找这部片，连预告片一起
    func atvLookup(title: String) async throws -> AtvLookup {
        try await get("/api/atv/lookup", [("title", title), ("video", "1")], timeout: 20)
    }

    /// 后端还没有 /api/atv/art（Worker 没重新部署）：这一次打开就不再问，画面全用 TMDB
    struct AtvArtUnavailable: Error {}

    private struct AtvArtRequest: Encodable { let items: [AtvArtQuery] }

    /// 一批电影的 Apple TV 素材（全片库：海报、竖版主视觉、16:9、无字背景、字标）。一次最多 120 部。
    /// 404 / 405 → AtvArtUnavailable；回包解不出来也按「没有这个接口」算（老版本的 Worker）
    func atvArt(_ items: [AtvArtQuery]) async throws -> AtvArtResponse {
        var req = URLRequest(url: url("/api/atv/art", [("w", "1280"), ("pw", "600"), ("f", "webp")]), timeoutInterval: 40)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(AtvArtRequest(items: items))
        let (data, resp) = try await load(req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 404 || http.statusCode == 405 {
            throw AtvArtUnavailable()
        }
        try check(resp, data)
        guard let r = try? decoder.decode(AtvArtResponse.self, from: data) else { throw AtvArtUnavailable() }
        return r
    }

    // MARK: 在线字幕

    private struct SubsWarm: Decodable {
        struct Item: Decodable { var online: Bool? }
        var subs: [Item]?
    }

    /// 详情页一打开就让后台先去找这部片的在线字幕（warm=1：后端立刻回，不等结果）。
    /// 每部片都会有一条在线字幕备选；片子自带中文字幕时仍默认用自带的。播放时 HLS 主列表里就有它，不必等。
    /// 已经找好的（回包里有在线那一条）记在本机，之后再打开不再问（用户要求「自动缓存已经获取的字幕避免触发拉取」：SubsReady）
    func warmSubs(path: String) async {
        if SubsReady.has(path) { return }
        // 用户自己服务器上的：路径不发，按编号去找
        if ExternalPath.isExternal(path) {
            if await ExternalStore.shared.online(path)?.warm() == true { SubsReady.mark(path) }
            return
        }
        let r: SubsWarm? = try? await get("/api/subs", [("path", path), ("warm", "1")], timeout: 15, fresh: true)
        if r?.subs?.contains(where: { $0.online == true }) == true { SubsReady.mark(path) }
    }

    /// 外接影片的在线字幕（ExternalOnline 问的 /api/subs/ext、/api/subs/ext/vtt）：不是 200 的也原样交回去。没连上是 nil
    func onlineSubs(_ path: String, _ query: [(String, String)], _ body: Data?, _ seconds: Double) async -> (code: Int, data: Data)? {
        var req = URLRequest(url: url(path, query), timeoutInterval: seconds)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (data, resp) = try? await load(req), let http = resp as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }

    // MARK: 片子自带的图形字幕转文字（Stream v25.15 的 /hls/<签名>/pgs.json，见 PGSText）

    struct PGSList: Decodable, Sendable {
        struct Track: Decodable, Sendable {
            var num: Int
            var lang: String?
            var n: Int
            var have: Int?
        }
        /// 片长（毫秒）
        var dur: Int?
        var tracks: [Track]?
    }

    struct PGSWindow: Decodable, Sendable {
        struct Event: Decodable, Sendable {
            var i: Int
            /// 0 = 这一刻没有字，1 = 有字（png），2 = 和上一句一样
            var k: Int
            var png: String?
        }
        /// 下次从哪一刻（毫秒）接着要
        var upto: Int?
        var tracks: [String: [Event]]?
    }

    /// hls：主列表所在的那一层（「/hls/<签名>/」）
    func pgsList(hls: String) async throws -> PGSList {
        try await get(hls + "pgs.json", [], timeout: 30, fresh: true)
    }

    func pgsWindow(hls: String, tracks: [Int], t0: Int, t1: Int) async throws -> PGSWindow {
        try await get(hls + "pgs.json", [("tracks", tracks.map(String.init).joined(separator: ",")),
                                          ("t0", String(t0)), ("t1", String(t1))], timeout: 90, fresh: true)
    }

    private struct PGSLines: Encodable, Sendable { let lines: [String] }

    func pgsPost(hls: String, track: Int, lines: [String]) async throws {
        var req = URLRequest(url: url(hls + "pgs.json", [("track", String(track))]), timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(PGSLines(lines: lines))
        let (data, resp) = try await load(req)
        try check(resp, data)
    }

    /// 在线字幕服务的状态（账户页「播放」里「在线字幕」那一行）。fresh：点了那一行重新检测（后端 1 分钟内最多真问一次 OpenSubtitles）
    func subsStatus(fresh: Bool) async throws -> SubsServiceStatus {
        try await get("/api/subs/status", fresh ? [("fresh", "1")] : [], timeout: 20, fresh: true)
    }

    // MARK: 播放

    /// 签名 + HLS 主列表路径。弱网、切网络时常一下子问不到：一时的错（网络错、5xx / 408 / 429）最多问 3 次，
    /// 中间等 0.5 秒、1.5 秒（断网了不等：交给播放器的恢复等网回来）。第二次改问 Cloudflare 边缘入口
    /// （PassPro.apiFallbackBase：和直连绑在同一个 Worker 上，有的网络上直连那条正好不好走；没有就还问直连）。
    /// 都没问到：同一个文件上一次问到的还在有效期里（没有过期时间，或者离过期还有 10 分钟以上）就照用；
    /// 不然抛原来的错（URLError / APIError），不说成别的
    func streamSign(path: String) async throws -> StreamSign {
        // 外接影片不经过片库：走到这儿就是哪里漏了，路径也不发出去
        if ExternalPath.isExternal(path) { throw URLError(.unsupportedURL) }
        // 手上已经有这个文件还有效的那份（播放中恢复时常见）：每次少等一点，问不到就早点用它，别让恢复卡在签名上半分钟
        let timeouts: [TimeInterval] = lastGoodSign(for: path) != nil ? [6, 4, 4] : [12, 8, 8]
        let waits: [Double] = [0.5, 1.5]
        var lastError: Error = APIError.badResponse
        for attempt in 0..<timeouts.count {
            var base = APIClient.base
            if attempt == 1 {
                let edge: String? = await MainActor.run { PassPro.shared.apiFallbackBase }
                if let edge { base = edge }
            }
            do {
                var req = URLRequest(url: url("/api/stream-sign", [("path", path)], base: base), timeoutInterval: timeouts[attempt])
                req.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, resp) = try await load(req)
                try check(resp, data)
                let s = try decoder.decode(StreamSign.self, from: data)
                rememberSign(s, for: path)
                if attempt > 0 { Perf.log("stream-sign ok on attempt \(attempt + 1)\(base == APIClient.base ? "" : " via edge")") }
                return s
            } catch {
                lastError = error
                guard attempt < timeouts.count - 1, !Task.isCancelled, Self.transientSignError(error) else { break }
                // 断网了不等（等也白等）
                if Self.offlineError(error) { break }
                let offline: Bool = await MainActor.run { NetworkAuto.shared.currentPath?.online == false }
                if offline { break }
                try? await Task.sleep(nanoseconds: UInt64(waits[attempt] * 1_000_000_000))
            }
        }
        if !Task.isCancelled, let s = lastGoodSign(for: path) {
            Perf.log("stream-sign failed, using the last good one")
            return s
        }
        throw lastError
    }

    /// 这个文件上一次问到、还在有效期里的签名（同一次播放里再取片源时直接用，不再问一次）
    func cachedSign(path: String) -> StreamSign? { lastGoodSign(for: path) }

    /// 签名接口上一次问到的（按路径，只在内存里）：几次都没问到时，还在有效期里的照用
    private let signLock = NSLock()
    private var lastSigns: [String: StreamSign] = [:]

    private func rememberSign(_ s: StreamSign, for path: String) {
        signLock.withLock {
            if lastSigns.count >= 256 { lastSigns.removeAll() }
            lastSigns[path] = s
        }
    }

    private func lastGoodSign(for path: String) -> StreamSign? {
        guard let s = signLock.withLock({ lastSigns[path] }) else { return nil }
        // 生产环境没开签名：没有过期时间，一直有效（HLS 路径对同一个文件是固定的）
        guard let exp = s.exp, !exp.isEmpty else { return s }
        guard let t = Double(exp) else { return nil }
        return t - Date().timeIntervalSince1970 > 600 ? s : nil
    }

    /// 一时的错：网络错（不算取消）、5xx、408、429
    private static func transientSignError(_ error: Error) -> Bool {
        if let u = error as? URLError { return u.code != .cancelled }
        if let a = error as? APIError, case .http(let code, _) = a { return code >= 500 || code == 408 || code == 429 }
        return false
    }

    private static func offlineError(_ error: Error) -> Bool {
        guard let u = error as? URLError else { return false }
        return u.code == .notConnectedToInternet || u.code == .dataNotAllowed || u.code == .internationalRoamingOff
    }

    /// HLS 的 info.json：200 且 ok → 能放；4xx（404 除外）→ 这个文件转不了，带着原因；404 / 网络错 → 退回直链
    func hlsInfo(_ url: URL) async -> (status: Int, info: HLSInfo?) {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await load(req), let http = resp as? HTTPURLResponse else { return (0, nil) }
        return (http.statusCode, try? decoder.decode(HLSInfo.self, from: data))
    }

    /// 直链：文件名只是装饰，后端只认 ?path=。MP4 / MOV 带 safari=1（后端的 FourCC 热修补）
    /// base：影片走哪个入口（Cuven Pass Pro 开着时是加速节点；签名只盖路径，换主机名照样有效）
    func streamURL(path: String, name: String, sign: StreamSign?, base: String = APIClient.base) -> URL {
        let ext = (name as NSString).pathExtension.lowercased()
        var q: [(String, String)] = [("path", path)]
        if let exp = sign?.exp, let sig = sign?.sig, !exp.isEmpty, !sig.isEmpty { q += [("exp", exp), ("sig", sig)] }
        if ["mp4", "m4v", "mov"].contains(ext) { q.append(("safari", "1")) }
        let file = "Cuven." + (ext.isEmpty ? "mp4" : ext)
        return url("/stream/" + file, q, base: base)
    }
}

/// /api/tmdb-batch 的回包：{ 文件名: Meta | null, …, "__match": 2, "__byId": 1 }
// MARK: - 服务器内容的语言
//
// 界面是英文时，片库给的内容（简介、演职员、分集名、字标、海报）也要英文的：请求带 lang=en（Stream v25.25 起认）。
// 回包带语言记号（单条里的 lang、批量里的 __lang）。带了 lang 却没有记号 = 片库还是不认 lang 的老版本，回的是中文：
// 这一回打开 App 不再带（不然英文那一份永远凑不齐，每次刷新都把整个片库再问一遍）。
@MainActor
enum ContentLanguage {
    /// 片库不认 lang（这一回打开 App 记着）
    private(set) static var serverTooOld = false

    /// 现在向服务器要哪种语言的内容：nil = 中文（不带 lang），"en" = 英文
    static var current: String? { L10n.isEnglish && !serverTooOld ? "en" : nil }

    /// 问的时候带了 lang、回包却没有那个记号：老版本
    static func check(asked: String?, got: String?) {
        if asked != nil, got != asked { serverTooOld = true }
    }
}

struct MetaBatch: Decodable {
    var items: [String: Meta?] = [:]
    /// 带 __byId（v25.6 起）：后端认得按编号问。记号不进 items（按文件名问的那几处照旧只看文件名的键）
    var byId = false
    /// 带 __lang（v25.25 起）：这一批回的是哪种语言的内容（"en"）。没有 = 中文的（也可能是不认 lang 的老版本）
    var lang: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        byId = c.allKeys.contains { $0.stringValue == "__byId" }
        if let k = c.allKeys.first(where: { $0.stringValue == "__lang" }) { lang = try? c.decode(String.self, forKey: k) }
        for k in c.allKeys where !k.stringValue.hasPrefix("__") {
            if (try? c.decodeNil(forKey: k)) == true {
                items[k.stringValue] = .some(nil)
            } else if let m = try? c.decode(Meta.self, forKey: k) {
                items[k.stringValue] = .some(m)
            }
        }
    }
}

/// 在线字幕已经找好的片子（本机记着：路径 → 记下的时间）。后端那条记录按文件存在 R2，每部片只用一次 OpenSubtitles 的下载配额；
/// 这里再省掉每次打开详情页都去问一遍（后端要列一次目录、拿一次临时链接）。30 天后再问一次（换了文件、换了字幕也跟得上），最多记 3000 部
enum SubsReady {
    private static let key = "subs-ready.v1"
    private static let ttl: Double = 30 * 86_400
    private static let cap = 3000

    static func has(_ path: String) -> Bool {
        guard let d = UserDefaults.standard.dictionary(forKey: key) as? [String: Double], let t = d[path] else { return false }
        return Date().timeIntervalSince1970 - t < ttl
    }

    static func mark(_ path: String) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
        d[path] = Date().timeIntervalSince1970
        if d.count > cap {
            for k in d.sorted(by: { $0.value < $1.value }).prefix(d.count - cap).map(\.key) { d.removeValue(forKey: k) }
        }
        UserDefaults.standard.set(d, forKey: key)
    }
}
