import Foundation

/// 播放器菜单里的一条，是用户服务器上的第几条；反过来，服务器记着的那条在菜单里叫什么。
/// 对得准才算：报错了，电视上接着看时放的就是别的语言。
///
/// 本机换封装的（ExternalReel）、服务器转码的（ExternalRelay），菜单是主列表里写出来的，名字各不相同，照着列表认；
/// MP4 是文件自己的轨道，只有同一种语言两边都只有一条时才认
struct ExternalTracks: Sendable {
    /// 主列表里的一条
    struct Entry: Equatable, Sendable {
        var isAudio: Bool
        var name: String
        var lang: String
        /// 服务器上的编号；nil：不在服务器上（Cuven 找来的、两条并成的），或者对不准
        var index: Int?
        /// 不是服务器上的
        var isOurs = false
    }

    private(set) var entries: [Entry] = []
    private let server: [ExternalServerTrack]
    /// Cuven 另找来的字幕是哪几种语言：MP4 的菜单里分不出在放的是它，还是服务器上的
    private let ours: Set<String>

    /// lines：主列表里 #EXT-X-MEDIA 那几行；index：片子的索引（服务器转码的没有）；beside：旁边那几条字幕（x0、x1…）；
    /// sound：服务器转码的那一份里是哪条声音
    init(_ lines: [String], index x: RemuxIndex?, beside: [ExternalReel.Sidecar], sound: Int? = nil, server: [ExternalServerTrack]) {
        self.server = server
        ours = Set(beside.filter { $0.index == nil && $0.place != .more }.map { Self.base($0.lang) })
        // 影片里的几条：两边数得一样多、语言也都对得上，才按先后对
        func pair(_ langs: [String], audio: Bool) -> [Int]? {
            let own = server.filter { $0.isAudio == audio && !$0.isExternal }
            return own.count == langs.count && zip(own, langs).allSatisfy { Self.same($0.lang, $1) } ? own.map(\.index) : nil
        }
        let sounds = x.flatMap { pair($0.audio.map(\.lang), audio: true) }, texts = x.flatMap { pair($0.subs.map(\.lang), audio: false) }
        entries = lines.compactMap { l in
            guard let name = Self.value("NAME", l), let lang = Self.value("LANGUAGE", l) else { return nil }
            var e = Entry(isAudio: l.contains("TYPE=AUDIO"), name: name, lang: lang)
            let uri = Self.value("URI", l) ?? "", n = Int(uri.dropFirst().prefix { $0 != "." })
            func at(_ list: [Int]?, _ i: Int?) -> Int? { list.flatMap { l in i.flatMap { l.indices.contains($0) ? l[$0] : nil } } }
            switch uri.first {
            case nil: e.index = x == nil ? sound : at(sounds, x?.muxed)
            case "a", "t": e.index = at(sounds, n)
            case "y": e.index = n
            case "s": e.index = at(texts, n)
            case "x":
                if let n, beside.indices.contains(n) { (e.index, e.isOurs) = (beside[n].index, beside[n].index == nil) }
            default: e.isOurs = true
            }
            return e
        }
    }

    /// 菜单里选着的这一条是服务器上的第几条
    func index(audio: Bool, tag: String, name: String) -> Int? {
        let mine = entries.filter { $0.isAudio == audio }
        guard mine.isEmpty else {
            // 听障字幕，系统会在名字后面再加几个字
            let hit = mine.first { $0.name == name } ?? only(mine.filter { !$0.name.isEmpty && name.hasPrefix($0.name) })
            return hit?.index
        }
        let there = server.filter { $0.isAudio == audio && !(audio && $0.isExternal) }
        if audio, there.count == 1 { return there[0].index }
        guard !Self.base(tag).isEmpty, audio || !ours.contains(Self.base(tag)) else { return nil }
        return only(there.filter { Self.base($0.lang ?? "") == Self.base(tag) })?.index
    }

    /// 只有一条音轨的文件，播放器不说在放哪条
    var onlySound: Int? { only(server.filter { $0.isAudio && !$0.isExternal })?.index }

    /// 服务器上的第 index 条在菜单里叫什么
    func entry(_ index: Int, audio: Bool) -> (tag: String, name: String)? {
        let mine = entries.filter { $0.isAudio == audio }
        if !mine.isEmpty { return mine.first { $0.index == index }.map { ($0.lang, $0.name) } }
        guard let t = server.first(where: { $0.index == index && $0.isAudio == audio }), let lang = t.lang,
              server.filter({ $0.isAudio == audio && Self.base($0.lang ?? "") == Self.base(lang) }).count == 1 else { return nil }
        return (lang, "")
    }

    private func only<T>(_ list: [T]) -> T? { list.count == 1 ? list[0] : nil }

    /// 中文只看是不是中文（简体、繁体、粤语各家写得不一样）；有一边没写的不算对不上
    private static func same(_ a: String?, _ b: String) -> Bool {
        let a = base(a ?? ""), b = base(b)
        return a.isEmpty || b.isEmpty || a == b
    }

    private static func base(_ tag: String) -> String {
        let t = EmbyNaming.language(tag, hints: []) ?? tag, b = t.lowercased().prefix { $0 != "-" && $0 != "_" }
        return ["und", "mul", "zxx", "mis"].contains(b) ? "" : ["yue", "cmn"].contains(b) ? "zh" : String(b)
    }

    /// NAME="…"：属性前面是逗号或者冒号
    private static func value(_ key: String, _ line: String) -> String? {
        guard let r = line.range(of: ",\(key)=\"") ?? line.range(of: ":\(key)=\""), let end = line[r.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(line[r.upperBound..<end])
    }
}
