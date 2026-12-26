import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import QuartzCore
import UIKit
import VideoToolbox
import os

// MARK: - 流畅插帧
//
// 两条管线，账户页「播放 › 流畅插帧」里选：
//   · 自研引擎（Core/Motion/MotionEngine.swift、MotionFlow.metal）：自己在 GPU 上估运动，屏幕每刷新一次按那一刻的时间
//     现画一帧直接上屏；系统的插帧只当「神经关键帧」。普通画面到 4K；HDR10 / HLG 是实验项；杜比视界原样播放。
//   · 仅系统插帧（这个文件的上半部分）：用户先要的「系统自带插帧」，1080p 及以下的普通画面，留着做对比。
//
// 这个文件：设置、系统插帧那一路的引擎、以及两条管线共用的那一层（盖在系统播放器 contentOverlayView 里：
// 系统画面上面、控件下面）——看片源能不能插、什么时候停、字幕、诊断小字。
//
// —— 系统插帧那一路 ——
// 做法：系统播放器照常播放（声音、进度、控件、画中画、隔空播放都是它的），画面另走一路：
//   AVPlayerItemVideoOutput 取解码好的帧（往前多取一两帧）
//     → 每两帧之间按屏幕刷新的时刻要几帧，交给系统的低延迟插帧
//     → 原帧 + 插出来的帧按时间送进 AVSampleBufferDisplayLayer（时基用播放器自己的，跟着暂停、拖动、缓冲）
//
// 插在哪：输出按屏幕刷新率排成等间隔的一串时刻（120 Hz 屏 1/120 秒一格，60 Hz 屏 1/60 秒），每一格算它落在前后两帧之间的哪个位置。
// 低延迟插帧只能插在 k / 2^n 处（numberOfInterpolatedFrames = n，这里 n = 3：1/8、2/8 … 7/8），所以就近取最近的那一点，
// 显示时刻仍是那一格：24 → 120 时内容位置最多差 1/16 帧（约 2.6 ms），看不出来。
//
// 镜头切换：前后两帧的亮度分布差得很多就当作切镜，这一对不插，前一半显示前一帧、后一半显示后一帧（不出两个镜头叠在一起的帧）。
//
// 跟不上时：插好的帧送出去时已经过了显示时刻，就把整串画面往后挪一格（最多约 66 ms）；还是来不及的那几格用原帧顶上。
// 画面时间往前走了却一直送不出帧、出错连着 5 次，就清掉这一层，下面的系统画面露出来（不会卡在一帧上）。
//
// —— 两条管线共用 ——
// 字幕：这一层盖住了系统画面，也就盖住了系统画的字幕。所以插帧开着时字幕由这里画（AVPlayerItemLegibleOutput，
// 同时让系统不画，免得两份）；插帧停下（半折、画中画、倍速、投屏、退到后台、过热、低电量模式、出错）时把字幕交还给系统。
//
// 不停在一帧上（用户反馈「画面卡在某一帧、声音照常，几秒后恢复，反复」）：这一层盖着的系统画面一直是活的
// （suppressesPlayerRendering = false）。播着、这一层约 0.35 秒没有新画面，就先把它藏起来露出系统画面；新画面又接上了再露出来。
// 放弃要算数：30 秒里卡了三回、引擎出错、播放器自己在丢帧（解码吃紧：约 5 秒丢 24 帧以上），这一部就不再插——按片名记住
// （自动恢复会换 item、甚至换线路；过热、暂停再接也都不重新开），关掉播放器时忘掉。过热停下后要凉够一分钟才重新开。
// 不插的时候不往 item 上挂取帧的输出（系统插帧那一路停下时也摘掉），不给解码多添一份活。

private let interpLog = Logger(subsystem: "us.cuven.tv", category: "interpolation")

@MainActor
private func ilog(_ s: String) {
    interpLog.info("\(s, privacy: .public)")
    Perf.file("interp: " + s)
}

enum FrameInterpolation {
    static let key = "frame_interpolation_v2"
    static let diagnosticsKey = "frame_interpolation_diag_v2"
    static let hdrKey = "frame_interpolation_hdr_v2"
    static let neuralKey = "frame_interpolation_neural_v2"

    /// 用哪条管线：自研（Core/Motion/：自己估运动、按屏幕刷新的时刻现画，系统插帧只当神经关键帧）、
    /// 或者只用系统自带的低延迟插帧（这个文件上半部分，1080p 以下的普通画面；留着做对比）
    enum Mode: String, CaseIterable, Identifiable {
        case off, motion, system
        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: return L("关闭", "off")
            case .motion: return L("Cuven 插帧")
            case .system: return L("系统插帧")
            }
        }
        var hint: String {
            switch self {
            case .off: return L("按影片原有的帧率播放")
            case .motion: return L("按屏幕刷新率补出中间帧，让画面更流畅，也适用于 4K")
            case .system: return L("使用 iOS 自带的插帧，适用于 1080p 及以下的非 HDR 画面")
            }
        }
    }

    /// 左上角的诊断小字；「分区图」再把画面按三路染色（红：退回原帧 / 神经中间帧，绿：运动补偿，蓝：不动）
    enum Diagnostics: String, CaseIterable, Identifiable {
        case off, stats, routes
        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: return L("关闭", "off")
            case .stats: return L("数据", "stats")
            case .routes: return L("数据 + 分区图")
            }
        }
    }

    static var mode: Mode { Mode(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .off }
    /// 只有能用诊断的账户（PlayerDiagnostics.allowed）才看得到
    static var diagnostics: Diagnostics {
        guard PlayerDiagnostics.allowed else { return .off }
        return Diagnostics(rawValue: UserDefaults.standard.string(forKey: diagnosticsKey) ?? "") ?? .off
    }
    /// HDR10 / HLG 也插帧（实验项，只有自研引擎；杜比视界不管开不开都原样播放）
    static var hdr: Bool { UserDefaults.standard.bool(forKey: hdrKey) }
    /// 自研引擎用不用系统插帧算的中间帧（默认用；关掉可以对比效果和发热）
    static var neural: Bool { UserDefaults.standard.object(forKey: neuralKey) as? Bool ?? true }

    /// 系统插帧那一路的 numberOfInterpolatedFrames：可插的点是 k / 2^depth（depth = 3 → 1/8 … 7/8）
    static let depth = 3
    /// 系统插帧那一路只给 1080p 及以下（横竖都算）；自研那一路的神经关键帧也按这个上限
    static let maxLongSide = 1920
    static let maxPixels = 1920 * 1088

    static func fourCC(_ v: OSType) -> String {
        let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        let s = String(bytes: bytes, encoding: .ascii) ?? ""
        return s.allSatisfy { $0.isASCII && !$0.isWhitespace } && s.count == 4 ? s : String(v)
    }

    static func rate(_ fps: Double) -> String {
        guard fps > 0 else { return "?" }
        let r = (fps * 1000).rounded() / 1000
        return r == r.rounded() ? String(Int(r)) : String(format: "%.3f", r)
    }
}

// MARK: - 引擎（自己的串行队列：取帧、插帧、送进显示层）

final class InterpolationEngine: @unchecked Sendable {
    struct Snapshot: Sendable {
        var sourceFPS: Double
        var outputFPS: Double
        var interpolatedPerSecond: Double
        var callMs: Double
        var delayMs: Double
        var late: Int
        var cuts: Int
        var errors: Int
        var stalls: Int
        var failure: String?
    }

    private struct Source {
        let buffer: CVPixelBuffer
        let time: Double
        /// 48 × 27 的亮度取样（切镜判断用；不是 8 bit 4:2:0 的格式没有）
        let luma: [UInt8]?
    }

    private enum Job {
        case single(Source)
        case pair(Source, Source)
    }

    /// 输出的一格：显示时刻和内容取哪里（0：前一帧原样；points：后一帧原样；其余：插在 k / points 处）
    private struct Target {
        let time: Double
        var k: Int
    }

    private struct Inflight {
        let a: Source
        let b: Source
        let targets: [Target]
        let buffers: [Int: CVPixelBuffer]
        let started: CFTimeInterval
        let generation: Int
    }

