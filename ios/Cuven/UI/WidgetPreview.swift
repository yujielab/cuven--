import SwiftUI
import UIKit
import WidgetKit

// MARK: - 「我的」里的小组件预览
//
// 用户要求「新增小组件功能并允许在设置中预览」，预览直接放在「我的」页面里（不用点进去）：
// 组名「小组件」，下面小、中、大（iPad 再加特大）横着排、能左右滑，和这台设备主屏幕上的差不多大、一样的圆角。
// 配色按系统的浅色 / 深色（App 自己总是深色，这里不跟它）。画面、数据和主屏幕上的小组件是同一套
// （Shared/WidgetViews.swift、WidgetExport 写出去的那一份）；点中号、大号里的一部，和主屏幕上一样打开它的详情页。
// 重签时 App Group 权限没带上（主屏幕上的小组件读不到数据）：下面多一行说一声。

struct WidgetPreviewGroup: View {
    @Environment(\.horizontalSizeClass) private var hsc
    @Environment(\.scenePhase) private var scenePhase
    /// 系统现在是深色（不是 App 的深色）
    @State private var dark = WidgetPreviewGroup.systemDark()

    var body: some View {
        let export = WidgetExport.shared
        let shelf = export.shelf ?? .empty
        VStack(alignment: .leading, spacing: hsc == .compact ? 18 : 22) {
            Text("小组件")
                .font(.dsSectionTitle)
                .foregroundStyle(.white)
                .padding(.leading, 2)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(WidgetPreviewSize.all) { s in
                        VStack(spacing: 10) {
                            tile(s, shelf: shelf)
                            Text(s.name)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Color.white.opacity(0.55))
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            if !export.sharedAvailable {
                Text("重签时没有带上 App Group，主屏幕上的小组件读不到观看记录")
                    .font(.footnote)
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(.leading, 2)
            }
        }
        .onAppear { dark = Self.systemDark() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { dark = Self.systemDark() }
        }
    }

    private func tile(_ s: WidgetPreviewSize, shelf: WidgetShelf) -> some View {
        let shape = RoundedRectangle(cornerRadius: s.radius, style: .continuous)
        return CuvenWidgetView(shelf: shelf, family: s.family, size: s.size)
            .background(CuvenWidgetPalette(dark: dark).background)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.white.opacity(dark ? 0.08 : 0), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.35), radius: 14, y: 6)
            .environment(\.colorScheme, dark ? .dark : .light)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(s.name)号小组件预览")
    }

    /// 系统的浅色 / 深色：看屏幕的（窗口那一层被 App 定成了深色）
    static func systemDark() -> Bool {
        UIScreen.main.traitCollection.userInterfaceStyle == .dark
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
