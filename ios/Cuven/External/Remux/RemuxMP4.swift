import Foundation

/// MP4 / MOV / M4V 直接放。有三样苹果的播放器放不了，画面数据其实都好好的，只是 moov 里的说明不合它的意：
///  · 样本入口叫 hev1 / dvhe（它只认 hvc1 / dvh1）；
///  · HEVC 的参数集只放在码流里、hvcC 是空的：只有声音，没有画面；
///  · 视频轨标成了停用：同样只有声音。
/// 这里读一遍文件头，把原文件说成一份修好的「虚拟文件」：moov（连同它前面的 ftyp）从内存出，其余字节照旧从原文件取。
/// 补参数集会让 moov 变长 Δ 字节，它后面的整体后移 Δ，块偏移表跟着加 Δ。媒体数据一个字节不动。
///
/// 规矩和 Worker（Stream_v25.js 的 psfixBuild / patchSafariMp4Buffer）是同一套，tests/remux-mp4.mjs 逐字节比对两边。有意不一样的：
///  · 杜比视界 7 档、4 档和基础层同轨的当普通 HEVC 放，不叫 dvh1（见 DolbyVision.unsupported）；
///  · 分片的也打开停用的视频轨：只改一个标志，大小不变；
///  · 样本入口一层一层按盒子读。那边是流式的，只在后面 600 字节里找，hvcC 长一点就看不见后面的杜比配置；
///  · 有一条轨补不成时，别的轨照修；moov 末尾垫着 0 的、大过 24 MB 的也修；
///  · 几条音轨里苹果解不了的（DTS、TrueHD）藏起来，免得选中了没有声音
struct RemuxMP4: Codable, Equatable, Sendable {
    struct Track: Codable, Equatable, Sendable {
        /// 处理类型：vide、soun、text、sbtl、tmcd…
        var kind: String
        /// 样本入口（修好以后的）：hvc1、dvh1、avc1、av01、mp4a、ac-3…
        var format: String
        /// 文件里写的原样：elng 的「zh-Hans」，或者 mdhd 的三个字母（chi 和 zho 都有人写）；没写、写的 und 是 nil
        var lang: String?
        var width: Int?
        var height: Int?
        /// 说不准是 nil（DTS、TrueHD 的样本入口里常常只写个 2）
        var channels: Int?
        /// 修好以后的
        var enabled: Bool
        /// 苹果解得了这一条。AV1 还得看机型（needsAV1）
        var decodable = true
        /// 编码串（RFC 6381）：hvc1.2.4.L153.B0、mp4a.40.2。mp4a 里装的也可能是 MP3（mp4a.6B）、DTS（mp4a.A9），看这一项才分得清
        var codec: String?
    }

    /// 从内存出的那一截：顶替原文件的 [at, at + length)
    struct Patch: Codable, Equatable, Sendable {
        var at: Int64
        var length: Int64
        var data: Data
    }

    enum Piece: Equatable, Sendable {
        case memory(Data)
        case file(Range<Int64>)
    }

    /// 原文件多大
    var size: Int64
    /// 播放器看到的文件多大
    var virtualSize: Int64
    /// 秒；分片的常常没写
    var duration: Double?
    var tracks: [Track]
    var fragmented: Bool
    /// 是 MOV：给播放器的类型写 video/quicktime，不写 video/mp4
    var quicktime: Bool
    /// SDR、PQ、HLG；说不准是 nil
    var range: String?
    /// 杜比视界第几档
    var dvProfile: Int?
    /// 视频轨的编码串（RFC 6381）：hvc1.2.4.L153.B0、dvh1.05.06、avc1.640028
    var codecs: String?
    var frameRate: Double?
    /// 一打开就放的那条音轨苹果解不了（DTS、TrueHD…）：原样放的话，画面在动，没有声音
    var silent = false
    /// 要顶替的那一截；nil = 不用修（或者修不了），整份照原样放
    var patch: Patch?
    /// 接在原文件末尾后面的：外挂字幕的内容（RemuxMP4Text）
    var tail: Data?

    /// 播放器会放的那条视频轨：第一条启用的，封面图不算
    var video: Track? { Self.mainVideo(tracks).map { tracks[$0] } }

    /// 苹果解得了视频轨：H.264 8 位、HEVC / 杜比视界（修好以后）、AV1（看机型，见 needsAV1）、MPEG-4 Simple、ProRes、Motion JPEG
    var playable: Bool { video?.decodable ?? false }

    /// 视频是 AV1：只有带硬解的机型（A17 Pro、M3 起）放得了，要再问一次 VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    var needsAV1: Bool { video.map { $0.format == "av01" || $0.format == "dav1" } ?? false }

    /// 至少有一条苹果解得了的音轨，或者本来就没有声音
    var audioPlayable: Bool {
        let audio = tracks.filter { $0.kind == "soun" }
        return audio.isEmpty || audio.contains { $0.decodable }
    }

    private static let stills: Set<String> = ["jpeg", "png "]

    private static func mainVideo(_ tracks: [Track]) -> Int? {
        let all = tracks.indices.filter { tracks[$0].kind == "vide" }
        let films = all.filter { !stills.contains(tracks[$0].format) }
        let pool = films.isEmpty ? all : films
        return pool.first { tracks[$0].enabled } ?? pool.first
    }

    // MARK: 给播放器的字节

    /// 虚拟文件的一段由哪几截拼成，接起来正好是这一段；超出文件尾的那一截不给
    func pieces(_ range: Range<Int64>) -> [Piece] {
        let body = virtualSize &- Int64(tail?.count ?? 0)
        var out = pieces(from: max(0, range.lowerBound), to: min(body, range.upperBound))
        let x = max(range.lowerBound, body), y = min(range.upperBound, virtualSize)
        if let t = tail, x < y { out.append(.memory(t.subdata(in: (t.startIndex + Int(x - body))..<(t.startIndex + Int(y - body))))) }
        return out
    }

    private func pieces(from: Int64, to: Int64) -> [Piece] {
        guard let p = patch else { return from < to ? [.file(from..<to)] : [] }
        let a = p.at, b = p.at &+ Int64(p.data.count), back = Int64(p.data.count) &- p.length
        var out: [Piece] = []
        if from < min(to, a) { out.append(.file(from..<min(to, a))) }
        let x = max(from, a), y = min(to, b), s = p.data.startIndex
        if x < y { out.append(.memory(x == a && y == b ? p.data : p.data.subdata(in: (s + Int(x - a))..<(s + Int(y - a))))) }
        let rest = max(from, b)
        if rest < to { out.append(.file((rest &- back)..<(to &- back))) }
        return out
    }

    // MARK: 读文件头

