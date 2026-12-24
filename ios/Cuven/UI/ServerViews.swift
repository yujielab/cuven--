import SwiftUI

// MARK: - 自己的媒体服务器（搜索页「Cuven Smart Library」、主页那一排的标题、「我的」里那台的「浏览」点进来）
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
        case .played: return L("最近观看")
        case .runtime: return L("片长")
        }
    }
}

/// 两页共用的外框：大标题、边距、整页铺满（和文件夹页同一套）
private struct ServerFrame<Content: View>: View {
    let title: String
    /// 往下拉的时候做什么；不给就不能拉
    var refresh: (() async -> Void)?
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
            .modifier(ServerRefresh(action: refresh))
        }
        .background(Theme.bg)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
    }
}

private struct ServerRefresh: ViewModifier {
    let action: (() async -> Void)?

    func body(content: Content) -> some View {
        if let action { content.settledRefreshable(action) } else { content }
    }
}

/// 没取到：说为什么、怎么办（口令、证书的事去「我的」里改），再给一颗「重试」
private struct ServerProblem: View {
    let error: ExternalError
    let server: String
    let retry: () -> Void
    @State private var signingIn: ExternalServer?
    @State private var picking = false

    var body: some View {
        ContentUnavailableView {
            Label(L("无法载入"), systemImage: "wifi.exclamationmark")
        } description: {
            Text(ExternalStore.shared.message(error, server))
        } actions: {
            // 口令、地址的事重试也没用：直接去改
            if error.needsSignIn, let s = ExternalStore.shared.server(server) {
                // 文件夹没有登录：请人再选一次
                Button(s.kind == .folder ? L("重新选取文件夹") : L("登录信息")) { if s.kind == .folder { picking = true } else { signingIn = s } }
                    .buttonStyle(.bordered)
            } else {
                Button(L("重试"), action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
        .sheet(item: $signingIn, onDismiss: { if !ExternalStore.shared.needsHand(server) { retry() } }) { ServerSheet(mode: .signIn($0)) }
        .modifier(FolderPicking(isPresented: $picking, id: server) { d in
            d.close()
            ExternalStore.shared.add(d.server, secret: d.secret)
            Haptics.success()
        })
    }
}

private struct ServerEmpty: View {
    /// 筛得一部都不剩的：清掉筛选
    var clear: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label(L("没有影片"), systemImage: "play.rectangle.on.rectangle")
        } actions: {
            if let clear {
                Button(L("清除筛选"), action: clear)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("server-filter-clear")
            }
        }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
    }
}

/// 「随机」：正在问、问到的那一部、没问成。服务器的页面和一个库的整页共用
@MainActor
@Observable
private final class ServerDice {
    private(set) var rolling = false
    var rolled: Route?
    var unlucky: (title: String, message: String)?
    @ObservationIgnored private var job: Task<Void, Never>?

    /// 随便一部，问到了直接打开
    func roll(_ server: String, _ ask: @escaping () async throws -> HomeEntry?) {
        guard !rolling else { return }
        rolling = true
        Haptics.selection()
        job = Task {
            defer { rolling = false }
            do {
                let e = try await ask()
                // 人已经走开了：不再推一页上来
                guard !Task.isCancelled else { return }
                switch e {
                case .movie(let v)?: rolled = .movie(v)
                case .series(let s)?: rolled = .series(s)
                case nil: unlucky = (L("没有影片"), "")
                }
            } catch {
                let e = ExternalStore.plain(error)
                if !Task.isCancelled, e != .cancelled { unlucky = (L("无法载入"), ExternalStore.shared.message(e, server)) }
            }
        }
    }

    func stop() { job?.cancel() }
}

/// 右上角那一颗：大服务器要问好几秒，问着的时候转圈
private struct ServerDiceButton: View {
    let dice: ServerDice
    let roll: () -> Void

