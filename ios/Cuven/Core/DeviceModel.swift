import UIKit

// MARK: - 这台设备是什么机型
//
// 用户要求（2026-12-21「fix 目前登录的设备列表和处理管线有问题」）：以前登录时一律报「iPhone · Cuven」「iPad · Cuven」，
// 「登录的设备」里几台 iPhone、几台 iPad 认不出谁是谁。现在报机型：iPhone 17 Pro、iPad（第 9 代）、iPad Air 13 英寸（M2）……
// 认机型：系统给的机型代号（iPhone18,1 这种）对下面这张表。iPhone Duo（可折叠）先看屏：只有它的 iPhone 短边超过 440 点（DuoLayout）。
// 表里没有的（比这张表新的机型）写「iPhone」「iPad」。名字跟着登录那一刻的界面语言（后端存的是一句话，不跟着改）。

enum DeviceModel {
    /// 机型代号：iPhone18,1、iPad12,1……（模拟器里是它模拟的那一台）
    static let identifier: String = {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty { return sim }
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }()

    /// 给人看的名字（「登录的设备」、新设备登录提醒）
    @MainActor
    static var name: String {
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        if phone, isDuo { return "iPhone Duo" }
        if let spec = table[identifier] { return spec.name }
        return phone ? "iPhone" : (UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : UIDevice.current.model)
    }

    /// iPhone Duo：只有它的 iPhone 短边超过 440 点（折起 440–600、展开 600 以上；DuoLayout 同一条线）
    @MainActor
    private static var isDuo: Bool {
        let size = DuoLayout.initialWindowSize
        let screen = size == .zero ? (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.bounds.size ?? .zero) : size
        return min(screen.width, screen.height) > 440
    }

    private struct Spec {
        var base: String
        var inch: String? = nil
        var gen: Int? = nil
        var chip: String? = nil

        /// iPad Pro 11 英寸（第 4 代）/ iPad Pro 11-inch (4th generation)、iPad Air 13 英寸（M2）、iPad（第 9 代）
        var name: String {
            var out = base
            if let inch { out = L("\(out) \(inch) 英寸") }
            if let gen {
                // 英文是序数词（9th），中文是数字
                let g = L10n.isEnglish ? DeviceModel.ordinal(gen) : "\(gen)"
                out = L("\(out)（第 \(g) 代）")
            } else if let chip {
                out = L("\(out)（\(chip)）")
            }
            return out
        }
    }

    fileprivate static func ordinal(_ n: Int) -> String {
        let tens = n % 100
        if (11...13).contains(tens) { return "\(n)th" }
        switch n % 10 {
        case 1: return "\(n)st"
        case 2: return "\(n)nd"
        case 3: return "\(n)rd"
        default: return "\(n)th"
        }
    }

