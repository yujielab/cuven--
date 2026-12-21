import AVFoundation
import SwiftUI
import UIKit

// MARK: - 视差观影的新功能提示
//
// 用户要求 2026-12-17：「提示用户:Cuven Max的全新舒适光学观影已推出！我们为您喜爱的影片添加了纵深感。」
// 截图上画在系统播放器左上那颗立方体按钮（ParallaxPlayer.swift 的 ParallaxPlayerHost）下面：箭头指着按钮，气泡往右展开，
// 盖在画面上、中间那排播放键上面。
// · 和按钮同一种玻璃（iOS 26 Liquid Glass），带一个往上指的尖；从箭头那儿弹出来（减弱动态效果时只淡入）；
// · 算是系统控件的一部分：控件淡出它跟着淡出，再点出控件它跟着回来（透明度每一帧跟着按钮）；
// · 加载画面还盖着、片子第一帧还没出来、半折面板 / 视差那一页开着时不出；
// · 每次播放都提示（用户要求「每次播放或重新播放都提示气泡，除非用户点击不再次提醒」）：打开播放器、换下一集、从头再放
//   都再出一次。点气泡、点立方体按钮、或者这一次一共露出满 8 秒，只收起这一次；点气泡里的「不再提醒」以后都不出（记在本机）。

@Observable
final class ParallaxTipModel {
    var shown = false
    /// 箭头尖在气泡里的横坐标（点）
    var arrowX: CGFloat = 40
    var width: CGFloat = 320
    /// 点气泡：这一次收起
    @ObservationIgnored var onTap: (() -> Void)?
    /// 点「不再提醒」：以后都不出
    @ObservationIgnored var onNever: (() -> Void)?
}

/// 气泡的样子：上面一个圆头的尖、底下圆角矩形，两块合成一个形状（玻璃按这个形状画）
struct ParallaxTipShape: Shape {
    var arrowX: CGFloat
    var arrowHeight: CGFloat
    var arrowWidth: CGFloat = 26
    var radius: CGFloat = 20

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: rect.minY + arrowHeight, width: rect.width, height: max(0, rect.height - arrowHeight))
        let r = min(radius, body.height / 2, body.width / 2)
        let half = arrowWidth / 2
        // 尖不进圆角
        let x = min(max(rect.minX + arrowX, body.minX + r + half), body.maxX - r - half)
        var arrow = Path()
        // 两边贴着上沿出来（切线水平，接缝看不出来），尖是圆的；底边伸进圆角矩形里一点，合起来不留缝
        arrow.move(to: CGPoint(x: x - half, y: body.minY))
        arrow.addCurve(to: CGPoint(x: x, y: rect.minY),
                       control1: CGPoint(x: x - half * 0.45, y: body.minY),
                       control2: CGPoint(x: x - half * 0.32, y: rect.minY))
        arrow.addCurve(to: CGPoint(x: x + half, y: body.minY),
                       control1: CGPoint(x: x + half * 0.32, y: rect.minY),
                       control2: CGPoint(x: x + half * 0.45, y: body.minY))
        arrow.addLine(to: CGPoint(x: x + half, y: body.minY + 3))
        arrow.addLine(to: CGPoint(x: x - half, y: body.minY + 3))
        arrow.closeSubpath()
        return RoundedRectangle(cornerRadius: r, style: .continuous).path(in: body).union(arrow)
    }
}

struct ParallaxTipBubble: View {
    let model: ParallaxTipModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let arrowHeight: CGFloat = 10

