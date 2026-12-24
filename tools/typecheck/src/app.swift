import Foundation
import Observation
import UIKit
import Security

// Linux 的 Foundation 里没有的
let NSURLAuthenticationMethodServerTrust = "ServerTrust", NSURLAuthenticationMethodClientCertificate = "ClientCertificate"

final class PrecacheServer: NSObject, @unchecked Sendable {
    static let shared = PrecacheServer()
    func setUpstream(id: String, base: URL) {}
    func setOffline(id: String, _ on: Bool) {}
    static func newToken() -> String { "" }
    /// 刚挂上的那一份（tests/live.mjs 照播放器的样子来取）
    nonisolated(unsafe) private(set) var reel: ReelService?
    func mount(_ r: ReelService, token: String) { reel = r }
    func unmount(token: String) {}
    func start() async -> UInt16? { nil }
    func revalidate() async -> UInt16? { nil }
    func reset() {}
}
enum Perf {
    static func log(_ m: String) {}
    static func ms(since t: Date) -> Int { 0 }
}
enum Keychain {
    private static let lock = NSLock()
    /// KEYS=<文件>：存在这里，几个进程接着用（tests/offline.mjs）
    private static let file = ProcessInfo.processInfo.environment["KEYS"].map { URL(fileURLWithPath: $0) }
    nonisolated(unsafe) private static var all: [String: Data] = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: Data].self, from: $0) } ?? [:] {
        didSet { if let file { try? JSONEncoder().encode(all).write(to: file) } }
    }
    @discardableResult static func set(_ d: Data, account: String, biometric: Bool = false) -> Bool { lock.lock(); all[account] = d; lock.unlock(); return true }
    static func get(account: String, context: Int? = nil) -> Data? { lock.lock(); defer { lock.unlock() }; return all[account] }
    static func delete(account: String) { lock.lock(); all[account] = nil; lock.unlock() }
}
struct SubsServiceStatus: Decodable, Sendable {}
@MainActor final class MaintenanceLock { static let shared = MaintenanceLock(); var isUp = false; func refreshNow() {} }
@MainActor final class WatchParty { static let shared = WatchParty(); var inRoom = false }
@MainActor final class ProfileStore { static let shared = ProfileStore(); func nudged() {} }
@MainActor enum StayAwake { static func set(_ why: String, _ on: Bool) {} }
enum Hardening { static var blocksNetwork: Bool { false } }
@MainActor final class PassPro { static let shared = PassPro(); var apiFallbackBase: String? { nil } }

enum NetworkSpeed { static var current: Int { 0 }; static var isAuto: Bool { true } }
struct NetworkPath: Equatable, Codable, Sendable {
    enum Kind: String, Codable, Sendable { case wifi, wired, cellular, other }
    var online: Bool, kind: Kind, expensive: Bool, constrained: Bool
    var metered: Bool { expensive || kind == .cellular }
}
struct NetworkCheck: Codable, Equatable, Sendable { var path: NetworkPath, mbps: Double?, rttMs: Double?, percent: Int, at: Date }
@MainActor @Observable final class NetworkAuto {
    static let shared = NetworkAuto()
    private(set) var last: NetworkCheck?
    var currentPath: NetworkPath?
    var reconnectCount = 0
    var offline = false
}
@MainActor final class AppNav { static let shared = AppNav(); var notice: URL? }

extension Notification.Name { static let cuvenPlayerClosed = Notification.Name("e"), cuvenPlayerPresented = Notification.Name("f") }
extension URLSessionConfiguration { var sessionSendsLaunchEvents: Bool { get { true } set {} }; var isDiscretionary: Bool { get { true } set {} } }
extension URLResourceKey { static let volumeAvailableCapacityForImportantUsageKey = URLResourceKey("x") }
extension URLResourceValues { var volumeAvailableCapacityForImportantUsage: Int64? { nil } }
struct LiveFilter: Hashable {}
struct LiveWatchTarget: Hashable {}
struct ShortSaved: Hashable {}
struct ShortWatchTarget: Hashable {}

struct PlayRequest {
    var path: String
    var name: String
    var title: String
    var subtitle: String? = nil
    var artwork: String? = nil
    var seriesPath: String? = nil
    var episode: Int? = nil
    var queue: [PlayRequest] = []
}

struct FinaleTile: Hashable, Identifiable {
    let id: String
    let art: URL?
    let logo: URL?
}

struct MediaSpec {
    var container: String?
    var resolution: String?
    var range: String?
    var video: String?
    var audio: String?
    var size: String?

