import AVFoundation
import CoreVideo
import Foundation
import Metal
import QuartzCore
import simd

/// Taps the decoded frames of whatever AVPlayer is playing, without touching the picture on screen.
///
/// · One AVPlayerItemVideoOutput per player item, asking for small (256 × 144) BGRA, IOSurface-backed,
///   Metal-compatible pixel buffers: the decoder's scaler does the downsizing, nothing full-resolution is copied.
/// · Each pixel buffer becomes a Metal texture through CVMetalTextureCache (zero copy: the texture aliases the
///   IOSurface). The CVMetalTexture is kept alive until the command buffer that reads it completes.
/// · Pull-based from the render loop: a frame is taken only when the output has a new one for the current host time,
///   so a paused or stalled video costs nothing and the last analysed frame keeps lighting the cards.
/// · The current item is checked every tick, so a new episode, a looped item or a new local file just works.
///
/// HDR and Dolby Vision are tapped too, in real time (user, 2026-12-18: 「使用实时倒影光算法 低延迟 正确反射光线」),
/// but never with a converting output. On a real device, an output that asked for 8-bit BGRA made the picture on
/// screen overexposed, and one that asked for Rec. 709 turned Dolby Vision 5 green and magenta: the conversion an
/// output asks for is done in the decode path the screen shares. So an HDR item gets an output that asks for exactly
/// what the decoder makes — 4:2:0 10-bit planes, full size, wide colour allowed, no colour properties — and the
/// conversion (PQ / HLG / Dolby Vision 5's IPT → linear light, tone-mapped to SDR) happens on the GPU in the first
/// analysis pass (cuven_sampleVideoHDR). If such an output delivers nothing for 3 s of playback, or the HDR pipeline
/// is unavailable, the item falls back to the host's keyframes (a still on the player's clock), as before.
/// The output goes on an item only once its range is known — from the host's hint (the server's stream info, the
/// file name) or from the item itself (HLS variants' VIDEO-RANGE and codecs, the video format descriptions: PQ / HLG
/// transfer, Dolby Vision codec types and configuration). Until then the lighting reads the still image (the
/// title's artwork, set by the host).
@MainActor
public final class VideoFrameProcessor {
    struct Frame {
        let texture: any MTLTexture
        /// Keeps the frame's storage alive until the GPU is done with it
        let holder: AnyObject
        /// HDR / Dolby Vision straight from the decoder: `texture` is the luma plane, this the rest
        var hdr: ColorAnalysisEngine.HDRPlanes? = nil
    }

    private enum Tap {
        case sdr, hdr
    }

    public weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    /// What the attached output delivers
    private var tap: Tap?
    /// The HDR pipeline compiled (set by the engine); without it HDR items stay on keyframes
    var hdrPipelineReady = false
    /// How the host says HDR frames read (the server's Dolby Vision profile and range): wins over the item's own hints
    public var hdrFormatHint: LightingHDRFormat?
    /// How to read this item's HDR frames by its own descriptions: 0 PQ, 1 HLG, 2 Dolby Vision 5 (IPT); nil until sure
    private var detectedKind: UInt32?
    /// The native HDR output gave nothing (or something unreadable) on this item: keyframes instead
    private var hdrTapFailed = false
    private var attachedAt: CFTimeInterval = 0
    private var framesFromOutput = 0

    /// Calibration against the system's own HDR → SDR (user, 2026-12-18: the light read green on an orange scene —
    /// a Dolby Vision 8 stream labelled dvh1 had been read as profile 5). The host's keyframes are frames AVFoundation
    /// itself decoded to SDR (forceSDR: full Dolby Vision processing, correct colours). When playback reaches one, the
    /// frame tapped here is the same picture: decode a grid of it every way (PQ, HLG, Dolby Vision 5 IPT), keep the
    /// way that matches the system's colours, then a per-channel gain that takes out what is left (Dolby Vision 5's
    /// reshaping, the two tone curves). Nothing matches three times in a row: back to the keyframes for this item.
    private struct Calibration {
        var votes: [UInt32: Int] = [:]
        var kind: UInt32?
        /// The learned colour transform (ours → the system's, in sRGB) and its least-squares sums
        var transform = ColorTransform()
        var normalA = [Float](repeating: 0, count: 16)
        var normalB = [Float](repeating: 0, count: 12)
        var normalWeight: Float = 0
        /// Dolby Vision 5: an offset and scale on its two chroma channels (IPT's P and T), fitted against the system's
        /// decode — what its per-frame reshaping does to the colours, roughly (without it the light read green)
        var fix = ChromaFix()
        var lastFix: ChromaFix?
        var misses = 0
        var lockedMisses = 0
        var used: Set<Double> = []
    }
    /// out = rows · (in, 1), per channel, in sRGB 0…1
    struct ColorTransform {
        var rows: [SIMD4<Float>] = [SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0)]

