// 只在 Mac 上：本机出来的地址交给系统的播放器（AVPlayer）放，和 App 里一样。不开界面：
// 画面从 AVPlayerItemVideoOutput 拿，字幕从 AVPlayerItemLegibleOutput 拿，跳到哪儿、换哪条音轨由 tests/external.mjs 说
#if canImport(AVFoundation)
import AVFoundation
import CoreText
import CoreVideo
import Vision

/// 这台机器上 Vision 认不认得了字：画一行字让它认。认不了时说清楚是什么错（没有显卡、神经引擎的虚拟机上可能不行），
/// 不然图形字幕那几项只看得到「一条都没有」。cpu：只用处理器再试一次
enum Eyes {
    static func check() -> [String: Any] {
        let w = 640, h = 120, font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 48, nil)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return ["error": "no context"] }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.textPosition = CGPoint(x: 24, y: 40)
        let line = NSAttributedString(string: "今天的天气很好 Hello", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        CTLineDraw(CTLineCreateWithAttributedString(line), ctx)
        guard let image = ctx.makeImage() else { return ["error": "no image"] }
        func read(cpu: Bool) -> String {
            let r = VNRecognizeTextRequest()
            r.recognitionLevel = .accurate
            r.recognitionLanguages = ["zh-Hans", "en-US"]
            if cpu, let list = try? r.supportedComputeStageDevices {
                for (stage, devices) in list {
                    for d in devices { if case .cpu = d { r.setComputeDevice(d, for: stage) } }
                }
            }
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([r])
                return "ok " + (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
            } catch { return "\(error)" }
        }
        return ["plain": read(cpu: false), "cpu": read(cpu: true)]
    }
}

