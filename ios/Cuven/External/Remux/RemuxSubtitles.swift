import Foundation

/// 一条字幕（秒，影片自己的时间）
struct RemuxCue: Codable, Equatable, Sendable {
    var start: Double
    var end: Double
    /// 已经是 WebVTT 的写法：<i><b><u> 留着，别的转义过
    var text: String
    /// 接在时间后面的位置设置，空 = 没有
    var settings = ""

    /// WebVTT 的写法换成纯文字
    static func plain(_ text: String) -> String {
        var out = "", tag = false
        for ch in text {
            if tag { tag = ch != ">" } else if ch == "<" { tag = true } else { out.append(ch) }
        }
        for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&lrm;", ""), ("&rlm;", ""), ("&amp;", "&")] { out = out.replacingOccurrences(of: a, with: b) }
        return out
    }
}

/// 从视频分段里顺手留下来的一个字幕块（原样，单位和簇里的时间一样）
struct RemuxSubtitleBlock: Equatable, Sendable {
    var time: Int
    /// -1 = 没写
    var duration: Int
    var data: Data
}

/// 字幕 → 分段 WebVTT：内封的（SRT / ASS）一段一段从 MKV 里取，外挂的整份读进来再按段切
enum RemuxSubtitles {
    static let top = " line:8%"

    // MARK: 内封

    /// 自己去文件里取。Cues 里写了每一块的位置就只读那几块；没写的把这一段扫一遍
    static func segment(_ index: RemuxIndex, sub i: Int, _ segment: Int, from source: RemuxSource) async throws -> Data {
        guard index.subs.indices.contains(i), (0..<index.segmentCount).contains(segment) else { return vtt([]) }
        let (from, to) = window(index, segment)
        guard let cues = try await cues(index, sub: i, from: from, to: to, source) else { return try await scan(index, i, segment, source) }
        return vtt(cues)
    }

    /// 取过的几句，清洗以前的（清洗要看前后几句）：前后几段都要看的那几句不用一遍遍去要
    final class Book: @unchecked Sendable {
        private let lock = NSLock()
        /// 哪条字幕 → Cues 里的第几句 → 那一句；文件里没有字的是空的
        private var lines: [Int: [Int: [RemuxCue]]] = [:]
        private var count = 0

        func known(_ sub: Int) -> [Int: [RemuxCue]] { lock.withLock { lines[sub] ?? [:] } }

        func note(_ sub: Int, _ new: [Int: [RemuxCue]]) {
            lock.withLock {
                // 两条整部的也就三千句上下；特效字幕有上万句的，攒多了从头记
                if count + new.count > 4000 { (lines, count) = ([:], 0) }
                lines[sub, default: [:]].merge(new) { $1 }
                count += new.count
            }
        }
    }

    /// 从 from 到 to 的几句，清洗过的。Cues 里没写每一块在哪儿的是 nil。book：里面有的不去取，取来的记上
    static func cues(_ index: RemuxIndex, sub i: Int, from: Double, to: Double, _ source: RemuxSource, book: Book? = nil) async throws -> [RemuxCue]? {
        let s = index.subs[i]
        var picks: [Pick] = []
        for p in stride(from: 0, to: s.positions.count - 3, by: 4) {
            let pick = Pick(time: s.positions[p], duration: s.positions[p + 1], cluster: s.positions[p + 2], relative: s.positions[p + 3], at: p / 4)
            let start = index.seconds(pick.time), end = pick.duration >= 0 ? start + index.seconds(pick.duration) : start + 10
            if start < to, end > from { picks.append(pick) }
        }
        guard !s.positions.isEmpty, picks.allSatisfy({ $0.relative >= 0 }) else { return nil }
        // 照文件里的先后：同一刻的几句，哪一段里看都是一样的次序
        picks.sort { ($0.cluster, $0.relative) < ($1.cluster, $1.relative) }
        let known = book?.known(i) ?? [:], missing = picks.filter { known[$0.at] == nil }
        var new = Dictionary(uniqueKeysWithValues: missing.map { ($0.at, [RemuxCue]()) })
        for (p, b) in try await read(missing, s.number, index, source) {
            let duration = b.duration >= 0 ? b.duration : p.duration
            if let c = cue(index, s, p.time, duration, b.frames.first) { new[p.at] = [c] }
        }
        book?.note(i, new)
        return SubtitleClean.clean(picks.flatMap { known[$0.at] ?? new[$0.at] ?? [] }, duration: index.duration, partial: true)
    }

