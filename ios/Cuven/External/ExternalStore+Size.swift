import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 文件多大。「流量能效」是文件大小 ÷ 片长（用户要求 2026-12-23「打开详情页时询问emby或第三方服务器的文件大小以支持显示流量能效」）。
///
/// 多半不用另问：服务器的条目里写着，没写的拿码率和片长算得出来（EmbyClient.about）。
/// 都没有的是还没放过的 .strm、不报大小的 WebDAV：打开详情页时向那台服务器要这份文件的头一个字节，整份多大写在回应头里。
/// 一份只问一次，问到的一直记着；只问点开的这一部，不算开始播放，也不发给 Cuven
extension ExternalStore {
    /// 问到了：电影的卡片、版本菜单、详情页跟着变；剧集的分集列表是页面自己存着的，拿返回的去改
    @discardableResult
    func weigh(_ path: String) async -> Int64? {
        await waitReady()
        guard user != nil, !DemoData.enabled, ExternalPath.tv(path) == nil, hasOriginal(path), server(ExternalPath.server(of: path)) != nil else { return nil }
        if let n = book.sizes?[path] { return n }
        if let job = weighing[path] { return await job.value }
        // 没问到的过十分钟再问
        if let at = weighed[path], Date().timeIntervalSince(at) < 600 { return nil }
        weighed[path] = Date()
        let job = Task { await measure(path) }
        weighing[path] = job
        let n = await job.value
        weighing[path] = nil
        return n
    }

    private func measure(_ path: String) async -> Int64? {
        guard let (id, key) = ExternalPath.split(path), let s = server(id), let owner = user else { return nil }
        let n: Int64?
        if s.kind.isMediaServer {
            let ids = key.split(separator: "~", maxSplits: 1).map(String.init), f = catalogs[id]?.movies.lazy.flatMap(\.files).first { $0.key == key }
            guard let item = f?.item ?? ids.first else { return nil }
            n = try? await media(s) { try await $0.weigh(item, f?.source ?? (ids.count > 1 ? ids[1] : nil)) }
        } else {
            guard let o = try? await open(path, name: ""), let u = o.stream.url else { return nil }
            n = try? await o.http.weigh(u, o.stream.headers)
        }
        // 这会儿里换了人、删了服务器
        guard let n, user == owner, server(id) != nil else { return nil }
        // 记得太多了（一份几十个字节）：全忘掉重来，要用的点开再问
        if let l = book.sizes, l.count >= 2_000 { book.sizes = nil }
        book.sizes = (book.sizes ?? [:]).merging([path: n]) { $1 }
        DiskCache.save(book, ExternalBook.file)
        if catalogs[id]?.movie(String(key.prefix { $0 != "~" })) != nil { await shelve() }
        return n
    }
}

extension EmbyClient {
    /// 不问 PlaybackInfo：那是要开始放了，.strm 还会让服务器先去探一遍整个文件
    func weigh(_ item: String, _ source: String?) async throws -> Int64? {
        // Plex 的条目里都写着
        guard kind != .plex, let http = transport as? ExternalHTTP, let u = raw(item, source) else { return nil }
        return try await http.weigh(u, headers)
    }

    /// 原文件
    func raw(_ item: String, _ source: String?) -> URL? {
        URL(string: "\(base)/Videos/\(Self.escape(item))/stream?static=true" + (source.map { "&mediaSourceId=\(Self.escape($0))" } ?? ""))
    }
}

extension ExternalHTTP {
    /// 整份多大：要头一个字节，看回应头。不认 Range 的会从头给整份：看一眼多长就断开。看不出来的是 nil
    func weigh(_ url: URL, _ headers: [String: String]) async throws -> Int64? {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        // 压过的不是原来的大小
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let body = try await open(r)
        defer { body.cancel() }
        let n: Int64?
        switch body.response.statusCode {
        case 206: n = ExternalFileReader.contentRange(body.response)?.total
        // 反代、网盘的登录页、出错页也是 200
        case 200 where body.response.mimeType?.hasPrefix("text/") != true: n = body.response.expectedContentLength
        case let c: throw ExternalHTTP.problem(c) ?? ExternalError.badResponse
        }
        return n.flatMap { $0 > 4096 ? $0 : nil }
    }
}
