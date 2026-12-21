import SwiftUI
import UIKit
import WidgetKit

// MARK: - 小组件的画面（主屏幕小组件和「我的」里的小组件页共用）
//
// 照用户发的 Apple TV 继续观看小组件：
// · 小号：右上角字标，一张 16:9 小图，下面片名、一行灰字；点哪儿都打开这一部。
// · 中号：两部并排，各自一张小图、片名、灰字。
// · 大号：顶上一张没有字的大画面（第一部）铺满，片名、灰字压在左下，白色字标在右上；底下一行一部
//   （小图、片名、灰字，行间细线从字那一列开始）。小组件越高行数越多（大画面高度不变，多出来的高度全给行）。
//   大画面左下的片名换成这部片的字标（海报 logo，用户要求「大卡片这个位置使用海报logo」）：最宽 190、最高 56，
//   贴着灰字的上面；没有字标的片还是片名。
// · 特大（iPad）：左半边大画面，右半边一行一部。
// 右上角的 Apple tv 标换成 Cuven 的字标，后来用户要求改成「Cuven Today」、用 Playfair Display Black 900 Italic，
// 再后来（2026-12-18）只写「Today」
// （Shared/Fonts/，OFL；App 和小组件的 Info.plist 都登记了 UIAppFonts）。配色跟随系统：浅色白底黑字、深色深灰底白字，灰字两种都是中灰。
// 主屏幕「着色 / 透明」样式下图片去色（系统给字和字标上色）。
// 片名放不下一行时换到第二行，不省略（用户要求 2026-12-18「允许换行不省略文字」）：排版时按字号、宽度量一下片名要一行还是两行，
// 小号、中号的图跟着矮一点让出那一行，大号、特大一行一部的那几行按实际高度上下居中；两行还放不下才把字缩小一点（最多缩到 85%）。
//
// 形变（用户要求小组件页换尺寸时「无缝形变」，后来又要「增强无缝衔接和过渡效果」）：几种尺寸不是各画一套，
// 而是同一套东西——每部片一张图、一块片名，一枚字标，几条细线——按尺寸算各自摆在哪、多大、看不看得见（WidgetArrangement）。
// 换尺寸时每样都连续地变过去：图的框和圆角、小图变成大画面时的压暗、片名的字号和颜色（黑字变成大画面上的白字）、字标的大小和颜色；
// 暂时用不上的那几部放在框外它「该来的」方向：小号时第二部在右边框外（换到中号从右边滑进来），
// 中号时第三部往后在下边框外（换到大号从下面升上来）。主屏幕上的小组件只画看得见的（不形变）。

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

/// 一个小组件的画面。size：小组件多大（点）；底色由外面画（小组件里是 containerBackground，小组件页里自己画）
struct CuvenWidgetView: View {
    let shelf: WidgetShelf
    let family: WidgetFamily
    let size: CGSize
    /// 小组件页：几种尺寸之间形变，暂时看不见的那几部也画出来（透明）；主屏幕上的小组件只画看得见的
    var morphing = false

    @Environment(\.colorScheme) private var scheme
    /// 主屏幕「着色 / 透明」样式（accented）：系统把不是图片的东西都按透明度画成一种颜色，
    /// 压暗大画面的黑色渐变、小图的投影会变成一层白雾，灰色占位块会变成实心亮块：这几样在这种样式下拿掉 / 压淡
    @Environment(\.widgetRenderingMode) private var renderingMode

    private static let fallbackURL = URL(string: "cuven://")!

