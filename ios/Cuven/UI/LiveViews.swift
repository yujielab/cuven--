import AVKit
import SwiftUI

// 直播的页面（用户要求 2026-12-15；数据和播放见 Core/Live.swift）：
//   直播首页（主页「直播」一排的「›」）：搜台名、收藏、最近看过、按国家和地区、按分类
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

/// 列表里的一行：台标、台名、国家 · 分类 · 画质、收藏
struct LiveChannelRow: View {
    let channel: LiveChannel
    var current = false
    private let store = LiveStore.shared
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
                    .accessibilityLabel("正在播放")
            }
            Button {
                Haptics.selection()
                withAnimation(.snappy) { store.toggleFavorite(channel.id) }
            } label: {
                Image(systemName: store.isFavorite(channel.id) ? "star.fill" : "star")
                    .contentTransition(.symbolEffect(.replace))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(store.isFavorite(channel.id) ? Color.yellow : DSInk.tertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isFavorite(channel.id) ? "取消收藏 \(channel.name)" : "收藏 \(channel.name)")
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// 主页那一排的一张卡：台标块 + 台名
struct LiveChannelTile: View {
    let channel: LiveChannel
    let metrics: DSMetrics

    var body: some View {
        let w: CGFloat = metrics.wide ? 132 : 112
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous).fill(Color.white.opacity(0.07))
                if let url = channel.logo {
                    RemoteImage(url: url, maxPixel: w * 3, contentMode: .fit, placeholder: .clear)
                        .padding(w * 0.18)
                } else {
                    Text(String(channel.name.prefix(2)))
                        .font(.title.bold())
                        .foregroundStyle(DSInk.secondary)
                }
            }
            .frame(width: w, height: w * 0.75)
            .clipShape(RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous))
            Text(channel.name)
                .font(.subheadline.weight(.semibold))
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
            DSSection(title: "直播", metrics: metrics, route: .live) {
                DSShelf(metrics: metrics) {
                    if list.isEmpty {
                        NavigationLink(value: Route.live) {
                            LiveGuideCard(count: store.channels.count, metrics: metrics)
                        }
                        .buttonStyle(PressableStyle())
                    } else {
                        ForEach(list) { ch in
                            NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: listIDs))) {
                                LiveChannelTile(channel: ch, metrics: metrics)
                            }
                            .buttonStyle(PressableStyle())
                            .accessibilityIdentifier("live-tile")
                        }
                    }
                }
            }
        }
    }
}

struct LiveGuideCard: View {
    let count: Int
    let metrics: DSMetrics

    var body: some View {
        let w: CGFloat = metrics.wide ? 360 : 300
        HStack(spacing: 16) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text("浏览频道")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(count > 0 ? "\(count) 个频道，按国家或分类浏览" : "按国家或分类浏览")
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

// MARK: - 直播首页

struct LiveHomeView: View {
    private let store = LiveStore.shared
    @State private var query = ""

    var body: some View {
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width, leadingInset: geo.safeAreaInsets.leading, trailingInset: geo.safeAreaInsets.trailing, height: geo.size.height)
            ScrollView {
                VStack(alignment: .leading, spacing: m.shelfGap) {
                    if store.access == .denied {
                        ContentUnavailableView("直播未开通", systemImage: "dot.radiowaves.left.and.right",
                                               description: Text("此账户还不能观看直播。如需开通，请联系管理员。"))
                            .frame(minHeight: 320)
                    } else if store.channels.isEmpty {
                        if let f = store.failure, !store.loading {
                            ContentUnavailableView {
                                Label("无法载入频道", systemImage: "wifi.exclamationmark")
                            } description: {
                                Text(f)
                            } actions: {
                                Button("重试") { Task { await store.refresh() } }.buttonStyle(.bordered)
                            }
                            .frame(minHeight: 320)
                        } else {
                            ProgressView("正在载入频道…").frame(maxWidth: .infinity, minHeight: 320)
                        }
                    } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                        searchResults(m)
                    } else {
                        sections(m)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(Color.black)
        .navigationTitle("直播")
        .searchable(text: $query, prompt: "搜索频道")
        .task { await store.refreshIfNeeded() }
        .refreshable { await store.refresh() }
        .background {
            ShortcutKey("刷新", "r", modifiers: .command) { Task { await store.refresh() } }
        }
    }

    private func searchResults(_ m: DSMetrics) -> some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let hits = Array(store.channels.lazy.filter { $0.name.lowercased().contains(q) }.prefix(200))
        let hitIDs = hits.map(\.id)
        return LazyVStack(alignment: .leading, spacing: 0) {
            if hits.isEmpty {
                ContentUnavailableView.search(text: query.trimmingCharacters(in: .whitespaces))
                    .frame(minHeight: 280)
            }
            ForEach(hits) { ch in
                NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: hitIDs))) {
                    LiveChannelRow(channel: ch)
                }
                .buttonStyle(.plain)
                Divider().overlay(DSFill.hairline)
            }
        }
        .padding(.horizontal, m.margin)
    }

    @ViewBuilder
    private func sections(_ m: DSMetrics) -> some View {
        let fav = store.favorites.compactMap { store.channel($0) }
        let recent = store.recents.compactMap { store.channel($0) }
        if !fav.isEmpty { tileShelf("收藏的频道", fav, filter: .favorites, m) }
        if !recent.isEmpty { tileShelf("最近看过", recent, filter: .recents, m) }
        DSSection(title: "国家和地区", metrics: m) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: m.wide ? 180 : 150), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(store.regions) { r in
                    NavigationLink(value: Route.liveList(.country(r.key))) {
                        chip(liveFlag(r.key), LiveChannel.regionName(r.key) ?? r.key, r.count)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .padding(.horizontal, m.margin)
        }
        DSSection(title: "分类", metrics: m) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: m.wide ? 180 : 150), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(store.categories) { c in
                    NavigationLink(value: Route.liveList(.category(c.key))) {
                        chip(nil, c.key, c.count)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .padding(.horizontal, m.margin)
        }
        Text("共 \(store.channels.count) 个频道。频道来自 Free-TV、iptv-org 等公开来源。")
            .font(.footnote)
            .foregroundStyle(DSInk.tertiary)
            .padding(.horizontal, m.margin)
    }

    private func tileShelf(_ title: String, _ list: [LiveChannel], filter: LiveFilter, _ m: DSMetrics) -> some View {
        let ids = list.map(\.id)
        return DSSection(title: title, metrics: m, route: .liveList(filter)) {
            DSShelf(metrics: m) {
                ForEach(list.prefix(30)) { ch in
                    NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: ids))) {
                        LiveChannelTile(channel: ch, metrics: m)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
        }
    }

    private func chip(_ flag: String?, _ title: String, _ count: Int) -> some View {
        HStack(spacing: 10) {
            if let flag { Text(flag).font(.title3).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Text("\(count) 个频道").font(.caption).foregroundStyle(DSInk.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .hoverEffect(.lift)
    }
}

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
                                pill("全部", selected: category == nil) { pick(nil) }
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
                        NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: shownIDs))) {
                            LiveChannelRow(channel: ch)
                        }
                        .buttonStyle(.plain)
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

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = true
        vc.videoGravity = .resizeAspect
        vc.delegate = context.coordinator
        vc.view.backgroundColor = .black
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }

    @MainActor
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            LivePlayback.shared.inPiP = true
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            LivePlayback.shared.inPiP = false
        }
    }
}

