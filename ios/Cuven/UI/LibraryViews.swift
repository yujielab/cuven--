import SwiftUI

// MARK: - 资料库、搜索、年份页、文件夹页、整页清单共用的部件（资料库本身见 LibraryShowcase.swift）
//
// 依据（编号见 docs/ios-design.md）：
// · 只用系统的标准网格与列表（T23、C20、C29），不做花样版式；
// · 每排张数、边距、卡间距都跟设计系统 DSMetrics（S3、S5、S6），折起和展开是同一套设计长大（S1、D2）；
// · 字一律用系统文字样式，层级靠字重和 .secondary（F15、F18）；不画描边、不垫底板，分组只靠留白（F3、F12）；
// · 点开是系统的推入 / 缩放转场（F53），更多操作在长按菜单里（C21、C43）。

// MARK: 海报网格

/// 海报网格（T23、C20：标准网格；每行 3 / 4 / 6 张：DSMetrics.gridColumns）。电影和剧集都能放（HomeEntry）。
/// 卡上只有画面（纯净画面 + 字标，或印着片名的海报），卡下不写字（T20、F80）；看了一半的底部一条细进度（F36）
struct EntryGrid: View {
    @Environment(AppModel.self) private var model
    let entries: [HomeEntry]
    let metrics: DSMetrics
    /// 缩放转场的来源（同一部片可能也在别的排里，各算各的）
    var slot = "grid"
    var movieID = "grid-movie"
    var seriesID = "grid-series"
    /// 翻到哪儿取到哪儿的（服务器的页面）：最后几张出现就接着取，后面垫一行占位卡
    var feed: ServerFeed? = nil
    /// 「已下载」那一页：右上角带下载角标（没下完的看得出来）
    var downloads = false

    var body: some View {
        let n = metrics.gridColumns()
        let w = max(40, metrics.gridCardWidth())
        let tail = feed == nil ? [] : Set(entries.suffix(6).map(\.id))
        // 行距比列距宽一些（gridRowGap：竖着的间距大于横着的），一面海报墙看着不挤（以前 gutter + 6）
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(w), spacing: metrics.gutter, alignment: .top), count: n),
                  alignment: .leading, spacing: metrics.gridRowGap) {
            ForEach(entries) { e in
                cell(e, width: w).onAppear {
                    if tail.contains(e.id) { next() }
                    // 露出来的这几张，字标先问
                    if feed != nil { ExternalStore.shared.showing(e) }
                }
            }
            if let feed, !feed.done, feed.failed == nil {
                // 占位：补满这一行，再垫一行（一张都还没有时两行）。编号跟着第几页走：取回来的全是有过的、占位还在屏上时，
                // 换了编号再「出现」一次，接着取
                let gap = (n - entries.count % n) % n + (entries.isEmpty ? n * 2 : n)
                ForEach((0..<gap).map { feed.turn * 100 + $0 }, id: \.self) { k in
                    let shape = RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous)
                    shape.fill(DSFill.placeholder)
                        .frame(width: w, height: (w * 1.5).rounded())
                        .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
                        .accessibilityHidden(k % 100 != 0)
                        .accessibilityLabel(L("正在载入"))
                        .onAppear { if k % 100 == 0 { next() } }
                }
            }
        }
        .padding(.horizontal, metrics.margin)
    }

    private func next() {
        if let feed { Task { await feed.more() } }
    }

    @ViewBuilder private func cell(_ e: HomeEntry, width w: CGFloat) -> some View {
        switch e {
        case .movie(let v):
            let art = model.posterArt(v, width: w)
            ZoomLink(route: .movie(v), slot: slot) {
                LibraryGridCard(art: art.url, title: model.title(v), subtitle: model.year(v).map { String($0) },
                                width: w, progress: model.playback.entry(v.path)?.fraction, logo: art.logo, bare: art.bare)
                    .downloadBadge(downloads ? v.path : nil)
            }
            .accessibilityIdentifier(movieID)
            .movieMenu(v)
        case .series(let s):
            let art = model.seriesPosterArt(s, width: w)
            ZoomLink(route: .series(s), slot: slot) {
                LibraryGridCard(art: art.url, title: s.displayTitle(model.seriesMetas[s.path]), subtitle: s.seasonText,
                                width: w, logo: art.logo, bare: art.bare)
                    .downloadBadge(downloads ? s.path : nil, season: true)
            }
            .accessibilityIdentifier(seriesID)
            .seriesMenu(s)
            .task { await model.ensureCardMeta(s) }
        }
    }
}

