import AVFoundation
import MediaPlayer

/// 耳机捏一下、控制中心和锁屏上的播放键。平时是系统播放器自己接着（updatesNowPlayingInfoCenter）；
/// iPhone Duo 半折的控制面板、「3D 光学重建」接手画面时，系统播放器手上没有播放器了，这些键就没人管——那一段由这里接着，
/// 还回去时整个拆掉，免得两边同时响应
@MainActor
final class PlayerRemote {
    private var session: MPNowPlayingSession?
    private weak var player: AVPlayer?

    /// handedOff：系统播放器手上没有它了。换了一集、换了播放器也叫一次
    func follow(_ p: AVPlayer?, handedOff: Bool, title: String, subtitle: String?) {
        guard handedOff, let p else {
            session = nil
            player = nil
            return
        }
        // 控制中心里只写片名；多长、放到哪儿由系统照播放器自己写
        var info: [String: Any] = [MPMediaItemPropertyTitle: title]
        if let subtitle, !subtitle.isEmpty { info[MPMediaItemPropertyArtist] = subtitle }
        p.currentItem?.nowPlayingInfo = info
        guard session == nil || player !== p else { return }
        let s = MPNowPlayingSession(players: [p])
        s.automaticallyPublishesNowPlayingInfo = true
        connect(s.remoteCommandCenter, to: p)
        s.becomeActiveIfPossible(completion: nil)
        session = s
        player = p
    }

    private func connect(_ c: MPRemoteCommandCenter, to p: AVPlayer) {
        func on(_ command: MPRemoteCommand, _ act: @escaping @MainActor (AVPlayer, MPRemoteCommandEvent) -> Void) {
            command.addTarget { [weak p] event in
                Task { @MainActor in if let p { act(p, event) } }
                return .success
            }
        }
        on(c.playCommand) { p, _ in p.play() }
        on(c.pauseCommand) { p, _ in p.pause() }
        on(c.togglePlayPauseCommand) { p, _ in if p.rate == 0 { p.play() } else { p.pause() } }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.preferredIntervals = [10]
        on(c.skipForwardCommand) { p, _ in Self.seek(p, to: p.currentTime().seconds + 10) }
        on(c.skipBackwardCommand) { p, _ in Self.seek(p, to: p.currentTime().seconds - 10) }
        on(c.changePlaybackPositionCommand) { p, e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { Self.seek(p, to: e.positionTime) }
        }
    }

    private static func seek(_ p: AVPlayer, to seconds: Double) {
        guard seconds.isFinite else { return }
        let end = p.currentItem?.duration.seconds ?? .nan
        let t = max(0, end.isFinite ? min(seconds, end) : seconds)
        p.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}
