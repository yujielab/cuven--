import Foundation

/// 一份 MKV 的索引：有哪些轨、怎么分段、每段在文件的哪儿。只读三四小截就能建出来，按 JSON 存在本机
struct RemuxIndex: Codable, Equatable, Sendable {
    /// 结构或者输出变了就加一，存着的旧索引作废
    static let current = 4

    /// 时间轴整体后移这么多秒（苹果的分段器也从 10 秒起）：B 帧的解码时刻永远不会是负的
    static let shift = 10

    struct Video: Codable, Equatable, Sendable {
        enum Codec: String, Codable, Sendable { case hevc, avc, av1 }
        /// 杜比 7 档的两种处理：改写成 8.1，或者（改不了时）连元数据一起丢掉、按 HDR10 放
        enum Rewrite: String, Codable, Sendable { case convert, drop }
        /// 双轨式的杜比 7 档：增强层在哪条轨里、它的帧怎么切。RPU 从那里面取
        struct Layer: Codable, Equatable, Sendable {
            var number: Int
            var nalLength = 4
            var annexB = false
            var strip: Data?
        }

        var codecs = ""
        var supplemental: String?
        /// SDR、PQ、HLG
        var range = "SDR"
        var width = 0
        var height = 0
        var displayWidth = 0
        var fps: Double?
        /// 源文件里是几档；放出来是不是杜比看 isDolbyVision
        var dvProfile: Int?
        /// 第二代（Dolby Vision 2）写 2，别的没有
        var dvVersion: Int?
        /// 7 档的增强层里有画面（FEL）、不只是元数据：能和基础层合起来（EngineFusion）。别的没有
        var fullLayer: Bool?

        var number: Int
        var codec = Codec.hevc
        var entry = ""
        var configBox = ""
        var config = Data()
        var strip: Data?
        /// 0 = 不是 NAL（AV1）
        var nalLength = 4
        var annexB = false
        var timescale = 90000
        /// 一帧几个 tick，0 = 帧率不标准，时间戳不吸网格
        var frameTicks = 0
        var reorder = 0
        /// 时间戳网格的起点（纳秒）
        var anchor = 0.0
        /// primaries、transfer、matrix、full range
        var colour: [Int]?
        var mastering: Data?
        var light: Data?
        var sarWidth = 1
        var sarHeight = 1
        var dolbyBox = ""
        var dolby: Data?
        var rewrite: Rewrite?
        var layer: Layer?

        init(number: Int) { self.number = number }

        var isDolbyVision: Bool { dolby != nil }
    }

    /// 要转码的音轨，源那头的参数
    struct Source: Codable, Equatable, Sendable {
        /// 解码器编号（RemuxAudioJob.kind）
        var kind: Int
        var rate: Int
        var channels: Int
        var bits: Int
        var extra: Data?
        /// 一帧多久，0 = 不固定
        var frameNs: Double
        /// 第一帧的时刻
        var anchorNs: Double
    }

    struct Audio: Codable, Equatable, Sendable {
        enum Mode: String, Codable, Sendable { case copy, transcode, none }

        var mode = Mode.none
        /// 源文件里的编码：aac、ac-3、ec-3、flac、alac、dts、truehd、mlp、opus、vorbis、pcm、mp2、mp3…
        var codec = ""
        /// 放出来的那一份的 CODECS；mode 是 none 时没有
        var codecs: String?
        /// 放出来几个声道（转码的最多 5.1）
        var channels = 2
        var sourceChannels = 2
        /// 杜比全景声的复杂度；nil = 不是
        var joc: Int?
        var lang = "und"
        var name = ""
        var isDefault = false
        var commentary = false
        var forced = false

        var number: Int
        var entry = ""
        var config = Data()
        var timescale = 48000
        /// 一帧几个采样，0 = 不固定
        var frameSamples = 0
        /// 采样网格的起点
        var anchor = 0
        var bits = 0
        var bitrate = 0
        var strip: Data?
        var source: Source?

        init(number: Int) { self.number = number }
    }

