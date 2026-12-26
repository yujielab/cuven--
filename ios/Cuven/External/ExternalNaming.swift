import Foundation

/// 从文件夹和文件的名字里认出电影和剧集：WebDAV 上只有名字，没有资料。
/// 认得的写法：英文站的「Dune.Part.Two.2024.2160p…」、中文站的「沙丘2.Dune.Part.Two.2024…」「[字幕组][番名][05]」、
/// 媒体管家整理过的「沙丘2 (2024)/沙丘2 (2024) - 2160p.mkv」「剧名/Season 1/S01E05.mkv」，和自己随手放的「漫长的季节/05.mkv」。
///
/// 分两步：read 只看一个名字；build 再拿文件夹、旁边的文件来定（「05.mkv」是哪部剧的、「庆余年12」是片名还是第 12 集）。
/// 认错比认不出更糟：拿不准的一律保守，当成一部电影，照样看得到、放得出
enum ExternalNaming {
    /// 认名字的规矩改了就加一：存在手机上的清单会按新规矩重新收一遍
    #if canImport(CuvenVx)
    static let version = 10
    #else
    static let version = 9
    #endif

    struct Parsed: Equatable, Sendable {
        /// 名字里没有片名（「S01E05.mkv」「Season 1」）是空的
        var title: String
        var year: Int?
        /// 特别篇（SP、OVA）是 0
        var season: Int?
        var episode: Int?
        /// 一个文件里有几集：S01E01-E02 的 2
        var episodeEnd: Int?
        var tmdb: Int?
        var imdb: String?
    }

    static func parse(_ name: String) -> Parsed { read(name).parsed }

    /// 一个名字里读出来的全部。parse 只交出约好的那几项，剩下的是 build 用的
    struct Reading: Sendable {
        enum Sure: Sendable { case no, guess, yes }
        struct Run: Sendable { var number: Int; var title: String; var padded: Bool }

        var parsed = Parsed(title: "")
        /// 片名是中文、名字里又写着外文名的：外文名
        var original: String?
        /// 集号后面那一截：「开端」「Pilot」
        var subtitle: String?
        /// 是第几集有多肯定：S01E05、第 5 集、[05] 是 yes；「05」「名字 05」是 guess
        var sure = Sure.no
        /// 「庆余年12」「12.名字」里的数字：单看说不准，留着和旁边的文件比
        var tail: Run?
        var head: Run?
        /// 分成几截的：CD1、上
        var part: String?
        /// 特别篇的种类（SP01 和 OVA01 不是同一集）
        var label: String?
        /// 按日期播的：20230506
        var date: Int?
        /// 日期后面写着的几点几分：「19:00」「12:30:45」。录下来的节目
        var clock: String?
        /// 时间是分开写的（19-00、19.00.30）。连着写的（193000）手机、相机也这么起名
        var timed = false
        /// 样片、预告、花絮
        var extra = false
        /// 没说是什么片：movie、正片、00001、只有规格
        var blank = false
        /// 名字里有年份、编号或者季：这个文件夹是某一部片的，不是分类
        var evidence = false
        /// 几季放在一起：S01-S03
        var span = false
        /// 画质、片源、编码那几个词
        var specs: [String] = []
        /// 整个名字就是一个年份：「2023」（分类），也可能是片名（1917）
        var yearOnly = false
        /// 「1-8」「001-100」：文件夹里装着第几到第几
        var pack: ClosedRange<Int>?
        /// 连特别篇、番外那几个字一起的片名：单独一份「名字 特别篇」当电影放
        var whole: String?

        var names: [String] { [parsed.title, original ?? ""].filter { !$0.isEmpty }.map(ExternalNaming.normal) }
    }

    // MARK: - 后缀、文件夹

    private static let videos: Set<String> = {
        let direct: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm"]
        #if canImport(CuvenVx)
        return direct.union(decoded)
        #else
        return direct
        #endif
    }()
    /// 系统的播放器打不开、由引擎来拆的（Engine/）
    private static let decoded: Set<String> = ["ts", "m2ts", "mts", "m2t", "tp", "trp", "avi", "divx", "wmv", "asf", "flv", "f4v", "mpg", "mpeg", "vob", "rm", "rmvb",
                                               "3gp", "3g2", "ogm", "ogv", "wtv", "iso"]
    /// 同样是 .iso 的系统、软件安装盘
    private static let installer = try! NSRegularExpression(pattern: "(?i)(?<![a-z0-9])((windows|win)[ ._-]?(xp|vista|7|8|8\\.1|10|11|95|98|2000|server|pe)|(we|win|usm|firp|edgeless)pe|ubuntu|debian|centos|fedora|archlinux|kali[ ._-]linux|manjaro|deepin|proxmox|truenas|freenas|unraid|openwrt|esxi|vmware|ventoy|macos|office[ ._-]?(2010|2013|2016|2019|2021|2024|365)|x64|x86|x86_64|amd64|arm64|aarch64|i386)(?![a-z0-9])")
    /// 比这小的 .iso 不会是影片
    private static let imageSize: Int64 = 600_000_000
    private static let subtitles: Set<String> = ["srt", "ass", "ssa", "vtt"]
    /// 只切认得的后缀：「Vol.1」「Mr. Robot」「S01.2160p」后面那截不是后缀
    private static let suffixes: Set<String> = videos.union(decoded).union(subtitles).union(["strm", "nfo", "sup", "idx", "sub"])

    static func ext(_ name: String) -> String {
        guard let i = name.utf8.lastIndex(of: 0x2E), i > name.startIndex else { return "" }
        return name[name.utf8.index(after: i)...].lowercased()
    }

    /// 放得了的：系统的播放器，加上本机换封装、解码
    static func isVideo(_ name: String) -> Bool {
        let e = ext(name)
        return videos.contains(e) && (e != "iso" || installer.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil)
    }
    /// 光盘镜像：也许是影片，也许是别的什么盘。列出来，但不拿它当「旁边就是影片」的凭据——旁边的「其他」「Other」照样要翻
    static func isImage(_ name: String) -> Bool { ext(name) == "iso" }
    static func isSubtitle(_ name: String) -> Bool { subtitles.contains(ext(name)) }

    private static func stem(_ name: String) -> String {
        let e = ext(name)
        return !e.isEmpty && suffixes.contains(e) ? String(name.dropLast(e.count + 1)) : name
    }

