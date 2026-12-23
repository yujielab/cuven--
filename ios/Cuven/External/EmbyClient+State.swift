import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 观看状态和服务器互通：服务器上记着的看到哪儿、看完没有，读回来和本机的并（ExternalMerge），没报上去的补上（ExternalLate）。
/// 什么时候去问、记在哪儿在 ExternalStore+State。
///
/// 服务器的 LastPlayedDate 是**开始放**的时间，放着、停下都不变；本机的 updated 是停下来的时间，两个不能直接比
struct ExternalMark: Equatable, Sendable {
    var item: String
    var movie: Bool
    /// 秒
    var position: Double = 0
    var duration: Double?
    var played = false
    /// 上一次开始放是什么时候（本机的钟）。「下一集」没有
    var at: Double?
    /// at 说的是最近一次停在哪儿的时间，不是开始放的（Plex 一边放一边改它）
    var isLast = false
    var show: String?, season: Int?, seasonKey: String?, episode: Int?, name: String?
    /// 什么时候进的库（本机的钟）
    var added: Double?
}

extension ExternalMark {
    fileprivate init?(_ i: EmbyItem, ahead: Double) {
        // Jellyfin 10.8 上一部片不当头的那个版本写的是 Video
        guard i.type == "Movie" || i.type == "Episode" || i.type == "Video" else { return nil }
        self.init(item: i.id, movie: i.type != "Episode", position: i.state?.position ?? 0, duration: i.ticks.flatMap { $0 > 0 ? Double($0) / 1e7 : nil }, played: i.state?.played ?? false,
                  at: Self.time(i.state?.at).map { $0 - ahead }, show: i.series, season: i.parentNumber, seasonKey: i.season, episode: i.number, name: i.name,
                  added: Self.time(EmbyClient.date(i.created)).map { $0 - ahead })
    }

    static func time(_ iso: String?) -> Double? { iso.flatMap { ISO8601DateFormatter().date(from: $0)?.timeIntervalSince1970 } }
}

/// 问回来的一批
struct ExternalMarkList: Sendable {
    var list: [ExternalMark] = []
    /// 全在这儿了（没被条数截断）
    var whole = true
    /// 服务器的钟快几秒
    var ahead: Double = 0
}

/// 没报上去的一次（没有网、放的是下载好的、令牌作废了）：每个条目只留最后一条
struct ExternalLate: Codable, Equatable, Sendable {
    var item: String
    /// 本机的哪一份（ext:…）
    var path: String
    var position: Double
    var length: Double?
    /// 这一次是什么时候开始放的：和服务器的 LastPlayedDate 比的是它
    var began: Double
    /// 什么时候记下的
    var saved: Double

    /// 开始的时间差这么多秒以内的算同一次。报「开始放」的那一下最慢要等 15 秒才算没成
    static let same: Double = 20

    /// 现在还要不要补、补到哪儿。m：服务器上现在记着的；e：本机现在记着的
    func settled(_ m: ExternalMark, _ e: WatchEntry?) -> ExternalLate? {
        let at = m.at ?? 0
        if at > (m.isLast ? saved : began) + Self.same { return nil }          // 服务器上更新
        var l = self
        if let e, e.queued != true, e.updated.timeIntervalSince1970 >= saved - 1 {
            // 中间断了一下、后来又报得上去的：记下的那个位置已经旧了
            l.position = e.position
            if e.duration > 0 { l.length = e.duration }
        } else if at >= began - Self.same, m.played || m.position >= position { return nil }          // 后来报上去了
        return l
    }

    var isWhole: Bool { length.map { $0 > 0 && position / $0 >= 0.9 } ?? false }
}

extension EmbyClient {
    /// 要 LastPlayedDate 得点名（4.8 起；4.7、Jellyfin 本来就给）
    private static let asks = [("Fields", "UserDataLastPlayedDate,DateCreated"), ("EnableUserData", "true"), ("EnableImages", "false"), ("EnableTotalRecordCount", "false")]

    private func marks(_ path: String, _ q: [(String, String)], limit: Int? = nil) async throws -> ExternalMarkList {
        let (d, r) = try await reply("GET", path, q + Self.asks)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        // 这个头只到秒：差几秒的不当真
        let off = r.value(forHTTPHeaderField: "Date").flatMap { f.date(from: $0) }?.timeIntervalSinceNow ?? 0, ahead = abs(off) > 5 ? off : 0
        let p: EmbyPage = try Self.decode(d)
        var list = p.items.compactMap { ExternalMark($0, ahead: ahead) }
        if kind == .plex { for i in list.indices { list[i].isLast = true } }
        return ExternalMarkList(list: list, whole: limit.map { p.count < $0 } ?? true, ahead: ahead)
    }

