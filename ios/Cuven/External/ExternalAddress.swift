import Foundation

/// 用户手打的服务器地址。协议、端口常常没写；有的是从浏览器里整条抄来的（…/web/index.html#!/home）；
/// 中文输入法下会打出全角的冒号、斜杠和句号。这里拆开、理好，给出该挨个去试的几个地址。
/// 只看字面，不连网；一个地址是不是真的，由 EmbyClient.identify / WebDAVClient.check 去问
enum ExternalAddress {
    /// 最值得先试的在前，结尾都没有 /，里面没有用户名密码。写得不成样子的（没有主机、端口不对、smb://）是空的。
    /// 外网的主机先试加密的：两样都通时不该走明文
    static func candidates(_ raw: String, kind: ExternalKind) -> [String] {
        guard let p = split(raw) else { return [] }
        let home = isLocal(p.host)
        var out: [String] = []
        func add(_ scheme: String, _ port: Int?) {
            if port == (scheme == "https" ? 80 : 443) { return }
            let usual = port == (scheme == "https" ? 443 : 80)
            let s = "\(scheme)://\(p.host)" + (port == nil || usual ? "" : ":\(port ?? 0)") + p.path(kind)
            if !out.contains(s), URL(string: s)?.host != nil { out.append(s) }
        }
        switch (kind, p.scheme, p.port) {
        case (_, "https"?, let port?):
            add("https", port)                                  // 明说了要加密：不替用户降成明文
        case (.webdav, "https"?, nil):
            add("https", nil)
        case (.webdav, "http"?, let port?):
            add("http", port); add("https", port)
        case (.webdav, "http"?, nil):
            // WebDAV 头一个请求就带着密码：外网的先试一下加密的那边通不通
            if home { add("http", nil); add("https", nil) } else { add("https", nil); add("http", nil) }
        case (.webdav, _, let port):
            add("https", port); add("http", port)
        case (_, "https"?, nil):
            // 家里那台的 443 多半是路由器或者 NAS 自己的网页
            if home { add("https", 8920); add("https", nil) } else { add("https", nil); add("https", 8920) }
        case (_, "http"?, let port?):
            add("http", port); add("https", port)
        case (_, "http"?, nil):
            if home { add("http", 8096); add("http", nil) } else { add("http", nil); add("http", 8096) }
            add("https", nil); add("https", 8920)
        case (_, _, let port?):
            let secure = [443, 8443, 8920, 9443].contains(port) || !home && port != 80 && port != 8096
            add(secure ? "https" : "http", port); add(secure ? "http" : "https", port)
        case (_, _, nil):
            if home { add("http", 8096); add("https", 8920); add("http", nil); add("https", nil) }
            else { add("https", nil); add("https", 8920); add("http", 8096); add("http", nil) }
        }
        return out
    }

    /// 地址里夹着的「用户名:密码@」。只写了用户名的，密码是空的
    static func credentials(_ raw: String) -> (username: String, password: String)? { split(raw)?.login }

    /// 写明了的协议（没写是 nil）和主机名
    static func parts(_ raw: String) -> (scheme: String?, host: String)? { split(raw).map { ($0.scheme, $0.host) } }

    /// 走 http 去外网的主机：密码会明文经过沿途的网络。家里的、Tailscale 这类虚拟内网的不算
    static func isPlainPublic(_ base: String) -> Bool {
        guard let p = split(base) else { return true }          // 拆不开的当外网的
        return p.scheme != "https" && !isLocal(p.host)
    }

    // MARK: 拆

    private struct Parts {
        /// http / https；没写是 nil
        var scheme: String?
        var login: (username: String, password: String)?
        /// 小写；IPv6 带着方括号
        var host = ""
        var port: Int?
        var folders: [String] = []

        /// 媒体服务器：网页客户端那一截（/web/index.html）不是服务器的地址
        func path(_ kind: ExternalKind) -> String {
            var f = folders
            if kind.isMediaServer {
                if f.last?.lowercased() == "index.html" { f.removeLast() }
                if f.last?.lowercased() == "web" { f.removeLast() }
            }
            return f.map { "/" + $0 }.joined()
        }
    }

