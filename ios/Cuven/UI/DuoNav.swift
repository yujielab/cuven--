import SwiftUI
import UIKit

// MARK: - iPhone Duo「侧边一列」形态里的导航：照 Netflix 的那一枚竖向胶囊
//
// 用户要求「把我的应用导航栏样式也改的和 Netflix 一样」，圈出的目标是 Netflix 侧边那一列底下的一枚竖向胶囊
// （主页 / 片段 / 搜索 / 头像，搜索就在胶囊里，头像是最后一格）。我们的五格：主页 / 资料库（片段图标）/ 请求 / 搜索 / 头像
// （用户选的：「请求」保留为一格；上面那组投屏 / 下载 / 通知按钮不要）。
// 量 Netflix 截图（折起竖拿，3 倍图）：
//   · 胶囊宽 60、离后缘 18、离底 18（中线离后缘 48，和状态栏同一条线）；用户后来要「稍微小一点点」：现在宽 56、每格 54，
//     中线对着状态栏的中线（真机量的 48.5）；身子是深色（比系统标签栏暗得多），
//     最外一圈边留给玻璃：边上反射、折射着旁边海报的颜色（用户指出的）；
//   · 每格 58 点（第一格、最后一格的中心离胶囊两头 36）；矮的横屏按那一列的高往下压，最小 46；
//   · 图标是白色线条（约 22 点、2 点粗），没选中的白色 45%；头像 24 点、圆角 7，一直是原色；
//   · 选中那一格垫一块平的、亮一点的竖胶囊（44 × 56，离胶囊两边 8），没有玻璃边，在格子之间滑过去。
// 系统标签栏在这几种形态里也会竖着进侧边那一列（D5、D6），可它的样子（48 宽、实心图标、带边的选中块）和 Netflix 不一样，
// 所以只在这几种形态下收起系统标签栏，换成这里自己画的（对 D7「别改系统的摆放」的有意偏离，见 docs/ios-design.md「iPhone Duo」）。
// 展开竖拿、别的 iPhone、iPad 照旧用系统标签栏。
// 认「侧边一列」：iOS 27.1 起看系统说的竖栏在哪一边（toolbarVerticalEdge），再加窗口大小、左右安全区一边宽一边窄，
// 三样有一样对上就算（以前只看窗口大小，用户真机截图里出来的还是系统标签栏，自己画的那枚没出来）。

enum DuoLayout {
    /// 「侧边一列」的形态：iPhone Duo（只有它的 iPhone 短边超过 440 点）折起（短边不到 600，横竖都算），或展开横拿。
    /// 只看窗口大小、不看安全区：系统标签栏收起以后安全区可能跟着变，拿它来判断会来回跳
    @MainActor
    static func isColumn(window: CGSize) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let short = min(window.width, window.height)
        guard short > 440 else { return false }
        return short < 600 || window.width > window.height
    }

    /// iPhone Duo 折起（外屏，横竖都算）：短边超过 440 点（别的 iPhone 都到不了）、不到 600 点（展开是 600 以上）
    @MainActor
    static func isFolded(window: CGSize) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let short = min(window.width, window.height)
        return short > 440 && short < 600
    }

    /// 左右安全区一边宽（侧边那一列：状态栏、竖着的栏）一边几乎没有：iPhone 横拿两边一样宽，不算。
    /// 收起系统标签栏以后那一列还有状态栏，安全区照样一边宽（约 84–97 点），不会来回跳
    @MainActor
    static func hasSideColumn(leading: CGFloat, trailing: CGFloat) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        return max(leading, trailing) >= 40 && min(leading, trailing) < 20
    }

    /// 第一次排版之前先按窗口场景估一个大小（排完按真实的更正），免得第一帧先露出系统标签栏再换掉
    @MainActor
    static var initialWindowSize: CGSize {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.coordinateSpace.bounds.size ?? .zero
    }
}

/// 侧边那一列的中线离窗口边多远：系统的时间、信号、返回钮和 DuoNav 都对着这条线（CI 截图量过：折起竖拿离右边 48.5 点）。
/// DuoNavLayer 排版时把它量到的记在这里。全屏盖上来的页面（刷视频页）要对着同一条线摆自己的钮：
/// 那一层自己读到的右侧安全区只有 84 点，按它居中离右边 42 点，比状态栏偏外约 6 点（用户截图：控件没和状态栏对齐）
@MainActor @Observable
final class DuoRail {
    static let shared = DuoRail()
    /// 中线离后缘多远；还没量过、或者那一列在前缘时是 nil
    var fromTrailing: CGFloat?
}

private struct DuoColumnKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DuoBottomBarKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 现在是不是「侧边一列」的形态（系统标签栏收起，用 DuoNav）
    var duoColumn: Bool {
        get { self[DuoColumnKey.self] }
        set { self[DuoColumnKey.self] = newValue }
    }

    /// 别的 iPhone 形态（展开竖拿、普通 iPhone）：系统标签栏也收起，底下用横着的那枚 DuoNav（用户要求和 iPhone Duo 的设计一致）
    var duoBottomBar: Bool {
        get { self[DuoBottomBarKey.self] }
        set { self[DuoBottomBarKey.self] = newValue }
    }
}

/// 「侧边一列」的形态里收起系统标签栏。各标签页的根视图和推进去的每一页都要挂：推进去的页面不挂，系统会把栏带回来
struct DuoHidesTabBar: ViewModifier {
    @Environment(\.duoColumn) private var column
    @Environment(\.duoBottomBar) private var bottomBar

    func body(content: Content) -> some View {
        // 底下那枚横着的胶囊顶替系统标签栏的时候也收起（用户要求 iPhone 上都和 iPhone Duo 的设计一致）
        let hide = column || bottomBar
        content
            .toolbar(hide ? .hidden : .automatic, for: .tabBar)
            .background { TabBarGuard(hidden: hide) }
    }
}

/// UIKit 那一层再按一下：「侧边一列」的形态里系统标签栏一律藏住。只靠 SwiftUI 的 .toolbar(.hidden, for: .tabBar)，
/// 系统会把它带回来，和侧边导航叠成两份（用户截图：展开横拿，详情页右下角两套导航错开叠着）——
/// 推进去的页面没挂上面那个修饰（以前详情页里点演员推进的演员页就没挂），回来以后它不再自己藏；转屏、展开 / 合上换了窗口大小也可能。
/// 所以每一页出现、转完屏、形态一变，都看一眼 UITabBarController：该藏没藏就藏；不是这几种形态却藏着，就放出来
/// （这个 App 只在这几种形态里藏系统标签栏）
private struct TabBarGuard: UIViewControllerRepresentable {
    let hidden: Bool

    func makeUIViewController(context: Context) -> Probe { Probe() }

    func updateUIViewController(_ vc: Probe, context: Context) {
        vc.hidden = hidden
        vc.apply()
    }

    final class Probe: UIViewController {
        var hidden = false

        override func loadView() {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.accessibilityElementsHidden = true
            view = v
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.apply() }
            }
        }

        /// 排到下一轮再看：SwiftUI 这一轮自己也在改标签栏，等它改完（这个 App 只在用自己画的导航时藏系统标签栏）
        func apply() {
            Task { @MainActor [weak self] in
                guard let self, self.viewIfLoaded?.window != nil, let tabs = self.tabBarController else { return }
                if tabs.isTabBarHidden != self.hidden {
                    tabs.setTabBarHidden(self.hidden, animated: false)
                    Perf.log("tab bar \(self.hidden ? "hidden" : "shown") by the guard")
                }
                // iPad：侧边栏每一行照 Apple TV 的样子（PadSidebar.swift）。已经包着就什么也不做；SwiftUI 换回它自己的代理就再包上
                PadSidebarStyle.attach(tabs)
            }
        }
    }
}

extension View {
    func duoHidesTabBar() -> some View { modifier(DuoHidesTabBar()) }
}

/// 自己画的导航（iPhone Duo 侧边那一列的竖胶囊、iPhone 底下的横胶囊）要不要收起：某一页要整屏时挂 hidesNavChrome()
/// （小组件页：用户要求「在小组件页面隐藏侧边导航栏」）。iPad 的系统标签栏一起收起；侧边那一列的返回钮、导航栏上的按钮是系统的，照留
@MainActor
@Observable
final class NavChrome {
    static let shared = NavChrome()
    private(set) var hidden = false
    /// 正挂着 hidesNavChrome 的页面有几个。场景感知（用户要求 2026-12-15：进短剧自动收起、离开自动回来）：
    /// 短剧首页 → 看剧这种整屏页之间走，前一页的 onDisappear 和后一页的 onAppear 先后不定，按个数算就不会中间闪出来一下
    @ObservationIgnored private var holds = 0

    func hold() {
        holds += 1
        update()
    }

    func release() {
        holds = max(0, holds - 1)
        // 下一轮再看：从一个整屏页走到另一个，后一页的 onAppear 可能晚一拍
        Task { @MainActor in self.update() }
    }

