import Metal
import SwiftUI
import UIKit

// MARK: - 详情页（电影 / 剧集同一页）：按 Apple HIG 收拾成 Apple TV 的样子（规则编号见 docs/ios-design.md）
//
// 头部：全幅画面（竖拿用 Apple TV 的竖版全屏图，横拿 16:9：S15），往下渐暗（F34），字压在左下（F1、F2）：
// 字标（没有字标就是 Large Title 的片名）→ 一行信息「类型 · 年份 · 片长 · ★评分」（F18）→
// 一颗白色「播放」+ 有进度时一颗「…」系统菜单（从头播放：S17、C11、C15、C35、C45；片库里的不再有站外操作，自己服务器上的多一项「分享」）。
// 下面照用户给的参考图（Apple「游戏」App 的详情页，DetailInfo.swift）：整页染上画面的颜色，一组一行粗体标题 + 一张半透明大圆角卡——
// 简介（几行 + 导演）→ 分集（剧集）→ 预告片（有才有）→ 演员（圆形照片：T21）→ 影片详细信息（上映时间、时长、流量能效、推荐等级）
// → 更多同类型的几部；往上滚过头部，顶上钉住一条：海报、片名、「播放」。
// 不放玻璃卡、印章、法务行、剧照「第 N 幕」、分隔线（F38、F80、F84）；导航栏不垫底、不压自制的渐暗，
// 系统的滚动边缘效果就够（C17、C27）；头部滚走了片名才出现在导航栏里（C12）。
// 展开的 Duo 是同一套设计长大：边距、卡宽、字号都从 DSMetrics 来（S1、D2、I11）。

// MARK: - 电影

/// 详情页右上角的「下载」「分享」，和 iPhone Duo「侧边一列」时换上的弧形菜单（单独一个修饰器：MovieDetailView 的链太长，编译器会算不过来）
private struct MovieDetailChrome: ViewModifier {
    let video: Video
    let title: String
    let runtime: Int?
    let tmdbID: Int?
    /// 用「+」：iPhone Duo「侧边一列」，或者账户页「界面」里打开了智能添加按钮（SmartAddButton）。导航栏收起，返回、下载收进「+」
    let arc: Bool
    @Binding var alert: PrecacheAlert?
    /// 弧形菜单的「+」摆在哪（那一行操作里「…」原来那一格）、「从头播放」（有进度才有）
    let anchor: DetailArcAnchor
    let onRestart: (() -> Void)?
    /// 「分享」（自己服务器上的才有）
    let onShare: (() -> Void)?
    /// 「在其他设备上播放」（有别的设备能放才有）
    let onRemote: (() -> Void)?
    let sharing: ExternalSharing
    /// 弧形菜单开着：后面的页面轻微模糊、往后退一点（用户要求「展开时轻微模糊和景深下方背景和元素，类似 Vision Pro」）
    @State private var arcOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            // 景深：整页模糊一点（用户后来要求不往后退、不压暗：只留模糊）；「+」展开的那一层在上面，清清楚楚
            .blur(radius: arcOpen ? 7 : 0)
            .animation(DSMotion.adapt(.smooth(duration: 0.4), reduce: reduceMotion), value: arcOpen)
            .toolbar {
                // 「分享」用户要求移除：只剩「下载」（不能下载的片源没有）
                if !arc, Precache.shared.offersDownload(video.path) {
                    ToolbarItem(placement: .topBarTrailing) {
                        DetailDownloadButton(video: video, title: title, runtime: runtime, alert: $alert)
                    }
                }
            }
            .navigationBarBackButtonHidden(arc)
            .toolbar(arc ? .hidden : .automatic, for: .navigationBar)
            .overlay {
                if arc {
                    DetailArcMenuLayer(video: video, title: title, runtime: runtime, tmdbID: tmdbID, alert: $alert,
                                       open: $arcOpen, anchor: anchor, onRestart: onRestart, onShare: onShare, onRemote: onRemote, sharing: sharing.busy)
                }
            }
            // 菜单开着时把 Duo 转成、展开成不用「+」的形态：菜单那一层没了，以前没人把它收起来，整页一直是糊的
            .onChange(of: arc) { _, on in if !on { folded() } }
            // 两边都用「+」（折起 ↔ 展开横拿，别的机型转屏）：胶囊还照旧窗口摆着，也收起来
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in if arcOpen { folded() } }
            .modifier(ExternalSharingModifier(sharing: sharing))
    }

    /// 窗口变了：菜单直接收好，「+」马上跟到新的位置（平时收起要等 0.45 秒的动画）
    private func folded() {
        arcOpen = false
        anchor.frozen = false
    }
}

/// 「+」占的那一格、这一行的左边挪了地方。菜单展开着时不跟着挪（frozen），先记着，收起来那一下补上：
/// 以前直接丢掉，展开着时窗口变了，「+」收起后还留在旧坐标上，要滚动一下才归位
extension DetailArcAnchor {
    func place(_ r: CGRect) {
        guard !frozen else { held.rect = r; return }
        // 卡顿：这一格整个滚出屏幕顶上以后（在看演员、相关影片）不再每帧写，弧形菜单那一层不跟着整页滚动每帧重算；
        // 滚出去的那一下照写（「+」跟着藏起来），滚回来一露头就接着写
        if r.maxY < 0, rect.maxY < 0, r.size == rect.size { return }
        rect = r
    }

    func place(leading x: CGFloat) {
        guard !frozen else { held.leading = x; return }
        if leading != x { leading = x }
    }

    func catchUp() {
        if let r = held.rect { rect = r }
        if let x = held.leading { leading = x }
        held = (nil, nil)
    }
}

struct MovieDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.duoColumn) private var column
    /// 智能添加按钮（账户页「界面」里打开）：别的机型也用「+」；iPhone Duo 折起时一直用
    @AppStorage(SmartAddButton.key) private var smartAdd = false
    private var arc: Bool { column || smartAdd }
    /// 换了一部、断网以后又连上了：画面和预告片重问一次（画面定下来的不换）
    private var askKey: String { "\(given.path)@\(NetworkAuto.shared.reconnectCount)" }
    /// 点进来的那张卡。这一部是什么（片名、画面、简介）看它；放哪一份文件看 video：
    /// 同一部片可能有几个版本，片库里和用户自己的几台服务器上都有（用户要求 2026-12-23「emby和其他库智能处理合并到影片库」）
    private let given: Video
    /// 人挑的那一份；没挑过时是最近看到一半的那一份
    @State private var picked: Video?
    /// 人是什么时候在版本菜单里挑的
    @State private var pickedAt: Date?
    private var video: Video { picked ?? model.video(path: given.path) ?? given }
    @State private var full: Meta?
    /// Apple TV 上对上的那一部：有就用它的无字背景、竖版全屏图、字标和预告片（对不上就是 TMDB 的）
    @State private var atv: AtvLookup?
    @State private var trailers: [Trailer] = []
    /// 问过 Apple TV 了；用户服务器上的预告片、花絮（ExternalMore）
    @State private var trailersAsked = false
    @State private var bonus: [Trailer] = []
    /// 片库里凑不满时，用户服务器上同类的几部
    @State private var alike: [HomeEntry] = []
    /// 头部的画面和字标：定下来就不再换（DetailArt）
    @State private var art: DetailArt?
    /// 预先缓存、下载开不了（空间不够、演示数据）时说一声
    @State private var precacheAlert: PrecacheAlert?
    /// 「侧边一列」时弧形菜单的「+」顶替「…」：那一格在屏幕上的框（DetailArcAnchor）
    @State private var arcAnchor = DetailArcAnchor()
    /// 这一部有没有进度（卡顿）：由 DetailResumeWatch 那一小块读播放进度、只在有 / 没有翻转时写进来。
    /// 以前在 body 里直接读 playback：放片时进度每 5 秒写一次（画中画、Duo 半折、播放器盖在详情页上），整页跟着重算。
    /// nil 是第一帧还没写进来：这一帧照旧直接读一次，不先闪一下「播放」再换成「继续播放」
    @State private var hasResume: Bool?
    /// 自己服务器上的这一部分享给朋友（ExternalShareViews.swift）
    @State private var sharing = ExternalSharing()

    init(video: Video) { given = video }

    var body: some View {
        let meta = full ?? model.meta(given)
        // C89：「播放」自己接着上次的地方放，不问；从头看放进「…」菜单
        let resume = hasResume ?? (model.playback.resumePosition(video.path) != nil)

        DetailScaffold(
            title: model.title(given),
            art: art,
            metaLine: metaLine(meta),
            playTitle: resume ? L("继续播放") : L("播放"),
            playID: "detail-play",
            onPlay: { play(meta) },
            onRestart: restartAction(meta, resume: resume),
            onShare: shareAction(meta),
            onRemote: remoteAction(meta),
            sharing: sharing.busy,
            watchInvite: inviteAction(meta),
            watchKey: given.path,
            genres: meta?.genres ?? [],
            overview: meta?.overview,
            director: meta?.director,
            stats: stats(meta),
            related: related(meta),
            thumb: TMDBImage.url(meta?.poster ?? meta?.posterClean, "w185"),
            cast: meta?.cast ?? [],
            trailers: DetailText.trailers(trailers, asked: trailersAsked, bonus),
            trailerArt: trailerArt(meta),
            // 认出了是哪一部的等 TMDB 的剧照，不先出服务器的又换掉
            stills: DetailText.stills(full ?? (ExternalShelf.known(meta?.id) == nil ? meta : nil)),
            // 交一个闭包、到「播放」那一格里才算（卡顿）：这里不再读 Precache，下载进度一变不再整页重算
            precache: DetailPrecacheSource(make: { precacheState(meta) }),
            downloadPath: video.path,
            versions: versionMenu,
            arcAnchor: arc ? arcAnchor : nil,
            onReachRelated: { await findAlike() }
        ) { _ in
            EmptyView()
        }
        // 「下载」「分享」：别的 iPhone、iPad 在右上角。iPhone Duo「侧边一列」的形态里系统把返回、下载、分享竖着排进那一列，
        // 下载 / 分享那一组压到了底下的导航胶囊上（用户截图）：这时导航栏整个收起，换成一颗展开成弧形菜单的「+」（DetailArcMenuLayer）
        .modifier(MovieDetailChrome(video: video, title: model.title(given), runtime: meta?.runtime, tmdbID: meta?.id, arc: arc,
                                    alert: $precacheAlert, anchor: arcAnchor, onRestart: restartAction(meta, resume: resume),
                                    onShare: shareAction(meta), onRemote: remoteAction(meta), sharing: sharing))
        .environment(\.detailMakers, ExternalStore.shared.makers(of: video.path))
        .background { DetailResumeWatch(path: video.path, hasResume: $hasResume) }
        .background { DownloadRefusal(path: video.path, alert: $precacheAlert) }
        .alert(precacheAlert?.title ?? "", isPresented: Binding(get: { precacheAlert != nil }, set: { if !$0 { precacheAlert = nil } }),
               presenting: precacheAlert) { _ in
            Button(L("好"), role: .cancel) {}
        } message: { a in
            Text(a.message)
        }

        // 没网时打开的：演员、剧照、预告片都没问到，网回来了自己再问一次（和 RemoteImage 一样看 reconnectCount）——
        // 以前这几段整个不出现，像这部片本来就没有，要退出去再进来。问到过的记在内存里，不再走网络
        .task(id: NetworkAuto.shared.reconnectCount) {
            let m = await model.fullMeta(for: given)
            if !Task.isCancelled { full = m }
        }
        .task(id: given.path) { await gather() }
        // 放着时可能换过一份（网慢、打不开）：回来接着放的是最后看的那一份
        .onReceive(NotificationCenter.default.publisher(for: .cuvenPlayerClosed)) { _ in
            if !DemoData.enabled, !NetworkAuto.shared.offline { followLast() }
        }
        .modifier(ReadyToPlay(path: video.path, name: video.name))
        .listens(to: [given.path, video.path])
        .onChange(of: picked?.path) { Task { await weigh() } }
        // 在线字幕：打开详情页时先让后台去找（不等），点播放时主列表里就有这一条备选
        .task(id: video.path) {
            guard !DemoData.enabled else { return }
            await APIClient.shared.warmSubs(path: video.path)
            // 片子自带的图形字幕（蓝光 PGS）：后台认成文字传上去，所有设备的字幕菜单里都有（PGSText）。用户自己服务器上的，放的时候现认
            if !video.isExternal { PGSText.kick(path: video.path) }
        }
        .task(id: askKey) {
            // 画面和字标只定一次（用户要求：不先出一张、过一会儿又跳成另一张）：
            // 这一部的 Apple TV 这次已经问过 → 全片库的 Apple TV 素材（本地就有）→ 等这一部的 Apple TV 最多 0.8 秒 → TMDB
            if art == nil { art = quickArt() }
            if art == nil {
                let fallback = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    if !Task.isCancelled && art == nil { art = tmdbArt() }
                }
                atv = await model.atv(for: given)
                fallback.cancel()
                if art == nil { art = lookupArt(atv) ?? tmdbArt() }
            } else {
                atv = await model.atv(for: given)
            }
            // 和资料库展映同一份：Apple TV 上的公开预告（订阅才看得了的不要）；atv 已经记在内存里，不再走网络
            let t = await model.trailers(for: given)
            // 网回来重问时，被换下的那一次拿到的是空的，别拿它盖掉
            if !Task.isCancelled { trailers = t }
            if !Task.isCancelled { trailersAsked = true }
        }
        // TMDB 全量结果里才有字标的：原来没有字标（写的是片名）才补上；已经有字标就不换
        .onChange(of: full?.logo) { _, l in
            if let l, !l.isEmpty, art != nil, (art?.logo ?? "").isEmpty { art?.logo = l }
        }
    }

    // MARK: 几个版本

    /// 几份里最近看到一半的是哪一份，就接着放哪一份（以前点进来的这一份自己有进度就不看别的，换过一份的会退回换之前那一秒）。
    /// 人在菜单里挑过的不改，除非挑了以后又看了别的一份
    private func followLast() {
        let all = [given] + model.versions(of: given)
        guard let p = model.playback.lastHalf(among: all.map(\.path).filter { ExternalStore.shared.canPlay($0) }, after: pickedAt), p != video.path else { return }
        picked = p == given.path ? nil : all.first { $0.path == p }
    }

    /// 上次看到一半的是哪一份就接着放哪一份；再去用户的几台服务器上问问有没有这一部，有的并进来当别的版本
    private func gather() async {
        guard !DemoData.enabled else { return }
        if NetworkAuto.shared.offline, let v = ([given] + model.versions(of: given)).first(where: { ExternalStore.shared.playsOffline($0.path) }) {
            // 没有网：放得出来的是下载了的、硬盘上的那一份
            if picked == nil, v.path != given.path { picked = v }
        } else {
            followLast()
        }
        if given.isExternal {
            // 列表里的那份是简要的：取全了，简介、演员、有几个版本才有
            await ExternalStore.shared.open(film: given.path)
            Task { await weigh() }
            let m = await model.fullMeta(for: given)
            if !Task.isCancelled, let m { full = m }
        }
        // 自己拍的、音乐视频：不是哪一部电影，不拿名字去别处找
        guard !ExternalMore.shared.isClip(given.path) else { return }
        let m = model.meta(given)
        await ExternalStore.shared.look(for: ExternalWanted(isMovie: true, tmdb: ExternalShelf.known(m?.id), names: [m?.title, m?.originalTitle, m?.en].compactMap { $0 }, year: model.year(given)))
        // 服务器的列表上有、按编号却说没有的（榜单那样拼出来的库）：换成那台服务器上真有的那一份
        if picked == nil, let p = ExternalStore.shared.real(of: given.path), let v = model.video(path: p) { picked = v }
        let found = await ExternalMore.shared.bonus(of: servers)
        if !Task.isCancelled { bonus = found }
    }

    /// 这一部在用户服务器上的那几份：正在放的那份在前
    private var servers: [String] { ([video] + [given] + model.versions(of: given)).filter(\.isExternal).map(\.path) }

    /// 滚到底了：外接的片子、有类型、片库里凑不满三部的，问它那台服务器一次
    private func findAlike() async {
        guard alike.isEmpty, video.isExternal, (full ?? model.meta(given))?.genreNames?.isEmpty == false, model.related(to: given, limit: 3).count < 3 else { return }
        let l = await ExternalMore.shared.similar(to: video.path)
        if !Task.isCancelled { alike = l }
    }

    /// 「流量能效」要知道文件多大（用户要求 2026-12-23）：用户服务器上的，服务器没写的现在问
    private func weigh() async {
        let v = video
        guard v.isExternal, (v.size ?? 0) <= 0 else { return }
        await ExternalStore.shared.weigh(v.path)
    }

    /// 能挑的版本，两份以上才有。片库自己的只算卡片放的那一份（用户要求：重复的自动隐藏，只展示规格高的），用户服务器上的全列
    private var choices: [Video] {
        guard !ExternalStore.shared.servers.isEmpty || given.isExternal else { return [] }
        let all = model.versions(of: given), own = all.filter { !$0.isExternal }, mine = all.filter(\.isExternal)
        guard !mine.isEmpty else { return [] }
        let best = own.contains { $0.path == video.path } ? video : own.dropFirst().reduce(own.first) { a, b in a.map { AppModel.higherSpec(b, than: $0) ? b : $0 } ?? b }
        return (best.map { [$0] } ?? []) + mine
    }

    private var versionMenu: AnyView? {
        let l = choices
        guard l.count > 1 else { return nil }
        return AnyView(DetailVersionMenu(groups: DetailVersionMenu.groups(l), current: video.path) { p in
            guard let v = l.first(where: { $0.path == p }) else { return }
            Haptics.selection()
            pickedAt = Date()
            withAnimation(.snappy) { picked = v }
        })
    }

    /// 弱网预先缓存（用户要求）：已经在缓存 / 缓存过的 → 「立即播放」+ 圆形进度钮；网络不好或网络速度低于 50% → 「预先画面质量处理」；
    /// 都不是 → nil（平常的「播放」）。外接影片只有「下载」，没有预先缓存：一直是平常的「播放」
    private func precacheState(_ meta: Meta?) -> DetailPrecache? {
        guard !video.isExternal else { return nil }
        let pre = Precache.shared
        let item = pre.item(path: video.path)
        guard item != nil || pre.suggested(name: video.name, size: video.size, runtime: meta?.runtime) else { return nil }
        let path = video.path
        return DetailPrecache(
            mode: item == nil ? .suggest : .active,
            phase: item?.phase,
            progress: item?.progress ?? 0,
            bytes: item?.bytes ?? 0,
            onStart: { startPrecache(meta) },
            onPause: { Precache.shared.pause(path: path) },
            onResume: { Precache.shared.resume(path: path) },
            onDelete: { Precache.shared.delete(path: path) })
    }

    private func startPrecache(_ meta: Meta?) {
        let r = Precache.shared.start(path: video.path, name: video.name, title: model.title(given), size: video.size,
                                      runtime: meta?.runtime, resume: model.playback.resumePosition(video.path))
        switch r {
        case .started:
            Haptics.light()
        case .noSpace(let needed):
            Haptics.error()
            let gb = max(1, Int((Double(needed) / 1_000_000_000).rounded(.up)))
            precacheAlert = PrecacheAlert(title: L("储存空间不足"),
                                          message: L("预先缓存这部影片至少需要 \(gb) GB 可用空间。可前往「设置」>「通用」>「\(DetailDownloadStarter.deviceName) 储存空间」清理后再试。"))
        case .unavailable:
            precacheAlert = PrecacheAlert(title: L("无法预先缓存"), message: L("演示模式下无法缓存影片。"))
        }
    }

    /// 本地马上就有的：这一部的 Apple TV 这次已经问过 → 全片库的 Apple TV 素材；都没有是 nil（再等一下）
    private func quickArt() -> DetailArt? {
        if let hit = model.atvCached(path: given.path) { return lookupArt(hit) ?? tmdbArt() }
        if let a = model.appleArt(given), a.tall != nil || a.background != nil || a.wide != nil {
            return tmdbArt()
        }
        return nil
    }

    /// 这一部的 Apple TV：竖版全屏图、无字背景、字标；缺的项按全片库的 Apple TV 素材、TMDB 补
    private func lookupArt(_ r: AtvLookup?) -> DetailArt? {
        guard let r else { return nil }
        let m = full ?? model.meta(given)
        return DetailArt(wide: r.background ?? model.backgroundArtString(given) ?? m?.backdrop ?? m?.poster,
                         tall: r.imageTall ?? model.tallArtString(given),
                         logo: r.logo ?? model.logoArtString(given) ?? m?.logo)
    }

    /// 全片库的 Apple TV 素材 → TMDB
    private func tmdbArt() -> DetailArt {
        let m = full ?? model.meta(given)
        return DetailArt(wide: model.backgroundArtString(given) ?? m?.backdrop ?? m?.poster,
                         tall: model.tallArtString(given),
                         logo: model.logoArtString(given) ?? m?.logo)
    }

    /// 头部那一行：「科幻 · 2026 · 1 小时 32 分钟 · ★ 7.5」（F84：短、平实）
    private func metaLine(_ m: Meta?) -> String {
        DetailText.line([
            m?.genres?.first,
            model.year(given).map { String($0) },
            Format.runtime(m?.runtime),
            DetailText.rating(m?.rating),
        ])
    }

    /// 「影片详细信息」那几块（用户要求只留四样）：上映时间、时长、流量能效（高 / 中 / 低）、推荐等级（高 / 中 / 低）；
    /// 版式是天气 App 那种方块（DetailStatsGrid）
    private func stats(_ m: Meta?) -> DetailStats {
        var s = DetailStats()
        let day = DetailFacts.day(m?.releaseDate)
        let y = model.year(given)
        if day != nil || y != nil { s.release = DetailStats.Release(date: day, year: y, verb: "上映", season: nil) }
        if let r = m?.runtime, r > 0 { s.runtime = DetailStats.Runtime(minutes: r, perEpisode: false) }
        s.efficiency = DetailFacts.efficiency(bytes: video.size, minutes: m?.runtime)
        if let r = m?.rating, r > 0 { s.rating = r }
        return s
    }

    /// 「更多××电影 ›」：同类型的几部（同的类型越多越靠前，再按评分）；标题点进这一类的全部
    private func related(_ m: Meta?) -> DetailRelated? {
        // raw：服务器给的类型名（点进这一类的全部按它找）；g：给人看的（跟界面语言走）
        guard let raw = m?.genreNames?.first, let g = m?.genres?.first else { return nil }
        var films = model.related(to: given, limit: 3)
        for case .movie(let v) in alike where films.count < 3 {
            let id = ExternalShelf.known(model.meta(v)?.id)
            if v.path == given.path || v.path == video.path || films.contains(where: { $0.path == v.path }) { continue }
            if let id, id == m?.id || films.contains(where: { model.meta($0)?.id == id }) { continue }
            films.append(v)
        }
        let items = films.map { v -> DetailRelatedItem in
            let mm = model.meta(v)
            return DetailRelatedItem(id: v.path, title: model.title(v),
                                     subtitle: DetailText.line([model.year(v).map { String($0) }, mm?.genres?.first, DetailText.rating(mm?.rating)]),
                                     art: TMDBImage.url(mm?.poster ?? mm?.posterClean, "w342"), route: .movie(v))
        }
        guard !items.isEmpty else { return nil }
        return DetailRelated(title: L("更多\(g)电影"), route: .shelf(.genre(raw)), items: items)
    }

    /// 预告片卡的画面（Apple 给了这段预告片自己的画面就不用这个），见 DetailMediaArt.trailerArt
    private func trailerArt(_ m: Meta?) -> [String] {
        let stills = (m?.stills ?? []).compactMap { $0.url ?? $0.thumb }.filter { !$0.isEmpty }
        let wide = AppleImage.sized(atv?.background, width: 1280) ?? model.backgroundArtString(given)
        return DetailMediaArt.trailerArt(wide: wide, stills: stills)
    }

    /// 「从头播放」：只在有进度时出现。先清掉这部的进度，播放器就从头开始
    private func restartAction(_ meta: Meta?, resume: Bool) -> (() -> Void)? {
        guard resume else { return nil }
        let path = video.path
        return {
            model.playback.finish(path)
            play(meta)
        }
    }

    private func play(_ meta: Meta?) {
        PlayerCoordinator.shared.play(request(meta), model: model)
    }

    private func request(_ meta: Meta?) -> PlayRequest {
        PlayRequest(path: video.path, name: video.name, title: model.title(given),
                    subtitle: model.year(given).map { String($0) },
                    artwork: atv?.background ?? model.backgroundArtString(given) ?? meta?.poster)
    }

    /// 分享：放着的这一份在自己的 Emby / Jellyfin 上、云端连得上那台才有。片库里的、WebDAV 上的、朋友分享来的没有
    private func shareAction(_ meta: Meta?) -> (() -> Void)? {
        guard ExternalShare.shared.shares(video.path, series: nil) else { return nil }
        return { sharing.begin(request(meta), model) }
    }

    /// 在其他设备上播放：自己的 iPad、那台服务器上的电视
    private func remoteAction(_ meta: Meta?) -> (() -> Void)? {
        guard ExternalRemote.offers(video.path) else { return nil }
        return { ExternalRemoteHost.show(video.path, title: model.title(given), from: model.playback.resumePosition(video.path)) { play(meta) } }
    }

    /// 一起看：自己服务器上的，要是 Emby / Jellyfin 上的（或者片库里也有）才出这一项
    private func inviteAction(_ meta: Meta?) -> ((String) async -> String?)? {
        guard ExternalShare.shared.invites(video, model) else { return nil }
        return { to in await watchInvite(meta, to: to) }
    }

    /// 长按「播放」变成的 @ 输入框发出邀请：没有房间先建一个（邀请页、邮件里用竖的海报）
    private func watchInvite(_ meta: Meta?, to: String) async -> String? {
        await WatchParty.shared.hostAndInvite(request(meta), poster: TMDBImage.url(meta?.poster ?? meta?.posterClean, "w342"), model: model, to: to)
    }
}

