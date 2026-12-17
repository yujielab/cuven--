import AVFoundation
import UIKit
import Vision

// MARK: - 视差观影的人像抠图（画面破框、跟着视线对焦用）
//
// 用户要求 2026-12-17「移除深度分层模式，其他全部实现」；用户提醒「破框之前会闪烁和抖动」（以前 Lite 的破框）。
// 这一路只出一张「人在哪」的小图（0 背景 … 255 人），画面那一层（ParallaxPlayer.swift）拿它让窗框的暗边、边上的模糊、
// 玻璃反光在人那里让开（破框），或者只虚没在看的那一层（对焦）。不画人、不盖东西：人本来就在画面里显示着，抠图有点误差，
// 也只是边上那一窄条清楚一点或糊一点。
// · 帧：AVPlayerItemVideoOutput 挂在当前这一集上；显示链每一帧按「这一帧上屏的时刻」取正在显示的那一帧，不往前取、不插值、
//   不借别的帧（以前 Lite 的通用主体一路跟不上帧率、靠前后两张平移凑，抖主要来自那里）；
// · 抠图：Vision 的人像分割（VNGeneratePersonSegmentationRequest，balanced：为实时视频调的）；序列处理器前后帧连着看，边更稳。
//   只用人像，不用「抠出主体」；
// · 稳：缩成小图（160 宽；iPad Pro 256 宽，更精细），和上一张按变化大小混（边上来回闪的那几格多留上一张，人真的动了照用新的），
//   再糊一圈；切镜头（整幅亮度一下变了很多）、拖进度条、换了分辨率时不混上一张，序列处理器也重来；
// · 省：一次只算一张（还在算就跳过这一帧）；设备热了（serious）或低电量模式时隔一帧算、一秒最多 12 次，critical 停；
//   连着出错 30 次这一集就不算了；
// · 只碰 SDR 的片子：HDR、杜比视界的片子挂上取帧输出会改变屏上的画面（倒影弥散光那边在真机上见过：杜比视界过曝、发绿发紫），
//   所以和倒影弥散光一样，认出是 SDR 才挂（播放器那边的提示、HLS 各档的 VIDEO-RANGE、轨道格式），HDR、杜比视界、认不出的都不挂，
//   那时破框、对焦不出，画面照原样。

/// 人像抠图：挂在播放器上，显示链每一帧调 tick，新的一张从 onMask 交回主线程
@MainActor
final class ParallaxMatte {
    /// 一张抠图（行从上到下）
    struct Mask: Sendable {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        /// 人占画面多少（0…1）
        let coverage: Double
        /// 和上一张之间切了镜头（或拖了进度条、换了分辨率）
        let cut: Bool
    }

    var onMask: ((Mask) -> Void)?
    /// 播放器那边说这部是杜比视界 / HDR（片源信息、文件名；ParallaxPlayerHost 打开视差时给）
    static var sourceHint: (() -> Bool)?
    private weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var itemObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private let worker: ParallaxMatteWorker
    /// 每换一集加 1：上一集还在算的那张不要
    private var generation = 0
    private var busy = false
    private var lastPTS = -1.0
    private var lastRun: CFTimeInterval = 0
    private var skipNext = false

    /// fine：iPad Pro（M 系列芯片的 iPad）上抠图分辨率更高
    init(fine: Bool) {
        worker = ParallaxMatteWorker(side: fine ? 256 : 160)
    }

    /// 接上播放器（换集、自动恢复换了 item 都跟着走）
    func attach(_ p: AVPlayer?) {
        guard p !== player || itemObservation == nil else { return }
        player = p
        itemObservation?.invalidate()
        itemObservation = p?.observe(\.currentItem, options: [.initial, .new]) { [weak self] pl, _ in
            let it = pl.currentItem
            Task { @MainActor [weak self] in self?.use(it) }
        }
        if p == nil { use(nil) }
    }

    func detach() {
        itemObservation?.invalidate()
        itemObservation = nil
        use(nil)
        player = nil
        onMask = nil
    }

