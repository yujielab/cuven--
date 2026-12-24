import SwiftUI
import UIKit

// MARK: - 详情页的「+」：点开形变成一条选择滑块（iPhone Duo「侧边一列」的形态）
//
// 来历：系统把详情页的返回、下载、分享竖着放进侧边那一列，压到了底下的导航胶囊上（用户截图），于是收成一颗「+」；
// 后来「+」挪进「播放」那一行、顶替「…」（用户要求），「分享」移除。
// 现在（用户要求「更新这个按钮的设计和动效，参考图 2：点击无缝形变展开，然后滑动或轻触选择功能」）：
//   · 收着：48 点的玻璃圆钮，白色「+」
//   · 点一下：同一块玻璃往左拉长成一条胶囊（高 60），染成白色磨砂；里面一条青绿色的轨道，几个淡色的点是各档位，
//     白色的滑块头就是刚才那颗「+」——它停在最右边「收起」那一档、没挪地方，所以看上去是「+」变成了滑块，没有跳一下；
//     胶囊上方一行大字写着滑块现在在哪一档（参考图的「高」）
//   · 档位（从左到右）：返回、下载（状态跟着变：下载 / 下载中 42% / 已暂停 / 已下载）、自己服务器上的「分享」、有进度时「从头播放」、收起
//   · 按住滑块往左拖，经过一档轻震一下、上面的字跟着换；松手停在哪一档就做哪一件事。也可以直接点某一档：滑块滑过去再做
//   · 后面的页面轻微模糊（用户要求，像 Vision Pro 的景深：详情页那一层做；后来要求不往后退、不压暗）；点空白处收起
// 用户要求 2026-12-18（截图圈出这条胶囊）：「调整长度 底色改成灰色，选中项强调色为 HDR 高亮」——
//   · 胶囊往左一直长到这一行的左边（和「播放」的左边对齐），右端还是「+」原来的地方；档位在中间平分；
//   · 轨道从青绿改成灰色；滑块头（选中的那一档）是 HDR 的白：能显示 HDR 的屏上比 SDR 白亮一倍多，和字标的 HDR 同一套做法。
//   · 后来（截图圈出胶囊上方三个位置）：每一档的名字都写在它正上方，选中的那个是 HDR 白、呼吸光一下，别的白色半透明。
// 下载在下载中 / 已下载时，选它弹出系统的选项（暂停 / 继续 / 取消 / 删除下载），和别的 iPhone 右上角那颗菜单一样。
// 旁白：收着时这颗钮上直接有「返回」「下载」「从头播放」几个动作，不必展开。
// 系统返回钮藏起来以后边缘右滑返回会失灵：同一页里把它接回来（SwipeBackEnabler）。
// 用户要求 2026-12-19（截图就是这条胶囊）：「允许 iPhone Duo 以外的机型在设置中预览和启用智能添加按钮」——
//   「智能添加按钮」就是这颗「+」。iPhone Duo 折起（侧边一列）时一直用；别的机型、别的形态在账户页「界面」里打开（默认关），
//   打开以后详情页和 Duo 一样：导航栏收起，返回、下载收进「+」。那一组里有一块能点的预览（SmartAddPreview：同一个视图，演示模式）。

/// 详情页那一行操作里「…」原来的位置（「+」摆在这里）：那一格每次排版、每次跟着页面滚动都把自己在屏幕上的框记在这里。
/// 单独一个可观察的小对象：滚动时只有这一层跟着重画，整页的 body 不跟着每帧重算
@MainActor @Observable
final class DetailArcAnchor {
    var rect: CGRect = .zero
    /// 「播放」那一行的左边（窗口坐标）：展开的胶囊往左长到这里；还没量到是 0
    var leading: CGFloat = 0
    /// 展开着（和刚收起那一会儿）：后面的页面往后退（缩一点），那一格的框跟着变，「+」不能跟着挪——这时不再更新 rect
    @ObservationIgnored var frozen = false { didSet { if !frozen { catchUp() } } }
    /// 冻着时那一格、那一行挪到了哪（WebDetail 的 place / catchUp）
    @ObservationIgnored var held: (rect: CGRect?, leading: CGFloat?) = (nil, nil)
}

