import AVKit
import SwiftUI
import Translation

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

/// 瀑布流里的一部剧：上面 3 : 4 海报（ShortCardPoster），下面名字和类型（ShortCardText）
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
/// 右上角平台名（混着几家时）
struct ShortCardPoster: View {
    let drama: ShortDrama
    var badge: String?
    var progress: ShortRef?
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
                }
            }
            .clipped()
    }
}

/// 卡上海报下面那一块：名字（最多三行）、两个类型标签
struct ShortCardText: View {
    let drama: ShortDrama

    private var tags: [String] { Array((drama.tags ?? []).prefix(2)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(drama.title)
                .font(ShortStyle.title(14, relativeTo: .subheadline))
                .lineSpacing(2)
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if !tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(tags, id: \.self) { chip($0) }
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
                    .font(.system(size: size * 0.36, weight: .heavy))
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
            // 大标题（学「Must Eat」的头图）：平台名、「中文」小牌子，下面一行收藏几部、看过几部（点了去书架）
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 10) {
                    if let current {
                        Text(current.name)
                            .font(ShortStyle.title(32, relativeTo: .largeTitle))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .id(current.id)
                            .transition(.asymmetric(insertion: .push(from: .bottom), removal: .push(from: .top)).combined(with: .opacity))
                        if current.chinese {
                            Text("中文")
                                .font(ShortStyle.text(12, .bold, relativeTo: .caption1))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.25)))
                                .environment(\.colorScheme, .dark)
                        }
                    }
                }
                NavigationLink(value: Route.shortsSaved(.favorites)) {
                    HStack(spacing: 0) {
                        Text("收藏 ")
                        Text("\(store.favorites.count)").foregroundStyle(.white).fontWeight(.bold)
                        Text(" 部 · 看过 ")
                        Text("\(store.history.count)").foregroundStyle(.white).fontWeight(.bold)
                        Text(" 部")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .padding(.leading, 4)
                    }
                    .font(ShortStyle.text(14, .medium, relativeTo: .subheadline))
                    .foregroundStyle(DSInk.secondary)
                }
                .buttonStyle(.plain)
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

// MARK: - 片单（用户要求 2026-12-16：「学习布局以改进短剧主页」，附 TikTok「Must Eat」两张截图）
//   照它的版式：上面大标题 + 一行数字（收藏几部、看过几部）；片单做成文件夹页签，选中的那一页和下面连成一片；
//   一排筛选（排序、类型、没看过、收藏的，都在本机筛已经取到的，不花接口额度）；一部剧一大条——名字和收藏、
//   平台和集数、一行类型；一排横滑的卡（海报 + 第几集，点哪集从哪集看）；一张「剧情」卡（像它的评价卡，右上角大引号）；
//   底下浮一个「继续看」（像它的「查看地图」）

/// 文件夹页签：没选的在一条浅色的槽里，选中的那一页是黑的、下沿两边往外翻，和下面的内容连成一片；换页签时那一页滑过去
struct ShortFolderTabs: View {
    let platform: ShortPlatform
    let current: String
    let select: (String) -> Void
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach(platform.feeds, id: \.key) { f in
                let on = f.key == current
                Button { select(f.key) } label: {
                    Text(f.name)
                        .font(ShortStyle.text(16, on ? .bold : .semibold, relativeTo: .headline))
                        .foregroundStyle(on ? Color.white : Color.white.opacity(0.5))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background {
                            if on {
                                ShortFolderTabShape()
                                    .fill(Color.black)
                                    .matchedGeometryEffect(id: "tab", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .zIndex(on ? 1 : 0)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.08))
        }
        .clipped()
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: current)
    }
}

