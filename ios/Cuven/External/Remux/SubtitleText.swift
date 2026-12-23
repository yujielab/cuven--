import Foundation

/// 字幕文字的底层活。按 UTF-16 一格一格来：Worker 那边是 JS 字符串，长度、截取、正则要逐格对得上
enum RemuxText {
    typealias Units = [UInt16]

    /// JS 的 \s
    static let spaces: [ClosedRange<UInt16>] = [0x09...0x0D, 0x20...0x20, 0xA0...0xA0, 0x1680...0x1680, 0x2000...0x200A,
                                                0x2028...0x2029, 0x202F...0x202F, 0x205F...0x205F, 0x3000...0x3000, 0xFEFF...0xFEFF]

    static func isSpace(_ c: UInt16) -> Bool { c < 0x80 ? c == 0x20 || (0x09...0x0D).contains(c) : spaces.contains { $0.contains(c) } }
    static func isDigit(_ c: UInt16) -> Bool { (0x30...0x39).contains(c) }
    static func isHan(_ c: UInt16) -> Bool { (0x4E00...0x9FFF).contains(c) }
    /// 只管 ASCII
    static func lower(_ c: UInt16) -> UInt16 { (0x41...0x5A).contains(c) ? c + 32 : c }
    static func isWord(_ c: UInt16) -> Bool { isDigit(c) || c == 0x5F || (0x61...0x7A).contains(lower(c)) }

    static func string(_ u: Units) -> String { String(decoding: u, as: UTF16.self) }

    static func trim(_ u: ArraySlice<UInt16>) -> ArraySlice<UInt16> {
        var s = u
        while let c = s.first, isSpace(c) { s.removeFirst() }
        while let c = s.last, isSpace(c) { s.removeLast() }
        return s
    }

    static func trim(_ u: Units) -> Units { Units(trim(u[...])) }

    static func lines(_ u: Units) -> [Units] { u.split(separator: 0x0A, omittingEmptySubsequences: false).map(Units.init) }

    /// 从 at 起是不是这几个字；anyCase：ASCII 不分大小写（word 给小写的）
    static func has(_ u: ArraySlice<UInt16>, _ at: Int, _ word: StaticString, anyCase: Bool = false) -> Bool {
        word.withUTF8Buffer { w in
            guard at >= u.startIndex, at + w.count <= u.endIndex else { return false }
            return w.indices.allSatisfy { (anyCase ? lower(u[at + $0]) : u[at + $0]) == UInt16(w[$0]) }
        }
    }

    /// \r\n、单个 \r → \n
    static func newlines(_ u: Units) -> Units {
        guard u.contains(0x0D) else { return u }
        var out: Units = []
        out.reserveCapacity(u.count)
        for (i, c) in u.enumerated() {
            if c == 0x0D { out.append(0x0A) } else if c != 0x0A || i == 0 || u[i - 1] != 0x0D { out.append(c) }
        }
        return out
    }

    /// 去掉 open…close 包着的（中间没有 close）。only：里面的内容、连同后面，说要不要去
    static func strip(_ u: Units, _ open: UInt16, _ close: UInt16, only: (ArraySlice<UInt16>) -> Bool = { _ in true }) -> Units {
        guard var next = u.firstIndex(of: close) else { return u }
        var out: Units = []
        out.reserveCapacity(u.count)
        var i = 0
        while i < u.count {
            if u[i] == open {
                if next < i {
                    guard let n = u[i...].firstIndex(of: close) else { break }
                    next = n
                }
                if only(u[(i + 1)..<next]) { i = next + 1; continue }
            }
            out.append(u[i])
            i += 1
        }
        return out + u[i...]
    }

    static func tagless(_ u: Units) -> Units { strip(u, 0x3C, 0x3E) }

    // MARK: WebVTT

    /// <i>、</i>、<b>…：先换成落单的代理项（正常文字里不会有）占着位置，转义完再换回来
    private static let tags = ["<i>", "</i>", "<b>", "</b>", "<u>", "</u>"].map { Units($0.utf16) }
    private static let tagBase: UInt16 = 0xDC00

