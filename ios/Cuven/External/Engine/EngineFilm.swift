import Foundation

/// 系统播放器打不开的片子（TS、AVI、WMV、RMVB、VOB…）在手机上怎么放：FFmpeg（CuvenVx）拆开，
/// 画面能原样拷的原样拷、不能的解开再用硬件编一遍，出来的和 MKV 换封装出来的一个样子，后面全都照旧（ExternalReel）。
/// 没链接 CuvenVx 也编得过，只是 isAvailable 是 false
enum Engine {
    static var isAvailable: Bool {
        #if canImport(CuvenVx)
        return true
        #else
        return false
        #endif
    }

    /// disc：光盘镜像里的正片（file 已经是接好的那一份）。fuse：双层的杜比把两层合起来（EngineFusion），合不了的照旧
    static func open(_ file: ExternalFileReader, name: String, disc: ExternalDisc? = nil, fuse: Bool = false) async throws -> ReelEngine {
        #if canImport(CuvenVx)
        return try await EngineFilm.open(file, name: name, disc: disc, fuse: fuse)
        #else
        throw ExternalError.unsupported("no engine")
        #endif
    }
}

#if canImport(CuvenVx)
import CuvenVx

/// 画面、声音（连同文字字幕）各有一条线，各自顺着往下读：一段一件活儿，接着上一段的不用重新找位置
final class EngineFilm: ReelEngine, @unchecked Sendable {
    /// 重新编码用什么；没有的话只放得了能原样拷的
    #if canImport(VideoToolbox)
    static var encoder: ((EngineCanvas) throws -> EngineEncoder)? = { try EngineHardware($0) }
    #else
    static var encoder: ((EngineCanvas) throws -> EngineEncoder)?
    #endif

    let index: RemuxIndex
    let speed: Double
    let fusion: FusionWatch?
    private let source: EngineSource
    private let pictures: EnginePictures
    private let sounds: EngineSounds
    private let pictureLane: EngineLane, soundLane: EngineLane

    private init(_ plan: EnginePlan, _ pictures: EnginePictures, _ source: EngineSource, _ lane: EngineLane, name: String, fusion: FusionWatch?) {
        index = plan.index
        speed = plan.speed
        self.fusion = fusion
        self.source = source
        self.pictures = pictures
        sounds = EngineSounds(plan, source, name: name)
        pictureLane = lane
        soundLane = EngineLane("cuven.engine.sound", source)
    }

    static func open(_ file: ExternalFileReader, name: String, disc: ExternalDisc? = nil, fuse: Bool = false) async throws -> EngineFilm {
        let source = EngineSource(file), lane = EngineLane("cuven.engine.picture", source)
        do {
            return try await lane.run { stop in
                var media = try EngineMedia(source, name: name, stop)
                func made(_ fuse: Bool) throws -> EnginePlan {
                    do { return try EnginePlan(media, source: source, disc: disc, fuse: fuse, encoder: encoder) } catch {
                        // 播放列表写的和文件对不上：不照它的，当普通的 TS 自己看
                        guard var plain = disc, !plain.joints.isEmpty, !stop.isSet else { throw error }
                        plain.joints = []
                        try media.seek(byte: 0)
                        return try EnginePlan(media, source: source, disc: plain, fuse: fuse, encoder: encoder)
                    }
                }
                var plan = try made(fuse), pictures = EnginePictures(plan, media)
                let watch = pictures.watch
                // 两层一起解、合、再编：跟不上的不合，照旧只换封装
                if let watch {
                    do { try pictures.rehearse(stop) } catch {
                        if stop.isSet { throw error }
                        watch.fail("\(error)")
                        media = try EngineMedia(source, name: name, stop)
                        plan = try made(false)
                        pictures = EnginePictures(plan, media)
                    }
                }
                return EngineFilm(plan, pictures, source, lane, name: name, fusion: watch)
            }
        } catch {
            source.close()
            throw error
        }
    }

