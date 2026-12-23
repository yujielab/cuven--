import Foundation
import Darwin
import MachO
import UIKit

// MARK: - 运行时加固（防分析 / 防拆包）
//
// 发出去的是未签名 IPA（各人用自己的 Apple ID 重签），二进制没有 App Store 的 FairPlay 加密，
// 谁拿到包都能静态扒、动态挂调试器 / 注入。这里做三件运行时的事，和编译期的符号剥离（project.yml）、
// 字符串混淆（Obfuscation.swift）、CI 里的二次 strip（ios.yml）合起来，抬高「分析 + 重打包 + 挂钩」的门槛：
//
//   1. 反调试：开机 ptrace(PT_DENY_ATTACH)，挡住事后用 lldb / debugserver 挂上来（Release 才做）。
//      对正常用户是空操作——没人给自己的 App 挂调试器。
//   2. 认出被注入 / 被挂钩：已加载镜像里出现 Frida、Substrate 这一类越狱注入框架的名字，或设了
//      DYLD_INSERT_LIBRARIES，就是这台在挂钩这个 App（破解 / 拆包几乎必走这步）。正常、没动过的包里
//      绝不会有这些，所以认出来就当作「被动过」。
//   3. 认出越狱：常见越狱痕迹（文件、能不能写沙盒外）。越狱本身有误报可能，只记一个旗标、不拦任何功能。
//
// 对功能的影响，守着主人「不许坏掉现有功能」这条：
//   · 反调试是空操作；正常用户感觉不到。
//   · 只有「被注入」这个零误报的信号会真的拦东西（enforce 开着时）：拦法是让网络请求就地当成连不上
//     （status 0），复用 App 本来就有的「连不上」那条路——登录、播放都走不动，但界面不崩、不弹新东西。
//     正常用户永远不是「被注入」，碰不到这条。要整个关掉就把 enforce 改成 false，一行的事。
//   · 越狱旗标只是记着，不拦功能（避免误伤越狱但没恶意的用户）。
//
// CI 截图 / UI 测试（模拟器、-CuvenDemo YES）一律不启用，免得干扰那几条流水线。

enum Hardening {
    /// 认出「被注入」时要不要真的拦（见文件头）。关掉只剩反调试与旗标，不影响任何功能。
    static let enforce = true

    /// 开机时看到调试器挂着（sysctl P_TRACED）
    private(set) static var debuggerSeen = false
    /// 已加载镜像里有越狱注入框架，或设了 DYLD_INSERT_LIBRARIES（破解 / 拆包 / 挂钩的痕迹）——零误报
    private(set) static var injected = false
    /// 这台像是越狱了（有误报可能，只记不拦）
    private(set) static var jailbroken = false

    /// 被动过手脚的强信号（会据此拦网络，enforce 开着时）
    static var tampered: Bool { injected }
    /// 网络层据此判断要不要就地当作连不上
    static var blocksNetwork: Bool { enforce && injected }

    private static var started = false

    /// 开机叫一次（CuvenApp.init）。模拟器、演示数据不启用
    static func activate() {
        #if targetEnvironment(simulator)
        return
        #else
        guard !started else { return }
        started = true
        if DemoData.enabled { return }
        denyDebugger()
        refresh()
        // 回到前台再认一遍：有人可能在开机之后才挂上来 / 注入
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                   object: nil, queue: .main) { _ in refresh() }
        #endif
    }

    /// 重新采一遍三个旗标
    static func refresh() {
        debuggerSeen = isDebugged()
        injected = hasInjection()
        jailbroken = looksJailbroken()
    }

    // MARK: 反调试

    /// ptrace(PT_DENY_ATTACH)：这个进程以后不许被调试器挂上来。ptrace 不在公开 SDK 头里，用 dlsym 取。
    /// Debug 构建不做（本地还要能用 Xcode 调试）
    private static func denyDebugger() {
        #if !DEBUG
        typealias PtraceFn = @convention(c) (CInt, pid_t, UnsafeMutableRawPointer?, CInt) -> CInt
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "ptrace") else { return }
        let ptrace = unsafeBitCast(sym, to: PtraceFn.self)
        _ = ptrace(31, 0, nil, 0)   // PT_DENY_ATTACH = 31
        #endif
    }

    /// 调试器挂着没有：进程信息里的 P_TRACED 位
    private static func isDebugged() -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return false }
        let pTraced: Int32 = 0x0000_0800   // P_TRACED
        return (info.kp_proc.p_flag & pTraced) != 0
    }

    // MARK: 被注入 / 被挂钩

    /// 越狱注入 / 挂钩框架的名字片段（正常、没动过的 App 里绝不会出现）。全小写比
    private static let injectionNames = [
        "frida", "fridagadget", "cynject", "cycript", "libcycript",
        "substrate", "mobilesubstrate", "cydiasubstrate",
        "libhooker", "substitute", "rocketbootstrap"
    ]

    private static func hasInjection() -> Bool {
        if getenv("DYLD_INSERT_LIBRARIES") != nil { return true }
        let count = _dyld_image_count()
        var i: UInt32 = 0
        while i < count {
            if let c = _dyld_get_image_name(i) {
                let name = String(cString: c).lowercased()
                for bad in injectionNames where name.contains(bad) { return true }
            }
            i += 1
        }
        return false
    }

    // MARK: 越狱痕迹（只记不拦）

    private static let jailbreakPaths = [
        "/Applications/Cydia.app", "/Applications/Sileo.app", "/Applications/Zebra.app",
        "/Library/MobileSubstrate/MobileSubstrate.dylib", "/usr/sbin/sshd", "/bin/bash",
        "/bin/sh", "/etc/apt", "/private/var/lib/apt", "/usr/libexec/cydia",
        "/var/jb", "/private/var/jb"
    ]

    private static func looksJailbroken() -> Bool {
        let fm = FileManager.default
        for p in jailbreakPaths where fm.fileExists(atPath: p) { return true }
        // 能不能写到沙盒外面（越狱后沙盒被打开）：正常设备写不进去
        let probe = "/private/" + UUID().uuidString
        if (try? "x".write(toFile: probe, atomically: true, encoding: .utf8)) != nil {
            try? fm.removeItem(atPath: probe)
            return true
        }
        return false
    }
}