    var body: some View {
        Button(action: roll) {
            // 换成转圈时大小不变，旁边那颗不挪
            Image(systemName: "shuffle")
                .opacity(dice.rolling ? 0 : 1)
                .overlay { if dice.rolling { ProgressView().controlSize(.small) } }
        }
        .disabled(dice.rolling)
        .accessibilityLabel(L("随机"))
        .accessibilityValue(dice.rolling ? L("正在载入") : "")
        .accessibilityIdentifier("server-random")
    }
}

/// 问到了推进去，没问成说一声
private struct ServerDiceResult: ViewModifier {
    @Bindable var dice: ServerDice

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $dice.rolled) { r in RouteView(route: r).duoHidesTabBar().dsSoftTopEdge().blurPopPage() }
            .alert(dice.unlucky?.title ?? "", isPresented: Binding(get: { dice.unlucky != nil }, set: { if !$0 { dice.unlucky = nil } }), presenting: dice.unlucky) { _ in
                Button(L("好"), role: .cancel) {}
            } message: { u in
                Text(u.message)
            }
            .onDisappear { dice.stop() }
    }
}

/// 一台服务器
struct ServerView: View {
    let id: String
    @State private var libraries: [ExternalRoot]?
    /// 用户在 Emby 主页上排过的：照它的先后和名字（ServerMemory.arrange）
    @State private var home: [ExternalRoot]?
    @State private var isArranged = false
    /// 画着的是服务器刚说的；上次存着的要再问一遍
    @State private var isFresh = false
    @State private var failed: ExternalError?
    @State private var attempt = 0
    /// 收藏了的那一排：取到了、有东西才出现
    @State private var liked: ServerFeed?
    @State private var likedAt = Date.distantPast
    @State private var dice = ServerDice()
    /// 往下拉过几回：露出来的那几排跟着重问；上一回是什么时候
    @State private var round = 0
    @State private var pulled = Date.distantPast

