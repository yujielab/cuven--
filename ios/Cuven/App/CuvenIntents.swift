import AppIntents
import Foundation

// MARK: - 快捷指令、Siri、操作按钮：「继续观看」「打开影片」
//
// 两个都是把 App 打开、交给点通知走的那条路（AppNav.notice → RootView.openNotice），这里不碰界面、不碰播放器。
// 影片从记在本机的那份名单里找（SpotlightIndex）：系统在后台叫起 App 来问时，片库还没读进来也答得上。
// 名字、说明是编译时抄进系统的，只能写死在这里，不能包 L()：英文在 Resources/en.lproj/Localizable.strings

struct ContinueWatchingIntent: AppIntent {
    static let title: LocalizedStringResource = "继续观看"
    static let description = IntentDescription("从上次停下的地方接着放。")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppNav.shared.notice = DeepLink.url(.resume)
        return .result()
    }
}

struct OpenTitleIntent: AppIntent {
    static let title: LocalizedStringResource = "打开影片"
    static let description = IntentDescription("打开一部电影或剧集的详情页。")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "影片")
    var target: TitleEntity?

    @MainActor
    func perform() async throws -> some IntentResult {
        // 没说是哪一部的：到搜索里去找
        AppNav.shared.notice = target.flatMap { URL(string: $0.id) } ?? DeepLink.url(.search)
        return .result()
    }
}

/// 一部电影、一部剧。编号就是打开它的链接
struct TitleEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "影片")
    static let defaultQuery = TitleQuery()

    let id: String
    let name: String
    let year: String

    var displayRepresentation: DisplayRepresentation {
        year.isEmpty ? DisplayRepresentation(title: "\(name)") : DisplayRepresentation(title: "\(name)", subtitle: "\(year)")
    }

    init(id: String, row: SpotlightNote.Row) {
        self.id = id
        name = row.title
        year = row.year.map { String($0) } ?? ""
    }
}

struct TitleQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [TitleEntity] {
        SpotlightIndex.shared.titles(ids: identifiers).map { TitleEntity(id: $0.id, row: $0.row) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [TitleEntity] {
        SpotlightIndex.shared.titles(like: string).map { TitleEntity(id: $0.id, row: $0.row) }
    }

    @MainActor
    func suggestedEntities() async throws -> [TitleEntity] {
        SpotlightIndex.shared.titles(like: "").map { TitleEntity(id: $0.id, row: $0.row) }
    }
}

struct CuvenShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ContinueWatchingIntent(),
                    phrases: ["在\(.applicationName)中继续观看", "用\(.applicationName)继续观看", "Continue watching in \(.applicationName)"],
                    shortTitle: "继续观看", systemImageName: "play.fill")
        AppShortcut(intent: OpenTitleIntent(),
                    phrases: ["在\(.applicationName)中打开影片", "用\(.applicationName)打开影片", "Open a title in \(.applicationName)"],
                    shortTitle: "打开影片", systemImageName: "film")
    }
}

extension AppModel {
    /// 接着放「继续观看」的头一部（没有网时是下载好的头一部）。没有的就停在主页
    func resumeFirst() {
        let all = continueWatching, kept = NetworkAuto.shared.offline ? all.first { Precache.shared.item(path: $0.path)?.isWhole == true } : nil
        guard let e = kept ?? all.first else { return }
        PlayerCoordinator.shared.resume(e, model: self)
    }
}
