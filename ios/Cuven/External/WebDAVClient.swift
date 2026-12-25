import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// WebDAV：列文件夹、把整棵目录收成一份清单、给出文件的地址（清单怎么从文件名里来：ExternalNaming）。
/// 用户名密码、跳转、证书都归 transport；这里拼出来的地址不带口令。
/// 各家的脾气：Alist / rclone / Caddy 是 Go 的同一套库；群晖、Apache 用 lp1: 前缀；nginx（dav-ext）的文件夹地址必须以 / 结尾；
/// 坚果云限流（503），一个文件夹超过 750 项时分页（Link: …; rel="next"）。
/// 「文件」里的文件夹（ExternalFolder）也用这一套：只有「一个文件夹里直接有什么」不去问服务器，问 FolderLister，往下都一样。
/// 出错一律抛 ExternalError（取消也是：.cancelled）
struct WebDAVClient: Sendable {
    /// 整理过的地址，结尾没有 /，可以带路径：https://host:5244/dav
    let base: String
    let transport: ExternalTransport
    /// 被限流（429 / 503）时第一次等几秒，往后每次翻倍
    var patience: Double = 1.5

    /// 协议 + 主机 + 端口
    private let origin: String
    /// base 里的那段路径；没有就是 /
    private let home: Place
    private let lister: FolderLister?

    struct Entry: Equatable, Sendable {
        /// 从主机根开始的路径，百分号编码好、可以直接拿去请求
        var href: String
        /// 解码过的路径（NFC），结尾没有 /
        var path: String
        var name: String
        var isFolder: Bool
        var size: Int64?
        /// ISO 8601
        var modified: String?
    }

    /// 同一个地方的两种写法。请求用 href（服务器给的原样：名字在它那边可能是 NFD 的），认人用 path
    struct Place: Equatable, Sendable {
        var href: String
        var path: String
    }

    init(base: String, transport: ExternalTransport) {
        self.base = base
        self.transport = transport
        lister = (transport as? FolderTransport)?.lister
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let from = b.range(of: "://")?.upperBound ?? b.startIndex
        let slash = b[from...].firstIndex(of: "/") ?? b.endIndex
        // 地址里夹着「用户名:密码@」的：去掉，口令只走 transport
        let host = b[from..<slash].split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        origin = String(b[..<from]) + host
        home = Self.locate(String(b[slash...]), in: nil, literal: false) ?? Place(href: "/", path: "/")
    }

    // MARK: 请求

    /// 一个文件夹的列表最多收这么多字节（一条约 1 KB，几万个文件）
    private static let limit = 48 << 20

