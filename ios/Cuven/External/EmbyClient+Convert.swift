import Foundation

/// 放服务器转码的那一份时换音轨、.strm 指到 m3u8 的
extension EmbyClient {
    /// 换成带第 sound 条声音的那一份，从第 seconds 秒转起。问的时候一定要带着媒体源的编号，不带的话服务器不理会选了哪条
    func converted(_ stream: ExternalStream, sound: Int, at seconds: Double) async throws -> URL {
        guard let item = stream.item, let source = stream.source else { throw ExternalError.notFound }
        let from = seconds.isFinite ? min(max(seconds, 0), 10_000_000) : 0
        let body: [String: Any] = [
            "UserId": userId ?? "", "DeviceProfile": conversion, "MaxStreamingBitrate": Self.unlimited, "MediaSourceId": source,
            "AudioStreamIndex": sound, "StartTimeTicks": Int64(from * 10_000_000),
            "EnableDirectPlay": false, "EnableDirectStream": false, "EnableTranscoding": true,
            "AllowVideoStreamCopy": true, "AllowAudioStreamCopy": true, "IsPlayback": true, "SubtitleStreamIndex": -1,
        ]
        let p: EmbyPlayback = try Self.decode(try await call("POST", "/Items/\(Self.escape(item))/PlaybackInfo", body: body, timeout: 60))
        guard let s = p.sources.first(where: { $0.id == source }) ?? p.sources.first, let t = s.transcode, t.lowercased().contains(".m3u8"),
              let u = join(t) else { throw ExternalError.unsupported(stream.container) }
        return Self.with(sound, u)
    }

    /// 转码的那个地址里是哪一条声音
    static func sound(in url: URL?) -> Int? {
        guard let url, let q = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems else { return nil }
        return q.first { $0.name.lowercased() == "audiostreamindex" }?.value.flatMap { Int($0) }
    }

    /// 服务器没照着换的，自己把地址里的改过来
    private static func with(_ sound: Int, _ url: URL) -> URL {
        guard Self.sound(in: url) != sound, var c = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        // 按原来编好的样子拼，别的参数一个字不动
        let rest = (c.percentEncodedQuery ?? "").split(separator: "&").filter { !$0.lowercased().hasPrefix("audiostreamindex=") }
        c.percentEncodedQuery = (rest.map(String.init) + ["AudioStreamIndex=\(sound)"]).joined(separator: "&")
        return c.url ?? url
    }

    /// 文件里有哪几条音轨
    static func sounds(_ s: EmbySource) -> [ExternalStreamSound] {
        s.streams.filter { $0.type == "Audio" && !$0.isExternal }.compactMap { t in
            t.index.map { ExternalStreamSound(index: $0, lang: EmbyNaming.language(t.language, hints: [t.title]), name: t.title, channels: t.channels) }
        }
    }

    /// 标题、文件名里写着是给听障的人看的：「English SDH」「.en.cc」
    static func hearing(_ s: String?) -> Bool {
        (s ?? "").lowercased().split { !($0.isLetter || $0.isNumber) }.contains { ["sdh", "cc", "hearing"].contains($0) }
    }

    /// .strm 指到一份 m3u8 的：那份列表直接转给播放器（ExternalRelay），不带服务器的令牌，带上它说要带的头。
    /// 问服务器要原文件，拿到的是列表的文字
    func listed(_ s: EmbySource, _ item: String, _ session: String?, _ converted: URL?) -> ExternalStream? {
        guard let path = s.path, let u = URL(string: path), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host?.isEmpty == false,
              ["hls", "m3u8", "applehttp"].contains(s.container ?? "") || u.path.lowercased().hasSuffix(".m3u8") else { return nil }
        return ExternalStream(url: u, headers: s.required, access: headers, container: "hls", transcode: converted, subtitles: subtitles(s, item),
                              playSession: session, item: item, source: s.id, duration: s.ticks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil },
                              chapters: s.chapters.compactMap(\.chapter).sorted { $0.start < $1.start }, sounds: Self.sounds(s))
    }
}
