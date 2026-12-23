import Foundation

/// 预告片、花絮里的一条
struct ExternalExtra: Hashable, Sendable {
    /// 条目编号：和电影一样，拿它就能放
    var key: String
    var name: String?
    /// 秒
    var duration: Double?
    /// 服务器截的画面
    var image: String?
    var isTrailer: Bool
}

/// 一位演员在这台服务器上
struct ExternalArtist: Hashable, Sendable {
    var key: String
    var name: String
    var tmdb: Int?
    var overview: String?
    /// 「1975-02-22」
    var birthday: String?
}

/// 详情页、演员页上滚到、点开才问的那几样，和下载前要敲的门
extension EmbyClient {
    // MARK: 下载

    /// 服务器专门给下载的地址：让不让由它（和前面的反代）说了算，见 ExternalSource.find。
    /// Emby 的几个版本靠 mediaSourceId 分；Jellyfin 不认它，每个版本自己就是一个条目
    func door(_ s: ExternalStream) -> URL? {
        guard let own = s.item else { return nil }
        if kind == .jellyfin { return URL(string: "\(base)/Items/\(Self.escape(s.source ?? own))/Download") }
        return URL(string: "\(base)/Items/\(Self.escape(own))/Download" + (s.source.map { "?mediaSourceId=\(Self.escape($0))" } ?? ""))
    }

    // MARK: 预告片、花絮

    /// 说有才问（ExternalMovie.trailers / extras）。剧的花絮有的版本是空的
    func extras(of item: String, trailers: Bool) async throws -> [ExternalExtra] {
        let tail = "/Items/\(Self.escape(item))/" + (trailers ? "LocalTrailers" : "SpecialFeatures"), old = "/Users/\(try account())" + tail
        var d: Data
        if kind == .jellyfin {
            // 10.8 只有老的那条，新的只留了新的
            do { d = try await call("GET", tail, [("userId", userId ?? "")], timeout: 15) } catch ExternalError.notFound { d = try await call("GET", old, timeout: 15) }
        } else {
            d = try await call("GET", old, timeout: 15)
        }
        var seen = Set<String>()
        return (try Self.decode(d) as EmbyList).items.filter { !$0.isVirtual && seen.insert($0.id).inserted }.map { i in
            ExternalExtra(key: i.id, name: i.name, duration: i.ticks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil }, image: image(i.id, "Primary", i.primary, 780), isTrailer: trailers)
        }
    }

    // MARK: 演员

    /// 按这台服务器上的编号取
    func artist(_ id: String) async throws -> ExternalArtist? {
        // 不写种类的话 4.10 说没有
        let l = try await people([("Ids", id)])
        if let one = l.first(where: { $0.key == id }) { return one }
        // 回来的全是别人：不认 Ids 的，单独取他
        guard kind != .jellyfin, !l.isEmpty, let i = try await single(id), i.type == "Person" else { return nil }
        return Self.artist(i)
    }

    /// 按 TMDB 编号找这个人。Jellyfin 不能按编号找：拿名字搜，再核编号
    func artist(tmdb: Int, name: String) async throws -> ExternalArtist? {
        // 不认这个筛选的会随便给几个人：都再对一遍
        guard kind == .jellyfin else { return try await people([("AnyProviderIdEquals", "tmdb.\(tmdb)"), ("Limit", "5")]).first { $0.tmdb == tmdb } }
        guard !TitleText.bare(name).isEmpty else { return nil }
        var l = try await people([("SearchTerm", name), ("Limit", "20")])
        // 10.8 在这里搜不出人，得去 /Persons；新的那里带重音的名字反而搜不出
        if l.isEmpty {
            let d = try await call("GET", "/Persons", [("searchTerm", name), ("Limit", "20"), ("Fields", Self.person), ("userId", userId ?? "")], timeout: 15)
            l = (try Self.decode(d) as EmbyPage).items.map(Self.artist)
        }
        return l.first { $0.tmdb == tmdb }
    }

    private func people(_ q: [(String, String)]) async throws -> [ExternalArtist] {
        let d = try await call("GET", try items(), q + [("IncludeItemTypes", "Person"), ("Recursive", "true"), ("Fields", Self.person)] + (kind == .jellyfin ? [("userId", userId ?? "")] : []), timeout: 15)
        return (try Self.decode(d) as EmbyPage).items.map(Self.artist)
    }

    /// 他在这台上的电影和剧，新的在前
    func works(of artist: String) async throws -> [ExternalTitle] {
        try await list([("PersonIds", artist), ("SortBy", "PremiereDate,ProductionYear,SortName"), ("SortOrder", "Descending")], "Movie,Series", limit: 60, patient: false).titles
    }

    private static let person = "ProviderIds,Overview,PremiereDate"

    private static func artist(_ i: EmbyItem) -> ExternalArtist {
        ExternalArtist(key: i.id, name: i.name ?? "", tmdb: i.ids["tmdb"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }, overview: i.overview,
                       birthday: date(i.premiere).map { String($0.prefix(10)) })
    }

    // MARK: 同类的

    /// 服务器觉得像的几部。没有类型的片子老版本会乱给，先看有没有类型再问
    func similar(to item: String, movie: Bool, limit: Int = 12) async throws -> [ExternalTitle] {
        _ = try account()
        let type = movie ? "Movie" : "Series"
        let d = try await call("GET", "/Items/\(Self.escape(item))/Similar", [("UserId", userId ?? ""), ("Limit", String(limit)), ("IncludeItemTypes", type), ("Fields", Self.light),
                                                                              ("EnableImageTypes", "Primary,Backdrop,Logo"), ("ImageTypeLimit", "1")], limit: Self.large, timeout: 15)
        return (try Self.decode(d) as EmbyPage).items.filter { $0.id != item }.compactMap { title($0, [type], false) }
    }
}

/// 有的接口直接给一个列表，有的包在 Items 里
private struct EmbyList: Decodable {
    var items: [EmbyItem]

    private struct Slot: Decodable {
        var item: EmbyItem?
        init(from d: Decoder) throws { item = try? EmbyItem(from: d) }
    }

    init(from d: Decoder) throws {
        items = try (try? [Slot](from: d))?.compactMap(\.item) ?? EmbyPage(from: d).items
    }
}
