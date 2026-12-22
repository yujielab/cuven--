import AVKit
import SwiftUI
import UIKit

// 直播的页面（用户要求 2026-12-15；数据和播放见 Core/Live.swift）：
//   直播首页（主页「直播」一排的「›」）：LiveHome.swift——先选国家和地区；头条、精选、收藏、看过、按分类的频道卡
//   频道列表：某个国家 / 分类 / 收藏 / 最近
//   看台：上面（宽屏左边）是系统播放器（画中画、隔空播放、全屏），下面（宽屏右边）是同一串里的频道，点一下换台
// 只有控制台里开通了直播的账户才看得到这些入口（LiveStore.access == .allowed）。

// MARK: - 小零件

/// 国旗（两个字母 → 两个区域指示符）
func liveFlag(_ code: String?) -> String {
    guard let code, code.count == 2 else { return "📺" }
    var s = ""
    for u in code.uppercased().unicodeScalars {
        guard let f = UnicodeScalar(0x1F1E6 + u.value - 65) else { return "📺" }
        s.unicodeScalars.append(f)
    }
    return s
}

/// 台标：放在深色圆角块里，按比例缩（台标多是横的，带透明底）
struct LiveLogo: View {
    let channel: LiveChannel
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(Color.white.opacity(0.08))
            if let url = channel.logo {
                RemoteImage(url: url, maxPixel: size * 3, contentMode: .fit, placeholder: .clear)
                    .padding(size * 0.14)
            } else {
                Text(String(channel.name.prefix(1)))
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(DSInk.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// 列表里的一行：台标、台名、国家 · 分类（不写清晰度）。收藏的星形不在这里面：用的地方在行尾另放一颗 LiveFavoriteStar，
/// 和这一行（链接 / 按钮）并排——以前星形套在链接里面，旁白、语音控制点不到它，或者整行念两遍
struct LiveChannelRow: View {
    let channel: LiveChannel
    var current = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 14) {
            LiveLogo(channel: channel)
            VStack(alignment: .leading, spacing: 3) {
                Text(channel.name)
                    .font(.body.weight(current ? .bold : .semibold))
                    .foregroundStyle(current ? Theme.accent : .white)
                    .lineLimit(1)
                if !channel.detail.isEmpty {
                    Text(channel.detail)
                        .font(.footnote)
                        .foregroundStyle(DSInk.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if current {
                Image(systemName: "waveform")
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(L("正在播放"))
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// 行尾的收藏星形：44 点见方，单独一个按钮；旁白念「收藏 台名」，点了报「已收藏」
struct LiveFavoriteStar: View {
    let channel: LiveChannel
    private let store = LiveStore.shared

    var body: some View {
        let fav = store.isFavorite(channel.id)
        Button {
            liveToggleFavorite(channel)
        } label: {
            Image(systemName: fav ? "star.fill" : "star")
                .contentTransition(.symbolEffect(.replace))
                .font(.body.weight(.semibold))
                .foregroundStyle(fav ? Color.yellow : DSInk.tertiary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(fav ? L("取消收藏 \(channel.name)") : L("收藏 \(channel.name)"))
    }
}

/// 旁白报一句（没开旁白时什么也不做）
@MainActor
func liveAnnounce(_ text: String) {
    UIAccessibility.post(notification: .announcement, argument: text)
}

/// 收藏 / 取消收藏：轻震一下，旁白报一声（按钮的名字变了旁白不会自己再念）
@MainActor
func liveToggleFavorite(_ channel: LiveChannel) {
    let store = LiveStore.shared
    let was = store.isFavorite(channel.id)
    Haptics.selection()
    withAnimation(.snappy) { store.toggleFavorite(channel.id) }
    liveAnnounce(was ? L("已取消收藏 \(channel.name)") : L("已收藏 \(channel.name)"))
}

extension View {
    /// 频道卡：长按（iPad 右键）出「收藏 / 取消收藏」；旁白在卡上上下轻扫也能选到
    func liveFavoriteMenu(_ channel: LiveChannel) -> some View {
        modifier(LiveFavoriteMenu(channel: channel))
    }
}

private struct LiveFavoriteMenu: ViewModifier {
    let channel: LiveChannel
    private let store = LiveStore.shared

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button {
                    liveToggleFavorite(channel)
                } label: {
                    Label(store.isFavorite(channel.id) ? L("取消收藏") : L("收藏"),
                          systemImage: store.isFavorite(channel.id) ? "star.slash" : "star")
                }
            }
            .accessibilityAction(named: store.isFavorite(channel.id) ? L("取消收藏") : L("收藏")) {
                liveToggleFavorite(channel)
            }
    }
}

/// 主页那一排的一张卡：台标块 + 台名。台标统一变成白 / 灰（用户要求 2026-12-18：深色台标在黑底上看不见；
/// 滤镜见 ImageEffects.monoLogo）
struct LiveChannelTile: View {
    let channel: LiveChannel
    let metrics: DSMetrics

    var body: some View {
        let w: CGFloat = metrics.wide ? 132 : 112
        // 台名离块 10（以前 8），和块下面那一截留白一起读得出是这一块的名字
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous).fill(Color.white.opacity(0.07))
                if let url = channel.logo {
                    RemoteImage(url: url, maxPixel: w * 3, contentMode: .fit, placeholder: .clear, effect: .monoLogo)
                        // 台标约占块的一半（用户要求「调整间距 充份留白」；和直播页的台标块 LiveLogoStage 的 0.5 一样）：
                        // 以前四边各 18%，宽的台标占了块宽的六成多、顶着两边
                        .padding(.horizontal, w * 0.24)
                        .padding(.vertical, w * 0.2)
                } else {
                    Text(String(channel.name.prefix(2)))
                        .font(.title.bold())
                        .foregroundStyle(DSInk.secondary)
                }
            }
            .frame(width: w, height: w * 0.75)
            .clipShape(RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous))
            .accessibilityHidden(true)
            // 小一号（以前 subheadline）：块下面的名字是第二层，不和分区标题抢；长名字也多露几个字
            Text(channel.name)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: w, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .hoverEffect(.lift)
    }
}

// MARK: - 主页那一排

/// 主页「直播」：随机挑的 10 个频道（这次打开 App 挑一次，LiveStore.homeChannels）；频道表还没到时是一张「浏览频道」的卡
struct HomeLiveRow: View {
    let metrics: DSMetrics
    private let store = LiveStore.shared

    var body: some View {
        if store.access == .allowed {
            // 随机挑的 10 个（用户要求 2026-12-18；以前是收藏的、没收藏就是最近看的，常常只有两三个）：这次打开 App 挑一次，见 LiveStore.homeChannels
            let list = store.homeChannels()
            let listIDs = list.map(\.id)
            DSSection(title: L("直播"), metrics: metrics, route: .live) {
                DSShelf(metrics: metrics) {
                    if list.isEmpty {
                        NavigationLink(value: Route.live) {
                            LiveGuideCard(metrics: metrics)
                        }
                        .buttonStyle(PressableStyle())
                    } else {
                        ForEach(list) { ch in
                            NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: listIDs))) {
                                LiveChannelTile(channel: ch, metrics: metrics)
                            }
                            .buttonStyle(PressableStyle())
                            .liveFavoriteMenu(ch)
                            .accessibilityIdentifier("live-tile")
                        }
                    }
                }
            }
        }
    }
}

/// 频道表还没到时的「浏览频道」卡。不写有多少个频道：直播不给用户看个数（用户要求 2026-12-21）
struct LiveGuideCard: View {
    let metrics: DSMetrics

    var body: some View {
        let w: CGFloat = metrics.wide ? 360 : 300
        HStack(spacing: 16) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("浏览频道"))
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(L("按国家或分类浏览"))
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: w, height: 96)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous))
        .hoverEffect(.lift)
    }
}

