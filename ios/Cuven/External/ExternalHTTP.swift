import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

/// 哪台服务器刚说过忙：播放器自动重连时照它等，也不在它忙的时候再请它转码。
/// 放着放着断了的，播放器只知道本机代理没给，是不是限流要来这里看
enum ExternalBusy {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var list: [String: (code: Int, at: Date, until: Date?)] = [:]

    static func origin(_ base: String) -> String {
        let u = URL(string: base), tls = u?.scheme?.lowercased() == "https"
        return "\((u?.host ?? "").lowercased()):\(u?.port ?? (tls ? 443 : 80))"
    }

    /// after：Retry-After，几秒以后再来（写成日期的不认）
    static func note(_ origin: String, _ code: Int, after: String? = nil) {
        let s = after.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        lock.lock(); defer { lock.unlock() }
        // 同一个回应，出口和读文件的各记一次：没带时间的不盖掉带了的
        if s == nil, let o = list[origin], o.code == code, let u = o.until, u > Date() { return }
        list[origin] = (code, Date(), s.map { Date().addingTimeInterval($0) })
    }

    /// 取到东西了
    static func clear(_ origin: String) { lock.lock(); list[origin] = nil; lock.unlock() }

    /// 这一分钟里说过忙的：什么码、还要等几秒（它没说的是 nil）
    static func recent(_ origin: String) -> (code: Int, wait: Double?)? {
        lock.lock(); defer { lock.unlock() }
        guard let o = list[origin], Date().timeIntervalSince(o.at) < 60 else { return nil }
        return (o.code, o.until.map { max(0, $0.timeIntervalSince(Date())) })
    }

    /// 第几次再试之前等几秒：照它说的，最多 30 秒；没说的 2、5、10
    static func pause(_ turn: Int, _ asked: Double?) -> Double { min(30, max(0.5, asked ?? [2, 5, 10][min(max(turn, 1), 3) - 1])) }
}

/// 去外接服务器的网络出口，一台服务器一个：
/// · WebDAV 的用户名密码由它带（先按 Basic 带上，服务器要 Digest 就照它出的题算一遍）；
/// · 只认系统信任的证书，和用户点过「信任」的那一张自签证书（按指纹）；
/// · 跳到别的主机时（Alist 把文件跳到网盘直链）把口令和令牌去掉，Range 留着。
/// 小请求走 send，影片文件走 open（边收边给）。状态都在 q 上动，q 也是 URLSession 的回调队列
final class ExternalHTTP: NSObject, ExternalTransport, URLSessionDataDelegate, @unchecked Sendable {
    private let q = DispatchQueue(label: "us.cuven.external.http")
    private let host: String
    private let port: Int
    private let https: Bool
    /// ExternalBusy 里记的是哪一台
    let origin: String
    /// WebDAV 的用户名密码。Emby / Jellyfin 是 nil：它们的令牌由客户端放在请求头里
    private let login: (user: String, password: String)?
    private let trusted: String?
    /// 一起看借来的：地址和票由它换（ExternalLoan）。建好就定下，不再改
    var loan: ExternalLoan?
    /// 去的是 Plex：EmbyClient 的问法由它换成 Plex 的。建好就定下，不再改
    var plex: PlexBridge?
    /// 不是服务器，是「文件」里的一个文件夹（ExternalFolder）。建好就定下，不再改
    var disk: FolderDisk?
    private var digest: DigestAuth?
    /// http 上已经问过服务器要哪种验证了
    private var asked = false
    private var jobs: [Int: Job] = [:]
    /// 最近一次不受信任的证书的指纹：连不上时好告诉用户「要不要信任」
    private var stranger: String?
    /// 停掉了（shutdown）：再开请求系统会直接崩
    private var closed = false
    /// 一共收了多少（字节）：隔一会儿看两次，就知道这会儿一秒来多少（ExternalEase）。
    /// 自己一把小锁，不排 q：看的是主线程，q 上可能正在查证书，网差时一查好几秒，界面就停住了
    private let tally = NSLock()
    private var got: Int64 = 0
    var received: Int64 { tally.withLock { got } }
    /// 换了线路，这一条不再开新的了（retire）；最近一次用它是什么时候
    private var retired = false
    private var last = Date()
    /// 我们的请求其实落在哪儿：同一台主机升成了 https；跳到别的主机、那边不认（令牌、密码都没跟过去）
    private var secured: String?
    private var stray: String?
    /// 地址里的那一段路径（/emby、/dav）
    private let folder: String