    var body: some View {
        // 不写服务器的名字（用户要求 2026-12-23，真机截图：改成「Cuven Max Cloud」）
        let name = "Cuven Max Cloud"
        Group {
            if let l = libraries, l.count == 1 {
                ServerLibraryView(server: id, root: l[0], title: name).id(l[0].id)
            } else {
                ServerFrame(title: name, refresh: { await reload() }) { m in
                    if let l = libraries {
                        if l.isEmpty {
                            ServerEmpty()
                        } else {
                            // 间距由出现了的各排自己带着：中间没有东西的那几排不多空一截
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ServerContinueRow(server: id, metrics: m, gap: m.shelfGap)
                                if let liked, !liked.isEmpty { ServerShelf(server: id, root: .favorites, metrics: m, feed: liked).id(ObjectIdentifier(liked)) }
                                ForEach(ServerRow.rows(l, home: home, extras: ExternalStore.shared.server(id)?.loose != true)) { row in
                                    switch row {
                                    case .library(let root): ServerShelf(server: id, root: root, metrics: m, round: round)
                                    case .playlists: ServerShelf(server: id, root: .playlists, metrics: m, round: round)
                                    case .picks: ServerPicks(server: id, metrics: m, round: round)
                                    }
                                }
                            }
                            .padding(.bottom, -m.shelfGap)
                        }
                    } else if let failed {
                        ServerProblem(error: failed, server: id) { self.failed = nil; attempt += 1 }
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 240)
                    }
                }
                .toolbar {
                    if offersDice {
                        ToolbarItem(placement: .topBarTrailing) {
                            ServerDiceButton(dice: dice) { dice.roll(id) { try await ExternalStore.shared.surprise(id) } }
                        }
                    }
                }
                .modifier(ServerDiceResult(dice: dice))
            }
        }
        .onAppear { ServerNotice.check(id) }
        .listens(toServer: id)
        // 上面两种换来换去时可能停下重来一遍：问成了的不再问
        .task(id: attempt) {
            await load()
            if (libraries?.count ?? 0) > 1 { await like() }
        }
        // 用户在 Emby 主页上排过没有：另外问，不让别的等它
        .task(id: isFresh) {
            guard isFresh, !isArranged, let l = libraries, l.count > 1 else { return }
            let mine = await ServerMemory.shared.arrange(id, l)
            guard !Task.isCancelled else { return }
            isArranged = true
            if mine != home { home = mine }
        }
    }

    /// 仿 Emby 的服务不会随便挑；只放着录像、合集的没有可挑的
    private var offersDice: Bool {
        ExternalStore.shared.server(id)?.loose != true && libraries?.contains { $0.holds(movies: true) || $0.holds(movies: false) } == true
    }

    /// 上次列着的那几个库马上画出来，再去问一遍
    private func load() async {
        guard !isFresh else { return }
        let store = ExternalStore.shared
        if libraries == nil {
            let old = await store.shelved(id)
            (home, libraries) = (ServerMemory.shared.home(id), old)
        }
        do {
            let l = try await store.libraries(id)
            isFresh = true
            if l != libraries { libraries = l }
        } catch {
            let e = ExternalStore.plain(error)
            guard e != .cancelled else { return }
            // 连不上：画着上次的就不说。要人重新登录的说一声，不然点哪一部都放不了
            guard libraries == nil || e.needsSignIn else { return }
            libraries = nil
            failed = e
        }
    }

    /// 往下拉：有哪几个库、怎么排的、收藏、露出来的几排、看到哪儿了都重问。十秒里连着拉的不再问
    private func reload() async {
        guard Date().timeIntervalSince(pulled) > 10 else { return }
        pulled = Date()
        (isFresh, isArranged, likedAt, failed) = (false, false, .distantPast, nil)
        round += 1
        await load()
        if (libraries?.count ?? 0) > 1 { await like() }
    }

    /// 刚取过的不再取；从别的页退回来、隔了一会儿的重取一次（收藏可能改过）。没取到就照旧，不说
    private func like() async {
        guard Date().timeIntervalSince(likedAt) > 60 else { return }
        let feed = ServerFeed(.library(server: id, root: .favorites, sort: .added), size: 20)
        // 太慢的就算了：页面都看了一半了，顶上不再冒出一排
        _ = try? await ExternalStore.first(Task<Void, Error> { await feed.more() }, within: 8)
        guard !feed.loading, feed.failed == nil, !Task.isCancelled, feed.done || !feed.isEmpty else { return }
        likedAt = Date()
        if liked?.entries != feed.entries { liked = feed }
    }
}

/// 一处文件夹、WebDAV：里面的电影和剧合在一起，新的在前。手上的清单就是全部，不另外去问
struct ServerPlaceView: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var entries: [HomeEntry] = []

    private var store: ExternalStore { .shared }

    var body: some View {
        let s = store.server(id), status = store.status[id] ?? .idle
        // 文件夹写它自己的名字：它不进 Cuven Max Cloud
        ServerFrame(title: s?.kind == .folder ? s?.name ?? "" : "Cuven Max Cloud", refresh: { store.refresh(pulled: true) }) { m in
            if !entries.isEmpty {
                VStack(spacing: m.gridRowGap) {
                    ServerContinueRow(server: id, metrics: m)
                    EntryGrid(entries: entries, metrics: m, slot: "server-grid", movieID: "server-movie", seriesID: "server-series")
                }
            } else if case .failed(let e) = status {
                ServerProblem(error: e, server: id) { store.refresh(id) }
            } else if status == .idle, store.catalogs[id].map({ $0.movies.isEmpty && $0.shows.isEmpty }) == true {
                ServerEmpty()
            } else {
                // 还在读
                SearchSkeletonGrid(metrics: m)
            }
        }
        // 读到新的、认出了片名：跟着变
        .onChange(of: model.titleKey, initial: true) { _, _ in
            let now = store.listed(on: id)
            if now != entries { entries = now }
        }
    }
}

