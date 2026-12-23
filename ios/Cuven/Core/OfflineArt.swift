import Foundation

/// 下载好的影片用得着的图（海报、剧照、字标、分集的画面）。图片缓存满了会丢、「清除缓存」会清掉，没有网时详情页就是一片灰：
/// 这几张另存一份在系统不会清的地方（不进 iCloud 备份），跟着下载来、跟着下载走（OfflineKit）。任何线程都能叫。
///
/// 一张图只存一个尺寸。原样的地址有就用它；没有网、要的是另一个尺寸时（小卡片、横竖屏、Duo 展开），拿同一张图的这一份顶上
enum OfflineArt {
    /// 一张最多这么大、一共最多这么多
    static let largest = 4 << 20, most = 240 << 20

    private static let lock = NSLock()
    private nonisolated(unsafe) static var folder: URL?
    /// 文件名 → 多大；nil = 还没看过目录里有什么
    private nonisolated(unsafe) static var files: [String: Int]?

    /// 换个地方放（测试用）
    static func move(to d: URL) { lock.lock(); folder = d; files = nil; lock.unlock() }

    /// 拿着锁叫
    private static func root() -> URL {
        if let folder { return folder }
        let d = OfflineCard.root.appendingPathComponent("art", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        folder = d
        return d
    }

    private static func all() -> [String: Int] {
        if let files { return files }
        let list = (try? FileManager.default.contentsOfDirectory(at: root(), includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let found = Dictionary(list.map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }) { a, _ in a }
        files = found
        return found
    }

    /// 同一张图的几个尺寸是同一个名字：TMDB 去掉宽度，Apple 去掉末尾「宽x高」那一段，Emby / Jellyfin 只看条目、哪种图和它的记号
    /// （换了线路，主机不一样了，还是那一张）。认不出的就是原样的地址
    static func family(_ url: URL) -> String {
        let raw = url.absoluteString
        if let r = raw.range(of: "image.tmdb.org/t/p/") { return "tmdb/" + raw[r.upperBound...].drop { $0 != "/" } }
        if raw.contains("mzstatic.com") { return url.deletingLastPathComponent().absoluteString }
        if let r = url.path.range(of: "/Items/"), url.path.contains("/Images/"),
           let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "tag" })?.value, !tag.isEmpty {
            return url.path[r.lowerBound...] + "#" + tag
        }
        return raw
    }

    static func name(_ url: URL) -> String { head(url) + PrecacheFiles.id(for: url.absoluteString) }
    private static func head(_ url: URL) -> String { PrecacheFiles.id(for: family(url)) + "-" }

    /// 就是这个地址的，或者同一张图的另一个尺寸：有一份就够了
    static func has(_ url: URL) -> Bool {
        let h = head(url)
        lock.lock(); defer { lock.unlock() }
        return all().keys.contains { $0.hasPrefix(h) }
    }

    /// 就是这个地址的
    static func data(_ url: URL) -> Data? {
        let n = name(url)
        return read { $0[n] == nil ? nil : n }
    }

    /// 同一张图，不管多大：最大的那一份。取不到网上的才用它
    static func near(_ url: URL) -> Data? {
        let h = head(url)
        return read { $0.filter { $0.key.hasPrefix(h) }.max { $0.value < $1.value }?.key }
    }

    private static func read(_ pick: ([String: Int]) -> String?) -> Data? {
        lock.lock()
        let l = all(), d = root(), n = l.isEmpty ? nil : pick(l)
        lock.unlock()
        return n.flatMap { try? Data(contentsOf: d.appendingPathComponent($0)) }
    }

    /// 存一张。太大的、放满了的不存
    @discardableResult static func keep(_ data: Data, for url: URL) -> Bool {
        guard !data.isEmpty, data.count <= largest else { return false }
        lock.lock(); defer { lock.unlock() }
        guard all().values.reduce(0, +) + data.count <= most,
              (try? data.write(to: root().appendingPathComponent(name(url)), options: .atomic)) != nil else { return false }
        files?[name(url)] = data.count
        return true
    }

    /// 只留这几张（同一张图的哪个尺寸都算）
    static func sweep(keeping urls: [String]) {
        let heads = Set(urls.compactMap { URL(string: $0) }.map(head))
        lock.lock(); defer { lock.unlock() }
        for n in all().keys where !heads.contains(String(n.prefix { $0 != "-" }) + "-") {
            try? FileManager.default.removeItem(at: root().appendingPathComponent(n))
            files?[n] = nil
        }
    }
}
