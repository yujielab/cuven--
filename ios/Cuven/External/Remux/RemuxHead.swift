import Foundation

/// 看 MP4 的文件头时读过的那几截（开头、moov、第一帧）。留着：播放器自己来要文件头时从这里给，加字幕要再理一遍时不重取；
/// 存一份在本机，下次打开同一份影片，一个字节也不用先要。长片的 moov 有好几 MB，以前每次打开都要取两遍
struct RemuxHead: Codable, Equatable, Sendable {
    struct Part: Codable, Equatable, Sendable {
        var at: Int64
        var data: Data
        var end: Int64 { at + Int64(data.count) }
    }

    /// 一共最多留这么多：再大的（十几个小时的录像）照旧每次去要
    private static let limit = 24 << 20

    /// 原文件多大：不一样就是换过了
    var size: Int64
    private(set) var parts: [Part] = []

    init(size: Int64) { self.size = size }

    var bytes: Int { parts.reduce(0) { $0 + $1.data.count } }

    mutating func keep(_ at: Int64, _ d: Data) {
        let new = Part(at: at, data: d), rest = parts.filter { $0.at < at || $0.end > new.end }
        guard !d.isEmpty, rest.reduce(d.count, { $0 + $1.data.count }) <= Self.limit else { return }
        parts = (rest + [new]).sorted { $0.at < $1.at }
    }

    /// 从 range 的开头起，手上接得上的那一截；开头就没有的是 nil
    func prefix(_ range: Range<Int64>) -> Data? {
        var out = Data(), at = range.lowerBound
        for p in parts where p.at <= at && p.end > at && at < range.upperBound {
            let s = p.data.startIndex, from = Int(at - p.at), to = Int(min(p.end, range.upperBound) - p.at)
            out.append(p.data.subdata(in: (s + from)..<(s + to)))
            at = p.at + Int64(to)
        }
        return out.isEmpty ? nil : out
    }
}

/// 存在本机的那些：按多大找，头一次读到的存起来（ExternalIndexCache）
struct RemuxHeads: Sendable {
    var find: @Sendable (Int64) -> RemuxHead?
    var save: @Sendable (RemuxHead) -> Void
}

/// 读过的记下来，记着的不再去要
final class RemuxHeadReader: RemuxSource, @unchecked Sendable {
    private let file: RemuxSource, lock = NSLock()
    private var held: RemuxHead
    private var grown = false

    init(_ file: RemuxSource, _ have: RemuxHead? = nil) {
        self.file = file
        held = have.flatMap { $0.size == file.size ? $0 : nil } ?? RemuxHead(size: file.size)
    }

    var size: Int64 { file.size }
    /// 手上的；这一次有没有去要过
    var head: RemuxHead { lock.lock(); defer { lock.unlock() }; return held }
    var isNew: Bool { lock.lock(); defer { lock.unlock() }; return grown }

    func read(_ range: Range<Int64>) async throws -> Data {
        let to = min(range.upperBound, size)
        if range.lowerBound < to, let d = head.prefix(range.lowerBound..<to), Int64(d.count) == to - range.lowerBound { return d }
        let d = try await file.read(range)
        keep(range.lowerBound, d)
        return d
    }

    private func keep(_ at: Int64, _ d: Data) {
        lock.lock(); defer { lock.unlock() }
        held.keep(at, d)
        grown = true
    }
}