    func run(_ pass: SegmentPass) async throws -> SegmentPass.Output {
        let k = pass.segment, wants = pass.wants
        async let sound = soundLane.run(for: pass) { [sounds] in try sounds.segment(k, wants, $0) }
        if wants.video {
            try await pictureLane.run(for: pass) { [pictures, pictureLane] stop in
                try pictures.segment(k, stop) { part in
                    pass.add([part])
                    // 堆多了就等播放器来拿；后面有别的活儿等着的不等
                    var nap = 0.01
                    while pass.isFull, !pictureLane.isCrowded, !stop.isSet {
                        Thread.sleep(forTimeInterval: nap)
                        nap = min(0.1, nap * 1.5)
                    }
                    if pictureLane.isAbandoned(pass) { stop.set() }
                    if stop.isSet { throw stop.error }
                }
            }
            pass.endVideo()
        }
        return try await sound
    }

    func close() {
        pictureLane.close()
        soundLane.close()
        source.close()
    }
}

/// 一条线：活儿一件一件来，都在同一条线程上。FFmpeg 要字节时是堵着等的，不能占着 Swift 那几条公用的线程
final class EngineLane: @unchecked Sendable {
    private let queue: DispatchQueue
    private let source: EngineSource
    private let lock = NSLock()
    /// 排着的是哪几段；手上这件
    private var waiting: [Int] = []
    private var current: (stop: EngineStop, pass: SegmentPass)?
    private var closed = false

    init(_ name: String, _ source: EngineSource) {
        queue = DispatchQueue(label: name, qos: .userInitiated)
        self.source = source
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var isCrowded: Bool { sync { !waiting.isEmpty } }

    /// 没人要这一段了，后面等着的又在别处（人拖了进度）：不必做完
    func isAbandoned(_ pass: SegmentPass) -> Bool {
        pass.idle && sync { waiting.contains { $0 < pass.segment || $0 > pass.segment + 2 } }
    }

    func run<T>(for pass: SegmentPass? = nil, _ body: @escaping (EngineStop) throws -> T) async throws -> T {
        let stop = EngineStop()
        stop.onSet { [source] in source.wake() }
        let old = sync { () -> (stop: EngineStop, pass: SegmentPass)? in
            if let pass { waiting.append(pass.segment) }
            return current
        }
        if let old, isAbandoned(old.pass) { old.stop.set() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
                queue.async { [self] in
                    let off = sync { () -> Bool in
                        if let pass, let i = waiting.firstIndex(of: pass.segment) { waiting.remove(at: i) }
                        if let pass { current = (stop, pass) }
                        return closed
                    }
                    defer { sync { current = nil } }
                    c.resume(with: Result {
                        if off || stop.isSet { throw stop.error }
                        return try autoreleasepool { try body(stop) }
                    })
                }
            }
        } onCancel: {
            stop.set()
        }
    }

    func close() {
        let old = sync { () -> EngineStop? in
            closed = true
            return current?.stop
        }
        old?.set()
    }
}

#if !canImport(ObjectiveC)
private func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T { try body() }
#endif

// MARK: - 画面

/// 一段画面装成一片一片的 fMP4，和 RemuxSegment 出的一样
private struct EnginePack {
    private let writer: RemuxPicture
    private let out: (Data) throws -> Void
    private var sequence: Int
    private var bytes = 0
    private(set) var isEmpty = true

    init(_ index: RemuxIndex, _ k: Int, _ out: @escaping (Data) throws -> Void) {
        writer = RemuxPicture(index.video, expected: Int(Double(index.averageBandwidth) / 8 * 1.4))
        sequence = k * 10000 + 1
        self.out = out
    }

    /// 每段的第一帧都当关键帧标：播放器只肯从那儿开始
    mutating func add(_ d: UnsafeRawBufferPointer, _ t: Int64, key: Bool, rpu: [UInt8]? = nil) throws {
        bytes += try writer.add(d, ns: Double(t) * 1000, key: key || isEmpty, rpu: rpu)
        isEmpty = false
        if writer.readySeconds >= 1 || bytes >= RemuxSegment.fragmentBytes { try flush(final: false) }
    }

    mutating func add(_ c: EngineCoded) throws { try c.data.withUnsafeBytes { try add($0, c.t, key: c.key, rpu: c.rpu) } }
    mutating func add(_ f: RemuxLayerSync.Frame) throws { try f.data.withUnsafeBytes { try add($0, Int64(f.time), key: f.key, rpu: f.rpu) } }

    mutating func flush(final: Bool) throws {
        bytes = 0
        guard let run = writer.run(final: final) else { return }
        let part = try writer.take(run.size, header: RemuxRun.header(sequence, [run]), tail: [])
        sequence += 1
        try out(part)
    }
}

