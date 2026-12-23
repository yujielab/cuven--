import Foundation
import UIKit

// MARK: - Cuven 账户后端（security.cuven.us）
//
// 用户要求（2026-12-14）：「重新设计一个新的账户管理后台绑定域名 security.cuven.us，支持目前 App 中的所有功能，使用 Cloudflare 的
// 所有可使用的功能，支持在 R2 中云储存用户的收藏和观看进度等等，还有一些设置项目等等全部保存在 R2 中」，App「做好就直接切」。
// 后端在私有仓库 yujielab/cuven-security（设计和每个接口见那边的 docs/design.md），这里是 App 这一头：
// · 登录名只用电子邮件；账户只从早期访问申请审批通过后开（不能自己建账户）。旧的 check.cuven.us 账户不迁移（用户选了「全新开始」）。
// · 两张令牌：accessToken 15 分钟，只放内存；refreshToken 放钥匙串（只这台设备、开机解锁过一次以后可读），每换一次就换新的，
//   旧的再拿来用 = 被偷，后端整条登出。所以：同一时间只换一次（TokenBroker 排队）；换之前先把随机数 nonce 存进钥匙串再发——
//   回复丢了（断网、App 换到一半被挂起），下次拿同一张旧令牌、同一个 nonce 重试，后端把上次那张原样再给一次，不会被当成被偷。
// · 面容 ID 快速登录：开着的话，退出登录时不在后端登出，把刷新令牌挪进要面容 ID 才能读的钥匙串项（「停着」）；下次在登录页
//   用面容 ID 解锁、拿它换一对新的就登录了。没开：退出登录就在后端登出这台设备。
// · 收藏、观看进度、设置这些同步数据：CloudSync.swift（R2 里一个集合一份 JSON）。
// 演示数据（-CuvenDemo YES）一律不连网：每个请求在发出去之前就当作连不上。

enum SecurityAPI {
    static let host = Backend.securityHost
    static let base = Backend.securityBase

    /// 账户（后端的 publicUser）。avatar：自己的照片在 R2 里的 etag，没传过是 nil
    struct User: Codable, Equatable, Sendable {
        var id: String
        var email: String
        var name: String
        var avatar: String?
        /// 能不能用诊断（只有 GET /v1/me 带；控制台「诊断」里填的账户是 true）
        var diagnostics: Bool? = nil
        /// 唯一的用户名（存小写；好友在「与好友一起看」里 @ 它邀请你）。没设是 nil
        var username: String? = nil
    }

    /// 登录成功（密码、验证码、重设密码、光学配对、换令牌）回的那一套
    struct Tokens: Decodable, Sendable {
        var user: User
        var sessionId: String
        var accessToken: String
        var refreshToken: String
        var expiresIn: Double
    }

    /// 没成：后端的 { error, message, attemptsLeft }；status 0 = 没连上
    struct Failure: Error, Equatable, Sendable {
        var status: Int
        var code: String
        var message: String
        var attemptsLeft: Int?
        /// 回来的原样（409 冲突时带着云端现在那一份）
        var body: Data? = nil

        // 用的时候才算（不是 static let）：message 是给人看的，换了界面语言要跟着变
        static var network: Failure { Failure(status: 0, code: "network", message: L("无法连接到 Cuven。请检查网络连接后重试。")) }
        static var signedOut: Failure { Failure(status: 401, code: "signed_out", message: L("登录已过期。请重新登录。")) }
        static var badReply: Failure { Failure(status: 200, code: "bad_reply", message: L("出现问题。请稍后再试。")) }

        var isNetwork: Bool { status == 0 }
        /// 这台设备在后端已经没有登录了（被登出、账户停用、令牌作废）
        var endsSession: Bool { status == 401 && (code == "signed_out" || code == "account_disabled") }
    }

    /// 只要知道成没成的回复
    struct OK: Decodable, Sendable { var ok: Bool? }

    /// 验证码的回复（账户页弹层沿用网页版那一套说法：ok / error / message / attemptsLeft）
    struct CodeReply: Sendable {
        var ok: Bool?
        var error: String?
        var message: String?
        var attemptsLeft: Int?

        init(ok: Bool?, error: String?, message: String?, attemptsLeft: Int?) {
            self.ok = ok; self.error = error; self.message = message; self.attemptsLeft = attemptsLeft
        }

