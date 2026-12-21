import SwiftUI
import WidgetKit

// MARK: - 主屏幕小组件（Cuven 的小组件扩展）
//
// 只有一种：继续观看（没有没看完的就是片库最新加入）。画面在 Shared/WidgetViews.swift（「我的」里的预览用同一套），
// 数据在 Shared/WidgetShelf.swift：App 写进 App Group 共享目录，这里只读、不联网。
// App 那边播放进度、片库一变就叫这里刷新（WidgetCenter）；另外每小时自己再看一次。

@main
struct CuvenWidgetBundle: WidgetBundle {
    var body: some Widget {
        CuvenContinueWidget()
    }
}

struct CuvenContinueWidget: Widget {
    init() {
        // 小组件库里的名字和说明也跟 App 里选的语言走（App 写在共享数据里）
        L10n.adopt(code: WidgetStore.load()?.lang)
    }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetStore.kind, provider: CuvenShelfProvider()) { entry in
            CuvenWidgetEntryView(entry: entry)
        }
        .configurationDisplayName(L("继续观看"))
        .description(L("从上次停下的地方继续观看，或查看最新加入的影片。"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        // 大号的大画面要铺到边上：边距自己留
        .contentMarginsDisabled()
    }
}

struct CuvenShelfEntry: TimelineEntry {
    let date: Date
    let shelf: WidgetShelf
}

struct CuvenShelfProvider: TimelineProvider {
    func placeholder(in context: Context) -> CuvenShelfEntry {
        CuvenShelfEntry(date: Date(), shelf: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (CuvenShelfEntry) -> Void) {
        // 小组件库里预览：有真的就用真的，还没有就用示例
        let loaded = WidgetStore.load()
        L10n.adopt(code: loaded?.lang)
        if let shelf = loaded, !shelf.items.isEmpty {
            completion(CuvenShelfEntry(date: Date(), shelf: shelf))
        } else {
            completion(CuvenShelfEntry(date: Date(), shelf: context.isPreview ? .sample : .empty))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CuvenShelfEntry>) -> Void) {
        let loaded = WidgetStore.load()
        // 空状态那两句、旁白念的话是小组件自己的字：照 App 里选的语言
        L10n.adopt(code: loaded?.lang)
        let entry = CuvenShelfEntry(date: Date(), shelf: loaded ?? .empty)
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(3600))))
    }
}

struct CuvenWidgetEntryView: View {
    let entry: CuvenShelfEntry

    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            CuvenWidgetView(shelf: entry.shelf, family: family, size: geo.size)
        }
        .containerBackground(for: .widget) {
            CuvenWidgetPalette(dark: scheme == .dark).background
        }
    }
}
