import SwiftUI
import UIKit

// MARK: - 直播首页（用户要求 2026-12-18：进直播页先选国家和地区、之后能改；照 Apple Newsroom 的版式重新设计）
//
// 参考图（Newsroom，App 是深色的，照它的深色样式）：
// · 顶上：大标题「直播」，右边一颗国家和地区（国旗、名字、⌄，点开改）和一颗「搜索」——Newsroom 的「Newsroom ⌄ 🔍 Search」；
// · 头条：一整块大图（频道只有台标：台标放大，底下铺一片按台标颜色调的渐变），压在上面一枚彩色分类胶囊、粗体大字台名、
//   一行灰字，下面一颗深色胶囊「立即观看」——Newsroom 那张「ENVIRONMENT」头条；
// · 「精选频道」：居中的标题、横着翻的大圆角卡（后一张露一点边）、左边页码点、右边一对圆形的上一张 / 下一张，
//   下面居中台名和一行灰字——Newsroom 的「Photo Spotlight」；
// · 收藏的、看过的：两排小卡；
// · 分类：一排胶囊；下面一张张大圆角卡（上面台标块，下面小字分类、粗体台名、一行灰字）——Newsroom 的新闻卡。
// 选国家和地区（参考图：圆形国旗、名字、右边单选圈、细线分隔、右上角 ×）：LiveRegionPicker。

// MARK: - 台标的颜色

/// 台标长什么样：本身偏深（黑字的台标）要垫浅底才看得见；彩色的取它最鲜艳的那个色相，铺成深色渐变
struct LiveLogoLook: Equatable, Sendable {
    let dark: Bool
    let hue: Double?
}

@MainActor
enum LiveLogoTone {
    private static var cache: [URL: LiveLogoLook] = [:]

    static func cached(_ url: URL?) -> LiveLogoLook? { url.flatMap { cache[$0] } }

    /// 取一次就记住（同一个台标在头条、精选、卡片里各出现一次）
    static func look(_ url: URL) async -> LiveLogoLook? {
        if let c = cache[url] { return c }
        guard let img = await ImagePipeline.shared.image(url, maxPixel: 64) else { return nil }
        let look = await Task.detached(priority: .utility) { LiveLogoTone.analyze(img) }.value
        if let look { cache[url] = look }
        return look
    }

    /// 缩成 32 × 32：不透明的像素里算平均亮度，有颜色的按饱和度 × 亮度加权求色相（色相按角度平均）
    nonisolated static func analyze(_ img: UIImage) -> LiveLogoLook? {
        guard let cg = img.cgImage else { return nil }
        let w = 32, h = 32
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var lum = 0.0, opaque = 0.0, sx = 0.0, sy = 0.0, sw = 0.0
        for i in 0..<(w * h) {
            let a = Double(px[i * 4 + 3]) / 255
            guard a > 0.5 else { continue }
            let r = Double(px[i * 4]) / 255 / a, g = Double(px[i * 4 + 1]) / 255 / a, b = Double(px[i * 4 + 2]) / 255 / a
            let mx = max(r, g, b), mn = min(r, g, b)
            lum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            opaque += 1
            let sat = mx > 0 ? (mx - mn) / mx : 0
            guard sat > 0.25, mx > 0.25 else { continue }
            let d = mx - mn
            var hue: Double
            if mx == r { hue = (g - b) / d } else if mx == g { hue = (b - r) / d + 2 } else { hue = (r - g) / d + 4 }
            hue /= 6
            if hue < 0 { hue += 1 }
            let weight = sat * mx
            sx += cos(hue * 2 * .pi) * weight
            sy += sin(hue * 2 * .pi) * weight
            sw += weight
        }
        guard opaque > 8 else { return nil }
        var hue: Double?
        if sw > opaque * 0.06 {
            var h = atan2(sy, sx) / (2 * .pi)
            if h < 0 { h += 1 }
            hue = h
        }
        return LiveLogoLook(dark: lum / opaque < 0.32, hue: hue)
    }
}

