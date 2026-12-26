import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// Plex 的接口和 Emby、Jellyfin 是两回事，App 别处不用知道：EmbyClient 照旧问它那几样，去 Plex 服务器的出口（ExternalHTTP.plex）在这里换成
/// Plex 的问法，回来的再换成 Emby 的写法（PlexShape）。翻库、并进片库、搜索、互通、播放那些一行不用另写。
/// 接口照官方的说明（developer.plex.tv/pms）；说明里没有的只有「从继续观看移除」那一条。
///
/// 令牌：跟着 EmbyClient 的请求头来，这里原样带过去；取图的没有请求头，用建的时候给的那一份（own）。只进请求，不进回来的地址、不存。
/// 放片（取流、字幕、报进度）在 PlexPlay，登录、找服务器在 PlexAccount
final class PlexBridge: @unchecked Sendable {
    typealias Reply = (Data, HTTPURLResponse)

    /// 服务器自己的编号（machineIdentifier）、哪个 Plex 账户
    let machine: String, user: String
    /// 没带请求头的（取图）用这一份
    let own: [String: String]
    /// 地址里带的那一段路径，一般没有
    private let folder: String
    /// 走的是家里的地址
    let isHome: Bool

    let lock = NSLock()
    private var sections: (at: Date, list: [PlexItem], syncs: Bool)?
    private var kinds: [String: (at: Date, list: [PlexItem])] = [:]
    private var watching: (at: Date, items: [PlexItem])?
    /// 正在放的那几份（PlexPlay）：会话编号 →
    var plays: [String: Play] = [:]

    init(base: String, machine: String?, user: String?, own: [String: String] = [:]) {
        self.machine = machine ?? ""; self.user = user ?? ""; self.own = own
        folder = URL(string: base)?.path ?? ""
        isHome = PlexServer.isHome(base)
    }

    func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    // MARK: 一次问答

    /// 服务器没给要的：状态码原样交回去，EmbyClient 照它认是哪种错
    struct Odd: Error { var reply: Reply }

    /// 手上这一次：原来的请求、带的参数，往下怎么问服务器
    struct Ask {
        let r: URLRequest, http: ExternalHTTP, limit: Int
        var q: [String: String] = [:], body: [String: Any] = [:]
        func flag(_ k: String) -> Bool { q[k]?.lowercased() == "true" }
        func list(_ k: String, by c: Character = ",") -> [String] { (q[k] ?? "").split(separator: c).map(String.init) }
        /// 服务器说的现在几点（对钟用）
        final class Clock: @unchecked Sendable { var date: String? }
        let clock = Clock()
    }

    /// 是 EmbyClient 问的就答；别的（影片、本来就写成 Plex 的）是 nil，照常走
    func answer(_ r: URLRequest, _ limit: Int, _ http: ExternalHTTP) async throws -> Reply? {
        guard let u = r.url, http.mine(u), var c = URLComponents(url: u, resolvingAgainstBaseURL: true), c.path.hasPrefix(folder) else { return nil }
        let path = c.path.dropFirst(folder.count).split(separator: "/").map(String.init)
        guard let first = path.first, ["Users", "Items", "Shows", "Genres", "Sessions", "Sync"].contains(first) || first == "Videos" && ["AdditionalParts", "ActiveEncodings"].contains(path.last) else { return nil }
        var a = Ask(r: r, http: http, limit: limit)
        for i in c.queryItems ?? [] { a.q[i.name.lowercased()] = i.value ?? "" }
        if let d = r.httpBody { a.body = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }
        let tail = first == "Users" && path.count > 2 ? Array(path.dropFirst(2)) : path
        do {
            // 图：回来的地址里不能留着令牌，存进图片缓存的是它
            if let img = try await picture(tail, a) { return img }
            guard let v = try await route(r.httpMethod ?? "GET", path, tail, a) else { throw Odd(reply: (Data(), Self.reply(u, 404))) }
            c.query = nil
            let d = v is NSNull ? Data() : try JSONSerialization.data(withJSONObject: v)
            return (d, Self.reply(c.url ?? u, v is NSNull ? 204 : 200, a.clock.date))
        } catch let o as Odd { return o.reply }
    }

