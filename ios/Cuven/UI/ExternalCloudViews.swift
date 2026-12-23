import SwiftUI

// MARK: - Cuven Max Cloud（「Cuven Smart Library」最下面一行；以前叫「Cuven 云端」；做的事在 External/ExternalCloud.swift）
//
// 用户要求「一键同意不要分很多」：只问一次，只有这一个开关，不写说明文字。关掉要先点头：云端存的会全部删掉。
// 问的时候升起白色的数据单子（UI/CloudDataSheet.swift），开关下面那一行「数据与隐私」随时能再看。

/// 演示、没登录的没有这一行。asks：名单里有服务器、上面没盖着弹层，没问过的这时候问一次
struct ExternalCloudCard: View {
    let asks: Bool
    @State private var confirming = false
    /// 单子开着、还没点：开关先停在打开那边，点了「暂不」再退回来
    @State private var asking = false

    private var cloud: ExternalCloud { .shared }

    var body: some View {
        if cloud.user != nil {
            AccountCard {
                AccountRow(icon: "icloud", title: "Cuven Max Cloud") {
                    Toggle("Cuven Max Cloud", isOn: Binding(get: { cloud.agreed || asking }, set: { on in
                        guard on else { return confirming = true }
                        asking = true
                        Task {
                            await cloud.turnOn()
                            asking = false
                        }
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
                } message: {
                    Text(L("已发出的分享也会停止，朋友将不能再观看。"))
                }
                AccountDivider()
                Button { ExternalCloudPrompt.show() } label: {
                    AccountRow(icon: "person.crop.circle", title: L("数据与隐私")) { AccountChevron() }
                }
                .buttonStyle(AccountRowPress())
                .accessibilityIdentifier("servers-cloud-data")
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

extension ExternalCloud {
    /// 名单里那一行：这台设备连不上、那台也确实不在线的，写从什么时候起。云端说在线的照这台设备的说
    func offline(_ id: String, _ e: ExternalError) -> String? {
        guard e == .unreachable, let h = health[id], h.state == "down" else { return nil }
        return h.since.map { L("离线 · \(Relative.string(CloudClock.date($0)))") } ?? L("离线")
    }
}
