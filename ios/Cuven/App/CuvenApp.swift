import SwiftUI
import AVFoundation
import CoreSpotlight

@main
struct CuvenApp: App {
    @State private var model = AppModel()
    @State private var account: AccountStore
    /// 撕膜仪式（WelcomePeel.swift，用户要求取代原来只出一次的葵花欢迎页）：每次登录成功都出；
    /// 已经登录着的人装上这一版后第一次打开也出一次。卡片盖着的时候后面的主页糊着
    @State private var peel: Bool
    /// 主页糊着（撕膜卡片后面那层系统模糊 PeelBackdrop；揭过一半开始由糊变清）
    @State private var peelBlur: Bool
    /// 每出一次换一个号：卡片整个重建（上一次的弹簧、折痕不带过来）
    @State private var peelRun = 0
    /// 隐私同意闸门（网页版 __privacyGate）：撕膜揭完 0.5 秒后，没同意过就盖上
    @State private var privacy = false
    /// 清除缓存动画的预览（UI 测试 / CI 截图用：-CuvenDemo YES -CuvenDissolvePreview YES 一打开就是那一屏，不清真的缓存）
    @State private var dissolvePreview = DemoData.enabled && UserDefaults.standard.bool(forKey: "CuvenDissolvePreview")

    init() {
        // 手机重启以后还没解过锁，系统先把 App 预热起来：这时照常启动，会当成没登录、换掉设备编号。先退出，真打开时重新来
        if Keychain.sealed { exit(0) }
        // 运行时加固（防分析 / 防拆包，见 Core/Hardening.swift）：开机就设反调试、认出被注入 / 挂钩
        Hardening.activate()
        // 播放走系统的「影视」音频会话：静音键不影响声音，画中画 / 锁屏后继续放
        PlaybackAudio.start()
        URLCache.shared = URLCache(memoryCapacity: 16 << 20, diskCapacity: 256 << 20)
        Perf.startWatchdog()
        // 设置里不再有「触感」开关（系统「声音与触感」里已经有：C95）。以前在 App 里关掉过的，
        // 清掉那一项，Haptics.enabled 回到默认的开（系统里关了触感，系统自己会让它不震）
        UserDefaults.standard.removeObject(forKey: "haptics")
        // 网络速度「自动调整」：开始看网络变化（换网络时重测；关着自动调整时只记下现在是什么网络）
        NetworkAuto.shared.start()
        // 账户在这里建：登录状态（钥匙串里 30 天内的会话）一出来就决定要不要撕膜，第一帧就盖上、主页第一帧就糊着
        let acc = AccountStore()
        _account = State(initialValue: acc)
        // 晃动反馈（报告问题）：开始听晃动，报告里写登录状态
        FeedbackCenter.shared.account = acc
        FeedbackCenter.shared.start()
        // 用户分析遥测：定 deviceId、冷启动算新会话（只采 App 本来看得到的信息；演示模式、没登录不报）
        Telemetry.shared.start()
        // 主线程卡顿记录（Release 包里也开；记进晃动报告）
        StallWatch.shared.start()
        // 后台「锁定所有人的 App」（数据迁移时）：开着时定时问一下，锁着就整屏盖住
        MaintenanceLock.shared.start()
        // 通知的代理要在启动完之前装上：App 是点通知点开的那一次，晚了（以前等主页出来、Precache.boot 里才装）系统就不说点的是哪一条
        PrecacheNotice.install()
        let first = WelcomePeelGate.showsAtLaunch(acc)
        _peel = State(initialValue: first)
        _peelBlur = State(initialValue: first)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // 撕膜卡片盖着：主页点不动、读屏不念（糊是盖在上面的那层 PeelBackdrop）
                .allowsHitTesting(!peel)
                .accessibilityHidden(peel)
                .overlay { if privacy { PrivacyGateView { privacy = false } } }
                .fullScreenCover(isPresented: $dissolvePreview) {
                    CacheDissolveSheet(bytes: 1_240_000_000) { try? await Task.sleep(for: .seconds(1)) }
                }
                // 撕膜卡片整屏盖在最上面（片库在底下照常加载）；揭完淡完就撤掉
                .overlay {
                    if peel {
                        ZStack {
                            PeelBackdrop(blurred: peelBlur, fadeIn: peelRun > 0)
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            WelcomePeelView(onReveal: clearHome, onDone: endPeel)
                                .id(peelRun)
                        }
                        .transition(.opacity)
                    }
                }
                .onAppear { if !peel && PrivacyGate.shouldShow(account) { privacy = true } }
                // 每次登录成功都撕一次膜（登录层淡出的同时主页糊上）；卡片还盖着就退出了登录（会话过期），收起来让登录层露出来
                .onChange(of: account.isLoggedIn) { _, now in
                    if now {
                        if !peel { startPeel() }
                    } else if peel {
                        peel = false
                        peelBlur = false
                    }
                }
                .environment(model)
                .environment(account)
                // 界面语言（L10n.swift）：系统自己排的日期、数字跟着 App 里选的语言走
                .modifier(L10nEnvironment())
                .preferredColorScheme(.dark)
                .tint(.white)
        }
        // 弱网预先缓存的后台下载：App 不在前台时系统下完一批会叫醒 App，接上会话、收下结果、再排下一批（Precache）
        .backgroundTask(.urlSession(Precache.sessionID)) {
            await Precache.shared.handleBackgroundWake()
        }
        .backgroundTask(.urlSession(Precache.homeSessionID)) {
            await Precache.shared.handleBackgroundWake()
        }
        // 请求添加：App 不在前台时系统偶尔叫醒一次，看看进度有没有变，变了发本机通知（RequestStore）；
        // 开着「新片上架通知」的顺便看一眼片库（NewTitles）
        .backgroundTask(.appRefresh(RequestStore.refreshTask)) {
            await RequestStore.shared.handleBackgroundRefresh()
        }
        // iPad（用户要求，按 Apple 的做法）：接了键盘时 ⌘1–5 切换主页 / 探索 / 请求 / 搜索 / 我的，⌘F 搜索；
        // 按住 ⌘ 出来的快捷键表、iPadOS 26 的菜单栏「前往」里都有这几项
        .commands {
            CommandMenu(L("前往")) {
                Button(L("主页")) { AppNav.shared.go(.home) }.keyboardShortcut("1", modifiers: .command)
                Button(L("探索")) { AppNav.shared.go(.library) }.keyboardShortcut("2", modifiers: .command)
                Button(L("请求")) { AppNav.shared.go(.requests) }.keyboardShortcut("3", modifiers: .command)
                Button(L("搜索")) { AppNav.shared.go(.search) }.keyboardShortcut("4", modifiers: .command)
                Button(L("我的")) { AppNav.shared.go(.account) }.keyboardShortcut("5", modifiers: .command)
                Divider()
                Button(L("查找影片")) { AppNav.shared.go(.search) }.keyboardShortcut("f", modifiers: .command)
            }
        }

    }

    /// 刚登录成功：盖上撕膜卡片，主页慢慢糊上（登录层同时淡出）
    private func startPeel() {
        peelRun += 1
        peelBlur = true
        peel = true
    }

    /// 揭过一半：主页由糊变清（HTML 里卡片走后导航由糊变清那样，0.7 秒；动画在 PeelBackdrop 里）
    private func clearHome() {
        peelBlur = false
    }

    /// 揭完淡完：撤掉这一层，记下这台设备看过了；没同意过隐私就接着盖上隐私闸门
    private func endPeel() {
        WelcomePeelGate.markSeen()
        if peelBlur { clearHome() }
        peel = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            if PrivacyGate.shouldShow(account) { privacy = true }
        }
    }
}

