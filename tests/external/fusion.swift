// 两层合成（ios/Cuven/External/Engine/EngineFusion.swift）怎么测（fusion.mjs 驱动）。编码器换成无损的 HEVC，放出来的一个点都不差。
// Linux 上，解码器换成翻参照的 —— 送来的每一片都要和参照对得上、先后不乱、从关键帧开始，画面从 ffmpeg 解好的文件里拿；
// 合成用的就是 App 里那个着色器（当 C++ 编的，soft/fusion.cpp）。Mac 上是真的（FusionHardware）：系统的解码器和显卡
#if canImport(CuvenVx)
import CuvenVx
import Foundation
#if canImport(VideoToolbox)
import CoreVideo
import Metal
#endif

struct Broken: Error {}

/// 测试里的开关，和看到的
final class FusionWatcher: @unchecked Sendable {
    static let shared = FusionWatcher()
    private let lock = NSLock()
    /// 参照在哪儿；第几次交去解的时候解码器没了；头一幅、第几幅合不成；开不了工
    var reference = "", lose: Set<Int> = [], broken = 0, dead = false
    private var faults: [String] = [], decodes = 0, composes = 0, alone = 0, sessions = 0, held = 0
    var watch: FusionWatch?

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    func set(_ c: [String: Any]) {
        sync {
            (reference, lose, broken, dead) = (c["ref"] as? String ?? "", Set(c["lose"] as? [Int] ?? []), c["broken"] as? Int ?? 0, c["dead"] as? Bool ?? false)
            (faults, decodes, composes, alone, sessions, held, watch) = ([], 0, 0, 0, 0, 0, nil)
        }
    }

    var report: [String: Any] {
        sync { ["faults": Array(faults.prefix(8)), "decodes": decodes, "composes": composes, "alone": alone, "sessions": sessions, "held": held, "failed": watch?.failure ?? NSNull(), "speed": min(watch?.speed ?? 0, 1e6)] }
    }

    func fault(_ s: String) { sync { faults.append(s) } }
    func began() { sync { sessions += 1 } }
    func bare() { sync { alone += 1 } }
    func holding(_ n: Int) { sync { held = max(held, n) } }
    /// 交去解一次；回这一次解码器还在不在
    func decode() -> Bool { sync { decodes += 1; return !lose.contains(decodes) } }
    func compose() -> Bool { sync { composes += 1; return composes != broken } }
}

/// 套在外面的一层：数几次从头解起、手上最多压几帧，照吩咐弄坏
final class MeddledStage: FusionStage {
    private let real: FusionStage, watcher = FusionWatcher.shared
    private var held: Set<Int> = [], isFresh = true

    init(_ make: () throws -> FusionStage) throws {
        guard !watcher.dead else { throw Broken() }
        real = try make()
    }

    func reset() { (held, isFresh) = ([], true); real.reset() }
    func decode(_ id: Int, _ base: FusionUnit, _ extra: FusionUnit?) throws {
        if isFresh { watcher.began() }
        isFresh = false
        if extra == nil { watcher.bare() }
        held.insert(id)
        watcher.holding(held.count)
        try real.decode(id, base, extra)
        if !watcher.decode() { throw EngineFusion.Lost() }
    }
    func compose(_ id: Int, _ recipe: FusionRecipe?, at t: Int64, key: Bool) throws -> Bool {
        held.remove(id)
        guard watcher.compose() else { throw Broken() }
        return try real.compose(id, recipe, at: t, key: key)
    }
    func drop(_ id: Int) throws { held.remove(id); try real.drop(id) }
}

@_silgen_name("cuven_sets") private func cuven_sets(_ width: Int32, _ height: Int32, _ out: UnsafeMutablePointer<UInt8>, _ sizes: UnsafeMutablePointer<Int32>)
@_silgen_name("cuven_picture") private func cuven_picture(_ y: UnsafePointer<UInt8>, _ uv: UnsafePointer<UInt8>, _ strideY: Int32, _ strideC: Int32, _ width: Int32, _ height: Int32, _ key: Int32, _ number: Int32, _ out: UnsafeMutablePointer<UInt8>) -> Int32

#if !canImport(VideoToolbox)
@_silgen_name("cuven_fuse") private func cuven_fuse(_ p: UnsafePointer<UnsafeRawPointer?>, _ width: Int32, _ height: Int32, _ layered: Int32)

