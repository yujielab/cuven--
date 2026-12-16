import AVKit
import SwiftUI

// 短剧的页面（用户要求 2026-12-15；数据和播放见 Core/Shorts.swift）：
//   短剧首页（主页「短剧」一排的「›」）：选平台、片单（瀑布流，最上面一格「继续看」，翻到底接着取）、在这家里搜；
//   选平台的胶囊右边是收藏（⭐，收藏的和看过的）和语言
//   看剧：竖的画面铺满整屏，一屏一集，上下滑换集、放完自动下一集；收藏、倍速、字幕在右边那一列（iPhone Duo 折起时对着状态栏）；
//   名字、选集、进度条几秒没碰就模糊着淡出，点一下画面再出来（再点一下暂停）
//   宽屏（iPad、iPhone Duo 展开、横拿）：左边放、右边是简介和选集
// 只有控制台里开通了的账户才看得到这些入口（ShortsStore.access == .allowed，和直播共用「谁能看」）。

// MARK: - 小零件

/// 主页「短剧」那一排的卡：只有竖封面（3:4）和集数——封面底下的名字、「看到第几集」用户要求去掉了，
/// 名字和进度只念给旁白听
struct ShortCard: View {
    let drama: ShortDrama
    var width: CGFloat?
    var caption: String?

    var body: some View {
        Color.clear
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay { RemoteImage(url: drama.coverURL, maxPixel: 480) }
            .overlay(alignment: .bottomLeading) {
                if let n = drama.eps, n > 0 {
                    Text("\(n) 集")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .frame(width: width)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([drama.title, caption].compactMap { $0 }.joined(separator: "，"))
            .accessibilityAddTraits(.isButton)
    }
}

func shortProgressText(_ ref: ShortRef) -> String {
    if let t = ref.total, t > 0 { return "看到第 \(ref.episode) 集 · 共 \(t) 集" }
    return "看到第 \(ref.episode) 集"
}

// MARK: - 主页那一排

/// 主页「短剧」：接着看的；还没看过就是一张「打开短剧」的卡
struct HomeShortsRow: View {
    let metrics: DSMetrics
    private let store = ShortsStore.shared

    var body: some View {
        if store.access == .allowed {
            let list = Array(store.history.prefix(20))
            DSSection(title: "短剧", metrics: metrics, route: .shorts) {
                DSShelf(metrics: metrics) {
                    if list.isEmpty {
                        NavigationLink(value: Route.shorts) {
                            ShortsGuideCard(count: store.platforms.count, metrics: metrics)
                        }
                        .buttonStyle(PressableStyle())
                    } else {
                        ForEach(list) { ref in
                            NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: ref.platform, drama: ref.asDrama))) {
                                ShortCard(drama: ref.asDrama, width: metrics.wide ? 132 : 112, caption: shortProgressText(ref))
                            }
                            .buttonStyle(PressableStyle())
                            .accessibilityIdentifier("shorts-tile")
                        }
                    }
                }
            }
        }
    }
}

struct ShortsGuideCard: View {
    let count: Int
    let metrics: DSMetrics

    var body: some View {
        let w: CGFloat = metrics.wide ? 360 : 300
        HStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 4) {
                Text("打开短剧")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(count > 0 ? "\(count) 个平台，竖屏一集一集看" : "竖屏一集一集看")
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: w, height: 96)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous))
    }
}

// MARK: - 瀑布流（用户要求 2026-12-15：参考短剧 App 的两列瀑布流，再改进）
//   深色卡；封面上标集数（看过的标看到第几集，底下一条进度）；名字最多三行；最多两个标签（简介那一句看点用户要求去掉了）。
//   最右那列最上面是「继续看」（最近看的那部，一点就接着放）。列数按宽度：手机 2 列（iPhone Duo 折起也是），再宽 3–5 列。
//   每列各自是 LazyVStack（只建看得到的卡）；按估的高度往最矮的那列放，后面翻页加进来的不会挪动前面的。

enum ShortFlowSlot: Identifiable {
    /// 「继续看」那一格
    case resume(ShortRef)
    /// 一部剧；badge：混着几家时（书架）在封面右上角标平台；progress：看到哪儿
    case drama(ShortDrama, platform: String, badge: String? = nil, progress: ShortRef? = nil)

    var id: String {
        switch self {
        case .resume(let r): return "resume:" + r.id
        case .drama(let d, let p, _, _): return p + ":" + d.id
        }
    }
}

/// 瀑布流里的一部剧：上面 3 : 4 海报，下面名字和类型。叠卡也是这个样子（用户要求 2026-12-16「统一卡片设计为图1」），
/// 两块拆成 ShortCardPoster、ShortCardText 共用
struct ShortFlowCard: View {
    let drama: ShortDrama
    var badge: String?
    var progress: ShortRef?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ShortCardPoster(drama: drama, badge: badge, progress: progress)
                .aspectRatio(3 / 4, contentMode: .fit)
            ShortCardText(drama: drama)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ShortStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// 卡上的海报：铺满（大小由外面给），底下一段渐暗，左下角「▶ 集数」（看过的写「看到 N/M 集」、底边一条进度），
/// 右上角平台名（混着几家时）。details：角上的字、渐暗、进度条有多显（首屏展开时最后才浮出来）
struct ShortCardPoster: View {
    let drama: ShortDrama
    var badge: String?
    var progress: ShortRef?
    var details: CGFloat = 1
    var maxPixel: CGFloat = 600

    private var epsText: String? {
        if let p = progress {
            if let t = p.total, t > 0 { return "看到 \(p.episode)/\(t) 集" }
            return "看到第 \(p.episode) 集"
        }
        if let n = drama.eps, n > 0 { return "\(n) 集" }
        return nil
    }

    private var fraction: Double? {
        guard let p = progress, let t = p.total, t > 0 else { return nil }
        return min(1, max(0, Double(p.episode) / Double(t)))
    }

    var body: some View {
        Color.clear
            .overlay { RemoteImage(url: drama.coverURL, maxPixel: maxPixel) }
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 64)
                    .opacity(details)
            }
            .overlay(alignment: .bottomLeading) {
                if let epsText {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill").font(.system(size: 8, weight: .bold))
                        Text(epsText).font(ShortStyle.text(11, .semibold, relativeTo: .caption2))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.bottom, fraction == nil ? 9 : 12)
                    .opacity(details)
                }
            }
            .overlay(alignment: .bottom) {
                if let f = fraction {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.25))
                            Rectangle().fill(Color.white).frame(width: g.size.width * CGFloat(f))
                        }
                    }
                    .frame(height: 3)
                    .opacity(details)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let badge {
                    Text(badge)
                        .font(ShortStyle.text(10.5, .semibold, relativeTo: .caption2))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(8)
                        .opacity(details)
                }
            }
            .clipped()
    }
}

/// 卡上海报下面那一块：名字（最多三行）、两个类型标签。
/// reserve：叠卡里名字占满两行、标签那一行也留位，一排卡一样高（叠的时候按整排算）
struct ShortCardText: View {
    let drama: ShortDrama
    var reserve = false

    private var tags: [String] { Array((drama.tags ?? []).prefix(2)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(drama.title)
                .font(ShortStyle.title(14, relativeTo: .subheadline))
                .tracking(-0.2)
                .lineSpacing(2)
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(reserve ? 2 : 3, reservesSpace: reserve)
                .fixedSize(horizontal: false, vertical: true)
            if !tags.isEmpty || reserve {
                HStack(spacing: 6) {
                    if tags.isEmpty {
                        chip(" ").hidden()
                    } else {
                        ForEach(tags, id: \.self) { chip($0) }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ t: String) -> some View {
        Text(t)
            .font(ShortStyle.text(11, .medium, relativeTo: .caption2))
            .foregroundStyle(DSInk.secondary)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.07), in: Capsule())
    }
}

/// 瀑布流最右那列最上面的「继续看」：竖着排（一列只有 150 点上下宽，名字和封面并排会挤得只剩几个字）
struct ShortResumeCard: View {
    let ref: ShortRef

    private var line: String {
        if let t = ref.total, t > 0 { return "第 \(ref.episode) / \(t) 集" }
        return "第 \(ref.episode) 集"
    }

    private var fraction: Double? {
        guard let t = ref.total, t > 0 else { return nil }
        return min(1, max(0, Double(ref.episode) / Double(t)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Color.clear
                    .frame(width: 40, height: 53)
                    .overlay { RemoteImage(url: ref.asDrama.coverURL, maxPixel: 180) }
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("继续看")
                        .font(ShortStyle.text(11, .semibold, relativeTo: .caption2))
                        .foregroundStyle(Color.white.opacity(0.7))
                    Text(line)
                        .font(ShortStyle.text(12, .medium, relativeTo: .caption1))
                        .foregroundStyle(DSInk.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            Text(ref.title)
                .font(ShortStyle.title(14, relativeTo: .subheadline))
                .tracking(-0.2)
                .lineSpacing(2)
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let f = fraction {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.14))
                        Capsule().fill(Color.white).frame(width: max(3, g.size.width * CGFloat(f)))
                    }
                }
                .frame(height: 3)
            }
            HStack(spacing: 6) {
                Image(systemName: "play.fill").font(.system(size: 11, weight: .bold))
                Text("继续播放").font(ShortStyle.text(14, .semibold, relativeTo: .subheadline))
            }
            .foregroundStyle(ShortStyle.accent)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(Color.white, in: Capsule())
        }
        .padding(13)
        .background(ShortStyle.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("继续播放 \(ref.title)，\(line)")
        .accessibilityAddTraits(.isButton)
    }
}

struct ShortsWaterfall: View {
    let slots: [ShortFlowSlot]
    /// 能用的宽（不含左右留白）
    let width: CGFloat
    /// 翻到最后几张时：取下一页
    var onNearEnd: (() -> Void)?
    /// 长按菜单里的「去掉」（书架用）
    var removeLabel: String?
    var onRemove: ((ShortFlowSlot) -> Void)?

    static let spacing: CGFloat = 14

    static func columns(_ width: CGFloat) -> Int {
        width < 560 ? 2 : width < 860 ? 3 : width < 1180 ? 4 : 5
    }

    var body: some View {
        let n = Self.columns(width)
        let colW = max(80, floor((width - Self.spacing * CGFloat(n - 1)) / CGFloat(n)))
        let cols = Self.distribute(slots, columns: n, width: colW)
        let tail = Set(slots.suffix(6).map(\.id))
        HStack(alignment: .top, spacing: Self.spacing) {
            ForEach(0..<n, id: \.self) { c in
                LazyVStack(spacing: Self.spacing) {
                    ForEach(cols[c]) { slot in
                        cell(slot)
                            .onAppear { if tail.contains(slot.id) { onNearEnd?() } }
                    }
                }
                .frame(width: colW)
            }
        }
    }