/// 只有电影的网格（文件夹页、搜索页的最近添加）
struct LibraryGrid: View {
    let videos: [Video]
    let metrics: DSMetrics
    var slot = "grid"
    var identifier = "grid-movie"

    var body: some View {
        EntryGrid(entries: videos.map { .movie($0) }, metrics: metrics, slot: slot, movieID: identifier)
    }
}

/// 网格里的一张：2:3 海报，圆角 12（和 DSPosterLockup 同一个样子）。logo：画面没有片名时压在下面的字标。
/// 片名和年份只给旁白（F75）
struct LibraryGridCard: View {
    let art: URL?
    let title: String
    var subtitle: String? = nil
    let width: CGFloat
    var progress: Double? = nil
    var logo: URL? = nil
    /// 画面上没有片名、也没有字标（AppModel.posterArt 的 bare）：写出来
    var bare = false

    var body: some View {
        let h = (width * 1.5).rounded()
        // 圆角取 DSRadius.card（海报这么窄是 12，和 DSPosterLockup 同一个数）
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(width), style: .continuous)
        DSFill.placeholder
            .overlay { RemoteImage(url: art, maxPixel: width * 3, placeholder: .clear) }
            .frame(width: width, height: h)
            .overlay {
                if logo != nil || bare || art == nil { DSPosterLogo(logo: logo, size: CGSize(width: width, height: h), title: title) }
            }
            .overlay(alignment: .bottom) {
                if let p = progress, p > 0.01 {
                    LibraryProgressBar(fraction: p)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                }
            }
            .clipShape(shape)
            // 一圈细边（设计复查）：一墙海报压在纯黑上，暗的海报没有这圈边就化进底里、和隔壁连成一片
            .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
            .contentShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([title, subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: L("，")))
            // 看了一半的：底下那条进度旁白也念出来（「已看 40%」：F36 不只靠画面表达，F76；设计轮 2（并行·library））
            .accessibilityValue(watched)
    }

    private var watched: String {
        guard let p = progress, p > 0.01 else { return "" }
        return L("已看 \(Int((min(1, p) * 100).rounded()))%")
    }
}

/// 看到哪儿：一条细胶囊（F36）
private struct LibraryProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                Capsule().fill(.white).frame(width: max(4, g.size.width * min(1, fraction)))
            }
        }
        .frame(height: 4)
    }
}

/// 「2 小时前」「昨天」这类相对时间；入库时间是 ISO 8601（有的带毫秒）
enum Relative {
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    static func date(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        return fractional.date(from: s) ?? plain.date(from: s)
    }

    static func string(_ d: Date) -> String {
        // 跟界面语言走（不带 locale 的话用的是系统的语言）
        d.formatted(Date.RelativeFormatStyle(presentation: .named, locale: L10n.locale))
    }
}

// MARK: - 搜索
//
// 系统大标题与系统搜索栏，提示「电影、剧集、年份」（C13、F90、C62：提示写清能搜什么，边输边出结果）。
// 没输入：「文件夹」一排（片库根下一级）和「最近添加」海报网格（C61：搜索页先给能浏览的东西）。
// 输入了（用户要求，照 Apple TV 的搜索和网页版）：上面一排胶囊分类「全部 / 电影 / 剧集」（选中的那颗填实，换的时候滑过去）。
// 「全部」和网页版一样，电影和剧集样子不同、一眼分得出：剧集一排 16:9 横卡（画面 + 字标），电影一排竖海报；最相关的那一类在上（C63）。
// 「电影」「剧集」是一行一部的列表：缩略图（电影竖海报、剧集 16:9）、片名、「电影 · 动作 · 2026 年」，右边一颗「•••」菜单，行间细线。