    private static let headBytes: Int64 = 64 << 10
    /// 跳过 mdat 以后剩下的不到这么多，就一次读到文件尾：剩下的多半正是 moov，省一个来回
    private static let tailBytes: Int64 = 16 << 20
    /// moov 最多整个读这么大；再大的（十几个小时的录像）只读开头 partBytes：认得出轨道，能原地改的照改，不做会变长的
    private static let moovBytes: Int64 = 32 << 20
    private static let partBytes: Int64 = 4 << 20
    /// 第一帧最多读这么多（参数集在画面前面，几百字节就够）
    private static let sampleBytes: Int64 = 256 << 10

    /// 只读文件头：顶层的盒子、moov、（参数集不在 moov 里时）第一帧的开头。
    /// 不是 MP4、找不到 moov 抛 RemuxError.damaged；读文件时出的错原样往外抛（多半是临时的，不要当成文件坏了）。
    /// texts：加进去的字幕；分片的、moov 读不全的加不了，照原样放
    static func inspect(_ source: RemuxSource, texts: [Text] = []) async throws -> RemuxMP4 {
        let size = source.size
        let found = try await findMoov(source)
        let all = found.length <= moovBytes, want = all ? found.length : partBytes
        var b = found.bytes
        if Int64(b.count) < want { b += try await read(source, found.at + Int64(b.count), want - Int64(b.count)) }

        let moov = Box(type: "moov", at: 0, size: Int(found.length), head: b.u32(0) == 1 ? 16 : 8)
        let top = Boxes(b, moov)
        let fragmented = top["mvex"] != nil
        let quicktime = found.first.type(4) != "ftyp" || found.first.type(8) == "qt  "
        var traks: [Trak] = []
        for t in top.list where t.type == "trak" {
            try Task.checkCancellation()
            traks.append(Trak(b, t, quicktime))
        }

        // 参数集只在码流里的：抄第一帧里的，做一个新的 hvcC。
        // 分片的不做：每个分片里都可能写着绝对位置，整份文件都得跟着改
        var grown: [Int: Grown] = [:]
        let solid = all && !fragmented && top.whole && traks.allSatisfy { $0.whole }
        if solid {
            for (i, t) in traks.enumerated() where t.kind == "vide" && t.single && !t.entries[0].ready {
                guard let c = t.entries[0].hvcc, let sets = t.entries[0].sets, let first = t.firstSample(b), first.size <= size - first.at else { continue }
                let sample = try await read(source, first.at, min(first.size, sampleBytes))
                guard let extra = ParameterSets.inBand(sample, prefix: sets.prefix), let data = sets.box(adding: extra) else { continue }
                grown[i] = Grown(old: c, data: data, sps: sets.sps ?? extra[33]?.first)
            }
        }
        let length = fragmented ? fragmentDuration(b, top) : (Clock(b, top["mvhd"]).seconds ?? traks.compactMap(\.duration).max())
        var out = b, added = solid ? Added(b, top, traks, texts, length ?? 0) : nil
        if let a = added, !enlarge(&out, moov, traks, grown, more: a.bytes, end: found.at + found.length) { out = b; added = nil }
        if added == nil, !grown.isEmpty, !enlarge(&out, moov, traks, grown, more: 0, end: found.at + found.length) { out = b; grown = [:] }
        for (i, g) in grown {
            traks[i].entries[0].ready = true
            traks[i].entries[0].sps = g.sps
        }

        // 改名：参数集齐了的才改。不齐的改了名，苹果的解码器反而连试都不试
        var changed = !grown.isEmpty || added != nil
        for i in traks.indices where traks[i].kind == "vide" {
            for (k, e) in traks[i].entries.enumerated() where e.ready {
                if e.fixedName != e.type {
                    out.name(e.box, e.fixedName)
                    traks[i].entries[k].type = e.fixedName
                    changed = true
                }
                if let d = e.dolby, d.unsupported {
                    out.name(d.box, "free")
                    changed = true
                }
            }
        }

        // 一条启用的视频轨都没有：打开第一条（启用 1 + 在影片里 2）。
        // 有启用的就不动：杜比视界双轨片的增强层、备用角度、章节图本来就该关着
        var tracks = traks.map { describe(b, $0) }
        let films = tracks.indices.filter { tracks[$0].kind == "vide" && !stills.contains(tracks[$0].format) }
        if !films.contains(where: { tracks[$0].enabled }), let i = films.first(where: { tracks[$0].decodable }), let f = traks[i].flag {
            out[f] |= 3
            tracks[i].enabled = true
            changed = true
        }

        // 音轨里有解得了的，也有解不了的：解不了的藏起来。留着的话，默认是它、按语言挑中它，画面照放，没有声音。
        // 一条都解不了的不动，由 ExternalFilm 想办法；分片的也不动，每个分片里还写着那条轨。只读到开头的 moov 看不全，不认
        let sounds = tracks.indices.filter { tracks[$0].kind == "soun" }, good = sounds.filter { tracks[$0].decodable }
        let deaf = sounds.filter { !tracks[$0].decodable && !traks[$0].entries.isEmpty }
        let silent = (sounds.first { tracks[$0].enabled } ?? sounds.first).map(deaf.contains) ?? false
        if all, !fragmented, let first = good.first, !deaf.isEmpty {
            for i in deaf {
                out.name(traks[i].chain[0], "free")
                tracks[i].kind = ""
            }
            if !good.contains(where: { tracks[$0].enabled }), let f = traks[first].flag {
                out[f] |= 3
                tracks[first].enabled = true
            }
            changed = true
        }

        var file = RemuxMP4(size: size, virtualSize: size, tracks: tracks.filter { !$0.kind.isEmpty }, fragmented: fragmented, quicktime: quicktime)
        file.silent = silent
        if changed {
            var data = Data(), at = found.at, from = 0
            // 前面那一截（ftyp 之类）已经在手里就一起放内存：播放器开头那一次请求整段不用回源
            if at <= Int64(found.first.count) { data.append(contentsOf: found.first.prefix(Int(at))); at = 0 }
            var swaps = grown.values.map { (at: $0.old.at, end: $0.old.end, data: $0.data) }
            if let a = added {
                let body = size + Int64(grown.values.reduce(a.bytes) { $0 + $1.delta })
                a.mark(&out)
                swaps.append((a.at, a.at, a.boxes(at: body + 8)))
                file.tail = Data(box("mdat", a.samples.flatMap(\.data)))
                file.tracks += a.texts.map { Track(kind: "sbtl", format: "tx3g", lang: $0.lang == "und" ? nil : $0.lang, enabled: $0.isDefault) }
            }
            for s in swaps.sorted(by: { $0.at < $1.at }) {
                data.append(contentsOf: out[from..<s.at])
                data.append(contentsOf: s.data)
                from = s.end
            }
            data.append(contentsOf: out[from...])
            let old = found.at + Int64(b.count) - at
            file.patch = Patch(at: at, length: old, data: data)
            file.virtualSize = size + Int64(data.count) - old + Int64(file.tail?.count ?? 0)
        }

        file.duration = length
        if let i = mainVideo(tracks), let e = traks[i].entries.first {
            file.dvProfile = e.dolby?.profile
            file.codecs = tracks[i].codec
            file.range = transferRange(b, e)
            file.frameRate = traks[i].frameRate(b)
        }
        return file
    }

