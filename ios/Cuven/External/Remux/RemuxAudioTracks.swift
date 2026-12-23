import Foundation

/// AC-3 / E-AC-3 的一个同步帧头
struct RemuxAC3 {
    var enhanced = false
    /// 0 独立子流、1 依附子流
    var streamType = 0
    var rateCode = 0, sizeCode = 0, version = 0, mode = 0, channelMode = 0, lfe = 0
    var rate = 48000, blocks = 6, frameSize = 0
    var bitrate = 0.0
    var channelMap: Int?
    /// 全景声（JOC）和它的复杂度
    var joc = false, complexity = 0

    static let kbps = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
    private static let rates = [48000, 44100, 32000]

    var channels: Int { [2, 1, 2, 3, 3, 4, 4, 5][channelMode & 7] + lfe }

    init(rateCode: Int, sizeCode: Int, version: Int, channelMode: Int, lfe: Int) {
        self.rateCode = rateCode
        self.sizeCode = sizeCode
        self.version = version
        self.channelMode = channelMode
        self.lfe = lfe
    }

    init?(_ d: RemuxBytes, _ p: Int) {
        guard p + 8 <= d.count, d[p] == 0x0B, d[p + 1] == 0x77 else { return nil }
        version = d[p + 5] >> 3
        do {
            if version <= 10 { try plain(d, p) } else if version <= 16 { try extended(d, p) } else { return nil }
        } catch { return nil }
        // 采样率那一格写着「保留」：不是真的帧头
        if rate == 0 { return nil }
    }

    private mutating func plain(_ d: RemuxBytes, _ p: Int) throws {
        var b = RemuxBitReader(d, from: p + 4)
        rateCode = try b.u(2)
        sizeCode = try b.u(6)
        try b.skip(5)
        mode = try b.u(3)
        channelMode = try b.u(3)
        if channelMode & 1 == 1, channelMode != 1 { try b.skip(2) }
        if channelMode & 4 != 0 { try b.skip(2) }
        if channelMode == 2 { try b.skip(2) }
        lfe = try b.u(1)
        guard rateCode < 3 else { rate = 0; return }
        rate = Self.rates[rateCode]
        let k = sizeCode >> 1 < Self.kbps.count ? Self.kbps[sizeCode >> 1] : 0
        let words = rateCode == 1 ? k * 1000 * 1536 / 44100 / 16 + (sizeCode & 1) : k * (rateCode == 0 ? 2 : 3)
        frameSize = words * 2
        bitrate = Double(k * 1000)
    }

    /// E-AC-3 一路读到 addbsi，才看得到全景声的标记
    private mutating func extended(_ d: RemuxBytes, _ p: Int) throws {
        enhanced = true
        var b = RemuxBitReader(d, from: p + 2)
        streamType = try b.u(2)
        try b.skip(3)
        let words = try b.u(11)
        rateCode = try b.u(2)
        if rateCode == 3 {
            let half = try b.u(2)
            guard half < 3 else { rate = 0; return }
            rate = Self.rates[half] / 2
        } else {
            blocks = [1, 2, 3, 6][try b.u(2)]
            rate = Self.rates[rateCode]
        }
        channelMode = try b.u(3)
        lfe = try b.u(1)
        try b.skip(5)
        frameSize = (words + 1) * 2
        bitrate = Double(frameSize * 8 * rate) / Double(blocks * 256)
        try? information(&b)
    }

