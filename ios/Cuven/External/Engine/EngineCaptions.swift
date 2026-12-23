import Foundation
#if canImport(CuvenVx)
import CuvenVx
#endif

/// 图形字幕（蓝光的 PGS、DVD 的 VobSub、电视的 DVB）：字是画好的图，进不了 WebVTT。
/// 播放器要哪一段就解哪一段，在本机认成文字，当成普通字幕给它：画中画、电视上都有，字的大小也跟着系统的设置
struct CaptionPicture: Sendable {
    var width: Int, height: Int
    /// 白底黑字，一个点一个字节，一行挨一行
    var gray: Data
    /// 整个画面多高：知道字大约多大
    var canvasHeight: Int
}

/// 一条图形字幕轨。同一张图只认一次
final class EngineCaptions: @unchecked Sendable {
    /// 认字用什么（图、语言）：真机上是 Vision（CaptionReader），Linux 上测的时候换成别的
    #if canImport(Vision)
    static var reader: ((CaptionPicture, String) -> String)? = { CaptionReader.read($0, lang: $1) }
    #else
    static var reader: ((CaptionPicture, String) -> String)?
    #endif

    /// 解得开、认得了，才列进字幕菜单
    static var isAvailable: Bool {
        #if canImport(CuvenVx)
        return reader != nil
        #else
        return false
        #endif
    }

    /// 哪几种：MKV 里的名字 → FFmpeg 的名字
    static let codecs = ["S_HDMV/PGS": "hdmv_pgs_subtitle", "S_VOBSUB": "dvd_subtitle", "S_DVBSUB": "dvb_subtitle"]
    static func isPicture(_ codec: String) -> Bool { codec == "xsub" || codecs.values.contains(codec) }

    private static let lane = CaptionLane()
    private let lock = NSLock()
    private var seen: [UInt64: String] = [:]

    /// 一屏：从什么时候到什么时候（秒）、有哪几张图。to 是 nil：到这儿还没换掉
    private struct Screen { var from: Double, to: Double?; var pictures: [(CaptionPicture, top: Bool)] }

    /// blocks：一条轨上挨着的几块（按时间排好，已经去掉压缩），window：这一段管的时刻。
    /// cut：块不一定全（跟着视频那一遍拆出来的），不知道什么时候消失的到这一段的末尾为止，下一段再接着。
    /// nil：没认出来（卡住了，或者那头不要了），这一段先空着，别记下来
    func cues(_ blocks: [(from: Double, length: Double?, data: Data)], _ s: RemuxIndex.Subtitle, window: (from: Double, to: Double), cut: Bool) async -> [RemuxCue]? {
        await Self.lane.run { self.recognize(blocks, s, window, cut) }
    }

