import AVKit
import SwiftUI
import UIKit

/// 连上支持 Cuvee 协议的服务器时说明一次（用户要求 2026-12-23）：Cuvee 和 Cuven 名字相近，不是同一家；影片和字幕由 Cuven Max 自己处理。
/// 以前靠服务器的名字猜，2026-12-24 起真的问服务器有没有那个入口。别的几句只讲 Cuven 自己
@MainActor
enum ServerNotice {
    private static let key = "cuven.server.notice.3"
    private static var waiting: Task<Void, Never>?

    /// 哪台服务器到什么时候为止不用再问（1970 起的秒）。说过了的一直不用
    private static var quiet: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// 有没有 Cuvee 协议的入口。不登录、只问一次：有的回 400，带着 WebSocket 的版本（不是 WebSocket 的请求都这样回）；没有的是 404。
    /// 连不上是 nil
    nonisolated private static func speaksCuvee(_ s: ExternalServer) async -> Bool? {
        let root = s.base.lowercased().hasSuffix("/emby") ? String(s.base.dropLast(5)) : s.base
        guard let u = URL(string: root + "/cuvee/ws") else { return false }
        let http = ExternalHTTP(server: s, secret: ExternalSecret())
        defer { http.shutdown() }
        guard let (_, res) = try? await http.send(URLRequest(url: u, timeoutInterval: 8), limit: 1 << 16) else { return nil }
        return res.value(forHTTPHeaderField: "Sec-WebSocket-Version") != nil
    }

    /// 打开它的页面时看一眼，每台只说一次；没有那个入口的过三十天再问。added：刚加进来的，说过也再说。
    /// 上面正盖着别的（添加的那一页还没收起来、数据单子开着）：等它走了再说。放着片子就不说了
    static func check(_ id: String, added: Bool = false) {
        guard let s = ExternalStore.shared.server(id), s.kind.isMediaServer, s.kind.joinsCloud, added || Date.now.timeIntervalSince1970 >= (quiet[id] ?? 0) else { return }
        waiting?.cancel()
        waiting = Task {
            // 刚加进来时，数据单子排在前面（ExternalCloud.offer）
            try? await Task.sleep(for: .seconds(added ? 1.6 : 0.5))
            guard !Task.isCancelled, let there = await speaksCuvee(s), !Task.isCancelled else { return }
            guard there else {
                quiet[id] = Date.now.timeIntervalSince1970 + 30 * 86400
                return
            }
            for _ in 0..<240 {
                guard !Task.isCancelled, ExternalStore.shared.server(id) != nil, let top = UIApplication.topViewController(), !(top is AVPlayerViewController), !(top is ServerNoticeHost) else { return }
                if !(top is UIAlertController), !(top is UIHostingController<CloudDataSheet>), !top.isBeingPresented, !top.isBeingDismissed,
                   top.transitionCoordinator == nil, top.viewIfLoaded?.window != nil {
                    quiet[id] = .greatestFiniteMagnitude
                    top.present(ServerNoticeHost(), animated: true)
                    return
                }
                try? await Task.sleep(for: .seconds(0.5))
            }
        }
    }
}

/// iPhone 上从下面升起，高度正好装得下；iPad、展开的 iPhone Duo 上是居中的卡片
final class ServerNoticeHost: UIHostingController<ServerNoticeSheet> {
    /// 状态栏用黑字；顶上已经是红的
    private var inked = false, red = false

    init() {
        super.init(rootView: ServerNoticeSheet())
        rootView = ServerNoticeSheet(opened: { [weak self] in self?.opened() }, turning: { [weak self] in self?.turning() }, close: { [weak self] in self?.dismiss(animated: true) })
        let height = min(760, UIFontMetrics(forTextStyle: .body).scaledValue(for: 680))
        modalPresentationStyle = .formSheet
        modalPresentationCapturesStatusBarAppearance = true
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .clear
        preferredContentSize = CGSize(width: 440, height: height)
        if let sheet = sheetPresentationController {
            sheet.detents = [.custom(identifier: .init("notice")) { min(height, $0.maximumDetentValue) }]
            sheet.prefersGrabberVisible = true
        }
    }