/// 搜索结果的分类（Apple TV 的「热门结果 / 电影 / 电视节目」）
enum SearchScope: String, CaseIterable, Identifiable {
    case all = "全部", movies = "电影", shows = "剧集"
    var id: String { rawValue }
}

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var scope: SearchScope = .all
    @Namespace private var scopeNS
    /// 搜索框有没有光标：iPad 接着键盘按 ⌘F（或 ⌘4）切到这一页时直接放进去，接着就能打字（AppNav）
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZoomStack {
            GeometryReader { geo in
                // 系统栏竖在侧边（iPhone Duo 折起时 / 展开横拿时）：搜索框不挂在底部的标签栏上，得在标题下面一直显示
                let sideBars = abs(geo.safeAreaInsets.leading - geo.safeAreaInsets.trailing) > 30
                let insets = geo.safeAreaInsets
                // 不带高：键盘弹出来时版面不跟着变。
                // 内容单拆一个视图（SearchContent）：键盘一弹一收（往下滚就收起键盘）这一层跟着重跑，传下去的字、宽、分类都没变，
                // 里面就不重算。卡顿：以前每次都把整个片库重新搜一遍（每部都过两道正则）、没输入时把整个片库按入库时间排一遍，
                // 正好撞在开始滚的那一下
                SearchContent(query: query,
                              metrics: DSMetrics(width: geo.size.width, leadingInset: insets.leading, trailingInset: insets.trailing),
                              scope: $scope, scopeNS: scopeNS)
                    .searchable(text: $query, placement: sideBars ? .navigationBarDrawer(displayMode: .always) : .automatic,
                                prompt: L("电影、剧集、年份"))
                    .searchFocused($searchFocused)
            }
            .pageGround()
            .navigationTitle(L("搜索"))
            // C13：顶层页用大标题，往上滚收成小标题
            .navigationBarTitleDisplayMode(.large)
        }
        // 键盘快捷键切到搜索（⌘F「查找影片」、⌘4）：光标直接放进搜索框，和系统 App 的 ⌘F 一样
        .onChange(of: AppNav.shared.serial) { _, _ in
            if AppNav.shared.wanted == .search { searchFocused = true }
        }
        // 点进搜索框：框边走一遍 Border beam（和短剧的搜索框同一款，只走一遍，见 SearchFieldBeam）
        .onChange(of: searchFocused) { _, now in
            if now { SearchFieldBeam.play() }
        }
        // 遥测：搜索（内部防抖，停下 1.2 秒才算一次，逐字不计）
        .onChange(of: query) { _, q in Telemetry.shared.searchTyped(q) }
        // 详情页演员弹层「在资料库中搜索」：把名字填进搜索框
        .onChange(of: model.searchRequest, initial: true) { _, q in
            guard let q else { return }
            query = q
            model.searchRequest = nil
        }
    }
}

/// 搜索页的内容：没输入是文件夹 + 最近添加，输入了是结果（为什么单拆一个视图见 SearchView）
private struct SearchContent: View {
    @Environment(AppModel.self) private var model
    let query: String
    let metrics: DSMetrics
    @Binding var scope: SearchScope
    let scopeNS: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var search = LibrarySearch()
    /// 按「重试」加一，和搜索词一起当 task 的 id
    @State private var attempt = 0

    var body: some View { content(metrics) }