    /// 这些头只能给用户自己的服务器
    private static let secrets = ["Authorization", "X-Emby-Authorization", "X-Emby-Token", "X-MediaBrowser-Token", "X-Plex-Token", "Cookie", ExternalLoan.header]

    static let userAgent: String = {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
        return "CuvenMax/\(v)"
    }()

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        // 两次收到东西之间最多隔这么久（被按住的不算）。每个请求自己另写（见 start）：两边都写了时系统取短的那个
        c.timeoutIntervalForRequest = 90
        c.timeoutIntervalForResource = 24 * 3600
        c.httpMaximumConnectionsPerHost = 8
        c.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
        let oq = OperationQueue()
        oq.maxConcurrentOperationCount = 1
        oq.underlyingQueue = q
        return URLSession(configuration: c, delegate: self, delegateQueue: oq)
    }()

    /// 听服务器说话的那一条（ExternalLive）：半天没有动静是常事，不能照平常的等法。用到了才开
    private var ears: URLSession?
    static let quiet: TimeInterval = 12 * 3600

    init(base: String, login: (user: String, password: String)?, trusted: String?) {
        let u = URL(string: base)
        host = (u?.host ?? "").lowercased()
        https = u?.scheme?.lowercased() == "https"
        port = u?.port ?? (https ? 443 : 80)
        folder = u.map(Self.path) ?? ""
        self.login = login
        self.trusted = trusted
        origin = ExternalBusy.origin(base)
        super.init()
    }

    convenience init(server: ExternalServer, secret: ExternalSecret) {
        let login = server.kind == .webdav && !(server.username.isEmpty && (secret.password ?? "").isEmpty)
            ? (user: server.username, password: secret.password ?? "") : nil
        self.init(base: server.base, login: login, trusted: server.trusted)
        if server.kind == .plex { plex = PlexBridge(base: server.base, machine: server.serverId, user: server.userId) }
    }

    /// 不用了：正在传的全停
    func shutdown() {
        disk?.close()
        q.async {
            self.closed = true
            self.session.invalidateAndCancel()
            self.ears?.invalidateAndCancel()
        }
    }

    /// 换了线路：正在放的还从这儿取，半小时没人用了再停
    func retire() {
        q.asyncAfter(deadline: .now() + 1800) {
            guard !self.closed else { return }
            guard self.jobs.isEmpty, Date().timeIntervalSince(self.last) >= 1700 else { return self.retire() }
            self.retired = true
            self.closed = true
            self.session.invalidateAndCancel()
            self.ears?.invalidateAndCancel()
        }
    }

    // MARK: 跳到哪儿去了

    /// 存的是 http，服务器一律跳到 https，而且那边是通的：往后该用的地址
    var upgraded: String? { q.sync { secured } }

    /// 服务器把我们指到了别的主机，那边不认：那台的地址。看过一次就清掉
    func takeStray() -> String? { q.sync { defer { stray = nil }; return stray } }

    private static func path(_ u: URL) -> String { URLComponents(url: u, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? u.path }

    /// 跳过去以后路径没变的才算（基本地址换了，别的照旧）；跳去登录页、网盘直链的不算
    private func landed(_ asked: URLRequest?, _ to: URL?, _ status: Int) {
        // 一截一截读影片的（带 Range）被指到别处，是网盘直链的事
        guard let asked, asked.value(forHTTPHeaderField: "Range") == nil, let from = asked.url, let to, mine(from), var c = URLComponents(url: to, resolvingAgainstBaseURL: true), let there = c.host?.lowercased(), !there.isEmpty else { return }
        let up = there == host && !https && to.scheme?.lowercased() == "https" && (200..<300).contains(status)
        guard up || there != host && (status == 401 || (300..<400).contains(status)) else { return }
        let whole = Self.path(from), tail = whole.dropFirst(folder.count)
        guard whole.hasPrefix(folder), !tail.isEmpty, c.percentEncodedPath.hasSuffix(tail) else { return }
        c.percentEncodedPath = String(c.percentEncodedPath.dropLast(tail.count))
        (c.user, c.password, c.query, c.fragment) = (nil, nil, nil, nil)
        if c.port == (c.scheme?.lowercased() == "https" ? 443 : 80) { c.port = nil }
        if up { secured = c.string } else { stray = c.string }
    }

    // MARK: 小请求

    func send(_ request: URLRequest, limit: Int = 48 << 20) async throws -> (Data, HTTPURLResponse) {
        // 下载在本机的字幕：读出来就是
        if let u = request.url, u.isFileURL {
            guard let d = try? Data(contentsOf: u), d.count <= limit, let r = HTTPURLResponse(url: u, statusCode: 200, httpVersion: nil, headerFields: nil) else { throw ExternalError.notFound }
            return (d, r)
        }
        if let plex, let r = try await plex.answer(request, limit, self) { return r }
        return try await take(request, limit: limit)
    }

    /// 照原样发、整个收下
    func take(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let body = try await open(request)
        var out = Data()
        while let d = try await body.next() {
            out.append(d)
            if out.count > limit { body.cancel(); throw ExternalError.badResponse }
        }
        return (out, body.response)
    }

    // MARK: 影片文件：边收边给

    /// 回应头到了就返回，身子接着收
    func open(_ request: URLRequest) async throws -> ExternalBody {
        if let disk { return try await disk.open(request) }
        if let loan { return try await loan.open(request, status: { $0.response.statusCode }, drop: { $0.cancel() }) { try await self.start($0) } }
        if let plex { return try await plex.open(request, self) { try await self.start($0) } }
        let body = try await start(request)
        guard again(body) else { return body }
        // 401 的说明很短：收完它，这条连接还能接着用
        var n = 0
        while n < 64 << 10, let d = try? await body.next() { n += d.count }
        body.cancel()
        return try await start(request)
    }

    private func start(_ request: URLRequest) async throws -> ExternalBody {
        try Task.checkCancellation()
        let job = Job()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<ExternalBody, Error>) in
                q.async {
                    guard !self.closed else { return c.resume(throwing: self.retired ? ExternalError.unreachable : ExternalError.cancelled) }
                    self.last = Date()
                    var r = request
                    // 没另外写的等 25 秒：网盘开一个文件可能要好几秒。60 是系统的默认值，也可能真的写了 60：
                    // 连缓存的规矩也是默认的，才是 URLRequest(url:) 出来没动过的（要写等多久的，两样都是一起写的）
                    if r.timeoutInterval == 60, r.cachePolicy == .useProtocolCachePolicy { r.timeoutInterval = 25 }
                    if self.mine(r.url) { job.bare = !self.authorize(&r) }
                    let task = self.session.dataTask(with: r)
                    job.task = task
                    job.waiting = c
                    self.jobs[task.taskIdentifier] = job
                    if job.cancelled { task.cancel() }
                    task.resume()
                }
            }
        } onCancel: {
            q.async { job.cancelled = true; job.task?.cancel() }
        }
    }

    fileprivate final class Job: @unchecked Sendable {
        var task: URLSessionDataTask?
        var waiting: CheckedContinuation<ExternalBody, Error>?
        var body: ExternalBody?
        var cancelled = false
        var bare = false
    }

    /// 开一条 WebSocket：证书照这里的规矩认；不跟着跳转走（地址里可能带着令牌）。出口关了的是 nil
    func socket(_ request: URLRequest, _ got: @escaping @Sendable (URLSessionWebSocketTask?) -> Void) {
        q.async {
            guard !self.closed else { return got(nil) }
            let s = self.ears ?? {
                let c = URLSessionConfiguration.ephemeral
                c.urlCache = nil
                c.timeoutIntervalForRequest = Self.quiet
                c.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
                let oq = OperationQueue()
                oq.maxConcurrentOperationCount = 1
                oq.underlyingQueue = self.q
                return URLSession(configuration: c, delegate: self, delegateQueue: oq)
            }()
            self.ears = s
            self.last = Date()
            got(s.webSocketTask(with: request))
        }
    }

    // MARK: 后台下载

    /// 一截文件的请求，交给系统的后台会话去下。后台会话碰上跳转自己就跟过去，拦不住，所以 url 得是跳到底的那一个（ExternalSource.find），
    /// 口令只在它还是用户自己的服务器时带
    func piece(_ range: Range<Int64>, of url: URL, headers: [String: String]) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = 60
        r.httpShouldHandleCookies = false
        let own = mine(url)
        for (k, v) in headers where own || !Self.isSecret(k) { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // 有的网盘认这个：拿直链时报的是谁，取的时候也得是谁
        r.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if own { q.sync { _ = authorize(&r) } }
        return r
    }

    static func isSecret(_ header: String) -> Bool { secrets.contains { $0.caseInsensitiveCompare(header) == .orderedSame } }

    // MARK: 用户名密码

    /// 是不是用户自己的那台服务器：同一个主机，端口、协议都一样，或者升成了 https
    func mine(_ url: URL?) -> Bool {
        guard let url, (url.host ?? "").lowercased() == host else { return false }
        let tls = url.scheme?.lowercased() == "https"
        return tls ? true : (!https && (url.port ?? 80) == port)
    }

    /// 带上口令。没加密的 http 上头一次先空着手问（回 false）：服务器要的是 Digest 的话，密码就不会原样发出去
    @discardableResult
    private func authorize(_ r: inout URLRequest) -> Bool {
        guard let login else { return true }
        if let d = digest, let v = d.header(method: r.httpMethod ?? "GET", url: r.url, user: login.user, password: login.password) {
            digest?.count += 1
            r.setValue(v, forHTTPHeaderField: "Authorization")
        } else if https || asked {
            r.setValue("Basic " + Data("\(login.user):\(login.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        } else {
            return false
        }
        return true
    }

    /// 看回应决定要不要换个带法再发一次：服务器要 Digest（记下它出的题）；或者刚才是空着手问的
    /// （没要口令的也再带着问一次：有的服务器给没登录的人看的是另一份目录）
    private func again(_ b: ExternalBody) -> Bool {
        guard login != nil, mine(b.response.url) else { return false }
        return q.sync {
            if b.response.statusCode == 401, let h = b.response.value(forHTTPHeaderField: "WWW-Authenticate"), let d = DigestAuth(h) {
                // 题没变、也没说过期：就是密码不对，再答一次还是错
                if let old = digest, old.nonce == d.nonce, !d.stale { return false }
                digest = d
                asked = true
                return true
            }
            if b.bare { asked = true }
            return b.bare
        }
    }

    // MARK: URLSession 回调（都在 q 上）

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if session === ears { return completionHandler(nil) }
        var r = request
        let old = task.originalRequest
        // 系统跟着跳的时候会把 PROPFIND / POST 换成 GET、把请求头丢掉几个：按原来的补回来（303 就是要换成 GET 的）
        if response.statusCode != 303, let m = old?.httpMethod, m != "GET", m != "HEAD" {
            // 登录的密码在 POST 的正文里：不跟着送到别的主机去，拿这个回应交差
            guard m != "POST" || mine(r.url) else {
                landed(old, r.url, response.statusCode)
                return completionHandler(nil)
            }
            r.httpMethod = m
            r.httpBody = old?.httpBody
        }
        for (k, v) in old?.allHTTPHeaderFields ?? [:] where r.value(forHTTPHeaderField: k) == nil && !k.lowercased().hasPrefix("content-length") {
            r.setValue(v, forHTTPHeaderField: k)
        }
        if mine(r.url) {
            authorize(&r)
        } else {
            for k in Self.secrets { r.setValue(nil, forHTTPHeaderField: k) }
        }
        completionHandler(r)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let job = jobs[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        landed(dataTask.originalRequest, http.url, http.statusCode)
        if http.statusCode == 429 { ExternalBusy.note(origin, 429, after: http.value(forHTTPHeaderField: "Retry-After")) }
        let body = ExternalBody(response: http, url: dataTask.currentRequest?.url ?? http.url, task: dataTask, bare: job.bare)
        job.body = body
        let w = job.waiting
        job.waiting = nil
        completionHandler(.allow)
        w?.resume(returning: body)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        tally.withLock { got += Int64(data.count) }
        jobs[dataTask.taskIdentifier]?.body?.push(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // 两个出口的编号各数各的
        guard session !== ears, let job = jobs.removeValue(forKey: task.taskIdentifier) else { return }
        let e = error.map { Self.map($0, stranger: stranger) }
        if let w = job.waiting {
            job.waiting = nil
            w.resume(throwing: e ?? .badResponse)
        }
        job.body?.end(e)
    }

    #if canImport(Security)
    /// 证书、口令都来这里问（没写 session 那一级的，系统就全问这一个）
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard space.host.lowercased() == host, let trust = space.serverTrust, let mark = Self.mark(trust) else { break }
            if mark == trusted { return completionHandler(.useCredential, URLCredential(trust: trust)) }
            stranger = mark
        case NSURLAuthenticationMethodClientCertificate:
            break
        default:
            // 401：口令我们自己带，对不对由 again 看。别的答法系统都先把同一个请求原样再发一遍，才把回应交过来：
            // 密码错一次就算了两次，有的服务器错几次就锁。回应的头这里就有，拿它交差，这个请求到此为止
            guard session !== ears, !space.isProxy(), let job = jobs[task.taskIdentifier], let t = job.task, let w = job.waiting,
                  let http = challenge.failureResponse as? HTTPURLResponse else { break }
            landed(task.originalRequest, http.url, http.statusCode)
            let body = ExternalBody(response: http, url: task.currentRequest?.url ?? http.url, task: t, bare: job.bare)
            body.end(nil)
            job.body = body
            job.waiting = nil
            completionHandler(.cancelAuthenticationChallenge, nil)
            return w.resume(returning: body)
        }
        completionHandler(.performDefaultHandling, nil)
    }

    /// 系统不认的证书的指纹（SHA-256，小写十六进制）；系统认的是 nil
    static func mark(_ trust: SecTrust) -> String? {
        guard !SecTrustEvaluateWithError(trust, nil), let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return nil }
        return SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
    }
    #endif

    // MARK: 出错

    /// 网络层的错换成用户听得懂的那几类
    static func map(_ error: Error, stranger: String? = nil) -> ExternalError {
        if let e = error as? ExternalError { return e }
        if error is CancellationError { return .cancelled }
        guard let e = error as? URLError else { return .unreachable }
        switch e.code {
        case .cancelled:
            return .cancelled
        case .badURL, .unsupportedURL:
            return .badAddress
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return stranger.map { .untrusted($0) } ?? .unreachable
        case .userAuthenticationRequired:
            return .signIn
        case .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData:
            return .badResponse
        case .notConnectedToInternet, .cannotConnectToHost, .networkConnectionLost, .timedOut:
            // 没给「本地网络」权限：系统报的是「没连上网」，只在附带的说明里写着原因
            let info = String(describing: (e as NSError).userInfo).lowercased()
            return info.contains("local network prohibited") || info.contains("localnetworkdenied") ? .localNetworkDenied : .unreachable
        default:
            return .unreachable
        }
    }

    /// HTTP 状态换成错；2xx 是 nil
    static func problem(_ code: Int) -> ExternalError? {
        switch code {
        case 200..<300: return nil
        case 401: return .signIn
        case 403: return .forbidden
        case 404, 410: return .notFound
        default: return .server(code)
        }
    }
}

