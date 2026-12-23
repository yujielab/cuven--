import Foundation

/// 系统那几样真的怎么做（FolderGate）
struct FolderSystem: FolderGate {
    #if canImport(Darwin)
    static let gate: FolderGate = FolderSystem()

    // 要系统连上「文件」里存着的那台共享也行；弹窗不行，这是在后台
    func resolve(_ mark: Data) throws -> (url: URL, stale: Bool) {
        var stale = false
        let u = try URL(resolvingBookmarkData: mark, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
        return (u, stale)
    }

    func bookmark(_ url: URL) throws -> Data { try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) }
    func enter(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }
    func leave(_ url: URL) { url.stopAccessingSecurityScopedResource() }

    func seed(_ url: URL) -> String {
        // 移动硬盘、共享每次挂的地方可能不一样：拿盘的编号加上盘里的路径
        guard let v = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]), let id = v.volumeUUIDString, let top = v.volume?.path, url.path.hasPrefix(top) else { return url.path }
        return id + "|" + url.path.dropFirst(top.count)
    }

    func name(_ url: URL) -> String { (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? url.lastPathComponent }

    func isAway(_ url: URL) -> Bool {
        // SF_DATALESS：iCloud 云盘、别家的网盘都这样标。看它不会引得系统去下
        var s = stat()
        if lstat(url.path, &s) == 0, s.st_flags & 0x4000_0000 != 0 { return true }
        return (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus == .notDownloaded
    }

    func fetch(_ url: URL) throws {
        do { try FileManager.default.startDownloadingUbiquitousItem(at: url) } catch {
            // 别家的网盘有的不认这个：说一声「我要读」，系统就去叫它拿来。不等
            let c = NSFileCoordinator()
            c.coordinate(with: [.readingIntent(with: url)], queue: Self.queue) { _ in withExtendedLifetime(c) {} }
        }
    }

    func isFailed(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]))?.ubiquitousItemDownloadingError != nil }

    private static let queue = OperationQueue()
    #else
    // 只有 Linux 上测的时候用：书签就是路径
    nonisolated(unsafe) static var gate: FolderGate = FolderSystem()
    func resolve(_ mark: Data) throws -> (url: URL, stale: Bool) { (URL(fileURLWithPath: String(decoding: mark, as: UTF8.self)), false) }
    func bookmark(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func enter(_ url: URL) -> Bool { true }
    func leave(_ url: URL) {}
    func seed(_ url: URL) -> String { url.path }
    func name(_ url: URL) -> String { url.lastPathComponent }
    func isAway(_ url: URL) -> Bool { false }
    func fetch(_ url: URL) throws {}
    func isFailed(_ url: URL) -> Bool { false }
    #endif
}