    /// 只留 <i><b><u>，别的标签去掉、其余的转义；不能有空行（WebVTT 里空行是一条的结束）
    static func escape(_ s: Units) -> Units {
        var marked: Units = []
        marked.reserveCapacity(s.count)
        var i = 0, next = -1
        while i < s.count {
            if s[i] == 0x3C {
                var j = i + 1
                let end = j < s.count && s[j] == 0x2F
                if end { j += 1 }
                if j + 1 < s.count, let k = [0x69, 0x62, 0x75].firstIndex(of: lower(s[j])), !isWord(s[j + 1]) {
                    if next <= j { next = s[(j + 1)...].firstIndex(of: 0x3E) ?? s.count }
                    if next < s.count {
                        marked.append(tagBase + UInt16(k * 2 + (end ? 1 : 0)))
                        i = next + 1
                        continue
                    }
                }
            }
            marked.append(s[i])
            i += 1
        }
        let u = tagless(marked)
        var out: Units = []
        out.reserveCapacity(u.count + 16)
        for (i, c) in u.enumerated() {
            switch c {
            case 0x26:
                let entity = has(u[...], i, "&amp;") || has(u[...], i, "&lt;") || has(u[...], i, "&gt;") || has(u[...], i, "&nbsp;")
                    || has(u[...], i, "&lrm;") || has(u[...], i, "&rlm;")
                if entity { out.append(c) } else { out += "&amp;".utf16 }
            case 0x3C: out += "&lt;".utf16
            case 0x3E: out += "&gt;".utf16
            case tagBase..<tagBase + 6: out += tags[Int(c - tagBase)]
            default: out.append(c)
            }
        }
        var flat: Units = []
        flat.reserveCapacity(out.count)
        for c in newlines(out) where c != 0x0A || flat.last != 0x0A { flat.append(c) }
        return trim(flat)
    }

    // MARK: ASS

    /// 一段对白：文字（WebVTT 的写法）、是不是放在画面上边
    struct Line { var text: Units; var top: Bool }

    private struct Override { var drawing = false; var top = false; var any = false }

    /// 花括号里有没有矢量绘图（\p1）、放到上边（\an7-9）
    private static func overrides(_ u: Units) -> Override {
        var o = Override(), inside = false, top = false
        for (i, c) in u.enumerated() {
            if c == 0x7B { inside = true }
            else if c == 0x7D { o.top = o.top || top; inside = false; top = false }
            guard inside, c == 0x5C, i + 2 < u.count else { continue }
            if u[i + 1] == 0x70, (0x31...0x39).contains(u[i + 2]) { o.drawing = true }
            if u[i + 1] == 0x61 {
                let d = u[i + 2] == 0x6E ? i + 3 : i + 2
                if d < u.count, (0x37...0x39).contains(u[d]), d + 1 == u.count || !isWord(u[d + 1]) { top = true }
            }
        }
        return o
    }

    /// \N、\n → 换行，\h → 空格
    private static func breaks(_ u: ArraySlice<UInt16>) -> Units {
        var out: Units = []
        out.reserveCapacity(u.count)
        var i = u.startIndex
        while i < u.endIndex {
            if u[i] == 0x5C, i + 1 < u.endIndex {
                if u[i + 1] == 0x4E || u[i + 1] == 0x6E { out.append(0x0A); i += 2; continue }
                if u[i + 1] == 0x68 { out.append(0x20); i += 2; continue }
            }
            out.append(u[i])
            i += 1
        }
        return out
    }

    /// 标签里的 \i1、\b0 这种开关：后面不能还有数字
    private static func toggle(_ tag: ArraySlice<UInt16>, _ letter: UInt16) -> Bool? {
        for i in tag.indices where tag[i] == 0x5C && i + 2 < tag.endIndex && tag[i + 1] == letter {
            let d = tag[i + 2]
            if d == 0x30 || d == 0x31, i + 3 >= tag.endIndex || !isDigit(tag[i + 3]) { return d == 0x31 }
        }
        return nil
    }

    /// ASS 一行对白的 Text：斜体、粗体留着，特效标签和绘图丢掉
    static func ass(_ text: Units) -> Line {
        let o = overrides(text)
        if o.drawing { return Line(text: [], top: false) }
        var out: Units = [], last = 0, italic = false, bold = false, i = 0
        while let open = text[i...].firstIndex(of: 0x7B), let close = text[open...].firstIndex(of: 0x7D) {
            out += tagless(breaks(text[last..<open]))
            let tag = text[(open + 1)..<close]
            if let on = toggle(tag, 0x69), on != italic { out += tags[on ? 0 : 1]; italic = on }
            if let on = toggle(tag, 0x62), on != bold { out += tags[on ? 2 : 3]; bold = on }
            last = close + 1
            i = last
        }
        out += tagless(breaks(text[last...]))
        if bold { out += tags[3] }
        if italic { out += tags[1] }
        return Line(text: escape(out), top: o.top)
    }

