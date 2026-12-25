import Foundation
import UIKit
import UserNotifications

// MARK: - 弱网预先缓存（详情页「预先画面质量处理」）
//
// 用户要求：网络不好、或者账户页「网络速度」低于 50% 时，详情页的「播放」换成「预先画面质量处理」；
// 按了就在后台把这部片「从现在看到的地方往后」先下到本机，按「立即播放」时马上用上已经下好的，同时接着往后下，弱网也放得顺。
// · 下什么：和播放器要的是同一份 HLS（Worker 实时重封装的 fMP4 分段：主列表、视频列表、默认音轨的列表、init、分段），
//   按播放列表里的时间排好，从续播的位置（没看过就从头）往后一段段下；
// · 下多少：最多这部片文件大小的一半（用户要求「缓存 max = 影片总容量的 50%」），还要放得进手机：先看可用空间，
//   留出 max(5 GB, 总容量的 10%) 不碰，再减去别的片还要下的；放不下最少的那一截（10 分钟或 1 GB）就说空间不足、不开始；
//   下的过程中可用空间掉到留着的那一截以下就停（「储存空间不足」）；
// · 下几部：最多 3 部（满了再加一部，把最久没用的那部删掉）；网络好（这条网络上半小时内测得 50 Mbps 以上、延迟 250 ms 以内，
//   或者 Wi‑Fi / 有线还没测）时几部一起下，网络差时一次只下一部（正在放的、最近按的那部先下）；
// · 播放器开着时让路（网络让给播放）：别的片一律不下；在放的这一部最多同时下 1 个（网络好 2 个），只下代理正在转的那一段往后的，
//   代理正在转的那一段不重复下；退到后台前排的那一大批，回到前台只留离播放位置最近的几个；
// · 怎么下：系统的后台下载（URLSession 后台会话）——App 退到后台、锁屏也照样全速下；退到后台前把后面一大截先排给系统，
//   系统叫醒 App 时（CuvenApp 的 backgroundTask）再排下一截；
// · 边看边下：「立即播放」走本机的代理（PrecacheServer：只听 127.0.0.1），有的分段从本机出，没有的去 Worker 取、边转给播放器边存下；
//   代理看到播放器要到第几段，下载就跟到那儿往后接着下；存满了（50%）就把已经看过的那几段删掉腾地方，一直往后滚（动态的窗口）；
// · 缓存到 25%（能缓存的上限的四分之一）时发一条通知（用户要求）：「《影片名》现已可供观看，预先品质处理已经完成。」——
//   App 开着时也弹横幅、响铃（用户要求维持）；正在放这一部时不发（人已经在看）；每部只发一次。按「预先画面质量处理」时才问通知权限（系统还没问过的话）。
//   退到后台时先只把到 25% 的那一截排给系统：系统下完这一批就叫醒 App，通知按时发出去，再排后面的；「下载」的整部下齐了才发；
// · 详情页的「下载」（用户要求「下载指的是预先缓存 100%」）是同一套：整部从头到尾都下（不受一半的上限、不按续播位置裁掉前面），
//   不算在「最多 3 部」里、不会被挤掉，播放时也不删看过的；空间要放得下整部（文件大小 + 留着的那一截）；
// · 外接影片（用户自己的服务器上的）只有「下载」，没有预先缓存：没有分段，下的是原文件，切成几十 MB 一截、一截一个后台任务（ExternalCopy）；
//   排队、重试、空间、后台都是这一套。从哪儿取由 ExternalStore 说，口令不存在这里；放的时候不走 PrecacheServer 的 /c/，走 ExternalPlayback；
// · 演示数据（UI 测试）时不下。

/// 「预先缓存」开关（账户页「网络」那一组；用户要求 2026-12-16「在设置中加一个 预先缓存开关 允许用户关闭自动下载」），默认开着。
/// 关掉以后 App 不再自己下任何东西：详情页不再把「播放」换成「预先画面质量处理」；正在后台下的（一半那种）停下来，启动、播放、
/// 回前台、文件坏了都不再自己接着下；编辑推荐、头图的预告片也不再在后台缓存（TrailerCache）。已经下好的照样能放；
/// 自己按的「下载」（整部）、自己按的「继续」不受影响。再打开：被它停下的那几部接着下
enum AutoDownload {
    static let key = "cuven_auto_download"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

/// 预先缓存的文件放在哪：Library/Caches/Precache/<影片>/<idh>/…（系统空间吃紧时可以清掉；不进 iCloud 备份）
enum PrecacheFiles {
    static let root: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Precache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    static func file(_ id: String, _ rel: String) -> URL { dir(id).appendingPathComponent(rel) }

    /// rel 只许是播放列表里那种相对路径（字母数字、点、横杠、下划线、斜杠），不许「..」、不许以斜杠开头
    static func safe(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("..") else { return false }
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/"))
        return rel.unicodeScalars.allSatisfy { ok.contains($0) }
    }

    /// 影片的编号：路径的 FNV-1a（十六进制，只有字母数字，能直接放进代理的地址里）
    static func id(for path: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// 删掉一部的目录：先改名挪开（马上就不在原处了），真删放到后台（几十 GB 的几百个文件，不卡主线程）
    static func trash(_ id: String) {
        let fm = FileManager.default
        let folder = Self.dir(id)
        guard fm.fileExists(atPath: folder.path) else { return }
        let bin = root.appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
        if (try? fm.moveItem(at: folder, to: bin)) != nil {
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: bin) }
        } else {
            try? fm.removeItem(at: folder)
        }
    }

    /// 上次没删完的（App 在删的时候被关了）
    static func emptyTrash() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let list = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for u in list where u.lastPathComponent.hasPrefix(".trash-") { try? fm.removeItem(at: u) }
        }
    }

    static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 下好 / 取好的临时文件挪成正式的：原来有就整个换掉（不先删：挪不过去时原来那份还在）
    static func promote(_ from: URL, to dest: URL) -> Bool {
        let fm = FileManager.default
        if (try? fm.moveItem(at: from, to: dest)) != nil { return true }
        guard fm.fileExists(atPath: from.path), fm.fileExists(atPath: dest.path) else { return false }
        do {
            _ = try fm.replaceItemAt(dest, withItemAt: from)
            return true
        } catch {
            return false
        }
    }

    /// 后台下载任务的说明：「影片编号|相对路径」
    static func describe(_ id: String, _ rel: String) -> String { id + "|" + rel }
    static func parse(_ s: String?) -> (id: String, rel: String)? {
        guard let s, let bar = s.firstIndex(of: "|") else { return nil }
        let id = String(s[..<bar]), rel = String(s[s.index(after: bar)...])
        guard !id.isEmpty, safe(rel) else { return nil }
        return (id, rel)
    }
}

/// 读 Worker 给的 HLS 播放列表（格式见 Stream_v25.js 的 hlsMaster / hlsMediaPl：相对地址、一条视频、可能另有音轨）
enum PrecacheHLS {
    struct Master: Equatable {
        /// 视频列表（相对主列表）：「<idh>/v.m3u8」
        var video: String
        /// 默认音轨另有列表时（没混在视频分段里）：「<idh>/a1.m3u8」「<idh>/t2.m3u8」
        var audio: String?
        var idh: String
    }

    struct Segment {
        var rel: String
        var start: Double
        var dur: Double
    }

    struct Media {
        var map: String?
        var segments: [Segment]
    }

    static func master(_ text: String) -> Master? {
        var video: String?
        var audio: String?
        var wantURI = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") { wantURI = true; continue }
            if wantURI, !line.isEmpty, !line.hasPrefix("#") {
                if video == nil { video = line }
                wantURI = false
                continue
            }
            if line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO"), line.contains("DEFAULT=YES"),
               let uri = attr(line, "URI") {
                audio = uri
            }
        }
        guard let v = video, let idh = v.split(separator: "/").first.map(String.init), v.contains("/") else { return nil }
        return Master(video: v, audio: audio, idh: idh)
    }

    /// dir：这份列表所在的目录（相对主列表，带结尾的斜杠：「<idh>/」）
    static func media(_ text: String, dir: String) -> Media {
        var map: String?
        var segments: [Segment] = []
        var pending: Double?
        var t = 0.0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:"), let uri = attr(line, "URI") {
                map = dir + uri
            } else if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst(8).split(separator: ",").first.flatMap { Double(String($0)) }
                pending = max(0, v ?? 0)
            } else if !line.isEmpty, !line.hasPrefix("#"), let d = pending {
                segments.append(Segment(rel: dir + line, start: t, dur: d))
                t += d
                pending = nil
            }
        }
        return Media(map: map, segments: segments)
    }

    /// 没网时给播放器的主列表：另有列表的音轨，本机没有整条（has）的不列；默认那条一直留着。
    /// 以前照原样给：首选音轨设了「国语」「英语」之类、或者放着时换音轨，播放器就去要本机没有的那一条，一直转圈放不出来；
    /// 不列的话落回默认音轨（TrackPrefs），「音频」菜单里也只有真能换的。
    /// 两种语言并成的那条字幕也一样：选过它的人没网时落回存着的那条中文，不是一片空白
    static func offline(_ text: String, has: (String) -> Bool) -> String {
        text.components(separatedBy: "\n").filter { line in
            guard line.hasPrefix("#EXT-X-MEDIA:"), let uri = attr(line, "URI"),
                  line.contains("TYPE=AUDIO") && !line.contains("DEFAULT=YES") || uri.contains("/d-") else { return true }
            return has(uri)
        }.joined(separator: "\n")
    }

    /// 列表的目录：「<idh>/v.m3u8」→「<idh>/」
    static func dir(of rel: String) -> String {
        guard let slash = rel.lastIndex(of: "/") else { return "" }
        return String(rel[...slash])
    }

    /// 属性：`KEY="value"` 或 `KEY=value`
    static func attr(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: key + "=") else { return nil }
        var rest = line[r.upperBound...]
        if rest.hasPrefix("\"") {
            rest = rest.dropFirst()
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }
        return String(rest.prefix { $0 != "," })
    }
}

@MainActor
@Observable
final class Precache {
    static let shared = Precache()

    enum Phase: String, Codable {
        /// 正在问片源、读播放列表、算空间
        case preparing
        /// 排着队（网络差时一次只下一部）或者在等网络
        case queued
        case downloading
        case paused
        /// 下够了（这部片的一半，或者下到了片尾）
        case done
        /// 下不下去了（整部的连着很多轮一个文件都没多出来、服务器没有给能下的）：等人按「继续下载」
        case failed
        /// 手机空间不够了
        case noSpace
    }

    struct Item: Codable, Equatable, Identifiable {
        var id: String
        var path: String
        var name: String
        /// 文件大小（字节）
        var size: Int64
        /// 最多下这么多（文件大小的一半，放得进手机的那么多）
        var target: Int64
        /// 本机已经有的
        var bytes: Int64 = 0
        /// 从哪儿开始下（秒）：按下时续播的位置
        var start: Double
        /// 下到哪儿了（秒）：播放器要到哪一段就跟到哪一段，往后接着下
        var cursor: Double
        var phase: Phase
        var created: Double
        var used: Double
        /// Worker 的索引编号（播放列表的目录名）：文件换了 / 引擎升级了它就变，旧的分段作废
        var idh: String?
        /// 通知里的片名（中文名）
        var title: String?
        /// 「可供观看」的那条通知发过了（预先缓存的到 25%，整部的下齐了）
        var notified: Bool?
        /// 详情页的「下载」：整部都下（预先缓存 100%）
        var full: Bool?
        /// 详情页上这一部现在是哪个文件（路径），和下载的不是同一份时才有：按它也找得到这里（relink）
        var now: String?
        /// 哪一页上都找不到它了：片库里没有这一部了，或者现在的那一份自己也下了（relink）。列在账户页（orphans）
        var gone: Bool?
        /// 剧集的一集：是哪一季的（路径）、第几集。连不上服务器时分集列表靠它
        var series: String?
        var episode: Int?
        /// 同 EpisodeFile：一个文件里有几集的到第几集为止；没写集号的叫什么
        var last: Int?
        var label: String?
        /// 那台服务器不让下载，停下的
        var refused: Bool?
        /// 整季一起下的：整季叫什么（「剧名 · 第 1 季」）。都有了结果才发一条通知，不一集响一次
        var batch: String?

        /// 用户自己的服务器上的
        var isExternal: Bool { ExternalPath.isExternal(path) }
        var isFull: Bool { full == true }
        /// 整部的、下齐了
        var isWhole: Bool { isFull && phase == .done }

        var progress: Double {
            // 整部的齐了才是 100%：按字节算的可能先到头，还缺着几段
            if isFull { return phase == .done ? 1 : (target > 0 ? min(0.99, Double(bytes) / Double(target)) : 0) }
            return target > 0 ? min(1, Double(bytes) / Double(target)) : 0
        }
        /// 到了能看的那一截（25%）。「下载」的整部、外接的，下齐了才算：带上飞机看的，说早了看到四分之一就断
        var ready: Bool { isExternal || isFull ? isWhole : target > 0 && Double(bytes) >= Double(target) * Precache.readyFraction }
    }