/// 顶替 VideoToolbox 和显卡的
final class SoftStage: FusionStage {
    private struct Reference: Decodable {
        struct Frame: Decodable { var crc: Int; var type: Int }
        var width: Int, height: Int, base: String, extra: String, rank: [Int], layers: [[Frame]]
    }

    private let setup: FusionSetup, ref: Reference, watcher = FusionWatcher.shared
    private let files: [FileHandle]
    private let index: [[Int: Int]]
    /// 从头解起以后，上一帧是参照里的第几帧（解码的先后）；增强层的
    private var last: Int?, lastExtra: Int?
    /// 上一幅出去的是显示的第几幅
    private var shown = -1
    private var waiting: [Int: (frame: Int, layered: Bool)] = [:]

    init(_ setup: FusionSetup) throws {
        self.setup = setup
        ref = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: URL(fileURLWithPath: watcher.reference)))
        files = try [ref.base, ref.extra].map { try FileHandle(forReadingFrom: URL(fileURLWithPath: $0)) }
        index = ref.layers.map { l in Dictionary(l.enumerated().map { ($1.crc, $0) }, uniquingKeysWith: { a, _ in a }) }
        guard setup.width == ref.width, setup.height == ref.height else { throw Broken() }
        for l in [setup.base, setup.extra] where !Set(l.map(\.type)).isSuperset(of: [32, 33, 34]) { watcher.fault("参数集不齐") }
    }

    func reset() { (last, lastExtra, shown, waiting) = (nil, nil, -1, [:]) }

    private func find(_ layer: Int, _ u: FusionUnit) -> Int? {
        let i = index[layer][RemuxCRC.crc32(u.data[...])]
        if i == nil { watcher.fault("第 \(layer) 层有一帧不认得：\(u.data.count) 字节，类型 \(u.type)") }
        return i
    }

    func decode(_ id: Int, _ base: FusionUnit, _ extra: FusionUnit?) throws {
        guard let i = find(0, base) else { return }
        if let last {
            // 中间只能少了参考不到前面的那几帧
            if i <= last || !ref.layers[0][(last + 1)..<max(i, last + 1)].allSatisfy({ [8, 9].contains($0.type) }) { watcher.fault("第 \(last) 帧后面来了第 \(i) 帧") }
        } else if !base.isKey { watcher.fault("从第 \(i) 帧解起，它不是关键帧") }
        last = i
        if let extra, let j = find(1, extra) {
            if j != i { watcher.fault("第 \(i) 帧配了增强层的第 \(j) 帧") }
            if let l = lastExtra {
                if j <= l || !ref.layers[1][(l + 1)..<max(j, l + 1)].allSatisfy({ [8, 9].contains($0.type) }) { watcher.fault("增强层第 \(l) 帧后面来了第 \(j) 帧") }
            } else if !extra.isKey { watcher.fault("增强层从第 \(j) 帧解起，它不是关键帧") }
            lastExtra = j
        } else { lastExtra = nil }
        waiting[id] = (i, extra != nil)
    }

    private func leave(_ id: Int) throws -> (frame: Int, layered: Bool) {
        guard let w = waiting.removeValue(forKey: id) else { watcher.fault("没交去解的一帧"); throw Broken() }
        let rank = ref.rank[w.frame]
        if rank <= shown { watcher.fault("第 \(shown) 幅后面出了第 \(rank) 幅") }
        shown = rank
        return w
    }

    func drop(_ id: Int) throws { _ = try leave(id) }

    func compose(_ id: Int, _ recipe: FusionRecipe?, at t: Int64, key: Bool) throws -> Bool {
        let w = try leave(id), rank = ref.rank[w.frame], n = ref.width * ref.height
        func picture(_ f: FileHandle, _ size: Int) throws -> Data {
            try f.seek(toOffset: UInt64(rank * size))
            return try f.read(upToCount: size) ?? Data()
        }
        let base = try picture(files[0], n * 3), extra = w.layered ? try picture(files[1], n * 3 / 4) : Data(count: 16), tables = FusionTables(recipe)
        guard base.count == n * 3, !w.layered || extra.count == n * 3 / 4 else { throw Broken() }
        var y = [UInt16](repeating: 0, count: n), uv = [UInt16](repeating: 0, count: n / 2)
        base.withUnsafeBytes { b in extra.withUnsafeBytes { e in y.withUnsafeMutableBytes { oy in uv.withUnsafeMutableBytes { oc in
            tables.curves.withUnsafeBytes { a in tables.parts.withUnsafeBytes { b2 in tables.mixes.withUnsafeBytes { c in tables.bounds.withUnsafeBytes { d in tables.residual.withUnsafeBytes { r in
                let all: [UnsafeRawPointer?] = [b.baseAddress, e.baseAddress, UnsafeRawPointer(oy.baseAddress), UnsafeRawPointer(oc.baseAddress), a.baseAddress, b2.baseAddress, c.baseAddress, d.baseAddress, r.baseAddress]
                cuven_fuse(all, Int32(ref.width), Int32(ref.height), w.layered ? 1 : 0)
            } } } } }
        } } } }
        try y.withUnsafeBytes { py in
            try uv.withUnsafeBytes { pc in
                var p = VXPicture()
                (p.width, p.height, p.depth) = (Int32(ref.width), Int32(ref.height), 10)
                (p.y, p.uv) = (py.baseAddress!.assumingMemoryBound(to: UInt8.self), pc.baseAddress!.assumingMemoryBound(to: UInt8.self))
                (p.y_stride, p.uv_stride) = (Int32(ref.width * 2), Int32(ref.width * 2))
                try setup.encoder.encode(p, at: t, key: key)
            }
        }
        return true
    }
}
#endif