    struct Subtitle: Codable, Equatable, Sendable {
        /// picture：图形的（PGS、VobSub），放的时候认成文字（EngineCaptions）
        enum Format: String, Codable, Sendable { case srt, ass, vtt, picture }

        var lang: String
        var name: String
        var isDefault: Bool
        var forced: Bool
        var hearingImpaired: Bool
        var number: Int
        var format: Format
        /// 图形的是哪一种（FFmpeg 的名字）、它的头（VobSub 的调色板）
        var codec: String?
        var head: Data?
        var strip: Data?
        var zlib = false
        /// 每块四个数：时间、多久、簇、簇里的位置（-1 = 没写）。压平了存：几十条字幕就是几万块
        var positions: [Int] = []

        /// 每一块在哪儿 Cues 里都有：只读那几块就行，不用扫整段
        var hasCues: Bool {
            guard positions.count >= 4 else { return false }
            return stride(from: 0, to: positions.count - 3, by: 4).allSatisfy { positions[$0 + 3] >= 0 }
        }
    }

    var version = RemuxIndex.current
    var size: Int64
    var duration: Double
    var video: Video
    var audio: [Audio]
    /// 跟视频装在同一个分段里的音轨
    var muxed: Int?
    var subs: [Subtitle]
    /// 每段多少秒
    var durations: [Double]
    var peakBandwidth: Int
    var averageBandwidth: Int

    /// 时间戳的单位是几纳秒
    var scale: Int
    var segmentStart: Int
    var firstCluster: Int
    var clustersEnd: Int
    /// 每段三个数：从哪个簇起、簇里的位置（-1 = 没写，-2 = 文件开头那段）、关键帧的时间
    var cuts: [Int]

    var segmentCount: Int { min(durations.count, cuts.count / 3) }

    /// 一段要读哪些字节：起点总是某个簇的开头，终点是下一段那个关键帧块的位置
    func range(of segment: Int) -> Range<Int64> {
        guard segment >= 0, segment < segmentCount else { return 0..<0 }
        let p = plan(segment)
        return Int64(p.start)..<Int64(max(p.start, p.end))
    }

    struct Plan {
        var start: Int, startRelative: Int, startTime: Int, first: Bool
        /// 下一段从哪个簇、哪个位置、哪个时刻起；-1 = 没有下一段
        var endCluster = -1, endRelative = -1, endTime = Int.max
        /// 读到这儿为止（不含）
        var end: Int
    }

    func plan(_ k: Int) -> Plan {
        func cut(_ i: Int) -> (cluster: Int, relative: Int, time: Int) { (cuts[i * 3], cuts[i * 3 + 1], cuts[i * 3 + 2]) }
        let me = cut(k)
        var p = Plan(start: segmentStart + me.cluster, startRelative: me.relative, startTime: me.time, first: k == 0, end: clustersEnd)
        if k + 1 < segmentCount {
            let next = cut(k + 1)
            (p.endCluster, p.endRelative, p.endTime) = (segmentStart + next.cluster, next.relative, next.time)
            if next.relative >= 0 {
                // 多读 12 字节：簇头最长这么多，块的位置是从簇头后面算的
                p.end = p.endCluster + 12 + next.relative
            } else {
                var i = k + 2
                while i < segmentCount, cut(i).cluster <= next.cluster { i += 1 }
                if i < segmentCount { p.end = segmentStart + cut(i).cluster }
            }
            // 双轨式杜比：两条轨在文件里能错开几帧，最后几帧的 RPU 可能排在下一段的关键帧后面。往后多读一截（够了就停）
            if video.layer != nil { p.end = max(p.end, min(clustersEnd, p.end + 6 << 20)) }
        }
        p.end = min(Int(size), p.end)
        return p
    }

    func seconds(_ units: Int) -> Double { Double(units) * Double(scale) / 1e9 }
}

/// 片头几帧：各音轨的第一帧（AC-3 的参数要从码流里读）、视频的重排深度、参数集、杜比 RPU 都从这里看
struct RemuxProbe {
    struct Frame {
        var ns: Double
        var data: RemuxBytes
    }

