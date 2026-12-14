import SwiftUI
import UIKit
import WidgetKit

// MARK: - 小组件的画面（主屏幕小组件和「我的」里的预览共用）
//
// 照用户发的 Apple TV 继续观看小组件：
// · 小号：右上角字标，一张 16:9 小图，下面片名、一行灰字；点哪儿都打开这一部。
// · 中号：两部并排，各自一张小图、片名、灰字。
// · 大号：顶上一张没有字的大画面（第一部）铺满，片名、灰字压在左下，白色字标在右上；底下一行一部
//   （小图、片名、灰字，行间细线从字那一列开始）。小组件越高行数越多（大画面高度不变，多出来的高度全给行）。
// · 特大（iPad）：左半边大画面，右半边一行一部。
// 右上角的 Apple tv 标换成 Cuven 字标。配色跟随系统：浅色白底黑字、深色深灰底白字，灰字两种都是中灰。
// 主屏幕「着色 / 透明」样式下图片去色（系统给字和字标上色）。
// 「我的」里的小组件页（WidgetPreview.swift）切换尺寸时要无缝形变（用户要求）：传进一个 namespace，同一部片的图、
// 片名和右上角字标在几种尺寸之间用 matchedGeometryEffect 接上（小图长成大号顶上的大画面）；主屏幕上的小组件不传，不受影响。

/// 小组件的配色（跟随系统浅色 / 深色）
struct CuvenWidgetPalette {
    let dark: Bool

    var background: Color { dark ? Color(red: 0.11, green: 0.11, blue: 0.12) : .white }
    var title: Color { dark ? .white : .black }
    var secondary: Color { dark ? Color(white: 0.56) : Color(white: 0.54) }
    var hairline: Color { dark ? Color.white.opacity(0.12) : Color.black.opacity(0.1) }
    var stroke: Color { dark ? Color.white.opacity(0.1) : Color.black.opacity(0.07) }
    var placeholder: Color { dark ? Color(white: 0.2) : Color(white: 0.9) }
}

/// 一个小组件的画面。size：小组件多大（点）；底色由外面画（小组件里是 containerBackground，预览里自己画）
struct CuvenWidgetView: View {
    let shelf: WidgetShelf
    let family: WidgetFamily
    let size: CGSize
    /// 形变用（App 里的小组件页切换尺寸时）；主屏幕上的小组件不传
    var namespace: Namespace.ID? = nil

    @Environment(\.colorScheme) private var scheme

    private static let fallbackURL = URL(string: "cuven://")!