/// 无损的 10 位 HEVC。像硬件的那样晚几幅才出来
final class ExactEncoder: EngineEncoder {
    let isHEVC = true
    let config: Data
    let bitrate = 40_000_000
    private let canvas: EngineCanvas
    private var number = 0, last: Data?, ready: [EngineCoded] = [], isDone = false
    private static let late = 3

    init(_ canvas: EngineCanvas) throws {
        self.canvas = canvas
        var out = [UInt8](repeating: 0, count: 4096), sizes = [Int32](repeating: 0, count: 3), at = 0
        cuven_sets(Int32(canvas.width), Int32(canvas.height), &out, &sizes)
        let sets = sizes.map { n -> RemuxBytes in defer { at += Int(n) }; return RemuxBytes(Array(out[at..<at + Int(n)])) }
        config = RemuxHEVC.build(try RemuxHEVC.sps(sets[1]), zip([32, 33, 34], sets).map { (type: $0, sets: [$1]) }, nalLength: 4)
    }

    func encode(_ p: VXPicture, at t: Int64, key: Bool) throws {
        guard let y = p.y, let uv = p.uv, Int(p.width) == canvas.width, Int(p.height) == canvas.height, p.depth == 10 else { throw ExternalError.badResponse }
        number = key ? 0 : number + 1
        var out = Data(count: (canvas.width + 32) * (canvas.height + 32) * 3 + 256)
        let n = out.withUnsafeMutableBytes { cuven_picture(y, uv, p.y_stride, p.uv_stride, p.width, p.height, key ? 1 : 0, Int32(number), $0.baseAddress!.assumingMemoryBound(to: UInt8.self) + 4) }
        for i in 0..<4 { out[i] = UInt8(truncatingIfNeeded: n >> Int32(24 - 8 * i)) }
        ready.append(EngineCoded(t: t, key: key, data: out.prefix(Int(n) + 4)))
        if key { last = ready[ready.count - 1].data }
        isDone = false
    }

    #if canImport(VideoToolbox)
    func encode(_ buffer: CVPixelBuffer, at t: Int64, key: Bool) throws {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var p = VXPicture()
        (p.width, p.height, p.depth) = (Int32(CVPixelBufferGetWidth(buffer)), Int32(CVPixelBufferGetHeight(buffer)), 10)
        (p.y, p.uv) = (CVPixelBufferGetBaseAddressOfPlane(buffer, 0).map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) }, CVPixelBufferGetBaseAddressOfPlane(buffer, 1).map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) })
        (p.y_stride, p.uv_stride) = (Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)), Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)))
        try encode(p, at: t, key: key)
    }
    #endif

    func again(at t: Int64) throws {
        guard let last else { throw ExternalError.badResponse }
        number = 0
        ready.append(EngineCoded(t: t, key: true, data: last))
    }

    func take() throws -> [EngineCoded] {
        let n = isDone ? ready.count : max(0, ready.count - Self.late)
        defer { ready.removeFirst(n) }
        return Array(ready.prefix(n))
    }

    func finish() throws { isDone = true }
}
#endif