    private mutating func information(_ b: inout RemuxBitReader) throws {
        let programs = channelMode == 0 ? 2 : 1
        for _ in 0..<programs {
            try b.skip(5)
            if try b.flag() { try b.skip(8) }
        }
        if streamType == 1, try b.flag() { channelMap = try b.u(16) }
        if try b.flag() { try mixing(&b, programs) }
        if try b.flag() {
            mode = try b.u(3)
            try b.skip(2)
            if channelMode == 2 { try b.skip(4) }
            if channelMode >= 6 { try b.skip(2) }
            for _ in 0..<programs { if try b.flag() { try b.skip(8) } }
            if rateCode != 3 { try b.skip(1) }
        }
        if streamType == 0, blocks != 6 { try b.skip(1) }
        if streamType == 2, try (blocks == 6 || b.flag()) { try b.skip(6) }
        if try b.flag() {
            let len = try b.u(6) + 1
            try b.skip(7)
            // flag_ec3_extension_type_a
            if try b.flag() {
                joc = true
                complexity = len >= 2 ? try b.u(8) : 0
            }
        }
    }

    private mutating func mixing(_ b: inout RemuxBitReader, _ programs: Int) throws {
        if channelMode > 2 { try b.skip(2) }
        if channelMode & 1 == 1, channelMode > 2 { try b.skip(6) }
        if channelMode & 4 != 0 { try b.skip(6) }
        if lfe == 1, try b.flag() { try b.skip(5) }
        guard streamType == 0 else { return }
        for _ in 0..<programs { if try b.flag() { try b.skip(6) } }
        if try b.flag() { try b.skip(6) }
        switch try b.u(2) {
        case 1: try b.skip(5)
        case 2: try b.skip(12)
        case 3: try b.skip((try b.u(5) + 2) * 8)
        default: break
        }
        if channelMode < 2 { for _ in 0..<programs { if try b.flag() { try b.skip(14) } } }
        if try b.flag() { for _ in 0..<blocks { if try (blocks == 1 || b.flag()) { try b.skip(5) } } }
    }

    /// 一个 MKV 帧 = 一个访问单元（独立子流 + 依附它的子流），逐个拆出帧头
    static func unit(_ d: RemuxBytes) -> [RemuxAC3] {
        var out: [RemuxAC3] = []
        var p = 0
        while p + 8 <= d.count, out.count < 16, let h = RemuxAC3(d, p), h.frameSize >= 8 {
            out.append(h)
            p += h.frameSize
        }
        return out
    }

    /// dac3
    var plainConfig: Data {
        var w = RemuxBitWriter()
        w.u(2, rateCode); w.u(5, version); w.u(3, mode); w.u(3, channelMode); w.u(1, lfe)
        w.u(5, sizeCode >> 1); w.u(5, 0)
        return Data(w.bytes)
    }

    /// dec3（ETSI TS 102 366 附录 F）；全景声靠末尾追加的那两个字节认
    static func enhancedConfig(_ unit: [RemuxAC3]) -> Data? {
        var subs: [(head: RemuxAC3, deps: Int, places: Int)] = []
        var kbps = 0.0
        for h in unit {
            kbps += h.bitrate / 1000
            if h.streamType != 1 {
                subs.append((h, 0, 0))
            } else if !subs.isEmpty {
                subs[subs.count - 1].deps += 1
                subs[subs.count - 1].places |= h.channelMap.map { ($0 >> 5) & 0x1F } ?? h.channelMode
            }
        }
        guard let first = subs.first?.head else { return nil }
        var w = RemuxBitWriter()
        w.u(13, min(8191, RemuxMath.rounded(kbps)))
        w.u(3, subs.count - 1)
        for s in subs {
            w.u(2, s.head.rateCode); w.u(5, s.head.version); w.u(2, 0)
            w.u(3, s.head.mode); w.u(3, s.head.channelMode); w.u(1, s.head.lfe)
            w.u(3, 0); w.u(4, s.deps)
            if s.deps > 0 { w.u(9, s.places) } else { w.u(1, 0) }
        }
        if first.joc { w.u(7, 0); w.u(1, 1); w.u(8, first.complexity) }
        w.align()
        return Data(w.bytes)
    }
}

enum RemuxAAC {
    private static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    struct Info { var type: Int, rate: Int, outRate: Int, channels: Int }

