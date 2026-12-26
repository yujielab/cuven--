#if canImport(CuvenVx)
import CuvenVx
import Foundation

/// 打开了的一份文件（CuvenVx 的一个 VX）。只在一个线程上用
final class EngineMedia {
    enum Kind: Sendable { case other, video, audio, text }

    /// 一条流：打开时认出来的参数
    struct Stream: Sendable {
        var kind = Kind.other
        var codec = ""
        var id = -1
        var program = -1
        var tick = (num: Int64(1), den: Int64(1))
        /// 文件里的索引记到什么时候（微秒）
        var indexed: Int64?
        var extra = Data()
        var lang = "", title = ""
        var isDefault = false, forced = false, commentary = false, hearing = false, still = false
        var width = 0, height = 0, sar = (1, 1), fps = 0.0
        var depth = 8, oddChroma = false, interlaced = false
        /// primaries、transfer、matrix、full range
        var colour = [2, 2, 2, 0]
        var dolby: Data?
        var rate = 0, channels = 0, bits = 0

        func us(_ t: Int64) -> Int64 { t.multipliedReportingOverflow(by: tick.num * 1_000_000).partialValue / tick.den }
        func ticks(_ us: Int64) -> Int64 { Int64(Double(us) * Double(tick.den) / Double(tick.num) / 1e6) }
    }

    /// C 那边要字节时找它
    private final class Tap {
        let source: EngineSource
        var stop: EngineStop
        var sequential = true
        init(_ source: EngineSource, _ stop: EngineStop) { self.source = source; self.stop = stop }
    }

    static let none = Int64.min

    let handle: OpaquePointer
    let format: String
    /// 微秒；nil = 文件里没写。sure：靠得住（没下完的靠不住）
    let duration: Int64?
    let sure: Bool
    let streams: [Stream]
    private let tap: Tap

    init(_ source: EngineSource, name: String, _ stop: EngineStop) throws {
        let tap = Tap(source, stop)
        var s = VXSource(read: { o, pos, to, len in
            guard let o, let to else { return -1 }
            let t = Unmanaged<Tap>.fromOpaque(o).takeUnretainedValue()
            return Int32(t.source.read(pos, to, Int(len), sequential: t.sequential, t.stop))
        }, stop: { o in
            guard let o else { return 1 }
            return Unmanaged<Tap>.fromOpaque(o).takeUnretainedValue().stop.isSet ? 1 : 0
        }, opaque: Unmanaged.passUnretained(tap).toOpaque(), size: source.size)
        var error: Int32 = 0
        guard let v = vx_open(&s, name, 1, &error) else {
            if stop.isSet { throw stop.error }
            throw ExternalError.unsupported("unknown format")
        }
        self.tap = tap
        handle = v
        format = String(cString: vx_format(v))
        let d = vx_duration(v)
        duration = d == Self.none ? nil : d
        sure = vx_duration_sure(v) != 0
        streams = (0..<vx_count(v)).map { i in
            var x = VXStream()
            vx_stream(v, i, &x)
            return Stream(x)
        }
    }

    deinit { vx_close(handle) }

    /// 换一件活儿：停止键跟着换
    func work(for stop: EngineStop) { tap.stop = stop }
    /// 手上这件叫停了、读不到了
    var isStopped: Bool { tap.stop.isSet }

    /// 顺着往下读（先多取一些），还是东看一眼西看一眼
    var sequential: Bool {
        get { tap.sequential }
        set { tap.sequential = newValue }
    }

    func select(_ list: [Int]) { vx_select(handle, list.map(Int32.init), Int32(list.count)) }

    /// 下一包；内容到下一次读、跳之前有效
    func next() throws -> VXPacket? {
        var p = VXPacket()
        let r = vx_read(handle, &p)
        if tap.stop.isSet { throw tap.stop.error }
        guard r >= 0 else { throw ExternalError.badResponse }
        return r == 1 ? p : nil
    }

    func seek(byte: Int64) throws {
        let ok = vx_seek_byte(handle, byte) == 0
        if tap.stop.isSet { throw tap.stop.error }
        guard ok else { throw RemuxError.damaged("seek") }
    }

    func seek(_ stream: Int, ticks: Int64) throws {
        var ok = vx_seek_time(handle, Int32(stream), ticks) == 0
        if !ok, !tap.stop.isSet { ok = vx_seek_time(handle, Int32(stream), 0) == 0 }
        if tap.stop.isSet { throw tap.stop.error }
        guard ok else { throw RemuxError.damaged("seek") }
    }
}

extension EngineMedia.Stream {
    fileprivate init(_ x: VXStream) {
        func text(_ p: UnsafePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }
        func data(_ p: UnsafePointer<UInt8>?, _ n: Int32) -> Data { p.map { Data(bytes: $0, count: Int(max(0, n))) } ?? Data() }
        kind = [EngineMedia.Kind.other, .video, .audio, .text][max(0, min(3, Int(x.kind)))]
        codec = text(x.codec)
        id = Int(x.id)
        program = Int(x.program)
        tick = (Int64(max(1, x.tb_num)), Int64(max(1, x.tb_den)))
        if x.indexed != EngineMedia.none { indexed = us(x.indexed) }
        extra = data(x.extra, x.extra_len)
        lang = text(x.lang)
        title = text(x.title)
        (isDefault, forced, commentary, hearing, still) = (x.is_default != 0, x.forced != 0, x.commentary != 0, x.hearing != 0, x.still != 0)
        (width, height, sar) = (Int(x.width), Int(x.height), (Int(max(1, x.sar_num)), Int(max(1, x.sar_den))))
        fps = x.fps_den > 0 ? Double(x.fps_num) / Double(x.fps_den) : 0
        (depth, oddChroma, interlaced) = (Int(x.depth), x.odd_chroma != 0, x.interlaced != 0)
        colour = [Int(x.primaries), Int(x.transfer), Int(x.matrix), Int(x.full_range)]
        dolby = x.dolby == nil ? nil : data(x.dolby, x.dolby_len)
        (rate, channels, bits) = (Int(x.rate), Int(x.channels), Int(x.bits))
    }
}