/// 选中的那一页：上面两个圆角，下沿两边往外翻成弧（和下面的内容接上）
struct ShortFolderTabShape: Shape {
    var radius: CGFloat = 18
    var flare: CGFloat = 14

    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = min(radius, r.height / 2)
        let f = flare
        p.move(to: CGPoint(x: r.minX - f, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - f), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
        p.addQuadCurve(to: CGPoint(x: r.minX + c, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + c), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - f))
        p.addQuadCurve(to: CGPoint(x: r.maxX + f, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// 片单怎么排（本机排已经取到的）
enum ShortFeedSort: String, CaseIterable, Identifiable {
    case feed, fewest, most

    var id: String { rawValue }

    var title: String {
        switch self {
        case .feed: return "默认顺序"
        case .fewest: return "集数少的先"
        case .most: return "集数多的先"
        }
    }
}

/// 片单里的一部（学「Must Eat」的一家店）
struct ShortFeedEntry: View {
    let drama: ShortDrama
    let platform: ShortPlatform
    /// 页面的宽（卡按它定大小）、左右页边、右边让出的那一列（iPhone Duo 侧边）
    let width: CGFloat
    let margin: CGFloat
    let trailing: CGFloat
    private let store = ShortsStore.shared

    /// 第几集那几张卡取海报的哪一块（同一张海报放大了取不同的地方，一张一个样子）
    private static let anchors: [UnitPoint] = [.top, .bottom, .topLeading, .bottomTrailing, .leading, .trailing, .topTrailing, .bottomLeading]
    private static let orange = Color(red: 1, green: 0.62, blue: 0.28)

    private var cardW: CGFloat { min(156, max(116, width * 0.34)).rounded() }
    private var cardH: CGFloat { (cardW * 4 / 3).rounded() }

    var body: some View {
        let pid = platform.id
        let progress = store.progress(pid, drama.id)
        let fav = store.isFavorite(pid, drama.id)
        let watch = Route.shortWatch(ShortWatchTarget(platform: pid, drama: drama))
        let tags = Array((drama.tags ?? []).prefix(3))
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    NavigationLink(value: watch) {
                        Text(drama.title)
                            .font(ShortStyle.title(21, relativeTo: .title3))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    Button {
                        store.toggleFavorite(pid, drama)
                    } label: {
                        Image(systemName: fav ? "star.fill" : "star")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(fav ? Color.yellow : Color.white.opacity(0.7))
                            .frame(width: 36, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .sensoryFeedback(.selection, trigger: fav)
                    .accessibilityLabel(fav ? "取消收藏" : "收藏")
                }
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        ShortPlatformBadge(platform: platform, size: 17)
                        Text(platform.name)
                    }
                    .font(ShortStyle.text(12, .semibold, relativeTo: .caption1))
                    .foregroundStyle(.white)
                    .padding(.leading, 3)
                    .padding(.trailing, 9)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.12), in: Capsule())
                    if let n = drama.eps, n > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill").font(.system(size: 9, weight: .bold))
                            Text("\(n) 集")
                        }
                        .font(ShortStyle.text(13, .semibold, relativeTo: .footnote))
                        .foregroundStyle(.white)
                    }
                }
                if progress != nil || !tags.isEmpty {
                    HStack(spacing: 0) {
                        if let p = progress {
                            Text(p.total.map { "看到 \(p.episode)/\($0) 集" } ?? "看到第 \(p.episode) 集")
                                .foregroundStyle(Self.orange)
                                .fontWeight(.semibold)
                            if !tags.isEmpty { Text(" · ").foregroundStyle(DSInk.tertiary) }
                        }
                        Text(tags.joined(separator: " · ")).foregroundStyle(DSInk.secondary)
                    }
                    .font(ShortStyle.text(14, relativeTo: .subheadline))
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, margin)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    posterCard(watch, progress: progress)
                    ForEach(episodeNumbers(progress), id: \.self) { k in
                        episodeCard(k, pid: pid, mark: progress?.episode == k)
                    }
                }
                .padding(.horizontal, margin)
            }
            .scrollBounceBehavior(.basedOnSize)
            if let intro = drama.intro?.trimmingCharacters(in: .whitespacesAndNewlines), !intro.isEmpty {
                NavigationLink(value: watch) { synopsis(intro) }
                    .buttonStyle(PressableStyle(scale: 0.98))
                    .padding(.horizontal, margin)
            }
        }
        .padding(.trailing, trailing)
    }

    /// 海报后面跟几张「第几集」：从第 1 集起（看过的从第 2 集起，第 1 张就是「继续」），最多 7 张
    private func episodeNumbers(_ p: ShortRef?) -> [Int] {
        let total = drama.eps ?? p?.total ?? 6
        let first = p == nil ? 2 : 1
        let last = min(max(total, 0), 8)
        return first <= last ? Array(first...last) : []
    }

    /// 第一张：整张海报；左下角「第 1 集」或者「继续 · 第 N 集」
    private func posterCard(_ watch: Route, progress: ShortRef?) -> some View {
        NavigationLink(value: watch) {
            Color.clear
                .frame(width: cardW, height: cardH)
                .overlay { RemoteImage(url: drama.coverURL, maxPixel: 600) }
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom).frame(height: 70)
                }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 5) {
                        ShortPlatformBadge(platform: platform, size: 20)
                        Text(progress.map { "继续 · 第 \($0.episode) 集" } ?? "第 1 集")
                            .font(ShortStyle.text(12, .semibold, relativeTo: .caption1))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(10)
                }
                .overlay(alignment: .topTrailing) { playMark }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(progress.map { "继续看第 \($0.episode) 集" } ?? "从第 1 集看")
    }

    /// 后面几张：同一张海报放大取一块、压暗，大大的集数；点了从这一集看。看到的那一集描白边
    private func episodeCard(_ k: Int, pid: String, mark: Bool) -> some View {
        NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: pid, drama: drama, episode: k))) {
            Color.clear
                .frame(width: cardW, height: cardH)
                .overlay {
                    RemoteImage(url: drama.coverURL, maxPixel: 600)
                        .scaleEffect(1.8, anchor: Self.anchors[k % Self.anchors.count])
                }
                .overlay { LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom) }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(k < 10 ? "0\(k)" : "\(k)")
                            .font(.system(size: 36, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                        Text(mark ? "看到这一集" : "第 \(k) 集")
                            .font(ShortStyle.text(12, .semibold, relativeTo: .caption1))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(12)
                }
                .overlay(alignment: .topTrailing) { playMark }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    if mark { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white, lineWidth: 2) }
                }
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("从第 \(k) 集看")
    }

    private var playMark: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.4), radius: 3)
            .padding(10)
    }

    /// 剧情卡：像「Must Eat」的评价卡，浅色底、右上角一个大引号
    private func synopsis(_ intro: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "text.alignleft").font(.system(size: 12, weight: .bold))
                Text("剧情").font(ShortStyle.text(15, .bold, relativeTo: .subheadline))
            }
            .foregroundStyle(.white)
            Text(intro)
                .font(ShortStyle.text(14, relativeTo: .subheadline))
                .lineSpacing(3)
                .foregroundStyle(.white.opacity(0.78))
                .multilineTextAlignment(.leading)
                .lineLimit(3)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Image(systemName: "quote.closing")
                .font(.system(size: 30, weight: .black))
                .foregroundStyle(.white.opacity(0.08))
                .padding(14)
        }
    }
}

