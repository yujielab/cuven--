import Foundation

/// 正在放的这部片往前多读的一截，存在本机：网络一会儿快、一会儿断，片子照放。
/// 还是原来那一条连接：跟着播放往下读的那条（ExternalFeed）交到这里接着收，收来的写进文件，要放的从文件里读回来，不另开。
///
/// · 只有真的在放的那一部才有（follow）：详情页上先打开着的、备着的下一集都没有；头几段出去以后才开始，不跟开播抢。
/// · 往前最多五分钟、1.5 GB；按流量计费、低数据模式、朋友分享来的一分钟、150 MB。手机剩下不到 3 GB 就不再往里写。
/// · 文件一建好就从目录里除名，只剩手上这个把手：关播放器、换片、闪退，系统都会马上把地方收回去，不会留下什么。
/// · 写不进去、读不回来：整个丢掉，照没有它的时候那样从内存里放。
///
/// 状态都在 lock 里动；写文件的只有 run 一个，读写文件都不占着 lock
final class ExternalAhead: @unchecked Sendable {
    struct Rules: Sendable {
        /// 往前几秒、一共几个字节（往后留的也算在里头）；省着用的时候
        var seconds = 300.0, bytes: Int64 = 1_500_000_000
        var thriftySeconds = 60.0, thriftyBytes: Int64 = 150_000_000
        /// 往后留几秒：播放器自己手上还有一分多钟没放，人往回跳是从那前面算的
        var behind = 90.0
        /// 手机至少留着这么多；连 empty 都不到了，存着的也丢掉
        var floor: Int64 = 3_000_000_000, empty: Int64 = 1_000_000_000
        /// 一条连接出去这么多才算跟着播放（按段放的看连着几段）
        var lead: Int64 = 8 << 20
        /// 多久没人来要就断开
        var idle = 20.0
        /// 攒够多少写一次；一个文件至少多大
        var write = 1 << 20, part: Int64 = 8 << 20
    }

    nonisolated(unsafe) static var rules = Rules()
    /// 按流量计费、低数据模式（ExternalPlayback.networkChanged）
    nonisolated(unsafe) static var thrifty = false
    nonisolated(unsafe) static var root = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("external-ahead", isDirectory: true)
    /// 手机还剩多少
    nonisolated(unsafe) static var free: @Sendable () -> Int64 = {
        #if canImport(Darwin)
        let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
        #else
        return ((try? FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory()))?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        #endif
    }

    /// 刚建好、还没来得及除名就闪退的，启动时清掉
    static func sweep() { try? FileManager.default.removeItem(at: root) }

    /// 比手上的末尾再往前这么一点的，等它收到，不另开
    private static let skip: Int64 = 3 << 20

    /// 一个文件，已经除了名
    private final class Part: @unchecked Sendable {
        let at: Int64
        /// 写好了多少（在 lock 里动）
        var count: Int64 = 0
        private let file: FileHandle

        init?(at: Int64, in root: URL) {
            let u = root.appendingPathComponent(UUID().uuidString), fm = FileManager.default
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            guard fm.createFile(atPath: u.path, contents: nil) else { return nil }
            let f = try? FileHandle(forUpdating: u)
            guard (try? fm.removeItem(at: u)) != nil, let f else { return nil }
            self.at = at
            file = f
        }

        func write(_ d: Data, at offset: Int64) -> Bool {
            d.withUnsafeBytes { p in
                var n = 0
                while n < p.count {
                    let k = pwrite(file.fileDescriptor, p.baseAddress! + n, p.count - n, off_t(offset) + off_t(n))
                    if k < 0, errno == EINTR { continue }
                    guard k > 0 else { return false }
                    n += k
                }
                return true
            }
        }

        func read(_ offset: Int64, _ count: Int) -> Data? {
            var d = Data(count: count)
            let ok = d.withUnsafeMutableBytes { p in
                var n = 0
                while n < count {
                    let k = pread(file.fileDescriptor, p.baseAddress! + n, count - n, off_t(offset) + off_t(n))
                    if k < 0, errno == EINTR { continue }
                    guard k > 0 else { return false }
                    n += k
                }
                return true
            }
            return ok ? d : nil
        }
    }

    private enum Look { case data(Data), part(Part, Int64, Int), wait, none }
    private enum Order { case stop, go(Int64), hold, nap(Double) }

