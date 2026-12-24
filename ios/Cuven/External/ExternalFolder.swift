import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 「文件」里的一个文件夹（移动硬盘、「文件」里连着的 SMB 共享、我的 iPhone、iCloud 云盘）当成一处片库。
/// 收清单、认名字和 WebDAV 是同一套（WebDAVClient 把「这里面有什么」改成问 FolderDisk），读影片走的还是外接影片那条路（ExternalHTTP.disk），
/// 差别只在字节从哪儿来。
///
/// 地址写成「folder://<搅过的一串>/<文件夹的名字>」：真正在哪儿只有书签知道，书签在钥匙串里，不出这台设备。
/// 名字在加进来那一刻定下，以后在「文件」里改了名、换了块硬盘重新选取，影片的编号都不变：看到哪儿了还对得上
///
/// 系统那几样（书签、准不准进、内容在不在这台设备上）都从 FolderGate 过：Linux 上拿普通的目录测
protocol FolderGate: Sendable {
    /// 书签 → 现在在哪儿。stale：要换一个新的书签
    func resolve(_ mark: Data) throws -> (url: URL, stale: Bool)
    func bookmark(_ url: URL) throws -> Data
    func enter(_ url: URL) -> Bool
    func leave(_ url: URL)
    /// 哪块盘上的哪个文件夹：换了挂的地方也是同一串
    func seed(_ url: URL) -> String
    func name(_ url: URL) -> String
    /// 只有个名字，内容还在网上（iCloud 云盘、别家的网盘）：一读就要等它整个下完
    func isAway(_ url: URL) -> Bool
    /// 请系统下到这台设备，不等
    func fetch(_ url: URL) throws
    /// 系统说下不了
    func isFailed(_ url: URL) -> Bool
}

/// 正用着的那个文件夹。进去过、用完了要出来：谁还拿着它（正列着的、打开着的影片）就还在里面，都放手了才出来
final class FolderSpot: Sendable {
    let url: URL
    private let gate: FolderGate
    private let entered: Bool

    init(_ url: URL, _ gate: FolderGate) {
        self.url = url
        self.gate = gate
        entered = gate.enter(url)
    }

    deinit { if entered { gate.leave(url) } }
}

/// 排着队做的慢活（列文件夹、读文件）：在自己那条线程上，不占界面和公用的那几条。
/// 共享断了、硬盘睡死了，系统的调用可能一直不回来：到时候先告诉人，它随它去；它没回来以前后来的马上说不行，不往上堆
final class FolderLane: @unchecked Sendable {
    private let q = DispatchQueue(label: "us.cuven.external.folder", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private static let clock = DispatchQueue(label: "us.cuven.external.folder.clock")
    private let lock = NSLock()
    private var stuck = false

    var isStuck: Bool { lock.withLock { stuck } }

    /// 做一件事，最多等这么久。gone：没人等了，做到一半的可以停
    func run<T: Sendable>(within seconds: Double, _ work: @escaping @Sendable (_ gone: () -> Bool) throws -> T) async throws -> T {
        guard !isStuck else { throw ExternalError.unplugged }
        let turn = Turn<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
                turn.wait(c)
                q.async {
                    // 轮到时已经没人等了：不做，也要说一声轮到过，不然刚好这时到点的那一下会当成一直卡着
                    let r = turn.isOver ? nil : Result { try work { turn.isOver } }
                    self.lock.withLock { turn.returned = true; self.stuck = false }
                    if let r { turn.end(r) }
                }
                Self.clock.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    guard turn.end(.failure(ExternalError.unplugged)), let self else { return }
                    self.lock.withLock { if !turn.returned { self.stuck = true } }
                }
            }
        } onCancel: { turn.end(.failure(ExternalError.cancelled)) }
    }

    /// 不用等的（关文件）：共享断了时连关都会卡住
    func later(_ work: @escaping @Sendable () -> Void) { q.async(execute: work) }

    private final class Turn<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<T, Error>?
        /// 还没开始等就取消了的
        private var early: Result<T, Error>?
        private var over = false
        /// 由那条线程的锁管着
        var returned = false

        var isOver: Bool { lock.withLock { over } }

        func wait(_ c: CheckedContinuation<T, Error>) {
            let r: Result<T, Error>? = lock.withLock {
                if early == nil { waiting = c }
                return early
            }
            if let r { c.resume(with: r) }
        }

        /// 头一个说完的算数
        @discardableResult
        func end(_ r: Result<T, Error>) -> Bool {
            lock.lock()
            if over { lock.unlock(); return false }
            over = true
            let c = waiting
            waiting = nil
            if c == nil { early = r }
            lock.unlock()
            c?.resume(with: r)
            return true
        }
    }
}

