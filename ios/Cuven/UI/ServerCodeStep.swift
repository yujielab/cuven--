import SwiftUI
import UIKit

/// 「使用代码登录」那一步（ExternalServerSheet）：六位数字，在已经登录的 Jellyfin 里批准，这边自己往下走。
/// 只在这一步开着时去问服务器；代码过了期换一个新的，换过两回还没人批准就停下，等人点「获取新代码」
struct ServerCodeStep: View {
    let found: ExternalConnect.Found
    /// 登录好了
    let signedIn: (ExternalConnect.Draft) async -> Void
    /// 收进来了：说一声，弹层马上自己收起来
    let saved: String?
    let usePassword: () -> Void
    @State private var pairing: ExternalPairing?
    @State private var problem: ExternalError?
    @State private var stopped = false
    @State private var copied = false
    @State private var turn = 0
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 46

    init(pairing: ExternalPairing, saved: String?, signedIn: @escaping (ExternalConnect.Draft) async -> Void, usePassword: @escaping () -> Void) {
        found = pairing.found
        self.saved = saved
        self.signedIn = signedIn
        self.usePassword = usePassword
        _pairing = State(initialValue: pairing)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AccountCard {
                VStack(spacing: 14) {
                    digits
                    Text(L("在已登录的 Jellyfin 中打开「快速连接」，然后输入此代码。"))
                        .font(.subheadline)
                        .foregroundStyle(DSInk.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AccountMetrics.inset)
                .padding(.vertical, 28)
            }
            ProfileStatusLine(status: status)
                .padding(.horizontal, 4)
            if stopped {
                ProfilePrimaryButton(title: L("获取新代码")) { turn += 1 }
                    .accessibilityIdentifier("server-code-again")
            } else {
                ProfilePrimaryButton(title: L("拷贝代码"), symbol: "doc.on.doc", enabled: pairing != nil && saved == nil) { copy() }
                    .accessibilityIdentifier("server-code-copy")
            }
            ProfileLinkButton(title: L("使用密码登录"), back: true, action: usePassword)
                .disabled(saved != nil)
                .accessibilityIdentifier("server-code-password")
        }
        .task(id: turn) { await wait() }
    }

    private var digits: some View {
        // 等新的那一会儿照样占着位置
        Text(shown)
            .font(.system(size: size, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .opacity(pairing == nil ? 0 : 1)
            .overlay { if pairing == nil, !stopped { ProgressView() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            .accessibilityIdentifier("server-code")
    }

    private var shown: String {
        guard let pairing else { return "000 000" }
        return Self.split(pairing.code)
    }

    /// 旁白一位一位地念
    private var spoken: String {
        guard let pairing else { return L("正在载入") }
        return pairing.code.map { String($0) }.joined(separator: " ")
    }

    private var status: ProfileStatus {
        if let saved { return .success(saved) }
        if let problem { return .error(problem.message) }
        if copied { return .success(L("已拷贝代码")) }
        return .empty
    }

    /// 三个三个地念
    private static func split(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    private func copy() {
        guard let pairing else { return }
        UIPasteboard.general.string = pairing.code
        Haptics.success()
        copied = true
    }

    private func wait() async {
        (problem, stopped, copied) = (nil, false, false)
        do {
            for _ in 0..<3 {
                let p: ExternalPairing
                if let pairing { p = pairing } else { p = try await ExternalPairing.begin(found, device: ExternalStore.device) }
                pairing = p
                let draft = try await p.wait()
                if let draft {
                    guard !Task.isCancelled else { return draft.discard() }
                    return await signedIn(draft)
                }
                (pairing, copied) = (nil, false)
            }
            stopped = true
        } catch {
            pairing = nil
            let e = ExternalStore.plain(error)
            guard !Task.isCancelled else { return }
            stopped = true
            guard e != .cancelled else { return }
            problem = e
            Haptics.error()
        }
    }
}