// MARK: - 直播首页：LiveHome.swift（2026-12-18 照 Apple Newsroom 重新设计，进来先选国家和地区）

// MARK: - 频道列表

struct LiveListView: View {
    let filter: LiveFilter
    private let store = LiveStore.shared
    @State private var category: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var base: [LiveChannel] {
        switch filter {
        case .country(let c): store.channels.filter { $0.c == c }
        case .category(let g): store.channels.filter { $0.categories.contains(g) }
        case .favorites: store.favorites.compactMap { store.channel($0) }
        case .recents: store.recents.compactMap { store.channel($0) }
        }
    }

    var body: some View {
        let all = base
        let cats: [String] = {
            guard case .country = filter else { return [] }
            var n: [String: Int] = [:]
            for ch in all { for g in ch.categories { n[g, default: 0] += 1 } }
            return n.sorted { $0.value > $1.value }.map(\.key)
        }()
        let shown = category.map { g in all.filter { $0.categories.contains(g) } } ?? all
        // 换台用的上下文：整张表的 id 只取一次，不在每一行里各复制一遍
        let shownIDs = shown.map(\.id)
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                    if !cats.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                pill(L("全部"), selected: category == nil) { pick(nil) }
                                ForEach(cats, id: \.self) { g in pill(g, selected: category == g) { pick(g) } }
                            }
                            .padding(.horizontal, m.margin)
                            .padding(.vertical, 8)
                        }
                    }
                    if shown.isEmpty {
                        ContentUnavailableView(filter.emptyTitle, systemImage: filter.emptySymbol, description: Text(filter.emptyHint))
                            .frame(minHeight: 280)
                    }
                    ForEach(shown) { ch in
                        HStack(spacing: 0) {
                            NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: shownIDs))) {
                                LiveChannelRow(channel: ch)
                            }
                            .buttonStyle(.plain)
                            LiveFavoriteStar(channel: ch)
                        }
                        .padding(.horizontal, m.margin)
                        Divider().overlay(DSFill.hairline).padding(.leading, m.margin + 62)
                    }
                }
                .padding(.bottom, 40)
            }
        }
        .background(Color.black)
        .navigationTitle(filter.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func pick(_ g: String?) {
        guard category != g else { return }
        Haptics.selection()
        withAnimation(reduceMotion ? Animation.easeInOut(duration: 0.2) : Animation.snappy) { category = g }
    }

    private func pill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 34)
                .background(selected ? Color.white : Color.white.opacity(0.1), in: Capsule())
                .padding(.vertical, 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - 看台

/// 系统播放器（内嵌：自带全屏、画中画、隔空播放）
struct LivePlayerHost: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = true
        vc.videoGravity = .resizeAspect
        // delegate 是弱引用：交给不会跟着页面没了的那个（见 LivePiP）
        vc.delegate = LivePlayback.shared.pip
        vc.view.backgroundColor = .black
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

struct LiveWatchView: View {
    let target: LiveWatchTarget
    private let store = LiveStore.shared
    private let playback = LivePlayback.shared
    @State private var currentID: String
    /// 这一页的编号（LivePlayback 记哪些看台页在屏上）；出来过了
    @State private var page = UUID()
    @State private var opened = false
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(target: LiveWatchTarget) {
        self.target = target
        _currentID = State(initialValue: target.id)
    }

    private var context: [LiveChannel] {
        let list = target.context.compactMap { store.channel($0) }
        return list.isEmpty ? [store.channel(target.id)].compactMap { $0 } : list
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 600 || geo.size.width > geo.size.height
            // 宽屏左右、窄屏上下：用同一棵视图换排法（iPhone Duo 折起 / 展开、iPad 转屏时，
            // 系统播放器和频道列表不重建：画面不闪、列表不跳回顶部）
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                playerArea
                    .frame(maxWidth: .infinity, maxHeight: wide ? .infinity : geo.size.width * 9 / 16)
                VStack(spacing: 0) {
                    info
                        .padding(.horizontal, wide ? 16 : 20)
                        .padding(.vertical, wide ? 16 : 14)
                    Divider().overlay(DSFill.hairline)
                    list
                }
                .frame(width: wide ? min(380, max(280, geo.size.width * 0.34)) : nil)
                .frame(maxHeight: .infinity)
                .background(wide ? Color(white: 0.06) : Color.clear)
            }
        }
        .background(Color.black)
        .navigationTitle(store.channel(currentID)?.name ?? L("直播"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .duoHidesTabBar()
        .hushesDownloadPill()
        .onAppear {
            // 小窗点「还原」时这一页可能已经关了：照这样推回来
            playback.pageShown(page, context: target.context) { [model] t in model.openRequest = .liveWatch(t) }
            // 人刚点开的这一页算点了播放；从别的标签回来、盖在上面的收走了、小窗「还原」的不算
            if opened || playback.pip.restoring { comeBack() } else { start(currentID, tapped: true) }
            opened = true
        }
        // iPad 外接键盘：↑ ↓ 换台，C 开关字幕（空格播放 / 暂停由系统播放器自己处理）
        .background {
            ZStack {
                ShortcutKey(L("上一个频道"), .upArrow) { step(-1) }
                ShortcutKey(L("下一个频道"), .downArrow) { step(1) }
                ShortcutKey(L("开关字幕"), "c") { toggleCaptions() }
            }
        }
        // 旁白：放起来了报台名，放不了报原因（画面上的字旁白不会自己念）
        .onChange(of: playback.state) { old, s in
            switch s {
            case .failed(let msg):
                Haptics.error()
                liveAnnounce(L10n.t(msg))
            case .playing where old != .playing:
                if let ch = playback.current {
                    liveAnnounce(L("正在播放 \(ch.name)"))
                }
            default:
                break
            }
        }
        .onDisappear { playback.pageHidden(page) }
    }

    /// 这一页自己又出来了：接着放。影片还开着小窗就先停着，不抢它的声音，人点了再放
    private func comeBack() {
        Task {
            let quiet = await PlayerCoordinator.shared.stillOpen()
            // 等的时候又走了
            guard playback.isShown(page) else { return }
            start(currentID, quiet: quiet)
        }
    }

    /// tapped：人点的（主页的卡、列表里的一行、上一个 / 下一个）；页面自己又出来时不算
    private func start(_ id: String, tapped: Bool = false, quiet: Bool = false) {
        currentID = id
        guard let ch = store.channel(id) else { return }
        if playback.current?.id == id, playback.state != .idle {
            // 被别处叫停的（影片开播、一起看…）：人再点它就接着放，页面自己回来时不放
            if tapped { playback.resume() }
            return
        }
        playback.play(ch, quiet: quiet)
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            LivePlayerHost(player: playback.player)
            switch playback.state {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(playback.streamNumber > 1 ? L("正在重新连接…") : L("正在连接…"))
                        .font(.footnote)
                        .foregroundStyle(DSInk.secondary)
                }
                .allowsHitTesting(false)
            case .failed(let msg):
                VStack(spacing: 14) {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.system(size: 34))
                        .foregroundStyle(DSInk.secondary)
                    Text(L10n.t(msg))
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 12) {
                        Button(L("重试")) { playback.retry() }
                            .buttonStyle(.bordered)
                        if context.count > 1 {
                            Button(L("下一个频道")) { step(1) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .transition(.opacity)
            default:
                EmptyView()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: playback.state)
    }

    // 信息区两行（2026-12-18 加字幕时改的：一行放不下台名 + 四颗按钮，iPhone 竖着、iPhone Duo 折起、
    // 宽屏右边那一栏里台名会被挤没）：上面台标、台名、收藏；下面字幕胶囊和上一个 / 下一个
    private var info: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let ch = store.channel(currentID) {
                HStack(spacing: 12) {
                    channelSummary(ch)
                    Spacer(minLength: 4)
                    Button {
                        liveToggleFavorite(ch)
                    } label: {
                        Image(systemName: store.isFavorite(ch.id) ? "star.fill" : "star")
                            .contentTransition(.symbolEffect(.replace))
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(store.isFavorite(ch.id) ? Color.yellow : Color.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(store.isFavorite(ch.id) ? L("取消收藏") : L("收藏"))
                }
                HStack(spacing: 0) {
                    captionsMenu
                    Spacer(minLength: 8)
                    Button { step(-1) } label: {
                        Image(systemName: "chevron.up").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .disabled(context.count < 2)
                    .accessibilityLabel(L("上一个频道"))
                    Button { step(1) } label: {
                        Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .disabled(context.count < 2)
                    .accessibilityLabel(L("下一个频道"))
                }
            }
        }
    }

    /// 台标 + 台名：旁白里是一个元素，念「频道，台名，正在播放，国家 · 分类」；上下轻扫换台
    private func channelSummary(_ ch: LiveChannel) -> some View {
        HStack(spacing: 12) {
            LiveLogo(channel: ch, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(ch.name).font(.headline).foregroundStyle(.white).lineLimit(1)
                if !ch.detail.isEmpty {
                    Text(ch.detail).font(.footnote).foregroundStyle(DSInk.tertiary).lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("频道"))
        .accessibilityValue([ch.name, statusText, ch.detail].filter { !$0.isEmpty }.joined(separator: L("，")))
        .accessibilityHint(context.count > 1 ? L("向上轻扫换到下一个频道，向下轻扫换到上一个") : "")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
    }

    private var statusText: String {
        switch playback.state {
        case .idle: ""
        case .loading: playback.streamNumber > 1 ? L("正在重新连接") : L("正在连接")
        case .playing: L("正在播放")
        case .paused: L("已暂停")
        case .failed: L("无法播放")
        }
    }

    // MARK: 字幕

    /// 字幕胶囊：开着是白底黑字写语言；没开写「字幕：关」；这个台没有写「无字幕」（点开有一句说明）
    private var captionsMenu: some View {
        let on = playback.captionID != nil
        let none = playback.captionsLoaded && playback.captions.isEmpty
        return Menu {
            if playback.captions.isEmpty {
                Button(playback.captionsLoaded ? L("这个频道没有字幕") : L("正在读取字幕…")) {}
                    .disabled(true)
            } else {
                Picker(L("字幕"), selection: Binding(get: { playback.captionID }, set: { id in
                    Haptics.selection()
                    playback.selectCaption(id)
                })) {
                    Text(L("关闭", "off")).tag(String?.none)
                    ForEach(playback.captions) { c in Text(playback.displayName(c)).tag(String?.some(c.id)) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: on ? "captions.bubble.fill" : "captions.bubble")
                Text(captionTitle).lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(on ? Color.black : (none ? DSInk.tertiary : Color.white))
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .background(on ? Color.white : Color(white: 0.15), in: Capsule())
            // 点得到的高度够 44，看上去还是 34 的胶囊
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(L("字幕"))
        .accessibilityValue(captionValue)
    }

    private var currentCaption: LivePlayback.Caption? {
        playback.captionID.flatMap { id in playback.captions.first { $0.id == id } }
    }

    private var captionTitle: String {
        if let c = currentCaption { return playback.displayName(c) }
        if !playback.captionsLoaded { return L("字幕") }
        return playback.captions.isEmpty ? L("无字幕") : L("字幕：关")
    }

    private var captionValue: String {
        if let c = currentCaption { return playback.displayName(c) }
        if !playback.captionsLoaded { return L("正在读取") }
        return playback.captions.isEmpty ? L("这个频道没有字幕") : L("关闭", "off")
    }

    private func toggleCaptions() {
        guard !playback.captions.isEmpty else {
            liveAnnounce(playback.captionsLoaded ? L("这个频道没有字幕") : L("正在读取字幕"))
            return
        }
        Haptics.selection()
        playback.toggleCaptions()
        liveAnnounce(playback.captionID != nil ? L("字幕已打开") : L("字幕已关闭"))
    }

    private func step(_ d: Int) {
        let ids = context.map(\.id)
        guard ids.count > 1, let i = ids.firstIndex(of: currentID) else { return }
        Haptics.selection()
        start(ids[(i + d + ids.count) % ids.count], tapped: true)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(context) { ch in
                        HStack(spacing: 0) {
                            Button { start(ch.id, tapped: true) } label: {
                                LiveChannelRow(channel: ch, current: ch.id == currentID)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(ch.id == currentID ? .isSelected : [])
                            LiveFavoriteStar(channel: ch)
                        }
                        .padding(.horizontal, 16)
                        .id(ch.id)
                    }
                }
                .padding(.vertical, 6)
            }
            .onAppear { proxy.scrollTo(currentID, anchor: .center) }
            // 用上下箭头换台：换到的台不在视野里时，滚到能看见（已经看得见就不动）
            .onChange(of: currentID) { _, id in
                withAnimation(reduceMotion ? nil : .smooth) { proxy.scrollTo(id) }
            }
        }
    }
}

private extension LiveFilter {
    var emptyTitle: String {
        switch self {
        case .favorites: L("没有收藏的频道")
        case .recents: L("没有最近看过的频道")
        default: L("没有频道")
        }
    }

    var emptySymbol: String {
        switch self {
        case .favorites: "star"
        case .recents: "clock"
        default: "dot.radiowaves.left.and.right"
        }
    }

    var emptyHint: String {
        switch self {
        case .favorites: L("轻点频道旁边的星形即可收藏。")
        case .recents: L("看过的频道会显示在这里。")
        default: L("这里暂时没有可看的频道。")
        }
    }
}

/// iPad 外接键盘的快捷键：不占地方、不给旁白读的空按钮（标题会出现在按住 ⌘ 的快捷键列表里）
private struct ShortcutKey: View {
    let title: String
    let key: KeyEquivalent
    var modifiers: EventModifiers = []
    let action: () -> Void

    init(_ title: String, _ key: KeyEquivalent, modifiers: EventModifiers = [], action: @escaping () -> Void) {
        self.title = title
        self.key = key
        self.modifiers = modifiers
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .keyboardShortcut(key, modifiers: modifiers)
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
