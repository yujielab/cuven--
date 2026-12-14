import Foundation
import UIKit

// MARK: - 小组件的数据（App 写，主屏幕小组件和「我的」里的预览读）
//
// 用户要求：「新增小组件功能并允许在设置中预览」，照 Apple TV 的继续观看小组件（小号 1 部、中号 2 部、大号顶上一张大图加几行，
// 越高行数越多）。和用户确认下来：显示继续观看（没看完的电影和剧集，最近看的在前）；一部都没有就换成片库最新加入的几部；
// 配色跟随系统浅色 / 深色；点一部打开它的详情页；预览直接放在「我的」页面里。
// App（WidgetExport.swift）把要显示的几部写成一份 shelf.json：名字、名字下面那一行、打开详情页的链接，图缩好存成 JPEG，
// 都放在 App 和小组件共用的 App Group 目录里；小组件只读，不联网。
// App Group 的名字：AltStore / SideStore 重签时会改名（后面接上开发者团队号），新名字写在 Info.plist 的 ALTAppGroups 里，先看它。
// 共享目录拿不到（重签时 App Group 权限没带上）：App 退回自己的缓存目录，「我的」里的预览照样能看，
// 主屏幕上的小组件读不到，显示「打开 Cuven」。

enum WidgetShelfKind: String, Codable, Hashable {
    /// 继续观看
    case continueWatching
    /// 片库最新加入（一部没看完的都没有时）
    case newest
}

/// 小组件里的一部片
struct WidgetItem: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    /// 名字下面那一行（「第 3 集 · 剩余 22 分钟」「最新加入 · 2024」）
    var line: String
    /// 16:9 的小图（带片名排版的那种；共享目录里的文件名）
    var image: String?
    /// 没有字的大画面（大号顶上那张，只有第一部有）
    var hero: String?
    /// 打开详情页（cuven://movie/… 或 cuven://series/…）
    var link: String

    var url: URL? { URL(string: link) }
}

struct WidgetShelf: Codable, Hashable {
    var kind: WidgetShelfKind
    var items: [WidgetItem]
    var updated: Date

    static let empty = WidgetShelf(kind: .continueWatching, items: [], updated: .distantPast)

    /// 系统的小组件库里预览、占位用（还没有数据时）：没有图，灰色的块
    static let sample = WidgetShelf(kind: .continueWatching, items: [
        WidgetItem(id: "sample-1", title: "继续观看", line: "剩余 48 分钟", link: "cuven://"),
        WidgetItem(id: "sample-2", title: "没看完的电影", line: "剩余 1 小时 12 分钟", link: "cuven://"),
        WidgetItem(id: "sample-3", title: "和剧集", line: "第 3 集 · 剩余 22 分钟", link: "cuven://"),
        WidgetItem(id: "sample-4", title: "会显示在这里", line: "剩余 35 分钟", link: "cuven://"),
        WidgetItem(id: "sample-5", title: "Cuven", line: "最新加入", link: "cuven://"),
        WidgetItem(id: "sample-6", title: "Cuven", line: "最新加入", link: "cuven://")
    ], updated: Date())
}

enum WidgetStore {
    /// 小组件的 kind（叫它刷新用）
    static let kind = "CuvenContinue"
    /// 工程里写的 App Group（Entitlements/*.entitlements）
    static let appGroup = "group.us.cuven.tv"
    static let shelfFile = "shelf.json"

    /// 实际的 App Group：AltStore / SideStore 重签时改过名的写在 ALTAppGroups 里
    static var groupID: String {
        if let groups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String],
           let first = groups.first(where: { !$0.isEmpty }) {
            return first
        }
        return appGroup
    }

    /// 共享目录（App Group 里的 Widget/）。nil：重签时 App Group 权限没带上，主屏幕上的小组件读不到
    static var shared: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("Widget", isDirectory: true)
    }

    /// 读写用的目录：共享目录，拿不到就是自己的缓存目录（App 里的预览照样能看）
    static var directory: URL? {
        shared ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Widget", isDirectory: true)
    }

    static func load() -> WidgetShelf? {
        guard let dir = directory, let data = try? Data(contentsOf: dir.appendingPathComponent(shelfFile)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetShelf.self, from: data)
    }

    /// 读一张缩好的图（读过的记在内存里：预览滚动、小组件几种尺寸一起画时不反复读盘）
    static func image(_ name: String?) -> UIImage? {
        guard let name, !name.isEmpty, let dir = directory else { return nil }
        let key = name as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = UIImage(contentsOfFile: dir.appendingPathComponent(name).path) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        return c
    }()
}
