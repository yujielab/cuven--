import Foundation
import Observation
import SwiftUI
import UIKit

// MARK: - 晃动反馈（报告问题）
//
// 用户要求：「添加晃动 iPhone 反馈功能，自动截图当前页面和收集日志和其他信息方便诊断和改进」（UI 参考 ChatGPT 的「报告问题」）。
// 提交到哪：用户选了「上传到 Cuven 服务器」——Cloudflare（Cuven Team）上的 Worker cuven-feedback（https://feedback.cuven.us/report），
// 存进 R2 桶 cuven-feedback（reports/<日期>/<时分秒-编号>/report.json、screenshot.jpg、summary.txt）。Worker 源码不放在这个公开仓库里。
// 流程：在哪一页晃一下手机（「晃动 iPhone 报告问题」开着、App 在前台、没有正在报告）→ 先截下当前整个窗口（还没盖上报告页的样子）
// → 从最上面那一层弹出「报告问题」（UI/FeedbackSheet.swift；播放器、别的弹层盖着时也弹得出来）→ 写描述（截图可以去掉）→ 提交：
// 截图 + 一份 JSON：描述、App 版本、设备、窗口和 Duo 形态、网络、登录和当前标签页、几项设置、App Group 和小组件、
// 最近 800 行诊断日志（Perf.log：只有数量、耗时和状态）、播放器事件。「我的」里也能打开（不用晃），开关也在那里。

extension Notification.Name {
    /// 晃了一下手机（UIWindow.motionEnded）
    static let cuvenDeviceShaken = Notification.Name("CuvenDeviceShaken")
}

extension UIWindow {
    /// 晃动：在窗口这一层接（输入框里的「摇动以撤销」系统自己先处理，这里照常往上传）
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        if motion == .motionShake {
            NotificationCenter.default.post(name: .cuvenDeviceShaken, object: nil)
        }
    }
}

/// 最近的诊断日志：Perf.log 每一行都抄一份（Release 包不写文件，报告问题时从这里取）
enum FeedbackLog {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static let limit = 800
    private static let start = Date()

    static func append(_ line: String) {
        let s = String(format: "+%8.2fs  ", Date().timeIntervalSince(start)) + line
        lock.lock()
        defer { lock.unlock() }
        lines.append(s)
        if lines.count > limit { lines.removeFirst(lines.count - limit) }
    }

    static func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

enum FeedbackError: LocalizedError {
    case server(String)

    var errorDescription: String? {
        switch self {
        case .server(let message): return message
        }
    }
}

@MainActor
@Observable
final class FeedbackCenter {
    static let shared = FeedbackCenter()
    /// 「晃动 iPhone 报告问题」（默认开）
    static let shakeKey = "cuven_shake_feedback"
    static let endpoint = URL(string: "https://feedback.cuven.us/report")!

    /// 报告里要写的 App 状态（App 起来时挂上）
    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored weak var account: AccountStore?
    @ObservationIgnored var tab: AppTab = .home
    /// 导航形态：Duo 侧边一列 / 底下横胶囊 / 系统标签栏
    @ObservationIgnored var layout = "standard"
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?

    static var shakeEnabled: Bool {
        UserDefaults.standard.object(forKey: shakeKey) as? Bool ?? true
    }

