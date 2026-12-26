#if canImport(CuvenVx)
import CuvenVx
import Foundation
#if canImport(VideoToolbox)
import CoreVideo
#endif

/// 重新编码出来的一帧（NAL 前面是四个字节的长度）
struct EngineCoded {
    /// 微秒
    var t: Int64
    var key: Bool
    var data: Data
    /// 两层合成的：这一帧的 RPU（还没改写成 8.1）
    var rpu: [UInt8]?
}

/// 解出来的画面 → 系统认得的编码。不重排，出来的先后就是进去的先后。
/// 真机上是 VideoToolbox（EngineHardware），Linux 上测的时候换成别的
protocol EngineEncoder: AnyObject {
    var isHEVC: Bool { get }
    /// 配置盒的内容（avcC / hvcC）：一开始就要有，后面不能变
    var config: Data { get }
    var bitrate: Int { get }
    func encode(_ p: VXPicture, at t: Int64, key: Bool) throws
    #if canImport(VideoToolbox)
    /// 已经在显存里的一幅（两层合成出来的）
    func encode(_ buffer: CVPixelBuffer, at t: Int64, key: Bool) throws
    #endif
    /// 这一段一幅画面都没有：把上一幅再放一遍（没有上一幅就是黑的）
    func again(at t: Int64) throws
    /// 编好了的
    func take() throws -> [EngineCoded]
    /// 等前面交进去的都编好
    func finish() throws
}

/// 编成什么样
struct EngineCanvas: Sendable {
    var width: Int, height: Int
    /// 10 位的源编成 10 位的 HEVC：压成 8 位天空会一圈一圈的
    var depth: Int
    var fps: Double
    var bitrate: Int
    var sar: (Int, Int)
    /// primaries、transfer、matrix
    var colour: [Int]

    init(_ s: EngineMedia.Stream, fps: Double, bytesPerSecond: Double) {
        width = max(16, (s.width + 1) & ~1)
        height = max(16, (s.height + 1) & ~1)
        depth = s.depth > 8 ? 10 : 8
        self.fps = fps
        sar = s.sar
        // 画面多大要多少，再看源文件给了多少：低码率的不必多给，高的封个顶
        let base = Double(width * height) * min(fps, 60) * 0.11
        bitrate = Int(min(max(base, bytesPerSecond * 8 * 1.1, 1.5e6), max(base * 4, 1.5e6), 40e6))
        // 没写颜色的：高清按 709，标清按制式
        let hd = s.height >= 720 || s.width >= 1280, pal = s.height == 576 || s.height == 288
        func pick(_ x: Int, _ other: Int) -> Int { x == 2 || x == 0 ? other : x }
        colour = [pick(s.colour[0], hd ? 1 : pal ? 5 : 6), pick(s.colour[1], hd ? 1 : 6), pick(s.colour[2], hd ? 1 : pal ? 5 : 6)]
    }
}

#if canImport(VideoToolbox)
import CoreMedia
import VideoToolbox

/// 手机的硬件编码器。和它打交道都在它自己的一条线上，这边最多等十秒：系统那头卡住了就报错、扔掉它，下次另开一个，
/// 不陪着它一直等（播放器会一直转圈）
final class EngineHardware: EngineEncoder {
    let isHEVC: Bool
    let bitrate: Int
    private(set) var config = Data()
    private let canvas: EngineCanvas
    private var session: VTCompressionSession?
    private var queue = EngineHardware.line()
    private var last: CVPixelBuffer?
    /// 给编码器的时间只管往前走：片子里往回跳了，它不用重开
    private var stamp: Int64 = 0
    private var previous: Int64?

    private let lock = NSLock()
    private var ready: [EngineCoded] = []
    private var failure: OSStatus = noErr
    /// 第几个编码器：卡住扔掉了的那个，晚回来的不要
    private var life = 0

    init(_ canvas: EngineCanvas) throws {
        self.canvas = canvas
        isHEVC = canvas.depth > 8
        bitrate = canvas.bitrate
        // 先编一幅黑的：配置盒要等它编出东西来才知道
        try again(at: 0)
        try finish()
        _ = try take()
        guard !config.isEmpty else { throw ExternalError.unsupported("encoder") }
        last = nil
    }