struct DetailArcMenuLayer: View {
    let video: Video
    let title: String
    let runtime: Int?
    let tmdbID: Int?
    @Binding var alert: PrecacheAlert?
    /// 开没开：详情页那一层也要知道（开着时后面的页面轻微模糊、往后退）
    @Binding var open: Bool
    /// 「+」摆在哪（详情页那一行里「…」原来那一格）
    let anchor: DetailArcAnchor
    /// 「从头播放」（有进度才有）
    var onRestart: (() -> Void)? = nil
    /// 「分享」（自己服务器上的才有）；正在向云端要链接时「+」转圈
    var onShare: (() -> Void)? = nil
    /// 「在其他设备上播放」（有别的设备能放才有）。弧上最多四个字，写「其他设备」
    var onRemote: (() -> Void)? = nil
    var sharing = false
    /// 设置里的预览（SmartAddPreview）：选了「返回」「下载」不真的做，交给它说一声（给的是那一档的 id）；详情页里是 nil
    var demo: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 滑块停在哪一档（下标）；收着时是最后一档「收起」
    @State private var selected = 0
    /// 手指拖着的时候滑块头在哪（胶囊里的 x）；没在拖是 nil（停在 selected 那一档）
    @State private var dragX: CGFloat?
    /// 下载中 / 已下载时选「下载」：弹系统的选项
    @State private var downloadOptions = false
    @State private var releaser: Task<Void, Never>?

    /// 收着的圆钮多大；展开的胶囊多高；轨道离胶囊边多远；滑块头离轨道边多远
    private static let button: CGFloat = 48
    private static let barHeight: CGFloat = 60
    private static let trackInset: CGFloat = 7
    private static let knobInset: CGFloat = 4
    private static var knob: CGFloat { barHeight - 2 * trackInset - 2 * knobInset }
    /// 滑块头的圆心离胶囊左右两端多远（第一档、最后一档）
    private static var endInset: CGFloat { trackInset + knobInset + knob / 2 }
    /// 收着的玻璃深一点（白色「+」看得清）；展开是白色磨砂（参考图）
    private static let darkGlass = Glass.regular.tint(Color.black.opacity(0.32)).interactive()
    /// 轨道：灰色（用户要求 2026-12-18，以前是参考图的青绿）；滑块头里的符号也用它
    private static let track = Color(white: 0.42)

    private struct Stop: Equatable {
        let id: String
        let title: String
        let symbol: String
    }

    private var stops: [Stop] {
        var s = [Stop(id: "back", title: L("返回"), symbol: "chevron.backward")]
        if hasDownload { s.append(downloadStop) }
        if onShare != nil { s.append(Stop(id: "share", title: L("分享"), symbol: "square.and.arrow.up")) }
        if onRemote != nil { s.append(Stop(id: "remote", title: L("其他设备", "stop"), symbol: "ipad.and.iphone")) }
        if onRestart != nil { s.append(Stop(id: "restart", title: L("从头播放", "stop"), symbol: "arrow.counterclockwise")) }
        s.append(Stop(id: "close", title: L("收起", "stop"), symbol: "xmark"))
        return s
    }

    /// 有没有「下载」那一档：不能下载的片源没有；设置里的预览一直有
    private var hasDownload: Bool { demo != nil || Precache.shared.offersDownload(video.path) }

    /// 「下载」那一档：字和符号跟着下载状态变
    private var downloadStop: Stop {
        guard let it = Precache.shared.item(path: video.path), it.isFull else {
            return Stop(id: "download", title: L("下载"), symbol: "arrow.down")
        }
        switch it.phase {
        case .done: return Stop(id: "download", title: L("已下载"), symbol: "checkmark")
        case .downloading, .queued, .preparing:
            return Stop(id: "download", title: L("下载中 \(Int((it.progress * 100).rounded()))%", "stop"), symbol: "pause")
        case .paused, .noSpace: return Stop(id: "download", title: L("已暂停"), symbol: "arrow.clockwise")
        case .failed: return Stop(id: "download", title: L("未完成", "stop"), symbol: "arrow.clockwise")
        }
    }

