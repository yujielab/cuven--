import AppIntents
import Foundation

// MARK: - 快捷指令、Siri、操作按钮、系统搜索：「继续观看」
//
// 只把 App 打开、交给点通知走的那条路（AppNav.notice → RootView.openNotice），这里不碰界面、不碰播放器。
// 名字、说明是编译时抄进系统的，只能写死在这里，不能包 L()：英文在 Resources/en.lproj/Localizable.strings。
// 不带参数：发布版去掉了反射里的字段名（project.yml 的 SWIFT_REFLECTION_METADATA_LEVEL），带影片参数的在发布版里
// 多半认不出选的是哪一部。照片名找、打开哪一部走系统搜索（Core/SpotlightIndex.swift）

struct ContinueWatchingIntent: AppIntent {
    static let title: LocalizedStringResource = "继续观看"
    static let description = IntentDescription("从上次停下的地方接着放。")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppNav.shared.notice = DeepLink.url(.resume)
        return .result()
    }
}

struct CuvenShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ContinueWatchingIntent(),
                    phrases: ["在\(.applicationName)中继续观看", "用\(.applicationName)继续观看", "Continue watching in \(.applicationName)"],
                    shortTitle: "继续观看", systemImageName: "play.fill")
    }
}

extension AppModel {
    /// 接着放「继续观看」的头一部（没有网时是放得了的头一部）。没有的就停在主页。
    /// 先等别的设备上看到哪儿合进来（最多两秒）：手机上刚看过，这台记着的还是旧的
    func resumeFirst() {
        guard !MaintenanceLock.shared.isUp else { return }
        let was = PlayerCoordinator.shared.showing?.turn
        Task {
            await CloudSync.shared.caughtUp(within: 2)
            // 等的这一会儿里人自己点了别的片、进了一起看：不抢
            if let now = PlayerCoordinator.shared.showing?.turn, now != was { return }
            guard !MaintenanceLock.shared.isUp, !WatchParty.shared.inRoom else { return }
            let all = continueWatching, kept = NetworkAuto.shared.offline ? all.first { ExternalStore.shared.playsOffline($0.path) } : nil
            guard let e = kept ?? all.first else { return }
            PlayerCoordinator.shared.resume(e, model: self)
        }
    }
}
