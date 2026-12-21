import SwiftUI

// 一家平台的整页（用户要求 2026-12-16「确保所有平台的api接口都用上并且调用正常」）：短剧首页每一家的名字点进来。
// 顶上横幅（有的话）→ 片单的标签（热门、最新、推荐、配音……这家的每个片单接口一个）→ 分类（有的话：能按分类取片单的直接取，
// 这家没有按分类取片单接口的，点了在这一家里按分类名搜）→ 瀑布流，翻到底取下一页。
// 样子和书架、首页同一套：黑底、9 : 16 的卡、白色胶囊标签；iPhone Duo 折起时和书架一样让出侧边那一列。

struct ShortPlatformView: View {
    let platformID: String
    private let store = ShortsStore.shared

    /// 现在看的：一个片单，或者一个分类
    private enum Pick: Hashable {
        case feed(String)
        case category(ShortCategory)
    }

    @State private var pick: Pick?
    @State private var cats: [ShortCategory] = []
    @State private var banner: [ShortDrama] = []
    @State private var items: [ShortDrama] = []
    @State private var page = 1
    @State private var more = false
    @State private var loading = false
    @State private var failure: String?
    /// 换了片单、分类：之前没回来的那次作废
    @State private var gen = 0

    private var platform: ShortPlatform? { store.platforms.first { $0.id == platformID } }

