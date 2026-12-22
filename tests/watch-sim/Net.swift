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
        switch t {
        case "hello":
            send(["t": "welcome", "you": ["id": "me", "uid": "me-u"], "s": n,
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
        case "media":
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
    @MainActor func webSocketTask(with r: URLRequest) -> FakeSocket { FakeSession.sockets += 1; return FakeSocket() }
    func data(for r: URLRequest) async throws -> (Data, URLResponse) {
        guard let o = await MainActor.run(body: { FakeServer.shared.roomInfo }) else { throw NoNet() }
        let st = o["status"] as? Int ?? 200
        return (try JSONSerialization.data(withJSONObject: o), HTTPURLResponse(url: r.url!, statusCode: st, httpVersion: nil, headerFields: nil)!)
    }
}
