#if canImport(CuvenVx)
import CuvenVx
import Foundation

/// 一部片子怎么放，打开时定下来：放哪条画面、原样拷还是重新编码、有哪些声音和字幕、分成几段。
/// 写成和 MKV 一样的一份 RemuxIndex：列表、初始化分段、转码那些全都照用
struct EnginePlan {
    enum Way: Sendable {
        case plain
        /// AAC 每帧前面带着 ADTS 头：去掉
        case adts
        /// 转码库不认的（WMA、Cook、LPCM…）：先解成 PCM
        case decode
    }

    struct Sound: Sendable { var stream: Int; var way: Way }

    var index: RemuxIndex
    let picture: Int
    /// 和 index.audio、index.subs 一一对应
    var sounds: [Sound] = []
    var texts: [Int] = []
    var clock: EngineClock?
    var origin: Int64 = 0
    /// 各段从哪儿起（微秒）
    var starts: [Int64] = []
    /// 原样拷的画面只能从关键帧切，又没法先知道关键帧在哪儿：每段从分界前面这么久起遇到的第一个关键帧开始，
    /// 这样分界上总有画面。重新编码的是 0，正好切在分界上
    var lead: Int64 = 0
    /// 两个关键帧最多隔多远（微秒，看片头几秒估的）
    var gop: Int64 = 1_000_000
    /// 每帧都写着显示的时刻
    var exact = true
    /// 只有解码的先后（AVI、老的 WMV）：第几包就是第几幅，显示的时刻照这个推
    var counted: Bool { !exact && clock == nil }
    /// 源里一帧多长（微秒）。隔行的一场出一幅，出来的比它密一倍
    var step: Int64 = 40_000
    /// 解码比放快几倍；原样拷的用不着算
    var speed = Double.infinity
    /// 怎么解：CuvenVx.h 里的 VX_FIELDS、VX_HURRY
    var flags: Int32 = 0
    /// 重新编码用的；nil = 原样拷
    var encoder: EngineEncoder?
    /// 双层的杜比：两层合成一幅，再交给 encoder；nil = 不合
    var fusion: EngineFusion?
    /// 打开时认出来的流，后来再打开的要和它一样
    private let streams: [String]

    /// 这一段声音从哪儿起，画面从哪儿起找关键帧。片长写短了的，最后一段多放一分钟
    func edge(_ k: Int, picture: Bool = false) -> Int64 {
        if k <= 0 { return .min }
        if k < starts.count { return starts[k] - (picture ? lead : 0) }
        return k == starts.count ? Int64(index.duration * 1e6) + 60 * Self.seconds : .max
    }

    func matches(_ media: EngineMedia) -> Bool { Self.names(media) == streams }
    private static func names(_ media: EngineMedia) -> [String] { media.streams.map { "\($0.kind) \($0.codec) \($0.id)" } }

    private static let seconds: Int64 = 1_000_000
    private static let texts: Set<String> = ["subrip", "text", "ass", "ssa", "webvtt", "mov_text"]

