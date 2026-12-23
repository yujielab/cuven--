import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 本机代理 /e/<令牌>/ 后面接的是什么：在本机换封装的（ExternalReel），或者服务器转码的（ExternalRelay）
protocol ReelService: AnyObject, Sendable {
    /// rel：/e/<令牌>/ 后面那一截；query：问号后面的原样（没有是 nil）
    func respond(_ rel: String, query: String?, _ reply: ReelReply) async
    func close() async
}

/// 服务器（Emby / Jellyfin）转码出来的 HLS，经本机转一手：播放器认不了自签的证书，也不会照用户点过的「信任」走。
/// 列表里的地址换成本机的（/e/<令牌>/h/<服务器上的路径>），分段原样转；字幕取回来在本机切成段（x0.m3u8、x0/12.vtt）加进主列表
final class ExternalRelay: ReelService, @unchecked Sendable {
    private let http: ExternalHTTP
    private let master: URL
    private let headers: [String: String]
    /// 「https://nas.example.com:8920」：同一个来源的才经本机
    private let origin: String
    private let mount: String
    private let single: Bool
    private let subtitles: [ExternalReel.Sidecar]
    private let duration: Double?

    private let lock = NSLock()
    /// 列表里写过的地址（h/…）。只转这些：隔空播放时局域网里也连得上，拿到令牌的不能借用户的登录去问他的服务器别的事
    private var listed = Set<String>()
    private var cues: [Int: Task<[RemuxCue], Never>] = [:]
    /// 每个 TS 分段从影片的哪一秒起（列表里看来的）
    private var starts: [String: Double] = [:]
    /// 影片的 0 秒对着画面时间戳的哪儿（90 kHz）：fMP4 是 0；TS 要看分段里写的（Emby 从 10 秒起）。exact：从第一段看来的
    private var clock: (at: Int, exact: Bool)?
    /// fMP4 的分段：跳着看以后服务器写的时间不对，改回影片里的
    private let fragments = EmbyFragments()
    /// 那头是 Emby
    private let emby: Bool
    /// 要一段，这么多秒还没有回应就再要一次（测试里调小）
    var patience = 20.0

    /// single：主列表里只留第一档（原样转出来的那一档）。后面几档是给放不了 HDR 的设备的，带宽写得和第一档一样；
    /// 播放器要是挑中了它们，服务器得把整部重新编码一遍
    init(http: ExternalHTTP, master: URL, headers: [String: String], token: String, single: Bool,
         subtitles: [ExternalReel.Sidecar] = [], duration: Double? = nil) {
        self.http = http
        self.master = master
        self.headers = headers
        self.single = single
        self.subtitles = subtitles
        self.duration = duration
        emby = headers["X-Emby-Authorization"] != nil
        origin = Self.origin(master)
        mount = "/e/\(token)/h"
    }

    static func origin(_ u: URL) -> String {
        "\((u.scheme ?? "").lowercased())://\((u.host ?? "").lowercased())" + (u.port.map { ":\($0)" } ?? "")
    }

