import SwiftUI
import UIKit

// MARK: - 侧滑返回：渐进模糊（用户要求 2026-12-21，照用户发来的录屏学）
//
// 录屏里的样子：从左边缘往右拖，这一页原地不动，跟着手指一点点糊开、蒙上一层；拖过一段，要回去的那一页从左边滑进来一小段、
// 淡出来，盖在糊开的这一页上面。没拖够就松手，原路退回，这一页重新清楚。
//
// 搬到 Cuven Max：导航栈里普通推进去的页面（Route、详情页里推进的演员页、「我的」里的小组件页）退回时都走这一套：
// 从左边缘往右滑跟着手指走，点返回钮（含 iPhone Duo 侧边那一列的返回钮）自己走完。
// 不动的：缩放推进的详情页照旧缩回那张卡上（系统的缩放转场）；iOS 26 起从屏幕中间往右滑（系统的整屏返回）照旧是系统的推回动画——
// 那个手势只会驱动系统自己的动画，硬接过来可能会一碰就退、松手也收不回。
//
// 做法：NavigationStack 底下是 UINavigationController，它的代理 SwiftUI 自己在用（同步路径），所以不换掉而是包一层（同 PadSidebar.swift）：
// 退回的转场动画只在「退的是挂了 blurPopPage 的页」时给自己的，别的都原样交给 SwiftUI 那个代理。
// 左边缘那一条的拖动是自己的手势（系统的返回手势只会驱动系统的动画）：它先接，系统的返回手势等它没接上再接。

extension View {
    /// 导航栈里普通推进去的页面挂它：从这一页退回时走渐进模糊（BlurPopNav）。缩放推进的页不要挂（它们缩回那张卡上）
    func blurPopPage() -> some View {
        background { BlurPopProbe() }
    }
}

/// 挂在页面底下的一个空控制器：出现时找到自己所在的导航栈，包上代理、装上手势，并记下「这一页退回时走渐进模糊」
private struct BlurPopProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ vc: Probe, context: Context) {}

    final class Probe: UIViewController {
        private weak var coordinator: BlurPopNav?
        private weak var page: UIViewController?

        override func loadView() {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.accessibilityElementsHidden = true
            view = v
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                // 这一页的内容换掉了（不再是挂着它的那种页）：不再记着
                if let page { coordinator?.unmark(page) }
            } else {
                register()
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            register()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            register()
        }

        private func register() {
            guard let nav = navigationController else { return }
            // 这一页本身：一路往上，找到父控制器就是导航控制器的那一层（导航栈里的一页）
            var p: UIViewController = self
            while let up = p.parent, up !== nav { p = up }
            guard p.parent === nav, let c = BlurPopNav.attach(nav) else { return }
            c.mark(p)
            coordinator = c
            page = p
        }
    }
}

/// 一个导航栈的渐进模糊退回：包着 SwiftUI 的代理，管左边缘的拖动
@MainActor
final class BlurPopNav: NSObject, UINavigationControllerDelegate, UIGestureRecognizerDelegate {
    /// 导航控制器 → 它的这一层（导航控制器对代理是弱引用，得有人留着）。键是弱引用：换账户、重建标签页时旧的那一栈跟着走
    private static let held = NSMapTable<UINavigationController, BlurPopNav>.weakToStrongObjects()
    /// 左边缘多宽以内按下去算侧滑返回（系统那一条窄一些：系统接得到的，这里都先接住）
    private static let edge: CGFloat = 28

    private weak var nav: UINavigationController?
    /// SwiftUI 原来的那个代理。弱引用（同 PadSidebarStyle）
    private nonisolated(unsafe) weak var inner: (any UINavigationControllerDelegate)?
    private let pan = UIPanGestureRecognizer()
    /// 退回时走渐进模糊的页（挂了 blurPopPage 的）。弱引用：页面退出去就不在了
    private let pages = NSHashTable<UIViewController>.weakObjects()
    /// 手指正拖着的这一次退回；转场走完（或者没退成）就清掉
    private var driver: BlurPopDriver?

    /// 找到或装上这个导航栈的这一层；SwiftUI 把代理换回它自己的，就再包上
    static func attach(_ nav: UINavigationController) -> BlurPopNav? {
        // 从右往左排的语言里返回是往左滑：不管（App 只有中英文）
        guard nav.view.effectiveUserInterfaceLayoutDirection == .leftToRight else { return nil }
        let me: BlurPopNav
        if let found = held.object(forKey: nav) {
            me = found
        } else {
            me = BlurPopNav(nav)
            held.setObject(me, forKey: nav)
        }
        me.wrap()
        return me
    }

