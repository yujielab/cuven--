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
        return ("\(titleKey) \(L10n.code)", { self.spotlightEntries() })
    }

    /// 交给系统搜索的那些，新的在前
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
        return all.sorted { $0.at > $1.at }.prefix(SpotlightIndex.most).map(\.one)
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
                do { try await CSSearchableIndex.default().indexSearchableItems(items); return true } catch { return false }
            },
            drop: { ids in
                do { try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: ids); return true } catch { return false }
            },
            wipe: {
                do { try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domain]); return true } catch { return false }
            },
            picture: { url in OfflineArt.data(url) ?? ImagePipeline.shared.saved(url) })
    }

    private static func item(_ e: SpotlightEntry, _ poster: Data?) -> CSSearchableItem {
        let a = CSSearchableItemAttributeSet(contentType: e.isMovie ? .movie : .content)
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
