import SwiftUI
import UIKit

// MARK: - Cuven Max Cloud（「Cuven Smart Library」最下面一行；以前叫「Cuven 云端」；做的事在 External/ExternalCloud.swift）
//
// 用户要求「一键同意不要分很多」：只问一次，只有这一个开关，不写说明文字。关掉要先点头：云端存的会全部删掉。

/// 演示、没登录的没有这一行。asks：名单里有服务器、上面没盖着弹层，没问过的这时候问一次
struct ExternalCloudCard: View {
    let asks: Bool
    @State private var confirming = false

    private var cloud: ExternalCloud { .shared }

    var body: some View {
        if cloud.user != nil {
            AccountCard {
                AccountRow(icon: "icloud", title: "Cuven Max Cloud") {
                    Toggle("Cuven Max Cloud", isOn: Binding(get: { cloud.agreed }, set: { on in
                        if on { Task { await cloud.turnOn() } } else { confirming = true }
                    }))
                    .labelsHidden()
                    .tint(.green)
                    .accessibilityIdentifier("servers-cloud")
                }
                .confirmationDialog(L("关闭并删除云端数据？"), isPresented: $confirming, titleVisibility: .visible) {
                    Button(L("关闭并删除"), role: .destructive) {
                        Haptics.success()
                        Task { await cloud.withdraw() }
                    }
                    Button(L("取消"), role: .cancel) {}
                }
            }
            .task(id: asks) {
                // 弹层正在收、这一页正在推进来：等它停稳
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard asks, !Task.isCancelled else { return }
                await cloud.offer()
            }
        }
    }
}

/// 唯一问的那一次。用系统的提示框：一起看、别的页面上要用到云端时也弹得出来
@MainActor
enum ExternalCloudPrompt {
    /// 提示框没点就被别处收走的（换了页、进了维护屏）：当没问过，不然一直等着
    private final class Answer: @unchecked Sendable {
        private var done: CheckedContinuation<Bool?, Never>?
        init(_ d: CheckedContinuation<Bool?, Never>) { done = d }
        func give(_ yes: Bool?) { done?.resume(returning: yes); done = nil }
        deinit { done?.resume(returning: nil) }
    }

    /// 弹不出来是 nil
    static func ask() async -> Bool? {
        guard let top = UIApplication.topViewController(), !(top is UIAlertController), top.viewIfLoaded?.window != nil else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool?, Never>) in
            let answer = Answer(c)
            let a = UIAlertController(title: L("接入 Cuven Max Cloud？"),
                                      message: L("服务器地址、登录凭证、观看进度和运行状况会加密存到 Cuven Max Cloud，用于多设备同步、后台监控和一起看。你可以随时在「Cuven Smart Library」里关闭并删除。"),
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: L("暂不"), style: .cancel) { _ in answer.give(false) })
            let yes = UIAlertAction(title: L("同意"), style: .default) { _ in answer.give(true) }
            a.addAction(yes)
            a.preferredAction = yes
            top.present(a, animated: true)
        }
    }
}

extension ExternalCloud {
    /// 名单里那一行：这台设备连不上、那台也确实不在线的，写从什么时候起。云端说在线的照这台设备的说
    func offline(_ id: String, _ e: ExternalError) -> String? {
        guard e == .unreachable, let h = health[id], h.state == "down" else { return nil }
        return h.since.map { L("离线 · \(Relative.string(CloudClock.date($0)))") } ?? L("离线")
    }
}
