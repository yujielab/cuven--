import Foundation
import QuartzCore
import UIKit

// MARK: - 主线程卡顿记录（Release 包里也开）
//
// 用户要求「改进和优化流畅程度和 debug，不降低视觉效果」：真机上哪里卡，以前只有 Debug 包的看门狗（卡 1 秒以上）记，
// 用户装的 Release 包里什么也不记。现在后台每 0.25 秒往主线程丢一个空块，看它多久才轮到：晚了 100 毫秒以上
// （120 Hz 屏上约 12 帧）就记一笔——卡了多久、当时在哪个标签页、什么导航形态、最上面盖着什么、App 起来多久。
// 记进 Perf.log（晃动报告里的日志带着）和报告的 perf 一节（次数、最长、最近 20 次）。
// 很轻：主线程上每秒 4 个空块。App 不在前台时不算（挂起时块一直等着，回来那一下不是卡顿）。

final class StallWatch: @unchecked Sendable {
    static let shared = StallWatch()

    private struct Stall {
        let ms: Int
        /// App 起来多少秒
        let at: Int
        let screen: String
    }

    private static let threshold: CFTimeInterval = 0.1
    private static let interval: TimeInterval = 0.25
    private static let keep = 20

    private let queue = DispatchQueue(label: "us.cuven.stall-watch", qos: .utility)
    private let lock = NSLock()
    private let launch = CACurrentMediaTime()
    private var started = false
    /// 在前台的这一段的编号：进后台、回前台都换一个（跨了这两件事的块不算）
    private var epoch = 0
    private var active = true
    private var stalls: [Stall] = []
    private var total = 0
    private var worst = 0

    /// App 起来时一次
    @MainActor func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        active = UIApplication.shared.applicationState == .active
        lock.unlock()
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setActive(true)
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setActive(false)
        }
        queue.async { self.ping() }
    }

    private func setActive(_ on: Bool) {
        lock.lock()
        active = on
        epoch += 1
        lock.unlock()
    }

    private func ping() {
        lock.lock()
        let sentEpoch = epoch, wasActive = active
        lock.unlock()
        let sent = CACurrentMediaTime()
        DispatchQueue.main.async {
            let lag = CACurrentMediaTime() - sent
            if wasActive, lag >= Self.threshold { self.record(lag: lag, epoch: sentEpoch) }
            self.queue.asyncAfter(deadline: .now() + Self.interval) { self.ping() }
        }
    }

    /// 在主线程上：记一笔（这一段中途进过后台的不算）
    private func record(lag: CFTimeInterval, epoch sentEpoch: Int) {
        lock.lock()
        let same = sentEpoch == epoch && active
        lock.unlock()
        guard same else { return }
        let ms = Int((lag * 1000).rounded())
        let at = Int(CACurrentMediaTime() - launch)
        let screen = MainActor.assumeIsolated { FeedbackCenter.shared.screenSummary() }
        lock.lock()
        total += 1
        worst = max(worst, ms)
        stalls.append(Stall(ms: ms, at: at, screen: screen))
        if stalls.count > Self.keep { stalls.removeFirst(stalls.count - Self.keep) }
        lock.unlock()
        Perf.log("stall \(ms) ms · \(screen)")
    }

    /// 报告里的 perf 一节：卡了几次、最长多久、最近 20 次（App 起来第几秒、多久、在哪）
    func summary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "stalls": total,
            "worstMs": worst,
            "recent": stalls.map { "+\($0.at)s \($0.ms) ms · \($0.screen)" }
        ]
    }
}
