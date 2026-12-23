import AVFoundation
import SwiftUI
import UIKit

// MARK: - 「跳过片头」「跳过片尾」「下一集」和章节
//
// 前情提要、广告也有各自的（Jellyfin 标的）。账户页「自动跳过片头」开着的，放到片头、前情提要自己跳过去（ExternalAutoSkip），
// 右下出一颗「返回片头」，五秒后收起；一起看里不自己跳：不能替大家拖进度。
// 标记是用户自己那台服务器给的（ExternalPlayback.chapters）；什么时候出、什么时候收在 ExternalMarks 里算，这里只管看着播放器。
// 三处画面各挂同一个按钮：系统播放器（PlayerSkipChrome）、半折面板的画面、3D 光学重建（PlayerSkipButton）。
// 点了就是 player.seek：一起看会当成本人拖了进度，大家一起跳。
// 画面在电视上、小窗里时不出，回来再对一次。没有标记的（片库自己的片子都是）什么都不出

@MainActor
@Observable
final class PlayerSkip {
    static let shared = PlayerSkip()

    enum Kind: Equatable {
        case intro(Double), recap(Double), ad(Double), credits, next
        /// 刚自己跳过了片头：回到第几秒
        case back(Double)

        var title: String {
            switch self {
            case .intro: return L("跳过片头")
            case .recap: return L("跳过前情提要")
            case .ad: return L("跳过广告")
            case .back: return L("返回片头")
            case .credits: return L("跳过片尾")
            case .next: return L("下一集")
            }
        }

        var symbol: String {
            switch self {
            case .next: return "forward.end.fill"
            case .back: return "backward.fill"
            default: return "forward.fill"
            }
        }

        var isBack: Bool {
            if case .back = self { return true }
            return false
        }
    }

    /// 后面接着什么：没有、下一集、这部片的下一段（片尾不在这儿，不出按钮）
    enum After { case nothing, episode, part }

    private(set) var kind: Kind?
    /// 出来几秒没人点：淡一些，不抢画面
    private(set) var dimmed = false
    private(set) var chapters: [ExternalMarks.Chapter] = []
    /// 正在放第几章
    private(set) var chapter: Int?

    @ObservationIgnored var after: () -> After = { .nothing }
    @ObservationIgnored var onNext: () -> Void = {}
    /// 系统播放器上的那个按钮（UIKit）跟着变
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var path: String?
    /// 问到的标记；nil = 还没问到
    @ObservationIgnored private var list: [ExternalChapter]?
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var marks: ExternalMarks?
    @ObservationIgnored private var edgeToken: Any?
    @ObservationIgnored private weak var edgePlayer: AVPlayer?
    @ObservationIgnored private var notes: [NSObjectProtocol] = []
    @ObservationIgnored private var dimTask: Task<Void, Never>?
    /// 账户页「自动跳过片头」
    nonisolated static let autoKey = "auto_skip_intro"
    @ObservationIgnored private var auto = ExternalAutoSkip()
    /// 跳过以后又回来看片头的那几集：这回打开 App 不再替它跳
    @ObservationIgnored private var refused: Set<String> = []
    /// 自己正在跳到哪儿：这一下不算人拖的
    @ObservationIgnored private var leap: Double?
    /// 刚说进度跳了，还不知道跳到哪儿、是不是人拖的：到这一刻以前不自己跳
    @ObservationIgnored private var unsure = Date.distantPast
    @ObservationIgnored private var backTask: Task<Void, Never>?

    // MARK: 跟着播放器

    /// 挂上了一个片源。同一集换片源（自动恢复、换兼容档）：标记接着用，不再问
    func follow(_ p: AVPlayer, item it: AVPlayerItem, path new: String) {
        detach()
        player = p
        item = it
        guard new != path else { return arrange() }
        clear()
        path = new
        player = p
        item = it
        if refused.contains(new) { auto.refuse() }
        guard ExternalPath.isExternal(new) else { return }
        asking = Task { [weak self] in
            let got = await ExternalPlayback.shared.chapters(new)
            guard let self, !Task.isCancelled, self.path == new else { return }
            self.list = got
            self.arrange()
        }
    }

    /// 片源可以播了（片长这时才知道）
    func ready() { if marks == nil { arrange() } }

    /// 换集、关掉播放器
    func clear() {
        detach()
        asking?.cancel()
        asking = nil
        path = nil
        list = nil
        auto = ExternalAutoSkip()
        if !chapters.isEmpty { chapters = [] }
        if chapter != nil { chapter = nil }
        set(nil)
    }

