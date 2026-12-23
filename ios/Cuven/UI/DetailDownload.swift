import SwiftUI

// MARK: - 详情页的「下载」
//
// 别的 iPhone、iPad 上在导航栏右上角；iPhone Duo 侧边一列的形态里是「+」展开的滑块上的一档（DetailArcMenu.swift）。
// · 下载（用户要求「下载指的是预先缓存 100%」：Precache.download）：整部缓存到本机，在 App 里放（离线也行）。
//   ↓ → 一圈进度 + 停止方块（下载中，点开是「暂停 / 取消」）→ 一圈进度 + ↓（暂停了、断了，点开是「继续 / 取消」）→ ✓（点开是「删除下载」）；
//   不能下载的片源（片库里不是 MKV 的、外接的光盘：Precache.offersDownload）没有这颗钮；片库里换了文件的，下载的那一份跟过来（Precache.relink）；
// · 外接影片一样。外接剧集一集一集下：在分集卡的菜单里（EpisodeDownloadItems）；整季的在季菜单里（SeasonDownloadItems），一集接一集地下；
// · 以前还有一颗「分享」（发一条 cuven://movie/<TMDB 编号> 的链接）：用户要求移除。别人发来的这种链接照样打得开（DeepLink）。

struct DetailDownloadButton: View {
    let video: Video
    let title: String
    let runtime: Int?
    @Binding var alert: PrecacheAlert?
    /// 「删除下载」先问一句（删了要重新下载整部）
    @State private var confirmDelete = false

    var body: some View {
        // 下完的触感在「播放」那一行（PrecachePlayRow）给：这一部有缓存时那一行一直在，这里不再给一次
        content
            .confirmationDialog(L("删除下载？"), isPresented: $confirmDelete, titleVisibility: .visible) {
                Button(L("删除下载"), role: .destructive) { Precache.shared.delete(path: video.path) }
                Button(L("取消"), role: .cancel) {}
            } message: {
                Text(L("这部影片会从这台 \(DetailDownloadStarter.deviceName) 上移除。之后可以再次下载。"))
            }
    }

    @ViewBuilder private var content: some View {
        let it = Precache.shared.item(path: video.path)
        // 只在预先缓存（不是整部）的，也当还没下载：按了升级成整部
        if let it, it.isFull {
            switch it.phase {
            case .done:
                Menu {
                    if it.path == video.path {
                        deleteButton
                    } else {
                        // 有网时放的是片库里现在的那一份（照样用流量），说一声
                        Section(L("下载的是另一个版本，没有网络时播放。")) { deleteButton }
                    }
                } label: {
                    Image(systemName: "checkmark")
                }
                .accessibilityLabel(L("已下载"))
                .accessibilityIdentifier("detail-download")
            case .downloading, .queued, .preparing:
                Menu {
                    Button(L("暂停下载"), systemImage: "pause") { Precache.shared.pause(path: video.path) }
                    Button(L("取消下载"), systemImage: "xmark", role: .destructive) { Precache.shared.delete(path: video.path) }
                } label: {
                    DownloadRing(progress: it.progress, running: true)
                }
                .accessibilityLabel(L("正在下载"))
                .accessibilityValue("\(Int((it.progress * 100).rounded()))%")
                .accessibilityIdentifier("detail-download")
            case .paused, .failed, .noSpace:
                Menu {
                    if it.refused == true {
                        Section(ExternalError.noDownload.message) { againButtons }
                    } else {
                        againButtons
                    }
                } label: {
                    DownloadRing(progress: it.progress, running: false)
                }
                .accessibilityLabel(it.phase == .noSpace ? L("储存空间不足，下载已暂停") : (it.phase == .failed ? L("下载未完成") : L("下载已暂停")))
                .accessibilityValue("\(Int((it.progress * 100).rounded()))%")
                .accessibilityIdentifier("detail-download")
            }
        } else {
            Button {
                alert = DetailDownloadStarter.start(video: video, title: title, runtime: runtime)
            } label: {
                Image(systemName: "arrow.down")
            }
            .accessibilityLabel(L("下载"))
            .accessibilityHint(L("下载整部影片，没有网络时也能看"))
            .accessibilityIdentifier("detail-download")
        }
    }

    @ViewBuilder private var againButtons: some View {
        if Precache.shared.canResume(video.path) {
            Button(L("继续下载"), systemImage: "arrow.down") { Precache.shared.resume(path: video.path) }
        }
        Button(L("取消下载"), systemImage: "xmark", role: .destructive) { Precache.shared.delete(path: video.path) }
    }

