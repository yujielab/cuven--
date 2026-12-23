// 本机的 HTTP 服务器：请求收下以后交给 ReelService，和 App 里的 PrecacheServer 一样。
// Mac 上连「怎么写回去」都用 App 里那一份（ExternalRoute.swift 的 ReelConnection）；Linux 没有 Network 框架，用普通的 socket
import Foundation
#if canImport(Network)
import Network
#else
import Glibc
#endif

/// 手上的几件事，各从什么时候起：还没答完的请求（播放器走了以后应该一件不剩），正等着的认字、编码。卡住了问得出卡在谁那儿
final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var on: [Int: (what: String, since: Date)] = [:]
    private var last = 0
    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var count: Int { sync { on.count } }
    /// 「s0/3.vtt 58.2」，等得最久的在前
    var list: [String] { sync { on.sorted { $0.key < $1.key }.map { "\($0.value.what) \((Date().timeIntervalSince($0.value.since) * 10).rounded() / 10)" } } }
    func begin(_ what: String) -> Int { sync { last += 1; on[last] = (what, Date()); return last } }
    func end(_ i: Int) { sync { on[i] = nil } }
    func during<T>(_ what: String, _ f: () throws -> T) rethrows -> T {
        let i = begin(what)
        defer { end(i) }
        return try f()
    }
}

/// 正等着谁：认字的、编码器
let doing = Tally()

private final class Counted: ReelService {
    private let reel: ReelService, tally: Tally, token: String
    init(_ reel: ReelService, _ tally: Tally, _ token: String) { self.reel = reel; self.tally = tally; self.token = token }
    func respond(_ rel: String, query: String?, _ reply: ReelReply) async {
        let i = tally.begin("\(token)/\(rel)")
        await reel.respond(rel, query: query, reply)
        tally.end(i)
    }
    func close() async { await reel.close() }
}

final class LocalServer: @unchecked Sendable {
    private let lock = NSLock(), tally = Tally()
    private var reels: [String: ReelService] = [:]
    private(set) var port: UInt16 = 0
    var busy: Int { tally.count }
    var asks: [String] { tally.list }

    func mount(_ r: ReelService, token: String) { lock.lock(); reels[token] = Counted(r, tally, token); lock.unlock() }
    func unmount(_ token: String) { lock.lock(); reels[token] = nil; lock.unlock() }

    private struct Request { var headOnly: Bool, range: String?, reel: ReelService?, rel: String, query: String? }

    private func parse(_ head: Data) -> Request {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        var range: String?
        for l in lines.dropFirst() where l.lowercased().hasPrefix("range:") { range = l.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        let target = first.count > 1 ? String(first[1]) : "/", cut = target.firstIndex(of: "?")
        let path = String(target[..<(cut ?? target.endIndex)]), query = cut.map { String(target[target.index(after: $0)...]) }
        let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
        lock.lock()
        let reel = parts.count == 3 && parts[0] == "e" ? reels[parts[1]] : nil
        lock.unlock()
        return Request(headOnly: first.first == "HEAD", range: range, reel: reel, rel: parts.last ?? "", query: query)
    }

    #if canImport(Network)

    private let q = DispatchQueue(label: "local-server")
    private var listener: NWListener?

    func start() {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let l = try! NWListener(using: p), up = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { if case .ready = $0 { up.signal() } }
        l.newConnectionHandler = { [self] c in
            c.start(queue: q)
            read(c, Data())
        }
        l.start(queue: q)
        up.wait()
        listener = l
        port = l.port!.rawValue
    }

    private func read(_ c: NWConnection, _ had: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 32 << 10) { [self] d, _, done, e in
            let head = had + (d ?? Data())
            if let end = head.range(of: Data("\r\n\r\n".utf8)) {
                let r = parse(head[..<end.lowerBound])
                if let reel = r.reel { return ReelConnection.serve(c, reel, rel: r.rel, query: r.query, range: r.range, headOnly: r.headOnly) }
                c.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), contentContext: .finalMessage,
                       isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            } else if done || e != nil || head.count > 64 << 10 {
                c.cancel()
            } else {
                read(c, head)
            }
        }
    }

    #else

    func start() {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { s in
                guard bind(fd, s, n) == 0, listen(fd, 64) == 0, getsockname(fd, s, &n) == 0 else { fatalError("listen") }
            }
        }
        port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { continue }
                Thread.detachNewThread { self.handle(c) }
            }
        }
    }

    private func handle(_ c: Int32) {
        var head = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil, head.count < 32 << 10 {
            let n = recv(c, &buf, buf.count, 0)
            guard n > 0 else { Glibc.close(c); return }
            head.append(contentsOf: buf[0..<n])
        }
        let r = parse(head), reply = SocketReply(c, headOnly: r.headOnly, range: r.range)
        reply.watch(Task.detached {
            if let reel = r.reel { return await reel.respond(r.rel, query: r.query, reply) }
            try? await reply.begin(404, type: "text/plain", length: 0, extra: "")
            await reply.finish()
        })
    }

    #endif
}