    private init(_ nav: UINavigationController) {
        self.nav = nav
        super.init()
        pan.addTarget(self, action: #selector(drag(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        nav.view.addGestureRecognizer(pan)
    }

    private func wrap() {
        guard let nav, nav.delegate !== self else { return }
        // 先记下里面那个，再挂上去：UIKit 挂代理时就问它接哪些调用（responds(to:) 要按里面那个答）
        inner = nav.delegate
        nav.delegate = self
        Perf.log("blur pop: wrapped " + (inner.map { String(describing: type(of: $0)) } ?? "nil"))
    }

    func mark(_ page: UIViewController) { pages.add(page) }
    func unmark(_ page: UIViewController) { pages.remove(page) }

    // MARK: 导航控制器的代理

    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController,
                              animated: Bool) {
        inner?.navigationController?(navigationController, willShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController,
                              animated: Bool) {
        inner?.navigationController?(navigationController, didShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        // 退的是挂了 blurPopPage 的页：自己的手势拖着，或者点了返回钮（系统的返回手势没在拖）
        if operation == .pop, pages.contains(fromVC), driver != nil || !systemSwiping(navigationController) {
            let animator = BlurPopAnimator(interactive: driver != nil)
            animator.onEnd = { [weak self] in self?.driver = nil }
            return animator
        }
        return inner?.navigationController?(navigationController, animationControllerFor: operation, from: fromVC, to: toVC)
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: any UIViewControllerAnimatedTransitioning)
        -> (any UIViewControllerInteractiveTransitioning)? {
        if let mine = animationController as? BlurPopAnimator { return mine.interactive ? driver : nil }
        return inner?.navigationController?(navigationController, interactionControllerFor: animationController)
    }

    /// 上面没写的（转屏方向这一类）：里面那个接就说接，调用转给它
    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return inner?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let inner, inner.responds(to: aSelector) { return inner }
        return super.forwardingTarget(for: aSelector)
    }

    /// 系统的返回手势正拖着（左边缘那个没让给这里，或者 iOS 26 起从中间滑的那个）：这一次交给系统，它只会驱动自己的动画
    private func systemSwiping(_ nav: UINavigationController) -> Bool {
        let content: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
        return [nav.interactivePopGestureRecognizer, content].contains { g in
            guard let g else { return false }
            return g.state == .began || g.state == .changed || g.state == .ended
        }
    }

    // MARK: 左边缘的拖动

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === pan, driver == nil, let nav, nav.viewControllers.count > 1, nav.transitionCoordinator == nil,
              let top = nav.topViewController, pages.contains(top) else { return false }
        return touch.location(in: nav.view).x <= Self.edge
    }

    /// 往右、横着拖才开始（竖着拖交给滚动）
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let view = pan.view else { return true }
        let v = pan.velocity(in: view)
        return v.x > 0 && v.x > abs(v.y)
    }

    /// 左边缘这一条上：系统的两个返回手势、滚动视图和别的拖动都等这里没接上再动（不然往右一拖，系统的推回动画或者横排滚动抢先）
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let nav else { return false }
        let content: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
        return otherGestureRecognizer === nav.interactivePopGestureRecognizer || otherGestureRecognizer === content
            || otherGestureRecognizer is UIPanGestureRecognizer
    }

    @objc private func drag(_ g: UIPanGestureRecognizer) {
        guard let nav, let view = g.view else { return }
        let width = max(view.bounds.width, 1)
        let progress = min(max(g.translation(in: view).x / width, 0), 1)
        switch g.state {
        case .began:
            // SwiftUI 可能已经把代理换回它自己的了：先包上，不然这一次退回走的是系统的动画、不跟手
            wrap()
            let d = BlurPopDriver()
            driver = d
            if nav.popViewController(animated: true) == nil { driver = nil }
        case .changed:
            driver?.update(progress)
        case .ended:
            let speed = g.velocity(in: view).x
            // 拖过四成、或者往右甩得够快：退回去；不然原路回来
            if speed > 500 || (progress > 0.4 && speed > -200) { driver?.finish() } else { driver?.cancel() }
            settle()
        case .cancelled, .failed:
            driver?.cancel()
            settle()
        default:
            break
        }
    }

    /// 松手以后转场一直没开始（没退成）：过一会儿把这一次丢掉，下一次还能拖
    private func settle() {
        guard let d = driver else { return }
        Task { @MainActor [weak self, weak d] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, let d, self.driver === d, !d.started else { return }
            self.driver = nil
        }
    }
}

/// 手指拖着的这一次退回。UIKit 下一轮排版时才真正开始转场，开始之前手指可能已经动了、甚至松开了：先记着，开始时补上
final class BlurPopDriver: UIPercentDrivenInteractiveTransition {
    private(set) var started = false
    private var pending: CGFloat = 0
    private var outcome: Bool?

