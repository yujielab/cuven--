// tests/webdav.mjs 编出来跑的：认名字、读列表、整棵收、（有服务器时）连真的
//   webdav offline <tests/webdav>                      名字表、文件夹表、各家的回应、假服务器
//   webdav speed                                       两万个文件、五千项的一个文件夹
//   webdav live <地址> <用户名> <密码> <单子.json>        真的服务器
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// FileName.swift 里要的替身
func L(_ s: String) -> String { s }
func L(_ s: String, _ context: String) -> String { s }
enum L10n { static let isEnglish = false; static func monthDay(_ d: Date) -> String { "" } }

typealias Entry = WebDAVClient.Entry

final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var pass = 0, fail = 0
    func ok(_ c: Bool, _ name: String, _ extra: @autoclosure () -> Any = "") {
        lock.lock(); defer { lock.unlock() }
        if c { pass += 1 } else { fail += 1; print("✗", name, "\(extra())".prefix(1500)) }
    }
}
let tally = Tally()
func ok(_ c: Bool, _ name: String, _ extra: @autoclosure () -> Any = "") { tally.ok(c, name, extra()) }
func same<T: Equatable>(_ a: T, _ b: T, _ name: String) { tally.ok(a == b, name, "\n   得到 \(a)\n   应是 \(b)") }
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
func read(_ dir: String, _ file: String) -> String { (try? String(contentsOfFile: dir + "/" + file, encoding: .utf8)) ?? "" }

/// 抛的是哪一种错
func problem(_ body: () async throws -> Void) async -> ExternalError? {
    do { try await body(); return nil } catch { return error as? ExternalError ?? .unsupported("\(error)") }
}

// MARK: - 名字表

func write(_ title: String, _ original: String?, _ year: Int?, _ tmdb: Int?) -> String {
    (title.isEmpty ? "-" : title) + (original.map { " | \($0)" } ?? "") + (year.map { " y\($0)" } ?? "")
}

func names(_ dir: String) {
    var n = 0
    for l in read(dir, "names.txt").components(separatedBy: "\n") where !l.hasPrefix("# ") {
        guard let r = l.range(of: " => ") else { continue }
        n += 1
        let name = String(l[..<r.lowerBound]), want = l[r.upperBound...].trimmingCharacters(in: .whitespaces)
        let x = ExternalNaming.read(name), p = x.parsed
        var got = write(p.title, x.original, p.year, nil)
        if let s = p.season { got += " s\(s)" }
        if let e = p.episode { got += " e\(e)" + (p.episodeEnd.map { "-\($0)" } ?? "") }
        if let t = p.tmdb { got += " tmdb\(t)" }
        if let t = p.imdb { got += " \(t)" }
        same(got, want, "名字：\(name)")
        same(ExternalNaming.parse(name), p, "parse 和 read 说的一样")
        // 同一个名字拆成 NFD（Mac 存的）读出来一样
        same(ExternalNaming.parse(name.decomposedStringWithCanonicalMapping), p, "NFD：\(name)")
    }
    ok(n >= 300, "名字表有三百多条", n)
}

// MARK: - 文件夹表

func expand(_ s: String) -> [String] {
    guard let m = s.range(of: ".."), let a = s.range(of: "{", options: .backwards, range: s.startIndex..<m.lowerBound), let b = s.range(of: "}", range: m.upperBound..<s.endIndex),
          let x = Int(s[a.upperBound..<m.lowerBound]), let y = Int(s[m.upperBound..<b.lowerBound]), x <= y else { return [s] }
    let width = s[a.upperBound] == "0" ? s[a.upperBound..<m.lowerBound].count : 0
    return (x...y).map { n in s[..<a.lowerBound] + String(repeating: "0", count: max(0, width - String(n).count)) + String(n) + s[b.upperBound...] }
}

func file(_ path: String, _ size: Int64? = 3_000_000_000, _ modified: String? = nil) -> Entry {
    Entry(href: WebDAVClient.encode(path), path: path, name: String(path[path.index(after: path.lastIndex(of: "/")!)...]), isFolder: false, size: size, modified: modified)
}

func ranges(_ l: [Int]) -> String {
    var out: [String] = [], i = 0
    while i < l.count {
        var j = i
        while j + 1 < l.count, l[j + 1] == l[j] + 1 { j += 1 }
        out.append(i == j ? "\(l[i])" : "\(l[i])-\(l[j])")
        i = j + 1
    }
    return out.joined(separator: ",")
}

func lines(_ m: [ExternalMovie], _ s: [ExternalShow]) -> [String] {
    m.map { "M " + write($0.title, $0.original, $0.year, nil) + ($0.tmdb.map { " tmdb\($0)" } ?? "") + " x\($0.files.count)" }
        + s.map { "S " + write($0.title, $0.original, $0.year, nil) + ($0.tmdb.map { " tmdb\($0)" } ?? "") + $0.seasons.map { " s\($0.number):" + ranges($0.episodes.map(\.number)) }.joined() }
}

/// 写给片库接口的文件名：交给 webdav.mjs，拿 Worker 真的那段代码读一遍
func dump(_ movies: [ExternalMovie], _ shows: [ExternalShow]) {
    func line(_ o: [String: Any]) { if let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) { print("NAME\t" + String(decoding: d, as: UTF8.self)) } }
    for m in movies { for (n, f) in m.files.enumerated() { line(["name": f.name, "title": m.title, "original": m.original ?? "", "year": m.year.map(String.init) ?? "", "tv": false, "first": n == 0, "bare": m.bare == true]) } }
    // 看不出是片子的（bare）不拿去问
    for s in shows where s.bare != true { for n in s.seasons { for e in n.episodes.prefix(3) { line(["name": e.file.name, "title": s.title, "original": s.original ?? "", "year": s.year.map(String.init) ?? "", "tv": true]) } } }
}

/// 哪份清单都得守的规矩
func sound(_ movies: [ExternalMovie], _ shows: [ExternalShow], _ title: String, names: Bool = true) {
    let keys = movies.flatMap { $0.files.map(\.key) } + shows.flatMap { $0.seasons.flatMap { $0.episodes.map(\.file.key) } }
    ok(Set(keys).count == keys.count, "\(title)：一个文件只收一次")
    ok(Set(movies.map(\.key)).count == movies.count && Set(shows.map(\.key)).count == shows.count, "\(title)：编号不重")
    for m in movies { ok(!m.files.isEmpty && m.key == m.files[0].key && !m.title.isEmpty && m.original != m.title, "\(title)：电影的编号是头一份的", m) }
    if names { for m in movies where m.year != nil { for f in m.files { same(FileName.year(f.name), m.year, "\(title)：App 从文件名里读到的年份「\(f.name)」") } } }
    for s in shows {
        ok(!s.title.isEmpty && !s.seasons.isEmpty && Set(s.seasons.map(\.number)).count == s.seasons.count, "\(title)：季不重", s.title)
        for n in s.seasons {
            let l = n.episodes.map(\.number)
            ok(n.count == l.count && l == l.sorted() && Set(l).count == l.count && !l.isEmpty, "\(title)：集号从小到大、不重", l)
        }
    }
}

func layouts(_ dir: String) {
    var n = 0
    for block in read(dir, "layouts.txt").components(separatedBy: "\n== ").dropFirst() {
        let l = block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let title = l.first, let cut = l.firstIndex(of: "=>") else { ok(false, "文件夹表写坏了", block.prefix(80)); continue }
        n += 1
        var roots: [String] = [], entries: [Entry] = []
        for x in l[1..<cut] {
            if x.hasPrefix("@ ") { roots.append(String(x.dropFirst(2))); continue }
            let p = x.components(separatedBy: " = ")
            let size: Int64? = p.count < 2 ? 3_000_000_000 : p[1] == "?" ? nil : Int64((Double(p[1].dropLast()) ?? 0) * (p[1].hasSuffix("G") ? 1e9 : 1e6))
            entries += expand(p[0]).map { file($0.hasPrefix("/") ? $0 : "/dav/" + $0, size) }
        }
        if roots.isEmpty { roots = ["/dav"] }
        entries.sort { $0.path < $1.path }
        let (m, s) = ExternalNaming.build(entries, roots: roots)
        same(lines(m, s).sorted(), l[(cut + 1)...].sorted(), "文件夹：\(title)")
        sound(m, s, title)
        dump(m, s)
        // 服务器给的次序会变：收出来的（连同编号）得一样，不然看到哪儿了就对不上了
        let (m2, s2) = ExternalNaming.build(entries.reversed(), roots: roots)
        ok(m2 == m && s2 == s, "倒着给也一样：\(title)", lines(m2, s2))
    }
    ok(n >= 40, "文件夹表有四十多种", n)
    // 名字表里的每个影片单独放在分类里
    for l in read(dir, "names.txt").components(separatedBy: "\n") where !l.hasPrefix("# ") {
        guard let r = l.range(of: " => "), !l[..<r.lowerBound].contains("/") else { continue }
        let name = String(l[..<r.lowerBound])
        guard ExternalNaming.isVideo(name) else { continue }
        let (m, s) = ExternalNaming.build([file("/dav/电影/" + name)], roots: ["/dav"])
        sound(m, s, name)
        dump(m, s)
    }

    // 表里的名字随便放进随便的文件夹
    let names = read(dir, "names.txt").components(separatedBy: "\n").filter { !$0.hasPrefix("# ") }.compactMap { $0.components(separatedBy: " => ").first }.filter { !$0.isEmpty && !$0.contains("/") }
    let folders = ["电影", "剧集", "Season 1", "第二季", "Specials", "动漫", "合集", "漫长的季节 (2023)", "Dune (2021)", "Disc 1", "4K", "下载", "A", "【01】", "三体", "2024"]
    var dice = Dice()
    for _ in 0..<150 {
        var l: [Entry] = [], seen: Set<String> = []
        for _ in 0..<(1 + dice.roll(30)) {
            let up = (0..<dice.roll(4)).map { _ in dice.roll(3) > 0 ? folders[dice.roll(folders.count)] : names[dice.roll(names.count)].replacingOccurrences(of: ".mkv", with: "") }
            let name = names[dice.roll(names.count)]
            let e = file("/dav/" + (up + [ExternalNaming.isVideo(name) ? name : name + [".mkv", ".mp4", ".srt"][dice.roll(3)]]).joined(separator: "/"), dice.roll(5) == 0 ? nil : 100_000_000 + Int64(dice.roll(9000)) * 1_000_000)
            if seen.insert(e.path).inserted { l.append(e) }
        }
        let (m, s) = ExternalNaming.build(l, roots: ["/dav"])
        sound(m, s, "随便放的", names: false)
        for i in l.indices.reversed() { l.swapAt(i, dice.roll(i + 1)) }
        let (m2, s2) = ExternalNaming.build(l, roots: ["/dav"])
        ok(m2 == m && s2 == s, "随便放的：打乱了也一样", l.map(\.path))
    }
}

