import Foundation
import Network
import UIKit

// MARK: - 本机代理（只听 127.0.0.1）：「立即播放」时播放器从这里取这部片的 HLS
//
// 地址：http://127.0.0.1:<端口>/c/<影片编号>/<Worker 那边 /hls/<签名>/ 后面的那一截>。主列表、二级列表里都是相对地址，
// 播放器自己会拼到代理上，内容一个字不用改：
// · 本机有的（预先缓存下好的、之前边看边存下的）直接从本机出，支持 Range；出之前看一眼对不对（空的、坏的删掉，这次去 Worker 取）；
// · 没有的去 Worker 取，边转给播放器边写进缓存（下完整了、大小和内容都对才算数），下次就有了；后台下载正在下这一段就先等它一会儿；
//   还没回播放器之前遇到断网、超时、5xx：隔一会儿再取（最多约 20 秒）；签名过期（401 / 403）重新签一次再取；
//   已经回了、中途断了：直接掐断连接（播放器知道这一段没取完，会自己再要），不让半截分段被当成完整的；
//   字幕取不到给一份空的（不让播放器为字幕停下来），字幕的列表取不到就照本机的视频列表现做一份；
// · 没网时放的（Precache.offlinePlaybackURL）：主列表出存好的那份、不列本机没有的音轨；缺的不去取、马上回，网回来了再照常取；
// · 主列表每次都问一次 Worker（在线字幕会变）；存着上次的就最多等 2 秒，问不到 / 太慢就用存下的；
// · 播放器要到了第几段视频，告诉 Precache：后台下载跟到那儿往后接着下（PrecacheEvents.requested）。
// 只接受本机的连接；不认识的路径、带「..」的一律 404。
// 端口尽量一直是同一个（记在本机）：App 挂起时系统会把监听收掉，回到前台、监听出错时马上重开（先用原来的端口），
// 真换了端口发 cuvenProxyPortChanged（播放器从当前位置重新接上）。
//
// 另一条路径 /x/<编号>/…：「改进兼容性」（Compat.swift）。只经手主列表、视频的二级列表、初始化分段（改了标记再给播放器），
// 媒体分段照旧直接去取（主列表那一层可以是 Worker，也可以是上面这条 /c/ 代理）。
//
// 第三条 /e/<令牌>/…：外接影片库（用户自己加的 WebDAV / Emby / Jellyfin）。原文件从用户的服务器读过来，在本机换成播放器认得的样子
// （External/ExternalReel.swift）；这里只收请求、认令牌，回应在 ReelConnection 里边算边写。
// 隔空播放时电视自己来取，连不到 127.0.0.1：另有一个局域网里的监听，只给这一条路（AirPlayServer.swift）。

extension Notification.Name {
    /// 本机代理换了端口（监听被系统收了、原来的端口又用不了）：userInfo ["old": UInt16, "new": UInt16]，在主线程发
    static let cuvenProxyPortChanged = Notification.Name("cuven.proxy.portChanged")
}

