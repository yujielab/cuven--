import Foundation

/// 「使用代码登录」：Jellyfin 的「快速连接」。App 出一个六位数字，人在已经登录的 Jellyfin 里批准，这边就换到令牌，密码一次都不经手。
/// 这样登录的服务器没有存着的密码（ExternalSecret.password 是 nil，和「密码是空的」不一样）：令牌作废了只能等人重新登录
extension EmbyClient {
    struct Code: Decodable, Sendable {
        var code: String, secret: String

        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            guard let c = f.text("Code"), let s = f.text("Secret") else { throw ExternalError.badResponse }
            (code, secret) = (c, s)
        }
    }

    struct Entry: Sendable { var userId: String, name: String, token: String, policy: ExternalPolicy? }

    /// 管理员开没开。Emby 没有这一样
    func offersCode() async throws -> Bool {
        guard kind == .jellyfin else { return false }
        do { return String(decoding: try await bare.call("GET", "/QuickConnect/Enabled", limit: 4096, timeout: 10), as: UTF8.self).lowercased().contains("true") }
        catch ExternalError.notFound { return false }
    }

    func newCode() async throws -> Code {
        // 10.8 只有 GET 的那一条，12 只有 POST 的
        do { return try Self.decode(try await bare.call("POST", "/QuickConnect/Initiate", limit: 1 << 16, timeout: 15)) }
        catch let e as ExternalError where e == .notFound || e == .badResponse { return try Self.decode(try await bare.call("GET", "/QuickConnect/Initiate", limit: 1 << 16, timeout: 15)) }
    }

    /// 批准了没有。过了期的抛 notFound
    func isApproved(_ c: Code) async throws -> Bool {
        struct Answer: Decodable { var yes: Bool; init(from d: Decoder) throws { yes = try EmbyFields(d).flag("Authenticated") } }
        return (try Self.decode(try await bare.call("GET", "/QuickConnect/Connect", [("secret", c.secret)], limit: 1 << 16, timeout: 10)) as Answer).yes
    }

    /// 批准过的换成令牌
    func enter(_ c: Code) async throws -> Entry {
        let r: EmbySignIn
        // 批准过了还不让进：是账户、设备的事，没有密码对不对这一说
        do { r = try Self.decode(try await bare.call("POST", "/Users/AuthenticateWithQuickConnect", body: ["Secret": c.secret])) }
        catch let e as ExternalError where e == .forbidden || e == .signIn { throw ExternalError.denied }
        guard let user = r.user, let token = r.token, !user.isEmpty, !token.isEmpty else { throw ExternalError.badResponse }
        return Entry(userId: user, name: r.name ?? "", token: token, policy: r.policy)
    }

    /// 同一个人的另一台设备也用代码登录，由手上这个登录批准：分享影片时给云端的那一次（ExternalShare），没有密码可用
    func enter(approvedBy me: EmbyClient) async throws -> Entry {
        // 后来把「快速连接」关掉了的也是 notFound：说要重新登录，不说影片没了
        do {
            let c = try await newCode()
            try await me.call("POST", "/QuickConnect/Authorize", [("code", c.code)], timeout: 15)
            return try await enter(c)
        } catch ExternalError.notFound { throw ExternalError.signIn }
    }

    /// 还没登录的样子
    private var bare: EmbyClient {
        var c = self
        c.token = nil
        return c
    }
}