/// 台标块：底下一片渐变（深色台标垫浅底；彩色的按色相铺深色渐变；没取到就是中性深灰），台标居中按比例缩
struct LiveLogoStage: View {
    let channel: LiveChannel
    let look: LiveLogoLook?
    /// 台标占这块的多大（宽、高各占的比例）
    var logoFraction: CGFloat = 0.5
    /// false：底色由外面画（头条把底色铺进侧边那一列，台标还在安全区里居中）
    var drawsBackground = true

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if drawsBackground { Self.backdrop(look) }
                if let url = channel.logo {
                    RemoteImage(url: url, maxPixel: max(geo.size.width, geo.size.height) * 2, contentMode: .fit, placeholder: .clear)
                        .frame(width: geo.size.width * logoFraction, height: geo.size.height * logoFraction)
                        .shadow(color: .black.opacity(look?.dark == true ? 0 : 0.25), radius: 12, y: 4)
                } else {
                    Text(String(channel.name.prefix(2)))
                        .font(.system(size: max(18, geo.size.height * 0.22), weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .accessibilityHidden(true)
    }

    static func backdrop(_ look: LiveLogoLook?) -> LinearGradient {
        if look?.dark == true {
            return LinearGradient(colors: [Color(white: 0.96), Color(white: 0.84)], startPoint: .top, endPoint: .bottom)
        }
        if let h = look?.hue {
            return LinearGradient(colors: [Color(hue: h, saturation: 0.55, brightness: 0.46), Color(hue: h, saturation: 0.62, brightness: 0.2)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        return LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)], startPoint: .top, endPoint: .bottom)
    }
}

// MARK: - 小零件

/// 圆形国旗：circle-flags（HatScripts，MIT，许可见 Resources/Flags/circle-flags-LICENSE.md；用户要求 2026-12-19
/// 「直播国家图标资源使用 circle-flags」）。265 面两字母国家和地区预先渲染成 96 × 96 的 PNG（flag-xx@3x.png），不走网络；
/// 没有那一面的（少见的代码）退回国旗表情放大、裁成圆；「所有国家和地区」是地球。
/// 外面包一圈圆形液态玻璃（用户要求「记得用圆形液态玻璃包裹」）：国旗往里收一点，四周露出一圈玻璃
struct LiveFlagCircle: View {
    let code: String?
    var size: CGFloat = 30
    /// 白色面板（选国家和地区那一页）上：退回的底色、地球用深色
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // 玻璃圈的厚度：30 点的国旗约 2.7 点，20 点的约 2 点
        let ring = max(2, (size * 0.09).rounded(.toNearestOrAwayFromZero))
        let inner = size - ring * 2
        ZStack {
            if let code, code.count == 2, let img = Self.image(code) {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                Circle().fill(scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.1))
                if let code, code.count == 2 {
                    Text(liveFlag(code))
                        .font(.system(size: inner * 1.45))
                        .fixedSize()
                } else {
                    Image(systemName: "globe")
                        .font(.system(size: inner * 0.6, weight: .medium))
                        .foregroundStyle(scheme == .light ? Color(white: 0.25) : Color.white)
                }
            }
        }
        .frame(width: inner, height: inner)
        .clipShape(Circle())
        .padding(ring)
        .glassEffect(.regular, in: Circle())
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// circle-flags 里的那一面（文件名是小写代码；英国 UK / GB 两个都有）
    static func image(_ code: String) -> UIImage? {
        UIImage(named: "flag-" + code.lowercased())
    }
}

extension LiveChannel {
    /// 分类的名字（表里写中文，英文界面再换成英文）：iptv-org 的分类是英文代码；没收录的原样
    static func categoryName(_ g: String) -> String {
        let names: [String: String] = [
            "news": "新闻", "general": "综合", "sports": "体育", "entertainment": "娱乐", "music": "音乐", "kids": "少儿",
            "movies": "电影", "documentary": "纪录片", "religious": "宗教", "business": "财经", "lifestyle": "生活",
            "culture": "文化", "education": "教育", "animation": "动画", "classic": "经典", "comedy": "喜剧", "cooking": "美食",
            "family": "家庭", "legislative": "议会", "outdoor": "户外", "relax": "休闲", "science": "科学", "series": "剧集",
            "shop": "购物", "travel": "旅行", "weather": "天气", "auto": "汽车", "vod": "点播", "public": "公共", "local": "地方",
        ]
        guard let name = names[g.lowercased()] else { return g }
        return L10n.t(name)
    }

