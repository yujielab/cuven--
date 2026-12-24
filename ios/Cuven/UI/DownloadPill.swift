import SwiftUI

// MARK: - 顶上的下载弹窗
//
// 用户要求 2026-12-22「给app加下载弹窗 海报logo+进度 放置在顶部」，参考图 IMG_4292（App Store 下载时那枚玻璃胶囊）：
// 一开始下载，从屏幕顶上滑下来一枚胶囊——左边小海报，中间片名字标（没有字标就写片名），右边一颗圆钮：一圈蓝色的进度，中间暂停。
// · 只管详情页的「下载」（整部的），弱网时的预先缓存不出（和下载角标同一条规矩）。几部一起下时放最近按的那一部，
//   它下好了换还在下的那一部；不写还有几部（docs/ios-design.md 原则 9）；
// · 整条什么时候在：刚开始、停下了、出了岔子、下好了、点了它，各展开几秒；停在这一部自己的详情页、头部还没滚走时一直是整条（那儿顶上是空的）。
//   别的时候收成一小颗（海报 + 一圈进度）：下一部片要好一阵，整条一直压在顶上会挡住各页的标题、搜索框和按钮。点它再展开；
// · 点整条打开那一部的详情页（外接剧集的一集是那一季的）；往上一划收走，这一次下载不再出来，直到下好了、下不下去了、停了又继续；
// · 摆在哪：iPhone Duo「侧边一列」的形态顶上没有返回键，贴着上沿、在内容那一块居中（不压状态栏那一列）；
//   别的形态在导航栏那一行下面（不盖返回、下载；iPad 是在顶上的标签栏下面）。整屏的页面（短剧、小组件）和直播看台页不出；
// · 在标签页上面、登录层下面（NavShell）；播放器、弹层、全屏盖上来的页面自然盖住它；
// · 玻璃和导航胶囊（DuoNav）是同一套：深色的身子、白色的高光边；
// · 卡顿：进度每下好一段写一次，只有那一圈（DownloadPillRing）和旁白念的那句（DownloadPillVoice）跟着重算，胶囊、标签页都不动。

/// 弹窗上该放哪一部、展开几秒。只有规矩，不碰界面和计时
struct DownloadPillPlan {
    /// 一条下载：弹窗要用的那几样（进度不在里面，由那一圈自己读）
    struct Row: Equatable, Identifiable {
        let id: String
        var path: String
        /// 详情页上这一部现在是另一份文件时，那一份的路径（Precache.Item.now）
        var now: String?
        var name: String
        var title: String?
        var phase: Precache.Phase
        var used: Double
        /// 外接剧集的一集：是哪一季的（路径）。海报、点开的是那一季
        var series: String?

        var running: Bool { phase == .preparing || phase == .queued || phase == .downloading }

        /// 是不是这一页（详情页的路径）上的那一部
        func isAt(_ page: String?) -> Bool {
            guard let page else { return false }
            return path == page || now == page || series == page
        }
    }

    /// 展开几秒：刚开始、点了它 / 下好了 / 下不下去了
    static let look: Double = 6
    static let done: Double = 4
    static let stuck: Double = 8

    private(set) var shown: Row?
    private var rows: [String: Row] = [:]
    /// 往上划走了的
    private var dismissed: Set<String> = []

    /// 下载变了。回要展开几秒；没有新的事是 nil。
    /// 这回打开 App 才第一次见到的：正在下的出来（上次没下完、接着下的），停着的、早就下好的不出来
    mutating func sync(_ now: [String: Row]) -> Double? {
        let was = rows
        rows = now
        dismissed.formIntersection(now.keys)
        var pick: (row: Row, hold: Double, rank: Int)?
        for r in now.values {
            let before = was[r.id]
            guard before?.phase != r.phase else { continue }
            let event: (hold: Double, rank: Int)?
            switch r.phase {
            case .preparing, .queued, .downloading:
                event = before?.running == true ? nil : (Self.look, 2)
            case .failed, .noSpace:
                event = before == nil ? nil : (Self.stuck, 3)
            case .done:
                event = before == nil ? nil : (Self.done, 1)
            case .paused:
                // 人停的：弹窗上就是这一部才说；不在弹窗上的（划走了、在详情页停的另一部）不为它再出来
                event = before != nil && shown?.id == r.id ? (Self.look, 0) : nil
            }
            guard let event else { continue }
            if let p = pick, p.rank > event.rank || (p.rank == event.rank && p.row.used >= r.used) { continue }
            pick = (r, event.hold, event.rank)
        }
        if let pick {
            dismissed.remove(pick.row.id)
            shown = pick.row
            return pick.hold
        }
        // 没有新的事：放着的那一部跟着更新；它没了（取消了、删了）就换还在下的
        if let id = shown?.id { shown = now[id] ?? next() }
        return nil
    }

