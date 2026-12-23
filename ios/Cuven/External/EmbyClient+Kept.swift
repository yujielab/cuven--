import Foundation

/// 媒体服务器的一轮：最新的一小批，加上「用过的那几部还在不在」。要几部问几部，和服务器有多大没有关系
extension EmbyClient {
    /// 一部剧的资料和有哪几季，两个一起问。没有了的是 nil
    func show(_ id: String) async throws -> ExternalShow? {
        async let info = titles([id])
        async let list = seasons(of: id)
        guard var s = try await info.lazy.compactMap(\.show).first else { return nil }
        s.seasons = try await list
        return s
    }

    /// 剧补上有哪几季：一部一个请求，最多两个同时
    func filled(_ list: [ExternalTitle]) async throws -> [ExternalTitle] {
        var out = list
        let at = list.indices.filter { list[$0].show != nil }
        for pair in stride(from: 0, to: at.count, by: 2).map({ at[$0..<min($0 + 2, at.count)] }) {
            try await withThrowingTaskGroup(of: (Int, [ExternalSeason]).self) { g in
                for i in pair { g.addTask { (i, try await self.seasons(of: list[i].key)) } }
                for try await (i, l) in g {
                    guard var s = out[i].show else { continue }
                    s.seasons = l
                    out[i] = .show(s)
                }
            }
        }
        return out
    }

    /// pins：在看、想看、下载了的（ExternalCatalog.pins）
    func news(_ have: ExternalCatalog, pins: Set<String>, roots: [ExternalRoot], limit: Int, now: Double) async throws -> ExternalNews {
        func id(_ slot: String) -> String { slot.hasPrefix("tv/") ? String(slot.dropFirst(3)) : slot }
        var n = ExternalNews()
        (n.movies, n.shows) = try await newest(in: roots, limit: limit)
        // 用过的一天核对一遍；说过没有了的那几部也再问问，说不定又放回来了
        n.whole = now - (have.checked ?? 0) > 86_400
        let gone = Set(have.gone ?? []), lack = have.missing(pins).filter { n.whole || !gone.contains($0) }, kept = n.whole ? have.used(pins) : []
        n.asked = Set(lack).union(kept)
        if !lack.isEmpty {
            n.found = try await filled(try await titles(lack.map(id)))
            n.there = Set(n.found.map(\.slot))
        }
        if !kept.isEmpty { n.there.formUnion(try await titles(kept.map(id), brief: true).map(\.slot)) }
        // 没回来的，说不定是并进了另一个条目、换了一个编号出来：取全了看里面有没有它
        let lost = n.asked.subtracting(n.there)
        if !lost.isEmpty, lost.count < 200 {
            let again = lost.isSubset(of: lack) ? n.found : try await titles(lost.map(id))
            for s in lost where again.contains(where: { t in t.movie.map { m in m.files.contains { $0.item == s || $0.source == s } } ?? false }) { n.there.insert(s) }
        }
        return n
    }
}

extension ExternalCatalog {
    /// 用过的那几部：在看、想看、下载了的，和最近点开过的
    func used(_ pins: Set<String>) -> [String] {
        movies.filter { m in m.opened != nil || pins.contains(m.key) || m.files.contains { f in f.item.map { pins.contains($0) } ?? false } }.map(\.key)
            + shows.filter { $0.opened != nil || pins.contains("tv/" + $0.key) }.map { "tv/" + $0.key }
    }
}
