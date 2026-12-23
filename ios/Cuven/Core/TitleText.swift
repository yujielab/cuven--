import Foundation

/// 片名怎么比、搜索的字怎么认。只用 Foundation，Linux 上能单独编出来测（tests/emby/offline.swift、tests/ios.mjs）
///
/// 同一部片在片库、Emby、WebDAV 上的写法常常不一样：全角半角、繁简、「：」和空格、重音符号。
/// 比的时候一律先收拾成 bare 的样子；搜索另外认拼音、首字母、「片名 年份」「剧名 第二季」
enum TitleText {
    private static let hans = StringTransform(rawValue: "Hant-Hans")

    /// 只留字母和数字，小写、半角、简体、不带重音
    static func bare(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        var t = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        if hasHan(t) { t = t.applyingTransform(hans, reverse: false) ?? t }
        return String(t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func hasHan(_ s: String) -> Bool { s.unicodeScalars.contains { isHan($0) } }

    private static func isHan(_ u: Unicode.Scalar) -> Bool {
        (0x3400...0x9fff).contains(u.value) || (0xf900...0xfaff).contains(u.value) || (0x20000...0x323af).contains(u.value)
    }

    /// 拼音：连起来的（liulangdiqiu）和每个字的头一个字母（lldq）。没有汉字的是 nil。
    /// 一个片名要几十微秒，几千部一起算要放到后台
    static func pinyin(_ s: String) -> (full: String, initials: String)? {
        guard hasHan(s) else { return nil }
        let all = Array(bare(s).unicodeScalars)
        var full = "", initials = "", i = 0
        while i < all.count {
            let han = isHan(all[i])
            var j = i
            while j < all.count, isHan(all[j]) == han { j += 1 }
            var run = ""
            run.unicodeScalars.append(contentsOf: all[i..<j])
            if han { for p in syllables(run) { full += p; initials += p.prefix(1) } } else { full += run; initials += run }          // 夹在中间的英文、数字照原样
            i = j
        }
        return (full, initials)
    }

    /// 一个字一个音。整串一起换，系统认得的几个多音字才对（「重庆」）；「地」它给的是「de」，片名里都念「di」
    private static func syllables(_ s: String) -> [String] {
        func latin(_ s: String) -> [String] {
            (s.applyingTransform(.mandarinToLatin, reverse: false) ?? "").folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).split(separator: " ").map { $0.filter(\.isLetter) }
        }
        let whole = latin(s)
        return zip(s, whole.count == s.count ? whole : s.map { latin(String($0)).joined() }).map { $0 == "地" ? "di" : $1 }
    }

    /// 搜索框里的一句话拆开：要找的字、限定的年份、第几季
    struct Query: Hashable, Sendable {
        /// 去掉年份、第几季以后的原话：发给媒体服务器的是它（「片名 年份」它们一样也找不到）
        var text: String
        /// 每个词的 bare
        var words: [String]
        var whole: String
        var year: Int?
        var season: Int?
        /// 末尾那个数字当成片名里的时候的 words：「神奇女侠 1984」的 1984 不是年份。没有这样的数字是空的
        var literal: [String] = []

        var isEmpty: Bool { whole.isEmpty && year == nil }

        init(_ raw: String) {
            var t = raw.folding(options: .widthInsensitive, locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
            var year: Int?, season: Int?, number = ""
            for r in TitleText.seasons {
                guard season == nil, let m = r.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let all = Range(m.range, in: t), let n = Range(m.range(at: 1), in: t) else { continue }
                // 整句就是它的（片名本来就叫「S1」「第一季」）不拆
                let rest = t.replacingCharacters(in: all, with: " ").trimmingCharacters(in: .whitespaces)
                guard !rest.isEmpty, let k = TitleText.number(String(t[n])) else { continue }
                season = k
                t = rest
            }
            if let m = TitleText.years.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let all = Range(m.range, in: t), let n = Range(m.range(at: 1), in: t), let y = Int(t[n]) {
                let rest = t.replacingCharacters(in: all, with: " ").trimmingCharacters(in: .whitespaces)
                // 「2012」可能是片名，也可能是年份：两样都认（score）。还没到的年份只能是片名里的（「银翼杀手 2049」），不拆
                if y <= Calendar(identifier: .gregorian).component(.year, from: Date()) + 1 {
                    year = y
                    if !rest.isEmpty { number = String(y) }
                    t = rest.isEmpty ? String(y) : rest
                }
            }
            text = t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            words = text.split(whereSeparator: \.isWhitespace).map { TitleText.bare(String($0)) }.filter { !$0.isEmpty }
            whole = words.joined()
            if !number.isEmpty, !words.isEmpty { literal = words + [number] }
            self.year = year
            self.season = season
        }
    }

    /// 末尾的年份，括号、「年」都行。前后不能再连着数字、字母（「x2019」不是）
    private static let years = try! NSRegularExpression(pattern: "(?<![0-9A-Za-z])[(\\[（【]?((?:19|20)[0-9]{2})[)\\]）】]?(?:\\s*年)?\\s*$")
    private static let seasons = [
        try! NSRegularExpression(pattern: "第\\s*([0-9]{1,2}|[一二三四五六七八九十]{1,3})\\s*季"),
        try! NSRegularExpression(pattern: "(?i)(?<![0-9A-Za-z])(?:season\\s*|s)([0-9]{1,2})(?![0-9A-Za-z])"),
    ]

    private static func number(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        let digits: [Character: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        // 乱写的（「第十二三季」）是 nil
        func one(_ s: String) -> Int? { s.count == 1 ? digits[Character(s)] : nil }
        let p = s.split(separator: "十", omittingEmptySubsequences: false).map(String.init)
        if p.count == 1 { return one(s) }
        guard p.count == 2, let a = p[0].isEmpty ? 1 : one(p[0]), let b = p[1].isEmpty ? 0 : one(p[1]) else { return nil }
        return a * 10 + b
    }

    /// 一部片叫过的几个名字，比的时候用。拼音另外算（要的时间长）
    struct Names: Hashable, Sendable {
        var bare: [String]
        /// 每个名字里一个个词的开头在哪：「猫鼠游戏 Catch Me」里的「me」
        var words: [[String]]
        var pinyin: [(full: String, initials: String)] = []

        init(_ names: [String?]) {
            var seen = Set<String>()
            var b: [String] = [], w: [[String]] = []
            for n in names {
                guard let n, !n.isEmpty else { continue }
                let one = TitleText.bare(n)
                guard !one.isEmpty, seen.insert(one).inserted else { continue }
                b.append(one)
                w.append(n.split { !($0.isLetter || $0.isNumber) }.map { TitleText.bare(String($0)) }.filter { !$0.isEmpty })
            }
            bare = b; words = w
        }

        static func == (a: Names, b: Names) -> Bool { a.bare == b.bare && a.words == b.words }
        func hash(into h: inout Hasher) { h.combine(bare) }
    }

    /// 像不像：100 一模一样，90 开头就是，75 某个词的开头，60 中间有，50 几个词都有、不挨着，55 / 45 拼音；0 不是。
    /// 写了年份的，年份对不上就不是（差一年也算：首映和上映常常跨年）
    static func score(_ q: Query, _ n: Names, year: Int?) -> Int {
        // 只写了一个年份：片名就叫这个的在前，这一年的在后
        if let y = q.year, q.whole == String(y) {
            let named = plain(q.words, n)
            return named > 0 ? named : year == y ? 40 : 0
        }
        var best = spelled(q.words, n)
        if best > 0, let y = q.year, let own = year, abs(own - y) > 1 { best = 0 }
        return max(best, spelled(q.literal, n))
    }

    /// 名字上有多像；对不上的再看是不是拼音
    private static func spelled(_ words: [String], _ n: Names) -> Int {
        var best = plain(words, n)
        let whole = words.joined()
        if best == 0, whole.count >= 2, whole.unicodeScalars.allSatisfy({ $0.isASCII }) {
            for p in n.pinyin {
                if p.full.hasPrefix(whole) { best = max(best, p.full == whole ? 70 : 55) }
                else if p.initials.hasPrefix(whole) { best = max(best, p.initials == whole ? 55 : 45) }
                else if whole.count >= 4, p.full.contains(whole) { best = max(best, 42) }
            }
        }
        return best
    }

    private static func plain(_ words: [String], _ n: Names) -> Int {
        let whole = words.joined()
        guard !whole.isEmpty else { return 0 }
        var best = 0
        for (i, b) in n.bare.enumerated() {
            if b == whole { return 100 }
            if b.hasPrefix(whole) { best = max(best, 90) }
            else if best < 75, n.words[i].contains(where: { $0.hasPrefix(whole) }) { best = 75 }
            else if best < 60, b.contains(whole) { best = 60 }
        }
        if best == 0, words.count > 1 {
            // 「哈利 石」：几个词分别在同一部的名字里
            if n.bare.contains(where: { b in words.allSatisfy { b.contains($0) } }) { best = 50 }
            else if words.allSatisfy({ w in n.bare.contains { $0.contains(w) } }) { best = 48 }
        }
        return best
    }
}
