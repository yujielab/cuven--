import SwiftUI
import UIKit

// MARK: - 后台「锁定所有人的 App」+ 强制更新闸门
//
// 用户要求（2026-12-20）：「允许后台锁定所有人的App 显示 Cuven Max正在进行内部数据迁移 请等待片刻」，
// 底图是用户给的那张（黑底上糊开的 Cuven max，Assets 里的 MigrationBackdrop）。
// security.cuven.us「片库」页锁定以后：
//   · App 开着时每分钟问一次 /v1/app/status（锁着时 15 秒一次，回到前台马上问），后端设置一两分钟内到；
//   · 锁着就在最上层另开一个整屏窗口盖住（播放器、弹出来的页面都盖住），正在放的停下；解了自己淡出，App 接着用；
//   · 上一次的结果记在本机（6 小时内有效）：锁着时重开 App，一出来就盖上，不先露出片库；
//   · 放行的账户（控制台里填的）后端回 null：照常能用。
//
// 强制更新闸门（用户要求 2026-12-20：「后台可以强制所有用户升级最新版本」）：
//   · /v1/app/status 另带 update { minBuild, title, message, url }；本机 CFBundleVersion < minBuild 就整屏拦住、
//     给一个「前往更新」按钮开 url（后端给的，2026-12-26 起是 www.cuven.us/download；旧的 share.cuven.us 会转过去）；比较在本机做，后端只下发门槛。
//   · 更新闸门优先于数据迁移锁（版本太旧，等迁移也没用）。两样共用同一套盖屏窗口，一次只盖一个。
//
// 冻结账号（用户要求 2026-12-20：控制台用户详情「冻结账号」）：带着这个账户的令牌问，/v1/app/status 多回 frozen
// { title, message, detail }，盖 FrozenScreen（整屏模糊 + 钥匙动图）。冻结优先于更新和迁移锁；直播、短剧播放回 403 account_frozen 时马上再问一次。

@MainActor
final class MaintenanceLock {
    static let shared = MaintenanceLock()

    struct Info: Codable, Equatable {
        var title: String
        var message: String
        var at: Double?
        /// "update"：服务端借这一屏给旧版下发的「请更新」。新版不当迁移锁用（新版看 update，自己出带按钮的那一屏）
        var kind: String?
    }

    struct Update: Codable, Equatable {
        var minBuild: Int
        var title: String
        var message: String
        var url: String
    }

    /// 这个账户被后台冻结了（用户要求 2026-12-20，控制台用户详情「冻结账号」）：整屏模糊 + 钥匙动图 + 三段字（FrozenScreen）。
    /// 只有带着这个账户的令牌问才回；解除以后下一次问就是 nil，冻结页淡出
    struct Frozen: Codable, Equatable {
        var title: String
        var message: String
        var detail: String
        var at: Double?
    }

    /// 当前该盖哪一屏（冻结 > 更新 > 迁移锁：冻结着更新了也没用）
    enum Overlay: Equatable { case maintenance(Info); case update(Update); case frozen(Frozen) }

    private struct Payload: Decodable { let lock: Info?; let update: Update?; let frozen: Frozen? }
    /// frozen 是后加的：以前存的那份没有这个键，解出来就是 nil
    private struct Stored: Codable { let info: Info?; let update: Update?; let frozen: Frozen?; let savedAt: Double }

    /// v2：旧版（≤920）在 v1 里可能存着服务端下发的「请更新」锁（旧版存的时候会把 kind 丢掉，认不出来）。
    /// 升级上来要是照用，刚更新完还会先看到「请更新」、断网时还下不去，所以换个键，v1 那份不读
    private let storeKey = "cuven.maintenance.v2"
    private(set) var info: Info?
    private(set) var update: Update?
    private(set) var frozen: Frozen?
    private var loop: Task<Void, Never>?
    private var windows: [UIWindow] = []
    private var started = false
    private var shownOverlay: Overlay?