    required init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 折起的 iPhone Duo 右边那一列状态栏压在卡片上：底下是浅的用黑字（白字看不见），是红的用白字。
    /// 别的机型状态栏在卡片外面，照 App 的白字
    override var preferredStatusBarStyle: UIStatusBarStyle { inked ? .darkContent : .lightContent }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let side = view.safeAreaInsets
        ink(!red && side.right > 40 && side.left < 10 && view.convert(view.bounds, to: nil).minY < 80)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        ink(false)
    }

    private func ink(_ now: Bool) {
        guard inked != now else { return }
        inked = now
        UIView.animate(withDuration: 0.2) { self.setNeedsStatusBarAppearanceUpdate() }
    }

    /// 白的那一屏的画面变红了
    private func opened() {
        red = true
        ink(false)
    }

    /// 红的盖上来时，顶上那根小横条跟着没有；盖到顶上时状态栏换成白字
    private func turning() {
        red = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.55))
            self?.ink(false)
        }
        guard let sheet = sheetPresentationController else { return }
        sheet.animateChanges { sheet.prefersGrabberVisible = false }
    }
}

/// 照用户 2026-12-24 发的录屏做的（另一个 App 的「加速」单子，颜色、快慢都从录屏上一帧帧量的）：
/// 白卡片点「继续」→ 三层透的、一层实的箭头从下往上扫，扫过的先变糊再盖成红色 → 白点弹成圆、勾画出来 → 标题、说明、明细、按钮一样一样浮上来
struct ServerNoticeSheet: View {
    var opened: () -> Void = {}
    var turning: () -> Void = {}
    var close: () -> Void = {}

    /// 白的那一屏进场了；点了「继续」
    @State private var shown = false
    /// 画面底下说到第几句了
    @State private var beat = 0
    @State private var turned = false
    @ScaledMetric(relativeTo: .title3) private var badge: CGFloat = 52
    @ScaledMetric(relativeTo: .callout) private var tick: CGFloat = 13
    /// 清单一行至少多高；有地方就松到 1.26 倍（折起的 iPhone Duo 上约 45，手机上 48）
    @ScaledMetric(relativeTo: .callout) private var row: CGFloat = 38
    /// 卡片宽（iPhone Duo、iPad）的时候清单多宽
    @ScaledMetric(relativeTo: .callout) private var list: CGFloat = 320
    @State private var wide = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    fileprivate static let red = Color(red: 0.984, green: 0.216, blue: 0.047), deep = Color(red: 0.863, green: 0.188, blue: 0.031)
    private static let flood = LinearGradient(stops: [.init(color: red, location: 0), .init(color: red, location: 0.6), .init(color: deep, location: 1)], startPoint: .top, endPoint: .bottom)
    fileprivate static let ink = Color(red: 0.114, green: 0.114, blue: 0.122), mist = Color(red: 0.961, green: 0.961, blue: 0.969), gray = Color(red: 0.431, green: 0.431, blue: 0.451)

    /// 透的那几层、实的那一层各怎么走
    private static let veil = Animation.timingCurve(0.7, 0.1, 0.5, 0.8, duration: 0.78)
    private static let cover = Animation.timingCurve(0.4, 0.6, 0.2, 0.9, duration: 0.84).delay(0.33)

