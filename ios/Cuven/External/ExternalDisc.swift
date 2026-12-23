import Foundation

/// 光盘镜像（ISO）里的正片（用户 2026-12-23 真机截图：「此设备不支持这部影片的格式」——服务器不给转码，App 又只会请它转）。
/// 不下整张盘，也不解密：读一点目录和播放列表，认出正片是镜像里的哪几截，接起来当一份 M2TS / VOB，后面和放普通的 TS 一样（Engine/）。
/// · 蓝光：BDMV/PLAYLIST 里挑正片的那份列表，它说接哪几段、各从几分几秒到几分几秒；CLIPINF 里有现成的索引，拖动进度不用试着找位置；
/// · DVD：VIDEO_TS 里最大的那一套；
/// · 都不是的：里面最大的那个影片文件。
/// 认出来的存在本机（ExternalPlayback 的 ExternalDiscCache），再放时不用重读
struct ExternalDisc: Codable, Equatable, Sendable {
    /// 几段接起来的，时间各走各的：从接好以后的第几个字节起，那儿写着的时刻（90 kHz）是片子的几分几秒（微秒）
    struct Joint: Codable, Equatable, Sendable { var pos: Int64; var raw: Int64; var t: Int64 }

    static let current = 2
    var version = Self.current
    /// 整个镜像多大
    var size: Int64
    /// 接好以后是哪种文件：m2ts、vob；直接放在里面的影片是它自己的扩展名
    var ext: String
    var extents: [DiscExtent]
    /// 蓝光才有的
    var joints: [Joint] = []
    /// 关键帧在哪儿、是几分几秒，隔几 MB 一处：位置、微秒，两个两个的
    var points: [Int64] = []
    /// 两个关键帧最多隔多远（微秒）
    var gap: Int64?
    var duration: Double?
    /// 流的编号 → 语言（eng、zho）：TS 里不写，写在播放列表里
    var languages: [Int: String] = [:]
    /// 第几秒
    var chapters: [Double] = []
    /// DVD 字幕的十六种颜色，照 FFmpeg 的写法
    var palette: String?

    /// 几段画面不是一起编的：不能原样拷，得重新编一遍
    var mixed = false

    /// seconds：服务器说的片长（有几部片子、几集的盘靠它认是哪一部）
    static func open(_ file: ExternalFileReader, lasting seconds: Double? = nil) async throws -> ExternalDisc {
        let volume = try await DiscVolume(DiscBytes(file, head: try await file.read(0..<min(file.size, 512 << 10))))
        var top = try await volume.root()
        // 有的外面多套了一层文件夹
        if !isDisc(top) {
            for f in top.filter(\.isFolder).prefix(8) {
                if let l = try await maybe({ try await volume.list(f) }), isDisc(l) { top = l; break }
            }
        }
        var found: ExternalDisc?
        if let f = named(top, "BDMV") { found = try await bluray(volume, f, seconds) }
        if found == nil, let f = named(top, "VIDEO_TS") { found = try await dvd(volume, f) }
        if found == nil { found = try await loose(volume, top) }
        guard let found, !found.extents.isEmpty else { throw ExternalError.unsupported("disc: nothing to play") }
        // 没传完、被截断的镜像
        guard found.extents.allSatisfy({ $0.at >= 0 && $0.end <= file.size }) else { throw ExternalError.unsupported("disc: cut short") }
        try Task.checkCancellation()
        return found
    }

    private static func maybe<T>(_ f: () async throws -> T) async throws -> T? { try await DiscVolume.maybe(f) }

    /// 蓝光有没有加密：没加密的每 192 个字节的第 5 个都是 0x47。放不了时才看，好说清楚为什么
    func isLocked(_ file: ExternalFileReader) async -> Bool {
        guard ext == "m2ts", let e = extents.first, e.count >= 6144, let d = try? await file.read(e.at..<e.at + 6144), d.count == 6144 else { return false }
        return stride(from: 4, to: 6144, by: 192).filter { d[d.startIndex + $0] == 0x47 }.count < 16
    }

    private static func isDisc(_ l: [DiscVolume.Entry]) -> Bool { named(l, "BDMV") != nil || named(l, "VIDEO_TS") != nil }
    private static func named(_ l: [DiscVolume.Entry], _ name: String) -> DiscVolume.Entry? { l.first { $0.name.uppercased() == name } }