/// 从一处起顺着往下读，每包带上片子自己的时刻（微秒）；也管跳
final class EngineReader {
    struct Packet {
        var raw: VXPacket
        var stream: Int
        /// 显示、解码的时刻；nil = 没写
        var t: Int64?
        var d: Int64?
        var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: raw.data, count: Int(max(0, raw.size))) }
        var key: Bool { raw.key != 0 }
    }

    let media: EngineMedia
    let video: Int
    /// 没有索引的（TS、VOB）才有
    let clock: EngineClock?
    /// 片子从文件时间的哪儿算起（微秒），有 clock 时用不着
    let origin: Int64
    /// 上一次跳到了文件开头
    private(set) var atStart = true
    private var pace: Int64?
    /// 每条流最近一包在文件的哪儿：一个 PES 里装着几帧的，只有头一帧写着
    private var at: [Int: Int64] = [:]
    private var last: Int64 = 0

    init(_ media: EngineMedia, video: Int, clock: EngineClock?, origin: Int64) {
        self.media = media
        self.video = video
        self.clock = clock
        self.origin = origin
    }

    func next() throws -> Packet? {
        while let raw = try media.next() {
            let i = Int(raw.stream), written = raw.pts != EngineMedia.none ? raw.pts : raw.dts
            guard media.streams.indices.contains(i) else { continue }
            var p = Packet(raw: raw, stream: i)
            guard written != EngineMedia.none else { return p }
            if raw.pos >= 0 { (at[i], last) = (raw.pos, raw.pos) }
            let s = media.streams[i]
            if let clock {
                guard let t = clock.time(written, at: at[i] ?? last, near: pace, turning: i == video) else { continue }
                if i == video {
                    pace = t
                    if raw.pos >= 0 { clock.learn(EngineClock.Point(pos: raw.pos, t: t)) }
                }
                if raw.pts != EngineMedia.none { p.t = t }
                if raw.dts != EngineMedia.none { p.d = t + s.us(raw.dts - written) }
            } else {
                if raw.pts != EngineMedia.none { p.t = s.us(raw.pts) - origin }
                if raw.dts != EngineMedia.none { p.d = s.us(raw.dts) - origin }
            }
            return p
        }
        return nil
    }

    func rewind(to pos: Int64) throws {
        pace = nil
        (at, last) = ([:], max(0, pos))
        atStart = pos <= 0
        try media.seek(byte: max(0, pos))
    }

    /// 跳到 t 前面一点：接下来读到的第一包画面多半不晚于 t（到底是不是，读到了再看）
    func seek(_ t: Int64) throws {
        pace = nil
        atStart = t <= 0
        guard let clock else { return try media.seek(video, ticks: max(0, media.streams[video].ticks(max(0, t) + origin))) }
        try rewind(to: t > 0 ? try locate(t, clock) : 0)
    }

    /// 二分着找：照已经知道的两处按比例猜一个位置，看一眼那里是几分几秒，再缩小
    private func locate(_ t: Int64, _ clock: EngineClock) throws -> Int64 {
        media.sequential = false
        defer { media.sequential = true }
        var (lo, after) = clock.around(t)
        let mega: Int64 = 1 << 20
        for _ in 0..<16 {
            guard let hi = after else { break }
            let span = hi.pos - lo.pos, reach = Int64(Double(span) * Double(t - lo.t) / Double(max(1, hi.t - lo.t)))
            // 多读两三 MB 比再问一趟快。有现成索引的本来就隔几 MB 一处
            if reach < 3 * mega || span < (clock.isMapped ? 16 : 4) * mega { break }
            // 宁可落在前面
            let aim = lo.pos + max(mega, min(span - mega, reach - mega))
            if let p = try look(aim, clock), p.pos < hi.pos {
                clock.learn(p)
                if p.t <= t { lo = p } else { after = p }
            } else {
                after = EngineClock.Point(pos: aim, t: hi.t)
            }
        }
        return lo.pos
    }

    /// 这个位置往后第一个写着时间的画面
    func look(_ pos: Int64, _ clock: EngineClock) throws -> EngineClock.Point? {
        var from = pos
        for _ in 0..<8 {
            guard let p = try first(after: from) else { return nil }
            if let t = clock.time(p.raw, at: p.pos, near: nil, turning: false) { return EngineClock.Point(pos: p.pos, t: t) }
            // 两段的接口上多出来的几帧：再往后看
            from = p.pos + 1
        }
        return nil
    }

    func first(after pos: Int64) throws -> (pos: Int64, raw: Int64)? {
        try media.seek(byte: pos)
        for _ in 0..<2000 {
            guard let p = try media.next() else { return nil }
            if Int(p.stream) == video, p.pts != EngineMedia.none, p.pos >= pos { return (p.pos, p.pts) }
        }
        return nil
    }
}
#endif