/// 出画面
private final class EnginePictures {
    private typealias Frame = RemuxLayerSync.Frame

    private let plan: EnginePlan
    private let media: EngineMedia
    private let reader: EngineReader
    /// 接着往下读正好是哪一段；nil = 得先找位置
    private var next: Int?
    /// 找位置时读到的那一包（下一次读之前有效）
    private var head: EngineReader.Packet?
    /// 上一帧的时刻，下一帧没写时间时照它往后推
    private var last: Int64?
    private let step: Int64

    /// 原样拷：下一段开头那几帧，已经读过来了
    private var held: [Frame] = []
    private var lastKey: Frame?
    /// 双层的杜比（原盘：基础层、增强层各占一路）：基础层的帧在这里等增强层那一路的 RPU，等到了的在 ready 里
    private let layer: RemuxIndex.Video.Layer?
    private var sync = RemuxLayerSync()
    private var ready: [Frame] = []

    /// 重新编码：下一段的第一幅，已经编好了
    private var decoder: OpaquePointer?
    private var carry: EngineCoded?
    private var draining = false

    /// 两层合成：交给编码器了、还没编好的那几帧的 RPU；刚用过的那一份
    private var rpus: [Int64: [UInt8]] = [:]
    private var lastRPU: [UInt8]?
    /// 合成跟不跟得上；不合的是 nil
    let watch: FusionWatch?

    init(_ plan: EnginePlan, _ media: EngineMedia) {
        self.plan = plan
        self.media = media
        reader = EngineReader(media, video: plan.picture, clock: plan.clock, origin: plan.origin)
        step = Int64(1e6 / (plan.index.video.fps ?? 25))
        layer = plan.index.video.layer
        watch = plan.fusion == nil ? nil : FusionWatch()
    }

    deinit { if let decoder { vx_video_close(decoder) } }

    func segment(_ k: Int, _ stop: EngineStop, _ out: @escaping (Data) throws -> Void) throws {
        media.work(for: stop)
        media.sequential = true
        let fresh = next != k
        next = nil
        if fresh { restart() }
        var pack = EnginePack(plan.index, k, out)
        if let encoder = plan.encoder, let fusion = plan.fusion { try fuse(k, fresh, fusion, encoder, &pack) }
        else if let encoder = plan.encoder { try convert(k, fresh, encoder, &pack) } else { try copy(k, fresh, &pack) }
        try pack.flush(final: true)
        next = k + 1
    }

    /// 换个地方从头读：手上的都不要了
    private func restart() {
        media.select([plan.picture] + (layer.map { [$0.number] } ?? []))
        (head, last, held, ready, carry, draining) = (nil, nil, [], [], nil, false)
    }

    private func read() throws -> EngineReader.Packet? {
        if let h = head { head = nil; return h }
        return try reader.next()
    }

    /// 跳到 t 前面：读到的第一包画面不能晚于它（不然中间漏了几帧）。key：从关键帧开始才解得开
    private func jump(_ t: Int64, key: Bool) throws {
        var back: Int64 = key ? (plan.clock == nil ? 0 : plan.gop) + (plan.exact ? 0 : 4 * plan.step) : 500_000
        for attempt in 0..<7 {
            try reader.seek(t - back)
            sync = RemuxLayerSync()
            while let p = try reader.next() {
                guard p.stream == plan.picture else { pair(p); continue }
                guard let at = p.t ?? p.d, p.key || !key else { continue }
                if at <= t - 250_000 || (p.key && at <= t) || reader.atStart || attempt == 6 {
                    head = p
                    return
                }
                back = max(back, at - t + back)
                break
            }
            back = max(2_000_000, back * 3)
        }
    }

    // MARK: 原样拷

