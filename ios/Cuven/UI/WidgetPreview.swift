import SwiftUI
import UIKit
import WidgetKit

// MARK: - 小组件预览（sheet）
//
// 用户要求「新增小组件功能并允许在设置中预览」，后来又要「使用 sheet 样式预览小组件」（发了系统小组件库里点开 Apple TV 的那张截图）：
// 「我的」›「观看」里一行「小组件」，点开从底部弹出这一张，照系统小组件库：
// · 顶上 Cuven 图标和名字，右上角一个叉；
// · 大标题「继续观看」、一句灰色说明；
// · 中间各尺寸的预览（小、中、大，iPad 再加特大）左右翻，停在正中，两边露出相邻的、微微转开；下面圆点；
// · 最底下蓝色胶囊「添加小组件」：iOS 不让 App 自己把小组件放到主屏幕上，点了说一下怎么加（用户选的）。
// 配色跟随系统浅色 / 深色（App 自己总是深色，这一张不跟它）。画面、数据和主屏幕上的小组件是同一套
// （Shared/WidgetViews.swift、WidgetExport 写出去的那一份）；预览只看不点（翻页时不误开详情页）。
// App Group：重签改过名的自动改用（说明下面一行小字写着用的是哪个）；权限被去掉了（主屏幕上的小组件读不到数据）也说一声。

struct WidgetGallerySheet: View {
    @Environment(\.dismiss) private var dismiss
    /// 系统现在是深色（不是 App 的深色）
    @State private var dark = WidgetGallerySheet.systemDark()
    @State private var page: Int? = 0
    @State private var showHowTo = false

    var body: some View {
        let ink = GalleryInk(dark: dark)
        let sizes = WidgetPreviewSize.all
        let shelf = WidgetExport.shared.shelf ?? .empty
        GeometryReader { geo in
            let slot = min(geo.size.width * 0.66, 360)
            // 手机上几种尺寸按同一个比例缩（小号和大号的大小关系不变）；iPad 的特大号单独再缩一点放得下
            let phoneWidths: [CGFloat] = sizes.filter { $0.family != .systemExtraLarge }.map { $0.size.width }
            let widest: CGFloat = max(1, phoneWidths.max() ?? slot)
            let common: CGFloat = min(1, slot / widest)
            let scales: [CGFloat] = sizes.map { min(common, slot / $0.size.width) }
            let heights: [CGFloat] = sizes.indices.map { sizes[$0].size.height * scales[$0] }
            let height: CGFloat = heights.max() ?? 0
            VStack(spacing: 0) {
                header(ink)
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                Text("继续观看")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(ink.title)
                    .padding(.top, 36)
                    .accessibilityAddTraits(.isHeader)
                Text("接着看没看完的电影和剧集；都看完了就看看片库里最新加入的。")
                    .font(.system(size: 17))
                    .foregroundStyle(ink.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 10)
                if let note = Self.groupNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(ink.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                        .padding(.top, 8)
                }
                Spacer(minLength: 12)
                carousel(sizes: sizes, scales: scales, shelf: shelf, slot: slot, height: height, width: geo.size.width)
                dots(count: sizes.count, ink: ink)
                    .padding(.top, 22)
                Spacer(minLength: 12)
                addButton(ink)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 14)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ink.background)
        .preferredColorScheme(dark ? .dark : .light)
        .alert("添加到主屏幕", isPresented: $showHowTo) {
            Button("好", role: .cancel) {}
        } message: {
            Text("在主屏幕空白处长按，点左上角的「编辑」，选「添加小组件」，搜索「Cuven」，选好尺寸后点「添加小组件」。")
        }
    }