    /// 展开的时间到了：下好的报过一声就走；停着的让给还在下的那一部
    mutating func settle() {
        guard let id = shown?.id else { return }
        guard let r = rows[id], r.phase != .done else { shown = next(); return }
        if !r.running, let other = next() { shown = other }
    }

    /// 往上划走：正在下的这几部都不再出来（不会划走一部又冒出另一部）
    mutating func dismiss() {
        dismissed.formUnion(rows.values.filter(\.running).map(\.id))
        if let id = shown?.id { dismissed.insert(id) }
        shown = nil
    }

    private func next() -> Row? {
        rows.values.filter { $0.running && !dismissed.contains($0.id) }.max { $0.used < $1.used }
    }
}

@MainActor
@Observable
final class DownloadPill {
    static let shared = DownloadPill()

    /// 弹窗上的那一部；nil：没有弹窗
    private(set) var row: DownloadPillPlan.Row?
    /// 展开着（几秒后自己收小）
    private(set) var open = false
    /// 停在哪一部的详情页、头部还没滚走（顶上是空的）
    private(set) var free: String?
    /// 这一页不要弹窗（直播看台页）
    private(set) var hushed = false

    @ObservationIgnored private var plan = DownloadPillPlan()
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// 屏上是哪一部的详情页（头部滚没滚走都算）
    @ObservationIgnored private var here: String?
    @ObservationIgnored private var hushes = 0

    /// 整条还是一小颗
    var expanded: Bool { open || row?.isAt(free) == true }
    /// 正停在弹窗上这一部的详情页
    var onItsPage: Bool { row?.isAt(here) == true }

    /// 整部的下载现在是哪几条
    static func rows() -> [String: DownloadPillPlan.Row] {
        var out: [String: DownloadPillPlan.Row] = [:]
        for it in Precache.shared.items.values where it.isFull && it.gone != true {
            out[it.id] = DownloadPillPlan.Row(id: it.id, path: it.path, now: it.now, name: it.name, title: it.title, phase: it.phase, used: it.used, series: it.series)
        }
        return out
    }

    func sync(_ now: [String: DownloadPillPlan.Row]) {
        let hold = plan.sync(now)
        guard hold != nil || plan.shown != row else { return }
        animate {
            row = plan.shown
            if hold != nil { open = true }
        }
        if let hold { wait(hold) }
    }

    /// 点了一小颗、碰了圆钮：展开一阵
    func expand() {
        guard row != nil else { return }
        if !open { animate { open = true } }
        wait(DownloadPillPlan.look)
    }

    /// 往上划走
    func dismiss() {
        timer?.cancel()
        plan.dismiss()
        animate {
            row = nil
            open = false
        }
    }

    /// 右边那颗圆钮：在下就暂停，停着就接着下
    func toggle() {
        guard let row, row.phase != .done else { return }
        if row.running { Precache.shared.pause(path: row.path) } else { Precache.shared.resume(path: row.path) }
        expand()
    }

    /// 详情页报：这一部的页面在屏上，顶上空不空。往上滚过头部、顶上钉住一条时不空：马上收小，不压着那一条上的「播放」
    func page(_ path: String, free isFree: Bool) {
        here = path
        let f = isFree ? path : nil
        guard f != free else { return }
        guard row != nil else { free = f; return }
        animate {
            free = f
            if !isFree { open = false }
        }
    }

    /// 离开了那一页。是弹窗上这一部的：整条再留两秒，看得见它收到哪儿去了
    func left(_ path: String) {
        guard here == path else { return }
        here = nil
        guard free != nil else { return }
        let mine = row?.isAt(path) == true && !open
        animate {
            free = nil
            if mine { open = true }
        }
        if mine { wait(2) }
    }

    func hush() {
        hushes += 1
        setHushed()
    }

    func unhush() {
        hushes = max(0, hushes - 1)
        // 下一轮再看：从一页走到另一页，后一页的 onAppear 可能晚一拍（同 NavChrome）
        Task { @MainActor in self.setHushed() }
    }

