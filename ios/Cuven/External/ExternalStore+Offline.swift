import Foundation

/// 没有网时，用户自己服务器上下载好的那几部靠什么列出来、放的时候片头片尾在哪儿（OfflineKit 在下载时叫这里抄一份）
extension ExternalStore {
    /// 清单里的那一条，和按编号问来的资料。服务器的地址、口令不在里面
    func entry(of path: String) -> (title: ExternalTitle, fact: Meta?)? {
        guard let id = ExternalPath.server(of: path), server(id) != nil, let c = catalogs[id] else { return nil }
        let one = ExternalPath.tv(path).map { t in c.show(t.show).map { ExternalTitle.show($0) } }
            ?? ExternalPath.split(path).map { c.movie(String($0.1.prefix { $0 != "~" })).map { ExternalTitle.movie($0) } }
        guard let t = one ?? nil else { return nil }
        return (t, ExternalShelf.known(t.tmdb).flatMap { book.meta(t.isMovie ? .movie : .tv, $0, english: ContentLanguage.current != nil) })
    }

    /// 存着的清单没了（清过缓存）：下载好的先照抄下来的那一条放回去，没有网也列得出来、标得了看过没有。
    /// 连上以后照旧重读一遍，服务器上没有了的那时再去掉。WebDAV 的清单是全的，清单在就以它为准
    func refill() {
        // 先看好哪几台有清单：WebDAV 的放回第一部以后就算有了，第二部也得放
        let listed = Set(catalogs.keys)
        for c in OfflineKit.shared.cards.values where c.owner == user {
            guard let t = c.title, let id = c.path.flatMap({ ExternalPath.server(of: $0) }), let s = server(id), s.kind.isMediaServer || !listed.contains(id) else { continue }
            var all = catalogs[id] ?? ExternalCatalog()
            guard t.isMovie ? all.movie(t.key) == nil : all.show(t.key) == nil, all.gone?.contains(t.slot) != true else { continue }
            all.put(t, now: 0)
            catalogs[id] = all
            let kind: ExternalBook.Kind = t.isMovie ? .movie : .tv
            if let f = c.fact, let n = ExternalShelf.known(t.tmdb), book.meta(kind, n, english: false) == nil { book.put(f, kind, n) }
        }
    }

    /// 下载好的那一份：片头、片尾、章节也存在旁边（ExternalCopy.stream）。服务器说没有的存一份空的，不再问
    func keepMarks(_ path: String) async {
        guard !DemoData.enabled, let dir = Precache.shared.folder(of: path), !ExternalCopy.hasMarks(in: dir), let film = ExternalCopy.load(in: dir),
              let item = film.item, let s = ExternalPath.server(of: path).flatMap({ server($0) }), s.kind.isMediaServer, !needsHand(s.id),
              let list = try? await media(s, { try await $0.chapters(of: item, source: film.source) }), Precache.shared.folder(of: path) == dir else { return }
        film.keep(marks: list, in: dir)
    }
}
