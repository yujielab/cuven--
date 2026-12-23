import Foundation

/// 播放器要问用户自己那台服务器的两件事：分成几个文件的影片有哪几段，这一份的片头、片尾、章节在哪儿。
/// 都只在放的时候问一次，没问成就当没有
@MainActor
private enum ExternalAsked {
    /// 影片在片库里的路径 → 几段。同一部接着放、从头放，不再问
    static var parts: [String: (at: Date, parts: ExternalParts)] = [:]
}

extension ExternalStore {
    /// 分成几个文件的影片（CD1、CD2）：按先后排好的几段。没分段的、没问成的是 nil
    func parts(of path: String) async -> ExternalParts? {
        await waitReady()
        guard let (id, key) = ExternalPath.split(path), ExternalPath.tv(path) == nil, let s = servers.first(where: { $0.id == id }), s.kind.isMediaServer else { return nil }
        let item = String(key.prefix { $0 != "~" })
        guard let film = catalogs[id]?.movie(item) ?? guests[ExternalPath.file(id, item)]?.movie, film.parts ?? 0 > 1 else { return nil }
        if let have = ExternalAsked.parts[path], Date().timeIntervalSince(have.at) < 3600 { return have.parts }
        // 选的是哪个版本，就是哪个版本的几段（Emby 上每个版本各是一个条目）
        let own = film.files.first { $0.key == key }?.item ?? item
        guard let list = try? await media(s, { try await $0.parts(of: own) }), list.count > 1 else { return nil }
        // 自己那一段照旧用片库里的路径：进度、下载认的都是它
        let all = ExternalParts(film: path, list.map { p in
            (path: [own, item].contains(p.file.key) ? path : ExternalPath.file(id, p.file.key), name: p.file.name, length: p.length)
        })
        ExternalAsked.parts[path] = (Date(), all)
        return all
    }

    /// 是某一部的后面几段：不是单独的一部电影，不收进片库
    func isPart(_ path: String) -> Bool {
        ExternalAsked.parts.contains { film, x in film != path && x.parts.parts.contains { $0.path == path } }
    }

    /// 这一季放完了接哪一季：服务器上的下一季（特别篇不接）。清单里没有的是 nil
    func season(after path: String) -> String? {
        guard let t = ExternalPath.tv(path), let n = t.season, n > 0,
              let next = catalogs[t.server]?.show(t.show)?.seasons.filter({ $0.number > n && $0.count > 0 }).min(by: { $0.number < $1.number }) else { return nil }
        return ExternalPath.season(t.server, t.show, next.number)
    }
}

extension ExternalPlayback {
    /// 正在放的这一份的片头、片尾、章节。取流时给了的直接用，没给的问一次
    func chapters(_ path: String) async -> [ExternalChapter] {
        guard let o = opened(path) else { return [] }
        if !o.stream.chapters.isEmpty { return o.stream.chapters }
        guard o.client != nil, let item = o.stream.item, let s = ExternalStore.shared.servers.first(where: { $0.id == ExternalPath.server(of: path) }) else { return [] }
        // Emby 4.10 起取流时就给：没给就是没有。下载好的那一份没存，照问
        if s.kind == .emby, o.stream.url?.isFileURL != true, s.version?.compare("4.10", options: .numeric) != .orderedAscending { return [] }
        let source = o.stream.source
        do {
            let list = try await ExternalStore.shared.media(s) { try await $0.chapters(of: item, source: source) }
            // 会话 2 的 setChapters(_:) 合进来以后打开：章节写进给系统播放器的列表
            // setChapters(list)
            return list
        } catch {
            Perf.log("external: no chapters (\(ExternalStore.plain(error).code))")
            return []
        }
    }
}
