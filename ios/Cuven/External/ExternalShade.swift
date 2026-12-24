import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// HDR 的片子请服务器压小（ExternalEase）以后颜色对不对：不猜，看它真给的头一点画面里标着什么。
/// 压成普通画面要先换算颜色，服务器主人开着这一项才换：Emby 的要另外开，Jellyfin 用显卡转的也要。没换算的画面还标着 PQ、HLG，
/// 颜色是错的；明写着普通颜色的才放。没标的、看不懂的都不算
enum ExternalShade {
    static func isPlain(_ d: Data) -> Bool { transfer(d).map { [1, 6, 13, 14, 15].contains($0) } ?? false }

    /// H.264 参数集里写的传输特性：1 是 BT.709，16 是 PQ，18 是 HLG。转成别的编码的不认
    static func transfer(_ d: Data) -> Int? { sps(d).flatMap { try? RemuxAVC.sps($0).transfer } }

    /// fMP4 的在头里（avcC），TS 的在画面那一路的开头
    private static func sps(_ d: Data) -> RemuxBytes? {
        let u = RemuxBytes(d)
        if let r = d.range(of: Data("avcC".utf8)) {
            let at = d.distance(from: d.startIndex, to: r.upperBound), n = u.be(at + 6, 2)
            return u[at + 5] & 31 > 0 && n > 4 ? u.sub(at + 8, at + 8 + n) : nil
        }
        var video: Int?, es: [UInt8] = [], i = 0
        while i + 188 <= u.count, u[i] == 0x47 {
            defer { i += 188 }
            let pid = u.be(i + 1, 2) & 0x1FFF, begins = u[i + 1] & 0x40 != 0, control = u[i + 3] >> 4 & 3
            let from = i + 4 + (control & 2 != 0 ? 1 + u[i + 4] : 0)
            guard control & 1 != 0, from < i + 188 else { continue }
            var p = u.sub(from, i + 188)
            if begins, p.be(0, 3) == 1, p[3] & 0xF0 == 0xE0 {
                if video == nil { video = pid } else if video == pid { break }
                p = p.from(9 + p[8])
            }
            if pid == video { es += p.array }
        }
        let v = RemuxBytes(es)
        guard let a = (0..<max(0, v.count - 4)).first(where: { v.be($0, 3) == 1 && v[$0 + 3] & 31 == 7 }) else { return nil }
        let b = (a + 4..<v.count).first { v.be($0, 3) <= 1 } ?? v.count
        return v.sub(a + 3, b)
    }

    /// 它真给的画面是不是普通颜色；没看成是 nil。看的是要接着放的那一段：换过去时它已经转着了。
    /// 只读头一点，线路正慢着
    static func look(_ master: URL, _ http: ExternalHTTP, _ headers: [String: String], at t: Double) async -> Bool? {
        func ask(_ u: URL, _ most: Int) async throws -> (data: Data, url: URL) {
            var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
            let body = try await http.open(r)
            defer { body.cancel() }
            guard (200..<300).contains(body.response.statusCode) else { throw ExternalError.badResponse }
            var d = Data()
            while d.count < most, let x = try await body.next() { d += x }
            return (d, body.url ?? u)
        }
        func list(_ u: URL) async throws -> (lines: [String], url: URL) {
            let a = try await ask(u, 4 << 20), text = String(decoding: a.data, as: UTF8.self)
            // 出错的网页也是 200 的，不照着它去要别的
            guard text.contains("#EXTM3U") else { throw ExternalError.badResponse }
            return (text.split(whereSeparator: \.isNewline).map(String.init), a.url)
        }
        do {
            let m = try await list(master)
            guard let v = m.lines.first(where: { !$0.hasPrefix("#") }), let vu = URL(string: v, relativeTo: m.url)?.absoluteURL else { return nil }
            let l = try await list(vu)
            var sec = 0.0, seg: String?
            for x in l.lines {
                if x.hasPrefix("#EXTINF:") { sec += Double(x.dropFirst(8).prefix { $0 != "," }) ?? 0 } else if !x.hasPrefix("#") { seg = x; if sec > t { break } }
            }
            guard let seg, let su = URL(string: seg, relativeTo: l.url)?.absoluteURL else { return nil }
            let head = try await ask(su, 96 << 10)
            // fMP4 的参数集在头里，不在这一段里。那一段转起来了，头也就有了
            guard let line = l.lines.first(where: { $0.hasPrefix("#EXT-X-MAP:") }), let q = line.range(of: "URI=\"") else { return isPlain(head.data) }
            guard let mu = URL(string: String(line[q.upperBound...].prefix { $0 != "\"" }), relativeTo: l.url)?.absoluteURL else { return nil }
            return isPlain(try await ask(mu, 64 << 10).data)
        } catch { return nil }
    }
}