    var first: [Int: Frame] = [:]
    var video: [Frame] = []
    /// 别的视频轨（可能是双轨式杜比的增强层）头几帧，按轨道号
    var layers: [Int: [Frame]] = [:]

    init() {}

    /// main：正片那条视频轨
    init(_ u: RemuxBytes, _ tracks: [MkvTrack], main: Int, scale: Int) throws {
        let wanted = Dictionary(tracks.map { ($0.number, $0) }, uniquingKeysWith: { $1 })
        var clusterTime = 0
        // 簇里又是簇（尺寸未知的簇会把后面的都包进来）：自己记栈，不递归，乱写的文件能套出几十万层
        var stack = [MkvWalk(u)]
        while !stack.isEmpty, stack.count < 64 {
            guard let el = try stack[stack.count - 1].next() else { stack.removeLast(); continue }
            if el.id == MkvID.cluster {
                // 后面没有同级的了：换掉这一层，栈不会越叠越高
                let outer = stack[stack.count - 1].end
                if el.end >= outer { stack.removeLast() }
                stack.append(MkvWalk(u, el.data, min(el.end, outer)))
                continue
            }
            if el.cut { stack.removeLast(); continue }
            if el.id == MkvID.timestamp { clusterTime = Ebml.uint(u, el.data, el.size); continue }
            guard el.id == MkvID.simpleBlock || el.id == MkvID.blockGroup, let blk = try? MkvBlock(u, el),
                  let t = wanted[blk.track], let data = blk.frames.first else { continue }
            let ns = Double(clusterTime + blk.relative) * Double(scale)
            if t.type == 1, t.number != main {
                if layers[t.number, default: []].count < 8 { layers[t.number, default: []].append(Frame(ns: ns, data: t.whole(data))) }
            } else if t.type == 1 {
                if video.count < 96 { video.append(Frame(ns: ns, data: t.whole(data))) }
            } else if first[t.number] == nil {
                first[t.number] = Frame(ns: ns, data: t.whole(data))
            }
        }
    }
}

extension RemuxIndex {
    private static let headSize = 512 << 10, probeSize = 2 << 20, tailSize = 8 << 20, largest = 32 << 20

    /// 文件里的一个顶层元素
    private struct Place { var id: Int, pos: Int, data: Int, size: Int }

    /// 按字节位置读一小截
    private struct File {
        let source: RemuxSource
        let size: Int

        func read(_ from: Int, _ to: Int) async throws -> RemuxBytes {
            try Task.checkCancellation()
            let a = max(0, min(from, size)), b = max(a, min(to, size))
            return a == b ? RemuxBytes([]) : RemuxBytes(try await source.read(Int64(a)..<Int64(b)))
        }

        func element(at pos: Int) async throws -> Place? {
            let h = try await read(pos, pos + 16)
            guard let id = try? Ebml.id(h, 0, h.count), let sz = try? Ebml.size(h, id.length, h.count) else { return nil }
            return Place(id: id.value, pos: pos, data: pos + id.length + sz.length, size: sz.value)
        }

        /// 文件尾的大块头（Cues）：不先问它多大，一次多要一截，多半整个都在里面，少等一个来回。
        /// 登记的位置上不是它就是 nil
        func whole(_ id: Int, at pos: Int) async throws -> (place: Place, data: RemuxBytes?)? {
            let d = try await read(pos, pos + Self.guess)
            guard let i = try? Ebml.id(d, 0, d.count), i.value == id, let sz = try? Ebml.size(d, i.length, d.count) else { return nil }
            let from = i.length + sz.length, p = Place(id: id, pos: pos, data: pos + from, size: sz.value)
            guard sz.value >= 0, from + sz.value <= d.count else { return (p, nil) }
            return (p, d.sub(from, from + sz.value))
        }

        /// 两小时的片子，Cues 一般几十到两三百 KB
        private static let guess = 384 << 10

        func content(_ p: Place?, _ head: RemuxBytes) async throws -> RemuxBytes? {
            guard let p, p.size >= 0 else { return nil }
            guard p.size <= largest else { throw RemuxError.damaged("element size") }
            if p.data + p.size <= head.count { return head.sub(p.data, p.data + p.size) }
            return try await read(p.data, p.data + p.size)
        }
    }

