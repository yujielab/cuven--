import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 用户自己的那一份、登录被拒是哪一种、服务器给的线路表
extension EmbyClient {
    // MARK: 用户自己的那一份

    /// 权限、藏没藏库。问到了顺手交给 heard
    @discardableResult
    func me() async throws -> EmbyUser {
        let u: EmbyUser = try Self.decode(try await call("GET", "/Users/\(try account())"))
        heard?(u)
        return u
    }

    /// 用户在服务器上藏起来过几个库没有，还有哪几个不想在「最新」里看到。不给看的当都没有；
    /// 服务器忙：再问一次，还不行照上次的——别因为这一句整轮更新都不做了
    func tastes() async throws -> (hides: Bool, skipped: [String]) {
        for turn in 0... {
            do {
                let u = try await me()
                return (u.hides, u.skipped)
            } catch let e as ExternalError {
                switch e {
                case .notFound, .forbidden, .badResponse: return (false, [])
                case .server(let code) where code != 429:
                    if turn > 0 { if let hid { return (hid, []) } else { throw e } }
                default: throw e
                }
            }
            do { try await Task.sleep(nanoseconds: UInt64(patience * 1e9)) } catch { throw ExternalError.cancelled }
        }
        return (false, [])
    }

    func hides() async throws -> Bool { try await tastes().hides }

    // MARK: 登录被拒是哪一种

    /// 密码不对，还是账户、设备、网络被挡在外面：前一种再试会把账户锁住，后一种多半过一阵就好
    static func refusal(_ res: HTTPURLResponse, _ body: Data) -> ExternalError? {
        if isChallenge(res) { return .challenged }
        let said = String(decoding: body.prefix(600), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch res.statusCode {
        case 401:
            // 4.7 停用、不许这台设备、不许外网也回 401，只在正文里写着（总是英文）；密码不对写的是「Invalid username or password entered.」
            return ["currently disabled", "not allowed access", "forbidden"].contains { said.contains($0) } ? .denied : .signIn
        case 403:
            // 服务器自己说的是一句话；回一整张网页的是它前面的防火墙
            return said.hasPrefix("<") || isBarred(said) ? .blocked : .denied
        default: return problem(res.statusCode)
        }
    }

    /// 管理员只许指定的客户端（有的服务端、反代按客户端的名字放行）：和账户、密码都没关系，换个账户再试也一样。
    /// 「{"ErrorCode":"CLIENT_BLOCKED","Message":"this client is disabled by server administrator"}」「Client not allowed」
    static func isBarred(_ said: String) -> Bool {
        said.range(of: #"client[_ ](is |was |has been )?(blocked|disabled|banned|forbidden|denied|rejected|not[_ ](allowed|permitted|supported|authorized))|(blocked|disabled|forbidden|unsupported|disallowed)[_ ]client|客户端.{0,8}(禁|不允许|不支持|拦)|(禁止|禁用|不允许|不支持).{0,8}客户端"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Cloudflare 的人机验证
    static func isChallenge(_ res: HTTPURLResponse) -> Bool { res.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge" }

    // MARK: 线路表

    /// 装了线路插件的服务器（uhdnow/emby_ext_domains）自己列着几条。没有的、看不懂的是空的
    func domains() async -> [(name: String, url: String)] {
        guard let d = try? await call("GET", "/System/Ext/ServerDomains", limit: 1 << 20, timeout: 10), let v = try? JSONSerialization.jsonObject(with: d) else { return [] }
        let list = v as? [Any] ?? (v as? [String: Any])?["data"] as? [Any] ?? []
        return list.prefix(30).compactMap { one in
            if let u = one as? String { return (name: "", url: u) }
            guard let o = one as? [String: Any], let u = o["url"] as? String, !u.isEmpty else { return nil }
            return (name: (o["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), url: u)
        }
    }
}