    /// 名字（不带扩展名，大写）→ 文件
    private static func files(_ v: DiscVolume, _ l: [DiscVolume.Entry], _ folder: String, _ ext: String) async throws -> [String: DiscVolume.Entry] {
        guard let f = named(l, folder) else { return [:] }
        let all = try await v.list(f).filter { !$0.isFolder && $0.name.uppercased().hasSuffix("." + ext) }
        return Dictionary(all.map { (String($0.name.uppercased().dropLast(ext.count + 1)), $0) }) { a, _ in a }
    }

    // MARK: 蓝光

    private static func bluray(_ v: DiscVolume, _ folder: DiscVolume.Entry, _ seconds: Double?) async throws -> ExternalDisc? {
        let inside = try await v.list(folder), streams = try await files(v, inside, "STREAM", "M2TS")
        guard !streams.isEmpty else { return nil }
        // 有的盘放了几百份假列表：从大的看起，最多两百份
        var lists: [(name: String, node: DiscVolume.Node)] = []
        for (name, e) in try await files(v, inside, "PLAYLIST", "MPLS") {
            if let n = try await maybe({ try await v.node(e) }), n.size < 2 << 20 { lists.append((name, n)) }
        }
        lists = Array(lists.sorted { ($0.node.size, $1.name) > ($1.node.size, $0.name) }.prefix(200))
        // 正片多半就是最大的那一段：它的索引一起取回来，少跑一趟
        let infos = try await files(v, inside, "CLIPINF", "CLPI")
        var best: (name: String, node: DiscVolume.Node)?
        for (name, e) in streams { if let n = try await maybe({ try await v.node(e) }), n.size > best?.node.size ?? 0 { best = (name, n) } }
        var guess: [DiscExtent] = []
        if let e = best.flatMap({ infos[$0.name] }), let n = try await maybe({ try await v.node(e) }), n.size < 4 << 20 { guess = n.extents }
        try await v.bytes.fetch(lists.flatMap(\.node.extents) + guess)
        var plays: [DiscPlaylist] = []
        for (name, n) in lists {
            if let d = try await maybe({ try await v.data(n) }), let p = DiscPlaylist(d, name: name), p.items.allSatisfy({ streams[$0.clip] != nil }) { plays.append(p) }
        }
        guard var main = DiscPlaylist.main(plays, lasting: seconds) else {
            // 没有列表、列表坏了：就放最大的那段
            return best.map { ExternalDisc(size: v.bytes.size, ext: "m2ts", extents: $0.node.extents) }
        }
        let mixed = try await trim(&main, v, streams)

        // 每一段的索引
        var tables: [(clip: String, node: DiscVolume.Node)] = [], keys: [String: [DiscPlaylist.Key]] = [:]
        for c in Set(main.items.map(\.clip)) { if let e = infos[c], let n = try await maybe({ try await v.node(e) }), n.size < 16 << 20 { tables.append((c, n)) } }
        _ = try await maybe { try await v.bytes.fetch(tables.flatMap(\.node.extents)) }
        for (c, n) in tables {
            try Task.checkCancellation()
            if let d = try await maybe({ try await v.data(n, most: 16 << 20) }) { keys[c] = DiscPlaylist.keys(d) }
        }

        var out = ExternalDisc(size: v.bytes.size, ext: "m2ts", extents: [])
        out.mixed = mixed
        var pos: Int64 = 0, now = 0, begins: [Int] = [], last: Int64?, clips: [String: DiscVolume.Node] = [:]
        for i in main.items {
            guard let e = streams[i.clip] else { return nil }
            let n: DiscVolume.Node
            if let have = clips[i.clip] { n = have } else { n = try await v.node(e); clips[i.clip] = n }
            let k = keys[i.clip] ?? []
            // 从进点（或者它前面）那个关键帧切起，到出点一秒以后的那个为止：声音比同一时刻的画面晚写进文件，切早了接口前面会少一截声音。
            // 多出来的不放（EngineClock）。索引里的时刻只准到 256 分之一格
            let a = k.last { $0.t <= i.start }, b = k.first { $0.t >= i.end + 45_000 && $0.pos > a?.pos ?? 0 }
            let from = min(a?.pos ?? 0, n.size), to = min(b?.pos ?? n.size, n.size), start = a.map { i.start - $0.t > 256 ? $0.t : i.start } ?? i.start
            begins.append(now - (start - i.start))
            guard to > from, i.end > start else { continue }
            out.joints.append(Joint(pos: pos, raw: Int64(start) * 2, t: us(now)))
            var before = start
            for x in k where x.pos >= from && x.pos < to && x.t >= start && x.t < i.end {
                (out.gap, before) = (max(out.gap ?? 0, us(x.t - before)), x.t)
                let at = pos + x.pos - from
                if let last, at - last < 3 << 20 { continue }
                last = at
                out.points += [at, us(now + x.t + 256 - start)]
            }
            out.extents += cut(n.extents, from, to)
            guard out.extents.count < 100_000 else { throw ExternalError.unsupported("disc: too many pieces") }
            pos += to - from
            now += i.end - start
        }
        guard !out.extents.isEmpty else { return nil }
        out.extents = DiscExtent.join(out.extents)
        out.duration = Double(now) / 45_000
        for i in main.items { out.languages.merge(i.languages) { a, _ in a } }
        let marks = main.marks.compactMap { m in main.items.indices.contains(m.item) ? Double(begins[m.item] + m.t - main.items[m.item].start) / 45_000 : nil }
        let inOrder = Set(marks.filter { $0 >= 0 && $0 < Double(now) / 45_000 - 1 }).sorted()
        if inOrder.count > 1 { out.chapters = inOrder }
        return out
    }

