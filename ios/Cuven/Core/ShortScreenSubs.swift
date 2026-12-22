import AVFoundation
import CoreImage
import Foundation
import Observation
import QuartzCore
import Vision

/// 烧在画面里的字幕的翻译（用户要求 2026-12-16：翻译字幕上线以后真机截图「没有翻译」——那部剧的英文字幕是烧在画面里的，
/// 没有字幕文件，按文件翻的那条路用不上；接着「用算法抵消字幕延迟」）。
/// 2026-12-17 用户要求不要用画面识别（「给我改回去」），这一层拿掉了；2026-12-19 用户说「翻译按钮消失」，选了「点了才认画面」：
/// 默认不认、不取帧，看剧时点了「翻译」才开（ShortWatchView 的 screenOn），离开那一页就停。电影不用这个。
///
/// 抵消延迟：预读。另开一个静音、不显示的播放器，放同一个地址，跑在正在放的前面 2.5 秒（取最低的清晰度，省流量）。
/// 从它的画面认下面 45% 那块的字（Vision，本机），挑居中、够大的几行连成一句，记成时间轴——这一句从第几秒到第几秒；
/// 新的一句一认出来就交给系统的翻译（ShortWatchView 的 translationTask，本机）。认字、翻译加起来零点几秒，
/// 2.5 秒绰绰有余：放到那一秒时译文早就好了，跟着原文同时出、同时收（起止按两次取帧的中点算，误差几十毫秒）。
/// 预读那个没跑到前面的时候（刚开始、拖了进度条、网慢），退回认正在放的那一帧（会晚零点几秒）。
/// · 原文是什么语言：默认英语（用户要求「自动默认为英语翻译」——交给系统自己认的话，短短一句它常认不出，每句都弹「无法自动检测语言」）；
///   接连两句都有把握认成别的语言（比如繁体中文）才换过去
/// · 认出来的已经是选的语言（比如画面里本来就是中文字幕）：接连 3 次这样，这一集就不再认了、预读也停（省电）
/// · 好一阵认不出字（没有字幕的片段）：放慢取帧，认出字再加快
/// · 代价：视频多下一份（尽量是最低清晰度）、多解一路码、多认字，费一点电和流量
@MainActor
@Observable
final class ShortScreenSubs {
    static let shared = ShortScreenSubs()

    /// 现在画面上那句（原文）、译文、原文在画面里的位置（归一化，原点在左上）
    private(set) var original: String?
    private(set) var translated: String?
    private(set) var box: CGRect?
    /// 原文按什么语言翻（默认英语）；认出第一句要翻的字以后才要翻译会话（没字幕的剧不去问系统下载语言包）
    private(set) var source = ShortTranslate.english
    private(set) var wantsSession = false
    /// 认了几句都已经是选的语言（画面里本来就是中文字幕）：这一集不再认了（看剧页据此关掉、说一声）
    private(set) var alreadyTarget = false

    /// 正在认（点了「翻译」以后）
    var running: Bool { scanLoop != nil }

    /// 时间轴上的一句：媒体时间 start 到 end 秒画面里是这句（end 是 nil：还没认到它结束）
    private struct Entry {
        var start: Double
        var end: Double?
        let text: String
        var box: CGRect
    }

    /// 预读跑在前面多少秒（媒体时间）
    static let lead = 2.5

    private let reader: AVPlayer = {
        let p = AVPlayer()
        p.isMuted = true
        p.allowsExternalPlayback = false
        p.preventsDisplaySleepDuringVideoPlayback = false
        return p
    }()
    @ObservationIgnored private var readerOutput: AVPlayerItemVideoOutput?
    @ObservationIgnored private var readerURL: URL?
    @ObservationIgnored private var timeline: [Entry] = []
    /// 时间轴里还没结束的那一句、认到了第几秒（媒体时间）、上一次没认出字是第几秒
    @ObservationIgnored private var open: Int?
    @ObservationIgnored private var scanned = -1.0
    @ObservationIgnored private var missAt: Double?
    @ObservationIgnored private var misses = 0
    @ObservationIgnored private var lastMain = 0.0