#if canImport(Glibc)
final class SocketReply: ReelReply, @unchecked Sendable {
    let headOnly: Bool
    let range: String?
    private let c: Int32
    private let q = DispatchQueue(label: "reply")
    private let lock = NSLock()
    private var gone = false
    private var chunked = false

    init(_ c: Int32, headOnly: Bool, range: String?) {
        self.c = c; self.headOnly = headOnly; self.range = range
    }

    private func drop() {
        lock.lock()
        let was = gone
        gone = true
        lock.unlock()
        if !was { shutdown(c, Int32(SHUT_RDWR)) }
    }

    /// 播放器那头断了：正在读的也停。连接只在这里关：别处先关了，号马上给了下一条连接，这里就把人家的请求读走了
    func watch(_ t: Task<Void, Never>) {
        Thread.detachNewThread { [self] in
            var b = [UInt8](repeating: 0, count: 64)
            while recv(c, &b, b.count, 0) > 0 {}
            t.cancel()
            drop()
            q.sync { _ = Glibc.close(c) }
        }
    }

    private func send(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            q.async { [self] in
                lock.lock(); let dead = gone; lock.unlock()
                guard !dead else { return k.resume(throwing: ReelGone()) }
                let ok = d.withUnsafeBytes { p -> Bool in
                    var at = 0
                    while at < p.count {
                        let n = Glibc.send(c, p.baseAddress! + at, p.count - at, Int32(MSG_NOSIGNAL))
                        if n <= 0 { return false }
                        at += n
                    }
                    return true
                }
                if ok { k.resume() } else { k.resume(throwing: ReelGone()) }
            }
        }
    }

    func begin(_ code: Int, type: String, length: Int64?, extra: String) async throws {
        var h = "HTTP/1.1 \(code) X\r\n"
        if !type.isEmpty { h += "Content-Type: \(type)\r\n" }
        if let length { h += "Content-Length: \(length)\r\n" } else { h += "Transfer-Encoding: chunked\r\n"; chunked = true }
        h += "Connection: close\r\n\(extra)\r\n"
        try await send(Data(h.utf8))
    }

    func write(_ data: Data) async throws {
        guard !headOnly, !data.isEmpty else { return }
        guard chunked else { return try await send(data) }
        var d = Data((String(data.count, radix: 16) + "\r\n").utf8)
        d.append(data)
        d.append(Data("\r\n".utf8))
        try await send(d)
    }

    func finish() async {
        if chunked, !headOnly { try? await send(Data("0\r\n\r\n".utf8)) }
        q.async { [self] in drop() }
    }

    func abort() { drop() }
}

/// Linux 上没有 CryptoKit：Digest 要的两种摘要叫系统的命令算
func digestOnLinux(_ algorithm: String, _ s: String) -> String {
    let p = Process(), i = Pipe(), o = Pipe()
    p.executableURL = URL(fileURLWithPath: algorithm.hasPrefix("SHA-256") ? "/usr/bin/sha256sum" : "/usr/bin/md5sum")
    p.standardInput = i
    p.standardOutput = o
    try! p.run()
    i.fileHandleForWriting.write(Data(s.utf8))
    try! i.fileHandleForWriting.close()
    let d = o.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: d, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
}
#endif