// MARK: - 吸顶片单栏（用户要求 2026-12-15 起照 Adobe Creative Cloud「creativity-and-design」那页改过一轮：
//   首屏海报展开、磁吸叠卡、9 : 16 卡、两列、对齐瀑布流……2026-12-16 真机反馈最后只留下片单栏「保留这个设计」，
//   磁吸叠放、首屏那三张海报和展开动效、「先追这几部。」和最前面几排都去掉了，整页就是一个瀑布流）
//   平时是一条铺满的平栏；滑过去吸在顶上时变成悬浮的圆角毛玻璃卡（左右缩进 10、圆角 22、半透明），
//   左边多出当前平台的小圆章。到点切换、用弹簧过渡（只在吸上 / 放开那一下重算页面）

struct ShortStickyBar: View {
    let platform: ShortPlatform
    let current: String
    @Binding var feedKey: String
    let pinned: Bool
    let margin: CGFloat
    let extra: CGFloat

    var body: some View {
        Group {
            if pinned {
                glass.transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            } else {
                // 平时：文件夹页签（学「Must Eat」），和下面的片单连成一片
                ShortFolderTabs(platform: platform, current: current) { feedKey = $0 }
                    .padding(.trailing, extra)
                    .transition(.opacity)
            }
        }
    }