    @ObservationIgnored private var scanLoop: Task<Void, Never>?
    @ObservationIgnored private var showLoop: Task<Void, Never>?
    @ObservationIgnored private var requests: AsyncStream<String>.Continuation?
    @ObservationIgnored private var cache: [String: String] = [:]
    @ObservationIgnored private var target: Locale.Language?
    @ObservationIgnored private var episodeKey = ""
    @ObservationIgnored private var dramaKey = ""
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var candidate: Locale.Language?
    @ObservationIgnored private var candidateHits = 0
    @ObservationIgnored private var sameLanguage = 0
    @ObservationIgnored private var done = false

    /// 翻译那边每开一个会话，就从这儿领一条新的请求流（一句原文一个请求）
    func makeRequests() -> AsyncStream<String> {
        requests?.finish()
        let (stream, cont) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(8))
        requests = cont
        // 会话开起来之前认出来的那几句
        for t in pending where cache[t] == nil { cont.yield(t) }
        pending = []
        return stream
    }

    /// 翻好了一句
    func deliver(_ text: String, _ out: String?) {
        guard let out = out?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else { return }
        cache[text] = out
        if original == text { translated = out }
    }

    /// 开始认（drama：哪一部；episode：哪一集。换了一集时间轴从头来，换了一部原文语言也回到英语）
    func start(playback: ShortPlayback, lang: String, drama: String, episode: Int) {
        let key = "\(drama)|\(episode)"
        if key != episodeKey {
            episodeKey = key
            resetEpisode()
        }
        if drama != dramaKey {
            dramaKey = drama
            source = ShortTranslate.english
            candidate = nil
            candidateHits = 0
            cache = [:]
        }
        target = ShortTranslate.target(lang)
        if scanLoop == nil {
            scanLoop = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.scan(playback)
                    try? await Task.sleep(for: .milliseconds(self.misses > 15 ? 300 : 150))
                }
            }
        }
        if showLoop == nil {
            showLoop = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    self?.show(playback)
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
    }

    func stop() {
        scanLoop?.cancel()
        scanLoop = nil
        showLoop?.cancel()
        showLoop = nil
        requests?.finish()
        requests = nil
        pending = []
        wantsSession = false
        episodeKey = ""
        resetEpisode()
    }

    private func resetEpisode() {
        stopReader()
        timeline = []
        open = nil
        scanned = -1
        missAt = nil
        misses = 0
        sameLanguage = 0
        done = false
        alreadyTarget = false
        pending = []
        clear()
    }

    private func clear() {
        if original != nil { original = nil }
        if translated != nil { translated = nil }
        if box != nil { box = nil }
    }

    // MARK: 预读

    private func stopReader() {
        reader.pause()
        reader.replaceCurrentItem(with: nil)
        readerOutput = nil
        readerURL = nil
    }

    /// 从正在放的位置开始预读；先快放（最快 2 倍）追到前面去
    private func startReader(_ url: URL, at t: Double) {
        readerURL = url
        let item = AVPlayerItem(url: url)
        item.preferredPeakBitRate = 800_000
        item.preferredMaximumResolution = CGSize(width: 540, height: 960)
        item.preferredForwardBufferDuration = 6
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(out)
        readerOutput = out
        reader.replaceCurrentItem(with: item)
        reader.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero,
                    toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
        reader.rate = 2
    }

    /// 让预读一直跑在正在放的前面 lead 秒：落后了快放追（最快 2 倍）、太前了停下等、拖了进度条直接挪过去
    private func steer(_ playback: ShortPlayback, main t: Double) {
        guard let url = playback.currentURL else { return }
        if url != readerURL {
            startReader(url, at: t)
            return
        }
        guard reader.currentItem?.status == .readyToPlay else { return }
        let r = reader.currentTime().seconds
        guard r.isFinite else { return }
        let ahead = r - t
        let pace = Double(max(playback.player.rate, 1))
        if ahead < -1 || ahead > Self.lead + 8 {
            reader.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero,
                        toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
            reader.rate = 2
            return
        }
        let want: Float
        if ahead < Self.lead - 0.4 {
            want = Float(min(2, pace * 1.6))
        } else if ahead > Self.lead + 1.5 || (playback.player.rate == 0 && ahead >= Self.lead) {
            want = 0
        } else {
            want = Float(min(2, pace))
        }
        if reader.rate != want { reader.rate = want }
    }

    /// 预读那个这一刻的画面（跑在正在放的前面才要）
    private func readerFrame(after main: Double) -> (CVPixelBuffer, Double)? {
        guard let out = readerOutput, reader.currentItem?.status == .readyToPlay else { return nil }
        let at = out.itemTime(forHostTime: CACurrentMediaTime())
        let t = at.seconds
        guard t.isFinite, t > main + 0.3, out.hasNewPixelBuffer(forItemTime: at),
              let pb = out.copyPixelBuffer(forItemTime: at, itemTimeForDisplay: nil) else { return nil }
        return (pb, t)
    }

    // MARK: 认字、记时间轴

    private func scan(_ playback: ShortPlayback) async {
        guard !done else { return }
        let main = playback.player.currentTime().seconds
        guard main.isFinite, playback.state == .playing || playback.state == .loading else {
            // 停着（人按的、系统停的、放完了）：预读也停下，不自己往前跑到片尾；接着放时 steer 再把它带起来
            if reader.rate != 0 { reader.pause() }
            return
        }
        // 拖了进度条（往回拖、往前跳）：时间轴留着，从新位置接着认
        if main < lastMain - 1 || main > lastMain + 4 {
            if let i = open { timeline[i].end = timeline[i].end ?? lastMain }
            open = nil
            scanned = main - 0.05
            missAt = nil
        }
        lastMain = main
        steer(playback, main: main)
        let picked: (CVPixelBuffer, Double)?
        if let ahead = readerFrame(after: main) {
            picked = ahead
        } else if playback.state == .playing, let pb = playback.currentFrame() {
            picked = (pb, main)
        } else {
            picked = nil
        }
        guard let picked, picked.1 > scanned + 0.04 else { return }
        let frame = picked.0
        let t = picked.1
        let prev = scanned
        let found = await Task.detached(priority: .userInitiated) { Self.read(frame) }.value
        guard !Task.isCancelled, !done else { return }
        record(found, at: t, previous: prev)
    }

    /// 一帧认出来的字记进时间轴。一句的起止取「上一次取帧」和「这一次取帧」的中点（真正换字的那一刻在两次之间）
    private func record(_ found: Found?, at t: Double, previous: Double) {
        let edge = previous >= 0 && t - previous < 1 ? (previous + t) / 2 : t
        scanned = t
        guard let found else {
            misses += 1
            if misses == 1 { missAt = edge }
            // 接连两帧都没字：那句到第一次没字的时候就结束了
            if misses >= 2, let i = open {
                timeline[i].end = missAt ?? edge
                open = nil
            }
            return
        }
        misses = 0
        let gapStart = missAt
        missAt = nil
        if let i = open {
            if Self.similar(timeline[i].text, found.text) {
                timeline[i].box = found.box
                return
            }
            timeline[i].end = gapStart ?? edge
            open = nil
        }
        // 倒回去重看：认过的同一句接着用
        if let j = timeline.lastIndex(where: { $0.start <= t + 0.3 && ($0.end ?? .infinity) >= t - 0.3 && Self.similar($0.text, found.text) }) {
            if let e = timeline[j].end, e < t { timeline[j].end = nil }
            open = j
            return
        }
        let lang = ShortTranslate.detect(found.text)
        if let want = target, let lang, ShortTranslate.same(lang, want) {
            sameLanguage += 1
            if sameLanguage >= 3 {
                done = true
                alreadyTarget = true
                stopReader()
            }
            return
        }
        sameLanguage = 0
        // 有把握认成别的语言、接连两句都这样：按那种语言翻（换一个翻译会话）
        if let lang, !ShortTranslate.same(lang, source) {
            if let c = candidate, ShortTranslate.same(c, lang) { candidateHits += 1 } else { candidate = lang; candidateHits = 1 }
            if candidateHits >= 2 {
                source = lang
                cache = [:]
                candidate = nil
                candidateHits = 0
            }
        } else {
            candidate = nil
            candidateHits = 0
        }
        timeline.append(Entry(start: gapStart ?? edge, end: nil, text: found.text, box: found.box))
        open = timeline.count - 1
        if cache[found.text] == nil {
            wantsSession = true
            if let r = requests { r.yield(found.text) } else { pending = Array((pending + [found.text]).suffix(8)) }
        }
    }

    /// 按正在放的那一秒，从时间轴里挑出这一刻的那句（提前 40 毫秒，抵掉画面上屏的那一点时间）
    private func show(_ playback: ShortPlayback) {
        let t = playback.player.currentTime().seconds + 0.04
        guard t.isFinite, let e = timeline.last(where: { $0.start <= t && t < ($0.end ?? .infinity) }) else {
            clear()
            return
        }
        if original != e.text { original = e.text }
        if box != e.box { box = e.box }
        let out = cache[e.text]
        if translated != out { translated = out }
    }

    struct Found: Sendable {
        let text: String
        let box: CGRect
    }


    /// 认一帧下面 45% 那块的字：中心在 15%～85% 之间（角上的台标、水印不要）、置信度够的行，
    /// 取最靠下的那一组（上下挨着的几行连起来）
    nonisolated static func read(_ frame: CVPixelBuffer) -> Found? {
        let w = CGFloat(CVPixelBufferGetWidth(frame))
        let h = CGFloat(CVPixelBufferGetHeight(frame))
        guard w > 0, h > 0 else { return nil }
        let roiH = (h * 0.45).rounded()
        // Core Image 的原点在左下：y 从 0 起的这一段就是画面下面那块
        let image = CIImage(cvPixelBuffer: frame).cropped(to: CGRect(x: 0, y: 0, width: w, height: roiH))
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        req.minimumTextHeight = 0.05
        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
        guard (try? handler.perform([req])) != nil, let results = req.results else { return nil }
        var lines: [(text: String, rect: CGRect)] = []
        for o in results {
            guard let c = o.topCandidates(1).first, c.confidence >= 0.4 else { continue }
            let t = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 2 else { continue }
            let b = o.boundingBox
            guard b.midX > 0.15, b.midX < 0.85 else { continue }
            // 换成整帧里的位置（归一化、原点在左上）
            lines.append((t, CGRect(x: b.minX, y: 1 - b.maxY * roiH / h, width: b.width, height: b.height * roiH / h)))
        }
        guard !lines.isEmpty else { return nil }
        lines.sort { $0.rect.minY < $1.rect.minY }
        var group = [lines[lines.count - 1]]
        for l in lines.dropLast().reversed() {
            let top = group[0].rect
            if top.minY - l.rect.maxY < top.height * 1.2 { group.insert(l, at: 0) } else { break }
        }
        let text = group.map(\.text).joined(separator: " ")
        let box = group.dropFirst().reduce(group[0].rect) { $0.union($1.rect) }
        return Found(text: text, box: box)
    }

    /// 同一句（认的时候每帧会差一两个字）：只比字母和数字，差得不多就算同一句
    nonisolated static func similar(_ a: String, _ b: String) -> Bool {
        let x = Array(a.lowercased().filter { $0.isLetter || $0.isNumber })
        let y = Array(b.lowercased().filter { $0.isLetter || $0.isNumber })
        if x == y { return true }
        guard !x.isEmpty, !y.isEmpty else { return false }
        return Double(distance(x, y)) <= Double(max(x.count, y.count)) * 0.25
    }

    nonisolated static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