    private func content(_ metrics: DSMetrics) -> some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            Group {
                if q.isEmpty {
                    landing(metrics)
                } else {
                    results(metrics)
                }
            }
            // 字、网格、列表留在安全区里；横着的一排自己铺到侧边那一列底下（dsBleedRow）
            .padding(.leading, metrics.leadingInset)
            .padding(.trailing, metrics.trailingInset)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        // 整页铺满（连同侧边那一列）
        .ignoresSafeArea(edges: .horizontal)
        .pageGround()
        .task(id: "\(attempt)|\(q)") { await search.run(q, model) }
        // 搜着的时候片库才读好、又更新了：补进结果
        .onChange(of: model.titleKey) { _, _ in Task { await search.refresh(model) } }
    }

    /// 没输入：文件夹（片库根下一级，有才有）、自己的媒体服务器，和最近入库的 12 部（每行 3 / 4 / 6 张都正好排满）
    @ViewBuilder private func landing(_ metrics: DSMetrics) -> some View {
        let recent = Array(model.movies.sorted { $0.addedKey > $1.addedKey }.prefix(12))
        let store = ExternalStore.shared
        // 文件夹、WebDAV 里还什么都没有的不放
        let servers = store.servers.filter { $0.kind.isMediaServer || store.newcomers[$0.id]?.isEmpty == false }
        if recent.isEmpty && model.folders.isEmpty && model.series.isEmpty && servers.isEmpty
            && (model.phase == .loading || model.phase == .idle) {
            // 片库还在载入（冷启动直接到搜索）：先出「最新加入」那一面网格的占位，到了淡成真海报（HIG Loading）
            SearchSkeletonGrid(metrics: metrics)
                .padding(.top, metrics.pageTop)
        } else if recent.isEmpty && model.folders.isEmpty && servers.isEmpty {
            // F88：空的时候告诉人下一步
            ContentUnavailableView(L("搜索电影、剧集"), systemImage: "magnifyingglass",
                                   description: Text(L("输入片名或年份。")))
                .padding(.top, 60)
        } else {
            VStack(alignment: .leading, spacing: metrics.shelfGap) {
                if !model.folders.isEmpty {
                    DSSection(title: L("文件夹"), metrics: metrics) {
                        DSShelf(metrics: metrics) {
                            ForEach(model.folders) { f in
                                ZoomLink(route: .folder(f), slot: "search-folder") {
                                    FolderCard(folder: f, width: metrics.posterWidth)
                                }
                                .accessibilityIdentifier("folder-card")
                            }
                        }
                    }
                }
                if !servers.isEmpty {
                    DSSection(title: "Cuven Smart Library", metrics: metrics) {
                        DSShelf(metrics: metrics) {
                            ForEach(servers) { s in
                                ZoomLink(route: .server(s.id), slot: "search-server") {
                                    SourceCard(symbol: s.kind.symbol, name: s.name, width: metrics.posterWidth)
                                }
                                .accessibilityIdentifier("server-card")
                            }
                        }
                    }
                }
                if !recent.isEmpty {
                    // 下面是网格不是横排（没有横排上下那 4 点）：用 blockTitleGap，看上去和「文件夹」标题到那一排一样远
                    VStack(alignment: .leading, spacing: metrics.blockTitleGap) {
                        DSShelfTitle(title: L("最新加入"), metrics: metrics)   // 和主页、整页清单同一个说法（Shelf.newest）
                        LibraryGrid(videos: recent, metrics: metrics, slot: "search-recent", identifier: "search-movie")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 大标题到第一块、页底：各页同一套（pageTop / pageBottom），以前 8 / 40
            .padding(.top, metrics.pageTop)
            .padding(.bottom, metrics.pageBottom)
        }
    }

    /// 片库、每台媒体服务器、影片库索引一起搜的结果（LibrarySearch）：同一部只有一张卡，谁先回话先出谁的
    @ViewBuilder private func results(_ metrics: DSMetrics) -> some View {
        let hits = search.hits, more = requestable
        Group {
            if hits.isEmpty && more.isEmpty {
                nothing(metrics)
            } else {
                let films = hits.compactMap { h -> Video? in if case .movie(let v) = h { return v } else { return nil } }
                // 服务器上的家庭视频、音乐视频另放一排，不混在电影里
                let movies = films.filter { !model.isClip($0) }, clips = films.filter { model.isClip($0) }
                let shows = hits.compactMap { h -> Series? in if case .series(let s) = h { return s } else { return nil } }
                let scopes = SearchScope.allCases.filter { $0 == .all || ($0 == .movies ? !movies.isEmpty : !shows.isEmpty) }
                // 这次的结果里没有当前那一类：回到「全部」
                let shown = scopes.contains(scope) ? scope : .all
                VStack(alignment: .leading, spacing: 18) {
                    if scopes.count > 1 { scopeBar(scopes, shown: shown, metrics) }
                    Group {
                        switch shown {
                        case .all:
                            VStack(alignment: .leading, spacing: metrics.shelfGap) {
                                if !hits.isEmpty { allResults(movies: movies, shows: shows, clips: clips, seriesFirst: Self.isSeries(hits[0]), metrics) }
                                // 哪儿都没有、影片库索引里对得上的（用户要求：缺的片也搜得到，详情页里请求添加）
                                if !more.isEmpty { requestSection(more, metrics) }
                            }
                        case .movies:
                            resultList(movies.map { .movie($0) }, metrics)
                        case .shows:
                            resultList(shows.map { .series($0) }, metrics)
                        }
                    }
                    .transition(.opacity)
                    .id(shown)
                    silentNote(metrics)
                }
                .animation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion), value: shown)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, metrics.pageTop)
        .padding(.bottom, metrics.pageBottom)
        // 回来了：那几排（或「没有结果」）淡进来，不是啪地冒出来
        .animation(DSMotion.adapt(DSMotion.fade, reduce: reduceMotion), value: search.busy)
    }

    /// 片库和服务器上都没有、能请求的
    private var requestable: [CatalogItem] {
        guard !search.catalog.isEmpty else { return [] }
        let movies = model.ownedMovieIDs, shows = model.ownedSeasons
        return Array(search.catalog.filter { !model.owns($0, movies: movies, shows: shows) && !search.has($0) }.prefix(24))
    }

    private func requestSection(_ list: [CatalogItem], _ metrics: DSMetrics) -> some View {
        DSSection(title: L("可请求添加"), metrics: metrics) {
            DSShelf(metrics: metrics) {
                ForEach(list, id: \.uid) { it in CatalogPosterLink(item: it, metrics: metrics, slot: "search-request") }
            }
        }
    }

    /// 一部都没有：还在等的转圈；没问到服务器（没网等）不说「没有结果」，说没能搜索、给一颗「重试」；都问过了才说没有，
    /// 再给一颗钮直接去做（F87、F88：不怪人，说怎么办）
    @ViewBuilder private func nothing(_ metrics: DSMetrics) -> some View {
        if search.busy || search.shown.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 240)
        } else if search.failed {
            ContentUnavailableView {
                Label(L("无法搜索"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(L("请检查网络连接后重试。"))
            } actions: {
                Button(L("重试")) { attempt += 1 }
                    .buttonStyle(.bordered)
            }
            .padding(.top, 60)
        } else {
            VStack(spacing: 0) {
                ContentUnavailableView {
                    Label(L("没有“\(search.shown)”的结果"), systemImage: "magnifyingglass")
                } description: {
                    Text(L("请检查拼写，或换个片名、年份再试。"))
                } actions: {
                    NavigationLink(value: Route.shelf(.all)) {
                        Text(L("浏览所有影片"))
                    }
                    .accessibilityIdentifier("search-browse-all")
                }
                .padding(.top, 60)
                silentNote(metrics)
            }
        }
    }

    /// 没连上的服务器：说是哪几台，一颗「重试」
    @ViewBuilder private func silentNote(_ metrics: DSMetrics) -> some View {
        if !search.silent.isEmpty {
            HStack(spacing: 12) {
                Label(L("无法连接“\(search.silent.formatted(.list(type: .and, width: .narrow).locale(L10n.locale)))”"), systemImage: "wifi.exclamationmark")
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button(L("重试")) { attempt += 1 }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, metrics.margin)
        }
    }

    /// 分类胶囊：选中的那颗填实（系统的强调色）、黑字，换的时候那颗胶囊滑过去（F57）；点得到 44 高（F74）。
    /// 设计轮 2（并行·library）：
    /// · 没选中的也是一颗胶囊（垫 12% 的白，和资料库的评分胶囊同一种底），一眼看得出是能点的钮，不再像一行散字；
    /// · 第一颗的左沿落在边距线上（F2：以前整排往外出了 6 点，胶囊在边距线外、字在线里 10 点，哪条都对不上）；间距 6 → 8；
    /// · 高 36 改成「至少 36」，字放大时胶囊跟着长高（F23，以前写死 36，大字号时字顶出胶囊）；
    /// · 「减弱动态效果」时选中的那块不滑、原地淡入淡出（F60）
    private func scopeBar(_ scopes: [SearchScope], shown: SearchScope, _ metrics: DSMetrics) -> some View {
        HStack(spacing: 8) {
            ForEach(scopes) { s in
                let on = s == shown
                Button {
                    guard !on else { return }
                    Haptics.selection()
                    withAnimation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion)) { scope = s }
                } label: {
                    // 选中的那颗是白底（App 的 tint 是白色，accentColor 跟着它）：字换黑，不然白字压白底整颗看不见（设计轮 1）
                    // 字和 App 里别的小胶囊一样是 Subheadline 半粗（设计复查）：Headline 是 48 点大按钮的字，三颗像在抢结果的风头
                    Text(L10n.t(s.rawValue))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(on ? Color.black : Color.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .frame(minHeight: 36)
                        .background { scopeChipFill(on) }
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                        // iPad 指针停在上面：胶囊形的高亮（不是整个矩形）
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                }
                .buttonStyle(PressableStyle(scale: 0.94))
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityIdentifier("search-scope-\(s.id)")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, metrics.margin)
    }

    /// 一颗分类胶囊的底：12% 的白；选中的再盖一块白（滑过去的那一块）
    @ViewBuilder private func scopeChipFill(_ on: Bool) -> some View {
        ZStack {
            Capsule().fill(Color.white.opacity(0.12))
            if on {
                if reduceMotion {
                    Capsule().fill(Color.accentColor)
                } else {
                    Capsule()
                        .fill(Color.accentColor)
                        .matchedGeometryEffect(id: "scope", in: scopeNS)
                }
            }
        }
    }

    /// 「全部」：和网页版一样，剧集一排 16:9 横卡、电影一排竖海报（卡型不同，一眼分得出）；最相关的那一类在上
    /// 「「q」的搜索结果」是下面这些结果的说明，贴着它们（设计轮 2（并行·library）：到第一组的距离 排间距 44 → 标题间距 + 12 = 24，
    /// 以前它和第一组隔得比两组之间还远，像飘在分类胶囊和结果中间：F3、F12）
    @ViewBuilder private func allResults(movies: [Video], shows: [Series], clips: [Video], seriesFirst: Bool, _ metrics: DSMetrics) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // 不写「N 个结果」（用户要求全局去掉影片计数）。还有没回话的：后面转着
            HStack(spacing: 8) {
                Text(L("「\(search.shown)」的搜索结果"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if search.busy { ProgressView().controlSize(.small) }
            }
                .padding(.horizontal, metrics.margin)
                .padding(.bottom, metrics.titleGap + 12)
            VStack(alignment: .leading, spacing: metrics.shelfGap) {
                if seriesFirst {
                    showsSection(shows, metrics)
                    moviesSection(movies, metrics)
                } else {
                    moviesSection(movies, metrics)
                    showsSection(shows, metrics)
                }
                if !clips.isEmpty {
                    DSSection(title: L("视频"), metrics: metrics) {
                        DSShelf(metrics: metrics) {
                            ForEach(clips) { ClipCard(video: $0, metrics: metrics, width: metrics.wideCardWidth) }
                        }
                    }
                }
            }
        }
    }

    private static func isSeries(_ h: HomeEntry) -> Bool {
        if case .series = h { return true }
        return false
    }

    /// 电影：竖海报一排（纯净画面 + 字标，卡下不写字：T20）
    @ViewBuilder private func moviesSection(_ list: [Video], _ metrics: DSMetrics) -> some View {
        if !list.isEmpty {
            DSSection(title: L("电影"), metrics: metrics) {
                DSShelf(metrics: metrics) {
                    ForEach(list) { v in
                        let art = model.posterArt(v, width: metrics.posterWidth)
                        ZoomLink(route: .movie(v), slot: "search-movie") {
                            DSPosterLockup(art: art.url, title: model.title(v), subtitle: model.year(v).map { String($0) },
                                           metrics: metrics, logo: art.logo, bare: art.bare)
                        }
                        .accessibilityIdentifier("search-movie")
                        .movieMenu(v)
                    }
                }
            }
        }
    }

    /// 剧集：16:9 横卡一排（画面 + 字标），和电影的竖海报分开（网页版 search-tv-rail）
    @ViewBuilder private func showsSection(_ list: [Series], _ metrics: DSMetrics) -> some View {
        if !list.isEmpty {
            DSSection(title: L("剧集"), metrics: metrics) {
                DSShelf(metrics: metrics) {
                    ForEach(list) { s in
                        let art = model.seriesWideArt(s)
                        ZoomLink(route: .series(s), slot: "search-series") {
                            DSWideLockup(art: art.url, title: s.displayTitle(model.seriesMetas[s.path]), subtitle: s.seasonText,
                                         metrics: metrics, logo: art.logo, bare: art.bare)
                        }
                        .accessibilityIdentifier("search-series")
                        .seriesMenu(s)
                        .task { await model.ensureCardMeta(s) }
                    }
                }
            }
        }
    }

    /// 「电影」「剧集」：一行一部的列表（参考图）
    private func resultList(_ entries: [HomeEntry], _ metrics: DSMetrics) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                SearchResultRow(entry: e, metrics: metrics, divider: i < entries.count - 1)
            }
        }
    }
}

