import Foundation

/// 正在等人批准的一个代码
struct ExternalPairing: Sendable {
    let found: ExternalConnect.Found
    let code: String
    private let ticket: EmbyClient.Code
    private let client: EmbyClient
    private let http: ExternalHTTP
    private let device: ExternalDevice
    /// 服务器上十分钟作废
    static let life = 600.0

    /// 那边开没开。问不到的当没开
    static func isOffered(_ f: ExternalConnect.Found, device: ExternalDevice) async -> Bool {
        let http = ExternalHTTP(base: f.base, login: nil, trusted: f.trusted)
        defer { http.shutdown() }
        return (try? await EmbyClient(kind: f.kind, base: f.base, transport: http, device: device).offersCode()) == true
    }

    static func begin(_ f: ExternalConnect.Found, device: ExternalDevice) async throws -> ExternalPairing {
        let http = ExternalHTTP(base: f.base, login: nil, trusted: f.trusted), c = EmbyClient(kind: f.kind, base: f.base, transport: http, device: device)
        do {
            let t = try await c.newCode()
            return ExternalPairing(found: f, code: t.code, ticket: t, client: c, http: http, device: device)
        } catch {
            http.shutdown()
            throw error
        }
    }

    /// 隔几秒问一次，批准了就是一台能收进来的服务器；过了期的是 nil。只在那一页开着时等，停下、出错都收掉连接
    func wait(every: Double = 5, life: Double = ExternalPairing.life) async throws -> ExternalConnect.Draft? {
        let end = Date().addingTimeInterval(life)
        var misses = 0, done = false
        defer { if !done { http.shutdown() } }
        while Date() < end {
            do { try await Task.sleep(nanoseconds: UInt64(every * 1e9)) } catch { throw ExternalError.cancelled }
            do {
                guard try await client.isApproved(ticket) else { misses = 0; continue }
                let e = try await client.enter(ticket)
                var s = ExternalServer(id: ExternalPath.serverID(kind: found.kind, base: found.base, username: e.name, serverId: found.serverId), kind: found.kind, name: found.name,
                                       base: found.base, username: e.name, userId: e.userId, serverId: found.serverId, version: found.version, trusted: found.trusted)
                s.policy = e.policy
                done = true
                return ExternalConnect.Draft(server: s, secret: ExternalSecret(password: nil, token: e.token), http: http, device: device)
            } catch ExternalError.notFound {
                return nil
            } catch let e as ExternalError {
                // 去 Jellyfin 里批准的那一会儿，这边切到了后台，手上那一问多半断了
                misses += 1
                guard e == .unreachable || e.isBusy, misses < 6 else { throw e }
            }
        }
        return nil
    }

    func close() { http.shutdown() }
}

private extension ExternalError {
    var isBusy: Bool { if case .server = self { return true } else { return false } }
}
