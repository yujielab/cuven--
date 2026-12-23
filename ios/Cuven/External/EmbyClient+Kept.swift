import Foundation

/// 媒体服务器的一轮：最新的一小批，加上「用过的那几部还在不在」。要几部问几部，和服务器有多大没有关系
extension EmbyClient {
    /// 一部剧的资料和有哪几季，两个一起问。没有了的是 nil。
    /// 榜单那样拼出来的库里，列表上有、按编号问资料却是空的，季可能问得到：资料用列表上的那一份（card）。
    /// 问季的说没有这部剧，当一季都没有：真的那一份可能在别的库里，点开时再去找（ExternalStore.seasons(opening:)）
    func show(_ id: String, card: ExternalShow? = nil) async throws -> ExternalShow? {
        async let info = titles([id])
        async let list = seasons(of: id)
        let one: ExternalShow?, found: [ExternalSeason]
        do { one = try await info.lazy.compactMap(\.show).first } catch ExternalError.notFound { one = nil }
        do { found = try await list } catch ExternalError.notFound { found = [] }
        guard var s = one ?? (found.isEmpty ? nil : card) else { return nil }
        s.seasons = found
        return s
    }

    /// 剧补上有哪几季：一部一个请求，最多两个同时
    func filled(_ list: [ExternalTitle]) async throws -> [ExternalTitle] {
        var out = list
        let at = list.indices.filter { list[$0].show != nil }
        for pair in stride(from: 0, to: at.count, by: 2).map({ at[$0..<min($0 + 2, at.count)] }) {
            try await withThrowingTaskGroup(of: (Int, [ExternalSeason]).self) { g in
                for i in pair {
                    g.addTask {
                        // 其中一个条目是空的，不耽误别的
                        do { return (i, try await self.seasons(of: list[i].key)) } catch ExternalError.notFound { return (i, []) }
                    }
                }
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
    func news(_ have: ExternalCatalog, pins: Set<String>, roots: [ExternalRoot], fresh: Fresh? = nil, limit: Int, now: Double) async throws -> ExternalNews {
        func id(_ slot: String) -> String { slot.hasPrefix("tv/") ? String(slot.dropFirst(3)) : slot }
        var n = ExternalNews()
        (n.movies, n.shows) = try await newest(fresh ?? .roots(roots), limit: limit)
        // 用过的一天核对一遍；说过没有了的那几部也再问问，说不定又放回来了
        n.whole = now - (have.checked ?? 0) > 86_400
        let gone = Set(have.gone ?? [])
        var lack = have.missing(pins).filter { n.whole || !gone.contains($0) }, kept = n.whole ? have.used(pins) : []
        // 一部要一个请求的：一轮只问这么多，缺着的先，核对的抽几部。没轮到的不算没有了
        if loose { lack = Array(lack.prefix(30)); kept = Array(kept.shuffled().prefix(10)) }
        n.asked = Set(lack).union(kept)
        if !lack.isEmpty {
            n.found = try await filled(try await titles(lack.map(id)))
            n.there = Set(n.found.map(\.slot))
        }
        if !kept.isEmpty { n.there.formUnion(try await titles(kept.map(id), brief: true).map(\.slot)) }
        // 没回来的，说不定是并进了另一个条目、换了一个编号出来：取全了看里面有没有它
        let lost = n.asked.subtracting(n.there)
        if !lost.isEmpty, lost.count < 200, !loose {
            let again = lost.isSubset(of: lack) ? n.found : try await titles(lost.map(id))
            func holds(_ l: [ExternalTitle], _ s: String) -> Bool { l.contains { t in t.movie.map { m in m.files.contains { $0.item == s || $0.source == s } } ?? false } }
            for s in lost where holds(again, s) { n.there.insert(s) }
            // Jellyfin 10.8：看着的片子多了一个版本，打头的换了编号，拿旧的问不到。按片名找到同一部、里面有它的换过去；只找几部
            if kind == .jellyfin {
                for s in lost.subtracting(n.there).sorted().prefix(3) {
                    guard let m = have.movie(s), m.clip != true else { continue }
                    let l = try await matching([ExternalWanted(isMovie: true, tmdb: m.tmdb, names: [m.title, m.original].compactMap { $0 }, year: m.year)], in: roots, full: true)
                    if holds(l, s) { n.there.insert(s); n.found += l.filter { holds([$0], s) } }
                }
            }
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