    /// 读文件头、（必要时）Info / Tracks、Cues、首簇前 2MB。segmentSeconds：一段多长
    static func build(from source: RemuxSource, segmentSeconds: Double = 6) async throws -> RemuxIndex {
        let size = Int(max(0, min(source.size, 1 << 53))), file = File(source: source, size: size)
        let head = try await file.read(0, headSize)
        guard let first = try? Ebml.id(head, 0, head.count), first.value == MkvID.ebml else { throw RemuxError.notMatroska }
        var start = MkvWalk(head)
        guard let ebml = try start.next(), !ebml.cut else { throw RemuxError.notMatroska }
        var types = MkvWalk(head, in: ebml), docType: String?
        while docType == nil, let e = try types.next() { if e.id == MkvID.docType { docType = Ebml.string(head, e.data, e.size) } }
        guard ["matroska", "webm"].contains(docType ?? "matroska") else { throw RemuxError.notMatroska }
        guard let id = try Ebml.id(head, ebml.end, head.count), id.value == MkvID.segment,
              let sz = try Ebml.size(head, ebml.end + id.length, head.count) else { throw RemuxError.damaged("Segment") }
        let segmentStart = ebml.end + id.length + sz.length
        let segmentEnd = sz.value > 0 ? min(size, segmentStart + sz.value) : size

        // 顶层元素一路跳到第一个簇（附件这种大的按尺寸跳过，不读内容）
        var top: [Int: Place] = [:]
        var firstCluster = -1
        var buffer = head, at = 0, q = segmentStart, steps = 0
        while q < segmentEnd, steps < 512 {
            steps += 1
            if q + 16 > at + buffer.count {
                buffer = try await file.read(q, min(segmentEnd, q + 65536))
                at = q
            }
            guard let id = try Ebml.id(buffer, q - at, buffer.count), let sz = try Ebml.size(buffer, q - at + id.length, buffer.count) else { break }
            if id.value == MkvID.cluster { firstCluster = q; break }
            if top[id.value] == nil { top[id.value] = Place(id: id.value, pos: q, data: q + id.length + sz.length, size: sz.value) }
            if sz.value < 0 { break }
            q += id.length + sz.length + sz.value
        }

        // SeekHead：Cues 通常在文件尾，只有这里知道它在哪
        var seeks: [Int: Int] = [:]
        func readSeeks(_ p: Place) async throws {
            guard let d = try await file.content(p, head) else { return }
            var w = MkvWalk(d)
            while let s = try w.next() {
                guard s.id == MkvID.seek else { continue }
                var id = 0, pos = -1
                var inner = MkvWalk(d, in: s)
                while let c = try inner.next() {
                    if c.id == MkvID.seekID { id = Ebml.uint(d, c.data, c.size) }
                    else if c.id == MkvID.seekPosition { pos = Ebml.uint(d, c.data, c.size) }
                }
                if id != 0, pos >= 0, seeks[id] == nil { seeks[id] = segmentStart + pos }
            }
        }
        if let sh = top[MkvID.seekHead] {
            try await readSeeks(sh)
            // 有的封装器把 Cues 登记在文件尾的第二个 SeekHead 里，开头那个只指向它
            if seeks[MkvID.cues] == nil, let second = seeks[MkvID.seekHead], second != sh.pos,
               let p = try await file.element(at: second), p.id == MkvID.seekHead { try await readSeeks(p) }
        }
        /// 登记的位置上不是它（文件改过、SeekHead 没跟着改）就当没有
        func find(_ id: Int) async throws -> Place? {
            if let p = top[id] { return p }
            guard let pos = seeks[id], let p = try await file.element(at: pos), p.id == id else { return nil }
            return p
        }

        var scale = 1_000_000, units = 0.0
        if let info = try await file.content(try await find(MkvID.info), head) {
            var w = MkvWalk(info)
            while let c = try w.next() {
                if c.id == MkvID.timestampScale {
                    let n = Ebml.uint(info, c.data, c.size)
                    scale = n == 0 ? 1_000_000 : n
                } else if c.id == MkvID.duration {
                    units = Ebml.float(info, c.data, c.size)
                }
            }
        }
        guard let list = try await file.content(try await find(MkvID.tracks), head) else { throw RemuxError.damaged("Tracks") }
        let tracks = try MkvTrack.list(list)

        // 首簇在哪儿已经知道了：和 Cues 一起读，不一个等一个
        let from = firstCluster
        async let opening: RemuxBytes? = from < 0 ? nil : try? await file.read(from, min(segmentEnd, from + probeSize))
        var cuesAt = top[MkvID.cues], ready: RemuxBytes?
        if cuesAt == nil, let pos = seeks[MkvID.cues], let w = try await file.whole(MkvID.cues, at: pos) { (cuesAt, ready) = (w.place, w.data) }
        if cuesAt == nil { cuesAt = try await strayCues(file) }
        if ready == nil { ready = try await file.content(cuesAt, head) }
        guard let cuesData = ready else { throw RemuxError.noCues }

        let candidates = tracks.filter { $0.type == 1 && $0.enabled }
        guard let vt = candidates.first(where: \.isDefault) ?? candidates.first else { throw RemuxError.noVideo }
        let texts = tracks.filter {
            $0.type == 17 && !$0.encrypted && (textFormats.contains($0.codec) || (EngineCaptions.isAvailable && EngineCaptions.codecs[$0.codec] != nil))
        }
        let cues = try MkvCue.table(cuesData, tracks: Set([vt.number] + texts.map(\.number)))
        var keys: [MkvCue] = []
        for c in cues[vt.number] ?? [] where c.time != keys.last?.time { keys.append(c) }
        guard let lastKey = keys.last else { throw RemuxError.noCues }
        if firstCluster < 0 { firstCluster = segmentStart + (keys.map(\.cluster).min() ?? 0) }
        firstCluster = min(firstCluster, size)

        let layers = tracks.filter { $0.type == 1 && $0.number != vt.number && $0.codec == "V_MPEGH/ISO/HEVC" && !$0.encrypted && !$0.zlib }
        let audioTracks = tracks.filter { $0.type == 2 }, probed = [vt] + audioTracks + layers
        var probeData: RemuxBytes
        if let d = await opening, firstCluster == from { probeData = d } else {
            probeData = try await file.read(firstCluster, min(segmentEnd, firstCluster + probeSize))
        }
        var probe = try RemuxProbe(probeData, probed, main: vt.number, scale: scale)
        // 有的音轨晚一点才出声；4K 的头一帧就有一两 MB，增强层可能一帧都还没轮到
        if probeData.count >= probeSize, audioTracks.contains(where: { probe.first[$0.number] == nil }) || layers.contains(where: { probe.layers[$0.number] == nil }) {
            probeData = try await file.read(firstCluster, min(segmentEnd, firstCluster + 4 * probeSize))
            probe = try RemuxProbe(probeData, probed, main: vt.number, scale: scale)
        }
        let video = try RemuxVideoTrack.config(vt, probe, layers: layers)
        let audio = audioTracks.map { RemuxAudioTrack.config($0, probe.first[$0.number]) }

        // 簇区到哪儿为止：簇后面第一个已知的顶层元素
        var clustersEnd = segmentEnd
        for pos in [cuesAt?.pos].compactMap({ $0 }) + seeks.values + top.values.map(\.pos) where pos > firstCluster && pos < clustersEnd { clustersEnd = pos }

        func seconds(_ u: Double) -> Double { u * Double(scale) / 1e9 }
        var duration = seconds(units)
        if !(duration > 0 && duration < 1e9) { duration = seconds(Double(lastKey.time)) + 1 }
        var cuts = [firstCluster - segmentStart, -2, 0]
        let target = max(1, min(30, segmentSeconds)), early = [min(2, target), min(4, target)]
        var cut = 0.0
        for (i, key) in keys.enumerated() {
            // 开头两段短一些，起播快；以关键帧为界，单段不比目标多出半秒以上
            let n = cuts.count / 3, goal = n <= early.count ? early[n - 1] : target
            let t = seconds(Double(key.time)), length = t - cut
            if length < min(1, goal * 0.5) { continue }
            let next = i + 1 < keys.count ? seconds(Double(keys[i + 1].time)) : duration
            guard length >= goal - 0.01 || next - cut > goal + 0.5 else { continue }
            guard n < 100_000 else { throw RemuxError.damaged("duration") }
            cuts += [key.cluster, key.relative, key.time]
            cut = t
        }
        let count = cuts.count / 3
        let spans = (0..<count).map { i in
            (i + 1 < count ? seconds(Double(cuts[i * 3 + 5])) : duration) - seconds(Double(cuts[i * 3 + 2]))
        }
        var peak = 0.0, total = 0.0
        for i in 0..<count {
            let end = i + 1 < count ? segmentStart + cuts[i * 3 + 3] : clustersEnd
            let bits = Double(max(0, end - segmentStart - cuts[i * 3]) * 8)
            total += bits
            if spans[i] > 0.5 { peak = max(peak, bits / spans[i]) }
        }
        return RemuxIndex(
            size: Int64(size), duration: duration, video: video, audio: audio, muxed: muxed(audio),
            subs: texts.map { subtitle($0, cues[$0.number] ?? []) },
            durations: spans.map { max(0.001, RemuxMath.round($0 * 1000) / 1000) },
            peakBandwidth: RemuxMath.int((peak * 1.1).rounded(.up)), averageBandwidth: RemuxMath.int((total / max(1, duration)).rounded(.up)),
            scale: scale, segmentStart: segmentStart, firstCluster: firstCluster, clustersEnd: clustersEnd, cuts: cuts)
    }

