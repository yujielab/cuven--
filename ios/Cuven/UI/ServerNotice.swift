import AVKit
import CryptoKit
import SwiftUI
import UIKit

/// 连上某几台第三方服务器时说明一次（用户要求 2026-12-23）：它不是 Cuven 的，影片和字幕由 Cuven Max 自己处理。
/// 只能靠名字认，名字谁都能起：所以只说这台是谁的、在这边怎么放，不说对方用了什么。
/// 别的几句也只讲 Cuven 自己（用户要求 2026-12-24）
/// 名字不写进公开仓库，只比对指纹
@MainActor
enum ServerNotice {
    /// 名字有几个字 → 指纹
    nonisolated private static let marks: [Int: Set<String>] = [8: ["ea2cb1d5ba0b7818"], 3: ["6d15b0dcb5c65609"], 2: ["5d60f2bb34fb8280"]]
    /// 2：2026-12-24 换了样子，说过的再说一次
    private static let key = "cuven.server.notice.2"
    private static var waiting: Task<Void, Never>?

    private static var told: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: key) }
    }

    /// 名字里带着那几个名字中的一个。大小写、全角半角、空格不管
    nonisolated static func matches(_ name: String) -> Bool {
        let s = Array(name.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }.prefix(80))
        return marks.contains { n, all in
            s.count >= n && (0...(s.count - n)).contains { i in
                all.contains(SHA256.hash(data: Data(("cuven.server.notice|" + String(s[i..<(i + n)])).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
            }
        }
    }

    /// 打开它的页面时看一眼，每台只说一次；added：刚加进来的，说过也再说。
    /// 上面正盖着别的（添加的那一页还没收起来、数据单子开着）：等它走了再说。放着片子就不说了
    static func check(_ id: String, added: Bool = false) {
        guard let s = ExternalStore.shared.server(id), s.kind.isMediaServer, added || !told.contains(id), matches(s.name) else { return }
        waiting?.cancel()
        waiting = Task {
            // 刚加进来时，数据单子排在前面（ExternalCloud.offer）
            try? await Task.sleep(for: .seconds(added ? 1.6 : 0.5))
            for _ in 0..<240 {
                guard !Task.isCancelled, ExternalStore.shared.server(id) != nil, let top = UIApplication.topViewController(), !(top is AVPlayerViewController), !(top is ServerNoticeHost) else { return }
                if !(top is UIAlertController), !(top is UIHostingController<CloudDataSheet>), !top.isBeingPresented, !top.isBeingDismissed,
                   top.transitionCoordinator == nil, top.viewIfLoaded?.window != nil {
                    told.insert(id)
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
        let height = min(760, UIFontMetrics(forTextStyle: .body).scaledValue(for: 600))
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

    @State private var turned = false
    @ScaledMetric(relativeTo: .title3) private var badge: CGFloat = 72
    @ScaledMetric(relativeTo: .subheadline) private var tick: CGFloat = 13
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let red = Color(red: 0.984, green: 0.216, blue: 0.047), deep = Color(red: 0.863, green: 0.188, blue: 0.031)
    private static let flood = LinearGradient(stops: [.init(color: red, location: 0), .init(color: red, location: 0.6), .init(color: deep, location: 1)], startPoint: .top, endPoint: .bottom)
    private static let paper = LinearGradient(stops: [.init(color: .white, location: 0), .init(color: .white, location: 0.5), .init(color: Color(white: 0.9), location: 1)], startPoint: .top, endPoint: .bottom)

    /// 透的那几层、实的那一层各怎么走
    private static let veil = Animation.timingCurve(0.7, 0.1, 0.5, 0.8, duration: 0.78)
    private static let cover = Animation.timingCurve(0.4, 0.6, 0.2, 0.9, duration: 0.84).delay(0.33)

    var body: some View {
        ZStack {
            first
                .background { Self.paper.ignoresSafeArea() }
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
                .background { Self.paper.ignoresSafeArea() }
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

    /// 白的：这台服务器是谁的
    private var first: some View {
        page {
            Image(systemName: "server.rack")
                .font(.system(size: badge * 0.42, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: badge, height: badge)
                .background(Self.red, in: Circle())
                .accessibilityHidden(true)
            title(L("检测到第三方服务器"), .black)
            VStack(alignment: .leading, spacing: 12) {
                Text(L("这台服务器与 Cuven 无关，Cuven 没有授权它使用 Cuven 的技术。"))
                Text(L("Cuven 早已告别早期构建，历经上千次迭代，建立了完整的自有传输与播放体系，并支持原生色彩管理、精准音频处理及 Cuven Neural Engine。"))
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("真正的技术积累，没有捷径。"))
                    Text(L("版本可以被复现，迭代的历史无法被复制。"))
                }
                .fontWeight(.semibold)
            }
            .font(.subheadline)
            .foregroundStyle(.black)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.top, 24)
        } button: {
            button(L("继续"), .white, Self.red) {
                guard !turned else { return }
                Haptics.light()
                turning()
                turned = true
            }
            .accessibilityIdentifier("server-notice-next")
        }
    }

    /// 在这边用得上的（清单和说法是用户定的，2026-12-24）
    private var features: [String] {
        [L("Cuven Max 引擎"), L("Cuven 神经网络"), L("Cuven 字幕清洗技术"), L("Cuven Max Cloud 支持"),
         L("Cuven 提供的 Apple 原生色准管理"), L("Cuven 提供的 Apple 原生音频校准"), L("Cuven 全部的扩展功能")]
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
            VStack(spacing: 0) {
                ForEach(Array(features.enumerated()), id: \.offset) { i, name in
                    let at = 1.7 + Double(i) * 0.06
                    reveal(feature(name, at + 0.12), at)
                }
            }
            .padding(.vertical, 6)
            .background { reveal(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(0.1)).strokeBorder(.white.opacity(0.12)), 1.62) }
            .padding(.top, 18)
        } button: {
            VStack(spacing: 22) {
                reveal(Text(L("有些毛病，只有旧版本才有。"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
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
            VStack(spacing: 0) { c; Spacer(minLength: 20); b }
            VStack(spacing: 0) { ScrollView { c }.scrollIndicators(.hidden); b.padding(.top, 12) }
        }
        .padding(.horizontal, 20)
        .padding(.top, 46)
        .padding(.bottom, 24)
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func title(_ t: String, _ c: Color) -> some View {
        Text(t)
            .font(.title3.weight(.semibold))
            .foregroundStyle(c)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 18)
    }

    /// 一行一个勾，勾是画出来的
    private func feature(_ name: String, _ delay: Double) -> some View {
        HStack(spacing: 12) {
            Text(name).fontWeight(.medium).foregroundStyle(.white)
            Spacer(minLength: 0)
            ServerNoticeTick()
                .trim(from: 0, to: turned ? 1 : 0)
                .stroke(.white, style: StrokeStyle(lineWidth: tick * 0.17, lineCap: .round, lineJoin: .round))
                .animation(reduceMotion ? .easeInOut(duration: 0.25) : .easeOut(duration: 0.24).delay(delay), value: turned)
                .frame(width: tick, height: tick * 0.72)
                .accessibilityHidden(true)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityValue(L("支持"))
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
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX + r.width * 0.365, y: r.minY + r.height * 0.51))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.46, y: r.minY + r.height * 0.605))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.64, y: r.minY + r.height * 0.415))
        }
    }
}

private struct ServerNoticeTick: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * 0.54))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        }
    }
}
