import Foundation
import UIKit

// MARK: - 小组件的数据（App 写，主屏幕小组件和「我的」里的预览读）
//
// 用户要求：「新增小组件功能并允许在设置中预览」，照 Apple TV 的继续观看小组件（小号 1 部、中号 2 部、大号顶上一张大图加几行，
// 越高行数越多）。和用户确认下来：显示继续观看（没看完的电影和剧集，最近看的在前）；一部都没有就换成片库最新加入的几部；
// 配色跟随系统浅色 / 深色；点一部打开它的详情页；预览直接放在「我的」页面里。
// App（WidgetExport.swift）把要显示的几部写成一份 shelf.json：名字、名字下面那一行、打开详情页的链接，图缩好存成 JPEG，
// 都放在 App 和小组件共用的 App Group 目录里；小组件只读，不联网。
// App Group 的名字（用户要求「允许自动 App Group 覆盖，兼容重签名」）：重签工具常常给 App Group 改名（后面接团队号、
// 或者按新的包名整个换掉），写死的名字就对不上了。所以不认死名字，自己找这个程序真正签进去的：
// 可执行文件里代码签名的权限 → embedded.mobileprovision 里的权限 → AltStore / SideStore 的 ALTAppGroups → 工程里写的名字 →
// 按新包名推的 group.<包名>；只留系统真给了目录的。App 往每一个拿得到的里面都写一份，小组件在自己拿得到的里面挑最新的一份
// （App 和小组件各自被改成什么名字都对得上）。
// 一个都拿不到（重签时 App Group 权限被去掉了）：App 退回自己的缓存目录，预览照样能看，
// 主屏幕上的小组件读不到，显示空状态（「还没有在看的影片」）。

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
    /// 片名字标（海报 logo，透明底 PNG；只有第一部有）：大号、特大的大画面上代替片名（用户要求「大卡片这个位置使用海报logo」）
    var logo: String?
    /// 打开详情页（cuven://movie/… 或 cuven://series/…）
    var link: String

    var url: URL? { URL(string: link) }
}

struct WidgetShelf: Codable, Hashable {
    var kind: WidgetShelfKind
    var items: [WidgetItem]
    var updated: Date
    /// App 里现在的界面语言（"en" / "zh-Hans"）：小组件是另一个进程，读不到 App 的设置，照这个来（L10n.adopt）。
    /// 老版本写的数据没有这一项：按系统的语言
    var lang: String?

    static let empty = WidgetShelf(kind: .continueWatching, items: [], updated: .distantPast)

    /// 系统的小组件库里预览、占位用（还没有数据时）：没有图，灰色的块。每次现算：文字跟着界面语言
    static var sample: WidgetShelf {
        WidgetShelf(kind: .continueWatching, items: [
            WidgetItem(id: "sample-1", title: L("继续观看"), line: L("剩余 48 分钟"), link: "cuven://"),
            WidgetItem(id: "sample-2", title: L("没看完的电影"), line: L("剩余 1 小时 12 分钟"), link: "cuven://"),
            WidgetItem(id: "sample-3", title: L("和剧集"), line: L("第 3 集 · 剩余 22 分钟"), link: "cuven://"),
            WidgetItem(id: "sample-4", title: L("会显示在这里"), line: L("剩余 35 分钟"), link: "cuven://"),
            WidgetItem(id: "sample-5", title: "Cuven", line: L("最新加入"), link: "cuven://"),
            WidgetItem(id: "sample-6", title: "Cuven", line: L("最新加入"), link: "cuven://")
        ], updated: Date())
    }
}

enum WidgetStore {
    /// 小组件的 kind（叫它刷新用）
    static let kind = "CuvenContinue"
    /// 工程里写的 App Group（Entitlements/*.entitlements）
    static let appGroup = "group.us.cuven.tv"
    static let shelfFile = "shelf.json"

