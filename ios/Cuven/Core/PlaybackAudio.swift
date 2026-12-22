import AVFoundation

// MARK: - 放片子的声音
//
// 全 App 一种声音：系统的「影视」（.playback + .moviePlayback）。静音拨片、静音模式不影响它，锁屏、画中画接着放。
// 以前只在 App 启动时设一次，设没设上也不看。系统的媒体服务重启过（苹果的文档：重启以后类别、模式要 App 自己重设），
// 或者被别的什么换掉以后，就一直是系统默认的那一类——手机一静音，片子就没声音
// （用户反馈 2026-12-23，iPhone 13 Pro Max：「静音时播放没有声音（媒体音量是有的）」）。现在：
// · 启动时设；影片、直播、短剧、预告片每次点开都看一眼，不对就设回来（对的也隔一阵重设一遍），影片真的放起来时再看一眼；
// · 媒体服务重启、类别被换掉时马上设回来，不等下一次播放；
// · 设不上、被换过都记进日志，「报告问题」里带着当时的样子（report）。

@MainActor
enum PlaybackAudio {
    private static var observers: [NSObjectProtocol] = []
    /// 媒体服务重启过几次、设回来过几次、最近一次设不上的原因：只给「报告问题」看
    private static var restarts = 0
    private static var repairs = 0
    private static var failure: String?
    private static var lastRepair = Date.distantPast
    private static var lastSet = Date.distantPast

    /// App 启动时一次
    static func start() {
        restore()
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    PlaybackAudio.restarts += 1
                    Perf.log("audio: media services were reset")
                    PlaybackAudio.restore()
                }
            },
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard reason == AVAudioSession.RouteChangeReason.categoryChange.rawValue else { return }
                MainActor.assumeIsolated {
                    // 一秒里只改一次：万一有谁也在抢着设，不和它来回打
                    guard Date().timeIntervalSince(PlaybackAudio.lastRepair) > 1 else { return }
                    PlaybackAudio.check("category change")
                }
            },
        ]
    }

    /// 点开一部（影片、直播、短剧、预告片）：不是「影视」就设回来；看着对也隔一阵重设一遍（连着刷短剧时不用每集都设）。
    /// 声音整个被静音了（iOS 26 起会话有这个开关，App 自己从来不用）也打开
    static func open(_ what: String) {
        check(what)
        if Date().timeIntervalSince(lastSet) > 60 { restore() }
        let s = AVAudioSession.sharedInstance()
        if s.isOutputMuted {
            Perf.log("audio: output was muted at \(what)")
            try? s.setOutputMuted(false)
        }
    }

    /// 还是「影视」这一类吗？不是就设回来，记一笔
    static func check(_ moment: String) {
        let s = AVAudioSession.sharedInstance()
        guard s.category != .playback || s.mode != .moviePlayback else { return }
        repairs += 1
        lastRepair = Date()
        Perf.log("audio: was \(summary) at \(moment), setting it back")
        restore()
    }

    static func restore() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playback, mode: .moviePlayback)
            failure = nil
            lastSet = Date()
        } catch {
            let e = error as NSError
            failure = "\(e.domain) \(e.code)"
            Perf.log("audio: can't set movie playback (\(e.domain) \(e.code))")
            // 「影视」模式设不上：至少把类别设对，静音时照样有声音
            try? s.setCategory(.playback)
        }
    }

    /// 日志里的一句：「Playback/MoviePlayback, volume 0.50, Speaker」
    static var summary: String {
        let s = AVAudioSession.sharedInstance()
        let category = s.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = s.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let out = s.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
        return "\(category)/\(mode)\(s.isOutputMuted ? ", output muted" : "")" + String(format: ", volume %.2f, ", s.outputVolume) + (out.isEmpty ? "no output" : out)
    }

    /// 「报告问题」里的一节（只有类别、音量、出口的种类，没有耳机音箱的名字）
    static func report() -> [String: Any] {
        ["now": summary, "restarts": restarts, "repairs": repairs, "failure": failure ?? ""]
    }
}