    /// SRT / VTT 里残留的 ASS 写法（ASS 转出来的常见）：\h → 空格、\N → 换行，{\an8} 这种去掉（记下是不是在上边）；
    /// 画的图形整条不要。nil = 没有残留的
    static func leftover(_ s: Units) -> Line? {
        var left = false, slash = false, inside = false
        for (i, c) in s.enumerated() {
            if c == 0x7B { inside = true } else if c == 0x7D { left = left || slash; inside = false; slash = false }
            guard c == 0x5C else { continue }
            if inside { slash = true }
            if i + 1 < s.count, [0x68, 0x4E, 0x6E].contains(s[i + 1]) { left = true }
        }
        guard left else { return nil }
        let o = overrides(s)
        if o.drawing { return Line(text: [], top: false) }
        let u = breaks(strip(s, 0x7B, 0x7D) { $0.contains(0x5C) }[...])
        var out: Units = []
        out.reserveCapacity(u.count)
        for c in u {
            if c == 0x0A { while let e = out.last, e == 0x20 || e == 0x09 { out.removeLast() } }
            else if c == 0x20 || c == 0x09, out.last == 0x0A { continue }
            out.append(c)
        }
        return Line(text: trim(out), top: o.top)
    }

    // MARK: 编码

    private static let gb18030 = String.Encoding(rawValue: 0x8000_0632)
    private static let big5 = String.Encoding(rawValue: 0x8000_0A03)
    private static let shiftJIS = String.Encoding(rawValue: 0x8000_0420)

    /// 字幕文件的字节 → 文字：UTF-8、UTF-16（没写 BOM 的也认）、GB18030（GBK），Big5 和 Shift-JIS 明显更像时才算
    static func decode(_ d: Data) -> String {
        let b = [UInt8](d)
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: b[3...], as: UTF8.self) }
        if b.starts(with: [0xFF, 0xFE]) { return utf16(b[2...], big: false) }
        if b.starts(with: [0xFE, 0xFF]) { return utf16(b[2...], big: true) }
        // 没有 BOM 的 UTF-16：时间轴全是 ASCII，一半是 0
        let head = b.prefix(4096)
        let even = stride(from: 0, to: head.count, by: 2).reduce(0) { $0 + (head[$1] == 0 ? 1 : 0) }
        let odd = stride(from: 1, to: head.count, by: 2).reduce(0) { $0 + (head[$1] == 0 ? 1 : 0) }
        if max(even, odd) * 8 > head.count, min(even, odd) * 8 < max(even, odd) { return utf16(b[...], big: even > odd) }
        if let s = String(data: d, encoding: .utf8) { return s }
        let main = loose(b, gb18030), own = common(main)
        if let s = String(data: d, encoding: shiftJIS), kana(s) * 4 > s.unicodeScalars.reduce(0, { $0 + ($1.value > 0x7F ? 1 : 0) }) { return s }
        if let s = String(data: d, encoding: big5), common(s) > own * 2 + 5 { return s }
        return main
    }

    private static func utf16(_ b: ArraySlice<UInt8>, big: Bool) -> String {
        string(stride(from: b.startIndex, to: b.endIndex - 1, by: 2).map {
            let (x, y) = (UInt16(b[$0]), UInt16(b[$0 + 1]))
            return big ? x << 8 | y : y << 8 | x
        })
    }

    /// 有坏字节也解得出来：整份不行就一行一行，还不行就一个字一个字，解不了的写成 U+FFFD
    private static func loose(_ b: [UInt8], _ e: String.Encoding) -> String {
        if let s = String(data: Data(b), encoding: e) { return s }
        return b.split(separator: 0x0A, omittingEmptySubsequences: false).map { line in
            if let s = String(data: Data(line), encoding: e) { return s }
            var out = "", p = line.startIndex
            while p < line.endIndex {
                let four = p + 3 < line.endIndex && line[p] > 0x80 && (0x30...0x39).contains(line[p + 1])
                let n = line[p] < 0x80 ? 1 : four ? 4 : min(2, line.endIndex - p)
                if let s = String(data: Data(line[p..<p + n]), encoding: e) { out += s; p += n } else { out += "\u{FFFD}"; p += 1 }
            }
            return out
        }.joined(separator: "\n")
    }

    /// 最常用的几十个字，简繁都算：编码认错了，解出来的净是生僻字
    private static let frequent = Set("的一是不了人我在有他这這个個们們中来來上大为為和国國地到以说說时時要就出会會可也你对對生能而子那得于於着著下自之年过過发發后後作里裡用道行所然家种種事成方多经經么麼去法学學如都同现現当當没沒动動面起看定天分还還进進好小部其些主样樣理心她本前开開但因只从從想实實吗嗎呢吧啊什谁誰".unicodeScalars)

    private static func common(_ s: String) -> Int { s.unicodeScalars.prefix(200_000).reduce(0) { $0 + (frequent.contains($1) ? 1 : 0) } }
    private static func kana(_ s: String) -> Int { s.unicodeScalars.reduce(0) { $0 + ((0x3041...0x30FE).contains($1.value) ? 1 : 0) } }
}