    /// 头条那枚分类胶囊的颜色（Newsroom 每一类一种颜色）
    static func categoryColor(_ g: String?) -> Color {
        switch (g ?? "").lowercased() {
        case "news": Color(red: 0.84, green: 0.22, blue: 0.2)
        case "sports", "outdoor": Color(red: 0.36, green: 0.55, blue: 0.22)
        case "music": Color(red: 0.62, green: 0.3, blue: 0.86)
        case "kids", "animation", "family": Color(red: 0.93, green: 0.52, blue: 0.13)
        case "movies", "series", "classic": Color(red: 0.36, green: 0.36, blue: 0.86)
        case "documentary", "science", "education", "culture": Color(red: 0.13, green: 0.58, blue: 0.62)
        case "business", "legislative", "weather": Color(red: 0.15, green: 0.45, blue: 0.85)
        case "entertainment", "comedy", "lifestyle": Color(red: 0.88, green: 0.27, blue: 0.52)
        default: Color(white: 0.34)
        }
    }

    /// 卡片最下面那行：国家或地区 · 画质（都没有就是「直播」）
    var cardMeta: String {
        let s = [Self.regionName(c), qualityLabel].compactMap { $0 }.joined(separator: " · ")
        return s.isEmpty ? L("直播") : s
    }
}

/// 一个地区（或「所有国家和地区」）在按钮、标题里的名字
func liveRegionTitle(_ code: String?) -> String {
    guard let code, code != LiveStore.allRegions else { return L("所有国家和地区") }
    return LiveChannel.regionName(code) ?? code
}

// MARK: - 卡片

/// 频道卡（照 Newsroom 的新闻卡）：上面 16 : 9 台标块，下面小字分类、粗体台名、一行灰字
struct LiveChannelCard: View {
    let channel: LiveChannel
    /// 收藏、看过那两排里的小卡
    var compact = false
    @State private var look: LiveLogoLook?

