import Foundation
#if canImport(FoundationXML)
import FoundationXML        // Linux 上 XMLParser 单独在一个模块里
#endif

/// PROPFIND 的回应（207 multistatus）→ 一条条的地址、大小、日期。
/// 各家的写法差很多：前缀 D: / d: / lp1: / a: / 没有前缀，一条里好几个 propstat（200 的一份、404 的一份），
/// 日期 RFC 1123 / ISO 8601。这里只按标签的本名认，地址原样交出去（怎么解码见 WebDAVClient.locate）
enum WebDAVXML {
    struct Item: Equatable, Sendable {
        var href: String
        var isFolder = false
        var size: Int64?
        /// ISO 8601
        var modified: String?
    }

    /// 不是 multistatus、或者中途断了：抛 badResponse（缺了半截的列表不能当真，会以为文件没了）
    static func parse(_ data: Data) throws -> [Item] {
        guard let root = root(data) else { throw ExternalError.badResponse }
        // 只把根标签往后那一截、确定是 UTF-8 的交给解析器：声明里乱写的编码、标签名里的坏字节、
        // 空的处理指令（<?x?>）都会让 Linux 上的 XMLParser 崩掉，声明本来也用不着
        let body = data.subdata(in: root..<data.endIndex)
        if String(bytes: body, encoding: .utf8) != nil, !hasInstruction(body), let l = run(body) { return l }
        // 自己拼 XML 的小服务器：名字里的 & 没转义、混着控制字符、不是 UTF-8。修一遍再解一次
        var text = String(decoding: body, as: UTF8.self)
        if String(decoding: data[..<root], as: UTF8.self).lowercased().contains("encoding=\"gb"),
           let s = String(data: body, encoding: String.Encoding(rawValue: 0x8000_0632)) { text = s }      // GB 18030
        if let l = run(repair(text)) { return l }
        throw ExternalError.badResponse
    }

    private static func hasInstruction(_ d: Data) -> Bool {
        d.withUnsafeBytes { b in
            var last: UInt8 = 0
            for c in b { if c == 0x3F, last == 0x3C { return true }; last = c }
            return false
        }
    }

    private static func run(_ data: Data) -> [Item]? {
        let reader = Reader()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = true
        p.shouldReportNamespacePrefixes = false
        p.shouldResolveExternalEntities = false
        p.delegate = reader
        _ = p.parse()        // 前缀没声明之类的小毛病它也回 false：成不成看 reader 收没收全
        return reader.complete ? reader.items : nil
    }

    /// 根标签从哪儿开始；前面的声明、注释和多出来的空行跳过。
    /// 带 DOCTYPE 的一律不收：multistatus 里不会有，多半是网页，也省得别人拿实体展开来耗内存
    private static func root(_ d: Data) -> Data.Index? {
        var i = d.startIndex
        if d.starts(with: [0xEF, 0xBB, 0xBF]) { i += 3 }
        while i < d.endIndex, d[i] <= 0x20 { i += 1 }
        let start = i
        while i < d.endIndex, d.distance(from: start, to: i) < 65536 {
            if d[i] != 0x3C { i += 1; continue }
            guard i + 3 < d.endIndex else { return nil }
            if d[i + 1] == 0x3F {                                                   // <?xml … ?>
                guard let e = d.range(of: Data("?>".utf8), in: i..<d.endIndex) else { return nil }
                i = e.upperBound
            } else if d[i + 1] == 0x21 {                                            // <!-- … -->，别的 <! 都不要
                guard d[i + 2] == 0x2D, d[i + 3] == 0x2D, let e = d.range(of: Data("-->".utf8), in: i..<d.endIndex) else { return nil }
                i = e.upperBound
            } else { return i }
        }
        return nil
    }

    private static func repair(_ text: String) -> Data {
        let b = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(b.count + 64)
        func at(_ i: Int, _ s: StaticString) -> Bool {
            i + s.utf8CodeUnitCount <= b.count && s.withUTF8Buffer { p in p.indices.allSatisfy { b[i + $0] == p[$0] } }
        }
        /// 从 i 起找这几个字，回它后面的位置；没有就到底
        func past(_ i: Int, _ s: StaticString) -> Int {
            var k = i
            while k < b.count { if at(k, s) { return k + s.utf8CodeUnitCount }; k += 1 }
            return b.count
        }
        var i = 0
        while i < b.count {
            let c = b[i]
            if c < 0x20, c != 9, c != 10, c != 13 { i += 1; continue }
            if c == 0x3C, i + 1 < b.count, b[i + 1] == 0x3F { i = past(i + 2, "?>"); continue }
            if c == 0x3C, at(i, "<!--") { i = past(i + 4, "-->"); continue }
            if c == 0x3C, at(i, "<![CDATA[") {                                      // 里面的 & 和 < 都是字
                let end = past(i, "]]>")
                out.append(contentsOf: b[i..<end].filter { $0 >= 0x20 || $0 == 9 || $0 == 10 || $0 == 13 })
                i = end
                continue
            }
            if c == 0x26 {
                switch entity(b, i) {
                case .fine: break
                case .illegal(let end): i = end; continue
                case .bare: out.append(contentsOf: Array("&amp;".utf8)); i += 1; continue
                }
            }
            out.append(c)
            i += 1
        }
        return Data(out)
    }

