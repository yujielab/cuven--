import AVKit
import BorderBeamKit
import SwiftUI
import Translation

// 短剧的页面（用户要求 2026-12-15；数据和播放见 Core/Shorts.swift）：
//   短剧首页（主页「短剧」一排的「›」）：选平台、片单（瀑布流，最上面一格「继续看」，翻到底接着取）、在这家里搜；
//   收藏（收藏的、看过的）：iPhone Duo 折起时在侧边那一列的返回钮下面，别的机型在导航栏右上角
//   看剧：竖的画面铺满整屏，一屏一集，上下滑换集、放完自动下一集；收藏、倍速、字幕、翻译在右边那一列（iPhone Duo 折起时对着状态栏）；
//   「翻译」一直在（2026-12-19）：有字幕文件的翻文件；字幕烧在画面里的点了才认画面再翻（默认不认）；左边缘右滑返回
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
                    Text(L("\(n) 集"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule())
                        // 离角 8（以前 6，贴着圆角）
                        .padding(8)
                }
            }
            // 圆角和上面「直播」那排的台标块一样（DSRadius.card：112 宽是 12；以前写死 10，两排的角不一样圆）
            .clipShape(RoundedRectangle(cornerRadius: width.map(DSRadius.card) ?? 10, style: .continuous))
            .frame(width: width)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([drama.title, caption].compactMap { $0 }.joined(separator: L("，")))
            .accessibilityAddTraits(.isButton)
    }
}

func shortProgressText(_ ref: ShortRef) -> String {
    if let t = ref.total, t > 0 { return L("看到第 \(ref.episode) 集 · 共 \(t) 集") }
    return L("看到第 \(ref.episode) 集")
}

// MARK: - 主页那一排

/// 主页「短剧」：按热度的前 10 部（用户要求 2026-12-18「短剧按照热度这主页显示10个」；以前放的是接着看的，只看过一部就只有一张）。
/// 用的是后端的热门片单（GET /v1/shorts/home?cat=hot，和短剧首页「热门」同一份：本机 10 分钟、后端 30 分钟内不重取，不多花额度）。
/// 它一家一组、组里按这家自己的热度排，各家之间没有能比的热度数，所以按名次轮着取：每家的第 1 名，再每家的第 2 名……
/// （家的先后后端排好了：有中文的在前），同名的只放一次，取满 10 部。看过的点进去接着上次那一集放（ShortWatchView 按进度）。
/// 热门还没取到（刚打开、没网）先放接着看的；都没有就是「浏览短剧」那张卡
struct HomeShortsRow: View {
    let metrics: DSMetrics
    private let store = ShortsStore.shared
    /// 热门的前 10 部（取到以前是空的）
    @State private var hot: [HomeShortPick] = []

    var body: some View {
        if store.access == .allowed {
            DSSection(title: L("短剧"), metrics: metrics, route: .shorts) {
                DSShelf(metrics: metrics) {
                    if !hot.isEmpty {
                        ForEach(hot) { pick in
                            NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: pick.platform, drama: pick.drama))) {
                                ShortCard(drama: pick.drama, width: metrics.wide ? 132 : 112,
                                          caption: store.progress(pick.platform, pick.drama.id).map(shortProgressText))
                            }
                            .buttonStyle(PressableStyle())
                            .accessibilityIdentifier("shorts-tile")
                        }
                    } else if !store.history.isEmpty {
                        ForEach(Array(store.history.prefix(10))) { ref in
                            NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: ref.platform, drama: ref.asDrama))) {
                                ShortCard(drama: ref.asDrama, width: metrics.wide ? 132 : 112, caption: shortProgressText(ref))
                            }
                            .buttonStyle(PressableStyle())
                            .accessibilityIdentifier("shorts-tile")
                        }
                    } else {
                        NavigationLink(value: Route.shorts) {
                            ShortsGuideCard(count: store.platforms.count, metrics: metrics)
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
            }
            // 平台表到了（主页一打开就取）再取热门：轮着取要知道有哪几家
            .task(id: store.platforms.count) { await loadHot() }
        }
    }

    private func loadHot() async {
        guard !store.platforms.isEmpty else { return }
        if hot.isEmpty, let h = store.cachedHome(.hot) { hot = Self.top(h, store.platforms) }
        guard case .success(let h) = await store.home(.hot) else { return }
        let picks = Self.top(h, store.platforms)
        if !picks.isEmpty, picks != hot { hot = picks }
    }

    /// 每家按名次轮着取（第 1 名一轮、第 2 名一轮……），同名的只放一次，最多 limit 部
    static func top(_ h: ShortHome, _ platforms: [ShortPlatform], limit: Int = 10) -> [HomeShortPick] {
        let groups = ShortsHomeView.blocks(h, platforms)
        var out: [HomeShortPick] = []
        var titles = Set<String>()
        var rank = 0
        while out.count < limit {
            var more = false
            for g in groups where rank < g.dramas.count {
                more = true
                let d = g.dramas[rank]
                guard titles.insert(d.title.trimmingCharacters(in: .whitespacesAndNewlines)).inserted else { continue }
                out.append(HomeShortPick(platform: g.platform.id, drama: d))
                if out.count == limit { break }
            }
            guard more else { break }
            rank += 1
        }
        return out
    }
}

/// 主页「短剧」那一排里的一部：哪一家、哪一部
struct HomeShortPick: Identifiable, Hashable {
    let platform: String
    let drama: ShortDrama
    var id: String { platform + ":" + drama.id }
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
                Text(L("浏览短剧"))
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(count > 0 ? L("\(count) 个平台，竖屏追剧") : L("竖屏追剧"))
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: w, height: 96)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous))
        .hoverEffect(.lift)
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
            if let t = p.total, t > 0 { return L("看到 \(p.episode)/\(t) 集") }
            return L("看到第 \(p.episode) 集", "short")
        }
        if let n = drama.eps, n > 0 { return L("\(n) 集") }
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
        if let t = ref.total, t > 0 { return L("第 \(ref.episode) / \(t) 集") }
        return L("第 \(ref.episode) 集")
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
                    Text(L("继续观看"))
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
                Text(L("继续播放")).font(ShortStyle.text(14, .semibold, relativeTo: .subheadline))
            }
            .foregroundStyle(ShortStyle.accent)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(Color.white, in: Capsule())
        }
        .padding(13)
        .background(ShortStyle.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("继续播放 \(ref.title)，\(line)"))
        .accessibilityAddTraits(.isButton)
    }
}

/// 短剧页的搜索框套上 Libraries.dev 的 Border beam（用户要求 2026-12-20：「仅加在搜索框 点击触发播放一次 不循环」）。
/// 配置照用户在 Libraries.dev Studio 手调的，数值一个不改（line · ocean · 圆角 16），只换里面的内容；
/// 点进搜索框（trigger 变成 true）走一遍光就停，不循环：
///   · 这一款的光按一个全局时钟走（一圈 3.1 秒，Libraries.dev 的默认；亮的那一段在一圈的 12.5% 到 87.5%），没有「从头放一遍」的开关。
///     点的那一刻把一圈的长度对齐，让这一刻正好是一遍的开头——还是 3.1 秒（差别不到一亿分之一秒），快慢和样子都不变；
///   · 这一遍走完（2.3 秒）就关掉：active = false，淡出 0.5 秒后整层拿掉，平时不跑、不占 GPU；
///   · 正在走的时候再点不叠、不从头来；这一款不看系统的「减弱动态效果」，打开时 App 里就不放
struct BeamOnce<Content: View>: View {
    var trigger: Bool
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false
    @State private var cycle = BeamOnceClock.cycle
    @State private var run = 0

    var body: some View {
        BorderBeam(
            size: .line,
            colorVariant: .ocean,
            duration: cycle,
            active: on,
            borderRadius: 16
        ) {
            content()
        }
        .onChange(of: trigger) { _, now in if now { play() } }
    }

    private func play() {
        guard !reduceMotion, !on else { return }
        cycle = BeamOnceClock.alignedCycle(startingAt: Date())
        run += 1
        let mine = run
        on = true
        DispatchQueue.main.asyncAfter(deadline: .now() + BeamOnceClock.visible) {
            if run == mine { on = false }
        }
    }
}