/// 一个正在往下收的回应。收得比用得快就先按住，用掉一些再接着收：4K 原盘一秒十几 MB，不能全堆在内存里
final class ExternalBody: @unchecked Sendable {
    let response: HTTPURLResponse
    /// 跟着跳转走完以后真正在取的地址（网盘直链）
    let url: URL?

    /// 没带口令去问的那一次
    fileprivate let bare: Bool

    private static let high = 24 << 20, low = 10 << 20
    private let lock = NSLock()
    /// 从本机读的没有
    private let task: URLSessionDataTask?
    /// 下载在本机的：读到哪儿了。没有连接，要一块现读一块
    private var local: (copy: ExternalCopy, dir: URL, at: Int64, to: Int64)?
    /// 「文件」里的文件夹（ExternalFolder）：也没有连接，要一块问一块；慢的在它自己的线程上等
    private let supply: (@Sendable () async throws -> Data?)?
    private var chunks: [Data] = []
    private var first = 0
    private var held = 0
    private var ended = false
    private var error: ExternalError?
    private var paused = false
    private var waiter: CheckedContinuation<Data?, Error>?

    fileprivate init(response: HTTPURLResponse, url: URL?, task: URLSessionDataTask, bare: Bool) {
        self.response = response
        self.url = url
        self.task = task
        self.bare = bare
        supply = nil
    }

