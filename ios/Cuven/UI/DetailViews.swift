import SwiftUI

// MARK: - 某一年（首页「2026 ›」进来）
//
// 系统大标题「2026 年」，下面一张海报网格（T23）。不写「N 部影片」这类计数（用户要求全局去掉影片计数）：
// 电影和剧集一起，最新入库的在前；卡上只有画面（纯净画面 + 字标），卡下不写字（T20、F80）。
// 「播放 / 想看」在长按菜单里（C21、C43、C45）。

struct YearView: View {
    @Environment(AppModel.self) private var model
    let year: Int
    /// 片库的列完以后，接着列用户几台媒体服务器上这一年的
    @State private var feed: ServerFeed?

    var body: some View {
        let entries = ExternalMore.shared.following(model.homeYear(year), feed, model)
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let metrics = DSMetrics(width: geo.size.width, leadingInset: insets.leading, trailingInset: insets.trailing, height: geo.size.height)
            ScrollView {
                if entries.isEmpty, feed?.done != false {
                    ContentUnavailableView(L("没有影片"), systemImage: "film",
                                           description: Text(verbatim: L("片库中 \(year) 年上映的电影和剧集会显示在这里。")))
                        .padding(.top, 60)
                } else {
                    EntryGrid(entries: entries, metrics: metrics, slot: "year-\(year)", movieID: "year-movie", seriesID: "year-series", feed: feed)
                        // 大标题到网格、页底留多少：各页同一套（pageTop / pageBottom），以前 8 / 40
                        .padding(.top, metrics.pageTop)
                        .padding(.bottom, metrics.pageBottom)
                        .padding(.leading, insets.leading)
                        .padding(.trailing, insets.trailing)
                }
            }
            .scrollIndicators(.hidden)
            // 整页铺满（连同侧边那一列），网格留在安全区里
            .ignoresSafeArea(edges: .horizontal)
        }
        .background(Theme.bg)
        .onAppear { if feed == nil { feed = ExternalMore.shared.feed(years: [year]) } }
        .navigationTitle(Text(verbatim: L("\(year) 年")))
        .navigationBarTitleDisplayMode(.large)
    }
}