    /// 没登记在 SeekHead 里：去文件尾找
    private static func strayCues(_ file: File) async throws -> Place? {
        let start = max(0, file.size - tailSize), tail = try await file.read(start, file.size)
        var i = tail.count - 8
        while i >= 0 {
            if tail[i] == 0x1C, tail.be(i, 4) == MkvID.cues, let sz = try? Ebml.size(tail, i + 4, tail.count), sz.value > 0 {
                let data = i + 4 + sz.length
                if data + sz.value <= tail.count, tail[data] == MkvID.cuePoint {
                    return Place(id: MkvID.cues, pos: start + i, data: start + data, size: sz.value)
                }
            }
            i -= 1
        }
        return nil
    }

    /// 复用进视频分段的音轨：默认轨能直通就是它；不能（TrueHD / DTS）就找同语言能直通的（蓝光 remux 通常附带一条 AC-3）
    private static func muxed(_ audio: [Audio]) -> Int? {
        let copies = audio.indices.filter { audio[$0].mode == .copy }
        guard let main = audio.firstIndex(where: \.isDefault) ?? audio.indices.first, !copies.isEmpty else { return nil }
        if audio[main].mode == .copy { return main }
        return copies.first { audio[$0].lang == audio[main].lang && !audio[$0].commentary }
            ?? copies.first { !audio[$0].commentary } ?? copies.first
    }

    private static let textFormats: Set<String> = ["S_TEXT/UTF8", "S_TEXT/ASCII", "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA", "S_TEXT/WEBVTT"]

    private static func subtitle(_ t: MkvTrack, _ cues: [MkvCue]) -> Subtitle {
        var s = Subtitle(lang: RemuxLanguage.tag(t), name: t.name, isDefault: t.isDefault, forced: t.forced, hearingImpaired: t.hearingImpaired,
                         number: t.number, format: t.codec.contains("ASS") || t.codec.contains("SSA") ? .ass : t.codec.contains("WEBVTT") ? .vtt : .srt)
        if let codec = EngineCaptions.codecs[t.codec] { (s.format, s.codec, s.head) = (.picture, codec, t.priv.data) }
        s.strip = t.strip.map(\.data)
        s.zlib = t.zlib
        s.positions = cues.flatMap { [$0.time, $0.duration, $0.cluster, $0.relative] }
        return s
    }
}