    private let queue = DispatchQueue(label: "us.cuven.tv.interpolation", qos: .userInteractive)
    private let output: AVPlayerItemVideoOutput
    private let renderer: AVSampleBufferVideoRenderer
    private let configuration: VTLowLatencyFrameInterpolationConfiguration
    private let processor = VTFrameProcessor()
    private let width: Int
    private let height: Int
    private let format: OSType
    /// 输出一格的长度（1 / 屏幕刷新率）
    private let step: Double
    private let points: Int
    /// 整串画面最多往后挪多少（再多口型就对不上了）
    private let maxDelay = 0.067

    private var pool: CVPixelBufferPool?
    private var sessionOpen = false
    private var paused = false
    private var failure: String?

    private var generation = 0
    private var previous: Source?
    private var lastFetched: Double?
    private var interval: Double
    private var anchor: Double?
    private var jobs: [Job] = []
    private var inflight: Inflight?
    private var busy = false
    private var delay = 0.0
    /// 最后送进显示层的那一帧的显示时刻（已含 delay）
    private var lastEnqueued: Double? {
        didSet {
            edgeLock.lock()
            edge = lastEnqueued
            edgeLock.unlock()
        }
    }
    /// lastEnqueued 的副本，加锁给主线程读（这个队列卡住时也读得到）：时基走过了它，显示层就停在最后一帧上
    private let edgeLock = NSLock()
    private var edge: Double?
    private var consecutiveErrors = 0

    private var callMs = 0.0
    private var late = 0
    private var cuts = 0
    private var errors = 0
    private var stalls = 0
    private var windowStart = CACurrentMediaTime()
    private var windowEnqueued = 0
    private var windowInterpolated = 0
    private var outputFPS = 0.0
    private var interpolatedPerSecond = 0.0

    init(output: AVPlayerItemVideoOutput, renderer: AVSampleBufferVideoRenderer,
         configuration: VTLowLatencyFrameInterpolationConfiguration,
         width: Int, height: Int, format: OSType, displayRate: Int, sourceFPS: Double) {
        self.output = output
        self.renderer = renderer
        self.configuration = configuration
        self.width = width
        self.height = height
        self.format = format
        self.step = 1 / Double(max(displayRate, 30))
        self.points = 1 << FrameInterpolation.depth
        self.interval = sourceFPS > 1 ? 1 / sourceFPS : 1 / 24
    }

    // MARK: 对外（都排到自己的队列上）

    /// 载入插帧模型（可能比一帧长得多，所以不在主线程）；done 在这个队列上回调，nil 是成功
    func start(_ done: @escaping @Sendable (String?) -> Void) {
        queue.async {
            do {
                try self.processor.startSession(configuration: self.configuration)
                self.sessionOpen = true
                self.pool = self.makePool()
                if self.pool == nil {
                    self.processor.endSession()
                    self.sessionOpen = false
                    done(L("建不了插帧输出的缓冲区"))
                } else {
                    done(nil)
                }
            } catch {
                done(L("插帧启动失败（\((error as NSError).code)）"))
            }
        }
    }

    /// 屏幕每刷新一次叫一下：取新帧、排插帧
    func pump() {
        queue.async { self.tick() }
    }

    /// 暂停（半折、画中画、倍速、投屏、后台）：清掉这一层，露出系统画面；恢复时从当前位置重新接
    func setPaused(_ on: Bool) {
        queue.async {
            guard self.paused != on else { return }
            self.paused = on
            self.restart(clear: true)
        }
    }

    /// 进度跳了（拖动、从后台回来）
    func reset() {
        queue.async { self.restart(clear: true) }
    }

    func stop() {
        queue.async {
            self.restart(clear: true)
            if self.sessionOpen {
                self.processor.endSession()
                self.sessionOpen = false
            }
        }
    }

    /// 显示层里排到了哪一刻（播放器时基上的时间；nil：刚清空、还没送）。任何线程都能调
    func queuedUntil() -> Double? {
        edgeLock.lock()
        defer { edgeLock.unlock() }
        return edge
    }

    func snapshot(_ done: @escaping @Sendable (Snapshot) -> Void) {
        queue.async {
            done(Snapshot(sourceFPS: self.interval > 0 ? 1 / self.interval : 0, outputFPS: self.outputFPS,
                          interpolatedPerSecond: self.interpolatedPerSecond, callMs: self.callMs,
                          delayMs: self.delay * 1000, late: self.late, cuts: self.cuts, errors: self.errors,
                          stalls: self.stalls, failure: self.failure))
        }
    }

    // MARK: 取帧

    private func currentItemTime() -> Double? {
        let t = output.itemTime(forHostTime: CACurrentMediaTime())
        return t.isNumeric ? t.seconds : nil
    }

    private func tick() {
        guard sessionOpen, !paused, failure == nil else { return }
        let host = CACurrentMediaTime()
        rollWindow(host)
        guard let now = currentItemTime() else { return }

        // 插帧一直没回来（不该发生）：当作出错，接着往下走
        if busy, let f = inflight, host - f.started > 1.0 {
            busy = false
            inflight = nil
            errors += 1
            consecutiveErrors += 1
            if consecutiveErrors >= 5 { fail(L("插帧没有响应")); return }
            startNext()
        }

        // 进度跳了：从当前位置重新接
        if let lf = lastFetched, now - lf > 1.0 || lf - now > 1.5 {
            restart(clear: true)
        }

        // 画面时间往前走了，这一层却一直没有新帧：清掉，露出系统画面，从当前位置重新接
        if let last = lastEnqueued, now - (last - delay) > 0.75 {
            stalls += 1
            restart(clear: true)
            if stalls > 8 { fail(L("一直跟不上，已改回原样播放")); return }
        }

        var taken = 0
        while taken < 8 {
            var probe = now
            if let lf = lastFetched {
                // 下一帧大约在 lf + interval：问 lf + 1.5 个间隔，正好拿到下一帧、不跳帧；落后了就直接追到现在
                probe = max(lf + interval * 1.5, now)
                if probe > now + 0.15 { break }
            }
            let pt = CMTime(seconds: probe, preferredTimescale: 1_000_000)
            guard output.hasNewPixelBuffer(forItemTime: pt) else { break }
            var shown = CMTime.invalid
            guard let pb = output.copyPixelBuffer(forItemTime: pt, itemTimeForDisplay: &shown) else { break }
            taken += 1
            accept(pb, at: shown.isNumeric ? shown.seconds : probe)
        }
    }

    private func accept(_ buffer: CVPixelBuffer, at time: Double) {
        let src = Source(buffer: buffer, time: time, luma: Self.luma(buffer))
        guard let prev = previous else {
            begin(src)
            startNext()
            return
        }
        let gap = time - prev.time
        if gap <= 0.0005 {
            // 往回跳了一大截（拖回去）：从这一帧重新接；同一帧再来一次：不管
            if gap < -0.05 {
                restart(clear: true)
                begin(src)
                startNext()
            }
            return
        }
        lastFetched = time
        previous = src
        if gap > 0.25 {
            // 中间断了（缓冲、丢了一段）：不跨着插，从这一帧重新排格子
            anchor = time
            jobs.append(.single(src))
        } else {
            interval = interval * 0.9 + gap * 0.1
            jobs.append(.pair(prev, src))
        }
        startNext()
    }

    private func begin(_ src: Source) {
        previous = src
        lastFetched = src.time
        anchor = src.time
        jobs.append(.single(src))
    }

    private func restart(clear: Bool) {
        generation += 1
        jobs.removeAll()
        previous = nil
        lastFetched = nil
        anchor = nil
        lastEnqueued = nil
        renderer.flush(removingDisplayedImage: clear, completionHandler: nil)
    }

    private func fail(_ why: String) {
        failure = why
        restart(clear: true)
        if sessionOpen {
            processor.endSession()
            sessionOpen = false
        }
    }

    // MARK: 插帧

    private func startNext() {
        while !busy, !jobs.isEmpty {
            switch jobs.removeFirst() {
            case .single(let s):
                emit(s.buffer, at: s.time, propagatingFrom: nil)
            case .pair(let a, let b):
                run(a, b)
            }
        }
    }