        func apply(_ c: SIMD3<Float>) -> SIMD3<Float> {
            let x = SIMD4<Float>(c.x, c.y, c.z, 1)
            return simd_clamp(SIMD3((rows[0] * x).sum(), (rows[1] * x).sum(), (rows[2] * x).sum()),
                              SIMD3(repeating: 0), SIMD3(repeating: 1))
        }
    }

    struct ChromaFix: Equatable {
        var dp: Float = 0
        var dt: Float = 0
        var scale: Float = 1

        func near(_ o: ChromaFix) -> Bool { abs(dp - o.dp) <= 0.025 && abs(dt - o.dt) <= 0.025 && abs(scale - o.scale) <= 0.2 }
    }
    private var calibration = Calibration()
    /// Where the 10 bits sit in each 16-bit value: 1 = the high bits (what the format promises), 64 = the low bits
    /// (read from the frame itself on the first one: video-range black alone is 64 << 6 in the high bits)
    private var valueScale: Float?
    private let textureCache: CVMetalTextureCache
    private let device: any MTLDevice
    /// Frames taken since the source last changed
    public private(set) var framesSinceSourceChange = 0
    /// Increments every time the player switches to another item
    public private(set) var sourceGeneration = 0

    /// What the host knows about the source's dynamic range
    public var rangeHint: LightingSourceRange = .unknown
    /// What the item itself says (filled in asynchronously per item)
    private(set) var detectedRange: LightingSourceRange = .unknown
    private var detection: Task<Void, Never>?

    /// Still image used when frames cannot be tapped
    private var stillTexture: (any MTLTexture)?

    /// HDR / Dolby Vision keyframes on the player's clock (nil: not in use — the still is read; empty: hold the last one)
    private struct TimedEntry {
        let time: Double
        let image: CGImage
        let continuesShot: Bool
    }
    private struct TimedKey: Equatable {
        let time: Double
        let step: Int
    }
    private var timeline: [TimedEntry]?
    /// Uploaded keyframes (by time), reused while they stay on the timeline
    private var timedTextures: [Double: any MTLTexture] = [:]
    private var shownKey: TimedKey?
    private var timedTexture: (any MTLTexture)?
    private var timedFeeds = 0
    /// Feeds per new keyframe (or blend step): lets the temporal smoothing settle on it, then the light is held
    private static let timedFeedLimit = 8
    /// Steps a within-shot blend toward the next keyframe is cut into
    private static let blendSteps = 16
    private var stillFeeds = 0
    /// Analysis passes a still gets before the light is simply held (lets the temporal smoothing settle)
    private let stillFeedLimit = 72

    /// Size the decoder's scaler delivers frames at (the preset's sample size; changing it swaps the output
    /// on the same item without resetting the light)
    private(set) var sampleWidth = 256
    private(set) var sampleHeight = 144
    private var needsNewOutput = false

    func setSampleSize(width: Int, height: Int) {
        guard width != sampleWidth || height != sampleHeight else { return }
        sampleWidth = width
        sampleHeight = height
        needsNewOutput = true
    }

    init(textureCache: CVMetalTextureCache, device: any MTLDevice) {
        self.textureCache = textureCache
        self.device = device
    }

    /// Frames are being tapped from the video right now
    var hasVideo: Bool { output != nil }

    /// The tap on the current item is the HDR one
    var isTappingHDR: Bool { output != nil && tap == .hdr }

    /// A still arrived and has not been analysed yet (the host's keyframe for HDR / Dolby Vision, put up on the
    /// player's clock, or the artwork): the engine analyses it on the very next frame instead of waiting for its tick
    var hasFreshStill: Bool { output == nil && timeline == nil && stillTexture != nil && stillFeeds == 0 }

    /// The current source is known to be HDR / Dolby Vision (lit from the still image)
    var isHighDynamicRange: Bool { effectiveRange == .hdr }

    private var effectiveRange: LightingSourceRange {
        if rangeHint == .hdr || detectedRange == .hdr { return .hdr }
        if rangeHint == .sdr || detectedRange == .sdr { return .sdr }
        return .unknown
    }

    /// Natural size of the current picture (for the aspect-fit rect the lighting maps onto)
    var presentationSize: CGSize {
        guard let item else { return .zero }
        return item.presentationSize
    }

    /// Follows player.currentItem and puts the tap on it only for SDR; returns true when the source changed this tick
    @discardableResult
    func syncItem() -> Bool {
        let current = player?.currentItem
        var changed = false
        if current !== item {
            removeOutput()
            item = current
            detectedRange = .unknown
            detectedKind = nil
            hdrTapFailed = false
            calibration = Calibration()
            valueScale = nil
            detection?.cancel()
            detection = nil
            if let current { detect(current) }
            sourceGeneration += 1
            framesSinceSourceChange = 0
            stillFeeds = 0
            changed = true
        }
        guard let current else { return changed }
        // The native HDR output gave nothing for 3 s of playback: keyframes instead (for this item)
        if tap == .hdr, output != nil, framesFromOutput == 0, player?.timeControlStatus == .playing,
           CACurrentMediaTime() - attachedAt > 3 {
            hdrTapFailed = true
        }
        let want: Tap?
        switch effectiveRange {
        case .sdr: want = .sdr
        case .hdr: want = hdrPipelineReady && !hdrTapFailed ? .hdr : nil
        case .unknown: want = nil
        }
        guard want != tap || (want == .sdr && needsNewOutput) else { return changed }
        // Never two outputs on one item, and never the 8-bit one on an HDR item (it changes the picture on screen)
        removeOutput()
        guard let want else { return changed }
        let settings: [String: any Sendable]
        switch want {
        case .sdr:
            needsNewOutput = false
            settings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: sampleWidth,
                kCVPixelBufferHeightKey as String: sampleHeight,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
            ]
        case .hdr:
            // Exactly what the decoder makes: no size, no colour properties, wide colour allowed — nothing to convert
            settings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
                AVVideoAllowWideColorKey: true,
            ]
        }
        let o = AVPlayerItemVideoOutput(outputSettings: settings)
        o.suppressesPlayerRendering = false
        current.add(o)
        output = o
        tap = want
        attachedAt = CACurrentMediaTime()
        framesFromOutput = 0
        return changed
    }

    /// Is there something new to analyse for the light shown at this host time: a decoded video frame we have not
    /// seen (SDR), a keyframe or blend step that is due (HDR / Dolby Vision), the still still settling
    func hasNewFrame(hostTime: CFTimeInterval) -> Bool {
        if let output {
            let t = output.itemTime(forHostTime: hostTime)
            return t.isValid && output.hasNewPixelBuffer(forItemTime: t)
        }
        if let timeline {
            guard let key = timedKey(at: hostTime, timeline) else { return false }
            return key != shownKey || timedFeeds < Self.timedFeedLimit
        }
        return stillTexture != nil && stillFeeds < stillFeedLimit
    }

    /// The decoded frame that is on screen at this host time (pass the moment the light frame will be displayed: the
    /// light then changes on the same refresh as the picture), if there is one we have not seen; for HDR / Dolby Vision
    /// the keyframe (or blend toward the next) that belongs to that moment; the still image otherwise
    func nextFrame(hostTime: CFTimeInterval) -> Frame? {
        guard let output else {
            if let timeline { return timedFrame(at: hostTime, timeline) }
            guard let stillTexture, stillFeeds < stillFeedLimit else { return nil }
            stillFeeds += 1
            framesSinceSourceChange += 1
            return Frame(texture: stillTexture, holder: stillTexture)
        }
        let itemTime = output.itemTime(forHostTime: hostTime)
        var shown = CMTime.invalid
        guard itemTime.isValid, output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &shown) else { return nil }
        if tap == .hdr { return hdrFrame(pixelBuffer, time: shown.isValid ? shown.seconds : itemTime.seconds) }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                                                                .bgra8Unorm, w, h, 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        framesSinceSourceChange += 1
        return Frame(texture: texture, holder: cvTexture)
    }

    /// The still the lighting reads when frames cannot be tapped (nil: none). Drawn once into a small BGRA texture.
    /// Artwork is aspect-filled into the sample size; a frame of the video itself (`isVideoFrame`: a keyframe the
    /// host decoded to SDR on a separate asset, for HDR / Dolby Vision) is scaled to exactly the sample size, the way
    /// the decoder's scaler delivers the tapped frames, so it maps onto the picture the same way
    func setStill(_ image: CGImage?, isVideoFrame: Bool = false) {
        stillFeeds = 0
        guard let image else { stillTexture = nil; return }
        stillTexture = makeTexture(image, isVideoFrame: isVideoFrame)
    }

    /// Draw an image into a small BGRA texture of the sample size (a video frame scaled to exactly that size, artwork
    /// aspect-filled); with `blend`, a second frame drawn over it at that weight (within-shot easing between keyframes)
    private func makeTexture(_ image: CGImage, isVideoFrame: Bool, blend: (image: CGImage, weight: Double)? = nil) -> (any MTLTexture)? {
        let w = sampleWidth, h = sampleHeight
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            let iw = CGFloat(image.width), ih = CGFloat(image.height)
            guard iw > 0, ih > 0 else { return false }
            ctx.interpolationQuality = .medium
            if isVideoFrame {
                let r = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
                ctx.draw(image, in: r)
                if let blend, blend.weight > 0 {
                    ctx.setAlpha(CGFloat(min(blend.weight, 1)))
                    ctx.draw(blend.image, in: r)
                }
            } else {
                let scale = max(CGFloat(w) / iw, CGFloat(h) / ih)
                let dw = iw * scale, dh = ih * scale
                ctx.draw(image, in: CGRect(x: (CGFloat(w) - dw) / 2, y: (CGFloat(h) - dh) / 2, width: dw, height: dh))
            }
            return true
        }
        guard drawn else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
            }
        }
        t.label = isVideoFrame ? "keyframe still" : "artwork still"
        return t
    }

    // MARK: Keyframes on the player's clock (HDR / Dolby Vision)

    /// The host's keyframe timeline (nil: not in use; empty: hold the last one). Uploaded keyframes that stay are kept
    func setTimeline(_ frames: [LightingKeyframe]?) {
        guard let frames else {
            timeline = nil
            timedTextures = [:]
            shownKey = nil
            timedTexture = nil
            return
        }
        timeline = frames.map { TimedEntry(time: $0.time, image: $0.image, continuesShot: $0.continuesShot) }
        let keep = Set(frames.map(\.time))
        timedTextures = timedTextures.filter { keep.contains($0.key) }
    }

    /// The player's clock at a host time (through the item's timebase: exact, paused and stalled included)
    private func itemSeconds(at hostTime: CFTimeInterval) -> Double? {
        guard let item = player?.currentItem else { return nil }
        if let tb = item.timebase {
            let host = CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000)
            let t = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: tb).seconds
            if t.isFinite { return t }
        }
        let t = item.currentTime().seconds
        return t.isFinite ? t : nil
    }

    /// Which keyframe is on screen at this host time, and how far toward the next one (same shot only)
    private func timedKey(at hostTime: CFTimeInterval, _ list: [TimedEntry]) -> TimedKey? {
        guard let t = itemSeconds(at: hostTime), let i = list.lastIndex(where: { $0.time <= t + 0.0005 }) else { return nil }
        let cur = list[i]
        var step = 0
        if cur.continuesShot, i + 1 < list.count {
            let gap = list[i + 1].time - cur.time
            if gap > 0.2, gap < 10 {
                step = min(Self.blendSteps - 1, max(0, Int(((t - cur.time) / gap * Double(Self.blendSteps)).rounded(.down))))
            }
        }
        return TimedKey(time: cur.time, step: step)
    }

    private func timedFrame(at hostTime: CFTimeInterval, _ list: [TimedEntry]) -> Frame? {
        guard let key = timedKey(at: hostTime, list) else { return nil }
        if key != shownKey {
            guard let i = list.firstIndex(where: { $0.time == key.time }) else { return nil }
            let cur = list[i]
            let base: (any MTLTexture)?
            if key.step == 0 {
                base = timedTextures[cur.time] ?? makeTexture(cur.image, isVideoFrame: true)
                if let base { timedTextures[cur.time] = base }
            } else {
                // A fresh texture per step: the previous one may still be read by a frame in flight
                base = makeTexture(cur.image, isVideoFrame: true,
                                   blend: (list[i + 1].image, Double(key.step) / Double(Self.blendSteps)))
            }
            guard let base else { return nil }
            shownKey = key
            timedTexture = base
            timedFeeds = 0
        }
        guard timedFeeds < Self.timedFeedLimit, let tex = timedTexture else { return nil }
        timedFeeds += 1
        framesSinceSourceChange += 1
        return Frame(texture: tex, holder: tex)
    }

    /// The decoder's 10-bit planes as two textures (zero copy), read by cuven_sampleVideoHDR
    private func hdrFrame(_ pixelBuffer: CVPixelBuffer, time: Double) -> Frame? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2,
              format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange else {
            // Not what was asked for: do not guess at it, use the keyframes for this item
            hdrTapFailed = true
            return nil
        }
        var cvLuma: CVMetalTexture?
        var cvChroma: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .r16Unorm,
                                                  CVPixelBufferGetWidthOfPlane(pixelBuffer, 0),
                                                  CVPixelBufferGetHeightOfPlane(pixelBuffer, 0), 0, &cvLuma)
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .rg16Unorm,
                                                  CVPixelBufferGetWidthOfPlane(pixelBuffer, 1),
                                                  CVPixelBufferGetHeightOfPlane(pixelBuffer, 1), 1, &cvChroma)
        guard let cvLuma, let cvChroma, let luma = CVMetalTextureGetTexture(cvLuma),
              let chroma = CVMetalTextureGetTexture(cvChroma) else { return nil }
        framesFromOutput += 1
        framesSinceSourceChange += 1
        if valueScale == nil { valueScale = Self.probeScale(pixelBuffer) }
        // A keyframe the system decoded for this very frame: check (and correct) how this item is read
        if time.isFinite, let list = timeline,
           let ref = list.first(where: { abs($0.time - time) < 0.03 && !calibration.used.contains($0.time) }) {
            calibrate(pixelBuffer, against: ref)
        }
        // How to read it: what the calibration found, else the host's word, else the item's own description; PQ until then
        let kind = calibration.kind ?? hdrFormatHint?.rawValue ?? detectedKind ?? 0
        let fix = kind == 2 ? calibration.fix : ChromaFix()
        return Frame(texture: luma, holder: [cvLuma, cvChroma] as NSArray,
                     hdr: ColorAnalysisEngine.HDRPlanes(chroma: chroma, kind: kind, transform: calibration.transform.rows,
                                                        fix: SIMD3(fix.dp, fix.dt, fix.scale), valueScale: valueScale ?? 1))
    }

    // MARK: Calibration (see `Calibration`)

    private func calibrate(_ pixelBuffer: CVPixelBuffer, against ref: TimedEntry) {
        calibration.used.insert(ref.time)
        if calibration.used.count > 64 { calibration.used.removeAll() }
        guard let reference = Self.referenceCells(ref.image),
              let samples = Self.sampleCells(pixelBuffer, scale: valueScale ?? 1),
              reference.count == samples.count else { return }
        func cells(_ kind: UInt32, _ fix: ChromaFix, _ pts: [[SIMD3<Float>]]) -> [SIMD3<Float>] {
            pts.map { cell in
                var sum = SIMD3<Float>(repeating: 0)
                for p in cell { sum += Self.decode(p, kind: kind, fix: fix) }
                return sum / Float(max(cell.count, 1))
            }
        }
        var results: [(kind: UInt32, d: Float, cells: [SIMD3<Float>], fix: ChromaFix)] = []
        for kind: UInt32 in [0, 1] {
            let c = cells(kind, ChromaFix(), samples)
            results.append((kind: kind, d: Self.distance(c.map(Self.encode), reference), cells: c, fix: ChromaFix()))
        }
        // Dolby Vision 5: search the chroma fix, coarse then fine, on one point of every fourth cell (cheap), then
        // score the best one on everything
        let pick = stride(from: 0, to: samples.count, by: 4).map { $0 }
        let few = pick.map { [samples[$0][samples[$0].count / 2]] }
        let fewRef = pick.map { reference[$0] }
        func score(_ f: ChromaFix) -> Float { Self.distance(cells(2, f, few).map(Self.encode), fewRef) }
        var bestFix = ChromaFix()
        var bestScore = score(bestFix)
        for scale: Float in [1.0, 1.4, 1.8] {
            for dp: Float in [-0.08, -0.04, 0, 0.04, 0.08] {
                for dt: Float in [-0.08, -0.04, 0, 0.04, 0.08] {
                    let f = ChromaFix(dp: dp, dt: dt, scale: scale)
                    let d = score(f)
                    if d < bestScore { bestScore = d; bestFix = f }
                }
            }
        }
        let coarse = bestFix
        for ds: Float in [-0.2, 0, 0.2] {
            for ddp: Float in [-0.02, -0.01, 0, 0.01, 0.02] {
                for ddt: Float in [-0.02, -0.01, 0, 0.01, 0.02] {
                    let f = ChromaFix(dp: coarse.dp + ddp, dt: coarse.dt + ddt, scale: max(0.8, coarse.scale + ds))
                    let d = score(f)
                    if d < bestScore { bestScore = d; bestFix = f }
                }
            }
        }
        let c2 = cells(2, bestFix, samples)
        results.append((kind: 2, d: Self.distance(c2.map(Self.encode), reference), cells: c2, fix: bestFix))
        let dPQ = results[0].d, dHLG = results[1].d, dDV5 = results[2].d
        results.sort { $0.d < $1.d }
        let best = results[0], second = results[1]
        lightingLog.info("hdr calibration at \(ref.time, privacy: .public) (bits ×\(self.valueScale ?? 1, privacy: .public)): pq \(dPQ, privacy: .public) hlg \(dHLG, privacy: .public) dv5 \(dDV5, privacy: .public) with P \(bestFix.dp, privacy: .public) T \(bestFix.dt, privacy: .public) ×\(bestFix.scale, privacy: .public)")
        if let kind = calibration.kind {
            // Locked: keep checking; three clear misses in a row and the lock goes (votes start over)
            guard let mine = results.first(where: { $0.kind == kind }) else { return }
            if mine.d >= 0.25, best.kind != kind {
                calibration.lockedMisses += 1
                if calibration.lockedMisses >= 3 { calibration = Calibration() }
                return
            }
            calibration.lockedMisses = 0
            // Dolby Vision 5: the chroma fix keeps following (eased), the colour transform learns on top of it
            if kind == 2, mine.fix.near(calibration.fix) {
                calibration.fix = ChromaFix(dp: calibration.fix.dp * 0.7 + mine.fix.dp * 0.3,
                                            dt: calibration.fix.dt * 0.7 + mine.fix.dt * 0.3,
                                            scale: calibration.fix.scale * 0.7 + mine.fix.scale * 0.3)
            }
            learn(kind == 2 ? cells(2, calibration.fix, samples) : mine.cells, reference)
            return
        }
        if best.d < 0.15, second.d - best.d > 0.03 {
            calibration.misses = 0
            // Dolby Vision 5 counts only when two keyframes (two pictures) want about the same chroma fix
            if best.kind == 2 {
                defer { calibration.lastFix = best.fix }
                guard let last = calibration.lastFix, last.near(best.fix) else { return }
                calibration.fix = ChromaFix(dp: (last.dp + best.fix.dp) / 2, dt: (last.dt + best.fix.dt) / 2,
                                            scale: (last.scale + best.fix.scale) / 2)
            }
            let v = (calibration.votes[best.kind] ?? 0) + 1
            calibration.votes[best.kind] = v
            if v >= 2 || (best.kind == 2 && v >= 1) {
                calibration.kind = best.kind
                learn(best.kind == 2 ? cells(2, calibration.fix, samples) : best.cells, reference)
                lightingLog.info("hdr calibration: reads as \(best.kind, privacy: .public)")
            }
        } else if best.d >= 0.2 {
            calibration.misses += 1
            if calibration.misses >= 3 {
                // No way of reading it matches what the system shows: keyframes for this item
                hdrTapFailed = true
                lightingLog.info("hdr calibration: no match, back to keyframes")
            }
        }
    }

    /// Learn the colour transform (3 × 3 and an offset, in sRGB, ours → the system's) from this keyframe's cells.
    /// Least squares over every keyframe so far (older ones count less: × 0.6 per keyframe), pulled toward "no change"
    /// (ridge), each coefficient kept in a sane range; it replaces the current one only when it fits this picture better
    /// than both no change and the current one. Cells that are black (letterbox) or clipped on either side are left out
    private func learn(_ ours: [SIMD3<Float>], _ reference: [SIMD3<Float>]) {
        let mine = ours.map(Self.encode)
        var valid: [Int] = []
        for i in 0..<min(mine.count, reference.count) {
            let a = mine[i], b = reference[i]
            guard Self.luma(a) > 0.03, Self.luma(b) > 0.03,
                  max(a.x, a.y, a.z) < 0.98, max(b.x, b.y, b.z) < 0.98 else { continue }
            valid.append(i)
        }
        guard valid.count >= 24 else { return }
        let keep: Float = 0.6
        for k in 0..<16 { calibration.normalA[k] *= keep }
        for k in 0..<12 { calibration.normalB[k] *= keep }
        calibration.normalWeight *= keep
        for i in valid {
            let x = [mine[i].x, mine[i].y, mine[i].z, 1]
            let y = [reference[i].x, reference[i].y, reference[i].z]
            for r in 0..<4 {
                for c in 0..<4 { calibration.normalA[r * 4 + c] += x[r] * x[c] }
                for ch in 0..<3 { calibration.normalB[r * 3 + ch] += x[r] * y[ch] }
            }
            calibration.normalWeight += 1
        }
        // Ridge toward "no change" on the 3 × 3 part
        let alpha = 0.05 * calibration.normalWeight
        var a = calibration.normalA
        for d in 0..<3 { a[d * 4 + d] += alpha }
        var rows: [SIMD4<Float>] = []
        for ch in 0..<3 {
            var b = (0..<4).map { calibration.normalB[$0 * 3 + ch] }
            b[ch] += alpha
            guard let m = Self.solve4(a, b) else { return }
            var row = SIMD4<Float>(m[0], m[1], m[2], m[3])
            for k in 0..<3 { row[k] = k == ch ? min(max(row[k], 0.5), 2.0) : min(max(row[k], -0.6), 0.6) }
            row.w = min(max(row.w, -0.2), 0.2)
            rows.append(row)
        }
        let fitted = ColorTransform(rows: rows)
        func error(_ t: ColorTransform) -> Float {
            var e: Float = 0
            for i in valid {
                let o = t.apply(mine[i]) - reference[i]
                e += abs(o.x) + abs(o.y) + abs(o.z)
            }
            return e / Float(valid.count)
        }
        let before = min(error(ColorTransform()), error(calibration.transform))
        let after = error(fitted)
        lightingLog.info("hdr colour transform: error \(before, privacy: .public) → \(after, privacy: .public)")
        if after < before * 0.98 { calibration.transform = fitted }
    }

    /// A x = b, 4 × 4, Gaussian elimination with partial pivoting; nil when singular
    private static func solve4(_ a: [Float], _ b: [Float]) -> [Float]? {
        var m = a, v = b
        for c in 0..<4 {
            var p = c
            for r in (c + 1)..<4 where abs(m[r * 4 + c]) > abs(m[p * 4 + c]) { p = r }
            guard abs(m[p * 4 + c]) > 1e-8 else { return nil }
            if p != c {
                for k in 0..<4 { m.swapAt(c * 4 + k, p * 4 + k) }
                v.swapAt(c, p)
            }
            for r in 0..<4 where r != c {
                let f = m[r * 4 + c] / m[c * 4 + c]
                if f == 0 { continue }
                for k in c..<4 { m[r * 4 + k] -= f * m[c * 4 + k] }
                v[r] -= f * v[c]
            }
        }
        return (0..<4).map { v[$0] / m[$0 * 4 + $0] }
    }

    /// Where the 10 bits sit: the largest of a spread of luma values; under 1024 they are in the low bits (scale 64)
    private static func probeScale(_ pb: CVPixelBuffer) -> Float? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w > 0, h > 0 else { return nil }
        var top: UInt16 = 0
        for j in 0..<16 {
            for i in 0..<16 {
                let x = min(w - 1, (i * 2 + 1) * w / 32), y = min(h - 1, (j * 2 + 1) * h / 32)
                top = max(top, base.advanced(by: y * row + x * 2).assumingMemoryBound(to: UInt16.self).pointee)
            }
        }
        return top < 1024 ? 64 : 1
    }

    /// 32 × 18 cells, 3 × 3 points each, of the decoder's 10-bit planes (values as the shader reads them: unorm16,
    /// times `scale` when the bits sit low)
    private static func sampleCells(_ pb: CVPixelBuffer, scale: Float) -> [[SIMD3<Float>]]? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let cw = CVPixelBufferGetWidthOfPlane(pb, 1), ch = CVPixelBufferGetHeightOfPlane(pb, 1)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        guard w > 0, h > 0, cw > 0, ch > 0 else { return nil }
        var out: [[SIMD3<Float>]] = []
        out.reserveCapacity(cellsX * cellsY)
        for cy in 0..<cellsY {
            for cx in 0..<cellsX {
                var pts: [SIMD3<Float>] = []
                pts.reserveCapacity(9)
                for j in 0..<3 {
                    for i in 0..<3 {
                        let x = min(w - 1, Int((Float(cx) + (Float(i) + 0.5) / 3) / Float(cellsX) * Float(w)))
                        let y = min(h - 1, Int((Float(cy) + (Float(j) + 0.5) / 3) / Float(cellsY) * Float(h)))
                        let yv = yBase.advanced(by: y * yRow + x * 2).assumingMemoryBound(to: UInt16.self).pointee
                        let c = cBase.advanced(by: min(ch - 1, y / 2) * cRow + min(cw - 1, x / 2) * 4).assumingMemoryBound(to: UInt16.self)
                        pts.append(SIMD3(Float(yv) / 65535, Float(c[0]) / 65535, Float(c[1]) / 65535) * scale)
                    }
                }
                out.append(pts)
            }
        }
        return out
    }

    private static let cellsX = 32
    private static let cellsY = 18

    /// The keyframe (SDR, as the system decoded it) scaled down to the same 32 × 18 cells (high-quality filtering:
    /// each cell is the average of its area), sRGB 0…1. Row 0 in memory is the top: the same order as the planes
    private static func referenceCells(_ image: CGImage) -> [SIMD3<Float>]? {
        let w = cellsX, h = cellsY
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        return (0..<(w * h)).map { i in SIMD3(Float(px[i * 4]), Float(px[i * 4 + 1]), Float(px[i * 4 + 2])) / 255 }
    }

    /// The same decode as cuven_sampleVideoHDR (linear BT.709, SDR-referred, 0…1), on the CPU
    private static func decode(_ s: SIMD3<Float>, kind: UInt32, fix: ChromaFix = ChromaFix()) -> SIMD3<Float> {
        let Y = (s.x - 64.0 / 1023.0) * (1023.0 / 876.0)
        var cb = (s.y - 512.0 / 1023.0) * (1023.0 / 896.0)
        var cr = (s.z - 512.0 / 1023.0) * (1023.0 / 896.0)
        let nits: SIMD3<Float>
        if kind == 2 {
            cb = cb * fix.scale + fix.dp
            cr = cr * fix.scale + fix.dt
            let lmsP = simd_clamp(SIMD3(Y + 0.0975689 * cb + 0.205226 * cr,
                                        Y - 0.1138760 * cb + 0.133217 * cr,
                                        Y + 0.0326151 * cb - 0.676887 * cr), SIMD3(repeating: 0), SIMD3(repeating: 1))
            let lms = pq(lmsP)
            nits = SIMD3(3.06441879 * lms.x - 2.16597676 * lms.y + 0.10155818 * lms.z,
                         -0.65612108 * lms.x + 1.78554118 * lms.y - 0.12943749 * lms.z,
                         0.01736321 * lms.x - 0.04725154 * lms.y + 1.03004253 * lms.z)
        } else {
            let rgbP = simd_clamp(SIMD3(Y + 1.4746 * cr, Y - 0.16455 * cb - 0.57135 * cr, Y + 1.8814 * cb),
                                  SIMD3(repeating: 0), SIMD3(repeating: 1))
            nits = kind == 1 ? hlg(rgbP) : pq(rgbP)
        }
        return toSDR709(simd_max(nits, SIMD3(repeating: 0)))
    }

    private static func pq(_ e: SIMD3<Float>) -> SIMD3<Float> {
        func one(_ v: Float) -> Float {
            let p = powf(max(v, 0), 1 / 78.84375)
            return 10000 * powf(max(p - 0.8359375, 0) / max(18.8515625 - 18.6875 * p, 1e-6), 1 / 0.1593017578125)
        }
        return SIMD3(one(e.x), one(e.y), one(e.z))
    }

    private static func hlg(_ e: SIMD3<Float>) -> SIMD3<Float> {
        func one(_ v: Float) -> Float { v <= 0.5 ? v * v / 3 : (expf((v - 0.55991073) / 0.17883277) + 0.28466892) / 12 }
        let s = SIMD3(one(e.x), one(e.y), one(e.z))
        let ys = 0.2627 * s.x + 0.6780 * s.y + 0.0593 * s.z
        return 1000 * s * powf(max(ys, 1e-6), 0.2)
    }

    private static func toSDR709(_ n: SIMD3<Float>) -> SIMD3<Float> {
        var rgb = SIMD3<Float>(1.6605 * n.x - 0.5876 * n.y - 0.0728 * n.z,
                               -0.1246 * n.x + 1.1329 * n.y - 0.0083 * n.z,
                               -0.0182 * n.x - 0.1006 * n.y + 1.1187 * n.z)
        rgb = simd_max(rgb, SIMD3(repeating: 0)) / 203
        let l = luma(rgb)
        guard l > 1e-5 else { return SIMD3(repeating: 0) }
        let k: Float = 0.75
        let t = l <= k ? l : k + (1 - k) * (1 - expf(-(l - k) / (1 - k)))
        return simd_clamp(rgb * (t / l), SIMD3(repeating: 0), SIMD3(repeating: 1))
    }

    private static func luma(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    /// sRGB encode / decode (the keyframe blocks are sRGB)
    private static func encode(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func one(_ v: Float) -> Float { v <= 0.0031308 ? 12.92 * v : 1.055 * powf(v, 1 / 2.4) - 0.055 }
        return SIMD3(one(c.x), one(c.y), one(c.z))
    }

    private static func linear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func one(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
        return SIMD3(one(c.x), one(c.y), one(c.z))
    }

    /// How far two sets of blocks are apart (sRGB): mostly the colour (chromaticity), a little the brightness —
    /// each block's brightness relative to its own picture's average, so a brighter or darker tone curve on one side
    /// does not count, only where light and dark are. Near-black blocks carry no colour and are left out
    private static func distance(_ a: [SIMD3<Float>], _ b: [SIMD3<Float>]) -> Float {
        let count = min(a.count, b.count)
        var keep: [Int] = []
        var ma: Float = 0, mb: Float = 0
        for i in 0..<count where max(luma(a[i]), luma(b[i])) >= 0.04 {
            keep.append(i)
            ma += luma(a[i])
            mb += luma(b[i])
        }
        guard !keep.isEmpty, ma > 0, mb > 0 else { return .infinity }
        ma /= Float(keep.count)
        mb /= Float(keep.count)
        var sum: Float = 0
        for i in keep {
            let x = a[i], y = b[i]
            let cx = x / max(x.x + x.y + x.z, 0.05), cy = y / max(y.x + y.y + y.z, 0.05)
            let rel = abs(luma(x) / ma - luma(y) / mb)
            sum += abs(cx.x - cy.x) + abs(cx.y - cy.y) + abs(cx.z - cy.z) + 0.15 * min(rel, 2)
        }
        return sum / Float(keep.count)
    }

    func detach() {
        removeOutput()
        detection?.cancel()
        detection = nil
        item = nil
        detectedRange = .unknown
    }

    private func removeOutput() {
        if let output, let item, item.outputs.contains(where: { $0 === output }) {
            item.remove(output)
        }
        output = nil
        tap = nil
    }

    /// Let go of cached textures (background, memory warning)
    func flush() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    // MARK: Dynamic range of the item

    private func detect(_ item: AVPlayerItem) {
        let asset = UncheckedSendable(value: item.asset)
        detection = Task { @MainActor [weak self, weak item] in
            // 1. Files: the video track's format descriptions
            if let found = await Self.trackRange(of: asset), !Task.isCancelled {
                self?.finish(found.range, kind: found.kind, for: item)
                return
            }
            // 2. HLS: the variants' VIDEO-RANGE and codecs (only an HDR answer is trusted: a missing attribute reads as SDR)
            var hdrFromVariants = false
            if let v = await Self.variantsHDRKind(asset), v.hdr, !Task.isCancelled {
                self?.finish(.hdr, kind: v.kind, for: item)
                hdrFromVariants = true
            }
            // 3. HLS once playing: the player item's tracks carry the current variant's format descriptions
            //    (after the variants said HDR: still read them — the Dolby Vision configuration says which profile)
            for _ in 0..<60 {
                if Task.isCancelled { return }
                guard let item else { return }
                if item.status == .failed { return }
                let descriptions = item.tracks.compactMap(\.assetTrack)
                    .filter { $0.mediaType == .video }
                    .flatMap { Self.descriptions(of: $0) }
                if !descriptions.isEmpty {
                    let hdr = descriptions.contains(where: Self.isHDRFormat)
                    if hdrFromVariants {
                        if let kind = Self.hdrKind(descriptions) { self?.finish(.hdr, kind: kind, for: item) }
                    } else {
                        self?.finish(hdr ? .hdr : .sdr, kind: hdr ? Self.hdrKind(descriptions) : nil, for: item)
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func finish(_ range: LightingSourceRange, kind: UInt32?, for item: AVPlayerItem?) {
        guard let item, item === self.item else { return }
        detectedRange = range
        if let kind { detectedKind = kind }
    }

    private nonisolated static func trackRange(of asset: UncheckedSendable<AVAsset>) async -> (range: LightingSourceRange, kind: UInt32?)? {
        guard let tracks = try? await asset.value.loadTracks(withMediaType: .video), !tracks.isEmpty else { return nil }
        var all: [CMFormatDescription] = []
        for t in tracks {
            guard let fds = try? await t.load(.formatDescriptions) else { continue }
            all.append(contentsOf: fds)
        }
        guard !all.isEmpty else { return nil }
        return all.contains(where: isHDRFormat) ? (range: .hdr, kind: hdrKind(all)) : (range: .sdr, kind: nil)
    }

    /// The variants' answer: nil when none is HDR; otherwise HDR, and how to read it when that is certain (HLG → 1;
    /// PQ without Dolby Vision → 0). A Dolby Vision codec name says nothing about the profile (dvh1 is used for profile 8
    /// as well): left open for the track's own description or the host's hint
    private nonisolated static func variantsHDRKind(_ asset: UncheckedSendable<AVAsset>) async -> (kind: UInt32?, hdr: Bool)? {
        guard let urlAsset = asset.value as? AVURLAsset, let variants = try? await urlAsset.load(.variants) else { return nil }
        let hdr = variants.compactMap(\.videoAttributes).filter { $0.videoRange != .sdr }
        guard !hdr.isEmpty else { return nil }
        if hdr.contains(where: { $0.videoRange == .hlg }) { return (kind: 1, hdr: true) }
        if hdr.contains(where: { $0.codecTypes.contains(where: dolbyVisionCodecs.contains) }) { return (kind: nil, hdr: true) }
        return (kind: 0, hdr: true)
    }

    /// dvh1 / dvhe / dva1 / dvav
    private nonisolated static let dolbyVisionCodecs: Set<FourCharCode> = [0x6476_6831, 0x6476_6865, 0x6476_6131, 0x6476_6176]

    /// How to read an HDR track's frames, only from firm evidence: its Dolby Vision configuration when there is one
    /// (profile 5 → IPT; 8.x → its base layer: HLG for 8.4, PQ otherwise); a Dolby Vision codec with the HDR10 signalling
    /// (PQ / HLG transfer) → profile 8's base layer; a Dolby Vision codec with no transfer at all → profile 5 (IPT has
    /// nothing to signal there); else the transfer function. nil: not HDR / unknown
    nonisolated static func hdrKind(_ fds: [CMFormatDescription]) -> UInt32? {
        var kind: UInt32?
        for fd in fds {
            if let dv = dolbyVisionConfig(fd) {
                if dv.profile == 5 { return 2 }
                return dv.compatibility == 4 ? 1 : 0
            }
            let transfer = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            let hlg = transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            let pq = transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            if dolbyVisionCodecs.contains(CMFormatDescriptionGetMediaSubType(fd)) {
                if hlg { return 1 }
                if pq { return 0 }
                if transfer == nil { return 2 }
            }
            if hlg { kind = 1 } else if pq { kind = kind ?? 0 }
        }
        return kind
    }

    /// The Dolby Vision decoder configuration record (dvcC / dvvC / dvwC): profile and base-layer compatibility id
    private nonisolated static func dolbyVisionConfig(_ fd: CMFormatDescription) -> (profile: Int, compatibility: Int)? {
        guard let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any] else { return nil }
        for key in ["dvcC", "dvvC", "dvwC"] {
            // One atom: data; several of a kind: an array of data
            let value = atoms[key]
            if let d = (value as? Data) ?? (value as? [Data])?.first, d.count >= 5 {
                let b = [UInt8](d)
                return (Int(b[2] >> 1) & 0x7f, Int(b[4] >> 4) & 0x0f)
            }
        }
        return nil
    }

    /// The synchronous accessor (deprecated, still served): the player item's tracks are already loaded
    private static func descriptions(of track: AVAssetTrack) -> [CMFormatDescription] {
        track.formatDescriptions.map { $0 as! CMFormatDescription }
    }

    /// PQ or HLG transfer, or a Dolby Vision codec type
    nonisolated static func isHDRFormat(_ fd: CMFormatDescription) -> Bool {
        let dolbyVision: Set<FourCharCode> = [0x6476_6831, 0x6476_6865, 0x6476_6131, 0x6476_6176]   // dvh1 dvhe dva1 dvav
        if dolbyVision.contains(CMFormatDescriptionGetMediaSubType(fd)) { return true }
        if let transfer = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String {
            return transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        }
        return false
    }
}
