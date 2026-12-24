import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 在 Plex 上放一部：先问服务器让不让（/decision，一次播放一个会话编号），再拿这个编号去取原文件、报进度。
///
/// 不在家里时，服务器的主人和看的人都没有相应的 Plex 订阅的，元数据照给、文件回 403：照实说（ExternalError.away），不绕、不反复试。
/// 服务器的主人把这一次停掉了，报进度时会带回来一句话（terminationText）：停下来，把那句话给人看（.ended）
extension PlexBridge {
    struct Play {
        /// 问过的那一句：文件说「没问过」（隔太久忘了）时照着再问一次
        var asked: [(String, String)]
        /// 前面几段一共多长、整部多长（毫秒）。分成 cd1、cd2 的，Plex 记的是整部的位置
        var before: Int64
        var length: Int64?
        var at = Date()
    }

    // MARK: 取流

    /// 回来的写法和 Emby 的 PlaybackInfo 一样
    func playback(_ id: String, _ a: Ask) async throws -> Any? {
        let (item, part) = PlexShape.split(id)
        guard let i = try await metadata([item], full: true, a).first else { return nil }
        var sources = i.media.map { PlexShape.source($0, i, part) }
        let wanted = a.body["MediaSourceId"] as? String, n = i.media.firstIndex { $0.id == wanted } ?? sources.firstIndex { $0 != nil }
        guard let n, var one = sources[n], let key = i.media[n].parts.indices.contains(part) ? i.media[n].parts[part].key : nil else { return ["MediaSources": [Any]()] }
        let parts = i.media[n].parts, before = parts.prefix(part).reduce(Int64(0)) { $0 + ($1.millis ?? 0) }
        let sid = UUID().uuidString, play = Play(asked: [], before: before, length: i.millis ?? i.media[n].millis)
        func open(_ q: [(String, String)]) { sync {
            if plays.count > 12, let old = plays.min(by: { $0.value.at < $1.value.at })?.key { plays[old] = nil }
            plays[sid] = Play(asked: q, before: play.before, length: play.length)
        } }
        let place = [("path", "/library/metadata/\(item)"), ("mediaIndex", String(n)), ("partIndex", String(part)), ("location", isHome ? "lan" : "wan"), ("X-Plex-Session-Identifier", sid)]
        one["Chapters"] = PlexShape.timeline(i)
        var direct = false, converts = false
        if a.body["EnableDirectPlay"] as? Bool != false {
            // hasMDE：放不放得了由本机看，服务器只看让不让、带宽够不够
            let q = place + [("directPlay", "1"), ("directStream", "1"), ("directStreamAudio", "1"), ("hasMDE", "1"), ("protocol", "http")]
            let v = try await decide(q, a)
            direct = v.direct
            open(q)
        }
        if !direct, a.body["EnableTranscoding"] as? Bool != false {
            // 请它转码：画面能留的留着，只换封装、转声音。字幕本机自己有，不要它烧进画面。
            // 网速撑不住的（ExternalEase）说好画面一秒最多多少千比特，超了的它才重新编码。这一项不含声音，给声音留 400
            let cap = (a.body["MaxStreamingBitrate"] as? Int).flatMap { $0 < EmbyClient.unlimited ? $0 / 1000 : nil }, small = cap.map { [("maxVideoBitrate", String(max($0 - 400, $0 * 3 / 4)))] } ?? []
            let q = place + small + [("directPlay", "0"), ("directStream", "1"), ("directStreamAudio", "1"), ("protocol", "hls"), ("subtitles", "none"), ("transcodeSessionId", UUID().uuidString),
                             ("X-Plex-Client-Profile-Name", "Generic"),
                             ("X-Plex-Client-Profile-Extra", "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&videoCodec=h264,hevc&audioCodec=eac3,ac3,aac&replace=true)")]
            converts = try await decide(q, a).converts
            if converts {
                open(q)
                one["TranscodingUrl"] = "/video/:/transcode/universal/start.m3u8?" + q.map { "\($0.0)=\(EmbyClient.escape($0.1))" }.joined(separator: "&")
            }
        }
        one["SupportsDirectPlay"] = direct; one["SupportsDirectStream"] = direct; one["SupportsTranscoding"] = converts
        if direct { one["DirectStreamUrl"] = key + (key.contains("?") ? "&" : "?") + "X-Plex-Session-Identifier=" + sid }
        sources[n] = one
        return ["MediaSources": sources.compactMap { $0 }, "PlaySessionId": sid] as [String: Any]
    }

    private func decide(_ q: [(String, String)], _ a: Ask) async throws -> (direct: Bool, converts: Bool) {
        let b: PlexBox
        do { b = try await get("/video/:/transcode/universal/decision", q, a) } catch let o as Odd {
            switch o.reply.1.statusCode {
            case 403: throw refused
            // 老的服务器不认这一问：取文件时它自己看
            case 400, 404: return (true, false)
            default: throw o
            }
        }
        if b.isEnded { throw ExternalError.ended(b.ended ?? "") }
        let part = b.items.first?.media.first { $0.isPicked }.flatMap { $0.parts.first } ?? b.items.first?.media.first?.parts.first
        // 1000 起的是行，2000 起的是不行
        return (part?.decision == "directplay" || part?.decision == nil && [b.direct, b.general].contains(1000), b.converts.map { (1000..<2000).contains($0) } ?? (part?.decision == "transcode" || part?.decision == "copy"))
    }

    /// 不让放：在外面的多半是订阅的事，在家里的是主人不许
    private var refused: ExternalError { isHome ? .refused : .away }