enum AppTab: Hashable { case home, library, requests, account, search }

/// 系统标签栏：主页 / 资料库 / 请求 / 我的，搜索单独一颗（搜索标签：横在底下时 iOS 26 把它拆出来）。
/// 「我的」是账户与设置（用户要求照 Netflix：头像是导航的最后一格；以前是主页标题那一行右边的头像点开的弹层）。
///
/// iPhone Duo：导航栏与工具栏一律用系统的（返回在侧边那一列最上面）。标签栏在展开竖拿时也是系统的（横在底下）；
/// 折起（外屏，横竖都算）和展开横拿时，收起系统标签栏，换成 DuoNav（照 Netflix 的一枚深色竖向胶囊：
/// 主页 / 资料库 / 请求 / 搜索 / 头像，见 DuoNav.swift）。
/// 认这几种形态：iOS 27.1 起系统说的竖栏在哪一边（VerticalBarProbe），或者窗口大小（DuoLayout.isColumn），
/// 或者左右安全区一边宽一边窄（DuoLayout.hasSideColumn）——三样有一样对上就算。
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(AccountStore.self) private var account
    @Environment(\.horizontalSizeClass) private var hsc
    @Environment(\.verticalSizeClass) private var vsc
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: AppTab = .home
    /// 窗口大小（连安全区一起）：认 iPhone Duo 的「侧边一列」形态
    @State private var window: CGSize = DuoLayout.initialWindowSize
    /// 左右安全区（侧边那一列在哪边、多宽）
    @State private var sideInsets: (leading: CGFloat, trailing: CGFloat) = (0, 0)
    /// iOS 27.1 起系统说的竖栏在哪一边（VerticalBarProbe 报的原样）
    @State private var probeEdge: HorizontalEdge?
    /// 认下来的那一边：收起系统标签栏以后系统要是改报 nil，窗口没变就还认原来那边（不来回跳）；窗口一变（展开竖拿）才放掉
    @State private var barEdge: HorizontalEdge?
    /// 认下 barEdge 时的窗口大小
    @State private var barWindow: CGSize = .zero
    /// 自己画的导航里再点一下当前那一格：这一格回到根页面（换一个 id，整页重建）
    @State private var roots: [AppTab: Int] = [:]
    /// UI 测试 / 截图（用户要求的新登录落地页）：-CuvenLoginLanding YES 演示数据、已登录时也盖上登录层，从落地页开始；
    /// 在里面登录成功（会话一变）就撤掉
    @State private var loginPreview = LoginLandingFlag.forced
    /// 这一次换标签是 App 自己换的（打开链接、退出登录、跳去搜索 / 请求）：不震。触感只回应人点的那一下（HIG 触感）
    @State private var quietTab = false

    private var showsLogin: Bool { (account.loginRequired && !account.isLoggedIn) || loginPreview }

    /// App 自己换标签：这一次不给换标签的触感（下一轮再放开）
    private func switchQuietly(_ t: AppTab) {
        guard tab != t else { return }
        quietTab = true
        tab = t
        Task { @MainActor in quietTab = false }
    }

    /// 从 App 外面进来（小组件、分享来的链接、点通知）：先把盖在上面的播放器、弹层收起来，再去要去的那一页。
    /// 以前只在底下推进：暂停着一部片回桌面、再点小组件里的另一部，回来看到的还是原来那一部，像没点上。
    /// 正在一起看的房间里不收（不把人从大家在看的那部里带出来），没登录时也不收（盖着的是登录页，登录以后才看得到那一页）
    private func openFromOutside(_ go: @escaping @MainActor () -> Void) {
        guard !showsLogin, !WatchParty.shared.inRoom else { go(); return }
        CoverCloser.clear(then: go)
    }

    /// 片子的链接（小组件、分享来的、预先缓存那条通知）。点的就是全屏放着的那一部：播放器留着，接着看——
    /// 继续观看的第一格多半就是它，暂停着回桌面再点进来，不能反倒把它关了
    private func openLink(_ url: URL) {
        // 分成几段的片子，放着的是其中一段：看是哪一部
        if let r = PlayerCoordinator.shared.onScreen, let t = DeepLink.parse(url), let id = t.pathID,
           PrecacheFiles.id(for: (t.series ? r.seriesPath : r.part?.film ?? r.path) ?? "") == id { return }
        openFromOutside {
            switchQuietly(.home)
            model.openLink(url)
        }
    }

    /// 朋友分享的影片收进来了（SharedFilm）
    private func openShared(_ r: Route) {
        openFromOutside {
            switchQuietly(.home)
            model.openRequest = r
        }
    }

    /// 点了通知：就绪的、新上架的打开那一部；没能添加的去「请求」；几部新片合成一条的去主页；预先缓存那条带的就是片子的链接
    private func openNotice(_ url: URL) {
        guard let d = DeepLink.destination(of: url) else { openLink(url); return }
        if case .title(let t) = d, isOnScreen(t) { return }
        // 正全屏放着的就是在接着看
        if d == .resume, PlayerCoordinator.shared.onScreen != nil { return }
        openFromOutside {
            switch d {
            case .title(let t):
                switchQuietly(.home)
                model.openRequest = page(of: t)
            case .requests:
                // 停在里面某一部的详情页上的话也回到清单，不然看着像没点上
                roots[.requests, default: 0] += 1
                switchQuietly(.requests)
            case .home:
                roots[.home, default: 0] += 1
                switchQuietly(.home)
            case .resume:
                switchQuietly(.home)
                // 登录页盖着、整屏锁着、正在一起看的不动
                if !showsLogin, !MaintenanceLock.shared.isUp, !WatchParty.shared.inRoom { model.resumeFirst() }
            case .search(let q):
                // 停在里面某一部的详情页上的话也回到搜索页；字由搜索页接走（自己的服务器也在那里一起找）
                roots[.search, default: 0] += 1
                switchQuietly(.search)
                model.searchRequest = q
            }
        }
    }

    /// 通知说的就是全屏放着的那一部（剧集是那部剧）：和小组件一样，播放器留着
    private func isOnScreen(_ t: CatalogTitle) -> Bool {
        guard let r = PlayerCoordinator.shared.onScreen else { return false }
        if let sp = r.seriesPath { return RequestPlayback.series(t, season: t.season, model: model)?.path == sp }
        return RequestPlayback.movie(t, model: model)?.path == r.path
    }

    /// 通知说的那一部：片库里有就是它的详情页；刚就绪、片库还没刷新到的先开它的申请页（那一页片库一到就变成「立即播放」）
    private func page(of t: CatalogTitle) -> Route {
        if let v = RequestPlayback.movie(t, model: model) { return .movie(v) }
        if let s = RequestPlayback.series(t, season: t.season, model: model) { return .series(s) }
        // 播放器开着时回到前台，片库不会重取：刚收起来，补一次（隔得不久的它自己不取）
        model.appBecameActive()
        return .catalog(t)
    }

    /// 退出登录、被踢下线。登录页只是盖在上面的一层，底下的页面不会消失：以前直播、短剧的声音接着响，登录页上没有能停的地方；
    /// 正放着的影片还盖在登录页上面，照样看得下去
    private func signedOut() {
        LivePlayback.shared.hush()
        ShortPlayback.shared.hush()
        // 先离开一起看、再停影片：离开时大家正停着等人的话，播放器会自己接着放
        WatchParty.shared.leave()
        PlayerCoordinator.shared.pauseForMaintenance()
        // 问他的那些提示框也收：底下的页面都要重建了
        CoverCloser.clear(questions: true) {}
        // 他停在里面的页面也一起收掉（和换语言一样整页重建），下一个登录的人不会接着看到
        for t in [AppTab.home, .library, .requests, .search, .account] { roots[t, default: 0] += 1 }
        switchQuietly(.home)
        // 主屏幕上的小组件不再列他看到哪儿了
        WidgetExport.shared.schedule(after: 0)
    }

    var body: some View {
        let column = barEdge != nil || DuoLayout.isColumn(window: window)
            || DuoLayout.hasSideColumn(leading: sideInsets.leading, trailing: sideInsets.trailing)
        TabView(selection: $tab) {
            // 图标和侧边那一列里的一样（用户要求 Apple 风格：圆顶房子 + 一道短横，NavGlyphImage）
            Tab(value: AppTab.home) {
                HomeView().duoHidesTabBar().tint(.white).id(roots[.home, default: 0])
            } label: {
                Label { Text(L("主页")) } icon: { Image(uiImage: NavGlyphImage.home) }
            }
            // 探索（以前叫资料库，用户要求改名）：随机、高分优先的预告片流
            // 图标和侧边那一列里的一样（设计复查：片段图标，NavGlyphImage）
            Tab(value: AppTab.library) {
                // 换一轮（种子变了）就整页重建：从第一部开始放新的顺序
                LibraryView().duoHidesTabBar().tint(.white).id("\(roots[.library, default: 0])-\(model.exploreSeed)")
            } label: {
                Label { Text(L("探索")) } icon: { Image(uiImage: NavGlyphImage.clips) }
            }
            // 请求中心（用户要求）：角标是进行中的请求个数
            // 图标和侧边那一列里的一样（用户要求更新：海报卡 + 右上角的「+」，NavGlyphImage）
            Tab(value: AppTab.requests) {
                RequestCenterView().duoHidesTabBar().tint(.white).id(roots[.requests, default: 0])
            } label: {
                Label { Text(L("请求")) } icon: { Image(uiImage: NavGlyphImage.request) }
            }
            .badge(RequestStore.shared.activeCount + RequestBasket.shared.items.count)
            // 我的（账户与设置）：用户要求照 Netflix，头像是导航的最后一格；侧边那一列里画的是头像，系统标签栏上是人像符号
            Tab(L("我的"), systemImage: "person.crop.circle", value: AppTab.account) {
                AccountView(inTab: true).duoHidesTabBar().tint(.white).id(roots[.account, default: 0])
            }
            Tab(value: AppTab.search, role: .search) {
                SearchView().duoHidesTabBar().tint(.white).id(roots[.search, default: 0])
            }
        }
        // iPad 侧边栏最上面一行头像 + 名字，点它去「我的」（用户参考图 IMG_4050：Apple TV 的侧边栏；PadSidebar.swift）。
        // 只有侧边栏露出来时才有；iPhone（含 iPhone Duo）没有侧边栏，这一句不起作用
        .tabViewSidebarHeader { PadSidebarHeader(tab: $tab, account: account) }
        // 自己画的导航：侧边一列的形态竖着那枚；别的 iPhone 形态底下横着那枚（NavShell）
        .modifier(NavShell(tab: $tab, column: column, edge: barEdge, quiet: quietTab) { t in
            roots[t, default: 0] += 1
            // 在「探索」上再点一下「探索」：换一轮（新的随机顺序）
            if t == .library { model.reshuffleExplore() }
        })
        // 量整个窗口、左右安全区，iOS 27.1 起再问系统竖栏在哪一边（SideColumnProbe）
        .modifier(SideColumnProbe(window: $window, sideInsets: $sideInsets, probeEdge: $probeEdge,
                                  barEdge: $barEdge, barWindow: $barWindow))
        // 标签栏不在滚动时缩小：HIG 只在标签栏带附件（迷你播放器之类）时这么做（C10）；标签名一字一词（C8）。
        // 换标签的触感只有 NavShell 里 .sensoryFeedback 那一下：以前这里还多一句 onChange 里的 Haptics.selection()，每换一次震两下
        .onChange(of: model.searchRequest) { _, q in if q != nil { switchQuietly(.search) } }
        .modifier(BasketOpensRequests(tab: $tab, quiet: $quietTab, openNotice: openNotice))
        // iPad：标签栏能展开成侧边栏（iPadOS 26 浮在顶上的那一条）；13 寸横拿这种特别宽的窗口一打开就是侧边栏
        .modifier(PadTabStyle(wide: window.width >= DSMetrics.xlWidth))
        // 分享来的链接（隔空投送的 cuven://movie/…）：切到主页、推进那一部的详情页（DeepLink）
        .onOpenURL { url in
            SharedFilm.shared.model = model
            // 一起看的邀请（cuven://watch/房间码?key=…）：打开等候室，不换标签
            if let code = WatchLink.code(from: url) {
                WatchParty.shared.openInvite(code: code, key: WatchLink.key(from: url), model: model)
                return
            }
            // 朋友分享的影片（cuven://share?key=…）：收进来，打开它的详情页
            if let key = WatchLink.share(from: url) {
                SharedFilm.shared.open(key, model: model)
                return
            }
            openLink(url)
        }
        .modifier(SharedFilmOpener(go: openShared))
        .onChange(of: model.movies.count) { _, _ in
            model.retryPendingLink()
            // 小组件：片库载入了，继续观看找得到片子、没有继续观看时有最新加入
            WidgetExport.shared.schedule()
        }
        .onChange(of: model.series.count) { _, _ in
            model.retryPendingLink()
            WidgetExport.shared.schedule()
        }
        // 换了界面语言（「我的 › 语言」）：用过 L() 的视图自己会重画；别的标签页整页重建一次（存在 @State 里的字、
        // 停在里面的页面不留旧语言的），现在这一页不动（人还停在设置里）。小组件那几行字也按新语言重写
        .onReceive(NotificationCenter.default.publisher(for: L10n.didChange)) { _ in
            for t in [AppTab.home, .library, .requests, .search, .account] where t != tab { roots[t, default: 0] += 1 }
            WidgetExport.shared.schedule(after: 0)
            // 片库给的内容（简介、演职员、分集名）也换成那种语言的那一份
            model.contentLanguageChanged()
        }
        .alert(L("没有找到这部影片"), isPresented: Binding(get: { model.linkMissing }, set: { model.linkMissing = $0 })) {
            Button(L("好"), role: .cancel) {}
        } message: {
            Text(L("可以在「请求」中请求添加。"))
        }
        // 没登录：登录层整屏盖在最上面（和网页版的鉴权层一样：冷启动第一帧就盖着，不闪主页；
        // 登录成功淡出 0.2 秒，退出登录时 0.28 秒淡入）。盖着的时候底下的标签页不给读屏念
        .accessibilityHidden(showsLogin)
        .overlay {
            if showsLogin {
                LoginView()
                    .transition(.opacity)
                    .onChange(of: account.session) { _, _ in
                        guard loginPreview else { return }
                        withAnimation(.timingCurve(0.55, 0.06, 0.68, 0.35, duration: 0.2)) { loginPreview = false }
                    }
            }
        }
        .background {
            // 诊断：窗口尺寸 / 安全区 / 尺寸类别一变就记一行（看 iPhone Duo 上系统给的空间）
            GeometryReader { g in
                let i = g.safeAreaInsets
                let _ = LayoutLog.note("\(Int(g.size.width))x\(Int(g.size.height)) inset \(Int(i.top))/\(Int(i.leading))/\(Int(i.bottom))/\(Int(i.trailing)) "
                                       + "h=\(hsc.map { "\($0)" } ?? "-") v=\(vsc.map { "\($0)" } ?? "-")")
                Color.clear
            }
        }
        // 登录以后才开始取片库（登录页盖着的时候不在后面下载整个片库）
        .onAppear {
            if !account.loginRequired || account.isLoggedIn { model.start() }
            // 小组件（继续观看 / 最新加入）：记下片库，先写一次
            WidgetExport.shared.attach(model)
            // 想看、观看进度、播放设置存到云端（security.cuven.us → R2）：接上片单和进度，登录着就先拉一遍
            CloudSync.shared.attach(model)
            // 用户自己加的服务器（WebDAV / Emby / Jellyfin）：里面的影片并进片库。不用登录的版本都记在同一个名下
            ExternalStore.shared.attach(model, user: account.session?.userId ?? (account.loginRequired ? nil : "local"))
            // 报告问题时写片库、继续观看的数量
            FeedbackCenter.shared.model = model
            // 编辑推荐预告片的后台下载：一启动就接上（上次没下完的接着下，App 不在时下完的这时交回来）
            TrailerCache.shared.start()
            // 弱网预先缓存（详情页「预先画面质量处理」「下载」）的后台下载：一样接上
            Precache.shared.boot()
            // 下载好的影片没有网时要的海报、简介、分集、字幕：缺的补上
            OfflineKit.shared.attach(model)
            // 重签的签名快到期时提前一天说：按现在这份签名重排那一条通知
            SignatureExpiry.remind()
            #if DEBUG
            // UI 测试 / 截图：-CuvenTabletop YES 弹出半折播放面板的演示页（PlayerTabletop.swift）
            TabletopPreview.presentIfRequested()
            // -CuvenPlayerLab YES：打开光影实验室并放测试画面（PlayerLab.swift）
            PlayerLab.presentIfRequested()
            // -CuvenPairLab YES：光学配对自检（编码对照、离屏画一团云再用 GPU 网络解出来；PairViews.swift）
            PairLab.presentIfRequested()
            // -CuvenRequestPreview YES：推进一部「可请求添加」的剧集详情页（RequestViews.swift）
            RequestPreview.presentIfRequested(model)
            // -CuvenAllFilmsPreview YES：推进「全部影片」（AllFilmsView.swift）
            AllFilmsPreview.presentIfRequested(model)
            #endif
        }
        .onChange(of: account.isLoggedIn) { _, now in
            if now {
                model.start()
                // 没登录时点开的一起看邀请链接：现在打开
                WatchParty.shared.loggedIn(model: model)
                SharedFilm.shared.model = model
                SharedFilm.shared.loggedIn()
                // 小组件换成这个人的「继续观看」
                WidgetExport.shared.schedule(after: 0)
            } else {
                signedOut()
            }
        }
        // 头像预先存在本机（用户要求）：一启动、一登录就在后台拉好存上，回到前台再看一眼有没有换（同一张 10 分钟内不重拉）
        .task(id: account.session?.key) {
            // 系统搜索里找得到片库的影片；退出登录、换了人，上一位的去掉
            SpotlightIndex.shared.attach(user: account.session?.userId ?? (account.loginRequired ? nil : "local")) { [weak model] in model?.spotlight }
            await account.refreshAvatar()
        }
        // 与好友一起看的收件箱：前台时连着，别人 @ 你就从顶上弹出邀请（WatchInvite.swift）
        .task(id: account.session?.key) {
            if account.session != nil { WatchInboxStore.shared.start(model: model) } else { WatchInboxStore.shared.stop() }
            // 上次是在一起看里被系统杀掉的：问一句要不要回去
            if let key = account.session?.key { WatchParty.shared.offerReturn(user: key, model: model) }
        }
        // 请求添加的进度：登录了就开始轮询（换账户、退出登录时换掉）。按账户编号认人（姓名可以重名、可以改）
        .task(id: account.session?.key) {
            // 有请求刚发行：刷新片库，详情页的「立即播放」马上找得到这部
            RequestStore.shared.onReleased = { [model] in
                await model.refreshLibrary()
                await model.refreshSeries()
            }
            RequestStore.shared.start(user: account.session?.key)
        }
        .onChange(of: scenePhase) { _, phase in
            // 探索：离开半小时以上回来换一轮
            model.exploreScene(active: phase == .active)
            if phase == .active {
                account.resume()
                Task { @MainActor in await account.refreshAvatar() }
                NetworkAuto.shared.appBecameActive()
                // 片库隔了一阵没取：在后台重取一遍（新片看得到，删掉、换了一份的不留在界面上）
                model.appBecameActive()
                // 在别处看到哪儿了：和用户自己的服务器对一下
                ExternalStore.shared.appActive()
                RequestStore.shared.appBecameActive()
                CloudSync.shared.appActive()
                // 看片流量报给账户服务（风控）：没报的先报，之后每 5 分钟一次
                UsageReporter.shared.appActive()
                // 用户分析遥测：回前台量一轮 RTT、没报的先报，之后每隔一阵一次
                Telemetry.shared.appActive()
                // 片子自带的图形字幕：上次没认完的接着认（PGSText）
                PGSText.appActive()
            } else if phase == .background {
                RequestStore.shared.scheduleBackgroundRefresh()
                // 没写上云端的片单、进度、设置马上写
                CloudSync.shared.appBackground()
                // 自己服务器上的变化：回来再听
                ExternalLive.shared.sleep()
                // 没报的看片流量马上报
                UsageReporter.shared.appBackground()
                // 没报的遥测马上报
                Telemetry.shared.appBackground()
                // 图形字幕正在认字：多要半分钟，认完手上这几段、存好进度
                PGSText.appBackground()
                // 小组件接着显示刚才看到哪
                WidgetExport.shared.flush()
                // 还没放进系统搜索的，趁这会儿放
                SpotlightIndex.shared.leaving()
            }
        }
    }
}

