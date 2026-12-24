import Foundation

// tests/duet.mjs 用：同一批字幕，App 这边（ExternalDuet.swift 原样编进来）怎么挑、怎么并。标准输入给一份 JSON，标准输出回一份

enum L10n { static let locale = Locale(identifier: "zh-Hans"); static func t(_ s: String) -> String { s } }
func L(_ s: String) -> String { s }
struct ExternalStreamSound { var name: String?, lang: String?, channels: Int? }
enum ExternalReel {
    struct Sidecar {
        enum Place { case own, beside, online, more }
        var lang: String, name: String, forced = false, isHearing = false, cues: [RemuxCue]?, place: Place
        var isPicture: Bool { false }
    }
}

struct Cue: Codable {
    var s: Double, e: Double, text: String, settings: String
    var ours: RemuxCue { RemuxCue(start: s, end: e, text: text, settings: settings) }
    init(_ c: RemuxCue) { (s, e, text, settings) = (c.start, c.end, c.text, c.settings) }
}
struct Track: Codable { var id: String, lang: String, name: String, forced: Bool, hi: Bool, cues: [Cue]?, times: [[Int]]? }
struct Film: Codable { var audio: [String], tracks: [Track], shown: Int? }
struct Ask: Codable {
    struct Pair: Codable { var zh: [Cue], other: [Cue] }
    var pairs: [Pair], texts: [String], names: [String], films: [Film]
}
struct Told: Codable {
    struct Pair: Codable { var fit: Double, dual: [Bool], out: [Cue] }
    struct Pick: Codable { var a: String, b: String, name: String }
    var pairs: [Pair], texts: [Bool], names: [Bool], films: [Pick?]
}

let ask = try! JSONDecoder().decode(Ask.self, from: FileHandle.standardInput.readDataToEndOfFile())
func times(_ c: [RemuxCue]) -> [ExternalDuet.Time] { c.map { ($0.start, $0.end) } }
let pairs = ask.pairs.map { p -> Told.Pair in
    let zh = p.zh.map(\.ours), other = p.other.map(\.ours)
    return .init(fit: ExternalDuet.fit(times(zh), times(other)), dual: [ExternalDuet.isDual(zh), ExternalDuet.isDual(other)], out: ExternalDuet.join(zh, other).map(Cue.init))
}
let films = ask.films.map { f -> Told.Pick? in
    let own = f.tracks.filter { $0.times != nil }, rest = f.tracks.filter { $0.times == nil }
    let index = RemuxIndex(size: 1, duration: 600, video: .init(number: 1), audio: [], muxed: nil, subs: own.enumerated().map { i, t in
        var s = RemuxIndex.Subtitle(lang: t.lang, name: t.name, isDefault: false, forced: t.forced, hearingImpaired: t.hi, number: i + 2, format: .srt)
        s.positions = t.times!.flatMap { $0 }
        return s
    }, durations: [], peakBandwidth: 0, averageBandwidth: 0, scale: 1_000_000, segmentStart: 0, firstCluster: 0, clustersEnd: 0, cuts: [])
    let beside = rest.map { t in
        ExternalReel.Sidecar(lang: t.lang, name: t.name, forced: t.forced, isHearing: t.hi, cues: t.cues?.map(\.ours), place: t.id.hasPrefix("ol") ? .more : t.id == "o0" ? .online : .beside)
    }
    guard let d = ExternalDuet(index, beside: beside, shown: f.shown, spoken: f.audio) else { return nil }
    func id(_ s: ExternalDuet.Source) -> String { switch s { case .inside(let i): return own[i].id; case .beside(let j): return rest[j].id } }
    return .init(a: id(d.chinese), b: id(d.other), name: d.name)
}
let told = Told(pairs: pairs, texts: ask.texts.map(ExternalDuet.isDual), names: ask.names.map(ExternalTongue.isDual), films: films)
FileHandle.standardOutput.write(try! JSONEncoder().encode(told))