    deinit { if let session { queue.async { VTCompressionSessionInvalidate(session) } } }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    private static func line() -> DispatchQueue { DispatchQueue(label: "cuven.engine.encoder", qos: .userInitiated) }
    private final class Answer<T> { var value: T? }
    /// 等了十秒还没动静
    struct Stuck: Error {}

    /// 到编码器那条线上做，等它做完
    @discardableResult
    private func wait<T>(_ body: @escaping () -> T) throws -> T {
        let done = DispatchSemaphore(value: 0), answer = Answer<T>()
        queue.async {
            answer.value = body()
            done.signal()
        }
        // 一小截一小截地等：切到后台停住的那一阵不算
        for _ in 0..<100 {
            if done.wait(timeout: .now() + 0.1) == .success, let v = answer.value { return v }
        }
        if let session { queue.async { VTCompressionSessionInvalidate(session) } }
        (session, queue) = (nil, Self.line())
        sync { (ready, failure, life) = ([], noErr, life + 1) }
        throw Stuck()
    }

    /// 这个不要了
    private func discard() throws {
        guard let s = session else { return }
        session = nil
        try wait { VTCompressionSessionInvalidate(s) }
    }

    private func opened() throws -> VTCompressionSession {
        if let session { return session }
        let s = try wait { [self] in Result { try made() } }.get()
        session = s
        return s
    }

