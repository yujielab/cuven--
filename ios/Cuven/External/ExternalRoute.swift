import Foundation
import Network

/// 本机代理 /e/<令牌>/… 的一个连接：回应由 ExternalReel / ExternalRelay 边算边写（PrecacheServer 收下请求以后交过来）
final class ReelConnection: ReelReply, @unchecked Sendable {
    let headOnly: Bool
    let range: String?
    private let c: NWConnection
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var gone = false
    private var chunked = false

    private init(_ c: NWConnection, headOnly: Bool, range: String?) {
        self.c = c
        self.headOnly = headOnly
        self.range = range
    }

    static func serve(_ c: NWConnection, _ reel: ReelService, rel: String, query: String?, range: String?, headOnly: Bool) {
        let r = ReelConnection(c, headOnly: headOnly, range: range)
        r.watch()
        let t = Task.detached(priority: .userInitiated) { await reel.respond(rel, query: query, r) }
        r.hold(t)
    }

    private func hold(_ t: Task<Void, Never>) {
        lock.lock()
        let late = gone
        task = t
        lock.unlock()
        if late { t.cancel() }
    }

    private var isGone: Bool { lock.lock(); defer { lock.unlock() }; return gone }

    /// 播放器那头断了（跳走、关掉、换了一档）：读到一半的也停，不在用户的服务器上白读
    private func drop() {
        lock.lock()
        let t = gone ? nil : task
        gone = true
        lock.unlock()
        t?.cancel()
        c.cancel()
    }

    private func watch() {
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.drop()
            default: break
            }
        }
        // 要完一样就关（Connection: close），那头不会再发什么：收到结尾 = 断了。
        // 只看 stateUpdateHandler 的话，等着用户的服务器回话的那一会儿断了是不知道的
        c.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, done, error in
            if done || error != nil { self?.drop() }
        }
    }

    private func send(_ data: Data) async throws {
        guard !isGone else { throw ReelGone() }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: data, completion: .contentProcessed { e in
                if e == nil { k.resume() } else { k.resume(throwing: ReelGone()) }
            })
        }
    }

    // MARK: ReelReply

    func begin(_ code: Int, type: String, length: Int64?, extra: String) async throws {
        let reasons = [200: "OK", 206: "Partial Content", 204: "No Content", 404: "Not Found", 416: "Range Not Satisfiable",
                       502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout"]
        var h = "HTTP/1.1 \(code) \(reasons[code] ?? "Error")\r\n"
        if !type.isEmpty { h += "Content-Type: \(type)\r\n" }
        if let length { h += "Content-Length: \(length)\r\n" } else { h += "Transfer-Encoding: chunked\r\n"; chunked = true }
        h += "Cache-Control: no-store\r\nConnection: close\r\n\(extra)\r\n"
        try await send(Data(h.utf8))
    }

    func write(_ data: Data) async throws {
        guard !headOnly, !data.isEmpty else { return }
        guard chunked else { return try await send(data) }
        var d = Data(String(data.count, radix: 16).utf8)
        d.append(contentsOf: [13, 10])
        d.append(data)
        d.append(contentsOf: [13, 10])
        try await send(d)
    }

    func finish() async {
        if chunked, !headOnly { try? await send(Data("0\r\n\r\n".utf8)) }
        // 发完再关：最后一条消息发出去以后断开
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [c] _ in c.cancel() })
    }

    func abort() { c.cancel() }
}
