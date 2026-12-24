import Foundation

/// Emby / Jellyfin 回来的 JSON。宽松地读：缺了的、null、数字写成字符串的、列表里有一项坏的，都只丢那一处，不让整页作废。
/// 只解用得着的字段
struct EmbyFields {
    struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    /// 跳过列表里坏的那一项用的：什么都收
    private struct Skip: Decodable { init(from d: Decoder) throws {} }

    private let c: KeyedDecodingContainer<Key>

    init(_ d: Decoder) throws { c = try d.container(keyedBy: Key.self) }

    private func has(_ k: Key) -> Bool { c.contains(k) && (try? c.decodeNil(forKey: k)) == false }
    func has(_ name: String) -> Bool { has(Key(name)) }

    /// 空的当没有
    func text(_ name: String) -> String? {
        let k = Key(name)
        guard has(k) else { return nil }
        if let s = try? c.decode(String.self, forKey: k) { return s.isEmpty ? nil : s }
        if let n = try? c.decode(Int64.self, forKey: k) { return String(n) }
        return nil
    }

    func number(_ name: String) -> Double? {
        let k = Key(name)
        guard has(k) else { return nil }
        let v = (try? c.decode(Double.self, forKey: k)) ?? (try? c.decode(String.self, forKey: k)).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return v.flatMap { $0.isFinite ? $0 : nil }
    }

    func long(_ name: String) -> Int64? {
        let k = Key(name)
        guard has(k) else { return nil }
        if let n = try? c.decode(Int64.self, forKey: k) { return n }
        return number(name).flatMap { Int64(exactly: $0.rounded()) }
    }

    func int(_ name: String) -> Int? { long(name).flatMap { Int(exactly: $0) } }

    func flag(_ name: String) -> Bool {
        let k = Key(name)
        guard has(k) else { return false }
        return (try? c.decode(Bool.self, forKey: k)) ?? (text(name)?.lowercased() == "true")
    }

    func one<T: Decodable>(_ name: String) -> T? { has(Key(name)) ? try? c.decode(T.self, forKey: Key(name)) : nil }

    func list<T: Decodable>(_ name: String, most: Int = .max) -> [T] {
        guard has(Key(name)), var a = try? c.nestedUnkeyedContainer(forKey: Key(name)) else { return [] }
        var out: [T] = []
        while !a.isAtEnd, out.count < most {
            if let v = try? a.decode(T.self) { out.append(v) } else if (try? a.decode(Skip.self)) == nil { break }
        }
        return out
    }

    /// 键的大小写各版本不一样（Tmdb / TMDB / tmdb）：一律换成小写
    func table(_ name: String) -> [String: String] {
        guard has(Key(name)), let d = try? c.superDecoder(forKey: Key(name)), let f = try? EmbyFields(d) else { return [:] }
        return Dictionary(f.c.allKeys.compactMap { k in f.text(k.stringValue).map { (k.stringValue.lowercased(), $0) } }) { a, _ in a }
    }
}

struct EmbyInfo: Decodable {
    var id: String, name: String?, version: String?, product: String?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        id = f.text("Id") ?? ""
        name = f.text("ServerName")
        version = f.text("Version")
        product = f.text("ProductName")
    }
}

struct EmbySignIn: Decodable {
    var token: String?, user: String?, name: String?, policy: ExternalPolicy?

    private struct User: Decodable {
        var id: String?, name: String?, policy: EmbyPolicy?
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            id = f.text("Id")
            name = f.text("Name")
            policy = f.one("Policy")
        }
    }

    init(from d: Decoder) throws {
        let f = try EmbyFields(d), u: User? = f.one("User")
        token = f.text("AccessToken")
        user = u?.id
        name = u?.name
        policy = u?.policy?.value
    }
}

