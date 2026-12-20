import SwiftUI
import UIKit
import BorderBeamKit

/// 全局「搜索」页的系统搜索框套上和短剧搜索框同一款 Border beam（用户 2026-12-20「全局搜索框加 Border beam」）。
///
/// 系统搜索框（.searchable：iPhone 在底部的标签栏上、iPhone Duo 折起时在标题下面、iPad 在顶栏）没法从 SwiftUI 包一层，所以
/// 点进去（搜索框拿到焦点）那一刻在窗口里找到正在输入的 UISearchTextField，把光作为它的子视图贴上去：
/// 跟着它一起动——iPhone 上从底部升到键盘上面、出现「取消」时变窄都跟得上；走完一遍（2.3 秒）、淡出以后整层拿掉，平时不跑。
/// 样子照短剧那个（line · ocean，一圈 3.1 秒、对齐到点的那一刻，只走一遍，见 BeamOnce）；
/// 圆角跟着系统搜索框（胶囊）走，不然光会走到框外面。「减弱动态效果」打开时不放（和短剧那个一样）
@MainActor
enum SearchFieldBeam {
    /// 正在走的那一层（走完拿掉）；正在走的时候再点不叠
    private static var host: UIHostingController<FieldBeam>?

    static func play() {
        guard !UIAccessibility.isReduceMotionEnabled, host == nil else { return }
        attempt(0)
    }

    /// 拿到焦点和真的成为第一响应者之间可能差一两帧（iPhone 上底部的搜索框还在往上升）：找不到就过一会儿再找，最多 0.6 秒
    private static func attempt(_ n: Int) {
        if let field = focusedField() {
            attach(to: field)
            return
        }
        guard n < 6 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { attempt(n + 1) }
    }

    private static func focusedField() -> UISearchTextField? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
        // 先找键盘所在的那个窗口
        for w in windows where w.isKeyWindow {
            if let f = find(in: w) { return f }
        }
        for w in windows where !w.isKeyWindow {
            if let f = find(in: w) { return f }
        }
        return nil
    }

    private static func find(in v: UIView) -> UISearchTextField? {
        if let f = v as? UISearchTextField, f.isFirstResponder { return f }
        for s in v.subviews {
            if let f = find(in: s) { return f }
        }
        return nil
    }

    /// 看得见的那个外框：iOS 26 的搜索框是胶囊，玻璃底可能在包着输入框的那一层上。
    /// 从输入框往上看两层：和它差不多大（高最多多 16、宽最多多 80）、圆角接近半高的，就贴在那一层上；都不是就贴在输入框上
    private static func pill(for field: UISearchTextField) -> UIView {
        let fb = field.bounds
        var best: UIView = field
        var v = field.superview
        var hops = 0
        while let s = v, hops < 2 {
            let b = s.bounds
            let capsule = s.layer.cornerRadius >= b.height * 0.4
            if capsule, b.height >= fb.height - 1, b.height <= fb.height + 16, b.width >= fb.width - 1, b.width <= fb.width + 80 {
                best = s
            }
            v = s.superview
            hops += 1
        }
        return best
    }

    private static func attach(to field: UISearchTextField) {
        let target = pill(for: field)
        let b = target.bounds
        guard b.width > 40, b.height > 16 else { return }
        // 胶囊：圆角就是半高（系统给了圆角而且更小就用系统的）
        let corner = target.layer.cornerRadius
        let radius = Double(corner > 1 ? min(corner, b.height / 2) : b.height / 2)
        let h = UIHostingController(rootView: FieldBeam(radius: radius, cycle: BeamOnceClock.alignedCycle(startingAt: Date())))
        h.view.backgroundColor = .clear
        h.view.isUserInteractionEnabled = false
        h.view.accessibilityElementsHidden = true
        // 不让搜索框贴着屏幕底边时的安全区把里面挤小
        h.safeAreaRegions = []
        h.view.frame = b
        h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        target.addSubview(h.view)
        host = h
        // 一遍走完（2.3 秒）+ 淡出（0.5 秒）以后整层拿掉
        DispatchQueue.main.asyncAfter(deadline: .now() + BeamOnceClock.visible + 0.7) {
            guard host === h else { return }
            h.view.removeFromSuperview()
            host = nil
        }
    }
}

/// 贴在系统搜索框上的那一层光：出现就开始走，走完一遍（BeamOnceClock.visible）就关掉
struct FieldBeam: View {
    let radius: Double
    let cycle: Double
    @State private var on = false

    var body: some View {
        BorderBeam(
            size: .line,
            colorVariant: .ocean,
            duration: cycle,
            active: on,
            borderRadius: radius
        ) {
            Color.clear
        }
        .onAppear {
            on = true
            DispatchQueue.main.asyncAfter(deadline: .now() + BeamOnceClock.visible) { on = false }
        }
    }
}