@MainActor
final class Screening: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    private let player = AVPlayer(), item: AVPlayerItem
    private let video = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    private let texts = AVPlayerItemLegibleOutput()
    private var said: [[Any]] = []

    private init(_ url: URL) {
        item = AVPlayerItem(asset: AVURLAsset(url: url))
        super.init()
        item.add(video)
        texts.suppressesPlayerRendering = true
        texts.setDelegate(self, queue: .main)
        item.add(texts)
        player.replaceCurrentItem(with: item)
    }

    nonisolated func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                                   nativeSampleBuffers: [Any], forItemTime t: CMTime) {
        let s = strings.map(\.string).joined(separator: "\n"), at = t.seconds
        MainActor.assumeIsolated { if !s.isEmpty { said.append([Self.tidy(at), s]) } }
    }

    private nonisolated static func tidy(_ x: Double) -> Double { x.isFinite ? (x * 1000).rounded() / 1000 : -1 }

    /// c：url；steps：[{ seek, audio, subtitle, play }]，一步步来：换成这种语言的音轨、字幕，跳到 seek，放 play 秒。回每一步的结果
    static func run(_ c: [String: Any]) async -> [String: Any] {
        guard let u = URL(string: c["url"] as? String ?? "") else { return ["error": "url"] }
        let s = Screening(u), t0 = Date()
        defer { s.player.replaceCurrentItem(with: nil) }
        while s.item.status == .unknown, Date().timeIntervalSince(t0) < 30 { await nap(0.02) }
        var out: [String: Any] = ["ready": s.item.status == .readyToPlay, "after": tidy(Date().timeIntervalSince(t0)), "hdr": AVPlayer.eligibleForHDRPlayback]
        guard s.item.status == .readyToPlay else { return out.merging(s.trouble()) { a, _ in a } }
        out["duration"] = tidy(s.item.duration.seconds)
        let audible = try? await s.item.asset.loadMediaSelectionGroup(for: .audible), legible = try? await s.item.asset.loadMediaSelectionGroup(for: .legible)
        func list(_ g: AVMediaSelectionGroup?) -> [[String: Any]] {
            (g?.options ?? []).map { ["name": $0.displayName(with: Locale(identifier: "zh-Hans")), "plain": $0.displayName, "lang": $0.extendedLanguageTag ?? "", "playable": $0.isPlayable, "default": $0 == g?.defaultOption,
                                          "forced": $0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)] }
        }
        out["audible"] = list(audible)
        out["legible"] = list(legible)
        var steps: [[String: Any]] = []
        for step in c["steps"] as? [[String: Any]] ?? [] {
            for (key, group) in [("audio", audible), ("subtitle", legible)] {
                guard let l = step[key] as? String, let g = group, let o = g.options.first(where: { ($0.extendedLanguageTag ?? "").hasPrefix(l) && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }) else { continue }
                s.item.select(o, in: g)
            }
            var one: [String: Any] = [:]
            if let to = step["seek"] as? Double {
                let a = Date()
                one["sought"] = await s.player.seek(to: CMTime(seconds: to, preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
                one["seekTook"] = tidy(Date().timeIntervalSince(a))
            }
            steps.append(one.merging(await s.play(step["play"] as? Double ?? 2)) { a, _ in a })
        }
        out["steps"] = steps
        out["size"] = [Int(s.item.presentationSize.width), Int(s.item.presentationSize.height)]
        s.player.pause()
        return out.merging(s.trouble()) { a, _ in a }
    }

    private static func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    /// 放这么多秒（最多等 15 秒加两倍的时间）：走到哪儿了、拿到几幅不一样的画面、说了哪些话
    private func play(_ seconds: Double) async -> [String: Any] {
        said = []
        let from = item.currentTime().seconds, t0 = Date()
        var frames = 0, seen = Set<Int>(), busiest = 0.0
        player.play()
        while item.currentTime().seconds < from + seconds, item.status != .failed, Date().timeIntervalSince(t0) < 15 + seconds * 2 {
            let now = item.currentTime()
            if video.hasNewPixelBuffer(forItemTime: now), let b = video.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) {
                frames += 1
                let (mark, spread) = Self.look(b)
                seen.insert(mark)
                busiest = max(busiest, spread)
            }
            await Self.nap(0.015)
        }
        player.pause()
        return ["from": Self.tidy(from), "to": Self.tidy(item.currentTime().seconds), "took": Self.tidy(Date().timeIntervalSince(t0)),
                "frames": frames, "different": seen.count, "spread": Self.tidy(busiest), "said": said]
    }

    /// 一幅画面：隔几个点取一个，算个记号，和亮度散得有多开（全黑、全绿的是 0）
    private static func look(_ b: CVPixelBuffer) -> (Int, Double) {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(b) else { return (0, 0) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
        var hash = 5381, sum = 0.0, squares = 0.0, n = 0.0
        for y in stride(from: h / 32, to: h, by: max(1, h / 16)) {
            for x in stride(from: w / 48, to: w, by: max(1, w / 24)) {
                let p = base.advanced(by: y * row + x * 4).assumingMemoryBound(to: UInt8.self)
                let v = Double(p[0]) + Double(p[1]) + Double(p[2])
                hash = (hash &* 33) ^ Int(v)
                sum += v; squares += v * v; n += 1
            }
        }
        let mean = sum / n
        return (hash, (squares / n - mean * mean).squareRoot())
    }

    private func trouble() -> [String: Any] {
        var o: [String: Any] = [:]
        if let e = item.error as NSError? {
            let under = (e.userInfo[NSUnderlyingErrorKey] as? NSError).map { " ← \($0.domain) \($0.code)" } ?? ""
            o["error"] = "\(e.domain) \(e.code)\(under)"
        }
        o["errors"] = (item.errorLog()?.events ?? []).map { "\($0.errorStatusCode) \($0.errorDomain) \($0.errorComment ?? "") \($0.uri ?? "")" }
        o["stalls"] = (item.accessLog()?.events ?? []).map { max(0, $0.numberOfStalls) }.reduce(0, +)
        return o
    }
}
#endif
