import CoreMotion
import SwiftUI
import UIKit
import WidgetKit

// MARK: - 小组件页
//
// 用户要求「新增小组件功能并允许在设置中预览」，后来要 sheet 样式，再后来「为小组件专门设计一个页面，布局可以参考草图，
// 底部控件是一个小 / 中 / 大的滑块按钮，上方是无缝形变的小组件预览」（发了一张手画的草图：上面一块预览，底下一颗胶囊滑块）。
// 「我的」›「观看」›「小组件」推进这一页：
// · 上方一个小组件预览，按主屏幕上的实际大小画（放不下整体缩小），在页面上半截居中；亮色（用户要求「小组件为亮色模式」）；
// · 底部一条胶囊滑块：「小 / 中 / 大」（iPad 再加「特大」）平分，白色滑块停在选中的那一格；点一格跳过去，
//   按住拖着走（跟手，过了格子换尺寸、轻轻一震），松手吸到最近的一格；
// · 换尺寸时预览无缝形变（用户又要「增强无缝衔接和过渡效果」）：小组件的框跟着弹簧变，里面每一样（图、片名、字标、细线）
//   都是同一份，只是位置、大小、颜色连续地变过去（Shared/WidgetViews.swift 的 WidgetArrangement），没有一套换另一套的淡入淡出；
// · 右上角「+」：iOS 不让 App 自己把小组件放到主屏幕上，点了说一下怎么加。
// 这一页收起自己画的导航（用户要求「在小组件页面隐藏侧边导航栏」：iPhone Duo 侧边那一列的竖胶囊、iPhone 底下的横胶囊；
// iPad 的系统标签栏），侧边那一列的返回、「+」是系统的，照留。预览下面原来那行 App Group 小字也按用户要求去掉了。
// · 预览跟着手机倾斜（用户要求「调用陀螺仪并带限位和阻尼感来给卡片动态效果」）：见下面的 WidgetTiltMotion。

struct WidgetStudioView: View {
    @State private var index = 0
    @State private var showHowTo = false
    /// 陀螺仪倾斜（这一页看得见、App 在前台、没开「减弱动态效果」时才转）
    @State private var tilt = WidgetTiltMotion()
    @Environment(\.scenePhase) private var scenePhase
    /// 「减弱动态效果」：换尺寸时不形变，旧的淡出、新的淡入
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sizes = WidgetPreviewSize.all
        let current = sizes[min(index, sizes.count - 1)]
        let shelf = WidgetExport.shared.shelf ?? .empty
        GeometryReader { geo in
            // 预览能占的地方：页面去掉底部滑块那一截、上下各留一点
            let room = CGSize(width: max(1, geo.size.width - 40), height: max(1, geo.size.height - 56 - 28 - 64))
            let scale = min(1, room.width / current.size.width, room.height / current.size.height)
            VStack(spacing: 0) {
                Spacer(minLength: 32)
                WidgetTiltCard(motion: tilt, scale: scale) {
                    preview(current, shelf: shelf)
                        .scaleEffect(scale)
                        .frame(width: current.size.width * scale, height: current.size.height * scale)
                }
                // 「减弱动态效果」：每个尺寸是一张独立的预览，只淡入淡出；平时同一张预览连续形变
                .id(reduceMotion ? current.name : "morph")
                .transition(.opacity)
                Spacer(minLength: 32)
                WidgetSizeSlider(names: sizes.map(\.name), index: $index)
                    .frame(maxWidth: 420)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 28)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background { WidgetStudioBackdrop().ignoresSafeArea() }
        .navigationTitle(L("小组件"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showHowTo = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(L("添加小组件"))
            }
        }
        .alert(L("添加到主屏幕"), isPresented: $showHowTo) {
            Button(L("好"), role: .cancel) {}
        } message: {
            Text(L("长按主屏幕的空白处，轻点左上角的「编辑」›「添加小组件」，搜索「Cuven」，选好尺寸后轻点「添加小组件」。"))
        }
        .hidesNavChrome()
        .onAppear { if !reduceMotion { tilt.start() } }
        .onDisappear { tilt.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !reduceMotion { tilt.start() } else if phase != .active { tilt.stop() }
        }
        .onChange(of: reduceMotion) { _, on in
            if on { tilt.stop() } else if scenePhase == .active { tilt.start() }
        }
    }