/// 管理员给的权限。老版本没有的那几项当没说
struct EmbyPolicy: Decodable {
    var value: ExternalPolicy

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        func said(_ k: String) -> Bool? { f.has(k) ? f.flag(k) : nil }
        value = ExternalPolicy(plays: said("EnableMediaPlayback"), downloads: said("EnableContentDownloading"), converts: said("EnableVideoPlaybackTranscoding"))
    }
}

struct EmbyPage: Decodable {
    var items: [EmbyItem]
    /// 这一页原来有几条（坏的、解不出来的也算）：翻页要按它往后走
    var count: Int
    var total: Int?

    private struct Slot: Decodable {
        var item: EmbyItem?
        init(from d: Decoder) throws { item = try? EmbyItem(from: d) }
    }

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        // 反代、防火墙回的也可能是 JSON（{"error":…}）：没有 Items 的不能当成空的片库
        guard f.has("Items") else { throw ExternalError.badResponse }
        let all: [Slot] = f.list("Items")
        items = all.compactMap(\.item)
        count = all.count
        total = f.int("TotalRecordCount").map { min(max($0, 0), 10_000_000) }
    }
}

struct EmbyUser: Decodable {
    /// 在服务器上把几个库从自己的主页里藏起来了
    var hides: Bool
    /// 不想在「最新加入」里看到的那几个库：Emby 记的是 Guid，Jellyfin 是编号
    var skipped: [String]
    var policy: ExternalPolicy?

    private struct Settings: Decodable {
        var hidden: [String], skipped: [String]
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            hidden = f.list("MyMediaExcludes")
            skipped = f.list("LatestItemsExcludes")
        }
    }

    init(from d: Decoder) throws {
        let f = try EmbyFields(d), s: Settings? = f.one("Configuration"), p: EmbyPolicy? = f.one("Policy")
        hides = s?.hidden.isEmpty == false
        skipped = s?.skipped ?? []
        policy = p?.value
    }
}

/// 这个用户在这一部上的记录（UserData）
struct EmbyMemory: Decodable {
    var value: ExternalState

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        // 位置写 0 的就是没有；时间带着 7 位小数，换成 App 认得的
        value = ExternalState(played: f.has("Played") ? f.flag("Played") : nil, position: f.long("PlaybackPositionTicks").flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil },
                              at: EmbyClient.date(f.text("LastPlayedDate")), favorite: f.has("IsFavorite") ? f.flag("IsFavorite") : nil, unplayed: f.int("UnplayedItemCount"))
    }
}

/// 库、电影、剧、季、集都是它
struct EmbyItem: Decodable {
    var id: String, type: String?, name: String?, original: String?, collection: String?
    var path: String?, overview: String?, created: String?, premiere: String?
    /// 剧最近一次添了集是什么时候（只有 Jellyfin 给）
    var updated: String?
    /// 电影条目自己写着的那份文件：没问音视频轨时只有它
    var own: EmbySource?, width: Int?, height: Int?
    var year: Int?, rating: Double?, ticks: Int64?, number: Int?, parentNumber: Int?, children: Int?
    var series: String?, seriesName: String?, season: String?
    /// 没有文件的：还没播的、缺的集，光盘的空壳
    var isVirtual: Bool
    var genres: [String], people: [EmbyPerson], ids: [String: String]
    var studios: [ExternalStudio]
    var primary: String?, logo: String?, backdrops: [String]
    var sources: [EmbySource]
    /// 一个文件里有几集的：到第几集为止
    var numberEnd: Int?
    /// 分成几个文件的一共几段；有几条预告片、花絮
    var parts: Int?, trailers: Int?, extras: Int?
    /// 预告片、花絮是哪一种（Trailer、BehindTheScenes…）
    var extra: String?
    /// 左右、上下拼在一起的立体片（HalfSideBySide…）
    var depth: String?
    /// Video、Audio（播放列表里装的是哪一种，只有 Jellyfin 给）
    var media: String?
    /// 问的时候要了才有（EnableUserData）
    var state: ExternalState?

