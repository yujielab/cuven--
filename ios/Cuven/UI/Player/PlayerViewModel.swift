import AVFoundation
import AVKit
import CuvenLighting
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - 播放面板的状态（MVVM 的 ViewModel）
//
// 半折播放器（PlayerTabletop.swift）和光影实验室（PlayerLab.swift）共用：
//   · 正在放什么：片名、第几集、画面、后面还有没有下一集，下面那块（简介 / InSight / 继续观看 / 推荐）的内容；
//   · 播放状态：放着没有、位置、时长、音量——面板出来时每 0.25 秒跟播放器对一次（只有值变了才写，SwiftUI 不会每帧刷新）；
//   · 面板自己的状态：Touch Bar 上正长按展开着哪一颗、屏幕方向锁、拖进度条、静音、闲置时淡出；
//   · 画中画、铰链角度（iOS 27.1 的 onHingeChange 喂进来）。光影的模式和微调在 CinematicLightingSettings。
// 光影引擎本身（CuvenLighting 框架）不在这里：面板把播放器、卡片位置、设置交给它，它自己按显示刷新率画。

@MainActor
@Observable
final class CuvenPlayerViewModel {
    // 放的是哪一部（PlayerCoordinator 每开始一集写一次）
    var title = ""
    var subtitle: String?
    var artwork: String?
    var hasNext = false
    /// 下一集叫什么（「第 3 集」）：继续观看那一排打头的「下一集」卡
    var nextLabel: String?
    /// 片源的动态范围（服务器的 info.json、文件名）：HDR / 杜比视界的片子光影不取画面的帧（取了会改变屏上的画面：
    /// 用户真机截图，杜比视界 5 变成一片绿和品红），改用这一集的剧照打光
    var sourceRange: LightingSourceRange = .unknown
    /// HDR 的片源怎么读（服务器 info.json 的杜比视界档位和动态范围）：5 档是 IPT，8 档读它的 HDR10 / HLG 基础层。
    /// 光影实时取 HDR 帧时按这个转颜色（以前只看编码名 dvh1 就当 5 档，8 档的片子光成了绿的）
    var hdrFormat: LightingHDRFormat?
    /// 倒影光取关键帧的地方（LightingKeyframes）：直链的地址或服务器上的 HLS 主列表；光影接不了画面的帧时（HDR / 杜比视界）
    /// 每隔一会儿从这里取一张「当前时刻之前最近的关键帧」打光，不碰正在放的那个 item
    var keyframeSource: LightingKeyframes.Source?

    /// 横着的折痕（半折）；没有：nil
    private(set) var fold: CGRect?
    /// 这一次半折里点了「全屏」
    private(set) var fullscreen = false
    /// 面板在用（半折时；实验室里一直是）
    private(set) var active = false
    /// 播放器在屏上、App 在前台：才挂面板那一层画面（画中画时也挂着）
    var visible = true

    private(set) var playing = false
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var rate: Float = 1
    /// 拖着进度条时指着的位置（松手才跳过去）
    var scrub: Double?
    /// 「锁定屏幕」：这一页的方向锁在按下时的方向，转动设备不跟着转（用户要求）
    private(set) var orientationLocked = false
    /// Touch Bar 上展开着的那一颗（长按 → 展开 → 滑动 → 松开；或者点按 → 展开 → 点按 / 滑动选 → 收回）；展开着不进闲置
    private(set) var barMorph: TouchBarKey?
    var brightness: Double = 0.5
    /// 声音那一颗点一下：静音（这个播放器的，不动系统音量）
    private(set) var muted = false
    /// 字幕那一颗点一下关掉、再点一下开回关之前那一条
    @ObservationIgnored private var lastSubtitlePick = 0
    /// 系统音量（和侧边的音量键同一个）
    private(set) var volume: Double = 0.5
    private(set) var audioNames: [String] = []
    private(set) var subtitleNames: [String] = []
    private(set) var audioPick = -1
    /// -1：字幕关着
    private(set) var subtitlePick = -1
    /// 闲置 5 秒（放着、没在拖、Touch Bar 没展开滑杆 / 选项）：符号和卡片淡出，面板上画面的光照常
    private(set) var controlsVisible = true
    private(set) var pipPossible = false
    private(set) var pipActive = false