    private func setHushed() {
        let on = hushes > 0
        guard on != hushed else { return }
        animate { hushed = on }
    }

    private func wait(_ seconds: Double) {
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    private func settle() {
        plan.settle()
        animate {
            open = false
            row = plan.shown
        }
    }

    /// 出来、收走、展开、收小都是同一条弹簧；「减弱动态效果」打开时换成短淡入
    private func animate(_ go: () -> Void) {
        withAnimation(DSMotion.adapted(.spring(response: 0.46, dampingFraction: 0.82)), go)
    }
}

extension View {
    /// 这一页不要下载弹窗（直播看台页：画面就在顶上）
    func hushesDownloadPill() -> some View {
        onAppear { DownloadPill.shared.hush() }
            .onDisappear { DownloadPill.shared.unhush() }
    }
}

/// 把弹窗摆在内容那一块的顶上正中（NavShell 挂的一层）。外面一层守着安全区、里面一层铺满整屏，两层一比就是四边的安全区（同 DuoNavLayer）
struct DownloadPillLayer: View {
    /// iPhone Duo「侧边一列」的形态
    let column: Bool
    /// 自己画的导航在不在（整屏的页面收着导航时弹窗也不出）
    let chrome: Bool

    var body: some View {
        GeometryReader { safe in
            let sf = safe.frame(in: .global)
            GeometryReader { full in
                let ff = full.frame(in: .global)
                let side = sides(full.size, lead: max(0, sf.minX - ff.minX), trail: max(0, ff.maxX - sf.maxX))
                let room = max(0, full.size.width - side.lead - side.trail)
                // 侧边一列的形态离上沿 12；别的让出导航栏那一行（44）再空 10
                let top = max(0, sf.minY - ff.minY) + (column ? 12 : 54)
                DownloadPillStage(chrome: chrome, top: top, room: room)
                    .padding(.top, top)
                    .frame(width: room, height: full.size.height, alignment: .top)
                    .offset(x: side.lead)
            }
            .ignoresSafeArea()
        }
        // 键盘起来时不跟着挪
        .ignoresSafeArea(.keyboard)
        .background { DownloadPillWatch() }
    }

    /// 内容那一块左右各让开多少。折起竖拿时状态栏那一列一定在右边：退出横屏播放、转回竖屏的那几秒，
    /// 系统还把它报在左边、或者还没报，照着摆弹窗会偏一下（导航胶囊以前就这样，见 DuoNavLayer）
    private func sides(_ size: CGSize, lead: CGFloat, trail: CGFloat) -> (lead: CGFloat, trail: CGFloat) {
        guard column, size.height > size.width, DuoLayout.isFolded(window: size) else { return (lead, trail) }
        return (0, max(lead, trail, 64))
    }
}

/// 弹窗在不在、是哪一部、整条还是一小颗：只有这一块读，变的时候外面两层尺寸不重算。
/// 自己的另一台正被这台遥控着放片（RemotePill.swift）时，那一颗在前，下载的先不出
private struct DownloadPillStage: View {
    let chrome: Bool
    /// 弹窗离屏幕上沿多远（滑出去要滑这么多）
    let top: CGFloat
    /// 内容那一块多宽
    let room: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// 这台自己的播放器开着（画中画也算）：不说另一台在放什么
    @State private var playing = false