/// 打开着的一份文件。一份一条线程：一份卡住了不耽误别的；同一份的几处一个个来
final class FolderFile: @unchecked Sendable {
    let size: Int64
    let lane: FolderLane
    private let handle: FileHandle
    private let spot: FolderSpot

    /// 在 lane 上开。顺着链接能走到文件夹外面去的不开
    init(_ url: URL, in spot: FolderSpot, _ lane: FolderLane) throws {
        guard Self.isInside(url, spot.url) else { throw ExternalError.notFound }
        let v = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard v.isRegularFile == true else { throw ExternalError.notFound }
        handle = try FileHandle(forReadingFrom: url)
        size = Int64(try handle.seekToEnd())
        (self.spot, self.lane) = (spot, lane)
    }

    deinit {
        let h = handle, s = spot
        lane.later { withExtendedLifetime(s) { try? h.close() } }
    }

    private static func isInside(_ url: URL, _ top: URL) -> Bool {
        func real(_ u: URL) -> String? {
            guard let p = realpath(u.path, nil) else { return nil }
            defer { free(p) }
            return String(cString: p)
        }
        // 找不到的不在这儿说，下面打开时自然有错
        guard let at = real(url), let root = real(top) else { return true }
        return at.hasPrefix(root == "/" ? "/" : root + "/")
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        let h = handle
        return try await lane.run(within: 25) { _ in
            try h.seek(toOffset: UInt64(range.lowerBound))
            // 一次不一定给够（网络上的共享）
            var out = Data()
            while out.count < range.count, let d = try h.read(upToCount: range.count - out.count), !d.isEmpty { out.append(d) }
            // 比打开时短了：那边正在换文件
            guard out.count == range.count else { throw ExternalError.notFound }
            return out
        }
    }
}