/// 搜索页没输入、片库还在载入时的占位：和「最新加入」网格同样的列数、卡宽、行距，排两行；占位只念一句「正在载入」
struct SearchSkeletonGrid: View {
    let metrics: DSMetrics

    var body: some View {
        let n = metrics.gridColumns()
        let w = max(40, metrics.gridCardWidth())
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous)
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(w), spacing: metrics.gutter, alignment: .top), count: n),
                  alignment: .leading, spacing: metrics.gridRowGap) {
            ForEach(0..<(n * 2), id: \.self) { _ in
                shape.fill(DSFill.placeholder)
                    .frame(width: w, height: (w * 1.5).rounded())
                    .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
            }
        }
        .padding(.horizontal, metrics.margin)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("正在载入"))
    }
}

/// 搜索结果那一行的长按菜单：电影挂电影的，剧集挂剧集的
private struct SearchRowMenu: ViewModifier {
    let entry: HomeEntry

    @ViewBuilder
    func body(content: Content) -> some View {
        switch entry {
        case .movie(let v): content.movieMenu(v)
        case .series(let s): content.seriesMenu(s)
        }
    }
}

/// 列表里的一行：缩略图（电影竖海报 70 宽、剧集 16:9 横图）→ 片名（Headline）和一行灰字「电影 · 动作 · 2026 年」→ 右边「•••」菜单。
/// 整行点了进详情（从缩略图上放大出来），「•••」单独一颗、点按区 44（F74）；行间一道细线，从字的左边线开始（C51）
struct SearchResultRow: View {
    @Environment(AppModel.self) private var model
    let entry: HomeEntry
    let metrics: DSMetrics
    let divider: Bool