    private func use(_ it: AVPlayerItem?) {
        if it === item, output != nil { return }
        if let out = output, let old = item, old.outputs.contains(where: { $0 === out }) { old.remove(out) }
        output = nil
        statusObservation?.invalidate()
        statusObservation = nil
        item = it
        generation += 1
        busy = false
        lastPTS = -1
        worker.reset()
        guard let it else { return }
        if it.status == .readyToPlay {
            addOutputIfSDR(it)
        } else {
            statusObservation = it.observe(\.status, options: [.new]) { [weak self] i, _ in
                guard i.status == .readyToPlay else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.item === i, self.output == nil else { return }
                    self.addOutputIfSDR(i)
                }
            }
        }
    }

    /// 认出是 SDR 才挂取帧输出（HDR、杜比视界、认不出的不挂：挂了会改变屏上的画面）
    private func addOutputIfSDR(_ it: AVPlayerItem) {
        let gen = generation
        Task { @MainActor in
            let sdr = await Self.isSDR(it)
            guard sdr, gen == self.generation, self.item === it, self.output == nil else { return }
            self.addOutput(to: it)
        }
    }

    /// 播放器那边说是杜比视界 / HDR 的、HLS 有一档不是 SDR 的、轨道格式写着 PQ / HLG / 杜比视界的都不是 SDR；
    /// 什么都认不出来也当不是（宁可不破框，不能把画面弄坏）
    private static func isSDR(_ it: AVPlayerItem) async -> Bool {
        if sourceHint?() == true { return false }
        if let asset = it.asset as? AVURLAsset, let variants = try? await asset.load(.variants), !variants.isEmpty {
            var seen = false
            for v in variants {
                guard let a = v.videoAttributes else { continue }
                seen = true
                if a.videoRange != .sdr { return false }
            }
            if seen { return true }
        }
        guard let track = try? await it.asset.loadTracks(withMediaType: .video).first,
              let formats = try? await track.load(.formatDescriptions), !formats.isEmpty else { return false }
        return !formats.contains { isDolbyVision($0) || isHDR($0) }
    }

    nonisolated private static func isDolbyVision(_ fd: CMFormatDescription) -> Bool {
        let dolbyVision: Set<FourCharCode> = [0x6476_6831, 0x6476_6865, 0x6476_6131, 0x6476_6176]   // dvh1 dvhe dva1 dvav
        return dolbyVision.contains(CMFormatDescriptionGetMediaSubType(fd))
    }

    /// PQ / HLG 传递函数
    nonisolated private static func isHDR(_ fd: CMFormatDescription) -> Bool {
        guard let t = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else {
            return false
        }
        return t == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || t == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
    }

    /// 8 位的 420 就够（只拿来认人）；只在 SDR 的片子上挂（addOutputIfSDR）
    private func addOutput(to it: AVPlayerItem) {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        it.add(out)
        output = out
    }

    /// 显示链的一帧：host 是这一帧上屏的时刻。有新的一帧、手上没在算的，就交给后台去抠
    func tick(host: CFTimeInterval) {
        guard let output, !busy else { return }
        let t = output.itemTime(forHostTime: host)
        guard t.isValid, output.hasNewPixelBuffer(forItemTime: t) else { return }
        var shown = CMTime.invalid
        guard let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: &shown) else { return }
        let info = ProcessInfo.processInfo
        let thermal = info.thermalState
        if thermal == .critical { return }
        let now = CACurrentMediaTime()
        if thermal == .serious || info.isLowPowerModeEnabled {
            skipNext.toggle()
            if skipNext || now - lastRun < 1.0 / 12 { return }
        } else if now - lastRun < 1.0 / 45 {
            return
        }
        lastRun = now
        let pts = shown.isValid && shown.seconds.isFinite ? shown.seconds : t.seconds
        // 往回跳、往前跳了一大截：拖过进度条
        let jumped = lastPTS >= 0 && (pts < lastPTS - 0.05 || pts > lastPTS + 1.5)
        lastPTS = pts
        busy = true
        let gen = generation
        worker.run(pb, reset: jumped) { mask in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finish(mask, generation: gen) }
            }
        }
    }

    /// 后台算完一张（主线程）：换过集的不要
    private func finish(_ mask: Mask?, generation gen: Int) {
        guard gen == generation else { return }
        busy = false
        if let mask { onMask?(mask) }
    }
}