/// 在详情页上停了一秒：「播放」要放的那一份先备好，点下去直接开播（PlayerCoordinator.ready）。
/// 换了版本、换了季就换一份；一翻而过的不做。主页「继续观看」的头一张卡也用
struct ReadyToPlay: ViewModifier {
    let path: String?
    let name: String?

    func body(content: Content) -> some View {
        content.task(id: path) {
            guard let path, let name else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await PlayerCoordinator.shared.ready(path, name: name)
        }
    }
}

/// 只读这一部有没有进度的一小块（卡顿）：播放进度每 5 秒写一次时只有它重算，有 / 没有翻转了才写回详情页
private struct DetailResumeWatch: View {
    @Environment(AppModel.self) private var model
    let path: String
    @Binding var hasResume: Bool?

    var body: some View {
        let r = model.playback.resumePosition(path) != nil
        Color.clear
            .onChange(of: r, initial: true) { _, v in
                if hasResume != v { hasResume = v }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - 剧集（同一个页面：按钮写「播放第 1 集 / 继续播放第 n 集」，多一段分集）

struct SeriesDetailView: View {
    @Environment(AppModel.self) private var model
    let series: Series
    /// 季切换：分集标题右边的季菜单（C45）
    @State private var picked: Series?
    @State private var files: [EpisodeFile] = []
    @State private var info: [Int: SeasonEpisode] = [:]
    @State private var loading = true
    @State private var failed: String?
    @State private var atv: AtvLookup?
    /// 问过 Apple TV 了；用户服务器上的预告片、花絮（ExternalMore）
    @State private var atvAsked = false
    /// TMDB 的资料问过一次了（换季不重来：剧照不跟着闪）
    @State private var metaAsked = false
    @State private var bonus: [Trailer] = []
    /// 片库里凑不满时，用户服务器上同类的几部
    @State private var alike: [HomeEntry] = []
    /// 头部的画面和字标：定下来就不再换（换季也不换：同一部剧）
    @State private var art: DetailArt?
    /// 下一集放哪一集、按钮怎么写、有没有进度（卡顿）：由 SeriesNextWatch 那一小块读播放进度，只在结果变了时写进来。
    /// 以前在整页的 body 里读：放片时进度每 5 秒写一次，整页（连同每张分集卡）跟着重算
    @State private var nextUp: SeriesNextUp?
    /// 片库里还没有、能请求的季（影片库里有的）：季菜单最后多一项「请求其他季」。以前这部剧只要有一季在片库里，
    /// 搜索、全部影片里就不再列它，别的季没有地方可以请求
    @State private var wanted: [Int] = []
    /// 影片库里的这部剧（片名、海报）：只有用户服务器上有的，请求里写它的
    @State private var listed: CatalogDetail?
    @State private var ask: CatalogTitle?
    /// 去各台服务器上找这部剧时问的是什么：页面开着时不变，两处来问的是同一次
    @State private var sought: ExternalWanted?
    /// 自己服务器上的这一季分享给朋友（ExternalShareViews.swift）
    @State private var sharing = ExternalSharing()
    /// 点了「下载这一季」，正问要不要下
    @State private var download: SeasonDownload?
    /// 这一季在哪几处有（片库、用户的几台服务器）：两处以上，季菜单里多一段「来源」
    private var sources: [Series] { AppModel.perPlace(model.sources(of: current), keep: current.path) }

    private var current: Series { picked ?? series }

    /// 这部剧的几季：和主页、合集页去重用同一条认法（AppModel.showKey），季菜单里的就是主页那张卡代表的那几季。
    /// 同一季有两份（/auto 里请求添加来的那份和整理进剧集目录的那份，用户截图里重复的「铁拳教育 · 第 1 季」）：菜单里只出一个，
    /// 留 preferredSeason 挑的那份；正在看的那份一定留
    private var seasons: [Series] {
        let key = model.showKey(current)
        let same = model.series.filter { model.showKey($0) == key }
        let list = same.contains(where: { $0.path == current.path }) ? same : same + [current]
        var bySeason: [Int: Series] = [:]
        for s in list {
            let n = s.seasonSlot
            guard let have = bySeason[n] else { bySeason[n] = s; continue }
            if have.path == current.path { continue }
            if s.path == current.path || AppModel.preferredSeason(s, over: have) { bySeason[n] = s }
        }
        return bySeason.values.sorted { $0.seasonSlot < $1.seasonSlot }
    }

    var body: some View {
        let meta = model.seriesMetas[current.path]
        let next = resolvedNext()
        let fallbackArt = atv?.background ?? meta?.backdrop
        // 没问成（连不上、服务器忙）：按钮就是「重试」。以前写着「没有可播放的剧集」，分不清是没有还是没问到
        let retry = next == nil && failed != nil && !loading
        let arrival = landing()

        DetailScaffold(
            title: current.displayTitle(meta),
            art: art,
            metaLine: metaLine(meta),
            playTitle: retry ? L("重试") : playLabel(next),
            playIcon: retry ? "arrow.clockwise" : "play.fill",
            playID: "series-play",
            playDisabled: next == nil && !retry,
            onPlay: {
                if let next, let i = files.firstIndex(of: next.file) { play(index: i) } else if retry { Task { await load() } }
            },
            onRestart: restartAction(next),
            onShare: shareAction(next),
            onRemote: remoteAction(next),
            sharing: sharing.busy,
            watchInvite: next == nil || !ExternalShare.shared.invites(current, model) ? nil : { (to: String) async -> String? in
                guard let next, let i = files.firstIndex(of: next.file) else { return L("无法播放这一集。") }
                return await watchInvite(index: i, to: to)
            },
            watchKey: current.path,
            genres: meta?.genres ?? [],
            overview: meta?.overview,
            director: meta?.director,
            stats: stats(meta),
            related: related(meta),
            thumb: TMDBImage.url(meta?.poster ?? meta?.posterClean, "w185"),
            cast: meta?.cast ?? [],
            trailers: DetailText.trailers(DetailText.playable(atv?.trailers), asked: atvAsked, bonus),
            trailerArt: trailerArt(meta),
            stills: DetailText.stills(metaAsked || ExternalShelf.known(meta?.id) == nil ? meta : nil),
            onReachRelated: { await findAlike() }
        ) { m in
            episodes(m, fallbackArt: fallbackArt)
        }
        .environment(\.detailMakers, ExternalStore.shared.makers(of: current.path))
        .background {
            SeriesNextWatch(files: files, seriesPath: current.path, value: $nextUp)
                .modifier(ExternalSharingModifier(sharing: sharing))
        }
        .navigationDestination(item: $ask) { t in CatalogDetailView(title: t).duoHidesTabBar().dsSoftTopEdge().blurPopPage() }
        .modifier(ReadyToPlay(path: nextUp?.path, name: files.first(where: { $0.path == nextUp?.path })?.name))
        .listens(to: [current.path])
        .modifier(ExternalMarksFollower(files: $files))
        .task { await gather() }
        .task(id: current.path) { await load() }
        // 刚知道有哪几季（可能是在别的条目、别的服务器上找到的，来得晚）：马上停到该看的那一季
        .onChange(of: arrival?.path) { if let arrival { picked = arrival } }
        .task(id: current.path) {
            atv = nil
            atvAsked = false
            await model.ensureSeriesMeta(current)
            metaAsked = true
            // 画面和字标只定一次：这部剧的 Apple TV 这次问过就直接用；没问过最多等 0.8 秒，等不到用 TMDB 的，之后不换
            if art == nil, let hit = model.atvCached(path: current.path) { art = seriesArt(hit) }
            if art == nil {
                let fallback = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    if !Task.isCancelled && art == nil { art = seriesArt(nil) }
                }
                atv = await model.atv(for: current)
                fallback.cancel()
                if art == nil { art = seriesArt(atv) }
            } else {
                atv = await model.atv(for: current)
            }
            if !Task.isCancelled { atvAsked = true }
        }
        .onChange(of: model.seriesMetas[current.path]?.logo) { _, l in
            if let l, !l.isEmpty, art != nil, (art?.logo ?? "").isEmpty { art?.logo = l }
        }
    }

    /// 这部剧的头部：Apple TV 的竖版全屏图、无字背景、字标优先，缺的用 TMDB 补
    private func seriesArt(_ r: AtvLookup?) -> DetailArt {
        let m = model.seriesMetas[current.path]
        return DetailArt(wide: r?.background ?? m?.backdrop ?? m?.poster, tall: r?.imageTall, logo: r?.logo ?? m?.logo)
    }

    // MARK: 分集

    /// 「剧集」+ 右边的季菜单；下面一排 16:9 的分集卡（T23：标准的横排；S8：停在左侧基准线上）。
    /// 标题到卡和别的分区一样是 titleGap（设计轮 2：以前 6）
    private func episodes(_ m: DSMetrics, fallbackArt: String?) -> some View {
        VStack(alignment: .leading, spacing: m.titleGap) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(L("剧集", "episodes"))
                    .font(.dsSectionTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                let offers = files.contains { DetailDownloadStarter.offers($0) }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if offers { SeasonDownloadButton(files: files, series: current.path, asking: $download) }
                    if seasons.count > 1 || !wanted.isEmpty || sources.count > 1 || offers || !files.isEmpty && model.canMark(current.path) { seasonMenu }
                }
                .modifier(SeasonDownloadQuestion(series: current, show: current.displayTitle(model.seriesMetas[current.path]), season: Self.seasonName(current), asking: $download))
            }
            .padding(.horizontal, m.margin)

            if files.isEmpty {
                if loading {
                    // C66：先放占位卡，不留白屏；卡和真卡一样大，换上来时排不跳（C23）
                    DSShelf(metrics: m) {
                        ForEach(0..<3, id: \.self) { i in
                            DSMediaCard(art: nil, title: L("第 \(i + 1) 集"), detail: L("45 分钟"), metrics: m, action: {}) { EmptyView() }
                        }
                    }
                    .redacted(reason: .placeholder)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                } else {
                    // F87：说清楚怎么了，不怪人。字和页上别的第二行同一级灰（DSInk.secondary；系统的 .secondary 在染色的底上偏暗）
                    VStack(alignment: .leading, spacing: 10) {
                        Text(failed ?? L("这一季还没有可播放的剧集。"))
                            .font(.subheadline)
                            .foregroundStyle(DSInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        // 载入出错时给下一步：再试一次（没有剧集就不放）
                        if failed != nil {
                            Button(L("重试")) { Task { await load() } }
                                .font(.subheadline.weight(.semibold))
                                .buttonStyle(.glass)
                                .accessibilityIdentifier("episodes-retry")
                        }
                    }
                    .padding(.horizontal, m.margin)
                    .padding(.vertical, 8)
                }
            } else {
                // 两种卡（用户要求）：这一季大半的集有简介就用长文案的方卡，不然用短文案的 16:9 卡；一排里样子统一
                let long = files.filter { !(($0.ep.flatMap { info[$0]?.overview }) ?? "").isEmpty }.count * 2 >= files.count
                // 停在接着看的那一集上：追到第 12 集的，不用从第 1 集滑过去。还没看过的从头列
                let start = resolvedNext()?.file.id
                EpisodeStart(id: start == files.first?.id ? nil : start, width: long ? m.episodeTallCardWidth : m.wideCardWidth) {
                    DSShelf(metrics: m) {
                        ForEach(Array(files.enumerated()), id: \.element.id) { i, f in
                            SeriesEpisodeCard(series: current, file: f, ep: f.ep.flatMap { info[$0] }, fallbackArt: fallbackArt, long: long,
                                              metrics: m, play: { play(index: i) }, restart: { play(index: i, fresh: true) }, mark: { mark(f, $0) })
                        }
                        // 播出的都有了、这一季还没播完：最后一张是下一集哪天播
                        if let next = NextAir.after(files, info) {
                            NextAirCard(next: next, art: TMDBImage.url(info[next.episode]?.still, "w780") ?? TMDBImage.url(fallbackArt, "w780"), tall: long, metrics: m, files: files, season: current.path)
                        }
                    }
                }
                .id(current.path)
            }
        }
        // 占位卡换成真的分集卡（换季时再换回占位卡）：淡过去，不是一下子换掉
        .animation(DSMotion.fade, value: files.isEmpty)
    }

    /// 季：分区标题右边一个系统菜单（C45：用来挑一个值的控件是菜单；C31：当前那一季打勾）
    private var seasonMenu: some View {
        let sources = self.sources
        return Menu {
            Picker(L("季"), selection: Binding(get: { current.path }, set: { p in
                guard let s = seasons.first(where: { $0.path == p }), s.path != current.path else { return }
                Haptics.selection()
                // 正看着哪一处的，换季还在那一处（那里有这一季的话）
                let here = ExternalPath.server(of: current.path)
                withAnimation(.snappy) { picked = AppModel.perPlace(model.sources(of: s)).first { ExternalPath.server(of: $0.path) == here } ?? s }
            })) {
                ForEach(seasons, id: \.path) { s in Text(Self.seasonName(s)).tag(s.path) }
            }
            // 同一季在几处都有（用户要求 2026-12-23「emby和其他库智能处理合并到影片库」）：片名、画面不变，换个地方放
            if sources.count > 1 {
                Section(L("来源")) {
                    ForEach(sources, id: \.path) { s in
                        Toggle(DetailVersionMenu.source(of: s.path, among: sources.map(\.path)), isOn: Binding(get: { s.path == current.path }, set: { _ in
                            guard s.path != current.path else { return }
                            Haptics.selection()
                            withAnimation(.snappy) { picked = s }
                        }))
                    }
                }
            }
            if !files.isEmpty, model.canMark(current.path) {
                Section {
                    Button(L("将这一季标为已看"), systemImage: "checkmark.circle") { mark(nil, true) }
                    Button(L("将这一季标为未看"), systemImage: "circle") { mark(nil, false) }
                }
            }
            SeasonDownloadItems(files: files, series: current.path, asking: $download)
            if !wanted.isEmpty {
                Button(L("请求其他季"), systemImage: "plus") { askSeason() }
            }
        } label: {
            HStack(spacing: 4) {
                // 季名长的截短，不把左边的下载钮、标题挤掉
                Text(Self.seasonName(current)).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DSInk.secondary)
            // 点得到的高度够 44（F74），版面上收回去，标题行不因此变高（F12）
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .hoverEffect(.highlight)
        .padding(.vertical, -12)
        // 旁白：「选择季，第 1 季」（以前念「第 1 季」再加上下箭头符号的名字）
        .accessibilityLabel(L("选择季"))
        .accessibilityValue(Self.seasonName(current))
        .accessibilityIdentifier("season-menu")
    }

    /// 「第 1 集」（没有集号就用从文件名里读出来的名字：不给用户看原始文件名里的发布组、编码这些标记，2026-12-19 发行前文案整理）
    static func badge(_ f: EpisodeFile) -> String {
        f.text.map { L10n.t($0) } ?? FileName.title(f.name)
    }

    /// 集名（空的算没有）
    static func episodeName(_ ep: SeasonEpisode?) -> String? {
        guard let n = ep?.name, !n.isEmpty else { return nil }
        return n
    }

    /// 卡下的字：「第 1 集 · 集名」；没有集名就只写「第 1 集」
    static func episodeTitle(_ f: EpisodeFile, _ ep: SeasonEpisode?) -> String {
        guard let n = episodeName(ep) else { return badge(f) }
        return f.ep == nil ? n : badge(f) + " · " + n
    }

    private static func seasonName(_ s: Series) -> String {
        if let t = s.seasonText, !t.isEmpty { return t }
        return s.season.map { L("第 \(max(1, $0)) 季") } ?? s.name
    }

    // MARK: 文字

    /// 头部那一行：「剧情 · 2026 · 第 1 季 · ★ 8.0」
    private func metaLine(_ m: Meta?) -> String {
        DetailText.line([m?.genres?.first, year(m), current.seasonText, DetailText.rating(m?.rating)])
    }

    private func year(_ m: Meta?) -> String? {
        if let y = current.year, !y.isEmpty { return y }
        return m?.year.map { String($0.prefix(4)) }
    }

    /// 一季接着该看的那一集，不用点开这一页（长按海报「在其他设备上播放」）。没问到是 nil
    static func upcoming(_ s: Series, _ model: AppModel) async -> EpisodeFile? {
        guard let list = try? await APIClient.shared.episodes(seriesPath: s.path) else { return nil }
        let files = list.sorted { ($0.ep ?? Int.max, $0.name) < ($1.ep ?? Int.max, $1.name) }
        return nextUp(files: files, playback: model.playback, seriesPath: s.path).flatMap { up in files.first { $0.path == up.path } }
    }

    /// 网页版 tvNextEp：没看过是第 1 集；看过就接着下一集（这一集没看完就还是这一集）；看到最后一集是「重看」
    fileprivate static func nextUp(files: [EpisodeFile], playback: PlaybackStore, seriesPath: String) -> SeriesNextUp? {
        guard let first = files.first else { return nil }
        let pick: (EpisodeFile, String)
        // 能接着放：本机记的，或者在别处看到一半的（外接的）
        func partial(_ f: EpisodeFile) -> Bool { playback.half(f, of: seriesPath) != nil }
        if let (i, last) = playback.latest(files, of: seriesPath) {
            let f = files[i]
            // 排上了还没放过的、只看了几秒的：写「播放」
            if last.fraction < WatchEntry.seen {
                pick = (f, partial(f) ? resumeLabel(f, i + 1) : playLabel(f, i + 1))
            }
            else if i + 1 < files.count { let n = files[i + 1]; pick = (n, playLabel(n, i + 2)) }
            else { pick = (f, replayLabel(f, i + 1)) }
        } else {
            pick = (first, playLabel(first, 1))
        }
        return SeriesNextUp(path: pick.0.path, label: pick.1, resumable: partial(pick.0))
    }

    // 「播放第 5 集」「播放第 2–3 集」；没写集号的（按日期播的）只写「播放」。n：目录里没写第几集的，排在第几就是第几

    private static func playLabel(_ f: EpisodeFile, _ n: Int) -> String {
        if f.label != nil { return L("播放") }
        let n = f.ep ?? n
        return f.last.map { L("播放第 \(n)–\($0) 集") } ?? L("播放第 \(n) 集")
    }

    private static func resumeLabel(_ f: EpisodeFile, _ n: Int) -> String {
        if f.label != nil { return L("继续播放") }
        let n = f.ep ?? n
        return f.last.map { L("继续播放第 \(n)–\($0) 集") } ?? L("继续播放第 \(n) 集")
    }

    private static func replayLabel(_ f: EpisodeFile, _ n: Int) -> String {
        if f.label != nil { return L("重看", "short") }
        let n = f.ep ?? n
        return f.last.map { L("重看第 \(n)–\($0) 集") } ?? L("重看第 \(n) 集")
    }

    /// 这一帧用的下一集：那一小块写进来的结果对得上现在这一季的分集就用它；还没写进来（第一帧）、
    /// 或者刚换季还是上一季的，就照旧直接算一次（这一次读进度，下一帧那一小块接手）
    private func resolvedNext() -> (file: EpisodeFile, label: String, resumable: Bool)? {
        let up: SeriesNextUp?
        if let n = nextUp, files.contains(where: { $0.path == n.path }) {
            up = n
        } else {
            up = Self.nextUp(files: files, playback: model.playback, seriesPath: current.path)
        }
        guard let up, let f = files.first(where: { $0.path == up.path }) else { return nil }
        return (f, up.label, up.resumable)
    }

    private func playLabel(_ next: (file: EpisodeFile, label: String, resumable: Bool)?) -> String {
        if let next { return next.label }
        return loading ? L("播放第 1 集") : L("没有可播放的剧集")
    }

    /// 「从头播放」：要放的那一集有进度时才有，清掉它的进度再放
    private func restartAction(_ next: (file: EpisodeFile, label: String, resumable: Bool)?) -> (() -> Void)? {
        guard let next, next.resumable,
              let i = files.firstIndex(of: next.file) else { return nil }
        return { play(index: i, fresh: true) }
    }

    /// 分享：自己的 Emby / Jellyfin 上的这一季。交出去的是一整季，拿按钮上写的那一集去问
    private func shareAction(_ next: (file: EpisodeFile, label: String, resumable: Bool)?) -> (() -> Void)? {
        guard let f = next?.file, ExternalShare.shared.shares(f.path, series: current.path) else { return nil }
        return { sharing.begin(request(f), model) }
    }

    /// 在其他设备上播放：按钮上写的那一集
    private func remoteAction(_ next: (file: EpisodeFile, label: String, resumable: Bool)?) -> (() -> Void)? {
        guard let f = next?.file, ExternalRemote.offers(f.path) else { return nil }
        let title = current.displayTitle(model.seriesMetas[current.path]) + " · " + Self.badge(f)
        return {
            ExternalRemoteHost.show(f.path, title: title, series: current.path, episode: f.ep, from: model.playback.half(f, of: current.path)) {
                if let i = files.firstIndex(of: f) { play(index: i) }
            }
        }
    }

    /// 「影片详细信息」那几块（用户要求只留四样）：首播时间（和这一季）、每集时长、流量能效（按这一季的分集平均）、推荐等级；
    /// 版式是天气 App 那种方块（DetailStatsGrid）。不写「全 8 集」「更新至第 5 集」这类集数（用户要求全局去掉计数）；没有片长就没有时长那一块
    private func stats(_ m: Meta?) -> DetailStats {
        var s = DetailStats()
        let day = DetailFacts.day(m?.releaseDate)
        let y = year(m).flatMap { Int($0) }
        if day != nil || y != nil { s.release = DetailStats.Release(date: day, year: y, verb: "首播", season: current.seasonText) }
        let long = minutes(m)
        if let r = long { s.runtime = DetailStats.Runtime(minutes: r, perEpisode: true) }
        let sizes = files.compactMap(\.size).filter { $0 > 0 }
        let avg: Int64? = sizes.isEmpty ? nil : sizes.reduce(0, +) / Int64(sizes.count)
        s.efficiency = DetailFacts.efficiency(bytes: avg, minutes: long)
        if let r = m?.rating, r > 0 { s.rating = r }
        return s
    }

    /// 每集多长。用户服务器上的剧，TMDB 没写的拿这一季各集自己的平均
    private func minutes(_ m: Meta?) -> Int? {
        if let r = m?.runtime, r > 0 { return r }
        guard current.isExternal else { return nil }
        let l = info.values.compactMap(\.runtime).filter { $0 > 0 }
        return l.isEmpty ? nil : l.reduce(0, +) / l.count
    }

    /// 「更多××剧集 ›」：同类型的几部剧（同一部剧的别的季不算，一部只出一次）
    private func related(_ m: Meta?) -> DetailRelated? {
        // raw：服务器给的类型名（找同类、点进这一类的全部都按它）；g：给人看的（跟界面语言走）
        guard let raw = m?.genreNames?.first, let g = m?.genres?.first else { return nil }
        let mine = current.tmdbId ?? m?.id
        var seen = Set<String>()
        var items: [DetailRelatedItem] = []
        let more = alike.compactMap { e -> Series? in if case .series(let s) = e { return s } else { return nil } }
        for s in model.series(inGenre: raw) + more {
            let sm = model.seriesMetas[s.path]
            let key = (s.tmdbId ?? sm?.id).map { "t\($0)" } ?? "n" + s.name
            if let mine, (s.tmdbId ?? sm?.id) == mine { continue }
            if s.name == current.name || !seen.insert(key).inserted { continue }
            items.append(DetailRelatedItem(id: s.path, title: s.displayTitle(sm),
                                           subtitle: DetailText.line([s.year, sm?.genres?.first, DetailText.rating(sm?.rating)]),
                                           art: TMDBImage.url(sm?.poster ?? sm?.posterClean, "w342"), route: .series(s)))
            if items.count == 3 { break }
        }
        guard !items.isEmpty else { return nil }
        return DetailRelated(title: L("更多\(g)剧集"), route: .shelf(.genre(raw)), items: items)
    }

    /// 预告片卡的画面（Apple 给了这段预告片自己的画面就不用这个），见 DetailMediaArt.trailerArt
    private func trailerArt(_ m: Meta?) -> [String] {
        let stills = (m?.stills ?? []).compactMap { $0.url ?? $0.thumb }.filter { !$0.isEmpty }
        let wide = AppleImage.sized(atv?.background, width: 1280) ?? m?.backdropClean ?? m?.backdrop
        return DetailMediaArt.trailerArt(wide: wide, stills: stills)
    }

    // MARK: 别的季、别的来源

    /// 上次在哪一处看的就停在哪一处；再去用户的几台服务器上问问有没有这部剧，有的并进来（多几季、同一季多一处）
    private func gather() async {
        guard !DemoData.enabled else { return }
        // 没有网、这一处下载了几集的：就停在这儿，别处的放不出来
        if picked == nil, !NetworkAuto.shared.offline || Precache.shared.episodes(of: series.path).isEmpty, let s = lastSource(of: series) { picked = s }
        if !series.isExternal { await findWanted() }
        await ExternalStore.shared.look(for: seeking())
        // 只有用户服务器上有的：几台都问过了，才知道还缺哪几季
        if series.isExternal { await findWanted() }
        // 服务器上有的那几季不用请求了
        if !wanted.isEmpty, let id = model.tmdbID(series) {
            let have = model.ownedSeasons[id] ?? []
            wanted.removeAll { have.contains($0) }
        }
        let paths = ([current, series] + model.sources(of: current) + ExternalStore.shared.seasons(known: series.path, seeking())).filter(\.isExternal).map(\.path)
        let found = await ExternalMore.shared.bonus(of: paths)
        if !Task.isCancelled { bonus = found }
    }

    /// 滚到底了：外接的剧、有类型、片库里凑不满三部的，问它那台服务器一次
    private func findAlike() async {
        let m = model.seriesMetas[current.path]
        guard alike.isEmpty, current.isExternal, m?.genreNames?.isEmpty == false, (related(m)?.items.count ?? 0) < 3 else { return }
        let l = await ExternalMore.shared.similar(to: current.path)
        if !Task.isCancelled { alike = l }
    }

    /// 这一季在几处都有时，上次是在另外哪一处看的（就在 s 看的是 nil）
    private func lastSource(of s: Series) -> Series? {
        let all = model.sources(of: s)
        guard all.count > 1 else { return nil }
        let last = all.compactMap { x in model.playback.lastEpisode(of: x.path).map { (x, $0.updated) } }.max { $0.1 < $1.1 }?.0
        return last?.path == s.path ? nil : last
    }

    /// 影片库里有、片库里没有的季。问不到就当没有：只是多一条路，不出错误
    private func findWanted() async {
        guard wanted.isEmpty else { return }
        await model.ensureSeriesMeta(series)
        // 问的只有编号
        guard let id = ExternalShelf.known(model.tmdbID(series)),
              let d = try? await RequestAPI.detail(CatalogTitle(kind: .tv, id: id, title: "", year: "", poster: nil), season: nil) else { return }
        let have = model.ownedSeasons[id] ?? []
        // 用户的服务器没连上，不知道有哪几季：说不上缺
        guard !series.isExternal || !have.isEmpty else { return }
        listed = d
        wanted = d.seasons.filter { $0 > 0 && !have.contains($0) }.sorted()
    }

    /// 去请求页，停在正看着的这一季后面的那一季（没有更后面的就是缺的第一季）
    private func askSeason() {
        guard let id = model.tmdbID(series) else { return }
        let now = max(1, current.season ?? 1), season = wanted.first { $0 > now } ?? wanted.first ?? 0
        // 请求要发给账户服务，不带用户服务器上的东西：片库里没有这部剧的，片名、海报用影片库的
        if series.isExternal {
            ask = CatalogTitle(kind: .tv, id: id, title: listed?.title ?? "", year: listed?.year ?? "", poster: listed?.poster, season: season)
            return
        }
        // 正看着外接的那一季：用片库自己的那份
        let from = current.isExternal ? series : current
        let m = model.seriesMetas[from.path]
        let y = from.year.flatMap { $0.isEmpty ? nil : $0 } ?? m?.year.map { String($0.prefix(4)) }
        ask = CatalogTitle(kind: .tv, id: id, title: from.displayTitle(m), year: y ?? "", poster: m?.poster ?? m?.posterClean, season: season)
    }

    // MARK: 数据与播放

    private func load() async {
        files = []
        info = [:]
        failed = nil
        if DemoData.enabled {
            files = DemoData.episodes(current)
            info = DemoData.season(current)
            loading = false
            return
        }
        loading = true
        if current.isWhole { await openWhole(); return }
        // 剧的资料和分集一起问，不一个等一个：分集先到先列
        let now = current
        async let facts: Void = model.ensureSeriesMeta(now)
        do {
            let list = try await APIClient.shared.episodes(seriesPath: now.path)
            guard !Task.isCancelled, current.path == now.path else { return }
            files = list.sorted { ($0.ep ?? Int.max, $0.name) < ($1.ep ?? Int.max, $1.name) }
        } catch {
            // 换到别的季了：新的那一季正在取，不去说这一季没取成
            guard !Task.isCancelled, current.path == now.path else { return }
            failed = L("无法载入剧集。\(FriendlyError.message(error))")
        }
        loading = false
        Task { await weigh() }
        await facts
        let path = current.path, found = await model.episodeInfo(path, tmdb: current.tmdbId)
        if !Task.isCancelled, current.path == path { info = found }
    }

    /// 「流量能效」要知道文件多大：用户服务器上的，一集都没写的问中间那一集（一季里差不多大，不用每集都问）
    private func weigh() async {
        guard current.isExternal, !files.isEmpty, !files.contains(where: { ($0.size ?? 0) > 0 }) else { return }
        let f = files[files.count / 2]
        guard let n = await ExternalStore.shared.weigh(f.path), let i = files.firstIndex(where: { $0.path == f.path }) else { return }
        withAnimation(.smooth) { files[i].size = n }
    }

    /// 媒体服务器上还没点开过的剧：先问有哪几季。停在哪一季见 landing
    private func openWhole() async {
        let path = current.path
        do {
            _ = try await ExternalStore.shared.seasons(opening: path, seeking())
        } catch {
            guard !Task.isCancelled, current.path == path else { return }
            // 哪个库里都没有它的集：说清楚是服务器上没有，不说「找不到此内容」
            failed = ExternalStore.plain(error) == .notFound ? L("你的服务器上还没有这部剧的剧集。") : L("无法载入剧集。\(FriendlyError.message(error))")
        }
        guard !Task.isCancelled, current.path == path else { return }
        // 换了一季：上面的 task 接着取这一季的分集
        if let s = landing() { picked = s } else { loading = false }
    }

    /// 还不知道有哪几季的剧，知道了停在哪一季：正在看的那一季；没看过的停在最新的一季（片库的卡片也是这一季）
    private func landing() -> Series? {
        guard current.isWhole else { return nil }
        let all = ExternalStore.shared.seasons(known: current.path, sought ?? ExternalWanted(series, model))
        let last = all.compactMap { s in model.playback.lastEpisode(of: s.path).map { (s, $0.updated) } }.max { $0.1 < $1.1 }?.0
        let store = ExternalStore.shared
        if let last, store.state(last.path)?.played != true { return last }
        // 在别处看过一部分的：第一个没看完的季（特别篇不算）
        let known = all.filter { $0.seasonSlot > 0 }.sorted { $0.seasonSlot < $1.seasonSlot }.compactMap { s in store.state(s.path).map { (season: s, state: $0) } }
        if known.contains(where: { $0.state.played == true || ($0.state.unplayed ?? .max) < ($0.season.episodes ?? 0) }), let s = known.first(where: { $0.state.played != true }) { return s.season }
        return last ?? all.dropFirst().reduce(all.first) { a, b in a.map { AppModel.preferredSeason(b, over: $0) ? b : $0 } ?? b }
    }

    private func seeking() -> ExternalWanted {
        if let sought { return sought }
        let w = ExternalWanted(series, model)
        sought = w
        return w
    }

    private func request(_ f: EpisodeFile) -> PlayRequest {
        let meta = model.seriesMetas[current.path]
        let name = f.ep.flatMap { info[$0]?.name }
        // 副标题是数据（存进观看记录、发给一起看的人）：照旧写中文，显示的地方过 L10n.t
        let sub = [f.text, name].compactMap { $0 }.joined(separator: " · ")
        return PlayRequest(path: f.path, name: f.name, title: current.displayTitle(meta), subtitle: sub,
                           artwork: f.ep.flatMap { info[$0]?.still } ?? meta?.backdrop,
                           seriesPath: current.path, episode: f.ep)
    }

    /// fresh：从头播放
    private func play(index: Int, fresh: Bool = false) {
        guard files.indices.contains(index) else { return }
        let f = files[index]
        if fresh {
            model.playback.finish(f.path)
        } else if f.isExternal, let e = model.playback.mark(f, of: current.path), e != model.playback.entry(f.path), e.position > 30, e.fraction < 0.95 {
            // 在别处看到一半的、本机记在这一集另一个版本上的：接到这一份上，播放器从那儿接着放
            var mine = e
            mine.path = f.path
            mine.title = current.displayTitle(model.seriesMetas[current.path])
            mine.queued = nil
            model.playback.absorb([mine], dropping: e.path == f.path ? [] : [e.path])
        }
        var req = request(files[index])
        req.queue = files[(index + 1)...].map { request($0) }
        PlayerCoordinator.shared.play(req, model: model)
    }

    /// 标为已看 / 未看：一集，或者这一整季（f 是 nil）。页上的这几张卡马上跟着变
    private func mark(_ f: EpisodeFile?, _ on: Bool) {
        // 片库的记在观看进度里，卡片自己跟着变
        if model.inLibrary(current.path) {
            model.mark(f, of: current, in: files, watched: on)
            return Haptics.success()
        }
        let now = on ? ISO8601DateFormatter().string(from: Date()) : nil
        if let f, let twin = model.playback.mark(f, of: current.path)?.path, twin != f.path { model.playback.absorb([], dropping: [twin]) }
        ExternalStore.shared.mark(f?.path ?? current.path, series: current.path, watched: on)
        for i in files.indices where f == nil || files[i].path == f?.path { files[i].state = ExternalState(played: on, at: now) }
        Haptics.success()
    }

    /// 长按「播放」变成的 @ 输入框发出邀请：一起看这一集（后面几集带着，「下一集」大家一起换）
    private func watchInvite(index: Int, to: String) async -> String? {
        guard files.indices.contains(index) else { return L("无法播放这一集。") }
        var req = request(files[index])
        req.queue = files[(index + 1)...].map { request($0) }
        let meta = model.seriesMetas[current.path]
        return await WatchParty.shared.hostAndInvite(req, poster: TMDBImage.url(meta?.poster ?? meta?.posterClean, "w342"), model: model, to: to)
    }
}

/// 分集那一排停在接着看的那一集上；看到最后一集的，右边正好露出「下一集哪天播」。人自己滑过以后不再动它
private struct EpisodeStart<Content: View>: View {
    /// 停在哪一张；nil：第一张，不用动
    let id: String?
    /// 卡多宽：简介到了换成方卡、转屏、Duo 折起展开时会变，那一张就错开了，重新对一次
    let width: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var touched = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            content()
                .onScrollPhaseChange { _, phase in if phase == .interacting, !touched { touched = true } }
                .onAppear { go(proxy) }
                // 看完了一集回来，或者别处的进度晚一点才到
                .onChange(of: id) { _, _ in withAnimation(reduceMotion ? nil : DSMotion.fade) { go(proxy) } }
                .onChange(of: width) { _, _ in DispatchQueue.main.async { go(proxy) } }
        }
    }