    var body: some View {
        let thumbW: CGFloat = isMovie ? 70 : 124
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                ZoomLink(route: route, slot: "search-list") {
                    HStack(spacing: 14) {
                        thumbnail(width: thumbW)
                        VStack(alignment: .leading, spacing: 3) {
                            // 长片名、大字号时折成两行，不在滚动的列表里截断（F24；设计轮 2（并行·library））
                            // Headline + 72% 白的灰字，和请求页、详情页的列表同一套（设计复查：以前 Title 3 + 系统灰）
                            Text(title)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundStyle(DSInk.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier(isMovie ? "search-row-movie" : "search-row-series")
                // 长按（iPad 上右键）整行也是同一份「播放 / 想看」菜单：和网格里的卡一样，不必瞄准右边那颗「•••」
                .modifier(SearchRowMenu(entry: entry))
                Menu {
                    switch entry {
                    case .movie(let v): MovieMenuItems(video: v)
                    case .series(let s): SeriesMenuItems(series: s)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L("更多"))
            }
            // 行高松一点（上下 10 → 12）：一行一部的列表读着不挤
            .padding(.vertical, 12)
            .padding(.leading, metrics.margin)
            // 「•••」的点按区 44 往边距里伸，符号本身的右沿落在边距线上，和行间细线的右端对齐
            // （设计轮 2（并行·library）：以前符号缩在边距线里 14 点：F2）
            .padding(.trailing, max(4, metrics.margin - 14))
            if divider {
                Divider()
                    .padding(.leading, metrics.margin + thumbW + 14)
                    .padding(.trailing, metrics.margin)
            }
        }
        .task {
            if case .series(let s) = entry { await model.ensureSeriesMeta(s) }
        }
    }

    private var isMovie: Bool {
        if case .movie = entry { return true }
        return false
    }

    private var route: Route {
        switch entry {
        case .movie(let v): return .movie(v)
        case .series(let s): return .series(s)
        }
    }

    private var title: String {
        switch entry {
        case .movie(let v): return model.title(v)
        case .series(let s): return s.displayTitle(model.seriesMetas[s.path])
        }
    }

    /// 「电影 · 动作 · 2026 年」「剧集 · 剧情 · 2024 年 · 第 1 季」
    private var subtitle: String {
        switch entry {
        case .movie(let v):
            return DetailText.line([L("电影", "kind"), model.meta(v)?.genres?.first, model.year(v).map { L("\($0) 年") }])
        case .series(let s):
            let m = model.seriesMetas[s.path]
            return DetailText.line([L("剧集", "kind"), m?.genres?.first, s.isYearly ? nil : (s.year ?? m?.year).map { L("\(String($0.prefix(4))) 年") }, s.seasonText])
        }
    }

    /// 缩略图：电影用印着片名的海报（小图上认得出），剧集用 16:9 的剧照；圆角 + 一圈很细的边
    private func thumbnail(width w: CGFloat) -> some View {
        let h: CGFloat = isMovie ? (w * 1.5).rounded() : (w * 9 / 16).rounded()
        let url: URL? = {
            switch entry {
            case .movie(let v):
                let m = model.meta(v)
                return TMDBImage.url(m?.poster ?? m?.posterClean, "w185") ?? model.posterArt(v, width: w).url
            case .series(let s):
                return model.seriesWideArt(s).url
            }
        }()
        return DSFill.placeholder
            .overlay { RemoteImage(url: url, maxPixel: w * 3, placeholder: .clear) }
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - 我的

extension Bundle {
    var appVersion: String {
        let v = infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return L("\(v)（\(b)）")
    }
}