    /// 从 from 到 to 开始的几句，在文件里从哪儿到哪儿（多半不超过）。一句都没有、说不出来的是 nil
    static func span(_ index: RemuxIndex, sub i: Int, from: Double, to: Double) -> Range<Int64>? {
        let p = index.subs[i].positions
        var a = Int.max, b = 0
        for n in stride(from: 0, to: p.count - 3, by: 4) where p[n + 3] >= 0 {
            let t = index.seconds(p[n])
            guard t >= from - 0.001, t < to else { continue }
            a = min(a, index.segmentStart + p[n + 2])
            b = max(b, index.segmentStart + p[n + 2] + 12 + p[n + 3] + 16384)
        }
        return a < b ? Int64(a)..<Int64(b) : nil
    }

    /// 从 RemuxSegment 留下来的块
    static func segment(_ index: RemuxIndex, sub i: Int, _ segment: Int, blocks: [RemuxSubtitleBlock]) -> Data {
        vtt(cues(index, sub: i, blocks: blocks))
    }

    static func cues(_ index: RemuxIndex, sub i: Int, blocks: [RemuxSubtitleBlock]) -> [RemuxCue] {
        guard index.subs.indices.contains(i) else { return [] }
        return SubtitleClean.clean(blocks.compactMap { cue(index, index.subs[i], $0.time, $0.duration, RemuxBytes($0.data)) }, duration: index.duration, partial: true)
    }

    private static func scan(_ index: RemuxIndex, _ i: Int, _ segment: Int, _ source: RemuxSource) async throws -> Data {
        var wants = RemuxSegment.Wants()
        wants.video = false
        wants.subs = [i]
        let parser = RemuxSegment(index, segment, wants: wants), range = index.range(of: segment)
        var at = range.lowerBound
        while at < range.upperBound, !parser.isDone {
            try Task.checkCancellation()
            let d = try await source.read(at..<min(range.upperBound, at + 1 << 20))
            if d.isEmpty { break }
            _ = try parser.feed(d)
            at += Int64(d.count)
        }
        _ = try parser.finish()
        return Self.segment(index, sub: i, segment, blocks: parser.subtitleBlocks(i))
    }

    /// at：Cues 里的第几句
    private struct Pick { var time: Int, duration: Int, cluster: Int, relative: Int, at = 0 }

    // MARK: 图形的

    /// Cues 里写了每一块在哪儿的：只读这一段要的那几块，一块管到下一块为止。nil：没认出来（EngineCaptions.cues）
    static func pictures(_ index: RemuxIndex, sub i: Int, _ segment: Int, from source: RemuxSource, _ captions: EngineCaptions) async throws -> Data? {
        guard index.subs.indices.contains(i), (0..<index.segmentCount).contains(segment) else { return vtt([]) }
        let s = index.subs[i], (from, to) = window(index, segment)
        let all = stride(from: 0, to: s.positions.count - 3, by: 4).map {
            Pick(time: s.positions[$0], duration: s.positions[$0 + 1], cluster: s.positions[$0 + 2], relative: s.positions[$0 + 3])
        }.sorted { $0.time < $1.time }
        // 从这一段开始时还在屏幕上的那块起
        var first = max(0, all.partition { index.seconds($0.time) > from } - 1)
        let end = all.partition { index.seconds($0.time) >= to }
        guard first < end else { return vtt([]) }
        func load(_ r: Range<Int>) async throws -> [(from: Double, length: Double?, data: Data)] {
            try await read(Array(all[r]), s.number, index, source, room: 96 << 10).sorted { $0.0.time < $1.0.time }.compactMap { p, b in
                guard let d = payload(s, b.frames.first) else { return nil }
                let next = all[all.partition { $0.time > p.time }...].first.map { index.seconds($0.time - p.time) }
                let own = max(p.duration, b.duration) > 0 ? index.seconds(max(p.duration, b.duration)) : nil
                return (index.seconds(p.time), [next, own].compactMap { $0 }.min(), d.data)
            }
        }
        var blocks = try await load(first..<end), steps = 0
        while first > 0, steps < 12, let d = blocks.first?.data, !EngineCaptions.stands(d, s.codec) {
            blocks = try await load((first - 1)..<first) + blocks
            first -= 1
            steps += 1
        }
        return await captions.cues(blocks, s, window: (from, to), cut: false).map { vtt(SubtitleClean.clean($0, duration: index.duration, partial: true)) }
    }