    enum StartResult: Equatable {
        case started
        /// 放不下：至少要这么多可用空间（字节）
        case noSpace(needed: Int64)
        case unavailable
    }

    /// 影片编号 → 一部（详情页看着它）
    private(set) var items: [String: Item] = [:]

    private struct PlanFile {
        var rel: String
        var start: Double
        var end: Double
        var isVideo: Bool
    }

    private struct Plan {
        /// init 在前（start = -1），再按开始时间排好的分段（视频和另有列表的音轨混在一起）
        var files: [PlanFile]
        var byRel: [String: Int]
        var duration: Double
        var segmentCount: Int
    }

    /// 从哪儿取
    private struct Base {
        /// 片库的：签过名的那层目录；外接的：跟着跳转走到底的文件地址
        var url: URL
        var at = Date()
        /// 多久换一个新的（签名 12 小时有效，6 小时换一次）
        var life: Double = 6 * 3600
        /// 外接的才有：每一截的请求从它来（口令在里面，只在内存里）
        var source: ExternalSource?
        /// 外接的：从它那儿下到过东西了；不灵了
        var worked = false
        var dead = false

        var alive: Bool { !dead && Date().timeIntervalSince(at) < life }
    }

    static let sessionID = "us.cuven.tv.precache"
    /// 外接影片另用一个会话：同一台主机最多两条连接（退到后台时一次排给系统一大批，几条一起跑由会话管）
    static let homeSessionID = "us.cuven.tv.precache.home"
    /// 缓存到上限的这么多就算「能看了」：发通知（用户要求 25%）
    nonisolated static let readyFraction = 0.25
    private static let indexName = "index.json"
    private static let maxItems = 3
    private static let perItem = 3
    /// 外接的一次只下一部、一部最多两截：都是别人的服务器、网盘，同时要得多了会被限流、封号
    private static let homeLanes = 2
    private static let backgroundBatch = 160
    /// 整部的连着歇了这么多回（大约半个小时）、一个文件都没多出来：标没下完
    private static let giveUpAfter = 20
    /// 最多歇多久再试（秒）
    private static let longestRest: Double = 120

    @ObservationIgnored private var plans: [String: Plan] = [:]
    @ObservationIgnored private var cached: [String: Set<String>] = [:]
    @ObservationIgnored private var inflight: [String: Set<String>] = [:]
    @ObservationIgnored private var failures: [String: [String: Int]] = [:]
    @ObservationIgnored private var bases: [String: Base] = [:]
    /// 外接的：正在下的是哪一份、怎么切的（存在它目录里的 film.json）
    @ObservationIgnored private var films: [String: ExternalCopy] = [:]
    /// 外接的：有一截下来，记号和清单上的对不上
    @ObservationIgnored private var doubtful = Set<String>()
    /// 外接的：那头（多半是网盘直链）只许一条连接，一截一截下
    @ObservationIgnored private var single = Set<String>()
    /// 外接的：服务器说了等多久再来（Retry-After），到这时候以前不去
    @ObservationIgnored private var held: [String: Date] = [:]
    @ObservationIgnored private var preparing = Set<String>()
    @ObservationIgnored private var playingID: String?
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var home: URLSession?
    /// 一个会话一份：任务编号只在自己的会话里不重
    @ObservationIgnored private let delegate = PrecacheSessionDelegate()
    @ObservationIgnored private let homeDelegate = PrecacheSessionDelegate()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// 连着失败了几个文件（一部一部分开记：一部的文件没了，别的片照下，也不会因为别的片下得动就一直试它）
    @ObservationIgnored private var errorStreak: [String: Int] = [:]
    /// 歇着的 → 什么时候再试（waitAndRetry）：歇着的不排，别的片照下
    @ObservationIgnored private var resting: [String: Date] = [:]
    /// 连着歇了几回、中间一个文件都没多出来
    @ObservationIgnored private var fruitless: [String: Int] = [:]
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var wakeWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var wakeGeneration = 0
    /// 播放器开着（.cuvenPlayerPresented 到 .cuvenPlayerClosed）：后台下载让路
    @ObservationIgnored private var playerUp = false
    /// 代理正在边转边存的（后台不再排这几个）
    @ObservationIgnored private var relaying: [String: Set<String>] = [:]
    /// 自己取消了、系统还没交回结果的（交回来之前不再排，免得同一个文件排两遍）
    @ObservationIgnored private var cancelling: [String: Set<String>] = [:]
    /// pump 里签名过期、正在换新签名的（只换一次）
    @ObservationIgnored private var resigning = Set<String>()
    /// 上次看可用空间的时候（每下完一个文件都要看：问系统要可用空间不便宜，几秒看一次就够）
    @ObservationIgnored private var spaceCheckedAt: Date?
    /// 正在重新签名的（代理那边几个请求同时撞上过期时只签一次）
    @ObservationIgnored private var renewing: [String: Task<URL?, Never>] = [:]

    private init() {
        let url = PrecacheFiles.root.appendingPathComponent(Self.indexName)
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([Item].self, from: data) {
            for var it in list where FileManager.default.fileExists(atPath: PrecacheFiles.dir(it.id).path) {
                if it.phase == .preparing || it.phase == .downloading { it.phase = .queued }
                items[it.id] = it
            }
        }
    }

    // MARK: 给界面用

    func item(path: String) -> Item? { items[key(path)] }

    /// 片库里的这个文件记在哪一条上：下的就是它，或者下的是同一部的另一份（now）。
    /// 都没有就按路径给一个编号；那个编号上的已经跟着文件挪去别的路径了的，换一个，不碰它
    private func key(_ path: String) -> String {
        var id = PrecacheFiles.id(for: path)
        if items[id]?.path == path { return id }
        if let it = items.values.first(where: { $0.path == path }) ?? items.values.first(where: { $0.now == path }) { return it.id }
        while items[id] != nil { id += "x" }
        return id
    }

    /// 能不能下载：只有走 HLS 的片源（MKV，Worker 重封装成一段段的那种）能下；MP4 / MOV 是直接放整个文件，没有分段可下。
    /// 和服务器一样看路径的扩展名。外接的下的是原文件，哪种都行（剧集的一季不是文件，路径里还有斜杠）
    static func canDownload(_ path: String) -> Bool {
        if let (_, rest) = ExternalPath.split(path) { return !rest.contains("/") }
        return path.lowercased().hasSuffix(".mkv")
    }

    /// 外接的还要有一份能整份取走的原文件（光盘没有）
    private func downloadable(_ path: String) -> Bool { Self.canDownload(path) && (!ExternalPath.isExternal(path) || ExternalStore.shared.hasOriginal(path)) }

    /// 详情页给不给「下载」：能下的给；现在这一份不能下、早先下过另一份的也给，好看得到、删得掉
    func offersDownload(_ path: String) -> Bool { downloadable(path) || item(path: path)?.isFull == true }

    /// 停着的还能不能接着下：服务器后来不让下了的不能
    func canResume(_ path: String) -> Bool { !ExternalPath.isExternal(path) || ExternalStore.shared.mayDownload(path) }

    /// 详情页要不要把「播放」换成「预先画面质量处理」：网络速度低于 50%，或者测到的网速不够这部片的码率（留 25% 余量）。
    /// 只给 HLS 的片源（MKV：Worker 重封装成 HLS 的那种），离线、演示数据时不给
    func suggested(name: String, size: Int64?, runtime: Int?) -> Bool {
        guard AutoDownload.enabled, !DemoData.enabled, name.lowercased().hasSuffix(".mkv") else { return false }
        if NetworkSpeed.current < 50 { return true }
        guard let c = NetworkAuto.shared.last, Date().timeIntervalSince(c.at) < 3600, c.path.online else { return false }
        if c.path.constrained { return true }
        if let mbps = c.mbps {
            let need = Self.bitrateMbps(size: size, runtime: runtime) ?? 25
            return mbps < max(8, need * 1.25)
        }
        if let rtt = c.rttMs, rtt > 400 { return true }
        return false
    }

    /// 片源的平均码率（Mbps）：文件大小 ÷ 片长
    static func bitrateMbps(size: Int64?, runtime: Int?) -> Double? {
        guard let size, size > 0, let runtime, runtime > 0 else { return nil }
        return Double(size) * 8 / (Double(runtime) * 60) / 1_000_000
    }

    /// 按了「预先画面质量处理」：算好空间就开始下（从续播的位置往后）。title：通知里的片名
    func start(path: String, name: String, title: String, size: Int64?, runtime: Int?, resume: Double?) -> StartResult {
        guard !DemoData.enabled, !ExternalPath.isExternal(path) else { return .unavailable }
        boot()
        PrecacheNotice.requestPermission()
        let id = key(path)
        if var it = items[id] {
            if it.phase != .downloading { it.phase = .queued }
            it.used = Date().timeIntervalSince1970
            items[id] = it
            again(id)
            kick(id)
            return .started
        }
        let fileSize = max(0, size ?? 0)
        let budget = Self.budget(fileSize: fileSize, runtime: runtime, others: plannedRemaining(excluding: id))
        guard budget.target > 0 else { return .noSpace(needed: budget.needed) }
        // 最多 3 部（「下载」的整部不算、也不会被挤掉）：满了把最久没用的那部（不是正在放的那部）删掉
        while items.values.filter({ !$0.isFull }).count >= Self.maxItems,
              let old = items.values.filter({ $0.id != playingID && !$0.isFull }).min(by: { $0.used < $1.used }) {
            remove(old.id)
        }
        let now = Date().timeIntervalSince1970
        let from = max(0, resume ?? 0)
        items[id] = Item(id: id, path: path, name: name, size: fileSize, target: budget.target, start: from, cursor: from,
                         phase: .preparing, created: now, used: now, idh: nil, title: title, notified: nil, full: nil)
        try? FileManager.default.createDirectory(at: PrecacheFiles.dir(id), withIntermediateDirectories: true)
        save()
        Perf.log("precache: start (target \(budget.target >> 20) MB)")
        kick(id)
        return .started
    }

    /// 详情页的「下载」：整部都下（预先缓存 100%）。已经在预先缓存的那一部，升级成整部（前面没下的也补上）。
    /// series、episode：剧集的一集
    func download(path: String, name: String, title: String, size: Int64?, runtime: Int?, series: String? = nil, episode: EpisodeFile? = nil) -> StartResult {
        guard !DemoData.enabled, downloadable(path) else { return .unavailable }
        boot()
        PrecacheNotice.requestPermission()
        let r = place(path: path, name: name, title: title, size: size, series: series, episode: episode, used: Date().timeIntervalSince1970, space: Self.freeSpace())
        guard case .started = r else { return r }
        save()
        Perf.log("precache: download (\((size ?? 0) >> 20) MB)")
        kick(key(path))
        return r
    }

    /// 一季里的几集一次都排上，照先后一集接一集地下。name：整季叫什么（下完只发一条通知，写它）。
    /// 空间不够全下的，前面放得下的照下，回第一集放不下的那一集和它要多少
    func download(season files: [EpisodeFile], of series: String, name: String, title: (EpisodeFile) -> String) -> (started: Int, lacking: (file: EpisodeFile, needed: Int64)?) {
        let files = DemoData.enabled ? [] : files.filter { downloadable($0.path) }
        guard !files.isEmpty else { return (0, nil) }
        boot()
        PrecacheNotice.requestPermission()
        // 可用空间只问一次、名单只存一次。排着的谁最近按的谁先下（pump）：第一集记成最近的
        let space = Self.freeSpace(), now = Date().timeIntervalSince1970
        var ids: [String] = [], lacking: (file: EpisodeFile, needed: Int64)?
        for (i, f) in files.enumerated() {
            let r = place(path: f.path, name: f.name, title: title(f), size: f.size, series: series, episode: f,
                          used: now + Double(files.count - i) / 1000, space: space, batch: name)
            if case .noSpace(let n) = r { lacking = (f, n); break }
            ids.append(key(f.path))
        }
        save()
        Perf.log("precache: season (\(ids.count))")
        for id in ids { kick(id) }
        return (ids.count, lacking)
    }

    /// 记上这一部：整部都下。放不下的不记，回要多少空间
    private func place(path: String, name: String, title: String, size: Int64?, series: String?, episode: EpisodeFile?, used: Double, space: (free: Int64, total: Int64), batch: String? = nil) -> StartResult {
        let id = key(path)
        let fileSize = max(0, size ?? items[id]?.size ?? 0)
        if let need = lacking(fileSize, id, space) { return .noSpace(needed: need) }
        if var it = items[id] {
            // 预先缓存时说过「可供观看」的：下齐了再说一次
            if !it.isWhole { it.notified = nil }
            it.full = true
            it.target = max(it.target, fileSize)
            it.start = 0
            if it.phase != .downloading { it.phase = .queued }
            it.used = used
            it.batch = batch
            items[id] = it
            again(id)
        } else {
            items[id] = Item(id: id, path: path, name: name, size: fileSize, target: max(1, fileSize), start: 0, cursor: 0,
                             phase: .preparing, created: used, used: used, idh: nil, title: title, notified: nil, full: true, series: series, episode: episode?.ep, last: episode?.last, label: episode?.label, batch: batch)
            try? FileManager.default.createDirectory(at: PrecacheFiles.dir(id), withIntermediateDirectories: true)
        }
        return .started
    }

