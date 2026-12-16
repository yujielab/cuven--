import CoreImage
import Foundation
import Observation
import Vision

/// 烧在画面里的字幕的翻译（用户要求 2026-12-16：翻译字幕上线以后真机截图「没有翻译」——那部剧的英文字幕是烧在画面里的，
/// 没有字幕文件，按文件翻的那条路用不上）。
/// 放着的时候每 0.35 秒从画面取一帧，认下面 45% 那块的字（Vision，本机），挑居中、够大的几行连成一句；
/// 和上一句不一样就交给系统的翻译（ShortWatchView 的 translationTask，本机），译文摆在原来那句上面（两种字都看得到）。
/// · 原文是什么语言：默认英语（用户要求「自动默认为英语翻译」——交给系统自己认的话，短短一句它常认不出，每句都弹「无法自动检测语言」）；
///   接连两句都有把握认成别的语言（比如繁体中文）才换过去
/// · 认出来的已经是选的语言（比如画面里本来就是中文字幕）：接连 3 次这样，这一集就不再认了（省电）
/// · 好一阵认不出字（没有字幕的片段）：放慢到 1.2 秒一帧，认出字再加快
/// · 认不准、翻得生硬的时候有：画面里的字是图，不是文字
@MainActor
@Observable
final class ShortScreenSubs {
    static let shared = ShortScreenSubs()

    /// 认出来的那句（原文）、译文、原文在画面里的位置（归一化，原点在左上）
    private(set) var original: String?
    private(set) var translated: String?
    private(set) var box: CGRect?
    /// 原文按什么语言翻（默认英语）；认出第一句要翻的字以后才要翻译会话（没字幕的剧不去问系统下载语言包）
    private(set) var source = ShortTranslate.english
    private(set) var wantsSession = false

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var requests: AsyncStream<String>.Continuation?
    @ObservationIgnored private var cache: [String: String] = [:]
    @ObservationIgnored private var target: Locale.Language?
    @ObservationIgnored private var episodeKey = ""
    @ObservationIgnored private var dramaKey = ""
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var candidate: Locale.Language?
    @ObservationIgnored private var candidateHits = 0
    @ObservationIgnored private var sameLanguage = 0
    @ObservationIgnored private var misses = 0
    @ObservationIgnored private var done = false

    /// 翻译那边每开一个会话，就从这儿领一条新的请求流（一句原文一个请求）
    func makeRequests() -> AsyncStream<String> {
        requests?.finish()
        let (stream, cont) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(4))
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

    /// 开始认（drama：哪一部；episode：哪一集。换了一集从头认，换了一部原文语言也回到英语）
    func start(playback: ShortPlayback, lang: String, drama: String, episode: Int) {
        let key = "\(drama)|\(episode)"
        if key != episodeKey {
            episodeKey = key
            clear()
            sameLanguage = 0
            misses = 0
            done = false
            pending = []
        }
        if drama != dramaKey {
            dramaKey = drama
            source = ShortTranslate.english
            candidate = nil
            candidateHits = 0
            cache = [:]
        }
        target = ShortTranslate.target(lang)
        guard loop == nil else { return }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sample(playback)
                try? await Task.sleep(for: .milliseconds(self.misses > 15 ? 1200 : 350))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        requests?.finish()
        requests = nil
        pending = []
        wantsSession = false
        clear()
    }

    private func clear() {
        original = nil
        translated = nil
        box = nil
    }

    private func sample(_ playback: ShortPlayback) async {
        guard !done, playback.state == .playing, let frame = playback.currentFrame() else { return }
        let found = await Task.detached(priority: .userInitiated) { Self.read(frame) }.value
        guard !Task.isCancelled else { return }
        guard let found else {
            misses += 1
            // 两帧都没字：那句过去了
            if misses >= 2 { clear() }
            return
        }
        misses = 0
        if let cur = original, Self.similar(cur, found.text) {
            box = found.box
            return
        }
        let lang = ShortTranslate.detect(found.text)
        if let t = target, let lang, ShortTranslate.same(lang, t) {
            sameLanguage += 1
            if sameLanguage >= 3 { done = true }
            clear()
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
        original = found.text
        box = found.box
        if let hit = cache[found.text] {
            translated = hit
        } else {
            translated = nil
            wantsSession = true
            if let r = requests { r.yield(found.text) } else { pending = Array((pending + [found.text]).suffix(4)) }
        }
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
