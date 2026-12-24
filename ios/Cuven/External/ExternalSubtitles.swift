import Foundation

/// 外挂字幕：放之前认好语言、起好名字。MKV 和服务器转码的列进播放列表，MP4 的做成文件里的轨道
enum ExternalSubtitles {
    /// files：没有服务器、名字就是文件名的（WebDAV），不给人看。
    /// inside：片子文件里带的也要（请服务器转码时，画面里就没有它们了，得让服务器抽出来）。
    /// 文件名里没写语言的（「电影.srt」最常见）：先取回来看是哪种文字，好排进字幕菜单、挑默认的。最多等 4 秒
    static func prepare(_ stream: ExternalStream, files: Bool, inside: Bool, http: ExternalHTTP) async -> [ExternalReel.Sidecar] {
        // 图形的要在本机认字，认不了的不列
        let list = stream.subtitles.filter { (inside || !$0.isEmbedded) && ($0.ext != "sup" || EngineCaptions.isAvailable) }
        var out = list.map { s in
            ExternalReel.Sidecar(url: s.url, headers: stream.access, ext: s.ext, lang: s.lang ?? "und",
                                 name: files ? "" : s.name ?? "", forced: s.forced, isDefault: s.isDefault, isHearing: s.isHearing, place: s.isOnline ? .online : s.isEmbedded ? .own : .beside, index: s.index)
        }
        let unknown = out.indices.filter { out[$0].lang == "und" && !list[$0].isEmbedded && !out[$0].isPicture }.prefix(8)
        for (i, cues) in await fetch(Array(unknown), of: out, http: http, duration: stream.duration, seconds: wait, goOn: false) {
            out[i].cues = cues
            out[i].lang = ExternalTongue.guess(cues.prefix(400).map(\.text).joined(separator: "\n")) ?? "und"
        }
        for i in out.indices {
            let s = out[i]
            if s.place == .online { out[i].name = list[i].name ?? L("字幕"); continue }
            // 不知道是什么语言的
            out[i].name = s.lang == "und" && s.name.isEmpty ? L("外挂字幕") : ExternalTrackName.subtitle(s.name, lang: s.lang, forced: s.forced)
        }
        return out
    }

    /// 加上 Cuven 在线找来的（ExternalOnline），排成菜单里的先后。x：片子的索引（MP4、服务器转码的没有）；
    /// inside：片子自带的那几条是什么语言（不在 list 里的）
    static func add(_ lines: [ExternalOnline.Line], from online: ExternalOnline?, to list: [ExternalReel.Sidecar], inside: [String], _ x: RemuxIndex? = nil) -> [ExternalReel.Sidecar] {
        let times = lines.isEmpty ? nil : x.flatMap(ExternalOnline.times), fps = x?.video.fps
        return ExternalOnline.join(list, lines, inside: inside) { line in { await online?.text(line, fps: fps, times: times) } }
    }

    /// 开放之前最多为字幕等这么久
    private static let wait = 4.0