    static func reply(_ u: URL, _ code: Int, _ date: String? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: u, statusCode: code, httpVersion: "HTTP/1.1", headerFields: date.map { ["Date": $0] } ?? [:])!
    }

    private func route(_ method: String, _ path: [String], _ t: [String], _ a: Ask) async throws -> Any? {
        if path.first == "Users", path.count == 2 { return path[1] == "AuthenticateByName" ? try await signIn(a) : try await me(a) }
        switch (method, t.count, t[0], t.count > 2 ? t[2] : t.count > 1 ? t[1] : "") {
        case (_, 1, "Views", _): return try await views(a)
        case (_, 1, "Genres", _): return try await genres(a)
        case (_, 1, "Items", _): return try await items(a)
        case (_, 2, "Items", "Resume"): return try await resume(a)
        case (_, 2, "Items", _):
            let (id, part) = PlexShape.split(t[1])
            guard let i = try await metadata([id], full: true, a).first else { return nil }
            return PlexShape.item(i, full: true, clips: clips(), part: part, alone: true)
        case (_, 3, "Items", "Similar"): return try await similar(t[1], a)
        case (_, 3, "Items", "LocalTrailers"): return try await extras(t[1], trailers: true, a)
        case (_, 3, "Items", "SpecialFeatures"): return try await extras(t[1], trailers: false, a)
        case ("POST", 3, "Items", "PlaybackInfo"): return try await playback(t[1], a)
        case ("POST", 3, "Items", "UserData"):
            sync { watching = nil }
            try await late(t[1], ticks: a.body["PlaybackPositionTicks"], date: a.body["LastPlayedDate"] as? String, nil, a)
            return NSNull()
        case ("POST", 3, "Items", "HideFromResume"):
            sync { watching = nil }
            try await tell("PUT", "/actions/removeFromContinueWatching", [("ratingKey", PlexShape.split(t[1]).item)], a)
            return NSNull()
        case (_, 2, "PlayedItems", _):
            sync { watching = nil }
            try await say("PUT", method == "DELETE" ? "/:/unscrobble" : "/:/scrobble", [("identifier", "com.plexapp.plugins.library"), ("key", PlexShape.split(t[1]).item)], a)
            return NSNull()
        case (_, 3, "Shows", "Seasons"): return try await seasons(t[1], a)
        case (_, 3, "Shows", "Episodes"): return try await episodes(t[1], a)
        case (_, 3, "Videos", "AdditionalParts"): return try await parts(t[1], a)
        case ("DELETE", 2, "Videos", "ActiveEncodings"): return NSNull()          // 报「停了」的时候它自己就停
        case ("POST", _, "Sessions", _) where t.count > 1 && t[1] == "Playing":
            sync { watching = nil }
            try await report(t.count > 2 ? t[2] : "", a)
            return NSNull()
        case ("POST", 2, "Sync", "OfflineActions"):
            sync { watching = nil }
            try await settle(a)
            return NSNull()
        case ("POST", 2, "Sessions", "Logout"): return NSNull()                  // 这台服务器的令牌归 plex.tv 管
        default: return nil                                                     // 收藏：Plex 没有
        }
    }

    // MARK: 往服务器问

    /// 照原来那个请求的头和等多久发一条
    func ask(_ method: String, _ path: String, _ q: [(String, String)], _ a: Ask, range: (at: Int, size: Int)? = nil) async throws -> Reply {
        guard var r = request(method, path, q, a) else { throw ExternalError.badAddress }
        if let range {
            r.setValue(String(range.at), forHTTPHeaderField: "X-Plex-Container-Start")
            r.setValue(String(range.size), forHTTPHeaderField: "X-Plex-Container-Size")
        }
        let got = try await a.http.take(r, limit: a.limit)
        a.clock.date = got.1.value(forHTTPHeaderField: "Date") ?? a.clock.date
        return got
    }

    func request(_ method: String, _ path: String, _ q: [(String, String)], _ a: Ask) -> URLRequest? {
        let query = q.map { "\($0.0)=\(EmbyClient.escape($0.1))" }.joined(separator: "&")
        guard var c = a.r.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: true) }) else { return nil }
        (c.query, c.fragment, c.percentEncodedPath) = (nil, nil, "")
        guard let u = URL(string: (c.string ?? "") + folder + path + (query.isEmpty ? "" : "?" + query)) else { return nil }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: a.r.timeoutInterval == 60 ? 25 : a.r.timeoutInterval)          // 60 是没写过的（取图）
        r.httpMethod = method
        for (k, v) in own { r.setValue(v, forHTTPHeaderField: k) }
        for (k, v) in a.r.allHTTPHeaderFields ?? [:] where k.lowercased().hasPrefix("x-plex-") { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }

    func get(_ path: String, _ q: [(String, String)], _ a: Ask, range: (at: Int, size: Int)? = nil) async throws -> PlexBox {
        let (d, res) = try await ask("GET", path, q, a, range: range)
        guard (200..<300).contains(res.statusCode) else { throw Odd(reply: (d, res)) }
        return try EmbyClient.decode(d)
    }

    @discardableResult
    func tell(_ method: String, _ path: String, _ q: [(String, String)], _ a: Ask) async throws -> Data {
        let (d, res) = try await ask(method, path, q, a)
        guard (200..<300).contains(res.statusCode) else { throw Odd(reply: (d, res)) }
        return d
    }

    /// 改东西的那几句。说明里写的是 PUT、POST，老的服务器只认 GET
    @discardableResult
    func say(_ method: String, _ path: String, _ q: [(String, String)], _ a: Ask) async throws -> Data {
        do { return try await tell(method, path, q, a) } catch let o as Odd where [404, 405, 501].contains(o.reply.1.statusCode) { return try await tell("GET", path, q, a) }
    }

    /// 没有就是空的：404 不算错
    private func some(_ path: String, _ q: [(String, String)], _ a: Ask, range: (at: Int, size: Int)? = nil) async throws -> PlexBox? {
        do { return try await get(path, q, a, range: range) } catch let o as Odd where o.reply.1.statusCode == 404 { return nil }
    }

    /// 一整串都要的（一季的集）：服务器会自己分页
    private func whole(_ path: String, _ q: [(String, String)], _ a: Ask) async throws -> [PlexItem] {
        var out: [PlexItem] = [], at = 0
        for _ in 0..<40 {
            let b = try await get(path, q, a, range: (at, 200))
            out += b.items
            at += b.count
            if b.count == 0 || at >= b.total ?? 0 { break }
        }
        return out
    }

    private static func page(_ l: [[String: Any]?]) -> [String: Any] { ["Items": l.map { $0 ?? [:] }, "TotalRecordCount": l.count] }

    // MARK: 用户、库

    private func me(_ a: Ask) async throws -> Any? {
        _ = try await rooms(a)
        return ["Id": user, "Policy": Self.policy, "Configuration": [String: Any]()] as [String: Any]
    }

    /// 下载要主人开着、账户有 Plex Pass，规矩也多：先不给
    static let policy: [String: Any] = ["EnableMediaPlayback": true, "EnableContentDownloading": false, "EnableVideoPlaybackTranscoding": true]

    /// 放电影、剧集的库；音乐、照片不要。几分钟里不重问
    private func rooms(_ a: Ask, fresh: Bool = false) async throws -> [PlexItem] {
        if !fresh, let s = sync({ sections }), Date().timeIntervalSince(s.at) < 300 { return s.list }
        let b = try await get("/library/sections/all", [], a)
        let l = b.items.filter { ["movie", "show"].contains($0.type) && !$0.key.isEmpty }
        sync { sections = (Date(), l, b.syncs) }
        return l
    }

    /// 自己拍的那几个库：不刮资料的
    func clips() -> Set<String> { Set(sync { sections }?.list.filter(Self.isPersonal).map(\.key) ?? []) }
    private static func isPersonal(_ s: PlexItem) -> Bool { s.type == "movie" && s.agent?.hasSuffix(".none") == true }

    private func views(_ a: Ask) async throws -> Any? {
        Self.page(try await rooms(a, fresh: true).map { s in
            ["Id": s.key, "Name": s.title ?? "", "Type": "CollectionFolder", "CollectionType": Self.isPersonal(s) ? "homevideos" : s.type == "movie" ? "movies" : "tvshows"]
        })
    }

    /// 一个库里有哪几种类型。没说哪个库的：能放这几种的都问
    private func genres(_ a: Ask) async throws -> Any? {
        var out: [[String: Any]?] = [], seen = Set<String>()
        for g in try await genreList(a.q["parentid"], Self.types(a.list("includeitemtypes")), a) where seen.insert(g.title ?? "").inserted {
            out.append(["Id": Self.tag(g), "Name": g.title ?? ""])
        }
        return Self.page(out)
    }

    private func genreList(_ room: String?, _ types: [Int], _ a: Ask) async throws -> [PlexItem] {
        var out: [PlexItem] = []
        for s in try await rooms(a) where room.map({ $0 == s.key }) ?? types.contains(s.type == "movie" ? 1 : 2) {
            if let k = sync({ kinds[s.key] }), Date().timeIntervalSince(k.at) < 600 { out += k.list; continue }
            guard let l = try await some("/library/sections/\(EmbyClient.escape(s.key))/genre", [("type", s.type == "movie" ? "1" : "2")], a)?.items else { continue }
            sync { kinds[s.key] = (Date(), l) }
            out += l
        }
        return out
    }

    /// 类型的编号：key 有的只写编号，有的写整句「/library/sections/1/all?genre=12」
    private static func tag(_ g: PlexItem) -> String { String((g.key.isEmpty ? g.id : g.key).reversed().prefix { $0.isNumber }.reversed()) }

    /// Emby 的种类 → Plex 的编号：1 电影、2 剧、4 集
    private static func types(_ l: [String]) -> [Int] {
        var out: [Int] = []
        for t in l { if let n = ["Movie": 1, "Video": 1, "Series": 2, "Episode": 4][t], !out.contains(n) { out.append(n) } }
        return out
    }

    // MARK: 列表

    private func items(_ a: Ask) async throws -> Any? {
        let wanted = a.list("includeitemtypes"), full = (a.q["fields"] ?? "").contains("MediaSources")
        if let ids = a.q["ids"] {
            let l = ids.split(separator: ",").map(String.init)
            if wanted == ["Person"] { return try await person(l, a) }
            let got = try await metadata(l.map { PlexShape.split($0).item }, full: full, extras: l.count == 1, a), clips = clips()
            return Self.page(got.map { PlexShape.item($0, full: full, clips: clips) }.filter { wanted.isEmpty || $0.map { wanted.contains($0["Type"] as? String ?? "") } ?? false })
        }
        // 不能按 TMDB 编号问；收藏 Plex 没有
        if a.q["anyprovideridequals"] != nil || a.flag("isfavorite") { return Self.page([]) }
        if let text = a.q["searchterm"] { return try await search(text, wanted, a) }
        let at = a.q["startindex"].flatMap { Int($0) } ?? 0, size = max(1, a.q["limit"].flatMap { Int($0) } ?? 60), room = a.q["parentid"]
        if let who = a.q["personids"] {
            let l = try await some("/library/people/\(EmbyClient.escape(who))/media", [("includeGuids", "1")], a, range: (0, 200))?.items ?? []
            return Self.page(shape(l).filter { wanted.contains($0?["Type"] as? String ?? "") }.dropFirst(at).prefix(size).map { $0 })
        }
        var types = Self.types(wanted)
        // 还没翻过哪几个库的：隐藏的库、自己拍的要先认得出来
        let rooms = try await rooms(a)
        if let room {
            guard let s = rooms.first(where: { $0.key == room }) else { throw Odd(reply: (Data(), Self.reply(a.r.url!, 404))) }
            types = types.filter { $0 == (s.type == "movie" ? 1 : 2) || $0 == 4 && s.type == "show" }
        }
        if a.q["sortby"] == "Random" { return try await lucky(types, room, rooms, size, a) }
        var out: [[String: Any]?] = [], from = at
        // 两种一起问的（年份页、类型页）：Plex 一次只列一种。电影列完了接着列剧，位置一路往下数
        for (n, t) in types.enumerated() {
            guard let q = try await query(t, room, a) else { continue }
            let last = n == types.count - 1, b = try await list(t, room, q, a, at: from, size: size - out.count, counted: !last)
            let l = a.q["filters"] == "IsPlayed" ? b.items.filter { ($0.views ?? 0) > 0 } : b.items
            out += shape(l, but: room == nil && q.contains { $0.0 == "sort" && $0.1.contains("addedAt") } ? Set(rooms.filter(\.isHidden).map(\.key)) : [])
            from = max(0, from - (b.total ?? from + b.count))
            if out.count >= size { break }
        }
        return Self.page(out)
    }

    /// 随便一部。没说哪个库的先随便挑一个库：合在一起问，总是先列电影，还会碰上藏起来的、自己拍的。碰上空的换一个，最多三个
    private func lucky(_ types: [Int], _ room: String?, _ rooms: [PlexItem], _ size: Int, _ a: Ask) async throws -> Any? {
        // 全藏起来了的，就在里面挑
        let films = rooms.filter { !Self.isPersonal($0) }, open = films.filter { !$0.isHidden }
        let places: [(type: Int, key: String)] = room.map { r in types.map { ($0, r) } }
            ?? (open.isEmpty ? films : open).map { ($0.type == "movie" ? 1 : 2, $0.key) }.filter { types.contains($0.0) }
        for p in places.shuffled().prefix(3) {
            guard let q = try await query(p.type, p.key, a) else { continue }
            let l = try await list(p.type, p.key, q, a, at: 0, size: size, counted: false).items
            if !l.isEmpty { return Self.page(shape(l)) }
        }
        return Self.page([])
    }

    /// but：主人藏起来的库，「最新加入」里不列；位置留着，翻页才数得对
    private func shape(_ l: [PlexItem], but hidden: Set<String> = []) -> [[String: Any]?] {
        let clips = clips()
        return l.map { i in i.section.map(hidden.contains) == true ? nil : PlexShape.item(i, full: false, clips: clips) }
    }

    /// 一页。counted：要知道一共多少（接着列下一种）；不要的用 limit，服务器不用数一遍
    private func list(_ type: Int, _ room: String?, _ q: [(String, String)], _ a: Ask, at: Int, size: Int, counted: Bool) async throws -> PlexBox {
        let path = room.map { "/library/sections/\(EmbyClient.escape($0))/all" } ?? "/library/all"
        do { return try await get(path, q + (counted ? [] : [("limit", String(at + size))]), a, range: (at, size)) } catch let o as Odd where o.reply.1.statusCode == 400 {
            // 不会随便挑的：看一共多少，自己挑一个位置
            if let i = q.firstIndex(where: { $0.0 == "sort" && $0.1 == "random" }) {
                var plain = q
                plain[i].1 = "titleSort"
                let first = try await get(path, plain, a, range: (0, size)), n = first.total ?? 0
                return n > size ? try await get(path, plain, a, range: (Int.random(in: 0...(n - size)), size)) : first
            }
            // 老的服务器不认「最近添了集」这种排法
            guard let i = q.firstIndex(where: { $0.0 == "sort" && $0.1.hasPrefix("episode.") }) else { throw o }
            var plain = q
            plain[i].1 = "addedAt:desc"
            return try await get(path, plain, a, range: (at, size))
        }
    }

    /// 怎么排、筛什么。nil：要的那种类型这里没有，一部都不会有
    private func query(_ type: Int, _ room: String?, _ a: Ask) async throws -> [(String, String)]? {
        let by = a.q["sortby"]?.split(separator: ",").first.map(String.init) ?? "SortName", down = a.q["sortorder"] == "Descending" ? ":desc" : ""
        let sorts = ["DateCreated": "addedAt", "DateLastContentAdded": type == 2 ? "episode.addedAt" : "addedAt", "PremiereDate": "originallyAvailableAt",
                     "CommunityRating": "audienceRating", "DatePlayed": "lastViewedAt", "Runtime": "duration"]
        var q = [("type", String(type)), ("sort", by == "Random" ? "random" : (sorts[by] ?? "titleSort") + down), ("includeGuids", "1")]
        if a.q["isplayed"]?.lowercased() == "false" { q.append((type == 2 ? "unwatchedLeaves" : "unwatched", "1")) }
        if a.q["filters"] == "IsPlayed" { q.append(("unwatched", "0")) }
        if a.flag("is4k") { q.append((type == 2 ? "episode.resolution" : "resolution", "4k")) }
        let years = a.list("years")
        if !years.isEmpty { q.append(("year", years.joined(separator: ","))) }
        let names = a.list("genres", by: "|")
        if !names.isEmpty {
            let all = try await genreList(room, [type], a), ids = Set(all.filter { g in names.contains { $0.caseInsensitiveCompare(g.title ?? "") == .orderedSame } }.map(Self.tag))
            guard !ids.isEmpty else { return nil }
            q.append(("genre", ids.sorted().joined(separator: ",")))
        }
        // 自己拍的也写着 movie：整台一起问时会夹在里面，换成 Video 以后 EmbyClient 自己不要
        return q
    }

    /// 几部的资料。没有了的不在里面。extras：点开了一部，顺便看有没有预告片、花絮
    func metadata(_ ids: [String], full: Bool, extras: Bool = false, _ a: Ask) async throws -> [PlexItem] {
        var seen = Set<String>()
        let ids = ids.filter { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } && seen.insert($0).inserted }
        guard !ids.isEmpty else { return [] }
        var q = [("includeGuids", "1"), ("checkFiles", "0")]
        if full { q += [("includeMarkers", "1"), ("includeChapters", "1")] }
        if full, extras { q.append(("includeExtras", "1")) }
        if full, sync({ sections }) == nil { _ = try? await rooms(a) }
        return try await some("/library/metadata/" + ids.joined(separator: ","), q, a, range: ids.count > 1 ? (0, ids.count) : nil)?.items ?? []
    }

    /// 按名字找：它自己认拼错的、只记得一半的
    private func search(_ text: String, _ wanted: [String], _ a: Ask) async throws -> Any? {
        let size = min(max(1, a.q["limit"].flatMap { Int($0) } ?? 30), 50), room = a.q["parentid"]
        _ = try await rooms(a)
        var q = [("query", text), ("limit", String(size)), ("includeGuids", "1")]
        if let room { q.append(("sectionId", room)) }
        var seen = Set<String>()
        var l = (try await some("/hubs/search", q, a)?.hubs ?? []).flatMap(\.items)
            .filter { ["movie", "show"].contains($0.type) && !$0.id.isEmpty && (room == nil || $0.section == nil || $0.section == room) && seen.insert($0.id).inserted }.prefix(size).map { $0 }
        // 搜来的多半不带外部编号，认不出和片库里的是同一部：一次补齐
        let bare = l.filter { $0.number(["tmdb", "themoviedb"]) == nil || $0.section == nil }.map(\.id)
        if !bare.isEmpty {
            let more = Dictionary(try await metadata(bare, full: false, a).map { ($0.id, $0) }) { x, _ in x }
            l = l.map { more[$0.id] ?? $0 }.filter { room == nil || $0.section == room }
        }
        return Self.page(shape(l).filter { wanted.contains($0?["Type"] as? String ?? "") })
    }

    // MARK: 剧

    private func seasons(_ show: String, _ a: Ask) async throws -> Any? {
        let l = try await whole("/library/metadata/\(EmbyClient.escape(show))/children", [("excludeAllLeaves", "1"), ("includeGuids", "1")], a)
        return Self.page(l.filter { $0.type == "season" }.map { PlexShape.item($0, full: false) })
    }

    /// 给了季的编号的取那一季；给第几季的、什么都没给的，从整部剧的每一集里挑
    private func episodes(_ show: String, _ a: Ask) async throws -> Any? {
        let season = a.q["seasonid"], l = try await whole("/library/metadata/\(EmbyClient.escape(season ?? show))/\(season == nil ? "allLeaves" : "children")", [], a)
        let n = a.q["season"].flatMap { Int($0) }
        return Self.page(l.filter { $0.type == "episode" && (n == nil || $0.parentIndex == n) }.map { PlexShape.item($0, full: true) })
    }

    /// 分成几个文件的后面几段
    private func parts(_ id: String, _ a: Ask) async throws -> Any? {
        guard let i = try await metadata([PlexShape.split(id).item], full: true, a).first else { return nil }
        let n = i.media.first?.parts.count ?? 0
        return Self.page(n < 2 ? [] : (1..<n).map { PlexShape.item(i, full: true, part: $0, alone: true) })
    }

    // MARK: 接着看

    /// 「继续观看」：放到一半的，和看完一集以后的下一集（没有位置）。一轮里几个库各问一遍，服务器那边只问一次
    private func resume(_ a: Ask) async throws -> Any? {
        let size = a.q["limit"].flatMap { Int($0) } ?? 30, room = a.q["parentid"]
        let kept = sync { watching }.flatMap { Date().timeIntervalSince($0.at) < 5 ? $0.items : nil }
        var l = kept ?? []
        if kept == nil {
            if let b = try await some("/hubs/continueWatching", [("count", String(size)), ("includeGuids", "1")], a) {
                let own = b.hubs.filter { h in ["continue", "ondeck"].contains { h.id.lowercased().contains($0) } }
                l = b.hubs.isEmpty ? b.items : (own.isEmpty ? b.hubs : own).flatMap(\.items)
            }
            // 老的服务器没有这一条
            else { l = try await some("/library/onDeck", [], a, range: (0, size))?.items ?? [] }
            let got = l
            sync { watching = (Date(), got) }
        }
        var seen = Set<String>()
        let clips = clips()
        // 自己拍的不进「继续观看」
        return Self.page(l.filter { i in
            ["Movie", "Episode"].contains(PlexShape.type(i, clips: clips) ?? "") && (room == nil || i.section == nil || i.section == room) && seen.insert(i.id).inserted
        }.map { PlexShape.item($0, full: false, clips: clips) })
    }

    // MARK: 详情页上另外问的

    private func similar(_ id: String, _ a: Ask) async throws -> Any? {
        let l = try await some("/library/metadata/\(EmbyClient.escape(id))/similar", [("count", a.q["limit"] ?? "12"), ("includeGuids", "1")], a)?.items ?? []
        return Self.page(shape(l))
    }

    private func extras(_ id: String, trailers: Bool, _ a: Ask) async throws -> Any? {
        let l = try await some("/library/metadata/\(EmbyClient.escape(id))/extras", [], a)?.items ?? []
        // 网上的那些（主人没存在服务器上的）不列
        return Self.page(l.filter { ($0.subtype == "trailer") == trailers && $0.media.contains { $0.parts.contains(where: \.isOwn) } }.map { PlexShape.item($0, full: false) })
    }

    private func person(_ ids: [String], _ a: Ask) async throws -> Any? {
        guard let id = ids.first, let p = try await some("/library/people/\(EmbyClient.escape(id))", [], a)?.items.first else { return Self.page([]) }
        var o: [String: Any] = ["Id": id, "Type": "Person", "Name": p.title ?? ""]
        o["Overview"] = p.summary
        return Self.page([o])
    }

    // MARK: 登录

    /// 服务器的令牌不认了（EmbyClient.signIn）：拿账户的令牌去 plex.tv 再要一次，密码那一格存的就是它
    private func signIn(_ a: Ask) async throws -> Any? {
        guard let account = a.body["Pw"] as? String, !account.isEmpty else { throw ExternalError.signIn }
        let plex = PlexAccount(headers: (a.r.allHTTPHeaderFields ?? [:]).filter { $0.key.lowercased().hasPrefix("x-plex-") && $0.key.lowercased() != "x-plex-token" })
        defer { plex.close() }
        // 账户还在，这台服务器却不给看了：主人停止了共享
        guard let s = try await plex.servers(account).first(where: { $0.id == machine }) else { throw ExternalError.denied }
        return ["AccessToken": s.token, "User": ["Id": user, "Policy": Self.policy] as [String: Any]] as [String: Any]
    }

    // MARK: 图

    /// 「/Items/编号/Images/Primary?tag=…」：tag 里就是 Plex 的那个地址。照要的宽度请它缩好；它缩不了的取原图
    private func picture(_ t: [String], _ a: Ask) async throws -> Reply? {
        guard t.count >= 4, t[0] == "Items", t[2] == "Images", let u = a.r.url else { return nil }
        // 存在本机的老几页（ExternalPoolList）只记着有没有海报
        var from = a.q["tag"] ?? "/library/metadata/\(t[1])/thumb/1"
        // 横的画面（一集的剧照）带着记号
        let wide = from.hasSuffix(PlexShape.wide)
        if wide { from.removeLast(PlexShape.wide.count) }
        guard let key = a.r.value(forHTTPHeaderField: "X-Plex-Token") ?? own["X-Plex-Token"], from.hasPrefix("/") || from.lowercased().hasPrefix("http") else { return (Data(), Self.reply(u, 404)) }
        let logo = t[3] == "Logo", back = t[3] == "Backdrop", w = min(max(16, a.q["maxwidth"].flatMap { Int($0) } ?? 780), 3840)
        let h = logo ? w / 2 : back || wide ? w * 9 / 16 : w * 3 / 2, local = from.hasPrefix("/")
        let inner = local ? from + (from.contains("?") ? "&" : "?") + "X-Plex-Token=" + EmbyClient.escape(key) : from
        let (d, r) = try await ask("GET", "/photo/:/transcode", [("url", inner), ("width", String(w)), ("height", String(h)), ("minSize", logo ? "0" : "1"), ("upscale", "0"), ("format", logo ? "png" : "jpg"), ("quality", "90")], a)
        if local, !(200..<300).contains(r.statusCode), r.statusCode != 401, r.statusCode != 429, r.statusCode != 503 {
            let (raw, was) = try await ask("GET", from, [], a)
            return (raw, Self.picture(u, was))
        }
        return (d, Self.picture(u, r))
    }

    private static func picture(_ u: URL, _ r: HTTPURLResponse) -> HTTPURLResponse {
        var h: [String: String] = [:]
        for k in ["Content-Type", "Cache-Control", "Retry-After"] { h[k] = r.value(forHTTPHeaderField: k) }
        return HTTPURLResponse(url: u, statusCode: r.statusCode, httpVersion: "HTTP/1.1", headerFields: h) ?? r
    }
}