    func pause(path: String) {
        let id = key(path)
        guard var it = items[id] else { return }
        it.phase = .paused
        items[id] = it
        cancelTasks(id)
        save()
    }

    func resume(path: String) {
        let id = key(path)
        guard var it = items[id] else { return }
        it.phase = .queued
        it.used = Date().timeIntervalSince1970
        items[id] = it
        again(id)
        kick(id)
    }

    func delete(path: String) {
        remove(key(path))
        // 外接的一次只下一部：排在后面的接上
        pump()
    }

    // MARK: 一整季

    /// 一季的下载现在什么样（剧集页标题行那颗钮、季菜单）
    struct SeasonState {
        /// 还没下、也没看过的；在下、排着、停着的；下好了的
        var left: [EpisodeFile] = [], busy: [EpisodeFile] = [], whole: [EpisodeFile] = []
        /// 点了下载的这几集一共下了多少
        var progress = 0.0
        /// 有在下的、排着的（不是都停着、没下完）
        var running = false
    }

    func season(_ files: [EpisodeFile], seen: (EpisodeFile) -> Bool) -> SeasonState {
        var s = SeasonState(), mine: [Item] = []
        for f in files {
            if let it = item(path: f.path), it.isFull {
                mine.append(it)
                if it.isWhole { s.whole.append(f) } else { s.busy.append(f) }
            } else if downloadable(f.path), !seen(f) {
                s.left.append(f)
            }
        }
        (s.progress, s.running) = Self.sum(mine)
        return s
    }

    /// 「已下载」那一页卡上的角标：一季点了下载的那几集合起来
    func mark(season: String) -> (whole: Bool, progress: Double, running: Bool)? {
        let mine = items.values.filter { $0.series == season && $0.isFull }
        guard !mine.isEmpty else { return nil }
        let s = Self.sum(Array(mine))
        return (mine.allSatisfy(\.isWhole), s.0, s.1)
    }

    /// 几集合起来下了多少（按大小算），有没有在下的
    private static func sum(_ list: [Item]) -> (Double, Bool) {
        let all = list.reduce(0.0) { $0 + Double($1.target) }
        return (all > 0 ? list.reduce(0.0) { $0 + $1.progress * Double($1.target) } / all : 0, list.contains { running($0.phase) })
    }

    func pause(season files: [EpisodeFile]) {
        for f in files {
            let id = key(f.path)
            guard let p = items[id]?.phase, Self.running(p) else { continue }
            items[id]?.phase = .paused
            cancelTasks(id)
        }
        save()
    }

    /// 停着的、没下完的几集接着下，还是照先后（pump：最近按的先下，第一集记成最近的）
    func resume(season files: [EpisodeFile]) {
        let now = Date().timeIntervalSince1970
        var ids: [String] = []
        for (i, f) in files.enumerated() where canResume(f.path) {
            let id = key(f.path)
            guard let p = items[id]?.phase, p != .done, !Self.running(p) else { continue }
            items[id]?.phase = .queued
            items[id]?.used = now + Double(files.count - i) / 1000
            again(id)
            ids.append(id)
        }
        save()
        for id in ids { kick(id) }
    }

    /// 这一季点了下载的都删掉（「已下载」那一页），分集列表里现在是另一份文件的也算
    func delete(series: String) {
        for it in items.values where it.series == series && it.isFull { remove(it.id) }
        pump()
    }

    /// 一次删掉这几集：都删完了再轮到别的，不为马上要删的去问服务器
    func delete(season files: [EpisodeFile]) {
        for f in files { remove(key(f.path)) }
        pump()
    }

    // MARK: 片库里换了文件

    /// 哪一页上都找不到了的下载：账户页「缓存」下面一部一行，看得到、删得掉（GoneDownloads）
    var orphans: [Item] {
        DemoData.enabled ? [] : items.values.filter { $0.gone == true && $0.bytes > 0 }.sorted { $0.created < $1.created }
    }

    /// 片库里的文件挪了位置、换了一份（AppModel.relink 里和进度、片单一起叫）：下载好的也跟过去。以前只按路径认：路径一换，
    /// 详情页就说没下载、没网时放不了，几十 GB 一直占着，看不到也删不掉。
    /// 编号（目录名、后台任务）一直是下载时那个路径的，不改；分段的目录是服务器按文件内容编的（idh），和路径没有关系。所以：
    /// · 同一份文件挪了位置（大小一样）：改记新路径，分段照样对得上，签名、没下完的、边放边存都照常；
    /// · 换成了另一份：分段和新文件对不上。整部下好的，路径不改，只记下那一页现在是哪个文件（now）——看得到「已下载」、删得掉，
    ///   没网时放下载的这一份，有网时放新的那一份（playbackURL）；没下完的改下新的（旧文件没有了，再也下不完）；只是预先缓存的删掉；
    /// · 旧的还在片库里，那一页列的是规格更高的另一份：也记 now；
    /// · 片库里没有这一部了，或者现在的那一份自己也下了：记下来（gone）。整部下好的不替人删——旧文件没有了，认错了就再也下不到。
    /// 在放的时候不动，下次取片库时再说
    func relink(videos: [Video], moves: [String: String] = [:], twin: ((String) -> String?)? = nil) {
        guard !DemoData.enabled, !items.isEmpty, !videos.isEmpty, playingID == nil else { return }
        var live: [String: Video] = [:]
        for v in videos { live[v.path] = v }
        // 这个路径上的文件现在是哪一个：还在的就是它；不在了，追踪码一样的、服务器记着挪到 / 接到哪儿的、同一部留着的那一份
        func current(_ path: String) -> Video? {
            if let v = live[path] { return v }
            if let c = AutoTag.code(in: path), let v = videos.first(where: { AutoTag.code(in: $0.path) == c }) { return v }
            return moves[path].flatMap { live[$0] } ?? twin?(path).flatMap { live[$0] }
        }
        let before = items
        // 下齐了的在前：同一部有两份旧的，留齐的那份。外接的不在片库里，另有一套（review）；剧集的分集不在电影清单里，按剧集表认（relink(episodes:)）
        let order = items.values.filter { !$0.isExternal && $0.series == nil }.sorted { $0.isWhole != $1.isWhole ? $0.isWhole : $0.used > $1.used }.map(\.id)
        var seen = Set<String>()
        for id in order {
            guard var it = items[id] else { continue }
            seen.insert(id)
            let was = it
            it.now = nil
            it.gone = nil
            guard let file = current(was.path) ?? was.now.flatMap(current) else {
                it.gone = true
                if it != was { items[id] = it }
                continue
            }
            // 同一部只列规格最高的一份：那一页上是哪个文件
            let page = twin?(file.path).flatMap { live[$0] } ?? file
            let own = items.values.first { $0.id != id && ($0.path == page.path || $0.path == file.path || ($0.now == page.path && seen.contains($0.id))) }
            if file.path == it.path {
                if it.isFull, page.path != it.path {
                    if own == nil { it.now = page.path } else if it.isWhole { it.gone = true }
                }
                if it != was { items[id] = it }
                continue
            }
            if let own {
                if it.isFull, !own.isFull {
                    remove(own.id)
                } else if it.isWhole {
                    it.gone = true
                    if it != was { items[id] = it }
                    continue
                } else {
                    remove(id)
                    continue
                }
            }
            let same = it.size > 0 && file.size == it.size
            if !same, it.isWhole {
                it.now = page.path
                if it != was { items[id] = it }
            } else if same || (it.isFull && Self.canDownload(page.path)) {
                follow(id, same ? file : page)
                if it.isFull, same, page.path != file.path { items[id]?.now = page.path }
            } else {
                remove(id)
            }
        }
        if items != before { save() }
    }

    /// 片库剧集的分集：一季换了地方、一集换了文件的跟过去。那一季真的没有了才记下来（gone），下好的不替人删。
    /// 文件名没变的是同一份挪了位置：改记新路径；名字变了的当成换了一份：下齐了的只记下现在是哪个文件（now），没下完的改下新的
    func relink(episodes now: LibraryNow) {
        guard !DemoData.enabled, playingID == nil else { return }
        let before = items
        for it in before.values.sorted(by: { $0.isWhole != $1.isWhole ? $0.isWhole : $0.used > $1.used }) where !it.isExternal && items[it.id] != nil {
            guard let season = it.series else { continue }
            let was = it.now ?? it.path
            guard let to = now.place(of: was, in: season) else {
                items[it.id]?.gone = true
                continue
            }
            items[it.id]?.gone = nil
            items[it.id]?.series = to.season
            guard to.path != was else { continue }
            let name = to.path.split(separator: "/").last.map(String.init) ?? it.name
            if let own = items.values.first(where: { $0.id != it.id && $0.path == to.path }) {
                // 换过去的那一份自己也下了
                if own.isFull {
                    if it.isWhole { items[it.id]?.gone = true } else { remove(it.id) }
                    continue
                }
                remove(own.id)
            }
            if it.isWhole, name != it.name {
                items[it.id]?.now = to.path
            } else if Self.canDownload(to.path) {
                follow(it.id, Video(name: name, path: to.path, size: nil))
            } else {
                remove(it.id)
            }
        }
        if items != before { save() }
    }

    /// 外接的：服务器从名单里删了、文件从服务器上没了的，记下来（gone），和片库里没有了的一样列着，照样放得了、删得掉。
    /// gone（路径、哪一季的）说不准的是 nil，照原来的。服务器都删了、还没下完的再也下不完，停下
    func review(servers: Set<String>, gone: (String, String?) -> Bool?) {
        guard !DemoData.enabled else { return }
        let before = items
        for it in before.values where it.isExternal {
            let listed = ExternalPath.server(of: it.path).map { servers.contains($0) } ?? false
            guard let lost = listed ? gone(it.path, it.series) : true else { continue }
            if (it.gone == true) != lost { items[it.id]?.gone = lost ? true : nil }
            // 是服务器移除了、换了人，不是一季下完了：不发「整季好了」那一条
            if !listed, it.batch != nil { items[it.id]?.batch = nil }
            guard lost, !it.isWhole else { continue }
            if it.bytes <= 0, !listed || !Self.running(it.phase) {
                remove(it.id)
            } else if !listed {
                bases[it.id] = nil
                fail(it.id)
            }
        }
        if items != before { save() }
    }

    /// 文件夹、WebDAV 的清单重收以后，下载好的那一集归到了别的季、别的集号（ExternalShift）
    func refile(_ spots: [String: ExternalSpot]) {
        guard !DemoData.enabled else { return }
        let before = items
        for it in before.values {
            guard let s = spots[it.path] else { continue }
            items[it.id]?.series = s.season
            items[it.id]?.episode = s.episode
            items[it.id]?.last = s.last
            items[it.id]?.label = s.label
        }
        if items != before { save() }
    }

    /// 改从片库里的这个文件下（编号不变）：签名重新要、列表重新读。内容不一样的，prepare 认出目录编号变了，旧的分段作废
    private func follow(_ id: String, _ v: Video) {
        guard var it = items[id] else { return }
        cancelTasks(id)
        again(id)
        plans[id] = nil
        bases[id] = nil
        it.path = v.path
        it.name = v.name
        it.now = nil
        it.gone = nil
        if let size = v.size, size > 0, size != it.size {
            it.size = size
            it.target = size
        }
        items[id] = it
        Perf.log("precache: file moved")
        if Self.running(it.phase) { kick(id) }
    }

    /// 「预先缓存」开关变了（账户页）：关掉时把正在下的（一半那种；整部的「下载」不动）停下、记下是哪几部；再打开时那几部接着下
    func setAuto(_ on: Bool) {
        let d = UserDefaults.standard
        var held = Set(d.stringArray(forKey: Self.heldKey) ?? [])
        if on {
            for id in held where items[id]?.phase == .paused {
                items[id]?.phase = .queued
                kick(id)
            }
            held = []
        } else {
            for (id, it) in items where !it.isFull && (it.phase == .queued || it.phase == .downloading || it.phase == .preparing) {
                cancelTasks(id)
                items[id]?.phase = .paused
                held.insert(id)
            }
        }
        d.set(Array(held), forKey: Self.heldKey)
        save()
        pump()
    }

    private static let heldKey = "cuven_precache_held"

    // MARK: 给播放器用

    /// 这部片有预先缓存：返回本机代理的地址（播放器从那儿放：有的从本机出，没有的边取边存），并接着往后下；没有就是 nil
    func playbackURL(path: String, upstreamMaster: URL) async -> URL? {
        guard !DemoData.enabled else { return nil }
        let id = key(path)
        // 下载的是同一部的另一份：分段对不上这个文件，照常从网上放（没网时才放下载的那份）
        guard var it = items[id], it.path == path else { return nil }
        boot()
        let base = upstreamMaster.deletingLastPathComponent()
        bases[id] = Base(url: base)
        PrecacheServer.shared.setUpstream(id: id, base: base)
        PrecacheServer.shared.setOffline(id: id, false)
        guard let port = await PrecacheServer.shared.start() else {
            Perf.log("precache: proxy unavailable")
            return nil
        }
        playingID = id
        it.used = Date().timeIntervalSince1970
        // 「预先缓存」关着：一半那种不再自己接着往后下（已经有的照样从本机放，播放器要的那一段代理照样边转边存）。
        // 整部下好的状态不动，核对过真的缺了才接着下（reconcile）：以前一放就退回「正在下载」，这时网断了、服务器没回应，就一直显示没下完
        if AutoDownload.enabled || it.isFull, it.phase == .paused || it.phase == .failed || (it.phase == .done && !it.isFull) { it.phase = .queued }
        items[id] = it
        again(id)
        kick(id)
        return URL(string: "http://127.0.0.1:\(port)/c/\(id)/master.m3u8")
    }