    private let lock = NSLock()
    private let gate = ReelGate()
    /// 这部片平均一秒多少字节；nil = 没在放
    private var rate: Double?
    private var borrowed = false
    private var size: Int64 = 0
    private var feed: ExternalFeed?
    private var pump: Task<Void, Never>?
    /// 换过几条了：旧的那条还在路上的不算数
    private var turn = 0
    /// 手上有的：start 到 end。前面的在文件里，最后还没写下去的一点在 tail
    private var parts: [Part] = []
    private var tail: [(at: Int64, data: Data)] = []
    private var tailBytes = 0
    private var start: Int64 = 0, end: Int64 = 0
    /// 交过来的那条自己手上还有的，收到这儿之前都不用等网络
    private var reach: Int64 = 0
    /// 播放读到哪儿了，什么时候来要的
    private var reader: Int64 = 0
    private var asked = Date()
    /// 播放跳到别处去了：先不收，跳回来再接着
    private var away = false
    private var full = false
    private var waiting = 0
    /// 正在收；连着几轮没收到；一共失败过几轮（等着的人数着它）
    private var trying = false
    private var misses = 0
    private var lost = 0
    private var retry = Date.distantPast
    /// 正停着：有人来要就叫它
    private var resting = false
    /// 本机放不下、写不进去：这以前不再试
    private var barred = Date.distantPast

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    // MARK: 放、不放

    /// 真的在放了。rate：平均一秒多少字节
    func follow(rate r: Double, borrowed b: Bool) { sync { (rate, borrowed) = (max(r, 60_000), b) } }

    /// 不放了：马上全丢掉
    func close() {
        let old = sync { () -> ExternalFeed? in rate = nil; return clear() }
        gate.open()
        if let old { Task { await old.close() } }
    }

    /// 网络回来了：不等下一回，马上接着收
    func wake() {
        sync { (retry, misses) = (.distantPast, 0) }
        gate.open()
    }

    /// 播放读到的地方往后还有几秒。跳到别处去了的，这一截用不上
    var reserve: Double { sync { away ? 0 : rate.map { Double(max(0, end - reader)) / $0 } ?? 0 } }

    /// 手上有没有一条连接（ExternalReel 数同时开着几条）
    var live: Bool { sync { feed != nil } }

    /// 测试看的：手上从哪儿到哪儿、读到哪儿、文件里和内存里各多少
    var state: (start: Int64, end: Int64, reader: Int64, disk: Int64, memory: Int, live: Bool) {
        sync { (start, end, reader, parts.reduce(0) { $0 + $1.count }, tailBytes, feed != nil) }
    }

    /// 在 lock 里叫。回还没断开的那条连接
    private func clear() -> ExternalFeed? {
        turn &+= 1
        pump?.cancel()
        defer { (feed, pump) = (nil, nil) }
        Self.bin(parts)
        (parts, tail, tailBytes) = ([], [], 0)
        (start, end, reach, reader) = (0, 0, 0, 0)
        (away, full, trying, resting, misses, retry) = (false, false, false, false, 0, .distantPast)
        return feed
    }

    /// 关掉文件就是把上百兆还给系统，要一会儿：不在叫的那头（关播放器时是主线程）、不占着 lock 做
    private static func bin(_ old: [Part]) {
        if !old.isEmpty { DispatchQueue.global(qos: .utility).async { withExtendedLifetime(old) {} } }
    }

    // MARK: 接过来

    /// 现在肯不肯接一条过来。calm：手上这份多少秒没人来要了才换（一部 MP4 会有两处同时在读，不为另一处丢掉这一份）
    func wants(calm: Double = 0) -> Bool {
        sync { rate != nil && Date() > barred && (feed == nil && end <= start || Date().timeIntervalSince(asked) >= calm) }
    }

    /// 跟着播放的那条连接交过来：从 window 的开头起（这一段它手上有），接着往下收。原来那份丢掉。false：不收，还归原主
    func adopt(_ f: ExternalFeed, _ window: Range<Int64>, size n: Int64, calm: Double = 0) -> Bool {
        guard wants(calm: calm), window.upperBound < n else { return false }
        guard Self.free() >= Self.rules.floor else {
            sync { barred = Date().addingTimeInterval(60) }
            return false
        }
        var old: ExternalFeed?
        let ok = sync { () -> Bool in
            guard rate != nil else { return false }
            old = clear()
            (feed, size, start, end) = (f, n, window.lowerBound, window.lowerBound)
            (reach, reader, asked) = (window.upperBound, window.upperBound, Date())
            let mine = turn
            pump = Task.detached(priority: .userInitiated) { [weak self] in await self?.run(f, mine) }
            return true
        }
        gate.open()
        if let old { Task { await old.close() } }
        return ok
    }

