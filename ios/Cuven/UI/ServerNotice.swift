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
    /// 状态栏用黑字；顶上已经是红的
    private var inked = false, red = false

    init() {
        super.init(rootView: ServerNoticeSheet())
        rootView = ServerNoticeSheet(opened: { [weak self] in self?.opened() }, turning: { [weak self] in self?.turning() }, close: { [weak self] in self?.dismiss(animated: true) })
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
    @ScaledMetric(relativeTo: .title3) private var badge: CGFloat = 72
    @ScaledMetric(relativeTo: .caption) private var dot: CGFloat = 16
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    fileprivate static let red = Color(red: 0.984, green: 0.216, blue: 0.047), deep = Color(red: 0.863, green: 0.188, blue: 0.031)
    private static let flood = LinearGradient(stops: [.init(color: red, location: 0), .init(color: red, location: 0.6), .init(color: deep, location: 1)], startPoint: .top, endPoint: .bottom)
    fileprivate static let ink = Color(red: 0.114, green: 0.114, blue: 0.122), mist = Color(red: 0.961, green: 0.961, blue: 0.969), gray = Color(red: 0.431, green: 0.431, blue: 0.451)

    /// 画面底下褪成白的那一截：先慢后快再慢，看不出从哪儿开始、到哪儿为止
    private static let melt: [Gradient.Stop] = zip([0.7, 0.75, 0.8, 0.86, 0.92, 0.97, 1] as [CGFloat], [1, 0.93, 0.76, 0.5, 0.24, 0.07, 0] as [Double])
        .map { Gradient.Stop(color: Color.black.opacity($1), location: $0) }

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
        // 底下没有硬边（用户要求 2026-12-24）：清楚的先淡掉，露出糊的那一层，糊的再一路褪成白
        let picture = ZStack {
            scene
                .blur(radius: 16, opaque: true)
                .scaleEffect(x: 1.08)
                .mask { LinearGradient(stops: Self.melt, startPoint: .top, endPoint: .bottom) }
            scene
                .mask { LinearGradient(stops: [.init(color: .black, location: 0.62), .init(color: .clear, location: 0.8)], startPoint: .top, endPoint: .bottom) }
        }
        .clipped()
        .accessibilityElement()
        .accessibilityLabel(L("检测到 Cuvee 协议"))
        .accessibilityAddTraits(.isHeader)
        // 跟着镜头换的三句话：前一句糊着退场，后一句从模糊里浮出来（用户要求 2026-12-24）
        let words = ZStack(alignment: .top) {
            line(1, L("乍看之下，它很大。")).accessibilityHidden(true)
            line(2, L("不妨退后一步。")).accessibilityHidden(true)
            VStack(spacing: 8) {
                line(3, L("一字之差，天壤之别。"))
                // 说对方的只有这一句，是事实：它那条 WebSocket 传登录、首页、详情这些，不传视频（他们公开的安装包里看得到）
                line(3, L("Cuvee 协议用 WebSocket 传信息。Cuven Max 专为 Apple 设备原生打造，采用先进的 Apple 原生技术栈，以高标准的 HLS 传输视频，直通系统播放器，实现原生解码与色彩呈现。"), small: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 460)
        // 往上叠进画面褪色的那一截
        .padding(EdgeInsets(top: -22, leading: 24, bottom: 0, trailing: 24))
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
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 4, trailing: 24))
        // 画面占掉剩下的高；字调得很大、装不下时上面能滚
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                picture.frame(minHeight: 260, idealHeight: 260, maxHeight: .infinity)
                words
                foot
            }
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        picture.frame(height: 260)
                        words
                    }
                }
                .scrollIndicators(.hidden)
                foot
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 第几句：没轮到的糊在下面一点，说过的糊着往上退。最后一句从画面的红里出来，慢慢沉成黑的
    private func line(_ n: Int, _ t: String, small: Bool = false) -> some View {
        Text(t)
            .font(small ? .subheadline : .title2.bold())
            .lineSpacing(small ? 3 : 0)
            .multilineTextAlignment(.center)
            .foregroundStyle(small ? Self.gray : n == 3 && beat < 3 ? Self.red : Self.ink)
            .animation(.easeInOut(duration: 0.75), value: beat)
            .blur(radius: beat == n || reduceMotion ? 0 : 10)
            .opacity(beat == n ? 1 : 0)
            .offset(y: beat == n || reduceMotion ? 0 : beat < n ? 8 : -8)
            .animation(.easeInOut(duration: 0.42).delay(beat == n && small ? 0.14 : 0), value: beat)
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
    private func page<C: View, B: View>(@ViewBuilder _ content: () -> C, @ViewBuilder button: () -> B) -> some View {
        let c = VStack(spacing: 0, content: content).frame(maxWidth: .infinity), b = button()
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 0) { c; Spacer(minLength: 16); b }
            VStack(spacing: 0) { ScrollView { c }.scrollIndicators(.hidden); b.padding(.top, 12) }
        }
        .padding(.horizontal, 24)
        .padding(.top, 46)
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
            // 拉到头时的样子：「Cuven」加句点，横着居中；上面有标题，底下一截要褪成白，字放在中间那块里
            let size = min(120, box.width * 0.25), width = Self.ours.width * size, r = size * 0.088, gap = size * 0.05
            let middle = (box.height * 0.82 + 44) / 2, left = (box.width - width - gap - r * 2) / 2, base = middle + size * 0.36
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
                l.fill(word(Self.theirs, small, CGPoint(x: c.x - Self.theirs.width * small / 2, y: c.y + small * 0.27)), with: .color(ServerNoticeSheet.ink))
            }
        }
    }

    /// 一个词的轮廓，按字号 1 算，左下角在原点
    private struct Outline {
        let path: Path
        let width: CGFloat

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
