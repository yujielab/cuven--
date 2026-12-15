import AVKit
import SwiftUI

// 短剧的页面（用户要求 2026-12-15；数据和播放见 Core/Shorts.swift）：
//   短剧首页（主页「短剧」一排的「›」、探索右上角的「短剧」）：继续看、收藏、选平台、片单（翻到底接着取）、在这家里搜
//   看剧：竖着一屏一集，上下滑换集、放完自动下一集；点一下暂停；收藏、倍速、字幕、隔空播放、选集
//   宽屏（iPad、iPhone Duo 展开、横拿）：左边放、右边是简介和选集
// 只有控制台里开通了的账户才看得到这些入口（ShortsStore.access == .allowed，和直播共用「谁能看」）。

// MARK: - 小零件

/// 一部剧的卡：竖封面（3:4）、集数、名字
struct ShortCard: View {
    let drama: ShortDrama
    var width: CGFloat?
    var caption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(3 / 4, contentMode: .fit)
                .overlay { RemoteImage(url: drama.coverURL, maxPixel: 480) }
                .overlay(alignment: .bottomLeading) {
                    if let n = drama.eps, n > 0 {
                        Text("\(n) 集")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text(drama.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(2, reservesSpace: true)
            if let caption {
                Text(caption)
                    .font(.caption2)
                    .foregroundStyle(DSInk.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

func shortProgressText(_ ref: ShortRef) -> String {
    if let t = ref.total, t > 0 { return "看到第 \(ref.episode) 集 · 共 \(t) 集" }
    return "看到第 \(ref.episode) 集"
}

// MARK: - 主页那一排

/// 主页「短剧」：接着看的；还没看过就是一张「打开短剧」的卡
struct HomeShortsRow: View {
    let metrics: DSMetrics
    private let store = ShortsStore.shared

    var body: some View {
        if store.access == .allowed {
            let list = Array(store.history.prefix(20))
            DSSection(title: "短剧", metrics: metrics, route: .shorts) {
                DSShelf(metrics: metrics) {
                    if list.isEmpty {
                        NavigationLink(value: Route.shorts) {
                            ShortsGuideCard(count: store.platforms.count, metrics: metrics)
                        }
                        .buttonStyle(PressableStyle())
                    } else {
                        ForEach(list) { ref in
                            NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: ref.platform, drama: ref.asDrama))) {
                                ShortCard(drama: ref.asDrama, width: metrics.wide ? 132 : 112, caption: shortProgressText(ref))
                            }
                            .buttonStyle(PressableStyle())
                            .accessibilityIdentifier("shorts-tile")
                        }
                    }
                }
            }
        }
    }
}

struct ShortsGuideCard: View {
    let count: Int
    let metrics: DSMetrics

    var body: some View {
        let w: CGFloat = metrics.wide ? 360 : 300
        HStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text("打开短剧")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(count > 0 ? "\(count) 个平台，竖屏一集一集看" : "竖屏一集一集看")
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

// MARK: - 短剧首页

struct ShortsHomeView: View {
    private let store = ShortsStore.shared
    @State private var feedKey = ""
    @State private var items: [ShortDrama] = []
    @State private var page = 0
    @State private var more = true
    @State private var loadingGen: Int?
    @State private var gen = 0
    @State private var feedError: String?
    @State private var shownLang: String?
    @State private var query = ""
    @State private var submitted = ""
    @State private var results: [ShortDrama]?
    @State private var searchError: String?
    @State private var reload = 0

    private var platform: ShortPlatform? { store.platform }
    private var feed: String {
        guard let p = platform else { return "" }
        return p.feeds.contains { $0.key == feedKey } ? feedKey : (p.feeds.first?.key ?? "")
    }

    var body: some View {
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width, leadingInset: geo.safeAreaInsets.leading, trailingInset: geo.safeAreaInsets.trailing, height: geo.size.height)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content(m)
                }
                .padding(.top, 8)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(Color.black)
        .navigationTitle("短剧")
        .searchable(text: $query, prompt: platform.map { "在 \($0.name) 里搜剧名" } ?? "搜剧名")
        .onSubmit(of: .search) { submitted = query.trimmingCharacters(in: .whitespacesAndNewlines) }
        .onChange(of: query) { _, v in
            if v.trimmingCharacters(in: .whitespaces).isEmpty {
                submitted = ""
                results = nil
                searchError = nil
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { languageMenu }
        }
        .task { await store.refreshIfNeeded() }
        .task(id: "\(platform?.id ?? "")|\(feed)|\(store.lang)|\(reload)") { await firstPage() }
        .task(id: "\(submitted)|\(platform?.id ?? "")|\(store.lang)") { await runSearch() }
        .refreshable {
            store.forgetFeeds()
            await store.refresh()
            reload += 1
        }
    }

    @ViewBuilder
    private func content(_ m: DSMetrics) -> some View {
        if store.access == .denied {
            ContentUnavailableView("这个账户没有开通短剧", systemImage: "play.rectangle.on.rectangle",
                                   description: Text("在控制台「直播」页的「谁能看」里加上你的账户邮箱（直播和短剧共用）。"))
                .frame(minHeight: 320)
        } else if store.platforms.isEmpty {
            if let f = store.failure {
                ContentUnavailableView {
                    Label("短剧没打开", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(f)
                } actions: {
                    Button("重试") { Task { await store.refresh() } }.buttonStyle(.bordered)
                }
                .frame(minHeight: 320)
            } else {
                ProgressView("正在打开…").frame(maxWidth: .infinity, minHeight: 320)
            }
        } else if !submitted.isEmpty {
            platformBar(m)
            searchBlock(m)
        } else {
            if !store.history.isEmpty { savedShelf("继续看", store.history, .history, m) }
            if !store.favorites.isEmpty { savedShelf("收藏", store.favorites, .favorites, m) }
            VStack(alignment: .leading, spacing: 12) {
                Text("发现")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, m.margin)
                platformBar(m)
                if let p = platform, p.feeds.count > 1 { feedTabs(p, m) }
                if let note = languageNote { Text(note).font(.caption).foregroundStyle(DSInk.tertiary).padding(.horizontal, m.margin) }
            }
            grid(items, m, paging: true)
            footer(m)
        }
    }

    /// 这家没有选的语言时说一声（后端退到了别的）
    private var languageNote: String? {
        guard let shown = shownLang, shown != store.lang, let p = platform else { return nil }
        let want = ShortsStore.languageName(store.lang) ?? store.lang
        if shown.isEmpty { return "\(p.name) 没有\(want)的版本" }
        return "\(p.name) 没有\(want)的版本，现在是\(ShortsStore.languageName(shown) ?? shown)"
    }

    private var languageMenu: some View {
        Menu {
            Picker("语言", selection: Binding(get: { store.lang }, set: { store.select(lang: $0) })) {
                ForEach(ShortsStore.languages) { l in Text(l.name).tag(l.id) }
            }
        } label: {
            Image(systemName: "globe")
        }
        .accessibilityLabel("语言：\(ShortsStore.languageName(store.lang) ?? store.lang)")
    }

    private func platformBar(_ m: DSMetrics) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.platforms) { p in
                        let on = p.id == platform?.id
                        Button { store.select(platform: p.id) } label: {
                            HStack(spacing: 5) {
                                Text(p.name)
                                if p.chinese {
                                    Text("中")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background((on ? Color.black : Color.white).opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(on ? Color.black : Color.white)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(on ? Color.white : Color.white.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(PressableStyle())
                        .accessibilityLabel(p.chinese ? "\(p.name)，有中文" : p.name)
                        .accessibilityAddTraits(on ? .isSelected : [])
                        .id(p.id)
                    }
                }
                .padding(.horizontal, m.margin)
            }
            .onAppear { if let id = platform?.id { proxy.scrollTo(id, anchor: .center) } }
        }
    }

    private func feedTabs(_ p: ShortPlatform, _ m: DSMetrics) -> some View {
        HStack(spacing: 18) {
            ForEach(p.feeds, id: \.key) { f in
                let on = f.key == feed
                Button { feedKey = f.key } label: {
                    Text(f.name)
                        .font(.subheadline.weight(on ? .bold : .medium))
                        .foregroundStyle(on ? Color.white : DSInk.tertiary)
                        .padding(.vertical, 4)
                        .overlay(alignment: .bottom) {
                            if on { Capsule().fill(Theme.accent).frame(height: 2).offset(y: 4) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.horizontal, m.margin)
    }

    private func savedShelf(_ title: String, _ list: [ShortRef], _ kind: ShortSaved, _ m: DSMetrics) -> some View {
        DSSection(title: title, metrics: m, route: .shortsSaved(kind)) {
            DSShelf(metrics: m) {
                ForEach(list.prefix(20)) { ref in
                    NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: ref.platform, drama: ref.asDrama))) {
                        ShortCard(drama: ref.asDrama, width: m.wide ? 132 : 112,
                                  caption: kind == .history ? shortProgressText(ref) : store.platformName(ref.platform))
                    }
                    .buttonStyle(PressableStyle())
                }
            }
        }
    }

    private func grid(_ list: [ShortDrama], _ m: DSMetrics, paging: Bool) -> some View {
        let pid = platform?.id ?? ""
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: m.wide ? 150 : 104, maximum: 220), spacing: 12)], alignment: .leading, spacing: 18) {
            ForEach(list) { d in
                NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: pid, drama: d))) {
                    ShortCard(drama: d)
                }
                .buttonStyle(PressableStyle())
                .onAppear {
                    if paging, d.id == list.last?.id { Task { await nextPage() } }
                }
            }
        }
        .padding(.horizontal, m.margin)
    }

    @ViewBuilder
    private func footer(_ m: DSMetrics) -> some View {
        Group {
            if loadingGen != nil {
                ProgressView().tint(.white).frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if let e = feedError {
                VStack(spacing: 10) {
                    Text(e).font(.footnote).foregroundStyle(DSInk.secondary).multilineTextAlignment(.center)
                    Button("重试") {
                        more = true
                        Task { await nextPage() }
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else if items.isEmpty {
                Text("这里还没有剧").font(.footnote).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 40)
            } else if !more {
                Text("没有更多了").font(.footnote).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 16)
            }
            if let note = platform?.note {
                Text("\(platform?.name ?? "")：\(note)").font(.caption).foregroundStyle(DSInk.tertiary).padding(.horizontal, m.margin)
            }
        }
    }

    @ViewBuilder
    private func searchBlock(_ m: DSMetrics) -> some View {
        if let list = results {
            if list.isEmpty {
                Text(searchError ?? "\(platform?.name ?? "这家")里没有「\(submitted)」")
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                grid(list, m, paging: false)
            }
        } else {
            ProgressView().tint(.white).frame(maxWidth: .infinity).padding(.vertical, 40)
        }
    }

    // MARK: 取

    private func firstPage() async {
        gen += 1
        items = []
        page = 0
        more = true
        feedError = nil
        shownLang = nil
        await nextPage()
    }

    private func nextPage() async {
        guard let p = platform, !feed.isEmpty, more else { return }
        let g = gen
        let f = feed
        guard loadingGen != g else { return }
        loadingGen = g
        defer { if loadingGen == g { loadingGen = nil } }
        let next = page + 1
        let r = await store.feed(p.id, f, page: next)
        guard g == gen else { return }
        switch r {
        case .success(let reply):
            let known = Set(items.map(\.id))
            let fresh = reply.items.filter { !known.contains($0.id) }
            items += fresh
            page = next
            more = (reply.more ?? false) && !fresh.isEmpty
            shownLang = reply.lang
            feedError = nil
        case .failure(let e):
            more = false
            feedError = e.isNetwork ? "网络连接异常" : e.message
        }
    }

    private func runSearch() async {
        let text = submitted
        guard !text.isEmpty, let p = platform else {
            results = nil
            return
        }
        results = nil
        searchError = nil
        let r = await store.search(p.id, text)
        guard text == submitted, p.id == platform?.id else { return }
        switch r {
        case .success(let list):
            results = list
        case .failure(let e):
            searchError = e.isNetwork ? "网络连接异常" : e.message
            results = []
        }
    }
}

// MARK: - 收藏的、看过的

struct ShortsSavedView: View {
    let kind: ShortSaved
    private let store = ShortsStore.shared

    var body: some View {
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width, leadingInset: geo.safeAreaInsets.leading, trailingInset: geo.safeAreaInsets.trailing, height: geo.size.height)
            let list = kind == .favorites ? store.favorites : store.history
            ScrollView {
                if list.isEmpty {
                    Text(kind == .favorites ? "还没有收藏" : "还没看过").foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 80)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: m.wide ? 150 : 104, maximum: 220), spacing: 12)], alignment: .leading, spacing: 18) {
                    ForEach(list) { ref in
                        NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: ref.platform, drama: ref.asDrama))) {
                            ShortCard(drama: ref.asDrama, caption: kind == .history ? shortProgressText(ref) : store.platformName(ref.platform))
                        }
                        .buttonStyle(PressableStyle())
                        .contextMenu {
                            if kind == .history {
                                Button("从看过的里去掉", systemImage: "trash", role: .destructive) { store.removeHistory(ref) }
                            } else {
                                Button("取消收藏", systemImage: "heart.slash", role: .destructive) { store.toggleFavorite(ref.platform, ref.asDrama) }
                            }
                        }
                    }
                }
                .padding(.horizontal, m.margin)
                .padding(.vertical, 12)
            }
        }
        .background(Color.black)
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 看剧