    private enum Entity { case fine, illegal(Int), bare }

    private static func entity(_ b: [UInt8], _ i: Int) -> Entity {
        guard let end = b[(i + 1)..<min(b.count, i + 12)].firstIndex(of: 0x3B) else { return .bare }
        let name = String(decoding: b[(i + 1)..<end], as: UTF8.self)
        if ["amp", "lt", "gt", "quot", "apos"].contains(name) { return .fine }
        guard name.hasPrefix("#") else { return .bare }
        let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
        guard let n = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10) else { return .bare }
        return n < 0x20 && n != 9 && n != 10 && n != 13 || n > 0x10FFFF || (0xD800...0xDFFF).contains(n) || n == 0xFFFE || n == 0xFFFF
            ? .illegal(end + 1) : .fine
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var items: [Item] = []
        /// multistatus 开了头也收了尾，中间没有解不下去的地方
        var complete: Bool { root && closed && !broken }

        private var root = false, closed = false, broken = false
        private var depth = 0
        private var inResponse = false, inStat = false, inType = false
        /// 正在收哪个标签里的字
        private var field = ""
        private var text = ""
        private var item = Item(href: "")
        /// 这一条自己的状态（没有 propstat 的那种写法：「这个文件你看不了」）
        private var refused = false
        private var typed = false
        private var stat = Stat()

        private struct Stat {
            var ok = true, typed = false, folder = false
            var size: Int64?
            var modified: String?
        }

        private static let wanted: Set<String> = ["href", "status", "getcontentlength", "getlastmodified", "iscollection"]

        /// 只认 DAV: 名下的；没写命名空间的也收（小服务器常漏）
        private func name(_ e: String, _ ns: String?) -> String? {
            if let ns, !ns.isEmpty, !ns.uppercased().hasPrefix("DAV") { return nil }
            guard let i = e.lastIndex(of: ":") else { return e.lowercased() }
            return e[e.index(after: i)...].lowercased()
        }