    /// source 只用来告诉它码率多高。disc：光盘镜像里的正片，多长、几段、什么语言都写在播放列表里了。fuse：双层的杜比，合得了就合
    init(_ media: EngineMedia, source: EngineSource, disc: ExternalDisc? = nil, fuse: Bool = false, encoder make: ((EngineCanvas) throws -> EngineEncoder)?) throws {
        var all = media.streams
        if let disc {
            for i in all.indices {
                if all[i].lang.isEmpty, let l = disc.languages[all[i].id] { all[i].lang = l }
                if all[i].kind == .text, all[i].codec.hasPrefix("dvd"), all[i].extra.isEmpty, let p = disc.palette { all[i].extra = Data(p.utf8) }
            }
        }
        let mapped = disc.flatMap(EngineClock.init)
        func area(_ i: Int) -> Int { all[i].width * all[i].height }
        guard let picture = all.indices.filter({ all[$0].kind == .video && !all[$0].still && area($0) > 0 }).max(by: { area($0) < area($1) }) else {
            throw ExternalError.unsupported("no picture")
        }
        self.picture = picture
        streams = Self.names(media)
        let s = all[picture]
        // 没有索引的按位置推时刻：TS、VOB，还有直播录下来的 FLV
        let bytes = ["mpegts", "mpeg"].contains(media.format) || media.format.hasSuffix("flv") && (s.indexed ?? 0) < (media.duration ?? 0) / 2
        // 一份录像里好几套节目的，只要画面那一套；TrueHD 里夹着一条 AC-3 的（蓝光都是），用那条 AC-3
        let heard = all.indices.filter { i in
            let a = all[i]
            return a.kind == .audio && a.rate > 0 && a.channels > 0 && a.program == s.program
                && !(a.codec == "truehd" && a.id >= 0 && all.contains { $0.codec == "ac3" && $0.id == a.id && $0.rate > 0 })
        }
        // 双层的杜比（UHD 原盘）：增强层是同一套节目里另外一路 HEVC，RPU 在它那里。是不是，看了头几帧才知道
        let others = s.codec == "hevc" ? all.indices.filter { $0 != picture && all[$0].kind == .video && all[$0].codec == "hevc" && !all[$0].still && all[$0].program == s.program } : []
        var probe = RemuxProbe()
        func glance(_ i: Int, _ d: Data) { if probe.layers[i, default: []].count < 8 { probe.layers[i, default: []].append(RemuxProbe.Frame(ns: 0, data: RemuxBytes(d))) } }
        media.select([picture] + heard + others)

        // 片头：从第一个关键帧起读几秒，看清帧率、关键帧隔多远、每条声音的头一帧
        var early: [(stream: Int, raw: Int64, data: Data)] = [], total = 0
        func bytesOf(_ p: VXPacket) -> Data { Data(bytes: p.data, count: Int(p.size)) }
        var frames: [(t: Int64?, d: Int64?, data: Data)] = [], zero = (raw: Int64(0), pos: Int64(0))
        while frames.isEmpty {
            guard total < 24 << 20, let p = try media.next() else { throw RemuxError.damaged("no key frame") }
            let i = Int(p.stream), raw = p.pts != EngineMedia.none ? p.pts : p.dts
            total += Int(p.size)
            guard raw != EngineMedia.none, mapped == nil || mapped?.time(raw, at: max(0, p.pos), near: nil, turning: false) != nil else { continue }
            if i == picture {
                guard p.key != 0 else { continue }
                zero = (raw, max(0, p.pos))
                frames.append((0, 0, bytesOf(p)))
            } else if others.contains(i) {
                glance(i, bytesOf(p))
            } else {
                early.append((i, raw, bytesOf(p)))
            }
        }
        if let mapped, let t = mapped.time(zero.raw, at: zero.pos, near: nil, turning: false) { mapped.start(at: t) }
        let clock = mapped ?? (bytes ? EngineClock(first: zero.raw, at: zero.pos) : nil), origin = clock != nil ? 0 : s.us(zero.raw)
        self.clock = clock
        self.origin = origin
        let reader = EngineReader(media, video: picture, clock: clock, origin: origin)
        var firsts: [Int: (t: Int64, data: Data)] = [:]
        func hear(_ i: Int, _ t: Int64, _ d: Data) { if t >= -10_000, firsts[i] == nil { firsts[i] = (t, d) } }
        for e in early {
            if let t = clock.map({ $0.time(e.raw, at: zero.pos, near: 0, turning: false) }) ?? all[e.stream].us(e.raw) - origin { hear(e.stream, t, e.data) }
        }
        var span: Int64 = 0, keys: [Int64] = [0]
        // 读到看得见三个关键帧、每条声音都有了为止；一直等不来的最多十二秒。
        // 光盘的索引里写着关键帧隔多远：看够帧率、听到每条声音就行（4K 原盘一秒十来 MB，少等好几秒）
        let known = mapped == nil ? nil : disc?.gap
        while total < 32 << 20, span < 12 * Self.seconds,
              known == nil ? span < 2 * Self.seconds || keys.count < 3 || (firsts.count < heard.count && span < 5 * Self.seconds)
                           : span < 600_000 || (firsts.count < heard.count && span < 2 * Self.seconds),
              let p = try reader.next() {
            total += Int(p.raw.size)
            if p.stream == picture {
                if let t = p.t ?? p.d {
                    span = max(span, t)
                    if p.key { keys.append(t) }
                }
                if frames.count < 300 { frames.append((p.t, p.d, frames.count < 12 ? bytesOf(p.raw) : Data())) }
            } else if others.contains(p.stream) {
                glance(p.stream, bytesOf(p.raw))
            } else if let t = p.t ?? p.d {
                hear(p.stream, t, bytesOf(p.raw))
            }
        }
        let rate = max(20_000, Double(total) / max(0.2, Double(span) / 1e6))
        source.expect(bytesPerSecond: rate)

        // 多长
        var length: Int64
        if mapped != nil, let d = disc?.duration {
            length = Int64(d * 1e6)
        } else if let clock {
            length = try Self.survey(reader, clock, first: zero, size: source.size, rate: rate)
        } else {
            length = media.duration.map { $0 - max(0, origin) } ?? Int64(Double(source.size) / rate * 1e6)
            if !media.sure || media.duration == nil, let end = Self.end(reader) { length = end }
        }
        length = max(length, span, Self.seconds)

        // 帧率：文件里写的和真看到的对得上才信
        let exact = frames.dropLast().allSatisfy { $0.t != nil }, seen = frames.compactMap { exact ? $0.t : $0.d }.sorted()
        self.exact = exact
        let steps = zip(seen.dropFirst(), seen).map { $0 - $1 }.filter { $0 > 0 }.sorted()
        let step = steps.isEmpty ? 0 : Double(steps[steps.count / 2])
        var fps = s.fps
        if step > 0, !(1...240).contains(fps) || abs(step * fps / 1e6 - 1) > 0.03 { fps = 1e6 / step }
        if !(1...240).contains(fps) { fps = 25 }
        self.step = Int64(1e6 / fps)

        var track = MkvTrack()
        track.number = picture
        track.type = 1
        track.frameNs = Int((1e9 / fps).rounded())
        track.dolby = s.dolby.map { RemuxBytes($0) }
        var size = MkvTrack.Video()
        (size.width, size.height) = (s.width, s.height)
        (size.displayWidth, size.displayHeight) = (s.width * s.sar.0, s.height * s.sar.1)

        // 几段画面不是一起编的（ExternalDisc.mixed）：原样拷的话后面几段解不开，重新编一遍
        let copies = disc?.mixed != true && exact && ["h264", "hevc"].contains(s.codec) && !s.oddChroma && !s.interlaced && s.depth <= (s.codec == "hevc" ? 10 : 8)
        var video: RemuxIndex.Video?
        if copies {
            func some(_ x: Int) -> Int? { x == 2 || x == 0 ? nil : x }
            size.colour = MkvTrack.Colour(matrix: some(s.colour[2]), transfer: some(s.colour[1]), primaries: some(s.colour[0]), range: s.colour[3] != 0 ? 2 : nil)
            track.video = size
            track.codec = s.codec == "hevc" ? "V_MPEGH/ISO/HEVC" : "V_MPEG4/ISO/AVC"
            if s.extra.first == 1 { track.priv = RemuxBytes(s.extra) }
            probe.video = frames.compactMap { f in f.t.flatMap { $0 >= 0 ? RemuxProbe.Frame(ns: Double($0) * 1000, data: RemuxBytes(f.data)) : nil } }
            video = try? RemuxVideoTrack.config(track, probe, layers: others.map { i in
                var t = MkvTrack()
                (t.number, t.type, t.codec) = (i, 1, track.codec)
                if all[i].extra.first == 1 { t.priv = RemuxBytes(all[i].extra) }
                return t
            })
            if fuse, let v = video, let f = Self.fused(v, s, fps, first: RemuxBytes(frames[0].data), layer: v.layer.map { (all[$0.number].extra, (probe.layers[$0.number] ?? []).map(\.data)) }, make) {
                (video, fusion, encoder) = (f.video, f.fusion, f.encoder)
            }
        }
        if video == nil {
            guard let make else { throw ExternalError.unsupported(s.codec) }
            // 隔行的（有的解开了才知道）一场出一幅，动起来才和电视上一样顺；来不及就两场并一幅，再不行就省着点解
            let depth = s.depth > 8 ? 10 : 8
            flags = Int32(VX_FIELDS)
            var pace = try Self.tryout(reader, depth, flags, fps)
            if pace.fps > fps, pace.speed < 3 {
                flags = 0
                pace = try Self.tryout(reader, depth, flags, fps)
            }
            if pace.speed < 2 {
                flags |= Int32(VX_HURRY)
                pace = try Self.tryout(reader, depth, flags, fps)
            }
            (speed, fps) = pace
            track.frameNs = Int((1e9 / fps).rounded())
            let canvas = EngineCanvas(s, fps: fps, bytesPerSecond: Double(source.size) / (Double(length) / 1e6))
            let e = try make(canvas)
            encoder = e
            (size.width, size.height) = (canvas.width, canvas.height)
            (size.displayWidth, size.displayHeight) = (canvas.width * s.sar.0, canvas.height * s.sar.1)
            size.colour = MkvTrack.Colour(matrix: canvas.colour[2], transfer: canvas.colour[1], primaries: canvas.colour[0], range: 1)
            track.video = size
            track.dolby = nil
            track.codec = e.isHEVC ? "V_MPEGH/ISO/HEVC" : "V_MPEG4/ISO/AVC"
            track.priv = RemuxBytes(e.config)
            video = try RemuxVideoTrack.config(track, RemuxProbe())
        }
        guard let video else { throw ExternalError.unsupported(s.codec) }

        // 分段
        var each = 6 * Self.seconds, cuts: [Int64] = [0], next = 2 * Self.seconds
        let gaps = zip(keys.dropFirst(), keys).map { $0 - $1 }.filter { $0 > 0 }, widest = known ?? max(gaps.max() ?? 0, span - (keys.last ?? 0))
        gop = max(500_000, widest * 5 / 4)
        if encoder == nil {
            // x264、x265 把最多隔几帧写在片头；没写的看片头几秒，一两秒一个的（蓝光、电视录像都是）往后也差不多，别的往宽里留
            if let known {
                lead = min(20 * Self.seconds, known + 200_000)
            } else if let n = Self.keyint(frames[0].data) {
                lead = min(20 * Self.seconds, Int64(Double(n) / fps * 1.05e6) + 300_000)
            } else {
                lead = gaps.count >= 2 && widest <= 2_500_000 ? widest * 3 / 2 + 500_000 : 12 * Self.seconds
            }
            gop = max(gop, min(lead, 12 * Self.seconds))
            each = max(each, min(12 * Self.seconds, lead))
            next = lead + Self.seconds
        }
        while next < length - 2 * Self.seconds, cuts.count < 20_000 {
            cuts.append(next / 1000 * 1000)
            next += cuts.count == 2 ? min(each, 4 * Self.seconds) : each
        }
        starts = cuts

        var audio: [RemuxIndex.Audio] = []
        for i in heard {
            let (t, way) = Self.sound(i, all[i], firsts[i]?.data)
            var a = RemuxAudioTrack.config(t, firsts[i].map { RemuxProbe.Frame(ns: Double($0.t) * 1000, data: RemuxBytes(way == .adts ? Self.bare($0.data) : $0.data)) })
            guard a.mode != .none else { continue }
            a.codec = way == .decode ? all[i].codec : a.codec
            audio.append(a)
            sounds.append(Sound(stream: i, way: way))
        }
        // 都没标默认的（TS 里没这回事）：第一条不是解说的
        if !audio.contains(where: \.isDefault), let i = audio.firstIndex(where: { !$0.commentary }) ?? audio.indices.first { audio[i].isDefault = true }

        var subs: [RemuxIndex.Subtitle] = []
        for i in all.indices where all[i].kind == .text && all[i].program == s.program {
            let codec = all[i].codec, picture = EngineCaptions.isPicture(codec), t = Self.track(i, all[i], "")
            guard picture ? EngineCaptions.isAvailable : Self.texts.contains(codec) else { continue }
            var sub = RemuxIndex.Subtitle(lang: RemuxLanguage.tag(t), name: t.name, isDefault: t.isDefault, forced: t.forced, hearingImpaired: t.hearingImpaired,
                                          number: i, format: ["ass", "ssa"].contains(codec) ? .ass : codec == "webvtt" ? .vtt : .srt)
            if picture { (sub.format, sub.codec, sub.head) = (.picture, codec, all[i].extra) }
            subs.append(sub)
            texts.append(i)
        }

        let ends = cuts.dropFirst() + [length], bits = encoder.map { Double($0.bitrate) } ?? Double(source.size) * 8 / (Double(length) / 1e6)
        index = RemuxIndex(size: source.size, duration: Double(length) / 1e6, video: video, audio: audio, muxed: nil, subs: subs,
                           durations: zip(ends, cuts).map { max(0.001, Double($0 - $1) / 1e6) },
                           peakBandwidth: Int(min(4e8, bits * 1.5)), averageBandwidth: Int(min(4e8, bits)),
                           scale: 1_000_000, segmentStart: 0, firstCluster: 0, clustersEnd: Int(source.size), cuts: cuts.flatMap { [0, -1, Int($0 / 1000)] })
    }