    /// 跟着视频那一遍拆出来的。before：前一段的（这一段开头那句可能是从那儿来的）
    static func pictures(_ index: RemuxIndex, sub i: Int, _ segment: Int, before: [RemuxSubtitleBlock], blocks: [RemuxSubtitleBlock], _ captions: EngineCaptions) async -> Data? {
        let s = index.subs[i]
        let list = (before + blocks).compactMap { b -> (from: Double, length: Double?, data: Data)? in
            payload(s, RemuxBytes(b.data)).map { (index.seconds(b.time), b.duration > 0 ? index.seconds(b.duration) : nil, $0.data) }
        }
        return await captions.cues(list, s, window: window(index, segment), cut: true).map { vtt(SubtitleClean.clean($0, duration: index.duration, partial: true)) }
    }

    /// 去掉这条轨的压缩
    private static func payload(_ s: RemuxIndex.Subtitle, _ frame: RemuxBytes?) -> RemuxBytes? {
        guard let d = frame else { return nil }
        if let strip = s.strip { return RemuxBytes([UInt8](strip) + d.array) }
        return s.zlib ? RemuxInflate.zlib(d) : d
    }

    /// 同一个簇里挨着的几块一起读；簇头也要（块的位置从簇头后面算起，簇头长短不一）。同时最多四个请求。room：一块多半不超过这么大
    private static func read(_ picks: [Pick], _ track: Int, _ index: RemuxIndex, _ source: RemuxSource, room: Int = 16384) async throws -> [(Pick, MkvBlock)] {
        struct Window { var cluster: Int, from: Int, to: Int, picks: [Pick] = [] }
        let close = 65536, size = Int(index.size)
        var windows: [Window] = []
        for (_, list) in Dictionary(grouping: picks.enumerated(), by: { $0.element.cluster }).sorted(by: { $0.value[0].offset < $1.value[0].offset }) {
            let start = index.segmentStart + list[0].element.cluster
            guard start < size else { continue }
            windows.append(Window(cluster: start, from: start, to: start + 16))
            for p in list.map(\.element).sorted(by: { $0.relative < $1.relative }) where p.relative < size {
                // 簇头是 5 到 12 个字节
                let from = start + 5 + p.relative, to = start + 12 + p.relative + room, last = windows.count - 1
                if from - (windows[last].to - (windows[last].picks.isEmpty ? 16 : room)) < close {
                    windows[last].to = max(windows[last].to, to)
                    windows[last].picks.append(p)
                } else {
                    windows.append(Window(cluster: start, from: from, to: to, picks: [p]))
                }
            }
        }
        func fetch(_ from: Int, _ to: Int) async throws -> RemuxBytes {
            let a = min(from, size), b = min(max(a, to), size)
            return a == b ? RemuxBytes([]) : RemuxBytes(try await source.read(Int64(a)..<Int64(b)))
        }
        let ranges = windows.map { ($0.from, $0.to) }
        var data = [RemuxBytes](repeating: RemuxBytes([]), count: ranges.count)
        try await withThrowingTaskGroup(of: (Int, RemuxBytes).self) { group in
            var next = 0
            while next < min(4, ranges.count) {
                let n = next
                group.addTask { (n, try await fetch(ranges[n].0, ranges[n].1)) }
                next += 1
            }
            while let (n, d) = try await group.next() {
                data[n] = d
                try Task.checkCancellation()
                if next < ranges.count {
                    let n = next
                    group.addTask { (n, try await fetch(ranges[n].0, ranges[n].1)) }
                    next += 1
                }
            }
        }
        var out: [(Pick, MkvBlock)] = [], base = -1
        for (w, d) in zip(windows, data) {
            if w.from == w.cluster {
                // 不是簇：索引和文件对不上，这一簇的都不要
                base = -1
                if let id = try? Ebml.id(d, 0, d.count), id.value == MkvID.cluster, let sz = try? Ebml.size(d, id.length, d.count) {
                    base = w.cluster + id.length + sz.length
                }
            }
            guard base >= 0 else { continue }
            for p in w.picks {
                let at = base + p.relative
                var u = d, walk = MkvWalk(d, at - w.from, d.count)
                guard var el = try? walk.next() else { continue }
                if el.cut, el.size < 4 << 20 {
                    // 少见的超长字幕块：整块补读
                    u = try await fetch(at, w.from + el.end)
                    walk = MkvWalk(u)
                    guard let again = try? walk.next() else { continue }
                    el = again
                }
                if !el.cut, let b = try? MkvBlock(u, el), b.track == track { out.append((p, b)) }
            }
        }
        return out
    }