    init(name: String, size: Int64? = nil) {
        func has(_ p: String) -> Bool { name.range(of: p, options: [.regularExpression, .caseInsensitive]) != nil }
        let ext = (name as NSString).pathExtension.uppercased()
        container = ext.isEmpty ? nil : ext

        if has("4320p|[. _-]8K[. _-]") { resolution = "8K" }
        else if has("2160p|[. _-]4K[. _-]|UHD") { resolution = "4K" }
        else if has("1080[pi]") { resolution = "1080p" }
        else if has("720p") { resolution = "720p" }

        if has("DOLBY[. _-]?VISION|[. _-]DV[. _-]|DoVi") { range = "杜比视界" }
        else if has("HDR10\\+|HDR10PLUS") { range = "HDR10+" }
        else if has("HDR10|[. _-]HDR[. _-]") { range = "HDR10" }
        else if has("[. _-]HLG[. _-]") { range = "HLG" }

        var v: String?
        if has("x265|HEVC|H[. ]?265") { v = "HEVC" }
        else if has("x264|AVC|H[. ]?264") { v = "H.264" }
        else if has("[. _-]AV1[. _-]") { v = "AV1" }
        if let c = v, has("10[ ._-]?bit") { v = c + " 10 bit" }
        video = v

        var codec: String?
        if has("TrueHD") { codec = "TrueHD" }
        else if has("DTS[. _-]?X") { codec = "DTS:X" }
        else if has("DTS[. _-]?HD") { codec = "DTS-HD MA" }
        else if has("DTS") { codec = "DTS" }
        else if has("DDP|DD\\+|E-?AC-?3") { codec = "杜比数字+" }
        else if has("[. _-]DD[. _-]?[257][. ][01]|AC-?3") { codec = "杜比数字" }
        else if has("FLAC") { codec = "FLAC" }
        else if has("AAC") { codec = "AAC" }
        else if has("OPUS") { codec = "Opus" }
        let base = [codec, Self.channels(name)].compactMap { $0 }.joined(separator: " ")
        if has("ATMOS") { audio = "杜比全景声" + (base.isEmpty ? "" : "（\(base)）") }
        else { audio = base.isEmpty ? nil : base }

        if let size, size > 0 { self.size = ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    }

    /// 声道：「5.1」「7.1」「2.0」（前后不挨着别的数字，免得把 1080、H.264 认成声道）
    private static func channels(_ name: String) -> String? {
        guard let r = name.range(of: "(?<![0-9])[2-9][. ][01](?![0-9])", options: .regularExpression) else { return nil }
        return name[r].replacingOccurrences(of: " ", with: ".")
    }

    /// 同一部片几个版本比高低（重复的影片只展示规格较高的那个：AppModel.higherSpec）：分辨率 → 动态范围 → 音轨。认不出分辨率的排在 720p 下面
    var rank: Int {
        let res: Int
        switch resolution {
        case "8K": res = 5
        case "4K": res = 4
        case "1080p": res = 3
        case "720p": res = 2
        default: res = 1
        }
        let hdr: Int
        switch range {
        case "杜比视界": hdr = 4
        case "HDR10+": hdr = 3
        case "HDR10": hdr = 2
        case "HLG": hdr = 1
        default: hdr = 0
        }
        let a = (audio ?? "").lowercased()
        let sound = a.contains("全景声") || a.contains("dts:x") ? 3 : (a.contains("truehd") || a.contains("dts-hd") ? 2 : (a.isEmpty ? 0 : 1))
        return res * 1000 + hdr * 100 + sound * 10
    }

    /// 卡上的大字：「4K · 杜比视界」；什么都认不出就是 nil
    var headline: String? {
        let s = [resolution, range].compactMap { $0 }.joined(separator: " · ")
        return s.isEmpty ? nil : s
    }

    /// 剧集：目录名里读出来的分辨率 / HDR / 音频（Worker 的 tvSeriesTags）优先，读不到再看第一集的文件名
    static func series(_ s: Series, firstFile: String?) -> MediaSpec {
        var spec = MediaSpec(name: firstFile ?? "")
        if let r = s.res?.uppercased(), !r.isEmpty {
            if r.contains("8K") || r.contains("4320") { spec.resolution = "8K" }
            else if r.contains("4K") || r.contains("2160") || r.contains("UHD") { spec.resolution = "4K" }
            else if r.contains("1080") { spec.resolution = "1080p" }
            else if r.contains("720") { spec.resolution = "720p" }
        }
        if let h = s.hdr?.uppercased(), !h.isEmpty {
            if h.contains("DV") || h.contains("VISION") { spec.range = "杜比视界" }
            else if h.contains("10+") || h.contains("PLUS") { spec.range = "HDR10+" }
            else if h.contains("HLG") { spec.range = "HLG" }
            else { spec.range = "HDR10" }
        }
        if let a = s.audio, !a.isEmpty { spec.audio = a == "Atmos" ? "杜比全景声" : a }
        return spec
    }
}


@MainActor enum DemoData { nonisolated static var enabled: Bool { false }
    static func populate(_ m: AppModel) {}
    static func folderContents(_ f: LibraryFolder, videos: [Video]) -> (folders: [LibraryFolder], videos: [Video]) { ([], []) }
    static func trailers(for v: Video) -> [Trailer] { [] }
    static func person(_ m: CastMember) -> PersonInfo { fatalError() }
}
@MainActor final class PlayerCoordinator { static let shared = PlayerCoordinator(); var isOpen: Bool { false }; func play(_ r: PlayRequest, model: AppModel) {}
    /// 被点名放的、听到的吩咐
    var summons: [WatchEntry] = [], orders: [String] = [], isSummonable = true
    func summoned(_ e: WatchEntry, model: AppModel, by caller: String? = nil) { summons.append(e) }
    func obey(_ o: EmbyClient.RemoteOrder, from server: String) { orders.append("\(o)") }
    struct Showing: Equatable { var path: String, series: String?, episode: Int?, at = 0.0, length: Double?, isPaused = false, isStarting = false, isFailed = false, isPart = false, turn = 0 }
    var showing: Showing?
    func pauseForMaintenance() {}
    func obey(_ o: EmbyClient.RemoteOrder, turn: Int) { orders.append("\(o) \(turn)") } }
@MainActor final class WidgetExport { static let shared = WidgetExport(); var paths: [String] { [] }; func schedule() {} }
@MainActor final class TrailerCache { static let shared = TrailerCache(); func wantHeroes(_ l: [(key: String, hls: String)]) {} }
final class ImagePipeline: @unchecked Sendable { static let shared = ImagePipeline(); func clearDisk() {}; var diskUsage: Int64 { 0 }; func saved(_ u: URL) -> Data? { nil }; var fetch: (@Sendable (URL) async -> Data?)?; func data(_ u: URL) async -> Data? { await fetch?(u) } }
struct Tok { var userId: String?, token = "" }
actor TokenBroker { static let shared = TokenBroker(); static func stored() -> Tok? { nil }; func token(force: Bool = false) async -> Result<String, Error> { .success("") } }
final class UsageMeter: @unchecked Sendable { enum K { case data, video, image }; static let shared = UsageMeter(); func add(_ n: Int, to: K) {} }
enum SecurityAPI { static let buildHeader = "X-Cuven-Build"; static var buildNumber: String { "" }; static let base = "http://127.0.0.1:9"
    struct Failure: Error, Equatable, Sendable { var status: Int, code: String, message: String, attemptsLeft: Int? = nil, body: Data? = nil
        static var badReply: Failure { Failure(status: 0, code: "bad", message: "") }
        static var offline: Failure { Failure(status: 0, code: "offline", message: "") }
        static var signedOut: Failure { Failure(status: 401, code: "out", message: "") } }
    static func authed(_ method: String, _ path: String, body: Data? = nil, type: String = "", timeout: TimeInterval = 20) async -> Result<Data, Failure> { .failure(.offline) }
}
typealias CFNumber = NSNumber
func CFGetTypeID(_ n: NSNumber) -> Int { 1 }
func CFBooleanGetTypeID() -> Int { 0 }
func CFNumberIsFloatType(_ n: NSNumber) -> Bool { true }
enum Relative { static func date(_ s: String?) -> Date? { s.flatMap { ISO8601DateFormatter().date(from: $0) } }; static func string(_ d: Date) -> String { "" } }
extension Perf { static func ms(_ a: Date, _ b: Date) -> Int { 0 } }
enum ClipCollection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case series, anime
    var id: String { rawValue }
    @MainActor static func members(_ c: ClipCollection, model: AppModel, movies: [Video]) -> [HomeEntry] { [] }
    @MainActor static func ordered(_ l: [HomeEntry], model: AppModel) -> [HomeEntry] { [] }
}
struct FlowPalette { static let all = FlowPalette(), movie = FlowPalette(), tv = FlowPalette() }
@MainActor enum ExternalCloudPrompt { static func ask() async -> Bool? { nil } }