    static func parse(_ asc: RemuxBytes) -> Info? {
        guard asc.count >= 2 else { return nil }
        var b = RemuxBitReader(asc)
        func type() throws -> Int { let a = try b.u(5); return a == 31 ? 32 + (try b.u(6)) : a }
        func rate() throws -> Int {
            let i = try b.u(4)
            return i == 15 ? try b.u(24) : i < rates.count ? rates[i] : 0
        }
        do {
            let first = try type(), r = try rate(), ch = try b.u(4)
            // 显式 SBR / PS：外层是 5（HE-AAC）或 29（HE-AACv2），CODECS 按外层写
            if first == 5 || first == 29 {
                let out = try rate()
                _ = try type()
                return Info(type: first, rate: r, outRate: out, channels: ch)
            }
            return Info(type: first, rate: r, outRate: r, channels: ch)
        } catch { return nil }
    }

    /// 老式的 A_AAC/MPEG4/LC 之类没有 CodecPrivate：自己拼一份
    static func build(_ codec: String, rate: Int, channels: Int, outRate: Int?) -> RemuxBytes {
        func code(_ r: Int) -> Int { rates.firstIndex(of: r) ?? 3 }
        let out = outRate ?? 0
        var w = RemuxBitWriter()
        if codec.contains("SBR") || (out != 0 && out == rate * 2) {
            w.u(5, 5); w.u(4, code(rate)); w.u(4, channels); w.u(4, code(out != 0 ? out : rate * 2)); w.u(5, 2)
        } else {
            w.u(5, codec.contains("MAIN") ? 1 : codec.contains("SSR") ? 3 : codec.contains("LTP") ? 4 : 2)
            w.u(4, code(rate)); w.u(4, channels); w.u(3, 0)
        }
        w.align()
        return RemuxBytes(w.bytes)
    }
}

enum RemuxLossless {
    struct Info { var config: Data, rate: Int, channels: Int, bits: Int, frame: Int }

    /// MKV 的 FLAC CodecPrivate =「fLaC」+ 元数据块；配置盒只留第一块（STREAMINFO），标成最后一块
    static func flac(_ u: RemuxBytes) -> Info? {
        guard u.count >= 42 else { return nil }
        let blocks = u.from(u[0] == 0x66 && u[1] == 0x4C && u[2] == 0x61 && u[3] == 0x43 ? 4 : 0)
        guard blocks[0] & 0x7F == 0 else { return nil }
        let si = blocks.sub(4, 38), low = si.be(0, 2), high = si.be(2, 2)
        var config = blocks.sub(0, 38).data
        config[0] = 0x80
        return Info(config: config, rate: si[10] << 12 | si[11] << 4 | si[12] >> 4, channels: ((si[12] >> 1) & 7) + 1,
                    bits: ((si[12] & 1) << 4 | si[13] >> 4) + 1, frame: low == high ? high : 0)
    }

    /// FLAC 帧头里的块大小；0 = 不是帧头
    static func flacSamples(_ d: RemuxBytes) -> Int {
        guard d.count >= 6, d[0] == 0xFF, d[1] & 0xFE == 0xF8 else { return 0 }
        let code = d[2] >> 4
        switch code {
        case 1: return 192
        case 2...5: return 576 << (code - 2)
        case 8...: return 256 << (code - 8)
        case 6, 7:
            // 前面是帧序号，UTF-8 那样的变长写法
            let n = (UInt8(d[4]) ^ 0xFF).leadingZeroBitCount
            let p = 4 + max(1, n)
            return (code == 6 ? d[p] : d.be(p, 2)) + 1
        default: return 0
        }
    }

    static func alac(_ u: RemuxBytes) -> Info? {
        guard u.count >= 24 else { return nil }
        // 有的封装器把 'alac' 那个盒子的头也带进来了
        let c = u.from(u.count >= 36 && u.be(4, 4) == 0x616C6163 ? 12 : 0).sub(0, 24)
        return Info(config: c.data, rate: c.be(20, 4), channels: c[9], bits: c[5], frame: c.be(0, 4))
    }
}