    var body: some View {
        let radius: CGFloat = compact ? 20 : 28
        VStack(alignment: .leading, spacing: 0) {
            LiveLogoStage(channel: channel, look: look ?? LiveLogoTone.cached(channel.logo), logoFraction: 0.5)
                .aspectRatio(16 / 9, contentMode: .fit)
            VStack(alignment: .leading, spacing: compact ? 5 : 8) {
                if let g = channel.categories.first {
                    Text(LiveChannel.categoryName(g))
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(DSInk.tertiary)
                        .lineLimit(1)
                }
                Text(channel.name)
                    .font(compact ? .headline : .title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Label {
                    Text(channel.cardMeta)
                } icon: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
                .font(compact ? .footnote : .subheadline)
                .foregroundStyle(DSInk.tertiary)
                .lineLimit(1)
            }
            .padding(.horizontal, compact ? 14 : 22)
            .padding(.top, compact ? 12 : 18)
            .padding(.bottom, compact ? 14 : 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(white: 0.11))
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([channel.name, channel.categories.first.map(LiveChannel.categoryName), channel.cardMeta].compactMap { $0 }.joined(separator: L("，")))
        .accessibilityAddTraits(.isButton)
        .hoverEffect(.lift)
        .task(id: channel.logo) {
            guard let url = channel.logo, look == nil else { return }
            look = await LiveLogoTone.look(url)
        }
    }
}

/// 头条（照 Newsroom 的「ENVIRONMENT」那张）：一整块台标图，往下渐隐到黑；压在上面分类胶囊、大字台名、一行灰字；
/// 下面一颗深色胶囊「立即观看」
struct LiveHero: View {
    let channel: LiveChannel
    let context: [String]
    let metrics: DSMetrics
    @State private var look: LiveLogoLook?
    /// 大字台名跟着系统的「更大字体」放大（放不下时 minimumScaleFactor 再缩回去）
    @ScaledMetric(relativeTo: .largeTitle) private var titleScale: CGFloat = 1

    var body: some View {
        let height = min(max(metrics.width * (metrics.wide ? 0.42 : 0.78), 300), 520)
        let tone = look ?? LiveLogoTone.cached(channel.logo)
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                LiveLogoStage(channel: channel, look: tone, logoFraction: metrics.wide ? 0.34 : 0.46, drawsBackground: false)
                    .frame(height: height)
                // 往下渐黑也铺进侧边那一列（和底色一起，那一列跟着页面一起渐黑）
                LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: .black.opacity(0.75), location: 0.78), .init(color: .black, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .padding(.leading, -metrics.leadingInset)
                    .padding(.trailing, -metrics.trailingInset)
                VStack(alignment: .leading, spacing: 12) {
                    if let g = channel.categories.first {
                        Text(LiveChannel.categoryName(g))
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(LiveChannel.categoryColor(g), in: Capsule())
                    }
                    Text(channel.name)
                        .font(.system(size: (metrics.wide ? 46 : 34) * titleScale, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.5)
                    Text(channel.cardMeta)
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.horizontal, metrics.margin)
                .padding(.bottom, 8)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            // 底色铺满整宽：连同 iPhone Duo 折起时侧边那一列、iPhone 横着时两边的安全区
            // （用户要求 2026-12-18「允许颜色扩展出边界」；和 DSShelf 一样按安全区往外伸）。台标、字、按钮还在安全区里
            .background {
                LiveLogoStage.backdrop(tone)
                    .padding(.leading, -metrics.leadingInset)
                    .padding(.trailing, -metrics.trailingInset)
            }
            NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: channel.id, context: context))) {
                Label(L("立即观看"), systemImage: "play.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 26)
                    .frame(minHeight: 50)
                    .background(Color(white: 0.15), in: Capsule())
            }
            .buttonStyle(PressableStyle())
            .liveFavoriteMenu(channel)
            .accessibilityLabel(L("立即观看 \(channel.name)"))
            .padding(.horizontal, metrics.margin)
            .padding(.top, 20)
        }
        .task(id: channel.logo) {
            guard let url = channel.logo, look == nil else { return }
            look = await LiveLogoTone.look(url)
        }
    }
}

/// 「精选频道」（照 Newsroom 的「Photo Spotlight」）：居中标题；横着翻的大圆角卡，后一张露一点边；
/// 左边页码点、右边上一张 / 下一张；下面居中台名和一行灰字
struct LiveSpotlight: View {
    let channels: [LiveChannel]
    let metrics: DSMetrics
    @State private var current: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ids = channels.map(\.id)
        let index = current.flatMap { ids.firstIndex(of: $0) } ?? 0
        let cardW = min(metrics.width - metrics.margin * 2 - 28, metrics.wide ? 520 : 400)
        VStack(spacing: 22) {
            Text(L("精选频道"))
                .font(.title.bold())
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(channels) { ch in
                        NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: ids))) {
                            LiveSpotCard(channel: ch)
                                .frame(width: cardW, height: cardW * 0.8)
                        }
                        .buttonStyle(PressableStyle())
                        .liveFavoriteMenu(ch)
                        .id(ch.id)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, metrics.margin, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $current)
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    ForEach(Array(ids.enumerated()), id: \.offset) { i, _ in
                        Circle()
                            .fill(i == index ? Color.white : Color.white.opacity(0.28))
                            .frame(width: 8, height: 8)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("第 \(index + 1) 个，共 \(ids.count) 个"))
                Spacer(minLength: 0)
                arrow("chevron.left", L("上一个"), enabled: index > 0) { go(index - 1, ids) }
                arrow("chevron.right", L("下一个"), enabled: index < ids.count - 1) { go(index + 1, ids) }
            }
            .padding(.horizontal, metrics.margin)
            if channels.indices.contains(index) {
                let ch = channels[index]
                VStack(spacing: 6) {
                    Text(ch.name)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text([ch.categories.first.map(LiveChannel.categoryName), ch.cardMeta].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(DSInk.secondary)
                        .lineLimit(1)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, metrics.margin)
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: index)
            }
        }
    }

    private func go(_ i: Int, _ ids: [String]) {
        guard ids.indices.contains(i) else { return }
        Haptics.selection()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy) { current = ids[i] }
    }

    private func arrow(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(enabled ? Color.white : Color.white.opacity(0.3))
                .frame(width: 52, height: 52)
                .background(Color(white: 0.15), in: Circle())
        }
        .buttonStyle(PressableStyle())
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// 精选里的一张：整张是台标块，圆角大一些
private struct LiveSpotCard: View {
    let channel: LiveChannel
    @State private var look: LiveLogoLook?

