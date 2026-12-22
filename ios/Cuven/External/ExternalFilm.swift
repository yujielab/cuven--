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

    /// 放不了的抛 unsupported。files：WebDAV 的文件；index：MKV 的索引从哪儿来（本机可能存着）；
    /// decodes(是不是 AV1, 是不是只有杜比视界一种画面)：这台设备解不了就抛
    static func open(_ path: String, _ stream: ExternalStream, files: Bool, http: ExternalHTTP, transcoding: Bool,
                     index: (ExternalFileReader) async throws -> RemuxIndex, decodes: (Bool, Bool) throws -> Void) async throws -> ExternalFilm {
        guard let url = stream.url else { throw ExternalError.unsupported(stream.container) }
        let file = try await ExternalFileReader.open(http: http, url: url, headers: stream.headers)
        let head = [UInt8](try await file.read(0..<16))
        // 一条能出声的音轨都没有：服务器能转码就请它转，不能就没有声音地放
        func hears(_ ok: Bool) throws { if !ok, stream.transcode != nil { throw ExternalError.unsupported("sound") } }
        async let subtitles = ExternalSubtitles.prepare(stream, files: files, inside: false, http: http)
        do {
            if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
                let x = try await index(file), v = x.video
                try decodes(v.codec == .av1, v.isDolbyVision && v.codecs.hasPrefix("dvh1"))
                try hears(x.audio.isEmpty || x.audio.contains { $0.mode == .copy || ($0.mode == .transcode && transcoding) })
                let reel = ExternalReel(path: path, file: file, film: .remux(x), sidecars: await subtitles, transcoding: transcoding,
                                        audioName: { ExternalTrackName.audio($0) },
                                        subtitleName: { ExternalTrackName.subtitle($0.name, lang: $0.lang, forced: $0.forced) })
                return ExternalFilm(reel: reel, entry: "master.m3u8", isHLS: true,
                                    video: Video(codecs: v.codecs, range: v.range, width: v.width, height: v.height, dvProfile: v.isDolbyVision ? v.dvProfile : nil))
            }
            if isMP4(head) {
                var mp4 = try await RemuxMP4.inspect(file)
                guard mp4.playable else { throw ExternalError.unsupported(mp4.video?.format ?? "no picture") }
                try decodes(mp4.needsAV1, mp4.dvProfile == 5)
                try hears(mp4.audioPlayable)
                let texts = await ExternalSubtitles.texts(await subtitles, beside: mp4, http: http)
                if !texts.isEmpty { mp4 = try await RemuxMP4.inspect(file, texts: texts) }
                let reel = ExternalReel(path: path, file: file, film: .file(mp4), sidecars: [], transcoding: false,
                                        audioName: { _ in "" }, subtitleName: { _ in "" })
                return ExternalFilm(reel: reel, entry: mp4.quicktime ? "file.mov" : "file.mp4", isHLS: false,
                                    video: Video(codecs: mp4.codecs, range: mp4.range, width: mp4.video?.width, height: mp4.video?.height,
                                                 dvProfile: mp4.codecs?.hasPrefix("dv") == true ? mp4.dvProfile : nil))
            }
        } catch let e as RemuxError {
            throw ExternalError.unsupported("\(e)")
        }
        throw ExternalError.unsupported(stream.container)
    }

    private static func isMP4(_ head: [UInt8]) -> Bool {
        guard head.count >= 8 else { return false }
        return ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"].contains(String(decoding: head[4..<8], as: UTF8.self))
    }
}
