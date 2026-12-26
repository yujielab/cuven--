import Foundation

/// 打开了的一份原文件：认出是哪种、这台设备放不放得了，配好在本机放它的那一套（ExternalReel）
struct ExternalFilm: Sendable {
    struct Video: Sendable {
        var codecs: String?
        var range: String?
        var width: Int?
        var height: Int?
        var dvProfile: Int?
    }

    var reel: ExternalReel
    /// 令牌后面的那一截
    var entry: String
    var isHLS: Bool
    var video: Video

    /// MKV 直接换封装，MP4 原样放，别的（和这两种里系统解不了的）由引擎拆。
    /// 放不了的抛 unsupported。files：WebDAV 的文件；index：MKV 的索引从哪儿来（本机可能存着）；
    /// online：Cuven 在线找字幕的；decodes(是不是 AV1, 是不是只有杜比视界一种画面)：这台设备解不了就抛
    /// disc：光盘镜像里的正片在哪儿（本机可能存着）；known：放过的 MKV，索引在本机：不再读文件头。真去读时发现文件换过了，叫 changed(多大)；
    /// heads：MP4 的文件头，看过一遍的存在本机；gloss：是综艺，没有中文字幕的要翻（和打开文件同时在问，问到了才有）
    static func open(_ path: String, _ stream: ExternalStream, files: Bool, http: ExternalHTTP, transcoding: Bool, online: ExternalOnline? = nil, gloss asking: Task<ExternalGloss.Setup?, Never>? = nil,
                     known: RemuxIndex? = nil, heads: RemuxHeads? = nil, changed: @escaping @Sendable (Int64) -> Void = { _ in },
                     disc look: (ExternalFileReader) async throws -> ExternalDisc = { try await ExternalDisc.open($0) },
                     index: (ExternalFileReader) async throws -> RemuxIndex, decodes: (Bool, Bool) throws -> Void) async throws -> ExternalFilm {
        guard let url = stream.url else { throw ExternalError.unsupported(stream.container) }
        let old = url.isFileURL ? nil : known, heads = url.isFileURL ? nil : heads, was = old == nil ? stream.size.flatMap { heads?.find($0) } : nil
        let whole: ExternalFileReader
        if let n = old?.size ?? was?.size { whole = .known(http: http, url: url, headers: stream.headers, size: n, renew: stream.renew) { changed(n) } } else {
            whole = try await ExternalFileReader.open(http: http, url: url, headers: stream.headers, renew: stream.renew)
        }
        let image = try await old == nil && was == nil ? DiscVolume.isImage(whole.read(0..<min(whole.size, 24 * 2048))) : false
        let disc = image ? try await look(whole) : nil
        let file = disc.map { whole.inside($0.extents) } ?? whole
        let notes = RemuxHeadReader(file, was ?? (old == nil && disc == nil ? heads?.find(file.size) : nil))
        // 放过的 MKV、光盘里接好的那份知道是什么，不用再去看一眼开头
        let head: [UInt8] = old != nil ? [0x1A, 0x45, 0xDF, 0xA3] : disc.map { ["m2ts", "vob"].contains($0.ext) } ?? false ? [] : [UInt8](try await notes.read(0..<16))
        // 一条能出声的音轨都没有：服务器能转码就请它转，不能就没有声音地放
        func hears(_ ok: Bool) async throws { if !ok, await stream.converts() { throw ExternalError.unsupported("sound") } }
        let began = Date()
        async let subtitles = ExternalSubtitles.prepare(stream, files: files, inside: false, http: http)
        async let found = online?.lines(file, now: isMP4(head)) ?? []
        /// 是不是要翻的综艺：文件都看好了还没问到的，再等一秒，等不到这一次就不翻
        func gloss() async -> ExternalGloss.Setup? {
            await ExternalGloss.take(asking, online, duration: stream.duration ?? 0, within: max(0.05, min(1, 3 - Date().timeIntervalSince(began))))
        }
        func segmented(_ film: ExternalReel.Film, _ x: RemuxIndex, _ beside: [ExternalReel.Sidecar], _ lines: [ExternalOnline.Line]) async throws -> ExternalFilm {
            let v = x.video
            try decodes(v.codec == .av1, v.isDolbyVision && v.codecs.hasPrefix("dvh1"))
            try await hears(x.audio.isEmpty || x.audio.contains { $0.mode == .copy || ($0.mode == .transcode && transcoding) })
            let sidecars = ExternalSubtitles.add(lines, from: online, to: beside, inside: x.subs.filter { !$0.forced }.map(\.lang), x)
            let reel = ExternalReel(path: path, file: file, film: film, sidecars: sidecars, transcoding: transcoding,
                                    audioName: { ExternalTrackName.audio($0) },
                                    subtitleName: { ExternalTrackName.subtitle($0.name, lang: $0.lang, forced: $0.forced) },
                                    chapters: stream.chapters.isEmpty ? disc?.chapters.map { ExternalChapter(kind: .chapter, start: $0) } ?? [] : stream.chapters, gloss: await gloss())
            return ExternalFilm(reel: reel, entry: "master.m3u8", isHLS: true,
                                video: Video(codecs: v.codecs, range: v.range, width: v.width, height: v.height, dvProfile: v.isDolbyVision ? v.dvProfile : nil))
        }
        do {
            if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
                do {
                    let x: RemuxIndex
                    if let old { x = old } else { x = try await index(file) }
                    return try await segmented(.remux(x), x, await subtitles, await found)
                } catch let e as RemuxError {
                    // 画面系统解不了的，引擎解；没有索引的引擎也放得了，只是跳着看要读很多：服务器能转就请它转
                    guard Engine.isAvailable else { throw e }
                    if !e.isPicture {
                        guard e != .encrypted else { throw e }
                        if await stream.converts() { throw e }
                    }
                }
            } else if isMP4(head), let first = try? await RemuxMP4.inspect(notes), first.playable {
                var mp4 = first
                try decodes(mp4.needsAV1, mp4.dvProfile == 5)
                // 一打开就没有声音的（默认那条是 DTS、TrueHD…）：引擎拆开，画面原样拷，声音在本机转。
                // 引擎也不行的，放别的那几条；一条都没有，再请服务器转
                let copies = ["avc", "hvc", "dvh"].contains { mp4.video?.format.hasPrefix($0) == true }
                if mp4.silent, copies, transcoding, Engine.isAvailable, let engine = try? await Engine.open(file, name: "film.mp4") {
                    if engine.speed == .infinity, engine.index.audio.contains(where: { $0.mode == .transcode }),
                       let film = try? await segmented(.engine(engine), engine.index, await subtitles, await found) { return film }
                    engine.close()
                    try Task.checkCancellation()
                }
                try await hears(mp4.audioPlayable)
                let inside = mp4.tracks.filter { ["sbtl", "subt", "clcp"].contains($0.kind) }.map { $0.lang ?? "und" }
                let beside = ExternalSubtitles.add(await found, from: online, to: await subtitles, inside: inside)
                // 没有中文字幕的综艺：翻成中文的那条要一段一段地给，MP4 原样放做不到，改由引擎拆成分段放。
                // 画面要能原样拷（speed 是无穷大）、那一条真的列得出来才走，别的照旧原样放
                var since = began
                func glosses(_ g: ExternalGloss.Setup) -> Bool {
                    guard !inside.contains(where: { ExternalGloss.isChinese($0) }) else { return false }
                    if case .beside(let j)? = ExternalGloss.pick(nil, beside: beside, spoken: g.show.spoken) { return ExternalGloss.lists(g, "x" + beside[j].lang) }
                    // 片子自带的别的语言；一条字幕都没有的，听得懂才行。没有网的，以前翻过才行
                    guard beside.allSatisfy({ $0.forced || !ExternalGloss.isChinese($0.lang, $0.name) }), !inside.isEmpty || g.ear != nil else { return false }
                    return (0..<4).contains { ExternalGloss.lists(g, (inside.isEmpty ? "v" : "l") + String($0)) }
                }
                if mp4.dvProfile == nil, Engine.isAvailable, let g = await gloss(), glosses(g), let engine = try? await Engine.open(file, name: "film.mp4") {
                    if engine.speed == .infinity, let film = try? await segmented(.engine(engine), engine.index, await subtitles, await found), film.reel.gloss != nil { return film }
                    engine.close()
                    since = Date()
                }
                let texts = await ExternalSubtitles.texts(beside, beside: mp4, http: http, since: since)
                if !texts.isEmpty { mp4 = try await RemuxMP4.inspect(notes, texts: texts) }
                if notes.isNew, disc == nil { heads?.save(notes.head) }
                let reel = ExternalReel(path: path, file: file, film: .file(mp4), sidecars: beside, transcoding: false,
                                        audioName: { _ in "" }, subtitleName: { _ in "" }, head: notes.head)
                return ExternalFilm(reel: reel, entry: mp4.quicktime ? "file.mov" : "file.mp4", isHLS: false,
                                    video: Video(codecs: mp4.codecs, range: mp4.range, width: mp4.video?.width, height: mp4.video?.height,
                                                 dvProfile: mp4.codecs?.hasPrefix("dv") == true ? mp4.dvProfile : nil))
            }
            // 别的都交给引擎：TS、AVI、WMV、RMVB、VOB…
            guard Engine.isAvailable else { throw ExternalError.unsupported(stream.container) }
            let engine: ReelEngine
            do { engine = try await Engine.open(file, name: "film." + (disc?.ext ?? stream.container), disc: disc) } catch {
                if let disc, !Task.isCancelled, await disc.isLocked(whole) { throw ExternalError.unsupported(ExternalDisc.locked) }
                throw error
            }
            do {
                // 解得还没有放得快的会一直卡：服务器能转就请它转
                if engine.speed < 1.5, await stream.converts() { throw ExternalError.unsupported("too slow") }
                return try await segmented(.engine(engine), engine.index, await subtitles, await found)
            } catch {
                engine.close()
                throw error
            }
        } catch let e as RemuxError {
            throw ExternalError.unsupported("\(e)")
        }
    }

    private static func isMP4(_ head: [UInt8]) -> Bool {
        guard head.count >= 8 else { return false }
        return ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"].contains(String(decoding: head[4..<8], as: UTF8.self))
    }
}