    var body: some View {
        let pill = DownloadPill.shared
        let far = chrome && !pill.hushed && !playing ? DeviceLink.shared.session : nil
        ZStack(alignment: .top) {
            if let far {
                RemotePillView(session: far)
                    .frame(maxWidth: min(380, max(240, room - 40)))
                    .id(far.id)
                    .transition(reduceMotion ? AnyTransition.opacity
                                : AnyTransition.offset(y: -(top + 96)).combined(with: .scale(scale: 0.88, anchor: .top)))
            } else if chrome, !pill.hushed, let row = pill.row {
                DownloadPillView(row: row, expanded: pill.expanded, width: min(380, max(240, room - 40)))
                    .id(row.id)
                    // 从屏幕上沿外面滑下来、滑回去；「减弱动态效果」打开时只淡入淡出
                    .transition(reduceMotion ? AnyTransition.opacity
                                : AnyTransition.offset(y: -(top + 96)).combined(with: .scale(scale: 0.88, anchor: .top)))
            }
        }
        .animation(DSMotion.adapted(.spring(response: 0.46, dampingFraction: 0.82)), value: far?.id)
        // 看得见、App 在前台时才问那台
        .task(id: scenePhase == .active ? far?.id : nil) {
            if scenePhase == .active, far != nil { await DeviceLink.shared.watchSession() }
        }
        .onAppear { playing = PlayerCoordinator.shared.showing != nil }
        .onReceive(NotificationCenter.default.publisher(for: .cuvenPlayerPresented)) { _ in playing = true }
        .onReceive(NotificationCenter.default.publisher(for: .cuvenPlayerClosed)) { _ in playing = false }
    }
}

/// 看着下载的变化：Precache 每写一次只有这一小块跟着重算，真的变了（开始、停下、下好、没了）才告诉弹窗
private struct DownloadPillWatch: View {
    var body: some View {
        let rows = DownloadPill.rows()
        Color.clear
            .onChange(of: rows, initial: true) { _, r in DownloadPill.shared.sync(r) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 弹窗本身。整条和一小颗是同一棵视图换尺寸：玻璃、海报、那一圈跟着弹簧连续变，中间的字标收成零宽、淡掉
private struct DownloadPillView: View {
    let row: DownloadPillPlan.Row
    let expanded: Bool
    /// 整条多宽
    let width: CGFloat
    @Environment(AppModel.self) private var model
    /// 往上拖了多少（松手、被系统打断都自己弹回去）
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.3))) private var pull: CGFloat = 0
    /// 刚划过：松手那一下不当成点
    @State private var swipedAt = Date.distantPast

