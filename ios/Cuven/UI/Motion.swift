import SwiftUI
import UIKit

// MARK: - 动效：向 Apple TV 靠拢
//
// · 缩放转场：点海报 / 卡片 / 大图，详情页从那张卡上放大出来；返回时缩回原处（也能下滑 / 捏合手势退出）。
// · 按压回弹：卡片按下去略缩、松手弹回。
// · 指针悬停：iPad 接了触控板 / 鼠标，指针停在卡上略放大（PointerLift；全宽的大图、一整行的不放大）。
// · 下拉拉伸：顶在最上面的大图，下拉时往上撑大。
// · 侧滑返回：普通推进去的页退回时，这一页跟着系统的转场渐进糊开（拖着跟手，BlurPop.swift）。

/// 推进到详情页的目标。同一部片可能同时出现在好几排（今日推荐、最新加入、某一年……），
/// 按「哪一排」区分来源，缩放才会从点的那一张卡上出来
struct ZoomTarget: Hashable {
    let route: Route
    let slot: String
}

private struct ZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var zoomNamespace: Namespace.ID? {
        get { self[ZoomNamespaceKey.self] }
        set { self[ZoomNamespaceKey.self] = newValue }
    }
}

/// 每个标签页的导航栈：带缩放转场的命名空间，登记两种推进目标
struct ZoomStack<Content: View>: View {
    @Namespace private var ns
    /// 要从外面推页（分享来的链接打开详情页：HomeView）时给一个路径
    var path: Binding<NavigationPath>? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group {
            if let path {
                NavigationStack(path: path) { root }
            } else {
                NavigationStack { root }
            }
        }
        .environment(\.zoomNamespace, ns)
    }

    private var root: some View {
        content()
            // iPhone Duo「侧边一列」的形态：推进去的每一页也要收起系统标签栏（不然推进去它又回来了，见 DuoNav.swift）
            .duoHidesTabBar()
            // 每一页顶上导航栏底下的滚动边缘都是柔和的（渐进式模糊，用户要求不许有硬边界线）
            .dsSoftTopEdge()
            // 普通推进去的页：退回时这一页跟着系统的转场渐进糊开（侧滑返回的渐进模糊，BlurPop.swift）；缩放推进的那种照旧缩回卡上。
            // .id：从外面进来时主页整条路径换成另一部（HomeView），同一层上的页要整个重建——不然上一部的头图、演员、预告片会留在新的这一部上
            .navigationDestination(for: Route.self) { RouteView(route: $0).id($0).duoHidesTabBar().dsSoftTopEdge().blurPopPage() }
            .navigationDestination(for: ZoomTarget.self) { t in
                RouteView(route: t.route).navigationTransition(.zoom(sourceID: t, in: ns)).duoHidesTabBar().dsSoftTopEdge()
            }
    }
}

/// 卡片链接：缩放转场推进详情 + 按压回弹
struct ZoomLink<Label: View>: View {
    @Environment(\.zoomNamespace) private var ns
    let route: Route
    let slot: String
    var press = true
    @ViewBuilder var label: () -> Label

    var body: some View {
        let target = ZoomTarget(route: route, slot: slot)
        if let ns {
            NavigationLink(value: target) { label() }
                .buttonStyle(PressableStyle(scale: press ? 0.96 : 1))
                .modifier(PointerLift(on: press))
                .matchedTransitionSource(id: target, in: ns)
        } else {
            NavigationLink(value: route) { label() }
                .buttonStyle(PressableStyle(scale: press ? 0.96 : 1))
                .modifier(PointerLift(on: press))
        }
    }
}

/// iPad 接了触控板 / 鼠标：指针停在卡上，整张卡（连同底下的字）放大一点点、移开缩回，和按压回弹一个手感；没有指针时什么都不做。
/// 不用系统的 .hoverEffect(.lift)：它不知道卡的形状，圆形头像、底下带字的圆角海报都按整个矩形浮起来，影子和高光是直角的。
/// 不按压的（press: false，全宽的大图）也不放大：整块大图跟着指针动太晃。
/// 只放大卡那么大的：量一下自己多大，宽过 480（卡最宽约 460：featureCardWidth）或扁得像一行（宽超过高的 2.2 倍）的不放大——
/// 搜索结果、请求中心那几行、演员页「最新」那一条按压照样回弹，但指针一停整行放大 3%，宽的一行两边各多出近十点，
/// 挤到外面那块底的边上，旁边不跟着放大的按钮、分隔线也对不齐了
private struct PointerLift: ViewModifier {
    let on: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var size: CGSize = .zero

