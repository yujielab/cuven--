import Foundation

/// 一起看借出去的一个文件：Cuven 后台照它去服务器上取，转给一起看的人。只交给后台，别人看不到 item、source、file
struct ExternalShareItem: Equatable, Sendable {
    struct Sub: Equatable, Sendable {
        /// 在服务器上是第几条轨
        var index: Int
        var ext: String
        var lang: String?
        var name: String?
    }

    /// ExternalPath.file
    var path: String
    var item: String
    var source: String?
    var name: String
    var container: String
    var size: Int64?
    var duration: Double?
    var subs: [Sub] = []

    /// 原文件的地址，从服务器的 base 往后写，不带令牌
    var file: String {
        let tail = container.isEmpty || container == "strm" ? "" : "." + EmbyClient.escape(container)
        return "/Videos/\(EmbyClient.escape(item))/stream\(tail)?static=true" + (source.map { "&MediaSourceId=\(EmbyClient.escape($0))" } ?? "")
    }

    var json: [String: Any] {
        var d: [String: Any] = ["path": path, "item": item, "file": file, "name": name, "container": container]
        d["source"] = source
        d["size"] = size
        d["duration"] = duration
        d["subs"] = subs.map { s -> [String: Any] in
            var o: [String: Any] = ["index": s.index, "ext": s.ext]
            o["lang"] = s.lang
            o["name"] = s.name
            return o
        }
        return d
    }

    /// 正要放的那一份：取流时问到的最准
    init?(path: String, name: String, stream: ExternalStream) {
        guard stream.url != nil, let item = stream.item, !["iso", "bluray", "dvd"].contains(stream.container) else { return nil }
        self.init(path: path, item: item, source: stream.source, name: name, container: stream.container, size: stream.size, duration: stream.duration,
                  subs: stream.subtitles.filter { !$0.isEmbedded }.prefix(Self.most).compactMap { s in
                      Self.index(s.url).map { Sub(index: $0, ext: s.ext, lang: s.lang, name: s.name) }
                  })
    }

    init(path: String, item: String, source: String?, name: String, container: String, size: Int64? = nil, duration: Double? = nil, subs: [Sub] = []) {
        self.path = path; self.item = item; self.source = source; self.name = name
        self.container = container; self.size = size; self.duration = duration; self.subs = subs
    }

    static let most = 30

    /// 后台收不收：编号、封装写得怪的（它一条不认，整份就不收了）
    var isFit: Bool {
        func only(_ s: String, _ extra: String, _ most: Int) -> Bool {
            !s.isEmpty && s.utf8.count <= most && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || extra.unicodeScalars.contains($0)) }
        }
        return only(item, "-", 64) && source.map { only($0, "_-", 80) } == true && (container.isEmpty || only(container, "", 8)) && path.utf8.count <= 200
    }

    /// 一次交得上去多少：最多 200 条；整份不超过 64 KB、八千项（后台的上限，留了余地）。装不下的留 at 前面几集、后面尽量多
    static func fitting(_ all: [ExternalShareItem], around at: Int) -> [ExternalShareItem] {
        guard all.indices.contains(at) else { return [] }
        let sizes = all.map { i in ((try? JSONSerialization.data(withJSONObject: i.json))?.count ?? 0) + 1 }, parts = all.map { 12 + $0.subs.count * 5 }
        var from = at, to = at + 1, bytes = sizes[at], n = parts[at]
        func take(_ i: Int) -> Bool {
            guard all.indices.contains(i), to - from < 200, bytes + sizes[i] <= 60_000, n + parts[i] <= 7_500 else { return false }
            bytes += sizes[i]
            n += parts[i]
            return true
        }
        while at - from < 3, take(from - 1) { from -= 1 }
        while take(to) { to += 1 }
        while take(from - 1) { from -= 1 }
        return Array(all[from..<to])
    }

    /// 「…/Subtitles/3/0/Stream.ass」里的 3
    private static func index(_ u: URL) -> Int? {
        let p = u.path.split(separator: "/")
        guard let i = p.lastIndex(where: { $0.lowercased() == "subtitles" }), i + 1 < p.count else { return nil }
        return Int(p[i + 1])
    }
}

extension EmbyClient {
    /// 一季里要借出去的那几集，一次问完（不每集都问一遍取流）。wanted：路径里的编号和给人看的文件名，照这个先后。
    /// 服务器上已经没有的、光盘文件夹、镜像不在里面
    func lendable(show: String, season: ExternalSeason, on server: String, wanted: [(key: String, name: String)]) async throws -> [ExternalShareItem] {
        _ = try account()
        var q = [("UserId", userId ?? ""), ("Fields", "MediaSources,AlternateMediaSources,Path"), ("EnableImages", "false"), ("IsMissing", "false")]
        q.append(season.key.map { ("SeasonId", $0) } ?? ("Season", String(season.number)))
        let page: EmbyPage = try Self.decode(try await call("GET", "/Shows/\(Self.escape(show))/Episodes", q, limit: Self.large, timeout: 60, turns: 2))
        let items = Dictionary(page.items.map { ($0.id, $0) }) { a, _ in a }
        return wanted.compactMap { w in
            let ids = w.key.split(separator: "~", maxSplits: 1).map(String.init)
            guard let id = ids.first, let i = items[id] else { return nil }
            let all = i.sources.filter { !$0.isPlaceholder }
            let picked = ids.count > 1 ? all.first { $0.id == ids[1] } : all.first { kind == .jellyfin ? $0.id == id : $0.item == id } ?? all.first
            guard let s = picked, !s.isDisc else { return nil }
            let film = EmbyNaming.stem(s.path)
            let subs = s.streams.filter { $0.type == "Subtitle" && $0.isExternal }.prefix(ExternalShareItem.most).compactMap { t -> ExternalShareItem.Sub? in
                guard let n = t.index, n >= 0, let ext = Self.textual(t) else { return nil }
                let own = EmbyNaming.stem(t.path), extra = !film.isEmpty && own.lowercased().hasPrefix(film.lowercased()) ? String(own.dropFirst(film.count)) : ""
                return .init(index: n, ext: ext, lang: EmbyNaming.language(t.language, hints: [t.title, extra]), name: EmbyNaming.label(t.title) ?? EmbyNaming.label(extra))
            }
            let one = ExternalShareItem(path: ExternalPath.file(server, w.key), item: s.item ?? id, source: s.id, name: w.name, container: EmbyNaming.container(s),
                                     size: Self.size(s), duration: (s.ticks ?? i.ticks).flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil }, subs: subs)
            return one.isFit ? one : nil
        }
    }

    /// 有文字的字幕要成哪种格式；图形字幕是 nil
    private static func textual(_ t: EmbyTrack) -> String? {
        switch t.codec {
        case "ass", "ssa": return t.codec
        case "vtt", "webvtt": return "vtt"
        case "srt", "subrip", "mov_text", "text", "tx3g": return "srt"
        default: return t.isText ? "srt" : nil
        }
    }
}