    /// 只在 CaptionLane 上
    private func recognize(_ blocks: [(from: Double, length: Double?, data: Data)], _ s: RemuxIndex.Subtitle, _ window: (from: Double, to: Double), _ cut: Bool) -> [RemuxCue] {
        #if canImport(CuvenVx)
        let head = [UInt8](s.head ?? Data())
        guard let reader = Self.reader, let decoder = vx_caption_open(s.codec ?? "", head, Int32(head.count)) else { return [] }
        defer { vx_caption_close(decoder) }
        var screens: [Screen] = [], stamp = 0.0
        for b in blocks {
            // TS 里的 PGS 一节一包：该在什么时候出，写在头一节（PCS）上，后面几节的时刻要早一点
            if s.codec != "hdmv_pgs_subtitle" || b.data.first == 0x16 { stamp = b.from }
            var from: Int32 = 0, until: Int32 = -1
            let n = b.data.withUnsafeBytes { vx_caption_decode(decoder, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count), &from, &until) }
            guard n >= 0 else { continue }
            let t = stamp + Double(from) / 1000
            // 新的一屏来了，前一屏就没了
            if let last = screens.last, last.to.map({ $0 > t }) ?? true { screens[screens.count - 1].to = t }
            guard n > 0 else { continue }
            let ends = [until > from ? stamp + Double(until) / 1000 : nil, b.length.map { b.from + $0 }].compactMap { $0 }.min()
            var screen = Screen(from: t, to: ends, pictures: [])
            for i in 0..<n {
                var p = VXCaptionImage()
                vx_caption_image(decoder, i, &p)
                guard let gray = p.gray, p.width > 0, p.height > 0 else { continue }
                let tall = Int(p.canvas_height > 0 ? p.canvas_height : max(576, p.y + p.height))
                screen.pictures += Self.split(UnsafeBufferPointer(start: gray, count: Int(p.width) * Int(p.height)), Int(p.width), tall).map { y, c in
                    (c, top: Double(p.y) + Double(y) + Double(c.height) / 2 < Double(tall) * 0.4)
                }
            }
            screens.append(screen)
        }
        var out: [RemuxCue] = []
        for x in screens where !x.pictures.isEmpty {
            // 不知道什么时候消失的，最多留八秒
            var from = x.from, to = x.to ?? (cut ? window.to : x.from + 8)
            if cut { (from, to) = (max(from, window.from), min(to, window.to)) }
            guard to - from > 0.02, from < window.to, to > window.from else { continue }
            for top in [true, false] {
                let text = x.pictures.filter { $0.top == top }.map { read($0.0, s.lang, reader) }.filter { !$0.isEmpty }.joined(separator: "\n")
                if !text.isEmpty { out.append(RemuxCue(start: from, end: to, text: RemuxText.string(RemuxText.escape(RemuxText.Units(text.utf16))), settings: top ? RemuxSubtitles.top : "")) }
            }
        }
        return out
        #else
        return []
        #endif
    }

    /// 裁掉四周的空白；上下离得远的几句切开（DVD 一屏只有一张图，上头一句下头一句也画在一起）。回每一块从第几行起
    private static func split(_ gray: UnsafeBufferPointer<UInt8>, _ width: Int, _ canvas: Int) -> [(Int, CaptionPicture)] {
        var out: [(Int, CaptionPicture)] = []
        var top = -1, bottom = 0, left = width, right = 0
        func cut() {
            guard top >= 0 else { return }
            var d = Data(capacity: (right - left) * (bottom - top))
            for y in top..<bottom { d.append(UnsafeBufferPointer(rebasing: gray[(y * width + left)..<(y * width + right)])) }
            out.append((top, CaptionPicture(width: right - left, height: bottom - top, gray: d, canvasHeight: canvas)))
            (top, left, right) = (-1, width, 0)
        }
        for y in 0..<gray.count / width {
            let row = gray[(y * width)..<((y + 1) * width)]
            guard let a = row.firstIndex(where: { $0 < 160 }), let b = row.lastIndex(where: { $0 < 160 }) else { continue }
            if top >= 0, y - bottom > canvas / 6 { cut() }
            if top < 0 { top = y }
            bottom = y + 1
            left = min(left, a - y * width)
            right = max(right, b + 1 - y * width)
        }
        cut()
        return out
    }

    private func read(_ p: CaptionPicture, _ lang: String, _ reader: (CaptionPicture, String) -> String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 ^ UInt64(p.width)
        p.gray.withUnsafeBytes { for b in $0 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 } }
        lock.lock()
        let old = seen[h]
        lock.unlock()
        if let old { return old }
        let text = reader(p, lang)
        lock.lock()
        if seen.count > 4000 { seen = [:] }
        seen[h] = text
        lock.unlock()
        return text
    }

    /// 这一块是不是一屏的开头：不是的要从前面接着解（PGS 换一行、淡出时只写变了的那点）
    static func stands(_ d: Data, _ codec: String?) -> Bool {
        guard codec == "hdmv_pgs_subtitle" else { return true }
        // 第一节是 PCS：类型、长度、宽、高、帧率、编号、状态（0 = 接着前面的）
        let b = [UInt8](d.prefix(11))
        return b.count < 11 || b[0] != 0x16 || b[10] & 0xC0 != 0
    }
}

/// 认字单独占一条线程，一段一段来。系统的认字（Vision）是堵着等的，自己的活儿还要借别的线程：在 Swift 公用的那几条
/// （几个核就几条）上几段一起认，全堵在里面就谁也走不下去，连画面的请求都没人答
final class CaptionLane: @unchecked Sendable {
    /// 一段认了这么久（秒）还没好就是卡死了：它和排在后面的都不等了，字幕空着，画面照放
    static var patience = 10.0

