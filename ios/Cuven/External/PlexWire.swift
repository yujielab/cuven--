import Foundation

/// Plex 回来的 JSON，和换成 Emby 那种写法的（EmbyClient+Wire 认得的）。读得一样宽松：缺了的、写成字符串的数、坏掉的一项都不让整页作废。
/// 时间：Plex 的片长、位置是毫秒，加入、看过的时候是 1970 起的秒；Emby 的是万分之一毫秒和 ISO 8601
struct PlexBox: Decodable {
    var items: [PlexItem], hubs: [PlexHub], count: Int, total: Int?, syncs: Bool
    /// 服务器的主人把这一次停掉了：给人看的那句话
    var ended: String?, isEnded: Bool
    /// 能不能原样放、能不能转（/decision）
    var general: Int?, direct: Int?, converts: Int?

    private struct Inner: Decodable {
        var box: PlexBox
        init(from d: Decoder) throws { box = try PlexBox(inner: d) }
    }

    init(from d: Decoder) throws {
        guard let i: Inner = try EmbyFields(d).one("MediaContainer") else { throw ExternalError.badResponse }
        self = i.box
    }

    private init(inner d: Decoder) throws {
        let f = try EmbyFields(d), all = (f.list("Metadata") as [PlexSlot]) + (f.list("Directory") as [PlexSlot])
        items = all.compactMap(\.item)
        hubs = f.list("Hub", most: 100)
        count = all.count
        total = f.int("totalSize").map { max(0, $0) }
        syncs = !f.has("allowSync") || f.on("allowSync")
        ended = f.text("terminationText")
        isEnded = ended != nil || f.int("terminationCode").map { $0 > 0 } ?? false
        general = f.int("generalDecisionCode"); direct = f.int("directPlayDecisionCode"); converts = f.int("transcodeDecisionCode")
    }
}

private struct PlexSlot: Decodable {
    var item: PlexItem?
    init(from d: Decoder) throws { item = try? PlexItem(from: d) }
}

struct PlexHub: Decodable {
    var id: String, items: [PlexItem]

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        id = f.text("hubIdentifier") ?? f.text("type") ?? ""
        items = ((f.list("Metadata") as [PlexSlot]) + (f.list("Directory") as [PlexSlot])).compactMap(\.item)
    }
}

/// 库、类型、影片、剧、季、集、人都是它
struct PlexItem: Decodable {
    /// ratingKey；库、类型没有它，看 key
    var id: String, key: String, type: String, subtype: String?, title: String?, original: String?, summary: String?
    var year: Int?, index: Int?, parentIndex: Int?, millis: Int64?, offset: Int64?, views: Int?, seen: Double?, added: Double?
    var leaves: Int?, seenLeaves: Int?, parent: String?, show: String?, showTitle: String?
    var thumb: String?, art: String?, showArt: String?, logo: String?, released: String?, rating: Double?
    var section: String?, guids: [String], agent: String?, isHidden: Bool
    var genres: [String], directors: [String], people: [PlexTag]
    var media: [PlexMedia], markers: [PlexMarker], chapters: [PlexMarker], extras: [PlexItem]

    private struct Extras: Decodable {
        var items: [PlexItem]
        init(from d: Decoder) throws { items = (try EmbyFields(d).list("Metadata", most: 100) as [PlexSlot]).compactMap(\.item) }
    }

    private struct Picture: Decodable {
        var type: String?, url: String?
        init(from d: Decoder) throws { let f = try EmbyFields(d); type = f.text("type"); url = f.text("url") }
    }

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        key = f.text("key") ?? ""
        id = f.text("ratingKey") ?? ""
        guard !(id + key).isEmpty || f.has("id") else { throw ExternalError.badResponse }
        if id.isEmpty, let n = f.text("id") { id = n }
        type = f.text("type") ?? ""; subtype = f.text("subtype"); title = f.text("title") ?? f.text("tag"); original = f.text("originalTitle"); summary = f.text("summary")
        year = f.int("year"); index = f.int("index"); parentIndex = f.int("parentIndex"); millis = f.long("duration"); offset = f.long("viewOffset")
        views = f.int("viewCount"); seen = f.number("lastViewedAt"); added = f.number("addedAt")
        leaves = f.int("leafCount"); seenLeaves = f.int("viewedLeafCount")
        parent = f.text("parentRatingKey"); show = f.text("grandparentRatingKey"); showTitle = f.text("grandparentTitle")
        thumb = f.text("thumb"); art = f.text("art"); showArt = f.text("grandparentArt"); released = f.text("originallyAvailableAt")
        // 观众的评分在前：影评人的常常没有
        rating = f.number("audienceRating") ?? f.number("rating")
        section = f.text("librarySectionID"); agent = f.text("agent"); isHidden = f.on("hidden") || f.int("hidden").map { $0 > 0 } ?? false
        let pictures: [Picture] = f.list("Image", most: 40)
        logo = pictures.first { $0.type == "clearLogo" }?.url
        guids = (f.list("Guid", most: 20) as [PlexTag]).compactMap(\.id) + [f.text("guid")].compactMap { $0 }
        genres = (f.list("Genre", most: 60) as [PlexTag]).compactMap(\.name); directors = (f.list("Director", most: 20) as [PlexTag]).compactMap(\.name)
        people = f.list("Role", most: 60)
        media = f.list("Media", most: 40)
        markers = f.list("Marker", most: 200); chapters = f.list("Chapter", most: 500)
        extras = (f.one("Extras") as Extras?)?.items ?? []
    }

    /// 写在外部编号里的（「tmdb://9398」）；老的刮削器写成「com.plexapp.agents.themoviedb://9398?lang=en」
    func number(_ names: [String]) -> String? {
        for g in guids { for n in names { if let r = g.range(of: n + "://") { return String(g[r.upperBound...].prefix { $0 != "?" && $0 != "/" }) } } }
        return nil
    }
}

