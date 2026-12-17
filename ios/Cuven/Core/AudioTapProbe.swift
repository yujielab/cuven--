import AVFoundation
import CoreMedia
import MediaToolbox
import QuartzCore
import Synchronization

// MARK: - 声音处理检测（Personal Audio 的验证包）
//
// 用户要求 2026-12-17「先出这个验证包」：Personal Audio 要在播放器的声音上做处理（按头的位置补两颗扬声器的延时和音量、
// 普通耳机做跟着头的双耳渲染），先得知道系统播放器让不让 App 碰这部片的声音。做法：往 AVPlayerItem 的 audioMix 上
// 挂一个 MTAudioProcessingTap，原样直通——只数一数送来了多少声音，一个采样都不改——看回调来不来。
// 直连的 MP4 一般会来；HLS（MKV 在服务器上实时转的）按现有资料多半不来，就是要在真机上确认。
// 只在账户页「播放器诊断」选了「基本 + 声音处理检测」时挂（PlayerDiagnostics.swift）；换档、换集、收起播放器时摘掉。

/// 声音线程写、主线程读：只用原子数，不加锁、不分配（声音线程是实时的，不能等）
final class AudioTapCounters: Sendable {
    /// process 回调来了几次、一共送来多少帧
    let callbacks = Atomic<Int>(0)
    let frames = Atomic<Int>(0)
    /// 系统给的处理格式（prepare 时）
    let sampleRate = Atomic<Int>(0)
    let channels = Atomic<Int>(0)
    let prepared = Atomic<Int>(0)
    /// 取源声音出错的次数
    let errors = Atomic<Int>(0)
}

private func audioTapCounters(_ tap: MTAudioProcessingTap) -> AudioTapCounters? {
    let raw: UnsafeMutableRawPointer? = MTAudioProcessingTapGetStorage(tap)
    guard let raw else { return nil }
    return Unmanaged<AudioTapCounters>.fromOpaque(raw).takeUnretainedValue()
}

private func audioTapInit(_ tap: MTAudioProcessingTap, _ clientInfo: UnsafeMutableRawPointer?,
                          _ tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
    // clientInfo 是建 tap 时 passRetained 的计数器：存起来，finalize 时放掉
    tapStorageOut.pointee = clientInfo
}

private func audioTapFinalize(_ tap: MTAudioProcessingTap) {
    let raw: UnsafeMutableRawPointer? = MTAudioProcessingTapGetStorage(tap)
    guard let raw else { return }
    Unmanaged<AudioTapCounters>.fromOpaque(raw).release()
}

private func audioTapPrepare(_ tap: MTAudioProcessingTap, _ maxFrames: CMItemCount,
                             _ format: UnsafePointer<AudioStreamBasicDescription>) {
    guard let c = audioTapCounters(tap) else { return }
    c.sampleRate.store(Int(format.pointee.mSampleRate), ordering: .relaxed)
    c.channels.store(Int(format.pointee.mChannelsPerFrame), ordering: .relaxed)
    _ = c.prepared.add(1, ordering: .relaxed)
}

private func audioTapUnprepare(_ tap: MTAudioProcessingTap) {}

/// 原样直通：把源声音取到系统给的缓冲里就交回去，只记数
private func audioTapProcess(_ tap: MTAudioProcessingTap, _ numberFrames: CMItemCount, _ flags: MTAudioProcessingTapFlags,
                             _ bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
                             _ numberFramesOut: UnsafeMutablePointer<CMItemCount>,
                             _ flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard let c = audioTapCounters(tap) else { return }
    guard status == noErr else {
        _ = c.errors.add(1, ordering: .relaxed)
        return
    }
    _ = c.callbacks.add(1, ordering: .relaxed)
    _ = c.frames.add(Int(numberFramesOut.pointee), ordering: .relaxed)
}