    /// 手机、相机、录屏、聊天和剪辑软件自己起的名字，后面跟着序号或者时间：IMG_1234、iPhone 编辑过的 IMG_E1234、VID_20240101_120000、
    /// RPReplay_Final1700000000、「WhatsApp Video 2024-01-01 at …」、剪映的 lv_0_2024…
    private static let camera: NSRegularExpression = {
        let day = #"(?:\d{4}[-_.]?\d{2}[-_.]?\d{2}|\d{2}-\d{2}-\d{4}|\d{8,})"#
        return try! NSRegularExpression(pattern: [
            #"^(?:s?vid|img[ _-]?e?|imag|cimg|pict|_?dsc[fn]?|_mg|mvi|mov|mah|pxl|gopr|g[phx]\d{2}|sam_|win_|wp_|dji(?:_(?:fly|mimo|export))?|djig)[ _-]?\d{4,}"#,
            // 整个名字就是相机的编号：索尼 C0001，松下、奥林巴斯 P1012345 / PA150123，徕卡 L1000123，理光 R0010001，柯达 100_0001，宾得 IMGP1234，电影机 A001C001_…
            #"^(?:(?:\d{8}_)?c\d{4}|p[\dabc]\d{6}|[lr]\d{7}|1\d{2}[_-]\d{4}|imgp\d{4}|cam\d{5}|video\d{4}|a\d{3}_\d{8}_c\d{3}|a\d{3}_?c\d{3}_[0-9a-z]{4,8}(?:_[0-9a-z]{1,8}){0,2})(?:[ _~]?\(?\d{1,2}\)?)?$"#,
            // 序号打头是 0 才算录音笔、摄像机的 REC_0001：「Rec 2007」是片子
            #"^(?:ydxj|yicg|sdim|grmn|virb|hpim|movi|gh[a-z]{2}|gx[a-z]{2}|maq\d|max_|pano_?|hyperlapse_)\d{4}$|^rec_\d{4}_\d{2}_\d{2}_\d{2}_\d{2}|^rec_\d{6}-\d{6}|^\d{6}_\d{6}_\d{3}_[a-z]{2}$|^video[ _-]?0\d{2,3}$|^(?:file|clip|sany|m2u\d?)[ _-]?\d{4}$|^rec[ _-]?0\d{2,}|^rec[ms]\d{2}_\d{8}|^(?:gmt|no)\d{8}-\d{6}|^zoom_\d{1,3}$|^movie on \d|^trim\.[0-9a-f]{8}-|^fullsizerender"#,
            #"^(?:rpreplay(?:[ _-]?final)?|x?recorder(?:_edited)?|record|replay|obs|screen(?:[ _-]?record(?:ing|er))?|录屏|屏幕录制|屏幕录像|螢幕錄製|螢幕錄影|画面収録|画面録画|화면 ?기록)[ _-]*"# + day,
            #"^(?:whatsapp video|video|signal|wechat|inshot|mmexport|wx_camera|v|pro_vid|line(?:_movie)?|kakaotalk(?:_video)?|snapchat|az_recorder|received|fb_vid|document|lv(?:_\d{1,20}(?=_))?|xiaoying_video|tm-|(?:微信|qq)(?:短?视频|录屏)|视频)[ _-]?"# + day,
            // 会议、通话录下来的：「甲公司并购会-20240101_120000-会议录制」「… (2024-01-01 at 12_00 GMT+8)」；监控：「门口-20240101-080000-1704067200」
            #"^(?=.*(?:\d{8}|\d{4}[-_ ]\d{2}[-_ ]\d{2}|\d{4}年)).*(?:会议|會議|meeting|webinar|视频通话|視頻通話|call with|gmt[+-]\d)|^meeting[ _-]?\d|-\d{8}-\d{6}-\d{9,}$|clipchamp"#,
        ].joined(separator: "|"), options: .caseInsensitive)
    }()
    /// 只有一个时间的：20240101_120000、2024-01-01 12.00.00、2024年1月1日 12时00分、10-30-15（监控按天放在文件夹里），后面最多跟着毫秒、副本号、行车记录仪的前后左右。
    /// 后面还写着别的（「…_CCTV8_狂飙」）的不是；综艺按日期起的（20230506）也不是。每一截前面都得有分隔的，不然一长串数字要试几十亿种切法
    private static let stamp = try! NSRegularExpression(pattern: "^(?:" + [
        #"\d{8}[ _-]?\d{6}\d*"#, #"\d{4}_\d{4}_\d{6}"#, #"\d{2}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}"#, #"\d{4}[-_.]\d{2}[-_.]\d{2}[ _t-]+(?:at )?(?:\d{2}[.:_-]\d{2}(?:[.:_-]\d{2})?|\d{6})\d*"#,
        #"(?:[01]\d|2[0-3])([-_.])[0-5]\d\1[0-5]\d"#,
        #"\d{4}年\d{1,2}月\d{1,2}日[ _-]?(?:凌晨|早上|上午|中午|下午|晚上)?[ _-]?\d{1,2}[.:：_时時点點-]\d{1,2}分?(?:[.:：_-]?\d{1,2}秒?)?"#,
    ].joined(separator: "|") + #")(?:[ _.~-]\(?\d+[a-z]?\)?|\(\d+\)|[ _-]{0,3}(?:copy|副本|拷贝)|_[a-z]{1,2}|[_-](?:front|back|rear|(?:left|right)(?:_repeater|_pillar)?))*$"#, options: .caseInsensitive)
    /// 只有一串编号的：下载工具、聊天软件改的名。还没起名的、剪辑软件默认的也算：Untitled、未命名、序列 01、1月1日
    private static let code = try! NSRegularExpression(pattern: #"^(?:(?:\d_)?\d{10,}|[0-9a-f]{16,}|(?:\d{4}-\d{2}-\d{2}_|\d{9,12}_{1,2}|copy_)?[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}(?:-main|-overlay)?|untitled|my movie|未命名|无标题|無標題|我的影片|(?:sequence|序列|timeline|时间线|時間軸|合成) ?\d{1,3}|\d{1,2}月\d{1,2}日)(?:[ _~-]?\(?\d{1,3}\)?)?$"#, options: .caseInsensitive)
    /// 日期和时间都写着的
    private static let moment = try! NSRegularExpression(pattern: #"\d{8}[ _-]?\d{6}|\d{4}([-.])\d{2}\1\d{2}[ _-]+(?:at )?\d{2}[.:_-]\d{2}"#, options: .caseInsensitive)
    /// 手机自己也会写在名字里的规格：VID_20240101_120000_4K
    private static let shot: Set<String> = ["720p", "1080p", "2160p", "4320p", "4K", "8K", "HDR", "HDR10", "HDR10PLUS", "HDR10+", "SDR", "HEVC", "H265", "H264", "AVC", "60FPS", "120FPS"]

    private static func fits(_ r: NSRegularExpression, _ s: String) -> Bool { r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    /// 这个文件的名字是手机、相机、录屏、聊天软件自己起的
    static func isCamera(_ name: String) -> Bool {
        let s = stem(name), e = ext(name)
        // 摄像机的 AVCHD：00001.MTS（蓝光里的是 m2ts）
        if e == "mts", s.count == 5, s.allSatisfy(\.isNumber) { return true }
        guard fits(camera, s) else { return false }
        // 手机、相机不存成这几种：「Sam_2017.mkv」是片子。录屏软件存成 mkv 的，时间写得清清楚楚
        return !["mkv", "iso", "ts", "m2ts", "vob", "rm", "rmvb"].contains(e) || e == "mkv" && fits(moment, s)
    }

    /// 名字不是人起的，是哪一种：设备起的；只有一个时间；只有一串编号；别的字后面跟着日期和时间（游戏录像、会议录像，也可能是录下来的节目）；
    /// 什么都没说的 mov（「Video.mov」，看放在哪儿）。人起的是 nil
    enum Auto: Sendable { case camera, time, code, dated, plain }
    /// specs：名字里写着的规格。写着「BluRay」「x265」的是片子；手机自己也会写「4K」「HDR」
    static func auto(_ name: String, _ specs: [String]) -> Auto? {
        let phone = specs.allSatisfy { shot.contains($0.uppercased()) || shot.contains($0) }
        if phone, isCamera(name) { return .camera }
        let s = stem(name)
        if phone, fits(stamp, s) { return .time }
        guard specs.isEmpty else { return nil }
        if fits(code, s) { return .code }
        return !broadcast.contains(ext(name)) && fits(moment, s) ? .dated : nil
    }
    /// 录电视的存成这几种
    private static let broadcast: Set<String> = ["ts", "tp", "trp", "m2t", "wtv"]

    /// 家里的：1 是「家庭」「宝宝」「旅行」这种，放在影视分类里就是题材；2 是「家庭录像」「相册」「DCIM」这种，都是自己拍的
    private static let homely: [String: Int] = {
        var t: [String: Int] = [:]
        for w in ("家庭 家人 我家 宝宝 寶寶 孩子 亲子 親子 私人 个人 個人 旅行 旅游 旅遊 出游 生活 日常 纪念 家族 子供 思い出 가족 여행 추억 "
            + "family private personal travel trips trip vacation vacations").split(separator: " ") { t[String(w)] = 1 }
        for w in ("家庭录像 家庭錄像 家庭录影 家庭錄影 家庭视频 家庭視頻 家庭影像 家庭影片 家庭电影 家庭電影 家庭相册 录屏 錄屏 自拍 手机 手機 相机 相機 相册 相簿 照片 写真 사진 微信 手机备份 手机视频 手机录像 手机相册 相机备份 "
            + "homemovies homemovie homevideos homevideo familyvideos familyvideo photos photo photolibrary pictures camera cameraroll camerauploads dcim iphone phone screenrecordings screenrecording screenrecords wechat whatsapp").split(separator: " ") { t[String(w)] = 2 }
        return t
    }()
    /// 说的是影视，只是没说是电影还是剧集
    private static let media: Set<String> = ["影视", "影視", "影音", "影院", "电影院", "電影院", "家庭影院", "片库", "影库", "动漫", "動漫", "动画", "動畫", "动画片", "動畫片", "动漫片", "国漫", "日漫", "美漫", "纪录片", "紀錄片", "记录片", "纪录",
                                             "アニメ", "映画", "ドラマ", "드라마", "영화", "애니", "애니메이션", "anime", "animes", "animation", "animations", "cartoon", "cartoons", "documentary", "documentaries", "docs", "docu", "plex", "emby", "jellyfin"]
    /// 电影、自己拍的都有这么叫的：繁体 Windows 的视频文件夹叫「影片」，Mac、安卓的叫 Movies
    private static let vague: Set<String> = ["影片", "我的影片", "movie", "movies", "mymovies", "film", "films"]

    private static let systemNames: Set<String> = ["@eadir", "@recycle", "@recently-snapshot", "@tmp", "@sharebin", "#recycle", "#snapshot", "$recycle.bin",
                                                   "recycler", "system volume information", "lost+found", "__macosx", "found.000", "thumbs.db"]
    private static let extraNames: Set<String> = [
        "extras", "extra", "featurettes", "featurette", "behindthescenes", "trailers", "trailer", "sample", "samples", "deletedscenes", "deleted", "interviews",
        "bonus", "bonuses", "bonusdisc", "makingof", "scans", "scan", "cds", "fonts", "font", "menu", "menus", "artwork", "posters", "poster", "fanart",
        "extrafanart", "extrathumbs", "backdrops", "thememusic", "thumbs", "screens", "screenshots", "screenshot", "proof", "bdmv", "certificate", "videots", "audiots",
        "ncopnced", "ncop", "nced", "花絮", "预告", "預告", "预告片", "預告片", "幕后", "幕後", "幕后花絮", "特典", "特典映像", "映像特典", "扫图", "截图", "海报", "字体", "原声", "样片"]
    /// 只有旁边就是影片时才算花絮：单独放着多半是分类（/电影/Shorts）
    private static let besideNames: Set<String> = ["shorts", "short", "scenes", "scene", "clips", "clip", "other", "others", "interview", "pv", "cm", "其他", "其它"]
    private static let subtitleNames: Set<String> = ["subs", "sub", "subtitles", "subtitle", "字幕", "外挂字幕", "中文字幕", "字幕文件"]

    /// 隐藏的、系统和 NAS 自己放的。「...」开头的不是隐藏文件（有片名就这么写）
    static func isSystem(_ name: String) -> Bool { name.hasPrefix(".") && !name.hasPrefix("..") || systemNames.contains(name.lowercased()) }

    /// 只留字母、数字、汉字
    private static func bare(_ name: String) -> String {
        var s = ""
        for c in name.lowercased().unicodeScalars where isAlnum(c.value) || c.value > 127 && c.properties.isAlphabetic { s.unicodeScalars.append(c) }
        return s
    }

    /// 去掉两头的标点、空格。CharacterSet 那一套在几万个名字上太慢
    private static func trimmed(_ s: String, _ marks: String) -> String {
        let v = s.unicodeScalars, m = marks.unicodeScalars
        guard let a = v.firstIndex(where: { !m.contains($0) }), let b = v.lastIndex(where: { !m.contains($0) }) else { return "" }
        return a == v.startIndex && b == v.index(before: v.endIndex) ? s : String(v[a...b])
    }

    static func isExtraFolder(_ name: String, besideVideos: Bool) -> Bool {
        let n = bare(name)
        return extraNames.contains(n) || besideVideos && besideNames.contains(n)
    }

    /// 「婚礼花絮.mp4」：除了「花絮」还写着别的。光写「花絮」的、预告片不算
    private static func isKeepsake(_ name: String) -> Bool {
        var t = stem(name)
        guard let w = ["花絮", "片花", "样片", "樣片"].first(where: { t.contains($0) }), !["mkv", "ts", "m2ts", "iso", "rmvb"].contains(ext(name)) else { return false }
        t = t.replacingOccurrences(of: w, with: "")
        return t.unicodeScalars.filter { isCJK($0.value) }.count > 1
    }

    static func isSubtitleFolder(_ name: String) -> Bool { subtitleNames.contains(bare(name)) }

    // MARK: - 一个名字

    static func read(_ name: String) -> Reading {
        var s = Scan(stem(name))
        s.split()
        return s.finish()
    }

    /// 最晚的年份：明年（再往后的是片名：银翼杀手 2049）
    private static let latest = Calendar(identifier: .gregorian).component(.year, from: Date()) + 1

    static func isCJK(_ c: UInt32) -> Bool {
        switch c {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x3005, 0x3007, 0x20000...0x3FFFF: return true
        default: return false
        }
    }
    private static func isKanaOrHangul(_ c: UInt32) -> Bool { (0x3040...0x30FF).contains(c) || (0xAC00...0xD7AF).contains(c) }
    private static func isDigit(_ c: UInt32) -> Bool { c >= 48 && c <= 57 }
    private static func isLetter(_ c: UInt32) -> Bool { c >= 97 && c <= 122 }
    private static func isAlnum(_ c: UInt32) -> Bool { isDigit(c) || isLetter(c) }

    private struct Atom {
        enum Kind: Equatable {
            case word
            case number(Int, padded: Bool)
            case range(Int, Int)
            case year(Int)
            /// 画质、片源、编码：片名到此为止
            case spec
            /// 版本、平台：挨着规格的时候去掉
            case loose
            /// 语言、集数说明、网站、发布组：不会是片名
            case junk
            case dash, slash, aka
            case season(Int)
            case span
            case episode(season: Int?, from: Int, to: Int?, weak: Bool)
            case special(Int?)
            case date(Int)
        }
        var kind: Kind
        var lo: Int
        var hi: Int
        /// 在哪种括号里（开括号的码点）；0 = 外面
        var box: UInt32 = 0
        /// 第几个括号
        var id = 0

        var isMark: Bool {
            switch kind {
            case .season, .span, .episode, .special, .date: return true
            default: return false
            }
        }
        var isText: Bool {
            switch kind {
            case .word, .number, .range, .year: return true
            default: return false
            }
        }
    }

    // 各种词。都是小写
    private static let specWords: Set<String> = [
        "4k", "8k", "uhd", "fhd", "qhd", "hdr", "hdr10", "hdr10+", "hdr10plus", "hdrvivid", "dv", "dovi", "hlg", "sdr", "edr", "bluray", "blu-ray", "bdrip", "brrip", "bdremux",
        "bdmux", "bdmv", "bd25", "bd50", "bd66", "bd100", "remux", "web-dl", "webdl", "webrip", "web-rip", "webmux", "hdtv", "hdtvrip", "uhdtv", "pdtv", "dsr", "dvdrip", "dvd",
        "dvd5", "dvd9", "dvdscr", "hdrip", "hddvd", "hd-dvd", "tvrip", "vhsrip", "ldrip", "hdcam", "hdts", "hdtc", "telesync", "x264", "x265", "x266", "h264", "h265", "h266", "hevc", "avc", "av1", "vp9",
        "xvid", "divx", "mpeg2", "mpeg-2", "mpeg4", "vc1", "vc-1", "aac", "ac3", "ac-3", "eac3", "e-ac-3", "eac-3", "dd", "dd+", "ddp", "ddpa", "dts", "dts-hd", "dtshd", "dts-x", "dtsx",
        "dts-hdma", "truehd", "atmos", "flac", "lpcm", "pcm", "opus", "10-bit", "8-bit", "hi10p", "hi10", "hi444pp", "ma10p", "ma444-10p", "yuv420p10", "yuv444p10", "hfr", "2ch", "6ch", "8ch"]
    private static let looseWords: Set<String> = [
        "extended", "unrated", "uncut", "remastered", "remaster", "restored", "imax", "criterion", "repack", "rerip", "proper", "internal", "limited", "hybrid", "dubbed", "subbed",
        "multisub", "multisubs", "multi-subs", "multi", "dual", "dual-audio", "3d", "hsbs", "h-sbs", "sbs", "half-sbs", "hou", "h-ou", "half-ou", "complete", "retail", "untouched", "directors", "director's",
        "theatrical", "openmatte", "chs", "cht", "gb", "big5", "jpn", "jap", "eng", "netflix", "amazon", "iqiyi", "wetv", "youku", "bilibili", "baha", "hq", "bd", "tc", "ts", "cam"]
    /// 大写才算平台、片源的：小写、首字母大写的时候是片名里的词（It、Max、Charlotte's Web）
    private static let upperWords: Set<String> = [
        "NF", "AMZN", "DSNP", "HMAX", "MAX", "HBO", "ATVP", "HULU", "PCOK", "PMTP", "STAN", "CRAV", "CR", "MA", "IT", "iT", "WEB", "HD", "SHO", "STARZ", "NOW", "VIU", "KKTV", "BILI", "B-GLOBAL", "R5"]
    private static let editionHeads: Set<String> = ["directors", "director's", "theatrical", "special", "extended", "collectors", "collector's", "anniversary", "ultimate", "final",
                                                    "definitive", "criterion", "remastered", "unrated", "international", "redux"]
    private static let extraWords: Set<String> = ["trailer", "trailers", "teaser", "featurette", "featurettes", "behindthescenes", "deletedscenes", "deletedscene", "deleted", "interview", "scene",
                                                  "short", "clip", "preview", "makingof", "promo", "bonus", "extra", "extras"]
    private static let blankWords: Set<String> = ["movie", "film", "video", "main", "mainfeature", "mainmovie", "mainfilm", "feature", "thefilm", "output", "untitled", "index", "play", "new", "temp", "test", "disc",
                                                  "disk", "dvd", "bluray", "正片", "影片", "电影", "電影", "视频", "視頻", "全片", "完整版", "主片", "新建文件夹", "未命名"]
    /// 方括号里整个就是它（后面可以带数字）：动画光盘里的片头片尾、菜单、宣传片
    private static let menuWords: Set<String> = ["ncop", "nced", "op", "ed", "pv", "cm", "menu", "iv", "mv", "credits", "opening", "ending", "logo", "preview", "trailer", "teaser", "webpreview", "event"]
    /// 全由这几样拼成的词：语言、字幕、画质的说法，不是片名（「国英双语中英字幕」「高清修复版」）
    private static let junkParts: Set<String> = [
        "国语", "國語", "粤语", "粵語", "英语", "日语", "韩语", "中文", "英文", "日文", "普通话", "台配", "国配", "原声", "双语", "雙語", "国英", "国粤", "國粵", "中英", "中日", "中韩", "简繁", "繁简", "简体", "簡體",
        "繁体", "繁體", "简中", "繁中", "简日", "繁日", "简英", "双字", "中字", "字幕", "配音", "音轨", "双音轨", "多音轨", "内封", "內封", "内嵌", "內嵌", "外挂", "特效", "高清", "超清", "超高清", "蓝光", "藍光", "原盘", "原盤", "修复版", "修復版",
        "修复", "收藏版", "典藏版", "纪念版", "完整版", "未删减版", "未删减", "未刪減", "无删减", "加长版", "加長版", "导演剪辑版", "導演剪輯版", "最终剪辑版", "公映版", "院线版", "无水印", "高码率", "高码", "高帧率", "杜比视界", "杜比", "视界", "全景声", "臻彩", "帧享",
        "重制版", "数码修复", "版", "和", "及", "+", "&", "/", "4k", "8k", "2k", "hd", "bd", "hdr", "tv", "dvd", "uhd", "3d", "2d", "无", "双", "多", "人工", "精校", "版本", "资源", "完整"]
    private static let adParts = ["www.", "http", ".com", ".net", ".org", ".cc", "字幕组", "字幕組", "字幕社", "压制", "壓制", "发布", "發布", "首发", "首發", "论坛", "論壇", "电影天堂", "电影港", "影视之家", "影视网", "剧集网", "资源网", "下载", "下載",
                                  "新番", "招募", "公众号", "微信", "群号", "分享", "小组", "小組", "工作室", "字幕", "raws", "fansub", "-sub", "studio"]

    /// 小写的一个词是不是画质、片源、编码。几万个文件名每个词都要问，不用 range(of:)
    private static func isSpec(_ s: String) -> Bool {
        if specWords.contains(s) { return true }
        let b = Array(s.utf8)
        guard let first = b.firstIndex(where: { $0 >= 48 && $0 <= 57 }) else { return dashed(b) }
        // 1080p、BD1080P、2160p60、[Bluray-1080p]；「sparks-dune-2160p」「05-1080p」不是
        var i = first
        while i < b.count {
            var k = i, n = 0
            while k < b.count, b[k] >= 48, b[k] <= 57, k - i < 5 { n = n * 10 + Int(b[k] - 48); k += 1 }
            if k < b.count, b[k] == 0x70 || b[k] == 0x69, [2160, 1080, 720, 4320, 1440, 576, 480, 540, 360].contains(n) {
                let rest = (b[..<i] + b[(k + 1)...]).filter { $0 != 45 && $0 != 95 }
                if i > 0, !rest.isEmpty, rest.allSatisfy({ $0 >= 48 && $0 <= 57 }) { return false }
                return rest.allSatisfy { $0 < 128 } && (rest.count <= 3 || specWords.contains(String(decoding: rest, as: UTF8.self)))
            }
            i = max(k, i + 1)
        }
        if first == 0, let e = b.firstIndex(where: { $0 < 48 || $0 > 57 }) {
            let rest = String(decoding: b[e...], as: UTF8.self)
            if ["bit", "bits", "bit-hevc", "fps", "mbps", "audio", "audios", "hz"].contains(rest) { return true }
            // 1920x1080
            if e >= 3, b[e] == 0x78, b.count - e >= 4, b[(e + 1)...].allSatisfy({ $0 >= 48 && $0 <= 57 }) { return true }
        }
        // DDP5、AAC2
        if b.count - first <= 2, first >= 2, b[first...].allSatisfy({ $0 >= 48 && $0 <= 57 }),
           ["ddpa", "ddp", "dd", "aac", "dts", "flac", "eac3", "ac3", "lpcm", "opus"].contains(String(decoding: b[..<first], as: UTF8.self)) { return true }
        return dashed(b)
    }

    /// x264-GRP、HEVC-10bit
    private static func dashed(_ b: [UInt8]) -> Bool {
        guard let d = b.firstIndex(of: 45), d > 1 else { return false }
        let head = String(decoding: b[..<d], as: UTF8.self)
        return head != "dd" && head != "dv" && isSpec(head)
    }

    /// 一个名字拆成码点来看。几万个文件名，一个个过正则要好几秒
    private struct Scan {
        private let raw: [UInt32]
        private let low: [UInt32]
        private var atoms: [Atom] = []
        private var tmdb: Int?
        private var imdb: String?
        private var adFirst = false

        init(_ name: String) {
            var r: [UInt32] = []
            r.reserveCapacity(name.utf8.count)
            // 「The%20Movie%202019.mkv」：下载工具把编码后的名字原样存下来了
            var n = name
            if name.utf8.contains(0x25), name.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), let d = name.removingPercentEncoding { n = d }
            // 「é」「が」拆成两个码点的（Mac 存的）合起来；没有组合符号的不用走这一趟
            if n.unicodeScalars.contains(where: { (0x300...0x36F).contains($0.value) || (0x3099...0x309A).contains($0.value) || (0x1100...0x11FF).contains($0.value) }) {
                n = n.precomposedStringWithCanonicalMapping
            }
            for c in n.unicodeScalars {
                switch c.value {
                case 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A: r.append(c.value - 0xFEE0)        // 全角的数字、字母
                case 0x3000, 0xA0, 0...0x1F: r.append(32)
                case 0x200B...0x200F, 0x202A...0x202E, 0x2060, 0xFEFF, 0xFE0F: continue
                case 0xFF08: r.append(0x28)
                case 0xFF09: r.append(0x29)
                case 0x3010, 0xFF3B, 0x3014: r.append(0x5B)
                case 0x3011, 0xFF3D, 0x3015: r.append(0x5D)
                default: r.append(c.value)
                }
            }
            raw = r
            low = r.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
        }

        // MARK: 认字的小工具

        private func at(_ i: Int, _ hi: Int) -> UInt32 { i >= 0 && i < hi ? low[i] : 0 }

        private static func string(_ l: ArraySlice<UInt32>) -> String {
            var b: [UInt8] = []
            b.reserveCapacity(l.count * 3)
            for c in l {
                switch c {
                case 0..<0x80: b.append(UInt8(c))
                case 0x80..<0x800: b.append(UInt8(0xC0 | c >> 6)); b.append(UInt8(0x80 | c & 0x3F))
                case 0x800..<0x10000: b.append(UInt8(0xE0 | c >> 12)); b.append(UInt8(0x80 | c >> 6 & 0x3F)); b.append(UInt8(0x80 | c & 0x3F))
                default: b.append(UInt8(0xF0 | (c >> 18 & 7))); b.append(UInt8(0x80 | c >> 12 & 0x3F)); b.append(UInt8(0x80 | c >> 6 & 0x3F)); b.append(UInt8(0x80 | c & 0x3F))
                }
            }
            return String(decoding: b, as: UTF8.self)
        }
        private func text(_ lo: Int, _ hi: Int) -> String { lo < hi ? Self.string(raw[lo..<hi]) : "" }
        private func lower(_ lo: Int, _ hi: Int) -> String { lo < hi ? Self.string(low[lo..<hi]) : "" }

        private func has(_ w: StaticString, _ i: Int, _ hi: Int) -> Int? {
            var k = i
            var ok = true
            w.withUTF8Buffer { b in
                if k + b.count > hi { ok = false; return }
                for c in b { if low[k] != UInt32(c) { ok = false; return }; k += 1 }
            }
            return ok ? k : nil
        }

        private func hasCJK(_ w: String, _ i: Int, _ hi: Int) -> Int? {
            var k = i
            for c in w.unicodeScalars { guard k < hi, low[k] == c.value else { return nil }; k += 1 }
            return k
        }

        /// 这一段里有没有 w。String.contains 要绕到 NSString，几万个名字吃不消
        private func holds(_ w: String, _ lo: Int, _ hi: Int) -> Bool {
            guard let c = w.unicodeScalars.first?.value else { return false }
            for i in lo..<max(lo, hi) where low[i] == c { if hasCJK(w, i, hi) != nil { return true } }
            return false
        }

        /// 连着的数字，最多 most 位；多了、没有都是 nil
        private func digits(_ i: inout Int, _ hi: Int, _ most: Int) -> Int? {
            var k = i, v = 0
            while k < hi, isDigit(low[k]) { if k - i >= most { return nil }; v = v * 10 + Int(low[k] - 48); k += 1 }
            if k == i { return nil }
            i = k
            return v
        }

        /// 「12」「十二」「一百零五」
        private func count(_ i: inout Int, _ hi: Int) -> Int? {
            if let n = digits(&i, hi, 4) { return n }
            var k = i, sum = 0, one = 0, any = false
            while k < hi, k - i < 7 {
                switch low[k] {
                case 0x96F6, 0x3007: one = 0
                case 0x4E00, 0x58F9: one = 1
                case 0x4E8C, 0x4E24, 0x8D30: one = 2
                case 0x4E09, 0x53C1: one = 3
                case 0x56DB, 0x8086: one = 4
                case 0x4E94, 0x4F0D: one = 5
                case 0x516D, 0x9646: one = 6
                case 0x4E03, 0x67D2: one = 7
                case 0x516B, 0x634C: one = 8
                case 0x4E5D, 0x7396: one = 9
                case 0x5341, 0x62FE: sum += (one == 0 ? 1 : one) * 10; one = 0
                case 0x767E, 0x4F70: sum += (one == 0 ? 1 : one) * 100; one = 0
                default:
                    if !any { return nil }
                    i = k
                    return sum + one
                }
                any = true
                k += 1
            }
            if !any { return nil }
            i = k
            return sum + one
        }

        private static func gap(_ c: UInt32) -> Bool { c == 32 || c == 46 || c == 95 || c == 45 }

        private func skip(_ i: inout Int, _ hi: Int) {
            var n = 0
            while i < hi, n < 3, Self.gap(low[i]) { i += 1; n += 1 }
        }

        private func spaces(_ i: inout Int, _ hi: Int) { while i < hi, low[i] == 32 { i += 1 } }

        private static func isSeparator(_ c: UInt32) -> Bool {
            switch c {
            case 32, 46, 95, 0x7E, 0xFF5E, 0x22, 0x201C, 0x201D, 0x300C...0x300F, 0x3001, 0x2605, 0x2606, 0x25C6, 0x25CF, 0x25A0, 0x3002: return true
            default: return false
            }
        }
        private static func isSlash(_ c: UInt32) -> Bool { c == 0x2F || c == 0x7C || c == 0x2215 || c == 0x2044 || c == 0xFF0F || c == 0xFF5C }
        private static func isDash(_ c: UInt32) -> Bool { c == 45 || (0x2010...0x2015).contains(c) || c == 0x2212 }

        // MARK: 拆开

        /// 先按括号分段，括号里的一段段看是年份、集号、规格还是片名
        mutating func split() {
            var i = 0, from = 0, id = 0
            while i < low.count {
                let c = low[i]
                let close: UInt32 = c == 0x5B ? 0x5D : c == 0x28 ? 0x29 : c == 0x7B ? 0x7D : c == 0x300A ? 0x300B : 0
                guard close != 0, let end = low[(i + 1)...].firstIndex(of: close) else { i += 1; continue }
                tokens(from, i, 0, 0)
                id += 1
                box(i + 1, end, c, id)
                i = end + 1
                from = i
            }
            tokens(from, low.count, 0, 0)
        }

        /// 「www.xxx.com」「xxx.com」：回结尾
        private func site(_ i: Int, _ hi: Int) -> Int? {
            if i > 0, isAlnum(low[i - 1]) || low[i - 1] == 45 { return nil }
            var k = has("www.", i, hi) ?? i
            let from = k
            while k < hi, isAlnum(low[k]) || low[k] == 45 { k += 1 }
            guard k - from >= 2, at(k, hi) == 46 else { return nil }
            for t in ["com", "net", "org", "cc", "vip", "xyz", "top", "info"] as [StaticString] {
                if let e = has(t, k + 1, hi), !isAlnum(at(e, hi)), from > i || t.utf8CodeUnitCount == 3 { return e }
            }
            return from > i ? k : nil
        }

        private mutating func tokens(_ lo: Int, _ hi: Int, _ box: UInt32, _ id: Int) {
            var i = lo, start = -1
            func flush(_ me: inout Scan, _ end: Int) {
                if start >= 0 { me.word(start, end, box, id) }
                start = -1
            }
            while i < hi {
                let c = low[i]
                if Self.isSeparator(c) || c == 0x5B || c == 0x5D || c == 0x28 || c == 0x29 || c == 0x7B || c == 0x7D || c == 0x300A || c == 0x300B { flush(&self, i); i += 1; continue }
                if Self.isSlash(c) { flush(&self, i); atoms.append(Atom(kind: .slash, lo: i, hi: i + 1, box: box, id: id)); i += 1; continue }
                if Self.isDash(c), i == lo || i + 1 == hi || Self.isSeparator(low[i - 1]) || Self.isSeparator(low[i + 1]) {
                    flush(&self, i)
                    atoms.append(Atom(kind: .dash, lo: i, hi: i + 1, box: box, id: id))
                    i += 1
                    continue
                }
                if isAlnum(c), let end = site(i, hi) {
                    // 「阳光电影www.xxx.com」：贴在前面的是网站名
                    if start >= 0 { atoms.append(Atom(kind: .junk, lo: start, hi: i, box: box, id: id)); start = -1 }
                    atoms.append(Atom(kind: .junk, lo: i, hi: end, box: box, id: id))
                    i = end
                    continue
                }
                if c == 0x40, let end = signature(&start, i, hi, box, id) { i = end; continue }
                if let (kind, end) = mark(i, hi), end > i {
                    flush(&self, i)
                    atoms.append(Atom(kind: kind, lo: i, hi: end, box: box, id: id))
                    i = end
                    continue
                }
                if start < 0 { start = i }
                i += 1
            }
            flush(&self, hi)
        }

        /// 「1080p.DTS@CHDBits」：后面的是发布组；「电影天堂@沙丘.2021」：前面的是网站；「Me@Home」就是片名里的字（回 nil）。
        /// start：正在收的那个词从哪儿开始。回接着从哪儿看
        private mutating func signature(_ start: inout Int, _ i: Int, _ hi: Int, _ box: UInt32, _ id: Int) -> Int? {
            let mark = atoms.last.map { $0.isMark && $0.hi == i } ?? false                  // 「第05集@某某压制」
            guard start >= 0 || mark else { return i + 1 }
            var end = i + 1
            while end < hi, !Self.isSeparator(low[end]) { end += 1 }
            if atoms.contains(where: { a in if case .year = a.kind { return true }; return a.kind == .spec || a.isMark }) {
                if start >= 0 { word(start, i, box, id) }
                atoms.append(Atom(kind: .junk, lo: i, hi: end, box: box, id: id))
                start = -1
                return end
            }
            let han = low[start..<i].contains(where: isCJK)
            if han, end >= low.count {                                                   // 「片名@字幕组.mkv」
                word(start, i, box, id)
                atoms.append(Atom(kind: .junk, lo: i, hi: end, box: box, id: id))
                start = -1
                return end
            }
            guard han || i + 1 < hi && isCJK(low[i + 1]) else { return nil }
            for k in atoms.indices where atoms[k].id == id && atoms[k].isText { atoms[k].kind = .junk }
            atoms.append(Atom(kind: .junk, lo: start, hi: i, box: box, id: id))
            start = -1
            return i + 1
        }

        /// 从 i 开始的是不是季、集、日期。回它的意思和结尾
        private func mark(_ i: Int, _ hi: Int) -> (Atom.Kind, Int)? {
            let c = low[i]
            if isAlnum(c), i > 0, isAlnum(low[i - 1]) { return nil }
            switch c {
            case 0x73: return markS(i, hi)
            case 0x65:                                                                   // e05、ep05、episode 5
                if var k = has("episode", i, hi) {
                    skip(&k, hi)
                    guard let n = digits(&k, hi, 4), !isAlnum(at(k, hi)) else { return nil }
                    return (.episode(season: nil, from: n, to: more(&k, hi, n), weak: true), k)
                }
                var k = i + 1
                if at(k, hi) == 0x70 { k += 1; if k < hi, Self.gap(low[k]) { k += 1 } }
                guard let n = digits(&k, hi, 4), !(n >= 1900 && n <= latest) else { return nil }
                let to = more(&k, hi, n)
                return isLetter(at(k, hi)) ? nil : (.episode(season: nil, from: n, to: to, weak: false), k)
            case 0x63:                                                                   // [Cap.101]：西班牙的写法，第 1 季第 1 集
                guard var k = has("cap", i, hi) else { return nil }
                skip(&k, hi)
                guard let n = digits(&k, hi, 4), n > 100, n % 100 > 0, !(n >= 1900 && n <= latest), !isAlnum(at(k, hi)) else { return nil }
                return (.episode(season: n / 100, from: n % 100, to: nil, weak: false), k)
            case 0x74, 0x6F:                                                             // temporada 1、T01E01、ova1、oad
                if var k = has("temporada", i, hi) { skip(&k, hi); return digits(&k, hi, 2).map { (.season($0), k) } }
                if c == 0x74 {
                    var k = i + 1
                    guard let s = digits(&k, hi, 2), at(k, hi) == 0x65 else { return nil }
                    k += 1
                    guard let n = digits(&k, hi, 3) else { return nil }
                    let to = more(&k, hi, n)
                    return isAlnum(at(k, hi)) ? nil : (.episode(season: s, from: n, to: to, weak: false), k)
                }
                guard var k = has("ova", i, hi) ?? has("oad", i, hi) else { return nil }
                if isAlnum(at(k, hi)), !isDigit(at(k, hi)) { return nil }
                var m = k
                skip(&m, hi)
                if let n = digits(&m, hi, 2), !isAlnum(at(m, hi)) { k = m; return (.special(n), k) }
                return (.special(nil), k)
            case 48...57: return markDigit(i, hi)
            case 0x23:                                                                   // #05
                var k = i + 1
                guard let n = digits(&k, hi, 3), !isAlnum(at(k, hi)) else { return nil }
                return (.episode(season: nil, from: n, to: nil, weak: true), k)
            case 0x7B2C: return markOrdinal(i, hi)
            case 0x5168, 0x5171:                                                         // 全12集、共12集、全集
                var k = i + 1
                spaces(&k, hi)
                if count(&k, hi) != nil {
                    spaces(&k, hi)
                    return [0x96C6, 0x8BDD, 0x8A71, 0x56DE, 0x671F, 0x5B63].contains(at(k, hi)) ? (.junk, k + 1) : nil
                }
                return c == 0x5168 && [0x96C6, 0x5B63].contains(at(i + 1, hi)) && !isCJK(at(i + 2, hi)) ? (.junk, i + 2) : nil
            case 0x66F4:                                                                 // 更新至12集、更至12、更新中
                guard var k = hasCJK("更新至", i, hi) ?? hasCJK("更新到", i, hi) ?? hasCJK("更至", i, hi) ?? hasCJK("更新中", i, hi) else { return nil }
                spaces(&k, hi)
                if at(k, hi) == 0x7B2C { k += 1 }
                _ = count(&k, hi)
                spaces(&k, hi)
                if [0x96C6, 0x8BDD, 0x8A71, 0x671F].contains(at(k, hi)) { k += 1 }
                return (.junk, k)
            case 0x5DF2, 0x5B8C, 0x8FDE, 0x9023:                                         // 已完结、完结、连载中
                guard let k = hasCJK("已完结", i, hi) ?? hasCJK("已完結", i, hi) ?? hasCJK("完结", i, hi) ?? hasCJK("完結", i, hi) ?? hasCJK("连载中", i, hi) ?? hasCJK("連載中", i, hi),
                      at(k, hi) != 0x7BC7 else { return nil }
                return (.junk, k)
            case 0x7279, 0x756A:                                                         // 特别篇、番外篇
                guard var k = hasCJK("特别篇", i, hi) ?? hasCJK("特別篇", i, hi) ?? hasCJK("特別編", i, hi) ?? hasCJK("番外篇", i, hi) ?? hasCJK("番外", i, hi) else { return nil }
                var m = k
                skip(&m, hi)
                if let n = digits(&m, hi, 3) { k = m; return (.special(n), k) }
                return (.special(nil), k)
            default: return nil
            }
        }

        private func markS(_ i: Int, _ hi: Int) -> (Atom.Kind, Int)? {
            var k = i + 1
            if let n = digits(&k, hi, 4) {
                let len = k - i - 1
                var m = k
                skip(&m, hi)
                if at(m, hi) == 0x65 {
                    m += at(m + 1, hi) == 0x70 ? 2 : 1
                    if let e = digits(&m, hi, 4) { return (.episode(season: n, from: e, to: more(&m, hi, e), weak: false), m) }
                }
                guard len <= 2 || i == 0 && k == hi && (1950...latest).contains(n), !isAlnum(at(k, hi)) else { return nil }
                if Self.isDash(at(k, hi)) || at(k, hi) == 0x7E {
                    m = k + 1
                    if at(m, hi) == 0x73 { m += 1 }
                    if let b = digits(&m, hi, 2), b > n, !isAlnum(at(m, hi)) { return (.span, m) }
                }
                return (.season(n), k)
            }
            for w in ["season", "saison", "stagione", "staffel"] as [StaticString] {
                guard var m = has(w, i, hi) else { continue }
                if at(m, hi) == 0x73 { m += 1 }
                skip(&m, hi)
                guard let n = digits(&m, hi, 4), n < 100 || i == 0 && m == hi && (1950...latest).contains(n), !isAlnum(at(m, hi)) else { return nil }
                k = m
                skip(&m, hi)
                if let e = has("episode", m, hi) ?? has("ep", m, hi) ?? has("e", m, hi) {
                    m = e
                    skip(&m, hi)
                    if let e = digits(&m, hi, 4) { return (.episode(season: n, from: e, to: more(&m, hi, e), weak: false), m) }
                }
                m = k
                if Self.isDash(at(m, hi)) || at(m, hi) == 0x7E {
                    m += 1
                    if let b = digits(&m, hi, 2), b > n, !isAlnum(at(m, hi)) { return (.span, m) }
                }
                return (.season(n), k)
            }
            if var m = has("special", i, hi) {
                if at(m, hi) == 0x73 { m += 1; if !isAlnum(at(m, hi)), i == 0 || m == hi { return (.special(nil), m) } }
                skip(&m, hi)
                guard let n = digits(&m, hi, 3), !isAlnum(at(m, hi)) else { return nil }
                return (.special(n), m)
            }
            guard var m = has("sp", i, hi) else { return nil }
            if at(m, hi) == 0x73, !isAlnum(at(m + 1, hi)) { m += 1 }
            if !isAlnum(at(m, hi)) { return (.special(nil), m) }
            guard let n = digits(&m, hi, 3), !isAlnum(at(m, hi)) else { return nil }
            return (.special(n), m)
        }

        /// 一个文件几集：E05E06、E05-E06、E05-06、E05-S01E06。顺便吃掉 v2
        private func more(_ i: inout Int, _ hi: Int, _ from: Int) -> Int? {
            if at(i, hi) == 0x76, isDigit(at(i + 1, hi)), !isAlnum(at(i + 2, hi)) { i += 2 }
            var last: Int?
            for _ in 0..<12 {
                var k = i
                let glue = at(k, hi)
                let line = Self.isDash(glue) || glue == 0x7E || glue == 0x26 || glue == 0x2B
                if line || Self.gap(glue) { k += 1 }
                var m = k
                if at(m, hi) == 0x73 { m += 1; if digits(&m, hi, 2) == nil { break }; if at(m, hi) != 0x65 { break } }
                if at(m, hi) == 0x65 {
                    m += at(m + 1, hi) == 0x70 ? 2 : 1
                } else if !line || m != k { break }
                guard let n = digits(&m, hi, 4), !isAlnum(at(m, hi)) || at(m, hi) == 0x65, n > (last ?? from), n - from <= 60 else { break }
                last = n
                i = m
            }
            return last
        }

        /// 日期后面跟着的时间（「2023-05-06 19-00-00」「.22-00」）：一起算日期的，不是第几集
        private func clock(_ k: Int, _ hi: Int, _ day: Int) -> Int {
            var m = k
            while m < hi, m - k < 3, Self.gap(low[m]) { m += 1 }
            let from = m
            guard from > k, let h = digits(&m, hi, 6) else { return k }
            func ends(_ m: Int) -> Bool { !isAlnum(at(m, hi)) && !(m < hi && isCJK(low[m])) }
            switch m - from {
            case 2 where h < 24: break
            // 「2023-05-06 8-00」
            case 1 where low[from - 1] == 32: break
            // 连着写的：「20230506 1900」「20230506_193015」
            // 「20221231 2022-2023」「20230506.2023」写的是年份
            case 4: return h / 100 < 24 && h % 100 < 60 && ends(m) && h != day / 10_000 ? m : k
            case 6: return h / 10_000 < 24 && h / 100 % 100 < 60 && h % 100 < 60 && ends(m) ? m : k
            default: return k
            }
            let sep = at(m, hi)
            guard sep == 45 || sep == 46 || sep == 58 || sep == 95 else { return k }
            m += 1
            let to = m
            guard let n = digits(&m, hi, 2), m - to == 2, n < 60 else { return k }
            if at(m, hi) == sep { var x = m + 1; if let c = digits(&x, hi, 2), x == m + 3, c < 60 { m = x } }
            // 「2023-05-06 - 01-02」「2023.05.06.01-02」：第 1 到 2 集，不是一点零二分
            if sep == 45, m - to == 2, n > h, n - h <= 3, from - k == 3 || at(k - 3, hi) == 46 { return k }
            // 「2023.05.06-05.13」：从哪天到哪天
            if sep == 46, from - k == 1, low[k] == 45, at(k - 3, hi) == 46, (1...12).contains(h), (1...14).contains((h - day / 100 % 100) * 30 + n - day % 100) { return k }
            return ends(m) ? m : k
        }

        /// 日期后面的时间，写成「19:00」「12:30:45」
        private func hour(_ lo: Int, _ hi: Int) -> String? {
            var k = lo, runs = 0
            if hi - lo >= 8, low[lo..<(lo + 8)].allSatisfy(ExternalNaming.isDigit) { k = lo + 8 } else {
                while k < hi, runs < 3 {
                    while k < hi, ExternalNaming.isDigit(low[k]) { k += 1 }
                    runs += 1
                    if runs < 3 { while k < hi, !ExternalNaming.isDigit(low[k]) { k += 1 } }
                }
            }
            var d = Array(text(k, hi).filter { ("0"..."9").contains($0) })
            if d.count % 2 == 1 { d.insert("0", at: 0) }
            guard d.count == 4 || d.count == 6 else { return nil }
            let t = String(d[0...1]) + ":" + String(d[2...3])
            return d.count == 4 || d[4] == "0" && d[5] == "0" ? t : t + ":" + String(d[4...5])
        }

        /// 日期和时间连着写的十四位、十二位：「今日说法_CCTV1_20230506123800」
        private func moment(_ i: Int, _ hi: Int) -> (Int, Int)? {
            var n = i
            while n < hi, isDigit(low[n]) { n += 1 }
            guard i > 0, n - i == 14 || n - i == 12, !isAlnum(at(n, hi)) else { return nil }
            func two(_ k: Int) -> Int { Int(low[i + k] - 48) * 10 + Int(low[i + k + 1] - 48) }
            let y = two(0) * 100 + two(2)
            guard (1990...latest).contains(y), (1...12).contains(two(4)), (1...31).contains(two(6)), two(8) < 24, two(10) < 60, n - i == 12 || two(12) < 60 else { return nil }
            return (y * 10000 + two(4) * 100 + two(6), n)
        }

        private func markDigit(_ i: Int, _ hi: Int) -> (Atom.Kind, Int)? {
            if let (day, end) = moment(i, hi) { return (.date(day), end) }
            var k = i
            // 日期：2023.05.06、20230506、2023年5月6日
            if var y = digits(&k, hi, 8) {
                let len = k - i
                if len == 8 {
                    let m = y / 100 % 100, d = y % 100
                    y /= 10000
                    return !isAlnum(at(k, hi)) && (1950...latest).contains(y) && (1...12).contains(m) && (1...31).contains(d) ? (.date(y * 10000 + m * 100 + d), clock(k, hi, y * 10000 + m * 100 + d)) : nil
                }
                if len == 4, (1950...latest).contains(y) {
                    var m = k
                    let a = at(m, hi)
                    m += 1
                    if a == 46 || a == 45 || a == 95 || a == 32 || a == 0x5E74 {
                        let from = m
                        if let mon = digits(&m, hi, 2), (1...12).contains(mon), a == 0x5E74 || m - from == 2 {
                            let b = at(m, hi)
                            m += 1
                            let to = m
                            if b == a || b == 0x6708, let d = digits(&m, hi, 2), (1...31).contains(d), a == 0x5E74 || m - to == 2, !isAlnum(at(m, hi)) {
                                if at(m, hi) == 0x65E5 { m += 1 }
                                return (.date(y * 10000 + mon * 100 + d), clock(m, hi, y * 10000 + mon * 100 + d))
                            }
                        }
                    }
                }
            }
            k = i
            guard let n = digits(&k, hi, 4) else { return nil }
            let len = k - i
            if len <= 2, at(k, hi) == 0x78 {                                             // 1x05
                var m = k + 1
                let from = m
                if let e = digits(&m, hi, 3), m - from >= 2, !isAlnum(at(m, hi)) { return (.episode(season: n, from: e, to: more(&m, hi, e), weak: true), m) }
            }
            if len <= 2, var m = has("st", k, hi) ?? has("nd", k, hi) ?? has("rd", k, hi) ?? has("th", k, hi) {
                skip(&m, hi)
                if let e = has("season", m, hi), !isAlnum(at(e, hi)) { return (.season(n), e) }
            }
            // 05集、12集全、1-12集、1-3季
            var m = k, last: Int?
            if Self.isDash(at(m, hi)) || at(m, hi) == 0x7E { m += 1; if let b = digits(&m, hi, 4), b > n { last = b } else { m = k } }
            spaces(&m, hi)
            switch at(m, hi) {
            case 0x5B63 where last != nil: return (.span, m + 1)
            case 0x96C6, 0x8BDD, 0x8A71, 0x671F:
                var e = m + 1
                spaces(&e, hi)
                if at(e, hi) == 0x5168 { return (.junk, e + 1) }
                if let last, last - n > 3 { return (.junk, m + 1) }
                return (.episode(season: nil, from: n, to: last, weak: at(m, hi) == 0x671F), m + 1)
            default: return nil
            }
        }

        /// 第二季、第 05 集、第十二话、第 1 期
        private func markOrdinal(_ i: Int, _ hi: Int) -> (Atom.Kind, Int)? {
            var k = i + 1
            spaces(&k, hi)
            guard let n = count(&k, hi) else { return nil }
            var last: Int?
            var m = k
            spaces(&m, hi)
            if Self.isDash(at(m, hi)) || at(m, hi) == 0x7E || at(m, hi) == 0x81F3 || at(m, hi) == 0x5230 {
                m += 1
                spaces(&m, hi)
                if at(m, hi) == 0x7B2C { m += 1 }
                if let b = count(&m, hi), b > n { last = b; k = m }
            }
            spaces(&k, hi)
            switch at(k, hi) {
            case 0x5B63: return at(k + 1, hi) == 0x5EA6 ? nil : (last == nil ? .season(n) : .span, k + 1)
            case 0x96C6, 0x8BDD, 0x8A71: return last.map { $0 - n > 60 } == true ? (.junk, k + 1) : (.episode(season: nil, from: n, to: last, weak: false), k + 1)
            case 0x56DE, 0x671F: return (.episode(season: nil, from: n, to: last, weak: true), k + 1)
            default: return nil
            }
        }

        /// 一个词是什么
        private mutating func word(_ lo: Int, _ hi: Int, _ box: UInt32, _ id: Int) {
            func add(_ k: Atom.Kind, _ a: Int, _ b: Int) { atoms.append(Atom(kind: k, lo: a, hi: b, box: box, id: id)) }
            var k = lo
            if let n = digits(&k, hi, 9) {
                let len = k - lo, padded = len > 1 && low[lo] == 48
                // 05v2、12END、12完
                var e = k
                if at(e, hi) == 0x76, isDigit(at(e + 1, hi)) { e += 2 }
                if let x = has("end", e, hi) ?? has("fin", e, hi) ?? hasCJK("完", e, hi) ?? hasCJK("終", e, hi) ?? hasCJK("终", e, hi) { e = x }
                if e == hi {
                    if len == 4, (1900...latest).contains(n), e == k { return add(.year(n), lo, hi) }
                    return add(.number(n, padded: padded || e > k), lo, hi)
                }
                if at(k, hi) == 0x5E74, k + 1 == hi, len == 4, (1900...latest).contains(n) { return add(.year(n), lo, hi) }
                if Self.isDash(at(k, hi)) || at(k, hi) == 0x7E {
                    e = k + 1
                    let from = e
                    if let b = digits(&e, hi, 9), e == hi {
                        if len == 4, (1900...latest).contains(n) { return add(.year(n), lo, hi) }         // 2011-2019：头一年
                        if len == 1, e - from == 2 { return add(.episode(season: n, from: b, to: nil, weak: true), lo, hi) }      // 1-05
                        if b > n, len <= 4 { return add(.range(n, b), lo, hi) }
                    }
                    if e == hi, len == 4, (1900...latest).contains(n) { return add(.year(n), lo, hi) }          // 2011-
                }
            }
            let s = lower(lo, hi)
            if isSpec(s) { return add(.spec, lo, hi) }
            if s == "aka" { return add(.aka, lo, hi) }
            if looseWords.contains(s) || upperWords.contains(text(lo, hi)) { return add(.loose, lo, hi) }
            if s.hasPrefix("tt"), hi - lo >= 9, hi - lo <= 12, low[(lo + 2)..<hi].allSatisfy(isDigit) { imdb = imdb ?? s; return add(.junk, lo, hi) }
            if (s.hasPrefix("tmdb") || s.hasPrefix("tvdb") || s.hasPrefix("imdb") || s.hasPrefix("auto-")), identify(lo, hi) { return add(.junk, lo, hi) }
            // 粘在一起的：Dune-2160p、流浪地球2-2023、movie-trailer
            if let d = low[lo..<hi].lastIndex(where: Self.isDash), d > lo, d + 1 < hi {
                let t = lower(d + 1, hi)
                var y = d + 1
                let year = digits(&y, hi, 4).flatMap { y == hi && y - d == 5 && (1900...latest).contains($0) ? $0 : nil }
                if isSpec(t) || t == "sample" || extraWords.contains(t) || year != nil || madeOf(junkParts, d + 1, hi, 5) { word(lo, d, box, id); word(d + 1, hi, box, id); return }
                // 狂飙-05；SG-1、Apollo-13 是一个词
                if hi - d <= 5, low[(d + 1)..<hi].allSatisfy(isDigit), low[d + 1] == 48 || isCJK(low[d - 1]) {
                    word(lo, d, box, id)
                    if low[d + 1] == 48 { add(.dash, d, d + 1) }
                    word(d + 1, hi, box, id)
                    return
                }
                // 速度与激情1-9
                var c = d
                while c > lo, isDigit(low[c - 1]) { c -= 1 }
                if c > lo, c < d, isCJK(low[c - 1]), low[(d + 1)..<hi].allSatisfy(isDigit) { word(lo, c, box, id); word(c, hi, box, id); return }
            }
            let cjk = low[lo..<hi].contains(where: isCJK)
            if cjk {
                if madeOf(junkParts, lo, hi, 5) { return add(.junk, lo, hi) }
                // 1080P国语中字、4K修复版、国语1080p、漫长的季节4K：规格贴着汉字写，从中间断开
                if let cut = (lo + 1..<hi).first(where: { isCJK(low[$0]) != isCJK(low[$0 - 1]) }) {
                    let a = lower(lo, cut)
                    if !isCJK(low[lo]), isSpec(a) || ["hd", "bd", "tc", "ts", "hq", "web"].contains(a) && madeOf(junkParts, cut, hi, 5) { add(.spec, lo, cut); word(cut, hi, box, id); return }
                }
                if let cut = (lo + 1..<hi).last(where: { isCJK(low[$0]) != isCJK(low[$0 - 1]) }), !isCJK(low[cut]), isSpec(lower(cut, hi)) || ["hd", "bd"].contains(lower(cut, hi)) {
                    word(lo, cut, box, id)
                    add(.spec, cut, hi)
                    return
                }
                // 射雕英雄传83版、1983版、97版天龙八部
                if let v = low[lo..<hi].firstIndex(of: 0x7248) {
                    var from = v
                    while from > lo, isDigit(low[from - 1]) { from -= 1 }
                    k = from
                    if let n = digits(&k, v, 4), v - from == 4 ? (1950...latest).contains(n) : v - from == 2 && (n >= 50 || n <= latest % 100) {
                        if from > lo { word(lo, from, box, id) }
                        add(.year(n >= 1900 ? n : n >= 50 ? 1900 + n : 2000 + n), from, v + 1)
                        if v + 1 < hi { word(v + 1, hi, box, id) }
                        return
                    }
                }
                // 「H-哈利波特」
                if Self.isDash(at(lo + 1, hi)), lo + 2 < hi, isInitial(lo, lo + 2) { return word(lo + 2, hi, box, id) }
                // 满江红2023
                k = hi - 4
                if k > lo, isCJK(low[k - 1]), k < 2 || hasCJK("回答", k - 2, hi) == nil, let n = digits(&k, hi, 4), k == hi, (1950...latest).contains(n) { word(lo, hi - 4, box, id); add(.year(n), hi - 4, hi); return }
                if holds("新番", lo, hi) || holds("www", lo, hi) { return add(.junk, lo, hi) }
            } else if s == "www" { return add(.junk, lo, hi) }
            add(.word, lo, hi)
        }

        /// 「A 奥本海默」「X 星际穿越」：网盘里按拼音首字母排，字母不是片名里的。首字母对不上的（X 战警、G 风暴）留着。
        /// 一级汉字在 GB 2312 里就是按拼音排的，看落在哪一段；二级字、繁体字认不出，当对不上
        private func isInitial(_ letter: Int, _ han: Int) -> Bool {
            guard letter < low.count, han < low.count, isLetter(low[letter]), let c = Unicode.Scalar(low[han]),
                  let b = String(Character(c)).data(using: String.Encoding(rawValue: 0x8000_0632)), b.count == 2 else { return false }
            let code = Int(b[b.startIndex]) << 8 | Int(b[b.startIndex + 1])
            let starts: [(Int, Character)] = [(0xB0A1, "a"), (0xB0C5, "b"), (0xB2C1, "c"), (0xB4EE, "d"), (0xB6EA, "e"), (0xB7A2, "f"), (0xB8C1, "g"), (0xB9FE, "h"), (0xBBF7, "j"), (0xBFA6, "k"), (0xC0AC, "l"), (0xC2E8, "m"),
                                              (0xC4C3, "n"), (0xC5B6, "o"), (0xC5BE, "p"), (0xC6DA, "q"), (0xC8BB, "r"), (0xC8F6, "s"), (0xCBFA, "t"), (0xCDDA, "w"), (0xCEF4, "x"), (0xD1B9, "y"), (0xD4D1, "z"), (0xD7FA, " ")]
            guard let k = starts.lastIndex(where: { $0.0 <= code }) else { return false }
            return starts[k].1.unicodeScalars.first?.value == low[letter]
        }

        private func madeOf(_ set: Set<String>, _ lo: Int, _ hi: Int, _ longest: Int) -> Bool {
            guard hi - lo <= 24 else { return false }
            var reach = [Bool](repeating: false, count: hi - lo + 1)
            reach[0] = true
            for i in 0..<(hi - lo) where reach[i] {
                for n in 1...longest where i + n <= hi - lo { if !reach[i + n], set.contains(lower(lo + i, lo + i + n)) { reach[i + n] = true } }
            }
            return reach[hi - lo]
        }

        // MARK: 括号里的一段

        private mutating func box(_ lo: Int, _ hi: Int, _ c: UInt32, _ id: Int) {
            var lo = lo, hi = hi
            while lo < hi, low[lo] == 32 { lo += 1 }
            while hi > lo, low[hi - 1] == 32 { hi -= 1 }
            guard lo < hi else { return }
            func add(_ k: Atom.Kind) { atoms.append(Atom(kind: k, lo: lo, hi: hi, box: c, id: id)) }
            if identify(lo, hi) { return add(.junk) }
            let all = lower(lo, hi)
            if all.hasPrefix("edition-") { return add(.loose) }
            if c != 0x300A, adParts.contains(where: { holds($0, lo, hi) }), !(c == 0x28 && all.hasPrefix("www") == false && !low[lo..<hi].contains(where: isCJK)) {
                if atoms.isEmpty { adFirst = true }
                return add(.junk)
            }
            // [ABCD1234]：校验码
            if c == 0x5B, hi - lo == 8, low[lo..<hi].allSatisfy({ isDigit($0) || ($0 >= 97 && $0 <= 102) }), low[lo..<hi].contains(where: isLetter), low[lo..<hi].contains(where: isDigit) { return add(.junk) }

            let before = atoms.count
            tokens(lo, hi, c, id)
            let inner = atoms[before...].filter { $0.kind != .dash }
            atoms.removeSubrange(before...)
            guard !inner.isEmpty else { return }
            if c == 0x300A { atoms.append(contentsOf: inner.map { var a = $0; if a.kind != .dash { a.kind = .word }; return a }); return }

            let marks = inner.filter(\.isMark)
            if !marks.isEmpty {
                // [排球少年!!第四季]：季号前面的是片名
                atoms.append(contentsOf: inner.prefix { !$0.isMark }.filter(\.isText))
                atoms.append(contentsOf: marks)
                atoms.append(contentsOf: inner.filter { $0.kind == .spec })
                return
            }
            let years = inner.filter { if case .year = $0.kind { return true }; return false }
            let words = inner.filter { $0.kind == .word }
            if let y = years.last, words.count <= 1 { atoms.append(y); atoms.append(contentsOf: inner.filter { $0.kind == .spec }); return }
            if case .number(let n, let padded)? = inner.first?.kind, inner.dropFirst().allSatisfy({ !$0.isText }) {
                // [05] 是集号；(500) 是片名里的
                if c == 0x5B && hi - lo <= 12 || padded { atoms.append(Atom(kind: .episode(season: nil, from: n, to: nil, weak: false), lo: lo, hi: hi, box: c, id: id)) }
                else { add(.word) }
                atoms.append(contentsOf: inner.filter { $0.kind == .spec })
                return
            }
            if case .range(let a, let b)? = inner.first?.kind, inner.count == 1 { return add(b - a <= 3 ? .episode(season: nil, from: a, to: b, weak: false) : .junk) }
            // 有一半以上是规格的整段算规格：[BDRip 1920x1080 x265 FLAC]
            let specs = inner.filter { $0.kind == .spec }
            if !specs.isEmpty, inner[0].kind == .spec || specs.count * 2 >= inner.count { atoms.append(contentsOf: specs); return }
            if words.isEmpty { return add(inner.contains { $0.kind == .loose } ? .loose : .junk) }
            atoms.append(contentsOf: inner)
        }

        /// {tmdb-438631}、[tmdbid=438631]、{imdb-tt1160419}、[tvdbid-…]、[auto-m550-r13]（Cuven 自己的追踪码）
        private mutating func identify(_ lo: Int, _ hi: Int) -> Bool {
            var found = false
            var i = lo
            while i < hi {
                if i > lo, isAlnum(low[i - 1]) { i += 1; continue }
                func number(_ from: Int, _ most: Int) -> (Int, Int)? {
                    var k = from
                    if let e = has("id", k, hi) { k = e }
                    while k < hi, low[k] == 45 || low[k] == 61 || low[k] == 58 || low[k] == 32 || low[k] == 95 { k += 1 }
                    return digits(&k, hi, most).map { ($0, k) }
                }
                if let k = has("tmdb", i, hi), let (n, e) = number(k, 9) {
                    if n > 0 { tmdb = tmdb ?? n }
                    found = true
                    i = e
                } else if let k = has("tvdb", i, hi), let (_, e) = number(k, 9) {
                    found = true
                    i = e
                } else if low[i] == 0x74, at(i + 1, hi) == 0x74 {
                    var k = i + 2
                    if digits(&k, hi, 10) != nil, k - i >= 9, !isAlnum(at(k, hi)) { imdb = imdb ?? lower(i, k); found = true; i = k } else { i += 1 }
                } else if let k = has("auto-m", i, hi) ?? has("auto-tv", i, hi) {
                    var k = k
                    if let n = digits(&k, hi, 9), n > 0 {
                        if at(k, hi) == 0x73 { k += 1; _ = digits(&k, hi, 3) }
                        if at(k, hi) == 45, at(k + 1, hi) == 0x72 { tmdb = tmdb ?? n; found = true; return found }
                    }
                    i += 1
                } else { i += 1 }
            }
            return found
        }

        // MARK: 合起来

        mutating func finish() -> Reading {
            var r = Reading()
            r.parsed.tmdb = tmdb
            r.parsed.imdb = imdb
            settleSpecials()
            // 「Show #1 - S01E05」：后面有写明了季的，前面的「#1」是片名里的
            if let k = atoms.lastIndex(where: { if case .episode(_?, _, _, _) = $0.kind { return true }; return false }) {
                for i in 0..<k { if case .episode(nil, _, _, true) = atoms[i].kind { atoms[i].kind = .word } }
            }
            pairNumbers()
            // 「Dual.2022」「IT.2017」：打头的不是版本，是片名
            if let f = atoms.first, f.kind == .loose, f.box == 0, !["hd", "bd", "tc", "ts", "hq", "cam", "web", "chs", "cht", "gb", "big5", "r5"].contains(lower(f.lo, f.hi)) { atoms[0].kind = .word }
            r.extra = isExtra()
            r.specs = atoms.filter { $0.kind == .spec }.map { text($0.lo, $0.hi) }

            // 片名从哪儿开始、到哪儿为止
            let first = atoms.firstIndex { $0.isText } ?? atoms.count
            let markAt = atoms.firstIndex { $0.isMark } ?? atoms.count
            var stop = markAt
            if let i = atoms.indices.first(where: { $0 > first && atoms[$0].kind == .spec }) { stop = min(stop, i) }

            // 年份：片名后面最后一个。括号里的优先：「2012 (2009)」「银翼杀手 2049 (2017)」
            var yearAt: Int?
            for i in atoms.indices where i < stop {
                guard case .year = atoms[i].kind else { continue }
                if atoms[i].box != 0 { if yearAt.map({ atoms[$0].box == 0 }) ?? true || i > first { yearAt = i } }
                else if i > first, yearAt.map({ atoms[$0].box == 0 }) ?? true { yearAt = i }
                else if i == first, yearAt == nil, leadsWithYear(i, stop) { yearAt = i }
            }
            if yearAt == nil {
                // 「剧名.S01E05.2023.2160p」「片名.4K.2019」：写在后面的。集名里的年份（S01E05.1969.1080p）分不出，紧跟着规格或者结尾才算
                yearAt = atoms.indices.first { i in
                    guard i >= stop, i > first || i > markAt, case .year = atoms[i].kind else { return false }
                    return i + 1 == atoms.count || atoms[i + 1].kind == .spec || atoms[i + 1].kind == .junk || i == markAt + 1
                }
            }
            if let i = yearAt, case .year(let y) = atoms[i].kind {
                r.parsed.year = y
                if i > first { stop = min(stop, i) }
            }

            var body = Array(atoms.indices[..<min(stop, atoms.count)]).filter { $0 != yearAt }
            trim(&body)
            if body.count > 1, let f = body.first, atoms[f].hi - atoms[f].lo == 1, let n = body.dropFirst().first(where: { atoms[$0].isText }), isInitial(atoms[f].lo, atoms[n].lo) { body.removeFirst(); trim(&body) }
            // 「名侦探柯南 001-100」：里面装着第几到第几，不是片名
            if body.count > 1, let e = body.last, case .range(let a, let b) = atoms[e].kind, b - a > 3 { r.pack = a...b; body.removeLast(); trim(&body) }
            episodes(&r, &body, markAt, yearAt)
            name(&r, body)
            if r.parsed.title.isEmpty { leftover(&r, markAt) }
            behind(&r, markAt)
            r.evidence = r.parsed.year != nil || tmdb != nil || imdb != nil || r.parsed.season != nil || r.span
            blank(&r)
            if r.parsed.title.isEmpty, atoms.count == 1, case .year(let y) = atoms[0].kind, atoms[0].box == 0 {
                r.parsed.title = String(y); r.parsed.year = nil; r.yearOnly = true; r.evidence = false
            }
            return r
        }

        /// 名字打头的年份算年份还是片名：「2009.阿凡达」「2009 - Avatar」是年份，「2001.A.Space.Odyssey」「2012」是片名
        private func leadsWithYear(_ i: Int, _ stop: Int) -> Bool {
            guard i + 1 < stop else { return false }
            if atoms[i + 1].kind == .dash { return i + 2 < stop }
            if low[atoms[i].hi - 1] == 0x7248 { return true }                             // 83版射雕英雄传
            let sep = at(atoms[i].hi, low.count)
            return (sep == 46 || sep == 95) && atoms[i + 1].kind == .word && isCJK(low[atoms[i + 1].lo])
        }

        /// SP、OVA 打头、后面跟着字的是片名（日剧《SP》），不是特别篇
        private mutating func settleSpecials() {
            guard let i = atoms.firstIndex(where: { if case .special = $0.kind { return true }; return false }), atoms[i].box == 0, !isCJK(low[atoms[i].lo]) else { return }
            if !atoms[..<i].contains(where: \.isText), atoms[(i + 1)...].contains(where: { $0.kind == .word }) { atoms[i].kind = .word }
        }

        /// 「S2 - 05」「第二季 05」「名字 - 105 [1080p]」：数字单独站着，靠前后认
        private mutating func pairNumbers() {
            func number(_ i: Int) -> (Int, Int?, Bool)? {
                guard i < atoms.count, atoms[i].box == 0 else { return nil }
                switch atoms[i].kind {
                case .number(let n, let p) where atoms[i].hi - atoms[i].lo <= 7 && n < 5000: return (n, nil, p)
                case .range(let a, let b) where b - a <= 3: return (a, b, true)
                default: return nil
                }
            }
            var ends: Int?
            /// 数字后面断得干净：结尾、括号、规格、又一个横杠
            func clean(_ i: Int) -> Bool {
                guard i < atoms.count else { return true }
                switch atoms[i].kind {
                case .word where ["end", "fin", "完", "終", "终"].contains(lower(atoms[i].lo, atoms[i].hi)) && atoms[i].box == 0 && clean(i + 1):
                    ends = i
                    return true
                case .word, .number, .range, .year: return atoms[i].box != 0
                default: return true
                }
            }
            guard !atoms.contains(where: { if case .episode = $0.kind { return true }; return false }) else { return }
            if let s = atoms.firstIndex(where: { if case .season = $0.kind { return true }; return false }) {
                let i = s + 1 < atoms.count && atoms[s + 1].kind == .dash ? s + 2 : s + 1
                if let (n, to, _) = number(i) { atoms[i].kind = .episode(season: nil, from: n, to: to, weak: false) }
                return
            }
            // .5 是总集篇：「12.5」的 5 自己成了一个词
            func half(_ i: Int) -> Bool {
                guard i + 1 < atoms.count, case .number(5, _) = atoms[i + 1].kind else { return false }
                return at(atoms[i].hi, low.count) == 46 && atoms[i + 1].lo == atoms[i].hi + 1
            }
            guard let d = atoms.indices.last(where: { i in
                guard i > 0, atoms[i].kind == .dash, let (_, _, padded) = number(i + 1) else { return false }
                return clean(i + 2) || padded || half(i + 1)
            }), atoms[..<d].contains(where: { $0.isText }), let (n, to, _) = number(d + 1) else { return }
            if let ends { atoms[ends].kind = .junk }
            // 年份在数字后面的是电影合集里的序号：「Harry Potter - 01 - The Sorcerer's Stone (2001)」
            if atoms[(d + 2)...].contains(where: { if case .year = $0.kind { return true }; return false }) { return }
            if half(d + 1) { atoms[d + 1].kind = .special(n); atoms.remove(at: d + 2) } else { atoms[d + 1].kind = .episode(season: nil, from: n, to: to, weak: false) }
        }

        private func isExtra() -> Bool {
            let texts = atoms.indices.filter { atoms[$0].kind == .word || atoms[$0].kind == .loose }
            for i in texts {
                let w = lower(atoms[i].lo, atoms[i].hi)
                if w == "sample" || w == "samples" { return true }
                if w.hasPrefix("ncop") || w.hasPrefix("nced") || w == "creditless" { return true }
                // 名字的最后一个词、或者规格后面的：Dune-trailer、Dune.2021.Trailer.1080p
                if extraWords.contains(w), texts.count > 1 || atoms.count > 1, atoms[i].box == 0 {
                    let later = atoms[(i + 1)...].contains { $0.isText }
                    let cut = atoms[..<i].contains { $0.kind == .spec || { if case .year = $0.kind { return true }; return false }($0) }
                    if !later && (cut || at(atoms[i].lo - 1, low.count) == 45) || cut && !atoms[..<i].contains(where: \.isMark) { return true }
                }
                if atoms[i].box == 0x5B {
                    let bare = String(w.unicodeScalars.filter { $0.value >= 97 && $0.value <= 122 })
                    if menuWords.contains(bare), atoms.filter({ $0.id == atoms[i].id }).count <= 2 { return true }
                }
            }
            guard low.contains(where: isCJK) else { return false }
            func any(_ w: String) -> Bool { holds(w, 0, low.count) }
            if any("预告") && !any("预告犯") || any("預告") { return true }
            // 「S00E01 - 花絮集」是媒体管家收在特别篇里的
            if atoms.contains(where: { if case .episode(season: 0, _, _, _) = $0.kind { return true }; return false }) { return false }
            return ["花絮", "片花", "样片", "樣片", "幕后特辑", "幕後特輯", "制作特辑", "抢先看"].contains(where: any)
        }

        /// 去掉片名两头的杂项：前面的规格、横杠，后面的版本、平台
        private func trim(_ b: inout [Int]) {
            b.removeAll { atoms[$0].kind == .junk }
            while let f = b.first, atoms[f].kind == .spec || atoms[f].kind == .dash || atoms[f].kind == .slash { b.removeFirst() }
            func bare(_ i: Int) -> String { lower(atoms[i].lo, atoms[i].hi) }
            func article(_ l: ArraySlice<Int>) -> Bool { l.allSatisfy { ["the", "a", "an"].contains(bare($0)) } }
            while let e = b.last {
                switch atoms[e].kind {
                case .dash, .slash, .spec, .aka: b.removeLast(); continue
                case .loose where atoms[e].box != 0: b.removeLast(); continue
                case .loose where b.count > 1 && !article(b.dropLast()):
                    // 全是大写的名字分不出 MAX 是平台还是片名：只在名字里有别的写法时去掉
                    b.removeLast()
                    continue
                case .word where b.count > 2 && ["cut", "edition", "version"].contains(bare(e)):
                    let h = b[b.count - 2]
                    guard editionHeads.contains(bare(h)) else { return }
                    var n = 2
                    if ["the"].contains(bare(b[b.count - 3])) { n = 3 }
                    guard b.count > n, !article(b.dropLast(n)) else { return }
                    b.removeLast(n)
                    continue
                default: return
                }
            }
        }

        /// 第几季、第几集
        private func episodes(_ r: inout Reading, _ body: inout [Int], _ markAt: Int, _ yearAt: Int?) {
            var season: Int?, end = 0
            for a in atoms {
                switch a.kind {
                case .season(let n): season = season ?? n
                case .span: r.span = true
                case .date(let d) where r.date == nil:
                    r.date = d
                    r.clock = hour(a.lo, a.hi)
                    r.timed = r.clock != nil && !low[(a.hi - 4)..<a.hi].allSatisfy(ExternalNaming.isDigit)
                    r.subtitle = subtitle(after: a.hi, lens: r.clock != nil)
                case .special(let n):
                    if r.parsed.episode == nil { r.parsed.season = 0; r.parsed.episode = n; r.sure = .yes; end = a.hi; r.label = String(lower(a.lo, a.hi).filter { !$0.isNumber && $0 != " " }) }
                case .episode(let s, let n, let to, let weak) where r.parsed.episode == nil && r.label == nil:
                    // 弱的（Episode 4、10x10、第 101 回）后面跟着年份：是电影名字里的
                    if weak, s == nil || a.hi - a.lo <= 5, season == nil, r.parsed.year != nil, let y = yearAt, atoms[y].lo > a.hi { continue }
                    r.parsed.season = s; r.parsed.episode = n; r.parsed.episodeEnd = to; r.sure = .yes; end = a.hi
                default: break
                }
            }
            if r.label == nil { r.parsed.season = r.parsed.season ?? season }
            if r.span { r.parsed.season = nil }
            if r.sure == .yes {
                // 综艺的「第 2 期上」「第 2 期（下）」
                var k = end
                while k < low.count, low[k] == 32 || low[k] == 0x28 || low[k] == 46 { k += 1 }
                if let i = [0x4E0A, 0x4E2D, 0x4E0B].firstIndex(of: at(k, low.count)), !isCJK(at(k + 1, low.count)) || at(k + 1, low.count) == 0x96C6 {
                    r.part = ["上", "中", "下"][i]
                    end = k + 1
                }
                r.subtitle = subtitle(after: end)
                if r.label != nil, r.parsed.episode == nil {
                    let to = [yearAt, atoms.indices.first { $0 >= markAt && atoms[$0].kind == .spec }].compactMap { $0 }.min() ?? atoms.count
                    let t = phrase(atoms.indices[..<to].filter { atoms[$0].box != 0x5B && (atoms[$0].isText || atoms[$0].isMark) })
                    r.whole = t.isEmpty ? nil : t
                }
            }
            // 弱的不作数了：片名要接着往后读
            if r.sure == .no, season == nil, !r.span, markAt < atoms.count, case .episode = atoms[markAt].kind {
                let to = [yearAt, atoms.indices.first { $0 > markAt && atoms[$0].kind == .spec }].compactMap { $0 }.min() ?? atoms.count
                body = Array(atoms.indices[..<to]).filter { $0 != yearAt }
                trim(&body)
            }
            guard r.sure == .no, r.date == nil else { return }

            // 没写集号，名字里有个单独的数字
            let texts = body.filter { atoms[$0].isText }
            let outside = texts.filter { atoms[$0].box == 0 }
            guard let f = outside.first, let l = outside.last else { return }
            func loose(_ i: Int) -> (Int, Int?, Bool)? {
                switch atoms[i].kind {
                case .number(let n, let p) where atoms[i].hi - atoms[i].lo <= 4 || p && low[atoms[i].hi - 1] > 57: return (n, nil, p)
                case .range(let a, let b) where b - a <= 3: return (a, b, true)
                default: return nil
                }
            }
            func bond(_ i: Int) -> Bool { lower(atoms[i].lo, atoms[i].hi) == "007" }
            // 年份后面那个补了零的：「漫长的季节.2023.05.mkv」
            if let y = yearAt, y + 1 < atoms.count, atoms[y + 1].box == 0, y > f, case let (n, to, true)? = loose(y + 1), !bond(y + 1) {
                r.parsed.episode = n; r.parsed.episodeEnd = to; r.sure = .guess
                r.subtitle = subtitle(after: atoms[y + 1].hi)
                return
            }
            if outside.count == 1, texts.count == 1 {
                if let (n, to, padded) = loose(f) {
                    // 「300 (2006)」：后面跟着年份的是片名
                    if let y = yearAt, y > f, !padded { return }
                    r.parsed.episode = n; r.parsed.episodeEnd = to
                    r.sure = .guess
                    r.head = Reading.Run(number: n, title: "", padded: padded)
                    body = []
                } else if let (n, cut) = glued(f) {
                    let t = text(atoms[f].lo, cut), padded = low[cut] == 48 && atoms[f].hi - cut > 1
                    r.tail = Reading.Run(number: n, title: t, padded: padded)
                    if padded, r.parsed.year == nil { r.parsed.episode = n; r.sure = .guess; r.parsed.title = t; body = [] }
                }
                return
            }
            if let (n, to, padded) = loose(l), l != f {
                var rest = body.filter { $0 != l }
                trim(&rest)
                r.tail = Reading.Run(number: n, title: phrase(rest), padded: padded)
                if padded, !bond(l), r.parsed.year == nil { r.parsed.episode = n; r.parsed.episodeEnd = to; r.sure = .guess; body = rest; return }
            } else if let (n, cut) = glued(l, latin: !isNative(l) && texts.contains(where: isNative)), !["cd", "disc", "disk", "dvd"].contains(where: { lower(atoms[l].lo, cut).hasSuffix($0) }) {
                let rest = body.filter { $0 != l }
                let t = [phrase(rest), text(atoms[l].lo, cut)].filter { !$0.isEmpty }.joined(separator: " ")
                r.tail = Reading.Run(number: n, title: t, padded: low[cut] == 48 && atoms[l].hi - cut > 1)
                if r.tail?.padded == true, r.parsed.year == nil { r.parsed.episode = n; r.sure = .guess; r.parsed.title = t; body = []; return }
            }
            if let (n, to, padded) = loose(f), l != f, !bond(f) {
                let rest = Array(body.drop { $0 <= f || atoms[$0].kind == .dash })
                r.head = Reading.Run(number: n, title: phrase(rest), padded: padded)
                let sep = at(atoms[f].hi, low.count), next = at(atoms[f].hi + 1, low.count)
                // 「1. 钢铁侠」「1、钢铁侠」「01.流浪地球」：前面的是序号，不是片名
                let listed = padded || sep == 0x3001 || sep == 46 && (next == 32 || isCJK(next) && n < 100)
                if r.parsed.year == nil, padded { r.parsed.episode = n; r.parsed.episodeEnd = to; r.sure = .guess; r.subtitle = phrase(rest); body = [] }
                else if listed { body = rest }
            }
        }

        /// 汉字后面直接跟着的数字：「庆余年12」
        private func glued(_ i: Int, latin: Bool = false) -> (Int, Int)? {
            guard atoms[i].kind == .word else { return nil }
            var cut = atoms[i].hi
            while cut > atoms[i].lo, isDigit(low[cut - 1]) { cut -= 1 }
            guard cut > atoms[i].lo, cut < atoms[i].hi, isCJK(low[cut - 1]) || latin && cut - atoms[i].lo >= 3 && isLetter(low[cut - 1]) && isLetter(low[cut - 2]) else { return nil }
            var k = cut
            guard let n = digits(&k, atoms[i].hi, 4), !(atoms[i].hi - cut == 4 && (1900...latest).contains(n)) else { return nil }
            return (n, cut)
        }

        /// 集号后面那一截，到规格为止
        /// lens：前面是几点几分，横杠后面写的是哪个镜头（front、left_repeater），不是发布组
        private func subtitle(after end: Int, lens: Bool = false) -> String? {
            var l: [Int] = []
            for i in atoms.indices where atoms[i].lo >= end {
                if atoms[i].kind == .junk || atoms[i].kind == .dash && l.isEmpty { continue }
                guard atoms[i].box == 0, atoms[i].isText || atoms[i].kind == .loose || atoms[i].kind == .dash || atoms[i].kind == .aka else { break }
                // S01E05-GRP：发布组
                if l.isEmpty, !lens, Self.isDash(low[atoms[i].lo]) { return nil }
                l.append(i)
            }
            if let e = l.last, case .year = atoms[e].kind { l.removeLast() }
            trim(&l)
            let t = ExternalNaming.trimmed(phrase(l), lens ? "-_ " : "")
            return t.isEmpty || t.allSatisfy(\.isNumber) || t.count > 80 ? nil : t
        }

        // MARK: 片名

        private func isNative(_ i: Int) -> Bool { low[atoms[i].lo..<atoms[i].hi].contains(where: isCJK) }

        private func name(_ r: inout Reading, _ body: [Int]) {
            if !r.parsed.title.isEmpty { return }
            var b = body
            // 《流浪地球2》：书名号里的就是片名
            let quoted = b.filter { atoms[$0].box == 0x300A }
            if let q = quoted.first {
                r.parsed.title = phrase(quoted.filter { atoms[$0].id == atoms[q].id })
                let rest = b.filter { atoms[$0].box == 0 && atoms[$0].kind == .word && !isNative($0) }
                if rest.count > 1 { r.original = phrase(rest) }
                return
            }
            let outside = b.filter { atoms[$0].box == 0 && atoms[$0].isText }
            let boxed = b.filter { atoms[$0].box != 0 }
            if outside.isEmpty {
                // 整个名字都是方括号：[字幕组][番名][英文名][05]
                var ids: [Int] = []
                for i in boxed where atoms[i].isText && ids.last != atoms[i].id { ids.append(atoms[i].id) }
                var groups = ids.map { id in boxed.filter { atoms[$0].id == id } }
                let fansub = atoms.contains { $0.isMark || $0.kind == .spec }
                let mixed = groups.count > 1 && groups[0].contains(where: isNative) && !groups[1].contains(where: isNative) && !atoms.contains(where: \.isMark)
                if groups.count > 1, fansub, !adFirst, !mixed { groups.removeFirst() }
                guard let g = groups.first else { return }
                assign(&r, g)
                if r.original == nil, groups.count > 1, isNative(groups[0][0]) != isNative(groups[1][0]) {
                    let other = phrase(groups[1])
                    if isNative(groups[1][0]) { r.original = r.parsed.title; r.parsed.title = other } else { r.original = other }
                }
                return
            }
            // [阿凡达].Avatar.2009：方括号里是中文名；[SubsPlease] Frieren：方括号里是字幕组
            let lead = boxed.filter { atoms[$0].box == 0x5B && atoms[$0].hi <= atoms[outside[0]].lo && atoms[$0].isText }
            var chinese: String?
            if let f = lead.last, lead.allSatisfy({ atoms[$0].id == atoms[f].id }), isNative(f), !outside.contains(where: isNative) { chinese = phrase(lead) }
            var other: String?
            b = b.filter { i in
                guard atoms[i].box != 0 else { return true }
                if atoms[i].box == 0x5B { return false }
                // (US) 留着；(Farewell My Concubine) 是另一种语言的名字
                let group = body.filter { atoms[$0].id == atoms[i].id }
                guard group.contains(where: isNative) != outside.contains(where: isNative) else { return true }
                if other == nil { other = phrase(group, bare: true) }
                return false
            }
            trim(&b)
            assign(&r, b)
            if let c = chinese { r.original = r.parsed.title; r.parsed.title = c }
            else if r.original == nil, let o = other {
                if o.unicodeScalars.contains(where: { isCJK($0.value) }) { r.original = r.parsed.title; r.parsed.title = o }
                else if o.count > 3 { r.original = o }
            }
        }

        /// 集号写在方括号里、外文名跟在后面的：「漫长的季节[第05集][国语配音].The.Long.Season.S01.2023」
        private func behind(_ r: inout Reading, _ markAt: Int) {
            guard markAt < atoms.count, atoms[markAt].box != 0, r.original == nil, r.parsed.title.unicodeScalars.contains(where: { isCJK($0.value) }) else { return }
            var l = Array(atoms.indices[(markAt + 1)...].filter { atoms[$0].box == 0 }.prefix { atoms[$0].kind == .word || atoms[$0].kind == .loose || atoms[$0].kind == .dash })
            trim(&l)
            guard !l.contains(where: isNative), l.reduce(0, { $0 + atoms[$1].hi - atoms[$1].lo }) > 3, !Self.isDash(low[atoms[l[0]].lo]) else { return }
            r.original = phrase(l)
            r.subtitle = nil
        }

        /// 规格后面才有片名的：「4K.HDR.流浪地球2」「1080p 沙丘」——前面都没认出来时拿剩下的字凑
        private func leftover(_ r: inout Reading, _ markAt: Int) {
            guard r.sure == .no, r.parsed.season == nil, !r.span else { return }
            var l = atoms.indices.filter { atoms[$0].kind == .word && atoms[$0].box == 0 && !Self.isDash(low[atoms[$0].lo]) }
            // 只认中文的：规格后面的英文多半是发布组
            l = l.filter(isNative)
            if !l.isEmpty { assign(&r, l) }
            else if atoms.count <= 2, let f = atoms.first, f.kind == .spec, lower(f.lo, f.hi) == "opus" { r.parsed.title = text(f.lo, f.hi) }
        }

        /// 中英写在一起的分开：「流浪地球2.The.Wandering.Earth.II」→ 流浪地球2 + The Wandering Earth II
        private func assign(_ r: inout Reading, _ list: [Int]) {
            var l = list
            trim(&l)
            if let i = l.firstIndex(where: { atoms[$0].kind == .slash || atoms[$0].kind == .aka }) {
                let isAka = atoms[l[i]].kind == .aka
                let a = Array(l[..<i]), b = Array(l[(i + 1)...].prefix { atoms[$0].kind != .slash })
                // 「Fate／stay night」：两边一样的文字、又没空格，是片名里的斜杠
                let slash = atoms[l[i]].lo, glued = !isAka && at(slash - 1, low.count) != 32 && at(slash + 1, low.count) != 32 && a.contains(where: isNative) == b.contains(where: isNative)
                if !glued, a.contains(where: { atoms[$0].isText }), b.contains(where: { atoms[$0].isText }) {
                    // 「原名 AKA 英文名」：后一个是通用的；「中文 / 英文」：中文的当片名
                    let swap = b.contains(where: isNative) && !a.contains(where: isNative) || isAka && !a.contains(where: isNative)
                    assign(&r, swap ? b : a)
                    if r.original == nil { let o = phrase(swap ? a : b); if !o.isEmpty { r.original = o } }
                    return
                }
                l.removeAll { atoms[$0].kind == .slash || atoms[$0].kind == .aka }
            }
            let texts = l.filter { atoms[$0].isText || atoms[$0].kind == .loose }
            let native = texts.filter(isNative)
            guard !native.isEmpty else { r.parsed.title = phrase(l); return }
            var latin = texts.filter { !isNative($0) }
            // 汉字后面隔开写的数字：「流浪地球 2 The Wandering Earth II」归中文，「三体 3 Body Problem」归英文
            var mine: [Int] = []
            if let k = latin.first, k > native[0], k > native[native.count - 1], case .number(let n, _) = atoms[k].kind {
                let rest = Array(latin.dropFirst())
                if rest.isEmpty || normal(phrase(rest)).hasSuffix(String(n)) { mine = [k]; latin = rest }
            }
            let letters = latin.reduce(0) { n, i in n + low[atoms[i].lo..<atoms[i].hi].filter(isLetter).count }
            let words = latin.filter { atoms[$0].kind == .word || atoms[$0].kind == .loose }.map { lower(atoms[$0].lo, atoms[$0].hi) }
            // 「寄生虫.기생충」「你的名字.君の名は」：别的文字写的原名
            var zh = native
            let han = native.filter { !low[atoms[$0].lo..<atoms[$0].hi].contains(where: isKanaOrHangul) }
            if !han.isEmpty, han.count < native.count, han[0] == native[0] { zh = Array(native.prefix { han.contains($0) }) }
            if latin.isEmpty, zh.count < native.count {
                r.parsed.title = phrase((zh + mine).sorted())
                r.original = phrase(native.filter { !zh.contains($0) })
                return
            }
            // 「战狼 II」「名侦探柯南 VS 怪盗基德」：零碎的外文是片名的一部分；《Up》《Us》是片名
            let tiny = latin.count == 1 && letters == 2 && (latin[0] < native[0] || latin[0] > native[native.count - 1])
                && atoms[latin[0]].hi - atoms[latin[0]].lo == 2 && (65...90).contains(raw[atoms[latin[0]].lo]) && raw[atoms[latin[0]].lo + 1] >= 97
            if latin.isEmpty || letters < 3 && !tiny || words == ["iii"] || words == ["vii"] || words == ["viii"] { r.parsed.title = phrase(l); return }
            r.parsed.title = phrase((zh + mine).sorted())
            r.original = phrase(l.filter { i in latin.contains(i) || atoms[i].kind == .dash && i > latin[0] && i < latin[latin.count - 1] })
        }

        /// 几个词连成一句。点和下划线换成空格；缩写（S.W.A.T.）和「Mr. Robot」的点留着
        private func phrase(_ list: [Int], bare: Bool = false) -> String {
            var out = ""
            var last: Atom?
            func single(_ a: Atom) -> Bool { a.hi - a.lo == 1 && raw[a.lo] >= 65 && raw[a.lo] <= 90 }
            func short(_ a: Atom) -> Bool { a.hi - a.lo <= 3 && low[a.lo..<a.hi].allSatisfy(isAlnum) }
            var acronym = 0
            for i in list {
                let a = atoms[i]
                if a.kind == .dash {
                    if last != nil { out += " -" }
                    last = a
                    continue
                }
                if let p = last {
                    var sep = " "
                    if p.box != a.box { sep = " " }
                    else if single(p), single(a), a.lo == p.hi + 1, low[p.hi] == 46 { sep = "."; acronym += 1 }
                    else if p.hi + 1 < low.count, low[p.hi] == 46, low[p.hi + 1] == 32 || acronym > 0 { sep = ". " }
                    // 「流浪地球 2」「X 战警」「007 大破天幕杀机」：TMDB 里不空格；空着的话片库的接口会把「2」「X」当成外文名去搜
                    else if isCJK(low[p.hi - 1]) && (short(a) || low[a.lo..<a.hi].allSatisfy(isDigit)) || isCJK(low[a.lo]) && short(p) { sep = "" }
                    if sep != "." { acronym = 0 }
                    out += sep
                }
                if a.box == 0x28, !bare, last?.id != a.id { out += "(" }
                out += a.isMark ? text(a.lo, a.hi).map { $0 == "." || $0 == "_" ? " " : String($0) }.joined() : text(a.lo, a.hi)
                if a.box == 0x28, !bare, !list.contains(where: { $0 > i && atoms[$0].id == a.id }) { out += ")" }
                last = a
            }
            if acronym > 0 { out += "." }
            return ExternalNaming.trimmed(out, " -–—_,，:：·;；+&=~")
        }

        // MARK: 有没有说是什么片

        private func blank(_ r: inout Reading) {
            let t = r.parsed.title
            if t.isEmpty { r.blank = true } else {
                let n = ExternalNaming.bare(t)
                let digits = !n.isEmpty && n.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
                // 00001（光盘里的编号）、title_t00（MakeMKV）、一长串十六进制
                if n.isEmpty || blankWords.contains(n) || digits && n.count >= 5 || n.hasPrefix("titlet0") || n.hasPrefix("vts0") || n == "title00" || n == "title01"
                    || n.count >= 16 && n.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 || $0 >= 97 && $0 <= 102 }) { r.blank = true }
                // 先看最后一个字：绝大多数名字用不着往下比
                let halves = t.unicodeScalars.last.map { "上下中集部)".unicodeScalars.contains($0) } ?? false ? ["上集", "下集", "中集", "上部", "下部", "上", "下", "中"] : []
                if halves.contains(n) { r.part = n; r.blank = true }
                // 「大决战（上）」「芳华 下」
                else if let h = halves.first(where: { t.hasSuffix(" " + $0) || t.hasSuffix("(" + $0 + ")") }), r.sure == .no {
                    r.part = h
                    // 括号里的多半是正式片名的一截：《哈利·波特与死亡圣器（上）》和（下）是两部
                    if !t.hasSuffix(")") { r.parsed.title = ExternalNaming.trimmed(String(t.dropLast(h.count + 1)), " ") }
                }
            }
            // CD1、Disc 2、part1：在年份、规格后面，或者整个名字就是它
            for i in atoms.indices where atoms[i].kind == .word || atoms[i].kind == .spec {
                let w = lower(atoms[i].lo, atoms[i].hi)
                var n: String?
                for h in ["cd", "disc", "disk", "dvd", "part", "pt"] where w.hasPrefix(h) {
                    let rest = w.dropFirst(h.count)
                    if rest.isEmpty, i + 1 < atoms.count, case .number(let v, _) = atoms[i + 1].kind, v < 10 { n = h + String(v) }
                    else if rest.count == 1, let c = rest.utf8.first, c >= 49, c <= 57 { n = w }
                }
                // 「The.Wire.S01.D02.1080p.BluRay」
                if n == nil, i > 0, w.utf8.count == 3, w.hasPrefix("d"), let v = Int(w.dropFirst()), v > 0, case .season = atoms[i - 1].kind { n = "disc" + String(v) }
                guard let n, n != "dvd5", n != "dvd9" else { continue }
                let alone = ExternalNaming.bare(r.parsed.title) == n || r.parsed.title.isEmpty
                if alone { r.part = n; r.blank = true; r.sure = .no; r.parsed.episode = nil }
                else if !n.hasPrefix("p"), atoms[..<i].contains(where: \.isText) || atoms[..<i].contains(where: { $0.kind == .spec }) {
                    r.part = n
                    // 「无间道 CD1」：片名里去掉
                    for s in [" " + w, " " + w + " " + n.suffix(1), w] where r.parsed.title.count > s.count && r.parsed.title.lowercased().hasSuffix(s) { r.parsed.title = String(r.parsed.title.dropLast(s.count)) }
                } else if atoms[..<i].contains(where: { $0.kind == .spec || { if case .year = $0.kind { return true }; return false }($0) }) { r.part = n }
            }
        }
    }
}

// MARK: - 一堆文件 → 电影、剧集

extension ExternalNaming {
    /// entries：只看文件（影片和字幕）；roots：选中的那几个文件夹（解码过的路径）。
    /// 知道大小、又比 minimumSize 小的影片不收（样片、广告）
    static func build(_ entries: [WebDAVClient.Entry], roots: [String], minimumSize: Int64 = 20_000_000, picked: Bool = false) -> (movies: [ExternalMovie], shows: [ExternalShow]) {
        var b = Builder(roots: roots, picked: picked)
        // 编号和片名有几处看谁在前面：自己排好，给的次序乱着也收出一样的
        b.load(entries.sorted { $0.path < $1.path }, minimumSize)
        b.place()
        for i in b.folders.indices where !b.folders[i].videos.isEmpty { b.decide(i) }
        b.nameEpisodes()
        let shows = b.shows()
        return (b.movies(), shows)
    }