    /// 一块 → 一条。没写多久的按 3 秒
    private static func cue(_ index: RemuxIndex, _ s: RemuxIndex.Subtitle, _ time: Int, _ duration: Int, _ frame: RemuxBytes?) -> RemuxCue? {
        guard let d = payload(s, frame) else { return nil }
        var b = d.array
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { b.removeFirst(3) }
        while b.last == 0 { b.removeLast() }
        let u = RemuxText.Units(String(decoding: b, as: UTF8.self).utf16)
        let line: RemuxText.Line
        if s.format == .ass {
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let parts = u.split(separator: 0x2C, maxSplits: 8, omittingEmptySubsequences: false)
            if parts.count == 9 {
                if isStaff(parts[2]) || isStaff(parts[3]) { return nil }
                line = RemuxText.ass(RemuxText.Units(parts[8]))
            } else { line = RemuxText.ass(u) }
        } else { line = plain(u) }
        guard !line.text.isEmpty else { return nil }
        let start = index.seconds(time)
        return RemuxCue(start: start, end: start + (duration >= 0 ? index.seconds(duration) : 3), text: RemuxText.string(line.text), settings: line.top ? top : "")
    }

    private static func plain(_ u: RemuxText.Units) -> RemuxText.Line {
        let l = RemuxText.leftover(u)
        return RemuxText.Line(text: RemuxText.escape(l?.text ?? u), top: l?.top ?? false)
    }

    private static func isStaff(_ u: ArraySlice<UInt16>) -> Bool {
        SubtitleClean.staff.pattern.test(RemuxText.string(RemuxText.Units(RemuxText.trim(u))))
    }

    // MARK: 外挂

    /// 整份解析、清洗。ext：srt / ass / ssa / vtt，带不带点都行。duration：片长，认片尾的署名用（0 = 按最后一条的结束算）
    static func parse(_ file: Data, ext: String, duration: Double = 0) -> [RemuxCue] {
        let e = ext.lowercased(), kind = e.hasPrefix(".") ? String(e.dropFirst()) : e
        // 字幕没有这么大的；ASS 里塞了字体的也够。截在换行上：断在半个字中间，整份会被认成别的编码
        var d = file.prefix(32 << 20)
        if d.count < file.count, let n = d.lastIndex(of: 0x0A) { d = d[...n] }
        var u = RemuxText.newlines(RemuxText.Units(RemuxText.decode(d).utf16))
        if u.first == 0xFEFF { u.removeFirst() }
        let isASS = kind == "ass" || kind == "ssa" || u.indices.contains { u[$0] == 0x5B && RemuxText.has(u[...], $0, "[events]", anyCase: true) }
        return SubtitleClean.clean(isASS ? events(u) : timed(u), duration: duration)
    }