/// 挂在一个 AVPlayerItem 上的检测：找音轨 → 建直通的 tap → 设进 audioMix；诊断那块每 0.5 秒来读一次
@MainActor
final class AudioTapProbe {
    enum State: Equatable {
        /// 没挂
        case idle
        /// 等片子就绪、正在找音轨
        case looking
        /// 片子就绪了还拿不到音轨（找了几次）：audioMix 没有能挂的地方。每 2 秒再找一次，最多 1 分钟
        case noTrack(Int)
        /// 建 tap 出错
        case failed(Int32)
        /// 挂上了（来不来回调看计数）
        case attached
    }

    struct Reading {
        var callbacks: Int
        var sampleRate: Int
        var channels: Int
        var prepared: Int
        var errors: Int
        /// 最近这一段每秒几次回调
        var perSecond: Double
        /// 挂上以后播放了多少秒（暂停、缓冲的时间不算）
        var played: Double
    }

    private(set) var state: State = .idle
    /// 片源音轨：编码、声道、采样率（载到了才有）
    private(set) var sourceFormat: String?
    private weak var item: AVPlayerItem?
    private var counters: AudioTapCounters?
    private var task: Task<Void, Never>?
    private var lastCount = 0
    private var lastAt: CFTimeInterval = 0
    private var perSecond: Double = 0
    private var played: Double = 0

    /// 挂到这个 item 上（已经挂着同一个就不动）
    func attach(to item: AVPlayerItem) {
        guard self.item !== item else { return }
        detach()
        self.item = item
        state = .looking
        // 片子就绪以前轨道还没出来（第一版一开始就找、找不到就不找了，HLS 上报了「拿不到音轨」，不作数）：
        // 就绪以后再找；HLS 的音轨只在播放器那边的轨道里（asset 上没有），找不到每 2 秒再找，最多 30 次
        task = Task { @MainActor [weak self, weak item] in
            var tries = 0
            var found: AVAssetTrack?
            while found == nil {
                guard !Task.isCancelled, let probe = self, let it = item, probe.item === it else { return }
                if it.status == .readyToPlay {
                    found = await AudioTapProbe.audioTrack(it)
                    if found == nil {
                        tries += 1
                        probe.state = .noTrack(tries)
                        if tries >= 30 { return }
                    }
                }
                if found == nil { try? await Task.sleep(for: .seconds(2)) }
            }
            guard let track = found, !Task.isCancelled, let probe = self, let it = item, probe.item === it else { return }
            let format = await AudioTapProbe.describe(track)
            guard !Task.isCancelled, probe.item === it else { return }
            probe.sourceFormat = format
            let c = AudioTapCounters()
            let made = AudioTapProbe.makeTap(c)
            guard let tap = made.tap else {
                probe.state = .failed(made.status)
                return
            }
            let params = AVMutableAudioMixInputParameters(track: track)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            it.audioMix = mix
            probe.counters = c
            probe.state = .attached
        }
    }

    /// 摘掉（换档、换集、收起）：audioMix 还给系统（这个 App 别处不设 audioMix）
    func detach() {
        task?.cancel()
        task = nil
        if counters != nil, let item { item.audioMix = nil }
        item = nil
        counters = nil
        state = .idle
        sourceFormat = nil
        lastCount = 0
        lastAt = 0
        perSecond = 0
        played = 0
    }

    /// 每次刷新读一次计数（playing：这 0.5 秒里在不在放，用来算「放了多久还没回调」）
    func read(at now: CFTimeInterval, playing: Bool) -> Reading? {
        guard let c = counters else { return nil }
        let n = c.callbacks.load(ordering: .relaxed)
        if lastAt > 0, now > lastAt {
            let dt = now - lastAt
            perSecond = Double(n - lastCount) / dt
            if playing { played += min(dt, 1) }
        }
        lastCount = n
        lastAt = now
        return Reading(callbacks: n, sampleRate: c.sampleRate.load(ordering: .relaxed), channels: c.channels.load(ordering: .relaxed),
                       prepared: c.prepared.load(ordering: .relaxed), errors: c.errors.load(ordering: .relaxed),
                       perSecond: perSecond, played: played)
    }