    /// 这个程序（App 或小组件）真正能用的 App Group，按可信的先后排；空的：重签时 App Group 权限被去掉了
    static let groupIDs: [String] = {
        let key = "com.apple.security.application-groups"
        var found: [String] = []
        func add(_ value: Any?) {
            for id in (value as? [String]) ?? [] where !id.isEmpty && !found.contains(id) { found.append(id) }
        }
        add(SignedEntitlements.executable()?[key])
        add(SignedEntitlements.profile()?[key])
        add(Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups"))
        add([WidgetStore.appGroup])
        // 有的工具按新的包名起 App Group：group.<包名>（小组件的包名去掉最后一段就是 App 的）
        if let id = Bundle.main.bundleIdentifier {
            add(["group." + id])
            if Bundle.main.bundleURL.pathExtension == "appex" {
                add(["group." + id.split(separator: ".").dropLast().joined(separator: ".")])
            }
        }
        return found.filter { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil }
    }()

    /// 每个能用的 App Group 里的 Widget/ 目录
    static var sharedDirectories: [URL] {
        groupIDs.compactMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)?
                .appendingPathComponent("Widget", isDirectory: true)
        }
    }

    /// 第一个能用的共享目录。nil：主屏幕上的小组件读不到
    static var shared: URL? { sharedDirectories.first }

    /// 自己的缓存目录（App Group 一个都拿不到时，App 写在这里给预览用）
    static var fallback: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Widget", isDirectory: true)
    }

    /// App 写数据的地方：每个能用的共享目录；一个都没有就是自己的缓存目录
    static var writeDirectories: [URL] {
        let dirs = sharedDirectories
        return dirs.isEmpty ? (fallback.map { [$0] } ?? []) : dirs
    }

    /// 读图的目录：最近一次 load() 挑中的那一份所在的目录
    private static var readDirectory: URL?

    /// 在每个能读的目录里找 shelf.json，挑最新的一份（App 和小组件各自签进去的 App Group 可能不止一个）
    static func load() -> WidgetShelf? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var best: (shelf: WidgetShelf, dir: URL)?
        for dir in writeDirectories {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(shelfFile)),
                  let shelf = try? decoder.decode(WidgetShelf.self, from: data) else { continue }
            if best == nil || shelf.updated > best!.shelf.updated { best = (shelf, dir) }
        }
        readDirectory = best?.dir
        return best?.shelf
    }

    /// 读一张缩好的图（读过的记在内存里：预览滚动、小组件几种尺寸一起画时不反复读盘）
    static func image(_ name: String?) -> UIImage? {
        guard let name, !name.isEmpty, let dir = readDirectory ?? writeDirectories.first else { return nil }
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

/// 这个程序签进去的权限（不用私有接口）：
/// · executable()：可执行文件末尾的代码签名（LC_CODE_SIGNATURE 指过去的 SuperBlob）里 magic 0xfade7171 那一块 XML plist，
///   就是重签工具最后写进去的权限，最准；
/// · profile()：包里 embedded.mobileprovision（CMS 包着的 plist）的 Entitlements。
enum SignedEntitlements {
    static func executable() -> [String: Any]? {
        guard let path = Bundle.main.executablePath, let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard count > 0, (try? file.seek(toOffset: offset)) != nil else { return nil }
            return try? file.read(upToCount: count)
        }
        guard var header = read(0, 4096), header.count >= 32 else { return nil }
        var base: UInt64 = 0
        // 通用二进制（FAT_MAGIC，大端）：找 arm64 那一片
        if header.u32be(0) == 0xcafe_babe {
            let n = Int(header.u32be(4))
            for i in 0..<n where 8 + i * 20 + 20 <= header.count && header.u32be(8 + i * 20) == 0x0100_000c {
                base = UInt64(header.u32be(8 + i * 20 + 8))
                break
            }
            guard base > 0, let slice = read(base, 4096) else { return nil }
            header = slice
        }
        // 64 位 Mach-O（MH_MAGIC_64，小端）：头 32 字节，后面 ncmds 条加载命令
        guard header.count >= 32, header.u32le(0) == 0xfeed_facf else { return nil }
        let ncmds = Int(header.u32le(16))
        let sizeofcmds = Int(header.u32le(20))
        guard let commands = read(base, 32 + sizeofcmds) else { return nil }
        var offset = 32
        for _ in 0..<ncmds {
            guard offset + 16 <= commands.count else { return nil }
            let cmd = commands.u32le(offset)
            let size = Int(commands.u32le(offset + 4))
            if cmd == 0x1d {   // LC_CODE_SIGNATURE
                let dataOffset = UInt64(commands.u32le(offset + 8))
                let dataSize = Int(commands.u32le(offset + 12))
                guard let blob = read(base + dataOffset, dataSize) else { return nil }
                return entitlements(inSuperBlob: blob)
            }
            guard size > 0 else { return nil }
            offset += size
        }
        return nil
    }

    static func profile() -> [String: Any]? { provisioning()?["Entitlements"] as? [String: Any] }

    /// 同一份文件里写着签名什么时候到期（ExpirationDate；SignatureExpiry 用）。没有这份文件是 nil
    static func expiration() -> Date? { provisioning()?["ExpirationDate"] as? Date }

    private static func provisioning() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        return plist(inProfile: data)
    }

    /// CMS 里包着的那一份 plist
    static func plist(inProfile data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        return (try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any]
    }

    /// SuperBlob（大端）：magic 0xfade0cc0、长度、块数，后面每块 (类型, 偏移)；权限块 magic 0xfade7171、长度，后面是 XML plist
    private static func entitlements(inSuperBlob d: Data) -> [String: Any]? {
        guard d.count >= 12, d.u32be(0) == 0xfade_0cc0 else { return nil }
        let count = Int(d.u32be(8))
        for i in 0..<count {
            let entry = 12 + i * 8
            guard entry + 8 <= d.count else { break }
            let at = Int(d.u32be(entry + 4))
            guard at + 8 <= d.count, d.u32be(at) == 0xfade_7171 else { continue }
            let length = Int(d.u32be(at + 4))
            guard length > 8, at + length <= d.count else { continue }
            let xml = d.subdata(in: (d.startIndex + at + 8)..<(d.startIndex + at + length))
            return (try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any]
        }
        return nil
    }
}

private extension Data {
    func u32le(_ i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= count else { return 0 }
        let s = startIndex + i
        return UInt32(self[s]) | UInt32(self[s + 1]) << 8 | UInt32(self[s + 2]) << 16 | UInt32(self[s + 3]) << 24
    }

    func u32be(_ i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= count else { return 0 }
        let s = startIndex + i
        return UInt32(self[s]) << 24 | UInt32(self[s + 1]) << 16 | UInt32(self[s + 2]) << 8 | UInt32(self[s + 3])
    }
}