    /// 开始听晃动（App 起来时一次）
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .cuvenDeviceShaken, object: nil, queue: .main) { _ in
            Task { @MainActor in FeedbackCenter.shared.shaken() }
        }
        // 设备的温度换档记一笔：报告里看得出什么时候热起来的、那会儿在做什么
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Perf.log("device thermal → \(FeedbackCenter.thermal(ProcessInfo.processInfo.thermalState))") }
        }
    }

    private func shaken() {
        guard Self.shakeEnabled, UIApplication.shared.applicationState == .active else { return }
        open()
    }

    /// 正开着几页带着用户自己的地址、口令的：开着的时候「报告问题」不带截图
    static var coverings = 0

    /// 打开「报告问题」：先截下当前整个窗口，再从最上面那一层弹出来（正在报告就不再弹）
    func open() {
        guard let window = Self.keyWindow(), let root = window.rootViewController else { return }
        var top = root
        while let next = top.presentedViewController { top = next }
        guard !(top is FeedbackHost) else { return }
        // 填服务器地址、用户名的那几页不截（ExternalServersView）
        let shot = Self.coverings > 0 ? nil : Self.snapshot(window)
        Haptics.light()
        top.present(FeedbackHost(screenshot: shot), animated: true)
    }

    static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? scene?.windows.first
    }

    /// 截下整个窗口（最多 2 倍，传上去不会太大）
    static func snapshot(_ window: UIWindow) -> UIImage? {
        guard window.bounds.width > 0, window.bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(2, window.windowScene?.screen.scale ?? 2)
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }

    // MARK: 提交

    /// 提交：一整包 JSON——报告，加上截图（JPEG 的 base64）。成功返回报告编号。
    /// 不用表单（multipart）：cuven.us 前面的防火墙（Cloudflare 的 OWASP 规则）把表单里的图片和日志当成攻击，一律回 403，
    /// 上线两周一份报告都没收到过（用户 2026-12-23 报「无法提交」才查出来）；同样的内容放在 JSON 里就放行
    func submit(description: String, screenshot: UIImage?) async throws -> String {
        var pack: [String: Any] = ["report": makeReport(description: description, hasScreenshot: screenshot != nil)]
        if let jpeg = screenshot?.jpegData(compressionQuality: 0.72) { pack["screenshot"] = jpeg.base64EncodedString() }
        let body = try JSONSerialization.data(withJSONObject: pack, options: [.sortedKeys, .withoutEscapingSlashes])

        var request = URLRequest(url: Self.endpoint, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, reply?["ok"] as? Bool == true, let id = reply?["id"] as? String else {
            switch status {
            case 429: throw FeedbackError.server(L("提交过于频繁。请一分钟后再试。"))
            case 413: throw FeedbackError.server(L("内容过大。请去掉截图后再试。"))
            default:
                // 状态码只记进日志、报给后台（没有报告进来，那边就不知道有人交不上来），不给人看
                Perf.log("feedback failed \(status)")
                Telemetry.shared.event("feedback_fail", "\(status)")
                throw FeedbackError.server(L("无法提交。请稍后再试。"))
            }
        }
        Perf.log("feedback sent \(id)")
        return id
    }

    /// 报告：描述 + 诊断信息（日志只有数量、耗时和状态）
    private func makeReport(description: String, hasScreenshot: Bool) -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let window = Self.keyWindow()
        let size = window?.bounds.size ?? .zero
        let insets = window?.safeAreaInsets ?? .zero
        let device = UIDevice.current
        let process = ProcessInfo.processInfo
        let path = NetworkAuto.shared.currentPath
        let shelf = WidgetExport.shared.shelf
        return [
            "description": description,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "screenshot": hasScreenshot,
            "app": [
                "version": info["CFBundleShortVersionString"] as? String ?? "?",
                "build": info["CFBundleVersion"] as? String ?? "?",
                "bundle": Bundle.main.bundleIdentifier ?? "?",
                "demo": DemoData.enabled
            ] as [String: Any],
            "device": [
                "model": Self.modelIdentifier(),
                "kind": device.model,
                "system": device.systemVersion,
                "idiom": device.userInterfaceIdiom == .pad ? "pad" : "phone",
                "window": "\(Int(size.width))x\(Int(size.height))",
                "safeArea": "\(Int(insets.top))/\(Int(insets.left))/\(Int(insets.bottom))/\(Int(insets.right))",
                "scale": window?.windowScene?.screen.scale ?? 0,
                "layout": layout,
                "lowPower": process.isLowPowerModeEnabled,
                "thermal": Self.thermal(process.thermalState),
                "memoryGB": Double(process.physicalMemory) / 1_073_741_824,
                "footprintMB": Self.footprintMB() ?? -1,
                "freeDiskGB": Self.freeDiskGB() ?? -1,
                "uptimeSec": Int(process.systemUptime),
                "locale": Locale.current.identifier,
                "timeZone": TimeZone.current.identifier
            ] as [String: Any],
            "state": [
                "loggedIn": account?.isLoggedIn ?? false,
                "username": account?.session?.username ?? "",
                "tab": "\(tab)",
                "movies": model?.movies.filter { !$0.isExternal }.count ?? 0,
                "series": model?.ownSeries.count ?? 0,
                "continueWatching": model?.playback.continueWatching.filter { !ExternalPath.isExternal($0.path) }.count ?? 0
            ] as [String: Any],
            "network": [
                "online": path?.online ?? false,
                "kind": path?.kind.rawValue ?? "unknown",
                "expensive": path?.expensive ?? false,
                "constrained": path?.constrained ?? false
            ] as [String: Any],
            "audio": PlaybackAudio.report(),
            "widget": [
                "appGroups": WidgetStore.groupIDs,
                "shelfKind": shelf?.kind.rawValue ?? "none",
                "shelfItems": shelf?.items.count ?? 0
            ] as [String: Any],
            "settings": Self.settings(),
            "logs": FeedbackLog.snapshot(),
            "playerEvents": PlayerDiagnostics.events.snapshot(),
            "perf": Self.perf()
        ]
    }

    /// 流畅度：主线程卡了几次、最长多久、最近几次在哪（StallWatch）；侧边胶囊取色一次多贵（NavAmbient）
    private static func perf() -> [String: Any] {
        var out = StallWatch.shared.summary()
        out["navAmbientSamples"] = NavAmbient.shared.sampleCount
        out["navAmbientSampleMs"] = NavAmbient.shared.sampleCostMs
        // 侧边胶囊的反光走的是哪条路：> 0 是实时（门户视图），0 是取色
        out["navAmbientLive"] = NavAmbient.shared.liveCount
        // iPad 侧边栏的样子包上没有、包的是谁的代理（PadSidebar.swift）
        out["padSidebar"] = PadSidebarStyle.note
        return out
    }

    /// 眼下在哪：标签页 · 导航形态 · 最上面盖着的（播放器、弹层；只留类名尖括号前面那段）
    func screenSummary() -> String {
        var parts = ["\(tab)", layout]
        if let root = Self.keyWindow()?.rootViewController, var top = root.presentedViewController {
            while let next = top.presentedViewController { top = next }
            parts.append(String(String(describing: type(of: top)).prefix { $0 != "<" }))
        }
        return parts.joined(separator: " · ")
    }

    /// 上传不了时（服务器拦着、没网）改用系统的分享：报告 JSON 和截图写成两个临时文件
    func exportFiles(description: String, screenshot: UIImage?) -> [URL]? {
        let report = makeReport(description: description, hasScreenshot: screenshot != nil)
        guard let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cuven-report", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = format.string(from: Date())
        let file = dir.appendingPathComponent("cuven-report-\(stamp).json")
        guard (try? json.write(to: file, options: .atomic)) != nil else { return nil }
        var files = [file]
        if let jpeg = screenshot?.jpegData(compressionQuality: 0.8) {
            let shot = dir.appendingPathComponent("cuven-screenshot-\(stamp).jpg")
            if (try? jpeg.write(to: shot, options: .atomic)) != nil { files.append(shot) }
        }
        Perf.log("feedback exported for sharing")
        return files
    }

    /// 几项会影响播放和版面的设置（原样的值）
    private static func settings() -> [String: String] {
        let keys = [Compat.key, FrameInterpolation.key, FrameInterpolation.diagnosticsKey, PlayerDiagnostics.key,
                    PlayerCoordinator.autoplayKey, TrackPrefs.audioKey, TrackPrefs.subtitleKey, ProfileKeys.networkSpeed, shakeKey]
        var out: [String: String] = [:]
        for key in keys {
            if let value = UserDefaults.standard.object(forKey: key) { out[key] = "\(value)" }
        }
        return out
    }

    /// 机型代号（iPhone17,1 这种）
    private static func modelIdentifier() -> String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func thermal(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// 这个 App 现在占了多少内存（和系统「设置」里看到的同一个数）
    private static func footprintMB() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int(info.phys_footprint / 1_048_576)
    }

    private static func freeDiskGB() -> Double? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let bytes = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage else { return nil }
        return (Double(bytes) / 1e8).rounded() / 10
    }
}
