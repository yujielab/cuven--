import Foundation
#if canImport(CoreSpotlight)
import CoreSpotlight
import UIKit
import UniformTypeIdentifiers
#endif

extension AppModel {
    /// 片库、用户自己服务器上的清单还没读齐时是 nil
    var spotlight: (key: String, list: @MainActor () -> [SpotlightEntry])? {
        guard metaReady, !ownVideos.isEmpty || libraryFetched, !ownSeries.isEmpty || seriesFetched, ExternalStore.shared.ready else { return nil }
        return ("\(titleKey) \(L10n.code) \(ExternalSeenFilms.shared.turn)", { self.spotlightEntries() })
    }

    /// 交给系统搜索的那些，新的在前；翻库、搜索时看到过的接在后面
    private func spotlightEntries() -> [SpotlightEntry] {
        var all: [(at: String, one: SpotlightEntry)] = []
        for v in movies {
            guard let m = meta(v) else { continue }
            all.append((v.addedKey, Self.entry(DeepLink.movie(path: v.path, tmdbID: m.id), true, title(v), [m.title, m.en, m.originalTitle], year(v), m)))
        }
        // 一部剧一条，不分季
        for s in uniqueSeries {
            let m = seriesMetas[s.path]
            let y = Int((s.year ?? "").prefix(4)) ?? Int((m?.year ?? "").prefix(4))
            all.append((s.added ?? "", Self.entry(DeepLink.series(path: s.path), false, s.displayTitle(m), [m?.title ?? s.name, m?.en, m?.originalTitle], y, m)))
        }
        let have = Set(movies.compactMap { ExternalShelf.known(meta($0)?.id) })
        return Array((all.sorted { $0.at > $1.at }.map(\.one) + ExternalSeenFilms.shared.entries(without: have)).prefix(SpotlightIndex.most))
    }

    /// 自己服务器上翻到、搜到的（ExternalStore.cards）：电影记下来
    func spotlightSaw(_ list: [Video], on s: ExternalServer) {
        ExternalSeenFilms.shared.saw(list.compactMap { v in
            guard let m = meta(v), m.isClip != true, let id = ExternalShelf.known(m.id) else { return nil }
            return (id, v.path, Self.entry(DeepLink.movie(path: v.path, tmdbID: id), true, title(v), [m.title, m.en, m.originalTitle], year(v), m))
        }, on: s)
    }

    private static func entry(_ link: URL, _ isMovie: Bool, _ title: String, _ names: [String?], _ year: Int?, _ m: Meta?) -> SpotlightEntry {
        var seen: Set<String> = [title]
        let others = names.compactMap { $0 }.filter { !$0.isEmpty && seen.insert($0).inserted }
        return SpotlightEntry(id: link.absoluteString, isMovie: isMovie, title: title, names: others, year: year, text: m?.overview.map { String($0.prefix(300)) },
                              art: [m?.poster, m?.posterClean].compactMap { $0 }.filter { !$0.isEmpty })
    }
}

extension SpotlightDoor {
    #if canImport(CoreSpotlight)
    private static let domain = "titles"

    static var system: SpotlightDoor? {
        guard CSSearchableIndex.isIndexingAvailable() else { return nil }
        return SpotlightDoor(
            put: { list in
                let items = list.map { Self.item($0.entry, $0.poster) }
                do { try await CSSearchableIndex.default().indexSearchableItems(items); return nil } catch {
                    let e = error as NSError
                    return "\(e.domain) \(e.code)"
                }
            },
            drop: { ids in
                do { try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: ids); return true } catch { return false }
            },
            wipe: {
                do { try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domain]); return true } catch { return false }
            },
            count: { await Self.count() },
            hold: {
                let task = Holding()
                task.id = UIApplication.shared.beginBackgroundTask(withName: "spotlight") { Task { @MainActor in task.end() } }
                return { task.end() }
            },
            listen: { CSSearchableIndex.default().indexDelegate = SpotlightListener.shared },
            picture: { url in OfflineArt.data(url) ?? ImagePipeline.shared.saved(url) })
    }

    @MainActor private final class Holding {
        var id = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    /// 这个 App 交给系统的里面有几部（只查得到自己的）
    private static func count() async -> Int? {
        await withCheckedContinuation { c in
            let q = CSSearchQuery(queryString: "title == \"*\"", queryContext: CSSearchQueryContext()), found = SpotlightCount(q) { c.resume(returning: $0) }
            q.foundItemsHandler = { found.add($0.count) }
            q.completionHandler = { found.end($0 == nil) }
            q.start()
            // 系统一直不吭声的不干等
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { found.end(false) }
        }
    }

    /// 类型一律写成文字：第三方 App 的条目最常用的一种，海报、简介照样显示。写成影片的，系统怎么摆没有把握
    private static func item(_ e: SpotlightEntry, _ poster: Data?) -> CSSearchableItem {
        let a = CSSearchableItemAttributeSet(contentType: .text)
        a.title = e.title
        a.displayName = e.title
        a.alternateNames = e.names
        a.keywords = e.names
        a.contentDescription = [e.year.map { String($0) }, e.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        if let poster { a.thumbnailData = ImagePipeline.decode(poster, maxPixel: 270)?.jpegData(compressionQuality: 0.7) }
        let i = CSSearchableItem(uniqueIdentifier: e.id, domainIdentifier: Self.domain, attributeSet: a)
        // 不写的话一个月就没了
        i.expirationDate = .distantFuture
        return i
    }
    #else
    static var system: SpotlightDoor? { nil }
    #endif
}

#if canImport(CoreSpotlight)
/// 查到了几部：系统在自己的线程上一批一批地给。查着的时候拿着那次查询（没人拿着它就没了），只回一次
private final class SpotlightCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0, query: CSSearchQuery?, tell: ((Int?) -> Void)?
    init(_ q: CSSearchQuery, _ t: @escaping (Int?) -> Void) { (query, tell) = (q, t) }
    func add(_ x: Int) { lock.withLock { n += x } }
    func end(_ whole: Bool) {
        let (t, x) = lock.withLock { () -> (((Int?) -> Void)?, Int) in
            defer { (tell, query) = (nil, nil) }
            return (tell, n)
        }
        t?(whole ? x : nil)
    }
}

/// 系统重建了索引、恢复过备份：它会来要
private final class SpotlightListener: NSObject, CSSearchableIndexDelegate {
    static let shared = SpotlightListener()

    func searchableIndex(_ searchableIndex: CSSearchableIndex, reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void) {
        Task { @MainActor in SpotlightIndex.shared.forgotten(nil) }
        acknowledgementHandler()
    }

    func searchableIndex(_ searchableIndex: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String], acknowledgementHandler: @escaping () -> Void) {
        Task { @MainActor in SpotlightIndex.shared.forgotten(identifiers) }
        acknowledgementHandler()
    }
}
#endif
