import SwiftUI
import UIKit

// MARK: - 整页清单（主页分区标题「›」进来的，账户里的「继续观看」「想看」，搜索里的某一类）
//
// 四个大类、某一类、精选电影、精选剧集是合集页（`CollectionPage`：照用户给的参考图，游戏 App 的合集页）；
// 别的（想看、继续观看、最新加入……）是系统大标题（C13）+ 一张海报网格（T23）：电影和剧集一起，
// 卡上只有画面（纯净画面 + 字标），卡下不写字（T20、F80）；「播放 / 想看」在长按菜单里（C21、C43、C45）。

struct ShelfView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let shelf: Shelf
    /// 某一类：片库的列完以后，接着列用户几台媒体服务器上的
    @State private var feed: ServerFeed?
    /// 「已下载」：现在有哪几张（DownloadsWatch 写进来；nil 是第一帧，还没写）
    @State private var picks: [OfflinePick]?
    /// 「已下载」：正问要不要删的那一张
    @State private var dropping: HomeEntry?

    var body: some View {
        if shelf.blurb != nil {
            CollectionPage(shelf: shelf, entries: ExternalMore.shared.following(entries, feed, model), feed: feed)
                .onAppear { if feed == nil, case .genre(let g) = shelf { feed = ExternalMore.shared.feed(genre: g) } }
        } else {
            grid
        }
    }

    private var grid: some View {
        let entries = self.entries
        return GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let metrics = DSMetrics(width: geo.size.width, leadingInset: insets.leading, trailingInset: insets.trailing, height: geo.size.height)
            ScrollView {
                if entries.isEmpty && libraryLoading {
                    // 片库还在载入（冷启动直接到这一页）：先出和网格同样大小的占位，不先说「还没有想看的影片」——
                    // 想看、继续观看里的那几部要等片库到了才对得上
                    ShelfSkeletonGrid(metrics: metrics)
                        .padding(.top, metrics.pageTop)
                        .padding(.leading, insets.leading)
                        .padding(.trailing, insets.trailing)
                } else if entries.isEmpty {
                    // 空状态摆在看得见的那一块的正中偏上（以前钉在离顶 60 点，iPad 上大半屏空着），也留在安全区里：
                    // 折起的 Duo 上以前按整个窗口居中，偏到侧边那一列底下去了
                    emptyState
                        .frame(maxWidth: .infinity, minHeight: (geo.size.height * 0.8).rounded())
                        .padding(.leading, insets.leading)
                        .padding(.trailing, insets.trailing)
                } else {
                    EntryGrid(entries: entries, metrics: metrics, slot: "shelf-" + shelf.key,
                              movieID: "shelf-movie", seriesID: "shelf-series", downloads: isDownloads)
                        .environment(\.listsContinue, isContinueWatching)
                        .environment(\.droppingDownload, isDownloads ? $dropping : nil)
                        // 大标题到网格、页底留多少：各页同一套（pageTop / pageBottom），以前 8 / 40
                        .padding(.top, metrics.pageTop)
                        .padding(.bottom, metrics.pageBottom)
                        .padding(.leading, insets.leading)
                        .padding(.trailing, insets.trailing)
                }
            }
            .scrollIndicators(.hidden)
            // 长按菜单里「从想看移除」以后：那张卡淡出、后面的补上来，不是一下子跳过去（「减弱动态效果」时只淡入淡出）
            .animation(DSMotion.adapt(DSMotion.snap, reduce: reduceMotion), value: entries.map(\.id))
            // 整页铺满（连同侧边那一列），网格留在安全区里
            .ignoresSafeArea(edges: .horizontal)
        }
        .background(Theme.bg)
        .background { if isDownloads { DownloadsWatch(value: $picks) } }
        .modifier(DropDownloadQuestion(entry: $dropping))
        .navigationTitle(shelf.title)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            // 清除继续观看：以前是「我的 › 观看」的最后一行，用户要求放到「继续观看」这一项下（2026-12-21）
            if isContinueWatching {
                ToolbarItem(placement: .topBarTrailing) { ClearContinueButton() }
            }
        }
    }

    private var isContinueWatching: Bool {
        if case .continueWatching = shelf { return true }
        return false
    }

    private var isDownloads: Bool { shelf == .downloads }

    /// 片库还没到（载入中，或还没开始）：没问成的照常出空状态
    private var libraryLoading: Bool {
        guard model.movies.isEmpty && model.series.isEmpty else { return false }
        return model.phase == .loading || model.phase == .idle
    }

    private var entries: [HomeEntry] {
        switch shelf {
        case .newest:
            return model.movies.map { .movie($0) }
        case .picks:
            return model.todayPicks.map { .movie($0) }
        case .series:
            return model.series.map { .series($0) }
        case .watchlist:
            return model.watchlist.items.compactMap { w -> HomeEntry? in
                if w.kind == .movie, let v = model.video(path: w.key) { return .movie(v) }
                if w.kind == .series, let s = model.season(path: w.key) { return .series(s) }
                return nil
            }
        case .continueWatching:
            var seen = Set<String>()
            return model.continueWatching.compactMap { e -> HomeEntry? in
                if let sp = e.seriesPath, let s = model.season(path: sp) {
                    return seen.insert("s:" + s.path).inserted ? .series(s) : nil
                }
                if let v = model.video(path: e.path) { return seen.insert("m:" + v.path).inserted ? .movie(v) : nil }
                return nil
            }
        case .downloads:
            return model.entries(offline: picks ?? DownloadsWatch.now)
        case .genre(let g):
            // 某一类：先电影（最新入库的在前），再剧集
            return model.movies(inGenre: g).map { .movie($0) } + model.series(inGenre: g).map { .series($0) }
        case .category(let c):
            return model.categoryEntries(c)
        case .featured:
            // 主页那一排的这一批在前（每 5 小时换一批），后面是其余的、评分高的在前
            let batch = model.featuredRotation(limit: 10)
            let shown = Set(batch.map(\.path))
            return (batch + model.featuredMovies().filter { !shown.contains($0.path) }).map { .movie($0) }
        case .featuredSeries:
            return model.featuredSeries().map { .series($0) }
        case .all:
            // 电影和剧集一起，新入库的在前
            var out: [(key: String, entry: HomeEntry)] = model.movies.map { ($0.addedKey, .movie($0)) }
            for s in model.series { out.append((s.added ?? "", .series(s))) }
            out.sort { $0.key > $1.key }
            return out.map(\.entry)
        }
    }

    /// 空的时候告诉人下一步（F88），再给一颗钮直接去做：去「全部影片」挑（HIG：空状态给下一步）
    @ViewBuilder private var emptyState: some View {
        switch shelf {
        case .watchlist:
            ContentUnavailableView {
                Label(L("还没有想看的影片"), systemImage: "plus.circle")
            } description: {
                Text(L("长按海报并选择「加入想看」，影片会显示在这里。"))
            } actions: {
                browseAll
            }
        case .continueWatching:
            ContentUnavailableView {
                Label(L("没有正在观看的内容"), systemImage: "play.circle")
            } description: {
                Text(L("开始观看但还没看完的电影和剧集会显示在这里。"))
            } actions: {
                browseAll
            }
        case .downloads:
            ContentUnavailableView {
                Label(L("还没有下载的影片"), systemImage: "arrow.down.circle")
            } description: {
                Text(L("在详情页下载的电影和剧集会显示在这里。"))
            } actions: {
                browseAll
            }
        default:
            ContentUnavailableView(L("暂无影片"), systemImage: "film",
                                   description: Text(L("这一类的电影和剧集会显示在这里。")))
        }
    }

    /// 「浏览全部影片」：推进全部影片那一页
    private var browseAll: some View {
        NavigationLink(value: Route.shelf(.all)) {
            Text(L("浏览全部影片"))
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("shelf-empty-browse")
    }
}

