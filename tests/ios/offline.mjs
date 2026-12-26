// 下载和没网时播放：
// 一、二 缺着几段不打对勾、服务器出错过去以后自己补上、没网 / 低数据模式 / 手机满了不空转；以前打错了对勾的打开 App 时改回去
// 三 不是 MKV 的不给下载；四 没网时音轨、字幕只列本机有的（真的开一个本机代理来问）；五 断了重新接，本机有整部的不等网
// 六 片库里换了文件，下载好的跟过去：看得到、没网放得了、删得掉
// 七 外接影片：原文件切成一截一截下，直链过期、文件换了、密码不对、服务器移除了各怎么办
// Precache.swift 里整个 Precache 类原样剪出来跑（只把系统的几样换成假的：钟、后台下载、网络、可用空间）。钟是假的：下几个小时的片子一下子跑完
export default ({ read, code, cut, ok, swift }) => {
  const pc = code('Cuven/Core/Precache.swift');

  // 剪下来的类：访问级别去掉（测试要看里面的）、单例换成能重来的、睡觉用假的钟
  const open = s => s.replace(/\b(file)?private(\(set\))? /g, '').replace(/@ObservationIgnored /g, '');
  const engine = open(cut(pc, 'final class Precache {'))
    .replace('static let shared = Precache()', 'static var shared = Precache()')
    // App 里 @Observable 把它变成算出来的属性：这里照样
    .replace('var items: [String: Item] = [:]', 'var kept: [String: Item] = [:]\n    var items: [String: Item] { get { kept } set { kept = newValue } }')
    .replace(/Task\.sleep\(nanoseconds:/g, 'Clock.sleep(nanoseconds:')
    // 都在主线程上：绕一趟别的线程，机器忙的时候 settle() 等不到它
    .replace(/Task\.detached\(priority: \.utility\)/g, 'Task').replace(/await MainActor\.run \{ (.+?) \}/g, '$1')
    .replace(cut(pc, 'static func freeSpace()').trim(), 'static func freeSpace() -> (free: Int64, total: Int64) { World.space }');
  const files = cut(pc, 'enum PrecacheFiles {').replace(cut(pc, 'static let root: URL = {'), 'static let root = World.root').replace('World.root()', 'World.root');

  // 假的那几样：钟（到点一件件做，快进）、服务器（每个文件回什么由 World.reply 说了算）、后台下载（没网时等着，不报错）
  const world = `
enum Clock {
    nonisolated(unsafe) static var now = 1_800_000_000.0
    nonisolated(unsafe) static var seq = 0
    nonisolated(unsafe) static var timers: [(at: Double, seq: Int, run: @MainActor () -> Void)] = []
    static func after(_ s: Double, _ f: @escaping @MainActor () -> Void) { seq += 1; timers.append((now + s, seq, f)) }
    @MainActor static func wait(_ s: Double) async { await withUnsafeContinuation { (c: UnsafeContinuation<Void, Never>) in after(s) { c.resume() } } }
    @MainActor static func sleep(nanoseconds n: UInt64) async throws { await wait(Double(n) / 1e9) }
    /// 让排着的活都轮到（主线程的队列里排在后面，不绕别的线程）
    @MainActor static func settle() async {
        for _ in 0..<6 { await withUnsafeContinuation { (c: UnsafeContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } } }
    }
    /// 下一个到点的。一个计时都没有时再等一小会儿：机器忙的时候，有的活还在别的线程上没轮到
    @MainActor static func next(before end: Double) async -> Int? {
        for ms in [0.02, 0.1, 0.5, 2, 5, 10] where timers.isEmpty { try? await Task.sleep(nanoseconds: UInt64(ms * 1e6)) }
        return timers.indices.min { (timers[$0].at, timers[$0].seq) < (timers[$1].at, timers[$1].seq) }.flatMap { timers[$0].at <= end ? $0 : nil }
    }
    /// 快进这么多秒；中途 until 说行了就停（回过了多少秒）
    @MainActor @discardableResult static func run(_ s: Double, until: () -> Bool = { false }) async -> Double {
        let from = now, end = now + s
        while true {
            await settle()
            World.watch()
            if until() { return now - from }
            guard let i = await next(before: end) else { now = end; return s }
            let t = timers.remove(at: i)
            now = max(now, t.at)
            t.run()
        }
    }
}
struct Date: Comparable {
    var t: Double
    init() { t = Clock.now }
    init(t: Double) { self.t = t }
    static var distantPast: Date { Date(t: 0) }
    var timeIntervalSince1970: Double { t }
    func timeIntervalSince(_ o: Date) -> Double { t - o.t }
    func timeIntervalSince(_ o: Foundation.Date) -> Double { t - o.timeIntervalSince1970 }
    func addingTimeInterval(_ s: Double) -> Date { Date(t: t + s) }
    static func < (a: Date, b: Date) -> Bool { a.t < b.t }
}
@MainActor enum World {
    nonisolated(unsafe) static var root = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-precache-\\(getpid())", isDirectory: true)
    nonisolated(unsafe) static var space: (free: Int64, total: Int64) = (900 << 30, 1000 << 30)
    static let segment: Int64 = 20 << 20
    /// 一部片：idh、多少段、默认音轨另有列表没有
    struct Film { var idh = "h1", segs = 60, audio = false }
    static var films: [String: Film] = [:]
    /// 服务器这一下回什么（编号、文件）：平常 200
    static var reply: (String, String) -> Int = { _, _ in 200 }
    static var hls: (String) -> String? = { "/hls/" + $0 + "/" }
    /// 服务器上没有了的文件（地址里的编号）
    static var gone = Set<String>()
    /// 外接影片：用户自己的服务器上现在是哪一份；问它时不给（nil 照常给）；给出去的地址，过了 linkLife 秒作废
    struct Remote { var size: Int64, etag = "a", away = false, subs: [String] = [] }
    static var remotes: [String: Remote] = [:], refuse: ExternalError?, linkLife = 1e9, links: [(path: String, at: Double)] = [], doubts = 0
    /// 整部下完、去存在线字幕的
    static var kept: [String] = []
    /// 不认 Range（从头给整份）；几台机器各给各的记号
    static var whole = false, mixed = false, barred = false
    /// 一截：那台服务器这时怎么答；收不收，照后台会话的回调那样对清单（ExternalCopy.check）
    static func piece(_ j: Job, _ id: String, _ p: ExternalCopy.Piece) -> (status: Int, size: Int64) {
        let link = links[Int(j.url.lastPathComponent)!]
        guard let r = remotes[link.path] else { return (404, -1) }
        let said = reply(id, p.rel), s = Clock.now - link.at > linkLife ? 403 : said != 200 ? said : whole ? 200 : j.range == "bytes=\\(p.from)-\\(p.to - 1)" ? 206 : 416
        let head = ["ETag": mixed ? "m\\(seen)" : r.etag, "Content-Range": "bytes \\(p.from)-\\(p.to - 1)/\\(r.size)"]
        seen += 1
        let v = ExternalCopy.load(in: PrecacheFiles.dir(id))?.check(p, status: s, bytes: whole ? r.size : p.length) { head[$0] } ?? .wrong
        return (v == .changed ? 412 : s, v == .ok ? p.length : -1)
    }
    static var seen = 0
    static func status(_ from: String, _ id: String, _ rel: String) -> Int {
        if gone.contains(from) { return 404 }
        if rel.hasSuffix("s"), let f = films[from], !rel.hasPrefix(f.idh + "/") { return 410 }
        return reply(id, rel)
    }
    static var asked: [(at: Double, id: String, rel: String)] = []
    static var signs = 0, jobs: [Job] = [], lies = 0
    static var online: Bool { get { NetworkAuto.shared.currentPath?.online != false } set {
        NetworkAuto.shared.currentPath = NetworkPath(online: newValue, kind: .wifi, expensive: false, constrained: false)
        if newValue { for j in jobs where !j.over { j.go() } }
    } }
    static func reset() {
        // 上一段删掉的片子还在后台清（PrecacheFiles.trash）：两边同时删，这边可能半路失败，索引就漏进了这一段。删到没有为止
        while FileManager.default.fileExists(atPath: root.path) { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Clock.timers = []; films = [:]; reply = { _, _ in 200 }; hls = { "/hls/" + $0 + "/" }
        asked = []; signs = 0; jobs = []; lies = 0; ticked = []; gone = []; space = (900 << 30, 1000 << 30)
        remotes = [:]; refuse = nil; linkLife = 1e9; links = []; doubts = 0; whole = false; mixed = false; barred = false; PrecacheNotice.sent = []
        UIApplication.asleep = false; UIApplication.awake = []
        online = true
        NotificationCenter.default.handlers = []; UserDefaults.standard.d = [:]; PrecacheServer.shared.upstream = [:]; PrecacheServer.shared.offline = []
        Precache.shared = Precache()
    }
    /// 关掉 App 再开（记录存着，别的从头来）
    static func relaunch() {
        Precache.shared.save()
        Clock.timers = []; jobs = []; asked = []; signs = 0
        NotificationCenter.default.handlers = []; PrecacheServer.shared.upstream = [:]; PrecacheServer.shared.offline = []
        Precache.shared = Precache()
        Precache.shared.boot()
    }
    static func text(_ id: String, _ rel: String) -> String? {
        guard let f = films[id] else { return nil }
        if rel == "master.m3u8" {
            return "#EXTM3U\\n#EXT-X-VERSION:7\\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\\"aud\\",LANGUAGE=\\"en\\",NAME=\\"English\\",DEFAULT=YES,AUTOSELECT=YES,CHANNELS=\\"6\\""
                + (f.audio ? ",URI=\\"\\(f.idh)/t0.m3u8\\"" : "") + "\\n#EXT-X-STREAM-INF:BANDWIDTH=9000000,AUDIO=\\"aud\\"\\n\\(f.idh)/v.m3u8\\n"
        }
        let k = rel.hasSuffix("/t0.m3u8") ? "t0" : "v"
        guard rel == "\\(f.idh)/\\(k).m3u8" else { return nil }
        return "#EXTM3U\\n#EXT-X-TARGETDURATION:6\\n#EXT-X-MAP:URI=\\"\\(k).mp4\\"\\n" + (0..<f.segs).map { "#EXTINF:6.000,\\n\\(k)/\\($0).m4s\\n" }.joined() + "#EXT-X-ENDLIST\\n"
    }
    /// 整部该有的文件里，本机还没有的
    static func missing(_ id: String) -> [String] {
        if Precache.shared.items[id]?.isExternal == true {
            guard let f = ExternalCopy.load(in: PrecacheFiles.dir(id)) else { return ["film.json"] }
            return f.pieces.filter { !f.has($0, in: PrecacheFiles.dir(id)) }.map(\\.rel)
        }
        guard let f = Precache.shared.items[id].flatMap({ films[PrecacheFiles.id(for: $0.path)] }) ?? films[id] else { return [] }
        return (f.audio ? ["v", "t0"] : ["v"]).flatMap { k in ["\\(f.idh)/\\(k).mp4"] + (0..<f.segs).map { "\\(f.idh)/\\(k)/\\($0).m4s" } }
            .filter { PrecacheFiles.size(PrecacheFiles.file(id, $0)) <= 0 }
    }
    @discardableResult static func put(_ id: String, _ rel: String, _ segment: Int64 = World.segment) -> Int64 {
        let url = PrecacheFiles.file(id, rel)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        if let h = FileHandle(forWritingAtPath: url.path) { try? h.truncate(atOffset: UInt64(segment)); try? h.close() }
        return segment
    }
    /// 任何时候：打了对勾就得真的齐了（刚变成下好的那一下看一眼）
    static var ticked = Set<String>()
    static func watch() {
        let done = Set(Precache.shared.items.values.filter { $0.isFull && $0.phase == .done }.map(\\.id))
        for id in done.subtracting(ticked) where !missing(id).isEmpty { lies += 1 }
        ticked = done
    }
}
final class Job: @unchecked Sendable {
    var taskDescription: String?, over = false, going = false
    /// 地址里的编号：https://测试/hls/<编号>/<文件>
    let from: String, url: URL, range: String?
    init(_ r: URLRequest) {
        url = r.url!
        range = r.value(forHTTPHeaderField: "Range")
        from = url.path.split(separator: "/").dropFirst().first.map(String.init) ?? ""
    }
    @MainActor func go() {
        guard !going, !over, World.online, let p = PrecacheFiles.parse(taskDescription) else { return }
        going = true
        Clock.after(2) {
            guard !self.over else { return }
            guard World.online else { self.going = false; return }
            self.over = true
            let one = ExternalCopy.Piece(p.rel).map { World.piece(self, p.id, $0) } ?? (World.status(self.from, p.id, p.rel), World.segment)
            let good = one.0 == 200 || one.0 == 206, fits = World.space.free > 4 << 30 && FileManager.default.fileExists(atPath: PrecacheFiles.dir(p.id).path)
            let n = good && one.1 > 0 && fits ? World.put(p.id, p.rel, one.1) : -1
            Precache.shared.finished(id: p.id, rel: p.rel, status: one.0, size: n, failed: n < 0, cancelled: false, from: self.url)
        }
    }
    func resume() { MainActor.assumeIsolated {
        let p = PrecacheFiles.parse(taskDescription)!
        World.asked.append((Clock.now, p.id, p.rel)); World.jobs.append(self); go()
    } }
    func cancel() { MainActor.assumeIsolated {
        guard !over, let p = PrecacheFiles.parse(taskDescription) else { return }
        over = true
        Clock.after(0.01) { Precache.shared.finished(id: p.id, rel: p.rel, status: 0, size: -1, failed: true, cancelled: true) }
    } }
}
class URLResponse {}
final class HTTPURLResponse: URLResponse { let statusCode: Int; init(_ s: Int) { statusCode = s } }
struct Unreachable: Error {}
final class URLSessionConfiguration {
    static func background(withIdentifier: String) -> URLSessionConfiguration { URLSessionConfiguration() }
    var isDiscretionary = true, sessionSendsLaunchEvents = false, httpMaximumConnectionsPerHost = 0, timeoutIntervalForResource = 0.0
}
final class PrecacheSessionDelegate {}
struct EpisodeFile { var path: String, name: String, ep: Int?, size: Int64? = nil, last: Int? = nil, label: String? = nil }
@MainActor final class URLSession {
    static let shared = URLSession()
    init() {}
    init(configuration: URLSessionConfiguration, delegate: PrecacheSessionDelegate, delegateQueue: OperationQueue?) {}
    func downloadTask(with r: URLRequest) -> Job { Job(r) }
    func getAllTasks(_ f: @escaping ([Job]) -> Void) { f(World.jobs.filter { !$0.over }) }
    /// 播放列表：地址是 https://测试/hls/<编号>/<文件>
    func data(for r: URLRequest) async throws -> (Data, URLResponse) {
        let p = r.url!.path.split(separator: "/", maxSplits: 2).map(String.init), rel = p[2]
        World.asked.append((Clock.now, p[1], rel))
        guard World.online else { throw Unreachable() }
        await Clock.wait(0.2)
        let s = World.status(p[1], p[1], rel)
        return (Data((s == 200 ? World.text(p[1], rel) : nil)?.utf8 ?? "".utf8), HTTPURLResponse(s))
    }
}
struct StreamSign { var hls: String? }
struct Video { var name: String, path: String, size: Int64? }
struct Series { var path: String }
${cut(code('Cuven/Core/Stores.swift'), 'enum LibMoves {')}
${cut(code('Cuven/Core/Stores.swift'), 'struct LibraryNow {')}
@MainActor final class APIClient {
    static let shared = APIClient()
    static let base = "https://example.com"
    func streamSign(path: String) async throws -> StreamSign {
        World.signs += 1
        guard World.online else { throw Unreachable() }
        await Clock.wait(0.2)
        return StreamSign(hls: World.hls(PrecacheFiles.id(for: path)).map { $0 + "master.m3u8" })
    }
}
struct NetworkPath: Equatable { enum Kind { case wifi, wired, cellular, other }; var online: Bool, kind: Kind, expensive: Bool, constrained: Bool }
struct NetworkCheck { var path: NetworkPath, at: Date, mbps: Double?, rttMs: Double? }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var currentPath: NetworkPath?, last: NetworkCheck?, justChanged = false }
enum NetworkSpeed { static let current = 100 }
enum DemoData { static let enabled = false }
enum AutoDownload { static var enabled: Bool { UserDefaults.standard.object(forKey: "auto") as? Bool ?? true } }
enum Perf { static func log(_ s: String) {} }
@MainActor final class OfflineKit { static let shared = OfflineKit(); func changed() {} }
enum FileName { static func title(_ s: String) -> String { s } }
enum PrecacheNotice {
    nonisolated(unsafe) static var sent: [String] = []
    static func requestPermission() {}; static func install() {}
    static func ready(id: String, title: String, whole: Bool, series: String?) { sent.append((whole ? "整部 " : "") + title + (series.map { " " + $0 } ?? "")) }
}
/// 问用户自己的服务器要地址（真的那一套在 tests/external 里查）
struct ExternalSource {
    var film: ExternalCopy, url: URL, away: Bool
    func request(_ r: Range<Int64>) -> URLRequest {
        var q = URLRequest(url: url)
        q.setValue("Basic secret", forHTTPHeaderField: "Authorization")
        q.setValue("bytes=\\(r.lowerBound)-\\(r.upperBound - 1)", forHTTPHeaderField: "Range")
        return q
    }
    @MainActor func text(_ file: String) async -> Data? { await Clock.wait(0.1); return World.online ? Data(file.utf8) : nil }
}
@MainActor final class ExternalStore {
    static let shared = ExternalStore()
    func hasOriginal(_ path: String) -> Bool { !path.hasSuffix("/光盘") && mayDownload(path) }
    /// 管理员后来不让下载了
    func mayDownload(_ path: String) -> Bool { !World.barred }
    func isInFolder(_ path: String) -> Bool { path.hasPrefix("ext:disk/") }
    /// 整部下完了：在线字幕也存一份（tests/external 里查）
    func keepOnline(_ path: String) async { World.kept.append(path) }
    func locate(_ path: String, name: String, was: ExternalCopy?, doubt: Bool) async throws -> ExternalSource {
        World.signs += 1
        if doubt { World.doubts += 1 }
        guard World.online else { throw ExternalError.unreachable }
        await Clock.wait(0.2)
        if let e = World.refuse { throw e }
        guard let r = World.remotes[path] else { throw ExternalError.notFound }
        var film = ExternalCopy(size: r.size, etag: r.etag, container: "mkv")
        if let was, was.size == r.size, was.same(etag: r.etag, modified: nil) { film = was; if doubt { film.etag = nil } }
        film.subtitles = r.subs.map { .init(file: "subs/" + $0, ext: "srt") }
        World.links.append((path, Clock.now))
        return ExternalSource(film: film, url: URL(string: "https://nas.example/f/\\(World.links.count - 1)")!, away: r.away)
    }
}
@MainActor final class PrecacheServer {
    static let shared = PrecacheServer()
    var upstream: [String: URL] = [:], offline = Set<String>()
    func setUpstream(id: String, base: URL) { upstream[id] = base }
    func setOffline(id: String, _ on: Bool) { if on { offline.insert(id) } else { offline.remove(id) } }
    func start() async -> UInt16? { 8123 }
}
final class UserDefaults {
    nonisolated(unsafe) static let standard = UserDefaults()
    var d: [String: Any] = [:]
    func object(forKey k: String) -> Any? { d[k] }
    func stringArray(forKey k: String) -> [String]? { d[k] as? [String] }
    func set(_ v: Any?, forKey k: String) { d[k] = v }
}
final class NotificationCenter {
    struct Name: Hashable { let n: String; static let cuvenPlayerClosed = Name(n: "closed"), cuvenPlayerPresented = Name(n: "presented") }
    nonisolated(unsafe) static let \`default\` = NotificationCenter()
    var handlers: [(Name, (Int) -> Void)] = []
    func addObserver(forName n: Name?, object: Any?, queue: OperationQueue?, using f: @escaping (Int) -> Void) -> NSObjectProtocol { handlers.append((n!, f)); return NSObject() }
    func post(_ n: Name) { for h in handlers where h.0 == n { h.1(0) } }
}
struct UIBackgroundTaskIdentifier: Equatable { var n = 0; static let invalid = UIBackgroundTaskIdentifier() }
/// asleep：App 在后台；awake：向系统多要的时间还没还的有几份
@MainActor final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    static var asleep = false, awake = Set<Int>(), last = 0
    var applicationState: State { Self.asleep ? .background : .active }
    func beginBackgroundTask(withName: String?, expirationHandler: (@MainActor @Sendable () -> Void)? = nil) -> UIBackgroundTaskIdentifier { Self.last += 1; Self.awake.insert(Self.last); return .init(n: Self.last) }
    func endBackgroundTask(_ i: UIBackgroundTaskIdentifier) { Self.awake.remove(i.n) }
    nonisolated static let didEnterBackgroundNotification = NotificationCenter.Name(n: "bg"), willEnterForegroundNotification = NotificationCenter.Name(n: "fg")
}
enum ExternalDuet {
${cut(code('Cuven/External/ExternalDuet.swift'), 'static func asking(')}
}
${files}
${cut(pc, 'enum PrecacheHLS {')}
${cut(pc, 'enum PrecacheCheck {')}
${cut(pc, 'struct PrecacheScan')}
@MainActor ${open(cut(pc, 'final class PrecacheAwake {'))}
${cut(code('Cuven/Core/FileName.swift'), 'enum AutoTag {')}
@MainActor ${engine.trim()}
/// 片库里有这么一部，点「下载」
@MainActor static func download(_ name: String, segs: Int = 60, audio: Bool = false) -> String {
    let path = "/" + name + ".mkv", id = PrecacheFiles.id(for: path)
    World.films[id] = World.films[id] ?? World.Film(segs: segs, audio: audio)
    let r = Precache.shared.download(path: path, name: name + ".mkv", title: name, size: Int64(segs) * World.segment, runtime: 120)
    ok(r == .started, name + "：开始下")
    return id
}
@MainActor static func phase(_ id: String) -> Precache.Phase? { Precache.shared.items[id]?.phase }
@MainActor static func state(_ id: String) -> String {
    let p = Precache.shared
    return "\\(phase(id).map { "\\($0)" } ?? "没有")，缺 \\(World.missing(id).count) 段，在下 \\(p.inflight[id]?.count ?? 0)，歇到 \\(p.resting[id].map { $0.t - Clock.now } ?? 0)，歇过 \\(p.fruitless[id] ?? 0) 回，计时 \\(Clock.timers.count) \\(p.retryTask != nil) 计划 \\(p.plans[id] != nil) 准备 \\(p.preparing.contains(id)) 签 \\(p.bases[id] != nil) 换签 \\(p.resigning)"
}
@MainActor static func asked(_ id: String) -> Int { World.asked.filter { $0.id == id && $0.rel.hasSuffix("s") }.count }
`;

  // ── 一、整部下载：缺着就不打对勾，服务器好了自己补齐 ──
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    World.reset()
    var a = download("好好的")
    await Clock.run(600, until: { phase(a) == .done })
    ok(phase(a) == .done && World.missing(a).isEmpty && Precache.shared.items[a]!.progress == 1, "服务器好好的：下完、齐了、100%")

    for (down, segs) in [(30.0, 60), (120, 200), (900, 200)] {
        World.reset()
        a = download("出错", segs: segs)
        let t = Clock.now
        World.reply = { _, _ in Clock.now > t + 20 && Clock.now < t + 20 + down ? 503 : 200 }
        await Clock.run(7200, until: { phase(a) == .done || phase(a) == .failed })
        ok(phase(a) == .done && World.missing(a).isEmpty && World.lies == 0, "下到一半服务器出错 \\(Int(down)) 秒：过去以后自己补齐，没齐时不打对勾（\\(phase(a)!)，缺 \\(World.missing(a).count) 段）")
    }

    World.reset()
    var seed: UInt64 = 7
    World.reply = { _, rel in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (seed >> 33) % 100 < 20 ? 500 : 200 }
    a = download("时好时坏", segs: 300)
    await Clock.run(7200, until: { phase(a) == .done || phase(a) == .failed })
    ok(phase(a) == .done && World.missing(a).isEmpty && World.lies == 0, "随机两成失败：照样下齐（\\(phase(a)!)，缺 \\(World.missing(a).count) 段）")

    // 「下载」的下齐了才说可供观看；只是预先缓存的照旧 25% 就说
    World.reset()
    a = download("带走看", segs: 200)
    await Clock.run(900, until: { Precache.shared.items[a]!.bytes > 150 * World.segment })
    ok(PrecacheNotice.sent.isEmpty && !Precache.shared.items[a]!.ready, "整部下到四分之三：还不说可供观看（\\(PrecacheNotice.sent)）")
    await Clock.run(900, until: { phase(a) == .done })
    ok(PrecacheNotice.sent == ["整部 带走看"], "下齐了说一次，写的是已下载（\\(PrecacheNotice.sent)）")
    // 早先的版本下好的、没记过说没说的：核对文件时不补发；少了一段重新补上的也不再说
    Precache.shared.items[a]!.notified = nil
    World.relaunch(); await Clock.run(60)
    ok(phase(a) == .done && PrecacheNotice.sent.count == 1, "重开 App 核对过还是齐的：不补发")
    Precache.shared.items[a]!.notified = true
    try? FileManager.default.removeItem(at: PrecacheFiles.file(a, "h1/v/9.m4s"))
    World.relaunch()
    await Clock.run(600, until: { phase(a) == .done && World.missing(a).isEmpty })
    ok(World.missing(a).isEmpty && PrecacheNotice.sent.count == 1, "少了一段补齐：不再说一遍（\\(PrecacheNotice.sent)）")
    World.reset()
    let soft = PrecacheFiles.id(for: "/先看.mkv")
    World.films[soft] = World.Film(segs: 200)
    ok(Precache.shared.start(path: "/先看.mkv", name: "先看.mkv", title: "先看", size: 200 * World.segment, runtime: 120, resume: nil) == .started, "预先缓存：开始")
    NotificationCenter.default.post(UIApplication.didEnterBackgroundNotification)
    await Clock.run(600, until: { !PrecacheNotice.sent.isEmpty })
    ok(PrecacheNotice.sent == ["先看"] && phase(soft) != .done, "预先缓存的照旧四分之一就说（\\(PrecacheNotice.sent)）")
    a = download("先看", segs: 200)
    await Clock.run(1800, until: { phase(a) == .done })
    ok(PrecacheNotice.sent == ["先看", "整部 先看"], "后来按了「下载」：下齐了再说一次（\\(PrecacheNotice.sent)）")
    // 退到后台：整部的照常排一大批，不只排到四分之一
    World.reset()
    a = download("锁屏", segs: 400)
    await Clock.run(10)
    let few = asked(a)
    NotificationCenter.default.post(UIApplication.didEnterBackgroundNotification)
    await Clock.settle()
    ok(asked(a) - few > 150, "退到后台：整部的排满一大批（\\(asked(a) - few)）")

    // 下到一半文件没了（被删、挪走）：不当成下完，也不一直问下去
    World.reset()
    a = download("没了", segs: 600)
    await Clock.run(200)
    let had = asked(a), from = Clock.now
    World.reply = { _, _ in 404 }
    let gave = await Clock.run(5 * 3600, until: { phase(a) == .failed || phase(a) == .done })
    ok(phase(a) == .failed && World.lies == 0 && Precache.shared.items[a]!.progress < 1, "文件没了：标没下完，不打对勾（\\(phase(a)!)）")
    ok(gave > 15 * 60 && gave < 3600 && asked(a) - had < 200, "文件没了：试了 \\(Int(gave / 60)) 分钟、\\(asked(a) - had) 次才算")
    let quiet = World.asked.count + World.signs
    await Clock.run(2 * 3600)
    ok(World.asked.count + World.signs == quiet, "标了没下完：不再自己去问")
    World.reply = { _, _ in 200 }
    Precache.shared.resume(path: "/没了.mkv")
    await Clock.run(3600, until: { phase(a) == .done })
    ok(phase(a) == .done && World.missing(a).isEmpty && Clock.now > from, "按「继续下载」：从头算，补齐")

    // 没网：不去问，也不算回数；网回来接着下
    for broken in [false, true] {
        World.reset()
        a = download("没网", segs: 200)
        await Clock.run(60)
        if broken { World.reply = { _, _ in 503 }; await Clock.run(120); World.reply = { _, _ in 200 } }
        World.online = false
        await Clock.run(5)
        let n = World.asked.count + World.signs
        await Clock.run(2 * 3600)
        ok(World.asked.count + World.signs - n <= 3 && phase(a) != .failed && phase(a) != .done, "没网几个小时：不去问、不标没下完\\(broken ? "（断网前服务器正出错）" : "")：\\(World.asked.count + World.signs - n) 次")
        World.online = true
        await Clock.run(3600, until: { phase(a) == .done })
        ok(phase(a) == .done && World.missing(a).isEmpty, "网回来：接着下完（\\(state(a))）")
    }

    // 没网时打开 App、点「下载」：等着，不反复去问，也不标没下完
    World.reset()
    a = download("上次没下完", segs: 200)
    await Clock.run(60)
    World.relaunch()
    World.online = false
    let c = download("没网时点的")
    await Clock.run(2 * 3600)
    ok(World.asked.count + World.signs <= 4, "没网时打开 App：不反复去问（\\(World.asked.count + World.signs) 次）")
    ok(phase(a) == .queued && phase(c) == .queued, "没网时打开 App：不标没下完（\\(phase(a)!)、\\(phase(c)!)）")
    World.online = true
    await Clock.run(1800, until: { phase(a) == .done && phase(c) == .done })
    ok(phase(a) == .done && phase(c) == .done && World.missing(a).isEmpty && World.missing(c).isEmpty, "网回来：两部都接着下完")

    // 低数据模式：歇得久
    World.reset()
    NetworkAuto.shared.currentPath = NetworkPath(online: true, kind: .cellular, expensive: true, constrained: true)
    a = download("省流量", segs: 200)
    await Clock.run(30)
    World.reply = { _, _ in 503 }
    let low = asked(a)
    await Clock.run(600)
    ok(asked(a) - low <= 6 * 6 + 3 && phase(a) == .queued, "低数据模式、服务器出错：十分钟里只试五六回（\\(asked(a) - low) 次）")

    // 手机满了：下来了存不下也是失败，停下来说空间不足，不一遍遍重下
    World.reset()
    a = download("满了", segs: 200)
    await Clock.run(60)
    World.space = (2 << 30, 1000 << 30)
    let full = asked(a)
    await Clock.run(2 * 3600)
    ok(phase(a) == .noSpace && asked(a) - full <= 9, "手机满了：停下来说空间不足（\\(phase(a)!)，又下了 \\(asked(a) - full) 次）")

    // 两部一起：一部的文件没了，另一部照下；网络差、一次只下一部时也轮得到
    for good in [true, false] {
        World.reset()
        if !good { NetworkAuto.shared.currentPath = NetworkPath(online: true, kind: .cellular, expensive: true, constrained: false) }
        let b = download("好的", segs: 400)
        await Clock.run(1)
        a = download("坏的", segs: 1000)
        World.reply = { id, rel in id == a && rel.hasSuffix("s") ? 404 : 200 }
        let t = await Clock.run(3600, until: { phase(b) == .done })
        ok(phase(b) == .done && t < 400, "另一部照下\\(good ? "" : "（一次只下一部）")：\\(Int(t)) 秒下完")
        ok(asked(a) <= 60, "没了的那一部不靠着好的那一部一直试（\\(asked(a)) 次）")
        await Clock.run(2 * 3600, until: { phase(a) == .failed })
        ok(phase(a) == .failed && phase(b) == .done, "没了的那一部最后标没下完，好的那一部不受影响（\\(state(a))；\\(state(b))）")
    }
    // 一次只下一部：前面那部标了没下完，后面那部马上接上
    World.reset()
    NetworkAuto.shared.currentPath = NetworkPath(online: true, kind: .cellular, expensive: true, constrained: false)
    let last = download("后面的", segs: 30)
    await Clock.run(1)
    a = download("前面的", segs: 1)
    World.reply = { id, rel in id == a && rel.hasSuffix("v/0.m4s") ? 404 : 200 }
    await Clock.run(4)
    Precache.shared.fruitless[a] = 19
    await Clock.run(200, until: { phase(last) == .done })
    ok(phase(a) == .failed && phase(last) == .done, "前面那部标了没下完：后面那部接上（\\(phase(a)!)，\\(phase(last)!)）")

    // 默认音轨另有列表、一时没问到：等会儿再问，不当成没有声音的片子下
    World.reset()
    let start = Clock.now
    World.reply = { _, rel in rel.hasSuffix("t0.m3u8") && Clock.now < start + 60 ? 503 : 200 }
    a = download("带音轨", audio: true)
    await Clock.run(3600, until: { phase(a) == .done })
    ok(phase(a) == .done && World.missing(a).isEmpty, "默认音轨的列表先没问到：最后声音也在（缺 \\(World.missing(a).count) 段）")
  `, world, `extension ExternalError { ${cut(code('Cuven/External/ExternalText.swift'), 'var isFinal: Bool {')} }`]);

  // ── 二、打开 App：标着下好、其实没齐的接着下 ──
  swift.push([null, `
    World.reset()
    var a = download("缺两段", audio: true), b = download("齐的")
    await Clock.run(1200, until: { phase(a) == .done && phase(b) == .done })
    for k in [7, 41] { try? FileManager.default.removeItem(at: PrecacheFiles.file(a, "h1/v/\\(k).m4s")) }
    World.relaunch()
    await Clock.settle()
    ok(phase(a) != .done && phase(b) == .done, "以前标了下好、其实少两段：打开 App 就不算下好；齐的那部不动")
    ok(Precache.shared.items[a]!.progress < 1, "还缺着就不写 100%（按字节算已经到头了也一样）")
    ok(PrecacheCheck.complete(b) && !PrecacheCheck.complete(a), "只看齐不齐")
    await Clock.run(600, until: { phase(a) == .done })
    ok(phase(a) == .done && World.missing(a).isEmpty && asked(a) == 2, "只补少的那两段（\\(asked(a))）")
    ok(asked(b) == 0 && !World.asked.contains { $0.id == b }, "齐的那部一个请求都不发")
    try? FileManager.default.removeItem(at: PrecacheFiles.file(a, "h1/t0.m3u8"))
    ok(!PrecacheCheck.complete(a), "默认音轨的列表没了：不算齐")
    try? FileManager.default.removeItem(at: PrecacheFiles.file(b, "h1/v.mp4"))
    ok(!PrecacheCheck.complete(b), "初始化分段没了：不算齐")
    World.relaunch()
    await Clock.settle()
    ok(phase(a) == .queued && phase(b) == .queued, "都接着下")
    Precache.shared.delete(path: "/缺两段.mkv"); Precache.shared.delete(path: "/齐的.mkv")

    // 系统为后台下载叫醒 App：刚下好的那几段先交回来，这时还没排好要下哪些。早先下好的不再下一遍
    World.reset()
    a = download("叫醒", segs: 200)
    await Clock.run(60)
    World.relaunch()
    let left = World.missing(a)
    Precache.shared.finished(id: a, rel: left[0], status: 200, size: World.put(a, left[0]), failed: false, cancelled: false)
    await Clock.run(600, until: { phase(a) == .done })
    ok(phase(a) == .done && left.count < 180 && asked(a) <= left.count, "叫醒以后只下缺的（缺 \\(left.count) 段，下了 \\(asked(a)) 段）")

    // 下好的在放、服务器连不上：还是下好的（以前一放就变回「正在下载」）
    World.reset()
    b = download("在放")
    await Clock.run(600, until: { phase(b) == .done })
    World.relaunch()
    World.reply = { _, _ in 503 }
    _ = await Precache.shared.playbackURL(path: "/在放.mkv", upstreamMaster: URL(string: "https://example.com/hls/\\(b)/master.m3u8")!)
    ok(phase(b) == .done, "一开始放就还是下好的（\\(phase(b)!)）")
    NotificationCenter.default.post(.cuvenPlayerPresented)
    await Clock.run(120)
    ok(phase(b) == .done, "放下好的、服务器没回应：还是下好的（\\(phase(b)!)）")
    NotificationCenter.default.post(.cuvenPlayerClosed)
    await Clock.run(120)
    ok(phase(b) == .done, "关了播放器也是")

    // 没网放着，代理发现本机有一段是坏的、删了：网回来自己补上（以前只改了状态，没有人去下）
    World.relaunch()
    await Clock.settle()
    World.online = false
    World.reply = { _, _ in 200 }
    ok(await Precache.shared.offlinePlaybackURL(path: "/在放.mkv") != nil && PrecacheServer.shared.offline == [b], "没网：下好的放得出来，代理知道这一部是没网时放的")
    NotificationCenter.default.post(.cuvenPlayerPresented)
    try? FileManager.default.removeItem(at: PrecacheFiles.file(b, "h1/v/9.m4s"))
    Precache.shared.dropped(id: b, rel: "h1/v/9.m4s", size: World.segment)
    await Clock.run(100)
    NotificationCenter.default.post(.cuvenPlayerClosed)
    await Clock.run(100)
    ok(phase(b) != .done, "坏的那段删了：不算下好")
    World.online = true
    await Clock.run(300, until: { phase(b) == .done })
    ok(phase(b) == .done && World.missing(b).isEmpty, "网回来：自己补上那一段（\\(state(b))）")

    // 放着没下完的那部、服务器一直出错：播放器开着时不算回数，关了以后接着下
    World.reset()
    a = download("边下边放", segs: 400)
    await Clock.run(60)
    World.reply = { _, _ in 503 }
    PrecacheServer.shared.setOffline(id: a, true)
    _ = await Precache.shared.playbackURL(path: "/边下边放.mkv", upstreamMaster: URL(string: "https://example.com/hls/\\(a)/master.m3u8")!)
    ok(PrecacheServer.shared.offline.isEmpty, "联网放：代理照常去取")
    NotificationCenter.default.post(.cuvenPlayerPresented)
    await Clock.run(2 * 3600)
    ok(phase(a) != .failed, "放着两个小时、服务器一直出错：不标没下完（\\(phase(a)!)）")
    NotificationCenter.default.post(.cuvenPlayerClosed)
    World.reply = { _, _ in 200 }
    await Clock.run(1800, until: { phase(a) == .done })
    ok(phase(a) == .done && World.missing(a).isEmpty, "关了播放器、服务器好了：接着下完")

    // 退到后台：正出错的不一下子排一百多个；试够了一样标没下完
    World.reset()
    a = download("后台", segs: 400)
    await Clock.run(120)
    World.reply = { _, _ in 503 }
    await Clock.run(60)
    ok(Precache.shared.resting[a] != nil, "连着失败：歇着")
    var n = asked(a)
    NotificationCenter.default.post(UIApplication.didEnterBackgroundNotification)
    await Clock.settle()
    ok(asked(a) - n > 0 && asked(a) - n <= 3, "正歇着就退到后台：只排几个试试（\\(asked(a) - n)）")
    World.reply = { _, _ in 200 }
    await Clock.run(10)
    n = asked(a)
    Precache.shared.topUpForBackground()
    ok(asked(a) - n > 20, "服务器好了：下一次叫醒照常排一大批（\\(asked(a) - n)）")
    World.reply = { _, _ in 404 }
    n = asked(a)
    let since = Clock.now
    var wakes = 0
    while phase(a) != .failed && wakes < 2000 { wakes += 1; await Clock.run(6); Precache.shared.topUpForBackground() }
    let took = (Clock.now - since) / 60
    ok(phase(a) == .failed && took > 15 && took < 60, "后台里文件没了：叫得再勤（\\(wakes) 次），也试了 \\(Int(took)) 分钟才标没下完")
  `, world]);

  // ── 三、不是 MKV 的（MP4、MOV）没有分段可下：不给下载钮，以前点过的打开 App 就删掉 ──
  swift.push([null, `
    World.reset()
    let p = Precache.shared
    for (path, can) in [("/a/片.mkv", true), ("/a/片.MKV", true), ("/a/片.mp4", false), ("/a/片.mov", false), ("/a/片.mkv/说明.txt", false), ("", false)] { same(Precache.canDownload(path), can, "能不能下载：" + path) }
    ok(p.download(path: "/老片.mp4", name: "老片.mp4", title: "老片", size: 9 << 30, runtime: 90) == .unavailable && p.items.isEmpty, "MP4 点了下载：说不支持，不留下一条")
    // 以前点过、一直停在 0% 的：打开 App 就删掉，不去问，也不再占着「还要下的」
    let old = PrecacheFiles.id(for: "/老片.mp4"), kept = PrecacheFiles.id(for: "/在下.mkv")
    for (id, path) in [(old, "/老片.mp4"), (kept, "/在下.mkv")] {
        try! FileManager.default.createDirectory(at: PrecacheFiles.dir(id), withIntermediateDirectories: true)
        p.items[id] = .init(id: id, path: path, name: path, size: 9 << 30, target: 9 << 30, start: 0, cursor: 0, phase: .paused, created: 0, used: 0, full: true)
    }
    World.relaunch()
    await Clock.run(600)
    ok(Precache.shared.items[old] == nil && World.signs == 0 && !FileManager.default.fileExists(atPath: PrecacheFiles.dir(old).path), "以前点过的 MP4：打开 App 就没有了，一次都不问（\\(World.signs)）")
    ok(phase(kept) == .paused, "还没下到东西的 MKV 不跟着删")
    // 服务器答了、就是没有分段（服务器那边关掉了）：问一次就标没下完；按「继续下载」再问
    World.hls = { _ in nil }
    let a = download("没有分段", segs: 60)
    await Clock.run(2 * 3600)
    ok(phase(a) == .failed && World.signs == 1, "没有分段可下：问一次就标没下完，不再每 20 秒问一次（\\(phase(a)!)，问了 \\(World.signs) 次）")
    World.hls = { "/hls/" + $0 + "/" }
    Precache.shared.resume(path: "/没有分段.mkv")
    await Clock.run(600, until: { phase(a) == .done })
    ok(phase(a) == .done, "服务器好了，按「继续下载」：接着下完")
  `, world]);
  {
    const dl = code('Cuven/UI/DetailDownload.swift'), arc = code('Cuven/UI/DetailArcMenu.swift'), en = JSON.parse(read('Shared/L10n/L10n.en.json'));
    ok(/if !arc, Precache\.shared\.offersDownload\(video\.path\) \{\s*ToolbarItem/.test(code('Cuven/UI/WebDetail.swift')), '右上角：不能下载的片源没有下载钮');
    ok(/if hasDownload \{ s\.append\(downloadStop\) \}/.test(cut(arc, 'private var stops: [Stop]')) && /var hasDownload: Bool \{ demo != nil \|\| Precache\.shared\.offersDownload\(video\.path\) \}/.test(arc), '「+」里：也没有「下载」那一档，设置里的预览还有');
    ok(/if hasDownload \{\s*Button\(L\("下载"\)\) \{ runDownload\(\) \}/.test(arc) && !/accessibilityAction\(named: L\("下载"\)\)/.test(arc), '旁白的动作里也没有');
    ok(/DemoData\.enabled \? L\("演示模式下无法下载影片。"\) : L\("这部影片不支持下载，可以在线播放。"\)/.test(dl) && !!en['这部影片不支持下载，可以在线播放。'] && !!en['未完成##stop'], '不支持下载的另说一句，有英文');
  }

  // ── 四、没网时放：代理不列本机没有的音轨，缺的马上回 ──
  // PrecacheServer.swift 里整个 PrecacheServer 类原样剪出来跑，换掉的是系统那几样：监听、连接（请求写进去、回的字节收着）、去服务器取
  const ps = code('Cuven/Core/PrecacheServer.swift');
  swift.push([null, `
    let id = "f1", s = PrecacheServer.shared
    func put(_ rel: String, _ text: String) {
        let u = PrecacheFiles.file(id, rel)
        try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: u)
    }
    func list(_ k: String, _ ext: String = "m4s") -> String {
        "#EXTM3U\\n#EXT-X-TARGETDURATION:6\\n" + (ext == "m4s" ? "#EXT-X-MAP:URI=\\"\\(k).mp4\\"\\n" : "") + (0..<3).map { "#EXTINF:6.000,\\n\\(k)/\\($0).\\(ext)\\n" }.joined() + "#EXT-X-ENDLIST\\n"
    }
    func audio(_ lang: String, _ def: Bool, _ uri: String?) -> String {
        "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\\"aud\\",LANGUAGE=\\"\\(lang)\\",NAME=\\"\\(lang)\\",DEFAULT=\\(def ? "YES" : "NO"),AUTOSELECT=YES,CHANNELS=\\"6\\"" + (uri.map { ",URI=\\"h1/\\($0).m3u8\\"" } ?? "")
    }
    func sub(_ lang: String, _ uri: String) -> String { "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\\"sub\\",LANGUAGE=\\"\\(lang)\\",NAME=\\"\\(lang)\\",DEFAULT=NO,AUTOSELECT=YES,URI=\\"h1/\\(uri).m3u8\\"" }
    let full = (["#EXTM3U", "#EXT-X-VERSION:7", audio("en", true, nil), audio("zh", false, "a1"), audio("ja", false, "a2"), audio("fr", false, "t3"),
                 sub("zh-Hans", "g5"), sub("mul", "d-g5-s0"), sub("ja", "ol-ja"), "#EXT-X-STREAM-INF:BANDWIDTH=9000000,AUDIO=\\"aud\\",SUBTITLES=\\"sub\\"", "h1/v.m3u8"]).joined(separator: "\\n") + "\\n"
    put("master.m3u8", full)
    // 本机：视频整条、日语整条（联网看的时候存下的）、法语少一段；国语一点都没有
    for k in ["v", "a2", "t3"] {
        put("h1/\\(k).m3u8", list(k)); put("h1/\\(k).mp4", "x")
        for i in 0..<3 where !(k == "t3" && i == 1) { put("h1/\\(k)/\\(i).m4s", "x") }
    }
    let base = URL(string: "https://example.com/hls/sign/")!

    for (name, set) in [("这次打开 App 联网下载过（上游地址还在）", true), ("重开过 App", false)] {
        Net.online = false; Net.asked = []
        if set { s.setUpstream(id: id, base: base) }
        s.setOffline(id: id, true)
        let r = await get("/c/f1/master.m3u8")
        ok(r.code == 200 && r.took < 1 && Net.asked.isEmpty, "没网、" + name + "：主列表马上给，不去问（\\(r.code)，\\(r.took) 秒，问了 \\(Net.asked)）")
        ok(r.body.contains(audio("en", true, nil)) && r.body.contains("h1/a2.m3u8") && r.body.contains("h1/v.m3u8"), "默认音轨、本机整条都有的音轨照列")
        ok(!r.body.contains("h1/a1.m3u8") && !r.body.contains("h1/t3.m3u8"), "本机没有的、不全的音轨不列：首选音轨落回默认那条")
        ok(r.body.contains("h1/g5.m3u8") && r.body.contains("h1/ol-ja.m3u8"), "字幕照列")
        ok(!r.body.contains("h1/d-g5-s0.m3u8"), "本机没有整条的双语不列：选过它的落回那条中文")
        ok((try? String(contentsOf: PrecacheFiles.file(id, "master.m3u8"), encoding: .utf8)) == full, "存着的那份不动")
        s.upstream = [:]
    }
    s.setOffline(id: id, false)
    let bare = await get("/c/f1/master.m3u8")
    ok(bare.code == 200 && !bare.body.contains("h1/a1.m3u8"), "没有上游地址的也一样")
    let via = await s.compatURL(master: URL(string: "http://127.0.0.1:8123/c/f1/master.m3u8")!)
    ok(via != nil, "「改进兼容性」那条路照旧从这里取主列表")

    // 字幕：本机没有的现做一份空的，马上给
    s.setUpstream(id: id, base: base); s.setOffline(id: id, true)
    for k in ["s0", "x12", "o0", "g5", "g12", "ol-ja", "ol-zh-tw", "d-s1-s0", "d-o0-s12"] {
        let r = await get("/c/f1/h1/\\(k).m3u8")
        ok(r.code == 200 && r.took < 1 && r.body == list("v").replacingOccurrences(of: "#EXT-X-MAP:URI=\\"v.mp4\\"\\n", with: "").replacingOccurrences(of: "v/", with: k + "/").replacingOccurrences(of: ".m4s", with: ".vtt"), "没网、字幕 \\(k)：现做一份列表（\\(r.code)，\\(r.took) 秒）")
        let v = await get("/c/f1/h1/\\(k)/1.vtt")
        ok(v.code == 200 && v.body.hasPrefix("WEBVTT") && v.took < 1, "没网、字幕 \\(k) 的一段：空的（\\(v.code)）")
    }
    for k in ["a1", "t2", "ol-", "ol-j1", "g", "oa", "d-", "d-s0"] { ok(!PrecacheServer.isSubtitlePlaylist("h1/\\(k).m3u8"), "\\(k) 不是字幕") }

    // 本机没有的那一段：还没网，马上说没有，不白等二十秒；网回来了照常取、存下
    var r = await get("/c/f1/h1/t3/1.m4s")
    ok(r.code == 504 && r.took < 1 && Net.asked.isEmpty, "没网、缺的那一段：马上回（\\(r.code)，\\(r.took) 秒，问了 \\(Net.asked)）")
    r = await get("/c/f1/h1/v/1.m4s")
    ok(r.code == 200 && r.body == "x", "没网、本机有的那一段：从本机出")
    Net.online = true
    Net.reply["h1/t3/1.m4s"] = "y"
    r = await get("/c/f1/h1/t3/1.m4s")
    ok(r.code == 200 && r.body == "y" && Net.asked == ["h1/t3/1.m4s"], "网回来了：照常去取（\\(r.code)，\\(Net.asked)）")
    Net.reply["master.m3u8"] = full
    r = await get("/c/f1/master.m3u8")
    ok(r.code == 200 && r.body == full && Net.asked.last == "master.m3u8?duo=1", "网回来以后再要主列表：照服务器的，全都列；要的时候说了认得双语（\\(Net.asked)）")
    // 「改进兼容性」：主列表的地址带着 duo=1，旁边的地址不能跟着带
    Net.reply["h1/v.mp4"] = "v"; Net.asked = []
    let odd = await s.compatURL(master: ExternalDuet.asking(base.appendingPathComponent("master.m3u8")))!
    let lead = odd.deletingLastPathComponent().path + "/"
    let top = await get(lead + "master.m3u8"), side = await get(lead + "h1/v.mp4")
    ok(top.body == full && side.body == "v" && Net.asked == ["master.m3u8?duo=1", "h1/v.mp4"] && CompatHLS.bases == ["https://example.com/hls/sign/"], "改标记的那条路：\\(Net.asked) \\(CompatHLS.bases)")
    let twice = ExternalDuet.asking(ExternalDuet.asking(URL(string: "https://a.example/hls/1.2.3/master.m3u8?dv=off&duo=0")!)).absoluteString
    same(twice, "https://a.example/hls/1.2.3/master.m3u8?dv=off&duo=1", "说两遍也只带一个，别的照留")
  `, `
@MainActor enum Net {
    nonisolated(unsafe) static var online = true, asked: [String] = [], reply: [String: String] = [:]
}
@MainActor static func get(_ path: String) async -> (code: Int, body: String, took: Double) {
    let c = NWConnection("GET \\(path) HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\n\\r\\n"), t = Date()
    await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
        c.done = { k.resume() }
        PrecacheServer.shared.q.async { PrecacheServer.shared.accept(c) }
    }
    let all = String(decoding: c.out, as: UTF8.self), cut = all.range(of: "\\r\\n\\r\\n")!
    let head = all[..<cut.lowerBound], body = String(all[cut.upperBound...])
    // 分块发的（长度不知道）：去掉块头
    let plain = head.contains("chunked") ? body.components(separatedBy: "\\r\\n").enumerated().filter { $0.offset % 2 == 1 }.map(\\.element).joined() : body
    return (Int(head.split(separator: " ")[1])!, plain, Date().timeIntervalSince(t))
}
enum NWEndpoint {
    struct Port: Equatable { var rawValue: UInt16; init?(rawValue: UInt16) { self.rawValue = rawValue }; static let any = Port(rawValue: 0)! }
    enum IP { case loopback }
    enum Host { case ipv4(IP) }
    case hostPort(host: Host, port: Port)
}
final class NWParameters { static var tcp: NWParameters { NWParameters() }; var requiredLocalEndpoint: NWEndpoint?, allowLocalEndpointReuse = false }
final class NWListener {
    enum State { case setup, waiting(Error), ready, failed(Error), cancelled }
    var newConnectionHandler: ((NWConnection) -> Void)?, stateUpdateHandler: ((State) -> Void)?, state = State.setup
    let port = NWEndpoint.Port(rawValue: 8123)
    init(using: NWParameters) throws {}
    func start(queue: DispatchQueue) { queue.async { self.state = .ready; self.stateUpdateHandler?(.ready) } }
    func cancel() {}
}
final class NWConnection: @unchecked Sendable {
    enum State { case setup, waiting(Error), preparing, ready, failed(Error), cancelled }
    enum Completion { case contentProcessed((Error?) -> Void) }
    enum Context { case finalMessage }
    var state = State.ready, stateUpdateHandler: ((State) -> Void)?, out = Data(), head: Data?, done: (() -> Void)?, q: DispatchQueue?
    init(_ head: String) { self.head = Data(head.utf8) }
    /// 代理自检时连自己：回 204
    init(host: NWEndpoint.Host, port: NWEndpoint.Port, using: NWParameters) { head = Data("HTTP/1.1 204 No Content".utf8) }
    func start(queue: DispatchQueue) { q = queue; queue.async { self.stateUpdateHandler?(.ready) } }
    func receive(minimumIncompleteLength: Int, maximumLength: Int, completion: @escaping (Data?, Context?, Bool, Error?) -> Void) { let d = head; head = nil; q!.async { completion(d, nil, false, nil) } }
    func send(content: Data?, contentContext: Context = .finalMessage, isComplete: Bool = true, completion: Completion) {
        if let content { out.append(content) }
        if case .contentProcessed(let f) = completion { q!.async { f(nil) } }
    }
    func cancel() { if let d = done { done = nil; state = .cancelled; d() } }
    func forceCancel() { cancel() }
}
class URLResponse { var expectedContentLength: Int64 { -1 } }
final class HTTPURLResponse: URLResponse {
    let statusCode: Int
    init(_ s: Int) { statusCode = s }
    func value(forHTTPHeaderField: String) -> String? { nil }
}
protocol URLSessionDataDelegate: AnyObject {}
class URLSessionTask: @unchecked Sendable { var taskIdentifier = 0; func cancel() {}; func resume() {} }
final class URLSessionDataTask: URLSessionTask, @unchecked Sendable { var go: () -> Void = {}; override func resume() { go() } }
final class URLSessionConfiguration {
    static var \`default\`: URLSessionConfiguration { URLSessionConfiguration() }
    var requestCachePolicy = URLRequest.CachePolicy.useProtocolCachePolicy, urlCache: Int?, timeoutIntervalForRequest = 0.0, httpMaximumConnectionsPerHost = 0
}
/// 去服务器取：没网就是断网的错，有网照 Net.reply 给
final class URLSession: @unchecked Sendable {
    enum ResponseDisposition { case allow, cancel }
    nonisolated(unsafe) static let shared = URLSession(configuration: .default, delegate: nil, delegateQueue: nil)
    let server: PrecacheServer?, queue: OperationQueue?
    nonisolated(unsafe) static var n = 0
    init(configuration: URLSessionConfiguration, delegate: PrecacheServer?, delegateQueue: OperationQueue?) { server = delegate; queue = delegateQueue }
    static func answer(_ r: URLRequest) -> (Data?, HTTPURLResponse?, Error?) {
        let rel = r.url!.path.replacingOccurrences(of: "/hls/sign/", with: "")
        Net.asked.append(rel + (r.url!.query.map { "?" + $0 } ?? ""))
        guard Net.online else { return (nil, nil, URLError(.notConnectedToInternet)) }
        return Net.reply[rel].map { (Data($0.utf8), HTTPURLResponse(200), nil) } ?? (Data(), HTTPURLResponse(404), nil)
    }
    func dataTask(with r: URLRequest, done: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        let t = URLSessionDataTask()
        t.go = { let a = Self.answer(r); DispatchQueue.global().async { done(a.0, a.1, a.2) } }
        return t
    }
    func dataTask(with r: URLRequest) -> URLSessionDataTask {
        let t = URLSessionDataTask(), s = server!
        Self.n += 1; t.taskIdentifier = Self.n
        t.go = { let a = Self.answer(r); self.queue!.addOperation {
            if let resp = a.1 { s.urlSession(self, dataTask: t, didReceive: resp, completionHandler: { _ in }); s.urlSession(self, dataTask: t, didReceive: a.0!) }
            s.urlSession(self, task: t, didCompleteWithError: a.2)
        } }
        return t
    }
}
struct NetworkPath { var online: Bool }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var currentPath: NetworkPath? { NetworkPath(online: Net.online) } }
/// 下载那一头：没网时重新签名拿到的是记着的旧地址（APIClient 就是这样）
@MainActor final class Precache {
    static let shared = Precache()
    func isDownloading(id: String, rel: String) -> Bool { false }
    func renewBase(_ id: String, like: URL?) async -> URL? { URL(string: "https://example.com/hls/sign/") }
}
enum PrecacheEvents {
    static func requested(id: String, rel: String) {}; static func relayed(id: String, rel: String, size: Int64) {}
    static func relayStarted(id: String, rel: String) {}; static func relayEnded(id: String, rel: String) {}; static func dropped(id: String, rel: String, size: Int64) {}
}
/// 内容不查（fMP4 的盒子不是这里要看的），只看空不空、列表像不像样
enum PrecacheCheck {
    static func file(_ u: URL, rel: String) -> Bool { PrecacheFiles.size(u) > 0 }
    static func mp4(_ d: Data, isInit: Bool) -> Bool { !d.isEmpty }
    static func playlist(_ d: Data, master: Bool) -> Bool { playlist(String(decoding: d, as: UTF8.self), master: master) }
${cut(pc, 'static func playlist(_ text: String')}
${cut(pc, 'static func whole(')}
}
enum CompatHLS {
    static func patchInit(_ d: Data, enhanced: Bool) -> Data { d }
    nonisolated(unsafe) static var bases: Set<String> = []
    static func master(_ t: String, base: URL, proxy: String, enhanced: Bool) -> String { bases.insert(base.absoluteString); return t }
    static func media(_ t: String, base: URL, dir: String, proxy: String) -> String { t }
}
enum Perf { static func log(_ s: String) {} }
/// 外接影片的那一路（/e/…）另有测试：tests/external.mjs
final class ReelService {}
enum ReelConnection { static func serve(_ c: NWConnection, _ r: ReelService, rel: String, query: String?, range: String?, headOnly: Bool) {} }
final class UserDefaults { nonisolated(unsafe) static let standard = UserDefaults(); func integer(forKey: String) -> Int { 0 }; func set(_ v: Int, forKey: String) {} }
final class NotificationCenter {
    struct Name { static let cuvenProxyPortChanged = Name() }
    nonisolated(unsafe) static let \`default\` = NotificationCenter()
    func addObserver(forName: Name?, object: Any?, queue: OperationQueue?, using: @escaping (Int) -> Void) -> NSObjectProtocol { NSObject() }
    func post(name: Name, object: Any?, userInfo: [String: Any]) {}
}
enum UIApplication { static let willEnterForegroundNotification = NotificationCenter.Name(), didBecomeActiveNotification = NotificationCenter.Name() }
enum World { static let root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-proxy-\\(getpid())", isDirectory: true) }
enum ExternalDuet {
${cut(code('Cuven/External/ExternalDuet.swift'), 'static func asking(')}
}
${files}
${cut(pc, 'enum PrecacheHLS {')}
${open(cut(ps, 'final class PrecacheServer: NSObject'))}
`]);

  // ── 五、放着时断了要重新接：没网、整部下载的，直接接着放本机那一份，不干等网 ──
  // Player.swift 的 recover 和它等网、放本机那几步原样剪出来；取片源里只留「没网就放本机的」那一行
  const pl = code('Cuven/Core/Player.swift'), step = m => open(cut(pl, m)).replace(/Task\.sleep\(nanoseconds:/g, 'Clock.sleep(nanoseconds:');
  const first = pl.match(/^ *if usePrecache, NetworkAuto\.shared\.currentPath\?\.online == false, let s = await offlineSource\(req\) \{ return s \}$/m)?.[0] ?? '';
  ok(first !== '' && pl.indexOf(first) > pl.indexOf('func resolve(') && pl.indexOf(first) < pl.indexOf('nextPrefetch, pf.path'), '取片源：没网先看本机有没有');
  swift.push([null, `
    World.reset()
    let a = download("整部", segs: 100), half = download("一半", segs: 100), part = download("没下完", segs: 400)
    await Clock.run(3600, until: { phase(a) == .done && phase(half) == .done && Precache.shared.items[part]!.progress > 0.4 })
    Precache.shared.pause(path: "/没下完.mkv")
    Precache.shared.items[half]!.full = nil
    /// 放着这一部的播放器
    func playing(_ name: String) -> Coordinator {
        PassPro.shared.marked = 0; PassPro.shared.alternates = 0
        let c = Coordinator()
        c.current = PlayRequest(path: "/" + name + ".mkv", name: name + ".mkv")
        return c
    }
    let web = Source(url: URL(string: "https://example.com/x")!, base: "https://edge.example.com", viaPass: true, isHLS: true)

    World.online = false
    var c = playing("整部")
    c.recover("proxy restarted")
    var t = await Clock.run(200, until: { !c.shown.isEmpty || c.gaveUp })
    ok(t < 2 && c.shown.last?.source.precached == true && !c.gaveUp, "没网、本机有整部：马上接着放本机的（\\(t) 秒，放弃 \\(c.gaveUp)）")
    c.recover("interrupted", failed: web, blame: true, position: 60)
    t = await Clock.run(200, until: { c.shown.count == 2 || c.gaveUp })
    ok(t < 4 && c.shown.last?.source.precached == true && PassPro.shared.alternates == 0 && PassPro.shared.marked == 0, "又断一次：还是本机的，不去问别的线路、不怪加速入口（\\(t) 秒，问了 \\(PassPro.shared.alternates) 次）")
    c.recover("interrupted", failed: c.shown.last?.source, blame: true, position: 60)
    Clock.after(40) { World.online = true }
    t = await Clock.run(200, until: { c.shown.count == 3 || c.gaveUp })
    ok(t > 40 && t < 60 && c.shown.last?.source.precached == false && !c.gaveUp, "本机那份接了两次都不行：照旧等网，网回来接着放（\\(t) 秒）")

    // 只缓存了一半的、本机那份坏了要绕开的、没下载的：照旧等网，最多半小时
    for (name, bypass) in [("一半", false), ("整部", true), ("没有", false)] {
        World.online = false
        c = playing(name)
        c.bypassPrecache = bypass
        c.recover("interrupted", failed: web, blame: true)
        t = await Clock.run(2000, until: { !c.shown.isEmpty || c.gaveUp })
        ok(t > 1800 && t < 1805 && c.gaveUp && c.shown.isEmpty, "\\(name)\\(bypass ? "（绕开本机那份）" : "")：照旧等网（\\(t) 秒，放弃 \\(c.gaveUp)）")
    }
    // 移动硬盘上的：不靠网，断几次都不等
    c = playing("硬盘"); c.external = true; c.current = PlayRequest(path: "ext:disk/1", name: "1.mkv")
    for n in 1...3 { c.recover("interrupted"); t = await Clock.run(200, until: { c.shown.count == n || c.gaveUp }); ok(t < 12 && c.shown.count == n, "没网，放的是硬盘上的：第 \\(n) 次也马上接（\\(t) 秒）") }
    // 整部的还没下完：本机有的照放，连着两次都断在没下到的地方就等网
    c = playing("没下完")
    for n in 1...3 { c.recover("interrupted", failed: web, blame: true); if n == 3 { Clock.after(30) { World.online = true } }; t = await Clock.run(200, until: { c.shown.count == n || c.gaveUp }) }
    ok(c.shown.map(\\.source.precached) == [true, true, false] && t > 30, "整部的还没下完：试两次本机的，再等网（\\(c.shown.map(\\.source.precached))，\\(t) 秒）")

    // 有网：和以前一样
    c = playing("整部")
    c.recover("interrupted", failed: web, blame: true)
    t = await Clock.run(200, until: { !c.shown.isEmpty || c.gaveUp })
    ok(t < 2 && c.shown.last?.source.precached == false && PassPro.shared.marked == 1, "有网：照旧重新取片源、记下坏的入口（\\(t) 秒）")
    c.recover("interrupted", failed: web, blame: true)
    await Clock.run(200, until: { c.shown.count == 2 || c.gaveUp })
    ok(PassPro.shared.alternates == 1, "有网、第二次：照旧换条线路")

    // 用户自己的服务器上的：接了 4 次还是断，请那台服务器转码再来 4 次；转了也不行才停下来问。全程不碰片库的加速线路
    c = playing("外接"); c.external = true; c.current = PlayRequest(path: "ext:nas/1", name: "1.mkv")
    var home = web; home.external = true
    for n in 1...4 { c.recover("interrupted", failed: home, blame: true); await Clock.run(200, until: { c.shown.count == n || c.gaveUp }) }
    ok(c.shown.count == 4 && !c.serverConvert, "外接影片断了：先照原样接（\(c.shown.count) 次）")
    c.recover("interrupted", failed: home, blame: true); await Clock.run(200, until: { c.shown.count == 5 || c.gaveUp })
    ok(c.serverConvert && c.shown.count == 5 && !c.gaveUp, "接了 4 次还是断：请服务器转码")
    for n in 6...8 { c.recover("interrupted", failed: home, blame: true); await Clock.run(200, until: { c.shown.count == n || c.gaveUp }) }
    c.recover("interrupted", failed: home, blame: true); await Clock.run(200, until: { c.gaveUp })
    ok(c.gaveUp && c.shown.count == 8, "转了码也老是断：停下来问（\(c.shown.count)）")
    ok(PassPro.shared.marked == 0 && PassPro.shared.alternates == 0, "外接影片不记片库入口的坏账，也不换加速线路")

    // 服务器限流（429）的，照它说的等，没说的隔 2、5、10 秒，最多 3 次；忙的时候不请它转码
    for (code, wait, times, gaps) in [(429, nil, 3, [2, 5, 10]), (429, 20, 3, [20, 20, 20]), (429, 300, 3, [30, 30, 30]), (503, nil, 4, [0.5, 2, 5, 10])] as [(Int, Double?, Int, [Double])] {
        c = playing("外接"); c.external = true; c.current = PlayRequest(path: "ext:nas/1", name: "1.mkv")
        ExternalPlayback.shared.trouble = (code, wait)
        var waits: [Double] = []
        while !c.gaveUp, waits.count < 9 {
            let n = c.shown.count
            c.recover("interrupted", failed: home, blame: true); t = await Clock.run(200, until: { c.shown.count > n || c.gaveUp })
            if !c.gaveUp { waits.append(t) }
        }
        ok(waits.count == times && !c.serverConvert && zip(waits, gaps).allSatisfy { abs($0 - $1) < 1.5 }, "服务器回 \\(code)（\\(wait ?? 0)）：\\(waits)，转码 \\(c.serverConvert)")
    }
    ExternalPlayback.shared.trouble = nil

    // 外接影片没有网了：手上还有往前多读着的，不等网，头两次马上接；没有的照旧等网，等不到才说
    for reserved in [true, false] {
        c = playing("外接"); c.external = true; c.current = PlayRequest(path: "ext:nas/1", name: "1.mkv")
        World.online = false
        ExternalPlayback.shared.reserved = reserved
        c.recover("interrupted", failed: home, blame: true)
        t = await Clock.run(60, until: { ExternalPlayback.shared.opened > 0 || c.gaveUp })
        ok(reserved ? ExternalPlayback.shared.opened == 1 && t < 2 : ExternalPlayback.shared.opened == 0 && !c.gaveUp, "没有网、手上\\(reserved ? "有" : "没有")往前多读着的：\\(t) 秒，开了 \\(ExternalPlayback.shared.opened) 次")
        c.current = nil; c.reloadGen += 1
        ExternalPlayback.shared.opened = 0
        World.online = true
        await Clock.run(5)
    }
    ExternalPlayback.shared.reserved = false

    // 请服务器压小了的（ExternalEase）：接了两次都不行，第三次换回原来的，往后这一部不再压
    c = playing("外接"); c.external = true; c.current = PlayRequest(path: "ext:nas/1", name: "1.mkv"); ExternalPlayback.shared.small = true
    for n in 1...3 { c.recover("interrupted", failed: home, blame: true); await Clock.run(200, until: { c.shown.count == n || c.gaveUp }); ok(ExternalPlayback.shared.small == (n < 3) && c.eased == (n < 3 ? 0 : 2), "第 \(n) 次") }
    ExternalPlayback.shared.small = false
  `, world + `
struct PlayRequest { var path: String, name: String }
typealias MediaRoute = (base: String, viaPass: Bool)
struct Source { var url: URL, base: String, viaPass: Bool, isHLS = false, precached = false, compatApplied = 0, external = false }
final class Playing { enum S { case ready, failed }; var status = S.ready }
final class Player { enum S { case playing, paused }; var currentItem: Playing?, timeControlStatus = S.paused }
@MainActor final class WatchParty { static let shared = WatchParty(); func holdForSystem() {} }
/// 用户自己的服务器上的（ext:…）：能请它转码的那几部
@MainActor final class ExternalPlayback { static let shared = ExternalPlayback(); func canConvert(_ path: String) -> Bool { path.hasPrefix("ext:") }
    /// 往前多读着的还够放一阵；没有网时从那一截里开了几回
    var reserved = false, opened = 0; func hasReserve(_ path: String) -> Bool { reserved }
    /// 请服务器压小了的
    var small = false; func isEased(_ path: String) -> Bool { small }; func uneased(_ path: String) { small = false }
    /// 服务器说忙的
    var trouble: (code: Int, wait: Double?)?; func busy(_ path: String, _ error: Error?) -> (code: Int, wait: Double?)? { trouble } }
${cut(code('Cuven/External/ExternalHTTP.swift'), 'enum ExternalBusy {')}
@MainActor final class PassPro {
    static let shared = PassPro()
    var marked = 0, alternates = 0
    func markDown(base: String) { marked += 1 }
    func alternateBase(excluding: String) async -> MediaRoute { alternates += 1; await Clock.wait(2.5); return (base: APIClient.base, viaPass: false) }
}
enum PlayerErrorText { static func chain(_ e: Error?) -> [NSError] { [] }; static func code(_ e: Error?) -> String { "" } }
static func plog(_ s: String, error: Bool = false) {}
@MainActor final class Coordinator {
    static let unstable = "", offline = ""
    static func code(_ e: Error) -> String { "" }
    var current: PlayRequest?, player: Player?, controller: Int? = 1, reloadTask: Task<Void, Never>?, gaveUp = false, inPiP = false, recovering = false
    var resumeOverride: Double?, recoverWindowStart: Date?, lastPlayingAt: Date?, lastAttemptAt: Date?, pausedAt: Date?, recoverAttempts = 0, reloadGen = 0
    var recoverWantsPlay = true, bypassPrecache = false, passFallbackTried = false, resumePaused = false, external = false, serverConvert = false, eased = 0
    var shown: [(at: Double, source: Source)] = []
    func reconnecting(_ s: String) {}
    func recovered(held: Bool) { recovering = false }
    func alertIfPermanent(_ e: Error, _ r: PlayRequest) -> Bool { false }
    func giveUp(_ r: PlayRequest, error: Error?) { gaveUp = true; recovering = false }
    func show(_ s: Source, _ r: PlayRequest) { shown.append((Clock.now, s)) }
    func compatible(_ u: URL) async -> (url: URL, applied: Int) { (u, 0) }
    func resolve(_ req: PlayRequest, route: MediaRoute? = nil, usePrecache: Bool = true) async throws -> Source {
        ${first.trim()}
        if external, !World.online, ExternalPlayback.shared.reserved { ExternalPlayback.shared.opened += 1; return Source(url: URL(string: "http://127.0.0.1/")!, base: "", viaPass: false, external: true) }
        guard World.online || ExternalStore.shared.isInFolder(req.path) else { throw Unreachable() }
        return Source(url: URL(string: "https://example.com/online")!, base: APIClient.base, viaPass: false, isHLS: true)
    }
${step('func recover(')}
${step('func healed(')}
${step('func waitForNetwork(')}
${step('func offlineSource(')}
}`]);

  // ── 六、片库里换了文件：下载好的跟过去，看得到、放得了、删得掉 ──
  swift.push([null, `
    /// 片库里的一个文件（服务器上也有）：size 是几部片那么大，内容（idh）跟着大小走
    func file(_ name: String, _ size: Double = 1) -> Video {
        let path = "/" + name
        World.films[PrecacheFiles.id(for: path)] = World.Film(idh: "h\\(Int(size * 10))", segs: 60)
        return Video(name: name, path: path, size: Int64(size * Double(60 * World.segment)))
    }
    func begin(_ v: Video) -> String {
        ok(Precache.shared.download(path: v.path, name: v.name, title: v.name, size: v.size, runtime: 120) == .started, v.name + "：开始下")
        return Precache.shared.item(path: v.path)!.id
    }
    func whole(_ v: Video, half: Bool = false) async -> String {
        let id = begin(v)
        await Clock.run(900, until: { phase(id) == .done })
        ok(phase(id) == .done, v.name + "：下完")
        if half { Precache.shared.items[id]!.full = nil }
        return id
    }
    /// 服务器上删掉了这个文件
    func drop(_ v: Video) { World.gone.insert(PrecacheFiles.id(for: v.path)) }
    func item(_ v: Video) -> Precache.Item? { Precache.shared.item(path: v.path) }
    func folder(_ id: String) -> Bool { FileManager.default.fileExists(atPath: PrecacheFiles.dir(id).path) }
    func web(_ v: Video) -> URL { URL(string: "https://example.com/hls/\\(PrecacheFiles.id(for: v.path))/master.m3u8")! }
    func close() async { NotificationCenter.default.post(.cuvenPlayerClosed); await Clock.run(1) }
    let other = Video(name: "别的.mkv", path: "/别的.mkv", size: 1)

    // 挪了位置（同一份文件）：下好的照样是下好的，联网也从本机放，不重下
    World.reset()
    var old = file("旧夹/片.mkv"), new = file("新夹/片.mkv")
    var id = await whole(old)
    drop(old)
    Precache.shared.relink(videos: [new, other], moves: [old.path: new.path])
    ok(item(new)?.isWhole == true && item(new)?.id == id && item(old) == nil, "挪了位置：新路径上就是下好的")
    World.relaunch()
    ok(item(new)?.isWhole == true, "重开 App 也是")
    var u = await Precache.shared.playbackURL(path: new.path, upstreamMaster: web(new))
    await Clock.run(60)
    ok(u?.path == "/c/\\(id)/master.m3u8" && asked(id) == 0 && item(new)?.isWhole == true, "联网放：从本机放，一段都不重下（\\(asked(id))）")
    await close()
    // 原来的路径上又来了一部别的：各记各的
    World.gone = []
    let again = file("旧夹/片.mkv", 2)
    ok(item(again) == nil, "原来的路径上来了另一部：没下载过")
    let id2 = await whole(again)
    ok(id2 != id && item(new)?.id == id && folder(id) && folder(id2), "两部各下各的，不混")
    Precache.shared.delete(path: again.path)
    ok(item(again) == nil && item(new)?.isWhole == true && folder(id), "删一部不碰另一部")

    // 下到一半挪了位置：用新路径的签名接着下，已经有的不重下
    World.reset()
    old = file("旧夹/在下.mkv"); new = file("新夹/在下.mkv")
    id = begin(old)
    await Clock.run(20)
    let have = Precache.shared.cached[id]?.count ?? 0
    drop(old)
    Precache.shared.relink(videos: [new], moves: [old.path: new.path])
    World.asked = []
    await Clock.run(900, until: { phase(id) == .done })
    ok(have > 10 && item(new)?.isWhole == true && World.missing(id).isEmpty && asked(id) <= 61 - have + 3, "下到一半挪了位置：接着下完，有的不重下（有 \\(have)，又下 \\(asked(id))；\\(state(id))）")

    // 换成了另一份（4K 来了，旧的删了）：详情页看得到，没网放得了，联网放新的，删得掉
    for (how, listed) in [("服务器记着", true), ("按编号认", false)] {
        World.reset()
        old = file("片.1080p.mkv"); new = file("片.2160p.mkv", 4)
        id = await whole(old)
        drop(old)
        let to = new.path
        for _ in 0..<2 { Precache.shared.relink(videos: [other, new], moves: listed ? [old.path: to] : [:], twin: listed ? nil : { _ in to }) }
        World.relaunch(); await Clock.run(100)
        ok(item(new)?.isWhole == true && item(new)?.id == id && item(old)?.id == id, "换了一份（\\(how)）：新的那一页是「已下载」")
        World.asked = []; World.signs = 0
        u = await Precache.shared.playbackURL(path: new.path, upstreamMaster: web(new))
        await Clock.run(100)
        ok(u == nil && World.asked.isEmpty && World.signs == 0 && item(new)?.isWhole == true && World.missing(id).isEmpty, "联网放：放新的那一份，下载的不动（问了 \\(World.asked.count) 次）")
        World.online = false
        u = await Precache.shared.offlinePlaybackURL(path: new.path)
        ok(u?.path == "/c/\\(id)/master.m3u8" && PrecacheServer.shared.offline == [id], "没网放：放下载的那一份")
        await close()
        World.online = true
        Precache.shared.delete(path: new.path)
        ok(item(new) == nil && Precache.shared.items.isEmpty && !folder(id), "在新的那一页删得掉，地方腾出来")
    }

    // 又换了一次，服务器只记着后一段；再后来旧的回来了
    World.reset()
    old = file("甲.mkv"); new = file("乙.mkv", 2)
    let third = file("丙.mp4", 3)
    id = await whole(old)
    Precache.shared.relink(videos: [new], moves: [old.path: new.path])
    Precache.shared.relink(videos: [third], moves: [new.path: third.path])
    ok(item(third)?.id == id && item(new) == nil && Precache.shared.offersDownload(third.path), "换了两次还接得上；现在这一份不能下载的，下好的旧的照样看得到")
    Precache.shared.relink(videos: [old, third], moves: [new.path: third.path])
    ok(item(old)?.id == id && item(third) == nil && !Precache.shared.offersDownload(third.path), "旧的回来了：还是它自己")

    // 没下完的：旧文件没有了，改下新的，旧的分段不留着
    World.reset()
    old = file("没下完.1080p.mkv"); new = file("没下完.2160p.mkv", 2)
    id = begin(old)
    await Clock.run(20)
    drop(old)
    Precache.shared.relink(videos: [new], moves: [old.path: new.path])
    ok(item(new)?.isFull == true && item(new)?.isWhole == false && item(old) == nil && item(new)?.target == new.size, "没下完就换了一份：那一页接着是在下")
    await Clock.run(1800, until: { phase(id) == .done })
    ok(item(new)?.isWhole == true && World.missing(id).isEmpty && !FileManager.default.fileExists(atPath: PrecacheFiles.file(id, "h10").path), "下完的是新的那一份，旧的分段没留着（\\(state(id))）")

    // 暂停着的也跟过去，不自己开始；只是预先缓存的，挪了位置接得上，换了一份就删掉
    World.reset()
    old = file("停.1080p.mkv"); new = file("停.2160p.mkv", 2)
    let c1 = file("缓存.1080p.mkv"), c2 = file("缓存/缓存.1080p.mkv"), c3 = file("缓存.2160p.mkv", 2)
    _ = begin(old)
    await Clock.run(10)
    Precache.shared.pause(path: old.path)
    let half = await whole(c1, half: true)
    World.asked = []
    Precache.shared.relink(videos: [new, c2], moves: [old.path: new.path, c1.path: c2.path])
    ok(item(new)?.phase == .paused && item(c2)?.id == half, "暂停着的跟过去还是暂停；预先缓存的挪了位置也接得上")
    Precache.shared.relink(videos: [new, c3], moves: [c2.path: c3.path])
    await Clock.run(200)
    ok(item(c3) == nil && Precache.shared.items[half] == nil && !folder(half) && World.asked.isEmpty, "预先缓存的换了一份：删掉，也不自己去下")

    // 旧的还在，那一页列的是规格更高的一份：也看得到，没下完的接着下旧的
    World.reset()
    old = file("两份.1080p.mkv"); new = file("两份.2160p.mkv", 4)
    id = begin(old)
    await Clock.run(10)
    let hd = old.path, uhd = new.path
    Precache.shared.relink(videos: [old, new], twin: { $0 == hd || $0 == uhd ? uhd : nil })
    await Clock.run(900, until: { phase(id) == .done })
    ok(item(new)?.id == id && item(old)?.id == id && item(new)?.isWhole == true && World.missing(id).isEmpty, "旧的还在、那一页换成了 4K：看得到，接着下完")
    u = await Precache.shared.playbackURL(path: old.path, upstreamMaster: web(old))
    ok(u != nil, "放旧的那一份（继续观看）：照样从本机")
    Precache.shared.relink(videos: [other])
    ok(Precache.shared.orphans.isEmpty && item(new)?.id == id, "正在放的时候片库刷新：不动")
    await close()

    // 片库里没有了、认不出换成了哪一份：账户页看得到、删得掉；回来了就又是它
    Precache.shared.relink(videos: [])
    ok(Precache.shared.orphans.isEmpty, "片库没取到：不动")
    Precache.shared.relink(videos: [other], moves: [old.path: "/也没有了.mkv"], twin: { _ in "/也没有了.mkv" })
    ok(Precache.shared.orphans.map(\\.id) == [id] && item(new) == nil && folder(id), "片库里没有了：列在账户页，文件还在")
    World.relaunch()
    ok(Precache.shared.orphans.map(\\.id) == [id], "重开 App 还列着")
    Precache.shared.relink(videos: [old, other])
    ok(Precache.shared.orphans.isEmpty && item(old)?.isWhole == true, "片子回来了：又是下好的，不再列着")
    Precache.shared.relink(videos: [other])
    Precache.shared.delete(path: Precache.shared.orphans.first?.path ?? "")
    ok(Precache.shared.items.isEmpty && !folder(id), "账户页删得掉")

    // 以前没认出来、新的那一份又下了一遍：只留一份；新的没下完时旧的先不删
    World.reset()
    old = file("重下.1080p.mkv"); new = file("重下.2160p.mkv", 2)
    id = await whole(old)
    _ = begin(new)
    Precache.shared.relink(videos: [new], moves: [old.path: new.path])
    ok(folder(id) && Precache.shared.orphans.map(\\.id) == [id] && item(new)?.id != id, "新的还没下完：旧的先留着，账户页看得到")
    await Clock.run(900, until: { item(new)?.isWhole == true })
    Precache.shared.relink(videos: [new], moves: [old.path: new.path])
    ok(folder(id) && Precache.shared.orphans.map(\\.id) == [id] && item(new)?.isWhole == true, "新的也下完了：旧的不替人删，还列在账户页")
    Precache.shared.delete(path: Precache.shared.orphans.first?.path ?? "")
    ok(Precache.shared.items[id] == nil && !folder(id) && item(new)?.isWhole == true, "删掉旧的，新的不受影响")
    // 两份都还在片库里、都下过：那一页只看得到新的，旧的也列出来
    World.reset()
    old = file("都下.1080p.mkv"); new = file("都下.2160p.mkv", 2)
    id = await whole(old)
    _ = await whole(new)
    let shown = new.path
    Precache.shared.relink(videos: [old, new], twin: { _ in shown })
    ok(Precache.shared.orphans.map(\\.id) == [id] && item(new)?.isWhole == true && item(new)?.id != id && folder(id), "两份都下过：那一页看不到的那份列在账户页")
    // 新的那一份只是预先缓存了一半：留下整部的
    World.reset()
    old = file("半.1080p.mkv"); new = file("半.2160p.mkv", 2)
    id = await whole(old)
    _ = await whole(new, half: true)
    Precache.shared.relink(videos: [new], moves: [old.path: new.path])
    ok(Precache.shared.items.count == 1 && item(new)?.id == id && item(new)?.isWhole == true, "新的只缓存了一半：留下整部的那份")

    // 追踪码：从 /auto 挪进片库
    World.reset()
    old = file("auto/片 [auto-m550-r13].mkv"); new = file("电影/片 [auto-m550-r13].mkv")
    id = await whole(old)
    Precache.shared.relink(videos: [other, new])
    ok(item(new)?.id == id && item(new)?.isWhole == true, "从 /auto 挪进片库：按追踪码接上")

    // 早先版本存的记录（没有新加的两项）照样读得出来
    let plain = #"[{"id":"1","path":"/a.mkv","name":"a.mkv","size":1,"target":1,"bytes":1,"start":0,"cursor":0,"phase":"done","created":0,"used":0,"full":true}]"#
    ok((try? JSONDecoder().decode([Precache.Item].self, from: Data(plain.utf8)))?.first?.isWhole == true, "早先版本的记录读得出来")

    // AppModel.relink 里这么叫，编得过
    AppModel().relink()
  `, world + `
@MainActor final class AppModel {
    var videos: [Video] = [], libMoves: [String: String] = [:], libraryFetched = true
    private func twin(_ path: String) -> String? { nil }
    func relink() { if libraryFetched { Precache.shared.relink(videos: videos, moves: libMoves, twin: twin) } }
}`]);
  {
    const dl = code('Cuven/UI/DetailDownload.swift'), gone = cut(dl, 'struct GoneDownloads'), usage = code('Cuven/UI/AccountUsage.swift'), en = JSON.parse(read('Shared/L10n/L10n.en.json'));
    ok(/cacheRow\s*\.padding\(\.top, 12\)\s*GoneDownloads\(\)/.test(usage), '账户页「缓存」下面列着片库里没有了的下载');
    ok(/ForEach\(Precache\.shared\.orphans\)/.test(gone) && /Precache\.shared\.delete\(path: it\.path\)/.test(gone) && /confirmationDialog/.test(gone), '一部一行，删之前问一句');
    for (const k of ['已从片库移除 · %@', '《%@》的这个版本已从片库移除，删除后不能再次下载。', '下载的是另一个版本，没有网络时播放。']) ok(!!en[k], '有英文：' + k);
    ok(/Section\(L\("下载的是另一个版本，没有网络时播放。"\)\) \{ deleteButton \}/.test(dl) && /it\.path != video\.path \{\s*Text\(L\("下载的是另一个版本/.test(code('Cuven/UI/DetailArcMenu.swift')), '下载的是另一份：点开说一声');
  }

  // ── 六之二、片库剧集：整季一集接一集；片库整理过以后跟得过去，不当成没有了 ──
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    let P = Precache.shared, S = "/ram/剧.S01.[auto-tv9s1-r2]"
    func ep(_ i: Int, _ dir: String = S, _ name: String = "") -> EpisodeFile {
        let n = name.isEmpty ? "E\\(i).mkv" : name, path = dir + "/" + n
        World.films[PrecacheFiles.id(for: path)] = World.Film(idh: "h\\(i)", segs: 20)
        return EpisodeFile(path: path, name: n, ep: i, size: 20 * World.segment)
    }
    func all(_ k: Precache.Phase) -> Int { Precache.shared.items.values.filter { $0.phase == k }.count }
    /// 问过哪几集的主列表，照先后
    func asks() -> [String] { World.asked.filter { $0.rel == "master.m3u8" }.map { a in Precache.shared.items[a.id]?.name ?? a.id } }
    func now(_ series: [String], _ moves: [String: String] = [:]) -> LibraryNow { LibraryNow(videos: [Video(name: "x.mkv", path: "/ram/x.mkv", size: 1)], series: series.map { Series(path: $0) }, moves: moves, twin: nil) }
    func season(_ n: ClosedRange<Int>, _ dir: String = S) -> Int { Precache.shared.download(season: n.map { ep($0, dir) }, of: dir, name: "剧 · 第 1 季", title: { "剧 · " + $0.name }).started }
    func item(_ path: String) -> Precache.Item? { Precache.shared.item(path: path) }
    _ = P

    World.reset()
    ok(season(1...5) == 5, "片库的一季排上")
    await Clock.run(3)
    ok(asks() == ["E1.mkv"] && World.signs == 1 && all(.queued) >= 4, "一上来只问第一集（\\(asks())，签 \\(World.signs) 次）")
    // 排着的时候点一部电影：不排在整季后面
    let film = download("电影", segs: 20)
    await Clock.run(3)
    ok(phase(film) == .downloading && asks().count == 2, "整季排着，电影照样一起下（\\(asks())）")
    await Clock.run(3600, until: { all(.done) == 6 })
    ok(all(.done) == 6 && asks().filter { $0.hasPrefix("E") } == ["E1.mkv", "E2.mkv", "E3.mkv", "E4.mkv", "E5.mkv"], "照先后一集接一集（\\(asks())）")
    await Clock.run(5)
    ok(PrecacheNotice.sent.sorted() == ["整部 剧 · 第 1 季 " + S, "整部 电影"].sorted(), "整季下齐了只说一次（\\(PrecacheNotice.sent)）")
    // 片库刷新：电影清单里没有分集，不能当成「已从片库移除」
    Precache.shared.relink(videos: [Video(name: "x.mkv", path: "/ram/x.mkv", size: 1), Video(name: "电影.mkv", path: "/电影.mkv", size: 1)])
    ok(Precache.shared.orphans.isEmpty && all(.done) == 6, "电影清单刷新：分集不动（\\(Precache.shared.orphans.map(\\.name))）")
    Precache.shared.relink(episodes: now([S, "/ram/别的剧"]))
    ok(Precache.shared.orphans.isEmpty && item(S + "/E3.mkv")?.isWhole == true, "剧集表里还有这一季：不动")

    // 从 /auto 整理进片库：文件夹换了地方，文件名没变。还是下好的，联网从本机放
    let T = "/tv/剧.第一季.[auto-tv9s1-r2]", id3 = PrecacheFiles.id(for: S + "/E3.mkv")
    Precache.shared.relink(episodes: now([T, "/ram/别的剧"]))
    ok(item(T + "/E3.mkv")?.id == id3 && item(T + "/E3.mkv")?.isWhole == true && item(S + "/E3.mkv") == nil && Precache.shared.items.values.filter { $0.series == T }.count == 5, "一季换了地方：五集都跟过去")
    let u = await Precache.shared.playbackURL(path: T + "/E3.mkv", upstreamMaster: URL(string: "https://example.com/hls/x/master.m3u8")!)
    ok(u?.path == "/c/\\(id3)/master.m3u8", "联网放也从本机")
    NotificationCenter.default.post(.cuvenPlayerClosed); await Clock.run(1)
    // 其中一集换了一份（名字也变了）：下好的留着，新的那一张卡上看得到，没网时放得了，联网放新的
    let better = T + "/E3.2160p.mkv"
    Precache.shared.relink(episodes: now([T], [T + "/E3.mkv": better]))
    ok(item(better)?.id == id3 && item(better)?.path == T + "/E3.mkv" && item(better)?.isWhole == true, "一集换了一份：新的那张卡上写着已下载")
    let net = await Precache.shared.playbackURL(path: better, upstreamMaster: URL(string: "https://example.com/hls/x/master.m3u8")!), off = await Precache.shared.offlinePlaybackURL(path: better)
    ok(net == nil && off != nil, "联网放新的那一份，没网放下载的")
    NotificationCenter.default.post(.cuvenPlayerClosed); await Clock.run(1)
    Precache.shared.relink(episodes: now([T], [T + "/E3.mkv": better]))
    ok(item(better)?.id == id3 && Precache.shared.orphans.isEmpty, "再刷新一次还是它")
    // 一个文件夹后来拆成了几季：文件没动
    Precache.shared.relink(episodes: now([T + "#S1", T + "#S2"], [T + "/E3.mkv": better]))
    ok(Precache.shared.orphans.isEmpty && item(T + "/E1.mkv")?.isWhole == true, "拆成了几季：不当成没有了")
    // 真的没有了：记下来，不替人删；回来了又是它
    Precache.shared.relink(episodes: now(["/ram/别的剧"]))
    ok(Precache.shared.orphans.count == 5 && all(.done) == 6, "整季没有了：列在账户页，文件还在（\\(Precache.shared.orphans.count)）")
    Precache.shared.relink(episodes: now([T], [T + "/E3.mkv": better]))
    ok(Precache.shared.orphans.isEmpty, "回来了：不再列")

    // 下到一半整季换了地方：接着用新的地址下完
    World.reset()
    ok(season(1...3) == 3, "排上")
    await Clock.run(8)
    for i in 1...3 { World.gone.insert(PrecacheFiles.id(for: S + "/E\\(i).mkv")); _ = ep(i, T) }
    Precache.shared.relink(episodes: now([T]))
    await Clock.run(3600, until: { all(.done) == 3 })
    ok(all(.done) == 3 && Precache.shared.items.values.allSatisfy { $0.series == T && $0.path.hasPrefix(T) && World.missing($0.id).isEmpty }, "下到一半整季换了地方：接着下完（\\(all(.done))，\\(Precache.shared.items.values.map(\\.path))）")

    // 重开 App：排着的不一下子都去问
    World.reset()
    ok(season(1...8) == 8, "排上")
    await Clock.run(4)
    World.relaunch(); await Clock.run(3)
    ok(World.signs <= 1, "重开 App：还是只问一集（\\(World.signs)）")
    await Clock.run(3600, until: { all(.done) == 8 })
    ok(all(.done) == 8, "重开以后下完")

    // 标题行那颗钮：没下过、在下、停着、下好了；停了接着下还照先后；整季删掉
    World.reset()
    let six = (1...6).map { ep($0) }, mp4 = EpisodeFile(path: S + "/E7.mp4", name: "E7.mp4", ep: 7, size: 1)
    func state() -> Precache.SeasonState { Precache.shared.season(six + [mp4]) { $0.ep == 1 } }
    func names(_ l: [EpisodeFile]) -> [Int] { l.compactMap(\\.ep) }
    var s = state()
    ok(names(s.left) == [2, 3, 4, 5, 6] && s.busy.isEmpty && s.whole.isEmpty && !s.running && s.progress == 0, "没下过：看过的、不是 MKV 的不算（\\(names(s.left))）")
    _ = Precache.shared.download(season: s.left, of: S, name: "剧", title: { $0.name })
    await Clock.run(3600, until: { all(.done) == 2 && Precache.shared.items.values.contains { $0.phase == .downloading && $0.bytes > 0 } })
    s = state()
    ok(names(s.busy) == [4, 5, 6] && names(s.whole) == [2, 3] && s.running && s.left.isEmpty && s.progress > 0.4 && s.progress < 0.6, "在下：是整季的进度（\\(s.progress)）")
    Precache.shared.pause(season: s.busy)
    let asked0 = asks().count, held = World.asked.count
    await Clock.run(600)
    s = state()
    ok(!s.running && all(.paused) == 3 && World.asked.count == held, "整季暂停：都停下，后面的不接上")
    Precache.shared.resume(season: s.busy)
    await Clock.run(3600, until: { all(.done) == 5 })
    ok(Array(asks().dropFirst(asked0)).suffix(2) == ["E5.mkv", "E6.mkv"] && all(.done) == 5, "继续：还是照先后（\\(asks())）")
    s = state()
    ok(s.busy.isEmpty && s.left.isEmpty && names(s.whole) == [2, 3, 4, 5, 6] && s.progress == 1, "都下好了")
    let dirs = Precache.shared.items.keys.map { $0 }
    let solo = download("另一部", segs: 20)
    await Clock.run(600, until: { phase(solo) == .done })
    let m = Precache.shared.mark(season: S)
    ok(m?.whole == true && m?.progress == 1 && m?.running == false && Precache.shared.mark(season: "/ram/别的剧") == nil, "「已下载」那一页的角标：整季合起来")
    Precache.shared.delete(series: S)
    ok(Array(Precache.shared.items.keys) == [solo], "从那一页删一季：只删这一季的")
    Precache.shared.delete(path: "/另一部.mkv")
    ok(Precache.shared.items.isEmpty && dirs.allSatisfy { !FileManager.default.fileExists(atPath: PrecacheFiles.dir($0).path) }, "整季删掉：一集不留")
    // 排着的整季取消：不为马上要删的几集去问服务器
    _ = Precache.shared.download(season: six, of: S, name: "剧", title: { $0.name })
    await Clock.run(3)
    let signs = World.signs
    Precache.shared.delete(season: six)
    await Clock.run(60)
    ok(World.signs == signs && Precache.shared.items.isEmpty, "取消整季：一次都不多问")
  `, world]);
  {
    const st = code('Cuven/Core/Stores.swift'), api = cut(code('Cuven/Core/API.swift'), 'func episodes(seriesPath: String)'), kit = code('Cuven/Core/OfflineKit.swift');
    ok(/if libraryFetched, seriesFetched, !ownSeries\.isEmpty \{\s*Precache\.shared\.relink\(episodes: LibraryNow\(/.test(cut(st, 'private func relink()')), '分集：两份清单都取到了才核对');
    ok(/if await NetworkAuto\.shared\.offline \{ return kept \}/.test(api) && /within: 8\)\) \?\? kept/.test(api), '片库的剧没网时列下载好的那几集');
    ok(/item\(path: p\)\?\.id \{ await OfflineSubs\.keep\(id, of: k\) \}/.test(kit) && /begun\.contains\(card\) \|\| begun\.count < 2/.test(kit) && /begun\.insert\(card\)/.test(kit), '分集的字幕按那一集的编号存，一季算一部');
  }

  // ── 七、外接影片：原文件切成几十 MB 一截下 ──
  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift', 'Cuven/External/ExternalCopy.swift'], `
    func path(_ name: String) -> String { ExternalPath.file("nas", name) }
    func add(_ name: String, _ size: Int64 = 1 << 30, listed: Int64? = nil, away: Bool = false, subs: [String] = [], series: String? = nil, episode: Int? = nil) -> String {
        World.remotes[path(name)] = .init(size: size, away: away, subs: subs)
        ok(Precache.shared.download(path: path(name), name: name + ".mp4", title: name, size: listed ?? size, runtime: 120, series: series, episode: episode.map { EpisodeFile(path: path(name), name: name, ep: $0) }) == .started, name + "：开始下")
        return PrecacheFiles.id(for: path(name))
    }
    func pieces(_ id: String) -> Int { World.asked.filter { $0.id == id && $0.rel.hasSuffix(".bin") }.count }
    func done(_ id: String, _ within: Double = 3600) async -> Bool { await Clock.run(within, until: { phase(id) == .done || phase(id) == .failed }); return phase(id) == .done && World.missing(id).isEmpty && World.lies == 0 }
    /// 目录里有什么
    func inside(_ id: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: PrecacheFiles.dir(id).path)) ?? []).sorted() }
    func film(_ id: String) -> ExternalCopy? { ExternalCopy.load(in: PrecacheFiles.dir(id)) }

    // 一截收不收：206、位置对、整个文件还是那么大、一个字节不差
    do {
        let f = ExternalCopy(size: 100, etag: "x", modified: "Mon", container: "mkv", piece: 40), p = f.pieces
        ok(p.map(\\.rel) == ["0-40", "40-80", "80-100"].map { "\\(f.version)/\\($0).bin" } && p.allSatisfy { ExternalCopy.Piece($0.rel) == $0 }, "怎么切的")
        for bad in ["h1/v/3.m4s", "h1/v.mp4", "master.m3u8", "film.json", "a/0-0.bin", "a/5-4.bin", "a/-1-4.bin", "a/b/0-4.bin", "0-4.bin"] { ok(ExternalCopy.Piece(bad) == nil, "不是一截：" + bad) }
        func v(_ k: Int, _ status: Int, _ range: String?, _ bytes: Int64, etag: String? = "x", modified: String? = "Mon") -> ExternalCopy.Verdict {
            f.check(p[k], status: status, bytes: bytes) { ["Content-Range": range, "ETag": etag, "Last-Modified": modified][$0] ?? nil }
        }
        same(v(1, 206, "bytes 40-79/100", 40), .ok, "正好")
        same(v(1, 206, "Bytes 40-79/100", 40, etag: "W/x", modified: nil), .ok, "记号少给一个、写成 W/ 的")
        same(v(1, 206, "bytes 40-79/100", 40, etag: "别的机器"), .ok, "ETag 不一样、日期一样")
        same(v(1, 206, "bytes 60-79/100", 40), .ok, "系统断了接着下的，报的是后一半")
        for (n, s, r, b) in [("短了", 206, "bytes 40-79/100", 39), ("长了", 206, "bytes 40-79/100", 41), ("别的位置", 206, "bytes 0-39/100", 40), ("起点早了", 206, "bytes 39-79/100", 40),
                             ("没到头", 206, "bytes 40-78/100", 40), ("没说总长", 206, "bytes 40-79/*", 40), ("没有 Content-Range", 206, nil, 40), ("写得不对", 206, "40-79/100", 40),
                             ("整份", 200, nil, 100), ("200 但一样长", 200, nil, 40), ("登录页", 200, nil, 12), ("404", 404, nil, 40)] as [(String, Int, String?, Int64)] { same(v(1, s, r, b), .wrong, "不收：" + n) }
        same(v(1, 206, "bytes 40-79/101", 40), .changed, "大小变了")
        same(v(1, 206, "bytes 40-79/100", 40, etag: "y", modified: "Tue"), .changed, "两个记号都变了")
        let one = ExternalCopy(size: 30, container: "mp4", piece: 40)
        same(one.check(one.pieces[0], status: 200, bytes: 30) { _ in nil }, .ok, "整部只有一截：200 也行")
        same(one.check(p[0], status: 206, bytes: 40) { _ in "bytes 0-39/100" }, .wrong, "旧的那份的")
        ok(ExternalCopy(size: 9 << 30, container: "").pieces.count == 144 && ExternalCopy(size: 9 << 30, container: "").pieces.last?.to == 9 << 30, "大的一截 64 MB")
    }

    World.reset()
    ok(Precache.canDownload(path("a")) && !Precache.canDownload(ExternalPath.season("nas", "剧", 1)), "外接的哪种格式都能下，一季不是文件")
    ok(!Precache.shared.offersDownload(path("光盘")) && Precache.shared.download(path: path("光盘"), name: "x.iso", title: "x", size: 1, runtime: nil) == .unavailable, "光盘不给下载钮")
    ok(Precache.shared.start(path: path("a"), name: "a.mkv", title: "a", size: 9 << 30, runtime: 90, resume: nil) == .unavailable, "外接的没有预先缓存")
    let big: Int64 = (1 << 30) + 5
    var a = add("片", big, subs: ["zh.srt"])
    let whole = await done(a)
    ok(whole && pieces(a) == 33 && World.signs == 1 && Precache.shared.items[a]!.bytes == big && Precache.shared.items[a]!.progress == 1, "下齐了：33 截、问一次地址、大小一个字节不差（\\(state(a))）")
    await Clock.run(5)
    ok(PrecacheNotice.sent == ["整部 片"] && inside(a).contains("subs") && film(a)!.stream(in: PrecacheFiles.dir(a)).subtitles.count == 1, "下齐了通知一次，字幕也在（\\(PrecacheNotice.sent)，\\(inside(a))）")
    Precache.shared.save()
    let saved = [World.root.appendingPathComponent("index.json"), PrecacheFiles.dir(a).appendingPathComponent("film.json")].map { (try? String(contentsOf: $0, encoding: .utf8)) ?? "" }
    ok(saved.allSatisfy { !$0.isEmpty && !$0.contains("secret") && !$0.contains("nas.example") }, "本机存的里没有口令、没有地址")
    ok(PrecacheCheck.complete(a), "照清单看齐不齐")
    World.relaunch(); await Clock.settle()
    ok(phase(a) == .done && World.signs == 0, "没网时打开 App 也认得出下好了，不用问")
    try! Data([1]).write(to: PrecacheFiles.file(a, film(a)!.pieces[3].rel))
    World.relaunch()
    let again = await done(a)
    ok(again && pieces(a) == 1, "缺了、短了一截：打开 App 就接着下，只下那一截")

    // 网盘直链用一阵就过期：重新问、接着下，不算失败；过期得很快的也下得完
    for life in [70.0, 25] {
        World.reset(); World.linkLife = life
        a = add("网盘", 12 << 30, away: true)
        let fine = await done(a)
        ok(fine && World.signs <= Int(200 / life) + 3 && pieces(a) < 192 + World.signs * 3 + 1, "直链 \\(Int(life)) 秒过期：下完（问了 \\(World.signs) 次，下了 \\(pieces(a)) 截，\\(state(a))）")
    }

    // ── 下载守规矩 ──
    // 一次一部、一部两截；下完一部接着下一部
    World.reset()
    a = add("甲", 2 << 30)
    var b2 = add("乙", 2 << 30), top = 0, both = false
    for _ in 0..<400 where phase(a) != .done || phase(b2) != .done {
        await Clock.run(1)
        let live = World.jobs.filter { !$0.over }, films = Set(live.compactMap { PrecacheFiles.parse($0.taskDescription)?.id })
        top = max(top, live.count); both = both || films.count > 1
    }
    ok(phase(a) == .done && phase(b2) == .done && top == 2 && !both, "外接的一次下一部、最多两截（最多 \(top)，两部一起 \(both)，\(state(a))，\(state(b2))）")
    // 正在下的那部删了、暂停了：排着的接上
    for stop in ["删了", "暂停"] {
        World.reset()
        a = add("在下", 8 << 30)
        await Clock.run(10)
        b2 = add("排着", 1 << 30)
        await Clock.run(10)
        let waited = pieces(b2)
        if stop == "删了" { Precache.shared.delete(path: path("在下")) } else { Precache.shared.pause(path: path("在下")) }
        let next = await done(b2)
        ok(waited == 0 && next, "正在下的\(stop)：排着的那部接上（\(state(b2))）")
    }
    // 网盘直链只许一条连接：多的那条 403，降成一截，不算过期、不重问
    World.reset()
    a = add("一条", 2 << 30, away: true)
    World.reply = { _, rel in World.jobs.filter { !$0.over }.count > 0 ? 403 : 200 }
    let narrow = await done(a)
    ok(narrow && World.signs == 1 && pieces(a) <= 66, "只许一条连接的直链：一截一截下完（问了 \(World.signs) 次地址，下了 \(pieces(a)) 截）")
    // 429：至少等它说的那么久
    World.reset()
    a = add("限流", 2 << 30)
    await Clock.run(10)
    let had = pieces(a)
    Precache.shared.finished(id: a, rel: World.missing(a).last!, status: 429, size: -1, failed: true, cancelled: false, from: nil, wait: 300)
    await Clock.run(290)
    ok(pieces(a) - had <= 2 && phase(a) == .queued, "429：在下的下完就停着等（又下 \(pieces(a) - had) 截）")
    let rested = await done(a)
    ok(rested, "等够了接着下完（\(state(a))）")
    // 服务器说不许：问一次就停，说得出为什么；许了以后接着下
    World.reset(); World.refuse = .noDownload
    a = add("不许")
    await Clock.run(7200)
    ok(phase(a) == .failed && World.signs == 1 && Precache.shared.items[a]?.refused == true, "不许下载：问一次就停（\(World.signs) 次）")
    World.refuse = nil
    Precache.shared.resume(path: path("不许"))
    let allowed = await done(a)
    ok(allowed && Precache.shared.items[a]?.refused == nil, "后来许了：按「继续下载」下完")
    // 下到一半管理员关掉了：停下；没点过的不给下载钮，下好的照旧在
    World.reset()
    a = add("关掉前", 1 << 30)
    let kept = await done(a)
    b2 = add("关到一半", 4 << 30)
    await Clock.run(20)
    World.barred = true
    let before = pieces(b2)
    await Clock.run(3600)
    ok(kept && phase(a) == .done && phase(b2) == .failed && Precache.shared.items[b2]?.refused == true && pieces(b2) - before <= 2, "管理员关掉下载：正在下的停下，下好的还在（又下 \(pieces(b2) - before) 截）")
    ok(!Precache.shared.canResume(path("关到一半")) && Precache.shared.offersDownload(path("关掉前")) && Precache.shared.offersDownload(path("关到一半")) && !Precache.shared.offersDownload(path("新的")), "没下过的不给下载钮；下过的还看得到、删得掉")
    World.barred = false

    // 下到一半服务器上换了一份：从头下，两份不混在一起
    for (name, now) in [("一样大", World.Remote(size: 2 << 30, etag: "b")), ("大小也变了", World.Remote(size: 3 << 30, etag: "a"))] {
        World.reset()
        a = add("换了", 2 << 30)
        await Clock.run(20)
        let old = film(a)!.version
        World.remotes[path("换了")] = now
        let fresh = await done(a), f = film(a)!
        Precache.shared.finished(id: a, rel: "\\(old)/0-33554432.bin", status: 206, size: 32 << 20, failed: false, cancelled: false)
        ok(Precache.shared.items[a]!.bytes == now.size && phase(a) == .done, "旧的那份迟到的一截不算（\\(name)）")
        ok(fresh && f.version != old && f.size == now.size && f.etag == now.etag && inside(a) == ["film.json", f.version].sorted(), "换了一份（\\(name)）：从头下，旧的几截没了（\\(inside(a))，\\(state(a))）")
    }
    // 记号每次都不一样（后面有好几台机器）：不一直从头下
    World.reset(); World.mixed = true
    a = add("记号不定")
    let settled = await done(a)
    ok(settled && World.doubts == 1 && pieces(a) <= 35, "记号靠不住：往后只看大小（重下 \\(pieces(a) - 32) 截）")

    // 密码不对：问一次就停，不一遍遍试（有的服务器会把账户锁住）；下到一半改了密码的一样
    World.reset(); World.refuse = .signIn
    a = add("密码")
    await Clock.run(7200)
    ok(phase(a) == .failed && World.signs == 1 && pieces(a) == 0, "密码不对：问一次就标没下完（\\(World.signs) 次）")
    World.refuse = nil
    Precache.shared.resume(path: path("密码"))
    let back = await done(a)
    ok(back, "改好了按「继续下载」：下完")
    World.reset()
    a = add("改了密码", 8 << 30)
    await Clock.run(100)
    World.reply = { _, _ in 401 }; World.refuse = .signIn
    let (n, signs) = (pieces(a), World.signs)
    await Clock.run(7200)
    ok(phase(a) == .failed && pieces(a) - n <= 3 && World.signs - signs == 1, "下到一半密码改了：在下的几截完了就停（又下 \\(pieces(a) - n) 截，问 \\(World.signs - signs) 次）")

    // 不认 Range 了、一直给不对：不没完没了
    World.reset()
    a = add("不认", 1 << 30)
    await Clock.run(5)
    World.whole = true
    await Clock.run(6 * 3600, until: { phase(a) == .failed })
    ok(phase(a) == .failed && World.lies == 0 && pieces(a) < 300, "服务器不认 Range 了：试够了标没下完（\\(pieces(a)) 截，\\(state(a))）")

    // 服务器连不上：等，不标没下完；放不下：开头就说，一截都不下（清单上没写多大的，问到了才知道）
    World.reset(); World.online = false
    a = add("没网")
    await Clock.run(3600)
    ok(phase(a) == .queued && pieces(a) == 0, "没网时点的：等着")
    World.online = true
    let came = await done(a)
    ok(came, "网回来：下完")
    World.reset()
    a = add("放不下", 990 << 30, listed: 0)
    await Clock.run(600)
    ok(phase(a) == .noSpace && pieces(a) == 0, "问到了才知道放不下：不下（\\(state(a))）")

    // 系统叫醒 App：刚下好的那一截先交回来，早先下好的不再下
    World.reset()
    a = add("叫醒", 4 << 30)
    await Clock.run(40)
    World.relaunch()
    let left = World.missing(a)
    World.put(a, left[0], 32 << 20)
    Precache.shared.finished(id: a, rel: left[0], status: 206, size: 32 << 20, failed: false, cancelled: false, from: URL(string: "https://nas.example/f/0")!)
    let woke = await done(a)
    ok(woke && left.count < 100 && pieces(a) == left.count - 1, "叫醒以后只下缺的（缺 \\(left.count) 截，下了 \\(pieces(a)) 截）")

    // 退到后台：一下子排一大批；直链都过期了，叫醒时先问好新的，再排一大批
    World.reset()
    a = add("后台", 20 << 30, away: true)
    await Clock.run(100)
    var m = pieces(a)
    NotificationCenter.default.post(UIApplication.didEnterBackgroundNotification)
    await Clock.settle()
    ok(pieces(a) - m > 100, "退到后台：排一大批（\\(pieces(a) - m)）")
    let wake = Task { @MainActor in await Precache.shared.handleBackgroundWake() }
    await Clock.run(1.99)
    World.links[0].at = 0
    await Clock.run(0.06)
    m = pieces(a)
    Precache.shared.backgroundEventsDone()
    await Clock.run(1)
    await wake.value
    ok(World.signs == 2 && pieces(a) - m > 100, "叫醒时直链都过期了：问一次，照样排一大批（问了 \\(World.signs) 次，排了 \\(pieces(a) - m)）")
    let slept = await done(a)
    ok(slept, "下完")

    // 问着地址就删掉：不留下东西
    World.reset()
    a = add("删了")
    Precache.shared.delete(path: path("删了"))
    await Clock.run(20)
    ok(Precache.shared.items.isEmpty && pieces(a) == 0 && inside(a).isEmpty, "问着地址就删掉：没有留下什么")

    // 一整季一起排：照集号先后一集接一集地下，轮到了才去问那台服务器
    do {
        World.reset()
        let season = ExternalPath.season("nas", "剧", 1)
        func eps(_ n: ClosedRange<Int>, _ size: Int64) -> [EpisodeFile] {
            n.map { i in World.remotes[path("E\\(i)")] = .init(size: size, away: false, subs: []); return EpisodeFile(path: path("E\\(i)"), name: "E\\(i).mkv", ep: i, size: size) }
        }
        func all(_ k: Precache.Phase) -> Int { Precache.shared.items.values.filter { $0.phase == k }.count }
        var wakesDone = 0
        func asks() -> [String] { World.links.map { String($0.path.split(separator: "/").last!) } }
        let r = Precache.shared.download(season: eps(1...5, 1 << 30), of: season, name: "剧 · 第 1 季", title: { "剧 · " + $0.name })
        await Clock.run(5)
        ok(r.started == 5 && r.lacking == nil && asks() == ["E1"] && all(.downloading) == 1 && all(.queued) == 4, "一上来只问第一集，别的排着（\\(asks())，\\(all(.queued))）")
        await Clock.run(3600, until: { all(.done) == 5 })
        ok(all(.done) == 5 && asks() == ["E1", "E2", "E3", "E4", "E5"], "照先后一集接一集（\\(asks())）")
        ok(Precache.shared.items.values.allSatisfy { $0.series == season && $0.episode != nil }, "都记着是哪一季第几集")
        await Clock.run(5)
        ok(PrecacheNotice.sent == ["整部 剧 · 第 1 季 " + season], "一季只发一条通知（\\(PrecacheNotice.sent)）")

        // 锁屏睡着：系统下完手上这一集叫醒 App，下一集当场问好、整集排给系统，一集接一集下完整季。
        // 睡着时 App 里什么都不跑：叫醒那一次做完以后，只有系统手上的那些还在下
        World.reset()
        _ = Precache.shared.download(season: eps(1...4, 2 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        await Clock.run(6)
        UIApplication.asleep = true
        NotificationCenter.default.post(UIApplication.didEnterBackgroundNotification)
        await Clock.settle()
        var wakes = 0
        while wakes < 8, all(.done) < 4 {
            wakes += 1
            let handed = World.jobs.filter { !$0.over }
            guard !handed.isEmpty else { break }
            for j in handed {
                j.over = true
                let p = PrecacheFiles.parse(j.taskDescription)!, one = World.piece(j, p.id, ExternalCopy.Piece(p.rel)!)
                let n = one.size > 0 ? World.put(p.id, p.rel, one.size) : -1
                Precache.shared.finished(id: p.id, rel: p.rel, status: one.status, size: n, failed: n < 0, cancelled: false, from: j.url)
            }
            // 叫醒：结果交完，App 把该问的问好、该排的排上，就又睡了
            let from = Clock.now
            let t = Task { @MainActor in await Precache.shared.handleBackgroundWake(); wakesDone += 1 }
            await Clock.settle()
            Precache.shared.backgroundEventsDone()
            let n = wakes
            await Clock.run(1.5, until: { wakesDone == n })
            ok(wakesDone == n && Clock.now - from < 1.5, "第 \\(wakes) 次叫醒很快做完")
            await t.value
        }
        ok(all(.done) == 4 && wakes <= 6 && asks() == ["E1", "E2", "E3", "E4"], "锁屏以后一集接一集下完整季（叫醒 \\(wakes) 次，下完 \\(all(.done)) 集，问了 \\(asks())）")
        ok(UIApplication.awake.isEmpty, "向系统多要的时间都还了（\\(UIApplication.awake.count)）")

        // 点完马上锁屏：第一集还在问，问好了整集排给系统，不是只排两截
        World.reset()
        _ = Precache.shared.download(season: eps(1...2, 2 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        ok(!UIApplication.awake.isEmpty, "问着的时候向系统多要一点时间")
        UIApplication.asleep = true
        NotificationCenter.default.post(UIApplication.didEnterBackgroundNotification)
        await Clock.run(1)
        ok(World.jobs.filter { !$0.over }.count == 64 && UIApplication.awake.isEmpty, "点完就锁屏：这一集整个排给系统（\\(World.jobs.filter { !$0.over }.count) 截）")

        // 叫醒时那台服务器不回话：不赖着，三十秒之内做完
        World.reset()
        _ = Precache.shared.download(season: eps(1...2, 1 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        await Clock.run(3600, until: { all(.done) == 1 })
        Precache.shared.preparing.insert("不回话")
        let long = Clock.now, k = wakesDone
        let t = Task { @MainActor in await Precache.shared.handleBackgroundWake(); wakesDone += 1 }
        await Clock.run(60, until: { wakesDone > k })
        ok(wakesDone > k && Clock.now - long < 28, "叫醒最多做 27 秒（\\(Clock.now - long)）")
        await t.value

        // 中间重开 App：还是一次只问一集
        World.reset()
        _ = Precache.shared.download(season: eps(1...4, 1 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        await Clock.run(3)
        World.relaunch(); await Clock.run(4)
        ok(World.signs <= 1 && all(.queued) + all(.preparing) >= 3, "重开 App：没有一下子把排着的都问一遍（\\(World.signs) 次）")
        await Clock.run(3600, until: { all(.done) == 4 })
        ok(all(.done) == 4, "重开以后接着下完（\\(all(.done))）")

        // 排着的时候又点了别的一部：手上这集下完就轮到它
        World.reset()
        _ = Precache.shared.download(season: eps(1...3, 2 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        await Clock.run(5)
        _ = add("插队")
        await Clock.run(3600, until: { all(.done) == 4 })
        ok(asks() == ["E1", "插队", "E2", "E3"], "后点的那部排在下一个（\\(asks())）")

        // 第二集在服务器上没有了：标没下完，后面的照下
        World.reset()
        let l = eps(1...3, 1 << 30)
        World.remotes[path("E2")] = nil
        _ = Precache.shared.download(season: l, of: season, name: "剧 · 第 1 季", title: { $0.name })
        await Clock.run(6 * 3600, until: { all(.done) == 2 && all(.failed) == 1 })
        ok(all(.done) == 2 && asks() == ["E1", "E3"], "有一集没有了：别的照下（\\(asks())，没下完 \\(all(.failed))）")
        await Clock.run(5)
        ok(PrecacheNotice.sent.count == 1, "下不了的那集不等，还是只发一条（\\(PrecacheNotice.sent)）")

        // 下到一半移除了那台服务器（换了账户也是）：没下完，不说整季好了
        World.reset()
        _ = Precache.shared.download(season: eps(1...2, 4 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        await Clock.run(3600, until: { all(.done) == 1 && Precache.shared.items.values.contains { !$0.isWhole && $0.bytes > 0 } })
        Precache.shared.review(servers: []) { _, _ in nil }
        await Clock.run(5)
        ok(all(.done) == 1 && all(.failed) == 1 && PrecacheNotice.sent.isEmpty, "移除了服务器：不发「整季好了」（\\(PrecacheNotice.sent)，\\(all(.done))，\\(all(.failed))）")

        // 放得下几集下几集，说清楚到哪儿为止
        World.reset()
        let keep = World.space
        World.space = (free: 112 << 30, total: 1000 << 30)
        let tight = Precache.shared.download(season: eps(1...6, 4 << 30), of: season, name: "剧 · 第 1 季", title: { $0.name })
        ok(tight.started == 3 && tight.lacking?.file.ep == 4 && Precache.shared.items.count == 3, "空间只够三集：先下三集，说第 4 集放不下（\\(tight.started)，\\(tight.lacking?.file.ep ?? 0)）")
        World.space = keep

        // 几百集的一季：排上不卡
        World.reset()
        let many = eps(1...600, 1 << 20), clock = ContinuousClock.now
        let lot = Precache.shared.download(season: many, of: season, name: "剧 · 第 1 季", title: { $0.name })
        let took = clock.duration(to: .now)
        ok(lot.started == 600 && took < .seconds(3), "600 集一次排上（\\(took)）")
    }

    // 服务器移除了、服务器上没有了：下好的列出来、还放得了；没下完的停下
    World.reset()
    a = add("第 1 集", series: ExternalPath.season("nas", "剧", 1), episode: 1)
    let whole2 = await done(a), b = add("没下完", 8 << 30)
    await Clock.run(20)
    let c = add("刚点")
    Precache.shared.relink(videos: [Video(name: "x.mkv", path: "/x.mkv", size: 1)])
    ok(whole2 && Precache.shared.orphans.isEmpty && Precache.shared.items.count == 3, "片库刷新了：外接的不跟着判没有了")
    Precache.shared.review(servers: ["别的"]) { _, _ in nil }
    ok(Precache.shared.orphans.map(\\.id).sorted() == [a, b].sorted() && phase(a) == .done && phase(b) == .failed && phase(c) == nil, "服务器移除了：下好的还在，没下完的停下，还没开始的没了（\\(state(b))）")
    await Clock.run(60)
    ok(phase(b) == .failed && inside(a).count == 2, "不再去下，下好的不动")
    var asks: [String] = []
    Precache.shared.review(servers: ["nas"]) { p, s in asks.append(p + (s ?? "")); return nil }
    ok(asks.count == 2 && asks.contains(path("第 1 集") + ExternalPath.season("nas", "剧", 1)) && Precache.shared.orphans.count == 2, "说不准的照原来的")
    Precache.shared.review(servers: ["nas"]) { _, _ in false }
    ok(Precache.shared.orphans.isEmpty && phase(a) == .done, "加回来了：不再列")
    // 清单重收以后换了季：下载好的跟过去，别的不动
    Precache.shared.refile([path("第 1 集"): ExternalSpot(season: ExternalPath.season("nas", "剧", 202301), episode: 1, label: "2023-01-08"), path("没下过"): ExternalSpot(film: path("没下过"))])
    let moved = Precache.shared.item(path: path("第 1 集"))
    ok(moved?.series == ExternalPath.season("nas", "剧", 202301) && moved?.episode == 1 && moved?.label == "2023-01-08" && moved?.isWhole == true && Precache.shared.items.count == 2, "换了季：下好的那一集跟过去，还是下好的")
    Precache.shared.review(servers: ["nas"]) { p, _ in p == path("第 1 集") }
    World.relaunch()
    ok(Precache.shared.orphans.map(\\.id) == [a] && Precache.shared.item(path: path("第 1 集"))?.episode == 1 && Precache.shared.orphans[0].isWhole, "服务器上没有了：重开 App 也还列着，还是下好的")
  `, world]);
  {
    const dl = code('Cuven/UI/DetailDownload.swift'), en = JSON.parse(read('Shared/L10n/L10n.en.json'));
    ok(/if it\.isWhole \{ pill\(L\("播放"\)\) \{ play\(it\) \} \}/.test(cut(dl, 'struct GoneDownloads')), '片库里没有了的下载：下完了的放得了');
    const wd = code('Cuven/UI/WebDetail.swift'), menu = cut(wd, 'private var seasonMenu: some View');
    ok(/if DetailDownloadStarter\.offers\(file\) \{\s*Section \{\s*EpisodeDownloadItems\(/.test(wd) && /\.downloadBadge\(f\.path, inset: 10\)/.test(wd), '分集的菜单里有下载、卡上有角标：片库的、自己服务器上的都有');
    ok(/f\.isExternal \? ExternalStore\.shared\.hasOriginal\(f\.path\) : Precache\.canDownload\(f\.path\)/.test(cut(dl, 'static func offers(')), '能不能下：片库的看是不是 MKV，不去读下载到哪儿了');
    ok(/^ {12}SeasonDownloadItems\(/m.test(menu), '季菜单里「下载这一季」：不管是哪儿的剧');
    ok(/if offers \{ SeasonDownloadButton\([^\n]*\) \}\s*if [^\n]*\{ seasonMenu \}/.test(wd), '「剧集」那一行：下载钮在季菜单左边');
    for (const k of ['删除这一季的下载', '删除这一季的下载？', '这一季下载的几集会从这台 %@ 上移除。之后可以再次下载。']) ok(!!en[k], '有英文：' + k);
    for (const k of ['这一集会从这台 %@ 上移除。之后可以再次下载。', '下载这一集至少需要 %@ GB 可用空间。可前往「设置」>「通用」>「%@ 储存空间」清理后再试。', '这一集不支持下载，可以在线播放。']) ok(!!en[k], '有英文：' + k);
  }
};