    init(_ response: HTTPURLResponse, _ url: URL, supply: @escaping @Sendable () async throws -> Data?) {
        (self.response, self.url, self.supply) = (response, url, supply)
        (task, bare) = (nil, false)
    }

    /// 下载在本机的那一份里的一截：和服务器给的 206 一样用
    init(_ copy: ExternalCopy, in dir: URL, _ range: Range<Int64>) {
        url = dir
        response = HTTPURLResponse(url: dir, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(copy.size)", "Content-Length": "\(range.upperBound - range.lowerBound)",
        ])!
        task = nil
        bare = false
        supply = nil
        local = (copy, dir, range.lowerBound, range.upperBound)
    }

    private func pull() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if let error { throw error }
        guard let l = local, l.at < l.to else { return nil }
        let d = try l.copy.read(l.at..<min(l.to, l.at + (1 << 20)), in: l.dir)
        local?.at += Int64(d.count)
        return d
    }

    /// 已经收到、还没用的字节数
    var waitingBytes: Int { lock.lock(); defer { lock.unlock() }; return held }

    /// 下一块；nil = 完整地收完了；中途断了抛错
    func next() async throws -> Data? {
        if task == nil {
            if Task.isCancelled { cancel() }
            if let supply {
                if let e = lock.withLock({ error }) { throw e }
                return try await supply()
            }
            return try pull()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, Error>) in
                lock.lock()
                if first < chunks.count {
                    let d = chunks[first]
                    chunks[first] = Data()
                    first += 1
                    if first > 64 { chunks.removeFirst(first); first = 0 }
                    held -= d.count
                    let go = paused && held < Self.low
                    if go { paused = false }
                    lock.unlock()
                    if go { hold(false) }
                    c.resume(returning: d)
                } else if let e = error {
                    lock.unlock()
                    c.resume(throwing: e)
                } else if ended {
                    lock.unlock()
                    c.resume(returning: nil)
                } else {
                    let old = waiter, go = paused
                    waiter = c
                    paused = false
                    lock.unlock()
                    if go { hold(false) }
                    old?.resume(throwing: ExternalError.cancelled)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        task?.cancel()
        end(.cancelled)
    }

    /// 这会儿不要了，先按住；下次来要时自己放开
    func halt() {
        lock.lock()
        let go = !paused && !ended && waiter == nil
        if go { paused = true }
        lock.unlock()
        if go { hold(true) }
    }

    fileprivate func push(_ d: Data) {
        guard !d.isEmpty else { return }
        lock.lock()
        if ended { lock.unlock(); return }
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: d)
            return
        }
        chunks.append(d)
        held += d.count
        let stop = !paused && held > Self.high
        if stop { paused = true }
        lock.unlock()
        guard stop else { return }
        hold(true)
        // 就在这一瞬间那头用掉了、先放了手：放在按住前面的不算数，再放一次，不然就一直按着了
        lock.lock()
        let go = !paused
        lock.unlock()
        if go { hold(false) }
    }

    /// 按住、放开。Linux 的 URLSession 一放开就把请求从头再发一遍：那边只有测试用，不按
    private func hold(_ on: Bool) {
        #if !canImport(FoundationNetworking)
        if on { task?.suspend() } else { task?.resume() }
        #endif
    }

    fileprivate func end(_ e: ExternalError?) {
        lock.lock()
        if ended { lock.unlock(); return }
        ended = true
        error = e
        let w = waiter
        waiter = nil
        lock.unlock()
        if let e { w?.resume(throwing: e) } else { w?.resume(returning: nil) }
    }
}