struct PlexTag: Decodable {
    var id: String?, name: String?, role: String?, thumb: String?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        id = f.text("id"); name = f.text("tag"); role = f.text("role"); thumb = f.text("thumb")
    }
}

/// 时间线上的一段：片头、片尾、广告（Marker），章节（Chapter）
struct PlexMarker: Decodable {
    var type: String?, from: Int64, to: Int64?, name: String?, isFinal: Bool

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let a = f.long("startTimeOffset"), a >= 0 else { throw ExternalError.badResponse }
        from = a
        to = f.long("endTimeOffset"); type = f.text("type"); name = f.text("tag"); isFinal = f.on("final")
    }
}

/// 一个版本；分成 cd1、cd2 的，里面有几份文件
struct PlexMedia: Decodable {
    var id: String, title: String?, width: Int?, height: Int?, container: String?, rate: Int64?, millis: Int64?
    var video: String?, audio: String?, channels: Int?, resolution: String?, isPicked: Bool, parts: [PlexPart]

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let i = f.text("id") else { throw ExternalError.badResponse }
        id = i
        title = f.text("title") ?? f.text("editionTitle"); width = f.int("width"); height = f.int("height"); container = f.text("container")
        rate = f.long("bitrate"); millis = f.long("duration"); video = f.text("videoCodec"); audio = f.text("audioCodec"); channels = f.int("audioChannels")
        resolution = f.text("videoResolution"); isPicked = f.on("selected"); parts = f.list("Part", most: 40)
    }
}

struct PlexPart: Decodable {
    var id: String, key: String?, file: String?, size: Int64?, container: String?, millis: Int64?, decision: String?, streams: [PlexStream]

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        id = f.text("id") ?? ""
        key = f.text("key"); file = f.text("file"); size = f.long("size"); container = f.text("container"); millis = f.long("duration")
        decision = f.text("decision"); streams = f.list("Stream", most: 200)
    }

    /// 服务器自己硬盘上的；网上的预告片（iva://…）不是
    var isOwn: Bool { key?.hasPrefix("/library/parts/") == true }
}

struct PlexStream: Decodable {
    var id: Int?, kind: Int, codec: String, index: Int?, width: Int?, height: Int?, channels: Int?, profile: String?, transfer: String?
    var dolby: Bool, compat: Int?, language: String?, title: String?, display: String?, key: String?, isDefault: Bool, isForced: Bool, isHearing: Bool

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        id = f.int("id"); kind = f.int("streamType") ?? 0; codec = (f.text("codec") ?? "").lowercased(); index = f.int("index")
        width = f.int("width"); height = f.int("height"); channels = f.int("channels"); profile = f.text("profile"); transfer = f.text("colorTrc")
        dolby = f.on("DOVIPresent"); compat = f.int("DOVIBLCompatID")
        language = f.text("languageTag") ?? f.text("languageCode") ?? f.text("language"); title = f.text("title")
        display = f.text("extendedDisplayTitle") ?? f.text("displayTitle"); key = f.text("key")
        isDefault = f.on("default"); isForced = f.on("forced"); isHearing = f.on("hearingImpaired")
    }
}

extension EmbyFields {
    /// Plex 的「是」有 true，也有 1
    func on(_ name: String) -> Bool { flag(name) || ["1", "true"].contains(text(name)?.lowercased() ?? "") }
}

// MARK: - 换成 Emby 的写法