    /// 双层的杜比（FEL）：两层在手机上合成一幅，编成单层的 8.1。配置盒换成编码器的，杜比那几样照旧。备不齐的回 nil，照旧只换封装
    private static func fused(_ v: RemuxIndex.Video, _ s: EngineMedia.Stream, _ fps: Double, first: RemuxBytes, layer: (extra: Data, frames: [RemuxBytes])?,
                              _ make: ((EngineCanvas) throws -> EngineEncoder)?) -> (video: RemuxIndex.Video, fusion: EngineFusion, encoder: EngineEncoder)? {
        guard v.fullLayer == true, v.rewrite == .convert, let make, let stage = EngineFusion.stage, let sets = EngineFusion.sets(v, first: first, layer: layer) else { return nil }
        // 合出来的比哪一层都细，码率给足：一个像素三分之一个比特，4K 的电影 66 Mbps
        var canvas = EngineCanvas(s, fps: fps, bytesPerSecond: 0)
        canvas.bitrate = Int(min(max(Double(canvas.width * canvas.height) * min(fps, 60) / 3, 8e6), 80e6))
        canvas.colour = [9, 16, 9]
        guard canvas.width == v.width, canvas.height == v.height, let e = try? make(canvas), e.isHEVC, let c = RemuxHEVC.Config(RemuxBytes(e.config)),
              let hands = try? stage(FusionSetup(width: canvas.width, height: canvas.height, base: sets.base, extra: sets.extra, encoder: e)) else { return nil }
        var out = v
        (out.config, out.codecs, out.nalLength, out.annexB, out.strip, out.reorder) = (e.config, c.codecs, 4, false, nil, 0)
        return (out, EngineFusion(hands, v), e)
    }

