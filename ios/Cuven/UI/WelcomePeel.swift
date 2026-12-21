import SwiftUI
import UIKit

// MARK: - 撕膜仪式（登录以后）
//
// 用户要求：「给所有登录或重新登陆的用户 添加撕膜仪式背景是模糊的主页」。和用户确认下来的细节：
// · 取代原来的葵花光点欢迎页（Welcome.swift 删掉了）。
// · 每次登录成功都出（账号密码、光学配对、退出或会话过期后重新登录）；已经登录着的人装上这一版后第一次打开也出一次。
//   平常打开 App（已登录）不出。-CuvenWelcome YES（UI 测试 / 截图）强制出。
// · 卡片底下不要 HTML 里那条浅紫色纸套：卡片四周留一圈边，透出后面糊着的主页（PeelBackdrop：主页上面盖一层系统的背景模糊）。
// 卡片照 motion-replica.html 的 #welcome（.pass）：圆角卡片，上面问候，中间「Introducing / Cuven Max」、
// 杜比视界 · HDR10+ · 杜比全景声三枚标和三条说明，底下落款和 beta 提示，右上角一个叉。字号、间距跟着卡片自己的宽高走
// （HTML 的容器查询单位）；宽卡片（760 以上：iPad、iPhone Duo 展开）排成三栏。卡片放不下长文案（还要多留 56 点留白）换短文案，
// 短的也放不下就在卡片里滚动，这时只有底边那一条能拉拉条。
// 撕膜（手感照 HTML）：卡片像新手机的保护膜，底边有一条折回来贴在膜上的浅紫色拉条（印着绿圆和箭头）。
// · 往上拉：膜从底边往上揭。折痕是「拉条尖端」和「膜角」连线的中垂线；折痕前面还贴着（正面按折痕裁掉一块），
//   后面揭起来、沿折痕镜像过去露出背面（比正面深一点的灰，正面的字隔着膜淡淡透过来），贴着折痕一道高光，揭得越多投影越大越散。
// · 不管按在卡片哪里，拉的都是那条拉条。膜角挂在一根弹簧上追手指；刚开始粘着（起步斜率约 0.22），拉过 42 点脱开、轻轻一震。
// · 松手时揭开超过膜高度的三成左右、或往上甩得够快，就整张撕掉：顺着拉的方向慢慢揭到底，揭完带着背面离开、淡掉；
//   否则欠阻尼地贴回去，拉条重新折好。点叉：从拉条开始自动慢慢揭掉（2.8 秒）。
// · 揭过一半：后面的主页开始由糊变清（0.7 秒）、轻轻一震；揭完淡完撤掉这一层，接着看要不要问隐私同意。
// 减弱动态效果：不揭，点叉或往上一划，卡片淡出。读屏：卡片上的字照常念，叉叫「关闭」；后面的主页不念。

/// 什么时候出撕膜仪式
enum WelcomePeelGate {
    /// 这台设备看过一次撕膜：给「已经登录着的人装上这一版后第一次打开」用。登录时不看它（每次登录都出）
    static let seenKey = "cuven_peel_seen_v1"

    /// 打开 App 时要不要出：已经登录着、这台设备还没看过；-CuvenWelcome YES 强制出（演示数据默认不出，免得挡住别的测试）
    @MainActor static func showsAtLaunch(_ account: AccountStore) -> Bool {
        if UserDefaults.standard.bool(forKey: "CuvenWelcome") { return true }
        guard !UserDefaults.standard.bool(forKey: seenKey) else { return false }
        return account.loginRequired && account.isLoggedIn
    }

    static func markSeen() {
        UserDefaults.standard.set(true, forKey: seenKey)
    }
}

// MARK: - 后面那层糊

/// 撕膜卡片后面那层糊：系统的背景模糊盖在主页上面，主页上的液态玻璃、视频、Metal 画面一起糊上。
/// 以前用 SwiftUI 的 .blur 糊整个 RootView：用户 iPhone Duo 折起的截图里，侧边那一列导航的液态玻璃胶囊糊不上，
/// 变成一块方的灰块。糊上（0.5 秒）、变清（0.7 秒）都交给 UIKit 动画 effect
struct PeelBackdrop: UIViewRepresentable {
    /// 糊着
    let blurred: Bool
    /// 刚登录：从清楚慢慢糊上（登录层同时淡出）；打开 App 时第一帧就糊着，不闪主页
    let fadeIn: Bool

    private static func blur() -> UIVisualEffect {
        UIBlurEffect(style: .systemUltraThinMaterialDark)
    }

    func makeUIView(context: Context) -> UIVisualEffectView {
        let v = UIVisualEffectView(effect: blurred && !fadeIn ? Self.blur() : nil)
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ v: UIVisualEffectView, context: Context) {
        let want = blurred
        // 等这一层进了窗口再动（刚建出来就动，动画会直接跳到头）
        DispatchQueue.main.async {
            guard (v.effect != nil) != want else { return }
            UIView.animate(withDuration: want ? 0.5 : 0.7, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                v.effect = want ? Self.blur() : nil
            }
        }
    }
}

// MARK: - 这一层

