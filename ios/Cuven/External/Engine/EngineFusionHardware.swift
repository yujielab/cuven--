#if canImport(CuvenVx) && canImport(VideoToolbox)
import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// 两层合成在真机上怎么做：两层各开一个硬件解码器，显卡照配方合成一幅（EngineFusion.metal），原地交给硬件编码器，中间不来回拷。
/// 三样各忙各的：这条线上只等显卡，解码器在后面几帧、编码器在前面几帧
final class FusionHardware: FusionStage {
    /// 着色器在哪个库里；测试程序里没有 App 那个，自己编
    static var library: (MTLDevice) throws -> MTLLibrary? = { $0.makeDefaultLibrary() }

    struct Failure: Error { var what: String }

    private let setup: FusionSetup
    private let base: FusionDecoder, extra: FusionDecoder
    private let device: MTLDevice, commands: MTLCommandQueue, pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache, pool: CVPixelBufferPool
    /// 有增强层的是哪几帧
    private var layered: Set<Int> = []
    /// 上一幅用的那几张表：配方没变就接着用
    private var tables: (recipe: FusionRecipe?, buffers: [MTLBuffer])?
    /// 编码器手上最多压几幅（4K 的一幅 24 MB）
    private var most = 6

    init(_ setup: FusionSetup) throws {
        self.setup = setup
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue(), let shader = try Self.library(device)?.makeFunction(name: "fusionCompose") else {
            throw Failure(what: "metal")
        }
        (self.device, self.commands) = (device, commands)
        pipeline = try device.makeComputePipelineState(function: shader)
        var cache: CVMetalTextureCache?, pool: CVPixelBufferPool?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        CVPixelBufferPoolCreate(nil, nil, Self.pixels(setup.width, setup.height), &pool)
        guard let cache, let pool else { throw Failure(what: "memory") }
        (self.cache, self.pool) = (cache, pool)
        base = FusionDecoder(setup.base, width: setup.width, height: setup.height)
        extra = FusionDecoder(setup.extra, width: setup.width / 2, height: setup.height / 2)
    }

    /// 10 位、亮度一面色度一面、解码器显卡编码器都认的那种
    fileprivate static func pixels(_ width: Int, _ height: Int) -> CFDictionary {
        [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
         kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as [CFString: Any] as CFDictionary
    }

    func reset() {
        base.reset()
        extra.reset()
        layered = []
        CVMetalTextureCacheFlush(cache, 0)
    }

    func decode(_ id: Int, _ unit: FusionUnit, _ other: FusionUnit?) throws {
        base.decode(id, unit)
        guard let other else { return }
        layered.insert(id)
        extra.decode(id, other)
    }

    /// 等它解完再丢：一路跳过去的时候，手上也只有那几帧
    func drop(_ id: Int) throws { _ = try pictures(id) }

    private func pictures(_ id: Int) throws -> (CVPixelBuffer?, CVPixelBuffer?) {
        let below = try base.picture(id)
        return (below, layered.remove(id) == nil ? nil : try extra.picture(id))
    }

    func compose(_ id: Int, _ recipe: FusionRecipe?, at t: Int64, key: Bool) throws -> Bool {
        // 每一幅的都及时放掉：攒着的话画面的内存一直不还
        try autoreleasepool {
            let (below, above) = try pictures(id)
            guard let below else { return false }
            let out = try blank()
            try draw(below, above, recipe, out)
            try setup.encoder.encode(out, at: t, key: key)
            return true
        }
    }

    /// 合好的放哪儿。编码器手上压满了就等它编完一幅
    private func blank() throws -> CVPixelBuffer {
        var naps = 0
        while true {
            var made: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, [kCVPixelBufferPoolAllocationThresholdKey: most] as CFDictionary, &made)
            if let made { return made }
            guard status == kCVReturnWouldExceedAllocationThreshold else { throw Failure(what: "memory \(status)") }
            Thread.sleep(forTimeInterval: 0.002)
            naps += 1
            // 等了半秒一幅也没还：它就是要多压几幅
            if naps % 250 == 0 {
                guard most < 16 else { throw EngineHardware.Stuck() }
                most += 2
            }
        }
    }

    // MARK: 显卡