    private func detach() {
        if let t = edgeToken { edgePlayer?.removeTimeObserver(t) }
        edgeToken = nil
        for n in notes { NotificationCenter.default.removeObserver(n) }
        notes = []
        marks = nil
        player = nil
        item = nil
        leap = nil
        backTask?.cancel()
        backTask = nil
    }

    private func arrange() {
        guard marks == nil, let list, !list.isEmpty, let p = player, let it = item, it.status == .readyToPlay else { return }
        let m = ExternalMarks(list, duration: it.duration.seconds)
        guard !m.edges.isEmpty else { return }
        marks = m
        if chapters != m.chapters { chapters = m.chapters }
        let nc = NotificationCenter.default
        // 放到那几处时叫一声；拖了进度、换了速度再对一次
        edgePlayer = p
        edgeToken = p.addBoundaryTimeObserver(forTimes: m.edges.map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }, queue: .main) { [weak self] in
            Task { @MainActor [weak self] in self?.check() }
        }
        notes = [
            nc.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: it, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.unsure = Date().addingTimeInterval(1)
                    self?.check()
                    // 有时候说跳了的那一刻，读出来的还是旧位置
                    try? await Task.sleep(for: .milliseconds(400))
                    self?.moved()
                    self?.check()
                }
            },
            nc.addObserver(forName: AVPlayer.rateDidChangeNotification, object: p, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.check() }
            },
        ]
        check(fresh: true)
    }

    /// 进度跳了一下，看清楚跳到哪儿了：人拖的才记
    private func moved() {
        unsure = .distantPast
        guard let p = player, let it = item, p.currentItem === it, !PlayerCoordinator.shared.isPreparingStart else { return }
        let t = p.currentTime().seconds
        if let l = leap {
            // 自己跳的还没跳完
            if abs(t - l) < 2 { leap = nil }
            return
        }
        auto.jumped(to: t)
        if auto.isOver, let path { refused.insert(path) }
        if auto.isOver, kind?.isBack == true { set(nil) }
    }

    /// 现在该出哪个。fresh：标记刚到手
    func check(fresh: Bool = false) {
        guard let m = marks, let p = player, let it = item, p.currentItem === it else { return set(nil) }
        // 正要跳到上次的位置：先不看
        guard !PlayerCoordinator.shared.isPreparingStart else { return }
        let t = p.currentTime().seconds
        let now = m.chapter(at: t)
        if chapter != now { chapter = now }
        guard !p.isExternalPlaybackActive, !PlayerCoordinator.shared.isInPictureInPicture else { return set(nil) }
        if leap == nil, Date() >= unsure, p.rate > 0, UserDefaults.standard.bool(forKey: Self.autoKey), !WatchParty.shared.inRoom, let r = auto.skip(at: t, m, fresh: fresh) {
            return pass(r, p)
        }
        // 「返回片头」在的那几秒不换别的
        if kind?.isBack == true { return }
        switch m.prompt(at: t) {
        case .intro(let end)?: set(.intro(end))
        case .recap(let end)?: set(.recap(end))
        case .ad(let end)?: set(.ad(end))
        case .credits?:
            switch after() {
            case .nothing: set(.credits)
            case .episode: set(.next)
            case .part: set(nil)
            }
        case nil: set(nil)
        }
    }

    /// 自己跳过去，留一颗「返回片头」
    private func pass(_ r: ClosedRange<Double>, _ p: AVPlayer) {
        leap = r.upperBound
        p.seek(to: CMTime(seconds: r.upperBound, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 说跳了的那条通知可能晚一点才来
                try? await Task.sleep(for: .seconds(1))
                self.leap = nil
                // 没跳完，人又拖走了
                if !done { self.moved() }
            }
        }
        set(.back(r.lowerBound))
        backTask?.cancel()
        backTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.kind?.isBack == true else { return }
            self.set(nil)
            self.check()
        }
    }

    private func set(_ k: Kind?) {
        guard k != kind else { return }
        // 按钮在、只是字换了（下一季刚问到）：不重新亮
        let appears = kind == nil || k?.isBack == true
        kind = k
        if k == nil || appears {
            dimTask?.cancel()
            if dimmed { dimmed = false }
        }
        if let k, appears {
            UIAccessibility.post(notification: .announcement, argument: k.isBack ? L("已跳过片头") : k.title)
            dimTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled, self.kind != nil, !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
                self.dimmed = true
                self.onChange?()
            }
        }
        onChange?()
    }

    // MARK: 点了

    func tap() {
        guard let k = kind, let p = player, let m = marks else { return }
        Haptics.light()
        set(nil)
        switch k {
        case .intro(let end), .recap(let end), .ad(let end): jump(p, to: end)
        case .back(let start):
            backTask?.cancel()
            leap = nil
            auto.refuse()
            if let path { refused.insert(path) }
            jump(p, to: start)
        case .next: onNext()
        case .credits:
            // 到最后一秒，让它自己放完：看完的那几步（记进度、收起播放器）照平常走
            jump(p, to: max(0, m.duration - 1))
            if p.rate == 0 { p.play() }
        }
    }

    func go(toChapter i: Int) {
        guard chapters.indices.contains(i), let p = player else { return }
        Haptics.selection()
        chapter = i
        jump(p, to: chapters[i].start)
    }

    func title(ofChapter i: Int) -> String {
        guard chapters.indices.contains(i) else { return "" }
        return chapters[i].name ?? L("第 \(i + 1) 章")
    }

    private func jump(_ p: AVPlayer, to t: Double) {
        p.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

// MARK: 半折面板、3D 画面里的按钮

/// 没有要出的时候不占地方：用的地方先看 PlayerSkip.shared.kind
struct PlayerSkipButton: View {
    private var skip: PlayerSkip { .shared }

    var body: some View {
        if let k = skip.kind {
            Button { skip.tap() } label: {
                Label(k.title, systemImage: k.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Capsule())
            .fixedSize()
            .opacity(skip.dimmed ? 0.55 : 1)
            .animation(.easeInOut(duration: 0.4), value: skip.dimmed)
            .transition(.opacity)
            .accessibilityIdentifier("player-skip")
        }
    }
}

// MARK: 系统播放器上的按钮

/// 画面右下、系统控件上方（做法同「一起看」那颗 WatchChromeButton）。系统控件收起来时它还在，几秒后淡一些；控件出来时跟着亮回来。
/// 不贴底边：底下是进度条和字幕
@MainActor
final class PlayerSkipChrome {
    private weak var root: UIView?
    private var button: UIButton?
    private var controlsShown = false
    private var suspended = false
    private static let height: CGFloat = 44
    /// 系统控件底下那几排（片名、进度条）有多高
    private static let clearance: CGFloat = 116

    func install(in vc: UIViewController) {
        root = vc.view
        var cfg = UIButton.Configuration.glass()
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        cfg.imagePadding = 6
        cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 18)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
            return a
        }
        let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in PlayerSkip.shared.tap() })
        b.alpha = 0
        b.isHidden = true
        b.accessibilityIdentifier = "player-skip"
        vc.view.addSubview(b)
        button = b
        PlayerSkip.shared.onChange = { [weak self] in self?.apply() }
    }

    /// 半折面板、3D 画面盖着时收起来（那两处有自己的）
    func setSuspended(_ on: Bool) {
        guard suspended != on else { return }
        suspended = on
        apply()
    }

    /// 系统控件这会儿看得见多少（0…1）：每一帧都来，变了才动
    func controls(_ visibility: CGFloat) {
        let on = visibility > 0.5
        guard on != controlsShown else { return }
        controlsShown = on
        apply()
    }

    private func apply() {
        guard let b = button else { return }
        let skip = PlayerSkip.shared, kind = suspended ? nil : skip.kind
        if let kind {
            var cfg = b.configuration
            cfg?.title = kind.title
            cfg?.image = UIImage(systemName: kind.symbol)
            b.configuration = cfg
            b.accessibilityLabel = kind.title
            b.isHidden = false
            place()
        }
        b.isUserInteractionEnabled = kind != nil
        let alpha: CGFloat = kind == nil ? 0 : skip.dimmed && !controlsShown ? 0.55 : 1
        guard abs(b.alpha - alpha) > 0.01 else {
            if kind == nil { b.isHidden = true }
            return
        }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) { b.alpha = alpha } completion: { [weak self, weak b] _ in
            // 淡出的这会儿又要出了的，不藏
            guard let self, let b, self.suspended || PlayerSkip.shared.kind == nil else { return }
            b.isHidden = true
        }
    }

    /// 转屏、折起、展开：每次排版重放；系统播放器自己也往 view 里加东西，放回上面
    func keepOnTop() {
        guard let b = button, let r = root else { return }
        r.bringSubviewToFront(b)
        place()
    }

    private func place() {
        guard let b = button, let r = root, !b.isHidden else { return }
        let safe = r.safeAreaInsets, w = max(96, ceil(b.intrinsicContentSize.width))
        let y = r.bounds.height - max(safe.bottom, 12) - Self.clearance - Self.height
        let f = CGRect(x: r.bounds.width - max(safe.right, 8) - 12 - w, y: max(safe.top + 60, y), width: w, height: Self.height)
        if b.frame != f { b.frame = f }
    }
}
