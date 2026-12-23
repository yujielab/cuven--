import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 用户服务器上的一份影片文件：按 Range 读。下载在本机的那一份也从这里读（地址是它的清单），一样地用，不碰服务器。
/// 有的服务器把文件跳到网盘直链上（Alist、带 302 的 Emby）：直链记几分钟，后面几次直接去那儿取，不用每次先问一遍；
/// 直链过期了再从头问
final class ExternalFileReader: RemuxSource, @unchecked Sendable {
    let http: ExternalHTTP
    let url: URL
    private let headers: [String: String]
    /// 下载在本机的那一份
    private let copy: ExternalCopy?
    private let lock = NSLock()
    private var total: Int64 = 0
    /// 文件开头那一截：打开时就读回来了（顺便知道文件多大），认格式、建索引都从它开始
    private var head = Data()
    private var direct: (url: URL, at: Date)?

    private static let headSize: Int64 = 512 << 10
    private static let directLife: TimeInterval = 240

    var size: Int64 { lock.lock(); defer { lock.unlock() }; return total }

    private init(http: ExternalHTTP, url: URL, headers: [String: String], copy: ExternalCopy? = nil) {
        self.http = http
        self.url = url
        self.headers = headers
        self.copy = copy
    }

    /// url 是本机的文件时，它是下载好的那一份的清单（film.json）
    static func open(http: ExternalHTTP, url: URL, headers: [String: String]) async throws -> ExternalFileReader {
        if url.isFileURL {
            guard let c = ExternalCopy.load(in: url.deletingLastPathComponent()) else { throw ExternalError.notFound }
            let r = ExternalFileReader(http: http, url: url, headers: [:], copy: c)
            r.settle(try c.read(0..<headSize, in: r.folder), c.size)
            return r
        }
        let r = ExternalFileReader(http: http, url: url, headers: headers)
        let (body, whole) = try await r.request(0..<headSize)
        var d = Data()
        while Int64(d.count) < headSize, let c = try await body.next() { d.append(c) }
        body.cancel()
        r.settle(Data(d.prefix(Int(headSize))), whole ?? Int64(d.count))
        guard r.size > 0 else { throw ExternalError.notFound }
        // 只肯从头给整份的服务器：拖不了进度，索引也读不到
        guard body.response.statusCode == 206 || r.size <= headSize else { throw ExternalError.unsupported("no ranges") }
        return r
    }

    private func settle(_ d: Data, _ n: Int64) { lock.lock(); head = d; total = n; lock.unlock() }

    private var folder: URL { url.deletingLastPathComponent() }

    // MARK: 随机读（索引、字幕）

    func read(_ range: Range<Int64>) async throws -> Data {
        let to = min(range.upperBound, size), from = max(0, range.lowerBound)
        guard from < to else { return Data() }
        if to <= Int64(head.count) { return head.subdata(in: Int(from)..<Int(to)) }
        if let copy { return try copy.read(from..<to, in: folder) }
        var out = Data(), failures = 0
        out.reserveCapacity(Int(to - from))
        while true {
            do {
                // 断了从断的地方接着要
                let (body, _) = try await request((from + Int64(out.count))..<to)
                defer { body.cancel() }
                while Int64(out.count) < to - from, let c = try await body.next() {
                    out.append(c)
                    failures = 0
                }
                if Int64(out.count) >= to - from { return Int64(out.count) == to - from ? out : Data(out.prefix(Int(to - from))) }
                throw ExternalError.unreachable
            } catch {
                guard failures < 3, Self.worthRetry(error) else { throw error }
                failures += 1
                try await Task.sleep(nanoseconds: [300, 800, 1_600][failures - 1] * 1_000_000)
            }
        }
    }

