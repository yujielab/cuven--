import AVFoundation
import UIKit

/// 看着正在放的这一份：人在菜单里换了音轨、字幕没有。换了的记下来（TrackMemory），现在是哪一条也告诉用户自己的服务器。
///
/// 系统、App 自己也会换：开播前后系统按手机的语言改一遍（TrackPrefs.reassert 改回来）、断了重连、换片源、一起看跟着大家换集。
/// 分得开的办法：真的放起来、首选项也挑完了，再过一秒才开始看；重连、换片源的那会儿和一起看里的都不算；App 在前台才点得到菜单。
/// 换音轨时系统会顺手把强制字幕也换掉：两样同时变了，只有音轨是人选的
@MainActor
final class TrackWatch {
    /// 现在选着的。none：说好了不要字幕。只是没有合适的、没开，是 unknown：报给服务器说「关着」的话，以后有了中文字幕也不会开
    enum Reading { case none, one(tag: String, name: String), unknown }

    /// 这会儿变了也不算人选的
    var isBusy: () -> Bool = { false }
    /// 现在在放哪一条音轨、哪一条字幕（开始看的那一刻、每次变了以后）
    var onNow: (_ audio: Reading, _ subtitle: Reading) -> Void = { _, _ in }

    private var item: AVPlayerItem?
    private var picks: TrackPrefs.Picks?
    private var audible: AVMediaSelectionGroup?
    private var legible: AVMediaSelectionGroup?
    private var audio: AVMediaSelectionOption?
    private var subtitle: AVMediaSelectionOption?
    private var armed = false
    private var arming: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    private var note: NSObjectProtocol?

    /// 挂上了一个片源
    func follow(_ it: AVPlayerItem, _ p: TrackPrefs.Picks) {
        stop()
        (item, picks) = (it, p)
        note = NotificationCenter.default.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: it, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.changed() }
        }
    }

    /// 换片源、换集、关掉。flush：刚选完、还没来得及看的那一次照算
    func stop(flush: Bool = false) {
        if flush, settling != nil { look() }
        arming?.cancel()
        settling?.cancel()
        if let note { NotificationCenter.default.removeObserver(note) }
        (arming, settling, note) = (nil, nil, nil)
        (item, picks, audible, legible, audio, subtitle) = (nil, nil, nil, nil, nil, nil)
        armed = false
    }

    /// 真的在放了
    func playing(_ it: AVPlayerItem) {
        guard it === item, !armed, arming == nil else { return }
        arming = Task { [weak self] in
            // 「自然」等原声语种最多两秒半
            for _ in 0..<8 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if self.picks?.done == true { break }
            }
            let a = try? await it.asset.loadMediaSelectionGroup(for: .audible)
            let l = try? await it.asset.loadMediaSelectionGroup(for: .legible)
            guard let self, !Task.isCancelled, self.item === it else { return }
            (self.audible, self.legible, self.armed, self.arming) = (a, l, true, nil)
            self.read()
            self.tell()
        }
    }

    private func read() {
        guard let item else { return }
        let now = item.currentMediaSelection
        audio = audible.flatMap { now.selectedMediaOption(in: $0) }
        // 强制字幕是系统跟着音轨自己开的：当作没开
        subtitle = legible.flatMap { now.selectedMediaOption(in: $0) }.flatMap { TrackPrefs.isForced($0) ? nil : $0 }
    }

    private func tell() {
        func one(_ g: AVMediaSelectionGroup?, _ o: AVMediaSelectionOption?) -> Reading {
            guard g != nil else { return .unknown }
            return o.map { .one(tag: TrackPrefs.tag($0), name: $0.displayName) } ?? .none
        }
        let off = TrackMemory.shared.current?.off == true || picks?.plainOff == true
        onNow(audio == nil ? .unknown : one(audible, audio), subtitle == nil && !off ? .unknown : one(legible, subtitle))
    }

    /// 变了：先等半秒，几下连着变的看最后一下
    private func changed() {
        guard armed else { return }
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            guard let self, !Task.isCancelled else { return }
            self.look()
        }
    }

    private func look() {
        settling?.cancel()
        settling = nil
        guard armed, let picks else { return }
        let before = (audio, subtitle)
        read()
        let heard = audio != before.0, seen = subtitle != before.1
        guard heard || seen else { return }
        defer { tell() }
        guard !isBusy(), UIApplication.shared.applicationState != .background else { return }
        if heard {
            guard let a = audio else { return }
            TrackMemory.shared.audio(a == picks.plainAudio ? nil : TrackPrefs.label(a, audio: true))
            Perf.log("tracks: audio picked by hand, \(TrackPrefs.describe(a))")
        } else {
            if subtitle == picks.plainSubtitle { TrackMemory.shared.subtitle(nil) }
            else if let s = subtitle { TrackMemory.shared.subtitle(TrackPrefs.label(s, audio: false)) }
            else { TrackMemory.shared.subtitle(nil, off: true) }
            Perf.log("tracks: subtitles picked by hand, \(subtitle.map(TrackPrefs.describe) ?? "off")")
        }
    }
}
