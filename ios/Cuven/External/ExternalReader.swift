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
    /// 光盘镜像里的正片：几截接起来当一份文件，请求都从镜像那儿发（ExternalDisc）
    private let disc: (whole: ExternalFileReader, parts: [(from: Int64, at: Int64, count: Int64)])?
    private let lock = NSLock()
    private var total: Int64 = 0
    /// 文件开头那一截：打开时就读回来了（顺便知道文件多大），认格式、建索引都从它开始
    private var head = Data()
    private var direct: (url: URL, at: Date)?
    /// 给的地址本身就是直链时：作废了就问服务器再要一个
    private let renew: (@Sendable () async throws -> URL?)?
    private var newer: URL?
    private var renewed = Date.distantPast
    /// 直链连着被拒了几回；取到一次就清零。拒得多了就不再一遍遍问（反代记着旧的、网盘账户被限了）
    private var refusals = 0
    /// 正在放时往前多读的一截；没在放的是空的
    let ahead = ExternalAhead()
    /// 多大是照以前记的（known）：真去读时对不上，就是文件换过了
    private var changed: (@Sendable () -> Void)?

    private static let headSize: Int64 = 512 << 10
    private static let directLife: TimeInterval = 240

    var size: Int64 { lock.lock(); defer { lock.unlock() }; return total }

    private init(http: ExternalHTTP, url: URL, headers: [String: String], copy: ExternalCopy? = nil, renew: (@Sendable () async throws -> URL?)? = nil) {
        self.renew = renew
        self.http = http
        self.url = url
        self.headers = headers
        self.copy = copy
        disc = nil
    }

    private init(_ whole: ExternalFileReader, _ extents: [DiscExtent]) {
        var from: Int64 = 0, parts: [(from: Int64, at: Int64, count: Int64)] = []
        for e in extents { parts.append((from, e.at, e.count)); from += e.count }
        (renew, http, url, headers, copy) = (nil, whole.http, whole.url, [:], nil)
        disc = (whole, parts)
        total = from
    }

    /// 放过的：多大、怎么分段都记着，不先读开头那一截，少一个来回。头一回真去读时对一下大小，不一样的叫 changed，这一份不能用了
    static func known(http: ExternalHTTP, url: URL, headers: [String: String], size: Int64, renew: (@Sendable () async throws -> URL?)? = nil,
                      changed: @escaping @Sendable () -> Void) -> ExternalFileReader {
        let r = ExternalFileReader(http: http, url: url, headers: headers, renew: renew)
        r.settle(Data(), size)
        r.changed = changed
        return r
    }

    /// 只看其中几截，接起来当一份文件
    func inside(_ extents: [DiscExtent]) -> ExternalFileReader { ExternalFileReader(self, extents) }

    /// 第 at 个字节在镜像的哪儿、那一截还剩多少
    private static func find(_ at: Int64, _ l: [(from: Int64, at: Int64, count: Int64)]) -> (at: Int64, left: Int64)? {
        var lo = 0, hi = l.count
        while lo < hi { let m = (lo + hi) / 2; if l[m].from <= at { lo = m + 1 } else { hi = m } }
        guard lo > 0, at - l[lo - 1].from < l[lo - 1].count else { return nil }
        return (l[lo - 1].at + at - l[lo - 1].from, l[lo - 1].count - (at - l[lo - 1].from))
    }

    /// url 是本机的文件时，它是下载好的那一份的清单（film.json）
    static func open(http: ExternalHTTP, url: URL, headers: [String: String], renew: (@Sendable () async throws -> URL?)? = nil) async throws -> ExternalFileReader {
        if url.isFileURL {
            guard let c = ExternalCopy.load(in: url.deletingLastPathComponent()) else { throw ExternalError.notFound }
            let r = ExternalFileReader(http: http, url: url, headers: [:], copy: c)
            r.settle(try c.read(0..<headSize, in: r.folder), c.size)
            return r
        }
        let r = ExternalFileReader(http: http, url: url, headers: headers, renew: renew), began = Date()
        func first() async throws -> (ExternalBody, Int64?, Data) {
            let (body, whole) = try await r.request(0..<headSize)
            defer { body.cancel() }
            var d = Data()
            while Int64(d.count) < headSize, let c = try await body.next() { d.append(c) }
            return (body, whole, d)
        }
        var got: (ExternalBody, Int64?, Data)?, failures = 0
        while got == nil {
            do { got = try await first() } catch {
                // 等了好一会儿才知道连不上的（服务器没开）：不再等上几遍，先告诉人
                guard failures < 2, worthRetry(error), Date().timeIntervalSince(began) < 10 else { throw error }
                failures += 1
                var wait = [1, 2.5][failures - 1]
                if error as? ExternalError == .server(429), let asked = ExternalBusy.recent(http.origin)?.wait {
                    guard asked <= 10 else { throw error }
                    wait = max(wait, asked)
                }
                try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            }
        }
        guard let (body, whole, d) = got else { throw ExternalError.unreachable }
        r.settle(Data(d.prefix(Int(headSize))), whole ?? Int64(d.count))
        guard r.size > 0 else { throw ExternalError.notFound }
        // 只肯从头给整份的服务器：拖不了进度，索引也读不到
        guard body.response.statusCode == 206 || r.size <= headSize else { throw ExternalError.unsupported("no ranges") }
        return r
    }

    private func settle(_ d: Data, _ n: Int64) { lock.lock(); head = d; total = n; lock.unlock() }

    private var folder: URL { url.deletingLastPathComponent() }

    /// 真的在放了，往前多读着。duration：整部几秒，不知道的按一秒 2.5 MB 算。下载在本机的、「文件」里的文件夹用不着
    func follow(_ duration: Double?) {
        guard copy == nil, disc?.whole.copy == nil, http.disk == nil else { return }
        ahead.follow(rate: duration.flatMap { $0 > 1 ? Double(size) / $0 : nil } ?? 2_500_000, borrowed: http.loan != nil)
    }

    // MARK: 随机读（索引、字幕）

    /// 这一截不用去服务器就读得到：往前多读的那一截里有，或者整份就在本机
    func holds(_ range: Range<Int64>) -> Bool {
        // 没下完的文件，索引会指到文件外面去
        guard range.lowerBound >= 0, range.lowerBound < size else { return false }
        if copy != nil || http.disk != nil || disc?.whole.copy != nil { return true }
        return ahead.holds(range.lowerBound..<min(range.upperBound, size))
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        let to = min(range.upperBound, size), from = max(0, range.lowerBound)
        guard from < to else { return Data() }
        if let d = ahead.take(from..<to) { return d }
        if let disc {
            var out = Data(), at = from
            while at < to, let p = Self.find(at, disc.parts) {
                let n = min(p.left, to - at), d = try await disc.whole.read(p.at..<p.at + n)
                guard Int64(d.count) == n else { throw ExternalError.badResponse }
                if n == to - from { return d }
                out.append(d)
                at += n
            }
            return out
        }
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
                try await rest(failures, error)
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

    /// 从某个位置起一直往下读到 upperBound（不给就到文件尾；光盘里的只到这一截的末尾，给到哪儿见 end）
    func open(from: Int64, to: Int64? = nil) async throws -> ExternalBody {
        if let disc {
            guard let p = Self.find(from, disc.parts) else { throw ExternalError.server(416) }
            return try await disc.whole.open(from: p.at, to: p.at + min(p.left, (to ?? size) - from))
        }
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
        let at = target
        do { return try await fetch(at, range) } catch let e as ExternalError where e == .unreachable && renew != nil {
            guard let u = await again(instead: at) else { throw e }
            return try await fetch(u, range)
        }
    }

    /// 从头走一遍（不是记着的直链）：别人的主机不给，当成断了一下，再要一次；连着 3 回才算真的不行
    private func fetch(_ u: URL, _ range: Range<Int64>) async throws -> (ExternalBody, Int64?) {
        do { return try await attempt(u, range, headers: headers) } catch let e as Refused {
            let many = lock.withLock { () -> Bool in refusals += 1; return refusals >= 3 }
            throw many ? ExternalError.server(e.code) : ExternalError.unreachable
        }
    }

    /// 停在别人的主机上（网盘直链），那头回的 401 / 403 / 404 / 410。用户自己的服务器说没有、没权限，才是真的没有
    private struct Refused: Error { var code: Int }

    private var target: URL { lock.lock(); defer { lock.unlock() }; return newer ?? url }

    /// 写在回应里的直链作废了：问服务器再要一个，一分钟最多问一次。这会儿里别处要到了新的就用它；没有新的是 nil
    private func again(instead old: URL) async -> URL? {
        let go: Bool = {
            lock.lock(); defer { lock.unlock() }
            guard newer ?? url == old, Date().timeIntervalSince(renewed) > 60 else { return false }
            renewed = Date()
            return true
        }()
        guard go, let u = (try? await renew?()) ?? nil else { let t = target; return t == old ? nil : t }
        lock.withLock { newer = u }
        return u
    }

    /// 断了、忙了，再试之前歇一会儿。说了忙的照它说的等，别的很快就再来
    func rest(_ turn: Int, _ error: Error) async throws {
        var wait = [0.3, 0.8, 1.6, 3][min(turn, 4) - 1]
        if let e = error as? ExternalError, e == .server(429) || e == .server(503) {
            let busy = ExternalBusy.recent(http.origin)
            if e == .server(429) || busy?.wait != nil { wait = ExternalBusy.pause(turn, busy?.wait) }
        }
        try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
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
            if let changed, let n = c.total, n != size { body.cancel(); changed(); throw ExternalError.notFound }
            if let u = body.url, u != target { remember(u) }
            lock.withLock { refusals = 0 }
            ExternalBusy.clear(http.origin)
            return (body, c.total)
        }
        if code == 200, range.lowerBound == 0 {
            // 不认 Range 的服务器：从头读还行，往后跳就不行了（下面那句）
            let n = body.response.expectedContentLength
            return (body, n > 0 ? n : nil)
        }
        body.cancel()
        let e = ExternalHTTP.problem(code) ?? ExternalError.badResponse
        if case .server = e { ExternalBusy.note(http.origin, code, after: body.response.value(forHTTPHeaderField: "Retry-After")) }
        if [401, 403, 404, 410].contains(code), !http.mine(body.url ?? target) { throw Refused(code: code) }
        throw e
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

    /// 这一回给到哪儿（不含）
    static func contentEnd(_ r: HTTPURLResponse) -> Int64? {
        guard let v = r.value(forHTTPHeaderField: "Content-Range"), let s = v.split(separator: "/").first?.split(separator: "-").last else { return nil }
        return Int64(s.trimmingCharacters(in: .whitespaces)).map { $0 + 1 }
    }

    /// 从第 from 个字节起要的这一回，说好给到第几个（不含）。照这份文件自己的数法：光盘里的，回应上写的是镜像里的位置
    static func end(_ b: ExternalBody, from: Int64) -> Int64? {
        guard let a = contentRange(b.response)?.start, let z = contentEnd(b.response), z > a else { return nil }
        return from + z - a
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
    /// 这条连接说好给到哪儿（不含）
    private var end: Int64?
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

    /// 接着别人开好的一条往下读：下一个到的是第 at 个字节
    init(_ file: ExternalFileReader, _ b: ExternalBody, at: Int64, end: Int64?) {
        self.file = file
        (body, position, self.end) = (b, at, end)
    }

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
                    end = ExternalFileReader.end(b, from: position)
                }
                mine = b
                guard let d = try await b.next() else {
                    // 说到头了、其实还没到文件尾：连接被提前掐了，接着要
                    if body === b { body = nil }
                    if position >= file.size { return Data() }
                    // 说好就给到这儿（一次最多给多少的网盘）：不是断了，马上接着要
                    if position == end { continue }
                    throw ExternalError.unreachable
                }
                guard body === b else { throw ExternalError.cancelled }
                failures = 0
                keep(d)
                if let out = lookup(offset, limit) { return out }
            } catch {
                // 只收拾自己那条：别人可能已经开了新的在用
                let own = mine != nil && body === mine
                if own { mine?.cancel(); body = nil }
                // 上一个借它的人走的时候把连接带断了：不是这一次不要，重开一条
                let left = own && error as? ExternalError == .cancelled && !Task.isCancelled
                guard failures < (error as? ExternalError == .server(429) ? 3 : 4), left || ExternalFileReader.worthRetry(error) else { throw error }
                failures += 1
                try await file.rest(failures, error)
            }
        }
    }

    /// 手上有的：从哪儿到哪儿
    var window: Range<Int64> { (kept.first?.at ?? position)..<position }

    /// 那台服务器刚说过忙的，还要等几秒
    nonisolated var busy: Double? { ExternalBusy.recent(file.http.origin)?.wait }

    /// 这会儿不接着读，先按住
    func halt() { body?.halt() }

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
