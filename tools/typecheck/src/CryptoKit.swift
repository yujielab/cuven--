import Foundation
public protocol Hashing { associatedtype Digest: Sequence where Digest.Element == UInt8; static func hash(data: Data) -> Digest }
/// 测试用：只要不同的内容得出不同的值
func mix(_ d: Data, _ n: Int) -> [UInt8] {
    var out: [UInt8] = []
    for k in 0..<(n / 8) { var h: UInt64 = 0xcbf29ce484222325 &+ UInt64(k) &* 0x9E3779B97F4A7C15; for b in d { h = (h ^ UInt64(b)) &* 0x100000001b3 }; h ^= h >> 29; for i in 0..<8 { out.append(UInt8(truncatingIfNeeded: h >> UInt64(i * 8))) } }
    return out
}
/// 这个是真的：交给云端的影片列表（ExternalPoolList.top）两边要算得一样
public enum SHA256: Hashing {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

    public static func hash(data: Data) -> [UInt8] {
        func r(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19], m = [UInt8](data)
        let bits = UInt64(m.count) * 8
        m.append(0x80)
        while m.count % 64 != 56 { m.append(0) }
        for i in (0..<8).reversed() { m.append(UInt8(truncatingIfNeeded: bits >> UInt64(i * 8))) }
        for at in stride(from: 0, to: m.count, by: 64) {
            var w: [UInt32] = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(m[at + i * 4 + $1]) } }, v = h
            for i in 16..<64 {
                let a = w[i - 15], b = w[i - 2]
                w.append(w[i - 16] &+ (r(a, 7) ^ r(a, 18) ^ (a >> 3)) &+ w[i - 7] &+ (r(b, 17) ^ r(b, 19) ^ (b >> 10)))
            }
            for i in 0..<64 {
                let e = v[4], a = v[0]
                let x = v[7] &+ (r(e, 6) ^ r(e, 11) ^ r(e, 25)) &+ ((e & v[5]) ^ (~e & v[6])) &+ k[i] &+ w[i]
                let y = (r(a, 2) ^ r(a, 13) ^ r(a, 22)) &+ ((a & v[1]) ^ (a & v[2]) ^ (v[1] & v[2]))
                v = [x &+ y, a, v[1], v[2], v[3] &+ x, e, v[5], v[6]]
            }
            h = zip(h, v).map { $0 &+ $1 }
        }
        return h.flatMap { x in (0..<4).reversed().map { UInt8(truncatingIfNeeded: x >> UInt32($0 * 8)) } }
    }
}
public enum Insecure { public enum MD5: Hashing { public static func hash(data: Data) -> [UInt8] { mix(data, 16) } } }
