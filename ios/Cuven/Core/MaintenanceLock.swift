import SwiftUI
import UIKit

// MARK: - 后台「锁定所有人的 App」
//
// 用户要求（2026-12-20）：「允许后台锁定所有人的App 显示 Cuven Max正在进行内部数据迁移 请等待片刻」，
// 底图是用户给的那张（黑底上糊开的 Cuven max，Assets 里的 MigrationBackdrop）。
// security.cuven.us「片库」页锁定以后：
//   · App 开着时每分钟问一次 /v1/app/status（锁着时 15 秒一次，回到前台马上问），后端设置一两分钟内到；
//   · 锁着就在最上层另开一个整屏窗口盖住（播放器、弹出来的页面都盖住），正在放的停下；解了自己淡出，App 接着用；
//   · 上一次的结果记在本机（6 小时内有效）：锁着时重开 App，一出来就盖上，不先露出片库；
//   · 放行的账户（控制台里填的）后端回 null：照常能用。

@MainActor
final class MaintenanceLock {
    static let shared = MaintenanceLock()

    struct Info: Codable, Equatable {
        var title: String
        var message: String
        var at: Double?
    }

    private struct Payload: Decodable { let lock: Info? }
    private struct Stored: Codable { let info: Info?; let savedAt: Double }

    private let storeKey = "cuven.maintenance.v1"
    private(set) var info: Info?
    private var loop: Task<Void, Never>?
    private var windows: [UIWindow] = []
    private var started = false

    /// App 启动时调一次（CuvenApp.init）
    func start() {
        guard !started, !DemoData.enabled else { return }
        started = true
        if let d = UserDefaults.standard.data(forKey: storeKey), let s = try? JSONDecoder().decode(Stored.self, from: d),
           Date().timeIntervalSince1970 - s.savedAt < 6 * 3600 {
            info = s.info
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loop?.cancel(); self?.loop = nil }
        }
        // 窗口场景连上 / 回到前台（启动时、iPad 多开一个窗口）：锁着就盖上
        nc.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if let self, let i = self.info { self.cover(i) } }
        }
        resume()
    }

    private func resume() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                let locked = self?.info != nil
                try? await Task.sleep(for: .seconds(locked ? 15 : 60))
            }
        }
    }

    private func check() async {
        guard let url = URL(string: SecurityAPI.base + "/v1/app/status") else { return }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        // 登录着就带上令牌：控制台里放行的账户后端回 null
        if case .success(let t) = await TokenBroker.shared.token() { r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await URLSession.shared.data(for: r),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let p = try? JSONDecoder().decode(Payload.self, from: data) else { return }   // 问不到：照旧
        apply(p.lock)
    }

    private func apply(_ new: Info?) {
        if let d = try? JSONEncoder().encode(Stored(info: new, savedAt: Date().timeIntervalSince1970)) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
        guard new != info || (new != nil && windows.isEmpty) else { return }
        let wasLocked = info != nil
        info = new
        if let new {
            cover(new)
            if !wasLocked { PlayerCoordinator.shared.pauseForMaintenance() }
        } else {
            uncover()
        }
    }

    /// 每个连着的窗口场景都盖一个整屏窗口（已经盖着的换上新文字）
    private func cover(_ i: Info) {
        windows.removeAll { $0.windowScene == nil }
        // 键盘收起来（搜索框之类）：盖着的时候不能还往下面的输入框里打字
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            if let w = windows.first(where: { $0.windowScene === scene }) {
                (w.rootViewController as? UIHostingController<MaintenanceScreen>)?.rootView = MaintenanceScreen(info: i)
                continue
            }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 20                       // 比播放器的加载画面（.alert + 1）还高
            w.backgroundColor = .clear
            let host = UIHostingController(rootView: MaintenanceScreen(info: i))
            host.view.backgroundColor = .clear
            w.rootViewController = host
            w.isHidden = false
            windows.append(w)
        }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    private func uncover() {
        let ws = windows
        windows = []
        guard !ws.isEmpty else { return }
        let reduce = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: reduce ? 0.01 : 0.4, delay: 0, options: [.curveEaseOut]) {
            ws.forEach { $0.alpha = 0 }
        } completion: { _ in
            ws.forEach { $0.isHidden = true }
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }
}

/// 整屏：黑底上糊开的 Cuven max（慢慢呼吸），中间是后台填的标题和说明，下面一个小转圈
struct MaintenanceScreen: View {
    let info: MaintenanceLock.Info
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var breathe = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Image("MigrationBackdrop")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 820)
                .opacity(breathe ? 1 : 0.6)
                .padding(.horizontal, 6)
                .accessibilityHidden(true)
            VStack(spacing: 10) {
                Text(info.title)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                Text(info.message)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.62))
                ProgressView()
                    .tint(.white.opacity(0.75))
                    .padding(.top, 14)
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
        .contentShape(Rectangle())
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: reduceMotion ? 0.01 : 0.45)) { shown = true }
            if reduceMotion { breathe = true; return }
            withAnimation(.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) { breathe = true }
        }
        .preferredColorScheme(.dark)
    }
}