    /// 比名字用的：大小写、标点、空格、变音符号、全角半角都不算，罗马数字和英文数字换成 1、2、3
    static func normal(_ s: String) -> String {
        var words: [String] = []
        if s.utf8.allSatisfy({ $0 < 128 }) {
            var b: [UInt8] = []
            func flush() { if !b.isEmpty { words.append(String(decoding: b, as: UTF8.self)); b.removeAll(keepingCapacity: true) } }
            for c in s.utf8 {
                switch c {
                case 48...57, 97...122: b.append(c)
                case 65...90: b.append(c + 32)
                case 0x26: flush(); words.append("and")
                case 0x27, 0x60: break
                default: flush()
                }
            }
            flush()
            return joined(words)
        }
        let t = s.decomposedStringWithCompatibilityMapping.lowercased()
        var word = "", ordinal = false
        func flush() { if !word.isEmpty { words.append(word); word = "" } }
        for c in t.unicodeScalars {
            switch c.value {
            case 48...57, 97...122: word.unicodeScalars.append(c)
            case 0x26: flush(); words.append("and")
            case 0x27, 0x60, 0xB4, 0x2018, 0x2019, 0x300...0x36F: break
            case 0...127: flush()
            default:
                if ordinal, let n = ["一": "1", "二": "2", "三": "3", "四": "4", "五": "5", "六": "6", "七": "7", "八": "8", "九": "9"][c] { word += n }
                else if c.properties.isAlphabetic || c.properties.numericType != nil || (0x3099...0x309A).contains(c.value) { word.unicodeScalars.append(c) } else { flush() }
            }
            ordinal = c.value == 0x7B2C
        }
        flush()
        return joined(words)
    }

