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
            switch ExternalGloss.pick(nil, beside: l, spoken: spoken, sounds: sounds) { case .beside(let j)?: return "\(j)"; case .inside(let i)?: return "s\(i)"; case .loose(let i)?: return "l\(i)"; case .heard(let i)?: return "v\(i)"; case nil: return "-" }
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
        same([pick([side("en"), side("und", "简体中文")]), pick([side("en"), side("und", "CHS")]), pick([side("en"), side("und", "中文字幕")]), pick([side("en"), side("und", "Traditional Chinese")])], ["-", "-", "-", "-"], "没写语言、名字说是中文")
        same(pick([side("en", lines: 60), side("und")]), "1", "没写语言、还没取回来：可能就是中文，先看它")
        same(pick([side("en"), side("zh-Hans", forced: true, lines: 300)]), "-", "整条中文都标着强制的也算有中文")
        same([pick([side("en")], nil, sounds: ["zh"]), pick([side("en")], "ko", sounds: ["zh"])], ["-", "0"], "不知道是哪国节目、放的是中文：不翻")
        same([ExternalGloss.isVariety(["Talk-Show"]), ExternalGloss.isVariety(["Game-Show"])], [true, true], "带短横的写法")

        // 文件名里写着有中文字幕的：多半压在画面上
        for (n, want) in [("Running.Man.E700.中字.1080p.mkv", true), ("[韩综] 某节目 E12 中文字幕.mp4", true), ("Show.S01E03.CHS.1080p.mkv", true), ("[Sub] Show - 05 [CHT_JP][1080p].mkv", true), ("某节目 第3期 韩中双语字幕.mkv", true),
                          ("节目.简体.内嵌.mp4", true), ("Running.Man.E700.1080p.WEB-DL.AAC.H264-GRP.mkv", false), ("The.Voice.S20E01.720p.HDTV.x264.mkv", false), ("综艺节目 第5期.mkv", false), ("English Teacher S01E01.mkv", false),
                          ("Schspiel.E01.mkv", false), ("", false), ("Running.Man.E700.中韩双字.1080p.mkv", true), ("节目.中英双字幕.mkv", true), ("节目.中文特效字幕.mkv", true), ("節目.簡體中文.內嵌.mkv", true), ("Running Man 中字/E700.mkv", true),
                          ("Running.Man.E700.内封韩英字幕.mkv", false), ("The Traitors (GB) S03E01 1080p.mkv", false), ("节目 无中文字幕.mkv", false), ("Show 1.5 GB.mkv", false), ("[Sub] Show 01 [GB_JP].mkv", true)] {
            same(ExternalGloss.saysChinese(n), want, "文件名：\(n)")
        }

        // 一条能用的都没有：听得懂才听
        var none = RemuxIndex(json: ["ko", "en"], subs: [])
        for i in none.audio.indices { none.audio[i].mode = .copy }
        func hear(_ ear: String?, _ x: RemuxIndex) -> String { if case .heard(let i)? = ExternalGloss.pick(x, beside: [], spoken: "ko", ear: ear) { return "v\(i)" } else { return "-" } }
        same([hear("ko", none), hear("en", none), hear("ja", none), hear(nil, none)], ["v0", "v1", "-", "-"], "听节目说的那种话的那条音轨")
        none.audio[0].lang = "und"
        same(hear("ko", none), "v0", "音轨没标语言：听第一条没标的")
        none.audio[0].mode = .transcode
        same(hear("ko", none), "-", "要转码的音轨先不听")

        // 一个词一个词攒成一句一句
        func say(_ l: [(String, Double, Double)], through: Double = 100) -> [String] {
            var x = GlossLines()
            return (x.add(l.map { w in GlossWord(text: w.0, start: w.1, end: w.2) }, through: through) + x.flush()).map { "\($0.text) \(($0.start * 10).rounded() / 10)-\(($0.end * 10).rounded() / 10)" }
        }
        same(say([("Where", 1, 1.3), (" are", 1.3, 1.5), (" you?", 1.5, 1.9), (" Here", 2, 2.4), (" I", 2.4, 2.5), (" am.", 2.5, 2.8)]), ["Where are you? 1.0-2.2", "Here I am. 2.0-3.1"], "到句末标点断开")
        same(say([("잠깐", 1, 1.4), (" 뭐야", 3, 3.4)]), ["잠깐 1.0-1.9", "뭐야 3.0-3.9"], "停久了断开")
        same(say([("Mr.", 1, 1.2), (" Kim", 1.2, 1.5), (" left.", 1.5, 2)]), ["Mr. Kim left. 1.0-2.3"], "Mr. 不是句末")
        var long: [(String, Double, Double)] = []
        for i in 0..<40 { let t = Double(i) * 0.3; long.append((i == 9 ? " word9," : " word\(i)", t, t + 0.25)) }
        same(say(long).count > 2, true, "一口气说很久的断成几句")
        var y = GlossLines()
        same(y.add([GlossWord(text: "안녕", start: 1, end: 1.4)], through: 1.5).count, 0, "还没说完的先留着")
        same([y.pending ?? 0, Double(y.add([], through: 3).count)], [1, 1], "后来知道停了")

        // 画面上是不是已经有中文
        for (t, lang, want) in [("我们今天去哪里", "ko", true), ("런닝맨\n우리 오늘 어디 가", "ko", false), ("런닝맨\n我们今天去哪里", "ko", true), ("東京都内某所", "ja", false), ("你们到底在干什么", "ja", true), ("今日はどこ行くの", "ja", false), ("KBS", "ko", false), ("", "ko", false)] {
            same(GlossHearing.isChinese(t, lang), want, "画面上写着：\(t)")
        }

        // 分批
        func cut(_ s: [Double], long: [Double: Double] = [:]) -> [String] { GlossWritten.cut(s.map { ($0, $0 + (long[$0] ?? 0.5)) }).map { "\($0.start)-\($0.end)" } }
        same(cut((0..<70).map { Double($0) }), ["0.0-31.5", "32.0-63.5", "64.0-69.5"], "32 句一批")
        same(cut([]), [], "没有句子")
        same(cut((0..<40).map { $0 < 34 ? 1.0 : Double($0) }), ["1.0-39.5"], "同一刻的几句不分到两批里")
        same(cut((0..<33).reversed().map { Double($0) }), ["0.0-31.5", "32.0-32.5"], "没排好的先排好")
        same(cut((0..<40).map { Double($0) }, long: [30: 25]), ["0.0-55.0", "32.0-39.5"], "挂得久的一句：那一批到它消失才算完")

        // 拿去翻的那一句
        func said(_ t: String) -> String { ExternalGloss.said(RemuxCue(start: 0, end: 1, text: t)) }
        same(said("<i>Hello</i>\nthere &amp; you"), "Hello there & you", "去掉标签，接成一行")
        same([said("[LAUGHTER]"), said("(음악)"), said("♪ ♪"), said("[拍手]"), said("- ")], ["", "", "", "", ""], "只有音效的不翻")
        same([said("[Today's mission]"), said("(whispering) Come here"), said("♪ Oh baby ♪")], ["[Today's mission]", "(whispering) Come here", "♪ Oh baby ♪"], "花字、带话的、歌词照翻")
        let shown = ["(Musical actor Kim Junsu)", "[Sightseeing in Kyoto]", "[Cheerful Donghae]", "[Insight]", "[Music Bank]", "[Musician IU arrives]"]
        same(shown.map(said), shown, "括号里的人物介绍、地名：不是音效")
        same(["[soft music playing]", "(audience laughs)", "[both laughing]", "(CHEERING)", "[applause]", "(clears throat)", "[laughter continues]", "(박수)"].map(said), Array(repeating: "", count: 8), "音效的几种写法")
        same(ExternalGloss.shown("A & B < C", two: false), "A &amp; B &lt; C", "放进字幕前转义")
        same(ExternalGloss.shown("- 走吧。 - 去哪儿？", two: true), "- 走吧。\n- 去哪儿？", "两个人各一行")
        same(ExternalGloss.shown("走吧", two: true), "走吧", "译成一句的就一句")
        same(["G-Dragon来了！真的？", "3-2！我们赢了！", "连Wi-Fi。好。"].map { ExternalGloss.shown($0, two: true) }, ["G-Dragon来了！真的？", "3-2！我们赢了！", "连Wi-Fi。好。"], "名字、比分里的短横不断开")
        same(ExternalGloss.shown("准备好了吗？- 还没", two: true), "- 准备好了吗？\n- 还没", "标点后面的那一杠")
        return (passed, wrong)
    }
}