    var body: some View {
        GeometryReader { full in
            let ff = full.frame(in: .global)
            let a = anchor.rect
            let anchored = a.width > 0
            let center = CGPoint(x: a.midX - ff.minX, y: a.midY - ff.minY)
            // 「+」在「…」原来那一格：跟着页面滚；滚到顶上那一截（钉住的条、状态栏）或者滚出屏幕底就藏起来。
            // 还没量到那一格（第一帧）也先藏着
            let visible = anchored && (demo != nil || (center.y > 96 && center.y < full.size.height - 24))
            let n = stops.count
            // 胶囊多宽：左边长到「播放」那一行的左边（还没量到时留 16 的页边距），档位在中间平分
            let left = anchor.leading > 0 ? anchor.leading - ff.minX : 16
            let room = max(Self.button, center.x + Self.endInset - left)
            let step = max(36, (room - 2 * Self.endInset) / CGFloat(max(1, n - 1)))
            let width = 2 * Self.endInset + step * CGFloat(n - 1)
            ZStack(alignment: .topLeading) {
                if open { scrim }
                // 每一档的名字都写在它正上方（用户要求 2026-12-18「三个选项的名字应该都要出现」），选中的那个高亮、呼吸光一下
                if open {
                    let left = center.x + Self.endInset - width
                    ForEach(0..<n, id: \.self) { i in
                        ArcStopLabel(title: stops.indices.contains(i) ? stops[i].title : "", selected: i == currentIndex,
                                     reduceMotion: reduceMotion)
                            // 档多、位置窄（展开横拿时有六档）：字缩一点，名字都写得下，不叠在一起
                            .scaleEffect(min(1, step / 60))
                            .position(x: left + Self.endInset + step * CGFloat(i), y: center.y - Self.barHeight / 2 - 26)
                            .transition(.opacity)
                    }
                }
                control(width: width, step: step, count: n)
                    .frame(width: open ? width : Self.button, height: open ? Self.barHeight : Self.button)
                    // 右端的滑块头正好落在「+」原来的圆心上：胶囊往左长出来
                    .position(x: open ? center.x + Self.endInset - width / 2 : center.x, y: center.y)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .animation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion), value: visible)
            }
            .frame(width: full.size.width, height: full.size.height, alignment: .topLeading)
            // 开着的时候滚走了：收起来
            .onChange(of: visible) { _, v in if !v && open { setOpen(false) } }
        }
        .ignoresSafeArea(edges: demo == nil ? Edge.Set.all : Edge.Set())
        .background { if demo == nil { SwipeBackEnabler() } }
        .confirmationDialog(downloadStop.title, isPresented: $downloadOptions, titleVisibility: .visible) {
            downloadOptionButtons
        } message: {
            if let it = Precache.shared.item(path: video.path), it.phase == .done, it.path != video.path {
                Text(L("下载的是另一个版本，没有网络时播放。"))
            }
        }
    }

    /// 手指在哪一档上（拖着时按位置算，没拖时是 selected）
    private var currentIndex: Int {
        guard let x = dragX else { return selected }
        let n = stops.count
        let step = n > 1 ? (lastStopX(n) - Self.endInset) / CGFloat(n - 1) : 1
        return min(n - 1, max(0, Int(((x - Self.endInset) / max(1, step)).rounded())))
    }

    @State private var barWidth: CGFloat = 0
    private func lastStopX(_ n: Int) -> CGFloat { max(Self.endInset, barWidth - Self.endInset) }

    private var spokenName: String {
        if open { return L("选择操作") }
        return sharing ? L("正在准备…") : L("更多操作")
    }

    /// 同一块玻璃：收着是圆钮（深色玻璃 + 白色「+」），展开拉长成胶囊（白色磨砂 + 轨道 + 档位 + 滑块头）
    @ViewBuilder
    private func control(width: CGFloat, step: CGFloat, count n: Int) -> some View {
        ZStack {
            if open {
                // 靠右排、裁在胶囊里：玻璃往左长的时候里面的东西跟着露出来，右端的滑块头一直在「+」原来的地方
                expanded(width: width, step: step, count: n)
                    .transition(.opacity)
            } else if sharing {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                ArcPlusGlyph()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 18, height: 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .glassEffect(open ? DSGlass.whiteFrost.interactive() : Self.darkGlass, in: Capsule())
        .onTapGesture { if !open { toggle() } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenName)
        .accessibilityValue(open && stops.indices.contains(selected) ? stops[selected].title : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if open { perform(selected) } else { toggle() }
        }
        .accessibilityAdjustableAction { dir in
            guard open else { return }
            let n = stops.count
            switch dir {
            case .increment: selected = min(n - 1, selected + 1)
            case .decrement: selected = max(0, selected - 1)
            @unknown default: break
            }
        }
        // 展开着时旁白的「两指擦洗」收起（和点空白处一样）
        .accessibilityAction(.escape) { close() }
        // 收着时旁白直接给几个动作，不必展开
        .accessibilityAction(named: L("返回")) { close(); goBack() }
        // 有进度时弧上多一档「从头播放」：旁白也多一个动作（以前只能展开、调到那一档再轻点两下）
        .accessibilityActions {
            if hasDownload {
                Button(L("下载")) { runDownload() }
            }
            if let onShare {
                Button(L("分享")) { close(); onShare() }
            }
            if let onRemote {
                Button(L("在其他设备上播放")) { close(); onRemote() }
            }
            if let onRestart {
                Button(L("从头播放")) { close(); onRestart() }
            }
        }
        .accessibilityIdentifier("detail-arc-menu")
    }

    /// 展开以后胶囊里面：灰色的轨道、各档的淡点、HDR 白的滑块头（头里是这一档的符号）
    private func expanded(width: CGFloat, step: CGFloat, count n: Int) -> some View {
        let knobX = dragX ?? (Self.endInset + step * CGFloat(selected))
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Self.track)
                .padding(Self.trackInset)
            ForEach(0..<n, id: \.self) { i in
                Circle()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 12, height: 12)
                    .position(x: Self.endInset + step * CGFloat(i), y: Self.barHeight / 2)
            }
            ArcKnobFill()
                .clipShape(Circle())
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                .frame(width: Self.knob, height: Self.knob)
                .overlay {
                    let i = currentIndex
                    Image(systemName: stops.indices.contains(i) ? stops[i].symbol : "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Self.track)
                        .contentTransition(.symbolEffect(.replace))
                }
                .position(x: knobX, y: Self.barHeight / 2)
        }
        .frame(width: width, height: Self.barHeight)
        .onAppear { barWidth = width }
        .onChange(of: width) { _, w in barWidth = w }
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let x = min(width - Self.endInset, max(Self.endInset, v.location.x))
                    let before = currentIndex
                    dragX = x
                    if currentIndex != before { Haptics.selection() }
                }
                .onEnded { v in
                    let x = min(width - Self.endInset, max(Self.endInset, v.location.x))
                    let i = min(n - 1, max(0, Int(((x - Self.endInset) / max(1, step)).rounded())))
                    // 松手：滑块头落到那一档（带一点回弹），落稳了再做那件事
                    withAnimation(DSMotion.adapt(.spring(response: 0.3, dampingFraction: 0.8), reduce: reduceMotion)) {
                        dragX = nil
                        selected = i
                    }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(reduceMotion ? 60 : 180))
                        perform(i)
                    }
                }
        )
    }

    private func toggle() {
        Haptics.light()
        setOpen(!open)
    }

    /// 展开带一点回弹，收起干脆利落。展开时滑块停在最右边「收起」那一档（正是「+」原来的位置）
    private func setOpen(_ on: Bool) {
        releaser?.cancel()
        if on {
            anchor.frozen = true
            selected = max(0, stops.count - 1)
            dragX = nil
        }
        let curve = DSMotion.adapt(on ? Animation.spring(response: 0.42, dampingFraction: 0.82) : DSMotion.snap, reduce: reduceMotion)
        withAnimation(curve) { open = on }
        if !on {
            // 收完、后面的页面也回到原大以后，「+」再跟着那一格走
            releaser = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                if Task.isCancelled || open { return }
                anchor.frozen = false
            }
        }
    }

    private func close() {
        if open { setOpen(false) }
    }

    /// 做第 i 档的事
    private func perform(_ i: Int) {
        guard stops.indices.contains(i) else { return }
        switch stops[i].id {
        case "back":
            Haptics.light()
            close()
            goBack()
        case "download":
            close()
            runDownload()
        case "share":
            Haptics.light()
            close()
            onShare?()
        case "remote":
            Haptics.light()
            close()
            onRemote?()
        case "restart":
            Haptics.light()
            close()
            onRestart?()
        default:
            Haptics.light()
            close()
        }
    }

    /// 返回上一页（设置里的预览：只说一声）
    private func goBack() {
        if let demo { demo("back") } else { dismiss() }
    }

    /// 「下载」：还没下就开始下（开不了说一声）；下载中 / 暂停了 / 下好了弹系统的选项（设置里的预览：只说一声）
    private func runDownload() {
        if let demo {
            demo("download")
            return
        }
        if let it = Precache.shared.item(path: video.path), it.isFull {
            downloadOptions = true
        } else {
            alert = DetailDownloadStarter.start(video: video, title: title, runtime: runtime)
        }
    }

    @ViewBuilder
    private var downloadOptionButtons: some View {
        if let it = Precache.shared.item(path: video.path), it.isFull {
            switch it.phase {
            case .done:
                Button(L("删除下载"), role: .destructive) { Precache.shared.delete(path: video.path) }
            case .downloading, .queued, .preparing:
                Button(L("暂停下载")) { Precache.shared.pause(path: video.path) }
                Button(L("取消下载"), role: .destructive) { Precache.shared.delete(path: video.path) }
            case .paused, .failed, .noSpace:
                if Precache.shared.canResume(video.path) {
                    Button(L("继续下载")) { Precache.shared.resume(path: video.path) }
                }
                Button(L("取消下载"), role: .destructive) { Precache.shared.delete(path: video.path) }
            }
        }
        Button(L("取消"), role: .cancel) {}
    }

    /// 点空白处收起：透明的一层（用户要求不压暗，后面的页面只轻微模糊）
    private var scrim: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { toggle() }
            .transition(.opacity)
            .accessibilityHidden(true)
    }
}