/// 只画画面（AVPlayerLayer）：控件是自己画的
struct ShortVideoLayer: UIViewRepresentable {
    let player: AVPlayer
    var fill: Bool

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        v.playerLayer.player = player
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        return v
    }

    func updateUIView(_ v: PlayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        let g: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if v.playerLayer.videoGravity != g { v.playerLayer.videoGravity = g }
    }
}

/// 隔空播放的按钮
struct ShortRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = UIColor(Theme.accent)
        v.prioritizesVideoDevices = true
        return v
    }

    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

/// 选集：一格一集，正在看的是白的，放不了的带锁
struct ShortEpisodeGrid: View {
    let episodes: [ShortEpisodes.Ep]
    let current: Int?
    var watchedUpTo = 0
    let pick: (Int) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 10)], spacing: 10) {
            ForEach(episodes) { ep in
                let on = ep.n == current
                Button { pick(ep.n) } label: {
                    Text("\(ep.n)")
                        .font(.subheadline.weight(on ? .bold : .medium))
                        .monospacedDigit()
                        .foregroundStyle(on ? Color.black : (ep.ok ? (ep.n < watchedUpTo ? DSInk.secondary : Color.white) : DSInk.tertiary))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(on ? Color.white : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            if !ep.ok {
                                Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(DSInk.tertiary).padding(5)
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(!ep.ok)
                .accessibilityLabel(on ? "第 \(ep.n) 集，正在看" : "第 \(ep.n) 集")
            }
        }
    }
}

struct ShortWatchView: View {
    let target: ShortWatchTarget
    private let store = ShortsStore.shared
    private let playback = ShortPlayback.shared
    @Environment(\.dismiss) private var dismiss
    @State private var meta: ShortEpisodes?
    @State private var loadError: String?
    @State private var current: Int?
    @State private var showEpisodes = false
    @State private var introOpen = false
    @State private var scrub: Double?
    @State private var resumeEpisode: Int?
    @State private var resumePosition: Double = 0
    @State private var watchedUpTo = 0

    /// 分集表带回来的名字、封面、简介补上（从收藏、看过进来的只有名字和封面）
    private var drama: ShortDrama {
        let d = target.drama
        guard let m = meta else { return d }
        return ShortDrama(id: d.id, title: d.title.isEmpty ? (m.title ?? d.title) : d.title, cover: d.cover ?? m.cover,
                          intro: d.intro ?? m.intro, eps: max(d.eps ?? 0, m.total), tags: d.tags)
    }

    private var episodes: [ShortEpisodes.Ep] { meta?.episodes ?? [] }
    private var total: Int { max(meta?.total ?? 0, episodes.count, target.drama.eps ?? 0) }
    private var isCurrent: Bool { playback.drama?.id == target.drama.id && playback.platform == target.platform }

    private func nextEpisode(after n: Int?) -> Int? {
        guard let n, let i = episodes.firstIndex(where: { $0.n == n }) else { return nil }
        return episodes[(i + 1)...].first { $0.ok }?.n
    }

    var body: some View {
        GeometryReader { geo in
            let ins = geo.safeAreaInsets
            let full = CGSize(width: geo.size.width + ins.leading + ins.trailing, height: geo.size.height + ins.top + ins.bottom)
            let wide = full.width >= 700 || (full.width > full.height && full.width >= 560)
            let panel: CGFloat = wide ? min(400, max(300, full.width * 0.34)) : 0
            HStack(spacing: 0) {
                stage(CGSize(width: full.width - panel, height: full.height), ins: ins, wide: wide)
                if wide {
                    sidePanel
                        .padding(.top, ins.top)
                        .padding(.trailing, ins.trailing)
                        .padding(.bottom, ins.bottom)
                        .frame(width: panel, height: full.height)
                        .background(Color(white: 0.06))
                }
            }
            .frame(width: full.width, height: full.height)
            .background(Color.black)
            .ignoresSafeArea()
        }
        .background(Color.black)
        .toolbar(.hidden, for: .navigationBar)
        // 整屏：自己画的导航胶囊（iPhone 底下、iPhone Duo 侧边那一列）和系统标签栏都收起，免得压住底下的控件
        .hidesNavChrome()
        .duoHidesTabBar()
        .persistentSystemOverlays(.hidden)
        .task { await load() }
        .onDisappear { playback.stop() }
        .sheet(isPresented: $showEpisodes) { episodeSheet }
    }

    // MARK: 取分集表、开第一集

    private func load() async {
        playback.onEnded = { n in advance(after: n) }
        switch await store.episodes(target.platform, target.drama.id) {
        case .success(let m):
            guard !m.episodes.isEmpty else {
                loadError = "这部剧现在没有能看的集"
                return
            }
            meta = m
            let saved = store.progress(target.platform, target.drama.id)
            watchedUpTo = saved?.episode ?? 0
            let want = target.episode ?? saved?.episode ?? m.episodes.first!.n
            let n = m.episodes.contains { $0.n == want && $0.ok } ? want : (m.episodes.first { $0.ok }?.n ?? m.episodes.first!.n)
            if target.episode == nil, saved?.episode == n, let p = saved?.position, p > 3 {
                resumeEpisode = n
                resumePosition = p
            }
            await Task.yield()
            current = n
        case .failure(let e):
            loadError = e.isNetwork ? "网络连接异常，请重试" : e.message
        }
    }

    private func open(_ n: Int) {
        let r = n == resumeEpisode ? resumePosition : 0
        resumeEpisode = nil
        watchedUpTo = max(watchedUpTo, n)
        playback.open(platform: target.platform, drama: drama, episode: n, resume: r)
    }

    private func go(_ n: Int) {
        guard n != current else { return }
        if let c = current, abs(n - c) == 1 {
            withAnimation(.easeInOut(duration: 0.35)) { current = n }
        } else {
            current = n
        }
    }

    /// 一集放完：翻到下一集；最后一集就停在「全剧终」
    private func advance(after n: Int) {
        guard let next = nextEpisode(after: n) else { return }
        withAnimation(.easeInOut(duration: 0.4)) { current = next }
    }

    // MARK: 画面

    private func stage(_ size: CGSize, ins: EdgeInsets, wide: Bool) -> some View {
        ZStack {
            Color.black
            if let e = loadError {
                failure(e) { Task { loadError = nil; await load() } }
            } else if episodes.isEmpty {
                ProgressView().tint(.white).controlSize(.large)
            } else {
                pager(size, wide: wide)
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                    .frame(height: min(320, size.height * 0.42))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
                LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: ins.top + 90)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                centerState
                controls(ins: ins, wide: wide)
            }
            topBar
                .padding(.top, ins.top + 4)
                .padding(.leading, ins.leading + 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func pager(_ size: CGSize, wide: Bool) -> some View {
        // 竖的画面、竖的屏幕、屏幕比画面窄：铺满（两边各裁一点，字幕在底下不受影响）；不然留黑边
        let screen = size.width / max(size.height, 1)
        let fill = !wide && playback.videoAspect < 0.8 && screen <= playback.videoAspect && screen / playback.videoAspect > 0.78
        return ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(episodes) { ep in
                    page(ep, fill: fill)
                        .frame(width: size.width, height: size.height)
                        .id(ep.n)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.hidden)
        .contentMargins(0, for: .scrollContent)
        .ignoresSafeArea()
        .onChange(of: current) { _, n in
            if let n { open(n) }
        }
    }

    private func page(_ ep: ShortEpisodes.Ep, fill: Bool) -> some View {
        ZStack {
            Color.black
            if isCurrent, playback.episode == ep.n {
                ShortVideoLayer(player: playback.player, fill: fill)
            } else {
                RemoteImage(url: drama.coverURL, maxPixel: 500)
                    .blur(radius: 28)
                    .opacity(0.4)
                    .clipped()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if isCurrent, playback.episode == ep.n { playback.togglePause() } }
        .accessibilityElement()
        .accessibilityLabel("第 \(ep.n) 集")
        .accessibilityAddTraits(.startsMediaSession)
        .accessibilityAction(named: "播放或暂停") { playback.togglePause() }
    }

    @ViewBuilder
    private var centerState: some View {
        if isCurrent {
            switch playback.state {
            case .loading:
                ProgressView().tint(.white).controlSize(.large).allowsHitTesting(false)
            case .paused:
                Image(systemName: "play.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.5), radius: 12)
                    .allowsHitTesting(false)
            case .failed(let msg):
                failure(msg) { playback.retry() }
            case .ended where nextEpisode(after: playback.episode) == nil:
                VStack(spacing: 14) {
                    Text("全剧终").font(.title2.bold()).foregroundStyle(.white)
                    Text(drama.title).font(.subheadline).foregroundStyle(DSInk.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        if let first = episodes.first?.n { Button("从第 1 集重看") { go(first) }.buttonStyle(.bordered) }
                        Button("返回") { dismiss() }.buttonStyle(.borderedProminent)
                    }
                }
                .padding(24)
            default:
                EmptyView()
            }
        }
    }

    private func failure(_ msg: String, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32))
                .foregroundStyle(DSInk.secondary)
            Text(msg)
                .font(.subheadline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("重试", action: retry).buttonStyle(.bordered)
                if let next = nextEpisode(after: current) { Button("下一集") { go(next) }.buttonStyle(.bordered) }
            }
        }
    }

    private var topBar: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.left")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .glassEffect(.regular, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回")
    }

    private func controls(ins: EdgeInsets, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer(minLength: 0)
            if let cue = playback.cue, isCurrent {
                Text(cue)
                    .font(.system(size: wide ? 20 : 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.9), radius: 3)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
            HStack(alignment: .bottom, spacing: 12) {
                info(wide: wide)
                Spacer(minLength: 8)
                rail
            }
            progressRow
        }
        .padding(.leading, ins.leading + 16)
        .padding(.trailing, (wide ? 0 : ins.trailing) + 12)
        .padding(.bottom, ins.bottom + 8)
    }

    private func info(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(drama.title)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(episodeLine)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.8))
            if !wide {
                if let intro = drama.intro {
                    Text(intro)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(introOpen ? 10 : 2)
                        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { introOpen.toggle() } }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(introOpen ? "收起简介" : "展开简介")
                }
                Button { showEpisodes = true } label: {
                    Label("选集 · 共 \(total) 集", systemImage: "square.grid.3x3")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .glassEffect(.regular, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 6)
    }

    private var episodeLine: String {
        let n = current ?? playback.episode
        let name = store.platformName(target.platform)
        return total > 0 ? "第 \(n) 集 · 共 \(total) 集 · \(name)" : "第 \(n) 集 · \(name)"
    }

    private var rail: some View {
        let fav = store.isFavorite(target.platform, target.drama.id)
        return VStack(spacing: 14) {
            railButton(fav ? "heart.fill" : "heart", fav ? "已收藏" : "收藏", tint: fav ? .pink : .white) {
                store.toggleFavorite(target.platform, drama)
            }
            Menu {
                ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { (s: Double) in
                    Button {
                        playback.setSpeed(Float(s))
                    } label: {
                        if Float(s) == store.speed { Label(speedText(Float(s)), systemImage: "checkmark") } else { Text(speedText(Float(s))) }
                    }
                }
            } label: {
                railLabel("gauge.with.needle", store.speed == 1 ? "倍速" : speedText(store.speed), tint: .white)
            }
            .accessibilityLabel("倍速：\(speedText(store.speed))")
            if playback.hasSubtitles {
                railButton(store.subtitlesOn ? "captions.bubble.fill" : "captions.bubble", "字幕", tint: store.subtitlesOn ? .white : DSInk.tertiary) {
                    store.setSubtitles(!store.subtitlesOn)
                }
            }
            ShortRoutePicker()
                .frame(width: 44, height: 44)
                .glassEffect(.regular, in: Circle())
                .accessibilityLabel("隔空播放")
        }
    }

    private func speedText(_ s: Float) -> String {
        var t = String(format: "%.2f", Double(s))
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t + "×"
    }

    private func railButton(_ icon: String, _ label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) { railLabel(icon, label, tint: tint) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func railLabel(_ icon: String, _ label: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .glassEffect(.regular, in: Circle())
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
        }
    }

    private var progressRow: some View {
        HStack(spacing: 10) {
            Text(clock(scrub ?? playback.position))
            Slider(value: Binding(get: { min(scrub ?? playback.position, max(1, playback.duration)) }, set: { scrub = $0 }),
                   in: 0...max(1, playback.duration),
                   onEditingChanged: { editing in
                       if !editing, let s = scrub {
                           playback.seek(to: s)
                           scrub = nil
                       }
                   })
            .tint(.white)
            .disabled(!isCurrent || playback.duration <= 0)
            .accessibilityLabel("进度")
            Text(clock(playback.duration))
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white.opacity(0.8))
    }

    private func clock(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "0:00" }
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    // MARK: 宽屏的右边、窄屏的选集

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(drama.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(3)
                Text(total > 0 ? "\(store.platformName(target.platform)) · 共 \(total) 集" : store.platformName(target.platform))
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
                if let tags = drama.tags, !tags.isEmpty {
                    Text(tags.joined(separator: " · ")).font(.footnote).foregroundStyle(DSInk.secondary)
                }
                if let intro = drama.intro {
                    Text(intro).font(.subheadline).foregroundStyle(DSInk.secondary).lineLimit(8)
                }
            }
            .padding(20)
            Divider().overlay(DSFill.hairline)
            ScrollView {
                ShortEpisodeGrid(episodes: episodes, current: current, watchedUpTo: watchedUpTo) { go($0) }
                    .padding(16)
            }
        }
    }

    private var episodeSheet: some View {
        NavigationStack {
            ScrollView {
                ShortEpisodeGrid(episodes: episodes, current: current, watchedUpTo: watchedUpTo) { n in
                    showEpisodes = false
                    go(n)
                }
                .padding(20)
            }
            .navigationTitle("选集 · 共 \(total) 集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { showEpisodes = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