    private struct Found {
        var at: Int64
        var length: Int64
        /// moov 已经读到手的那一截（可能是整个）
        var bytes: [UInt8]
        /// 文件开头那一截
        var first: [UInt8]
    }

    /// moov 大多数在开头；在末尾的顺着盒子大小跳过 mdat 去找
    private static func findMoov(_ source: RemuxSource) async throws -> Found {
        let size = source.size
        // 上限是防服务器乱报：后面加加减减不能溢出
        guard size > 64, size < 1 << 60 else { throw RemuxError.damaged("bad size") }
        let first = try await read(source, 0, min(size, headBytes))
        var window = first, base: Int64 = 0, o: Int64 = 0, reads = 1
        // 正常的文件顶层只有几个盒子。坏文件里可能是一长串 8 字节的小盒子，不能一直跟下去
        for _ in 0..<1024 {
            guard size - o >= 8 else { break }
            if o + 16 > base + Int64(window.count), base + Int64(window.count) < size {
                reads += 1
                guard reads <= 16 else { break }
                let left = size - o
                window = try await read(source, o, left <= tailBytes ? left : headBytes)
                base = o
            }
            let r = Int(o - base)
            var n = Int64(window.u32(r)), head: Int64 = 8
            if n == 1 {
                n = r + 16 <= window.count ? Int64(exactly: window.u64(r + 8)) ?? 0 : 0
                head = 16
            } else if n == 0 {
                n = size - o
            }
            guard window.printable(r + 4), n >= head, n <= size - o else { throw RemuxError.damaged(o == 0 ? "not mp4" : "bad box") }
            if window.type(r + 4) == "moov" {
                return Found(at: o, length: n, bytes: Array(window[r...].prefix(Int(n))), first: first)
            }
            o += n
        }
        throw RemuxError.damaged("no moov")
    }

    private static func read(_ source: RemuxSource, _ at: Int64, _ count: Int64) async throws -> [UInt8] {
        guard at >= 0, count > 0, count <= source.size - at else { throw RemuxError.damaged("out of file") }
        try Task.checkCancellation()
        let d = try await source.read(at..<(at + count))
        // 报的大小和真的对不上：文件换过，或者还没传完
        guard Int64(d.count) >= count else { throw RemuxError.damaged("short read") }
        return [UInt8](d.prefix(Int(count)))
    }

    // MARK: 让 moov 变长

    /// 换成更长的 hvcC
    private struct Grown {
        var old: Box
        var data: [UInt8]
        var sps: [UInt8]?
        var delta: Int { data.count - old.size }
    }

    /// 外面各层盒子的大小、所有轨的块偏移（end：原来的 moov 到哪儿为止）。
    /// more：moov 里另外还要加多少（字幕轨）。表说不通、32 位的偏移装不下时回 false：整份照原样放
    private static func enlarge(_ b: inout [UInt8], _ moov: Box, _ traks: [Trak], _ grown: [Int: Grown], more: Int, end: Int64) -> Bool {
        let delta = grown.values.reduce(more) { $0 + $1.delta }
        guard resize(&b, moov, delta) else { return false }
        for (i, g) in grown {
            for box in traks[i].chain + [traks[i].entries[0].box] where !resize(&b, box, g.delta) { return false }
        }
        for t in traks {
            for x in t.tables.list where ["stco", "co64", "saio"].contains(x.type) && !shift(&b, x, after: end, by: Int64(delta)) { return false }
        }
        return true
    }

    /// 要加进 moov 的字幕轨
    private struct Added {
        /// 插在哪儿：最后一条轨后面
        var at: Int
        var texts: [Text] = []
        var samples: [TextSamples] = []
        /// 一共多少字节（和内容放在哪儿无关）
        var bytes = 0
        private var id = 1
        private var scale: Int
        private var size: (width: Int, height: Int)
        /// mvhd 里「下一条轨的编号」
        private let next: Int
        /// 片子自己的字幕轨：写着打没打开、属于哪一组的地方。和加进去的放在一组，不然播放器当成两回事
        private var own: [(flags: Int, group: Int)] = []

        init?(_ b: [UInt8], _ top: Boxes, _ traks: [Trak], _ texts: [Text], _ duration: Double) {
            guard !texts.isEmpty, let last = top.list.last(where: { $0.type == "trak" }), let head = top["mvhd"], head.end - 4 > head.body + 20 else { return nil }
            at = last.end
            next = head.end - 4
            scale = Clock(b, head).scale
            guard scale > 0 else { return nil }
            let film = traks.first { $0.kind == "vide" && $0.enabled } ?? traks.first { $0.kind == "vide" }
            size = (film?.width ?? 1280, film?.height ?? 720)
            for (t, x) in zip(top.list.filter { $0.type == "trak" }, traks) {
                guard let h = Boxes(b, t)["tkhd"], h.end - h.body >= 84 else { return nil }
                let wide = b[h.body] == 1
                id = max(id, b.u32(h.body + (wide ? 20 : 12)) + 1)
                if ["sbtl", "subt", "clcp"].contains(x.kind) { own.append((h.body + 3, h.body + (wide ? 46 : 34))) }
            }
            for t in texts.prefix(40) {
                let s = TextSamples(t.lines, duration: duration)
                if s.data.isEmpty { continue }
                self.texts.append(t)
                samples.append(s)
            }
            guard !samples.isEmpty, id < 0xffff_0000 else { return nil }
            bytes = boxes(at: 0).count
        }

        /// at：第一条轨的内容在虚拟文件里的位置，后面的一条接一条
        func boxes(at: Int64) -> [UInt8] {
            var out: [UInt8] = [], from = at
            for (k, t) in texts.enumerated() {
                out += RemuxMP4.track(t, samples[k], id: id + k, scale: scale, width: size.width, height: size.height, at: from)
                from += Int64(samples[k].data.count)
            }
            return out
        }

        func mark(_ b: inout [UInt8]) {
            b.put32(next, id + texts.count)
            for t in own {
                (b[t.group], b[t.group + 1]) = (0, UInt8(RemuxMP4.textGroup))
                // 一组里只能有一条是默认打开的
                if texts.contains(where: \.isDefault) { b[t.flags] &= ~1 }
            }
        }
    }

    private static func resize(_ b: inout [UInt8], _ box: Box, _ delta: Int) -> Bool {
        let n = box.size + delta
        if box.head == 16 { b.put64(box.at + 8, UInt64(n)); return true }
        guard n <= 0xffff_ffff else { return false }
        b.put32(box.at, n)
        return true
    }