    /// 「钢铁侠1」「庆余年1」：头一部在 TMDB 里不带 1，带着反而对不上
    private static func first(_ title: String) -> String {
        let u = title.unicodeScalars.suffix(2)
        guard u.count == 2, u.last == "1", let c = u.first, isCJK(c.value), c != "第" else { return title }
        return String(title.dropLast())
    }

    /// 头一个词不换：片名就叫「Seven」「One」的
    private static func joined(_ words: [String]) -> String {
        var w = words
        for i in w.indices.dropFirst() where w[i].utf8.count <= 5 { if let n = numerals[w[i]] { w[i] = n } }
        return w.joined()
    }
    private static let numerals = ["ii": "2", "iii": "3", "iv": "4", "vi": "6", "vii": "7", "viii": "8", "ix": "9", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
                                   "seven": "7", "eight": "8", "nine": "9", "ten": "10"]

    // MARK: 分类文件夹

    /// 全由这些词拼成的文件夹是分类，不是片名。值：1 电影，2 剧集，0 都有可能
    private static let shelfHan: [String: Int] = {
        var t: [String: Int] = [:]
        func add(_ v: Int, _ s: String) { for w in s.split(separator: " ") { t[String(w)] = v } }
        add(1, "电影 電影 影片 剧场版 劇場版 院线 院線 片")
        add(2, "电视剧 電視劇 连续剧 連續劇 电视 電視 剧集 劇集 剧 劇 美剧 美劇 国产剧 國產劇 国剧 韩剧 韓劇 日剧 日劇 英剧 英劇 泰剧 港剧 台剧 陆剧 短剧 网剧 番剧 番劇 新番 综艺 綜藝 综艺节目 节目 真人秀 脱口秀 季番 月番")
        add(0, "动漫 動漫 动画 動畫 动画片 動畫片 国漫 日漫 美漫 动漫片 纪录片 紀錄片 记录片 纪录 纪实 演唱会 音乐 音樂 体育 晚会 戏曲 短片 微电影 国产 國產 华语 華語 中文 汉语 国语 粤语 外语 外語 国外 海外 欧美 歐美 欧洲 日韩 日韓 日本 韩国 韓國 美国 美國 英国 法国 德国 印度 泰国 香港 台湾 臺灣 港台 内地 大陆 中国 中國 俄罗斯 西班牙 其他 其它 其他地区 "
            + "动作 動作 喜剧 喜劇 科幻 恐怖 爱情 愛情 悬疑 懸疑 战争 戰爭 犯罪 奇幻 魔幻 儿童 兒童 少儿 家庭 历史 歷史 武侠 古装 剧情 劇情 灾难 惊悚 冒险 传记 西部 伦理 文艺 动作片 喜剧片 科幻片 恐怖片 爱情片 战争片 剧情片 悬疑片 灾难片 "
            + "都市 谍战 宫廷 言情 仙侠 玄幻 推理 刑侦 校园 亲子 宝宝 孩子 卡通 国创 外剧 老片 老剧 老电影 老电视剧 "
            + "合集 系列 全集 库 庫 区 區 类 類 分类 分類 专区 目录 文件夹 媒体 媒體 媒体库 影视 影視 影音 视频 視頻 资源 資源 影院 电影院 家庭影院 片库 待看 想看 要看 未看 已看 看过 看完 在看 正在看 追剧 追更 连载 連載 连载中 完结 完結 已完结 未完结 新片 新剧 最新 更新 热门 热播 经典 經典 高分 "
            + "豆瓣 排行 榜 榜单 推荐 推薦 收藏 珍藏 精选 我的 下载 下載 已下载 整理 未整理 已整理 待整理 临时 杂项 备份 共享 分享 公开 私人 个人 网盘 網盤 云盘 阿里 阿里云盘 百度 百度网盘 夸克 夸克网盘 天翼 天翼云盘 来自 转存 保存 上传 同步 自动 自动转存 移动 迅雷 坚果云 移动硬盘 硬盘 磁盘 本地 蓝光 藍光 原盘 高清 超清 杜比 视界 杜比视界 全景声 "
            + "年 月 季度 春 夏 秋 冬 上半年 下半年 年代 部 的 和 与 及 中 新 老 旧 大 小 文件 测试 自用 备用 字幕 双语 中字")
        return t
    }()
    private static let shelfLatin: [String: Int] = {
        var t: [String: Int] = [:]
        func add(_ v: Int, _ s: String) { for w in s.split(separator: " ") { t[String(w)] = v } }
        add(1, "movie movies film films cinema peliculas filme")
        add(2, "tv tvshows tvshow shows series serie tvseries episodes dramas kdrama kdramas cdrama jdrama variety varietyshow sitcoms")
        add(0, "anime animes animation animations cartoon cartoons documentary documentaries docs docu show kids children family music concerts concert sports standup shorts action comedy horror thriller scifi sci fi science fiction fantasy "
            + "romance crime mystery western war history drama adventure foreign chinese china korean korea japanese japan english american british hollywood bollywood indian french german spanish italian thai asian european us uk hk "
            + "media medias medialibrary video videos library libraries lib collection collections all my new old latest recent recently added popular top best classic classics favorites favourites favorite watch watched unwatched to towatch watchlist watching todo pending sorted unsorted misc "
            + "other others various temp tmp test download downloads downloaded complete completed incomplete finished ongoing incoming seeding torrent torrents bt pt nzb usenet rclone alist openlist dav webdav remote files file home homes user users share shares shared public private data mnt mount volume1 volume2 volume3 volume4 volume "
            + "disk drive drives usb hdd ssd nas raid storage pool cloud onedrive gdrive google dropbox aliyun quark baidu pikpak nextcloud backup backups archive archives folder folders root www srv opt var and the of in by for a")
        return t
    }()