    private func go(_ proxy: ScrollViewProxy) {
        guard !touched, let id else { return }
        proxy.scrollTo(id, anchor: .leading)
    }
}

/// 剧集「播放」那一格要的：放哪一集、按钮怎么写、那一集有没有进度（有才有「从头播放」）
fileprivate struct SeriesNextUp: Equatable {
    var path: String
    var label: String
    var resumable: Bool
}

/// 只读播放进度的一小块（卡顿）：进度每 5 秒写一次时只有它重算，算出来的下一集变了才写回剧集页
private struct SeriesNextWatch: View {
    @Environment(AppModel.self) private var model
    let files: [EpisodeFile]
    let seriesPath: String
    @Binding var value: SeriesNextUp?

    var body: some View {
        let up = SeriesDetailView.nextUp(files: files, playback: model.playback, seriesPath: seriesPath)
        Color.clear
            .onChange(of: up, initial: true) { _, v in
                if value != v { value = v }
            }
            .accessibilityHidden(true)
    }
}

/// 一集：16:9 剧照，字压在底部的渐进式模糊上（Apple TV 的分集卡）：「第 1 集 · 集名」和「▶ 45 分钟」；
/// 看到一半是「▶ ▬▬ 剩余 12 分钟」，看完的写「已看」（F36：状态不只靠颜色）。点一下就放这一集（C88）；
/// 右下的「•••」和长按是同一份菜单，长按的预览是这一集的整段简介（C21）。
/// 单独一个视图（卡顿）：这一集的进度只让这一张卡重算，不再连带整页
private struct SeriesEpisodeCard: View {
    @Environment(AppModel.self) private var model
    let series: Series
    let file: EpisodeFile
    let ep: SeasonEpisode?
    let fallbackArt: String?
    let long: Bool
    let metrics: DSMetrics
    let play: () -> Void
    let restart: () -> Void
    /// 标为已看 / 未看（片库的、用户自己的 Emby、Jellyfin 上的）
    let mark: (Bool) -> Void
    @State private var downloadAlert: PrecacheAlert?
    @State private var confirmDelete = false