/// 整屏盖在糊着的主页上。onReveal：揭过一半，主页开始变清；onDone：揭完淡完，撤掉这一层
struct WelcomePeelView: View {
    let onReveal: () -> Void
    let onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = PeelMotion()
    @State private var entered = false
    /// 减弱动态时的退场：直接淡出
    @State private var leaving = false
    /// 长、短两套文案各要多高（最小留白时量出来的）
    @State private var need: [PeelCopy: CGFloat] = [:]
    /// 正文在卡片里滚动时滚到哪了（揭起来那块背面上的淡字跟着对齐）
    @State private var scrollY: CGFloat = 0
    /// 手指还按着（被系统收走时没有 onEnded，靠它变回 false 把膜贴回去）
    @GestureState private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let window = geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing
            // 卡片在安全区里，四周留一圈边透出主页（HTML 的 10px，宽窗口 14px）
            let edge: CGFloat = window >= 738 ? 14 : 10
            let size = CGSize(width: max(1, geo.size.width - edge * 2), height: max(1, geo.size.height - 16))
            let m = PeelMetrics(size: size, window: window)
            stage(m, layoutMode(m))
                .background(alignment: .topLeading) { measurers(m) }
                .opacity(entered && !leaving ? 1 : 0)
                .offset(y: entered || reduceMotion ? 0 : size.height * 0.05)
                .blur(radius: entered || reduceMotion ? 0 : 10)
                .offset(x: edge, y: 8)
                .onAppear { motion.setSize(size) }
                .onChange(of: size) { _, s in motion.setSize(s) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("welcome-peel")
        .onChange(of: dragging) { _, now in
            if !now { motion.cancelGrab() }
        }
        .onAppear {
            motion.onReveal = onReveal
            motion.onDone = onDone
            // HTML 的 --enter-*：模糊、略低一点、淡入，1 秒
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.3)) { entered = true }
            } else {
                withAnimation(PeelInk.enter.delay(0.15)) { entered = true }
            }
        }
        .onDisappear { motion.stop() }
    }

    // MARK: 卡片和揭起来的那一块

    @ViewBuilder
    private func stage(_ m: PeelMetrics, _ mode: PeelLayoutMode) -> some View {
        // 显示链还没接上（第一帧）：按静止的样子画（拉条折在底边）
        let point = motion.sized ? motion.point : CGPoint(x: m.size.width / 2, y: m.size.height - PeelTab.height)
        let cut = PeelCut(size: m.size, radius: m.radius, point: point)
        ZStack(alignment: .topLeading) {
            // 还贴着的那一块：正面，按折痕裁掉揭起来的部分
            PeelSheet(m: m, mode: mode, side: .front, scrollY: $scrollY, onClose: close)
                .clipShape(PeelPolygon(points: cut.stuck))
            // 正文在卡片里滚动时，只有底边那一条能拉拉条
            if mode == .scroll {
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: m.size.width, height: m.tabRoom)
                    .offset(y: m.size.height - m.tabRoom)
                    .gesture(peelDrag)
            }
            if let lift = cut.lift {
                ZStack(alignment: .topLeading) {
                    // 揭起来的膜离开卡面：揭得越多投影越大越散
                    PeelShadow(points: lift.mirrored, opacity: 0.16 + 0.16 * Double(lift.up),
                               radius: 3 + 11 * lift.up, dy: 3 + 13 * lift.up)
                    PeelShadow(points: lift.mirrored, opacity: 0.2, radius: 1.5, dy: 1)
                    PeelSheet(m: m, mode: mode, side: .back, scrollY: .constant(scrollY), sheen: lift.sheen, onClose: {})
                        .clipShape(PeelPolygon(points: lift.points))
                        .transformEffect(lift.mirror)
                }
                .opacity(motion.fade)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .frame(width: m.size.width, height: m.size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(peelDrag, including: mode == .scroll ? .subviews : .all)
    }

    /// 拉拉条：手指一动（6 点）就抓住，往哪拉都行；松手看要不要整张撕掉
    private var peelDrag: some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { v in
                guard !reduceMotion else { return }
                motion.pull(v.translation)
            }
            .onEnded { v in
                guard !reduceMotion else {
                    if v.translation.height < -50 { leave() }
                    return
                }
                motion.release(v.translation, velocity: v.velocity)
            }
    }

    private func close() {
        if reduceMotion {
            leave()
        } else {
            motion.toss(button: true)
        }
    }

    /// 减弱动态：不揭，卡片淡出（0.3 秒），主页同时变清
    private func leave() {
        guard !leaving else { return }
        onReveal()
        withAnimation(.easeOut(duration: 0.3)) { leaving = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            onDone()
        }
    }

    // MARK: 长文案、短文案还是滚动

    /// 和 HTML 的 fitPass 一样：长文案放得下、还多出 56 点留白就用长的；否则短的；短的也放不下就在卡片里滚动
    private func layoutMode(_ m: PeelMetrics) -> PeelLayoutMode {
        let long = need[.long] ?? 0
        let short = need[.short] ?? 0
        if long + 56 <= m.room { return .long }
        if short <= m.room { return .short }
        return .scroll
    }

    /// 看不见的两份正文（最小留白），量各自要多高
    private func measurers(_ m: PeelMetrics) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(PeelCopy.allCases, id: \.self) { c in
                PeelBody(copy: c, m: m)
                    .frame(width: m.size.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { g in g.size.height } action: { v in need[c] = v }
            }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 颜色、字、尺寸

private enum PeelInk {
    // 用户要求「改成 Apple 白灰，文字黑色，Cuven Max Apple 蓝」（以前照 HTML 是深色卡片：#161616 底、#f1f1ef 字）
    /// 膜的正面（Apple 白灰 #F5F5F7）、背面（深一点的灰，揭起来时分得出是背面）
    static let face = LoginInk.rgb(0xf5f5f7)
    static let back = LoginInk.rgb(0xe3e3e8)
    /// 字：正文（Apple 的黑 #1D1D1F）、说明、脚注（Apple 的两种灰）
    static let ink = LoginInk.rgb(0x1d1d1f)
    static let quiet = LoginInk.rgb(0x6e6e73)
    static let hush = LoginInk.rgb(0x86868b)
    /// 产品名「Cuven Max」：Apple 蓝
    static let blue = LoginInk.rgb(0x0071e3)
    /// 拉条：浅紫渐变，印着绿圆和浅色箭头
    static let tabTop = LoginInk.rgb(0xe2e0ea)
    static let tabBottom = LoginInk.rgb(0xeeedf4)
    static let tabGreen = LoginInk.rgb(0x3fd55b)
    static let tabArrow = LoginInk.rgb(0xeceaf2)
    /// HTML 的 --enter-*（1 秒，cubic-bezier(.25,.1,.25,1)）
    static let enter = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 1)

    /// HTML 用 Helvetica Neue（500 / 400）；字号按卡片算好了，不再跟动态字体放大（放不下时卡片里能滚）
    static func medium(_ size: CGFloat) -> Font { .custom("HelveticaNeue-Medium", fixedSize: size) }
    static func regular(_ size: CGFloat) -> Font { .custom("HelveticaNeue", fixedSize: size) }
}

/// 尺寸都照 HTML 的 token 算：cqw / cqh 是卡片宽高的 1%，vw 是窗口宽的 1%
private struct PeelMetrics {
    /// 卡片大小
    let size: CGSize
    /// 整个窗口宽
    let window: CGFloat

    /// 宽卡片：三栏（HTML 的 @container pass (min-width:760px)）
    var wide: Bool { size.width >= 760 }

    private func cw(_ p: CGFloat) -> CGFloat { size.width * p / 100 }
    private func ch(_ p: CGFloat) -> CGFloat { size.height * p / 100 }
    private func clamp(_ lo: CGFloat, _ v: CGFloat, _ hi: CGFloat) -> CGFloat { min(hi, max(lo, v)) }

    /// 圆角：--panel-round + 8（clamp(28px, 6vw, 34px) − 18px + 8px）
    var radius: CGFloat { clamp(28, window * 0.06, 34) - 10 }
    var padX: CGFloat { clamp(24, cw(7.5), 72) }
    var padTop: CGFloat { clamp(28, ch(6), 64) }
    var padBottom: CGFloat { clamp(10, ch(2), 20) }
    /// 底边那一条留给拉条（正文到这里为止）
    var tabRoom: CGFloat { 42 }
    /// 三段之间至少留这么多
    var zone: CGFloat { clamp(22, ch(5), 64) }
    var lead: CGFloat { wide ? clamp(18, min(cw(2.1), ch(3.6)), 28) : clamp(16, min(cw(4.6), ch(3.2)), 24) }
    var display: CGFloat { wide ? clamp(52, min(cw(8.4), ch(12)), 120) : clamp(40, min(cw(12.6), ch(8.6)), 96) }
    var text: CGFloat { wide ? clamp(13, min(cw(1.3), ch(2.3)), 16) : clamp(13, min(cw(3.6), ch(2.3)), 16) }
    var meta: CGFloat { wide ? clamp(12, min(cw(1.15), ch(2)), 14) : clamp(12, min(cw(3.3), ch(2.1)), 14) }
    var note: CGFloat { wide ? 12 : clamp(11, min(cw(3), ch(1.9)), 12) }
    var col: CGFloat { clamp(28, cw(4), 64) }
    var formatsTop: CGFloat { clamp(14, ch(2.8), 28) }
    var featsTop: CGFloat { clamp(18, ch(4), 40) }
    var footGap: CGFloat { clamp(10, ch(2.2), 20) }
    var noteTop: CGFloat { clamp(2, ch(0.8), 8) }

    /// 正文那一块的高（卡片减去底边那一条）
    var room: CGFloat { size.height - tabRoom }
    /// 宽卡片一栏多宽
    var colW: CGFloat { max(1, (size.width - padX * 2 - col * 2) / 3) }
}

private enum PeelCopy: CaseIterable, Hashable {
    case long, short
}

private enum PeelLayoutMode: Equatable {
    case long, short, scroll
}

// MARK: - 膜上的排版

/// 像一封印在膜上的信：上面问候，中间宣布，底下落款，全部左对齐；多出来的高度分给三段之间的留白
private struct PeelBody: View {
    let copy: PeelCopy
    let m: PeelMetrics

    var body: some View {
        PeelColumn(gap: m.zone, weights: m.wide ? (1, 0.7) : (1, 1)) {
            greet
            main
            foot
        }
        .padding(EdgeInsets(top: m.padTop, leading: m.padX, bottom: m.padBottom, trailing: m.padX))
        .foregroundStyle(PeelInk.ink)
    }

    private var greet: some View {
        VStack(alignment: .leading, spacing: m.lead * 0.1) {
            Text(verbatim: "Congratulations,")
            Text(verbatim: "your application has been approved.")
        }
        .font(PeelInk.medium(m.lead))
        .tracking(-0.006 * m.lead)
        .lineSpacing(m.lead * 0.1)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: min(m.lead * 22, m.wide ? m.colW * 2 + m.col : .infinity), alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var main: some View {
        if m.wide {
            // 产品名和格式标在左两栏、说明在第三栏，底边对齐
            HStack(alignment: .bottom, spacing: m.col) {
                hero.frame(width: m.colW * 2 + m.col, alignment: .leading)
                feats.frame(width: m.colW, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: m.featsTop) {
                hero
                feats
            }
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "Introducing")
                .font(PeelInk.medium(m.lead))
                .tracking(-0.006 * m.lead)
            // 只有产品名是大字（行高 1，往左探一点点对齐视觉边）
            Text(verbatim: "Cuven Max")
                .font(PeelInk.medium(m.display))
                .tracking(-0.035 * m.display)
                .foregroundStyle(PeelInk.blue)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.vertical, -m.display * 0.09)
                .padding(.leading, -m.display * 0.045)
                .padding(.top, m.display * 0.04)
                .accessibilityAddTraits(.isHeader)
            // 流媒体里常见的那排格式标（白色透明底的图，按模板染成字的颜色），淡一些：画面、画面、声音
            HStack(spacing: m.lead * 1.1) {
                logo("PassDolbyVision", height: m.lead * 1.2, label: "Dolby Vision")
                logo("PassHDR10Plus", height: m.lead * 0.84, label: "HDR10+")
                logo("PassDolbyAtmos", height: m.lead * 1.2, label: "Dolby Atmos")
            }
            .opacity(0.64)
            .padding(.top, m.formatsTop)
        }
    }

    private func logo(_ name: String, height: CGFloat, label: String) -> some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(PeelInk.ink)
            .frame(height: height)
            .accessibilityLabel(label)
    }

    private var feats: some View {
        VStack(alignment: .leading, spacing: m.text * 0.55) {
            ForEach(Array(featLines.enumerated()), id: \.offset) { item in
                Text(item.element)
            }
        }
        .font(PeelInk.regular(m.text))
        .lineSpacing(m.text * 0.45)
        .foregroundStyle(PeelInk.quiet)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: m.text * 25, alignment: .leading)
    }

    private var featLines: [AttributedString] {
        switch copy {
        case .long:
            return [AttributedString(L("提供杜比视界和 HDR10+ 技术打造的生动的 4K 画面，让每一个细节都栩栩如生。")),
                    AttributedString(L("动态空间音频让你沉浸在杜比全景声环绕声中，感觉像是从四面八方传来。")),
                    beta(L("你喜爱的电影或剧集仅需搜索并请求添加*beta就可以开始观看"))]
        case .short:
            return [AttributedString(L("杜比视界与 HDR10+ 的 4K 画面，栩栩如生")),
                    AttributedString(L("杜比全景声空间音频，声音从四面八方传来")),
                    beta(L("搜索并请求添加*beta，即可开始观看"))]
        }
    }

    /// 「*beta」上标（HTML 的 <sup>：0.72 倍字号）。整句一起译（英文里上标落的位置不一样），从句子里的「*beta」那里切开
    private func beta(_ line: String) -> AttributedString {
        let parts = line.components(separatedBy: "*beta")
        guard parts.count == 2 else { return AttributedString(line) }
        var sup = AttributedString("*beta")
        sup[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = PeelInk.regular(m.text * 0.72)
        sup[AttributeScopes.SwiftUIAttributes.BaselineOffsetAttribute.self] = m.text * 0.36
        return AttributedString(parts[0]) + sup + AttributedString(parts[1])
    }

    @ViewBuilder
    private var foot: some View {
        if m.wide {
            // 落款、结语、脚注各占一栏，脚注正好落在说明下面
            HStack(alignment: .top, spacing: m.col) {
                from.frame(width: m.colW, alignment: .leading)
                hope.frame(width: m.colW, alignment: .leading)
                note.frame(width: m.colW, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: m.footGap) {
                from
                hope
                note.padding(.top, m.noteTop)
            }
        }
    }

    private var from: some View {
        VStack(alignment: .leading, spacing: m.meta * 0.26) {
            Text(verbatim: L("来自 HU YUJIE"))
                .font(PeelInk.medium(m.meta))
            Text(verbatim: copy == .long ? "Former Apple User Experience and UI Interaction Designer"
                                         : "Former Apple UX & UI Interaction Designer")
                .font(PeelInk.regular(m.meta))
                .foregroundStyle(PeelInk.quiet)
        }
        .lineSpacing(m.meta * 0.26)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private var hope: some View {
        VStack(alignment: .leading, spacing: m.meta * 0.26) {
            Text(verbatim: L("希望你喜欢"))
                .font(PeelInk.medium(m.meta))
            if copy == .long {
                Text(verbatim: "Please enjoy our carefully designed interface and services.")
                    .font(PeelInk.regular(m.meta))
                    .foregroundStyle(PeelInk.quiet)
            }
        }
        .lineSpacing(m.meta * 0.26)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private var note: some View {
        Text(verbatim: copy == .long
             ? L("*Cuven Max 目前是 beta 版本，可能会遇到播放失败等问题。建议连接无线局域网，以获得最佳体验。")
             : L("*Beta 版可能播放失败，建议连接无线局域网。"))
            .font(PeelInk.regular(m.note))
            .lineSpacing(m.note * 0.41)
            .foregroundStyle(PeelInk.hush)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: m.note * 34, alignment: .leading)
    }
}

/// 三段竖着排：段与段之间至少留 gap，多出来的高度按 weights 分给两段留白（HTML 的 margin-block-start:auto；
/// 宽卡片是 1fr 和 0.7fr）。高度没给定（量高度、在卡片里滚动）时按最小留白排
private struct PeelColumn: Layout {
    var gap: CGFloat
    var weights: (CGFloat, CGFloat)

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? (subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0)
        let need = heights(width, subviews).reduce(0, +) + gap * CGFloat(max(0, subviews.count - 1))
        let given = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? 0
        return CGSize(width: width, height: max(need, given))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let hs = heights(bounds.width, subviews)
        let gaps = max(0, subviews.count - 1)
        let free = max(0, bounds.height - hs.reduce(0, +) - gap * CGFloat(gaps))
        let total = weights.0 + weights.1
        var y = bounds.minY
        for (i, s) in subviews.enumerated() {
            s.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: hs[i]))
            y += hs[i]
            if i < gaps {
                let share: CGFloat = i == 0 ? weights.0 : (i == 1 ? weights.1 : 0)
                y += gap + (total > 0 ? free * share / total : 0)
            }
        }
    }

    private func heights(_ width: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
    }
}