    var body: some View {
        let p = CuvenWidgetPalette(dark: scheme == .dark)
        let accented = renderingMode == .accented
        Group {
            if shelf.items.isEmpty {
                empty(p)
            } else {
                arranged(p, accented: accented)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func arranged(_ p: CuvenWidgetPalette, accented: Bool) -> some View {
        let items = Array(shelf.items.prefix(WidgetArrangement.maxItems))
        // 第一部的字标：大号、特大的大画面上代替片名
        let logo = items.first.flatMap { WidgetStore.image($0.logo) }
        let plan = WidgetArrangement.make(family, size: size, count: items.count,
                                          logoAspect: logo.map { $0.size.width / max(1, $0.size.height) },
                                          titles: items.map(\.title))
        return ZStack(alignment: .topLeading) {
            // 图（第一部在大号、特大里是大画面）
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let piece = plan.pieces[index]
                if morphing || piece.visible > 0 {
                    WidgetArt(image: WidgetStore.image(item.image),
                              heroImage: index == 0 ? WidgetStore.image(item.hero) : nil,
                              radius: piece.radius, hero: piece.hero,
                              placeholder: accented ? Color.white.opacity(0.12) : p.placeholder, stroke: p.stroke,
                              scrim: !accented,
                              sample: item.id.hasPrefix("sample-") && !accented ? index : nil)
                        .frame(width: piece.art.width, height: piece.art.height)
                        .shadow(color: Color.black.opacity(accented ? 0 : (p.dark ? 0.3 : 0.14) * Double(1 - piece.hero)),
                                radius: 5 * plan.unit, y: 2 * plan.unit)
                        .offset(x: piece.art.minX, y: piece.art.minY)
                        .opacity(piece.visible)
                        .accessibilityHidden(true)
                }
            }
            // 行间细线
            ForEach(0..<plan.lines.count, id: \.self) { index in
                let line = plan.lines[index]
                if morphing || line.visible > 0 {
                    Rectangle()
                        .fill(p.hairline)
                        .frame(width: line.rect.width, height: 0.5)
                        .offset(x: line.rect.minX, y: line.rect.minY)
                        .opacity(line.visible)
                }
            }
            // 片名 + 灰字
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let piece = plan.pieces[index]
                if morphing || piece.visible > 0 {
                    WidgetTitles(title: item.title, line: item.line, logo: index == 0 ? logo : nil,
                                 titleSize: piece.titleSize, lineSize: piece.lineSize,
                                 spacing: piece.spacing, hero: piece.hero, dark: p.dark)
                        .frame(width: max(1, piece.text.width), alignment: .leading)
                        .offset(x: piece.text.minX, y: piece.text.minY)
                        .opacity(piece.visible)
                        // 中号往上：读屏读下面那块可以点的（片名 + 灰字），这里不再读一遍
                        .accessibilityHidden(!morphing && family != .systemSmall)
                }
            }
            // 右上角的字标（代替 Apple tv 标）
            WidgetMark(size: plan.mark.size, hero: plan.mark.hero, dark: p.dark)
                .unredacted()
                .frame(width: max(1, plan.mark.trailing), alignment: .trailing)
                .offset(y: plan.mark.top)
                .accessibilityHidden(true)
            // 中号往上：点哪一部打开哪一部（小号整个小组件一个 widgetURL）
            if !morphing && family != .systemSmall {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if let tap = plan.pieces[index].tap {
                        Link(destination: item.url ?? Self.fallbackURL) {
                            Color.white.opacity(0.001)
                        }
                        .accessibilityLabel(Text(verbatim: item.line.isEmpty ? item.title : L("\(item.title)，\(item.line)")))
                        .frame(width: tap.width, height: tap.height)
                        .offset(x: tap.minX, y: tap.minY)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .widgetURL(family == .systemSmall ? items.first?.url : nil)
    }

    // MARK: 一部都没有

    private func empty(_ p: CuvenWidgetPalette) -> some View {
        // 按小号的比例放大，但大号、特大最多放到 1.3 倍（不然字大得像标语）
        let k = min(min(size.width, size.height) / 158, 1.3)
        return VStack(alignment: .leading, spacing: 4 * k) {
            WidgetMark(size: 16 * k, hero: 0, dark: p.dark)
                .unredacted()
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            Text(L("还没有在看的影片"))
                .font(.system(size: 15 * k, weight: .semibold))
                .foregroundStyle(p.title)
            Text(L("在 Cuven 里开始播放，就会显示在这里。"))
                .font(.system(size: 11 * k, weight: .semibold))
                .foregroundStyle(p.secondary)
        }
        .lineLimit(2)
        .padding(16 * k)
        .widgetURL(Self.fallbackURL)
    }
}

// MARK: - 每种尺寸里东西摆在哪

/// 一种尺寸里每样东西的位置、大小、显隐。几种尺寸用的是同一套东西，换尺寸时每样连续地变过去
struct WidgetArrangement {
    struct Piece {
        /// 图的框
        var art: CGRect
        /// 图的圆角（大画面 0：贴着小组件的圆角）
        var radius: CGFloat
        /// 0：小图；1：大画面（压暗、片名白色大字）
        var hero: CGFloat
        /// 片名那一块的左上角和宽
        var text: CGRect
        var titleSize: CGFloat
        var lineSize: CGFloat
        var spacing: CGFloat
        /// 0…1：暂时用不上的放在框外、透明
        var visible: Double
        /// 中号往上：点这一块打开这一部
        var tap: CGRect?
    }

    struct Mark {
        /// 字标右边对齐到哪（x）
        var trailing: CGFloat
        var top: CGFloat
        var size: CGFloat
        /// 1：压在大画面上（白色）
        var hero: CGFloat
    }

    struct Line {
        var rect: CGRect
        var visible: Double
    }

    /// 继续观看最多写 6 部（WidgetExport），细线最多 6 条
    static let maxItems = 6
    static let maxLines = 6

    var pieces: [Piece]
    var mark: Mark
    var lines: [Line]
    /// 这一种尺寸的比例（投影半径跟着它）
    var unit: CGFloat

    /// logoAspect：第一部有字标时它的宽高比（大号、特大的大画面上片名换成字标，那一块高一些）
    /// titles：每部的片名（量一下要一行还是两行）
    static func make(_ family: WidgetFamily, size: CGSize, count: Int, logoAspect: CGFloat? = nil,
                     titles: [String] = []) -> WidgetArrangement {
        switch family {
        case .systemSmall: return small(size, count, titles)
        case .systemMedium: return medium(size, count, titles)
        case .systemExtraLarge: return rows(size, count, side: true, logoAspect: logoAspect, titles: titles)
        default: return rows(size, count, side: false, logoAspect: logoAspect, titles: titles)
        }
    }

    /// 第 i 部的片名要几行（最多两行）：这个字号（半粗）一行有多宽，超过 width 就是两行。量不到（没有片名、宽是 0）当一行
    static func titleLines(_ titles: [String], _ i: Int, font: CGFloat, width: CGFloat) -> Int {
        guard titles.indices.contains(i), !titles[i].isEmpty, font > 0, width > 1 else { return 1 }
        let one = (titles[i] as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: font, weight: .semibold)]).width
        return one > width - 2 ? 2 : 1
    }

    /// 大画面上字标多大：按片名字号算一格（20 号字 → 最宽 190、最高 56），字标按自己的宽高比放进去
    static func logoFit(aspect: CGFloat, titleSize: CGFloat) -> CGSize {
        guard aspect.isFinite, aspect > 0 else { return .zero }
        let width = min(titleSize * 9.5, titleSize * 2.8 * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    /// 一行字大约多高：片名多是中文（苹方），一行比 SF 的 1.19 高，真机量下来约 1.25 个字号
    private static func lh(_ font: CGFloat) -> CGFloat { font * 1.26 }

    /// 字标那一行多高（Playfair Display：上 1.082、下 0.251 个字号）
    private static func markLine(_ font: CGFloat) -> CGFloat { font * 1.333 }

    /// 片名 + 灰字那一块大约多高（片名 lines 行）
    private static func block(_ title: CGFloat, _ line: CGFloat, _ spacing: CGFloat, lines: Int = 1) -> CGFloat {
        lh(title) * CGFloat(max(1, lines)) + spacing + lh(line)
    }

    /// 能放几行。还没量出大小（宽高是 0）时 row 是 0，area / row 是 NaN 或无穷，Int() 会直接闪退：先挡掉
    static func slots(_ area: CGFloat, row: CGFloat) -> Int {
        guard row > 0, area.isFinite, area > 0 else { return 1 }
        return max(1, Int(min(area / row, 12)))
    }

    /// 小号、中号的字标顶：Playfair 的大写字母顶在它下面 6 左右，离上沿正好 16，跟两边一样
    private static let markTop: CGFloat = 10

    /// 小号、中号竖着的节奏：上面字标，中间图，下面片名 + 灰字。灰字的行框底离下沿 14（字的底再往上 2 左右，
    /// 看着跟上边、两边一样是 16，用户要求「中卡片底部要充分留白」）。图最高 16:9，放不下就截短一点
    /// （中号大约 2.1 : 1、小号 1.86 : 1），不挤掉底下的留白；高出来的地方上下平分
    private static func stack(h: CGFloat, k: CGFloat, artW: CGFloat, block: CGFloat) -> (artY: CGFloat, artH: CGFloat, textY: CGFloat) {
        let textGap = 6 * k
        let top = markTop * k + markLine(16 * k) + 4 * k
        let room = h - 14 * k - block - textGap - top
        let artH = max(1, min((artW * 9 / 16).rounded(), room.rounded(.down)))
        let artY = top + max(0, room - artH) / 2
        return (artY, artH, artY + artH + textGap)
    }

    /// 用不上的细线：放在下边框外
    private static func hiddenLines(_ size: CGSize, x: CGFloat, width: CGFloat) -> [Line] {
        (0..<maxLines).map { _ in Line(rect: CGRect(x: x, y: size.height + 24, width: max(1, width), height: 0.5), visible: 0) }
    }

    // 小号：右上角字标，中间一张小图，下面片名；第二部往后排在右边框外
    private static func small(_ size: CGSize, _ count: Int, _ titles: [String]) -> WidgetArrangement {
        let w = size.width, h = size.height
        let k = max(0.01, w / 158)
        let pad = 15 * k
        let artW = max(1, w - pad * 2)
        let t = 14 * k, l = 11 * k, s = 2 * k
        // 片名两行时图矮一点，让出那一行
        let lines = titleLines(titles, 0, font: t, width: artW)
        let (artY, artH, textY) = stack(h: h, k: k, artW: artW, block: block(t, l, s, lines: lines))
        var pieces: [Piece] = []
        for i in 0..<count {
            let x = i == 0 ? pad : w + 16 * k + CGFloat(i - 1) * (artW + 16 * k)
            pieces.append(Piece(art: CGRect(x: x, y: artY, width: artW, height: artH), radius: 7 * k, hero: 0,
                                text: CGRect(x: x, y: textY, width: artW, height: 0), titleSize: t, lineSize: l, spacing: s,
                                visible: i == 0 ? 1 : 0, tap: nil))
        }
        return WidgetArrangement(pieces: pieces, mark: Mark(trailing: w - pad, top: markTop * k, size: 16 * k, hero: 0),
                                 lines: hiddenLines(size, x: pad, width: artW), unit: k)
    }

    // 中号：两部并排；第三部往后排在下边框外。上下的节奏跟小号一样（stack）
    private static func medium(_ size: CGSize, _ count: Int, _ titles: [String]) -> WidgetArrangement {
        let w = size.width, h = size.height
        let k = max(0.01, w / 338)
        let pad = 16 * k, gap = 16 * k
        let column = max(1, (w - pad * 2 - gap) / 2)
        let t = 14 * k, l = 11 * k, s = 2 * k
        // 两部并排、图一样高：哪一部的片名要两行，两边的图都矮一点
        let lines = max(titleLines(titles, 0, font: t, width: column), titleLines(titles, 1, font: t, width: column))
        let b = block(t, l, s, lines: lines)
        let (artY, artH, textY) = stack(h: h, k: k, artW: column, block: b)
        var pieces: [Piece] = []
        for i in 0..<count {
            let x = pad + CGFloat(i % 2) * (column + gap)
            let y = i < 2 ? artY : h + 16 * k + CGFloat((i - 2) / 2) * (artH + 48 * k)
            let tap = CGRect(x: x, y: artY, width: column, height: textY - artY + b)
            pieces.append(Piece(art: CGRect(x: x, y: y, width: column, height: artH), radius: 7 * k, hero: 0,
                                text: CGRect(x: x, y: y + textY - artY, width: column, height: 0),
                                titleSize: t, lineSize: l, spacing: s, visible: i < 2 ? 1 : 0, tap: i < 2 ? tap : nil))
        }
        return WidgetArrangement(pieces: pieces, mark: Mark(trailing: w - pad, top: markTop * k, size: 16 * k, hero: 0),
                                 lines: hiddenLines(size, x: pad, width: column), unit: k)
    }

    // 大号（side = false）：顶上大画面，底下一行一部；特大（side = true）：左半边大画面，右半边一行一部。
    // 放不下的行排在下边框外
    private static func rows(_ size: CGSize, _ count: Int, side: Bool, logoAspect: CGFloat?, titles: [String]) -> WidgetArrangement {
        let w = size.width, h = size.height
        let k = max(0.01, side ? h / 354 : w / 338)
        let pad = 16 * k, gap = 14 * k
        let hero: CGRect
        let rowsX: CGFloat, rowsW: CGFloat, rowsTop: CGFloat, area: CGFloat
        if side {
            let heroW = (w * 0.5).rounded()
            hero = CGRect(x: 0, y: 0, width: heroW, height: h)
            rowsX = heroW
            rowsW = w - heroW
            rowsTop = 12 * k
            area = h - 24 * k
        } else {
            let heroH = min(h * 0.53, w * 0.56).rounded()
            hero = CGRect(x: 0, y: 0, width: w, height: heroH)
            rowsX = 0
            rowsW = w
            rowsTop = heroH + 6 * k
            area = h - heroH - 12 * k
        }
        let artW = max(1, (side ? rowsW * 0.36 : w * 0.3).rounded())
        let artH = artW * 9 / 16
        let slotCount = Self.slots(area, row: artH + 18 * k)
        let rowH = area / CGFloat(slotCount)
        let rt = 17 * k, rl = 11 * k, rs = 2 * k
        let ht = 20 * k, hl = 12 * k, hs = 4 * k
        let textX = rowsX + pad + artW + gap
        let textW = max(1, rowsX + rowsW - pad - textX)
        var pieces: [Piece] = []
        for i in 0..<count {
            if i == 0 {
                // 有字标：片名那一行换成字标（贴着灰字的上面），这一块高一些。片名要两行时按两行算
                // （有字标时片名是透明的，但还占着高度：字标贴底，照样在灰字上面）
                let heroLines = titleLines(titles, 0, font: ht, width: hero.width - pad * 2)
                let textH = Self.lh(ht) * CGFloat(heroLines)
                let titleH = logoAspect.map { max(textH, Self.logoFit(aspect: $0, titleSize: ht).height) } ?? textH
                let textY = hero.maxY - 14 * k - (titleH + hs + Self.lh(hl))
                pieces.append(Piece(art: hero, radius: 0, hero: 1,
                                    text: CGRect(x: hero.minX + pad, y: textY, width: max(1, hero.width - pad * 2), height: 0),
                                    titleSize: ht, lineSize: hl, spacing: hs, visible: 1, tap: hero))
                continue
            }
            let r = i - 1
            let top = rowsTop + CGFloat(r) * rowH
            let shown = r < slotCount
            pieces.append(Piece(art: CGRect(x: rowsX + pad, y: top + (rowH - artH) / 2, width: artW, height: artH),
                                radius: 7 * k, hero: 0,
                                text: CGRect(x: textX, y: top + (rowH - block(rt, rl, rs, lines: titleLines(titles, i, font: rt, width: textW))) / 2,
                                             width: textW, height: 0),
                                titleSize: rt, lineSize: rl, spacing: rs, visible: shown ? 1 : 0,
                                tap: shown ? CGRect(x: rowsX, y: top, width: rowsW, height: rowH) : nil))
        }
        let shownRows = min(slotCount, max(0, count - 1))
        let lines = (0..<maxLines).map { r -> Line in
            Line(rect: CGRect(x: textX, y: rowsTop + CGFloat(r + 1) * rowH - 0.25, width: textW, height: 0.5),
                 visible: r < shownRows - 1 ? 1 : 0)
        }
        return WidgetArrangement(pieces: pieces, mark: Mark(trailing: hero.maxX - pad, top: 12 * k, size: 18 * k, hero: 1),
                                 lines: lines, unit: k)
    }
}

// MARK: - 零件（能连续变的）

/// 一张图：小图（圆角、一圈很淡的边）↔ 大画面（换成没有字的那张、下半截压暗）。圆角和「是不是大画面」都能连续地变
private struct WidgetArt: View, Animatable {
    let image: UIImage?
    let heroImage: UIImage?
    var radius: CGFloat
    var hero: CGFloat
    let placeholder: Color
    let stroke: Color
    /// 大画面下半截压暗（着色样式下不画，见 CuvenWidgetView.renderingMode）
    var scrim = true
    /// 示例（系统小组件库里预览、还没数据时）：没有图，画一块电影感的渐变代替灰块（HIG：预览要像真的）
    var sample: Int? = nil

    /// 示例用的几种渐变：偏暗、低饱和，像海报的底色
    private static let sampleGradients: [[Color]] = [
        [Color(red: 0.16, green: 0.22, blue: 0.38), Color(red: 0.55, green: 0.38, blue: 0.30)],
        [Color(red: 0.10, green: 0.28, blue: 0.30), Color(red: 0.56, green: 0.66, blue: 0.56)],
        [Color(red: 0.28, green: 0.16, blue: 0.30), Color(red: 0.84, green: 0.48, blue: 0.36)],
        [Color(red: 0.12, green: 0.14, blue: 0.18), Color(red: 0.40, green: 0.46, blue: 0.58)],
        [Color(red: 0.30, green: 0.22, blue: 0.12), Color(red: 0.80, green: 0.62, blue: 0.38)],
        [Color(red: 0.08, green: 0.20, blue: 0.22), Color(red: 0.30, green: 0.52, blue: 0.62)],
    ]

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(radius, hero) }
        set {
            radius = newValue.first
            hero = newValue.second
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: max(0, radius), style: .continuous)
        let h = Double(min(1, max(0, hero)))
        return placeholder
            .overlay {
                if image == nil, let sample {
                    let colors = Self.sampleGradients[sample % Self.sampleGradients.count]
                    LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .widgetAccentedRenderingMode(.desaturated)
                        .aspectRatio(contentMode: .fill)
                        .opacity(heroImage == nil ? 1 : 1 - h)
                }
            }
            .overlay {
                if let heroImage {
                    Image(uiImage: heroImage)
                        .resizable()
                        .widgetAccentedRenderingMode(.desaturated)
                        .aspectRatio(contentMode: .fill)
                        .opacity(h)
                }
            }
            .overlay {
                if scrim {
                    LinearGradient(colors: [Color.black.opacity(0.08), Color.black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                        .opacity(h)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(stroke.opacity(1 - h), lineWidth: 0.5))
    }
}

/// 片名 + 灰字：字号、两行的间距、颜色（小图下面的黑字 / 灰字 ↔ 大画面上的白字 / 白色 72%）都能连续地变
private struct WidgetTitles: View, Animatable {
    let title: String
    let line: String
    /// 片名字标（只有第一部有）：大画面上代替片名；变回小图时字标淡掉、占的高度收起来，片名淡回来
    let logo: UIImage?
    var titleSize: CGFloat
    var lineSize: CGFloat
    var spacing: CGFloat
    var hero: CGFloat
    let dark: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(titleSize, lineSize), AnimatablePair(spacing, hero)) }
        set {
            titleSize = newValue.first.first
            lineSize = newValue.first.second
            spacing = newValue.second.first
            hero = newValue.second.second
        }
    }

    var body: some View {
        let h = Double(min(1, max(0, hero)))
        let titleBase: Double = dark ? 1 : 0
        let lineBase: Double = dark ? 0.56 : 0.54
        return VStack(alignment: .leading, spacing: max(0, spacing)) {
            ZStack(alignment: .bottomLeading) {
                // 放不下一行就换行（最多两行，不省略）；两行还放不下才缩小一点
                Text(title)
                    .font(.system(size: max(1, titleSize), weight: .semibold))
                    .foregroundStyle(Color(white: titleBase + (1 - titleBase) * h))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .multilineTextAlignment(.leading)
                    .opacity(logo == nil ? 1 : 1 - h)
                if let logo {
                    let fit = WidgetArrangement.logoFit(aspect: logo.size.width / max(1, logo.size.height),
                                                        titleSize: max(1, titleSize))
                    Color.clear
                        .frame(width: fit.width, height: fit.height * CGFloat(h))
                        .overlay(alignment: .bottomLeading) {
                            Image(uiImage: logo)
                                .resizable()
                                .widgetAccentedRenderingMode(.desaturated)
                                .frame(width: fit.width, height: fit.height)
                                .accessibilityLabel(Text(title))
                        }
                        .opacity(h)
                }
            }
            Text(line)
                .font(.system(size: max(1, lineSize), weight: .semibold))
                .foregroundStyle(Color(white: lineBase + (1 - lineBase) * h).opacity(1 - 0.28 * h))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 右上角的字标「Today」（Playfair Display Black 900 Italic）：大小和颜色（白底上的黑 ↔ 大画面上的白）都能连续地变
private struct WidgetMark: View, Animatable {
    var size: CGFloat
    var hero: CGFloat
    let dark: Bool

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(size, hero) }
        set {
            size = newValue.first
            hero = newValue.second
        }
    }

    var body: some View {
        let h = Double(min(1, max(0, hero)))
        let base: Double = dark ? 1 : 0
        return Text(verbatim: "Today")
            .font(.custom("PlayfairDisplay-BlackItalic", fixedSize: max(1, size)))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(Color(white: base + (1 - base) * h))
            .widgetAccentable()
    }
}