/// 音轨 → 能直通的给出 fMP4 要的一切；DTS / TrueHD 这些标成要转码，记下源参数
enum RemuxAudioTrack {
    static func config(_ t: MkvTrack, _ first: RemuxProbe.Frame?) -> RemuxIndex.Audio {
        var a = RemuxIndex.Audio(number: t.number)
        a.lang = RemuxLanguage.tag(t)
        a.name = t.name
        a.isDefault = t.isDefault
        a.forced = t.forced
        a.commentary = t.commentary || RemuxLanguage.commentary(t.name)
        a.codec = short(t.codec)
        a.channels = some(t.audio?.channels) ?? 2
        a.sourceChannels = a.channels
        a.bits = 0
        if t.encrypted || t.zlib { return a }
        a.strip = t.strip.map(\.data)
        guard var out = copied(t, first, a) ?? converted(t, first, a) else { return a }
        // 采样率离谱的放不了
        guard (1000...768_000).contains(out.timescale), (1...255).contains(out.channels) else { return a }
        // 一帧的长短是文件里写的，也有写坏的（FLAC 的 0 是「不固定」，留着）
        if out.mode == .copy, out.frameSamples > 1 << 17 || (out.frameSamples <= 0 && out.codec != "flac") {
            out.frameSamples = out.codec == "alac" ? 4096 : 1024
        }
        out.anchor = first.map { RemuxMath.rounded($0.ns * Double(out.timescale) / 1e9) } ?? 0
        return out
    }

    private static func some(_ x: Int?) -> Int? { x == 0 ? nil : x }

    private static func copied(_ t: MkvTrack, _ first: RemuxProbe.Frame?, _ base: RemuxIndex.Audio) -> RemuxIndex.Audio? {
        var a = base
        a.mode = .copy
        switch t.codec {
        case _ where t.codec == "A_AAC" || t.codec.hasPrefix("A_AAC/"):
            let rate = some(t.audio?.rate) ?? 48000
            let asc = t.priv.count >= 2 ? t.priv : RemuxAAC.build(t.codec, rate: rate, channels: a.channels, outRate: t.audio?.outRate)
            guard let info = RemuxAAC.parse(asc) else { return nil }
            a.timescale = some(info.outRate) ?? some(t.audio?.outRate) ?? rate
            a.frameSamples = t.frameNs > 0 ? RemuxMath.rounded(Double(t.frameNs) * Double(a.timescale) / 1e9) : info.outRate > info.rate ? 2048 : 1024
            (a.entry, a.config, a.codecs) = ("mp4a", asc.data, "mp4a.40.\(info.type)")
            a.channels = some(info.channels) ?? a.channels
        case "A_AC3", "A_EAC3":
            let unit = first.map { RemuxAC3.unit($0.data) } ?? []
            guard let h = unit.first else { return nil }
            a.timescale = h.rate
            a.frameSamples = 256 * h.blocks
            a.channels = h.channels
            if !h.enhanced, unit.count == 1 {
                (a.codec, a.entry, a.config, a.codecs) = ("ac-3", "ac-3", h.plainConfig, "ac-3")
            } else {
                guard let config = RemuxAC3.enhancedConfig(unit) else { return nil }
                (a.codec, a.entry, a.config, a.codecs) = ("ec-3", "ec-3", config, "ec-3")
                // 带依附子流的是 7.1
                if unit.dropFirst().contains(where: { $0.streamType == 1 }) { a.channels = max(a.channels, 8) }
                if h.joc { a.joc = h.complexity == 0 ? 16 : h.complexity }
            }
        case "A_FLAC", "A_ALAC":
            let isFlac = t.codec == "A_FLAC"
            guard let f = isFlac ? RemuxLossless.flac(t.priv) : RemuxLossless.alac(t.priv) else { return nil }
            (a.entry, a.config, a.codecs) = (isFlac ? "fLaC" : "alac", f.config, isFlac ? "fLaC" : "alac")
            (a.timescale, a.frameSamples, a.channels, a.bits) = (f.rate, f.frame, f.channels, f.bits)
        default:
            return nil
        }
        return a
    }

