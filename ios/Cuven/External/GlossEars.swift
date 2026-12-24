#if canImport(Speech) && os(iOS)
import AVFoundation
import Speech

/// 系统自带的听写（Speech，iOS 26 起）：在这台设备上听，声音不发出去。
/// 每种话要一份模型，系统管着、几个 App 共用：没有的在 Wi‑Fi 上先下着，下好了才开始听
enum GlossEars {
    /// lang：节目说的话。听不懂这种话、这台设备不支持、模型要用蜂窝流量下的是 nil
    static func offer(_ lang: String, metered: Bool) async -> ExternalGloss.Ear? {
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: lang)) else { return nil }
        let status = await AssetInventory.status(forModules: [transcriber(locale)])
        guard status != .unsupported, status == .installed || !metered else { return nil }
        let model = GlossModel(locale)
        return ExternalGloss.Ear(lang: lang, open: { await model.isReady() ? try? await SystemEar(locale) : nil }, sight: { await GlossSight.read($0, at: $1) })
    }

    fileprivate static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }
}

/// 那种话的模型在不在；不在的下一份
private actor GlossModel {
    private let locale: Locale
    private var job: Task<Bool, Never>?

    init(_ l: Locale) { locale = l }

    func isReady() async -> Bool {
        let t = GlossEars.transcriber(locale)
        if await AssetInventory.status(forModules: [t]) == .installed { return true }
        if job == nil {
            job = Task {
                guard let request = try? await AssetInventory.assetInstallationRequest(supporting: [t]) else { return false }
                return (try? await request.downloadAndInstall()) != nil
            }
        }
        // 没下成的歇一会儿再试
        guard let job, !(await job.value) else { return await AssetInventory.status(forModules: [t]) == .installed }
        try? await Task.sleep(nanoseconds: 30_000_000_000)
        self.job = nil
        return false
    }
}

/// 开着的一次听写
private final class SystemEar: GlossEar, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private var reader: Task<Void, Never>?
    private let lock = NSLock()
    private let gate = ReelGate()
    private var words: [GlossWord] = [], through = 0.0, begun = false
    private var broken: Error?

    init(_ locale: Locale) async throws {
        let t = GlossEars.transcriber(locale)
        guard let f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else { throw ExternalError.unsupported("speech format") }
        format = f
        analyzer = SpeechAnalyzer(modules: [t])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        self.input = input
        try await analyzer.start(inputSequence: stream)
        reader = Task { [weak self] in
            do {
                for try await r in t.results where r.isFinal { self?.got(r.text, r.range) }
                self?.fail(ExternalError.cancelled)
            } catch { self?.fail(error) }
        }
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// 每个词带着自己是什么时候说的；没带的按整句的
    private func got(_ text: AttributedString, _ range: CMTimeRange) {
        var l: [GlossWord] = []
        for run in text.runs {
            let r = run.audioTimeRange ?? range
            l.append(GlossWord(text: String(text[run.range].characters), start: r.start.seconds, end: r.end.seconds))
        }
        sync {
            words += l.filter { $0.start.isFinite && $0.end.isFinite }
            if range.end.isValid { through = max(through, range.end.seconds) }
        }
        gate.open()
    }

    private func fail(_ e: Error) {
        sync { if broken == nil { broken = e } }
        gate.open()
    }

    func hear(_ s: GlossSound) async throws {
        guard let b = convert(s) else { return }
        sync { if !begun { (begun, through) = (true, s.start) } }
        input.yield(AnalyzerInput(buffer: b, bufferStartTime: CMTime(seconds: s.start, preferredTimescale: 48000)))
        // 欠到一分钟了（听得慢，或者一直没人说话、没有结果）：等它把前面的定下来，不让声音堆着
        if s.end - sync({ through }) > 60 { try await settle(through: s.end - 30) }
    }

    func settle(through t: Double) async throws {
        try await analyzer.finalize(through: CMTime(seconds: t, preferredTimescale: 48000))
        try await wait(until: t - 0.5, within: 5)
        // 那一截没人说话的没有结果，也算听完了
        sync { through = max(through, t) }
    }

    private func wait(until t: Double, within seconds: Double) async throws {
        let until = Date().addingTimeInterval(seconds)
        while !Task.isCancelled {
            let m = gate.mark, left = until.timeIntervalSinceNow
            if let e = sync({ broken }) { throw e }
            if left <= 0 || sync({ through >= t }) { return }
            _ = await gate.wait(since: m, seconds: left)
        }
    }

    func take() -> (words: [GlossWord], through: Double) { sync { defer { words = [] }; return (words, through) } }

    func close() {
        input.finish()
        reader?.cancel()
        let a = analyzer
        Task { await a.cancelAndFinishNow() }
    }

    /// 换成它要的采样率和格式
    private func convert(_ s: GlossSound) -> AVAudioPCMBuffer? {
        guard let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: s.rate, channels: 1, interleaved: false),
              let raw = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(s.samples.count)), let to = raw.floatChannelData?[0] else { return nil }
        raw.frameLength = AVAudioFrameCount(s.samples.count)
        s.samples.withUnsafeBufferPointer { p in if let b = p.baseAddress { to.update(from: b, count: p.count) } }
        if from == format { return raw }
        if converter?.inputFormat != from {
            converter = AVAudioConverter(from: from, to: format)
            converter?.primeMethod = .none
        }
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount((Double(s.samples.count) * format.sampleRate / s.rate).rounded(.up)) + 64) else { return nil }
        var given = false, error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return raw
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}

/// 看一眼画面上写着什么字：压着中文字幕的不用听
private enum GlossSight {
    /// d：一段画面（开头带着 init 的 fMP4）。取不出画面的是 nil
    static func read(_ d: Data, at t: Double) async -> String? {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("gloss-" + UUID().uuidString + ".mp4")
        guard (try? d.write(to: u)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: u) }
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: u))
        g.maximumSize = CGSize(width: 1280, height: 1280)
        g.requestedTimeToleranceBefore = .positiveInfinity
        g.requestedTimeToleranceAfter = .positiveInfinity
        guard let i = try? await g.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { return nil }
        return await Task.detached(priority: .utility) { CaptionReader.text(i, ["zh-Hans", "zh-Hant", "ja-JP", "ko-KR"]) }.value
    }
}
#endif
