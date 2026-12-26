import Foundation

/// 一件活儿（拆一段、找一个位置）的停止键；读不到时也记在这儿，好知道为什么
final class EngineStop: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var reason: Error?
    private var wake: (@Sendable () -> Void)?

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// 别干了：叫停了，或者读不到了
    var isSet: Bool { sync { flag || reason != nil } }
    var error: Error { sync { reason ?? ExternalError.cancelled } }

    func set() {
        let w = sync { flag = true; return wake }
        w?()
    }

    func fail(_ e: Error) { sync { if reason == nil { reason = e } } }

    /// 叫停时顺便叫醒谁
    func onSet(_ f: @escaping @Sendable () -> Void) { sync { wake = f } }
}

/// 一部片子的字节。画面、声音各读各的，读的多半是同一截：取回来的留在内存里，不从服务器取两遍。
/// FFmpeg 要字节时是堵着等的，所以这里也是：只能在 EngineLane 自己的线程上读
final class EngineSource: @unchecked Sendable {
    /// 顺着往下读时先多取这么多块；内存里最多留这么多块；找位置时一次取几块
    private static let block = 256 << 10, ahead = 16, keep = 320, idle = 20.0

    let size: Int64
    private let file: ExternalFileReader
    private let count: Int
    private let cond = NSCondition()
    private var blocks: [Int: Data] = [:]
    /// 每块最近一次用到是第几回
    private var used: [Int: Int] = [:]
    private var turn = 0
    private var runs: [Run] = []
    private var waiting: [Int: Int] = [:]
    private var broken: [Int: Error] = [:]
    private var closed = false
    private var scout = 2
    /// 只用手上已有的（ExternalAhead 往前多存着的）：没有的等它收到，不为它另开连接。认文件头、索引时除外，最多取这么多
    private var spare: Int64?

    /// 一条连接：从 next 那块起往下取，到 limit 为止（不含）
    private final class Run: @unchecked Sendable {
        var next: Int
        var limit: Int
        let streaming: Bool
        var used = 0
        let gate = ReelGate()
        var task: Task<Void, Never>?
        init(_ next: Int, _ limit: Int, streaming: Bool) { self.next = next; self.limit = limit; self.streaming = streaming }
    }

    init(_ file: ExternalFileReader, local: Bool = false) {
        self.file = file
        spare = local ? 8 << 20 : nil
        size = file.size
        count = Int((size + Int64(Self.block) - 1) / Int64(Self.block))
    }

    private func sync<T>(_ f: () -> T) -> T { cond.lock(); defer { cond.unlock() }; return f() }

    /// 码率高的片子一帧就有一两 MB：找位置时一次多取些，不一趟一趟地问
    func expect(bytesPerSecond n: Double) { sync { scout = max(2, min(8, Int(n / 4 / Double(Self.block)))) } }

    /// 从 pos 起读最多 len 个字节。0 = 文件到头了，负的 = 不读了（叫停了，或者读不到，原因在 stop 里）。
    /// sequential：接着还要往下读
    func read(_ pos: Int64, _ to: UnsafeMutablePointer<UInt8>, _ len: Int, sequential: Bool, _ stop: EngineStop) -> Int {
        guard pos >= 0, pos < size, len > 0 else { return 0 }
        let b = Int(pos / Int64(Self.block)), skip = Int(pos % Int64(Self.block))
        cond.lock()
        defer { cond.unlock() }
        var asked = false
        while true {
            if closed || stop.isSet { return -1 }
            if let d = blocks[b] {
                turn += 1
                used[b] = turn
                if sequential { ahead(of: b) }
                let n = min(len, d.count - skip)
                guard n > 0 else { return 0 }
                d.withUnsafeBytes { if let from = $0.baseAddress { memcpy(to, from + skip, n) } }
                return n
            }
            if asked, let e = broken.removeValue(forKey: b) { stop.fail(e); return -1 }
            if !asked { broken[b] = nil }
            asked = true
            want(b, sequential)
            waiting[b, default: 0] += 1
            cond.wait()
            waiting[b, default: 1] -= 1
            if waiting[b] == 0 { waiting[b] = nil }
        }
    }

    /// 叫醒等着的：有人叫停了
    func wake() { sync { cond.broadcast() } }

    func close() {
        let old = sync { () -> [Run] in
            closed = true
            blocks = [:]
            used = [:]
            defer { runs = [] }
            cond.broadcast()
            return runs
        }
        for r in old { r.task?.cancel(); r.gate.open() }
    }

    // MARK: 取

    /// 等着要的这一块：有连接马上就到的等它，没有就开一条
    private func want(_ b: Int, _ sequential: Bool) {
        if let r = runs.filter({ $0.next <= b && b < ($0.streaming ? $0.next + Self.ahead : $0.limit) }).max(by: { $0.next < $1.next }) {
            use(r, to: sequential ? b + Self.ahead : b + 1)
        } else {
            start(b, sequential)
        }
    }

    /// 顺着往下读的，后面几兆先取着
    private func ahead(of b: Int) {
        guard let next = (b + 1..<min(count, b + 1 + Self.ahead)).first(where: { blocks[$0] == nil }) else { return }
        if let r = runs.filter({ $0.streaming && $0.next <= next && next < $0.next + Self.ahead }).max(by: { $0.next < $1.next }) {
            use(r, to: b + 1 + Self.ahead)
        } else if next <= b + Self.ahead / 2 {
            start(next, true)
        }
    }

    private func use(_ r: Run, to limit: Int) {
        turn += 1
        r.used = turn
        guard r.streaming, min(count, limit) > r.limit else { return }
        r.limit = min(count, limit)
        r.gate.open()
    }