/// 每次一样的随机数
struct Dice {
    var seed: UInt64 = 7
    mutating func roll(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
}

// MARK: - 各家服务器的回应

func fixtures(_ dir: String) {
    func data(_ f: String) -> Data { (try? Data(contentsOf: URL(fileURLWithPath: dir + "/fixtures/" + f))) ?? Data() }
    let when = "2024-05-06T07:08:09Z"
    // 同一个文件夹，各家的写法
    for (f, folder) in [("alist.xml", "/dav/影视"), ("caddy.xml", "/dav/影视"), ("synology.xml", "/dav/影视"), ("nextcloud.xml", "/remote.php/dav/files/alice/影视"),
                        ("jianguoyun.xml", "/dav/影视"), ("iis.xml", "/dav/影视"), ("a-prefix.xml", "/dav/影视"), ("default-ns.xml", "/dav/影视"),
                        ("raw.xml", "/dav/影视"), ("sloppy.xml", "/dav/影视"), ("relative.xml", "/dav/影视"),
                        ("rclone.xml", "/影视"), ("wsgidav.xml", "/影视"), ("apache.xml", "/dav/影视"), ("nginx.xml", "/dav/影视"), ("lighttpd.xml", "/dav/影视")] {
        do {
            let place = WebDAVClient.Place(href: WebDAVClient.encode(folder) + "/", path: folder)
            let l = WebDAVClient.entries(try WebDAVXML.parse(data(f)), in: place).sorted { $0.name < $1.name }
            same(l.map(\.name), ["100% Wolf & a+b #1.mkv", "沙丘2 (2024).mkv", "电影"], "\(f)：名字")
            same(l.map(\.path), l.map { folder + "/" + $0.name }, "\(f)：路径")
            same(l.map(\.isFolder), [false, false, true], "\(f)：文件夹")
            if f == "relative.xml" { same(l.map(\.size), [nil, nil, nil], "\(f)：没说大小"); same(l.map(\.modified), [nil, nil, nil], "\(f)：没说日期") }
            else {
                let real = ["rclone.xml", "wsgidav.xml", "apache.xml", "nginx.xml", "lighttpd.xml"].contains(f)
                same(l.map(\.size), [123, real ? 4_096_000 : 4_000_000_000, nil], "\(f)：大小")
                same(l.prefix(2).map(\.modified), [when, when], "\(f)：日期")
            }
            // 拼出来的地址解开以后还是那个名字，而且是个正经的 URL
            for e in l {
                ok(URL(string: "http://h" + e.href) != nil && !e.href.contains(" ") && !e.href.contains("#") && !e.href.contains("?") && e.href.utf8.allSatisfy { $0 < 128 }, "\(f)：地址能拿去请求", e.href)
                same(e.href.split(separator: "/").last?.removingPercentEncoding, e.name, "\(f)：地址解开就是名字")
            }
        } catch { ok(false, "\(f)：读得出来", error) }
    }

    // 不是列表的、断了的：抛错，不能当成空文件夹
    let whole = String(decoding: data("alist.xml"), as: UTF8.self)
    for (s, name) in [("", "空的"), ("<html><body>Sign in</body></html>", "网页"), ("<!DOCTYPE html><html></html>", "带 DOCTYPE 的网页"), ("not xml", "不是 XML"),
                      (String(whole.prefix(whole.count / 2)), "只有半截"), ("<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"><D:response>", "没收尾"),
                      ("<?xml version=\"1.0\"?><!DOCTYPE m [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;\">]><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/&b;</D:href></D:response></D:multistatus>", "实体展开"),
                      ("<?xml version=\"1.0\"?><!DOCTYPE m [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/&x;</D:href></D:response></D:multistatus>", "外部实体")] {
        do { let l = try WebDAVXML.parse(Data(s.utf8)); ok(false, "\(name)：该抛错", l) } catch { ok(error as? ExternalError == .badResponse, "\(name)：badResponse", error) }
    }
    same(try? WebDAVXML.parse(Data("<D:multistatus xmlns:D=\"DAV:\"/>".utf8)).count, 0, "空的列表是空的，不是错")

    // 声明、编码、处理指令乱写的：Linux 上的 XMLParser 见了会崩，得先拦下来
    func one(_ head: String, _ href: String, _ tail: String = "") -> String {
        head + "<D:multistatus xmlns:D=\"DAV:\"><D:response>\(tail)<D:href>\(href)</D:href></D:response></D:multistatus>"
    }
    for (head, name) in [("", "没有声明"), ("<?xml?>", "空的声明"), ("<?x?>", "空的处理指令"), ("<?xml version=\"1.0\" encoding=\"8\"?>", "没有的编码"), ("<?xml version=\"1.0\" encoding=\"utf-9\"?>", "写错的编码"),
                         ("\n\n<?xml version=\"1.0\"?>\n", "前面有空行"), ("\u{FEFF}<?xml version=\"1.0\"?>", "带 BOM"), ("<!-- <a> --><?p q?>", "注释和处理指令")] {
        same((try? WebDAVXML.parse(Data(one(head, "/dav/影").utf8)))?.map(\.href), ["/dav/影"], "\(name)：照样读得出来")
    }
    for (href, tail, want) in [("/a", "<?x?>", "/a"), ("/a & b", "", "/a & b"), ("/a &amp; b &#65;", "", "/a & b A"), ("/a&nbsp;b", "", "/a&nbsp;b"), ("<![CDATA[/a & <b>.mkv]]>", "", "/a & <b>.mkv"),
                               ("<![CDATA[/a & <?b?>.mkv]]>", "<!-- <?x -->", "/a & <?b?>.mkv"), ("/a\u{1}b", "", "/ab"), ("/a&#1;b", "", "/ab"), ("/a\u{0}b", "", "/ab")] {
        same((try? WebDAVXML.parse(Data(one("", href, tail).utf8)))?.map(\.href), [want], "名字里乱七八糟的：\(want)")
    }
    var bytes = Data(one("<?xml version=\"1.0\" encoding=\"GB2312\"?>", "/dav/@@.mkv").utf8)
    if let r = bytes.range(of: Data("@@".utf8)) { bytes.replaceSubrange(r, with: [0xB5, 0xE7, 0xD3, 0xB0]) }
    same((try? WebDAVXML.parse(bytes))?.map(\.href), ["/dav/电影.mkv"], "GB2312 的老服务器")
    for (at, name) in [("D:href", "标签名"), ("xmlns", "属性名"), ("DAV:", "命名空间")] {
        var b = Data(one("<?xml version=\"1.0\" encoding=\"8\"?>", "/a").utf8)
        if let r = b.range(of: Data(at.utf8)) { b.replaceSubrange(r.lowerBound..<(r.lowerBound + 2), with: [0xFA, 0x3A]) }
        ok(((try? WebDAVXML.parse(b)) ?? []).count <= 1, "\(name)里有坏字节：不崩")
    }

    // 日期
    for (s, want) in [("Mon, 06 May 2024 07:08:09 GMT", when), ("Monday, 06-May-24 07:08:09 GMT", when), ("Mon May  6 07:08:09 2024", when), ("2024-05-06T07:08:09Z", when),
                      ("2024-05-06T07:08:09.123456Z", when), ("2024-05-06T15:08:09+08:00", when), ("Mon, 06 May 2024 02:08:09 -0500", when), ("2024-05-06", "2024-05-06T00:00:00Z"),
                      ("Thu, 29 Feb 2024 23:59:60 GMT", "2024-02-29T23:59:59Z"), ("2024-01-01T01:00:00+08:00", "2023-12-31T17:00:00Z"),
                      ("Mon, 01 Jan 0001 00:00:00 GMT", nil), ("Mon, 01 Jan 1601 00:00:00 GMT", nil), ("Thu, 01 Jan 1970 00:00:00 GMT", nil), ("", nil), ("yesterday", nil), ("99999999999999999999", nil)] as [(String, String?)] {
        same(WebDAVXML.date(s), want, "日期：\(s)")
    }
}

func addresses() {
    func at(_ s: String, _ folder: String? = nil, literal: Bool = false) -> [String] {
        WebDAVClient.locate(s, in: folder.map { .init(href: WebDAVClient.encode($0) + "/", path: $0) }, literal: literal).map { [$0.path, $0.href] } ?? []
    }
    same(at("/dav/a%20b.mkv"), ["/dav/a b.mkv", "/dav/a%20b.mkv"], "编码过的")
    same(at("http://nas:5244/dav/%E5%BD%B1"), ["/dav/影", "/dav/%E5%BD%B1"], "完整的 URL")
    same(at("https://nas"), ["/", "/"], "只有主机")
    same(at("/dav/影 视?#.mkv"), ["/dav/影 视?#.mkv", "/dav/%E5%BD%B1%20%E8%A7%86%3F%23.mkv"], "没编码的")
    same(at("/dav/50%.mkv"), ["/dav/50%.mkv", "/dav/50%25.mkv"], "单独一个百分号")
    same(at("/dav/a+b.mkv"), ["/dav/a+b.mkv", "/dav/a+b.mkv"], "加号就是加号")
    same(at("/dav/50%20off.mkv", literal: true), ["/dav/50%20off.mkv", "/dav/50%2520off.mkv"], "整份都没编码时 % 就是 %")
    same(at("b.mkv", "/dav/影"), ["/dav/影/b.mkv", "/dav/%E5%BD%B1/b.mkv"], "相对地址")
    same(at("/dav/Caf\u{65}\u{301}.mkv"), ["/dav/Café.mkv", "/dav/Cafe%CC%81.mkv"], "NFD：认人用 NFC，请求用原样")
    ok(Array(at("/dav/Cafe%CC%81.mkv").first?.utf8 ?? "".utf8) == Array("/dav/Café.mkv".utf8), "NFD：路径真的合成了一个码点")
    same(at("/dav/%B5%E7%D3%B0"), ["/dav/电影", "/dav/%B5%E7%D3%B0"], "GBK 的老服务器")
    same(at("/dav/../etc/passwd"), [], "往上跳的不收")
    same(at("/dav/%2e%2e/etc"), [], "编码过的往上跳也不收")
    same(at("/dav/a%00b"), [], "空字符不收")
    same(at("//dav///x//"), ["/dav/x", "//dav///x//"], "多出来的斜杠")
    same(at(""), ["/", "/"], "空的是根")
    // 路径里带「/」以外的特殊字符：来回编解码
    for s in ["空 格", "井#号", "问?号", "百%分", "加+号", "和&号", "撇'号", "分;号", "冒:号", "艾@特", "等=号", "逗,号", "表情🎬", "引\"号", "反\\斜", "尖<>", "竖|", "波~浪", "叹!号", "星*号", "美$元", "[方]", "{花}", "^`"] {
        let p = "/dav/" + s
        same(at(WebDAVClient.encode(p)), [p.precomposedStringWithCanonicalMapping, WebDAVClient.encode(p)], "来回：\(s)")
    }
    same(WebDAVClient.nextPage("<https://dav.jianguoyun.com/dav/%25e5%25bd%25b1/?mk=ABC%3D%3D&x=1>; rel=\"next\""), "mk=ABC%3D%3D&x=1", "坚果云的下一页")
    same(WebDAVClient.nextPage("</dav/>; rel=\"prev\", </dav/?mk=2>;rel=next"), "mk=2", "几个 Link 挑 next")
    same(WebDAVClient.nextPage("</dav/style.css>; rel=preload"), nil, "别的 Link 不是下一页")
}

// MARK: - 假服务器

/// 目录树放在内存里的一台 WebDAV
final class Fake: ExternalTransport, @unchecked Sendable {
    struct Node { var name: String; var size: Int64?; var modified = "Mon, 06 May 2024 07:08:09 GMT"; var folder = false }
    private let lock = NSLock()
    private var tree: [String: [Node]] = [:]
    /// 这条路径第几次来：回什么状态、带什么头。nil = 照常
    var reply: (@Sendable (_ path: String, _ turn: Int) -> (Int, [String: String])?)?
    /// 列表怎么写地址（进来的是解码过的路径，文件夹结尾带 /）
    var href: @Sendable (String) -> String = { WebDAVClient.encode($0) }
    /// 整个回应换成别的
    var body: (@Sendable (String) -> Data?)?
    var broken: (@Sendable (String) -> Error?)?
    var wait = 0.0
    private var turns: [String: Int] = [:]
    private(set) var log: [String] = []
    private var open = 0
    private(set) var peak = 0
    private(set) var odd: [String] = []

    init(_ paths: [String]) { for p in paths { add(p) } }

    func add(_ path: String, size: Int64 = 3_000_000_000) {
        let parts = path.split(separator: "/").map(String.init)
        var at = ""
        for (i, p) in parts.enumerated() {
            let folder = i < parts.count - 1 || path.hasSuffix("/")
            let here = at.isEmpty ? "/" : at
            if !(tree[here] ?? []).contains(where: { $0.name == p }) { tree[here, default: []].append(Node(name: p, size: folder ? nil : size, folder: folder)) }
            at += "/" + p
            if folder, tree[at] == nil { tree[at] = [] }
        }
    }
    func remove(_ folder: String, _ name: String) { tree[folder]?.removeAll { $0.name == name } }
    func touch(_ folder: String, _ name: String) { tree[folder] = tree[folder]?.map { var n = $0; if n.name == name { n.modified = "Tue, 07 May 2024 07:08:09 GMT" }; return n } }
    func reset() { lock.lock(); log = []; turns = [:]; peak = 0; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return log.count }

    private func enter(_ r: URLRequest) -> (String, Int, String) {
        lock.lock(); defer { lock.unlock() }
        open += 1
        peak = max(peak, open)
        let s = r.url?.absoluteString ?? ""
        let rest = s.components(separatedBy: "://").last ?? "", slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let q = rest[slash...].components(separatedBy: "?")
        var path = (q.first ?? "").removingPercentEncoding ?? ""
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/" }
        log.append(path)
        turns[path, default: 0] += 1
        if r.httpMethod != "PROPFIND" || !["0", "1"].contains(r.value(forHTTPHeaderField: "Depth") ?? "") || !(r.value(forHTTPHeaderField: "Content-Type") ?? "").hasPrefix("application/xml")
            || r.httpBody.map({ String(decoding: $0, as: UTF8.self).contains("propfind") }) != true || !(q.first ?? "").hasSuffix("/") || s.contains("@") { odd.append(s) }
        return (path, turns[path] ?? 1, q.count > 1 ? q[1] : "")
    }
    private func leave() { lock.lock(); open -= 1; lock.unlock() }

    func send(_ r: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (path, turn, query) = enter(r)
        defer { leave() }
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        func answer(_ code: Int, _ d: Data, _ h: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (d, HTTPURLResponse(url: r.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: h)!)
        }
        if let e = broken?(path) { throw e }
        var head: [String: String] = [:]
        if let (code, h) = reply?(path, turn) { if code != 207 { return answer(code, Data(), h) }; head = h }
        if let d = body?(path) { return answer(200, d) }
        // 名字按字节认：NFC、NFD 是两个地方（真的服务器就是这样）
        guard let key = tree.keys.first(where: { $0.utf8.elementsEqual(path.utf8) }) else { return answer(404, Data()) }
        var x = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        func one(_ p: String, _ n: Node) {
            let h = href(p).replacingOccurrences(of: "&", with: "&amp;")
            x += "<D:response><D:href>\(h)</D:href><D:propstat><D:prop><D:resourcetype>\(n.folder ? "<D:collection/>" : "")</D:resourcetype>\(n.size.map { "<D:getcontentlength>\($0)</D:getcontentlength>" } ?? "")<D:getlastmodified>\(n.modified)</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        }
        let own = path == "/" ? "/" : path + "/"
        one(own, Node(name: "", size: nil, folder: true))
        if r.value(forHTTPHeaderField: "Depth") == "1" {
            // 坚果云那种分页：头里说有下一页
            let page = Int(query.components(separatedBy: "mk=").last ?? "") ?? 0
            let l = tree[key] ?? []
            for n in head["Link"] == nil ? l[...] : l.dropFirst(page * 2).prefix(2) { one(own + n.name + (n.folder ? "/" : ""), n) }
            if head["Link"] != nil { if (page + 1) * 2 < l.count { head["Link"] = "<https://h/x?mk=\(page + 1)>; rel=\"next\"" } else { head["Link"] = nil } }
        }
        return answer(207, Data((x + "</D:multistatus>").utf8), head)
    }
}

func client(_ f: Fake, _ base: String = "http://nas:5244/dav") -> WebDAVClient {
    var c = WebDAVClient(base: base, transport: f)
    c.patience = 0.002
    return c
}
func roots(_ l: String...) -> [ExternalRoot] { l.map { ExternalRoot(id: $0, name: $0, type: nil) } }

final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var l: [Double] = []
    func add(_ d: Double) { lock.lock(); l.append(d); lock.unlock() }
    var all: [Double] { lock.lock(); defer { lock.unlock() }; return l }
}

final class Parts: @unchecked Sendable {
    private let lock = NSLock()
    private var l: [ExternalCatalog] = []
    func add(_ c: ExternalCatalog) { lock.lock(); l.append(c); lock.unlock() }
    var all: [ExternalCatalog] { lock.lock(); defer { lock.unlock() }; return l }
}

func requests() async {
    // check：各种状态换成哪种错
    for (code, want) in [(401, .signIn), (403, .forbidden), (404, .notFound), (405, .notServer), (501, .notServer), (400, .notServer), (500, .server(500)), (502, .server(502)), (301, .notServer)] as [(Int, ExternalError)] {
        let f = Fake(["/dav/a.mkv"])
        f.reply = { _, _ in (code, [:]) }
        same(await problem { try await client(f).check() }, want, "check：\(code)")
    }
    let fine = Fake(["/dav/a.mkv"])
    same(await problem { try await client(fine).check() }, nil, "check：好好的不抛错")
    same(fine.log, ["/dav"], "check：只问一次")
    fine.body = { _ in Data("<html><body>index</body></html>".utf8) }
    same(await problem { try await client(fine).check() }, .notServer, "check：回了个网页")
    fine.body = nil
    fine.broken = { _ in ExternalError.untrusted("ab") }
    same(await problem { try await client(fine).check() }, .untrusted("ab"), "check：证书的错原样交上去")
    fine.broken = { _ in URLError(.timedOut) }
    same(await problem { try await client(fine).check() }, .unreachable, "check：别的错是连不上")
    same(await problem { try await client(fine, "http://user:pw@nas:5244/dav/").check() }, .unreachable, "地址里夹着口令")
    ok(fine.odd.isEmpty, "每个请求都是 PROPFIND、Depth 0 / 1、带 XML、文件夹以 / 结尾、地址里没有口令", fine.odd)

    // 限流：等一会儿再来，最多三次
    let busy = Fake(["/dav/a.mkv"])
    busy.reply = { _, n in n <= 3 ? (n == 2 ? 429 : 503, [:]) : nil }
    same((try? await client(busy).list("/dav"))?.count, 1, "503、429 以后再试就好了")
    same(busy.count, 4, "一共四次")
    busy.reset()
    busy.reply = { _, _ in (503, [:]) }
    same(await problem { _ = try await client(busy).list("/dav") }, .server(503), "一直 503")
    same(busy.count, 4, "一直 503：也只四次")
    busy.reset()
    busy.reply = { _, _ in (429, ["Retry-After": "1800"]) }
    same(await problem { _ = try await client(busy).list("/dav") }, .server(429), "让等半小时的不等")
    same(busy.count, 1, "让等半小时的只问一次")
    busy.reset()
    busy.reply = { _, n in n == 1 ? (503, ["Retry-After": "0"]) : nil }
    same((try? await client(busy).list("/dav"))?.count, 1, "Retry-After: 0")
    // 密码输错太多次被锁（Alist、OpenList）：锁着的时候每敲一次又重新算起，不能一遍遍试
    busy.reset()
    busy.reply = { _, _ in (429, [:]) }
    same(await problem { try await client(busy).check() }, .server(429), "登录时被锁了")
    same(busy.count, 1, "登录时被锁了：只敲一次")
    busy.reset()
    same(await problem { _ = try await client(busy).catalog(roots: [], previous: nil, progress: nil) }, .server(429), "读清单时被锁了")
    same(busy.count, 1, "读清单时被锁了：也只敲一次")

    // 列文件夹
    let odd = ["空 格.mkv", "井#号.mkv", "问?号.mkv", "百%25分.mkv", "加+号.mkv", "和&号.mkv", "撇'号.mkv", "表情🎬.mkv", "片 (2024) [4K].mkv"]
    let f = Fake(odd.map { "/dav/电影/" + $0 } + ["/dav/.hidden/x.mkv", "/dav/@eaDir/x.mkv", "/dav/第10季/", "/dav/第2季/", "/dav/readme.txt"])
    let l = (try? await client(f).list("/dav/电影")) ?? []
    same(l.map(\.name).sorted(), odd.sorted(), "列出来的名字")
    ok(l.allSatisfy { $0.path == "/dav/电影/" + $0.name && $0.size == 3_000_000_000 && $0.modified == "2024-05-06T07:08:09Z" && !$0.isFolder }, "路径、大小、日期")
    same((try? await client(f).list("/dav/电影/"))?.count, odd.count, "结尾带斜杠也行")
    // 汉字之间谁先谁后看系统的语言，这里只看数字
    same((try? await client(f).folders(in: nil))?.map(\.name).filter { $0 != "电影" }, ["第2季", "第10季"], "挑文件夹：不出隐藏的、系统的，数字按大小排")
    same((try? await client(f).folders(in: "/dav"))?.map(\.id).sorted(), ["/dav/电影", "/dav/第10季", "/dav/第2季"], "挑文件夹：编号是解码过的路径")
    same(await problem { _ = try await client(f).list("/dav/没有") }, .notFound, "没有的文件夹")
    // 整份都没编码
    f.href = { $0 }
    same((try? await client(f).list("/dav/电影"))?.map(\.name).sorted(), odd.sorted(), "服务器一个字都没编码")

    // 坚果云：一次两条，翻三页
    let pages = Fake((1...5).map { "/dav/\($0).mkv" })
    pages.reply = { _, _ in (207, ["Link": "x"]) }
    same((try? await client(pages, "https://dav.jianguoyun.com/dav").list("/dav"))?.map(\.name), (1...5).map { "\($0).mkv" }, "分页的列表收全")
    same(pages.count, 3, "分页：三次")

    // 反向代理改了前缀 / 服务器不分大小写：回来的地址不在要的文件夹下面
    let proxy = Fake(["/dav/电影/a b.mkv", "/dav/电影/剧/"])
    proxy.href = { WebDAVClient.encode($0.replacingOccurrences(of: "/dav", with: "/internal/webdav")) }
    let p = (try? await client(proxy).list("/dav/电影")) ?? []
    same(p.map(\.path), ["/dav/电影/a b.mkv", "/dav/电影/剧"], "前缀不一样：路径换回来")
    same(p.map(\.href), ["/dav/%E7%94%B5%E5%BD%B1/a%20b.mkv", "/dav/%E7%94%B5%E5%BD%B1/%E5%89%A7/"], "前缀不一样：地址换回来")

    // NFD 的文件夹名（Mac 存的）
    let nfd = "/dav/Cafe\u{301}", mac = Fake([nfd + "/が.mkv".decomposedStringWithCanonicalMapping])
    let m = (try? await client(mac).list("/dav/Caf\u{E9}")) ?? []
    same(m.count, 1, "NFD 的文件夹：拿 NFC 的路径也找得到")
    ok(m.first.map { Array($0.name.utf8) == Array("が.mkv".utf8) && $0.href.hasPrefix("/dav/Cafe%CC%81/") } ?? false, "NFD：名字合成 NFC，请求的地址还是原样", m)
    same((try? await client(mac, "http://nas/dav/").catalog(roots: roots("/dav/Caf\u{E9}"), previous: nil, progress: nil))?.movies.count, 1, "NFD 的文件夹当选中的也收得成")

    // 放：完整的地址，没有口令
    let s = client(f, "https://u:p@nas:5006/dav").stream(ExternalFile(key: "k", name: "x.mkv", size: 9, container: "mkv", modified: nil, href: "/dav/%E5%BD%B1%23.mkv", item: nil, source: nil,
        subs: [ExternalSidecar(href: "/dav/a.zh-CN.forced.srt", ext: "srt", lang: "zh-Hans", name: "a.zh-CN.forced.srt"), ExternalSidecar(href: "/dav/a.en.default.ass", ext: "ass", lang: "en", name: "a.en.default.ass")]))
    same(s.url?.absoluteString, "https://nas:5006/dav/%E5%BD%B1%23.mkv", "放的地址")
    same(s.subtitles.map { "\($0.url.absoluteString) \($0.lang ?? "-") \($0.forced) \($0.isDefault)" }, ["https://nas:5006/dav/a.zh-CN.forced.srt zh-Hans true false", "https://nas:5006/dav/a.en.default.ass en false true"], "字幕的地址")
    ok(s.headers.isEmpty && s.container == "mkv" && s.size == 9 && s.transcode == nil, "放：别的都空着")
}

// MARK: - 整棵收

func catalogs() async {
    let tree = ["/dav/电影/沙丘 (2021)/沙丘 (2021) - 2160p.mkv", "/dav/电影/沙丘 (2021)/沙丘 (2021) - 1080p.mkv", "/dav/电影/沙丘 (2021)/沙丘 (2021) - 2160p.chs.srt",
                "/dav/电影/沙丘 (2021)/Subs/沙丘 (2021) - 1080p.en.srt", "/dav/电影/沙丘 (2021)/Extras/Making.Of.mkv", "/dav/电影/Heat.1995.1080p.BluRay.x264-GRP.mkv", "/dav/电影/说明.txt",
                "/dav/剧集/三体 (2023)/Season 01/S01E01.mkv", "/dav/剧集/三体 (2023)/Season 01/S01E02.mkv", "/dav/剧集/三体 (2023)/Season 01/@eaDir/S01E01.mkv",
                "/dav/.Trash/x.2020.mkv", "/dav/#recycle/y.2020.mkv", "/dav/别的/z.2020.mkv"]
    let f = Fake(tree), c = client(f), steps = Steps()
    guard let one = try? await c.catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: nil, progress: { steps.add($0) }) else { return ok(false, "收得成") }
    same(lines(one.movies, one.shows).sorted(), ["M Heat y1995 x1", "M 沙丘 y2021 x2", "S 三体 y2023 s1:1-2"], "收出来的")
    same(one.movies.first { $0.title == "沙丘" }?.files.compactMap { $0.subs?.map { "\($0.lang ?? "-") \($0.href)" } }.flatMap { $0 }.sorted(),
         ["en " + WebDAVClient.encode("/dav/电影/沙丘 (2021)/Subs/沙丘 (2021) - 1080p.en.srt"), "zh-Hans " + WebDAVClient.encode("/dav/电影/沙丘 (2021)/沙丘 (2021) - 2160p.chs.srt")], "字幕各归各的")
    ok(!f.log.contains { $0.contains("eaDir") || $0.contains("Extras") || $0.contains("Trash") || $0.contains("recycle") || $0.contains("别的") }, "不该翻的没翻", f.log)
    ok(f.odd.isEmpty && f.peak <= 3 && !one.truncated && one.stamp?.count == 16, "请求都合规矩", f.odd)
    ok(steps.all == steps.all.sorted() && steps.all.last == 1 && steps.all.count > 2 && steps.all.allSatisfy { $0 > 0 && $0 <= 1 }, "进度只往前走，最后是 1", steps.all)

    // 没变：原样还回来（凭据一样）；变了：换一份
    var mine = one
    mine.movies[0].overview = "记号"
    same(try? await c.catalog(roots: roots("/dav/剧集", "/dav/电影"), previous: mine, progress: nil), mine, "没变：把上次的还回来")
    f.touch("/dav/电影", "Heat.1995.1080p.BluRay.x264-GRP.mkv")
    let two = try? await c.catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: mine, progress: nil)
    ok(two != nil && two?.stamp != one.stamp && two?.movies.allSatisfy { $0.overview == nil } == true, "日期变了：重新认一遍")
    same(two?.movies.map(\.key), one.movies.map(\.key), "编号不变")
    f.add("/dav/电影/Alien.1979.mkv")
    same((try? await c.catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: two, progress: nil))?.movies.count, 3, "多了一部")
    mine.version = 0
    mine.stamp = two?.stamp
    ok((try? await c.catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: mine, progress: nil))?.version == ExternalCatalog.current, "旧版本的清单不原样还")

    // 有一个文件夹列不成：上次在它下面的留着，没有凭据；下次好了补上
    let half = Fake(tree)
    half.reply = { p, _ in p.hasSuffix("Season 01") ? (500, [:]) : nil }
    let part = try? await client(half).catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: one, progress: nil)
    same(part.map { lines($0.movies, $0.shows).sorted() }, lines(one.movies, one.shows).sorted(), "一个文件夹 500：上次的留着")
    same(part?.stamp, nil, "没收全的不给凭据")
    same(part?.shows, one.shows, "留着的和原来一模一样（编号、地址、大小）")
    let fresh = try? await client(half).catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: nil, progress: nil)
    same(fresh.map { lines($0.movies, $0.shows).sorted() }, ["M Heat y1995 x1", "M 沙丘 y2021 x2"], "头一次就有文件夹列不成：收到多少算多少")
    half.reply = { p, _ in p.hasSuffix("沙丘 (2021)") || p.hasSuffix("Subs") ? (403, [:]) : nil }
    let kept = try? await client(half).catalog(roots: roots("/dav/电影"), previous: one, progress: nil)
    same(kept?.movies.first { $0.title == "沙丘" }?.files.map { $0.subs?.count ?? 0 }, [1, 1], "留着的字幕也在")
    half.reply = nil
    half.remove("/dav/电影", "Heat.1995.1080p.BluRay.x264-GRP.mkv")
    same((try? await client(half).catalog(roots: roots("/dav/电影"), previous: part, progress: nil))?.movies.map(\.title), ["沙丘"], "删掉的不留")

    // 选中的文件夹自己不成：抛错
    for (code, want) in [(401, .signIn), (403, .forbidden), (404, .notFound), (500, .server(500)), (405, .notServer)] as [(Int, ExternalError)] {
        let x = Fake(tree)
        x.reply = { p, _ in p == "/dav/电影" ? (code, [:]) : nil }
        same(await problem { _ = try await client(x).catalog(roots: roots("/dav/电影"), previous: one, progress: nil) }, want, "根 \(code)：抛错")
    }
    let some = Fake(tree)
    some.reply = { p, _ in p == "/dav/电影" ? (404, [:]) : nil }
    same((try? await client(some).catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: nil, progress: nil))?.shows.count, 1, "选了两个文件夹、没了一个：另一个照收")
    some.broken = { $0 == "/dav/电影" ? ExternalError.unreachable : nil }
    same(await problem { _ = try await client(some).catalog(roots: roots("/dav/电影", "/dav/剧集"), previous: nil, progress: nil) }, .unreachable, "连不上：抛错，不当成没了")

    // 断断续续：连不上的再试一次；中途停了就抛错，不一个个等到超时
    let flaky = Fake(tree), once = Steps()
    flaky.broken = { p in if p.hasSuffix("Season 01"), once.all.isEmpty { once.add(1); return ExternalError.unreachable }; return nil }
    same((try? await client(flaky).catalog(roots: roots("/dav/剧集"), previous: nil, progress: nil))?.shows.count, 1, "断了一下：再试一次就好了")
    let dead = Fake((0..<200).map { "/dav/电影/第\($0)部 (2020)/x.mkv" })
    dead.broken = { $0 == "/dav/电影" ? nil : ExternalError.unreachable }
    same(await problem { _ = try await client(dead).catalog(roots: roots("/dav/电影"), previous: nil, progress: nil) }, .unreachable, "中途停了：抛错")
    ok(dead.count < 40, "中途停了：不把两百个文件夹都试一遍", dead.count)

    // 一次最多三个
    let wide = Fake((0..<40).map { "/dav/片\($0) (2020)/x.mkv" })
    wide.wait = 0.004
    same((try? await client(wide).catalog(roots: [], previous: nil, progress: nil))?.movies.count, 40, "没选文件夹：从地址里的那一层收")
    same(wide.peak, 3, "同时三个请求")

    // 头一次收得慢：先交出来几份，最多四份，越交越多；重读的、收得快的不交
    let long = Fake((0..<60).map { "/dav/片\($0) (2020)/x.mkv" }), parts = Parts()
    long.wait = 0.02
    WebDAVClient.lead = 0
    let whole = try? await client(long).catalog(roots: [], previous: nil, progress: nil) { parts.add($0) }
    let got = parts.all.map(\.movies.count)
    ok((2...4).contains(got.count) && got == got.sorted() && got.first! < 60 && parts.all.allSatisfy { $0.truncated && $0.stamp == nil }, "先交出来的几份：没收全、没有凭据", got)
    ok(whole?.movies.count == 60 && whole?.truncated == false && whole?.stamp != nil, "最后还是整份")
    ok(whole.map { w in parts.all.allSatisfy { p in Set(p.movies.map(\.key)).isSubset(of: Set(w.movies.map(\.key))) } } == true, "先出来的那几部编号不变")
    _ = try? await client(long).catalog(roots: [], previous: whole, progress: nil) { parts.add($0) }
    same(parts.all.count, got.count, "重读的不交")
    WebDAVClient.lead = 5
    _ = try? await client(long).catalog(roots: [], previous: nil, progress: nil) { parts.add($0) }
    same(parts.all.count, got.count, "收得快的不交")

    // 取消
    let slow = Fake((0..<300).map { "/dav/片\($0) (2020)/x.mkv" })
    slow.wait = 0.01
    let t = Task { await problem { _ = try await client(slow).catalog(roots: [], previous: nil, progress: nil) } }
    try? await Task.sleep(nanoseconds: 60_000_000)
    t.cancel()
    same(await t.value, .cancelled, "取消")
    ok(slow.count < 60, "取消以后不再问", slow.count)
    let nap = Fake(["/dav/a.mkv"])
    nap.reply = { _, _ in (503, [:]) }
    var patient = client(nap); patient.patience = 30
    let waiting = patient, start = now()
    let t2 = Task { await problem { _ = try await waiting.list("/dav") } }
    try? await Task.sleep(nanoseconds: 50_000_000)
    t2.cancel()
    same(await t2.value, .cancelled, "等着再试的时候也能取消")
    ok(now() - start < 5, "取消不用等完", now() - start)

    // 绕圈的链接、深不见底的、没完没了的
    let loop = Fake(["/dav/片 (2020)/片 (2020).mkv", "/dav/片 (2020)/片 (2020).srt", "/dav/别的.txt"])
    loop.body = { p in
        // 「回家」指回根：每一层看上去都一样
        guard p.contains("回家") || p == "/dav" else { return nil }
        let at = WebDAVClient.encode(p)
        let row = { (n: String, folder: Bool) in "<D:response><D:href>\(at)/\(WebDAVClient.encode(n))\(folder ? "/" : "")</D:href><D:propstat><D:prop><D:resourcetype>\(folder ? "<D:collection/>" : "")</D:resourcetype>\(folder ? "" : "<D:getcontentlength>3000000000</D:getcontentlength>")</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>" }
        return Data(("<D:multistatus xmlns:D=\"DAV:\">" + row("", true) + row("回家", true) + row("甲 (2020).mkv", false) + row("乙 (2021).mkv", false) + "</D:multistatus>").utf8)
    }
    let l = try? await client(loop).catalog(roots: [], previous: nil, progress: nil)
    same(l?.movies.map(\.title).sorted(), ["乙", "甲"], "绕圈的链接：只收一遍")
    ok(loop.count <= 3, "绕圈的链接：不往下追", loop.count)
    let deep = Fake(["/dav/" + (1...12).map { "层\($0)" }.joined(separator: "/") + "/片 (2020).mkv", "/dav/片甲 (2020).mkv"])
    let d = try? await client(deep).catalog(roots: [], previous: nil, progress: nil)
    ok(d?.truncated == true && d?.movies.count == 1 && deep.count <= ExternalLimits.depth + 1, "太深的不翻，记下没收全", deep.count)
    let endless = Fake([])
    endless.body = { p in
        // 每个文件夹里都有九个新的文件夹
        let at = WebDAVClient.encode(p)
        return Data(("<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>\(at)/</D:href></D:response>" + (0..<9).map { "<D:response><D:href>\(at)/\(p.count)-\($0)/</D:href></D:response>" }.joined() + "</D:multistatus>").utf8)
    }
    let e = try? await client(endless).catalog(roots: [], previous: nil, progress: nil)
    ok(e?.truncated == true && endless.count == ExternalLimits.folders, "没完没了的：翻够 \(ExternalLimits.folders) 个就停", endless.count)

    // 自己列自己、跳出去的、重复的
    let rude = Fake([])
    rude.body = { _ in
        let row = { (h: String) in "<D:response><D:href>\(h)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>3000000000</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>" }
        return Data(("<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/dav/</D:href></D:response>" + ["/dav/A.2020.mkv", "/dav/A.2020.mkv", "/dav/../B.2020.mkv", "/other/C.2020.mkv", "/dav/x/D.2020.mkv", "/E.2020.mkv", "http://evil.example/dav/F.2020.mkv"].map(row).joined() + "</D:multistatus>").utf8)
    }
    same((try? await client(rude).list("/dav"))?.map(\.path), ["/dav/A.2020.mkv", "/dav/F.2020.mkv"], "只收直接在这个文件夹下面的，重复的一份")
    same(client(rude).stream(ExternalFile(key: "k", name: "F.mkv", container: "mkv", href: "/dav/F.2020.mkv")).url?.host, "nas", "别的主机的地址也只在自己的服务器上取")

    // 单独一个文件多大都收（minimumSize 只在知道大小时管用）
    let raw = Fake([])
    raw.add("/dav/a.2020.mkv", size: 5)
    raw.add("/dav/b.2020.mkv", size: 25_000_000)
    same((try? await client(raw).catalog(roots: [], previous: nil, progress: nil))?.movies.map(\.title), ["b"], "太小的不收")
}

