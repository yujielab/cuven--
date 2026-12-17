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

struct WidgetStudioView: View {
    @State private var index = 0
    @State private var showHowTo = false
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
                preview(current, shelf: shelf)
                    .scaleEffect(scale)
                    .frame(width: current.size.width * scale, height: current.size.height * scale)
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
        .navigationTitle("小组件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showHowTo = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加小组件")
            }
        }
        .alert("添加到主屏幕", isPresented: $showHowTo) {
            Button("好", role: .cancel) {}
        } message: {
            Text("长按主屏幕的空白处，轻点左上角的「编辑」›「添加小组件」，搜索「Cuven」，选好尺寸后轻点「添加小组件」。")
        }
        .hidesNavChrome()
    }

    /// 一个预览：按主屏幕上的实际大小画、亮色；框（底色、圆角）跟着尺寸形变，里面的东西连续地变过去
    private func preview(_ s: WidgetPreviewSize, shelf: WidgetShelf) -> some View {
        let shape = RoundedRectangle(cornerRadius: s.radius, style: .continuous)
        return CuvenWidgetView(shelf: shelf, family: s.family, size: s.size, morphing: true)
            .background(CuvenWidgetPalette(dark: false).background)
            .clipShape(shape)
            .shadow(color: Color.black.opacity(0.45), radius: 26, y: 14)
            .environment(\.colorScheme, .light)
            .allowsHitTesting(false)
            .frame(width: s.size.width, height: s.size.height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(s.name)号小组件预览")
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
        .accessibilityLabel("小组件尺寸")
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
                WidgetPreviewSize(family: .systemSmall, name: "小", size: CGSize(width: 160, height: 160), radius: 22),
                WidgetPreviewSize(family: .systemMedium, name: "中", size: CGSize(width: 344, height: 160), radius: 22),
                WidgetPreviewSize(family: .systemLarge, name: "大", size: CGSize(width: 344, height: 344), radius: 22),
                WidgetPreviewSize(family: .systemExtraLarge, name: "特大", size: CGSize(width: 712, height: 344), radius: 22)
            ]
        }
        let bounds = UIScreen.main.bounds.size
        // 按屏幕短边估；封顶 440（最宽的 iPhone）：iPhone Duo 展开时短边 600 多，不封顶的话小号约 241 点、大号约 520 点，
        // 比主屏幕上的大一圈（播放器会话巡查发现）
        let w = min(440, min(bounds.width, bounds.height))
        let small = (w * 0.402).rounded()
        let wide = small * 2 + (w * 0.056).rounded()
        return [
            WidgetPreviewSize(family: .systemSmall, name: "小", size: CGSize(width: small, height: small), radius: 22),
            WidgetPreviewSize(family: .systemMedium, name: "中", size: CGSize(width: wide, height: small), radius: 22),
            WidgetPreviewSize(family: .systemLarge, name: "大", size: CGSize(width: wide, height: (wide * 1.047).rounded()), radius: 22)
        ]
    }
}
