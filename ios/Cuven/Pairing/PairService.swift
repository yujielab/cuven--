import Foundation
import LocalAuthentication

// MARK: - 光学配对的后端（security.cuven.us /v1/pair/*）
//
// 要登录的设备（这台 iPhone 的登录页「光学 ID 登录」，或者网页）：open → 显示粒子云 → wait 长轮询（快到期、没人扫过就提前换一团）
//   → 批准以后 wait 里直接拿到一套登录令牌（30 秒内再问还是给这一份，断网没收到也不用重扫）。
// 已登录的 iPhone（账户页「扫描登录其他设备」）：扫到 → peek 看是哪台设备、离你多远 → 面容 ID / 设备密码 → approve。
//   扫描端凭自己的登录（访问令牌）去批准：以前的设备令牌、「先验证一下身份」那一步都没有了。
// 后端：没有这一团或 secret 对不上回 not_found（多半是误读，接着扫）；真有这一团只是过期、用过了回 expired / used；
//   那台设备不在同一个国家或地区，批准时先回 409 needs_ack，用户点第二下确认它就在面前再带 ackFar。

enum PairService {
    /// exp：毫秒（后端的时钟）；ttl：秒
    struct Opened: Decodable { let ok: Bool?; let id: UInt32; let secret: UInt32; let poll: String; let ttl: Int?; let exp: Double }
    /// 要登录的那台设备：自报的名字、大概在哪儿、IP 前几段、那边的当地时间。缺哪项都按空的算
    struct Who: Decodable {
        let device: String; let geo: String; let ip: String; let time: String
        private enum CodingKeys: String, CodingKey { case device, geo, ip, time }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            device = (try? c.decodeIfPresent(String.self, forKey: .device)) ?? ""
            geo = (try? c.decodeIfPresent(String.self, forKey: .geo)) ?? ""
            ip = (try? c.decodeIfPresent(String.self, forKey: .ip)) ?? ""
            time = (try? c.decodeIfPresent(String.self, forKey: .time)) ?? ""
        }
    }
    /// 后端拿扫描端自己的请求和那台设备比：level = same_network（同一个网段 / 同一家运营商）、same_country、foreign、unknown；
    /// org、country 是那台设备的网络运营方、国家或地区（两位代码）
    struct Near: Decodable { let level: String?; let org: String?; let country: String? }
    /// wait 的回复：pending / peeked（还在等；peeked = 有人扫过）、approved（带 session：给这台设备的登录，30 秒内再问还是这一份）、
    /// cancelled、expired
    struct Waited: Decodable {
        let status: String?
        let exp: Double?
        let session: SecurityAPI.Tokens?

        var open: Bool { status == "pending" || status == "peeked" }
        var peeked: Bool { status == "peeked" }
    }
    /// peek 看到的：哪台设备、离你多远、打开了多久（秒；后端不回就是 nil）
    struct Peeked { let who: Who; let near: Near?; let age: Double? }

    enum Failure: Error { case network, server(String, String) }

    private static func failure(_ f: SecurityAPI.Failure) -> Failure {
        f.isNetwork ? .network : .server(f.code, f.message)
    }

    // MARK: 显示的那一边

    static func open(device: [String: String]) async throws -> Opened {
        switch await SecurityAPI.post("/v1/pair/open", ["device": device], as: Opened.self) {
        case .success(let o): return o
        case .failure: throw Failure.server("open", L("无法开始配对。请稍后再试。"))
        }
    }

    /// ms：后端最多等多久（0…20000）。到点前没结果回 pending / peeked
    static func wait(_ o: Opened, ms: Int = 20000) async -> Waited? {
        let w = max(0, min(20000, ms))
        guard case .success(let r) = await SecurityAPI.post("/v1/pair/wait", ["id": o.id, "poll": o.poll, "wait": w],
                                                             as: Waited.self, timeout: 30) else { return nil }
        return r
    }

    static func cancel(_ o: Opened) {
        let id = o.id, poll = o.poll
        Task.detached { _ = await SecurityAPI.post("/v1/pair/cancel", ["id": id, "poll": poll], as: SecurityAPI.OK.self) }
    }

    /// 显示端下一步：drop = 不画这一团了（本机时钟都过了到期时间，还没等到后端回话）；
    /// rotate = 快到期了、上一次 wait 时还没人扫过 → 先开下一团换上去，再取消这一团（以前等后端说过期才换：最后那几秒扫到的，批准时都会失败）；
    /// wait(ms) = 长轮询这么久（有人扫过、或者换不了：一直等；不然等到「该换了」那一刻）
    enum DisplayStep: Equatable { case drop, rotate, wait(Int) }
    static let rotateAhead: Double = 8
    static func displayStep(left: Double, peeked: Bool, noRotate: Bool) -> DisplayStep {
        if !(left >= -1) { return .drop }
        if left < rotateAhead, !peeked, !noRotate { return .rotate }
        if peeked || noRotate { return .wait(20000) }
        return .wait(Int(max(0, min(20000, (left - rotateAhead) * 1000))))
    }

    // MARK: 扫描的那一边

    /// 扫到的（编号, 密钥）
    struct Target: Equatable, Sendable {
        let id: UInt32; let secret: UInt32
        var key: UInt64 { PairCodec.key(id: id, secret: secret) }
    }
    /// 问后端扫到的是哪台设备（要登录）。错误码：not_found（没认清：多半是误读）、expired / used（真有这一团，但不能用了）、
    /// rate_limited……
    static func peek(_ t: Target) async -> Result<Peeked, Failure> {
        struct R: Decodable { let who: Who; let near: Near? }
        switch await SecurityAPI.authedJSON("POST", "/v1/pair/peek", ["id": t.id, "secret": t.secret], as: R.self) {
        case .success(let r): return .success(Peeked(who: r.who, near: r.near, age: nil))
        case .failure(let f): return .failure(failure(f))
        }
    }

    /// ackFar：那台设备不在同一个国家或地区，用户点了第二下确认它就在面前（不带 → 后端回 409 needs_ack）
    static func approve(_ t: Target, ackFar: Bool = false) async -> Result<Void, Failure> {
        var b: [String: Any] = ["id": t.id, "secret": t.secret]
        if ackFar { b["ackFar"] = true }
        switch await SecurityAPI.authedJSON("POST", "/v1/pair/approve", b, as: SecurityAPI.OK.self) {
        case .success: return .success(())
        case .failure(let f): return .failure(failure(f))
        }
    }

    enum OwnerCheck: Equatable { case ok, cancelled, refused(String) }
    static var noPasscodeText: String { L("要批准其他设备登录，请先在「设置」中设置设备密码。") }
    /// 批准之前：面容 ID / 触控 ID / 设备密码。提示语是固定的（不放那台设备自报的名字）。
    /// 没设设备密码的设备不让批准（以前直接放过：谁拿着没锁的手机都能批准）
    static func confirmOwner() async -> OwnerCheck {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            if let e = err, e.domain == LAErrorDomain, e.code == LAError.Code.passcodeNotSet.rawValue { return .refused(noPasscodeText) }
            return .refused(L("这台设备暂时无法验证身份。请稍后再试。"))
        }
        do {
            return try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L("批准另一台设备登录你的 Cuven 账户")) ? .ok : .cancelled
        } catch let e as LAError where e.code == .passcodeNotSet {
            return .refused(noPasscodeText)
        } catch {
            return .cancelled
        }
    }
}
