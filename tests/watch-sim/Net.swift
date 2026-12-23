// 假的房间服务器和连接（进程里直接传，带模拟的网络延迟）。只给模拟用。
import Foundation

@MainActor final class FakeServer {
    static let shared = FakeServer()
    /// 服务器的钟比本机的单调时钟多这么多毫秒
    let clockOffset = 1_766_300_000_000.0
    var upDelay = 0.020, upJitter = 0.010        // 客户端 → 服务器（秒）
    var downDelay = 0.030, downJitter = 0.015    // 服务器 → 客户端
    var now: Double { nowMS() + clockOffset }
    var state: [String: Any] = ["playing": false, "pos": 0.0, "at": 0.0, "cause": "created", "seq": 1]
    var started = true
    var media: [String: Any] = ["path": "/m/film.mkv", "title": "电影", "kind": "movie"]
    weak var socket: FakeSocket?
    var waitTimer: DispatchWorkItem?
    var waiting = false
    var waitFrom = 0.0
    var waitBudget = 2
    var lead = 300.0
    var received: [String] = []      // 收到的操作（play / pause / seek / buffer…）
    var alone = false                // 房间里只有自己（自己是发起人）
    var commands: [String] = []      // 收到的操作带位置
    var loading = false, resumeOnLoaded = true
    var roomInfo: [String: Any]?     // GET /v1/rooms/… 回什么（nil：连不上）
    // 分享的影片：云端存着哪几份、各有哪些；房间里放着的是哪一份
    var shares: [String: [String]] = [:]
    var playing: String?
    var opened: [String] = []        // 谁去打开过哪一份（ExternalShare 的替身记的）
    var knowsShare = true            // false：后台还不会放分享的影片
    var tooOld = false
    var urls: [String] = []          // 连接的地址
    var posted: [(line: String, body: [String: Any])] = []
    var refuse: String?              // 建房、换一份时回的错误码
    var sent: [String] = []          // WebSocket 上收到的原文
    /// 和真的一样长：链接只认 50 个字符以上的
    static func key(_ id: String) -> String { id + String(repeating: "k", count: 60) }
    private func id(_ key: Any?) -> String? { (key as? String).flatMap { k in shares.keys.first { Self.key($0) == k } } }
    var link: String { "https://watch.cuven.us/s?key=" + (playing.map(Self.key) ?? "") + "&w=123456" }
    var share: Any { playing.map { ["id": $0, "key": Self.key($0)] } ?? NSNull() }
    /// 朋友分享了一份，房间里放的就是它
    func put(_ id: String, _ paths: [String]) { shares[id] = paths; playing = id }
    /// 朋友停止分享了
    func revoke() { playing.map { shares[$0] = nil }; playing = nil; send(["t": "share", "share": NSNull()]) }
    /// 建房、换一份。nil：不归这里
    func http(_ r: URLRequest) -> (Int, [String: Any])? {
        let path = r.url?.path ?? "", method = r.httpMethod ?? "GET"
        guard method == "PUT" || (method == "POST" && path.hasPrefix("/v1/rooms")) else { return nil }
        let body = (r.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        posted.append((method + " " + path, body))
        if path.hasSuffix("/invite") { return (200, ["user": ["id": "u9", "name": "小红"]]) }
        if let refuse { return (410, ["error": refuse, "message": "x"]) }
        if knowsShare, body["key"] != nil {
            guard let id = id(body["key"]) else { return (400, ["error": "share_invalid", "message": "x"]) }
            playing = id
            if method == "PUT" { send(["t": "share", "share": share, "link": link]) }
        }
        if method == "POST" {
            media = body["media"] as? [String: Any] ?? media
            started = false
            alone = true
            setState(["playing": false, "pos": 0.0, "at": now, "cause": "created"])
        }
        return (200, ["code": "ROOM", "ok": true, "url": playing == nil ? "https://watch.cuven.us/w/123456?key=" + String(repeating: "r", count: 22) : link])
    }
    func member(_ ev: String) {
        send(["t": "member", "ev": ev, "member": ["id": "other", "uid": "other-u", "name": "小明"]])
    }
    private var lastDown = 0.0

    func expected(_ t: Double) -> Double {
        let playing = state["playing"] as? Bool ?? false
        let pos = state["pos"] as? Double ?? 0, at = state["at"] as? Double ?? 0
        return playing ? pos + max(0, t - at) / 1000 : pos
    }
    func setState(_ s: [String: Any], id: String? = nil) {
        var n = s
        n["seq"] = ((state["seq"] as? Int) ?? 0) + 1
        if let id { n["id"] = id }
        state = n
    }
    func broadcastState() { send(["t": "state", "state": state]) }
    func send(_ o: [String: Any]) {
        guard let sock = socket, let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return }
        // 按顺序送到（后发的不会先到）
        let due = max(lastDown + 0.0005, nowMS() / 1000 + downDelay + Double.random(in: 0...downJitter))
        lastDown = due
        DispatchQueue.main.asyncAfter(deadline: .now() + (due - nowMS() / 1000)) { MainActor.assumeIsolated { sock.deliver(s) } }
    }
    /// 别的成员做了一下（房间里另一个人按的）
    func remote(_ t: String, pos: Double? = nil) {
        let n = now
        let p = pos ?? expected(n)
        Sim.log("== 别人：\(t) \(f(p))")
        setState(["playing": t != "pause", "pos": p, "at": n, "by": ["id": "other", "name": "小明"], "cause": t])
        broadcastState()
    }
    func resume(_ cause: String) {
        waitTimer?.cancel()
        waiting = false
        setState(["playing": true, "pos": waitFrom, "at": now + lead, "cause": cause])
        Sim.log("server: \(cause)，\(Int(lead)) 毫秒后从 \(f(waitFrom)) 一起放")
        broadcastState()
    }
    func handle(_ text: String) {
        guard let d = text.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let t = o["t"] as? String else { return }
        let n = now
        sent.append(text)
        switch t {
        case "hello":
            if tooOld { return send(["t": "error", "code": "update_required", "message": "请先更新 Cuven，再加入这次一起看。"]) }
            send(["t": "welcome", "share": share, "link": link, "you": ["id": "me", "uid": "me-u"], "s": n,
                  "room": ["host": alone ? ["id": "me-u", "name": "我"] : ["id": "other-u", "name": "小明"], "started": started, "media": media, "joinUntil": n + 600_000],
                  "members": alone ? [["id": "me", "uid": "me-u", "name": "我"]] : [["id": "me", "uid": "me-u", "name": "我"], ["id": "other", "uid": "other-u", "name": "小明"]],
                  "invited": [], "chat": [], "state": state])
        case "ping":
            send(["t": "pong", "c": o["c"] ?? 0, "s": n, "sync": [:]])
        case "play", "pause", "seek":
            let pos = (o["pos"] as? NSNumber)?.doubleValue ?? 0
            var at = (o["at"] as? NSNumber)?.doubleValue ?? n
            if at < n - 5000 || at > n + 500 { at = n }
            received.append(t)
            commands.append("\(t)@\(String(format: "%.1f", pos))")
            Sim.log("server: 收到 \(t) pos=\(f(pos))（发的人说是 \(Int(n - at)) 毫秒前）")
            // 和真的服务器一样：「跳到」不改放 / 停（正在等人缓冲时算接着放）
            let playing = t == "play" ? true : t == "pause" ? false : (waiting ? true : (state["playing"] as? Bool ?? false))
            waitTimer?.cancel(); waiting = false; loading = false
            setState(["playing": playing, "pos": pos, "at": playing ? at : n, "by": ["id": "me", "name": "我"], "cause": t], id: o["id"] as? String)
            broadcastState()
        case "buffer":
            let on = o["on"] as? Bool ?? false
            received.append(on ? "buffer-on" : "buffer-off")
            Sim.log("server: 收到 buffer \(on ? "on" : "off")")
            if on {
                guard (state["playing"] as? Bool ?? false), waitBudget > 0, !waiting else { return }
                waitBudget -= 1
                let at = expected(n)
                let his = (o["pos"] as? NSNumber)?.doubleValue ?? at
                let pos = min(at, max(at - 5, his))
                waiting = true
                waitFrom = pos
                setState(["playing": false, "pos": pos, "at": n, "by": ["id": "me", "name": "我"], "cause": "wait"])
                broadcastState()
                let w = DispatchWorkItem { MainActor.assumeIsolated { if FakeServer.shared.waiting { FakeServer.shared.resume("timeout") } } }
                waitTimer = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: w)
            } else if waiting {
                resume("resume")
            }
        case "loaded":
            received.append("loaded")
            // 只有自己在等：好了就放（和真的服务器一样定在稍后）
            if loading, resumeOnLoaded {
                loading = false
                waitFrom = state["pos"] as? Double ?? 0
                resume("resume")
            }
        case "start":
            started = true
            loading = true
            setState(["playing": false, "pos": (o["pos"] as? NSNumber)?.doubleValue ?? 0, "at": n, "cause": "start"])
            broadcastState()
        case "media":
            if let p = (o["media"] as? [String: Any])?["path"] as? String, p.hasPrefix("ext:"),
               !(playing.flatMap { shares[$0] }?.contains(p) ?? false) { received.append("media-refused"); return }
            received.append("media")
            media = o["media"] as? [String: Any] ?? media
            loading = true
            setState(["playing": false, "pos": 0.0, "at": n, "by": ["id": "me", "name": "我"], "cause": "media"])
            send(["t": "media", "media": media, "state": state, "by": ["id": "me", "name": "我"]])
        case "bye", "end":
            received.append(t)
        default:
            break
        }
    }
}