extension ExternalRoot {
    /// 给人看的名字
    var title: String { isFavorites ? L("收藏") : isPlaylists ? L("播放列表") : name }
}

/// 服务器页上的一排：这个媒体库最新加入的。滚到了才取；里面没有影片的整排不出现
private struct ServerShelf: View {
    let server: String
    let root: ExternalRoot
    let metrics: DSMetrics
    /// 往下拉过几回；手上的是哪一回取的
    let round: Int
    @State private var drawn: Int
    @State private var feed: ServerFeed

    /// feed：已经取好的
    init(server: String, root: ExternalRoot, metrics: DSMetrics, round: Int = 0, feed: ServerFeed? = nil) {
        self.server = server; self.root = root; self.metrics = metrics; self.round = round
        _drawn = State(initialValue: round)
        _feed = State(initialValue: feed ?? ServerFeed(.library(server: server, root: root, sort: .added), size: 20))
    }

    var body: some View {
        Group {
            if root.isPlaylists, feed.isEmpty {
                // 多半没有：取到了才出现，没取到也不说
                Color.clear.frame(height: 1)
            } else if feed.isEmpty && feed.done && feed.failed == nil {
                Color.clear.frame(height: 0)
            } else {
                DSSection(title: root.title, metrics: metrics, route: .serverLibrary(server, root)) {
                    if feed.isEmpty, feed.failed != nil {
                        ServerRetry { Task { await feed.retry() } }
                            .frame(height: size.height)
                    } else {
                        DSShelf(metrics: metrics) {
                            if feed.isEmpty {
                                ForEach(0..<8, id: \.self) { _ in ServerBlank(size: size) }
                            } else if root.isSets {
                                ForEach(feed.sets) { ServerSetCard(server: server, set: $0, width: size.width, slot: "server-shelf-\(root.id)") }
                            } else {
                                ForEach(feed.entries) { e in ServerCard(entry: e, metrics: metrics, slot: "server-shelf-\(root.id)").onAppear { ExternalStore.shared.showing(e) } }
                            }
                        }
                    }
                }
                .padding(.bottom, metrics.shelfGap)
            }
        }
        .task(id: round) {
            if drawn != round {
                await feed.renew()
                guard !Task.isCancelled else { return }
                drawn = round
            }
            if root.isPlaylists {
                // 头一页可能全是歌单：往后再看两页
                for _ in 0..<3 where feed.isEmpty && !feed.done && feed.failed == nil { await feed.more() }
            } else if feed.isWaiting {
                await feed.more()
            }
        }
    }

    private var size: CGSize {
        root.isClips ? CGSize(width: metrics.wideCardWidth, height: (metrics.wideCardWidth * 9 / 16).rounded())
            : CGSize(width: metrics.posterWidth, height: (metrics.posterWidth * 1.5).rounded())
    }
}

/// 横排里的一张：电影、剧是海报，自己拍的是 16:9 的画面
private struct ServerCard: View {
    @Environment(AppModel.self) private var model
    let entry: HomeEntry
    let metrics: DSMetrics
    let slot: String