    /// 「继续观看」：放到一半的，和看完一集以后的下一集。Emby 一个请求就全；Jellyfin 的下一集要另问一句
    func resuming(in root: String?, limit: Int) async throws -> ExternalMarkList {
        let u = try account(), within = root.map { [("ParentId", $0)] } ?? []
        var out = try await marks("/Users/\(u)/Items/Resume", [("MediaTypes", "Video"), ("IncludeItemTypes", "Movie,Episode"), ("Limit", String(limit))] + within, limit: limit)
        // Jellyfin 10.8 把同一部片、同一集别的版本也列出来，位置是 0；Emby 位置是 0 的集才是「下一集」
        out.list.removeAll { $0.position <= 0 && ($0.movie || kind == .jellyfin) }
        guard kind == .jellyfin else { return out }
        let next = try await upNext(within, limit)
        out.list += next.list
        out.whole = out.whole && next.whole
        return out
    }

    private func upNext(_ within: [(String, String)], _ limit: Int) async throws -> ExternalMarkList {
        var next = try await marks("/Shows/NextUp", [("UserId", userId ?? ""), ("Limit", String(limit)), ("EnableResumable", "false"), ("DisableFirstEpisode", "true")] + within, limit: limit)
        // 点开过、没看完过一集的剧，Jellyfin 给的是第 1 集：不算「下一集」
        next.list.removeAll { $0.position > 0 || ($0.season ?? 1) <= 1 && ($0.episode ?? 0) <= 1 }
        return next
    }

    /// 只要「下一集」：在后台看一眼用，哪一种都是一个请求
    func upNext(_ limit: Int, in root: String? = nil) async throws -> [ExternalMark] {
        try await (kind == .jellyfin ? upNext(root.map { [("ParentId", $0)] } ?? [], limit) : resuming(in: root, limit: limit)).list.filter { !$0.movie && $0.position <= 0 }
    }

    /// 每部剧最近看完的是哪一集：「下一集」自己没有时间。show：只问这一部
    func lately(_ limit: Int, show: String? = nil) async throws -> [String: ExternalMark] {
        let l = try await marks("/Users/\(try account())/Items", [("Recursive", "true"), ("IncludeItemTypes", "Episode"), ("Filters", "IsPlayed"), ("SortBy", "DatePlayed"), ("SortOrder", "Descending"), ("Limit", String(limit))]
                                + (show.map { [("ParentId", $0)] } ?? []))
        // 一样新的（一整季一起标成已看）算后面那一集
        func order(_ m: ExternalMark) -> (Double, Int, Int) { (m.at ?? 0, m.season ?? 0, m.episode ?? 0) }
        return Dictionary(l.list.compactMap { m in m.at == nil ? nil : m.show.map { ($0, m) } }) { order($0) >= order($1) ? $0 : $1 }
    }

    /// 这几条在服务器上记着的（最多 100 条）
    func marks(of ids: [String]) async throws -> ExternalMarkList {
        guard !ids.isEmpty else { return ExternalMarkList() }
        let asked = Array(ids.prefix(100)), want = Set(asked), u = try account()
        var out = try await marks("/Users/\(u)/Items", [("Recursive", "true"), ("Ids", asked.joined(separator: ",")), ("IncludeItemTypes", kind == .jellyfin ? "Movie,Episode,Video" : "Movie,Episode"),
                                                        ("GroupItemsIntoCollections", "false")])
        guard kind != .jellyfin, out.list.contains(where: { !want.contains($0.item) }) else { return out }
        // 仿 Emby 接口的有的不认 Ids，回的是不相干的一批：只要问的那几条，没回来的挨个取。当成没有的话，没网时看的就补不回去了
        out.list.removeAll { !want.contains($0.item) }
        let got = Set(out.list.map(\.item))
        for id in asked where !got.contains(id) {
            if let i = try await single(id), let m = ExternalMark(i, ahead: out.ahead) { out.list.append(m) }
        }
        return out
    }