    private static func split(_ raw: String) -> Parts? {
        // 从聊天、网页里复制来的会夹着看不见的字符（零宽空格、方向标记）
        let junk = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let own = Array(raw.trimmingCharacters(in: junk).unicodeScalars.prefix(4096))
        // 一个换一个，两份的下标对得上：认结构看 s，用户名密码和路径拿原来的
        let s = own.map(half)
        func text(_ r: Range<Int>) -> String { String(String.UnicodeScalarView(s[r])) }
        func original(_ r: Range<Int>) -> String { String(String.UnicodeScalarView(own[r])) }
        func isSlash(_ i: Int) -> Bool { i < s.count && (s[i] == "/" || s[i] == "\\") }

        var p = Parts(), at = 0
        // 输入框里先填着 https://、又整条贴进来的会有两遍：听后面那个
        for _ in 0..<3 {
            var i = at
            while i < s.count, s[i].isASCII, s[i].properties.isAlphabetic { i += 1 }
            let word = text(at..<i).lowercased(), colon = i < s.count && s[i] == ":"
            let known = ["http": "http", "https": "https", "webdav": "http", "webdavs": "https", "dav": "http", "davs": "https"][word]
            // 「http//…」漏了冒号的也认
            guard isSlash(colon ? i + 1 : i), colon || known != nil && isSlash(i + 1) else { break }
            guard let known else {
                if isSlash(i + 2) { return nil }        // smb://、ftp://
                break
            }
            p.scheme = known
            at = colon ? i + 1 : i
            while isSlash(at) { at += 1 }
        }
        guard at < s.count else { return nil }

        let end = s[at...].firstIndex { "/\\?#".unicodeScalars.contains($0) } ?? s.count
        if let mark = s[at..<end].lastIndex(of: "@") {
            let cut = s[at..<mark].firstIndex(of: ":") ?? mark
            func plain(_ r: Range<Int>) -> String { original(r).removingPercentEncoding ?? original(r) }
            let user = plain(at..<cut)
            if !user.isEmpty { p.login = (user, cut < mark ? plain(cut + 1..<mark) : "") }
            at = mark + 1
        }

        var name = s[at..<end].filter { !junk.contains($0) }[...]
        if name.first == "[" || name.filter({ $0 == ":" }).count > 1 {        // IPv6
            let open = name.first == "["
            if open { name = name.dropFirst() }
            let close = open ? name.firstIndex(of: "]") : name.endIndex
            guard let close else { return nil }
            let v6 = String(String.UnicodeScalarView(name[..<close])).lowercased()
            guard v6.contains(":"), v6.unicodeScalars.allSatisfy({ "0123456789abcdef:.".unicodeScalars.contains($0) }) else { return nil }
            p.host = "[\(v6)]"
            name = open ? name[close...].dropFirst() : []
            guard name.isEmpty || name.first == ":" else { return nil }
        } else {
            let cut = name.firstIndex(of: ":") ?? name.endIndex
            p.host = String(String.UnicodeScalarView(name[..<cut])).lowercased()
            while p.host.hasSuffix(".") { p.host.removeLast() }
            guard isHost(p.host) else { return nil }
            name = name[cut...]
        }
        if name.count > 1 {
            guard let n = Int(String(String.UnicodeScalarView(name.dropFirst()))), (1...65535).contains(n) else { return nil }
            p.port = n
        }

        // 路径里的全角字符可能就是文件夹的名字（「影视（4K）」）：只有斜杠也打成全角的，才当是输入法没切
        let stop = s[end...].firstIndex { $0 == "?" || $0 == "#" } ?? s.count
        let typo = end < s.count && own[end] != s[end]
        for part in (typo ? text(end..<stop) : original(end..<stop)).split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
            if part == "." { continue }
            if part == ".." { _ = p.folders.popLast(); continue }
            p.folders.append(encode(part))
        }
        return p
    }

    /// 全角换半角；「。」是中文输入法里的点
    private static func half(_ c: Unicode.Scalar) -> Unicode.Scalar {
        switch c.value {
        case 0xFF01...0xFF5E: return Unicode.Scalar(c.value - 0xFEE0) ?? c
        case 0x3000: return " "
        case 0x3002, 0xFF61: return "."
        default: return c
        }
    }

    private static func isHost(_ h: String) -> Bool {
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        guard !h.isEmpty, h.utf8.count <= 253, labels.allSatisfy({ !$0.isEmpty }) else { return false }
        for c in h.unicodeScalars where c.isASCII {
            guard c.properties.isAlphabetic || "0123456789-._".unicodeScalars.contains(c) else { return false }
        }
        // 全是数字的只能是一个写全了的 IPv4
        return !labels.allSatisfy { Int($0) != nil } || ipv4(h) != nil
    }

    private static let legal = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@".utf8)

    /// 编码过的（%E5…）原样留着，没编码的编上：两种写法用户都会贴
    private static func encode(_ part: Substring) -> String {
        let b = Array(part.utf8)
        func isHex(_ i: Int) -> Bool { i < b.count && Character(Unicode.Scalar(b[i])).isHexDigit }
        var out = ""
        for (i, c) in b.enumerated() {
            if legal.contains(c) || c == 0x25 && isHex(i + 1) && isHex(i + 2) { out.unicodeScalars.append(Unicode.Scalar(c)) }
            else { out += "%" + (c < 16 ? "0" : "") + String(c, radix: 16, uppercase: true) }
        }
        return out
    }

    // MARK: 家里的还是外网的

    private static func ipv4(_ h: String) -> [Int]? {
        let n = h.split(separator: ".", omittingEmptySubsequences: false).map { $0.count <= 3 ? Int($0) ?? -1 : -1 }
        return n.count == 4 && n.allSatisfy { (0...255).contains($0) } ? n : nil
    }

    private static func isLocal(_ host: String) -> Bool {
        if host.hasPrefix("[") { return isLocal6(String(host.dropFirst().dropLast())) }
        if let n = ipv4(host) {
            switch (n[0], n[1]) {
            case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31): return true
            case (100, 64...127): return true                   // 运营商内网，Tailscale 也用这一段
            default: return false
            }
        }
        // 没有点的是局域网里的机器名；「134744072」「0x8080808」是换了写法的 IP，不算
        if !host.contains(".") { return host.first.map { !$0.isNumber } ?? false }
        return [".local", ".lan", ".home", ".internal", ".localdomain", ".intranet", ".private", ".home.arpa", ".ts.net", ".localhost"].contains { host.hasSuffix($0) }
    }

    private static func isLocal6(_ h: String) -> Bool {
        if h == "::1" { return true }
        if h.hasPrefix("::ffff:"), let v4 = h.split(separator: ":").last, ipv4(String(v4)) != nil { return isLocal(String(v4)) }
        guard let first = h.split(separator: ":", omittingEmptySubsequences: false).first, let g = UInt16(first, radix: 16) else { return false }
        return g & 0xFE00 == 0xFC00 || g & 0xFFC0 == 0xFE80     // ULA、链路本地
    }
}