    /// 每段从分界往前 lead 起的第一个关键帧开始，到下一段的那个为止。
    /// 一整段里都没有关键帧的，只好从中间切：接着放没有问题，跳到那儿要等到下一个关键帧才有画面
    private func copy(_ k: Int, _ fresh: Bool, _ pack: inout EnginePack) throws {
        let a = plan.edge(k, picture: true), b = plan.edge(k + 1, picture: true), c = plan.edge(k + 2, picture: true)
        if fresh { try jump(max(0, a), key: false) }
        // 不知道归谁的：要看下一个关键帧在哪儿
        var wait: [Frame] = [], started = !fresh
        func give(_ list: [Frame]) throws {
            for f in list {
                if f.key { lastKey = f }
                try pack.add(f)
            }
        }
        while let f = try frame() {
            let t = Int64(f.time)
            if !started {
                if t < a { if f.key { lastKey = f }; continue }
                if t < b, !f.key { wait.append(f); continue }
                started = true
                if t < b { wait = [] }
                try give(wait)
                wait = []
            }
            if t >= c || (f.key && t >= b) {
                if t < c { try give(wait); wait = [] }
                held = wait + [f]
                return try fill(k, &pack)
            }
            if t < b, wait.isEmpty { try give([f]) } else { wait.append(f) }
        }
        try give(wait)
        try fill(k, &pack)
    }

    private func frame() throws -> Frame? {
        if !held.isEmpty { return held.removeFirst() }
        while ready.isEmpty {
            guard let p = try read() else { ready = sync.rest(); break }
            guard p.stream == plan.picture else { pair(p); continue }
            let t = p.t ?? p.d ?? (last ?? 0) + step
            last = max(last ?? t, t)
            // 片头第一个关键帧之前的、解不开的那几帧
            if t < 0 { continue }
            let f = Frame(time: Int(t), key: p.key, data: [UInt8](p.bytes))
            ready = layer == nil ? [f] : sync.base(f)
        }
        return ready.isEmpty ? nil : ready.removeFirst()
    }

    /// 增强层那一路的一帧：只要它的 RPU；要合成的，整帧都要
    private func pair(_ p: EngineReader.Packet) {
        guard let layer, p.stream == layer.number, let t = p.t ?? p.d else { return }
        let rpu = RemuxLayerSync.rpu(p.bytes, layer), isWhole = plan.fusion != nil
        guard rpu != nil || isWhole else { return }
        ready += sync.layer(Int(t), rpu, data: isWhole ? [UInt8](p.bytes) : nil)
    }

    /// 这一段什么都没有（片长写长了，或者中间断了一大截）：停在前面的画面上，别让播放器卡住
    private func fill(_ k: Int, _ pack: inout EnginePack) throws {
        guard pack.isEmpty else { return }
        guard var f = lastKey else { throw RemuxError.damaged("empty segment") }
        f.time = Int(plan.starts[k])
        try pack.add(f)
    }

    // MARK: 重新编码

    private func convert(_ k: Int, _ fresh: Bool, _ encoder: EngineEncoder, _ pack: inout EnginePack) throws {
        let a = max(0, plan.edge(k)), b = plan.edge(k + 1)
        if fresh {
            if decoder == nil {
                decoder = vx_video_open(media.handle, Int32(plan.picture), encoder.isHEVC ? 10 : 8, EnginePlan.threads, plan.flags)
            } else if let decoder {
                vx_video_flush(decoder)
            }
            // 上次半路停下的，编码器里还压着几幅
            try? encoder.finish()
            _ = try? encoder.take()
            try jump(a, key: true)
        }
        guard let decoder else { throw ExternalError.unsupported("decoder") }
        if let c = carry { try pack.add(c) }
        carry = nil
        var packet: EngineReader.Packet?
        // 从关键帧解到这一段开头，路过的帧里没人参考的不解：拖动时少等一半
        let near = a - (plan.counted ? 40 : 8) * plan.step
        while true {
            var p = VXPicture()
            let got = vx_video_receive(decoder, &p)
            if got == 1 {
                var t = p.pts == EngineMedia.none ? (last.map { $0 + step } ?? a) : p.pts - (plan.counted ? Int64(p.delay) * plan.step : 0)
                if let last, t <= last { t = last + step }
                last = t
                guard t >= a else { continue }
                // 下一段的第一幅顺手编了，留着
                try encoder.encode(p, at: t, key: t >= b || pack.isEmpty)
                if t >= b { try encoder.finish() }
                for c in try encoder.take() { if c.t < b { try pack.add(c) } else { carry = c } }
                if t >= b { break }
                continue
            }
            if got < 0 { break }
            if packet == nil, !draining {
                packet = try read()
                draining = packet == nil
            }
            if var raw = packet?.raw {
                // 只有解码先后的：FFmpeg 替 B 帧猜的显示时刻不要，出来以后一起往前挪
                raw.pts = plan.counted ? EngineMedia.none : packet?.t ?? EngineMedia.none
                raw.dts = packet?.d ?? EngineMedia.none
                let at = plan.counted ? packet?.d : packet?.t
                switch vx_video_send(decoder, &raw, at.map { $0 < near } ?? false ? 1 : 0) {
                case 0: packet = nil
                case 1: break
                default: throw ExternalError.unsupported("decoder")
                }
            } else {
                _ = vx_video_send(decoder, nil, 0)
            }
        }
        if carry == nil {
            try encoder.finish()
            for c in try encoder.take() { try pack.add(c) }
        }
        if pack.isEmpty {
            try encoder.again(at: a)
            try encoder.finish()
            for c in try encoder.take() { try pack.add(c) }
        }
    }