    /// 没报上去的补上。先看过服务器上的再来（settled）：这几个接口都不比时间，早的会盖掉晚的。
    /// known：服务器知道片长的那几条
    func late(_ list: [ExternalLate], known: Set<String>, server: String, ahead: Double) async throws {
        func date(_ l: ExternalLate) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: (kind == .plex ? l.saved : l.began) + ahead)) }
        // 有片长的，Emby 一个请求补 20 条，算不算看完由服务器自己定；没有片长的这么补会变成已看
        let whole = kind == .jellyfin ? [] : list.filter { known.contains($0.item) }
        for i in stride(from: 0, to: whole.count, by: 20) {
            try await sync(whole[i..<min(i + 20, whole.count)].map { l in
                ["ServerId": server, "UserId": userId ?? "", "ItemId": l.item, "Type": "PlayedItem", "Date": date(l), "PositionTicks": Int64(l.position * 1e7)]
            })
        }
        for l in list where !whole.contains(l) {
            if l.isWhole { try await play(l.item, true, at: l.began + ahead); continue }
            let ticks = Int64(l.position * 1e7)
            do {
                try await call("POST", "/Users/\(try account())/Items/\(Self.escape(l.item))/UserData", body: ["PlaybackPositionTicks": ticks, "LastPlayedDate": date(l)])
            } catch ExternalError.notFound where kind == .jellyfin {
                // 10.8 没有这一条：补一条「停了」。它不知道片长的不补，会变成已看
                if known.contains(l.item) { try await call("POST", "/Sessions/Playing/Stopped", body: ["ItemId": l.item, "PositionTicks": ticks]) }
            }
        }
    }

    /// 正文是个数组，call 只收字典：这里自己发
    private func sync(_ actions: [[String: Any]]) async throws {
        guard let u = URL(string: base + "/Sync/OfflineActions") else { throw ExternalError.badAddress }
        var r = URLRequest(url: u, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: actions)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, res) = try await transport.send(r, limit: Self.small)
        if let e = Self.problem(res.statusCode) { throw e }
    }

    /// 从「继续观看」里拿掉，位置留着；再放就回来。Jellyfin 没有这一条（.notFound）：只在本机拿掉
    func hide(_ item: String) async throws { try await call("POST", "/Users/\(try account())/Items/\(Self.escape(item))/HideFromResume", [("Hide", "true")]) }

    /// 标为已看 / 未看。条目可以是一集、一季、整部剧。标成未看会清掉位置和次数
    func play(_ item: String, _ on: Bool, at: Double) async throws {
        let path = "/Users/\(try account())/PlayedItems/\(Self.escape(item))"
        guard on else { try await call("DELETE", path); return }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMddHHmmss"                             // 写成 ISO 的，Emby 回 500
        try await call("POST", path, [("DatePlayed", f.string(from: Date(timeIntervalSince1970: at)))])
    }

    func favorite(_ item: String, _ on: Bool) async throws { try await call(on ? "POST" : "DELETE", "/Users/\(try account())/FavoriteItems/\(Self.escape(item))") }
}

// MARK: - 两边怎么并

/// 一轮怎么并。纯逻辑（tests/emby/offline.swift）。
/// 本机没有待补的听服务器；有的拿「开始放」的时间比。位置大于 0 优先于已看（重看一部看过的，两样都有）
struct ExternalMerge: Equatable {
    var put: [WatchEntry] = []
    var drop: [String] = []
    /// 本机有、列表里没有，还得问问服务器记着什么的：条目 → 路径
    var doubt: [String: String] = [:]
    /// 服务器上更新、不用补了的（条目）
    var stale: [String] = []

    /// 本机停下的时间比服务器上开始的时间晚这么多：不是同一次，那一次服务器不知道（以前没报上去、别的设备经 Cuven 云端来的）
    static let apart: Double = 12 * 3600
    /// 刚停下的：「停了」那一条可能还在路上
    static let fresh: Double = 60

