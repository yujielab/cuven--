import AVKit
import SwiftUI

// 直播的页面（用户要求 2026-12-15；数据和播放见 Core/Live.swift）：
//   直播首页（主页「直播」一排的「›」、探索右上角的「直播」）：搜台名、收藏、最近看过、按国家和地区、按分类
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
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("正在看")
            }
            Button {
                store.toggleFavorite(channel.id)
            } label: {
                Image(systemName: store.isFavorite(channel.id) ? "star.fill" : "star")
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
    }
}

// MARK: - 主页那一排、探索右上角

/// 主页「直播」：收藏的台（没有就最近看过的）；都没有时是一张「打开频道导览」的卡
struct HomeLiveRow: View {
    let metrics: DSMetrics
    private let store = LiveStore.shared

    var body: some View {
        if store.access == .allowed {
            let ids = store.favorites.isEmpty ? store.recents : store.favorites
            let list = Array(ids.compactMap { store.channel($0) }.prefix(20))
            DSSection(title: "直播", metrics: metrics, route: .live) {
                DSShelf(metrics: metrics) {
                    if list.isEmpty {
                        NavigationLink(value: Route.live) {
                            LiveGuideCard(count: store.channels.count, metrics: metrics)
                        }
                        .buttonStyle(PressableStyle())
                    } else {
                        ForEach(list) { ch in
                            NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: list.map(\.id)))) {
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
                Text("打开频道导览")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(count > 0 ? "\(count) 个直播频道，按国家和分类找台" : "按国家和分类找台")
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: w, height: 96)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous))
    }
}

/// 探索页右上角的「短剧」「直播」（开通了才有；跟着第一章的画面一起滚走）
struct ExploreQuickLinks: View {
    let top: CGFloat
    let trailing: CGFloat

    var body: some View {
        let live = LiveStore.shared.access == .allowed
        let shorts = ShortsStore.shared.access == .allowed
        if live || shorts {
            HStack(spacing: 8) {
                if shorts { pill("短剧", "play.rectangle.on.rectangle", .shorts, id: "explore-shorts") }
                if live { pill("直播", "dot.radiowaves.left.and.right", .live, id: "explore-live") }
            }
            .padding(.top, max(top, 24) + 14)
            .padding(.trailing, trailing)
        }
    }

    private func pill(_ title: String, _ icon: String, _ route: Route, id: String) -> some View {
        NavigationLink(value: route) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .glassEffect(.regular, in: Capsule())
        }
        .buttonStyle(PressableStyle())
        .accessibilityIdentifier(id)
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
                        ContentUnavailableView("这个账户没有开通直播", systemImage: "dot.radiowaves.left.and.right",
                                               description: Text("在控制台「直播」里把你的账户邮箱加进「谁能看」。"))
                            .frame(minHeight: 320)
                    } else if store.channels.isEmpty {
                        if let f = store.failure {
                            ContentUnavailableView {
                                Label("频道表没取到", systemImage: "wifi.exclamationmark")
                            } description: {
                                Text(f)
                            } actions: {
                                Button("重试") { Task { await store.refresh() } }.buttonStyle(.bordered)
                            }
                            .frame(minHeight: 320)
                        } else {
                            ProgressView("正在取频道表…").frame(maxWidth: .infinity, minHeight: 320)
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
        .searchable(text: $query, prompt: "搜台名")
        .task { await store.refreshIfNeeded() }
        .refreshable { await store.refresh() }
    }

    private func searchResults(_ m: DSMetrics) -> some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let hits = Array(store.channels.lazy.filter { $0.name.lowercased().contains(q) }.prefix(200))
        return LazyVStack(alignment: .leading, spacing: 0) {
            if hits.isEmpty {
                Text("没有叫「\(query)」的台").foregroundStyle(DSInk.tertiary).padding(.vertical, 40).frame(maxWidth: .infinity)
            }
            ForEach(hits) { ch in
                NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: hits.map(\.id)))) {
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
        Text("\(store.channels.count) 个频道 · 来自 Free-TV、iptv-org 和控制台里加的源")
            .font(.footnote)
            .foregroundStyle(DSInk.tertiary)
            .padding(.horizontal, m.margin)
    }

    private func tileShelf(_ title: String, _ list: [LiveChannel], filter: LiveFilter, _ m: DSMetrics) -> some View {
        DSSection(title: title, metrics: m, route: .liveList(filter)) {
            DSShelf(metrics: m) {
                ForEach(list.prefix(30)) { ch in
                    NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: list.map(\.id)))) {
                        LiveChannelTile(channel: ch, metrics: m)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
        }
    }

    private func chip(_ flag: String?, _ title: String, _ count: Int) -> some View {
        HStack(spacing: 10) {
            if let flag { Text(flag).font(.title3) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Text("\(count) 个台").font(.caption).foregroundStyle(DSInk.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - 频道列表

struct LiveListView: View {
    let filter: LiveFilter
    private let store = LiveStore.shared
    @State private var category: String?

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
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                    if !cats.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                pill("全部", selected: category == nil) { category = nil }
                                ForEach(cats, id: \.self) { g in pill(g, selected: category == g) { category = g } }
                            }
                            .padding(.horizontal, m.margin)
                            .padding(.vertical, 8)
                        }
                    }
                    if shown.isEmpty {
                        Text("这里还没有台").foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 60)
                    }
                    ForEach(shown) { ch in
                        NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: shown.map(\.id)))) {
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

    private func pill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 34)
                .background(selected ? Color.white : Color.white.opacity(0.1), in: Capsule())
        }
        .buttonStyle(PressableStyle())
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
            if wide {
                HStack(spacing: 0) {
                    playerArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    VStack(spacing: 0) {
                        info.padding(16)
                        Divider().overlay(DSFill.hairline)
                        list
                    }
                    .frame(width: min(380, max(280, geo.size.width * 0.34)))
                    .background(Color(white: 0.06))
                }
            } else {
                VStack(spacing: 0) {
                    playerArea
                        .aspectRatio(16 / 9, contentMode: .fit)
                    info.padding(.horizontal, 20).padding(.vertical, 14)
                    Divider().overlay(DSFill.hairline)
                    list
                }
            }
        }
        .background(Color.black)
        .navigationTitle(store.channel(currentID)?.name ?? "直播")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .duoHidesTabBar()
        .onAppear { start(currentID) }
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
                    Text(playback.streamCount > 1 ? "正在连接（第 \(playback.streamNumber) / \(playback.streamCount) 条）" : "正在连接…")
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
                    Button("重试") { playback.retry() }
                        .buttonStyle(.bordered)
                }
            default:
                EmptyView()
            }
        }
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
                    Image(systemName: "chevron.up").frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .disabled(context.count < 2)
                .accessibilityLabel("上一个台")
                Button { step(1) } label: {
                    Image(systemName: "chevron.down").frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .disabled(context.count < 2)
                .accessibilityLabel("下一个台")
                Button { store.toggleFavorite(ch.id) } label: {
                    Image(systemName: store.isFavorite(ch.id) ? "star.fill" : "star")
                        .foregroundStyle(store.isFavorite(ch.id) ? Color.yellow : Color.white)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.isFavorite(ch.id) ? "取消收藏" : "收藏")
            }
        }
    }

    private func step(_ d: Int) {
        let ids = context.map(\.id)
        guard ids.count > 1, let i = ids.firstIndex(of: currentID) else { return }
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
        }
    }
}