    /// 断网时放下载好的（或缓存过的）：不问服务器（签名、上游都不要），本机代理直接出存好的主列表和分段。
    /// 没有存过主列表、一点都没下：nil
    func offlinePlaybackURL(path: String) async -> URL? {
        guard !DemoData.enabled else { return nil }
        let id = key(path)
        guard var it = items[id], it.bytes > 0, readCached(id, "master.m3u8") != nil else { return nil }
        boot()
        PrecacheServer.shared.setOffline(id: id, true)
        guard let port = await PrecacheServer.shared.start() else {
            Perf.log("precache: proxy unavailable (offline)")
            return nil
        }
        playingID = id
        it.used = Date().timeIntervalSince1970
        items[id] = it
        return URL(string: "http://127.0.0.1:\(port)/c/\(id)/master.m3u8")
    }

    /// 代理看到播放器要了某一段（视频）：下载跟到这儿往后接着下
    fileprivate func requested(id: String, rel: String) {
        guard var it = items[id], let plan = plans[id], let k = plan.byRel[rel] else { return }
        let f = plan.files[k]
        guard f.isVideo, abs(f.start - it.cursor) > 0.5 else { return }
        it.cursor = f.start
        if it.phase == .done, AutoDownload.enabled, !it.isFull { it.phase = .queued }
        items[id] = it
        playingID = id
        reconcile(id)
        pump()
    }

    /// 代理边转边存下了一个文件
    fileprivate func relayed(id: String, rel: String, size: Int64) {
        guard items[id] != nil else { return }
        if cached[id, default: []].insert(rel).inserted {
            items[id]?.bytes += size
            progressed(id, rel)
            notifyIfReady(id)
            saveSoon()
        }
        reconcile(id)
    }

    /// 代理开始边转边存一个文件：后台不再排它；后台正好在下这一个（代理等过了还没下好）就取消后台那一份，同一个文件不下两遍
    fileprivate func relayStarted(id: String, rel: String) {
        guard items[id] != nil else { return }
        relaying[id, default: []].insert(rel)
        guard inflight[id]?.contains(rel) == true else { return }
        inflight[id]?.remove(rel)
        cancelling[id, default: []].insert(rel)
        let name = PrecacheFiles.describe(id, rel)
        session?.getAllTasks { list in
            for t in list where t.taskDescription == name { t.cancel() }
        }
    }

    fileprivate func relayEnded(id: String, rel: String) {
        relaying[id]?.remove(rel)
    }

    /// 代理发现本机这份是空的 / 坏的，已经删了：不再算在已经有的里面（后台会重新下）
    fileprivate func dropped(id: String, rel: String, size: Int64) {
        guard items[id] != nil else { return }
        if cached[id]?.remove(rel) != nil { items[id]?.bytes = max(0, (items[id]?.bytes ?? 0) - size) }
        if items[id]?.phase == .done, AutoDownload.enabled || items[id]?.isFull == true { items[id]?.phase = .queued }
        saveSoon()
        // 还没排过计划的（没网时放的、刚打开 App 就放的）：先去排，不然只改了状态、没有人去下
        if plans[id] == nil, items[id]?.phase == .queued { return kick(id) }
        reconcile(id)
        pump()
    }

    /// 代理问：后台下载是不是正在下这一个文件（是就先等它下好，同一段不取两遍）
    func isDownloading(id: String, rel: String) -> Bool {
        inflight[id]?.contains(rel) == true
    }

    /// 代理那边撞上签名过期（401 / 403）、或者没有上游地址：重新签一次（照旧走原来那个入口）。nil = 签不到
    func renewBase(_ id: String, like old: URL?) async -> URL? {
        // 刚换过（别的请求先撞上了）：直接用
        if let b = bases[id], b.url != old, Date().timeIntervalSince(b.at) < 60 { return b.url }
        if let t = renewing[id] { return await t.value }
        let t: Task<URL?, Never> = Task { await self.signBase(id, like: old) }
        renewing[id] = t
        let url = await t.value
        renewing[id] = nil
        return url
    }

    private func signBase(_ id: String, like old: URL?) async -> URL? {
        guard let it = items[id], let sign = try? await APIClient.shared.streamSign(path: it.path),
              let hls = sign.hls, !hls.isEmpty else { return nil }
        var root = APIClient.base
        if let old, let scheme = old.scheme, let host = old.host {
            root = "\(scheme)://\(host)" + (old.port.map { ":\($0)" } ?? "")
        }
        guard let master = URL(string: root + hls) else { return nil }
        let base = master.deletingLastPathComponent()
        bases[id] = Base(url: base)
        PrecacheServer.shared.setUpstream(id: id, base: base)
        Perf.log("precache: re-signed for the proxy")
        return base
    }

    /// 清除缓存（Stores.clearCaches）：本机的预先缓存过一遍——空的、坏的文件删掉（之后重新下）、没收拾的临时文件删掉，重新算有多少；
    /// 连着失败的记录、签名地址都清掉（重新签、重新选线路）。下好的、完好的都留着
    func verify() {
        guard started else { return }
        failures = [:]
        bases = [:]
        errorStreak = [:]
        resting = [:]
        fruitless = [:]
        cancelling = [:]
        let jobs = items.keys.map { PrecacheScan(id: $0, rels: plans[$0]?.files.map(\.rel)) }
        guard !jobs.isEmpty else { return }
        Task.detached(priority: .utility) {
            let done = PrecacheCheck.scan(jobs)
            await MainActor.run { Precache.shared.applyScan(done) }
        }
    }

    private func applyScan(_ list: [PrecacheScan]) {
        var removed = 0
        for s in list where items[s.id] != nil {
            removed += s.removed.count
            if let have = s.have, let plan = plans[s.id], plan.files.map(\.rel) == s.rels {
                cached[s.id] = have
                items[s.id]?.bytes = s.bytes
            } else if !s.removed.isEmpty {
                for rel in s.removed { cached[s.id]?.remove(rel) }
                items[s.id]?.bytes = max(0, (items[s.id]?.bytes ?? 0) - s.removedBytes)
            }
            // 下好的那一部少了文件：接着补上
            if !s.removed.isEmpty, items[s.id]?.phase == .done, AutoDownload.enabled || items[s.id]?.isFull == true { items[s.id]?.phase = .queued }
        }
        save()
        Perf.log("precache: verified, \(removed) bad files removed")
        for id in items.keys where items[id]?.phase == .queued || items[id]?.phase == .downloading { kick(id) }
    }

    /// 到了 25%（「下载」的整部、外接的是下齐了）：发「现已可供观看」的通知（每部一次；正在放这一部时不发，只记下发过了）
    private func notifyIfReady(_ id: String) {
        guard let it = items[id], it.notified != true, it.ready else { return }
        items[id]?.notified = true
        if it.batch != nil {
            seasonReady(it)
        } else if playingID != id {
            PrecacheNotice.ready(id: id, title: it.title ?? FileName.title(it.name), whole: it.isWhole, series: it.series)
            Perf.log("precache: ready notice")
        }
        save()
    }

    // MARK: 后台