/// BeamOnce 的时钟：Libraries.dev 的 line 一圈 3.1 秒（beam-spec.json 的 defaults.duration.line），
/// 光从一圈的 12.5% 开始亮（edgeFade），到 87.5% 全暗
enum BeamOnceClock {
    static let cycle = 3.1
    static let lightStart = 0.125
    static let lightEnd = 0.875
    /// 一遍亮多久
    static var visible: Double { (lightEnd - lightStart) * cycle }
    /// 一圈的长度（≈ 3.1 秒）：让 date 这一刻正好落在一遍的开头（BorderBeam 的相位 = 绝对时间 / 一圈 的小数部分）
    static func alignedCycle(startingAt date: Date) -> Double {
        let t = date.timeIntervalSinceReferenceDate
        let k = (t / cycle - lightStart).rounded()
        return t / (k + lightStart)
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
                    .hoverEffect(.lift)
            }
            .buttonStyle(PressableStyle())
        case .drama(let d, let p, let badge, let progress):
            let link = NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: p, drama: d))) {
                ShortFlowCard(drama: d, badge: badge, progress: progress)
                    .hoverEffect(.lift)
            }
            .buttonStyle(PressableStyle())
            if let onRemove, let removeLabel {
                link.contextMenu {
                    Button(removeLabel, systemImage: "trash", role: .destructive) { onRemove(slot) }
                }
                .accessibilityAction(named: removeLabel) { onRemove(slot) }
            } else {
                // 长按 / 右键：收藏或取消收藏（和卡片右上角、看剧时右侧的「收藏」是同一个）
                let fav = ShortsStore.shared.isFavorite(p, d.id)
                link.contextMenu {
                    Button(fav ? L("取消收藏") : L("收藏"), systemImage: fav ? "rectangle.stack.badge.minus" : "rectangle.stack.badge.plus") {
                        Haptics.selection()
                        withAnimation(.snappy) { ShortsStore.shared.toggleFavorite(p, d) }
                    }
                }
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

// MARK: - 平台的圆章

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

// MARK: - 首页的页签和一块一块（用户要求 2026-12-16：「学习布局以改进短剧主页」，附 TikTok「Must Eat」两张截图）
//   照它的版式：页签做成文件夹页签，选中的那一页和下面连成一片；一排筛选（排序、类型、没看过、收藏的，都在本机筛
//   已经取到的，不花接口额度）；一家平台一块（像它的一家店）：名字、几部、一行类型；一排横滑的剧（像它的一排菜的照片）；
//   一张剧情卡（像它的评价卡，右上角大引号）。之后（同一天）用户要求：只留「热门」「发现」两个页签、各家聚在一页，
//   横滑的那一排是这家不同的剧（不是一部剧的几集）；上面的大标题、底下浮的「继续看」去掉了

/// 文件夹页签（「热门」「发现」）：没选的在一条浅色的槽里，选中的那一页是黑的、下沿两边往外翻，和下面的内容连成一片；换页签时那一页滑过去
struct ShortFolderTabs: View {
    let current: ShortHomeCat
    let select: (ShortHomeCat) -> Void
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ShortHomeCat.allCases) { c in
                let on = c == current
                Button { select(c) } label: {
                    Text(c.title)
                        .font(ShortStyle.text(15, on ? .semibold : .medium, relativeTo: .subheadline))
                        .foregroundStyle(on ? Color.white : Color.white.opacity(0.45))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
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
            UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.07))
        }
        .clipped()
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: current)
    }
}

/// 选中的那一页：上面两个圆角，下沿两边往外翻成弧（和下面的内容接上）
struct ShortFolderTabShape: Shape {
    var radius: CGFloat = 16
    var flare: CGFloat = 12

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
        case .feed: return L("默认顺序")
        case .fewest: return L("集数从少到多")
        case .most: return L("集数从多到少")
        }
    }
}

/// 首页的一块：一家平台（学「Must Eat」的一家店；用户要求「每一个这样的区域都是不同的短剧提供商」「这个位置是不同的短剧 不是 剧集」）。
/// 圆章和名字；收藏了这家几部（用户要求「统一片数改成在收藏中的数量」；语言、类型那一行用户要求去掉）；
/// 一排横滑的剧（海报、名字、几集，点了就看，右上角收藏）。最下面那张剧情卡用户要求去掉了
struct ShortProviderEntry: View {
    let platform: ShortPlatform
    let dramas: [ShortDrama]
    /// 页面的宽（卡按它定大小）、左右页边、右边让出的那一列（iPhone Duo 侧边）
    let width: CGFloat
    let margin: CGFloat
    let trailing: CGFloat
    private let store = ShortsStore.shared

    private static let orange = Color(red: 1, green: 0.62, blue: 0.28)

    private var cardW: CGFloat { min(148, max(108, width * 0.32)).rounded() }
    /// 9 : 16（用户要求「调高卡片高度」）
    private var cardH: CGFloat { (cardW * 16 / 9).rounded() }

    var body: some View {
        let pid = platform.id
        let saved = store.favorites.filter { $0.platform == pid }.count
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                // 名字点进这一家的整页：全部片单、分类、横幅（用户要求 2026-12-16「确保所有平台的api接口都用上」）
                NavigationLink(value: Route.shortPlatform(pid)) {
                    HStack(spacing: 8) {
                        ShortPlatformBadge(platform: platform, size: 24)
                        Text(platform.name)
                            .font(ShortStyle.title(18, relativeTo: .headline))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DSInk.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(L("查看这个平台的全部短剧和分类"))
                .padding(.bottom, 2)
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.stack.fill").font(.system(size: 9, weight: .semibold))
                    Text(L("\(saved) 部", "fav"))
                }
                .font(ShortStyle.text(12, .medium, relativeTo: .caption1))
                .foregroundStyle(DSInk.secondary)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(L("已收藏 \(saved) 部"))
            }
            .padding(.horizontal, margin)
            .padding(.trailing, trailing)
            // 横滑的剧伸进 iPhone Duo 侧边那一列，离屏幕右边留 14 点（用户要求「允许绿色区域越过边界」）；名字照旧让开
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(dramas) { d in card(d) }
                }
                .padding(.leading, margin)
                .padding(.trailing, trailing > 0 ? 14 : margin)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    /// 一部剧：9 : 16 的海报，下段渐进式模糊，上面压名字和几集（看过的是橙色的「看到第几集」，不描边：用户要求「不要白色描边」）；
    /// 右上角收藏（叠着的卡，白色）
    private func card(_ d: ShortDrama) -> some View {
        let pid = platform.id
        let p = store.progress(pid, d.id)
        let fav = store.isFavorite(pid, d.id)
        return NavigationLink(value: Route.shortWatch(ShortWatchTarget(platform: pid, drama: d))) {
            Color.clear
                .frame(width: cardW, height: cardH)
                // 画面裁成 9 : 16、下段渐进式模糊（用户要求「使用渐近式模糊」；和片段合集的竖卡同一个处理 ImageEffect.clipCard，
                // 后台算一次、缓存），名字压在糊的那一段上；只再压一层薄薄的暗，托住白字
                .overlay { RemoteImage(url: d.coverURL, maxPixel: cardW * 3, effect: .clipCard) }
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.4)], startPoint: .top, endPoint: .bottom)
                        .frame(height: cardH * 0.36)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(d.title)
                            .font(ShortStyle.text(13, .semibold, relativeTo: .footnote))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                        if let p {
                            Text(L("看到第 \(p.episode) 集", "short"))
                                .font(ShortStyle.text(11, .medium, relativeTo: .caption2))
                                .foregroundStyle(Self.orange)
                        } else if let n = d.eps, n > 0 {
                            Text(L("\(n) 集"))
                                .font(ShortStyle.text(11, .medium, relativeTo: .caption2))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    .padding(9)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(p.map { L("\(d.title)，看到第 \($0.episode) 集") } ?? d.title)
        .overlay(alignment: .topTrailing) {
            Button { withAnimation(.snappy) { store.toggleFavorite(pid, d) } } label: {
                Image(systemName: fav ? "rectangle.stack.fill" : "rectangle.stack")
                    .contentTransition(.symbolEffect(.replace))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Color.black.opacity(0.3), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: fav)
            .accessibilityLabel(fav ? L("取消收藏") : L("收藏"))
        }
    }
}

// MARK: - 骨架屏（用户要求 2026-12-16「使用骨架屏设计而不是这个」：取的时候不再是转圈的百分比）

/// 骨架屏上从左往右扫过去的一道亮光（「减弱动态效果」打开时不动）
struct ShortShimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var moving = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { g in
                        let band = max(g.size.width * 0.5, 120)
                        LinearGradient(colors: [.clear, .white.opacity(0.10), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: band)
                            .offset(x: moving ? g.size.width : -band)
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { moving = true }
            }
    }
}

extension View {
    func shortShimmer() -> some View { modifier(ShortShimmer()) }
}

