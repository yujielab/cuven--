import CoreGraphics
import Foundation
import ImageIO
import UIKit
import Vision

// MARK: - 片子自带的图形字幕（蓝光的 PGS）转成文字：所有设备的字幕菜单里都有
//
// 用户：「影片如果本身有携带字幕或内嵌字幕不用丢了」。蓝光原盘带的字幕是图（PGS），系统播放器只认文字字幕，以前一律丢掉
// （《捕风追影》自带 CHS 粤语 / CHS 国语 / CHT 国语 / CHT 粤语 / ENG 五条，全没了）。
// 服务器（Stream v25.15）只读字幕块，把每一句画成黑字白底的小图；这里在本机用 Vision 认出字（不是翻译，是片子自带的那几条），
// 传回去。之后所有设备的字幕菜单里都有这几条（「简体中文（粤语）」…），片子没有别的中文字幕时简体中文默认打开。
// · 什么时候：打开详情页、开始播放时 kick（后台做，不挡任何东西）；回到前台接着做上次没做完的
// · 一次只做一部：开始播放的那部先做（手上做到一半的停下，进度留着，做完这部再回去接着做）
// · 先做最要紧的一条（简体中文，和服务器默认打开的是同一条），做完马上传；剩下的几条再一起做
// · 怎么做：几条轨一起、一段一段地要（同一时刻的字幕块在文件里挨着，一次读完），4 段同时要；一段回来就认这一段的字
// · 认好的字随时存在本机：整部片 5 条要十几分钟，中途切出去、被系统停掉，下次从断的地方接着做，不从头来
//   （build 881 真机：要到第 12 分钟时切出去了，认好的全在内存里，一断就没了，一条也没传上去）
// · 服务器已经去掉了一样的图（k = 2：和上一句一样）；消失的那一刻（k = 0）是空的
// · 全部轨认完、传上去了（或者服务器说已经有了）：本机记 30 天，不再问
enum PGSText {
    /// playing：开始播放这一部（先做它）
    static func kick(path: String, playing: Bool = false) {
        guard !ExternalPath.isExternal(path), path.lowercased().hasSuffix(".mkv"), !DemoData.enabled else { return }
        Task.detached(priority: .utility) { await PGSRunner.shared.request(path, playing: playing) }
    }

    /// 回到前台：上次没做完的那部接着做
    static func appActive() {
        guard !DemoData.enabled else { return }
        Task.detached(priority: .utility) { await PGSRunner.shared.resumeLatest() }
    }

    /// 退到后台：正在认字的话向系统多要半分钟，手上这几段认完、存好
    @MainActor static func appBackground() {
        guard !DemoData.enabled else { return }
        let bg = PGSBackgroundTask()
        bg.id = UIApplication.shared.beginBackgroundTask(withName: "cuven-pgs") {
            MainActor.assumeIsolated { bg.end() }
        }
        Task {
            if await PGSRunner.shared.isBusy() {
                await PGSRunner.shared.saveNow()
                try? await Task.sleep(for: .seconds(25))
                await PGSRunner.shared.saveNow()
            }
            bg.end()
        }
    }
}