    /// 取回来的几份，还接不接着取下一份
    private final class Basket: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [Int: [RemuxCue]] = [:], halted = false
        private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
        func put(_ i: Int, _ c: [RemuxCue]) { sync { got[i] = c } }
        func stop() { sync { halted = true } }
        var stopped: Bool { sync { halted } }
        var all: [Int: [RemuxCue]] { sync { got } }
    }

    /// 照 which 的先后取，服务器那边一次两条、每条只要一次；服务器忙就不再往下要。到点没取到的、空的不在里面。
    /// goOn：到点以后剩下的后面接着取（先留着，下次打开就有）
    private static func fetch(_ which: [Int], of list: [ExternalReel.Sidecar], http: ExternalHTTP, duration: Double?, seconds: Double, goOn: Bool) async -> [Int: [RemuxCue]] {
        guard !which.isEmpty else { return [:] }
        let basket = Basket(), net = which.filter { list[$0].fetch != nil }, own = which.filter { list[$0].fetch == nil }
        @Sendable func one(_ i: Int) async {
            switch await SidecarFetch.get(list[i], http: http, duration: duration ?? 0) {
            case .cues(let c): basket.put(i, c)
            case .later: if list[i].fetch == nil { basket.stop() }
            case .none, .pictures: break
            }
        }
        let job = Task {
            await withTaskGroup(of: Bool.self) { g in
                // Cuven 找来的不经用户的服务器，不占那两个位子
                for i in net { g.addTask { await one(i); return false } }
                var next = 0
                func more() {
                    guard next < own.count, !basket.stopped else { return }
                    let i = own[next]
                    next += 1
                    g.addTask { await one(i); return true }
                }
                more()
                more()
                while let mine = await g.next() { if mine { more() } }
            }
        }
        _ = await ExternalOnline.value(of: job, within: seconds)
        if !goOn { basket.stop() }
        return basket.all
    }

    /// MP4 的外挂字幕要做成文件里的轨道，开放之前就得取回来：默认打开的那条先取，再按简体、繁体、英文、别的。
    /// 最多等到 began 以后 4 秒，没赶上的这一次就没有，后面接着取，下次打开就有
    static func texts(_ sidecars: [ExternalReel.Sidecar], beside mp4: RemuxMP4, http: ExternalHTTP, since began: Date = Date()) async -> [RemuxMP4.Text] {
        let bare = !mp4.tracks.contains { ["sbtl", "subt", "clcp"].contains($0.kind) } && sidecars.allSatisfy { $0.place == .more }
        // 在线找来的别的语言，在菜单里选了才去取：这里等不了那么久，不列。一条字幕都没有的，留英文那条。图形的一段一段认不了，也不列
        var list = Array(sidecars.filter { !$0.isPicture && ($0.place != .more || (bare && $0.lang.hasPrefix("en"))) }.prefix(20))
        let own = mp4.tracks.filter { ["sbtl", "subt", "clcp"].contains($0.kind) }.map {
            RemuxPlaylist.Subtitle(uri: "", lang: $0.lang ?? "und", name: "", forced: false, hearingImpaired: false, isDefault: false)
        }
        func first() -> Int? { ExternalReel.shown(own + ExternalReel.listed(list), own: own.count).map { $0 - own.count } }
        let main = first(), order = list.indices.sorted { (rank(list[$0], $0 == main), $0) < (rank(list[$1], $1 == main), $1) }
        // 别的事也用掉了一些时间；再急也给一秒
        let left = max(1, wait - Date().timeIntervalSince(began))
        for (i, cues) in await fetch(order.filter { list[$0].cues == nil }, of: list, http: http, duration: mp4.duration, seconds: left, goOn: true) { list[i].cues = cues }
        list.removeAll { $0.cues?.isEmpty != false }
        let shown = first()
        var out = list.enumerated().map { i, s in
            RemuxMP4.Text(lines: (s.cues ?? []).map(plain), lang: s.lang, name: s.name, forced: s.forced, isDefault: i == shown)
        }
        // 两种语言并成的那条：两份都在手上了才有
        let spoken = mp4.tracks.filter { $0.kind == "soun" }.compactMap(\.lang).map { EmbyNaming.language($0, hints: []) ?? $0 }
        if let duet = ExternalDuet(nil, beside: list, shown: shown, spoken: spoken), case (.beside(let a), .beside(let b)) = (duet.chinese, duet.other) {
            out.insert(RemuxMP4.Text(lines: ExternalDuet.join(list[a].cues ?? [], list[b].cues ?? []).map(plain), lang: ExternalDuet.tag, name: duet.name), at: duet.slot(own: 0))
        }
        return out
    }

    private static func rank(_ s: ExternalReel.Sidecar, _ isMain: Bool) -> Int {
        if isMain { return 0 }
        let l = s.lang.lowercased()
        return l == "zh" || l.hasSuffix("hans") ? 1 : l.hasPrefix("zh") || l.hasPrefix("yue") ? 2 : l.hasPrefix("en") ? 3 : 4
    }

    /// WebVTT 的写法换成纯文字：文件里的字幕轨不认标签
    private static func plain(_ c: RemuxCue) -> RemuxMP4.Text.Line {
        var out = "", tag = false
        for ch in c.text {
            if tag { tag = ch != ">" } else if ch == "<" { tag = true } else { out.append(ch) }
        }
        for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&lrm;", ""), ("&rlm;", ""), ("&amp;", "&")] { out = out.replacingOccurrences(of: a, with: b) }
        return RemuxMP4.Text.Line(start: c.start, end: c.end, text: out)
    }
}
