// 片名索引（TitleIndex）、搜索结果怎么并成一张卡（LibrarySearch.add）、筛选菜单里的年份，和家庭视频、音乐视频不混进电影（会话 5：媒体库）
export default ({ code, cut, ok, swift }) => {
  const ls = code('Cuven/Core/LibrarySearch.swift'), st = code('Cuven/Core/Stores.swift'), xb = code('Cuven/External/ExternalBrowse.swift'), xs = code('Cuven/External/ExternalStore.swift');
  const cls = cut(ls, 'final class LibrarySearch {'), plain = s => s.replace(/@ObservationIgnored /g, '').replace(/private(\(set\))? /g, '');

  // ── 自己拍的、音乐视频 ──
  ok(/!m\.isClip else \{ continue \}/.test(cut(st, 'private func derive()')), '影片库里没有家庭视频、音乐视频');
  ok(/for m in c\.movies where m\.clip != true/.test(cut(xs, 'private func welcome()')) && /for m in c\.movies where m\.clip != true/.test(cut(xs, 'private func wanted()')), '主页那一排没有它们，也不拿它们的名字去问资料');
  ok(/if isClip\(path\) \{ return ExternalOnline\(\.init\(\), name: "", duration: nil\)/.test(cut(code('Cuven/External/ExternalStore+Online.swift'), 'func online(_ path: String, _ o: Opened)')), '在线字幕：自己拍的什么都不发');

  swift.push([['Cuven/Core/TitleText.swift'], `
    func raw(_ path: String, _ names: [String?], _ year: Int?, movie: Bool = true, season: Int? = nil) -> TitleIndex.Raw { .init(isMovie: movie, path: path, names: names, file: nil, year: year, season: season) }
    let index = TitleIndex([raw("/84", ["沙丘", "Dune"], 1984), raw("/21", ["沙丘", "Dune"], 2021), raw("/heat", ["盗火线", "Heat"], 1995), raw("/tv", ["沙丘：预言", "Dune: Prophecy"], 2024, movie: false, season: 1)])
    func find(_ s: String) -> [String] { index.find(TitleText.Query(s)).sorted { ($0.score, $1.row) > ($1.score, $0.row) }.map { index.rows[$0.row].path } }
    same(find("沙丘"), ["/84", "/21", "/tv"], "同名不同年的两部都在，一模一样的排在前面")
    same(Array(find("沙丘 2021").prefix(1)), ["/21"], "写了年份：那一年的")
    ok(!find("沙丘 2021").contains("/84"), "写了年份：别的年份的不要")
    same(find("heat"), ["/heat"], "英文名，大小写不管")
    same(find("没有这一部"), [], "没有")
    var spelled = index, known: [String: [(full: String, initials: String)]] = [:]
    spelled.spell(&known)
    same(known.count, 3, "一样的名字拼音只算一次")

    // 几处来的结果
    let m = AppModel()
    func film(_ path: String, _ title: String, _ id: Int?, _ year: Int, local: Bool = false, clip: Bool = false, score: Int = 50) -> LibrarySearch.Found {
        m.metas[path] = Meta(id: id, title: title, clip: clip)
        return .init(entry: .movie(Video(path: path)), names: TitleText.Names([title]), year: year, score: score, local: local)
    }
    func hits(_ l: [LibrarySearch.Found]...) -> [String] { let s = LibrarySearch(); for x in l { s.add(x, m) }; return s.hits.map(\\.path) }
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("/r/沙丘", "沙丘", 438631, 2021, local: true)]), ["/r/沙丘"], "编号一样：一张，用片库里的那份")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:b/1", "Dune", 438631, 2021)]), ["ext:a/1"], "编号一样、名字不一样：一张")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021), film("ext:a/2", "沙丘", 841, 1984)]).count, 2, "同名不同年：两张")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:b/9", "沙丘", nil, 2021)]), ["ext:a/1"], "一边没有编号：名字、年份一样的是一部")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:b/9", "沙丘", nil, 1984)]).count, 2, "一边没有编号、年份不一样：两张")
    same(hits([film("ext:a/1", "沙丘", 1, 2021)], [film("ext:b/1", "沙丘", 2, 2021)]).count, 2, "编号不一样：两张")
    same(hits([film("ext:a/1", "沙丘", 438631, 2021)], [film("ext:a/v", "沙丘", nil, 2021, clip: true), film("ext:a/w", "沙丘", nil, 2021, clip: true)]).sorted(), ["ext:a/1", "ext:a/v", "ext:a/w"], "自己拍的同名视频不并进电影，彼此也不并")

    same(ServerYears.recent(2026), [2026, 2025, 2024, 2023, 2022, 2021, 2020, 2019], "近几年一年一行")
    same(ServerYears.decades(2026), [2010, 2000, 1990, 1980, 1970, 1960, 1950], "再往前按年代")
    for y in 2024...2045 {
        let all = Set(ServerYears.recent(y)).union(ServerYears.decades(y).flatMap { Array($0...($0 + 9)) }).union(ServerYears.earlier)
        ok((1900...y).allSatisfy(all.contains), "\\(y) 年：哪一年都选得到")
    }
  `, `
enum FileName { static func title(_ s: String) -> String { s } }
struct Video: Hashable { var path: String }
struct Series: Hashable { var path: String, name = "" }
struct Meta { var id: Int?, title: String?, en: String? = nil, originalTitle: String? = nil, clip = false }
enum HomeEntry: Hashable { case movie(Video), series(Series); var path: String { switch self { case .movie(let v): return v.path; case .series(let s): return s.path } } }
enum ExternalShelf { ${cut(code('Cuven/External/ExternalShelf.swift'), 'static func known(')} }
final class AppModel {
    var metas: [String: Meta] = [:]
    func meta(_ v: Video) -> Meta? { metas[v.path] }
    func isClip(_ v: Video) -> Bool { metas[v.path]?.clip == true }
    func rawTitle(_ v: Video) -> String { metas[v.path]?.title ?? "" }
    func tmdbID(_ s: Series) -> Int? { nil }
}
final class LibrarySearch {
    var hits: [HomeEntry] = [], list: [Hit] = [], slots: [String: Int] = [:]
${['struct Found {', 'private struct Hit {', 'private func add('].map(m => plain(cut(cls, m))).join('\n')}
}
${cut(ls, 'struct TitleIndex:')}
${cut(xb, 'enum ServerYears {')}`]);
};