    // MARK: 两层合成

    /// 和 convert 一样从关键帧解起、正好切在分界上；一幅画面从两层合出来，RPU 还跟着它
    private func fuse(_ k: Int, _ fresh: Bool, _ fusion: EngineFusion, _ encoder: EngineEncoder, _ pack: inout EnginePack) throws {
        let a = max(0, plan.edge(k)), b = plan.edge(k + 1)
        var spent = 0.0, from = a, losses = 0, misses = 0
        func timed<T>(_ f: () throws -> T) rethrows -> T {
            let t = DispatchTime.now().uptimeNanoseconds
            defer { spent += Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9 }
            return try f()
        }
        func collect() throws {
            for var c in try encoder.take() {
                c.rpu = rpus.removeValue(forKey: c.t)
                if c.t < b { try pack.add(c) } else { carry = c }
            }
        }
        do {
            if fresh {
                // 上次半路停下的，编码器里还压着几幅
                try? encoder.finish()
                _ = try? encoder.take()
                rpus = [:]
                try enter(a, fusion)
            }
            if let c = carry { try pack.add(c) }
            carry = nil
            var begun = !pack.isEmpty
            while true {
                do {
                    guard let s = try shot(fusion, timed) else { break }
                    guard s.t >= from else { try fusion.drop(s); continue }
                    // 下一段的第一幅顺手编了，留着
                    let isNext = s.t >= b
                    rpus[s.t] = s.rpu
                    guard try timed({ try fusion.compose(s, at: s.t, key: isNext || !begun) }) else {
                        // 坏了的一两帧跳过；一连好些帧都解不出来的，是解码器不行了
                        (rpus[s.t], misses) = (nil, misses + 1)
                        if misses > 12 { throw EngineFusion.Unfit() }
                        continue
                    }
                    (begun, from, lastRPU, misses) = (true, s.t + 1, s.rpu, 0)
                    if isNext { try timed { try encoder.finish() } }
                    try collect()
                    if isNext { break }
                } catch let e as EngineFusion.Lost {
                    losses += 1
                    if losses > 3 { throw e }
                    Thread.sleep(forTimeInterval: 0.2 * Double(losses))
                    try enter(from, fusion)
                }
            }
            if carry == nil {
                try timed { try encoder.finish() }
                try collect()
            }
            if pack.isEmpty {
                rpus[a] = lastRPU
                try encoder.again(at: a)
                try encoder.finish()
                try collect()
            }
        } catch {
            if !media.isStopped { watch?.fail("\(error)") }
            throw error
        }
        if b < .max { watch?.note(length: Double(b - a) / 1e6, spent: spent) }
        #if canImport(Darwin)
        // 再烫下去系统就要降频、调暗屏幕了：不为这个
        if ProcessInfo.processInfo.thermalState == .critical { watch?.fail("hot") }
        #endif
    }

    /// 该合的下一幅；nil = 后面没有了
    private func shot(_ fusion: EngineFusion, _ timed: (() throws -> Void) throws -> Void) throws -> EngineFusion.Shot? {
        while true {
            if let s = fusion.next(final: draining) { return s }
            if draining { return nil }
            if let f = try frame() { try timed { try fusion.push(f) } } else { draining = true }
        }
    }

    /// 从 t 前面的关键帧解起，两层都要有：双轨的，增强层的那一帧可能排在文件里更前面，读到的头一个关键帧就缺它，再往前找一个
    private func enter(_ t: Int64, _ fusion: EngineFusion) throws {
        var from = t
        for attempt in 0..<3 {
            restart()
            fusion.reset()
            try jump(from, key: true)
            guard layer != nil, attempt < 2, let first = try frame() else { return }
            if first.layer != nil || first.time <= 0 { held = [first]; return }
            from = Int64(first.time) - 1
        }
    }

