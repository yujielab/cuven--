import SwiftUI
import UIKit

// MARK: - iPad 侧边栏（用户参考图 IMG_4050：Apple TV 的侧边栏）

/// iPad 的侧边栏照 Apple TV 的侧边栏改（用户参考图 IMG_4050）：
/// · 选中那一行是一枚白色胶囊，字和图标是黑的；别的行白字白图标；按下、键盘选到时一层淡白的胶囊；
/// · 字用中等粗细，每一行上下各留 12 点，读起来松一些；
/// · 最上面一行头像 + 名字（PadSidebarHeader，点它去「我的」）。
/// 侧边栏本身还是系统的（iPadOS 26 浮在内容上的那块玻璃、能收成顶上的标签栏、键盘、读屏、指针都照旧），只换每一行的样子。
///
/// 系统侧边栏的代理 SwiftUI 自己也在用（标签的右键菜单之类），所以不换掉它，而是包一层：
/// 「这一行该长什么样」（update）先让 SwiftUI 那个代理改完，再换成上面的颜色；别的调用原样转给它。
/// 常走的几个（行出现 / 消失、要一行、菜单、轻扫、侧边栏收起）写明了转过去，SwiftUI 那个代理不在了也不会崩；
/// 拖放这类少见的经 forwardingTarget 转。SwiftUI 要是把代理换回它自己的，下一次某一页出现、转屏时（TabBarGuard）再包上
@MainActor
final class PadSidebarStyle: NSObject, UITabBarController.Sidebar.Delegate {
    /// SwiftUI 原来的那个代理。弱引用：它多半挂在标签控制器上，强引用会把整个标签控制器留住（换账户重建 TabView 时漏掉一整套页面）
    private nonisolated(unsafe) weak var inner: (any UITabBarController.Sidebar.Delegate)?

    /// 标签控制器 → 包在它侧边栏上的这一层（侧边栏对代理是弱引用，得有人留着）。键是弱引用：iPad 上开几个窗口就有几个标签控制器
    private static let held = NSMapTable<UITabBarController, PadSidebarStyle>.weakToStrongObjects()

    /// 报告问题时带上：包上了没有、里面是谁的代理
    private(set) static var note = "-"

    /// 包上（已经包着就什么也不做）。只在 iPad 上
    static func attach(_ tabs: UITabBarController) {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let sidebar = tabs.sidebar
        if sidebar.delegate is PadSidebarStyle { return }
        let style = PadSidebarStyle()
        // 先记下里面那个，再挂上去：UIKit 挂代理时就问它接哪些调用（responds(to:) 要按里面那个答）
        style.inner = sidebar.delegate
        held.setObject(style, forKey: tabs)
        sidebar.delegate = style
        // 已经在屏幕上的那几行按新的样子重画
        for tab in tabs.tabs { sidebar.reconfigureItem(for: tab) }
        note = "wrapped " + (style.inner.map { String(describing: type(of: $0)) } ?? "nil")
        Perf.log("pad sidebar: \(note)")
    }

