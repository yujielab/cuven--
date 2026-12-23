import SwiftUI

// MARK: - 自己的媒体服务器（搜索页「我的服务器」、主页那一排的标题、「我的」里那台的「浏览」点进来）
//
// 用户要求 2026-12-23「不要扫库应该用高效的办法对这种大型emby库」：和官方客户端一样，每个媒体库一排最新加入的，滚到哪一排才取哪一排；
// 点标题进这个库的整页，翻到哪儿取到哪儿。只有一个库的直接就是整页。不写有多少部、多少个库（用户要求全局去掉影片计数）

extension ExternalSort {
    var title: String {
        switch self {
        case .added: return L("最新加入")
        case .released: return L("上映日期")
        case .rating: return L("评分")
        case .name: return L("片名")
        }
    }
}

/// 两页共用的外框：大标题、边距、整页铺满（和文件夹页同一套）
private struct ServerFrame<Content: View>: View {
    let title: String
    @ViewBuilder var content: (DSMetrics) -> Content

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let metrics = DSMetrics(width: geo.size.width, leadingInset: insets.leading, trailingInset: insets.trailing, height: geo.size.height)
            ScrollView {
                content(metrics)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, metrics.pageTop)
                    .padding(.bottom, metrics.pageBottom)
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
            }
            .scrollIndicators(.hidden)
            .ignoresSafeArea(edges: .horizontal)
        }
        .background(Theme.bg)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
    }
}

/// 没取到：说为什么、怎么办（口令、证书的事去「我的」里改），再给一颗「重试」
private struct ServerProblem: View {
    let error: ExternalError
    let server: String
    let retry: () -> Void
    @State private var signingIn: ExternalServer?

    var body: some View {
        ContentUnavailableView {
            Label(L("无法载入"), systemImage: "wifi.exclamationmark")
        } description: {
            Text(error.message)
        } actions: {
            // 口令、地址的事重试也没用：直接去改
            if error.needsSignIn, let s = ExternalStore.shared.server(server) {
                Button(L("登录信息")) { signingIn = s }
                    .buttonStyle(.bordered)
            } else {
                Button(L("重试"), action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
        .sheet(item: $signingIn, onDismiss: { if !ExternalStore.shared.needsHand(server) { retry() } }) { ExternalServerSheet(mode: .signIn($0)) }
    }
}

private struct ServerEmpty: View {
    var body: some View {
        ContentUnavailableView(L("没有影片"), systemImage: "play.rectangle.on.rectangle")
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
    }
}

/// 一台服务器
struct ServerView: View {
    let id: String
    @State private var libraries: [ExternalRoot]?
    @State private var failed: ExternalError?
    @State private var attempt = 0

    var body: some View {
        let name = ExternalStore.shared.server(id)?.name ?? ""
        if let l = libraries, l.count == 1 {
            ServerLibraryView(server: id, root: l[0], title: name)
        } else {
            ServerFrame(title: name) { m in
                if let l = libraries {
                    if l.isEmpty {
                        ServerEmpty()
                    } else {
                        LazyVStack(alignment: .leading, spacing: m.shelfGap) {
                            ForEach(l) { ServerShelf(server: id, root: $0, metrics: m) }
                        }
                    }
                } else if let failed {
                    ServerProblem(error: failed, server: id) { self.failed = nil; attempt += 1 }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 240)
                }
            }
            .task(id: attempt) { await load() }
        }
    }

    private func load() async {
        guard libraries == nil else { return }
        do { libraries = try await ExternalStore.shared.libraries(id) } catch {
            let e = ExternalStore.plain(error)
            if e != .cancelled { failed = e }
        }
    }
}

/// 服务器页上的一排：这个媒体库最新加入的。滚到了才取；里面没有影片的整排不出现
private struct ServerShelf: View {
    @Environment(AppModel.self) private var model
    let server: String
    let root: ExternalRoot
    let metrics: DSMetrics
    @State private var feed: ServerFeed

    init(server: String, root: ExternalRoot, metrics: DSMetrics) {
        self.server = server; self.root = root; self.metrics = metrics
        _feed = State(initialValue: ServerFeed(.library(server: server, root: root, sort: .added), size: 20))
    }

    var body: some View {
        if feed.entries.isEmpty && feed.done && feed.failed == nil {
            Color.clear.frame(height: 0)
        } else {
            DSSection(title: root.name, metrics: metrics, route: .serverLibrary(server, root)) {
                if feed.entries.isEmpty, feed.failed != nil {
                    ServerRetry { Task { await feed.retry() } }
                        .frame(height: (metrics.posterWidth * 1.5).rounded())
                } else {
                    DSShelf(metrics: metrics) {
                        if feed.entries.isEmpty {
                            ForEach(0..<8, id: \.self) { _ in blank }
                        } else {
                            ForEach(feed.entries) { card($0) }
                        }
                    }
                }
            }
            .task { if feed.entries.isEmpty { await feed.more() } }
        }
    }

    private var blank: some View {
        let w = metrics.posterWidth, shape = RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous)
        return shape.fill(DSFill.placeholder)
            .frame(width: w, height: (w * 1.5).rounded())
            .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
            .accessibilityHidden(true)
    }

    @ViewBuilder private func card(_ e: HomeEntry) -> some View {
        let w = metrics.posterWidth, slot = "server-shelf-\(root.id)"
        switch e {
        case .movie(let v):
            let art = model.posterArt(v, width: w)
            ZoomLink(route: .movie(v), slot: slot) {
                DSPosterLockup(art: art.url, title: model.title(v), subtitle: model.year(v).map { String($0) }, metrics: metrics, width: w, logo: art.logo, bare: art.bare)
            }
            .accessibilityIdentifier("server-movie")
            .movieMenu(v)
        case .series(let s):
            let art = model.seriesPosterArt(s, width: w)
            ZoomLink(route: .series(s), slot: slot) {
                DSPosterLockup(art: art.url, title: s.displayTitle(model.seriesMetas[s.path]), subtitle: s.seasonText, metrics: metrics, width: w, logo: art.logo, bare: art.bare)
            }
            .accessibilityIdentifier("server-series")
            .seriesMenu(s)
        }
    }
}

/// 一个媒体库的整页：海报网格，翻到底接着取；右上角换怎么排
struct ServerLibraryView: View {
    let server: String
    let root: ExternalRoot
    /// 整台只有这一个库：标题用服务器的名字
    var title: String?
    @State private var sort = ExternalSort.added
    @State private var feed: ServerFeed