/// 诊断：只在变化时记一行
@MainActor
enum LayoutLog {
    private static var last = ""
    static func note(_ key: String) {
        guard key != last else { return }
        last = key
        Perf.log("layout " + key)
    }
}

/// 认 iPhone Duo「侧边一列」要的几样都在这里量（单独一个修饰器：RootView 那一长串修饰器再长，编译器就推不动类型了）：
/// 整个窗口的大小（连安全区，折起 / 展开、横竖一变就重新判断）、左右安全区、iOS 27.1 起系统说的竖栏在哪一边
/// 自己画的导航放在哪、怎么放（单独一个修饰器：RootView 那一串再长，编译器就推不动了）。
/// · 侧边一列的形态：竖着的 DuoNav 摆进那一列（DuoNavLayer）；
/// · 别的 iPhone 形态（展开竖拿、普通 iPhone）：用户要求「更新导航栏和 iPhone Duo 设计一致并拥有光线反射」——
///   系统标签栏收起（DuoHidesTabBar 看 duoBottomBar），底下正中换成横着的同一枚胶囊（DuoBottomNavLayer），页面底下给它留出高度；
/// · iPad 照旧是系统的标签栏 / 侧边栏
private struct NavShell: ViewModifier {
    @Binding var tab: AppTab
    let column: Bool
    let edge: HorizontalEdge?
    /// App 自己换的标签（RootView.switchQuietly）：不给触感
    let quiet: Bool
    let reselect: (AppTab) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let bottomBar = !column && UIDevice.current.userInterfaceIdiom == .phone
        // 某一页要整屏（小组件页：hidesNavChrome）时自己画的导航收起来，底下给横胶囊留的高度也还回去
        let chrome = !NavChrome.shared.hidden
        content
            .environment(\.duoColumn, column)
            .environment(\.duoBottomBar, bottomBar)
            .modifier(DuoBottomInset(on: bottomBar && chrome))
            // 换标签：一下选择触感（系统标签栏和自己画的导航都走这里；App 自己换的不震）
            .sensoryFeedback(.selection, trigger: tab) { _, _ in !quiet }
            // 报告问题时写在哪一个标签页、导航是哪一种形态
            .onChange(of: tab, initial: true) { _, t in FeedbackCenter.shared.tab = t }
            .onChange(of: column, initial: true) { _, c in
                FeedbackCenter.shared.layout = c ? "duo-column" : (bottomBar ? "bottom-bar" : "system-tab-bar")
            }
            .overlay {
                // 收起：侧边那一列的竖胶囊往它那一边的屏幕外滑出去、淡掉；底下的横胶囊往下滑出去、淡掉（用户要求：场景感知）
                if column && chrome {
                    DuoNavLayer(tab: $tab, edge: edge, reselect: reselect)
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.offset(x: edge == .leading ? -140 : 140).combined(with: .opacity))
                } else if bottomBar && chrome {
                    DuoBottomNavLayer(tab: $tab, reselect: reselect)
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.offset(y: 120).combined(with: .opacity))
                }
            }
            // 顶上的下载弹窗（用户要求 2026-12-22）：在标签页上面、登录层下面
            .overlay { DownloadPillLayer(column: column, chrome: chrome) }
    }
}