    /// 一张块偏移表：落在 moov 后面的加 delta，前面的不动
    private static func shift(_ b: inout [UInt8], _ box: Box, after end: Int64, by delta: Int64) -> Bool {
        guard box.body + 8 <= box.end else { return false }
        var p = box.body + 4, wide = box.type == "co64"
        if box.type == "saio" {
            wide = b[box.body] == 1
            if b[box.body + 3] & 1 == 1 { p += 8 }        // aux_info_type 和它的参数
        }
        guard p + 4 <= box.end else { return false }
        let n = b.u32(p), w = wide ? 8 : 4
        p += 4
        guard n <= (box.end - p) / w else { return false }
        for _ in 0..<n {
            guard let o = wide ? Int64(exactly: b.u64(p)) : Int64(b.u32(p)) else { return false }
            if o >= end {
                let (s, over) = o.addingReportingOverflow(delta)
                guard !over, s >= 0, wide || s <= 0xffff_ffff else { return false }
                if wide { b.put64(p, UInt64(s)) } else { b.put32(p, Int(s)) }
            }
            p += w
        }
        return true
    }

    // MARK: 说明

    private static func describe(_ b: [UInt8], _ t: Trak) -> Track {
        var out = Track(kind: t.kind, format: t.entries.first?.type ?? "", lang: t.lang, enabled: t.enabled)
        guard t.kind == "vide" || t.kind == "soun" else { return out }
        guard let e = t.entries.first else { out.decodable = false; return out }
        if t.kind == "vide" {
            let w = b.u16(e.box.at + 32), h = b.u16(e.box.at + 34)
            out.width = w > 0 ? w : t.width
            out.height = h > 0 ? h : t.height
            out.decodable = decodesVideo(b, e)
            out.codec = videoCodec(b, e)
        } else {
            (out.codec, out.channels, out.decodable) = audio(b, e)
        }
        return out
    }

    private static func decodesVideo(_ b: [UInt8], _ e: Entry) -> Bool {
        switch e.type {
        case "hvc1", "dvh1":
            // 走到这儿还叫 dvh1 的 7 档、4 档：单独成轨的增强层，自己不是一幅画
            let layer = e.type == "dvh1" && (e.dolby?.profile == 7 || e.dolby?.profile == 4)
            return e.ready && !layer
        case "avc1", "avc3":
            return e.kids["avcC"].map { avc8bit(b, $0) } ?? false
        case "av01", "dav1", "jpeg", "apch", "apcn", "apcs", "apco", "ap4h", "ap4x":
            return true
        case "mp4v":
            // 只解得了 Simple（profile_and_level 的高 4 位是 0）；DivX / Xvid 多半是 Advanced Simple
            return mpeg4(b, e).map { $0 >> 4 == 0 } ?? false
        default:
            return false
        }
    }

    /// H.264 只有 Baseline、Main、High 有硬解：10 位、4:2:2、4:4:4（连同 x264 的无损）都是别的档次。
    /// avcC 里没有 SPS / PPS 的也放不了
    private static func avc8bit(_ b: [UInt8], _ box: Box) -> Bool {
        let end = min(box.end, b.count)
        guard box.body + 7 <= end else { return false }
        var p = box.body + 6, profile: UInt8?
        for _ in 0..<(b[box.body + 5] & 0x1f) {
            let n = b.u16(p)
            guard n > 3, p + 2 + n <= end else { return false }
            profile = profile ?? b[p + 3]
            p += 2 + n
        }
        guard let profile, p < end, b[p] > 0 else { return false }
        return [66, 77, 100].contains(profile)
    }

    /// MPEG-4 第 2 部分的 profile_and_level；mp4v 里装的是别的（MPEG-2、JPEG）、没写是 nil
    private static func mpeg4(_ b: [UInt8], _ e: Entry) -> Int? {
        guard let d = e.kids["esds"].flatMap({ decoder(b, $0) }), d.type == 0x20 else { return nil }
        let v = d.info
        return (0..<max(0, v.count - 4)).first { v[$0] == 0 && v[$0 + 1] == 0 && v[$0 + 2] == 1 && v[$0 + 3] == 0xb0 }.map { Int(v[$0 + 4]) }
    }

    private static let audioFormats: Set<String> = [
        "ac-3", "ec-3", "alac", "fLaC", "Opus", "apac", ".mp3", "lpcm", "sowt", "twos", "in24", "in32", "fl32", "fl64", "raw ", "NONE",
        "ipcm", "fpcm", "ulaw", "alaw", "ima4", "samr", "sawb",
    ]

    /// 编码串、声道数、解不解得了。样本入口里的声道数常常只写个 2，编码自己的配置盒里才是真的
    private static func audio(_ b: [UInt8], _ e: Entry) -> (String?, Int?, Bool) {
        // MOV 的第二版声音说明把声道数挪到了后面
        var count: Int? = e.soundVersion == 2 ? b.u32(e.box.at + 48) : b.u16(e.box.at + 24)
        var ok = audioFormats.contains(e.type), codec = e.type
        func byte(_ x: Box, _ o: Int) -> Int { x.body + o < min(x.end, b.count) ? Int(b[x.body + o]) : 0 }
        /// acmod 和 lfeon 这 4 位
        func dolby(_ v: Int) -> Int { [2, 1, 2, 3, 3, 4, 4, 5][v >> 1 & 7] + (v & 1) }
        switch e.type {
        case "mp4a":
            ok = true
            guard let d = e.kids["esds"].flatMap({ decoder(b, $0) }) else { break }
            codec += "." + String(d.type, radix: 16, uppercase: true)
            switch d.type {
            case 0x40, 0x66, 0x67, 0x68:                // AAC：MPEG-4 的、MPEG-2 的
                guard let a = aac(d.info) else { break }
                if d.type == 0x40 { codec += ".\(a.kind)" }
                count = a.channels ?? count
            case 0x69, 0x6b:                            // MP3、MP2
                break
            default:                                    // DTS、Vorbis 之类也有人塞进 mp4a
                ok = false
                count = nil
            }
        case "ac-3":
            if let x = e.kids["dac3"] { count = dolby(byte(x, 1) >> 2 & 15) }
        case "ec-3":
            guard let x = e.kids["dec3"] else { break }
            var n = dolby(byte(x, 3) & 15)
            // 7.1 是 5.1 加一路附属流，附属流里是哪些声道另写了 9 位；成对的算两个
            if byte(x, 4) >> 1 & 15 > 0 {
                let place = (byte(x, 4) & 1) << 8 | byte(x, 5)
                for (bit, c) in [2, 2, 1, 1, 2, 2, 2, 1, 1].enumerated() where place >> bit & 1 == 1 { n += c }
            }
            count = n
        case "Opus":
            if let x = e.kids["dOps"] { count = byte(x, 1) }
        default:
            if !ok, count == 2 { count = nil }
        }
        return (codec, count.flatMap { (1...64).contains($0) ? $0 : nil }, ok)
    }