    var body: some View {
        // 参考图：胶囊高 64、圆钮 44、圈 24、图离左边 20；海报是 2:3 的，比参考图的方图标高一截
        let height: CGFloat = expanded ? 64 : 44
        let video = model.video(path: row.path) ?? row.now.flatMap { model.video(path: $0) }
        let title = video.map { model.title($0) } ?? row.title ?? FileName.title(row.name)
        HStack(spacing: 0) {
            Button { tap(video) } label: {
                front(video, title: title)
                    .frame(height: height)
                    .contentShape(Rectangle())
            }
            Button { ring() } label: {
                knob
                    .frame(height: height)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .clipShape(Capsule())
        .background {
            Capsule()
                .fill(DuoNavInk.body)
                .padding(3.5)
                .blur(radius: 2)
                .allowsHitTesting(false)
        }
        .overlay {
            Capsule()
                .strokeBorder(DuoNavInk.rim, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .glassEffect(.clear.interactive(), in: Capsule())
        .offset(y: pull)
        .simultaneousGesture(swipe)
        // 高是定的：大字号时没有字标的片名封顶
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        // 旁白：一整枚是一个元素——片名、下到百分之几；轻点两下打开那一部，暂停、收走在动作里
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .modifier(DownloadPillVoice(id: row.id, status: status ?? L("正在下载"), done: row.phase == .done))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openPage(video) }
        .accessibilityActions {
            if row.phase != .done {
                Button(row.running ? L("暂停下载") : L("继续下载")) { DownloadPill.shared.toggle() }
            }
            Button(L("隐藏")) { DownloadPill.shared.dismiss() }
        }
        .accessibilityIdentifier("download-pill")
    }

    /// 海报和字标
    private func front(_ video: Video?, title: String) -> some View {
        // 整条的宽减去两头：海报那边 20 + 32 + 12，圆钮那边 10 + 44 + 10
        let middle = max(80, width - 128)
        return HStack(spacing: 0) {
            DSThumb(url: poster(video), width: expanded ? 32 : 20)
                .padding(.leading, expanded ? 20 : 12)
            VStack(alignment: .leading, spacing: 4) {
                LogoImage(url: video.flatMap { model.logoArt($0) }, height: status == nil ? 32 : 24, alignment: .leading,
                          fallback: title, maxWidth: min(200, middle), fallbackFont: .headline)
                if let status {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(DSInk.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            // 里面一层宽是定的：收小的时候整块裁掉，字标不跟着缩、字不重新折行
            .frame(width: middle, alignment: .leading)
            .frame(width: expanded ? middle : 0, alignment: .leading)
            .clipped()
            .opacity(expanded ? 1 : 0)
            .padding(.leading, expanded ? 12 : 0)
        }
    }

    private func poster(_ video: Video?) -> URL? {
        if let video { return model.thumbArt(video) }
        return row.series.flatMap { model.seriesMetas[$0] }.flatMap { TMDBImage.url($0.poster ?? $0.posterClean, "w185") }
    }

    /// 右边：整条时是一颗圆钮，收小时只剩那一圈
    private var knob: some View {
        DownloadPillRing(id: row.id, phase: row.phase, expanded: expanded)
            .frame(width: expanded ? 44 : 22, height: expanded ? 44 : 22)
            .background {
                Circle()
                    .fill(Color.white.opacity(0.1))
                    .overlay { Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1) }
                    .opacity(expanded ? 1 : 0)
            }
            .padding(.leading, expanded ? 10 : 8)
            .padding(.trailing, expanded ? 10 : 11)
    }

    /// 停下了、出了岔子、下好了：字标下面一行小字；在下的时候没有（参考图）
    private var status: String? {
        switch row.phase {
        case .preparing, .queued, .downloading: return nil
        case .paused: return L("下载已暂停")
        case .failed: return L("下载未完成")
        case .noSpace: return L("储存空间不足")
        case .done: return L("已下载")
        }
    }

    // MARK: 点、划

    private var justSwiped: Bool { Date().timeIntervalSince(swipedAt) < 0.35 }

    private func tap(_ video: Video?) {
        guard !justSwiped else { return }
        guard expanded else {
            Haptics.light()
            DownloadPill.shared.expand()
            return
        }
        openPage(video)
    }

    private func ring() {
        guard !justSwiped else { return }
        Haptics.light()
        if expanded { DownloadPill.shared.toggle() } else { DownloadPill.shared.expand() }
    }

    /// 打开这一部的详情页（和点通知同一条路：切到主页那一栈）；已经停在它上面就不动
    private func openPage(_ video: Video?) {
        guard let link = row.series.map({ DeepLink.series(path: $0) }) ?? video.map({ DeepLink.movie(path: $0.path, tmdbID: nil) }),
              !DownloadPill.shared.onItsPage else { return }
        Haptics.light()
        AppNav.shared.notice = link
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($pull) { v, state, _ in
                // 往上跟手，往下只让出一点点
                let y = v.translation.height
                state = y < 0 ? y : min(12, y * 0.2)
            }
            .onChanged { _ in swipedAt = Date() }
            .onEnded { v in
                swipedAt = Date()
                guard v.translation.height < -20 || v.predictedEndTranslation.height < -64 else { return }
                Haptics.light()
                DownloadPill.shared.dismiss()
            }
    }
}

/// 那一圈：灰圈 + 蓝色的一段（参考图），中间是按下去会怎样——暂停、接着下（↓，和详情页右上角那颗一样）；下好了是 ✓。
/// 收小时不是按钮：在下的时候中间空着，只看进度。进度只在这里读
private struct DownloadPillRing: View {
    let id: String
    let phase: Precache.Phase
    let expanded: Bool

    var body: some View {
        let p = phase == .done ? 1 : max(0.02, min(1, Precache.shared.items[id]?.progress ?? 0))
        let moving = phase != .paused && phase != .failed && phase != .noSpace
        let line: CGFloat = 2.5
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.26), lineWidth: line)
            Circle()
                .trim(from: 0, to: p)
                .stroke(moving ? Color.blue : Color.white.opacity(0.6), style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: glyph)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(Color.blue)
                .contentTransition(.symbolEffect(.replace))
                .opacity(expanded || !(phase == .preparing || phase == .queued || phase == .downloading) ? 1 : 0)
        }
        .padding(line / 2)
        .frame(width: expanded ? 24 : 22, height: expanded ? 24 : 22)
        .animation(.easeInOut(duration: 0.4), value: p)
    }

    private var glyph: String {
        switch phase {
        case .preparing, .queued, .downloading: return "pause.fill"
        case .paused, .failed, .noSpace: return "arrow.down"
        case .done: return "checkmark"
        }
    }
}

/// 旁白念的「正在下载，35%」：进度只在这里读，胶囊不跟着重算
private struct DownloadPillVoice: ViewModifier {
    let id: String
    let status: String
    let done: Bool

    func body(content: Content) -> some View {
        let percent = Int(((Precache.shared.items[id]?.progress ?? 0) * 100).rounded())
        content.accessibilityValue(done ? status : "\(status) \(percent)%")
    }
}
