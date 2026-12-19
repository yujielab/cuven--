import CoreGraphics
import Foundation
import ImageIO
import Vision

// MARK: - 片子自带的图形字幕（蓝光的 PGS）转成文字：所有设备的字幕菜单里都有
//
// 用户：「影片如果本身有携带字幕或内嵌字幕不用丢了」。蓝光原盘带的字幕是图（PGS），系统播放器只认文字字幕，以前一律丢掉
// （《捕风追影》自带 CHS 粤语 / CHS 国语 / CHT 国语 / CHT 粤语 / ENG 五条，全没了）。
// 服务器（Stream v25.15）只读字幕块，把每一句画成黑字白底的小图；这里在本机用 Vision 认出字（不是翻译，是片子自带的那几条），
// 传回去。之后所有设备的字幕菜单里都有这几条（「简体中文（粤语）」…），片子没有别的中文字幕时简体中文默认打开。
// · 什么时候：打开详情页、开始播放时 kick（后台做，不挡任何东西）；同一部片同一时间只做一次
// · 怎么做：几条轨一起、60 秒一段地要（同一时刻的字幕块在文件里挨着，一次读完），4 段同时要；一段回来就认这一段的字
// · 服务器已经去掉了一样的图（k = 2：和上一句一样）；消失的那一刻（k = 0）是空的
// · 全部轨认完、传上去了（或者服务器说已经有了）：本机记 30 天，不再问
enum PGSText {
    static func kick(path: String) {
        guard path.lowercased().hasSuffix(".mkv") else { return }
        Task.detached(priority: .utility) { await PGSRunner.shared.run(path) }
    }
}

private actor PGSRunner {
    static let shared = PGSRunner()
    private var running: Set<String> = []

    func run(_ path: String) async {
        guard !DemoData.enabled, !running.contains(path), !PGSDone.has(path) else { return }
        running.insert(path)
        defer { running.remove(path) }
        if await Self.work(path) { PGSDone.mark(path) }
    }

    struct Ev: Sendable {
        let k: Int
        let text: String
    }

    struct WindowOut: Sendable {
        let t1: Int
        let upto: Int
        let ok: Bool
        let events: [Int: [Int: Ev]]
    }

    /// true = 这部片不用再管了（认完传上去了，或者没有图形字幕 / 都已经有了）
    private static func work(_ path: String) async -> Bool {
        guard let sign = try? await APIClient.shared.streamSign(path: path), let hls = sign.hls, hls.hasSuffix("master.m3u8") else { return false }
        let base = String(hls.dropLast("master.m3u8".count))
        guard let list = try? await APIClient.shared.pgsList(hls: base) else { return false }
        let need = (list.tracks ?? []).filter { ($0.have ?? 0) == 0 && $0.n > 0 }
        if need.isEmpty { return true }
        let nums = need.map(\.num)
        var langs: [Int: [String]] = [:]
        for t in need { langs[t.num] = visionLangs(t.lang ?? "") }
        let dur = max(0, list.dur ?? 0)

        // 60 秒一段，4 段同时要；服务器一次读不完（upto 没到 t1）就把剩下的那截排回去
        var queue: [(t0: Int, t1: Int)] = stride(from: 0, to: dur + 120_000, by: 60_000).map { (t0: $0, t1: $0 + 60_000) }
        var results: [Int: [Int: Ev]] = [:]
        var failed = false
        var asked = 0
        await withTaskGroup(of: WindowOut.self) { group in
            var inFlight = 0
            while !queue.isEmpty || inFlight > 0 {
                while inFlight < 4, !queue.isEmpty, asked < 2000 {
                    let w = queue.removeFirst()
                    inFlight += 1
                    asked += 1
                    group.addTask { await fetchAndRead(base: base, nums: nums, langs: langs, t0: w.t0, t1: w.t1) }
                }
                guard let r = await group.next() else { break }
                inFlight -= 1
                guard r.ok else { failed = true; continue }
                if r.upto < r.t1 { queue.append((t0: r.upto, t1: r.t1)) }
                for (num, evs) in r.events { results[num, default: [:]].merge(evs) { a, _ in a } }
            }
        }
        if failed { return false }

        // 每条轨按顺序排成一句一句：k = 2 跟上一句；消失的那一刻是空的
        var allDone = true
        for t in need {
            let evs = results[t.num] ?? [:]
            var lines = [String](repeating: "", count: t.n)
            var last = ""
            for i in 0..<t.n {
                guard let e = evs[i] else { last = ""; continue }
                switch e.k {
                case 1: lines[i] = e.text; last = e.text
                case 2: lines[i] = last
                default: last = ""
                }
            }
            guard lines.contains(where: { !$0.isEmpty }) else { allDone = false; continue }
            do { try await APIClient.shared.pgsPost(hls: base, track: t.num, lines: lines) }
            catch { allDone = false }
        }
        Perf.log("pgs-text: \(need.count) tracks, \(asked) windows\(allDone ? "" : " (incomplete)")")
        return allDone
    }

    /// 要一段、认这一段里的字（要不到重试两次）
    private static func fetchAndRead(base: String, nums: [Int], langs: [Int: [String]], t0: Int, t1: Int) async -> WindowOut {
        var got: APIClient.PGSWindow?
        for attempt in 0..<3 {
            if let w = try? await APIClient.shared.pgsWindow(hls: base, tracks: nums, t0: t0, t1: t1) { got = w; break }
            try? await Task.sleep(for: .seconds(Double(2 << attempt)))
        }
        guard let got, let tracks = got.tracks else { return WindowOut(t1: t1, upto: t1, ok: false, events: [:]) }
        var events: [Int: [Int: Ev]] = [:]
        for (key, evs) in tracks {
            guard let num = Int(key) else { continue }
            let lg = langs[num] ?? ["en-US"]
            var m: [Int: Ev] = [:]
            for e in evs {
                if e.k == 1, let png = e.png { m[e.i] = Ev(k: 1, text: recognize(png, langs: lg)) }
                else { m[e.i] = Ev(k: e.k == 2 ? 2 : 0, text: "") }
            }
            events[num] = m
        }
        return WindowOut(t1: t1, upto: max(t0 + 1, got.upto ?? t1), ok: true, events: events)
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