    @ViewBuilder
    private func cell(_ slot: ShortFlowSlot) -> some View {
        switch slot {
        case .resume(let r):
            NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: r.platform, drama: r.asDrama))) {
                ShortResumeCard(ref: r)
            }
            .buttonStyle(PressableStyle())
        case .drama(let d, let p, let badge, let progress):
            let link = NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: p, drama: d))) {
                ShortFlowCard(drama: d, badge: badge, progress: progress)
            }
            .buttonStyle(PressableStyle())
            if let onRemove, let removeLabel {
                link.contextMenu {
                    Button(removeLabel, systemImage: "trash", role: .destructive) { onRemove(slot) }
                }
            } else {
                link
            }
        }
    }

    /// 「继续看」放最右那列的最上面（参考图）；别的按估的高度往最矮的那列放
    static func distribute(_ slots: [ShortFlowSlot], columns n: Int, width w: CGFloat) -> [[ShortFlowSlot]] {
        var cols = Array(repeating: [ShortFlowSlot](), count: n)
        var heights = Array(repeating: CGFloat(0), count: n)
        for s in slots {
            let i: Int
            if case .resume = s {
                i = n - 1
            } else {
                i = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            }
            cols[i].append(s)
            heights[i] += estimate(s, w) + spacing
        }
        return cols
    }

    static func estimate(_ s: ShortFlowSlot, _ w: CGFloat) -> CGFloat {
        switch s {
        case .resume:
            return 196
        case .drama(let d, _, _, _):
            // 封面 + 上下留白；名字最多三行（等宽字，英文字母按 0.62 个字宽）；标签一行
            var h = w * 4 / 3 + 24
            h += CGFloat(min(3, lines(d.title, width: w - 24, size: 14, latin: 0.62))) * 19.5
            if !(d.tags ?? []).isEmpty { h += 32 }
            return h
        }
    }

    /// 估一段字排几行（汉字按一个字宽，英文字母按 latin 个字宽）
    static func lines(_ s: String, width: CGFloat, size: CGFloat, latin: CGFloat) -> Int {
        let units = s.unicodeScalars.reduce(CGFloat(0)) { $0 + ($1.isASCII ? latin : 1) }
        return max(1, Int(ceil(units * size / max(width, 1))))
    }
}

// MARK: - 选平台（用户要求 2026-12-15：照参考视频里「Split with」那块的样子和动效改）
//   上面一行：当前平台的名字（标题字），有中文的带「中文」，右边「17 个平台」。
//   下面一个胶囊：最近用过的几家叠在一起的圆章（当前那家带粉圈），点一下直接换；最后一个「+」：
//   点开它转 45° 成「×」、变粉，胶囊下面展开一块毛玻璃面板（全部 / 有中文）；点一家：面板模糊着收起，
//   那家的圆章从面板里飞进胶囊的最右边（挤掉最早的那家），胶囊跟着弹一下。面板开着时下面的片单模糊变暗，点一下就收起。

/// 平台的圆章：打包在 App 里的平台图标（Resources/ShortLogos，用户要求 2026-12-15：Brandfetch 对得上的用它，
/// 其余用各 App 在 App Store 的官方图标，ShortMax 用用户给的那张）；没有图标的是名字里的大写字母（ShortMax → SM）
/// 配一个按平台算出来的固定渐变
struct ShortPlatformBadge: View {
    let platform: ShortPlatform
    var size: CGFloat = 40

    private var logo: UIImage? { UIImage(named: "ShortLogo-\(platform.id)") }

    static func initials(_ name: String) -> String {
        let caps = name.filter(\.isUppercase)
        return String((caps.count >= 2 ? caps : name).prefix(2)).uppercased()
    }

    private var hue: Double {
        Double(platform.id.unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) % 360 }) / 360
    }

    var body: some View {
        if let logo {
            Image(uiImage: logo)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            monogram
        }
    }

    private var monogram: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.6, brightness: 0.92),
                                          Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.78, brightness: 0.6)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Text(Self.initials(platform.name))
                    .font(.custom("GeistMono-BlackItalic", fixedSize: size * 0.36))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// 选平台：一行名字（平台计数用户要求去掉了），下面一个液态玻璃胶囊；「+」展开的面板和胶囊在同一个 GlassEffectContainer 里，
/// 玻璃从胶囊里长出来、收的时候又化回胶囊（参考视频逐帧分析：大圆角矩形 → 小圆角矩形 → 胶囊 → 融进上面的容器）。
/// 面板里的字和玻璃分开走：开的时候玻璃先长、字后淡入；关的时候字先淡出（0.12 秒）、玻璃再收——不会有字被挤扁。
/// 选中的那一家：它的圆章不淡出，从面板那一行单独飞进胶囊（matchedGeometryEffect），胶囊跟着弹宽；
/// 圆章、胶囊、「+」转「×」都用同一个弹簧（mass 0.8、stiffness 340、damping 23）。
struct ShortPlatformPicker: View {
    let ns: Namespace.ID
    @Binding var open: Bool
    /// 面板的宽、最多多高（页面量了给）
    let panelWidth: CGFloat
    let panelMaxHeight: CGFloat
    /// 这家没有选的语言、后端退到了别的：写在地球菜单的最上面（用户要求 2026-12-16 把首页那行字去掉）
    var languageNote: String? = nil
    private let store = ShortsStore.shared
    @Namespace private var glass
    /// 面板里的字（和没选中的圆章）亮着
    @State private var contentShown = false
    /// 正在飞进胶囊的那一家：它的圆章不跟着淡出
    @State private var flying: String?
    /// 收面板、换平台那半秒里不接新的点按
    @State private var busy = false

    /// 参考视频逐帧分析给的弹簧：阻尼比约 0.7，回弹 4% 上下
    static let spring = Animation.interpolatingSpring(mass: 0.8, stiffness: 340, damping: 23)

    var body: some View {
        let current = store.platform
        let panelHeight = ShortPlatformPanel.height(count: store.platforms.count, maxHeight: panelMaxHeight)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let current {
                    Text(current.name)
                        .font(ShortStyle.title(20, relativeTo: .title3))
                        .tracking(-0.3)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .id(current.id)
                        .transition(.asymmetric(insertion: .push(from: .bottom), removal: .push(from: .top)).combined(with: .opacity))
                    if current.chinese {
                        Text("中文")
                            .font(ShortStyle.text(11, .semibold, relativeTo: .caption2))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                }
            }
            ZStack(alignment: .topTrailing) {
                GlassEffectContainer(spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        pill(current)
                            .glassEffect(.regular.interactive(), in: Capsule())
                            .glassEffectID("pill", in: glass)
                        if open {
                            ShortPlatformPanel(ns: ns, contentShown: contentShown, flying: flying) { pick($0) }
                                .frame(width: panelWidth, height: panelHeight)
                                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                                .glassEffectID("panel", in: glass)
                        }
                    }
                }
                // 面板盖在片单上：往下占的地方只算胶囊那一行，不把片单推下去
                .padding(.bottom, open ? -(panelHeight + 10) : 0)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                ShortsQuickActions(note: languageNote)
            }
        }
        .sensoryFeedback(.selection, trigger: store.platformID)
        .onChange(of: open) { _, o in
            if !o { contentShown = false }
        }
    }

    private func pill(_ current: ShortPlatform?) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: -10) {
                ForEach(store.stackPlatforms) { p in
                    let on = p.id == current?.id
                    Button {
                        guard !busy else { return }
                        withAnimation(Self.spring) { store.select(platform: p.id) }
                    } label: {
                        ShortPlatformBadge(platform: p)
                            .padding(2.5)
                            .background(Circle().fill(on ? Color.white : Color(white: 0.06)))
                    }
                    .buttonStyle(PressableStyle())
                    .matchedGeometryEffect(id: p.id, in: ns)
                    .zIndex(on ? 1 : 0)
                    // 飞进来的那个一直是实的（参考：不透明度始终 100%）；挤掉的那个 0.15 秒淡出
                    .transition(.asymmetric(insertion: .identity,
                                            removal: .scale(scale: 0.5).combined(with: .opacity).animation(.easeOut(duration: 0.15))))
                    .accessibilityLabel(on ? "\(p.name)，正在看" : "换到 \(p.name)")
                }
            }
            Button(action: toggle) {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(open ? Color.white : ShortStyle.accent)
                    .rotationEffect(.degrees(open ? 45 : 0))
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(open ? ShortStyle.accent : Color.white))
                    .overlay(Circle().strokeBorder(Color.white.opacity(open ? 0.28 : 0), lineWidth: 1))
            }
            .buttonStyle(PressableStyle())
            .accessibilityLabel(open ? "收起全部平台" : "全部平台")
        }
        .padding(5)
    }

    private func toggle() {
        guard !busy else { return }
        if open {
            close()
        } else {
            withAnimation(Self.spring) { open = true }
            // 玻璃先从胶囊里长出来，字再淡入
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(130))
                guard open else { return }
                withAnimation(.easeOut(duration: 0.2)) { contentShown = true }
            }
        }
    }

    /// 收：字先淡出，玻璃再化回胶囊；select 有值就在同一个弹簧里换平台（那家的圆章飞进胶囊）
    private func close(select id: String? = nil) {
        busy = true
        flying = id
        withAnimation(.easeIn(duration: 0.12)) { contentShown = false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            withAnimation(Self.spring) {
                open = false
                if let id { store.select(platform: id) }
            }
            try? await Task.sleep(for: .milliseconds(650))
            flying = nil
            busy = false
        }
    }

    private func pick(_ p: ShortPlatform) {
        guard !busy else { return }
        close(select: p.id == store.platformID ? nil : p.id)
    }
}

/// 胶囊右边：收藏（⭐，收藏的和看过的那一页）、语言。用户要求：从导航栏挪下来，横着放在这儿，收藏的图标换成星星
struct ShortsQuickActions: View {
    /// 「StarShort 没有繁體中文的版本，现在是 English」这种：菜单最上面一行
    var note: String? = nil
    private let store = ShortsStore.shared

    private var languages: some View {
        Picker("语言", selection: Binding(get: { store.lang }, set: { store.select(lang: $0) })) {
            ForEach(ShortsStore.languages) { l in Text(l.name).tag(l.id) }
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            NavigationLink(value: Route.shortsSaved(.favorites)) {
                Image(systemName: "star.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.yellow)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
            .accessibilityLabel("收藏的、看过的")
            Menu {
                if let note {
                    Section(note) { languages }
                } else {
                    languages
                }
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
            }
            .accessibilityLabel("语言：\(ShortsStore.languageName(store.lang) ?? store.lang)")
            .accessibilityHint(note ?? "")
        }
        .padding(5)
        .background(ShortStyle.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.06)))
    }
}

/// 「+」展开的面板里的东西：全部平台（全部 / 有中文），点一家就换过去。玻璃是外面挂的（和胶囊在同一个容器里变形）
struct ShortPlatformPanel: View {
    let ns: Namespace.ID
    /// 字亮着（开的时候后淡入、关的时候先淡出）
    let contentShown: Bool
    /// 正飞进胶囊的那家：它的圆章不淡出
    let flying: String?
    var onPick: (ShortPlatform) -> Void
    @State private var chineseOnly = false
    private let store = ShortsStore.shared