    var body: some View {
        ZStack {
            first
                .background { Color.white.ignoresSafeArea() }
                .disabled(turned)
                .allowsHitTesting(!turned)
                .accessibilityHidden(turned)
            if reduceMotion {
                Self.flood.ignoresSafeArea()
                    .opacity(turned ? 1 : 0)
                    .animation(.easeInOut(duration: 0.25), value: turned)
                    .allowsHitTesting(false)
            } else {
                sweep.disabled(true).allowsHitTesting(false).accessibilityHidden(true)
            }
            second
                .disabled(!turned)
                .allowsHitTesting(turned)
                .accessibilityHidden(!turned)
        }
        // 折起的 iPhone Duo 右边那一列（状态栏）占着安全区，卡片却铺满：照卡片的宽居中（用户反馈 2026-12-24，build 1042）。
        // 那一列只到 166 点高，下面的字和钮碰不到它。
        // 里面有东西比安全区还宽时，这一层不许跟着变宽：一变宽就铺不到边上，整屏往左歪（用户反馈，build 1054）
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .ignoresSafeArea(edges: .horizontal)
        .environment(\.colorScheme, .light)
        // 白的进场：镜头拉开，红底露到右上角了告诉外面一声；句点落定的那一下轻轻一震
        .task {
            shown = true
            guard !reduceMotion else {
                beat = 3
                return opened()
            }
            for (wait, step) in [(0.3, 1), (1.1, 2), (0.3, 0), (0.8, 3), (0.1, 4)] {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                switch step {
                case 0: opened()
                case 4: if !turned { Haptics.light() }
                default: beat = step
                }
            }
        }
        // 勾画出来的那一下震一下；半路关掉的不震
        .task(id: turned) {
            guard turned else { return }
            try? await Task.sleep(for: .seconds(reduceMotion ? 0.1 : 1.45))
            guard !Task.isCancelled else { return }
            Haptics.success()
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }

    // MARK: 扫过去

    private var sweep: some View {
        ZStack {
            first
                .background { Color.white.ignoresSafeArea() }
                .blur(radius: 9)
                .mask { layer(Color.black, 0) }
            layer(Self.red.opacity(0.24), 0)
            layer(Self.red.opacity(0.1), 0.08)
            layer(Self.red.opacity(0.1), 0.16)
            ServerNoticeWave(rise: turned ? 1 : 0)
                .fill(Self.flood)
                .animation(Self.cover, value: turned)
                .ignoresSafeArea()
        }
    }

    private func layer(_ c: Color, _ delay: Double) -> some View {
        ServerNoticeWave(rise: turned ? 1 : 0)
            .fill(c)
            .animation(Self.veil.delay(delay), value: turned)
            .ignoresSafeArea()
    }

    /// 一样一样浮上来
    private func reveal<V: View>(_ v: V, _ delay: Double) -> some View {
        v.opacity(turned ? 1 : 0)
            .offset(y: turned || reduceMotion ? 0 : 8)
            .blur(radius: turned || reduceMotion ? 0 : 6)
            .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeOut(duration: 0.38).delay(delay), value: turned)
    }

    // MARK: 两屏

