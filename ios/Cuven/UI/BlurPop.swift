import SwiftUI
import UIKit

// MARK: - 侧滑返回：渐进模糊（用户要求 2026-12-21，照用户发来的录屏学）
//
// 退回时，这一页跟着转场一点点糊开、蒙上一层暗：手指拖着时跟着拨，没拖够松手收回来时原路变清楚；
// 左边缘滑、iOS 26 起从屏幕中间往右滑、点返回钮（含 iPhone Duo 侧边那一列的），都一样。
// 导航栈里普通推进去的页面（Route、详情页里推进的演员页、「我的」里的小组件页）挂这个；缩放推进的详情页不挂（照旧缩回那张卡上）。
//
// 第一版（#355）自己接管了导航控制器的代理、在左边缘加了自己的拖动，换成自己的转场（这一页原地不动、上一页从左边淡出来）。
// 用户真机上卡死、不能正常用（2026-12-21「侧滑模糊卡死」）：NavigationStack 底下那个代理 SwiftUI 自己在用（同步路径），
// iOS 26 起系统还有从屏幕中间滑的返回，两头都盯着它，硬接过来不稳。
// 现在什么都不接管：转场、手势全是系统的，只在这一页要被退出去时往这一页上盖一层模糊，挂在系统的转场上一起走
// （transitionCoordinator 的 animate(alongsideTransition:)：拖着时跟着手指拨，收回时一起退回去，走完就拿掉）。
// 出了什么意外，最多是这一次没糊，退回本身不受影响。

extension View {
    /// 导航栈里普通推进去的页面挂它：从这一页退回时，这一页跟着转场渐进糊开。缩放推进的页不要挂（它们缩回那张卡上）
    func blurPopPage() -> some View {
        background { BlurPopProbe() }
    }
}

/// 挂在页面底下的一个空控制器：这一页要被退出去时，在这一页上盖一层跟着转场走的模糊
private struct BlurPopProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ vc: Probe, context: Context) {}

    final class Probe: UIViewController {
        /// 正盖着的那一层：同一次退回只盖一层，转场走完就拿掉
        private weak var veil: UIVisualEffectView?

        override func loadView() {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.accessibilityElementsHidden = true
            view = v
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard animated, veil == nil, let nav = navigationController,
                  let tc = nav.transitionCoordinator ?? transitionCoordinator else { return }
            // 这一页本身：一路往上，找到父控制器就是导航控制器的那一层（导航栈里的一页）
            var p: UIViewController = self
            while let up = p.parent, up !== nav { p = up }
            // 只管「这一页被退出去」：往上推别的页、换标签页、弹窗盖上来都不糊
            guard p.parent === nav, tc.viewController(forKey: .from) === p,
                  p.isMovingFromParent || !nav.viewControllers.contains(p),
                  let page = p.viewIfLoaded else { return }
            let v = UIVisualEffectView(effect: nil)
            v.frame = page.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.isUserInteractionEnabled = false
            page.addSubview(v)
            veil = v
            // 深色的材质：糊开的同时蒙上去偏暗，和 App 的黑底一路
            let queued = tc.animate(alongsideTransition: { _ in
                v.effect = UIBlurEffect(style: .systemThinMaterialDark)
            }, completion: { _ in
                // 退回去了，这一页就走了；收回来了，上面那一段已经原路退回、这一页重新清楚。都把这一层拿掉
                v.removeFromSuperview()
            })
            if !queued { v.removeFromSuperview() }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // 兜底：收回来以后这一页又显示出来了，那一层要是还在（转场的收尾没走到），拿掉
            veil?.removeFromSuperview()
        }
    }
}