        init(_ f: Failure) {
            self.init(ok: false, error: f.code, message: f.message, attemptsLeft: f.attemptsLeft)
        }

        static let sent = CodeReply(ok: true, error: nil, message: nil, attemptsLeft: nil)
    }

    // MARK: 发请求

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    /// 一次请求：状态码（0 = 没连上）和回来的字节
    static func send(_ method: String, _ path: String, body: Data? = nil, type: String = "application/json",
                     token: String? = nil, timeout: TimeInterval = 20) async -> (Int, Data) {
        // 被注入 / 挂钩（破解 / 拆包）时当作连不上（Hardening.swift）：status 0 走 Failure.network，界面照常提示「无法连接」
        guard !DemoData.enabled, !Hardening.blocksNetwork, let url = URL(string: base + path) else { return (0, Data()) }
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(buildNumber, forHTTPHeaderField: buildHeader)
        if let body {
            r.httpBody = body
            r.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await session.data(for: r), let http = resp as? HTTPURLResponse else { return (0, Data()) }
        // 服务端说这个版本太旧（强制更新开着、低于门槛）：马上问一次 App 状态，「前往更新」那一屏立刻出来
        if http.statusCode == 426 { Task { @MainActor in MaintenanceLock.shared.refreshNow() } }
        // 这个账户被后台冻结了（直播、短剧播放回 403 account_frozen）：同样马上问一次，冻结页立刻盖上
        if http.statusCode == 403, data.count < 4096, String(decoding: data, as: UTF8.self).contains("\"account_frozen\"") {
            Task { @MainActor in MaintenanceLock.shared.refreshNow() }
        }
        return (http.statusCode, data)
    }

    static func json(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }

    /// 不是 2xx：读后端说的是什么（读不懂就按状态码说）
    static func failure(_ status: Int, _ data: Data) -> Failure {
        guard status > 0 else { return .network }
        struct E: Decodable { var error: String?; var message: String?; var attemptsLeft: Int? }
        let e = try? JSONDecoder().decode(E.self, from: data)
        return Failure(status: status, code: e?.error ?? "http_\(status)",
                       message: words(e?.message), attemptsLeft: e?.attemptsLeft, body: data)
    }

    /// 后端的说明是中文写的。英文界面查表换成英文（L10n.en.json 里用后端的原话当键）；表里没有的换成通用的一句，英文界面里不冒出中文
    private static func words(_ server: String?) -> String {
        guard let server, !server.isEmpty else { return L("服务暂时不可用。请稍后再试。") }
        let s = L10n.t(server)
        let chinese = s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        return L10n.isEnglish && chinese ? L("出现问题。请稍后再试。") : s
    }

    static func decode<T: Decodable>(_ status: Int, _ data: Data, as: T.Type) -> Result<T, Failure> {
        guard (200..<300).contains(status) else { return .failure(failure(status, data)) }
        guard let v = try? JSONDecoder().decode(T.self, from: data) else { return .failure(.badReply) }
        return .success(v)
    }

    /// 不用登录的接口
    static func post<T: Decodable>(_ path: String, _ object: [String: Any], as: T.Type, timeout: TimeInterval = 20) async -> Result<T, Failure> {
        let (status, data) = await send("POST", path, body: json(object), timeout: timeout)
        return decode(status, data, as: T.self)
    }

    /// 要登录的接口：带上访问令牌。令牌过期（unauthorized）换一张再试一次；后端说这台设备已经登出 → 本机也退出
    static func authed(_ method: String, _ path: String, body: Data? = nil, type: String = "application/json",
                       timeout: TimeInterval = 20) async -> Result<Data, Failure> {
        var force = false
        while true {
            let token: String
            switch await TokenBroker.shared.token(force: force) {
            case .success(let t): token = t
            case .failure(let f): return .failure(f)
            }
            let (status, data) = await send(method, path, body: body, type: type, token: token, timeout: timeout)
            if (200..<300).contains(status) { return .success(data) }
            let f = failure(status, data)
            if status == 401, f.code == "unauthorized", !force {
                force = true
                continue
            }
            if f.endsSession { await TokenBroker.shared.sessionEnded(f) }
            return .failure(f)
        }
    }

    static func authedJSON<T: Decodable>(_ method: String, _ path: String, _ object: [String: Any]? = nil,
                                         as: T.Type) async -> Result<T, Failure> {
        let body = object.flatMap { json($0) }
        switch await authed(method, path, body: body) {
        case .success(let data):
            guard let v = try? JSONDecoder().decode(T.self, from: data) else { return .failure(.badReply) }
            return .success(v)
        case .failure(let f):
            return .failure(f)
        }
    }

    // MARK: 这台设备

    /// 登录时报给后端的设备（账户页「登录的设备」、新设备登录提醒、光学配对的确认卡上显示）。
    /// 名字是机型（iPhone 17 Pro、iPad（第 9 代）……，DeviceModel.swift）：以前一律「iPhone · Cuven」「iPad · Cuven」，几台认不出来
    @MainActor
    static var device: [String: String] {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        return ["name": DeviceModel.name, "platform": pad ? "ipados" : "ios", "app": appVersion]
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = info?["CFBundleVersion"] as? String ?? "1"
        return "Cuven \(v) (\(b))"
    }

    /// 这台 App 的 build 号（CFBundleVersion）。App 发出去的请求都带在 X-Cuven-Build 里：
    /// 服务端按它做强制更新的门槛（开始播放要过；旧版没带，服务端从系统默认的 User-Agent 认）
    static let buildNumber: String = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    static let buildHeader = "X-Cuven-Build"

    // MARK: 早期访问

    /// 交申请（密码经 TLS 交给后端，后端加胡椒再 PBKDF2，不存明文）
    static func earlyAccess(name: String, want: String, email: String, password: String, platform: String) async -> Result<OK, Failure> {
        await post("/v1/early-access", ["name": name, "want": want, "email": email, "password": password, "platform": platform,
                                        "locale": Locale.current.identifier], as: OK.self)
    }

    // MARK: 登录

    struct Lookup: Decodable, Sendable { var exists: Bool; var name: String?; var disabled: Bool? }

    static func lookup(_ email: String) async -> Result<Lookup, Failure> {
        await post("/v1/auth/lookup", ["email": email], as: Lookup.self)
    }

    static func login(email: String, password: String, device: [String: String]) async -> Result<Tokens, Failure> {
        await post("/v1/auth/login", ["email": email, "password": password, "device": device], as: Tokens.self)
    }

    /// purpose：login（验证码登录）/ reset（忘记密码）。有没有这个账户回答都一样
    static func sendCode(email: String, purpose: String) async -> Result<OK, Failure> {
        await post("/v1/auth/otp/send", ["email": email, "purpose": purpose], as: OK.self)
    }

    enum Verified: Sendable { case tokens(Tokens), reset(String) }

    static func verifyCode(email: String, code: String, purpose: String, device: [String: String]) async -> Result<Verified, Failure> {
        let (status, data) = await send("POST", "/v1/auth/otp/verify",
                                        body: json(["email": email, "code": code, "purpose": purpose, "device": device]))
        if purpose == "reset" {
            struct R: Decodable { var resetToken: String }
            return decode(status, data, as: R.self).map { Verified.reset($0.resetToken) }
        }
        return decode(status, data, as: Tokens.self).map { Verified.tokens($0) }
    }

    /// 忘记密码：验证码换来的票据 + 新密码 → 别的设备全部登出、这台直接登录
    static func resetPassword(ticket: String, password: String, device: [String: String]) async -> Result<Tokens, Failure> {
        await post("/v1/auth/reset", ["resetToken": ticket, "password": password, "device": device], as: Tokens.self)
    }

    static func refresh(_ token: String, nonce: String) async -> Result<Tokens, Failure> {
        await post("/v1/auth/refresh", ["refreshToken": token, "nonce": nonce], as: Tokens.self)
    }

    // MARK: 我的账户

    static func me() async -> Result<User, Failure> {
        struct R: Decodable { var user: User }
        return await authedJSON("GET", "/v1/me", as: R.self).map(\.user)
    }

    // MARK: 用户名、找人（与好友一起看：@ 用户名或电子邮件邀请）

    /// 找到的人：编号、姓名、用户名
    struct Person: Decodable, Equatable, Sendable {
        var id: String
        var name: String
        var username: String?
    }

    struct PersonFound: Decodable, Sendable {
        var user: Person
        var isSelf: Bool?
        enum CodingKeys: String, CodingKey { case user, isSelf = "self" }
    }

    /// 按用户名（可以带 @）或电子邮件找一个人（输入时预览用）：找不到是 404
    static func findPerson(_ q: String) async -> Result<PersonFound, Failure> {
        await authedJSON("POST", "/v1/people/find", ["q": q], as: PersonFound.self)
    }

    struct UsernameCheck: Decodable, Sendable {
        var username: String
        var available: Bool
        var reason: String?
        var mine: Bool?
    }

    /// 这个用户名能不能用（格式、保留词、有没有人用了）
    static func checkUsername(_ u: String) async -> Result<UsernameCheck, Failure> {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#@")
        let q = u.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return await authedJSON("GET", "/v1/me/username?u=\(q)", as: UsernameCheck.self)
    }

    /// 设定用户名（空字符串 = 不要了）
    static func setUsername(_ u: String) async -> Result<User, Failure> {
        struct R: Decodable { var user: User }
        return await authedJSON("PATCH", "/v1/me", ["username": u], as: R.self).map(\.user)
    }

    static func rename(_ name: String) async -> Result<User, Failure> {
        struct R: Decodable { var user: User }
        return await authedJSON("PATCH", "/v1/me", ["name": name], as: R.self).map(\.user)
    }

    /// 已登录时的验证码。purpose：verify（发到自己的邮箱，验明身份）/ email（发到要换成的新地址）
    static func sendMyCode(purpose: String, email: String? = nil) async -> Result<OK, Failure> {
        var body: [String: Any] = ["purpose": purpose]
        if let email { body["email"] = email }
        return await authedJSON("POST", "/v1/me/otp/send", body, as: OK.self)
    }

    /// 核对：verify 回 nil；email 换好以后回新的账户
    static func verifyMyCode(purpose: String, code: String) async -> Result<User?, Failure> {
        struct R: Decodable { var ok: Bool?; var user: User? }
        return await authedJSON("POST", "/v1/me/otp/verify", ["purpose": purpose, "code": code], as: R.self).map(\.user)
    }

    static func changePassword(current: String, new: String) async -> Result<OK, Failure> {
        await authedJSON("POST", "/v1/me/password", ["current": current, "password": new], as: OK.self)
    }

    static func deleteAccount(password: String) async -> Result<OK, Failure> {
        await authedJSON("DELETE", "/v1/me", ["password": password], as: OK.self)
    }

    /// 传自己的照片：回新的 etag
    static func uploadAvatar(_ data: Data, type: String = "image/jpeg") async -> Result<String, Failure> {
        struct R: Decodable { var avatar: String }
        switch await authed("PUT", "/v1/me/avatar", body: data, type: type, timeout: 60) {
        case .success(let d):
            guard let r = try? JSONDecoder().decode(R.self, from: d) else { return .failure(.badReply) }
            return .success(r.avatar)
        case .failure(let f):
            return .failure(f)
        }
    }

    // MARK: 登录的设备

    struct Device: Decodable, Identifiable, Equatable, Sendable {
        var id: String
        var current: Bool
        var method: String?
        var name: String?
        var platform: String?
        var app: String?
        var country: String?
        var city: String?
        var createdAt: Double?
        var lastSeenAt: Double?
    }

    static func devices() async -> Result<[Device], Failure> {
        struct R: Decodable { var devices: [Device] }
        return await authedJSON("GET", "/v1/devices", as: R.self).map(\.devices)
    }

    /// 让一条登录退出。id 是「s_」开头的 base64url（字母、数字、- 和 _）：这几个字原样放进路径——
    /// 以前只留字母数字，「_」被转成 %5F，后端按原样的路径比对找不到，回「没有这台设备」（用户截图），
    /// 「登录的设备」里点「退出登录」从来没成过，换登录时顺手登出这台旧的那一条也没成过，同一台留下好几条
    static func removeDevice(_ id: String) async -> Result<OK, Failure> {
        let safe = id.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? id
        return await authedJSON("DELETE", "/v1/devices/" + safe, as: OK.self)
    }

    /// 路径里一段原样放的字（RFC 3986 的 unreserved）：字母、数字、- . _ ~
    private static let pathSegmentAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    // MARK: 头像图

    /// 七个默认头像（1…7，不用登录）
    static func presetAvatarURL(_ n: Int) -> URL? {
        URL(string: base + "/v1/avatars/\((1...7).contains(n) ? n : 4)")
    }

    /// 自己的照片（要登录；etag 换了地址就换，头像缓存才会重新取）
    static func ownAvatarURL(etag: String) -> URL? {
        let v = etag.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return URL(string: base + "/v1/me/avatar?v=" + v)
    }

    /// 取一张图：security.cuven.us 上要登录的（/v1/me/…）带令牌。回状态码（0 = 没连上）和字节
    static func image(_ url: URL) async -> (Int, Data) {
        guard url.host() == host else { return (0, Data()) }
        var path = url.path(percentEncoded: true)
        if let q = url.query(percentEncoded: true), !q.isEmpty { path += "?" + q }
        guard path.hasPrefix("/v1/me/") else { return await send("GET", path) }
        switch await authed("GET", path) {
        case .success(let d): return (200, d)
        case .failure(let f): return (f.status, Data())
        }
    }
}

// MARK: - 令牌

/// 刷新令牌（钥匙串「refresh」）。nonce：换令牌换到一半（回复丢了）时用的随机数，下次重试带同一个
struct RefreshState: Codable, Equatable, Sendable {
    var token: String
    var nonce: String?
    var sessionId: String
    var userId: String
}

/// 停着的登录（面容 ID 快速登录；钥匙串「faceid」，要面容 ID 才能读）：退出登录那一刻的账户和刷新令牌
struct ParkedLogin: Codable, Sendable {
    var session: AccountSession
    var refresh: RefreshState
}

/// 访问令牌只放内存；刷新令牌在钥匙串。换令牌一次只换一个（并发的两个刷新会互相作废，后端当成被偷）
actor TokenBroker {
    static let shared = TokenBroker()

    private static let item = "refresh"
    static let parkedItem = "faceid"

    private var access: String?
    private var accessUntil = Date.distantPast
    private var accessSession = ""
    private var inflight: Task<Result<String, SecurityAPI.Failure>, Never>?

    // MARK: 钥匙串（同步：登录、退出登录的那一刻就写好，不等 actor）

    static func stored() -> RefreshState? {
        guard let d = Keychain.get(account: item) else { return nil }
        return try? JSONDecoder().decode(RefreshState.self, from: d)
    }

    static func store(_ s: RefreshState?) {
        guard let s, let d = try? JSONEncoder().encode(s) else {
            Keychain.delete(account: item)
            return
        }
        Keychain.set(d, account: item)
    }

    static func randomNonce() -> String {
        var b = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// 停着的登录写进要面容 ID 才能读的那一项（写不用验面容）
    @discardableResult
    static func writeParked(_ p: ParkedLogin) -> Bool {
        guard let d = try? JSONEncoder().encode(p) else { return false }
        return Keychain.set(d, account: parkedItem, biometric: true)
    }

    // MARK: 登录、退出

    /// 登录成功：刷新令牌马上进钥匙串（同步），访问令牌交给 actor（还没交到之前有请求，也只是多换一次）
    static func install(_ t: SecurityAPI.Tokens) {
        store(RefreshState(token: t.refreshToken, nonce: nil, sessionId: t.sessionId, userId: t.user.id))
        let access = t.accessToken, ttl = t.expiresIn, sid = t.sessionId
        Task { await shared.seed(access, ttl: ttl, session: sid) }
    }

    private func seed(_ token: String, ttl: Double, session: String) {
        guard Self.stored()?.sessionId == session, access == nil || accessSession != session else { return }
        set(token, ttl: ttl, session: session)
    }

    private func set(_ token: String, ttl: Double, session: String) {
        access = token
        accessSession = session
        accessUntil = Date().addingTimeInterval(max(30, ttl - 60))
    }

    /// 内存里的访问令牌扔掉（钥匙串的由调用方处理）
    func forget() {
        access = nil
        accessSession = ""
        accessUntil = .distantPast
        inflight?.cancel()
        inflight = nil
    }

    /// 退出登录（没开面容 ID 快速登录）：后端登出这台设备，本机全扔。state：退出那一刻钥匙串里的刷新令牌
    func logout(_ state: RefreshState?) async {
        var token = (access != nil && accessUntil > Date() && accessSession == state?.sessionId) ? access : nil
        forget()
        if token == nil, var s = state {
            // 访问令牌过期了：先用刷新令牌换一张（只为了登出）
            if s.nonce == nil { s.nonce = Self.randomNonce() }
            if case .success(let t) = await SecurityAPI.refresh(s.token, nonce: s.nonce ?? "") { token = t.accessToken }
        }
        guard let token else { return }
        _ = await SecurityAPI.send("POST", "/v1/auth/logout", body: Data("{}".utf8), token: token)
    }

    /// 后端说这台设备已经登出、账户停用：本机也退出（登录页说一句为什么）
    func sessionEnded(_ f: SecurityAPI.Failure) async {
        let had = Self.stored() != nil || access != nil
        forget()
        Self.store(nil)
        guard had else { return }
        await AccountStore.remoteSignedOut(f)
    }

    // MARK: 访问令牌

    /// 现在能用的访问令牌；快过期了（或 force）先换一张。同一时间只换一次，别的请求等着用同一个结果
    func token(force: Bool = false) async -> Result<String, SecurityAPI.Failure> {
        if !force, let a = access, accessUntil > Date(), accessSession == Self.stored()?.sessionId { return .success(a) }
        if let running = inflight { return await running.value }
        let task = Task<Result<String, SecurityAPI.Failure>, Never> { await self.renew() }
        inflight = task
        let r = await task.value
        if inflight == task { inflight = nil }
        return r
    }

    private func renew() async -> Result<String, SecurityAPI.Failure> {
        guard var state = Self.stored() else { return .failure(.signedOut) }
        if state.nonce == nil {
            state.nonce = Self.randomNonce()
            Self.store(state)                                   // 先存再发：回复丢了，下次带同一个 nonce 重试
        }
        var tries = 0
        while true {
            switch await SecurityAPI.refresh(state.token, nonce: state.nonce ?? "") {
            case .success(let t):
                // 换到一半退出登录了：这张不要了（钥匙串里已经没有这一台的令牌）
                guard Self.stored()?.sessionId == state.sessionId else { return .failure(.signedOut) }
                Self.store(RefreshState(token: t.refreshToken, nonce: nil, sessionId: t.sessionId, userId: t.user.id))
                set(t.accessToken, ttl: t.expiresIn, session: t.sessionId)
                let user = t.user
                await AccountStore.refreshed(user)
                return .success(t.accessToken)
            case .failure(let f):
                if f.code == "refresh_race", tries < 2 {
                    tries += 1
                    try? await Task.sleep(for: .milliseconds(400))
                    continue
                }
                if f.status == 401 { await sessionEnded(f) }
                return .failure(f)
            }
        }
    }

    // MARK: 面容 ID 快速登录

    /// 退出登录时停下（不在后端登出）：刷新令牌挪进要面容 ID 才能读的那一项
    static func park(_ session: AccountSession) -> Bool {
        guard let s = stored(), s.userId == session.userId else { return false }
        guard writeParked(ParkedLogin(session: session, refresh: s)) else { return false }
        store(nil)
        Task { await shared.forget() }
        return true
    }

    /// 面容 ID 解锁以后：拿停着的刷新令牌换一对新的。换好的那张先写回停着的那一项（登录页还没走完就被杀掉也不丢），
    /// 登录页最后一步（AccountStore.signIn）才挪回平常那一项。后端说已经登出 → 停着的那一项删掉
    func restore(_ parked: ParkedLogin) async -> Result<SecurityAPI.Tokens, SecurityAPI.Failure> {
        var state = parked.refresh
        if state.nonce == nil {
            state.nonce = Self.randomNonce()
            Self.writeParked(ParkedLogin(session: parked.session, refresh: state))
        }
        switch await SecurityAPI.refresh(state.token, nonce: state.nonce ?? "") {
        case .success(let t):
            var session = parked.session
            session.username = t.user.name
            session.email = t.user.email.lowercased()
            Self.writeParked(ParkedLogin(session: session,
                                         refresh: RefreshState(token: t.refreshToken, nonce: nil, sessionId: t.sessionId, userId: t.user.id)))
            return .success(t)
        case .failure(let f):
            if f.status == 401 { Keychain.delete(account: Self.parkedItem) }
            return .failure(f)
        }
    }
}