    /// esds：解码器类型（objectTypeIndication）和解码器自己的配置
    private static func decoder(_ b: [UInt8], _ box: Box) -> (type: Int, info: [UInt8])? {
        var p = box.body + 4
        let end = min(box.end, b.count)
        /// 一个描述符：一字节标签、最多四字节的长度
        func open(_ tag: UInt8) -> Int? {
            guard p < end, b[p] == tag else { return nil }
            p += 1
            var n = 0
            for _ in 0..<4 {
                guard p < end else { return nil }
                let x = b[p]
                p += 1
                n = n << 7 | Int(x & 0x7f)
                if x & 0x80 == 0 { break }
            }
            return n
        }
        guard open(3) != nil, p + 3 <= end else { return nil }
        let flags = b[p + 2]
        p += 3
        if flags & 0x80 != 0 { p += 2 }
        if flags & 0x40 != 0 { p += 1 + (p < end ? Int(b[p]) : 0) }
        if flags & 0x20 != 0 { p += 2 }
        guard open(4) != nil, p + 13 <= end else { return nil }
        let type = Int(b[p])
        p += 13
        guard let n = open(5) else { return (type, []) }
        return (type, Array(b[p..<min(end, p + n)]))
    }

    /// AAC 的配置：哪一种（2 LC、5 HE、29 HEv2、42 xHE）、几个声道
    private static func aac(_ info: [UInt8]) -> (kind: Int, channels: Int?)? {
        var r = Bits(info)
        var kind = r.u(5)
        if kind == 31 { kind = 32 + r.u(6) }
        if r.u(4) == 15 { r.skip(24) }
        let c = r.u(4)
        guard !r.failed, kind > 0 else { return nil }
        // 单声道的 HE-AACv2 解出来是立体声
        if c == 1, kind == 29 { return (kind, 2) }
        return (kind, [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 7: 8, 11: 7, 12: 8, 13: 24, 14: 8][c])
    }

    private static func videoCodec(_ b: [UInt8], _ e: Entry) -> String? {
        func two(_ v: Int, _ radix: Int = 10) -> String { (v < radix ? "0" : "") + String(v, radix: radix) }
        /// 配置盒的内容；至少要有 n 个字节
        func body(_ name: String, _ n: Int) -> [UInt8]? {
            guard let x = e.kids[name], x.body + n <= min(x.end, b.count) else { return nil }
            return Array(b[x.body..<(x.body + n)])
        }
        // dvh1、dvhe、dav1
        if e.type.hasPrefix("d"), let d = e.dolby { return "\(e.type).\(two(d.profile)).\(two(d.level))" }
        switch e.type {
        case "hvc1", "hev1":
            guard let h = body("hvcC", 13) else { break }
            // 兼容标志按位倒过来写，约束标志去掉末尾的 0（ISO 14496-15 附录 E）
            let flags = UInt32(h.u32(2)), back = (0..<32).reduce(UInt32(0)) { $0 | (flags >> (31 - $1) & 1) << $1 }
            var limits = Array(h[6..<12])
            while limits.last == 0 { limits.removeLast() }
            return "\(e.type).\(["", "A", "B", "C"][Int(h[1] >> 6)])\(h[1] & 31).\(String(back, radix: 16, uppercase: true))"
                + ".\(h[1] & 32 != 0 ? "H" : "L")\(h[12])" + limits.map { "." + String($0, radix: 16, uppercase: true) }.joined()
        case "avc1", "avc3":
            guard let a = body("avcC", 4) else { break }
            return "\(e.type)." + a.dropFirst().map { two(Int($0), 16) }.joined()
        case "av01":
            guard let a = body("av1C", 3) else { break }
            let depth = a[2] & 0x40 == 0 ? 8 : a[2] & 0x20 == 0 ? 10 : 12
            return "av01.\(a[1] >> 5).\(two(Int(a[1] & 31)))\(a[2] & 0x80 == 0 ? "M" : "H").\(two(depth))"
        case "mp4v":
            guard let d = e.kids["esds"].flatMap({ decoder(b, $0) }) else { break }
            return "mp4v." + String(d.type, radix: 16) + (mpeg4(b, e).map { ".\($0)" } ?? "")
        default:
            break
        }
        return e.type.isEmpty ? nil : e.type
    }

    /// 先看 colr，没写的看 HEVC 的 SPS，再没有看杜比视界的兼容编号
    private static func transferRange(_ b: [UInt8], _ e: Entry) -> String? {
        // 5 档、10.0 用自己的色彩空间（IPTPQc2），只有 PQ 一种；colr 和 SPS 里写的不作数
        if let d = e.dolby, d.profile == 5 || d.profile == 10 && d.compat == 0 { return "PQ" }
        var code: Int?
        if let x = e.kids.list.first(where: { $0.type == "colr" && ["nclx", "nclc"].contains(b.type($0.body)) }), x.body + 10 <= min(x.end, b.count) {
            code = b.u16(x.body + 6)
        }
        if code == nil || code == 2 { code = e.sps.flatMap(hevcTransfer) }
        switch code {
        case nil, 2?: return [1: "PQ", 2: "SDR", 4: "HLG", 6: "PQ"][e.dolby?.compat ?? 0]
        case 16?: return "PQ"
        case 18?: return "HLG"
        default: return "SDR"
        }
    }

    /// 分片的：mvhd 里的时长不算后面的分片，要看 mehd；没写就是不知道
    private static func fragmentDuration(_ b: [UInt8], _ top: Boxes) -> Double? {
        let clock = Clock(b, top["mvhd"])
        guard clock.scale > 0, let x = top["mvex"].flatMap({ Boxes(b, $0)["mehd"] }) else { return nil }
        let wide = b.u16(x.body) >> 8 == 1
        guard x.body + (wide ? 12 : 8) <= min(x.end, b.count) else { return nil }
        let n = wide ? Double(b.u64(x.body + 4)) : Double(b.u32(x.body + 4))
        return n > 0 ? n / Double(clock.scale) : nil
    }