final class PrecacheServer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = PrecacheServer()

    /// 所有状态都只在这条队列上动
    private let q = DispatchQueue(label: "us.cuven.precache.server")
    private var listener: NWListener?
    /// 现在能连的端口（0 = 还没开好）
    private var port: UInt16 = 0
    /// 这次运行里上一回开好的端口：重开以后不一样了才发通知
    private var livePort: UInt16 = 0
    /// 记在本机的端口：重开时先用它
    private var savedPort: UInt16 = 0
    private var listenAt: Date?
    /// 连着开不起来的次数（前两回用原来的端口，再往后让系统随便给一个）
    private var listenFails = 0
    private var listenPending = false
    /// 这一个监听开在记下的端口上：开好以后先自检一次再用
    private var verifyFixed = false
    /// 最近一次确认接得上（接到了连接、自检通过）
    private var lastAlive: Date?
    /// 最近一分钟里监听开好以后又丢掉的时刻：太频繁就不自己重开了（等下一次有人要）
    private var losses: [Date] = []
    /// 有人用过代理：监听要一直开着（回到前台、出错时重开）
    private var wanted = false
    private var waiters: [UUID: CheckedContinuation<UInt16?, Never>] = [:]
    /// 影片编号 → Worker 那边的 /hls/<签名>/
    private var upstream: [String: URL] = [:]
    /// 没网时放的那几部（setOffline）
    private var offline = Set<String>()
    private var relays: [Int: Relay] = [:]
    /// 正在写缓存的（编号|相对路径）：同一个文件同时只有一路在写
    private var writers = Set<String>()
    /// 改进兼容性：编号 → 原来的主列表地址；改好的初始化分段（播放器可能带 Range 来要好几次）
    private var compatMasters: [String: URL] = [:]
    /// 这一份是不是增强级（Compat.swift）
    private var compatEnhanced: Set<String> = []
    private var compatOrder: [String] = []
    private var compatInits: [String: Data] = [:]
    /// 外接影片（ExternalPlayback）：令牌 → 谁来回
    private var reels: [String: ReelService] = [:]

    private static let portKey = "cuven_proxy_port"
    private static let m3u8 = "application/vnd.apple.mpegurl"
    private static let crlf = Data([13, 10])

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.httpMaximumConnectionsPerHost = 6
        let oq = OperationQueue()
        oq.maxConcurrentOperationCount = 1
        oq.underlyingQueue = q
        return URLSession(configuration: cfg, delegate: self, delegateQueue: oq)
    }()

    private override init() {
        super.init()
        let saved = UserDefaults.standard.integer(forKey: Self.portKey)
        if (1024...65535).contains(saved) { savedPort = UInt16(saved) }
        Task { @MainActor [weak self] in self?.observeLifecycle() }
    }

    /// 一个边取边转的请求（Worker 那边可能要取好几回：重试、重新签名）
    fileprivate final class Relay: @unchecked Sendable {
        let conn: NWConnection
        let id: String
        let rel: String
        let headOnly: Bool
        let range: ByteRange?
        let began = Date()
        var task: URLSessionDataTask?
        /// 重试过几回
        var attempt = 0
        /// 签名重新取过了（只取一次）
        var renewed = false
        /// 播放器那头已经断了
        var gone = false
        var ended = false
        var part: URL?
        var out: FileHandle?
        /// 这一路在写缓存（占着 writers 里那一格）
        var writer = false
        var started = false
        /// 长度不知道：分块发，最后那一块只在取完整了才发
        var chunked = false
        var expected: Int64 = -1
        var received: Int64 = 0

        var key: String { id + "|" + rel }
        var ranged: Bool { range != nil }
        var isVTT: Bool { rel.hasSuffix(".vtt") }

        init(conn: NWConnection, id: String, rel: String, headOnly: Bool, range: ByteRange?) {
            self.conn = conn
            self.id = id
            self.rel = rel
            self.headOnly = headOnly
            self.range = range
        }
    }

    /// 只在 q 上用：几条路里谁先到谁算（主列表：Worker 回了 / 2 秒到了用存下的；自检：回了 / 超时）
    fileprivate final class Once: @unchecked Sendable {
        private var done = false
        func claim() -> Bool {
            if done { return false }
            done = true
            return true
        }
    }

    /// 「bytes=0-1023」「bytes=100-」「bytes=-500」
    fileprivate struct ByteRange {
        var start: Int64?
        var end: Int64?
        var header: String

        init?(_ s: String) {
            let v = s.trimmingCharacters(in: .whitespaces)
            guard v.lowercased().hasPrefix("bytes="), !v.contains(",") else { return nil }
            let parts = v.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            start = Int64(parts[0].trimmingCharacters(in: .whitespaces))
            end = Int64(parts[1].trimmingCharacters(in: .whitespaces))
            guard start != nil || end != nil else { return nil }
            header = v
        }

        func resolve(size: Int64) -> (from: Int64, to: Int64)? {
            // 空文件没有能给的字节（不然「bytes=-500」会算出 0…-1，切数据时越界）
            guard size > 0 else { return nil }
            if let s = start {
                let e = min(end ?? size - 1, size - 1)
                return s <= e ? (s, e) : nil
            }
            guard let n = end, n > 0 else { return nil }
            return (max(0, size - n), size - 1)
        }
    }

    // MARK: 启动

    func setUpstream(id: String, base: URL) {
        q.async { self.upstream[id] = base }
    }

    /// 这一部现在是没网时放的。和有没有上游地址分开记：联网时下载、放过的，地址还留着，后台重新签名也会补上，
    /// 只看地址的话就去问 Worker、白等一二十秒，还把本机没有的音轨也列给播放器
    func setOffline(id: String, _ on: Bool) {
        q.async { if on { self.offline.insert(id) } else { self.offline.remove(id) } }
    }

    /// 改进兼容性：给播放器的主列表地址换成本机的（开不起来就是 nil，照原样播）。enhanced：增强级（多去掉 HDR / HDCP 标记、杜比 8 档按 HDR10 放）
    func compatURL(master: URL, enhanced: Bool = false) async -> URL? {
        guard let port = await start() else { return nil }
        let token = String(format: "%08x%08x", UInt32.random(in: .min ... .max), UInt32.random(in: .min ... .max))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            q.async {
                self.compatMasters[token] = master
                if enhanced { self.compatEnhanced.insert(token) }
                self.compatOrder.append(token)
                while self.compatOrder.count > 6 {
                    let old = self.compatOrder.removeFirst()
                    self.compatMasters[old] = nil
                    self.compatEnhanced.remove(old)
                    self.compatInits = self.compatInits.filter { !$0.key.hasPrefix(old + "/") }
                }
                c.resume()
            }
        }
        return URL(string: "http://127.0.0.1:\(port)/x/\(token)/master.m3u8")
    }

    /// 一次性的令牌（十六进制）：只有拿到地址的播放器猜得到
    static func newToken() -> String {
        String(format: "%08x%08x%08x", UInt32.random(in: .min ... .max), UInt32.random(in: .min ... .max), UInt32.random(in: .min ... .max))
    }

    /// 外接影片：/e/<token>/ 后面的都交给它
    func mount(_ reel: ReelService, token: String) {
        q.async { self.reels[token] = reel }
    }

    func unmount(token: String) {
        q.async { self.reels[token] = nil }
    }

    /// 这个令牌是哪一部（局域网那个监听问的，AirPlayServer）：只有外接影片，别的它拿不到。done 在 q 上叫
    func reel(_ token: String, _ done: @escaping @Sendable (ReelService?) -> Void) {
        q.async { done(self.reels[token]) }
    }

    /// 开起来（已经开着、接得上就直接给端口）；最多等 3 秒左右，还没好就是 nil（这次走网上）
    func start() async -> UInt16? {
        await withCheckedContinuation { (c: CheckedContinuation<UInt16?, Never>) in
            q.async { self.ensure(fresh: 5, wait: 3, waiter: c) }
        }
    }

    /// 确认监听活着、接得上（播放器出错时、回到前台时）：自己连一下，连不上就重开（先用原来的端口）。
    /// 返回能用的端口；开不起来是 nil。最多约 3 秒
    func revalidate() async -> UInt16? {
        await withCheckedContinuation { (c: CheckedContinuation<UInt16?, Never>) in
            q.async { self.ensure(fresh: 0.5, wait: 2.2, waiter: c) }
        }
    }

    /// 清除缓存（Stores.clearCaches）：改好的初始化分段丢掉（下次重新取、重新改）；监听当场自检，接不上就重开（先用原来的端口）。
    /// 好好的不动：正在画中画里放的不会断一下
    func reset() {
        q.async {
            self.compatInits = [:]
            guard self.wanted else { return }
            Perf.log("proxy: reset")
            self.ensure(fresh: 0, wait: 0, waiter: nil)
        }
    }

    @MainActor
    private func observeLifecycle() {
        let nc = NotificationCenter.default
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            _ = nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.foreground() }
        }
    }

    /// 回到前台：App 挂起时系统可能把监听收了（端口看着还在，其实接不上）——用过代理的话自检一下，不行就重开
    private func foreground() {
        q.async {
            guard self.wanted else { return }
            self.ensure(fresh: 1, wait: 0, waiter: nil)
        }
    }

    /// 监听要开着、接得上：没开就开；开着、刚接过连接（fresh 秒内）就算好；不然自己连一下 /ping，连不上关掉重开。
    /// waiter：等结果的那一位，各自最多等 wait 秒（到了就给现在的端口或者 nil，不会一直挂着）
    private func ensure(fresh: TimeInterval, wait: TimeInterval, waiter: CheckedContinuation<UInt16?, Never>?) {
        wanted = true
        if let l = listener, port != 0, case .ready = l.state {
            if let t = lastAlive, Date().timeIntervalSince(t) < fresh {
                waiter?.resume(returning: port)
                return
            }
            let p = port
            probe(p) { ok in
                if ok {
                    self.lastAlive = Date()
                    waiter?.resume(returning: p)
                    return
                }
                // 端口还在、却接不上了（App 挂起时系统把监听收了）：关掉重开
                Perf.log("proxy: self-check failed, relisten")
                if self.listener === l { self.dropListener() }
                if self.listener == nil {
                    self.listenFails = 0
                    self.scheduleListen(after: 0.15)
                }
                if let waiter { self.addWaiter(waiter, wait) }
            }
            return
        }
        if listener != nil {
            // 开着却不在 ready，或者开了 3 秒还没好：重开
            if port != 0 || Date().timeIntervalSince(listenAt ?? .distantPast) > 3 {
                dropListener()
                listenFails = 0
                scheduleListen(after: 0.15)
            }
        } else if !listenPending {
            listenFails = 0
            listen()
        }
        if let waiter { addWaiter(waiter, wait) }
    }

    private func addWaiter(_ c: CheckedContinuation<UInt16?, Never>, _ wait: TimeInterval) {
        let key = UUID()
        waiters[key] = c
        q.asyncAfter(deadline: .now() + max(0.1, wait)) {
            guard let c = self.waiters.removeValue(forKey: key) else { return }
            c.resume(returning: self.port != 0 ? self.port : nil)
        }
    }

    private func flush(_ p: UInt16?) {
        let w = waiters
        waiters = [:]
        for c in w.values { c.resume(returning: p) }
    }

    private func listen() {
        let params = NWParameters.tcp
        // 先用上次的端口（播放器手里的地址还是它）；连着两回开不起来（被占了）再让系统随便给一个
        let fixed: NWEndpoint.Port? = listenFails < 2 && savedPort >= 1024 ? NWEndpoint.Port(rawValue: savedPort) : nil
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: fixed ?? .any)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return listenFailed() }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            self.listenerChanged(state, l)
        }
        listener = l
        port = 0
        listenAt = Date()
        verifyFixed = fixed != nil
        l.start(queue: q)
    }

    private func dropListener() {
        guard let l = listener else { return }
        listener = nil
        port = 0
        l.stateUpdateHandler = nil
        l.newConnectionHandler = nil
        l.cancel()
    }

    private func scheduleListen(after d: TimeInterval) {
        guard !listenPending else { return }
        listenPending = true
        q.asyncAfter(deadline: .now() + d) {
            self.listenPending = false
            if self.listener == nil { self.listen() }
        }
    }

    /// 开不起来：隔一会儿再开（0.15、0.5、1.5 秒）；都不行就等下一次有人要（等着的先给 nil，这次走网上）
    private func listenFailed() {
        listenFails += 1
        let delays: [TimeInterval] = [0.15, 0.5, 1.5]
        guard wanted, listenFails <= delays.count else {
            Perf.log("proxy: listen failed")
            flush(nil)
            return
        }
        scheduleListen(after: delays[listenFails - 1])
    }

    private func listenerChanged(_ state: NWListener.State, _ l: NWListener) {
        guard listener === l else { return }
        switch state {
        case .ready:
            guard let p = l.port?.rawValue, p != 0 else { return }
            guard verifyFixed else { return becameReady(p) }
            verifyFixed = false
            // 开在记下的端口上：先自己连一下再用（别的 App 也在听这个端口时，连过去的不是这里——记着它下次启动也一样坏）；
            // 不通就让系统换一个端口
            probe(p) { ok in
                guard self.listener === l, self.port == 0 else { return }
                if ok { return self.becameReady(p) }
                Perf.log("proxy: saved port unusable")
                self.dropListener()
                self.listenFails = 2
                self.scheduleListen(after: 0.15)
            }
        case .failed, .waiting:
            // App 在后台被系统收了监听、端口被占了：马上重开（先用原来的端口）
            let wasReady = port != 0
            dropListener()
            if wasReady {
                let now = Date()
                losses = losses.filter { now.timeIntervalSince($0) < 60 } + [now]
                guard wanted, losses.count <= 5 else {
                    Perf.log("proxy: listener keeps failing")
                    return
                }
                Perf.log("proxy: listener lost, relisten")
                listenFails = 0
                scheduleListen(after: 0.15)
            } else {
                listenFailed()
            }
        case .cancelled:
            listener = nil
            port = 0
        default:
            break
        }
    }

    /// 监听开好了、接得上：记下端口，等着的都给它；和上次开好的不一样就告诉播放器
    private func becameReady(_ p: UInt16) {
        port = p
        listenFails = 0
        lastAlive = Date()
        if livePort != 0, livePort != p {
            // 原来的端口回不去了：播放器手里的地址作废，告诉它（Player 从当前位置重新接上）
            Perf.log("proxy: port changed")
            let old = livePort
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .cuvenProxyPortChanged, object: nil, userInfo: ["old": old, "new": p])
            }
        }
        livePort = p
        if savedPort != p {
            savedPort = p
            UserDefaults.standard.set(Int(p), forKey: Self.portKey)
        }
        flush(p)
    }

    /// 自检：自己连一下 /ping，0.8 秒内要回 204。done 在 q 上叫
    private func probe(_ p: UInt16, _ done: @escaping (Bool) -> Void) {
        guard let ep = NWEndpoint.Port(rawValue: p) else { return done(false) }
        let c = NWConnection(host: .ipv4(.loopback), port: ep, using: .tcp)
        let once = Once()
        let finish: (Bool) -> Void = { ok in
            guard once.claim() else { return }
            c.stateUpdateHandler = nil
            c.cancel()
            done(ok)
        }
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                c.send(content: Data("HEAD /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8),
                       completion: .contentProcessed { _ in })
                c.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, _, _ in
                    finish(data.map { String(decoding: $0, as: UTF8.self).hasPrefix("HTTP/1.1 204") } ?? false)
                }
            case .failed, .waiting, .cancelled:
                finish(false)
            default:
                break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 0.8) { finish(false) }
    }

    // MARK: 一个连接

    private func accept(_ c: NWConnection) {
        lastAlive = Date()
        c.start(queue: q)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 32 << 10) { [weak self] data, _, done, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data([13, 10, 13, 10])) {
                self.handle(c, String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil || buf.count > 64 << 10 {
                c.cancel()
            } else {
                self.read(c, buf)
            }
        }
    }

    private func handle(_ c: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count >= 2 else { return status(c, 400) }
        let method = first[0].uppercased()
        guard method == "GET" || method == "HEAD" else { return status(c, 405) }
        let headOnly = method == "HEAD"
        var range: ByteRange?
        for l in lines.dropFirst() where l.lowercased().hasPrefix("range:") {
            range = ByteRange(String(l.dropFirst(6)))
        }
        let path = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        // 自检（probe）：接得上就回 204
        if path == "/ping" { return status(c, 204) }
        let comps = path.split(separator: "/").map(String.init)
        if comps.count >= 3, comps[0] == "x" {
            let token = comps[1], rel = comps.dropFirst(2).joined(separator: "/")
            guard !token.isEmpty, token.allSatisfy(\.isHexDigit), PrecacheFiles.safe(rel) else { return status(c, 404) }
            return compat(c, token: token, rel: rel, range: range, headOnly: headOnly)
        }
        if comps.count >= 3, comps[0] == "e" {
            // 后面那一截原样交过去（转服务器转码的那种，路径和问号后面的都要照搬），「..」不认
            let token = comps[1], lead = "/e/\(token)/"
            guard let reel = reels[token], path.hasPrefix(lead), !comps.contains("..") else { return status(c, 404) }
            let query = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first.map(String.init)
            return ReelConnection.serve(c, reel, rel: String(path.dropFirst(lead.count)), query: query, range: range?.header, headOnly: headOnly)
        }
        guard comps.count >= 3, comps[0] == "c" else { return status(c, 404) }
        let id = comps[1], rel = comps.dropFirst(2).joined(separator: "/")
        guard !id.isEmpty, id.allSatisfy(\.isHexDigit), PrecacheFiles.safe(rel), !rel.hasSuffix(".part") else { return status(c, 404) }
        if rel == "master.m3u8" { return master(c, id: id, headOnly: headOnly) }
        if rel.contains("/v/") { PrecacheEvents.requested(id: id, rel: rel) }
        let file = PrecacheFiles.file(id, rel)
        if FileManager.default.fileExists(atPath: file.path) {
            if PrecacheCheck.file(file, rel: rel) { return serve(c, file, rel: rel, range: range, headOnly: headOnly) }
            // 本机这份是空的 / 坏的（以前存下的半截、不像样的回包）：删掉，这次去 Worker 取，边转边存一份好的
            let size = PrecacheFiles.size(file)
            try? FileManager.default.removeItem(at: file)
            PrecacheEvents.dropped(id: id, rel: rel, size: size)
            Perf.log("proxy: dropped a bad cached file")
        }
        missing(c, id: id, rel: rel, range: range, headOnly: headOnly)
    }

    /// 本机没有：后台下载正在下这一个（分段、初始化分段）就先等它，最多 8 秒，下好了从本机出（同一段不取两遍）；不然去 Worker 取
    private func missing(_ c: NWConnection, id: String, rel: String, range: ByteRange?, headOnly: Bool) {
        guard rel.hasSuffix(".m4s") || rel.hasSuffix(".mp4") else {
            return relay(c, id: id, rel: rel, range: range, headOnly: headOnly)
        }
        Task { @MainActor in
            let busy = Precache.shared.isDownloading(id: id, rel: rel)
            self.q.async {
                if busy {
                    self.awaitDownload(c, id: id, rel: rel, range: range, headOnly: headOnly, until: Date().addingTimeInterval(8))
                } else {
                    self.relay(c, id: id, rel: rel, range: range, headOnly: headOnly)
                }
            }
        }
    }

    private func awaitDownload(_ c: NWConnection, id: String, rel: String, range: ByteRange?, headOnly: Bool, until: Date) {
        switch c.state {
        case .failed, .cancelled:
            c.cancel()
            return
        default:
            break
        }
        let file = PrecacheFiles.file(id, rel)
        if FileManager.default.fileExists(atPath: file.path), PrecacheCheck.file(file, rel: rel) {
            return serve(c, file, rel: rel, range: range, headOnly: headOnly)
        }
        guard Date() < until else { return relay(c, id: id, rel: rel, range: range, headOnly: headOnly) }
        q.asyncAfter(deadline: .now() + 0.25) {
            // 后台那一份不在下了（下好了、失败了、被取消了）：再看一眼文件，没有就马上自己去取，不用等满 8 秒
            Task { @MainActor in
                let busy = Precache.shared.isDownloading(id: id, rel: rel)
                self.q.async {
                    self.awaitDownload(c, id: id, rel: rel, range: range, headOnly: headOnly, until: busy ? until : .distantPast)
                }
            }
        }
    }

    // MARK: 本机有的：从文件出

    private func serve(_ c: NWConnection, _ url: URL, rel: String, range: ByteRange?, headOnly: Bool) {
        let size = PrecacheFiles.size(url)
        guard size > 0, let fh = try? FileHandle(forReadingFrom: url) else { return status(c, 404) }
        var from: Int64 = 0, to = size - 1, partial = false
        if let range {
            guard let r = range.resolve(size: size) else {
                try? fh.close()
                return status(c, 416, extra: "Content-Range: bytes */\(size)\r\n")
            }
            from = r.from
            to = r.to
            partial = true
        }
        var h = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        h += "Content-Type: \(Self.type(rel))\r\nContent-Length: \(to - from + 1)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
        if partial { h += "Content-Range: bytes \(from)-\(to)/\(size)\r\n" }
        h += "\r\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        guard !headOnly else {
            try? fh.close()
            return close(c)
        }
        do { try fh.seek(toOffset: UInt64(from)) } catch {
            try? fh.close()
            return c.cancel()
        }
        pumpFile(c, fh, left: to - from + 1)
    }

    /// 一次 256 KB，发完一块再读下一块（大分段不整个读进内存）
    private func pumpFile(_ c: NWConnection, _ fh: FileHandle, left: Int64) {
        guard left > 0 else {
            try? fh.close()
            return close(c)
        }
        let chunk = try? fh.read(upToCount: Int(min(left, 256 << 10)))
        guard let data = chunk, !data.isEmpty else {
            try? fh.close()
            return c.cancel()
        }
        c.send(content: data, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil else {
                try? fh.close()
                c.cancel()
                return
            }
            self.pumpFile(c, fh, left: left - Int64(data.count))
        })
    }

    // MARK: 主列表：每次问 Worker（存着上次的最多等 2 秒），问不到用存下的

    private func master(_ c: NWConnection, id: String, headOnly: Bool) {
        let saved = PrecacheFiles.file(id, "master.m3u8")
        var hasSaved = FileManager.default.fileExists(atPath: saved.path)
        if hasSaved, !PrecacheCheck.file(saved, rel: "master.m3u8") {
            try? FileManager.default.removeItem(at: saved)
            hasSaved = false
        }
        // 没网时放的、没有上游地址的：出存好的那份，本机没有的音轨不列（存着的文件不动，联网时照旧全都列）
        guard !offline.contains(id), let base = upstream[id] else {
            guard hasSaved, let text = try? String(contentsOf: saved, encoding: .utf8) else { return status(c, 503) }
            let out = PrecacheHLS.offline(text) { PrecacheCheck.whole(id, $0) }
            return send(c, Data(out.utf8), type: PrecacheServer.m3u8, headOnly: headOnly)
        }
        let answered = Once()
        if hasSaved {
            // 存着上次的：Worker 2 秒还没回就先用存下的（不一样的只有在线字幕那几行）；Worker 那边接着问，问到了存下给下次用
            q.asyncAfter(deadline: .now() + 2) {
                guard answered.claim() else { return }
                self.serve(c, saved, rel: "master.m3u8", range: nil, headOnly: headOnly)
            }
        }
        fetchSmall(ExternalDuet.asking(base.appendingPathComponent("master.m3u8")), timeout: 12, tries: hasSaved ? 1 : 3,
                   accept: { PrecacheCheck.playlist($0, master: true) }) { data, network in
            if let data {
                if FileManager.default.fileExists(atPath: PrecacheFiles.dir(id).path) {
                    try? data.write(to: saved, options: .atomic)
                }
                if answered.claim() { self.send(c, data, type: PrecacheServer.m3u8, headOnly: headOnly) }
                return
            }
            guard answered.claim() else { return }
            if FileManager.default.fileExists(atPath: saved.path) {
                self.serve(c, saved, rel: "master.m3u8", range: nil, headOnly: headOnly)
            } else {
                self.status(c, network ? 504 : 502)
            }
        }
    }

    // MARK: 改进兼容性：取原来的，改标记（CompatHLS），再给播放器

    private func compat(_ c: NWConnection, token: String, rel: String, range: ByteRange?, headOnly: Bool) {
        guard let master = compatMasters[token] else { return status(c, 404) }
        let key = token + "/" + rel
        if let d = compatInits[key] { return sendData(c, d, type: "video/mp4", range: range, headOnly: headOnly) }
        let isMaster = rel == "master.m3u8"
        let isInit = rel.hasSuffix(".mp4")
        let enhanced = compatEnhanced.contains(token)
        guard isMaster || rel.hasSuffix(".m3u8") || isInit else { return status(c, 404) }
        // 主列表的地址带着 duo=1：deletingLastPathComponent 会把问号后面的留下，别的地址就都拼错了
        let base = URL(string: "./", relativeTo: master)?.absoluteURL ?? master.deletingLastPathComponent()
        let proxy = "http://127.0.0.1:\(port != 0 ? port : livePort)/x/\(token)/"
        let url = isMaster ? master : base.appendingPathComponent(rel)
        fetchSmall(url, timeout: 20, tries: 3, accept: { d in
            isInit ? PrecacheCheck.mp4(d, isInit: true) : PrecacheCheck.playlist(d, master: isMaster)
        }) { data, network in
            guard let data else { return self.status(c, network ? 504 : 502) }
            if isInit {
                let patched = CompatHLS.patchInit(data, enhanced: enhanced)
                // 这一份还在（没被新开的挤掉）才记下
                if self.compatMasters[token] != nil { self.compatInits[key] = patched }
                return self.sendData(c, patched, type: "video/mp4", range: range, headOnly: headOnly)
            }
            let text = String(decoding: data, as: UTF8.self)
            let out = isMaster
                ? CompatHLS.master(text, base: base, proxy: proxy, enhanced: enhanced)
                : CompatHLS.media(text, base: base, dir: (rel as NSString).deletingLastPathComponent, proxy: proxy)
            self.send(c, Data(out.utf8), type: PrecacheServer.m3u8, headOnly: headOnly)
        }
    }

    /// 内存里的一块（初始化分段）：带 Range 就切一截
    private func sendData(_ c: NWConnection, _ data: Data, type: String, range: ByteRange?, headOnly: Bool) {
        guard let range else { return send(c, data, type: type, headOnly: headOnly) }
        let size = Int64(data.count)
        guard let r = range.resolve(size: size) else { return status(c, 416, extra: "Content-Range: bytes */\(size)\r\n") }
        // Data 可能是别的数据切出来的一截（下标不从 0 起）：按它自己的起点算
        let at = data.startIndex
        let slice = data.subdata(in: (at + Int(r.from))..<(at + Int(r.to + 1)))
        let h = "HTTP/1.1 206 Partial Content\r\nContent-Type: \(type)\r\nContent-Length: \(slice.count)\r\n"
            + "Content-Range: bytes \(r.from)-\(r.to)/\(size)\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        if !headOnly { c.send(content: slice, completion: .contentProcessed { _ in }) }
        close(c)
    }

    /// 小文件（主列表、兼容那条路的列表和初始化分段）：断网、超时、5xx、回的不像样（比如连上了要登录的 Wi‑Fi），
    /// 隔一会儿再问（最多 tries 次、约 15 秒）。done 在 q 上叫：data 是 nil 就是没取到，network = 像是网络问题
    private func fetchSmall(_ url: URL, timeout: TimeInterval, tries: Int, began: Date = Date(),
                            accept: @escaping @Sendable (Data) -> Bool,
                            done: @escaping @Sendable (Data?, Bool) -> Void) {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, resp, error in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            self.q.async {
                if error == nil, code == 200, let data, accept(data) { return done(data, false) }
                let network = error.map(PrecacheServer.transientError) ?? (code == 200 || PrecacheServer.transientStatus(code))
                let wait: TimeInterval = tries >= 3 ? 0.5 : 1.5
                if network, tries > 1, Date().timeIntervalSince(began) + wait < 15 {
                    self.q.asyncAfter(deadline: .now() + wait) {
                        self.fetchSmall(url, timeout: timeout, tries: tries - 1, began: began, accept: accept, done: done)
                    }
                    return
                }
                done(nil, network)
            }
        }.resume()
    }

    // MARK: 本机没有的：去 Worker 取，边转边存

    private func relay(_ c: NWConnection, id: String, rel: String, range: ByteRange?, headOnly: Bool) {
        let r = Relay(conn: c, id: id, rel: rel, headOnly: headOnly, range: range)
        // 播放器那头断了（跳走、关掉）：上游也停
        c.stateUpdateHandler = { [weak r] st in
            switch st {
            case .failed, .cancelled:
                r?.gone = true
                r?.task?.cancel()
            default:
                break
            }
        }
        PrecacheEvents.relayStarted(id: id, rel: rel)
        fire(r)
    }

    /// 去 Worker 取一回（每回都重新看上游地址：中间可能重新签过名）
    private func fire(_ r: Relay) {
        guard !r.gone else { return end(r) }
        if offline.contains(r.id) { return checkNetwork(r) }
        guard let base = upstream[r.id] else {
            // 没有上游、重新签名也拿不到（断网放下载好的片子）：字幕给空的 / 本机生成的列表（以前回 503，播放器可能卡在那儿），别的照旧报错
            guard !r.renewed else { return giveUp(r, network: true) }
            return renew(r)
        }
        var req = URLRequest(url: base.appendingPathComponent(r.rel))
        req.timeoutInterval = r.isVTT ? 15 : 30
        if r.headOnly { req.httpMethod = "HEAD" }
        if let range = r.range { req.setValue(range.header, forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: req)
        r.task = task
        relays[task.taskIdentifier] = r
        task.resume()
    }

    /// 没网时放的，要到了本机没有的：还没网就不取了，马上回（取也是白等二十秒，播放器停在那儿）；网回来了就照常取
    private func checkNetwork(_ r: Relay) {
        Task { @MainActor in
            let online = NetworkAuto.shared.currentPath?.online == true
            self.q.async {
                guard online else { return self.giveUp(r, network: true) }
                self.offline.remove(r.id)
                self.fire(r)
            }
        }
    }

    /// 签名过期（401 / 403）、没有上游地址：回主线程重新签一次（Precache.renewBase，照旧走原来的入口），再取
    private func renew(_ r: Relay) {
        r.renewed = true
        let id = r.id, old = upstream[r.id]
        Task { @MainActor in
            let base = await Precache.shared.renewBase(id, like: old)
            self.q.async {
                if let base { self.upstream[id] = base }
                self.fire(r)
            }
        }
    }

    /// 还没回播放器之前取失败了：隔多久再取（0.5、1、2、4、8 秒；一共不超过 20 秒，字幕 4 秒）；nil = 不再取了
    private func retryDelay(_ r: Relay) -> TimeInterval? {
        let steps: [TimeInterval] = [0.5, 1, 2, 4, 8]
        guard r.attempt < steps.count else { return nil }
        let d = steps[r.attempt]
        guard Date().timeIntervalSince(r.began) + d <= (r.isVTT ? 4 : 20) else { return nil }
        return d
    }

    private func retry(_ r: Relay, after d: TimeInterval) {
        if r.attempt == 0 { Perf.log("proxy: upstream retry") }
        r.attempt += 1
        q.asyncAfter(deadline: .now() + d) { self.fire(r) }
    }

    /// 这一回不要了（要重试 / 重新签名 / 自己回）：先从 relays 里拿掉，它结束时就不会再回播放器
    private func abandon(_ task: URLSessionTask, _ completionHandler: (URLSession.ResponseDisposition) -> Void) {
        relays[task.taskIdentifier] = nil
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let r = relays[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        let code = http.statusCode
        if !r.started, code >= 400 {
            // 还没回播放器：签名过期重新签一次；断网、5xx 这种隔一会儿再取；字幕（和字幕的列表）取不到自己回
            if code == 401 || code == 403, !r.renewed {
                abandon(dataTask, completionHandler)
                return renew(r)
            }
            if Self.transientStatus(code), let d = retryDelay(r) {
                abandon(dataTask, completionHandler)
                return retry(r, after: d)
            }
            if r.isVTT || Self.isSubtitlePlaylist(r.rel) {
                abandon(dataTask, completionHandler)
                return giveUp(r, network: false)
            }
        }
        let reason = code == 200 ? "OK" : (code == 206 ? "Partial Content" : "Upstream")
        var h = "HTTP/1.1 \(code) \(reason)\r\n"
        h += "Content-Type: \(http.value(forHTTPHeaderField: "Content-Type") ?? Self.type(r.rel))\r\n"
        // 压缩过的（Cloudflare 给播放列表压 gzip）：拿到的是解开以后的，长度对不上，不写长度
        let encoded = !(http.value(forHTTPHeaderField: "Content-Encoding") ?? "").isEmpty
        if !encoded, response.expectedContentLength >= 0 {
            h += "Content-Length: \(response.expectedContentLength)\r\n"
            r.expected = response.expectedContentLength
        } else if !r.headOnly {
            // 长度不知道（Worker 现封装的分段、压缩过的列表）：分块发，取完整了才发最后那一块——中途断了播放器知道没取完
            h += "Transfer-Encoding: chunked\r\n"
            r.chunked = true
        }
        if let cr = http.value(forHTTPHeaderField: "Content-Range") { h += "Content-Range: \(cr)\r\n" }
        if let ar = http.value(forHTTPHeaderField: "Accept-Ranges") { h += "Accept-Ranges: \(ar)\r\n" }
        h += "Connection: close\r\n\r\n"
        r.conn.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        r.started = true
        // 存进缓存：完整的 200（不是 Range、不是 HEAD）、上游没说别存、这个文件没有别的一路在写；每一路自己一个临时文件
        let cc = (http.value(forHTTPHeaderField: "Cache-Control") ?? "").lowercased()
        let noStore = cc.contains("no-store") || cc.contains("private") || cc.contains("max-age=0")
        let fm = FileManager.default
        if code == 200, !r.ranged, !r.headOnly, !noStore, !writers.contains(r.key), fm.fileExists(atPath: PrecacheFiles.dir(r.id).path) {
            let part = PrecacheFiles.file(r.id, r.rel + "." + UUID().uuidString + ".part")
            try? fm.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.createFile(atPath: part.path, contents: nil) {
                if let out = try? FileHandle(forWritingTo: part) {
                    r.part = part
                    r.out = out
                    r.writer = true
                    writers.insert(r.key)
                } else {
                    try? fm.removeItem(at: part)
                }
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let r = relays[dataTask.taskIdentifier] else { return }
        r.received += Int64(data.count)
        if !r.headOnly, !data.isEmpty {
            if r.chunked {
                var frame = Data(String(data.count, radix: 16).utf8)
                frame.append(Self.crlf)
                frame.append(data)
                frame.append(Self.crlf)
                r.conn.send(content: frame, completion: .contentProcessed { _ in })
            } else {
                r.conn.send(content: data, completion: .contentProcessed { _ in })
            }
        }
        if let out = r.out {
            do { try out.write(contentsOf: data) } catch {
                try? out.close()
                r.out = nil
                if let part = r.part { try? FileManager.default.removeItem(at: part) }
                r.part = nil
                if r.writer {
                    writers.remove(r.key)
                    r.writer = false
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let r = relays.removeValue(forKey: task.taskIdentifier) else { return }
        r.task = nil
        if let out = r.out {
            try? out.close()
            r.out = nil
        }
        guard r.started else {
            // 还没回播放器：网络问题隔一会儿再取，取不到再说
            if r.gone {
                r.conn.cancel()
                return end(r)
            }
            let network = error.map(PrecacheServer.transientError) ?? false
            if network, let d = retryDelay(r) { return retry(r, after: d) }
            return giveUp(r, network: network)
        }
        // HEAD 只有头、没有正文：带着的长度对不上是正常的
        let complete = error == nil && (r.headOnly || r.expected < 0 || r.received == r.expected)
        commit(r, complete: complete)
        if complete {
            if r.chunked { r.conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in }) }
            close(r.conn)
        } else {
            // 中途断了：直接掐断（播放器看到的是网络错误、会自己再要这一段；不让半截当成完整的）
            r.conn.forceCancel()
        }
        end(r)
    }

    /// 取完整了：大小对得上、内容也检查过，才挪成正式的缓存文件
    private func commit(_ r: Relay, complete: Bool) {
        guard let part = r.part else { return }
        r.part = nil
        let fm = FileManager.default
        defer { if fm.fileExists(atPath: part.path) { try? fm.removeItem(at: part) } }
        guard complete, r.received > 0, PrecacheFiles.size(part) == r.received,
              fm.fileExists(atPath: PrecacheFiles.dir(r.id).path),
              PrecacheCheck.file(part, rel: r.rel) else { return }
        if PrecacheFiles.promote(part, to: PrecacheFiles.file(r.id, r.rel)) {
            PrecacheEvents.relayed(id: r.id, rel: r.rel, size: r.received)
        }
    }

    /// 重试也取不到：字幕给一份空的（字幕取不到不该让播放器停下来）；字幕的列表照视频列表现做一份；
    /// 别的回 504（像是网络问题）/ 502
    private func giveUp(_ r: Relay, network: Bool) {
        if r.isVTT {
            send(r.conn, Data("WEBVTT\n\n".utf8), type: "text/vtt", headOnly: r.headOnly)
        } else if let pl = subtitlePlaylist(r) {
            send(r.conn, pl, type: PrecacheServer.m3u8, headOnly: r.headOnly)
        } else {
            Perf.log("proxy: upstream failed (\(network ? "network" : "server"))")
            status(r.conn, network ? 504 : 502)
        }
        end(r)
    }

    /// 这一路完了：临时文件收拾掉、让出写缓存的那一格，告诉 Precache（后台下载可以排它了）
    private func end(_ r: Relay) {
        guard !r.ended else { return }
        r.ended = true
        if let out = r.out {
            try? out.close()
            r.out = nil
        }
        if let part = r.part {
            try? FileManager.default.removeItem(at: part)
            r.part = nil
        }
        if r.writer {
            writers.remove(r.key)
            r.writer = false
        }
        PrecacheEvents.relayEnded(id: r.id, rel: r.rel)
    }

    /// 字幕的二级列表：「<idh>/s0.m3u8」「<idh>/x0.m3u8」「<idh>/o0.m3u8」、图形字幕认好字的「<idh>/g5.m3u8」（中文那条常是默认的）、
    /// 在线找来的别的语言「<idh>/ol-ja.m3u8」「<idh>/ol-zh-tw.m3u8」、两种语言并成的「<idh>/d-s1-s0.m3u8」
    private static func isSubtitlePlaylist(_ rel: String) -> Bool {
        let parts = rel.split(separator: "/")
        guard parts.count == 2, parts[1].hasSuffix(".m3u8") else { return false }
        let name = parts[1].dropLast(5)
        if name.hasPrefix("ol-") { return name.count > 3 && name.dropFirst(3).allSatisfy { ($0.isASCII && $0.isLetter) || $0 == "-" } }
        if name.hasPrefix("d-") { return name.split(separator: "-").count == 3 }
        guard let kind = name.first, "sxog".contains(kind), name.count > 1 else { return false }
        return name.dropFirst().allSatisfy(\.isNumber)
    }

    /// 字幕的列表取不到：照本机存着的视频列表现做一份（Worker 那边两份用的是同一组分段时长：v/<k>.m4s → s0/<k>.vtt）
    private func subtitlePlaylist(_ r: Relay) -> Data? {
        guard Self.isSubtitlePlaylist(r.rel) else { return nil }
        let parts = r.rel.split(separator: "/").map(String.init)
        let name = String(parts[1].dropLast(5))
        let video = PrecacheFiles.file(r.id, parts[0] + "/v.m3u8")
        guard let text = try? String(contentsOf: video, encoding: .utf8), PrecacheCheck.playlist(text, master: false) else { return nil }
        var out: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-MAP") { continue }
            if line.hasPrefix("v/"), line.hasSuffix(".m4s") {
                out.append("\(name)/\(line.dropFirst(2).dropLast(4)).vtt")
            } else {
                out.append(line)
            }
        }
        return Data(out.joined(separator: "\n").utf8)
    }

    /// 断网、换网、连不上、超时这一类：等一会儿多半就好
    private static func transientError(_ e: Error) -> Bool {
        guard let u = e as? URLError else { return false }
        switch u.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .secureConnectionFailed, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return true
        default:
            return false
        }
    }

    /// 408、429、5xx（Cloudflare 的 52x 也在里面）：过一会儿再要多半就有
    private static func transientStatus(_ code: Int) -> Bool {
        code == 408 || code == 429 || (code >= 500 && code != 501 && code != 505)
    }

    // MARK: 回应

    private func send(_ c: NWConnection, _ data: Data, type: String, headOnly: Bool) {
        let h = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        if !headOnly { c.send(content: data, completion: .contentProcessed { _ in }) }
        close(c)
    }

    private func status(_ c: NWConnection, _ code: Int, extra: String = "") {
        let reasons = [204: "No Content", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed", 416: "Range Not Satisfiable",
                       502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout"]
        let length = code == 204 ? "" : "Content-Length: 0\r\n"
        let h = "HTTP/1.1 \(code) \(reasons[code] ?? "Error")\r\n\(length)Connection: close\r\n\(extra)\r\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        close(c)
    }

    /// 发完再关：最后一条消息发出去以后断开
    private func close(_ c: NWConnection) {
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    /// 本机出文件时的类型：音轨（a<i> / t<i>）是 audio/mp4，视频是 video/mp4
    private static func type(_ rel: String) -> String {
        if rel.hasSuffix(".m3u8") { return m3u8 }
        if rel.hasSuffix(".vtt") { return "text/vtt" }
        if rel.hasSuffix(".json") { return "application/json" }
        if rel.hasSuffix(".mp4") || rel.hasSuffix(".m4s") {
            let parts = rel.split(separator: "/")
            let track = parts.count >= 2 ? parts[1] : ""
            return track.hasPrefix("a") || track.hasPrefix("t") ? "audio/mp4" : "video/mp4"
        }
        return "application/octet-stream"
    }
}