private struct SideColumnProbe: ViewModifier {
    @Binding var window: CGSize
    @Binding var sideInsets: (leading: CGFloat, trailing: CGFloat)
    @Binding var probeEdge: HorizontalEdge?
    @Binding var barEdge: HorizontalEdge?
    @Binding var barWindow: CGSize

    func body(content: Content) -> some View {
        content
            .background {
                Color.clear
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { w in
                        window = w
                        // 窗口变了、系统这时说没有竖栏（展开竖拿）：放掉认下来的那一边
                        if probeEdge == nil, w != barWindow { barEdge = nil }
                    }
            }
            // 左右安全区：侧边那一列一边宽一边窄
            .background {
                Color.clear
                    .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { i in
                        // 只认左右：上下（键盘起落、拖着收键盘）变了不写。这是个元组，写一次整个 RootView 连同标签页、导航胶囊都要重算（卡顿）
                        guard i.leading != sideInsets.leading || i.trailing != sideInsets.trailing else { return }
                        sideInsets = (i.leading, i.trailing)
                    }
            }
            // 系统说竖栏在哪一边。报 nil 时窗口没变就不清掉（收起系统标签栏以后可能报 nil），窗口变了才放掉
            .background {
                if #available(iOS 27.1, *) {
                    VerticalBarProbe { e in
                        probeEdge = e
                        if let e {
                            if e != barEdge { Perf.log("vertical bar on the \(e == .leading ? "leading" : "trailing") edge") }
                            barEdge = e
                            barWindow = window
                        } else if window != barWindow {
                            barEdge = nil
                        }
                    }
                }
            }
    }
}

