import AVFoundation
import Foundation
import Observation
import UIKit

// MARK: - 与好友一起看（用户要求 2026-12-18：长按「播放」，和好友在各自设备上看同一部片）
//
// 房间服务在 watch.cuven.us（仓库 watch/worker.js：每个房间一个 Durable Object，只转控制信号、校时和聊天；视频照旧各自从串流服务拉）。
// 用户定的规则：所有人都能控制播放；有人缓冲时大家一起停，最多等 10 秒（服务器计时）；带文字聊天。
//
// 怎么跟着房间放（这一个类管）：
//   · 房间的状态是服务器给的「在服务器时间 at 时停 / 放在 pos 秒」；现在该在的位置 = pos + (服务器现在 - at) / 1000。
//     服务器时间靠 ping / pong 校出来（取最近几次的中位数），各自手机的钟不准也不影响。
//   · 开播、换集：服务器让大家先把片子准备好、停在起点（state 的 cause 是 start / media），每个人的播放器准备好就报 loaded，
//     都好了（或者等够 10 秒）服务器说「放」，大家一起从同一个位置开始——谁也不会因为加载慢错过开头。
//   · 不拦播放器的每一个按钮：只盯 AVPlayer 本身（rate、timeControlStatus、时间跳变）。系统播放器的按钮、拖进度条、
//     半折面板、视差播放器、锁屏、画中画，按了都落到 AVPlayer 上，这里都看得到。
//   · 自己改播放器（跟着别人停、对齐位置）之前先「静一会儿」（quietUntil），那一下引起的变化不当成自己的操作，不回传（回声）。
//     换上片源以后、真的放起来 1.5 秒之前（播放器自己在跳到起点、缓冲）也不算。
//   · 本地的变化合并 0.35 秒再报（拖进度条时系统播放器会先停、再跳、再放），报合并后的结果：放 / 停 / 跳到哪。
//   · 每 0.5 秒对一次：该放没放、该停没停就照办；位置差超过 0.8 秒（停着时 0.3 秒）就跳过去（放着时往前多跳 0.1 秒抵消跳转的时间）。
//   · 自己缓冲超过 0.6 秒：告诉房间（大家停下等）；好了再说一声。房间等够 10 秒先放了的话，好了以后照上面那条自己跳过去追上。

@MainActor
@Observable
final class WatchParty {
    static let shared = WatchParty()
    nonisolated static let base = URL(string: "https://watch.cuven.us")!

    struct Media: Equatable {
        var path: String
        var title: String
        var poster: String?
        var subtitle: String?
        var kind = "movie"
        var seriesPath: String?
        var episode: Int?
    }

    /// 房间里的一个人 = 一台设备（同一个账户的 iPhone、iPad 各算一个）：id 是这台设备那一条，uid 是账户
    struct Member: Identifiable {
        let id: String
        var uid: String
        var name: String
        /// 设备（iPhone / iPad）：同一个账户进来几台时名字后面带上，分得清
        var device: String?
        var avatar: UIImage?
        var buffering = false
        var away = false
    }

    /// 邀请了、还没进来的人（按账户）
    struct Invitee: Identifiable, Equatable {
        let id: String
        var name: String
        var username: String?
    }

    struct Message: Identifiable, Equatable {
        let id: String
        let fromID: String
        let fromName: String
        let text: String
        let at: Date
    }

    struct PlayState: Equatable {
        var playing = false
        var pos: Double = 0
        /// 服务器毫秒时间
        var at: Double = 0
        var byID: String?
        var byName: String?
        var cause = "created"
        /// 等够 10 秒还没好的人（timeout 时才有）
        var late: [String] = []
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        var memberID: String?
        var chat = false
    }

    enum Phase: Equatable {
        /// 不在房间里
        case idle
        /// 正在建房 / 连接
        case joining
        /// 在房间里，还没进播放器（等候室）
        case lobby
        /// 播放器开着、跟着房间放
        case watching
    }

    struct RoomInfo {
        var code: String
        var media: Media
        var hostName: String
        var members: [String]
        var started: Bool
    }

    enum WatchError: LocalizedError, Equatable {
        case signedOut, network, ended, expired, full, notFound, server(String)
        var errorDescription: String? {
            switch self {
            case .signedOut: return "请先登录。"
            case .network: return "无法连接一起看服务。请检查网络连接后重试。"
            case .ended: return "这次一起看已经结束了。"
            case .expired: return "这个邀请已失效。请对方重新邀请你。"
            case .full: return "房间已满（最多 8 人）。"
            case .notFound: return "房间码不对，或者邀请已失效。"
            case .server(let m): return m
            }
        }
    }

    // MARK: 房间的状态（界面读）

    private(set) var phase: Phase = .idle
    private(set) var code: String?
    private(set) var media: Media?
    private(set) var hostID: String?
    private(set) var meID: String?
    /// 自己的账户（发起人按账户认：发起人的哪台设备都能结束）
    private(set) var meUID: String?
    private(set) var members: [Member] = []
    /// 邀请了、还没进来的人（等候室里「等待加入」）
    private(set) var invited: [Invitee] = []
    private(set) var messages: [Message] = []
    private(set) var state = PlayState()
    private(set) var started = false
    private(set) var connected = false
    private(set) var reconnecting = false
    private(set) var toasts: [Toast] = []
    /// 加入 / 建房出的错（等候室里显示）
    private(set) var lastError: String?
    private(set) var unread = 0
    /// 离开房间以后还要说的一句（「某某结束了一起看」）：播放器上方显示几秒
    private(set) var notice: String?
    var panelOpen = false {
        didSet {
            guard panelOpen != oldValue else { return }
            if panelOpen { unread = 0 }
            WatchOverlay.shared.update()
        }
    }