/// 后台那一半：自己一条串行队列，状态只在队列上动
final class ParallaxMatteWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "us.cuven.parallax.matte", qos: .userInitiated)
    private let side: Int
    private let request: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        // balanced：为实时视频调的（fast 边太糊；accurate 给照片用，一帧要几十毫秒，跟不上就会错位）
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    /// 人像分割是「有状态」的请求（前后帧连着看，边更稳）：视频要用序列处理器；切镜头、换分辨率时换一个新的
    private var sequence = VNSequenceRequestHandler()
    private var previous: [Float]?
    private var previousLuma: [Float]?
    private var frameSize = (0, 0)
    private var failures = 0

    init(side: Int) {
        self.side = side
    }

    /// 换了一集：都从头来
    func reset() {
        queue.async {
            self.sequence = VNSequenceRequestHandler()
            self.previous = nil
            self.previousLuma = nil
            self.frameSize = (0, 0)
            self.failures = 0
        }
    }

    func run(_ frame: CVPixelBuffer, reset: Bool, done: @escaping @Sendable (ParallaxMatte.Mask?) -> Void) {
        queue.async { done(self.work(frame, reset: reset)) }
    }

    private func work(_ frame: CVPixelBuffer, reset: Bool) -> ParallaxMatte.Mask? {
        guard failures < 30 else { return nil }
        let fw = CVPixelBufferGetWidth(frame)
        let fh = CVPixelBufferGetHeight(frame)
        guard fw > 16, fh > 16 else { return nil }
        // 切镜头：整幅的亮度（16 × 9 格）平均差了 0.1 以上
        var cut = reset || frameSize != (fw, fh)
        let luma = Self.luma(frame)
        if let luma, let old = previousLuma, old.count == luma.count {
            var diff: Float = 0
            for i in 0..<luma.count { diff += abs(luma[i] - old[i]) }
            if diff / Float(luma.count) > 0.1 { cut = true }
        }
        previousLuma = luma
        frameSize = (fw, fh)
        if cut {
            sequence = VNSequenceRequestHandler()
            previous = nil
        }
        do {
            try sequence.perform([request], on: frame)
        } catch {
            failures += 1
            return nil
        }
        guard let mask = request.results?.first?.pixelBuffer else {
            failures += 1
            return nil
        }
        failures = 0
        // 缩成小图：宽 side，高按片子的比例（Vision 的抠图盖着整幅，尺寸可能和片子的比例不一样，按比例取）
        let w = side
        let h = max(9, Int((Double(side) * Double(fh) / Double(fw)).rounded()))
        guard var cur = Self.shrink(mask, w, h) else { return nil }
        // 和上一张混：差得少的地方（边上来回闪的那几格）多留上一张，差得多（人真的动了）照用新的
        if let prev = previous, prev.count == cur.count {
            for i in 0..<cur.count {
                let d = abs(cur[i] - prev[i])
                let k: Float = d > 0.35 ? 0.85 : 0.45
                cur[i] = prev[i] + (cur[i] - prev[i]) * k
            }
        }
        previous = cur
        var on = 0
        for v in cur where v > 0.5 { on += 1 }
        // 再糊一圈（[1 2 1] 横竖各一遍）：边是软的，小的误差看不出来
        let soft = Self.blur(cur, w, h)
        var bytes = [UInt8](repeating: 0, count: w * h)
        for i in 0..<bytes.count { bytes[i] = UInt8(max(0, min(255, soft[i] * 255 + 0.5))) }
        return ParallaxMatte.Mask(bytes: bytes, width: w, height: h, coverage: Double(on) / Double(w * h), cut: cut)
    }

    /// Vision 的 8 位抠图缩成 w × h（每一格取它那一块里最多 4 × 4 个点的平均）
    private static func shrink(_ mask: CVPixelBuffer, _ w: Int, _ h: Int) -> [Float]? {
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let mw = CVPixelBufferGetWidth(mask)
        let mh = CVPixelBufferGetHeight(mask)
        let bpr = CVPixelBufferGetBytesPerRow(mask)
        guard mw > 0, mh > 0 else { return nil }
        var out = [Float](repeating: 0, count: w * h)
        for oy in 0..<h {
            let y0 = oy * mh / h
            let y1 = max(y0 + 1, (oy + 1) * mh / h)
            let ys = max(1, (y1 - y0) / 4)
            for ox in 0..<w {
                let x0 = ox * mw / w
                let x1 = max(x0 + 1, (ox + 1) * mw / w)
                let xs = max(1, (x1 - x0) / 4)
                var sum = 0
                var n = 0
                var y = y0
                while y < y1 {
                    let row = base + y * bpr
                    var x = x0
                    while x < x1 {
                        sum += Int(row.load(fromByteOffset: x, as: UInt8.self))
                        n += 1
                        x += xs
                    }
                    y += ys
                }
                out[oy * w + ox] = Float(sum) / Float(max(1, n) * 255)
            }
        }
        return out
    }

    /// [1 2 1] / 4 横竖各一遍（边上按复制边处理）
    private static func blur(_ a: [Float], _ w: Int, _ h: Int) -> [Float] {
        var t = a
        for y in 0..<h {
            let r = y * w
            for x in 0..<w {
                let l = a[r + max(0, x - 1)]
                let c = a[r + x]
                let rr = a[r + min(w - 1, x + 1)]
                t[r + x] = (l + 2 * c + rr) * 0.25
            }
        }
        var o = t
        for y in 0..<h {
            let up = max(0, y - 1) * w
            let dn = min(h - 1, y + 1) * w
            let r = y * w
            for x in 0..<w {
                o[r + x] = (t[up + x] + 2 * t[r + x] + t[dn + x]) * 0.25
            }
        }
        return o
    }

    /// 整幅亮度的 16 × 9 格（Y 平面每格取 3 × 3 个点）：看切没切镜头
    private static func luma(_ pb: CVPixelBuffer) -> [Float]? {
        guard CVPixelBufferGetPlaneCount(pb) >= 1 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w >= 48, h >= 27 else { return nil }
        var out = [Float](repeating: 0, count: 16 * 9)
        for gy in 0..<9 {
            for gx in 0..<16 {
                var sum = 0
                for sy in 0..<3 {
                    let y = ((gy * 3 + sy) * 2 + 1) * h / 54
                    for sx in 0..<3 {
                        let x = ((gx * 3 + sx) * 2 + 1) * w / 96
                        sum += Int(base.load(fromByteOffset: y * bpr + x, as: UInt8.self))
                    }
                }
                out[gy * 16 + gx] = Float(sum) / (9 * 255)
            }
        }
        return out
    }
}