    private func made() throws -> VTCompressionSession {
        let format = isHEVC ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let pixels: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: canvas.width, kCVPixelBufferHeightKey: canvas.height,
                                       kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(canvas.width), height: Int32(canvas.height),
                                                codecType: isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: pixels as CFDictionary, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &made)
        guard status == noErr, let s = made else { throw Failure(status: status) }
        let (primaries, transfer, matrix) = colours
        let wanted: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, false),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true),
            (kVTCompressionPropertyKey_AllowFrameReordering, false),
            (kVTCompressionPropertyKey_ProfileLevel, isHEVC ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_H264_High_AutoLevel),
            (kVTCompressionPropertyKey_AverageBitRate, bitrate),
            (kVTCompressionPropertyKey_ExpectedFrameRate, canvas.fps),
            // 关键帧只在每段开头，由外面说了算
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000),
            (kVTCompressionPropertyKey_ColorPrimaries, primaries),
            (kVTCompressionPropertyKey_TransferFunction, transfer),
            (kVTCompressionPropertyKey_YCbCrMatrix, matrix),
            (kVTCompressionPropertyKey_PixelAspectRatio, [kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: canvas.sar.0,
                                                          kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: canvas.sar.1] as CFDictionary),
            // HDR 的那几样由封装写，不要它自己往码流里添
            (kVTCompressionPropertyKey_HDRMetadataInsertionMode, kVTHDRMetadataInsertionMode_None),
        ]
        // 有的机型不认其中一两样：不认就按它自己的来
        for (key, value) in wanted { VTSessionSetProperty(s, key: key, value: value as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        return s
    }

    struct Failure: Error { var status: OSStatus }

    private var colours: (CFString, CFString, CFString) {
        let p = canvas.colour[0], t = canvas.colour[1], m = canvas.colour[2]
        return (p == 9 ? kCVImageBufferColorPrimaries_ITU_R_2020 : p == 5 ? kCVImageBufferColorPrimaries_EBU_3213
                    : p == 6 || p == 7 ? kCVImageBufferColorPrimaries_SMPTE_C : kCVImageBufferColorPrimaries_ITU_R_709_2,
                t == 16 ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : t == 18 ? kCVImageBufferTransferFunction_ITU_R_2100_HLG
                    : kCVImageBufferTransferFunction_ITU_R_709_2,
                m == 9 || m == 10 ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : m == 5 || m == 6 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4
                    : kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    }

    // MARK: 进

    func encode(_ p: VXPicture, at t: Int64, key: Bool) throws {
        guard let y = p.y, let uv = p.uv, Int(p.width) == canvas.width, Int(p.height) == canvas.height else { return }
        let bytes = canvas.depth > 8 ? 2 : 1
        try submit(at: t, key: key) { buffer in
            Self.copy(y, Int(p.y_stride), to: buffer, 0, canvas.width * bytes, canvas.height)
            Self.copy(uv, Int(p.uv_stride), to: buffer, 1, canvas.width * bytes, canvas.height / 2)
        }
    }

    func again(at t: Int64) throws {
        if let last { return try submit(last, at: t, key: true) }
        try submit(at: t, key: true) { buffer in
            for plane in 0..<2 {
                guard let to = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                let n = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
                if canvas.depth > 8 {
                    let black = UInt16(plane == 0 ? 64 : 512) << 6
                    to.bindMemory(to: UInt16.self, capacity: n / 2).update(repeating: black, count: n / 2)
                } else {
                    memset(to, plane == 0 ? 16 : 128, n)
                }
            }
        }
    }

    private static func copy(_ from: UnsafePointer<UInt8>, _ stride: Int, to buffer: CVPixelBuffer, _ plane: Int, _ width: Int, _ height: Int) {
        guard let to = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane), n = min(width, row)
        for i in 0..<min(height, CVPixelBufferGetHeightOfPlane(buffer, plane)) { memcpy(to + i * row, from + i * stride, n) }
    }

    private func submit(at t: Int64, key: Bool, _ fill: (CVPixelBuffer) -> Void) throws {
        var made: CVPixelBuffer?
        let pool = try VTCompressionSessionGetPixelBufferPool(patient())
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made else { throw ExternalError.badResponse }
        CVPixelBufferLockBaseAddress(buffer, [])
        fill(buffer)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try encode(buffer, at: t, key: key)
    }

    func encode(_ buffer: CVPixelBuffer, at t: Int64, key: Bool) throws {
        let (primaries, transfer, matrix) = colours
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        last = buffer
        try submit(buffer, at: t, key: key)
    }

    private func submit(_ buffer: CVPixelBuffer, at t: Int64, key: Bool) throws {
        let step = t - (previous ?? t)
        previous = t
        stamp += step > 0 && step < 1_000_000 ? step : Int64(1e6 / canvas.fps)
        for attempt in 0..<2 {
            let fresh = session == nil, s = try patient()
            let options = key || fresh ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let back: (OSStatus, VTEncodeInfoFlags, CMSampleBuffer?) -> Void = { [weak self, life] in self?.collect($0, $1, $2, t, life) }
            let status = try wait { [stamp] in
                VTCompressionSessionEncodeFrame(s, imageBuffer: buffer, presentationTimeStamp: CMTime(value: stamp, timescale: 1_000_000), duration: .invalid,
                                                frameProperties: options, infoFlagsOut: nil) { back($0, $1, $2) }
            }
            if status == noErr { return }
            // 切到后台时系统把编码器收走了：重开一个再试
            try discard()
            if attempt == 1 { throw Failure(status: status) }
        }
    }

    /// 在后台时开不了编码器：等一会儿再试，回到前台就好了
    private func patient() throws -> VTCompressionSession {
        for _ in 0..<40 {
            do { return try opened() } catch is Failure { Thread.sleep(forTimeInterval: 0.25) }
        }
        return try opened()
    }

    // MARK: 出

    private func collect(_ status: OSStatus, _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?, _ t: Int64, _ life: Int) {
        guard status == noErr else { return sync { if life == self.life { failure = status } } }
        guard let sample, !flags.contains(.frameDropped), let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let n = CMBlockBufferGetDataLength(block)
        var d = Data(count: n)
        guard n > 0, d.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }) == noErr else { return }
        let marks = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(marks?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if config.isEmpty, let f = CMSampleBufferGetFormatDescription(sample),
           let atoms = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let c = atoms[isHEVC ? "hvcC" : "avcC"] as? Data {
            config = c
        }
        sync { if life == self.life { ready.append(EngineCoded(t: t, key: key, data: d)) } }
    }

    func take() throws -> [EngineCoded] {
        let (out, bad) = sync { () -> ([EngineCoded], OSStatus) in
            defer { ready = []; failure = noErr }
            return (ready, failure)
        }
        guard bad == noErr else {
            try discard()
            throw Failure(status: bad)
        }
        return out
    }

    func finish() throws {
        if let session { try wait { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) } }
    }
}
#endif
#endif