/// 一个文件夹的出口：手上有书签，用到时才去找它在哪儿，闲两分钟就放手（放着片时播放器攒够了会歇一会儿，不算闲）
actor FolderDisk: FolderLister {
    private let gate: FolderGate
    private var mark: Data?
    /// 书签旧了，换了新的（原来的、新的）
    private let renewed: (@Sendable (Data, Data) -> Void)?
    private let lane = FolderLane()
    private var spot: Task<FolderSpot, Error>?
    /// 读着的几份：接着往下读不用每次重开
    private var files: [(href: String, file: FolderFile)] = []
    /// 卡着没回来的那几条线程：再开也是一起卡住
    private var jams: [FolderLane] = []
    private var closed = false
    private var used = Date()
    private var idle: Task<Void, Never>?

    init(_ mark: Data?, gate: FolderGate = FolderSystem.gate, renewed: (@Sendable (Data, Data) -> Void)? = nil) {
        self.mark = mark
        self.gate = gate
        self.renewed = renewed
    }

    /// 不用了（移除了、换了人、重新选取了）
    nonisolated func close() { Task { await shut() } }

    private func shut() {
        closed = true
        idle?.cancel()
        (spot, files) = (nil, [])
    }

    // MARK: 在哪儿

    private func root() async throws -> FolderSpot {
        guard !closed else { throw ExternalError.cancelled }
        rest()
        if let spot { return try await spot.value }
        // 换了手机、从备份恢复的：书签没跟过来
        guard let mark else { throw ExternalError.unpicked }
        let gate = gate, lane = lane
        let t = Task { () throws -> FolderSpot in
            let r = try await lane.run(within: 20) { _ -> (FolderSpot, Data?) in
                do {
                    let r = try gate.resolve(mark), s = FolderSpot(r.url, gate)
                    // 换书签要在里面才换得了
                    return (s, r.stale ? try? gate.bookmark(r.url) : nil)
                } catch { throw Self.isBroken(error) ? ExternalError.unpicked : ExternalError.unplugged }
            }
            if let new = r.1 { self.renew(new) }
            return r.0
        }
        spot = t
        do { return try await t.value } catch {
            if spot == t { spot = nil }
            throw error
        }
    }

    private func renew(_ d: Data) {
        guard let old = mark, !closed else { return }
        mark = d
        renewed?(old, d)
    }

    private func drop() { (spot, files) = (nil, []) }

    private func rest() {
        used = Date()
        guard idle == nil else { return }
        idle = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard await self?.settle() == false else { return }
            }
        }
    }

    private func settle() async -> Bool {
        guard Date().timeIntervalSince(used) >= 110 else { return false }
        drop()
        idle = nil
        return true
    }

    /// 「/名字/里面/一部.mkv」→ 真的在哪儿。第一截是加进来时的名字，不管现在叫什么。
    /// 只拼字、不碰硬盘（没写 isDirectory 的，系统会先去看一眼是不是文件夹）：这里不在 lane 上，共享卡死了没人管得了它
    private nonisolated static func place(_ href: String, _ top: URL) throws -> URL {
        var u = top
        for p in href.split(separator: "/").dropFirst() {
            guard let s = String(p).removingPercentEncoding, !s.isEmpty, s != ".", s != "..", !s.contains("/"), !s.utf8.contains(0) else { throw ExternalError.notFound }
            u.appendPathComponent(s, isDirectory: false)
        }
        return u
    }

    // MARK: 出错

    private nonisolated static func isBroken(_ e: Error) -> Bool {
        let e = e as NSError
        // 书签本身坏了才要人重新选取；别的多半是硬盘没插，插上就好
        return e.domain == NSCocoaErrorDomain && e.code == 259
    }

    /// 出了错：是整个文件夹不在了（硬盘拔了、共享断了），还是只有这一样
    private func judge(_ error: Error, _ s: FolderSpot?, top: Bool = false) async -> ExternalError {
        if error is CancellationError || Task.isCancelled { return .cancelled }
        if let e = error as? ExternalError, e != .notFound {
            if e == .unplugged { drop() }
            return e
        }
        guard let s, (try? await lane.run(within: 10, { _ in FileManager.default.fileExists(atPath: s.url.path) })) == true else {
            drop()
            return .unplugged
        }
        if error as? ExternalError == .notFound { return top ? .unplugged : .notFound }
        let e = error as NSError, code = (e.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil } ?? (e.domain == NSPOSIXErrorDomain ? e.code : 0)
        switch (e.domain == NSCocoaErrorDomain ? e.code : 0, code) {
        case (257, _), (_, Int(EACCES)), (_, Int(EPERM)): return top ? .unpicked : .forbidden
        case (4, _), (260, _), (_, Int(ENOENT)): return top ? .unplugged : .notFound
        default: return top ? .unplugged : .badResponse
        }
    }

    // MARK: 列

    private static let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
    /// 看着是文件夹、其实是一份东西的。系统认得的有 isPackage，没装那个 App 的认不出
    private static let packages: Set<String> = ["app", "bundle", "framework", "photoslibrary", "photolibrary", "tvlibrary", "musiclibrary", "imovielibrary", "fcpbundle", "fcpproject",
                                                "logicx", "sparsebundle", "backupbundle", "xcodeproj", "rtfd", "download"]

    func list(_ folder: WebDAVClient.Place, top: Bool) async throws -> [WebDAVClient.Entry] {
        var s: FolderSpot?
        do {
            let now = try await root()
            s = now
            let dir = try Self.place(folder.href, now.url)
            // 一直拿着 now：列完以前不从文件夹里出来
            let l = try await lane.run(within: 60) { gone in try withExtendedLifetime(now) { try Self.read(dir, folder, gone) } }
            // 硬盘拔了，有的还留着一个空的在那儿：重新找一遍，找得到才当真是空的
            if l.isEmpty, top {
                drop()
                _ = try await root()
            }
            return l
        } catch { throw await judge(error, s, top: top) }
    }

    private nonisolated static func read(_ dir: URL, _ folder: WebDAVClient.Place, _ gone: () -> Bool) throws -> [WebDAVClient.Entry] {
        let all = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: []), want = Set(keys)
        let href = folder.href.hasSuffix("/") ? folder.href : folder.href + "/", path = folder.path == "/" ? "" : folder.path
        let stamp = ISO8601DateFormatter()
        var out: [WebDAVClient.Entry] = [], blind: Error?
        for u in all {
            if gone() { throw ExternalError.cancelled }
            var name = u.lastPathComponent, stub = false
            // 还没下来的，老的 iCloud 云盘放的是一个「.名字.icloud」
            if name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 { (name, stub) = (String(name.dropFirst().dropLast(7)), true) }
            if ExternalNaming.isSystem(name) { continue }
            let v: URLResourceValues
            do { v = try u.resourceValues(forKeys: want) } catch { blind = error; continue }
            // 链接不跟：指到外面的不该看，指到里面的已经列着了
            if v.isSymbolicLink == true { continue }
            let isFolder = v.isDirectory == true
            // 没有后缀的不算包：蓝光的 BDMV，系统可能也说是一份东西
            let ext = (name as NSString).pathExtension.lowercased()
            if isFolder ? !ext.isEmpty && (v.isPackage == true || packages.contains(ext)) : v.isRegularFile != true { continue }
            out.append(.init(href: href + WebDAVClient.encode(name), path: path + "/" + name.precomposedStringWithCanonicalMapping, name: name.precomposedStringWithCanonicalMapping,
                             isFolder: isFolder, size: isFolder || stub ? nil : v.fileSize.map(Int64.init), modified: v.contentModificationDate.map(stamp.string)))
        }
        // 名字列出来了、看哪样都看不到：正列着时硬盘拔了。不能当成里面就这几样
        if let blind, !FileManager.default.fileExists(atPath: dir.path) { throw blind }
        return out
    }

    // MARK: 在不在这台设备上

    func isHere(_ url: URL) async throws -> Bool {
        try await ask(url) { u, gate in
            if gate.isAway(u) || Self.isStub(u) { return false }
            guard FileManager.default.fileExists(atPath: u.path) else { throw ExternalError.notFound }
            return true
        }
    }

    /// 请系统下下来
    func fetch(_ url: URL) async throws { try await ask(url) { u, gate in try gate.fetch(u) } }

    func isFailed(_ url: URL) async throws -> Bool { try await ask(url) { u, gate in gate.isFailed(u) } }

    private nonisolated static func isStub(_ u: URL) -> Bool {
        let f = FileManager.default
        return !f.fileExists(atPath: u.path) && f.fileExists(atPath: u.deletingLastPathComponent().appendingPathComponent(".\(u.lastPathComponent).icloud").path)
    }

    private func ask<T: Sendable>(_ url: URL, _ f: @escaping @Sendable (URL, FolderGate) throws -> T) async throws -> T {
        var s: FolderSpot?
        do {
            let now = try await root(), gate = gate, at = try Self.place(Self.href(url), now.url)
            s = now
            return try await lane.run(within: 20) { _ in try withExtendedLifetime(now) { try f(at, gate) } }
        } catch { throw await judge(error, s) }
    }

    // MARK: 读

    private nonisolated static func href(_ url: URL) -> String { URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path }

    /// 影片、字幕都从这里取：要一截给一截（206），没说要哪一截的给整份（200）
    func open(_ request: URLRequest) async throws -> ExternalBody {
        guard let url = request.url else { throw ExternalError.badAddress }
        let href = Self.href(url), size = try await steady { try await self.file(href).size }
        let part = Self.range(request.value(forHTTPHeaderField: "Range"), size), from = part?.lowerBound ?? 0, to = part?.upperBound ?? size
        guard from < to || part == nil else {
            return ExternalBody(HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: ["Content-Range": "bytes */\(size)"])!, url) { nil }
        }
        var head = ["Content-Length": "\(to - from)"]
        if part != nil { head["Content-Range"] = "bytes \(from)-\(to - 1)/\(size)" }
        let at = Cursor(from)
        return ExternalBody(HTTPURLResponse(url: url, statusCode: part == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: head)!, url) {
            let start = at.value
            guard start < to else { return nil }
            let d = try await self.read(href, start..<min(to, start + (1 << 20)), size)
            at.value = start + Int64(d.count)
            return d
        }
    }

    /// 一个回应读到哪儿了。只有等着它的那一处动它
    private final class Cursor: @unchecked Sendable {
        var value: Int64
        init(_ v: Int64) { value = v }
    }

    private func read(_ href: String, _ range: Range<Int64>, _ size: Int64) async throws -> Data {
        try await steady {
            let f = try await self.file(href)
            // 读到一半换成了另一份
            guard f.size == size else { throw ExternalError.notFound }
            do { return try await f.read(range) } catch {
                await self.lost(f)
                throw error
            }
        }
    }

    /// 抖了一下的（共享刚重新连上、硬盘刚转起来）：歇一会儿再来，最多两次。真的没了的、等了好久的马上说
    private func steady<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        let began = Date()
        for wait in [0.5, 1.5, 0] {
            do { return try await body() } catch {
                let e = await judge(error, try? await root())
                guard wait > 0, e == .unplugged || e == .badResponse, Date().timeIntervalSince(began) < 10 else { throw e == .badResponse ? ExternalError.unplugged : e == .notFound ? ExternalError.removed : e }
                do { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) } catch { throw ExternalError.cancelled }
            }
        }
        throw ExternalError.unplugged
    }

    private func file(_ href: String) async throws -> FolderFile {
        rest()
        if let f = files.first(where: { $0.href == href })?.file, !f.lane.isStuck { return f }
        jams.removeAll { !$0.isStuck }
        guard jams.count < 3 else { throw ExternalError.unplugged }
        let s = try await root(), at = try Self.place(href, s.url), lane = FolderLane(), gate = gate
        do {
            let f = try await lane.run(within: 25) { _ in
                // 不在这台设备上的不碰：一开就要等它下完
                guard !gate.isAway(at), !Self.isStub(at) else { throw ExternalError.fetching }
                return try FolderFile(at, in: s, lane)
            }
            if closed { throw ExternalError.cancelled }
            files.removeAll { $0.href == href }
            files.append((href, f))
            if files.count > 3 { files.removeFirst() }
            return f
        } catch {
            if lane.isStuck { jams.append(lane) }
            throw error
        }
    }

    private func lost(_ f: FolderFile) {
        files.removeAll { $0.file === f }
        if f.lane.isStuck { jams.append(f.lane) }
    }

    /// 「bytes=0-99」「bytes=100-」；没写、看不懂的是 nil
    private nonisolated static func range(_ header: String?, _ size: Int64) -> Range<Int64>? {
        guard let h = header, h.hasPrefix("bytes=") else { return nil }
        let p = h.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 2, let a = Int64(p[0]), a >= 0 else { return nil }
        let end = Int64(p[1]).map { min($0, size - 1) + 1 } ?? size
        return a..<max(a, end)
    }
}

extension ExternalHTTP: FolderTransport {
    var lister: FolderLister? { disk }
}