    var body: some View {
        let w = metrics.posterWidth
        switch entry {
        case .movie(let v) where model.isClip(v):
            ClipCard(video: v, metrics: metrics, width: metrics.wideCardWidth)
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

/// 这台服务器上看到一半的、下一集：手上现成的，不另外去问。单独一个视图：进度一变只重算这一排
private struct ServerContinueRow: View {
    let server: String
    let metrics: DSMetrics
    /// 底下空多少（出现了才空）
    var gap: CGFloat = 0

    var body: some View {
        let entries = ExternalStore.shared.watching(server)
        if !entries.isEmpty {
            DSSection(title: L("继续观看"), metrics: metrics) {
                DSShelf(metrics: metrics) {
                    ForEach(entries) { ContinueCard(entry: $0, metrics: metrics) }
                }
            }
            .padding(.bottom, gap)
        }
    }
}

/// 服务器自己推荐的：「因为你看过《…》」。滚到了才问（多久问一次见 ServerMemory.picks）；没有的整块不出现
private struct ServerPicks: View {
    let server: String
    let metrics: DSMetrics
    let round: Int
    @State private var rows: [(name: String, entries: [HomeEntry])] = []
    /// 画着的是哪一次问到的
    @State private var got: [ServerMemory.Pick] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.name) { row in
                DSSection(title: L("因为你看过《\(row.name)》"), metrics: metrics) {
                    DSShelf(metrics: metrics) {
                        ForEach(row.entries) { e in ServerCard(entry: e, metrics: metrics, slot: "server-picks-\(row.name)").onAppear { ExternalStore.shared.showing(e) } }
                    }
                }
                .padding(.bottom, metrics.shelfGap)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 1, alignment: .leading)
        .task(id: round) {
            // 每回露出来都看一眼：看完一部退回来，换成照新的那部推的
            let now = await ServerMemory.shared.picks(server)
            guard !Task.isCancelled, now != got else { return }
            var out: [(name: String, entries: [HomeEntry])] = []
            for p in now {
                let l = await ExternalStore.shared.host(server, p.titles)
                if l.count >= 3 { out.append((p.name, l)) }
            }
            if !Task.isCancelled { (rows, got) = (out, now) }
        }
    }
}

private struct ServerBlank: View {
    let size: CGSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(size.width), style: .continuous)
        shape.fill(DSFill.placeholder)
            .frame(width: size.width, height: size.height)
            .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// 一个合集：海报，没有海报的写名字。点进去和一个库一样翻
private struct ServerSetCard: View {
    let server: String
    let set: ExternalSet
    let width: CGFloat
    let slot: String

    var body: some View {
        ZoomLink(route: .serverLibrary(server, set.root), slot: slot) {
            LibraryGridCard(art: set.poster.flatMap { TMDBImage.url($0, "w500") }, title: set.root.name, width: width)
        }
        .accessibilityIdentifier("server-set")
    }
}

/// 一个媒体库的整页：海报网格，翻到底接着取；右上角换怎么排、只看哪些
struct ServerLibraryView: View {
    let server: String
    let root: ExternalRoot
    /// 整台只有这一个库：和服务器的页面用同一个标题
    var title: String?
    /// 怎么排、只看哪些：上次选的记在这台设备上
    @State private var choice: ServerMemory.Choice
    @State private var feed: ServerFeed
    @State private var dice = ServerDice()
    /// 上一回往下拉是什么时候
    @State private var pulled = Date.distantPast

    init(server: String, root: ExternalRoot, title: String? = nil) {
        self.server = server; self.root = root; self.title = title
        let c = ServerMemory.shared.choice(server, root)
        _choice = State(initialValue: c)
        _feed = State(initialValue: ServerFeed(.library(server: server, root: root, sort: c.sort, filter: c.filter, reversed: c.reversed)))
    }