/// 整页清单载入时的占位：和 EntryGrid 同样的列数、卡宽、行距，排两行；圆角、底色、细边和真卡一样，到了淡成真海报
private struct ShelfSkeletonGrid: View {
    let metrics: DSMetrics

    var body: some View {
        let n = metrics.gridColumns()
        let w = max(40, metrics.gridCardWidth())
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(w), style: .continuous)
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(w), spacing: metrics.gutter, alignment: .top), count: n),
                  alignment: .leading, spacing: metrics.gridRowGap) {
            ForEach(0..<(n * 2), id: \.self) { _ in
                shape.fill(DSFill.placeholder)
                    .frame(width: w, height: (w * 1.5).rounded())
                    .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
            }
        }
        .padding(.horizontal, metrics.margin)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("正在载入"))
    }
}

/// 「已下载」那一页有哪几张。单独一小块看着（卡顿）：每下好一段都要变一次，多了一张、少了一张才写给那一页
private struct DownloadsWatch: View {
    @Binding var value: [OfflinePick]?

    static var now: [OfflinePick] {
        OfflinePick.all(Array(Precache.shared.items.values), servers: Set(ExternalStore.shared.servers.map(\.id)), partial: true)
    }

    var body: some View {
        let list = Self.now
        Color.clear
            .onChange(of: list, initial: true) { _, l in
                if value != l { value = l }
            }
            .accessibilityHidden(true)
    }
}