    /// HEVC 的 SPS 里 VUI 写的传输特性（16 是 PQ、18 是 HLG）；没写、读不通是 nil。
    /// 前面那些用不着的字段长短不定，得一个一个数过去；个数都按规范的上限卡住
    private static func hevcTransfer(_ nal: [UInt8]) -> Int? {
        var r = Bits(unescape(nal.prefix(4096)), from: 2)
        r.skip(4)
        let layers = r.u(3)
        r.skip(1 + 88 + 8)                              // 嵌套标志、profile / tier / 兼容和约束标志、level
        let present = (0..<layers).map { _ in (r.flag(), r.flag()) }
        if layers > 0 { r.skip(2 * (8 - layers)) }
        for (profile, level) in present { r.skip((profile ? 88 : 0) + (level ? 8 : 0)) }
        _ = r.ue()
        if r.ue() == 3 { r.skip(1) }                    // 色度格式
        _ = r.ue(); _ = r.ue()                          // 宽、高
        if r.flag() { for _ in 0..<4 { _ = r.ue() } }   // 裁剪
        _ = r.ue(); _ = r.ue()                          // 位深
        let poc = r.ue() + 4
        for _ in (r.flag() ? 0 : layers)...layers { _ = r.ue(); _ = r.ue(); _ = r.ue() }
        for _ in 0..<6 { _ = r.ue() }
        if r.flag(), r.flag() {                         // 量化矩阵
            for size in 0..<4 {
                for _ in 0..<(size == 3 ? 2 : 6) {
                    guard r.flag() else { _ = r.ue(); continue }
                    if size > 1 { _ = r.ue() }
                    for _ in 0..<min(64, 1 << (4 + size * 2)) { _ = r.ue() }
                }
            }
        }
        r.skip(2)
        if r.flag() { r.skip(8); _ = r.ue(); _ = r.ue(); r.skip(1) }          // PCM
        let sets = r.ue()                               // 短期参考帧集
        guard sets <= 64, poc <= 16 else { return nil }
        var last = 0
        for i in 0..<sets {
            if i > 0, r.flag() {                        // 照着前一个集推出来的
                r.skip(1)
                _ = r.ue()
                last = (0...last).reduce(0) { n, _ in r.flag() || r.flag() ? n + 1 : n }
            } else {
                last = r.ue() + r.ue()
                guard last <= 32 else { return nil }
                for _ in 0..<last { _ = r.ue(); r.skip(1) }
            }
        }
        if r.flag() {                                   // 长期参考帧
            let n = r.ue()
            guard n <= 32 else { return nil }
            r.skip(n * (poc + 1))
        }
        r.skip(2)
        guard r.flag() else { return nil }              // 有没有 VUI
        if r.flag(), r.u(8) == 255 { r.skip(32) }       // 像素宽高比
        if r.flag() { r.skip(1) }                       // 过扫描
        guard r.flag() else { return nil }
        r.skip(4)
        guard r.flag() else { return nil }
        r.skip(8)                                       // 三原色
        let code = r.u(8)
        return r.failed ? nil : code
    }

    /// 去掉防竞争字节（00 00 03 里的 03）
    private static func unescape(_ nal: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = [], zeros = 0
        out.reserveCapacity(nal.count)
        for x in nal {
            if zeros >= 2, x == 3 { zeros = 0; continue }
            out.append(x)
            zeros = x == 0 ? zeros + 1 : 0
        }
        return out
    }
}

// MARK: - moov 里的东西（位置都从 moov 的开头算）

/// 收在里面，不放在顶层：Box、Entry 这种名字，App 别处再有一个就编不过
private extension RemuxMP4 {
    struct Box {
        var type: String
        var at: Int
        var size: Int
        /// 盒子头多长：8，或者 16（64 位大小）
        var head: Int
        var body: Int { at + head }
        var end: Int { at + size }
    }

    /// 一层盒子。只拿到 moov 开头的时候，最后那个盒子可以伸出 b 外面（里面读到哪儿算哪儿）
    struct Boxes {
        var list: [Box] = []
        /// 这一层读到了底；碰到说不通的就停在那儿，是 false
        var whole = false

        subscript(_ type: String) -> Box? { list.first { $0.type == type } }

        init() {}
        init(_ b: [UInt8], _ parent: Box) { self.init(b, parent.body, parent.end) }

        init(_ b: [UInt8], _ from: Int, _ to: Int) {
            var o = from
            // 末尾不足 8 字节的零头不管（有的 udta 末尾垫 4 个 0）
            while to - o >= 8 {
                guard o + 8 <= b.count, list.count < 1024 else { return }
                var size = b.u32(o), head = 8
                // MOV 拿 0 当这一层的结束标记
                if size == 0, b.u32(o + 4) == 0 { break }
                if size == 1 {
                    guard o + 16 <= b.count else { return }
                    size = Int(exactly: b.u64(o + 8)) ?? 0
                    head = 16
                } else if size == 0 {
                    size = to - o
                }
                guard size >= head, size <= to - o, b.printable(o + 4) else { return }
                list.append(Box(type: b.type(o + 4), at: o, size: size, head: head))
                o += size
            }
            whole = true
        }
    }

    /// mvhd、mdhd 开头是一样的：时间单位和时长
    struct Clock {
        var scale = 0
        var seconds: Double?
        /// 时长后面那个字节的位置（mdhd 在这儿写语言）；0 = 没有这个盒子
        var next = 0

        init(_ b: [UInt8], _ box: Box?) {
            guard let x = box, x.body + 4 <= b.count else { return }
            let wide = b[x.body] == 1, after = x.body + (wide ? 32 : 20)
            guard after <= min(x.end, b.count) else { return }
            next = after
            scale = b.u32(x.body + (wide ? 20 : 12))
            let n = wide ? b.u64(x.body + 24) : UInt64(b.u32(x.body + 16))
            // 全是 1 = 不知道
            guard scale > 0, n > 0, n != (wide ? .max : 0xffff_ffff) else { return }
            seconds = Double(n) / Double(scale)
        }
    }

    struct Trak {
        var kind = ""
        var lang: String?
        var scale = 0
        var duration: Double?
        /// 画面显示多大（tkhd）；样本入口里没写大小时用
        var width: Int?
        var height: Int?
        /// tkhd 标志的最低那个字节在哪
        var flag: Int?
        var enabled = false
        /// trak、mdia、minf、stbl、stsd：样本入口变长时，外面这几层都要跟着加大
        var chain: [Box] = []
        /// stbl 里的各张表
        var tables = Boxes()
        var entries: [Entry] = []
        /// 只有一个样本入口：第一帧用的一定是它
        var single = false
        /// 每一层都读到了底。没到底的那种，偏移表可能藏在没读懂的后半截里，不能让 moov 变长
        var whole = false

        init(_ b: [UInt8], _ box: Box, _ quicktime: Bool) {
            let top = Boxes(b, box)
            if let h = top["tkhd"], h.body + 4 <= min(h.end, b.count) {
                flag = h.body + 3
                enabled = b[h.body + 3] & 1 == 1
                let p = h.body + (b[h.body] == 1 ? 88 : 76)
                if p + 8 <= h.end {
                    width = b.u16(p) > 0 ? b.u16(p) : nil
                    height = b.u16(p + 4) > 0 ? b.u16(p + 4) : nil
                }
            }
            guard let mdia = top["mdia"] else { return }
            let media = Boxes(b, mdia), clock = Clock(b, media["mdhd"])
            scale = clock.scale
            duration = clock.seconds
            lang = Trak.language(b, media["elng"], code: clock.next, quicktime)
            if let h = media["hdlr"], h.body + 12 <= min(h.end, b.count) { kind = b.type(h.body + 8) }
            guard let minf = media["minf"] else { return }
            let info = Boxes(b, minf)
            guard let stbl = info["stbl"] else { return }
            tables = Boxes(b, stbl)
            guard let stsd = tables["stsd"], stsd.body + 8 <= min(stsd.end, b.count) else { return }
            chain = [box, mdia, minf, stbl, stsd]
            whole = top.whole && media.whole && info.whole && tables.whole
            let n = b.u32(stsd.body + 4)
            var o = stsd.body + 8
            for _ in 0..<min(n, 16) {
                let size = b.u32(o)
                guard o + 8 <= b.count, size >= 16, size <= stsd.end - o else { break }
                entries.append(Entry(b, Box(type: b.type(o + 4), at: o, size: size, head: 8), kind, stsd: Int(b[stsd.body])))
                o += size
            }
            single = n == 1 && entries.count == 1
        }