    /// 系统为后台下载叫醒了 App（CuvenApp 的 backgroundTask）：接上会话、等它把结果交完（最多 15 秒），再排下一截。
    /// 系统一共只给 30 秒，全部做完不超过 27 秒
    func handleBackgroundWake() async {
        let until = Date().addingTimeInterval(27)
        boot()
        wakeGeneration &+= 1
        let gen = wakeGeneration
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            wakeWaiters.append(c)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                // 上一次叫醒留下的计时到了：不放走这一次的（不然这一次没等结果就去排下一截）
                guard self.wakeGeneration == gen else { return }
                self.releaseWaiters()
            }
        }
        await freshen(until: min(until, Date().addingTimeInterval(12)))
        topUpForBackground()
    }

    /// 系统叫醒 App 时，外接的地址多半过期了（网盘直链）、或者还没问过：先问好，下一大截才排得上。最多等到 until。
    /// 一集下完了、轮到下一集的也在这里等它问好：以前没等，一个都没排给系统，锁着屏整季只下完正在下的那一集
    private func freshen(until: Date) async {
        nextInLine()
        let now = Date()
        let ids = Set(items.values.filter {
            $0.isExternal && ($0.phase == .queued || $0.phase == .downloading) && plans[$0.id] != nil && bases[$0.id]?.alive != true && (resting[$0.id] ?? .distantPast) <= now
        }.map(\.id))
        for id in ids {
            if resting[id] != nil { rested(id) }
            resign(id)
        }
        while !preparing.isEmpty || !resigning.isEmpty, Date() < until { try? await Task.sleep(nanoseconds: 200_000_000) }
    }

    fileprivate func backgroundEventsDone() {
        releaseWaiters()
    }

    private func releaseWaiters() {
        let w = wakeWaiters
        wakeWaiters = []
        for c in w { c.resume() }
    }

    // MARK: 启动

    /// 一启动就接上后台下载（上次没下完的接着下）
    func boot() {
        guard !started, !DemoData.enabled else { return }
        started = true
        PrecacheFiles.emptyTrash()
        PrecacheNotice.install()
        func open(_ cfg: URLSessionConfiguration, _ most: Int, _ d: PrecacheSessionDelegate) -> URLSession {
            cfg.isDiscretionary = false
            cfg.sessionSendsLaunchEvents = true
            cfg.httpMaximumConnectionsPerHost = most
            cfg.timeoutIntervalForResource = 24 * 3600
            return URLSession(configuration: cfg, delegate: d, delegateQueue: nil)
        }
        let s = open(URLSessionConfiguration.background(withIdentifier: Self.sessionID), 6, delegate)
        let h = open(URLSessionConfiguration.background(withIdentifier: Self.homeSessionID), Self.homeLanes, homeDelegate)
        (session, home) = (s, h)
        // 早先不能下载的片源（MP4、MOV）也给下载钮，点过的一直停在 0%：永远下不了，删掉（那颗钮现在也不给了）
        for it in items.values where !Self.canDownload(it.path) && it.bytes <= 0 { remove(it.id) }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in Precache.shared.topUpForBackground() }
            },
            nc.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { _ in
                Task { @MainActor in Precache.shared.playerClosed() }
            },
            nc.addObserver(forName: .cuvenPlayerPresented, object: nil, queue: .main) { _ in
                Task { @MainActor in Precache.shared.playerPresented() }
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in Precache.shared.enteredForeground() }
            },
        ]
        // 上次排给系统的还在下的：记回正在下（免得又排一遍）
        s.getAllTasks { list in
            h.getAllTasks { more in
                let found = (list + more).compactMap { t -> (String, String)? in
                    guard let p = PrecacheFiles.parse(t.taskDescription) else { return nil }
                    return (p.id, p.rel)
                }
                Task { @MainActor in Precache.shared.adopt(found) }
            }
        }
        // 标着下好的整部，对一遍文件齐不齐（在后台，只看有没有）：早先的版本连着失败三次的当成不缺，缺着几段也打了对勾；
        // 系统空间吃紧时也可能清掉一些。没齐的接着下
        let done = items.values.filter { $0.isFull && $0.phase == .done }.map(\.id)
        guard !done.isEmpty else { return }
        Task.detached(priority: .utility) {
            let short = done.filter { !PrecacheCheck.complete($0) }
            guard !short.isEmpty else { return }
            await MainActor.run { Precache.shared.reopen(short) }
        }
    }

    /// 标着下好、其实没齐的：改回去接着下
    private func reopen(_ ids: [String]) {
        for id in ids where items[id]?.phase == .done {
            Perf.log("precache: download incomplete, resuming")
            items[id]?.phase = .queued
            kick(id)
        }
        save()
    }

    private func adopt(_ found: [(String, String)]) {
        for (id, rel) in found {
            if items[id] == nil { continue }
            inflight[id, default: []].insert(rel)
        }
        // 下到一半的先接上，再按最近按的来：外接的排着队，轮不到的先不去问服务器
        for it in items.values.filter({ $0.phase == .queued || $0.phase == .downloading }).sorted(by: { ($0.bytes > 0 ? 1 : 0, $0.used) > ($1.bytes > 0 ? 1 : 0, $1.used) }) { kick(it.id) }
        // 暂停着的（自己按的暂停、「预先缓存」关着时停下的）：上次排给系统、还在下的取消
        for id in items.keys where items[id]?.phase == .paused && !(inflight[id]?.isEmpty ?? true) { cancelTasks(id) }
    }

    private func playerClosed() {
        playerUp = false
        playingID = nil
        relaying = [:]
        for id in items.keys { reconcile(id) }
        pump()
    }

    /// 播放器盖上来：后台下载让路（pump 里：别的片停下，在放的这一部只留 1–2 个）
    private func playerPresented() {
        playerUp = true
        pump()
    }

    /// 回到前台：退到后台前排给系统的那一大批（每部最多 160 个）只留离播放位置最近的几个，其余取消，照平常的节奏下
    private func enteredForeground() {
        for id in items.keys { trim(id, keep: lanes(id)) }
        pump()
    }

    // MARK: 准备：问片源、读播放列表、排好要下的文件

    private func kick(_ id: String) {
        resting[id] = nil
        if plans[id] == nil {
            guard !preparing.contains(id) else { return }
            // 外接的一次只下一部，片库的整季一集接一集：前面还有别的，先排着，轮到了再去问服务器（不一下子问几十遍）
            if waits(id) {
                if items[id]?.phase == .preparing { items[id]?.phase = .queued }
                return
            }
            preparing.insert(id)
            let bg = PrecacheAwake()
            Task { @MainActor in
                await self.prepare(id)
                self.preparing.remove(id)
                self.goOn()
                bg.end()
            }
        } else {
            reconcile(id)
            pump()
        }
    }

    /// 问好了一部，接着排。点完就锁屏的：App 已经在后台了，等睡着就没有人再排，这时一大批都排给系统
    private func goOn() {
        pump()
        if UIApplication.shared.applicationState == .background { topUpForBackground() }
    }

    /// 一次只问一部的排哪一队：外接的一队，片库的整季一队（几十集不一下子都去问签名、播放列表）。别的不排队
    private static func line(_ it: Item) -> Int? { it.isExternal ? 0 : it.batch != nil ? 1 : nil }

    /// 还没问过服务器的，前面有没有同一队的正下着、正问着
    private func waits(_ id: String) -> Bool {
        guard let mine = items[id], let line = Self.line(mine) else { return false }
        if mine.isExternal, films[id] != nil || ExternalCopy.load(in: PrecacheFiles.dir(id)) != nil { return false }
        return items.values.contains { it in
            it.id != id && Self.line(it) == line && (preparing.contains(it.id) || (it.phase == .queued || it.phase == .downloading) && plans[it.id] != nil && resting[it.id] == nil)
        }
    }

    /// 前面的下完了（歇着了、停了）：每一队排着的里最先该下的那一部去问
    private func nextInLine() {
        guard !playerUp else { return }
        let left = items.values.filter { $0.phase == .queued && plans[$0.id] == nil && resting[$0.id] == nil && !preparing.contains($0.id) }
        for line in 0...1 {
            guard let it = left.filter({ Self.line($0) == line }).max(by: { $0.used < $1.used }), !waits(it.id) else { continue }
            kick(it.id)
        }
    }

    private func prepare(_ id: String) async {
        guard let it = items[id] else { return }
        if it.isExternal { return await prepareFilm(id) }
        guard let base = await freshBase(id) else { return waitAndRetry(id) }
        // 主列表：每次都问一次（在线字幕会变）；问不到（或者回的不是主列表）就用上次存下的
        let fetched = await fetchText(ExternalDuet.asking(base.appendingPathComponent("master.m3u8"))).flatMap { PrecacheCheck.playlist($0, master: true) ? $0 : nil }
        let masterText = fetched ?? readCached(id, "master.m3u8")
        guard let masterText, let master = PrecacheHLS.master(masterText) else { return waitAndRetry(id) }
        if fetched != nil { writeCached(id, "master.m3u8", masterText) }
        if let old = items[id]?.idh, old != master.idh {
            // 文件换了 / 引擎升级了：旧的分段作废
            PrecacheFiles.trash(id)
            try? FileManager.default.createDirectory(at: PrecacheFiles.dir(id), withIntermediateDirectories: true)
            cached[id] = []
            items[id]?.bytes = 0
        }
        items[id]?.idh = master.idh
        guard let videoText = await playlist(id, base: base, rel: master.video) else { return waitAndRetry(id) }
        let video = PrecacheHLS.media(videoText, dir: PrecacheHLS.dir(of: master.video))
        var audio: PrecacheHLS.Media?
        if let a = master.audio {
            // 默认音轨另有列表的：没问到就等会儿再来（以前当成没有这条音轨，下完打了对勾，没网时放不出声音）
            guard let text = await playlist(id, base: base, rel: a) else { return waitAndRetry(id) }
            audio = PrecacheHLS.media(text, dir: PrecacheHLS.dir(of: a))
        }
        guard !video.segments.isEmpty else { return waitAndRetry(id) }
        var files: [PlanFile] = []
        if let m = video.map { files.append(PlanFile(rel: m, start: -1, end: 0, isVideo: false)) }
        if let m = audio?.map { files.append(PlanFile(rel: m, start: -1, end: 0, isVideo: false)) }
        var segs = video.segments.map { PlanFile(rel: $0.rel, start: $0.start, end: $0.start + $0.dur, isVideo: true) }
        segs += (audio?.segments ?? []).map { PlanFile(rel: $0.rel, start: $0.start, end: $0.start + $0.dur, isVideo: false) }
        segs.sort { $0.start != $1.start ? $0.start < $1.start : ($0.isVideo && !$1.isVideo) }
        files += segs
        var byRel: [String: Int] = [:]
        for (i, f) in files.enumerated() { byRel[f.rel] = i }
        let duration = video.segments.last.map { $0.start + $0.dur } ?? 0
        plans[id] = Plan(files: files, byRel: byRel, duration: duration, segmentCount: video.segments.count)
        // 本机已经有的（上次下的、播放时边看边存的）。每次都数一遍：系统为后台下载叫醒 App 时，刚下好的那几个先交回来（finished），
        // 只记着它们的话，早先下好的就又下一遍了
        var have = Set<String>()
        var bytes: Int64 = 0
        for f in files {
            let n = PrecacheFiles.size(PrecacheFiles.file(id, f.rel))
            if n > 0 {
                have.insert(f.rel)
                bytes += n
            }
        }
        cached[id] = have
        items[id]?.bytes = bytes
        if items[id]?.phase == .preparing { items[id]?.phase = .queued }
        save()
        Perf.log("precache: planned \(files.count) files, \(Int(duration)) s")
        reconcile(id)
    }

    /// 二级列表：问 Worker（像样的才存下）；问不到用上次存的
    private func playlist(_ id: String, base: URL, rel: String) async -> String? {
        if let t = await fetchText(base.appendingPathComponent(rel)), PrecacheCheck.playlist(t, master: false) {
            writeCached(id, rel, t)
            return t
        }
        return readCached(id, rel)
    }

    /// 歇一会儿再试（片源没问到、连着失败、整部的能下的都试过了还缺着几段）：20 秒起，越歇越久，最多两分钟；低数据模式一上来就歇两分钟。
    /// 整部的连着歇了很多回、一个文件都没多出来：标没下完，等人按「继续下载」。没网的、播放器开着让路的不算回数
    private func waitAndRetry(_ id: String) {
        guard let it = items[id], resting[id] == nil, Self.running(it.phase) else { return }
        items[id]?.phase = .queued
        let net = NetworkAuto.shared.currentPath
        if net?.online != false, !playerUp { fruitless[id, default: 0] += 1 }
        let n = fruitless[id] ?? 0
        if it.isFull, n >= Self.giveUpAfter { return fail(id) }
        let wait = net?.constrained == true ? Self.longestRest : min(Self.longestRest, 20 * pow(2, Double(max(0, n - 2))))
        resting[id] = Date().addingTimeInterval(wait)
        scheduleRetry()
    }

    /// 在下、排着、准备着（没停、没下完、没出错）
    private static func running(_ p: Phase) -> Bool { p == .preparing || p == .queued || p == .downloading }

    /// 下不下去了：排着的取消，标没下完（「下载未完成」「继续下载」）
    /// 那台服务器不让下载：停下，说清楚
    private func refuse(_ id: String) {
        bases[id] = nil
        items[id]?.refused = true
        fail(id)
    }

    private func fail(_ id: String) {
        guard let it = items[id], Self.running(it.phase) else { return }
        cancelTasks(id)
        items[id]?.phase = .failed
        seasonReady(it)
        Perf.log("precache: gave up")
        save()
    }

    /// 整季一起下的，最后一集也有了结果（下不了的几集不等）：发一条通知
    private func seasonReady(_ it: Item) {
        let all = items.values.filter { $0.batch != nil && $0.series == it.series }
        guard let name = it.batch, all.contains(where: \.isWhole), all.allSatisfy({ $0.isWhole || $0.phase == .failed }) else { return }
        for x in all { items[x.id]?.batch = nil }
        guard playingID != it.id else { return }
        PrecacheNotice.ready(id: it.id, title: name, whole: true, series: it.series)
        Perf.log("precache: season ready notice")
    }

    /// 从头算（人按了下载 / 继续、开始放）：连着失败的记录清掉，不用再歇
    private func again(_ id: String) {
        failures[id] = nil
        errorStreak[id] = nil
        fruitless[id] = nil
        resting[id] = nil
        held[id] = nil
        if items[id]?.refused != nil { items[id]?.refused = nil }
    }

    /// 外接服务器换了地址（ExternalStore.adopt）：从它那儿取的，再下之前重新问
    func moved(server: String) {
        for (id, it) in items where ExternalPath.server(of: it.path) == server { bases[id]?.dead = true }
    }

    /// 又下到了一个文件：服务器是好的，不用再歇（它说了等多久的照等）
    private func progressed(_ id: String, _ rel: String) {
        failures[id]?[rel] = nil
        errorStreak[id] = nil
        fruitless[id] = nil
        if !isHeld(id) { resting[id] = nil }
    }

    private func isHeld(_ id: String) -> Bool { held[id].map { $0 > Date() } ?? false }

    /// 429：至少等它说的那么久（最多一个小时），不算这一截没下成
    private func hold(_ id: String, _ wait: Double?) {
        waitAndRetry(id)
        guard let at = resting[id] else { return }
        let until = Date().addingTimeInterval(min(max(wait ?? 0, 0), 3600))
        if until > at { resting[id] = until }
        held[id] = resting[id]
    }

    /// 片源的签名地址（12 小时有效，6 小时换一次）；外接的是那份文件现在的地址
    private func freshBase(_ id: String) async -> URL? {
        if let b = bases[id], b.alive { return b.url }
        guard let it = items[id] else { return nil }
        if it.isExternal {
            // 几处同时要的只问一次
            if let t = renewing[id] { return await t.value }
            let t: Task<URL?, Never> = Task { await self.locate(id) }
            renewing[id] = t
            let url = await t.value
            renewing[id] = nil
            return url
        }
        guard let sign = try? await APIClient.shared.streamSign(path: it.path) else { return nil }
        guard let hls = sign.hls, !hls.isEmpty else {
            // 服务器答了、就是没有分段可下：再问多少遍都一样，标没下完。以前每 20 秒问一次、没有尽头，圆环一直停在 0%，
            // 整个文件的大小还一直算在「还要下的」里，别的片下载时报空间不足
            fail(id)
            return nil
        }
        guard let master = URL(string: APIClient.base + hls) else { return nil }
        let base = master.deletingLastPathComponent()
        bases[id] = Base(url: base)
        PrecacheServer.shared.setUpstream(id: id, base: base)
        return base
    }

    // MARK: 外接影片

    /// 上次的清单还在就照它接着下，不用联网（从哪儿取，排到它时再问：pump）；第一次的先问那台服务器
    private func prepareFilm(_ id: String) async {
        if films[id] == nil { films[id] = ExternalCopy.load(in: PrecacheFiles.dir(id)) }
        if let film = films[id] { plan(id, film) } else if await freshBase(id) == nil { return waitAndRetry(id) }
        reconcile(id)
    }

    /// 问那台服务器：文件还是不是原来那一份、现在从哪儿取。换过了的从头下，不把两份接在一起
    private func locate(_ id: String) async -> URL? {
        guard let it = items[id] else { return nil }
        let source: ExternalSource
        do {
            source = try await ExternalStore.shared.locate(it.path, name: it.name, was: films[id], doubt: doubtful.contains(id))
        } catch {
            // 密码不对、文件没了、没有原文件可下：再问也一样，标没下完（密码不对还一遍遍试，有的服务器会把账户锁住）
            if let e = error as? ExternalError, e.isFinal {
                Perf.log("precache: external source refused: \(e.code)")
                if e == .noDownload { refuse(id) } else { fail(id) }
            }
            return nil
        }
        guard items[id] != nil else { return nil }
        doubtful.remove(id)
        guard use(source.film, id) else { return nil }
        // 网盘直链多半半小时就作废：没到点也先换
        bases[id] = Base(url: source.url, life: source.away ? 20 * 60 : 6 * 3600, source: source)
        Task { @MainActor in await self.saveTexts(id, source) }
        return source.url
    }

    /// 照这一份下：清单存在本机，几截排好。和下到一半的不是同一份，旧的几截作废
    private func use(_ film: ExternalCopy, _ id: String) -> Bool {
        let dir = PrecacheFiles.dir(id), fm = FileManager.default
        if films[id]?.version != film.version {
            if films[id] != nil {
                Perf.log("precache: external file changed, starting over")
                cancelTasks(id)
            }
            // 清单丢了、几截还在的（系统清过缓存目录）留着接着下
            if !fm.fileExists(atPath: dir.appendingPathComponent(film.version).path) { PrecacheFiles.trash(id) }
            plans[id] = nil
            failures[id] = nil
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if films[id] != film {
            guard film.save(in: dir) else {
                checkSpace()
                return false
            }
            films[id] = film
        }
        plan(id, film)
        guard items[id]?.size != film.size else { return true }
        // 服务器的清单上没写大小、写得不准：现在才知道多大，再看一眼放不放得下
        items[id]?.size = film.size
        items[id]?.target = film.size
        if lacking(film.size, id) != nil, let p = items[id]?.phase, Self.running(p) {
            cancelTasks(id)
            items[id]?.phase = .noSpace
        }
        save()
        return items[id]?.phase != .noSpace
    }

    /// 要下的几截排好，本机已经有的数出来
    private func plan(_ id: String, _ film: ExternalCopy) {
        guard plans[id] == nil else { return }
        let dir = PrecacheFiles.dir(id)
        var files: [PlanFile] = [], byRel: [String: Int] = [:], have = Set<String>(), bytes: Int64 = 0
        for (i, p) in film.pieces.enumerated() {
            files.append(PlanFile(rel: p.rel, start: Double(i), end: Double(i + 1), isVideo: true))
            byRel[p.rel] = i
            if film.has(p, in: dir) {
                have.insert(p.rel)
                bytes += p.length
            }
        }
        plans[id] = Plan(files: files, byRel: byRel, duration: Double(files.count), segmentCount: files.count)
        cached[id] = have
        items[id]?.bytes = bytes
        if items[id]?.phase == .preparing { items[id]?.phase = .queued }
        save()
        Perf.log("precache: planned \(files.count) pieces")
    }

    /// 旁边的字幕（都很小）：在前台取，存在几截旁边。没取到的下次问地址时、下完时再取，影片照下
    private func saveTexts(_ id: String, _ source: ExternalSource) async {
        let dir = PrecacheFiles.dir(id)
        for t in source.film.subtitles {
            let url = dir.appendingPathComponent(t.file)
            guard !FileManager.default.fileExists(atPath: url.path), let d = await source.text(t.file) else { continue }
            guard items[id] != nil, films[id]?.version == source.film.version else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: url, options: .atomic)
        }
        // 整部都在了：Cuven 在线找来的中文字幕也存一份
        if let path = items[id]?.path, items[id]?.isWhole == true { await ExternalStore.shared.keepOnline(path) }
    }

    /// 一截没下成，是不是地址的事（直链过期、服务器不认、文件换了）：是就标着不灵，再下之前重新问。
    /// 回 true：不算失败——是早先那个地址排着的，或者下到过东西、用了一阵才过期
    private func lapsed(_ id: String, _ status: Int, _ from: URL?) -> Bool {
        guard [200, 206, 401, 403, 404, 410, 412, 416].contains(status) else { return false }
        if status == 412 { doubtful.insert(id) }
        guard let b = bases[id], from == nil || from == b.url else { return true }
        bases[id]?.dead = true
        // 下到过东西才不灵的：过期了，不是嫌人多。换了新地址再两截一起试
        if b.worked { single.remove(id) }
        return b.worked && Date().timeIntervalSince(b.at) > 60
    }

    /// 还有一截在下的时候，那头不让了：多半是只许一条连接。往后一截一截下，不算没下成
    private func crowded(_ id: String, _ status: Int, _ from: URL?) -> Bool {
        guard [403, 429, 503].contains(status), let b = bases[id], from == b.url, b.source?.away == true || status == 503,
              inflight[id]?.isEmpty == false else { return false }
        return single.insert(id).inserted
    }

    /// 一部同时下几个
    private func lanes(_ id: String) -> Int { items[id]?.isExternal == true ? (single.contains(id) ? 1 : Self.homeLanes) : Self.perItem }

    /// 外接的只留一部：正在下的那部先下完。不让下载的停下
    private func oneHome(_ list: [Item]) -> [Item] {
        let mine = list.filter(\.isExternal)
        guard !mine.isEmpty else { return list }
        let barred = Set(mine.filter { !ExternalStore.shared.mayDownload($0.path) }.map(\.id))
        for id in barred { refuse(id) }
        let left = mine.filter { !barred.contains($0.id) }
        let turn = left.first { $0.phase == .downloading || inflight[$0.id]?.isEmpty == false } ?? left.first
        for it in left where it.id != turn?.id {
            if inflight[it.id]?.isEmpty == false { cancelTasks(it.id) }
            if it.phase != .queued { items[it.id]?.phase = .queued }
        }
        return list.filter { !$0.isExternal || $0.id == turn?.id }
    }

    // MARK: 播放列表

    private func fetchText(_ url: URL) async -> String? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 上次存下的播放列表：不像样的（不是 #EXTM3U 开头、二级列表没有结尾）删掉不用
    private func readCached(_ id: String, _ rel: String) -> String? {
        let url = PrecacheFiles.file(id, rel)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        guard PrecacheCheck.playlist(text, master: rel == "master.m3u8") else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return text
    }

    private func writeCached(_ id: String, _ rel: String, _ text: String) {
        let url = PrecacheFiles.file(id, rel)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    // MARK: 排下载

    /// 网络好：几部一起下；网络差：一次只下一部。测速只认这条网络上、半小时内测的（换了网络、测得旧了的不算，
    /// 那时按网络类型：Wi‑Fi / 有线算好）
    private var networkGood: Bool {
        guard let now = NetworkAuto.shared.currentPath, now.online, !now.constrained else { return false }
        if let c = NetworkAuto.shared.last, c.path == now, Date().timeIntervalSince(c.at) < 30 * 60, let m = c.mbps {
            return m >= 50 && (c.rttMs ?? 0) < 250
        }
        return now.kind == .wifi || now.kind == .wired
    }

    private func pump() {
        guard started else { return }
        nextInLine()
        var active = items.values.filter { ($0.phase == .queued || $0.phase == .downloading) && plans[$0.id] != nil }
            .sorted { a, b in
                let pa = a.id == playingID ? 1 : 0, pb = b.id == playingID ? 1 : 0
                return pa != pb ? pa > pb : a.used > b.used
            }
        let good = networkGood
        if playerUp {
            // 播放器开着：别的片一律不下（网络让给播放），已经排给系统的也取消；只剩在放的这一部
            for it in active where it.id != playingID {
                if !(inflight[it.id]?.isEmpty ?? true) { cancelTasks(it.id) }
                if it.phase != .queued { items[it.id]?.phase = .queued }
            }
            active = active.filter { $0.id == playingID }
        }
        // 歇着的不占名额，别的片照下
        active = oneHome(active.filter { resting[$0.id] == nil })
        let allowed = Set((good && !playerUp ? active.prefix(Self.maxItems) : active.prefix(1)).map(\.id))
        // 一部同时下几个：平常 3 个（外接的两个）；播放器开着时在放的这一部 1 个（网络好 2 个），多排的取消
        for it in active {
            let limit = playerUp ? min(good ? 2 : 1, lanes(it.id)) : lanes(it.id)
            guard allowed.contains(it.id) else {
                if it.phase != .queued { items[it.id]?.phase = .queued }
                continue
            }
            // 签名快过期了：先换一个再排
            guard let base = bases[it.id], base.alive else {
                resign(it.id)
                continue
            }
            if playerUp { trim(it.id, keep: limit, dropBehind: true) }
            let room = limit - (inflight[it.id]?.count ?? 0)
            let next = room > 0 ? nextFiles(it.id, limit: room) : []
            if next.isEmpty && (inflight[it.id]?.isEmpty ?? true) {
                reconcile(it.id)
                // 整部的能下的都试过了、还缺着几段：歇一会儿再来一轮，名额让给后面的片
                if !playerUp, stuck(it.id) {
                    waitAndRetry(it.id)
                    return pump()
                }
                continue
            }
            if items[it.id]?.phase != .downloading { items[it.id]?.phase = .downloading }
            for rel in next { enqueue(id: it.id, base: base, rel: rel) }
        }
    }

    /// 每下完一个文件都会走到这里：同一部正在换的不再另起一次，免得一下子问好几遍签名
    private func resign(_ id: String) {
        guard resigning.insert(id).inserted else { return }
        let bg = PrecacheAwake()
        Task { @MainActor in
            let ok = await self.freshBase(id) != nil
            self.resigning.remove(id)
            if !ok { self.waitAndRetry(id) }
            self.goOn()
            bg.end()
        }
    }

    private func enqueue(id: String, base: Base, rel: String) {
        guard let session = base.source == nil ? session : home else { return }
        var req: URLRequest
        if let source = base.source {
            // 外接的：原文件里的一截
            guard let p = ExternalCopy.Piece(rel) else { return }
            req = source.request(p.from..<p.to)
        } else {
            req = URLRequest(url: base.url.appendingPathComponent(rel))
            req.timeoutInterval = 60
        }
        let task = session.downloadTask(with: req)
        task.taskDescription = PrecacheFiles.describe(id, rel)
        inflight[id, default: []].insert(rel)
        task.resume()
    }

    /// 接下来要下的：从下到的地方（往前留 8 秒）往后、还没有、没在下、代理没在转、没连着失败三次的；估算会不会超过上限。
    /// 播放器开着、放的就是这一部：只下代理正在转的那一段往后的（那一段本身代理边转边存）
    private func nextFiles(_ id: String, limit: Int) -> [String] {
        guard let plan = plans[id], let it = items[id], limit > 0 else { return [] }
        let have = cached[id] ?? [], busy = inflight[id] ?? [], bad = failures[id] ?? [:]
        let skip = (relaying[id] ?? []).union(cancelling[id] ?? [])
        let ahead = playerUp && id == playingID
        let wanted: (PlanFile) -> Bool = { f in
            !have.contains(f.rel) && !busy.contains(f.rel) && !skip.contains(f.rel) && (bad[f.rel] ?? 0) < 3
        }
        if it.isFull {
            // 整部：先从播放到的地方往后，再补前面的（播放器开着时不补前面的）；不按上限停
            let after = plan.files.filter { $0.start < 0 || (ahead ? $0.start > it.cursor : $0.end > it.cursor - 8) }
            let before: [PlanFile] = ahead ? [] : plan.files.filter { $0.start >= 0 && $0.end <= it.cursor - 8 }
            var out: [String] = []
            for f in after + before where wanted(f) {
                out.append(f.rel)
                if out.count >= limit { break }
            }
            return out
        }
        let avg = averageFileSize(id)
        var budget = it.target - it.bytes - Int64(busy.count) * avg
        var out: [String] = []
        for f in plan.files where f.start < 0 || (ahead ? f.start > it.cursor : f.end > it.cursor - 8) {
            if !wanted(f) { continue }
            if f.start >= 0 {
                guard budget > 0 else { break }
                budget -= avg
            }
            out.append(f.rel)
            if out.count >= limit { break }
        }
        return out
    }

    /// 整部的还缺着、又连着失败满三次的（nextFiles 这一轮不再排它）
    private func stuck(_ id: String) -> Bool {
        guard items[id]?.isFull == true, let plan = plans[id], let bad = failures[id] else { return false }
        let have = cached[id] ?? []
        return plan.files.contains { (bad[$0.rel] ?? 0) >= 3 && !have.contains($0.rel) }
    }

    /// 一个文件大概多大：下过的平均；还没下过就按文件大小 ÷ 分段数估
    private func averageFileSize(_ id: String) -> Int64 {
        guard let it = items[id] else { return 1 << 20 }
        let n = Int64(cached[id]?.count ?? 0)
        if n >= 3, it.bytes > 0 { return max(64 << 10, it.bytes / n) }
        let segs = Int64(max(1, plans[id]?.segmentCount ?? 1))
        return max(256 << 10, it.size / segs)
    }

    /// 退到后台前：把后面一大截先排给系统（App 睡着时系统照样全速下）
    private func topUpForBackground() {
        guard started else { return }
        // 播放器开着（画中画、暂停着锁屏）：不排那一大批，照播放时的节奏（只下在放的这一部、1–2 个）
        if playerUp { return pump() }
        // 歇着的排在后面：网络差时一次只下一部，别让下不动的那部占着
        let active = oneHome(items.values.filter { ($0.phase == .queued || $0.phase == .downloading) && plans[$0.id] != nil && !isHeld($0.id) }
            .sorted { a, b in
                let ra = resting[a.id] != nil, rb = resting[b.id] != nil
                return ra != rb ? rb : a.used > b.used
            })
        let picked = networkGood ? Array(active.prefix(Self.maxItems)) : Array(active.prefix(1))
        for it in picked {
            // 外接的地址过期了：排了也是白排，先换一个
            if it.isExternal, bases[it.id]?.alive != true {
                if resting[it.id] == nil { resign(it.id) }
                continue
            }
            guard let base = bases[it.id] else { continue }
            if let at = resting[it.id], at <= Date() { rested(it.id) }
            var room = Self.backgroundBatch - (inflight[it.id]?.count ?? 0)
            // 还没到 25%：这一批只排到 25%——系统下完一批才叫醒 App，这样「现已可供观看」的通知能按时发出去（整部的下齐了才说，照常排一大批）
            if !it.isExternal, !it.isFull, it.notified != true, it.target > 0 {
                let short = Int64(Double(it.target) * Self.readyFraction) - it.bytes
                if short > 0 {
                    let n = Int((Double(short) / Double(max(1, averageFileSize(it.id)))).rounded(.up)) + 1
                    room = min(room, max(1, n - (inflight[it.id]?.count ?? 0)))
                }
            }
            // 服务器正出错的：App 睡着时没有人叫它再试，歇着的也在这里接着试——先只排几个，不把一百多个请求一起砸过去；
            // 下到了，系统下一次叫醒 App 时再照常排一大批
            if fruitless[it.id] != nil { room = min(room, lanes(it.id)) }
            // 只许一条连接的：一截下完再排下一截
            if single.contains(it.id) { room = 1 - (inflight[it.id]?.count ?? 0) }
            var next = nextFiles(it.id, limit: room)
            let idle = inflight[it.id]?.isEmpty ?? true
            if next.isEmpty, idle, stuck(it.id) {
                // 一轮都试过了：记一回（还在歇的不重复记，系统叫得再勤也一样），失败的记录清掉再来；标了没下完的，名额让给后面的片
                waitAndRetry(it.id)
                guard let p = items[it.id]?.phase, Self.running(p) else { return topUpForBackground() }
                failures[it.id] = nil
                next = nextFiles(it.id, limit: lanes(it.id))
            }
            if next.isEmpty && idle { reconcile(it.id); continue }
            for rel in next { enqueue(id: it.id, base: base, rel: rel) }
            if items[it.id]?.phase != .downloading { items[it.id]?.phase = .downloading }
        }
    }

    /// 排给系统的太多了（退到后台前排的那一大批、播放器开着时超出 1–2 个的）：离播放位置近的（往后的在前、再按计划的先后）
    /// 只留 keep 个，其余取消。dropBehind：已经落在播放位置后面的也取消（播放器开着、跳过了头）
    private func trim(_ id: String, keep: Int, dropBehind: Bool = false) {
        guard let busy = inflight[id], !busy.isEmpty, let session else { return }
        let plan = plans[id], cursor = items[id]?.cursor ?? 0
        func rank(_ rel: String) -> (Int, Int) {
            guard let plan, let k = plan.byRel[rel] else { return (2, Int.max) }
            let f = plan.files[k]
            return (f.start < 0 || f.end > cursor - 8 ? 0 : 1, k)
        }
        let order = busy.sorted { rank($0) < rank($1) }
        var drop = Set(order.dropFirst(keep))
        if dropBehind { drop.formUnion(busy.filter { rank($0).0 != 0 }) }
        guard !drop.isEmpty else { return }
        inflight[id] = busy.subtracting(drop)
        cancelling[id, default: []].formUnion(drop)
        let names = Set(drop.map { PrecacheFiles.describe(id, $0) })
        session.getAllTasks { list in
            for t in list where names.contains(t.taskDescription ?? "") { t.cancel() }
        }
        Perf.log("precache: trimmed \(drop.count) queued files")
    }

    /// 看看这一部到没到头：存满了在放就把看过的删掉往后滚，没在放就算下完；下到片尾也算下完
    private func reconcile(_ id: String) {
        guard var it = items[id], let plan = plans[id] else { return }
        guard it.phase != .paused, it.phase != .noSpace, it.phase != .preparing else { return }
        if it.isFull {
            // 整部：每个文件都有了才算下完（不按字节数：重封装以后和原文件大小差一点）；不删看过的。
            // 缺就是缺，连着失败三次的也算（以前当成不缺：服务器出错半分钟就少几段，照样打对勾，没网时看到那里就断），歇一会儿再来一轮（pump）
            let have = cached[id] ?? []
            if plan.files.contains(where: { !have.contains($0.rel) }) {
                if it.phase == .done { it.phase = .queued }
            } else if inflight[id]?.isEmpty ?? true, it.phase != .done {
                Perf.log("precache: download done (\(it.bytes >> 20) MB)")
                it.phase = .done
                items[id] = it
                notifyIfReady(id)
                if let source = bases[id]?.source { Task { @MainActor in await self.saveTexts(id, source) } }
                return
            }
            items[id] = it
            return
        }
        if it.bytes >= it.target {
            if id == playingID {
                // 动态的窗口：删掉已经看过的（播放位置往前 30 秒以前的），腾出一成半再接着往后下
                var freed: Int64 = 0
                let goal = it.bytes - Int64(Double(it.target) * 0.85)
                for f in plan.files where f.start >= 0 && f.end < it.cursor - 30 {
                    guard freed < goal else { break }
                    guard cached[id]?.contains(f.rel) == true else { continue }
                    let url = PrecacheFiles.file(id, f.rel)
                    freed += PrecacheFiles.size(url)
                    try? FileManager.default.removeItem(at: url)
                    cached[id]?.remove(f.rel)
                }
                it.bytes = max(0, it.bytes - freed)
                if it.bytes >= it.target, inflight[id]?.isEmpty ?? true { it.phase = .done }
            } else if inflight[id]?.isEmpty ?? true {
                it.phase = .done
            }
        }
        // 从下到的地方往后都有了（下到了片尾）
        let have = cached[id] ?? []
        let remaining = plan.files.contains { ($0.start < 0 || $0.end > it.cursor - 8) && !have.contains($0.rel) && (failures[id]?[$0.rel] ?? 0) < 3 }
        if !remaining, inflight[id]?.isEmpty ?? true { it.phase = .done }
        if it.phase == .done, items[id]?.phase != .done { Perf.log("precache: done (\(it.bytes >> 20) MB)") }
        items[id] = it
    }

    // MARK: 下载的结果

    /// from：是从哪个地址下的（外接的地址会过期，要认得出是不是现在用的这个）。wait：服务器说的等多少秒再来
    fileprivate func finished(id: String, rel: String, status: Int, size: Int64, failed: Bool, cancelled: Bool, from: URL? = nil, wait: Double? = nil) {
        inflight[id]?.remove(rel)
        cancelling[id]?.remove(rel)
        guard let it = items[id] else {
            // 这一部已经删了：刚下好的也删掉
            try? FileManager.default.removeItem(at: PrecacheFiles.file(id, rel))
            return
        }
        // 外接的换过一份了，旧的那份迟到的一截：不算
        if it.isExternal, let plan = plans[id], plan.byRel[rel] == nil { return pump() }
        // 空的 200 也算失败（下次重下）。206 只有外接的一截会有
        if !failed, status == 200 || status == 206, size > 0 {
            if from == nil || from == bases[id]?.url { bases[id]?.worked = true }
            if cached[id, default: []].insert(rel).inserted {
                items[id]?.bytes += size
                notifyIfReady(id)
            }
            progressed(id, rel)
            checkSpace()
            saveSoon()
        } else if it.isExternal, !cancelled, crowded(id, status, from) {
            Perf.log("precache: one connection at a time")
        } else if it.isExternal, !cancelled, status == 429 || status == 503 && wait != nil {
            hold(id, wait)
        } else if it.isExternal, !cancelled, lapsed(id, status, from) {
            Perf.log("precache: external address expired")
        } else if !cancelled {
            if !it.isExternal {
                if status == 401 || status == 403 { bases[id] = nil }      // 签名过期：换一个
                if status == 410 { plans[id] = nil }                       // 文件换了：重读播放列表
            }
            failures[id, default: [:]][rel, default: 0] += 1
            errorStreak[id, default: 0] += 1
            // 手机满了也是一直失败（下来了存不下）：停下来说空间不足，不一遍遍重下
            checkSpace()
            // 连着失败（断网、服务器出错、文件没了）：这一部歇一会儿再试
            if (errorStreak[id] ?? 0) >= 6 { waitAndRetry(id) }
        }
        reconcile(id)
        if plans[id] == nil, resting[id] == nil { kick(id) } else { pump() }
    }

    /// 有歇着的：每 20 秒看一眼到没到点
    private func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            self.retryTask = nil
            self.wake()
        }
    }

    /// 歇够了的接着下。没网时不试（试了也白试，还费电）：只看一眼，网回来了再说
    private func wake() {
        if NetworkAuto.shared.currentPath?.online != false {
            let now = Date()
            for (id, at) in resting where at <= now {
                rested(id)
                if let p = items[id]?.phase, Self.running(p) { kick(id) }
            }
            pump()
        }
        if !resting.isEmpty { scheduleRetry() }
    }

    /// 歇够了一回。整部的这一轮都试过了：失败的记录清掉，缺的那几段再来一轮
    private func rested(_ id: String) {
        resting[id] = nil
        errorStreak[id] = nil
        if stuck(id), nextFiles(id, limit: 1).isEmpty { failures[id] = nil }
    }

    // MARK: 空间

    struct Budget {
        var target: Int64
        var needed: Int64
    }

    /// 能下多少：文件的一半，放得进手机（留出 max(5 GB, 总容量的 10%)，减去别的片还要下的）；最少要有 10 分钟或 1 GB，不然算放不下
    static func budget(fileSize: Int64, runtime: Int?, others: Int64) -> Budget {
        let half = fileSize > 0 ? fileSize / 2 : 20 << 30
        let space = freeSpace()
        let reserve = max(Int64(5) << 30, space.total / 10)
        let avail = space.free - reserve - others
        var minimum = Int64(1) << 30
        if let mbps = bitrateMbps(size: fileSize, runtime: runtime) {
            minimum = max(minimum, Int64(mbps * 1_000_000 / 8 * 600))
        }
        minimum = min(minimum, half)
        let target = min(half, avail)
        guard target >= minimum else { return Budget(target: 0, needed: minimum + reserve + others) }
        return Budget(target: target, needed: 0)
    }

    static func freeSpace() -> (free: Int64, total: Int64) {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        return (v?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v?.volumeTotalCapacity ?? 0))
    }

    /// 整部放不放得下：放不下回至少要多少可用空间（大小还不知道的先不拦）
    private func lacking(_ fileSize: Int64, _ id: String, _ space: (free: Int64, total: Int64)? = nil) -> Int64? {
        let space = space ?? Self.freeSpace()
        let need = max(0, fileSize - (items[id]?.bytes ?? 0)) + max(Int64(5) << 30, space.total / 10) + plannedRemaining(excluding: id)
        return fileSize > 0 && space.total > 0 && space.free < need ? need : nil
    }

    private func plannedRemaining(excluding id: String) -> Int64 {
        items.values.filter { $0.id != id && $0.phase != .done && $0.phase != .failed }.reduce(0) { $0 + max(0, $1.target - $1.bytes) }
    }

    /// 下的过程中：可用空间掉到留着的那一截以下就都停下（「储存空间不足」）
    private func checkSpace() {
        if let t = spaceCheckedAt, Date().timeIntervalSince(t) < 5 { return }
        spaceCheckedAt = Date()
        let space = Self.freeSpace()
        let reserve = max(Int64(5) << 30, space.total / 10)
        guard space.total > 0, space.free < reserve else { return }
        for id in items.keys where items[id]?.phase == .downloading || items[id]?.phase == .queued {
            items[id]?.phase = .noSpace
            cancelTasks(id)
        }
        Perf.log("precache: out of space")
        save()
    }

    // MARK: 删 / 存

    private func remove(_ id: String) {
        cancelTasks(id)
        items[id] = nil
        plans[id] = nil
        cached[id] = nil
        inflight[id] = nil
        again(id)
        bases[id] = nil
        films[id] = nil
        doubtful.remove(id)
        single.remove(id)
        relaying[id] = nil
        cancelling[id] = nil
        if playingID == id { playingID = nil }
        PrecacheFiles.trash(id)
        save()
    }

    private func cancelTasks(_ id: String) {
        if let busy = inflight[id], !busy.isEmpty { cancelling[id, default: []].formUnion(busy) }
        inflight[id] = []
        for s in [session, home] {
            s?.getAllTasks { list in
                for t in list where PrecacheFiles.parse(t.taskDescription)?.id == id { t.cancel() }
            }
        }
    }

    private func saveSoon() {
        guard saveTask == nil else { return }
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self.saveTask = nil
            self.save()
        }
    }

    private func save() {
        let list = Array(items.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: PrecacheFiles.root.appendingPathComponent(Self.indexName), options: .atomic)
        // 没有网时看的那几样（海报、简介、分集）跟着下载来、跟着下载走
        OfflineKit.shared.changed()
    }
}