    private var deleteButton: some View {
        Button(L("删除下载"), systemImage: "trash", role: .destructive) { confirmDelete = true }
    }
}

/// 开始下载：开不了就回一个提示
enum DetailDownloadStarter {
    /// 提示里的设备名：iPad 上写「iPad」，别的写「iPhone」（「设置」里那一项就叫「iPhone 储存空间」「iPad 储存空间」）
    @MainActor static var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    @MainActor
    static func start(video: Video, title: String, runtime: Int?) -> PrecacheAlert? {
        alert(Precache.shared.download(path: video.path, name: video.name, title: title, size: video.size, runtime: runtime), episode: false)
    }

    /// 外接剧集的一集。series：是哪一季的（路径）
    @MainActor
    static func start(_ f: EpisodeFile, of series: String, title: String, runtime: Int?) -> PrecacheAlert? {
        alert(Precache.shared.download(path: f.path, name: f.name, title: title, size: f.size, runtime: runtime, series: series, episode: f), episode: true)
    }

    @MainActor
    private static func alert(_ r: Precache.StartResult, episode: Bool) -> PrecacheAlert? {
        switch r {
        case .started:
            Haptics.light()
            return nil
        case .noSpace(let needed):
            Haptics.error()
            let gb = max(1, Int((Double(needed) / 1_000_000_000).rounded(.up)))
            return PrecacheAlert(title: L("储存空间不足"),
                                 message: episode ? L("下载这一集至少需要 \(gb) GB 可用空间。可前往「设置」>「通用」>「\(deviceName) 储存空间」清理后再试。")
                                    : L("下载这部影片至少需要 \(gb) GB 可用空间。可前往「设置」>「通用」>「\(deviceName) 储存空间」清理后再试。"))
        case .unavailable:
            return PrecacheAlert(title: L("无法下载"),
                                 message: episode ? L("这一集不支持下载，可以在线播放。")
                                    : DemoData.enabled ? L("演示模式下无法下载影片。") : L("这部影片不支持下载，可以在线播放。"))
        }
    }
}

// MARK: - 一集的下载（外接剧集）

/// 分集卡的菜单里那几项（「•••」和长按共用）。单独一个视图（卡顿）：下载有了变化只有它重算，卡不动
struct EpisodeDownloadItems: View {
    let file: EpisodeFile
    /// 是哪一季的（路径）
    let series: String
    /// 「剧名 · 第 1 集」
    let title: String
    let runtime: Int?
    @Binding var alert: PrecacheAlert?
    @Binding var confirmDelete: Bool

    var body: some View {
        if let it = Precache.shared.item(path: file.path), it.isFull {
            switch it.phase {
            case .done:
                Button(L("删除下载"), systemImage: "trash", role: .destructive) { confirmDelete = true }
            case .downloading, .queued, .preparing:
                Button(L("暂停下载"), systemImage: "pause") { Precache.shared.pause(path: file.path) }
                Button(L("取消下载"), systemImage: "xmark", role: .destructive) { Precache.shared.delete(path: file.path) }
            case .paused, .failed, .noSpace:
                if Precache.shared.canResume(file.path) {
                    Button(L("继续下载"), systemImage: "arrow.down") { Precache.shared.resume(path: file.path) }
                }
                Button(L("取消下载"), systemImage: "xmark", role: .destructive) { Precache.shared.delete(path: file.path) }
            }
        } else if Precache.shared.offersDownload(file.path) {
            Button(L("下载"), systemImage: "arrow.down") {
                alert = DetailDownloadStarter.start(file, of: series, title: title, runtime: runtime)
            }
        }
    }
}

/// 季菜单里的「下载这一季」：看过的、下好的不算。单独一个视图（卡顿）：下载有了变化只有它重算
struct SeasonDownloadItems: View {
    @Environment(AppModel.self) private var model
    let files: [EpisodeFile]
    /// 是哪一季的（路径）
    let series: String
    @Binding var asking: SeasonDownload?

    var body: some View {
        let pre = Precache.shared
        let busy = files.filter { f in pre.item(path: f.path).map { $0.isFull && $0.phase != .done } ?? false }
        let left = files.filter { f in
            pre.offersDownload(f.path) && pre.item(path: f.path)?.isFull != true && (model.playback.mark(f, of: series)?.fraction ?? 0) < 0.9
        }
        if !left.isEmpty || !busy.isEmpty {
            Section {
                if !left.isEmpty {
                    Button(L("下载这一季"), systemImage: "arrow.down") { asking = SeasonDownload(files: left) }
                }
                if !busy.isEmpty {
                    Button(L("取消这一季的下载"), systemImage: "xmark", role: .destructive) { for f in busy { pre.delete(path: f.path) } }
                }
            }
        }
    }
}