    var body: some View {
        let shape = ParallaxTipShape(arrowX: model.arrowX, arrowHeight: Self.arrowHeight)
        // 横着放得下：「不再提醒」在两行字右边（高度和以前一样，不压到中间的播放键）；放不下（竖着、窄屏）：放到字下面
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) {
                texts
                neverButton
            }
            VStack(alignment: .leading, spacing: 9) {
                texts
                neverButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 11 + Self.arrowHeight)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(shape)
        // 画面亮的时候白字也看得清：玻璃压一点暗
        .glassEffect(.regular.tint(.black.opacity(0.22)).interactive(), in: shape)
        .scaleEffect(model.shown || reduceMotion ? 1 : 0.4,
                     anchor: UnitPoint(x: model.arrowX / max(model.width, 1), y: 0))
        .opacity(model.shown ? 1 : 0)
        .onTapGesture { model.onTap?() }
        .accessibilityElement(children: .contain)
        // 跟着「更大字体」变大，但压在播放键上面，最大到 xxxLarge
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: ParallaxFeatureTip.title)
                .font(.subheadline.weight(.semibold))
            Text(verbatim: ParallaxFeatureTip.message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        // 读屏：两句合成一个，点一下收起这一次
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(L("轻点收起提示"))
        .accessibilityAction { model.onTap?() }
    }

    private var neverButton: some View {
        Button {
            model.onNever?()
        } label: {
            Text(L("不再提醒"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.white.opacity(0.18), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityHint(L("以后播放时不再显示此提示"))
    }
}

/// ParallaxPlayerHost 每一帧喂按钮的位置、系统控件的透明度和正在播的那一集；什么时候出、放哪、什么时候收都在这里
@MainActor
final class ParallaxFeatureTip {
    // 用的时候再算：换了界面语言跟着变
    nonisolated static var title: String { L("Cuven Max 的全新舒适光学观影已推出！") }
    nonisolated static var message: String { L("我们为您喜爱的影片添加了纵深感。") }
    /// 点过「不再提醒」。第一版（build 592）露出 8 秒就记成看过、存在 cuven_parallax_tip_seen_v1，那个不再读：
    /// 那时没有「不再提醒」可点，记下的不算用户说不要
    private nonisolated static let neverKey = "cuven_parallax_tip_never_v1"
    /// 这一次播放一共露出这么久就收起（控件淡出的时候不算）；下一次播放再出
    private static let readTime: CFTimeInterval = 8
    /// 控件完全显示出来以后再等这么久才弹（不和控件的淡入、点开播放器的转场抢）
    private static let settleTime: CFTimeInterval = 0.6
    private static let maxWidth: CGFloat = 420

    private let model = ParallaxTipModel()
    private var host: UIHostingController<ParallaxTipBubble>?
    /// 气泡那一层（找系统控件时跳过）
    var view: UIView? { host?.view }
    private var neverAgain = UserDefaults.standard.bool(forKey: ParallaxFeatureTip.neverKey)
    /// 这一次播放（这一集）：换了就重新提示
    private weak var playback: AVPlayerItem?
    /// 这一次播放里已经收起（点了气泡、点了立方体按钮、露出够久）
    private var closedThisPlayback = false
    private var readySince: CFTimeInterval?
    private var lastTick: CFTimeInterval?
    private var visibleTime: CFTimeInterval = 0
    /// 按这个宽度（和这一档字体大小）量过的高度（都不变就不重新量）
    private var measured: (width: CGFloat, size: UIContentSizeCategory, height: CGFloat)?

    /// 每一帧。button：立方体按钮在 vc.view 里的位置；visibility：系统控件这会儿看得见多少（0…1）；
    /// ready：加载画面拿掉了、第一帧出来了、播放器在屏幕上；item：正在播的那一集（换了就是又一次播放）
    func follow(button: CGRect, visibility v: CGFloat, ready: Bool, item: AVPlayerItem?, in vc: UIViewController, now: CFTimeInterval) {
        let dt = lastTick.map { min(max(now - $0, 0), 0.1) } ?? 0
        lastTick = now
        if item !== playback {
            // 换了一集 / 从头再放：上一次的「收起」清掉，这一次再提示（上一次还挂着的气泡先拿掉）
            playback = item
            closedThisPlayback = false
            visibleTime = 0
            readySince = nil
            if let h = host {
                host = nil
                Self.remove(h)
            }
        }
        guard !neverAgain, !closedThisPlayback, item != nil, let root = vc.view else { return }
        guard let h = host else {
            // 还没出：控件完全显示出来、稳住一小会儿再弹
            guard ready, v > 0.98 else {
                readySince = nil
                return
            }
            let since = readySince ?? now
            readySince = since
            if now - since >= Self.settleTime { present(in: vc, button: button) }
            return
        }
        guard place(h, root: root, button: button) else {
            conceal()
            return
        }
        let alpha = ready ? v : 0
        if abs(h.view.alpha - alpha) > 0.01 { h.view.alpha = alpha }
        h.view.isUserInteractionEnabled = alpha > 0.5
        if alpha > 0.5, model.shown {
            visibleTime += dt
            // 旁白开着时多留一会儿：念完两句、摸到「不再提醒」要时间
            let limit = UIAccessibility.isVoiceOverRunning ? Self.readTime * 3 : Self.readTime
            if visibleTime >= limit { close(animated: true) }
        }
    }

    /// 按钮藏起来了（视差那一页、半折面板）、找不到系统控件：先藏起来，回来时接着出
    func conceal() {
        readySince = nil
        lastTick = nil
        if let h = host, h.view.alpha != 0 {
            h.view.alpha = 0
            h.view.isUserInteractionEnabled = false
        }
    }

    /// 收起。forever：点了「不再提醒」，以后都不出（记在本机）；不然只是这一次播放不再出，下一次播放照样提示
    func close(animated: Bool, forever: Bool = false) {
        if forever, !neverAgain {
            neverAgain = true
            UserDefaults.standard.set(true, forKey: Self.neverKey)
        }
        closedThisPlayback = true
        guard let h = host else { return }
        host = nil
        guard animated, h.view.alpha > 0.01 else {
            Self.remove(h)
            return
        }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.2) : .smooth(duration: 0.22)) { model.shown = false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            ParallaxFeatureTip.remove(h)
        }
    }

    /// 系统播放器自己也往 view 里加东西：排版时放回按钮上面
    func bringToFront(in view: UIView) {
        if let v = host?.view, v.superview === view { view.bringSubviewToFront(v) }
    }

    private func present(in vc: UIViewController, button: CGRect) {
        guard let root = vc.view, columns(root: root, button: button) != nil else { return }
        let h = UIHostingController(rootView: ParallaxTipBubble(model: model))
        h.view.backgroundColor = .clear
        // 贴着安全区边上时 SwiftUI 不要自己再往里缩
        h.safeAreaRegions = []
        h.overrideUserInterfaceStyle = .dark
        model.shown = false
        model.onTap = { [weak self] in self?.close(animated: true) }
        model.onNever = { [weak self] in self?.close(animated: true, forever: true) }
        guard place(h, root: root, button: button) else { return }
        vc.addChild(h)
        root.addSubview(h.view)
        h.didMove(toParent: vc)
        host = h
        // 先按「没出」画一帧，下一轮再弹：动画才是从箭头那儿长出来
        Task { @MainActor [weak self] in
            guard let self, self.host === h else { return }
            let reduce = UIAccessibility.isReduceMotionEnabled
            withAnimation(reduce ? .easeOut(duration: 0.25) : .spring(duration: 0.45, bounce: 0.22)) { self.model.shown = true }
            if UIAccessibility.isVoiceOverRunning {
                // 两句连着念。英文的标题不带句末标点，中间的停顿写在英文表里（键「%@%@##tip」）
                UIAccessibility.post(notification: .announcement,
                                     argument: L("\(ParallaxFeatureTip.title)\(ParallaxFeatureTip.message)", "tip"))
            }
        }
    }

    /// 气泡横着放哪、多宽：尖对着按钮中间，气泡往右展开（截图上那样）；右边放不下就整块往左挪、尖跟着按钮不动。
    /// 安全区里横着不到 220 点（太窄）就不出
    private func columns(root: UIView, button: CGRect) -> (x: CGFloat, width: CGFloat)? {
        let safe = root.safeAreaInsets
        let margin: CGFloat = 10
        let minX = root.bounds.minX + safe.left + margin
        let maxX = root.bounds.maxX - safe.right - margin
        guard maxX - minX >= 220 else { return nil }
        let w = min(Self.maxWidth, maxX - minX)
        return (min(max(button.midX - 36, minX), maxX - w), w)
    }

    /// 气泡放在按钮正下方（尖离按钮 5 点）
    private func place(_ h: UIHostingController<ParallaxTipBubble>, root: UIView, button: CGRect) -> Bool {
        guard let c = columns(root: root, button: button) else { return false }
        let x = c.x, w = c.width
        let height: CGFloat
        let size = root.traitCollection.preferredContentSizeCategory
        if let m = measured, m.width == w, m.size == size {
            height = m.height
        } else {
            height = ceil(h.sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude)).height)
            measured = (w, size, height)
        }
        let frame = CGRect(x: x, y: button.maxY + 5, width: w, height: height)
        if h.view.frame != frame { h.view.frame = frame }
        let arrowX = button.midX - x
        if model.arrowX != arrowX { model.arrowX = arrowX }
        if model.width != w { model.width = w }
        return true
    }

    private static func remove(_ h: UIHostingController<ParallaxTipBubble>) {
        h.willMove(toParent: nil)
        h.view.removeFromSuperview()
        h.removeFromParent()
    }
}