/// 首页的骨架屏：和真的一块（ShortProviderEntry）一样的样子——圆章和名字、两行字、一排卡（伸进侧边那一列）、剧情卡
struct ShortHomeSkeleton: View {
    let width: CGFloat
    let margin: CGFloat
    let trailing: CGFloat

    private var cardW: CGFloat { min(148, max(108, width * 0.32)).rounded() }
    /// 9 : 16（用户要求「调高卡片高度」）
    private var cardH: CGFloat { (cardW * 16 / 9).rounded() }

    var body: some View {
        VStack(alignment: .leading, spacing: 44) {
            ForEach(0..<2, id: \.self) { _ in block }
        }
        .foregroundStyle(Color.white.opacity(0.08))
        .shortShimmer()
        .accessibilityElement()
        .accessibilityLabel(L("正在载入…"))
    }

    private var block: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle().frame(width: 24, height: 24)
                    Capsule().frame(width: 104, height: 15)
                }
                Capsule().frame(width: 60, height: 9)
            }
            .padding(.horizontal, margin)
            HStack(spacing: 8) {
                ForEach(0..<4, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 12, style: .continuous).frame(width: cardW, height: cardH)
                }
            }
            .padding(.leading, margin)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
        }
    }
}

/// 搜索结果的骨架屏：两列 9 : 16 的卡 + 两行字（和瀑布流一样宽）
struct ShortGridSkeleton: View {
    let width: CGFloat

    var body: some View {
        let w = max(0, (width - 14) / 2)
        HStack(alignment: .top, spacing: 14) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).frame(width: w, height: w * 16 / 9)
                    Capsule().frame(width: w * 0.8, height: 12)
                    Capsule().frame(width: w * 0.5, height: 10)
                }
            }
        }
        .foregroundStyle(Color.white.opacity(0.08))
        .shortShimmer()
        .accessibilityElement()
        .accessibilityLabel(L("正在搜索"))
    }
}

// MARK: - 吸顶页签栏（用户要求 2026-12-15 起照 Adobe Creative Cloud「creativity-and-design」那页改过一轮，
//   2026-12-16 真机反馈最后只留下这一条「保留这个设计」）：平时是文件夹页签；滑过去吸在顶上时变成悬浮的圆角毛玻璃卡
//   （左右缩进 10、圆角 22、半透明）。到点切换、用弹簧过渡。
//   两种样子叠在同一个 44 高的框里，只换透明度和缩放，不改排版（用户 2026-12-20 录屏「fix导航栏变成毛玻璃时的页面跳变」）：
//   以前用 if / else 换视图、高度 44 ↔ 50，而且整个切换包在动画事务里——吸上那一下，底下的懒加载列表按估算的行高
//   重新定位，页面一下跳几百点。现在毛玻璃卡往下多出来的 6 点不占位置，吸上 / 放开时页面一点不动

