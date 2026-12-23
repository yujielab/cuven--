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
//   · 校时（WatchClock，Core/WatchSync.swift）：ping / pong 每量一次就知道「服务器时间 − 本机时间」落在哪一段里，
//     最近几分钟的这些段取交集、用中点——来回快的那几次把它夹得很窄，慢的那几次不会把它带偏（以前取最近 12 次里最快的一次，
//     那一次滚出去时会跳一下，网络抖的时候对齐的参照跟着来回变）；本机用单调时钟（改系统时间、锁屏睡眠都不影响）。
//     两台设备的误差一般在十几毫秒以内。
//   · 人按的操作（不拦播放器的按钮，只盯 AVPlayer 本身：速度通知、时间跳变）：这边让播放器做的事都记着（wantPlaying、
//     自己发起的跳转），和它一致的是回声；不一致的才是人按的——系统播放器、半折面板、3D、锁屏、画中画都一样。
//     人按了马上停止「纠正」播放器（以前的毛病：收齐操作的那 0.35 秒里每 0.5 秒的对齐把播放器拉回去，接着又静一秒，
//     人按的就丢了，要连点好几下），收 50 毫秒（拖进度条 280 毫秒）合成一下发出去，带上「在服务器时间几点、放到哪儿」
//     和这一下的编号；房间的状态先按自己的改，服务器的回声认得出，在它之前到的旧状态不再把画面拉回去。
//   · 跟上别人「放」：不是收到就放（那样会晚一个网络单程）。挑一个稍后的服务器时刻（来得及跳到那一格），先停下精确跳过去，
//     到点（提前这台设备起步要的那一点点，量出来的）开播——起步就和按的人对齐。开播、换集、缓冲好了，服务器直接定一个
//     将来的时刻，大家停在同一格、到点同时放。
//   · 放着时一律正常速度，不去改它（用户反馈 2026-12-21「一起看音频断断续续」：以前差一点就把速度调快 / 调慢去追，
//     一秒最多改一次，卡一下以后要连着改十几秒；每改一次声音就断一下，杜比 5.1 / 全景声的片子尤其明显）。
//     对齐都放在本来就停着的时刻做：开播、有人按了播放 / 拖了进度条、自己卡了一下以后——先停着精确跳到位，数据够了、到点再放，
//     放起来就在时间线上，不用再追。放着时每 0.25 秒只量不动：差 0.25 秒以内不管；连着 1.5 秒都超出才停下对一次，
//     8 秒内最多一次。声音刚断过的那一刻（刚起步、刚卡完、刚换了耳机）差 0.12 秒以上就趁机对一次。
//     要跳去的那一格还没下好的话先不对（跳过去又要卡一下），下好了再对；差到 4 秒以上才不管这个。
//     开播以后没对上的：头一次马上补一次，再没对上就隔 8、16、32 秒再试；连着 5 次都没对上（这种输出本来就对不准）
//     就不再为 1 秒以内的差折腾，等房间有新的动作、换了输出再对——每对一次声音都要断一下。
//     跳一下要多久、起步要多久都是这台设备自己量着学的（起步要多久按声音从哪一个设备出分开记着，下次一起看接着用；
//     起步很慢的蓝牙音箱、隔空播放连着两次都慢那么多才信）。
//   · 跟上别人「停」：马上停下，再精确跳到按的人停的那一格（大家停在同一帧）。
//   · 自己缓冲超过 2.5 秒：告诉房间（大家停下等）；数据到了先停在房间停的那一格再说「好了」，大家到点一起接着放。
//     房间等够 10 秒先放了的话，好了以后照上面自己对齐追上。
//   · 房间里只剩自己（朋友走了、还没来、断着）：没有要跟的人，反过来房间跟着自己（leadAlone、pauseRoomIfAlone）——锁屏、来电时
//     房间也停在这儿，卡过、出错恢复过、断过网以后把房间的时间线挪到自己这儿。以前照旧追着房间走：锁屏半分钟回来就往前跳半分钟，
//     离片尾近的直接当成放完了，进度也清掉。
//   · 投到电视上（隔空播放）时和画中画一样：手机锁屏、去用别的 App，电视照样跟着房间（offscreenOK）。
//   · 断网：一直试着重连（最多半小时），连上就跟上大家；断着时按的播放 / 暂停，连上以后照房间现在的位置发出去。