    /// 白的：认出来的是什么、和 Cuven 是两家。照用户 2026-12-24 的第二段录屏（另一个 App 的「已核实」单子）摆：
    /// 一整块画面铺到卡片最顶上、一段左对齐的话、一颗黑按钮、一行小字按钮
    private var first: some View {
        let scene = ServerNoticeZoom(out: shown || reduceMotion ? 1 : 0, title: L("检测到 Cuvee 协议"))
            .animation(.timingCurve(0.62, 0, 0.2, 1, duration: 1.45).delay(1.3), value: shown)
        // 下沿是中间稍稍垂下来的一道弧，糊开了褪成白（用户要求 2026-12-24「曲线模糊边界」「轻微弧度」）：清楚的先淡掉，露出糊的那一层
        let picture = ZStack {
            scene
                .blur(radius: 16, opaque: true)
                .scaleEffect(x: 1.08)
                .mask { ServerNoticeBowl(side: 0.75, low: 0.84).blur(radius: 20) }
            scene
                .mask { ServerNoticeBowl(side: 0.64, low: 0.72).blur(radius: 10) }
        }
        .clipped()
        .accessibilityElement()
        .accessibilityLabel(L("检测到 Cuvee 协议"))
        .accessibilityAddTraits(.isHeader)
        // 跟着镜头换的三句话：前一句糊着退场，后一句从模糊里浮出来（用户要求 2026-12-24）
        let words = ZStack(alignment: .top) {
            line(1, L("乍看之下，它很大。")).accessibilityHidden(true)
            line(2, L("不妨退后一步。")).accessibilityHidden(true)
            VStack(spacing: 0) {
                line(3, L("一字之差，天壤之别。"))
                // 说对方的只有这一句，是事实：它那条 WebSocket 传登录、首页、详情这些，不传视频（他们公开的安装包里看得到）
                enter(3, ServerNoticeBlock(text: L("Cuvee 协议用 WebSocket 传信息。Cuven Max 专为 Apple 设备原生打造，采用先进的 Apple 原生技术栈，以高标准的 HLS 传输视频，直通系统播放器，实现原生解码与色彩呈现。")).foregroundStyle(Self.gray), delay: 0.14)
                    .padding(.top, 22)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 460)
        // 画面底下那四十点已经褪成白的了，字叠上去；到红的、到按钮都留足（用户要求 2026-12-24「保持充足留白」）
        .padding(EdgeInsets(top: -28, leading: 24, bottom: 0, trailing: 24))
        let foot = VStack(spacing: 0) {
            button(L("继续"), .white, Self.ink) {
                guard !turned else { return }
                Haptics.light()
                turning()
                turned = true
            }
            .accessibilityIdentifier("server-notice-next")
            Button(action: close) {
                Text(L("关闭"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Self.ink)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.97))
        }
        .frame(maxWidth: 460)
        .padding(EdgeInsets(top: 48, leading: 24, bottom: 6, trailing: 24))
        // 画面占掉剩下的高；字调得很大、装不下时上面能滚
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                picture.frame(minHeight: 300, idealHeight: 300, maxHeight: .infinity)
                words
                foot
            }
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        picture.frame(height: 300)
                        words
                    }
                }
                .scrollIndicators(.hidden)
                foot
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 第几句。最后一句从画面的红里出来，慢慢沉成黑的
    private func line(_ n: Int, _ t: String) -> some View {
        enter(n, Text(t)
            .font(.title2.bold())
            .multilineTextAlignment(.center)
            .foregroundStyle(n == 3 && beat < 3 ? Self.red : Self.ink)
            .animation(.easeInOut(duration: 0.75), value: beat))
    }

    /// 没轮到的糊在下面一点，说过的糊着往上退
    private func enter<V: View>(_ n: Int, _ v: V, delay: Double = 0) -> some View {
        v.blur(radius: beat == n || reduceMotion ? 0 : 10)
            .opacity(beat == n ? 1 : 0)
            .offset(y: beat == n || reduceMotion ? 0 : beat < n ? 8 : -8)
            .animation(.easeInOut(duration: 0.42).delay(beat == n ? delay : 0), value: beat)
    }

    /// 在这边用得上的（清单是用户定的，2026-12-24）：一行一项，只用细线隔开。
    /// 七行写得一样长（用户要求「扩展文字让他们长度一致」）：中文都是十三个字的宽，带英文的差一点点，用字距匀到最长的那行；差得多的（别的语言）不硬撑
    private var features: some View {
        let all = [L("Cuven Max 原生解码播放引擎"), L("经过反复深度训练的神经网络"), L("字幕自动清洗与乱码修复技术"), L("Apple 原生广色域与色准管理"),
                   L("Apple 原生多声道与音频校准"), L("Cloud 云端多设备同步与扩展"), L("以及全部已经推出的扩展功能")]
        let font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .systemFont(ofSize: 16, weight: .semibold))
        let widths = all.map { NSAttributedString(string: $0, attributes: [.font: font]).size().width }
        let widest = widths.max() ?? 0
        return VStack(spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.offset) { i, name in
                let at = 1.62 + Double(i) * 0.06, short = widest - widths[i]
                feature(name, Font(font), short < widest * 0.1 ? short / CGFloat(max(1, name.count - 1)) : 0, at)
                    .overlay(alignment: .top) {
                        if i > 0 { rule(at) }
                    }
            }
        }
    }

    private func feature(_ name: String, _ font: Font, _ extra: CGFloat, _ at: Double) -> some View {
        reveal(HStack(spacing: 12) {
            Text(name)
                .font(font)
                .tracking(extra)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            ServerNoticeTick()
                .trim(from: 0, to: turned ? 1 : 0)
                .stroke(.white, style: StrokeStyle(lineWidth: tick * 0.15, lineCap: .round, lineJoin: .round))
                .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeOut(duration: 0.26).delay(at + 0.16), value: turned)
                .frame(width: tick, height: tick * 0.78)
                // 笔画有粗细：收进来半笔，右边才和细线齐
                .padding(.trailing, tick * 0.075)
                .accessibilityHidden(true)
        }
        .frame(minHeight: row, idealHeight: row, maxHeight: row * 1.26)
        .accessibilityElement(children: .combine)
        .accessibilityValue(L("支持")), at)
    }

    /// 细线从左往右划出来
    private func rule(_ at: Double) -> some View {
        Rectangle()
            .fill(.white.opacity(0.3))
            .frame(height: 1 / max(1, displayScale))
            .scaleEffect(x: turned || reduceMotion ? 1 : 0, anchor: .leading)
            .opacity(turned ? 1 : 0)
            .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeOut(duration: 0.55).delay(at), value: turned)
    }

    /// 红的：在这边怎么放
    private var second: some View {
        page {
            Circle().fill(.white)
                .overlay {
                    ServerNoticeCheck()
                        .trim(from: 0, to: turned ? 1 : 0)
                        .stroke(Self.red, style: StrokeStyle(lineWidth: badge * 0.066, lineCap: .round, lineJoin: .round))
                        .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeInOut(duration: 0.32).delay(1.43), value: turned)
                }
                .frame(width: badge, height: badge)
                .scaleEffect(turned || reduceMotion ? 1 : 0.2)
                .animation(.spring(response: 0.34, dampingFraction: 0.55).delay(1.08), value: turned)
                .opacity(turned ? 1 : 0)
                .animation(.easeOut(duration: reduceMotion ? 0.25 : 0.1).delay(reduceMotion ? 0 : 1.08), value: turned)
                .accessibilityHidden(true)
            reveal(title(L("由 Cuven Max 播放"), .white), 1.43)
            reveal(Text(L("以呈现正确的色彩和声音"))
                .font(.callout)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.top, 7), 1.53)
            features
                // 卡片宽的时候两边收进来，和白的那一屏的说明一样宽（用户要求「duo上设置左右边距」）；手机上和按钮对齐
                .frame(maxWidth: wide ? list : .infinity)
                .padding(.top, 24)
        } button: {
            // 和白的那一屏最下面一样的两格：「好」在「继续」的位置，这一句在「关闭」的位置。
            // 翻过去按钮不跳，上面的地方全留给清单（用户要求「调开行距和其他间距…保持充足留白」）
            VStack(spacing: 0) {
                reveal(button(L("好"), Self.deep, .white, close).accessibilityIdentifier("server-notice-done"), 2.2)
                reveal(Text(L("版本可以被复现，迭代的历史无法被复制。"))
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.88))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 48), 2.3)
            }
        }
    }

    // MARK: 一块一块

    /// 按钮在最下面，别的从上往下排；字调得很大、装不下时上面那些能滚
    private func page<C: View, B: View>(@ViewBuilder _ content: () -> C, @ViewBuilder button: () -> B) -> some View {
        let c = VStack(spacing: 0, content: content).frame(maxWidth: .infinity), b = button()
        return ViewThatFits(in: .vertical) {
            // 清单先往松里排，剩下的留白
            VStack(spacing: 0) { c.layoutPriority(1); Spacer(minLength: 22); b }
            VStack(spacing: 0) { ScrollView { c }.scrollIndicators(.hidden); b.padding(.top, 12) }
        }
        .padding(.horizontal, 24)
        .padding(.top, 40)
        .padding(.bottom, 6)
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width > 430 } action: { wide = $0 }
    }

    private func title(_ t: String, _ c: Color) -> some View {
        Text(t)
            .font(.title.bold())
            .foregroundStyle(c)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 18)
    }

    private func button(_ t: String, _ ink: Color, _ fill: Color, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(t)
                .font(.body.weight(.semibold))
                .foregroundStyle(ink)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle(scale: 0.97))
        .keyboardShortcut(.defaultAction)
    }
}