    private static let body = Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        + "<D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>").utf8)

    /// 回来的条目，和下一页的查询串（没有下一页是 nil）。
    /// knock：登录、开始读清单的头一下。这时的 429 是「密码输错太多次，锁几分钟」（Alist、OpenList），锁着的时候每敲一次又重新算起：不再试
    private func propfind(_ href: String, depth: String, knock: Bool = false) async throws -> ([WebDAVXML.Item], String?) {
        guard let url = URL(string: origin + href) else { throw ExternalError.badAddress }
        // Alist 列网盘的文件夹要去问网盘，慢的时候几十秒（正好 60 是系统的默认值，ExternalHTTP 会当成没写）
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 75)
        r.httpMethod = "PROPFIND"
        r.setValue(depth, forHTTPHeaderField: "Depth")
        r.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.httpBody = Self.body
        for turn in 0... {
            let data: Data, res: HTTPURLResponse
            do {
                try Task.checkCancellation()
                (data, res) = try await transport.send(r, limit: Self.limit)
            } catch let e as ExternalError { throw e } catch is CancellationError { throw ExternalError.cancelled } catch { throw ExternalError.unreachable }
            let code = res.statusCode
            if (200..<300).contains(code) { return (try WebDAVXML.parse(data), Self.nextPage(res.value(forHTTPHeaderField: "Link"))) }
            let asked = res.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            // 让等太久的（坚果云一封就是半小时）不等：先交差，下次再来
            guard code == 503 || code == 429 && !knock, turn < 3, (asked ?? 0) <= 30 else { throw Self.problem(code) }
            try await pause(max(asked ?? 0, patience * Double(1 << turn)))
        }
        throw ExternalError.unreachable
    }

    private func pause(_ seconds: Double) async throws {
        do { try await Task.sleep(nanoseconds: UInt64(min(max(seconds, 0), 60) * 1e9)) } catch { throw ExternalError.cancelled }
    }

    private static func problem(_ code: Int) -> ExternalError {
        switch code {
        case 401: return .signIn
        case 403: return .forbidden
        case 404, 410: return .notFound
        case 501: return .notServer
        case 408, 423, 425, 429, 500..<600: return .server(code)
        default: return .notServer        // 405、400、没跟着走的跳转：不认 PROPFIND
        }
    }

    /// Link: <https://…/文件夹/?mk=…>; rel="next" → 「mk=…」。只要查询串：坚果云给的那段路径编码了两遍，用我们自己的
    static func nextPage(_ link: String?) -> String? {
        guard let link else { return nil }
        for part in link.components(separatedBy: "<").dropFirst() {
            guard let end = part.firstIndex(of: ">") else { continue }
            let rel = part[end...].lowercased().replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: " ", with: "")
            guard rel.contains("rel=next"), let q = part[..<end].firstIndex(of: "?") else { continue }
            var out = ""
            for b in part[part.index(after: q)..<end].utf8 {
                if legal[Int(b)] || b == 0x25 || b == 0x3F { out.unicodeScalars.append(Unicode.Scalar(b)) } else { out += escape(b) }
            }
            return out.isEmpty ? nil : out
        }
        return nil
    }

    // MARK: 试一下、列文件夹

    /// 登录得上、真是 WebDAV：不抛错
    func check() async throws {
        if let lister { _ = try await lister.list(home, top: true); return }
        do {
            guard try await !propfind(Self.slashed(home.href), depth: "0", knock: true).0.isEmpty else { throw ExternalError.notServer }
        } catch ExternalError.badResponse { throw ExternalError.notServer }        // 回了 200，但是个网页
    }

    /// 一个文件夹里直接有什么（不含它自己）。folder：解码过的路径，从主机根开始
    func list(_ folder: String) async throws -> [Entry] { try await list(folder, knock: false) }

    private func list(_ folder: String, knock: Bool) async throws -> [Entry] {
        let p = place(folder)
        do { return try await children(of: p, knock: knock) } catch ExternalError.notFound {
            // Mac 拷过去的名字存成 NFD（「é」「が」是两个码点），照 NFC 编出来的地址是另一个名字
            guard !p.path.utf8.elementsEqual(p.path.decomposedStringWithCanonicalMapping.utf8), let real = try await walk(to: p.path) else {
                throw ExternalError.notFound
            }
            return try await children(of: real)
        }
    }

    /// 挑文件夹用的：nil 是 base。隐藏的、系统的不出
    func folders(in folder: String?) async throws -> [ExternalRoot] {
        let l: [Entry]
        if let folder { l = try await list(folder) } else { l = try await children(of: home) }
        return l.filter { $0.isFolder && !ExternalNaming.isSystem($0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { ExternalRoot(id: $0.path, name: $0.name, type: nil) }
    }

    private func children(of folder: Place, knock: Bool = false) async throws -> [Entry] {
        if let lister { return try await lister.list(folder, top: folder.path == home.path) }
        let own = Self.slashed(folder.href)
        var out: [Entry] = []
        var seen: Set<String> = []
        var href = own
        for _ in 0..<400 {
            let (items, more) = try await propfind(href, depth: "1", knock: knock && href == own)
            let before = out.count
            for e in Self.entries(items, in: folder) where seen.insert(e.path).inserted { out.append(e) }
            guard let more, out.count > before, own + "?" + more != href else { break }
            href = own + "?" + more
        }
        return out
    }

    private func place(_ path: String) -> Place {
        let p = "/" + path.precomposedStringWithCanonicalMapping.split(separator: "/").joined(separator: "/")
        if p == home.path { return home }
        if home.path != "/", p.hasPrefix(home.path + "/") {
            return Place(href: Self.slashed(home.href) + Self.encode(String(p.dropFirst(home.path.count + 1))), path: p)
        }
        return Place(href: Self.encode(p), path: p)
    }

    /// 从 base 一层层往下找到这个文件夹，照服务器自己给的地址走
    private func walk(to path: String) async throws -> Place? {
        guard home.path == "/" || path.hasPrefix(home.path + "/") else { return nil }
        var at = home
        for part in path.dropFirst(home.path == "/" ? 1 : home.path.count + 1).split(separator: "/") {
            let want = (at.path == "/" ? "" : at.path) + "/" + part
            guard let e = try await children(of: at).first(where: { $0.isFolder && $0.path == want }) else { return nil }
            at = Place(href: e.href, path: e.path)
        }
        return at
    }

    // MARK: 地址

    private static func slashed(_ s: String) -> String { s.hasSuffix("/") ? s : s + "/" }

    private static func parent(_ path: String) -> String {
        guard let i = path.lastIndex(of: "/"), i > path.startIndex else { return "/" }
        return String(path[..<i])
    }

    private static func table(_ s: String) -> [Bool] {
        var t = [Bool](repeating: false, count: 256)
        for b in s.utf8 { t[Int(b)] = true }
        return t
    }

    private static let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    /// 自己编地址时只留这些；服务器给的地址里多留几个合规矩的，别的一律编码
    private static let safe = table(letters)
    private static let legal = table(letters + "!$&'()*+,;=:@")

    private static func escape(_ b: UInt8) -> String { "%" + (b < 16 ? "0" : "") + String(b, radix: 16, uppercase: true) }

    /// 解码过的路径 → 请求用的
    static func encode(_ path: String) -> String {
        var out = ""
        for b in path.utf8 { if safe[Int(b)] { out.unicodeScalars.append(Unicode.Scalar(b)) } else { out += escape(b) } }
        return out
    }

    private static func hex(_ b: UInt8) -> UInt8? {
        switch b {
        case 48...57: return b - 48
        case 65...70: return b - 55
        case 97...102: return b - 87
        default: return nil
        }
    }

    /// 服务器给的地址 → 请求用的写法、解码过的路径。地址可能是完整的 URL、编码好的、只编了一部分的、
    /// 一个字都没编的（空格、汉字、# ? % 原样）。路径里的 + 就是加号；文件服务器的地址不带查询，? 和 # 是名字里的。
    /// literal：整份列表都没编码过，% 就是百分号
    static func locate(_ raw: String, in folder: Place?, literal: Bool) -> Place? {
        var s = Substring(raw)
        let low = raw.prefix(8).lowercased()
        if low.hasPrefix("http://") || low.hasPrefix("https://") {
            let rest = s.dropFirst(low.hasPrefix("https") ? 8 : 7)
            s = rest.firstIndex(of: "/").map { rest[$0...] } ?? "/"
        }
        if !s.hasPrefix("/") {
            while s.hasPrefix("./") { s = s.dropFirst(2) }
            if s == "." { s = "" }
            guard let folder else { return s.isEmpty ? Place(href: "/", path: "/") : nil }
            guard var p = locate("/" + s, in: nil, literal: literal) else { return nil }
            if p.path == "/" { return folder }
            p.href = slashed(folder.href) + p.href.dropFirst()
            p.path = (folder.path == "/" ? "" : folder.path) + p.path
            return p
        }
        let b = Array(s.utf8)
        var href: [UInt8] = [], path: [UInt8] = []
        href.reserveCapacity(b.count + 16)
        path.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            let c = b[i]
            if c == 0x25, !literal, i + 2 < b.count, let x = hex(b[i + 1]), let y = hex(b[i + 2]) {
                href.append(contentsOf: b[i...(i + 2)])
                path.append(x << 4 | y)
                i += 3
                continue
            }
            // 没编码的服务器收到 + 有的当空格：编上
            if legal[Int(c)], !(literal && c == 0x2B) { href.append(c) } else { href.append(contentsOf: Array(escape(c).utf8)) }
            path.append(c)
            i += 1
        }
        // 不是 UTF-8（老的 Windows 服务器用 GBK）：认不出就把编码后的样子当名字，照样能放
        let gbk = String.Encoding(rawValue: 0x8000_0632)
        let text = String(validatingUTF8Bytes: path) ?? String(data: Data(path), encoding: gbk) ?? String(decoding: href, as: UTF8.self)
        let parts = text.split(separator: "/")
        // 往上跳的地址不收：正经的列表里不会有
        if parts.contains(where: { $0 == "." || $0 == ".." }) || text.utf8.contains(0) { return nil }
        return Place(href: String(decoding: href, as: UTF8.self), path: ("/" + parts.joined(separator: "/")).precomposedStringWithCanonicalMapping)
    }

    /// 这份列表是不是一个字都没编码（名字里的「%25」就是「%25」）：有一条的 % 后面不是两位十六进制、又带着编码时一定会换掉的字；
    /// 或者空格都是原样的，也没有哪条编过空格、汉字
    private static func unescaped(_ items: [WebDAVXML.Item]) -> Bool {
        var spaces = false, coded = false
        for i in items {
            let b = Array(i.href.utf8)
            var stray = false, raw = false
            for k in b.indices {
                if b[k] == 0x25 {
                    guard k + 2 < b.count, let x = hex(b[k + 1]), let y = hex(b[k + 2]) else { stray = true; continue }
                    if x << 4 | y == 0x20 || x >= 8 { coded = true }
                } else if !legal[Int(b[k])], b[k] != 0x5B, b[k] != 0x5D {
                    raw = true
                    if b[k] == 0x20 { spaces = true }
                }
            }
            if stray, raw { return true }
        }
        return spaces && !coded
    }

    /// 一份列表里直接在 folder 下面的东西。
    /// 反向代理改过前缀、跳转到别的路径、地址大小写不一样的服务器，回来的地址不在要的那个文件夹下面：
    /// 找出它自己那一条，把每样东西的名字接到我们的地址后面
    static func entries(_ items: [WebDAVXML.Item], in folder: Place) -> [Entry] {
        let literal = unescaped(items)
        let all = items.compactMap { i in locate(i.href, in: folder, literal: literal).map { (at: $0, item: i) } }
        let here = folder.path
        var there = here
        if !all.contains(where: { $0.at.path == here || parent($0.at.path) == here }), let top = all.min(by: { $0.at.path.utf8.count < $1.at.path.utf8.count })?.at.path {
            let under = top == "/" ? "/" : top + "/"
            if all.allSatisfy({ $0.at.path == top || $0.at.path.hasPrefix(under) }) { there = top }
            else if all.allSatisfy({ parent($0.at.path) == parent(top) }) { there = parent(top) }
            else { return [] }
        }
        var out: [Entry] = []
        out.reserveCapacity(all.count)
        for (at, item) in all where at.path != there && parent(at.path) == there {
            guard let cut = at.path.lastIndex(of: "/") else { continue }
            let name = String(at.path[at.path.index(after: cut)...])
            var e = Entry(href: at.href, path: at.path, name: name, isFolder: item.isFolder, size: item.size, modified: item.modified)
            if there != here {
                let last = at.href.split(separator: "/").last.map(String.init) ?? ""
                e.href = slashed(folder.href) + last + (at.href.hasSuffix("/") ? "/" : "")
                e.path = (here == "/" ? "" : here) + "/" + name
            }
            out.append(e)
        }
        return out
    }

    // MARK: 整棵收成清单

    /// 头一次收：读了这么多秒还没完，先把手上的交出来（测试里改小）
    nonisolated(unsafe) static var lead = 5.0

    /// 要列的一个文件夹
    private struct Stop: Sendable {
        var place: Place
        var depth = 0
        /// 占总进度的多少
        var weight: Double
        /// 第几层字幕文件夹：0 不是，1 是 Subs，2 是 Subs 里按集分的那一层
        var subs = 0
        /// 上面每一层的样子：和其中一层一模一样 = 链接绕回去了
        var above: [String] = []
    }

    /// 一个文件夹列完以后：要的文件、还要往下翻的文件夹
    private struct Found {
        var files: [Entry] = []
        var folders: [Stop] = []
        var deep = false
    }

    /// 从 roots（空的 = base）往下收。一次最多三个请求（本机的文件夹一个：硬盘来回找更慢）；一层一层来，结果和哪个请求先回来无关。
    /// 中间有文件夹没列成：上次在它下面的照旧留着，这份不给凭据（stamp），下次整份重来。
    /// 选中的文件夹自己列不成、或者中途连不上了：抛错，上次那份由调用方留着用。
    /// partial：还没收完就先交出来的（头一次收才给）：等过 lead 秒，往后每次等到三倍那么久，最多四次。每交一次整个片库要重算
    func catalog(roots: [ExternalRoot], previous: ExternalCatalog?, progress: (@Sendable (Double) -> Void)?,
                 partial: (@Sendable (ExternalCatalog) -> Void)? = nil) async throws -> ExternalCatalog {
        var tops: [Place] = []
        for p in (roots.isEmpty ? [home] : roots.map { place($0.id) }).sorted(by: { $0.path.utf8.count < $1.path.utf8.count })
        where !tops.contains(where: { $0.path == p.path || $0.path == "/" || p.path.hasPrefix($0.path + "/") }) { tops.append(p) }

        var level = tops.map { Stop(place: $0, weight: 1 / Double(tops.count)) }
        var visited = Set(tops.map(\.path)), files: [Entry] = [], failed: Set<String> = []
        var truncated = false, listed = 0, done = 0.0, said = 0.0
        let began = DispatchTime.now().uptimeNanoseconds
        var due = Self.lead, handed = 0
        /// 收了这么多的一份
        func build(_ files: [Entry]) -> ExternalCatalog {
            var (movies, shows) = ExternalNaming.build(files, roots: tops.map(\.path), picked: lister != nil), over = false
            if movies.count > ExternalLimits.movies { over = true; movies = Self.newest(movies, ExternalLimits.movies) { ($0.bare != true && $0.clip != true, $0.added) } }
            if shows.count > ExternalLimits.shows { over = true; shows = Self.newest(shows, ExternalLimits.shows) { ($0.bare != true, $0.added) } }
            return ExternalCatalog(movies: movies, shows: shows, truncated: over, naming: ExternalNaming.version)
        }
        while !level.isEmpty {
            if listed + level.count > ExternalLimits.folders {
                level = Array(level.prefix(ExternalLimits.folders - listed))
                truncated = true
                if level.isEmpty { break }
            }
            listed += level.count
            let stops = level
            var answers = [Result<Found, ExternalError>](repeating: .failure(.unreachable), count: stops.count)
            // 连着几个都不成：服务器停了或者被封了，后面的不用一个个试（一个就要等一分钟）
            var streak = 0
            try await withThrowingTaskGroup(of: (Int, Result<Found, ExternalError>).self) { group in
                var next = 0
                for _ in 0..<min(lister == nil ? 3 : 1, stops.count) { let i = next; next += 1; group.addTask { (i, await open(stops[i])) } }
                while let (i, r) = try await group.next() {
                    answers[i] = r
                    switch r {
                    case .success(let f):
                        streak = 0
                        done += stops[i].weight / Double(f.folders.count + 1)
                    case .failure(let e):
                        if e == .cancelled { throw e }
                        if e != .forbidden, e != .notFound, e != .signIn { streak += 1 }
                        done += stops[i].weight
                    }
                    if done - said >= 0.005 { said = min(done, 1); progress?(said * 0.98) }
                    if Task.isCancelled { throw ExternalError.cancelled }
                    if let partial, previous == nil, handed < 4 {
                        let past = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9
                        if past >= due {
                            // 一层里可能就是几百部：不等这一层列完
                            let got = files + answers.flatMap { a -> [Entry] in if case .success(let f) = a { return f.files } else { return [] } }
                            var c = build(got.sorted { $0.path < $1.path })
                            if !c.movies.isEmpty || !c.shows.isEmpty {
                                c.truncated = true
                                partial(c)
                                handed += 1
                                due = past * 3
                            }
                        }
                    }
                    if streak >= 6 {
                        for k in next..<max(next, stops.count) { answers[k] = r }
                        next = stops.count
                    }
                    if next < stops.count { let i = next; next += 1; group.addTask { (i, await open(stops[i])) } }
                }
            }
            level = []
            var problems: [ExternalError] = []
            for (stop, answer) in zip(stops, answers) {
                switch answer {
                case .success(let f):
                    files += f.files
                    if f.deep { truncated = true }
                    for s in f.folders where visited.insert(s.place.path).inserted { level.append(s) }
                case .failure(let e):
                    problems.append(e)
                    failed.insert(stop.place.path)
                }
            }
            let lost = problems.first { e in
                switch e {
                case .unreachable, .localNetworkDenied, .untrusted, .badAddress, .unplugged, .unpicked: return true
                default: return false
                }
            }
            if stops[0].depth == 0 {
                if let e = lost ?? (problems.count == stops.count ? problems.first : problems.first { $0 == .signIn }) { throw e }
            } else if streak >= 6 || lister != nil, let e = lost { throw e }       // 硬盘拔了：说得准，不用再试几个
            // 几十万个文件的公开服务器：名单先撑爆内存
            if files.count > 150_000 { truncated = true; break }
        }

        if !failed.isEmpty, let previous { files += Self.remembered(previous, below: failed) }
        files.sort { $0.path < $1.path }
        let stamp = failed.isEmpty ? Self.stamp(files, tops, truncated) : nil
        if let previous, let stamp, previous.version == ExternalCatalog.current, previous.stamp == stamp {
            progress?(1)
            return previous
        }
        var all = build(files)
        if Task.isCancelled { throw ExternalError.cancelled }
        progress?(1)
        (all.truncated, all.stamp) = (all.truncated || truncated, stamp)
        return all
    }

    /// 列一个文件夹，挑出要的。连不上的隔一会儿再试一次（手机换网、NAS 的硬盘刚转起来）
    private func open(_ stop: Stop) async -> Result<Found, ExternalError> {
        for turn in 0... {
            do {
                let l = stop.depth == 0 ? try await list(stop.place.path, knock: true) : try await children(of: stop.place)
                return .success(Self.sift(l, stop))
            } catch let e as ExternalError {
                guard e == .unreachable, turn == 0, (try? await pause(patience)) != nil else { return .failure(Task.isCancelled ? .cancelled : e) }
            } catch { return .failure(error is CancellationError ? .cancelled : .badResponse) }
        }
        return .failure(.unreachable)
    }

    private static func sift(_ list: [Entry], _ stop: Stop) -> Found {
        var f = Found()
        let l = list.sorted { $0.path < $1.path }
        let look = ExternalPath.hash(l.map { "\($0.name)|\($0.size ?? -1)|\($0.modified ?? "")|\($0.isFolder)" }.joined(separator: "\n"))
        if l.count > 1, stop.above.contains(look) { return f }
        let videos = l.contains { !$0.isFolder && ExternalNaming.isVideo($0.name) && !ExternalNaming.isImage($0.name) }
        for e in l {
            if ExternalNaming.isSystem(e.name) { continue }
            guard e.isFolder else {
                if ExternalNaming.isSubtitle(e.name) || stop.subs == 0 && ExternalNaming.isVideo(e.name) { f.files.append(e) }
                continue
            }
            var next = Stop(place: Place(href: e.href, path: e.path), depth: stop.depth + 1, weight: 0, above: stop.above + [look])
            if stop.subs > 0 || ExternalNaming.isSubtitleFolder(e.name) {
                // 字幕文件夹只有旁边有影片的才翻；里面最多再分一层（按集放的）
                guard stop.subs == 1 || stop.subs == 0 && videos else { continue }
                next.subs = stop.subs + 1
            } else if ExternalNaming.isExtraFolder(e.name, besideVideos: videos) { continue }
            if next.depth > ExternalLimits.depth { f.deep = f.deep || next.subs == 0; continue }
            f.folders.append(next)
        }
        for i in f.folders.indices { f.folders[i].weight = stop.weight / Double(f.folders.count + 1) }
        return f
    }

    /// 上次的清单里，在这些文件夹下面的文件（连同字幕）
    private static func remembered(_ c: ExternalCatalog, below failed: Set<String>) -> [Entry] {
        var out: [Entry] = []
        func keep(_ href: String, _ size: Int64?, _ modified: String?) {
            guard let p = locate(href, in: nil, literal: false), let cut = p.path.lastIndex(of: "/") else { return }
            var up = parent(p.path)
            while !failed.contains(up) {
                if up == "/" { return }
                up = parent(up)
            }
            out.append(Entry(href: p.href, path: p.path, name: String(p.path[p.path.index(after: cut)...]), isFolder: false, size: size, modified: modified))
        }
        func keep(_ f: ExternalFile) {
            guard let href = f.href else { return }
            keep(href, f.size, f.modified)
            for s in f.subs ?? [] { keep(s.href, nil, nil) }
        }
        for m in c.movies { m.files.forEach(keep) }
        for s in c.shows { for n in s.seasons { for e in n.episodes { keep(e.file) } } }
        return out
    }

    /// 一样的目录算出一样的凭据。认名字的规矩改了（ExternalNaming.version）要重新收一遍，所以也算进去
    private static func stamp(_ files: [Entry], _ tops: [Place], _ truncated: Bool) -> String {
        var s = "\(ExternalNaming.version)|\(truncated)|" + tops.map(\.path).sorted().joined(separator: "|") + "\n"
        for f in files { s += "\(f.path)|\(f.size ?? -1)|\(f.modified ?? "")\n" }
        return ExternalPath.hash(s)
    }

    /// 超了上限：先留有片名的，再留最近收进来的，次序不变。自己拍的几千段不把片子挤出去
    static func newest<T>(_ l: [T], _ n: Int, _ rank: (T) -> (named: Bool, added: String?)) -> [T] {
        let marks = l.map(rank)
        let keep = Set(l.indices.sorted { a, b in (marks[a].named ? 1 : 0, marks[a].added ?? "", b) > (marks[b].named ? 1 : 0, marks[b].added ?? "", a) }.prefix(n))
        return l.indices.filter { keep.contains($0) }.map { l[$0] }
    }

    // MARK: 放

    /// 文件的地址（不带口令；要登录的由发请求的那一层带上）
    func stream(_ file: ExternalFile) -> ExternalStream {
        ExternalStream(url: file.href.flatMap { URL(string: origin + $0) }, container: file.container, size: file.size,
                       subtitles: (file.subs ?? []).compactMap { s in
                           guard let u = URL(string: origin + s.href) else { return nil }
                           let words = s.name.lowercased().split { !$0.isLetter }
                           return ExternalStreamSubtitle(url: u, ext: s.ext, lang: s.lang, name: s.name,
                                                         forced: words.contains("forced"), isDefault: words.contains("default"))
                       })
    }
}

/// 一个文件夹里直接有什么（不含它自己）。top：整个片库最上面的那一层
protocol FolderLister: Sendable {
    func list(_ folder: WebDAVClient.Place, top: Bool) async throws -> [WebDAVClient.Entry]
}

/// 能带着一个 FolderLister 的出口（ExternalHTTP）
protocol FolderTransport: ExternalTransport {
    var lister: FolderLister? { get }
}

private extension String {
    /// 不是合法的 UTF-8 回 nil（String(decoding:) 会悄悄换成 �）
    init?(validatingUTF8Bytes b: [UInt8]) {
        guard let s = String(bytes: b, encoding: .utf8) else { return nil }
        self = s
    }
}