// MARK: - 一面膜（正面 / 背面）

/// 卡片加上挂在底边下面的拉条（摊开画）。正面能点叉、正文能滚；背面是复制品：浅一点的底，字隔着膜淡淡透过来，带折痕高光
private struct PeelSheet: View {
    enum Side { case front, back }

    let m: PeelMetrics
    let mode: PeelLayoutMode
    let side: Side
    @Binding var scrollY: CGFloat
    var sheen: PeelSheen? = nil
    let onClose: () -> Void

    var body: some View {
        let w = m.size.width
        let h = m.size.height
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                side == .front ? PeelInk.face : PeelInk.back
                content
                    .opacity(side == .back ? 0.14 : 1)
                cross
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: m.radius, style: .continuous))
            PeelTab()
                .offset(x: (w - PeelTab.width) / 2, y: h)
            if let sheen {
                // 贴着折痕、落在揭起来那一侧的高光带
                LinearGradient(stops: [.init(color: Color.white.opacity(0.26), location: 0),
                                       .init(color: Color.white.opacity(0.08), location: 0.3),
                                       .init(color: Color.white.opacity(0), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(width: sheen.length * 2, height: sheen.height)
                    .rotationEffect(.radians(sheen.angle), anchor: .top)
                    .offset(x: sheen.origin.x - sheen.length, y: sheen.origin.y)
            }
        }
        .frame(width: w, height: h + PeelTab.height, alignment: .topLeading)
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .long, .short:
            PeelBody(copy: mode == .long ? .long : .short, m: m)
                .frame(width: m.size.width, height: m.room, alignment: .topLeading)
        case .scroll:
            if side == .front {
                ScrollView(.vertical) {
                    PeelBody(copy: .short, m: m)
                        .padding(.bottom, 40)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .onScrollGeometryChange(for: CGFloat.self) { g in
                    g.contentOffset.y + g.contentInsets.top
                } action: { _, y in
                    scrollY = y
                }
                .frame(width: m.size.width, height: m.room)
                .mask { PeelFade(height: m.room) }
            } else {
                PeelBody(copy: .short, m: m)
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(y: -scrollY)
                    .frame(width: m.size.width, height: m.room, alignment: .topLeading)
                    .clipped()
                    .mask { PeelFade(height: m.room) }
            }
        }
    }

    /// 右上角的叉（44 点的点按区域，叉本身 20 点）
    @ViewBuilder
    private var cross: some View {
        let x = m.size.width - (m.padX - 13) - 44
        let y = m.padTop - 13
        if side == .front {
            Button(action: onClose) {
                PeelCrossGlyph()
            }
            .buttonStyle(PeelCloseStyle())
            .hoverEffect(.highlight)
            // 接着键盘的 iPad：按 Esc 和点叉一样
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(L("关闭"))
            .accessibilityIdentifier("peel-close")
            .offset(x: x, y: y)
        } else {
            PeelCrossGlyph()
                .opacity(0.14)
                .offset(x: x, y: y)
        }
    }
}