/// 箭头形的一层：rise 0 在底下看不见，1 盖满（两边比尖角低一截）
private struct ServerNoticeWave: Shape {
    var rise: CGFloat
    var animatableData: CGFloat { get { rise } set { rise = newValue } }

    func path(in r: CGRect) -> Path {
        let drop = r.width * 0.1, tip = r.maxY - (r.height + drop) * rise
        return Path { p in
            guard rise > 0 else { return }
            p.move(to: CGPoint(x: r.midX, y: tip))
            p.addLine(to: CGPoint(x: r.maxX, y: tip + drop))
            p.addLine(to: CGPoint(x: r.maxX, y: max(r.maxY, tip + drop)))
            p.addLine(to: CGPoint(x: r.minX, y: max(r.maxY, tip + drop)))
            p.addLine(to: CGPoint(x: r.minX, y: tip + drop))
            p.closeSubpath()
        }
    }
}

/// 一段话排成左右都齐的一块（用户挑的样子，2026-12-24）：行数不变，先收到最窄，再把每行的字距匀开、撑到一样宽
private struct ServerNoticeBlock: View {
    let text: String
    /// 最多排多宽。再宽的屏也不超过 320：行短一些好读，折起的 iPhone Duo 和 iPhone 上断的行也一样
    private static let widest: CGFloat = 320
    @State private var room: CGFloat = 320
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct Line {
        let text: String
        /// 每个字后面多加多少
        let extra: CGFloat
        /// 太短了，撑开会散：居中放着
        let loose: Bool
    }