    /// 一个预览：按主屏幕上的实际大小画、亮色；框（底色、圆角）跟着尺寸形变，里面的东西连续地变过去
    private func preview(_ s: WidgetPreviewSize, shelf: WidgetShelf) -> some View {
        let shape = RoundedRectangle(cornerRadius: s.radius, style: .continuous)
        return CuvenWidgetView(shelf: shelf, family: s.family, size: s.size, morphing: true)
            .background(CuvenWidgetPalette(dark: false).background)
            // 倾斜时滑过的一道高光（影子在外面那层跟着倾斜画：WidgetTiltCard）
            .overlay { WidgetTiltSheen(motion: tilt) }
            .clipShape(shape)
            .environment(\.colorScheme, .light)
            .allowsHitTesting(false)
            .frame(width: s.size.width, height: s.size.height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("\(s.name)号小组件预览"))
    }
}

// MARK: 预览跟着手机倾斜（陀螺仪）
//
// 用户要求 2026-12-18：「调用陀螺仪并带限位和阻尼感来给卡片动态效果」。
// · 陀螺仪：CMDeviceMotion.rotationRate（系统已扣掉零偏），换到界面的横轴、竖轴（横放时轴跟着转），积分成手机转了多少；
//   积分慢慢漏回 0（时间常数 1.6 秒）：手机怎么拿着都行，停住一会儿卡片自己回正，转动的那一下才倾过来。
// · 卡片往反方向倾，像吊在屏幕里、有一点重量：手机转多少它先反着倾多少，看起来卡片在空间里没跟着转。
// · 限位：目标角用 tanh 软限在 ±11° 以内（越靠近越拧不动），弹簧出来的角度再硬挡在 ±12°（挡住时往外的速度清零）。
// · 阻尼：卡片的角度是弹簧—阻尼系统追着目标走（固有频率 11 rad/s、阻尼比 0.7：跟得上、慢半拍、带一点点回弹），每帧分小步算。
// · 跟着倾斜：一道斜的高光在卡片上滑过，影子往反方向挪一点。
// · 没在动时显示链降到 30 帧、不重画；「减弱动态效果」打开、没有陀螺仪（模拟器）时不动；离开这一页、App 不在前台时停掉。

@MainActor
@Observable
final class WidgetTiltMotion {
    /// 卡片绕横轴转的角度（度；正：上边往里倒）
    private(set) var x: Double = 0
    /// 卡片绕竖轴转的角度（度；正：右边往里倒）
    private(set) var y: Double = 0

    /// 软限位：目标角最多到这么大（度）
    nonisolated static let limit = 11.0
    /// 硬限位（度）
    private static let hardStop = 12.0
    /// 手机转动量漏回 0 的时间常数（秒）
    private static let leak = 1.6
    /// 弹簧的固有频率（rad/s）、阻尼比
    private static let omega = 11.0
    private static let zeta = 0.7
    /// 陀螺仪静止时的抖动不算（rad/s）
    private static let deadband = 0.015

    @ObservationIgnored private var manager: CMMotionManager?
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var fast = true
    @ObservationIgnored private var lastFrame: CFTimeInterval = 0
    @ObservationIgnored private var lastSample: TimeInterval = 0
    /// 手机绕界面横轴、竖轴转了多少（弧度，慢慢漏回 0）
    @ObservationIgnored private var turnX = 0.0
    @ObservationIgnored private var turnY = 0.0
    /// 弹簧上的角度、角速度（度、度/秒）
    @ObservationIgnored private var posX = 0.0
    @ObservationIgnored private var posY = 0.0
    @ObservationIgnored private var velX = 0.0
    @ObservationIgnored private var velY = 0.0
    @ObservationIgnored private weak var scene: UIWindowScene?