    // MARK: 自己接的

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          itemFor request: UITabSidebarItem.Request) -> UITabSidebarItem {
        let item = inner?.tabBarController?(tabBarController, sidebar: sidebar, itemFor: request)
            ?? UITabSidebarItem(request: request)
        Self.style(item)
        return item
    }

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          update item: UITabSidebarItem) {
        inner?.tabBarController?(tabBarController, sidebar: sidebar, update: item)
        Self.style(item)
    }

    // MARK: 原样转给 SwiftUI 那个代理

    func tabBarController(_ tabBarController: UITabBarController, sidebarVisibilityWillChange sidebar: UITabBarController.Sidebar,
                          animator: any UITabBarController.Sidebar.Animating) {
        inner?.tabBarController?(tabBarController, sidebarVisibilityWillChange: sidebar, animator: animator)
    }

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          willBeginDisplaying tab: UITab) {
        inner?.tabBarController?(tabBarController, sidebar: sidebar, willBeginDisplaying: tab)
    }

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          didEndDisplaying tab: UITab) {
        inner?.tabBarController?(tabBarController, sidebar: sidebar, didEndDisplaying: tab)
    }

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          contextMenuConfigurationFor tab: UITab) -> UIContextMenuConfiguration? {
        inner?.tabBarController?(tabBarController, sidebar: sidebar, contextMenuConfigurationFor: tab)
    }

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          leadingSwipeActionsConfigurationFor tab: UITab) -> UISwipeActionsConfiguration? {
        inner?.tabBarController?(tabBarController, sidebar: sidebar, leadingSwipeActionsConfigurationFor: tab)
    }

    func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar,
                          trailingSwipeActionsConfigurationFor tab: UITab) -> UISwipeActionsConfiguration? {
        inner?.tabBarController?(tabBarController, sidebar: sidebar, trailingSwipeActionsConfigurationFor: tab)
    }

    /// 上面没写的（拖放、iOS 27 的「侧边栏能不能用」）：里面那个接就说接，调用转给它
    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return inner?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let inner, inner.responds(to: aSelector) { return inner }
        return super.forwardingTarget(for: aSelector)
    }

    // MARK: 一行的样子

    /// 选中：白胶囊、黑字黑图标；按下 / 键盘选到：淡白胶囊、白字；平时：透明底、白字白图标。
    /// 颜色都写死，不走系统的着色（App 是深色的；以前侧边栏拿全局的白色整条填底、字也是白的，选中那一行看不见字）
    private static func style(_ item: UITabSidebarItem) {
        guard case .tab = item.content else { return }
        let state = item.configurationState
        let selected = state.isSelected
        let lit = !selected && (state.isHighlighted || state.isFocused)
        let ink: UIColor = selected ? .black : .white

        var content = (item.contentConfiguration as? UIListContentConfiguration) ?? item.defaultContentConfiguration()
        content.textProperties.font = UIFontMetrics(forTextStyle: .body)
            .scaledFont(for: .systemFont(ofSize: 17, weight: .medium), compatibleWith: state.traitCollection)
        content.textProperties.adjustsFontForContentSizeCategory = true
        content.textProperties.color = ink
        content.textProperties.colorTransformer = nil
        content.secondaryTextProperties.color = ink.withAlphaComponent(0.6)
        content.secondaryTextProperties.colorTransformer = nil
        content.imageProperties.tintColor = ink
        content.imageProperties.tintColorTransformer = nil
        content.directionalLayoutMargins.top = 12
        content.directionalLayoutMargins.bottom = 12
        item.contentConfiguration = content

        var background = item.defaultBackgroundConfiguration()
        background.backgroundColor = .clear
        background.backgroundColorTransformer = nil
        background.visualEffect = nil
        background.strokeColor = nil
        background.strokeColorTransformer = nil
        // 圆角交给胶囊自己（两头全圆，行高随字号变也一样）；这里不再裁一层
        background.cornerRadius = 0
        background.customView = selected || lit
            ? PadSidebarPill(fill: selected ? .white : UIColor.white.withAlphaComponent(0.14))
            : nil
        item.backgroundConfiguration = background
    }
}

/// 选中 / 按下那一层：两头全圆的胶囊，高度变了圆角跟着变
private final class PadSidebarPill: UIView {
    init(fill: UIColor) {
        super.init(frame: .zero)
        backgroundColor = fill
        isUserInteractionEnabled = false
        layer.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }
}

/// iPad 侧边栏最上面一行：头像 + 名字（用户参考图 IMG_4050：Apple TV 的侧边栏最上面是头像和名字）。点它去「我的」。
/// 下面「我的」那一行照留：侧边栏收成顶上的标签栏时还要从那儿进
struct PadSidebarHeader: View {
    @Binding var tab: AppTab
    let account: AccountStore

    var body: some View {
        let name = account.displayName
        Button {
            tab = .account
        } label: {
            HStack(spacing: 12) {
                AvatarView(size: 32)
                Text(name.isEmpty ? L("我的") : name)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .environment(account)
        .accessibilityLabel(name.isEmpty ? L("我的") : L("我的，\(name)"))
    }
}