/// 要一起下的那几集
struct SeasonDownload: Identifiable {
    let files: [EpisodeFile]
    var id: String { files.first?.path ?? "" }

    /// 大约多大（GB）；有一集不知道多大就不说
    var gigabytes: Int? {
        let all = files.map { $0.size ?? 0 }
        guard !all.contains(where: { $0 <= 0 }) else { return nil }
        return max(1, Int((Double(all.reduce(0, +)) / 1_000_000_000).rounded(.up)))
    }
}

/// 「下载这一季」先问一句要占多少；放不下全部的说下到哪一集
struct SeasonDownloadQuestion: ViewModifier {
    let series: Series
    /// 「剧名」；「第 1 季」
    let show: String, season: String
    @Binding var asking: SeasonDownload?
    @State private var alert: PrecacheAlert?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(L("下载这一季？"), isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible, presenting: asking) { s in
                Button(L("下载")) { start(s) }
                Button(L("取消"), role: .cancel) {}
            } message: { s in
                Text(s.gigabytes.map { L("还没看的几集会一集接一集下载，大约需要 \($0) GB。") } ?? L("还没看的几集会一集接一集下载。"))
            }
            .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }), presenting: alert) { _ in
                Button(L("好"), role: .cancel) {}
            } message: { a in
                Text(a.message)
            }
    }

    private func start(_ s: SeasonDownload) {
        let r = Precache.shared.download(season: s.files, of: series.path, name: show + " · " + season, title: { show + " · " + SeriesDetailView.badge($0) })
        guard let no = r.lacking else { return Haptics.light() }
        Haptics.error()
        let clean = L("可前往「设置」>「通用」>「\(DetailDownloadStarter.deviceName) 储存空间」清理后再试。")
        alert = PrecacheAlert(title: L("储存空间不足"), message: (r.started == 0 ? L("放不下这一季。") : L("只下载放得下的，到\(SeriesDetailView.badge(no.file))之前为止。")) + clean)
    }
}

/// 那几项用的两个提示：开不了时说一声；「删除下载」先问一句
struct EpisodeDownloadQuestions: ViewModifier {
    let path: String
    @Binding var alert: PrecacheAlert?
    @Binding var confirmDelete: Bool

    func body(content: Content) -> some View {
        content
            .background { DownloadRefusal(path: path, alert: $alert) }
            .confirmationDialog(L("删除下载？"), isPresented: $confirmDelete, titleVisibility: .visible) {
                Button(L("删除下载"), role: .destructive) { Precache.shared.delete(path: path) }
                Button(L("取消"), role: .cancel) {}
            } message: {
                Text(L("这一集会从这台 \(DetailDownloadStarter.deviceName) 上移除。之后可以再次下载。"))
            }
            .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }), presenting: alert) { _ in
                Button(L("好"), role: .cancel) {}
            } message: { a in
                Text(a.message)
            }
    }
}

/// 点了下载，那台服务器说不许：弹一句。单独一小块看着（卡顿）：下载进度一变只有它重算
struct DownloadRefusal: View {
    let path: String
    @Binding var alert: PrecacheAlert?

    var body: some View {
        let refused = ExternalPath.isExternal(path) && Precache.shared.item(path: path)?.refused == true
        Color.clear
            .onChange(of: refused) { _, on in
                if on { alert = PrecacheAlert(title: L("无法下载"), message: ExternalError.noDownload.message) }
            }
            .accessibilityHidden(true)
    }
}

/// 下载钮上的那一圈：灰圈 + 白色进度，中间停止方块（下载中）或 ↓（暂停了）
struct DownloadRing: View {
    let progress: Double
    let running: Bool

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.25), lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, progress)))
                .stroke(Color.primary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if running {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.primary)
                    .frame(width: 6, height: 6)
            } else {
                Image(systemName: "arrow.down")
                    .font(.system(size: 9, weight: .bold))
            }
        }
        .frame(width: 20, height: 20)
        .animation(.easeInOut(duration: 0.4), value: progress)
    }
}

// MARK: - 片库里没有了的下载
//
// 下载的那个文件从片库里删掉了（外接的：服务器移除了、服务器上没有了），哪一页上都找不到它（Precache.orphans）：几十 GB 以前看不到也删不掉。
// 账户页「缓存」下面一部一行，样子和「缓存」那一行一样（AccountUsage.swift 的 cacheRow）；下完了的在这里放。没有就什么都不画