struct ShortStickyBar: View {
    let current: ShortHomeCat
    let select: (ShortHomeCat) -> Void
    let pinned: Bool
    let extra: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            ShortFolderTabs(current: current, select: select)
                .padding(.trailing, extra)
                .opacity(pinned ? 0 : 1)
                .allowsHitTesting(!pinned)
                .accessibilityHidden(pinned)
            glass
                .opacity(pinned ? 1 : 0)
                .scaleEffect(pinned || reduceMotion ? 1 : 0.96, anchor: .top)
                .allowsHitTesting(pinned)
                .accessibilityHidden(!pinned)
        }
        // 排版上一直是文件夹页签的高度（44）：毛玻璃卡（上面留 6、本身 44）往下多出来的不占位置
        .frame(height: 44, alignment: .top)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.86), value: pinned)
    }

    /// 吸在顶上：悬浮的圆角毛玻璃卡（用户要求「保留这个设计」）
    private var glass: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return HStack(spacing: 22) {
            ForEach(ShortHomeCat.allCases) { c in
                let on = c == current
                Button { select(c) } label: {
                    Text(c.title)
                        .font(ShortStyle.text(14, on ? .semibold : .medium, relativeTo: .subheadline))
                        .foregroundStyle(on ? Color.white : DSInk.tertiary)
                        .padding(.vertical, 4)
                        .overlay(alignment: .bottom) {
                            if on { Capsule().fill(Color.white).frame(height: 2).offset(y: 4) }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(shape.fill(.ultraThinMaterial))
        .overlay(shape.strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
        .clipShape(shape)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.trailing, extra)
    }
}

// MARK: - 短剧首页（用户要求 2026-12-16：「每一个这样的区域都是不同的短剧提供商」「仅保留热门和发现，重新调整短剧分类逻辑，聚合资源」）
//   不再选平台：所有开着的平台聚在一页，只分「热门」「发现」两个页签（各家的片单在后端归类，GET /v1/shorts/home）。
//   一家平台一块，横滑的那一排是这家的剧（「这个位置是不同的短剧 不是 剧集」）；一排筛选照旧，筛每一块里的剧。
//   iPhone Duo 折起：横滑的那几排伸进侧边那一列（「允许绿色区域越过边界」）；顶上「短剧」那一行去掉（「移除多余绿色区域」）：
//   系统导航栏藏起来，返回、收藏自己画在侧边那一列（收藏在返回钮下面，「绿色位置的收藏改到返回按钮下方」）；
//   别的机型照旧用系统导航栏（不显示标题），收藏在右上角。搜索框放在页面里。取的时候是骨架屏。
//   去掉了：选平台那一块、语言（只用简体中文）、底下浮的「继续看」

/// 首页的一块：一家平台和它在这一类里的剧
struct ShortHomeGroup: Identifiable {
    let platform: ShortPlatform
    /// 后端实际给的语言
    let lang: String?
    let dramas: [ShortDrama]
    var id: String { platform.id }
}

struct ShortsHomeView: View {
    private let store = ShortsStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cat: ShortHomeCat = .hot
    @State private var home: ShortHome?
    @State private var groups: [ShortHomeGroup] = []
    /// 现在摆着的是哪一类（换了一类先摆骨架屏；同一类下拉刷新时旧的压暗留着）
    @State private var shownCat: ShortHomeCat?
    @State private var loading = false
    @State private var refreshing = false
    @State private var gen = 0
    @State private var homeError: String?
    @State private var query = ""
    @State private var submitted = ""
    @FocusState private var searching: Bool
    /// 聚合搜索的结果（还没回来是 nil）、只看哪一家（nil 是全部）、「继续搜」「重试」正在跑
    @State private var found: ShortSearchAll?
    /// found 是搜哪个词搜出来的（没搜成是空的）
    @State private var searched = ""
    @State private var searchFilter: String?
    @State private var searchingMore = false
    @State private var searchError: String?
    /// 热搜词（点进搜索框、还没输字时摆在下面）
    @State private var hotWords: [ShortHotWord] = []
    /// 页签栏吸在顶上了（悬浮的毛玻璃卡，用户要求「保留这个设计」）、它在内容里原本在哪
    @State private var barPinned = false
    /// 页签栏原本位置那个零高的锚（吸着时换一类，滚回这里）
    private static let barAnchorID = "shorts-bar-anchor"
    @State private var barAnchor: CGFloat = .greatestFiniteMagnitude
    /// 一排筛选（学「Must Eat」）：都在本机筛已经取到的，不花接口额度
    @State private var sortMode: ShortFeedSort = .feed
    @State private var tagFilter: String?
    @State private var unwatchedOnly = false
    @State private var favoritesOnly = false
    /// iPhone Duo 折起时侧边那一列在哪边（没有是 nil）：有就藏系统导航栏，返回、收藏自己画在那一列
    @State private var column: HorizontalEdge?

    init() {
        // 第一帧就按窗口判断：免得系统导航栏先露一下再藏起来
        _column = State(initialValue: Self.windowColumn)
    }

    var body: some View {
        GeometryReader { geo in
            let ins = geo.safeAreaInsets
            let m = DSMetrics(width: geo.size.width, leadingInset: ins.leading, trailingInset: ins.trailing, height: geo.size.height)
            let extra = Self.freedColumn(ins)
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16, pinnedViews: [.sectionHeaders]) {
                    content(m, width: max(0, geo.size.width - m.margin * 2), extra: extra)
                }
                .padding(.top, column != nil ? 14 : 8)
                .padding(.bottom, 40)
                .coordinateSpace(.named("shortsHome"))
            }
            .scrollDismissesKeyboard(.immediately)
            .ignoresSafeArea(.container, edges: extra > 0 ? .trailing : [])
            // 滑过页签栏原本的位置：它吸上去、变成悬浮卡（只在这一下切换，不是每一帧）。
            // 不包动画事务：过渡在吸顶条自己身上（只动透明度和缩放），页面的排版不跟着重算
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.contentInsets.top > barAnchor + 15
            } action: { _, now in
                barPinned = now
            }
            // 吸在顶上时换了一类：回到这一类的开头（页签栏原本的位置），不停在上一类滑到的半路上——
            // 新的一类先摆骨架屏、变短，以前滚动位置被硬拉回去，页面跳一下
            .onChange(of: cat) { _, _ in
                if barPinned { proxy.scrollTo(Self.barAnchorID, anchor: .top) }
            }
            .overlay { columnButtons(ins) }
            .onChange(of: Self.sideColumn(ins), initial: true) { _, v in column = v }
            }
        }
        .background(Color.black)
        // 场景感知（用户要求）：进短剧，自己画的导航胶囊滑出去、淡掉；离开再回来
        .hidesNavChrome()
        .duoHidesTabBar()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(column != nil ? .hidden : .automatic, for: .navigationBar)
        // 系统导航栏藏起来以后，边缘右滑返回接回来
        .background { if column != nil { SwipeBackEnabler() } }
        .toolbar {
            if column == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: Route.shortsSaved(.favorites)) {
                        Image(systemName: "rectangle.stack.fill").foregroundStyle(.white)
                    }
                    .accessibilityLabel(L("收藏和看过"))
                }
            }
        }
        .onChange(of: query) { _, v in
            if v.trimmingCharacters(in: .whitespaces).isEmpty {
                submitted = ""
                found = nil
                searchFilter = nil
                searchError = nil
            }
        }
        .onChange(of: store.platforms) { _, list in
            if let h = home { groups = Self.blocks(h, list) }
        }
        .task { await store.refreshIfNeeded() }
        // 第一次点进搜索框时取热搜词（GoodShort 的热门剧，30 分钟内不再取）
        .onChange(of: searching) { _, on in
            if on, hotWords.isEmpty {
                Task {
                    let words = await store.hotWords()
                    withAnimation(.smooth) { hotWords = words }
                }
            }
        }
        .task(id: cat) { await load() }
        .task(id: submitted) { await runSearch() }
        .refreshable {
            await store.refresh()
            await load(force: true)
        }
        .background {
            ShortcutKey(L("刷新"), "r", modifiers: .command) {
                Task {
                    await store.refresh()
                    await load(force: true)
                }
            }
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

    /// iPhone Duo 折起：侧边那一列在哪边（没有是 nil）
    static func sideColumn(_ ins: EdgeInsets) -> HorizontalEdge? {
        guard DuoLayout.hasSideColumn(leading: ins.leading, trailing: ins.trailing) else { return nil }
        return ins.trailing > ins.leading ? .trailing : .leading
    }

    /// 还没排版时按窗口的安全区判断
    private static var windowColumn: HorizontalEdge? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let i = scene?.keyWindow?.safeAreaInsets else { return nil }
        return sideColumn(EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right))
    }

    /// 窗口顶上的安全区（不算导航栏）：返回钮的高低按它算
    private static var windowTop: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.keyWindow?.safeAreaInsets.top ?? 0
    }

    /// iPhone Duo 折起：系统导航栏藏起来了，返回、收藏自己画在侧边那一列，中线对着状态栏的中线（DuoRail）。
    /// 返回钮照系统的位置（窗口顶上安全区往下 172～218 点，用户截图量的），收藏在它下面隔 10 点
    @ViewBuilder
    private func columnButtons(_ ins: EdgeInsets) -> some View {
        if let side = Self.sideColumn(ins) {
            let slot = side == .trailing ? (DuoRail.shared.fromTrailing ?? ins.trailing / 2) * 2 : ins.leading
            VStack(spacing: 10) {
                Button { dismiss() } label: { Self.columnGlyph("chevron.backward") }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .accessibilityLabel(L("返回"))
                NavigationLink(value: Route.shortsSaved(.favorites)) { Self.columnGlyph("rectangle.stack.fill") }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .accessibilityLabel(L("收藏和看过"))
            }
            .frame(width: slot)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: side == .trailing ? .topTrailing : .topLeading)
            .padding(.top, Self.windowTop + 172)
            .ignoresSafeArea()
        }
    }

    private static func columnGlyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .contentShape(Circle())
    }

    /// 搜全部平台：放在页面里（顶上「短剧」那一行去掉以后，不再挂在导航栏下面）。
    /// 点进去时框边走一遍 Libraries.dev 的光（BeamOnce：只走一遍，不循环）
    private func searchField(_ m: DSMetrics, extra: CGFloat) -> some View {
        BeamOnce(trigger: searching) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(DSInk.tertiary)
                TextField("", text: $query, prompt: Text(L("搜索所有平台的短剧")).foregroundStyle(DSInk.tertiary))
                    .font(ShortStyle.text(15, relativeTo: .subheadline))
                    .foregroundStyle(.white)
                    .tint(.white)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($searching)
                    .accessibilityLabel(L("搜索短剧"))
                    .onSubmit { submitted = query.trimmingCharacters(in: .whitespacesAndNewlines) }
                if !query.isEmpty {
                    Button {
                        query = ""
                        searching = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(DSInk.tertiary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("清除"))
                }
            }
            .padding(.leading, 13)
            .padding(.trailing, query.isEmpty ? 6 : -1)
            .frame(height: 40)
            .background(Color.white.opacity(0.08), in: Capsule())
            .contentShape(Capsule())
            .onTapGesture { searching = true }
        }
        .padding(.horizontal, m.margin)
        .padding(.trailing, extra)
    }

    @ViewBuilder
    private func content(_ m: DSMetrics, width: CGFloat, extra: CGFloat) -> some View {
        if store.access == .denied {
            ContentUnavailableView(L("短剧不可用"), systemImage: "play.rectangle.on.rectangle",
                                   description: Text(L("此账户无法观看短剧。")))
                .frame(minHeight: 320)
                .padding(.trailing, extra)
        } else if store.platforms.isEmpty, let f = store.failure {
            ContentUnavailableView {
                Label(L("无法载入短剧"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(f)
            } actions: {
                Button(L("重试")) { Task { await store.refresh() } }.buttonStyle(.bordered).disabled(store.loading)
            }
            .frame(minHeight: 320)
            .padding(.trailing, extra)
        } else {
            searchField(m, extra: extra)
            if submitted.isEmpty, searching, query.isEmpty, !hotWords.isEmpty {
                hotRow(m, extra: extra)
            }
            if !submitted.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    searchBlock(m, width: width, extra: extra)
                }
            } else {
                // 页签栏在内容里原本的位置（滑过它就吸上去；吸着时换一类，滚回这里）
                Color.clear
                    .frame(height: 0)
                    .id(Self.barAnchorID)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("shortsHome")).minY } action: { barAnchor = $0 }
                Section {
                    VStack(alignment: .leading, spacing: 20) {
                        filterChips(m, extra: extra)
                        if groups.isEmpty && homeError == nil && (loading || home == nil || store.platforms.isEmpty) {
                            ShortHomeSkeleton(width: m.width, margin: m.margin, trailing: extra)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 44) {
                                ForEach(rows) { g in
                                    ShortProviderEntry(platform: g.platform, dramas: g.dramas,
                                                       width: m.width, margin: m.margin, trailing: extra)
                                }
                            }
                            .opacity(refreshing ? 0.35 : 1)
                            .animation(.easeOut(duration: 0.18), value: refreshing)
                        }
                        footer(m).padding(.trailing, extra)
                    }
                    .padding(.top, 4)
                } header: {
                    ShortStickyBar(current: cat, select: { c in
                        guard c != cat else { return }
                        Haptics.selection()
                        cat = c
                    }, pinned: barPinned, extra: extra)
                }
            }
        }
    }

    private var filtering: Bool { sortMode != .feed || tagFilter != nil || unwatchedOnly || favoritesOnly }

    /// 按那一排筛选筛过、排过的（筛每一块里的剧；筛空了的那家不摆）
    private var rows: [ShortHomeGroup] {
        guard filtering else { return groups }
        return groups.compactMap { g in
            let pid = g.platform.id
            var list = g.dramas
            if let t = tagFilter { list = list.filter { ShortGenre.of($0).contains(t) } }
            if unwatchedOnly { list = list.filter { store.progress(pid, $0.id) == nil } }
            if favoritesOnly { list = list.filter { store.isFavorite(pid, $0.id) } }
            switch sortMode {
            case .feed: break
            case .fewest: list.sort { ($0.eps ?? .max) < ($1.eps ?? .max) }
            case .most: list.sort { ($0.eps ?? 0) > ($1.eps ?? 0) }
            }
            return list.isEmpty ? nil : ShortHomeGroup(platform: g.platform, lang: g.lang, dramas: list)
        }
    }

    /// 「类型」里列哪些：已经取到的里出现最多的 12 类（中文分类，用户要求「改成中文分类」）
    private var topTags: [String] { ShortGenre.top(groups.flatMap(\.dramas), 12) }

    /// 一排筛选（学「Must Eat」的「排序方式 · 区域 · 美食 · 营业中」）：最前面那个圆的点了全部清掉。
    /// iPhone Duo 折起：这一排伸进侧边那一列，离屏幕右边留 14 点（用户要求「允许绿色区域越过边界」）
    private func filterChips(_ m: DSMetrics, extra: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                Button {
                    withAnimation(.snappy) {
                        sortMode = .feed
                        tagFilter = nil
                        unwatchedOnly = false
                        favoritesOnly = false
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(filtering ? ShortStyle.accent : Color.white.opacity(0.85))
                        .frame(width: 40, height: 32)
                        .background { Capsule().fill(filtering ? Color.white : Color.clear) }
                        .overlay { Capsule().strokeBorder(Color.white.opacity(filtering ? 0 : 0.16), lineWidth: 1) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(filtering ? L("清除筛选") : L("筛选"))
                Menu {
                    Picker(L("排序方式"), selection: $sortMode) {
                        ForEach(ShortFeedSort.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    chip(sortMode == .feed ? L("排序方式") : sortMode.title, on: sortMode != .feed, menu: true)
                }
                Menu {
                    Button(L("全部类型")) { tagFilter = nil }
                    // 分类名是拿来筛的数据（一直是中文那一套），只在显示的时候换成英文
                    ForEach(topTags, id: \.self) { t in
                        Button { tagFilter = t } label: {
                            if t == tagFilter { Label(L10n.t(t), systemImage: "checkmark") } else { Text(L10n.t(t)) }
                        }
                    }
                } label: {
                    chip(L10n.t(tagFilter) ?? L("类型", "genre"), on: tagFilter != nil, menu: true)
                }
                Button { Haptics.selection(); withAnimation(.snappy) { unwatchedOnly.toggle() } } label: { chip(L("未看过"), on: unwatchedOnly, menu: false) }
                    .buttonStyle(.plain)
                Button { Haptics.selection(); withAnimation(.snappy) { favoritesOnly.toggle() } } label: { chip(L("已收藏"), on: favoritesOnly, menu: false) }
                    .buttonStyle(.plain)
            }
            .padding(.leading, m.margin)
            .padding(.trailing, extra > 0 ? 14 : m.margin)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// 热搜词：带编号的点了直接看那一部，别的当搜索词搜
    private func hotRow(_ m: DSMetrics, extra: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("热搜"))
                .font(ShortStyle.text(12, .medium, relativeTo: .caption1))
                .foregroundStyle(DSInk.tertiary)
                .padding(.horizontal, m.margin)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(hotWords, id: \.self) { w in
                        if let id = w.id {
                            NavigationLink(value: Route.shortWatch(ShortWatchTarget(
                                platform: w.platform,
                                drama: ShortDrama(id: id, title: w.text, cover: nil, intro: nil, eps: nil, tags: nil)))) {
                                chip(w.text, on: false, menu: false)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                query = w.text
                                submitted = w.text
                                searching = false
                            } label: {
                                chip(w.text, on: false, menu: false)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.leading, m.margin)
                .padding(.trailing, extra > 0 ? 14 : m.margin)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func chip(_ text: String, on: Bool, menu: Bool) -> some View {
        HStack(spacing: 4) {
            Text(text)
                .font(ShortStyle.text(13, .medium, relativeTo: .footnote))
                .lineLimit(1)
            if menu { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
        }
        .foregroundStyle(on ? ShortStyle.accent : Color.white.opacity(0.85))
        .padding(.horizontal, 13)
        .frame(height: 32)
        .background { Capsule().fill(on ? Color.white : Color.clear) }
        .overlay { Capsule().strokeBorder(Color.white.opacity(on ? 0 : 0.16), lineWidth: 1) }
        .contentShape(Capsule())
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder
    private func footer(_ m: DSMetrics) -> some View {
        if groups.isEmpty {
            if let e = homeError {
                VStack(spacing: 10) {
                    Text(e).font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.secondary).multilineTextAlignment(.center)
                    Button(L("重试")) { Task { await load() } }.buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else if !loading, home != nil, !store.platforms.isEmpty {
                Text(L("暂时没有短剧", "note")).font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 40)
            }
        } else if rows.isEmpty {
            Text(L("没有符合条件的短剧")).font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 40)
        }
        if let h = home, !loading || !groups.isEmpty {
            missing(h, m)
        }
    }

    /// 最底下：这次没取到的几家——为了省额度没取的（过后自己补上）、出错 / 没响应的；都没有就是「没有更多了」
    @ViewBuilder
    private func missing(_ h: ShortHome, _ m: DSMetrics) -> some View {
        let names = { (ids: [String]) in ids.map { store.platformName($0) }.joined(separator: L("、")) }
        if !h.skipped.isEmpty || !h.failed.isEmpty || (homeError != nil && !groups.isEmpty) {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    if let e = homeError, !groups.isEmpty {
                        Text("\(e)")
                    }
                    if !h.skipped.isEmpty {
                        Text(L("\(names(h.skipped)) 暂时无法载入，稍后会自动补上。"))
                    }
                    if !h.failed.isEmpty {
                        Text(L("无法载入 \(names(h.failed.map(\.platform)))。请稍后再试。"))
                    }
                }
                .font(ShortStyle.text(12, relativeTo: .caption1))
                .foregroundStyle(DSInk.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                Button(loading ? L("正在载入…") : L("重新载入")) { Task { await load(force: true) } }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .disabled(loading)
            }
            .padding(.horizontal, m.margin)
            .padding(.top, 8)
        } else if !groups.isEmpty {
            Text(L("没有更多了", "shorts")).font(ShortStyle.text(13, relativeTo: .footnote)).foregroundStyle(DSInk.tertiary).frame(maxWidth: .infinity).padding(.vertical, 16)
        }
    }

    /// 聚合搜索的结果：一句「在几个平台找到几部」、按平台筛的一排、合成一列的瀑布流（卡上标平台）、
    /// 没搜的「继续搜」和没响应的「重试」
    @ViewBuilder
    private func searchBlock(_ m: DSMetrics, width: CGFloat, extra: CGFloat) -> some View {
        if let r = found {
            let all = Self.ranked(r)
            let rows = searchFilter.map { f in all.filter { $0.platform == f } } ?? all
            Text(all.isEmpty ? (searchError ?? L("没有找到「\(r.q)」")) : L("在 \(r.results.count) 个平台找到 \(all.count) 部"))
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
            ShortGridSkeleton(width: Self.flowWidth(width, m, extra))
                .padding(.leading, m.margin)
                .padding(.trailing, extra > 0 ? 14 : m.margin)
                .padding(.top, 4)
        }
    }

    /// 按平台筛：全部 + 搜到的每一家（圆章、名字、几部）
    private func searchChips(_ r: ShortSearchAll, total: Int, margin: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                searchChip(nil, L("全部"), total)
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
        let names = { (ids: [String]) in ids.map { id in store.platforms.first { $0.id == id }?.name ?? id }.joined(separator: L("、")) }
        if !r.skipped.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("还有 \(r.skipped.count) 个平台未搜索（\(names(r.skipped))）。"))
                    .font(ShortStyle.text(12, relativeTo: .caption1))
                    .foregroundStyle(DSInk.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(searchingMore ? L("正在搜索…") : L("搜索其余 \(r.skipped.count) 个平台")) {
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
                Text(L("部分平台暂时无法搜索：\(names(r.failed.map(\.platform)))。请稍后再试。"))
                    .font(ShortStyle.text(12, relativeTo: .caption1))
                    .foregroundStyle(DSInk.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(searchingMore ? L("正在搜索…") : L("重试")) {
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

    /// 换页签：这一类 10 分钟内取过就直接换上，没有就先摆骨架屏再取；下拉刷新：旧的压暗留着，新的到了再换
    private func load(force: Bool = false) async {
        gen += 1
        let g = gen
        let c = cat
        if shownCat != c {
            tagFilter = nil
            shownCat = c
            if !force, let h = store.cachedHome(c) {
                home = h
                groups = Self.blocks(h, store.platforms)
                homeError = nil
                refreshing = false
                return
            }
            home = nil
            groups = []
        }
        if groups.isEmpty { homeError = nil }
        refreshing = !groups.isEmpty
        loading = true
        defer { if g == gen { loading = false } }
        let r = await store.home(c, force: force)
        guard g == gen else { return }
        switch r {
        case .success(let h):
            // 从骨架屏换成内容：淡进来；已经摆着的（回到这一页、下拉刷新）直接换，不在动画里重排——
            // 懒加载的列表在动画里换内容，滑到下面时页面会跟着跳
            let apply = {
                home = h
                groups = Self.blocks(h, store.platforms)
                homeError = nil
                refreshing = false
            }
            if groups.isEmpty { withAnimation(.easeInOut(duration: 0.28), apply) } else { apply() }
        case .failure(let e):
            homeError = e.isNetwork ? L("无法连接网络。请检查网络连接。") : L("无法载入短剧。请稍后再试。")
            refreshing = false
        }
    }

    /// 后端给的一家一组 → 一块一块（家的先后后端排好了：有中文的在前）；平台表里没有的那家跳过，同一家里重复的剧去掉
    static func blocks(_ h: ShortHome, _ platforms: [ShortPlatform]) -> [ShortHomeGroup] {
        h.groups.compactMap { g in
            guard let p = platforms.first(where: { $0.id == g.platform }) else { return nil }
            var seen = Set<String>()
            let list = g.items.filter { seen.insert($0.id).inserted }
            return list.isEmpty ? nil : ShortHomeGroup(platform: p, lang: g.lang, dramas: list)
        }
    }

    private func runSearch() async {
        let text = submitted
        // 点进一部再返回，.task 会重跑：词没换、结果还摆着，就什么都不动
        // （以前先清空、再把所有平台搜一遍，选的平台、「继续搜」补来的、滑到的位置全没了）
        if !text.isEmpty, text == searched, found != nil { return }
        searched = ""
        found = nil
        searchFilter = nil
        searchError = nil
        guard !text.isEmpty else { return }
        // 常用的几家（最近看过的）：额度不够时先搜它们
        let prefer = store.history.map(\.platform).reduce(into: [String]()) { if !$0.contains($1), $0.count < 4 { $0.append($1) } }
        let r = await store.searchAll(text, prefer: prefer)
        // 搜到一半点进了别的页，这个任务就取消了：别把「没等到」说成搜不了，回来会再搜
        guard text == submitted, !Task.isCancelled else { return }
        switch r {
        case .success(let v):
            searched = text
            withAnimation(.easeOut(duration: 0.2)) { found = v }
        case .failure(let e):
            searchError = e.isNetwork ? L("无法连接网络。请检查网络连接。") : L("无法搜索短剧。请稍后再试。")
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
            searchError = e.isNetwork ? L("无法连接网络。请检查网络连接。") : L("无法搜索短剧。请稍后再试。")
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
                    Picker(L("书架"), selection: $kind) {
                        Text(L("收藏", "list")).tag(ShortSaved.favorites)
                        Text(L("看过")).tag(ShortSaved.history)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, m.margin)
                    .padding(.trailing, extra)
                    if list.isEmpty {
                        ContentUnavailableView(kind == .favorites ? L("没有收藏的短剧") : L("没有看过的短剧"),
                                               systemImage: kind == .favorites ? "rectangle.stack" : "clock",
                                               description: Text(kind == .favorites ? L("看剧时轻点右侧的「收藏」即可收藏。") : L("看过的短剧会显示在这里。")))
                            .frame(minHeight: 320)
                            .padding(.trailing, extra)
                    } else {
                        ShortsWaterfall(
                            slots: list.map { r in
                                ShortFlowSlot.drama(r.asDrama, platform: r.platform, badge: store.platformName(r.platform),
                                                    progress: store.progress(r.platform, r.drama))
                            },
                            width: ShortsHomeView.flowWidth(max(0, geo.size.width - m.margin * 2), m, extra),
                            removeLabel: kind == .favorites ? L("取消收藏") : L("从「看过」中移除"),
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
        .navigationTitle(kind == .favorites ? L("收藏", "list") : L("看过"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func remove(_ slot: ShortFlowSlot) {
        guard case .drama(let d, let p, _, _) = slot else { return }
        withAnimation(.smooth) {
            if kind == .favorites {
                store.toggleFavorite(p, d)
            } else if let r = store.history.first(where: { $0.platform == p && $0.drama == d.id }) {
                store.removeHistory(r)
            }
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
                Button {
                    if !on { Haptics.selection() }
                    pick(ep.n)
                } label: {
                    Text("\(ep.n)")
                        .font(ShortStyle.text(15, on ? .bold : .medium, relativeTo: .subheadline))
                        .monospacedDigit()
                        .foregroundStyle(on ? ShortStyle.accent : (ep.ok ? (ep.n < watchedUpTo ? DSInk.secondary : Color.white) : DSInk.tertiary))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(on ? Color.white : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .hoverEffect(.highlight)
                        .overlay(alignment: .topTrailing) {
                            if !ep.ok {
                                Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(DSInk.tertiary).padding(5)
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(!ep.ok)
                .id(ep.n)
                .accessibilityLabel(on ? L("第 \(ep.n) 集，正在播放") : ep.ok ? L("第 \(ep.n) 集") : L("第 \(ep.n) 集，暂时无法观看"))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// 一屏一集往上翻的那一叠：现在是第几集。
/// 转屏、iPhone Duo 折起 / 展开、iPad 拖分屏时一页跟着变高变矮，滚到的位置却还停在旧高度的整数倍上（停在别的两集中间），
/// 系统还会把滚动位置写成 nil、写成碰巧露出来的那一集。以前照单全收：手指一碰就从头放错的那一集，原来看到哪儿也被盖掉。
/// 现在一页的高和上次对齐时不一样，写进来的就都不算换集；对齐用记住的那一集
struct ShortPager {
    /// 人翻到的、自己跳到的那一集（不会变回 nil）
    private(set) var episode: Int?
    /// 上次对齐时一页多高（正在重新对齐是 nil）
    private var height: CGFloat?
    private var placed = false

    /// 正在重新对齐
    var aligning: Bool { placed && height == nil }

    /// 自己跳到一集（选集、放完翻下一集、刚打开）
    mutating func jump(to n: Int) { episode = n }

    /// 滚动位置换成了 n：真的换到了这一集就返回它，不作数的返回 nil。h：现在一页多高
    mutating func moved(to n: Int?, height h: CGFloat) -> Int? {
        guard let n, n == episode || h == height else { return nil }
        episode = n
        return n
    }

    /// 一页现在是 h 高：要重新对齐吗（刚摆出来的、和上次对齐时一样高的不用）
    mutating func resized(to h: CGFloat) -> Bool {
        if !placed { height = h }
        placed = true
        guard h != height else { return false }
        height = nil
        return true
    }

    /// 对齐好了，或者人已经上手翻了：写进来的滚动位置又算数了
    mutating func aligned(_ h: CGFloat) { height = h }
}

struct ShortWatchView: View {
    let target: ShortWatchTarget
    private let store = ShortsStore.shared
    private let playback = ShortPlayback.shared
    private let screenSubs = ShortScreenSubs.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var meta: ShortEpisodes?
    @State private var loadError: String?
    @State private var current: Int?
    @State private var paging = ShortPager()
    /// 翻页器滚到了哪（点数）。翻的时候每一帧都在变，放在盒子里：不让整页跟着重算
    private final class Scrolled { var y: CGFloat = 0 }
    @State private var scrolled = Scrolled()
    /// 这一页在屏上（被别的页盖着时转屏，滚动位置也会变：不能因此在看不见的地方开播）
    @State private var onScreen = false
    /// 「重试」一次加一：分集表跟着这一页取，离开了就不取了
    @State private var attempt = 0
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
    /// 字幕烧在画面里的（没有字幕文件）：点了「翻译」才认画面里的字再翻（用户 2026-12-19 选「点了才认画面」：默认不认、不取帧）。
    /// 开着就一直开到离开这一页（翻到下一集接着认）；再点一下关掉。源语言交给 ShortScreenSubs 认（默认英语）
    @State private var screenOn = false
    @State private var screenTranslation: TranslationSession.Configuration?
    /// 「翻译」钮点了没什么可翻时的一句说明（两秒后收）
    @State private var hint: String?
    @State private var hintTask: Task<Void, Never>?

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

    /// 这一集没有字幕文件（字幕烧在画面里，或者干脆没有）
    private var screenOnly: Bool { isCurrent && playback.info != nil && !playback.hasSubtitles }

    /// 认画面里的字幕开不开：点了「翻译」（screenOn）、这一集没有字幕文件、在放的就是这部、这次翻得了。关着不认、不取帧
    private func refreshScreenSubs() {
        guard screenOn, screenOnly, !store.translationBlocked, ShortTranslate.target(store.lang) != nil else {
            if screenTranslation != nil { screenTranslation = nil }
            if screenSubs.running { screenSubs.stop() }
            playback.setFrameTap(false)
            return
        }
        playback.setFrameTap(true)
        screenSubs.start(playback: playback, lang: store.lang,
                         drama: "\(playback.platform ?? "")|\(playback.drama?.id ?? "")", episode: playback.episode)
        syncScreenSession()
    }

    /// 画面里认出第一句要翻的字以后才开翻译会话：原文按认出来的语言（默认英语），翻成选的语言；翻不了就不开（点「翻译」再试）
    private func syncScreenSession() {
        guard screenOn, !store.translationBlocked, screenOnly, screenSubs.wantsSession,
              let want = ShortTranslate.target(store.lang) else {
            screenTranslation = nil
            return
        }
        let have = screenSubs.source
        if screenTranslation?.source != have || screenTranslation?.target != want {
            screenTranslation = TranslationSession.Configuration(source: have, target: want)
        }
    }

    /// 画面上方一句说明，两秒后收（旁白读出来）
    private func say(_ text: String) {
        hintTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) { hint = text }
        UIAccessibility.post(notification: .announcement, argument: text)
        hintTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { hint = nil }
        }
    }

    private func nextEpisode(after n: Int?) -> Int? {
        guard let n, let i = episodes.firstIndex(where: { $0.n == n }) else { return nil }
        return episodes[(i + 1)...].first { $0.ok }?.n
    }

    private func previousEpisode(before n: Int?) -> Int? {
        guard let n, let i = episodes.firstIndex(where: { $0.n == n }) else { return nil }
        return episodes[..<i].last { $0.ok }?.n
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
        // iPad 外接键盘：空格 播放 / 暂停，↑ ↓ 上一集 / 下一集，Esc 返回
        .background {
            ZStack {
                ShortcutKey(L("播放或暂停"), .space) {
                    guard isCurrent else { return }
                    playback.togglePause()
                    showChrome()
                }
                ShortcutKey(L("上一集"), .upArrow) { if let p = previousEpisode(before: paging.episode) { go(p) } }
                ShortcutKey(L("下一集"), .downArrow) { if let n = nextEpisode(after: paging.episode) { go(n) } }
                ShortcutKey(L("返回"), .escape) { dismiss() }
            }
        }
        .task(id: attempt) { await load() }
        .onDisappear {
            onScreen = false
            hideTask?.cancel()
            loaderTask?.cancel()
            hintTask?.cancel()
            screenSubs.stop()
            playback.setFrameTap(false)
            playback.stop()
        }
        .onChange(of: playback.state) { _, s in
            refreshScreenSubs()
            // 放起来了：几秒后收起；停了、出错、放完：一直亮着
            if s == .playing { showChrome() } else if s != .loading { showChrome(autoHide: false) }
            if s == .ended, isCurrent, nextEpisode(after: playback.episode) == nil { Haptics.success() }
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
        // 画面里的字幕（点了「翻译」才有）：认出来一句翻一句（一句一个请求，会话一直开着）；某一句翻不了就跳过那一句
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
            onScreen = true
            refreshTranslation()
            refreshScreenSubs()
        }
        .onChange(of: playback.subtitleVersion) { _, _ in refreshTranslation() }
        .onChange(of: playback.hasSubtitles) { _, _ in refreshScreenSubs() }
        .onChange(of: playback.episode) { _, _ in refreshScreenSubs() }
        .onChange(of: screenOn) { _, _ in refreshScreenSubs() }
        .onChange(of: store.translateSubs) { _, _ in refreshTranslation() }
        .onChange(of: store.subtitlesOn) { _, _ in refreshTranslation() }
        .onChange(of: store.lang) { _, _ in
            refreshTranslation()
            refreshScreenSubs()
        }
        .onChange(of: store.translationBlocked) { _, blocked in
            refreshTranslation()
            refreshScreenSubs()
            if blocked, screenOn, screenOnly { say(L("暂时无法翻译，轻点「翻译」重试")) }
        }
        .onChange(of: screenSubs.wantsSession) { _, _ in syncScreenSession() }
        .onChange(of: screenSubs.source) { _, _ in syncScreenSession() }
        // 画面里的字幕本来就是中文：认了几句以后自己停、把「翻译」关掉，说一声
        .onChange(of: screenSubs.alreadyTarget) { _, same in
            guard same, screenOn else { return }
            screenOn = false
            say(L("画面中的字幕已是中文"))
        }
        // 导航栏藏起来以后边缘右滑返回会失灵：接回来（用户 2026-12-19「短剧无法返回」）
        .background { SwipeBackEnabler() }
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
        // 自己又回到这一页、影片还开着小窗：先停着，不抢它的声音，人点了再放
        var quiet = false
        if paging.episode != nil { quiet = await PlayerCoordinator.shared.stillOpen() }
        let r = await store.episodes(target.platform, target.drama.id)
        // 等的时候离开了这一页：不在看不见的地方开播，也别把「没等到」说成没联网；回来会再走一遍
        guard !Task.isCancelled else { return }
        switch r {
        case .success(let m):
            loadError = nil
            guard !m.episodes.isEmpty else {
                loadError = L("这部短剧暂时没有可看的剧集。")
                return
            }
            meta = m
            let saved = store.progress(target.platform, target.drama.id)
            watchedUpTo = saved?.episode ?? 0
            // 被别的页盖住过、又回来了：接着放离开时的那一集（不是当初点进来的那一集）
            let back = paging.episode
            let want = back ?? target.episode ?? saved?.episode ?? m.episodes.first!.n
            let n = m.episodes.contains { $0.n == want && $0.ok } ? want : (m.episodes.first { $0.ok }?.n ?? m.episodes.first!.n)
            if back != nil || target.episode == nil, saved?.episode == n, let p = saved?.position, p > 3 {
                resumeEpisode = n
                resumePosition = p
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            paging.jump(to: n)
            if current != n { current = n }
            // 直接开：回来时 current 本来就是这一集，onChange 不会响（以前就不放了，只剩一张模糊的封面，点了也没反应）
            open(n, quiet: quiet)
        case .failure(let e):
            loadError = e.isNetwork ? L("无法连接网络。请检查网络连接后重试。") : L("无法载入这部短剧。请稍后再试。")
        }
    }

    private func open(_ n: Int, quiet: Bool = false) {
        let r = n == resumeEpisode ? resumePosition : 0
        resumeEpisode = nil
        watchedUpTo = max(watchedUpTo, n)
        playback.open(platform: target.platform, drama: drama, episode: n, resume: r, quiet: quiet)
    }

    private func go(_ n: Int) {
        let from = paging.episode
        guard n != from else { return }
        paging.jump(to: n)
        if let c = from, abs(n - c) == 1, !reduceMotion {
            withAnimation(.smooth(duration: 0.35)) { current = n }
        } else {
            current = n
        }
        turned(to: n)
    }

    /// 一集放完：翻到下一集；最后一集就停在「全剧终」
    private func advance(after n: Int) {
        guard let next = nextEpisode(after: n) else { return }
        paging.jump(to: next)
        if reduceMotion {
            current = next
        } else {
            withAnimation(.smooth(duration: 0.4)) { current = next }
        }
        turned(to: next)
    }

    /// 换到了第 n 集：开播（本来就在放这一集就不动：刚打开、重新对齐时）。
    /// 自己跳过去的也直接叫它，不等滚动位置的 onChange：转屏那一下系统可能碰巧已经写成了这一集，值没变就不会响，会停在封面上
    private func turned(to n: Int, haptic: Bool = true) {
        if isCurrent, playback.episode == n { return }
        if haptic { Haptics.selection() }
        open(n)
        showChrome()
    }

    // MARK: 画面

    private func stage(_ size: CGSize, ins: EdgeInsets, wide: Bool, rail: Rail) -> some View {
        ZStack {
            Color.black
            if let e = loadError {
                failure(e) {
                    loadError = nil
                    attempt += 1
                }
            } else if episodes.isEmpty {
                ShortAuroraLoader(target: nil, status: L("正在打开…"))
            } else {
                pager(size, wide: wide)
                if isCurrent, loaderShown {
                    ShortAuroraLoader(target: playback.loadProgress, status: playback.loadProgress < 0.6 ? L("正在准备…") : L("正在载入画面…"))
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
                    .animation(.snappy(duration: 0.2), value: isCurrent ? playback.state : ShortPlayback.State.idle)
                if isCurrent, screenOn, let t = screenSubs.translated, let b = screenSubs.box {
                    screenSubtitle(t, box: b, size: size, wide: wide)
                }
                controls(ins: ins, wide: wide, rail: rail)
                railColumn(ins: ins, rail: rail)
                if isCurrent, !chromeShown { thinProgress(width: size.width, ins: ins) }
            }
            if let h = hint {
                Text(h)
                    .font(ShortStyle.text(14, .medium, relativeTo: .subheadline))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.top, ins.top + 60)
                    .padding(.leading, ins.leading)
                    .padding(.trailing, ins.trailing)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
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
            .accessibilityLabel(L("字幕译文：\(text)"))
    }

    private func pager(_ size: CGSize, wide: Bool) -> some View {
        // 竖的画面默认铺满整个屏（用户要求：短剧默认覆盖全屏幕；两边或上下裁掉一点）；横的画面、宽屏留黑边
        let fill = !wide && playback.videoAspect < 1
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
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
            .onScrollGeometryChange(for: CGFloat.self) { g in
                g.contentOffset.y + g.contentInsets.top
            } action: { _, y in
                scrolled.y = y
            }
            // 人上手翻了：不再去对齐，翻到哪集就是哪集
            .onScrollPhaseChange { _, phase in
                if phase == .interacting, paging.aligning { paging.aligned(size.height) }
            }
            .onChange(of: current) { old, n in
                guard onScreen, let n = paging.moved(to: n, height: size.height) else { return }
                turned(to: n, haptic: old != nil)
            }
            .task(id: size.height) { await align(proxy, size.height) }
        }
    }

    /// 一页变高变矮了：把正在看的这一集重新对齐（写法同主页头图 Design.swift）。对完以后，转屏、折起 / 展开的动画走到一半、
    /// 走完时各看一眼滚到了哪，偏了就再对一次（还没排出来的那几页，系统第一次不一定滚得准）。又变了就取消重来
    private func align(_ proxy: ScrollViewProxy, _ h: CGFloat) async {
        guard paging.resized(to: h) else { return }
        for wait in [0, 100, 300, 400] {
            try? await Task.sleep(for: .milliseconds(wait))
            guard !Task.isCancelled, paging.aligning else { return }
            guard let n = paging.episode, let i = episodes.firstIndex(where: { $0.n == n }) else { break }
            if wait > 0, current == n, abs(scrolled.y - CGFloat(i) * h) < 1 { continue }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                proxy.scrollTo(n, anchor: .top)
                current = n
            }
        }
        paging.aligned(h)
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
        .accessibilityLabel(L("第 \(ep.n) 集"))
        .accessibilityAddTraits(.startsMediaSession)
        .accessibilityAction(named: L("播放或暂停")) { playback.togglePause() }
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
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .scale(scale: 0.8)))
            case .failed(let msg):
                failure(msg) { playback.retry() }
            case .ended where nextEpisode(after: playback.episode) == nil:
                VStack(spacing: 14) {
                    Text(L("全剧终")).font(ShortStyle.title(26, relativeTo: .title2)).foregroundStyle(.white)
                    Text(drama.title).font(ShortStyle.text(14, relativeTo: .subheadline)).foregroundStyle(DSInk.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        if let first = episodes.first?.n { Button(L("从第 1 集播放")) { go(first) }.buttonStyle(.bordered) }
                        Button(L("返回")) { dismiss() }.buttonStyle(.bordered)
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
                Button(L("重试"), action: retry).buttonStyle(.bordered)
                if let next = nextEpisode(after: paging.episode) { Button(L("下一集")) { go(next) }.buttonStyle(.bordered) }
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
        .accessibilityLabel(L("返回"))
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
                        .accessibilityHint(introOpen ? L("收起简介") : L("展开简介"))
                }
                Button {
                    hideTask?.cancel()
                    showEpisodes = true
                } label: {
                    Label(L("选集 · 共 \(total) 集"), systemImage: "square.grid.3x3")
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
        return total > 0 ? L("第 \(n) 集 · 共 \(total) 集 · \(name)") : L("第 \(n) 集 · \(name)")
    }

    private var railButtons: some View {
        let fav = store.isFavorite(target.platform, target.drama.id)
        return VStack(spacing: 16) {
            railButton(fav ? "rectangle.stack.fill" : "rectangle.stack", fav ? L("已收藏") : L("收藏"), tint: .white) {
                Haptics.selection()
                withAnimation(.snappy) { store.toggleFavorite(target.platform, drama) }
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
                railLabel("gauge.with.needle", store.speed == 1 ? L("倍速", "short") : speedText(store.speed), tint: .white)
            }
            .accessibilityLabel(L("倍速：\(speedText(store.speed))"))
            if playback.hasSubtitles {
                railButton(store.subtitlesOn ? "captions.bubble.fill" : "captions.bubble", L("字幕"), tint: store.subtitlesOn ? .white : DSInk.tertiary) {
                    store.setSubtitles(!store.subtitlesOn)
                }
            }
            translateButton
        }
    }

    /// 「翻译」（用户 2026-12-19 选「点了才认画面」：这个钮一直在；白的是开着，灰的是关着 / 这次翻不了点一下再试）
    /// · 有字幕文件、不是中文：翻字幕文件（照旧，字幕关着时点一下连字幕一起开）
    /// · 有字幕文件、已经是中文：没什么可翻的，点了说一声
    /// · 没有字幕文件（字幕烧在画面里）：点了才认这一集画面里的字幕翻成中文，开着翻到下一集接着认；再点一下关掉
    @ViewBuilder
    private var translateButton: some View {
        if playback.hasSubtitles, isCurrent {
            if subtitlesForeign {
                let on = store.subtitlesOn && store.translateSubs && !store.translationBlocked
                railButton("translate", playback.translating && on ? L("翻译中") : L("翻译"), tint: on ? .white : DSInk.tertiary) {
                    Haptics.selection()
                    if !store.subtitlesOn {
                        store.setSubtitles(true)
                        store.setTranslateSubs(true)
                    } else {
                        store.setTranslateSubs(store.translationBlocked ? true : !store.translateSubs)
                    }
                }
                .accessibilityLabel(on ? L("翻译字幕：开") : store.translateSubs && store.translationBlocked ? L("翻译字幕：暂时无法翻译，轻点以重试") : L("翻译字幕：关"))
            } else {
                railButton("translate", L("翻译"), tint: DSInk.tertiary) { say(L("字幕已是中文")) }
                    .accessibilityLabel(L("翻译字幕：字幕已是中文"))
            }
        } else {
            let on = screenOn && !store.translationBlocked
            railButton("translate", L("翻译"), tint: on ? .white : DSInk.tertiary) {
                Haptics.selection()
                guard isCurrent, playback.info != nil else { return say(L("这一集尚未开始播放")) }
                if store.translationBlocked {
                    store.setTranslateSubs(true)          // 清掉「这次翻不了」，再试一次
                    screenOn = true
                } else {
                    screenOn.toggle()
                }
                if screenOn { say(L("正在识别并翻译画面中的字幕…")) }
            }
            .accessibilityLabel(on ? L("翻译画面中的字幕：开") : screenOn ? L("翻译画面中的字幕：暂时无法翻译，轻点以重试") : L("翻译画面中的字幕：关"))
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
            .hoverEffect(.highlight)
            .accessibilityLabel(label)
    }

    private func railLabel(_ icon: String, _ label: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .contentTransition(.symbolEffect(.replace))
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
            .accessibilityLabel(L("进度", "playback"))
            .accessibilityValue(L("\(clock(scrub ?? playback.position))，共 \(clock(playback.duration))"))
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
                Text(total > 0 ? L("\(store.platformName(target.platform)) · 共 \(total) 集") : store.platformName(target.platform))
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
            ScrollViewReader { proxy in
                ScrollView {
                    ShortEpisodeGrid(episodes: episodes, current: paging.episode, watchedUpTo: watchedUpTo) { go($0) }
                        .padding(16)
                }
                .onAppear { if let n = paging.episode { proxy.scrollTo(n, anchor: .center) } }
            }
        }
    }

    private var episodeSheet: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    ShortEpisodeGrid(episodes: episodes, current: paging.episode, watchedUpTo: watchedUpTo) { n in
                        showEpisodes = false
                        go(n)
                    }
                    .padding(20)
                }
                .onAppear { if let n = paging.episode { proxy.scrollTo(n, anchor: .center) } }
            }
            .navigationTitle(L("选集 · 共 \(total) 集"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("完成")) { showEpisodes = false } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// iPad 外接键盘的快捷键：不占地方、不给旁白读的空按钮（标题会出现在按住 ⌘ 的快捷键列表里）
private struct ShortcutKey: View {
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
