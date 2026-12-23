import Foundation

/// HLS 播放列表。地址都是相对的：v.m3u8、a<i>.m3u8（直通的音轨）、t<i>.m3u8（转码的音轨），字幕的由外面给
enum RemuxPlaylist {
    struct Subtitle: Sendable {
        var uri: String
        var lang: String
        var name: String
        var forced: Bool
        var hearingImpaired: Bool
        var isDefault: Bool
        /// 图形的，字是认出来的：有同样语言的文字字幕时让着它
        var picture = false
        var place = Place.own

        /// 片子自带的、放在旁边的、Cuven 在线找来的
        enum Place: Sendable { case own, beside, online }
    }

    /// 转码开着才列要转码的音轨
    static func master(_ index: RemuxIndex, transcoding: Bool, audioName: (RemuxIndex.Audio) -> String, subtitles: [Subtitle]) -> String {
        let v = index.video
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"], codecs = [v.codecs]
        let copies = index.audio.indices.filter { index.audio[$0].mode == .copy }
        let converted = transcoding ? index.audio.indices.filter { index.audio[$0].mode == .transcode } : []
        let main = defaultAudio(index, transcoding: transcoding)
        var names = Set<String>()
        for i in main.map({ m in [m] + copies.filter { $0 != m } + converted.filter { $0 != m } }) ?? [] {
            let a = index.audio[i]
            if let c = a.codecs, !codecs.contains(c) { codecs.append(c) }
            var at = ["TYPE=AUDIO", "GROUP-ID=\"aud\"", "LANGUAGE=\"\(attribute(a.lang))\"", "NAME=\"\(attribute(unique(audioName(a), &names)))\"",
                      "DEFAULT=\(i == main ? "YES" : "NO")", "AUTOSELECT=YES", "CHANNELS=\"\(a.joc.map { "\($0)/JOC" } ?? String(a.channels))\""]
            // 没有 URI = 就在视频分段里
            if i != index.muxed { at.append("URI=\"\(a.mode == .transcode ? "t" : "a")\(i).m3u8\"") }
            lines.append("#EXT-X-MEDIA:" + at.joined(separator: ","))
        }
        lines += media(subtitles)
        var info = ["BANDWIDTH=\(max(index.peakBandwidth, index.averageBandwidth, 1))", "AVERAGE-BANDWIDTH=\(max(index.averageBandwidth, 1))",
                    "CODECS=\"\(codecs.joined(separator: ","))\""]
        if let s = v.supplemental { info.append("SUPPLEMENTAL-CODECS=\"\(s)\"") }
        info.append("RESOLUTION=\(v.displayWidth)x\(v.height)")
        if let fps = v.fps, fps > 0 { info.append("FRAME-RATE=" + RemuxMath.fixed3(fps)) }
        info.append("VIDEO-RANGE=" + v.range)
        if main != nil { info.append("AUDIO=\"aud\"") }
        if !subtitles.isEmpty { info.append("SUBTITLES=\"sub\"") }
        info.append("CLOSED-CAPTIONS=NONE")
        lines += ["#EXT-X-STREAM-INF:" + info.joined(separator: ","), "v.m3u8"]
        return lines.joined(separator: "\n") + "\n"
    }

    /// 字幕的那几行（主列表里的 #EXT-X-MEDIA）
    static func media(_ subtitles: [Subtitle]) -> [String] {
        // 一组里只能有一条默认的；强制字幕由系统按语言自己挑
        let shown = subtitles.firstIndex { $0.isDefault && !$0.forced }
        var names = Set<String>()
        return subtitles.enumerated().map { i, s in
            var at = ["TYPE=SUBTITLES", "GROUP-ID=\"sub\"", "LANGUAGE=\"\(attribute(s.lang))\"", "NAME=\"\(attribute(unique(s.name, &names)))\"",
                      "DEFAULT=\(i == shown ? "YES" : "NO")", "AUTOSELECT=YES", "FORCED=\(s.forced ? "YES" : "NO")"]
            if s.hearingImpaired {
                at.append("CHARACTERISTICS=\"public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound\"")
            }
            at.append("URI=\"\(attribute(s.uri))\"")
            return "#EXT-X-MEDIA:" + at.joined(separator: ",")
        }
    }

    /// 服务器转码时列出来的一条音轨。uri 是 nil：就在画面的分段里
    struct Sound: Sendable {
        var uri: String?
        var lang: String
        var name: String
        var channels: Int?
        var isDefault: Bool
    }