    /// 两层合成跟不跟得上：从头合一小会儿。跟不上、合不成的抛。读文件花的不算，头一幅（解码器、编码器都刚开起来）也不算
    func rehearse(_ stop: EngineStop) throws {
        guard let fusion = plan.fusion, let encoder = plan.encoder, let watch else { return }
        media.work(for: stop)
        media.sequential = true
        defer {
            fusion.reset()
            try? encoder.finish()
            _ = try? encoder.take()
        }
        try enter(0, fusion)
        var frames: [Frame] = []
        while frames.count < 48, let f = try frame() { frames.append(f) }
        var began: UInt64 = 0, count = 0
        func passed() -> Double { began == 0 ? 0 : Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9 }
        for f in frames where passed() < 0.6 {
            try fusion.push(f)
            while let s = fusion.next(final: false) {
                guard try fusion.compose(s, at: s.t, key: count == 0) else { throw EngineFusion.Unfit() }
                if count == 0 { began = DispatchTime.now().uptimeNanoseconds }
                count += 1
            }
        }
        try encoder.finish()
        guard count > 0, try !encoder.take().isEmpty else { throw EngineFusion.Unfit() }
        let seconds = Double(count - 1) * Double(step) / 1e6
        if count > 8 { watch.note(length: seconds, spent: passed()) }
        guard count <= 8 || watch.speed >= EngineFusion.least else { throw EngineFusion.Slow() }
    }
}

// MARK: - 声音、文字字幕

private final class EngineSounds {
    private struct Sample { var t: Int64; var key: Bool; var data: Data; var length: Int64 = 0 }

    private let plan: EnginePlan
    private let source: EngineSource
    private let name: String
    private var media: EngineMedia?
    private var reader: EngineReader?
    private var decoders: [Int: OpaquePointer] = [:]

    /// 现在在读哪几条流
    private var selected: Set<Int> = []
    /// 读过来还没用掉的，从 kept 这个时刻起一帧不缺；nil = 得先找位置
    private var tails: [Int: [Sample]] = [:]
    private var kept: Int64?
    /// 每条流读到什么时候了、下一帧没写时间的话该是什么时候
    private var reached: [Int: Int64] = [:]
    private var following: [Int: Double] = [:]
    /// 连着几帧写的时间和该到的对不上
    private var astray: [Int: Int] = [:]
    /// 光盘的：每条流刚读到的那一帧
    private var newest: [Int: Sample] = [:]
    /// 画面走到哪儿了：声音断了一截的，靠它知道不用再等
    private var pace: Int64 = .min
    private var ended = false

    init(_ plan: EnginePlan, _ source: EngineSource, name: String) {
        self.plan = plan
        self.source = source
        self.name = name
    }

    deinit { for d in decoders.values { vx_audio_close(d) } }

    func segment(_ k: Int, _ wants: RemuxSegment.Wants, _ stop: EngineStop) throws -> SegmentPass.Output {
        let index = plan.index, a = plan.edge(k), b = plan.edge(k + 1)
        let copies = wants.audio.filter(plan.sounds.indices.contains).sorted(), raws = wants.raw.filter(plan.sounds.indices.contains).sorted()
        let texts = wants.subs.filter(plan.texts.indices.contains).sorted()
        var out = SegmentPass.Output()
        guard !(copies.isEmpty && raws.isEmpty && texts.isEmpty) else { return out }
        // 每条要读到什么时候：转码的要多读一点（RemuxTranscode）
        var until: [Int: Int64] = [:]
        for i in copies { until[plan.sounds[i].stream] = b }
        for i in raws { until[plan.sounds[i].stream] = RemuxTranscode.until(index, i, k) / 1000 + 1 }
        let need = Set(until.keys).union(texts.map { plan.texts[$0] })

        if let media { media.work(for: stop) }
        let ready = kept.map { a >= $0 && a <= max(pace, $0) + 8_000_000 } ?? false
        kept = nil
        if !ready || !need.isSubset(of: selected) { try jump(a, need, stop) }
        let last = until.values.max() ?? b
        while !ended, pace < last + 5_000_000, until.contains(where: { reached[$0.key] ?? .min < $0.value }) || (until.isEmpty && pace < b) {
            try read()
        }

        for i in copies {
            let voice = RemuxVoice(index.audio[i], sequence: k * 10000 + 1)
            for s in tails[plan.sounds[i].stream] ?? [] where s.t >= a && s.t < b {
                s.data.withUnsafeBytes { _ = voice.add($0, [0..<$0.count], Double(s.t) * 1000) }
                voice.publish(final: false)
            }
            voice.publish(final: true)
            out.audio[i] = voice.segment
        }
        for i in raws {
            out.raw[i] = (tails[plan.sounds[i].stream] ?? []).filter { $0.t >= a }.map { RemuxFrame(ns: $0.t * 1000, key: $0.key, data: $0.data) }
        }
        for i in texts {
            out.subs[i] = (tails[plan.texts[i]] ?? []).filter { $0.t >= a && $0.t < b }.map {
                RemuxSubtitleBlock(time: Int($0.t / 1000), duration: $0.length > 0 ? Int($0.length / 1000) : -1, data: $0.data)
            }
        }
        for s in tails.keys { tails[s]?.removeAll { $0.t < b } }
        kept = b
        return out
    }