    private struct Named: Decodable {
        var name: String?, id: String?
        init(from d: Decoder) throws { let f = try EmbyFields(d); (name, id) = (f.text("Name"), f.text("Id")) }
    }

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let i = f.text("Id") else { throw ExternalError.badResponse }
        id = i
        type = f.text("Type"); name = f.text("Name"); original = f.text("OriginalTitle"); collection = f.text("CollectionType")
        path = f.text("Path"); overview = f.text("Overview"); created = f.text("DateCreated"); premiere = f.text("PremiereDate")
        updated = f.text("DateLastMediaAdded"); width = f.int("Width"); height = f.int("Height")
        own = ["Movie", "Video", "MusicVideo", "Trailer"].contains(type ?? "") ? try? EmbySource(from: d) : nil
        year = f.int("ProductionYear"); rating = f.number("CommunityRating"); ticks = f.long("RunTimeTicks")
        number = f.int("IndexNumber"); parentNumber = f.int("ParentIndexNumber"); children = f.int("ChildCount")
        series = f.text("SeriesId"); seriesName = f.text("SeriesName"); season = f.text("SeasonId")
        isVirtual = f.text("LocationType") == "Virtual" || f.flag("IsPlaceHolder")
        let plain: [String] = f.list("Genres")
        genres = plain.isEmpty ? (f.list("GenreItems") as [Named]).compactMap(\.name) : plain
        people = f.list("People", most: 200)
        studios = (f.list("Studios", most: 5) as [Named]).compactMap { s in s.id.flatMap { id in s.name.map { ExternalStudio(id: id, name: $0) } } }
        ids = f.table("ProviderIds")
        let tags = f.table("ImageTags")
        primary = tags["primary"]; logo = tags["logo"]
        backdrops = f.list("BackdropImageTags", most: 10)
        sources = f.list("MediaSources", most: 40)
        numberEnd = f.int("IndexNumberEnd"); parts = f.int("PartCount")
        trailers = f.int("LocalTrailerCount"); extras = f.int("SpecialFeatureCount")
        extra = f.text("ExtraType"); depth = f.text("Video3DFormat"); media = f.text("MediaType")
        state = (f.one("UserData") as EmbyMemory?)?.value
    }
}

struct EmbyPerson: Decodable {
    var id: String?, name: String, role: String?, type: String?, tag: String?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        guard let n = f.text("Name") else { throw ExternalError.badResponse }
        name = n
        id = f.text("Id"); role = f.text("Role"); type = f.text("Type"); tag = f.text("PrimaryImageTag")
    }
}

struct EmbyPlayback: Decodable {
    var sources: [EmbySource], session: String?, error: String?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        sources = f.list("MediaSources", most: 40)
        session = f.text("PlaySessionId")
        error = f.text("ErrorCode")
    }
}