    private static func converted(_ t: MkvTrack, _ first: RemuxProbe.Frame?, _ base: RemuxIndex.Audio) -> RemuxIndex.Audio? {
        let bits = t.audio?.bits ?? 0, kind = kind(t.codec, bits)
        guard kind > 0 else { return nil }
        var a = base
        a.mode = .transcode
        let rate = some(t.audio?.rate) ?? 48000
        guard (1000...768_000).contains(rate) else { return nil }
        let outRate = rate == 44100 || rate == 32000 ? rate : 48000
        a.channels = a.channels >= 3 ? 6 : a.channels == 1 ? 1 : 2
        let kbps = a.channels == 6 ? 640 : a.channels == 2 ? 256 : 128
        // 源帧多长，决定时间戳吸到哪个网格上（TrueHD 一个访问单元是 1/1200 秒）
        var frameNs = Double(t.frameNs)
        if frameNs == 0, kind == 2 || kind == 3 { frameNs = 1e9 / (rate % 44100 == 0 ? 1102.5 : 1200) }
        if frameNs == 0, kind == 12 || kind == 13 { frameNs = 1152 * 1e9 / Double(rate) }
        a.source = RemuxIndex.Source(kind: kind, rate: rate, channels: base.channels, bits: bits,
                                     extra: (kind == 4 || kind == 5) && !t.priv.isEmpty ? t.priv.data : nil,
                                     frameNs: frameNs, anchorNs: first?.ns ?? 0)
        a.timescale = outRate
        a.frameSamples = 1536
        a.bitrate = kbps * 1000
        a.entry = "ac-3"
        a.codecs = "ac-3"
        a.config = RemuxAC3(rateCode: outRate == 48000 ? 0 : outRate == 44100 ? 1 : 2, sizeCode: (RemuxAC3.kbps.firstIndex(of: kbps) ?? 0) * 2, version: 8,
                            channelMode: a.channels == 6 ? 7 : a.channels, lfe: a.channels == 6 ? 1 : 0).plainConfig
        return a
    }

    /// 解码器编号：和 audio-tx/tx.c 的 pick_decoder 对得上。0 = 转不了
    private static func kind(_ id: String, _ bits: Int) -> Int {
        if id.hasPrefix("A_DTS") { return 1 }
        switch id {
        case "A_TRUEHD": return 2
        case "A_MLP": return 3
        case "A_OPUS": return 4
        case "A_VORBIS": return 5
        case "A_PCM/INT/LIT": return [8: 14, 16: 6, 24: 7, 32: 8][bits] ?? 0
        case "A_PCM/FLOAT/IEEE": return bits == 32 ? 9 : 0
        case "A_PCM/INT/BIG": return [16: 10, 24: 11][bits] ?? 0
        case "A_MPEG/L2": return 12
        case "A_MPEG/L3": return 13
        default: return 0
        }
    }

    private static func short(_ id: String) -> String {
        let table = [("A_AAC", "aac"), ("A_AC3", "ac-3"), ("A_EAC3", "ec-3"), ("A_FLAC", "flac"), ("A_ALAC", "alac"), ("A_DTS", "dts"),
                     ("A_TRUEHD", "truehd"), ("A_MLP", "mlp"), ("A_OPUS", "opus"), ("A_VORBIS", "vorbis"), ("A_PCM/", "pcm"),
                     ("A_MPEG/L1", "mp1"), ("A_MPEG/L2", "mp2"), ("A_MPEG/L3", "mp3")]
        return table.first { id.hasPrefix($0.0) }?.1 ?? id.lowercased()
    }
}