    var body: some View {
        LiveLogoStage(channel: channel, look: look ?? LiveLogoTone.cached(channel.logo), logoFraction: 0.46)
            .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([channel.name, channel.cardMeta].joined(separator: L("，")))
            .accessibilityAddTraits(.isButton)
            .hoverEffect(.lift)
            .task(id: channel.logo) {
                guard let url = channel.logo, look == nil else { return }
                look = await LiveLogoTone.look(url)
            }
    }
}

// MARK: - 选国家和地区（参考图 2026-12-19：白色面板、大标题、胶囊搜索、大行距圆形国旗、打勾、白圆钮 ×）

/// 选国家和地区（第一次进直播、点顶上那颗按钮）。照用户给的参考图改（2026-12-19「参考UI以改进cuven」）：
/// 白色面板；左对齐的大粗标题和一行灰字；细灰边的胶囊搜索框；一行一个圆形国旗 + 名字（大字、行距宽、没有分隔线），按拼音排，
/// 在用的那一个后面打勾。右上角白色圆钮的叉；iPhone Duo 折起时叉放进侧边那一列（对着状态栏的中线，在状态栏下面，参考图就是这样）
struct LiveRegionPicker: View {
    private let store = LiveStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var chosen: String?
    @FocusState private var searchFocused: Bool

    private static let ink = Color.black
    private static let secondary = Color(white: 0.4)
    private static let tertiary = Color(white: 0.56)

    /// 这台设备所在的地区（频道表里有才算）：排最前
    private var here: String? {
        guard let code = Locale.current.region?.identifier, store.regions.contains(where: { $0.key == code }) else { return nil }
        return code
    }

    /// 按名字排，照界面语言：中文按拼音（参考图那样），英文按字母；同名的按代码
    private var sorted: [LiveCount] {
        let locale = L10n.locale
        return store.regions.sorted { a, b in
            let r = liveRegionTitle(a.key).compare(liveRegionTitle(b.key), locale: locale)
            return r == .orderedSame ? a.key < b.key : r == .orderedAscending
        }
    }

