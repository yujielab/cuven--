import Foundation

/// 服务器自己的页面上，库以外的那几排：播放列表、它推荐的、用户在 Emby 主页上排过的；和「随机」
extension ExternalRoot {
    /// 播放列表都列在里面的那一排：不是服务器上真有的一个库
    static let playlists = ExternalRoot(id: "", name: "", type: "playlists")
    var isPlaylists: Bool { type == "playlists" }
    /// 一个播放列表；Emby 主页上的一排；一家出品方
    var isPlaylist: Bool { type == "playlist" }
    var isSection: Bool { type == "section" }
    var isStudio: Bool { type == "studio" }
}

extension EmbyClient {
    // MARK: 播放列表

    /// 有哪几个放影片的
    func playlists(at: Int, limit: Int) async throws -> ExternalPage {
        // Emby 上每个都要多问一句（见下），一页少要几个
        let p = try await ask([("SortBy", "SortName"), ("SortOrder", "Ascending"), ("Recursive", "true"), ("IncludeItemTypes", "Playlist")], at: at, limit: kind == .jellyfin ? limit : min(limit, 20))
        var l = p.items.filter { $0.type == "Playlist" && $0.name != nil && $0.media != "Audio" }
        // Emby 不说里面是影片还是歌：各看一眼有没有影片。没问成的当有
        if kind != .jellyfin {
            l = try await two(l) { i -> EmbyItem? in
                do { return try await self.ask([("ParentId", i.id), ("IncludeItemTypes", "Movie,Episode,Video,MusicVideo")], at: 0, limit: 1).count > 0 ? i : nil }
                catch ExternalError.cancelled { throw ExternalError.cancelled } catch { return i }
            }.compactMap { $0 }
        }
        return ExternalPage(sets: l.map { ExternalSet(root: ExternalRoot(id: $0.id, name: $0.name ?? "", type: "playlist"), poster: image($0.id, "Primary", $0.primary, 780)) },
                            next: p.count > 0 ? at + p.count : nil)
    }

    /// 一个播放列表里的，照列表的先后：什么都不加才是原来的先后（同一个合集，见 page）
    func playlist(_ id: String, at: Int, limit: Int) async throws -> ExternalPage {
        let p = try await ask([("ParentId", id)], at: at, limit: limit)
        return ExternalPage(titles: try await whole(p.items), next: p.count > 0 ? at + p.count : nil)
    }

    /// 列表里夹着的一集集换成那部剧，同一部只留头一个；歌、人物不要
    private func whole(_ items: [EmbyItem]) async throws -> [ExternalTitle] {
        let ids = Set(items.compactMap { $0.type == "Episode" ? $0.series : nil }), shows = ids.isEmpty ? [] : try await titles(ids.sorted(), brief: true)
        let known = Dictionary(shows.map { ($0.key, $0) }) { a, _ in a }
        var seen = Set<String>()
        return items.compactMap { i in i.type == "Episode" ? i.series.flatMap { known[$0] } : title(i, ["Movie", "Series", "Video", "MusicVideo"], false) }
            .filter { seen.insert($0.key).inserted }
    }

    // MARK: 服务器推荐的

    /// 「因为你看过《…》」：看过的不再推，凑不满三部的不出。没有这一样的服务器是空的
    func picks(in root: ExternalRoot?, limit: Int = 12) async throws -> [(name: String, titles: [ExternalTitle])] {
        struct Row: Decodable {
            var items: [EmbyItem], type: String?, name: String?
            init(from d: Decoder) throws { let f = try EmbyFields(d); (items, type, name) = (f.list("Items"), f.text("RecommendationType"), f.text("BaselineItemName")) }
        }
        let q = [("UserId", try account())] + (root.map { [("ParentId", $0.id)] } ?? [])
            + [("CategoryLimit", "2"), ("ItemLimit", String(limit)), ("Fields", Self.light), ("EnableUserData", "true"), ("EnableImageTypes", "Primary,Backdrop,Logo"), ("ImageTypeLimit", "1")]
        let l: [Row]
        do { l = try Self.decode(try await call("GET", "/Movies/Recommendations", q, limit: Self.large, timeout: 20)) } catch ExternalError.notFound { return [] }
        return l.compactMap { r in
            guard r.type == "SimilarToRecentlyPlayed", let raw = r.name else { return nil }
            let name = EmbyNaming.title(raw, year: nil).0
            var seen = Set<String>()
            let own = r.items.filter { $0.state?.played != true && $0.name != raw && seen.insert($0.id).inserted }.compactMap { title($0, ["Movie"], false) }
            return name.isEmpty || own.count < 3 ? nil : (name, own)
        }
    }

