import SwiftUI
import UIKit

// 「在其他设备上播放」（长按菜单、详情页「…」里的一项）：挑自己的另一台 iPhone、iPad，或者开着 Emby / Jellyfin 的电视，
// 放起来以后这一页就是遥控器。有哪些设备、怎么跟它说话在 Core/DeviceLink.swift 和 External/ExternalStore+Remote.swift，
// 这里只有样子。收起这一页，那边照放，屏幕顶上留一颗小胶囊（RemotePill.swift）；再点开，它还放着这一部的话直接是遥控器

/// 菜单里的那一项：自己有别的设备开着（最近一起开着过也算）、在那台服务器上见过能遥控的电视，才有
struct RemoteMenuItem: View {
    @Environment(AppModel.self) private var model
    let path: String
    let title: String
    /// 哪一季的第几集
    var series: String? = nil
    var episode: Int? = nil
    /// 看到哪儿了；没写的照这台记着的
    var at: Double? = nil
    /// 在这台设备上放（「在此设备上继续」用）
    let play: () -> Void

    var body: some View {
        if ExternalRemote.offers(path) {
            Button(L("在其他设备上播放"), systemImage: Self.symbol(path)) {
                ExternalRemoteHost.show(path, title: title, series: series, episode: episode, from: at ?? model.playback.resumePosition(path), here: play)
            }
        }
    }

    /// 送得到自己别的设备上的画 iPhone 和 iPad，只有电视能放的画电视
    static func symbol(_ path: String) -> String { DeviceLink.shared.offers(path) ? "ipad.and.iphone" : "tv" }
}

/// 剧集海报上的那一项：接着该看的那一集。是哪一集，点了才去问分集；弹层先升起来，问到了再换成真的那一张
struct RemoteSeasonMenuItem: View {
    @Environment(AppModel.self) private var model
    @Environment(\.listsContinue) private var listed
    let series: Series

    var body: some View {
        if DeviceLink.shared.offers(season: series.path) {
            Button(L("在其他设备上播放"), systemImage: "ipad.and.iphone") { open() }
        }
    }

    private func open() {
        let model = self.model, card = series, listed = self.listed
        ExternalRemoteHost.show {
            guard let (s, f) = (try? await ExternalStore.first(Task { await Self.upcoming(card, only: listed, model) }, within: 8)) ?? nil else { return nil }
            let name = [s.displayTitle(model.seriesMetas[s.path]), s.seasonText, SeriesDetailView.badge(f)].compactMap { $0 }.joined(separator: " · ")
            guard let remote = ExternalRemote(f.path, title: name, series: s.path, episode: f.ep) else { return nil }
            return ExternalRemoteGoal(remote: remote, from: model.playback.half(f, of: s.path)) { ExternalRemoteGoal.play(remote.film) }
        }
    }

    /// 海报上的是最新那一季，人可能还看着前面的：几季（几处的同一季）里找最近看过的那一季，看完了的接下一季（特别篇不接；
    /// 片库里没写第几季的当第 1 季）。
    /// only：「继续观看」里一张卡就是一季，照它的来
    private static func upcoming(_ card: Series, only: Bool, _ model: AppModel) async -> (Series, EpisodeFile)? {
        let key = model.showKey(card), all = only ? [card] : model.series.filter { model.showKey($0) == key }.flatMap { model.sources(of: $0) }
            .filter { DeviceLink.shared.offers(season: $0.path) }.sorted { $0.seasonRank < $1.seasonRank }
        var s = all.compactMap { x in model.playback.lastEpisode(of: x.path).map { (season: x, at: $0.updated) } }.max { $0.at < $1.at }?.season ?? card
        var f = await SeriesDetailView.upcoming(s, model)
        if let e = model.playback.lastEpisode(of: s.path), e.path == f?.path, e.fraction >= 0.9, let next = all.first(where: { $0.seasonSlot < .max && $0.seasonRank > max(1, s.seasonRank) }) {
            (s, f) = (next, await SeriesDetailView.upcoming(next, model))
        }
        return f.map { (s, $0) }
    }
}

extension AppModel {
    /// 遥控器、顶上那颗小胶囊上的小海报：一集的是那一季的，电影是它自己的（和下载胶囊同一条规矩）
    func remotePoster(_ path: String, series: String?) -> URL? {
        if let series { return seriesMetas[series].flatMap { TMDBImage.url($0.poster ?? $0.posterClean, "w185") } }
        return video(path: path).flatMap { thumbArt($0) }
    }
}

/// 弹层上说的是哪一部
struct ExternalRemoteGoal {
    let remote: ExternalRemote
    /// 从第几秒起；nil：这台没看过，从那台自己记着的那儿起
    let from: Double?
    /// 在这台设备上放（「在此设备上继续」，那边没说停在哪儿时用）
    let here: () -> Void