    /// 最多三条：再多就断掉最久没人用的
    private func start(_ b: Int, _ streaming: Bool) {
        if runs.count >= 3, let i = runs.indices.min(by: { runs[$0].used < runs[$1].used }) {
            let old = runs.remove(at: i)
            old.task?.cancel()
            old.gate.open()
            cond.broadcast()
        }
        turn += 1
        let r = Run(b, min(count, b + (streaming ? Self.ahead : scout)), streaming: streaming)
        r.used = turn
        runs.append(r)
        r.task = Task.detached(priority: .userInitiated) { [weak self] in await self?.fetch(r) }
    }

    /// 手上有的才给（听写那条线）
    private func take(_ r: Run) async {
        let block = Int64(Self.block)
        while !Task.isCancelled, r.next < count {
            let m = r.gate.mark
            if sync({ blocks[r.next] != nil }) { break }
            if sync({ r.next >= r.limit }) {
                guard await r.gate.wait(since: m, seconds: Self.idle) else { break }
                continue
            }
            let part = Int64(r.next) * block..<min(size, Int64(r.next + 1) * block)
            let free = file.holds(part) || sync({ () -> Bool in
                guard let s = spare, s > 0 else { return false }
                spare = s - Int64(part.count)
                return true
            })
            if free, let d = try? await file.read(part) { _ = store(r, d, end: true) } else { try? await Task.sleep(nanoseconds: 300_000_000) }
        }
        finish(r)
    }

    /// 认完了：往后只用手上有的
    func settle() { sync { if spare != nil { spare = 0 } } }

    private func fetch(_ r: Run) async {
        if sync({ spare != nil }) { return await take(r) }
        let block = Int64(Self.block)
        var at = Int64(r.next) * block
        if !r.streaming {
            do { _ = store(r, try await file.read(at..<min(size, Int64(r.limit) * block)), end: true) } catch { fail(r, error) }
            return finish(r)
        }
        var body: ExternalBody?, part = Data(), failures = 0, end: Int64?, took: Int64 = 0
        defer { body?.cancel() }
        while !Task.isCancelled {
            let m = r.gate.mark
            // 后面的别的连接已经取过了：接着用它的，不取两遍
            if sync({ blocks[r.next] != nil }) { break }
            if sync({ r.next >= r.limit }) {
                // 够多了，等人往下读；一直没人读就断开，不占着人家服务器的连接
                guard await r.gate.wait(since: m, seconds: Self.idle) else { break }
                continue
            }
            do {
                let d: Data
                // 往前多读的那一截里有的从那儿拿（ExternalAhead）
                if let have = try await file.ahead.next(at: at, limit: size, lead: true) {
                    d = have
                    body?.cancel()
                    body = nil
                } else {
                    let b: ExternalBody
                    if let have = body { b = have } else {
                        b = try await file.open(from: at)
                        body = b
                        end = ExternalFileReader.end(b, from: at)
                    }
                    guard let next = try await b.next() else {
                        body = nil
                        // 说好就给到这儿（一次最多给多少的网盘、光盘里的一截）：不是断了，马上接着要
                        if at == end { end = nil; continue }
                        throw ExternalError.unreachable
                    }
                    d = next
                    took += Int64(d.count)
                }
                failures = 0
                at += Int64(d.count)
                // 这条跟着播放往下读了好一截：交过去接着往前收。画面、声音各读各的，手上那份还有人要就不换
                if let b = body, took >= ExternalAhead.rules.lead, file.ahead.wants(calm: 15), file.ahead.adopt(ExternalFeed(file, b, at: at, end: end), at..<at, size: size, calm: 15) { body = nil }
                part.append(d)
                part = store(r, part, end: at >= size)
                if at >= size { break }
            } catch {
                body?.cancel()
                body = nil
                if Task.isCancelled { break }
                guard failures < 4, ExternalFileReader.worthRetry(error) else { fail(r, error); break }
                failures += 1
                try? await Task.sleep(nanoseconds: [300, 800, 1_600, 3_000][failures - 1] * 1_000_000)
            }
        }
        finish(r)
    }

    /// 够一块的收好，回剩下的零头
    private func store(_ r: Run, _ d: Data, end: Bool) -> Data {
        guard d.count >= Self.block || end else { return d }
        var from = d.startIndex
        sync {
            while from < d.endIndex, d.endIndex - from >= Self.block || end, !closed {
                let to = min(d.endIndex, from + Self.block)
                blocks[r.next] = d.subdata(in: from..<to)
                turn += 1
                used[r.next] = turn
                r.next += 1
                from = to
            }
            while blocks.count > Self.keep, let old = used.min(by: { $0.value < $1.value })?.key {
                blocks[old] = nil
                used[old] = nil
            }
            cond.broadcast()
        }
        return from == d.endIndex ? Data() : d.subdata(in: from..<d.endIndex)
    }

    private func fail(_ r: Run, _ e: Error) {
        sync {
            guard runs.contains(where: { $0 === r }) else { return }
            for b in waiting.keys where b >= r.next && b < r.next + Self.ahead { broken[b] = e }
        }
    }

    private func finish(_ r: Run) {
        sync {
            runs.removeAll { $0 === r }
            cond.broadcast()
        }
    }
}

extension ReelGate {
    /// 最多等这么久；false = 到时候了还没动静
    func wait(since mark: Int, seconds: Double) async -> Bool {
        let from = Date()
        let alarm = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if !Task.isCancelled { self?.open() }
        }
        await wait(since: mark)
        alarm.cancel()
        return Date().timeIntervalSince(from) < seconds
    }
}