    /// 铰链读数（度）：系统报了才有
    var hardwareFold: Double?

    // Touch Bar 下面那块（PlayerInfoDeck）：PlayerCoordinator 每开始一集写一次
    var info = PlayerInfo()
    var continueItems: [PlayerShelfItem] = []
    var recommendations: [PlayerShelfItem] = []
    /// 想看里有的（推荐卡上「＋ 想看」/「已在想看」）
    var watchlisted: Set<String> = []
    var deckTab: PlayerDeckTab = .continueWatching

    @ObservationIgnored weak var player: AVPlayer?
    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var onNext: (() -> Void)?
    @ObservationIgnored var onActiveChange: ((Bool) -> Void)?
    /// 画中画开始 / 结束、要回到播放器（半折播放器交给 PlayerCoordinator 处理；实验室里不用）
    @ObservationIgnored var onPiPWillStart: (() -> Void)?
    @ObservationIgnored var onPiPDidStop: (() -> Void)?
    @ObservationIgnored var onPiPRestore: ((@escaping (Bool) -> Void) -> Void)?
    /// 「锁定屏幕」：锁 / 解开这一页的方向（CuvenPlayerViewController 接着）
    @ObservationIgnored var onOrientationLock: ((Bool) -> Void)?
    /// 下面那块的按钮：前往节目、放继续观看里的一部、加进 / 移出想看
    @ObservationIgnored var onGoToShow: (() -> Void)?
    @ObservationIgnored var onPlayItem: ((PlayerShelfItem) -> Void)?
    @ObservationIgnored var onToggleWatchlist: ((PlayerShelfItem) -> Void)?
    /// 点了推荐里的一部：放它
    @ObservationIgnored var onOpenRecommendation: ((PlayerShelfItem) -> Void)?
    /// 截图用（DEBUG 的 -CuvenTabletop）：不接播放器，按钮只改面板上的样子
    @ObservationIgnored var preview = false
    /// 设置页里的预览：符号一直显示（不进闲置）
    @ObservationIgnored var keepsControlsVisible = false
    /// 退到后台时由面板这一层画面自动进画中画（半折播放时：那时系统播放器那一层不接画面）
    @ObservationIgnored var automaticPictureInPicture = false
    /// 光影设置开着（剧集信息卡点开的弹窗）：不进闲置
    @ObservationIgnored private var settingsOpen = false
    @ObservationIgnored weak var pipController: AVPictureInPictureController?

    @ObservationIgnored private var standalone = false
    @ObservationIgnored private var timeToken: Any?
    @ObservationIgnored private weak var timePlayer: AVPlayer?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var volumeObservation: NSKeyValueObservation?
    @ObservationIgnored private var audioGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var legibleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var audioOptions: [AVMediaSelectionOption] = []
    @ObservationIgnored private var subtitleOptions: [AVMediaSelectionOption] = []
    @ObservationIgnored private var idleTask: Task<Void, Never>?

    // MARK: 折痕 / 启用

    func setFold(_ f: CGRect?) {
        guard f != fold else { return }
        // 合上 / 摊平：「全屏」只管这一次半折，下次半折又是上下两块
        if f == nil { fullscreen = false }
        fold = f
        update()
    }

    /// 「全屏」：退出半折的版面回到系统播放器全屏，方向回到原来的规则（解开这里的方向锁）
    func goFullscreen() {
        setOrientationLock(false)
        fullscreen = true
        update()
    }

    /// 实验室：不看折痕，一直在用
    func activateStandalone() {
        standalone = true
        update()
    }

    func deactivateStandalone() {
        standalone = false
        update()
    }

    private func update() {
        let now = standalone || (fold != nil && !fullscreen)
        guard now != active else { return }
        active = now
        barMorph = nil
        if !now { setOrientationLock(false) }
        scrub = nil
        controlsVisible = true
        if now { bind(); poke() } else { unbind(); idleTask?.cancel() }
        onActiveChange?(now)
    }