    /// 顶上：Cuven 图标和名字，右上角一个叉
    private func header(_ ink: GalleryInk) -> some View {
        HStack(spacing: 12) {
            Image("BrandIcon")
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            Text(verbatim: "Cuven")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(ink.title)
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(ink.title)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
    }

    /// 各尺寸的预览左右翻：停在正中，两边露出相邻的、绕竖轴微微转开、略小一点
    private func carousel(sizes: [WidgetPreviewSize], scales: [CGFloat], shelf: WidgetShelf, slot: CGFloat,
                          height: CGFloat, width: CGFloat) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(Array(sizes.enumerated()), id: \.offset) { index, size in
                    tile(size, scale: scales[index], shelf: shelf)
                        .frame(width: slot, height: height)
                        .id(index)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            content
                                .rotation3DEffect(.degrees(phase.value * -26), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
                                .scaleEffect(1 - abs(phase.value) * 0.07)
                        }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $page)
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, max(0, (width - slot) / 2), for: .scrollContent)
        .frame(height: height + 48)
    }

    /// 一个预览：按主屏幕上的实际大小画好再整体缩小（字、图、圆角的比例和主屏幕上一样）
    private func tile(_ s: WidgetPreviewSize, scale: CGFloat, shelf: WidgetShelf) -> some View {
        let shape = RoundedRectangle(cornerRadius: s.radius, style: .continuous)
        return CuvenWidgetView(shelf: shelf, family: s.family, size: s.size)
            .background(CuvenWidgetPalette(dark: dark).background)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.white.opacity(dark ? 0.08 : 0), lineWidth: 1))
            .shadow(color: Color.black.opacity(dark ? 0.5 : 0.16), radius: 18, y: 8)
            .allowsHitTesting(false)
            .frame(width: s.size.width, height: s.size.height)
            .scaleEffect(scale)
            .frame(width: s.size.width * scale, height: s.size.height * scale)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(s.name)号小组件预览")
    }

    private func dots(count: Int, ink: GalleryInk) -> some View {
        HStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { i in
                Circle()
                    .fill(i == (page ?? 0) ? ink.title : ink.dot)
                    .frame(width: 9, height: 9)
            }
        }
        .accessibilityHidden(true)
    }

    /// 蓝色胶囊「添加小组件」：点了说一下怎么加
    private func addButton(_ ink: GalleryInk) -> some View {
        Button {
            showHowTo = true
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 26, height: 26)
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(ink.accent)
                }
                Text("添加小组件")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(Capsule().fill(ink.accent))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// App Group 的情况（只在和工程里写的不一样时说一声）：一个都没有 → 主屏幕上的小组件读不到；
    /// 重签改过名 → 自动改用的是哪一个（用户要求「允许自动 App Group 覆盖，兼容重签名」）
    static var groupNote: String? {
        guard let id = WidgetStore.groupIDs.first else {
            return "重签时 App Group 权限被去掉了，主屏幕上的小组件读不到观看记录"
        }
        return id == WidgetStore.appGroup ? nil : "已自动改用重签后的 App Group：\(id)"
    }

    /// 系统的浅色 / 深色：看屏幕的（窗口那一层被 App 定成了深色）
    static func systemDark() -> Bool {
        UIScreen.main.traitCollection.userInterfaceStyle == .dark
    }
}

/// sheet 的配色（照系统小组件库：浅色浅灰底，深色近黑底；小组件比底亮一层）
private struct GalleryInk {
    let dark: Bool

    var background: Color { dark ? Color(red: 0.06, green: 0.06, blue: 0.07) : Color(red: 0.95, green: 0.95, blue: 0.96) }
    var title: Color { dark ? .white : .black }
    var secondary: Color { dark ? Color(white: 0.6) : Color(white: 0.56) }
    var dot: Color { dark ? Color(white: 0.38) : Color(white: 0.62) }
    var accent: Color { Color(red: 0.33, green: 0.71, blue: 0.91) }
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
        let w = min(bounds.width, bounds.height)
        let small = (w * 0.402).rounded()
        let wide = small * 2 + (w * 0.056).rounded()
        return [
            WidgetPreviewSize(family: .systemSmall, name: "小", size: CGSize(width: small, height: small), radius: 22),
            WidgetPreviewSize(family: .systemMedium, name: "中", size: CGSize(width: wide, height: small), radius: 22),
            WidgetPreviewSize(family: .systemLarge, name: "大", size: CGSize(width: wide, height: (wide * 1.047).rounded()), radius: 22)
        ]
    }
}