    func start() {
        guard link == nil else { return }
        let m = manager ?? CMMotionManager()
        manager = m
        guard m.isDeviceMotionAvailable else { return }
        scene = VideoOrientation.activeScene
        m.deviceMotionUpdateInterval = 1.0 / 100
        m.startDeviceMotionUpdates()
        let proxy = WidgetTiltTick()
        proxy.owner = self
        let l = CADisplayLink(target: proxy, selector: #selector(WidgetTiltTick.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        fast = true
        lastFrame = 0
        lastSample = 0
    }

    func stop() {
        link?.invalidate()
        link = nil
        if let m = manager, m.isDeviceMotionActive { m.stopDeviceMotionUpdates() }
        turnX = 0
        turnY = 0
        posX = 0
        posY = 0
        velX = 0
        velY = 0
        if x != 0 || y != 0 {
            withAnimation(.smooth(duration: 0.35)) {
                x = 0
                y = 0
            }
        }
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = lastFrame == 0 ? 1.0 / 60 : min(max(now - lastFrame, 1.0 / 240), 1.0 / 20)
        lastFrame = now

        // 陀螺仪：只积新来的那一笔（显示链比陀螺仪快时不重复积分）
        if let d = manager?.deviceMotion, d.timestamp > lastSample {
            let span = lastSample == 0 ? 0 : min(d.timestamp - lastSample, 0.05)
            lastSample = d.timestamp
            if scene == nil { scene = VideoOrientation.activeScene }
            let axes = Self.screenAxes(d.rotationRate, scene?.effectiveGeometry.interfaceOrientation ?? .portrait)
            turnX += Self.quiet(axes.x) * span
            turnY += Self.quiet(axes.y) * span
        }
        let keep = exp(-dt / Self.leak)
        turnX *= keep
        turnY *= keep

        // 目标角：反着倾，软限位
        let deg = 180 / Double.pi
        let tx = Self.soft(turnX * deg)
        let ty = Self.soft(-turnY * deg)

        // 弹簧—阻尼，每 1/240 秒一小步（帧率低时也稳）
        let k = Self.omega * Self.omega
        let c = 2 * Self.zeta * Self.omega
        let steps = max(1, Int((dt * 240).rounded(.up)))
        let h = dt / Double(steps)
        for _ in 0..<steps {
            velX += (k * (tx - posX) - c * velX) * h
            velY += (k * (ty - posY) - c * velY) * h
            posX += velX * h
            posY += velY * h
        }
        // 硬限位：挡住，往外的速度清零
        if abs(posX) > Self.hardStop {
            posX = posX < 0 ? -Self.hardStop : Self.hardStop
            if posX * velX > 0 { velX = 0 }
        }
        if abs(posY) > Self.hardStop {
            posY = posY < 0 ? -Self.hardStop : Self.hardStop
            if posY * velY > 0 { velY = 0 }
        }

        // 变化太小不写（SwiftUI 不白重画）；回到正中时落在 0
        let settled = abs(posX) < 0.01 && abs(posY) < 0.01 && abs(velX) < 0.05 && abs(velY) < 0.05
        if settled {
            if x != 0 || y != 0 {
                x = 0
                y = 0
            }
        } else if abs(posX - x) > 0.005 || abs(posY - y) > 0.005 {
            x = posX
            y = posY
        }

        // 没在动：显示链降到 30 帧（陀螺仪照样读，一动就升回 120）
        let moving = !settled || abs(tx) > 0.01 || abs(ty) > 0.01
        if moving != fast {
            fast = moving
            link.preferredFrameRateRange = moving
                ? CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                : CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        }
    }

    /// ±limit 以内的软限位：小角度差不多 1:1，越靠近 limit 越拧不动
    private static func soft(_ v: Double) -> Double { limit * tanh(v / limit) }

    /// 静止时的抖动不算，超过的部分照算（不跳）
    private static func quiet(_ w: Double) -> Double {
        abs(w) <= deadband ? 0 : w - (w < 0 ? -deadband : deadband)
    }

    /// 陀螺仪的轴（设备竖拿时 x 朝右、y 朝上、z 朝人）换到界面的横轴、竖轴：横放时跟着界面转
    private static func screenAxes(_ r: CMRotationRate, _ o: UIInterfaceOrientation) -> (x: Double, y: Double) {
        switch o {
        case .landscapeLeft: return (r.y, -r.x)
        case .landscapeRight: return (-r.y, r.x)
        case .portraitUpsideDown: return (-r.x, -r.y)
        default: return (r.x, r.y)
        }
    }
}

/// 显示链的目标：弱引用 WidgetTiltMotion（显示链强引用它的目标）
@MainActor
private final class WidgetTiltTick: NSObject {
    weak var owner: WidgetTiltMotion?

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.tick(link)
    }
}