    var body: some View {
        let f = file
        // 本机记的、服务器上记的，用新的
        let entry = model.playback.mark(f, of: series.path)
        let fraction = entry?.fraction ?? 0
        let done = fraction >= WatchEntry.seen
        let partial = !done && (entry?.position ?? 0) > 30
        let art = TMDBImage.url(ep?.still ?? fallbackArt, "w780")
        let runtime = Format.runtime(ep?.runtime)
        let detail: String
        if done {
            detail = DetailText.line([runtime, L("已看")])
        } else if partial, let e = entry {
            detail = L("剩余 \(Format.runtime(max(1, Int((e.remaining / 60).rounded()))))")
        } else {
            detail = runtime
        }
        // 长文案：上面一行「第 2 集」、标题只写集名（没有集名就写「第 2 集」、上面那行不写），下面两行简介（用户要求折起来，整段在长按的预览里）
        let name = SeriesDetailView.episodeName(ep)
        return DSMediaCard(art: art,
                           title: long ? (name ?? SeriesDetailView.badge(f)) : SeriesDetailView.episodeTitle(f, ep),
                           detail: detail,
                           progress: partial ? fraction : nil,
                           tall: long,
                           kicker: long && name != nil ? SeriesDetailView.badge(f) : nil,
                           overview: long ? ep?.overview : nil,
                           metrics: metrics, identifier: "episode-card",
                           action: play) {
            menu(done: done, partial: partial)
        }
        .downloadBadge(f.path, inset: 10)
        .contextMenu {
            menu(done: done, partial: partial)
        } preview: {
            DetailEpisodePreview(art: art, kicker: DetailText.line([SeriesDetailView.badge(f), runtime]),
                                 title: SeriesDetailView.episodeName(ep) ?? SeriesDetailView.badge(f), overview: ep?.overview)
        }
        .modifier(EpisodeDownloadQuestions(path: f.path, alert: $downloadAlert, confirmDelete: $confirmDelete))
    }

