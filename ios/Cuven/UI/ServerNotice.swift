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
        guard let s = ExternalStore.shared.server(id), s.kind.isMediaServer, added || Date.now.timeIntervalSince1970 >= (quiet[id] ?? 0) else { return }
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
    /// 状态栏用黑字；已经是红的那一屏
    private var inked = false, red = false

    init() {
        super.init(rootView: ServerNoticeSheet())
        rootView = ServerNoticeSheet(turning: { [weak self] in self?.turning() }, close: { [weak self] in self?.dismiss(animated: true) })
        let height = min(760, UIFontMetrics(forTextStyle: .body).scaledValue(for: 610))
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

    /// 折起的 iPhone Duo 右边那一列状态栏压在卡片上：白的那一屏用黑字（白字看不见），红的用白字。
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
    var turning: () -> Void = {}
    var close: () -> Void = {}

    /// 白的那一屏进场了；点了「继续」
    @State private var shown = false
    @State private var turned = false
    @ScaledMetric(relativeTo: .title3) private var badge: CGFloat = 72
    @ScaledMetric(relativeTo: .caption) private var dot: CGFloat = 16
    @ScaledMetric(relativeTo: .largeTitle) private var letter: CGFloat = 90
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let red = Color(red: 0.984, green: 0.216, blue: 0.047), deep = Color(red: 0.863, green: 0.188, blue: 0.031)
    private static let flood = LinearGradient(stops: [.init(color: red, location: 0), .init(color: red, location: 0.6), .init(color: deep, location: 1)], startPoint: .top, endPoint: .bottom)
    private static let ink = Color(red: 0.114, green: 0.114, blue: 0.122), gray = Color(red: 0.431, green: 0.431, blue: 0.451), faint = Color(red: 0.824, green: 0.824, blue: 0.843)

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
        // 那一列只到 166 点高，下面的字和钮碰不到它
        .ignoresSafeArea(.container, edges: .horizontal)
        .environment(\.colorScheme, .light)
        // 白的进场；字母滚成 n 的那一下轻轻一响
        .task {
            shown = true
            try? await Task.sleep(for: .seconds(1.08))
            if !Task.isCancelled, !turned, !reduceMotion { Haptics.selection() }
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
            .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeOut(duration: 0.38).delay(delay), value: turned)
    }

    // MARK: 两屏

    /// 白的：认出来的是什么、和 Cuven 是两家（用户要求 2026-12-24「Apple极简风 高级感」）。一行小标题、两行大字、一句话，别的都不要
    private var first: some View {
        page(top: 26) {
            Text(L("检测到 Cuvee 协议"))
                .font(.headline)
                .foregroundStyle(Self.ink)
                .multilineTextAlignment(.center)
            wordmark
                .padding(.top, 36)
            VStack(spacing: 10) {
                Text(L("只差一个字母，不是同一家。"))
                    .font(.title2.bold())
                    .foregroundStyle(Self.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(L("Cuven 历经上千次迭代，\n拥有自己的传输与播放体系。"))
                    .font(.subheadline)
                    .foregroundStyle(Self.gray)
            }
            .multilineTextAlignment(.center)
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 10)
            .animation(.easeOut(duration: 0.5).delay(reduceMotion ? 0 : 1.1), value: shown)
            .padding(.top, 24)
        } button: {
            VStack(spacing: 18) {
                Text(L("真正的技术积累，没有捷径。"))
                    .font(.footnote)
                    .foregroundStyle(Self.gray)
                    .multilineTextAlignment(.center)
                button(L("继续"), .white, Self.red) {
                    guard !turned else { return }
                    Haptics.light()
                    turning()
                    turned = true
                }
                .accessibilityIdentifier("server-notice-next")
            }
        }
    }

    /// 两个名字上下对齐，只差最后那个字母：先是两行一样的，上面那行淡下去，下面那行的 e 滚成 n
    private var wordmark: some View {
        let size = min(letter, 108)
        return VStack(alignment: .leading, spacing: -size * 0.2) {
            Text(verbatim: "Cuvee")
                .foregroundStyle(shown ? Self.faint : Self.ink)
                .animation(.easeOut(duration: 0.5).delay(0.6), value: shown)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(verbatim: "Cuve").foregroundStyle(Self.ink)
                ZStack(alignment: .leading) {
                    rolling("e", Self.ink, size, coming: false)
                    rolling("n", Self.red, size, coming: true)
                }
            }
            .offset(y: shown || reduceMotion ? 0 : -size)
            .animation(.spring(response: 0.55, dampingFraction: 0.86).delay(0.5), value: shown)
        }
        .font(.system(size: size, weight: .bold))
        .tracking(-size * 0.035)
        .lineLimit(1)
        .fixedSize()
        .blur(radius: shown || reduceMotion ? 0 : 12)
        .opacity(shown ? 1 : 0)
        .animation(.easeOut(duration: 0.45).delay(0.15), value: shown)
        .accessibilityHidden(true)
    }

    private func rolling(_ c: String, _ color: Color, _ size: CGFloat, coming: Bool) -> some View {
        let here = shown == coming
        return Text(verbatim: c)
            .foregroundStyle(color)
            .offset(y: here || reduceMotion ? 0 : coming ? size * 0.45 : -size * 0.45)
            .blur(radius: here || reduceMotion ? 0 : 8)
            .opacity(here ? 1 : 0)
            .animation(.spring(response: 0.42, dampingFraction: 0.78).delay(reduceMotion ? 0 : 1), value: shown)
    }

    /// 左右一对；字调得特别大时上下摞着
    private func pair<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        let row = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return row { content() }
    }

    /// 在这边用得上的（清单和说法是用户定的，2026-12-24）：引擎单独一条，别的两两一对，前面那截写小
    private var features: some View {
        VStack(spacing: 8) {
            reveal(engine(1.62), 1.62)
            pair {
                reveal(tile("Cuven", L("深度训练的神经网络"), 1.7), 1.7)
                reveal(tile("Cuven", L("字幕清洗技术"), 1.76), 1.76)
            }
            pair {
                reveal(tile(L("Cuven 提供的"), L("Apple 原生色准管理"), 1.82), 1.82)
                reveal(tile(L("Cuven 提供的"), L("Apple 原生音频校准"), 1.88), 1.88)
            }
            pair {
                reveal(tile("Cuven Max", L("Cloud 云端扩展"), 1.94), 1.94)
                reveal(tile("Cuven", L("全部的扩展功能"), 2), 2)
            }
        }
    }

    /// 红的：在这边怎么放
    private var second: some View {
        page(top: 46) {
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
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.top, 6), 1.53)
            features
            .padding(.top, 18)
        } button: {
            VStack(spacing: 18) {
                reveal(Text(L("版本可以被复现，迭代的历史无法被复制。"))
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.88))
                    .multilineTextAlignment(.center), 2.2)
                reveal(button(L("好"), Self.deep, .white, close).accessibilityIdentifier("server-notice-done"), 2.3)
            }
        }
    }

    // MARK: 一块一块

    /// 按钮在最下面，别的从上往下排；字调得很大、装不下时上面那些能滚
    private func page<C: View, B: View>(top: CGFloat, @ViewBuilder _ content: () -> C, @ViewBuilder button: () -> B) -> some View {
        let c = VStack(spacing: 0, content: content).frame(maxWidth: .infinity), b = button()
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 0) { c; Spacer(minLength: 16); b }
            VStack(spacing: 0) { ScrollView { c }.scrollIndicators(.hidden); b.padding(.top, 12) }
        }
        .padding(.horizontal, 24)
        .padding(.top, top)
        .padding(.bottom, 24)
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func title(_ t: String, _ c: Color) -> some View {
        Text(t)
            .font(.title2.bold())
            .foregroundStyle(c)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 18)
    }

    private func engine(_ at: Double) -> some View {
        HStack(spacing: 12) {
            Text(L("Cuven Max 引擎")).font(.headline).foregroundStyle(.white)
            Spacer(minLength: 0)
            mark(dot * 1.25, at + 0.1)
        }
        .padding(14)
        .background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityValue(L("支持"))
    }

    private func tile(_ lead: String, _ name: String, _ at: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(lead).font(.caption).foregroundStyle(.white.opacity(0.78))
            Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .overlay(alignment: .topTrailing) { mark(dot, at + 0.1).padding(10) }
        .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityValue(L("支持"))
    }

    /// 小的白圆勾，和顶上那个大的一样：圆弹出来，勾画出来
    private func mark(_ size: CGFloat, _ delay: Double) -> some View {
        Circle().fill(.white)
            .overlay {
                ServerNoticeCheck(zoom: 1.55)
                    .trim(from: 0, to: turned ? 1 : 0)
                    .stroke(Self.red, style: StrokeStyle(lineWidth: size * 0.11, lineCap: .round, lineJoin: .round))
                    .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeOut(duration: 0.24).delay(delay + 0.14), value: turned)
            }
            .frame(width: size, height: size)
            .scaleEffect(turned || reduceMotion ? 1 : 0.2)
            .animation(.spring(response: 0.3, dampingFraction: 0.6).delay(delay), value: turned)
            .accessibilityHidden(true)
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

private struct ServerNoticeCheck: Shape {
    /// 圆小的时候勾画大一些
    var zoom: CGFloat = 1

    func path(in r: CGRect) -> Path {
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.midX + r.width * x * zoom, y: r.midY + r.height * y * zoom) }
        return Path { p in
            p.move(to: at(-0.135, 0.01))
            p.addLine(to: at(-0.04, 0.105))
            p.addLine(to: at(0.14, -0.085))
        }
    }
}