    func close() async { for t in sync({ Array(cues.values) }) { t.cancel() } }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func respond(_ rel: String, query: String?, _ reply: ReelReply) async {
        if rel.hasPrefix("x") { return await text(rel, reply) }
        let url: URL?
        if rel == "master.m3u8" { url = master }
        else if rel.hasPrefix("h/"), sync({ listed.contains(rel) }) { url = URL(string: origin + rel.dropFirst(1) + (query.map { "?" + $0 } ?? "")) }
        else { url = nil }
        guard let url else { return await refuse(404, reply) }
        var began = false
        do {
            if let kept = fragments.header(url) { return try await ExternalReel.send(kept, "video/mp4", reply) }
            let list = url.path.lowercased().hasSuffix(".m3u8")
            // 刚开始转码，第一段常常要等上好一会儿（NAS 上十几二十秒）
            var req = request(url, timeout: 75)
            if !list, let r = reply.range, !fragments.whole(url) { req.setValue(r, forHTTPHeaderField: "Range") }
            await fragments.turn(url)
            defer { fragments.done(url) }
            var body = try await emby && !list ? open(req, again: patience) : http.open(req)
            defer { body.cancel() }
            // 老的 Emby（4.7）转到片尾，最后一段刚开始写就去要，回的是空的：等一下再要
            var tries = 0
            while emby, !list, tries < 60, body.response.statusCode == 200, body.response.value(forHTTPHeaderField: "Content-Length") == "0" {
                tries += 1
                body.cancel()
                try await Task.sleep(nanoseconds: 500_000_000)
                body = try await open(req, again: patience)
            }
            let code = body.response.statusCode
            guard (200...299).contains(code) else { return await refuse(code == 404 ? 404 : (code >= 500 ? 503 : 502), reply) }
            if list {
                var data = Data()
                while let d = try await body.next() {
                    data.append(d)
                    guard data.count <= 8 << 20 else { throw ExternalError.badResponse }
                }
                var text = String(decoding: data, as: UTF8.self)
                if rel != "master.m3u8" { text = fragments.list(text, at: body.url ?? url) } else if single { text = Self.first(text) }
                text = rewrite(text, at: body.url ?? url)
                if rel == "master.m3u8" { text = add(text) } else { note(text) }
                let out = Data(text.utf8)
                began = true
                try await reply.begin(200, type: "application/vnd.apple.mpegurl", length: Int64(out.count), extra: "")
                try await reply.write(out)
                return await reply.finish()
            }
            let type = body.response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            // 压缩过的（有的反向代理什么都压）：收到的是解开以后的，长度对不上，按不知道长度发
            let packed = !["", "identity"].contains((body.response.value(forHTTPHeaderField: "Content-Encoding") ?? "").lowercased())
            let length = packed ? nil : body.response.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
            let part = body.response.value(forHTTPHeaderField: "Content-Range").map { "Content-Range: \($0)\r\n" } ?? ""
            began = true
            try await reply.begin(code == 206 ? 206 : 200, type: type, length: length, extra: part)
            if !reply.headOnly {
                var probe = subtitles.isEmpty ? nil : Data()
                let filter = code == 200 ? fragments.filter(url) { [http] u in
                    let (d, r) = try await http.send(self.request(u, timeout: 10), limit: 1 << 20)
                    guard r.statusCode == 200 else { throw ExternalError.badResponse }
                    return d
                } : nil
                while var d = try await body.next() {
                    if probe != nil {
                        probe?.append(d)
                        if learn(probe ?? d, url) || probe?.count ?? 0 > 512 << 10 { probe = nil }
                    }
                    if let filter { d = await filter.feed(d) }
                    if !d.isEmpty { try await reply.write(d) }
                }
                if let rest = filter?.finish(), !rest.isEmpty { try await reply.write(rest) }
            }
            await reply.finish()
        } catch {
            if began { reply.abort() } else { await refuse((error as? ExternalError) == .notFound ? 404 : 503, reply) }
        }
    }

