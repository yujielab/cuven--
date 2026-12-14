import Foundation
import QuartzCore
import UIKit

// MARK: - 主线程卡顿记录（Release 包里也开）
//
// 用户要求「改进和优化流畅程度和 debug，不降低视觉效果」：真机上哪里卡，以前只有 Debug 包的看门狗（卡 1 秒以上）记，
// 用户装的 Release 包里什么也不记。现在在主线程的 run loop 上挂两个观察者：醒来（最先跑）到要睡（最后跑，
// Core Animation 交完这一帧之后）之间就是主线程连着忙的一段——这一段里画面交不出新的一帧。
// 一段 34 毫秒以上（60 Hz 上掉 2 帧，看得出一顿）记个数；100 毫秒以上再记一笔：多久、哪个标签页、导航形态、
// 最上面盖着什么、App 起来第几秒，进 Perf.log（晃动报告里的日志带着）和报告的 perf 一节（各档次数、最长、最近 20 次）。
// 很轻：每次醒来、睡去各一次回调，只记个时间；App 不在前台时不算。

final class StallWatch: @unchecked Sendable {
    static let shared = StallWatch()

    private struct Stall {
        let ms: Int
        /// App 起来多少秒
        let at: Int
        let screen: String
    }

    private static let keep = 20

    private let lock = NSLock()
    private let launch = CACurrentMediaTime()
    private var observers: [CFRunLoopObserver] = []
    /// 主线程这一段从什么时候开始忙（0：在睡）；只在主线程上读写
    private var busySince: CFTimeInterval = 0
    // 下面这些在锁里
    private var hitches = 0
    private var stalls = 0
    private var long = 0
    private var hangs = 0
    private var worst = 0
    private var recent: [Stall] = []

    /// App 起来时一次
    @MainActor func start() {
        guard observers.isEmpty else { return }
        let main = CFRunLoopGetMain()
        // 醒来：排在所有观察者最前面，开始计时
        let wake = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            self?.busySince = CACurrentMediaTime()
        }
        // 要睡：排在所有观察者最后面（Core Animation 交完这一帧之后），这一段到这里结束
        let sleep = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            self?.idle()
        }
        guard let wake, let sleep else { return }
        CFRunLoopAddObserver(main, wake, .commonModes)
        CFRunLoopAddObserver(main, sleep, .commonModes)
        observers = [wake, sleep]
    }

    /// 在主线程上：连着忙的这一段结束了
    private func idle() {
        let began = busySince
        busySince = 0
        guard began > 0 else { return }
        let ms = Int(((CACurrentMediaTime() - began) * 1000).rounded())
        guard ms >= 34 else { return }
        let (active, screen) = MainActor.assumeIsolated { () -> (Bool, String) in
            let on = UIApplication.shared.applicationState == .active
            return (on, on && ms >= 100 ? FeedbackCenter.shared.screenSummary() : "")
        }
        guard active else { return }
        lock.lock()
        hitches += 1
        if ms >= 100 {
            stalls += 1
            recent.append(Stall(ms: ms, at: Int(CACurrentMediaTime() - launch), screen: screen))
            if recent.count > Self.keep { recent.removeFirst(recent.count - Self.keep) }
        }
        if ms >= 250 { long += 1 }
        if ms >= 1000 { hangs += 1 }
        worst = max(worst, ms)
        lock.unlock()
        if ms >= 100 { Perf.log("stall \(ms) ms · \(screen)") }
    }

    /// 报告里的 perf 一节：各档次数（34 / 100 / 250 / 1000 毫秒以上）、最长多久、最近 20 次（App 起来第几秒、多久、在哪）
    func summary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "hitches34ms": hitches,
            "stalls100ms": stalls,
            "long250ms": long,
            "hangs1s": hangs,
            "worstMs": worst,
            "recent": recent.map { "+\($0.at)s \($0.ms) ms · \($0.screen)" }
        ]
    }
}