    var body: some View {
        let selected = chosen ?? store.region
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let english = Locale(identifier: "en")
        let matches: (String) -> Bool = { code in
            q.isEmpty || code.lowercased() == q || liveRegionTitle(code).lowercased().contains(q)
                || (english.localizedString(forRegionCode: code)?.lowercased().contains(q) ?? false)
        }
        let list = sorted.filter { ($0.key != here || !q.isEmpty) && matches($0.key) }
        GeometryReader { geo in
            let ins = geo.safeAreaInsets
            let column: HorizontalEdge? = DuoLayout.hasSideColumn(leading: ins.leading, trailing: ins.trailing)
                ? (ins.trailing > ins.leading ? .trailing : .leading) : nil
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(L("选择国家和地区"))
                        .font(.largeTitle.bold())
                        .foregroundStyle(Self.ink)
                        .padding(.top, 72)
                        .accessibilityAddTraits(.isHeader)
                    Text(L("直播页会优先显示所选地区的频道。你可以随时在直播页顶部更改。"))
                        .font(.body)
                        .foregroundStyle(Self.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 12)
                    searchField
                        .padding(.top, 36)
                        .padding(.bottom, 6)
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if q.isEmpty {
                            if let here { row(here, note: L("你所在的地区"), selected: selected) }
                            row(LiveStore.allRegions, selected: selected)
                        }
                        ForEach(list) { r in
                            row(r.key, selected: selected)
                        }
                        if !q.isEmpty, list.isEmpty {
                            Text(L("没有找到「\(query.trimmingCharacters(in: .whitespaces))」"))
                                .font(.body)
                                .foregroundStyle(Self.tertiary)
                                .padding(.vertical, 24)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 40)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.immediately)
            .overlay { closeButton(column: column, ins: ins, sheetTop: geo.frame(in: .global).minY - ins.top) }
        }
        .background(Color.white.ignoresSafeArea())
        .environment(\.colorScheme, .light)
    }

    /// 右上角白色圆钮的叉（和「报告问题」那一页同一个样子）。iPhone Duo 折起：放进侧边那一列，中线对着状态栏（DuoRail），
    /// 高低照系统返回钮的位置（窗口顶上安全区往下 172 点，刷视频页也这么摆），参考图里叉就在状态栏下面
    @ViewBuilder
    private func closeButton(column: HorizontalEdge?, ins: EdgeInsets, sheetTop: CGFloat) -> some View {
        let button = Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(Self.ink)
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.white))
                .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.12), radius: 10, y: 4)
        }
        .buttonStyle(PressableStyle())
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(L("关闭"))
        if let column {
            let slot = column == .trailing ? (DuoRail.shared.fromTrailing ?? ins.trailing / 2) * 2 : ins.leading
            button
                .frame(width: slot)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: column == .trailing ? .topTrailing : .topLeading)
                .padding(.top, max(12, Self.windowTop + 172 - sheetTop))
                .ignoresSafeArea()
        } else {
            button
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 14)
                .padding(.trailing, 16)
        }
    }

    /// 窗口顶上的安全区（不算导航栏）
    private static var windowTop: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.keyWindow?.safeAreaInsets.top ?? 0
    }

    /// 细灰边的胶囊；点进去边变深
    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(Color(white: 0.2))
                .accessibilityHidden(true)
            TextField(L("搜索国家或地区"), text: $query)
                .font(.body)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .foregroundStyle(Self.ink)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Self.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("清除"))
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .background(Capsule().fill(Color.white))
        .overlay {
            Capsule().strokeBorder(searchFocused ? Color.black.opacity(0.85) : Color(white: 0.6), lineWidth: searchFocused ? 1.5 : 1)
        }
        .contentShape(Capsule())
        .onTapGesture { searchFocused = true }
        .animation(.snappy(duration: 0.2), value: searchFocused)
    }

    /// 一行：圆形国旗 + 名字（20 点）；在用的那一个后面打勾；note 是名字下面的一行小灰字（「你所在的地区」）
    private func row(_ code: String, note: String? = nil, selected: String?) -> some View {
        let on = selected == code
        let title = liveRegionTitle(code)
        return Button {
            pick(code)
        } label: {
            HStack(spacing: 14) {
                LiveFlagCircle(code: code == LiveStore.allRegions ? nil : code, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.title3)
                        .foregroundStyle(Self.ink)
                        .lineLimit(1)
                    if let note {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(Self.tertiary)
                    }
                }
                Spacer(minLength: 8)
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Self.ink)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .padding(.vertical, 17)
            .contentShape(Rectangle())
        }
        .buttonStyle(LiveRegionRowStyle())
        .accessibilityLabel(note.map { L("\(title)，\($0)") } ?? title)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    private func pick(_ code: String) {
        Haptics.selection()
        withAnimation(.snappy) { chosen = code }
        store.setRegion(code)
        // 让人看到勾打上了再收起
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            dismiss()
        }
    }
}

/// 选国家和地区那一行按下去：垫一块很淡的灰（往两边多出一点），不缩放
private struct LiveRegionRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.black.opacity(configuration.isPressed ? 0.05 : 0))
                    .padding(.horizontal, -12)
            }
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - 直播首页

