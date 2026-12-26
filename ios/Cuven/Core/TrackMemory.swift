import Foundation

// MARK: - 亲手选过的音轨和字幕，一部剧、一部片各记一份
//
// 在系统播放器的菜单里换过音轨、字幕（或者关了字幕），下次放这一部、放下一集照旧，排在账户页的首选项前面（TrackPrefs.apply）。
// 怎么算「亲手选的」在 TrackWatch 里认。选回首选项本来就会挑的那条，就忘掉：以后改首选项照样管用。
// 记的不是第几条，是「什么样的一条」：换一集、换个版本，轨道的先后常常不一样。
// 谁后说的听谁的：记下以后又改了账户页的首选项，那一样就不算数了（TrackPrefs.changed）。
// 只存在这台设备上，退出登录就清掉

/// 一条音轨 / 字幕是什么样的
struct TrackLabel: Codable, Equatable, Sendable {
    /// 不是普通那条的几种
    enum Kind: String, Codable, Sendable { case commentary, described, forced, hearing, dual }

    /// 音轨：zh / yue / zh-TW（台配）/ ja…；字幕：zh-Hans / zh-Hant / zh / yue-Hans…。空的是没写
    var lang: String
    var kind: Kind?
    /// 轨道自己的名字：同一种语言有好几条时靠它分
    var name: String?

    /// 有几处写着，只给知道的
    struct Marks: Sendable { var forced = false, hearing = false, described = false, auxiliary = false }

    init(tag: String, name: String, audio: Bool, _ marks: Marks = Marks()) {
        let n = name.trimmingCharacters(in: .whitespaces), low = n.lowercased()
        let parts = tag.lowercased().replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        func says(_ words: [String]) -> Bool { words.contains { low.contains($0) } }
        func part(_ list: [String]) -> Bool { parts.contains { list.contains($0) } }
        var base = TrackPrefs.canonical(parts.first ?? ""), dual = !audio && ExternalTongue.isDual(n)
        // 两种语言并成的那条（ExternalDuet）标的是 mul：是哪种中文写在名字里
        if !audio, base == "mul" { (base, dual) = ("zh", true) }
        if ["und", "zxx", "mis", "mul", "qaa"].contains(base) { base = "" }
        if base == "zh" || base == "yue" {
            if part(["yue"]) || says(["粤", "粵", "cantonese"]) { base = "yue" }
            if audio {
                if base == "zh", part(["tw"]) || says(["台配", "臺配", "台湾", "台灣", "臺灣"]) { base = "zh-TW" }
            } else if part(["hans", "cn", "sg"]) || says(["简", "simplified", "chs"]) { base += "-Hans" }
            else if part(["hant", "tw", "hk", "mo"]) || says(["繁", "traditional", "cht"]) { base += "-Hant" }
        }
        lang = base
        self.name = n.isEmpty ? nil : n
        let words = Set(low.split { !($0.isLetter || $0.isNumber) }.map(String.init))
        if audio {
            if says(["comment", "评论", "評論", "解说", "解說"]) { kind = .commentary }
            else if marks.described || says(["口述", "descri"]) { kind = .described }
            else if marks.auxiliary { kind = .commentary }
        } else if marks.forced || says(["强制", "強制"]) || words.contains("forced") { kind = .forced }
        else if dual { kind = .dual }
        else if says(["comment", "评论", "評論"]) { kind = .commentary }
        else if marks.hearing || says(["听障", "聽障"]) || !words.isDisjoint(with: ["sdh", "cc"]) { kind = .hearing }
    }

    /// 这一条和记着的有多像（越小越像）；nil：不是一回事
    func distance(_ o: TrackLabel) -> Int? {
        let far: Int
        if lang == o.lang {
            // 都没写语言的：只认名字
            if lang.isEmpty, name == nil || name != o.name { return nil }
            far = 0
        } else {
            let a = lang.split(separator: "-"), b = o.lang.split(separator: "-")
            // 「中文」和「简体中文」算一种；简体和繁体不算，粤语和国语不算
            guard let x = a.first, x == b.first, a.count == 1 || b.count == 1 else { return nil }
            far = 1
        }
        let other: Int
        switch (kind, o.kind) {
        case let (x, y) where x == y: other = 0
        // 有没有写音效、是不是双语：没有一样的就用另一种。评论音轨、强制字幕不行
        case (nil, .hearing), (.hearing, nil): other = 1
        case (nil, .dual), (.dual, nil), (.hearing, .dual), (.dual, .hearing): other = 2
        default: return nil
        }
        return other * 10 + far * 3 + (name != nil && name == o.name ? 0 : 1)
    }