// MARK: - 智能添加按钮：账户页「界面」里的开关和预览

/// 智能添加按钮的开关（账户页「界面」；默认关）。iPhone Duo 折起（侧边一列）时不看它，一直用「+」
enum SmartAddButton {
    static let key = "cuven_smart_add_button"
}

/// 账户页「界面」里的预览：一小块详情页（背景、片名、「播放」和「+」）。「+」就是详情页那一颗（DetailArcMenuLayer 的演示模式）：
/// 点开、拖、轻点某一档都一样，只是选了「返回」「下载」不真的做，在左上角说一声在详情页会做什么
struct SmartAddPreview: View {
    @State private var anchor = DetailArcAnchor()
    @State private var open = false
    @State private var note: String?
    @State private var noteTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let sample = Video(name: "预览", path: "cuven-preview/smart-add")

    var body: some View {
        ZStack(alignment: .topLeading) {
            backdrop
            VStack(alignment: .leading, spacing: 10) {
                Spacer(minLength: 0)
                // 片名、一行信息（只是个样子）
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 132, height: 20)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color.white.opacity(0.3))
                    .frame(width: 96, height: 8)
                HStack(spacing: 12) {
                    Button {} label: {
                        Label(L("播放"), systemImage: "play.fill")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.dsPlay)
                    .allowsHitTesting(false)
                    // 「+」那一格：和详情页一样只占位、记下框，「+」由上面那一层画（预览里滚动时一直跟着，不冻住）
                    Color.clear
                        .frame(width: 48, height: 48)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { r in
                            if anchor.rect != r { anchor.rect = r }
                        }
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { x in
                    if anchor.leading != x { anchor.leading = x }
                }
                .padding(.top, 6)
            }
            .padding(20)
            .accessibilityHidden(true)
            // 展开时后面轻微模糊（和详情页一样）
            .blur(radius: open ? 7 : 0)
            .animation(DSMotion.adapt(.smooth(duration: 0.4), reduce: reduceMotion), value: open)
            Text(note ?? L("轻点「+」试一试"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.white.opacity(note == nil ? 0.6 : 0.95))
                .contentTransition(.opacity)
                .animation(.snappy(duration: 0.25), value: note)
                .padding(.top, 16)
                .padding(.leading, 20)
                .opacity(open ? 0 : 1)
                .accessibilityHidden(true)
        }
        .frame(height: 220)
        .frame(maxWidth: .infinity)
        .clipped()
        .overlay {
            DetailArcMenuLayer(video: Self.sample, title: "预览", runtime: nil, tmdbID: nil, alert: .constant(nil),
                               open: $open, anchor: anchor, demo: { show($0) })
        }
        .onDisappear { noteTask?.cancel() }
    }