    private func draw(_ below: CVPixelBuffer, _ above: CVPixelBuffer?, _ recipe: FusionRecipe?, _ out: CVPixelBuffer) throws {
        let w = setup.width, h = setup.height, tables = try buffers(recipe)
        // 没有增强层的，那两格拿基础层占着，不会去读
        let inputs = [try texture(below, 0, w, h), try texture(below, 1, w / 2, h / 2)] + (try above.map { [try texture($0, 0, w / 2, h / 2), try texture($0, 1, w / 4, h / 4)] } ?? [])
        let outputs = [try texture(out, 0, w, h, writes: true), try texture(out, 1, w / 2, h / 2, writes: true)]
        let all = inputs + (above == nil ? inputs : []) + outputs
        // 切到后台时显卡不让用：等一会儿，回到前台就好了；一直不行的（画中画）是合不下去了
        for attempt in 0..<16 {
            guard let c = commands.makeCommandBuffer(), let e = c.makeComputeCommandEncoder() else { throw Failure(what: "metal") }
            e.setComputePipelineState(pipeline)
            for (i, t) in all.enumerated() { e.setTexture(CVMetalTextureGetTexture(t), index: i) }
            var on: UInt32 = above == nil ? 0 : 1
            e.setBytes(&on, length: 4, index: 0)
            for (i, b) in tables.enumerated() { e.setBuffer(b, offset: 0, index: i + 1) }
            let n = pipeline.threadExecutionWidth
            e.dispatchThreads(MTLSize(width: w / 2, height: h / 2, depth: 1), threadsPerThreadgroup: MTLSize(width: n, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / n), depth: 1))
            e.endEncoding()
            c.commit()
            c.waitUntilCompleted()
            if c.status == .completed { return }
            guard (c.error as? MTLCommandBufferError)?.code == .notPermitted, attempt < 15 else { throw c.error ?? Failure(what: "metal") }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Failure(what: "background")
    }

    private func texture(_ b: CVPixelBuffer, _ plane: Int, _ width: Int, _ height: Int, writes: Bool = false) throws -> CVMetalTexture {
        guard CVPixelBufferGetWidthOfPlane(b, plane) >= width, CVPixelBufferGetHeightOfPlane(b, plane) >= height else { throw EngineFusion.Unfit() }
        let usage = [kCVMetalTextureUsage: (writes ? MTLTextureUsage.shaderWrite : .shaderRead).rawValue] as CFDictionary
        var made: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, usage, plane == 0 ? .r16Unorm : .rg16Unorm, width, height, plane, &made)
        guard let made, CVMetalTextureGetTexture(made) != nil else { throw Failure(what: "texture \(status)") }
        return made
    }

    private func buffers(_ recipe: FusionRecipe?) throws -> [MTLBuffer] {
        if let tables, tables.recipe == recipe { return tables.buffers }
        let t = FusionTables(recipe)
        func buffer<T>(_ a: [T]) throws -> MTLBuffer {
            guard let b = a.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { throw Failure(what: "memory") }
            return b
        }
        let made = [try buffer(t.curves), try buffer(t.parts), try buffer(t.mixes), try buffer(t.bounds), try buffer(t.residual)]
        tables = (recipe, made)
        return made
    }
}

/// 一层一个解码器。只按普通的 HEVC 解：杜比那几样不告诉它。
/// 和它打交道都在它自己的线上：系统那头卡住了，这边等一阵就不等了，不陪着它
private final class FusionDecoder: @unchecked Sendable {
    private let width: Int, height: Int
    private let queue = DispatchQueue(label: "cuven.engine.decoder", qos: .userInitiated, autoreleaseFrequency: .workItem)

    // 下面三样只在 queue 上碰
    private var sets: [RemuxParameterSet]
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    private let ready = NSCondition()
    /// 解好了、还没来拿的；解坏了的那一帧是 nil
    private var done: [Int: Result<CVPixelBuffer?, Error>] = [:]
    /// 第几次从头解起：以前的那些晚回来的不要
    private var life = 0

    init(_ sets: [RemuxParameterSet], width: Int, height: Int) {
        self.sets = sets.filter { (32...34).contains($0.type) }
        (self.width, self.height) = (width, height)
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    func reset() {
        ready.lock()
        life += 1
        done = [:]
        ready.unlock()
        // 换个地方解就重开一个：里面留着的参考帧和新的接不上
        queue.async { [self] in close() }
    }

    private func close() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
    }

