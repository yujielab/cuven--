import Foundation

/// 外挂字幕：放之前认好语言、起好名字。MKV 和服务器转码的列进播放列表，MP4 的做成文件里的轨道
enum ExternalSubtitles {
    /// files：没有服务器、名字就是文件名的（WebDAV），不给人看。
    /// inside：片子文件里带的也要（请服务器转码时，画面里就没有它们了，得让服务器抽出来）。
    /// 文件名里没写语言的（「电影.srt」最常见）：先取回来看是哪种文字，好排进字幕菜单、挑默认的。最多等 4 秒
    static func prepare(_ stream: ExternalStream, files: Bool, inside: Bool, http: ExternalHTTP) async -> [ExternalReel.Sidecar] {
        let list = stream.subtitles.filter { inside || !$0.isEmbedded }
        var out = list.map { s in
            ExternalReel.Sidecar(url: s.url, headers: stream.access, ext: s.ext, lang: s.lang ?? "und",
                                 name: files ? "" : s.name ?? "", forced: s.forced, isDefault: s.isDefault, place: s.isOnline ? .online : s.isEmbedded ? .own : .beside)
        }
        let unknown = out.indices.filter { out[$0].lang == "und" && !list[$0].isEmbedded }.prefix(8)
        for (i, cues) in await fetch(Array(unknown), of: out, http: http, duration: stream.duration, seconds: 4) {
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

    /// 同时取几份回来；到点没取到的、空的不在里面
    private static func fetch(_ which: [Int], of list: [ExternalReel.Sidecar], http: ExternalHTTP, duration: Double?, seconds: Double) async -> [Int: [RemuxCue]] {
        guard !which.isEmpty else { return [:] }
        return await withTaskGroup(of: (at: Int, cues: [RemuxCue])?.self) { g in
            for i in which { g.addTask { (i, await ExternalReel.cues(list[i], http: http, duration: duration ?? 0)) } }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return nil }
            var left = which.count, out: [Int: [RemuxCue]] = [:]
            while left > 0, let r = await g.next(), let r {
                left -= 1
                if !r.cues.isEmpty { out[r.at] = r.cues }
            }
            g.cancelAll()
            return out
        }
    }

    /// MP4 的外挂字幕要做成文件里的轨道，开放之前就得取回来。最多等 5 秒，没赶上的这一次就没有
    static func texts(_ sidecars: [ExternalReel.Sidecar], beside mp4: RemuxMP4, http: ExternalHTTP) async -> [RemuxMP4.Text] {
        let bare = !mp4.tracks.contains { ["sbtl", "subt", "clcp"].contains($0.kind) } && sidecars.allSatisfy { $0.place == .more }
        // 在线找来的别的语言，在菜单里选了才去取：这里等不了那么久，不列。一条字幕都没有的，留英文那条
        var list = Array(sidecars.filter { $0.place != .more || (bare && $0.lang.hasPrefix("en")) }.prefix(20))
        for (i, cues) in await fetch(list.indices.filter { list[$0].cues == nil }, of: list, http: http, duration: mp4.duration, seconds: 5) { list[i].cues = cues }
        list.removeAll { $0.cues?.isEmpty != false }
        let own = mp4.tracks.filter { ["sbtl", "subt", "clcp"].contains($0.kind) }.map {
            RemuxPlaylist.Subtitle(uri: "", lang: $0.lang ?? "und", name: "", forced: false, hearingImpaired: false, isDefault: false)
        }
        let first = ExternalReel.shown(own + ExternalReel.listed(list), own: own.count)
        return list.enumerated().map { i, s in
            RemuxMP4.Text(lines: (s.cues ?? []).map(plain), lang: s.lang, name: s.name, forced: s.forced, isDefault: own.count + i == first)
        }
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