    /// 正片前后常接着发行商的片头、警告画面，是另外编的，有的连声音都没有：从它认起的话，整部片都没有声音，画面也解不开。
    /// 和最长的那一段对不上的，短的不要；长的是片子的一部分，留着。回 true：留下的里有另外编的，画面要重新编一遍
    private static func trim(_ p: inout DiscPlaylist, _ v: DiscVolume, _ streams: [String: DiscVolume.Entry]) async throws -> Bool {
        let l = p.items
        guard l.count > 1, let main = l.indices.max(by: { l[$0].length < l[$1].length }) else { return false }
        // 无缝接着的是一起编的，不用看
        var apart = Set(l.indices), i = main
        while i + 1 < l.count, l[i + 1].joined { i += 1; apart.remove(i) }
        i = main
        while i > 0, l[i].joined { i -= 1; apart.remove(i) }
        apart.remove(main)
        guard !apart.isEmpty else { return false }
        // 看每一段开头的参数集：一样的才是一起编的
        var heads: [String: [DiscExtent]] = [:], sets: [String: [UInt8]] = [:]
        for c in [l[main].clip] + Set(apart.map { l[$0].clip }).sorted().prefix(30) {
            if let e = streams[c], let n = try await maybe({ try await v.node(e) }) { heads[c] = cut(n.extents, 0, min(n.size, 196_608)) }
        }
        _ = try await maybe { try await v.bytes.fetch(heads.values.flatMap { $0 }) }
        for (c, e) in heads {
            var d: [UInt8] = []
            for x in e { d += try await maybe({ try await v.bytes.read(x.at, Int(x.count)) })?.b ?? [] }
            sets[c] = DiscPlaylist.sets(DiscData(d), l[main].video)
        }
        var kept: [Int] = [], mixed = false
        for i in l.indices {
            if apart.contains(i) {
                let same = sets[l[main].clip] == nil || sets[l[i].clip] == sets[l[main].clip], short = l[i].length < min(300 * 45_000, l[main].length / 4)
                if short, !same || l[i].table != l[main].table { continue }
                if !same { mixed = true }
            }
            kept.append(i)
        }
        p.items = kept.map { l[$0] }
        p.marks = p.marks.compactMap { m in kept.firstIndex(of: m.item).map { ($0, m.t) } }
        return mixed
    }

    /// 45 kHz → 微秒
    private static func us(_ t: Int) -> Int64 { Int64(t) * 200 / 9 }

    /// 文件里从 a 到 b 的那些字节在哪几截
    private static func cut(_ l: [DiscExtent], _ a: Int64, _ b: Int64) -> [DiscExtent] {
        var at: Int64 = 0, out: [DiscExtent] = []
        for e in l {
            let from = max(a, at), to = min(b, at + e.count)
            if to > from { out.append(DiscExtent(at: e.at + from - at, count: to - from)) }
            at += e.count
        }
        return out
    }

    // MARK: DVD

