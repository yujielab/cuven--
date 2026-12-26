import AVKit
import AVFoundation
import UIKit
import os

/// 播放器状态日志：只记来源类型、状态与进度，不记片名与地址（Debug 构建另写一份进诊断文件，见 Perf）
private let playerLog = Logger(subsystem: "us.cuven.tv", category: "player")

private func plog(_ s: String, error: Bool = false) {
    if error { playerLog.error("\(s, privacy: .public)") } else { playerLog.info("\(s, privacy: .public)") }
    Perf.file("player: " + s)
    // 账户页「播放器诊断」开着：也进画面上那块的「最近事件」（关着时只看一眼缓存的开关）。5 秒一条的进度不进：那块自己显示时间
    if !s.hasPrefix("time ") { PlayerDiagnostics.events.append(s) }
}

/// 一次播放请求。剧集带上后面的几集（queue），播完自动接下一集
struct PlayRequest {
    var path: String
    var name: String
    var title: String
    var subtitle: String? = nil
    var artwork: String? = nil
    var seriesPath: String? = nil
    var episode: Int? = nil
    var queue: [PlayRequest] = []
    /// 一部片分成几个文件的（CD1、CD2）：这是其中一段。放完接着放下一段，进度记在整部上
    var part: FilmPart? = nil
}

struct FilmPart {
    /// 片库里那张卡的路径、文件名
    var film: String
    var name: String
    /// 前面几段、这一段、整部各多长（秒）
    var before: Double
    var length: Double
    var total: Double
}

enum PlayError: LocalizedError {
    /// 这个文件放不了。带着的是服务器给的技术原因：只记进诊断日志，不给人看
    case unsupported(String)
    /// 这个文件已经不在片库里了（服务器回 404 moved）：挪了位置、换了一份，或者删掉了
    case removed
    var errorDescription: String? {
        switch self {
        case .unsupported: return L("此设备不支持这部影片的格式。")
        case .removed: return L("此影片已从片库移除。")
        }
    }
    var detail: String {
        switch self {
        case .unsupported(let m): return m
        case .removed: return "not in the library any more"
        }
    }
}

/// AVPlayerViewController 直接全屏呈现（系统播放器：音轨 / 字幕 / 画中画 / AirPlay / 杜比视界都是系统的）。
/// 点了「播放」就弹出来；从点下去到首帧出来，上面盖着和网页版一样的加载画面（PlayerLoadingOverlay：顶层窗口，用户要求）
final class CuvenPlayerViewController: AVPlayerViewController {
    var onClose: (() -> Void)?
    /// 方向（用户要求）：除了 iPhone 展开，一律横屏、只在左右两个横向之间转（VideoOrientation.swift）
    private lazy var orientation = VideoOrientationLock()
    /// iPhone Duo 半折（横着的折痕）时：上面画面、下面控制面板（用户要求；UI/PlayerTabletop.swift）
    private(set) lazy var tabletop = TabletopPlayerHost()
    /// 视差观影（Head-Coupled Perspective 第 1 步原型，用户要求 2026-12-16；UI/Player/ParallaxPlayer.swift）：
    /// 右边中间的小按钮打开，前置摄像头追踪头部，画面像窗外的景、控件浮在玻璃前面
    private(set) lazy var parallax = ParallaxPlayerHost()
    /// 流畅插帧（Core/FrameInterpolation.swift）：盖在系统画面上、控件下面；半折、画中画时停下
    let interpolation = FrameInterpolationOverlay()
    /// 账户页「播放器诊断」（Core/PlayerDiagnostics.swift）：插帧那一层上面、左上角一小块字；关着时什么都不挂
    let diagnosticsHUD = PlayerDiagnosticsHUD()
    /// 有视频轨却一直解不出画面（只有声音、QuickTime 图标）：画面下面一张小卡片说清楚（PlayerVideoNotice.swift）
    let videoNotice = PlayerVideoNotice()
    /// 与好友一起看：系统控件那一排里、3D 按钮旁边的「一起看」按钮（用户要求做成系统播放控件；WatchPartyViews.swift）
    let watchButton = WatchChromeButton()
    /// 不在一起看时同一格里的「在其他设备上播放」（UI/Player/RemoteChromeButton.swift）
    let remoteButton = RemoteChromeButton()
    /// 「跳过片头」「下一集」：画面右下、系统控件上方（UI/Player/PlayerSkip.swift）
    let skipButton = PlayerSkipChrome()
    /// 半折面板、3D 光学重建接手画面时，耳机和控制中心的播放键由它接着（Core/PlayerRemote.swift）
    private let remote = PlayerRemote()

    override var player: AVPlayer? { didSet { followRemote() } }

    private func followRemote() {
        let m = tabletop.model
        remote.follow(m.player, handedOff: player == nil, title: m.title, subtitle: m.subtitle)
    }

    /// 半折面板上的「锁定屏幕」：锁在按下时的方向，转动设备不跟着转（用户要求）。解开、点「全屏」、合上 / 摊平时回到原来的规则
    private var lockedOrientation: UIInterfaceOrientation? {
        didSet { if lockedOrientation != oldValue { setNeedsUpdateOfSupportedInterfaceOrientations() } }
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if let o = lockedOrientation, let m = Self.mask(o) { return m }
        return orientation.mask
    }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { orientation.preferred }