    /// 是不是分类；是的话说的是电影（1）还是剧集（2）
    private static func shelf(_ name: String) -> Int? {
        var hint = 0, run: [Unicode.Scalar] = []
        func han() -> Bool {
            defer { run = [] }
            if run.isEmpty { return true }
            guard run.count <= 24 else { return false }
            // 最少的词拼得起来的那种拼法：「电视剧」不拆成「电视」「剧」
            var best: [(Int, Int)?] = Array(repeating: nil, count: run.count + 1)
            best[0] = (0, 0)
            for i in run.indices {
                guard let (n, h) = best[i] else { continue }
                var w = ""
                for k in i..<min(run.count, i + 6) {
                    w.unicodeScalars.append(run[k])
                    if let v = shelfHan[w], best[k + 1].map({ $0.0 > n + 1 }) ?? true { best[k + 1] = (n + 1, h | v) }
                }
            }
            guard let r = best[run.count] else { return false }
            hint |= r.1
            return true
        }
        var word = ""
        func latin() -> Bool {
            defer { word = "" }
            if word.isEmpty { return true }
            if word.allSatisfy(\.isNumber) { return word.count <= 4 }
            if let v = shelfLatin[word] { hint |= v; return true }
            return word.count == 1 || isSpec(word) || word == "hd" || word == "top250" || word.hasPrefix("top") && word.dropFirst(3).allSatisfy(\.isNumber)
        }
        for c in name.lowercased().unicodeScalars {
            if isCJK(c.value) { if !latin() { return nil }; run.append(c) }
            else if isAlnum(c.value) || c.value > 127 && c.properties.isAlphabetic { if !han() { return nil }; word.unicodeScalars.append(c) }
            else if !han() || !latin() { return nil }
        }
        if !han() || !latin() { return nil }
        return hint == 3 ? 1 : hint
    }

    /// 「上册」「下卷」「中篇」：一部里的哪一截
    private static func third(_ name: String) -> String? {
        let t = trimmed(name, " ._-")
        guard t.count == 2, let c = t.first, "上中下".contains(c), let k = t.last, "册冊卷篇".contains(k) else { return nil }
        return String(c)
    }

    /// 整个名字只说了是第几章、第几部的文件夹：「第一章」「第二部」「第03讲」「Chapter 4」。自己不是片名
    private static func nth(_ name: String) -> Int? {
        guard name.utf8.count <= 24 else { return nil }
        var t = trimmed(name.lowercased(), " ._-")[...]
        if t.hasPrefix("第") {
            t = t.dropFirst().drop { $0 == " " }
            guard let w = ["部分", "部", "章节", "章節", "章", "节", "節", "讲", "講", "课时", "課時", "课", "課", "单元", "單元", "阶段", "階段", "模块", "模塊", "篇", "卷", "册", "冊", "周", "週"].first(where: { t.hasSuffix($0) }) else { return nil }
            t = t.dropLast(w.count)
        } else {
            guard let w = ["chapter", "unit", "module", "section", "volume", "book", "stage", "level", "week", "lesson"].first(where: { t.hasPrefix($0) }) else { return nil }
            t = t.dropFirst(w.count)
        }
        let n = t.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
        if (1...3).contains(n.utf8.count), n.utf8.allSatisfy({ (48...57).contains($0) }) { return Int(n) }
        let digits: [Character: Int] = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        guard (1...3).contains(n.count), n.allSatisfy({ digits[$0] != nil || $0 == "十" }) else { return nil }
        guard let ten = n.firstIndex(of: "十") else { return n.count == 1 ? digits[n[n.startIndex]] : nil }
        let a = n[..<ten], b = n[n.index(after: ten)...]
        return (a.isEmpty ? 1 : a.first.flatMap { digits[$0] } ?? 0) * 10 + (b.first.flatMap { digits[$0] } ?? 0)
    }

    private static let packs = ["合集", "合輯", "合辑", "系列", "部曲", "collection", "trilogy", "anthology", "duology", "quadrilogy", "tetralogy", "saga", "boxset", "box set"]

    private static func isPack(_ name: String) -> Bool {
        let b = Array(name.lowercased().utf8)
        return packs.contains { w in
            let w = Array(w.utf8)
            guard b.count >= w.count else { return false }
            return (0...(b.count - w.count)).contains { i in b[i] == w[0] && b[i..<(i + w.count)].elementsEqual(w) }
        }
    }

    /// 「哈利波特合集」「The Matrix Trilogy」→ 去掉说明是合集的那几个字
    private static func unpacked(_ title: String) -> String {
        guard isPack(title) else { return title }
        var t = title
        for w in ["系列合集", "电影合集", "三部曲", "四部曲", "五部曲", "六部曲", "七部曲", "八部曲"] + packs {
            if let r = t.range(of: w, options: [.caseInsensitive, .backwards]), r.upperBound == t.endIndex, r.lowerBound > t.startIndex { t = String(t[..<r.lowerBound]) }
        }
        t = trimmed(t, " -_.,·")
        return t.isEmpty ? title : t
    }

    // MARK: 摆好

    private struct Folder {
        enum Kind: Equatable { case season, plain, titled }
        var path: String
        var name: String
        /// 上一层；最上面的是 -1
        var up: Int
        /// 在选中的文件夹里面。选中的那个自己、再往上的，名字只当线索：多半是「影视」「dav」
        var inside: Bool
        /// 花絮、字幕、系统文件夹：里面的影片不收
        var skip = false
        /// 不收是因为叫「花絮」「Extras」「Screenshots」
        var bonus = false
        var reading: Reading
        var kind: Kind
        /// 分类说了是电影 / 剧集（近的算数）
        var hint = 0
        /// 合集：一个文件夹里好几部电影
        var pack = false
        var names: [String] = []
        /// 往上最近的、有片名的那个文件夹（可能就是自己）；没有是 -1
        var title = -1
        /// 中间隔着分类文件夹
        var apart = false
        var season: Int?
        var label: String?
        /// 直接写着季的那个文件夹的年份
        var seasonYear: Int?
        /// 季是照「第一章」「第二部」数的（nth），没有真的写着第几季
        var chapter = false
        /// 下面有「Season 1」这样的文件夹
        var hasSeasons = false
        /// 家里的（见 homely）：自己是，或者在它下面。放在影视分类里的「家庭」「日常」是题材、是片名，不算；它下面又有影视分类的，从那一层起也不算
        var home = 0
        /// 在影视分类里：「电影」「剧集」「动漫」「纪录片」「影视」……
        var media = false
        /// 分类写的是「影片」「Movies」「Films」：电影、自己拍的都有这么放的
        var vague = false
        /// 上面最近的、只写着年份月份的那一层：「相册/2022/春节」「新番/2023年4月/鬼灭之刃」
        var when = ""
        /// 下面带季号的文件夹各叫什么：「The.Last.of.Us.S01」「The.Last.of.Us.S02」
        var kids: [String: Int] = [:]
        var videos: [Int] = []
        var subs: [Entry] = []

        /// 名字里写明了是哪一部（年份、编号），或者里面按季分好了
        var firm: Bool { reading.parsed.year != nil || reading.parsed.tmdb != nil || reading.parsed.imdb != nil || hasSeasons }
        var identified: Bool { reading.parsed.tmdb != nil || reading.parsed.imdb != nil || hasSeasons }
    }

    private typealias Entry = WebDAVClient.Entry

    private struct Item {
        enum Role { case unknown, movie, episode, skip }
        var entry: Entry
        var at: Int
        var reading: Reading
        var names: [String]
        var role = Role.unknown
        var season = 1
        var number: Int?
        var last: Int?
        /// 集名
        var name: String?
        /// 定下来的片名：和 reading 里的不一样时
        var title: String?
        /// 不听文件夹的
        var fixed = false
        /// title 是拿文件名顶上的（20240101.mp4），不是片名
        var filler = false
        /// 名字不是人起的
        var auto: Auto?
        var part: String?
    }

    private struct Builder {
        private let roots: Set<String>
        /// roots 是人在「文件」里一个个挑中的，不是整个共享
        private let picked: Bool
        var folders: [Folder] = []
        var items: [Item] = []
        private var index: [String: Int] = [:]
        private var drafts: [Draft] = []
        /// 每个片名文件夹下面一共几个影片、几个的名字不是人起的
        private var crowd: [Int: (all: Int, raw: Int)] = [:]
        /// 里面有手机、相机起名的影片的片名文件夹
        private var cameras: Set<Int> = []
        /// 「婚礼花絮」「年会片花」：旁边没有片子的是自己拍的，也收
        private var keepsakes: [(entry: Entry, at: Int)] = []
        /// 8 集以上、集号连得上、大小差不多的文件夹：看得出是剧（自己拍的一段长一段短）。
        /// 上面还有别的名字的不算：「张宇/基础班」「汤家凤/基础班」是两门课
        private var serial: [Int: Bool] = [:]
        private mutating func weigh() {
            for d in folders.indices where folders[d].videos.count >= 8 && folders[d].home == 0 && !folders[d].chapter {
                guard let t = shelfTitle(d), ExternalNaming.nth(folders[t].name) == nil else { continue }
                var p = folders[t].up
                while p >= 0, folders[p].inside, folders[p].kind != .titled { p = folders[p].up }
                if p >= 0, folders[p].inside { continue }
                let l = folders[d].videos.filter { items[$0].role == .episode && items[$0].number != nil && items[$0].auto == nil }
                let ns = Set(l.compactMap { items[$0].number }), sizes = l.compactMap { items[$0].entry.size }.sorted()
                guard ns.count >= 8, let a = ns.min(), let b = ns.max(), Double(ns.count) >= 0.7 * Double(b - a + 1), sizes.count == l.count else { continue }
                let mid = sizes[sizes.count / 2]
                serial[d] = Double(sizes.filter { $0 >= mid / 2 && $0 <= mid * 2 }.count) >= 0.85 * Double(sizes.count)
            }
        }

        /// 一部剧
        private struct Draft {
            var title: String
            var original: String?
            var names: [String]
            var year: Int?
            var tmdb: Int?
            var imdb: String?
            /// 剧自己的文件夹。散放在分类里的没有
            var homes: Set<Int> = []
            /// 没有片名，拿文件夹的名字顶上的（ExternalShow.bare）
            var bare = false
            var loose = false
            var items: [Int] = []
            var seasons: Set<Int> = []
            /// 放在哪一年下面（Folder.when）
            var when: Set<String> = []
            /// 写明了第几季
            var fixed = false
            /// 按年份分了季
            var yearly = false
            /// 和同名的别的分开了，名字还分不清（tellApart）
            var split = false
            /// 文件夹叫「庆余年2」、里面的文件只写「庆余年 01」：第 2 季
            var nth: Int?
        }

        init(roots: [String], picked: Bool) {
            self.picked = picked
            self.roots = Set(roots.map { r in
                var p = r.precomposedStringWithCanonicalMapping
                while p.hasSuffix("/") { p.removeLast() }
                return p
            })
        }

        // MARK: 读名字

        mutating func load(_ entries: [Entry], _ minimumSize: Int64) {
            for e in entries where !e.isFolder {
                let cut = e.path.utf8.lastIndex(of: 0x2F) ?? e.path.startIndex
                if ExternalNaming.isSubtitle(e.name) { folders[folder(String(e.path[..<cut]))].subs.append(e); continue }
                guard ExternalNaming.isVideo(e.name), e.size.map({ $0 >= (ExternalNaming.isImage(e.name) ? max(minimumSize, ExternalNaming.imageSize) : minimumSize) }) ?? true else { continue }
                let r = ExternalNaming.read(e.name)
                let at = folder(String(e.path[..<cut]))
                if folders[at].skip {
                    guard folders[at].bonus, ExternalNaming.isCamera(e.name) else { continue }
                    folders[at].skip = false
                }
                if r.extra { if ExternalNaming.isKeepsake(e.name) { keepsakes.append((e, at)) }; continue }
                folders[at].videos.append(items.count)
                // 「Video.mov」：苹果的 App 分享出来都叫这个。片子不会存成 mov
                let shared = r.blank && r.specs.isEmpty && ["mov", "3gp", "3g2"].contains(ExternalNaming.ext(e.name))
                items.append(Item(entry: e, at: at, reading: r, names: r.names, auto: ExternalNaming.auto(e.name, r.specs) ?? (shared ? .plain : nil), part: r.part))
            }
        }

        private mutating func folder(_ path: String) -> Int {
            if let i = index[path] { return i }
            let cut = path.utf8.lastIndex(of: 0x2F) ?? path.startIndex
            let up = path.isEmpty ? -1 : folder(String(path[..<cut]))
            let name = path.isEmpty ? "" : String(path[path.index(after: cut)...])
            var r = ExternalNaming.read(name)
            let inside = up >= 0 && (folders[up].inside || roots.contains(folders[up].path))
            var f = Folder(path: path, name: name, up: up, inside: inside, reading: r, kind: .plain)
            let title = r.parsed.title
            let shelf = ExternalNaming.shelf(name)
            f.hint = shelf ?? 0
            // 摄像机的卡里也有 BDMV，不是蓝光
            let word = ExternalNaming.bare(name), card = up >= 0 && word == "bdmv" && ExternalNaming.bare(folders[up].name) == "avchd"
            f.skip = inside && (up >= 0 && folders[up].skip || ExternalNaming.isSystem(name) || !card && ExternalNaming.isExtraFolder(name, besideVideos: false) || ExternalNaming.isSubtitleFolder(name))
            f.bonus = f.skip && !card && !(up >= 0 && folders[up].skip) && !ExternalNaming.isSystem(name) && !ExternalNaming.isSubtitleFolder(name)
            if ["avchd", "bdmv", "stream", "private", "m4root"].contains(word) { f.kind = .plain }
            else if title.isEmpty {
                f.kind = r.parsed.season != nil || r.span ? .season : .plain
                // 「老友记/1/01.mkv」：只写了个数字的，上面是片名就当第几季
                if f.kind == .plain, let n = r.parsed.episode, r.parsed.episodeEnd == nil, n > 0, n <= 40, up >= 0, folders[up].kind == .titled, !folders[up].pack {
                    f.kind = .season
                    r.parsed.season = n
                    f.reading = r
                }
            }
            else if r.blank, r.parsed.year == nil, r.parsed.season == nil, !r.span { f.kind = .plain }
            // 「2023年电影」也是分类；「Kids (1995)」不是
            else if shelf != nil, shelf != 0 || r.parsed.year == nil, r.parsed.tmdb == nil, r.parsed.imdb == nil, r.parsed.season == nil || shelf == 2 { f.kind = .plain }
            else if title.allSatisfy({ $0.isNumber || $0 == "-" || $0 == " " }), r.parsed.year == nil, !r.yearOnly { f.kind = .plain }
            else { f.kind = .titled }
            if f.kind == .titled {
                f.pack = r.parsed.season == nil && ExternalNaming.isPack(name)
                if let p = r.pack, p.lowerBound == 1, p.upperBound <= 12 { f.pack = true }
                f.names = r.names
            }
            folders.append(f)
            index[path] = folders.count - 1
            return folders.count - 1
        }

        /// 每个文件夹归哪个片名、第几季。上面的先排好（folder() 先建上一层）
        mutating func place() {
            // 旁边就是影片的「Shorts」「Other」也是花絮
            for i in folders.indices where folders[i].inside && folders[i].up >= 0 {
                let u = folders[folders[i].up]
                if u.skip || ExternalNaming.isExtraFolder(folders[i].name, besideVideos: true) && u.videos.contains(where: { !ExternalNaming.isImage(items[$0].entry.name) }) && !(!folders[i].videos.isEmpty && folders[i].videos.allSatisfy { items[$0].auto != nil }) { folders[i].skip = true; folders[i].videos = [] }
            }
            let kept = Set(folders.flatMap(\.videos))
            if kept.count < items.count { for i in items.indices where !kept.contains(i) { items[i].role = .skip } }
            chapters()
            for i in folders.indices {
                var p = folders[i].up
                while p >= 0, folders[p].kind == .plain { p = folders[p].up }
                guard p >= 0 else { continue }
                if folders[i].kind == .season, !folders[p].pack { folders[p].hasSeasons = true }
                if folders[i].kind == .titled, let n = folders[i].names.first { folders[p].kids[n, default: 0] += folders[i].reading.parsed.season == nil ? 1000 : 1 }
            }
            for i in folders.indices {
                let u = folders[i].up
                let above = u >= 0 ? folders[u] : nil
                let word = ExternalNaming.bare(folders[i].name), own = ExternalNaming.homely[word] ?? 0
                if folders[i].hint == 0 { folders[i].hint = above?.hint ?? 0; folders[i].vague = above?.vague ?? false }
                else { folders[i].vague = own > 0 || ExternalNaming.vague.contains(word) }
                let shelf = own == 0 && (ExternalNaming.media.contains(word) || folders[i].hint != 0 && !folders[i].vague && ExternalNaming.shelf(folders[i].name) ?? 0 != 0)
                folders[i].media = shelf || above?.media ?? false
                folders[i].home = shelf ? 0 : above?.media ?? false ? above?.home ?? 0 : max(above?.home ?? 0, own)
                let when = Self.when(folders[i].name)
                folders[i].when = when.isEmpty ? above?.when ?? "" : when
                let r = folders[i].reading
                switch folders[i].kind {
                case .plain:
                    folders[i].title = above?.title ?? -1
                    folders[i].season = above?.season
                    folders[i].chapter = above?.chapter ?? false
                    folders[i].label = above?.label
                    folders[i].seasonYear = above?.seasonYear
                    folders[i].apart = above?.apart ?? false || ExternalNaming.shelf(folders[i].name).map { $0 != 0 } ?? false
                case .season:
                    folders[i].title = above?.title ?? -1
                    folders[i].season = r.parsed.season
                    folders[i].label = r.label
                    folders[i].seasonYear = r.parsed.year
                    folders[i].apart = above?.apart ?? false
                case .titled:
                    folders[i].title = i
                    folders[i].season = r.parsed.season
                    folders[i].label = r.label
                    if r.parsed.season != nil { folders[i].seasonYear = r.parsed.year }
                    guard let above, above.title >= 0, !folders[above.title].pack, folders[above.title].inside else { continue }
                    let t = above.title
                    let same = Self.alike(folders[t].names, folders[i].names)
                    let kids = folders[t].kids
                    // 「最后生还者 (2023)/The.Last.of.Us.S01.2160p…」：上面那层是剧，下面这层是季。
                    // 「朋友发的/长相思 第一季」：下面已经是中文名了，上面那层是分类
                    let han = r.parsed.title.unicodeScalars.contains { isCJK($0.value) }
                    guard same || r.parsed.season != nil && !above.apart && kids.count == 1 && (folders[t].firm || !han && (kids.values.first ?? 0) < 1000 && (kids.values.first ?? 0) > 1) else { continue }
                    if same, let a = folders[t].reading.parsed.year, let b = r.parsed.year, a != b, r.parsed.season == nil { continue }
                    folders[i].title = t
                    folders[i].apart = above.apart
                    if folders[t].reading.original == nil, let o = r.original ?? (same ? nil : r.parsed.title) { folders[t].reading.original = o; folders[t].names.append(ExternalNaming.normal(o)) }
                    if same {
                        folders[t].reading.parsed.tmdb = folders[t].reading.parsed.tmdb ?? r.parsed.tmdb
                        folders[t].reading.parsed.imdb = folders[t].reading.parsed.imdb ?? r.parsed.imdb
                        if r.parsed.season == nil { folders[t].reading.parsed.year = folders[t].reading.parsed.year ?? r.parsed.year }
                    }
                }
            }
            for i in items.indices where items[i].auto == .camera { if let t = shelfTitle(items[i].at) { cameras.insert(t) } }
            for (e, at) in keepsakes {
                let f = folders[at]
                // 旁边有写着第几集、写着规格的：是片子的花絮
                guard !f.skip, !f.media, f.hint == 0 || f.vague, f.title < 0 || !styled(f.title), !folders[at].videos.contains(where: { let r = items[$0].reading; return r.sure != .no || !r.specs.isEmpty || r.parsed.year != nil || released($0) }) else { continue }
                var r = Reading()
                r.parsed.title = ExternalNaming.stem(e.name)
                folders[at].videos.append(items.count)
                items.append(Item(entry: e, at: at, reading: r, names: r.names, title: r.parsed.title, filler: true, auto: .plain))
            }
        }

        /// 「三国演义/第一部」「数学/第一章」：各从头数起的，是上面那一部的第几季；里面再分的节、集号接着往后数的，是一季里的一截。
        /// 「指环王/第一部/指环王1.mkv」不是：一层里没有几集
        private mutating func chapters() {
            for i in folders.indices where folders[i].inside && folders[i].kind == .titled && folders[i].videos.count > 1 && folders[i].up >= 0 && folders[folders[i].up].kind == .titled && !folders[folders[i].up].pack {
                guard let part = ExternalNaming.third(folders[i].name) else { continue }
                folders[i].kind = .plain
                folders[i].names = []
                folders[i].reading.parsed.title = ""
                folders[i].reading.part = part
            }
            var nth: [(i: Int, n: Int)] = []
            for i in folders.indices where folders[i].inside && folders[i].kind == .titled { if let n = ExternalNaming.nth(folders[i].name), n > 0 { nth.append((i, n)) } }
            guard !nth.isEmpty else { return }
            func number(_ i: Int) -> Int? { let r = items[i].reading; return r.parsed.episode ?? r.tail?.number ?? r.head?.number ?? r.date }
            var under = folders.map { f in f.videos.compactMap(number) }
            for i in folders.indices.reversed() where folders[i].up >= 0 && !under[i].isEmpty { under[folders[i].up] += under[i] }
            // 「第一部」1 到 8 集、「第二部」接着 9 到 16 集：还是一季
            var whole: [Int: Bool] = [:]
            for (u, l) in Dictionary(grouping: nth, by: { folders[$0.i].up }) where l.count > 1 { let all = l.flatMap { under[$0.i] }; whole[u] = Set(all).count == all.count }
            for (i, n) in nth where under[i].count > 1 {
                let u = folders[i].up
                guard u >= 0, !folders[u].pack, folders[u].inside || roots.contains(folders[u].path) else { continue }
                var shelf = u
                while shelf >= 0, folders[shelf].hint == 0 { shelf = folders[shelf].up }
                guard folders[u].chapter || folders[u].kind == .titled && (shelf < 0 || folders[shelf].hint != 1) else { continue }
                folders[i].reading.parsed.title = ""
                folders[i].reading.original = nil
                folders[i].names = []
                if folders[u].chapter || whole[u] == true { folders[i].kind = .plain; folders[i].reading.part = "nth" + String(n) }
                else { folders[i].kind = .season; folders[i].reading.parsed.season = n }
                folders[i].chapter = true
            }
        }