    /// 一集的菜单（「•••」和长按共用）：播放 / 继续播放 / 重看，有进度时「从头播放」（C45）；能下载的多「下载」那几项
    @ViewBuilder private func menu(done: Bool, partial: Bool) -> some View {
        Button(done ? L("重看这一集") : (partial ? L("继续播放") : L("播放这一集")), systemImage: "play.fill", action: play)
        if partial {
            Button(L("从头播放"), systemImage: "arrow.counterclockwise", action: restart)
        }
        RemoteMenuItem(path: file.path, title: series.displayTitle(model.seriesMetas[series.path]) + " · " + SeriesDetailView.badge(file), series: series.path, episode: file.ep, at: model.playback.half(file, of: series.path), play: play)
        if model.canMark(file.path) {
            if !done { Button(L("标为已看"), systemImage: "checkmark.circle") { mark(true) } }
            if done || partial { Button(L("标为未看"), systemImage: "circle") { mark(false) } }
        }
        if DetailDownloadStarter.offers(file) {
            Section {
                EpisodeDownloadItems(file: file, series: series.path,
                                     title: series.displayTitle(model.seriesMetas[series.path]) + " · " + SeriesDetailView.badge(file),
                                     runtime: ep?.runtime, alert: $downloadAlert, confirmDelete: $confirmDelete)
            }
        }
    }
}

// MARK: - 骨架（电影、剧集共用）

/// 「信息」里的一行：左边灰色的项，右边白色的值
struct DetailInfoRow: Hashable {
    let label: String
    let value: String
}

/// 点开的是第几张剧照
struct DetailStillPick: Identifiable {
    let index: Int
    var id: Int { index }
}

/// 详情页头部用哪张画面、哪枚字标：定下来就不再换（免得先出一张、过一会儿又跳成另一张：用户要求）
struct DetailArt: Equatable {
    /// 16:9 的无字背景（横着的屏用）
    var wide: String?
    /// Apple TV 的竖版全屏图（竖着的屏用；没有就裁横图）
    var tall: String?
    var logo: String?
}

struct DetailScaffold<Episodes: View>: View {
    /// 只在演员长按菜单的动作里用（换到搜索）：body 里不读它，不因片库变化重算
    @Environment(AppModel.self) private var model
    let title: String
    /// 头部的画面和字标；nil 是还没定（只有底色，字标那一格空着，定了再模糊淡入）
    let art: DetailArt?
    /// 「类型 · 年份 · 片长 · ★评分」
    let metaLine: String
    let playTitle: String
    var playIcon = "play.fill"
    let playID: String
    var playDisabled = false
    let onPlay: () -> Void
    /// 「从头播放」：有进度才有
    var onRestart: (() -> Void)? = nil
    /// 「分享」：自己服务器上的才有。云端要先连一次那台服务器，得等几秒：这时「…」转圈
    var onShare: (() -> Void)? = nil
    /// 「在其他设备上播放」：有别的设备能放才有
    var onRemote: (() -> Void)? = nil
    var sharing = false
    /// 长按「播放」：这颗胶囊原地变成「@」输入框，输对方的用户名或电子邮件邀请一起看（WatchInvite.swift）。
    /// 发出去：成了返回 nil，不成返回原因。能直接播的电影、剧集才有；「可请求」的那种没有
    var watchInvite: ((String) async -> String?)? = nil
    /// 这一页是哪一部（电影是文件路径，剧集是剧集目录）：刚离开的一起看放的就是它时，「播放」下面多一行「回到一起看」（WatchTip）
    var watchKey: String? = nil
    /// 「简介」卡：类型（弹层里用）、整段简介、导演
    let genres: [String]
    let overview: String?
    let director: String?
    /// 「影片详细信息」那几块（DetailInfo.swift 的 DetailStatsGrid）
    let stats: DetailStats
    /// 「更多××」那一张卡
    let related: DetailRelated?
    /// 顶上钉住的那一条里的小海报
    let thumb: URL?
    let cast: [CastMember]
    let trailers: [Trailer]
    /// 预告片卡的画面（轮着用）
    let trailerArt: [String]
    /// 「剧照」那一排（TMDB 的剧照；两张以上才出这一段）
    var stills: [String] = []
    /// 弱网预先缓存（电影才有）：算出来有就把「播放」换成「预先画面质量处理」/「立即播放」+ 圆形进度钮（PrecachePlayRow），nil 是平常的「播放」。
    /// 交进来的是怎么算（DetailPrecacheSource），在那一小格（DetailPrecacheSlot）里才算（卡顿）：缓存 / 下载时每下好一段 Precache 就写一次，以前在 MovieDetailView 的 body 里读，
    /// 每写一次整页（连同「更多同类型」那一遍全片库排序）都跟着重算，滑着滑着隔一会儿顿一下
    var precache: DetailPrecacheSource? = nil
    /// 下载角标看哪一部（电影才有）：在下载 / 下好了，那一行信息的右端一颗角标
    var downloadPath: String? = nil
    /// 「放哪个版本」那一行（几份文件、几处都有的电影才有）：那一行信息的下面
    var versions: AnyView? = nil
    /// 换掉「播放」的那一块（片库里没有的那部：「请求添加」按钮 / 五步进度卡，RequestViews.swift）
    var customAction: AnyView? = nil
    /// iPhone Duo「侧边一列」：弧形菜单的「+」顶替「…」（用户要求），这一行只留出那一格、把它的框记下来
    var arcAnchor: DetailArcAnchor? = nil
    /// 滚到「更多××」那儿了（外接的影片这时才去问服务器）
    var onReachRelated: (() async -> Void)? = nil
    /// 分集那一段（电影没有）：拿到当前宽度的版面尺寸再排
    @ViewBuilder var episodes: (DSMetrics) -> Episodes