    /// 照路径在这台设备上放
    @MainActor static func play(_ film: ExternalRemote.Film) {
        Task {
            guard let model = DeviceLink.shared.model, let e = await DeviceLink.shared.entry(film.path, series: film.series, episode: film.episode, at: nil, length: nil) else { return }
            PlayerCoordinator.shared.summoned(e, model: model)
        }
    }
}

struct ExternalRemoteSheet: View {
    /// 还不知道是哪一集的，升起来再去问；问不到是 nil
    var find: (@MainActor () async -> ExternalRemoteGoal?)? = nil
    let close: () -> Void
    /// 收起来，在这台设备上接着放；给了哪一条就放那一条，没给的照后面那个放
    let take: (WatchEntry?, @escaping () -> Void) -> Void
    /// 装得下所有内容要多高（连导航栏）：弹层照它升到哪儿
    let fit: (CGFloat) -> Void
    @State var goal: ExternalRemoteGoal?

    /// 没问到是哪一集
    @State private var isLost = false
    /// 内容多高、顶上那一栏多高（两样都量到了才说）
    @State private var tall: CGFloat = 0
    @State private var bar: CGFloat?

    var body: some View {
        SoftNavigationStack {
            ScrollView {
                Group {
                    if let goal {
                        ExternalRemotePanel(remote: goal.remote, from: goal.from) { take($0, goal.here) }
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            if !isLost {
                                ProgressView()
                                    .frame(maxWidth: .infinity, minHeight: 120)
                            }
                            ProfileStatusLine(status: isLost ? .error(L("无法载入剧集。请稍后再试。")) : .empty)
                                .padding(.horizontal, 4)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: 460, alignment: .leading)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    tall = h
                    if let bar { fit(h + bar) }
                }
                .animation(DSMotion.adapted(.smooth(duration: 0.3)), value: goal == nil)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { h in
                bar = h
                if tall > 0 { fit(tall + h) }
            }
            .navigationTitle(L("在其他设备上播放"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { close() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .modifier(ExternalPrivate())
        // 弹层划走了就不问了
        .task {
            guard goal == nil, let find else { return }
            let g = await find()
            guard !Task.isCancelled else { return }
            goal = g
            isLost = g == nil
        }
    }
}

/// 知道是哪一部了：挑一台，放起来以后就是遥控器
private struct ExternalRemotePanel: View {
    let remote: ExternalRemote
    let from: Double?
    let take: (WatchEntry?) -> Void

    /// 正拖着进度
    @State private var drag: Double?
    @State private var busy = false
    /// 断开有一会儿了：很短的一断不说
    @State private var isLate = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var big: CGFloat = 46
    @ScaledMetric(relativeTo: .title) private var small: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let s = remote.current { panel(s) } else { picker }
            ProfileStatusLine(status: status)
                .padding(.horizontal, 4)
        }
        .animation(DSMotion.adapted(.smooth(duration: 0.3)), value: remote.current?.id)
        .animation(DSMotion.adapted(.smooth(duration: 0.3)), value: remote.screens?.map(\.id))
        .task { await remote.watch() }
        .task(id: remote.isBehind) {
            if remote.isBehind { try? await Task.sleep(nanoseconds: 600_000_000) }
            if !Task.isCancelled { isLate = remote.isBehind }
        }
        // 打开了、放起来了、断开了：这一行字自己变，旁白的焦点不在那儿，念一句
        .onChange(of: state) { _, s in
            if let s { UIAccessibility.post(notification: .announcement, argument: s) }
        }
    }

    /// 遥控器上那一行：它现在怎么样。nil：还没挑
    private var state: String? {
        remote.current.map { s in
            remote.isStarting ? L("正在「\(s.name)」上打开…") : isLate ? L("正在重新连接…") : L("正在「\(s.name)」上播放")
        }
    }

    private var status: ProfileStatus {
        if let p = remote.problem { return .error(p.message) }
        guard let t = remote.trouble else { return .empty }
        switch t.kind {
        case .silent: return .error(L("这台设备没有开始播放。请确认它已打开，然后重试。"))
        case .closed: return .error(L("「\(t.name)」没有开始播放。"))
        case .busy: return .error(L("「\(t.name)」正在使用中，现在无法播放。"))
        case .missing: return .error(L("无法在「\(t.name)」上播放。请确认那台设备能连接此影片所在的服务器，然后重试。"))
        case .failed: return .error(L("「\(t.name)」无法播放这部影片。"))
        case .lost: return .error(L("与「\(t.name)」的连接已断开。"))
        }
    }

    // MARK: 挑一台

    @ViewBuilder private var picker: some View {
        if let l = remote.screens {
            if l.isEmpty {
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(DSInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            } else {
                AccountCard {
                    ForEach(l) { s in
                        if s.id != l.first?.id { AccountDivider() }
                        Button { start(s) } label: {
                            AccountRow(icon: Self.symbol(s), title: s.name, subtitle: note(s), subtitleLines: 1) { AccountChevron() }
                        }
                        .buttonStyle(AccountRowPress())
                    }
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    /// 名字下面那一行：它正放着什么（一点就换掉了），没在放的写是哪个 App（自己的设备不用写）
    private func note(_ s: ExternalScreen) -> String? {
        guard let now = remote.doing(s) else { return s.isOwn || s.app == s.name ? nil : s.app }
        if now.title.isEmpty { return now.isPaused ? L("已暂停") : L("正在播放", "status") }
        return now.isPaused ? L("已暂停《\(now.title)》") : L("正在播放《\(now.title)》")
    }

    /// 一台都没有：教人怎么让它出现
    private var hint: String {
        switch remote.hint {
        case .outdated: return L("请将另一台设备上的 Cuven Max 更新到最新版本，然后重试。")
        case .offline: return NetworkAuto.shared.offline ? L("未接入互联网。请检查网络连接后重试。") : L("网络连接不稳定。请检查网络连接后重试。")
        case .open: return L("在另一台设备上打开 Cuven Max，并登录同一个账户。")
        case .openTV: return L("在电视或其他设备上打开 Cuven Max、Emby 或 Jellyfin，并登录同一个账户。")
        }
    }

    private func start(_ s: ExternalScreen) {
        Haptics.selection()
        Task { await remote.start(on: s, at: from) }
    }

    private static func symbol(_ s: ExternalScreen) -> String {
        let n = "\(s.name) \(s.app ?? "")".lowercased()
        func has(_ words: [String]) -> Bool { words.contains { n.contains($0) } }
        // 名字里带着浏览器的也可能是电视（Google TV）：先认电视
        if has(["tv"]) { return "tv" }
        if has(["ipad"]) { return "ipad" }
        if has(["iphone", "phone"]) { return "iphone" }
        return has(["web", "chrome", "safari", "firefox", "edge", "windows", "mac"]) ? "laptopcomputer" : "tv"
    }

    // MARK: 遥控器

    private func panel(_ s: ExternalScreen) -> some View {
        let length = s.playing?.length ?? 0, paused = s.playing?.isPaused == true
        return VStack(spacing: 24) {
            HStack(spacing: 16) {
                // 没有海报的不留空位
                if let poster { DSThumb(url: poster, width: 60, maxPixel: 270) }
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.isOwn ? s.playing?.title ?? remote.title : remote.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Text(state ?? "")
                        .font(.subheadline)
                        .foregroundStyle(DSInk.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            TimelineView(.periodic(from: .now, by: 1)) { t in
                progress(drag ?? remote.position(at: t.date), length)
            }
            HStack(spacing: 40) {
                // 刚断过、还没听它说现在到哪儿：时间是猜的，先不让跳。暂停、停照样按得动，连上了就送到
                key("gobackward.10", small, L("后退 10 秒")) { remote.seek(to: remote.position(at: Date()) - 10) }
                    .disabled(remote.isBehind || remote.isStarting)
                    .opacity(remote.isBehind || remote.isStarting ? 0.4 : 1)
                // 还没放起来：转圈，不画一颗按不动的「暂停」
                if remote.isStarting {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .frame(minWidth: 60, minHeight: 60)
                        .accessibilityHidden(true)
                } else {
                    key(paused ? "play.fill" : "pause.fill", big, paused ? L("播放") : L("暂停")) { remote.toggle() }
                }
                key("goforward.10", small, L("前进 10 秒")) { remote.seek(to: remote.position(at: Date()) + 10) }
                    .disabled(remote.isBehind || remote.isStarting)
                    .opacity(remote.isBehind || remote.isStarting ? 0.4 : 1)
            }
            .animation(DSMotion.adapted(.smooth(duration: 0.3)), value: remote.isStarting)
            VStack(spacing: 6) {
                ProfilePrimaryButton(title: L("在此设备上继续"), enabled: !remote.isStarting, busy: busy) { handOver() }
                ProfileLinkButton(title: L("停止播放")) { Task { await remote.stop() } }
                    .disabled(busy)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
    }

    private var poster: URL? {
        guard let model = DeviceLink.shared.model else { return nil }
        let now = remote.shown
        return model.remotePoster(now.path, series: now.series) ?? model.remotePoster(remote.path, series: remote.film.series)
    }

    private func progress(_ at: Double, _ length: Double) -> some View {
        VStack(spacing: 4) {
            Slider(value: Binding(get: { min(at, max(1, length)) }, set: { drag = $0 }),
                   in: 0...max(1, length),
                   onEditingChanged: { editing in
                       guard !editing, let d = drag else { return }
                       remote.seek(to: d)
                       drag = nil
                   })
            .tint(.white)
            .disabled(length <= 0 || remote.isStarting || remote.isBehind)
            .accessibilityLabel(L("播放进度"))
            .accessibilityValue(Self.clock(at))
            HStack {
                Text(Self.clock(at))
                Spacer(minLength: 8)
                if length > 0 { Text("-" + Self.clock(length - at)) }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(DSInk.secondary)
            .accessibilityHidden(true)
        }
    }

    private func key(_ symbol: String, _ size: CGFloat, _ label: String, _ act: @escaping () -> Void) -> some View {
        Button {
            Haptics.light()
            act()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(minWidth: 60, minHeight: 60)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.92))
        .accessibilityLabel(label)
    }

    private static func clock(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "0:00" }
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    private func handOver() {
        busy = true
        Task {
            let next = await remote.handOver()
            busy = false
            take(next)
        }
    }
}

/// 从最上面那一层升起来：长按菜单哪一页都有。高度正好装得下，挑设备变成遥控器时自己长高；屏幕矮、装不下的能滚
final class ExternalRemoteHost: UIHostingController<ExternalRemoteSheet> {
    /// 内容要多高；还没量到时先按一台设备那么高
    private var high: CGFloat = 240

    static func show(_ path: String, title: String, series: String? = nil, episode: Int? = nil, from: Double?, here: @escaping () -> Void) {
        guard let remote = ExternalRemote(path, title: title, series: series, episode: episode) else { return }
        rise(ExternalRemoteGoal(remote: remote, from: from, here: here), nil)
    }

    /// 顶上那颗小胶囊：直接是那台的遥控器
    static func show(_ session: DeviceLink.Session) {
        guard let remote = ExternalRemote(session), let model = DeviceLink.shared.model else { return DeviceLink.shared.leave() }
        rise(ExternalRemoteGoal(remote: remote, from: model.playback.resumePosition(session.film.path)) { ExternalRemoteGoal.play(remote.film) }, nil)
    }

    /// 先升起来，再去问是哪一集
    static func show(_ find: @escaping @MainActor () async -> ExternalRemoteGoal?) { rise(nil, find) }

    private static func rise(_ goal: ExternalRemoteGoal?, _ find: (@MainActor () async -> ExternalRemoteGoal?)?) {
        guard let top = UIApplication.topViewController(), !(top is UIAlertController), !(top is ExternalRemoteHost), !top.isBeingDismissed else { return }
        top.present(ExternalRemoteHost(goal, find), animated: true)
    }

    private init(_ goal: ExternalRemoteGoal?, _ find: (@MainActor () async -> ExternalRemoteGoal?)?) {
        super.init(rootView: ExternalRemoteSheet(close: {}, take: { _, _ in }, fit: { _ in }, goal: goal))
        rootView = ExternalRemoteSheet(find: find, close: { [weak self] in self?.dismiss(animated: true) },
                                       take: { [weak self] next, here in
                                           self?.dismiss(animated: true) {
                                               if let next, let model = DeviceLink.shared.model { PlayerCoordinator.shared.summoned(next, model: model) } else { here() }
                                           }
                                       }, fit: { [weak self] in self?.fit($0) }, goal: goal)
        modalPresentationStyle = .formSheet
        overrideUserInterfaceStyle = .dark
        // iPad、展开的 iPhone Duo 上是居中的卡片，看的是这个
        preferredContentSize = CGSize(width: 440, height: high)
        if let sheet = sheetPresentationController {
            sheet.detents = [.custom(identifier: .init("remote")) { [weak self] in min(self?.high ?? 240, $0.maximumDetentValue) }]
            sheet.prefersGrabberVisible = true
        }
    }

    /// 高度真的变了才动：内容的动画里连着报的零头不管
    private func fit(_ h: CGFloat) {
        guard abs(h - high) >= 1 else { return }
        high = h
        preferredContentSize = CGSize(width: 440, height: h)
        guard let sheet = sheetPresentationController else { return }
        // 正升上来的还没停下，不另起一段动画
        guard viewIfLoaded?.window != nil, !isBeingPresented, !UIAccessibility.isReduceMotionEnabled else { return sheet.invalidateDetents() }
        sheet.animateChanges { sheet.invalidateDetents() }
    }

    required init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