/// 问服务器的这一会儿别睡着：向系统多要一点时间
@MainActor
private final class PrecacheAwake {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "cuven-precache") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// 后台下载的回调（系统在它自己的队列上叫）：下好的文件当场挪进缓存目录（回调一返回系统就把临时文件删了），结果交回 Precache
final class PrecacheSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    /// 任务编号 → （状态码、挪好的文件大小）：「下载完成」先到，「任务结束」后到，在后者里一起交回去
    private var results: [Int: (status: Int, size: Int64)] = [:]

    private func note(_ task: URLSessionTask, _ status: Int, _ size: Int64 = -1) {
        lock.lock()
        results[task.taskIdentifier] = (status, size)
        lock.unlock()
    }

    /// 是外接影片的哪一截；别的文件是 nil
    private static func piece(_ task: URLSessionTask) -> ExternalCopy.Piece? { PrecacheFiles.parse(task.taskDescription).flatMap { ExternalCopy.Piece($0.rel) } }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let http = downloadTask.response as? HTTPURLResponse
        var status = http?.statusCode ?? 0
        var size: Int64 = -1
        // 只收完整、像样的（空的、不是播放列表 / fMP4 的回包当失败，下次重下；本机原来那份不动）
        if let p = PrecacheFiles.parse(downloadTask.taskDescription), FileManager.default.fileExists(atPath: PrecacheFiles.dir(p.id).path) {
            let good: Bool
            if let piece = ExternalCopy.Piece(p.rel) {
                // 外接影片的一截：位置、长度、是不是同一份，照清单对。换过了的记成 412（记号对不上）
                let film = ExternalCopy.load(in: PrecacheFiles.dir(p.id))
                let v = film?.check(piece, status: status, bytes: PrecacheFiles.size(location)) { http?.value(forHTTPHeaderField: $0) } ?? .wrong
                if v == .changed { status = 412 }
                good = v == .ok
            } else {
                good = status == 200 && PrecacheCheck.file(location, rel: p.rel)
            }
            if good {
                let dest = PrecacheFiles.file(p.id, p.rel)
                try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if PrecacheFiles.promote(location, to: dest) { size = PrecacheFiles.size(dest) }
            }
        }
        note(downloadTask, status, size)
    }

    /// 服务器不认 Range、要从头给整份的：收过了头就停，不然每一截都把整部下一遍
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let p = Self.piece(downloadTask), totalBytesWritten > p.length else { return }
        note(downloadTask, (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200)
        downloadTask.cancel()
    }

    /// 证书、口令：外接服务器的规矩和 ExternalHTTP 一样
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard Self.piece(task) != nil, !space.isProxy() else { return completionHandler(.performDefaultHandling, nil) }
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            // 用户点过「信任」的自签证书
            if let trust = space.serverTrust, let mark = ExternalHTTP.mark(trust), ExternalStore.trusts(space.host, mark) {
                return completionHandler(.useCredential, URLCredential(trust: trust))
            }
            completionHandler(.performDefaultHandling, nil)
        case NSURLAuthenticationMethodClientCertificate:
            completionHandler(.performDefaultHandling, nil)
        default:
            // 401：口令已经在请求头里了。别的答法系统都先把同一个请求再发一遍，密码错一次就算两次。记下来，到此为止
            note(task, 401)
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let p = PrecacheFiles.parse(task.taskDescription) else { return }
        lock.lock()
        let r = results.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        let status = r?.status ?? (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let size = r?.size ?? -1
        // 上面自己停下的（收过了头、401）是没下成，不是取消
        let cancelled = r == nil && (error as? URLError)?.code == .cancelled
        let failed = error != nil || size < 0
        let from = task.originalRequest?.url
        let wait = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        Task { @MainActor in
            Precache.shared.finished(id: p.id, rel: p.rel, status: status, size: size, failed: failed, cancelled: cancelled, from: from, wait: wait)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in Precache.shared.backgroundEventsDone() }
    }
}

