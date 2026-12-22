import Foundation

/// 一边写一边攒的 MP4 盒子。数字都是大端，放不下的取低位
struct RemuxBoxWriter {
    private(set) var out: [UInt8] = []

    var data: Data { Data(out) }

    mutating func reserve(_ n: Int) { out.reserveCapacity(n) }
    mutating func u8(_ v: Int) { out.append(UInt8(truncatingIfNeeded: v)) }
    mutating func u16(_ v: Int) { u8(v >> 8); u8(v) }
    mutating func u32(_ v: Int) { u16(v >> 16); u16(v) }
    mutating func u64(_ v: Int) { u32(v >> 32); u32(v) }
    mutating func zeros(_ n: Int) { out.append(contentsOf: repeatElement(0, count: n)) }
    mutating func bytes(_ b: [UInt8]) { out.append(contentsOf: b) }
    mutating func bytes(_ b: Data) { out.append(contentsOf: b) }
    mutating func ascii(_ s: String) { out.append(contentsOf: s.utf8) }

    mutating func box(_ type: String, _ body: (inout RemuxBoxWriter) -> Void) {
        let at = out.count
        u32(0)
        ascii(type)
        body(&self)
        let n = out.count - at
        for i in 0..<4 { out[at + i] = UInt8(truncatingIfNeeded: n >> (24 - 8 * i)) }
    }

    mutating func full(_ type: String, _ version: Int = 0, _ flags: Int = 0, _ body: (inout RemuxBoxWriter) -> Void = { _ in }) {
        box(type) { w in
            w.u8(version)
            w.u8(flags >> 16)
            w.u16(flags)
            body(&w)
        }
    }
}

/// 初始化分段：视频一条轨，或者视频 + 复用进来的默认音轨，或者单独一条音轨
enum RemuxInit {
    static func video(_ index: RemuxIndex) -> Data {
        var tracks: [Track] = [.video(index.video)]
        if let i = index.muxed, index.audio.indices.contains(i) { tracks.append(.audio(index.audio[i])) }
        return movie(tracks, dolby: index.video.dolby != nil)
    }

    /// 直通的是音轨自己；要转码的是转出来的 AC-3
    static func audio(_ index: RemuxIndex, _ i: Int) -> Data {
        guard index.audio.indices.contains(i) else { return Data() }
        return movie([.audio(index.audio[i])], dolby: false)
    }

    private enum Track { case video(RemuxIndex.Video), audio(RemuxIndex.Audio) }

    private static func matrix(_ w: inout RemuxBoxWriter) {
        for v in [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000] { w.u32(v) }
    }

    private static func movie(_ tracks: [Track], dolby: Bool) -> Data {
        var w = RemuxBoxWriter()
        w.box("ftyp") { w in
            w.ascii("iso6")
            w.u32(0)
            for b in ["iso6", "iso5", "mp41", "dash"] + (dolby ? ["dby1"] : []) { w.ascii(b) }
        }
        w.box("moov") { w in
            w.full("mvhd") { w in
                w.u32(0); w.u32(0); w.u32(1000); w.u32(0)
                w.u32(0x00010000)
                w.u16(0x0100)
                w.zeros(10)
                matrix(&w)
                w.zeros(24)
                w.u32(tracks.count + 1)
            }
            for (n, t) in tracks.enumerated() { track(t, n + 1, &w) }
            w.box("mvex") { w in
                for n in tracks.indices {
                    w.full("trex") { w in w.u32(n + 1); w.u32(1); w.zeros(12) }
                }
            }
        }
        return w.data
    }

    private static func track(_ t: Track, _ id: Int, _ w: inout RemuxBoxWriter) {
        let isVideo: Bool, timescale: Int, lang: String, width: Int, height: Int
        switch t {
        case .video(let v): (isVideo, timescale, lang, width, height) = (true, v.timescale, "und", v.displayWidth, v.height)
        case .audio(let a): (isVideo, timescale, lang, width, height) = (false, a.timescale, a.lang, 0, 0)
        }
        w.box("trak") { w in
            w.full("tkhd", 0, 3) { w in
                w.u32(0); w.u32(0); w.u32(id); w.u32(0); w.u32(0); w.u32(0); w.u32(0)
                w.u16(0); w.u16(isVideo ? 0 : 1); w.u16(isVideo ? 0 : 0x0100); w.u16(0)
                matrix(&w)
                w.u32(width << 16)
                w.u32(height << 16)
            }
            w.box("mdia") { w in
                w.full("mdhd") { w in
                    w.u32(0); w.u32(0); w.u32(timescale); w.u32(0)
                    w.u16(language(lang))
                    w.u16(0)
                }
                w.full("hdlr") { w in
                    w.u32(0)
                    w.ascii(isVideo ? "vide" : "soun")
                    w.zeros(12)
                    w.ascii(isVideo ? "VideoHandler" : "SoundHandler")
                    w.u8(0)
                }
                w.box("minf") { w in
                    if isVideo { w.full("vmhd", 0, 1) { $0.zeros(8) } } else { w.full("smhd") { $0.zeros(4) } }
                    w.box("dinf") { w in
                        w.full("dref") { w in w.u32(1); w.full("url ", 0, 1) }
                    }
                    w.box("stbl") { w in
                        w.full("stsd") { w in
                            w.u32(1)
                            switch t {
                            case .video(let v): entry(v, &w)
                            case .audio(let a): entry(a, &w)
                            }
                        }
                        w.full("stts") { $0.u32(0) }
                        w.full("stsc") { $0.u32(0) }
                        w.full("stsz") { $0.zeros(8) }
                        w.full("stco") { $0.u32(0) }
                    }
                }
            }
        }
    }