    /// 几条里最像的是第几条；都不像是 nil。一样像的取靠前的
    func best(_ list: [TrackLabel]) -> Int? {
        list.indices.compactMap { i in distance(list[i]).map { (i, $0) } }.min { ($0.1, $0.0) < ($1.1, $1.0) }?.0
    }
}

/// 一部上选过的
struct TrackChoice: Codable, Equatable, Sendable {
    var audio: TrackLabel?
    var subtitle: TrackLabel?
    /// 关了字幕
    var off: Bool?
    /// 什么时候记的
    var at = 0.0

    var isEmpty: Bool { audio == nil && subtitle == nil && off != true }

    /// 比首选项早的那一样去掉。两个时间：首选音轨、首选字幕是什么时候改的（没改过是 0）
    mutating func drop(audioBefore a: Double, subtitleBefore s: Double) {
        if at < a { audio = nil }
        if at < s { (subtitle, off) = (nil, nil) }
    }
}

/// 记着的那几百部
struct TrackBook: Codable, Equatable, Sendable {
    /// 最多记这么多部，多了丢最早的
    static let limit = 300
    private(set) var list: [String: TrackChoice] = [:]

    /// keys：同一部的几种叫法，准的在前（TMDB 编号、路径）
    func choice(_ keys: [String]) -> TrackChoice? { keys.lazy.compactMap { list[$0] }.first }

    mutating func change(_ keys: [String], now: Double, _ f: (inout TrackChoice) -> Void) {
        guard let main = keys.first else { return }
        var c = choice(keys) ?? TrackChoice()
        f(&c)
        for k in keys { list[k] = nil }
        guard !c.isEmpty else { return }
        c.at = now
        list[main] = c
        while list.count > Self.limit, let old = list.min(by: { ($0.value.at, $0.key) < ($1.value.at, $1.key) }) { list[old.key] = nil }
    }

    mutating func drop(prefix: String) { list = list.filter { !$0.key.hasPrefix(prefix) } }
}

@MainActor
final class TrackMemory {
    static let shared = TrackMemory()
    private static let key = "cuven_track_choices_v1"

    /// 正在放的这一部记着的：请服务器转码时先看一眼要哪条声音（ExternalPlayback）
    private(set) var current: TrackChoice?
    private var keys: [String] = []
    private var book: TrackBook

    private init() {
        book = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(TrackBook.self, from: $0) } ?? TrackBook()
    }

    /// 要放这一部了。空的（预告片、花絮）不记
    func begin(_ keys: [String]) {
        self.keys = keys
        current = heeded()
    }

    /// 这一部记着的，首选项改过以后不算数的去掉。本子里的不动
    private func heeded() -> TrackChoice? {
        guard var c = book.choice(keys) else { return nil }
        c.drop(audioBefore: TrackPrefs.changed(TrackPrefs.audioKey), subtitleBefore: TrackPrefs.changed(TrackPrefs.subtitleKey))
        return c.isEmpty ? nil : c
    }

    /// 换了音轨；nil：选回了首选项会挑的那条，忘掉
    func audio(_ t: TrackLabel?) { change { $0.audio = t } }

    /// 换了字幕；off：关了；都没有：忘掉
    func subtitle(_ t: TrackLabel?, off: Bool = false) {
        change { c in
            c.subtitle = off ? nil : t
            c.off = off ? true : nil
        }
    }

    private func change(_ f: (inout TrackChoice) -> Void) {
        guard !keys.isEmpty else { return }
        // 不算数的先去掉：不然换一次音轨，早就作废的字幕跟着盖上新的时间，又算数了
        let old = heeded()
        book.change(keys, now: Date().timeIntervalSince1970) { c in
            c = old ?? TrackChoice()
            f(&c)
        }
        current = heeded()
        save()
    }

    /// 移除了一台服务器：按它的编号记的那几部不留
    func forget(server id: String) {
        let had = book.list.count
        book.drop(prefix: ExternalPath.file(id, ""))
        if book.list.count != had { save() }
    }

    /// 退出登录
    func forgetAll() {
        (book, current, keys) = (TrackBook(), nil, [])
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    private func save() {
        if book.list.isEmpty { UserDefaults.standard.removeObject(forKey: Self.key) }
        else if let d = try? JSONEncoder().encode(book) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}