    private func update() {
        let on = holds > 0
        guard on != hidden else { return }
        // 收的时候胶囊往屏幕边上滑出去、淡掉（NavShell 里的转场），回来时从边上滑回
        // 「减弱动态效果」打开时不滑，只淡入淡出（NavShell 的转场也跟着换）
        withAnimation(DSMotion.adapted(.spring(response: 0.42, dampingFraction: 0.9))) { hidden = on }
    }
}

private struct HidesNavChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .toolbar(.hidden, for: .tabBar)
            .onAppear { NavChrome.shared.hold() }
            .onDisappear { NavChrome.shared.release() }
    }
}

extension View {
    func hidesNavChrome() -> some View { modifier(HidesNavChrome()) }
}

// MARK: - 导航本身

/// 竖向玻璃导航（照 Netflix）：一枚胶囊里 主页 / 资料库 / 请求 / 搜索 / 头像，只有图标。
/// 点一格就切过去（触感由 RootView 统一给：.sensoryFeedback，只那一下）；再点一下当前那一格，这一格回到根页面（系统标签栏自带这个行为，自己画的要自己做）
struct DuoNav: View {
    @Binding var tab: AppTab
    /// 再点一下当前那一格：回到这一格的根页面
    var reselect: (AppTab) -> Void
    /// 每格多高（DuoNavLayer 按那一列的高给：放得下就 58）
    var pitch: CGFloat = DuoNav.pitch
    /// 内容在胶囊的哪一边（胶囊在后缘时内容在前缘）：环境反光从这一边打过来
    var contentLeading = true
    /// 竖着（侧边那一列）还是横着（别的 iPhone 形态，压在页面底下）
    var axis: Axis = .vertical
    @Namespace private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 系统「粗体文本」：自己画的线条图标也加粗（SF 符号系统自己会加粗）
    @Environment(\.legibilityWeight) private var legibility
    @Environment(AccountStore.self) private var account

    /// 胶囊宽 56、每格 54，离底 18（Netflix 截图量的是 60 / 58；用户要求「导航栏可以稍微小一点点」）
    static let width: CGFloat = 56
    static let pitch: CGFloat = 54
    /// 矮的横屏往下压到这里为止（点得到的范围仍有 44：C33）
    static let minPitch: CGFloat = 44
    static let margin: CGFloat = 18

    /// 第一格、最后一格的中心离胶囊两头多远（每格 54 的时候是 34；比例照 Netflix 的 36 / 58）
    static func endPad(_ p: CGFloat) -> CGFloat { (p * 36 / 58).rounded() }

    /// 整枚胶囊的高
    static func height(pitch p: CGFloat) -> CGFloat { endPad(p) * 2 + p * CGFloat(items.count - 1) }

    enum Glyph {
        case symbol(String)
        /// Netflix「片段」那种：一块竖屏里一个播放键，后面再叠一块
        case clips
        /// 自己的头像（原色、圆角方块）
        case avatar
        /// 请求中心：一张圆角竖卡，中间一个「+」（请求添加一部片）
        case request
        /// 主页：圆顶的房子，里面靠下一道短横（照用户给的参考）
        case home
    }

    struct Item: Identifiable {
        let tab: AppTab
        let glyph: Glyph
        let label: String
        let id: String
    }

    static let items: [Item] = [
        Item(tab: .home, glyph: .home, label: "主页", id: "nav-home"),
        Item(tab: .library, glyph: .clips, label: "探索", id: "nav-library"),
        Item(tab: .requests, glyph: .request, label: "请求", id: "nav-requests"),
        Item(tab: .search, glyph: .symbol("magnifyingglass"), label: "搜索", id: "nav-search"),
        Item(tab: .account, glyph: .avatar, label: "我的", id: "nav-account"),
    ]

    var body: some View {
        let p = pitch
        let e = Self.endPad(p)
        let h = Self.height(pitch: p)
        let vertical = axis == .vertical
        let stack = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        stack {
            ForEach(Self.items) { item in
                itemButton(item, pitch: p)
            }
        }
        .padding(vertical ? Edge.Set.vertical : Edge.Set.horizontal, e - p / 2)
        .frame(width: vertical ? Self.width : h, height: vertical ? h : Self.width)
        // 深色的身子：Netflix 那枚比系统标签栏暗得多（量到约是底下画面 × 0.4，画面照样透得过来），
        // 可最外一圈边是亮的、带着旁边海报的颜色（用户指出的：目标图里胶囊左边缘泛着旁边画面的蓝紫、往下一点泛红）——
        // 那是 Liquid Glass 的边在折射、反射周围的画面。所以玻璃本身不染色（整块压黑会把这圈边也压掉），
        // 只在里面垫一层黑，把那圈边留给玻璃。
        // 用户要求「明显化侧面导航栏的反射光线」：边留宽一点（离边 3.5 点、柔边 2），玻璃用 .clear（更通透、边上的折射更强，
        // 身子靠里面那层黑照样是暗的），再沿边描一道很细的高光（左上亮、右下弱一点，像光从左上照过来打在玻璃边上）
        .background {
            ZStack {
                Capsule()
                    .fill(DuoNavInk.body)
                    .padding(3.5)
                    .blur(radius: 2)
                // 环境反光（用户要求「边缘应该反射蓝色区域中的各种主要颜色混合渐变光线」）：里面一层柔光。
                // 只有竖着的要：侧边那一列底下是黑的，玻璃折射不到旁边的画面，得自己取色；
                // 横着的压在页面上面，画面就在玻璃后面，玻璃自己在 GPU 上折射、反射它（不用取色，不占主线程）
                if vertical { NavAmbientGlow(layer: .inner, contentLeading: contentLeading) }
            }
            .allowsHitTesting(false)
        }
        .overlay {
            ZStack {
                Capsule()
                    .strokeBorder(DuoNavInk.rim, lineWidth: 1)
                // 边上一道反光
                if vertical { NavAmbientGlow(layer: .rim, contentLeading: contentLeading) }
            }
            .allowsHitTesting(false)
        }
        .glassEffect(.clear.interactive(), in: Capsule())
        // 旁白：五格是一组（「标签栏」），一格一格念
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("标签栏"))
        // 选中的那块在格子之间滑过去；「减弱动态效果」打开时不滑、不弹，原地短短地淡过去（F59，DSMotion.adapt 的规矩；
        // 以前是一下子跳过去）
        .animation(DSMotion.adapt(Animation.snappy(duration: 0.32), reduce: reduceMotion), value: tab)
    }

    private func itemButton(_ item: Item, pitch p: CGFloat) -> some View {
        let on = tab == item.tab
        let vertical = axis == .vertical
        // 选中垫的那块：横跨 40（离胶囊两边 8），顺着 52（比格子短 2）；横着的胶囊里转过来
        let across = Self.width - 16
        let along = min(52, p - 2)
        let pillW = vertical ? across : along
        let pillH = vertical ? along : across
        return Button {
            if on { reselect(item.tab); Haptics.light() } else { tab = item.tab }
        } label: {
            glyph(item.glyph, on: on)
                // 选中的那一格：图标轻轻一弹（放大 8% 再回来，约 0.35 秒），确认点到了；
                // 只弹新选中的那格，「减弱动态效果」打开时不弹
                .keyframeAnimator(initialValue: CGFloat(1), trigger: on) { view, scale in
                    view.scaleEffect(scale)
                } keyframes: { _ in
                    KeyframeTrack {
                        CubicKeyframe(on && !reduceMotion ? 1.08 : 1, duration: 0.1)
                        SpringKeyframe(1, duration: 0.25)
                    }
                }
                .frame(width: vertical ? Self.width : p, height: vertical ? p : Self.width)
                .background {
                    if on {
                        Capsule()
                            .fill(DuoNavInk.selection)
                            .frame(width: pillW, height: pillH)
                            // 「减弱动态效果」时每格各用各的 id：不配对就不滑，旧的淡出、新的淡入
                            .matchedGeometryEffect(id: reduceMotion ? item.id : "duo-nav-selection", in: ns)
                    }
                }
                .overlay {
                    if item.tab == .requests { DuoNavBadge(count: badgeCount) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.9))
        // 大字号辅助（按住图标看放大的图标和名字）：自己画的导航只有图标，字号调到辅助功能那几档时系统标签栏会这样，这里也要（HIG 无障碍）
        .accessibilityShowsLargeContentViewer {
            glyph(item.glyph, on: true)
            Text(L10n.t(item.label))
        }
        .accessibilityLabel(L10n.t(item.label))
        .accessibilityValue(item.tab == .requests && badgeCount > 0 ? L("\(badgeCount) 项进行中") : "")
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(item.id)
    }

    @ViewBuilder
    private func glyph(_ g: Glyph, on: Bool) -> some View {
        // 没选中的白色 45%（Netflix）；选中的纯白
        let ink = on ? Color.white : DuoNavInk.idle
        let bold = legibility == .bold
        let line: CGFloat = bold ? 2.4 : 1.9
        switch g {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 19, weight: bold ? .semibold : .medium))
                .foregroundStyle(ink)
        case .clips:
            ClipsGlyph()
                .stroke(ink, style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                .overlay { ClipsGlyph.Play().fill(ink) }
                .frame(width: 17, height: 22.5)
        case .request:
            RequestGlyph()
                .stroke(ink, style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                .frame(width: 23, height: 23)
        case .home:
            HomeGlyph()
                .stroke(ink, style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                .frame(width: 23, height: 23)
        case .avatar:
            // 头像一直是原色（Netflix 那颗没选中也不压暗）；还没有头像就是线条的人像
            if let img = AvatarCache.shared.avatar(for: account.session?.key) {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 20, weight: bold ? .semibold : .medium))
                    .foregroundStyle(ink)
            }
        }
    }

    /// 请求那一格的角标：进行中的请求 + 请求中心里还没确认的（和系统标签栏上的一样）
    private var badgeCount: Int { RequestStore.shared.activeCount + RequestBasket.shared.items.count }
}