    private static func entry(_ v: RemuxIndex.Video, _ w: inout RemuxBoxWriter) {
        w.box(v.entry) { w in
            w.zeros(6); w.u16(1)
            w.zeros(16)
            w.u16(v.width); w.u16(v.height)
            w.u32(0x00480000); w.u32(0x00480000)
            w.u32(0); w.u16(1)
            w.zeros(32)
            w.u16(0x0018); w.u16(-1)
            w.box(v.configBox) { $0.bytes(v.config) }
            if let d = v.dolby { w.box(v.dolbyBox) { $0.bytes(d) } }
            if let c = v.colour, c.count == 4 {
                w.box("colr") { w in
                    w.ascii("nclx")
                    w.u16(c[0]); w.u16(c[1]); w.u16(c[2])
                    w.u8(c[3] != 0 ? 0x80 : 0)
                }
            }
            if let d = v.mastering { w.box("mdcv") { $0.bytes(d) } }
            if let d = v.light { w.box("clli") { $0.bytes(d) } }
            w.box("pasp") { w in w.u32(v.sarWidth); w.u32(v.sarHeight) }
        }
    }

    private static func entry(_ a: RemuxIndex.Audio, _ w: inout RemuxBoxWriter) {
        w.box(a.entry) { w in
            w.zeros(6); w.u16(1)
            w.zeros(8)
            w.u16(a.channels)
            w.u16(a.bits > 16 ? a.bits : 16)
            w.zeros(4)
            w.u32(a.timescale <= 65535 ? a.timescale << 16 : 0)
            switch a.entry {
            case "mp4a": esds(a.config, &w)
            case "ac-3": w.box("dac3") { $0.bytes(a.config) }
            case "ec-3": w.box("dec3") { $0.bytes(a.config) }
            case "fLaC": w.full("dfLa") { $0.bytes(a.config) }
            case "alac": w.full("alac") { $0.bytes(a.config) }
            default: break
            }
        }
    }

    /// 描述符长度用四字节的写法，各家都认
    private static func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        let n = body.count
        return [tag, 0x80 | UInt8(n >> 21 & 127), 0x80 | UInt8(n >> 14 & 127), 0x80 | UInt8(n >> 7 & 127), UInt8(n & 127)] + body
    }

    private static func esds(_ asc: Data, _ w: inout RemuxBoxWriter) {
        let decoder = descriptor(4, [0x40, 0x15] + [UInt8](repeating: 0, count: 11) + descriptor(5, [UInt8](asc)))
        w.full("esds") { $0.bytes(descriptor(3, [0, 0, 0] + decoder + descriptor(6, [2]))) }
    }

    private static func language(_ lang: String) -> Int {
        let known = ["zh": "zho", "zh-Hans": "zho", "zh-Hant": "zho", "yue": "yue", "en": "eng", "ja": "jpn", "ko": "kor",
                     "fr": "fra", "de": "deu", "es": "spa", "it": "ita", "ru": "rus", "pt": "por"]
        let own = lang.utf8.count == 3 && lang.utf8.allSatisfy { (0x61...0x7A).contains($0) }
        let c = Array((known[lang] ?? (own ? lang : "und")).utf8).map { Int($0) - 0x60 }
        return c[0] << 10 | c[1] << 5 | c[2]
    }
}

/// moof 里的一串样本
struct RemuxRun {
    struct Sample {
        var duration: Int
        var size: Int
        var flags = 0
        /// 显示时刻减解码时刻
        var offset = 0
    }

    static let keyFrame = 0x02000000, otherFrame = 0x01010000

    var id: Int
    var video: Bool
    /// 第一个样本的解码时刻
    var base: Int
    var samples: [Sample] = []

    var size: Int { samples.reduce(0) { $0 + $1.size } }

    /// moof 和 mdat 的头，后面直接跟各串样本的数据
    static func header(_ sequence: Int, _ all: [RemuxRun]) -> [UInt8] {
        let runs = all.filter { !$0.samples.isEmpty }
        let total = 24 + runs.reduce(0) { $0 + 8 + ($1.video ? 16 : 20) + 20 + 20 + $1.samples.count * ($1.video ? 16 : 8) }
        var data = total + 8
        var w = RemuxBoxWriter()
        w.reserve(total + 8)
        w.box("moof") { w in
            w.full("mfhd") { $0.u32(sequence) }
            for r in runs {
                w.box("traf") { w in
                    w.full("tfhd", 0, r.video ? 0x020000 : 0x020020) { w in
                        w.u32(r.id)
                        if !r.video { w.u32(keyFrame) }
                    }
                    w.full("tfdt", 1) { $0.u64(r.base) }
                    let negative = r.video && r.samples.contains { $0.offset < 0 }
                    w.full("trun", negative ? 1 : 0, r.video ? 0x000F01 : 0x000301) { w in
                        w.u32(r.samples.count)
                        w.u32(data)
                        for s in r.samples {
                            w.u32(s.duration)
                            w.u32(s.size)
                            if r.video { w.u32(s.flags); w.u32(s.offset) }
                            data += s.size
                        }
                    }
                }
            }
        }
        w.u32(data - total)
        w.ascii("mdat")
        return w.out
    }
}
