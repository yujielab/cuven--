// 下载和没网时播放：缺着几段不打对勾、服务器出错过去以后自己补上、没网 / 低数据模式 / 手机满了不空转
// Precache.swift 里整个 Precache 类原样剪出来跑（只把系统的几样换成假的：钟、后台下载、网络、可用空间）。钟是假的：下几个小时的片子一下子跑完
export default ({ code, cut, ok, swift }) => {
  const pc = code('Cuven/Core/Precache.swift');

  // 剪下来的类：访问级别去掉（测试要看里面的）、单例换成能重来的、睡觉用假的钟
  const open = s => s.replace(/\b(file)?private(\(set\))? /g, '').replace(/@ObservationIgnored /g, '');
  const engine = open(cut(pc, 'final class Precache {'))
    .replace('static let shared = Precache()', 'static var shared = Precache()')
    // App 里 @Observable 把它变成算出来的属性：这里照样
    .replace('var items: [String: Item] = [:]', 'var kept: [String: Item] = [:]\n    var items: [String: Item] { get { kept } set { kept = newValue } }')
    .replace(/Task\.sleep\(nanoseconds:/g, 'Clock.sleep(nanoseconds:')
    .replace(/Task\.detached\(priority: \.utility\)/g, 'Task')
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
    static var asked: [(at: Double, id: String, rel: String)] = []
    static var signs = 0, jobs: [Job] = [], lies = 0
    static var online: Bool { get { NetworkAuto.shared.currentPath?.online != false } set {
        NetworkAuto.shared.currentPath = NetworkPath(online: newValue, kind: .wifi, expensive: false, constrained: false)
        if newValue { for j in jobs where !j.over { j.go() } }
    } }
    static func reset() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Clock.timers = []; films = [:]; reply = { _, _ in 200 }; hls = { "/hls/" + $0 + "/" }
        asked = []; signs = 0; jobs = []; lies = 0; ticked = []; space = (900 << 30, 1000 << 30)
        online = true
        NotificationCenter.default.handlers = []; UserDefaults.standard.d = [:]; PrecacheServer.shared.upstream = [:]
        Precache.shared = Precache()
    }
    /// 关掉 App 再开（记录存着，别的从头来）
    static func relaunch() {
        Precache.shared.save()
        Clock.timers = []; jobs = []; asked = []; signs = 0
        NotificationCenter.default.handlers = []; PrecacheServer.shared.upstream = [:]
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
        guard let f = films[id] else { return [] }
        return (f.audio ? ["v", "t0"] : ["v"]).flatMap { k in ["\\(f.idh)/\\(k).mp4"] + (0..<f.segs).map { "\\(f.idh)/\\(k)/\\($0).m4s" } }
            .filter { PrecacheFiles.size(PrecacheFiles.file(id, $0)) <= 0 }
    }
    static func put(_ id: String, _ rel: String) -> Int64 {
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
    @MainActor func go() {
        guard !going, !over, World.online, let p = PrecacheFiles.parse(taskDescription) else { return }
        going = true
        Clock.after(2) {
            guard !self.over else { return }
            guard World.online else { self.going = false; return }
            self.over = true
            let s = World.reply(p.id, p.rel)
            let n = s == 200 && World.space.free > 4 << 30 && FileManager.default.fileExists(atPath: PrecacheFiles.dir(p.id).path) ? World.put(p.id, p.rel) : -1
            Precache.shared.finished(id: p.id, rel: p.rel, status: s, size: n, failed: n < 0, cancelled: false)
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
@MainActor final class URLSession {
    static let shared = URLSession()
    init() {}
    init(configuration: URLSessionConfiguration, delegate: PrecacheSessionDelegate, delegateQueue: OperationQueue?) {}
    func downloadTask(with r: URLRequest) -> Job { Job() }
    func getAllTasks(_ f: @escaping ([Job]) -> Void) { f(World.jobs.filter { !$0.over }) }
    /// 播放列表：地址是 https://测试/hls/<编号>/<文件>
    func data(for r: URLRequest) async throws -> (Data, URLResponse) {
        let p = r.url!.path.split(separator: "/", maxSplits: 2).map(String.init), rel = p[2]
        World.asked.append((Clock.now, p[1], rel))
        guard World.online else { throw Unreachable() }
        await Clock.wait(0.2)
        let s = World.reply(p[1], rel)
        return (Data((s == 200 ? World.text(p[1], rel) : nil)?.utf8 ?? "".utf8), HTTPURLResponse(s))
    }
}
struct StreamSign { var hls: String? }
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
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var currentPath: NetworkPath?, last: NetworkCheck? }
enum NetworkSpeed { static let current = 100 }
enum DemoData { static let enabled = false }
enum AutoDownload { static var enabled: Bool { UserDefaults.standard.object(forKey: "auto") as? Bool ?? true } }
enum Perf { static func log(_ s: String) {} }
enum FileName { static func title(_ s: String) -> String { s } }
enum PrecacheNotice { static func requestPermission() {}; static func install() {}; static func ready(id: String, title: String) {} }
@MainActor final class PrecacheServer {
    static let shared = PrecacheServer()
    var upstream: [String: URL] = [:]
    func setUpstream(id: String, base: URL) { upstream[id] = base }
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
enum UIApplication {
    static let didEnterBackgroundNotification = NotificationCenter.Name(n: "bg"), willEnterForegroundNotification = NotificationCenter.Name(n: "fg")
}
${files}
${cut(pc, 'enum PrecacheHLS {')}
${cut(pc, 'enum PrecacheCheck {')}
${cut(pc, 'struct PrecacheScan')}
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
  swift.push([null, `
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
  `, world]);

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

    // 下好的在放、服务器连不上：还是下好的（以前一放就变回「正在下载」）
    World.reset()
    b = download("在放")
    await Clock.run(600, until: { phase(b) == .done })
    World.relaunch()
    World.reply = { _, _ in 503 }
    _ = await Precache.shared.playbackURL(path: "/在放.mkv", upstreamMaster: URL(string: "https://example.com/hls/\\(b)/master.m3u8")!)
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
    ok(await Precache.shared.offlinePlaybackURL(path: "/在放.mkv") != nil, "没网：下好的放得出来")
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
    _ = await Precache.shared.playbackURL(path: "/边下边放.mkv", upstreamMaster: URL(string: "https://example.com/hls/\\(a)/master.m3u8")!)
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
};