    /// 面板的高：按全部平台算（切「有中文」不变高，免得下面跟着跳），最多 maxHeight，多了在里面滚
    static func height(count: Int, maxHeight: CGFloat) -> CGFloat {
        min(maxHeight, 14 + 32 + 12 + CGFloat(count) * 56 + 14)
    }

    var body: some View {
        let inStack = Set(store.stackPlatforms.map(\.id))
        let list = store.platforms.filter { !chineseOnly || $0.chinese }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("全部平台")
                    .font(ShortStyle.text(15, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                Picker("筛选", selection: $chineseOnly) {
                    Text("全部").tag(false)
                    Text("有中文").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }
            .opacity(contentShown ? 1 : 0)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(list) { p in row(p, inStack: inStack.contains(p.id)) }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding(14)
        .environment(\.colorScheme, .dark)
    }

    private func row(_ p: ShortPlatform, inStack: Bool) -> some View {
        let on = p.id == store.platform?.id
        return Button { onPick(p) } label: {
            HStack(spacing: 12) {
                // 不在胶囊里的那几家：圆章和胶囊里的同名，选中后从这儿飞进胶囊
                ShortPlatformBadge(platform: p, size: 36)
                    .matchedGeometryEffect(id: inStack ? "panel:" + p.id : p.id, in: ns)
                    .opacity(contentShown || p.id == flying ? 1 : 0)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name)
                        .font(ShortStyle.text(15, .semibold, relativeTo: .subheadline))
                        .foregroundStyle(.white)
                    Text(Self.subtitle(p))
                        .font(ShortStyle.text(12, relativeTo: .caption1))
                        .foregroundStyle(DSInk.tertiary)
                        .lineLimit(1)
                }
                .opacity(contentShown ? 1 : 0)
                Spacer(minLength: 8)
                Text(on ? "当前" : "切换")
                    .font(ShortStyle.text(12, .semibold, relativeTo: .caption1))
                    .foregroundStyle(on ? ShortStyle.accent : Color.white.opacity(0.85))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 28)
                    .background(on ? Color.white : Color.white.opacity(0.1), in: Capsule())
                    .opacity(contentShown ? 1 : 0)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "\(p.name)，正在看" : "换到 \(p.name)")
    }

    static func subtitle(_ p: ShortPlatform) -> String {
        var parts: [String] = []
        if p.langs.contains(where: { $0.id == "zh" }) {
            parts.append("简体中文")
        } else if p.langs.contains(where: { $0.id == "zht" }) {
            parts.append("繁體中文")
        }
        parts.append(p.feeds.map(\.name).joined(separator: " / "))
        if let note = p.note { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 吸顶片单栏、封面展开、叠卡（用户要求 2026-12-15：照 Adobe Creative Cloud「creativity-and-design」那页从首屏滑到
//   「All you need for all you make」那一段的动效和版式；第二次附了录屏和逐帧分析。
//   2026-12-16 真机反馈：「改成 9:16 的卡片，移除蓝色区域」——卡改成 9 : 16 整张海报，首屏去掉剧名、简介那几行字；
//   接着「两列卡片」——一排两张，叠的时候整排一起；再「对齐」——列宽、列距、左右边和下面的瀑布流一样，一列对一列）
//   · 片单栏：平时是一条铺满的平栏；滑过去吸在顶上时变成悬浮的圆角毛玻璃卡（左右缩进 10、圆角 22、半透明），
//     左边多出当前平台的小圆章。到点切换、用弹簧过渡（只在吸上 / 放开那一下重算页面）
//   · 首屏：只有海报——这一页第一部的竖版海报在中间，两边各垫着下两部的海报。
//     三张都摆在页边到页边之间，不出蓝色边界（用户要求 2026-12-16）。
//     往上滑：左边那张缩一点、淡掉；中间那张撑开成第一排左边那张 9 : 16 的卡，右边那张撑开成右边那张，同时往上走一点。
//     撑开的是容器（3 : 4 → 9 : 16，裁切跟着变），不是把整张图等比放大；名字、简介、播放钮最后才浮出来，
//     上面淡入「先追这几部。」。宽高、往上走多少、标题的透明度按逐帧分析里的「复刻用标准化关键帧」，
//     中间用单调三次插值，不过冲。全程跟着手指，倒着滑就原路退回，随时能停
//   · 叠卡：两列，一排两张。第一排变完照常往上走，到片单栏下面整排吸住；下一排从下面盖上来，是真的挡住，不变透明、不模糊。
//     被盖住的往里缩一点（每层 5%），上沿露出一条（每层 10 点）；最后一排到位以后整叠一起滑走。
//     卡的高按屏幕可视高度算，吸住时一整张都看得见（iPhone Duo 折起时屏幕矮）。
//     叠卡的位置用 visualEffect 按滚动算；展开那一段才按进度重算这一块，滑过以后不再动

/// 片单栏吸住以后的下沿（滚动区坐标），叠卡吸在它下面；单独一个小对象，变了只重算叠卡，不重算整页
@MainActor
@Observable
final class ShortScrollMetrics {
    var barBottom: CGFloat = 0
}

struct ShortStickyBar: View {
    let platform: ShortPlatform
    let current: String
    @Binding var feedKey: String
    let pinned: Bool
    let margin: CGFloat
    let extra: CGFloat
    let metrics: ShortScrollMetrics

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: pinned ? 22 : 0, style: .continuous)
        HStack(spacing: 12) {
            if pinned {
                ShortPlatformBadge(platform: platform, size: 26)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    ForEach(platform.feeds, id: \.key) { f in
                        let on = f.key == current
                        Button { feedKey = f.key } label: {
                            Text(f.name)
                                .font(ShortStyle.text(15, on ? .semibold : .medium, relativeTo: .subheadline))
                                .foregroundStyle(on ? Color.white : DSInk.tertiary)
                                .padding(.vertical, 5)
                                .overlay(alignment: .bottom) {
                                    if on { Capsule().fill(Color.white).frame(height: 2.5).offset(y: 5) }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.horizontal, pinned ? 14 : margin)
        .frame(height: 50)
        .background {
            if pinned { shape.fill(.ultraThinMaterial) } else { shape.fill(Color.black) }
        }
        .overlay(shape.strokeBorder(Color.white.opacity(pinned ? 0.1 : 0), lineWidth: 1))
        .clipShape(shape)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, pinned ? 10 : 0)
        .padding(.top, pinned ? 6 : 0)
        .padding(.trailing, extra)
        // 记下它到过的最高处（吸住时就停在那儿）：叠卡吸在这下面
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).maxY } action: { v in
            if metrics.barBottom == 0 || v < metrics.barBottom - 0.5 { metrics.barBottom = v }
        }
    }
}

/// 首屏、展开和叠卡的尺寸（「先追这几部。」那一行的高是量出来的）。坐标都是这一整块里的（左上角是原点）
struct ShortReelLayout {
    /// 整块的宽：和下面的瀑布流一样宽
    let w: CGFloat
    /// 列数、列宽、列间距都和瀑布流一样，从左边排起——一列对一列（用户要求 2026-12-16「对齐」）
    let columns: Int
    /// 卡：和瀑布流的卡一样——3 : 4 海报 + 下面名字和类型那一块（量出来的高），整张差不多 9 : 16。
    /// 屏幕太矮放不下一整张时海报矮一点、宽不变，保证还对得齐
    let cellW: CGFloat
    let posterH: CGFloat
    let cellH: CGFloat
    /// 首屏的海报只在这么宽里摆（从左边起，就是页边到页边、不进 iPhone Duo 侧边那一列；用户要求 2026-12-16
    /// 「这个位置的图片不能超过蓝色边界」）。卡还是和瀑布流对齐，展开时从这里头挪出去
    let heroBound: CGFloat
    /// 首屏中间那张竖版海报（3 : 4），和两边垫着的两张
    let heroW: CGFloat
    let heroH: CGFloat
    let decorW: CGFloat
    let decorH: CGFloat
    /// 两边那两张的中心离中间那张的边多远：在边界里放得下就往外露一点，放不下就往里收
    private let decorShift: CGFloat

    static let gap = ShortsWaterfall.spacing
    /// 被盖住的那几排上沿露出多少（录屏里大约 10 点）
    static let peek: CGFloat = 10
    /// 每被盖住一层往里缩多少（录屏里大约 4%～5%）
    static let shrink: CGFloat = 0.05
    /// 首屏海报上面、下面的空。上面留得多一点：展开时海报往上走一段，落到「先追这几部。」下面
    static let heroTop: CGFloat = 64
    static let heroBottom: CGFloat = 40

    init(width: CGFloat, height: CGFloat, columns n: Int, heroBound bound: CGFloat, textH: CGFloat) {
        w = max(1, width)
        columns = max(2, n)
        // 和 ShortsWaterfall 里一模一样的算法
        cellW = max(80, floor((w - Self.gap * CGFloat(columns - 1)) / CGFloat(columns)))
        let text = textH > 0 ? textH : 96
        posterH = min((cellW * 4 / 3).rounded(), max(160, height - 96 - text))
        cellH = posterH + text
        heroBound = max(1, min(bound, w))
        heroW = min(cellW * 1.25, heroBound * 0.6).rounded()
        heroH = (heroW * 4 / 3).rounded()
        decorW = (heroW * 0.62).rounded()
        decorH = (decorW * 4 / 3).rounded()
        decorShift = min(decorW / 4, heroBound / 2 - heroW / 2 - decorW / 2)
    }

    /// 首屏整块的高（海报滑进片单栏下面这么多，展开就走完）
    var heroSpan: CGFloat { Self.heroTop + heroH + Self.heroBottom }

    var hero: CGRect { CGRect(x: (heroBound - heroW) / 2, y: Self.heroTop, width: heroW, height: heroH) }

    /// 首屏左边垫着的那张（第二排第一部，一滑就缩一点、淡掉，不往外散——出不了边界）
    var decorLeft: CGRect {
        let cx = heroBound / 2 - heroW / 2 - decorShift
        let cy = Self.heroTop + heroH * 0.66
        return CGRect(x: cx - decorW / 2, y: cy - decorH / 2, width: decorW, height: decorH)
    }

    /// 首屏右边垫着的那张（第二部）：展开时变成第一排第二张卡
    var decorRight: CGRect {
        let cx = heroBound / 2 + heroW / 2 + decorShift
        let cy = Self.heroTop + heroH * 0.76
        return CGRect(x: cx - decorW / 2, y: cy - decorH / 2, width: decorW, height: decorH)
    }

    /// 第 column 列的卡（这一排的上沿在 top）
    func cell(_ column: Int, top: CGFloat) -> CGRect {
        CGRect(x: CGFloat(column) * (cellW + Self.gap), y: top, width: cellW, height: cellH)
    }

    /// 第 column 列那张卡上的海报
    func poster(_ column: Int, top: CGFloat) -> CGRect {
        CGRect(x: CGFloat(column) * (cellW + Self.gap), y: top, width: cellW, height: posterH)
    }
}

/// 逐帧分析给的「复刻用标准化关键帧」：滚动进度 0%、10% … 100% 各一个值，中间用单调三次插值（Fritsch–Carlson）连起来，
/// 曲线顺、不过冲（关键帧本身单调的地方插出来也单调）
struct ShortKeyframes: Sendable {
    let values: [Double]
    private let tangents: [Double]

    init(_ v: [Double]) {
        let n = v.count
        precondition(n >= 2)
        let h = 1 / Double(n - 1)
        let d = (0..<(n - 1)).map { (v[$0 + 1] - v[$0]) / h }
        var m = [Double](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) {
            m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2
        }
        for i in 0..<(n - 1) {
            if d[i] == 0 {
                m[i] = 0
                m[i + 1] = 0
            } else {
                let a = m[i] / d[i]
                let b = m[i + 1] / d[i]
                let s = a * a + b * b
                if s > 9 {
                    let t = 3 / s.squareRoot()
                    m[i] = t * a * d[i]
                    m[i + 1] = t * b * d[i]
                }
            }
        }
        values = v
        tangents = m
    }

    func callAsFunction(_ p: Double) -> Double {
        let n = values.count
        let x = min(max(p, 0), 1) * Double(n - 1)
        let i = min(Int(x), n - 2)
        let t = x - Double(i)
        let h = 1 / Double(n - 1)
        let t2 = t * t
        let t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * values[i] + (t3 - 2 * t2 + t) * h * tangents[i]
            + (3 * t2 - 2 * t3) * values[i + 1] + (t3 - t2) * h * tangents[i + 1]
    }

    /// 中间那张撑开：宽 1.00 → 2.27 倍的那条曲线（归一到 0…1；宽和高都按它走）
    static let width = ShortKeyframes([1.00, 1.00, 1.00, 1.09, 1.22, 1.37, 1.59, 1.88, 2.12, 2.27, 2.27].map { ($0 - 1) / 1.27 })
    /// 往上走：0 → 126（归一到 0…1）
    static let rise = ShortKeyframes([0, 4, 4, 14, 28, 44, 76, 102, 120, 126, 126].map { $0 / 126 })
    /// 「先追这几部。」
    static let newTitle = ShortKeyframes([0, 0, 0, 0, 0, 0, 0, 0.2, 0.8, 1, 1])
}

/// 首屏 + 叠卡：这一页最前面几排（列和下面的瀑布流对齐）。第一部的海报做首屏主角，往上滑时变成第一排第一张卡；
/// 右边垫着的第二部变成第二张，同一排再往右的（iPad 上三列以上）跟着淡进来
struct ShortFeatureReel: View {
    let dramas: [ShortDrama]
    let columns: Int
    let platform: ShortPlatform
    let width: CGFloat
    /// 首屏的海报只在左边起这么宽里摆（页边到页边，不进 iPhone Duo 侧边那一列）
    let heroBound: CGFloat
    /// 可视高度：卡按它封顶
    let height: CGFloat
    let metrics: ShortScrollMetrics

    /// 「先追这几部。」那一行、卡上海报下面那一块量出来的高
    @State private var titleH: CGFloat = 0
    @State private var textH: CGFloat = 0
    private let store = ShortsStore.shared
    /// 展开进度 0…1 = 首屏整块滑进片单栏下面多少。只在 0 和 1 之间变的时候才重算这一块，滑到叠卡以后不再动
    @State private var progress: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 第一排展开到一半：前两张海报在哪、多大（整块里的坐标），这一排往上挪了多少，字和同排别的卡浮出来多少
    private struct Morph {
        let first: CGRect
        let second: CGRect
        let lift: CGFloat
        let chrome: CGFloat
        let others: CGFloat
    }

    var body: some View {
        let L = ShortReelLayout(width: width, height: height, columns: columns, heroBound: heroBound, textH: textH)
        let n = L.columns
        // 「减弱动态效果」：不要首屏和展开，直接是叠卡
        let hero = !reduceMotion && dramas.count >= 2
        let stick = metrics.barBottom + 12
        let span = hero ? L.heroSpan : 0
        let p = hero ? progress : 1
        let top = span + titleH
        let morph = hero && p < 1 ? Self.morphAt(L, p: p, titleH: titleH, span: span) : nil
        // 「先追这几部。」跟着第一排，下面几排跟着往上提一点（像录屏里下一张卡从底下升上来）
        let lift = morph?.lift ?? 0
        let rows = (dramas.count + n - 1) / n
        VStack(spacing: 0) {
            if hero { heroBlock(L, p: p) }
            Text("先追这几部。")
                .font(ShortStyle.title(26, relativeTo: .title1))
                .tracking(-0.4)
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 16)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { titleH = $0 }
                .opacity(hero ? ShortKeyframes.newTitle(p) : 1)
                .offset(y: lift)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: ShortReelLayout.gap) {
                ForEach(0..<rows, id: \.self) { r in
                    row(r, L, rows: rows, top: top + CGFloat(r) * (L.cellH + ShortReelLayout.gap),
                        morph: r == 0 ? morph : nil, lift: r == 0 ? 0 : lift * 0.65, stick: stick)
                }
            }
        }
        .frame(width: L.w, alignment: .leading)
        // 首屏的上沿离片单栏下面那条线还有多远：滑过去多少，展开走到多少（取到千分之一，滑一点点不重算）
        .onGeometryChange(for: CGFloat.self) { proxy in
            guard span > 1 else { return 1 }
            let passed = stick - proxy.frame(in: .scrollView).minY
            return (min(max(passed / span, 0), 1) * 1000).rounded() / 1000
        } action: { progress = $0 }
    }