    /// 头部画面底边的主色：整页跟着染（DetailPalette）
    @State private var edge: UIColor?
    /// 长按「播放」刚变成了输入框：松手那一下不再当成「播放」
    @State private var heldPlay = false
    /// 「播放」变成了 @ 输入框（里面的字和图标交叉淡入淡出）
    @State private var inviting = false
    /// 输入框那一层盖在「播放」上面（变回去的动画放完才拿掉）
    @State private var inviteOverlay = false
    /// 「播放」那颗胶囊多大：输入框和它一样大
    @State private var playSize: CGSize = .zero
    /// 弱网时「播放」换成了「预先画面质量处理」那一行（没有按住邀请）：一起看的提示这时不出
    @State private var precacheRowShown = false
    @State private var castSheet: CastSheetRequest?
    /// 点开的是第几张剧照（全屏大图，从那张卡上放大出来）
    @State private var stillPick: DetailStillPick?
    @Namespace private var stillsNS
    /// 演员名单里点的那一位：收起弹层以后推进去
    @State private var personPush: CastMember?
    /// 字标粒子转场（用户要求：往下滚，头部大字标化成粒子飞进顶上那条，往回滚原路拼回来）：进度和两个框放在一个小对象里，
    /// 每一帧只让读它的几小块（粒子层、钉住的条、头部字标）重画，整页不跟着每帧重算
    @State private var motion = DetailLogoMotion()
    /// 处理好的字标图（和 LogoImage 同一条管线、同一份缓存）：粒子从它的形状和颜色上取样，条里的小字标也画它；没有就是以前的样子
    @State private var logoImage: UIImage?
    /// logoImage 是哪一枚字标的（回到这一页时同一枚就不重取，见 loadLogo）
    @State private var logoImageURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            // 横着的一排（简介卡、分集、预告片、演员）一直铺到侧边那一列底下
            let m = DSMetrics(width: geo.size.width, leadingInset: insets.leading, trailingInset: insets.trailing, height: geo.size.height)
            // 整个窗口：把顶上的状态栏 / 导航栏、底下的标签栏、侧边那一列加回来（画面从屏幕最顶上开始、连同侧边那一列一起平铺）
            let fullH = geo.size.height + insets.top + insets.bottom
            let fullW = geo.size.width + insets.leading + insets.trailing
            let heroH = Self.heroHeight(width: fullW, height: fullH)
            // 系统栏压住的那一截（展开横拿、外屏时栏在侧边一列，顶上几乎没有：D5、D6）
            let barBottom = geo.safeAreaInsets.top
            // 「播放」那一行滚到顶上那条底下时，顶上钉住一条：海报、片名、「播放」（参考图）
            let pinAt: CGFloat = heroH - 32 - 52 - barBottom - 66
            let palette = DetailPalette.from(edge)
            // 头部字标实际画多大（和 LogoImage 同一个算法）；条里那一格是它的 42%，同比例、同左边距（用户要求）
            let heroLogo: CGSize? = logoImage.map { Self.logoSize($0, box: Self.heroLogoBox(m)) }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hero(m, width: fullW, height: heroH, insets: insets, barBottom: barBottom)
                    // 一组一行粗体标题 + 一张卡（参考图）；分区之间同一种留白（F3、F12）
                    VStack(alignment: .leading, spacing: m.shelfGap) {
                        if Self.twoColumns(m) && hasOverview && !stats.isEmpty {
                            // iPad 宽窗口（960 点以上）：简介和影片详细信息并排两栏，不再一张 720 宽的卡、右边空一大块。
                            // 影片详细信息那一栏定宽，方块和单栏时一行四块（720 宽、间距是卡距）一样大，(720 − 3 × 卡距) / 4，约 155–162；简介那一栏拿剩下的。
                            // 以前对半分，方块撑到近 300 点见方、字缩在角上，这一栏比简介高出几百点，下面整排都被往下推。
                            // 放得下一行四块（720）、简介还剩 420 点以上（Pro 13 横拿 1376）就一行，和简介差不多高；
                            // 再窄（普通 iPad、Pro 11 横拿，简介只剩两三百点）两块一行、两行。只有一两块时两块一行本来就只一行，不撑到 720
                            let gap = (m.gutter * 2.5).rounded()
                            let statTile: CGFloat = (720 - 3 * m.gutter) / 4
                            let tileCount = [stats.release != nil, stats.runtime != nil, stats.efficiency != nil,
                                             DetailFacts.recommendation(stats.rating) != nil].filter { $0 }.count
                            let statsRow = tileCount > 2 && m.width - 2 * m.margin - gap - 720 >= 420
                            HStack(alignment: .top, spacing: gap) {
                                column(m, L("简介")) {
                                    DetailDescriptionCard(title: title, genres: genres, overview: overview ?? "",
                                                          director: director, palette: palette)
                                }
                                column(m, L("影片详细信息")) {
                                    DetailStatsGrid(stats: stats, palette: palette, wide: statsRow, spacing: m.gutter)
                                }
                                // 两块一行：两块加一道卡距（和格子里的间距同一个数，总宽和一行四块时的方块对得上）
                                .frame(width: statsRow ? 720 : statTile * 2 + m.gutter)
                            }
                            .padding(.horizontal, m.margin)
                        } else if hasOverview {
                            group(m, L("简介")) {
                                DetailDescriptionCard(title: title, genres: genres, overview: overview ?? "",
                                                      director: director, palette: palette)
                            }
                        }
                        episodes(m)
                        if !trailers.isEmpty || stills.count >= 2 { mediaSection(m) }
                        if !cast.isEmpty { castSection(m) }
                        if !stats.isEmpty && !(Self.twoColumns(m) && hasOverview) {
                            group(m, L("影片详细信息")) {
                                DetailStatsGrid(stats: stats, palette: palette, wide: m.wide, spacing: m.gutter)
                            }
                        }
                        if let related, !related.items.isEmpty {
                            group(m, related.title, route: related.route) {
                                DetailRelatedCard(related: related, palette: palette, wide: m.wide)
                            }
                        }
                        if let onReachRelated { DetailReach(key: genres, action: onReachRelated).padding(.top, -m.shelfGap) }
                    }
                    .padding(.top, 28)
                    .padding(.bottom, m.shelfGap)
                    // 下面的内容留在安全区里（卡往右滑出去时从侧边那一列底下过去）
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                }
                // 有字标转场时（用户要求：字标要能一路滚到落进条里）：页面再短也至少能滚 pinAt 那么远，
                // 进度只看滚了多远，简介、演员这些后到的内容把页面撑高时不会让停住的那一帧自己跳
                .frame(minHeight: logoImage != nil ? fullH + max(0, pinAt) : nil, alignment: .topLeading)
                // 整页的颜色：头部下面从画面的主色开始，往下慢慢沉到同色相的深色（参考图）
                .background(alignment: .top) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: heroH)
                        LinearGradient(colors: [palette.base, palette.deep], startPoint: .top, endPoint: .bottom)
                            .overlay { Seal().allowsHitTesting(false).accessibilityHidden(true) }
                            .frame(height: max(600, fullH * 1.4))
                    }
                }
            }
            .scrollIndicators(.hidden)
            .pageGround(palette.deep)
            // 画面铺到状态栏、导航栏和侧边那一列底下（F6）；字和按钮还在安全区里（F7）
            .ignoresSafeArea(edges: [.top, .horizontal])
            // 字标粒子转场的进度（用户要求：跟着滚动走，停下就停在这一帧，往回滚原路倒回去）：
            // 0 = 没滚（字标在头部原位），1 = 滚到以前钉住那条出现的位置（字标已经落进条里）。
            // 只看滚动距离、不看页面多高（停住就是同一帧）；页面短的时候上面那个最小高度保证滚得到 1，粒子不会停在半路上
            .onScrollGeometryChange(for: Double.self) { g in
                let d = g.contentOffset.y + g.contentInsets.top
                return Double(min(1, max(0, d / max(1, pinAt))))
            } action: { _, v in
                motion.setProgress(v)
            }
            // 钉在顶上的条：从上面滑下来（参考图的「取得」那一条）；片名在这条里，导航栏里不再写。
            // 滚没滚过 pinAt 的开关放在这个小修饰器里（卡顿）：以前是这一层的状态，一翻过去整页（头部、简介、分集、演员……）
            // 都要在弹簧动画那一帧里重算一遍，条滑下来（有字标时字标落定）那一下会顿
            .modifier(DetailPinnedSlide(threshold: pinAt, page: watchKey, reduceMotion: reduceMotion) { shown in
                pinnedBar(m, insets: insets, barBottom: barBottom, palette: palette, heroLogo: heroLogo, shown: shown)
            })
            // 粒子层盖在整页和顶上那条上面（用户要求：字标化成细粒子，沿一条往右鼓的弧线飞进左上角再拼好）
            .overlay {
                particleLayer(heroLogo)
            }
        }
        .background(DetailPalette.from(edge).deep)
        // 字标粒子转场要的那张图：和 LogoImage 走同一条管线（深色反白、HDR），粒子直接从字标本身取样（用户要求）
        .task(id: logoURL) { await loadLogo() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // 全部演员：一张弹层，点演员在弹层里推进去，不叠第二层（C50、C56）
        .sheet(item: $castSheet) { r in
            CastSheet(people: cast) { m in
                // 名单里点一位：先收起弹层，再在详情页这一栈里推进那位演员的个人页
                castSheet = nil
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(380))
                    personPush = m
                }
            }
        }
        // 推进去的每一页都要挂 duoHidesTabBar：以前这里没挂，iPhone Duo「侧边一列」的形态里一进演员页系统标签栏就回来了，
        // 回到详情页也不再藏，和侧边导航叠成两份（用户截图）
        .navigationDestination(item: $personPush) { m in ActorPage(member: m).duoHidesTabBar().blurPopPage() }
        // 预告片：全屏（C49、S22），由 TrailerPlayerView.present 用 UIKit 弹——好管方向：除了 iPhone 展开一律横屏（用户要求）
        // 剧照：全屏黑底的大图，从点的那张卡上放大出来、收回到那张卡上（F57）
        .fullScreenCover(item: $stillPick) { p in
            DetailStillsViewer(stills: stillShown.map { TMDBImage.url($0, "w1280") }, index: p.index)
                .navigationTransition(.zoom(sourceID: p.index, in: stillsNS))
        }
        // 离开这一页时 @ 输入框还开着（比如邀请没发成就返回了）：收起来，刚建的房间没人用就不要了
        // （以前房间悄悄留着：「一起看邀请」打开的是一个不知道哪来的等候室，收到邀请还问要不要离开它）
        .onDisappear { if inviteOverlay { endInvite(abandon: true) } }
    }

    /// 剧照浏览台里放出来的剧照（最多 12 张，和网页版一样）
    private var stillShown: [String] { Array(stills.prefix(12)) }

    private var hasOverview: Bool { !(overview ?? "").isEmpty }

    /// 钉在顶上的那一条。有字标（用户要求）：条不再整条滑下来，底色、字标、「继续播放」都跟着滚动进度走，
    /// 字标那一格是头部字标的 42%（同比例、同左边距）；没有字标（或字标图还没到手）和以前一样从上面滑下来
    @ViewBuilder
    private func pinnedBar(_ m: DSMetrics, insets: EdgeInsets, barBottom: CGFloat, palette: DetailPalette, heroLogo: CGSize?,
                           shown showTitle: Bool) -> some View {
        if let logoImage, let heroLogo {
            let slot = CGSize(width: heroLogo.width * 0.42, height: heroLogo.height * 0.42)
            let particles = logoParticles
            DetailLogoBarHost(motion: motion) { p, ready in
                // 粒子层画不出来（「减弱动态效果」、没有 Metal、框还没量到、粒子还没切好或画布出错：ready 是 DetailLogoMotion.handoff）时
                // 条里那枚跟着进度淡入，不会到 1 才突然冒出来
                DetailPinnedBar(title: title, thumb: thumb, logo: logoURL,
                                playTitle: playTitle, playDisabled: playDisabled, palette: palette,
                                topInset: barBottom, leading: insets.leading + m.margin, trailing: insets.trailing + m.margin,
                                onPlay: onPlay, logoImage: logoImage, logoSlot: slot, progress: p,
                                onLogoSlot: { r in motion.setSlot(r) }, crossFade: !(particles && ready))
            }
            .ignoresSafeArea(edges: [.top, .horizontal])
        } else {
            DetailPinnedBar(title: title, thumb: thumb, logo: logoURL,
                            playTitle: playTitle, playDisabled: playDisabled, palette: palette,
                            topInset: barBottom, leading: insets.leading + m.margin, trailing: insets.trailing + m.margin,
                            onPlay: onPlay)
                // 「减弱动态效果」时只淡入淡出、不从上面滑下来（F59；以前只换了曲线，照样滑 100 多点）
                .offset(y: showTitle || reduceMotion ? 0 : -(barBottom + 90))
                .opacity(showTitle ? 1 : 0)
                .allowsHitTesting(showTitle)
                .accessibilityHidden(!showTitle)
                .ignoresSafeArea(edges: [.top, .horizontal])
        }
    }

    /// 字标的粒子层：铺满整个窗口，不接手势、旁白不念；「减弱动态效果」或画不出来时不放粒子（两枚字标交叉淡入淡出），没有字标就没有这一层
    @ViewBuilder
    private func particleLayer(_ heroLogo: CGSize?) -> some View {
        if let logoImage, let heroLogo, logoParticles {
            DetailLogoParticleLayer(motion: motion, image: logoImage, heroSize: heroLogo)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// 放不放粒子（用户要求的字标粒子转场）：没开「减弱动态效果」、这台设备有 Metal、字标图能取样（粒子层要 CGImage）。
    /// 放不了就是两枚真字标跟着进度交叉淡入淡出：头部字标不会在半路上藏起来却没有粒子顶上
    private var logoParticles: Bool {
        !reduceMotion && DetailLogoGPU.available && logoImage?.cgImage != nil
    }

    /// 这一页的字标地址（头部、条里、粒子层都是这一张）；没有字标是 nil
    private var logoURL: URL? { art?.logo.flatMap { $0.isEmpty ? nil : TMDBImage.url($0, "w500") } }

    /// 取处理好的字标图：和 LogoImage 同一套步骤（原图 → 判明暗 → 字标管线），都命中同一份缓存，不多走网络。
    /// 取不到就一直是 nil：整页照以前的样子（条整条滑下来）
    private func loadLogo() async {
        guard let url = logoURL else { logoImage = nil; logoImageURL = nil; return }
        // .task 每回到这一页都会再跑一遍：这一枚字标图已经在手就不换。内存里那份被清过的话拿回来的是另一张，
        // 粒子层得重切一遍，这段时间里只能交叉淡入淡出
        if logoImage != nil, logoImageURL == url { return }
        LogoHDR.prepare()
        if let d = LogoTone.shared.cached(url), let hit = ImagePipeline.shared.cachedLogo(url, ink: d) {
            setLogoImage(hit, for: url)
            return
        }
        guard await ImagePipeline.shared.image(url, maxPixel: ImagePipeline.logoPixel) != nil, !Task.isCancelled else { return }
        let d = await LogoTone.shared.ink(url)
        let img = await ImagePipeline.shared.logo(url, ink: d)
        guard !Task.isCancelled else { return }
        setLogoImage(img, for: url)
    }

    private func setLogoImage(_ img: UIImage?, for url: URL) {
        logoImage = img
        logoImageURL = img == nil ? nil : url
        // 设备日志里看得出这一页为什么没有粒子（用户真机「详情页海报 logo 没有粒子特效」）：只记三个开关，不记片名、地址
        if let img, reduceMotion || !DetailLogoGPU.available || img.cgImage == nil {
            Perf.log("detail logo: particles off (reduce motion \(reduceMotion), metal \(DetailLogoGPU.available), bitmap \(img.cgImage != nil))")
        }
    }

    /// 头部字标那一格：高（展开 96、折起 72）和最宽（屏宽七成、最多 360）
    static func heroLogoBox(_ m: DSMetrics) -> (height: CGFloat, maxWidth: CGFloat) {
        (m.wide ? 96 : 72, min(m.width * 0.7, 360))
    }

    /// 字标实际画出来多大：和 LogoImage 同一个算法（统一高度，超出最宽才按宽收）
    static func logoSize(_ image: UIImage, box: (height: CGFloat, maxWidth: CGFloat)) -> CGSize {
        let aspect = max(0.1, image.size.width / max(1, image.size.height))
        let h = min(box.height, box.maxWidth / aspect)
        return CGSize(width: h * aspect, height: h)
    }

    /// iPad 宽窗口（960 点以上）：简介、影片详细信息并排
    /// 960 点（不是 1100）：13 寸横拿时侧边栏占去约 320 点，详情页只剩约 1050 点宽，1100 的门槛会把最大的 iPad 排成单栏（CI 截图）；
    /// 960 时简介那一栏仍有约 460 点（右边 2×2 的影片详细信息 354 点）
    static func twoColumns(_ m: DSMetrics) -> Bool {
        UIDevice.current.userInterfaceIdiom == .pad && m.width >= 960
    }

    // MARK: 头部

    /// 头部一样高（用户要求：统一高度，比画面稍高）：竖着的屏九成屏高，横着的屏九成二；画面只占上面那一截
    static func heroHeight(width w: CGFloat, height h: CGFloat) -> CGFloat {
        // iPad：竖拿约三分之二、横拿约八成屏高（满屏的头部在 11 / 13 寸上太高，往下滑半天才到简介）
        if UIDevice.current.userInterfaceIdiom == .pad { return max(420, (h * (h > w ? 0.66 : 0.78)).rounded()) }
        return max(420, (h * (h > w ? 0.9 : 0.92)).rounded())
    }

    /// 左下那一列字（字标格 + 一行信息 + 按钮）大约多高
    static func blockHeight(_ m: DSMetrics) -> CGFloat { m.wide ? 192 : 168 }

    private func hero(_ m: DSMetrics, width: CGFloat, height: CGFloat, insets: EdgeInsets, barBottom: CGFloat) -> some View {
        // 头部比宽还高就用竖版全屏图，否则用 16:9（和首页头图同一条规则：S15）。
        // 画面连同下段那一截渐进式模糊，刚好收在字标上沿（用户要求：模糊落在字标上方那条线上）：
        // 字块离底 32、高 blockHeight，画面底边比字块顶边低 16（字标在格子里靠下放，看得见的上沿还要再低一点）
        let tall = height > width
        let imageH = min((height * 0.85).rounded(), max((height * 0.5).rounded(), (height - 32 - Self.blockHeight(m) + 16).rounded()))
        let pick = art.flatMap { tall ? ($0.tall ?? $0.wide) : ($0.wide ?? $0.tall) }
        // 字块的顶边从栏底下 40 点开始淡，升到栏底上方 40 点时淡完（没滚动时字块离栏底远得多，是全亮的）
        let fadeFrom = barBottom - 40
        // 按住「播放」变成的 @ 输入框开着时不淡：键盘升起来会把输入框推到上面，字块一淡，输入框跟着发灰（用户真机 2026-12-18）
        let hold = inviteOverlay
        return ZStack(alignment: .bottomLeading) {
            DetailHeroBackdrop(url: TMDBImage.url(pick, "w1280"), width: width, height: height, imageHeight: imageH) { e in
                if edge != e { withAnimation(.easeInOut(duration: 0.8)) { edge = e } }
            }
                // 下拉时以底边为准撑大，填满拉出来的空隙（跟着手指走：S10）
                .stretchy()
                .accessibilityHidden(true)

            heroInfo(m)
                .padding(.leading, insets.leading + m.margin)
                .padding(.trailing, insets.trailing + m.margin)
                .padding(.bottom, 32)
                .visualEffect { c, proxy in
                    // 字块升到导航栏底下就淡出，片名交给导航栏（C12）；淡入淡出在「减弱动态效果」时也合适（F60）
                    let y = proxy.frame(in: .scrollView(axis: .vertical)).minY
                    return c.opacity(hold ? 1 : Double(max(0, min(1, (y - fadeFrom) / 80))))
                }
        }
        .frame(width: width, height: height)
    }

    /// 左下一列：字标或片名、一行信息、播放 +「…」（F1、F2）
    private func heroInfo(_ m: DSMetrics) -> some View {
        let maxW: CGFloat = m.wide ? 560 : .infinity
        let box = Self.heroLogoBox(m)
        let logoH: CGFloat = box.height
        return VStack(alignment: .leading, spacing: 12) {
            // 字标那一格：画面和字标定下来之前空着（占住位置，下面的字不跳），定了模糊淡入；以后不再换
            ZStack(alignment: .bottomLeading) {
                if let art {
                    if let logo = art.logo, !logo.isEmpty {
                        // 字标粒子转场（用户要求）：一开始往下滚（p > 0）这枚真字标就藏起来，交给粒子层（同一张图、同一个框）；
                        // 滚回顶上（p = 0）再亮出来。粒子层画不出来时不藏，跟着进度淡出。旁白照样念它（外面那层元素不跟着藏），它还是这一页的标题
                        DetailHeroLogoGate(motion: motion, active: logoImage != nil, crossFade: !logoParticles) {
                            LogoImage(url: TMDBImage.url(logo, "w500"), height: logoH, alignment: .leading,
                                      fallback: title, maxWidth: box.maxWidth)
                        }
                        // 量它在窗口里的框：粒子从这里出发（跟着页面往上走）。
                        // 字标已经落进条里、这一块又滚出了屏幕顶上（在看演员、分集）时不再每帧写：粒子层不跟着整页滚动重算；
                        // 滚回来一露头就接着写（那时进度还是 1，粒子层要用它之前已经是新的）
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { r in
                            if motion.progress >= 1, r.maxY < 0, r.size == motion.heroBox.size { return }
                            motion.setHeroBox(r)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(title)
                        .accessibilityAddTraits(.isHeader)
                        // 透明底的模糊淡入：不透明的模糊会把字标四周的透明糊成一块黑框（「字标闪一下」）
                        .transition(.dsBlurFadeClear())
                    } else {
                        Text(title)
                            .font(.largeTitle.bold())
                            .foregroundStyle(.white)
                            .lineLimit(3)
                            .accessibilityAddTraits(.isHeader)
                            .transition(.dsBlurFadeClear())
                    }
                } else {
                    Color.clear.frame(height: logoH)
                }
            }
            .animation(.easeInOut(duration: 0.6), value: art)
            // 一行信息；这一部在下载 / 下好了，右端一颗下载角标（用户要求：详情页合适的角落）
            if !metaLine.isEmpty || downloadPath != nil {
                HStack(alignment: .center, spacing: 8) {
                    if !metaLine.isEmpty {
                        Text(metaLine)
                            .font(.subheadline)
                            .foregroundStyle(DSInk.secondary)
                            // 大字号时折成两行，不截掉片长、评分（Dynamic Type）
                            .lineLimit(2)
                            // 旁白不念「黑星」和间隔号：「爱情，2024，1 小时 38 分钟，评分 7.0」
                            .accessibilityLabel(DetailText.spoken(metaLine))
                    }
                    Spacer(minLength: 8)
                    if let downloadPath { DownloadBadge(path: downloadPath, size: 24) }
                }
            }
            if let versions { versions.transition(.opacity) }
            HStack(spacing: 12) {
                if let customAction {
                    customAction
                } else if let precache {
                    // 网络不好 / 网络速度低于 50%：「预先画面质量处理」，按了变成「立即播放」+ 右边一颗圆形进度钮（用户要求）；
                    // 都不是就是平常的「播放」。读 Precache 的只有这一格（卡顿）
                    DetailPrecacheSlot(state: precache.make) { p in
                        PrecachePlayRow(precache: p, wide: m.wide, playID: playID, playDisabled: playDisabled, onPlay: onPlay)
                            // 这一行没有「按住邀请」：它在的时候下面那句一起看的提示不出
                            .onAppear { precacheRowShown = true }
                            .onDisappear { precacheRowShown = false }
                    } fallback: {
                        playButton(m)
                    }
                } else {
                    playButton(m)
                }
                // 「…」里是「从头播放」（有进度才有）、「在其他设备上播放」（有别的设备能放才有）和「分享」（只有自己服务器上的；片库里的不再有「分享」「复制直链」这类站外操作）。
                // iPhone Duo「侧边一列」时这一格让给弧形菜单的「+」（一直在；「从头播放」挪到弧上）：只占位、记下框，「+」由那一层画
                if let arcAnchor {
                    Color.clear
                        .frame(width: 48, height: 48)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { r in arcAnchor.place(r) }
                        .accessibilityHidden(true)
                } else if onRestart != nil || onShare != nil || onRemote != nil {
                    moreMenu
                }
            }
            // 这一行的左边（「播放」的左边）：「+」展开的那条胶囊往左一直长到这里（用户要求 2026-12-18「调整长度」）
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { x in arcAnchor?.place(leading: x) }
            .padding(.top, 4)
            // 「一起看」怎么用：「播放」下面一行小字。用户要求（2026-12-21）一直在、照这句写；
            // 以前只出现 3 次、用过一次就不再出现，后来就看不到入口在哪了
            if watchInvite != nil, customAction == nil, !playDisabled, !precacheRowShown {
                WatchTip(key: watchKey)
            }
        }
        .frame(maxWidth: maxW, alignment: .leading)
    }

    /// 主操作：白色胶囊黑字（S17、C35：一页只有这一颗醒目的钮）；折起时拉满一行，展开时按字的宽度。
    /// 按住 0.4 秒（用户要求 2026-12-18）：这颗胶囊原地无缝变成同样大小的输入框，前面一个「@」，输对方的用户名或电子邮件邀请一起看
    private func playButton(_ m: DSMetrics) -> some View {
        let minW: CGFloat = m.wide ? 180 : 0
        let maxW: CGFloat? = m.wide ? nil : CGFloat.infinity
        return ZStack {
            Button {
                // 长按刚变成了输入框（或者等候室开着）：松手这一下不是「播放」
                if heldPlay || WatchLobby.isShowing {
                    heldPlay = false
                    return
                }
                onPlay()
            } label: {
                Label(playTitle, systemImage: playIcon)
                    .lineLimit(1)
                    .frame(minWidth: minW, maxWidth: maxW)
            }
            .buttonStyle(.dsPlay)
            .disabled(playDisabled)
            // @ 输入框盖在上面时藏起来：外面的淡出是一层一层分别淡的，底下这颗「▶ 继续播放」会从输入框里透出来，和提示字叠在一起（用户真机 2026-12-18）。
            // 输入框那一层一开始画的就是同一颗胶囊、同一行字，换手看不出来
            .opacity(inviteOverlay ? 0 : (playDisabled ? 0.5 : 1))
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.4)
                    .onChanged { _ in if heldPlay { heldPlay = false } }
                    .onEnded { _ in
                        guard watchInvite != nil, !playDisabled else { return }
                        heldPlay = true
                        beginInvite()
                    }
            )
            // 外接键盘（iPad）：空格就是「播放」（全 App 约定：空格 播放 / 暂停）
            .keyboardShortcut(.space, modifiers: [])
            .onGeometryChange(for: CGSize.self) { $0.size } action: { playSize = $0 }
            .allowsHitTesting(!inviteOverlay)
            .accessibilityHidden(inviteOverlay)
            .modifier(WatchTogetherAction(action: playDisabled || watchInvite == nil ? nil : { beginInvite() }))
            .accessibilityIdentifier(playID)
            if inviteOverlay, let watchInvite {
                // 同一颗白胶囊（不淡入淡出，免得两层叠着时中间发灰），里面「▶ 播放」模糊淡出、「@」和光标淡入
                ZStack {
                    Label(playTitle, systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .opacity(inviting ? 0 : 1)
                        .blur(radius: inviting ? 6 : 0)
                        .scaleEffect(inviting ? 0.9 : 1)
                        .accessibilityHidden(true)
                    WatchInviteField(look: .onWhite, send: watchInvite,
                                     onClose: { endInvite(abandon: true) },
                                     onSent: { endInvite(abandon: false) })
                        .opacity(inviting ? 1 : 0)
                        .blur(radius: inviting ? 0 : 6)
                        .allowsHitTesting(inviting)
                }
                .frame(width: playSize.width > 1 ? playSize.width : nil, height: playSize.height > 1 ? playSize.height : 48)
                .background(Color.white, in: Capsule())
                .accessibilityIdentifier("detail-watch-invite")
            }
        }
    }

    /// 「播放」→ @ 输入框
    private func beginInvite() {
        guard watchInvite != nil, !inviteOverlay else { return }
        Haptics.light()
        inviteOverlay = true
        withAnimation(.smooth(duration: 0.34)) { inviting = true }
    }

    /// @ 输入框 → 「播放」。abandon：一个人都没邀请成就收起来了，刚建的房间不要了
    private func endInvite(abandon: Bool) {
        heldPlay = false
        withAnimation(.smooth(duration: 0.3)) {
            inviting = false
        } completion: {
            inviteOverlay = false
        }
        if abandon { WatchParty.shared.abandonIfUnused() }
    }

    /// 「…」：系统菜单，符号是不带圈的 ellipsis（C11、C15、C45）；底是一层 Liquid Glass，像 tvOS 没聚焦的钮（S17、C35）。
    /// 设计轮 2（并行·detail）：以前是 thinMaterial 的灰圆，在染了色的页面上发闷、按下也没有反馈；玻璃只给控件（F38），
    /// 按下是玻璃自带的回弹，和钉住那一条的「播放」、演员页的圆钮同一种。
    /// 菜单项都带 SF Symbol（F50），常用的在前（C41）；没有的项不出现
    private var moreMenu: some View {
        Menu {
            if let onRestart {
                Button(L("从头播放"), systemImage: "arrow.counterclockwise", action: onRestart)
                    .accessibilityIdentifier("detail-restart")
            }
            if let onRemote {
                Button(L("在其他设备上播放"), systemImage: "ipad.and.iphone", action: onRemote)
                    .accessibilityIdentifier("detail-remote")
            }
            if let onShare {
                Button(L("分享"), systemImage: "square.and.arrow.up", action: onShare)
                    .disabled(sharing)
                    .accessibilityIdentifier("detail-share")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.headline)
                .foregroundStyle(.white)
                .opacity(sharing ? 0 : 1)
                .frame(width: 48, height: 48)
                .overlay { if sharing { ProgressView().tint(.white) } }
                .glassEffect(.regular.interactive(), in: Circle())
                .environment(\.colorScheme, .dark)
                .contentShape(Circle())
        }
        .contentShape(.hoverEffect, Circle())
        .hoverEffect(.highlight)
        .accessibilityLabel(sharing ? L("正在准备…") : L("更多"))
        .accessibilityIdentifier("detail-more")
    }

    // MARK: 分区

    /// 一组：粗体标题（可以带「›」）+ 一张卡；卡在展开的屏上最宽 720，不拉满一整行。
    /// 标题到卡和标题到一排卡同一个距离（设计轮 2）：titleGap + 4（一排卡上下各垫 4），折起 16、展开 20
    private func group<Content: View>(_ m: DSMetrics, _ title: String, route: Route? = nil,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: m.titleGap + 4) {
            DetailGroupTitle(title: title, route: route)
            content()
                .frame(maxWidth: 720, alignment: .leading)
        }
        .padding(.horizontal, m.margin)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 并排两栏里的一栏：标题 + 卡。影片详细信息那一栏外面给定宽，简介这一栏拿剩下的（外面那一层管左右边距）
    private func column<Content: View>(_ m: DSMetrics, _ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: m.titleGap + 4) {
            DetailGroupTitle(title: title, route: nil)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// 预告片与剧照（用户要求：两样现在是同一种卡，合成一组、不再分开，同一横排里用间距分开）：
    /// 先是预告片（点一张全屏放，从这一段开始，左右滑换下一段），隔一段宽一点的空（卡间距的 2.5 倍），再是剧照（点一张全屏看大图，
    /// 从这张卡上放大出来）。卡都是 16:9、字压在渐进式模糊上（DSMediaCard），剧照两张以上才放、最多 12 张。
    /// 那段空放在最后一张预告片的右边：滑到剧照时第一张剧照照样停在左边线上。
    /// 修（用户截图：这一排中间空出一张卡的位置、停的位置不对）：以前两样各一个 ForEach、都拿序号当 id，预告片 0 号和剧照 0 号
    /// 在同一个 LazyHStack 里撞了 id——「第 1 幕」那张根本不画出来，按卡对齐的停位也跟着算错。现在一个 ForEach，id 是「t0」「s0」这样分开的
    private func mediaSection(_ m: DSMetrics) -> some View {
        let shown = stills.count >= 2 ? stillShown : []
        // 不叫 title：会把这一页的片名（self.title，全屏预告片的标题要用它）挡住
        let sectionTitle = DetailText.mediaTitle(trailers, stills: !shown.isEmpty)
        // 全屏预告片只放得了 Apple TV 的；用户服务器上的交给播放器
        let apple = trailers.filter { $0.path == nil }
        let groupGap = (m.gutter * 1.5).rounded()
        let items = trailers.indices.map { DetailMediaItem.trailer($0) } + shown.indices.map { DetailMediaItem.still($0) }
        return DSSection(title: sectionTitle, metrics: m) {
            DSShelf(metrics: m) {
                ForEach(items) { item in
                    switch item {
                    case .trailer(let i):
                        let t = trailers[i]
                        DetailTrailerCard(trailer: t, art: t.image ?? (trailerArt.isEmpty ? nil : trailerArt[i % trailerArt.count]),
                                          metrics: m, onPlay: {
                                              if let path = t.path {
                                                  PlayerCoordinator.shared.play(PlayRequest(path: path, name: t.title ?? title, title: title, subtitle: t.title, artwork: t.image), model: model)
                                              } else {
                                                  TrailerPlayerView.present(movieTitle: title, trailers: apple, start: apple.firstIndex(of: t) ?? 0)
                                              }
                                          })
                            .padding(.trailing, i == trailers.count - 1 && !shown.isEmpty ? groupGap : 0)
                    case .still(let i):
                        DetailStillCard(art: TMDBImage.url(shown[i], "w1280"), title: L("第 \(i + 1) 幕"), detail: L("剧照", "one"),
                                        metrics: m) { stillPick = DetailStillPick(index: i) }
                            .matchedTransitionSource(id: i, in: stillsNS)
                    }
                }
            }
        }
    }

    /// 演员：标题「演员 ›」点开全部名单；下面一排圆形照片（T21 monogram），点一位直接看那一位。
    /// 标题到照片和「预告片」「剧照」一样是 titleGap（设计轮 2：以前 6，比别的分区挤 6–10 点）
    private func castSection(_ m: DSMetrics) -> some View {
        let d = (m.posterWidth * 0.86).rounded()
        return VStack(alignment: .leading, spacing: m.titleGap) {
            DetailLinkHeader(title: L("演员"), metrics: m, id: "cast-link") {
                // 和点开简介一样，弹层出来时一下轻触感
                Haptics.light()
                castSheet = CastSheetRequest(start: nil)
            }
            DSShelf(metrics: m) {
                ForEach(Array(cast.prefix(20).enumerated()), id: \.offset) { i, c in
                    // 点一位：推进这位演员的个人页（从这张圆照片上放大出来）
                    ZoomLink(route: .person(c), slot: "cast-\(i)") {
                        DetailMonogram(member: c, diameter: d, metrics: m)
                    }
                    // iPad 指针：悬停时整个人（照片 + 名字）浮起一点
                    .hoverEffect(.lift)
                    // 长按 / 右键（HIG：常用的下一步放进菜单）：在片库中搜这一位，和演员页的放大镜同一件事
                    .contextMenu {
                        if !c.name.isEmpty {
                            Button(L("在片库中搜索"), systemImage: "magnifyingglass") { model.searchRequest = c.name }
                        }
                    }
                    .accessibilityIdentifier("cast-card")
                }
            }
        }
    }

}

// MARK: - 字标粒子转场（用户要求：滚动驱动，头部大字标 → 顶上条里的小字标）

/// 这台设备能不能跑粒子层（有 Metal）：没有就不放粒子，两枚真字标交叉淡入淡出（用户要求：半路上字标不能凭空没了）
enum DetailLogoGPU {
    static let available: Bool = MTLCreateSystemDefaultDevice() != nil
}

/// 转场的滚动状态：DetailScaffold 在滚动 / 排版回调里写，粒子层、钉住的条、头部字标读。
/// 单独一个可观察的小对象：每一帧只有读它的那几小块重画，整页（DetailScaffold）不跟着每帧重算
@MainActor @Observable
final class DetailLogoMotion {
    /// 0 = 字标在头部原位，1 = 字标已经落进顶上的条（滚到以前钉住那条出现的位置）
    private(set) var progress: Double = 0
    /// 已经离开原位（p > 0）：头部真字标藏起来，交给粒子层。单独一个开关：头部那一块只在它翻转时重画
    private(set) var moving = false
    /// 头部字标（LogoImage 那一块，字标靠左下画在里面）在窗口里的框
    private(set) var heroBox: CGRect = .zero
    /// 顶上条里字标那一格在窗口里的框（粒子的落点）
    private(set) var slot: CGRect = .zero
    /// 两个框都量到了。没量到之前头部字标不藏（跟着进度淡出），不会半路上两头都没有。
    /// 单独一个开关：头部那一块、条只在它翻转时重画，不跟着每帧的框
    private(set) var ready = false
    /// 粒子层自己说画得出来（LogoParticleField 的 onReady：Metal 建好、粒子切好、这块画布真交出去过一帧）。
    /// 以前只看两个框量到没有：粒子层哪一步没过（用户真机 iPhone Duo），往下滚头部字标照样藏起来，粒子却没出来——字标凭空没了，
    /// 条里那枚到 1 才突然冒出来。现在没到 true 之前、或者画到一半说了 false，两枚真字标都跟着进度交叉淡入淡出
    private(set) var canvasReady = false
    /// 粒子层说画得出来的时候正滚在半路上（0 < p < 1）：等回到顶上或者落定再换成粒子，不从交叉淡入淡出半路上一下跳成粒子
    @ObservationIgnored private var canvasPending = false
    /// 「这一页在交叉淡入淡出」只记一次日志
    @ObservationIgnored private var loggedFallback = false

    /// 头部字标在 p > 0 时藏起来、条里那枚等到 1 才出来（交给粒子层）：两个框都量到了，粒子层也画得出来
    var handoff: Bool { ready && canvasReady }

    func setProgress(_ p: Double) {
        if progress != p { progress = p }
        let m = p > 0
        if moving != m {
            moving = m
            // 设备日志里看得出这一页为什么没有粒子（只记开关，不记片名）
            if m, !handoff, !loggedFallback {
                loggedFallback = true
                Perf.log("detail logo: cross-fading the real logos (frames measured \(ready), particle canvas ready \(canvasReady))")
            }
        }
        if canvasPending, p <= 0 || p >= 1 {
            canvasPending = false
            canvasReady = true
        }
    }

    /// LogoParticleField.onReady：false 马上生效（两枚真字标交叉淡入淡出）；true 在半路上就等到两头再生效
    func setCanvasReady(_ r: Bool) {
        guard r else {
            canvasPending = false
            if canvasReady { canvasReady = false }
            return
        }
        guard !canvasReady else { return }
        if progress > 0 && progress < 1 {
            canvasPending = true
        } else {
            canvasReady = true
        }
    }

    func setHeroBox(_ r: CGRect) {
        if heroBox != r { heroBox = r }
        syncReady()
    }

    func setSlot(_ r: CGRect) {
        if slot != r { slot = r }
        syncReady()
    }

    private func syncReady() {
        let r = heroBox.width > 0 && heroBox.height > 0 && slot.width > 0 && slot.height > 0
        if ready != r { ready = r }
    }
}

/// 头部的真字标：p > 0 时藏起来（粒子层在画同一张图）；不放粒子（「减弱动态效果」、画不了）或粒子层还画不出来
/// （框没量到、粒子还在切、画布出错）时不藏，跟着进度淡出（条里那枚同时淡入）
private struct DetailHeroLogoGate<Content: View>: View {
    let motion: DetailLogoMotion
    /// 转场开着（字标图到手了）；没开就和以前一样一直显示
    let active: Bool
    /// 不放粒子：两枚真字标交叉淡入淡出
    let crossFade: Bool
    let content: Content

    init(motion: DetailLogoMotion, active: Bool, crossFade: Bool, @ViewBuilder content: () -> Content) {
        self.motion = motion
        self.active = active
        self.crossFade = crossFade
        self.content = content()
    }

    var body: some View {
        content.opacity(shown)
    }

    private var shown: Double {
        guard active else { return 1 }
        if crossFade || !motion.handoff { return 1 - motion.progress }
        return motion.moving ? 0 : 1
    }
}

/// 有字标时钉住的那一条：按当下的进度现做（只有这一小块每帧重画）；第二个参数是粒子层画不画得出来
/// （两个框量到了、粒子层也说画得出来：DetailLogoMotion.handoff）
private struct DetailLogoBarHost: View {
    let motion: DetailLogoMotion
    let bar: (Double, Bool) -> DetailPinnedBar

    var body: some View {
        let p = motion.progress
        bar(p, motion.handoff)
            // 字标落定、「继续播放」出齐了才接手势、旁白才念这一条（没有字标时是看钉住那条有没有出来）
            .allowsHitTesting(p >= 1)
            .accessibilityHidden(p < 1)
    }
}

/// 钉住那一条的开关：滚过 threshold（DetailScaffold 的 pinAt）就是 true。只有这个修饰器跟着开关重算（卡顿），滚动区里的内容不动；
/// 有字标转场时条不看它（跟着进度走），翻过去也不会连累整页
private struct DetailPinnedSlide<Bar: View>: ViewModifier {
    let threshold: CGFloat
    /// 这一页是哪一部（路径）：顶上的下载弹窗要知道停在谁的详情页、顶上空不空
    let page: String?
    let reduceMotion: Bool
    let bar: (Bool) -> Bar
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.contentInsets.top > threshold
            } action: { _, v in
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.86)) { shown = v }
            }
            .overlay(alignment: .top) { bar(shown) }
            // 头部滚走、这一条钉住了：下载弹窗收小，不压着「播放」（DownloadPill.swift）
            .onAppear { if let page { DownloadPill.shared.page(page, free: !shown) } }
            .onChange(of: shown) { _, on in if let page { DownloadPill.shared.page(page, free: !on) } }
            .onDisappear { if let page { DownloadPill.shared.left(page) } }
    }
}