    var body: some View {
        ServerFrame(title: title ?? root.title, refresh: { await reload() }) { m in
            if feed.isEmpty, let e = feed.failed {
                ServerProblem(error: e, server: server) { Task { await feed.retry() } }
            } else if feed.isEmpty, feed.done {
                ServerEmpty(clear: choice.filter.isEmpty ? nil : { choice.filter = ExternalFilter() })
            } else {
                VStack(spacing: m.gridRowGap) {
                    // 整台只有这一个库：这就是服务器的页面
                    if title != nil { ServerContinueRow(server: server, metrics: m) }
                    if root.isClips || root.isSets {
                        ServerGrid(server: server, root: root, feed: feed, metrics: m)
                    } else {
                        EntryGrid(entries: feed.entries, metrics: m, slot: "server-grid", movieID: "server-movie", seriesID: "server-series", feed: feed)
                    }
                    // 往后取的那一页没问成：已经有的留着，底下一颗「重试」
                    if feed.failed != nil { ServerRetry { Task { await feed.retry() } } }
                }
            }
        }
        .toolbar {
            // 合集照服务器排好的先后，不换、不筛
            if !root.sorts(on: ExternalStore.shared.server(server)).isEmpty {
                // 随便一部，照着筛的条件
                if !loose, !root.isClips {
                    ToolbarItem(placement: .topBarTrailing) {
                        ServerDiceButton(dice: dice) { dice.roll(server) { [filter = choice.filter] in try await ExternalStore.shared.surprise(server, root, filter) } }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { menu }
            }
        }
        .modifier(ServerDiceResult(dice: dice))
        .onChange(of: choice) { _, now in
            ServerMemory.shared.keep(now, server, root)
            feed = ServerFeed(.library(server: server, root: root, sort: now.sort, filter: now.filter, reversed: now.reversed))
        }
        // 第一页（退回来时已经有的不再取）；后面几页由网格翻到底时取
        .task(id: choice) { if feed.isWaiting { await feed.more() } }
        .listens(toServer: server)
    }

    /// 往下拉：从头一页重问，看到哪儿了也问一声。十秒里连着拉的不再问
    private func reload() async {
        guard Date().timeIntervalSince(pulled) > 10 else { return }
        pulled = Date()
        ExternalStore.shared.pullStates(least: 10, only: server)
        await feed.renew()
    }

    // MARK: 排序、筛选

    private var menu: some View {
        Menu {
            Section {
                // 又点一下正用着的：反过来排
                ForEach(root.sorts(on: ExternalStore.shared.server(server)), id: \.self) { s in
                    Toggle(isOn: Binding(get: { choice.sort == s }, set: { _ in choice.pick(s) })) {
                        if choice.sort == s {
                            Label(s.title, systemImage: choice.isAscending ? "chevron.up" : "chevron.down")
                        } else {
                            Text(s.title)
                        }
                    }
                }
            }
            .onAppear(perform: ask)
            Section {
                Toggle(L("没看过"), isOn: $choice.filter.unplayed)
                // 仿 Emby 的服务（EmbyClient.loose）不理这几样：不列
                if !loose {
                    if !root.isFavorites, !plex { Toggle(L("收藏"), isOn: $choice.filter.favorite) }
                    if root.type == "tvshows", !plex {
                        Toggle(L("连载中"), isOn: $choice.filter.airing)
                    } else if !root.isClips, !root.isFavorites {
                        Toggle("4K", isOn: $choice.filter.uhd)
                    }
                }
            }
            if !root.isClips, !root.isFavorites, !root.isStudio {
                Section {
                    genres
                    if !loose { years }
                }
            }
            if !choice.filter.isEmpty {
                Button(L("清除筛选"), systemImage: "xmark") { choice.filter = ExternalFilter() }
            }
        } label: {
            Image(systemName: choice.filter.isEmpty ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        // 菜单里的内容不一定收得到「出现了」：点开的那一下也问
        .simultaneousGesture(TapGesture().onEnded(ask))
        .accessibilityLabel(L("排序和筛选"))
        .accessibilityValue(choice.filter.isEmpty ? choice.sort.title : L("已筛选"))
        .accessibilityIdentifier("server-sort")
    }

    private var loose: Bool { ExternalStore.shared.server(server)?.loose == true }
    /// Plex 没有收藏、连载中；4K 剧也能筛
    private var plex: Bool { ExternalStore.shared.server(server)?.kind == .plex }

    private func ask() {
        if !root.isClips, !root.isFavorites, !root.isStudio { ServerGenres.shared.load(server, root) }
    }

    @ViewBuilder private var genres: some View {
        if let groups = ServerGenres.shared.groups(server, root) {
            if !groups.isEmpty {
                Picker(L("类型", "genre"), selection: $choice.filter.genres) {
                    Text(L("全部")).tag([String]())
                    ForEach(groups, id: \.name) { Text(L10n.t($0.name)).tag($0.raw) }
                }
                .pickerStyle(.menu)
            }
        } else {
            Menu(L("类型", "genre")) {
                Text(L("正在载入")).onAppear(perform: ask)
            }
        }
    }

    private var years: some View {
        let now = Calendar(identifier: .gregorian).component(.year, from: Date())
        return Picker(L("年份"), selection: $choice.filter.years) {
            Text(L("全部")).tag([Int]())
            Section {
                ForEach(ServerYears.recent(now), id: \.self) { Text(String($0)).tag([$0]) }
            }
            Section {
                ForEach(ServerYears.decades(now), id: \.self) { Text(L("\(String($0)) 年代")).tag(Array($0...($0 + 9))) }
                Text(L("更早")).tag(ServerYears.earlier)
            }
        }
        .pickerStyle(.menu)
    }
}

/// 合集（竖海报）、家庭视频和音乐视频（16:9）的网格，翻到底接着取：做法和 EntryGrid 一样
private struct ServerGrid: View {
    @Environment(AppModel.self) private var model
    let server: String
    let root: ExternalRoot
    let feed: ServerFeed
    let metrics: DSMetrics

    var body: some View {
        // 16:9 的一行少放几张：折起两张，展开、iPad 每张 260 点上下
        let n = root.isClips ? max(2, Int((metrics.width / 280).rounded())) : metrics.gridColumns()
        let w = max(40, metrics.cardWidth(columns: n)), size = CGSize(width: w, height: (root.isClips ? w * 9 / 16 : w * 1.5).rounded())
        let count = root.isSets ? feed.sets.count : feed.entries.count
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(w), spacing: metrics.gutter, alignment: .top), count: n),
                  alignment: .leading, spacing: metrics.gridRowGap) {
            if root.isSets {
                ForEach(feed.sets) { ServerSetCard(server: server, set: $0, width: w, slot: "server-grid") }
            } else {
                ForEach(feed.entries) { e in
                    if case .movie(let v) = e { ClipCard(video: v, metrics: metrics, width: w) }
                }
            }
            if !feed.done, feed.failed == nil {
                // 占位：补满这一行，再垫一行；头一格出现就接着取，编号跟着第几页走（同 EntryGrid）
                let gap = (n - count % n) % n + (count == 0 ? n * 2 : n)
                ForEach((0..<gap).map { feed.turn * 100 + $0 }, id: \.self) { k in
                    ServerBlank(size: size)
                        .onAppear { if k % 100 == 0 { Task { await feed.more() } } }
                }
            }
        }
        .padding(.horizontal, metrics.margin)
    }
}

// MARK: - 家庭视频、音乐视频
//
// 不是电影：不进影片库，没有简介、演员、评分。点一下就放；长按里有下载。名字哪儿都不发

@MainActor
private enum ClipPlay {
    static func start(_ v: Video, _ model: AppModel) {
        PlayerCoordinator.shared.play(PlayRequest(path: v.path, name: v.name, title: model.title(v), artwork: model.backgroundArtString(v)), model: model)
    }
}

/// 一段：16:9 的画面，名字写在左下
struct ClipCard: View {
    @Environment(AppModel.self) private var model
    let video: Video
    let metrics: DSMetrics
    let width: CGFloat
    @State private var alert: PrecacheAlert?
    @State private var confirmDelete = false