    override init() {
        super.init()
        completionCurve = .easeOut
    }

    override func startInteractiveTransition(_ transitionContext: any UIViewControllerContextTransitioning) {
        super.startInteractiveTransition(transitionContext)
        started = true
        if pending > 0 { super.update(pending) }
        if let outcome {
            // 排到下一轮：让 UIKit 先把开始这一步做完
            Task { @MainActor [weak self] in self?.conclude(outcome) }
        }
    }

    override func update(_ percentComplete: CGFloat) {
        if started { super.update(percentComplete) } else { pending = percentComplete }
    }

    override func finish() {
        if started { super.finish() } else { outcome = true }
    }

    override func cancel() {
        if started { super.cancel() } else { outcome = false }
    }

    private func conclude(_ done: Bool) {
        if done { super.finish() } else { super.cancel() }
    }
}

/// 退回的那一段：这一页原地糊开、蒙上一层；要回去的那一页从左边滑进来一小段、淡出来，盖在上面（录屏里先糊、后出来）。
/// 手指拖着时按拖过的比例拨这一段（UIPercentDrivenInteractiveTransition），点返回钮时自己走完。
/// 「减弱动态效果」打开时不滑，只糊开、淡入（DSMotion 的规矩：不位移）
final class BlurPopAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let interactive: Bool
    /// 转场走完（退回去了或者收回来了）
    var onEnd: (() -> Void)?
    private var animator: UIViewPropertyAnimator?

    init(interactive: Bool) {
        self.interactive = interactive
        super.init()
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.3 : 0.45
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: transitionContext).startAnimation()
    }

    func interruptibleAnimator(using transitionContext: any UIViewControllerContextTransitioning) -> any UIViewImplicitlyAnimating {
        if let animator { return animator }
        let ctx = transitionContext
        let container = ctx.containerView
        let made = UIViewPropertyAnimator(duration: transitionDuration(using: ctx),
                                          timingParameters: UICubicTimingParameters(controlPoint1: CGPoint(x: 0.22, y: 0),
                                                                                    controlPoint2: CGPoint(x: 0.12, y: 1)))
        animator = made
        guard let toVC = ctx.viewController(forKey: .to), let toView = ctx.view(forKey: .to) ?? toVC.viewIfLoaded,
              let fromView = ctx.view(forKey: .from) ?? ctx.viewController(forKey: .from)?.viewIfLoaded else {
            // 拿不到两页（不该发生）：什么都不动，照常结束
            made.addAnimations { container.layoutIfNeeded() }
            made.addCompletion { [weak self] _ in
                ctx.completeTransition(!ctx.transitionWasCancelled)
                self?.onEnd?()
            }
            return made
        }

        toView.frame = ctx.finalFrame(for: toVC)
        // 糊开的那一层：盖在这一页上面，效果从没有拨到模糊，半路停住就是半糊。深色的材质：蒙上去偏暗，和 App 的黑底一路
        let veil = UIVisualEffectView(effect: nil)
        veil.frame = container.bounds
        veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        veil.isUserInteractionEnabled = false
        if fromView.superview === container {
            container.insertSubview(veil, aboveSubview: fromView)
        } else {
            container.addSubview(veil)
        }
        // 要回去的那一页在最上面：从左边一小段的地方、全透明开始
        container.addSubview(toView)
        let slide = UIAccessibility.isReduceMotionEnabled ? 0 : min(64, max(32, container.bounds.width * 0.1))
        toView.alpha = 0
        toView.transform = CGAffineTransform(translationX: -slide, y: 0)

        made.addAnimations {
            veil.effect = UIBlurEffect(style: .systemThinMaterialDark)
            // 关键帧的时长写 0：跟着外面这个动画走（拖着时一起按比例拨）
            UIView.animateKeyframes(withDuration: 0, delay: 0, options: [], animations: {
                // 先糊开：走过两成才往回滑、三成才开始出来
                UIView.addKeyframe(withRelativeStartTime: 0.2, relativeDuration: 0.8) { toView.transform = .identity }
                UIView.addKeyframe(withRelativeStartTime: 0.3, relativeDuration: 0.6) { toView.alpha = 1 }
            })
        }
        made.addCompletion { [weak self] _ in
            let done = !ctx.transitionWasCancelled
            veil.removeFromSuperview()
            toView.transform = .identity
            toView.alpha = 1
            // 收回来了：要回去的那一页拿掉（下一次退回时 UIKit 再放进来）
            if !done { toView.removeFromSuperview() }
            ctx.completeTransition(done)
            self?.onEnd?()
        }
        return made
    }
}