    var body: some View {
        VStack(spacing: 9) {
            if dynamicTypeSize.isAccessibilitySize {
                Text(text).font(.subheadline).multilineTextAlignment(.center)
            } else {
                let font = UIFont.preferredFont(forTextStyle: .subheadline)
                let block = Self.cut(text, font, room)
                ForEach(Array(block.lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line.text)
                        .font(Font(font))
                        .tracking(line.extra)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(width: block.width, alignment: line.loose ? .center : .leading)
                }
            }
        }
        // 最窄写 0：量到的是外面给的宽，不是里面撑出来的
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = min($0, Self.widest) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private static func cut(_ text: String, _ font: UIFont, _ room: CGFloat) -> (lines: [Line], width: CGFloat) {
        let s = text as NSString, setter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]) as CFAttributedString)
        func breaks(_ width: CGFloat) -> [NSRange] {
            var out: [NSRange] = [], at = 0
            while at < s.length {
                let n = max(1, CTTypesetterSuggestLineBreak(setter, at, Double(width)))
                out.append(NSRange(location: at, length: n))
                at += n
            }
            return out
        }
        let count = breaks(room).count
        var low = room / 2, high = room
        while high - low > 0.5 {
            let middle = (low + high) / 2
            if breaks(middle).count > count { low = middle } else { high = middle }
        }
        let width = high.rounded(.up)
        let lines = breaks(width).map { r -> Line in
            let t = s.substring(with: r).trimmingCharacters(in: .whitespaces)
            let own = NSAttributedString(string: t, attributes: [.font: font]).size().width
            // 行尾的逗号、句号右半边是空的：让它探出去半个字，看着才齐
            let goal = width + ("，。、".contains(t.last ?? " ") ? font.pointSize * 0.42 : 0)
            let extra = max(0, goal - own) / CGFloat(max(1, t.count - 1)), loose = extra > font.pointSize * 0.16
            return Line(text: t, extra: loose ? 0 : extra, loose: loose)
        }
        return (lines, width)
    }
}

/// 镜头往后拉（用户要求 2026-12-24）：满屏的「Cuvee」越来越小，拉到头才看出来，它在「Cuven.」末尾那个句点里。
/// out：0 只看见「Cuvee」，1 拉到头。字是按轮廓画的：放大几十倍也是清楚的，不糊
private struct ServerNoticeZoom: View, Animatable {
    var out: CGFloat
    let title: String
    var animatableData: CGFloat { get { out } set { out = newValue } }

    private static let ours = Outline("Cuven"), theirs = Outline("Cuvee")