/// HTTP Digest（RFC 7616）：群晖、Apache 有的配成这种。密码不直接发，按服务器出的题算个答案
struct DigestAuth: Sendable {
    var realm = "", nonce = "", opaque: String?, algorithm = "MD5", qop: String?, stale = false
    /// 同一道题答过几次（nc）
    var count = 1

    init?(_ header: String) {
        guard let r = header.range(of: "Digest ", options: .caseInsensitive) else { return nil }
        for (k, v) in Self.fields(String(header[r.upperBound...])) {
            switch k {
            case "realm": realm = v
            case "nonce": nonce = v
            case "opaque": opaque = v
            case "algorithm": algorithm = v.uppercased()
            case "stale": stale = v.lowercased() == "true"
            case "qop": qop = v.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains("auth") ? "auth" : nil
            default: break
            }
        }
        guard !nonce.isEmpty else { return nil }
    }

    /// key=value、key="value"，逗号分开（引号里的逗号不算）；碰到下一种认证方式（「, Basic realm=」）就停
    static func fields(_ s: String) -> [(String, String)] {
        var out: [(String, String)] = []
        var i = s.startIndex
        while i < s.endIndex, out.count < 32 {
            while i < s.endIndex, s[i] == "," || s[i] == " " { i = s.index(after: i) }
            guard let eq = s[i...].firstIndex(of: "=") else { break }
            let key = s[i..<eq].trimmingCharacters(in: .whitespaces)
            if key.contains(" ") { break }
            i = s.index(after: eq)
            var value = ""
            if i < s.endIndex, s[i] == "\"" {
                i = s.index(after: i)
                while i < s.endIndex, s[i] != "\"" {
                    if s[i] == "\\", s.index(after: i) < s.endIndex { i = s.index(after: i) }
                    value.append(s[i])
                    i = s.index(after: i)
                }
                if i < s.endIndex { i = s.index(after: i) }
            } else {
                while i < s.endIndex, s[i] != "," { value.append(s[i]); i = s.index(after: i) }
                value = value.trimmingCharacters(in: .whitespaces)
            }
            out.append((key.lowercased(), value))
        }
        return out
    }