/// 正则照抄 Worker 的写法，在这里换成 ICU 的：\w \d \s \b 只认 JS 那几个字，$ 只认真正的结尾，i 只管 ASCII 字母。
/// 两边的表一不一样，tests/remux.mjs 会比
struct RemuxPattern: @unchecked Sendable {
    private let regex: NSRegularExpression?

    init(_ js: String, _ flags: String = "") {
        regex = try? NSRegularExpression(pattern: Self.translate(Array(js.utf16), flags.contains("i")))
    }

    var isValid: Bool { regex != nil }

    func test(_ s: String) -> Bool {
        var t = s
        // emoji 这种占两个 UTF-16 单元的，JS 的正则算两个字，ICU 算一个：换成两个私用区的字，「最多几个字」才数得一样
        if s.utf16.contains(where: { $0 & 0xF800 == 0xD800 }) { t = RemuxText.string(s.utf16.map { $0 & 0xF800 == 0xD800 ? 0xE000 : $0 }) }
        return regex?.firstMatch(in: t, range: NSRange(location: 0, length: t.utf16.count)) != nil
    }

    private static let word: [ClosedRange<UInt16>] = [0x30...0x39, 0x41...0x5A, 0x5F...0x5F, 0x61...0x7A]

    private static func set(_ ranges: [ClosedRange<UInt16>], not: Bool = false) -> String {
        "[" + (not ? "^" : "") + ranges.map { r in
            [r.lowerBound, r.upperBound].map { "\\u" + String(0x10000 + Int($0), radix: 16).dropFirst() }.joined(separator: "-")
        }.joined() + "]"
    }

    /// 不分大小写：集合里的 ASCII 字母补上另一种写法
    private static func both(_ ranges: [ClosedRange<UInt16>]) -> [ClosedRange<UInt16>] {
        ranges + ranges.flatMap { r -> [ClosedRange<UInt16>] in
            var out: [ClosedRange<UInt16>] = []
            let (a, b) = (max(r.lowerBound, 0x41), min(r.upperBound, 0x5A)), (c, d) = (max(r.lowerBound, 0x61), min(r.upperBound, 0x7A))
            if a <= b { out.append(a + 32...b + 32) }
            if c <= d { out.append(c - 32...d - 32) }
            return out
        }
    }

    private static func translate(_ p: [UInt16], _ ignoreCase: Bool) -> String {
        var out = "", i = 0
        func escape(_ c: UInt16) -> [ClosedRange<UInt16>] {
            switch c {
            case 0x64: return [0x30...0x39]
            case 0x77: return word
            case 0x73, 0x53: return RemuxText.spaces
            case 0x6E: return [0x0A...0x0A]
            default: return [c...c]
            }
        }
        while i < p.count {
            let c = p[i]
            i += 1
            switch c {
            case 0x5C where i < p.count:
                let e = p[i]
                i += 1
                if e == 0x62 { out += "(?:(?<!\(set(word)))(?=\(set(word)))|(?<=\(set(word)))(?!\(set(word))))" }
                else { out += set(escape(e), not: e == 0x53) }
            case 0x5B:
                let not = i < p.count && p[i] == 0x5E
                if not { i += 1 }
                var ranges: [ClosedRange<UInt16>] = []
                while i < p.count, p[i] != 0x5D {
                    var one = [p[i]...p[i]]
                    if p[i] == 0x5C, i + 1 < p.count { i += 1; one = escape(p[i]) }
                    i += 1
                    if one.count == 1, i + 1 < p.count, p[i] == 0x2D, p[i + 1] != 0x5D {
                        i += p[i + 1] == 0x5C ? 2 : 1
                        guard i < p.count, p[i] >= one[0].lowerBound else { return "(" }
                        one = [one[0].lowerBound...p[i]]
                        i += 1
                    }
                    ranges += one
                }
                i += 1
                out += set(ignoreCase ? both(ranges) : ranges, not: not)
            case 0x2E: out += set([0x0A...0x0A, 0x0D...0x0D, 0x2028...0x2029], not: true)
            case 0x24: out += "\\z"
            case _ where ignoreCase && (0x61...0x7A).contains(RemuxText.lower(c)): out += set(both([c...c]))
            default: out += RemuxText.string([c])
            }
        }
        return out
    }
}