/// 详情页上已经加进请求中心的那部再按一下：切到「请求」去确认；键盘 ⌘1–5 / ⌘F（AppNav）切标签；点了通知去它说的那一页。
/// 单独一个修饰器：RootView 那一长串修饰器再长，编译器就推不动类型了
private struct BasketOpensRequests: ViewModifier {
    @Binding var tab: AppTab
    /// App 自己换的标签不震（RootView.switchQuietly）
    @Binding var quiet: Bool
    let openNotice: @MainActor (URL) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: RequestBasket.shared.openCenter) { _, go in
                guard go else { return }
                if tab != .requests {
                    quiet = true
                    tab = .requests
                    Task { @MainActor in quiet = false }
                }
                RequestBasket.shared.openCenter = false
            }
            .onChange(of: AppNav.shared.serial) { _, _ in
                if let t = AppNav.shared.wanted { tab = t }
            }
            // 系统搜索里点了一部：编号就是它的链接（SpotlightIndex）
            .onContinueUserActivity(CSSearchableItemActionType) { a in
                if let s = a.userInfo?[CSSearchableItemActivityIdentifier] as? String, let u = URL(string: s) { AppNav.shared.notice = u }
            }
            // 系统搜索底下的「在 App 中搜索」：接着搜那几个字（Info.plist 的 CoreSpotlightContinuation）
            .onContinueUserActivity(CSQueryContinuationActionType) { a in
                if let q = a.userInfo?[CSSearchQueryString] as? String { AppNav.shared.notice = DeepLink.url(.search(q)) }
            }
            // 冷启动时点的是哪一条比界面先到：一出来就看一眼。下一轮再去：片库要等 RootView.onAppear 才读进来
            .onChange(of: AppNav.shared.notice, initial: true) { _, url in
                guard let url else { return }
                AppNav.shared.notice = nil
                Task { @MainActor in openNotice(url) }
            }
    }
}