// MARK: - 编号、字幕、大小、重复

func rules() {
    func build(_ l: [Entry]) -> ([ExternalMovie], [ExternalShow]) { ExternalNaming.build(l, roots: ["/dav"]) }

    // 编号：文件 = 路径的 hash，电影 = 头一份的，剧 = 文件夹的；散在几个文件夹里的 = 片名 + 年份
    let (m, s) = build([file("/dav/电影/A (2020)/A.2020.1080p.mkv", 5_000_000_000), file("/dav/电影/A (2020)/A.2020.2160p.mkv", 50_000_000_000), file("/dav/剧/三体 (2023)/S01E01.mkv"),
                        file("/dav/剧/Bear.S01.2022.1080p/Bear.S01E01.mkv"), file("/dav/剧/Bear.S02.2023.1080p/Bear.S02E01.mkv")])
    same(m.map(\.key), [ExternalPath.hash("/dav/电影/A (2020)/A.2020.2160p.mkv")], "电影的编号 = 头一份（最大的）")
    same(m.first?.files.map(\.key), [ExternalPath.hash("/dav/电影/A (2020)/A.2020.2160p.mkv"), ExternalPath.hash("/dav/电影/A (2020)/A.2020.1080p.mkv")], "文件的编号 = 路径")
    same(s.map(\.key).sorted(), [ExternalPath.hash("/dav/剧/三体 (2023)"), ExternalPath.hash("bear|2022")].sorted(), "剧的编号：自己的文件夹，或者片名 + 年份")
    let one = build([file("/dav/剧/Bear.S01.2022.1080p/Bear.S01E01.mkv")]).1
    same(one.first?.key, ExternalPath.hash("bear|2022"), "只有一季的时候就按片名 + 年份：以后加了一季编号不变")

    // 重复的一集：留最大的
    let dup = build([file("/dav/剧/X/X.S01E01.720p.mkv", 700_000_000), file("/dav/剧/X/X.S01E01.1080p.mkv", 2_000_000_000), file("/dav/剧/X/X.S01E02.mkv", nil), file("/dav/剧/X/X.S01E02.1080p.mkv", 30_000_000)]).1
    same(dup.first?.seasons.first?.episodes.map(\.file.name), ["X.S01E01.1080p.mkv", "X.S01E02.1080p.mkv"], "重复的一集：留最大的")
    let two = build([file("/dav/剧/X/X.S01E01E02.mkv"), file("/dav/剧/X/X.S01E03.Name.Here.1080p.mkv")]).1
    same(two.first?.seasons.first?.episodes.map { "\($0.number) \($0.name ?? "-")" }, ["1 -", "3 Name Here"], "两集连着的一份算头一集；集名")

    // 样片、太小的
    same(build([file("/dav/A.2020.mkv", 19_999_999), file("/dav/B.2020.mkv", 20_000_000), file("/dav/C.2020.mkv", nil), file("/dav/D.2020-sample.mkv"), file("/dav/Sample/E.2020.mkv"),
                file("/dav/F.2020.avi"), file("/dav/G.2020.m2ts"), file("/dav/H.2020.iso"), file("/dav/ubuntu-24.04-desktop-amd64.iso"), file("/dav/Windows 11 x64.iso"), file("/dav/WePE_64_V2.3.iso"), file("/dav/proxmox-ve_8.1-2.iso"), file("/dav/office2021.iso"), file("/dav/I.2020.iso", 400_000_000)]).0.map(\.title).sorted(), ["B", "C", "F", "G", "H"], "样片、太小的、系统安装盘不收")
    same(build([file("/dav/Office.2015.1080p.BluRay.iso"), file("/dav/Win.Win.2011.iso")]).0.map(\.title).sorted(), ["Office", "Win Win"], "片名像安装盘的照样收")
    // 旁边放着一张盘的「其他」照样翻；旁边是别的影片的才当花絮
    same(build([file("/dav/阿凡达.2009.iso"), file("/dav/其他/沙丘.2021.mkv"), file("/dav/Other/Tenet.2020.mkv")]).0.map(\.title).sorted(), ["Tenet", "沙丘", "阿凡达"], "ISO 旁边的「其他」")
    same(build([file("/dav/阿凡达.2009.mkv"), file("/dav/其他/沙丘.2021.mkv")]).0.map(\.title), ["阿凡达"], "影片旁边的「其他」是花絮")
    same(build([file("/dav/沙丘.2021/沙丘.2021.mkv"), file("/dav/沙丘.2021/Bonus.Disc.iso"), file("/dav/沙丘.2021/中文字幕.srt", 90_000)]).0.first { $0.title == "沙丘" }?.files.first { $0.name.hasSuffix("mkv") }?.subs?.count, 1, "旁边有张盘的，字幕还是影片的")
    same(ExternalNaming.build([file("/dav/A.2020.mkv", 5)], roots: ["/dav"], minimumSize: 0).movies.count, 1, "minimumSize 能改")
    ok(build([]).0.isEmpty && build([]).1.isEmpty && build([file("/dav/x.srt")]).0.isEmpty, "没有影片")

    // 没有片名的：手机、相机自己起的名字，拿文件名、文件夹名顶上的。在手机上照样看得到，只是不拿去认（ExternalStore.wanted）
    for n in ["IMG_0001.MOV", "IMG_E0001.MOV", "img_1234.mp4", "IMG-20240101-WA0001.mp4", "DSC01234.MP4", "DSC_0001.MOV", "_DSC0001.MOV", "DSCN1234.AVI", "MVI_1234.MP4", "GOPR1234.MP4", "GX010001.MP4",
              "DJI_20240101120000_0001_D.MP4", "dji_fly_20240101_120000_1_1700000000000_video.mp4", "dji_mimo_20240101_120000_0_1700000000000_video.mp4", "VID_20240101_120000.mp4", "SVID_20240101_120000_1.mp4",
              "PXL_20240103_120000123.mp4", "WIN_20240101_12_00_00_Pro.mp4", "C0001.MP4", "20240101_C0001.MP4", "P1012345.MP4", "00001.MTS", "SAM_0001.MP4",
              "RPReplay_Final1700000000.mp4", "ScreenRecording_01-01-2024 12-00-00_1.mov", "Screen Recording 2024-01-01 at 12.00.00.mov", "Screen_Recording_20240101-120000_App.mp4", "screen-20240101-120000.mp4",
              "Screenrecorder-2024-01-01-12-00-00-000.mp4", "录屏2024-01-01 12.00.00.mov", "螢幕錄製 2024-01-01 12.00.00.mov", "画面収録 2024-01-01 12.00.00.mov", "화면 기록 2024-01-01 12.00.00.mov",
              "WhatsApp Video 2024-01-01 at 12.00.00.mp4", "VIDEO-2024-01-01-12-00-00.mp4", "video_2024-01-01_12-00-00.mp4", "signal-2024-01-01-12-00-00-000.mp4", "WeChat_20240101120000.mp4", "InShot_20240101_120000000.mp4",
              "mmexport1700000000000.mp4", "wx_camera_1700000000000.mp4", "微信视频20240101120000.mp4", "QQ录屏20240101120000.mp4", "QQ视频20240101120000.mp4", "lv_0_20230506123456.mp4", "lv_7300000000000000000_20230506123456.mp4",
              "trim.B2F4C1D0-1234-4ABC-9DEF-0123456789AB.MOV", "FullSizeRender.mov", "100_0001.MOV", "100-0001.MOV", "PA150123.MOV", "L1000123.MP4", "R0010001.MP4", "IMGP1234.MOV", "CAM00001.mp4", "VIDEO0001.mp4", "C0001(1).MP4", "P1012345 2.MP4",
              "A001_01011200_C001.mov", "A001C001_240101AB_CANON.MP4", "V_20180101_120000.mp4", "PRO_VID_20240101_120000_00_001.mp4", "dji_export_20240101_120000_1700000000000.mp4", "LINE_MOVIE_1700000000000.mp4", "KakaoTalk_Video_2024-01-01-12-00-00.mp4",
              "REC_0001.MP4", "RecM01_20240101_120000_120030_6D28808.mp4", "GMT20240101-120000_Recording.mp4", "NO20240101-120000-000001F.MP4", "XRecorder_Edited_01012024_120000.mp4", "VID_20240101_120000_4K.mp4", "IMG_1234 副本.MOV",
              "Screen Recording 2024-01-01 at 12.00.00.mkv", "Replay 2024-01-01 12-00-00.mkv",
              "REC_2026_03_06_07_25_52_F.MP4", "MAX_0001.MP4", "YDXJ0001.mp4", "Video 001.mp4", "甲公司并购会-20240101_120000-会议录制.mp4", "Project Falcon (2024-01-01 at 12_00 GMT+8).mp4", "meeting_01.mp4", "门口-20240101-080000-1704067200.mp4"] {
        ok(ExternalNaming.isCamera(n), "设备起的名字：\(n)")
    }
    for n in ["沙丘.2021.mkv", "1917.mkv", "300.mkv", "2012.mkv", "20230506.mp4", "2023-05-06.mp4", "2024-01-01 1080p.mkv", "IMG.2024.1080p.mkv", "00001.m2ts", "庆余年 第01集.mp4", "S01E01.mkv", "[05].mkv", "P2.mkv",
              "Record.Store.Day.2010.mkv", "宝宝生日.mp4", "视频 1.mp4", "Movie 43.mkv", "C4.mkv", "movie.mkv", "Sam_2017.mkv", "Win.Win.2011.mp4", "Video.Nasty.2025.S01E01.mp4", "Screen.Two.1985.mp4", "Recorder.2019.mp4",
              "20230506_104530_CCTV8_狂飙.ts", "20230506_104530.ts", "3f2a9c0d1e2b3a4c5d6e7f8091a2b3c4.mkv", "Rec 2007.mp4", "V.2009.S01E01.mp4", "Line.of.Duty.S01E01.mp4", "Vid.2016.mkv", "Video.2023.1080p.mp4", "Clip.2020.mp4", "P1.mp4", "遵义会议.1960.mkv", "Max.2015.mkv", "Meeting.Point.2010.mkv"] {
        ok(!ExternalNaming.isCamera(n), "不是设备起的名字：\(n)")
    }
    typealias Auto = ExternalNaming.Auto
    for (n, want) in [("20240103_120000.mp4", .time), ("20240103_120000~2.mp4", .time), ("20240103_120000(0).mp4", .time), ("20240103_120000 - 副本.mp4", .time), ("20240103_120000_4K.mp4", .time), ("2024-01-01 12.00.00.mov", .time), ("2024-01-01 12-00-00.mkv", .time),
                      ("2024年1月1日 12.00.00.mp4", .time), ("20240101_120000_NF.mp4", .time), ("2024-01-01_12-00-00-front.mp4", .time), ("2024_0101_120000_001.MP4", .time), ("20140501120000.MTS", .time),
                      ("1700000000000.mp4", .code), ("5_6123456789012345678.mp4", .code), ("Untitled 2.mov", .code), ("未命名.mp4", .code), ("2021-05-06_B2F4C1D0-1234-4ABC-9DEF-0123456789AB-main.mp4", .code), ("61547859785__8F0E1B62-7C8F-4AB5-B47D-4F4A9B7F6E0C.MOV", .code), ("7176211850_7888EEFC-4DF8-4B71-8C24-C9AA0B7FFD92.MOV", .code),
                      ("序列 01.mp4", .code), ("1月1日.mp4", .code), ("123456789.mp4", nil), ("Desktop 2024-01-01 12-00-00.mp4", .dated),
                      ("狂飙 2023-05-06 19-30-00.ts", nil), ("20230506.mp4", nil), ("2023-05-06.mp4", nil), ("Sam_2017.1080p.BluRay.mp4", nil), ("S01E01.mkv", nil), ("张三婚礼.mp4", nil)] as [(String, Auto?)] {
        same(ExternalNaming.auto(n, ExternalNaming.read(n).specs), want, "不是人起的名字：\(n)")
    }
    // 一长串数字的名字：不能一个算一秒（正则来回试）
    let long = now()
    for n in ["10000000_285183809845204_5264373925213466624_n.mp4", "20240101120000" + String(repeating: "_1", count: 60) + "_x.mp4", "20240101_120000" + String(repeating: "_", count: 200) + "x.mp4", String(repeating: "f", count: 200) + "g.mp4"] {
        for _ in 0..<20 { _ = ExternalNaming.auto(n, []) }
    }
    ok(now() - long < 0.5, "一长串数字的名字也不卡", now() - long)
    func asked(_ l: [String], roots: [String] = ["/dav"], picked: Bool = false) -> [String] {
        let (m, s) = ExternalNaming.build(l.map { file($0.hasPrefix("/") ? $0 : "/dav/" + $0) }, roots: roots, picked: picked)
        return (m.filter { $0.bare != true }.map(\.title) + s.filter { $0.bare != true }.map(\.title)).sorted()
    }
    let hex = "3f2a9c0d1e2b3a4c5d6e7f8091a2b3c4", uuid = "B2F4C1D0-1234-4ABC-9DEF-0123456789AB"
    // 名字不出这台设备的
    for (l, n) in [(["手机备份/IMG_0001.MOV", "手机备份/IMG_0002.MOV"], "手机里的一堆"), (["家庭/张三婚礼/IMG_0101.MOV", "家庭/张三婚礼/IMG_0102.MOV", "家庭/张三婚礼/IMG_E0102.MOV"], "编辑过的那一份混在里面"),
                   (["家庭/张三婚礼/IMG_0101.MOV", "家庭/张三婚礼/IMG_0102.MOV", "家庭/张三婚礼/03.MOV"], "混着一个认不得的：过半是手机拍的就算"),
                   (["DCIM/VID_20240101_120000.mp4", "DCIM/20240103_120000.mp4"], "安卓"), (["家庭/2019 日本旅行/IMG_0001.MOV"], "旅行的文件夹"), (["家庭/日本旅行 2019/20190501_120000.mp4"], "写着年份的旅行文件夹"),
                   (["家庭/2024-01-01/IMG_0003.MOV"], "按日期分的"), (["宝宝相册/video_2024-01-01_12-00-00.mp4"], "聊天软件存下来的"), (["杂/\(uuid).mp4"], "一串编号的手机视频"), (["宝宝相册/1700000000000.mp4"], "一串数字的手机视频"),
                   (["家庭/张三婚礼/2024-01-01 12-00-00.mkv"], "OBS 录屏"), (["家庭/张三婚礼 2024/\(uuid).MOV"], "iPhone 照片库的原件，文件夹写着年份"), (["备份/妈妈手术 2023/\(hex).mp4"], "微信电脑版存的"), (["家庭/张三婚礼/20240103_120000~2.mp4"], "安卓相册另存的"),
                   ((1...10).map { "备份/张三婚礼/IMG_01\($0 + 10).MOV" } + ["备份/张三婚礼/output.mp4"], "一堆素材旁边一个成片"), ((1...10).map { "备份/张三婚礼 (2024)/IMG_01\($0 + 10).MOV" } + ["备份/张三婚礼 (2024)/正片.mp4"], "文件夹写得像片子，过半是素材"),
                   ((1...3).map { "备份/妈妈手术/B2F4C1D0-1234-4ABC-9DEF-0123456789A\($0).MOV" } + ["备份/妈妈手术/video.mp4"], "三段原件并着一个 video"), (["备份/张三婚礼/IMG_0001.MOV", "备份/张三婚礼/第1集.mp4", "备份/张三婚礼/第2集.mp4"], "混着手机拍的几集"),
                   (["家庭/张三婚礼/01.mp4", "家庭/张三婚礼/02.mp4"], "家里的，自己编了号"), (["家庭/宝宝成长/2024-05-01.mp4", "家庭/宝宝成长/2024-06-01.mp4"], "家里的，按日期"), (["相册/张三婚礼 (2024)/movie.mp4"], "相册里的"), (["家庭电影/张三婚礼/\(hex).mp4"], "「家庭电影」不是电影分类"),
                   (["Home Movies/Smith Wedding/\(uuid).mp4", "DCIM/Smith Wedding/Untitled.mov"], "Home Movies、DCIM"), (["备份/张三婚礼/2024-01-01_12-00-00-front.mp4", "备份/张三婚礼/20240101_120000_NF.mp4"], "行车记录仪"),
                   (["影片/小明婚禮/20240103_120000.mp4"], "繁体 Windows 的「影片」"), (["Movies/Smith Wedding/20240103_120000.mp4", "Movies/Smith Wedding/20240104_120000.mp4"], "Mac、安卓的 Movies"), (["影片/小明婚禮/\(hex).mp4"], "「影片」下面的编号"),
                   (["备份/张三婚礼/61547859785__8F0E1B62-7C8F-4AB5-B47D-4F4A9B7F6E0C.MOV"], "在「信息」里拍的"), (["录像/张三婚礼 2024/Video.mov"], "苹果的 App 分享出来的"), (["录像/张三婚礼 (2024)/VN_20240101_120000.mp4", "录像/张三婚礼 (2024)/VN_20240102_120000.mp4"], "剪辑软件导出的，文件夹写着「(2024)」"),
                   (["剪辑/张三婚礼 2024/序列 01.mp4"], "剪辑软件默认的名字"), (["surveillance/妈妈房间/妈妈房间-20240101-080000-1704067200.mp4"], "监控"),
                   (["下载/\(hex).mkv"], "没有文件夹可听的一串编号"), (["家庭视频/20240101.mp4"], "只有日期的"), (["电影/movie.mkv"], "没说是什么片"), (["S01E01.mkv", "电视剧/S01E05.mkv"], "只写了集号、放在分类里")] {
        same(asked(l), [], "名字不拿去认：" + n)
    }
    same(asked(["备份/张三婚礼/Desktop 2024-01-01 12-00-00.mp4", "备份/张三婚礼/Desktop 2024-01-02 12-00-00.mp4"]).filter { $0.contains("张三") }, [], "游戏录像：文件夹的名字不发")
    // 中文后面常常跟着人名：撞了集号、分成两份的，外文那半截不能跟着出去
    func each(_ names: [String], _ files: ClosedRange<Int>, _ path: (String, String) -> String) -> [String] { names.flatMap { n in files.map { path(n, $0 < 10 ? "0\($0)" : "\($0)") } } }
    let people: [([String], String)] = [
        (each(["John Smith", "Emma Brown"], 1...5) { "视频/婚礼 \($0)/\($1).mp4" }, "文件夹里写着人名的两份"),
        (each(["Zhang San", "Li Si"], 1...5) { "录像/手术 \($0)/\($1).mp4" }, "拼音的人名"),
        (["视频/生日 Emma.mp4", "视频/生日 Lucas.mp4"], "人名写在文件名里的"),
        (each(["豆豆/2022", "豆豆/2023", "小宝/2022", "小宝/2023"], 1...3) { "\($0)/生日/\($1).mp4" }, "两个孩子、两年的生日"),
        (["监控/客厅/2023-05-06/10-30-15.mp4", "监控/客厅/2023-05-06/10-40-15.mp4", "监控/客厅/2023-05-07/10-30-15.mp4"], "监控：只写着几点几分几秒"),
        (["张三婚礼/10-30-15.mp4", "张三婚礼/10-40-15.mp4"], "文件只写着几点几分几秒"),
        (["影片/三亚旅行 2022/20220506_191015.mp4", "影片/三亚旅行 2022/20220506_191115.mp4"], "放在「影片」里、手机起的名"),
        (["家庭录像/2012 三亚/00001.MTS", "家庭录像/2012 三亚/00002.MTS"], "摄像机编的号"),
        (["旅行/三亚/其他/IMG_0007.MOV", "旅行/三亚/IMG_0001.MOV"], "「其他」里手机拍的"),
        (["张三婚礼/婚礼花絮.mp4"], "自己拍的花絮"),
    ]
    for (l, n) in people { same(asked(l), [], "名字不拿去认：" + n) }
    same(asked(each(["阿里云盘", "夸克网盘"], 1...39) { "\($0)/狂飙/\($1).mp4" }), ["狂飙"], "两个网盘各存一份：还是那一部")
    same(asked(each(["1983", "2003"], 1...5) { "资源/射雕英雄传 \($0)/\($1).mp4" }), ["射雕英雄传", "射雕英雄传"], "同名不同年的两版：各认各的")
    // 片子照旧认
    for (l, want, n) in [(["电影/流浪地球.mp4", "电影/沙丘 (2021)/movie.mkv", "电影/1917.mkv", "剧/庆余年/01.mp4", "剧/庆余年/02.mp4"], ["1917", "庆余年", "沙丘", "流浪地球"], "有片名的"),
                         (["电影/沙丘 (2021)/沙丘.2021.2160p.mkv", "电影/沙丘 (2021)/IMG_0001.MOV"], ["沙丘"], "旁边混着一段手机拍的"),
                         (["Dune.2021.2160p.UHD.BluRay.x265-GRP/\(hex).mkv"], ["Dune"], "下载工具改了名的"), (["沙丘 (2021)/\(uuid).mkv"], ["沙丘"], "一串编号，文件夹写着年份"), (["沙丘 (2021)/\(hex).mp4"], ["沙丘"], "mp4 也是"),
                         (["The.Bear.S02E03.2160p.WEB-DL/\(hex).mkv"], ["The Bear"], "剧也是"), (["狂飙/20230506_104530.ts", "狂飙/20230507_104530.ts"], ["狂飙"], "录下来的电视节目"),
                         (["剧/24/Season 1/S01E01.mkv", "剧/1883/Season 1/S01E01.mkv", "剧/9-1-1/S01E01.mkv"], ["1883", "24", "9-1-1"], "剧名就是几个数字：各是各的，不混成一部"), (["剧/Family/Season 1/S01E01.mkv"], ["Family"], "剧名像分类，下面按季分好了"),
                         (["电影/Play.2011.1080p.BluRay.x264-GRP.mkv", "电影/Test.2014.1080p.mkv"], ["Play", "Test"], "片名像「没说是什么片」的词，写着年份"), (["电影/让子弹飞/\(hex).mp4", "电影/霸王别姬/1234567890.mp4"], ["让子弹飞", "霸王别姬"], "放在电影分类里、改成一串编号的"),
                         (["剧/狂飙/20230506_104530.mp4", "剧/狂飙/20230507_104530.mp4"], ["狂飙"], "录下来又转成 mp4 的，放在剧集分类里"), (["录像/狂飙/20230506_104530.ts", "录像/狂飙/20230507_104530.ts"], ["狂飙"], "「录像」里是录下来的电视"),
                         (["电影/家庭/小猪佩奇过大年 (2019)/movie.mkv"], ["小猪佩奇过大年"], "电影分类里的「家庭」是题材"), ((10...19).map { "宝宝/小猪佩奇/\($0 - 9 < 10 ? "0" : "")\($0 - 9).mp4" }, ["小猪佩奇"], "孩子看的动画：集数够多"),
                         (["让子弹飞/让子弹飞.mp4", "让子弹飞/IMG_0001.MOV", "让子弹飞/IMG_0002.MOV", "让子弹飞/IMG_0003.MOV"], ["让子弹飞"], "文件自己写着片名的，旁边有多少手机拍的都认"),
                         (["家庭/寻梦环游记 (2017)/Coco.2017.1080p.BluRay.x264-GRP.mkv", "family/影视/让子弹飞 (2010)/Let.the.Bullets.Fly.2010.1080p.BluRay.x264-GRP.mkv"], ["寻梦环游记", "让子弹飞"], "「家庭」是题材：文件名是发布名"),
                         ((1...6).map { "家庭/长安二十四计/The.24.Strategies.of.Chang.An.S01E0\($0).2025.2160p.WEB-DL.mkv" }, ["长安二十四计"], "「家庭」下面还没更新完的剧"), ((1...7).map { "Documentaries/Travel/Long Way Round/Season 1/S01E0\($0).mkv" }, ["Long Way Round"], "纪录片里的 Travel"),
                         (["手机/电影/让子弹飞 (2010)/movie.mkv"], ["让子弹飞"], "「手机」下面又分了「电影」"), (["家庭/帕丁顿熊 (2014)/movie.mkv"], ["帕丁顿熊"], "「家庭」下面的 mkv"), ((1...6).map { "亲子/布鲁伊/0\($0).mp4" }, ["布鲁伊"], "「亲子」下面只有几集的动画"),
                         ((1...5).map { "动漫/日常/0\($0).mp4" }, ["日常"], "片名自己就是那几个词"), (["电影/手机/movie.mkv"], ["手机"], "《手机》"), ((1...7).map { "电视剧/手机/Season 1/S01E0\($0).mkv" }, ["手机"], "剧《手机》"),
                         (["录像/狂飙/20230506_193000_CCTV8_狂飙.mp4", "录像/狂飙/20230507_193000_CCTV8_狂飙.mp4"], ["狂飙"], "录下来的，文件名里有剧名"), (["录像/狂飙/20230506_193000.mkv", "录像/狂飙/20230507_193000.mkv"], ["狂飙"], "录成 mkv 的"),
                         (["Recordings/Saturday Night Live/Saturday Night Live 2023-05-06 23-30-00.mp4"], ["Saturday Night Live"], "录下来的，只有一份"), (["影视/让子弹飞 2010/\(hex).mp4"], ["让子弹飞"], "影视分类里、改成一串编号的"),
                         (["宝宝生日.mp4"], ["宝宝生日"], "人自己起的名字当片名")] as [([String], [String], String)] {
        same(asked(l), want, "照旧认：" + n)
    }
    // 日期后面的几点几分不是第几集：整点录的十天，十份都得在
    for (l, title, n) in [((10...19).map { "录像/新闻联播/新闻联播 2023-05-\($0) 19-00-00.ts" }, "新闻联播", "整点录的"), ((28...30).map { "Recordings/The Simpsons/The Simpsons.2012-10-\($0).20-00.mkv" }, "The Simpsons", "写成 .20-00 的"),
                          ((10...19).map { "录屏/2024-01-\($0) 12-00-00.mkv" }, "录屏", "OBS 录屏")] as [([String], String, String)] {
        let (m, t) = ExternalNaming.build(l.map { file("/dav/" + $0) }, roots: ["/dav"])
        same(m.reduce(0) { $0 + $1.files.count } + t.flatMap(\.seasons).reduce(0) { $0 + $1.episodes.count }, l.count, "一个不少：" + n)
        ok(m.count > 1 || t.first?.title == title, "归在一起：" + n, m.map(\.title) + t.map(\.title))
    }
    same(ExternalNaming.read("2021-08-11 03-50-02.mkv").parsed.episode, nil, "03-50-02 不是第 2 集")
    for (n, want) in [("新闻 2023-05-06 19-00.ts", "19:00"), ("新闻.2023.05.06.19.30.HDTV.ts", "19:30"), ("主播_2024-01-01_12-30-45_1080p60.mp4", "12:30:45"), ("20230506 1900 - CCTV1 - 新闻.ts", "19:00"), ("20230506_193015.mp4", "19:30:15"),
                      ("奔跑吧 2023-05-06 - 01-02.mp4", nil), ("奔跑吧.2023.05.06.01-02.1080p.mp4", nil), ("奔跑吧.2023.05.06-12.mp4", nil), ("新闻 2023-05-06 1080p.ts", nil), ("快乐大本营 20101225 1000期.mp4", nil), ("20230506 2560.mp4", nil)] as [(String, String?)] {
        same(ExternalNaming.read(n).clock, want, "几点几分：\(n)")
    }
    // 名字撞上的分开了以后：带着文件夹名字的不发，真剧照旧认
    for (l, want, n) in [(["相册/2022/春节/01.mp4", "相册/2023/春节/01.mp4", "视频/张三/生日/01.mp4", "视频/李四/生日/01.mp4", "旅行/成都/第一天 01.mp4", "旅行/西藏/第一天 01.mp4"], [], "带着文件夹的名字"),
                         (["剧集/宝贝/01.mkv", "家庭录像/宝贝/01.mp4"], ["宝贝"], "真剧和家里的文件夹同名"),
                         (["视频/李小明满月 2022/腾讯会议_20240325094559.mp4", "视频/李小明满月 2022/2024-06-04_10-00-13-front.mp4"], [], "写着年份的家里文件夹，不是录下来的电影"),
                         (["录像/张三婚礼 (2021)/20240101_120000.mp4"], [], "手机拍的，文件夹的年份早几年也不发"), (["录像/红高粱 (1988)/20210513_200000.mpg"], ["红高粱"], "电视上录下来的老片"),
                         (["视频/成都旅行/01.mov", "视频/成都旅行/02.mov", "电影/张三婚礼/2024-01-01.mov"], [], "自己拍的 mov"), (["综艺/奔跑吧/20230506.mov", "动漫/鬼灭之刃/01.mov"], ["奔跑吧", "鬼灭之刃"], "剧集分类里的 mov")] as [([String], [String], String)] {
        same(asked(l).filter { l in !["腾讯会议"].contains { l.hasPrefix($0) } }, want, "撞名：" + n)
    }
    func shown(_ l: [String]) -> [String] {
        let (m, t) = build(l.map { file("/dav/" + $0) })
        return m.map { "\($0.title) x\($0.files.count)" } + t.flatMap { x in x.seasons.flatMap { n in n.episodes.map { "\(x.title) \(n.number)-\($0.number)" + ($0.name.map { " " + $0 } ?? "") } } }
    }
    same(shown(["录像/午间新闻/午间新闻 2023-05-06 12-30 1080i.ts", "录像/午间新闻/午间新闻 2023-05-06 19-30 1080i.ts"]), ["午间新闻 2023-1 2023-05-06 12:30", "午间新闻 2023-2 2023-05-06 19:30"], "同一天的两回：集名里写着几点")
    same(shown((0...2).map { "直播/主播甲/主播甲_2024-01-01_12-30-45_00\($0).ts" }), (1...3).map { "主播甲 2024-\($0) 2024-01-01 12:30:45 (\($0))" }, "一场录成几段：标上第几个")
    same(shown(["成都旅行/备份/01.mp4", "成都旅行/下载/01.mp4", "成都旅行/下载/02.mp4"]), ["成都旅行 1-1", "成都旅行 1-2", "成都旅行 1-3 备份 01"], "一个文件夹里撞了号的：都在，写着是哪一个")
    same(shown(["宝宝 birthday.mp4", "宝宝 swimming.mp4"]).sorted(), ["宝宝 birthday x1", "宝宝 swimming x1"], "中文一样、英文不一样，自己拍的：两段")
    same(shown(["片/流浪地球 TWE 4K.mkv", "片/流浪地球 The Wandering Earth 1080p.mkv"]), ["流浪地球 x2"], "中文一样、英文不一样，是片子的：一部的两份")
    same(build([file("/dav/录像/霸王别姬 (1993)/霸王别姬 (1993) - 2023-05-06_21-35 1080p.mkv")]).0.first?.files.first?.name, "霸王别姬 (1993) 1080p.mkv", "录下来的电影：给片库读的文件名里不写哪天录的")

    // 家里的东西随便放：一个都不藏，界面上每一季都分得清（没认出来的按剧名归成一张卡，同一季只列一份）
    var dice2 = Dice()
    let where_ = ["张三", "李四", "2022", "2023", "2023年4月", "春节", "生日", "成都", "旅行", "相册", "视频", "备份", "下载", "手机", "毕业 2018", "张三婚礼 2024", "Travel", "家庭录像"]
    let what = ["01.mp4", "02.mp4", "1.mov", "第1段.mp4", "生日 01.mp4", "成都 Vlog.mp4", "北京 Vlog.mp4", "宝宝 birthday.mp4", "宝宝 swimming.mp4", "2023-05-06.mp4", "2023-05-06 12-30.mp4", "2023-05-06 12-30 1080p.mp4", "2023-05-06 19-30 1080p.mp4",
                "20230506_193015.mp4", "IMG_0001.MOV", "IMG_0002.MOV", "VID_20230506_193015.mp4", "旅行 day1.mp4", "旅行 day2.mp4", "春节.mp4", "meeting_01.mp4", "DJI_0001.MP4", "final.mp4", "0001.mp4"]
    for _ in 0..<400 {
        var l: [Entry] = [], seen: Set<String> = []
        for _ in 0..<(2 + dice2.roll(24)) {
            let e = file("/dav/" + ((0..<(1 + dice2.roll(3))).map { _ in where_[dice2.roll(where_.count)] } + [what[dice2.roll(what.count)]]).joined(separator: "/"), 100_000_000 + Int64(dice2.roll(900)) * 1_000_000)
            if seen.insert(e.path).inserted { l.append(e) }
        }
        let (m, t) = build(l), got = m.reduce(0) { $0 + $1.files.count } + t.flatMap(\.seasons).reduce(0) { $0 + $1.episodes.count }
        same(got, l.count, "家里的一个都不藏：\(l.map(\.path))")
        let rows = t.flatMap { x in x.seasons.map { "\(x.title)|\($0.number)" } }
        same(Set(rows).count, rows.count, "家里的每一季都分得清：\(rows.sorted()) \(l.map(\.path))")
    }
    let bad = ["/Breaking Bad/S01E01.mkv", "/Breaking Bad/S01E02.mkv"]
    same(asked(bad, roots: ["/Breaking Bad"], picked: true), ["Breaking Bad"], "在「文件」里直接挑中一部剧的文件夹：名字就是剧名")
    ok(asked(bad, roots: ["/Breaking Bad"]).isEmpty && asked(["/电视剧/S01E01.mkv"], roots: ["/电视剧"], picked: true).isEmpty, "整个共享的名字、分类的名字不算")

    // 版本：大的在前；时间取最新的
    let v = build([file("/dav/A (2020)/A.1080p.mkv", 5_000_000_000, "2024-01-01T00:00:00Z"), file("/dav/A (2020)/A.2160p.mkv", 50_000_000_000, "2023-01-01T00:00:00Z")]).0
    same(v.first?.files.map(\.name), ["A (2020) A.2160p.mkv", "A (2020) A.1080p.mkv"], "版本：大的在前，名字里补上年份")
    same(v.first?.added, "2024-01-01T00:00:00Z", "收进来的时间：最新那份的")
    ok(v.first?.files.allSatisfy { $0.container == "mkv" && $0.href?.hasPrefix("/dav/A%20%282020%29/") == true && $0.item == nil && $0.source == nil } == true, "文件的别的几项", v)
    let discs = build([file("/dav/B (2004)/CD1/movie.mp4"), file("/dav/B (2004)/CD2/movie.mp4")]).0
    same(discs.flatMap { $0.files.map(\.name) }.sorted(), ["B (2004) CD1 movie.mp4", "B (2004) CD2 movie.mp4"], "分成两截的看得出是哪一截")

    // 字幕：文件名 → [语言 字幕名]
    func subs(_ videos: [String], _ l: [String]) -> [String: [String]] {
        let (m, s) = build(videos.map { file("/dav/" + $0) } + l.map { file("/dav/" + $0, 80_000) })
        var out: [String: [String]] = [:]
        for f in m.flatMap(\.files) + s.flatMap({ $0.seasons.flatMap { $0.episodes.map(\.file) } }) {
            out[f.href?.removingPercentEncoding?.split(separator: "/").last.map(String.init) ?? ""] = (f.subs ?? []).map { ($0.lang ?? "-") + " " + $0.name }.sorted()
        }
        return out
    }
    same(subs(["A.2020.mkv", "B.2020.mkv"], ["A.2020.zh-CN.srt", "A.2020.en.ass", "A.2020.vtt", "A.2020.ssa", "A.2020.forced.en.srt", "B.2020.zh.srt", "A.2020.idx", "C.2020.en.srt"]),
         ["A.2020.mkv": ["- A.2020.ssa", "- A.2020.vtt", "en A.2020.en.ass", "en A.2020.forced.en.srt", "zh-Hans A.2020.zh-CN.srt"], "B.2020.mkv": ["zh B.2020.zh.srt"]], "名字对得上的才要")
    same(subs(["片 (2020)/片.mkv", "片 (2020)/片.2160p.mkv"], ["片 (2020)/片.2160p.chs.srt", "片 (2020)/片.chs.srt"]),
         ["片.mkv": ["zh-Hans 片.chs.srt"], "片.2160p.mkv": ["zh-Hans 片.2160p.chs.srt"]], "名字更长的那份先认")
    same(subs(["A (2020)/movie.mkv"], ["A (2020)/chinese.srt", "A (2020)/Subs/2_English.srt", "A (2020)/字幕/繁体.ass"]),
         ["movie.mkv": ["en 2_English.srt", "zh chinese.srt", "zh-Hant 繁体.ass"]], "只有一份影片：旁边的、Subs 里的都是它的")
    same(subs(["剧/X/Season 1/X.S01E01.1080p.mkv", "剧/X/Season 1/X.S01E02.1080p.mkv"], ["剧/X/Season 1/Subs/X.S01E01.1080p/2_eng.srt", "剧/X/Season 1/Subs/X.S01E02.1080p/3_chi.srt", "剧/X/Season 1/X.S01E02.srt", "剧/X/Season 1/[字幕组] X - 01.ass"]),
         ["X.S01E01.1080p.mkv": ["- [字幕组] X - 01.ass", "en 2_eng.srt"], "X.S01E02.1080p.mkv": ["- X.S01E02.srt", "zh 3_chi.srt"]], "Subs 里按集分的、名字不全一样但集号一样的")
    same(subs(["a.2020.mkv"], ["a.2020.srt"]).values.first, ["- a.2020.srt"], "没写语言的是 nil")
    ok((build([file("/dav/A.2020.mkv")] + (0..<200).map { file("/dav/A.2020.\($0).srt", 9) }).0.first?.files.first?.subs?.count ?? 0) <= 60, "两百条字幕：有上限")
    for (part, want) in [("chs", "zh-Hans"), ("sc", "zh-Hans"), ("zh-CN", "zh-Hans"), ("zh-Hans", "zh-Hans"), ("zh_hans", "zh-Hans"), ("简体", "zh-Hans"), ("简中", "zh-Hans"), ("简体中文", "zh-Hans"), ("cht", "zh-Hant"), ("tc", "zh-Hant"),
                         ("zh-TW", "zh-Hant"), ("zh-HK", "zh-Hant"), ("zh-Hant", "zh-Hant"), ("繁体", "zh-Hant"), ("繁中", "zh-Hant"), ("繁體中文", "zh-Hant"), ("chi", "zh"), ("zh", "zh"), ("chinese", "zh"), ("中文", "zh"), ("en", "en"), ("eng", "en"),
                         ("English", "en"), ("en-US", "en"), ("英文", "en"), ("ja", "ja"), ("jpn", "ja"), ("日文", "ja"), ("ko", "ko"), ("kor", "ko"), ("chs&eng", "zh-Hans"), ("chs_eng", "zh-Hans"), ("zh-CN.en", "zh-Hans"), ("简英", "zh-Hans"),
                         ("中英双语", "zh"), ("繁英", "zh-Hant"), ("chs&jpn", "zh-Hans"), ("简繁", "zh-Hans"), ("fre", "fr"), ("pt-BR", "pt-BR"), ("por", "pt"), ("spa", "es"), ("forced.en", "en"), ("en.sdh", "en"), ("en.hi", "en"), ("default.chs", "zh-Hans"),
                         ("", nil), ("forced", nil), ("track3", nil), ("sdh", nil), ("default", nil)] as [(String, String?)] {
        same(ExternalNaming.language(("." + part)[...]), want, "字幕语言：\(part)")
    }

    // 不讲理的名字：不崩、不卡
    let odd = ["", ".mkv", "..mkv", " .mkv", "[].mkv", "[[[[.mkv", "))((.mkv", "S99999999999999999999E1.mkv", "第99999999999999999999集.mkv", "E.mkv", "1.mkv", "99999999999999999999.mkv", "2020.mkv", "S01E01-E99999.mkv", "🎬.mkv", "\u{200B}.mkv",
               "{tmdb-99999999999999999999}.mkv", "tt.mkv", String(repeating: "a", count: 5000) + ".mkv", String(repeating: "[", count: 3000) + ".mkv", String(repeating: "S01E01", count: 500) + ".mkv", String(repeating: "第1集", count: 500) + ".mkv",
               String(repeating: "1.", count: 2000) + ".mkv", String(repeating: "e\u{301}", count: 2000) + ".mkv", "\u{0}\u{1}.mkv", "a/b/c.mkv", "\r\n.mkv", "零零零零零零零零零零零零零零零零零零零零集.mkv", "第一千万亿集.mkv"]
    let start = now()
    for n in odd { _ = ExternalNaming.parse(n) }
    ok(now() - start < 2, "不讲理的名字也不卡", now() - start)
    let wild = build(odd.enumerated().filter { !$0.element.isEmpty }.map { file("/dav/\($0.offset % 3)/" + $0.element) })
    ok(wild.0.count + wild.1.count > 0, "不讲理的名字也收得成")
    // 随便拼的
    var dice = Dice()
    let bits = ["S01", "E05", "第", "季", "集", "05", "2020", "[", "]", "(", ")", "【", "】", ".", " ", "-", "_", "1080p", "DV", "Dune", "沙丘", "上", "CD1", "tmdb-5", "{", "}", "tt1234567", "SP", "OVA", "~", "&", "é", "の", "한", "NCOP", "Part", "Ⅱ", "一", "十", "v2", "x", "2023.05.06", "/"]
    var l: [Entry] = []
    for _ in 0..<4000 { l.append(file("/dav/" + (0..<(1 + dice.roll(12))).map { _ in bits[dice.roll(bits.count)] }.joined() + ".mkv", dice.roll(4) == 0 ? nil : Int64(dice.roll(9)) * 500_000_000 + 20_000_000)) }
    var seen: Set<String> = []
    l = l.filter { !$0.name.isEmpty && !$0.path.contains("//") && seen.insert($0.path).inserted }
    let (rm, rs) = build(l)
    sound(rm, rs, "随便拼的", names: false)
    ok(!rm.isEmpty && !rs.isEmpty, "随便拼的名字：有电影有剧")
}