    var body: some View {
        GeometryReader { geo in
            let ins = geo.safeAreaInsets
            let m = DSMetrics(width: geo.size.width, leadingInset: ins.leading, trailingInset: ins.trailing, height: geo.size.height)
            let extra = ShortsHomeView.freedColumn(ins)
            let width = ShortsHomeView.flowWidth(max(0, geo.size.width - m.margin * 2), m, extra)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !banner.isEmpty { bannerRow(m, extra: extra) }
                    if (platform?.feeds.count ?? 0) > 1 { feedTabs(m, extra: extra) }
                    if !cats.isEmpty { catRow(m, extra: extra) }
                    grid(m, width: width, extra: extra)
                }
                .padding(.vertical, 12)
            }
            .ignoresSafeArea(.container, edges: extra > 0 ? .trailing : [])
            .refreshable {
                store.forgetFeeds()
                await load(reset: true)
            }
        }
        .background(Color.black)
        .hidesNavChrome()
        .duoHidesTabBar()
        .navigationTitle(platform?.name ?? L("短剧"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await start() }
    }

    // MARK: 取

    private func start() async {
        guard pick == nil else { return }
        if store.platforms.isEmpty { await store.refreshIfNeeded() }
        guard let p = platform else {
            failure = L("找不到这个平台。")
            return
        }
        pick = p.feeds.first.map { Pick.feed($0.key) }
        if p.banner == true {
            Task {
                let list = await store.banner(p.id)
                withAnimation(.smooth) { banner = list }
            }
        }
        if p.cats == true {
            Task {
                if case .success(let list) = await store.categories(p.id) { withAnimation(.smooth) { cats = list } }
            }
        }
        await load(reset: true)
    }

    private func select(_ next: Pick) {
        guard next != pick else { return }
        Haptics.selection()
        withAnimation(.snappy(duration: 0.2)) { pick = next }
        Task { await load(reset: true) }
    }

    private func load(reset: Bool) async {
        guard let p = platform, let pick else { return }
        if reset {
            gen += 1
            page = 1
            items = []
            more = false
            failure = nil
            loading = false
        }
        guard !loading else { return }
        let mine = gen
        loading = true
        defer { if mine == gen { loading = false } }
        let r: Result<ShortsStore.FeedReply, SecurityAPI.Failure>
        switch pick {
        case .feed(let key):
            r = await store.feed(p.id, key, page: page)
        case .category(let c) where c.search == true:
            // 这家没有按分类取片单的接口：在这一家里按分类名搜（一页）
            switch await store.search(p.id, c.name) {
            case .success(let list): r = .success(ShortsStore.FeedReply(items: list, more: false, lang: nil))
            case .failure(let f): r = .failure(f)
            }
        case .category(let c):
            r = await store.category(p.id, c.id, page: page)
        }
        guard mine == gen else { return }
        switch r {
        case .success(let v):
            let seen = Set(items.map(\.id))
            items += v.items.filter { !seen.contains($0.id) }
            more = (v.more ?? false) && !v.items.isEmpty
            page += 1
        case .failure(let f):
            if items.isEmpty { failure = f.isNetwork ? L("无法连接网络。请检查网络连接后重试。") : L("请稍后再试。") }
            more = false
        }
    }

    private func loadMore() {
        guard more, !loading else { return }
        Task { await load(reset: false) }
    }

    // MARK: 画

    /// 横幅：一排大一点的卡
    private func bannerRow(_ m: DSMetrics, extra: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(banner) { d in
                    NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: platformID, drama: d))) {
                        ShortFlowCard(drama: d, progress: store.progress(platformID, d.id))
                            .frame(width: 150)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .padding(.leading, m.margin)
            .padding(.trailing, extra > 0 ? 14 : m.margin)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// 片单的标签：这家的每个片单一个
    private func feedTabs(_ m: DSMetrics, extra: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(platform?.feeds ?? [], id: \.key) { f in
                    Button { select(.feed(f.key)) } label: { chip(L10n.t(f.name), on: pick == .feed(f.key)) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.leading, m.margin)
            .padding(.trailing, extra > 0 ? 14 : m.margin)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// 分类：按名字搜的那种带个放大镜
    private func catRow(_ m: DSMetrics, extra: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("分类"))
                .font(ShortStyle.text(12, .medium, relativeTo: .caption1))
                .foregroundStyle(DSInk.tertiary)
                .padding(.horizontal, m.margin)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(cats) { c in
                        Button { select(.category(c)) } label: { chip(c.name, on: pick == .category(c), search: c.search == true) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.leading, m.margin)
                .padding(.trailing, extra > 0 ? 14 : m.margin)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder
    private func grid(_ m: DSMetrics, width: CGFloat, extra: CGFloat) -> some View {
        let trailing = extra > 0 ? 14 : m.margin
        if items.isEmpty {
            if let failure {
                ContentUnavailableView {
                    Label(L("无法载入"), systemImage: "wifi.exclamationmark")
                } description: {
                    Text(failure)
                } actions: {
                    Button(L("重试")) { Task { await load(reset: true) } }.buttonStyle(.bordered).tint(.white)
                }
                .frame(minHeight: 320)
                .padding(.trailing, extra)
            } else if loading || pick == nil {
                ShortGridSkeleton(width: width)
                    .padding(.leading, m.margin)
                    .padding(.trailing, trailing)
            } else {
                ContentUnavailableView(L("暂时没有短剧"), systemImage: "play.rectangle.on.rectangle",
                                       description: (platform?.feeds.count ?? 0) > 1 || !cats.isEmpty ? Text(L("请尝试其他标签或分类。")) : nil)
                    .frame(minHeight: 320)
                    .padding(.trailing, extra)
            }
        } else {
            ShortsWaterfall(
                slots: items.map { .drama($0, platform: platformID, progress: store.progress(platformID, $0.id)) },
                width: width,
                onNearEnd: { loadMore() })
                .padding(.leading, m.margin)
                .padding(.trailing, trailing)
            if loading {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
        }
    }

    private func chip(_ text: String, on: Bool, search: Bool = false) -> some View {
        HStack(spacing: 4) {
            if search { Image(systemName: "magnifyingglass").font(.system(size: 10, weight: .semibold)) }
            Text(text)
                .font(ShortStyle.text(13, .medium, relativeTo: .footnote))
                .lineLimit(1)
        }
        .foregroundStyle(on ? ShortStyle.accent : Color.white.opacity(0.85))
        .padding(.horizontal, 13)
        .frame(height: 32)
        .background { Capsule().fill(on ? Color.white : Color.clear) }
        .overlay { Capsule().strokeBorder(Color.white.opacity(on ? 0 : 0.16), lineWidth: 1) }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