        func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI ns: String?, qualifiedName q: String?, attributes: [String: String] = [:]) {
            depth += 1
            let n = name(e, ns)
            if depth == 1 {
                root = n == "multistatus"
                if !root { parser.abortParsing() }
                return
            }
            guard let n else { return }
            switch n {
            case "response":
                inResponse = true; inStat = false; refused = false; typed = false
                item = Item(href: "")
            case "propstat":
                inStat = true
                stat = Stat()
            case "resourcetype":
                inType = true
                stat.typed = true
            case "collection":
                if inType { stat.folder = true }
            default:
                guard inResponse, Self.wanted.contains(n) else { return }
                // 属性里面也可能有 href（锁、所有者）：只认一条的第一个、propstat 外面的
                if n == "href", inStat || !item.href.isEmpty { return }
                field = n
                text = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters s: String) { if !field.isEmpty { text += s } }

        func parser(_ parser: XMLParser, foundCDATA d: Data) { if !field.isEmpty { text += String(decoding: d, as: UTF8.self) } }

        func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI ns: String?, qualifiedName q: String?) {
            depth -= 1
            if depth == 0 { closed = true; return }
            guard let n = name(e, ns) else { return }
            if n == field {
                take(n, text.trimmingCharacters(in: .whitespacesAndNewlines))
                field = ""
                text = ""
                return
            }
            switch n {
            case "resourcetype":
                inType = false
            case "propstat":
                inStat = false
                guard stat.ok else { return }
                if stat.typed { typed = true }
                if stat.folder { item.isFolder = true }
                if let s = stat.size { item.size = s }
                if let m = stat.modified { item.modified = m }
            case "response":
                inResponse = false
                if refused || item.href.isEmpty { return }
                // 没说是文件还是文件夹：看地址结尾有没有斜杠
                if !typed, !item.isFolder, item.href.hasSuffix("/") { item.isFolder = true }
                if item.isFolder { item.size = nil }
                items.append(item)
            default: break
            }
        }

        private func take(_ n: String, _ s: String) {
            switch n {
            case "href": item.href = s
            case "status":
                // 「HTTP/1.1 200 OK」
                let code = s.split(separator: " ").lazy.compactMap { Int($0) }.first ?? 200
                let ok = (200..<300).contains(code)
                if inStat { stat.ok = ok } else { refused = !ok }
            case "getcontentlength": if let v = Int64(s), v >= 0 { stat.size = v }
            case "getlastmodified": stat.modified = WebDAVXML.date(s)
            case "iscollection": if s == "1" || s.lowercased() == "true" { stat.folder = true }
            default: break
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred error: Error) {
            // 200 – 204 是命名空间没声明，字照样读得出来；收了尾以后再出的错（后面多几个字节）不要紧
            let code = (error as NSError).code
            if !closed, !(200...204).contains(code) { broken = true }
        }
    }

    // MARK: 日期

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// 「Mon, 12 Jan 1998 09:25:56 GMT」「Monday, 12-Jan-98 09:25:56 GMT」「Mon Jan 12 09:25:56 1998」「1998-01-12T09:25:56+08:00」
    /// → 「1998-01-12T09:25:56Z」。不用 DateFormatter：几万个文件一个个过它要好几秒
    static func date(_ s: String) -> String? {
        let b = Array(s.utf8)
        var nums: [(v: Int, len: Int)] = []
        var month = 0, clock: [Int] = [], shift = 0
        var i = 0
        func digit(_ k: Int) -> Bool { k < b.count && b[k] >= 48 && b[k] <= 57 }
        func number(_ k: inout Int) -> (v: Int, len: Int) {
            var v = 0, n = 0
            while digit(k), n < 9 { v = v * 10 + Int(b[k] - 48); k += 1; n += 1 }
            return (v, n)
        }
        let iso = b.count >= 10 && digit(0) && digit(3) && b[4] == 45
        while i < b.count {
            let c = b[i]
            if digit(i) {
                let n = number(&i)
                if i < b.count, b[i] == 58, digit(i + 1) {                                   // 时:分[:秒]
                    clock = [n.v]
                    while clock.count < 3, i < b.count, b[i] == 58, digit(i + 1) { i += 1; clock.append(number(&i).v) }
                    if i < b.count, b[i] == 46 { i += 1; _ = number(&i) }
                } else { nums.append(n) }
                if nums.count > 4 { return nil }
            } else if c == 43 || c == 45, !clock.isEmpty, digit(i + 1) {                        // +08:00 / -0500
                i += 1
                let h = number(&i)
                var m = 0
                if h.len <= 2, i < b.count, b[i] == 58 { i += 1; m = number(&i).v }
                let mins = h.len <= 2 ? h.v * 60 + m : h.v / 100 * 60 + h.v % 100
                shift = c == 43 ? mins : -mins
            } else if (c | 32) >= 97 && (c | 32) <= 122 {
                let from = i
                while i < b.count, (b[i] | 32) >= 97, (b[i] | 32) <= 122 { i += 1 }
                if month == 0, i - from >= 3, let m = months.firstIndex(of: String(decoding: b[from..<(from + 3)], as: UTF8.self).lowercased()) { month = m + 1 }
            } else { i += 1 }
        }
        var y = 0, d = 0
        if iso {
            guard nums.count >= 3 else { return nil }
            y = nums[0].v; month = nums[1].v; d = nums[2].v
        } else {
            guard nums.count >= 2 else { return nil }
            d = nums[0].v; y = nums[1].v
            if nums[1].len == 2 { y += y < 70 ? 2000 : 1900 }
        }
        // 1970 年以前的是「不知道」（Go 的零值是公元 1 年，Windows 的是 1601 年）
        guard (1971...2200).contains(y), (1...12).contains(month), (1...31).contains(d), abs(shift) <= 14 * 60 else { return nil }
        while clock.count < 3 { clock.append(0) }
        guard clock[0] < 24, clock[1] < 60, clock[2] <= 60 else { return nil }
        var h = clock[0], min = clock[1]
        let sec = Swift.min(clock[2], 59)
        if shift != 0 {
            let t = days(y, month, d) * 1440 + h * 60 + min - shift
            let day = t >= 0 ? t / 1440 : (t - 1439) / 1440
            (y, month, d) = civil(day)
            let left = t - day * 1440
            h = left / 60; min = left % 60
        }
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        return "\(y)-\(two(month))-\(two(d))T\(two(h)):\(two(min)):\(two(sec))Z"
    }

    /// 公历日期 ↔ 从 1970-01-01 起的天数
    private static func days(_ y: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y - 1 : y
        let era = y / 400, yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
    }

    private static func civil(_ n: Int) -> (Int, Int, Int) {
        let z = n + 719468, era = z / 146097, doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let m = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, doy - (153 * mp + 2) / 5 + 1)
    }
}