/// 正文在卡片里滚动时上下边缘渐隐（上 22 点，下 40 点）
private struct PeelFade: View {
    let height: CGFloat

    var body: some View {
        let h = max(height, 63)
        LinearGradient(stops: [.init(color: .clear, location: 0),
                               .init(color: .black, location: 22 / h),
                               .init(color: .black, location: 1 - 40 / h),
                               .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }
}

private struct PeelCrossGlyph: View {
    var body: some View {
        PeelCross()
            .stroke(PeelInk.ink, style: StrokeStyle(lineWidth: 2.2 * 20 / 24, lineCap: .round))
            .frame(width: 20, height: 20)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}

/// SVG：M6 6l12 12M18 6L6 18（24×24 里画的）
private struct PeelCross: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let a = r.width * 0.25
        let b = r.width * 0.75
        p.move(to: CGPoint(x: r.minX + a, y: r.minY + a))
        p.addLine(to: CGPoint(x: r.minX + b, y: r.minY + b))
        p.move(to: CGPoint(x: r.minX + b, y: r.minY + a))
        p.addLine(to: CGPoint(x: r.minX + a, y: r.minY + b))
        return p
    }
}

/// 按下时叉后面一圈淡淡的亮底（HTML 的 hover / focus）
private struct PeelCloseStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Circle().fill(Color.black.opacity(configuration.isPressed ? 0.06 : 0)))
    }
}