/// MKV 的语言 → BCP 47；中文按轨道名细分简、繁、粤
enum RemuxLanguage {
    private static let table: [String: String] = [
        "eng": "en", "chi": "zh", "zho": "zh", "jpn": "ja", "kor": "ko", "fre": "fr", "fra": "fr", "ger": "de", "deu": "de",
        "spa": "es", "ita": "it", "rus": "ru", "por": "pt", "ara": "ar", "hin": "hi", "tha": "th", "vie": "vi", "ind": "id",
        "may": "ms", "msa": "ms", "tur": "tr", "pol": "pl", "dut": "nl", "nld": "nl", "swe": "sv", "nor": "no", "nob": "nb",
        "nno": "nn", "dan": "da", "fin": "fi", "gre": "el", "ell": "el", "heb": "he", "hun": "hu", "cze": "cs", "ces": "cs",
        "slo": "sk", "slk": "sk", "rum": "ro", "ron": "ro", "bul": "bg", "ukr": "uk", "hrv": "hr", "srp": "sr", "slv": "sl",
        "est": "et", "lav": "lv", "lit": "lt", "ice": "is", "isl": "is", "per": "fa", "fas": "fa", "urd": "ur", "ben": "bn",
        "tam": "ta", "tel": "te", "mal": "ml", "kan": "kn", "mar": "mr", "guj": "gu", "pan": "pa", "tgl": "tl", "fil": "fil",
        "cat": "ca", "baq": "eu", "eus": "eu", "glg": "gl", "wel": "cy", "cym": "cy", "gle": "ga", "alb": "sq", "sqi": "sq",
        "mac": "mk", "mkd": "mk", "bos": "bs", "geo": "ka", "kat": "ka", "arm": "hy", "hye": "hy", "kaz": "kk", "uzb": "uz",
        "mon": "mn", "bur": "my", "mya": "my", "khm": "km", "lao": "lo", "nep": "ne", "sin": "si", "afr": "af", "swa": "sw",
        "amh": "am", "yue": "yue", "und": "und", "zxx": "zxx", "mul": "mul",
    ]

    static func tag(_ t: MkvTrack) -> String {
        let own = t.language.isEmpty ? "und" : t.language
        let lang = !t.bcp47.isEmpty ? t.bcp47 : table[own.lowercased()] ?? own
        guard lang == "zh" || lang == "chi" else { return lang }
        let n = Array(t.name.utf16)
        if any(n, ["粤", "cantonese", "yue"]) { return "yue" }
        if any(n, ["繁", "cht", "traditional", "hant", "big5"]) || any(n, ["tc"], wordEnd: true) { return "zh-Hant" }
        if any(n, ["简", "chs", "simplified", "hans", "gb"]) || any(n, ["sc"], wordEnd: true) { return "zh-Hans" }
        return lang
    }

    static func commentary(_ name: String) -> Bool { any(Array(name.utf16), ["comment", "评论", "解说"]) }

    /// 只认 ASCII 的大小写；wordEnd：后面不能还是字母数字
    private static func any(_ s: [UInt16], _ words: [String], wordEnd: Bool = false) -> Bool {
        func lower(_ c: UInt16) -> UInt16 { (0x41...0x5A).contains(c) ? c + 32 : c }
        func letter(_ c: UInt16) -> Bool { (0x30...0x39).contains(c) || (0x61...0x7A).contains(lower(c)) || c == 0x5F }
        for w in words {
            let p = Array(w.utf16)
            guard s.count >= p.count else { continue }
            for i in 0...(s.count - p.count) where p.indices.allSatisfy({ lower(s[i + $0]) == p[$0] }) {
                if !wordEnd || i + p.count == s.count || !letter(s[i + p.count]) { return true }
            }
        }
        return false
    }
}