@MainActor
private final class PGSBackgroundTask {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

private actor PGSRunner {
    static let shared = PGSRunner()

    /// 正在做的那一部（一次只做一部）
    private var current: (path: String, task: Task<Void, Never>)?
    /// 手上这部停下 / 做完之后，按顺序接着做的
    private var queued: [String] = []
    private var job: PGSJob?
    private var dirty = false
    private var savedAt = Date.distantPast

    func isBusy() -> Bool { current != nil }

    func request(_ path: String, playing: Bool) {
        guard !PGSDone.has(path) else { return }
        guard let c = current else { start(path); return }
        // 手上有一部在做：只看片页不插队（下次打开、开始播放时再说）
        guard c.path != path, playing else { return }
        // 开始播放的这部先做：手上那部停下（进度存着），停好了就开始这部，做完再回去接着做那部
        queued.removeAll { $0 == path || $0 == c.path }
        queued.insert(contentsOf: [path, c.path], at: 0)
        if queued.count > 4 { queued.removeLast(queued.count - 4) }
        c.task.cancel()
    }

    func resumeLatest() {
        guard current == nil, let path = PGSStore.latestPending(maxAge: 7 * 86_400) else { return }
        if PGSDone.has(path) { PGSStore.remove(path); return }
        start(path)
    }

    func saveNow() {
        guard dirty, let job else { return }
        PGSStore.save(job)
        dirty = false
        savedAt = Date()
    }

    private func start(_ path: String) {
        let task = Task.detached(priority: .utility) {
            let done = await self.work(path)
            await self.finished(path, done: done)
        }
        current = (path, task)
    }

    private func finished(_ path: String, done: Bool) {
        if done {
            PGSDone.mark(path)
            PGSStore.remove(path)
        } else {
            saveNow()
        }
        guard current?.path == path else { return }
        current = nil
        job = nil
        dirty = false
        while !queued.isEmpty {
            let next = queued.removeFirst()
            if next != path, !PGSDone.has(next) { start(next); return }
        }
    }

    struct Ev: Sendable {
        let k: Int
        let text: String
    }

    struct WindowOut: Sendable {
        let t0: Int
        let t1: Int
        let upto: Int
        let ok: Bool
        let events: [Int: [Int: Ev]]
    }

    /// true = 这部片不用再管了（全传上去了，或者没有图形字幕 / 都已经有了）
    private func work(_ path: String) async -> Bool {
        guard let sign = try? await APIClient.shared.streamSign(path: path), let hls = sign.hls, hls.hasSuffix("master.m3u8") else { return false }
        let base = String(hls.dropLast("master.m3u8".count))
        guard let list = try? await APIClient.shared.pgsList(hls: base) else { return false }
        let need = (list.tracks ?? []).filter { ($0.have ?? 0) == 0 && $0.n > 0 }
        if need.isEmpty { return true }
        // 不知道片长就不做（服务器只收第一份：只认了开头几分钟的不能传上去）
        guard let dur = list.dur, dur > 0 else { return false }

        // 接上次存下的（同一条轨、同样多句的才接；别的设备已经传上去的轨不用再做）
        let saved = PGSStore.load(path)
        var j = PGSJob(path: path, touched: saved?.touched ?? Date().timeIntervalSince1970, dur: dur, tracks: [])
        j.tracks = need.map { t -> PGSTrack in
            if var old = saved?.tracks.first(where: { $0.num == t.num && $0.n == t.n && $0.k.count == t.n && $0.s.count == t.n }) {
                old.lang = t.lang ?? old.lang
                old.posted = false
                return old
            }
            return PGSTrack(num: t.num, n: t.n, lang: t.lang ?? "")
        }
        job = j
        dirty = true

        // 先做最要紧的一条，做完马上传；剩下的再一起做
        let order = j.tracks.sorted { (Self.rank($0.lang), $0.num) < (Self.rank($1.lang), $1.num) }.map(\.num)
        let passes = [Array(order.prefix(1)), Array(order.dropFirst())].filter { !$0.isEmpty }
        for nums in passes {
            if Task.isCancelled { return false }
            let (complete, asked) = await runPass(base: base, nums: nums)
            var posted = 0
            for num in nums where trackComplete(num) {
                if await post(base: base, num: num) { posted += 1 }
            }
            saveNow()
            Perf.log("pgs-text: tracks \(nums.map(String.init).joined(separator: ",")) · \(asked) windows · \(posted) posted\(complete ? "" : " (incomplete)")")
            if !complete || posted < nums.count { return false }
        }
        return true
    }

    /// 把这几条轨还没认的时间段一段一段要回来、认字
    private func runPass(base: String, nums: [Int]) async -> (complete: Bool, asked: Int) {
        let step = nums.count == 1 ? 120_000 : 60_000
        var queue = windows(nums: nums, step: step)
        if queue.isEmpty { return (true, 0) }
        var langs: [Int: [String]] = [:]
        for num in nums { langs[num] = Self.visionLangs(job?.tracks.first(where: { $0.num == num })?.lang ?? "") }
        let lg = langs
        var tries: [Int: Int] = [:]
        var gaveUp = false
        var asked = 0
        await withTaskGroup(of: WindowOut.self) { group in
            var inFlight = 0
            while true {
                while inFlight < 4, !queue.isEmpty, asked < 1500, !Task.isCancelled, !Self.tooHot {
                    let w = queue.removeFirst()
                    inFlight += 1
                    asked += 1
                    group.addTask { await Self.fetchAndRead(base: base, nums: nums, langs: lg, t0: w.t0, t1: w.t1) }
                }
                if inFlight == 0 {
                    if queue.isEmpty || asked >= 1500 || Task.isCancelled { break }
                    // 机身太烫：歇一会儿再开新的
                    try? await Task.sleep(for: .seconds(20))
                    continue
                }
                guard let r = await group.next() else { break }
                inFlight -= 1
                guard r.ok else {
                    // 要不到：排到后面再试，一共试 3 轮；还不行这次先放下（进度存着，下次接着做）
                    let n = (tries[r.t0] ?? 0) + 1
                    tries[r.t0] = n
                    if n < 3, !Task.isCancelled { queue.append((t0: r.t0, t1: r.t1)) } else { gaveUp = true }
                    continue
                }
                apply(r, nums: nums)
                if r.upto < r.t1 { queue.append((t0: r.upto, t1: r.t1)) }
                if dirty, Date().timeIntervalSince(savedAt) > 6 { saveNow() }
            }
        }
        let complete = !gaveUp && !Task.isCancelled && windows(nums: nums, step: step).isEmpty
        return (complete, asked)
    }

    private static var tooHot: Bool {
        let s = ProcessInfo.processInfo.thermalState
        return s == .serious || s == .critical
    }

    /// 一段回来了：记下这几条轨在这段里每一句认出的字，这段算做完
    private func apply(_ r: WindowOut, nums: [Int]) {
        guard var j = job else { return }
        for ti in j.tracks.indices where nums.contains(j.tracks[ti].num) {
            guard let evs = r.events[j.tracks[ti].num] else { continue }
            for (i, e) in evs where i >= 0 && i < j.tracks[ti].n {
                j.tracks[ti].k[i] = Int8(clamping: e.k)
                j.tracks[ti].s[i] = e.text
            }
            j.tracks[ti].cover(r.t0, r.upto)
        }
        j.touched = Date().timeIntervalSince1970
        job = j
        dirty = true
    }

    /// 这几条轨还没认的时间段（几条轨的并起来），切成一段一段
    private func windows(nums: [Int], step: Int) -> [(t0: Int, t1: Int)] {
        guard let j = job else { return [] }
        let end = j.dur + 120_000
        var gaps: [(Int, Int)] = []
        for t in j.tracks where nums.contains(t.num) { gaps += t.gaps(end: end) }
        gaps.sort { $0.0 < $1.0 }
        var merged: [(Int, Int)] = []
        for g in gaps {
            if let last = merged.last, g.0 <= last.1 { merged[merged.count - 1].1 = max(last.1, g.1) } else { merged.append(g) }
        }
        var out: [(t0: Int, t1: Int)] = []
        for (a, b) in merged {
            var t = a
            while t < b {
                out.append((t0: t, t1: min(t + step, b)))
                t += step
            }
        }
        return out
    }

    private func trackComplete(_ num: Int) -> Bool {
        guard let j = job, let t = j.tracks.first(where: { $0.num == num }) else { return false }
        return t.gaps(end: j.dur + 120_000).isEmpty
    }

    /// 一条轨认完了：按顺序排成一句一句传上去（k = 2 跟上一句；消失的那一刻是空的）。true = 这条不用再管了
    private func post(base: String, num: Int) async -> Bool {
        guard let j = job, let ti = j.tracks.firstIndex(where: { $0.num == num }) else { return false }
        let t = j.tracks[ti]
        if t.posted { return true }
        var lines = [String](repeating: "", count: t.n)
        var last = ""
        for i in 0..<t.n {
            switch t.k[i] {
            case 1: lines[i] = t.s[i]; last = t.s[i]
            case 2: lines[i] = last
            default: last = ""
            }
        }
        // 一句都没认出来（这台设备认不了这种字）：不传，这台也不再试
        var ok = !lines.contains(where: { !$0.isEmpty })
        if !ok {
            do {
                try await APIClient.shared.pgsPost(hls: base, track: num, lines: lines)
                ok = true
            } catch let APIError.http(code, _) where code == 404 {
                ok = true       // 服务器上已经没有这条轨了
            } catch {}
        }
        if ok, job?.tracks.indices.contains(ti) == true {
            job?.tracks[ti].posted = true
            dirty = true
        }
        return ok
    }

    /// 先做哪条：简体中文 → 繁体中文 → 其他中文 → 英文 → 其他（同一类按轨道号）
    private static func rank(_ lang: String) -> Int {
        switch lang {
        case "zh-Hans": return 0
        case "zh-Hant": return 1
        case "zh", "yue": return 2
        case "en": return 3
        default: return 4
        }
    }

    /// 要一段、认这一段里的字（要不到隔 3 秒再试一次）
    private static func fetchAndRead(base: String, nums: [Int], langs: [Int: [String]], t0: Int, t1: Int) async -> WindowOut {
        let fail = WindowOut(t0: t0, t1: t1, upto: t1, ok: false, events: [:])
        var got: APIClient.PGSWindow?
        for attempt in 0..<2 {
            if Task.isCancelled { return fail }
            if let w = try? await APIClient.shared.pgsWindow(hls: base, tracks: nums, t0: t0, t1: t1) { got = w; break }
            if attempt == 0 { try? await Task.sleep(for: .seconds(3)) }
        }
        guard let got, let tracks = got.tracks else { return fail }
        var events: [Int: [Int: Ev]] = [:]
        for (key, evs) in tracks {
            guard let num = Int(key), nums.contains(num) else { continue }
            let lg = langs[num] ?? ["en-US"]
            var m: [Int: Ev] = [:]
            for e in evs {
                if Task.isCancelled { return fail }
                if e.k == 1, let png = e.png { m[e.i] = Ev(k: 1, text: recognize(png, langs: lg)) }
                else { m[e.i] = Ev(k: e.k == 2 ? 2 : 0, text: "") }
            }
            events[num] = m
        }
        return WindowOut(t0: t0, t1: t1, upto: max(t0 + 1, got.upto ?? t1), ok: true, events: events)
    }

    /// 认一张字幕图：从上到下一行一行，同一行的从左到右接起来（中文、日文、韩文不加空格）
    private static func recognize(_ b64: String, langs: [String]) -> String {
        guard let data = Data(base64Encoded: b64),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return "" }
        // 服务器给的是 1 位灰度图：先画成 8 位，Vision 认得稳
        let w = raw.width, h = raw.height
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return "" }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(raw, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let img = ctx.makeImage() else { return "" }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = langs
        let handler = VNImageRequestHandler(cgImage: img, orientation: .up, options: [:])
        guard (try? handler.perform([req])) != nil, let obs = req.results, !obs.isEmpty else { return "" }
        let sorted = obs.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        var rows: [[VNRecognizedTextObservation]] = []
        for o in sorted {
            if let ref = rows.last?.first, abs(ref.boundingBox.midY - o.boundingBox.midY) < ref.boundingBox.height * 0.5 {
                rows[rows.count - 1].append(o)
            } else {
                rows.append([o])
            }
        }
        let cjk = langs.first.map { $0.hasPrefix("zh") || $0.hasPrefix("ja") || $0.hasPrefix("ko") || $0.hasPrefix("yue") } ?? false
        return rows.map { row in
            row.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: cjk ? "" : " ")
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    /// 轨道的语言 → Vision 认字用的语言（排在前面的优先）
    private static func visionLangs(_ lang: String) -> [String] {
        switch lang {
        case "zh-Hans": return ["zh-Hans", "en-US"]
        case "zh-Hant": return ["zh-Hant", "en-US"]
        case "zh", "yue": return ["zh-Hant", "zh-Hans", "en-US"]
        case "ja": return ["ja-JP", "en-US"]
        case "ko": return ["ko-KR", "en-US"]
        default:
            let base = lang.split(separator: "-").first.map(String.init) ?? lang
            let map = ["en": "en-US", "fr": "fr-FR", "de": "de-DE", "es": "es-ES", "it": "it-IT", "pt": "pt-BR",
                       "ru": "ru-RU", "uk": "uk-UA", "th": "th-TH", "vi": "vi-VT", "ar": "ar-SA"]
            return [map[base] ?? "en-US"]
        }
    }
}

// MARK: - 做到一半的进度（本机缓存目录，一部片一个文件）

private struct PGSJob: Codable {
    var path: String
    var touched: Double
    /// 片长（毫秒）
    var dur: Int
    var tracks: [PGSTrack]
}

private struct PGSTrack: Codable {
    var num: Int
    var n: Int
    var lang: String
    /// 每一句：-1 还没认，0 这一刻没字，1 有字（在 s 里），2 和上一句一样
    var k: [Int8]
    var s: [String]
    /// 已经认完的时间段（毫秒，[从, 到)，排好序、不重叠）
    var covered: [[Int]] = []
    var posted = false