    private static func dvd(_ v: DiscVolume, _ folder: DiscVolume.Entry) async throws -> ExternalDisc? {
        let all = try await v.list(folder)
        // VTS_03_1.VOB：第 3 套的第 1 块；_0 是菜单
        var sets: [String: [String: DiscVolume.Node]] = [:]
        for e in all {
            let n = e.name.uppercased()
            guard n.count == 12, n.hasPrefix("VTS_"), n.hasSuffix(".VOB"), let part = n.dropFirst(7).first, ("1"..."9").contains(part) else { continue }
            let set = String(n.dropFirst(4).prefix(2))
            if sets[set]?[String(part)] == nil { sets[set, default: [:]][String(part)] = try await v.node(e) }
        }
        func total(_ l: [String: DiscVolume.Node]) -> Int64 { l.values.reduce(0) { $0 + $1.size } }
        guard let main = sets.max(by: { (total($0.value), $1.key) < (total($1.value), $0.key) }), total(main.value) > 0 else { return nil }
        var out = ExternalDisc(size: v.bytes.size, ext: "vob", extents: DiscExtent.join(main.value.sorted { $0.key < $1.key }.flatMap(\.value.extents)))
        // 加密的（CSS）：中间抽一小段看看，写着「加扰」的就是
        if let e = out.extents.max(by: { $0.count < $1.count }), e.count > 1 << 20, let d = try await maybe({ try await v.bytes.read(e.at + e.count / 2 / 2048 * 2048, 128 << 10) }) {
            let packs = stride(from: 0, to: d.count, by: 2048).filter { d.be($0, 4) == 0x1BA && d.be($0 + 14, 3) == 1 && d[$0 + 17] >= 0xBD && d[$0 + 17] != 0xBE && d[$0 + 17] != 0xBF }
            if packs.count > 8, packs.filter({ d[$0 + 20] & 0x30 != 0 }).count > packs.count / 4 { throw ExternalError.unsupported(locked) }
        }
        if let e = named(all, "VTS_\(main.key)_0.IFO"), let d = try await maybe({ try await v.data(try await v.node(e)) }) { out.describe(d) }
        return out
    }

    static let locked = "disc: encrypted"

    /// 声音、字幕是什么语言，字幕用什么颜色（VTS_xx_0.IFO）
    private mutating func describe(_ d: DiscData) {
        guard d.text(0, 12) == "DVDVIDEO-VTS" else { return }
        func code(_ i: Int) -> String? {
            let t = d.text(i + 2, 2).lowercased()
            return t.count == 2 && t.allSatisfy { $0.isASCII && $0.isLetter } && t != "xx" ? t : nil
        }
        // 最长的那一段节目
        let table = d.be(0xCC, 4) * 2048
        func time(_ i: Int) -> Int { (0..<3).reduce(0) { $0 * 60 + (d[i + $1] >> 4) * 10 + (d[i + $1] & 15) } }
        let main = table == 0 ? nil : (0..<min(999, d.be(table, 2))).map { table + d.be(table + 12 + $0 * 8, 4) }.max { time($0 + 4) < time($1 + 4) }
        for i in 0..<min(8, d.be(0x202, 2)) {
            let a = 0x204 + i * 8, base = [0: 0x80, 2: 0x1C0, 3: 0x1C0, 4: 0xA0, 6: 0x88][d[a] >> 5]
            let n = main.map { d[$0 + 0x0C + i * 2] & 0x80 != 0 ? d[$0 + 0x0C + i * 2] & 7 : i } ?? i
            if let base, let l = code(a) { languages[base + n] = l }
        }
        for i in 0..<min(32, d.be(0x254, 2)) {
            guard let l = code(0x256 + i * 6) else { continue }
            // 同一条字幕，4:3、宽屏、加黑边的各有各的编号
            let c = main.map { $0 + 0x1C + i * 4 }, all = c.flatMap { c in d[c] & 0x80 != 0 ? (0..<4).map { d[c + $0] & 31 } : nil } ?? [i]
            for n in all where languages[0x20 + n] == nil { languages[0x20 + n] = l }
        }
        guard let main else { return }
        palette = "palette: " + (0..<16).map { i in
            let p = main + 0xA4 + i * 4, y = 1.164 * Double(d[p + 1] - 16), cr = Double(d[p + 2] - 128), cb = Double(d[p + 3] - 128)
            return [y + 1.596 * cr, y - 0.813 * cr - 0.391 * cb, y + 2.018 * cb].map { String(format: "%02x", Int(min(255, max(0, $0.rounded())))) }.joined()
        }.joined(separator: ", ") + "\n"
    }

    // MARK: 别的

