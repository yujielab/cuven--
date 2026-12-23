import Foundation

/// 用代码登录的服务器没有存着的密码：要用密码的那几处换个办法
extension ExternalStore {
    /// 出错时说的那句：用代码登录的那台没有密码，不说「密码不正确」
    func message(_ e: ExternalError, _ id: String) -> String {
        e == .signIn && secret(id).password == nil && server(id)?.kind.isMediaServer == true ? L("登录已过期。请重新登录。") : e.message
    }

    /// 用代码登录的只改地址：没有密码可以再登录一次，把手上的令牌带到新地址上，那边认就行
    func carried(_ f: ExternalConnect.Found, _ old: ExternalServer) async throws -> ExternalConnect.Draft {
        var s = old
        (s.base, s.version, s.trusted) = (f.base, f.version, f.trusted)
        let k = secret(old.id), http = ExternalHTTP(server: s, secret: k)
        do {
            s.policy = try await EmbyClient(kind: s.kind, base: s.base, transport: http, device: Self.device, userId: s.userId, token: k.token).me().policy ?? s.policy
            return ExternalConnect.Draft(server: s, secret: k, http: http, device: Self.device, isCarried: true)
        } catch {
            http.shutdown()
            throw error
        }
    }
}