// MARK: - 快慢（-O 编）

// MARK: - 清单重收以后

/// 季号、第几集是照文件名认的：重收一遍变了的，记着的进度、想看照文件跟过去
func moves() {
    func f(_ k: String) -> ExternalFile { ExternalFile(key: k, name: k + ".mkv", size: 1, container: "mkv", modified: nil) }
    func show(_ k: String, _ seasons: [Int: [String]]) -> ExternalShow {
        ExternalShow(key: k, title: k, seasons: seasons.sorted { $0.key < $1.key }.map { n, l in ExternalSeason(number: n, count: l.count, episodes: l.enumerated().map { ExternalEpisode(number: $0 + 1, file: f($1)) }) })
    }
    func film(_ l: [String]) -> ExternalMovie { ExternalMovie(key: l[0], title: l[0], files: l.map(f)) }
    func p(_ k: String) -> String { ExternalPath.file("nas", k) }
    func s(_ k: String, _ n: Int) -> String { ExternalPath.season("nas", k, n) }
    // 鬼灭：四月那几集原来看不到；火线：两张碟的先后换了；老友记：换成了更好的一份，剧的编号也变了；录下来的节目原来是一部电影的三份；沙丘一直没变
    let old = ExternalCatalog(movies: [film(["沙丘", "沙丘4K"]), film(["说法1", "说法2", "说法3"])],
                              shows: [show("鬼灭", [1: ["一月1", "一月2", "一月3"]]), show("火线", [1: ["二碟1", "二碟2", "一碟1", "一碟2"]]), show("老友记", [1: ["旧1", "旧2", "旧3"]]), show("庆余年", [1: ["庆1", "庆2"], 2: ["庆二1"]]), show("片段", [2023: ["霸王"]])])
    let new = ExternalCatalog(movies: [film(["沙丘", "沙丘4K"]), film(["霸王"])],
                              shows: [show("鬼灭", [202301: ["一月1", "一月2", "一月3"], 202304: ["四月1", "四月2"]]), show("火线", [1: ["一碟1", "一碟2", "二碟1", "二碟2"]]), show("老友记2", [1: ["新1", "旧2", "旧3"]]),
                                      show("说法", [2023: ["说法1", "说法2", "说法3"]]), show("庆余年", [1: ["庆1", "庆2"], 2: ["庆二1"]])])
    let shift = ExternalShift(from: old, to: new, on: "nas", wanted: Set(["一月2", "二碟1", "旧1", "旧2", "说法2", "沙丘4K", "霸王", "庆二1", "别处的"].map(p)))
    func at(_ k: String) -> String { shift.spots[p(k)].map { "\($0.home) \($0.episode ?? 0)" } ?? "没有" }
    same(at("一月2"), s("鬼灭", 202301) + " 2", "按月份分了季：看到一月那季的第 2 集")
    same(at("二碟1"), s("火线", 1) + " 3", "同一季里先后换了：照文件走，不留在原来的集号上")
    same([at("旧1"), at("旧2")], [s("老友记2", 1) + " 1", s("老友记2", 1) + " 2"], "换成了更好的一份：那一季搬了家，集号没动的跟着走")
    same(at("说法2"), s("说法", 2023) + " 2", "原来当成一部电影的，现在是一集")
    same(at("霸王"), p("霸王") + " 0", "原来当成一集的，现在是电影")
    same([at("沙丘4K"), at("庆二1"), at("别处的")], [p("沙丘") + " 0", s("庆余年", 2) + " 1", "没有"], "没变的还在原处，清单里没有的不管")
    same(shift.moved, [s("鬼灭", 1): s("鬼灭", 202301), s("老友记", 1): s("老友记2", 1), p("说法1"): s("说法", 2023), s("片段", 2023): p("霸王")], "想看的那几部各去了哪儿")
    same(shift.flow, [s("鬼灭", 1): -3, s("鬼灭", 202301): 3, s("老友记", 1): -2, s("老友记2", 1): 2, s("说法", 2023): 3, s("片段", 2023): -1], "原来就有的几集换了季：四月那两集是头一回看到的，不算在里面")
    same(ExternalShift(from: new, to: new, on: "nas", wanted: []), ExternalShift(from: ExternalCatalog(), to: ExternalCatalog(), on: "nas", wanted: []), "一样的清单：什么都不用动")

    // 收不下的先丢没有片名的，再丢旧的
    let l = [("自拍新", false, "2026"), ("老剧", true, "2020"), ("自拍旧", false, "2019"), ("新剧", true, "2024")]
    same(WebDAVClient.newest(l, 3) { (named: $0.1, added: $0.2) }.map(\.0), ["自拍新", "老剧", "新剧"], "超了上限：有片名的先留")
    same(WebDAVClient.newest(l, 1) { (named: $0.1, added: $0.2) }.map(\.0), ["新剧"], "都有片名的留新放进来的")
}