    var body: some View {
        let art = model.wideLockupArt(video)
        Button { ClipPlay.start(video, model) } label: {
            DSWideLockup(art: art.url, title: model.title(video), progress: model.playback.entry(video.path)?.fraction, metrics: metrics, width: width, bare: true)
        }
        .buttonStyle(PressableStyle())
        .contextMenu {
            Button(model.playback.resumePosition(video.path) != nil ? L("继续播放") : L("播放"), systemImage: "play.fill") { ClipPlay.start(video, model) }
            ClipDownloadItems(video: video, title: model.title(video), runtime: model.meta(video)?.runtime, alert: $alert, confirmDelete: $confirmDelete)
        }
        .confirmationDialog(L("删除下载？"), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(L("删除下载"), role: .destructive) { Precache.shared.delete(path: video.path) }
            Button(L("取消"), role: .cancel) {}
        }
        .modifier(ClipAlert(alert: $alert))
        .accessibilityIdentifier("server-clip")
    }
}

/// 下载开不了时说一声
private struct ClipAlert: ViewModifier {
    @Binding var alert: PrecacheAlert?

    func body(content: Content) -> some View {
        content.alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }), presenting: alert) { _ in
            Button(L("好"), role: .cancel) {}
        } message: { a in
            Text(a.message)
        }
    }
}