    var body: some View {
        let p = CuvenWidgetPalette(dark: scheme == .dark)
        Group {
            if shelf.items.isEmpty {
                empty(p)
            } else {
                switch family {
                case .systemSmall:
                    small(p)
                case .systemMedium:
                    medium(p)
                case .systemExtraLarge:
                    extraLarge(p)
                default:
                    large(p)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    // MARK: 小号

    private func small(_ p: CuvenWidgetPalette) -> some View {
        let k = size.width / 158
        let pad = 15 * k
        let item = shelf.items[0]
        return VStack(alignment: .leading, spacing: 0) {
            mark(15 * k, p.title)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Spacer(minLength: 4 * k)
            thumb(item, width: size.width - pad * 2, k: k, p: p)
            Spacer(minLength: 6 * k)
            titles(item, k: k, titleSize: 14, p: p)
        }
        .padding(EdgeInsets(top: 12 * k, leading: pad, bottom: 13 * k, trailing: pad))
        .widgetURL(item.url)
    }

    // MARK: 中号

    private func medium(_ p: CuvenWidgetPalette) -> some View {
        let k = size.width / 338
        let pad = 16 * k
        let gap = 16 * k
        let column = (size.width - pad * 2 - gap) / 2
        return VStack(alignment: .leading, spacing: 0) {
            mark(15 * k, p.title)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Spacer(minLength: 4 * k)
            HStack(alignment: .top, spacing: gap) {
                ForEach(Array(shelf.items.prefix(2))) { item in
                    Link(destination: item.url ?? Self.fallbackURL) {
                        VStack(alignment: .leading, spacing: 8 * k) {
                            thumb(item, width: column, k: k, p: p)
                            titles(item, k: k, titleSize: 14, p: p)
                        }
                        .frame(width: column, alignment: .leading)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 12 * k, leading: pad, bottom: 12 * k, trailing: pad))
    }

    // MARK: 大号

    private func large(_ p: CuvenWidgetPalette) -> some View {
        let k = size.width / 338
        // 大画面的高：普通大号约占一半；更高的小组件里不再长，多出来的都给行
        let heroHeight = min(size.height * 0.53, size.width * 0.56).rounded()
        let first = shelf.items[0]
        let artWidth = (size.width * 0.3).rounded()
        let area = size.height - heroHeight - 12 * k
        let slots = Self.slots(area, row: artWidth * 9 / 16 + 18 * k)
        return VStack(spacing: 0) {
            Link(destination: first.url ?? Self.fallbackURL) {
                hero(first, width: size.width, height: heroHeight, k: k)
            }
            rows(Array(shelf.items.dropFirst().prefix(slots)), slots: slots, height: area, artWidth: artWidth, k: k, p: p)
                .padding(.vertical, 6 * k)
            Spacer(minLength: 0)
        }
    }

    // MARK: 特大（iPad）

    private func extraLarge(_ p: CuvenWidgetPalette) -> some View {
        let k = size.height / 354
        let heroWidth = (size.width * 0.5).rounded()
        let first = shelf.items[0]
        let artWidth = ((size.width - heroWidth) * 0.36).rounded()
        let area = size.height - 24 * k
        let slots = Self.slots(area, row: artWidth * 9 / 16 + 18 * k)
        return HStack(spacing: 0) {
            Link(destination: first.url ?? Self.fallbackURL) {
                hero(first, width: heroWidth, height: size.height, k: k)
            }
            rows(Array(shelf.items.dropFirst().prefix(slots)), slots: slots, height: area, artWidth: artWidth, k: k, p: p)
                .frame(width: size.width - heroWidth)
                .padding(.vertical, 12 * k)
        }
    }

    /// 能放几行。还没量出大小（宽高是 0）时 row 是 0，area / row 是 NaN 或无穷，Int() 会直接闪退：先挡掉
    private static func slots(_ area: CGFloat, row: CGFloat) -> Int {
        guard row > 0, area.isFinite, area > 0 else { return 1 }
        return max(1, Int(min(area / row, 12)))
    }

    // MARK: 一部都没有

    private func empty(_ p: CuvenWidgetPalette) -> some View {
        let k = min(size.width, size.height) / 158
        return VStack(alignment: .leading, spacing: 4 * k) {
            mark(15 * k, p.title)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Spacer(minLength: 0)
            Text("打开 Cuven 开始看片")
                .font(.system(size: 15 * k, weight: .semibold))
                .foregroundStyle(p.title)
            Text("没看完的电影和剧集会显示在这里")
                .font(.system(size: 11 * k, weight: .semibold))
                .foregroundStyle(p.secondary)
        }
        .lineLimit(2)
        .padding(16 * k)
        .widgetURL(Self.fallbackURL)
    }

    // MARK: 零件

    /// 右上角的字标（代替 Apple tv 标）
    private func mark(_ size: CGFloat, _ color: Color) -> some View {
        Text(verbatim: "Cuven")
            .font(.system(size: size, weight: .heavy))
            .tracking(-0.03 * size)
            .foregroundStyle(color)
            .widgetAccentable()
            .morph("mark", in: namespace)
            .accessibilityHidden(true)
    }

    /// 16:9 小图：圆角、一圈很淡的边、一点投影（和截图一样像一张卡）
    private func thumb(_ item: WidgetItem, width: CGFloat, k: CGFloat, p: CuvenWidgetPalette) -> some View {
        let height = (width * 9 / 16).rounded()
        let shape = RoundedRectangle(cornerRadius: 7 * k, style: .continuous)
        // 图铺在底色上、裁成圆角，框写在形变外面（形变时图跟着框伸缩）
        return p.placeholder
            .overlay {
                if let image = WidgetStore.image(item.image) {
                    Image(uiImage: image)
                        .resizable()
                        .widgetAccentedRenderingMode(.desaturated)
                        .aspectRatio(contentMode: .fill)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(p.stroke, lineWidth: 0.5))
            .morph("art-" + item.id, in: namespace)
            .frame(width: width, height: height)
            .shadow(color: Color.black.opacity(p.dark ? 0.3 : 0.14), radius: 5 * k, y: 2 * k)
            .accessibilityHidden(true)
    }

    /// 片名 + 灰字
    private func titles(_ item: WidgetItem, k: CGFloat, titleSize: CGFloat, p: CuvenWidgetPalette) -> some View {
        VStack(alignment: .leading, spacing: 2 * k) {
            Text(item.title)
                .font(.system(size: titleSize * k, weight: .semibold))
                .foregroundStyle(p.title)
            Text(item.line)
                .font(.system(size: 11 * k, weight: .semibold))
                .foregroundStyle(p.secondary)
        }
        .lineLimit(1)
        .morph("title-" + item.id, in: namespace)
        .accessibilityElement(children: .combine)
    }

    /// 大画面：没有字的剧照铺满，下半截压暗，片名和灰字压在左下，白色字标在右上
    private func hero(_ item: WidgetItem, width: CGFloat, height: CGFloat, k: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            // 大画面和小图是同一个形变（小号、中号的第一张小图长成这里的大画面）
            Color(white: 0.14)
                .overlay {
                    if let image = WidgetStore.image(item.hero) ?? WidgetStore.image(item.image) {
                        Image(uiImage: image)
                            .resizable()
                            .widgetAccentedRenderingMode(.desaturated)
                            .aspectRatio(contentMode: .fill)
                    }
                }
                .overlay {
                    LinearGradient(colors: [Color.black.opacity(0.08), Color.black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                }
                .clipped()
                .morph("art-" + item.id, in: namespace)
                .frame(width: width, height: height)
            VStack(alignment: .leading, spacing: 4 * k) {
                Text(item.title)
                    .font(.system(size: 20 * k, weight: .semibold))
                    .foregroundStyle(Color.white)
                Text(item.line)
                    .font(.system(size: 12 * k, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.72))
            }
            .lineLimit(1)
            .morph("title-" + item.id, in: namespace)
            .padding(.horizontal, 16 * k)
            .padding(.bottom, 14 * k)
            .accessibilityElement(children: .combine)
        }
        .frame(width: width, height: height)
        .overlay(alignment: .topTrailing) {
            mark(17 * k, .white)
                .padding(.top, 12 * k)
                .padding(.trailing, 16 * k)
        }
    }

    /// 一行一部：小图、片名、灰字；行间细线从字那一列开始。slots 行平分 height（不够的空着）
    private func rows(_ items: [WidgetItem], slots: Int, height: CGFloat, artWidth: CGFloat, k: CGFloat,
                      p: CuvenWidgetPalette) -> some View {
        let rowHeight = height / CGFloat(max(1, slots))
        let pad = 16 * k
        let gap = 14 * k
        return VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Link(destination: item.url ?? Self.fallbackURL) {
                    HStack(spacing: gap) {
                        thumb(item, width: artWidth, k: k, p: p)
                        titles(item, k: k, titleSize: 17, p: p)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, pad)
                    .frame(height: rowHeight)
                    .overlay(alignment: .bottom) {
                        if index < items.count - 1 {
                            Rectangle()
                                .fill(p.hairline)
                                .frame(height: 0.5)
                                .padding(.leading, pad + artWidth + gap)
                                .padding(.trailing, pad)
                        }
                    }
                }
            }
        }
    }
}

private extension View {
    /// 形变：有 namespace（App 里的小组件页）才接上，主屏幕上的小组件原样
    @ViewBuilder
    func morph(_ id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            matchedGeometryEffect(id: id, in: namespace)
        } else {
            self
        }
    }
}