    var isHost: Bool { meUID != nil && meUID == hostID }
    var inRoom: Bool { phase != .idle }
    var inviteURL: URL? { code.map { Self.base.appendingPathComponent("w").appendingPathComponent($0) } }
    var displayCode: String { code.map { "\($0.prefix(3)) \($0.suffix(3))" } ?? "" }
    /// 房间正在等谁缓冲（大家停着等他）
    var waitingName: String? { !state.playing && state.cause == "wait" ? state.byName : nil }
    /// 画面上那一条：「等待 某某…」；等的是自己就说「正在缓冲，大家在等你…」
    var waitingText: String? {
        guard let name = waitingName else { return nil }
        return state.byID != nil && state.byID == meID ? "正在缓冲，大家在等你…" : "等待 \(name)…"
    }
    /// 开播 / 换集：大家在准备
    var preparing: Bool { !state.playing && (state.cause == "start" || state.cause == "media") }
    var overlayVisible: Bool { phase == .watching && playerVisible && !pipActive }

    @ObservationIgnored weak var model: AppModel?

    // MARK: 连接

    @ObservationIgnored private let session = URLSession(configuration: .default)
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var socketGen = 0
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var disconnectedSince: Date?
    @ObservationIgnored private var offsets: [Double] = []
    @ObservationIgnored private var offsetMS: Double = 0

    // MARK: 播放器

    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var attachedPath: String?
    @ObservationIgnored private var rateObs: NSKeyValueObservation?
    @ObservationIgnored private var controlObs: NSKeyValueObservation?
    @ObservationIgnored private var statusObs: NSKeyValueObservation?
    @ObservationIgnored private var jumpObs: NSObjectProtocol?
    @ObservationIgnored private var ticker: Timer?
    /// 换上片源以后真的放起来的那一刻（之前播放器自己在跳、在缓冲：不算人的操作）
    @ObservationIgnored private var settledAt: Date?
    @ObservationIgnored private var quietUntil = Date.distantPast
    @ObservationIgnored private var localTask: Task<Void, Never>?
    @ObservationIgnored private var bufferTask: Task<Void, Never>?
    @ObservationIgnored private var localBuffering = false
    /// 自己从详情页长按开的那一个（带着剧集的后面几集）：开播时用它，「下一集」照常有
    @ObservationIgnored private var ownRequest: PlayRequest?
    @ObservationIgnored private var playerVisible = false
    @ObservationIgnored private var pipActive = false
    @ObservationIgnored private var observersInstalled = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// 加载画面上那句「等大家准备好…」是不是这边写的（别的提示是播放器自己的，不动）
    @ObservationIgnored private var loadingNotice = false

    private init() {}

    // MARK: 建房 / 加入 / 离开

    /// 详情页按住「播放」、在 @ 输入框里发出邀请（用户要求 2026-12-18）：还没有这部片的房间就先悄悄建一个（不弹等候室），
    /// 再按用户名或电子邮件邀请；邀请成了打开等候室（看着谁进来、一起开始）。不成返回说给人听的一句（输入框里抖一下、显示它）
    func hostAndInvite(_ req: PlayRequest, poster: URL?, model: AppModel, to: String) async -> String? {
        if DemoData.enabled { return "演示模式下不能一起看。" }
        if !(inRoom && phase != .watching && media?.path == req.path && code != nil) {
            installObservers()
            leaveQuietly()
            self.model = model
            ownRequest = req
            phase = .joining
            lastError = nil
            media = Media(path: req.path, title: req.title, poster: poster?.absoluteString ?? req.artwork, subtitle: req.subtitle,
                          kind: req.seriesPath == nil ? "movie" : "episode", seriesPath: req.seriesPath, episode: req.episode)
            if let e = await createRoom() { return e }
        }
        if let e = await invite(to) { return e }
        WatchLobby.present()
        return nil
    }