    /// have：本机这台服务器的；late：待补的（路径 →）；shown：上一轮列表里有的（条目 → 路径）；dates：每部剧最近看完一集的时间；
    /// gone：在这台设备上拿掉的（条目 → 什么时候）；since：上一轮是什么时候；make：换成本机的一条（路径沿用本机已有的）；
    /// split：分成几个文件的影片（CD1、CD2）的路径。服务器只按文件记，放完 CD1 就把整部记成已看；本机按整部记：没列出来不说明看完了
    static func rows(_ rows: [ExternalMark], whole: Bool, have: [WatchEntry], late: [String: ExternalLate] = [:], shown: [String: String] = [:], dates: [String: Double] = [:],
                     gone: [String: Double] = [:], split: Set<String> = [], since: Double = 0, now: Double, make: (ExternalMark) -> WatchEntry?) -> ExternalMerge {
        var out = ExternalMerge(), seen = Set<String>(), above = now
        let mine = Dictionary(have.map { ($0.path, $0) }) { a, _ in a }
        /// 每部剧看到一半的那一集是什么时候开始放的
        let half = Dictionary(rows.compactMap { r in r.position > 0 ? r.show.flatMap { s in r.at.map { (s, $0) } } : nil }) { max($0, $1) }
        for r in rows {
            if let a = r.at, r.position > 0 { above = min(above, a) }
            guard var e = make(r), seen.insert(e.path).inserted else { continue }
            let next = r.position <= 0, old = mine[e.path], l = late[e.path]
            // 没有时间的「下一集」：看完上一集的时候；问不到的排在列表里它前面那条的后面。
            // 上一集是在这台设备上看完的：本机记的是停下的时间，比服务器的晚。不接在它后面，这部剧还是停在看完的那一集，列不出来
            let known = !next ? nil : [r.show.flatMap { dates[$0] }.map { max($0, r.at ?? 0) }, ended(before: e, have)].compactMap { $0 }.max()
            let at = next ? known.map { $0 + 0.001 } ?? above - 0.001 : r.at ?? above - 0.001
            // 拿掉以后没有再放过的
            if let g = gone[r.item], next || at <= g { continue }
            let was = old?.updated.timeIntervalSince1970 ?? 0
            if next {
                // 重看一集看过的，Jellyfin 既给看到一半的这一集，又给它的下一集：正看着的在前
                if let s = r.show, let a = half[s], (dates[s] ?? 0) <= a + 5 { continue }
                // 已经排着的（上一集后来又看完一遍的，跟着挪）、本机后来放过的
                if l != nil || old.map({ $0.position <= 0 ? $0.hidden == true || (known ?? 0) <= was : was > at + 5 }) == true { continue }
            } else {
                if let l {
                    guard at > (r.isLast ? l.saved : l.began) + ExternalLate.same else { continue }          // 本机更新、或者就是这一次：等着补
                    out.stale.append(l.item)
                }
                if let old {
                    if was - at > apart || l == nil && was > at && now - was < fresh { continue }
                    // 位置差不多的不动：一个记的是停下的时间，一个是开始的时间，换过去先后会乱跳
                    if old.hidden != true, abs(old.position - e.position) < 15, old.duration > 0 { continue }
                    if split.contains(e.path) { e.duration = max(e.duration, old.duration) }          // 服务器给的只是头一段的片长
                }
            }
            e.updated = Date(timeIntervalSince1970: at)
            out.put.append(e)
        }
        // 本机有、列表里没有的：上一轮还在列表里的，或者上一轮以后才放的（问过一次就不再问）
        let known = Dictionary(shown.map { ($0.value, $0.key) }) { a, _ in a }
        for e in have where !seen.contains(e.path) && late[e.path] == nil && !split.contains(e.path) && !(e.seriesPath != nil && e.fraction >= 0.95) {
            guard let key = ExternalPath.split(e.path)?.rest, out.doubt.count < 100 else { continue }
            if let i = known[e.path] { out.doubt[i] = e.path } else if whole, e.updated.timeIntervalSince1970 > since { out.doubt[String(key.prefix { $0 != "~" })] = e.path }
        }
        return out
    }

    /// 这一季里最近看的就是 e 前面看完的一集：什么时候停下的
    private static func ended(before e: WatchEntry, _ have: [WatchEntry]) -> Double? {
        guard let n = e.episode, let last = have.filter({ $0.seriesPath == e.seriesPath && $0.path != e.path }).max(by: { $0.updated < $1.updated }),
              last.fraction >= 0.95, last.hidden != true, (last.episode ?? .max) < n else { return nil }
        return last.updated.timeIntervalSince1970
    }

    /// 问回来的：看完了的、在别处清掉、拿掉了的。没进过列表的不当成「被拿掉」：那个库可能设成了不在首页显示
    static func answers(_ marks: [ExternalMark], doubt: [String: String], have: [String: WatchEntry], shown: [String: String], whole: Bool) -> ExternalMerge {
        var out = ExternalMerge()
        let got = Dictionary(marks.map { ($0.item, $0) }) { a, _ in a }
        for (item, path) in doubt.sorted(by: { $0.key < $1.key }) {
            guard var e = have[path], let m = got[item] else { continue }          // 没回来的不动
            let listed = shown[item] != nil, was = e.updated.timeIntervalSince1970
            if m.played, m.position <= 0 {
                guard listed || (m.at ?? 0) >= was - apart else { continue }
                if e.seriesPath == nil { out.drop.append(path); continue }
                e.position = max(e.duration, m.duration ?? 0, 1)
                e.duration = e.position
                e.queued = nil
                e.updated = Date(timeIntervalSince1970: m.at ?? was)
                out.put.append(e)
            } else if !listed { continue } else if m.position <= 0, e.position > 30 {
                out.drop.append(path)                                               // 在别处标成没看了
            } else if whole, e.hidden != true {
                e.hidden = true                                                     // 位置还在：在别处从「继续观看」拿掉了
                if m.position > 0 { e.position = m.position }
                out.put.append(e)
            }
        }
        return out
    }
}
