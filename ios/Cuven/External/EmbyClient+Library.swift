import Foundation

/// 翻一个库时只看哪些。类型名、年份都是能叠着选的几个里有一个就算
struct ExternalFilter: Hashable, Sendable {
    /// 没看过、收藏了、4K
    var unplayed = false
    var favorite = false
    var uhd = false
    /// 剧：连载中
    var airing = false
    /// 照服务器自己的写法
    var genres: [String] = []
    var years: [Int] = []

    var isEmpty: Bool { self == ExternalFilter() }

    /// Emby 4.7～4.10、Jellyfin 10.8 以上都认这几样，叠着用也对。类型用竖线隔开：用逗号的一部都没有
    var query: [(String, String)] {
        var q: [(String, String)] = []
        if unplayed { q.append(("IsPlayed", "false")) }
        if favorite { q.append(("IsFavorite", "true")) }
        if uhd { q.append(("Is4K", "true")) }
        if airing { q.append(("SeriesStatus", "Continuing")) }
        if !genres.isEmpty { q.append(("Genres", genres.joined(separator: "|"))) }
        if !years.isEmpty { q.append(("Years", years.map(String.init).joined(separator: ","))) }
        return q
    }
}

/// 媒体服务器上不只是电影和剧的那几种：家庭视频、音乐视频、合集、收藏
extension ExternalRoot {
    /// 整台服务器上收藏了的：不是服务器上真有的一个库
    static let favorites = ExternalRoot(id: "", name: "", type: "favorites")
    var isFavorites: Bool { type == "favorites" }
    /// 放合集的那个库；一个合集
    var isSets: Bool { type == "boxsets" }
    var isSet: Bool { type == "set" }

    /// 里面装的是哪几种条目
    var kinds: String {
        switch type {
        case "movies": return "Movie"
        case "tvshows": return "Series"
        case "homevideos": return "Video"
        case "musicvideos": return "MusicVideo"
        case "boxsets": return "BoxSet"
        default: return "Movie,Series"
        }
    }

    /// 能怎么排。自己拍的没有上映日期、评分；合集里的照服务器排好的先后
    var sorts: [ExternalSort] {
        switch type {
        case "homevideos": return [.added, .name]
        case "musicvideos": return [.added, .released, .name]
        case "boxsets", "set": return []
        default: return ExternalSort.allCases
        }
    }
}

extension EmbyClient {
    /// 这个库里有哪几种类型（筛选的菜单）：服务器自己的写法
    func genres(in root: ExternalRoot) async throws -> [String] {
        var seen = Set<String>()
        return try await genreList(in: root, kinds: root.kinds).map(\.name).filter { seen.insert($0).inserted }
    }

    func genreList(in root: ExternalRoot?, kinds: String) async throws -> [(id: String, name: String)] {
        let q = [("UserId", try account())] + (root.map(\.id).flatMap { $0.isEmpty ? nil : [("ParentId", $0)] } ?? [])
            + [("IncludeItemTypes", kinds), ("Recursive", "true"), ("SortBy", "SortName"), ("EnableTotalRecordCount", "false"), ("EnableImages", "false"), ("EnableUserData", "false")]
        // 很大的库要翻一遍才知道：等不到就算了
        let p: EmbyPage = try Self.decode(try await call("GET", "/Genres", q, limit: Self.large, timeout: 8))
        return p.items.compactMap { i in i.name.map { (i.id, $0) } }
    }
}
