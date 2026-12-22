import Foundation

/// 给 MP4 加字幕轨：文件旁边的 .srt / .ass，播放器自己看不见。做成 tx3g（MP4 自己的字幕就是这种，苹果原生认）：
/// 轨道的说明加进 moov，字幕的内容接在虚拟文件的末尾，原来的媒体数据照旧一个字节不动
extension RemuxMP4 {
    struct Text: Equatable, Sendable {
        struct Line: Equatable, Sendable {
            var start: Double
            var end: Double
            /// 纯文字，换行是 \n
            var text: String
        }
        var lines: [Line]
        /// BCP 47：zh-Hans、en；不知道是 und
        var lang: String
        var name: String
        var forced = false
        var isDefault = false
    }

    /// 一条字幕轨的内容，时间一段接一段（毫秒）：没有字的时候放空的一段，叠在一起的几句拼成几行
    struct TextSamples: Equatable, Sendable {
        var lengths: [Int] = []
        var sizes: [Int] = []
        var data: [UInt8] = []

        init(_ lines: [Text.Line], duration: Double) {
            // 比片子长的切掉：不然整部片会跟着变长
            let last = duration.isFinite && duration > 0 ? Int(min(duration, 1e6) * 1000) : 360_000_000
            func ms(_ s: Double) -> Int { s.isFinite ? min(max(0, Int((min(max(s, 0), 1e6) * 1000).rounded())), last) : 0 }
            let list = lines.map { (from: ms($0.start), to: ms($0.end), text: $0.text) }.filter { $0.to > $0.from && !$0.text.isEmpty }
                .enumerated().sorted { ($0.element.from, $0.offset) < ($1.element.from, $1.offset) }.map(\.element)
            guard !list.isEmpty else { return }
            var cuts = Set(list.flatMap { [$0.from, $0.to] })
            cuts.insert(0)
            if duration.isFinite, duration > 0 { cuts.insert(last) }
            let times = cuts.sorted()
            var next = 0, live: [(from: Int, to: Int, text: String)] = []
            for (k, t) in times.enumerated().dropLast() {
                live.removeAll { $0.to <= t }
                while next < list.count, list[next].from <= t { live.append(list[next]); next += 1 }
                var said: [String] = []
                for l in live where !said.contains(l.text) { said.append(l.text) }
                // 前两个字节写长度，装得下 65535；再长的不是对白
                let words = Array(said.joined(separator: "\n").prefix(2000).utf8)
                lengths.append(times[k + 1] - t)
                sizes.append(words.count + 2)
                data += [UInt8(words.count >> 8 & 255), UInt8(words.count & 255)] + words
            }
        }

        var total: Int { lengths.reduce(0, +) }
    }

    /// trak 盒子。at：内容在虚拟文件里从哪儿起（用 64 位写，长短和它是多少没关系）；scale：影片的时间单位
    static func track(_ t: Text, _ s: TextSamples, id: Int, scale: Int, width: Int, height: Int, at: Int64) -> [UInt8] {
        let w = min(max(width, 160), 16_384), h = min(max(height, 90), 16_384), tall = h / 5, font = min(max(tall / 3, 12), 255)
        let long = min(Int(Double(s.total) * Double(scale) / 1000), 0xffff_ffff)
        var top: [UInt8] = u32(0) + u32(0) + u32(id) + u32(0) + u32(long) + u32(0) + u32(0)
        // 图层、互相替换的那一组（字幕是第 2 组）、音量、空着
        top += u16(0) + u16(Self.textGroup) + u16(0) + u16(0)
        // 靠下的一条：整个画面宽
        top += u32(0x10000) + u32(0) + u32(0) + u32(0) + u32(0x10000) + u32(0) + u32(0) + u32((h - tall) << 16) + u32(0x4000_0000)
        top += u32(w << 16) + u32(tall << 16)

        var style: [UInt8] = zeros(6) + u16(1)
        style += u32(t.forced ? 0xc000_0000 : 0) + [1, 0xff] + u32(0)
        style += u16(0) + u16(0) + u16(tall) + u16(w)
        style += u16(0) + u16(0) + u16(1) + [0, UInt8(font)] + u32(0xffff_ffff)
        style += box("ftab", u16(1) + u16(1) + [9] + Array("Helvetica".utf8))

        var times = u32(s.lengths.count), sizes = u32(0) + u32(s.sizes.count)
        times.reserveCapacity(4 + s.lengths.count * 8)
        for n in s.lengths { times += u32(1) + u32(n) }
        for n in s.sizes { sizes += u32(n) }
        let table = box("stbl", full("stsd", u32(1) + box("tx3g", style)) + full("stts", times)
            + full("stsc", u32(1) + u32(1) + u32(s.sizes.count) + u32(1)) + full("stsz", sizes)
            + full("co64", u32(1) + u32(Int(at >> 32)) + u32(Int(at & 0xffff_ffff))))
        let info = box("minf", full("nmhd", []) + box("dinf", full("dref", u32(1) + full("url ", [], flags: 1))) + table)

        let code = Self.code(t.lang)
        var media = full("mdhd", u32(0) + u32(0) + u32(1000) + u32(s.total) + u16(code) + u16(0))
        media += full("hdlr", u32(0) + Array("sbtl".utf8) + zeros(12) + Array("SubtitleHandler".utf8) + [0])
        if t.lang != "und" { media += full("elng", Array(t.lang.utf8) + [0]) }
        var out = full("tkhd", top, flags: t.isDefault ? 3 : 2) + box("mdia", media + info)
        let name = Array(t.name.prefix(200).utf8)
        if !name.isEmpty { out += box("udta", box("name", name) + full("titl", u16(code) + name + [0])) }
        return box("trak", out)
    }

    /// 字幕都放在这一组里：同一组的一次只放一条
    static let textGroup = 2

    /// mdhd 里的语言只装得下三个字母；分简繁靠 elng
    private static func code(_ lang: String) -> Int {
        let two = lang.lowercased().split(separator: "-").first.map(String.init) ?? "und"
        let known = ["zh": "zho", "en": "eng", "ja": "jpn", "ko": "kor", "fr": "fra", "de": "deu", "es": "spa", "it": "ita", "pt": "por", "ru": "rus",
                     "th": "tha", "vi": "vie", "ar": "ara", "id": "ind", "ms": "msa", "hi": "hin", "tr": "tur", "pl": "pol", "nl": "nld", "sv": "swe",
                     "da": "dan", "nb": "nob", "no": "nor", "fi": "fin", "cs": "ces", "hu": "hun", "el": "ell", "he": "heb", "uk": "ukr", "ro": "ron"]
        let three = Array((known[two] ?? (two.utf8.count == 3 && two.utf8.allSatisfy { (0x61...0x7a).contains($0) } ? two : "und")).utf8)
        return three.reduce(0) { $0 << 5 | Int($1 - 0x60) }
    }

    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] { u32(body.count + 8) + Array(type.utf8) + body }
    private static func full(_ type: String, _ body: [UInt8], flags: Int = 0) -> [UInt8] { box(type, u32(flags) + body) }
    private static func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
    private static func u16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    private static func u32(_ v: Int) -> [UInt8] { u16(v >> 16) + u16(v) }
}
