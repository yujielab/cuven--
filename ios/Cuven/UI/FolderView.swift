import SwiftUI

// MARK: - 文件夹（首页最后那排「文件夹」点进来）
//
// 系统大标题（文件夹名：C13），有子文件夹先是一排文件夹卡，下面是和搜索页同一个海报网格（T23、C20）：
// 新的年份在前，同一年按片名。不再按年份分组、不用高低错落的瀑布流（T23：只用标准的排与网格），
// 也不再在画面上压片名与规格（F1：画面归画面，字在卡下）。

/// 文件夹卡：一块占位色的底（和占位卡同一套圆角、细边：设计复查）上一个 folder.fill 图标 + 左对齐的文件夹名。不用玻璃（F38），不用强调色（F32）。
/// 宽度跟着所在那一排（文件夹页里是 DSMetrics 的海报宽），图标按宽度等比放大（S1：展开是同一张卡长大）
struct FolderCard: View {
    let folder: LibraryFolder
    var width: CGFloat = 191

    var body: some View {
        SourceCard(symbol: "folder.fill", name: folder.name, width: width)
            .accessibilityLabel(L("文件夹 \(folder.name)"))
    }
}

/// 片子从哪儿来的一张卡：片库里的文件夹、自己的一台媒体服务器
struct SourceCard: View {
    let symbol: String
    let name: String
    let width: CGFloat

    var body: some View {
        // 图标放进一块和占位卡同一套的底（设计复查）：以前一个灰图标居中飘在列里，离左边线 30 多点，字也居中，
        // 和上面的标题、下面的海报都对不上
        let shape = RoundedRectangle(cornerRadius: DSRadius.card(width), style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            shape.fill(DSFill.placeholder)
                .frame(width: width, height: max(44, (width * 0.62).rounded()))
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: max(22, (width * 0.26).rounded())))
                        .foregroundStyle(DSInk.tertiary)
                }
                .overlay(shape.strokeBorder(DSFill.hairline, lineWidth: 1))
            Text(name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                // 放不下从中间省（和系统「文件」App 一样）：同一个开头的几个文件夹（「…第一季」「…第二季」）靠结尾分得出，
                // 以前从尾巴省，几张卡截成一模一样的字
                .truncationMode(.middle)
                .frame(width: width, alignment: .leading)
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
    }
}

