import SwiftUI

// MARK: - 主页「已下载」：没有网时最上面多一排

/// 那一排现在开着没有（OfflineDoor 定）。单独一个对象：只有那一排读它，网络变、滚动停下时不连累整个主页重算
@MainActor
@Observable
final class OfflineGate {
    private(set) var open = false
    @ObservationIgnored private var door = OfflineDoor(at: OfflineGate.now)
    @ObservationIgnored private var wait: Task<Void, Never>?

    func network(offline: Bool) {
        door.network(offline: offline, at: Self.now)
        step()
    }

    func page(busy: Bool, past: Bool) {
        door.page(busy: busy, past: past)
        step()
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private func step() {
        wait?.cancel()
        wait = nil
        if let s = door.settle(at: Self.now) {
            wait = Task { [weak self] in
                try? await Task.sleep(for: .seconds(s + 0.05))
                guard !Task.isCancelled else { return }
                self?.step()
            }
        }
        guard open != door.open else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : DSMotion.fade) { open = door.open }
    }
}

/// 挂在主页的滚动视图上：网络变了、手放上去和停下来时告诉 OfflineGate。单独一个修饰器：网络变时主页自己不重算
struct OfflineWatch: ViewModifier {
    let gate: OfflineGate
    /// 滑过了这么多，那一排的位置就在屏幕上面了
    let edge: CGFloat

    func body(content: Content) -> some View {
        content
            .onChange(of: NetworkAuto.shared.offline, initial: true) { _, off in gate.network(offline: off) }
            .onScrollPhaseChange { _, phase, context in
                gate.page(busy: phase != .idle, past: context.geometry.contentOffset.y > edge)
            }
    }
}

/// 一部片一张、下载了几集的一季一张，新下的在前。卡和别的排是同一种（card：主页的海报卡），点开、长按也一样
struct OfflineRow<Card: View>: View {
    @Environment(AppModel.self) private var model
    let gate: OfflineGate
    let metrics: DSMetrics
    @ViewBuilder var card: (HomeEntry) -> Card

    var body: some View {
        if gate.open {
            let list = entries
            if !list.isEmpty {
                DSSection(title: Shelf.downloads.title, metrics: metrics, route: .shelf(.downloads)) {
                    DSShelf(metrics: metrics) {
                        ForEach(list) { e in card(e) }
                    }
                }
                .padding(.bottom, metrics.shelfGap)
                .transition(.opacity)
                .accessibilityIdentifier("offline-row")
            }
        }
    }

    private var entries: [HomeEntry] {
        let picks = OfflinePick.all(Array(Precache.shared.items.values), servers: Set(ExternalStore.shared.servers.map(\.id)))
        return model.entries(offline: picks)
    }
}