    private func run(_ a: Source, _ b: Source) {
        let span = b.time - a.time
        guard let anchor, span > 0 else {
            emit(b.buffer, at: b.time, propagatingFrom: nil)
            return
        }
        // 落在 [a, b) 里的输出格
        var targets: [Target] = []
        var j = ((a.time - anchor) / step - 1e-3).rounded(.up)
        while targets.count < 64 {
            let t = anchor + j * step
            if t >= b.time - step * 1e-3 { break }
            let k = Int(((t - a.time) / span * Double(points)).rounded())
            targets.append(Target(time: t, k: min(max(k, 0), points)))
            j += 1
        }
        guard !targets.isEmpty else { return }

        func nearest(_ k: Int) -> Int { k * 2 < points ? 0 : points }

        // 切镜：这一对不插
        if isCut(a, b) {
            cuts += 1
            for i in targets.indices { targets[i].k = nearest(targets[i].k) }
        }

        // 算完就过了显示时刻的格：用原帧顶上，整串往后挪一格
        if let now = currentItemTime() {
            let ready = now + callMs / 1000 * 1.5 + 0.003
            var lateHere = false
            for i in targets.indices where targets[i].k > 0 && targets[i].k < points && targets[i].time + delay < ready {
                targets[i].k = nearest(targets[i].k)
                lateHere = true
            }
            if lateHere {
                late += 1
                bumpDelay()
            }
        }

        let ks = Array(Set(targets.map(\.k).filter { $0 > 0 && $0 < points })).sorted()
        guard !ks.isEmpty, let pool else {
            for t in targets { emit(t.k * 2 < points ? a.buffer : b.buffer, at: t.time, propagatingFrom: nil) }
            return
        }

        var buffers: [Int: CVPixelBuffer] = [:]
        var destinations: [VTFrameProcessorFrame] = []
        for k in ks {
            var pb: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let pb,
                  let frame = VTFrameProcessorFrame(buffer: pb, presentationTimeStamp: Self.cm(a.time + span * Double(k) / Double(points)))
            else {
                for t in targets { emit(t.k * 2 < points ? a.buffer : b.buffer, at: t.time, propagatingFrom: nil) }
                return
            }
            buffers[k] = pb
            destinations.append(frame)
        }
        guard let previousFrame = VTFrameProcessorFrame(buffer: a.buffer, presentationTimeStamp: Self.cm(a.time)),
              let sourceFrame = VTFrameProcessorFrame(buffer: b.buffer, presentationTimeStamp: Self.cm(b.time)),
              let parameters = VTLowLatencyFrameInterpolationParameters(sourceFrame: sourceFrame, previousFrame: previousFrame,
                                                                        interpolationPhase: ks.map { Float($0) / Float(points) },
                                                                        destinationFrames: destinations)
        else {
            for t in targets { emit(t.k * 2 < points ? a.buffer : b.buffer, at: t.time, propagatingFrom: nil) }
            return
        }

        busy = true
        let gen = generation
        inflight = Inflight(a: a, b: b, targets: targets, buffers: buffers, started: CACurrentMediaTime(), generation: gen)
        processor.process(parameters: parameters) { [weak self] _, error in
            let code = error.map { ($0 as NSError).code }
            guard let self else { return }
            self.queue.async { self.finish(gen, errorCode: code) }
        }
    }

    private func finish(_ gen: Int, errorCode: Int?) {
        busy = false
        guard let job = inflight, job.generation == gen, gen == generation else {
            if inflight?.generation == gen { inflight = nil }
            startNext()
            return
        }
        inflight = nil
        let ms = (CACurrentMediaTime() - job.started) * 1000
        callMs = callMs == 0 ? ms : callMs * 0.9 + ms * 0.1
        if let errorCode {
            errors += 1
            consecutiveErrors += 1
            if consecutiveErrors >= 5 { fail(L("插帧出错（\(errorCode)），已改回原样播放")); return }
        } else {
            consecutiveErrors = 0
            windowInterpolated += job.buffers.count
            for pb in job.buffers.values { CVBufferPropagateAttachments(job.a.buffer, pb) }
        }
        for t in job.targets {
            if t.k == 0 {
                emit(job.a.buffer, at: t.time, propagatingFrom: nil)
            } else if t.k == points {
                emit(job.b.buffer, at: t.time, propagatingFrom: nil)
            } else if errorCode == nil, let pb = job.buffers[t.k] {
                emit(pb, at: t.time, propagatingFrom: nil)
            } else {
                emit(t.k * 2 < points ? job.a.buffer : job.b.buffer, at: t.time, propagatingFrom: nil)
            }
        }
        startNext()
    }

    private func bumpDelay() {
        delay = min(maxDelay, delay + step)
    }

    // MARK: 送进显示层

    private func emit(_ buffer: CVPixelBuffer, at time: Double, propagatingFrom source: CVPixelBuffer?) {
        let shown = time + delay
        if let last = lastEnqueued, shown <= last + 0.0005 { return }
        if let source { CVBufferPropagateAttachments(source, buffer) }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                           formatDescriptionOut: &description) == noErr,
              let description else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: step, preferredTimescale: 1_000_000),
                                        presentationTimeStamp: Self.cm(shown), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                       formatDescription: description, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        renderer.enqueue(sample)
        lastEnqueued = shown
        windowEnqueued += 1
        // 送进去时已经过了显示时刻：以后整串多留一格
        if let now = currentItemTime(), shown < now {
            late += 1
            bumpDelay()
        }
    }

    private func rollWindow(_ host: CFTimeInterval) {
        let dt = host - windowStart
        guard dt >= 1 else { return }
        outputFPS = Double(windowEnqueued) / dt
        interpolatedPerSecond = Double(windowInterpolated) / dt
        windowEnqueued = 0
        windowInterpolated = 0
        windowStart = host
    }

    private func makePool() -> CVPixelBufferPool? {
        var attrs: [String: Any] = [:]
        for (k, v) in configuration.destinationPixelBufferAttributes { attrs[k] = v }
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        if attrs[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 8]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &pool) == kCVReturnSuccess
        else { return nil }
        return pool
    }

    private static func cm(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1_000_000)
    }

    // MARK: 切镜

    private static let lumaColumns = 48
    private static let lumaRows = 27

    private static func luma(_ pb: CVPixelBuffer) -> [UInt8]? {
        let f = CVPixelBufferGetPixelFormatType(pb)
        guard f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(pb) >= 2 else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w > 0, h > 0 else { return nil }
        let p = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: lumaColumns * lumaRows)
        for y in 0..<lumaRows {
            let yy = (y * 2 + 1) * h / (lumaRows * 2)
            for x in 0..<lumaColumns {
                let xx = (x * 2 + 1) * w / (lumaColumns * 2)
                out[y * lumaColumns + x] = p[yy * row + xx]
            }
        }
        return out
    }

    /// 两帧的亮度分布差得多（直方图）且逐点也差得多：当作换了镜头。快速平移时逐点差很大但分布差不多，不算
    private func isCut(_ a: Source, _ b: Source) -> Bool {
        guard let la = a.luma, let lb = b.luma, la.count == lb.count, !la.isEmpty else { return false }
        var mad = 0
        var ha = [Int](repeating: 0, count: 16)
        var hb = [Int](repeating: 0, count: 16)
        for i in 0..<la.count {
            mad += abs(Int(la[i]) - Int(lb[i]))
            ha[Int(la[i] >> 4)] += 1
            hb[Int(lb[i] >> 4)] += 1
        }
        let n = Double(la.count)
        let meanDiff = Double(mad) / n
        var hd = 0
        for i in 0..<16 { hd += abs(ha[i] - hb[i]) }
        let histDiff = Double(hd) / n          // 0…2
        return (histDiff > 0.5 && meanDiff > 20) || meanDiff > 60
    }
}

// MARK: - 叠在系统画面上的那一层（主线程）