struct GoneDownloads: View {
    /// 「删除」先问一句（删了就再也下不到了）
    @State private var asking: Precache.Item?
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Precache.shared.orphans) { it in
                row(it)
                    .padding(.top, 12)
            }
        }
        .confirmationDialog(L("删除下载？"), isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { it in
            Button(L("删除下载"), role: .destructive) { Precache.shared.delete(path: it.path) }
            Button(L("取消"), role: .cancel) {}
        } message: { it in
            Text(L("《\(Self.title(it))》的这个版本已从片库移除，删除后不能再次下载。"))
        }
    }

    private static func title(_ it: Precache.Item) -> String { it.title ?? FileName.title(it.name) }

    private func row(_ it: Precache.Item) -> some View {
        // 辅助功能大字号：「播放」「删除」挪到字下面
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(it))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                Text(L("已从片库移除 · \(Format.size(it.bytes))"))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(DSInk.tertiary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if it.isWhole { pill(L("播放")) { play(it) } }
                pill(L("删除")) { asking = it }
                    .accessibilityLabel(L("删除下载"))
            }
        }
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(minHeight: 30)
                .glassEffect(.regular.interactive(), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func play(_ it: Precache.Item) {
        // 下载时记的名字是「剧名 · 第 1 集」：是哪一集放到副标题里（没写集号的是日期、它自己的名字）
        var title = Self.title(it)
        let sub = it.series == nil ? nil : EpisodeFile(ep: it.episode, path: it.path, name: it.name, last: it.last, label: it.label).text
        for s in [sub, sub.map { L10n.t($0) }].compactMap({ $0 }) where title.hasSuffix(" · " + s) { title = String(title.dropLast(s.count + 3)) }
        PlayerCoordinator.shared.play(PlayRequest(path: it.path, name: it.name, title: title, subtitle: sub, seriesPath: it.series, episode: it.episode), model: model)
    }
}

// MARK: - 下载角标（用户给的两张图：下载中一圈进度、下好了一颗灰底黑箭头的圆）
//
// 主页的海报封面右上角、详情页那一行信息的右端：这一部在下载（整部）时是一圈进度（暗圈 + 白色的一段，刚开始是一个白点），
// 下好了是一颗浅灰的圆、里面一个黑色的 ↓；暂停了 / 断了是那一圈淡一点。没有下载（或者只是弱网时的预先缓存）就什么都不画

struct DownloadBadge: View {
    let path: String
    var size: CGFloat = 22
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let it = Precache.shared.item(path: path)
        let full = it?.isFull == true
        // 外面一层一直在（空的时候不占地方）：动画挂在它上面，里面那颗冒出来 / 收回去才有人带
        ZStack {
            if let it, full {
                Group {
                    if it.phase == .done {
                        Image(systemName: "arrow.down")
                            .font(.system(size: size * 0.5, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: size, height: size)
                            .background(Circle().fill(Color(white: 0.72)))
                    } else {
                        let p = max(0.001, min(1, it.progress))
                        let running = it.phase == .downloading || it.phase == .queued || it.phase == .preparing
                        ZStack {
                            Circle().fill(Color.black.opacity(0.45))
                            Circle().stroke(Color.white.opacity(0.22), lineWidth: size * 0.14)
                            // 刚开始那一点也看得见：圆头的线，进度为 0 时就是一个白点
                            Circle()
                                .trim(from: 0, to: p)
                                .stroke(Color.white, style: StrokeStyle(lineWidth: size * 0.14, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .padding(size * 0.07)
                        .frame(width: size, height: size)
                        .opacity(running ? 1 : 0.6)
                        .animation(.easeInOut(duration: 0.4), value: p)
                    }
                }
                .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                // 「减弱动态效果」时只淡入淡出、不缩放（F59）
                .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .scale(scale: 0.8)))
                .accessibilityHidden(true)
            }
        }
        // 角标冒出来 / 收回去、那一圈换成下好了的那一颗，都带过渡。以前只写了 transition、没有动画带它：
        // 按下「下载」角标是直接跳出来的，下完那一下也是直接换
        .animation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion), value: full)
        .animation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion), value: it?.phase == Precache.Phase.done)
    }
}

extension View {
    /// 卡的右上角压一颗下载角标（这一部没在下载、没下好就什么都没有）
    func downloadBadge(_ path: String?, inset: CGFloat = 8, size: CGFloat = 22) -> some View {
        overlay(alignment: .topTrailing) {
            if let path {
                DownloadBadge(path: path, size: size)
                    .padding(inset)
                    .allowsHitTesting(false)
            }
        }
    }
}