    /// 能装 iOS / iPadOS 26 的机型（App 最低 26.0）
    private static let table: [String: Spec] = {
        var t: [String: Spec] = [:]
        func add(_ ids: [String], _ s: Spec) { for id in ids { t[id] = s } }
        // iPhone
        add(["iPhone12,1"], Spec(base: "iPhone 11"))
        add(["iPhone12,3"], Spec(base: "iPhone 11 Pro"))
        add(["iPhone12,5"], Spec(base: "iPhone 11 Pro Max"))
        add(["iPhone12,8"], Spec(base: "iPhone SE", gen: 2))
        add(["iPhone13,1"], Spec(base: "iPhone 12 mini"))
        add(["iPhone13,2"], Spec(base: "iPhone 12"))
        add(["iPhone13,3"], Spec(base: "iPhone 12 Pro"))
        add(["iPhone13,4"], Spec(base: "iPhone 12 Pro Max"))
        add(["iPhone14,4"], Spec(base: "iPhone 13 mini"))
        add(["iPhone14,5"], Spec(base: "iPhone 13"))
        add(["iPhone14,2"], Spec(base: "iPhone 13 Pro"))
        add(["iPhone14,3"], Spec(base: "iPhone 13 Pro Max"))
        add(["iPhone14,6"], Spec(base: "iPhone SE", gen: 3))
        add(["iPhone14,7"], Spec(base: "iPhone 14"))
        add(["iPhone14,8"], Spec(base: "iPhone 14 Plus"))
        add(["iPhone15,2"], Spec(base: "iPhone 14 Pro"))
        add(["iPhone15,3"], Spec(base: "iPhone 14 Pro Max"))
        add(["iPhone15,4"], Spec(base: "iPhone 15"))
        add(["iPhone15,5"], Spec(base: "iPhone 15 Plus"))
        add(["iPhone16,1"], Spec(base: "iPhone 15 Pro"))
        add(["iPhone16,2"], Spec(base: "iPhone 15 Pro Max"))
        add(["iPhone17,1"], Spec(base: "iPhone 16 Pro"))
        add(["iPhone17,2"], Spec(base: "iPhone 16 Pro Max"))
        add(["iPhone17,3"], Spec(base: "iPhone 16"))
        add(["iPhone17,4"], Spec(base: "iPhone 16 Plus"))
        add(["iPhone17,5"], Spec(base: "iPhone 16e"))
        add(["iPhone18,1"], Spec(base: "iPhone 17 Pro"))
        add(["iPhone18,2"], Spec(base: "iPhone 17 Pro Max"))
        add(["iPhone18,3"], Spec(base: "iPhone 17"))
        add(["iPhone18,4"], Spec(base: "iPhone Air"))
        // iPad
        add(["iPad11,6", "iPad11,7"], Spec(base: "iPad", gen: 8))
        add(["iPad12,1", "iPad12,2"], Spec(base: "iPad", gen: 9))
        add(["iPad13,18", "iPad13,19"], Spec(base: "iPad", gen: 10))
        add(["iPad15,7", "iPad15,8"], Spec(base: "iPad", chip: "A16"))
        add(["iPad11,1", "iPad11,2"], Spec(base: "iPad mini", gen: 5))
        add(["iPad14,1", "iPad14,2"], Spec(base: "iPad mini", gen: 6))
        add(["iPad16,1", "iPad16,2"], Spec(base: "iPad mini", chip: "A17 Pro"))
        add(["iPad11,3", "iPad11,4"], Spec(base: "iPad Air", gen: 3))
        add(["iPad13,1", "iPad13,2"], Spec(base: "iPad Air", gen: 4))
        add(["iPad13,16", "iPad13,17"], Spec(base: "iPad Air", gen: 5))
        add(["iPad14,8", "iPad14,9"], Spec(base: "iPad Air", inch: "11", chip: "M2"))
        add(["iPad14,10", "iPad14,11"], Spec(base: "iPad Air", inch: "13", chip: "M2"))
        add(["iPad15,3", "iPad15,4"], Spec(base: "iPad Air", inch: "11", chip: "M3"))
        add(["iPad15,5", "iPad15,6"], Spec(base: "iPad Air", inch: "13", chip: "M3"))
        add(["iPad8,1", "iPad8,2", "iPad8,3", "iPad8,4"], Spec(base: "iPad Pro", inch: "11", gen: 1))
        add(["iPad8,5", "iPad8,6", "iPad8,7", "iPad8,8"], Spec(base: "iPad Pro", inch: "12.9", gen: 3))
        add(["iPad8,9", "iPad8,10"], Spec(base: "iPad Pro", inch: "11", gen: 2))
        add(["iPad8,11", "iPad8,12"], Spec(base: "iPad Pro", inch: "12.9", gen: 4))
        add(["iPad13,4", "iPad13,5", "iPad13,6", "iPad13,7"], Spec(base: "iPad Pro", inch: "11", gen: 3))
        add(["iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11"], Spec(base: "iPad Pro", inch: "12.9", gen: 5))
        add(["iPad14,3", "iPad14,4"], Spec(base: "iPad Pro", inch: "11", gen: 4))
        add(["iPad14,5", "iPad14,6"], Spec(base: "iPad Pro", inch: "12.9", gen: 6))
        add(["iPad16,3", "iPad16,4"], Spec(base: "iPad Pro", inch: "11", chip: "M4"))
        add(["iPad16,5", "iPad16,6"], Spec(base: "iPad Pro", inch: "13", chip: "M4"))
        return t
    }()
}