    /// OpenSubtitles 认文件用的指纹：文件多大，加上开头、末尾各 64 KB 里每 8 个字节（低位在前）的数。
    /// 字幕是照着哪个文件做的，靠它对得上；看不出是什么文件。太小的没有
    func fingerprint() async throws -> String? {
        let part: Int64 = 65_536, n = size
        guard n >= 2 * part else { return nil }
        let a = try await read(0..<part), b = try await read((n - part)..<n)
        guard a.count == Int(part), b.count == Int(part) else { return nil }
        var sum = UInt64(n)
        for d in [a, b] {
            d.withUnsafeBytes { p in
                for i in stride(from: 0, to: p.count, by: 8) { sum &+= UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i, as: UInt64.self)) }
            }
        }
        let x = String(sum, radix: 16)
        return String(repeating: "0", count: 16 - x.count) + x
    }

    /// 从某个位置起一直往下读到 upperBound（不给就到文件尾）
    func open(from: Int64, to: Int64? = nil) async throws -> ExternalBody {
        if let copy {
            let end = min(to ?? copy.size, copy.size)
            guard from < end else { throw ExternalError.server(416) }
            return ExternalBody(copy, in: folder, from..<end)
        }
        return try await request(from..<(to ?? .max)).0
    }

    // MARK: 发请求

    /// 回应的身子一定从 range.lowerBound 开始；第二个值是文件总长（服务器说了的话）
    private func request(_ range: Range<Int64>) async throws -> (ExternalBody, Int64?) {
        if let d = fresh() {
            if let ok = try? await attempt(d, range, headers: [:]) { return ok }
            try Task.checkCancellation()
            forget()
        }
        return try await attempt(url, range, headers: headers)
    }

    private func attempt(_ target: URL, _ range: Range<Int64>, headers: [String: String]) async throws -> (ExternalBody, Int64?) {
        var r = URLRequest(url: target)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue(range.upperBound == .max ? "bytes=\(range.lowerBound)-" : "bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        // 压过的字节没法按位置对
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let body = try await http.open(r)
        let code = body.response.statusCode
        if code == 206 {
            guard let c = Self.contentRange(body.response), c.start == range.lowerBound else { body.cancel(); throw ExternalError.badResponse }
            if let u = body.url, u != target { remember(u) }
            return (body, c.total)
        }
        if code == 200, range.lowerBound == 0 {
            // 不认 Range 的服务器：从头读还行，往后跳就不行了（下面那句）
            let n = body.response.expectedContentLength
            return (body, n > 0 ? n : nil)
        }
        body.cancel()
        throw ExternalHTTP.problem(code) ?? ExternalError.badResponse
    }

    private func fresh() -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let d = direct, Date().timeIntervalSince(d.at) < Self.directLife else { return nil }
        return d.url
    }

    /// 只记跳到别的主机去的（自己服务器里转一圈的还要带口令，照旧从头走）
    private func remember(_ u: URL) {
        guard u.host?.lowercased() != url.host?.lowercased() else { return }
        lock.lock(); direct = (u, Date()); lock.unlock()
    }

    private func forget() { lock.lock(); direct = nil; lock.unlock() }

    static func contentRange(_ r: HTTPURLResponse) -> (start: Int64, total: Int64?)? {
        guard let v = r.value(forHTTPHeaderField: "Content-Range")?.lowercased(), v.hasPrefix("bytes") else { return nil }
        let parts = v.dropFirst(5).trimmingCharacters(in: .whitespaces).split(separator: "/", maxSplits: 1)
        guard let from = parts.first?.split(separator: "-").first, let s = Int64(from.trimmingCharacters(in: .whitespaces)) else { return nil }
        return (s, parts.count > 1 ? Int64(parts[1].trimmingCharacters(in: .whitespaces)) : nil)
    }

    static func worthRetry(_ e: Error) -> Bool {
        switch e as? ExternalError {
        case .unreachable, .badResponse: return true
        case .server(let c): return c == 408 || c == 429 || (c >= 500 && c != 501 && c != 505)
        default: return false
        }
    }
}