    // MARK: 要

    /// 从 at 起的下一块，最多到 limit。nil：这里没有，自己去读。lead：跟着播放往下走的那一路
    func next(at: Int64, limit: Int64, lead: Bool) async throws -> Data? {
        guard at < limit else { return nil }
        var from: Int?
        defer { if from != nil { sync { waiting -= 1 } } }
        while true {
            try Task.checkCancellation()
            let m = gate.mark
            var call = false, failed = false
            let l = sync { () -> Look in
                let l = look(at, limit, lead)
                if case .wait = l {
                    if let from { failed = lost > from } else {
                        // 等完完整整的一轮：正收着的这一轮可能早就开始了
                        from = lost + (trying ? 1 : 0)
                        waiting += 1
                        call = true
                    }
                } else if resting, lead { call = true }
                return l
            }
            if call { gate.open() }
            switch l {
            case .data(let d): return d
            case .part(let p, let offset, let n):
                if let d = p.read(offset, n) { return d }
                drop()
                return nil
            case .none: return nil
            case .wait:
                if failed { throw ExternalError.unreachable }
                if !call { await gate.wait(since: m) }
            }
        }
    }

    /// 整截都在手上
    func holds(_ range: Range<Int64>) -> Bool { sync { end > start && range.lowerBound >= start && range.upperBound <= end } }

    /// 整截都在手上就给（字幕一句一句的位置），不等
    func take(_ range: Range<Int64>) -> Data? {
        var out = Data(), at = range.lowerBound
        while at < range.upperBound {
            let got: Data?
            switch sync({ at >= start && range.upperBound <= end ? piece(at, range.upperBound) : .none }) {
            case .data(let d): got = d
            case .part(let p, let offset, let n): got = p.read(offset, n)
            default: got = nil
            }
            guard let got else { return nil }
            if got.count == range.count { return got }
            out.append(got)
            at += Int64(got.count)
        }
        return out
    }

    /// 在 lock 里叫
    private func look(_ at: Int64, _ limit: Int64, _ lead: Bool) -> Look {
        let inside = at >= start && at < end
        guard inside || feed != nil && at >= start && at <= max(end, reach) + Self.skip else {
            // 不再往下收的那一份放完了：前面的也不留
            if lead { if feed == nil, at >= end { _ = clear() } else { away = feed != nil } }
            return .none
        }
        if lead { (away, reader, asked) = (false, at, Date()) }
        if lead { trim() }
        return inside ? piece(at, limit) : .wait
    }

    private func piece(_ at: Int64, _ limit: Int64) -> Look {
        if let c = tail.first, at >= c.at {
            var lo = 0, hi = tail.count - 1
            while lo < hi {
                let m = (lo + hi + 1) / 2
                if tail[m].at <= at { lo = m } else { hi = m - 1 }
            }
            let d = tail[lo].data, skip = Int(at - tail[lo].at), n = Int(min(Int64(d.count - skip), limit - at))
            return .data(n == d.count ? d : d.subdata(in: (d.startIndex + skip)..<(d.startIndex + skip + n)))
        }
        guard let p = parts.last(where: { $0.at <= at }), at - p.at < p.count else { return .none }
        return .part(p, at - p.at, Int(min(1 << 20, p.at + p.count - at, limit - at)))
    }

    /// 播放早过去了的，一个文件一个文件地丢
    private func trim() {
        let keep = reader - budget.behind
        var n = 0
        while n + 1 < parts.count, parts[n].at + parts[n].count <= keep { n += 1 }
        if n > 0 {
            Self.bin(Array(parts[..<n]))
            parts.removeFirst(n)
        }
        if let p = parts.first { start = p.at }
    }

    /// 往前、往后各留多少字节
    private var budget: (ahead: Int64, behind: Int64) {
        let r = Self.rules, less = Self.thrifty || borrowed, rate = rate ?? 0, most = Double(less ? r.thriftyBytes : r.bytes)
        return (Int64(min((less ? r.thriftySeconds : r.seconds) * rate, most * 0.85)), Int64(min(r.behind * rate, most * 0.15)))
    }

    // MARK: 收