/// 卡片按陀螺仪倾斜：两个角合成一次转动（只有一个透视），影子跟着往反方向挪一点
private struct WidgetTiltCard<Content: View>: View {
    let motion: WidgetTiltMotion
    let scale: CGFloat
    let content: Content

    init(motion: WidgetTiltMotion, scale: CGFloat, @ViewBuilder content: () -> Content) {
        self.motion = motion
        self.scale = scale
        self.content = content()
    }

    var body: some View {
        let x = motion.x
        let y = motion.y
        let a = (x * x + y * y).squareRoot()
        let ax: CGFloat = a > 0.0001 ? CGFloat(x / a) : 1
        let ay: CGFloat = a > 0.0001 ? CGFloat(y / a) : 0
        content
            .rotation3DEffect(.degrees(a), axis: (x: ax, y: ay, z: 0), perspective: 0.7)
            .shadow(color: Color.black.opacity(0.45), radius: 26 * scale,
                    x: CGFloat(-y) * 1.1 * scale, y: (14 + CGFloat(x) * 0.8) * scale)
    }
}

/// 倾斜时滑过卡片的一道斜高光（很淡；卡片放平时没有）
private struct WidgetTiltSheen: View {
    let motion: WidgetTiltMotion

    var body: some View {
        let nx = motion.y / WidgetTiltMotion.limit
        let ny = motion.x / WidgetTiltMotion.limit
        let strength = min(1, (nx * nx + ny * ny).squareRoot())
        let cx = 0.5 - nx * 0.75
        let cy = 0.5 + ny * 0.75
        LinearGradient(colors: [Color.white.opacity(0), Color.white.opacity(0.22 * strength), Color.white.opacity(0)],
                       startPoint: UnitPoint(x: cx - 0.45, y: cy - 0.45),
                       endPoint: UnitPoint(x: cx + 0.45, y: cy + 0.45))
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 页面的底：近黑，预览后面一团很淡的光（像小组件摆在主屏幕上）
private struct WidgetStudioBackdrop: View {
    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.03, blue: 0.04)
            RadialGradient(colors: [Color(red: 0.32, green: 0.42, blue: 0.62).opacity(0.28), .clear],
                           center: UnitPoint(x: 0.5, y: 0.38), startRadius: 0, endRadius: 420)
        }
    }
}