/// 顺着往下读一份文件。播放器要的一段段大多是接着的：尽量用同一条连接一直读下去，不每段重开一次
/// （有的服务器开一次文件要一两秒，网盘还限次数）；跳着读（拖动进度）才重开。
/// 读过的留最近一小截：下一段从上一段最后那个簇的开头起，会往回重叠几 MB
actor ExternalFeed {
    private let file: ExternalFileReader
    private var body: ExternalBody?
    /// 连接上下一个要到的字节在文件里的位置
    private var position: Int64 = 0
    /// 留着的：一块接一块，最后一块的末尾就是 position
    private var kept: [(at: Int64, data: Data)] = []
    private var keptBytes = 0
    /// 跳过几回了：等连接时别人跳走了认得出来
    private var round = 0

    private static let behind = 12 << 20
    /// 往前差这么一点就不重开，读过去
    private static let skip: Int64 = 3 << 20

    init(_ file: ExternalFileReader) { self.file = file }

    /// 从 offset 起的下一块（不一定多大），最多到 limit；空的 = 文件到头了
    func next(at offset: Int64, limit: Int64) async throws -> Data {
        guard offset < min(limit, file.size) else { return Data() }
        if let d = lookup(offset, limit) { return d }
        if !(body != nil && offset >= position && offset - position <= Self.skip) { reset(offset) }
        var failures = 0
        while true {
            try Task.checkCancellation()
            var mine: ExternalBody?
            do {
                let b: ExternalBody
                if let have = body { b = have } else {
                    let turn = round
                    b = try await file.open(from: position)
                    // 等连接的这一会儿里有人跳到别处读去了：这条不要了
                    guard turn == round else { b.cancel(); throw ExternalError.cancelled }
                    body = b
                }
                mine = b
                guard let d = try await b.next() else {
                    // 说到头了、其实还没到文件尾：连接被提前掐了，接着要
                    if body === b { body = nil }
                    if position >= file.size { return Data() }
                    throw ExternalError.unreachable
                }
                guard body === b else { throw ExternalError.cancelled }
                failures = 0
                keep(d)
                if let out = lookup(offset, limit) { return out }
            } catch {
                // 只收拾自己那条：别人可能已经开了新的在用
                if let mine, body === mine { mine.cancel(); body = nil }
                guard failures < 4, ExternalFileReader.worthRetry(error) else { throw error }
                failures += 1
                try await Task.sleep(nanoseconds: [300, 800, 1_600, 3_000][failures - 1] * 1_000_000)
            }
        }
    }

    /// 手上有的：从哪儿到哪儿
    var window: Range<Int64> { (kept.first?.at ?? position)..<position }

    func close() {
        body?.cancel()
        body = nil
        kept = []
        keptBytes = 0
    }

    private func reset(_ offset: Int64) {
        close()
        position = offset
        round &+= 1
    }

    private func keep(_ d: Data) {
        kept.append((position, d))
        position += Int64(d.count)
        keptBytes += d.count
        var n = 0
        while n + 1 < kept.count, keptBytes - kept[n].data.count > Self.behind { keptBytes -= kept[n].data.count; n += 1 }
        if n > 0 { kept.removeFirst(n) }
    }

    private func lookup(_ offset: Int64, _ limit: Int64) -> Data? {
        guard offset < position, let first = kept.first, offset >= first.at else { return nil }
        var lo = 0, hi = kept.count - 1
        while lo < hi {
            let m = (lo + hi + 1) / 2
            if kept[m].at <= offset { lo = m } else { hi = m - 1 }
        }
        let c = kept[lo], skip = Int(offset - c.at)
        guard skip < c.data.count else { return nil }
        let n = min(Int64(c.data.count - skip), limit - offset)
        if skip == 0, n == Int64(c.data.count) { return c.data }
        let s = c.data.startIndex + skip
        return c.data.subdata(in: s..<(s + Int(n)))
    }
}