    init(num: Int, n: Int, lang: String) {
        self.num = num
        self.n = n
        self.lang = lang
        k = [Int8](repeating: -1, count: n)
        s = [String](repeating: "", count: n)
    }

    mutating func cover(_ a: Int, _ b: Int) {
        guard b > a else { return }
        var lo = a, hi = b
        var out: [[Int]] = []
        for iv in covered where iv.count == 2 {
            if iv[1] < lo || iv[0] > hi { out.append(iv) } else { lo = min(lo, iv[0]); hi = max(hi, iv[1]) }
        }
        out.append([lo, hi])
        covered = out.sorted { $0[0] < $1[0] }
    }

    func gaps(end: Int) -> [(Int, Int)] {
        var res: [(Int, Int)] = []
        var at = 0
        for iv in covered where iv.count == 2 {
            if iv[0] > at { res.append((at, min(iv[0], end))) }
            at = max(at, iv[1])
            if at >= end { break }
        }
        if at < end { res.append((at, end)) }
        return res.filter { $0.1 > $0.0 }
    }
}

private enum PGSStore {
    static var dir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("pgs-text", isDirectory: true)
    }

    /// 文件名：路径的 FNV-1a 64（每次启动都一样）
    static func file(_ path: String) -> URL {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return dir.appendingPathComponent(String(h, radix: 16) + ".json")
    }

