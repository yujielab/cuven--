import Foundation

/// 不用服务器、不用样片的几样：两种语言并成一条（ExternalDuet）、菜单里的一条是服务器上的第几条（ExternalTracks）、名字里的语言。
/// 回的是不对的那几条
enum Unit {
    static func run() -> (passed: Int, wrong: [String]) {
        var passed = 0, wrong: [String] = []
        func same<T: Equatable>(_ a: T, _ b: T, _ n: String) { if a == b { passed += 1 } else { wrong.append("\(n)：\(a) ≠ \(b)") } }
        typealias C = RemuxCue
        func c(_ a: Double, _ b: Double, _ t: String, _ s: String = "") -> C { C(start: a, end: b, text: t, settings: s) }
        func join(_ x: [C], _ y: [C]) -> [String] { ExternalDuet.join(x, y).map { "\($0.start)-\($0.end) " + $0.text.replacingOccurrences(of: "\n", with: "|") } }

        // 并
        same(join([c(1, 3, "你好"), c(4, 6, "再见")], [c(1.2, 3.1, "Hello"), c(4, 5.5, "Good\nbye")]), ["1.0-3.0 你好|Hello", "4.0-6.0 再见|Good bye"], "时间照中文的，折行接回去")
        same(join([c(1, 5, "一长句")], [c(1, 3, "one"), c(3, 5, "two"), c(3, 5, "two")]), ["1.0-5.0 一长句|one|two"], "一句中文对两句原文，重复的不要")
        same(join([c(0, 2, "上半句"), c(2, 4, "下半句")], [c(0, 4, "the whole line")]), ["0.0-2.0 上半句|the whole line", "2.0-4.0 下半句|the whole line"], "一句原文管着前后两句")
        same(join([c(0, 2, "甲"), c(2, 4, "乙")], [c(0.4, 2.4, "a"), c(2.4, 4.4, "b")]), ["0.0-2.0 甲|a", "2.0-4.0 乙|b"], "整体偏一点：不串到下一句")
        same(join([c(0, 2, "牌子上的字", " line:8%"), c(0, 2, "对白")], [c(0, 2, "talk")]), ["0.0-2.0 牌子上的字", "0.0-2.0 对白|talk"], "同一刻两句：原文跟着对白")
        same(join([c(0, 2, "你好\nHello there my friend")], [c(0, 2, "Hello there")]), ["0.0-2.0 你好|Hello there my friend"], "自己带着原文的不再加")
        same(join([c(0, 2, "甲")], [c(0, 2, "- Yes.\n- No.")]), ["0.0-2.0 甲|- Yes.|- No."], "两个人各一句的照旧分行")
        same(join([c(0, 2, "甲")], [c(5, 7, "far")]), ["0.0-2.0 甲"], "没对上的原文不要")
        same(join([], [c(0, 1, "a")]), [], "空的")

        // 像不像一对
        let line = (0..<100).map { (start: Double($0) * 4, end: Double($0) * 4 + 3) }
        same(ExternalDuet.fit(line, line), 1, "一模一样")
        same(ExternalDuet.fit(line, line.map { ($0.start + 1, $0.end + 1) }), 1, "偏一秒")
        same(ExternalDuet.fit(line, line.map { ($0.start + 200, $0.end + 200) }), 0.5, "差很远的，只有后半部碰巧对上")
        same(ExternalDuet.fit(line, Array(line.prefix(40))), 0.4, "只有一小半")
        same(ExternalDuet.fit(line, []), 0, "空的")
        same(ExternalDuet.isDual([c(0, 1, "你好"), c(1, 2, "你好\nHello there"), c(2, 3, "好\nこんにちは"), c(3, 4, "- 你\n- 好")]), true, "双语的那份")
        same(ExternalDuet.isDual([c(0, 1, "你好\n再见"), c(1, 2, "OK\n好"), c(2, 3, "<i>好</i>\n<i>的</i>")]), false, "单语的那份")

        // 片库的主列表：说了认得双语，再写从哪一秒起，两样都在
        let film = ExternalDuet.asking(URL(string: "https://a.example/hls/1.2.3/master.m3u8")!)
        same([film, ExternalReel.url(film, from: 90), ExternalReel.url(ExternalReel.url(film, from: 90), from: 95), ExternalReel.url(film, from: nil)].map { $0.query ?? "" },
             ["duo=1", "duo=1&t=90.000", "duo=1&t=95.000", "duo=1"], "片库的主列表")

        // 挑哪两条
        func side(_ lang: String, _ name: String = "", cues: [C]? = nil, place: ExternalReel.Sidecar.Place = .beside, forced: Bool = false, hearing: Bool = false, ext: String = "srt", index: Int? = nil) -> ExternalReel.Sidecar {
            var s = ExternalReel.Sidecar(ext: ext, lang: lang, name: name, forced: forced, isHearing: hearing, cues: cues, place: place)
            s.index = index
            return s
        }
        func pair(_ l: [ExternalReel.Sidecar], _ spoken: [String] = ["en"], shown: Int? = nil) -> String {
            guard let d = ExternalDuet(nil, beside: l, shown: shown, spoken: spoken) else { return "-" }
            return "\(d.name) \(d.chinese) \(d.other)".replacingOccurrences(of: "beside", with: "")
        }
        same(pair([side("zh-Hans"), side("en")]), "简体中文 + English (0) (1)", "中文和英文")
        same(pair([side("en"), side("ja"), side("zh-Hans")], ["ja"]), "简体中文 + 日本語 (2) (1)", "日语片：和日语")
        same(pair([side("en"), side("zh-Hans")], ["ja"]), "简体中文 + English (1) (0)", "日语片没有日语字幕：和英文")
        same(pair([side("en"), side("fr"), side("zh-Hans")], ["zh", "en", "fr"]), "简体中文 + English (2) (0)", "中文配音的不算原声")
        same(pair([side("fr"), side("zh-Hans")], ["en", "fr"]), "-", "只有别的配音的语言：不凑")
        same(pair([side("zh-Hant"), side("zh-Hans"), side("en")]), "简体中文 + English (1) (2)", "简体在前")
        same(pair([side("zh-Hant"), side("zh-Hans"), side("en")], shown: 0), "繁体中文 + English (0) (2)", "默认开着的那条在前")
        same(pair([side("zh-Hans", "简英双语"), side("en")]), "-", "已经是双语的")
        same(pair([side("zh-Hans", "简体&英文"), side("zh-Hans"), side("en")]), "简体中文 + English (1) (2)", "双语的让开，用另一条")
        same(pair([side("zh-Hans", forced: true), side("en")]), "-", "强制字幕不算")
        same(pair([side("zh-Hans", ext: "sup"), side("en")]), "-", "图形的不算：现认太费")
        same(pair([side("zh-Hans"), side("en", hearing: true), side("en")]), "简体中文 + English (0) (2)", "不带音效说明的在前")
        same(pair([side("zh-Hans", place: .online), side("en", place: .more)]), "-", "找来的别的语言不为它去下载")
        same(pair([side("zh-Hans")]), "-", "只有中文")
        same(ExternalDuet(nil, beside: [side("en"), side("zh-Hans"), side("fr"), side("ja")], shown: 1, spoken: ["en"])?.slot(own: 3), 5, "菜单里紧跟着那条中文，不排在最后")
        let zh = line.map { c($0.start, $0.end, "这是一句") }, far = line.map { c($0.start + 200, $0.end + 200, "a line") }, near = line.map { c($0.start, $0.end, "a line") }
        same(pair([side("zh-Hans", cues: zh), side("en", cues: far)]), "-", "时间对不上的不列")
        same(pair([side("zh-Hans", cues: zh), side("en", cues: near)]), "简体中文 + English (0) (1)", "对得上的")
        same(pair([side("zh-Hans", cues: zh.map { c($0.start, $0.end, "这是\nThis is it") }), side("en", cues: near)]), "-", "内容已经是双语的")

        // 菜单里的一条是服务器上的第几条
        func tracks(_ list: [(Int, Bool, String?, Bool)]) -> [ExternalServerTrack] { list.map { ExternalServerTrack(index: $0.0, isAudio: $0.1, lang: $0.2, isExternal: $0.3) } }
        var x = RemuxIndex(json: ["en", "zh"], subs: ["en", "zh-Hans"])
        let server = tracks([(1, true, "en", false), (2, true, "zh", false), (3, false, "en", false), (4, false, "zh", false), (5, false, "zh-Hans", true)])
        let list = ["#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",LANGUAGE=\"en\",NAME=\"English · 5.1\",DEFAULT=YES", "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",LANGUAGE=\"zh\",NAME=\"国语\",URI=\"t1.m3u8\"",
                    "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",LANGUAGE=\"en\",NAME=\"英语\",URI=\"s0.m3u8\"", "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",LANGUAGE=\"zh-Hans\",NAME=\"简体中文\",URI=\"s1.m3u8\"",
                    "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",LANGUAGE=\"zh-Hans\",NAME=\"简体中文 (2)\",URI=\"x0.m3u8\"", "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",LANGUAGE=\"zh-Hans\",NAME=\"简体中文-(智能)\",URI=\"x1.m3u8\"",
                    "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",LANGUAGE=\"mul\",NAME=\"简体中文 + English\",URI=\"d0.m3u8\""]
        let beside = [side("zh-Hans", index: 5), side("zh-Hans", place: .online)]
        var t = ExternalTracks(list, index: x, beside: beside, server: server)
        func sub(_ n: String) -> Int? { t.index(audio: false, tag: "", name: n) }
        same([t.index(audio: true, tag: "en", name: "English · 5.1"), t.index(audio: true, tag: "zh", name: "国语"), t.index(audio: true, tag: "zh", name: "粤语")], [1, 2, nil], "音轨：装在画面里的、单独的、没有的")
        same([sub("英语"), sub("简体中文"), sub("简体中文 (2)"), sub("简体中文-(智能)"), sub("简体中文 + English")], [3, 4, 5, nil, nil], "字幕：自己找来的、并成的不在服务器上")
        same(sub("英语 SDH"), 3, "系统在名字后面加了字")
        same([t.entry(2, audio: true)?.name, t.entry(5, audio: false)?.name, t.entry(9, audio: false)?.name], ["国语", "简体中文 (2)", nil], "反过来")
        // 数得不一样多：对不准，都不报；旁边的照样准
        t = ExternalTracks(list, index: x, beside: beside, server: server + tracks([(6, false, "fr", false)]))
        same([sub("英语"), sub("简体中文 (2)")], [nil, 5], "服务器上多一条")
        x = RemuxIndex(json: ["zh", "en"], subs: [])
        t = ExternalTracks(list, index: x, beside: beside, server: server)
        same(t.index(audio: true, tag: "en", name: "English · 5.1"), nil, "先后对不上")
        // 服务器转码的
        t = ExternalTracks(["#EXT-X-MEDIA:TYPE=AUDIO,LANGUAGE=\"en\",NAME=\"英语\"", "#EXT-X-MEDIA:TYPE=AUDIO,LANGUAGE=\"zh\",NAME=\"国语\",URI=\"y2.m3u8\""], index: nil, beside: [], sound: 1, server: server)
        same([t.index(audio: true, tag: "", name: "英语"), t.index(audio: true, tag: "", name: "国语")], [1, 2], "服务器转码的那一份")
        // MP4：照语言，两条一样的不认
        t = ExternalTracks([], index: nil, beside: [], server: server)
        same([t.index(audio: true, tag: "chi", name: "Chinese"), t.index(audio: false, tag: "eng", name: "English"), t.index(audio: false, tag: "zh-Hans", name: "中文"), t.index(audio: true, tag: "und", name: "")], [2, 3, nil, nil], "MP4")
        same(t.onlySound, nil, "两条音轨")
        // MP4 里有 Cuven 另找来的中文：放的是哪一条中文分不出来，别的语言照认
        let found = ExternalReel.Sidecar(url: nil, ext: "srt", lang: "zh-Hans", name: "", place: .online)
        t = ExternalTracks([], index: nil, beside: [found], server: tracks([(1, true, "en", false), (2, false, "zh", true), (3, false, "en", false)]))
        same([t.index(audio: false, tag: "zh-Hans", name: ""), t.index(audio: false, tag: "en", name: "")], [nil, 3], "MP4 里另找来的字幕")
        same(ExternalTracks([], index: nil, beside: [], server: tracks([(1, true, nil, false), (7, true, "en", true)])).index(audio: true, tag: "und", name: ""), 1, "只有一条音轨")

        for (n, want) in [("中英双语", true), ("简体&英文", true), ("chs&eng", true), ("Simplified Chinese + English", true), ("简体/繁体", false), ("English & French", false), ("简体中文", false), ("AC3 + DTS", false)] {
            same(ExternalTongue.isDual(n), want, "双语：\(n)")
        }
        return (passed, wrong)
    }
}

private extension RemuxIndex {
    /// 只有这几条音轨、字幕的索引
    init(json sounds: [String], subs: [String]) {
        self.init(size: 1, duration: 100, video: Video(number: 1), audio: sounds.enumerated().map { i, l in var a = Audio(number: i + 2); a.lang = l; return a }, muxed: 0,
                  subs: subs.enumerated().map { Subtitle(lang: $1, name: "", isDefault: false, forced: false, hearingImpaired: false, number: $0 + 9, format: .srt) },
                  durations: [], peakBandwidth: 0, averageBandwidth: 0, scale: 1_000_000, segmentStart: 0, firstCluster: 0, clustersEnd: 0, cuts: [])
    }
}
