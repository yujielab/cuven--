import Foundation
public protocol Hashing { associatedtype Digest: Sequence where Digest.Element == UInt8; static func hash(data: Data) -> Digest }
/// 测试用：只要不同的内容得出不同的值
func mix(_ d: Data, _ n: Int) -> [UInt8] {
    var out: [UInt8] = []
    for k in 0..<(n / 8) { var h: UInt64 = 0xcbf29ce484222325 &+ UInt64(k) &* 0x9E3779B97F4A7C15; for b in d { h = (h ^ UInt64(b)) &* 0x100000001b3 }; h ^= h >> 29; for i in 0..<8 { out.append(UInt8(truncatingIfNeeded: h >> UInt64(i * 8))) } }
    return out
}
public enum SHA256: Hashing { public static func hash(data: Data) -> [UInt8] { mix(data, 32) } }
public enum Insecure { public enum MD5: Hashing { public static func hash(data: Data) -> [UInt8] { mix(data, 16) } } }