/// 请求那一格的角标。以前有了就冒出来、没了就消失、数字直接跳：现在冒出来 / 收回去带一点缩放（像系统标签栏的角标），
/// 数字变的时候滚过去；「减弱动态效果」打开时只淡入淡出（F59）
private struct DuoNavBadge: View {
    let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if count > 0 {
                Text(count > 99 ? "99+" : "\(count)")
                    .font(.system(size: 11, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .padding(.horizontal, 4.5)
                    .frame(minWidth: 17, minHeight: 17)
                    .background(Capsule().fill(DuoNavInk.badge))
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .scale(scale: 0.5)))
            }
        }
        .animation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion), value: count)
        .offset(x: 10, y: -9)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 下载弹窗（DownloadPill.swift）用的也是这一套玻璃
enum DuoNavInk {
    /// 胶囊身子的深色：垫在玻璃里面的一层黑（离边 2 点，边留给玻璃去反射周围画面的颜色）。
    /// 普通玻璃压在黑底上量到约 31，Netflix 那枚是 12：× 0.4
    static let body = Color.black.opacity(0.62)
    /// 边上那道高光：左上最亮，中段几乎看不见，右下再亮一点
    static let rim = LinearGradient(stops: [
        .init(color: .white.opacity(0.5), location: 0),
        .init(color: .white.opacity(0.12), location: 0.3),
        .init(color: .white.opacity(0.06), location: 0.6),
        .init(color: .white.opacity(0.28), location: 1),
    ], startPoint: .topLeading, endPoint: .bottomTrailing)
    /// 选中垫的那块：平的、亮一点
    static let selection = DSInk.contrastAware(0.1, high: 0.2)
    /// 「增强对比度」打开时没选中的图标亮一些
    static let idle = DSInk.contrastAware(0.45, high: 0.7)
    static let badge = Color(red: 1, green: 0.23, blue: 0.19)
}

/// 「片段」图标（Netflix 第二格那种）：前面一块竖屏（圆角），后面错开叠一块（只画露出来的右边和底边）。设计框 18 × 24
struct ClipsGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18, sy = rect.height / 24
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
        var p = Path()
        // 前面那块：(0,0)–(13,19)，圆角 3
        p.addRoundedRect(in: CGRect(origin: pt(0, 0), size: CGSize(width: 13 * sx, height: 19 * sy)),
                         cornerSize: CGSize(width: 3 * sx, height: 3 * sy), style: .continuous)
        // 后面那块 (5,5)–(18,24) 露出来的部分：上沿右段 → 右边 → 底边 → 左边下段
        p.move(to: pt(13, 5))
        p.addLine(to: pt(15, 5))
        p.addQuadCurve(to: pt(18, 8), control: pt(18, 5))
        p.addLine(to: pt(18, 21))
        p.addQuadCurve(to: pt(15, 24), control: pt(18, 24))
        p.addLine(to: pt(8, 24))
        p.addQuadCurve(to: pt(5, 21), control: pt(5, 24))
        p.addLine(to: pt(5, 19))
        return p
    }

    /// 前面那块里的播放键（实心）
    struct Play: Shape {
        func path(in rect: CGRect) -> Path {
            let sx = rect.width / 18, sy = rect.height / 24
            var p = Path()
            p.move(to: CGPoint(x: rect.minX + 4.8 * sx, y: rect.minY + 6.4 * sy))
            p.addLine(to: CGPoint(x: rect.minX + 9.6 * sx, y: rect.minY + 9.5 * sy))
            p.addLine(to: CGPoint(x: rect.minX + 4.8 * sx, y: rect.minY + 12.6 * sy))
            p.closeSubpath()
            return p
        }
    }
}

// MARK: - 图标（用户要求「Apple 风格，克制、优雅、简洁、大方」）
//
// 主页、片段、请求、光学扫描同一套：线条约 2 点、圆头圆角，设计框 24 × 24，只用最少的笔画说清是什么。

/// 主页：圆顶的房子，里面靠下一道短横——照用户给的参考（不画烟囱、不画门）。
/// 屋脊、屋檐（屋顶和墙接上的两个角，用户圈出来要圆角）、墙脚都是圆角
struct HomeGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let ox = rect.midX - 12 * s, oy = rect.midY - 12 * s
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var p = Path()
        // 从左屋檐圆角的上端起，沿屋顶到屋脊（圆）、右屋檐（圆）、右墙、墙脚（圆）、左墙，回到左屋檐（圆）
        p.move(to: pt(5.12, 9.30))
        p.addLine(to: pt(10.6, 4.2))
        p.addQuadCurve(to: pt(13.4, 4.2), control: pt(12, 3.0))
        p.addLine(to: pt(18.88, 9.30))
        p.addQuadCurve(to: pt(20.4, 12.6), control: pt(20.4, 10.6))
        p.addLine(to: pt(20.4, 18))
        p.addQuadCurve(to: pt(17.4, 21), control: pt(20.4, 21))
        p.addLine(to: pt(6.6, 21))
        p.addQuadCurve(to: pt(3.6, 18), control: pt(3.6, 21))
        p.addLine(to: pt(3.6, 12.6))
        p.addQuadCurve(to: pt(5.12, 9.30), control: pt(3.6, 10.6))
        p.closeSubpath()
        p.move(to: pt(9.4, 16.4))
        p.addLine(to: pt(14.6, 16.4))
        return p
    }
}

/// 请求中心：一张圆角竖卡，中间一个「+」——请求添加一部片（和「片段」那几张竖卡是一家）
struct RequestGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let ox = rect.midX - 12 * s, oy = rect.midY - 12 * s
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var p = Path()
        // 圆角大一点（用户圈出来要更圆）：14 × 18 的卡、圆角 5
        p.addRoundedRect(in: CGRect(origin: pt(5, 3), size: CGSize(width: 14 * s, height: 18 * s)),
                         cornerSize: CGSize(width: 5 * s, height: 5 * s), style: .continuous)
        p.move(to: pt(9.2, 12))
        p.addLine(to: pt(14.8, 12))
        p.move(to: pt(12, 9.2))
        p.addLine(to: pt(12, 14.8))
        return p
    }
}

/// 光学扫描：取景框的四个角，中间一个小圆（镜头）。以前中间是一团粒子，太碎
struct ScanGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let ox = rect.midX - 12 * s, oy = rect.midY - 12 * s
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var p = Path()
        p.move(to: pt(2.8, 8.6)); p.addLine(to: pt(2.8, 5.8)); p.addQuadCurve(to: pt(5.8, 2.8), control: pt(2.8, 2.8)); p.addLine(to: pt(8.6, 2.8))
        p.move(to: pt(15.4, 2.8)); p.addLine(to: pt(18.2, 2.8)); p.addQuadCurve(to: pt(21.2, 5.8), control: pt(21.2, 2.8)); p.addLine(to: pt(21.2, 8.6))
        p.move(to: pt(21.2, 15.4)); p.addLine(to: pt(21.2, 18.2)); p.addQuadCurve(to: pt(18.2, 21.2), control: pt(21.2, 21.2)); p.addLine(to: pt(15.4, 21.2))
        p.move(to: pt(8.6, 21.2)); p.addLine(to: pt(5.8, 21.2)); p.addQuadCurve(to: pt(2.8, 18.2), control: pt(2.8, 21.2)); p.addLine(to: pt(2.8, 15.4))
        p.addEllipse(in: CGRect(x: ox + 8.6 * s, y: oy + 8.6 * s, width: 6.8 * s, height: 6.8 * s))
        return p
    }
}

/// 系统标签栏（别的 iPhone、iPad、展开竖拿的 Duo）上「主页」「请求」两格用同一套图标：画成模板图（跟着标签栏的颜色走）
@MainActor
enum NavGlyphImage {
    static let home: UIImage = template(HomeGlyph())
    static let request: UIImage = template(RequestGlyph())
    /// 「探索」：和侧边那一列同一个「片段」图标（设计复查：以前系统标签栏上是实心的 square.stack.fill，和别的线条图标不是一家）
    static let clips: UIImage = clipsImage()