struct LiveHomeView: View {
    private let store = LiveStore.shared
    @State private var query = ""
    @State private var searching = false
    @State private var picking = false
    @State private var category: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width, leadingInset: geo.safeAreaInsets.leading, trailingInset: geo.safeAreaInsets.trailing, height: geo.size.height)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if store.access == .denied {
                        ContentUnavailableView(L("直播不可用"), systemImage: "dot.radiowaves.left.and.right",
                                               description: Text(L("此账户无法观看直播。")))
                            .frame(minHeight: 320)
                    } else if store.channels.isEmpty {
                        if let f = store.failure, !store.loading {
                            ContentUnavailableView {
                                Label(L("无法载入频道"), systemImage: "wifi.exclamationmark")
                            } description: {
                                Text(L10n.t(f))
                            } actions: {
                                Button(L("重试")) { Task { await store.refresh() } }.buttonStyle(.bordered)
                            }
                            .frame(minHeight: 320)
                        } else {
                            ProgressView(L("正在载入频道…")).frame(maxWidth: .infinity, minHeight: 320)
                        }
                    } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                        searchResults(m)
                    } else if store.region == nil {
                        ContentUnavailableView {
                            Label(L("先选择国家和地区"), systemImage: "globe")
                        } description: {
                            Text(L("直播页会优先显示所选地区的频道。"))
                        } actions: {
                            Button(L("选择国家和地区")) { picking = true }
                                .buttonStyle(.borderedProminent)
                                .tint(.white)
                                .foregroundStyle(.black)
                        }
                        .frame(minHeight: 360)
                    } else {
                        page(m)
                    }
                }
                .padding(.bottom, 48)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(Color.black)
        .navigationTitle(L("直播"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    picking = true
                } label: {
                    HStack(spacing: 6) {
                        if let r = store.region, r != LiveStore.allRegions {
                            LiveFlagCircle(code: r, size: 20)
                        } else {
                            Image(systemName: "globe")
                        }
                        Text(store.region.map { $0 == LiveStore.allRegions ? L("全部") : liveRegionTitle($0) } ?? L("选择地区"))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                    }
                }
                .accessibilityLabel(L("国家和地区：\(store.region.map { liveRegionTitle($0) } ?? L("未选择"))"))
                .accessibilityHint(L("更改直播页的国家和地区"))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    searching = true
                } label: {
                    Label(L("搜索"), systemImage: "magnifyingglass")
                        .labelStyle(.titleAndIcon)
                }
            }
        }
        .searchable(text: $query, isPresented: $searching, prompt: L("搜索频道"))
        .sheet(isPresented: $picking) {
            LiveRegionPicker()
                .interactiveDismissDisabled(store.region == nil)
                .presentationDragIndicator(.visible)
        }
        .task { await store.refreshIfNeeded() }
        .refreshable { await store.refresh() }
        // 第一次进来（还没选过）：频道表一到就请人先选国家和地区
        .onAppear { askRegionIfNeeded() }
        .onChange(of: store.regions.count) { _, _ in askRegionIfNeeded() }
        .onChange(of: store.region) { _, _ in category = nil }
        .background {
            LiveShortcut(L("刷新"), "r", modifiers: .command) { Task { await store.refresh() } }
        }
    }

    private func askRegionIfNeeded() {
        guard store.region == nil, store.access != .denied, !store.regions.isEmpty, !picking else { return }
        picking = true
    }

    // MARK: 页面

    @ViewBuilder
    private func page(_ m: DSMetrics) -> some View {
        let list = store.regionChannels
        let featured = store.featuredChannels()
        let listIDs = list.map(\.id)
        if let hero = featured.first {
            LiveHero(channel: hero, context: featured.map(\.id), metrics: m)
        }
        if featured.count > 2 {
            LiveSpotlight(channels: Array(featured.dropFirst()), metrics: m)
                .padding(.top, m.shelfGap)
        }
        let fav = store.favorites.compactMap { store.channel($0) }
        let recent = store.recents.compactMap { store.channel($0) }
        if !fav.isEmpty { shelf(L("收藏的频道"), fav, filter: .favorites, m).padding(.top, m.shelfGap) }
        if !recent.isEmpty { shelf(L("最近看过"), recent, filter: .recents, m).padding(.top, m.shelfGap) }
        allChannels(list, ids: listIDs, m)
            .padding(.top, m.shelfGap)
        Text(L("\(liveRegionTitle(store.region)) · \(list.count.formatted()) 个频道"))
            .font(.footnote)
            .foregroundStyle(DSInk.tertiary)
            .padding(.horizontal, m.margin)
            .padding(.top, 28)
    }

    private func shelf(_ title: String, _ list: [LiveChannel], filter: LiveFilter, _ m: DSMetrics) -> some View {
        let ids = list.map(\.id)
        return DSSection(title: title, metrics: m, route: .liveList(filter)) {
            DSShelf(metrics: m) {
                ForEach(list.prefix(30)) { ch in
                    NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: ids))) {
                        LiveChannelCard(channel: ch, compact: true)
                            .frame(width: m.wide ? 260 : 220)
                    }
                    .buttonStyle(PressableStyle())
                    .liveFavoriteMenu(ch)
                }
            }
        }
    }

    /// 这个地区的全部频道：上面一排分类胶囊，下面一张张 Newsroom 式的卡（手机一列、宽屏两到三列）
    @ViewBuilder
    private func allChannels(_ list: [LiveChannel], ids: [String], _ m: DSMetrics) -> some View {
        let cats: [String] = {
            var n: [String: Int] = [:]
            for ch in list { for g in ch.categories { n[g, default: 0] += 1 } }
            return n.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }.map(\.key)
        }()
        let shown = category.map { g in list.filter { $0.categories.contains(g) } } ?? list
        let shownIDs = category == nil ? ids : shown.map(\.id)
        let cols = m.width >= DSMetrics.largeWidth ? 3 : (m.wide ? 2 : 1)
        VStack(alignment: .leading, spacing: 16) {
            Text(L("全部频道"))
                .font(.title.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, m.margin)
                .accessibilityAddTraits(.isHeader)
            if !cats.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        pill(L("全部"), selected: category == nil) { pick(nil) }
                        ForEach(cats, id: \.self) { g in
                            pill(LiveChannel.categoryName(g), selected: category == g) { pick(g) }
                        }
                    }
                    .padding(.horizontal, m.margin)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18, alignment: .top), count: cols), alignment: .leading, spacing: 18) {
                ForEach(shown) { ch in
                    NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: shownIDs))) {
                        LiveChannelCard(channel: ch)
                    }
                    .buttonStyle(PressableStyle())
                    .liveFavoriteMenu(ch)
                }
            }
            .padding(.horizontal, m.margin)
        }
    }

    private func pick(_ g: String?) {
        guard category != g else { return }
        Haptics.selection()
        withAnimation(reduceMotion ? Animation.easeInOut(duration: 0.2) : Animation.snappy) { category = g }
    }

    private func pill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 36)
                .background(selected ? Color.white : Color(white: 0.15), in: Capsule())
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: 搜索

    private func searchResults(_ m: DSMetrics) -> some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // 先这个地区的，再别的地区的
        let matched = store.channels.filter { $0.name.lowercased().contains(q) }
        let region = store.region.flatMap { $0 == LiveStore.allRegions ? nil : $0 }
        let hits = Array((matched.filter { $0.c == region } + matched.filter { $0.c != region }).prefix(200))
        let hitIDs = hits.map(\.id)
        return LazyVStack(alignment: .leading, spacing: 0) {
            if hits.isEmpty {
                // 不用系统的 .search(text:)：那一句按 App 启动时的语言来，换了界面语言要重启才跟上
                ContentUnavailableView {
                    Label(L("没有“\(query.trimmingCharacters(in: .whitespaces))”的结果"), systemImage: "magnifyingglass")
                } description: {
                    Text(L("请检查拼写或尝试新的搜索。"))
                }
                .frame(minHeight: 280)
            }
            ForEach(hits) { ch in
                HStack(spacing: 0) {
                    NavigationLink(value: Route.liveWatch(LiveWatchTarget(id: ch.id, context: hitIDs))) {
                        LiveChannelRow(channel: ch)
                    }
                    .buttonStyle(.plain)
                    LiveFavoriteStar(channel: ch)
                }
                Divider().overlay(DSFill.hairline)
            }
        }
        .padding(.horizontal, m.margin)
        .padding(.top, 8)
    }
}

/// iPad 外接键盘的快捷键：不占地方、不给旁白读的空按钮（和 LiveViews.swift 里那个一样；那个是文件内私有的）
private struct LiveShortcut: View {
    let title: String
    let key: KeyEquivalent
    var modifiers: EventModifiers = []
    let action: () -> Void

    init(_ title: String, _ key: KeyEquivalent, modifiers: EventModifiers = [], action: @escaping () -> Void) {
        self.title = title
        self.key = key
        self.modifiers = modifiers
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .keyboardShortcut(key, modifiers: modifiers)
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
