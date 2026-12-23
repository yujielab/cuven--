import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 下载一部外接影片时从哪儿取。
/// 下载交给系统的后台会话，它碰上跳转自己就跟过去，拦不住：口令会跟着到别的主机（网盘直链）。所以先在前台要开头一小截，
/// 按 ExternalHTTP 的规矩走到底，交给后台的一律是最后那个地址，口令只在它还是用户自己的服务器时带
struct ExternalSource: Sendable {
    /// 服务器上现在是哪一份（字幕也列在里面）
    var film: ExternalCopy
    /// 跳到底的那个地址
    var url: URL
    /// 不在用户自己的服务器上（网盘直链）：过一会儿就作废，得重新问
    var away: Bool

    private let http: ExternalHTTP
    private let headers: [String: String]
    /// 字幕在本机的哪个文件 → 从哪儿取
    private let texts: [String: URL]
    private let access: [String: String]

    /// door：媒体服务器专门给下载的那个地址（EmbyClient.door）：每次先去敲一下，它（和前面的反代）说不行就停。
    /// 几截的内容还是从播放的地址取（同一个文件，记号也一样）：下载的地址每来一个请求，管理员的活动记录里就多一条「正在下载」，一部片会刷出上千条
    /// was：下到一半的那一份。还是同一份的，接着用它（编号、切法都不变）；换过了的给新的，从头下。
    /// doubt：有一截下来时记号对不上，现在问又对得上。piece：一截多大（测试用）
    static func find(_ stream: ExternalStream, http: ExternalHTTP, door: URL? = nil, was: ExternalCopy? = nil, doubt: Bool = false, piece: Int64? = nil) async throws -> ExternalSource {
        // 光盘没有原文件可下；媒体服务器只肯转码的（管理员限了码率）也不给
        guard let from = stream.url else { throw door == nil ? ExternalError.unsupported(stream.container) : ExternalError.noDownload }
        // 列表不是影片：下下来也放不了
        guard !stream.isList else { throw ExternalError.noDownload }
        if let door { try await knock(door, stream.access, http) }
        let p = try await probe(from, stream.headers, http)
        var film = ExternalCopy(size: p.size, etag: p.etag, modified: p.modified, container: stream.container, piece: piece)
        // 不认 Range 的服务器：一截装得下整部的才行
        guard p.ranges || film.piece >= film.size else { throw ExternalError.unsupported("no ranges") }
        if var old = was, old.size == film.size {
            if !old.same(etag: film.etag, modified: film.modified) {
                // 再问一遍：两遍说的都不一样，这种记号就靠不住（后面有好几台机器，各给各的），往后只看大小
                let again = try await probe(from, stream.headers, http)
                if again.size == film.size, !film.same(etag: again.etag, modified: again.modified) { (old.etag, old.modified) = (nil, nil); film = old }
            } else {
                if doubt { (old.etag, old.modified) = (nil, nil) }
                film = old
            }
        }
        film.container = stream.container
        film.duration = stream.duration
        film.item = stream.item
        film.source = stream.source
        film.entry = stream.entry
        var texts: [String: URL] = [:]
        // 文件里带的不用取：原文件里就有
        let list = stream.subtitles.filter { !$0.isEmbedded }.prefix(60).map { s in
            let one = ExternalCopy.Subtitle(file: "subs/\(ExternalPath.hash(s.url.path)).\(s.ext)", ext: s.ext, lang: s.lang, name: s.name, forced: s.forced, isDefault: s.isDefault)
            texts[one.file] = s.url
            return one
        }
        if !list.isEmpty { film.subtitles = list }
        return ExternalSource(film: film, url: p.url, away: !http.mine(p.url), http: http, headers: await slim(stream.headers, p, http), texts: texts, access: stream.access)
    }

    /// 一截的请求，交给后台会话
    func request(_ range: Range<Int64>) -> URLRequest { http.piece(range, of: url, headers: headers) }

    /// 一条字幕的内容；取不到是 nil
    func text(_ file: String) async -> Data? {
        guard let u = texts[file] else { return nil }
        var r = URLRequest(url: u)
        for (k, v) in access { r.setValue(v, forHTTPHeaderField: k) }
        guard let (d, res) = try? await http.send(r, limit: 12 << 20), res.statusCode == 200, !d.isEmpty else { return nil }
        return d
    }

    // MARK: 问一下

    /// 让不让下载。跳到别处（网盘直链）去了就是让，那边怎么说不管
    private static func knock(_ url: URL, _ headers: [String: String], _ http: ExternalHTTP) async throws {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let body = try await http.open(r)
        defer { body.cancel() }
        let code = body.response.statusCode
        guard http.mine(body.url ?? url), let e = ExternalHTTP.problem(code) else { return }
        // 刚刚还拿着同一个令牌问到了地址，这里却不让：是不许下载，不是登录的事（老版本回 401，新的回 403）
        throw code == 401 || code == 403 ? .noDownload : e
    }

    private struct Probe {
        var url: URL
        var size: Int64
        var ranges: Bool
        var etag: String?
        var modified: String?
    }

    private static func probe(_ url: URL, _ headers: [String: String], _ http: ExternalHTTP) async throws -> Probe {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let body = try await http.open(r)
        defer { body.cancel() }
        let res = body.response, code = res.statusCode, last = body.url ?? url
        if let e = ExternalHTTP.problem(code) {
            // 网盘那头不给：直链的事，过一会儿再问。用户自己的服务器说没有、没权限，才是真的没有
            if case .server = e { throw e }
            throw http.mine(last) ? e : .unreachable
        }
        func probe(_ size: Int64, _ ranges: Bool) -> Probe {
            Probe(url: last, size: size, ranges: ranges, etag: res.value(forHTTPHeaderField: "ETag"), modified: res.value(forHTTPHeaderField: "Last-Modified"))
        }
        if code == 206, let c = ExternalCopy.range(res.value(forHTTPHeaderField: "Content-Range")), c.from == 0, let n = c.total, n > 0 { return probe(n, true) }
        // 200 也可能是一页「请登录」
        let type = res.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard code == 200, res.expectedContentLength > 0, !type.hasPrefix("text/"), !type.hasPrefix("application/json") else { throw ExternalError.badResponse }
        return probe(res.expectedContentLength, false)
    }

    /// 后台会话跟着跳转走时，系统只去掉标准的 Authorization，别的口令头（Emby 的 X-Emby-Token）原样带过去。
    /// 只带 Authorization 也认的服务器就只带它：哪天它改成跳到网盘去，令牌也不会跟着走
    private static func slim(_ headers: [String: String], _ p: Probe, _ http: ExternalHTTP) async -> [String: String] {
        let less = headers.filter { !ExternalHTTP.isSecret($0.key) || $0.key.lowercased() == "authorization" }
        guard http.mine(p.url), less.count < headers.count, less.count > 0,
              let q = try? await probe(p.url, less, http), q.url == p.url, q.size == p.size, q.ranges == p.ranges else { return headers }
        return less
    }
}