    /// 像一部片子的头图：暖色、右上角一团柔光
    private var backdrop: some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: [Color(red: 0.44, green: 0.35, blue: 0.28), Color(red: 0.13, green: 0.10, blue: 0.09)],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            Circle()
                .fill(Color(red: 0.98, green: 0.80, blue: 0.60).opacity(0.35))
                .frame(width: 180, height: 180)
                .blur(radius: 50)
                .offset(x: 50, y: -70)
        }
        .accessibilityHidden(true)
    }

    /// 选了某一档：左上角说一声在详情页会做什么（两秒后回到「轻点「+」试一试」），旁白也念
    private func show(_ id: String) {
        let text: String
        switch id {
        case "back": text = L("在详情页会返回上一页")
        case "download": text = L("在详情页会开始下载这部影片")
        default: return
        }
        noteTask?.cancel()
        note = text
        UIAccessibility.post(notification: .announcement, argument: text)
        noteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            note = nil
        }
    }
}

/// 胶囊上方一档的名字：没选中的白色半透明；选中的是 HDR 的白（和滑块头同一块，按字形裁出来），
/// 刚选中时字的周围亮起一圈光、再暗回去（呼吸一下，0.85 秒）；「减弱动态效果」时只换颜色、不呼吸
private struct ArcStopLabel: View {
    let title: String
    let selected: Bool
    let reduceMotion: Bool
    @State private var pulse = 0