/// 拉条：摊开画（挂在膜的底边下面，圆角在下沿，箭头朝下）；静止时沿底边折回来贴在膜上，看到的箭头就朝上
private struct PeelTab: View {
    static let width: CGFloat = 136
    static let height: CGFloat = 34
    static let radius: CGFloat = 18

    var body: some View {
        let shape = UnevenRoundedRectangle(cornerRadii: RectangleCornerRadii(topLeading: 0, bottomLeading: Self.radius,
                                                                             bottomTrailing: Self.radius, topTrailing: 0),
                                           style: .circular)
        ZStack(alignment: .bottom) {
            // 下沿一道 1 点的亮边（HTML 的 inset 0 -1px 0 白 90%）
            shape.fill(Color.white.opacity(0.9))
            shape.fill(LinearGradient(colors: [PeelInk.tabTop, PeelInk.tabBottom], startPoint: .top, endPoint: .bottom))
                .padding(.bottom, 1)
            // 印在拉条上的绿圆和箭头（不是按钮）
            ZStack {
                Circle().fill(PeelInk.tabGreen)
                PeelArrow()
                    .stroke(PeelInk.tabArrow, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 22, height: 22)
            .padding(.bottom, 7)
        }
        .frame(width: Self.width, height: Self.height)
        .accessibilityHidden(true)
    }
}

/// SVG：M11 5.3v11.2M6.6 12.1 11 16.5l4.4-4.4（22×22 里画的，朝下）
private struct PeelArrow: Shape {
    func path(in r: CGRect) -> Path {
        let s = r.width / 22
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * s, y: r.minY + y * s) }
        var p = Path()
        p.move(to: pt(11, 5.3))
        p.addLine(to: pt(11, 16.5))
        p.move(to: pt(6.6, 12.1))
        p.addLine(to: pt(11, 16.5))
        p.addLine(to: pt(15.4, 12.1))
        return p
    }
}