    private var lifts: Bool {
        on && size.width > 0 && size.width <= 480 && size.width <= size.height * 2.2
    }

    func body(content: Content) -> some View {
        // iPhone 不接触控板 / 鼠标，永远停不上指针：什么都不挂。以前每张卡都挂一个量尺寸的观察，
        // 懒加载的一排每滑出一张新卡就多写一次状态、多重算一遍（滑动时的卡顿）；iPad 照旧
        if UIDevice.current.userInterfaceIdiom == .phone {
            content
        } else {
            content
                // 量的是排版的大小，scaleEffect 不改它，放大了也不会来回跳
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                // 「减弱动态效果」打开时不缩放（DSMotion.adapt 的规矩）
                .scaleEffect(lifts && hovering && !reduceMotion ? 1.03 : 1)
                .onHover { h in
                    guard on else { return }
                    withAnimation(DSMotion.press) { hovering = h }
                }
        }
    }
}

/// 全 App 的动效令牌（docs/ios-design.md「动效规范」）：按压、切换、出现 / 消散、大块进出、淡入淡出各一种，
/// 新写的动效都从这里取，同一类东西动起来是同一个手感；「减弱动态效果」打开时换成短淡入（F59）
enum DSMotion {
    // 下面四种在「减弱动态效果」打开时自己换成短淡入（读系统设置），调用处不用再包 adapt：
    // 以前有几页直接拿它们做位移、缩放，打开了这个设置照样弹
    /// 按下去略缩略暗、松手带弹性回来（卡片、按钮、标题链接）
    static var press: Animation { reduced(.spring(response: 0.28, dampingFraction: 0.68)) }
    /// 小切换：开关、符号替换、选中的那块滑过去
    static var snap: Animation { reduced(.snappy(duration: 0.26)) }
    /// 出现 / 消散：从略小、略糊里弹出来
    static var appear: Animation { reduced(.spring(response: 0.5, dampingFraction: 0.86)) }
    /// 大块进出：钉住的条、弹层里的整页、名字和主按钮
    static var hero: Animation { reduced(.spring(response: 0.6, dampingFraction: 0.82)) }

    private static func reduced(_ a: Animation) -> Animation {
        UIAccessibility.isReduceMotionEnabled ? .easeInOut(duration: 0.2) : a
    }
    /// 颜色和画面的淡入淡出（取色、预告片出画面）
    static let fade = Animation.easeInOut(duration: 0.4)

    /// 「减弱动态效果」打开时：一律换成短淡入，不弹、不缩放
    static func adapt(_ a: Animation, reduce: Bool) -> Animation { reduce ? .easeInOut(duration: 0.2) : a }

    /// 不在视图里（拿不到环境值）时用：按系统现在的「减弱动态效果」换（同 adapt）
    @MainActor
    static func adapted(_ a: Animation) -> Animation { adapt(a, reduce: UIAccessibility.isReduceMotionEnabled) }
}

/// 按下去略缩、略暗，松手带一点弹性回来（Apple TV 卡片的手感）；全 App 的按压反馈都是它（DSMotion.press）
struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.96
    /// 「减弱动态效果」打开时只压暗、不缩放（HIG：减弱缩放这类动效）
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .animation(DSMotion.press, value: configuration.isPressed)
    }
}

extension View {
    /// 顶在滚动视图最上面的大图：下拉时以底边为准往上撑大，填满拉出来的空隙
    func stretchy() -> some View {
        visualEffect { content, proxy in
            let minY = proxy.frame(in: .scrollView(axis: .vertical)).minY
            let h = max(1, proxy.size.height)
            let pull = max(0, minY)
            return content.scaleEffect(1 + pull / h, anchor: .bottom)
        }
    }
}

// MARK: - 长按菜单（Apple TV：长按海报弹出「播放 / 想看」，预览是那张卡本身）
//
// 不放「分享」：每张海报都挂一个分享项，无障碍快照（XCUITest 也靠它）在首页要走一两百个，主线程被拖住几十秒；分享在详情页的工具栏里

struct MovieMenu: ViewModifier {
    let video: Video

    func body(content: Content) -> some View {
        content.contextMenu { MovieMenuItems(video: video) }
    }
}