    /// 「keyint=250」：编码器自己写在第一帧里的
    private static func keyint(_ d: Data) -> Int? {
        guard let r = d.range(of: Data(" keyint=".utf8)) else { return nil }
        return Int(String(decoding: d[r.upperBound...].prefix { (0x30...0x39).contains($0) }.prefix(6), as: UTF8.self)).flatMap { $0 > 0 ? $0 : nil }
    }

    /// 解码用几条线程：留一个核给别的
    static var threads: Int32 { Int32(max(1, min(6, ProcessInfo.processInfo.activeProcessorCount - 1))) }

    /// 从头解一小会儿：一幅都解不出来的就是放不了。回解得比放快几倍、出来的是一秒几幅（usual：看不出来时用它）
    private static func tryout(_ reader: EngineReader, _ depth: Int, _ flags: Int32, _ usual: Double) throws -> (speed: Double, fps: Double) {
        let stream = reader.media.streams[reader.video]
        reader.media.select([reader.video])
        try reader.seek(0)
        guard let d = vx_video_open(reader.media.handle, Int32(reader.video), Int32(depth), threads, flags) else { throw ExternalError.unsupported(stream.codec) }
        defer { vx_video_close(d) }
        var sent = 0, got = 0, from = Date(), p = VXPicture(), times: [Int64] = []
        while sent < 120, got < 48, got < 2 || Date().timeIntervalSince(from) < 0.3 {
            while vx_video_receive(d, &p) == 1 {
                // 头一幅要等各条线程都热起来，不算
                if got == 0 { from = Date() }
                got += 1
                if p.pts != EngineMedia.none { times.append(p.pts) }
            }
            guard let q = try reader.next() else { break }
            var raw = q.raw
            raw.pts = q.t ?? EngineMedia.none
            raw.dts = q.d ?? EngineMedia.none
            _ = vx_video_send(d, &raw, 0)
            sent += 1
        }
        let steps = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 > 0 }.sorted()
        // 只看是不是密了一倍：帧率照前面算好的，准
        let fps = steps.count >= 8 && Double(steps[steps.count / 2]) * usual < 0.75e6 ? usual * 2 : usual
        if got == 0 { _ = vx_video_send(d, nil, 0); if vx_video_receive(d, &p) == 1 { got = 1 } }
        guard got > 0 else { throw ExternalError.unsupported(stream.codec) }
        return (got < 8 ? .infinity : Double(got - 1) / max(0.001, Date().timeIntervalSince(from)) / fps, fps)
    }

    // MARK: 片长

    /// 文件头里写的靠不住（没下完）：跳到最后面读到头，看到几分几秒就是几分几秒
    private static func end(_ reader: EngineReader) -> Int64? {
        guard (try? reader.seek(47 * 3600 * seconds)) != nil else { return nil }
        var last: Int64?, total = 0
        while total < 48 << 20, let p = try? reader.next() {
            total += Int(p.raw.size)
            if let t = p.t ?? p.d, t < 47 * 3600 * seconds { last = max(last ?? t, t) }
        }
        return total < 48 << 20 ? last.map { $0 + 40_000 } : nil
    }

    private typealias Place = (raw: Int64, pos: Int64)

    /// 没有索引的（TS、VOB）：看看结尾、中间是几分几秒，算出片长。
    /// 走得不匀的（几段录像接起来的，时间从头再来）找出接口在哪儿，让时钟记下
    private static func survey(_ reader: EngineReader, _ clock: EngineClock, first: Place, size: Int64, rate: Double) throws -> Int64 {
        reader.media.select([reader.video])
        reader.media.sequential = false
        defer { reader.media.sequential = true }

        // 结尾：显示的先后和文件里的先后差几帧，要最晚的那个
        var last: Place?, back = Int64(max(Double(2 << 20), rate * 1.5))
        while true {
            let from = max(0, size - back)
            try reader.media.seek(byte: from)
            while let p = try reader.media.next() {
                guard Int(p.stream) == reader.video, p.pts != EngineMedia.none else { continue }
                if let l = last, EngineClock.span(l.raw, p.pts) > 3600 * seconds { continue }
                last = (p.pts, p.pos >= 0 ? p.pos : size)
            }
            if last != nil || from == 0 || back > 128 << 20 { break }
            back *= 4
        }
        guard let last else { throw RemuxError.damaged("no end") }

        func pace(_ a: Place, _ b: Place) -> Double { Double(max(1, EngineClock.span(a.raw, b.raw))) / Double(max(1, b.pos - a.pos)) }
        func between(_ a: Place, _ b: Place, _ part: Double) throws -> Place? {
            guard let m = try reader.first(after: a.pos + Int64(Double(b.pos - a.pos) * part)), m.pos > a.pos, m.pos < b.pos else { return nil }
            return (m.raw, m.pos)
        }
        if last.pos - first.pos > 16 << 20, let middle = try between(first, last, 0.5) {
            let a = pace(first, middle), b = pace(middle, last)
            if max(a, b) > 1.8 * min(a, b) || span(first, middle, last) > 20 * 3600 * seconds {
                // 前后差得多：分成八份，和别的差出几倍的那几份里多半有接口
                var places = [first]
                for i in 1..<8 { if let p = i == 4 ? middle : try between(first, last, Double(i) / 8) { places.append(p) } }
                places.append(last)
                let parts = zip(places, places.dropFirst()).map { ($0, $1) }, usual = parts.map { pace($0.0, $0.1) }.sorted()[parts.count / 2]
                let odd = parts.filter { !(0.25...4).contains(pace($0.0, $0.1) / usual) }
                guard odd.count <= 4 else { throw ExternalError.unsupported("broken clock") }
                for (a, b) in odd { try mend(reader, a, b, usual, pace, between) }
            } else if let t = clock.time(middle.raw, at: middle.pos, near: nil, turning: false) {
                clock.learn(EngineClock.Point(pos: middle.pos, t: t))
            }
        }
        guard let t = clock.time(last.raw, at: last.pos, near: nil, turning: false), t < 48 * 3600 * seconds else { throw ExternalError.unsupported("broken clock") }
        clock.learn(EngineClock.Point(pos: last.pos, t: t))
        return t + 40_000
    }

    private static func span(_ a: Place, _ b: Place, _ c: Place) -> Int64 { EngineClock.span(a.raw, b.raw) + EngineClock.span(b.raw, c.raw) }

    /// 接口在 a、b 之间：对半找，剩几 MB 时读过去，时钟自己就记下了
    private static func mend(_ reader: EngineReader, _ a: Place, _ b: Place, _ usual: Double, _ pace: (Place, Place) -> Double,
                             _ between: (Place, Place, Double) throws -> Place?) throws {
        var a = a, b = b
        while b.pos - a.pos > 6 << 20, let m = try between(a, b, 0.5) {
            let left = abs(log(pace(a, m) / usual)), right = abs(log(pace(m, b) / usual))
            if left > right { b = m } else { a = m }
        }
        reader.media.sequential = true
        defer { reader.media.sequential = false }
        try reader.rewind(to: a.pos)
        while let p = try reader.next(), p.raw.pos <= b.pos {}
    }

    // MARK: 声音

    private static func track(_ i: Int, _ s: EngineMedia.Stream, _ codec: String) -> MkvTrack {
        var t = MkvTrack()
        (t.number, t.type, t.codec, t.name, t.language) = (i, 2, codec, s.title, s.lang.isEmpty ? "und" : s.lang)
        (t.isDefault, t.forced, t.commentary, t.hearingImpaired) = (s.isDefault, s.forced, s.commentary, s.hearing)
        return t
    }

    /// 当成 MKV 里的一条音轨交给 RemuxAudioTrack 去认
    private static func sound(_ i: Int, _ s: EngineMedia.Stream, _ first: Data?) -> (MkvTrack, Way) {
        let names = ["ac3": "A_AC3", "eac3": "A_EAC3", "dts": "A_DTS", "truehd": "A_TRUEHD", "mlp": "A_MLP", "opus": "A_OPUS", "vorbis": "A_VORBIS",
                     "flac": "A_FLAC", "alac": "A_ALAC", "mp2": "A_MPEG/L2", "mp3": "A_MPEG/L3", "pcm_f32le": "A_PCM/FLOAT/IEEE",
                     "pcm_u8": "A_PCM/INT/LIT", "pcm_s16le": "A_PCM/INT/LIT", "pcm_s24le": "A_PCM/INT/LIT", "pcm_s32le": "A_PCM/INT/LIT",
                     "pcm_s16be": "A_PCM/INT/BIG", "pcm_s24be": "A_PCM/INT/BIG"]
        var t = track(i, s, ""), way = Way.plain
        t.audio = MkvTrack.Audio(rate: s.rate, channels: s.channels, outRate: nil, bits: s.bits)
        if s.codec == "aac" {
            if s.extra.count >= 2 { t.priv = RemuxBytes(s.extra); t.codec = "A_AAC"; return (t, .plain) }
            if let h = first.flatMap({ ADTS($0) }), h.channels > 0 {
                // 写着 24 kHz、放出来 48 kHz 的是 HE-AAC：在配置里写明，播放器才会照着解
                t.priv = RemuxAAC.build("", rate: h.rate, channels: h.channels, outRate: s.rate == h.rate * 2 ? s.rate : nil)
                t.codec = "A_AAC"
                return (t, .adts)
            }
        } else if let name = names[s.codec], !(s.codec == "mp3" && s.rate < 32000) {
            t.codec = name
            t.priv = RemuxBytes(s.extra)
            // STREAMINFO 前面的头让 FFmpeg 去掉了
            if s.codec == "flac", s.extra.count == 34 { t.priv = RemuxBytes([0x66, 0x4C, 0x61, 0x43, 0x80, 0, 0, 34] + [UInt8](s.extra)) }
            return (t, .plain)
        }
        way = .decode
        t.codec = "A_PCM/FLOAT/IEEE"
        t.audio?.bits = 32
        return (t, way)
    }

    /// 去掉 ADTS 头
    static func bare(_ d: Data) -> Data {
        guard let h = ADTS(d), d.count > h.length else { return d }
        return d.dropFirst(h.length)
    }

    private struct ADTS {
        var rate = 0, channels = 0, length = 7
        init?(_ d: Data) {
            let b = [UInt8](d.prefix(7))
            guard b.count == 7, b[0] == 0xFF, b[1] & 0xF6 == 0xF0 else { return nil }
            let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350], i = Int(b[2] >> 2 & 15)
            guard i < rates.count else { return nil }
            (rate, channels, length) = (rates[i], Int(b[2] & 1) << 2 | Int(b[3] >> 6), b[1] & 1 == 1 ? 7 : 9)
        }
    }
}
#endif
