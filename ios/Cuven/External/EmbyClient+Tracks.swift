import Foundation

/// 服务器上记着的音轨、字幕：它怎么编号，人在别的客户端里选过哪条。
/// 报进度时把正在放的是第几条一起报上去（EmbyClient.report），换到电视上接着看还是那条；不写的话，它记着的会被冲掉
extension EmbyClient {
    static func tracks(_ s: EmbySource) -> [ExternalServerTrack] {
        s.streams.compactMap { t in
            guard let n = t.index, n >= 0, t.type == "Audio" || t.type == "Subtitle" else { return nil }
            return ExternalServerTrack(index: n, isAudio: t.type == "Audio", lang: EmbyNaming.language(t.language, hints: [t.title]), isExternal: t.isExternal)
        }.sorted { $0.index < $1.index }
    }

    /// 服务器说「默认放这条」，不一定是人选的：和文件自己标的默认一样的，看不出来，当没说。
    /// 不一样的才是人选过，或者在服务器上设过喜欢的语言。
    /// 一条默认的都没标的，有的服务器自己就开头一条（Jellyfin 开头一条外挂的，和文件里标没标无关）：说的正是那条的也当没说，不然有中文的会变成英文。
    /// 字幕没有默认的那条，多半只是没有合适的；文件里标了默认的、它却明说不开（-1，只有 Jellyfin 写），才是人关了
    static func picked(_ s: EmbySource) -> ExternalServerPick? {
        var out = ExternalServerPick()
        let sounds = s.streams.filter { $0.type == "Audio" && $0.index != nil }, subs = s.streams.filter { $0.type == "Subtitle" }
        if let a = s.audio, sounds.contains(where: { $0.index == a }), a != (sounds.first(where: \.isDefault) ?? sounds.first)?.index { out.audio = a }
        if let n = s.subtitle {
            if n == -1 { if subs.contains(where: { $0.isDefault && !$0.isForced }) { out.subtitle = -1 } }
            else if let t = subs.first(where: { $0.index == n }), !t.isDefault, !t.isForced, !own(subs).contains(n) { out.subtitle = n }
        }
        return out.audio == nil && out.subtitle == nil ? nil : out
    }

    /// 没标默认的时候，服务器自己会开的那几条：头一条、头一条外挂的，和不算图形的头一条
    private static func own(_ subs: [EmbyTrack]) -> [Int?] {
        let plain = subs.filter { !$0.isForced }
        guard !plain.contains(where: \.isDefault) else { return [] }
        let beside = plain.filter(\.isExternal)
        return [plain.first, plain.first(where: \.isText), beside.first, beside.first(where: \.isText)].map { $0?.index }
    }
}