    /// 里面最大的那个影片文件（有人拿 ISO 当压缩包用）
    private static func loose(_ v: DiscVolume, _ top: [DiscVolume.Entry]) async throws -> ExternalDisc? {
        var all = top
        for f in top.filter(\.isFolder).prefix(20) { all += try await maybe({ try await v.list(f) }) ?? [] }
        var best: (ext: String, node: DiscVolume.Node)?
        for e in all where !e.isFolder && ExternalNaming.isVideo(e.name) && !e.name.lowercased().hasSuffix(".iso") {
            if let n = try await maybe({ try await v.node(e) }), n.size > best?.node.size ?? 0 { best = ((e.name as NSString).pathExtension.lowercased(), n) }
        }
        return best.map { ExternalDisc(size: v.bytes.size, ext: $0.ext, extents: $0.node.extents) }
    }
}

/// 蓝光的一份播放列表（BDMV/PLAYLIST/00800.mpls）：接哪几段、各从什么时候到什么时候（45 kHz）
struct DiscPlaylist: Sendable {
    struct Item: Sendable {
        var clip: String
        var start: Int
        var end: Int
        /// 流的编号 → 语言
        var languages: [Int: String] = [:]
        var sounds = 0
        /// 画面有多清楚，只用来比大小
        var picture = 0
        /// 画面是哪条流、哪种编码
        var video = (pid: 0, coding: 0)
        /// 和前一段无缝接着
        var joined = false
        /// 有哪几条流，原样一整张表：和别的段比是不是一样
        var table: [UInt8] = []
        var length: Int { end - start }
    }
    /// 索引里的一个关键帧：什么时候、在这一段的第几个字节
    struct Key: Equatable, Sendable { var t: Int; var pos: Int64 }

    var name: String
    var items: [Item] = []
    var marks: [(item: Int, t: Int)] = []
    var length: Int { items.reduce(0) { $0 + $1.end - $1.start } }

    init?(_ d: DiscData, name: String) {
        guard d.text(0, 4) == "MPLS" else { return nil }
        self.name = name
        var at = d.be(8, 4)
        let count = d.be(at + 6, 2)
        at += 10
        for _ in 0..<min(count, 2000) {
            let p = at + 2, next = p + d.be(at, 2)
            guard next > p + 32, next <= d.count else { return nil }
            var i = Item(clip: d.text(p, 5).uppercased(), start: d.be(p + 12, 4), end: d.be(p + 16, 4))
            guard i.end > i.start else { at = next; continue }
            // 几个机位的：只看第一个
            let q = p + 32 + (d[p + 10] & 0x10 != 0 ? 2 + max(0, d[p + 32] - 1) * 10 : 0)
            i.joined = [5, 6].contains(d[p + 10] & 15)
            i.table = d.part(q + 2, d.be(q, 2)).b
            i.read(d, q)
            items.append(i)
            at = next
        }
        guard !items.isEmpty, items.count == count else { return nil }
        let m = d.be(12, 4)
        for i in 0..<min(2000, d.be(m + 4, 2)) where d[m + 6 + i * 14 + 1] == 1 { marks.append((d.be(m + 6 + i * 14 + 2, 2), d.be(m + 6 + i * 14 + 4, 4))) }
    }

    /// 哪一份是正片。服务器说了片长、又有对得上的，在对得上的里面挑；不然是最长的。
    /// 差不多长的有好几份（几种语言的片头、没有章节的）：有章节的、画面清楚的、声音多的在前，再是编号小的
    static func main(_ all: [DiscPlaylist], lasting seconds: Double?) -> DiscPlaylist? {
        // 同一段放好几遍的是菜单背景、测试画面
        let l = all.filter { p in (Dictionary(grouping: p.items, by: \.clip).values.map(\.count).max() ?? 0) <= 2 }
        guard var goal = l.map(\.length).max() else { return nil }
        if let seconds, seconds > 300 {
            let want = Int(seconds * 45_000)
            if let near = l.map(\.length).min(by: { abs($0 - want) < abs($1 - want) }), abs(near - want) <= max(want / 25, 120 * 45_000) { goal = near }
        }
        func rank(_ p: DiscPlaylist) -> [Int] { [p.marks.count > 1 ? 1 : 0, p.items.map(\.picture).max() ?? 0, p.items.map(\.sounds).max() ?? 0] }
        return l.filter { abs($0.length - goal) <= goal / 50 }.sorted { a, b in
            let x = rank(a), y = rank(b)
            return x == y ? a.name < b.name : y.lexicographicallyPrecedes(x)
        }.first
    }