    /// 本机版本号（CFBundleVersion）
    private var appBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }

    /// 现在该盖什么：账户冻结着 → 冻结页；有更新门槛且本机低于它 → 更新；否则锁着 → 迁移；都没有 → nil
    private var overlay: Overlay? {
        if let f = frozen { return .frozen(f) }
        if let u = update, u.minBuild > 0, appBuild < u.minBuild { return .update(u) }
        if let i = info { return .maintenance(i) }
        return nil
    }

    /// 整屏盖着：底下不能自己放起来（别的设备点名、快捷指令）
    var isUp: Bool { overlay != nil }

    /// App 启动时调一次（CuvenApp.init）
    func start() {
        guard !started, !DemoData.enabled else { return }
        started = true
        UserDefaults.standard.removeObject(forKey: "cuven.maintenance.v1")   // 旧版存的那份（见 storeKey）
        if let d = UserDefaults.standard.data(forKey: storeKey), let s = try? JSONDecoder().decode(Stored.self, from: d),
           Date().timeIntervalSince1970 - s.savedAt < 6 * 3600 {
            info = Self.ownLock(s.info)
            update = s.update
            frozen = s.frozen
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loop?.cancel(); self?.loop = nil }
        }
        // 窗口场景连上 / 回到前台（启动时、iPad 多开一个窗口）：该盖就盖
        nc.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.render() }
        }
        resume()
    }

    private func resume() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                let active = self?.overlay != nil
                try? await Task.sleep(for: .seconds(active ? 15 : 60))
            }
        }
    }

    private func check() async {
        guard let url = URL(string: SecurityAPI.base + "/v1/app/status") else { return }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        // 带上 build 号：服务端认出是新版，不会借这一屏给它下发旧版的「请更新」
        r.setValue(SecurityAPI.buildNumber, forHTTPHeaderField: SecurityAPI.buildHeader)
        // 登录着就带上令牌：控制台里放行的账户后端回 null
        if case .success(let t) = await TokenBroker.shared.token() { r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await URLSession.shared.data(for: r),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let p = try? JSONDecoder().decode(Payload.self, from: data) else { return }   // 问不到：照旧
        apply(lock: Self.ownLock(p.lock), upd: p.update, frozen: p.frozen)
    }

    /// 服务端借迁移锁那一屏给旧版下发的东西，新版不当迁移锁：
    /// 「请更新」（kind: update；新版看 update，够新就不拦，太旧自己出带按钮的那一屏）、冻结（kind: frozen；新版看 frozen，出 FrozenScreen）
    private static func ownLock(_ i: Info?) -> Info? {
        guard let i else { return nil }
        return i.kind == "update" || i.kind == "frozen" ? nil : i
    }

    /// 服务端说这个版本太旧（426）：马上问一次（5 秒内只问一次），「前往更新」那一屏立刻出来
    private var lastKick = Date.distantPast
    func refreshNow() {
        guard started, Date().timeIntervalSince(lastKick) > 5 else { return }
        lastKick = Date()
        resume()
    }

    private func apply(lock newLock: Info?, upd newUpdate: Update?, frozen newFrozen: Frozen?) {
        if let d = try? JSONEncoder().encode(Stored(info: newLock, update: newUpdate, frozen: newFrozen, savedAt: Date().timeIntervalSince1970)) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
        let wasActive = overlay != nil
        info = newLock
        update = newUpdate
        frozen = newFrozen
        render()
        if overlay != nil, !wasActive { PlayerCoordinator.shared.pauseForMaintenance() }
    }

    /// 按现在该盖什么盖；没有就撤
    private func render() {
        guard let ov = overlay else { uncover(); return }
        cover(ov)
    }

    /// 每个连着的窗口场景都盖一个整屏窗口（已经盖着同样的就换文字；都盖齐了就不折腾）
    private func cover(_ ov: Overlay) {
        windows.removeAll { $0.windowScene == nil }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if shownOverlay == ov, scenes.allSatisfy({ sc in windows.contains { $0.windowScene === sc } }) { return }
        // 换盖的东西 / 第一次盖：键盘收起来（搜索框之类），盖着的时候不能还往下面的输入框里打字
        if shownOverlay != ov {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        shownOverlay = ov
        for scene in scenes {
            if let w = windows.first(where: { $0.windowScene === scene }) {
                (w.rootViewController as? UIHostingController<OverlayRoot>)?.rootView = OverlayRoot(overlay: ov)
                continue
            }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 20                       // 比播放器的加载画面（.alert + 1）还高
            w.backgroundColor = .clear
            let host = UIHostingController(rootView: OverlayRoot(overlay: ov))
            host.view.backgroundColor = .clear
            w.rootViewController = host
            w.isHidden = false
            windows.append(w)
        }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    private func uncover() {
        shownOverlay = nil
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

/// 盖屏里放哪一屏（迁移锁 / 强制更新）
struct OverlayRoot: View {
    let overlay: MaintenanceLock.Overlay
    var body: some View {
        switch overlay {
        case .maintenance(let i): MaintenanceScreen(info: i)
        case .update(let u): UpdateScreen(update: u)
        case .frozen(let f): FrozenScreen(info: f)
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

/// 整屏：版本太旧，拦住去更新。黑底 + 糊开的 Cuven max 做底，标题 + 说明，下面一个白色「前往更新」按钮开下载页
struct UpdateScreen: View {
    let update: MaintenanceLock.Update
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Image("MigrationBackdrop")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 820)
                .opacity(0.5)
                .padding(.horizontal, 6)
                .accessibilityHidden(true)
            VStack(spacing: 12) {
                Spacer()
                Text(update.title)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text(update.message)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.62))
                Spacer()
                Button {
                    if let u = URL(string: update.url) { UIApplication.shared.open(u) }
                } label: {
                    Text(L("前往更新"))
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(.white, in: Capsule())
                }
                .padding(.bottom, 10)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
            .frame(maxWidth: 420)
        }
        .contentShape(Rectangle())
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: reduceMotion ? 0.01 : 0.45)) { shown = true }
        }
        .preferredColorScheme(.dark)
    }
}