    private static func mask(_ o: UIInterfaceOrientation) -> UIInterfaceOrientationMask? {
        switch o {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        default: nil
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tabletop.install(in: self) { [weak self] on in
            plog("tabletop \(on ? "on" : "off")")
            self?.interpolation.setSuspended(on)
            self?.diagnosticsHUD.setSuspended(on)
            self?.skipButton.setSuspended(on)
            // 半折面板接手画面时关掉视差（播放器已经交给面板，不还给系统播放器）；收起时按钮回来
            self?.parallax.setBlocked(on)
        }
        parallax.currentPlayer = { [weak self] in self?.tabletop.model.player ?? self?.player }
        parallax.blocked = { [weak self] in self?.tabletop.model.active ?? false }
        parallax.onActiveChange = { [weak self] on in
            guard let self else { return }
            plog("parallax \(on ? "on" : "off")")
            // 插帧、诊断那两层画在系统画面上：视差开着时（系统播放器放开了播放器）停下；半折面板开着时照旧停着
            let suspend = on || self.tabletop.model.active
            self.interpolation.setSuspended(suspend)
            self.diagnosticsHUD.setSuspended(suspend)
            self.skipButton.setSuspended(suspend)
        }
        parallax.install(in: self)
        watchButton.install(in: self)
        remoteButton.install(in: self)
        skipButton.install(in: self)
        parallax.companion = { [weak self] slot, visibility in
            self?.watchButton.place(slot, visibility: visibility)
            self?.remoteButton.place(slot, visibility: visibility)
            self?.skipButton.controls(visibility)
        }
        parallax.companionView = { [weak self] in self?.remoteButton.view ?? self?.watchButton.view }
        if let overlay = contentOverlayView {
            interpolation.install(in: overlay)
            diagnosticsHUD.install(in: overlay)
            videoNotice.install(in: overlay)
        }
        interpolation.player = { [weak self] in self?.tabletop.model.player ?? self?.player }
        diagnosticsHUD.player = { [weak self] in self?.tabletop.model.player ?? self?.player }
        interpolation.gravity = { [weak self] in self?.videoGravity ?? .resizeAspect }
        tabletop.model.onOrientationLock = { [weak self] on in
            guard let self else { return }
            self.lockedOrientation = on ? self.view.window?.windowScene?.effectiveGeometry.interfaceOrientation : nil
            plog("orientation lock \(on ? "on" : "off")")
        }
    }

    /// 片源挂上来：半折时画面交给面板那一层（这一层不接），别的时候照常
    func attach(_ p: AVPlayer) {
        tabletop.model.player = p
        if parallax.active {
            parallax.rebind(p)
        } else if !tabletop.model.active {
            player = p
        }
        followRemote()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        tabletop.keepOnTop()
        watchButton.keepOnTop()
        remoteButton.keepOnTop()
        skipButton.keepOnTop()
        parallax.keepOnTop()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tabletop.model.visible = true
        interpolation.activate()
        diagnosticsHUD.activate()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        orientation.refresh(self, after: coordinator)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        tabletop.model.visible = false
        // 诊断那块：收起、画中画（系统把播放器收起来）时停下、摘掉取帧输出；再弹出来时 viewWillAppear 重新开始
        diagnosticsHUD.shutdown()
        if isBeingDismissed || presentingViewController == nil {
            // 视差开着就收起：摄像头随它的画面层一起停
            parallax.stop(restore: false)
            interpolation.shutdown()
            // 在半折面板、3D 光学重建里关掉的：耳机和控制中心的播放键还回去
            remote.follow(nil, handedOff: false, title: "", subtitle: nil)
            onClose?()
        }
    }

    // iPad 接了键盘：空格暂停 / 播放、← → 快退快进是系统播放器自带的；这里补上关掉播放器的两个键（Esc、⌘W），
    // 按住 ⌘ 时的快捷键面板里也列出来。系统播放器自己挂在 keyCommands 上的快捷键要原样带上（只返回这两个，空格、← → 就没了）；
    // 这两个放前面：同一个键 UIKit 取先匹配到的，Esc 才是关播放器，不是系统的退出全屏
    override var keyCommands: [UIKeyCommand]? {
        let esc = UIKeyCommand(title: L("关闭播放器"), action: #selector(closeFromKeyboard), input: UIKeyCommand.inputEscape)
        let w = UIKeyCommand(title: L("关闭播放器"), action: #selector(closeFromKeyboard), input: "w", modifierFlags: .command)
        esc.wantsPriorityOverSystemBehavior = true
        // 半折时系统播放器放开了播放器（画面交给面板那一层）：它自带的空格、← → 这时什么都不做，交给面板
        guard tabletop.model.active else { return [w, esc] + (super.keyCommands ?? []) }
        let space = UIKeyCommand(title: L("播放 / 暂停"), action: #selector(tabletopTogglePlay), input: " ")
        let back = UIKeyCommand(title: L("后退 10 秒"), action: #selector(tabletopBack), input: UIKeyCommand.inputLeftArrow)
        let forward = UIKeyCommand(title: L("前进 10 秒"), action: #selector(tabletopForward), input: UIKeyCommand.inputRightArrow)
        for c in [space, back, forward] { c.wantsPriorityOverSystemBehavior = true }
        return [w, esc, space, back, forward] + (super.keyCommands ?? [])
    }

    @objc private func tabletopTogglePlay() { tabletop.model.togglePlay() }
    @objc private func tabletopBack() { tabletop.model.skip(-10) }
    @objc private func tabletopForward() { tabletop.model.skip(10) }

    @objc private func closeFromKeyboard() {
        guard presentedViewController == nil, !isBeingDismissed else { return }
        dismiss(animated: true)
    }
}

// 加载画面（PlayerLoadingOverlay）在 UI/PlayerLoading.swift：和网页版一样的极光 + Cuven max + 胶囊进度条 + 提示，顶层窗口

@MainActor
final class PlayerCoordinator: NSObject, AVPlayerViewControllerDelegate {
    static let shared = PlayerCoordinator()

    /// 后台锁定了所有人的 App（MaintenanceLock，数据迁移时）、去一起看的等候室：正在放的先停下——盖在上面的那一页底下，
    /// 声音不能还在放。直播、短剧各有自己的播放器，也停
    func pauseForMaintenance() {
        // 一起看：这是 App 停的，不是人按的暂停，不发给大家
        WatchParty.shared.holdForSystem()
        player?.pause()
        LivePlayback.shared.hush()
        ShortPlayback.shared.hush()
    }
    /// 账户与设置里的「自动播放下一集」
    nonisolated static let autoplayKey = "autoplay_next"
    private var autoplayNext: Bool { UserDefaults.standard.object(forKey: Self.autoplayKey) as? Bool ?? true }

    /// 影片走哪个入口（PassPro.mediaBase() 给的原样）
    private typealias MediaRoute = (base: String, viaPass: Bool)

    /// 一次取到的片源。resolve() 只返回它、不改协调器的状态：赢下来的那一次（loadToken / reloadGen 对得上）在 show() 里才换上
    private struct Source {
        var url: URL
        /// 影片走的入口（mediaBase() 给的原样：出错时按它记坏、换线路）
        var base: String
        var viaPass: Bool
        var isHLS = false
        /// 从本机代理放预先缓存
        var precached = false
        /// 真的经本机代理改过标记的是哪一档（代理没起来时还是原样：报错时不能说「已按增强方式试过」）
        var compatApplied: Compat.Level = .off
        /// info.json 里的视频轨（半折面板的光影、插帧用）
        var video: HLSVideoInfo? = nil
        /// 服务器上的 HLS 主列表（url 可能换成了本机代理的）：倒影光的关键帧从它同一层的 still.mp4 取
        var master: URL? = nil
        /// 外接影片（用户自己加的服务器）；converted：请那台服务器转码的；lan：隔空播放时给电视的、局域网里的地址（AirPlayServer）
        var external = false
        var converted = false
        var lan = false
        /// 有翻成中文的那条字幕（ExternalGloss）
        var glossed = false
    }

    /// 在后台 / 画中画盖在别的 App 上时出的错：回到前台再说
    private enum Pending {
        case alert(title: String, message: String)
        case retry(req: PlayRequest, message: String, position: Double?)
    }

    private var player: AVPlayer?
    private var controller: CuvenPlayerViewController?
    private var current: PlayRequest?
    /// 播到了片尾的那一部（收起时据此问要不要移除预处理数据）
    private var endedPath: String?
    private var timeObserver: Any?
    private var itemObservers: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?
    private var controlObservation: NSKeyValueObservation?
    /// 播放器本身坏了（媒体服务重置以后 status 变 failed）
    private var playerStatusObservation: NSKeyValueObservation?
    /// 现在挂着观察的那个 item（换集时先撤掉：旧的那一集再报什么都不管）
    private weak var observedItem: AVPlayerItem?
    private var pendingSeek: Double?
    private var inPiP = false
    private weak var model: AppModel?
    /// 每次点播放 / 换集加一：片源准备好之前用户关掉了、或者又点了别的，旧的结果作废
    private var loadToken = 0
    /// 起播计时（诊断用）：从点下去算起
    private var tapAt = Date()
    private var startedPlaying = false
    private var lastWaitReason: String?
    /// 正片用掉的流量（账户页「流量概览」的「视频播放」）：每 5 秒看一眼访问日志，换片 / 播完 / 关掉时结清
    private let usage = UsageTap(.video)
    /// 账户页「首选音轨 · 自然」：这一集的原声语种（手上的），和手上的不是 TMDB 给的时候重新问的那一次（和取片源同时开始）
    private var audioOrigin: TrackPrefs.Origin?
    private var originRefresh: Task<TrackPrefs.Origin?, Never>?
    /// 这一集按首选项挑好的字幕和音轨（「可以播了」「开播了」时拿它对一遍，被系统的自动选择改掉了就改回来）
    private var trackPicks: TrackPrefs.Picks?
    /// 看着人有没有在菜单里换音轨、字幕：换了的记给这一部（TrackMemory），也告诉用户自己的服务器
    private let trackWatch = TrackWatch()
    /// 这一集起播前已经因为加速入口出错改走过别的线路（只改一次；之后兼容升级走普通线路）
    private var passFallbackTried = false
    /// 改进兼容性（Compat.swift）：这一集的 HLS 经本机代理改标记再给播放器。设置里选了哪一档就从哪一档开始；
    /// 起播就失败（格式的问题，不是网络错）的，一档一档往上试：原样 → 标准 → 增强 → 这部片另一个规格更低的版本
    private var compatLevel: Compat.Level = .off
    /// 这一次点播放以来已经试过的版本（换版本时不来回换）
    private var versionsTried: Set<String> = []
    /// 这一次点播放以来打不开、换到别处去的（playTwin）
    private var twinsTried: Set<String> = []
    /// 老是卡、量过一次别的线路的那一部（changeLineIfSlow）；刚换了线路，要从头打开
    private var lineTried: String?
    private var lineMoved = false
    /// 这一部已经为网速降过几回（easeOff）
    private var eased = 0
    /// 为网速换到别处那一份的：换到了哪儿、原来放的是哪一份、放到哪儿了。那一份打不开就换回来（backToSlower）
    private var slower: (path: String, back: PlayRequest, at: Double?)?
    /// 换了版本以后从哪一档兼容开始（不再从原样、标准重新试一遍），和接着放的位置（原来那个版本看到哪儿了）
    private var compatFloor: Compat.Level = .off
    private var resumeOverride: Double?
    /// 正在开（或开着）的是哪一个（换上片源之前 current 还是上一个）：一起看跟着换集时不重复开
    private var beganPath: String?
    /// 它是哪一季的第几集；别的设备叫这台跳到的那一处，还没跳到（都是说给遥控的那台听的，见 showing）
    private var beganAs: (series: String?, episode: Int?) = (nil, nil)
    private var remoteSeek: Double?
    /// 已经处理过出错的那个 item（同一个 item 又报 failed 又报播不到头时，不处理两遍）
    private weak var fallbackItem: AVPlayerItem?
    /// 现在这个 item 的片源（show() 时才换上）
    private var source: Source?
    /// 小窗里放着一部、又点了别的：小窗里那一部是哪种、从哪儿来的先留着，点的那部不要了，照旧接着它（cancelLoading）
    private var aside: (path: String, external: Bool, source: Source?, convert: Bool, bypass: Bool, picks: TrackPrefs.Picks?)?

    // MARK: 自动恢复的状态（每一集从头算：begin()）

    /// 正在换片源（恢复、兼容升级、换线路）：同一时间只有一个；reloadGen 对不上的结果作废
    private var reloadTask: Task<Void, Never>?
    private var reloadGen = 0
    /// 从断开到重新放起来（或者人原来停着、新片源停在原处）之间
    private var recovering = false
    private var recoverAttempts = 0
    private var recoverWindowStart: Date?
    private var lastAttemptAt: Date?
    /// 最近一次真的在放的时刻（恢复的次数要隔着真的放过一阵才会按时间从头算）
    private var lastPlayingAt: Date?
    /// 这一轮恢复接上以后是放还是停着（断之前人是不是在看）
    private var recoverWantsPlay = true
    /// 最近一个好的位置（时间回调里记）：播放器坏了取不到当前位置时用
    private var lastGoodTime: Double?
    /// 从什么时候起一直在放（满一分钟恢复的次数从头算）
    private var healthySince: Date?
    /// 人按了暂停的时刻（出错时播放器自己也会停一下：停了 3 秒以上才算人停的）
    private var pausedAt: Date?
    private var lastControl: AVPlayer.TimeControlStatus = .paused
    /// 下一个 show() 的片源准备好以后停着、不自己放（人原来停着）
    private var resumePaused = false
    /// 现在这个 item 准备好以后停着
    private var holdPaused = false
    /// 正在跳到接着放的位置的那个 item（跳的时候播放器是停着的：看门狗照样算在等）
    private var seekingItem: ObjectIdentifier?
    /// 正在放（全屏、半折的面板、画中画都算）
    var isOpen: Bool { current != nil }
    /// 全屏放着的是哪一部（画中画里的、正在收起的不算）：从小组件、通知点的就是它时，播放器留着接着看（RootView.openLink）
    var onScreen: PlayRequest? { inPiP || controller?.isBeingDismissed == true ? nil : current }
    /// 一起看：换上片源后自己的第一次跳转（跳到接着放的位置）还没做完——这时候一起看别去动播放器（两边的跳转会互相打断）
    var isPreparingStart: Bool { pendingSeek != nil || seekingItem != nil }
    /// 在小窗里放着
    var isInPictureInPicture: Bool { inPiP }
    /// 分成几段的片子：点开以后先放的是哪一段、从第几秒（begin 之后 start 里定）
    private var partStart: (path: String, at: Double)?
    /// 外接的剧放到一季最后一集：已经去问过下一季的那一集
    private var seasonAsked: String?
    /// 有视频轨、放了几秒还没有画面：画面下面说一声（PlayerVideoNotice）
    private var videoWatch: Task<Void, Never>?
    /// 本机预先缓存的那份坏了（开播以后解码出错）：这一集剩下的从网上取
    private var bypassPrecache = false
    /// 开播以后解码出错已经重接过一次
    private var formatRetryUsed = false
    /// 正在放（或刚放过）的是外接影片：放不出来不是片库服务的事，不记进遥测
    private var external = false
    /// 外接影片：这一集本机放不了，改请那台服务器转码
    private var serverConvert = false
    /// 外接影片隔空播放（做法见下面「外接影片隔空播放」那一节）
    private struct AirPlay {
        /// 试过不行的设备；断开就忘掉
        var skip: AirPlayServer.Skip?
        /// 用局域网地址挂了几次还没看出结果（电视来取了、只有声音，都算有结果）：三次就先不换了，免得来回换个没完
        var tries = 0
        /// 现在这个局域网地址是什么时候挂上的；从那以后画面去过电视没有
        var since = Date.distantPast
        var onTV = false
        /// 只是电视放不了，才请服务器转码的：回手机上放时还用原来的
        var converting = false
    }
    private var airPlay = AirPlay()
    private var airPlayTask: Task<Void, Never>?
    private var airPlayWatch: Task<Void, Never>?
    private var airPlayObservation: NSKeyValueObservation?
    /// 这一次点播放以来媒体服务重置了几次（再多就不换播放器了）；上一次是什么时候（通知和 item 的错一起来，只处理一次）
    private var mediaResets = 0
    private var lastMediaReset: Date?
    /// 已经停下来问人了（「重试 / 关闭」、出错提示）：在人回答之前不再自动恢复
    private var gaveUp = false
    /// 看门狗：在等却一点没往前走（watch）
    private var watchdog: Task<Void, Never>?
    /// 正在量线路、找别的一份：上方那一小条写着网络较慢（tellSlow）
    private var slowTold = false
    /// 刚换了一份放：开播以后再说一遍（加载画面可能一闪就没了）
    private var movedNotice: String?
    /// 看门狗看到的「从什么时候起没往前走」（播放器诊断那块显示；不在等时是 nil）
    private var diagStuckSince: Date?
    /// 开播以后卡顿（缓冲见底）的时刻、放到了第几秒、自己服务器上的一共收了多少：2 分钟里卡 3 次就看看有没有更快的线路
    private var stalls: [(at: Date, media: Double, got: Int64?)] = []
    /// 这个 item 的时间最近一次跳过的时刻（人拖了进度条、跳到接着放的位置）：紧跟着的等待是在等新位置的数据，不算卡顿
    private var lastTimeJump: Date?
    private var lastReroute: Date?
    /// 片库的影片：这一部换过几回线路（最多两回，免得换过去又换回来）；这一次点播放已经为网速换过小一点的一份
    private var reroutes = 0
    private var shrunk = false
    /// 为网速换过来的是哪一份、本来放的是哪一份：关掉时进度记回本来那一份名下，网好了照原来的放
    private var shrunkFrom: (now: String, path: String, name: String)?
    /// 换线路已经准备好、当时正放得好好的（缓冲够）：先不换，下次再卡时换（换的那一下也是一次卡顿）
    private var pendingReroute: (source: Source, at: Date)?
    /// 继续观看先开播、分集列表晚一点回来：片源还没挂上时先记着后面几集，挂上时补上
    private var lateQueue: (path: String, queue: [PlayRequest])?
    /// 这一次播放已经问到签名的那个文件：自动恢复、换线路、换兼容档再取片源时直接用（同一个文件的 HLS 路径是固定的）
    private var signedPath: String?
    /// 下一集在上一集最后一分钟里提前问好的（签名、入口、资料）：自动接下一集时不用再等这几个来回
    private struct NextPrefetch {
        let path: String
        let at: Date
        let route: MediaRoute
        let master: URL
        let status: Int
        let info: HLSInfo?
    }
    private var nextPrefetch: NextPrefetch?
    private var prefetchTask: Task<Void, Never>?
    /// 这一集已经试着为哪一集预取过（失败了也不在每一拍重试）
    private var prefetchTried: String?
    /// 掉帧（解码跟不上：画面停在一帧、声音照走）：上次看到的访问日志最后一条（第几条、累计掉了几帧），换了 item 从头算
    private var dropSeen = (event: -1, frames: 0)
    /// 2 分钟内一次掉 24 帧以上的时刻
    private var dropBursts: [Date] = []
    /// 这一次点播放已经因为掉帧换过版本（只换一次）
    private var dropSwitchUsed = false
    private var appObservers: [NSObjectProtocol] = []
    private var whenActive: (pending: Pending, gen: Int)?
    /// 每次点播放加一：上一部留下、还没弹的提示对不上就不弹了
    private var closeGen = 0
    /// 第几次点的播放，说给遥控它的那台听（showing）：自己接下一集、换一份片源、换成顶替它的那个文件，都还是这一次。
    /// 每次打开 App 从一个随便的数起：重开以后放的别的片子，不会被当成上回那一次
    private var turnNumber = Int.random(in: 1...900_000_000)

    // 用的时候再算：换了界面语言跟着变
    private static var unstable: String { L("网络不稳定，正在重新连接…") }
    private static var offline: String { L("未接入互联网，连接后会自动继续") }
    private static var lighter: String { L("正在切换到更流畅的版本…") }

    func play(_ req: PlayRequest, model: AppModel) {
        self.model = model
        if DemoData.enabled { alert(L("无法播放"), L("演示模式下无法播放影片。")); return }
        installAppObservers()
        versionsTried = []
        twinsTried = []
        slower = nil
        lineTried = nil
        dropSwitchUsed = false
        shrunk = false
        compatFloor = .off
        resumeOverride = nil
        mediaResets = 0
        // 上一部出错留下、还没弹的提示不弹了（又点了新的）
        closeGen += 1
        turnNumber += 1
        closingAlert = nil
        whenActive = nil
        // 点了「播放」是一个动作、不是一个结果：轻触一下（HIG Playing haptics）；调用的地方不要再自己震
        Haptics.light()
        // 直播的小窗、短剧还在出声的先停：两边是各自的播放器，系统不会替我们停
        LivePlayback.shared.hush()
        ShortPlayback.shared.hush()
        // 播放器诊断的「最近事件」从这一部算起
        PlayerDiagnostics.events.clear()
        plog("tap")
        PlayerLoadingOverlay.shared.onClose = { [weak self] in self?.cancelLoading() }
        // 遥测：开始播放。外接影片不是片库服务放的，不算
        if !ExternalPath.isExternal(req.path) {
            Telemetry.shared.count(.play)
            Telemetry.shared.event("play", req.path)
        }
        presentPlayer(req)
        begin(req, tapped: true)
        // 片子自带的图形字幕：边放边在后台认成文字传上去，下次播放（任何设备）字幕菜单里就有。正在放的这部先做
        PGSText.kick(path: req.path, playing: true)
    }

    /// 加载画面上点了关闭：收起加载画面和播放器（播放器收起时走 closedByUser）
    private func cancelLoading() {
        plog("cancelled while loading")
        // 遥测：等了 8 秒以上还没放出来、自己关掉的，也记一次放不出来（以前只有弹了错误提示的才报）。手机自己没网的不算
        if !startedPlaying, !external, Date().timeIntervalSince(tapAt) > 8, NetworkAuto.shared.currentPath?.online != false {
            Telemetry.shared.count(.error)
            Telemetry.shared.event("error", "加载太久，没等到就关掉了")
        }
        PlayerLoadingOverlay.shared.hide()
        if let vc = controller, vc.presentingViewController != nil, !inPiP {
            vc.dismiss(animated: true)
        } else if inPiP {
            // 画中画开着：正在准备的这一部不要了（以前过几秒照样放起来）。小窗里还是原来那一部：停着，按得动
            loadToken += 1
            stopRecovery()
            if let item = player?.currentItem, let cur = current {
                // 又是另一次播放了：遥控刚才那一部的，管不到小窗里这一部
                if beganPath != cur.path { turnNumber += 1 }
                (beganPath, beganAs) = (cur.path, (cur.seriesPath, cur.episode))
                startedPlaying = true
                trackPicks = nil                     // 音轨、字幕照人选的，不再对一遍
                TrackMemory.shared.begin(trackKeys(cur))
                // 点的那一部开头时都清掉了：断线怎么接、换的音轨字幕记不记、「跳过片头」，照小窗里这一部的来
                if let k = aside, k.path == cur.path {
                    (external, source, serverConvert, bypassPrecache) = (k.external, k.source, k.convert, k.bypass)
                    if let p = k.picks { trackWatch.follow(item, p) }
                }
                if let p = player { PlayerSkip.shared.follow(p, item: item, path: cur.path) }
                observe(item)
            }
        } else {
            closedByUser()
        }
    }

    /// 开始准备一集（新点的，或者播完接着的下一集）
    private func begin(_ req: PlayRequest, tapped: Bool = false) {
        tapAt = Date()
        if inPiP, let cur = current, player?.currentItem != nil {
            // 连着点了几部：留着的还是小窗里那一部的
            if aside?.path != cur.path { aside = (cur.path, external, source, serverConvert, bypassPrecache, trackPicks) }
        } else {
            aside = nil
        }
        beganPath = req.path
        beganAs = (req.seriesPath, req.episode)
        remoteSeek = nil
        endedPath = nil
        startedPlaying = false
        lastWaitReason = nil
        loadToken += 1
        let token = loadToken
        // 上一集（或者出错的那个版本）的恢复、看门狗、观察都撤掉：它再报什么都不管
        trackWatch.stop(flush: true)
        stopRecovery()
        detachItem()
        // 换集、换片（「下一集」、继续观看、推荐、一起看换集）：旧的那一集先停——以前加载新的这几秒里旧的还在出声，进度也一直往后记。
        // 一起看：这不是人按的暂停，不发给大家
        if let p = player, p.currentItem != nil, p.rate != 0 {
            WatchParty.shared.holdForSystem()
            p.pause()
        }
        PlayerSkip.shared.clear()
        pendingReroute = nil
        movedNotice = nil
        signedPath = nil
        prefetchTried = nil
        gaveUp = false
        recoverAttempts = 0
        recoverWindowStart = nil
        lastAttemptAt = nil
        lastPlayingAt = nil
        lastGoodTime = nil
        healthySince = nil
        pausedAt = nil
        resumePaused = false
        holdPaused = false
        bypassPrecache = false
        formatRetryUsed = false
        external = ExternalPath.isExternal(req.path)
        ExternalPlayback.shared.turn(to: req.path)
        serverConvert = false
        airPlay.converting = false
        stalls = []
        eased = 0
        lastReroute = nil
        reroutes = 0
        source = nil
        passFallbackTried = false
        compatLevel = max(Compat.level, compatFloor)
        audioOrigin = nil
        originRefresh = nil
        TrackMemory.shared.begin(trackKeys(req))
        if TrackPrefs.audio == .natural, let model {
            // 外接影片的资料按路径记（文件名可能重）
            let name = external ? req.part?.film ?? req.path : req.name
            let o = model.audioOrigin(name: name, seriesPath: req.seriesPath)
            audioOrigin = o.origin
            if !o.settled {
                originRefresh = Task { await model.refreshAudioOrigin(name: name, seriesPath: req.seriesPath) }
            }
        }
        // 加载画面盖上（播完接下一集也盖：同一个样子）。画中画里自己接下一集不盖：人正在用 App 的别的页
        if tapped || !inPiP { PlayerLoadingOverlay.shared.show(title: coverTitle(req)) }
        // 半折时的控制面板：片名、「下一集」、下面那块（简介 / InSight / 继续观看 / 推荐）跟着换
        controller?.tabletop.show(req)
        controller?.interpolation.prepare(name: req.name)
        configurePanel(req)
        Task { await start(req, token: token) }
    }

    /// 亲手选过的音轨、字幕记在谁名下：TMDB 编号（几季、几个版本算一部），没有的按路径。预告片、花絮不记
    private func trackKeys(_ req: PlayRequest) -> [String] {
        guard !ExternalMore.shared.isExtra(req.path) else { return [] }
        if let sp = req.seriesPath {
            let show = ExternalPath.tv(sp).map { ExternalPath.show($0.server, $0.show) } ?? sp
            guard let m = model, let s = m.season(path: sp), let id = AppModel.showID(s, meta: m.seriesMetas[s.path]) else { return [show] }
            return ["tv\(id)", show]
        }
        let path = req.part?.film ?? req.path
        guard let m = model, let v = m.video(path: path), let id = m.meta(v)?.id, id > 0 else { return [path] }
        return ["m\(id)", path]
    }

    /// 半折面板下面那块的内容和按钮（PlayerPanelData）：简介、演员、继续观看、推荐；剧集的分集标题和简介晚一点补上
    private func configurePanel(_ asked: PlayRequest) {
        // 分成几段的：简介、推荐都是整部的
        var req = asked
        if let p = asked.part { req.path = p.film; req.name = p.name }
        guard let vm = controller?.tabletop.model, let model else { return }
        let info = PlayerPanelData.info(for: req, model: model)
        vm.info = info
        vm.continueItems = PlayerPanelData.continueItems(excluding: req, model: model)
        vm.recommendations = PlayerPanelData.recommendations(for: req, model: model)
        vm.watchlisted = Set(model.watchlist.items.map(\.key))
        vm.deckTab = .continueWatching
        let route = PlayerPanelData.route(for: req, model: model)
        vm.onGoToShow = { [weak self, weak model] in
            guard let route else { return }
            self?.goToShow(route, model: model)
        }
        vm.onPlayItem = { [weak self, weak model] item in
            guard let self, let model, let e = model.playback.entry(item.id) else { return }
            plog("panel continue watching")
            self.resume(e, model: model)
        }
        vm.onOpenRecommendation = { [weak self, weak model] item in
            guard let self, let model, let v = model.video(path: item.id) else { return }
            plog("panel recommendation")
            self.play(PlayRequest(path: v.path, name: v.name, title: model.title(v), artwork: model.backgroundArtString(v)),
                      model: model)
        }
        vm.onToggleWatchlist = { [weak model, weak vm] item in
            guard let model, let key = item.watchKey else { return }
            model.watchlist.toggle(key, kind: .movie)
            vm?.watchlisted = Set(model.watchlist.items.map(\.key))
        }
        let token = loadToken
        Task { [weak self, weak model] in
            guard let model, let better = await PlayerPanelData.refine(info, for: req, model: model) else { return }
            guard let self, self.loadToken == token else { return }
            self.controller?.tabletop.model.info = better
        }
    }

    /// 「前往节目」：收起播放器，推进这一部的详情页
    private func goToShow(_ route: Route, model: AppModel?) {
        plog("go to show")
        if let vc = controller, vc.presentingViewController != nil {
            vc.dismiss(animated: true) { model?.openRequest = route }
        } else {
            model?.openRequest = route
        }
    }

    /// 接着放「继续观看」里的一部（主页那一排、半折面板下面那块都用）：剧集接着放这一集，后面的几集排进队列
    func resume(_ e: WatchEntry, model: AppModel) {
        // 存下来的片名是中文（见 saveProgress）：播放器里给人看的按现在的界面语言现算
        let title = model.displayTitle(e)
        if let sp = e.seriesPath, ExternalPath.isExternal(sp) || model.series.contains(where: { $0.path == sp }) {
            // 先开播（点了马上有反应），后面几集在后台排上——以前要等分集列表回来才开播，慢网时点了几秒没反应，人会再点一次
            play(PlayRequest(path: e.path, name: e.name, title: title, subtitle: e.subtitle, artwork: e.artwork,
                             seriesPath: sp, episode: e.episode), model: model)
            Task { [weak self] in
                let files = (try? await APIClient.shared.episodes(seriesPath: sp)) ?? []
                let sorted = files.sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }
                // 外接的：同一集有几个版本时，服务器两处给的编号不一样，按路径找不到就按集号找
                guard let idx = sorted.firstIndex(where: { $0.path == e.path }) ?? sorted.firstIndex(where: { $0.isExternal && $0.label == nil && $0.ep != nil && $0.ep == e.episode }) else { return }
                let queue = sorted[(idx + 1)...].map { f in
                    PlayRequest(path: f.path, name: f.name, title: title,
                                subtitle: f.text, artwork: e.artwork,
                                seriesPath: sp, episode: f.ep)
                }
                self?.attachQueue(Array(queue), to: e.path)
            }
        } else {
            play(PlayRequest(path: e.path, name: e.name, title: title, subtitle: e.subtitle, artwork: e.artwork), model: model)
        }
    }

    /// 这会儿听不听别的设备叫它放。正一起看着、出着错的提示时不听；整屏锁着（MaintenanceLock）时也不听：片子会在底下出声
    var isSummonable: Bool {
        !MaintenanceLock.shared.isUp && !WatchParty.shared.inRoom && !gaveUp && whenActive == nil && !(UIApplication.topViewController() is UIAlertController)
    }

    /// 自己的另一台设备叫这台放（DeviceLink、ExternalStore+Summon）。caller：那台叫什么，不知道名字的给空的；
    /// nil：人就在这台上点的（「在此设备上继续」），加载画面照平常的样子
    func summoned(_ e: WatchEntry, model: AppModel, by caller: String? = nil) {
        guard isSummonable else { return }
        plog("asked to play by another device")
        resume(e, model: model)
        if let caller { PlayerLoadingOverlay.shared.called(by: caller) }
        // 手上放着的就是这一部：换上之前会把现在的位置再记一遍，盖掉叫它去的那一处。分成几段的由 spread 定
        if beganPath == e.path, !ExternalStore.shared.isSplit(e.path) { resumeOverride = e.position }
    }

    /// 正放着（正要放）的是什么、到哪儿了：自己的另一台设备当遥控器时问的（DeviceLink）
    struct Showing: Equatable {
        var path: String
        var series: String?
        var episode: Int?
        var at = 0.0
        var length: Double?
        var isPaused = false, isStarting = false, isFailed = false
        /// 分成几段的其中一段
        var isPart = false
        /// 第几次点的播放（turnNumber）
        var turn = 0
    }

    var showing: Showing? {
        guard let path = beganPath else { return nil }
        // 片源还没挂上时，手上的还是上一部；放起来以后换成了规格低一点的那个文件，还是这一部
        let r = startedPlaying || current?.path == path ? current : nil
        var s = Showing(path: path, series: r?.seriesPath ?? beganAs.series, episode: r?.episode ?? beganAs.episode, turn: turnNumber)
        s.isPart = r?.part != nil || partStart?.path == path
        s.isFailed = gaveUp
        s.isStarting = !startedPlaying && !gaveUp
        s.at = max(0, remoteSeek ?? (r == nil ? resumeOverride ?? model?.playback.resumePosition(path) : capturePosition()) ?? 0)
        guard r != nil, let p = player, let item = p.currentItem else { return s }
        s.isPaused = startedPlaying && (recovering ? !recoverWantsPlay : p.timeControlStatus == .paused)
        let length = item.duration.seconds
        s.length = length.isFinite && length > 0 ? length : nil
        return s
    }

    /// 播放器里能不能有「在其他设备上播放」：自己有别的设备开着，正放着的这一部送得过去。一起看时没有
    var canSendAway: Bool {
        guard startedPlaying, !inPiP, !gaveUp, !WatchParty.shared.inRoom, !DeviceLink.shared.devices.isEmpty, let req = current, req.part == nil else { return false }
        return DeviceLink.shared.carries(req.path)
    }

    /// 换到自己的另一台上接着看：先收起这里的（位置照平常记下），再从底下那一页升起挑设备的弹层，那台从这一秒起
    func sendAway() {
        guard canSendAway, var req = current, let vc = controller, vc.presentingViewController != nil else { return }
        // 这里网慢换了小一点的一份：送过去的是本来那一份，那台的网不一定慢；收起时进度也记回了它名下
        if let f = shrunkFrom, f.now == req.path { (req.path, req.name) = (f.path, f.name) }
        let sent = req
        plog("send to another device")
        let at = capturePosition(), title = coverTitle(sent)
        vc.dismiss(animated: true) { [weak self] in
            ExternalRemoteHost.show(sent.path, title: title, series: sent.seriesPath, episode: sent.episode, from: at) {
                if let self, let model = self.model { self.play(sent, model: model) }
            }
        }
    }

    /// 自己的另一台设备当遥控器：只认那台服务器上的、正在放（正要放）的这一部
    func obey(_ o: EmbyClient.RemoteOrder, from server: String) {
        guard let path = beganPath, ExternalPath.server(of: path) == server else { return }
        carry(o, path)
    }

    /// 同一个账户的另一台 Cuven Max（DeviceLink）。turn：说的是哪一次播放，这台已经换了别的看就不听
    func obey(_ o: EmbyClient.RemoteOrder, turn: Int) {
        guard let path = beganPath, turn == turnNumber else { return }
        carry(o, path)
    }

    /// 片源还没挂上时手上的是上一部，正在重新接时手上的那个马上要换掉：都不去动它，记下来等接上了照办
    private func carry(_ o: EmbyClient.RemoteOrder, _ path: String) {
        guard !MaintenanceLock.shared.isUp, !WatchParty.shared.inRoom, let p = player, !gaveUp else { return }
        plog("remote: \(o)")
        let attached = observedItem != nil && (startedPlaying || current?.path == path), fresh = attached && p.currentItem?.status == .unknown
        func go(_ on: Bool) {
            // 还没开播的不停：加载画面要等真的放起来才收
            guard startedPlaying else { return }
            if recovering { recoverWantsPlay = on }
            if fresh { holdPaused = !on }
            guard attached else { return }
            // 有要跳到的位置的，好了自己会跳过去再放
            if !on { p.pause() } else if pendingSeek == nil { p.play() }
        }
        switch o {
        case .pause: go(false)
        case .resume: go(true)
        case .toggle: go(recovering ? !recoverWantsPlay : p.timeControlStatus == .paused)
        case .seek(let t):
            // 分成几段的，服务器上一段是一个条目：说的就是这一段里的第几秒。还没定下从哪一段放起的不管
            if !attached, current?.path != path, ExternalStore.shared.isSplit(path) { return }
            if !attached || recovering && reloadTask != nil { resumeOverride = t }
            guard attached else { return }
            if fresh { pendingSeek = t; return }
            remoteSeek = t
            p.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
                Task { @MainActor [weak self] in
                    if self?.remoteSeek == t { self?.remoteSeek = nil }
                    if done { self?.saveProgress() }
                }
            }
        case .stop:
            // 小窗里放着别的、正在打开这一部：这一部不要了。已经挂上、只是还没放起来的，留在小窗里停着
            if inPiP, !startedPlaying {
                cancelLoading()
                holdPaused = true
                return p.pause()
            }
            guard let vc = controller, vc.presentingViewController != nil else { return p.pause() }
            guard vc.isBeingPresented else { return vc.dismiss(animated: true) }
            // 正弹出来的这半秒里收，系统当没听见：弹好了再收
            let turn = turnNumber
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                if let self, self.turnNumber == turn, let path = self.beganPath { self.carry(.stop, path) }
            }
        }
    }

    /// 后来才拿到的后面几集（继续观看先开播、分集列表晚一点回来）：还在放这一集就排上（半折面板的「下一集」跟着出来）；
    /// 片源还没挂上就先记着，挂上时补
    private func attachQueue(_ queue: [PlayRequest], to path: String) {
        guard !queue.isEmpty, beganPath == path else { return }
        if var cur = current, cur.path == path {
            guard cur.queue.isEmpty else { return }
            cur.queue = queue
            current = cur
            // 只改「下一集」那两项（tabletop.show 会把片源的 HDR 判断改回按文件名猜的）
            controller?.tabletop.model.hasNext = true
            controller?.tabletop.model.nextLabel = queue.first.map { L10n.t($0.subtitle) ?? $0.title }
            PlayerSkip.shared.check()                // 片尾那颗：「跳过片尾」换成「下一集」
        } else {
            lateQueue = (path, queue)
        }
    }

    private func start(_ asked: PlayRequest, token: Int) async {
        let req = await spread(asked)
        guard token == loadToken else { return }
        if asked.part == nil, req.part != nil {
            beganPath = req.path
            controller?.tabletop.show(req)
        }
        do {
            let s = try await resolve(req, usePrecache: !bypassPrecache)
            guard token == loadToken, controller != nil || inPiP else { plog("source ready after close, dropped"); return }
            show(s, req)
        } catch {
            guard token == loadToken else { return }
            resolveFailed(error, req: req)
        }
    }

    /// 外接影片分成几个文件的（CD1、CD2）：换成该放的那一段，后面几段排进队列。看到一半的从那一段的那一秒接着。
    /// 一起看不拆：别人那边不知道有几段
    private func spread(_ req: PlayRequest) async -> PlayRequest {
        guard external, req.part == nil, req.seriesPath == nil, req.queue.isEmpty, WatchParty.shared.phase != .watching,
              let all = await ExternalStore.shared.parts(of: req.path) else { return req }
        let each = all.parts.map { p in
            var r = req
            r.path = p.path
            r.name = p.path == req.path ? req.name : p.name
            r.part = FilmPart(film: req.path, name: req.name, before: p.before, length: p.length, total: all.total)
            return r
        }
        let from = all.place(model?.playback.resumePosition(req.path) ?? 0)
        guard each.indices.contains(from.index) else { return req }
        var out = each[from.index]
        out.queue = Array(each[(from.index + 1)...])
        partStart = (out.path, from.at)
        plog("film in \(each.count) parts, starting with part \(from.index + 1)")
        return out
    }

    /// 从哪儿接着放
    private func startPosition(_ req: PlayRequest) -> Double? {
        guard req.part != nil else { return model?.playback.resumePosition(req.path) }
        return partStart.flatMap { $0.path == req.path && $0.at > 1 ? $0.at : nil }
    }

    /// 取片源失败：Worker 明说这个文件转不了才报「格式不受支持」；网络的问题（签名没取到、断网）走恢复——等网、换线路再试
    private func resolveFailed(_ error: Error, req: PlayRequest) {
        if alertIfPermanent(error, req) { return }
        plog("resolve failed: \(Self.code(error))", error: true)
        // 刚换过网络的先等一等，多半自己就好了
        if error as? ExternalError == .unreachable, !NetworkAuto.shared.justChanged,
           playTwin(req, error, otherwise: { [weak self] in self?.resolveFailed(error, req: req) }) { return }
        // 家里的服务器没开、不在同一个网络：等了十几秒才知道连不上，再自动试四次就是好几分钟。直接问要不要重试
        if external, error as? ExternalError == .unreachable, Date().timeIntervalSince(tapAt) > 12,
           NetworkAuto.shared.currentPath?.online != false {
            giveUp(req, error: error)
            return
        }
        recover("resolve failed", error: error, request: req)
    }

    private static func code(_ error: Error) -> String { (error as? ExternalError)?.code ?? PlayerErrorText.code(error) }

    /// 重试也没用的：Worker 明说这个文件转不了、不在片库里了（PlayError）、签名接口明说不行（4xx，超时和限流除外）。关掉播放器说一声
    private func alertIfPermanent(_ error: Error, _ req: PlayRequest) -> Bool {
        if backToSlower(req) { return true }
        if let e = error as? PlayError {
            plog("resolve failed: \(e.detail)", error: true)
            if case .removed = e { replace(req); return true }
            closeThenAlert(L("无法播放"), e.errorDescription ?? L("此设备不支持这部影片的格式。"))
            return true
        }
        if let e = error as? APIError, case .http(let code, _) = e, (400..<500).contains(code), code != 408, code != 429 {
            plog("resolve failed: sign \(code)", error: true)
            closeThenAlert(L("无法播放"), e.errorDescription ?? L("服务暂时不可用。请稍后再试。"))
            return true
        }
        if let e = error as? ExternalError, e.isFinal {
            plog("resolve failed: \(e.code)", error: true)
            if playTwin(req, error, otherwise: { [weak self] in _ = self?.alertIfPermanent(error, req) }) { return true }
            closeThenAlert(L("无法播放"), e.playbackMessage)
            return true
        }
        return false
    }

    /// 自己服务器上的这一份还没开播就打不开（连不上、文件没了、没有能放的、格式放不了），别处还有同一部的（片库、别的服务器，都是早就知道的）：
    /// 从同一个位置接着放那一份，加载画面上说一句。服务器不让放的不换。一次最多换两处；otherwise：没换成，照原来的办
    private func playTwin(_ req: PlayRequest, _ error: Error?, otherwise: @escaping @MainActor () -> Void) -> Bool {
        guard external, !startedPlaying, req.part == nil, WatchParty.shared.phase != .watching, ExternalTwin.helps(error), twinsTried.count < 2, !twinsTried.contains(req.path),
              NetworkAuto.shared.currentPath?.online != false, ExternalStore.shared.hasTwin(req.path, series: req.seriesPath, error) else { return false }
        twinsTried.insert(req.path)
        let token = loadToken, position = resumeOverride ?? startPosition(req), tried = twinsTried
        plog("looking for the same title elsewhere")
        Task { @MainActor [weak self] in
            let got = await ExternalStore.shared.twin(of: req.path, name: req.name, series: req.seriesPath, episode: req.episode, error, tried: tried)
            guard let self, token == self.loadToken, self.controller != nil || self.inPiP else { return }
            guard let found = got else { return otherwise() }
            self.turn(to: found, from: req, at: position)
        }
        return true
    }

    /// 从同一个位置接着放别处的那一份（剧集连着后面几集），加载画面上说一句
    private func turn(to found: ExternalTwin.Found, from req: PlayRequest, at position: Double?) {
        plog("playing the same title from another place")
        func turned(_ path: String, _ name: String, _ episode: Int?, _ text: String?) -> PlayRequest {
            PlayRequest(path: path, name: name, title: req.title, subtitle: text, artwork: req.artwork, seriesPath: found.twin.series, episode: episode)
        }
        var next = turned(found.twin.path, found.twin.name, found.twin.episode, req.subtitle)
        next.queue = found.rest.map { turned($0.path, $0.name, $0.ep, $0.text) }
        let place = DetailVersionMenu.source(of: next.path, among: [req.path, next.path])
        resumeOverride = position
        begin(next)
        let text = L("已改从「\(place)」播放")
        PlayerLoadingOverlay.shared.setNotice(text)
        movedNotice = text
    }

    /// 为网速换过来的这一份还没开播就打不开（那台服务器这会儿没开）：原来那一份只是卡，放得了，从那一秒接着放它，不停在出错上
    private func backToSlower(_ req: PlayRequest) -> Bool {
        guard let b = slower, b.path == req.path, beganPath == req.path, !startedPlaying, controller != nil || inPiP, NetworkAuto.shared.currentPath?.online != false else { return false }
        plog("the lighter copy can't be opened, back to the one before")
        slower = nil
        twinsTried.insert(req.path)
        resumeOverride = resumeOverride ?? b.at
        begin(b.back)
        // 还能请服务器压一回，不再找别处的
        eased = 1
        return true
    }

    /// 要放的文件不在片库里了：重取片库，换成了哪一份就接着放哪一份，位置照旧；真没有了说一声
    private func replace(_ req: PlayRequest) {
        let token = loadToken, position = resumeOverride ?? model?.playback.resumePosition(req.path)
        Task { [weak self] in
            let now = await self?.model?.replaced(req)
            guard let self, token == self.loadToken, let model = self.model else { return }
            guard let now else {
                self.closeThenAlert(L("无法播放"), PlayError.removed.errorDescription ?? "")
                return
            }
            plog("playing the file that replaced it")
            let turn = self.turnNumber
            self.play(now, model: model)
            (self.resumeOverride, self.turnNumber) = (position, turn)
        }
    }

    /// 片源：后端给了 HLS（MKV 实时重封装）就走 HLS —— 先看 info.json：Worker 明说转不了（415 / 422，带原因）才报格式不支持；
    /// 没问到、限流、5xx 这些让播放器自己试（出错了走恢复）。其余走直链（MP4 / MOV 带 safari=1）。
    /// route：指定走哪个入口（恢复时换线路）；nil 照常问 PassPro。usePrecache：false 时不从本机预先缓存放（本机那份坏了一段）。
    /// 只返回片源，不改协调器的状态（赢下来的那一次在 show() 里换上）
    private func resolve(_ req: PlayRequest, route forced: MediaRoute? = nil, usePrecache: Bool = true) async throws -> Source {
        if ExternalPath.isExternal(req.path) { return try await externalSource(req) }
        let t0 = Date()
        let isMKV = req.name.lowercased().hasSuffix(".mkv")
        // 断网、这部片下载过（或缓存过）：直接从本机放存好的，不问服务器（以前要先签名、问资料，断网时等 90 秒再报「无法播放」）
        if usePrecache, NetworkAuto.shared.currentPath?.online == false, let s = await offlineSource(req) { return s }
        // 下一集在上一集片尾提前问好了：直接用（自动接下一集时少等签名、入口、资料这几个来回）
        if forced == nil, let pf = nextPrefetch, pf.path == req.path, Date().timeIntervalSince(pf.at) < 300 {
            nextPrefetch = nil
            if (200..<300).contains(pf.status), pf.info?.ok != false {
                plog("source from prefetch")
                signedPath = req.path
                PlayerLoadingOverlay.shared.stage(.source)
                PlayerLoadingOverlay.shared.stage(.meta)
                return await hlsSource(req, master: pf.master, route: pf.route, video: pf.info?.video, usePrecache: usePrecache)
            }
        }
        // 入口和签名同时问（以前先等签名再问入口：冷启动多一个来回，入口要先测一下时最多多等 2.5 秒）
        let routeTask: Task<MediaRoute, Never>? = forced == nil ? Task { await PassPro.shared.mediaBase() } : nil
        var sign: StreamSign?
        // 同一次播放里再取片源（自动恢复、换线路、换兼容档）：用刚才问到的签名，少等一个来回、少一次请求
        if signedPath == req.path, let cached = APIClient.shared.cachedSign(path: req.path) {
            sign = cached
        } else {
            do {
                sign = try await APIClient.shared.streamSign(path: req.path)
                signedPath = req.path
            } catch {
                plog("sign failed in \(Perf.ms(since: t0)) ms: \(PlayerErrorText.code(error))", error: true)
                // MKV 没有签名就拿不到 HLS：这是网络的问题（断网、超时、Worker 一时出错），交给恢复——不说「格式不受支持」。
                // 下载过（或缓存过）的：先从本机放存好的
                if isMKV {
                    routeTask?.cancel()
                    if usePrecache, let s = await offlineSource(req) { return s }
                    throw error
                }
            }
        }
        // Cuven Pass Pro：影片走优选出来的入口（是普通线路就是普通线路）；签名、资料照旧直连 Worker
        var route: MediaRoute
        if let forced {
            route = forced
        } else if let routeTask {
            route = await routeTask.value
        } else {
            route = await PassPro.shared.mediaBase()
        }
        if sign != nil { plog("sign ok in \(Perf.ms(since: t0)) ms\(route.viaPass ? ", via pass pro" : "")") }
        PlayerLoadingOverlay.shared.stage(.source)
        if let hls = sign?.hls, !hls.isEmpty, var master = URL(string: route.base + hls) {
            var r = await fetchInfo(master)
            // 经加速入口没问到 Worker 的回答（入口自己报的错、超时）：这个入口记坏（PassPro 马上换次优的），改走普通线路再问一次
            if route.viaPass, !(200..<300).contains(r.status), r.info?.error == nil,
               NetworkAuto.shared.currentPath?.online != false, let direct = URL(string: APIClient.base + hls) {
                plog("info.json via pass pro \(r.status), asking the direct route")
                // 刚换过网络（Wi‑Fi ↔ 蜂窝）30 秒内：多半是换网那一下的错，不把入口记坏（不然最快的入口 10 分钟不能用）
                if !NetworkAuto.shared.justChanged { PassPro.shared.markDown(base: route.base) }
                route = (base: APIClient.base, viaPass: false)
                master = direct
                r = await fetchInfo(master)
            }
            PlayerLoadingOverlay.shared.stage(.meta)
            if (200..<300).contains(r.status) && r.info?.ok != false {
                return await hlsSource(req, master: master, route: route, video: r.info?.video, usePrecache: usePrecache)
            }
            // 片库里已经没有这个文件了：不是网络的问题，不重试、不怪加速入口（以前试四次再说「网络连接不稳定」）。整部下载好的照放
            if r.status == 404, r.info?.error == "moved" {
                if usePrecache, let it = Precache.shared.item(path: req.path), it.isFull, it.phase == .done, let s = await offlineSource(req) { return s }
                throw PlayError.removed
            }
            // Worker 明说这个文件转不了（JSON 带原因，415 / 422）：才是格式不受支持
            if r.status == 415 || r.status == 422, r.info?.error != nil {
                throw PlayError.unsupported(r.info?.error ?? "这个文件转不了 HLS（HTTP \(r.status)）")
            }
            // 断网：下载过（或缓存过）的从本机放；没有就交给恢复等网回来
            if r.status == 0, NetworkAuto.shared.currentPath?.online == false {
                if usePrecache, let s = await offlineSource(req) { return s }
                throw URLError(.notConnectedToInternet)
            }
            // 没问到（网络抖动）、限流、签名过期、5xx……：MKV 让播放器自己试，出错了走恢复
            if isMKV { return await hlsSource(req, master: master, route: route, video: r.info?.video, usePrecache: usePrecache) }
        }
        // 签名取到了、服务器却没给 HLS：这个 MKV 真的放不了
        if isMKV { throw PlayError.unsupported("服务器没有为这个 MKV 提供 HLS，iPhone 无法直接播放 MKV") }
        plog("source direct")
        let url = APIClient.shared.streamURL(path: req.path, name: req.name, sign: sign, base: route.base)
        return Source(url: url, base: route.base, viaPass: route.viaPass)
    }

    /// 外接影片：从用户自己的服务器读，经本机代理放（External/ExternalPlayback.swift）。不签名、不问片库服务、不走加速线路
    private func externalSource(_ req: PlayRequest) async throws -> Source {
        ExternalPlayback.shared.onSound = { [weak self] in self?.chooseSound($0, $1) }
        ExternalPlayback.shared.onEnded = { [weak self] path, why in
            // 已经换到下一部了的，不为上一部关掉
            guard let self, self.current?.path == path, self.beganPath == path else { return }
            plog("ended by the server's owner")
            self.closeThenAlert(L("无法继续播放"), why.playbackMessage)
        }
        // 「文件」里的影片还在 iCloud 上：加载画面上说一声，下完了自己放
        ExternalPlayback.shared.onFetching = { [weak self] path, on in
            // 头一次打开时片源还没挂上，current 还是上一部（或者没有）
            guard let self, self.beganPath == path, PlayerLoadingOverlay.shared.isShowing else { return }
            PlayerLoadingOverlay.shared.setNotice(on ? L("正在下载到此设备…") : nil)
        }
        // 第二次恢复起从头重开：连接坏了、地址过期了都在这里换掉。没有网、手上还有往前多读着的：重开就全没了，用原来的
        // 放着放着出了门、换了网络的，原来那条线路多半不通了：头一次就重开
        let reserved = ExternalPlayback.shared.hasReserve(req.path), kept = NetworkAuto.shared.currentPath?.online == false && reserved
        let moved = recoverAttempts > 0 && !reserved && ExternalPlayback.shared.hasMoved(req.path)
        let r = try await ExternalPlayback.shared.open(req.path, name: req.name, convert: serverConvert, fresh: recoverAttempts > 1 && !kept || moved || lineMoved, local: !bypassPrecache)
        PlayerLoadingOverlay.shared.stage(.source)
        plog("source external\(r.local ? ", downloaded" : "")\(r.converted ? ", converted by the server" : r.isHLS ? ", repackaged" : "")")
        var s = Source(url: r.url, base: APIClient.base, viaPass: false, isHLS: r.isHLS, video: r.video)
        s.external = true
        s.precached = r.local
        s.converted = r.converted
        s.glossed = r.glossed
        // 刚才在这条线路上卡过，一打开就请服务器压小了的：起播要等它转，画面也低一档，说一声
        if PlayerLoadingOverlay.shared.isShowing, beganPath == req.path, ExternalPlayback.shared.isEased(req.path) { PlayerLoadingOverlay.shared.setNotice(Self.lighter) }
        // 取的这会儿关掉了的（beganPath 没了）：不开那个监听
        if beganPath == req.path, wantsLAN(now: false), let u = await AirPlayServer.shared.start()?.url(r.url) {
            // 在隔空播放：电视自己来取，给它局域网里的地址。解码的是电视，「改进兼容性」（只在本机）用不上
            plog("source on the local network for airplay")
            s.url = u
            s.lan = true
        } else if r.isHLS, !r.converted {
            let c = await compatible(r.url)
            s.url = c.url
            s.compatApplied = c.applied
        }
        PlayerLoadingOverlay.shared.stage(.meta)
        return s
    }

    /// 外接影片，服务器转码的那一份里只有一条声音：人在菜单里选了别的，重新要一份带那条的，从现在的位置接上
    private func chooseSound(_ path: String, _ sound: Int) {
        Task { @MainActor [weak self] in
            // 系统开播时会先按手机的语言挑一下，马上被改回来（TrackPrefs.reassert）：定下来了再看
            try? await Task.sleep(for: .seconds(0.8))
            guard let self, let req = self.current, req.path == path, self.reloadTask == nil, !self.gaveUp, let item = self.player?.currentItem,
                  let g = try? await item.asset.loadMediaSelectionGroup(for: .audible), let o = item.currentMediaSelection.selectedMediaOption(in: g), o != g.defaultOption,
                  self.reloadTask == nil, self.player?.currentItem === item else { return }
            plog("another soundtrack, asking the server again")
            WatchParty.shared.holdForSystem()
            self.reloadGen += 1
            let gen = self.reloadGen
            self.reloadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    guard await ExternalPlayback.shared.choose(path, sound: sound, at: self.capturePosition() ?? self.pendingSeek ?? 0), gen == self.reloadGen else {
                        if gen == self.reloadGen { self.reloadEnded() }
                        return
                    }
                    let ns = try await self.resolve(req)
                    guard gen == self.reloadGen else { return }
                    self.reloadTask = nil
                    guard self.controller != nil || self.inPiP else { return }
                    self.resumeOverride = self.capturePosition() ?? self.pendingSeek
                    self.resumePaused = self.recovering ? !self.recoverWantsPlay : self.pausedAt != nil
                    self.show(ns, req)
                } catch {
                    guard gen == self.reloadGen else { return }
                    plog("no other soundtrack: \(Self.code(error))")
                    self.reloadEnded()
                }
            }
        }
    }

    /// 断网时：下载过（或预先缓存过）的从本机代理放存好的（主列表、分段都在本机；本机没有的字幕给空的）
    private func offlineSource(_ req: PlayRequest) async -> Source? {
        guard let local = await Precache.shared.offlinePlaybackURL(path: req.path) else { return nil }
        plog("source precache (offline)")
        var s = Source(url: local, base: APIClient.base, viaPass: false, isHLS: true)
        s.precached = true
        let c = await compatible(local)
        s.url = c.url
        s.compatApplied = c.applied
        return s
    }

    /// HLS 的 info.json（和主列表同一个目录）：能不能放、视频轨的格式
    private func fetchInfo(_ master: URL) async -> (status: Int, info: HLSInfo?) {
        let url = master.deletingLastPathComponent().appendingPathComponent("info.json")
        let t1 = Date()
        let r = await APIClient.shared.hlsInfo(url)
        // 视频格式也记下（编码、动态范围、尺寸、杜比视界档位；不含片名与地址）：放不了的时候知道是哪种格式
        plog("source hls, info.json \(r.status) in \(Perf.ms(since: t1)) ms\(r.info?.video.map { " (\($0.summary))" } ?? "")")
        return r
    }

    /// HLS 片源：有预先缓存就从本机代理放；「改进兼容性」开着再换成本机代理改过标记的那一份
    private func hlsSource(_ req: PlayRequest, master: URL, route: MediaRoute, video: HLSVideoInfo?, usePrecache: Bool) async -> Source {
        var s = Source(url: master, base: route.base, viaPass: route.viaPass, isHLS: true, video: video, master: master)
        // 两种语言并成的那条也列出来（s.master 不带：旁边的 info.json、still.mp4 都从它推）
        var url = ExternalDuet.asking(master)
        if usePrecache, let local = await precached(req, master) {
            url = local
            s.precached = true
        }
        let c = await compatible(url)
        s.url = c.url
        s.compatApplied = c.applied
        return s
    }

    /// 这部片有弱网预先缓存（详情页「预先画面质量处理」）：从本机代理放——下好的从本机出、没有的边取边存，并接着往后缓存
    private func precached(_ req: PlayRequest, _ master: URL) async -> URL? {
        guard let local = await Precache.shared.playbackURL(path: req.path, upstreamMaster: master) else { return nil }
        plog("source precache")
        return local
    }

    /// HLS 主列表：「改进兼容性」开着就换成本机代理改过标记的那一份（Compat.swift）
    private func compatible(_ master: URL) async -> (url: URL, applied: Compat.Level) {
        let level = compatLevel
        guard level != .off else { return (master, .off) }
        guard let u = await PrecacheServer.shared.compatURL(master: master, enhanced: level == .enhanced) else {
            plog("compat proxy unavailable, playing as-is")
            return (master, .off)
        }
        plog("source compat \(level.rawValue)")
        return (u, level)
    }

    /// 点了就弹：系统播放器先出来（加载封面在上面），片源准备好再挂上
    private func presentPlayer(_ req: PlayRequest) {
        if controller?.presentingViewController != nil || inPiP { return }
        PlaybackAudio.open("movie")
        let p = player ?? AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = true
        p.allowsExternalPlayback = true
        player = p
        observePlayer(p)
        let vc = CuvenPlayerViewController()
        vc.player = p
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = true
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.exitsFullScreenWhenPlaybackEnds = false
        vc.delegate = self
        vc.modalPresentationStyle = .fullScreen
        vc.onClose = { [weak self] in self?.closedByUser() }
        vc.diagnosticsHUD.diagState = { [weak self] in self?.diagState() ?? PlayerDiagState() }
        // 视差观影的人像抠图（画面破框、对焦）不碰杜比视界 / HDR 的片子（和诊断里同一个判断：片源信息、文件名）
        vc.parallax.hdrHint = { [weak self] in
            guard let s = self?.diagState() else { return false }
            return s.dolbyVision || s.hdr
        }
        vc.tabletop.model.player = p
        vc.tabletop.model.onNext = { [weak self] in self?.playNext() }
        PlayerSkip.shared.after = { [weak self] in
            guard let next = self?.current?.queue.first else { return .nothing }
            return next.part == nil ? .episode : .part
        }
        PlayerSkip.shared.onNext = { [weak self] in self?.nextFromCredits() }
        trackWatch.isBusy = { [weak self] in self.map { $0.recovering || $0.reloadTask != nil || $0.gaveUp } ?? true || WatchParty.shared.inRoom }
        trackWatch.onNow = { [weak self] audio, subtitle in
            guard let self, self.external, let req = self.current else { return }
            ExternalPlayback.shared.tracks(req.path, audio: audio, subtitle: subtitle)
        }
        controller = vc
        plog("present")
        NotificationCenter.default.post(name: .cuvenPlayerPresented, object: nil)
        UIApplication.topViewController()?.present(vc, animated: true)
    }

    private func show(_ s: Source, _ req: PlayRequest) {
        // 同一集换片源（自动恢复、换线路、换兼容档…）：记下人现在选着的字幕 / 音轨，新的片源照旧（以前每次都回到首选项）
        let keepItem = startedPlaying && current?.path == req.path ? player?.currentItem : nil
        let keepSelection = keepItem?.currentMediaSelection
        let keepAsset = keepItem?.asset
        // 继续观看先开播、后面几集晚到的：补上
        var req = req
        if req.queue.isEmpty, let lq = lateQueue, lq.path == req.path { req.queue = lq.queue }
        lateQueue = nil
        pendingReroute = nil
        aside = nil
        saveProgress()
        if current?.path != req.path { giveBack() }
        detachItem()
        videoWatch?.cancel()
        controller?.videoNotice.hide()
        current = req
        source = s
        // 半折面板的光影：HDR / 杜比视界的片子不取画面的帧（见 VideoFrameProcessor）；插帧也看它
        if let v = s.video {
            controller?.tabletop.updateRange(from: v)
            controller?.interpolation.setInfo(v)
        }
        // 倒影光的关键帧（HDR / 杜比视界也跟着画面）：HLS 从服务器上的主列表那一层取，直链就是这个地址；
        // 本机代理放的直链（不会有）、本机文件不取
        let keyframes: LightingKeyframes.Source?
        if s.isHLS {
            keyframes = s.master.map { LightingKeyframes.Source.hls(master: $0) }
        } else if s.external || s.url.host == "127.0.0.1" || s.url.isFileURL {
            keyframes = nil
        } else {
            keyframes = LightingKeyframes.Source.file(s.url)
        }
        controller?.tabletop.model.keyframeSource = keyframes

        // 接着放：叫播放器一上来就读断点那一段（ExternalReel.url；片库的由 Stream v25.50 写进主列表），不先把开头下一遍。
        // 跳过去还是照旧在准备好以后做，落在同一处。预先缓存的、改过兼容标记的，主列表不是这两处出的，不带。
        // 服务器转码的由 ExternalRelay 写进去：它就从那儿转起，不先转一遍开头
        let from = s.isHLS && !(s.precached && !s.external) && s.compatApplied == .off
            ? resumeOverride ?? WatchParty.shared.startPoint(for: req)?.pos ?? startPosition(req) : nil
        let url = ExternalReel.url(s.url, from: from)
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.externalMetadata = metadata(req)
        // 账户页「网络速度」：往前缓冲多少秒（80% → 90 秒，至少 60 秒）。改了从下一个片源起生效；放稳了再多存一些（deepen）。
        // 从本机代理放（预先缓存）：缓冲交给系统——下好的那截从本机读，不费流量
        let proxied = url.host == "127.0.0.1"
        item.preferredForwardBufferDuration = s.precached ? 0 : NetworkSpeed.ahead()
        // 边放边翻字幕的：播放器要过的那一段改不了了，让它晚些来要，等得到定稿。片子照样往前存着（ExternalAhead），断一会儿网不怕；
        // 手机快满了存不了的，照平常那样自己多存
        if s.glossed, !s.converted, !s.precached, TrackPrefs.subtitle != .off, ExternalAhead.free() >= ExternalAhead.rules.floor { item.preferredForwardBufferDuration = 25 }
        // 账户页「首选音轨 / 首选字幕」：和播放器读播放列表同时进行，通常赶在首帧之前挑好并选上（「自动」也选：
        // 字幕打开服务器标成默认的那条、音轨是片源默认的那条，不交给系统按手机语言挑；TrackPrefs.swift）。
        // 「自然」带上这一集的原声语种
        let origin = audioOrigin, refresh = originRefresh
        let chosen = TrackMemory.shared.current, server = s.external ? ExternalPlayback.shared.remembered(req.path) : nil
        let picks = TrackPrefs.Picks()
        trackPicks = picks
        trackWatch.follow(item, picks)
        Task { @MainActor in
            let keep = await TrackPrefs.keep(selection: keepSelection, asset: keepAsset)
            await TrackPrefs.apply(to: item, picks: picks, origin: origin, refresh: refresh, keep: keep, chosen: chosen, server: server)
            plog("tracks: \(picks.summary)\(keep != nil ? " (kept)" : "")")
        }

        if player == nil || (controller?.presentingViewController == nil && !inPiP) {
            presentPlayer(req)                       // 兜底：没弹出来（比如当时找不到能弹的页面）就现在弹
            controller?.tabletop.show(req)
            controller?.interpolation.prepare(name: req.name)
            configurePanel(req)
        }
        guard let p = player else { return }
        // 本机代理的地址只在这台手机上有效：这时不投屏到别的设备（AirPlay 那头取不到 127.0.0.1）。能投的等下面新的挂上了再放开
        if proxied { p.allowsExternalPlayback = false }
        // 接着外接显示器（镜像）时画面照旧在本机放（系统默认就是这样；兼容开着时走本机代理，上面已经关了隔空播放）
        p.usesExternalPlaybackWhileExternalScreenIsActive = false
        // 接着放的位置：换了版本、自动恢复时是断的那一刻（直接从播放器取的，不经「继续观看」的 30 秒 / 95% 过滤）
        // 一起看：新开的这一集从房间的位置开始，大家还在准备时先停着（WatchParty.startPoint；自动恢复、换版本照上面的位置）
        let party = resumeOverride == nil ? WatchParty.shared.startPoint(for: req) : nil
        pendingSeek = resumeOverride ?? party?.pos ?? startPosition(req)
        resumeOverride = nil
        savedAt = pendingSeek.map { (req.path, $0) }
        // 自动恢复前人是停着的：新片源准备好就停在原处，不自己放
        holdPaused = resumePaused || (party?.hold ?? false)
        resumePaused = false
        usage.flush(item, reports: !s.external)      // 旧片源最后那一截先结清。外接影片不经片库服务，用掉的流量只记在本机
        // 掉帧从这个 item 起重新算（新的解码管线）
        dropSeen = (event: -1, frames: 0)
        dropBursts = []
        // 要跳到接着放的位置、或者要停着：先停下，免得新片源从头先放一下
        if pendingSeek != nil || holdPaused { p.pause() }
        p.replaceCurrentItem(with: item)
        // 先放开的话，电视会先去取旧的那个地址
        if !proxied { p.allowsExternalPlayback = true }
        observe(item)
        controller?.attach(p)
        PlayerLoadingOverlay.shared.stage(.data)
        plog("attach after \(Perf.ms(since: tapAt)) ms\(s.viaPass ? ", via pass pro" : "")\(s.precached ? ", precache" : "")")
        if pendingSeek == nil && !holdPaused { p.play() }
        watch(item)
        if s.lan { watchAirPlay(item) } else { AirPlayServer.shared.close() }
        // 取片源的这会儿声音可能换了地方：对一遍
        if s.external { airPlayChanged() }
        // 一起看：盯着这个播放器（同步、换集告诉大家）
        WatchParty.shared.attached(player: p, item: item, request: req)
        PlayerSkip.shared.follow(p, item: item, path: req.path)
    }

    private func coverTitle(_ req: PlayRequest) -> String {
        guard let s = req.subtitle, !s.isEmpty else { return req.title }
        return "\(req.title) · \(L10n.t(s))"
    }

    private func metadata(_ req: PlayRequest) -> [AVMetadataItem] {
        func item(_ id: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let m = AVMutableMetadataItem()
            m.identifier = id
            m.value = value as NSString
            m.extendedLanguageTag = "und"
            return m
        }
        var out = [item(.commonIdentifierTitle, req.title)]
        if let s = req.subtitle, !s.isEmpty { out.append(item(.iTunesMetadataTrackSubTitle, L10n.t(s))) }
        return out
    }

    /// 播放器级别：真正开播（首帧）收起加载封面；等待的原因记进诊断；播放器本身坏了（媒体服务重置）换一个
    private func observePlayer(_ p: AVPlayer) {
        controlObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] pl, _ in
            Task { @MainActor [weak self] in self?.controlChanged(pl) }
        }
        playerStatusObservation = p.observe(\.status, options: [.new]) { [weak self] pl, _ in
            Task { @MainActor [weak self] in self?.playerStatusChanged(pl) }
        }
        airPlayObservation = p.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] pl, _ in
            Task { @MainActor [weak self] in self?.externalPlaybackChanged(pl) }
        }
        if timeObserver == nil {
            timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.tick() }
            }
        }
    }

    /// 时间回调（放着时 5 秒一次）：存进度、记流量；记下最近一个好的位置；好好地放满一分钟，恢复的次数从头算
    private func tick() {
        saveProgress()
        meterUsage()
        guard let p = player, let item = p.currentItem, item === observedItem, item.status == .readyToPlay, pendingSeek == nil else { return }
        let t = p.currentTime().seconds
        if t.isFinite, t > 0.5 { lastGoodTime = t }
        deepen(item)
        // 停着、在等的时候也读一下：基数跟着走，接着放以后不把这段算进来
        let dropped = droppedFrames(item)
        guard p.timeControlStatus == .playing else { return }
        lastPlayingAt = Date()
        // 遥测：又好好放了一段（时间回调 5 秒一次）
        Telemetry.shared.count(.playSeconds, by: 5)
        // 连续剧放到最后一分钟：下一集的签名、入口、资料先问好（自动接下一集时少等几个来回；本来接下一集时也要问这几次）
        let dur = item.duration.seconds
        if let next = current?.queue.first, autoplayNext || next.part != nil, prefetchTried != next.path, prefetchTask == nil, asks(next.path),
           // 片尾常常有一两分钟：人在片尾开头就点「下一集」时，也已经备好了
           dur.isFinite, dur > 0, t.isFinite, dur - t < min(150, dur / 4) {
            prefetchNext(next)
        }
        // 外接的剧放到这一季最后几分钟：看看后面还有没有一季
        if autoplayNext, external, let cur = current, let sp = cur.seriesPath, cur.queue.isEmpty, seasonAsked != cur.path, asks(cur.path),
           dur.isFinite, dur > 0, t.isFinite, dur - t < 240, WatchParty.shared.phase != .watching {
            seasonAsked = cur.path
            queueNextSeason(after: sp, cur)
        }
        if let h = healthySince, Date().timeIntervalSince(h) >= 60, recoverAttempts > 0 {
            recoverAttempts = 0
            recoverWindowStart = nil
            plog("playing fine for a minute, recovery budget reset")
        }
        if dropped >= 12 { noteDrops(dropped, player: p) }
    }

    /// 片库影片没有另外存着的那一截（ExternalAhead 只管自己服务器上的）：放稳了多存一些，断一会儿网也看不出来。
    /// 停了、卡了、跳了位置、换到计费的网，放回原来的：找着看的、马上要关的，多下的都是白下。没有网时不动它
    private func deepen(_ item: AVPlayerItem) {
        guard let s = source, !s.external, !s.precached, let net = NetworkAuto.shared.currentPath, net.online else { return }
        let now = Date(), playing = healthySince.map { now.timeIntervalSince($0) } ?? 0, still = lastTimeJump.map { now.timeIntervalSince($0) } ?? playing
        let want = NetworkSpeed.ahead(steady: min(playing, still), thrifty: net.metered || net.constrained)
        guard item.preferredForwardBufferDuration != want else { return }
        item.preferredForwardBufferDuration = want
        plog("buffering \(Int(want)) s ahead")
    }

    /// 这会儿问得到吗：没有网、靠手上存着的在放时先不问（问过一回就不再问了），网回来再说。「文件」里的文件夹不用网
    private func asks(_ path: String) -> Bool {
        NetworkAuto.shared.currentPath?.online != false || ExternalStore.shared.isInFolder(path)
    }

    /// 这一季放完了，服务器上还有下一季的：把它排在后面（从第一集起）
    private func queueNextSeason(after series: String, _ cur: PlayRequest) {
        guard let next = ExternalStore.shared.season(after: series) else { return }
        Task { [weak self] in
            let files = (try? await APIClient.shared.episodes(seriesPath: next)) ?? []
            guard let self, let model = self.model, !files.isEmpty else { return }
            let title = model.displayTitle(path: cur.path, seriesPath: next, fallback: cur.title)
            let queue = files.sorted { ($0.ep ?? 0) < ($1.ep ?? 0) }.map { f in
                PlayRequest(path: f.path, name: f.name, title: title, subtitle: f.text, artwork: model.seriesMetas[next]?.backdrop ?? cur.artwork,
                            seriesPath: next, episode: f.ep)
            }
            plog("next season queued")
            self.attachQueue(queue, to: cur.path)
        }
    }

    /// 签名、入口、资料一次问好。没有 HLS 的（没签名、原样放的 MP4）是 nil
    private static func prefetch(_ path: String) async -> NextPrefetch? {
        let sign = try? await APIClient.shared.streamSign(path: path)
        let route = await PassPro.shared.mediaBase()
        guard let hls = sign?.hls, !hls.isEmpty, let master = URL(string: route.base + hls) else { return nil }
        let r = await APIClient.shared.hlsInfo(master.deletingLastPathComponent().appendingPathComponent("info.json"))
        return NextPrefetch(path: path, at: Date(), route: route, master: master, status: r.status, info: r.info)
    }

    /// 在详情页上停了一下：「播放」要放的那一份先备好，点下去少等几个来回（见 WebDetail 的 readyToPlay）。
    /// 片库的：签名、入口、资料，服务器那边也顺手把索引建好了；用户自己服务器上的见 ExternalPlayback.ready。
    /// 正在放着（画中画也算）、一起看里、演示模式不做
    func ready(_ path: String, name: String) async {
        guard !DemoData.enabled, !isOpen, !WatchParty.shared.inRoom, NetworkAuto.shared.currentPath?.online != false else { return }
        if ExternalPath.isExternal(path) { return await ExternalPlayback.shared.ready(path, name: name) }
        if let have = nextPrefetch, have.path == path, Date().timeIntervalSince(have.at) < 240 { return }
        // 入口这会儿不通的不备：真点播放时再问，该换的那时换
        guard await PassPro.shared.answers(), let got = await Self.prefetch(path), !Task.isCancelled, !isOpen else { return }
        nextPrefetch = got
    }

    /// 下一集先问好签名、入口、资料（失败了就算了：接下一集时照常问）
    private func prefetchNext(_ next: PlayRequest) {
        prefetchTried = next.path
        if ExternalPath.isExternal(next.path) { return ExternalPlayback.shared.prepare(next.path, name: next.name) }
        prefetchTask = Task { [weak self] in
            let ready = await Self.prefetch(next.path)
            guard let self else { return }
            self.prefetchTask = nil
            if let ready {
                self.nextPrefetch = ready
                plog("next episode prepared (info.json \(ready.status))")
            }
        }
    }

    /// 上次看过以后掉了几帧：访问日志最后一条的累计数减上次看到的。新开了一条（换了一段播放）从它的 0 算起；
    /// 这个 item 头一回读到、日志被系统截短了（条数变少）只起算，不算掉帧（起播预热那一下掉的不算）
    private func droppedFrames(_ item: AVPlayerItem) -> Int {
        guard let events = item.accessLog()?.events, let ev = events.last else { return 0 }
        let i = events.count - 1
        let n = max(0, ev.numberOfDroppedVideoFrames)
        let previous = dropSeen
        dropSeen = (event: i, frames: n)
        if previous.event < 0 { return 0 }
        if i == previous.event { return max(0, n - previous.frames) }
        return i > previous.event ? n : 0
    }

    /// 掉帧（画面停在一帧、声音照走：解码 / 显示跟不上，不是网络）：一次 12 帧以上记一笔。
    /// 2 分钟里两次 24 帧以上，而且是硬撑着的（改过兼容标记、旧机型、机身已经很热），这部片又有规格更低的版本：换过去。
    /// 新机型、兼容关着、不热的只记不换（不替人换掉选的版本）
    private func noteDrops(_ d: Int, player p: AVPlayer) {
        let info = ProcessInfo.processInfo
        let thermal = info.thermalState
        let hot = thermal == .serious || thermal == .critical
        let compat = source?.compatApplied ?? .off
        plog("dropped \(d) video frames, thermal \(Self.thermalName(thermal)), low power \(info.isLowPowerModeEnabled ? "on" : "off"), compat \(compat.rawValue)\(Compat.legacyDevice ? ", legacy device" : ""), \(source?.video?.summary ?? "-")")
        // 投屏、在后台（画面没在本机画）：掉帧数不说明解码跟不上，不算
        guard d >= 24, !p.isExternalPlaybackActive, UIApplication.shared.applicationState == .active else { return }
        let now = Date()
        // 刚跳过位置（拖了进度条、接着放）：那一下掉的不算
        if let j = lastTimeJump, now.timeIntervalSince(j) < 6 { return }
        dropBursts = dropBursts.filter { now.timeIntervalSince($0) < 120 } + [now]
        guard dropBursts.count >= 2, compat != .off || Compat.legacyDevice || hot else { return }
        switchToLighterVersion()
    }

    private static func thermalName(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "\(t.rawValue)"
        }
    }

    /// 正片流量：看一眼当前片源收到了多少（时间回调本来就是 5 秒一次；节流放宽到 4 秒，免得抖一下就隔一次）
    private func meterUsage() {
        usage.sample(player?.currentItem, every: 4)
    }

    private func controlChanged(_ p: AVPlayer) {
        guard p === player, let item = p.currentItem, item === observedItem else { return }
        let status = p.timeControlStatus
        let previous = lastControl
        lastControl = status
        switch status {
        case .playing:
            lastWaitReason = nil
            pausedAt = nil
            lastPlayingAt = Date()
            if healthySince == nil { healthySince = Date() }
            if !startedPlaying {
                startedPlaying = true
                plog("playing after \(Perf.ms(since: tapAt)) ms")
                // 声音还是「影视」那一类吗（静音时也出声）；记一句，出了声音的问题看得出当时什么样
                PlaybackAudio.check("playing")
                plog("audio \(PlaybackAudio.summary)\(p.isMuted ? ", player muted" : "")")
                reassertTracks(item, at: "playing")
                PlayerLoadingOverlay.shared.finish()
                sayMoved()
            }
            slowOver()
            trackWatch.playing(item)
            // 重新连接的这会儿人又按了播放：接上以后接着放
            if recovering { recoverWantsPlay = true }
            recovered(held: false)
        case .waitingToPlayAtSpecifiedRate:
            pausedAt = nil
            healthySince = nil
            // 重新连接的这会儿人按了播放（卡住的那个还在等）：接上以后接着放
            if recovering { recoverWantsPlay = true }
            let reason = p.reasonForWaitingToPlay
            let r = reason?.rawValue ?? "-"
            if r != lastWaitReason {
                lastWaitReason = r
                plog("waiting: \(r.replacingOccurrences(of: "AVPlayerWaiting", with: "").replacingOccurrences(of: "Reason", with: ""))")
            }
            // 开播以后从在放变成等（缓冲见底）：记一次卡顿
            if startedPlaying, previous == .playing, reason == .toMinimizeStalls { noteStall() }
            // 电视停着时锁了屏、App 挂起过：给它的那个监听可能被系统收了，接着放时看一眼
            if source?.lan == true { airPlayChanged() }
        case .paused:
            healthySince = nil
            // 人按了暂停（不是出错时播放器自己停的、不是为了跳到接着放的位置先停的）
            if startedPlaying, previous != .paused, item.status == .readyToPlay, pendingSeek == nil {
                if recovering {
                    // 重新连接的这会儿人按了暂停（卡住的那个还按得动）：接上以后停着
                    recoverWantsPlay = false
                } else {
                    pausedAt = Date()
                    slowOver()
                    CloudSync.shared.progressSettled()
                    if let r = current { ExternalPlayback.shared.progress(r.path, position: p.currentTime().seconds, paused: true, length: item.duration.seconds) }
                }
            }
        @unknown default:
            break
        }
    }

    /// 首选的字幕和音轨：片源「可以播了」、真正开播这两个时刻再对一遍。系统的自动选择（按手机语言挑音轨、只开强制字幕）
    /// 可能在片源准备好时又改一遍，被改掉了就改回来。开播以后人在播放器里手动换的不再动
    private func reassertTracks(_ item: AVPlayerItem?, at moment: String) {
        guard let item, item === player?.currentItem, let picks = trackPicks else { return }
        if TrackPrefs.reassert(picks, on: item) { plog("tracks re-applied at \(moment): \(picks.summary)") }
    }

    private func observe(_ item: AVPlayerItem) {
        observedItem = item
        // .initial：很快就「可以播了」的（本机代理）不会在开始观察之前就错过——错过了就不跳位置、也不放
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] it, _ in
            Task { @MainActor [weak self] in self?.statusChanged(it) }
        }
        let id = ObjectIdentifier(item)
        let nc = NotificationCenter.default
        itemObservers = [
            nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.finished() }
            },
            nc.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                Task { @MainActor [weak self] in self?.interrupted(err, id: id) }
            },
            nc.addObserver(forName: .AVPlayerItemTimeJumped, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.lastTimeJump = Date() }
            },
            nc.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { _ in
                // 只记一下：卡住以后有没有往前走由看门狗看（watch）
                Task { @MainActor in plog("stalled") }
            },
            nc.addObserver(forName: .AVPlayerItemNewErrorLogEntry, object: item, queue: .main) { [weak item] _ in
                // 只记错误域与状态码（errorComment 可能带地址，不记）
                let e = item?.errorLog()?.events.last
                let line = "errorlog \(e?.errorDomain ?? "-") \(e?.errorStatusCode ?? 0)"
                Task { @MainActor in plog(line) }
            },
        ]
    }

    /// 有视频轨、却在真正放了 3 秒以后还没有画面（这台设备解不了这种画面格式：系统只放声音、显示 QuickTime 图标）：
    /// 画面下面一张小卡片说清楚，不弹提醒框打断（声音照样能听）。最多看 20 秒；换片源、有了画面就不再看
    private func watchVideo(_ item: AVPlayerItem) {
        videoWatch?.cancel()
        videoWatch = Task { @MainActor [weak self] in
            guard let tracks = try? await item.asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return }
            var start: Double?
            for _ in 0..<20 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let p = self.player, p.currentItem === item else { return }
                if item.presentationSize.width > 0 { return }
                // 画面在电视上：这里看不出来
                if self.source?.lan == true, p.isExternalPlaybackActive { start = nil; continue }
                let t = p.currentTime().seconds
                guard t.isFinite, p.rate > 0 else { continue }
                if start == nil { start = t }
                if let s = start, t - s >= 3 {
                    plog("no picture after 3 s of playback: video format not decodable here")
                    if !self.fallBackToServer(nil) { self.controller?.videoNotice.show() }
                    return
                }
            }
        }
    }

    private func statusChanged(_ item: AVPlayerItem) {
        guard item === player?.currentItem, item === observedItem else { return }
        switch item.status {
        case .readyToPlay:
            let d = item.duration.seconds
            plog("ready after \(Perf.ms(since: tapAt)) ms, duration \(d.isFinite ? Int(d) : -1)")
            PlayerLoadingOverlay.shared.stage(.ready)
            reassertTracks(item, at: "ready")
            PlayerSkip.shared.ready()
            watchVideo(item)
            let hold = holdPaused
            holdPaused = false
            if let s = pendingSeek {
                pendingSeek = nil
                let id = ObjectIdentifier(item)
                seekingItem = id
                player?.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.seeked(id, hold: hold) }
                }
            } else if hold {
                recovered(held: true)
            }
        case .failed:
            // 每一层错误的域和代码、播放器错误日志的最后一条（只记域和代码：说明文字里可能带着地址）
            let last = item.errorLog()?.events.last.map { " · log \($0.errorDomain) \($0.errorStatusCode)" } ?? ""
            plog("failed: \(PlayerErrorText.code(item.error))\(last)", error: true)
            failure(item.error, item: item, why: "failed")
        default:
            break
        }
    }

    /// 一起看散了（对方结束了、房间没了）、这边片源还没好：不再停着等大家。
    /// 有要跳到的位置的，好了先跳过去再放（不先从头冒一下，加载画面也不提前收）；正在跳的、不用跳的直接放
    func releaseHold() {
        guard let p = player else { return }
        holdPaused = false
        guard pendingSeek == nil else { return }
        p.play()
    }

    /// 跳到接着放的位置了：照原来的状态放，或者停着（人原来停着）
    private func seeked(_ id: ObjectIdentifier, hold: Bool) {
        if seekingItem == id { seekingItem = nil }
        PlayerSkip.shared.check()
        guard let p = player, let item = p.currentItem, ObjectIdentifier(item) == id else { return }
        // 落到的地方差一点点也算没动过（见 saveProgress）
        if let r = current, p.currentTime().seconds.isFinite { savedAt = (r.path, p.currentTime().seconds) }
        // 跳着的这会儿里被别的设备叫停了的（carry）：也停在那儿
        if hold || pausedAt == .distantPast, p.rate == 0 { recovered(held: true) } else { p.play() }
    }

    /// 播到一半断了（网络断、片源出错）：和状态 failed 一样处理（同一个 item 只处理一次）
    private func interrupted(_ err: NSError?, id: ObjectIdentifier) {
        plog("interrupted: \(PlayerErrorText.code(err))", error: true)
        guard let item = player?.currentItem, ObjectIdentifier(item) == id else { return }
        failure(err, item: item, why: "interrupted")
    }

    /// 片源出错（状态 failed、播不到头）。网络 / HTTP 的问题：自动恢复（兼容档位不动）；
    /// 格式的问题：起播前按「改进兼容性」一档一档往上试、换版本；开播以后解码出错重接一次（绕开本机预先缓存）
    private func failure(_ err: Error?, item: AVPlayerItem, why: String) {
        guard item === player?.currentItem, item === observedItem, fallbackItem !== item, current != nil else { return }
        fallbackItem = item
        // 已经在换片源了（恢复、兼容升级、换线路）：它会换掉这个 item；没换成的那次会回头看这里（reloadEnded）
        guard reloadTask == nil else { plog("\(why) while reloading"); return }
        guard !gaveUp else { return }
        let kind = PlayerErrorText.kind(err, item: item)
        plog("\(why): \(kind.rawValue)\(startedPlaying ? "" : " before start")")
        if source?.lan == true, kind != .mediaServices, airPlayFailed(err, kind: kind) { return }
        // 服务器压小了的那一份放不了：原来的放得了（只是卡），换回去，这一部不再压
        if kind == .format || kind == .other, external, let req = current, ExternalPlayback.shared.isEased(req.path) {
            plog("the smaller stream can't be played, back to the original")
            eased = 2
            ExternalPlayback.shared.uneased(req.path)
            recover(why, error: err, failed: source, position: capturePosition())
            return
        }
        switch kind {
        case .mediaServices:
            mediaServicesReset()
        case .transport:
            recover(why, error: err, failed: source, blame: true, position: capturePosition())
        case .format, .other:
            if startedPlaying {
                if kind == .other {
                    recover(why, error: err, failed: source, blame: true, position: capturePosition())
                } else if !formatRetryUsed {
                    // 开播以后解码出错：再接一次（本机预先缓存的那份可能坏了一段：这次绕开它，从网上取）
                    formatRetryUsed = true
                    if source?.precached == true { bypassPrecache = true }
                    recover("decode error", error: err, failed: source, position: capturePosition())
                } else if !fallBackToServer(err) {
                    closeThenAlert(L("无法继续播放"), PlayerErrorText.message(err) ?? L("暂时无法播放这部影片。请稍后再试。"))
                }
                return
            }
            if fallBackToCompat(err, kind: kind) { return }
            if let s = source, s.viaPass, !passFallbackTried {
                // 加速入口出的错不一定是格式的问题：先把这个入口记坏、换一条线路再试（还是这个版本）
                passFallbackTried = true
                recover("\(why) via pass pro", error: err, failed: s, blame: true, position: capturePosition())
                return
            }
            if fallBackToServer(err) { return }
            if let s = source, s.precached, !formatRetryUsed {
                // 本机预先缓存的那份可能坏了：绕开它再试一次
                formatRetryUsed = true
                bypassPrecache = true
                recover("\(why) from precache", error: err, failed: s, position: capturePosition())
                return
            }
            let message = PlayerErrorText.message(err, triedEnhanced: source?.compatApplied == .enhanced) ?? L("暂时无法播放这部影片。请稍后再试。")
            // 为网速换过来的，回原来那一份；自己服务器上的这一份播放器放不了，别处也有的换过去。都没有才说
            if let req = current, backToSlower(req) || playTwin(req, ExternalError.unsupported("player"), otherwise: { [weak self] in self?.closeThenAlert(L("无法播放"), message) }) { return }
            closeThenAlert(L("无法播放"), message)
        }
    }

    /// 外接影片本机放不出来：那台服务器能转码的，请它转一份再放（一集只试一次）
    private func fallBackToServer(_ err: Error?) -> Bool {
        guard external, !serverConvert, let req = current, ExternalPlayback.shared.canConvert(req.path) else { return false }
        // 不是放不了，是服务器这会儿忙：等一等再接，不请它转码
        if ExternalPlayback.shared.busy(req.path, err) != nil {
            recover("server busy", error: err, failed: source, position: capturePosition())
            return true
        }
        serverConvert = true
        plog("start failed, asking the server to convert")
        recover("server conversion", error: err, position: capturePosition())
        return true
    }

    /// 起播就失败、是格式的问题（不是网络错）：按「改进兼容性」往上一档再试（旧机型照着片源的标记拒播）；
    /// 系统说「没有这块屏放得了的版本」（-11868）时标准级帮不上（它只改等级），直接上增强级；增强级也不行，换这部片规格更低的版本
    private func fallBackToCompat(_ err: Error?, kind: PlayerErrorText.Kind) -> Bool {
        guard !startedPlaying, let s = source, s.isHLS, !s.converted, let req = current else { return false }
        guard compatLevel < .enhanced else {
            // 加速节点坏了不是格式的问题：先让 Pass Pro 那条改走别的线路、还是这个版本；改过以后还不行才换版本
            if s.viaPass && !passFallbackTried { return false }
            // 只有格式上的问题才换版本
            guard kind == .format else { return false }
            return fallBackToVersion()
        }
        compatLevel = (compatLevel == .off && !PlayerErrorText.noCompatibleAlternates(err)) ? .standard : .enhanced
        plog("start failed, retrying with compat \(compatLevel.rawValue)")
        if let pos = capturePosition() { resumeOverride = pos }
        let direct: MediaRoute = (base: APIClient.base, viaPass: false)
        let route: MediaRoute? = passFallbackTried ? direct : nil
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ns = try await self.resolve(req, route: route, usePrecache: !self.bypassPrecache)
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                self.show(ns, req)
            } catch {
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                self.resolveFailed(error, req: req)
            }
        }
        return true
    }

    /// 增强兼容也放不了：这部电影还有别的版本（同一个 TMDB 编号），挑一个规格更低的（不是杜比视界 / 不是 HDR / 不是 4K / 不是 HEVC 的优先）重新开始
    private func fallBackToVersion() -> Bool {
        guard let model, let req = current, let alt = otherVersion(of: req, lower: false) else { return false }
        let mine = Self.risk(req.name)
        versionsTried.insert(req.path)
        versionsTried.insert(alt.path)
        plog("start failed with enhanced compat, switching to another version (risk \(mine) → \(Self.risk(alt.name)))")
        resumeOverride = capturePosition() ?? model.playback.resumePosition(req.path)
        compatFloor = compatLevel
        var next = req
        next.path = alt.path
        next.name = alt.name
        begin(next)
        return true
    }

    /// 这部电影的另一个版本（同一个 TMDB 编号，没试过的）。lower：只要风险比这一个低的（掉帧时换：同风险的一样吃力）；
    /// 否则风险不高于这一个的（同风险的也试：比如两个 4K 杜比视界，一个 5 档一个 8 档，8 档增强级能按 HDR10 放）。
    /// 风险低的先试，同风险的挑大的（1080p 的 H.264 比 720p 的先试）
    private func otherVersion(of req: PlayRequest, lower: Bool) -> Video? {
        guard let model, req.seriesPath == nil, let v = model.videos.first(where: { $0.path == req.path }) else { return nil }
        let mine = Self.risk(req.name)
        return model.versions(of: v)
            .filter { $0.path != req.path && !versionsTried.contains($0.path) }
            // 片库里的和用户自己服务器上的不互相换：放的是哪一边的，人心里有数
            .filter { $0.isExternal == v.isExternal }
            .filter { lower ? Self.risk($0.name) < mine : Self.risk($0.name) <= mine }
            .min { a, b in
                let ra = Self.risk(a.name), rb = Self.risk(b.name)
                return ra != rb ? ra < rb : (a.size ?? 0) > (b.size ?? 0)
            }
    }

    /// 开播以后一直掉帧（noteDrops）：换到这部片规格更低的版本，从现在的位置接着放（这一次点播放只换一次）。
    /// 和自动恢复一样：画面留在屏上、上方一小块提示；取片源这会儿人按了暂停的，换上以后还停着。取不到就接着放现在这个
    private func switchToLighterVersion() {
        guard !dropSwitchUsed, let req = current, let alt = otherVersion(of: req, lower: true), change(to: alt) else { return }
        dropSwitchUsed = true
        plog("dropping frames, switching to a lighter version (risk \(Self.risk(req.name)) → \(Self.risk(alt.name)))")
    }

    /// 同一部换成 alt，从现在的位置接着放。这会儿换不了的是 false。shrinks：是为网速换的
    private func change(to alt: Video, shrinks: Bool = false) -> Bool {
        guard startedPlaying, !recovering, !gaveUp, reloadTask == nil, !inPiP,
              UIApplication.shared.applicationState == .active, let req = current, let s = source else { return false }
        versionsTried.insert(req.path)
        versionsTried.insert(alt.path)
        recovering = true
        recoverWantsPlay = pausedAt == nil
        reconnecting(Self.lighter)
        var n = req
        n.path = alt.path
        n.name = alt.name
        // 定成 let 再给下面的 Task 用（不在并发闭包里捕获 var）
        let next = n
        // 还走现在这条线路（跟不上的是解码；或者没有更好的线路了）
        let route: MediaRoute = (base: s.base, viaPass: s.viaPass)
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ns = try await self.resolve(next, route: route)
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                // 旧的这会儿还在放：位置取换上前那一刻的
                if let pos = self.capturePosition() { self.resumeOverride = pos }
                self.resumePaused = self.recovering ? !self.recoverWantsPlay : self.pausedAt != nil
                // 新版本是另一份片源：本机预先缓存、解码出错重接一次都从头算
                self.bypassPrecache = false
                self.formatRetryUsed = false
                // 文件名上的杜比视界 / HDR 判断跟着换（和 begin() 一样；show() 再按 info.json 更新）
                self.controller?.tabletop.show(next)
                self.controller?.interpolation.prepare(name: next.name)
                self.show(ns, next)
                // 「继续观看」里不留同一部片的两张卡：旧版本刚存下的进度挪到新版本名下（之后照常按新版本存）
                if let pb = self.model?.playback, var e = pb.entry(req.path) {
                    pb.finish(req.path)
                    // 挪了地方，不是看完了：「没看过」里照样找得到
                    LibraryMemory.shared.clear([req.path], pb.removed)
                    e.path = next.path
                    e.name = next.name
                    e.updated = Date()
                    pb.update(e)
                }
                if shrinks { self.shrunkFrom = (next.path, req.path, req.name) }
            } catch {
                guard gen == self.reloadGen else { return }
                plog("lighter version not available: \(PlayerErrorText.code(error))")
                if self.recovering {
                    self.recovering = false
                    // 这会儿人按了暂停：记成人停的（之后要恢复也停着）
                    if !self.recoverWantsPlay { self.pausedAt = .distantPast }
                    PlayerReconnectHUD.shared.hide()
                }
                self.reloadEnded()
            }
        }
        return true
    }

    /// 片库的影片网速撑不住、又没有更好的线路：换同一部放得动的一份，画面留着。一次点播放只换一回；
    /// 「自动降低画质」关了的、一起看着的不换（别人放的是哪一份，这边不知道）
    private func shrink(_ pace: Double?) -> Bool {
        guard ExternalEase.isOn, !shrunk, let pace, WatchParty.shared.phase != .watching, let alt = affordable(pace), change(to: alt, shrinks: true) else { return false }
        shrunk = true
        stalls = []
        plog("too slow for this one (\(Int(pace / 1000)) KB/s), switching to a smaller version")
        return true
    }

    /// 片库里同一部的别的版本，这个网速七成半以内的里规格最高的。按文件大小算：片名里写的规格不一定准
    private func affordable(_ pace: Double) -> Video? {
        guard let model, let req = current, req.seriesPath == nil, let v = model.video(path: req.path), !v.isExternal, let seconds = player?.currentItem?.duration.seconds else { return nil }
        return model.versions(of: v)
            .filter { !$0.isExternal && $0.path != req.path && !versionsTried.contains($0.path) && (ExternalEase.need($0.size, seconds).map { $0 <= pace * 0.75 } ?? false) }
            .max { AppModel.higherSpec($1, than: $0) }
    }

    /// 为网速换过来的那一份放完、关掉了：进度记回本来那一份，下回网好了照原来的放，不一直停在小的上
    private func giveBack() {
        guard let f = shrunkFrom else { return }
        shrunkFrom = nil
        guard let pb = model?.playback, var e = pb.entry(f.now) else { return }
        pb.finish(f.now)
        LibraryMemory.shared.clear([f.now], pb.removed)
        (e.path, e.name) = (f.path, f.name)
        pb.update(e)
    }

    /// 这个版本有多「挑设备」：杜比视界 4、HDR 2、4K 以上 2、HEVC 1（越小越容易放）
    static func risk(_ name: String) -> Int {
        let s = MediaSpec(name: name)
        var r = 0
        if s.range == "杜比视界" { r += 4 } else if s.range != nil { r += 2 }
        if s.resolution == "4K" || s.resolution == "8K" { r += 2 }
        if s.video?.hasPrefix("HEVC") == true || s.video?.hasPrefix("AV1") == true { r += 1 }
        return r
    }

    // MARK: 自动恢复

    /// 播放中断、卡住不动、本机代理换了端口、媒体服务重置、取片源失败：从断的那一刻重新取片源接着放（新签名、新主列表、新 item），
    /// 人原来停着的还停着；画面留在屏上，上方一小块「网络不稳定，正在重新连接…」。
    /// 次数：最多 4 次（退避 0.5 / 2 / 5 / 10 秒），好好放满一分钟从头算；断网先等网回来（最多半小时，见 waitForNetwork）。
    /// 换线路：第一次还走同一种（经加速入口的先把那个入口记坏，PassPro 马上换次优的）；第二次起换一条别的。次数用完才停下问「重试 / 关闭」
    /// - failed：出错的那个片源（按它记坏入口、换线路）；blame：这次的错算不算线路的（网络是通的时候才记）
    /// - position：从哪儿接着放（nil：不改——取片源失败时还是原来要接着放的位置）；healable：只是卡住（等的这会儿自己好了就不换）
    private func recover(_ why: String, error: Error? = nil, request: PlayRequest? = nil, failed: Source? = nil,
                         blame: Bool = false, position: Double? = nil, healable: Bool = false) {
        guard let req = request ?? current, !gaveUp, reloadTask == nil, controller != nil || inPiP else { return }
        let now = Date()
        if let position { resumeOverride = position }
        // 几分钟前那一轮用掉的次数：中间真的放过一阵，就从头算
        if let s = recoverWindowStart, now.timeIntervalSince(s) > 180,
           let played = lastPlayingAt, let tried = lastAttemptAt, played > tried {
            recoverAttempts = 0
            recoverWindowStart = nil
        }
        // 用户自己的服务器说忙（限流、出错）：照它说的等，少试几次，更不在这时候请它转码
        let busy = external ? ExternalPlayback.shared.busy(req.path, error) : nil, limited = busy?.code == 429
        guard recoverAttempts < (limited ? 3 : 4) else {
            plog("recovery budget used up (\(why))", error: true)
            // 外接影片：服务器连得上、本机换封装却老是出错（文件里有坏的地方），请服务器转码
            if external, busy == nil, !serverConvert, ExternalPlayback.shared.canConvert(req.path) {
                serverConvert = true
                recoverAttempts = 0
                recoverWindowStart = nil
                recover("server conversion", request: req)
                return
            }
            giveUp(req, error: error)
            return
        }
        if recoverWindowStart == nil { recoverWindowStart = now }
        // 一起看：恢复时播放器会停一下、换片源，这不是人按的暂停——不发给大家（以前一个人网络出错，所有人都跟着停）。
        // 换上新片源以后照房间的时间线跟上
        WatchParty.shared.holdForSystem()
        recoverAttempts += 1
        lastAttemptAt = now
        let attempt = recoverAttempts
        if !recovering {
            recovering = true
            // 断之前人是不是停着（停了 3 秒以上才算人停的：出错时播放器自己也会停一下）
            recoverWantsPlay = pausedAt.map { now.timeIntervalSince($0) < 3 } ?? true
        }
        let wantsPlay = recoverWantsPlay
        let online = NetworkAuto.shared.currentPath?.online != false
        // 从本机代理放的（预先缓存）连不上（-1004）：是代理自己被系统收了，不是加速入口的错，不记坏它
        let proxyRefused = failed?.precached == true && PlayerErrorText.chain(error).contains {
            $0.domain == NSURLErrorDomain && $0.code == NSURLErrorCannotConnectToHost
        }
        let healItem = healable ? player?.currentItem : nil
        let healID = healItem.map { ObjectIdentifier($0) }
        plog("recover #\(attempt): \(why)\(online ? "" : ", offline")\(wantsPlay ? "" : ", stays paused")")
        reconnecting(online ? Self.unstable : Self.offline)
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            let backoff: [Double] = [0.5, 2, 5, 10]
            let pause = limited ? ExternalBusy.pause(attempt, busy?.wait) : backoff[min(attempt, backoff.count) - 1]
            try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            guard let self, gen == self.reloadGen else { return }
            // 断网：等网回来再取，不急着报错。整部下载的不等：下面 resolve 没网时直接放本机那一份（以前本机有整部，
            // 也干等，点「重试」还是一样）；接了两次都不行（正好缺在这里）的照旧等网。只缓存了一半的照旧等。
            // 「文件」里的文件夹（移动硬盘）不靠网，等也没用；外接影片往前多读着的还够放一阵（ExternalAhead）：也不等，接着放那一截
            let local = NetworkAuto.shared.currentPath?.online == false && (ExternalStore.shared.isInFolder(req.path)
                || attempt <= 2 && (!self.bypassPrecache && Precache.shared.item(path: req.path)?.isFull == true || self.external && ExternalPlayback.shared.hasReserve(req.path)))
            var back = local
            if !local { back = await self.waitForNetwork(gen: gen) }
            guard gen == self.reloadGen else { return }
            guard back else {
                self.reloadTask = nil
                self.giveUp(req, error: URLError(.notConnectedToInternet))
                return
            }
            // 只是卡住：等的这会儿自己又放起来了，不换片源
            if self.healed(healID) {
                plog("playing again by itself")
                self.reloadTask = nil
                self.resumeOverride = nil
                self.recovered(held: false)
                return
            }
            var route: MediaRoute? = nil
            if let f = failed, !f.external {
                // 线路的问题（网络是通的）：经加速入口的，这个入口 10 分钟内不用，PassPro 马上换次优的
                // 刚换过网络（Wi‑Fi ↔ 蜂窝）30 秒内的错多半是换网那一下：不把入口记坏（不然最快的入口 10 分钟不能用）
                if blame, online, !proxyRefused, f.viaPass, !NetworkAuto.shared.justChanged { PassPro.shared.markDown(base: f.base) }
                if attempt >= 2, !local { route = await PassPro.shared.alternateBase(excluding: f.base) }
            }
            if route == nil, self.passFallbackTried { route = (base: APIClient.base, viaPass: false) }
            guard gen == self.reloadGen else { return }
            // 请服务器压小了的，接了两次都不行（它转不动了、转到一半停了）：换回原来的
            if attempt == 3, online, self.external, ExternalPlayback.shared.isEased(req.path) {
                self.eased = 2
                ExternalPlayback.shared.uneased(req.path)
            }
            do {
                let s = try await self.resolve(req, route: route, usePrecache: !self.bypassPrecache)
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                // 取片源的这会儿卡住的那个自己放起来了：不换（换了反而黑一下）
                if self.healed(healID) {
                    plog("recover #\(attempt): playing again by itself, new source dropped")
                    self.resumeOverride = nil
                    self.recovered(held: false)
                    return
                }
                plog("recover #\(attempt): source ready\(s.viaPass ? " via pass pro" : "")")
                // 看这会儿的：重新连接的时候人可能按了暂停 / 播放
                self.resumePaused = !self.recoverWantsPlay
                self.show(s, req)
            } catch {
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                if self.alertIfPermanent(error, req) { return }
                plog("recover #\(attempt): resolve failed: \(Self.code(error))", error: true)
                self.recover("resolve failed", error: error, request: req, failed: failed)
            }
        }
    }

    /// 只是卡住的那个 item 又自己放起来了（还是它、没出错、在放）
    private func healed(_ id: ObjectIdentifier?) -> Bool {
        guard let id, let p = player, let it = p.currentItem, ObjectIdentifier(it) == id else { return false }
        return it.status != .failed && p.timeControlStatus == .playing
    }

    /// 断网时等网回来；回来了是 true。中途关掉、换集也返回（调用的再看 reloadGen）。
    /// 提示里说了「连接后会自动继续」：最多等半小时。以前只等 90 秒，进趟地库出来就停在出错的提示上，网回来也不动
    private func waitForNetwork(gen: Int) async -> Bool {
        if NetworkAuto.shared.currentPath?.online != false { return true }
        plog("offline, waiting for the network")
        reconnecting(Self.offline)
        let until = Date().addingTimeInterval(1800)
        while Date() < until {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard gen == reloadGen else { return false }
            if NetworkAuto.shared.currentPath?.online != false {
                plog("network back")
                reconnecting(Self.unstable)
                // 刚连上常常还不稳：缓一下再取
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return true
            }
        }
        // 锁着屏过了很久才回来：循环没机会再看一眼，网可能早就好了
        return NetworkAuto.shared.currentPath?.online != false
    }

    /// 没有网，手上也没有存着的（下载好的、硬盘上的、往前多读的）：等下去也不会来
    private func starved(_ req: PlayRequest) -> Bool {
        NetworkAuto.shared.currentPath?.online == false && !ExternalStore.shared.isInFolder(req.path)
            && Precache.shared.item(path: req.path)?.isFull != true && !(external && ExternalPlayback.shared.hasReserve(req.path))
    }

    /// 一点没往前走，等几秒才重新接。没有网的不等满：放空了马上说一声，也好早点等着网回来
    private static func patience(started: Bool, converted: Bool, starved: Bool) -> TimeInterval {
        if starved { return 5 }
        // 请服务器转码的：头一段常常要等上几十秒（NAS 慢）
        return converted ? 60 : started ? 20 : 25
    }

    /// 现在放到哪儿了：直接从播放器取（不经「继续观看」那一套 30 秒 / 95% 的过滤）。
    /// 新片源还没准备好就又断了的，是上一次要接着放的那个位置；播放器取不到的，用最近记下的好位置
    private func capturePosition() -> Double? {
        if let s = pendingSeek { return s }
        // 正往那儿跳、还没落到（网慢时要好一会儿）：是要去的那一处（show 记下的）。这时问播放器，可能还说 0
        if let it = player?.currentItem, seekingItem == ObjectIdentifier(it), let s = savedAt, s.path == current?.path { return s.position }
        if let p = player, p.currentItem != nil {
            let t = p.currentTime().seconds
            if t.isFinite, t > 0.5 { return t }
        }
        return lastGoodTime
    }

    /// 正在自动重新连接：还没开播（加载画面还在）就在加载画面上说一句；开播以后画面上方一小块提示（不挡控件）
    private func reconnecting(_ text: String) {
        guard recovering else { return }
        if PlayerLoadingOverlay.shared.isShowing {
            PlayerLoadingOverlay.shared.setNotice(text)
        } else if !inPiP, let v = controller?.viewIfLoaded, v.window != nil {
            PlayerReconnectHUD.shared.show(text, in: v)
        }
    }

    /// 卡住了，正在量线路、找别的一份、问服务器：最长要等将近一分钟，先说一句。自己放起来了、人停下了就收（slowOver）；
    /// 换成了、断了的，换成那时候的话
    private func tellSlow() {
        guard startedPlaying, !recovering, !inPiP, player?.timeControlStatus == .waitingToPlayAtSpecifiedRate, let v = controller?.viewIfLoaded, v.window != nil else { return }
        slowTold = true
        PlayerReconnectHUD.shared.show(L("网络较慢，正在缓冲…"), in: v)
    }

    private func slowOver() {
        guard slowTold else { return }
        slowTold = false
        if !recovering { PlayerReconnectHUD.shared.hide() }
    }

    /// 换了一份放的，加载画面收起以后在上方说一遍
    private func sayMoved() {
        guard let text = movedNotice else { return }
        movedNotice = nil
        let token = loadToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, token == self.loadToken, !self.recovering, !self.slowTold, !self.inPiP, let v = self.controller?.viewIfLoaded, v.window != nil else { return }
            PlayerReconnectHUD.shared.flash(text, in: v)
        }
    }

    /// 接上了（开播了；held：人原来停着、新片源停在原处）
    private func recovered(held: Bool) {
        if held { pausedAt = .distantPast }
        guard recovering else { return }
        recovering = false
        plog("reconnected\(held ? ", paused" : "")")
        PlayerReconnectHUD.shared.hide()
        PlayerLoadingOverlay.shared.setNotice(nil)
    }

    /// 不再恢复（换集、关掉、出错提示）：在跑的那次作废
    private func stopRecovery() {
        reloadGen += 1
        reloadTask?.cancel()
        reloadTask = nil
        (recovering, slowTold) = (false, false)
        PlayerReconnectHUD.shared.hide()
        PlayerLoadingOverlay.shared.setNotice(nil)
    }

    /// 换片源没换成（没有更好的线路、取不到）：这期间现在这个 item 出过错（当时先放着了），现在补上恢复
    private func reloadEnded() {
        reloadTask = nil
        if let it = player?.currentItem, fallbackItem === it, !gaveUp {
            recover("failed while rerouting", failed: source, blame: true, position: capturePosition())
        }
    }

    /// 恢复的次数用完了（或者断网等了半小时）：停下，问「重试 / 关闭」。在后台 / 画中画盖在别的 App 上时，回到前台再问
    private func giveUp(_ req: PlayRequest, error: Error?) {
        if backToSlower(req) { return }
        if playTwin(req, error, otherwise: { [weak self] in self?.giveUp(req, error: error) }) { return }
        // 还没开播的：现在挂着的可能还是上一集，它的位置不能拿来用
        let pos = resumeOverride ?? (startedPlaying ? capturePosition() : nil)
        stopRecovery()
        PlayerLoadingOverlay.shared.hide()
        gaveUp = true
        // 一起看：这是播放器自己停的（恢复不了），不是人按的暂停——不发给大家（以前大家都跟着停在这里）
        WatchParty.shared.holdForSystem()
        player?.pause()
        saveProgress()
        let message = PlayerErrorText.message(error) ?? (error as? ExternalError)?.playbackMessage ?? (error as? APIError)?.errorDescription
            ?? L("网络连接不稳定。请检查网络连接后重试。")
        plog("recovery gave up", error: true)
        if UIApplication.shared.applicationState != .active {
            whenActive = (pending: Pending.retry(req: req, message: message, position: pos), gen: closeGen)
            return
        }
        presentRetry(req, message: message, position: pos)
    }

    private func presentRetry(_ req: PlayRequest, message: String, position: Double?) {
        Haptics.error()
        let a = UIAlertController(title: startedPlaying ? L("无法继续播放") : L("无法播放"), message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("关闭"), style: .cancel) { _ in
            Task { @MainActor in PlayerCoordinator.shared.retryDeclined() }
        })
        let again = UIAlertAction(title: L("重试"), style: .default) { _ in
            Task { @MainActor in PlayerCoordinator.shared.retry(req, position: position) }
        }
        a.addAction(again)
        a.preferredAction = again
        guard let top = UIApplication.topViewController() else { gaveUp = false; return }
        top.present(a, animated: true)
    }

    /// 「重试」：次数从头算，从记下的位置接着放（还没开播的照起播那样再来一遍）
    private func retry(_ req: PlayRequest, position: Double?) {
        gaveUp = false
        recoverAttempts = 0
        recoverWindowStart = nil
        guard controller != nil || inPiP else { return }
        if let position { resumeOverride = position }
        plog("retry by user")
        if startedPlaying {
            pausedAt = nil                           // 点了重试：接上以后接着放
            recover("retry", request: req, failed: source)
        } else {
            begin(req)
        }
    }

    /// 「关闭」：收起播放器（画中画里的先停着，人关掉画中画时再收拾）
    private func retryDeclined() {
        gaveUp = false
        if let vc = controller, let presenter = vc.presentingViewController, !inPiP {
            presenter.dismiss(animated: true)
        } else if !inPiP {
            closedByUser()
        }
    }

    // MARK: 看门狗

    /// 片源在等（起播、卡住、跳到接着放的位置）却一点没往前走：开播以后 20 秒（起播前 25 秒）
    /// 位置没动、缓冲没长、也没收到数据，走恢复（经加速入口的先把入口记坏）；没有网的 5 秒（patience）。5 秒看一次，换了 item、关掉就停
    private func watch(_ item: AVPlayerItem) {
        watchdog?.cancel()
        let id = ObjectIdentifier(item)
        let attachedAt = Date()
        watchdog = Task { @MainActor [weak self] in
            var lastTick = Date()
            var lastPos = -1.0
            var lastAhead = -1.0
            var lastBytes: Int64 = -1
            var stuckSince: Date?
            // 自己服务器上的：等着的时候一秒来多少（ExternalEase.Wait）；这一回从什么时候等起
            var slow: ExternalEase.Wait?, waitingSince: Date? = attachedAt
            if let s = self, let r = s.current, s.source?.external == true, let got = ExternalPlayback.shared.received(r.path) { slow = ExternalEase.Wait(got, at: attachedAt) }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self, let p = self.player, let it = p.currentItem,
                      ObjectIdentifier(it) == id, it === self.observedItem, it.status != .failed else { return }
                let now = Date()
                // 挂起过（锁屏、切走）：中间那段不算
                let gap = max(now.timeIntervalSince(lastTick), 1), resumed = gap > 12
                lastTick = now
                let t = p.currentTime().seconds
                let ahead = Self.bufferedAhead(it, at: t)
                let bytes = UsageTap.bytes(it)
                // 跳到接着放的位置时播放器是停着的：跳不过去（网断在那儿）也算在等
                let waiting = p.timeControlStatus == .waitingToPlayAtSpecifiedRate || it.status == .unknown || self.seekingItem == id
                guard waiting, !resumed, !self.gaveUp, self.reloadTask == nil, !p.isExternalPlaybackActive else {
                    slow?.stop()
                    waitingSince = nil
                    stuckSince = nil
                    self.diagStuckSince = nil
                    lastPos = t
                    lastAhead = ahead
                    lastBytes = bytes
                    continue
                }
                let moved = lastPos >= 0 && t.isFinite && abs(t - lastPos) > 0.5
                let grew = lastAhead >= 0 && ahead - lastAhead >= 1
                // 数据还在进来（慢，但没断）：不算卡死、不重接（重接只会把攒下的丢掉）；慢的线路由「2 分钟卡 3 次」去换
                let fed = lastBytes >= 0 && bytes - lastBytes >= 128 * 1024
                lastPos = t
                lastAhead = ahead
                lastBytes = bytes
                if moved || grew || fed {
                    stuckSince = now
                } else if stuckSince == nil {
                    // 开播以后从开始等算起（最多早 5 秒）；起播前、新片源还没准备好的，从挂上这个 item 算起
                    stuckSince = (self.startedPlaying && it.status == .readyToPlay) ? now.addingTimeInterval(-5) : attachedAt
                }
                // 自己服务器上的，线路慢、但没断：播放器要攒够了才放，一等就是一两分钟，两分钟里卡不满三回。
                // 等了十几秒，照一秒来多少看：不够它放的，不再等它卡
                if self.source?.external == true, let req = self.current, let got = ExternalPlayback.shared.received(req.path) {
                    if let pace = slow?.look(got, at: now, gap: gap, need: ExternalPlayback.shared.need(req.path)) {
                        self.changeLineIfSlow(pace)
                        continue
                    }
                    if waitingSince == nil { waitingSince = now }
                    if let w = waitingSince, now.timeIntervalSince(w) >= 40, self.backToOriginal(req) { continue }
                }
                // 在等就让它等，不「推一下」强行放（playImmediately）：音轨单独一路（转码的 t0、换了语种的 a1…）时，
                // 缓冲看到的多半是跑在前面的音频，强行放就只有声音在走、画面停在一帧等下一段视频。什么时候接着放交给系统
                let limit = Self.patience(started: self.startedPlaying, converted: self.source?.converted == true, starved: self.current.map { self.starved($0) } ?? false)
                if let s = stuckSince, now.timeIntervalSince(s) >= limit {
                    plog("no progress for \(Int(now.timeIntervalSince(s))) s", error: true)
                    stuckSince = nil
                    self.recover("stall", failed: self.source, blame: true, position: self.capturePosition(), healable: true)
                }
                // 诊断那块：这一轮看到了进展（位置、缓冲、数据）就不报「没进展」；没进展时从最后一次进展算起
                self.diagStuckSince = moved || grew || fed ? nil : stuckSince
            }
        }
    }

    /// 当前位置往后已经缓冲了多少秒
    private static func bufferedAhead(_ item: AVPlayerItem, at t: Double) -> Double {
        guard t.isFinite else { return 0 }
        for v in item.loadedTimeRanges {
            let r = v.timeRangeValue
            let start = r.start.seconds, end = CMTimeRangeGetEnd(r).seconds
            if start.isFinite, end.isFinite, t >= start - 0.5, t <= end + 0.5 { return max(0, end - t) }
        }
        return 0
    }

    /// 卡了一次（缓冲见底）。2 分钟里卡 3 次：这条线路撑不住这部片的码率，有别的线路就换过去
    private func noteStall() {
        let now = Date()
        // 换线路早就准备好了（当时放得好好的先没换）：这次卡了就换过去（3 分钟内准备的才用）
        if let pr = pendingReroute, now.timeIntervalSince(pr.at) < 180, reloadTask == nil, !recovering, !gaveUp, let req = current {
            pendingReroute = nil
            plog("stalled again, switching to the prepared route")
            if let pos = capturePosition() { resumeOverride = pos }
            resumePaused = pausedAt != nil
            show(pr.source, req)
            return
        }
        if let j = lastTimeJump, now.timeIntervalSince(j) < 3 { return }
        stalls = stalls.filter { now.timeIntervalSince($0.at) < 120 } + [(now, player?.currentTime().seconds ?? 0, gotSoFar())]
        plog("stall (\(stalls.count) in 2 min)")
        if stalls.count >= 3 { rerouteIfSlow() }
    }

    /// 一共收了多少：自己服务器上的看那条连接，片库的看播放器的访问日志
    private func gotSoFar() -> Int64? {
        guard source?.external != true else { return current.flatMap { ExternalPlayback.shared.received($0.path) } }
        return player?.currentItem.map { UsageTap.bytes($0) }
    }

    /// 片库的影片这一阵一秒来了几个字节。平均下来放得动的（只是这一段码率高）、从本机存着的放的是 nil
    private func ownPace() -> Double? {
        guard let req = current, source?.precached != true, let first = stalls.first, let last = stalls.last,
              let need = ExternalEase.need(model?.video(path: req.path)?.size, player?.currentItem?.duration.seconds) else { return nil }
        let pace = ExternalEase.pace(need: need, played: last.media - first.media, took: last.at.timeIntervalSince(first.at), jumped: lastTimeJump.map { $0 > first.at } ?? false,
                                     got: last.got.flatMap { b in first.got.map { b - $0 } })
        return need > pace * 0.9 ? pace : nil
    }

    /// 一直卡：问 PassPro 有没有别的能用的线路，有就从当前位置换过去（5 分钟最多换一次，一部最多两次）。
    /// 没有别的线路、换过了还是卡：换小一点的一份（shrink）；都没有就接着用现在的，不报错
    private func rerouteIfSlow() {
        if source?.external == true { return changeLineIfSlow(stallPace()) }
        guard startedPlaying, !recovering, !gaveUp, reloadTask == nil, let req = current, let s = source, !s.external else { return }
        let pace = ownPace()
        if reroutes > 0, shrink(pace) { return }
        if reroutes > 1 { return }
        if let l = lastReroute, Date().timeIntervalSince(l) < 300 { return }
        lastReroute = Date()
        stalls = []
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            let alt = await PassPro.shared.alternateBase(excluding: s.base)
            guard let self, gen == self.reloadGen else { return }
            guard alt.base != s.base, self.source?.base == s.base else {
                plog("stalling, no other route")
                self.reloadEnded()
                _ = self.shrink(pace)
                return
            }
            self.reroutes += 1
            if s.viaPass, !NetworkAuto.shared.justChanged { PassPro.shared.markDown(base: s.base) }
            plog("stalling, switching to \(alt.viaPass ? "another entry" : "the direct route")")
            do {
                let ns = try await self.resolve(req, route: alt, usePrecache: !self.bypassPrecache)
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                // 本机代理放的（预先缓存）：代理已经改走新线路，地址没变——不用重新挂（以前黑一下、重新缓冲、精确跳一次）
                if ns.precached, ns.url == self.source?.url {
                    self.source = ns
                    plog("reroute: proxy switched upstream, no reload")
                    return
                }
                // 已经自己接着放了、往后缓冲够 5 秒：先不换（换的那一下也是一次卡顿），下次再卡时换
                if let p = self.player, p.timeControlStatus == .playing, let item = p.currentItem,
                   Self.bufferedAhead(item, at: p.currentTime().seconds) >= 5 {
                    self.pendingReroute = (ns, Date())
                    plog("reroute ready, waiting for the next stall")
                    return
                }
                if let pos = self.capturePosition() { self.resumeOverride = pos }
                // 取片源这会儿人按了暂停：换上以后还停着
                self.resumePaused = self.pausedAt != nil
                self.show(ns, req)
            } catch {
                guard gen == self.reloadGen else { return }
                plog("reroute failed: \(PlayerErrorText.code(error))")
                self.reloadEnded()
            }
        }
    }

    /// 这一阵一秒来了几个字节（两分钟里卡了几回的）：从头一回卡到现在
    private func stallPace() -> Double? {
        guard let req = current, let first = stalls.first, let last = stalls.last, let need = ExternalPlayback.shared.need(req.path) else { return nil }
        // 本来就得服务器转的，转出来有多大不知道，和原文件比不了：照放了几秒算
        let known = source?.converted != true || ExternalPlayback.shared.isEased(req.path)
        return ExternalEase.pace(need: need, played: last.media - first.media, took: last.at.timeIntervalSince(first.at), jumped: lastTimeJump.map { $0 > first.at } ?? false,
                                 got: known ? last.got.flatMap { b in first.got.map { b - $0 } } : nil)
    }

    /// 自己的服务器有几条线路、手上这条老是卡：各量一次，有明显快的就从这一秒换过去。一部片只量一次。
    /// 没有更快的（换过了还是卡）看能不能放小一点的；都没有就接着用现在的，不说什么。pace：现在一秒来几个字节
    private func changeLineIfSlow(_ pace: Double?) {
        guard !recovering, !gaveUp, reloadTask == nil, let req = current, beganPath == req.path, let s = source, !s.precached, !s.lan else { return }
        guard !s.converted, lineTried != req.path else { return easeOff(req, pace) }
        lineTried = req.path
        stalls = []
        tellSlow()
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            let moved = await ExternalStore.shared.quicker(for: req.path)
            guard let self, gen == self.reloadGen else { return }
            guard moved else {
                plog("stalling, no quicker address")
                self.reloadEnded()
                // 量线路的这会儿自己放起来了的也算：前面已经卡了三回
                self.easeOff(req, pace)
                return
            }
            plog("stalling, moved to a quicker address")
            do {
                self.lineMoved = true
                defer { self.lineMoved = false }
                let ns = try await self.resolve(req)
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                if let pos = self.capturePosition() { self.resumeOverride = pos }
                // 取片源这会儿人按了暂停：换上以后还停着
                self.resumePaused = self.pausedAt != nil
                self.show(ns, req)
            } catch {
                guard gen == self.reloadGen else { return }
                plog("quicker address failed: \(Self.code(error))")
                self.reloadEnded()
            }
        }
    }

    /// 网速撑不住这一份，又没有更快的线路：别处有同一部、放得动的，从这一秒换过去；没有的，请那台服务器压小一点再传（ExternalEase）。
    /// 一部最多两回。服务器不肯、压不了的接着放原来的，不报错
    private func easeOff(_ req: PlayRequest, _ pace: Double?) {
        if backToOriginal(req) { return }
        // 平均下来放得动（只是这一段码率高）、手上还攒着一截（是这台手机转得慢）的，都不是网慢：不换也不压
        guard ExternalEase.isOn, eased < 2, let pace, let need = ExternalPlayback.shared.need(req.path), need > pace * 0.9, !ExternalPlayback.shared.hasReserve(req.path),
              !recovering, !gaveUp, reloadTask == nil, controller != nil || inPiP else { return }
        eased += 1
        stalls = []
        tellSlow()
        plog("too slow for this one: \(Int(pace / 1000)) KB/s")
        // 一起看的不换到别处去：别人那边放的是哪一份，这边不知道
        let alone = req.part == nil && WatchParty.shared.phase != .watching, tried = twinsTried.union([req.path])
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            let found = alone ? await ExternalStore.shared.lighter(than: req.path, name: req.name, series: req.seriesPath, episode: req.episode, pace: pace, tried: tried) : nil
            guard let self, gen == self.reloadGen else { return }
            if let found {
                // 找的这会儿人按了暂停：换过去会自己放起来，先不换，接着放还卡再说
                guard self.pausedAt == nil else {
                    self.eased -= 1
                    return self.reloadEnded()
                }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                let at = self.capturePosition() ?? self.startPosition(req)
                self.twinsTried.insert(req.path)
                self.slower = (found.twin.path, req, at)
                self.turn(to: found, from: req, at: at)
                return
            }
            let agreed = await ExternalPlayback.shared.ease(req.path, pace: pace, at: self.capturePosition() ?? self.startPosition(req) ?? 0)
            guard gen == self.reloadGen else { return }
            guard agreed else {
                plog("nothing lighter to play")
                self.eased = 2
                self.reloadEnded()
                return
            }
            plog("the server is sending a smaller stream")
            self.recovering = true
            self.recoverWantsPlay = self.pausedAt == nil
            self.reconnecting(Self.lighter)
            WatchParty.shared.holdForSystem()
            do {
                self.lineMoved = true
                defer { self.lineMoved = false }
                let ns = try await self.resolve(req)
                guard gen == self.reloadGen else { return }
                self.reloadTask = nil
                guard self.controller != nil || self.inPiP else { return }
                if let pos = self.capturePosition() { self.resumeOverride = pos }
                self.resumePaused = self.recovering ? !self.recoverWantsPlay : self.pausedAt != nil
                self.show(ns, req)
            } catch {
                guard gen == self.reloadGen else { return }
                plog("the smaller stream failed: \(Self.code(error))")
                self.reloadTask = nil
                // 原来那一份已经收掉了：照断线重新接，接的是原来的。还算在重新接：这会儿人按了暂停的，接上以后停着
                self.eased = 2
                ExternalPlayback.shared.uneased(req.path)
                self.recover("the smaller stream failed", error: error, position: self.capturePosition())
            }
        }
    }

    /// 请服务器压小的那一份，时间都花在等它转出来（ExternalRelay.isLate）：是它转不过来，再压一档也一样，比原来的还难看。换回原来的
    private func backToOriginal(_ req: PlayRequest) -> Bool {
        guard !gaveUp, reloadTask == nil, controller != nil || inPiP, ExternalPlayback.shared.isLate(req.path) else { return false }
        plog("the server can't convert fast enough, back to the original")
        (eased, stalls) = (2, [])
        ExternalPlayback.shared.uneased(req.path, late: true)
        recover("the server is too slow", position: capturePosition())
        return true
    }

    // MARK: 媒体服务重置、回到前台、本机代理

    /// 媒体服务重置（系统的 mediaserverd 重启过）：原来的播放器、item 都不能用了——音频会话重新开、换一个新的播放器，从断的地方接着放
    private func mediaServicesReset() {
        guard player != nil else { return }
        if let l = lastMediaReset, Date().timeIntervalSince(l) < 3 { return }
        lastMediaReset = Date()
        guard mediaResets < 3 else {
            closeThenAlert(L("无法继续播放"), L("播放器遇到问题。请重新打开这部影片。"))
            return
        }
        mediaResets += 1
        plog("media services reset", error: true)
        let pos = capturePosition()
        PlaybackAudio.restore()
        try? AVAudioSession.sharedInstance().setActive(true)
        // 还在取这一集的片源（刚点播放、换集）：换好播放器就行，取到的片源挂到新的上面（不为上一集重接）
        guard observedItem != nil, let req = current else {
            rebuildPlayer()
            return
        }
        stopRecovery()
        rebuildPlayer()
        recover("media services reset", request: req, position: pos)
    }

    private func playerStatusChanged(_ p: AVPlayer) {
        guard p === player, p.status == .failed else { return }
        plog("player failed: \(PlayerErrorText.code(p.error))", error: true)
        mediaServicesReset()
    }

    /// 换一个新的 AVPlayer，接到播放器页面和半折面板上
    private func rebuildPlayer() {
        guard let old = player else { return }
        detachItem()
        if let t = timeObserver { old.removeTimeObserver(t) }
        timeObserver = nil
        controlObservation?.invalidate()
        controlObservation = nil
        playerStatusObservation?.invalidate()
        playerStatusObservation = nil
        airPlayObservation?.invalidate()
        airPlayObservation = nil
        usage.flush(nil)
        old.pause()
        old.replaceCurrentItem(with: nil)
        let p = AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = true
        p.allowsExternalPlayback = true
        player = p
        lastControl = .paused
        observePlayer(p)
        controller?.attach(p)
    }

    /// App 级别的几个通知（第一次点播放时装上，一直留着）
    private func installAppObservers() {
        guard appObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        appObservers = [
            // 回到前台：本机代理（预先缓存 / 改进兼容性）在后台可能被系统收了，换了端口的话现在这个 item 指着的地址已经没了
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in PlayerCoordinator.shared.enteredForeground() }
            },
            // 在后台时出的错：回来了再说
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in PlayerCoordinator.shared.becameActive() }
            },
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in PlayerCoordinator.shared.mediaServicesReset() }
            },
            nc.addObserver(forName: .cuvenProxyPortChanged, object: nil, queue: .main) { note in
                let old = note.userInfo?["old"] as? UInt16
                Task { @MainActor in PlayerCoordinator.shared.proxyPortChanged(old: old) }
            },
            // 声音换了地方（开始、停了隔空播放）、给电视的地址变了
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in PlayerCoordinator.shared.airPlayChanged() }
            },
            nc.addObserver(forName: .cuvenAirPlayMoved, object: nil, queue: .main) { _ in
                Task { @MainActor in PlayerCoordinator.shared.airPlayChanged() }
            },
        ]
    }

    /// 这个 item 是从本机代理放的：代理的端口
    private static func proxyPort(_ item: AVPlayerItem) -> Int? {
        guard let url = (item.asset as? AVURLAsset)?.url, url.host == "127.0.0.1" else { return nil }
        return url.port
    }

    private func enteredForeground() {
        // 给电视的那个监听在后台也可能被系统收了：看一眼，不行就重开
        if source?.lan == true { return airPlayChanged() }
        guard let item = player?.currentItem, item === observedItem, let port = Self.proxyPort(item) else { return }
        let id = ObjectIdentifier(item)
        Task { @MainActor [weak self] in
            let live = await PrecacheServer.shared.revalidate()
            guard let self, let it = self.player?.currentItem, ObjectIdentifier(it) == id else { return }
            if let live, Int(live) == port { return }
            plog("proxy \(live == nil ? "unavailable" : "on a new port") after foreground")
            self.proxyLost()
        }
    }

    private func proxyPortChanged(old: UInt16?) {
        guard let old, let item = player?.currentItem, item === observedItem, Self.proxyPort(item) == Int(old) else { return }
        plog("proxy port changed")
        proxyLost()
    }

    /// 本机代理换了端口 / 起不来：现在这个 item 指着的地址没了——从当前位置重新取片源（人停着的还停着）
    private func proxyLost() {
        // 正在换集（新的一集还没挂上）：挂着的是上一集，不为它重接
        guard let item = player?.currentItem, item === observedItem, fallbackItem !== item else { return }
        // 这个 item 马上要换掉：它接下来报的错不再另外处理
        fallbackItem = item
        recover("proxy restarted", position: capturePosition())
    }

    // MARK: 外接影片隔空播放
    //
    // 隔空播放视频时，片子是电视自己按地址去取的，手机的 127.0.0.1 它连不到。所以平时外接影片不许投（show()），
    // 声音一去隔空播放的设备，就开一个局域网里的监听（AirPlayServer），换成那个地址从当前位置重新挂上、放开投屏，画面跟着过去；断开了换回来。
    // · 已经在隔空播放时点开的：一开始就用局域网地址，不挂两次；
    // · HomePod、音箱也报「隔空播放」，事先分不出来：换过去、画面还在手机上的记下，断开之前不再为它换；
    // · 电视连不到手机（不在一个网段、路由器不让设备互相连）、放不了这种格式：回手机上放，声音还在电视上。

    /// 声音现在去了哪个隔空播放的设备；没有是 nil
    private static var airPlayRoute: String? {
        let out = AVAudioSession.sharedInstance().currentRoute.outputs.filter { $0.portType == .airPlay }
        return out.isEmpty ? nil : out.map(\.uid).sorted().joined(separator: " ")
    }

    /// 外接影片现在该不该用局域网里的地址（now：现在用的就是）。镜像着屏幕的不用：画面照旧在手机上放，电视上也看得到
    private func wantsLAN(now: Bool) -> Bool {
        guard now || airPlay.tries < 3,
              !UIApplication.shared.connectedScenes.contains(where: { $0.session.role == .windowExternalDisplayNonInteractive }) else { return false }
        return AirPlayServer.needed(route: Self.airPlayRoute, onTV: player?.isExternalPlaybackActive == true, skip: airPlay.skip, now: now)
    }

    /// 换一次输出，系统会连着报好几回：停稳了再看。刚换上局域网地址那几秒里报断开的多等一会儿：从只送声音改成投画面的那一下也会这么报
    private func airPlayChanged(after delay: Double? = nil) {
        let settling = Self.airPlayRoute == nil && Date().timeIntervalSince(airPlay.since) < 10
        airPlayTask?.cancel()
        airPlayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay ?? (settling ? 3 : 0.5)))
            guard !Task.isCancelled else { return }
            await self?.switchForAirPlay()
        }
    }

    /// 画面去了电视，或者回到手机上
    private func externalPlaybackChanged(_ p: AVPlayer) {
        PlayerSkip.shared.check()
        guard p === player, source?.external == true else { return }
        plog("airplay: picture on \(p.isExternalPlaybackActive ? "the tv" : "this device")")
        if p.isExternalPlaybackActive {
            airPlay.onTV = true
            // 当成只有声音的，原来有画面
            if airPlay.skip?.unreachable == false { airPlay.skip = nil }
        }
        airPlayChanged()
    }

    /// 该用的地址和现在的不一样，就换过去：位置、放着还是停着、音轨字幕、倍速都照旧
    private func switchForAirPlay() async {
        if Self.airPlayRoute == nil, player?.isExternalPlaybackActive != true {
            // 断开了：试过不行的不算了，再连上从头来
            airPlay.skip = nil
            if Date().timeIntervalSince(airPlay.since) >= 10 { airPlay.tries = 0 }
        }
        guard let req = current, let s = source, s.external, !gaveUp else { return }
        // 正在重新接：接完了再看
        guard reloadTask == nil else { return airPlayChanged(after: 2) }
        guard let item = player?.currentItem, item === observedItem, fallbackItem !== item else { return }
        let lan = wantsLAN(now: s.lan)
        guard lan || s.lan else { return AirPlayServer.shared.close() }
        if lan {
            // 地址没变的不动；没有局域网的，照旧在手机上放
            let at = await AirPlayServer.shared.start()
            guard !Task.isCancelled, s.lan ? at?.holds(s.url) != true : at != nil else { return }
            // 等的这会儿片源换了：重新看
            guard !gaveUp, reloadTask == nil, player?.currentItem === item else { return airPlayChanged() }
        } else {
            stopConvertingForTV()
        }
        plog("airplay: \(lan ? "handing the picture over" : "back to this device")")
        reloadGen += 1
        let gen = reloadGen
        reloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ns = try await self.resolve(req)
                guard gen == self.reloadGen else { return }
                guard ns.lan || s.lan, ns.url != s.url, self.controller != nil || self.inPiP else {
                    if !ns.lan { AirPlayServer.shared.close() }
                    return self.reloadEnded()
                }
                self.reloadTask = nil
                if let pos = self.capturePosition() { self.resumeOverride = pos }
                self.resumePaused = self.recovering ? !self.recoverWantsPlay : self.pausedAt != nil
                self.show(ns, req)
            } catch {
                guard gen == self.reloadGen else { return }
                plog("airplay: no source: \(Self.code(error))")
                self.reloadEnded()
            }
        }
    }

    /// 换成局域网地址以后看着：画面一直在手机上的，是只有声音的设备；画面去了电视、20 秒了它一次也没来取，是连不到手机，换回来
    private func watchAirPlay(_ item: AVPlayerItem) {
        airPlay.since = Date()
        airPlay.tries += 1
        airPlay.onTV = player?.isExternalPlaybackActive == true
        airPlayWatch?.cancel()
        let id = ObjectIdentifier(item)
        airPlayWatch = Task { @MainActor [weak self] in
            var here = 0, waiting = 0, last = -1.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, let p = self.player, let it = p.currentItem, ObjectIdentifier(it) == id else { return }
                let route = Self.airPlayRoute ?? "", now = p.currentTime().seconds
                let moved = last >= 0 && now - last > 0.5 && now - last < 5
                last = now.isFinite ? now : -1
                if p.isExternalPlaybackActive {
                    if moved || AirPlayServer.shared.visited(since: self.airPlay.since) {
                        self.airPlay.tries = 0
                        return
                    }
                    if it.status == .unknown || self.seekingItem == id || p.timeControlStatus == .waitingToPlayAtSpecifiedRate { waiting += 2 }
                    guard waiting >= 20 else { continue }
                    plog("airplay: the tv can't reach this device, sound only")
                    self.airPlay.skip = AirPlayServer.Skip(route: route, unreachable: true)
                    return self.airPlayChanged()
                }
                if moved, !route.isEmpty { here += 2 }
                guard here >= 10 else { continue }
                plog("airplay: this one only plays sound")
                self.airPlay.skip = AirPlayServer.Skip(route: route, unreachable: false)
                self.airPlay.tries = 0
                return
            }
        }
    }

    /// 用着局域网地址时出错。画面没去电视的照平常处理，只是不再用这个地址。去了电视的：来取过、只是断了一下，照平常重新接；
    /// 放不了这种格式，那台服务器能转码就请它转一份；再不行就回手机上放，声音还在电视上
    private func airPlayFailed(_ err: Error?, kind: PlayerErrorText.Kind) -> Bool {
        let skip = AirPlayServer.Skip(route: Self.airPlayRoute ?? "", unreachable: true)
        guard airPlay.onTV || player?.isExternalPlaybackActive == true else {
            airPlay.skip = skip
            return false
        }
        if AirPlayServer.shared.visited(since: airPlay.since) {
            if kind == .transport, recoverAttempts < 2 { return false }
            let played = (lastPlayingAt ?? .distantPast) > airPlay.since
            if kind == .format || (kind == .other && !played), fallBackToServer(err) {
                airPlay.converting = true
                return true
            }
        }
        plog("airplay: the tv can't play it, sound only")
        airPlay.skip = skip
        stopConvertingForTV()
        recover("airplay", error: err, position: capturePosition())
        return true
    }

    /// 为了电视才请服务器转码的：手机自己放得了，用回原来的
    private func stopConvertingForTV() {
        guard airPlay.converting else { return }
        airPlay.converting = false
        serverConvert = false
    }

    private func becameActive() {
        guard let w = whenActive else { return }
        whenActive = nil
        guard w.gen == closeGen else { return }
        // 刚回来时播放器、画中画可能还在转场：等一下再弹
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, w.gen == self.closeGen else { return }
            switch w.pending {
            case .alert(let title, let message):
                self.deliverClose(title, message, gen: w.gen, waits: 0)
            case .retry(let req, let message, let position):
                self.presentRetry(req, message: message, position: position)
            }
        }
    }

    /// 上一次记下的位置（这一集、几秒）
    private var savedAt: (path: String, position: Double)?

    private func saveProgress() {
        guard let req = current, let p = player, let item = p.currentItem else { return }
        let pos = p.currentTime().seconds
        let dur = item.duration.seconds
        plog(String(format: "time %.0f / %.0f, rate %.2f, buffer %@", pos.isFinite ? pos : -1, dur.isFinite ? dur : -1, p.rate,
                    item.isPlaybackLikelyToKeepUp ? "ok" : "low"))
        guard pos.isFinite, dur.isFinite, dur > 0, pos > 1 else { return }
        ExternalPlayback.shared.progress(req.path, position: pos, paused: p.rate == 0, length: dur)
        // 用户服务器上的预告片、花絮：不进「继续观看」。朋友分享来的照记：分享有效期内接着看
        if ExternalMore.shared.isExtra(req.path) { return }
        // 停着没动过的不再记一遍：换了设备接着看以后，回来把这台停着的播放器关掉，旧位置会带着新的时间盖掉那边的
        if let s = savedAt, s.path == req.path, abs(s.position - pos) < 1 { return }
        savedAt = (req.path, pos)
        let e = entry(req, position: pos, duration: dur)
        // 看到头了：自己别的服务器上的同一部也标成已看
        if e.fraction >= 0.95 { ExternalStore.shared.seen(e.path, series: e.seriesPath, episode: e.episode) }
        if req.seriesPath != nil, e.fraction >= 0.95 {
            model?.playback.watched(e, next: nextEntry(after: req))
        } else {
            model?.playback.update(e)
        }
    }

    /// 记进度的一条。存的片名一律是中文名（和界面语言无关；副标题本来就是中文的「第 N 集」）：这一份会同步到别的设备，老版本也照着显示。
    /// 给人看的时候再按界面语言换（AppModel.displayTitle、L10n.t）
    private func entry(_ req: PlayRequest, position: Double, duration: Double) -> WatchEntry {
        // 分成几段的记在整部上：第二段的第 10 分钟 = 第一段的长度 + 10 分钟
        if let p = req.part {
            var film = req
            (film.path, film.name, film.part) = (p.film, p.name, nil)
            return entry(film, position: p.before + min(position, p.length), duration: p.total)
        }
        let stored = model?.storedTitle(path: req.path, seriesPath: req.seriesPath, fallback: req.title) ?? req.title
        return WatchEntry(path: req.path, name: req.name, title: stored, subtitle: req.subtitle, artwork: req.artwork,
                          position: position, duration: duration, updated: Date(), seriesPath: req.seriesPath, episode: req.episode)
    }

    /// 这部剧的下一集（队列里排着的）：还没放过，多长不知道
    private func nextEntry(after req: PlayRequest) -> WatchEntry? {
        guard let sp = req.seriesPath, let n = req.queue.first, n.seriesPath == sp else { return nil }
        return entry(n, position: 0, duration: 0)
    }

    /// 播完：电影清掉进度、关掉播放器；剧集这一集记成看到头，接着放下一集（播放器不关，盖上加载封面）
    private func finished() {
        guard let req = current else { return }
        plog("ended")
        usage.flush(player?.currentItem)
        ExternalPlayback.shared.finished(req.path, position: player?.currentItem?.duration.seconds ?? 0)
        if req.queue.first?.part == nil { ExternalStore.shared.seen(req.part?.film ?? req.path, series: req.seriesPath, episode: req.episode) }
        if req.seriesPath != nil {
            let d = player?.currentItem?.duration.seconds ?? 0, length = d.isFinite && d > 0 ? d : 1
            model?.playback.watched(entry(req, position: length, duration: length), next: nextEntry(after: req))
            savedAt = (req.path, length)
        } else if let p = req.part, req.queue.first?.part != nil {
            // 后面还有一段：整部没看完，停在下一段的开头
            model?.playback.update(entry(req, position: p.length, duration: p.length))
            savedAt = (req.path, player?.currentTime().seconds ?? p.length)
        } else {
            model?.playback.finish(req.part?.film ?? req.path)
        }
        // 同一部片的下一段一定接着放，不看「自动播放下一集」
        if var next = req.queue.first, autoplayNext || next.part != nil {
            next.queue = Array(req.queue.dropFirst())
            // 恢复时记下的位置是这一集的：下一集照常从「继续观看」的位置开始
            resumeOverride = nil
            begin(next)
        } else if WatchParty.shared.staysAtEnd {
            // 一起看连续剧、这边没有下一集（从邀请链接进来的）：播放器不关，等房间换到下一集
            endedPath = req.path
        } else {
            endedPath = req.path
            controller?.dismiss(animated: true)
        }
    }

    /// 片尾点了「下一集」：这一集算看完，接着放下一集（不管「自动播放下一集」开没开）
    private func nextFromCredits() {
        guard let req = current, var next = req.queue.first else { return }
        plog("next from credits")
        usage.flush(player?.currentItem)
        let d = player?.currentItem?.duration.seconds ?? 0, length = d.isFinite && d > 0 ? d : 1
        ExternalPlayback.shared.finished(req.path, position: length)
        ExternalStore.shared.seen(req.path, series: req.seriesPath, episode: req.episode)
        model?.playback.watched(entry(req, position: length, duration: length), next: nextEntry(after: req))
        // 这一集撤下来：换上下一集之前还会记一次进度，停在片尾的位置会把刚报的「看完」盖掉
        WatchParty.shared.holdForSystem()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        next.queue = Array(req.queue.dropFirst())
        resumeOverride = nil
        begin(next)
    }

    /// 一起看：房间这一集已经放完了，这边却停在片尾前面一点（在后台、被系统停过时没放到头）——照放完处理
    /// （接下一集 / 停在片尾等房间换集 / 电影关掉播放器），和自己放到头一样
    func partyEpisodeOver() {
        guard let r = current, beganPath == r.path, endedPath != r.path else { return }
        finished()
    }

    /// 一起看：房间换到了另一集（别人点了「下一集」）。这边的队列里有就照「下一集」接着放（播放器不关），
    /// 播放器没开着就按给的请求开
    func follow(_ req: PlayRequest, model: AppModel) {
        guard beganPath != req.path else { return }
        guard let cur = current, controller?.presentingViewController != nil || inPiP else {
            play(req, model: model)
            return
        }
        var next = req
        if let i = cur.queue.firstIndex(where: { $0.path == req.path }) {
            next = cur.queue[i]
            next.queue = Array(cur.queue.dropFirst(i + 1))
        }
        plog("next by watch party")
        saveProgress()
        usage.flush(player?.currentItem)
        resumeOverride = nil
        begin(next)
    }

    /// 半折面板上的「下一集」：这一集的进度照常存着（没看完不清），接着放下一集（播放器不关，盖上加载画面）
    private func playNext() {
        guard let req = current, var next = req.queue.first else { return }
        plog("next by user")
        saveProgress()
        usage.flush(player?.currentItem)
        next.queue = Array(req.queue.dropFirst())
        resumeOverride = nil
        begin(next)
    }

    private func closedByUser() {
        guard !inPiP else { return }
        plog("closed")
        // 看完了（播到片尾，或者看到 97% 以后自己关掉）：先记下是哪一部，收拾完再问要不要移除预处理数据
        let watched = watchedThrough()
        PlayerLoadingOverlay.shared.hide()
        stopRecovery()
        PlayerReconnectHUD.shared.hide(animated: false)
        gaveUp = false
        // 回到前台再问「重试」的不问了（人已经关掉了）；出错的说明照旧说
        if let w = whenActive, case .retry = w.pending { whenActive = nil }
        loadToken += 1
        saveProgress()
        giveBack()
        CloudSync.shared.progressSettled()
        player?.pause()
        PlayerSkip.shared.clear()
        trackWatch.stop(flush: true)
        detachItem()
        if let t = timeObserver { player?.removeTimeObserver(t) }
        timeObserver = nil
        controlObservation?.invalidate()
        controlObservation = nil
        playerStatusObservation?.invalidate()
        playerStatusObservation = nil
        airPlayObservation?.invalidate()
        airPlayObservation = nil
        usage.flush(nil)
        player?.replaceCurrentItem(with: nil)
        player = nil
        controller = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        nextPrefetch = nil
        current = nil
        beganPath = nil
        source = nil
        airPlayTask?.cancel()
        AirPlayServer.shared.close()
        ExternalPlayback.shared.closed()
        NotificationCenter.default.post(name: .cuvenPlayerClosed, object: nil)
        if let watched { askRemovePrecache(path: watched.path, title: watched.title) }
    }

    /// 这一部算不算看完了：播到了片尾，或者真的放起来以后、看过 97% 才自己关掉。
    /// 出错被关掉的（closing）不算：那时候已经有一个出错的提示要弹
    private func watchedThrough() -> (path: String, title: String)? {
        // 分成几段的，后面还有一段就没看完
        guard let req = current, !closing, req.queue.first?.part == nil else { return nil }
        let path = req.part?.film ?? req.path
        if endedPath == req.path { return (path, req.title) }
        guard startedPlaying, let p = player, let item = p.currentItem else { return nil }
        let pos = p.currentTime().seconds, dur = item.duration.seconds
        guard pos.isFinite, dur.isFinite, dur > 0, pos / dur > 0.97 else { return nil }
        return (path, req.title)
    }

    /// 用户要求：看完以后，这一部有预处理数据（弱网预先缓存、下载）就问要不要移除，腾出空间。
    /// 等播放器收起来再问；「保留」什么都不动。片库里没有了的不问：删了就再也看不到了
    private func askRemovePrecache(path: String, title: String) {
        guard let it = Precache.shared.item(path: path), it.bytes > 0, it.gone != true else { return }
        let size = ByteCountFormatter.string(fromByteCount: it.bytes, countStyle: .file)
        plog("ask to remove precache")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            // 这半秒里又开始放别的了、或者已经有别的提示在屏上：不问了
            guard let self, self.controller == nil, !self.inPiP,
                  Precache.shared.item(path: path) != nil,
                  let top = UIApplication.topViewController(), !(top is UIAlertController) else { return }
            let a = UIAlertController(title: L("删除下载？"),
                                      message: L("《\(title)》已看完。删除后可释放 \(size) 空间，再看时会在线播放。"),
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: L("保留"), style: .cancel))
            a.addAction(UIAlertAction(title: L("删除"), style: .destructive) { _ in
                Task { @MainActor in
                    Precache.shared.delete(path: path)
                    Haptics.success()
                }
            })
            top.present(a, animated: true)
        }
    }

    private func detachItem() {
        statusObservation?.invalidate()
        statusObservation = nil
        for o in itemObservers { NotificationCenter.default.removeObserver(o) }
        itemObservers = []
        observedItem = nil
        watchdog?.cancel()
        watchdog = nil
        airPlayWatch?.cancel()
        airPlayWatch = nil
        diagStuckSince = nil
    }

    // MARK: 播放器诊断

    /// 账户页「播放器诊断」那块要的（Core/PlayerDiagnostics.swift）：线路只给主机名，不给地址、片名、路径
    private func diagState() -> PlayerDiagState {
        var d = PlayerDiagState()
        if let s = source {
            let host = URL(string: s.base)?.host?.lowercased() ?? "?"
            // 加速入口有两种：Cloudflare 边缘入口、加速节点（VPS，「获取软件更新」下发的 pass.nodes，没下发用自带的）
            let nodes = Set(RuntimeUpdate.shared.passNodes + (RuntimeConfig.builtIn.pass?.nodes ?? []).map { $0.lowercased() })
            d.route = s.external ? (s.converted ? L("Cuven Smart Library · 转码") : "Cuven Smart Library")
                : !s.viaPass ? L("直连") : (nodes.contains(host) ? L("加速节点 \(host)") : L("入口 \(host)"))
            d.precached = s.precached
            d.compat = s.compatApplied == .off ? nil : s.compatApplied.title
            if let v = s.video {
                d.video = v.summary
                let range = (v.range ?? "").uppercased()
                d.dolbyVision = v.dvProfile != nil
                d.hdr = v.dvProfile != nil || range == "PQ" || range == "HLG" || range.contains("HDR")
            }
        } else {
            d.route = current == nil ? "—" : L("取片源中")
        }
        // 文件名里写着杜比视界 / HDR（直链没有 info.json）：取帧时按它来
        if let name = current?.name {
            let specs = FileName.specs(name)
            if specs.contains("杜比视界") { d.dolbyVision = true }
            if specs.contains("杜比视界") || specs.contains(where: { $0.hasPrefix("HDR") }) { d.hdr = true }
        }
        if external, let path = current?.path { d.reserve = ExternalPlayback.shared.reserve(path) }
        d.recovering = recovering
        d.attempt = recoverAttempts
        d.gaveUp = gaveUp
        d.reloading = reloadTask != nil
        d.stuckSeconds = diagStuckSince.map { Date().timeIntervalSince($0) }
        return d
    }

    // MARK: 半折面板自己的画中画（CuvenPlayerView 那一层画面；系统播放器的画中画在下面）

    /// 开始：收起播放器回到 App，画面在画中画里接着放（收起时不当作「关掉」）
    func panelPictureInPictureWillStart() {
        inPiP = true
        PlayerSkip.shared.check()
        // 一起看：画中画里照样同步（以前半折面板自己的画中画没告诉一起看：一起看那一层留在 App 上面，画中画也不跟着房间放 / 停）
        WatchParty.shared.pictureInPicture(true)
        plog("panel pip start")
        PlayerReconnectHUD.shared.hide(animated: false)
        if let vc = controller, vc.presentingViewController != nil { vc.dismiss(animated: true) }
    }

    /// 结束：点了「还原」的话播放器已经弹回来了；直接关掉画中画的，收拾干净
    func panelPictureInPictureDidStop() {
        inPiP = false
        WatchParty.shared.pictureInPicture(false)
        plog("panel pip stop")
        PlayerSkip.shared.check()
        if controller?.presentingViewController == nil { closedByUser() }
    }

    /// 画中画里点了「还原」：把播放器弹回来
    func panelPictureInPictureRestore(_ completion: @escaping (Bool) -> Void) {
        if let vc = controller, vc.presentingViewController == nil, let top = UIApplication.topViewController() {
            top.present(vc, animated: true) { completion(true) }
        } else {
            completion(true)
        }
    }

    // MARK: 画中画

    nonisolated func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        Task { @MainActor in
            self.inPiP = true
            PlayerSkip.shared.check()
            WatchParty.shared.pictureInPicture(true)
            self.controller?.interpolation.setPictureInPicture(true)
            self.controller?.diagnosticsHUD.setPictureInPicture(true)
            PlayerReconnectHUD.shared.hide(animated: false)
        }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        Task { @MainActor in
            self.inPiP = false
            WatchParty.shared.pictureInPicture(false)
            self.controller?.interpolation.setPictureInPicture(false)
            self.controller?.diagnosticsHUD.setPictureInPicture(false)
            PlayerSkip.shared.check()
            if self.controller?.presentingViewController == nil { self.closedByUser() }
        }
    }

    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
                                          restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            if let vc = self.controller, vc.presentingViewController == nil, let top = UIApplication.topViewController() {
                top.present(vc, animated: true) { completionHandler(true) }
            } else {
                completionHandler(true)
            }
        }
    }

    // MARK: 提示

    /// 播放器还在屏上时先把它关掉、关完再弹提示 —— 直接弹会撞上正在收起的播放器，提示根本出不来。
    /// 同一次出错可能同时来两个信号（状态 failed + 播放中断通知）：只提示一次（gaveUp）。
    /// 播放器正在弹出 / 收起（这时调 dismiss 会被系统丢掉、完成回调也不来）：等转场完了再关；关的回调 2 秒还没来也照样提示。
    /// 在后台（锁屏听声音、画中画盖在别的 App 上）：先停下，回到前台再关、再说
    private var closingAlert: (title: String, message: String)?
    private var closing: Bool { closingAlert != nil }

    /// 朋友停止分享正在放的这一部了：关掉播放器说一声
    func shareEnded(_ message: String) {
        guard isOpen || beganPath != nil else { return }
        closeThenAlert(L("无法继续播放"), message)
    }

    private func closeThenAlert(_ title: String, _ message: String) {
        PlayerLoadingOverlay.shared.hide()
        guard !gaveUp else { return }
        gaveUp = true
        stopRecovery()
        // 一起看：出错要关掉时播放器停下，不是人按的暂停，不发给大家
        WatchParty.shared.holdForSystem()
        deliverClose(title, message, gen: closeGen, waits: 0)
    }

    private func deliverClose(_ title: String, _ message: String, gen: Int, waits: Int) {
        guard gen == closeGen else { return }
        if UIApplication.shared.applicationState != .active {
            player?.pause()
            whenActive = (pending: Pending.alert(title: title, message: message), gen: gen)
            return
        }
        guard let vc = controller, let presenter = vc.presentingViewController, !inPiP else {
            if inPiP {
                player?.pause()
            } else if controller != nil {
                // 播放器没弹出来（找不到能弹的页面）：照关掉收拾，发 .cuvenPlayerClosed——
                // PassPro、NetworkAuto、Precache 靠它知道播放器关了（不然测速、后台下载一直让路）
                closedByUser()
            }
            alert(title, message)
            return
        }
        if waits < 10, vc.isBeingPresented || vc.isBeingDismissed || vc.transitionCoordinator != nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                self?.deliverClose(title, message, gen: gen, waits: waits + 1)
            }
            return
        }
        closingAlert = (title: title, message: message)
        // 从弹出它的那一页收：播放器上面还盖着别的（字幕 / 音轨菜单、隔空播放的选择）时，收掉的是播放器而不是那一层
        presenter.dismiss(animated: true) { [weak self] in self?.flushClosingAlert(gen) }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, gen == self.closeGen, self.closingAlert != nil else { return }
            // 收起被系统丢掉了（完成回调没来，播放器还在屏上）：不带动画再收一次；再不行也照样提示
            if let vc = self.controller, let pr = vc.presentingViewController, !vc.isBeingDismissed, !self.inPiP {
                pr.dismiss(animated: false) { [weak self] in self?.flushClosingAlert(gen) }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self.flushClosingAlert(gen)
        }
    }

    private func flushClosingAlert(_ gen: Int) {
        guard gen == closeGen, let a = closingAlert else { return }
        closingAlert = nil
        alert(a.title, a.message)
    }

    private func alert(_ title: String, _ message: String) {
        // 遥测：给人看的播放错误（最终提示，重试那几次不算）
        if !external {
            Telemetry.shared.count(.error)
            Telemetry.shared.event("error", title)
        }
        Haptics.error()
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("好"), style: .default))
        UIApplication.topViewController()?.present(a, animated: true)
    }
}