    /// 片段图标：外框按 template 的线条规矩描边，里面的播放键实心；画在 26 × 26 里正中那块 17 × 22.5（和侧边胶囊里一样的比例）
    private static func clipsImage() -> UIImage {
        let size: CGFloat = 26
        let r = CGRect(x: 4.5, y: 1.75, width: 17, height: 22.5)
        let img = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { ctx in
            let c = ctx.cgContext
            c.addPath(ClipsGlyph().path(in: r).cgPath)
            c.setLineWidth(1.9)
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.setStrokeColor(UIColor.black.cgColor)
            c.strokePath()
            c.addPath(ClipsGlyph.Play().path(in: r).cgPath)
            c.setFillColor(UIColor.black.cgColor)
            c.fillPath()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    private static func template<S: Shape>(_ shape: S) -> UIImage {
        let size: CGFloat = 26
        let img = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { ctx in
            let c = ctx.cgContext
            c.addPath(shape.path(in: CGRect(x: 0, y: 0, width: size, height: size)).cgPath)
            c.setLineWidth(1.9)
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.setStrokeColor(UIColor.black.cgColor)
            c.strokePath()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }
}

/// 交给反光层的一帧：取样那一条的颜色、它相对胶囊在哪、取样时页面滚到哪
fileprivate struct AmbientFrame {
    /// 从上到下的反光颜色
    var colors: [CGColor]
    /// 取样那一条的上沿（相对胶囊上沿）和高：整个窗口那么高
    var top: CGFloat
    var height: CGFloat
    /// 取样时胶囊旁边那个页面滚到哪（contentOffset.y）；旁边不是滚动的页面是 nil
    var base: CGFloat?
    /// 跟着页面挪的范围（再挪就露出取样那一条的边了）
    var range: ClosedRange<CGFloat>
    /// 新旧两层交叉淡化多久
    var fade: CFTimeInterval
}

/// 胶囊的环境反光（两层：里面一层柔光、边上一道反光），由 Core Animation 画：
/// 新颜色由 NavAmbient 直接交给这一层（不经过 SwiftUI，胶囊的按钮、角标不跟着重画）
private struct NavAmbientGlow: UIViewRepresentable {
    let layer: NavAmbientGlowView.Kind
    let contentLeading: Bool

    func makeUIView(context: Context) -> NavAmbientGlowView {
        NavAmbientGlowView(kind: layer, contentLeading: contentLeading)
    }

    func updateUIView(_ view: NavAmbientGlowView, context: Context) {
        view.contentLeading = contentLeading
    }
}

/// 反光那一层：竖着的渐变（取样那一条的颜色，摆在那一条原本的位置上），裁成胶囊（里面一层：整个胶囊；边上：一道 1.8 点的描边），
/// 再用一条横着的渐变遮罩让它靠内容那一边亮、往另一边淡掉。
///
/// 跟着页面走（用户要求 2026-12-16「会卡 重新设计这个反射管线」）：渐变记着取样时页面滚到哪，页面一滚（NavAmbient 盯着那个
/// 滚动视图的 contentOffset），就在同一帧里把渐变挪同样的距离——光和画面一起走，不靠猜速度、没有延迟。
/// 滑得远、挪到取样那一条的边上：光停在边上、越过越淡（最低 30%），停下来取一次再淡回来——滑的时候一次都不取样。
///
/// 换颜色（抗闪烁）：渐变有两份，新的盖在上面从 0 淡到 1，旧的在底下保持原样（也照它自己取样时的位置跟着页面走），
/// 新的完全盖住才收走：任何时候盖住的都是 100%，不会中间暗一下。淡到一半又来了一帧：记着，淡完再换上（不丢）
fileprivate final class NavAmbientGlowView: UIView {
    enum Kind { case inner, rim }

    let kind: Kind
    var contentLeading: Bool {
        didSet { if oldValue != contentLeading { setNeedsLayout() } }
    }
    private let container = CALayer()
    private let shape = CAShapeLayer()
    private let fade = CAGradientLayer()
    /// 两份：外面一层管交叉淡化（opacity 动画），里面的渐变管跟着页面挪（transform）、挪过头淡下去（opacity）
    private let holders = [CALayer(), CALayer()]
    private let pair = [CAGradientLayer(), CAGradientLayer()]
    /// 两份渐变各自取样时页面滚到哪、能挪的范围
    private var bases: [CGFloat?] = [nil, nil]
    private var ranges: [ClosedRange<CGFloat>] = [0...0, 0...0]
    private var active = 0
    /// 页面现在滚到哪
    private var offset: CGFloat = 0
    /// 取样那一条相对胶囊的上沿、高（重新排版时照它摆两份渐变）
    private var strip: (top: CGFloat, height: CGFloat)?
    /// 这一次交叉淡化什么时候完；还没完时来的那一帧先记着
    private var fadeEnds: CFTimeInterval = 0
    private var pending: AmbientFrame?
    /// 挪过头多少点淡到最低
    private static let edgeFade: CGFloat = 160
    /// 实时那条路（NavLive）：门户视图照着旁边的画面 → 沿靠内容那条边翻过来 → 高斯模糊、提饱和度 → 裁成胶囊 / 边。
    /// 走这条路时上面那两份渐变不用（藏起来），NavAmbient 也不为这一层取样
    private var live: (box: UIView, mask: CAShapeLayer, holder: UIView, mirror: UIView, portal: UIView)?
    /// 镜像的是哪个视图（窗口里的标签控制器的视图：页面都在里面，DuoNav 叠在它外面）
    private weak var liveSource: UIView?
    /// 模糊半径（点）：取样那条路把 64 点宽、约 25 点高的一片平均成一个颜色，这里用高斯模糊在 GPU 上做同样的事
    private static let liveBlur: CGFloat = 18

    init(kind: Kind, contentLeading: Bool) {
        self.kind = kind
        self.contentLeading = contentLeading
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        // 里面一层：靠内容那一边亮，往中间淡掉（像旁边画面的光打进玻璃里），整体 60%
        if kind == .inner { alpha = 0.6 }
        if kind == .inner {
            shape.fillColor = UIColor.black.cgColor
        } else {
            shape.fillColor = nil
            shape.strokeColor = UIColor.black.cgColor
            shape.lineWidth = 1.8
        }
        for (h, g) in zip(holders, pair) {
            g.startPoint = CGPoint(x: 0.5, y: 0)
            g.endPoint = CGPoint(x: 0.5, y: 1)
            h.opacity = 0
            h.addSublayer(g)
            container.addSublayer(h)
        }
        container.mask = shape
        layer.addSublayer(container)
        layer.mask = fade
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let win = window else {
            NavAmbient.shared.detach(self)
            NavAmbient.shared.detachLive(self)
            return
        }
        if startLive(in: win) {
            NavAmbient.shared.detach(self)
            NavAmbient.shared.attachLive(self)
        } else {
            NavAmbient.shared.detachLive(self)
            NavAmbient.shared.attach(self)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.frame = b
        shape.frame = b
        fade.frame = b
        for h in holders { h.frame = b }
        for g in pair { place(g) }
        let lit = CGPoint(x: contentLeading ? 0 : 1, y: 0.5)
        let radius = min(b.width, b.height) / 2
        switch kind {
        case .inner:
            shape.path = UIBezierPath(roundedRect: b, cornerRadius: radius).cgPath
            fade.colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0.45).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
            fade.locations = [0, 0.22, 0.5]
            fade.startPoint = lit
            fade.endPoint = CGPoint(x: contentLeading ? 1 : 0, y: 0.5)
        case .rim:
            let r = b.insetBy(dx: 0.9, dy: 0.9)
            shape.path = UIBezierPath(roundedRect: r, cornerRadius: max(0, radius - 0.9)).cgPath
            fade.colors = [UIColor.white.cgColor, UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor]
            fade.locations = nil
            fade.startPoint = lit
            fade.endPoint = CGPoint(x: contentLeading ? 0.75 : 0.25, y: 0.5)
        }
        if let live { layoutLive(live, bounds: b) }
        CATransaction.commit()
    }

    /// 一份渐变摆到取样那一条原本的位置上（还没取过：比胶囊上下各长 overhang）；跟着页面挪是另加的 transform
    private func place(_ g: CAGradientLayer) {
        let w = bounds.width
        let top = strip?.top ?? -NavAmbient.overhang
        let h = strip?.height ?? (bounds.height + NavAmbient.overhang * 2)
        g.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        g.position = CGPoint(x: w / 2, y: top + h / 2)
    }

    /// 第 i 份渐变跟着页面挪：页面往下滚了多少（内容往上走），渐变就往上挪多少；挪到取样那一条的边上就停，
    /// 再往外越过越淡（S 形，最低 30%）：停在边上的光不再对得上画面，淡下去就看不出来
    private func follow(_ i: Int) {
        guard let base = bases[i] else {
            pair[i].transform = CATransform3DIdentity
            pair[i].opacity = 1
            return
        }
        let want = base - offset
        let dy = min(ranges[i].upperBound, max(ranges[i].lowerBound, want))
        pair[i].transform = CATransform3DMakeTranslation(0, dy, 0)
        let t = max(0, 1 - abs(want - dy) / Self.edgeFade)
        pair[i].opacity = Float(0.3 + 0.7 * t * t * (3 - 2 * t))
    }

    /// 页面滚了（滚动视图的 contentOffset 变了，每一帧都来）：两份渐变在同一帧里跟着挪，不动画
    func scrolled(to y: CGFloat) {
        offset = y
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        follow(0)
        follow(1)
        CATransaction.commit()
    }

    /// 换了页面（盯的滚动视图换了）：两份渐变都当作「就在这个位置取的」，不再按旧页面的位置挪
    func rebase(at y: CGFloat) {
        offset = y
        for i in 0..<2 where bases[i] != nil { bases[i] = y }
        scrolled(to: y)
    }

    /// 换上新的一帧（y：页面现在滚到哪）。animated = false：直接摆上（刚挂上时），不淡化
    func show(_ f: AmbientFrame, at y: CGFloat, animated: Bool) {
        let now = CACurrentMediaTime()
        offset = y
        // 上一次的交叉淡化还没完：记着这一帧（只留最新的），淡完再换上（flush）
        if animated, now < fadeEnds {
            pending = f
            return
        }
        pending = nil
        let n = 1 - active
        let incoming = holders[n], outgoing = holders[active]
        let outFrom = outgoing.presentation()?.opacity ?? outgoing.opacity
        strip = (f.top, f.height)
        bases[n] = f.base
        ranges[n] = f.range
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming.removeAllAnimations()
        pair[n].colors = f.colors
        place(pair[n])
        follow(n)
        incoming.opacity = f.colors.count >= 2 ? 1 : 0
        // 新的在上面（zPosition：不动层的顺序，正在走的动画不受影响）
        incoming.zPosition = 1
        outgoing.zPosition = 0
        if !animated { outgoing.removeAllAnimations() }
        outgoing.opacity = 0
        CATransaction.commit()
        active = n
        guard animated, f.colors.count >= 2 else {
            fadeEnds = 0
            return
        }
        fadeEnds = now + f.fade
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = f.fade
        incoming.add(fadeIn, forKey: "fade")
        // 旧的在底下保持原样，直到新的完全盖住才收走（动画结束回到模型值 0）
        let hold = CABasicAnimation(keyPath: "opacity")
        hold.fromValue = outFrom
        hold.toValue = outFrom
        hold.duration = f.fade
        outgoing.add(hold, forKey: "fade")
    }

    /// 交叉淡化完了：换上淡化中间来的那一帧（NavAmbient 的定时器每次来问，几乎不花时间）
    func flush(_ now: CFTimeInterval) {
        guard let f = pending, now >= fadeEnds else { return }
        show(f, at: offset, animated: true)
    }

    // MARK: 实时那条路（NavLive）

    /// 走实时那条路：系统有门户视图和高斯模糊、找得到页面那一层、门户视图的属性读回来都对，才走；否则 false（照旧取色）
    private func startLive(in win: UIWindow) -> Bool {
        guard NavLive.available, let source = NavLive.source(in: win) else {
            tearDownLive()
            return false
        }
        if live != nil, liveSource === source {
            setNeedsLayout()
            return true
        }
        tearDownLive()
        guard let portal = NavLive.portal(of: source),
              let blur = NavLive.filter("gaussianBlur", ["inputRadius": Self.liveBlur, "inputNormalizeEdges": true]) else { return false }
        let box = UIView(), holder = UIView(), mirror = UIView()
        for v in [box, holder, mirror] {
            v.isUserInteractionEnabled = false
            v.backgroundColor = .clear
            v.accessibilityElementsHidden = true
        }
        // 先糊再裁：模糊挂在 holder 上（比胶囊四边各大一圈，糊的时候用得到胶囊外面的画面），裁成胶囊 / 边的遮罩挂在 box 上
        let mask = CAShapeLayer()
        box.layer.mask = mask
        holder.clipsToBounds = true
        var filters: [Any] = [blur]
        // 饱和度提一点（取样那条路是 × 1.35）：没有这种滤镜就不提
        if let sat = NavLive.filter("colorSaturate", ["inputAmount": 1.4]) { filters.append(sat) }
        holder.layer.filters = filters
        // 沿竖着的中线翻过来：胶囊里离靠内容那条边 d 点的地方，照出窗口里离那条边 d 点外的画面（像镜面里的倒影）
        mirror.transform = CGAffineTransform(scaleX: -1, y: 1)
        mirror.addSubview(portal)
        holder.addSubview(mirror)
        box.addSubview(holder)
        addSubview(box)
        // 两份渐变不用了；「滤色」叠到深色的身子上：暗的画面不发光、亮的打出光（取样那条路要自己设门槛）
        container.isHidden = true
        layer.compositingFilter = "screenBlendMode"
        live = (box, mask, holder, mirror, portal)
        liveSource = source
        setNeedsLayout()
        return true
    }

    /// 收起实时那一层，回到两份渐变（取色）
    private func tearDownLive() {
        guard let live else { return }
        live.box.removeFromSuperview()
        self.live = nil
        liveSource = nil
        container.isHidden = false
        layer.compositingFilter = nil
    }

    /// 页面那一层换了（换账户、TabView 重建）或者丢了：重新找；找不到就退回取色。胶囊挪了也走这里重新对位置
    func refreshLive() {
        guard live != nil, let win = window else { return }
        if liveSource == nil || liveSource?.window !== win || NavLive.source(in: win) !== liveSource {
            if !startLive(in: win) {
                NavAmbient.shared.detachLive(self)
                NavAmbient.shared.attach(self)
            }
            return
        }
        setNeedsLayout()
    }

    /// 门户视图摆进镜面里：镜面翻过来以前的坐标 u 对应胶囊里的 x = 外框宽 − u。
    /// 要胶囊里离靠内容那条边 d 点处照出窗口里离那条边 d 点外的画面、上下对齐，门户视图（和页面那一层一样大）的左上角就摆在：
    /// 内容在左边：x = 页面左边 + 胶囊宽 + 外圈 − 胶囊左边；内容在右边：x = 页面左边 + 外圈 − 胶囊右边；y = 页面上边 + 外圈 − 胶囊上边
    private func layoutLive(_ live: (box: UIView, mask: CAShapeLayer, holder: UIView, mirror: UIView, portal: UIView), bounds b: CGRect) {
        live.box.frame = b
        live.mask.frame = b
        live.mask.path = shape.path
        live.mask.fillColor = shape.fillColor
        live.mask.strokeColor = shape.strokeColor
        live.mask.lineWidth = shape.lineWidth
        let m = Self.liveBlur + 6
        let hb = b.insetBy(dx: -m, dy: -m)
        live.holder.frame = hb
        live.mirror.bounds = CGRect(origin: .zero, size: hb.size)
        live.mirror.center = CGPoint(x: hb.width / 2, y: hb.height / 2)
        guard let src = liveSource, let win = window, src.window === win else { return }
        let s = src.convert(src.bounds, to: win)
        let g = convert(b, to: win)
        let x = contentLeading ? s.minX + b.width + m - g.minX : s.minX + m - g.maxX
        live.portal.frame = CGRect(x: x, y: s.minY + m - g.minY, width: s.width, height: s.height)
    }
}

/// 侧边胶囊的实时反光（用户要求「fix 导航栏实时反射 无延迟 高效算法」，2026-12-18）。
/// 取色那条路（下面的 NavAmbient）要在主线程上截整个窗口（drawHierarchy，一次 3–8 毫秒），所以滑动时不取、静止时一秒只取 2–4 次、
/// 换色还要淡 0.2–0.35 秒：横着滑的卡片、自动翻的头图、正在放的预告片，光都慢半拍。
/// 这条路让系统的渲染服务器来做：门户视图（_UIPortalView）每一帧照页面那一层现在的样子再画一份（只画胶囊这一小块，
/// 画面不动时它也不重画），沿胶囊靠内容那条边翻过来（像镜面里的倒影），Core Animation 的高斯模糊、饱和度滤镜（CAFilter）
/// 在 GPU 上把它糊成光，「滤色」叠到深色的身子上。主线程一点不占，光和画面在同一帧。
/// 都是系统内部的类（App 不上架 App Store）：哪一样没有、门户视图的属性读回来不对（尤其「藏起原画面」必须是关的），
/// 就退回取色那条路
@MainActor
enum NavLive {
    /// 门户视图的类：要用的几个属性都在才用
    private static let portalClass: NSObject.Type? = {
        guard let c = NSClassFromString("_UIPortalView") as? NSObject.Type,
              c.isSubclass(of: UIView.self) else { return nil }
        let keys = ["setSourceView:", "setHidesSourceView:", "setMatchesPosition:", "setMatchesTransform:", "setMatchesAlpha:",
                    "sourceView", "hidesSourceView", "matchesPosition"]
        return keys.allSatisfy { c.instancesRespond(to: NSSelectorFromString($0)) } ? c : nil
    }()

    /// Core Animation 的滤镜（CAFilter，系统的模糊、材质都是它）；没有这个类或这种滤镜回 nil
    static func filter(_ type: String, _ values: [String: Any]) -> NSObject? {
        guard let cls = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let sel = NSSelectorFromString("filterWithType:")
        guard cls.responds(to: sel),
              let f = cls.perform(sel, with: type)?.takeUnretainedValue() as? NSObject else { return nil }
        for (k, v) in values { f.setValue(v, forKey: k) }
        return f
    }

    /// 这台机器上能不能走实时这条路（门户视图、高斯模糊都要有）
    static let available: Bool = portalClass != nil && filter("gaussianBlur", [:]) != nil

    /// 照着 source 画的门户视图：不藏原画面、不跟原画面的位置 / 变换 / 透明度（位置由 NavAmbientGlowView 自己摆）。
    /// 属性读回来有一样不对就不用（回 nil）——「藏起原画面」要是开着，整个页面会从屏幕上消失
    static func portal(of source: UIView) -> UIView? {
        guard let c = portalClass,
              let v = c.perform(NSSelectorFromString("new"))?.takeRetainedValue() as? UIView else { return nil }
        v.setValue(false, forKey: "hidesSourceView")
        v.setValue(false, forKey: "matchesPosition")
        v.setValue(false, forKey: "matchesTransform")
        v.setValue(false, forKey: "matchesAlpha")
        if v.responds(to: NSSelectorFromString("setAllowsHitTesting:")) { v.setValue(false, forKey: "allowsHitTesting") }
        v.setValue(source, forKey: "sourceView")
        guard (v.value(forKey: "hidesSourceView") as? Bool) == false,
              (v.value(forKey: "matchesPosition") as? Bool) == false,
              (v.value(forKey: "sourceView") as? UIView) === source else { return nil }
        v.isUserInteractionEnabled = false
        v.accessibilityElementsHidden = true
        return v
    }

    /// 页面那一层：窗口里的标签控制器的视图（每个标签页的内容都在里面；DuoNav 叠在 TabView 外面、不在里面，镜像里不会照出胶囊自己）
    static func source(in window: UIWindow) -> UIView? {
        func find(_ vc: UIViewController?) -> UITabBarController? {
            guard let vc else { return nil }
            if let t = vc as? UITabBarController { return t }
            for c in vc.children { if let t = find(c) { return t } }
            return nil
        }
        return find(window.rootViewController)?.view
    }
}

/// 侧边胶囊的环境反光（用户要求「黄色边缘位置应该反射蓝色区域中的各种主要颜色混合渐变光线」）——取色那条路，
/// 现在只在系统没有门户视图 / 高斯模糊时用（见上面的 NavLive）：
/// 胶囊挨着的那片画面（海报、剧照）不在胶囊正后面——后面是侧边那一列的黑——玻璃自己折射不到，所以自己取色：
/// 把胶囊靠内容那一边外面 64 点宽、整个窗口那么高的一条，用 drawHierarchy 缩成 4 × 64 像素画下来，
/// 每一行取平均 → 从上到下 32 个颜色；颜色提一点饱和、亮度，暗处平滑地不发光。
///
/// 重新设计的管线（用户要求 2026-12-16「会卡 重新设计这个反射管线」）。卡在取样：drawHierarchy 要在主线程把整个窗口画一遍，
/// 一次 3–8 毫秒，以前画面一变一秒取 8–12 次，120 帧的屏一帧只有 8.3 毫秒，滑动时几乎每取一次就掉一帧。现在：
/// · 跟着页面走，不靠取样：找到胶囊旁边那个页面的滚动视图，盯着它的 contentOffset（KVO，每一帧都来），反光层在同一帧里
///   挪同样的距离（NavAmbientGlowView.scrolled）——零延迟，也不用再猜速度；
/// · 取样那一条整个窗口那么高：滑一段还在取过的范围里，接着挪就行；滑得更远，光停在那一条的边上、慢慢淡下去；
/// · 在滑就一次都不取样（主线程全留给滑动）：页面、旁边横着滑的卡片那一排，手指按着、在滑、在减速、0.1 秒内还在动都算；
///   停下来（静止 80 毫秒）取一次，补上滑进来的内容，淡回来；
/// · 静止的页面一秒 2 次看看变没变，4 秒没变过就一秒 1 次；变了（换页、图刚出来）接下来 0.6 秒一秒 4 次，
///   一直在变（预告片在放、骨架屏在闪）超过 1.2 秒就回到一秒 2 次；
/// · 换标签：胶囊里选中的那块在滑，这段时间（0.45 秒）不取样，滑完马上取一次；
/// · 换颜色抗闪烁：新旧两层，新的盖上来淡进、旧的在底下保持到新的盖满（不会中间变暗）；没在滑、变化又不大时和上一次的颜色混一下压噪声。
/// 显示链只用来定时，一秒 10 次左右，每次几乎不花时间。只在胶囊出现、App 在前台时取
@MainActor
@Observable
final class NavAmbient {
    static let shared = NavAmbient()
    /// 还没取过样时，反光层的渐变比胶囊上下各长多少
    static let overhang: CGFloat = 48

    /// 胶囊在窗口里的位置、内容在它哪一边（DuoNavLayer 给）。胶囊挪了：实时那几层重新对位置（不动画，下一次排版就到）
    @ObservationIgnored var capsule: CGRect = .zero {
        didSet { if capsule != oldValue { for g in liveGlows { g.view?.refreshLive() } } }
    }
    @ObservationIgnored var contentLeading = true
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var users = 0
    /// 最新取到的颜色（0…1 的 RGB，32 个）：和下一次取到的比，看画面变没变
    @ObservationIgnored private var target: [SIMD4<Double>] = []
    /// 最近交给反光层的一帧（刚挂上的反光层先摆它）
    @ObservationIgnored private var latest: AmbientFrame?
    /// 正挂着的反光层（弱引用）：走取色那条路的
    @ObservationIgnored private var glows: [WeakGlow] = []
    /// 走实时那条路的反光层（NavLive：渲染服务器每一帧自己照，不用取样）
    @ObservationIgnored private var liveGlows: [WeakGlow] = []
    /// 走实时那条路的有几层（报告问题时带上：0 就是这台机器在用取色）
    var liveCount: Int { liveGlows.filter { $0.view != nil }.count }
    @ObservationIgnored private var lastSample: CFTimeInterval = 0
    /// 画面在变（不是滑动的那种）：这个时刻之前取得勤一点；这一阵变化从什么时候开始（一直在变的不再勤取）
    @ObservationIgnored private var hotUntil: CFTimeInterval = 0
    @ObservationIgnored private var burstFrom: CFTimeInterval = 0
    /// 最近一次画面变了、滑过的时刻（静止久了取得更少）
    @ObservationIgnored private var calmSince: CFTimeInterval = 0
    /// 这个时刻之前不取样（换标签：胶囊里选中的那块在滑）
    @ObservationIgnored private var holdUntil: CFTimeInterval = 0
    /// 一次取样平均花多久（秒；报告问题时带上）
    @ObservationIgnored private var cost: Double = 0.003
    /// 取过几次（报告问题时带上：这台机器上侧边胶囊取色有多贵）
    @ObservationIgnored private(set) var sampleCount = 0
    /// 一次取样平均花多少毫秒（一位小数）
    var sampleCostMs: Double { (cost * 10_000).rounded() / 10 }
    /// 胶囊旁边那个页面的滚动视图、盯着它的 contentOffset
    @ObservationIgnored private weak var scroll: UIScrollView?
    @ObservationIgnored private var watch: NSKeyValueObservation?
    /// 胶囊旁边别的滚动视图（横着滑的卡片那一排、外面翻页的）：它们在滑的时候也不取样
    @ObservationIgnored private var others = NSHashTable<UIScrollView>.weakObjects()
    /// 页面现在滚到哪、最近一次滚动的时刻
    @ObservationIgnored private var offset: CGFloat = 0
    @ObservationIgnored private var lastScrollEvent: CFTimeInterval = 0
    /// 最近一次在滑（手指按着、页面在滑、在减速）的时刻
    @ObservationIgnored private var lastMove: CFTimeInterval = 0

    private static let cols = 4, rows = 64, outStops = 32

    private final class WeakGlow {
        weak var view: NavAmbientGlowView?
        init(_ v: NavAmbientGlowView) { view = v }
    }

    func start() {
        users += 1
        guard link == nil else { return }
        let proxy = NavAmbientTick()
        proxy.owner = self
        let l = CADisplayLink(target: proxy, selector: #selector(NavAmbientTick.tick(_:)))
        // 只用来定时（颜色、跟着页面走都不靠它）：一秒 10 次左右；.common：手指按着滑的时候也走
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 10)
        l.add(to: .main, forMode: .common)
        link = l
        lastSample = 0
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        link?.invalidate()
        link = nil
        watch?.invalidate()
        watch = nil
        scroll = nil
        others.removeAllObjects()
    }

    /// 换了标签：胶囊里选中的那块在滑（主线程在算这段动画），这段时间不取样，滑完马上取一次
    func poke() {
        holdUntil = CACurrentMediaTime() + 0.45
        lastSample = 0
        calmSince = holdUntil
        // 实时那几层：页面那一层一般不换（标签控制器的视图），换了（TabView 重建）就重新找
        for g in liveGlows { g.view?.refreshLive() }
    }

    /// 反光层挂上：先给它最近的一帧（直接摆上），以后取到新的一帧、页面一滚都直接交给它
    fileprivate func attach(_ v: NavAmbientGlowView) {
        glows.removeAll { $0.view == nil || $0.view === v }
        glows.append(WeakGlow(v))
        if let latest { v.show(latest, at: offset, animated: false) }
    }

    fileprivate func detach(_ v: NavAmbientGlowView) {
        glows.removeAll { $0.view == nil || $0.view === v }
    }

    fileprivate func attachLive(_ v: NavAmbientGlowView) {
        liveGlows.removeAll { $0.view == nil || $0.view === v }
        liveGlows.append(WeakGlow(v))
    }

    fileprivate func detachLive(_ v: NavAmbientGlowView) {
        liveGlows.removeAll { $0.view == nil || $0.view === v }
    }

    /// 页面滚了（KVO，滚动的每一帧）：反光层在同一帧里跟着挪
    private func scrolled(_ y: CGFloat) {
        offset = y
        lastScrollEvent = CACurrentMediaTime()
        for g in glows { g.view?.scrolled(to: y) }
    }

    fileprivate func tick(_: CADisplayLink) {
        // 没有走取色那条路的反光层（都在走实时那条路，或者还没挂上）：什么都不做，不截图
        glows.removeAll { $0.view == nil }
        guard !glows.isEmpty else { return }
        let now = CACurrentMediaTime()
        // 交叉淡化中间来的那一帧：淡完了就换上
        for g in glows { g.view?.flush(now) }
        // 在滑：手指按着（滑卡片那一排、拖什么东西）、页面或旁边那一排在滑、在减速、0.1 秒内还滚过——
        // 一次都不取样，主线程全留给滑动（光照样跟着页面走，见 NavAmbientGlowView.follow）
        let busy = { (s: UIScrollView) in s.isTracking || s.isDragging || s.isDecelerating }
        if RunLoop.current.currentMode == RunLoop.Mode.tracking || now - lastScrollEvent < 0.1
            || scroll.map(busy) == true || others.allObjects.contains(where: busy) {
            lastMove = now
            calmSince = now
            return
        }
        if now < holdUntil { return }
        // 刚停下：等 80 毫秒（减速的最后几帧），然后取一次，补上滑进来的内容
        if now - lastMove < 0.08 { return }
        if lastMove > lastSample {
            lastSample = now
            sample(now: now, fade: 0.25)
            return
        }
        // 静止：一秒 2 次看看变没变（4 秒没变过一秒 1 次）；刚变过（换页、图刚出来）一秒 4 次，一直在变的 1.2 秒后不再勤取
        let hot = now < hotUntil && now - burstFrom < 1.2
        let gap: CFTimeInterval = hot ? 0.25 : (now - calmSince > 4 ? 1 : 0.5)
        if now - lastSample >= gap {
            lastSample = now
            sample(now: now, fade: nil)
        }
    }

    /// 取一次样。fade：滑完停下来、换完标签取的这一次，一定换上、淡化多久；nil：静止时看看变没变
    private func sample(now: CFTimeInterval, fade: CFTimeInterval?) {
        guard UIApplication.shared.applicationState == .active, capsule.width > 1,
              let win = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: \.isKeyWindow), !Self.covered(win) else { return }
        // 胶囊靠内容那一边外面 64 点宽、整个窗口那么高
        let w: CGFloat = 64
        let r = CGRect(x: contentLeading ? capsule.minX - 2 - w : capsule.maxX + 2, y: win.bounds.minY,
                       width: w, height: win.bounds.height).intersection(win.bounds)
        guard r.width > 4, r.height > 64 else { return }
        locate(win, strip: r)
        let cols = Self.cols, rows = Self.rows
        let began = CACurrentMediaTime()
        var px = [UInt8](repeating: 0, count: cols * rows * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: cols, height: rows, bitsPerComponent: 8, bytesPerRow: cols * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // UIKit 的坐标是 y 往下：先翻过来，再把这一条缩进 cols × rows
            ctx.translateBy(x: 0, y: CGFloat(rows))
            ctx.scaleBy(x: 1, y: -1)
            ctx.scaleBy(x: CGFloat(cols) / r.width, y: CGFloat(rows) / r.height)
            ctx.translateBy(x: -r.minX, y: -r.minY)
            UIGraphicsPushContext(ctx)
            let done = win.drawHierarchy(in: win.bounds, afterScreenUpdates: false)
            UIGraphicsPopContext()
            return done
        }
        cost = cost * 0.8 + (CACurrentMediaTime() - began) * 0.2
        sampleCount += 1
        guard ok else { return }
        // 每一行取平均（0…1），两行并一个 → 32 个颜色
        var rowsAvg: [SIMD4<Double>] = []
        for y in 0..<rows {
            var acc = SIMD4<Double>(0, 0, 0, 0)
            for x in 0..<cols {
                let i = (y * cols + x) * 4
                acc += SIMD4(Double(px[i]), Double(px[i + 1]), Double(px[i + 2]), 0) / 255
            }
            rowsAvg.append(acc / Double(cols))
        }
        let per = rows / Self.outStops
        var fresh: [SIMD4<Double>] = []
        for k in 0..<Self.outStops {
            var acc = SIMD4<Double>(0, 0, 0, 0)
            for j in 0..<per { acc += rowsAvg[k * per + j] }
            fresh.append(acc / Double(per))
        }
        // 和上一次取到的比：静止时变了（换页、预告片在放）就接下来 0.6 秒取得勤一点
        let first = target.count != fresh.count
        let change: Double = first ? 1 : (zip(target, fresh).map { (a, b) -> Double in
            let d = b - a
            return max(abs(d.x), max(abs(d.y), abs(d.z)))
        }.max() ?? 0)
        if fade == nil, change > 0.012 {
            if now >= hotUntil { burstFrom = now }
            hotUntil = now + 0.6
            calmSince = now
        }
        // 抗闪烁：静止时变化不大（在放的预告片、取样的噪声）：和上一次的颜色混一下（新的 65%）；变化大马上跟上
        if !first, fade == nil, change < 0.08 {
            fresh = zip(target, fresh).map { $0 * 0.35 + $1 * 0.65 }
        }
        target = fresh
        // 静止时颜色差不到 1.5/255 左右：不换（不为看不出来的变化动画）；滑动带来的那几次一定换（位置变了）
        guard first || fade != nil || change > 0.006 else { return }
        let base = scroll?.contentOffset.y
        if let base { offset = base }
        // 跟着页面挪的范围：往上挪到取样那一条的下沿碰到胶囊下沿为止，往下同理
        let up = max(0, capsule.minY - r.minY - 4), down = max(0, r.maxY - capsule.maxY - 4)
        publish(AmbientFrame(colors: fresh.map(Self.glow), top: r.minY - capsule.minY, height: r.height,
                             base: base, range: -down...up,
                             fade: first ? 0.3 : fade ?? (now < hotUntil ? 0.22 : 0.35)))
    }

    /// 胶囊旁边那一片底下的竖着滚的页面：取样时顺便找一次（在那一片对着胶囊中间、上面、下面各点一下，往上找滚动视图：
    /// 第一个能竖着滚的就是页面；别的——横着滑的卡片那一排、外面翻页的——记下来，它们在滑的时候也不取样）。
    /// 换了页面就换着盯，两份渐变都改成按新页面的位置挪
    private func locate(_ win: UIWindow, strip r: CGRect) {
        var found: UIScrollView?
        var seen: [UIScrollView] = []
        for f: CGFloat in [0.5, 0.2, 0.8] {
            var v = win.hitTest(CGPoint(x: r.midX, y: capsule.minY + capsule.height * f), with: nil)
            while let cur = v {
                if let s = cur as? UIScrollView, !seen.contains(where: { $0 === s }) {
                    seen.append(s)
                    if found == nil, s.contentSize.height > s.bounds.height + 1 || s.alwaysBounceVertical { found = s }
                }
                v = cur.superview
            }
        }
        others.removeAllObjects()
        for s in seen where s !== found { others.add(s) }
        guard found !== scroll else { return }
        watch?.invalidate()
        scroll = found
        watch = found?.observe(\.contentOffset, options: [.new]) { sv, _ in
            MainActor.assumeIsolated { NavAmbient.shared.scrolled(sv.contentOffset.y) }
        }
        offset = found?.contentOffset.y ?? 0
        for g in glows { g.view?.rebase(at: offset) }
    }

    /// 新的一帧交给挂着的反光层
    private func publish(_ frame: AmbientFrame) {
        latest = frame
        glows.removeAll { $0.view == nil }
        for g in glows { g.view?.show(frame, at: offset, animated: true) }
    }

    /// 有全屏盖上来的页面（播放器、预告片、刷视频页）已经整个挡住 App：胶囊看不见，不取样。
    /// 以前播放时照样整窗截图（画面一直在变，一秒 12 次，截的还是视频层），播放器跟着卡顿。进出的动画里照常取
    private static func covered(_ win: UIWindow) -> Bool {
        var vc = win.rootViewController?.presentedViewController
        while let p = vc {
            if p.modalPresentationStyle == .fullScreen, !p.isBeingPresented, !p.isBeingDismissed { return true }
            vc = p.presentedViewController
        }
        return false
    }

    /// 一段画面的平均色 → 反光的颜色：饱和度 × 1.35、亮度提一点；暗的地方不发光。
    /// 亮度 0.06 以下不发光、0.36 以上全亮，中间是平滑的 S 形（抗闪烁：噪声在门槛附近不会一亮一灭）
    private static func glow(_ c: SIMD4<Double>) -> CGColor {
        let ui = UIColor(red: c.x, green: c.y, blue: c.z, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let t = min(1, max(0, (b - 0.06) / 0.3))
        let alpha = t * t * (3 - 2 * t)
        return UIColor(hue: h, saturation: min(1, s * 1.35), brightness: min(1, b * 1.25 + 0.1), alpha: alpha * 0.95).cgColor
    }
}

/// 显示链的目标：弱引用 NavAmbient（显示链强引用它的目标）
@MainActor
private final class NavAmbientTick: NSObject {
    weak var owner: NavAmbient?

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.tick(link)
    }
}

/// 别的 iPhone 形态（展开竖拿、普通 iPhone）：横着的那枚 DuoNav 压在页面底下正中（用户要求「更新导航栏和 iPhone Duo 设计一致，
/// 并拥有光线反射」）。同一套：深色的身子、白色的高光边、选中垫一块、线条图标、头像、角标；
/// 反光交给 Liquid Glass 自己：画面就在这枚胶囊后面，玻璃在 GPU 上折射、反射它，不取色、不占主线程。
/// 离底：有 Home 指示条的屏离底 24（比安全区高 10），没有的离底 14。页面底下留出这一截（DuoBottomInset），最后一排滚得上来。
/// 键盘起来时不跟着挪：和系统标签栏一样被键盘盖住
struct DuoBottomNavLayer: View {
    @Binding var tab: AppTab
    var reselect: (AppTab) -> Void

    /// 横着的每格多宽（放得下就 64；窄屏往下压，最小 DuoNav.minPitch）
    static func pitch(width: CGFloat) -> CGFloat {
        let room = width - 2 * 24
        let fit = room / (CGFloat(DuoNav.items.count - 1) + 2 * 36 / 58)
        return min(64, max(DuoNav.minPitch, fit.rounded(.down)))
    }

    /// 胶囊底边离屏幕底多远
    static func bottomGap(safeBottom: CGFloat) -> CGFloat { max(safeBottom - 10, 14) }

    var body: some View {
        GeometryReader { safe in
            let sf = safe.frame(in: .global)
            GeometryReader { full in
                let ff = full.frame(in: .global)
                let bottom = max(0, ff.maxY - sf.maxY)
                let p = Self.pitch(width: full.size.width)
                DuoNav(tab: $tab, reselect: reselect, pitch: p, axis: .horizontal)
                    .position(x: full.size.width / 2,
                              y: full.size.height - Self.bottomGap(safeBottom: bottom) - DuoNav.width / 2)
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea(.keyboard)
    }
}

/// 底下那枚横着的胶囊顶替了系统标签栏：页面底下留出它的高度（56 + 8），最后一排滚得上来、不被胶囊盖住
/// （系统标签栏收起以后页面的安全区只剩 Home 指示条那一截）。只在用它的时候留
struct DuoBottomInset: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if on { Color.clear.frame(height: DuoNav.width + 8).allowsHitTesting(false) }
        }
    }
}

/// 把 DuoNav 摆进侧边那一列：哪边的安全区宽就放哪边（系统说了竖栏在哪边就听系统的；没有像样的一列时贴右缘，按 64 点宽的一条摆），
/// 中线对着那一列的中线（状态栏的中线），离底 18。键盘起来时不跟着挪：和系统标签栏一样被键盘盖住。
/// 那一列矮（折起横拿）时每格往下压：胶囊顶上要给状态栏留出约 200 点。
///
/// 外面一层守着安全区（不算键盘），里面一层铺满整屏；两层在窗口里的框一比，就是四边的安全区
/// （加了 .ignoresSafeArea() 的那一层自己读到的安全区是 0，所以要这样量）
struct DuoNavLayer: View {
    @Binding var tab: AppTab
    /// 系统说的竖栏在哪一边（iOS 27.1 起才有；nil：按安全区哪边宽认）
    var edge: HorizontalEdge? = nil
    var reselect: (AppTab) -> Void