    private static func events(_ u: RemuxText.Units) -> [RemuxCue] {
        var out: [RemuxCue] = [], inside = false
        var start = 1, end = 2, text = 9, style = 3, name = 4
        for raw in u.split(separator: 0x0A) {
            let l = RemuxText.trim(raw)
            guard let first = l.first else { continue }
            if first == 0x5B {
                if RemuxText.has(l, l.startIndex, "[events]", anyCase: true) { inside = true; continue }
                if l.last == 0x5D, !l.contains(where: { $0 == 0x2028 || $0 == 0x2029 }) { if inside { break }; continue }
            }
            guard inside else { continue }
            if let body = after(l, "format") {
                let cols = body.split(separator: 0x2C, omittingEmptySubsequences: false).map { RemuxText.string(RemuxText.Units(RemuxText.trim($0))).lowercased() }
                start = cols.firstIndex(of: "start") ?? start
                end = cols.firstIndex(of: "end") ?? end
                text = cols.firstIndex(of: "text") ?? text
                style = cols.firstIndex(of: "style") ?? -1
                name = cols.firstIndex(of: "name") ?? -1
                continue
            }
            guard let body = after(l, "dialogue") else { continue }
            let parts = body.split(separator: 0x2C, maxSplits: max(0, text), omittingEmptySubsequences: false)
            func part(_ i: Int) -> ArraySlice<UInt16> { parts.indices.contains(i) ? parts[i] : [] }
            guard let a = clock(part(start)), let b = clock(part(end)), b > a, !isStaff(part(style)), !isStaff(part(name)) else { continue }
            let line = RemuxText.ass(RemuxText.Units(part(text)))
            if !line.text.isEmpty { out.append(RemuxCue(start: a, end: b, text: RemuxText.string(line.text), settings: line.top ? top : "")) }
        }
        return out
    }

    /// 「Format :」「Dialogue:」后面的
    private static func after(_ l: ArraySlice<UInt16>, _ word: StaticString) -> ArraySlice<UInt16>? {
        guard RemuxText.has(l, l.startIndex, word, anyCase: true) else { return nil }
        var p = l.startIndex + word.utf8CodeUnitCount
        while p < l.endIndex, RemuxText.isSpace(l[p]) { p += 1 }
        return p < l.endIndex && l[p] == 0x3A ? l[(p + 1)...] : nil
    }

    /// SRT / VTT：空行隔开的一块一块
    private static func timed(_ u: RemuxText.Units) -> [RemuxCue] {
        var out: [RemuxCue] = [], p = 0
        if RemuxText.has(u[...], 0, "WEBVTT"), let n = u.firstIndex(of: 0x0A) { p = n }
        while p < u.count {
            // 一块到下一个空行为止
            var q = p
            while q < u.count, !(u[q] == 0x0A && q + 1 < u.count && u[q + 1] == 0x0A) { q += 1 }
            let lines = RemuxText.trim(u[p..<q]).split(separator: 0x0A, omittingEmptySubsequences: false)
            p = q
            while p < u.count, u[p] == 0x0A { p += 1 }
            guard let at = lines.firstIndex(where: { arrow($0) != nil }), let (a, b) = span(lines[at]), b > a else { continue }
            let line = plain(RemuxText.Units(lines[(at + 1)...].joined(separator: [0x0A])))
            if !line.text.isEmpty { out.append(RemuxCue(start: a, end: b, text: RemuxText.string(line.text), settings: line.top ? top : "")) }
        }
        return out
    }

    private static func arrow(_ l: ArraySlice<UInt16>) -> Int? { l.indices.first { l[$0] == 0x2D && RemuxText.has(l, $0, "-->") } }

    // MARK: 时间

    /// 从 p 起的数字，几位在 range 里；读完 p 停在后面
    private static func digits(_ l: ArraySlice<UInt16>, _ p: inout Int, _ range: ClosedRange<Int>) -> ArraySlice<UInt16>? {
        let from = p
        while p < l.endIndex, p - from < range.upperBound, RemuxText.isDigit(l[p]) { p += 1 }
        return p - from >= range.lowerBound ? l[from..<p] : nil
    }

    private static func number(_ d: ArraySlice<UInt16>) -> Double { d.reduce(0) { $0 * 10 + Double($1 - 0x30) } }

    private static func take(_ l: ArraySlice<UInt16>, _ p: inout Int, _ any: [UInt16]) -> Bool {
        guard p < l.endIndex, any.contains(l[p]) else { return false }
        p += 1
        return true
    }