struct LiveWatchView: View {
    let target: LiveWatchTarget
    private let store = LiveStore.shared
    private let playback = LivePlayback.shared
    @State private var currentID: String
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
        .navigationTitle(store.channel(currentID)?.name ?? "直播")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .duoHidesTabBar()
        .onAppear { start(currentID) }
        // iPad 外接键盘：↑ ↓ 换台（空格播放 / 暂停由系统播放器自己处理）
        .background {
            ZStack {
                ShortcutKey("上一个频道", .upArrow) { step(-1) }
                ShortcutKey("下一个频道", .downArrow) { step(1) }
            }
        }
        .onChange(of: playback.state) { _, s in
            if case .failed = s { Haptics.error() }
        }
        .onDisappear {
            // 开着画中画就让它接着放
            if !playback.inPiP { playback.stop() }
        }
    }

    private func start(_ id: String) {
        currentID = id
        guard let ch = store.channel(id) else { return }
        if playback.current?.id == id, playback.state != .idle { return }
        playback.play(ch)
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            LivePlayerHost(player: playback.player)
            switch playback.state {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(playback.streamNumber > 1 ? "正在尝试其他线路（\(playback.streamNumber)/\(playback.streamCount)）" : "正在连接…")
                        .font(.footnote)
                        .foregroundStyle(DSInk.secondary)
                }
                .allowsHitTesting(false)
            case .failed(let msg):
                VStack(spacing: 14) {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.system(size: 34))
                        .foregroundStyle(DSInk.secondary)
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 12) {
                        Button("重试") { playback.retry() }
                            .buttonStyle(.bordered)
                        if context.count > 1 {
                            Button("下一个频道") { step(1) }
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

    private var info: some View {
        HStack(spacing: 14) {
            if let ch = store.channel(currentID) {
                LiveLogo(channel: ch, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ch.name).font(.headline).foregroundStyle(.white).lineLimit(1)
                    if !ch.detail.isEmpty {
                        Text(ch.detail).font(.footnote).foregroundStyle(DSInk.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button { step(-1) } label: {
                    Image(systemName: "chevron.up").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .disabled(context.count < 2)
                .accessibilityLabel("上一个频道")
                Button { step(1) } label: {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .disabled(context.count < 2)
                .accessibilityLabel("下一个频道")
                Button {
                    Haptics.selection()
                    withAnimation(.snappy) { store.toggleFavorite(ch.id) }
                } label: {
                    Image(systemName: store.isFavorite(ch.id) ? "star.fill" : "star")
                        .contentTransition(.symbolEffect(.replace))
                        .foregroundStyle(store.isFavorite(ch.id) ? Color.yellow : Color.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.isFavorite(ch.id) ? "取消收藏" : "收藏")
            }
        }
    }

    private func step(_ d: Int) {
        let ids = context.map(\.id)
        guard ids.count > 1, let i = ids.firstIndex(of: currentID) else { return }
        Haptics.selection()
        start(ids[(i + d + ids.count) % ids.count])
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(context) { ch in
                        Button { start(ch.id) } label: {
                            LiveChannelRow(channel: ch, current: ch.id == currentID)
                        }
                        .buttonStyle(.plain)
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
        case .favorites: "没有收藏的频道"
        case .recents: "没有最近看过的频道"
        default: "没有频道"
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
        case .favorites: "轻点频道旁边的星形即可收藏。"
        case .recents: "看过的频道会显示在这里。"
        default: "这里暂时没有可看的频道。"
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