// MARK: - 折痕：把膜切成两块

/// 贴着折痕的高光带（背面坐标里：从折痕中点开始，朝揭起来的那一侧）
private struct PeelSheen {
    let origin: CGPoint
    let length: CGFloat
    let height: CGFloat
    let angle: Double
}

/// 膜的轮廓（卡片 + 挂在底边下面的拉条，摊开画）按折痕切开：折痕前面还贴着；后面揭起来，沿折痕镜像过去
private struct PeelCut {
    struct Lift {
        /// 揭起来那块（摊开时的位置；背面按这个裁，再按 mirror 镜像过去）
        let points: [CGPoint]
        /// 镜像以后的轮廓（画投影）
        let mirrored: [CGPoint]
        let mirror: CGAffineTransform
        let sheen: PeelSheen
        /// 揭开了多少（0…1）：投影、高光跟着变
        let up: CGFloat
    }

    let stuck: [CGPoint]
    let lift: Lift?

    /// point：膜角（拉条尖端摊开时在底边下面 34 点，拉到哪它就在哪）
    init(size: CGSize, radius: CGFloat, point p: CGPoint) {
        let w = size.width
        let h = size.height
        let outline = Self.outline(w: w, h: h, r: radius)
        let a = CGPoint(x: w / 2, y: h + PeelTab.height)
        let dx = p.x - a.x
        let dy = p.y - a.y
        let len = hypot(dx, dy)
        guard len >= 0.5 else {
            stuck = outline
            lift = nil
            return
        }
        // 折痕：a 和 p 连线的中垂线
        let n = CGPoint(x: dx / len, y: dy / len)
        let mid = CGPoint(x: (a.x + p.x) / 2, y: (a.y + p.y) / 2)
        stuck = Self.cut(outline, mid, n, keep: 1)
        let lifted = Self.cut(outline, mid, n, keep: -1)
        guard lifted.count >= 3 else {
            lift = nil
            return
        }
        // 沿折痕的镜像：X' = X − 2((X − M)·n)n
        let c = mid.x * n.x + mid.y * n.y
        let t = CGAffineTransform(a: 1 - 2 * n.x * n.x, b: -2 * n.x * n.y, c: -2 * n.x * n.y, d: 1 - 2 * n.y * n.y,
                                  tx: 2 * c * n.x, ty: 2 * c * n.y)
        let up = min(1, len / 260)
        let sheen = PeelSheen(origin: mid, length: w + h, height: 90 * (0.4 + 0.6 * up), angle: Double(atan2(n.x, -n.y)))
        lift = Lift(points: lifted, mirrored: lifted.map { $0.applying(t) }, mirror: t, sheen: sheen, up: up)
    }

    /// 卡片（四个圆角）加上挂在底边正中的拉条（尖端两个圆角），顺时针
    static func outline(w: CGFloat, h: CGFloat, r: CGFloat) -> [CGPoint] {
        var pts: [CGPoint] = []
        let r = min(r, w / 2, h / 2)
        func arc(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat, _ a0: CGFloat, _ a1: CGFloat) {
            for i in 0...6 {
                let t = a0 + (a1 - a0) * CGFloat(i) / 6
                pts.append(CGPoint(x: cx + radius * cos(t), y: cy + radius * sin(t)))
            }
        }
        arc(r, r, r, .pi, .pi * 1.5)
        arc(w - r, r, r, .pi * 1.5, .pi * 2)
        arc(w - r, h - r, r, 0, .pi / 2)
        let tr = PeelTab.radius
        let right = w / 2 + PeelTab.width / 2
        let left = w / 2 - PeelTab.width / 2
        let tipY = h + PeelTab.height - tr
        pts.append(CGPoint(x: right, y: h))
        arc(right - tr, tipY, tr, 0, .pi / 2)
        arc(left + tr, tipY, tr, .pi / 2, .pi)
        pts.append(CGPoint(x: left, y: h))
        arc(r, h - r, r, .pi / 2, .pi)
        return pts
    }

    /// 多边形和半平面求交：keep = 1 留折痕前面（还贴着），−1 留后面（揭起来）
    static func cut(_ poly: [CGPoint], _ m: CGPoint, _ n: CGPoint, keep: CGFloat) -> [CGPoint] {
        var out: [CGPoint] = []
        func side(_ p: CGPoint) -> CGFloat { ((p.x - m.x) * n.x + (p.y - m.y) * n.y) * keep }
        for i in poly.indices {
            let p = poly[i]
            let q = poly[(i + 1) % poly.count]
            let sp = side(p)
            let sq = side(q)
            if sp >= 0 { out.append(p) }
            if (sp >= 0) != (sq >= 0) {
                let t = sp / (sp - sq)
                out.append(CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t))
            }
        }
        return out
    }
}

