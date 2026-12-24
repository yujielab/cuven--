import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 取流、字幕、报进度。
///
/// 平时只问一次：能直接取的给原文件（本机放、本机换封装），管理员限了码率的给服务器转码出来的 HLS。
/// 原文件本机放不了时才再问一次「只要转码的」（ExternalStream.convert）。问转码的不会让它开工，取了那份列表才开始
extension EmbyClient {
    // MARK: 取流

    func stream(_ file: ExternalFile) async throws -> ExternalStream {
        _ = try account()
        let key = file.key.split(separator: "~", maxSplits: 1).map(String.init)
        guard let item = file.item ?? key.first, !item.isEmpty else { throw ExternalError.notFound }
        // Jellyfin 上第一份的编号就是条目自己的。Emby 的不写就给全部，回来再挑
        let wanted = file.source ?? (key.count > 1 ? key[1] : kind == .jellyfin ? item : nil)

        // 不许转码的不提转码。.strm（清单里没有大小的）、光盘的文件夹先只问原文件：它们的码率、格式服务器常常说不准
        let image = file.container == "iso" && Self.opensDiscs
        let can = policy?.converts != false, apart = !image && (file.disc == true || file.container == "strm" || (file.size == nil && file.source != nil))
        let first: Ask = can && !apart ? .either : .original
        var p = try await playback(item, wanted, first), s = try await pick(p, item, wanted)
        // 默认的那条字幕它觉得放不了的，会不给原文件，或者把字烧进转码的画面里：说好不要字幕再问一次。选过哪条还是照头一次说的
        let picked = Self.picked(s), quiet = !isDirect(s) && (hls(s).map(Self.isBurning) ?? ((s.subtitle ?? -1) >= 0))
        if quiet, let p2 = try? await playback(item, wanted, first, Self.noText), let s2 = try? await pick(p2, item, wanted) { (p, s) = (p2, s2) }
        if Task.isCancelled { throw ExternalError.cancelled }

        let container = EmbyNaming.container(s), own = s.item ?? item, source = s.id ?? wanted
        if var list = listed(s, own, p.session) {
            list.entry = key.first
            (list.tracks, list.picked) = (Self.tracks(s), picked)
            if can { list.convert = ExternalConversion { try await conversion(item, source, Self.limit($0)) } }
            return list
        }
        var url: URL?, converted: URL?
        // 光盘的文件夹没有一份能直接放的影片；镜像是一份文件，里面的正片本机自己找（ExternalDisc）。
        // 管理员限了码率的照它说的办：Emby 这时只说不能直接取（SupportsDirectStream），SupportsDirectPlay 还是 true，DirectStreamUrl 写的就是转码的地址
        // Jellyfin 见了镜像一律说不能直接取，原文件照样给；限没限码率看转码的地址里写着多少，没给地址的看不出来，照它说的
        let direct = isDirect(s)
        if s.isDisc ? container == "iso" && Self.opensDiscs && (direct || kind == .jellyfin && s.transcode != nil && !Self.isLimited(s)) : direct {
            url = join(s.direct) ?? original(own, source, container)
        } else {
            converted = hls(s)
            if converted == nil, can, first == .original || s.isDisc {
                // 服务器忙，不是不给：照实说，过一会儿再来
                do { converted = try await conversion(item, source) } catch ExternalError.server(let c) where c != 500 { throw ExternalError.server(c) } catch {}
            }
            if Task.isCancelled { throw ExternalError.cancelled }
        }
        guard url != nil || converted != nil else { throw s.isDisc && !(container == "iso" && Self.opensDiscs) ? ExternalError.unsupported(container) : .noStream }
        // .strm：Jellyfin 12 以前转手时不认 Range，拖不了进度。它指的地址这边也连得上的（网盘多半是），直接去那儿取，它自家的客户端也这么做。
        // 本机放不了的格式不必：反正要转码
        if kind == .jellyfin, s.isRemote, Self.reads(s, container), let u = url, let there = s.path.flatMap({ URL(string: $0) }),
           ["http", "https"].contains(there.scheme?.lowercased() ?? ""), await !ranged(u, headers), await ranged(there, [:]) { url = there }
        // 直接给了别处的地址（网盘直链）：令牌不能带过去
        let mine = url.map { Self.origin($0) == URL(string: base).map(Self.origin) } ?? true
        var out = ExternalStream(url: url, headers: mine ? headers : [:], access: headers, container: container, size: Self.size(s), transcode: converted,
                                 subtitles: subtitles(s, own), playSession: p.session ?? ExternalStream.newSession(), item: own, source: source,
                                 duration: s.ticks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil },
                                 chapters: s.chapters.compactMap(\.chapter).sorted { $0.start < $1.start }, sounds: Self.sounds(s))
        out.entry = key.first
        (out.tracks, out.picked) = (Self.tracks(s), picked)
        if can, converted == nil { out.convert = ExternalConversion { try await conversion(item, source, Self.limit($0)) } }
        (out.hdr, out.rate) = (Self.isHDR(s), s.rate)
        // 直链写在回应里的，过期了只能再问一次
        if !mine, join(s.direct) == url { out.renew = { join(try await pick(try await playback(item, source, first, quiet ? Self.noText : [:]), item, source).direct) } }
        return out
    }

    private func isDirect(_ s: EmbySource) -> Bool { s.canDirect && (s.canStream || hls(s) == nil) }

    private static var noText: [String: Any] { ["SubtitleStreamIndex": -1] }

    /// 转码的地址里写着最多多少码率：比报给它的低一大截，是管理员限的
    private static func isLimited(_ s: EmbySource) -> Bool {
        let q = s.transcode.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name.lowercased() == "videobitrate" }?.value }
        return q.flatMap { Int($0) }.map { $0 < unlimited / 2 } ?? false
    }

    /// 转码的地址里点着哪条字幕：不是单独给的，就是烧进画面里
    private static func isBurning(_ u: URL) -> Bool {
        let q = URLComponents(url: u, resolvingAgainstBaseURL: true)?.queryItems
        return q?.first { $0.name.lowercased() == "subtitlestreamindex" }?.value.flatMap { Int($0) }.map { $0 >= 0 } ?? false
    }

    /// 镜像本机自己放得了；没带解码库的版本只好请服务器转
    static var opensDiscs: Bool = {
        #if canImport(CuvenVx)
        return true
        #else
        return false
        #endif
    }()

    /// 要哪一种：只要原文件，只要转码的，或者让服务器照管理员的规矩定
    private enum Ask { case original, converted, either }

    /// 只要转码的那一问；它不给是 nil。more：换音轨时要哪一条、从哪儿转起
    func conversion(_ item: String, _ source: String?, _ more: [String: Any] = [:]) async throws -> URL? {
        hls(try await pick(try await playback(item, source, .converted, more), item, source))
    }

    /// 一秒最多多少 bit（ExternalEase）
    static func limit(_ cap: Int?) -> [String: Any] { cap.map { ["MaxStreamingBitrate": $0] } ?? [:] }

    /// 画面是不是 HDR。服务器没写范围的（老的 Emby、没探过的）不知道
    private static func isHDR(_ s: EmbySource) -> Bool? {
        guard let r = s.streams.first(where: { $0.type == "Video" })?.range else { return nil }
        if ["hdr", "hlg", "dovi", "dolby", "hyperloggamma"].contains(where: { r.contains($0) }) { return true }
        return r.contains("sdr") ? false : nil
    }

    private func hls(_ s: EmbySource) -> URL? { s.transcode.flatMap { $0.lowercased().contains(".m3u8") ? join($0) : nil } }

    private func playback(_ item: String, _ source: String?, _ ask: Ask, _ more: [String: Any] = [:]) async throws -> EmbyPlayback {
        var profile = ask == .converted ? converting : Self.anything
        // 不带 CodecProfiles：原文件放不放得了由本机看，不用服务器替它判断
        if ask == .either { profile["TranscodingProfiles"] = converting["TranscodingProfiles"] }
        var body: [String: Any] = [
            "UserId": userId ?? "", "DeviceProfile": profile, "MaxStreamingBitrate": Self.unlimited,
            "EnableDirectPlay": ask != .converted, "EnableDirectStream": ask != .converted, "EnableTranscoding": ask != .original,
            "AllowVideoStreamCopy": true, "AllowAudioStreamCopy": true, "IsPlayback": true,
        ]
        // 转码的不写的话，默认的图形字幕会被烧进画面里。要原文件时不写：写了，它就不说人在别的客户端里选过哪条字幕了
        if ask == .converted { body.merge(Self.noText) { $1 } }
        body["MediaSourceId"] = source
        body.merge(more) { $1 }
        // 两处都写：有的版本只看设备说自己最多收多少
        if let cap = more["MaxStreamingBitrate"] {
            profile["MaxStreamingBitrate"] = cap
            body["DeviceProfile"] = profile
        }
        // Emby 前面的反代多半只看网址认人、认客户端；网址里没有令牌的，有的会把服务器自己的钥匙写进给我们的地址
        let who = kind == .jellyfin ? [] : [("UserId", userId ?? ""), ("X-Emby-Client", device.client), ("X-Emby-Device-Name", device.name), ("X-Emby-Device-Id", device.id),
                                            ("X-Emby-Client-Version", device.version), ("X-Emby-Token", token ?? "")]
        do {
            return try Self.decode(try await call("POST", "/Items/\(Self.escape(item))/PlaybackInfo", who, body: body, timeout: 60, turns: 2, brisk: true))
        } catch let e as ExternalError where e == .server(500) || e == .badResponse {
            // 条目已经没了的：Emby 回 500，Jellyfin 10.8 回 400。按编号找一遍，找不到才是没了
            if try await entry(item) == nil { throw ExternalError.notFound }
            throw e
        }
    }

    /// 肯不肯给中间的一段。不肯的会从头给整份：收够几 KB 就断开
    private func ranged(_ u: URL, _ headers: [String: String]) async -> Bool {
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        return (try? await transport.send(r, limit: 4096))?.1.statusCode == 206
    }

    private func pick(_ p: EmbyPlayback, _ item: String, _ wanted: String?) async throws -> EmbySource {
        switch p.error {
        // 只问原文件时，光盘也带着这个码：来源还在就接着看
        case nil, "NoCompatibleStream": break
        case "RateLimitExceeded", "PlanLimitExceeded": throw ExternalError.limited
        default: throw ExternalError.refused
        }
        if let s = p.sources.first(where: { $0.id == wanted }) ?? p.sources.first(where: { $0.item == item }) ?? p.sources.first { return s }
        throw await missing(item, wanted)
    }

    /// 一份都没给：那一份没了（换了文件、合并的版本拆开了），和还在、只是服务器拿不出能放的，它说的一样。按编号看一眼
    private func missing(_ item: String, _ wanted: String?) async -> ExternalError {
        do {
            guard let i = try await entry(item, [("Fields", "MediaSources,AlternateMediaSources")]) else { return .notFound }
            let there = i.sources.compactMap(\.id)
            return there.isEmpty || wanted.map(there.contains) ?? true ? .noStream : .notFound
        } catch { return error as? ExternalError == .notFound ? .notFound : .noStream }
    }

    /// 按编号找一个条目，没有是 nil。仿 Emby 接口的有的不认 Ids，回的是不相干的一批：编号对不上的不算，单独取它
    private func entry(_ id: String, _ more: [(String, String)] = []) async throws -> EmbyItem? {
        let p: EmbyPage = try Self.decode(try await call("GET", try items(), user([("Ids", id)] + more)))
        if let i = p.items.first(where: { $0.id == id }) { return i }
        guard p.count > 0 else { return nil }
        return kind == .jellyfin ? p.items.first : try await single(id, more)
    }

    /// 单独取一个条目（Emby），没有是 nil
    func single(_ id: String, _ more: [(String, String)] = []) async throws -> EmbyItem? {
        do { return try Self.decode(try await call("GET", "/Users/\(try account())/Items/\(Self.escape(id))", more)) } catch ExternalError.notFound { return nil }
    }

    /// 服务器给了直接取的地址就用它的：Emby 前面的反代常常只认这一条，把它跳到网盘直链上
    private func original(_ item: String, _ source: String?, _ container: String) -> URL? {
        let tail = container == "strm" ? "" : "." + container
        return URL(string: "\(base)/Videos/\(Self.escape(item))/stream\(tail)?static=true" + (source.map { "&\(kind == .jellyfin ? "m" : "M")ediaSourceId=\(Self.escape($0))" } ?? ""))
    }

    /// 服务器写的地址从 / 开始，多半不带反代、/emby 那一段前缀（base 里有），也有带的
    func join(_ s: String?) -> URL? {
        guard let s, !s.isEmpty else { return nil }
        if let r = s.range(of: "://"), s[..<r.lowerBound].allSatisfy({ $0.isLetter }) {
            return ["http", "https"].contains(s[..<r.lowerBound].lowercased()) ? URL(string: s) : nil
        }
        let path = s.hasPrefix("/") ? s : "/" + s
        // 「https://m.example.com」和后面的「/jf」
        let host = base.range(of: "://").map { base[$0.upperBound...].firstIndex(of: "/") ?? base.endIndex } ?? base.endIndex, prefix = base[host...].lowercased()
        return URL(string: (!prefix.isEmpty && path.lowercased().hasPrefix(prefix + "/") ? String(base[..<host]) : base) + path)
    }

    private static func origin(_ u: URL) -> String {
        let scheme = (u.scheme ?? "").lowercased(), host = (u.host ?? "").lowercased()
        return "\(scheme)://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(u.port ?? (scheme == "https" ? 443 : 80))"
    }

    // MARK: 报给服务器的「能放什么」

    static let unlimited = 400_000_000

    /// 要原文件的：什么都说能放，格式由本机自己看。字幕也得都说会，不然 Jellyfin 为了一条字幕就不给原文件
    private static var anything: [String: Any] {
        let subs = ["srt", "subrip", "ass", "ssa", "vtt", "webvtt", "pgssub", "pgs", "hdmv_pgs_subtitle", "sup", "dvdsub", "dvd_subtitle", "dvbsub", "dvb_subtitle", "xsub", "vobsub", "idx", "sub", "mov_text", "tx3g", "text", "ttml", "eia_608", "microdvd"]
        return ["Name": "Cuven", "MaxStreamingBitrate": unlimited, "MaxStaticBitrate": unlimited, "DirectPlayProfiles": [["Type": "Video"]],
                "TranscodingProfiles": [Any](), "CodecProfiles": [Any](),
                "SubtitleProfiles": subs.flatMap { [["Format": $0, "Method": "Embed"], ["Format": $0, "Method": "External"]] }]
    }

    /// 要转码的：播放器认得的 HLS。H.264、HEVC 的画面原样留着，只换封装、转声音；别的才重新编码
    private var converting: [String: Any] {
        func only(_ what: String, _ how: String, _ value: String) -> [String: Any] { ["Condition": how, "Property": what, "Value": value, "IsRequired": false] }
        var hevc = [only("VideoProfile", "EqualsAny", "main|main 10"), only("VideoLevel", "LessThanEqual", "186")]
        // 这一项 Emby 没有
        if kind == .jellyfin { hevc.append(only("VideoRangeType", "EqualsAny", "SDR|HDR10|HDR10Plus|HLG|DOVI|DOVIWithHDR10|DOVIWithHLG|DOVIWithSDR|DOVIWithHDR10Plus")) }
        return ["Name": "Cuven", "MaxStreamingBitrate": Self.unlimited, "MaxStaticBitrate": Self.unlimited, "DirectPlayProfiles": [Any](),
                "TranscodingProfiles": [["Type": "Video", "Context": "Streaming", "Protocol": "hls", "Container": kind == .jellyfin ? "mp4" : "m4s,ts",
                                         "VideoCodec": "h264,hevc", "AudioCodec": "eac3,ac3,aac", "MaxAudioChannels": "6", "MinSegments": 2, "BreakOnNonKeyFrames": true] as [String: Any]],
                "CodecProfiles": [["Type": "Video", "Codec": "h264", "Conditions": [only("VideoProfile", "EqualsAny", "high|main|baseline|constrained baseline"),
                                                                                    only("VideoLevel", "LessThanEqual", "52")]] as [String: Any],
                                  ["Type": "Video", "Codec": "hevc", "Conditions": hevc]],
                "SubtitleProfiles": ["vtt", "srt", "ass", "ssa"].map { ["Format": $0, "Method": "External"] }]
    }

    /// 转发分段列表时先过这一道。Emby 转出来的 fMP4（原样留着 HEVC 的那种）最后一段永远拿不到：它不知道那一段写完了，
    /// 4.10 一直不回，4.8 回 500，4.7 回空的，播放器就停在片尾转圈，等不到「放完了」。去掉它，片子早几秒（不到 6 秒）结束；别的列表原样回来
    static func trimmed(_ list: String) -> String {
        var lines = list.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.contains(where: { $0.hasPrefix("#EXT-X-MAP:") }), lines.contains(where: { $0.hasPrefix("#EXT-X-ENDLIST") }) else { return list }
        let parts = lines.indices.filter { !lines[$0].isEmpty && !lines[$0].hasPrefix("#") }
        // 「.m4s」只有 Emby 这么叫，Jellyfin 的是 .mp4
        guard parts.count > 1, let last = parts.last, lines[last].prefix(while: { $0 != "?" }).hasSuffix(".m4s"),
              let from = lines[..<last].lastIndex(where: { $0.hasPrefix("#EXTINF:") }), from > parts[parts.count - 2] else { return list }
        lines.removeSubrange(from...last)
        return lines.joined(separator: "\n")
    }

    // MARK: 字幕

    /// 这个封装、这种画面，本机多半自己放得了
    private static func reads(_ s: EmbySource, _ container: String) -> Bool {
        #if canImport(CuvenVx)
        return true
        #else
        let v = s.streams.first { $0.type == "Video" }?.codec
        return ["mkv", "webm", "mp4", "m4v", "mov"].contains(container) && (v == nil || ["h264", "hevc", "av1", "avc", "h265"].contains(v ?? ""))
        #endif
    }

    /// 外挂的在前。文件里带的也给，做上记号（isEmbedded）：本机自己放时从文件里读，不去取它们（服务器要把整部片读一遍才抽得出来）；
    /// 放转码的那一份时画面里没有它们，才用得着。图形字幕只给外挂的 .sup：本机认字；别的（文件里带的、VobSub）没有文字，不给
    func subtitles(_ s: EmbySource, _ item: String) -> [ExternalStreamSubtitle] {
        guard let source = s.id else { return [] }
        let film = EmbyNaming.stem(s.path)
        var out: [ExternalStreamSubtitle] = [], embedded: [ExternalStreamSubtitle] = []
        for t in s.streams where t.type == "Subtitle" {
            guard let n = t.index, n >= 0, let ext = Self.format(t), (t.isExternal ? out : embedded).count < 60 else { continue }
            // 按它原来的格式要：转成别的，样式、定位的标记会留在字里
            let path = "/Videos/\(Self.escape(item))/\(Self.escape(source))/Subtitles/\(n)/0/Stream.\(ext)"
            guard let u = URL(string: base + path + (t.isExternal ? "" : "#" + ExternalStreamSubtitle.embedded)) else { continue }
            // 「片名.简体&英文.ass」中间那一截：服务器多半只认得标准的语言代码
            let name = t.isExternal ? EmbyNaming.stem(t.path) : ""
            let extra = !film.isEmpty && name.lowercased().hasPrefix(film.lowercased()) ? String(name.dropFirst(film.count)) : ""
            let one = ExternalStreamSubtitle(url: u, ext: ext, lang: EmbyNaming.language(t.language, hints: [t.title, extra]),
                                             name: EmbyNaming.label(t.title) ?? EmbyNaming.label(extra), forced: t.isForced, isDefault: t.isDefault,
                                             isHearing: t.isHearing || Self.hearing(t.title) || Self.hearing(extra), index: n)
            if t.isExternal { out.append(one) } else { embedded.append(one) }
        }
        return out + embedded
    }

    private static func format(_ t: EmbyTrack) -> String? {
        // 先看编码名：4.8 把外挂的 .sup 也说成是文字的，按 srt 去要是空的
        switch t.codec {
        case "sup", "pgs", "pgssub", "hdmv_pgs_subtitle": return t.isExternal ? "sup" : nil
        case "sub", "idx", "vobsub", "dvdsub", "dvd_subtitle", "dvbsub", "dvb_subtitle", "xsub": return nil
        case "srt", "subrip", "mov_text", "text", "tx3g": return "srt"
        case "ass": return "ass"
        case "ssa": return "ssa"
        case "vtt", "webvtt": return "vtt"
        default: return t.isText ? "srt" : nil        // 冷门的文字格式，服务器会换
        }
    }

    // MARK: 报进度

    enum PlaybackEvent: Sendable { case started, progress, stopped }

    /// 在放、放到哪儿、停了：别的客户端能接着看。放转码的那一份时，传进来的 stream 里 url 是 nil。
    /// length：播放器量出来的片长。报上去了是 nil，没报上去的是原因。
    /// 条目报片库里的那个（entry）：几个版本各有编号的，报版本自己的，片库里那一部还是「没看过」。
    /// audio、subtitle：正在放的是服务器上的第几条（字幕关着是 -1）；对不准的是 nil，不写
    @discardableResult
    func report(_ event: PlaybackEvent, stream: ExternalStream, position: Double, paused: Bool, length: Double? = nil, audio: Int? = nil, subtitle: Int? = nil) async -> ExternalError? {
        guard let item = stream.entry ?? stream.item, (try? account()) != nil else { return .signIn }
        // 真的在放转码的那一份才有：停的时候叫服务器别转了
        let used = stream.url == nil ? Self.session(stream.transcode) : nil
        let at = position.isFinite ? min(max(position, 0), 10_000_000) : 0
        var body: [String: Any] = ["ItemId": item, "IsPaused": paused, "CanSeek": true, "PositionTicks": Int64(at * 10_000_000)]
        body["MediaSourceId"] = stream.source
        body["AudioStreamIndex"] = audio
        body["SubtitleStreamIndex"] = subtitle
        body["PlaySessionId"] = used ?? stream.playSession
        // 服务器自己不知道片长的（.strm）靠它算看没看完：没有的话，放十分钟就标成看完了。边转边放的，播放器量的可能不全，先用整部的
        if event != .stopped, let l = (stream.url == nil ? [stream.duration, length] : [length, stream.duration]).compactMap({ $0 }).first(where: { $0.isFinite && $0 > 0 }) {
            body["RunTimeTicks"] = Int64(min(l, 10_000_000) * 10_000_000)
        }
        // 原样取文件的，两家的叫法不一样
        body["PlayMethod"] = stream.url == nil ? "Transcode" : kind == .jellyfin ? "DirectPlay" : "DirectStream"
        var path = "/Sessions/Playing"
        switch event {
        case .started: break
        case .progress:
            path += "/Progress"
            // 刚打开、还没跳到上次的位置：报 0 会把服务器上记着的位置冲掉。不写位置就只是报个「还在」
            if at < 1 { body["PositionTicks"] = nil }
        case .stopped:
            path += "/Stopped"
            // 没放起来就关了的：同上；不写位置的话 Jellyfin 会当成看完了，要用 Failed
            if at < 1 { body["Failed"] = true }
        }
        // 关播放器时，调用方的任务常常已经取消了：这几条照样要发出去
        let last = body, to = path
        return await Task { () -> ExternalError? in
            var wrong: ExternalError?
            do { try await self.call("POST", to, body: last, timeout: 15) } catch { wrong = error as? ExternalError ?? .unreachable }
            if event == .stopped, let used { _ = try? await self.call("DELETE", "/Videos/ActiveEncodings", [("deviceId", self.device.id), ("playSessionId", used)], timeout: 15) }
            return wrong
        }.value
    }

    /// 转码那一份自己的会话编号写在它的地址里
    private static func session(_ u: URL?) -> String? {
        guard let u, let q = URLComponents(url: u, resolvingAgainstBaseURL: true)?.queryItems else { return nil }
        return q.first { ["playsessionid", "x-plex-session-identifier"].contains($0.name.lowercased()) }?.value
    }
}

extension ExternalStreamSubtitle {
    fileprivate static let embedded = "embedded"
    /// 片子文件里带的（服务器抽出来的），不是外挂的
    var isEmbedded: Bool { url.fragment == Self.embedded }
}