func speed() {
    var l: [Entry] = []
    func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
    func add(_ p: String, _ size: Int64) { l.append(file(p, size, "2024-05-06T10:00:00Z")) }
    for s in 0..<120 { for e in 1...50 { add("/dav/剧集/某某传奇\(s)之风云.The.Legend.No\(s).2021/Season \(e / 26 + 1)/某某传奇\(s)之风云.The.Legend.No\(s).S\(two(e / 26 + 1))E\(two(e % 26 + 1)).2021.2160p.WEB-DL.H265.DDP5.1-GRP.mkv", 4_000_000_000) } }
    for s in 0..<120 { for e in 1...50 { add("/dav/国产剧/大江大河第\(s)部 (2019)/\(two(e)).mkv", 4_000_000_000) } }
    for m in 0..<4000 {
        let d = "/dav/电影/未来之城\(m) (20\(two(m % 24)))/City.of.Tomorrow.\(m).20\(two(m % 24)).2160p.UHD.BluRay.REMUX.DV.HDR.HEVC.TrueHD.7.1.Atmos-GRP"
        add(d + ".mkv", 60_000_000_000)
        if m % 2 == 0 { add(d + ".chs&eng.ass", 90_000) }
    }
    for m in 0..<2000 { add("/dav/散装/[字幕组] Random Show \(m % 40) - \(two(m / 40 + 1)) [1080p][简体内嵌].mkv", 700_000_000) }
    var best = 99.0, out: ([ExternalMovie], [ExternalShow]) = ([], [])
    for _ in 0..<3 { let t = now(); out = ExternalNaming.build(l, roots: ["/dav"]); best = min(best, now() - t) }
    same(l.count, 20_000, "两万个文件")
    same([out.0.count, out.1.count, out.1.reduce(0) { $0 + $1.seasons.reduce(0) { $0 + $1.count } }], [4000, 280, 14_000], "两万个文件：四千部电影、二百八十部剧")
    print(String(format: "两万个文件认完 %.2f 秒", best))
    ok(best < 2, "两万个文件两秒以内", best)

    // 一个文件夹里两万段，只有后半个名字一样：以前并成一部，越并越慢
    let vlogs = (0..<20_000).map { file("/dav/视频/第\($0)次旅行 Vlog.mp4") }, start = now()
    same(ExternalNaming.build(vlogs, roots: ["/dav"]).movies.count, 20_000, "两万段视频各是各的")
    ok(now() - start < 5, "两万段视频五秒以内", now() - start)

    // 一个文件夹五千项，照 Alist 写全了的样子
    var x = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><D:multistatus xmlns:D=\"DAV:\">"
    for i in 0..<5000 {
        x += "<D:response><D:href>/dav/%E7%94%B5%E5%BD%B1/Some%20Movie%20Name%20\(i)%20(2020).mkv</D:href><D:propstat><D:prop><D:displayname>Some Movie Name \(i) (2020).mkv</D:displayname><D:getcontentlength>4000000000</D:getcontentlength><D:getlastmodified>Mon, 06 May 2024 10:00:00 GMT</D:getlastmodified><D:creationdate>2024-05-06T10:00:00Z</D:creationdate><D:resourcetype></D:resourcetype><D:getcontenttype>video/x-matroska</D:getcontenttype><D:getetag>\"17cd-\(i)\"</D:getetag><D:supportedlock><D:lockentry xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }
    let data = Data((x + "</D:multistatus>").utf8)
    best = 99
    var n = 0
    for _ in 0..<3 {
        let t = now()
        n = (try? WebDAVClient.entries(WebDAVXML.parse(data), in: .init(href: "/dav/%E7%94%B5%E5%BD%B1/", path: "/dav/电影")).count) ?? 0
        best = min(best, now() - t)
    }
    same(n, 5000, "五千项一条不少")
    print(String(format: "五千项的列表（%.1f MB）读完 %.2f 秒", Double(data.count) / 1e6, best))
    ok(best < 1, "五千项一秒以内", best)
}

// MARK: - 真的服务器

/// 测试用的传输层：带 Basic（Digest 交给 URLSession 的质询），不跟着跳转
final class Net: NSObject, ExternalTransport, URLSessionTaskDelegate, @unchecked Sendable {
    let user: String, password: String
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    init(_ user: String, _ password: String) { self.user = user; self.password = password }

    func send(_ r: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        var r = r
        if !user.isEmpty { r.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization") }
        let q = r
        return try await withCheckedThrowingContinuation { c in
            session.dataTask(with: q) { d, res, e in
                guard let res = res as? HTTPURLResponse, let d, d.count <= limit else { return c.resume(throwing: e == nil ? ExternalError.badResponse : ExternalError.unreachable) }
                c.resume(returning: (d, res))
            }.resume()
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let digest = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPDigest
        if digest, challenge.previousFailureCount == 0 { completionHandler(.useCredential, URLCredential(user: user, password: password, persistence: .forSession)) }
        else { completionHandler(digest ? .rejectProtectionSpace : .performDefaultHandling, nil) }
    }
}

/// expect：webdav.mjs 摆好的那棵树（文件 → 大小）和收出来该是什么样
func live(_ base: String, _ user: String, _ password: String, _ expect: String) async {
    struct Expect: Decodable { var files: [String: Int64]; var lines: [String]; var hidden: [String] }
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: expect)), let want = try? JSONDecoder().decode(Expect.self, from: d) else { return ok(false, "单子读不出来", expect) }
    let c = WebDAVClient(base: base, transport: Net(user, password))
    same(await problem { try await c.check() }, nil, "登录得上")
    if !user.isEmpty { same(await problem { try await WebDAVClient(base: base, transport: Net(user, "不对的口令")).check() }, .signIn, "口令不对") }
    let home = "/" + base.split(separator: "/").dropFirst(2).joined(separator: "/")
    same(await problem { _ = try await c.list((home == "/" ? "" : home) + "/没有这个文件夹") }, .notFound, "没有的文件夹")
    do {
        // 一层层列完，和硬盘上的一比一
        var got: [String: Int64] = [:], odd: [String] = [], todo = [home], all: [Entry] = []
        while let p = todo.popLast() {
            for e in try await c.list(p) {
                let rel = String(e.path.dropFirst(home == "/" ? 1 : home.count + 1))
                if e.isFolder { todo.append(e.path) } else { got[rel] = e.size ?? -1; all.append(e) }
                if !e.isFolder && e.modified == nil || e.name != e.path.split(separator: "/").last.map(String.init) { odd.append(e.path) }
            }
        }
        let files = Dictionary(uniqueKeysWithValues: want.files.map { ($0.key.precomposedStringWithCanonicalMapping, $0.value) })
        // nginx 自己就不列点开头的
        same(Set(got.keys).symmetricDifference(files.keys).filter { !$0.hasPrefix(".") }.sorted(), [], "文件一个不少、一个不多")
        same(got.filter { files[$0.key] != $0.value }.count, 0, "大小都对")
        same(odd, [], "名字、日期都有")
        let folders = try await c.folders(in: nil)
        ok(!folders.isEmpty && !folders.contains { want.hidden.contains($0.name) }, "挑文件夹：不出隐藏的", folders.map(\.name))

        let steps = Steps(), start = now()
        let one = try await c.catalog(roots: [], previous: nil, progress: { steps.add($0) })
        same(lines(one.movies, one.shows).sorted(), want.lines.sorted(), "收出来的")
        sound(one.movies, one.shows, base)
        ok(one.stamp != nil && !one.truncated && steps.all.last == 1, "收全了", now() - start)
        same(try await c.catalog(roots: [], previous: one, progress: nil), one, "再收一遍一模一样")
        let some = try await c.catalog(roots: folders.filter { $0.name == "电影" }, previous: nil, progress: nil)
        ok(some.shows.isEmpty && !some.movies.isEmpty, "只收选中的文件夹", some.shows.count)

        // 每个文件都真的取得到：头 16 个字节里写着它自己是谁
        var bad: [String] = []
        for e in all {
            let f = ExternalFile(key: "", name: e.name, size: e.size, container: "mkv", href: e.href)
            guard let u = c.stream(f).url else { bad.append("没有地址 \(e.path)"); continue }
            var r = URLRequest(url: u)
            r.setValue("bytes=0-15", forHTTPHeaderField: "Range")
            let (d, res) = try await c.transport.send(r, limit: 1 << 26)
            let id = String(String(decoding: d, as: UTF8.self).prefix(16))
            let rel = String(e.path.dropFirst(home == "/" ? 1 : home.count + 1))
            if res.statusCode != 206 || d.count != 16 || id != ExternalPath.hash(rel) { bad.append("\(res.statusCode) \(d.count) \(e.href)") }
        }
        same(bad, [], "每个文件按 Range 取得到、取的是它自己")
    } catch { ok(false, "\(base)", error) }
}

// MARK: - 跑

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "offline" where args.count > 2:
    names(args[2]); layouts(args[2]); rules(); moves(); addresses(); fixtures(args[2])
    await requests(); await catalogs()
case "speed": speed()
case "live" where args.count > 5: await live(args[2], args[3], args[4], args[5])
case "hash" where args.count > 2: for s in args[2...] { print(ExternalPath.hash(s)) }
default: print("offline <目录> | speed | live <地址> <用户名> <密码> <单子> | hash <路径…>")
}
print("RESULT \(tally.pass) \(tally.fail)")
