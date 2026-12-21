import AVFoundation
import Foundation
import Observation
import UIKit

// MARK: - 与好友一起看（用户要求 2026-12-18：长按「播放」，和好友在各自设备上看同一部片）
//
// 房间服务在 watch.cuven.us（仓库 watch/worker.js：每个房间一个 Durable Object，只转控制信号、校时和聊天；视频照旧各自从串流服务拉）。
// 用户定的规则：所有人都能控制播放；有人缓冲时大家一起停，最多等 10 秒（服务器计时）；带文字聊天。
//
// 怎么跟着房间放（这一个类管；用户要求 2026-12-18「控制要一按就生效、双方毫秒级同步」）：
//   · 房间的状态是一条时间线：「从服务器时间 at 起，从 pos 秒开始放 / 停在 pos」；现在该在的位置 = pos + (服务器现在 - at) / 1000。
//     at 可以在将来（定好了大家一起开始的时刻）。每个状态带编号 seq，过时的不用。
//   · 校时：ping / pong 量来回时间，取最近十几次里来回最快的那一次（误差最小，最多是它的一半）；本机用单调时钟（改系统时间、
//     锁屏睡眠都不影响）。两台设备的误差一般在十几毫秒以内。
//   · 人按的操作（不拦播放器的按钮，只盯 AVPlayer 本身：速度通知、时间跳变）：这边让播放器做的事都记着（wantPlaying、
//     自己发起的跳转），和它一致的是回声；不一致的才是人按的——系统播放器、半折面板、3D、锁屏、画中画都一样。
//     人按了马上停止「纠正」播放器（以前的毛病：收齐操作的那 0.35 秒里每 0.5 秒的对齐把播放器拉回去，接着又静一秒，
//     人按的就丢了，要连点好几下），收 50 毫秒（拖进度条 280 毫秒）合成一下发出去，带上「在服务器时间几点、放到哪儿」
//     和这一下的编号；房间的状态先按自己的改，服务器的回声认得出，在它之前到的旧状态不再把画面拉回去。
//   · 跟上别人「放」：不是收到就放（那样会晚一个网络单程）。挑一个稍后的服务器时刻（来得及跳到那一格），先停下精确跳过去，
//     到点（提前这台设备起步要的那一点点，量出来的）开播——起步就和按的人对齐。开播、换集、缓冲好了，服务器直接定一个
//     将来的时刻，大家停在同一格、到点同时放。
//   · 放着时每 0.25 秒量一次差多少：差 0.25 秒以上重新对齐、到点再放；差一点点就把速度调快 / 调慢最多 5%（音高不变）
//     慢慢追平，画面不跳。跳一下要多久、起步要多久都是这台设备自己量着学的。
//   · 跟上别人「停」：马上停下，再精确跳到按的人停的那一格（大家停在同一帧）。
//   · 自己缓冲超过 0.6 秒：告诉房间（大家停下等）；数据到了先停在房间停的那一格再说「好了」，大家到点一起接着放。
//     房间等够 10 秒先放了的话，好了以后照上面自己对齐追上。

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
        /// 和房间的时间线差多少（毫秒，别人那边量的，ping 时带过来）；没在放时 nil
        var sync: Int?
    }

    /// 邀请了、还没进来的人（按账户）
    struct Invitee: Identifiable, Equatable {
        let id: String
        var name: String
        var username: String?
        /// 什么时候邀请的：十分钟内显示「等待加入」（转圈），久了就是「已邀请」
        var at: Date? = nil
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
        /// 同上，这些人的编号（认得出是不是自己；老的房间服务不带）
        var lateIDs: [String] = []
        /// 服务器给的编号（一次加一）：比手上的旧就不用
        var seq = 0
        /// 引起这个状态的那一下操作的编号（自己发的认得出回声）
        var id: String?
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
        case signedOut, sessionExpired, network, ended, expired, full, notFound, server(String)
        var errorDescription: String? {
            switch self {
            case .signedOut: return L("请先登录。")
            case .sessionExpired: return L("登录已过期。请重新登录。")
            case .network: return L("无法连接一起看。请检查网络连接后重试。")
            case .ended: return L("这次一起看已结束。")
            case .expired: return L("这个邀请已失效。请让对方重新邀请你。")
            case .full: return L("房间已满（最多 8 人）。")
            case .notFound: return L("这个邀请已失效。请让对方重新邀请你。")
            case .server: return L("暂时无法使用一起看。请稍后再试。")
            }
        }
        /// @ 输入框里那一小行（130 点宽、最多两行）用的：英文的整句放不下，连不上、服务出错这两句换成短的（中文不变）
        var inlineDescription: String? {
            switch self {
            case .network: return L("无法连接一起看。请检查网络连接后重试。", "inline")
            case .server: return L("暂时无法使用一起看。请稍后再试。", "inline")
            default: return errorDescription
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
    /// 邀请到什么时候还能进来（服务器 publicRoom 的 joinUntil）：等候室的通行证上倒数
    private(set) var joinUntil: Date?
    private(set) var connected = false
    private(set) var reconnecting = false
    private(set) var toasts: [Toast] = []
    /// 加入 / 建房出的错（等候室里显示）
    private(set) var lastError: String?
    private(set) var unread = 0
    /// 离开房间以后还要说的一句（「某某结束了一起看」）：播放器上方显示几秒
    private(set) var notice: String?
    /// 自己和房间的时间线差多少（毫秒，面板上显示）；没在放时 nil
    private(set) var mySync: Int?
    var panelOpen = false {
        didSet {
            guard panelOpen != oldValue else { return }
            if panelOpen {
                unread = 0
                // 旁白：面板在另一层窗口里，打开时让焦点过去（以前焦点留在按钮上，什么也不说）
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    UIAccessibility.post(notification: .screenChanged, argument: nil)
                }
            }
            WatchOverlay.shared.update()
        }
    }

    var isHost: Bool { meUID != nil && meUID == hostID }
    var inRoom: Bool { phase != .idle }
    var inviteURL: URL? { code.map { Self.base.appendingPathComponent("w").appendingPathComponent($0) } }
    /// 房间正在等谁缓冲（大家停着等他）
    var waitingName: String? { !state.playing && state.cause == "wait" ? state.byName : nil }
    /// 画面上那一条：「等待 某某…」；等的是自己就说「正在缓冲，大家在等你…」
    var waitingText: String? {
        guard let name = waitingName else { return nil }
        return state.byID != nil && state.byID == meID ? L("正在缓冲，大家在等你…") : L("等待 \(name)…")
    }
    /// 开播 / 换集：大家在准备
    var preparing: Bool { !state.playing && (state.cause == "start" || state.cause == "media") }
    var overlayVisible: Bool { phase == .watching && playerVisible && !pipActive }
    /// 离开以后那一句（「某某结束了一起看」）：播放器还开着、不在画中画时才显示（以前播放器关了还留在竖屏的 App 上面）
    var noticeVisible: Bool { notice != nil && playerVisible && !pipActive }

    /// 加入页正显示着（被邀请的人点了「加入」）：连上时房间已经在放、或者正在准备开播（大家在载入）时先不进播放器，
    /// 留在加入页把波纹放完，点「跟上大家」再进。离开房间时清掉。
    /// 用户反馈 2026-12-20「build 892 没有看到效果」：以前加入已经开始的房间是马上进播放器，加入页一闪就收下去，波纹没机会放；
    /// 又一次反馈（「点了加入 直接进播放器加载页面 没有看到 sheet」）：正赶上发起人点了「开始」、大家在载入，那时也是马上进。
    /// 服务器只等点「开始」那一刻在房间里的人（loadWait 的名单），连上时已经在准备的，自己不在名单里，多停一会儿不会让别人等；
    /// 自己进来以后才点的「开始」（名单里有自己）照旧马上进（见 "state"）
    @ObservationIgnored var holdJoin = false
    /// 等候室已经开着时在邀请弹窗上点了「加入」（比如开着账户页「一起看邀请」等邀请）：开着的那张 sheet 换成加入页。
    /// WatchLobbyView 接过去就清掉
    var lobbyJoin: WatchJoinTicket?
    /// 一起看的 sheet 已经开着（收到的邀请、出错页）、自己不在房间里时点开了邀请链接：开着的那张换成这个邀请（以前链接被忽略）
    var lobbyInvite: String?
    /// 没登录时点开的邀请链接：登录以后再打开（以前停在「请先登录。」，登录后就没了）
    @ObservationIgnored private var pendingInvite: String?
    /// 换片源时正在缓冲（房间在等自己）：新片源好了再告诉房间「好了」（以前这一句丢了：大家白等 10 秒，之后再卡也不等了）
    @ObservationIgnored private var pendingBufferOff = false

    @ObservationIgnored weak var model: AppModel?

    // MARK: 连接

    @ObservationIgnored private let session = URLSession(configuration: .default)
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var socketGen = 0
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var disconnectedSince: Date?
    /// 校时：最近几次的（来回时间，服务器时间 - 本机时间），毫秒
    @ObservationIgnored private var samples: [(rtt: Double, offset: Double)] = []
    @ObservationIgnored private var offsetMS: Double = 0
    /// 最近的来回时间（毫秒，ping 时告诉房间：一起开始时按最慢的留时间）
    @ObservationIgnored private var rttMS: Double?
    /// 服务器是新的（状态带编号）：才认自己操作的回声
    @ObservationIgnored private var serverSeq = false
    /// 发出去、还没收到回声的那一下（在它之前到的旧状态不用）
    @ObservationIgnored private var pendingID: String?
    @ObservationIgnored private var pendingSince: Double = 0

    // MARK: 播放器

    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var attachedPath: String?
    @ObservationIgnored private var controlObs: NSKeyValueObservation?
    @ObservationIgnored private var statusObs: NSKeyValueObservation?
    @ObservationIgnored private var jumpObs: NSObjectProtocol?
    @ObservationIgnored private var rateNote: NSObjectProtocol?
    @ObservationIgnored private var ticker: Timer?
    /// 这边让播放器放着（true）还是停着：速度通知和它一致的是自己的回声，不一致的才是人按的
    @ObservationIgnored private var wantPlaying = false
    /// 换上片源以后第一次对上房间的时刻（毫秒；之前播放器自己在跳到起点、缓冲：不算人的操作）
    @ObservationIgnored private var armedAt: Double?
    /// 人正在按（收齐了才发）：到这个时刻（毫秒）之前不去纠正播放器
    @ObservationIgnored private var holdUntil: Double = 0
    /// 系统把播放器停了（切到后台、来电）：回到前台或者人按了之前不去放
    @ObservationIgnored private var systemHeld = false
    /// 自己发起的精确跳转：还有几个没跳完、目标、跳完以后一小会儿（时间跳变的通知认得出是自己的）
    @ObservationIgnored private var seeksInFlight = 0
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var seekGraceUntil: Double = 0
    /// 正在「对齐、到点开播」（planGen 每次加一，旧的作废）
    @ObservationIgnored private var planning = false
    @ObservationIgnored private var planGen = 0
    @ObservationIgnored private var startTimer: DispatchSourceTimer?
    /// 这台设备精确跳一下要多久、从「放」到真的放起来要多久（秒，量着学）
    @ObservationIgnored private var seekEst = 0.15
    @ObservationIgnored private var startLat = 0.04
    /// 到点开播的时刻（毫秒）：之后第一次量到的差用来修正 startLat
    @ObservationIgnored private var firedAt: Double?
    @ObservationIgnored private var lastResync: Double = 0
    /// 第一次加入：15 秒还没进去就说一声（加入页上可以重试），不让人一直看着转圈
    @ObservationIgnored private var joinWatchdog: Task<Void, Never>?
    /// 聊天的触感：面板关着时才震，3 秒内最多一次
    @ObservationIgnored private var lastChatHaptic: Double = 0
    /// 正在微调速度追平
    @ObservationIgnored private var nudging = false
    /// 动态对齐：平滑后的差（秒）。重新对齐、跳过、停下、卡住以后重新量
    @ObservationIgnored private var smoothDrift: Double?
    /// 上一次改速度的时刻（一秒最多改一次）
    @ObservationIgnored private var lastRateChange: Double = 0
    /// 最近一次量到的差（平滑后的，秒）和量的时刻：调速度追的这点差不当成人拖了进度条
    @ObservationIgnored private var lastDrift: (value: Double, at: Double)?
    /// 停着时跳到过的那一格（同一个位置不反复跳）
    @ObservationIgnored private var parked: (pos: Double, at: Double)?
    /// 最近量到的和房间的差（毫秒）
    @ObservationIgnored private var driftMS: Double?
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
        if DemoData.enabled { return L("演示模式下无法使用一起看。") }
        // 遥测：发起一起看
        Telemetry.shared.event("watchparty", "host")
        if !(inRoom && phase != .watching && media?.path == req.path && code != nil) {
            installObservers()
            leaveQuietly()
            self.model = model
            ownRequest = req
            phase = .joining
            lastError = nil
            media = Media(path: req.path, title: wireTitle(req), poster: poster?.absoluteString ?? req.artwork, subtitle: req.subtitle,
                          kind: req.seriesPath == nil ? "movie" : "episode", seriesPath: req.seriesPath, episode: req.episode)
            if let e = await createRoom() { return e }
        }
        if let e = await invite(to) { return e }
        WatchLobby.present()
        return nil
    }

    /// 建房（不弹等候室）：成了返回 nil
    private func createRoom() async -> String? {
        guard let m = media else { return WatchError.network.inlineDescription }
        do {
            let data = try await call("POST", "v1/rooms", body: ["media": Self.json(m)])
            guard phase == .joining, code == nil, media?.path == m.path else { return L("已取消。") }
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any], let c = o["code"] as? String else { throw WatchError.network }
            code = c
            connect()
            return nil
        } catch {
            if phase == .joining, code == nil { teardown() }
            return ((error as? WatchError) ?? .network).inlineDescription
        }
    }

    /// @ 邀请一个人（用户名或电子邮件，前面的 @ 可带可不带）：账户服务认人、发邀请邮件，对方 App 开着就马上弹出。
    /// 成了返回 nil（这个人进「等待加入」），不成返回说给人听的一句（找不到这个人、不能邀请自己……）
    func invite(_ to: String) async -> String? {
        guard let code else { return L("还没有房间。") }
        let q = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.replacingOccurrences(of: "@", with: "").isEmpty else { return L("请输入对方的用户名或电子邮件。") }
        let (status, data) = await callRaw("POST", "v1/rooms/\(code)/invite", body: ["to": q.hasPrefix("@") ? q : "@" + q])
        let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        switch status {
        case 200..<300:
            if let u = o?["user"] as? [String: Any], let inv = Self.invitee(from: u) {
                addInvited(inv)
                if phase == .watching { toast(L("已邀请 \(inv.name)")) }
            }
            return nil
        case 0: return WatchError.network.inlineDescription
        case 401: return WatchError.signedOut.errorDescription
        // 服务端出错（5xx）时的原话可能带内部说法：不给用户看（2026-12-19 发行前文案整理）；4xx 的原话照说（找不到这个人、不能邀请自己、房间已满…）。
        // 原话是中文的：界面是英文时，英文表里有的那几句换成英文（L10n.t），没有的照原话
        case 500...: return L("无法发送邀请。请稍后再试。")
        default: return L10n.t(o?["message"] as? String) ?? L("无法发送邀请。请稍后再试。")
        }
    }

    private func addInvited(_ inv: Invitee) {
        guard !members.contains(where: { $0.uid == inv.id }) else { return }
        var inv = inv
        if let i = invited.firstIndex(where: { $0.id == inv.id }) {
            // 邀请接口回的这个人不带时刻：留着房间推来的（以前被换成没有时刻的，「等待加入」一直转）
            if inv.at == nil { inv.at = invited[i].at }
            invited[i] = inv
        } else {
            if inv.at == nil { inv.at = Date() }
            invited.append(inv)
        }
    }

    /// 详情页的 @ 输入框收起来了、一个人都没邀请成：刚建的房间不要了（悄悄结束）
    func abandonIfUnused() {
        guard inRoom, phase != .watching, ownRequest != nil, invited.isEmpty, members.count <= 1, !WatchLobby.isShowing else { return }
        sendJSON(["t": "end"])
        teardown()
    }

    /// 邀请弹窗上点了「加入」：直接进房间（等候室里等大家，或者跟上已经在放的）
    func joinFromInvite(code c: String, model: AppModel, ticket: WatchJoinTicket? = nil) {
        if DemoData.enabled { return }
        let fresh = !WatchLobby.isUp
        join(code: c, model: model)
        // 带上这个邀请：等候室先显示加入页（正在加入 → 加入成功放波纹）。join 里先离开旧房间会清掉 holdJoin，所以在它后面设
        let showsJoin = phase == .joining && ticket != nil
        if fresh {
            holdJoin = showsJoin
            WatchLobby.present(joining: showsJoin ? ticket : nil)
        } else if showsJoin {
            // 等候室已经开着（账户页「一起看邀请」、自己别的房间）：交给开着的那张换成加入页，它自己按住
            lobbyJoin = ticket
        }
    }

    /// 收到的邀请要升起加入页（WatchLobby.offer）：记下 model（点「加入」时要用），不在房间里时清掉上次的错误
    func prepareOffer(model: AppModel) {
        self.model = model
        if !inRoom { lastError = nil }
    }

    /// 邀请链接：先打开等候室，看看是什么房间，再点「加入」
    func openInvite(code c: String, model: AppModel) {
        if DemoData.enabled { return }
        self.model = model
        // 还没登录：登录以后再打开（CuvenApp 登录时调 loggedIn）
        if TokenBroker.stored() == nil {
            pendingInvite = c
            return
        }
        if code == c, inRoom {
            if phase != .watching { WatchLobby.present() }
            return
        }
        if !inRoom { lastError = nil }
        // 一起看的 sheet 已经开着、自己不在房间里：交给开着的那张换成这个邀请
        if WatchLobby.isUp, !inRoom {
            lobbyInvite = c
            return
        }
        WatchLobby.present(invite: c)
    }

    /// 登录了：没登录时点开的那个邀请链接现在打开
    func loggedIn(model: AppModel) {
        guard let c = pendingInvite else { return }
        pendingInvite = nil
        openInvite(code: c, model: model)
    }

    /// 账户页「一起看邀请」：收到的邀请（往上推掉的、App 关着时收到的）
    func openInvites(model: AppModel) {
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
            let host = Self.personName((room["host"] as? [String: Any])?["name"]) ?? L("朋友")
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
        // 遥测：加入一起看
        Telemetry.shared.event("watchparty", "join")
        installObservers()
        if code == c, inRoom { return }
        leaveQuietly()
        self.model = model
        code = c
        phase = .joining
        lastError = nil
        connect()
    }

    /// 自己离开（别人看到「离开了」）。发起人、房间里只剩自己：直接结束（以前房间留着，还没来的人进来是个空房间）
    func leave() {
        guard inRoom else { return }
        sendJSON(["t": aloneHost ? "end" : "bye"])
        // 被邀请来的：这条邀请放回「一起看邀请」，想回去还能回去（房间还在的话）
        if !isHost, let c = code { WatchInboxStore.shared.restore(code: c) }
        teardown()
    }

    /// 自己是发起人、房间里没有别人（掉线等着回来的也算别人）
    var aloneHost: Bool { isHost && members.allSatisfy { $0.id == meID } }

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
        var req = request(for: m)
        if let own = ownRequest, own.path == m.path { req = own }
        // 连续剧、这边没有后面几集（被邀请来的）：排上后面几集——谁的播放器放完都能接下一集
        // （以前只有发起人那台有，他不在就都停在片尾）。和收 sheet 同时做，不多等
        let base = req
        let queued: Task<PlayRequest, Never>? = req.queue.isEmpty && m.seriesPath != nil ? Task { await Self.withQueue(base) } : nil
        WatchLobby.dismiss { [weak self] in
            Task { @MainActor [weak self] in
                let r = await queued?.value ?? base
                guard let self, self.phase == .watching, let model = self.model else { return }
                PlayerCoordinator.shared.play(r, model: model)
            }
        }
    }

    /// 这一集后面的几集（和「继续观看」一样的排法）；拿不到就照旧只放这一集
    private static func withQueue(_ req: PlayRequest) async -> PlayRequest {
        guard let sp = req.seriesPath, let files = try? await APIClient.shared.episodes(seriesPath: sp) else { return req }
        let sorted = files.sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }
        guard let i = sorted.firstIndex(where: { $0.path == req.path }) else { return req }
        var r = req
        r.queue = sorted[(i + 1)...].map { f in
            PlayRequest(path: f.path, name: f.name, title: req.title, subtitle: f.ep.map { "第 \($0) 集" }, artwork: req.artwork,
                        seriesPath: sp, episode: f.ep)
        }
        return r
    }

    private func leaveQuietly() {
        if inRoom { sendJSON(["t": aloneHost ? "end" : "bye"]) }
        teardown()
    }

    private func teardown() {
        // 正停着等大家准备、等人缓冲：自己接着放（不会因为房间没了一直停着）
        if phase == .watching, let p = player, !state.playing, preparing || state.cause == "wait" {
            p.play()
        }
        socketGen += 1
        joinWatchdog?.cancel()
        joinWatchdog = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        pingTask?.cancel()
        reconnectTask?.cancel()
        detachPlayer()
        pendingBufferOff = false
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
        joinUntil = nil
        connected = false
        reconnecting = false
        unread = 0
        panelOpen = false
        toasts = []
        samples = []
        offsetMS = 0
        rttMS = nil
        serverSeq = false
        pendingID = nil
        mySync = nil
        driftMS = nil
        disconnectedSince = nil
        ownRequest = nil
        attachedPath = nil
        holdJoin = false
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
        if meID == nil, joinWatchdog == nil {
            joinWatchdog = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, self.inRoom, self.meID == nil, self.code == code else { return }
                self.joinWatchdog = nil
                self.fail(.network)
            }
        }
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
        // 握手就被拒（房间不在了、满了、过期了）：不重试。已经在房间里的（重连时被拒）：是这次一起看结束了 / 登录过期了，不是邀请失效
        if let http = task.response as? HTTPURLResponse, (400..<500).contains(http.statusCode) {
            var e = Self.error(status: http.statusCode, data: nil)
            if meID != nil {
                if http.statusCode == 404 || http.statusCode == 410 { e = .ended } else if http.statusCode == 401 { e = .sessionExpired }
            } else if http.statusCode == 404 || http.statusCode == 410, let c = code {
                // 第一次进就说没有这个房间、已经结束、已经过期：这条邀请没用了，从「一起看邀请」里拿掉（以前一直留着，点一次失败一次）
                WatchInboxStore.shared.drop(code: c)
            }
            fail(e)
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
        // 房间那边 60 秒内回来不算离开：这段时间 1 秒、然后每 3 秒试一次（以前 1、2、4、8、15 秒，断 20 秒可能还要再等 15 秒）；之后 8 秒。
        // 网络一回来（NetworkAuto）马上连，不等
        let delay: Double = gone < 1 ? 1 : (gone < 60 ? 3 : 8)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.inRoom else { return }
            self.connect()
        }
    }

    /// 网络回来了（NetworkAuto）：断着的话马上重连，不等下一次重试
    func networkBack() {
        guard inRoom, !connected, code != nil else { return }
        reconnectTask?.cancel()
        connect()
    }

    private func fail(_ e: WatchError) {
        let wasWatching = phase == .watching
        teardown()
        if wasWatching {
            showNotice(e == .network ? L("已断开与一起看的连接。你可以继续观看。") : e == .ended ? L("这次一起看已结束。你可以继续观看。") : (e.errorDescription ?? L("已离开一起看。")))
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
                // 带上自己的来回时间、和房间的差（没在放时 null）
                var o: [String: Any] = ["t": "ping", "c": Self.nowMS()]
                if let r = self.rttMS { o["r"] = Int(r.rounded()) }
                o["d"] = self.driftMS.map { Int($0.rounded()) } ?? NSNull()
                self.sendJSON(o)
                n += 1
                // 刚连上时连着校 6 次（0.25 秒一次），之后 10 秒一次（也是心跳）
                try? await Task.sleep(for: .seconds(n < 6 ? 0.25 : 10))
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
                if let j = (room["joinUntil"] as? NSNumber)?.doubleValue { joinUntil = Date(timeIntervalSince1970: j / 1000) }
                if let m = Self.media(from: room["media"] as? [String: Any]) { media = m }
            }
            members = (o["members"] as? [[String: Any]] ?? []).map { Self.member(from: $0) }
            let present = Set(members.map(\.uid))
            invited = (o["invited"] as? [[String: Any]] ?? []).compactMap { Self.invitee(from: $0) }.filter { !present.contains($0.id) }
            messages = (o["chat"] as? [[String: Any]] ?? []).compactMap { Self.message(from: $0) }
            // 先粗校一下（差一个单程）；ping / pong 马上校准
            if samples.isEmpty, let s = (o["s"] as? NSNumber)?.doubleValue { offsetMS = s - Self.nowMS() }
            serverSeq = (o["state"] as? [String: Any])?["seq"] != nil
            pendingID = nil
            state = Self.state(from: o["state"] as? [String: Any])
            startPing(socketGen)
            joinWatchdog?.cancel()
            joinWatchdog = nil
            if phase == .joining { phase = .lobby }
            // 第一次进来：收件箱里的这一条这时才收起（以前点「加入」就收，加入没成的话就再也找不回来）
            if !again, let c = code { WatchInboxStore.shared.joined(code: c) }
            // 房间已经在放 / 在准备开播：直接进播放器跟上大家（加入页按住时先留在加入页放波纹，见 holdJoin）
            if phase == .lobby, !holdJoin, preparing || started || state.playing { enterPlayer() }
            if phase == .watching {
                if again {
                    toast(L("已重新连接"))
                    // 断线前说过「在缓冲」、后来那句「好了」丢在旧连接里：再说一次，房间不用白等
                    if !localBuffering { sendJSON(["t": "buffer", "on": false]) }
                }
                // 断线期间房间换了集：跟上房间这一集（以前停在旧的那集上，操作还会把大家拉到旧那集的位置）
                if let m = media, attachedPath != m.path, let model { PlayerCoordinator.shared.follow(request(for: m), model: model) }
                align()
                reportLoadedIfReady()
            }
            WatchOverlay.shared.update()
        case "state":
            let s = Self.state(from: o["state"] as? [String: Any])
            if let pid = pendingID {
                if s.id == pid {
                    pendingID = nil
                } else if Self.nowMS() - pendingSince < 3000 {
                    // 自己刚按的那一下之前的状态（服务器先处理的）：已经被自己的盖过了，不再把画面拉回去
                    return
                } else {
                    pendingID = nil
                }
            }
            if s.seq > 0, s.seq < state.seq { return }
            let old = state
            state = s
            if state.cause == "start" { started = true }
            announce(state, old: old)
            // 自己进来以后才点的「开始」/ 换集（服务器在等自己载入）：照旧马上进，加入页按住也不等，不让别人白等；
            // 只是已经在放（别人点了播放）时，加入页按住就先留着
            if phase == .lobby, preparing || (state.playing && !holdJoin) { enterPlayer() }
            syncLoadingNotice()
            align()
            reportLoadedIfReady()
        case "media":
            guard let m = Self.media(from: o["media"] as? [String: Any]) else { return }
            let by = o["by"] as? [String: Any]
            media = m
            started = true
            pendingID = nil
            state = Self.state(from: o["state"] as? [String: Any])
            if attachedPath != m.path {
                if (by?["id"] as? String) != meID {
                    let who = (by?["name"] as? String) ?? L("有人")
                    let text = m.subtitle.map { L("\(who) 换到了「\(L10n.t($0))」") } ?? L("\(who) 换到了《\(displayTitle(m))》")
                    toast(text, member: by?["id"] as? String)
                }
                if phase == .watching, let model { PlayerCoordinator.shared.follow(request(for: m), model: model) }
            }
            if phase == .lobby { enterPlayer() }
            syncLoadingNotice()
            align()
            reportLoadedIfReady()
        case "member":
            guard let ev = o["ev"] as? String, let d = o["member"] as? [String: Any], let id = d["id"] as? String else { return }
            let name = Self.personName(d["name"]) ?? L("朋友")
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
                    toast(L("\(name) 加入了"), member: id)
                    Haptics.light()
                } else {
                    toast(L("\(name) 回来了"), member: id)
                }
            case "leave":
                members.removeAll { $0.id == id }
                toast(L("\(name) 离开了"), member: id)
            case "away":
                if let i = members.firstIndex(where: { $0.id == id }) { members[i].away = true }
                toast(L("\(name) 已断开连接，正在等待重新连接"), member: id)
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
                toast(L("\(byName) 邀请了 \(inv.name)"))
            }
        case "declined":
            guard let d = o["member"] as? [String: Any], let uid = d["uid"] as? String else { return }
            let name = (d["name"] as? String) ?? invited.first { $0.id == uid }?.name ?? L("对方", "party")
            invited.removeAll { $0.id == uid }
            toast(L("\(name) 这次来不了"))
        case "chat":
            guard let m = Self.message(from: o["msg"] as? [String: Any]) else { return }
            if !messages.contains(where: { $0.id == m.id }) { messages.append(m) }
            if messages.count > 200 { messages.removeFirst(messages.count - 200) }
            if m.fromID != meID {
                if !panelOpen {
                    unread += 1
                    toast(L("\(m.fromName)：\(m.text)"), member: m.fromID, chat: true)
                    if Self.nowMS() - lastChatHaptic > 3000 {
                        lastChatHaptic = Self.nowMS()
                        Haptics.selection()
                    }
                }
                UIAccessibility.post(notification: .announcement, argument: L("\(m.fromName)说：\(m.text)"))
            }
        case "pong":
            guard let c = (o["c"] as? NSNumber)?.doubleValue, let s = (o["s"] as? NSNumber)?.doubleValue else { return }
            let rtt = Self.nowMS() - c
            guard rtt >= 0, rtt < 5000 else { return }
            clockSample(rtt: rtt, offset: s - (c + rtt / 2))
            // 别人和房间差多少（面板上显示）
            if let sync = o["sync"] as? [String: Any] {
                for i in members.indices where members[i].id != meID {
                    let v = (sync[members[i].id] as? NSNumber)?.intValue
                    if members[i].sync != v { members[i].sync = v }
                }
            }
        case "ended":
            let by = (o["by"] as? [String: Any])?["name"] as? String
            let wasWatching = phase == .watching
            teardown()
            if wasWatching {
                showNotice(by.map { L("\($0) 结束了一起看。你可以继续观看。") } ?? L("这次一起看已结束。你可以继续观看。"))
            } else {
                lastError = by.map { L("\($0) 结束了一起看。") } ?? L("这次一起看已结束。")
            }
        case "error":
            // 服务器的原话是中文的（发得太快、只有发起人能结束）：界面是英文时换成英文表里的那句
            if let m = o["message"] as? String { toast(L10n.t(m)) }
        default:
            break
        }
    }

    /// 别人的操作说一声（画面上方的小条；旁白也念）
    private func announce(_ s: PlayState, old: PlayState) {
        let mine = s.byID != nil && s.byID == meID
        let who = s.byName ?? L("有人")
        var text: String?
        switch s.cause {
        case "play": text = mine ? nil : L("\(who) 继续播放")
        case "pause": text = mine ? nil : L("\(who) 暂停了")
        case "seek": text = mine ? nil : L("\(who) 跳到了 \(Self.clock(s.pos))")
        case "resume": text = old.cause == "wait" ? L("继续播放", "status") : nil
        case "timeout" where meID.map { s.lateIDs.contains($0) } ?? false:
            text = old.cause == "wait" ? L("你的网络较慢，大家先继续播放了，正在追上…") : L("你还没准备好，大家先开始了，正在追上…")
        case "timeout":
            let names = s.late.isEmpty ? (old.byName.map { [$0] } ?? []) : s.late
            let list = names.isEmpty ? L("有人") : names.joined(separator: L("、"))
            text = old.cause == "wait" ? L("\(list) 的网络较慢，已先继续播放") : L("\(list) 尚未准备好，已先开始播放")
        default: text = nil      // wait：画面上有「等待 某某…」；start / media：加载画面上写着「等大家准备好…」
        }
        if let text { toast(text, member: s.byID) }
    }

    // MARK: 聊天

    /// 发出去了回 true；断着的时候回 false（输入框留着字，界面说一声）
    @discardableResult
    func send(chat text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, connected, socket != nil else { return false }
        sendJSON(["t": "chat", "text": String(t.prefix(300))])
        return true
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

    /// 换上片源之前问：一起看里放这一集从哪儿开始。nil = 不归一起看管，照常。
    /// 一起看时一律先停着（hold）：片源好了由这里按房间的时间线对齐、到点开播（各家加载快慢不一，不让播放器自己先放起来）
    func startPoint(for req: PlayRequest) -> (pos: Double, hold: Bool)? {
        guard phase == .watching, let m = media else { return nil }
        if req.path == m.path { return (expected(), true) }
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
                let nm = Media(path: request.path, title: wireTitle(request), poster: m.poster, subtitle: request.subtitle,
                               kind: "episode", seriesPath: s, episode: request.episode)
                media = nm
                pendingID = nil
                state = PlayState(playing: false, pos: 0, at: serverNow(), byID: meID, cause: "media", seq: state.seq)
                sendJSON(["t": "media", "media": Self.json(nm)])
            } else if wireTitle(request) != m.title {
                // 在一起看的播放器里开始看别的片子（半折面板的「继续观看」）：离开这次一起看（别人接着看原来那部）
                leave()
                showNotice(L("你开始观看其他影片，已离开一起看。"))
                return
            }
            // 同一部片换了版本（片名一样、路径不同）：照旧跟着房间
        }
        detachPlayer()
        player = p
        // 换了版本也算在放房间里的这一部
        attachedPath = media.map { m in request.path == m.path || wireTitle(request) == m.title ? m.path : request.path } ?? request.path
        // 新的片源：对上房间以后才把人的操作当真（之前播放器自己在跳到起点、缓冲）
        armedAt = nil
        holdUntil = 0
        systemHeld = false
        firedAt = nil
        rateNote = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: p, queue: .main) { [weak self] note in
            // 系统停的（切到后台、来电）不是人按的
            let info = note.userInfo?[AVPlayer.rateDidChangeReasonKey]
            let reason = (info as? AVPlayer.RateDidChangeReason)?.rawValue ?? (info as? String)
            // 放不下去了（网络断、出错，系统自己停的）也不是人按的：以前当成「某某 暂停了」发给大家，所有人跟着停
            let system = reason == AVPlayer.RateDidChangeReason.appBackgrounded.rawValue
                || reason == AVPlayer.RateDidChangeReason.audioSessionInterrupted.rawValue
                || reason == AVPlayer.RateDidChangeReason.setRateFailed.rawValue
            Task { @MainActor in self?.rateChanged(system: system) }
        }
        controlObs = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.controlChanged() }
        }
        statusObs = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.itemReady() }
        }
        jumpObs = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.timeJumped() }
        }
        // 一秒四次对一下房间的时间线
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.align() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
        playerVisible = true
        // 加载画面是换片源时重新盖上的（提示清空了）：要的话重新写上
        loadingNotice = false
        syncLoadingNotice()
        // 先停着：片源好了按房间的时间线对齐、到点开播
        drivePause(p)
        WatchOverlay.shared.update()
    }

    /// 画中画开着 / 关了：画中画时一起看的那一层不显示，同步照旧
    func pictureInPicture(_ on: Bool) {
        pipActive = on
        WatchOverlay.shared.update()
    }

    private func detachPlayer() {
        if let o = rateNote { NotificationCenter.default.removeObserver(o) }
        rateNote = nil
        controlObs = nil
        statusObs = nil
        if let o = jumpObs { NotificationCenter.default.removeObserver(o) }
        jumpObs = nil
        ticker?.invalidate()
        ticker = nil
        localTask?.cancel()
        bufferTask?.cancel()
        if localBuffering { pendingBufferOff = true }
        localBuffering = false
        cancelPlan()
        seeksInFlight = 0
        // 正在微调速度：恢复正常速度
        if nudging, let p = player, p.rate != 0 { p.rate = 1 }
        nudging = false
        setSync(nil)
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
                // 播放器关了：那一句（「某某结束了一起看」）不再留在 App 上面
                self.noticeTask?.cancel()
                self.notice = nil
                if self.phase == .watching { self.leave() }
                WatchOverlay.shared.update()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.inRoom else { return }
                // 回到前台：连接断了马上重连（连着的话重新校几次时）；播放器跟上大家。
                // 被系统停过、回来时已经在放了（锁屏上点了播放、打断结束自己接着放）：当成该放，不当人按的发出去（以前会把大家拉回被打断的位置）
                if self.systemHeld, let p = self.player, p.rate != 0 { self.wantPlaying = true }
                self.systemHeld = false
                if !self.connected, self.code != nil {
                    self.reconnectTask?.cancel()
                    self.connect()
                } else if self.connected {
                    self.startPing(self.socketGen)
                }
                self.align()
            }
        }
    }

    /// 加载画面上写「等大家准备好…」（开播、换集时大家在准备）；准备完了拿掉
    private func syncLoadingNotice() {
        let want = phase == .watching && preparing
        guard want != loadingNotice else { return }
        loadingNotice = want
        PlayerLoadingOverlay.shared.setNotice(want ? L("正在等待所有人准备好…") : nil)
    }

    /// 片源准备好了：大家在准备就报 loaded；房间只是停着（中途加入时有人暂停了）就收起加载画面，停在大家的位置
    private func itemReady() {
        guard phase == .watching, let item = player?.currentItem, item.status == .readyToPlay else { return }
        if pendingBufferOff {
            pendingBufferOff = false
            sendJSON(["t": "buffer", "on": false])
        }
        if preparing {
            reportLoadedIfReady()
        } else if !state.playing, PlayerLoadingOverlay.shared.isShowing {
            PlayerLoadingOverlay.shared.finish()
        }
        align()
    }

    /// 这一集准备好了（开播 / 换集时大家在等）：告诉房间
    private func reportLoadedIfReady() {
        guard phase == .watching, connected, preparing, let p = player, let item = p.currentItem,
              item.status == .readyToPlay, let path = attachedPath, path == media?.path else { return }
        sendJSON(["t": "loaded", "path": path])
    }

    // MARK: 本地的变化 → 房间

    /// 人的操作能不能当真、发出去：在房间里连着、片源好了、对上过房间（之前播放器自己的跳转、缓冲不算），App 在前台（或画中画）
    private var canSendLocal: Bool {
        guard phase == .watching, connected, let p = player, p.currentItem?.status == .readyToPlay,
              attachedPath == media?.path, let a = armedAt, Self.nowMS() - a > 600 else { return false }
        return UIApplication.shared.applicationState == .active || pipActive
    }

    /// 播放器的速度变了：和这边让它做的一致是自己的回声（包括微调速度）；不一致才是人按的
    private func rateChanged(system: Bool) {
        guard phase == .watching, let p = player else { return }
        let playing = p.rate != 0
        guard playing != wantPlaying else { return }
        // 大家在准备开播 / 换集：先停着，等房间说放
        if preparing {
            if playing { drivePause(p) }
            return
        }
        // 切到后台、来电：系统停的（回到前台再跟上）
        if system {
            if !playing {
                systemHeld = true
                // 这边也当它停着：回到前台时 align() 看到「该停、确实停着」就不会当成人按的暂停发出去，而是对齐、到点跟上大家
                wantPlaying = false
            }
            return
        }
        guard armedAt != nil else { return }
        noteLocal(seek: false)
    }

    /// 片子的时间跳了：自己让它跳的（落在目标附近）不算；别的是人拖了进度条、按了快进快退
    private func timeJumped() {
        guard phase == .watching, let p = player, armedAt != nil, !preparing else { return }
        // 动态对齐刚改过速度：这一下跳变是改速度带出来的，不是人拖了进度条
        if Self.nowMS() - lastRateChange < 500 { return }
        if seeksInFlight > 0 || Self.nowMS() < seekGraceUntil {
            let cur = p.currentTime().seconds
            guard let t = seekTarget, cur.isFinite, abs(cur - t) > 1.5 else { return }
        }
        noteLocal(seek: true)
    }

    /// 人按了什么：马上停止纠正播放器，收一小会儿（拖进度条时系统播放器会先停、连着跳好几下、再放），收齐了一次发出去
    private func noteLocal(seek: Bool) {
        guard canSendLocal else { return }
        holdUntil = max(holdUntil, Self.nowMS() + (seek ? 700 : 400))
        cancelPlan()
        localTask?.cancel()
        // 停下：等 120 毫秒再看（播放器出错、恢复时自己停的那一下，系统那边会先说是系统停的）；
        // 画中画里等 0.5 秒（关掉画中画时系统会先停一下，那不是暂停给大家看的）
        let wait = seek ? 280 : (pipActive ? 500 : 120)
        localTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.flushLocal()
        }
    }

    /// 收齐了：看播放器现在是放是停、在哪儿，和房间不一样就发出去（放 / 停 / 跳），房间的状态先按自己的改
    private func flushLocal() {
        holdUntil = 0
        guard canSendLocal, let p = player else { return }
        let pos = p.currentTime().seconds
        guard pos.isFinite else { return }
        let playing = p.rate != 0
        // 播到片尾自己停下的不算「暂停」（接下来是换下一集或者关掉）
        if !playing, let d = p.currentItem?.duration.seconds, d.isFinite, d > 0, pos >= d - 1 {
            wantPlaying = false
            return
        }
        let wasHeld = systemHeld
        // 被系统停着（出错恢复、来电、放弃恢复）、现在还停着：不是人按的暂停，不发给大家
        if wasHeld, !playing { return }
        wantPlaying = playing
        systemHeld = false
        if nudging {
            nudging = false
            if playing, p.rate != 1 { p.rate = 1 }
        }
        let cause: String
        if playing != state.playing {
            cause = playing ? "play" : "pause"
        } else if abs(pos - expected()) > (playing ? 0.35 : 0.08) {
            // 被系统停过（来电、画中画里被打断）再按「播放」：这里的位置是被打断时的旧位置，不是人拖的——
            // 不把大家拉回去，自己跟上（align）。以前大家都被拉回被打断的地方
            if wasHeld { return }
            // 和刚量到的差差不多：是动态对齐正在调速度追的那点差，不是人拖的（以前可能把自己落后的位置当「跳到」发给大家，所有人一起跳）
            if playing, let ld = lastDrift, Self.nowMS() - ld.at < 1500, abs((pos - expected()) - ld.value) < 0.3 { return }
            cause = "seek"
        } else {
            return
        }
        // 被系统停过、房间也停着时按「播放」：从房间停的地方放（这边还停在被打断时的位置）
        command(cause, pos: wasHeld && cause == "play" ? expected() : pos, playing: playing)
    }

    /// 播放器自己停下的（恢复不了、问「重试 / 关闭」）：不是人按的暂停，不发给大家
    func holdForSystem() {
        guard phase == .watching else { return }
        systemHeld = true
        wantPlaying = false
    }

    /// 发一个操作：带上「在服务器时间几点、放到哪儿」和这一下的编号（服务器原样带回来，认得出是自己的回声）
    private func command(_ t: String, pos: Double, playing: Bool) {
        let id = String(UUID().uuidString.prefix(8))
        let at = serverNow()
        sendJSON(["t": t, "pos": pos, "at": at, "id": id])
        if serverSeq {
            pendingID = id
            pendingSince = Self.nowMS()
        }
        state = PlayState(playing: playing, pos: pos, at: at, byID: meID, cause: t, seq: state.seq, id: id)
        lastResync = Self.nowMS()
    }

    private func controlChanged() {
        guard phase == .watching, let p = player else { return }
        switch p.timeControlStatus {
        case .playing:
            // 被系统停过、现在又在放了（打断结束、出错恢复好了）：不再按着，下一拍跟上大家（以前要回到前台才跟）
            if systemHeld, UIApplication.shared.applicationState == .active || pipActive {
                systemHeld = false
                wantPlaying = true
            }
            bufferTask?.cancel()
            if localBuffering {
                localBuffering = false
                // 数据到了：房间在等自己的话，先停在房间停的那一格，再告诉大家「好了」——大家（包括自己）到点一起放
                if !state.playing {
                    drivePause(p)
                    exactSeek(p, to: state.pos)
                }
                sendJSON(["t": "buffer", "on": false])
            }
        case .waitingToPlayAtSpecifiedRate:
            guard armedAt != nil, p.reasonForWaitingToPlay == .toMinimizeStalls else { return }
            // 卡住了：之前量的差不算了（好了以后重新量：落后得多就跳一次跟上，少的调速度追）
            smoothDrift = nil
            bufferTask?.cancel()
            // 卡住 2.5 秒以上才让大家一起等（以前 0.6 秒：一个人网络一抖，所有人都跟着停一下、再一起跳回来，互相卡顿）；
            // 短的这台自己跟上，别人不受影响
            bufferTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, !Task.isCancelled, let p = self.player, p.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                      self.state.playing, !self.localBuffering, self.connected else { return }
                let pos = p.currentTime().seconds
                self.localBuffering = true
                self.cancelPlan()
                self.setSync(nil)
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

    /// 照房间的时间线摆播放器（收到房间的消息时、每 0.25 秒）：该停就停在那一格；该放就对齐、到点开播；
    /// 放着时量一下差多少——差 0.25 秒以上重新对齐，差一点点就微调速度慢慢追平（画面不跳）
    private func align() {
        guard phase == .watching, connected, let p = player, let item = p.currentItem, item.status == .readyToPlay,
              attachedPath == media?.path, !PlayerCoordinator.shared.isPreparingStart else { return }
        let now = Self.nowMS()
        // 人正在按（收齐了才发）：不去动播放器
        if now < holdUntil { return }
        // 在等数据：房间知道了（大家在等）；这边不去停它，数据到了再说。
        // 房间已经在别处放了（有人拖了进度条、等够了大家先放了）：不再等旧位置的数据，直接跟过去
        // （以前要等旧位置下好、放一下才跳过去，跳过去再卡，又让大家等一次）
        if localBuffering {
            let c = p.currentTime().seconds
            guard state.playing, c.isFinite, abs(c - expected()) > 3 else { return }
            bufferTask?.cancel()
            localBuffering = false
            sendJSON(["t": "buffer", "on": false])
            startOnTime(p)
            return
        }
        let cur = p.currentTime().seconds
        guard cur.isFinite else { return }
        let wasArmed = armedAt != nil
        if !wasArmed { armedAt = now }
        // 播放器的放 / 停和这边让它做的不一样：是人刚按的（通知还在路上）——当人的操作处理，不把它拉回去
        if wasArmed, !preparing, !systemHeld, (p.rate != 0) != wantPlaying, canSendLocal {
            noteLocal(seek: false)
            return
        }
        if !state.playing {
            cancelPlan()
            drivePause(p)
            // 停在房间停的那一格（同一个位置跳过一次就不再反复跳，3 秒后还不对再跳）
            if seeksInFlight == 0, abs(cur - state.pos) > 0.03, parked?.pos != state.pos || now - (parked?.at ?? 0) > 3000 {
                parked = (pos: state.pos, at: now)
                exactSeek(p, to: state.pos)
            }
            setSync(nil)
            return
        }
        // 切到别的 App（没开画中画）、系统停了（来电）：不在后台把片子放起来；回到前台再跟上
        if (UIApplication.shared.applicationState != .active && !pipActive) || systemHeld { return }
        // 房间这一集快放完了：在放的让它自己放到头——放到头才会接下一集、记成看完（以前提前半秒把大家都停住，谁也到不了片尾，
        // 连续剧不会接下一集）。停在了片尾前面的（在后台、被系统停过、落后太多），房间已经过了片尾：照放完处理
        let dur = item.duration.seconds
        if dur.isFinite, dur > 0, expected() >= dur - 0.5 {
            cancelPlan()
            setSync(nil)
            if p.rate == 0 || cur < dur - 2, expected() >= dur + 1 { PlayerCoordinator.shared.partyEpisodeOver() }
            return
        }
        // 正在对齐、等着到点开播
        if planning { return }
        // 没在放、或者放早了（房间定的开始时刻还远：到点开播是提前 startLat 按的，这一点不算早）：对齐、到点开播
        if p.rate == 0 || state.at > serverNow() + startLat * 1000 + 120 {
            startOnTime(p)
            return
        }
        wantPlaying = true
        // 在缓冲、在跳：等它好了再量
        guard p.timeControlStatus == .playing, seeksInFlight == 0 else { return }
        let raw = cur - expected()
        // 到点开播后第一次量到的差：开早了还是晚了，下次的提前量照这个改
        if let f = firedAt, now - f > 400 {
            firedAt = nil
            if abs(raw) < 0.3 { startLat = min(0.3, max(0, startLat - raw * 0.6)) }
        }
        // 动态对齐（用户要求 2026-12-20「改成动态对齐，不要频繁对齐互相卡顿」）：量到的差先平滑一下（一次量的抖动不当真），
        // 差一点就慢慢调速度追平，画面不停、不跳；差得很远（1.5 秒以上）才停下跳一次，而且 8 秒内不再跳（差到 4 秒以上除外）。
        // 以前差 0.25 秒就停下来精确跳一下、2.5 秒后又来，网络一抖就一顿一顿的
        let d = smoothDrift.map { $0 * 0.7 + raw * 0.3 } ?? raw
        smoothDrift = d
        lastDrift = (d, now)
        setSync(d)
        if abs(d) > 4 || (abs(d) > 1.5 && now - lastResync > 8000) {
            startOnTime(p)
        } else {
            nudge(p, d, now: now)
        }
    }

    /// 对齐、到点开播：挑一个稍后的服务器时刻（来得及先跳到那一格；房间定好了将来的时刻就用它），先停下精确跳过去，
    /// 到点（提前这台设备起步要的那一点点）开播
    private func startOnTime(_ p: AVPlayer) {
        cancelPlan()
        let gen = planGen
        planning = true
        lastResync = Self.nowMS()
        let startAt = max(state.at, serverNow() + (seekEst + 0.06) * 1000)
        let target = max(0, state.pos + (startAt - state.at) / 1000)
        drivePause(p)
        let cur = p.currentTime().seconds
        if cur.isFinite, abs(cur - target) < 0.012 {
            scheduleStart(gen, at: startAt)
            return
        }
        let t0 = Self.nowMS()
        exactSeek(p, to: target) { [weak self] finished in
            guard let self, gen == self.planGen else { return }
            guard finished else {
                self.planning = false
                return
            }
            // 这台设备精确跳一下要多久：记着（下次留够）
            let took = (Self.nowMS() - t0) / 1000
            self.seekEst = min(0.8, max(0.04, self.seekEst * 0.7 + took * 0.3))
            self.scheduleStart(gen, at: startAt)
        }
    }

    /// 到点开播：用不受计时器合并影响的精确计时（误差在 1 毫秒内）
    private func scheduleStart(_ gen: Int, at startAt: Double) {
        let delay = (startAt - serverNow()) / 1000 - startLat
        let fire: @MainActor () -> Void = { [weak self] in
            guard let self, gen == self.planGen else { return }
            self.planning = false
            self.startTimer = nil
            guard self.phase == .watching, self.state.playing, let p = self.player else { return }
            self.firedAt = Self.nowMS()
            self.drivePlay(p, immediately: true)
        }
        if delay <= 0.002 {
            fire()
            return
        }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        t.setEventHandler { MainActor.assumeIsolated { fire() } }
        startTimer = t
        t.resume()
    }

    private func cancelPlan() {
        planGen += 1
        planning = false
        smoothDrift = nil
        startTimer?.cancel()
        startTimer = nil
    }

    /// 让播放器放（这边让的：速度通知回来时认得出是自己）。immediately：到点开播用，数据够就不再等缓冲评估，起步时间稳定
    private func drivePlay(_ p: AVPlayer, immediately: Bool = false) {
        wantPlaying = true
        nudging = false
        // 一起看时大家都是正常速度
        if p.defaultRate != 1 { p.defaultRate = 1 }
        if immediately, p.currentItem?.isPlaybackLikelyToKeepUp == true {
            p.playImmediately(atRate: 1)
        } else if p.rate == 0 {
            p.play()
        } else if p.rate != 1 {
            p.rate = 1
        }
    }

    private func drivePause(_ p: AVPlayer) {
        wantPlaying = false
        nudging = false
        if p.rate != 0 { p.pause() }
    }

    /// 精确跳到某一格（前后都不容差）：记下目标、这次跳是自己发起的（时间跳变的通知认得出）
    private func exactSeek(_ p: AVPlayer, to t: Double, done: (@MainActor (Bool) -> Void)? = nil) {
        let target = max(0, t)
        seeksInFlight += 1
        seekTarget = target
        p.seek(to: CMTime(seconds: target, preferredTimescale: 90_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                self.seeksInFlight = max(0, self.seeksInFlight - 1)
                self.seekGraceUntil = Self.nowMS() + 350
                done?(finished)
            }
        }
    }

    /// 动态对齐：差多少就把速度调多少（差 0.1 秒快 / 慢 2%，最多 8%，音高不变），几秒内慢慢追平，画面不停、不跳。
    /// 速度 0.5% 一档、一秒最多改一次（以前一秒改四次，声音会抖）；差 40 毫秒以内不调，追到 15 毫秒以内回到正常速度
    private func nudge(_ p: AVPlayer, _ d: Double, now: Double) {
        let a = abs(d)
        if a < (nudging ? 0.015 : 0.04) {
            if nudging {
                nudging = false
                lastRateChange = now
                if p.rate != 1 { p.rate = 1 }
            }
            return
        }
        // 刚改过速度：先让它起作用，一秒内不再改
        if nudging, now - lastRateChange < 1000 { return }
        nudging = true
        // 快了（d > 0）放慢，慢了加快
        let adj = max(-0.08, min(0.08, d * 0.2))
        let r = Float(((1 - adj) * 200).rounded() / 200)
        if abs(p.rate - r) >= 0.004 {
            p.rate = r
            lastRateChange = now
        }
    }

    /// 自己和房间差多少（毫秒）：ping 时带给房间；面板上显示的变化超过 5 毫秒才更新（免得一直重画）
    private func setSync(_ d: Double?) {
        driftMS = d.map { $0 * 1000 }
        guard let d else {
            if mySync != nil { mySync = nil }
            return
        }
        let v = Int((d * 1000).rounded())
        if let m = mySync, abs(m - v) < 5 { return }
        mySync = v
    }

    // MARK: 时间

    /// 本机的单调时钟（毫秒）：不受改系统时间影响，锁屏睡眠时也在走
    private static func nowMS() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000 }
    private func serverNow() -> Double { Self.nowMS() + offsetMS }

    /// 校时：最近 12 次里来回最快的那一次（它的误差最小，最多是来回时间的一半）；来回时间取最近 5 次的中位数（告诉房间）
    private func clockSample(rtt: Double, offset: Double) {
        samples.append((rtt: rtt, offset: offset))
        if samples.count > 12 { samples.removeFirst(samples.count - 12) }
        if let best = samples.min(by: { $0.rtt < $1.rtt }) { offsetMS = best.offset }
        let recent = samples.suffix(5).map { $0.rtt }.sorted()
        rttMS = recent[recent.count / 2]
    }

    /// 房间里现在该放到哪儿（秒）。at 在将来（定好了一起开始的时刻）：没到点就还在 pos
    func expected() -> Double {
        state.playing ? max(0, state.pos + max(0, serverNow() - state.at) / 1000) : state.pos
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
        var m = Member(id: id, uid: d["uid"] as? String ?? id, name: Self.personName(d["name"]) ?? L("朋友"), device: d["device"] as? String)
        if let a = d["avatar"] as? String, let data = Data(base64Encoded: a) { m.avatar = UIImage(data: data) }
        m.buffering = d["buffering"] as? Bool ?? false
        m.away = d["away"] as? Bool ?? false
        return m
    }

    private static func invitee(from d: [String: Any]) -> Invitee? {
        guard let id = (d["uid"] as? String) ?? (d["id"] as? String) else { return nil }
        let at = (d["at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return Invitee(id: id, name: Self.personName(d["name"]) ?? L("朋友"), username: d["username"] as? String, at: at)
    }

    private static func message(from d: [String: Any]?) -> Message? {
        guard let d, let id = d["id"] as? String, let text = d["text"] as? String,
              let from = d["from"] as? [String: Any], let fid = from["id"] as? String else { return nil }
        let at = (d["at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date()
        return Message(id: id, fromID: fid, fromName: Self.personName(from["name"]) ?? L("朋友"), text: text, at: at)
    }

    private static func state(from d: [String: Any]?) -> PlayState {
        guard let d else { return PlayState() }
        let by = d["by"] as? [String: Any]
        return PlayState(playing: d["playing"] as? Bool ?? false,
                         pos: (d["pos"] as? NSNumber)?.doubleValue ?? 0,
                         at: (d["at"] as? NSNumber)?.doubleValue ?? 0,
                         byID: by?["id"] as? String, byName: by?["name"] as? String,
                         cause: d["cause"] as? String ?? "",
                         late: d["late"] as? [String] ?? [],
                         lateIDs: d["lateIds"] as? [String] ?? [],
                         seq: (d["seq"] as? NSNumber)?.intValue ?? 0,
                         id: d["id"] as? String)
    }

    /// 照房间里这一部开播：片名换成自己这边界面语言的（房间里传的是中文名），副标题照旧是数据
    func request(for m: Media) -> PlayRequest {
        PlayRequest(path: m.path, name: (m.path as NSString).lastPathComponent, title: displayTitle(m), subtitle: m.subtitle,
                    artwork: m.poster, seriesPath: m.seriesPath, episode: m.episode)
    }

    /// 服务器给没有名字的账户填的是「朋友」（watch/worker.js）：当成没有名字，外面按界面语言写「朋友」/ Friend
    nonisolated static func personName(_ raw: Any?) -> String? {
        guard let s = raw as? String, !s.isEmpty, s != "朋友" else { return nil }
        return s
    }

    /// 发给房间的片名：中文名，和界面语言无关（老版本、别人那边认的都是它）。认「是不是同一部」也拿它比
    private func wireTitle(_ req: PlayRequest) -> String {
        model?.storedTitle(path: req.path, seriesPath: req.seriesPath, fallback: req.title) ?? req.title
    }

    /// 房间里这一部给人看的片名：按自己这边的界面语言；自己片库里找不到就用房间里传的那个
    func displayTitle(_ m: Media) -> String {
        displayTitle(m.title, path: m.path, seriesPath: m.seriesPath)
    }

    /// 同上，给加入页用（老服务器发来的邀请不带路径：照传来的显示）
    func displayTitle(_ title: String, path: String?, seriesPath: String?) -> String {
        guard let path, let model else { return title }
        return model.displayTitle(path: path, seriesPath: seriesPath, fallback: title)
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