    static func load(_ path: String) -> PGSJob? {
        guard let data = try? Data(contentsOf: file(path)), let j = try? JSONDecoder().decode(PGSJob.self, from: data), j.path == path else { return nil }
        return j
    }

    static func save(_ j: PGSJob) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(j) else { return }
        try? data.write(to: file(j.path), options: .atomic)
    }

    static func remove(_ path: String) {
        try? FileManager.default.removeItem(at: file(path))
    }

    /// 最近做过、还没做完的那部；一周没动过的顺手删掉
    static func latestPending(maxAge: Double) -> String? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        var best: (url: URL, at: Date)?
        for u in urls where u.pathExtension == "json" {
            let at = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(at) > maxAge { try? fm.removeItem(at: u); continue }
            if best.map({ at > $0.at }) ?? true { best = (u, at) }
        }
        guard let best, let data = try? Data(contentsOf: best.url), let j = try? JSONDecoder().decode(PGSJob.self, from: data) else { return nil }
        return j.path
    }
}

/// 图形字幕都认完、传上去了的片子（路径 → 记下的时间），30 天内不再问，最多记 2000 部
private enum PGSDone {
    static let key = "pgs-text.v1"
    static let ttl: Double = 30 * 86_400
    static let cap = 2000

    static func has(_ path: String) -> Bool {
        guard let d = UserDefaults.standard.dictionary(forKey: key) as? [String: Double], let t = d[path] else { return false }
        return Date().timeIntervalSince1970 - t < ttl
    }

    static func mark(_ path: String) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
        d[path] = Date().timeIntervalSince1970
        if d.count > cap {
            for k in d.sorted(by: { $0.value < $1.value }).prefix(d.count - cap).map(\.key) { d.removeValue(forKey: k) }
        }
        UserDefaults.standard.set(d, forKey: key)
    }
}