/// 底部的尺寸滑块（用户的草图）：一条胶囊轨道，几个尺寸平分；白色滑块停在选中的那一格。
/// 点一格跳过去；按住拖着走（滑块跟手，过了格子就换尺寸、轻轻一震），松手吸回格子正中
struct WidgetSizeSlider: View {
    let names: [String]
    @Binding var index: Int
    /// 手指按着时在轨道上的位置（nil：没按着）；松手时滑块弹回格子正中
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.35, dampingFraction: 0.85)))
    private var finger: CGFloat? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let height: CGFloat = 56
    private static let inset: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let count = max(1, names.count)
            let cell = width / CGFloat(count)
            let x = finger.map { min(max($0 - cell / 2, 0), width - cell) } ?? cell * CGFloat(index)
            let under = Self.cellIndex((x + cell / 2) / cell, count: count, fallback: index)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.1))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                Capsule()
                    .fill(Color.white)
                    .frame(width: max(0, cell - Self.inset * 2), height: Self.height - Self.inset * 2)
                    .shadow(color: Color.black.opacity(0.25), radius: 6, y: 2)
                    .offset(x: x + Self.inset)
                HStack(spacing: 0) {
                    ForEach(Array(names.enumerated()), id: \.offset) { i, name in
                        Text(name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(i == under ? Color.black : Color.white.opacity(0.75))
                            .frame(width: cell, height: Self.height)
                    }
                }
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($finger) { value, state, _ in state = value.location.x }
                    .onChanged { value in pick(value.location.x, cell: cell, count: count) }
                    .onEnded { value in pick(value.location.x, cell: cell, count: count) }
            )
        }
        .frame(height: Self.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("小组件尺寸"))
        .accessibilityValue(names.indices.contains(index) ? names[index] : "")
        // iPad 接了键盘：Tab 到这条滑块上，←、→ 换尺寸（和旁白上下轻扫一样一格一格走）
        .focusable()
        .onKeyPress(.leftArrow) { select(max(0, index - 1)); return .handled }
        .onKeyPress(.rightArrow) { select(min(names.count - 1, index + 1)); return .handled }
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: select(min(names.count - 1, index + 1))
            case .decrement: select(max(0, index - 1))
            @unknown default: break
            }
        }
    }

    private func pick(_ x: CGFloat, cell: CGFloat, count: Int) {
        guard cell > 0 else { return }
        select(Self.cellIndex(x / cell, count: count, fallback: index))
    }

    /// 第几格。用户反馈「点击设置→小组件后闪退」（build 436）：页面推进来时先按 0 宽排一次，0 ÷ 0 是 NaN，
    /// Int(NaN) 直接闪退。先挡掉不是有限数的、再夹在 0…count-1 里才取整
    private static func cellIndex(_ value: CGFloat, count: Int, fallback: Int) -> Int {
        guard value.isFinite else { return fallback }
        return Int(min(max(value, 0), CGFloat(max(0, count - 1))))
    }

    /// 换尺寸：轻轻一震，预览跟着弹簧形变
    private func select(_ i: Int) {
        guard i != index else { return }
        Haptics.selection()
        // 弹簧放慢一点、少一点回弹：每一样东西连续地变过去，看得清从哪儿到哪儿；
        // 「减弱动态效果」时只做一次短的淡入淡出（预览那边按尺寸换一张）
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.6, dampingFraction: 0.86)) { index = i }
    }
}

/// 预览的几种尺寸：和这台设备主屏幕上的差不多大（按屏幕竖拿的宽估：393 宽的 iPhone 小号 158、中号 338×158、大号 338×354）
struct WidgetPreviewSize: Identifiable {
    let family: WidgetFamily
    let name: String
    let size: CGSize
    let radius: CGFloat

    var id: String { name }

    @MainActor static var all: [WidgetPreviewSize] {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return [
                WidgetPreviewSize(family: .systemSmall, name: L("小"), size: CGSize(width: 160, height: 160), radius: 22),
                WidgetPreviewSize(family: .systemMedium, name: L("中"), size: CGSize(width: 344, height: 160), radius: 22),
                WidgetPreviewSize(family: .systemLarge, name: L("大"), size: CGSize(width: 344, height: 344), radius: 22),
                WidgetPreviewSize(family: .systemExtraLarge, name: L("特大"), size: CGSize(width: 712, height: 344), radius: 22)
            ]
        }
        let bounds = UIScreen.main.bounds.size
        // 按屏幕短边估；封顶 440（最宽的 iPhone）：iPhone Duo 展开时短边 600 多，不封顶的话小号约 241 点、大号约 520 点，
        // 比主屏幕上的大一圈（播放器会话巡查发现）
        let w = min(440, min(bounds.width, bounds.height))
        let small = (w * 0.402).rounded()
        let wide = small * 2 + (w * 0.056).rounded()
        return [
            WidgetPreviewSize(family: .systemSmall, name: L("小"), size: CGSize(width: small, height: small), radius: 22),
            WidgetPreviewSize(family: .systemMedium, name: L("中"), size: CGSize(width: wide, height: small), radius: 22),
            WidgetPreviewSize(family: .systemLarge, name: L("大"), size: CGSize(width: wide, height: (wide * 1.047).rounded()), radius: 22)
        ]
    }
}