/// 显示层 + 字幕 + 诊断小字
private final class InterpolationRootView: UIView {
    /// 系统插帧那一路的显示层
    final class VideoView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }

    /// 自研那一路的显示层（每次开始都换一张新的：没画过的层是空的，下面的系统画面照常露着）
    final class MetalView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    }

    let video = VideoView()
    private(set) var metal: MetalView?
    let subtitle = UILabel()
    let hudBox = UIView()
    let hud = UILabel()
    /// 画面的原始尺寸（字幕排在画面里靠下）
    var videoSize: CGSize = .zero { didSet { if videoSize != oldValue { setNeedsLayout() } } }
    var onLayout: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = true
        video.backgroundColor = .clear
        video.displayLayer.videoGravity = .resizeAspect
        addSubview(video)

        subtitle.numberOfLines = 0
        subtitle.textAlignment = .center
        subtitle.textColor = .white
        subtitle.layer.shadowColor = UIColor.black.cgColor
        subtitle.layer.shadowOpacity = 0.9
        subtitle.layer.shadowRadius = 3
        subtitle.layer.shadowOffset = CGSize(width: 0, height: 1)
        subtitle.isHidden = true
        addSubview(subtitle)

        hudBox.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        hudBox.layer.cornerRadius = 8
        hudBox.layer.cornerCurve = .continuous
        hudBox.isHidden = true
        hud.numberOfLines = 0
        hud.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        hud.textColor = UIColor.white.withAlphaComponent(0.92)
        hudBox.addSubview(hud)
        addSubview(hudBox)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func makeMetal() -> MetalView {
        removeMetal()
        let v = MetalView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        insertSubview(v, aboveSubview: video)
        metal = v
        return v
    }

    func removeMetal() {
        metal?.removeFromSuperview()
        metal = nil
    }

    func setSubtitle(_ text: String?) {
        let t = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        subtitle.text = (t?.isEmpty ?? true) ? nil : t
        subtitle.isHidden = subtitle.text == nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        video.frame = bounds

        let rect = videoSize.width > 0 && videoSize.height > 0 ? AVMakeRect(aspectRatio: videoSize, insideRect: bounds) : bounds
        let fontSize = max(15, min(34, rect.height * 0.052))
        if subtitle.font.pointSize != fontSize { subtitle.font = .systemFont(ofSize: fontSize, weight: .semibold) }
        let maxWidth = rect.width * 0.9
        let fit = subtitle.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        let bottom = min(rect.maxY, bounds.maxY - safeAreaInsets.bottom) - rect.height * 0.06
        subtitle.frame = CGRect(x: rect.midX - min(fit.width, maxWidth) / 2, y: bottom - fit.height,
                                width: min(fit.width, maxWidth), height: fit.height)

        let pad: CGFloat = 8
        let hudFit = hud.sizeThatFits(CGSize(width: bounds.width * 0.7, height: .greatestFiniteMagnitude))
        hudBox.frame = CGRect(x: safeAreaInsets.left + 12, y: safeAreaInsets.top + 12,
                              width: hudFit.width + pad * 2, height: hudFit.height + pad * 2)
        hud.frame = CGRect(x: pad, y: pad, width: hudFit.width, height: hudFit.height)
        onLayout?()
    }
}

/// 计时器、刷新回调的 target（不让它们反过来留住整层）
@MainActor
private final class InterpolationTicker: NSObject {
    weak var owner: FrameInterpolationOverlay?
    init(owner: FrameInterpolationOverlay) { self.owner = owner }
    @objc func displayTick() { owner?.displayTick() }
    @objc func refreshTick() { owner?.refresh() }
}

/// 系统画的字幕被这一层盖住：插帧开着时字幕从这里拿、在这里画
private final class LegibleRelay: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    var onText: (@MainActor (String?) -> Void)?

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let text = strings.map(\.string).joined(separator: "\n")
        MainActor.assumeIsolated { self.onText?(text) }
    }
}

/// 比一个 item 活得长的记忆（主线程）：
///   · 哪一部已经放弃插帧：按片名记（自动恢复会换 item、换线路，地址和 item 都会变），播放器关掉时清空；
///   · 最后一次看到过热的时刻：整台设备的事，凉够一分钟才重新开（不在过热线上来回开关、来回挂输出）
@MainActor
private enum InterpolationMemory {
    static var verdicts: [String: String] = [:]
    static var lastHot: CFTimeInterval?
    private static var closeObserver: NSObjectProtocol?

    static func watchClose() {
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InterpolationMemory.verdicts.removeAll() }
        }
    }
}

@MainActor
final class FrameInterpolationOverlay {
    private let root = InterpolationRootView()
    private lazy var ticker = InterpolationTicker(owner: self)
    private let legibleRelay = LegibleRelay()

    /// 现在接着的播放器（半折时系统播放器那一层放开了播放器，但这里仍拿得到）
    var player: () -> AVPlayer? = { nil }
    /// 系统播放器的画面怎么放（双击放大）：显示层跟着
    var gravity: () -> AVLayerVideoGravity = { .resizeAspect }

    private weak var item: AVPlayerItem?
    private var legible: AVPlayerItemLegibleOutput?
    private var timer: Timer?
    private var itemObserver: NSObjectProtocol?
    private var appObservers: [NSObjectProtocol] = []

    // 系统插帧那一路
    private var output: AVPlayerItemVideoOutput?
    private var engine: InterpolationEngine?
    private var running = false
    private var engineBlocked = false
    private var link: CADisplayLink?
    private var snapshot: InterpolationEngine.Snapshot?

    // 自研那一路
    private var motion: MotionEngine?
    private var motionOutput: AVPlayerItemVideoOutput?
    private var motionSize = CGSize.zero
    private var motionSnapshot: MotionEngine.Snapshot?
    private var motionCrop = SIMD4<Float>(1, 1, 0, 0)
    private var motionRoutes = false
    private var motionShown = false
    private var motionStarted: CFTimeInterval = 0
    private var motionNeural = true
    private var motionHDR = false
    private var motionStallsSeen = 0
    private var systemStallsSeen = 0

    // 不停在一帧上（两路共用；同一时间只有一路在跑）
    /// 播放器这一回从什么时候起一直在播（暂停、缓冲、拖动时是 nil）
    private var playingSince: CFTimeInterval?
    /// 这一层停在一帧上、先藏起来了
    private var staleHidden = false
    private var hiddenAt: CFTimeInterval = 0
    private var shownSince: CFTimeInterval = 0
    /// 进度刚跳过（拖动、快进快退）：新位置的帧要一会儿才出来，这 1 秒里不算停住
    private var jumpedAt: CFTimeInterval = 0
    private var hiddenDraws = 0
    private var freshStreak = 0
    private var staleHides = 0
    /// 这一部卡过的回（开始的时刻，留 30 秒）；同一回里接连报的只算一次
    private var stallEpisodes: [CFTimeInterval] = []
    private var lastStallEvent: CFTimeInterval = -1000
    /// 播放器自己丢的帧（访问日志）：插帧开着时每秒取一次，留 5 秒多
    private var dropSamples: [(t: CFTimeInterval, n: Int)] = []
    private var dropEvent = -1
    private var lastDropCheck: CFTimeInterval = 0
    /// 最后一次往 item 上挂取帧输出的时刻：挂上那一下解码管线要重新配置，会丢几帧，头 2 秒不算
    private var outputAddedAt: CFTimeInterval = 0
    private var dropRecent = 0

    /// 这一部的身份：片名（prepare 给的）；没有就用地址的路径（不带主机和端口）
    private var titleName = ""
    /// 现在这个 item 属于哪一部（换 item 时定下：自动恢复换的 item 还是同一部）
    private var itemKey = ""

    private var sourceInfo: HLSVideoInfo?
    private var nameSaysHDR = false
    private var nameSaysDolby = false
    private var suspended = false
    private var pictureInPicture = false
    private var inBackground = false

    /// 这一集已经定了不插（原因在 status）
    private var decided = false
    private var status = L("等待片源", "hud")
    private var header = ""
    private var formatsLine = ""
    private var lastLogged = ""

    func install(in container: UIView) {
        root.frame = container.bounds
        root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(root)
        legibleRelay.onText = { [weak self] text in self?.root.setSubtitle(text) }
        root.onLayout = { [weak self] in self?.layoutMotion() }
        InterpolationMemory.watchClose()
    }