/// 一份文件（MediaSource）
struct EmbySource: Decodable {
    var id: String?
    /// 只有 Emby 给：几个版本各是一个条目，有各自的编号
    var item: String?
    var name: String?, path: String?, container: String?, size: Int64?, ticks: Int64?
    /// 整份的码率（比特每秒）
    var rate: Int64?
    /// 网络地址（.strm 指的、频道的），不是服务器磁盘上的文件
    var isRemote: Bool
    /// 蓝光、DVD 的文件夹（没有一个能整份取走的影片文件）或者镜像（是一份文件，正片在里面）
    var isDisc: Bool
    var isPlaceholder: Bool
    /// 左右、上下拼在一起的立体片（HalfSideBySide…）
    var depth: String?
    var streams: [EmbyTrack]
    var chapters: [EmbyChapter]
    var direct: String?, transcode: String?, canDirect: Bool, canStream: Bool
    /// 去 path 那个网络地址取时要带的（键是小写的）
    var required: [String: String]
    /// 服务器说默认放哪条音轨、哪条字幕（EmbyClient.picked）
    var audio: Int?, subtitle: Int?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        id = f.text("Id"); item = f.text("ItemId"); name = f.text("Name"); path = f.text("Path"); container = f.text("Container")?.lowercased()
        size = f.long("Size"); ticks = f.long("RunTimeTicks"); rate = f.long("Bitrate")
        isRemote = f.flag("IsRemote") || (f.text("Protocol").map { $0 != "File" } ?? false) || container == "strm"
        isDisc = ["bluray", "dvd", "iso", "hddvd"].contains((f.text("VideoType") ?? "").lowercased()) || ["bluray", "dvd", "iso"].contains(container ?? "")
        isPlaceholder = f.text("Type") == "Placeholder"
        depth = f.text("Video3DFormat")
        streams = f.list("MediaStreams", most: 200)
        chapters = f.list("Chapters", most: 500)
        direct = f.text("DirectStreamUrl")
        // 有的反代把「能转码」改成不能，地址却留着：照它说的。没写这一项的看地址
        transcode = f.has("SupportsTranscoding") && !f.flag("SupportsTranscoding") ? nil : f.text("TranscodingUrl")
        required = f.table("RequiredHttpHeaders")
        audio = f.int("DefaultAudioStreamIndex"); subtitle = f.int("DefaultSubtitleStreamIndex")
        canStream = f.flag("SupportsDirectStream")
        canDirect = f.flag("SupportsDirectPlay") || canStream
    }
}

/// 时间线上的一处（Emby 4.10 在取流时给；4.7、4.8 要单独问那一条；Jellyfin 的片头片尾在 MediaSegments）
struct EmbyChapter: Decodable {
    var ticks: Int64?, name: String?, marker: String?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        ticks = f.long("StartPositionTicks"); name = f.text("Name"); marker = f.text("MarkerType")
    }

    /// 没写是哪一种的就是章节
    var chapter: ExternalChapter? {
        guard let t = ticks, t >= 0 else { return nil }
        let kinds: [String: ExternalChapter.Kind] = ["IntroStart": .introStart, "IntroEnd": .introEnd, "CreditsStart": .credits, "BreakStart": .adStart, "BreakEnd": .adEnd]
        return ExternalChapter(kind: marker.flatMap { kinds[$0] } ?? .chapter, start: Double(t) / 10_000_000, name: name)
    }
}

/// 一条视频 / 音轨 / 字幕（MediaStream）
struct EmbyTrack: Decodable {
    var type: String?, codec: String, index: Int?, width: Int?, height: Int?, channels: Int?
    /// 动态范围的几种写法拼在一起（小写）：Jellyfin 的「DOVIWithHDR10」，Emby 的「DolbyVision」「DoviProfile81」「HDR 10」
    var range: String
    /// 音频规格里带着「Atmos」「DTS:X」的几处拼在一起（小写）
    var sound: String
    var language: String?, title: String?, display: String?, path: String?
    var isDefault: Bool, isForced: Bool, isExternal: Bool, isText: Bool, isHearing: Bool

    init(from d: Decoder) throws {
        let f = try EmbyFields(d)
        type = f.text("Type"); codec = (f.text("Codec") ?? "").lowercased(); index = f.int("Index")
        width = f.int("Width"); height = f.int("Height"); channels = f.int("Channels")
        range = ["VideoRangeType", "ExtendedVideoType", "ExtendedVideoSubType", "VideoRange"].compactMap { f.text($0) }.joined(separator: " ").lowercased()
        sound = ["Profile", "AudioSpatialFormat", "Title", "DisplayTitle"].compactMap { f.text($0) }.joined(separator: " ").lowercased()
        language = f.text("Language"); title = f.text("Title"); display = f.text("DisplayTitle"); path = f.text("Path")
        isDefault = f.flag("IsDefault"); isForced = f.flag("IsForced"); isExternal = f.flag("IsExternal"); isText = f.flag("IsTextSubtitleStream")
        isHearing = f.flag("IsHearingImpaired")
    }
}