    static func media(_ sounds: [Sound]) -> [String] {
        var names = Set<String>()
        return sounds.map { s in
            var at = ["TYPE=AUDIO", "GROUP-ID=\"aud\"", "LANGUAGE=\"\(attribute(s.lang))\"", "NAME=\"\(attribute(unique(s.name, &names)))\"",
                      "DEFAULT=\(s.isDefault ? "YES" : "NO")", "AUTOSELECT=YES"]
            if let c = s.channels, c > 0 { at.append("CHANNELS=\"\(c)\"") }
            if let u = s.uri { at.append("URI=\"\(attribute(u))\"") }
            return "#EXT-X-MEDIA:" + at.joined(separator: ",")
        }
    }

    /// 默认放哪条音轨：复用在视频分段里的那条；没有的（一条能直通的都没有，或者引擎拆的片子）从单独出的里头挑
    static func defaultAudio(_ index: RemuxIndex, transcoding: Bool) -> Int? {
        if let m = index.muxed { return m }
        let all = index.audio.indices.filter { index.audio[$0].mode == .copy || (transcoding && index.audio[$0].mode == .transcode) }
        return all.first { index.audio[$0].isDefault && !index.audio[$0].commentary } ?? all.first { !index.audio[$0].commentary } ?? all.first
    }

    /// 片库里的 MKV 默认打开哪条字幕：简体 > 没写简繁的中文 > 繁体 > 粤语；没有中文就都不打开。
    /// Cuven 找来了中文的，和片库的影片同一个先后（Stream_v25.js 的 hlsMaster）：自带的简体、中文 > 找来的 > 自带的繁体、粤语 > 旁边的（只当备用）。
    /// 除了找来的一条都没有：有英文就开英文
    static func preferredSubtitle(_ list: [Subtitle]) -> Int? {
        func chinese(_ s: Subtitle) -> Bool { s.lang.hasPrefix("zh") || s.lang.hasPrefix("yue") }
        let found = list.contains { $0.place == .online && chinese($0) }
        func rank(_ s: Subtitle) -> Int? {
            if s.place == .online { return chinese(s) ? 3 : nil }
            guard let r = ["zh-Hans": 1, "yue-Hans": 1, "zh": 2, "zh-Hant": 4, "yue-Hant": 4, "yue": 5][s.lang] else { return nil }
            return found && s.place == .beside ? r + 5 : r
        }
        func order(_ i: Int) -> (Int, Int, Int) { (rank(list[i]) ?? 99, list[i].picture ? 1 : 0, i) }
        return list.indices.filter { !list[$0].forced && rank(list[$0]) != nil }.min { order($0) < order($1) }
            ?? (list.allSatisfy { $0.place == .online } ? list.firstIndex { $0.lang.hasPrefix("en") } : nil)
    }

    static func video(_ index: RemuxIndex, transcoding: Bool) -> String {
        media(index, transcoding, map: "v/init.mp4", index.durations) { "v/\($0).m4s" }
    }

    static func audio(_ index: RemuxIndex, _ i: Int, transcoding: Bool) -> String {
        let converted = index.audio.indices.contains(i) && index.audio[i].mode == .transcode
        let dir = (converted ? "t" : "a") + String(i)
        return media(index, transcoding, map: dir + "/init.mp4", converted ? RemuxTranscode.durations(index, i) : index.durations) { "\(dir)/\($0).m4s" }
    }

    static func subtitles(_ index: RemuxIndex, transcoding: Bool, uri: (Int) -> String) -> String {
        media(index, transcoding, map: nil, index.durations, uri)
    }

    private static func media(_ index: RemuxIndex, _ transcoding: Bool, map: String?, _ durations: [Double], _ uri: (Int) -> String) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(target(index, transcoding))", "#EXT-X-MEDIA-SEQUENCE:0",
                     "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS"]
        if let map { lines.append("#EXT-X-MAP:URI=\"\(map)\"") }
        for (k, d) in durations.enumerated() { lines += ["#EXTINF:\(RemuxMath.fixed3(d)),", uri(k)] }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// 几份列表共用一个 TARGETDURATION（苹果的规范 8.2）
    private static func target(_ index: RemuxIndex, _ transcoding: Bool) -> Int {
        var all = index.durations
        if transcoding { for i in index.audio.indices { all += RemuxTranscode.durations(index, i) } }
        return max(1, all.map(RemuxMath.rounded).max() ?? 1)
    }

    private static func unique(_ name: String, _ used: inout Set<String>) -> String {
        var n = name, i = 2
        while used.contains(n) { n = "\(name) (\(i))"; i += 1 }
        used.insert(n)
        return n
    }

    /// 属性值里不能有引号和换行
    private static func attribute(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { $0 == "\"" || $0 == "\r" || $0 == "\n" ? " " : $0 }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