    private func run(_ feed: ExternalFeed, _ mine: Int) async {
        while !Task.isCancelled {
            let m = gate.mark
            switch sync({ order(mine) }) {
            case .stop:
                return
            case .hold:
                await feed.halt()
                let quiet = Self.rules.idle - sync { Date().timeIntervalSince(asked) }
                if quiet > 0 { _ = await gate.wait(since: m, seconds: quiet); continue }
                // 停了好一会儿：断开，不占着人家服务器的连接；手机这会儿快满了的，连存着的也不留
                await feed.close()
                if Self.free() < Self.rules.empty { return drop(mine) }
                _ = await gate.wait(since: m, seconds: 60)
            case .nap(let s):
                _ = await gate.wait(since: m, seconds: s)
            case .go(let at):
                do {
                    let d = try await feed.next(at: at, limit: .max)
                    // 说好还有的却到头了：不再往下收，后面的让人自己去读
                    guard !d.isEmpty else { return freeze(mine) }
                    sync {
                        guard mine == turn else { return }
                        tail.append((end, d))
                        end += Int64(d.count)
                        tailBytes += d.count
                        (trying, misses) = (false, 0)
                    }
                    gate.open()
                    guard flush(mine) else { return }
                } catch {
                    if Task.isCancelled { return }
                    // 断了、忙了的过会儿再来（多半是没有网，隔得越来越久）；不给了的就到此为止
                    guard ExternalFileReader.worthRetry(error) else { return freeze(mine) }
                    // 手上还有的放：服务器说忙的照它说的等，嫌要得太勤的（429）至少歇半分钟，不去惹它
                    let asked = max(error as? ExternalError == .server(429) ? 30 : 0, min(feed.busy ?? 0, 120))
                    sync {
                        guard mine == turn else { return }
                        lost &+= 1
                        misses += 1
                        trying = false
                        retry = Date().addingTimeInterval(max(asked, [2, 5, 10, 20][min(misses, 4) - 1]))
                    }
                    gate.open()
                }
            }
        }
    }

    /// 在 lock 里叫：接下来干什么
    private func order(_ mine: Int) -> Order {
        guard mine == turn, feed != nil else { return .stop }
        resting = false
        if waiting == 0 {
            let most = budget.ahead, have = end - reader
            // 满了以后空出一截再收，不一小口一小口地要
            full = have >= (full ? most - min(16 << 20, most / 10) : most)
            // 停着又一直连不上的，等人接着放、网回来了再说
            if away || full || misses > 3 && Date().timeIntervalSince(asked) > Self.rules.idle * 3 { resting = true; return .hold }
            let left = retry.timeIntervalSinceNow
            if left > 0 { return .nap(left) }
        }
        trying = true
        return .go(end)
    }

    /// 攒够了写下去。false：收完了，或者写不了了
    private func flush(_ mine: Int) -> Bool {
        let (on, list, done, last) = sync { (mine == turn, tail, end >= size, parts.last) }
        guard on else { return false }
        if tailCount(list) >= Self.rules.write || done, let first = list.first {
            var part = last
            if part.map({ $0.count >= max(Self.rules.part, sync { budget.ahead / 16 }) }) ?? true {
                let left = Self.free()
                guard left >= Self.rules.floor else {
                    if left < Self.rules.empty { drop(mine) } else { freeze(mine) }
                    return false
                }
                part = Part(at: first.at, in: Self.root)
            }
            var d = Data()
            d.reserveCapacity(tailCount(list))
            for c in list { d.append(c.data) }
            guard let part, part.write(d, at: first.at - part.at) else { drop(mine); return false }
            let on = sync { () -> Bool in
                guard mine == turn else { return false }
                if parts.last !== part { parts.append(part) }
                part.count += Int64(d.count)
                tail.removeFirst(list.count)
                tailBytes -= d.count
                trim()
                return true
            }
            guard on else { return false }
        }
        if done { finish(mine) }
        return !done
    }

    private func tailCount(_ l: [(at: Int64, data: Data)]) -> Int { l.reduce(0) { $0 + $1.data.count } }

    /// 不再往下收，手上有的照给；后面的由要的人自己去读
    private func finish(_ mine: Int) {
        let old = sync { () -> ExternalFeed? in
            guard mine == turn else { return nil }
            defer { (feed, pump) = (nil, nil) }
            reach = end
            return feed
        }
        gate.open()
        if let old { Task { await old.close() } }
    }

    private func freeze(_ mine: Int) {
        sync { if mine == turn { barred = Date().addingTimeInterval(60) } }
        finish(mine)
    }

    /// 写不进去、读不回来、手机满了：都丢掉，这几分钟不再试
    private func drop(_ mine: Int? = nil) {
        let old = sync { () -> ExternalFeed? in
            // 这会儿已经换了一份：不丢别人的
            if let mine, mine != turn { return nil }
            barred = Date().addingTimeInterval(300)
            return clear()
        }
        gate.open()
        if let old { Task { await old.close() } }
    }
}
