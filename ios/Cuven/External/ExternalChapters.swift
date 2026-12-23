import Foundation

/// 章节写进 HLS 主列表（苹果的「com.apple.hls.chapters」）：列表里一行指到一份 JSON，由本机代理给。只写名字和时刻
enum ExternalChapters {
    static let file = "chapters.json"

    /// 片头片尾的标记不算章节；只有一章等于没分
    static func shown(_ list: [ExternalChapter]) -> [ExternalChapter] {
        var out: [ExternalChapter] = []
        for c in list.filter({ $0.kind == .chapter && $0.start.isFinite && $0.start >= 0 }).sorted(by: { $0.start < $1.start }) where out.last.map({ c.start - $0.start >= 0.5 }) ?? true { out.append(c) }
        return out.count > 1 ? out : []
    }

    /// 主列表里加那一行。没有章节的原样
    static func mark(_ master: String, _ list: [ExternalChapter]) -> String {
        guard !shown(list).isEmpty else { return master }
        var lines = master.components(separatedBy: "\n")
        lines.insert("#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.hls.chapters\",URI=\"\(file)\"", at: min(1, lines.count))
        return lines.joined(separator: "\n")
    }

    static func json(_ list: [ExternalChapter], duration: Double?) -> Data {
        let all = shown(list)
        func ms(_ t: Double) -> Double { (t * 1000).rounded() / 1000 }
        let out = all.enumerated().map { i, c -> [String: Any] in
            var one: [String: Any] = ["chapter": i + 1, "start-time": ms(c.start)]
            let end = i + 1 < all.count ? all[i + 1].start : duration ?? 0
            if end > c.start { one["duration"] = ms(end - c.start) }
            let name = c.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            one["titles"] = [["language": "und", "title": name.isEmpty ? L("第 \(i + 1) 章") : name]]
            return one
        }
        return (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])) ?? Data("[]".utf8)
    }
}