/// 代理那边（PrecacheServer 的队列上）交回来的事
enum PrecacheEvents {
    static func requested(id: String, rel: String) {
        Task { @MainActor in Precache.shared.requested(id: id, rel: rel) }
    }

    static func relayed(id: String, rel: String, size: Int64) {
        Task { @MainActor in Precache.shared.relayed(id: id, rel: rel, size: size) }
    }

    static func relayStarted(id: String, rel: String) {
        Task { @MainActor in Precache.shared.relayStarted(id: id, rel: rel) }
    }

    static func relayEnded(id: String, rel: String) {
        Task { @MainActor in Precache.shared.relayEnded(id: id, rel: rel) }
    }

    static func dropped(id: String, rel: String, size: Int64) {
        Task { @MainActor in Precache.shared.dropped(id: id, rel: rel, size: size) }
    }
}

/// 本机存的文件对不对：存之前、从本机出之前、清除缓存时都看一眼——坏的、空的不用（任何线程都能叫）
enum PrecacheCheck {
    /// 按文件名看：播放列表看开头和结尾，fMP4 看盒子排得对不对，字幕要是 WEBVTT、有字幕条，外接影片的一截看长度；别的只要不是空的
    static func file(_ url: URL, rel: String) -> Bool {
        let size = PrecacheFiles.size(url)
        guard size > 0 else { return false }
        // 外接影片的一截：该有多长写在名字里
        if let p = ExternalCopy.Piece(rel) { return size == p.length }
        if rel.hasSuffix(".m3u8") {
            guard size < 16 << 20, let d = try? Data(contentsOf: url) else { return false }
            return playlist(d, master: rel == "master.m3u8")
        }
        if rel.hasSuffix(".m4s") { return mp4(url, size: size, isInit: false) }
        if rel.hasSuffix(".mp4") { return mp4(url, size: size, isInit: true) }
        if rel.hasSuffix(".vtt") {
            // 没有字幕条的（在线字幕一时读不到时 Worker 回的空字幕）不存：存了这一段就一直没字幕
            guard size < 8 << 20, let d = try? Data(contentsOf: url) else { return false }
            let text = String(decoding: d, as: UTF8.self)
            return text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")).hasPrefix("WEBVTT") && text.contains("-->")
        }
        return true
    }