    /// 首屏：只画左边垫着的那张（中间那张、右边那张是第一排的前两张卡，挪上来画在这儿）
    private func heroBlock(_ L: ShortReelLayout, p: CGFloat) -> some View {
        let out = Self.smooth(p / 0.35)
        let r = L.decorLeft
        let left = dramas.count > L.columns ? dramas[L.columns] : nil
        return Color.clear
            .frame(width: L.w, height: L.heroSpan)
            .overlay(alignment: .topLeading) {
                if let left {
                    poster(left, r.width, r.height)
                        .scaleEffect(1 - 0.1 * out)
                        .offset(x: r.minX, y: r.minY + 24 * out)
                        .opacity(1 - Self.smooth(p / 0.3))
                }
            }
            .accessibilityHidden(true)
    }

    private func poster(_ d: ShortDrama, _ w: CGFloat, _ h: CGFloat) -> some View {
        Color.clear
            .frame(width: w, height: h)
            .overlay { RemoteImage(url: d.coverURL, maxPixel: 360) }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// 一排（列数和瀑布流一样）。展开那一段，第一排前两张各自从首屏的海报撑开、挪过来，同排别的跟着淡进来；
    /// 叠：到了片单栏下面整排吸住（一排比一排低 10 点），被盖住几层就往里缩几个 5%；最后一排到位以后整叠一起滑走
    private func row(_ r: Int, _ L: ShortReelLayout, rows n: Int, top: CGFloat, morph: Morph?, lift: CGFloat, stick: CGFloat) -> some View {
        let step = L.cellH + ShortReelLayout.gap
        let peek = ShortReelLayout.peek
        let shrink = ShortReelLayout.shrink
        return HStack(spacing: ShortReelLayout.gap) {
            ForEach(0..<L.columns, id: \.self) { c in
                let i = r * L.columns + c
                let flow = L.poster(c, top: top)
                let at = Self.place(c, poster: flow, morph: morph)
                if i < dramas.count {
                    NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: platform.id, drama: dramas[i]))) {
                        ShortFeatureCard(drama: dramas[i], cell: CGSize(width: L.cellW, height: L.cellH), posterH: L.posterH,
                                         poster: morph != nil && c < 2 ? at.size : nil,
                                         chrome: c < 2 ? (morph?.chrome ?? 1) : 1,
                                         progress: store.progress(platform.id, dramas[i].id),
                                         onTextHeight: i == 0 ? { (h: CGFloat) in textH = h } : nil)
                    }
                    .buttonStyle(PressableStyle())
                    .offset(x: at.minX - flow.minX, y: at.minY - flow.minY)
                    .opacity(c < 2 ? 1 : (morph?.others ?? 1))
                    // 首屏上右边那张垫在中间那张后面
                    .zIndex(c == 0 ? 1 : 0)
                }
            }
        }
        .frame(width: L.w, alignment: .leading)
        .offset(y: lift)
        // 先缩（以上沿为轴）再挪：上沿一直停在吸住的那条线上（反过来的话缩的时候会往上漂，钻到片单栏底下）
        .visualEffect { content, proxy in
            let minY = proxy.frame(in: .scrollView).minY
            let line = stick + CGFloat(r) * peek
            let maxOff = CGFloat(n - 1 - r) * (step - peek)
            let off = min(max(0, line - minY), maxOff)
            return content
                .scaleEffect(1 - off / step * shrink, anchor: .top)
                .offset(y: off)
        }
        .zIndex(Double(r))
    }

    /// 第一排第 c 张的海报展开到一半时在哪：前两张走各自的路线，同排别的只跟着往上挪
    private static func place(_ c: Int, poster: CGRect, morph: Morph?) -> CGRect {
        guard let m = morph else { return poster }
        switch c {
        case 0: return m.first
        case 1: return m.second
        default: return poster.offsetBy(dx: 0, dy: m.lift)
        }
    }

    /// 第一排前两张的海报展开到 p：宽高、左右按「撑开」的关键帧从首屏的位置走到卡上海报的位置；
    /// 上沿（屏幕上）按「往上走」的关键帧走到「先追这几部。」下面——第一排本来在首屏整块后面、跟着内容走，差多少挪多少。
    /// 走完（p = 1）正好回到原位，不跳
    private static func morphAt(_ L: ShortReelLayout, p: CGFloat, titleH: CGFloat, span: CGFloat) -> Morph {
        let grow = CGFloat(ShortKeyframes.width(p))
        let rise = CGFloat(ShortKeyframes.rise(p))
        let top = span + titleH
        func path(_ s: CGRect, _ e: CGRect) -> CGRect {
            CGRect(x: s.minX + (e.minX - s.minX) * grow,
                   y: s.minY + rise * (titleH - s.minY) + p * span,
                   width: s.width + (e.width - s.width) * grow,
                   height: s.height + (e.height - s.height) * grow)
        }
        let first = path(L.hero, L.poster(0, top: top))
        return Morph(first: first, second: path(L.decorRight, L.poster(1, top: top)), lift: first.minY - top,
                     chrome: smooth((p - 0.82) / 0.16), others: smooth((p - 0.7) / 0.25))
    }

    static func smooth(_ x: CGFloat) -> CGFloat {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// 叠卡里的一张：和瀑布流的卡一个样子（用户要求 2026-12-16「统一卡片设计为图1」）——3 : 4 海报、左下角集数，下面名字和类型。
/// 一排卡一样高：名字占满两行、类型那一行留位。底色是不透明的（看上去和瀑布流那种半透明的白一样）：叠的时候下一排真的盖住上一排，
/// 不透出来。poster 比卡的海报小，是首屏展开到一半：海报贴着左上角画这么大，角上的字、下面那一块和底色最后才浮出来
struct ShortFeatureCard: View {
    let drama: ShortDrama
    /// 整张卡
    let cell: CGSize
    /// 卡上海报的高
    let posterH: CGFloat
    var poster: CGSize? = nil
    var chrome: CGFloat = 1
    var progress: ShortRef? = nil
    /// 量出下面那一块的高（排版要用；一排卡都一样，量第一张就够）
    var onTextHeight: ((CGFloat) -> Void)? = nil

    /// 黑底上 6% 的白，换成不透明的同一个颜色
    static let base = Color(white: 0.06)

    var body: some View {
        let size = poster ?? CGSize(width: cell.width, height: posterH)
        // 海报下面两个角：浮在首屏时是圆的，接上下面那一块以后是直的
        let corner = 16 * (1 - chrome)
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                Color.clear.frame(height: posterH)
                ShortCardText(drama: drama, reserve: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onTextHeight?($0) }
                Spacer(minLength: 0)
            }
            .frame(width: cell.width, height: cell.height, alignment: .top)
            .background(Self.base)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .opacity(chrome)
            ShortCardPoster(drama: drama, progress: progress, details: chrome, maxPixel: 900)
                .frame(width: size.width, height: size.height)
                .background(Self.base)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: corner,
                                                  bottomTrailingRadius: corner, topTrailingRadius: 16, style: .continuous))
        }
        .frame(width: cell.width, height: cell.height, alignment: .topLeading)
        // 展开到一半：只有海报那一块能点
        .contentShape(Rectangle().path(in: chrome > 0.5 ? CGRect(origin: .zero, size: cell) : CGRect(origin: .zero, size: size)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label(drama, progress))
        .accessibilityAddTraits(.isButton)
    }

    static func label(_ d: ShortDrama, _ p: ShortRef?) -> String {
        var parts = [d.title]
        if let p { parts.append(p.total.map { "看到 \(p.episode)/\($0) 集" } ?? "看到第 \(p.episode) 集") } else if let n = d.eps, n > 0 { parts.append("\(n) 集") }
        if let tags = d.tags, !tags.isEmpty { parts.append(tags.prefix(2).joined(separator: "、")) }
        return parts.joined(separator: "，")
    }
}

