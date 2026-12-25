// WebDAV、文件夹里没有片名的不拿去认（ExternalStore.wanted），和从旧版本升级上来的人：以前认好的片名、封面不能丢
import { shelfKit } from './external.mjs';

export default ({ code, cut, ok, swift }) => {
  const xs = code('Cuven/External/ExternalStore.swift'), plain = s => s.replace(/private /g, ''), { types } = shelfKit({ code, cut });
  ok(/if force \|\| old \|\| age > least \{ sync\(s\) \}/.test(cut(xs, 'func refresh(pulled')) && /!s\.kind\.isMediaServer && catalogs\[s\.id\]\.map \{ \$0\.naming != ExternalNaming\.version \} \?\? false/.test(cut(xs, 'func refresh(pulled')), '认名字的规矩换了：马上重新收一遍，不等六小时');
  ok(/let href = o\.file\.href \?\? ExternalPath\.split\(path\)\.flatMap \{ webdavFile\(\$0\.0, \$0\.1\)\?\.href \}/.test(cut(code('Cuven/External/ExternalStore+Online.swift'), 'func online(_ path: String, _ o: Opened)')), '下载在本机的那一份：也认得出是手机拍的，不去找字幕');

  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalShelf.swift', 'Cuven/Core/TitleText.swift'], `await upgrade()`, `
    enum ExternalNaming { static let version = 3 }
    @MainActor final class ExternalCloud { static let shared = ExternalCloud(); var agreed = false }
    enum DiskCache { static func remove(_ f: String) {} }
    @MainActor final class Store {
        static let syncFile = "x"
        var servers: [ExternalServer] = [], catalogs: [String: ExternalCatalog] = [:], book = ExternalBook()
        var given: [(server: ExternalServer, catalog: ExternalCatalog)] = []
        func server(_ id: String?) -> ExternalServer? { servers.first { $0.id == id } }
        func saveBook() {}
        ${plain(cut(xs, 'private struct Title: Hashable'))}
        ${plain(cut(xs, 'private func wanted()'))}
        ${plain(cut(xs, 'private func prune()'))}
        func posters() -> [String] {
            let s = ExternalShelf.build(servers.compactMap { s in catalogs[s.id].map { (server: s, catalog: $0) } }, book: book, english: false)
            return s.videos.compactMap { s.metas[$0.path] }.filter { $0.poster != nil }.compactMap(\\.title).sorted()
        }
    }
    @MainActor static func upgrade() {
        let nas = ExternalServer(id: "nas00001", kind: .webdav, name: "NAS", base: "http://nas/dav", username: "u")
        func movie(_ k: String, _ t: String, _ y: Int?, bare: Bool? = nil) -> ExternalMovie {
            ExternalMovie(key: k, title: t, year: y, files: [ExternalFile(key: k, name: t + ".mkv", size: 5_000_000_000, container: "mkv", modified: nil)], bare: bare)
        }
        let s = Store(), now = Date().timeIntervalSince1970
        s.servers = [nas]
        // 旧版本存着的清单：没记是按第几版规矩认的，也没有 bare
        s.catalogs = [nas.id: ExternalCatalog(movies: [movie("a", "沙丘", 2021), movie("b", "流浪地球", nil), movie("c", "手机备份", nil), movie("d", "还没问过的", nil)])]
        for (t, y, id) in [("沙丘", 2021, 438631), ("流浪地球", nil, 535167), ("手机备份", nil, 7)] as [(String, Int?, Int)] {
            s.book.name(.movie, t, y, is: id, now: now)
            var m = Meta(id: id, title: t); m.poster = "/p"; m.logoChecked = true
            s.book.put(m, .movie, id)
        }
        ok(s.wanted().names.isEmpty, "旧清单：重新收过以前，一个名字都不拿去认")
        s.prune(); s.prune()
        same(s.posters(), ["手机备份", "沙丘", "流浪地球"], "旧清单：收拾册子以后，以前认好的封面都还在"); same(s.book.named.count, 3, "认好的片名也在")
        // 按新规矩重新收过
        s.catalogs[nas.id] = ExternalCatalog(movies: [movie("a", "沙丘", 2021), movie("b", "流浪地球", nil), movie("c", "手机备份", nil, bare: true), movie("d", "还没问过的", nil)], naming: ExternalNaming.version)
        same(s.wanted().names.filter { s.book.wantsName($0.kind, $0.title, $0.year, now: now) }.map(\\.title), ["还没问过的"], "重新收过：认好的不再问，没问过的才问，没有片名的不问")
        s.prune()
        same(s.posters(), ["沙丘", "流浪地球"], "没有片名的：以前拿文件夹名认出来的那张也不留")
    }`, types]);
};