    /// 状态栏（连灵动岛、实时活动）在那一列顶上大约占多高
    private static let statusReserve: CGFloat = 200
    /// 状态栏那一列的中线离屏边多远：真机截图量的是 48.5（时间、电量圈、实时活动都对着它；Netflix 那一列也是 48）。
    /// 用户截图（红线）：以前按侧边安全区的一半摆，真机上那一列安全区是 84、一半是 42，胶囊比状态栏偏外 6 点；
    /// 模拟器上是 97、一半正好 48.5，所以那时候看着是对的。现在至少对着 48.5，那一列更宽时再按它的一半
    static let statusAxis: CGFloat = 48.5

    /// 一列多高时胶囊每格多高、整枚多高、顶在哪（详情页的弧形菜单钮要摆在状态栏和胶囊之间，同一套算法）
    static func capsule(columnHeight H: CGFloat) -> (pitch: CGFloat, height: CGFloat, top: CGFloat) {
        let room = H - DuoNav.margin - statusReserve
        let fit = room / (CGFloat(DuoNav.items.count - 1) + 2 * 36 / 58)
        let pitch = min(DuoNav.pitch, max(DuoNav.minPitch, fit.rounded(.down)))
        let h = DuoNav.height(pitch: pitch)
        return (pitch, h, H - DuoNav.margin - h)
    }