/// 详情页弱网预先缓存的状态，到「播放」那一格里才算（卡顿，见 DetailPrecacheSlot）。
/// 包一层、不直接放闭包：DetailScaffold 末尾的尾随闭包（分集那一段）不会被错配到这一项上
struct DetailPrecacheSource {
    let make: () -> DetailPrecache?
}

/// 「播放」那一格（电影）：弱网预先缓存时是 PrecachePlayRow，不然是平常的「播放」。
/// 在这里才算 state（卡顿）：Precache 的进度每下好一段写一次，只让这一小格跟着重画，整页不跟着重算
private struct DetailPrecacheSlot<Row: View, Fallback: View>: View {
    let state: () -> DetailPrecache?
    let row: (DetailPrecache) -> Row
    let fallback: () -> Fallback

    var body: some View {
        if let p = state() {
            row(p)
        } else {
            fallback()
        }
    }
}

/// 粒子层：从头部字标（跟着页面走的那个框）飞到条里那一格；两个框都是 SwiftUI 的 .global。
/// 框还没量到、或者粒子层还没说画得出来时进度给 0（什么都不画；头部字标这时也不藏，两枚真字标交叉淡入淡出）
private struct DetailLogoParticleLayer: View {
    let motion: DetailLogoMotion
    let image: UIImage
    /// 头部字标实际画出来的大小（在 LogoImage 那一块里靠左下）
    let heroSize: CGSize