    private func answer(_ id: Int, _ life: Int, _ r: Result<CVPixelBuffer?, Error>) {
        ready.lock()
        if life == self.life { done[id] = r }
        ready.broadcast()
        ready.unlock()
    }

    /// 这一帧解出来的画面，还没好就等着；解不出来的是 nil
    func picture(_ id: Int) throws -> CVPixelBuffer? {
        ready.lock()
        defer { ready.unlock() }
        // 一小截一小截地等，一共十秒：切到后台停住的那一阵不算
        var left = 100
        while left > 0 {
            if let r = done.removeValue(forKey: id) { return try r.get() }
            if !ready.wait(until: Date(timeIntervalSinceNow: 0.1)) { left -= 1 }
        }
        throw EngineHardware.Stuck()
    }

    func decode(_ id: Int, _ u: FusionUnit) {
        ready.lock()
        let life = self.life
        ready.unlock()
        queue.async { [self] in
            do { try submit(id, u, life) } catch { answer(id, life, .failure(error)) }
        }
    }

    private func submit(_ id: Int, _ u: FusionUnit, _ life: Int) throws {
        if merge(u.sets) || format == nil {
            let f = try described()
            if let s = session, !VTDecompressionSessionCanAcceptFormatDescription(s, formatDescription: f) {
                VTDecompressionSessionWaitForAsynchronousFrames(s)
                close()
            }
            format = f
        }
        guard let format else { return }
        let s = try opened(format), n = u.data.count
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block, u.data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }) == noErr else {
            throw FusionHardware.Failure(what: "memory")
        }
        var time = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(id), timescale: 1000), decodeTimeStamp: .invalid), size = n
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &time,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { throw FusionHardware.Failure(what: "sample") }
        let status = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sample, flags: ._EnableAsynchronousDecompression, infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            self?.answer(id, life, Self.result(status, image))
        }
        if status != noErr {
            answer(id, life, Self.result(status, nil))
            if Self.isLost(status) { close() }
        }
    }

    private static func isLost(_ s: OSStatus) -> Bool { [kVTInvalidSessionErr, kVTVideoDecoderMalfunctionErr, kVTVideoDecoderNotAvailableNowErr].contains(s) }

    /// 解码器让系统收走了的，从关键帧重来；只是这一帧坏了的，跳过它
    private static func result(_ status: OSStatus, _ image: CVImageBuffer?) -> Result<CVPixelBuffer?, Error> {
        status == noErr ? .success(image) : isLost(status) ? .failure(EngineFusion.Lost()) : .success(nil)
    }

    private func opened(_ format: CMVideoFormatDescription) throws -> VTDecompressionSession {
        if let session { return session }
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: FusionHardware.pixels(width, height),
                                                  outputCallback: nil, decompressionSessionOut: &made)
        // 在后台时开不了：和让系统收走了的一样，过一会儿再来
        guard status == noErr, let made else { throw EngineFusion.Lost() }
        session = made
        return made
    }

    /// 跟着画面来的参数集：和手上的一样就不动。回变了没有
    private func merge(_ new: [RemuxParameterSet]) -> Bool {
        var changed = false
        for s in new where !sets.contains(where: { $0.type == s.type && $0.data.array == s.data.array }) {
            let id = RemuxVideoTrack.parameterID(hevc: true, s.type, s.data)
            sets.removeAll { $0.type == s.type && RemuxVideoTrack.parameterID(hevc: true, $0.type, $0.data) == id }
            sets.append(s)
            changed = true
        }
        return changed
    }

    private func described() throws -> CMVideoFormatDescription {
        let all = sets.sorted { $0.type < $1.type }.map { $0.data.array }, sizes = all.map(\.count)
        // 一块连着的内存里依次放着，指针才都有效
        let flat = all.flatMap { $0 }
        var made: CMFormatDescription?
        let status = flat.withUnsafeBufferPointer { p -> OSStatus in
            var at = 0
            let pointers = sizes.map { n -> UnsafePointer<UInt8> in defer { at += n }; return p.baseAddress! + at }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: all.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                       nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &made)
        }
        guard status == noErr, let made else { throw FusionHardware.Failure(what: "parameter sets \(status)") }
        return made
    }
}
#endif
