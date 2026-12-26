import Foundation

/// Emby / Jellyfin 给的一份文件叫什么。App 里的规格（4K、杜比视界、音轨）都从文件名里读（FileName.specs、MediaSpec），
/// 所以名字里没写的，照服务器探出来的音视频轨补上，用词要让那两处都认得出
enum EmbyNaming {
    private static let videos: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm", "ts", "m2ts", "mts", "avi", "wmv", "flv", "mpg", "mpeg", "vob", "iso", "rm", "rmvb",
                                              "3gp", "asf", "ogm", "divx", "f4v"]

    // MARK: 封装

    /// 小写的扩展名。服务器给的有时是 ffprobe 的原话（「mov,mp4,m4a,3gp,3g2,mj2」）。.strm 没探过的不知道是什么：strm
    static func container(_ s: EmbySource) -> String {
        if s.isDisc { return ["dvd", "hddvd"].contains(s.container ?? "") ? "vob" : ext(s.path) == "iso" || s.container == "iso" ? "iso" : "m2ts" }
        let e = ext(s.path)
        if videos.contains(e) { return e }
        let c = (s.container ?? "").split(separator: ",").map(String.init)
        if c.contains("mp4") { return "mp4" }
        let names = ["matroska": "mkv", "quicktime": "mov", "mpegts": "ts", "mpeg-ts": "ts", "bdav": "m2ts"]
        return c.first.map { names[$0] ?? $0 }.flatMap { ok($0) ? $0 : nil } ?? (s.isRemote || e == "strm" ? "strm" : "mkv")
    }

    /// 要拼进地址里的：只收字母数字
    private static func ok(_ s: String) -> Bool { !s.isEmpty && s.utf8.count <= 8 && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil) } }

    /// 路径最后一截。Windows 上的服务器给的是反斜杠；.strm 指的是网址，后面跟着签名
    static func last(_ path: String?) -> String {
        guard var p = path?[...] else { return "" }
        if p.contains("://"), !p.hasPrefix("smb"), let q = p.firstIndex(where: { $0 == "?" || $0 == "#" }) { p = p[..<q] }
        return p.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
    }

    private static func ext(_ path: String?) -> String {
        let n = last(path)
        guard let i = n.lastIndex(of: "."), i > n.startIndex else { return "" }
        return n[n.index(after: i)...].lowercased()
    }

    /// 不带扩展名的文件名
    static func stem(_ path: String?) -> String {
        let n = last(path), e = ext(path)
        return e.isEmpty ? n : String(n.dropLast(e.count + 1))
    }

    // MARK: 文件名

    /// label：「片名」「剧名 S01E02」，服务器没给出能用的名字时拿它拼
    static func file(_ s: EmbySource, label: String, year: Int?) -> String {
        // .strm 指的网址最后一截常常没有意义（/d/12345），用 .strm 自己的名字
        file(s.isRemote ? "" : last(s.path), s, container(s), s.name ?? "", label, year, missing: s.streams, nil, nil)
    }

    /// 列表里的一条，没问音视频轨：只有条目自己的路径（.strm 的是它自己的名字）和分辨率
    static func file(_ i: EmbyItem, label: String, year: Int?) -> String {
        guard let s = i.own else { return compose("", label, year) + ".mkv" }
        let name = last(s.path)
        return file(ext(name) == "strm" ? String(name.dropLast(5)) : name, s, container(s), "", label, year, missing: [], i.width, i.height)
    }

    private static func file(_ name: String, _ s: EmbySource, _ container: String, _ own: String, _ label: String, _ year: Int?,
                             missing tracks: [EmbyTrack], _ width: Int?, _ height: Int?) -> String {
        var stem = name
        let e = ext(stem)
        if videos.contains(e) || ["bdmv", "ifo"].contains(e) || !e.isEmpty && e == s.container { stem = String(stem.dropLast(e.count + 1)) }
        if ["", "bdmv", "video_ts", "index", "stream"].contains(stem.lowercased()) || !stem.isEmpty && stem.allSatisfy(\.isNumber) {
            stem = compose(own, label, year)
        }
        stem = String(stem.prefix(240))
        var words = missing(stem, tracks, width, height)
        // 立体片名字里没写的补上：左右拼的 SBS，上下拼的 HOU（MediaSpec 认这两个）
        if let d = s.depth, stereo.firstMatch(in: stem + ".", range: NSRange((stem + ".").startIndex..., in: stem + ".")) == nil { words.append(d.contains("TopAndBottom") ? "3D HOU" : "3D SBS") }
        return stem + (words.isEmpty ? "" : " " + words.joined(separator: " ")) + "." + container
    }

    /// 不给看路径的服务器：媒体源的名字常常就是文件名；几个版本时可能只是「1080p」
    private static func compose(_ name: String, _ label: String, _ year: Int?) -> String {
        func bare(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let own = clean(name), head = clean(label) + (year.map { " (\($0))" } ?? "")
        let n = bare(own), l = bare(label)
        if !n.isEmpty, !l.isEmpty && n.contains(l) || year.map({ n.contains(String($0)) }) ?? false { return own }
        return own.isEmpty || clean(label).isEmpty ? (own.isEmpty ? head : own) : head + " " + own
    }

    private static func clean(_ s: String) -> String {
        s.map { "/\\\n\r\t".contains($0) ? " " : String($0) }.joined().split(separator: " ").joined(separator: " ")
    }

    // MARK: 规格

    private static func rule(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: "(?i)" + p) }
    // 只算 FileName.specs 和 MediaSpec 都认得的写法：「[4K]」只有一处认，照样补上 2160p
    private static let resolution = rule("(?<![0-9])(4320p|2160p|1080[pi]|720p|576p|480p|uhd(?![0-9a-z]))|[. _-][48]k[. _-]")
    private static let dolby = rule("(?<![a-z])(dovi|dolby[ ._]?vision)(?![a-z])|[. _-]dv2?[. _-]")
    private static let plus = rule("hdr10(\\+|plus)")
    private static let hdr = rule("(?<![a-z])hdr10(?![a-z])|[. _-]hdr[. _-]")
    private static let hlg = rule("[. _-]hlg[. _-]")
    private static let codec = rule("x26[45]|hevc|avc|h[. ]?26[45]|[. _-]av1[. _-]|vc-?1|mpeg-?[24]|xvid|divx|vp9")
    private static let audio = rule("truehd|atmos|dts|ddp|dd\\+|ac-?3|[. _-]dd[. _-]?[257][. ][01]|flac|aac|opus|pcm|mp3")
    private static let atmos = rule("atmos")
    private static let stereo = rule("[. _-](?:(?:h|f|half|full)[-_. ]?)?(?:sbs|hou|tab|ou)[. _\\-\\])]")

    /// 名字里没写、探出来却有的那几个词。没有音视频轨的只补分辨率
    static func missing(_ stem: String, _ tracks: [EmbyTrack], _ width: Int? = nil, _ height: Int? = nil) -> [String] {
        // 前后都当有分隔符：名字的末尾后面跟着「.mkv」
        let n = " " + stem + ".", all = NSRange(n.startIndex..., in: n)
        func has(_ r: NSRegularExpression) -> Bool { r.firstMatch(in: n, range: all) != nil }
        var out: [String] = []
        if let v = tracks.first(where: { $0.type == "Video" && !["mjpeg", "png", "bmp"].contains($0.codec) }) {
            if !has(resolution), let r = lines(v.width, v.height) { out.append(r) }
            if isDolbyVision(v) {
                if !has(dolby) { out.append("DV") }
                if isPlus(v), !has(plus) { out.append("HDR10+") }
            } else if isPlus(v) {
                if !has(plus) { out.append("HDR10+") }
            } else if v.range.contains("hlg") || v.range.contains("hyperloggamma") {
                if !has(hlg) { out.append("HLG") }
            } else if v.range.contains("hdr"), !has(hdr), !has(plus), !has(dolby) { out.append("HDR") }
            let names = ["hevc": "HEVC", "h265": "HEVC", "h264": "H.264", "avc": "H.264", "av1": "AV1", "vc1": "VC-1", "mpeg2video": "MPEG-2", "vp9": "VP9"]
            if !has(codec), let c = names[v.codec] { out.append(c) }
        } else if !has(resolution), let r = lines(width, height) {
            out.append(r)
        }
        let sounds = tracks.filter { $0.type == "Audio" }
        if let a = sounds.max(by: { rank($0) < rank($1) }) {
            if !has(audio) { out.append(contentsOf: sound(a)) } else if a.sound.contains("atmos"), !has(atmos) { out.append("Atmos") }
        }
        return out
    }

    private static func lines(_ width: Int?, _ height: Int?) -> String? {
        guard let a = width, let b = height, a > 0, b > 0 else { return nil }
        // 宽银幕的片子高度不足数（3840×1600 也是 4K），竖着拍的反过来
        let w = max(a, b), h = min(a, b)
        if w >= 7000 || h >= 4000 { return "4320p" }
        if w >= 3200 || h >= 2000 { return "2160p" }
        if w >= 1800 || h >= 1000 { return "1080p" }
        if w >= 1200 || h >= 700 { return "720p" }
        return h > 480 ? "576p" : "480p"
    }

    static func isDolbyVision(_ v: EmbyTrack) -> Bool {
        v.range.contains("dovi") && !v.range.contains("doviinvalid") || v.range.contains("dolbyvision") || v.range.contains("dolby vision")
    }
    private static func isPlus(_ v: EmbyTrack) -> Bool { v.range.contains("hdr10plus") || v.range.contains("hdr10+") || v.range.contains("hdr 10+") }

    /// 几条音轨里规格最高的写进名字，和发布组起名的习惯一样；一样高的取前面那条
    private static func rank(_ a: EmbyTrack) -> Int {
        let high = a.sound.contains("atmos") || isDTSX(a)
        let r: Int
        switch a.codec {
        case "truehd": r = high ? 9 : 7
        case "dts", "dca": r = high ? 9 : isMaster(a) ? 6 : isHigh(a) ? 4 : 2
        case "eac3": r = high ? 8 : 3
        case "flac", "alac": r = 5
        case let c where c.hasPrefix("pcm"): r = 5
        case "ac3": r = 2
        default: r = 1
        }
        return r * 100 + min(max(a.channels ?? 0, 0), 16)
    }

    private static func isDTSX(_ a: EmbyTrack) -> Bool { a.codec.hasPrefix("d") && ["dts:x", "dtsx", "dts-x"].contains { a.sound.contains($0) } }
    private static func isMaster(_ a: EmbyTrack) -> Bool { ["dts-hd ma", "master audio", "dts-hdma"].contains { a.sound.contains($0) } }
    private static func isHigh(_ a: EmbyTrack) -> Bool { a.sound.contains("dts-hd") || a.sound.contains("dts-hra") }

    private static func sound(_ a: EmbyTrack) -> [String] {
        let ch: String
        switch a.channels ?? 0 {
        case 2: ch = "2.0"
        case 3: ch = "2.1"
        case 4: ch = "4.0"
        case 6: ch = "5.1"
        case 7: ch = "6.1"
        case 8...: ch = "7.1"
        default: ch = ""
        }
        func plain(_ s: String) -> [String] { ch.isEmpty ? [s] : [s, ch] }
        let more = a.sound.contains("atmos") ? ["Atmos"] : []
        switch a.codec {
        case "truehd": return ["TrueHD"] + more + (ch.isEmpty ? [] : [ch])
        case "eac3": return ["DDP" + ch] + more
        case "ac3": return [ch.isEmpty ? "AC3" : "DD" + ch]
        case "dts", "dca": return plain(isDTSX(a) ? "DTS-X" : isMaster(a) ? "DTS-HD MA" : isHigh(a) ? "DTS-HD HRA" : "DTS")
        case "flac": return plain("FLAC")
        case "alac": return plain("ALAC")
        case "aac": return plain("AAC")
        case "opus": return plain("Opus")
        case "mp3": return plain("MP3")
        case let c where c.hasPrefix("pcm"): return plain("LPCM")
        default: return []
        }
    }

    // MARK: 片名

    private static let tags = rule("[\\[{(](?:tmdb|imdb|tvdb|douban|anidb|bangumi)(?:id)?[-= ][^\\]})]*[\\]})]")
    private static let tmdb = rule("[\\[{(]tmdb(?:id)?[-= ]([0-9]{1,9})[\\]})]")

    /// 服务器没认出来的片子，片名就是文件夹、文件的名字：去掉编号、末尾的年份，点换成空格。TMDB 要靠它和年份才认得回来
    static func title(_ raw: String?, year: Int?) -> (title: String, year: Int?) {
        var t = raw ?? "", y = year.flatMap { (1870...2200).contains($0) ? $0 : nil }
        t = tags.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ").trimmingCharacters(in: .whitespaces)
        if t.count > 7, let open = t.last == ")" ? t.lastIndex(of: "(") : t.last == "）" ? t.lastIndex(of: "（") : nil, open > t.startIndex {
            let inside = t[t.index(after: open)...].dropLast()
            if inside.count == 4, let n = Int(inside), (1870...2200).contains(n), y == nil || y == n {
                y = n
                t = t[..<open].trimmingCharacters(in: .whitespaces)
            }
        }
        if !t.contains(" ") {
            let parts = t.split(whereSeparator: { $0 == "." || $0 == "_" })
            // 「S.W.A.T.」本来就这么写
            if parts.count >= 3, parts.filter({ $0.count > 1 }).count >= 2 { t = parts.joined(separator: " ") }
        }
        return (t, y)
    }

    /// Jellyfin 10.11 及以前，一部片不当头的那个版本没有自己的片名，写的是文件名（「Dune (2021) - 1080p」）。
    /// 几个版本的文件都叫「文件夹名 - 哪一版」：取文件夹名；列表里不给路径，照「片名 (年份) - 哪一版」的写法看
    static func shared(_ name: String?, _ path: String?) -> String? {
        guard let name else { return nil }
        guard let path, let cut = path.lastIndex(where: { $0 == "/" || $0 == "\\" }) else {
            guard let m = versioned.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)), let r = Range(m.range(at: 1), in: name) else { return nil }
            return String(name[r])
        }
        let folder = last(String(path[..<cut]))
        return !folder.isEmpty && name.count > folder.count && name.hasPrefix(folder) ? folder : nil
    }

    private static let versioned = try! NSRegularExpression(pattern: #"^(.+ \((?:18|19|20|21)\d\d\)(?: *[\[{][^\]}]*[\]}])*) +- +.+$"#)

    /// 文件夹、文件名末尾写着的年份：没有资料的剧，Jellyfin 不给年份
    static func year(in path: String?) -> Int? { title(last(path), year: nil).year ?? title(stem(path), year: nil).year }

    /// 文件夹名里写着、服务器自己没认的 TMDB 编号（Plex 的写法 {tmdb-438631}）
    static func tmdb(in path: String?) -> Int? {
        guard let p = path, let m = tmdb.matches(in: p, range: NSRange(p.startIndex..., in: p)).last, let r = Range(m.range(at: 1), in: p) else { return nil }
        return Int(p[r])
    }

    // MARK: 语言

    private static let codes: [String: String] = {
        let list = "eng:en jpn:ja kor:ko fre:fr fra:fr ger:de deu:de spa:es ita:it por:pt rus:ru tha:th vie:vi ara:ar hin:hi ind:id may:ms msa:ms dut:nl nld:nl swe:sv "
            + "dan:da nor:no nob:nb fin:fi pol:pl tur:tr ukr:uk heb:he hun:hu cze:cs ces:cs gre:el ell:el rum:ro ron:ro bul:bg hrv:hr srp:sr slo:sk slk:sk slv:sl est:et "
            + "lav:lv lit:lt ice:is isl:is cat:ca per:fa fas:fa tam:ta tel:te ben:bn urd:ur tgl:fil khm:km lao:lo mon:mn bur:my mya:my tib:bo bod:bo kaz:kk lat:la "
            + "baq:eu eus:eu glg:gl jp:ja kr:ko english:en japanese:ja korean:ko"
        return Dictionary(list.split(separator: " ").map { p in (String(p.prefix { $0 != ":" }), String(p.drop { $0 != ":" }.dropFirst())) }) { a, _ in a }
    }()

    /// 服务器写的语言（eng、chi、zh-CN…）换成 BCP 47。只写了「中文」的、没写的，从标题和文件名里那一截（hints）认；
    /// 分不出繁简的是 zh，什么都认不出是 nil
    static func language(_ code: String?, hints: [String?]) -> String? {
        let c = (code ?? "").lowercased().replacingOccurrences(of: "_", with: "-"), first = String(c.prefix { $0 != "-" })
        let isChinese = ["zh", "zho", "chi", "cmn", "chs", "cht", "cn"].contains(first)
        if first == "yue" { return "yue" }
        if !isChinese {
            if let known = codes[first] { return known }
            if (2...3).contains(first.count), !["und", "mul", "zxx", "mis"].contains(first), first.unicodeScalars.allSatisfy({ $0.isASCII && $0.properties.isAlphabetic }) {
                let region = c.split(separator: "-").dropFirst().first.map(String.init) ?? ""
                return region.count == 2 ? first + "-" + region.uppercased() : first
            }
        }
        // 写的不是代码的也在这儿认：老的 Emby 把文件名里那一截原样放在语言里（「简体&英文」）
        let text = ([code] + hints).compactMap { $0?.lowercased() }.joined(separator: " ")
        let words = Set(text.split { !($0.isLetter || $0.isNumber) }.map(String.init))
        func any(_ l: String) -> Bool { l.split(separator: " ").contains { words.contains(String($0)) } }
        if text.contains("简") || text.contains("簡") || any("chs sc cn gb gbk gb2312 hans simplified zhs") { return "zh-Hans" }
        if text.contains("繁") || any("cht tc tw hk big5 hant traditional zht") { return "zh-Hant" }
        if isChinese || text.contains("中") || text.contains("国语") || any("zh chi zho chinese") { return any("sg") ? "zh-Hans" : any("mo") ? "zh-Hant" : "zh" }
        if text.contains("英") || any("en eng english") { return "en" }
        // 别的缩写不拿来猜：may、per、cat 也是普通的英文词
        return ["jpn", "jp", "japanese", "kor", "kr", "korean", "fre", "fra", "ger", "deu", "spa", "ita", "por", "rus", "tha", "vie"].first { words.contains($0) }.flatMap { codes[$0] }
    }

    private static let plain: Set<String> = ["simplified", "traditional", "chinese", "mandarin", "cantonese", "english", "japanese", "korean", "forced", "default", "foreign",
                                             "gb2312", "undefined", "subtitle", "subtitles", "external", "full"]

    /// 字幕自己的名字（「简体&英文」「导演评论」）。只写了语言代码、标记的（「chs」「zh-CN」「eng.forced」）不算：界面照语言写
    static func label(_ s: String?) -> String? {
        let t = clean(s ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " ._-[]()"))
        let words = t.lowercased().split { !($0.isLetter || $0.isNumber) }
        return words.allSatisfy({ plain.contains(String($0)) || $0.utf8.count <= 4 && $0.allSatisfy(\.isASCII) }) ? nil : String(t.prefix(80))
    }
}