/// 键盘快捷键（菜单命令）要切的标签：命令在 Scene 上，标签的状态在 RootView 里，经它传过去
@MainActor
@Observable
final class AppNav {
    static let shared = AppNav()
    private(set) var wanted: AppTab?
    /// 每按一次加一（连按同一个也算变了）
    private(set) var serial = 0
    /// 点了一条通知，要去的地方（PrecacheNoticePresenter 写、BasketOpensRequests 接走）
    var notice: URL?

    func go(_ t: AppTab) {
        wanted = t
        serial += 1
    }
}

/// 把盖在主窗口上面的（播放器、片段合集、各种 sheet）都收起来，收完了再接着做。画中画照旧接着放
@MainActor
enum CoverCloser {
    /// 连着点了两下：只认后一下
    private static var serial = 0

    /// questions：底下那一页自己弹的提示框（「退出登录？」「删除下载？」）收不收。从外面进来时不收：它不挡着要去的那一页，
    /// 留着让人答；替人收掉的话弹它的那一页不一定知道，下次点同一颗钮就再也弹不出来
    static func clear(questions: Bool = false, then go: @escaping @MainActor () -> Void) {
        serial += 1
        let mine = serial
        guard topCover(questions) != nil else { go(); return }
        Task { @MainActor in
            // 从最上面一层一层收：一下子从底下全收掉，夹在中间的播放器不一定知道自己被收了，进度就没存。
            // 正在升起 / 收起的先等它做完（这时叫它收，系统直接不理）；最多等 5 秒，收不掉也照样去
            for _ in 0..<100 {
                guard mine == serial else { return }
                guard let top = topCover(questions) else { break }
                if !top.isBeingPresented, !top.isBeingDismissed, top.transitionCoordinator == nil {
                    // 画中画开着：播放器那一层系统自己会收，这里不碰，小窗口里的接着放
                    if top is CuvenPlayerViewController, PlayerCoordinator.shared.isOpen, PlayerCoordinator.shared.onScreen == nil { break }
                    close(top)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if mine == serial { go() }
        }
    }

    private static func close(_ top: UIViewController) {
        let pc = top.presentationController
        top.presentingViewController?.dismiss(animated: false) {
            // 人往下拉收起时系统会告诉弹它的那一边，代码收的不说：补一句，那边记着的「开着」才回到关着，下次点还弹得出来
            if let pc { pc.delegate?.presentationControllerDidDismiss?(pc) }
        }
    }

    private static func topCover(_ questions: Bool) -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        // 只看 App 自己那扇窗口：一起看那一层、播放器的加载画面、维护时的等待屏各在自己的窗口里
        var top = scene?.windows.first { $0.windowLevel == .normal }?.rootViewController?.presentedViewController
        if !questions, top is UIAlertController { return nil }
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// iPad 上的标签栏：iPadOS 26 浮在顶上、能展开成侧边栏的那种（sidebarAdaptable）；特别宽的窗口默认就是侧边栏。
/// 只认 iPad：iPhone（含展开的 Duo）照旧是底下的标签栏 / Duo 自己画的侧边导航。
/// 选中的颜色：App 全局是白色，侧边栏却拿它整条填底、字是白的，选中那一行成了一条看不见字的白条（iPad 截图）；
/// 顶上那一条标签栏用系统的蓝，页面里面每一页自己再设回白色。侧边栏每一行的样子另外照 Apple TV 改（白胶囊黑字，PadSidebar.swift），
/// 不走这个颜色；那边没包上时（SwiftUI 换了做法）退回这个蓝，选中那一行照样看得见字
private struct PadTabStyle: ViewModifier {
    let wide: Bool

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content
                .tabViewStyle(.sidebarAdaptable)
                .defaultAdaptableTabBarPlacement(wide ? .sidebar : .tabBar)
                .tint(Color(uiColor: .systemBlue))
        } else {
            content
        }
    }
}