    /// 影片文件（ExternalHTTP.open）：没带请求头的补上，字幕换成 Plex 的地址；服务器不给时说清楚是哪一种
    func open(_ r: URLRequest, _ http: ExternalHTTP, _ start: (URLRequest) async throws -> ExternalBody) async throws -> ExternalBody {
        guard let u = r.url, http.mine(u) else { return try await start(r) }
        var r = r
        if r.value(forHTTPHeaderField: "X-Plex-Client-Identifier") == nil { for (k, v) in own { r.setValue(v, forHTTPHeaderField: k) } }
        let path = u.path.split(separator: "/").map(String.init)
        // 「/Videos/条目/版本/Subtitles/编号/0/Stream.srt」（EmbyClient.subtitles）
        if let n = path.firstIndex(of: "Subtitles"), path.count > n + 3, path.first(where: { $0 == "Videos" }) != nil, var c = URLComponents(url: u, resolvingAgainstBaseURL: true) {
            let tail = "/library/streams/\(path[n + 1])." + (path[n + 3] as NSString).pathExtension
            c.path = (c.path.range(of: "/Videos/").map { String(c.path[..<$0.lowerBound]) } ?? "") + tail
            c.query = nil
            r.url = c.url
        }
        guard u.path.contains("/library/parts/") else { return try await start(r) }
        let body = try await start(r)
        switch body.response.statusCode {
        case 403:
            body.cancel()
            throw refused
        // 带宽不够：它现在给不了原文件
        case 509:
            body.cancel()
            throw ExternalError.limited
        // 停了很久再接着放，它不记得问过了：再问一次。正在启动、维护的写着等多久，照平常等
        case 503 where body.response.value(forHTTPHeaderField: "Retry-After") == nil:
            let sid = URLComponents(url: u, resolvingAgainstBaseURL: true)?.queryItems?.first { $0.name == "X-Plex-Session-Identifier" }?.value
            guard let sid, let p = sync({ plays[sid] }), !p.asked.isEmpty else { return body }
            body.cancel()
            guard try await decide(p.asked, Ask(r: r, http: http, limit: 4 << 20)).direct else { throw ExternalError.limited }
            return try await start(r)
        default: return body
        }
    }

    // MARK: 报进度

    func report(_ event: String, _ a: Ask) async throws {
        guard let id = a.body["ItemId"] as? String else { return }
        let (item, part) = PlexShape.split(id), sid = a.body["PlaySessionId"] as? String, play = sid.flatMap { s in sync { plays[s] } }
        var before = play?.before ?? 0, length = play?.length ?? Self.long(a.body["RunTimeTicks"]).map { $0 / 10_000 }
        // 下载好的、重开过 App 的：没有这一次的记录，分段的得问一声前面有多长
        if play == nil, part > 0, let p = try await metadata([item], full: false, a).first {
            before = p.media.first?.parts.prefix(part).reduce(0) { $0 + ($1.millis ?? 0) } ?? 0
            length = p.millis ?? length
        }
        let state = event == "Stopped" ? "stopped" : a.body["IsPaused"] as? Bool == true ? "paused" : "playing"
        var q = [("ratingKey", item), ("key", "/library/metadata/\(item)"), ("state", state)]
        // 刚打开、还没跳到上次的位置：不写位置，写 0 会把服务器上记着的冲掉
        if let t = Self.long(a.body["PositionTicks"]).map({ $0 / 10_000 }), t >= 1000 { q.append(("time", String(before + t))) }
        if let length { q.append(("duration", String(length))) }
        if let sid { q.append(("X-Plex-Session-Identifier", sid)) }
        let d = try await say("POST", "/:/timeline", q, a)
        // 说了停，问过的那一句也留着：关了马上又点开、放完了拖回去重看的，还是这一份，要照着再问一次（open 里的 503）
        if event != "Stopped", let b: PlexBox = try? EmbyClient.decode(d), b.isEnded { throw ExternalError.ended(b.ended ?? "") }
    }

    private static func long(_ v: Any?) -> Int64? { (v as? NSNumber)?.int64Value ?? (v as? String).flatMap { Int64($0) } }

    // MARK: 没网时看的，补上

    /// 一条：停在哪儿、什么时候看的
    func late(_ id: String, ticks: Any?, date: String?, _ length: Int64?, _ a: Ask) async throws {
        let (item, _) = PlexShape.split(id)
        guard let t = Self.long(ticks).map({ $0 / 10_000 }) else { return }
        var length = length
        if length == nil { length = try await metadata([item], full: false, a).first?.millis }
        var q = [("ratingKey", item), ("key", "/library/metadata/\(item)"), ("state", "stopped"), ("time", String(t)), ("offline", "1")]
        if let length { q.append(("duration", String(length))) }
        if let at = date.flatMap({ ISO8601DateFormatter().date(from: $0) }) { q.append(("updated", String(Int(at.timeIntervalSince1970)))) }
        try await say("POST", "/:/timeline", q, a)
    }

    /// 一批。正文是个数组，answer 只认字典：这里自己读
    func settle(_ a: Ask) async throws {
        let l = a.r.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]] ?? []
        let known = Dictionary(try await metadata(l.compactMap { $0["ItemId"] as? String }, full: false, a).map { ($0.id, $0.millis) }) { x, _ in x }
        for one in l {
            guard let id = one["ItemId"] as? String, let length = known[PlexShape.split(id).item] else { continue }          // 没有了的不补
            try await late(id, ticks: one["PositionTicks"], date: one["Date"] as? String, length, a)
        }
    }
}