/// 选平台的面板开着：下面模糊变暗，点一下收起
private struct ShortPickerDim: ViewModifier {
    @Binding var open: Bool

    func body(content: Content) -> some View {
        content
            .blur(radius: open ? 8 : 0)
            .opacity(open ? 0.4 : 1)
            .allowsHitTesting(!open)
            .overlay {
                if open {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation(ShortPlatformPicker.spring) { open = false } }
                }
            }
    }
}

// MARK: - 短剧首页

struct ShortsHomeView: View {
    private let store = ShortsStore.shared
    /// 选平台的面板开着
    @State private var pickerOpen = false
    @Namespace private var ns
    @State private var feedKey = ""
    @State private var items: [ShortDrama] = []
    @State private var page = 0
    @State private var more = true
    @State private var loadingGen: Int?
    @State private var gen = 0
    @State private var feedError: String?
    @State private var shownLang: String?
    /// 换平台 / 片单 / 语言时：旧的那一页压暗留着，新的到了再交叉淡入
    @State private var refreshing = false
    @State private var query = ""
    @State private var submitted = ""
    /// 聚合搜索的结果（还没回来是 nil）、只看哪一家（nil 是全部）、「继续搜」「重试」正在跑
    @State private var found: ShortSearchAll?
    @State private var searchFilter: String?
    @State private var searchingMore = false
    @State private var searchError: String?
    @State private var reload = 0
    /// 片单栏吸在顶上了（Adobe 那页的悬浮卡）、它在内容里原本在哪、叠卡吸在哪
    @State private var barPinned = false
    @State private var barAnchor: CGFloat = .greatestFiniteMagnitude
    @State private var scrollMetrics = ShortScrollMetrics()

    private var platform: ShortPlatform? { store.platform }
    private var feed: String {
        guard let p = platform else { return "" }
        return p.feeds.contains { $0.key == feedKey } ? feedKey : (p.feeds.first?.key ?? "")
    }