private struct PeelPolygon: Shape {
    var points: [CGPoint]

    func path(in _: CGRect) -> Path {
        var p = Path()
        guard points.count >= 3 else { return p }
        p.addLines(points)
        p.closeSubpath()
        return p
    }
}

/// 揭起来那块的投影：在自己的小框里画（框外的部分不会被模糊裁掉），再摆回原处
private struct PeelShadow: View {
    let points: [CGPoint]
    let opacity: Double
    let radius: CGFloat
    let dy: CGFloat

    var body: some View {
        let box = Self.bounds(points).insetBy(dx: -radius * 3, dy: -radius * 3)
        PeelPolygon(points: points.map { CGPoint(x: $0.x - box.minX, y: $0.y - box.minY) })
            .fill(Color.black.opacity(opacity))
            .frame(width: max(1, box.width), height: max(1, box.height))
            .blur(radius: radius)
            .offset(x: box.minX, y: box.minY + dy)
    }

    private static func bounds(_ pts: [CGPoint]) -> CGRect {
        guard let first = pts.first else { return .zero }
        var r = CGRect(origin: first, size: .zero)
        for p in pts.dropFirst() { r = r.union(CGRect(origin: p, size: .zero)) }
        return r
    }
}

// MARK: - 手感：膜角挂在一根弹簧上

/// 膜角不直接跟手指，而是挂在弹簧上追着目标点跑（显示链每帧算，每秒 240 小步），带一点滞后和重量
@MainActor
@Observable
final class PeelMotion {
    /// 膜角现在在哪（卡片坐标）
    private(set) var point: CGPoint = .zero
    /// 揭起来那块的不透明度（整张揭下来以后慢慢淡掉）
    private(set) var fade: Double = 1
    /// 知道卡片多大了（之前按静止的样子画）
    private(set) var sized = false

    /// 揭过一半
    @ObservationIgnored var onReveal: () -> Void = {}
    /// 揭完淡完
    @ObservationIgnored var onDone: () -> Void = {}

    @ObservationIgnored private var size: CGSize = .zero
    @ObservationIgnored private var px: Double = 0
    @ObservationIgnored private var py: Double = 0
    @ObservationIgnored private var vx: Double = 0
    @ObservationIgnored private var vy: Double = 0
    @ObservationIgnored private var tx: Double = 0
    @ObservationIgnored private var ty: Double = 0
    @ObservationIgnored private var spring: (k: Double, c: Double) = PeelMotion.dragSpring
    @ObservationIgnored private var drive: ((CFTimeInterval) -> Void)?
    @ObservationIgnored private var onFrame: (() -> Void)?
    @ObservationIgnored private var onRest: (() -> Void)?
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var last: CFTimeInterval = 0
    @ObservationIgnored private var grabbing = false
    @ObservationIgnored private var freed = false
    @ObservationIgnored private var tossing = false

    /// 粘住的那一段（点）
    private static let adhere = 30.0
    /// 跟手：接近临界阻尼，稍微拖一点
    private static let dragSpring = (k: 260.0, c: 30.0)
    /// 松手贴回：欠阻尼，贴回去时轻轻回弹一下
    private static let backSpring = (k: 150.0, c: 13.0)
    /// 整张撕下：平稳地跟着慢慢推进的目标
    private static let peelSpring = (k: 120.0, c: 21.0)

    /// 拉条尖端（摊开时，底边下面 34 点）
    private var ax: Double { Double(size.width) / 2 }
    private var ay: Double { Double(size.height + PeelTab.height) }
    /// 静止：拉条折回来贴在膜上，尖端在 a 关于底边的镜像处
    private var restY: Double { Double(size.height - PeelTab.height) }

    func setSize(_ s: CGSize) {
        guard s.width > 1, s.height > 1, s != size else { return }
        size = s
        sized = true
        guard !tossing, !grabbing else { return }
        drive = nil
        onFrame = nil
        onRest = nil
        stopLink()
        px = ax
        py = restY
        tx = px
        ty = py
        vx = 0
        vy = 0
        publish()
    }

    /// 手指拉到哪：不管按在哪里，拉的都是那条拉条
    func pull(_ t: CGSize) {
        if !grabbing { grab() }
        guard grabbing else { return }
        let dx = Double(t.width)
        let dy = Double(t.height)
        if !freed && hypot(dx, dy) > Self.adhere * 1.4 {
            freed = true
            Haptics.light()
        }
        let r = Self.resist(dx, dy)
        tx = ax + r.x
        // 往下最多把拉条摊开到快平（再往下折痕会翻到拉条外面去）
        ty = min(restY + r.y, ay - 2)
        run()
    }

    /// 松手：揭开超过膜高度的三成左右、或往上甩得够快，就整张撕掉；否则贴回去
    func release(_ t: CGSize, velocity v: CGSize) {
        guard grabbing else { return }
        grabbing = false
        let mx = Double(size.width) / 2 - ax
        let my = Double(size.height) / 2 - ay
        let ml = max(1, hypot(mx, my))
        let pulled = ((px - ax) * mx + (py - restY) * my) / ml
        // 点每秒 → 点每毫秒（HTML 的阈值按毫秒定）
        let speed = (Double(v.width) * mx + Double(v.height) * my) / ml / 1000
        if pulled > ml * 0.6 || (speed > 0.55 && pulled > 20) {
            toss(t, button: false)
        } else {
            settle()
        }
    }