    // MARK: 随机

    /// 这个库里随便一部，照着筛的条件
    func surprise(in root: ExternalRoot, filter: ExternalFilter) async throws -> ExternalTitle? {
        var filter = filter
        if root.isFavorites { filter.favorite = true }
        return try await list([("SortBy", "Random")] + Self.place(root) + filter.query, root.kinds, limit: 1, patient: false).titles.first
    }

    // MARK: 用户自己排的主页（新的 Emby 才有）

    func sections() async throws -> [EmbySection] { try Self.decode(try await call("GET", "/Users/\(try account())/HomeSections", timeout: 10)) }

    /// 其中一排：里面有什么、怎么排都由服务器
    func section(_ id: String, at: Int, limit: Int) async throws -> ExternalPage {
        var q = [("Limit", String(limit)), ("Fields", Self.light), ("EnableUserData", "false"), ("EnableImageTypes", "Primary,Backdrop,Logo"), ("ImageTypeLimit", "1")]
        if at > 0 { q.append(("StartIndex", String(at))) }
        let p: EmbyPage = try Self.decode(try await call("GET", "/Users/\(try account())/Sections/\(Self.escape(id))/Items", q, limit: Self.large, timeout: 40))
        return ExternalPage(titles: try await whole(p.items), next: p.count > 0 ? at + p.count : nil)
    }
}

/// Emby 主页上的一排是什么（HomeSections）
struct EmbySection: Decodable, Equatable {
    var id: String, name: String, custom: String?, type: String, parent: String?, collection: String

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let i = f.text("Id") else { throw ExternalError.badResponse }
        (id, name, custom, type) = (i, f.text("Name") ?? "", f.text("CustomName"), (f.text("SectionType") ?? "").lowercased())
        (parent, collection) = (f.text("ParentId"), (f.text("CollectionType") ?? "").lowercased())
    }

    /// 人自己加的：编号是一串十六进制；本来就有的写着是哪一种（latestmedia_3）
    var isOwn: Bool { id.count == 32 && id.allSatisfy(\.isHexDigit) }

    /// 照用户排的来列这台服务器的页面。没动过的是 nil：照原来的样子。
    /// 库都得在：主页上去掉了的那几个接在后面，不然在这里就翻不到它了
    static func arranged(_ l: [EmbySection], _ libraries: [ExternalRoot]) -> [ExternalRoot]? {
        let latest = l.filter { $0.type == "latestmedia" }.compactMap { s in libraries.first { $0.id == s.parent }?.id }
        guard l.contains(where: { $0.isOwn || $0.custom != nil }) || latest != libraries.map(\.id).filter(latest.contains) else { return nil }
        var out: [ExternalRoot] = []
        for s in l {
            if s.type == "latestmedia", !s.isOwn {
                guard var r = libraries.first(where: { $0.id == s.parent }), !out.contains(where: { $0.id == r.id }) else { continue }
                if let c = s.custom { r.name = c }
                out.append(r)
            } else if s.isOwn, !["userviews", "resume", "resumeaudio", "onnow", "nextup"].contains(s.type), !["livetv", "music", "books", "photos", "audiobooks"].contains(s.collection) {
                let name = s.custom ?? s.name
                if !name.isEmpty { out.append(ExternalRoot(id: s.id, name: name, type: "section")) }
            }
        }
        out += libraries.filter { r in !out.contains { $0.id == r.id } }
        return out
    }
}