    var body: some View {
        GeometryReader { safe in
            let sf = safe.frame(in: .global)
            GeometryReader { full in
                let ff = full.frame(in: .global)
                let lead = max(0, sf.minX - ff.minX)
                let trail = max(0, ff.maxX - sf.maxX)
                // 折起竖拿：那一列（状态栏那一列）一定在右边。退出横屏播放、转回竖屏的那一阵，主页已经按竖屏排好，
                // 系统却还把那一列的安全区报在左边（用户截图：胶囊跑到左边，几秒后才回右边）——这时不听安全区、也不听系统报的那一边。
                // 量到的右边那一列这时是 0：按 64 点宽摆，中线照样对着 48.5（和转完以后同一个位置，不跳）
                let portraitFolded = DuoLayout.isFolded(window: full.size) && full.size.height > full.size.width
                let onLeading = portraitFolded ? false : (edge.map { $0 == .leading } ?? (lead > trail && lead >= 44))
                let column = onLeading ? lead : trail
                let strip = column >= 44 ? column : 64
                let rail = max(strip / 2, Self.statusAxis)
                let x = onLeading ? rail : full.size.width - rail
                let cap = Self.capsule(columnHeight: full.size.height)
                let pitch = cap.pitch, h = cap.height
                let y = cap.top + h / 2
                DuoNav(tab: $tab, reselect: reselect, pitch: pitch, contentLeading: !onLeading)
                    .position(x: x, y: y)
                    // 环境反光要知道胶囊在窗口里的哪儿、内容在哪一边（NavAmbient 在这一条外面取色）
                    .onChange(of: CGRect(x: ff.minX + x - DuoNav.width / 2, y: ff.minY + y - h / 2, width: DuoNav.width, height: h),
                              initial: true) { _, r in
                        NavAmbient.shared.capsule = r
                        NavAmbient.shared.contentLeading = !onLeading
                    }
                    .onAppear { NavAmbient.shared.start() }
                    .onDisappear { NavAmbient.shared.stop() }
                    // 换标签：选中的那块滑完再取色（滑的时候取会让这段动画掉帧），滑完马上取，不等下一次定时
                    .onChange(of: tab) { _, _ in NavAmbient.shared.poke() }
                    // 记下这条线（DuoRail：刷视频页的关闭钮、页码点也对着它）：列在前缘时记负数，只认后缘的
                    .onChange(of: onLeading ? -rail : rail, initial: true) { _, v in
                        let r: CGFloat? = v > 0 ? v : nil
                        guard DuoRail.shared.fromTrailing != r else { return }
                        DuoRail.shared.fromTrailing = r
                        Perf.log("duo rail \(abs(v)) pt from the \(v > 0 ? "trailing" : "leading") edge (column \(Int(strip)) pt)")
                    }
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea(.keyboard)
    }
}

/// iOS 27.1 起系统直接说竖栏在哪一边（toolbarVerticalEdge；没有竖栏的设备、场合是 nil）：认「侧边一列」最准的一样
@available(iOS 27.1, *)
struct VerticalBarProbe: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    let report: (HorizontalEdge?) -> Void

    var body: some View {
        Color.clear
            .onChange(of: edge, initial: true) { _, e in report(e) }
    }
}