    /// 建房（不弹等候室）：成了返回 nil
    private func createRoom() async -> String? {
        guard let m = media else { return WatchError.network.errorDescription }
        do {
            let data = try await call("POST", "v1/rooms", body: ["media": Self.json(m)])
            guard phase == .joining, code == nil, media?.path == m.path else { return "已取消。" }
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any], let c = o["code"] as? String else { throw WatchError.network }
            code = c
            connect()
            return nil
        } catch {
            if phase == .joining, code == nil { teardown() }
            return (error as? WatchError)?.errorDescription ?? WatchError.network.errorDescription
        }
    }

    /// @ 邀请一个人（用户名或电子邮件，前面的 @ 可带可不带）：账户服务认人、发邀请邮件，对方 App 开着就马上弹出。
    /// 成了返回 nil（这个人进「等待加入」），不成返回说给人听的一句（找不到这个人、不能邀请自己……）
    func invite(_ to: String) async -> String? {
        guard let code else { return "还没有房间。" }
        let q = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.replacingOccurrences(of: "@", with: "").isEmpty else { return "输入对方的用户名或电子邮件。" }
        let (status, data) = await callRaw("POST", "v1/rooms/\(code)/invite", body: ["to": q.hasPrefix("@") ? q : "@" + q])
        let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        switch status {
        case 200..<300:
            if let u = o?["user"] as? [String: Any], let inv = Self.invitee(from: u) { addInvited(inv) }
            return nil
        case 0: return WatchError.network.errorDescription
        case 401: return WatchError.signedOut.errorDescription
        default: return (o?["message"] as? String) ?? "邀请没有发出去，请稍后再试。"
        }
    }

    private func addInvited(_ inv: Invitee) {
        guard !members.contains(where: { $0.uid == inv.id }) else { return }
        if let i = invited.firstIndex(where: { $0.id == inv.id }) { invited[i] = inv } else { invited.append(inv) }
    }

    /// 详情页的 @ 输入框收起来了、一个人都没邀请成：刚建的房间不要了（悄悄结束）
    func abandonIfUnused() {
        guard inRoom, phase != .watching, ownRequest != nil, invited.isEmpty, members.count <= 1, !WatchLobby.isShowing else { return }
        sendJSON(["t": "end"])
        teardown()
    }

    /// 邀请弹窗上点了「加入」：直接进房间（等候室里等大家，或者跟上已经在放的）
    func joinFromInvite(code c: String, model: AppModel) {
        if DemoData.enabled { return }
        join(code: c, model: model)
        WatchLobby.present()
    }

    /// 邀请链接：先打开等候室，看看是什么房间，再点「加入」
    func openInvite(code c: String, model: AppModel) {
        if DemoData.enabled { return }
        self.model = model
        if code == c, inRoom {
            if phase != .watching { WatchLobby.present() }
            return
        }
        if !inRoom { lastError = nil }
        WatchLobby.present(invite: c)
    }

    /// 账户页「加入一起看」：输入好友发来的房间码
    func openCodeEntry(model: AppModel) {
        if DemoData.enabled { return }
        self.model = model
        if inRoom {
            if phase != .watching { WatchLobby.present() }
            return
        }
        lastError = nil
        WatchLobby.present(entry: true)
    }

    /// 加入前看看是什么房间（等候室里的确认页）
    func info(code: String) async -> Result<RoomInfo, WatchError> {
        do {
            let data = try await call("GET", "v1/rooms/\(code)")
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let room = o["room"] as? [String: Any], let m = Self.media(from: room["media"] as? [String: Any]) else { return .failure(.network) }
            let host = (room["host"] as? [String: Any])?["name"] as? String ?? "朋友"
            let names = (o["members"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            return .success(RoomInfo(code: code, media: m, hostName: host, members: names, started: room["started"] as? Bool ?? false))
        } catch let e as WatchError {
            return .failure(e)
        } catch {
            return .failure(.network)
        }
    }

    /// 等候室里点了「加入」
    func join(code c: String, model: AppModel) {
        installObservers()
        if code == c, inRoom { return }
        leaveQuietly()
        self.model = model
        code = c
        phase = .joining
        lastError = nil
        connect()
    }

    /// 自己离开（别人看到「离开了」）
    func leave() {
        guard inRoom else { return }
        sendJSON(["t": "bye"])
        teardown()
    }

    /// 发起人结束：所有人的这次一起看都结束（各自接着看）
    func endForAll() {
        guard inRoom, isHost else { return }
        sendJSON(["t": "end"])
        teardown()
    }

    /// 等候室里点了「开始播放」（from：从哪儿开始，秒）。房间已经开始了就直接进去跟上大家
    func start(from pos: Double) {
        guard phase == .lobby else { return }
        if started || state.playing {
            enterPlayer()
            return
        }
        sendJSON(["t": "start", "pos": max(0, pos)])
        Haptics.light()
    }

    /// 关掉等候室、打开播放器。播放器换上片源前会来问从哪儿开始（startPoint）
    private func enterPlayer() {
        guard let m = media, phase == .lobby else { return }
        phase = .watching
        var req = Self.request(for: m)
        if let own = ownRequest, own.path == m.path { req = own }
        WatchLobby.dismiss { [weak self] in
            guard let self, self.phase == .watching, let model = self.model else { return }
            PlayerCoordinator.shared.play(req, model: model)
        }
    }

    private func leaveQuietly() {
        if inRoom { sendJSON(["t": "bye"]) }
        teardown()
    }

    private func teardown() {
        // 正停着等大家准备、等人缓冲：自己接着放（不会因为房间没了一直停着）
        if phase == .watching, let p = player, !state.playing, preparing || state.cause == "wait" {
            p.play()
        }
        socketGen += 1
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        pingTask?.cancel()
        reconnectTask?.cancel()
        detachPlayer()
        phase = .idle
        code = nil
        media = nil
        hostID = nil
        meID = nil
        meUID = nil
        members = []
        invited = []
        messages = []
        state = PlayState()
        started = false
        connected = false
        reconnecting = false
        unread = 0
        panelOpen = false
        toasts = []
        offsets = []
        disconnectedSince = nil
        ownRequest = nil
        attachedPath = nil
        if loadingNotice {
            loadingNotice = false
            PlayerLoadingOverlay.shared.setNotice(nil)
        }
        WatchOverlay.shared.update()
    }

    /// 离开房间以后说一句（播放器上方，几秒后消失）
    func showNotice(_ text: String) {
        notice = text
        UIAccessibility.post(notification: .announcement, argument: text)
        WatchOverlay.shared.update()
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard let self, !Task.isCancelled else { return }
            self.notice = nil
            WatchOverlay.shared.update()
        }
    }

    // MARK: HTTP

    private func call(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        let token: String
        switch await TokenBroker.shared.token() {
        case .success(let t): token = t
        case .failure: throw WatchError.signedOut
        }
        var r = URLRequest(url: Self.base.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = 15
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await session.data(for: r) } catch { throw WatchError.network }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return data }
        throw Self.error(status: status, data: data)
    }

    /// 同上，不抛错：状态码和原样的回复（@ 邀请要用账户服务自己的那句「找不到这个人」）
    private func callRaw(_ method: String, _ path: String, body: [String: Any]? = nil) async -> (Int, Data?) {
        let token: String
        switch await TokenBroker.shared.token() {
        case .success(let t): token = t
        case .failure: return (401, nil)
        }
        var r = URLRequest(url: Self.base.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = 20
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, resp) = try await session.data(for: r)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            return (0, nil)
        }
    }

    private static func error(status: Int, data: Data?) -> WatchError {
        let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        switch (status, o?["error"] as? String) {
        case (401, _): return .signedOut
        case (404, _): return .notFound
        case (409, _): return .full
        case (410, "ended"): return .ended
        case (410, _): return .expired
        default:
            if let m = o?["message"] as? String, !m.isEmpty { return .server(m) }
            return .network
        }
    }

    // MARK: WebSocket

    private func connect() {
        guard let code else { return }
        socketGen += 1
        let gen = socketGen
        pingTask?.cancel()
        Task {
            let token: String
            switch await TokenBroker.shared.token() {
            case .success(let t): token = t
            case .failure:
                guard gen == self.socketGen else { return }
                self.fail(.signedOut)
                return
            }
            guard gen == self.socketGen else { return }
            // 带上这台设备的编号：同一个账户的几台设备各算一个人，不会互相挤掉
            var comps = URLComponents(url: Self.base.appendingPathComponent("v1/rooms/\(code)/ws"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [URLQueryItem(name: "d", value: Self.deviceID)]
            guard let url = comps?.url else { return }
            var r = URLRequest(url: url)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.timeoutInterval = 20
            let task = self.session.webSocketTask(with: r)
            self.socket = task
            task.resume()
            var hello: [String: Any] = ["t": "hello", "device": UIDevice.current.model]
            if let a = Self.avatarBase64() { hello["avatar"] = a }
            self.sendJSON(hello)
            self.receive(task, gen)
        }
    }

    private func receive(_ task: URLSessionWebSocketTask, _ gen: Int) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.socketGen else { return }
                switch result {
                case .success(let message):
                    if case .string(let s) = message { self.handle(s) }
                    self.receive(task, gen)
                case .failure:
                    self.socketFailed(task, gen)
                }
            }
        }
    }

    private func socketFailed(_ task: URLSessionWebSocketTask, _ gen: Int) {
        guard gen == socketGen, inRoom else { return }
        connected = false
        pingTask?.cancel()
        // 握手就被拒（房间不在了、满了、过期了）：不重试
        if let http = task.response as? HTTPURLResponse, (400..<500).contains(http.statusCode) {
            fail(Self.error(status: http.statusCode, data: nil))
            return
        }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard inRoom else { return }
        let since = disconnectedSince ?? Date()
        disconnectedSince = since
        let gone = Date().timeIntervalSince(since)
        // 断了 90 秒还连不上：算了（房间那边过 60 秒也当你走了）
        if gone > 90 {
            fail(.network)
            return
        }
        reconnecting = true
        WatchOverlay.shared.update()
        reconnectTask?.cancel()
        // 1、2、4、8、15 秒…再试
        let delay = min(15, pow(2, Double(min(4, Int(gone / 4)))))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.inRoom else { return }
            self.connect()
        }
    }

    private func fail(_ e: WatchError) {
        let wasWatching = phase == .watching
        teardown()
        if wasWatching {
            showNotice(e == .network ? "与一起看的连接断开了，你可以接着自己看。" : (e.errorDescription ?? "已离开一起看。"))
        } else {
            lastError = e.errorDescription
        }
    }

    private func sendJSON(_ o: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: o), let s = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(s)) { _ in }
    }

    private func startPing(_ gen: Int) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                guard let self, gen == self.socketGen else { return }
                self.sendJSON(["t": "ping", "c": Self.nowMS()])
                n += 1
                // 刚连上时连着校几次，之后 10 秒一次（也是心跳）
                try? await Task.sleep(for: .seconds(n < 4 ? 0.4 : 10))
            }
        }
    }

    // MARK: 收到的消息

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = o["t"] as? String else { return }
        switch t {
        case "welcome":
            let again = meID != nil
            connected = true
            reconnecting = false
            disconnectedSince = nil
            let you = o["you"] as? [String: Any]
            meID = you?["id"] as? String
            meUID = (you?["uid"] as? String) ?? meID
            if let room = o["room"] as? [String: Any] {
                hostID = (room["host"] as? [String: Any])?["id"] as? String
                started = room["started"] as? Bool ?? started
                if let m = Self.media(from: room["media"] as? [String: Any]) { media = m }
            }
            members = (o["members"] as? [[String: Any]] ?? []).map { Self.member(from: $0) }
            let present = Set(members.map(\.uid))
            invited = (o["invited"] as? [[String: Any]] ?? []).compactMap { Self.invitee(from: $0) }.filter { !present.contains($0.id) }
            messages = (o["chat"] as? [[String: Any]] ?? []).compactMap { Self.message(from: $0) }
            if let s = (o["s"] as? NSNumber)?.doubleValue { offsetMS = s - Self.nowMS() }
            state = Self.state(from: o["state"] as? [String: Any])
            startPing(socketGen)
            if phase == .joining { phase = .lobby }
            // 房间已经在放 / 在准备开播：直接进播放器跟上大家
            if phase == .lobby, started || state.playing || preparing { enterPlayer() }
            if phase == .watching {
                if again { toast("已重新连接") }
                applyNow(force: true)
                reportLoadedIfReady()
            }
            WatchOverlay.shared.update()
        case "state":
            let old = state
            state = Self.state(from: o["state"] as? [String: Any])
            if state.cause == "start" { started = true }
            announce(state, old: old)
            if phase == .lobby, state.playing || preparing { enterPlayer() }
            syncLoadingNotice()
            applyNow(force: true)
            reportLoadedIfReady()
        case "media":
            guard let m = Self.media(from: o["media"] as? [String: Any]) else { return }
            let by = o["by"] as? [String: Any]
            media = m
            started = true
            state = Self.state(from: o["state"] as? [String: Any])
            if (by?["id"] as? String) != meID, attachedPath != m.path {
                let who = (by?["name"] as? String) ?? "有人"
                let what = m.subtitle.map { "「" + $0 + "」" } ?? "《" + m.title + "》"
                toast(who + " 换到了" + what, member: by?["id"] as? String)
                if phase == .watching, let model { PlayerCoordinator.shared.follow(Self.request(for: m), model: model) }
            }
            if phase == .lobby { enterPlayer() }
            syncLoadingNotice()
            applyNow(force: true)
            reportLoadedIfReady()
        case "member":
            guard let ev = o["ev"] as? String, let d = o["member"] as? [String: Any], let id = d["id"] as? String else { return }
            let name = d["name"] as? String ?? "朋友"
            switch ev {
            case "join", "back":
                var m = Self.member(from: d)
                if let i = members.firstIndex(where: { $0.id == id }) {
                    if m.avatar == nil { m.avatar = members[i].avatar }
                    members[i] = m
                } else {
                    members.append(m)
                }
                invited.removeAll { $0.id == m.uid }
                if ev == "join" {
                    toast("\(name) 加入了", member: id)
                    Haptics.light()
                } else {
                    toast("\(name) 回来了", member: id)
                }
            case "leave":
                members.removeAll { $0.id == id }
                toast("\(name) 离开了", member: id)
            case "away":
                if let i = members.firstIndex(where: { $0.id == id }) { members[i].away = true }
                toast("\(name) 的网络断了，正在等他回来", member: id)
            case "buffer", "ready":
                if let i = members.firstIndex(where: { $0.id == id }) { members[i].buffering = ev == "buffer" }
            default:
                break
            }
            WatchOverlay.shared.update()
        case "invited":
            guard let d = o["member"] as? [String: Any], let inv = Self.invitee(from: d) else { return }
            addInvited(inv)
            let by = o["by"] as? [String: Any]
            if let byID = by?["id"] as? String, byID != meUID, let byName = by?["name"] as? String {
                toast("\(byName) 邀请了 \(inv.name)")
            }
        case "chat":
            guard let m = Self.message(from: o["msg"] as? [String: Any]) else { return }
            if !messages.contains(where: { $0.id == m.id }) { messages.append(m) }
            if messages.count > 200 { messages.removeFirst(messages.count - 200) }
            if m.fromID != meID {
                if !panelOpen {
                    unread += 1
                    toast("\(m.fromName)：\(m.text)", member: m.fromID, chat: true)
                }
                Haptics.selection()
                UIAccessibility.post(notification: .announcement, argument: "\(m.fromName)说：\(m.text)")
            }
        case "pong":
            guard let c = (o["c"] as? NSNumber)?.doubleValue, let s = (o["s"] as? NSNumber)?.doubleValue else { return }
            let rtt = Self.nowMS() - c
            guard rtt >= 0, rtt < 5000 else { return }
            offsets.append(s - (c + rtt / 2))
            if offsets.count > 7 { offsets.removeFirst(offsets.count - 7) }
            offsetMS = offsets.sorted()[offsets.count / 2]
        case "ended":
            let by = (o["by"] as? [String: Any])?["name"] as? String
            let wasWatching = phase == .watching
            teardown()
            let text = by.map { "\($0) 结束了一起看。" } ?? "这次一起看已经结束了。"
            if wasWatching { showNotice(text + "你可以接着自己看。") } else { lastError = text }
        case "error":
            if let m = o["message"] as? String { toast(m) }
        default:
            break
        }
    }

    /// 别人的操作说一声（画面上方的小条；旁白也念）
    private func announce(_ s: PlayState, old: PlayState) {
        let mine = s.byID != nil && s.byID == meID
        let who = s.byName ?? "有人"
        var text: String?
        switch s.cause {
        case "play": text = mine ? nil : "\(who) 继续播放"
        case "pause": text = mine ? nil : "\(who) 暂停了"
        case "seek": text = mine ? nil : "\(who) 跳到了 \(Self.clock(s.pos))"
        case "resume": text = old.cause == "wait" ? "继续播放" : nil
        case "timeout":
            let names = s.late.isEmpty ? (old.byName.map { [$0] } ?? []) : s.late
            let list = names.isEmpty ? "有人" : names.joined(separator: "、")
            text = old.cause == "wait" ? "\(list) 的网络比较慢，先继续了" : "\(list) 还没准备好，先开始了"
        default: text = nil      // wait：画面上有「等待 某某…」；start / media：加载画面上写着「等大家准备好…」
        }
        if let text { toast(text, member: s.byID) }
    }

    // MARK: 聊天

    func send(chat text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, connected else { return }
        sendJSON(["t": "chat", "text": String(t.prefix(300))])
    }

    // MARK: 提示条

    func toast(_ text: String, member: String? = nil, chat: Bool = false) {
        let t = Toast(text: text, memberID: member, chat: chat)
        toasts.append(t)
        if toasts.count > 3 { toasts.removeFirst(toasts.count - 3) }
        if !chat { UIAccessibility.post(notification: .announcement, argument: text) }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(chat ? 4.5 : 3))
            self?.toasts.removeAll { $0.id == t.id }
        }
    }

    func member(_ id: String?) -> Member? {
        guard let id else { return nil }
        return members.first { $0.id == id }
    }

    /// 界面上的名字：同一个账户进来了几台设备时带上设备（「Solomon · iPad」）
    func displayName(_ m: Member) -> String {
        guard let d = m.device, !d.isEmpty, members.filter({ $0.uid == m.uid }).count > 1 else { return m.name }
        return "\(m.name) · \(d)"
    }

    /// 这台设备在一起看里的编号（装上 App 时生成一次，存在本机）
    private static var deviceID: String {
        let key = "cuven_watch_device"
        if let v = UserDefaults.standard.string(forKey: key), !v.isEmpty { return v }
        let v = UUID().uuidString
        UserDefaults.standard.set(v, forKey: key)
        return v
    }

    // MARK: 播放器（PlayerCoordinator 调）

    /// 换上片源之前问：一起看里放这一集从哪儿开始、要不要先停着（等大家准备好）。nil = 不归一起看管，照常
    func startPoint(for req: PlayRequest) -> (pos: Double, hold: Bool)? {
        guard phase == .watching, let m = media else { return nil }
        if req.path == m.path { return (expected(), !state.playing) }
        // 自己换到同一部剧的另一集（「下一集」、播完接着放）：大家从这一集开头一起开始
        if let s = req.seriesPath, s == m.seriesPath { return (0, true) }
        return nil
    }

    /// 一起看连续剧时，播完这一集不关播放器（等房间换到下一集；从邀请链接进来的人自己没有「下一集」）
    var staysAtEnd: Bool { phase == .watching && media?.seriesPath != nil }

    /// PlayerCoordinator 换上了一个片源（开播、换集、换版本、自动恢复都会走这里）
    func attached(player p: AVPlayer, item: AVPlayerItem, request: PlayRequest) {
        guard phase == .watching else { return }
        if let m = media, request.path != m.path {
            if let s = request.seriesPath, s == m.seriesPath {
                // 自己换了一集：告诉大家一起换（大家准备好再一起放）
                let nm = Media(path: request.path, title: request.title, poster: m.poster, subtitle: request.subtitle,
                               kind: "episode", seriesPath: s, episode: request.episode)
                media = nm
                state = PlayState(playing: false, pos: 0, at: serverNow(), byID: meID, cause: "media")
                sendJSON(["t": "media", "media": Self.json(nm)])
            } else if request.title != m.title {
                // 在一起看的播放器里开始看别的片子（半折面板的「继续观看」）：离开这次一起看（别人接着看原来那部）
                leave()
                showNotice("你开始看别的影片，已离开一起看。")
                return
            }
            // 同一部片换了版本（片名一样、路径不同）：照旧跟着房间
        }
        detachPlayer()
        player = p
        // 换了版本也算在放房间里的这一部
        attachedPath = media.map { m in request.path == m.path || request.title == m.title ? m.path : request.path } ?? request.path
        settledAt = nil
        rateObs = p.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.localChanged() }
        }
        controlObs = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.controlChanged() }
        }
        statusObs = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.itemReady() }
        }
        jumpObs = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.localChanged() }
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.applyNow(force: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
        playerVisible = true
        // 加载画面是换片源时重新盖上的（提示清空了）：要的话重新写上
        loadingNotice = false
        syncLoadingNotice()
        // 换上片源后播放器会自己放：大家还在准备，先停着
        if preparing, p.rate != 0 { p.pause() }
        WatchOverlay.shared.update()
    }

    /// 画中画开着 / 关了：画中画时一起看的那一层不显示，同步照旧
    func pictureInPicture(_ on: Bool) {
        pipActive = on
        WatchOverlay.shared.update()
    }

    private func detachPlayer() {
        rateObs = nil
        controlObs = nil
        statusObs = nil
        if let o = jumpObs { NotificationCenter.default.removeObserver(o) }
        jumpObs = nil
        ticker?.invalidate()
        ticker = nil
        localTask?.cancel()
        bufferTask?.cancel()
        localBuffering = false
        player = nil
    }

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: .cuvenPlayerPresented, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.playerVisible = true
                WatchOverlay.shared.update()
            }
        }
        // 关掉播放器：离开这次一起看（别人接着看）
        nc.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.playerVisible = false
                if self.phase == .watching { self.leave() }
                WatchOverlay.shared.update()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.inRoom else { return }
                // 回到前台：连接断了马上重连；播放器跟上大家
                if !self.connected, self.code != nil {
                    self.reconnectTask?.cancel()
                    self.connect()
                }
                self.applyNow(force: true)
            }
        }
    }

    /// 加载画面上写「等大家准备好…」（开播、换集时大家在准备）；准备完了拿掉
    private func syncLoadingNotice() {
        let want = phase == .watching && preparing
        guard want != loadingNotice else { return }
        loadingNotice = want
        PlayerLoadingOverlay.shared.setNotice(want ? "等大家准备好…" : nil)
    }

    /// 片源准备好了：大家在准备就报 loaded；房间只是停着（中途加入时有人暂停了）就收起加载画面，停在大家的位置
    private func itemReady() {
        guard phase == .watching, let item = player?.currentItem, item.status == .readyToPlay else { return }
        if preparing {
            reportLoadedIfReady()
        } else if !state.playing, PlayerLoadingOverlay.shared.isShowing {
            PlayerLoadingOverlay.shared.finish()
        }
    }

    /// 这一集准备好了（开播 / 换集时大家在等）：告诉房间
    private func reportLoadedIfReady() {
        guard phase == .watching, connected, preparing, let p = player, let item = p.currentItem,
              item.status == .readyToPlay, let path = attachedPath, path == media?.path else { return }
        sendJSON(["t": "loaded", "path": path])
    }

    // MARK: 本地的变化 → 房间

    private var canSendLocal: Bool {
        guard phase == .watching, connected, let p = player, p.currentItem?.status == .readyToPlay,
              let s = settledAt, Date().timeIntervalSince(s) > 1.5, Date() >= quietUntil else { return false }
        // 后台（没开画中画）时播放器被系统停下的不算人的操作
        return UIApplication.shared.applicationState == .active || pipActive
    }

    private func localChanged() {
        guard phase == .watching, let p = player else { return }
        // 大家在准备开播 / 换集时播放器自己放起来了（换上片源后的自动播放）：先停着，等房间说放
        if preparing, p.rate != 0 {
            quiet(0.6)
            p.pause()
            return
        }
        guard canSendLocal else { return }
        localTask?.cancel()
        localTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, self.canSendLocal, let p = self.player else { return }
            let pos = p.currentTime().seconds
            guard pos.isFinite else { return }
            let playing = p.rate != 0
            // 播到片尾自己停下的不算「暂停」（接下来是换下一集或者关掉）
            if !playing, let d = p.currentItem?.duration.seconds, d.isFinite, d > 0, pos >= d - 1 { return }
            if playing != self.state.playing {
                // 放 / 停（大家在等别人缓冲时自己按了播放：不等了，大家接着放）
                self.report(playing ? "play" : "pause", pos: pos)
            } else if abs(pos - self.expected()) > 1.0 {
                self.report("seek", pos: pos)
            }
        }
    }

    private func report(_ t: String, pos: Double) {
        sendJSON(["t": t, "pos": pos])
        // 先按自己的操作改房间的状态（服务器回来的再盖上），每 0.5 秒的对齐不会把它改回去
        let playing = t == "play" ? true : t == "pause" ? false : state.playing
        state = PlayState(playing: playing, pos: pos, at: serverNow(), byID: meID, cause: t)
    }

    private func controlChanged() {
        guard phase == .watching, let p = player else { return }
        switch p.timeControlStatus {
        case .playing:
            if settledAt == nil { settledAt = Date() }
            bufferTask?.cancel()
            if localBuffering {
                localBuffering = false
                sendJSON(["t": "buffer", "on": false])
            }
        case .waitingToPlayAtSpecifiedRate:
            guard settledAt != nil, p.reasonForWaitingToPlay == .toMinimizeStalls else { return }
            bufferTask?.cancel()
            bufferTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard let self, !Task.isCancelled, let p = self.player, p.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                      self.state.playing, !self.localBuffering, self.connected else { return }
                let pos = p.currentTime().seconds
                self.localBuffering = true
                self.sendJSON(["t": "buffer", "on": true, "pos": pos.isFinite ? pos : self.expected()])
            }
        case .paused:
            bufferTask?.cancel()
            if localBuffering {
                localBuffering = false
                sendJSON(["t": "buffer", "on": false])
            }
        @unknown default:
            break
        }
    }

    // MARK: 房间 → 播放器

    /// 照房间的状态摆播放器：该放没放、该停没停；位置差太多就跳过去
    private func applyNow(force: Bool) {
        guard phase == .watching, connected, let p = player, let item = p.currentItem, item.status == .readyToPlay,
              attachedPath == media?.path else { return }
        if !force && Date() < quietUntil { return }
        if localBuffering { return }
        // 切到别的 App（没开画中画）：不在后台把片子放起来；回到前台再跟上
        if UIApplication.shared.applicationState == .background && !pipActive { return }
        let cur = p.currentTime().seconds
        guard cur.isFinite else { return }
        let target = expected()
        if state.playing {
            if abs(cur - target) > 0.8 {
                seek(p, to: target + 0.1)
            }
            if p.rate == 0 {
                quiet(1.0)
                p.play()
            }
        } else {
            if p.rate != 0 {
                quiet(1.0)
                p.pause()
            }
            if abs(cur - target) > 0.3 {
                seek(p, to: target)
            }
        }
    }

    private func seek(_ p: AVPlayer, to t: Double) {
        quiet(1.2)
        p.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.quiet(0.6) }
        }
    }

    private func quiet(_ s: Double) {
        let until = Date().addingTimeInterval(s)
        if until > quietUntil { quietUntil = until }
    }

    // MARK: 时间

    private static func nowMS() -> Double { Date().timeIntervalSince1970 * 1000 }
    private func serverNow() -> Double { Self.nowMS() + offsetMS }

    /// 房间里现在该放到哪儿（秒）
    func expected() -> Double {
        state.playing ? max(0, state.pos + (serverNow() - state.at) / 1000) : state.pos
    }

    static func clock(_ t: Double) -> String {
        let s = Int(max(0, t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: 解析

    private static func json(_ m: Media) -> [String: Any] {
        var d: [String: Any] = ["path": m.path, "title": m.title, "kind": m.kind]
        if let x = m.poster { d["poster"] = x }
        if let x = m.subtitle { d["subtitle"] = x }
        if let x = m.seriesPath { d["seriesPath"] = x }
        if let x = m.episode { d["episode"] = x }
        return d
    }

    private static func media(from d: [String: Any]?) -> Media? {
        guard let d, let path = d["path"] as? String, let title = d["title"] as? String else { return nil }
        return Media(path: path, title: title, poster: d["poster"] as? String, subtitle: d["subtitle"] as? String,
                     kind: d["kind"] as? String ?? "movie", seriesPath: d["seriesPath"] as? String,
                     episode: (d["episode"] as? NSNumber)?.intValue)
    }

    private static func member(from d: [String: Any]) -> Member {
        let id = d["id"] as? String ?? UUID().uuidString
        var m = Member(id: id, uid: d["uid"] as? String ?? id, name: d["name"] as? String ?? "朋友", device: d["device"] as? String)
        if let a = d["avatar"] as? String, let data = Data(base64Encoded: a) { m.avatar = UIImage(data: data) }
        m.buffering = d["buffering"] as? Bool ?? false
        m.away = d["away"] as? Bool ?? false
        return m
    }

    private static func invitee(from d: [String: Any]) -> Invitee? {
        guard let id = (d["uid"] as? String) ?? (d["id"] as? String) else { return nil }
        return Invitee(id: id, name: d["name"] as? String ?? "朋友", username: d["username"] as? String)
    }

    private static func message(from d: [String: Any]?) -> Message? {
        guard let d, let id = d["id"] as? String, let text = d["text"] as? String,
              let from = d["from"] as? [String: Any], let fid = from["id"] as? String else { return nil }
        let at = (d["at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date()
        return Message(id: id, fromID: fid, fromName: from["name"] as? String ?? "朋友", text: text, at: at)
    }

    private static func state(from d: [String: Any]?) -> PlayState {
        guard let d else { return PlayState() }
        let by = d["by"] as? [String: Any]
        return PlayState(playing: d["playing"] as? Bool ?? false,
                         pos: (d["pos"] as? NSNumber)?.doubleValue ?? 0,
                         at: (d["at"] as? NSNumber)?.doubleValue ?? nowMS(),
                         byID: by?["id"] as? String, byName: by?["name"] as? String,
                         cause: d["cause"] as? String ?? "",
                         late: d["late"] as? [String] ?? [])
    }

    static func request(for m: Media) -> PlayRequest {
        PlayRequest(path: m.path, name: (m.path as NSString).lastPathComponent, title: m.title, subtitle: m.subtitle,
                    artwork: m.poster, seriesPath: m.seriesPath, episode: m.episode)
    }

    /// 自己的小头像（96 点见方的 JPEG，给房间里的人看）
    private static func avatarBase64() -> String? {
        guard let img = AvatarCache.shared.image else { return nil }
        let side: CGFloat = 96
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let s = img.size
            let k = max(side / max(s.width, 1), side / max(s.height, 1))
            let w = s.width * k, h = s.height * k
            img.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
        for q in [0.72, 0.5, 0.3] as [CGFloat] {
            if let d = small.jpegData(compressionQuality: q), d.count <= 11_000 { return d.base64EncodedString() }
        }
        return nil
    }
}