extension UIApplication {
    @MainActor
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var vc = window?.rootViewController
        while let p = vc?.presentedViewController, !p.isBeingDismissed { vc = p }
        return vc
    }
}

enum Haptics {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "haptics") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "haptics") }
    }

    @MainActor static func light() { guard enabled else { return }; UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    @MainActor static func selection() { guard enabled else { return }; UISelectionFeedbackGenerator().selectionChanged() }
    @MainActor static func success() { guard enabled else { return }; UINotificationFeedbackGenerator().notificationOccurred(.success) }
    @MainActor static func error() { guard enabled else { return }; UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

extension Notification.Name {
    /// 播放器盖上来 / 关掉：资料库那段静音预告片跟着停 / 接着放
    static let cuvenPlayerPresented = Notification.Name("cuven.player.presented")
    static let cuvenPlayerClosed = Notification.Name("cuven.player.closed")
}


/// 放不了的时候给人看的话（F87：说清楚哪里不行、该怎么办）。常见的几种按错误码说；认不出来的返回 nil，用系统的说明。
/// 系统的说明常常只有一句「无法完成操作」：比如 CI 的模拟器上 4K HDR（HEVC 10 bit、PQ）的片子报 AVFoundation -11868
///（没有这块屏幕放得了的码流），外接显示器、隔空播放到不支持 HDR 的电视上也是这一个
enum PlayerErrorText {
    /// 出错的大类：网络 / HTTP（自动恢复，兼容档位不动）、格式（起播前往上试兼容、换版本）、媒体服务重置（换播放器）、认不出来的
    enum Kind: String {
        case transport, format, mediaServices, other
    }

    /// 这个错和它底下的每一层（NSUnderlyingErrorKey，和 NSMultipleUnderlyingErrorsKey 里的几个）：
    /// 播放器的错常常是 AVFoundation 包着 CoreMedia、CoreMedia 再包着网络错，真正的原因在最底下
    static func chain(_ error: Error?) -> [NSError] {
        guard let e = error as NSError? else { return [] }
        var out: [NSError] = []
        var queue: [NSError] = [e]
        while !queue.isEmpty, out.count < 12 {
            let x = queue.removeFirst()
            out.append(x)
            if let u = x.userInfo[NSUnderlyingErrorKey] as? NSError { queue.append(u) }
            if let many = x.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] { queue.append(contentsOf: many) }
        }
        return out
    }

    /// 诊断日志用：每一层的域和代码（不带说明文字：里面可能有地址）
    static func code(_ error: Error?) -> String {
        let all = chain(error)
        return all.isEmpty ? "-" : all.map { "\($0.domain) \($0.code)" }.joined(separator: " ← ")
    }

    /// 一定是网络的：系统的网络错、连接被重置、CFNetwork
    private static func isNetworkDomain(_ domain: String) -> Bool {
        domain == NSURLErrorDomain || domain == NSPOSIXErrorDomain || domain == "kCFErrorDomainCFNetwork"
    }

    /// CoreMedia 里取数据那一类：HTTP 状态（-12938、-12660、-12661）、没回应 / 播放列表没按时取到（-12889、-16839、-12886、-12888）、
    /// 分段比标的码率大（线路太慢，-12318）、取数据出错（-12645）
    private static let transportMediaCodes: Set<Int> = [-12938, -12660, -12661, -12889, -16839, -12886, -12888, -12318, -12645]

    private static func isMediaTransport(_ domain: String, _ code: Int) -> Bool {
        (domain == "CoreMediaErrorDomain" || domain == NSOSStatusErrorDomain) && transportMediaCodes.contains(code)
    }

    /// 播放器错误日志里紧挨着出错的最后两条有没有网络 / HTTP 的（HTTP 失败的那条带着状态码；说明文字只拿来分类，不记）。
    /// 只看 20 秒内的：早些时候一条不相干的（比如外挂字幕 502）不能把格式的问题算成网络的，那样兼容就不往上试了
    @MainActor private static func loggedTransport(_ item: AVPlayerItem?) -> Bool {
        guard let events = item?.errorLog()?.events else { return false }
        let now = Date()
        return events.suffix(2).contains { ev in
            if let d = ev.date, now.timeIntervalSince(d) > 20 { return false }
            if (400..<600).contains(ev.errorStatusCode) { return true }
            if ev.errorComment?.hasPrefix("HTTP") == true { return true }
            return isNetworkDomain(ev.errorDomain) || isMediaTransport(ev.errorDomain, ev.errorStatusCode)
        }
    }

    /// 这次出错是哪一类：整条错误链加上 item 的错误日志一起看
    @MainActor static func kind(_ error: Error?, item: AVPlayerItem?) -> Kind {
        let all = chain(error)
        // 媒体服务重置：播放器本身不能用了
        if all.contains(where: { $0.domain == AVFoundationErrorDomain && $0.code == AVError.Code.mediaServicesWereReset.rawValue }) {
            return .mediaServices
        }
        // 这块屏放不了这种画面：一定是格式的问题
        if noCompatibleAlternates(error) { return .format }
        // 底下是网络错（连不上、断了、超时、连接被重置）：外面那层说「格式认不出」也是因为没取到
        if all.contains(where: { isNetworkDomain($0.domain) }) { return .transport }
        if isFormat(error) { return .format }
        if all.contains(where: { isMediaTransport($0.domain, $0.code) }) || loggedTransport(item) { return .transport }
        return .other
    }

    /// 系统说没有这块屏放得了的版本（-11868：系统照主列表里的规格挑，连解码都不试）
    static func noCompatibleAlternates(_ error: Error?) -> Bool {
        chain(error).contains {
            $0.domain == AVFoundationErrorDomain && $0.code == AVError.Code.noCompatibleAlternatesForExternalDisplay.rawValue
        }
    }

    /// 格式上的问题（屏幕 / 解码器放不了这种画面）：换版本才有用
    static func isFormat(_ error: Error?) -> Bool {
        let codes: [AVError.Code] = [.noCompatibleAlternatesForExternalDisplay, .decoderNotFound, .decodeFailed,
                                     .undecodableMediaData, .fileFormatNotRecognized, .failedToParse]
        let format = Set(codes.map(\.rawValue))
        return chain(error).contains { $0.domain == AVFoundationErrorDomain && format.contains($0.code) }
    }

    /// 现在接着外接显示器（或镜像），或者声音 / 画面在隔空播放
    @MainActor static var externalScreen: Bool {
        UIApplication.shared.openSessions.contains { $0.role == .windowExternalDisplayNonInteractive }
            || AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    /// triedEnhanced：这一次真的按增强兼容改过标记（不是只打算改）
    @MainActor static func message(_ error: Error?, triedEnhanced: Bool = false) -> String? {
        // 外面一层常常是笼统的 AVFoundation 错误，真正的原因（网络断了、超时）在底下几层：先看有没有网络的
        let all = chain(error)
        for x in all where x.domain == NSURLErrorDomain {
            switch x.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
                return L("未接入互联网。请检查网络连接后重试。")
            case NSURLErrorTimedOut:
                return L("连接超时。请稍后再试。")
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                return L("无法连接服务器。请稍后再试。")
            default:
                break
            }
        }
        for x in all {
            if x.domain == AVFoundationErrorDomain, let code = AVError.Code(rawValue: x.code) {
                switch code {
                case .noCompatibleAlternatesForExternalDisplay:
                    // 真的接着外接屏 / 在隔空播放才这么说；别的时候是这台设备的屏（播放器已经按增强兼容、换版本都试过了）
                    if externalScreen {
                        return L("外接显示器不支持这部影片的画面格式。请断开外接显示器或停止隔空播放后再试。")
                    }
                    // 「改进兼容性」只有旧机型有（别的机型「我的」里没有这一组，不指过去）
                    if triedEnhanced || !Compat.legacyDevice {
                        return L("此设备不支持这部影片的画面格式。请在详情页选择规格较低的版本。")
                    }
                    return L("此设备不支持这部影片的画面格式。可在「我的 › 改进兼容性」中选择「增强」，或在详情页选择规格较低的版本。")
                case .decoderNotFound, .decodeFailed, .undecodableMediaData, .fileFormatNotRecognized:
                    return L("此设备不支持这部影片的视频格式。")
                default:
                    break
                }
            }
        }
        return nil
    }
}