    /// CLIPINF/00800.clpi 里的索引：一粗一细两张表拼出每个关键帧的时刻和位置
    static func keys(_ d: DiscData) -> [Key] {
        guard d.text(0, 4) == "HDMV" else { return [] }
        let cpi = d.be(16, 4), base = cpi + 6
        guard cpi > 0, d.be(cpi, 4) > 0, d[base + 1] > 0 else { return [] }
        // 第一条就是画面
        let e = base + 2, bits = d.be(e + 2, 6), coarse = bits >> 18 & 0xFFFF, fine = bits & 0x3FFFF, map = base + d.be(e + 8, 4), low = map + d.be(map, 4)
        guard coarse > 0, fine > 0, low + fine * 4 <= d.count, map + 4 + coarse * 8 <= d.count else { return [] }
        var out: [Key] = [], next = 0
        out.reserveCapacity(fine)
        for c in 0..<coarse {
            // 一条接一条往后走：往回指的是坏的
            let a = map + 4 + c * 8, first = max(next, d.be(a, 4) >> 14), t = (d.be(a, 4) & 0x3FFE) << 18, spn = d.be(a + 4, 4) & ~0x1FFFF
            let last = c + 1 < coarse ? d.be(a + 8, 4) >> 14 : fine
            next = max(first, min(last, fine))
            for f in first..<next {
                let x = d.be(low + f * 4, 4), k = Key(t: t + (x >> 17 & 0x7FF) << 8, pos: Int64(spn + x & 0x1FFFF) * 192)
                // 时间从头再来的（一段里有两截时间）：后面的不要
                if let p = out.last, k.pos <= p.pos || k.t <= p.t { continue }
                out.append(k)
            }
        }
        return out
    }

    /// 一段开头那一帧前面的参数集（SPS、PPS，HEVC 还有 VPS），接成一串。别的编码、看不出来的是 nil
    static func sets(_ d: DiscData, _ video: (pid: Int, coding: Int)) -> [UInt8]? {
        guard video.coding == 0x1B || video.coding == 0x24 else { return nil }
        var es: [UInt8] = [], begun = false
        for at in stride(from: 0, to: d.count - 191, by: 192) {
            guard d[at + 4] == 0x47 else { return nil }
            guard d.be(at + 5, 2) & 0x1FFF == video.pid else { continue }
            let head = d[at + 5] & 0x40 != 0
            if head, begun { break }
            begun = begun || head
            guard begun, d[at + 7] & 0x10 != 0 else { continue }
            var from = at + 8 + (d[at + 7] & 0x20 != 0 ? 1 + d[at + 8] : 0)
            if head { from += 9 + d[from + 8] }
            if from < at + 192 { es += d.b[from..<at + 192] }
        }
        // 00 00 01 隔开的一个个单元
        var out: [UInt8] = [], from: Int?, i = 0
        func take(_ to: Int) {
            guard let from, from < to else { return }
            let kind = video.coding == 0x1B ? Int(es[from] & 0x1F) : Int(es[from] >> 1 & 0x3F)
            if (video.coding == 0x1B ? [7, 8] : [32, 33, 34]).contains(kind) { out += es[from..<to].reversed().drop { $0 == 0 }.reversed() + [0, 0, 1] }
        }
        while i + 2 < es.count {
            if es[i] == 0, es[i + 1] == 0, es[i + 2] == 1 { take(i); from = i + 3; i += 3 } else { i += 1 }
        }
        return out.isEmpty ? nil : out
    }
}

private extension DiscPlaylist.Item {
    /// 这一段里有哪几条流（STN_table）：只要语言、有几条声音、画面多大
    mutating func read(_ d: DiscData, _ q: Int) {
        let counts = (0..<3).map { d[q + 4 + $0] } + [d[q + 10]]
        var at = q + 16
        for (kind, n) in zip([0, 1, 2, 2], counts) {
            for _ in 0..<n {
                let entry = at + 1, way = d[entry], pid = d.be(entry + (way == 1 ? 1 : way == 3 ? 2 : 3), 2)
                at += 1 + d[at]
                let about = at + 1, coding = d[about]
                at += 1 + d[at]
                guard at <= q + 2 + d.be(q, 2) else { return }
                switch kind {
                case 0:
                    if video.pid == 0 { video = (pid, coding) }
                    picture = max(picture, [1: 1, 2: 1, 3: 2, 7: 2, 5: 3, 4: 4, 6: 5, 8: 6][d[about + 1] >> 4] ?? 0)
                case 1: sounds += 1; languages[pid] = d.text(about + 2, 3)
                default: languages[pid] = d.text(about + (coding == 0x92 ? 2 : 1), 3)
                }
            }
        }
        languages = languages.filter { $0.value.count == 3 && $0.value != "und" }
    }
}