@MainActor
@Observable
final class WatchParty {
    static let shared = WatchParty()
    nonisolated static let base = URL(string: Backend.watchBase)!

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
        /// 里面这些人的编号（设备那一条的），和 members 一一对应
        var memberIDs: [String] = []
        var started: Bool
    }

    /// 上一次在的房间（存在本机）：App 被系统杀掉、关掉播放器以后还能回去——房间结束以前，服务器一直让来过的设备回来
    struct LastRoom: Codable, Equatable {
        var code: String
        /// 房间里放的是哪一部 / 哪部剧
        var path: String
        var seriesPath: String?
        /// 哪个账户、哪台设备进去的
        var uid: String
        var me: String
        var joined: Date
        /// 人还在里面（没有自己关掉播放器、点离开）：App 被杀掉的话，再打开时问一句要不要回去
        var inside: Bool

        /// 详情页上的这一部（电影是文件路径，剧集是剧集目录）是不是房间里放的
        func isAbout(_ key: String) -> Bool { path == key || seriesPath == key }
    }

    enum WatchError: LocalizedError, Equatable {
        case signedOut, sessionExpired, network, ended, expired, full, notFound, server(String), refused(String)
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
            case .refused(let why): return why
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

    private(set) var phase: Phase = .idle { didSet { keepAwake() } }
    private(set) var code: String?
    private(set) var media: Media?
    private(set) var hostID: String?
    private(set) var meID: String?
    /// 自己的账户（发起人按账户认：发起人的哪台设备都能结束）
    private(set) var meUID: String?
    private(set) var members: [Member] = [] { didSet { keepAwake() } }
    /// 邀请了、还没进来的人（等候室里「等待加入」）
    private(set) var invited: [Invitee] = []
    private(set) var messages: [Message] = []
    private(set) var state = PlayState() { didSet { keepAwake() } }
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
    var inviteURL: URL? { code.map { Self.at("w/" + $0, linkKeys[$0].map { [URLQueryItem(name: "key", value: $0)] } ?? []) } }
    /// 房间码 → 邀请链接里的钥匙：点开的链接里带来的，自己建房、进房间时后台给的。放着朋友服务器上的影片的房间，光有房间码进不去
    private var linkKeys: [String: String] = [:]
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

    /// 能回去的房间（查过了：还在、里面还有别人）：详情页「播放」下面多一行「一起看还在进行，点这里回去」（WatchTip）
    private(set) var returnable: LastRoom?
    /// 在自己的等候室里等的那个人也邀请了自己：等候室上问一句要不要去 TA 那边（WatchLobbyView）
    var crossInvite: WatchInboxStore.Invite?
    @ObservationIgnored private var lastRoom: LastRoom? = WatchParty.loadLastRoom()

    /// 加入页正显示着（被邀请的人点了「加入」）：连上时房间已经在放、或者正在准备开播（大家在载入）时先不进播放器，
    /// 留在加入页把波纹放完，点「跟上大家」再进。离开房间时清掉。
    /// 用户反馈 2026-12-20「build 892 没有看到效果」：以前加入已经开始的房间是马上进播放器，加入页一闪就收下去，波纹没机会放；
    /// 又一次反馈（「点了加入 直接进播放器加载页面 没有看到 sheet」）：正赶上发起人点了「开始」、大家在载入，那时也是马上进。
    /// 服务器只等点「开始」那一刻在房间里的人（loadWait 的名单），连上时已经在准备的，自己不在名单里，多停一会儿不会让别人等；
    /// 自己进来以后才点的「开始」（名单里有自己）照旧马上进（见 "state"）
    @ObservationIgnored var holdJoin = false
    /// 断了 90 秒还没连上：不再挂着「正在重新连接」、也不再停着等大家，后台接着试（见 loosen）
    @ObservationIgnored private var loosened = false
    /// 等候室已经开着时在邀请弹窗上点了「加入」（比如开着账户页「一起看邀请」等邀请）：开着的那张 sheet 换成加入页。
    /// WatchLobbyView 接过去就清掉
    var lobbyJoin: WatchJoinTicket?
    /// 一起看的 sheet 已经开着时点开了邀请链接：开着的那张换成这个邀请；开着的是自己的等候室就先问一句（以前链接被忽略）
    var lobbyInvite: String?
    /// 没登录时点开的邀请链接：登录以后再打开（以前停在「请先登录。」，登录后就没了）
    @ObservationIgnored private var pendingInvite: String?
    /// 换片源时正在缓冲（房间在等自己）：新片源好了再告诉房间「好了」（以前这一句丢了：大家白等 10 秒，之后再卡也不等了）
    @ObservationIgnored private var pendingBufferOff = false
    /// 自己换了季，借出去的那一份正在换（换好了才告诉大家）：这当中房间说的还是上一集，先不听。ready：换好了，等着发
    @ObservationIgnored private var switching: (media: Media, ready: Bool)?
    /// 第几次建房：建到一半取消、又点了一次的，前一次回来就不算了
    @ObservationIgnored private var hosting = 0

    @ObservationIgnored weak var model: AppModel?

    // MARK: 连接

    @ObservationIgnored private let session = URLSession(configuration: .default)
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var socketGen = 0
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var disconnectedSince: Date?
    /// 校时：服务器时间 − 本机时间（毫秒）是多少，见 WatchClock
    @ObservationIgnored private var clock = WatchClock()
    /// 最近几次的来回时间（毫秒）；它们的中位数 ping 时告诉房间（一起开始时按最慢的留时间）
    @ObservationIgnored private var rtts: [Double] = []
    @ObservationIgnored private var rttMS: Double?
    /// 最后一次收到回声（pong）的时刻、这一轮心跳是从什么时候开始的、发出去还没回声的有几次：
    /// 连着几次都没回声 = 连接其实已经断了（只是系统还没报错），重连
    @ObservationIgnored private var lastPong: Double = 0
    @ObservationIgnored private var pingStart: Double = 0
    @ObservationIgnored private var unanswered = 0
    /// 服务器是新的（状态带编号）：才认自己操作的回声
    @ObservationIgnored private var serverSeq = false
    /// 发出去、还没收到回声的那一下（在它之前到的旧状态不用）
    @ObservationIgnored private var pendingID: String?
    @ObservationIgnored private var pendingSince: Double = 0

    // MARK: 播放器

    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var attachedPath: String?
    @ObservationIgnored private var controlObs: NSKeyValueObservation?
    @ObservationIgnored private var reasonObs: NSKeyValueObservation?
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
    /// 被系统停着、刚又放起来的时刻（本机毫秒）：接下来收到的那一下「播放」是接着放，不是把大家叫到这个旧位置来（见 flushLocal）
    @ObservationIgnored private var unheldAt = 0.0
    /// 自己发起的精确跳转：还有几个没跳完、目标、跳完以后一小会儿（时间跳变的通知认得出是自己的）
    @ObservationIgnored private var seeksInFlight = 0
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var seekGraceUntil: Double = 0
    /// 正在「对齐、到点开播」（planGen 每次加一，旧的作废）
    @ObservationIgnored private var planning = false
    @ObservationIgnored private var planGen = 0
    @ObservationIgnored private var startTimer: DispatchSourceTimer?
    /// 对齐当中在等数据够放（刚跳到没缓冲的地方）
    @ObservationIgnored private var planTask: Task<Void, Never>?
    /// 这台设备精确跳一下要多久、从「放」到真的放起来要多久（秒，量着学）
    @ObservationIgnored private var seekEst = 0.15
    @ObservationIgnored private var startLat = WatchParty.defaultStartLat
    /// 起步要多久是按声音从哪儿出（扬声器、蓝牙耳机、隔空播放…）分开记的：现在记着的是哪一种、这一种以前学过没有
    @ObservationIgnored private var startLatRoute = ""
    @ObservationIgnored private var startLatLearned = false
    /// 到点开播的时刻（毫秒）和那时的位置：等它真的走起来以后第一次量到的差，说明这一次对上了没有、起步早了还是晚了
    @ObservationIgnored private var firedAt: Double?
    @ObservationIgnored private var firedPos: Double = 0
    /// 这一次到点开播是不是干净的（到点、数据够、没等缓冲）：只有干净的才拿来学起步要多久
    @ObservationIgnored private var cleanStart = false
    /// 连着几次开播以后没对上（差 0.12 秒以上）。头一次没对上马上补一次；再没对上就隔得越来越久再试（见 resyncCooldown）
    @ObservationIgnored private var misses = 0
    /// 前几次都是等数据等晚了：下一次往前多留这么多秒（跳到更靠后的地方，下好了停着等大家走到）
    @ObservationIgnored private var aim: Double = 0
    /// 上一次干净的起步差得很多（0.4 秒以上）时量到的差：下一次还差这么多才当成这个输出起步慢（见 learnStartLatency）
    @ObservationIgnored private var oddStart: Double?
    /// 认出这个输出起步很慢以后「马上照新的再对一次」用过了没有：对上之前只给一次（见 align）
    @ObservationIgnored private var relearnUsed = false
    /// 上一次开始对齐的时刻（毫秒）
    @ObservationIgnored private var lastResync: Double = 0
    /// 第一次加入：15 秒还没进去就说一声（加入页上可以重试），不让人一直看着转圈
    @ObservationIgnored private var joinWatchdog: Task<Void, Never>?
    /// 聊天的触感：面板关着时才震，3 秒内最多一次
    @ObservationIgnored private var lastChatHaptic: Double = 0
    /// 放着时量到的差（秒，平滑后的）和量了几次。重新对齐、跳过、停下、卡住以后重新量
    @ObservationIgnored private var smoothDrift: Double?
    @ObservationIgnored private var driftCount = 0
    /// 差得超出容许的范围是从什么时候起的（连着超出一阵才动：量的时候抖一下不算）
    @ObservationIgnored private var overSince: Double?
    /// 上一次把速度改回正常的时刻（有人在播放器里选了别的速度；改速度会带出一下时间跳变，那不是人拖了进度条）
    @ObservationIgnored private var lastRateChange: Double = 0
    /// 在等数据（卡住了）是从什么时候起的
    @ObservationIgnored private var waitingSince: Double?
    /// 声音刚断过一下的时刻（卡了一下、换了耳机 / 扬声器）：之后一小会儿里差得多就直接跳到大家的位置
    @ObservationIgnored private var disturbedAt: Double?
    /// 房间的时间线刚换过（服务器来的新状态：别人拖了进度条、断线期间有人动过）：放着时第一次量到差得多就马上跟过去
    @ObservationIgnored private var stateFresh = false
    /// 播放器自己的时间线上最近两拍看到的位置（秒）、时刻（毫秒）、那时是不是在放。没被人动过时位置只会顺着往前走，
    /// 走得不比过去的时间多（停着的根本不动）：系统报「时间跳了」时拿来分清是人拖了进度条，还是卡了一下刚接着放
    /// （那时系统也会报，见 timeJumped）
    @ObservationIgnored private var seen: [(pos: Double, at: Double, moving: Bool)] = []
    /// 最近一次量到的差（平滑后的，秒）和量的时刻：容许范围里的这点差不当成人拖了进度条
    @ObservationIgnored private var lastDrift: (value: Double, at: Double)?
    /// 停着时跳到过的那一格（同一个位置不反复跳）
    @ObservationIgnored private var parked: (pos: Double, at: Double)?
    /// 最近量到的和房间的差（毫秒）
    @ObservationIgnored private var driftMS: Double?
    @ObservationIgnored private var localTask: Task<Void, Never>?
    /// 人按的这一下里：有没有拖进度条、是不是打断了正在做的对齐（收齐了发的时候看）
    @ObservationIgnored private var localSeek = false
    @ObservationIgnored private var planCut = false
    @ObservationIgnored private var bufferTask: Task<Void, Never>?
    /// 这一次卡住已经在数 2.5 秒了（等的原因变来变去不重数）
    @ObservationIgnored private var bufferArmed = false
    @ObservationIgnored private var localBuffering = false
    /// 自己从详情页长按开的那一个（带着剧集的后面几集）：开播时用它，「下一集」照常有
    @ObservationIgnored private var ownRequest: PlayRequest?
    @ObservationIgnored private var playerVisible = false
    @ObservationIgnored private var pipActive = false
    /// 这一集对上过房间了：这以后房间里只剩自己时，才让房间跟着自己（第一次进来要先跟上房间的位置）
    @ObservationIgnored private var syncedPath: String?
    /// 被系统停下（锁屏、来电）时房间里只有自己，房间也跟着停了：那一下的编号（系统又接着放时，房间也接着）
    @ObservationIgnored private var soloPause: String?
    /// 断着的时候按过播放 / 暂停：连上以后发出去，位置照房间现在的（自己那个是断着时的，已经旧了）
    @ObservationIgnored private var offlineOp = false
    /// 断过、重新连上了：片源好着的话下一次 align() 就处理（见 rejoined）
    private struct Rejoin {
        /// 断之前这边知道的房间状态
        var before: PlayState
        /// 发出去还没收到回声的那一下
        var unheard: String?
        /// 断了 90 秒以上（这期间是自己看自己的）
        var long: Bool
    }
    @ObservationIgnored private var rejoin: Rejoin?
    /// 在等的时候不自动锁屏（见 keepAwake）
    @ObservationIgnored private var waitingAwake = false
    @ObservationIgnored private var awakeTask: Task<Void, Never>?
    @ObservationIgnored private var observersInstalled = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// 加载画面上那句「等大家准备好…」是不是这边写的（别的提示是播放器自己的，不动）
    @ObservationIgnored private var loadingNotice = false

    private init() {}

    // MARK: 建房 / 加入 / 离开

    /// 详情页按住「播放」、在 @ 输入框里发出邀请（用户要求 2026-12-18）：还没有这部片的房间就先悄悄建一个（不弹等候室），
    /// 再按用户名或电子邮件邀请；邀请成了打开等候室（看着谁进来、一起开始）。不成返回说给人听的一句（输入框里抖一下、显示它）
    ///
    /// 自己服务器上的（Emby / Jellyfin）：片库里有同一部的就用片库的；没有的，同意过以后把服务器借给 Cuven 云端（ExternalShare）
    func hostAndInvite(_ given: PlayRequest, poster: URL?, model: AppModel, to: String) async -> String? {
        if DemoData.enabled { return L("演示模式下无法使用一起看。") }
        var req = given
        let external = ExternalPath.isExternal(given.path)
        if external {
            if let own = await ExternalShare.shared.library(for: given, model) {
                req = own
            } else if let no = ExternalShare.shared.refusal(given) {
                return no
            } else if await !ExternalCloud.shared.consent() {
                return L("已取消。")
            }
        }
        // 遥测：发起一起看
        Telemetry.shared.event("watchparty", "host")
        if !(inRoom && phase != .watching && media?.path == req.path && code != nil) {
            installObservers()
            leaveQuietly()
            self.model = model
            ownRequest = req
            phase = .joining
            lastError = nil
            let art = poster?.absoluteString ?? req.artwork
            media = Media(path: req.path, title: wireTitle(req), poster: external ? Self.publicArt(poster?.absoluteString) ?? Self.publicArt(req.artwork) : art, subtitle: req.subtitle,
                          kind: req.seriesPath == nil ? "movie" : "episode", seriesPath: req.seriesPath, episode: req.episode)
            if let e = await createRoom(lending: ExternalPath.isExternal(req.path) ? req : nil) { return e }
        }
        if let e = await invite(to) { return e }
        WatchLobby.present()
        return nil
    }

    /// 用户自己服务器上的海报、剧照：地址不发给别人。只有 TMDB、Apple 和 Cuven 自己的能发
    nonisolated static func publicArt(_ s: String?) -> String? {
        guard let s, let u = URL(string: s), u.scheme == "https", u.user == nil, let h = u.host?.lowercased(),
              h == "image.tmdb.org" || h == "cuven.us" || h.hasSuffix(".cuven.us") || h.hasSuffix(".mzstatic.com") else { return nil }
        return s
    }

    /// 建房（不弹等候室）：成了返回 nil。lending：这一部在自己的服务器上，连同借用的那一份一起交
    private func createRoom(lending: PlayRequest? = nil) async -> String? {
        guard let m = media else { return WatchError.network.inlineDescription }
        hosting += 1
        let mine = hosting
        var here: Bool { mine == hosting && phase == .joining && code == nil && media?.path == m.path }
        do {
            var body: [String: Any] = ["media": Self.json(m)]
            if let lending {
                body["share"] = try await ExternalShare.shared.lend(lending)
                guard here else {
                    if mine == hosting { ExternalShare.shared.release(over: true) }
                    return L("已取消。")
                }
            }
            // 云端要先连过去验一遍，慢的服务器得等一等
            let data = try await call("POST", "v1/rooms", body: body, timeout: lending == nil ? 15 : 40)
            guard here else {
                if lending != nil, mine == hosting { ExternalShare.shared.release(over: true) }
                return L("已取消。")
            }
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any], let c = o["code"] as? String else { throw WatchError.network }
            code = c
            linkKeys[c] = Self.linkKey(o["url"])
            if lending != nil { ExternalShare.shared.placed(in: c) }
            connect()
            return lending == nil ? nil : await lendingTaken(m.path, c)
        } catch {
            if here { teardown() }
            return (error as? ExternalShare.Trouble)?.text ?? ((error as? WatchError) ?? .network).inlineDescription
        }
    }

    /// 借出去的要等房间服务说收下了才邀请人：后台还不会借的话，对方进来放不了
    private func lendingTaken(_ path: String, _ room: String) async -> String? {
        for _ in 0..<150 where code == room && meID == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard code == room else { return lastError ?? L("已取消。") }
        if meID != nil, ExternalShare.shared.has(path) { return nil }
        let why: WatchError = meID == nil ? .network : .server("")
        leaveQuietly()
        return why.inlineDescription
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
            // TA 可能刚好也邀请了自己（那条邀请先到了）
            WatchInboxStore.shared.sheetClosed()
        }
    }

    /// 详情页的 @ 输入框收起来了、一个人都没邀请成：刚建的房间不要了（悄悄结束）
    func abandonIfUnused() {
        guard inRoom, phase != .watching, ownRequest != nil, invited.isEmpty, members.count <= 1, !WatchLobby.isShowing else { return }
        sendJSON(["t": "end"])
        forgetRoom(code)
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

    /// 邀请链接：先打开等候室，看看是什么房间，再点「加入」。key：链接里的钥匙
    func openInvite(code c: String, key: String? = nil, model: AppModel) {
        if DemoData.enabled { return }
        self.model = model
        if let key { linkKeys[c] = key }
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
        // 一起看的 sheet 已经开着：交给开着的那张（换成这个邀请；是自己的等候室就先问要不要离开）
        if WatchLobby.isUp {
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
            let data = try await call("GET", "v1/rooms/\(code)", query: pass(code))
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let room = o["room"] as? [String: Any], let m = Self.media(from: room["media"] as? [String: Any]) else { return .failure(.network) }
            let host = Self.personName((room["host"] as? [String: Any])?["name"]) ?? L("朋友")
            let inside = (o["members"] as? [[String: Any]] ?? []).filter { $0["name"] is String }
            return .success(RoomInfo(code: code, media: m, hostName: host, members: inside.compactMap { $0["name"] as? String },
                                     memberIDs: inside.map { $0["id"] as? String ?? "" }, started: room["started"] as? Bool ?? false))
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
        let ends = aloneHost, room = code
        sendJSON(["t": ends ? "end" : "bye"])
        // 被邀请来的：这条邀请放回「一起看邀请」，想回去还能回去（房间还在的话）
        if !isHost, let c = code { WatchInboxStore.shared.restore(code: c) }
        teardown()
        guard let room, lastRoom?.code == room else { return }
        if ends {
            forgetRoom(room)
            return
        }
        // 别人还在里面：详情页上留一个「回到一起看」（点了叉、手滑关掉播放器的，以前 App 里没有回去的地方）
        lastRoom?.inside = false
        saveLastRoom()
        Task { await lookForReturn() }
    }

    /// 自己是发起人、房间里没有别人（掉线等着回来的也算别人）
    var aloneHost: Bool { isHost && members.allSatisfy { $0.id == meID } }

    /// 房间里现在只有自己：别人走了、还没来、断着（断着的那位回来时照房间的位置跟上，和平常一样）
    var alone: Bool { !members.contains { $0.id != meID && !$0.away } }

    /// 画面不在这块屏幕上也在放：画中画，或者投在电视上（隔空播放时手机锁屏、去用别的 App，电视照放）——照样跟着房间。
    /// 以前只认画中画：投屏时手机一锁屏，朋友暂停再继续、拖了进度条，电视就停着不动了
    private var offscreenOK: Bool { pipActive || player?.isExternalPlaybackActive == true }

    /// 发起人结束：所有人的这次一起看都结束（各自接着看）
    func endForAll() {
        guard inRoom, isHost else { return }
        sendJSON(["t": "end"])
        forgetRoom(code)
        teardown()
    }

    // MARK: 回到一起看

    private static let lastRoomKey = "cuven_watch_last_room"

    private static func loadLastRoom() -> LastRoom? {
        guard let d = UserDefaults.standard.data(forKey: lastRoomKey) else { return nil }
        return try? JSONDecoder().decode(LastRoom.self, from: d)
    }

    private func saveLastRoom() {
        UserDefaults.standard.set(lastRoom.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.lastRoomKey)
    }

    /// 进了房间（或者房间换了集）：记下来
    private func rememberRoom() {
        guard let code, let m = media, let meID, let meUID else { return }
        let since = lastRoom?.code == code ? lastRoom?.joined : nil
        lastRoom = LastRoom(code: code, path: m.path, seriesPath: m.seriesPath, uid: meUID, me: meID, joined: since ?? Date(), inside: true)
        saveLastRoom()
        returnable = nil
    }

    /// 这个房间没了（结束了、过期了、去了别的）：没有可回去的
    func forgetRoom(_ c: String?) {
        guard let c, lastRoom?.code == c else { return }
        returnable = nil
        lastRoom = nil
        saveLastRoom()
    }

    /// 详情页出现：刚离开的房间放的就是这一部的话，看看还能不能回去
    func refreshReturn(for key: String?) async {
        guard let key, let r = lastRoom, r.isAbout(key) else { return }
        await lookForReturn()
    }

    /// 这个房间是不是自己刚离开的那个（加入页上写「回到一起看」，不写「某某 邀请你一起看」）
    func isReturning(_ c: String) -> Bool { lastRoom?.code == c }

    /// 刚离开的房间还能不能回去：还在、里面还有别人。能的话详情页「播放」下面多一行回去的入口
    func lookForReturn() async {
        guard !inRoom, let r = lastRoom else {
            returnable = nil
            return
        }
        // 一个房间最长 12 小时
        guard Date().timeIntervalSince(r.joined) < 12 * 3600 else {
            forgetRoom(r.code)
            return
        }
        switch await info(code: r.code) {
        case .success(let i):
            guard !inRoom, lastRoom?.code == r.code else { return }
            var now = r
            now.path = i.media.path
            now.seriesPath = i.media.seriesPath
            // 房间码会重复用：里面放的不是原来那一部（同一部剧换了集算同一部），就不是原来那个房间了
            guard now.path == r.path || (now.seriesPath != nil && now.seriesPath == r.seriesPath) else {
                forgetRoom(r.code)
                return
            }
            returnable = i.memberIDs.contains { $0 != r.me } ? now : nil
        case .failure(let e):
            guard !inRoom, lastRoom?.code == r.code else { return }
            if [.ended, .expired, .notFound].contains(e) { forgetRoom(r.code) } else { returnable = nil }
        }
    }

    /// App 打开、登录着：上次是在一起看里被系统杀掉的话，问一句要不要回去（只问这一次；里面没人了、结束了就不问）
    func offerReturn(user: String?, model: AppModel) {
        // 上次借出去的服务器：那个房间没了的话，令牌登出一次
        Task {
            await ExternalShare.shared.sweep { room in
                if case .failure(let e) = await self.info(code: room) { return [.ended, .notFound].contains(e) }
                return false
            }
        }
        guard !inRoom, !DemoData.enabled, let r = lastRoom else { return }
        guard r.uid == user else {
            forgetRoom(r.code)
            return
        }
        guard r.inside else { return }
        lastRoom?.inside = false
        saveLastRoom()
        Task {
            await lookForReturn()
            guard !inRoom, returnable?.code == r.code, !WatchLobby.isUp else { return }
            openInvite(code: r.code, model: model)
        }
    }

    /// 在自己的等候室里、等的就是这个人（按账户）
    func isWaiting(for uid: String?) -> Bool {
        guard phase == .lobby, !started, let uid else { return false }
        return invited.contains { $0.id == uid }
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
            PlayRequest(path: f.path, name: f.name, title: req.title, subtitle: f.text, artwork: req.artwork,
                        seriesPath: sp, episode: f.ep)
        }
        return r
    }

    /// 借来的影片没得放了（一起看结束了、对方收回了）：播放器关掉，说一声
    private func loanOver(_ why: String) {
        PlayerCoordinator.shared.loanEnded(why)
    }

    /// 自己手上正靠房间借着放
    private var borrowing: Bool { phase == .watching && ExternalShare.shared.isBorrowed(attachedPath ?? media?.path) }

    /// 房间里放的在对方的服务器上，自己没有那台服务器、清单里也没有：放不了
    private func unplayable(_ m: Media?) -> Bool {
        guard let m, ExternalPath.isExternal(m.path) else { return false }
        return !ExternalShare.shared.has(m.path) && !ExternalShare.shared.owns(m.path)
    }

    /// 对方收回了：离开。回去也放不了，不留「回到一起看」
    private func shareGone() {
        let watching = phase == .watching, room = code
        leave()
        forgetRoom(room)
        if let room { WatchInboxStore.shared.drop(code: room) }
        let why = L("对方已停止分享这部影片。")
        if watching { loanOver(why) } else { lastError = why }
    }

    private func leaveQuietly() {
        if inRoom {
            sendJSON(["t": aloneHost ? "end" : "bye"])
            forgetRoom(code)
        }
        teardown()
    }

    /// keepLoan：只是连不上了，房间还在：借出去的不收回，朋友接着看
    private func teardown(keepLoan: Bool = false) {
        // 等候室里先打开好的，没进播放器就散了：不留着
        if phase == .lobby || phase == .joining, ExternalPath.isExternal(media?.path), !PlayerCoordinator.shared.isOpen { ExternalPlayback.shared.closed() }
        if phase == .watching, !borrowing, let p = player {
            // 正停着等大家准备、等人缓冲：自己接着放（不会因为房间没了一直停着）
            let waiting = !state.playing && (preparing || state.cause == "wait")
            let front = !systemHeld && (UIApplication.shared.applicationState == .active || offscreenOK)
            // 房间在放、这边正停着对齐（跳到位了、等着到点开播）：也接着放（以前这一刻房间没了，播放器就一直停在那儿，要自己再按一下）
            let aligning = state.playing && planning && front
            // 片源还没准备好（刚进来、还在加载）：不用等大家了，好了自己放起来（以前加载画面一直停着，只能取消重来）
            let loading = (p.currentItem?.status != .readyToPlay || PlayerCoordinator.shared.isPreparingStart)
                && (state.playing || PlayerLoadingOverlay.shared.isShowing) && front
            if loading { PlayerCoordinator.shared.releaseHold() } else if waiting || aligning { p.play() }
        }
        ExternalShare.shared.release(over: !keepLoan)
        switching = nil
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
        clock.reset()
        rtts = []
        rttMS = nil
        serverSeq = false
        pendingID = nil
        mySync = nil
        driftMS = nil
        disconnectedSince = nil
        ownRequest = nil
        attachedPath = nil
        syncedPath = nil
        soloPause = nil
        offlineOp = false
        rejoin = nil
        loosened = false
        crossInvite = nil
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

    private static func at(_ path: String, _ query: [URLQueryItem]) -> URL {
        let url = base.appendingPathComponent(path)
        guard !query.isEmpty, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.queryItems = query
        return c.url ?? url
    }

    /// 后台给的邀请链接里的钥匙
    private static func linkKey(_ link: Any?) -> String? {
        (link as? String).flatMap { URL(string: $0) }.flatMap(WatchLink.key)
    }

    /// 进这个房间要带的：x=1 是说这个 App 会放借来的影片（朋友服务器上的），key 是链接里的钥匙
    private func pass(_ code: String) -> [URLQueryItem] {
        [URLQueryItem(name: "x", value: "1")] + (linkKeys[code].map { [URLQueryItem(name: "key", value: $0)] } ?? [])
    }

    private func call(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil, timeout: Double = 15) async throws -> Data {
        let token: String
        switch await TokenBroker.shared.token() {
        case .success(let t): token = t
        // 换不到令牌：登录没了才说「请先登录」；只是连不上就照连不上说（以前一律说「请先登录。」）
        case .failure(let f): throw f.status == 401 ? WatchError.signedOut : WatchError.network
        }
        var r = URLRequest(url: Self.at(path, query))
        r.httpMethod = method
        r.timeoutInterval = timeout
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
        case .failure(let f): return (f.status == 401 ? 401 : 0, nil)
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

    /// 不让进的几种：接口回的、连上以后说的都是这几个码。只认码，话自己说
    private static func refusal(_ code: String?) -> WatchError? {
        switch code {
        case "update_required": return .refused(L("请先更新 Cuven，再加入这次一起看。"))
        case "link_required": return .refused(L("邀请链接不完整。请让对方重新发给你。"))
        case "full": return .full
        default: return nil
        }
    }

    private static func error(status: Int, data: Data?) -> WatchError {
        let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if let e = refusal(o?["error"] as? String) { return e }
        // 借用服务器的那几种：只认码，话自己说
        switch o?["error"] as? String {
        case "share_unreachable": return .refused(L("Cuven Max Cloud 无法连接此服务器，无法一起看。"))
        case "share_mismatch": return .refused(L("此地址上的服务器已更换，无法一起看。请在「Cuven Smart Library」中重新登录。"))
        case "share_refused": return .refused(L("服务器拒绝了 Cuven Max Cloud 的访问，无法一起看。"))
        case "share_invalid": return .refused(L("无法一起看这部影片。"))
        default: break
        }
        switch (status, o?["error"] as? String) {
        case (401, _): return .signedOut
        case (404, _): return .notFound
        case (409, _): return .full
        case (410, "ended"): return .ended
        case (410, _): return .expired
        // 问得太多：过一会儿再试，不是没网
        case (429, _): return .server("")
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
            case .failure(let f):
                guard gen == self.socketGen else { return }
                // 登录真的没了（后端说这台设备已经登出）才算没登录。只是这会儿换不到令牌（断网重连时正赶上令牌到期、
                // 账户服务一时没回）：照断线处理，过一会儿再连。以前一律当成没登录——网络一抖就被请出房间，还提示「请先登录。」
                if f.status == 401 {
                    self.fail(self.meID != nil ? .sessionExpired : .signedOut)
                } else {
                    self.scheduleReconnect()
                }
                return
            }
            guard gen == self.socketGen else { return }
            // 带上这台设备的编号：同一个账户的几台设备各算一个人，不会互相挤掉
            var r = URLRequest(url: Self.at("v1/rooms/\(code)/ws", [URLQueryItem(name: "d", value: Self.deviceID)] + self.pass(code)))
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
        // 握手就被拒（房间不在了、满了、过期了）：不重试。已经在房间里的（重连时被拒）：是这次一起看结束了 / 登录过期了，不是邀请失效；
        // 只是问得太多（429）的，过一会儿接着连
        if let http = task.response as? HTTPURLResponse, (400..<500).contains(http.statusCode), meID == nil || http.statusCode != 429 {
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
        // 还没进去过、一直连不上：90 秒算了。已经在里面的接着试，最多半小时：房间结束以前服务器一直让来过的设备回来，
        // 连上就跟上大家（以前也是 90 秒就散了：过一段隧道、断一会儿网就被请出去，App 里也没有回去的地方）
        if gone > (meID == nil ? 90 : 1800) {
            fail(.network)
            return
        }
        if gone > 90 { loosen() } else { reconnecting = true }
        WatchOverlay.shared.update()
        reconnectTask?.cancel()
        // 房间那边 60 秒内回来不算离开：这段时间 1 秒、然后每 3 秒试一次（以前 1、2、4、8、15 秒，断 20 秒可能还要再等 15 秒）；
        // 之后 8 秒，断了 5 分钟以上 20 秒。网络一回来（NetworkAuto）马上连，不等
        let delay: Double = gone < 1 ? 1 : (gone < 60 ? 3 : (gone < 300 ? 8 : 20))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.inRoom else { return }
            self.connect()
        }
    }

    /// 断了 90 秒还没连上：说一声、不再一直挂着「正在重新连接」，后台接着试，连上了照常跟上大家。
    /// 正停着等房间的（等大家准备好、等人缓冲、换过片源还没对上）自己先放起来；人按了暂停的不动
    private func loosen() {
        guard !loosened else { return }
        loosened = true
        reconnecting = false
        guard phase == .watching else { return }
        toast(borrowing ? L("和一起看的连接断开了。连上以后会继续播放。") : L("和一起看的连接断开了。你可以先继续看，连上以后会跟上大家。"))
        let waiting = preparing || (!state.playing && state.cause == "wait")
        guard let p = player, !systemHeld, waiting || (state.playing && armedAt == nil) else { return }
        if waiting { state = PlayState(playing: true, pos: state.pos, at: serverNow(), cause: "resume", seq: state.seq) }
        syncLoadingNotice()
        drivePlay(p)
    }

    /// 网络回来了（NetworkAuto）：断着的话马上重连，不等下一次重试
    func networkBack() {
        guard inRoom, !connected, code != nil else { return }
        reconnectTask?.cancel()
        connect()
    }

    private func fail(_ e: WatchError) {
        let wasWatching = phase == .watching, borrowed = borrowing
        // 结束了、过期了：没有可回去的；只是连不上的留着（下次打开 App、详情页上还能回去）
        if [.ended, .expired, .notFound].contains(e) { forgetRoom(code) }
        teardown(keepLoan: [.network, .sessionExpired].contains(e))
        if borrowed {
            loanOver(e.errorDescription ?? L("这次一起看已结束。"))
        } else if wasWatching {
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
        pingStart = Self.nowMS()
        unanswered = 0
        pingTask = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                guard let self, gen == self.socketGen else { return }
                // 连着几次都没有回声：连接其实已经断了，只是系统还没报错（Wi-Fi 还连着但不通、切了网络）。以前要等系统自己发现，
                // 可能好几分钟——这期间房间里的变化一样也收不到，自己按的别人也收不到，界面上还显示连着。
                // 有过回声的：连着 3 次没有（见下，最多约 20 秒）；这一轮一次都没有过：8 次（约 10 秒）。
                // 按发了几次数，不按过了多久（App 挂在后台时不发，回来不会误判）
                let heard = self.lastPong >= self.pingStart
                if self.unanswered >= (heard ? 3 : 8) {
                    self.socketStale(gen)
                    return
                }
                // 带上自己的来回时间、和房间的差（没在放时 null）
                var o: [String: Any] = ["t": "ping", "c": Self.nowMS()]
                if let r = self.rttMS { o["r"] = Int(r.rounded()) }
                o["d"] = self.driftMS.map { Int($0.rounded()) } ?? NSNull()
                self.sendJSON(o)
                self.unanswered += 1
                n += 1
                // 刚连上时连着校 6 次（0.25 秒一次）
                if n < 6 {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                // 之后 10 秒一次（也是心跳）：先等 3 秒，回声到了再歇 7 秒；没到就接着再发一次
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, gen == self.socketGen, self.unanswered == 0 {
                    try? await Task.sleep(for: .seconds(7))
                }
            }
        }
    }

    /// 连接没报错、可是很久收不到回声：当它断了，关掉重连（60 秒内回来不算离开）
    private func socketStale(_ gen: Int) {
        guard gen == socketGen, inRoom, let task = socket else { return }
        socket = nil
        task.cancel(with: .abnormalClosure, reason: nil)
        socketFailed(task, gen)
    }

    // MARK: 收到的消息

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = o["t"] as? String else { return }
        switch t {
        case "welcome":
            let again = meID != nil
            let old = Rejoin(before: state, unheard: pendingID, long: loosened), mine = media
            connected = true
            reconnecting = false
            loosened = false
            disconnectedSince = nil
            let you = o["you"] as? [String: Any]
            meID = you?["id"] as? String
            meUID = (you?["uid"] as? String) ?? meID
            if let c = code {
                linkKeys[c] = Self.linkKey(o["link"])
                let host = ((o["room"] as? [String: Any])?["host"] as? [String: Any])?["id"] as? String
                ExternalShare.shared.take(o["share"] as? [String: Any], room: c, host: host != nil && host == meUID)
            }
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
            if let s = (o["s"] as? NSNumber)?.doubleValue { clock.seed(server: s, now: Self.nowMS()) }
            serverSeq = (o["state"] as? [String: Any])?["seq"] != nil
            pendingID = nil
            state = Self.state(from: o["state"] as? [String: Any])
            // 断线期间房间里可能有人动过：放着的话第一次量到差得多就马上跟过去
            stateFresh = true
            // 断线时自己正在换季：还是自己这一集，换好了的现在发
            if let s = switching {
                media = s.media
                state = PlayState(playing: false, pos: 0, at: serverNow(), byID: meID, cause: "media", seq: state.seq)
                if s.ready { sendJSON(["t": "media", "media": Self.json(s.media)]) }
            }
            startPing(socketGen)
            joinWatchdog?.cancel()
            joinWatchdog = nil
            if phase == .joining { phase = .lobby }
            if !isHost, unplayable(media) {
                shareGone()
                return
            }
            rememberRoom()
            // 自己服务器、朋友服务器上的，打开比片库慢：在等候室里先打开好，开始时不让大家等
            if phase == .lobby, let m = media, ExternalPath.isExternal(m.path), !PlayerCoordinator.shared.isOpen {
                ExternalPlayback.shared.prepare(m.path, name: request(for: m).name)
            }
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
                // 断线期间房间换了集：跟上房间这一集（以前停在旧的那集上，操作还会把大家拉到旧那集的位置）。
                // 只在重新连上时做：第一次进来由上面的 enterPlayer 开播放器（等候室收起以后）。以前第一次进来这里也开一遍——
                // 等候室还没收完就去弹播放器，收完又开一遍：片子准备两次，触感、统计都多记一次
                if again, let m = media, attachedPath != m.path {
                    if let mine, alone, mine.path == attachedPath, mine.seriesPath != nil, mine.seriesPath == m.seriesPath,
                       !ExternalPath.isExternal(mine.path) || ExternalShare.shared.has(mine.path) {
                        catchUpEpisode(mine, long: old.long)
                    } else if let model {
                        PlayerCoordinator.shared.follow(request(for: m), model: model)
                    }
                } else if again {
                    rejoin = old
                }
                align()
                reportLoadedIfReady()
            }
            WatchOverlay.shared.update()
        case "share":
            guard let c = code else { return }
            ExternalShare.shared.take(o["share"] as? [String: Any], room: c, host: isHost)
            // 收回了：靠它放的、还没开始放的都放不了了
            if !isHost, o["share"] as? [String: Any] == nil, borrowing || unplayable(media) { shareGone() }
        case "state":
            if switching != nil { return }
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
            // 时间线换了没有（自己那一下的回声和这边先改好的是同一条，不算）：换了的话，放着时马上跟过去（见 align）
            if !Self.sameTimeline(old, s, at: serverNow()) { stateFresh = true }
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
            switching = nil
            media = m
            started = true
            rememberRoom()
            // 自己换的集、后面还跟着自己的一下（见 catchUpEpisode）：等那一下的回声，不先停到开头
            if pendingID != nil, attachedPath == m.path, (by?["id"] as? String) == meID, Self.nowMS() - pendingSince < 3000 { return }
            pendingID = nil
            state = Self.state(from: o["state"] as? [String: Any])
            stateFresh = true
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
            lastPong = Self.nowMS()
            unanswered = 0
            guard rtt >= 0, rtt < 5000 else { return }
            clockSample(sent: c, rtt: rtt, server: s)
            // 别人和房间差多少（面板上显示）
            if let sync = o["sync"] as? [String: Any] {
                for i in members.indices where members[i].id != meID {
                    let v = (sync[members[i].id] as? NSNumber)?.intValue
                    if members[i].sync != v { members[i].sync = v }
                }
            }
        case "ended":
            let by = (o["by"] as? [String: Any])?["name"] as? String
            let wasWatching = phase == .watching, borrowed = borrowing
            forgetRoom(code)
            teardown()
            if borrowed {
                loanOver(by.map { L("\($0) 结束了一起看。") } ?? L("这次一起看已结束。"))
            } else if wasWatching {
                showNotice(by.map { L("\($0) 结束了一起看。你可以继续观看。") } ?? L("这次一起看已结束。你可以继续观看。"))
            } else {
                lastError = by.map { L("\($0) 结束了一起看。") } ?? L("这次一起看已结束。")
            }
        case "error":
            // 不让进的（这个版本放不了对方服务器上的影片、链接不完整、坐满了）：说完它就断开，不再重连
            if let e = Self.refusal(o["code"] as? String) {
                fail(e)
                return
            }
            // 换季时房间没收下新的那一集
            if switching != nil, o["code"] as? String == "not_shared" {
                switchFailed(L("无法一起看这部影片。"))
                return
            }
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
        // 断了很久、正自己看自己的（loosened）：照平常放，不停着等房间
        guard phase == .watching, !loosened, let m = media else { return nil }
        if req.path == m.path { return (expected(), true) }
        // 自己换到同一部剧的另一集（「下一集」、播完接着放）：大家从这一集开头一起开始
        if changesEpisode(req, from: m) { return (0, true) }
        return nil
    }

    /// 一起看连续剧时，播完这一集不关播放器（等房间换到下一集；从邀请链接进来的人自己没有「下一集」）
    var staysAtEnd: Bool { phase == .watching && media?.seriesPath != nil }

    /// 是不是自己换到了同一部剧的另一集。在服务器上的：清单里有的谁都能换；换了季、清单里没有的，只有发起人能（要重新借一份）
    private func changesEpisode(_ req: PlayRequest, from m: Media) -> Bool {
        guard let s = req.seriesPath, req.path != m.path else { return false }
        guard ExternalPath.isExternal(req.path) else { return s == m.seriesPath }
        return ExternalShare.sameShow(s, m.seriesPath) && (ExternalShare.shared.has(req.path) || (isHost && ExternalShare.shared.owns(req.path)))
    }

    /// 换了季：先把借出去的那一份换掉，成了再告诉大家换集。这当中自己停在开头等
    private func relend(_ req: PlayRequest, _ m: Media) {
        guard let code else { return }
        switching = (m, false)
        Task {
            var why: String?
            for turn in 1... {
                do {
                    guard await ExternalCloud.shared.consent() else { throw ExternalShare.Trouble(text: L("一起看已结束。")) }
                    let share = try await ExternalShare.shared.lend(req)
                    guard self.code == code, switching?.media == m else { return }
                    _ = try await call("PUT", "v1/rooms/\(code)/share", body: ["share": share], timeout: 40)
                    why = nil
                    break
                } catch {
                    why = (error as? ExternalShare.Trouble)?.text ?? ((error as? WatchError) ?? .network).errorDescription
                }
                // 正断着网：过一会儿再来，连上了还不行才算
                guard !connected, turn < 20 else { break }
                try? await Task.sleep(for: .seconds(3))
                guard self.code == code, switching?.media == m else { return }
            }
            guard self.code == code, switching?.media == m else { return }
            if let why {
                switchFailed(why)
            } else {
                switching?.ready = true
                // 断着的话，连上以后再发（见 "welcome"）
                if connected { sendJSON(["t": "media", "media": Self.json(m)]) }
                // 房间一直没换过来：不再等，免得以后的都不听
                try? await Task.sleep(for: .seconds(10))
                if self.code == code, connected, switching?.media == m { switchFailed(WatchError.network.errorDescription ?? "") }
            }
        }
    }

    /// 换季没换成：自己接着看，离开一起看
    private func switchFailed(_ why: String) {
        switching = nil
        leave()
        showNotice(why)
    }

    /// PlayerCoordinator 换上了一个片源（开播、换集、换版本、自动恢复都会走这里）
    func attached(player p: AVPlayer, item: AVPlayerItem, request: PlayRequest) {
        guard phase == .watching else { return }
        if let m = media, request.path != m.path {
            let outside = ExternalPath.isExternal(request.path)
            if let s = request.seriesPath, changesEpisode(request, from: m) {
                // 自己换了一集：告诉大家一起换（大家准备好再一起放）
                let nm = Media(path: request.path, title: wireTitle(request), poster: m.poster, subtitle: request.subtitle,
                               kind: "episode", seriesPath: s, episode: request.episode)
                media = nm
                pendingID = nil
                // 断了很久、自己看自己的：自己接着放，连上以后再说（见 catchUpEpisode）
                state = PlayState(playing: loosened, pos: 0, at: serverNow(), byID: meID, cause: "media", seq: state.seq)
                if outside, !ExternalShare.shared.has(request.path) { relend(request, nm) } else { sendJSON(["t": "media", "media": Self.json(nm)]) }
            } else if wireTitle(request) != m.title || (outside && request.seriesPath != nil) {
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
        cleanStart = false
        waitingSince = nil
        bufferArmed = false
        disturbedAt = nil
        misses = 0
        aim = 0
        relearnUsed = false
        localSeek = false
        planCut = false
        offlineOp = false
        seen = []
        resetDrift()
        loadStartLatency()
        rateNote = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: p, queue: .main) { [weak self] note in
            // 系统停的（切到后台、来电）不是人按的
            let info = note.userInfo?[AVPlayer.rateDidChangeReasonKey]
            let reason = (info as? AVPlayer.RateDidChangeReason)?.rawValue ?? (info as? String)
            let interrupted = reason == AVPlayer.RateDidChangeReason.appBackgrounded.rawValue
                || reason == AVPlayer.RateDidChangeReason.audioSessionInterrupted.rawValue
            // 放不下去了（网络断、出错，系统自己停的）也不是人按的：以前当成「某某 暂停了」发给大家，所有人跟着停
            let system = interrupted || reason == AVPlayer.RateDidChangeReason.setRateFailed.rawValue
            Task { @MainActor in self?.rateChanged(system: system, interrupted: interrupted) }
        }
        controlObs = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.controlChanged() }
        }
        // 等的原因也盯着：按了播放、跳过去以后，播放器先说「在估缓冲」、过一会儿才改口「在等数据」，状态本身没变——
        // 以前只盯状态，这种卡住房间不知道（大家不会停下等，自己好了以后落后一大截）
        reasonObs = p.observe(\.reasonForWaitingToPlay, options: [.new]) { [weak self] _, _ in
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
        // 先停着：片源好了按房间的时间线对齐、到点开播（断了很久的自己放自己的，不停）
        if loosened { wantPlaying = true } else { drivePause(p) }
        WatchOverlay.shared.update()
    }

    /// 在等的时候手机不自动锁屏：加入中、等候室里、房间停着等别人接着放（系统只在片子正在放的时候不锁屏）。
    /// 以前等着等着屏幕黑了，连接跟着断：对方开始了、接着放了，这边不知道，开头没看到。连着 20 分钟就放开，免得忘了关一直耗电
    private func keepAwake() {
        let want = phase == .joining || phase == .lobby || (phase == .watching && !state.playing && !alone)
        guard want != waitingAwake else { return }
        waitingAwake = want
        awakeTask?.cancel()
        awakeTask = nil
        UIApplication.shared.isIdleTimerDisabled = want
        guard want else { return }
        awakeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(20 * 60))
            if !Task.isCancelled { UIApplication.shared.isIdleTimerDisabled = false }
        }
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
        reasonObs = nil
        statusObs = nil
        if let o = jumpObs { NotificationCenter.default.removeObserver(o) }
        jumpObs = nil
        ticker?.invalidate()
        ticker = nil
        localTask?.cancel()
        bufferTask?.cancel()
        if localBuffering { pendingBufferOff = true }
        localBuffering = false
        waitingSince = nil
        bufferArmed = false
        cancelPlan()
        seeksInFlight = 0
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
                if self.phase == .watching {
                    self.leave()
                    // 一起看的时候收到的别的邀请：现在再问
                    WatchInboxStore.shared.sheetClosed()
                }
                WatchOverlay.shared.update()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.inRoom else { return }
                // 回到前台：连接断了马上重连（连着的话重新校几次时）；播放器跟上大家。
                // 被系统停过、回来时已经在放了（锁屏上点了播放、打断结束自己接着放）：当成该放，不当人按的发出去（以前会把大家拉回被打断的位置）
                if self.systemHeld, let p = self.player, p.rate != 0 {
                    self.wantPlaying = true
                    self.resumeRoomIfAlone(p)
                }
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
        // 声音换了地方出（接上 / 摘下耳机、连了蓝牙、隔空播放）
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.routeChanged() }
        }
    }

    /// 声音换了地方出：起步要多久换成这一种的；声音断过一下，放着的话差得多就趁现在对一次（见 align）
    private func routeChanged() {
        guard phase == .watching, player != nil, Self.audioRoute() != startLatRoute else { return }
        loadStartLatency()
        // 之前那个输出上没对上的不算到这一个头上
        misses = 0
        aim = 0
        relearnUsed = false
        disturbedAt = Self.nowMS()
        cleanStart = false
        resetDrift()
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
        return UIApplication.shared.applicationState == .active || offscreenOK
    }

    /// 播放器的速度变了：和这边让它做的一致是自己的回声；不一致才是人按的。
    /// system：系统停的；interrupted：其中锁屏、切走、来电这几种（另一种是出错放不下去，过一会儿自己会恢复）
    private func rateChanged(system: Bool, interrupted: Bool) {
        guard phase == .watching, let p = player else { return }
        let playing = p.rate != 0
        // 一起看时大家都是正常速度：在播放器里选了别的速度，收到通知就改回来（等下一拍再改的话，这一会儿里多走的那一点要一直差着）
        if playing, p.rate != 1 { normalRate(p) }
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
                if interrupted { pauseRoomIfAlone(p) }
            }
            return
        }
        guard armedAt != nil else { return }
        noteLocal(seek: false)
    }

    /// 锁屏、切走、来电把播放器停了，房间里又只有自己：房间也停在这儿（没有别人在看）。以前什么都不说，房间照走——
    /// 回来时跳到半分钟、几分钟以后，离片尾近的直接当成放完了：剧集跳下一集、电影关掉，进度也清掉。
    /// 断着的时候说不了，重新连上时补（见 rejoined）
    private func pauseRoomIfAlone(_ p: AVPlayer) {
        guard alone, connected, state.playing, syncedPath != nil, syncedPath == media?.path else { return }
        let pos = p.currentTime().seconds
        guard pos.isFinite else { return }
        cancelPlan()
        command("pause", pos: pos, playing: false)
        soloPause = state.id
    }

    /// 系统又接着放了（打断结束、在锁屏上按了播放）：房间是因为这边被系统停下才停的，也接着放
    private func resumeRoomIfAlone(_ p: AVPlayer) {
        guard let id = soloPause else { return }
        soloPause = nil
        let pos = p.currentTime().seconds
        guard connected, !state.playing, state.id == id, pos.isFinite else { return }
        command("play", pos: pos, playing: true)
    }

    /// 断着的时候自己接到了下一集，房间里又没有别人：房间跟着换到这一集（以前被拉回上一集）
    private func catchUpEpisode(_ mine: Media, long: Bool) {
        media = mine
        rememberRoom()
        sendJSON(["t": "media", "media": Self.json(mine)])
        stateFresh = false
        guard long, let p = player, p.currentTime().seconds.isFinite else {
            // 刚断一会儿：播放器还停在开头等着，照平常换集那样（准备好了一起放）
            state = PlayState(playing: false, pos: 0, at: serverNow(), byID: meID, cause: "media", seq: state.seq)
            return
        }
        // 断了很久，自己已经在看了：从自己这儿接着
        syncedPath = mine.path
        wantPlaying = p.rate != 0
        command(wantPlaying ? "play" : "pause", pos: p.currentTime().seconds, playing: wantPlaying)
    }

    /// 断过、重新连上了，播放器还开着、片源好着：这边断着时动过的，和房间对一下
    private func rejoined(_ p: AVPlayer, _ r: Rejoin) {
        guard !preparing else { return }
        let before = r.before, unheard = r.unheard
        let playing = p.rate != 0
        // 房间里没有别人，现在这条时间线也不是别人按出来的（还是原来那一条、自己按的，或者服务器自己定的：等够了先放、
        // 人都断着时停在那一刻）：房间跟着自己。别人按了暂停再走的：照房间的来
        let untouched = state.byID == nil || state.seq == before.seq
            || (state.id != nil && (state.id == before.id || state.id == unheard))
        if alone, syncedPath != nil, syncedPath == media?.path, untouched {
            let pos = p.currentTime().seconds
            guard pos.isFinite else { return }
            stateFresh = false
            wantPlaying = playing
            guard playing != state.playing || abs(pos - expected()) > 0.5 else { return }
            command(playing ? "play" : "pause", pos: pos, playing: playing)
            if !playing, systemHeld { soloPause = state.id }
            return
        }
        // 换过片源的（断网时出错恢复过）：播放器放着、停着不是人按的
        guard armedAt != nil, !systemHeld else { return }
        // 断着的时候两边按了一样的（都按了暂停、都按了播放）：不用再说，位置照房间的。
        // 不然下一步 align() 会当成人刚按的，照自己断着时的旧位置发「跳到」，把大家拉走
        guard playing != state.playing else {
            wantPlaying = playing
            return
        }
        // 断着的时候按过播放 / 暂停，或者按的那一下正好丢在断掉的连接里
        let lost = unheard != nil && unheard != state.id && before.byID == meID && before.playing == playing
        guard playing != wantPlaying || lost else { return }
        if r.long {
            // 断了很久，这期间是自己看自己的：不拿来停下大家。自己停着的先停着，按播放就跟上大家；自己放着、大家停着的跟着停
            if !playing { systemHeld = true }
            wantPlaying = playing
        } else {
            // 接下来 align() 当成人按的发出去。位置照房间现在的——以前照自己断着时停的那个旧位置发，所有人被停下、还被拉回几十秒
            offlineOp = true
            wantPlaying = state.playing
        }
    }

    /// 片子的时间跳了：自己让它跳的（落在目标附近）不算；别的是人拖了进度条、按了快进快退
    private func timeJumped() {
        guard phase == .watching, let p = player, armedAt != nil, !preparing else { return }
        let now = Self.nowMS()
        // 刚把速度改回正常（有人在播放器里选了别的速度）：这一下跳变是改速度带出来的，不是人拖了进度条
        if now - lastRateChange < 500 { return }
        let cur = p.currentTime().seconds
        if seeksInFlight > 0 || now < seekGraceUntil {
            guard let t = seekTarget, cur.isFinite, abs(cur - t) > 1.5 else { return }
        }
        // 刚到点开播、还没量过（起步慢的输出要一两秒才真的走起来）：起步带出来的跳变（还在开播的那一格附近）也不是人拖的
        if firedAt != nil {
            guard cur.isFinite, abs(cur - firedPos) > 1.5 else { return }
        }
        // 卡了一下刚接着放、刚按了播放起步，系统也会报一次「时间跳了」，可位置是顺着走的（没被人动过）——不是人拖的。
        // 以前当成拖了进度条：先按住不对齐，再把自己落后的位置当「跳到」发给大家，所有人跟着跳回去
        if cur.isFinite, !movedByHand(cur, playing: p.rate != 0) { return }
        noteLocal(seek: true)
    }

    /// 记下这一拍看到的位置、播放器是不是在放（留最近两拍）
    private func noteSeen(_ pos: Double, playing: Bool, at now: Double) {
        seen.append((pos, now, playing))
        if seen.count > 2 { seen.removeFirst(seen.count - 2) }
    }

    /// 位置是不是被人动过。这一小会儿里播放器在放（或者放过）：比前两拍看到的往回了（0.35 秒以上），或者往前走得比过去的
    /// 时间还多（多出 0.5 秒以上）才算；一直停着的：位置变了就算。还没看到过（刚换上片源）时当成动过
    private func movedByHand(_ cur: Double, playing: Bool) -> Bool {
        guard let s = seen.first else { return true }
        guard playing || seen.contains(where: { $0.moving }) else { return abs(cur - s.pos) > 0.05 }
        let elapsed = (Self.nowMS() - s.at) / 1000
        return cur < s.pos - 0.35 || cur > s.pos + elapsed + 0.5
    }

    /// 人按了什么：马上停止纠正播放器，收一小会儿（拖进度条时系统播放器会先停、连着跳好几下、再放），收齐了一次发出去
    private func noteLocal(seek: Bool) {
        guard canSendLocal else { return }
        holdUntil = max(holdUntil, Self.nowMS() + (seek ? 700 : 400))
        if seek { localSeek = true }
        if planning { planCut = true }
        cancelPlan()
        localTask?.cancel()
        // 停下：等 120 毫秒再看（播放器出错、恢复时自己停的那一下，系统那边会先说是系统停的）；
        // 画中画里、投到电视上等 0.5 秒（关掉画中画、断开投屏时系统会先停一下，那不是暂停给大家看的）
        let wait = seek ? 280 : (offscreenOK ? 500 : 120)
        localTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.flushLocal()
        }
    }

    /// 收齐了：看播放器现在是放是停、在哪儿，和房间不一样就发出去（放 / 停 / 跳），房间的状态先按自己的改
    private func flushLocal(waited: Int = 0) {
        guard canSendLocal, let p = player else {
            holdUntil = 0
            localSeek = false
            planCut = false
            offlineOp = false
            return
        }
        let playing = p.rate != 0
        // 按了播放 / 拖了进度条，播放器还在等数据、没真的走起来：再等一小会儿（最多 0.3 秒）。等它走起来再发，时间线就是从它
        // 真的开始放的那一刻算的，自己正好在线上；以前照按的那一刻算，自己起步慢多少就落后多少，接着要追
        if playing, p.timeControlStatus != .playing, waited < 3 {
            holdUntil = max(holdUntil, Self.nowMS() + 300)
            localTask?.cancel()
            localTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.flushLocal(waited: waited + 1)
            }
            return
        }
        holdUntil = 0
        let sought = localSeek, cut = planCut, offline = offlineOp
        localSeek = false
        planCut = false
        offlineOp = false
        let pos = p.currentTime().seconds
        guard pos.isFinite else { return }
        // 播到片尾自己停下的不算「暂停」（接下来是换下一集或者关掉）
        if !playing, let d = p.currentItem?.duration.seconds, d.isFinite, d > 0, pos >= d - 1 {
            wantPlaying = false
            return
        }
        // 被系统停着（出错恢复、来电、放弃恢复）、现在还停着：不是人按的暂停，不发给大家
        if systemHeld, !playing { return }
        // 播放器一放起来 systemHeld 就清掉了（见 controlChanged），比收齐这一下早：刚清掉的也算。以前没算上——来电只在顶上
        // 出一条（没离开 App）时，挂了电话接着放，大家都被拉回打断的地方
        let wasHeld = systemHeld || (!sought && Self.nowMS() - unheldAt < 1500)
        // 这边正在对齐（播放器是这边停下的，不是人按的暂停）、房间在放的时候拖了进度条：发「跳到」，大家从那儿接着放；
        // 自己下一拍照新的时间线对齐、到点开播。以前照「播放器停着」发了「暂停」——拖一下，所有人都停在那儿
        if !playing, cut, state.playing {
            if sought { command("seek", pos: pos, playing: true) }
            return
        }
        wantPlaying = playing
        systemHeld = false
        let cause: String
        if playing != state.playing {
            cause = playing ? "play" : "pause"
        } else if playing, cut, !sought {
            // 这边正在对齐、还没到点（播放器停着）时按了「播放」：房间本来就在放，不是新的操作——接着对齐。
            // 以前会从对齐到一半的位置放起来，差得多的话还会当成「跳到」发给大家
            startOnTime(p)
            return
        } else if abs(pos - expected()) > (playing ? 0.35 : 0.08) {
            // 被系统停过（来电、画中画里被打断）再按「播放」：这里的位置是被打断时的旧位置，不是人拖的——
            // 不把大家拉回去，自己对齐跟上。以前大家都被拉回被打断的地方
            if wasHeld {
                startOnTime(p)
                return
            }
            // 和刚量到的差差不多：是自己落后 / 超前的那点差（卡过以后还没对齐），不是人拖的
            // （以前可能把自己落后的位置当「跳到」发给大家，所有人一起跳）
            if playing, let ld = lastDrift, Self.nowMS() - ld.at < 1500, abs((pos - expected()) - ld.value) < 0.3 { return }
            cause = "seek"
        } else {
            return
        }
        // 被系统停过、房间也停着时按「播放」：从房间停的地方放（这边还停在被打断时的位置）；断着的时候按的：照房间现在的位置
        let follows = (wasHeld && cause == "play") || (offline && cause != "seek")
        command(cause, pos: follows ? expected() : pos, playing: playing)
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
    }

    private func controlChanged() {
        guard phase == .watching, let p = player else { return }
        switch p.timeControlStatus {
        case .playing:
            // 被系统停过、现在又在放了（打断结束、出错恢复好了）：不再按着，下一拍跟上大家（以前要回到前台才跟）
            if systemHeld, UIApplication.shared.applicationState == .active || offscreenOK {
                systemHeld = false
                unheldAt = Self.nowMS()
                wantPlaying = true
                resumeRoomIfAlone(p)
            }
            bufferTask?.cancel()
            bufferArmed = false
            // 刚等过数据（卡了一下、起步时等了一会儿）：记着——声音反正断过了，落后了就趁现在对一次（见 align）；这一次起步也不拿来学
            var stalled = false
            if let w = waitingSince {
                waitingSince = nil
                if Self.nowMS() - w > 150 {
                    stalled = true
                    disturbedAt = Self.nowMS()
                    cleanStart = false
                    resetDrift()
                }
            }
            if localBuffering {
                localBuffering = false
                // 数据到了：房间在等自己的话，先停在房间停的那一格，再告诉大家「好了」——大家（包括自己）到点一起放
                if !state.playing {
                    drivePause(p)
                    exactSeek(p, to: state.pos)
                }
                sendJSON(["t": "buffer", "on": false])
            }
            // 马上量一次，不等下一拍（最多 0.25 秒）：要跳就趁现在，声音少出来一截
            if stalled, state.playing { align() }
        case .waitingToPlayAtSpecifiedRate:
            guard armedAt != nil else { return }
            // 没在走了（放着放着卡住，或者刚按了播放 / 跳过去、数据还没够）：记下从什么时候起的；之前量的差不算了
            let now = Self.nowMS()
            if waitingSince == nil {
                waitingSince = now
                resetDrift()
            }
            // 确实是在等数据（刚按播放时「在估缓冲」的那一小会儿不算；它改口时这里会再来一次），而且还没在数
            guard p.reasonForWaitingToPlay == .toMinimizeStalls, !bufferArmed else { return }
            bufferArmed = true
            bufferTask?.cancel()
            // 卡住 2.5 秒以上才让大家一起等（以前 0.6 秒：一个人网络一抖，所有人都跟着停一下、再一起跳回来，互相卡顿）；
            // 短的这台自己跟上，别人不受影响。从不走了那一刻算起
            let wait = max(500, 2500 - (now - (waitingSince ?? now)))
            bufferTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(wait)))
                // 房间里只有自己：没有人要等，不用说（好了以后房间跟着自己，见 leadAlone）
                guard let self, !Task.isCancelled, let p = self.player, p.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                      self.state.playing, !self.localBuffering, self.connected, !self.alone else { return }
                let pos = p.currentTime().seconds
                self.localBuffering = true
                // 到点开播以后一直没放起来：算没对上（等数据等晚的）
                if let f = self.firedAt { self.noteMiss(lateBy: (Self.nowMS() - f) / 1000) }
                self.cancelPlan()
                self.setSync(nil)
                self.sendJSON(["t": "buffer", "on": true, "pos": pos.isFinite ? pos : self.expected()])
            }
        case .paused:
            waitingSince = nil
            bufferArmed = false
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

    /// 照房间的时间线摆播放器（收到房间的消息时、每 0.25 秒、自己卡完的那一刻）：该停就停在那一格；该放就对齐、到点开播；
    /// 放着时一律正常速度、只量不动——差得多了才停下对一次，而且挑声音本来就断着、对齐又不用等数据的时候（规则见文件开头）
    private func align() {
        guard phase == .watching, connected, let p = player, let item = p.currentItem, item.status == .readyToPlay,
              attachedPath == media?.path, !PlayerCoordinator.shared.isPreparingStart else { return }
        let now = Self.nowMS()
        // 人正在按（收齐了才发）：不去动播放器
        if now < holdUntil { return }
        if let r = rejoin {
            rejoin = nil
            rejoined(p, r)
        }
        // 在等数据：房间知道了（大家在等）；这边不去停它，数据到了再说。
        // 房间已经在别处放了（有人拖了进度条、等够了大家先放了）：不再等旧位置的数据，直接跟过去
        // （以前要等旧位置下好、放一下才跳过去，跳过去再卡，又让大家等一次）。刚跟过、又卡在新位置的：先等一等这儿的数据
        // （以前每 3 秒多就换一个位置重新下，网络慢的那台一直放不起来）
        if localBuffering {
            let c = p.currentTime().seconds
            if c.isFinite { noteSeen(c, playing: p.rate != 0, at: now) }
            guard state.playing, c.isFinite, abs(c - expected()) > 3,
                  stateFresh || now - lastResync >= resyncCooldown else { return }
            bufferTask?.cancel()
            localBuffering = false
            sendJSON(["t": "buffer", "on": false])
            startOnTime(p)
            return
        }
        let cur = p.currentTime().seconds
        guard cur.isFinite else { return }
        noteSeen(cur, playing: p.rate != 0, at: now)
        if abs(cur - expected()) < 0.5 { syncedPath = media?.path }
        let wasArmed = armedAt != nil
        if !wasArmed { armedAt = now }
        // 播放器的放 / 停和这边让它做的不一样：是人刚按的（通知还在路上）——当人的操作处理，不把它拉回去
        if wasArmed, !preparing, !systemHeld, (p.rate != 0) != wantPlaying, canSendLocal {
            noteLocal(seek: false)
            return
        }
        if !state.playing {
            cancelPlan()
            planCut = false
            stateFresh = false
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
        if (UIApplication.shared.applicationState != .active && !offscreenOK) || systemHeld { return }
        // 房间里只有自己：没有要跟的人，房间跟着自己走
        if leadAlone(p, item, cur: cur, now: now) { return }
        // 房间这一集快放完了：在放的让它自己放到头——放到头才会接下一集、记成看完（以前提前半秒把大家都停住，谁也到不了片尾，
        // 连续剧不会接下一集）。停在了片尾前面的（在后台、被系统停过、落后太多），房间已经过了片尾：照放完处理
        let dur = item.duration.seconds
        if dur.isFinite, dur > 0, expected() >= dur - 0.5 {
            cancelPlan()
            setSync(nil)
            if p.rate == 0 || cur < dur - 2, expected() >= dur + 1 { PlayerCoordinator.shared.partyEpisodeOver() }
            return
        }
        // 正在对齐、等着到点开播。这当中房间的时间线又换了（有人又拖了一下）：照新的重来
        // （以前要等这一次放起来、量到差得远才跟过去）
        if planning {
            if stateFresh { startOnTime(p) }
            return
        }
        // 没在放、或者放早了（房间定的开始时刻还远：到点开播是提前 startLat 按的，这一点不算早）：对齐、到点开播
        if p.rate == 0 || state.at > serverNow() + startLat * 1000 + 120 {
            startOnTime(p)
            return
        }
        wantPlaying = true
        let raw = cur - expected()
        // 房间的时间线刚换过（别人拖了进度条、断线期间有人动过）：差得多就马上跟过去
        if stateFresh {
            stateFresh = false
            if abs(raw) > 0.35 {
                startOnTime(p)
                return
            }
        }
        // 在缓冲、在跳：等它好了再量
        guard p.timeControlStatus == .playing, seeksInFlight == 0 else { return }
        var started = false
        var retryNow = false
        if let f = firedAt {
            // 刚到点开播：等它真的走起来（走出 0.2 秒）再量。有的输出起步很慢（蓝牙音箱、隔空播放要一两秒）：最多等 4 秒
            let moved = cur - firedPos >= 0.2
            if !moved, now - f < 4000 { return }
            firedAt = nil
            started = true
            // 干净的起步（到点、数据够、没卡）：这时的差就是起步早了还是晚了，下次的提前量照这个改
            let relearned = cleanStart && clock.isSynced && moved && learnStartLatency(raw)
            // 这一次对上了没有（差 0.12 秒以内算对上；没对上的见 resyncCooldown）
            if abs(raw) <= 0.12 {
                misses = 0
                aim = 0
                oddStart = nil
                relearnUsed = false
            } else if relearned, !relearnUsed {
                // 刚认出这种输出起步很慢、提前量改了一大截：这一次不算没对上，下面马上照新的再对一次。
                // 对上之前只给这一次：起步时快时慢的输出也会碰巧连着两次差不多，回回都马上重对的话声音断个不停
                relearnUsed = true
                retryNow = true
            } else {
                noteMiss(lateBy: !cleanStart && raw < 0 ? -raw : nil)
            }
        }
        // 一起看时大家都是正常速度：在播放器里选了别的速度就改回来（一般收到速度通知时已经改了，见 rateChanged）
        if p.rate != 1 { normalRate(p) }
        // 量到的差平滑一下（一次量的抖动不当真）
        let d = smoothDrift.map { $0 * 0.7 + raw * 0.3 } ?? raw
        smoothDrift = d
        driftCount += 1
        lastDrift = (d, now)
        setSync(d)
        let off = abs(d)
        if off > 0.25 {
            if overSince == nil { overSince = now }
        } else {
            overSince = nil
        }
        let since = now - lastResync
        let cool = retryNow ? 0 : resyncCooldown
        if off > 4 {
            // 差得很远（卡了很久、大家先放了）：跳过去要等数据也跟
            if since >= cool { startOnTime(p) }
            return
        }
        // 试了好几次都没对上（这种输出起步时快时慢，本来就对不准）：不再为 1 秒以内的差停下重对——每对一次声音都要断一下，
        // 对不上还白断。房间有新的动作（有人按了播放 / 拖了进度条）、换了输出时再对；差得更多（卡过）的照下面的来，一分钟最多一次
        if misses >= Self.giveUpAfter, off < 1, !retryNow { return }
        // 声音刚断过（刚起步、刚卡完、刚换了耳机）：这时候再对一次最不显眼，差 0.12 秒以上就对。
        // 平时差到 0.25 秒以上、连着 1.5 秒都这样才对，8 秒内最多一次
        let justBroke = started || (disturbedAt.map { now - $0 < 600 } ?? false)
        let steady = driftCount >= 6 && (overSince.map { now - $0 >= 1500 } ?? false)
        guard (justBroke && off > 0.12 && since >= cool) || (steady && since >= max(8000, cool)) else { return }
        // 只在对齐不用等数据时才动：要跳去的那一格还没下好的话，跳过去又要卡一下——不如先差着接着放，下好了再对
        if jumpIsCheap(item, cur: cur, drift: d) { startOnTime(p) }
    }

    /// 房间里只有自己：房间的时间线跟着自己走。卡过、出错恢复过以后落在后面的，把时间线挪到自己这儿，不往前跳；
    /// 小的差不管，不为它停下重对。以前照房间的位置追：卡 25 秒就少看 25 秒，离片尾近的还会当成放完了。
    /// 返回 true：这一拍到这儿为止（没在放的返回 false：照挪过的时间线到点开播）
    private func leadAlone(_ p: AVPlayer, _ item: AVPlayerItem, cur: Double, now: Double) -> Bool {
        guard alone, syncedPath != nil, syncedPath == media?.path, !planning, !stateFresh, seeksInFlight == 0 else { return false }
        // 片尾那两秒照常（放到头、接下一集）
        let dur = item.duration.seconds
        if dur.isFinite, dur > 0, cur >= dur - 2 { return false }
        let moving = p.rate != 0
        if moving {
            // 在等数据：等它好了再说
            guard p.timeControlStatus == .playing else { return true }
            // 刚到点开播、还没真的走起来（最多等 4 秒）
            if let f = firedAt {
                if cur - firedPos < 0.2, now - f < 4000 { return true }
                firedAt = nil
                misses = 0
                aim = 0
            }
            wantPlaying = true
        }
        if abs(cur - expected()) > 0.5 {
            command("seek", pos: cur, playing: true)
            resetDrift()
        }
        if moving { setSync(cur - expected()) }
        return moving
    }

    /// 对齐、到点开播：挑一个稍后的服务器时刻（来得及先跳到那一格；房间定好了将来的时刻就用它），先停下精确跳过去，
    /// 数据够了、到点（提前这台设备起步要的那一点点）开播——放起来就在时间线上，不用再追
    private func startOnTime(_ p: AVPlayer) {
        cancelPlan()
        planning = true
        planCut = false
        stateFresh = false
        lastResync = Self.nowMS()
        drivePause(p)
        planSeek(p, gen: planGen, attempt: 0)
    }

    /// 对齐的一步：定下开始的时刻和那一刻该在的位置，跳过去（已经在那儿、或者只在它前面一点就不跳）。
    /// attempt：第几次（跳得慢、等数据错过了时刻就照新的时刻再来，见 landed）
    private func planSeek(_ p: AVPlayer, gen: Int, attempt: Int) {
        guard let item = p.currentItem else {
            planning = false
            return
        }
        var lead = seekLead(attempt)
        let now = serverNow()
        // 留 lead 秒的话，几点开始、那一刻该在哪儿（到点开播是提前 startLat 按的：这段时间也留出来）
        func slot(_ lead: Double) -> (at: Double, pos: Double) {
            let at = max(state.at, now + (lead + startLat) * 1000)
            return (at, max(0, state.pos + (at - state.at) / 1000))
        }
        var plan = slot(lead)
        // 前几次都是等数据等晚了，要去的那一格又还没下好：往前多留一些（跳到更靠后的地方，下好了停着等大家走到）
        if attempt == 0, aim > 0, Self.isLoaded(item, at: plan.pos, margin: 1.5) != true {
            let dur = item.duration.seconds
            let far = slot(lead + aim)
            if !(dur.isFinite && dur > 0) || far.pos < dur - 2 {
                lead += aim
                plan = far
            }
        }
        let startAt = plan.at, target = plan.pos
        let cur = p.currentTime().seconds
        let ahead = cur - target
        if cur.isFinite, ahead > -0.012, ahead <= 1 {
            // 不用跳：已经在那一格上，或者在它前面一点——停着等房间走到这儿再放（往回跳可能要重新下数据）
            landed(p, gen: gen, attempt: attempt, startAt: startAt + max(0, ahead) * 1000, polls: 0)
            return
        }
        let t0 = Self.nowMS()
        // 要去的那一格是不是已经下好了（跳过去不用等网络）；查不到时 nil
        let local = Self.isLoaded(item, at: target, margin: 0.3)
        exactSeek(p, to: target) { [weak self] finished in
            guard let self, gen == self.planGen else { return }
            guard finished, let p = self.player else {
                // 被别的跳转打断了（人正在拖进度条）：这一次作废。先不去动播放器，等人拖完（以前下一拍就接着跳，把人拖的那一下又打断）；
                // 记着播放器是这边停下的——拖完以后发的是「跳到」，不是「暂停」（见 flushLocal）
                self.planning = false
                self.planCut = true
                self.holdUntil = max(self.holdUntil, Self.nowMS() + 1500)
                return
            }
            // 这台设备精确跳一下要多久：记着（下次留够）。只学「跳到已经下好的地方」的那种——要等网络的那种慢没个准，
            // 不算进去（以前算，拖过几次进度条以后每次开播都多等半秒）；那种靠错过了时刻再来一次（见 landed）
            if local != false {
                let took = (Self.nowMS() - t0) / 1000
                self.seekEst = min(0.6, max(0.04, self.seekEst * 0.7 + min(took, 0.6) * 0.3))
            }
            self.landed(p, gen: gen, attempt: attempt, startAt: startAt, polls: 0)
        }
    }

    /// 这一跳留多少时间（秒）：这台设备精确跳一下要多久（量着学的）再加一点余量；第三次起留宽一些
    private func seekLead(_ attempt: Int) -> Double {
        attempt < 2 ? seekEst + 0.06 : seekEst * 1.5 + 0.1
    }

    /// 跳到位了。数据够放、还来得及：定时开播。数据还没够：先停着等一会儿（最多约 0.8 秒）——这时就按「放」的话，
    /// 它什么时候真的放起来说不准，放起来就落后了。因为跳得慢、等数据错过了时刻：照现在的时刻再来一次（最多再来两次）。
    /// polls：在这一格上已经等了几个 80 毫秒
    private func landed(_ p: AVPlayer, gen: Int, attempt: Int, startAt: Double, polls: Int) {
        guard gen == planGen else { return }
        guard let item = p.currentItem else {
            planning = false
            return
        }
        let ready = item.isPlaybackLikelyToKeepUp
        var wait = !ready && polls < 10
        // 过了该按「放」的时刻多久了（毫秒）
        let late = serverNow() - (startAt - startLat * 1000)
        if ready, late > 40, attempt < 2 {
            // 再来一次要去的那一格（房间现在的位置再往前一点）要是还没下好：先停在这儿等它下好再跳（最多再等约 2 秒）。
            // 这时就跳过去又得等网络，只会更晚；下载比播放快，等一会儿就够得着了
            let next = expected() + seekLead(attempt + 1) + startLat
            if polls < 35, Self.isLoaded(item, at: next, margin: 0.5) == false {
                wait = true
            } else {
                planSeek(p, gen: gen, attempt: attempt + 1)
                return
            }
        }
        if wait {
            planTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, !Task.isCancelled, gen == self.planGen, let p = self.player else { return }
                self.landed(p, gen: gen, attempt: attempt, startAt: startAt, polls: polls + 1)
            }
            return
        }
        scheduleStart(gen, at: startAt, attempt: attempt)
    }

    /// 到点开播：用不受计时器合并影响的精确计时（误差在 1 毫秒内）
    private func scheduleStart(_ gen: Int, at startAt: Double, attempt: Int) {
        startTimer?.cancel()
        startTimer = nil
        let delay = (startAt - serverNow()) / 1000 - startLat
        if delay <= 0.002 {
            fireStart(gen, at: startAt, attempt: attempt, timed: false)
            return
        }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.fireStart(gen, at: startAt, attempt: attempt, timed: true) }
        }
        startTimer = t
        t.resume()
    }

    /// 到点了：放。timed：是等计时器等到的（不是早就晚了、直接来的）
    private func fireStart(_ gen: Int, at startAt: Double, attempt: Int, timed: Bool) {
        guard gen == planGen else { return }
        // 离该按「放」还有多久（秒；负的是晚了）
        let remain = (startAt - serverNow()) / 1000 - startLat
        // 等的这一会儿里校时又准了一些，其实还早：再等一下（刚连上的头一两秒会这样）
        if remain > 0.015 {
            scheduleStart(gen, at: startAt, attempt: attempt)
            return
        }
        startTimer?.cancel()
        startTimer = nil
        guard phase == .watching, state.playing, let p = player else {
            planning = false
            return
        }
        // 切到别的 App 了（没开画中画）、被系统停着：不在后台放起来，回来再对齐
        guard UIApplication.shared.applicationState == .active || offscreenOK, !systemHeld else {
            planning = false
            return
        }
        // 计时器晚了很多才响（App 被挂起过、界面卡住了）：那一格早过了，照现在的时刻再对一次（只再来这一次）
        if timed, remain < -0.25, attempt < 3 {
            planSeek(p, gen: gen, attempt: 3)
            return
        }
        planning = false
        let ready = p.currentItem?.isPlaybackLikelyToKeepUp == true
        let pos = p.currentTime().seconds
        firedAt = Self.nowMS()
        firedPos = pos.isFinite ? pos : 0
        // 干净的起步：到点（没晚）、数据够。之后量到的差才拿来学「起步要多久」
        cleanStart = ready && remain > -0.03
        drivePlay(p, immediately: true)
    }

    private func cancelPlan() {
        planGen += 1
        planning = false
        planTask?.cancel()
        planTask = nil
        startTimer?.cancel()
        startTimer = nil
        // 开播以后还没来得及量的那一次不算了；之前量的差也重新量
        firedAt = nil
        cleanStart = false
        resetDrift()
    }

    private func resetDrift() {
        smoothDrift = nil
        driftCount = 0
        overSince = nil
    }

    /// 这一次开播没对上。lag：是等数据等晚的话，晚了多少秒——晚得多（1.5 秒以上）、或者连着两次这样，
    /// 下一次就往前多留一些时间（见 planSeek）
    private func noteMiss(lateBy lag: Double?) {
        misses += 1
        aim = lag.map { misses >= 2 || $0 > 1.5 ? min(6, $0 * 1.3 + 0.3) : 0 } ?? 0
    }

    /// 没对上以后隔多久才再对（毫秒）：头一次没对上马上补一次；再没对上就 8 秒、16 秒、32 秒……最多 1 分钟。
    /// 网络太差、或者这种输出本来就对不准的时候，不来回折腾——每对一次声音都要断一下
    private var resyncCooldown: Double {
        misses <= 1 ? 0 : min(60_000, 8000 * pow(2, Double(min(misses, 8) - 2)))
    }

    /// 连着这么多次开播都没对上：放着时不再为小的差（1 秒以内）停下重对（见 align）
    private static let giveUpAfter = 5

    /// 现在对齐（停下、跳到大家的位置、到点再放）用不用等数据：要跳去的那一格已经下好、后面还有 1.5 秒以上才算不用等。
    /// 只比大家快一点（1 秒以内）时不用跳——停着等大家走到这儿就行，也算
    private func jumpIsCheap(_ item: AVPlayerItem, cur: Double, drift d: Double) -> Bool {
        let target = cur - d + seekEst + 0.06 + startLat
        let ahead = cur - target
        if ahead > -0.012, ahead <= 1 { return true }
        return Self.isLoaded(item, at: target, margin: 1.5) ?? true
    }

    /// 片子的这一格是不是已经下好、后面还连着至少 margin 秒；查不到下好了哪些时 nil
    private static func isLoaded(_ item: AVPlayerItem, at t: Double, margin: Double) -> Bool? {
        let ranges = item.loadedTimeRanges
        if ranges.isEmpty { return nil }
        for v in ranges {
            let r = v.timeRangeValue
            let from = r.start.seconds, to = r.end.seconds
            guard from.isFinite, to.isFinite else { continue }
            if t >= from - 0.05, t + margin <= to { return true }
        }
        return false
    }

    // MARK: 起步要多久

    /// 没量过时先当它要这么久（秒）
    private static let defaultStartLat = 0.04

    /// 起步最慢当它要这么久（秒）
    private static let maxStartLat = 2.5

    /// 声音现在从哪儿出：哪一种（扬声器、耳机、蓝牙、隔空播放…）的哪一个——两副蓝牙耳机起步快慢不一样，分开记
    private static func audioRoute() -> String {
        guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return "none" }
        return out.portType.rawValue + "|" + out.uid
    }

    private static func startLatKey(_ route: String) -> String { "cuven_watch_start_lat_" + route }

    /// 从按「放」到真的放起来要多久，按声音从哪儿出分开记（蓝牙耳机比扬声器慢得多）：换上片源、换了输出时读出这一个的
    private func loadStartLatency() {
        let route = Self.audioRoute()
        startLatRoute = route
        oddStart = nil
        if let v = UserDefaults.standard.object(forKey: Self.startLatKey(route)) as? Double, v.isFinite {
            startLat = min(Self.maxStartLat, max(0, v))
            startLatLearned = true
        } else {
            startLat = Self.defaultStartLat
            startLatLearned = false
        }
    }

    /// 干净的起步之后第一次量到的差（秒；负的是起步晚了）：下次的提前量照这个改，记下来（下次一起看接着用）。
    /// 差得不多（0.4 秒以内）：这个输出第一次量，大半照量到的改；以后每次改一半、一次最多 0.1 秒（一次量的有抖动）。
    /// 差得多：可能只是这一次卡了一下，先记着；连着两次干净的起步都差这么多（两次相差不到四分之一）才信——
    /// 这个输出起步就是这么慢（有的蓝牙音箱、隔空播放要一两秒），照两次的平均改。以前差 0.4 秒以上一律不学，这种输出永远对不上。
    /// 返回 true：这一次改了一大截，马上再对一次才对得上
    private func learnStartLatency(_ raw: Double) -> Bool {
        var next = startLat
        var big = false
        if abs(raw) < 0.4 {
            next += startLatLearned ? max(-0.1, min(0.1, -raw * 0.5)) : -raw * 0.8
            oddStart = nil
        } else if let prev = oddStart, abs(raw - prev) < max(0.12, abs(prev) * 0.25) {
            next -= (raw + prev) / 2
            oddStart = nil
            big = true
        } else {
            oddStart = raw
            return false
        }
        startLat = min(Self.maxStartLat, max(0, next))
        startLatLearned = true
        UserDefaults.standard.set(startLat, forKey: Self.startLatKey(startLatRoute))
        return big
    }

    /// 让播放器放（这边让的：速度通知回来时认得出是自己）。immediately：到点开播用，数据够就不再等缓冲评估，起步时间稳定
    private func drivePlay(_ p: AVPlayer, immediately: Bool = false) {
        wantPlaying = true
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
        if p.rate != 0 { p.pause() }
    }

    /// 放着时把速度改回正常（有人在播放器里选了别的速度）。改速度会带出一下时间跳变：记下时刻，那不是人拖了进度条
    private func normalRate(_ p: AVPlayer) {
        lastRateChange = Self.nowMS()
        if p.defaultRate != 1 { p.defaultRate = 1 }
        p.rate = 1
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
                // 位置是这边换的：之前看到的位置不算了，从这儿重新记
                if finished { self.seen = [(target, Self.nowMS(), self.player.map { $0.rate != 0 } ?? false)] }
                done?(finished)
            }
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
    private func serverNow() -> Double { Self.nowMS() + clock.offset }

    /// 校时：这一次量到的交给 WatchClock；来回时间取最近 5 次的中位数（告诉房间）
    private func clockSample(sent c: Double, rtt: Double, server s: Double) {
        clock.add(sent: c, rtt: rtt, server: s)
        rtts.append(rtt)
        if rtts.count > 5 { rtts.removeFirst(rtts.count - 5) }
        let recent = rtts.sorted()
        rttMS = recent[recent.count / 2]
    }

    /// 两个状态是不是同一条时间线（同样放着 / 停着，同一个时刻该在的位置差不到 20 毫秒）
    private static func sameTimeline(_ a: PlayState, _ b: PlayState, at now: Double) -> Bool {
        guard a.playing == b.playing else { return false }
        func pos(_ s: PlayState) -> Double { s.playing ? s.pos + (now - s.at) / 1000 : s.pos }
        return abs(pos(a) - pos(b)) < 0.02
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
        var r = PlayRequest(path: m.path, name: ExternalShare.shared.name(of: m.path) ?? (m.path as NSString).lastPathComponent, title: displayTitle(m), subtitle: m.subtitle,
                            artwork: m.poster, seriesPath: m.seriesPath, episode: m.episode)
        // 朋友服务器上的：后面几集照房间的清单排
        if ExternalPath.isExternal(m.path) { r.queue = ExternalShare.shared.queue(after: r) }
        return r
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