/// 单独一个视图：下载有了变化只有它重算，卡不动
private struct ClipDownloadItems: View {
    let video: Video
    let title: String
    let runtime: Int?
    @Binding var alert: PrecacheAlert?
    @Binding var confirmDelete: Bool

    var body: some View {
        if let it = Precache.shared.item(path: video.path), it.isFull {
            switch it.phase {
            case .done:
                Button(L("删除下载"), systemImage: "trash", role: .destructive) { confirmDelete = true }
            case .downloading, .queued, .preparing:
                Button(L("暂停下载"), systemImage: "pause") { Precache.shared.pause(path: video.path) }
                Button(L("取消下载"), systemImage: "xmark", role: .destructive) { Precache.shared.delete(path: video.path) }
            case .paused, .failed, .noSpace:
                Button(L("继续下载"), systemImage: "arrow.down") { Precache.shared.resume(path: video.path) }
                Button(L("取消下载"), systemImage: "xmark", role: .destructive) { Precache.shared.delete(path: video.path) }
            }
        } else if Precache.shared.offersDownload(video.path) {
            Button(L("下载"), systemImage: "arrow.down") { alert = DetailDownloadStarter.start(video: video, title: title, runtime: runtime) }
        }
    }
}

/// 一部片的页面（RouteView）：电影是详情页；自己拍的、音乐视频只有画面、名字、时长和「播放」（「继续观看」里点「查看详情」、播放器里点「前往节目」会来）
struct FilmPage: View {
    @Environment(AppModel.self) private var model
    let video: Video

    var body: some View {
        if model.isClip(video) { ClipPage(video: video) } else { MovieDetailView(video: video) }
    }
}

private struct ClipPage: View {
    @Environment(AppModel.self) private var model
    let video: Video
    @State private var alert: PrecacheAlert?

    var body: some View {
        let title = model.title(video), minutes = model.meta(video)?.runtime ?? 0
        ServerFrame(title: title) { m in
            VStack(alignment: .leading, spacing: 20) {
                let w = min(m.width - m.margin * 2, 720)
                let shape = RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous)
                DSFill.placeholder
                    .overlay { RemoteImage(url: model.wideLockupArt(video).url, maxPixel: w * 3, placeholder: .clear) }
                    .frame(width: w, height: (w * 9 / 16).rounded())
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
                    .accessibilityHidden(true)
                if minutes > 0 {
                    Text(Format.runtime(minutes))
                        .font(.subheadline)
                        .foregroundStyle(DSInk.secondary)
                }
                Button { ClipPlay.start(video, model) } label: {
                    Label(model.playback.resumePosition(video.path) != nil ? L("继续播放") : L("播放"), systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DSPlayButtonStyle())
                .frame(maxWidth: 360)
                .accessibilityIdentifier("clip-play")
            }
            .padding(.horizontal, m.margin)
        }
        .toolbar {
            if Precache.shared.offersDownload(video.path) {
                ToolbarItem(placement: .topBarTrailing) {
                    DetailDownloadButton(video: video, title: title, runtime: minutes > 0 ? minutes : nil, alert: $alert)
                }
            }
        }
        .modifier(ClipAlert(alert: $alert))
        // 列表里来的没有时长：取全
        .task { await ExternalStore.shared.open(film: video.path) }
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