    /// 吸在顶上：悬浮的圆角毛玻璃卡（用户要求「保留这个设计」）
    private var glass: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return HStack(spacing: 12) {
            ShortPlatformBadge(platform: platform, size: 26)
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
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(shape.fill(.ultraThinMaterial))
        .overlay(shape.strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
        .clipShape(shape)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.trailing, extra)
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
    /// 片单栏吸在顶上了（Adobe 那页的悬浮卡）、它在内容里原本在哪
    @State private var barPinned = false
    @State private var barAnchor: CGFloat = .greatestFiniteMagnitude
    /// 一排筛选（学「Must Eat」）：都在本机筛已经取到的，不花接口额度
    @State private var sortMode: ShortFeedSort = .feed
    @State private var tagFilter: String?
    @State private var unwatchedOnly = false
    @State private var favoritesOnly = false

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
                .padding(.bottom, 96)
                .coordinateSpace(.named("shortsHome"))
            }
            .scrollDismissesKeyboard(.immediately)
            .ignoresSafeArea(.container, edges: extra > 0 ? .trailing : [])
            // 底下浮一个「继续看」（学「Must Eat」的「查看地图」）：最近看的那部接着看
            .overlay(alignment: .bottom) {
                if submitted.isEmpty, !pickerOpen, let ref = store.history.first {
                    resumeButton(ref)
                        .padding(.bottom, 12)
                        .padding(.trailing, extra)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // 滑过片单栏原本的位置：它吸上去、变成悬浮卡（只在这一下切换，不是每一帧）
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.contentInsets.top > barAnchor + 15
            } action: { _, now in
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { barPinned = now }
            }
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
                .padding(.top, 6)
                .padding(.bottom, 20)
                .background(alignment: .bottom) { heroBackdrop }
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
                    VStack(alignment: .leading, spacing: 22) {
                        filterChips(m, extra: extra)
                        if let p = platform {
                            let list = shown
                            LazyVStack(alignment: .leading, spacing: 40) {
                                ForEach(Array(list.enumerated()), id: \.element.id) { i, d in
                                    ShortFeedEntry(drama: d, platform: p, width: m.width, margin: m.margin, trailing: extra)
                                        .onAppear { if i >= list.count - 3 { Task { await nextPage() } } }
                                }
                            }
                            .opacity(refreshing ? 0.35 : 1)
                            .animation(.easeOut(duration: 0.18), value: refreshing)
                        }
                        footer(m).padding(.trailing, extra)
                    }
                    .padding(.top, 4)
                    .modifier(ShortPickerDim(open: $pickerOpen))
                } header: {
                    if let p = platform {
                        ShortStickyBar(platform: p, current: feed, feedKey: $feedKey, pinned: barPinned,
                                       margin: m.margin, extra: extra)
                    }
                }
            }
        }
    }

    /// 这一页的片单按那一排筛选筛过、排过的
    private var shown: [ShortDrama] {
        let pid = platform?.id ?? ""
        var list = items
        if let t = tagFilter { list = list.filter { $0.tags?.contains(t) == true } }
        if unwatchedOnly { list = list.filter { store.progress(pid, $0.id) == nil } }
        if favoritesOnly { list = list.filter { store.isFavorite(pid, $0.id) } }
        switch sortMode {
        case .feed: break
        case .fewest: list.sort { ($0.eps ?? .max) < ($1.eps ?? .max) }
        case .most: list.sort { ($0.eps ?? 0) > ($1.eps ?? 0) }
        }
        return list
    }

    /// 「类型」里列哪些：已经取到的片单里出现最多的 12 个
    private var topTags: [String] {
        var count: [String: Int] = [:]
        for d in items { for t in d.tags ?? [] where !t.isEmpty { count[t, default: 0] += 1 } }
        return count.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(12).map(\.key)
    }

    private var filtering: Bool { sortMode != .feed || tagFilter != nil || unwatchedOnly || favoritesOnly }

    /// 一排筛选（学「Must Eat」的「排序方式 · 区域 · 美食 · 营业中」）：最前面那个圆的点了全部清掉
    private func filterChips(_ m: DSMetrics, extra: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy) {
                        sortMode = .feed
                        tagFilter = nil
                        unwatchedOnly = false
                        favoritesOnly = false
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(filtering ? ShortStyle.accent : Color.white.opacity(0.88))
                        .frame(width: 44, height: 36)
                        .background { Capsule().fill(filtering ? Color.white : Color.clear) }
                        .overlay { Capsule().strokeBorder(Color.white.opacity(filtering ? 0 : 0.22), lineWidth: 1) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(filtering ? "清掉筛选" : "筛选")
                Menu {
                    Picker("排序方式", selection: $sortMode) {
                        ForEach(ShortFeedSort.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    chip(sortMode == .feed ? "排序方式" : sortMode.title, on: sortMode != .feed, menu: true)
                }
                Menu {
                    Button("全部类型") { tagFilter = nil }
                    ForEach(topTags, id: \.self) { t in
                        Button { tagFilter = t } label: {
                            if t == tagFilter { Label(t, systemImage: "checkmark") } else { Text(t) }
                        }
                    }
                } label: {
                    chip(tagFilter ?? "类型", on: tagFilter != nil, menu: true)
                }
                Button { withAnimation(.snappy) { unwatchedOnly.toggle() } } label: { chip("没看过", on: unwatchedOnly, menu: false) }
                    .buttonStyle(.plain)
                Button { withAnimation(.snappy) { favoritesOnly.toggle() } } label: { chip("收藏的", on: favoritesOnly, menu: false) }
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, m.margin)
        }
        .scrollBounceBehavior(.basedOnSize)
        .padding(.trailing, extra)
    }

    private func chip(_ text: String, on: Bool, menu: Bool) -> some View {
        HStack(spacing: 5) {
            Text(text)
                .font(ShortStyle.text(14, .medium, relativeTo: .subheadline))
                .lineLimit(1)
            if menu { Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)) }
        }
        .foregroundStyle(on ? ShortStyle.accent : Color.white.opacity(0.88))
        .padding(.horizontal, 15)
        .frame(height: 36)
        .background { Capsule().fill(on ? Color.white : Color.clear) }
        .overlay { Capsule().strokeBorder(Color.white.opacity(on ? 0 : 0.22), lineWidth: 1) }
        .contentShape(Capsule())
    }

    /// 选平台那一块后面：这一页第一部的海报，糊掉、压暗、往下渐黑（像「Must Eat」的头图）。往上多铺一截，下拉回弹时不露底
    private var heroBackdrop: some View {
        ZStack {
            if let url = items.first?.coverURL {
                RemoteImage(url: url, maxPixel: 240)
                    .blur(radius: 30, opaque: true)
                    .opacity(0.6)
                    .transition(.opacity)
            }
            LinearGradient(stops: [
                .init(color: .black.opacity(0.15), location: 0),
                .init(color: .black.opacity(0.55), location: 0.6),
                .init(color: .black, location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
        .padding(.top, -400)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.4), value: items.first?.id)
    }

    /// 底下浮的「继续看」：白底胶囊，左边那部的封面，「继续看 · 第几集」
    private func resumeButton(_ ref: ShortRef) -> some View {
        NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: ref.platform, drama: ref.asDrama))) {
            HStack(spacing: 10) {
                Color.clear
                    .frame(width: 34, height: 34)
                    .overlay { RemoteImage(url: ref.cover.flatMap { URL(string: $0) }, maxPixel: 120) }
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text("继续看 · 第 \(ref.episode) 集")
                        .font(ShortStyle.text(15, .bold, relativeTo: .subheadline))
                    Text(ref.title)
                        .font(ShortStyle.text(11, .medium, relativeTo: .caption2))
                        .opacity(0.7)
                        .lineLimit(1)
                }
                .frame(maxWidth: 190, alignment: .leading)
                Image(systemName: "play.fill").font(.system(size: 13, weight: .bold))
            }
            .foregroundStyle(ShortStyle.accent)
            .padding(.leading, 7)
            .padding(.trailing, 18)
            .padding(.vertical, 7)
            .background(Color.white, in: Capsule())
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("继续看\(ref.title)第 \(ref.episode) 集")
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
        tagFilter = nil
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
    private let screenSubs = ShortScreenSubs.shared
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
    /// 翻译字幕（用户要求 2026-12-16「加入翻译字幕」）：字幕不是选的语言时，交给系统的翻译在本机整集翻好，放的时候换成译文。
    /// 有外挂字幕的那几家（NetShort、FlexTV、CubeTV、DramaWave）才有；字幕烧在画面里的翻不了
    @State private var translation: TranslationSession.Configuration?
    /// 字幕烧在画面里的（没有字幕文件）：认画面里的字再翻（见 ShortScreenSubs）；源语言交给系统自己认
    @State private var screenTranslation: TranslationSession.Configuration?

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

    /// 这一集字幕文件的语言：文件标的 → 按字认的 → 都认不出就当英语（不交给系统自己认：认不出来它会一直弹「无法自动检测语言」）
    private var subtitleSource: Locale.Language {
        ShortTranslate.source(playback.subsLang) ?? playback.cueLanguage ?? ShortTranslate.english
    }

    /// 这一集的字幕不是选的语言
    private var subtitlesForeign: Bool {
        guard playback.hasSubtitles, let want = ShortTranslate.target(store.lang) else { return false }
        return !ShortTranslate.same(subtitleSource, want)
    }

    /// 这一集没有字幕文件（字幕烧在画面里，或者干脆没有）
    private var screenOnly: Bool { isCurrent && playback.info != nil && !playback.hasSubtitles }

    /// 认画面里的字幕开不开：开着翻译、这一集没有字幕文件、在放的就是这部
    private func refreshScreenSubs() {
        guard store.translateSubs, screenOnly, ShortTranslate.target(store.lang) != nil else {
            screenTranslation = nil
            screenSubs.stop()
            return
        }
        screenSubs.start(playback: playback, lang: store.lang,
                         drama: "\(playback.platform ?? "")|\(playback.drama?.id ?? "")", episode: playback.episode)
        syncScreenSession()
    }

    /// 画面里认出第一句要翻的字以后才开翻译会话：原文按认出来的语言（默认英语），翻成选的语言；翻不了就不开（不再问）
    private func syncScreenSession() {
        guard store.translateSubs, !store.translationBlocked, screenOnly, screenSubs.wantsSession,
              let want = ShortTranslate.target(store.lang) else {
            screenTranslation = nil
            return
        }
        let have = screenSubs.source
        if screenTranslation?.source != have || screenTranslation?.target != want {
            screenTranslation = TranslationSession.Configuration(source: have, target: want)
        }
    }

    /// 要翻就给翻译的设置（从什么翻成什么），不翻就是 nil；同一对语言换了一集字幕，让它重翻一遍
    private func refreshTranslation() {
        guard store.translateSubs, !store.translationBlocked, store.subtitlesOn, subtitlesForeign,
              let want = ShortTranslate.target(store.lang) else {
            translation = nil
            return
        }
        let have = subtitleSource
        if var c = translation, c.source == have, c.target == want {
            c.invalidate()
            translation = c
        } else {
            translation = TranslationSession.Configuration(source: have, target: want)
        }
    }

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
            screenSubs.stop()
            playback.stop()
        }
        .onChange(of: playback.state) { _, s in
            refreshScreenSubs()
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
        // 先让系统把语言包备好（没下载过才问一次）；关掉了、不支持就记下来，这次打开 App 不再问（「翻译」钮点一下再试）
        .translationTask(translation) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                await store.blockTranslation()
                return
            }
            await playback.translate(using: session)
        }
        // 画面里的字幕：认出来一句翻一句（一句一个请求，会话一直开着）；某一句翻不了就跳过那一句
        .translationTask(screenTranslation) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                await store.blockTranslation()
                return
            }
            for await text in await screenSubs.makeRequests() {
                let r = try? await session.translate(text)
                await screenSubs.deliver(text, r?.targetText)
            }
        }
        .onAppear {
            refreshTranslation()
            refreshScreenSubs()
        }
        .onChange(of: playback.subtitleVersion) { _, _ in refreshTranslation() }
        .onChange(of: playback.hasSubtitles) { _, _ in refreshScreenSubs() }
        .onChange(of: playback.episode) { _, _ in refreshScreenSubs() }
        .onChange(of: store.translateSubs) { _, _ in
            refreshTranslation()
            refreshScreenSubs()
        }
        .onChange(of: store.subtitlesOn) { _, _ in refreshTranslation() }
        .onChange(of: store.lang) { _, _ in
            refreshTranslation()
            refreshScreenSubs()
        }
        .onChange(of: store.translationBlocked) { _, _ in
            refreshTranslation()
            syncScreenSession()
        }
        .onChange(of: screenSubs.wantsSession) { _, _ in syncScreenSession() }
        .onChange(of: screenSubs.source) { _, _ in syncScreenSession() }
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
                if isCurrent, store.translateSubs, let t = screenSubs.translated, let b = screenSubs.box {
                    screenSubtitle(t, box: b, size: size, wide: wide)
                }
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

    /// 画面在这一块里实际画在哪（竖的画面在手机上铺满、两边或上下裁掉；别的留黑边）
    private func videoRect(_ size: CGSize, wide: Bool) -> CGRect {
        let a = max(0.1, playback.videoAspect)
        let fill = !wide && a < 1
        let screen = size.width / max(1, size.height)
        var w = size.width
        var h = size.height
        if fill == (screen > a) { h = size.width / a } else { w = size.height * a }
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// 画面里那句字幕的译文：贴着原来那句的上沿、居中，原文还看得到
    private func screenSubtitle(_ text: String, box: CGRect, size: CGSize, wide: Bool) -> some View {
        let r = videoRect(size, wide: wide)
        let top = r.minY + box.minY * r.height
        return Text(text)
            .font(ShortStyle.text(wide ? 20 : 17, .semibold, relativeTo: .body))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .frame(maxWidth: max(120, size.width - 72))
            .frame(width: size.width, height: max(44, top - 6), alignment: .bottom)
            .frame(width: size.width, height: size.height, alignment: .top)
            .allowsHitTesting(false)
            .accessibilityLabel("字幕译文：\(text)")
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
                // 翻好了就是译文，还没翻好（或者翻不了）先显示原文
                Text((translation != nil ? playback.translated[cue] : nil) ?? cue)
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
            // 字幕不是选的语言：翻成选的语言（白的是开着，灰的是看原文）；没有字幕文件的认画面里的字幕再翻
            // 灰的：关着，或者这次翻不了（点一下再试）
            if (playback.hasSubtitles && store.subtitlesOn && subtitlesForeign) || screenOnly {
                let on = store.translateSubs && !store.translationBlocked
                railButton("translate", playback.translating && on ? "翻译中" : "翻译", tint: on ? .white : DSInk.tertiary) {
                    store.setTranslateSubs(store.translationBlocked ? true : !store.translateSubs)
                }
                .accessibilityLabel(on ? "翻译字幕：开" : store.translateSubs ? "翻译字幕：这次翻不了，点一下再试" : "翻译字幕：关，现在是原文")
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
