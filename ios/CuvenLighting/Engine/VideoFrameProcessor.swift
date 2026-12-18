import AVFoundation
import CoreVideo
import Foundation
import Metal
import QuartzCore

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
        guard itemTime.isValid, output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else { return nil }
        if tap == .hdr { return hdrFrame(pixelBuffer) }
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
    private func hdrFrame(_ pixelBuffer: CVPixelBuffer) -> Frame? {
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
        // Which HDR: from the item (Dolby Vision configuration, codec, transfer); PQ until it says
        return Frame(texture: luma, holder: [cvLuma, cvChroma] as NSArray,
                     hdr: ColorAnalysisEngine.HDRPlanes(chroma: chroma, kind: hdrFormatHint?.rawValue ?? detectedKind ?? 0))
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