/// 文件夹页
struct FolderView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let folder: LibraryFolder
    @State private var subfolders: [LibraryFolder] = []
    @State private var videos: [Video] = []
    @State private var loading = true
    @State private var failed: String?

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let metrics = DSMetrics(width: geo.size.width, leadingInset: insets.leading, trailingInset: insets.trailing, height: geo.size.height)
            ScrollView {
                VStack(alignment: .leading, spacing: max(16, metrics.shelfGap - 14)) {
                    if loading && subfolders.isEmpty && videos.isEmpty {
                        // 载入中：先出和真网格同样大小的占位（HIG Loading：先给东西看，不留一个转圈的空页），
                        // 取到了淡成真海报；占位不念给旁白听，只念一句「正在载入」
                        FolderSkeletonGrid(metrics: metrics)
                    } else if let failed, subfolders.isEmpty, videos.isEmpty {
                        // F87：不怪人，说怎么办（再试一次）
                        ContentUnavailableView {
                            Label(L("无法打开此文件夹"), systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(failed)
                        } actions: {
                            Button(L("重试")) { Task { await load() } }
                                .buttonStyle(.bordered)
                        }
                        .padding(.top, 40)
                    } else {
                        content(metrics)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // 大标题到第一块、页底留多少：各页同一套（pageTop / pageBottom），这一页以前还写死 8 / 40，
                // 页底比年份页、搜索页紧一截
                .padding(.top, metrics.pageTop)
                .padding(.bottom, metrics.pageBottom)
                .padding(.leading, insets.leading)
                .padding(.trailing, insets.trailing)
                // 取到了：转圈淡出、内容淡进来（以前是直接换，一整页海报「啪」地冒出来）；「减弱动态效果」时是短淡入
                .animation(DSMotion.adapt(DSMotion.fade, reduce: reduceMotion), value: loading)
            }
            .scrollIndicators(.hidden)
            // 整页铺满（连同侧边那一列）：横着的一排滑到那一列底下，网格和字留在安全区里
            .ignoresSafeArea(edges: .horizontal)
        }
        .background(Theme.bg)
        .navigationTitle(folder.name)
        .navigationBarTitleDisplayMode(.large)
        .task(id: folder.path) { await load() }
    }

    @ViewBuilder private func content(_ metrics: DSMetrics) -> some View {
        // 没有封面的不显示（与资料库同一条规矩）
        let shown = ordered(videos.filter { !model.hidden.contains($0.name) })
        if !subfolders.isEmpty {
            // 子文件夹：一排（DSShelf：卡停在左边线上，右边露出下一张一截：S8）。
            // 下面还有影片时两块各带一个标题「文件夹」「影片」（和搜索页同一个样子），一眼分得出哪块是哪块；只有文件夹时不加
            let row = DSShelf(metrics: metrics) {
                ForEach(subfolders) { f in
                    ZoomLink(route: .folder(f), slot: "folder") {
                        FolderCard(folder: f, width: metrics.posterWidth)
                    }
                    .accessibilityIdentifier("folder-card")
                }
            }
            if shown.isEmpty {
                row
            } else {
                DSSection(title: L("文件夹"), metrics: metrics) { row }
            }
        }
        if !shown.isEmpty {
            if subfolders.isEmpty {
                // 只有网格的文件夹：网格到大标题就是 pageTop（和年份页一样），不再另垫 6 点
                LibraryGrid(videos: shown, metrics: metrics, slot: "folder-grid", identifier: "folder-movie")
            } else {
                // 网格不是横排（没有横排上下那 4 点）：用 blockTitleGap，看上去和「文件夹」标题到那一排一样远（同搜索页）
                VStack(alignment: .leading, spacing: metrics.blockTitleGap) {
                    DSShelfTitle(title: L("影片", "list"), metrics: metrics)
                    LibraryGrid(videos: shown, metrics: metrics, slot: "folder-grid", identifier: "folder-movie")
                }
            }
        }
        if subfolders.isEmpty && shown.isEmpty && !loading {
            // F88：空的时候说下一步，再给一颗钮直接去做（设计轮 2（并行·library）：刚放进去的片子，重新载入就能看到）
            ContentUnavailableView {
                Label(L("没有影片"), systemImage: "folder")
            } description: {
                Text(L("此文件夹中还没有可播放的影片。"))
            } actions: {
                Button(L("重新载入")) { Task { await load() } }
                    .buttonStyle(.bordered)
            }
            .padding(.top, 40)
        }
    }

    /// 新的年份在前（没有年份的排最后），同一年按片名。
    /// 年份、片名每部先算一次再排（卡顿）：以前在比较里现算，还没取到资料的那几部每比一次都要跑一遍文件名的正则——
    /// 几百部的文件夹一次排序要跑几千遍；资料一批一批到（ensureMetas）时这一页跟着重算，每到一批顿一下
    private func ordered(_ list: [Video]) -> [Video] {
        list.map { (video: $0, year: model.year($0) ?? 0, title: model.title($0)) }
            .sorted { a, b in
                if a.year != b.year { return a.year > b.year }
                return a.title.localizedCompare(b.title) == .orderedAscending
            }
            .map(\.video)
    }

    private func load() async {
        failed = nil
        loading = true
        do {
            let r = try await model.folderContents(folder)
            subfolders = r.folders
            videos = r.videos
            loading = false
            await model.ensureMetas(for: r.videos)
        } catch {
            failed = FriendlyError.message(error)
            loading = false
        }
    }
}

/// 文件夹页载入时的占位：和 LibraryGrid 同样的列数、卡宽、行距，排两行，一屏里看得出是一面海报墙。
/// 圆角、底色、细边都和真卡一样（DSRadius.card、DSFill.placeholder、DSFill.hairline），取到了淡成真海报，版面不跳
private struct FolderSkeletonGrid: View {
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