/// 「已下载」那一页的「删除下载」先问一句；一季的是下载好的几集一起删
private struct DropDownloadQuestion: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var entry: HomeEntry?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(L("删除下载？"), isPresented: Binding(get: { entry != nil }, set: { if !$0 { entry = nil } }), titleVisibility: .visible, presenting: entry) { e in
                Button(L("删除下载"), role: .destructive) {
                    switch e {
                    case .movie(let v): Precache.shared.delete(path: v.path)
                    case .series(let s): Precache.shared.delete(series: s.path)
                    }
                }
                Button(L("取消"), role: .cancel) {}
            } message: { e in
                Text(message(e))
            }
    }

    private func message(_ e: HomeEntry) -> String {
        let device = DetailDownloadStarter.deviceName
        switch e {
        case .movie(let v):
            // 片库里没有它了的：删了就再也下不到了
            if Precache.shared.item(path: v.path)?.gone == true { return L("《\(model.title(v))》的这个版本已从片库移除，删除后不能再次下载。") }
            return L("这部影片会从这台 \(device) 上移除。之后可以再次下载。")
        case .series(let s):
            if Precache.shared.items.values.contains(where: { $0.series == s.path && $0.gone == true }) { return L("《\(s.displayTitle(model.seriesMetas[s.path]))》的这个版本已从片库移除，删除后不能再次下载。") }
            return L("这一季下载的几集会从这台 \(device) 上移除。之后可以再次下载。")
        }
    }
}

/// 「继续观看」那一页右上角的「清除」：先确认（清掉的进度找不回来：HIG），清完给一下成功触感；没有观看记录时是灰的、点不了。
/// 单独一个小视图：只有它读 model.playback.entries（放片时进度每 5 秒写一次，重算的只是这一颗钮）
private struct ClearContinueButton: View {
    @Environment(AppModel.self) private var model
    @State private var confirm = false

    var body: some View {
        Button(L("清除")) { confirm = true }
            .disabled(model.playback.entries.isEmpty)
            .accessibilityLabel(L("清除继续观看"))
            .accessibilityIdentifier("shelf-clear-continue")
            .confirmationDialog(L("要清除继续观看吗？"), isPresented: $confirm, titleVisibility: .visible) {
                Button(L("清除"), role: .destructive) {
                    model.clearContinue()
                    Haptics.success()
                    // 旁白用户看不到网格清空：念一句结果
                    UIAccessibility.post(notification: .announcement, argument: L("已清除继续观看"))
                }
                Button(L("取消"), role: .cancel) {}
            } message: {
                Text(ExternalStore.shared.servers.contains { $0.kind.isMediaServer }
                     ? L("所有影片的观看进度都会被清除，此操作无法撤销。你的服务器上的影片只从「继续观看」移除。") : L("所有影片的观看进度都会被清除，此操作无法撤销。"))
            }
    }
}