struct SeriesMenu: ViewModifier {
    let series: Series

    func body(content: Content) -> some View {
        content.contextMenu { SeriesMenuItems(series: series) }
    }
}

/// 一部电影的菜单项（长按菜单和列表里的「•••」共用）：播放 / 继续播放、（查看详情）、加入想看
struct MovieMenuItems: View {
    @Environment(AppModel.self) private var model
    let video: Video
    /// 「查看详情」：只给点了不进详情的卡（DetailMenuButton）
    var detail: Route? = nil

    var body: some View {
        Button(model.playback.resumePosition(video.path) != nil ? L("继续播放") : L("播放"), systemImage: "play.fill", action: play)
        RemoteMenuItem(path: video.path, title: model.title(video), play: play)
        if let detail { DetailMenuButton(route: detail) }
        // 自己拍的、音乐视频（ExternalMovie.clip）不是片单里的东西
        if !model.isClip(video) { WatchlistMenuButton(key: video.path, kind: .movie) }
        ServerMenuItems(path: video.path)
        LibraryMarkItems(film: video.path)
        ContinueMenuButton(path: video.path)
        DropDownloadButton(entry: .movie(video))
    }

    private func play() {
        PlayerCoordinator.shared.play(PlayRequest(path: video.path, name: video.name, title: model.title(video),
                                                  subtitle: model.year(video).map { String($0) },
                                                  artwork: model.backgroundArtString(video)), model: model)
    }
}

/// 用户自己的 Emby、Jellyfin 上的：收藏、标为已看，记在那台服务器上
struct ServerMenuItems: View {
    let path: String

    var body: some View {
        let store = ExternalStore.shared
        if store.canMark(path) {
            let liked = store.isFavorite(path) == true, seen = store.state(path)?.played == true
            Section {
                if store.server(ExternalPath.server(of: path))?.kind.hasFavorites == true {
                    Button(liked ? L("取消收藏") : L("收藏"), systemImage: liked ? "heart.slash" : "heart") {
                        store.favorite(path, !liked)
                        Haptics.light()
                    }
                }
                Button(seen ? L("标为未看") : L("标为已看"), systemImage: seen ? "circle" : "checkmark.circle") {
                    store.mark(path, watched: !seen)
                    Haptics.light()
                }
            }
        }
    }
}

/// 片库里的：标为已看、标为未看（LibraryMark）。自己服务器上的同一部也标成已看
struct LibraryMarkItems: View {
    @Environment(AppModel.self) private var model
    var film: String? = nil
    var series: Series? = nil

    var body: some View {
        if let film {
            let can = model.marks(film: film)
            if can.watched || can.unwatched {
                Section {
                    if can.watched { Button(L("标为已看"), systemImage: "checkmark.circle") { mark(film, true) } }
                    if can.unwatched { Button(L("标为未看"), systemImage: "circle") { mark(film, false) } }
                }
            }
        } else if let series, model.inLibrary(series.path) {
            // 一部剧一张卡，标的是卡上这一季：说清楚
            Section {
                Button(L("将这一季标为已看"), systemImage: "checkmark.circle") { mark(series, true) }
                if model.hasMarks(season: series.path) {
                    Button(L("将这一季标为未看"), systemImage: "circle") { mark(series, false) }
                }
            }
        }
    }

    private func mark(_ film: String, _ on: Bool) {
        // 在「继续观看」里的：那张卡收走
        withAnimation(DSMotion.adapted(.snappy)) { model.mark(film: film, watched: on) }
        Haptics.light()
    }

    private func mark(_ series: Series, _ on: Bool) {
        Task { @MainActor in
            if await model.mark(season: series, watched: on) { Haptics.light() } else { Haptics.error() }
        }
    }
}

extension EnvironmentValues {
    /// 这张卡在「继续观看」里：菜单多一项「从继续观看移除」
    @Entry var listsContinue = false
    /// 这张卡在「已下载」那一页里：菜单多一项「删除下载」，点了写到这里，由那一页先问一句
    @Entry var droppingDownload: Binding<HomeEntry?>? = nil
}

/// 菜单里的「删除下载」：只在「已下载」那一页
struct DropDownloadButton: View {
    @Environment(\.droppingDownload) private var dropping
    let entry: HomeEntry