    func header(method: String, url: URL?, user: String, password: String, cnonce: String? = nil) -> String? {
        guard let url, let c = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        let path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        let uri = path + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        let nc = String(format: "%08x", count)
        let cn = cnonce ?? String(format: "%08x%08x", UInt32.random(in: .min ... .max), UInt32.random(in: .min ... .max))
        guard var a1 = hash("\(user):\(realm):\(password)"), let a2 = hash("\(method):\(uri)") else { return nil }
        if algorithm.hasSuffix("-SESS") {
            guard let s = hash("\(a1):\(nonce):\(cn)") else { return nil }
            a1 = s
        }
        guard let answer = hash(qop == nil ? "\(a1):\(nonce):\(a2)" : "\(a1):\(nonce):\(nc):\(cn):auth:\(a2)") else { return nil }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        var h = "Digest username=\(q(user)), realm=\(q(realm)), nonce=\(q(nonce)), uri=\(q(uri)), response=\"\(answer)\", algorithm=\(algorithm)"
        if let o = opaque { h += ", opaque=\(q(o))" }
        if qop != nil { h += ", qop=auth, nc=\(nc), cnonce=\"\(cn)\"" }
        return h
    }

    private func hash(_ s: String) -> String? {
        #if canImport(CryptoKit)
        func hex<T: Sequence>(_ d: T) -> String where T.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }
        let d = Data(s.utf8)
        return algorithm.hasPrefix("SHA-256") ? hex(SHA256.hash(data: d)) : hex(Insecure.MD5.hash(data: d))
        #else
        return Self.hasher?(algorithm, s)
        #endif
    }

    #if !canImport(CryptoKit)
    /// 只有 Linux 上测的时候用：那边没有 CryptoKit
    nonisolated(unsafe) static var hasher: ((String, String) -> String)?
    #endif
}
