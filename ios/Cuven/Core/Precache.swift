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
//   App 开着时也弹横幅；正在放这一部时不发（人已经在看）；每部只发一次。按「预先画面质量处理」时才问通知权限（系统还没问过的话）。
//   退到后台时先只把到 25% 的那一截排给系统：系统下完这一批就叫醒 App，通知按时发出去，再排后面的；
// · 详情页的「下载」（用户要求「下载指的是预先缓存 100%」）是同一套：整部从头到尾都下（不受一半的上限、不按续播位置裁掉前面），
//   不算在「最多 3 部」里、不会被挤掉，播放时也不删看过的；空间要放得下整部（文件大小 + 留着的那一截）；
// · 演示数据（UI 测试）时不下。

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
        /// 25% 的那条通知发过了
        var notified: Bool?
        /// 详情页的「下载」：整部都下（预先缓存 100%）
        var full: Bool?

        var isFull: Bool { full == true }

        var progress: Double {
            if phase == .done && isFull { return 1 }
            return target > 0 ? min(1, Double(bytes) / Double(target)) : 0
        }
        /// 到了能看的那一截（25%）
        var ready: Bool { target > 0 && Double(bytes) >= Double(target) * Precache.readyFraction }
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

    static let sessionID = "us.cuven.tv.precache"
    /// 缓存到上限的这么多就算「能看了」：发通知（用户要求 25%）
    nonisolated static let readyFraction = 0.25
    private static let indexName = "index.json"
    private static let maxItems = 3
    private static let perItem = 3
    private static let backgroundBatch = 160

    @ObservationIgnored private var plans: [String: Plan] = [:]
    @ObservationIgnored private var cached: [String: Set<String>] = [:]
    @ObservationIgnored private var inflight: [String: Set<String>] = [:]
    @ObservationIgnored private var failures: [String: [String: Int]] = [:]
    @ObservationIgnored private var bases: [String: (url: URL, at: Date)] = [:]
    @ObservationIgnored private var preparing = Set<String>()
    @ObservationIgnored private var playingID: String?
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private let delegate = PrecacheSessionDelegate()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var errorStreak = 0
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var wakeWaiters: [CheckedContinuation<Void, Never>] = []
    /// 播放器开着（.cuvenPlayerPresented 到 .cuvenPlayerClosed）：后台下载让路
    @ObservationIgnored private var playerUp = false
    /// 代理正在边转边存的（后台不再排这几个）
    @ObservationIgnored private var relaying: [String: Set<String>] = [:]
    /// 自己取消了、系统还没交回结果的（交回来之前不再排，免得同一个文件排两遍）
    @ObservationIgnored private var cancelling: [String: Set<String>] = [:]
    /// 正在重新签名的（代理那边几个请求同时撞上过期时只签一次）
    @ObservationIgnored private var renewing: [String: Task<URL?, Never>] = [:]
    /// 启动时的深查（migrateChecks）正在后台跑
    @ObservationIgnored private var migrating = false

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

    func item(path: String) -> Item? { items[PrecacheFiles.id(for: path)] }

    /// 详情页要不要把「播放」换成「预先画面质量处理」：网络速度低于 50%，或者测到的网速不够这部片的码率（留 25% 余量）。
    /// 只给 HLS 的片源（MKV：Worker 重封装成 HLS 的那种），离线、演示数据时不给
    func suggested(name: String, size: Int64?, runtime: Int?) -> Bool {
        guard !DemoData.enabled, name.lowercased().hasSuffix(".mkv") else { return false }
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
        guard !DemoData.enabled else { return .unavailable }
        boot()
        PrecacheNotice.requestPermission()
        let id = PrecacheFiles.id(for: path)
        if var it = items[id] {
            if it.phase != .downloading { it.phase = .queued }
            it.used = Date().timeIntervalSince1970
            items[id] = it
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
        markChecked([id])
        save()
        Perf.log("precache: start (target \(budget.target >> 20) MB)")
        kick(id)
        return .started
    }

    /// 详情页的「下载」：整部都下（预先缓存 100%）。已经在预先缓存的那一部，升级成整部（前面没下的也补上）
    func download(path: String, name: String, title: String, size: Int64?, runtime: Int?) -> StartResult {
        guard !DemoData.enabled else { return .unavailable }
        boot()
        PrecacheNotice.requestPermission()
        let id = PrecacheFiles.id(for: path)
        let fileSize = max(0, size ?? items[id]?.size ?? 0)
        let space = Self.freeSpace()
        let reserve = max(Int64(5) << 30, space.total / 10)
        let have = items[id]?.bytes ?? 0
        let need = max(0, fileSize - have) + reserve + plannedRemaining(excluding: id)
        if fileSize > 0, space.total > 0, space.free < need { return .noSpace(needed: need) }
        let now = Date().timeIntervalSince1970
        if var it = items[id] {
            it.full = true
            it.target = max(it.target, fileSize)
            it.start = 0
            if it.phase != .downloading { it.phase = .queued }
            it.used = now
            items[id] = it
        } else {
            items[id] = Item(id: id, path: path, name: name, size: fileSize, target: max(1, fileSize), start: 0, cursor: 0,
                             phase: .preparing, created: now, used: now, idh: nil, title: title, notified: nil, full: true)
            try? FileManager.default.createDirectory(at: PrecacheFiles.dir(id), withIntermediateDirectories: true)
            markChecked([id])
        }
        save()
        Perf.log("precache: download (\(fileSize >> 20) MB)")
        kick(id)
        return .started
    }

    func pause(path: String) {
        let id = PrecacheFiles.id(for: path)
        guard var it = items[id] else { return }
        it.phase = .paused
        items[id] = it
        cancelTasks(id)
        save()
    }

    func resume(path: String) {
        let id = PrecacheFiles.id(for: path)
        guard var it = items[id] else { return }
        it.phase = .queued
        it.used = Date().timeIntervalSince1970
        items[id] = it
        kick(id)
    }

    func delete(path: String) { remove(PrecacheFiles.id(for: path)) }

    // MARK: 给播放器用

    /// 这部片有预先缓存：返回本机代理的地址（播放器从那儿放：有的从本机出，没有的边取边存），并接着往后下；没有就是 nil
    func playbackURL(path: String, upstreamMaster: URL) async -> URL? {
        guard !DemoData.enabled else { return nil }
        let id = PrecacheFiles.id(for: path)
        guard var it = items[id] else { return nil }
        boot()
        let base = upstreamMaster.deletingLastPathComponent()
        bases[id] = (base, Date())
        PrecacheServer.shared.setUpstream(id: id, base: base)
        guard let port = await PrecacheServer.shared.start() else {
            Perf.log("precache: proxy unavailable")
            return nil
        }
        playingID = id
        it.used = Date().timeIntervalSince1970
        if it.phase == .paused || it.phase == .done || it.phase == .failed { it.phase = .queued }
        items[id] = it
        kick(id)
        return URL(string: "http://127.0.0.1:\(port)/c/\(id)/master.m3u8")
    }

    /// 代理看到播放器要了某一段（视频）：下载跟到这儿往后接着下
    fileprivate func requested(id: String, rel: String) {
        guard var it = items[id], let plan = plans[id], let k = plan.byRel[rel] else { return }
        let f = plan.files[k]
        guard f.isVideo, abs(f.start - it.cursor) > 0.5 else { return }
        it.cursor = f.start
        if it.phase == .done { it.phase = .queued }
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
        if items[id]?.phase == .done { items[id]?.phase = .queued }
        saveSoon()
        reconcile(id)
        pump()
    }

    /// 播放器发现这一截从本机放不出来（画面停住、声音照走）：这一部在 [秒 − 2, 秒 + 8] 里的分段（视频、各条音轨；不含 init、播放列表）
    /// 从本机删掉，播放器下次要的时候经代理去 Worker 重新取。时间按计划算；计划外的音轨（播放时换过、边看边存下的）按本机存着的那条音轨的列表算。
    /// 不认识这一部就什么都不做
    func invalidate(path: String, around seconds: Double) {
        let id = PrecacheFiles.id(for: path)
        guard items[id] != nil else { return }
        let lo = seconds - 2, hi = seconds + 8
        var rels = Set<String>()
        if let plan = plans[id] {
            for f in plan.files where f.start >= 0 && f.start < hi && f.end > lo && f.rel.hasSuffix(".m4s") { rels.insert(f.rel) }
        }
        let fm = FileManager.default
        var idh = items[id]?.idh
        if idh == nil, let text = readCached(id, "master.m3u8") { idh = PrecacheHLS.master(text)?.idh }
        if let idh {
            let dir = PrecacheFiles.file(id, idh)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".m3u8") {
                guard let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8),
                      PrecacheCheck.playlist(text, master: false) else { continue }
                for s in PrecacheHLS.media(text, dir: idh + "/").segments where s.start < hi && s.start + s.dur > lo {
                    if s.rel.hasSuffix(".m4s"), PrecacheFiles.safe(s.rel) { rels.insert(s.rel) }
                }
            }
        }
        var removed = 0
        var freed: Int64 = 0
        for rel in rels {
            let url = PrecacheFiles.file(id, rel)
            guard fm.fileExists(atPath: url.path) else { continue }
            let size = PrecacheFiles.size(url)
            guard (try? fm.removeItem(at: url)) != nil else { continue }
            removed += 1
            if cached[id]?.remove(rel) != nil { freed += size }
        }
        Perf.log("precache: invalidated \(removed) files around \(Int(seconds)) s")
        guard removed > 0 else { return }
        items[id]?.bytes = max(0, (items[id]?.bytes ?? 0) - freed)
        if items[id]?.phase == .done { items[id]?.phase = .queued }
        saveSoon()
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
        bases[id] = (base, Date())
        PrecacheServer.shared.setUpstream(id: id, base: base)
        Perf.log("precache: re-signed for the proxy")
        return base
    }

    /// 清除缓存（Stores.clearCaches）：本机的预先缓存过一遍——空的、坏的文件删掉（之后重新下；媒体分段深查，这次运行里查过的不再读）、
    /// 没收拾的临时文件删掉，重新算有多少；
    /// 连着失败的记录、签名地址都清掉（重新签、重新选线路）。下好的、完好的都留着
    func verify() {
        guard started else { return }
        failures = [:]
        bases = [:]
        errorStreak = 0
        cancelling = [:]
        let jobs = items.keys.map { PrecacheScan(id: $0, rels: plans[$0]?.files.map(\.rel)) }
        guard !jobs.isEmpty else { return }
        // 深查要把没查过的分段整个读一遍（可能几十 GB）：放在 GCD 上，不长时间占着 Swift 并发的线程
        DispatchQueue.global(qos: .utility).async {
            let done = PrecacheCheck.scan(jobs)
            Task { @MainActor in Precache.shared.applyScan(done) }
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
            if !s.removed.isEmpty, items[s.id]?.phase == .done { items[s.id]?.phase = .queued }
        }
        save()
        markChecked(list.map(\.id))
        Perf.log("precache: verified, \(removed) bad files removed")
        for id in items.keys where items[id]?.phase == .queued || items[id]?.phase == .downloading { kick(id) }
    }

    /// 到了 25%：发「现已可供观看」的通知（每部一次；正在放这一部时不发，只记下发过了）
    private func notifyIfReady(_ id: String) {
        guard let it = items[id], it.notified != true, it.ready else { return }
        items[id]?.notified = true
        if playingID != id {
            PrecacheNotice.ready(id: id, title: it.title ?? FileName.title(it.name))
            Perf.log("precache: ready notice")
        }
        save()
    }

    // MARK: 后台

    /// 系统为后台下载叫醒了 App（CuvenApp 的 backgroundTask）：接上会话、等它把结果交完（最多 25 秒），再排下一截
    func handleBackgroundWake() async {
        boot()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            wakeWaiters.append(c)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                self.releaseWaiters()
            }
        }
        topUpForBackground()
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
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForResource = 24 * 3600
        let s = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        session = s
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
            let found = list.compactMap { t -> (String, String)? in
                guard let p = PrecacheFiles.parse(t.taskDescription) else { return nil }
                return (p.id, p.rel)
            }
            Task { @MainActor in Precache.shared.adopt(found) }
        }
        migrateChecks()
    }

    /// 按哪一版深查过（影片编号 → PrecacheCheck.version）
    private static let checkedKey = "cuven_precache_checked"

    /// 启动时：以前存下、还没按这一版深查过的那几部，在后台一部一部过一遍（PrecacheCheck.scan）。旧版的代理同一段两路一起写过一个临时文件，
    /// 存下过中间缺一截（全是 0）、长度却对的分段——盒子排得齐，原来只看盒子的检查看不出来，播放时画面停住、声音照走。
    /// 坏的删掉（之后重新下 / 播放时经代理重新取）、重新算有多少，下好的那部少了文件就接着补；查完一部记一部（中途被挂起，下次接着查）
    /// 锁着屏（重启后还没解过锁时被后台下载叫醒）不查：数据保护挡着、读不了的文件不能当成坏的删。回到前台时再看一次（enteredForeground）
    private func migrateChecks() {
        guard !migrating, UIApplication.shared.isProtectedDataAvailable else { return }
        let done = (UserDefaults.standard.dictionary(forKey: Self.checkedKey) as? [String: Int]) ?? [:]
        let ids = items.keys.sorted().filter { (done[$0] ?? 0) < PrecacheCheck.version }
        guard !ids.isEmpty else { return }
        migrating = true
        let jobs = ids.map { PrecacheScan(id: $0, rels: nil) }
        Perf.log("precache: deep check of \(jobs.count) cached titles")
        // 一读就是几 GB：放在 GCD 的 utility 队列上（不长时间占着 Swift 并发的线程），一次一个文件（内存只有一个分片那么多）
        DispatchQueue.global(qos: .utility).async {
            for job in jobs {
                let result = PrecacheCheck.scan([job])
                Task { @MainActor in Precache.shared.applyScan(result) }
            }
            Task { @MainActor in Precache.shared.migrating = false }
        }
    }

    /// 这几部按这一版深查过了（新开的一部里只有查过才存下的文件，也算）；删掉了的那几部顺手去掉
    private func markChecked(_ ids: [String]) {
        let defaults = UserDefaults.standard
        var done = (defaults.dictionary(forKey: Self.checkedKey) as? [String: Int]) ?? [:]
        done = done.filter { items[$0.key] != nil }
        for id in ids where items[id] != nil { done[id] = PrecacheCheck.version }
        defaults.set(done, forKey: Self.checkedKey)
    }

    private func adopt(_ found: [(String, String)]) {
        for (id, rel) in found {
            if items[id] == nil { continue }
            inflight[id, default: []].insert(rel)
        }
        for id in items.keys where items[id]?.phase == .queued || items[id]?.phase == .downloading {
            kick(id)
        }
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
        for id in items.keys { trim(id, keep: Self.perItem) }
        pump()
        migrateChecks()
    }

    // MARK: 准备：问片源、读播放列表、排好要下的文件

    private func kick(_ id: String) {
        if plans[id] == nil {
            guard !preparing.contains(id) else { return }
            preparing.insert(id)
            Task { @MainActor in
                await self.prepare(id)
                self.preparing.remove(id)
                self.pump()
            }
        } else {
            reconcile(id)
            pump()
        }
    }

    private func prepare(_ id: String) async {
        guard items[id] != nil else { return }
        guard let base = await freshBase(id) else { return waitAndRetry(id) }
        // 主列表：每次都问一次（在线字幕会变）；问不到（或者回的不是主列表）就用上次存下的
        let fetched = await fetchText(base.appendingPathComponent("master.m3u8")).flatMap { PrecacheCheck.playlist($0, master: true) ? $0 : nil }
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
        if let a = master.audio, let text = await playlist(id, base: base, rel: a) {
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
        // 本机已经有的（上次下的、播放时边看边存的）
        if cached[id] == nil {
            var have = Set<String>()
            var bytes: Int64 = 0
            for f in files {
                let url = PrecacheFiles.file(id, f.rel)
                if FileManager.default.fileExists(atPath: url.path) {
                    have.insert(f.rel)
                    bytes += PrecacheFiles.size(url)
                }
            }
            cached[id] = have
            items[id]?.bytes = bytes
        }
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

    private func waitAndRetry(_ id: String) {
        guard items[id] != nil else { return }
        if items[id]?.phase == .preparing || items[id]?.phase == .downloading { items[id]?.phase = .queued }
        scheduleRetry()
    }

    /// 片源的签名地址（12 小时有效，6 小时换一次）
    private func freshBase(_ id: String) async -> URL? {
        if let b = bases[id], Date().timeIntervalSince(b.at) < 6 * 3600 { return b.url }
        guard let it = items[id], let sign = try? await APIClient.shared.streamSign(path: it.path),
              let hls = sign.hls, !hls.isEmpty, let master = URL(string: APIClient.base + hls) else { return nil }
        let base = master.deletingLastPathComponent()
        bases[id] = (base, Date())
        PrecacheServer.shared.setUpstream(id: id, base: base)
        return base
    }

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
        guard started, let session else { return }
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
        let allowed = Set((good && !playerUp ? active.prefix(Self.maxItems) : active.prefix(1)).map(\.id))
        // 一部同时下几个：平常 3 个；播放器开着时在放的这一部 1 个（网络好 2 个），多排的取消
        let limit = playerUp ? (good ? 2 : 1) : Self.perItem
        for it in active {
            guard allowed.contains(it.id) else {
                if it.phase != .queued { items[it.id]?.phase = .queued }
                continue
            }
            guard let base = bases[it.id]?.url, Date().timeIntervalSince(bases[it.id]?.at ?? .distantPast) < 6 * 3600 else {
                // 签名快过期了：先换一个再排
                Task { @MainActor in
                    if await self.freshBase(it.id) != nil { self.pump() } else { self.waitAndRetry(it.id) }
                }
                continue
            }
            if playerUp { trim(it.id, keep: limit, dropBehind: true) }
            let room = limit - (inflight[it.id]?.count ?? 0)
            let next = room > 0 ? nextFiles(it.id, limit: room) : []
            if next.isEmpty && (inflight[it.id]?.isEmpty ?? true) { reconcile(it.id); continue }
            if items[it.id]?.phase != .downloading { items[it.id]?.phase = .downloading }
            for rel in next { enqueue(session, id: it.id, base: base, rel: rel) }
        }
    }

    private func enqueue(_ session: URLSession, id: String, base: URL, rel: String) {
        var req = URLRequest(url: base.appendingPathComponent(rel))
        req.timeoutInterval = 60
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
        guard started, let session else { return }
        // 播放器开着（画中画、暂停着锁屏）：不排那一大批，照播放时的节奏（只下在放的这一部、1–2 个）
        if playerUp { return pump() }
        let active = items.values.filter { ($0.phase == .queued || $0.phase == .downloading) && plans[$0.id] != nil }
            .sorted { $0.used > $1.used }
        let picked = networkGood ? Array(active.prefix(Self.maxItems)) : Array(active.prefix(1))
        for it in picked {
            guard let base = bases[it.id]?.url else { continue }
            var room = Self.backgroundBatch - (inflight[it.id]?.count ?? 0)
            // 还没到 25%：这一批只排到 25%——系统下完一批才叫醒 App，这样「现已可供观看」的通知能按时发出去
            if it.notified != true, it.target > 0 {
                let short = Int64(Double(it.target) * Self.readyFraction) - it.bytes
                if short > 0 {
                    let n = Int((Double(short) / Double(max(1, averageFileSize(it.id)))).rounded(.up)) + 1
                    room = min(room, max(1, n - (inflight[it.id]?.count ?? 0)))
                }
            }
            for rel in nextFiles(it.id, limit: room) { enqueue(session, id: it.id, base: base, rel: rel) }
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
            // 整部：每个文件都有了才算下完（不按字节数：重封装以后和原文件大小差一点）；不删看过的
            let have = cached[id] ?? []
            let missing = plan.files.contains { !have.contains($0.rel) && (failures[id]?[$0.rel] ?? 0) < 3 }
            if !missing, inflight[id]?.isEmpty ?? true {
                if items[id]?.phase != .done { Perf.log("precache: download done (\(it.bytes >> 20) MB)") }
                it.phase = .done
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

    fileprivate func finished(id: String, rel: String, status: Int, size: Int64, failed: Bool, cancelled: Bool) {
        inflight[id]?.remove(rel)
        cancelling[id]?.remove(rel)
        guard items[id] != nil else {
            // 这一部已经删了：刚下好的也删掉
            try? FileManager.default.removeItem(at: PrecacheFiles.file(id, rel))
            return
        }
        // 空的 200 也算失败（下次重下）
        if !failed, status == 200, size > 0 {
            if cached[id, default: []].insert(rel).inserted {
                items[id]?.bytes += size
                notifyIfReady(id)
            }
            failures[id]?[rel] = nil
            errorStreak = 0
            checkSpace()
            saveSoon()
        } else if !cancelled {
            if status == 401 || status == 403 { bases[id] = nil }          // 签名过期：换一个
            if status == 410 { plans[id] = nil }                           // 文件换了：重读播放列表
            failures[id, default: [:]][rel, default: 0] += 1
            errorStreak += 1
            if errorStreak >= 6 {
                // 连着失败（断网、服务器出错）：歇 20 秒再试
                for k in items.keys where items[k]?.phase == .downloading { items[k]?.phase = .queued }
                scheduleRetry()
                return
            }
        }
        reconcile(id)
        if plans[id] == nil { kick(id) } else { pump() }
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            self.retryTask = nil
            self.errorStreak = 0
            for id in self.items.keys where self.items[id]?.phase == .queued { self.kick(id) }
            self.pump()
        }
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

    private func plannedRemaining(excluding id: String) -> Int64 {
        items.values.filter { $0.id != id && $0.phase != .done }.reduce(0) { $0 + max(0, $1.target - $1.bytes) }
    }

    /// 下的过程中：可用空间掉到留着的那一截以下就都停下（「储存空间不足」）
    private func checkSpace() {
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
        failures[id] = nil
        bases[id] = nil
        relaying[id] = nil
        cancelling[id] = nil
        if playingID == id { playingID = nil }
        PrecacheFiles.trash(id)
        save()
    }

    private func cancelTasks(_ id: String) {
        if let busy = inflight[id], !busy.isEmpty { cancelling[id, default: []].formUnion(busy) }
        inflight[id] = []
        session?.getAllTasks { list in
            for t in list where PrecacheFiles.parse(t.taskDescription)?.id == id { t.cancel() }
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
    }
}

/// 后台下载的回调（系统在它自己的队列上叫）：下好的文件当场挪进缓存目录（回调一返回系统就把临时文件删了），结果交回 Precache
final class PrecacheSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    /// 任务编号 → （状态码、挪好的文件大小）：「下载完成」先到，「任务结束」后到，在后者里一起交回去
    private var results: [Int: (status: Int, size: Int64)] = [:]

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        var size: Int64 = -1
        // 只收完整、像样的（空的、不是播放列表 / fMP4 的回包当失败，下次重下；本机原来那份不动）。
        // 媒体分段挪进去之前深查一遍（PrecacheCheck.segment：样本、时间戳、时长都对得上）
        if status == 200, let p = PrecacheFiles.parse(downloadTask.taskDescription),
           FileManager.default.fileExists(atPath: PrecacheFiles.dir(p.id).path),
           PrecacheCheck.file(location, rel: p.rel, id: p.id) {
            let dest = PrecacheFiles.file(p.id, p.rel)
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if PrecacheFiles.promote(location, to: dest) { size = PrecacheFiles.size(dest) }
        }
        lock.lock()
        results[downloadTask.taskIdentifier] = (status, size)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let p = PrecacheFiles.parse(task.taskDescription) else { return }
        lock.lock()
        let r = results.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        let status = r?.status ?? (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let size = r?.size ?? -1
        let cancelled = (error as? URLError)?.code == .cancelled
        let failed = error != nil || size < 0
        Task { @MainActor in
            Precache.shared.finished(id: p.id, rel: p.rel, status: status, size: size, failed: failed, cancelled: cancelled)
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
    /// 深查的版本：规则改了就加一（启动时把还没按这一版查过的缓存再过一遍：Precache.migrateChecks）
    static let version = 1
    /// 视频 NAL 里连着这么多个 0x00 就算坏（合规的 NAL 里连三个都不会有：防竞争字节；一截没写上的空洞全是 0）。NAL 末尾的 0 不算
    static let zeroRunLength = 8
    /// 分段比播放列表的 EXTINF 短多少秒才算少了分片（视频还要至少两帧；混着的音频也要短这么多，见 inspect 的第 8 条）
    static let durationSlack = 0.25
    private static let maxMoof: Int64 = 8 << 20
    private static let maxSample: Int64 = 64 << 20
    private static let memo = PrecacheCheckMemo()

    /// 按文件名看：播放列表看开头和结尾，媒体分段深查（segment），初始化分段看盒子排得对不对，字幕要是 WEBVTT、有字幕条；
    /// 别的只要不是空的。id：这一部的编号——媒体分段要用缓存目录里它旁边的 init 和播放列表（查编码、时长那几条），没给就只查结构
    static func file(_ url: URL, rel: String, id: String? = nil) -> Bool {
        let size = PrecacheFiles.size(url)
        guard size > 0 else { return false }
        if rel.hasSuffix(".m3u8") {
            guard size < 16 << 20, let d = try? Data(contentsOf: url) else { return false }
            return playlist(d, master: rel == "master.m3u8")
        }
        if rel.hasSuffix(".m4s") { return segment(url, rel: rel, id: id) }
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

    /// 清除缓存、启动时的深查（Precache.migrateChecks）把每一部的文件过一遍（后台线程上）：坏的、空的删掉；两分钟没动过的临时文件（.part）删掉；
    /// 有计划的再数一遍还剩哪些、多大。媒体分段深查（这次运行里查过、没动过的不再读）；查的这会儿被换成新的一份（代理刚存好）的不删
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
                // 打不开（还没解过锁时被叫醒、数据保护挡着）不等于坏了：不删
                guard let probe = try? FileHandle(forReadingFrom: url) else { continue }
                try? probe.close()
                let stamped = stamp(url)
                let good: Bool = autoreleasepool { file(url, rel: sub, id: job.id) }
                guard !good, let before = stamped, stamp(url) == before else { continue }
                try? fm.removeItem(at: url)
                s.removed.append(sub)
                s.removedBytes += before.size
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

    // MARK: 文件的戳（大小 + 修改时间）、这次运行里查好的

    struct Stamp: Equatable, Sendable {
        var size: Int64
        var mtime: Double
    }

    static func stamp(_ url: URL) -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (a[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Stamp(size: size, mtime: mtime)
    }

    private static func key(_ id: String, _ rel: String, _ s: Stamp) -> String {
        "\(id)|\(rel)|\(s.size)|\(s.mtime)"
    }

    /// 这个缓存文件出之前要不要深查（这次运行里还没查过的媒体分段）：要的话别在代理的队列上做
    static func needsDeepCheck(_ url: URL, id: String, rel: String) -> Bool {
        guard rel.hasSuffix(".m4s"), let s = stamp(url) else { return false }
        return !memo.isVerified(key(id, rel, s))
    }

    // MARK: 深查媒体分段

    /// 深查一个媒体分段（规则见 inspect）。这次运行里查过、没动过的（大小、修改时间都一样）直接算好；查好的记下来——
    /// 临时文件挪进缓存目录还是同一个戳（改名不改修改时间），代理出它的时候就不用再读一遍
    static func segment(_ url: URL, rel: String, id: String?) -> Bool {
        let before = stamp(url)
        if let id, let before, memo.isVerified(key(id, rel, before)) { return true }
        let ctx = id.map { context(id: $0, rel: rel) } ?? Context()
        let why: String? = autoreleasepool {
            inspect(url, tracks: ctx.tracks, extinf: ctx.extinf, last: ctx.last)
        }
        if let why {
            Perf.log("precache: bad segment (\(why))")
            return false
        }
        // 旁边还没有 init（只查了结构、没查 NAL / 同步字）的不记：出的时候 init 多半已经到了，再完整查一遍
        if let id, let before, ctx.tracks != nil, stamp(url) == before { memo.markVerified(key(id, rel, before)) }
        return true
    }

    /// 分段旁边存着的：init 里各条轨（nil = 没有 / 读不懂）、播放列表里这一段的时长（nil = 没有）、是不是列表的最后一段
    struct Context {
        var tracks: [UInt32: PrecacheTrack]?
        var extinf: Double?
        var last = false
    }

    /// 「<idh>/v/499.m4s」→ 列表「<idh>/v.m3u8」里「v/499.m4s」那一条；init 按列表的 EXT-X-MAP（没有就「<idh>/v.mp4」）
    static func context(id: String, rel: String) -> Context {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return Context() }
        let name = String(parts[parts.count - 1])
        let rendition = String(parts[parts.count - 2])
        let dir = parts.dropLast(2).joined(separator: "/")
        let prefix = dir.isEmpty ? "" : dir + "/"
        let list = listInfo(PrecacheFiles.file(id, prefix + rendition + ".m3u8"))
        var initRel = prefix + rendition + ".mp4"
        if let map = list?.map, PrecacheFiles.safe(prefix + map) { initRel = prefix + map }
        let uri = rendition + "/" + name
        var ctx = Context()
        ctx.tracks = initInfo(PrecacheFiles.file(id, initRel))
        ctx.extinf = list?.durations[uri]
        ctx.last = list?.last == uri
        return ctx
    }

    /// 一份二级列表里有用的：init（EXT-X-MAP 的地址）、每一段（列表里写的那一行）的时长、最后一段
    struct ListInfo: Sendable {
        var map: String?
        var durations: [String: Double]
        var last: String?
    }

    private static func listInfo(_ url: URL) -> ListInfo? {
        guard let s = stamp(url), s.size > 0, s.size < 16 << 20 else { return nil }
        let hit = memo.list(url.path, s)
        if hit.found { return hit.info }
        var info: ListInfo?
        if let text = try? String(contentsOf: url, encoding: .utf8), playlist(text, master: false) {
            let media = PrecacheHLS.media(text, dir: "")
            var durations: [String: Double] = [:]
            for seg in media.segments { durations[seg.rel] = seg.dur }
            info = ListInfo(map: media.map, durations: durations, last: media.segments.last?.rel)
        }
        memo.storeList(url.path, s, info)
        return info
    }

    private static func initInfo(_ url: URL) -> [UInt32: PrecacheTrack]? {
        guard let s = stamp(url), s.size > 0, s.size < 4 << 20 else { return nil }
        let hit = memo.tracks(url.path, s)
        if hit.found { return hit.tracks }
        var tracks: [UInt32: PrecacheTrack]?
        if let d = try? Data(contentsOf: url) { tracks = parseInit([UInt8](d)) }
        memo.storeTracks(url.path, s, tracks)
        return tracks
    }

    /// 深查（参考实现 segcheck.py，规则一模一样）。好的是 nil，坏的给原因（只有结构上的词，不含地址）：
    /// 1. 顶层的盒子正好排满整个文件，至少一个 moof、一个 mdat；不许有大小写 0（「一直到文件尾」）的顶层盒子——Worker 不写这种，
    ///    全是 0 的盒子头读出来就是它：空洞正好从一个分片开头起时，不这样就把后面整个文件当成一个盒子跳过去了；
    /// 2. 每个 moof 后面紧跟着 mdat，每个 mdat 前面是 moof；
    /// 3. 每个 traf 有 tfhd；trun 按 tfhd 的基准（base-data-offset / default-base-is-moof / 接着上一条轨）和 data_offset 指到的样本，
    ///    一个 moof 的各条轨正好排满后面那个 mdat 的负载（样本大小加起来 = 负载大小）；
    /// 4. 每条轨在文件里的 tfdt 接得上（时间刻度按 init）：哪条轨都不许往回走超过 1 秒（被 0 盖掉的 tfdt 往回 10 秒以上：Worker 从 HLS_T0 起），
    ///    视频不许往前跳超过 1 秒（音频可以：源里断档时 Worker 另起一段）；没有 init 时：不许回到这条轨在文件里第一个 tfdt 之前。
    ///    不要求分毫不差：源里音频重叠正好落在一次交付之后、Worker 估小了重排深度的 AVC，都会让 tfdt 合法地往回一点；
    /// 5. 第一个视频样本是关键帧（有样本标记时）；
    /// 6. 视频（hvc1 / hev1 / dvh1 / dvhe / avc1 / avc3 …）：每个样本里 NAL 长度一个接一个正好排满，没有长度 0 的，
    ///    forbidden_zero_bit 是 0（H.265 的 nuh_temporal_id_plus1 不是 0），NAL 里没有连着 zeroRunLength 个 0x00——
    ///    NAL 末尾的 0 不算（有的封装把 Annex B 的 trailing_zero_8bits 留在了 NAL 里，解码器不在意）；
    /// 7. E-AC-3 / AC-3：每个样本以读得懂的 0x0B77 同步帧头开头（空洞盖住样本开头就是一串 0；帧大小看不出空洞，不查：源里分帧不齐的也放过）；
    /// 8. 有 init 和播放列表时：视频比 EXTINF 短了 max(durationSlack, 两帧) 以上，并且同一段里混着的音频也短了 durationSlack 以上
    ///    （少了后面的分片两条都短）。只有视频短是好的：开放 GOP 时这一段带着自己那个关键帧的前导帧、不带下一个的（x265 开放 GOP、
    ///    8 个以上 B 帧时差 0.3 秒以上），这一段最后一帧也只按一个标称帧长算（可变帧率的静止画面在源里停得更久）。
    ///    没有混着的音频、列表最后一段（按文件总长算）、没有 init / 列表时不查。
    /// 一个文件只从头到尾读一遍：moof 整个读进来（很小），mdat 里的样本一个一个读、看完就丢
    static func inspect(_ url: URL, tracks: [UInt32: PrecacheTrack]?, extinf: Double?, last: Bool) -> String? {
        let size = PrecacheFiles.size(url)
        guard size > 0 else { return "empty" }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return "open" }
        defer { try? fh.close() }
        do {
            try walk(SegmentReader(fh, size: size), tracks: tracks, extinf: extinf, last: last)
            return nil
        } catch let bad as Bad {
            return bad.why
        } catch {
            return "read"
        }
    }

    fileprivate struct Bad: Error {
        let why: String
        init(_ why: String) { self.why = why }
    }

    private struct Box {
        var type: String
        var at: Int
        var size: Int
        var hdr: Int
        var end: Int { at + size }
    }

    private struct TrackHeader {
        var track: UInt32
        var base: UInt64?
        var fromMoof: Bool
        var duration: UInt32?
        var size: UInt32?
        var flags: UInt32?
    }

    /// 一条 trun：样本在文件里从 start 起一个接一个
    private struct Run {
        var track: UInt32
        var info: PrecacheTrack?
        var start: Int64
        var tfdt: UInt64?
        var sizes: [UInt32] = []
        var duration: UInt64 = 0
        var longest: UInt32 = 0
        var firstFlags: UInt32?
    }

    private static func walk(_ r: SegmentReader, tracks: [UInt32: PrecacheTrack]?, extinf: Double?, last: Bool) throws {
        let size = r.size
        var ends: [UInt32: UInt64] = [:]
        /// 每条轨在文件里第一个样本的解码时间
        var starts: [UInt32: UInt64] = [:]
        var videoDuration: UInt64 = 0
        var frame: UInt32 = 0
        var firstVideo = true
        var moofs = 0
        var mdats = 0
        var pending: [Run]?
        while r.pos < size {
            let at = r.pos
            guard size - at >= 8 else { throw Bad("box header") }
            var head = try r.bytes(8)
            var boxSize = Int64(be(head, 0, 4))
            let type = fourcc(head, 4)
            var hdr: Int64 = 8
            if boxSize == 1 {
                guard size - at >= 16 else { throw Bad("box header") }
                let ext = try r.bytes(8)
                head += ext
                let v = be(head, 8, 8)
                guard v <= UInt64(Int64.max) else { throw Bad("box size") }
                boxSize = Int64(v)
                hdr = 16
            } else if boxSize == 0 {
                throw Bad("box size 0")
            }
            guard boxSize >= hdr, boxSize <= size - at else { throw Bad("box size") }
            if pending != nil, type != "mdat" { throw Bad("moof without mdat") }
            if type == "moof" {
                guard boxSize <= maxMoof else { throw Bad("moof too big") }
                let rest = try r.bytes(Int(boxSize - hdr))
                let runs = try moof(head + rest, hdr: Int(hdr), at: at, tracks: tracks)
                moofs += 1
                // 解码时间接得上（按 traf / trun 的先后）
                for run in runs {
                    let video = run.info?.isVideo == true
                    let second = UInt64(run.info?.timescale ?? 0)
                    if let t = run.tfdt, let end = ends[run.track] {
                        if second > 0 {
                            if t &+ second < end { throw Bad("tfdt went backwards") }
                            if video, t > end &+ second { throw Bad("video tfdt jump") }
                        } else if let first = starts[run.track], t < first {
                            throw Bad("tfdt before the first one")
                        }
                    }
                    let base = run.tfdt ?? ends[run.track] ?? 0
                    ends[run.track] = base &+ run.duration
                    if !run.sizes.isEmpty, starts[run.track] == nil { starts[run.track] = base }
                    guard video, !run.sizes.isEmpty else { continue }
                    if firstVideo, let f = run.firstFlags, f & 0x0001_0000 != 0 { throw Bad("first video sample not sync") }
                    firstVideo = false
                    videoDuration = videoDuration &+ run.duration
                    frame = max(frame, run.longest)
                }
                pending = runs
            } else if type == "mdat" {
                guard let runs = pending else { throw Bad("mdat without moof") }
                pending = nil
                mdats += 1
                try autoreleasepool {
                    try samples(r, runs: runs, payload: at + hdr, end: at + boxSize)
                }
            } else {
                try r.skip(boxSize - hdr)
            }
        }
        if pending != nil { throw Bad("moof without mdat") }
        guard moofs > 0, mdats > 0 else { throw Bad("no moof/mdat") }
        // 少了后面的分片：视频、混着的音频都比播放列表短。要有 init（时间刻度）和列表；列表最后一段的时长按文件总长算，不查
        guard let tracks, let extinf, !last, videoDuration > 0 else { return }
        var scale: UInt32 = 0
        for k in tracks.keys.sorted() where tracks[k]?.isVideo == true {
            scale = tracks[k]?.timescale ?? 0
            break
        }
        guard scale > 0 else { return }
        let got = Double(videoDuration) / Double(scale)
        let twoFrames = 2 * Double(frame) / Double(scale)
        let slack = max(twoFrames, durationSlack) + 0.002
        guard extinf - got > slack else { return }
        // 只有视频短是好的（开放 GOP 的前导帧、可变帧率的静止画面）：同一段里混着的音频也短了才算
        for k in tracks.keys.sorted() {
            guard let info = tracks[k], !info.isVideo, info.timescale > 0, let first = starts[k], let end = ends[k] else { continue }
            let span = end > first ? end - first : 0
            let audio = Double(span) / Double(info.timescale)
            if extinf - audio > durationSlack + 0.002 { throw Bad("short by \(Int((extinf - got) * 1000)) ms") }
            return
        }
    }

    /// 一个 mdat：各条 trun 按位置排好，正好从负载开头排到结尾；视频、AC-3 的样本读出来逐个看，别的跳过
    private static func samples(_ r: SegmentReader, runs: [Run], payload: Int64, end: Int64) throws {
        var pos = payload
        let ordered = runs.filter { !$0.sizes.isEmpty }.sorted { $0.start < $1.start }
        for run in ordered {
            guard run.start == pos else { throw Bad("samples do not tile mdat") }
            let header = run.info?.nalHeader
            let ac3 = run.info?.isAC3 == true
            let lengthSize = run.info?.nal ?? 4
            for s in run.sizes {
                let n = Int64(s)
                guard n <= maxSample, n <= end - pos else { throw Bad("sample outside mdat") }
                if let header {
                    let d = try r.data(Int(n))
                    try d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                        try checkNAL(p, lengthSize: lengthSize, header: header)
                    }
                } else if ac3 {
                    let d = try r.data(Int(n))
                    try d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                        try checkAC3(p)
                    }
                } else {
                    try r.skip(n)
                }
                pos += n
            }
        }
        guard pos == end else { throw Bad("mdat payload does not match the samples") }
    }

    /// 一个 moof（b 是整个盒子）里各条 trun：样本从哪儿起、多大、多长、第一个的标记、tfdt
    private static func moof(_ b: [UInt8], hdr: Int, at moofAt: Int64, tracks: [UInt32: PrecacheTrack]?) throws -> [Run] {
        var runs: [Run] = []
        var previousEnd: Int64?
        for traf in try children(b, hdr, b.count) where traf.type == "traf" {
            var header: TrackHeader?
            var tfdt: UInt64?
            var truns: [Box] = []
            for box in try children(b, traf.at + traf.hdr, traf.end) {
                let p = box.at + box.hdr
                if box.type == "tfhd" {
                    header = try trackHeader(b, p, box.end)
                } else if box.type == "tfdt" {
                    guard box.end - p >= 8 else { throw Bad("tfdt") }
                    if b[p] == 1 {
                        guard box.end - p >= 12 else { throw Bad("tfdt") }
                        tfdt = be(b, p + 4, 8)
                    } else {
                        tfdt = be(b, p + 4, 4)
                    }
                } else if box.type == "trun" {
                    truns.append(box)
                }
            }
            guard let head = header else { throw Bad("traf without tfhd") }
            let info = tracks?[head.track]
            if tracks != nil, info == nil { throw Bad("unknown track") }
            var base: Int64 = moofAt
            if let absolute = head.base {
                guard absolute <= UInt64(Int64.max) else { throw Bad("data offset") }
                base = Int64(absolute)
            } else if !head.fromMoof, let previousEnd {
                base = previousEnd
            }
            let defaultDuration = head.duration ?? info?.trexDuration
            let defaultSize = head.size ?? info?.trexSize
            var cursor: Int64?
            for (i, box) in truns.enumerated() {
                let p = box.at + box.hdr
                guard box.end - p >= 8 else { throw Bad("trun") }
                let flags = UInt32(be(b, p, 4) & 0xFF_FFFF)
                let count = Int(be(b, p + 4, 4))
                guard count <= 1_000_000 else { throw Bad("trun size") }
                var per = 0
                if flags & 0x100 != 0 { per += 4 }
                if flags & 0x200 != 0 { per += 4 }
                if flags & 0x400 != 0 { per += 4 }
                if flags & 0x800 != 0 { per += 4 }
                var q = p + 8
                var need = q + count * per
                if flags & 1 != 0 { need += 4 }
                if flags & 4 != 0 { need += 4 }
                guard need <= box.end else { throw Bad("trun size") }
                var offset: Int64?
                if flags & 1 != 0 {
                    offset = Int64(Int32(bitPattern: UInt32(be(b, q, 4))))
                    q += 4
                }
                var firstFlags: UInt32?
                if flags & 4 != 0 {
                    firstFlags = UInt32(be(b, q, 4))
                    q += 4
                }
                var start = cursor ?? base
                if let offset { start = base &+ offset }
                guard start >= 0 else { throw Bad("data offset") }
                var run = Run(track: head.track, info: info, start: start, tfdt: i == 0 ? tfdt : nil)
                run.sizes.reserveCapacity(count)
                var total: Int64 = 0
                for j in 0..<count {
                    var duration = defaultDuration
                    var length = defaultSize
                    var sampleFlags = head.flags
                    if j == 0, let firstFlags { sampleFlags = firstFlags }
                    if flags & 0x100 != 0 {
                        duration = UInt32(be(b, q, 4))
                        q += 4
                    }
                    if flags & 0x200 != 0 {
                        length = UInt32(be(b, q, 4))
                        q += 4
                    }
                    if flags & 0x400 != 0 {
                        sampleFlags = UInt32(be(b, q, 4))
                        q += 4
                    }
                    if flags & 0x800 != 0 { q += 4 }
                    guard let d = duration, let s = length else { throw Bad("sample size unknown") }
                    if j == 0 { run.firstFlags = sampleFlags }
                    run.sizes.append(s)
                    run.duration = run.duration &+ UInt64(d)
                    run.longest = max(run.longest, d)
                    total = total &+ Int64(s)
                }
                runs.append(run)
                cursor = start &+ total
            }
            previousEnd = cursor ?? base
        }
        return runs
    }

    private static func trackHeader(_ b: [UInt8], _ p: Int, _ e: Int) throws -> TrackHeader {
        guard e - p >= 8 else { throw Bad("tfhd") }
        let flags = UInt32(be(b, p, 4) & 0xFF_FFFF)
        var need = p + 8
        if flags & 1 != 0 { need += 8 }
        if flags & 2 != 0 { need += 4 }
        if flags & 8 != 0 { need += 4 }
        if flags & 0x10 != 0 { need += 4 }
        if flags & 0x20 != 0 { need += 4 }
        guard need <= e else { throw Bad("tfhd") }
        let fromMoof = flags & 0x2_0000 != 0
        var h = TrackHeader(track: UInt32(be(b, p + 4, 4)), base: nil, fromMoof: fromMoof, duration: nil, size: nil, flags: nil)
        var q = p + 8
        if flags & 1 != 0 {
            h.base = be(b, q, 8)
            q += 8
        }
        if flags & 2 != 0 { q += 4 }
        if flags & 8 != 0 {
            h.duration = UInt32(be(b, q, 4))
            q += 4
        }
        if flags & 0x10 != 0 {
            h.size = UInt32(be(b, q, 4))
            q += 4
        }
        if flags & 0x20 != 0 { h.flags = UInt32(be(b, q, 4)) }
        return h
    }

    /// 一个视频样本：NAL 长度（lengthSize 个字节）一个接一个正好排满；header：NAL 头几个字节（H.265 两个，H.264 一个）
    private static func checkNAL(_ p: UnsafeRawBufferPointer, lengthSize: Int, header: Int) throws {
        let n = p.count
        guard n > 0 else { throw Bad("empty video sample") }
        var q = 0
        while q < n {
            guard n - q >= lengthSize else { throw Bad("NAL length cut") }
            var len = 0
            for i in 0..<lengthSize { len = len << 8 | Int(p[q + i]) }
            q += lengthSize
            guard len > 0 else { throw Bad("zero-length NAL") }
            guard len <= n - q else { throw Bad("NAL overruns sample") }
            guard len >= header else { throw Bad("NAL header") }
            guard p[q] & 0x80 == 0 else { throw Bad("forbidden_zero_bit") }
            if header == 2, p[q + 1] & 7 == 0 { throw Bad("nuh_temporal_id_plus1 0") }
            // NAL 末尾的 0 不算（封装留下的 trailing_zero_8bits）
            var tail = q + len
            while tail > q + header, p[tail - 1] == 0 { tail -= 1 }
            if zeroRun(p, from: q + header, to: tail) { throw Bad("zero run in NAL") }
            q += len
        }
    }

    /// [start, end) 里有没有连着 zeroRunLength 个 0x00：这么长的一串一定盖住一个「start + k − 1 + 若干个 k」的位置，
    /// 只看这些位置，碰上 0 再往两边量
    private static func zeroRun(_ p: UnsafeRawBufferPointer, from start: Int, to end: Int) -> Bool {
        let k = zeroRunLength
        var i = start + k - 1
        while i < end {
            if p[i] == 0 {
                var lo = i
                while lo > start, p[lo - 1] == 0 { lo -= 1 }
                var hi = i + 1
                while hi < end, p[hi] == 0, hi - lo < k { hi += 1 }
                if hi - lo >= k { return true }
            }
            i += k
        }
        return false
    }

    /// 一个 E-AC-3 / AC-3 样本：以读得懂的 0x0B77 同步帧头开头（空洞盖住样本开头就是一串 0）。帧大小、后面的附属子流不查：
    /// 空洞改不了它们，源里分帧不齐的样本照样能放
    private static func checkAC3(_ p: UnsafeRawBufferPointer) throws {
        guard p.count > 0 else { throw Bad("empty audio sample") }
        guard ac3FrameSize(p, 0) != nil else { throw Bad("AC-3 sync") }
    }

    private static let ac3Kbps = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]

    /// q 起的同步帧有多少字节（E-AC-3：frmsiz；AC-3：码率表），不是同步帧 / 帧头不对是 nil
    private static func ac3FrameSize(_ p: UnsafeRawBufferPointer, _ q: Int) -> Int? {
        guard p.count - q >= 6, p[q] == 0x0B, p[q + 1] == 0x77 else { return nil }
        let bsid = Int(p[q + 5] >> 3)
        if bsid > 10 {
            guard bsid <= 16 else { return nil }
            let frmsiz = Int(p[q + 2] & 7) << 8 | Int(p[q + 3])
            return (frmsiz + 1) * 2
        }
        let fscod = Int(p[q + 4] >> 6)
        let code = Int(p[q + 4] & 0x3F)
        guard fscod != 3, code < 38 else { return nil }
        let kbps = ac3Kbps[code >> 1]
        var words = kbps * 2
        if fscod == 2 {
            words = kbps * 3
        } else if fscod == 1 {
            words = kbps * 1000 * 1536 / 44100 / 16 + (code & 1)
        }
        return words * 2
    }

    // MARK: 初始化分段：各条轨

    /// moov 里每条轨：tkhd 的轨道号、mdhd 的时间刻度、hdlr、样本描述（hvcC / avcC 的 NAL 长度）、mvex 里 trex 的默认值。读不懂是 nil
    static func parseInit(_ b: [UInt8]) -> [UInt32: PrecacheTrack]? {
        var tracks: [UInt32: PrecacheTrack] = [:]
        var trex: [UInt32: (duration: UInt32, size: UInt32)] = [:]
        do {
            guard let moov = try children(b, 0, b.count).first(where: { $0.type == "moov" }) else { return nil }
            for box in try children(b, moov.at + moov.hdr, moov.end) {
                if box.type == "trak" {
                    if let t = try trak(b, box) { tracks[t.id] = t.track }
                } else if box.type == "mvex" {
                    for x in try children(b, box.at + box.hdr, box.end) where x.type == "trex" && x.size >= x.hdr + 24 {
                        let p = x.at + x.hdr + 4
                        trex[UInt32(be(b, p, 4))] = (UInt32(be(b, p + 8, 4)), UInt32(be(b, p + 12, 4)))
                    }
                }
            }
        } catch {
            return nil
        }
        for (id, d) in trex where tracks[id] != nil {
            tracks[id]?.trexDuration = d.duration
            tracks[id]?.trexSize = d.size
        }
        let usable = tracks.filter { $0.value.timescale > 0 }
        return usable.isEmpty ? nil : usable
    }

    private static func trak(_ b: [UInt8], _ trak: Box) throws -> (id: UInt32, track: PrecacheTrack)? {
        var trackID: UInt32?
        var t = PrecacheTrack()
        for box in try children(b, trak.at + trak.hdr, trak.end) {
            let p = box.at + box.hdr
            if box.type == "tkhd", box.size >= box.hdr + 24 {
                let at = b[p] == 1 ? p + 20 : p + 12
                trackID = UInt32(be(b, at, 4))
            } else if box.type == "mdia" {
                for m in try children(b, p, box.end) {
                    let q = m.at + m.hdr
                    if m.type == "mdhd", m.size >= m.hdr + 24 {
                        let at = b[q] == 1 ? q + 20 : q + 12
                        t.timescale = UInt32(be(b, at, 4))
                    } else if m.type == "hdlr", m.size >= m.hdr + 12 {
                        t.handler = fourcc(b, q + 8)
                    } else if m.type == "minf" {
                        for s in try children(b, q, m.end) where s.type == "stbl" {
                            for d in try children(b, s.at + s.hdr, s.end) where d.type == "stsd" && d.size >= d.hdr + 16 {
                                entry(b, d.at + d.hdr + 8, d.end, &t)
                            }
                        }
                    }
                }
            }
        }
        guard let id = trackID else { return nil }
        return (id, t)
    }

    /// 样本描述的第一项：编码（四个字母）；hvcC / avcC 的 lengthSizeMinusOne
    private static func entry(_ b: [UInt8], _ start: Int, _ end: Int, _ t: inout PrecacheTrack) {
        guard end - start >= 8 else { return }
        let size = Int(be(b, start, 4))
        guard size >= 8, size <= end - start else { return }
        t.codec = fourcc(b, start + 4)
        let skip = PrecacheTrack.visualEntries.contains(t.codec) ? 78 : 28
        guard size >= 8 + skip, let list = try? children(b, start + 8 + skip, start + size) else { return }
        for x in list {
            let p = x.at + x.hdr
            if x.type == "hvcC", x.size >= x.hdr + 22 {
                t.nal = Int(b[p + 21] & 3) + 1
            } else if x.type == "avcC", x.size >= x.hdr + 5 {
                t.nal = Int(b[p + 4] & 3) + 1
            }
        }
    }

    // MARK: 字节

    /// [start, end) 里的盒子（大小 1 = 后面跟 64 位的大小，0 = 到 end）；排不满、越界抛 Bad
    private static func children(_ b: [UInt8], _ start: Int, _ end: Int) throws -> [Box] {
        var out: [Box] = []
        var o = start
        while o < end {
            guard end - o >= 8 else { throw Bad("box header") }
            var size = Int(be(b, o, 4))
            var hdr = 8
            if size == 1 {
                guard end - o >= 16 else { throw Bad("box header") }
                let v = be(b, o + 8, 8)
                guard v <= UInt64(Int.max) else { throw Bad("box size") }
                size = Int(v)
                hdr = 16
            } else if size == 0 {
                size = end - o
            }
            guard size >= hdr, size <= end - o else { throw Bad("box size") }
            out.append(Box(type: fourcc(b, o + 4), at: o, size: size, hdr: hdr))
            o += size
        }
        return out
    }

    /// 大端无符号数（n ≤ 8 个字节）；调用前已经确认没越界
    private static func be(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in at..<(at + n) { v = v << 8 | UInt64(b[i]) }
        return v
    }

    private static func fourcc(_ b: [UInt8], _ at: Int) -> String {
        String(decoding: b[at..<(at + 4)], as: UTF8.self)
    }
}

/// 初始化分段里的一条轨（深查分段时用）
struct PrecacheTrack: Sendable, Equatable {
    var handler = ""
    var timescale: UInt32 = 0
    /// 样本描述的四个字母：hvc1、dvh1、avc1、ec-3 …
    var codec = ""
    /// NAL 长度占几个字节（hvcC / avcC 的 lengthSizeMinusOne + 1，默认 4）
    var nal = 4
    var trexDuration: UInt32?
    var trexSize: UInt32?

    /// 样本描述是视频那种（后面跟着 78 个字节的固定字段，再是 hvcC / avcC 这些子盒子）
    static let visualEntries: Set<String> = ["hvc1", "hev1", "dvh1", "dvhe", "avc1", "avc2", "avc3", "avc4", "dva1", "dvav",
                                             "av01", "vp09", "vp08", "mp4v", "encv"]

    var isVideo: Bool { handler == "vide" }

    /// 按 NAL 长度链查的视频：NAL 头的字节数（H.265 两个，H.264 一个）；别的编码 nil（不查样本）
    var nalHeader: Int? {
        guard isVideo else { return nil }
        switch codec {
        case "hvc1", "hev1", "dvh1", "dvhe": return 2
        case "avc1", "avc2", "avc3", "avc4", "dva1", "dvav": return 1
        default: return nil
        }
    }

    var isAC3: Bool { handler == "soun" && (codec == "ec-3" || codec == "ac-3") }
}

/// 深查时按顺序读一个文件（只往后读：样本读出来看，或者跳过）
private final class SegmentReader {
    private let fh: FileHandle
    let size: Int64
    private(set) var pos: Int64 = 0

    init(_ fh: FileHandle, size: Int64) {
        self.fh = fh
        self.size = size
    }

    func data(_ n: Int) throws -> Data {
        guard n >= 0, Int64(n) <= size - pos else { throw PrecacheCheck.Bad("short read") }
        var out = Data()
        while out.count < n {
            guard let chunk = try fh.read(upToCount: n - out.count), !chunk.isEmpty else { throw PrecacheCheck.Bad("short read") }
            if out.isEmpty { out = chunk } else { out.append(chunk) }
        }
        pos += Int64(n)
        return out
    }

    func bytes(_ n: Int) throws -> [UInt8] {
        let d = try data(n)
        return [UInt8](d)
    }

    func skip(_ n: Int64) throws {
        guard n >= 0, n <= size - pos else { throw PrecacheCheck.Bad("short read") }
        pos += n
        try fh.seek(toOffset: UInt64(pos))
    }
}

/// 深查用的小缓存（任何线程都能用）：init 读出来的各条轨、播放列表的时长（按路径，大小 + 修改时间对得上才用）、这次运行里查好的分段
private final class PrecacheCheckMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var inits: [String: (stamp: PrecacheCheck.Stamp, tracks: [UInt32: PrecacheTrack]?)] = [:]
    private var lists: [String: (stamp: PrecacheCheck.Stamp, info: PrecacheCheck.ListInfo?)] = [:]
    private var verified = Set<String>()

    func tracks(_ path: String, _ s: PrecacheCheck.Stamp) -> (found: Bool, tracks: [UInt32: PrecacheTrack]?) {
        lock.lock()
        defer { lock.unlock() }
        guard let e = inits[path], e.stamp == s else { return (false, nil) }
        return (true, e.tracks)
    }

    func storeTracks(_ path: String, _ s: PrecacheCheck.Stamp, _ tracks: [UInt32: PrecacheTrack]?) {
        lock.lock()
        defer { lock.unlock() }
        if inits.count >= 16 { inits = [:] }
        inits[path] = (s, tracks)
    }

    func list(_ path: String, _ s: PrecacheCheck.Stamp) -> (found: Bool, info: PrecacheCheck.ListInfo?) {
        lock.lock()
        defer { lock.unlock() }
        guard let e = lists[path], e.stamp == s else { return (false, nil) }
        return (true, e.info)
    }

    func storeList(_ path: String, _ s: PrecacheCheck.Stamp, _ info: PrecacheCheck.ListInfo?) {
        lock.lock()
        defer { lock.unlock() }
        if lists.count >= 16 { lists = [:] }
        lists[path] = (s, info)
    }

    func isVerified(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return verified.contains(key)
    }

    func markVerified(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        if verified.count >= 100_000 { verified = [] }
        verified.insert(key)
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

    /// App 开着时也弹横幅（不设的话前台收不到）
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

    static func ready(id: String, title: String) {
        let c = UNMutableNotificationContent()
        c.body = "《\(title)》现已可供观看，预先品质处理已经完成。"
        c.sound = .default
        c.threadIdentifier = "precache"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "precache-\(id)", content: c, trigger: nil))
    }
}

final class PrecacheNoticePresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