    static func playlist(_ data: Data, master: Bool) -> Bool {
        playlist(String(decoding: data, as: UTF8.self), master: master)
    }

    /// #EXTM3U 开头；主列表要有 #EXT-X-STREAM-INF，二级列表（点播）要有 #EXT-X-ENDLIST（不然是半截）
    static func playlist(_ text: String, master: Bool) -> Bool {
        let t = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard t.hasPrefix("#EXTM3U") else { return false }
        return t.contains(master ? "#EXT-X-STREAM-INF" : "#EXT-X-ENDLIST")
    }

    /// 内存里的一块 fMP4（兼容那条路的初始化分段）
    static func mp4(_ data: Data, isInit: Bool) -> Bool {
        let bytes = [UInt8](data)
        let types = boxes(size: Int64(bytes.count)) { at in
            let from = Int(at)
            return Array(bytes[from..<min(bytes.count, from + 16)])
        }
        return fits(types, isInit: isInit)
    }

    static func mp4(_ url: URL, size: Int64, isInit: Bool) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let types = boxes(size: size) { at in
            do {
                try fh.seek(toOffset: UInt64(at))
                return try fh.read(upToCount: 16).map { [UInt8]($0) }
            } catch {
                return nil
            }
        }
        return fits(types, isInit: isInit)
    }

    /// 初始化分段要有 moov；分段要有 moof 和 mdat
    private static func fits(_ types: [String]?, isInit: Bool) -> Bool {
        guard let types else { return false }
        return isInit ? types.contains("moov") : types.contains("moof") && types.contains("mdat")
    }

    /// 顶层的盒子一个接一个、正好排满整个文件（每个盒子开头 4 字节是大小：1 = 后面跟 64 位的大小，0 = 到文件尾）；
    /// 对不上（半截、不是 fMP4）是 nil。read(offset) 给那个位置起最多 16 个字节
    private static func boxes(size: Int64, read: (Int64) -> [UInt8]?) -> [String]? {
        var at: Int64 = 0
        var types: [String] = []
        while at < size {
            guard size - at >= 8, types.count < 100_000, let h = read(at), h.count >= 8 else { return nil }
            let high = Int64(h[0]) << 24 | Int64(h[1]) << 16
            var len = high | Int64(h[2]) << 8 | Int64(h[3])
            if len == 1 {
                guard h.count >= 16 else { return nil }
                var v: UInt64 = 0
                for b in h[8..<16] { v = v << 8 | UInt64(b) }
                guard v <= UInt64(Int64.max) else { return nil }
                len = Int64(v)
            } else if len == 0 {
                len = size - at
            }
            guard len >= 8, len <= size - at else { return nil }
            types.append(String(decoding: h[4..<8], as: UTF8.self))
            at += len
        }
        return types
    }

    /// 整部都在本机没有：主列表在，视频和默认音轨整条都在（只看有没有、是不是空的，不读内容）。外接影片的照它的清单看
    static func complete(_ id: String) -> Bool {
        let dir = PrecacheFiles.dir(id)
        if let film = ExternalCopy.load(in: dir) { return film.isWhole(in: dir) }
        guard let text = try? String(contentsOf: PrecacheFiles.file(id, "master.m3u8"), encoding: .utf8),
              playlist(text, master: true), let m = PrecacheHLS.master(text) else { return false }
        return whole(id, m.video) && m.audio.map { whole(id, $0) } ?? true
    }

    /// 一条轨（rel：它的二级列表）是不是整条都在本机：列表、初始化分段、每一段
    static func whole(_ id: String, _ rel: String) -> Bool {
        guard let text = try? String(contentsOf: PrecacheFiles.file(id, rel), encoding: .utf8), playlist(text, master: false) else { return false }
        let m = PrecacheHLS.media(text, dir: PrecacheHLS.dir(of: rel))
        guard !m.segments.isEmpty else { return false }
        return ([m.map].compactMap { $0 } + m.segments.map(\.rel)).allSatisfy { PrecacheFiles.size(PrecacheFiles.file(id, $0)) > 0 }
    }

    /// 清除缓存时把每一部的文件过一遍（后台线程上）：坏的、空的删掉；两分钟没动过的临时文件（.part）删掉；
    /// 有计划的再数一遍还剩哪些、多大
    static func scan(_ list: [PrecacheScan]) -> [PrecacheScan] {
        let fm = FileManager.default
        return list.map { (job: PrecacheScan) -> PrecacheScan in
            var s = job
            let dir = PrecacheFiles.dir(job.id)
            for sub in (try? fm.subpathsOfDirectory(atPath: dir.path)) ?? [] {
                let url = dir.appendingPathComponent(sub)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                if sub.hasSuffix(".part") {
                    let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    if Date().timeIntervalSince(at) > 120 { try? fm.removeItem(at: url) }
                    continue
                }
                guard !file(url, rel: sub) else { continue }
                let size = PrecacheFiles.size(url)
                try? fm.removeItem(at: url)
                s.removed.append(sub)
                s.removedBytes += size
            }
            if let rels = job.rels {
                var have = Set<String>()
                var bytes: Int64 = 0
                for rel in rels {
                    let url = PrecacheFiles.file(job.id, rel)
                    guard fm.fileExists(atPath: url.path) else { continue }
                    have.insert(rel)
                    bytes += PrecacheFiles.size(url)
                }
                s.have = have
                s.bytes = bytes
            }
            return s
        }
    }
}

/// 清除缓存时过一遍的一部（PrecacheCheck.scan）
struct PrecacheScan: Sendable {
    var id: String
    /// 计划里的文件（还没准备好的是 nil）
    var rels: [String]?
    /// 过完以后计划里还在的（rels 是 nil 时也是 nil）
    var have: Set<String>?
    var bytes: Int64 = 0
    /// 删掉的（坏的、空的）
    var removed: [String] = []
    var removedBytes: Int64 = 0
}

/// 「现已可供观看」的通知（本机通知，不经服务器）
enum PrecacheNotice {
    private static let presenter = PrecacheNoticePresenter()

    /// App 开着时也弹横幅（不设的话前台收不到）；点了哪一条也由它收下（请求添加、新片上架的一样）
    static func install() {
        UNUserNotificationCenter.current().delegate = presenter
    }

    /// 按「预先画面质量处理」时：系统还没问过就问一次（拒绝过的不再问，通知就不发）
    static func requestPermission() {
        Task {
            let center = UNUserNotificationCenter.current()
            let s = await center.notificationSettings()
            guard s.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    /// whole：整部下齐了才发的（「下载」）；series：是哪一季的一集，点了打开那一季
    static func ready(id: String, title: String, whole: Bool = false, series: String? = nil) {
        let c = UNMutableNotificationContent()
        // 标题说结果、正文说做完了什么（以前一句里混着两件事，「预先品质处理」也和按钮上的「预先画面质量处理」不是一个说法）
        c.title = L("《\(title)》现已可供观看")
        c.body = whole ? L("已下载") : L("「预先画面质量处理」已完成。")
        // 响铃、弹横幅（用户要求 2026-12-16「…那条『现已可供观看』的通知会响铃、弹横幅 维持」：先改成静默的那一版退回来了）
        c.sound = .default
        c.threadIdentifier = "precache"
        // 点了打开这一部的详情页（id 就是链接里的路径编号）
        c.userInfo = [DeepLink.noticeKey: (series.map { DeepLink.series(path: $0) } ?? DeepLink.movie(pathID: id)).absoluteString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "precache-\(id)", content: c, trigger: nil))
    }
}

final class PrecacheNoticePresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// 点了一条通知：去处写在 userInfo 里（DeepLink.noticeKey），交给界面去（AppNav.notice → RootView.openNotice）。以前只是把 App 打开
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let link = response.notification.request.content.userInfo[DeepLink.noticeKey] as? String, let url = URL(string: link) {
            Task { @MainActor in AppNav.shared.notice = url }
        }
        completionHandler()
    }
}