    /// 手指被系统收走（没有 onEnded）：贴回去
    func cancelGrab() {
        guard grabbing else { return }
        grabbing = false
        settle()
    }

    /// 整张撕掉：顺着拉的方向慢慢揭到底，揭完带着背面离开、淡掉。叉号 2.8 秒，开头像先捏住拉条那样慢慢起步；
    /// 手拉的接着手上的进度匀速往下揭，剩得越多走得越久
    func toss(_ t: CGSize = .zero, button: Bool) {
        guard !tossing, sized else { return }
        tossing = true
        grabbing = false
        let w = Double(size.width)
        let h = Double(size.height)
        let ax = self.ax
        let ay = self.ay
        let mx = w / 2 - ax
        let my = h / 2 - ay
        var ux = Double(t.width)
        var uy = Double(t.height)
        var len = hypot(ux, uy)
        if len < 4 || ux * mx + uy * my <= 0 {
            ux = mx * 0.55
            uy = my
            len = hypot(ux, uy)
        }
        ux /= max(len, 0.001)
        uy /= max(len, 0.001)
        // 折痕走过最远的那个角，整张就都揭起来了；再多拉一段让它离开画面
        let corners: [(Double, Double)] = [(0, 0), (w, 0), (w, h), (0, h)]
        let reach = corners.map { ($0.0 - ax) * ux + ($0.1 - ay) * uy }.max() ?? 0
        let full = max(1, 2 * reach)
        let far = full + 0.6 * max(w, h)
        let along: (Double, Double) -> Double = { x, y in (x - ax) * ux + (y - ay) * uy }
        let s0 = min(full, max(0, along(px, py)))
        let duration = button ? 2.8 : 1.6 + 1.4 * (1 - s0 / full)
        let t0 = CACurrentMediaTime()
        let q = 0.78
        // 前四分之一加速起步，之后匀速
        let ease: (Double) -> Double = { x in x < 0.25 ? x * x / 0.25 * 0.5 : 0.125 + (x - 0.25) / 0.75 * 0.875 }
        let reachAt: (Double) -> Double = { k in
            if k < q { return s0 + (full - s0) * (button ? ease(k / q) : k / q) }
            let e = 1 - (k - q) / (1 - q)
            return full + (far - full) * (1 - e * e)
        }
        var shown = false
        spring = Self.peelSpring
        drive = { [weak self] now in
            guard let self else { return }
            let k = min(1, (now - t0) / duration)
            let s = reachAt(k)
            self.tx = ax + ux * s
            self.ty = ay + uy * s
            if k >= 1 { self.drive = nil }
        }
        onFrame = { [weak self] in
            guard let self else { return }
            let done = along(self.px, self.py)
            // 揭过一半：后面的主页开始由糊变清
            if !shown && done > full * 0.55 {
                shown = true
                Haptics.light()
                self.onReveal()
            }
            self.fade = min(1, max(0, (far - done) / (0.7 * (far - full))))
        }
        onRest = { [weak self] in
            self?.onDone()
        }
        run()
    }

    /// 这一层撤掉了：停下显示链
    func stop() {
        drive = nil
        onFrame = nil
        onRest = nil
        stopLink()
    }

    private func grab() {
        guard !tossing, sized else { return }
        grabbing = true
        freed = false
        // 正在贴回去的时候又抓住：接着当前的位置拉
        drive = nil
        onFrame = nil
        onRest = nil
        spring = Self.dragSpring
        run()
    }

    private func settle() {
        spring = Self.backSpring
        tx = ax
        ty = restY
        run()
    }

    /// 手指位移 → 膜角位移：起步斜率 0.22，越拉越接近 1:1
    private static func resist(_ dx: Double, _ dy: Double) -> (x: Double, y: Double) {
        let d = hypot(dx, dy)
        guard d > 0.01 else { return (0, 0) }
        let r = d - adhere * 0.78 * (1 - exp(-d / adhere))
        return (dx / d * r, dy / d * r)
    }

    private func publish() {
        point = CGPoint(x: px, y: py)
    }

    private func run() {
        guard link == nil else { return }
        let proxy = PeelTick()
        proxy.owner = self
        let l = CADisplayLink(target: proxy, selector: #selector(PeelTick.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        // .common：手指按着的时候也走
        l.add(to: .main, forMode: .common)
        link = l
        last = 0
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    fileprivate func tick() {
        let now = CACurrentMediaTime()
        let dt = last == 0 ? 1.0 / 60 : min(0.05, max(0.0005, now - last))
        last = now
        drive?(now)
        let k = spring.k
        let c = spring.c
        let steps = max(1, Int((dt * 240).rounded(.up)))
        let step = dt / Double(steps)
        for _ in 0..<steps {
            vx += (k * (tx - px) - c * vx) * step
            vy += (k * (ty - py) - c * vy) * step
            px += vx * step
            py += vy * step
        }
        publish()
        onFrame?()
        guard drive == nil, !grabbing, hypot(tx - px, ty - py) < 0.4, hypot(vx, vy) < 6 else { return }
        px = tx
        py = ty
        vx = 0
        vy = 0
        publish()
        stopLink()
        let rest = onRest
        onRest = nil
        onFrame = nil
        rest?()
    }
}

/// 显示链的目标：弱引用 PeelMotion（显示链强引用它的目标）
@MainActor
private final class PeelTick: NSObject {
    weak var owner: PeelMotion?

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.tick()
    }
}
