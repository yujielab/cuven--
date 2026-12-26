// Linux 上没有 VideoToolbox：测「解开重新编码」那条路时用这个顶上。
// 每个宏块都是 I_PCM（原样的采样），不压缩，所以先缩成四分之一大小。出来的是正经的 H.264，ffmpeg 解得开，能一帧一帧对画面
#if canImport(CuvenVx) && !canImport(VideoToolbox)
import CuvenVx
import Foundation

final class PlainEncoder: EngineEncoder {
    let isHEVC = false
    let config: Data
    let bitrate = 8_000_000
    private let canvas: EngineCanvas
    private let shrink: Int, columns: Int, rows: Int
    private var number = 0
    private var last: Data?
    private var ready: [EngineCoded] = []

    private struct Bits {
        var out: [UInt8] = [], byte: UInt8 = 0, n = 0
        mutating func u(_ count: Int, _ v: Int) { for i in stride(from: count - 1, through: 0, by: -1) { byte = byte << 1 | UInt8(v >> i & 1); n += 1; if n == 8 { out.append(byte); byte = 0; n = 0 } } }
        mutating func ue(_ v: Int) { let w = Int.bitWidth - (v + 1).leadingZeroBitCount; u(w - 1, 0); u(w, v + 1) }
        mutating func zeros() { while n != 0 { u(1, 0) } }
        mutating func stop() { u(1, 1); zeros() }
    }

    init(_ canvas: EngineCanvas) throws {
        self.canvas = canvas
        shrink = max(1, canvas.width / 320)
        columns = max(1, canvas.width / shrink / 16)
        rows = max(1, canvas.height / shrink / 16)
        var s = Bits()
        s.u(8, 66); s.u(8, 0xC0); s.u(8, 40)
        s.ue(0); s.ue(12); s.ue(2); s.ue(1); s.u(1, 0)           // frame_num 16 位，显示的先后 = 解码的先后
        s.ue(columns - 1); s.ue(rows - 1); s.u(1, 1); s.u(1, 1); s.u(1, 0); s.u(1, 0)
        s.stop()
        var p = Bits()
        p.ue(0); p.ue(0); p.u(1, 0); p.u(1, 0); p.ue(0); p.ue(0); p.ue(0); p.u(1, 0); p.u(2, 0)
        p.ue(0); p.ue(0); p.ue(0); p.u(1, 1); p.u(1, 0); p.u(1, 0)
        p.stop()
        config = try RemuxAVC.build(sps: [RemuxBytes([0x67] + Self.escape(s.out))], pps: [RemuxBytes([0x68] + Self.escape(p.out))], ext: [], nalLength: 4)
    }

    private static func escape(_ d: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], zeros = 0
        out.reserveCapacity(d.count + d.count / 64)
        for b in d {
            if zeros >= 2, b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    func encode(_ p: VXPicture, at t: Int64, key: Bool) throws {
        guard let y = p.y, let uv = p.uv, Int(p.width) == canvas.width, Int(p.height) == canvas.height, p.depth == 8 else { throw ExternalError.badResponse }
        var d = Data(capacity: columns * rows * 384)
        for r in 0..<rows {
            for c in 0..<columns {
                for j in 0..<16 { for i in 0..<16 { d.append(y[(r * 16 + j) * shrink * Int(p.y_stride) + (c * 16 + i) * shrink]) } }
                for plane in 0..<2 { for j in 0..<8 { for i in 0..<8 { d.append(uv[(r * 8 + j) * shrink * Int(p.uv_stride) + (c * 8 + i) * shrink * 2 + plane]) } } }
            }
        }
        last = d
        put(d, t, key)
    }

    func again(at t: Int64) throws {
        put(last ?? Data((0..<columns * rows).flatMap { _ in [UInt8](repeating: 16, count: 256) + [UInt8](repeating: 128, count: 128) }), t, true)
    }

    private func put(_ d: Data, _ t: Int64, _ key: Bool) {
        if key { number = 0 } else { number = (number + 1) & 0xFFFF }
        var s = Bits()
        s.ue(0); s.ue(7); s.ue(0); s.u(16, number)
        if key { s.ue(0) }
        if key { s.u(2, 0) } else { s.u(1, 0) }
        s.ue(0); s.ue(1)
        for m in 0..<columns * rows {
            s.ue(25)
            s.zeros()
            s.out.append(contentsOf: d[d.startIndex + m * 384..<d.startIndex + (m + 1) * 384])
        }
        s.stop()
        let nal = [key ? 0x65 : 0x41] + Self.escape(s.out)
        var out = Data((0..<4).map { UInt8(truncatingIfNeeded: nal.count >> (24 - 8 * $0)) })
        out.append(contentsOf: nal)
        ready.append(EngineCoded(t: t, key: key, data: out))
    }

    func take() throws -> [EngineCoded] { defer { ready = [] }; return ready }
    func finish() throws {}
}
#endif

#if canImport(CuvenVx)
import CuvenVx
import Foundation
#if canImport(VideoToolbox)
import CoreVideo
#endif

/// 编码器外面套一层：正等着它的记下来
final class WatchedEncoder: EngineEncoder {
    private let real: EngineEncoder
    init(_ real: EngineEncoder) { self.real = real }
    var isHEVC: Bool { real.isHEVC }
    var config: Data { real.config }
    var bitrate: Int { real.bitrate }
    func encode(_ p: VXPicture, at t: Int64, key: Bool) throws { try doing.during("编码") { try real.encode(p, at: t, key: key) } }
    #if canImport(VideoToolbox)
    func encode(_ buffer: CVPixelBuffer, at t: Int64, key: Bool) throws { try doing.during("编码") { try real.encode(buffer, at: t, key: key) } }
    #endif
    func again(at t: Int64) throws { try doing.during("编码") { try real.again(at: t) } }
    func take() throws -> [EngineCoded] { try real.take() }
    func finish() throws { try doing.during("等编完") { try real.finish() } }
}
#endif