    // MARK: 找位置

    private func jump(_ a: Int64, _ need: Set<Int>, _ stop: EngineStop) throws {
        let reader = try opened(stop)
        // 能原样拷的都读上：人换音轨时不用重新找位置
        selected = need.union(plan.texts)
        for (s, x) in zip(plan.sounds, plan.index.audio) where x.mode == .copy { selected.insert(s.stream) }
        reader.media.select([plan.picture] + selected.sorted())
        // 开头本来就晚的（片头没有声音）不算漏
        let watch = zip(plan.sounds, plan.index.audio).filter { need.contains($0.0.stream) && Double($0.1.anchor) / Double(max(1, $0.1.timescale)) * 1e6 <= Double(a) }.map(\.0.stream)
        var back: Int64 = 1_000_000
        for attempt in 0..<3 {
            (tails, reached, following, astray, newest, pace, ended) = ([:], [:], [:], [:], [:], .min, false)
            for d in decoders.values { vx_audio_flush(d) }
            try reader.seek(max(0, a) - back)
            while !ended, pace < max(0, a), watch.contains(where: { reached[$0] == nil }) { try read() }
            if reader.atStart || attempt == 2 || watch.allSatisfy({ tails[$0]?.first.map { $0.t <= a + 50_000 } ?? false }) { return }
            back *= 4
        }
    }

    private func opened(_ stop: EngineStop) throws -> EngineReader {
        if let reader { return reader }
        let m = try EngineMedia(source, name: name, stop)
        // 流的编号要和画面那边打开时认的一样
        guard plan.matches(m) else { throw ExternalError.badResponse }
        for (i, s) in plan.sounds.enumerated() where s.way == .decode && plan.index.audio[i].mode == .transcode {
            decoders[s.stream] = vx_audio_open(m.handle, Int32(s.stream))
        }
        let r = EngineReader(m, video: plan.picture, clock: plan.clock, origin: plan.origin)
        (media, reader) = (m, r)
        return r
    }

    // MARK: 读