    var body: some View {
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width, leadingInset: geo.safeAreaInsets.leading, trailingInset: geo.safeAreaInsets.trailing, height: geo.size.height)
            let extra = Self.freedColumn(geo.safeAreaInsets)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16, pinnedViews: [.sectionHeaders]) {
                    content(m, width: max(0, geo.size.width - m.margin * 2), extra: extra)
                }
                .padding(.top, 8)
                .padding(.bottom, 40)
                .coordinateSpace(.named("shortsHome"))
            }
            .scrollDismissesKeyboard(.immediately)
            .ignoresSafeArea(.container, edges: extra > 0 ? .trailing : [])
            // 滑过片单栏原本的位置：它吸上去、变成悬浮卡（只在这一下切换，不是每一帧）
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.contentInsets.top > barAnchor + 15
            } action: { _, now in
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { barPinned = now }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in scrollMetrics.barBottom = 0 }
        }
        .background(Color.black)
        // 场景感知（用户要求）：进短剧，自己画的导航胶囊滑出去、淡掉；离开再回来
        .hidesNavChrome()
        .duoHidesTabBar()
        .navigationTitle("短剧")
        // 聚合统一搜索（用户要求 2026-12-16）：一次搜所有平台
        .searchable(text: $query, prompt: "搜全部平台的剧名")
        .onSubmit(of: .search) { submitted = query.trimmingCharacters(in: .whitespacesAndNewlines) }
        .onChange(of: query) { _, v in
            if v.trimmingCharacters(in: .whitespaces).isEmpty {
                submitted = ""
                found = nil
                searchFilter = nil
                searchError = nil
            }
        }
        .task { await store.refreshIfNeeded() }
        .task(id: "\(platform?.id ?? "")|\(feed)|\(store.lang)|\(reload)") { await firstPage() }
        .task(id: "\(submitted)|\(store.lang)") { await runSearch() }
        .refreshable {
            store.forgetFeeds()
            await store.refresh()
            reload += 1
        }
    }

    /// iPhone Duo 折起、导航胶囊收着：侧边那一列底下空出来了，片单伸过去用（上面还有状态栏和返回钮，名字、按钮照旧让开）。
    /// 返回伸进去多宽（那一列在右边时；在左边、或者胶囊还在就是 0）
    static func freedColumn(_ ins: EdgeInsets) -> CGFloat {
        guard NavChrome.shared.hidden, DuoLayout.hasSideColumn(leading: ins.leading, trailing: ins.trailing),
              ins.trailing > ins.leading else { return 0 }
        return ins.trailing
    }

    /// 片单伸进那一列以后的宽：离屏幕右边留 14 点
    static func flowWidth(_ width: CGFloat, _ m: DSMetrics, _ extra: CGFloat) -> CGFloat {
        extra > 0 ? width + m.margin + extra - 14 : width
    }

    @ViewBuilder
    private func content(_ m: DSMetrics, width: CGFloat, extra: CGFloat) -> some View {
        if store.access == .denied {
            ContentUnavailableView("这个账户没有开通短剧", systemImage: "play.rectangle.on.rectangle",
                                   description: Text("在控制台「直播」页的「谁能看」里加上你的账户邮箱（直播和短剧共用）。"))
                .frame(minHeight: 320)
                .padding(.trailing, extra)
        } else if store.platforms.isEmpty {
            if let f = store.failure {
                ContentUnavailableView {
                    Label("短剧没打开", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(f)
                } actions: {
                    Button("重试") { Task { await store.refresh() } }.buttonStyle(.bordered)
                }
                .frame(minHeight: 320)
                .padding(.trailing, extra)
            } else {
                ShortAuroraLoader(target: nil, status: "正在打开短剧…", compact: true)
                    .frame(height: 300)
                    .padding(.horizontal, m.margin)
                    .padding(.trailing, extra)
            }
        } else {
            ShortPlatformPicker(ns: ns, open: $pickerOpen, panelWidth: min(420, width), panelMaxHeight: max(260, m.height * 0.58),
                                languageNote: languageNote)
                .padding(.horizontal, m.margin)
                .padding(.trailing, extra)
                .padding(.bottom, 2)
                .zIndex(1)
            if !submitted.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    searchBlock(m, width: width, extra: extra)
                }
                .modifier(ShortPickerDim(open: $pickerOpen))
            } else {
                // 片单栏在内容里原本的位置（滑过它就吸上去）
                Color.clear
                    .frame(height: 0)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("shortsHome")).minY } action: { barAnchor = $0 }
                Section {
                    // 叠卡和瀑布流一样宽、一样的列（用户要求「对齐」）：一列对一列
                    let flow = Self.flowWidth(width, m, extra)
                    let columns = ShortsWaterfall.columns(flow)
                    let picks = featured(columns: columns)
                    VStack(alignment: .leading, spacing: 16) {
                        if !picks.isEmpty, let p = platform {
                            ShortFeatureReel(dramas: picks, columns: columns, platform: p, width: flow, heroBound: width,
                                             height: m.height, metrics: scrollMetrics)
                                .padding(.leading, m.margin)
                                .padding(.trailing, extra > 0 ? 14 : m.margin)
                                .padding(.bottom, 8)
                                .opacity(refreshing ? 0.35 : 1)
                        }
                        ShortsWaterfall(slots: slots(skip: picks.count), width: flow, onNearEnd: { Task { await nextPage() } })
                            .padding(.leading, m.margin)
                            .padding(.trailing, extra > 0 ? 14 : m.margin)
                            .opacity(refreshing ? 0.35 : 1)
                            .animation(.easeOut(duration: 0.18), value: refreshing)
                        footer(m).padding(.trailing, extra)
                    }
                    .modifier(ShortPickerDim(open: $pickerOpen))
                } header: {
                    if let p = platform {
                        ShortStickyBar(platform: p, current: feed, feedKey: $feedKey, pinned: barPinned,
                                       margin: m.margin, extra: extra, metrics: scrollMetrics)
                    }
                }
            }
        }
    }

    /// 首屏 + 叠卡：这一页最前面几排（列数和瀑布流一样）。两列放三排、更宽的放两排；
    /// 片单少一点少放一排，叠卡后面至少还剩 6 部给瀑布流，不然整页都是叠卡
    private func featured(columns n: Int) -> [ShortDrama] {
        for rows in stride(from: n == 2 ? 3 : 2, through: 2, by: -1) where items.count >= n * rows + 6 {
            return Array(items.prefix(n * rows))
        }
        return []
    }

    /// 瀑布流：最近看的那部（「继续看」）+ 这一页的片单（叠卡里已经有的不再放）
    private func slots(skip: Int) -> [ShortFlowSlot] {
        let pid = platform?.id ?? ""
        let resume = store.history.first.map { [ShortFlowSlot.resume($0)] } ?? []
        return resume + items.dropFirst(skip).map { ShortFlowSlot.drama($0, platform: pid, progress: store.progress(pid, $0.id)) }
    }

    /// 这家没有选的语言时说一声（后端退到了别的）
    private var languageNote: String? {
        guard let shown = shownLang, shown != store.lang, let p = platform else { return nil }
        let want = ShortsStore.languageName(store.lang) ?? store.lang
        if shown.isEmpty { return "\(p.name) 没有\(want)的版本" }
        return "\(p.name) 没有\(want)的版本，现在是\(ShortsStore.languageName(shown) ?? shown)"
    }

    @ViewBuilder
    private func footer(_ m: DSMetrics) -> some View {
        Group {
            if loadingGen != nil {
                if items.isEmpty {
                    ShortAuroraLoader(target: nil, status: "正在取片单…", compact: true)
                        .frame(height: 300)
                        .padding(.horizontal, m.margin)
                } else {
                    ProgressView().tint(.white).frame(maxWidth: .infinity).padding(.vertical, 24)
                }
            } else if let e = feedError {
                VStack(spacing: 10) {
                    Text(e).font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.secondary).multilineTextAlignment(.center)
                    Button("重试") {
                        more = true
                        Task { await nextPage() }
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else if items.isEmpty {
                Text("这里还没有剧").font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 40)
            } else if !more {
                Text("没有更多了").font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 16)
            }
            if let note = platform?.note {
                Text("\(platform?.name ?? "")：\(note)").font(ShortStyle.text(12, relativeTo: .caption1)).foregroundStyle(DSInk.tertiary).padding(.horizontal, m.margin)
            }
        }
    }

    /// 聚合搜索的结果：一句「在几个平台找到几部」、按平台筛的一排、合成一列的瀑布流（卡上标平台）、
    /// 没搜的「继续搜」和没响应的「重试」
    @ViewBuilder
    private func searchBlock(_ m: DSMetrics, width: CGFloat, extra: CGFloat) -> some View {
        if let r = found {
            let all = Self.ranked(r)
            let rows = searchFilter.map { f in all.filter { $0.platform == f } } ?? all
            Text(all.isEmpty ? (searchError ?? "没找到「\(r.q)」") : "在 \(r.results.count) 个平台找到 \(all.count) 部")
                .font(ShortStyle.text(13, .medium, relativeTo: .footnote))
                .foregroundStyle(all.isEmpty ? DSInk.tertiary : DSInk.secondary)
                .padding(.horizontal, m.margin)
                .padding(.trailing, extra)
                .padding(.top, 4)
            if r.results.count > 1 {
                searchChips(r, total: all.count, margin: m.margin)
                    .padding(.trailing, extra)
            }
            if !rows.isEmpty {
                ShortsWaterfall(slots: rows.map {
                    ShortFlowSlot.drama($0.drama, platform: $0.platform, badge: searchFilter == nil ? $0.name : nil,
                                        progress: store.progress($0.platform, $0.drama.id))
                }, width: Self.flowWidth(width, m, extra))
                    .padding(.leading, m.margin)
                    .padding(.trailing, extra > 0 ? 14 : m.margin)
            }
            searchFooter(r)
                .padding(.horizontal, m.margin)
                .padding(.trailing, extra)
        } else {
            ShortAuroraLoader(target: nil, status: "正在搜全部平台的「\(submitted)」…", compact: true)
                .frame(height: 280)
                .padding(.horizontal, m.margin)
                .padding(.trailing, extra)
        }
    }

    /// 按平台筛：全部 + 搜到的每一家（圆章、名字、几部）
    private func searchChips(_ r: ShortSearchAll, total: Int, margin: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                searchChip(nil, "全部", total)
                ForEach(r.results, id: \.platform) { g in searchChip(g.platform, g.name, g.items.count) }
            }
            .padding(.horizontal, margin)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func searchChip(_ id: String?, _ name: String, _ n: Int) -> some View {
        let on = searchFilter == id
        return Button {
            withAnimation(.snappy(duration: 0.25)) { searchFilter = id }
        } label: {
            HStack(spacing: 6) {
                if let id, let p = store.platforms.first(where: { $0.id == id }) {
                    ShortPlatformBadge(platform: p, size: 18)
                }
                Text(name).font(ShortStyle.text(13, on ? .semibold : .medium, relativeTo: .footnote))
                Text("\(n)").font(ShortStyle.text(12, .medium, relativeTo: .caption1)).opacity(0.6)
            }
            .foregroundStyle(on ? ShortStyle.accent : Color.white)
            .padding(.leading, id == nil ? 12 : 6)
            .padding(.trailing, 12)
            .padding(.vertical, 6)
            .background(on ? Color.white : Color.white.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// 结果下面：为了省额度没搜的几家（自己点「继续搜」）、出错 / 没响应的几家（「重试」）
    @ViewBuilder
    private func searchFooter(_ r: ShortSearchAll) -> some View {
        let names = { (ids: [String]) in ids.map { id in store.platforms.first { $0.id == id }?.name ?? id }.joined(separator: "、") }
        if !r.skipped.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("还有 \(r.skipped.count) 个平台没搜（\(names(r.skipped))）"
                     + (r.quota.map { "：今天的额度还剩 \(Int($0.remaining)) 次，先留给播放" } ?? ""))
                    .font(ShortStyle.text(12, relativeTo: .caption1))
                    .foregroundStyle(DSInk.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(searchingMore ? "正在搜…" : "继续搜这 \(r.skipped.count) 家") {
                    Task { await searchMore(r.skipped, force: true) }
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(searchingMore)
            }
            .padding(.top, 6)
        }
        if !r.failed.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(names(r.failed.map(\.platform))) 这次没搜成：\(r.failed[0].message)")
                    .font(ShortStyle.text(12, relativeTo: .caption1))
                    .foregroundStyle(DSInk.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(searchingMore ? "正在搜…" : "重试") {
                    Task { await searchMore(r.failed.map(\.platform), force: false) }
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(searchingMore)
            }
            .padding(.top, 6)
        }
    }

    /// 合成一列：名字完全对上的在前，然后是开头对上的、包含的，再是上游自己模糊匹配的；
    /// 同一档里各家轮着来（每家的第一部、再每家的第二部……），常用的平台在前
    static func ranked(_ r: ShortSearchAll) -> [(platform: String, name: String, drama: ShortDrama)] {
        let key = norm(r.q)
        var rows: [(score: Int, idx: Int, group: Int, platform: String, name: String, drama: ShortDrama)] = []
        for (g, group) in r.results.enumerated() {
            for (i, d) in group.items.enumerated() {
                let t = norm(d.title)
                let score = key.isEmpty ? 0 : t == key ? 3 : t.hasPrefix(key) ? 2 : t.contains(key) ? 1 : 0
                rows.append((score, i, g, group.platform, group.name, d))
            }
        }
        rows.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.idx != b.idx { return a.idx < b.idx }
            return a.group < b.group
        }
        return rows.map { ($0.platform, $0.name, $0.drama) }
    }

    /// 比名字时只看字和数字（大小写、空格、标点不算）
    static func norm(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    // MARK: 取

    /// 换平台、换片单、换语言、下拉刷新：旧的先压暗留着，新的取到了再交叉淡入，而且离换的那一下至少 0.4 秒
    /// （参考视频逐帧分析：下面的列表比头像落进胶囊晚一拍——先有因、后有果）
    private func firstPage() async {
        gen += 1
        page = 0
        more = true
        feedError = nil
        shownLang = nil
        refreshing = !items.isEmpty
        await load(page: 1, replacing: true)
    }

    private func nextPage() async {
        guard more, loadingGen != gen else { return }
        await load(page: page + 1, replacing: false)
    }

    private func load(page next: Int, replacing: Bool) async {
        guard let p = platform, !feed.isEmpty else {
            refreshing = false
            return
        }
        let g = gen
        let f = feed
        loadingGen = g
        defer { if loadingGen == g { loadingGen = nil } }
        let started = Date()
        let r = await store.feed(p.id, f, page: next)
        if replacing {
            let wait = 0.4 - Date().timeIntervalSince(started)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        guard g == gen else { return }
        switch r {
        case .success(let reply):
            withAnimation(replacing ? .easeInOut(duration: 0.28) : nil) {
                let known = replacing ? Set<String>() : Set(items.map(\.id))
                let fresh = reply.items.filter { !known.contains($0.id) }
                items = replacing ? fresh : items + fresh
                page = next
                more = (reply.more ?? false) && !fresh.isEmpty
                shownLang = reply.lang
                feedError = nil
                refreshing = false
            }
        case .failure(let e):
            more = false
            feedError = e.isNetwork ? "网络连接异常" : e.message
            if replacing {
                items = []
                refreshing = false
            }
        }
    }

    private func runSearch() async {
        let text = submitted
        found = nil
        searchFilter = nil
        searchError = nil
        guard !text.isEmpty else { return }
        // 常用的几家（当前这家在最前）：额度不够时先搜它们
        let prefer = ([platform?.id].compactMap { $0 } + store.stackPlatforms.map(\.id)).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let r = await store.searchAll(text, prefer: prefer)
        guard text == submitted else { return }
        switch r {
        case .success(let v):
            withAnimation(.easeOut(duration: 0.2)) { found = v }
        case .failure(let e) where e.status == 404 && e.code != "no_platform":
            // 后端还没有聚合搜索（没更新）：退回只搜这一家
            await searchOne(text)
        case .failure(let e):
            searchError = e.isNetwork ? "网络连接异常" : e.message
            found = ShortSearchAll(q: text, results: [], empty: [], failed: [], skipped: [], quota: nil)
        }
    }

    private func searchOne(_ text: String) async {
        guard let p = platform else { return }
        let r = await store.search(p.id, text)
        guard text == submitted else { return }
        switch r {
        case .success(let list):
            found = ShortSearchAll(q: text, results: list.isEmpty ? [] : [.init(platform: p.id, name: p.name, items: list)],
                                   empty: list.isEmpty ? [p.id] : [], failed: [], skipped: [], quota: nil)
        case .failure(let e):
            searchError = e.isNetwork ? "网络连接异常" : e.message
            found = ShortSearchAll(q: text, results: [], empty: [], failed: [], skipped: [], quota: nil)
        }
    }

    /// 「继续搜」（为了省额度没搜的那几家）、「重试」（没搜成的那几家）：搜完并进现在的结果里
    private func searchMore(_ ids: [String], force: Bool) async {
        guard let cur = found, !ids.isEmpty, !searchingMore else { return }
        searchingMore = true
        defer { searchingMore = false }
        let r = await store.searchAll(cur.q, prefer: ids, only: ids, force: force)
        guard cur.q == submitted, var m = found else { return }
        switch r {
        case .success(let v):
            m.results = m.results.filter { !ids.contains($0.platform) } + v.results
            m.empty = m.empty.filter { !ids.contains($0) } + v.empty
            m.failed = m.failed.filter { !ids.contains($0.platform) } + v.failed
            m.skipped = m.skipped.filter { !ids.contains($0) } + v.skipped
            m.quota = v.quota ?? m.quota
            withAnimation(.easeOut(duration: 0.2)) { found = m }
        case .failure(let e):
            searchError = e.isNetwork ? "网络连接异常" : e.message
        }
    }
}

// MARK: - 书架（收藏的、看过的）

struct ShortsSavedView: View {
    private let store = ShortsStore.shared
    @State private var kind: ShortSaved

    init(kind: ShortSaved) {
        _kind = State(initialValue: kind)
    }

    var body: some View {
        GeometryReader { geo in
            let m = DSMetrics(width: geo.size.width, leadingInset: geo.safeAreaInsets.leading, trailingInset: geo.safeAreaInsets.trailing, height: geo.size.height)
            let list = kind == .favorites ? store.favorites : store.history
            let extra = ShortsHomeView.freedColumn(geo.safeAreaInsets)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("书架", selection: $kind) {
                        Text("收藏").tag(ShortSaved.favorites)
                        Text("看过").tag(ShortSaved.history)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, m.margin)
                    .padding(.trailing, extra)
                    if list.isEmpty {
                        Text(kind == .favorites ? "还没有收藏：看剧时点右边的「收藏」" : "还没看过")
                            .font(ShortStyle.text(13, relativeTo: .footnote))
                            .foregroundStyle(DSInk.tertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                            .padding(.trailing, extra)
                    } else {
                        ShortsWaterfall(
                            slots: list.map { r in
                                ShortFlowSlot.drama(r.asDrama, platform: r.platform, badge: store.platformName(r.platform),
                                                    progress: store.progress(r.platform, r.drama))
                            },
                            width: ShortsHomeView.flowWidth(max(0, geo.size.width - m.margin * 2), m, extra),
                            removeLabel: kind == .favorites ? "取消收藏" : "从看过的里去掉",
                            onRemove: { remove($0) })
                            .padding(.leading, m.margin)
                            .padding(.trailing, extra > 0 ? 14 : m.margin)
                    }
                }
                .padding(.vertical, 12)
            }
            .ignoresSafeArea(.container, edges: extra > 0 ? .trailing : [])
        }
        .background(Color.black)
        .hidesNavChrome()
        .duoHidesTabBar()
        .navigationTitle(kind == .favorites ? "收藏" : "看过")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func remove(_ slot: ShortFlowSlot) {
        guard case .drama(let d, let p, _, _) = slot else { return }
        if kind == .favorites {
            store.toggleFavorite(p, d)
        } else if let r = store.history.first(where: { $0.platform == p && $0.drama == d.id }) {
            store.removeHistory(r)
        }
    }
}

// MARK: - 看剧

/// 只画画面（AVPlayerLayer）：控件是自己画的
struct ShortVideoLayer: UIViewRepresentable {
    let player: AVPlayer
    var fill: Bool

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        v.playerLayer.player = player
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        return v
    }

    func updateUIView(_ v: PlayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        let g: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if v.playerLayer.videoGravity != g { v.playerLayer.videoGravity = g }
    }
}

/// 选集：一格一集，正在看的是白的，放不了的带锁
struct ShortEpisodeGrid: View {
    let episodes: [ShortEpisodes.Ep]
    let current: Int?
    var watchedUpTo = 0
    let pick: (Int) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 10)], spacing: 10) {
            ForEach(episodes) { ep in
                let on = ep.n == current
                Button { pick(ep.n) } label: {
                    Text("\(ep.n)")
                        .font(ShortStyle.text(15, on ? .bold : .medium, relativeTo: .subheadline))
                        .monospacedDigit()
                        .foregroundStyle(on ? ShortStyle.accent : (ep.ok ? (ep.n < watchedUpTo ? DSInk.secondary : Color.white) : DSInk.tertiary))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(on ? Color.white : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            if !ep.ok {
                                Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(DSInk.tertiary).padding(5)
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(!ep.ok)
                .accessibilityLabel(on ? "第 \(ep.n) 集，正在看" : "第 \(ep.n) 集")
            }
        }
    }
}

struct ShortWatchView: View {
    let target: ShortWatchTarget
    private let store = ShortsStore.shared
    private let playback = ShortPlayback.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var meta: ShortEpisodes?
    @State private var loadError: String?
    @State private var current: Int?
    @State private var showEpisodes = false
    @State private var introOpen = false
    @State private var scrub: Double?
    @State private var resumeEpisode: Int?
    @State private var resumePosition: Double = 0
    @State private var watchedUpTo = 0
    /// 底下那块（名字、第几集、简介、选集、进度条）：放着时 3.5 秒没碰就模糊着淡出（底边留一条细进度），点一下画面再出来
    @State private var chromeShown = true
    @State private var hideTask: Task<Void, Never>?
    /// 加载动画：一集加载超过 0.25 秒才出来（翻过去就已经放起来的不闪一下），放起来就淡出
    @State private var loaderShown = false
    @State private var loaderTask: Task<Void, Never>?

    /// 收藏、倍速、字幕那一列摆在哪：slot 是那一列多宽（钮在里面居中），offset 是它离屏边多远
    private struct Rail {
        let slot: CGFloat
        let offset: CGFloat
        let leading: Bool
        var reserve: CGFloat { slot + offset }
    }

    /// 分集表带回来的名字、封面、简介补上（从收藏、看过进来的只有名字和封面）
    private var drama: ShortDrama {
        let d = target.drama
        guard let m = meta else { return d }
        return ShortDrama(id: d.id, title: d.title.isEmpty ? (m.title ?? d.title) : d.title, cover: d.cover ?? m.cover,
                          intro: d.intro ?? m.intro, eps: max(d.eps ?? 0, m.total), tags: d.tags)
    }

    private var episodes: [ShortEpisodes.Ep] { meta?.episodes ?? [] }
    private var total: Int { max(meta?.total ?? 0, episodes.count, target.drama.eps ?? 0) }
    private var isCurrent: Bool { playback.drama?.id == target.drama.id && playback.platform == target.platform }

    private func nextEpisode(after n: Int?) -> Int? {
        guard let n, let i = episodes.firstIndex(where: { $0.n == n }) else { return nil }
        return episodes[(i + 1)...].first { $0.ok }?.n
    }

    var body: some View {
        GeometryReader { geo in
            let ins = geo.safeAreaInsets
            let full = CGSize(width: geo.size.width + ins.leading + ins.trailing, height: geo.size.height + ins.top + ins.bottom)
            let wide = full.width >= 700 || (full.width > full.height && full.width >= 560)
            let panel: CGFloat = wide ? min(400, max(300, full.width * 0.34)) : 0
            let rail = railPlacement(ins: ins, wide: wide)
            HStack(spacing: 0) {
                stage(CGSize(width: full.width - panel, height: full.height), ins: ins, wide: wide, rail: rail)
                if wide {
                    sidePanel
                        .padding(.top, ins.top)
                        .padding(.trailing, ins.trailing)
                        .padding(.bottom, ins.bottom)
                        .frame(width: panel, height: full.height)
                        .background(Color(white: 0.06))
                }
            }
            .frame(width: full.width, height: full.height)
            .background(Color.black)
            .ignoresSafeArea()
        }
        .background(Color.black)
        .toolbar(.hidden, for: .navigationBar)
        // 整屏：自己画的导航胶囊（iPhone 底下、iPhone Duo 侧边那一列）和系统标签栏都收起，免得压住底下的控件
        .hidesNavChrome()
        .duoHidesTabBar()
        .persistentSystemOverlays(.hidden)
        .task { await load() }
        .onDisappear {
            hideTask?.cancel()
            loaderTask?.cancel()
            playback.stop()
        }
        .onChange(of: playback.state) { _, s in
            // 放起来了：几秒后收起；停了、出错、放完：一直亮着
            if s == .playing { showChrome() } else if s != .loading { showChrome(autoHide: false) }
            loaderTask?.cancel()
            if s == .loading {
                loaderTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, playback.state == .loading else { return }
                    withAnimation(.easeOut(duration: 0.3)) { loaderShown = true }
                }
            } else if loaderShown {
                withAnimation(.easeOut(duration: 0.45)) { loaderShown = false }
            }
        }
        .sheet(isPresented: $showEpisodes, onDismiss: { showChrome() }) { episodeSheet }
    }

    /// iPhone Duo 折起：放进系统状态栏那一列（用户圈的蓝框），钮的中线对着状态栏的中线（DuoRail：主页侧边导航量到的）；
    /// 别的 iPhone：右边缘一条 64 点宽；宽屏：画面那块的右边缘
    private func railPlacement(ins: EdgeInsets, wide: Bool) -> Rail {
        if !wide, DuoLayout.hasSideColumn(leading: ins.leading, trailing: ins.trailing) {
            if ins.leading > ins.trailing { return Rail(slot: ins.leading, offset: 0, leading: true) }
            return Rail(slot: (DuoRail.shared.fromTrailing ?? ins.trailing / 2) * 2, offset: 0, leading: false)
        }
        return Rail(slot: 64, offset: wide ? 0 : ins.trailing, leading: false)
    }

    // MARK: 底下那块：几秒没碰就收起

    private func showChrome(autoHide: Bool = true) {
        hideTask?.cancel()
        if !chromeShown { withAnimation(.easeOut(duration: 0.25)) { chromeShown = true } }
        // 用旁白时不收（收起来就摸不到了）
        guard autoHide, !voiceOver, playback.state == .playing else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, scrub == nil, !showEpisodes, playback.state == .playing else { return }
            withAnimation(.easeInOut(duration: 0.8)) { chromeShown = false }
        }
    }

    // MARK: 取分集表、开第一集

    private func load() async {
        playback.onEnded = { n in advance(after: n) }
        switch await store.episodes(target.platform, target.drama.id) {
        case .success(let m):
            guard !m.episodes.isEmpty else {
                loadError = "这部剧现在没有能看的集"
                return
            }
            meta = m
            let saved = store.progress(target.platform, target.drama.id)
            watchedUpTo = saved?.episode ?? 0
            let want = target.episode ?? saved?.episode ?? m.episodes.first!.n
            let n = m.episodes.contains { $0.n == want && $0.ok } ? want : (m.episodes.first { $0.ok }?.n ?? m.episodes.first!.n)
            if target.episode == nil, saved?.episode == n, let p = saved?.position, p > 3 {
                resumeEpisode = n
                resumePosition = p
            }
            await Task.yield()
            current = n
        case .failure(let e):
            loadError = e.isNetwork ? "网络连接异常，请重试" : e.message
        }
    }

    private func open(_ n: Int) {
        let r = n == resumeEpisode ? resumePosition : 0
        resumeEpisode = nil
        watchedUpTo = max(watchedUpTo, n)
        playback.open(platform: target.platform, drama: drama, episode: n, resume: r)
    }

    private func go(_ n: Int) {
        guard n != current else { return }
        if let c = current, abs(n - c) == 1 {
            withAnimation(.easeInOut(duration: 0.35)) { current = n }
        } else {
            current = n
        }
    }

    /// 一集放完：翻到下一集；最后一集就停在「全剧终」
    private func advance(after n: Int) {
        guard let next = nextEpisode(after: n) else { return }
        withAnimation(.easeInOut(duration: 0.4)) { current = next }
    }

    // MARK: 画面

    private func stage(_ size: CGSize, ins: EdgeInsets, wide: Bool, rail: Rail) -> some View {
        ZStack {
            Color.black
            if let e = loadError {
                failure(e) { Task { loadError = nil; await load() } }
            } else if episodes.isEmpty {
                ShortAuroraLoader(target: nil, status: "正在打开…")
            } else {
                pager(size, wide: wide)
                if isCurrent, loaderShown {
                    ShortAuroraLoader(target: playback.loadProgress, status: playback.loadProgress < 0.6 ? "正在准备…" : "正在载入画面…")
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                    .frame(height: min(320, size.height * 0.42))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .opacity(chromeShown ? 1 : 0)
                    .allowsHitTesting(false)
                LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: ins.top + 90)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                centerState
                controls(ins: ins, wide: wide, rail: rail)
                railColumn(ins: ins, rail: rail)
                if isCurrent, !chromeShown { thinProgress(width: size.width, ins: ins) }
            }
            topBar
                .padding(.top, ins.top + 4)
                .padding(.leading, ins.leading + 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func pager(_ size: CGSize, wide: Bool) -> some View {
        // 竖的画面默认铺满整个屏（用户要求：短剧默认覆盖全屏幕；两边或上下裁掉一点）；横的画面、宽屏留黑边
        let fill = !wide && playback.videoAspect < 1
        return ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(episodes) { ep in
                    page(ep, fill: fill)
                        .frame(width: size.width, height: size.height)
                        .id(ep.n)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.hidden)
        .contentMargins(0, for: .scrollContent)
        .ignoresSafeArea()
        .onChange(of: current) { _, n in
            guard let n else { return }
            open(n)
            showChrome()
        }
    }

    private func page(_ ep: ShortEpisodes.Ep, fill: Bool) -> some View {
        ZStack {
            Color.black
            if isCurrent, playback.episode == ep.n {
                ShortVideoLayer(player: playback.player, fill: fill)
            } else {
                RemoteImage(url: drama.coverURL, maxPixel: 500)
                    .blur(radius: 28)
                    .opacity(0.4)
                    .clipped()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard isCurrent, playback.episode == ep.n else { return }
            // 底下那块收着：点一下只把它叫出来；亮着：暂停 / 接着放
            if chromeShown || voiceOver { playback.togglePause() }
            showChrome()
        }
        .accessibilityElement()
        .accessibilityLabel("第 \(ep.n) 集")
        .accessibilityAddTraits(.startsMediaSession)
        .accessibilityAction(named: "播放或暂停") { playback.togglePause() }
    }

    @ViewBuilder
    private var centerState: some View {
        if isCurrent {
            switch playback.state {
            case .loading:
                EmptyView()
            case .paused:
                Image(systemName: "play.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.5), radius: 12)
                    .allowsHitTesting(false)
            case .failed(let msg):
                failure(msg) { playback.retry() }
            case .ended where nextEpisode(after: playback.episode) == nil:
                VStack(spacing: 14) {
                    Text("全剧终").font(ShortStyle.title(26, relativeTo: .title2)).foregroundStyle(.white)
                    Text(drama.title).font(ShortStyle.text(14, relativeTo: .subheadline)).foregroundStyle(DSInk.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        if let first = episodes.first?.n { Button("从第 1 集重看") { go(first) }.buttonStyle(.bordered) }
                        Button("返回") { dismiss() }.buttonStyle(.bordered)
                    }
                    .tint(.white)
                }
                .padding(24)
            default:
                EmptyView()
            }
        }
    }

    private func failure(_ msg: String, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32))
                .foregroundStyle(DSInk.secondary)
            Text(msg)
                .font(ShortStyle.text(15, .medium, relativeTo: .subheadline))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("重试", action: retry).buttonStyle(.bordered)
                if let next = nextEpisode(after: current) { Button("下一集") { go(next) }.buttonStyle(.bordered) }
            }
            .tint(.white)
        }
    }

    private var topBar: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.left")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .glassEffect(.regular, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回")
    }

    /// 底下那块：字幕（一直在）+ 名字、第几集、简介、选集、进度条（几秒没碰就模糊着淡出）。右边让出收藏那一列
    private func controls(ins: EdgeInsets, wide: Bool, rail: Rail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer(minLength: 0)
            if let cue = playback.cue, isCurrent {
                Text(cue)
                    .font(ShortStyle.text(wide ? 20 : 17, .semibold, relativeTo: .body))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.9), radius: 3)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 12) {
                info(wide: wide)
                progressRow
            }
            .opacity(chromeShown ? 1 : 0)
            .blur(radius: chromeShown ? 0 : 18)
            .allowsHitTesting(chromeShown)
            .accessibilityHidden(!chromeShown)
        }
        .padding(.leading, rail.leading ? rail.reserve + 4 : ins.leading + 16)
        .padding(.trailing, rail.leading ? (wide ? 0 : ins.trailing) + 12 : rail.reserve + 4)
        .padding(.bottom, ins.bottom + 8)
    }

    /// 收藏、倍速、字幕：一直在，底边和进度条对齐
    private func railColumn(ins: EdgeInsets, rail: Rail) -> some View {
        let edge: Edge.Set = rail.leading ? .leading : .trailing
        return railButtons
            .frame(width: rail.slot)
            .padding(edge, rail.offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: rail.leading ? .bottomLeading : .bottomTrailing)
            .padding(.bottom, ins.bottom + 8)
    }

    /// 底下那块收起时：底边一条细进度
    private func thinProgress(width: CGFloat, ins: EdgeInsets) -> some View {
        let f = playback.duration > 0 ? min(1, max(0, playback.position / playback.duration)) : 0
        return ZStack(alignment: .leading) {
            Rectangle().fill(Color.white.opacity(0.2))
            Rectangle().fill(Color.white).frame(width: width * CGFloat(f))
        }
        .frame(width: width, height: 2)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, max(2, ins.bottom - 10))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transition(.opacity)
    }

    private func info(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(drama.title)
                .font(ShortStyle.title(wide ? 22 : 19, relativeTo: .title3))
                .tracking(-0.3)
                .lineSpacing(2)
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(episodeLine)
                .font(ShortStyle.text(13, .medium, relativeTo: .footnote))
                .foregroundStyle(.white.opacity(0.8))
            if !wide {
                if let intro = drama.intro {
                    Text(intro)
                        .font(ShortStyle.text(13.5, relativeTo: .footnote))
                        .lineSpacing(2)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(introOpen ? 10 : 2)
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) { introOpen.toggle() }
                            showChrome()
                        }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(introOpen ? "收起简介" : "展开简介")
                }
                Button {
                    hideTask?.cancel()
                    showEpisodes = true
                } label: {
                    Label("选集 · 共 \(total) 集", systemImage: "square.grid.3x3")
                        .font(ShortStyle.text(13, .semibold, relativeTo: .footnote))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .glassEffect(.regular, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .shadow(color: .black.opacity(0.4), radius: 6)
    }

    private var episodeLine: String {
        let n = current ?? playback.episode
        let name = store.platformName(target.platform)
        return total > 0 ? "第 \(n) 集 · 共 \(total) 集 · \(name)" : "第 \(n) 集 · \(name)"
    }

    private var railButtons: some View {
        let fav = store.isFavorite(target.platform, target.drama.id)
        return VStack(spacing: 16) {
            railButton(fav ? "star.fill" : "star", fav ? "已收藏" : "收藏", tint: fav ? .yellow : .white) {
                store.toggleFavorite(target.platform, drama)
            }
            Menu {
                ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { (s: Double) in
                    Button {
                        playback.setSpeed(Float(s))
                    } label: {
                        if Float(s) == store.speed { Label(speedText(Float(s)), systemImage: "checkmark") } else { Text(speedText(Float(s))) }
                    }
                }
            } label: {
                railLabel("gauge.with.needle", store.speed == 1 ? "倍速" : speedText(store.speed), tint: .white)
            }
            .accessibilityLabel("倍速：\(speedText(store.speed))")
            if playback.hasSubtitles {
                railButton(store.subtitlesOn ? "captions.bubble.fill" : "captions.bubble", "字幕", tint: store.subtitlesOn ? .white : DSInk.tertiary) {
                    store.setSubtitles(!store.subtitlesOn)
                }
            }
        }
    }

    private func speedText(_ s: Float) -> String {
        var t = String(format: "%.2f", Double(s))
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t + "×"
    }

    private func railButton(_ icon: String, _ label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) { railLabel(icon, label, tint: tint) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func railLabel(_ icon: String, _ label: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .glassEffect(.regular, in: Circle())
            Text(label)
                .font(ShortStyle.text(11, .medium, relativeTo: .caption2))
                .foregroundStyle(.white.opacity(0.85))
                .shadow(color: .black.opacity(0.6), radius: 3)
        }
    }

    private var progressRow: some View {
        HStack(spacing: 10) {
            Text(clock(scrub ?? playback.position))
            Slider(value: Binding(get: { min(scrub ?? playback.position, max(1, playback.duration)) }, set: { scrub = $0 }),
                   in: 0...max(1, playback.duration),
                   onEditingChanged: { editing in
                       if editing {
                           hideTask?.cancel()
                       } else if let s = scrub {
                           playback.seek(to: s)
                           scrub = nil
                           showChrome()
                       }
                   })
            .tint(.white)
            .disabled(!isCurrent || playback.duration <= 0)
            .accessibilityLabel("进度")
            Text(clock(playback.duration))
        }
        .font(ShortStyle.text(11, .medium, relativeTo: .caption2).monospacedDigit())
        .foregroundStyle(.white.opacity(0.8))
    }

    private func clock(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "0:00" }
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    // MARK: 宽屏的右边、窄屏的选集

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(drama.title)
                    .font(ShortStyle.title(22, relativeTo: .title3))
                    .tracking(-0.3)
                    .lineSpacing(2)
                    .foregroundStyle(.white)
                    .lineLimit(3)
                Text(total > 0 ? "\(store.platformName(target.platform)) · 共 \(total) 集" : store.platformName(target.platform))
                    .font(ShortStyle.text(13, relativeTo: .footnote))
                    .foregroundStyle(DSInk.tertiary)
                if let tags = drama.tags, !tags.isEmpty {
                    Text(tags.joined(separator: " · ")).font(ShortStyle.text(13, .medium, relativeTo: .footnote)).foregroundStyle(DSInk.secondary)
                }
                if let intro = drama.intro {
                    Text(intro).font(ShortStyle.text(14, relativeTo: .subheadline)).lineSpacing(3).foregroundStyle(DSInk.secondary).lineLimit(8)
                }
            }
            .padding(20)
            Divider().overlay(DSFill.hairline)
            ScrollView {
                ShortEpisodeGrid(episodes: episodes, current: current, watchedUpTo: watchedUpTo) { go($0) }
                    .padding(16)
            }
        }
    }

    private var episodeSheet: some View {
        NavigationStack {
            ScrollView {
                ShortEpisodeGrid(episodes: episodes, current: current, watchedUpTo: watchedUpTo) { n in
                    showEpisodes = false
                    go(n)
                }
                .padding(20)
            }
            .navigationTitle("选集 · 共 \(total) 集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { showEpisodes = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
