import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// Plex 里 EmbyClient 自己要用的两样：请求头怎么写，一个地址是哪台服务器。别的都在 PlexBridge（要出口 ExternalHTTP 才编得了）
struct PlexIdentity: Decodable {
    var id: String, version: String
    private struct Box: Decodable {
        var id: String?, version: String?
        init(from d: Decoder) throws { let f = try EmbyFields(d); id = f.text("machineIdentifier"); version = f.text("version") }
    }
    init(from d: Decoder) throws {
        guard let b: Box = try EmbyFields(d).one("MediaContainer"), let i = b.id else { throw ExternalError.notServer }
        (id, version) = (i, b.version ?? "")
    }

    /// 照实说自己是谁：产品名、版本、系统都是真的
    static func headers(_ d: ExternalDevice, token: String?) -> [String: String] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        // 头里只放得下 ASCII。没有权限看设备名的 App 拿到的本来就是「iPhone」「iPad」
        let name = !d.name.isEmpty && d.name.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 31 } ? d.name : "iPhone"
        var h = ["X-Plex-Client-Identifier": d.id, "X-Plex-Product": "Cuven Max", "X-Plex-Version": d.version, "X-Plex-Platform": "iOS",
                 "X-Plex-Platform-Version": "\(v.majorVersion).\(v.minorVersion)", "X-Plex-Device": name, "X-Plex-Device-Name": name, "X-Plex-Device-Vendor": "Apple"]
        if let token, !token.isEmpty { h["X-Plex-Token"] = token }
        return h
    }

    /// 不用登录就能问的那一条：是哪台、什么版本。不带令牌
    static func ask(_ base: String, _ http: ExternalTransport, _ patience: Double = 10) async throws -> PlexIdentity {
        guard let u = URL(string: base + "/identity") else { throw ExternalError.badAddress }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patience)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        let (d, res) = try await http.send(r, limit: 1 << 16)
        if let e = EmbyClient.problem(res.statusCode) { throw e == .forbidden || e == .signIn ? ExternalError.blocked : e == .notFound ? .notServer : e }
        guard let one: PlexIdentity = try? EmbyClient.decode(d) else { throw ExternalError.notServer }
        return one
    }
}