    var body: some View {
        let font = Font.subheadline.weight(.bold)
        Text(title)
            .font(font)
            .foregroundStyle(Color.white.opacity(selected ? 0 : 0.55))
            .overlay {
                if selected {
                    ArcKnobFill()
                        .mask { Text(title).font(font) }
                        .transition(.opacity)
                }
            }
            .fixedSize()
            .scaleEffect(selected ? 1.08 : 1)
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
            .phaseAnimator([0.0, 1.0, 0.0], trigger: pulse) { content, phase in
                content.shadow(color: Color.white.opacity(0.9 * phase), radius: 12 * phase)
            } animation: { _ in
                .easeInOut(duration: 0.42)
            }
            .animation(.snappy(duration: 0.25), value: selected)
            .onAppear { if selected && !reduceMotion { pulse += 1 } }
            .onChange(of: selected) { _, on in if on && !reduceMotion { pulse += 1 } }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 滑块头的底：HDR 的白（用户要求「选中项强调色为 HDR 高亮」）。能显示 HDR 的屏上是一小块 16 位浮点、扩展线性 Display P3 的白，
/// 亮度是 SDR 白的 2.4 倍，Image 允许高动态范围才亮得出来（和字标的 HDR 同一套：LogoHDR）；屏幕余量不够时系统自己压回去。
/// 不能显示 HDR 的屏上就是普通的白
private struct ArcKnobFill: View {
    var body: some View {
        if let hdr = ArcHDRWhite.image {
            Image(uiImage: hdr)
                .resizable()
                .allowedDynamicRange(.high)
        } else {
            Color.white
        }
    }
}

@MainActor
private enum ArcHDRWhite {
    /// 线性光里是 SDR 白的几倍
    static let peak: Float = 2.4
    private static var made = false
    private static var cached: UIImage?

    /// 第一次要画时做一次（之后一直用这一张；不能显示 HDR 的屏上是 nil）
    static var image: UIImage? {
        if !made {
            cached = make()
            made = true
        }
        return cached
    }

    private static func make() -> UIImage? {
        LogoHDR.prepare()
        guard LogoHDR.enabled, let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
        let side = 8
        let v = LogoHDR.halfBits(peak), one = LogoHDR.halfBits(1)
        var px = [UInt16](repeating: 0, count: side * side * 4)
        for i in 0..<(side * side) {
            px[i * 4] = v
            px[i * 4 + 1] = v
            px[i * 4 + 2] = v
            px[i * 4 + 3] = one
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let data = px.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(width: side, height: side, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: side * 8, space: space,
                               bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct ArcPlusGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        return p
    }
}

/// 系统返回钮藏起来以后，边缘右滑返回会跟着失灵：所在的导航栈里把它接回来（栈里不止一页才让它开始）
struct SwipeBackEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ vc: Probe, context: Context) {}

    final class Probe: UIViewController, UIGestureRecognizerDelegate {
        /// 系统原来的那个：离开这一页就还回去（不然回到根页面再右滑会卡住）
        private weak var original: UIGestureRecognizerDelegate?

        override func loadView() {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.accessibilityElementsHidden = true
            view = v
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let nav = navigationController, let pop = nav.interactivePopGestureRecognizer else { return }
            if pop.delegate !== self { original = pop.delegate }
            pop.isEnabled = true
            pop.delegate = self
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if let pop = navigationController?.interactivePopGestureRecognizer, pop.delegate === self {
                pop.delegate = original
            }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1
        }
    }
}