        /// 第一帧在原文件里的位置和大小：第一个块的偏移，加上 stsz 的第一项
        func firstSample(_ b: [UInt8]) -> (at: Int64, size: Int64)? {
            guard let co = tables["stco"] ?? tables["co64"], let sz = tables["stsz"] else { return nil }
            let wide = co.type == "co64"
            guard co.body + (wide ? 16 : 12) <= co.end, b.u32(co.body + 4) > 0,
                  let at = wide ? Int64(exactly: b.u64(co.body + 8)) : Int64(b.u32(co.body + 8)), sz.body + 12 <= sz.end else { return nil }
            var size = b.u32(sz.body + 4)
            if size == 0 {
                guard b.u32(sz.body + 8) > 0, sz.body + 16 <= sz.end else { return nil }
                size = b.u32(sz.body + 12)
            }
            return size > 0 ? (at, Int64(size)) : nil
        }

        /// 每秒几帧。一种间隔占了九成五以上就按它算（24000/1001 要准）；
        /// 不然取平均：毫秒精度的时间戳，间隔一会儿 41 一会儿 42，单看哪一种都不对
        func frameRate(_ b: [UInt8]) -> Double? {
            guard scale > 0, let x = tables["stts"], x.body + 8 <= min(x.end, b.count) else { return nil }
            var frames = 0.0, ticks = 0.0, best = (count: 0, step: 0)
            for i in 0..<min(b.u32(x.body + 4), (min(x.end, b.count) - x.body - 8) / 8) {
                let n = b.u32(x.body + 8 + i * 8), step = b.u32(x.body + 12 + i * 8)
                frames += Double(n)
                ticks += Double(n) * Double(step)
                if n > best.count { best = (n, step) }
            }
            let steady = best.step > 0 && Double(best.count) >= frames * 0.95
            let rate = steady ? Double(scale) / Double(best.step) : ticks > 0 ? frames * Double(scale) / ticks : 0
            return rate >= 1 && rate <= 1000 ? rate : nil
        }

        /// 老的 QuickTime 写的是 Macintosh 的语言编号，从 0（英语）数起
        private static let macintosh = ("eng fra deu ita nld swe spa dan por nor heb jpn ara fin ell isl mlt tur hrv zho urd hin tha kor lit pol hun est lav "
            + "sme fao fas rus zho").split(separator: " ").map(String.init)

