import Foundation

/// 没有中文字幕的综艺翻成中文（ExternalGloss）：不用服务器、不用样片的几样
extension Unit {
    static func gloss() -> (passed: Int, wrong: [String]) {
        var passed = 0, wrong: [String] = []
        func same<T: Equatable>(_ a: T, _ b: T, _ n: String) { if a == b { passed += 1 } else { wrong.append("\(n)：\(a) ≠ \(b)") } }

        // 是不是综艺
        for (k, want) in [(["真人秀", "喜剧"], true), (["脱口秀"], true), (["Reality"], true), (["Talk"], true), (["Talk Show"], true), (["예능"], true), (["バラエティ"], true), (["Game Show"], true),
                          (["喜剧", "剧情"], false), (["Drama"], false), (["纪录"], false), ([], false), (["音乐"], false)] {
            same(ExternalGloss.isVariety(k), want, "综艺：\(k)")
        }

        // 翻哪一条
        func side(_ lang: String, _ name: String = "", place: ExternalReel.Sidecar.Place = .beside, forced: Bool = false, hearing: Bool = false, ext: String = "srt", lines: Int? = nil) -> ExternalReel.Sidecar {
            ExternalReel.Sidecar(ext: ext, lang: lang, name: name, forced: forced, isHearing: hearing,
                                 cues: lines.map { n in (0..<n).map { RemuxCue(start: Double($0), end: Double($0) + 0.5, text: "a") } }, place: place)
        }
        func pick(_ l: [ExternalReel.Sidecar], _ spoken: String? = nil, sounds: [String] = []) -> String {
            switch ExternalGloss.pick(nil, beside: l, spoken: spoken, sounds: sounds) { case .beside(let j)?: return "\(j)"; case .inside(let i)?: return "s\(i)"; case nil: return "-" }
        }
        same(pick([side("en")]), "0", "只有英文")
        same(pick([side("en"), side("zh-Hans")]), "-", "有中文的不翻")
        same(pick([side("en"), side("zh-Hant")]), "-", "有繁体的也不翻")
        same(pick([side("en"), side("yue")]), "-", "粤语也算中文")
        same(pick([side("en"), side("zh-Hans", place: .online)]), "-", "在线找到了中文的不翻")
        same(pick([side("en"), side("zh", ext: "sup")]), "-", "图形的中文也是中文")
        same(pick([side("en"), side("en", "简英双语")]), "-", "双语里有中文")
        same(pick([side("en"), side("zh-Hans", forced: true)]), "0", "只有几句的强制字幕不算有中文")
        same(pick([side("en"), side("ko")], "ko"), "1", "先要节目自己的语言")
        same(pick([side("fr"), side("en"), side("ko")], "th"), "1", "没有的话先要英文")
        same(pick([side("fr"), side("ja")], nil, sounds: ["ja"]), "1", "不知道是哪国节目：看音轨")
        same(pick([side("fr"), side("de")]), "0", "只有别的语言也翻")
        same(pick([side("en", place: .more), side("fr")]), "1", "手上有的在前，在线的在后")
        same(pick([side("en", place: .more)]), "0", "只有在线找来的英文")
        same(pick([side("en", hearing: true), side("en")]), "1", "不带音效说明的在前")
        same(pick([side("en", "Commentary"), side("en", forced: true), side("en", ext: "sup"), side("en", lines: 5)]), "-", "评论、强制、图形的、没几句的都不翻")
        same(pick([]), "-", "一条都没有")

        // 文件名里写着有中文字幕的：多半压在画面上
        for (n, want) in [("Running.Man.E700.中字.1080p.mkv", true), ("[韩综] 某节目 E12 中文字幕.mp4", true), ("Show.S01E03.CHS.1080p.mkv", true), ("[Sub] Show - 05 [CHT_JP][1080p].mkv", true), ("某节目 第3期 韩中双语字幕.mkv", true),
                          ("节目.简体.内嵌.mp4", true), ("Running.Man.E700.1080p.WEB-DL.AAC.H264-GRP.mkv", false), ("The.Voice.S20E01.720p.HDTV.x264.mkv", false), ("综艺节目 第5期.mkv", false), ("English Teacher S01E01.mkv", false),
                          ("Schspiel.E01.mkv", false), ("", false)] {
            same(ExternalGloss.saysChinese(n), want, "文件名：\(n)")
        }

        // 分批
        same(GlossWritten.cut((0..<70).map { Double($0) }), [0, 32, 64], "32 句一批")
        same(GlossWritten.cut([]), [], "没有句子")
        same(GlossWritten.cut((0..<40).map { $0 < 34 ? 1.0 : Double($0) }), [1, 39].filter { $0 == 1 }, "同一刻的几句不分到两批里")
        same(GlossWritten.cut((0..<33).reversed().map { Double($0) }), [0, 32], "没排好的先排好")

        // 拿去翻的那一句
        func said(_ t: String) -> String { ExternalGloss.said(RemuxCue(start: 0, end: 1, text: t)) }
        same(said("<i>Hello</i>\nthere &amp; you"), "Hello there & you", "去掉标签，接成一行")
        same([said("[LAUGHTER]"), said("(음악)"), said("♪ ♪"), said("[拍手]"), said("- ")], ["", "", "", "", ""], "只有音效的不翻")
        same([said("[Today's mission]"), said("(whispering) Come here"), said("♪ Oh baby ♪")], ["[Today's mission]", "(whispering) Come here", "♪ Oh baby ♪"], "花字、带话的、歌词照翻")
        same(ExternalGloss.shown("A & B < C", two: false), "A &amp; B &lt; C", "放进字幕前转义")
        same(ExternalGloss.shown("- 走吧。 - 去哪儿？", two: true), "- 走吧。\n- 去哪儿？", "两个人各一行")
        same(ExternalGloss.shown("走吧", two: true), "走吧", "译成一句的就一句")
        return (passed, wrong)
    }
}