        /// 只写了一个年份的
        private static func isYear(_ w: String) -> Bool { w.utf8.count == 4 }
        /// 名字只说了是哪一年、哪几个月的文件夹：「2022」「2023年4月」「2023.04新番」「[2023 Spring]」→「2022」「2023-04」。不是的回空
        private static func when(_ name: String) -> String {
            let s = ExternalNaming.trimmed(name.lowercased(), " ()[]（）【】「」")
            guard let c = s.utf8.first, (48...57).contains(c) || c == 0x77 || c == 0x73 || c == 0x61 || c == 0x66 else { return "" }
            // 排好先后的：写着「春夏」的每次都当成春天
            let seasons = [("winter", 1), ("spring", 4), ("summer", 7), ("autumn", 10), ("fall", 10)]
            // 「Winter 2023」
            if !(48...57).contains(c) {
                guard let (w, m) = seasons.first(where: { s.hasPrefix($0.0) }) else { return "" }
                let y = ExternalNaming.trimmed(String(s.dropFirst(w.count)), " ._-")
                return y.utf8.count == 4 && Int(y).map { (1900...2100).contains($0) } == true ? y + (m < 10 ? "-0" : "-") + String(m) : ""
            }
            guard s.range(of: #"^(?:19|20)\d{2}(?!\d)[\d年月日第一二三四季度春夏秋冬上下半q._ -]*(?:winter|spring|summer|autumn|fall)?[ ._-]*(?:新番|番剧|番劇|番|动漫|動漫|动画|動畫|综艺|綜藝|节目|節目|剧集|劇集|电视剧|電視劇|赛季|賽季|年度|全年|播出)?$"#, options: .regularExpression) != nil else { return "" }
            let y = String(s.prefix(4)), rest = String(s.dropFirst(4)), numbers = rest.split { !$0.isASCII || !$0.isNumber }.map(String.init)
            var m = numbers.first.flatMap { $0.utf8.count <= 2 ? Int($0) : nil } ?? 0
            if rest.contains("q") || rest.contains("季度") { m = (1...4).contains(m) ? m * 3 - 2 : [("一", 1), ("二", 4), ("三", 7), ("四", 10)].first { rest.contains($0.0) }?.1 ?? 0 }
            // 「冬季番」是一月的
            else if m == 0 { m = ([("冬", 1), ("春", 4), ("夏", 7), ("秋", 10), ("上半", 1), ("下半", 7)] + seasons).first { rest.contains($0.0) }?.1 ?? 0 }
            guard (1...12).contains(m) else { return numbers.isEmpty ? y : y + "~" + numbers.joined(separator: "-") }
            let d = numbers.count > 1 ? Int(numbers[1]) ?? 0 : 0
            return y + (m < 10 ? "-0" : "-") + String(m) + ((1...31).contains(d) ? (d < 10 ? "-0" : "-") + String(d) : "")
        }

        /// 有一个名字一样
        private static func alike(_ a: [String], _ b: [String]) -> Bool { a.contains { !$0.isEmpty && b.contains($0) } }

        /// 有一个名字一样的两份，是不是一部。同一种文字的名字要对得上（有一个一样，或者一个里头有另一个）
        private enum Kin {
            case same
            /// 中文名（日文、韩文）对不上：「成都旅行 Vlog」和「北京旅行 Vlog」、「周杰伦 Live」和「五月天 Live」、「指环王1 / 指环王2 The Lord of the Rings」
            case other
            /// 中文名一样，英文名是一个系列里的两部：「玩具总动员 Toy Story」和「玩具总动员 Toy Story 2」
            case sequel
            /// 中文名一样，英文名各说各的：「流浪地球 The Wandering Earth」和「流浪地球 TWE」是一部，「宝宝 birthday」和「宝宝 swimming」是两段
            case latin
        }
        /// dated：年份知道、又一样的，中文名对得上就行
        private static func kin(_ a: [String], _ b: [String], dated: Bool, films: Bool = false) -> Kin {
            let a = a.prefix(8).map(plain).filter { !$0.isEmpty }, b = b.prefix(8).map(plain).filter { !$0.isEmpty }
            // 有一个带编号的名字一样，就是一部：「教父2 The Godfather 2」和「教父2 The Godfather Part II」
            if a.contains(where: { b.contains($0) && $0.unicodeScalars.dropFirst().contains { (48...57).contains($0.value) } }) { return .same }
            func native(_ s: String) -> Bool { s.unicodeScalars.contains { isCJK($0.value) } }
            func meet(_ x: [String], _ y: [String]) -> Bool { x.isEmpty || y.isEmpty || x.contains { p in y.contains { p == $0 || p.contains($0) || $0.contains(p) } } }
            func follow(_ x: [String], _ y: [String]) -> Bool { !dated && x.contains { p in y.contains { p != $0 && sequel(p, $0) } } }
            let x = a.filter(native).map(TitleText.bare), y = b.filter(native).map(TitleText.bare), u = a.filter { !native($0) }, v = b.filter { !native($0) }
            if follow(x, y) { return .other }
            // 译名不同（最后生还者 / 最后的我们）、英文名一样的，看得出是片子就是一部。「成都 Documentary」「北京 Documentary」不是
            if !meet(x, y), !(films && u.contains { (dated || $0.count >= 8) && v.contains($0) && ExternalNaming.shelf($0) == nil }) { return .other }
            // 中文名很长、一字不差的，英文名写得不一样也是一部：「哈利波特与魔法石 …Sorcerer's Stone / …Philosopher's Stone」
            let whole = x.contains { $0.unicodeScalars.count >= 6 && y.contains($0) } && !(u + v).contains { $0.last?.isNumber ?? false }
            if !whole, follow(u, v) { return .sequel }
            if whole { return .same }
            return dated || meet(u, v) ? .same : .latin
        }

        /// 录电视时带上的台名、哪天几点不是片名：「霸王别姬_CCTV6_20230506213500」里的「cctv620230506213500」
        private static func plain(_ name: String) -> String {
            guard let c = name.utf8.first, c < 128, name.utf8.contains(where: { (48...57).contains($0) }) else { return name }
            var t = name[...]
            let digits = t.reversed().prefix { $0.isNumber }.count
            // 台名后面的一位、两位是第几套
            if digits >= 8 { t = t.dropLast(digits) }
            let word = t.prefix { !$0.isNumber }, rest = t.dropFirst(word.count)
            return ["cctv", "cgtn", "hbo", "bbc", "itv", "nhk", "tvb", "btv", "cnn", "espn", "axn", "tvn", "sbs", "kbs", "mbc", "ch", "channel"].contains(String(word)) && rest.count <= 2 && rest.allSatisfy(\.isNumber) ? "" : String(t)
        }

        /// 一个系列里的两部：名字只差编号，没写编号的当第 1 部（「碟中谍 / 碟中谍2」「Toy Story / Toy Story 2」）；
        /// 或者都没有编号，开头一样、后面各说各的（「哈利波特与魔法石 / 哈利波特与密室」）
        private static func sequel(_ a: String, _ b: String) -> Bool {
            let x = a.unicodeScalars.map(\.value), y = b.unicodeScalars.map(\.value)
            func digit(_ c: UInt32) -> Bool { (48...57).contains(c) }
            var n = 0
            while n < x.count, n < y.count, x[n] == y[n] { n += 1 }
            let same = n
            while n > 0, digit(x[n - 1]) { n -= 1 }
            guard let c = x.first, n > 0 else { return false }
            func number(_ s: [UInt32]) -> Int? {
                let d = s[n...].prefix(while: digit)
                guard (1...4).contains(d.count) else { return nil }
                let v = d.reduce(0) { $0 * 10 + Int($1) - 48 }
                return [360, 480, 540, 576, 720, 1080, 1440, 2160, 4320].contains(v) ? nil : v
            }
            if ["cd", "disc", "disk", "dvd"].contains(where: { w in n >= w.utf8.count && zip(x[(n - w.utf8.count)..<n], w.unicodeScalars).allSatisfy { $0 == $1.value } }) { return false }
            let i = number(x), j = number(y), han = isCJK(c)
            // 「X战警：背水一战」「X战警3：背水一战」：只有一边写了编号，后面的副题一字不差
            if (i == nil) != (j == nil) {
                let t = x[n...].drop(while: digit), u = y[n...].drop(while: digit)
                if t.count >= 4, t.elementsEqual(u) { return false }
            }
            if i != nil || j != nil { return (i ?? 1) != (j ?? 1) && n >= (han ? 2 : 3) }
            return same < x.count && same < y.count && same >= (han ? 3 : 6)
        }

        /// 一个是另一个的开头：「凡人修仙传」和「凡人修仙传 年番」
        private static func starts(_ a: [String], _ b: [String]) -> Bool {
            a.contains { x in
                b.contains { y in
                    let (s, l) = x.utf8.count < y.utf8.count ? (x, y) : (y, x)
                    return s.utf8.count >= 6 && l.hasPrefix(s)
                }
            }
        }

        /// 能当片名用的那个文件夹：选中的文件夹自己和再往上的，要像个片名才算
        private func shelfTitle(_ at: Int) -> Int? {
            let t = folders[at].title
            guard t >= 0 else { return nil }
            let f = folders[t]
            if f.inside || f.firm { return t }
            // /home/alice、/files/alice、/alice：人名、共享名
            guard let p = f.up >= 0 ? folders[f.up] : nil, !["home", "homes", "files", "users", "user"].contains(p.name.lowercased()) else { return nil }
            return f.name.unicodeScalars.contains { isCJK($0.value) } || !p.path.isEmpty ? t : nil
        }

        // MARK: 是电影还是第几集

        mutating func decide(_ d: Int) {
            let f = folders[d]
            let t = shelfTitle(d)
            // 「The.Bear.S02E03.2160p…/3f2a9c.mkv」：集号只写在文件夹上（「甄嬛传 76集」是一共几集）
            if f.videos.count == 1, !f.name.contains("集") || f.name.contains("第"), let i = f.videos.first, items[i].reading.sure == .no, items[i].reading.date == nil, f.reading.sure == .yes, let n = f.reading.parsed.episode {
                episode(i, n, f.reading.parsed.episodeEnd, f.reading.subtitle)
                items[i].title = ""
                return
            }
            var groups: [String: [Int]] = [:], order: [String] = []
            var sure = 0, dated: [Int] = []
            for i in f.videos {
                let r = items[i].reading
                if r.sure == .yes { sure += 1; episode(i, r.parsed.episode, r.parsed.episodeEnd, r.subtitle); continue }
                if r.date != nil, r.sure == .no { dated.append(i); continue }
                if r.parsed.year != nil && r.sure == .no || r.part != nil && r.blank { continue }
                let key: String
                if r.sure == .guess, r.parsed.title.isEmpty, (r.head?.title ?? "").isEmpty { key = "=" }
                else if let x = r.tail { key = "t" + ExternalNaming.normal(x.title) }
                else if r.sure == .guess, !r.parsed.title.isEmpty { key = "t" + ExternalNaming.normal(r.parsed.title) }
                else if r.head != nil { key = "h" }
                else { continue }
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(i)
            }
            if !dated.isEmpty { sure += byDay(dated, d, t, sure) }
            // 按出现的先后来：字典的次序每次开都不一样
            for key in order { if let g = groups[key] { settle(g, key, d, t, sure) } }
            leftovers(d, t)
        }

        /// 按日期播的（综艺、晚间节目、自己拍的）：有好几个、或者就放在剧集里的才当剧集，哪一年的归哪一季。回有几个当了剧集
        private mutating func byDay(_ l: [Int], _ d: Int, _ t: Int?, _ sure: Int) -> Int {
            let f = folders[d], home = t.map { !folders[$0].pack } ?? false
            var count: [String: Int] = [:], out = 0
            for i in l { count[items[i].names.first ?? "", default: 0] += 1 }
            // 文件夹写明了是哪一部：「霸王别姬 (1993)」
            let named = home && t.map { let p = folders[$0].reading.parsed; return p.year != nil || p.tmdb != nil || p.imdb != nil } ?? false
            for i in l {
                let r = items[i].reading, day = r.date ?? 0, own = items[i].names.first ?? ""
                func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
                let when = "\(day / 10000)-\(two(day / 100 % 100))-\(two(day % 100))"
                // 时间连着写的，手机、会议软件也这么起名：录电视的那几种格式才算
                let e = ExternalNaming.ext(items[i].entry.name), ts = ExternalNaming.broadcast.contains(e), recorded = r.timed || r.clock != nil && ts && !own.isEmpty
                // 录下来的电影：「录像/霸王别姬 (1993)/霸王别姬 2023-05-06 21-35.ts」。「张三婚礼 2023/屏幕录制 2023-06-05 20.05.mp4」不是：名字对不上，也不是录电视的格式
                let shot = f.hint == 1 || t.map { old(i, $0) } ?? false, same = t.map { tells(i, $0) } ?? false || own.isEmpty && shot
                let film = (f.hint == 1 || named || r.parsed.year != nil) && (same || shot && (Self.taped.contains(e) || e == "mkv") || r.parsed.year != nil)
                // 在电影分类里、文件夹又写明了是哪一部的，录了几回都是它。「影片/三亚旅行 2022/20220506_191015.mp4」是手机拍的，不是录下来的
                let sole = film && same && f.hint == 1 && named && f.season == nil && sure == 0 && (t.map { old(i, $0) } ?? false || Self.taped.contains(e) && r.clock != nil)
                // 「电影/霸王别姬_CCTV6_20230506213500.ts」录了两回：还是那部电影的两份
                let twice = film && recorded && ts && f.hint == 1 && !own.isEmpty && f.season == nil && sure == 0
                if !sole, !twice, !own.isEmpty || home, (count[own] ?? 0) > 1 || f.season != nil || f.hint == 2 || sure > 0 || recorded && !film {
                    episode(i, nil, nil, when + (r.clock.map { " " + $0 } ?? "") + (r.subtitle.map { " " + $0 } ?? ""))
                    if r.parsed.season == nil, f.season == nil { items[i].season = day / 10000 }
                    out += 1
                } else {
                    items[i].role = .movie
                    // 录下来的电影，片名里不带哪天录的，才认得出。「流浪地球.2019_HBO_20230121010045.mkv」写着上映的年份
                    if sole || film && !own.isEmpty && (recorded && ts || r.clock != nil && r.parsed.year.map { $0 != day / 10_000 } ?? false) { continue }
                    if !own.isEmpty { items[i].title = r.parsed.title + " " + when } else if !home { items[i].title = ExternalNaming.stem(items[i].entry.name); items[i].filler = true }
                }
            }
            return out
        }

        private mutating func episode(_ i: Int, _ number: Int?, _ last: Int?, _ name: String?) {
            let f = folders[items[i].at], r = items[i].reading
            items[i].role = .episode
            items[i].season = r.parsed.season ?? f.season ?? 1
            items[i].number = number
            items[i].last = last
            items[i].name = name
        }

        /// 只写了数字的一组：要看数字连不连得上、有几个、多大、放在哪儿
        private mutating func settle(_ g: [Int], _ key: String, _ d: Int, _ t: Int?, _ sure: Int) {
            func run(_ i: Int) -> (n: Int, to: Int?, padded: Bool, title: String) {
                let r = items[i].reading
                if r.sure == .guess { return (r.parsed.episode ?? 0, r.parsed.episodeEnd, true, r.tail?.title ?? r.head?.title ?? r.parsed.title) }
                let x = key == "h" ? r.head : r.tail
                return (x?.number ?? 0, nil, x?.padded ?? false, x?.title ?? "")
            }
            let f = folders[d], runs = g.map(run)
            let ns = Set(runs.map(\.n)), low = ns.min() ?? 0, high = ns.max() ?? 0
            let dense = Double(ns.count) >= 0.7 * Double(high - low + 1)
            let sizes = g.compactMap { items[$0].entry.size }.sorted()
            // 一般一集不到 1.2 GB；一部电影很少有这么小的
            let small = sizes.isEmpty ? nil : sizes[sizes.count / 2] < 1_200_000_000
            let pack = t.map { folders[$0].pack } ?? false
            let padded = g.contains { items[$0].reading.sure == .guess && (items[$0].reading.head ?? items[$0].reading.tail)?.padded ?? true }
            let inSeason = f.season != nil || sure > 0 || f.hint == 2
            var yes: Bool
            switch key.first {
            case "=":
                // 只有数字：没有片名可用的、合集里的、和文件夹同名的（300 (2006)/300.mkv）是电影
                if let t, !pack {
                    let own = folders[t].names.first ?? ""
                    if g.count == 1, own == String(runs[0].n) || own == ExternalNaming.normal(items[g[0]].entry.name.split(separator: ".").first.map(String.init) ?? "") { yes = false }
                    else if inSeason { yes = true }
                    else if f.hint == 1, folders[t].reading.parsed.year != nil, g.count <= 2 { yes = false }
                    else if padded || g.count > 1 { yes = true }
                    else { yes = runs[0].n >= 2 && runs[0].n <= 60 }
                } else { yes = false }
            case "h":
                if pack { yes = false } else if inSeason { yes = t != nil } else if f.hint == 1 || t == nil { yes = false }
                else if padded { yes = small ?? (g.count > 1) || t.map { folders[$0].firm } ?? false }
                else { yes = g.count >= 3 && dense && small == true }
            default:
                if pack { yes = false } else if inSeason { yes = true }
                else if f.hint == 1 { yes = g.count >= 13 && dense || padded && g.count >= 3 && small == true }
                else if padded { yes = true }
                else { yes = dense && low <= 3 && (g.count >= 13 || g.count >= 3 && small == true || g.count >= 6 && small == nil) }
            }
            for (i, r) in zip(g, runs) {
                if yes {
                    episode(i, r.n, r.to, key == "h" ? r.title : items[i].reading.subtitle)
                    if key != "h", key != "=" { items[i].title = r.title }
                    continue
                }
                // 当电影：把拆下来的数字接回去
                items[i].role = .movie
                if key == "=" {
                    if pack, let t { items[i].title = ExternalNaming.unpacked(folders[t].reading.parsed.title) + " \(r.n)" }
                    else if t != nil, g.count > 1 { items[i].part = String(r.n) }
                    else if t == nil || folders[t ?? 0].reading.parsed.year == nil { items[i].title = String(r.n) }
                } else if key == "h" { items[i].title = r.title }
                else if items[i].reading.sure == .guess {
                    let han = r.title.unicodeScalars.last.map { isCJK($0.value) } ?? false
                    items[i].title = r.title + (han ? "" : " ") + String(r.n)
                }
            }
        }

        private static let finales = ["大结局", "大結局", "结局", "結局", "完结", "完結", "终章", "終章", "最终回", "最終回", "最终话", "finale", "seriesfinale", "seasonfinale", "thefinale"]

        /// 「2012 三亚/00001.MTS … 00040.MTS」「客厅/10-30-15.mp4 …」：名字只有机器编的号、几点几分，文件夹又不像一部片。
        /// 一段一段排好。当成一部电影的几份，就只剩一张卡，哪一份是哪一段看不出来
        private mutating func reels(_ d: Int, _ t: Int) {
            let l = folders[d].videos.filter { items[$0].role == .unknown && items[$0].part == nil && (items[$0].reading.blank || items[$0].auto == .time || items[$0].auto == .code) }
            guard l.count > 1, l.allSatisfy({ Self.camcorder.contains(ExternalNaming.ext(items[$0].entry.name)) }) || !styled(t) && folders[d].hint == 0 && !folders[d].media && !l.contains(where: released) else { return }
            for (n, i) in l.sorted(by: { items[$0].entry.name.localizedStandardCompare(items[$1].entry.name) == .orderedAscending }).enumerated() {
                episode(i, n + 1, nil, ExternalNaming.stem(items[i].entry.name))
                items[i].title = ""
            }
        }
        /// 摄像机存成这几种
        private static let camcorder: Set<String> = ["mts", "m2t", "tod", "mod", "mxf"]

        /// 剧集文件夹里没写第几集的
        private mutating func leftovers(_ d: Int, _ t: Int?) {
            if let t { reels(d, t) }
            let f = folders[d]
            let rest = f.videos.filter { items[$0].role == .unknown }
            guard !rest.isEmpty else { return }
            let numbered = f.videos.filter { items[$0].role == .episode && items[$0].season != 0 && items[$0].number != nil }
            let top = numbered.map { max(items[$0].number ?? 0, items[$0].last ?? 0) }.max() ?? 0
            let own = t.map { folders[$0].names } ?? []
            /// 写着自己的年份、又不是这部剧的：电影
            func alone(_ i: Int) -> Bool { items[i].reading.parsed.year != nil && !Self.alike(items[i].names, own) }
            let titled = t != nil || !numbered.isEmpty
            if numbered.isEmpty, titled, f.season != nil || f.hint == 2 && rest.count > 1 && t.map({ folders[$0].inside }) ?? false {
                // 只有集名的一季：按名字的次序排
                let l = rest.filter { !alone($0) && items[$0].part == nil }.sorted { items[$0].entry.name.localizedStandardCompare(items[$1].entry.name) == .orderedAscending }
                if f.season != nil || l.count == rest.count, l.allSatisfy({ items[$0].reading.parsed.year == nil || f.season != nil }) {
                    for (n, i) in l.enumerated() {
                        let r = items[i].reading
                        episode(i, n + 1, nil, r.blank || Self.alike(items[i].names, own) ? nil : r.parsed.title)
                        items[i].title = ""
                    }
                }
            } else if f.season != nil && !numbered.isEmpty || numbered.count >= 3 {
                var next = top
                for i in rest where !alone(i) {
                    let r = items[i].reading, n = ExternalNaming.normal(r.parsed.title)
                    if Self.finales.contains(where: { n.hasSuffix($0) }) { next += 1; episode(i, next, nil, r.parsed.title); items[i].title = "" }
                    else if f.season != nil || r.parsed.year == nil && (Self.starts(items[i].names, own) || Self.alike(items[i].names, own)) {
                        episode(i, nil, nil, r.parsed.title)
                        items[i].season = 0
                        items[i].title = ""
                    }
                }
            }
        }

        // MARK: 哪一部剧

        /// 每一集归哪部剧：文件夹有片名的看文件夹，文件夹只是个分类的看文件名
        mutating func nameEpisodes() {
            weigh()
            var groups: [Int: [Int]] = [:], order: [Int] = []
            for i in items.indices where items[i].role == .episode {
                if let t = items[i].title { items[i].names = t.isEmpty ? [] : [ExternalNaming.normal(t)] }
                let t = shelfTitle(items[i].at) ?? -1
                if groups[t] == nil { order.append(t) }
                groups[t, default: []].append(i)
            }
            var own: [String: Int] = [:]
            for t in order {
                var home = groups[t] ?? []
                if t >= 0 { home = belonging(home, t) } else { home = home.filter { items[$0].names.isEmpty } }
                let mine = Set(home)
                for i in groups[t] ?? [] where !mine.contains(i) {
                    // 写在文件名里的
                    let r = items[i].reading, year = r.parsed.year ?? folders[items[i].at].seasonYear
                    // 分开放的先各算各的，能不能合起来 merge() 再看：「相册/2022/春节 01.mp4」和「相册/2023/春节 01.mp4」是两回事
                    let at = folders[items[i].at]
                    let key = "\(items[i].names.first ?? "")|\(year ?? 0)|\(at.when)|\(at.media || at.hint != 0 ? -1 : t)"
                    if let k = own[key] { add(i, k); continue }
                    var x = Draft(title: items[i].title ?? r.parsed.title, original: items[i].title == nil ? r.original : nil, names: items[i].names, year: year)
                    x.loose = true
                    if !at.when.isEmpty { x.when = [at.when] }
                    x.fixed = at.season != nil || r.parsed.season != nil
                    own[key] = drafts.count
                    drafts.append(x)
                    add(i, drafts.count - 1)
                }
                if t >= 0 {
                    if !home.isEmpty {
                        var x = draft(home, t)
                        if let n = x.nth { for i in x.items { items[i].season = n }; x.seasons = [n]; x.fixed = true }
                        let whens = Set(home.map { folders[items[$0].at].when })
                        func marks(_ f: (Int) -> Int) -> Int { Set(home.compactMap { i in items[i].number.map { f(i) * 100_000 + $0 } }).count }
                        if !x.fixed, whens.count > 1, !whens.contains(""), marks({ items[$0].season }) < marks({ yearly($0) }) { turn(&x) }
                        drafts.append(x)
                    }
                } else {
                    // 连片名都没有的：各在哪个文件夹里就算哪一部，「24/S01E01」「1883/S01E01」不混在一起
                    var by: [Int: [Int]] = [:], tops: [Int] = []
                    for i in home { let k = top(items[i].at).at; if by[k] == nil { tops.append(k) }; by[k, default: []].append(i) }
                    for k in tops { drafts.append(nameless(by[k] ?? [])) }
                }
            }
        }

        private mutating func add(_ i: Int, _ k: Int) {
            let r = items[i].reading
            drafts[k].items.append(i)
            drafts[k].seasons.insert(items[i].season)
            drafts[k].tmdb = drafts[k].tmdb ?? r.parsed.tmdb
            drafts[k].imdb = drafts[k].imdb ?? r.parsed.imdb
            if drafts[k].original == nil, items[i].title == nil { drafts[k].original = r.original }
        }

        /// 从「Season 1」往上走到装着它的那个文件夹；climbed：真的走过
        private func top(_ d: Int) -> (at: Int, climbed: Bool) {
            var at = d
            while folders[at].kind == .season, folders[at].up >= 0 { at = folders[at].up }
            return (at, at != d)
        }

        /// 「S01E05.mkv」直接扔在分类里：连片名都没有，拿文件夹的名字顶上，至少放得出
        private func nameless(_ l: [Int]) -> Draft {
            let (at, climbed) = top(items[l[0]].at), name = folders[at].name, shelf = ExternalNaming.shelf(name)
            var x = Draft(title: name.isEmpty ? "WebDAV" : name, names: [])
            // 名字照认的三种，别的不拿去认：剧名就是几个数字的（24、1883、9-1-1）；像分类、下面却按季分好了的（Family/Season 1）；
            // 在「文件」里直接挑中的那个文件夹，里面就是一集一集的（「电视剧」这种分类不算）
            let digits = !name.isEmpty && name.count <= 6 && name.allSatisfy { $0.isNumber || $0 == "-" }
            x.bare = !(digits || climbed && shelf == 0 && !ours(at) || picked && roots.contains(folders[at].path) && shelf == nil)
            x.homes = [at]
            x.items = l
            x.seasons = Set(l.map { items[$0].season })
            return x
        }

        /// 这个文件夹下面，哪些集是它这部剧的
        private func belonging(_ l: [Int], _ t: Int) -> [Int] {
            let f = folders[t]
            var strange: [String: [Int]] = [:]
            for i in l {
                guard let n = items[i].names.first, !Self.alike(items[i].names, f.names), !Self.starts(items[i].names, f.names) else { continue }
                strange[n, default: []].append(i)
            }
            if strange.isEmpty || f.identified && !f.pack { return l }
            let theirs = Set(strange.values.joined())
            let rest = l.filter { !theirs.contains($0) }
            guard !f.pack, strange.count == 1, let (_, g) = strange.first, let one = g.first, !folders[items[one].at].apart else { return rest }
            if f.reading.parsed.year != nil { return l }
            // 「最后生还者/The.Last.of.Us.S01E01.mkv」是剧名；「待看/The.Last.of.Us.S01E01.mkv」是分类：
            // 里面只有这一部、又有好几集，才算是剧名
            let name = items[one].title ?? items[one].reading.parsed.title
            let hanFolder = f.reading.parsed.title.unicodeScalars.contains { isCJK($0.value) }, hanFile = name.unicodeScalars.contains { isCJK($0.value) }
            let short = !hanFile && !name.contains(" ") && name.count <= 5
            if hanFile { return rest }
            if hanFolder { return short || g.count > 1 && f.inside && f.kids.values.allSatisfy({ $0 < 1000 }) && f.kids.count <= 1 ? l : rest }
            return short && f.reading.parsed.title.count > name.count ? l : rest
        }

        private func draft(_ l: [Int], _ t: Int) -> Draft {
            let f = folders[t], r = f.reading
            var x = Draft(title: r.parsed.title, original: r.original, names: f.names, year: r.parsed.year, tmdb: r.parsed.tmdb, imdb: r.parsed.imdb)
            x.homes = [t]
            if !f.when.isEmpty { x.when = [f.when] }
            x.fixed = l.contains { items[$0].reading.parsed.season != nil || folders[items[$0].at].season != nil }
            x.loose = r.parsed.season != nil
            func han(_ s: String) -> Bool { s.unicodeScalars.contains { isCJK($0.value) } }
            var years: [Int: [Int: Int]] = [:], total: [Int: Int] = [:]
            for i in l {
                x.items.append(i)
                x.seasons.insert(items[i].season)
                let q = items[i].reading
                x.tmdb = x.tmdb ?? q.parsed.tmdb
                x.imdb = x.imdb ?? q.parsed.imdb
                total[items[i].season, default: 0] += 1
                if let y = folders[items[i].at].seasonYear ?? q.parsed.year { years[items[i].season, default: [:]][y, default: 0] += 1 }
                let name = items[i].title ?? q.parsed.title
                // 手机、相机起的（IMG、DJI）不是剧名：拿它当名字，不相干的几个文件夹会串到一起
                // 「毕业 (2018)/生日 01.mp4」：中文名对不上的，也不是它的另一个名字
                guard !name.isEmpty, items[i].auto == nil, f.names.isEmpty || Self.kin(f.names, items[i].names, dated: true) != .other else { continue }
                if Self.starts(items[i].names, x.names), !Self.alike(items[i].names, x.names), name.count < x.title.count, han(name) == han(x.title) {
                    let whole = ExternalNaming.normal(x.title), n = whole.hasPrefix(items[i].names[0]) ? Int(whole.dropFirst(items[i].names[0].count)) : nil
                    // 「请回答1988/请回答 01.mkv」：那是片名里的年份
                    if n ?? 0 < 1900 {
                        x.title = name
                        if let n, (2...20).contains(n), !x.fixed { x.nth = n; x.names.removeAll { $0 == whole } }
                    }
                }
                if han(name), !han(x.title) { x.original = x.original ?? x.title; x.title = name }
                else if !han(name), han(x.title), x.original == nil, name.count > 5 || name.contains(" ") { x.original = name }
                if x.original == nil, items[i].title == nil, let o = q.original { x.original = o }
                for n in items[i].names where x.names.count < 8 && !x.names.contains(n) { x.names.append(n) }
            }
            // 一季里一半以上的文件都写着的才算：单独一个多半是集名（「S01E05.1969.mkv」）
            x.year = x.year ?? years.compactMap { n, c in c.filter { $0.value * 2 >= total[n] ?? 0 }.keys.min() }.min()
            let one = ExternalNaming.first(x.title)
            if one != x.title { x.title = one; x.names.insert(ExternalNaming.normal(one), at: 0) }
            return x
        }

        /// 分开放的同一部剧合起来：S01、S02 各一个文件夹，或者中英文两份
        private mutating func merge() {
            // 年份早的在前；没写年份的最后，只有一部同名的才敢并过去
            let order = drafts.indices.sorted { (drafts[$0].year ?? 9999, $0) < (drafts[$1].year ?? 9999, $1) }
            var groups: [Draft] = [], late: [Int] = [], named: [String: [Int]] = [:], known: [Int: Int] = [:]
            /// 每一部里都有哪几集；是不是全都看不出是片子
            var marks: [Int: Set<Int>] = [:], mine: [Bool] = []
            /// 每一集的记号：第几季第几集，按日期播的是哪一天。yearly：没写第几季的，在哪一年下面就算哪一季
            func mark(_ l: [Int], yearly: Bool = false) -> Set<Int> {
                Set(l.compactMap { i in items[i].number.map { (yearly ? self.yearly(i) : items[i].season) * 100_000 + $0 } ?? items[i].reading.date.map { -$0 } })
            }
            /// 同一集号两边都有：并起来只留得下一份，另一份就看不见了
            func clash(_ g: Int, _ those: Set<Int>) -> Bool {
                let have = marks[g] ?? mark(groups[g].items)
                marks[g] = have
                return !have.isDisjoint(with: those)
            }
            /// 写明了第几季的（S01E05）、写着同一个年份的（狂飙 (2023)）、「2023」和「2023年1月」：不是两年的两回
            func away(_ x: Draft, _ d: Draft) -> Bool {
                !x.when.isEmpty && !d.when.isEmpty && x.when.isDisjoint(with: d.when) && !x.fixed && !d.fixed && !(x.year != nil && x.year == d.year)
                    && !x.when.contains { p in d.when.contains { q in p.prefix(4) == q.prefix(4) && (Self.isYear(p) || Self.isYear(q)) } }
                    // 接着数的（一月放到 30、二月从 25 放起）是同一季：都从头数起才是两回
                    && [x, d].allSatisfy { ($0.items.compactMap { items[$0].number }.min() ?? 1) <= 2 }
            }
            /// 「综艺/2022/脱口秀大会」「综艺/2023/脱口秀大会」都从第 1 集数起：一个节目，哪一年的归哪一季
            func annual(_ x: Draft, _ d: Draft) -> Bool { !x.fixed && !d.fixed && away(x, d) && mark(x.items, yearly: true).isDisjoint(with: mark(d.items, yearly: true)) }
            for i in order {
                var d = drafts[i]
                let b = own(d)
                var hit = d.tmdb.flatMap { known[$0] }
                if hit == nil {
                    var near: [Int] = [], maybe: [Int] = [], rivals: [(at: Int, same: Bool)] = [], those: Set<Int>?
                    for n in d.names {
                        for g in (named[n] ?? []).suffix(8) where !near.contains(g) && !maybe.contains(g) && !rivals.contains(where: { $0.at == g }) && fits(groups[g], late[g], d) {
                            let x = groups[g], a = mine[g], how = x.imdb != nil && x.imdb == d.imdb ? .same : Self.kin(x.names, d.names, dated: x.year != nil && x.year == d.year, films: !a && !b)
                            // 拿不准的：名字只对得上一半，放在不同年份下面，看着是自己拍的
                            let half = how == .other || how == .sequel || how == .latin && (a || b || ExternalNaming.shelf(d.title) != nil)
                            guard half || away(x, d) || a && b || homely(x, a) != homely(d, b) else { near.append(g); continue }
                            let m = those ?? mark(d.items)
                            those = m
                            // 已经按年份分了季的，这一份也照着分。别的撞上了集号就是两部
                            if how == .same, x.yearly, !d.when.isEmpty, !d.fixed { near.append(g) } else if clash(g, m) {
                                // 名字只是几个数字的（监控录的「12-00-00」）不算片名
                                if how == .same, !a, !b, d.title.contains(where: \.isLetter), !annual(x, d) { near.append(g) } else { rivals.append((g, how == .same)) }
                            } else { maybe.append(g) }
                        }
                    }
                    if near.isEmpty { near = maybe }
                    if d.year != nil || near.count == 1 { hit = near.last }
                    if near.isEmpty {
                        hit = rivals.first { $0.same && !(mine[$0.at] && b) && annual(groups[$0.at], d) }?.at
                    }
                    if hit == nil, !rivals.isEmpty {
                        for r in rivals { groups[r.at].split = true }
                        d.split = true
                    }
                }
                if let g = hit, !d.fixed, !d.when.isEmpty {
                    if !groups[g].yearly, away(groups[g], d), clash(g, mark(d.items)), annual(groups[g], d) { turn(&groups[g]); marks[g] = nil }
                    if groups[g].yearly { turn(&d) }
                }
                let k: Int
                if let hit {
                    k = hit
                    var g = groups[k]
                    g.items += d.items
                    g.homes.formUnion(d.homes)
                    g.loose = g.loose || d.loose
                    g.bare = g.bare && d.bare
                    g.seasons.formUnion(d.seasons)
                    g.tmdb = g.tmdb ?? d.tmdb
                    g.imdb = g.imdb ?? d.imdb
                    if !g.title.unicodeScalars.contains(where: { isCJK($0.value) }), d.title.unicodeScalars.contains(where: { isCJK($0.value) }) { g.original = g.original ?? g.title; g.title = d.title }
                    g.original = g.original ?? d.original
                    for n in d.names where !g.names.contains(n) { g.names.append(n) }
                    g.when.formUnion(d.when)
                    groups[k] = g
                    mine[k] = mine[k] && b
                    if marks[k] != nil { marks[k]?.formUnion(mark(d.items)) }
                } else { k = groups.count; groups.append(d); late.append(0); mine.append(b) }
                late[k] = max(late[k], d.year ?? 0)
                if let id = groups[k].tmdb { known[id] = known[id] ?? k }
                for n in d.names where !(named[n]?.suffix(8).contains(k) ?? false) { named[n, default: []].append(k) }
            }
            drafts = groups
        }

        /// 没有一个看得出是片子
        private func own(_ d: Draft) -> Bool { !d.items.prefix(64).contains(where: known) }
        /// 是家里的
        private func homely(_ d: Draft, _ own: Bool) -> Bool { own && d.items.first.map { let t = folders[items[$0].at].title; return t >= 0 && ours(t) } ?? false }

        /// 没写第几季的，在哪一年下面就算哪一季：「2022」是 2022，「2023年4月」是 202304
        private func yearly(_ i: Int) -> Int {
            let w = folders[items[i].at].when
            guard items[i].reading.parsed.season == nil, folders[items[i].at].season == nil, let y = Int(w.prefix(4)) else { return items[i].season }
            let m = w.utf8.count >= 7 && w.dropFirst(4).first == "-" ? Int(w.dropFirst(5).prefix(2)) ?? 0 : 0
            return (1...12).contains(m) ? y * 100 + m : y
        }
        private mutating func turn(_ d: inout Draft) {
            guard !d.yearly else { return }
            for i in d.items { items[i].season = yearly(i) }
            d.seasons = Set(d.items.map { items[$0].season })
            d.yearly = true
        }

        /// 没认出来的剧，界面上同名的是一张卡，同一季只列一份：同名又有同一季的，名字要分得清
        private mutating func tellApart() {
            var same: [String: [Int]] = [:]
            for k in drafts.indices { same[ExternalNaming.normal(drafts[k].title), default: []].append(k) }
            for all in same.values.sorted(by: { $0[0] < $1[0] }) where all.count > 1 {
                var times: [Int: Int] = [:]
                for k in all { for n in drafts[k].seasons { times[n, default: 0] += 1 } }
                guard times.values.contains(where: { $0 > 1 }) else { continue }
                // 「射雕英雄传 (1983)」「射雕英雄传 (2003)」：各有各的年份，照原来的名字去认（没认出来的，ExternalShelf 画的时候带上年份）
                let years = all.compactMap { drafts[$0].year }
                if years.count == all.count, Set(years).count == years.count { continue }
                // 分开了的几部，英文名分得清：「玩具总动员2」「Blue Planet」「宝宝 swimming」
                let split = all.filter { drafts[$0].split }, told = Self.told(split.map { (drafts[$0].title, drafts[$0].original, own(drafts[$0])) })
                if split.count > 1, Set(told.map(ExternalNaming.normal)).count == split.count {
                    // 自己拍的：外文那半截多半是人名（「婚礼 John Smith」），不拿去认
                    for (k, t) in zip(split, told) { if own(drafts[k]) { drafts[k].bare = true }; (drafts[k].title, drafts[k].original) = Self.renamed(t, drafts[k].title, drafts[k].original) }
                    continue
                }
                // 上面哪一层分得清：「春节 · 2022」「生日 · 张三」。带上了文件夹的名字，一律不拿去认。
                // 看得出是剧的照旧叫原来的名字，除非分开了的不止一部
                let mine = all.filter { own(drafts[$0]) }, known = split.filter { !own(drafts[$0]) }, l = known.count > 1 ? (mine + known).sorted() : mine
                let above = l.map { k -> [String] in
                    var at = drafts[k].loose ? drafts[k].items.first.map { items[$0].at } ?? -1 : drafts[k].homes.first.map { folders[$0].up } ?? -1, out: [String] = []
                    let own = ExternalNaming.normal(drafts[k].title)
                    // 选中的那个文件夹自己的名字也算：选的是「相册/2022」「相册/2023」
                    while at >= 0, folders[at].inside || roots.contains(folders[at].path) && !folders[at].name.isEmpty, out.count < 6 { if ExternalNaming.normal(folders[at].name) != own { out.append(folders[at].name) }; at = folders[at].up }
                    return out
                }
                let depth = (0..<6).first { n in above.allSatisfy { $0.count > n } && Set(above.map { $0[n] }).count == l.count }
                // 哪一层单独拿出来都有一样的：从近到远几层一起写（「生日 · 2022 · 豆豆」），大家都一样的那一层不写
                let several: [String]? = depth != nil ? nil : (2...6).lazy.map { m in
                    let use = (0..<m).filter { i in Set(above.map { $0.count > i ? $0[i] : "" }).count > 1 }
                    return above.map { a in use.compactMap { $0 < a.count ? " · " + a[$0] : nil }.joined() }
                }.first { Set($0).count == l.count && !$0.contains("") }
                for (n, k) in l.enumerated() {
                    drafts[k].title += depth.map { " · " + above[n][$0] } ?? several.map { $0[n] } ?? " (\(n + 1))"
                    drafts[k].bare = true
                }
            }
        }
        /// 中文名一样的几部各叫什么：写着编号的「玩具总动员2」，头一部还是「玩具总动员」；没有编号可看的用英文名（Ocean's Twelve），自己拍的两样都写（「宝宝 swimming」）
        private static func told(_ l: [(title: String, original: String?, own: Bool)]) -> [String] {
            // 编号去掉以后剩下的：另有一部就叫它（Toy Story），或者也是它加编号，才是第几部。「Ocean's 8」不是第 8 部
            let stems = l.map { x -> (String, Int?) in
                let n = ExternalNaming.normal(x.original ?? ""), d = String(n.reversed().prefix { $0.isASCII && $0.isNumber }.reversed())
                return (1...4).contains(d.count) && d.count < n.count ? (String(n.dropLast(d.count)), Int(d)) : (n, nil)
            }
            let numbers = l.indices.map { i -> Int? in
                guard !l[i].own, let n = stems[i].1, n > 1, !l[i].title.contains(where: \.isNumber), l.indices.contains(where: { $0 != i && stems[$0].0 == stems[i].0 }) else { return nil }
                return n
            }
            let first = numbers.filter { $0 == nil }.count == 1
            return zip(l, numbers).map { x, n in
                if let n { return x.title + String(n) }
                guard !first, let o = x.original, !o.isEmpty else { return x.title }
                return x.own ? x.title + " " + o : o
            }
        }
        /// 换了名字以后，原名那一格写什么：英文名当了片名，中文名放过去；两样写在一起的，不用再写
        private static func renamed(_ now: String, _ title: String, _ original: String?) -> (String, String?) {
            guard now != title, let o = original else { return (now, original) }
            return (now, now == o ? title : now.hasSuffix(o) ? nil : o)
        }

        private func fits(_ g: Draft, _ latest: Int, _ d: Draft) -> Bool {
            if let a = g.tmdb, let b = d.tmdb { return a == b }
            if let a = g.imdb, let b = d.imdb { return a == b }
            guard let a = g.year, let b = d.year, a != b else { return true }
            // 年份不一样：写的是各季自己的年份才行，季号得跟着往后走
            return g.loose && d.loose && b >= latest && (g.seasons.filter { $0 > 0 }.max() ?? 0) < (d.seasons.filter { $0 > 0 }.min() ?? 0)
        }

        mutating func shows() -> [ExternalShow] {
            merge()
            tellApart()
            attach()
            for i in items.indices where items[i].role != .skip {
                let t = shelfTitle(items[i].at) ?? -1
                crowd[t, default: (0, 0)].all += 1
                if unnamed(i, t) { crowd[t, default: (0, 0)].raw += 1 }
            }
            var out: [ExternalShow] = [], used: Set<String> = []
            for d in drafts {
                // 单单一份「名字 特别篇」：当电影
                if d.items.count == 1, let i = d.items.first, items[i].season == 0, items[i].number == nil, let whole = items[i].reading.whole, !items[i].names.isEmpty {
                    items[i].role = .movie
                    items[i].fixed = true
                    items[i].title = whole
                    items[i].names = [ExternalNaming.normal(whole)]
                    continue
                }
                var bySeason: [Int: [Int]] = [:]
                for i in d.items { bySeason[items[i].season, default: []].append(i) }
                let seasons = bySeason.keys.sorted { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }.map { season($0, bySeason[$0] ?? [], d) }
                var key = ExternalPath.hash("\(ExternalNaming.normal(d.title))|\(d.year.map(String.init) ?? "")")
                if d.homes.count == 1, !d.loose, let h = d.homes.first { key = ExternalPath.hash(folders[h].path) }
                while !used.insert(key).inserted { key = ExternalPath.hash(key + "+") }
                out.append(ExternalShow(key: key, title: d.title, original: d.original == d.title ? nil : d.original, year: d.year, tmdb: d.tmdb, imdb: d.imdb,
                                        added: seasons.compactMap(\.added).max(), seasons: seasons, bare: d.bare || homemade(d) ? true : nil))
            }
            return out
        }

        /// 家里拍的，碰巧认成了剧
        private func homemade(_ d: Draft) -> Bool {
            let home = d.homes.min() ?? -1
            // 有一个文件自己就写着同一个名字：是人起的
            if home >= 0, d.items.contains(where: { (items[$0].auto == nil || items[$0].auto == .dated) && tells($0, home) }) { return false }
            // 过半的名字不是人起的
            if d.items.filter({ unnamed($0, home) }).count * 2 > d.items.count { return true }
            // 剧名听的是文件夹
            guard home >= 0, !d.loose else { return false }
            let film = styled(home), c = crowd[home] ?? (0, 0)
            // 「家庭/张三婚礼/01.mp4」「家庭/宝宝成长/2024-05-01.mp4」：只有两三个，或者只写着日期
            if ours(home), !film, !d.items.contains(where: released), d.items.count < 4 || d.items.allSatisfy({ items[$0].reading.date != nil }) { return true }
            // 文件夹里混着不少设备起的
            return c.raw * (film ? 2 : 4) > c.all
        }

        private func season(_ n: Int, _ l: [Int], _ d: Draft) -> ExternalSeason {
            var best: [Int: Int] = [:]
            func better(_ a: Int, _ b: Int) -> Bool {
                (items[a].entry.size ?? 0, items[b].entry.path) > (items[b].entry.size ?? 0, items[a].entry.path)
            }
            var spare: [Int] = [], told: [Int: String] = [:]
            func put(_ i: Int, _ k: Int) {
                guard let o = best[k] else { best[k] = i; return }
                if !copies(i, o, d.names) { spare.append(i) } else if better(i, o) { best[k] = i }
            }
            if n == 0 {
                // SP01 和 OVA01 不是同一集：撞上了往后排
                var labels: [Int: String] = [:], extra: [Int] = []
                for i in l.sorted(by: { items[$0].entry.path < items[$1].entry.path }) {
                    let label = items[i].reading.label ?? folders[items[i].at].label ?? ""
                    guard let k = items[i].number, k > 0, labels[k] == nil || labels[k] == label, best[k].map({ copies(i, $0, d.names) }) ?? true else { extra.append(i); continue }
                    labels[k] = label
                    put(i, k)
                }
                var next = (best.keys.max() ?? 0) + 1
                for i in extra { best[next] = i; next += 1 }
            } else {
                // 综艺的「第 1 期上」「第 1 期下」各算一集
                let slot: (Int) -> String = { i in "\(items[i].number ?? 0)|\(Self.half(items[i].part))" }
                var halves: [String: Int] = [:]
                for i in l where items[i].part != nil { let k = slot(i); if halves[k].map({ better(i, $0) }) ?? true { halves[k] = i } }
                if Set(halves.values.map { items[$0].number ?? 0 }).count < halves.count {
                    for i in l where items[i].part == nil { let k = slot(i); if halves[k].map({ better(i, $0) }) ?? true { halves[k] = i } }
                    let all = halves.values.sorted { (items[$0].number ?? 0, Self.half(items[$0].part)) < (items[$1].number ?? 0, Self.half(items[$1].part)) }
                    for (k, i) in all.enumerated() { best[k + 1] = i }
                } else {
                    let l = l.filter { items[$0].number != nil }
                    for i in l { put(i, items[i].number ?? 0) }
                    // 撞上集号、又看不出是同一集的两份：一个都不藏，按文件夹的先后接着往后排
                    if !spare.isEmpty {
                        best = [:]
                        spare = []
                        var rank: [Int: Int] = [:]
                        for (n, d) in Set(l.map { items[$0].at }).sorted(by: { folders[$0].path.localizedStandardCompare(folders[$1].path) == .orderedAscending }).enumerated() { rank[d] = n }
                        for i in l.sorted(by: { (rank[items[$0].at] ?? 0, items[$0].number ?? 0, items[$0].entry.path) < (rank[items[$1].at] ?? 0, items[$1].number ?? 0, items[$1].entry.path) }) { put(i, items[i].number ?? 0) }
                        var next = (best.keys.max() ?? 0) + 1
                        for i in spare {
                            if !known(i) { told[i] = folders[items[i].at].name + " " + ExternalNaming.stem(items[i].entry.name) }
                            best[next] = i
                            next += 1
                        }
                    }
                }
                // 按日期播的接在后面：同一天、名字也一样、规格不一样的是一集的几份
                var days: [String: Int] = [:]
                for i in l where items[i].number == nil {
                    let r = items[i].reading
                    let k = "\(r.date ?? 0)|\(r.clock ?? "")|\(r.subtitle ?? "")|\(items[i].part ?? "")|" + (r.specs.isEmpty || !known(i) ? items[i].entry.path : Self.lead(items[i]))
                    if days[k].map({ better(i, $0) }) ?? true { days[k] = i }
                }
                var next = (best.keys.max() ?? 0) + 1, times: [String: Int] = [:], nth: [String: Int] = [:]
                for i in days.values { if let n = items[i].name { times[n, default: 0] += 1 } }
                for i in days.values.sorted(by: { (items[$0].reading.date ?? 0, items[$0].entry.path) < (items[$1].reading.date ?? 0, items[$1].entry.path) }) {
                    best[next] = i
                    next += 1
                    // 名字一模一样的（录播一段一段的）标上第几个
                    if let n = items[i].name, times[n] ?? 0 > 1 { nth[n, default: 0] += 1; told[i] = "\(n) (\(nth[n] ?? 1))" }
                }
            }
            let episodes = best.keys.sorted().compactMap { k in
                best[k].map { i in ExternalEpisode(number: k, name: told[i] ?? items[i].name, file: file(i, title: d.title, original: d.original, names: d.names, year: d.year, mark: (n, k))) }
            }
            let years = l.compactMap { folders[items[$0].at].seasonYear }
            return ExternalSeason(number: n, year: years.min() ?? (n > 9999 ? n / 100 : n > 1900 ? n : nil), added: episodes.compactMap(\.file.modified).max(), count: episodes.count, episodes: episodes)
        }

        /// 文件名里第一个规格前面的那一截：「奔跑吧 20230506 01 1080p」和「… 02 1080p」不是一份
        private static func lead(_ x: Item) -> String {
            let s = ExternalNaming.stem(x.entry.name)
            return ExternalNaming.normal(String(s[..<(x.reading.specs.compactMap { s.range(of: $0)?.lowerBound }.min() ?? s.endIndex)]))
        }

        private static func half(_ part: String?) -> Int {
            switch part?.first { case "上": return 1; case "中": return 2; case "下": return 3; default: return part?.last?.wholeNumberValue ?? 0 }
        }

        // MARK: 哪一部电影

        private struct Film {
            var title: String
            var original: String?
            var names: [String]
            var year: Int?
            var tmdb: Int?
            var imdb: String?
            var bare = false
            /// 片名听的是哪个文件夹，-1 是文件名自己写的
            var home = -1
            /// 中文名和旁边那一部一样，是两部：「玩具总动员 Toy Story 2」「宝宝 swimming」
            var split = false
            var items: [Int] = []
        }

        /// 文件夹的名字写得像一部片：有编号、规格、第几季，年份写成「(2021)」「.2021」，或者放在影视的分类里（只写着「影片」「Movies」的说不准，不算）。
        /// 「张三婚礼 2024」是人自己记的年份；「家庭/张三婚礼 (2024)」是家里的
        private func styled(_ t: Int) -> Bool {
            let f = folders[t], p = f.reading.parsed
            if p.tmdb != nil || p.imdb != nil || !f.reading.specs.isEmpty { return true }
            if ours(t) { return false }
            return shelved(t) || p.season ?? 0 > 0 || dated(t)
        }

        /// 放在影视的分类里
        private func shelved(_ t: Int) -> Bool { folders[t].media || folders[t].hint != 0 && !folders[t].vague }

        /// 年份写成「(2021)」「.2021」，是片子的写法。「张三婚礼 2024」是人自己记的
        private static func filmYear(_ name: String) -> Bool { name.range(of: #"[(（\[【.]\d{4}(?:[)）\]】.]|$)"#, options: .regularExpression) != nil }
        private func dated(_ t: Int) -> Bool { folders[t].reading.parsed.year != nil && Self.filmYear(folders[t].name) }

        /// 自己家里的，不是电影、剧集分类里叫「家庭」的题材
        private func ours(_ t: Int) -> Bool { folders[t].home == 2 || folders[t].home == 1 && folders[t].hint == 0 }

        /// 文件名里就写着文件夹的名字：「狂飙/20230506_193000_狂飙 第1集.mp4」
        private func tells(_ i: Int, _ t: Int) -> Bool {
            if !items[i].reading.blank, Self.alike(items[i].reading.names, folders[t].names) { return true }
            let s = ExternalNaming.normal(ExternalNaming.stem(items[i].entry.name))
            return folders[t].names.contains { $0.count > 1 && s.contains($0) }
        }

        /// 「让子弹飞 (2010)/20210513_200000.mpg」：文件夹写的年份比录的那天早得多，是电视上录下来的老片。「张三婚礼 (2024)/20240101_120000.mp4」是自己拍的
        private func old(_ i: Int, _ t: Int) -> Bool {
            guard !ours(t), !cameras.contains(t), let y = folders[t].reading.parsed.year, let d = items[i].reading.date, d / 10_000 - y >= 3 else { return false }
            let e = ExternalNaming.ext(items[i].entry.name)
            return Self.taped.contains(e) || (shelved(t) || e == "mkv") && dated(t)
        }
        /// 录电视的软件、电视盒存成这几种，手机不会
        private static let taped = ExternalNaming.broadcast.union(["mpg", "mpeg", "m2ts"])

        /// 文件名不是人起的，文件夹的名字也不能当它的片名。t：片名听的是哪个文件夹，-1 是没有文件夹可听
        private func unnamed(_ i: Int, _ t: Int) -> Bool {
            guard let auto = items[i].auto else { return false }
            guard t >= 0 else { return auto != .dated }
            let e = ExternalNaming.ext(items[i].entry.name)
            // 听文件夹的：录下来的电视（ts，或者放在剧集分类里的）；下载工具改了名的（一串编号）。
            // 编号的 mov、3gp 是手机里存下来的；mp4 两样都有，文件夹写得像一部片才算
            switch auto {
            case .camera: return true
            // mkv：手机、相机不存成它；录屏软件（OBS）写成「2024-01-01 12-00-00」，录电视的写成「20230506_193000」
            case .time where old(i, t), .dated where old(i, t): return false
            case .time where e == "mkv" && !ours(t) && items[i].entry.name.prefix(8).allSatisfy(\.isNumber): return false
            case .time: return ours(t) || !ExternalNaming.broadcast.contains(e) && (["mov", "3gp", "3g2", "mts"].contains(e) || folders[t].hint != 2)
            case .code: return ["mov", "3gp", "3g2", "mts"].contains(e) || ["mp4", "m4v", "avi", "webm"].contains(e) && !styled(t)
            // 「动漫/鬼灭之刃/01.mov」「剧集/狂飙/第1集.mov」「综艺/奔跑吧/20230506.mov」：剧集分类里、写着第几集或者哪一天的是片子
            case .plain: return !shelved(t) || ours(t) || folders[t].hint == 1 || items[i].reading.sure == .no && (items[i].reading.date == nil || folders[t].hint != 2)
            // 录下来的节目：文件夹是影视分类里的、写着第几季的，或者文件名里就有剧名
            case .dated: return (ours(t) || !shelved(t) && folders[t].reading.parsed.season ?? 0 == 0) && !tells(i, t) && items[i].reading.sure != .yes
            }
        }

        /// 片名听的是这个文件夹、文件自己又没写着同一个名字：是家里的，或者混着设备起名的（写得像一部片的，要过半），就不拿去认
        private func doubtful(_ i: Int, _ t: Int) -> Bool {
            guard t >= 0, items[i].reading.blank || !Self.alike(items[i].names, folders[t].names) else { return false }
            let c = crowd[t] ?? (0, 0), film = styled(t)
            return ours(t) && !film && !released(i) || c.raw * (film ? 2 : c.all + 1) > c.all
        }

        /// 看得出是片子：在影视分类里，文件夹写得像一部片，或者文件名自己写明了。别的多半是自己拍的、录的、下载的课
        private func known(_ i: Int) -> Bool {
            let at = items[i].at, t = folders[at].title
            if folders[at].media || folders[at].hint != 0 && !folders[at].vague && folders[at].home == 0 { return true }
            // 「狂飙 (2023)/01.mp4」是；「毕业 (2018)/生日 01.mp4」「毕业 (2018)/DJI_0001.MP4」不是
            // 文件夹写着第几季的、一集一集数得出来的，是剧
            if folders[at].home == 0, folders[at].season ?? 0 > 0 && !folders[at].chapter || serial[at] ?? false { return true }
            if t >= 0, items[i].auto == nil, items[i].reading.blank || Self.alike(items[i].reading.names, folders[t].names) || Self.alike(items[i].names, folders[t].names), styled(t) { return true }
            return released(i)
        }

        /// 撞上同一集号的两个是同一集的两份，只留好的那一份。看不出是片子的不敢这么认；一季分在几张碟里、每张碟都从头编号的也不是
        private func copies(_ a: Int, _ b: Int, _ names: [String]) -> Bool {
            let p = items[a], q = items[b]
            if p.at != q.at, let x = disc(p.at), let y = disc(q.at), x != y, p.reading.sure != .yes || q.reading.sure != .yes { return false }
            if p.at != q.at, Self.isTrack(p.entry.name), Self.isTrack(q.entry.name) { return false }
            guard belongs(a, names), belongs(b, names) else { return false }
            // 一部里分着放的两种：4K、1080P，国语、粤语
            if let x = sharp(a), let y = sharp(b), x != y { return true }
            if p.at != q.at, folders[p.at].up == folders[q.at].up, Self.isKind(folders[p.at].name), Self.isKind(folders[q.at].name) { return true }
            // 只写着「第 1 集」的，不在一个文件夹里就不敢说
            if p.at != q.at, !film(a), !film(b) { return false }
            return known(a) || known(b)
        }

        /// 不光写着第几集（「初一/数学/第1集」「初二/数学/第1集」是两门课）：在影视分类里、文件夹写得像一部片、连着好多集，文件名里有片名、规格，或者只有片子才存成那种格式
        private func film(_ i: Int) -> Bool {
            let at = items[i].at, t = folders[at].title, r = items[i].reading
            if folders[at].media || folders[at].hint != 0 && !folders[at].vague && folders[at].home == 0 || folders[at].season ?? 0 > 0 && !folders[at].chapter || serial[at] ?? false { return true }
            return t >= 0 && styled(t) || !r.names.isEmpty && !Self.alike(r.names, t >= 0 ? folders[t].names : []) || !r.specs.isEmpty || ["mkv", "iso", "m2ts", "rmvb"].contains(ExternalNaming.ext(items[i].entry.name))
        }

        /// 文件夹只说了是哪一种：「国语」「粤语」「蓝光」「4K」「HEVC」
        private static func isKind(_ name: String) -> Bool {
            let kinds = ["国粤双语", "中文字幕", "普通话", "無字幕", "无字幕", "国语", "國語", "粤语", "粵語", "英语", "日语", "韩语", "台语", "双语", "原声", "配音", "中配", "中字", "蓝光", "藍光", "高清", "超清", "标清", "原盘", "原画", "无损", "杜比", "版"]
            var t = name.lowercased()
            for k in kinds { t = t.replacingOccurrences(of: k, with: " ") }
            let rest = t.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            return rest.isEmpty ? t != name.lowercased() : rest.allSatisfy { isSpec($0) || $0 == "hd" || $0 == "sd" || $0 == "uhd" }
        }
        /// 写着几 p 的：文件名上的，没有就看文件夹
        private func sharp(_ i: Int) -> String? {
            func pick(_ l: [String]) -> String? { l.compactMap { s in ["4320", "2160", "1440", "1080", "720", "576", "480"].first { s.contains($0) } ?? (["4k", "uhd"].contains(s.lowercased()) ? "2160" : s.lowercased() == "8k" ? "4320" : nil) }.first }
            return pick(items[i].reading.specs) ?? pick(folders[items[i].at].reading.specs)
        }

        /// 名字里没写着别的：「01」「狂飙 01」是，「狂飙 (2023)/生日 01」「狂飙 (2023)/IMG_0001」不是
        private func belongs(_ i: Int, _ names: [String]) -> Bool {
            let t = folders[items[i].at].title
            return items[i].auto == nil && (t < 0 || items[i].reading.blank || items[i].names.isEmpty || Self.alike(items[i].names, names) || Self.alike(items[i].names, folders[t].names)) || released(i)
        }

        /// 在第几张碟里（「The Wire Season 1/Disc 2」）
        private func disc(_ at: Int) -> String? {
            var d = at, n = 0
            while d >= 0, folders[d].inside, n < 4 {
                if let p = folders[d].reading.part { return p }
                if folders[d].kind == .titled { return nil }
                d = folders[d].up
                n += 1
            }
            return nil
        }

        /// 从碟里转出来、还没改名的：title_t00、A1_t00、title00
        private static func isTrack(_ name: String) -> Bool { name.range(of: #"^(?:title_?t?|[A-Z]\d{1,2}_t)\d{1,3}\.[^.]+$"#, options: [.regularExpression, .caseInsensitive]) != nil }

        /// 文件名自己写明了是片子，放在「家庭」里也是：有手机不会写的规格（BluRay、WEB-DL、x264）；年份写成「(2017)」，或者年份和画质都写着；「S01E05」「第 5 集」
        private func released(_ i: Int) -> Bool {
            let r = items[i].reading, name = items[i].entry.name
            guard items[i].auto == nil, !ExternalNaming.isCamera(name) else { return false }
            if r.sure == .yes, r.label == nil { return true }
            // 手机、相机、剪辑软件不存成这几种。「家庭录像」「相册」里的除外：那是从光盘上转下来的，文件夹得写着「(2014)」
            if ["mkv", "iso", "m2ts", "rmvb"].contains(ExternalNaming.ext(name)), let t = shelfTitle(items[i].at), folders[t].home < 2 || dated(t) { return true }
            return !r.blank && (r.specs.contains { !ExternalNaming.shot.contains($0.uppercased()) } || r.parsed.year != nil && (!r.specs.isEmpty || Self.filmYear(ExternalNaming.stem(name))))
        }

        mutating func movies() -> [ExternalMovie] {
            var groups: [Int: [Int]] = [:], order: [Int] = []
            for i in items.indices where items[i].role == .movie || items[i].role == .unknown {
                if let t = items[i].title { items[i].names = [ExternalNaming.normal(t)] }
                let t = shelfTitle(items[i].at) ?? -1
                if groups[t] == nil { order.append(t) }
                groups[t, default: []].append(i)
            }
            var films: [Film] = [], found: [String: Int] = [:]
            func han(_ s: String) -> Bool { s.unicodeScalars.contains { isCJK($0.value) } }
            for t in order {
                let l = groups[t] ?? []
                // 这个文件夹里一共几部片（没名字的不算）
                var clusters: [String: Int] = [:], sets: [[String]] = []
                for i in l where items[i].title != nil || !items[i].reading.blank {
                    let mine = items[i].names, dated = items[i].reading.parsed.year != nil
                    let k = mine.compactMap { clusters[$0] }.first { dated || !sets[$0].contains { x in mine.contains { $0 != x && Self.sequel(x, $0) } } } ?? { sets.append([]); return sets.count - 1 }()
                    for n in mine {
                        clusters[n] = k
                        if sets[k].count < 8, !sets[k].contains(n) { sets[k].append(n) }
                    }
                }
                let count = sets.count
                for i in l {
                    var (film, own) = film(i, t, count <= 1)
                    if unnamed(i, own ? -1 : t) || !own && doubtful(i, t) { film.bare = true }
                    let part = items[i].part ?? folders[items[i].at].reading.part ?? ""
                    // 年份知道、一样的才跨文件夹并；不知道年份的只在同一个文件夹里并
                    var keys = film.names.map { "\($0)|\(film.year.map(String.init) ?? "@\(items[i].at)")|\(part)" }
                    if let id = film.tmdb { keys.insert("#\(id)|\(part)", at: 0) }
                    if !own { keys.append("/\(t)|\(part)"); film.home = t }
                    var rivals: [Int] = []
                    let hit = keys.compactMap { found[$0] }.first { k in
                        if let a = films[k].tmdb, let b = film.tmdb { return a == b }
                        // 都听同一个文件夹的，就是那一部
                        if !own, films[k].home == t { return true }
                        switch Self.kin(films[k].names, film.names, dated: film.year != nil, films: known(i) && films[k].items.first.map(known) ?? false) {
                        case .same: return true
                        case .other: return false
                        case .latin where known(i) || films[k].items.first.map(known) ?? false: return true
                        case .sequel, .latin: rivals.append(k); return false
                        }
                    }
                    if hit == nil, !rivals.isEmpty { film.split = true; for k in rivals { films[k].split = true } }
                    let k = hit ?? films.count
                    if hit == nil { films.append(film) } else {
                        if han(film.title), !han(films[k].title) { films[k].original = films[k].original ?? films[k].title; films[k].title = film.title }
                        films[k].original = films[k].original ?? film.original
                        films[k].tmdb = films[k].tmdb ?? film.tmdb
                        films[k].imdb = films[k].imdb ?? film.imdb
                        films[k].bare = films[k].bare && film.bare
                        for n in film.names where !films[k].names.contains(n) { films[k].names.append(n) }
                    }
                    films[k].items.append(i)
                    for key in keys where found[key] == nil { found[key] = k }
                }
            }
            var alike: [String: [Int]] = [:]
            for k in films.indices where films[k].split { alike["\(ExternalNaming.normal(films[k].title))|\(films[k].items.first.map { items[$0].at } ?? -1)", default: []].append(k) }
            for l in alike.values where l.count > 1 {
                let told = Self.told(l.map { (films[$0].title, films[$0].original, !(films[$0].items.first.map(known) ?? false)) })
                for (k, t) in zip(l, told) where t != films[k].title {
                    // 几部共用的那个名字不再是它的：给片库读的文件名照新名字写
                    let old = ExternalNaming.normal(films[k].title)
                    if !(films[k].items.first.map(known) ?? false) { films[k].bare = true }
                    (films[k].title, films[k].original) = Self.renamed(t, films[k].title, films[k].original)
                    films[k].names = [ExternalNaming.normal(t)] + films[k].names.filter { $0 != old || films[k].original.map(ExternalNaming.normal) == old }
                }
            }
            return films.map { f in
                let files = f.items.sorted { (items[$0].entry.size ?? 0, items[$1].entry.path) > (items[$1].entry.size ?? 0, items[$0].entry.path) }
                    .map { file($0, title: f.title, original: f.original, names: f.names, year: f.year, mark: nil) }
                return ExternalMovie(key: files.first?.key ?? "", title: f.title, original: f.original == f.title ? nil : f.original, year: f.year, tmdb: f.tmdb, imdb: f.imdb,
                                     added: files.compactMap(\.modified).max(), files: files, bare: f.bare ? true : nil)
            }
        }

        /// 这个文件是哪部片；own = 片名来自文件名，不是文件夹
        private func film(_ i: Int, _ t: Int, _ single: Bool) -> (Film, own: Bool) {
            var (x, own) = named(i, t, single)
            let one = ExternalNaming.first(x.title)
            if one != x.title { x.title = one; x.names.insert(ExternalNaming.normal(one), at: 0) }
            return (x, own)
        }

        private func named(_ i: Int, _ t: Int, _ single: Bool) -> (Film, own: Bool) {
            let r = items[i].reading
            func han(_ s: String) -> Bool { s.unicodeScalars.contains { isCJK($0.value) } }
            let blank = items[i].title == nil && r.blank || (items[i].title ?? r.parsed.title).isEmpty
            var x = Film(title: items[i].title ?? r.parsed.title, original: items[i].title == nil ? r.original : nil, names: items[i].names, year: r.parsed.year,
                         tmdb: r.parsed.tmdb, imdb: r.parsed.imdb)
            if t >= 0 {
                let f = folders[t], p = f.reading.parsed
                let apart = x.year != nil && p.year != nil && abs((x.year ?? 0) - (p.year ?? 0)) > 1
                // 「指环王/指环王2 The Lord of the Rings.mkv」「瞒天过海/瞒天过海 Ocean's Twelve.mkv」：文件写得比文件夹细，是系列里的哪一部，不听文件夹的
                let finer = !blank && x.year == nil && p.year == nil && p.tmdb == nil && p.imdb == nil && x.names.contains { n in
                    !f.names.contains(n) && (!single || f.names.contains { n.hasPrefix($0) && Self.sequel(n, $0) })
                }
                let same = !finer && Builder.alike(x.names, f.names)
                // 「sparks-dune.mkv」这种缩写：听文件夹的
                let poor = x.year == nil && r.specs.isEmpty && !han(x.title) && !x.title.contains(" ") && x.title.count <= 8 && x.title.count < p.title.count
                if items[i].fixed { x.year = x.year ?? p.year } else if blank || !apart && (same || !f.pack && single && !folders[items[i].at].apart && (p.year != nil || p.tmdb != nil || p.imdb != nil || poor)) {
                    let other = blank || same || r.parsed.year == nil ? nil : x.title
                    x.title = ExternalNaming.unpacked(p.title)
                    x.original = f.reading.original ?? x.original
                    x.names = f.names + (blank ? [] : x.names.filter { !f.names.contains($0) })
                    if let o = other {
                        if han(o), !han(x.title) { x.original = x.title; x.title = o } else if !han(o), han(x.title) { x.original = x.original ?? o }
                    }
                    x.year = p.year ?? x.year
                    x.tmdb = x.tmdb ?? p.tmdb
                    x.imdb = x.imdb ?? p.imdb
                    return (x, false)
                }
            }
            if x.title.isEmpty {
                // 「电影/movie.mkv」：没有哪儿写着片名，文件名是什么就叫什么
                x.title = ExternalNaming.stem(items[i].entry.name)
                x.names = [ExternalNaming.normal(x.title)]
            }
            // 没说是什么片（movie、00001），也没有文件夹可听：标题就是文件名。写着年份的（Play.2011）是片名
            x.bare = blank && r.parsed.year == nil || items[i].filler
            return (x, true)
        }

        // MARK: 文件

        private func file(_ i: Int, title: String, original: String?, names: [String], year: Int?, mark: (Int, Int)?) -> ExternalFile {
            let e = items[i].entry, r = items[i].reading
            var specs: [String] = []
            if r.specs.isEmpty {
                // 「沙丘2 (2024) 2160p DV/沙丘2.mkv」：规格写在文件夹上
                var at = items[i].at, n = 0
                while at >= 0, folders[at].inside, n < 4 {
                    specs = folders[at].reading.specs
                    if !specs.isEmpty || folders[at].kind == .titled && folders[at].reading.parsed.season == nil { break }
                    at = folders[at].up
                    n += 1
                }
            }
            // 「CD1/movie.avi」「CD2/movie.avi」：看得出是哪一截
            if mark == nil, items[i].part == nil, let p = folders[items[i].at].reading.part { specs.append(p.uppercased()) }
            return ExternalFile(key: ExternalPath.hash(e.path), name: ExternalNaming.label(e.name, r, title, names, year, mark, specs), size: e.size,
                                container: ExternalNaming.ext(e.name), modified: e.modified, href: e.href, subs: subs[i])
        }

        /// 每个影片的外挂字幕
        private var subs: [Int: [ExternalSidecar]] = [:]

        private mutating func attach() {
            var lists: [Int: [(Entry, String?)]] = [:]
            for i in folders.indices where !folders[i].subs.isEmpty {
                var at = i, hint: String?
                if ExternalNaming.isSubtitleFolder(folders[i].name) { at = folders[i].up }
                else if folders[i].up >= 0, ExternalNaming.isSubtitleFolder(folders[folders[i].up].name) { hint = folders[i].name.lowercased(); at = folders[folders[i].up].up }
                guard at >= 0, !folders[at].videos.isEmpty else { continue }
                lists[at, default: []] += folders[i].subs.map { ($0, hint) }
            }
            for (at, list) in lists {
                let videos = folders[at].videos
                var stems: [String: Int] = [:]
                for i in videos { stems[ExternalNaming.stem(items[i].entry.name).lowercased()] = i }
                for (e, hint) in list {
                    let s = ExternalNaming.stem(e.name).lowercased()
                    var hits: [Int] = [], rest = s[...]
                    if let i = stems[s] { hits = [i]; rest = "" } else {
                        // 名字最长的那个影片：「片名.2160p.chs.srt」不给「片名.mkv」
                        for c in s.indices.reversed() where !s[c].isLetter && !s[c].isNumber { if let i = stems[String(s[..<c])] { hits = [i]; rest = s[c...]; break } }
                    }
                    if hits.isEmpty, let hint, let i = stems[hint] { hits = [i] }
                    if hits.isEmpty { hits = [videos.filter { !ExternalNaming.isImage(items[$0].entry.name) }, videos].first { $0.count == 1 } ?? [] }
                    if hits.isEmpty {
                        let r = ExternalNaming.read(e.name)
                        if let n = r.parsed.episode {
                            hits = videos.filter { items[$0].role == .episode && items[$0].number == n && (r.parsed.season ?? items[$0].season) == items[$0].season }
                        } else if !r.names.isEmpty { hits = videos.filter { items[$0].role != .episode && Self.alike(items[$0].names, r.names) } }
                    }
                    let one = ExternalSidecar(href: e.href, ext: ExternalNaming.ext(e.name), lang: ExternalNaming.language(rest), name: e.name)
                    for i in hits.prefix(8) where (subs[i]?.count ?? 0) < 60 { subs[i, default: []].append(one) }
                }
            }
            for i in subs.keys { subs[i]?.sort { $0.name < $1.name } }
        }
    }

    // MARK: 字幕是什么语言

    private static let languages: [String: String] = {
        var t: [String: String] = [:]
        for (code, words) in ["zh-Hans": "chs sc gb gbk gb2312 cn zhs hans simplified schinese", "zh-Hant": "cht tc big5 tw hk mo zht hant traditional tchinese", "zh": "zh chi zho chinese",
                              "en": "en eng english", "ja": "ja jp jpn jap japanese", "ko": "ko kr kor korean", "fr": "fr fre fra french", "de": "de ger deu german", "es": "es spa esp spanish", "it": "it ita italian",
                              "pt": "pt por portuguese", "pt-BR": "pob brazilian", "ru": "ru rus russian", "th": "th tha thai", "vi": "vi vie vietnamese", "id": "ind indonesian", "ms": "msa may malay", "ar": "ar ara arabic",
                              "hi": "hin hindi", "tr": "tr tur turkish", "pl": "pl pol polish", "nl": "nl dut nld dutch", "sv": "sv swe swedish", "da": "da dan danish", "nb": "nb nor nob norwegian", "fi": "fi fin finnish",
                              "cs": "cs cze ces czech", "hu": "hu hun hungarian", "el": "el gre ell greek", "he": "he heb hebrew", "ro": "ro rum ron romanian", "uk": "uk ukr ukrainian"] {
            for w in words.split(separator: " ") { t[String(w)] = code }
        }
        return t
    }()

    /// 「.zh-CN」「.chs&eng」「.简体中文」→ BCP 47。双语的算中文；简体、繁体都写着的算简体
    static func language(_ s: Substring) -> String? {
        var got: [String] = []
        var word = ""
        func flush() {
            defer { word = "" }
            guard !word.isEmpty else { return }
            if word == "br", got.last == "pt" { got[got.count - 1] = "pt-BR" } else if let l = languages[word] { got.append(l) }
        }
        for c in s.lowercased().unicodeScalars {
            if isAlnum(c.value) { word.unicodeScalars.append(c); continue }
            flush()
            switch c {
            case "简", "簡": got.append("zh-Hans")
            case "繁": got.append("zh-Hant")
            case "中", "双", "雙", "国", "國": got.append("zh")
            case "英": got.append("en")
            case "日": got.append("ja")
            case "韩", "韓": got.append("ko")
            default: break
            }
        }
        flush()
        return ["zh-Hans", "zh-Hant", "zh"].first { got.contains($0) } ?? got.first
    }

    // MARK: 写给片库的接口看的文件名

    /// 详情页的规格、TMDB 的资料都从文件名里读。原来的名字读得出是哪一部就用原来的，
    /// 读不出的（movie.mkv、05.mkv、带广告的）写成「片名 (年份) 原来的名字」
    private static func label(_ name: String, _ r: Reading, _ title: String, _ names: [String], _ year: Int?, _ mark: (Int, Int)?, _ shelf: [String]) -> String {
        let clean = title.map { "[]{}()/\\|【】《》".contains($0) ? " " : String($0) }.joined().split(separator: " ").joined(separator: " ")
        let head = clean + (year.map { " (\($0))" } ?? "")
        let e = ext(name)
        if let (s, n) = mark {
            // 分集的名字只用来读规格
            if shelf.isEmpty, r.names.contains(where: names.contains) { return name }
            return ([head] + (s > 99 ? [] : ["S\(s < 10 ? "0" : "")\(s)E\(n < 10 ? "0" : "")\(n)"]) + shelf + [name]).joined(separator: " ")
        }
        let want = Set(names + [normal(clean)])
        // 录下来的电影：名字里那个日期是哪天录的，不是哪一年的片子，不写
        let taped = r.clock != nil && r.date.map { !normal(clean).contains(String($0)) } ?? false
        if !taped, shelf.isEmpty, reads(name, want, year) { return name }
        let long = ([head] + shelf + [name]).joined(separator: " ")
        if !taped, year != nil, reads(long, want, year) { return long }
        return ([head] + shelf + r.specs.filter { !$0.contains(" ") }).joined(separator: " ") + "." + e
    }

    /// 片库的接口（Worker 的 mtParse）和 App 的 FileName 照这个名字认得出是 names 里的哪一个吗。
    /// 它们：去掉方括号里的，按点、空格拆开，年份之前（没有年份的到第一个规格词）是片名，中文、外文分开各搜各的
    private static func reads(_ name: String, _ names: Set<String>, _ year: Int?) -> Bool {
        var out: [Unicode.Scalar] = [], depth = 0
        for c in stem(name).unicodeScalars {
            switch c {
            case "[", "{", "【", "〔": depth += 1; out.append(" ")
            case "]", "}", "】", "〕": depth = max(0, depth - 1)
            case "《", "》": out.append(" ")
            default: if depth == 0 { out.append(c) } else if isCJK(c.value) { return false }
            }
        }
        var s = ""
        s.unicodeScalars.append(contentsOf: out)
        let words = s.split { " ._+".contains($0) }.map(String.init).filter { $0 != "-" }
        func yearOf(_ w: String) -> Int? {
            guard w.utf8.count >= 4, w.utf8.count <= 10 else { return nil }
            let t = trimmed(w, "()（）[]")
            return t.utf8.count == 4 && w.unicodeScalars.count <= 6 ? Int(t).flatMap { (1900...latest).contains($0) ? $0 : nil } : nil
        }
        var cut = words.count, at: Int?
        for (i, w) in words.enumerated() where i > 0 {
            if yearOf(w) != nil { at = i } else if isSpec(w.lowercased()) || plainMark(w) { cut = i; break }
        }
        if let at { cut = at }
        guard at.flatMap({ yearOf(words[$0]) }) == year, cut > 0 else { return false }
        // App 自己拿最后一个像年份的数字当年份
        if let year, let last = words.last(where: { yearOf($0) != nil || Int($0).map { $0 >= 1920 && $0 <= 2049 && $0 > latest } ?? false }), yearOf(last) != year { return false }
        let head = words[..<cut]
        let han = head.filter { $0.unicodeScalars.contains { isCJK($0.value) } }.joined(separator: " ")
        let other = head.filter { !$0.unicodeScalars.contains { isCJK($0.value) } }.joined(separator: " ")
        return [han, other].allSatisfy { $0.isEmpty || names.contains(normal($0)) }
    }

    /// S01E05、E05、第 5 集
    private static func plainMark(_ w: String) -> Bool {
        let l = Array(w.lowercased().unicodeScalars)
        if l.first == "第", let e = l.last, "季集话話".unicodeScalars.contains(e) { return true }
        guard let f = l.first, f == "s" || f == "e", l.count > 1, l.count <= 9 else { return false }
        return l.dropFirst().allSatisfy { isDigit($0.value) || $0 == "e" || $0 == "p" || $0 == "s" || $0 == "-" } && l.contains { isDigit($0.value) }
    }
}