    /// 播放器弹出来（含画中画还原）：开始看片源
    func activate() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(timeInterval: 0.25, target: ticker, selector: #selector(InterpolationTicker.refreshTick),
                                     userInfo: nil, repeats: true)
        let nc = NotificationCenter.default
        appObservers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.inBackground = true
                    self?.refresh()
                }
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.inBackground = false
                    self?.engine?.reset()
                    self?.refresh()
                }
            },
        ]
        refresh()
    }

    /// 播放器收起：全部停掉（再弹出来时 activate 重新开始）
    func shutdown() {
        tearDown()
        timer?.invalidate()
        timer = nil
        for o in appObservers { NotificationCenter.default.removeObserver(o) }
        appObservers = []
        if let itemObserver { NotificationCenter.default.removeObserver(itemObserver) }
        itemObserver = nil
        item = nil
        decided = false
        pictureInPicture = false
        inBackground = false
        playingSince = nil
        MotionGPU.shared?.drain()
    }

    /// 点了播放 / 换了一集：先按文件名判断（「杜比视界」「HDR」）；服务器的 info.json 晚一点来
    func prepare(name: String) {
        titleName = name
        let specs = FileName.specs(name)
        nameSaysDolby = specs.contains { $0.hasPrefix("杜比视界") }
        nameSaysHDR = specs.contains { $0.hasPrefix("HDR") }
        sourceInfo = nil
    }

    func setInfo(_ info: HLSVideoInfo?) {
        sourceInfo = info
    }

    /// 半折时画面在面板那一层：这里停下
    func setSuspended(_ on: Bool) {
        suspended = on
        refresh()
    }

    func setPictureInPicture(_ on: Bool) {
        pictureInPicture = on
        refresh()
    }

    // MARK: 节拍

    fileprivate func displayTick() {
        engine?.pump()
        let g = gravity()
        if root.video.displayLayer.videoGravity != g { root.video.displayLayer.videoGravity = g }
    }

    fileprivate func refresh() {
        let mode = FrameInterpolation.mode
        let current = player()?.currentItem
        if current !== item { switchItem(to: current) }
        if player()?.timeControlStatus == .playing {
            if playingSince == nil { playingSince = CACurrentMediaTime() }
        } else {
            playingSince = nil
        }

        if mode == .off {
            if engine != nil || motion != nil { tearDown() }
            decided = false
            status = L("已关闭")
            updateHUD()
            return
        }
        // 设置里换了管线：停掉另一路，重新判断
        if (mode == .motion && engine != nil) || (mode == .system && motion != nil) {
            tearDown()
            decided = false
        }
        // 自研那一路的两个开关变了：重新来
        if mode == .motion, motionNeural != FrameInterpolation.neural || motionHDR != FrameInterpolation.hdr {
            motionNeural = FrameInterpolation.neural
            motionHDR = FrameInterpolation.hdr
            if motion != nil { tearDown() }
            decided = false
        }

        let block = blockReason()
        if let engine {
            let blocked = block != nil
            if running, blocked != engineBlocked {
                engineBlocked = blocked
                engine.setPaused(blocked)
                // 停下时取帧的输出也摘掉（播放器不用再给它出帧）；接着插时再挂回去
                setSystemOutput(!blocked)
                setLegible(!blocked)
                // 停下时显示层清空了（下面就是系统画面）：藏着的标记一并收回
                if blocked, staleHidden { showAgain(root.video) }
            }
            if running, !staleHidden { status = block.map { L("暂停（\($0)）") } ?? L("插帧中") }
            // 放弃了（拆掉了）就不再要快照
            let gaveUp = running && !blocked && (guardStaleSystem(engine) || checkDrops())
            if !gaveUp {
                engine.snapshot { snap in
                    Task { @MainActor [weak self] in self?.received(snap, from: engine) }
                }
            }
        } else if let motion {
            if let block {
                // 自研那一路停下就整个拆掉（显示层一起），能接着放时重新来
                tearDown()
                decided = false
                status = L("暂停（\(block)）")
            } else if !motionShown, let since = playingSince, CACurrentMediaTime() - max(since, motionStarted) > 6 {
                // 一直在播，却一直没有一帧上屏（显示层没转起来）：这一部不插了，画面一直是系统播放器的
                giveUp(L("显示层没有启动，原样播放"))
            } else {
                layoutMotion()
                let routes = FrameInterpolation.diagnostics == .routes
                if routes != motionRoutes {
                    motionRoutes = routes
                    motion.setShowRoutes(routes)
                }
                if !guardStaleMotion(motion), !checkDrops() {
                    motion.snapshot { snap in
                        Task { @MainActor [weak self] in self?.received(snap, from: motion) }
                    }
                }
            }
        } else if !decided {
            if let why = InterpolationMemory.verdicts[stickyKey] {
                // 这一部已经放弃过（自动恢复换了 item、过热或暂停后又能插了）：不重新开
                verdict(why)
            } else if let block {
                status = L("暂停（\(block)）")
            } else if mode == .motion {
                decideMotion()
            } else {
                decideSystem()
            }
        }
        root.videoSize = item?.presentationSize ?? .zero
        updateHUD()
    }

    /// 现在不该插帧的原因（没有：nil）
    private func blockReason() -> String? {
        if suspended { return L("半折") }
        if pictureInPicture { return L("画中画") }
        if inBackground { return L("后台") }
        let p = player()
        if p?.isExternalPlaybackActive == true { return L("投屏") }
        let rate = p?.rate ?? 0
        if rate != 0, abs(rate - 1) > 0.01 { return L("倍速") }
        let thermal = ProcessInfo.processInfo.thermalState
        let now = CACurrentMediaTime()
        if thermal == .serious || thermal == .critical {
            InterpolationMemory.lastHot = now
            return L("设备过热")
        }
        // 过热停下以后，要凉够一分钟（.fair 及以下）才重新开：不在过热线上来回开关、来回给 item 挂输出
        if let hot = InterpolationMemory.lastHot {
            if now - hot < 60 { return L("设备降温中") }
            InterpolationMemory.lastHot = nil
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return L("低电量模式") }
        return nil
    }

    private func received(_ snap: InterpolationEngine.Snapshot, from e: InterpolationEngine) {
        guard e === engine else { return }
        snapshot = snap
        if let failure = snap.failure {
            giveUp(failure)
            return
        }
        if snap.stalls > systemStallsSeen {
            systemStallsSeen = snap.stalls
            _ = noteStall("系统插帧送不出帧", merge: true)
        }
    }

    private func received(_ snap: MotionEngine.Snapshot, from e: MotionEngine) {
        guard e === motion else { return }
        motionSnapshot = snap
        if let failure = snap.failure {
            giveUp(failure)
            return
        }
        if snap.stalls > motionStallsSeen {
            motionStallsSeen = snap.stalls
            if noteStall("自研取不到画面", merge: true) { return }
        }
        if snap.presented > 0, !staleHidden { status = L("插帧中") }
    }

    // MARK: 不停在一帧上、放弃要算数

    /// 「这一部」的记法：模式 + 片名（换了模式算重新试）
    private var stickyKey: String { FrameInterpolation.mode.rawValue + "|" + itemKey }

    private static func titleKey(name: String, item: AVPlayerItem?) -> String {
        if !name.isEmpty { return name }
        // 没有片名：地址的路径（主机、端口、查询都不要——自动恢复会换线路）
        return (item?.asset as? AVURLAsset)?.url.path ?? ""
    }

    /// 这一部不插了：拆掉、记住（换 item、过热、暂停再接都不重新开；关掉播放器时忘掉）
    private func giveUp(_ why: String) {
        tearDown()
        if InterpolationMemory.verdicts.count >= 64 { InterpolationMemory.verdicts.removeAll() }
        InterpolationMemory.verdicts[stickyKey] = why
        verdict(why)
    }

    /// 记一回卡住。merge：和前一次相隔不到 2 秒的算同一回（引擎在一次长卡里会接连报）。
    /// 30 秒里三回：这一部不插了。返回 true 表示已经放弃（拆掉了）
    private func noteStall(_ what: String, merge: Bool) -> Bool {
        let now = CACurrentMediaTime()
        let same = now - lastStallEvent < 2
        lastStallEvent = now
        if merge, same { return false }
        stallEpisodes.append(now)
        stallEpisodes.removeAll { now - $0 > 30 }
        ilog("stall: \(what) (\(stallEpisodes.count) in 30 s)")
        guard stallEpisodes.count >= 3 else { return false }
        giveUp(L("30 秒里卡了 \(stallEpisodes.count) 回，这一部改回原样播放"))
        return true
    }

    private func hideStale(_ view: UIView, _ what: String) -> Bool {
        view.isHidden = true
        staleHidden = true
        hiddenAt = CACurrentMediaTime()
        freshStreak = 0
        staleHides += 1
        status = L("画面停住了，先露出系统画面")
        return noteStall(what, merge: false)
    }

    private func showAgain(_ view: UIView) {
        view.isHidden = false
        staleHidden = false
        freshStreak = 0
        shownSince = CACurrentMediaTime()
    }

    /// 自研那一层不能停在一帧上（下面的系统画面一直是活的）。播着、约 0.35 秒没有新画面上屏 → 先藏起来；
    /// 藏着时又在连着画新画面（连着两次检查都看到）→ 露出来。这个计时器在主线程上，渲染线程卡住时照样跑。
    /// 返回 true 表示已经放弃（拆掉了）
    private func guardStaleMotion(_ e: MotionEngine) -> Bool {
        guard motionShown, let view = root.metal else { return false }
        let now = CACurrentMediaTime()
        let beat = e.heartbeat
        if !staleHidden {
            hiddenDraws = beat.draws
            guard let since = playingSince else { return false }
            // 上屏时刻一直报不上来（presentedTime 是 0）就按画的时刻算
            let last = beat.presented > 0 ? beat.presented : beat.drawn
            guard now - max(last, since, shownSince) > 0.35, now - jumpedAt > 1 else { return false }
            ilog("motion stale: \(Int((now - last) * 1000)) ms without a new frame, showing the system picture")
            return hideStale(view, "自研画面停住")
        }
        let newDraws = beat.draws - hiddenDraws
        hiddenDraws = beat.draws
        if beat.drawn > hiddenAt, now - beat.drawn < 0.15, newDraws >= 2 {
            freshStreak += 1
        } else {
            freshStreak = 0
        }
        if freshStreak >= 2 {
            showAgain(view)
            status = L("插帧中")
        } else if playingSince != nil, now - hiddenAt > 1, now - beat.step > 0.5 {
            // 藏起来以后刷新回调也不来了（藏着的层可能就不要画面了）：露出来试一下；还是接不上会再藏、再记一回
            showAgain(view)
        }
        return false
    }

    /// 系统插帧那一层也一样：时基走过了显示层里最后一帧约 0.35 秒（送晚了）→ 先藏起来；又送到前头了 → 露出来。
    /// 返回 true 表示已经放弃（拆掉了）
    private func guardStaleSystem(_ e: InterpolationEngine) -> Bool {
        guard let timebase = item?.timebase else { return false }
        let time = CMTimebaseGetTime(timebase)
        guard time.isNumeric else { return false }
        let now = time.seconds
        let edge = e.queuedUntil()
        if !staleHidden {
            let host = CACurrentMediaTime()
            guard let since = playingSince, host - max(since, shownSince) > 0.35, host - jumpedAt > 1,
                  let edge, now - edge > 0.35 else { return false }
            ilog("system stale: \(Int((now - edge) * 1000)) ms behind, showing the system picture")
            return hideStale(root.video, "系统插帧送晚了")
        }
        if let edge, edge > now {
            showAgain(root.video)
            status = L("插帧中")
        }
        return false
    }

    /// 解码吃紧（播放器自己在丢帧：访问日志的 numberOfDroppedVideoFrames）：插帧开着时约 5 秒涨了 24 帧以上，
    /// 这一部不插了（取帧、画面都在跟解码抢）。每秒最多看一次。返回 true 表示已经放弃（拆掉了）
    private func checkDrops() -> Bool {
        let now = CACurrentMediaTime()
        guard now - lastDropCheck >= 1 else { return false }
        lastDropCheck = now
        guard let item, let events = item.accessLog()?.events, let ev = events.last else { return false }
        let n = ev.numberOfDroppedVideoFrames
        guard n >= 0 else { return false }
        // 换了一段日志（换线路、换码率）、数字往回走了、没在播、刚拖动过、刚挂上取帧输出：从这里重新量
        if events.count != dropEvent || (dropSamples.last.map { n < $0.n } ?? false)
            || playingSince == nil || now - jumpedAt < 2 || now - outputAddedAt < 2 {
            dropEvent = events.count
            dropSamples = []
        }
        dropSamples.append((t: now, n: n))
        dropSamples.removeAll { now - $0.t > 5.5 }
        dropRecent = n - (dropSamples.first?.n ?? n)
        guard dropRecent >= 24 else { return false }
        ilog("dropped \(dropRecent) video frames in ~5 s while interpolating, thermal \(ProcessInfo.processInfo.thermalState.rawValue)")
        giveUp(L("播放器在丢帧（约 5 秒 \(dropRecent) 帧），这一部改回原样播放"))
        return true
    }

    /// 系统插帧那一路的取帧输出：停下时摘掉，接着插时挂回去
    private func setSystemOutput(_ on: Bool) {
        guard let output, let item else { return }
        let attached = item.outputs.contains { $0 === output }
        if on, !attached {
            item.add(output)
            outputAddedAt = CACurrentMediaTime()
        } else if !on, attached {
            item.remove(output)
        }
    }

    private func switchItem(to current: AVPlayerItem?) {
        tearDown()
        if let itemObserver { NotificationCenter.default.removeObserver(itemObserver) }
        itemObserver = nil
        item = current
        // 换成别的一部才从头数卡了几回；自动恢复换的 item 还是同一部
        let key = Self.titleKey(name: titleName, item: current)
        if key != itemKey {
            itemKey = key
            stallEpisodes = []
            lastStallEvent = -1000
            staleHides = 0
        }
        decided = false
        status = L("等待片源", "hud")
        header = ""
        formatsLine = ""
        if let current {
            itemObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: current,
                                                                  queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.engine?.reset()
                    self?.motion?.reset()
                    self?.jumpedAt = CACurrentMediaTime()
                }
            }
        }
    }

    // MARK: 这一集插不插（自研）

    private func decideMotion() {
        guard let item, item.status == .readyToPlay else { status = L("等待片源", "hud"); return }
        guard let gpu = MotionGPU.shared else { verdict(L("这台设备不支持自研插帧")); return }
        let formats = Self.videoFormats(item)
        guard !formats.isEmpty else { status = L("等待视频格式"); return }
        if nameSaysDolby || sourceInfo?.dvProfile != nil || formats.contains(where: Self.isDolbyVision) {
            verdict(L("杜比视界：原样播放"))
            return
        }
        let hdr = nameSaysHDR || Self.infoSaysHDR(sourceInfo) || formats.contains(where: Self.isHDRFormat)
        if hdr, !FrameInterpolation.hdr { verdict(L("HDR：原样播放（设置里有实验项）")); return }
        let hlg = formats.contains { Self.transfer(of: $0) == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) }
            || (sourceInfo?.range ?? "").uppercased() == "HLG"

        let size = item.presentationSize
        var w = Int(size.width.rounded()), h = Int(size.height.rounded())
        guard w > 0, h > 0 else { status = L("等待画面尺寸"); return }
        w -= w % 2
        h -= h % 2
        guard w >= 320, h >= 180, max(w, h) <= 4096, min(w, h) <= 2304 else {
            verdict(L("\(w)×\(h)：不在自研插帧支持的尺寸里"))
            return
        }
        let rate = displayRate()
        let fps = Double(Self.videoTrack(item)?.nominalFrameRate ?? 0)
        if fps > 0, fps * 1.5 > Double(rate) {
            verdict(L("片源 \(FrameInterpolation.rate(fps)) fps、屏幕 \(rate) Hz：无需插帧"))
            return
        }

        // 神经关键帧：系统低延迟插帧，只算正中间那一帧；片源超过它的尺寸上限、格式对不上就不用
        var format: OSType = hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var neural: VTLowLatencyFrameInterpolationConfiguration?
        var neuralNote = L("这台设备不支持")
        if !FrameInterpolation.neural {
            neuralNote = L("设置里关了")
        } else if VTLowLatencyFrameInterpolationConfiguration.isSupported {
            if max(w, h) > FrameInterpolation.maxLongSide || w * h > FrameInterpolation.maxPixels {
                neuralNote = L("片源超过 1080p")
            } else if let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h,
                                                                               numberOfInterpolatedFrames: 1) {
                let supported = config.supportedPixelFormats
                let wanted: [OSType] = hdr
                    ? [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]
                    : [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                if let f = wanted.first(where: { supported.contains($0) }) {
                    format = f
                    neural = config
                    neuralNote = L("可用")
                } else {
                    neuralNote = L("格式对不上（\(supported.map(FrameInterpolation.fourCC).joined(separator: " "))）")
                }
            } else {
                neuralNote = L("系统不接受 \(w)×\(h)")
            }
        }

        var attrs: [String: any Sendable] = [:]
        if let neural {
            for (k, v) in neural.sourcePixelBufferAttributes { attrs[k] = v }
        }
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        attrs[kCVPixelBufferWidthKey as String] = w
        attrs[kCVPixelBufferHeightKey as String] = h
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        if attrs[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: any Sendable]()
        }
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        out.suppressesPlayerRendering = false
        item.add(out)
        outputAddedAt = CACurrentMediaTime()
        motionOutput = out

        let view = root.makeMetal()
        let layer = view.metalLayer
        layer.device = gpu.device
        layer.pixelFormat = hdr ? .bgr10a2Unorm : .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.maximumDrawableCount = 3
        if hdr {
            layer.colorspace = CGColorSpace(name: hlg ? CGColorSpace.itur_2100_HLG : CGColorSpace.itur_2100_PQ)
            layer.wantsExtendedDynamicRangeContent = true
            if CAEDRMetadata.isAvailable {
                layer.edrMetadata = hlg ? CAEDRMetadata.hlg : Self.hdr10Metadata(formats)
            }
        } else {
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        }

        let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let source = MotionEngine.Source(width: w, height: h, format: format, tenBit: hdr, fullRange: fullRange, hdr: hdr,
                                         fps: fps, displayRate: rate)
        let e = MotionEngine(gpu: gpu, output: out, layer: layer, source: source, neural: neural)
        e.onFirstPresent = { [weak self, weak e] in
            Task { @MainActor [weak self, weak e] in
                if let e { self?.firstPresent(e) }
            }
        }
        motion = e
        motionSize = CGSize(width: w, height: h)
        motionSnapshot = nil
        motionShown = false
        motionStarted = CACurrentMediaTime()
        motionStallsSeen = 0
        motionRoutes = FrameInterpolation.diagnostics == .routes
        motionCrop = SIMD4(1, 1, 0, 0)
        layoutMotion(force: true)
        e.setShowRoutes(motionRoutes)
        header = L("\(w)×\(h) · \(FrameInterpolation.fourCC(format))\(hdr ? (hlg ? " HLG" : " PQ") : "") · 屏幕 \(rate) Hz")
        formatsLine = L("神经关键帧：\(neuralNote)")
        status = L("正在启动")
        ilog("motion start \(w)x\(h) \(FrameInterpolation.fourCC(format)) source \(FrameInterpolation.rate(fps)) fps, display \(rate) Hz, neural \(neural != nil)")
        e.start()
    }

    /// 自研那一路的第一帧上屏了：这一层从此盖住系统画面，字幕改由这里画
    private func firstPresent(_ e: MotionEngine) {
        guard e === motion, !motionShown else { return }
        motionShown = true
        shownSince = CACurrentMediaTime()
        root.metal?.metalLayer.isOpaque = true
        setLegible(true)
        status = L("插帧中")
    }

    /// 显示层的位置、像素尺寸和裁切跟着系统播放器的画面走（按比例放进去 / 双击放大铺满）
    private func layoutMotion(force: Bool = false) {
        guard let motion, let view = root.metal, motionSize.width > 0, motionSize.height > 0 else { return }
        let bounds = root.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }
        var frame = bounds
        var crop = SIMD4<Float>(1, 1, 0, 0)
        let videoAspect = motionSize.width / motionSize.height
        let boundsAspect = bounds.width / bounds.height
        let g = gravity()
        if g == .resizeAspectFill {
            if videoAspect > boundsAspect {
                let sx = Float(boundsAspect / videoAspect)
                crop = SIMD4(sx, 1, (1 - sx) / 2, 0)
            } else {
                let sy = Float(videoAspect / boundsAspect)
                crop = SIMD4(1, sy, 0, (1 - sy) / 2)
            }
        } else if g != .resize {
            frame = AVMakeRect(aspectRatio: motionSize, insideRect: bounds)
        }
        if view.frame != frame { view.frame = frame }
        let scale = root.window?.windowScene?.screen.nativeScale ?? root.contentScaleFactor
        let pixels = CGSize(width: max(2, (frame.width * scale).rounded()), height: max(2, (frame.height * scale).rounded()))
        let layer = view.metalLayer
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != pixels { layer.drawableSize = pixels }
        if force || crop != motionCrop {
            motionCrop = crop
            motion.setCrop(crop)
        }
    }

    /// HDR10 的母版信息（片源带着就用，没有按 1000 尼特）
    private static func hdr10Metadata(_ formats: [CMFormatDescription]) -> CAEDRMetadata {
        for fd in formats {
            let display = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data
            let content = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data
            if display != nil || content != nil {
                return CAEDRMetadata.hdr10(displayInfo: display, contentInfo: content, opticalOutputScale: 10000)
            }
        }
        return CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 10000)
    }

    // MARK: 这一集插不插（仅系统插帧）

    private func decideSystem() {
        guard let item, item.status == .readyToPlay else { status = L("等待片源", "hud"); return }
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else { verdict(L("这台设备不支持系统插帧")); return }
        if nameSaysHDR || nameSaysDolby || Self.infoSaysHDR(sourceInfo) { verdict(L("HDR / 杜比视界：原样播放")); return }
        let formats = Self.videoFormats(item)
        guard !formats.isEmpty else { status = L("等待视频格式"); return }
        if formats.contains(where: Self.isHDRFormat) { verdict(L("HDR / 杜比视界：原样播放")); return }

        let size = item.presentationSize
        var w = Int(size.width.rounded()), h = Int(size.height.rounded())
        guard w > 0, h > 0 else { status = L("等待画面尺寸"); return }
        w -= w % 2
        h -= h % 2
        guard max(w, h) <= FrameInterpolation.maxLongSide, w * h <= FrameInterpolation.maxPixels else {
            verdict(L("\(w)×\(h) 超过 1080p：原样播放"))
            return
        }
        // 上限查询 iOS 27 起才有；iOS 26 上超出范围时下面建配置会失败
        if #available(iOS 27.0, *),
           let md = VTLowLatencyFrameInterpolationConfiguration.maximumDimension(forSpatialScaleFactor: 1),
           let mp = VTLowLatencyFrameInterpolationConfiguration.maximumPixelCount(forSpatialScaleFactor: 1),
           max(w, h) > md || w * h > mp {
            verdict(L("超出系统插帧上限：\(w)×\(h)"))
            return
        }
        let rate = displayRate()
        let fps = Double(Self.videoTrack(item)?.nominalFrameRate ?? 0)
        if fps > 0, fps * 1.5 > Double(rate) {
            verdict(L("片源 \(FrameInterpolation.rate(fps)) fps、屏幕 \(rate) Hz：无需插帧"))
            return
        }
        guard let timebase = item.timebase else { status = L("等待时基"); return }
        guard let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h,
                                                                       numberOfInterpolatedFrames: FrameInterpolation.depth) else {
            verdict(L("系统插帧不接受 \(w)×\(h)"))
            return
        }
        let supported = config.supportedPixelFormats
        let preferred: [OSType] = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        guard let format = preferred.first(where: { supported.contains($0) }) ?? supported.first else {
            verdict(L("系统插帧没有可用的像素格式"))
            return
        }
        formatsLine = L("可用格式 \(supported.map(FrameInterpolation.fourCC).joined(separator: " "))")

        var attrs: [String: any Sendable] = [:]
        for (k, v) in config.sourcePixelBufferAttributes { attrs[k] = v }
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        attrs[kCVPixelBufferWidthKey as String] = w
        attrs[kCVPixelBufferHeightKey as String] = h
        if attrs[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: any Sendable]()
        }
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        out.suppressesPlayerRendering = false
        item.add(out)
        outputAddedAt = CACurrentMediaTime()
        output = out

        let layer = root.video.displayLayer
        layer.controlTimebase = timebase
        let e = InterpolationEngine(output: out, renderer: layer.sampleBufferRenderer, configuration: config,
                                    width: w, height: h, format: format, displayRate: rate, sourceFPS: fps)
        engine = e
        running = false
        engineBlocked = false
        snapshot = nil
        systemStallsSeen = 0
        header = L("\(w)×\(h) · \(FrameInterpolation.fourCC(format)) · 屏幕 \(rate) Hz")
        status = L("正在载入插帧模型")
        ilog("start \(w)x\(h) \(FrameInterpolation.fourCC(format)) source \(FrameInterpolation.rate(fps)) fps, display \(rate) Hz; \(formatsLine)")
        e.start { error in
            Task { @MainActor [weak self] in self?.started(e, error: error) }
        }
    }

    private func started(_ e: InterpolationEngine, error: String?) {
        guard e === engine else { return }
        if let error {
            giveUp(error)
            return
        }
        running = true
        status = L("插帧中")
        setLegible(true)
        startLink(rate: displayRate())
        refresh()
    }

    private func verdict(_ why: String) {
        decided = true
        status = why
        if why != lastLogged {
            lastLogged = why
            ilog(why)
        }
    }

    private func tearDown() {
        link?.invalidate()
        link = nil
        if let engine {
            engine.stop()
            root.video.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
        engine = nil
        running = false
        engineBlocked = false
        if let output, let item, item.outputs.contains(where: { $0 === output }) { item.remove(output) }
        output = nil
        snapshot = nil

        motion?.stop()
        motion = nil
        if let motionOutput, let item, item.outputs.contains(where: { $0 === motionOutput }) { item.remove(motionOutput) }
        motionOutput = nil
        motionSnapshot = nil
        motionShown = false
        root.removeMetal()

        // 藏着的标记收回（系统插帧的显示层是常驻的，上面已经清空；自研的显示层整张拆掉了）
        if root.video.isHidden { root.video.isHidden = false }
        staleHidden = false
        freshStreak = 0
        shownSince = 0
        motionStallsSeen = 0
        systemStallsSeen = 0
        dropSamples = []
        dropEvent = -1
        dropRecent = 0

        setLegible(false)
    }

    private func setLegible(_ on: Bool) {
        if on, legible == nil, let item {
            let l = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
            l.suppressesPlayerRendering = true
            l.setDelegate(legibleRelay, queue: .main)
            item.add(l)
            legible = l
        } else if !on, let l = legible {
            if let item, item.outputs.contains(where: { $0 === l }) { item.remove(l) }
            legible = nil
            root.setSubtitle(nil)
        }
    }

    private func startLink(rate: Int) {
        link?.invalidate()
        let l = CADisplayLink(target: ticker, selector: #selector(InterpolationTicker.displayTick))
        let r = Float(rate)
        l.preferredFrameRateRange = CAFrameRateRange(minimum: r, maximum: r, preferred: r)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func displayRate() -> Int {
        let r = root.window?.windowScene?.screen.maximumFramesPerSecond ?? 60
        return r > 0 ? r : 60
    }

    // MARK: 诊断小字

    private func updateHUD() {
        guard FrameInterpolation.diagnostics != .off, FrameInterpolation.mode != .off else {
            if !root.hudBox.isHidden { root.hudBox.isHidden = true }
            return
        }
        let motionMode = FrameInterpolation.mode == .motion
        var lines = ["\(motionMode ? L("Cuven 插帧") : L("系统插帧")) · \(status)"]
        if !header.isEmpty { lines.append(header) }
        if motionMode {
            if !formatsLine.isEmpty { lines.append(formatsLine) }
            if let s = motionSnapshot, motion != nil {
                lines.append(L("片源 \(FrameInterpolation.rate((s.sourceFPS * 100).rounded() / 100)) → 上屏 \(Int(s.drawFPS.rounded())) fps · 插帧占 \(Int((s.interpolatedShare * 100).rounded()))%"))
                lines.append(String(format: L("前瞻 %.0f ms · 延后 %.0f ms"), s.lookaheadMs, s.delayMs))
                lines.append(String(format: L("估运动 %.1f ms · 出画面 %.1f ms"), s.analysisMs, s.drawMs))
                lines.append(L("可信 \(Int((s.trusted * 100).rounded()))% · 切镜 \(s.cuts) · 没赶上 \(s.misses) · 重接 \(s.stalls)"))
                lines.append(L("节拍 \(s.cadence.isEmpty ? "—" : s.cadence) · 并掉重复帧 \(s.merged) · 太乱不插 \(s.chaos)"))
                let sincePresent = s.lastPresentHost > 0 ? (CACurrentMediaTime() - s.lastPresentHost) * 1000 : 0
                lines.append(String(format: L("晚上屏 %.0f 次/秒 · 上次上屏 %.0f ms 前"), s.latePresents, sincePresent))
                lines.append(String(format: L("神经关键帧 %@ · 用上 %.0f%% · %.1f ms"), s.neuralState, s.neuralShare * 100, s.neuralMs))
            }
        } else {
            let llfi = VTLowLatencyFrameInterpolationConfiguration.self
            if llfi.isSupported {
                if #available(iOS 27.0, *) {
                    let md = llfi.maximumDimension(forSpatialScaleFactor: 1).map { String($0) } ?? "?"
                    let mp = llfi.maximumPixelCount(forSpatialScaleFactor: 1).map { String($0) } ?? "?"
                    lines.append(L("系统上限 最长边 \(md) · 最多 \(mp) 像素"))
                } else {
                    lines.append(L("系统上限：iOS 27 起才能查询"))
                }
            } else {
                lines.append(L("低延迟插帧：不支持"))
            }
            lines.append(L("全质量帧率转换：\(VTFrameRateConversionConfiguration.isSupported ? L("支持") : L("不支持"))"))
            if !formatsLine.isEmpty { lines.append(formatsLine) }
            if let s = snapshot, running {
                lines.append(L("片源 \(FrameInterpolation.rate(s.sourceFPS)) → 输出 \(Int(s.outputFPS.rounded())) fps · 每秒插 \(Int(s.interpolatedPerSecond.rounded())) 帧"))
                lines.append(String(format: L("每次 %.1f ms · 延后 %ld ms"), s.callMs, Int(s.delayMs.rounded())))
                lines.append(L("迟到 \(s.late) · 切镜 \(s.cuts) · 出错 \(s.errors) · 重接 \(s.stalls)"))
            }
        }
        if staleHides > 0 || !stallEpisodes.isEmpty || dropRecent > 0 {
            let now = CACurrentMediaTime()
            let recent = stallEpisodes.filter { now - $0 <= 30 }.count
            lines.append(L("停住让开 \(staleHides) 次 · 30 秒内卡 \(recent) 回 · 播放器丢帧 \(dropRecent)/5 秒"))
        }
        let text = lines.joined(separator: "\n")
        if root.hud.text != text {
            root.hud.text = text
            root.setNeedsLayout()
        }
        root.hudBox.isHidden = false
    }

    // MARK: 片源格式

    private static func infoSaysHDR(_ info: HLSVideoInfo?) -> Bool {
        guard let info else { return false }
        let range = (info.range ?? "").uppercased()
        return info.dvProfile != nil || range == "PQ" || range == "HLG" || range.contains("HDR")
    }

    private static func videoTrack(_ item: AVPlayerItem) -> AVAssetTrack? {
        item.tracks.compactMap(\.assetTrack).first { $0.mediaType == .video }
    }

    /// 播放器轨道上的格式（同步的旧接口：播放器的轨道已经载好了）
    private static func videoFormats(_ item: AVPlayerItem) -> [CMFormatDescription] {
        item.tracks.compactMap(\.assetTrack)
            .filter { $0.mediaType == .video }
            .flatMap { $0.formatDescriptions.map { $0 as! CMFormatDescription } }
    }

    private static func transfer(of fd: CMFormatDescription) -> String? {
        CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    }

    private static func isDolbyVision(_ fd: CMFormatDescription) -> Bool {
        let dolbyVision: Set<FourCharCode> = [0x6476_6831, 0x6476_6865, 0x6476_6131, 0x6476_6176]   // dvh1 dvhe dva1 dvav
        return dolbyVision.contains(CMFormatDescriptionGetMediaSubType(fd))
    }

    /// PQ / HLG 传递函数，或杜比视界的编码类型
    private static func isHDRFormat(_ fd: CMFormatDescription) -> Bool {
        if isDolbyVision(fd) { return true }
        guard let t = transfer(of: fd) else { return false }
        return t == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || t == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
    }
}