    private func read() throws {
        guard let p = try reader?.next() else { ended = true; return }
        let stream = p.stream
        if stream == plan.picture {
            if let t = p.t ?? p.d { pace = max(pace, t) }
            return
        }
        guard var t = p.t ?? p.d ?? following[stream].map({ Int64($0) }) else { return }
        if plan.texts.contains(stream) {
            let length = p.raw.duration > 0 ? reader?.media.streams[stream].us(p.raw.duration) ?? 0 : 0
            let words = reader?.media.streams[stream].codec == "mov_text" ? Self.words(p.bytes) : Data(p.bytes)
            if t >= 0, !words.isEmpty { tails[stream, default: []].append(Sample(t: t, key: true, data: words, length: length)) }
            return
        }
        guard let i = plan.sounds.firstIndex(where: { $0.stream == stream }), t >= -10_000 else { return }
        let x = plan.index.audio[i]
        var s = Sample(t: t, key: true, data: Data())
        switch plan.sounds[i].way {
        case .plain:
            s.data = Data(p.bytes)
            // TrueHD 只能从 major sync 开始解
            if x.codec == "truehd" || x.codec == "mlp" { s.key = p.bytes.count >= 8 && p.bytes[4..<7].elementsEqual([0xF8, 0x72, 0x6F]) }
        case .adts:
            s.data = EnginePlan.bare(Data(p.bytes))
        case .decode:
            guard let d = decode(p, stream, x) else { return }
            s.data = d
        }
        // 写的时间常常忽早忽晚（VOB 里一帧跨两包的、WMA）：差得不多就照采样数接着往后排，不重不漏，接缝处也没有轻响。
        // 差了又一直差下去的是真的挪了位置（或者开头那一帧就写错了），照写的来
        let length = x.mode == .copy ? Double(x.frameSamples) * 1e6 / Double(x.timescale) : x.source.map { RemuxTranscode.span($0, s.data) / 1000 } ?? 0
        if plan.clock?.isMapped == true, x.mode == .copy, length > 0 {
            // 光盘里每一段写的时间都准，只是段和段的接口上帧对不齐：和前一帧撞在一格的不要，空了一格的把前一帧再放一遍（空着就是「嗒」的一声）
            following[stream] = Double(t) + length
            s.t = slot(t, x)
            if let p = newest[stream] {
                let n = (Double(s.t - p.t) / length).rounded()
                if n < 1 { return }
                if n == 2 { tails[stream, default: []].append(Sample(t: slot(p.t + Int64(length), x), key: true, data: p.data)) }
            }
            newest[stream] = s
            tails[stream, default: []].append(s)
            reached[stream] = max(reached[stream] ?? .min, s.t)
            return
        }
        if plan.clock?.isMapped == true, plan.sounds[i].way == .plain {
            // 转码的也照写的来，一帧准确多长由转码那边算
            following[stream] = Double(t) + length
            tails[stream, default: []].append(s)
            reached[stream] = max(reached[stream] ?? .min, s.t)
            return
        }
        let written = Double(t), due = following[stream] ?? written
        astray[stream] = plan.sounds[i].way != .decode && abs(due - written) > length / 2 ? (astray[stream] ?? 0) + 1 : 0
        let start = abs(due - written) < 40_000 && astray[stream] ?? 0 < 6 ? due : written
        t = Int64(start.rounded())
        s.t = t
        following[stream] = start + (length > 0 ? length : 4096 * 1e6 / Double(x.timescale))
        if x.mode == .copy { s.t = slot(t, x) }
        tails[stream, default: []].append(s)
        reached[stream] = max(reached[stream] ?? .min, s.t)
    }

    /// MP4 里的一句字幕：前两个字节是多长，字后面跟着的是样式。两句之间空着的是一句空话
    private static func words(_ b: UnsafeRawBufferPointer) -> Data {
        guard b.count > 2 else { return Data() }
        let d = Data(b[2..<min(b.count, 2 + Int(b[0]) << 8 + Int(b[1]))])
        return d.starts(with: [0xFE, 0xFF]) ? Data((String(data: d, encoding: .utf16) ?? "").utf8) : d
    }

    /// 吸到采样网格上再分段：差一两微秒不会让一帧落到两段里，或者哪段都没有
    private func slot(_ t: Int64, _ x: RemuxIndex.Audio) -> Int64 {
        let rate = Double(x.timescale), n = Double(x.frameSamples)
        guard n > 0 else { return t }
        return Int64(((Double(x.anchor) + ((Double(t) * rate / 1e6 - Double(x.anchor)) / n).rounded() * n) * 1e6 / rate).rounded())
    }

    /// 转码库不认的：解成交错的 32 位浮点
    private func decode(_ p: EngineReader.Packet, _ stream: Int, _ x: RemuxIndex.Audio) -> Data? {
        guard let d = decoders[stream], let source = x.source else { return nil }
        var raw = p.raw, pcm: UnsafePointer<Float>?, channels: Int32 = 0, rate: Int32 = 0
        let n = Int(vx_audio_decode(d, &raw, &pcm, &channels, &rate)), have = Int(channels), want = source.channels
        guard n > 0, let pcm, have > 0, Int(rate) == source.rate else { return nil }
        if have == want { return Data(bytes: pcm, count: n * have * 4) }
        // 半路换了声道数
        var out = [Float](repeating: 0, count: n * want)
        for i in 0..<n { for c in 0..<want where c < have || have == 1 { out[i * want + c] = pcm[i * have + min(c, have - 1)] } }
        return out.withUnsafeBytes { Data($0) }
    }
}
#endif