    var body: some View {
        Canvas { g, box in
            guard box.width > 40, box.height > 80 else { return }
            // 拉到头时的样子：按重心横着居中：句点很轻，只算它两成的宽（整个算进去，字看着偏左，用户反馈 2026-12-24）；上面有标题，底下一截要褪成白，字放在中间那块里
            let size = min(120, box.width * 0.25), width = Self.ours.width * size, r = size * 0.088, gap = size * 0.05
            let middle = (box.height * 0.7 + 44) / 2, left = box.width / 2 - Self.ours.middle * size - (gap + r * 2) * 0.18, base = middle + size * 0.36
            let end = CGPoint(x: left + width + gap + r, y: base - r), start = CGPoint(x: box.width / 2, y: middle)
            // 开头句点要大到盖满整块画面：放大这么多倍，绕着 pivot 缩回来
            let most = hypot(box.width / 2, max(middle, box.height - middle)) * 1.06 / r, k = pow(most, 1 - out)
            let pivot = CGPoint(x: (most * end.x - start.x) / (most - 1), y: (most * end.y - start.y) / (most - 1))
            func at(_ p: CGPoint) -> CGPoint { CGPoint(x: pivot.x + k * (p.x - pivot.x), y: pivot.y + k * (p.y - pivot.y)) }
            func word(_ o: Outline, _ size: CGFloat, _ p: CGPoint) -> Path { o.path.applying(CGAffineTransform(a: size, b: 0, c: 0, d: size, tx: p.x, ty: p.y)) }
            // 标题落在什么上面就用什么颜色：红底上白的，白字、句点上黑的
            func name(_ g: GraphicsContext, _ c: Color) {
                let t = g.resolve(Text(title).font(.headline).foregroundStyle(c)), s = t.measure(in: CGSize(width: box.width - 48, height: 60))
                g.draw(t, in: CGRect(x: (box.width - s.width) / 2, y: 26, width: s.width, height: s.height))
            }

            g.fill(Path(CGRect(origin: .zero, size: box)), with: .color(ServerNoticeSheet.red))
            name(g, .white)
            let big = word(Self.ours, size * k, at(CGPoint(x: left, y: base)))
            g.fill(big, with: .color(.white))
            g.drawLayer { l in
                l.clip(to: big)
                name(l, ServerNoticeSheet.ink)
            }
            let c = at(end), dot = Path(ellipseIn: CGRect(x: c.x - r * k, y: c.y - r * k, width: r * k * 2, height: r * k * 2))
            g.drawLayer { l in
                l.clip(to: dot)
                l.fill(Path(CGRect(origin: .zero, size: box)), with: .color(ServerNoticeSheet.mist))
                l.fill(Path(CGRect(origin: .zero, size: box)), with: .color(.white.opacity(max(0, out - 0.7) / 0.3)))
                name(l, ServerNoticeSheet.ink)
                let small = box.width * 0.2 * k / most
                l.fill(word(Self.theirs, small, CGPoint(x: c.x - Self.theirs.middle * small, y: c.y + small * 0.27)), with: .color(ServerNoticeSheet.ink))
            }
        }
    }

    /// 一个词的轮廓，按字号 1 算，左下角在原点
    private struct Outline {
        let path: Path
        let width: CGFloat
        /// 看得见的笔画的正中间
        var middle: CGFloat { path.boundingRect.midX }

        init(_ word: String) {
            let size: CGFloat = 100, font = UIFont.systemFont(ofSize: size, weight: .bold)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: word, attributes: [.font: font, .kern: -size * 0.035]) as CFAttributedString)
            let all = CGMutablePath()
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let n = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: n), spots = [CGPoint](repeating: .zero, count: n)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                CTRunGetPositions(run, CFRange(), &spots)
                for i in 0..<n {
                    guard let g = CTFontCreatePathForGlyph(font as CTFont, glyphs[i], nil) else { continue }
                    all.addPath(g, transform: CGAffineTransform(translationX: spots[i].x, y: spots[i].y))
                }
            }
            path = Path(all).applying(CGAffineTransform(scaleX: 1 / size, y: -1 / size))
            width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / size + 0.035
        }
    }
}

/// 画面的下沿：一道弧。side、low：两边、中间垂到哪儿（占高的几成）。上面和左右画出去一截，糊的时候只糊下沿
private struct ServerNoticeBowl: Shape {
    let side: CGFloat
    let low: CGFloat

    func path(in r: CGRect) -> Path {
        let far: CGFloat = 60, half = max(1, r.width / 2), reach = half + far
        let bottom = r.minY + r.height * low, edge = bottom - r.height * (low - side) * (reach / half) * (reach / half)
        return Path { p in
            p.move(to: CGPoint(x: r.midX - reach, y: r.minY - far))
            p.addLine(to: CGPoint(x: r.midX + reach, y: r.minY - far))
            p.addLine(to: CGPoint(x: r.midX + reach, y: edge))
            p.addQuadCurve(to: CGPoint(x: r.midX - reach, y: edge), control: CGPoint(x: r.midX, y: bottom * 2 - edge))
            p.closeSubpath()
        }
    }
}

private struct ServerNoticeCheck: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX + r.width * 0.365, y: r.minY + r.height * 0.51))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.46, y: r.minY + r.height * 0.605))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.64, y: r.minY + r.height * 0.415))
        }
    }
}

/// 清单里的勾：没有圆，占满给它的地方
private struct ServerNoticeTick: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * 0.52))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        }
    }
}