    /// 时:分:秒.毫秒。hours 是 nil：没有「时」那一格
    private static func clock(_ l: ArraySlice<UInt16>, _ p: inout Int, hours: ClosedRange<Int>?, minutes: ClosedRange<Int>, point: [UInt16]) -> Double? {
        var q = p, h = 0.0
        if let hours {
            guard let d = digits(l, &q, hours), take(l, &q, [0x3A]) else { return nil }
            h = number(d)
        }
        guard let m = digits(l, &q, minutes), take(l, &q, [0x3A]), let s = digits(l, &q, 2...2), take(l, &q, point),
              let f = digits(l, &q, 1...3) else { return nil }
        p = q
        return h * 3600 + number(m) * 60 + number(s) + number(f + [UInt16](repeating: 0x30, count: 3 - f.count)) / 1000
    }

    /// ASS 的一格时间：0:00:01.50
    private static func clock(_ l: ArraySlice<UInt16>) -> Double? {
        for i in l.indices where RemuxText.isDigit(l[i]) {
            var p = i
            if let t = clock(l, &p, hours: 1...12, minutes: 2...2, point: [0x2E, 0x3A]) { return t }
        }
        return nil
    }

    /// 00:00:01,000 --> 00:00:02,000，「时」可以没有
    private static func span(_ l: ArraySlice<UInt16>) -> (Double, Double)? {
        func one(_ p: inout Int) -> Double? {
            clock(l, &p, hours: 1...2, minutes: 1...2, point: [0x2C, 0x2E]) ?? clock(l, &p, hours: nil, minutes: 1...2, point: [0x2C, 0x2E])
        }
        func blanks(_ p: inout Int) { while p < l.endIndex, RemuxText.isSpace(l[p]) { p += 1 } }
        for i in l.indices where RemuxText.isDigit(l[i]) {
            var p = i
            guard let a = one(&p) else { continue }
            blanks(&p)
            guard RemuxText.has(l, p, "-->") else { continue }
            p += 3
            blanks(&p)
            if let b = one(&p) { return (a, b) }
        }
        return nil
    }

    // MARK: 输出

    /// 这一段管哪些时刻
    static func window(_ index: RemuxIndex, _ k: Int) -> (Double, Double) {
        (k == 0 ? 0 : index.seconds(index.cuts[k * 3 + 2]), k + 1 < index.segmentCount ? index.seconds(index.cuts[k * 3 + 5]) : index.duration + 1)
    }

    /// 外挂字幕的一段：cues 是 parse 出来的整份
    static func segment(_ index: RemuxIndex, _ segment: Int, cues: [RemuxCue]) -> Data {
        guard (0..<index.segmentCount).contains(segment) else { return vtt([]) }
        let (from, to) = window(index, segment)
        return vtt(cues.filter { $0.start < to && $0.end > from })
    }

    /// clock：影片的 0 秒对着画面时间戳的哪儿（90 kHz）
    static func vtt(_ cues: [RemuxCue], clock: Int = RemuxIndex.shift * 90000) -> Data {
        var out = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(clock),LOCAL:00:00:00.000\n"
        var last: [RemuxCue] = []
        for (_, c) in cues.enumerated().sorted(by: { ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset) })
        where !c.text.isEmpty && c.end > c.start {
            // ASS 多图层常有完全相同的对白
            if let l = last.first, l.start != c.start || l.end != c.end { last = [] }
            if last.contains(where: { $0.text == c.text }) { continue }
            last.append(c)
            out += "\n\(time(c.start)) --> \(time(c.end))\(c.settings)\n\(c.text)\n"
        }
        return Data(out.utf8)
    }

    private static func time(_ s: Double) -> String {
        let ms = max(0, RemuxMath.rounded(s * 1000))
        func pad(_ v: Int, _ n: Int = 2) -> String { let t = String(v); return String(repeating: "0", count: max(0, n - t.count)) + t }
        return "\(pad(ms / 3_600_000)):\(pad(ms / 60000 % 60)):\(pad(ms / 1000 % 60)).\(pad(ms % 1000, 3))"
    }
}

private extension Array {
    /// 排好序的里头，第一个满足的在哪儿（没有是末尾）
    func partition(_ passes: (Element) -> Bool) -> Int {
        var a = 0, b = count
        while a < b { let m = (a + b) / 2; if passes(self[m]) { b = m } else { a = m + 1 } }
        return a
    }
}