    var body: some View {
        if let dropping {
            Button(L("删除下载"), systemImage: "trash", role: .destructive) { dropping.wrappedValue = entry }
        }
    }
}

/// 菜单里的「从继续观看移除」：看到哪儿留着，详情页还能接着放
struct ContinueMenuButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.listsContinue) private var listed
    /// 卡片的路径：电影文件、一季
    let path: String

    var body: some View {
        if listed, let e = model.continueWatching.first(where: { e in e.path == path || e.seriesPath.map { model.season(path: $0)?.path == path } == true }) {
            Button(L("从继续观看移除"), systemImage: "eye.slash") {
                withAnimation(DSMotion.adapted(.snappy)) { model.removeFromContinue(e) }
                Haptics.light()
            }
        }
    }
}

/// 一部剧的菜单项：（查看详情）、加入想看
struct SeriesMenuItems: View {
    let series: Series
    /// 「查看详情」：只给点了不进详情的卡（DetailMenuButton）
    var detail: Route? = nil
    /// 「在其他设备上播放」：外面已经有正看着的那一集了，就不再出一项
    var remote = true

    var body: some View {
        if remote { RemoteSeasonMenuItem(series: series) }
        if let detail { DetailMenuButton(route: detail) }
        WatchlistMenuButton(key: series.path, kind: .series)
        ServerMenuItems(path: series.path)
        LibraryMarkItems(series: series)
        ContinueMenuButton(path: series.path)
        DropDownloadButton(entry: .series(series))
    }
}

/// 菜单里的「查看详情」（用户要求 2026-12-21）：主页「继续观看」那张卡点了是接着放，进详情页走这一项。
/// 推进的是主页那一栈（AppModel.openRequest 只有 HomeView 接），别的页的菜单不要给 detail
struct DetailMenuButton: View {
    @Environment(AppModel.self) private var model
    let route: Route

    var body: some View {
        Button(L("查看详情"), systemImage: "info.circle") { model.openRequest = route }
    }
}

/// 菜单里的「加入想看 / 从想看移除」
struct WatchlistMenuButton: View {
    @Environment(AppModel.self) private var model
    let key: String
    let kind: WatchItem.Kind

    var body: some View {
        let on = model.watchlist.contains(key)
        Button(on ? L("从想看移除") : L("加入想看"), systemImage: on ? "minus.circle" : "plus.circle") {
            withAnimation(DSMotion.adapted(.snappy)) { model.watchlist.toggle(key, kind: kind) }
            Haptics.light()
        }
    }
}

extension View {
    func movieMenu(_ v: Video) -> some View { modifier(MovieMenu(video: v)) }
    func seriesMenu(_ s: Series) -> some View { modifier(SeriesMenu(series: s)) }
}

// MARK: - 下拉刷新

/// 系统的下拉刷新（.refreshable），只多管一件事：转圈至少转 0.8 秒，并且等手松开了才收。
/// 刷新瞬间就做完的时候（演示数据什么也不用做、没网立刻失败），系统会在手还按着、转圈刚出来时就收它，
/// UIRefreshControl 就卡在「刷新中」：转圈一直在、整页被往下顶着一截，再怎么拉也不动
/// （CI 的折叠屏截图里一卡半个小时；XCUITest 也一直等不到 App 空闲，每一步都要等两分钟）
private struct SettledRefresh: ViewModifier {
    let action: () async -> Void
    /// 手还在屏上拖着（滚动阶段 .interacting）
    @State private var dragging = false

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in dragging = phase == .interacting || phase == .tracking }
            .refreshable {
                let start = ContinuousClock.now
                await action()
                try? await Task.sleep(until: start + .milliseconds(800), clock: .continuous)
                // 手还按着就再等等（最多 5 秒），松了手再收
                var waited = 0
                while dragging && waited < 50 {
                    try? await Task.sleep(for: .milliseconds(100))
                    waited += 1
                }
            }
    }
}

extension View {
    /// 用它代替 .refreshable（见 SettledRefresh）
    func settledRefreshable(_ action: @escaping () async -> Void) -> some View {
        modifier(SettledRefresh(action: action))
    }
}

/// 弹层里的导航栈：和主导航栈一样，顶栏底下的滚动边缘一律柔和（渐进式模糊，用户要求不许有硬边界线）
struct SoftNavigationStack<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        NavigationStack { content().dsSoftTopEdge() }
            .dsSoftTopEdge()
    }
}