    private let queue = DispatchQueue(label: "cuven.captions", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    /// 手上这段从什么时候认起
    private var since: Date?

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// 手上那段还能等多久
    private var left: Double { Self.patience - (sync { since }.map { Date().timeIntervalSince($0) } ?? 0) }

    /// nil：不等了，或者那头不要了（还没轮到的就不认了）
    func run(_ body: @escaping () -> [RemuxCue]) async -> [RemuxCue]? {
        guard left > 0 else { return nil }
        let seat = Seat()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                seat.sit(c)
                queue.async { [self] in
                    guard !seat.isOver else { return }
                    sync { since = Date() }
                    let cues = body()
                    sync { since = nil }
                    seat.give(cues)
                }
                look(seat)
            }
        } onCancel: {
            seat.give(nil)
        }
    }

    /// 手上那段认得太久了就不等；还早的到时候再来看一眼
    private func look(_ seat: Seat) {
        guard !seat.isOver else { return }
        let left = left
        guard left > 0 else { return seat.give(nil) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + left) { self.look(seat) }
    }

    /// 等着的那一位：认好了、不等了，谁先来算谁的
    private final class Seat: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<[RemuxCue]?, Never>?
        private var over = false

        private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

        var isOver: Bool { sync { over } }
        func sit(_ c: CheckedContinuation<[RemuxCue]?, Never>) { if sync({ waiter = c; return over }) { give(nil) } }
        func give(_ cues: [RemuxCue]?) {
            let c = sync { () -> CheckedContinuation<[RemuxCue]?, Never>? in
                defer { (waiter, over) = (nil, true) }
                return waiter
            }
            c?.resume(returning: cues)
        }
    }
}

#if canImport(Vision)
import CoreGraphics
import Vision

/// 用系统自带的认字（Vision）认一张字幕图，不联网
enum CaptionReader {
    static func read(_ p: CaptionPicture, lang: String) -> String {
        // 四周留一圈白；DVD 的字只有二十来个点高，放大了才认得准
        let scale = p.canvasHeight < 700 ? 2 : 1, edge = 24, w = p.width * scale + edge * 2, h = p.height * scale + edge * 2
        guard let provider = CGDataProvider(data: p.gray as CFData),
              let raw = CGImage(width: p.width, height: p.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: p.width, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return "" }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.draw(raw, in: CGRect(x: edge, y: edge, width: p.width * scale, height: p.height * scale))
        guard let image = ctx.makeImage() else { return "" }
        // 蓝光的 M2TS 里不写语言：让它自己看
        let unknown = lang == "und" || lang.isEmpty
        return text(image, unknown ? ["zh-Hans", "en-US"] : languages(lang), guess: unknown)
    }

    /// 从上到下一行一行，同一行的从左到右接起来（中文、日文、韩文不加空格）
    static func text(_ image: CGImage, _ langs: [String], guess: Bool = false) -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = langs
        req.automaticallyDetectsLanguage = guess
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        guard (try? handler.perform([req])) != nil, let obs = req.results, !obs.isEmpty else { return "" }
        var rows: [[VNRecognizedTextObservation]] = []
        for o in obs.sorted(by: { $0.boundingBox.midY > $1.boundingBox.midY }) {
            if let ref = rows.last?.first, abs(ref.boundingBox.midY - o.boundingBox.midY) < ref.boundingBox.height * 0.5 {
                rows[rows.count - 1].append(o)
            } else {
                rows.append([o])
            }
        }
        let cjk = langs.first.map { l in ["zh", "ja", "ko", "yue"].contains { l.hasPrefix($0) } } ?? false
        return rows.map { row in
            row.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: cjk ? "" : " ")
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    /// 轨道的语言 → Vision 认字用的语言（排在前面的优先）
    static func languages(_ lang: String) -> [String] {
        switch lang {
        case "zh-Hans", "yue-Hans": return ["zh-Hans", "en-US"]
        case "zh-Hant", "yue-Hant": return ["zh-Hant", "en-US"]
        case "zh", "yue": return ["zh-Hant", "zh-Hans", "en-US"]
        case "ja": return ["ja-JP", "en-US"]
        case "ko": return ["ko-KR", "en-US"]
        default:
            let base = lang.split(separator: "-").first.map(String.init) ?? lang
            let map = ["en": "en-US", "fr": "fr-FR", "de": "de-DE", "es": "es-ES", "it": "it-IT", "pt": "pt-BR",
                       "ru": "ru-RU", "uk": "uk-UA", "th": "th-TH", "vi": "vi-VT", "ar": "ar-SA", "id": "id-ID", "tr": "tr-TR",
                       "cs": "cs-CZ", "da": "da-DK", "nl": "nl-NL", "no": "no-NO", "nb": "nb-NO", "ms": "ms-MY", "pl": "pl-PL", "ro": "ro-RO", "sv": "sv-SE"]
            return [map[base] ?? "en-US"]
        }
    }
}
#endif