@MainActor final class FakeSocket {
    enum Message { case string(String), data(Data) }
    enum CloseCode { case goingAway, abnormalClosure, normalClosure }
    struct Gone: Error {}
    var response: URLResponse?
    private var inbox: [String] = []
    private var waiter: ((Result<Message, Error>) -> Void)?
    private var closed = false
    private var lastUp = 0.0
    /// 连接悄悄断了（不报错、也收不到东西）：测心跳用
    var blackhole = false
    func resume() { FakeServer.shared.socket = self }
    func send(_ m: Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        guard !closed, !blackhole, case .string(let s) = m else { return }
        let srv = FakeServer.shared
        // 按顺序送到（同一条连接上后发的不会先到）
        let due = max(lastUp + 0.0005, nowMS() / 1000 + srv.upDelay + Double.random(in: 0...srv.upJitter))
        lastUp = due
        DispatchQueue.main.asyncAfter(deadline: .now() + (due - nowMS() / 1000)) { MainActor.assumeIsolated { srv.handle(s) } }
    }
    func receive(completionHandler: @escaping @Sendable (Result<Message, Error>) -> Void) {
        if closed { completionHandler(.failure(Gone())); return }
        if !inbox.isEmpty { completionHandler(.success(.string(inbox.removeFirst()))); return }
        waiter = completionHandler
    }
    func deliver(_ s: String) {
        guard !closed, !blackhole else { return }
        if let w = waiter { waiter = nil; w(.success(.string(s))) } else { inbox.append(s) }
    }
    func cancel(with: CloseCode, reason: Data?) {
        closed = true
        Sim.log("socket: 关了（\(with)）")
        if let w = waiter { waiter = nil; w(.failure(Gone())) }
    }
}

final class FakeSession: Sendable {
    struct NoNet: Error {}
    @MainActor static var sockets = 0
    @MainActor func webSocketTask(with r: URLRequest) -> FakeSocket { FakeSession.sockets += 1; FakeServer.shared.urls.append(r.url?.absoluteString ?? ""); return FakeSocket() }
    func data(for r: URLRequest) async throws -> (Data, URLResponse) {
        if let (st, o) = await MainActor.run(body: { FakeServer.shared.http(r) }) {
            return (try JSONSerialization.data(withJSONObject: o), HTTPURLResponse(url: r.url!, statusCode: st, httpVersion: nil, headerFields: nil)!)
        }
        guard let o = await MainActor.run(body: { FakeServer.shared.roomInfo }) else { throw NoNet() }
        let st = o["status"] as? Int ?? 200
        return (try JSONSerialization.data(withJSONObject: o), HTTPURLResponse(url: r.url!, statusCode: st, httpVersion: nil, headerFields: nil)!)
    }
}