    var body: some View {
        let box = motion.heroBox
        let slot = motion.slot
        let p = motion.progress
        let live = motion.handoff && heroSize.width > 0 && heroSize.height > 0
        let from = CGRect(x: box.minX, y: box.maxY - heroSize.height, width: heroSize.width, height: heroSize.height)
        // 画布自己的左上角也在 .global 里量（和两个框同一个坐标系）：详情页嵌在别的宿主里（导航栈、缩放转场、Duo 侧边一列）时，
        // UIKit 的窗口坐标和 SwiftUI 的 .global 可能差一截，粒子和两枚字标会整体偏出画布
        GeometryReader { g in
            LogoParticleField(image: image, from: from, to: slot, progress: live ? p : 0,
                              origin: g.frame(in: .global).origin,
                              onReady: { motion.setCanvasReady($0) })
        }
    }
}

// MARK: - 小部件

/// 详情页头部的底（用户要求）：画面铺满整个窗口宽（含 iPhone Duo 侧边那一列，不做镜像模糊），只占头部上面那一截；
/// 画面下段渐进式模糊，慢慢化进从画面底边取出来的主色（压暗到白字看得清），这块颜色铺到头部底、最后一小段融进页面的黑。
/// 画面裁好、糊好、取好色才出现，出现时模糊淡入；换图（转屏）也是模糊淡入，不会突然跳成另一张
struct DetailHeroBackdrop: View {
    let url: URL?
    let width: CGFloat
    let height: CGFloat
    let imageHeight: CGFloat
    /// 取到画面底边的主色：告诉详情页，整页跟着染（DetailPalette）
    var onEdge: (UIColor) -> Void = { _ in }
    @State private var shown: Shown?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Shown: Equatable {
        let key: String
        let art: HeroArt
        static func == (a: Shown, b: Shown) -> Bool { a.key == b.key }
    }

    /// 处理好的头部画面内存里已经有（再打开同一部片）：第一次画就直接是它，不闪底色、不再淡入
    init(url: URL?, width: CGFloat, height: CGFloat, imageHeight: CGFloat, onEdge: @escaping (UIColor) -> Void = { _ in }) {
        self.url = url
        self.width = width
        self.height = height
        self.imageHeight = imageHeight
        self.onEdge = onEdge
        if let url, let art = ImagePipeline.shared.cachedHeroArt(url, maxPixel: Self.pixels(width, imageHeight),
                                                                 aspect: width / max(1, imageHeight)) {
            _shown = State(initialValue: Shown(key: Self.key(url, width, imageHeight), art: art))
        }
    }

    private static func pixels(_ w: CGFloat, _ h: CGFloat) -> CGFloat { min(2400, max(w, h) * 3) }
    private static func key(_ url: URL?, _ w: CGFloat, _ h: CGFloat) -> String { "\(url?.absoluteString ?? "")#\(Int(w))x\(Int(h))" }

    var body: some View {
        // 画面化进去的颜色就是整页的颜色（DetailPalette.base）：头部底下和下面的卡接得上
        let tone = DetailPalette.baseColor(shown?.art.edge)
        let imgEnd = min(1, imageHeight / max(1, height))
        let key = Self.key(url, width, imageHeight)
        let ask = "\(key)@\(NetworkAuto.shared.reconnectCount)"
        ZStack(alignment: .top) {
            tone
            ZStack {
                if let s = shown {
                    Image(uiImage: s.art.image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: width, height: imageHeight)
                        .clipped()
                        .id(s.key)
                        .transition(reduceMotion ? .opacity : .dsBlurFade)
                }
            }
            .frame(width: width, height: imageHeight)
            .clipped()
            // 画面最下面那一段化进底色：和画面里那段渐进式模糊在同一截（画面高的 83% 起，到底边——也就是字标上沿），看不出接缝
            LinearGradient(stops: Self.dissolve(tone, from: imgEnd * 0.83, to: imgEnd), startPoint: .top, endPoint: .bottom)
            // 顶上浅浅压暗：状态栏和返回钮停在画面上也看得清（F34）
            LinearGradient(colors: [.black.opacity(0.38), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.18))
        }
        .frame(width: width, height: height)
        .animation(.easeInOut(duration: 0.8), value: shown?.key)
        .onAppear { if let s = shown { onEdge(s.art.edge) } }
        .onChange(of: shown?.key) { _, _ in if let s = shown { onEdge(s.art.edge) } }
        // 断网时没取到的，网回来了再取一次（海报、字标早就这样）；已经有画面的一进来就返回
        .task(id: ask) {
            guard let url else { return }
            if shown?.key == key { return }
            let aspect = width / max(1, imageHeight)
            guard let art = await ImagePipeline.shared.heroArt(url, maxPixel: Self.pixels(width, imageHeight), aspect: aspect),
                  !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.8)) { shown = Shown(key: key, art: art) }
        }
    }

    /// 由透明到底色的一段，alpha 走 smoothstep（OLED 上不起条带）
    private static func dissolve(_ c: Color, from a: CGFloat, to b: CGFloat) -> [Gradient.Stop] {
        (0...8).map { i in
            let t = CGFloat(i) / 8
            let s = t * t * (3 - 2 * t)
            return Gradient.Stop(color: c.opacity(Double(s)), location: a + (b - a) * t)
        }
    }
}

/// 一段预告片：卡上是这一段自己的画面（Apple 给了就用，没给就轮着用剧照）、片名和「▶ 2 分钟」
/// （时长 Apple 给了就用，没给就读一下这段预告片的播放列表：TrailerLength）；「•••」里是播放
/// 预告片与剧照那一排里的一张卡。两样在同一个 LazyHStack 里，id 必须分开（「t0」「s0」）：以前都用序号，同号的撞了，剧照不出来
enum DetailMediaItem: Identifiable, Hashable {
    case trailer(Int)
    case still(Int)

    var id: String {
        switch self {
        case .trailer(let i): return "t\(i)"
        case .still(let i): return "s\(i)"
        }
    }
}

enum DetailMediaArt {
    /// 预告片卡轮着用的画面（Apple 没给这段预告片画面时）。剧照现在和预告片在同一排，第一张预告片不能再借第一张剧照
    /// （用户截图：同一张图在这一排里出现两次）：先用无字的横版背景，再用剧照那一段放不下的（第 shown + 1 张起），
    /// 最后才从剧照末尾往前借；同一张只用一次
    static func trailerArt(wide: String?, stills: [String], shown: Int = 12) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        let pool = [wide].compactMap { $0 } + Array(stills.dropFirst(shown)) + Array(stills.prefix(shown).reversed())
        for s in pool where !s.isEmpty && seen.insert(s).inserted { out.append(s) }
        return out
    }
}

/// 看不见的一条：滚到露出来了做一次；key（类型）后来才知道的，那时再做一次
private struct DetailReach: View {
    let key: [String]
    let action: () async -> Void
    @State private var reached = false

    var body: some View {
        Color.clear
            .frame(height: 1)
            .onScrollVisibilityChange(threshold: 0.01) { on in if on { reached = true } }
            .task(id: reached ? key : nil) { if reached { await action() } }
            .accessibilityHidden(true)
    }
}

struct DetailTrailerCard: View {
    let trailer: Trailer
    let art: String?
    let metrics: DSMetrics
    let onPlay: () -> Void
    @State private var seconds: Double?

    var body: some View {
        let title = trailer.title.flatMap { $0.isEmpty ? nil : $0 }
        let kind = trailer.isExtra == true ? L("花絮") : L("预告片", "one")
        DSMediaCard(art: TMDBImage.url(art, "w780"), title: title ?? kind,
                    detail: TrailerLength.label(trailer.duration ?? seconds) ?? (title == nil ? nil : kind),
                    metrics: metrics, identifier: "trailer-card", action: onPlay) {
            Button(L("播放"), systemImage: "play.fill", action: onPlay)
        }
        .task(id: trailer.hls) {
            guard trailer.duration == nil, seconds == nil, trailer.path == nil else { return }
            seconds = await TrailerLength.shared.seconds(trailer.hls)
        }
    }
}

/// 分区标题（和 DSShelfTitle 一个样子：F2、F86），整行是一颗钮，标题后面一个「›」（有去处才带：C31）
struct DetailLinkHeader: View {
    let title: String
    let metrics: DSMetrics
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            DSSectionLabel(title: title, chevron: true)
                // 点得到的高度够 44（F74），版面上收回去，和别的分区标题一样高（F12）
                .padding(.vertical, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.98))
        .hoverEffect(.highlight)
        .padding(.vertical, -10)
        .padding(.horizontal, metrics.margin)
        .accessibilityAddTraits(.isHeader)
        .accessibilityHint(L("查看全部", "hint"))
        .accessibilityIdentifier(id)
    }
}

/// 演员那一排的一位（T21 monogram：圆形照片 + 名字，角色在第二行）。
/// 圆和字都不随滑动放大（卡在排里一动不动）；字一直在，名字是要读的
struct DetailMonogram: View {
    let member: CastMember
    let diameter: CGFloat
    let metrics: DSMetrics

    var body: some View {
        let role = member.character ?? ""
        VStack(spacing: 10) {
            // 圆有近百点宽：取大一号的照片，按 点 × 屏幕倍率 要像素（F62）
            CastPhoto(member: member, size: diameter, large: true)
            VStack(spacing: 2) {
                Text(member.name.isEmpty ? L("未知演员") : member.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                // 角色和页上别的第二行同一级灰（DSInk.secondary 72%；以前是系统 .secondary，约 60%，染色的底上偏暗）
                Text(role.isEmpty ? " " : role)
                    .font(.caption)
                    .foregroundStyle(DSInk.secondary)
            }
            .lineLimit(1)
            .multilineTextAlignment(.center)
            .frame(width: diameter)
        }
        .frame(width: diameter)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([member.name.isEmpty ? L("未知演员") : member.name, role.isEmpty ? nil : L("饰 \(role)")].compactMap { $0 }.joined(separator: L("，")))
    }
}

/// 长按分集卡时的预览（C21）：剧照、「第 1 集 · 45 分钟」、集名、整段简介——卡上只放最要紧的字
struct DetailEpisodePreview: View {
    let art: URL?
    let kicker: String
    let title: String
    let overview: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color(uiColor: .systemGray5)
                .overlay { RemoteImage(url: art, maxPixel: 1000, placeholder: .clear) }
                .frame(width: 340, height: 191)
                .clipped()
            VStack(alignment: .leading, spacing: 6) {
                if !kicker.isEmpty {
                    Text(kicker)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                if let overview, !overview.isEmpty {
                    Text(overview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(width: 340, alignment: .leading)
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .environment(\.colorScheme, .dark)
    }
}

/// 详情页的几句字
enum DetailText {
    /// 「剧照」那一排：TMDB 的剧照（大图地址，没有就用缩略图的）
    static func stills(_ m: Meta?) -> [String] {
        (m?.stills ?? []).compactMap { $0.url ?? $0.thumb }.filter { !$0.isEmpty }
    }

    /// Apple TV 有预告片就用它的，没有才用用户服务器上的（没问完先不出，免得出来又换掉）；花絮接在后面
    static func trailers(_ apple: [Trailer], asked: Bool, _ own: [Trailer]) -> [Trailer] {
        let extras = own.filter { $0.isExtra == true }
        return (apple.isEmpty && asked ? own.filter { $0.isExtra != true } : apple) + extras
    }

    /// 预告片、花絮、剧照那一排叫什么
    static func mediaTitle(_ list: [Trailer], stills: Bool) -> String {
        let extras = list.contains { $0.isExtra == true }
        if list.contains(where: { $0.isExtra != true }) {
            return extras ? (stills ? L("预告片、花絮与剧照") : L("预告片与花絮")) : (stills ? L("预告片与剧照") : L("预告片"))
        }
        return extras ? (stills ? L("花絮与剧照") : L("花絮")) : L("剧照")
    }

    /// 几段字用「 · 」连起来，空的跳过
    static func line(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 给旁白念的（设计轮 2）：「 · 」换成停顿，「★ 7.5」念成「评分 7.5」（不念「黑星」「间隔号」）
    static func spoken(_ s: String) -> String {
        s.replacingOccurrences(of: "★ ", with: L("评分 ")).replacingOccurrences(of: " · ", with: L("，"))
    }

    /// 「★ 7.5」：没有评分就是 nil
    static func rating(_ r: Double?) -> String? {
        guard let r, r > 0 else { return nil }
        return String(format: "★ %.1f", r)
    }

    /// 放得了的预告片：和 AppModel.trailers(for:) 同一条规矩（订阅才看得了的不要）
    static func playable(_ t: [Trailer]?) -> [Trailer] {
        (t ?? []).filter { !$0.hls.isEmpty && !$0.hls.contains("/subscription/") }
    }
}




/// 旁白里「播放」钮多一个动作：与好友一起看（长按做不到时用；打开 @ 输入框）
private struct WatchTogetherAction: ViewModifier {
    let action: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: L("与好友一起看"), action)
        } else {
            content
        }
    }
}