    init(server: String, root: ExternalRoot, title: String? = nil) {
        self.server = server; self.root = root; self.title = title
        _feed = State(initialValue: ServerFeed(.library(server: server, root: root, sort: .added)))
    }

    var body: some View {
        ServerFrame(title: title ?? root.name) { m in
            if feed.entries.isEmpty, let e = feed.failed {
                ServerProblem(error: e, server: server) { Task { await feed.retry() } }
            } else if feed.entries.isEmpty, feed.done {
                ServerEmpty()
            } else {
                VStack(spacing: m.gridRowGap) {
                    EntryGrid(entries: feed.entries, metrics: m, slot: "server-grid", movieID: "server-movie", seriesID: "server-series", feed: feed)
                    // 往后取的那一页没问成：已经有的留着，底下一颗「重试」
                    if feed.failed != nil { ServerRetry { Task { await feed.retry() } } }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker(L("排序"), selection: $sort) {
                        ForEach(ExternalSort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .accessibilityLabel(L("排序"))
                .accessibilityValue(sort.title)
                .accessibilityIdentifier("server-sort")
            }
        }
        .onChange(of: sort) { _, now in feed = ServerFeed(.library(server: server, root: root, sort: now)) }
        // 第一页（退回来时已经有的不再取）；后面几页由网格翻到底时取
        .task(id: sort) { if feed.entries.isEmpty { await feed.more() } }
    }
}

/// 「无法载入。轻点以重试。」（和「全部影片」分类页底下的同一种描边胶囊）
private struct ServerRetry: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(L("无法载入。轻点以重试。"), systemImage: "arrow.clockwise")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 40)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.4), lineWidth: 1))
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("server-retry")
    }
}