        /// code：mdhd 里那两个字节的位置（0 = 没有 mdhd）
        private static func language(_ b: [UInt8], _ elng: Box?, code at: Int, _ quicktime: Bool) -> String? {
            if let x = elng, x.body + 4 < min(x.end, b.count) {
                let s = b[(x.body + 4)..<min(x.end, b.count)].prefix { $0 != 0 }
                let ok = s.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) || $0 == 0x2d }
                if ok, (2...35).contains(s.count), !s.elementsEqual("und".utf8) { return String(decoding: s, as: UTF8.self) }
            }
            guard at > 0, at + 2 <= b.count else { return nil }
            let code = b.u16(at)
            // MOV 里 0 就是英语；MP4 里没有这一套，是没写
            if code < 0x400 { return quicktime && code < macintosh.count ? macintosh[code] : nil }
            let s = [10, 5, 0].map { UInt8(code >> $0 & 31) + 0x60 }
            guard s.allSatisfy({ (0x61...0x7a).contains($0) }), !s.elementsEqual("und".utf8) else { return nil }
            return String(decoding: s, as: UTF8.self)
        }
    }

    /// 一个样本入口
    struct Entry {
        var type: String
        var box: Box
        var kids = Boxes()
        /// HEVC 的才有；读不通的也没有
        var hvcc: Box?
        var sets: ParameterSets?
        var dolby: DolbyVision?
        var sps: [UInt8]?
        /// 参数集齐了（或者已经补好了）
        var ready = false
        /// MOV 的声音说明有三版，字段和子盒子的位置都不一样
        var soundVersion = 0

        init(_ b: [UInt8], _ box: Box, _ kind: String, stsd version: Int) {
            type = box.type
            self.box = box
            if kind == "soun" {
                // stsd 自己是第 1 版的（ISO 的写法），样本入口里的 1 不是 MOV 那个意思
                soundVersion = version == 0 ? b.u16(box.at + 16) : 0
                // 写错版本的也有：哪一处读得出盒子算哪一处
                for skip in [soundVersion == 1 ? 52 : soundVersion == 2 ? 72 : 36, 36, 52] where kids.list.isEmpty {
                    kids = Boxes(b, box.at + skip, box.end)
                }
                // MOV 把 esds 包在 wave 里
                if let w = kids["wave"] { kids.list += Boxes(b, w).list }
            }
            guard kind == "vide" else { return }
            kids = Boxes(b, box.at + 86, box.end)
            dolby = DolbyVision(b, kids)
            guard ["hev1", "hvc1", "dvhe", "dvh1"].contains(type), let c = kids["hvcC"], let s = ParameterSets(b, c) else { return }
            hvcc = c
            sets = s
            sps = s.sps
            ready = s.complete
        }

        /// 修好以后叫什么：带杜比视界配置的 dvh1，不带的 hvc1。
        /// 8.4 档（底子是 HLG 的，iPhone 自己拍的就是）苹果规定写 hvc1，叫 dvh1 反而放不出来
        var fixedName: String {
            guard let d = dolby else { return type.hasPrefix("dv") ? "dvh1" : "hvc1" }
            return d.unsupported || d.profile == 8 && d.compat == 4 ? "hvc1" : "dvh1"
        }
    }

    /// 杜比视界的配置（dvcC / dvvC）
    struct DolbyVision {
        var box: Box
        var profile: Int
        var level: Int
        /// 这条轨里有基础层
        var base: Bool
        /// 基础层是哪一种：1 HDR10、2 SDR、4 HLG、6 蓝光的 HDR10
        var compat: Int
        /// 7 档、4 档苹果不认。和基础层同在一条轨里的，基础层是标准的 HEVC：
        /// 叫 hvc1、配置盒改叫 free，就当普通的 HDR10 / SDR 放（增强层的数据解码器自己会跳过）
        var unsupported: Bool { base && (profile == 7 || profile == 4) }

        init?(_ b: [UInt8], _ kids: Boxes) {
            guard let x = kids["dvcC"] ?? kids["dvvC"], x.body + 5 <= min(x.end, b.count) else { return nil }
            let v = b.u16(x.body + 2)
            box = x
            profile = v >> 9
            level = v >> 3 & 63
            base = v & 1 == 1
            compat = Int(b[x.body + 4] >> 4)
        }
    }

    /// hvcC 的内容：32 VPS、33 SPS、34 PPS，别的（SEI 之类）原样留着
    struct ParameterSets {
        struct Group {
            var first: UInt8
            var nals: [[UInt8]]
            var type: Int { Int(first & 0x3f) }
        }
        static let needed = [32, 33, 34]

        /// 前 22 个字节：档次、级别、位深这些
        var head: [UInt8]
        var groups: [Group] = []
        /// 数组后面多出来的，照抄
        var tail: [UInt8] = []

        init?(_ b: [UInt8], _ box: Box) {
            // 正常的不到 1 KB，带着编码器说明（SEI）的也就几 KB
            guard box.end <= b.count, box.size - box.head >= 23, box.size <= 1 << 20 else { return nil }
            head = Array(b[box.body..<(box.body + 22)])
            var p = box.body + 23
            for _ in 0..<b[box.body + 22] {
                guard p + 3 <= box.end else { return nil }
                var g = Group(first: b[p], nals: [])
                let n = b.u16(p + 1)
                p += 3
                for _ in 0..<n {
                    let len = b.u16(p)
                    guard p + 2 + len <= box.end else { return nil }
                    g.nals.append(Array(b[(p + 2)..<(p + 2 + len)]))
                    p += 2 + len
                }
                groups.append(g)
            }
            tail = Array(b[p..<box.end])
        }

        /// 帧里每个 NAL 前面的长度占几个字节
        var prefix: Int { Int(head[21] & 3) + 1 }
        func has(_ type: Int) -> Bool { groups.contains { $0.type == type && !$0.nals.isEmpty } }
        var complete: Bool { Self.needed.allSatisfy(has) }
        var sps: [UInt8]? { groups.first { $0.type == 33 && !$0.nals.isEmpty }?.nals.first }

        /// 新的 hvcC 盒子：头不动，缺的那几种从 extra 里补；VPS、SPS、PPS 排在前面，别的跟在后面
        func box(adding extra: [Int: [[UInt8]]]) -> [UInt8]? {
            var all: [Group] = []
            for t in Self.needed {
                if has(t) { all += groups.filter { $0.type == t }; continue }
                guard let nals = extra[t] else { return nil }
                all.append(Group(first: 0x80 | UInt8(t), nals: nals))
            }
            all += groups.filter { !Self.needed.contains($0.type) }
            guard all.count <= 255 else { return nil }
            var out = [0, 0, 0, 0] + Array("hvcC".utf8) + head + [UInt8(all.count)]
            for g in all {
                out += [g.first, UInt8(g.nals.count >> 8), UInt8(g.nals.count & 255)]
                for n in g.nals { out += [UInt8(n.count >> 8), UInt8(n.count & 255)] + n }
            }
            out += tail
            out.put32(0, out.count)
            return out
        }

        /// 第一帧里画面前面的参数集（重复的只要一份）；三种凑不齐是 nil
        static func inBand(_ b: [UInt8], prefix: Int) -> [Int: [[UInt8]]]? {
            var got: [Int: [[UInt8]]] = [:]
            var p = 0
            while p + prefix < b.count {
                let n = b[p..<(p + prefix)].reduce(0) { $0 << 8 | Int($1) }
                p += prefix
                let type = Int(b[p] >> 1 & 0x3f)
                // 32 以下是画面：参数集都在它前面。读到的这一截里装不下的也不要
                guard n >= 2, type >= 32, n <= b.count - p else { break }
                // 规范里 PPS 最多 64 个，VPS、SPS 各 16 个
                if type <= 34, n <= 0xffff, got[type, default: []].count < 64 {
                    let nal = Array(b[p..<(p + n)])
                    if !got[type, default: []].contains(nal) { got[type, default: []].append(nal) }
                }
                p += n
            }
            return needed.allSatisfy { got[$0] != nil } ? got : nil
        }
    }

    /// 一位一位读。读过头不崩：failed 记下来，往后都是 0
    struct Bits {
        private let b: [UInt8]
        private var p: Int
        private(set) var failed = false

        init(_ b: [UInt8], from byte: Int = 0) { self.b = b; p = byte * 8 }

        mutating func skip(_ n: Int) {
            if n > b.count * 8 - p { failed = true } else { p += n }
        }
        /// n 不超过 32
        mutating func u(_ n: Int) -> Int {
            guard !failed, n <= b.count * 8 - p else { failed = true; return 0 }
            var v = 0
            for _ in 0..<n { v = v << 1 | Int(b[p >> 3] >> (7 - (p & 7)) & 1); p += 1 }
            return v
        }
        mutating func flag() -> Bool { u(1) == 1 }
        /// 指数哥伦布码
        mutating func ue() -> Int {
            var zeros = 0
            while !flag() {
                zeros += 1
                guard !failed, zeros < 32 else { failed = true; return 0 }
            }
            return (1 << zeros) - 1 + u(zeros)
        }
    }
}

/// 大端读写。越界的读出 0、写不进去：长度都先查过，这里兜底，坏文件不能让 App 崩
private extension Array where Element == UInt8 {
    func u16(_ o: Int) -> Int { o >= 0 && o + 2 <= count ? Int(self[o]) << 8 | Int(self[o + 1]) : 0 }
    func u32(_ o: Int) -> Int { u16(o) << 16 | u16(o + 2) }
    func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) << 32 | UInt64(u32(o + 4)) }

    mutating func put32(_ o: Int, _ v: Int) {
        guard o >= 0, o + 4 <= count else { return }
        for i in 0..<4 { self[o + i] = UInt8(truncatingIfNeeded: v >> (24 - 8 * i)) }
    }
    mutating func put64(_ o: Int, _ v: UInt64) {
        put32(o, Int(v >> 32))
        put32(o + 4, Int(v & 0xffff_ffff))
    }

    /// 给盒子改名（四个字母）
    mutating func name(_ box: RemuxMP4.Box, _ name: String) {
        guard box.at >= 0, box.at + 8 <= count, name.utf8.count == 4 else { return }
        replaceSubrange((box.at + 4)..<(box.at + 8), with: Array(name.utf8))
    }

    /// 四个字节的类型名；看不见的字符换成「?」
    func type(_ o: Int) -> String {
        guard o >= 0, o + 4 <= count else { return "" }
        return String(self[o..<(o + 4)].map { (0x20...0x7e).contains($0) ? Character(UnicodeScalar($0)) : "?" })
    }
    func printable(_ o: Int) -> Bool { o >= 0 && o + 4 <= count && self[o..<(o + 4)].allSatisfy { (0x20...0x7e).contains($0) } }
}