/// 编号：影片、剧、集就是 Plex 的 ratingKey。一个版本分成几个文件的，后面几段写成「1049.1」「1049.2」
enum PlexShape {
    static func split(_ id: String) -> (item: String, part: Int) {
        let p = id.split(separator: ".", maxSplits: 1).map(String.init)
        return (p.first ?? id, p.count > 1 ? max(0, Int(p[1]) ?? 0) : 0)
    }

    /// 图是横的：跟在地址后面，取的时候照 16:9 要（PlexBridge.picture）
    static let wide = "#wide"

    static func ticks(_ millis: Int64?) -> Int64? { millis.flatMap { (1..<Int64(1e10)).contains($0) ? $0 * 10_000 : nil } }

    private static func date(_ t: Double?) -> String? {
        t.flatMap { $0 > 0 && $0 < 1e11 ? ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: $0)) : nil }
    }

    /// 自己拍的：那种库里的影片写着 clip
    static func type(_ i: PlexItem, clips: Set<String>) -> String? {
        switch i.type {
        case "movie": return i.subtype == "clip" || i.section.map(clips.contains) == true ? "Video" : "Movie"
        case "show": return "Series"
        case "season": return "Season"
        case "episode": return "Episode"
        case "clip": return "Video"
        default: return nil
        }
    }

    /// full：带上几个版本、演员、标记。alone：只说第 part 份文件自己（分成几个文件的，片长是那一段的）
    static func item(_ i: PlexItem, full: Bool, clips: Set<String> = [], part: Int = 0, alone: Bool = false) -> [String: Any]? {
        guard let type = type(i, clips: clips), !i.id.isEmpty else { return nil }
        var o: [String: Any] = ["Id": part > 0 ? "\(i.id).\(part)" : i.id, "Type": type, "GenreItems": [Any]()]
        o["Name"] = i.title; o["OriginalTitle"] = i.original; o["Overview"] = i.summary; o["ProductionYear"] = i.year
        o["PremiereDate"] = i.released.map { String($0.prefix(10)) + "T00:00:00Z" }; o["DateCreated"] = date(i.added); o["CommunityRating"] = i.rating
        o["IndexNumber"] = i.index; o["ParentIndexNumber"] = i.parentIndex; o["ChildCount"] = i.leaves
        o["SeriesId"] = i.show; o["SeriesName"] = i.showTitle; o["SeasonId"] = type == "Episode" ? i.parent : nil
        if type == "Season" { o["SeriesId"] = i.parent }
        o["Genres"] = i.genres
        var ids: [String: String] = [:]
        ids["Tmdb"] = i.number(["tmdb", "themoviedb"]); ids["Imdb"] = i.number(["imdb"]); ids["Tvdb"] = i.number(["tvdb", "thetvdb"])
        // 集的编号是那一集自己的，别当成剧的
        if type != "Episode" { o["ProviderIds"] = ids }
        var tags: [String: String] = [:]
        tags["Primary"] = i.thumb.map { i.type == "episode" || type == "Video" ? $0 + wide : $0 }; tags["Logo"] = i.logo
        o["ImageTags"] = tags
        o["BackdropImageTags"] = [i.art].compactMap { $0 }
        o["UserData"] = memory(i)
        if type == "Video", i.type == "clip" { o["ExtraType"] = i.subtype == "trailer" ? "Trailer" : i.subtype ?? "Clip" }
        guard let m = i.media.first else { return o }
        let p = m.parts.indices.contains(part) ? m.parts[part] : m.parts.first
        o["RunTimeTicks"] = ticks(alone && m.parts.count > 1 ? p?.millis : i.millis ?? m.millis)
        o["Path"] = p?.file; o["Container"] = p?.container ?? m.container; o["Size"] = p?.size; o["Width"] = m.width; o["Height"] = m.height
        o["Bitrate"] = m.rate.map { $0 * 1000 }
        if m.parts.count > 1 { o["PartCount"] = m.parts.count }
        guard full else { return o }
        o["MediaSources"] = i.media.compactMap { source($0, i, part) }
        o["Chapters"] = timeline(i)
        o["People"] = i.directors.map { ["Name": $0, "Type": "Director"] } + i.people.compactMap { p -> [String: Any]? in
            guard let n = p.name else { return nil }
            var one: [String: Any] = ["Name": n, "Type": "Actor"]
            one["Id"] = p.id; one["Role"] = p.role; one["PrimaryImageTag"] = p.thumb
            return one
        }
        let own = i.extras.filter { $0.media.contains { $0.parts.contains(where: \.isOwn) } }
        o["LocalTrailerCount"] = own.filter { $0.subtype == "trailer" }.count
        o["SpecialFeatureCount"] = own.filter { $0.subtype != "trailer" }.count
        return o
    }

    private static func memory(_ i: PlexItem) -> [String: Any] {
        var o: [String: Any] = [:]
        if i.type == "show" || i.type == "season" {
            if let n = i.leaves, let s = i.seenLeaves { o["Played"] = n > 0 && s >= n; o["UnplayedItemCount"] = max(0, n - s) }
        } else {
            o["Played"] = (i.views ?? 0) > 0
            o["PlaybackPositionTicks"] = ticks(i.offset)
        }
        o["LastPlayedDate"] = date(i.seen)
        return o
    }

    /// 一个版本里的第 part 份文件
    static func source(_ m: PlexMedia, _ i: PlexItem, _ part: Int) -> [String: Any]? {
        guard let p = m.parts.indices.contains(part) ? m.parts[part] : part == 0 ? m.parts.first : nil, p.isOwn else { return nil }
        var o: [String: Any] = ["Id": m.id, "ItemId": part > 0 ? "\(i.id).\(part)" : i.id, "Protocol": "File"]
        o["Name"] = m.title; o["Path"] = p.file; o["Container"] = p.container ?? m.container; o["Size"] = p.size; o["Bitrate"] = m.rate.map { $0 * 1000 }
        o["RunTimeTicks"] = ticks(p.millis ?? m.millis ?? i.millis)
        o["MediaStreams"] = p.streams.isEmpty ? brief(m) : p.streams.compactMap(track)
        return o
    }

    /// 列表里不带每一条轨道：照版本上写着的凑两条，文件名里的规格靠它
    private static func brief(_ m: PlexMedia) -> [[String: Any]] {
        var v: [String: Any] = ["Type": "Video"], a: [String: Any] = ["Type": "Audio"]
        v["Codec"] = m.video; v["Width"] = m.width; v["Height"] = m.height
        a["Codec"] = m.audio; a["Channels"] = m.channels
        return [v] + (m.audio == nil ? [] : [a])
    }

    private static func track(_ s: PlexStream) -> [String: Any]? {
        guard let type = [1: "Video", 2: "Audio", 3: "Subtitle"][s.kind] else { return nil }
        var o: [String: Any] = ["Type": type, "Codec": s.codec, "IsDefault": s.isDefault, "IsForced": s.isForced, "IsHearingImpaired": s.isHearing]
        o["Width"] = s.width; o["Height"] = s.height; o["Channels"] = s.channels; o["Profile"] = s.profile
        o["Language"] = s.language; o["Title"] = s.title; o["DisplayTitle"] = s.display
        switch s.kind {
        case 1: o["VideoRangeType"] = range(s)
        case 3:
            // 能单独取的是旁边的字幕文件。片子里带的服务器抽不出来（501），本机从文件里读，不列
            guard s.key != nil, let n = s.id else { return nil }
            o["IsExternal"] = true; o["Index"] = n
            o["IsTextSubtitleStream"] = !["pgs", "vobsub", "dvd_subtitle", "sup"].contains(s.codec)
        // 音轨不写第几条：Plex 换音轨要改这个账户存着的选择，请它转码时不列别的
        default: break
        }
        return o
    }

    private static func range(_ s: PlexStream) -> String {
        if (s.display ?? "").lowercased().contains("hdr10+") { return s.dolby ? "DOVIWithHDR10Plus" : "HDR10Plus" }
        if s.dolby { return ["1": "DOVIWithHDR10", "6": "DOVIWithHDR10", "2": "DOVIWithSDR", "4": "DOVIWithHLG"][String(s.compat ?? 0)] ?? "DOVI" }
        switch s.transfer {
        case "smpte2084": return "HDR10"
        case "arib-std-b67": return "HLG"
        default: return "SDR"
        }
    }

    /// 片头、片尾、广告、章节。片尾只要最后那一段（final）：后面还有彩蛋的那几段跳到头就错过了
    static func timeline(_ i: PlexItem) -> [[String: Any]] {
        func at(_ millis: Int64, _ kind: String?, _ name: String? = nil) -> [String: Any] {
            var o: [String: Any] = ["StartPositionTicks": millis * 10_000]
            o["MarkerType"] = kind; o["Name"] = name
            return o
        }
        var out = i.chapters.map { at($0.from, nil, $0.name) }
        for m in i.markers {
            switch m.type {
            case "intro": if let to = m.to { out += [at(m.from, "IntroStart"), at(to, "IntroEnd")] }
            case "commercial": if let to = m.to { out += [at(m.from, "BreakStart"), at(to, "BreakEnd")] }
            case "credits" where m.isFinal: out.append(at(m.from, "CreditsStart"))
            default: break
            }
        }
        return out
    }
}