    // MARK: 播放状态（面板出来时每 0.25 秒一次）

    private func bind() {
        // 先拆干净再挂（以前放在挂音量的后面，刚挂上的又被拆掉：半折时按音量键，面板上的音量不跟着动）
        unbind()
        brightness = Double(Self.screen?.brightness ?? 0.5)
        volume = SystemVolume.current
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] s, _ in
            let v = Double(s.outputVolume)
            Task { @MainActor [weak self] in
                guard let self, abs(self.volume - v) > 0.001 else { return }
                // 静音着又按了音量加：是想听见，和系统的播放器一样取消静音
                if v > self.volume, self.muted { self.setMuted(false) }
                self.volume = v
            }
        }
        if preview {
            playing = true
            duration = 2_700
            position = 277
            audioNames = [L("国语"), "English"]
            subtitleNames = [L("简体中文"), "English"]
            audioPick = 0
            subtitlePick = 0
            return
        }
        guard let p = player else { return }
        timePlayer = p
        timeToken = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        statusObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        // 换了一集 / 换了片源：音轨和字幕重新读
        itemObservation = p.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
                self?.loadTracks()
            }
        }
        refresh()
        loadTracks()
    }

    /// 实验室换了播放器（换了本机视频）
    func rebind() {
        if active { bind() }
    }

    private func unbind() {
        volumeObservation?.invalidate()
        volumeObservation = nil
        if let t = timeToken { timePlayer?.removeTimeObserver(t) }
        timeToken = nil
        timePlayer = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemObservation?.invalidate()
        itemObservation = nil
    }

    private func refresh() {
        guard !preview, let p = player else { return }
        let isPlaying = p.timeControlStatus != .paused
        if playing != isPlaying {
            playing = isPlaying
            poke()
        }
        if rate != p.defaultRate { rate = p.defaultRate }
        let d = p.currentItem?.duration.seconds ?? 0
        let dur = d.isFinite && d > 0 ? d : 0
        if duration != dur { duration = dur }
        let t = p.currentTime().seconds
        let pos = t.isFinite ? max(0, t) : 0
        if position != pos { position = pos }
    }

    /// 片源里的音轨、字幕（强制字幕不列：那是跟着音轨自动出的）
    private func loadTracks() {
        guard !preview, let item = player?.currentItem else {
            audioNames = []
            subtitleNames = []
            return
        }
        let asset = item.asset
        Task { @MainActor [weak self, weak item] in
            let a = try? await asset.loadMediaSelectionGroup(for: .audible)
            let l = try? await asset.loadMediaSelectionGroup(for: .legible)
            guard let self, let item, item === self.player?.currentItem else { return }
            self.audioGroup = a
            self.legibleGroup = l
            self.audioOptions = a?.options ?? []
            self.subtitleOptions = (l?.options ?? []).filter { !TrackPrefs.isForced($0) }
            self.audioNames = Self.trackLabels(self.audioOptions)
            self.subtitleNames = Self.trackLabels(self.subtitleOptions)
            self.syncPicks()
        }
    }

    /// Touch Bar 上念的轨道名：系统的名字，加上听障字幕、口述影像、智能字幕的说明；同名的按顺序编号（「English 2」）
    private static func trackLabels(_ options: [AVMediaSelectionOption]) -> [String] {
        let names = options.map { trackLabel($0) }
        var seen: [String: Int] = [:]
        return names.map { n in
            guard names.filter({ $0 == n }).count > 1 else { return n }
            seen[n, default: 0] += 1
            return seen[n] == 1 ? n : "\(n) \(seen[n] ?? 1)"
        }
    }

    private static func trackLabel(_ o: AVMediaSelectionOption) -> String {
        var name = trackName(o).trimmingCharacters(in: .whitespaces)
        // Worker 在线找来的字幕叫「简体中文-(智能)」（旧的写「（在线）」）：统一成「简体中文（智能）」
        if TrackPrefs.isOnline(o) {
            for tail in ["-(智能)", "(智能)"] where name.hasSuffix(tail) {
                name = String(name.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
            }
            if let r = name.range(of: "（在线") { name = String(name[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
            let base: String = name.isEmpty ? L("字幕") : L10n.t(name)
            return L("\(base)（智能）")
        }
        if name.isEmpty { name = o.locale.flatMap { L10n.locale.localizedString(forIdentifier: $0.identifier) } ?? L("未知") }
        let lower = name.lowercased()
        // 片源、Worker 起的中文名（「国语」「简体中文」）：英文表里有的，英文界面下换成英文；没有的照原样
        let shown: String = L10n.t(name)
        if o.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility),
           !lower.contains("sdh"), !lower.contains("cc"), !name.contains("听障") {
            return L("\(shown)（听障）")
        } else if o.hasMediaCharacteristic(.describesVideoForAccessibility), !lower.contains(" ad"), !name.contains("口述") {
            return L("\(shown)（口述影像）")
        }
        return shown
    }

    /// 轨道的名字。中文界面和以前一样用 o.displayName。
    /// 英文界面：片源、Worker 起了名字的照用；没起名字的（直连的 MP4 常这样）是系统按语种拼出来的、跟的是手机的语言，
    /// 改成按界面语言拼
    private static func trackName(_ o: AVMediaSelectionOption) -> String {
        if L10n.isEnglish, !o.commonMetadata.contains(where: { $0.commonKey == .commonKeyTitle }) {
            return o.displayName(with: L10n.locale)
        }
        return o.displayName
    }

    private func syncPicks() {
        guard let item = player?.currentItem else { return }
        let sel = item.currentMediaSelection
        audioPick = audioGroup.flatMap { g in sel.selectedMediaOption(in: g).flatMap { audioOptions.firstIndex(of: $0) } } ?? -1
        subtitlePick = legibleGroup.flatMap { g in sel.selectedMediaOption(in: g).flatMap { subtitleOptions.firstIndex(of: $0) } } ?? -1
    }

    // MARK: 闲置

    /// 有人碰了面板（或者状态变了）：符号回来，5 秒后再看要不要淡出
    func poke() {
        if !controlsVisible { controlsVisible = true }
        idleTask?.cancel()
        guard active, !preview, !keepsControlsVisible else { return }
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled else { return }
            // 读屏、切换控制开着时不自己淡出：控件一藏，读屏的焦点和切换控制的扫描就落空了（HIG Accessibility）
            let assistive = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
            if self.playing, self.scrub == nil, !self.settingsOpen, self.barMorph == nil, !assistive {
                self.controlsVisible = false
            }
        }
    }

    func setSettingsOpen(_ open: Bool) {
        settingsOpen = open
        poke()
    }

    // MARK: 按钮

    func togglePlay() {
        Haptics.light()
        poke()
        if preview { playing.toggle(); return }
        guard let p = player else { return }
        if p.timeControlStatus == .paused { p.play() } else { p.pause() }
        refresh()
    }

    func skip(_ seconds: Double) {
        Haptics.selection()
        poke()
        seek(to: position + seconds)
    }

    func seek(to t: Double) {
        let x = duration > 1 ? min(max(0, t), duration - 1) : max(0, t)
        position = x
        guard !preview, let p = player else { return }
        p.seek(to: CMTime(seconds: x, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// 「从头开始」
    func restart() {
        Haptics.light()
        poke()
        seek(to: 0)
        if preview { playing = true; return }
        player?.play()
    }

    func setBrightness(_ v: Double) {
        let x = min(max(v, 0), 1)
        brightness = x
        Self.screen?.brightness = CGFloat(x)
    }

    func setVolume(_ v: Double) {
        let x = min(max(v, 0), 1)
        volume = x
        if muted { setMuted(false) }
        if !preview { SystemVolume.set(x) }
    }

    func toggleMute() {
        Haptics.light()
        setMuted(!muted)
        poke()
    }

    private func setMuted(_ on: Bool) {
        muted = on
        if !preview { player?.isMuted = on }
    }

    /// 字幕关 ↔ 开（开回关之前那一条；以前没开过就开第一条）
    func toggleSubtitles() {
        Haptics.selection()
        if subtitlePick >= 0 {
            lastSubtitlePick = subtitlePick
            selectSubtitle(-1)
        } else if !subtitleNames.isEmpty {
            selectSubtitle(min(lastSubtitlePick, subtitleNames.count - 1))
        }
        poke()
    }

    func selectAudio(_ i: Int) {
        audioPick = i
        guard let g = audioGroup, audioOptions.indices.contains(i), let item = player?.currentItem else { return }
        item.select(audioOptions[i], in: g)
        syncPicks()
    }

    func selectSubtitle(_ i: Int) {
        subtitlePick = i
        guard let g = legibleGroup, let item = player?.currentItem else { return }
        if subtitleOptions.indices.contains(i) {
            item.select(subtitleOptions[i], in: g)
        } else if g.allowsEmptySelection {
            item.select(nil, in: g)
        }
        syncPicks()
    }

    /// 「锁定屏幕」：方向锁在现在这个方向（再按解开）
    func toggleOrientationLock() {
        Haptics.light()
        setOrientationLock(!orientationLocked)
        poke()
    }

    private func setOrientationLock(_ on: Bool) {
        guard on != orientationLocked else { return }
        orientationLocked = on
        onOrientationLock?(on)
    }

    // MARK: Touch Bar

    /// Touch Bar 上点开着的那一颗：面板上空的地方点一下就收回（PlayerTouchBar 看着这个数）
    private(set) var barCollapseRequest = 0

    func collapseBar() {
        guard barMorph != nil else { return }
        barCollapseRequest += 1
    }

    /// Touch Bar 上开始 / 结束长按展开（PlayerTouchBar 报过来）
    func setBarMorph(_ k: TouchBarKey?) {
        guard k != barMorph else { return }
        barMorph = k
        if k == .brightness { brightness = Double(Self.screen?.brightness ?? CGFloat(brightness)) }
        if k == .volume { volume = SystemVolume.current }
        poke()
    }

    // MARK: 下面那块

    func selectDeckTab(_ t: PlayerDeckTab) {
        guard t != deckTab else { return }
        Haptics.selection()
        deckTab = t
        poke()
    }

    // MARK: 画中画（面板自己那一层画面；系统播放器那一层的画中画照旧由系统处理）

    func setPiPPossible(_ on: Bool) {
        if pipPossible != on { pipPossible = on }
    }

    func startPiP() {
        Haptics.light()
        guard let c = pipController, c.isPictureInPicturePossible else { return }
        c.startPictureInPicture()
    }

    func pipWillStart() {
        pipActive = true
        onPiPWillStart?()
    }

    func pipDidStop() {
        pipActive = false
        onPiPDidStop?()
    }

    func pipRestore(_ completion: @escaping (Bool) -> Void) {
        if let onPiPRestore { onPiPRestore(completion) } else { completion(true) }
    }

    private static var screen: UIScreen? { VideoOrientation.activeScene?.screen }
}

/// 系统音量：读 AVAudioSession 的 outputVolume；设只能经过一个 MPVolumeView（面板里藏着一个，见 HiddenVolumeView）
@MainActor
enum SystemVolume {
    private static weak var view: MPVolumeView?

    static var current: Double { Double(AVAudioSession.sharedInstance().outputVolume) }

    static func register(_ v: MPVolumeView) { view = v }

    static func set(_ x: Double) {
        guard let slider = view?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.setValue(Float(x), animated: false)
        slider.sendActions(for: .valueChanged)
    }
}

/// 面板里藏着的那个 MPVolumeView：系统音量要经过它设；它在屏上时系统的音量提示也不弹出来
struct HiddenVolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        v.alpha = 0.011
        v.isUserInteractionEnabled = false
        SystemVolume.register(v)
        return v
    }

    func updateUIView(_ v: MPVolumeView, context: Context) {
        SystemVolume.register(v)
    }
}