    // MARK: 找音轨、建 tap

    /// 先看播放器那边的轨道（HLS 也可能有），没有再从 asset 载
    private static func audioTrack(_ item: AVPlayerItem) async -> AVAssetTrack? {
        if let t = item.tracks.compactMap(\.assetTrack).first(where: { $0.mediaType == .audio }) { return t }
        return try? await item.asset.loadTracks(withMediaType: .audio).first
    }

    /// 「E-AC-3 6 声道 48 kHz」：认不出编码就写四个字母
    private static func describe(_ track: AVAssetTrack) async -> String? {
        guard let fd = (try? await track.load(.formatDescriptions))?.first else { return nil }
        var parts: [String] = []
        let sub = CMFormatDescriptionGetMediaSubType(fd)
        parts.append(codecName(sub))
        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
            if asbd.mChannelsPerFrame > 0 { parts.append("\(asbd.mChannelsPerFrame) 声道") }
            if asbd.mSampleRate > 0 { parts.append(String(format: "%g kHz", asbd.mSampleRate / 1000)) }
        }
        return parts.joined(separator: " ")
    }

    private static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD: return "AAC"
        case kAudioFormatEnhancedAC3: return "E-AC-3"
        case kAudioFormatAC3: return "AC-3"
        case kAudioFormatAppleLossless: return "ALAC"
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatOpus: return "Opus"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatMPEGLayer3: return "MP3"
        default:
            let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
            let text = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
            return text.isEmpty ? "未知编码" : text
        }
    }

    /// 建直通的 tap：计数器先多留一份（clientInfo），tap 收尾时放掉；建不成当场放掉
    private static func makeTap(_ counters: AudioTapCounters) -> (tap: MTAudioProcessingTap?, status: Int32) {
        let info = Unmanaged.passRetained(counters).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: Int32(kMTAudioProcessingTapCallbacksVersion_0),
            clientInfo: info,
            init: audioTapInit,
            finalize: audioTapFinalize,
            prepare: audioTapPrepare,
            unprepare: audioTapUnprepare,
            process: audioTapProcess)
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                MTAudioProcessingTapCreationFlags(kMTAudioProcessingTapCreationFlag_PreEffects), &tap)
        guard status == noErr, let tap else {
            Unmanaged<AudioTapCounters>.fromOpaque(info).release()
            return (nil, status)
        }
        return (tap, status)
    }

    // MARK: 声音从哪出来

    /// 「声音输出：扬声器 2 声道（Speaker 1、Speaker 2）」「蓝牙耳机 · 空间音频 开」。
    /// 蓝牙、AirPlay 设备的名字不写（常带着机主的名字，诊断要截图发出去）；扬声器写声道名，看 iPhone Duo 折起、展开时哪几颗在出声
    static func routeText() -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty else { return "声音输出：—" }
        let parts = outputs.map { o -> String in
            var s = portName(o.portType)
            let channels = o.channels ?? []
            if !channels.isEmpty {
                s += " \(channels.count) 声道"
                if o.portType == .builtInSpeaker || o.portType == .builtInReceiver {
                    s += "（" + channels.map(\.channelName).joined(separator: "、") + "）"
                }
            }
            if o.isSpatialAudioEnabled { s += " · 空间音频 开" }
            return s
        }
        return "声音输出：" + parts.joined(separator: "，")
    }

    private static func portName(_ t: AVAudioSession.Port) -> String {
        switch t {
        case .builtInSpeaker: return "扬声器"
        case .builtInReceiver: return "听筒"
        case .headphones: return "有线耳机"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return "蓝牙耳机"
        case .airPlay: return "隔空播放"
        case .HDMI, .displayPort: return "外接显示器"
        case .usbAudio: return "USB 声卡"
        case .carAudio: return "车载"
        case .lineOut: return "线路输出"
        default: return t.rawValue
        }
    }
}