    /// 跳的那一下，Emby 的 ffmpeg 要是刚好写完退出，那一次请求它就永远不回：等一会儿还没有回应，收掉再要一次就有了。
    /// Jellyfin 没有这个毛病，而且头一段还没写出来就再要的话，它会把 ffmpeg 重起一遍，慢的机器上越催越慢
    private func open(_ req: URLRequest, again seconds: Double) async throws -> ExternalBody {
        let ask = Task { [http] in try await http.open(req) }
        let clock = Task { if (try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))) != nil { ask.cancel() } }
        defer { clock.cancel() }
        do {
            return try await withTaskCancellationHandler { try await ask.value } onCancel: { ask.cancel() }
        } catch {
            guard ask.isCancelled, !Task.isCancelled else { throw error }
            return try await http.open(req)
        }
    }

    private func request(_ url: URL, timeout: Double) -> URLRequest {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.timeoutInterval = timeout
        return r
    }

    private func refuse(_ code: Int, _ reply: ReelReply) async {
        try? await reply.begin(code, type: "", length: 0, extra: "")
        await reply.finish()
    }

    // MARK: 字幕

    /// 一段多少秒
    private static let step = 30.0

    /// 主列表里的字幕换成我们的（服务器自己列的那些时间常常对不上，名字也是英文的）
    private func add(_ text: String) -> String {
        guard !subtitles.isEmpty else { return text }
        var list = ExternalReel.listed(subtitles)
        if let i = ExternalReel.shown(list, own: 0) {
            list[i].isDefault = true
            // 先去取着：等播放器来要时多半已经有了
            _ = load(i)
        }
        var out: [String] = [], added = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=SUBTITLES") { continue }
            guard line.hasPrefix("#EXT-X-STREAM-INF:") else { out.append(line); continue }
            if !added { out += RemuxPlaylist.media(list) }
            added = true
            out.append(line.replacingOccurrences(of: ",SUBTITLES=\"[^\"]*\"", with: "", options: .regularExpression) + ",SUBTITLES=\"sub\"")
        }
        return out.joined(separator: "\n")
    }

    /// 分段列表：记下每一段从哪一秒起
    private func note(_ text: String) {
        guard !subtitles.isEmpty else { return }
        var at = 0.0, length = 0.0, found: [String: Double] = [:], mapped = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("#EXT-X-MAP") { mapped = true }
            if line.hasPrefix("#EXTINF:") { length = Double(line.dropFirst(8).prefix { $0 != "," }) ?? 0 }
            if line.isEmpty || line.hasPrefix("#") { continue }
            found[Self.path(line)] = at
            at += length
        }
        sync {
            if mapped { clock = (0, true) } else { starts.merge(found) { $1 } }
        }
    }

    private static func path(_ s: String) -> String { String(s.prefix { $0 != "?" }) }

    /// 看一眼 TS 分段的时间戳。看出来了（或者用不着看）：true
    private func learn(_ data: Data, _ url: URL) -> Bool {
        let known = sync { (clock, starts[mount + (URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path)]) }
        guard known.0?.exact != true, let start = known.1 else { return true }
        guard let pts = Self.stamp(data) else { return false }
        // 服务器切的地方和它列表里写的差一两秒是常事，只有第一段说得准。别的段看着像从 10 秒起的（Emby）就按 10 秒
        let at = pts - Int(start * 90_000), usual = 900_000
        sync { if start == 0 || clock == nil { clock = (start > 0 && abs(at - usual) < 540_000 ? usual : at, start == 0) } }
        return true
    }

    /// TS 里第一帧画面的时间戳；前面这些里还没有就是 nil
    static func stamp(_ data: Data) -> Int? {
        let b = [UInt8](data)
        guard let first = b.indices.prefix(188).first(where: { b[$0] == 0x47 && $0 + 188 < b.count && b[$0 + 188] == 0x47 }) else { return nil }
        for p in stride(from: first, through: b.count - 188, by: 188) where b[p] == 0x47 && b[p + 1] & 0x40 != 0 && b[p + 3] & 0x10 != 0 {
            let q = p + 4 + (b[p + 3] & 0x20 != 0 ? 1 + Int(b[p + 4]) : 0)
            guard q + 14 <= p + 188, b[q] == 0, b[q + 1] == 0, b[q + 2] == 1, b[q + 3] & 0xF0 == 0xE0, b[q + 7] & 0x80 != 0 else { continue }
            let t = b[(q + 9)..<(q + 14)].map(Int.init)
            return (t[0] >> 1 & 7) << 30 | t[1] << 22 | (t[2] >> 1) << 15 | t[3] << 7 | t[4] >> 1
        }
        return nil
    }

    private func load(_ j: Int) -> Task<[RemuxCue], Never> {
        if let ready = subtitles[j].cues { return Task { ready } }
        return sync {
            if let t = cues[j] { return t }
            let s = subtitles[j], http = http, duration = duration ?? 0
            let t = Task { await ExternalReel.cues(s, http: http, duration: duration) }
            cues[j] = t
            return t
        }
    }

    /// x0.m3u8、x0/12.vtt
    private func text(_ rel: String, _ reply: ReelReply) async {
        let parts = rel.dropFirst().split(separator: "/").map(String.init)
        guard let j = parts.first.flatMap({ Int($0.replacingOccurrences(of: ".m3u8", with: "")) }), subtitles.indices.contains(j) else { return await refuse(404, reply) }
        do {
            if parts.count == 1 {
                // 不知道片子多长时，按最后一句
                var end = duration ?? 0
                if end <= 0 { end = await load(j).value.map(\.end).max().map { $0 + 60 } ?? 6 * 3600 }
                let n = max(1, Int((end / Self.step).rounded(.up)))
                let list = (0..<n).map { k in "#EXTINF:\(String(format: "%.3f", min(Self.step, max(0.1, end - Double(k) * Self.step)))),\nx\(j)/\(k).vtt" }
                let out = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(Int(Self.step))\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n" + list.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
                return try await ExternalReel.send(Data(out.utf8), "application/vnd.apple.mpegurl", reply)
            }
            guard parts.count == 2, let k = Int(parts[1].replacingOccurrences(of: ".vtt", with: "")), k >= 0 else { return await refuse(404, reply) }
            let from = Double(k) * Self.step, (list, at) = await ready(j)
            try await ExternalReel.send(RemuxSubtitles.vtt(list.filter { $0.start < from + Self.step && $0.end > from }, clock: at), "text/vtt", reply)
        } catch { reply.abort() }
    }

    /// 字幕取回来了、画面的时间也看出来了。最多等 10 秒：等不到这一段就先没有字幕，不把画面也拖住
    private func ready(_ j: Int) async -> ([RemuxCue], Int) {
        let job = load(j), box = CueBox()
        let watch = Task { box.set(await job.value) }
        defer { watch.cancel() }
        let until = Date().addingTimeInterval(subtitles[j].fetch == nil ? 10 : 5)
        while Date() < until, !Task.isCancelled {
            if let list = box.list, let c = sync({ clock }) {
                // 没取到的下次再试（在线找来的它自己试过几遍了）
                if list.isEmpty, subtitles[j].fetch == nil { sync { cues[j] = nil } }
                return (list, c.at)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return (box.list ?? [], sync { clock }?.at ?? 900_000)
    }

    private final class CueBox: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [RemuxCue]?
        var list: [RemuxCue]? { lock.lock(); defer { lock.unlock() }; return got }
        func set(_ l: [RemuxCue]) { lock.lock(); got = l; lock.unlock() }
    }

    // MARK: 列表

    /// 主列表只留第一个 #EXT-X-STREAM-INF 和它的地址
    static func first(_ text: String) -> String {
        var seen = 0, skip = false
        return text.components(separatedBy: "\n").filter { line in
            if line.hasPrefix("#EXT-X-STREAM-INF") { seen += 1; skip = seen > 1; return !skip }
            if line.hasPrefix("#") { return !(seen > 1 && line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF")) }
            let keep = !skip || line.trimmingCharacters(in: .whitespaces).isEmpty
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { skip = false }
            return keep
        }.joined(separator: "\n")
    }

    /// 列表里的每个地址：同一台服务器的换成本机的，别处的写成完整地址
    func rewrite(_ text: String, at base: URL) -> String {
        var found = Set<String>()
        func local(_ s: String) -> String {
            guard let u = URL(string: s, relativeTo: base)?.absoluteURL else { return s }
            guard Self.origin(u) == origin else { return u.absoluteString }
            let c = URLComponents(url: u, resolvingAgainstBaseURL: true)
            // 令牌在请求头里带着，地址里的去掉：播放器会把地址记进它自己的访问日志
            let query = c?.percentEncodedQuery?.split(separator: "&").filter { p in
                let name = p.prefix { $0 != "=" }.lowercased()
                return name != "apikey" && name != "api_key"
            }.joined(separator: "&") ?? ""
            let path = c?.percentEncodedPath ?? u.path
            found.insert("h" + path)
            return mount + path + (query.isEmpty ? "" : "?" + query)
        }
        let out = text.components(separatedBy: "\n").map { raw -> String in
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.isEmpty { return line }
            guard line.hasPrefix("#") else { return local(line) }
            guard let r = line.range(of: "URI=\"") else { return line }
            guard let e = line[r.upperBound...].firstIndex(of: "\"") else { return line }
            return line[..<r.upperBound] + local(String(line[r.upperBound..<e])) + line[e...]
        }.joined(separator: "\n")
        sync { listed.formUnion(found) }
        return out
    }
}
