import SwiftUI
import UIKit

// MARK: - 服务协议与隐私：登录以后先请人看过、同意，才开始使用
//
// 什么时候出：登录以后、欢迎页退场以后，没同意过就整屏盖上。样子照网页版的「隐私同意闸门」（web/index.html 的 #pgSheet），
// 文字从 2026-12-25 起是 App 自己的：照代码逐条核对过，每一句都要真（用户要求 2026-12-25：立场、支持的国家和地区、其他政策与 Anthropic 一致）。
// 2026-12-26 起先请人看《服务协议》、也要勾（用户要求：同意页改成和官网一致）：全文和官网一字不差，在 TermsNotice.swift。
// 同意记在 cuven_privacy_consent_v1（{ v, at, scopes, users }），按账户分：版本号对不上（说明换了版本）、这个账户没同意过，都重新问。
// 没同意以前，使用情况和流量一样也不报（PrivacyGate.agreed：Telemetry、UsageReporter）。不同意的可以退出登录。
// 这一屏：深色压暗 + 模糊的底，下面推上来一张 92% 屏高的玻璃弹层（顶边圆角 28，没有关闭钮，不能下滑关掉）：
// 图标、「服务协议与隐私」、五条要点、两份文件（「服务协议」「隐私说明」，点开各是一整页；「我的」里随时能再看）、四项要勾的。
// 文件不在这一页里展开：协议有七千字，展开了，要勾的几格就被推到很远的下面。看完关掉，回到原处接着勾。
// 四项都勾上「同意并继续」才亮；点了按钮变绿「已同意」，0.62 秒后弹层退下去。
// 弹层顶上不画把手：把手表示能拖动改高度，这张弹层拖不动（C51）。
// 整屏只有一颗醒目的按钮「同意并继续」（C35、C81）。
// 通知不在这里问，也不是放行的条件：权限挪到有人打开「账户」里「新片上架通知」的那一刻再向系统要（C78、C79）。
// 记录还是同一个键、同一份 JSON，scopes.notifications 这一栏照旧写，这里一律记 false。

/// 网页版 hasConsent / onAgree 的那一份记录
enum PrivacyGate {
    static let key = "cuven_privacy_consent_v1"
    /// 同意页是哪一版：协议、说明、要勾的几格，改了哪一样都换一个新的，每个人重新看、重新勾一次
    static let version = "2026-12-26.2"
    /// 其中《服务协议》是哪一版：和 Resources/Terms.json 里的 v、官网写的生效日期同一个
    static let terms = "2026-12-26"

    struct Record: Codable {
        struct Scopes: Codable {
            /// 《服务协议》。2026-12-26 以前没有这一项
            var terms: Bool?
            var privacy: Bool
            var crossBorder: Bool
            var age: Bool
            var notifications: Bool
        }
        var v: String
        var at: String
        var scopes: Scopes
        /// 这台设备上哪几个账户同意过这一版。以前不分账户，没有这一项：重新问
        var users: [String]?
    }

    private static func read() -> Record? {
        UserDefaults.standard.string(forKey: key)?.data(using: .utf8).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    /// 现在登录着的这个账户，在这台设备上同意过现在这一版没有。几个人共用一台设备的，各问各的
    static var agreed: Bool { agreed(by: TokenBroker.stored()?.userId) }

    static func agreed(by user: String?) -> Bool {
        guard let user, let r = read(), r.v == version else { return false }
        return r.users?.contains(user) == true
    }

    /// 打开 App / 登录以后要不要先问。-CuvenPrivacy YES：测试 / 截图强制显示；演示数据、跳过登录时不出（免得挡住别的测试）
    @MainActor static func shouldShow(_ account: AccountStore) -> Bool {
        if UserDefaults.standard.bool(forKey: "CuvenPrivacy") { return true }
        guard account.loginRequired, account.isLoggedIn else { return false }
        return !agreed(by: account.session?.userId)
    }

    /// user：是谁点的同意
    static func record(user me: String?, terms: Bool, privacy: Bool, crossBorder: Bool, age: Bool, notifications: Bool) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let old = read(), before = old?.v == version ? old?.users ?? [] : []
        let r = Record(v: version, at: f.string(from: Date()),
                       scopes: .init(terms: terms, privacy: privacy, crossBorder: crossBorder, age: age, notifications: notifications),
                       users: before.filter { $0 != me } + (me.map { [$0] } ?? []))
        guard let d = try? JSONEncoder().encode(r) else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
}

struct PrivacyGateView: View {
    let onDone: () -> Void

    @Environment(AccountStore.self) private var account
    @AppStorage(PrivacyGate.key) private var consent = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 字号跟着系统的「文字大小」走（整页能滚，放大不会挤掉内容）；最多放到 1.6 倍，底部按钮里的字还放得下
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 100
    private var ts: CGFloat { min(1.6, max(0.85, textScale / 100)) }

    @State private var terms = false
    @State private var privacy = false
    @State private var crossBorder = false
    @State private var age = false

    /// 正在看哪一份：服务协议、隐私说明
    @State private var reading: ProfileSheet?
    @State private var agreed = false
    @State private var pulse = false
    @State private var sheetIn = false
    @State private var appeared = false

    static let blue = Color(red: 10 / 255, green: 132 / 255, blue: 1)
    static let green = Color(red: 50 / 255, green: 215 / 255, blue: 75 / 255)
    static let text2 = Color.white.opacity(0.65)
    static let text3 = Color.white.opacity(0.4)

    /// 网页版的 silk 曲线
    private static let present = Animation.timingCurve(0.30, 0.52, 0.07, 1, duration: 0.604)
    private static let pop = Animation.timingCurve(0.33, 0.40, 0.12, 1.23, duration: 0.241)
    private static let dismiss = Animation.timingCurve(0.32, 0.72, 0, 1, duration: 0.42)

    /// 还差几项（通知不是放行条件：C78、C79）
    private var missing: Int {
        [terms, privacy, crossBorder, age].filter { !$0 }.count
    }

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            let w = geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing
            let wide = w >= 520
            let sheetH = wide ? min(h * 0.9, 780) : h * 0.92
            // 弹层铺满整个窗口时（折起的 iPhone Duo：连同侧边那一列），字和钮留在安全区里，
            // 不再从那一列的时间、信号底下穿过去（F7；设计轮 2（并行·library））。居中的窄弹层碰不到那一列，不用让
            let sideL = wide ? 0 : geo.safeAreaInsets.leading
            let sideR = wide ? 0 : geo.safeAreaInsets.trailing
            ZStack(alignment: .bottom) {
                // 压暗 + 模糊的底：挡住后面的主页，点它什么也不发生（必须同意才放行）
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.55))
                    .opacity(sheetIn ? 1 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .accessibilityHidden(true)

                sheet(height: sheetH, bottomInset: geo.safeAreaInsets.bottom, sideL: sideL, sideR: sideR)
                    .frame(maxWidth: 520)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 28, bottomLeadingRadius: wide ? 28 : 0,
                                                      bottomTrailingRadius: wide ? 28 : 0, topTrailingRadius: 28, style: .continuous))
                    .overlay(
                        UnevenRoundedRectangle(topLeadingRadius: 28, bottomLeadingRadius: wide ? 28 : 0,
                                               bottomTrailingRadius: wide ? 28 : 0, topTrailingRadius: 28, style: .continuous)
                            .stroke(LinearGradient(colors: [.white.opacity(0.2), .white.opacity(0.07)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.04)),
                                    lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.5), radius: 30, y: -24)
                    .offset(y: sheetIn ? 0 : sheetH + 40)
            }
            .frame(width: w, height: h)
            .position(x: geo.size.width / 2 + (geo.safeAreaInsets.trailing - geo.safeAreaInsets.leading) / 2,
                      y: geo.size.height / 2 + (geo.safeAreaInsets.bottom - geo.safeAreaInsets.top) / 2)
        }
        .environment(\.colorScheme, .dark)
        .sheet(item: $reading) { ProfileSheetView(sheet: $0) }
        // 盖着的时候这台设备被登出了（登录过期、改过密码、账户停用）：收起来，让登录页和上面说的原因露出来。登录以后再问
        .onChange(of: account.isLoggedIn) { _, now in if !now { leave() } }
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.01) : Self.present) { sheetIn = true }
            appeared = true
        }
    }

    // MARK: 弹层

    private func sheet(height: CGFloat, bottomInset: CGFloat, sideL: CGFloat, sideR: CGFloat) -> some View {
        VStack(spacing: 0) {
            // 不画把手：把手表示可以拖着改高度，这张弹层拖不动（C51）。原来把手占的 22 点并进标题上方的留白
            ScrollView {
                VStack(spacing: 0) {
                    head
                    points
                    papers
                    choices
                    Color.clear.frame(height: 8)
                }
                .padding(.leading, 24 + sideL)
                .padding(.trailing, 24 + sideR)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)

            footer(bottomInset: bottomInset, sideL: sideL, sideR: sideR)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(Color(red: 26 / 255, green: 26 / 255, blue: 28 / 255).opacity(0.72))
        .background(.ultraThickMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("privacy-gate")
    }

    /// 图标（0.32 秒后弹出来）、「服务协议与隐私」（28 粗体）、一句说明（16 号 65% 白），依次升上来
    private var head: some View {
        VStack(spacing: 0) {
            Image("PrivacyIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 76, height: 76)
                .padding(.bottom, 16)
                .opacity(shown ? 1 : 0)
                .scaleEffect(shown ? 1 : 0.78)
                .animation(reduceMotion ? nil : Self.pop.delay(0.32), value: appeared)
                .accessibilityHidden(true)
            Text(L("服务协议与隐私"))
                .font(.system(size: 28 * ts, weight: .bold))
                .tracking(-0.62)
                .foregroundStyle(.white)
                .modifier(Rise(on: shown, delay: 0.42, reduce: reduceMotion))
                .accessibilityAddTraits(.isHeader)
            Text(L("开始使用以前，请了解您与 Cuven 之间的约定，以及 Cuven Max 如何处理您的信息。"))
                .font(.system(size: 16 * ts))
                .lineSpacing(16 * 0.55 - 4)
                .foregroundStyle(Self.text2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 304)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .modifier(Rise(on: shown, delay: 0.5, reduce: reduceMotion))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 46)
        .padding(.horizontal, 8)
    }

    private var shown: Bool { appeared || reduceMotion }

    /// 五条要点：16 号 500，行间一条白 8% 的线，从 0.56 秒起依次升上来
    private var points: some View {
        let items = [L("没有广告，也不出售您的信息"), L("您自己服务器的密码，经您同意才会存储到云端"), L("相机的画面，只在您的设备上处理"), L("发送给 Cuven 的信息，传输时全程加密"), L("仅供个人使用。片库、Cloud 等均为赠送，可能更改或收回")]
        return VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                Text(items[i])
                    .font(.system(size: 16 * ts, weight: .medium))
                    .tracking(-0.19)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 16)
                    .padding(.horizontal, 2)
                    .overlay(alignment: .top) {
                        if i > 0 { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1) }
                    }
                    .modifier(Rise(on: shown, delay: 0.56 + Double(i) * 0.06, reduce: reduceMotion))
            }
        }
        .padding(.top, 40)
    }

    /// 两份文件：白 5% 的圆角 14 的卡，一行一份，右边 ›
    private var papers: some View {
        VStack(spacing: 0) {
            paper(L("服务协议"), .terms, id: "pg-read-terms")
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1).padding(.leading, 16)
            paper(L("隐私说明"), .privacy, id: "pg-read-privacy")
        }
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(GlassEdge(radius: 14))
        .padding(.top, 24)
    }

    private func paper(_ title: String, _ which: ProfileSheet, id: String) -> some View {
        Button { reading = which } label: {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 16 * ts))
                    .tracking(-0.19)
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13 * ts, weight: .semibold))
                    .foregroundStyle(Self.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressTint(radius: 0))
        .contentShape(.hoverEffect, Rectangle())
        .hoverEffect(.highlight)
        .accessibilityIdentifier(id)
    }

    // MARK: 请您确认

    private var choices: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("请您确认"))
                .font(.system(size: 21 * ts, weight: .bold))
                .tracking(-0.38)
                .foregroundStyle(.white)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            Text(L("开始使用 Cuven Max 以前，请逐项勾选。"))
                .font(.system(size: 13 * ts))
                .lineSpacing(2)
                .foregroundStyle(Self.text2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 16)
            VStack(spacing: 0) {
                checkRow(isOn: $terms, title: L("我已阅读并同意服务协议"), note: nil, id: "pg-terms", first: true)
                checkRow(isOn: $privacy, title: L("我已阅读并同意隐私说明"), note: nil, id: "pg-privacy", first: false)
                checkRow(isOn: $crossBorder, title: L("我同意我的信息可能在我所在的国家或地区以外处理"),
                         note: L("由 Cuven 与说明中的服务商处理，用途以说明所述为限。"), id: "pg-cross", first: false)
                checkRow(isOn: $age, title: L("我已年满 18 岁"), note: L("当地法律要求更高年龄的，以当地法律为准。"), id: "pg-age", first: false)
            }
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(GlassEdge(radius: 14))
            // 「开启新片上架通知」不再放在这里：挪到「账户」，有人打开时才问系统（C78、C79）

            // 不同意的也有路可走：退出登录。只是一行字，不和「同意并继续」抢（C81）
            Button(action: decline) {
                Text(L("不同意，退出登录"))
                    .font(.system(size: 14 * ts, weight: .medium))
                    .foregroundStyle(Self.text2)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .disabled(agreed)
            .padding(.top, 12)
            .accessibilityIdentifier("pg-decline")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 40)
    }

    /// 一行勾选：24 的圆圈（勾上变蓝、白色对勾弹出来）、标题 16 号、说明 12.5 号；行间线从文字那一列起头
    private func checkRow(isOn: Binding<Bool>, title: String, note: String?, id: String, first: Bool) -> some View {
        Button {
            Haptics.selection()
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .strokeBorder(isOn.wrappedValue ? Self.blue : Self.text3, lineWidth: 1.5)
                        .background(Circle().fill(isOn.wrappedValue ? Self.blue : .clear))
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .opacity(isOn.wrappedValue ? 1 : 0)
                        .scaleEffect(isOn.wrappedValue ? 1 : 0.3)
                        .animation(reduceMotion ? .easeOut(duration: 0.15) : Self.pop, value: isOn.wrappedValue)
                }
                .frame(width: 24, height: 24)
                .animation(.easeOut(duration: 0.2), value: isOn.wrappedValue)
                rowText(title: title, note: note)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressTint(radius: 0))
        .overlay(alignment: .top) {
            if !first { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1).padding(.leading, 54) }
        }
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private func rowText(title: String, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 16 * ts))
                .tracking(-0.19)
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
            if let note {
                Text(note)
                    .font(.system(size: 12.5 * ts))
                    .lineSpacing(2)
                    .foregroundStyle(Self.text2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 底部：提示一行 + 唯一一颗醒目的「同意并继续」（C35、C81）

    private func footer(bottomInset: CGFloat, sideL: CGFloat, sideR: CGFloat) -> some View {
        let ready = missing == 0
        let hint = agreed ? L("欢迎使用 Cuven Max") : (ready ? L("已全部勾选") : L("还有 \(missing) 项未勾选"))
        return VStack(spacing: 0) {
            Text(hint)
                .font(.system(size: 12 * ts))
                .foregroundStyle(ready || agreed ? Self.green : Self.text3)
                .frame(maxWidth: .infinity, minHeight: 16)
                .multilineTextAlignment(.center)
                .padding(.bottom, 11)
                .animation(.easeOut(duration: 0.2), value: hint)
                .accessibilityIdentifier("pg-hint")
            Button(action: agree) {
                Text(agreed ? L("已同意") : L("同意并继续"))
                    .font(.system(size: 17 * ts, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(agreed ? Color(red: 5 / 255, green: 36 / 255, blue: 14 / 255) : (ready ? .white : Self.text3))
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(agreed ? Self.green : (ready ? Self.blue : Color.white.opacity(0.1)),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay { if ready || agreed { GlassEdge(radius: 14) } }
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(PressScale())
            .scaleEffect(pulse ? 1.025 : 1)
            .disabled(!ready || agreed)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 14, style: .continuous))
            .hoverEffect(.highlight)
            // 接着键盘的 iPad：勾完以后按回车键即可同意
            .keyboardShortcut(.defaultAction)
            .animation(.easeOut(duration: 0.2), value: ready)
            .accessibilityIdentifier("pg-agree")
            .accessibilityHint(ready || agreed ? "" : L("勾选上面各项后即可继续。"))
        }
        .padding(.leading, 24 + sideL)
        .padding(.trailing, 24 + sideR)
        .padding(.top, 14)
        .padding(.bottom, 14 + bottomInset)
        .background(
            LinearGradient(stops: [
                .init(color: Color(red: 26 / 255, green: 26 / 255, blue: 28 / 255).opacity(0), location: 0),
                .init(color: Color(red: 26 / 255, green: 26 / 255, blue: 28 / 255).opacity(0.72), location: 0.4),
            ], startPoint: .top, endPoint: .bottom)
        )
    }

    // MARK: 动作

    private func agree() {
        guard missing == 0, !agreed else { return }
        // 通知不在这里问：scopes.notifications 记 false（键与 JSON 的样子不变）
        consent = PrivacyGate.record(user: account.session?.userId, terms: terms, privacy: privacy, crossBorder: crossBorder, age: age, notifications: false)
        Haptics.success()
        withAnimation(.easeOut(duration: 0.2)) { agreed = true }
        // 按钮轻轻鼓一下（网页版 pgPulse）；减弱动态效果时不鼓
        if !reduceMotion {
            withAnimation(.timingCurve(0.30, 0.52, 0.07, 1, duration: 0.24)) { pulse = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                withAnimation(.timingCurve(0.30, 0.52, 0.07, 1, duration: 0.36)) { pulse = false }
            }
        }
        // 0.62 秒后弹层退下去，再交回去；从这时起才开始记使用情况
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 620_000_000)
            leave()
            UsageReporter.shared.appActive()
            Telemetry.shared.appActive()
        }
    }

    /// 不同意：退出登录，什么都不记
    private func decline() {
        guard !agreed else { return }
        account.signOut()
        leave()       // 没有登录（测试时强制显示）的，上面那一下不会带着它收
    }

    private func leave() {
        reading = nil
        withAnimation(reduceMotion ? .easeOut(duration: 0.01) : Self.dismiss) { sheetIn = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.05 : 0.42)) { onDone() }
    }
}

// MARK: - 隐私说明（全文）

/// 同意页里点开看的、「我的」里随时再看的，是同一份。
/// 每一句都照代码核对过（2026-12-25）。App 里多收、多发一样，或者换一家服务商，先改这里，再把 PrivacyGate.version 换成新的一版。
/// 影片资料从哪家来，界面上不写名字（用户要求，docs/ios-design.md「不出现 TMDB」），说明里指到官网的「登录与隐私」。
struct PrivacyNotice: View {
    /// 字号跟着系统的「文字大小」走，和同意页一样最多放到 1.6 倍
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 100
    private var ts: CGFloat { min(1.6, max(0.85, textScale / 100)) }

    private struct Row: Identifiable {
        let name: String
        let text: String
        var id: String { name }
    }

    private struct Part: Identifiable {
        let title: String
        /// 一项一项列之前的那一句
        var lead: String?
        var rows: [Row] = []
        var texts: [String] = []
        var id: String { title }
    }

    /// 一段一段加：整个写成一个大数组，编译器要算很久
    private var parts: [Part] {
        var all: [Part] = []
        all.append(Part(title: L("我们处理哪些信息"), rows: [
            Row(name: L("账户"), text: L("电子邮件、姓名、用户名与头像，以及登录过的设备与地点。")),
            Row(name: L("观看", "privacy"), text: L("在 Cuven Max 片库、直播与短剧中播放了什么、看到哪里；您的想看、收藏与设置；搜索时输入的文字。")),
            Row(name: L("使用情况"), text: L("使用时长、流量、出现过的错误，以及开启了哪些功能。播放您自己服务器上的影片，只计时长，不附带片名。这些在您同意这份说明之后才会发送。")),
            Row(name: L("设备与网络"), text: L("设备编号、型号、系统版本、屏幕尺寸、内存大小、语言与时区；IP 地址与网络状况，包括是否正在使用 VPN 或代理。")),
            Row(name: L("大致位置"), text: L("根据 IP 地址、时区、语言与网络状况，推算您所在的国家、地区与城市。App 不使用系统的定位服务。")),
            Row(name: L("订单"), text: L("在付款页购买的，会记录订单号、金额、时间与链上的那一笔，您同意的协议版本、勾选的选项与时间，居住在欧盟的还有居住的国家，用于对账与退款。付款页记录的全部内容，见 www.cuven.us/policies/privacy。")),
            Row(name: L("邮件"), text: L("满意度调查等邮件会记录您是否打开，打开时的 IP 地址、大致地点与设备，以及您在调查中的选择与意见。")),
        ]))
        all.append(Part(title: L("我们如何使用"), texts: [
            L("用于提供与改进 Cuven Max、保护账户，以及识别异常，例如在不支持的国家或地区使用（中国大陆的豁免见服务协议）、短时间内在多个国家或地区使用、以脚本访问，或流量、设备数量明显高于平常。识别到异常时，系统可能会自动停用账户，并以邮件说明原因。若有疑问，请写信至 customer@cuven.us。"),
            L("我们也会用您的电子邮件地址发送账户通知、使用指南、新版本消息、满意度调查，以及久未使用时的问候。除账户通知外，都可以在邮件中退订。"),
        ]))
        all.append(Part(title: L("您主动发送的"), texts: [
            L("以下内容只在您操作时发送：申请账户时填写的内容；请求添加的影片；一起看的影片、播放位置、聊天与您邀请的人；报告问题时的描述、当前页面的截图（可以去掉）、姓名、设备与 App 的状态，以及最近的日志。"),
        ]))
        all.append(Part(title: L("只在设备上处理的"), texts: [
            L("视差观影与光学扫描会使用相机。画面只在您的设备上处理，不会保存，也不会发送。视线校准的结果保存在这台设备上。面容 ID 由系统管理，App 只知道是否通过。"),
        ]))
        all.append(Part(title: L("您自己的服务器与文件"), texts: [
            L("未经您同意，服务器的地址、用户名与密码不会发送给我们。连接时是否加密，取决于服务器本身：以 http 连接的，用户名、密码与影片在传输时不加密。"),
            L("您添加的服务器，其管理者可以看到您的 IP 地址、App 版本，以及您读取了哪些文件。Emby、Jellyfin 与 Plex 服务器的管理者，还可以看到设备名称与编号，以及您在其中播放了什么、看到哪里。"),
            L("为识别影片、查找封面与字幕，App 会发送所需的信息，例如影片编号、片名、年份、季数与集数、片长，以及用于匹配字幕的文件指纹，不附带您的账户。未开启 Cuven Max Cloud 时也是如此。"),
            L("WebDAV 与文件夹中的影片，片名由文件名或文件夹名整理得出。整理不出片名的，例如由手机或相机自动命名的视频，不会发送名称进行识别；您自己命名的视频，名称会被当作片名。"),
        ]))
        all.append(Part(title: "Cuven Max Cloud",
            lead: L("您在 Cuven Smart Library 中添加自己的服务器，并同意接入 Cuven Max Cloud 之后，以下信息会加密传输并存储到云端，与您的账户关联，用于多设备同步、后台监控、一起看、分享、诊断与改进。"), rows: [
            Row(name: L("服务器"), text: L("地址、名称、类型与版本；登录所用的用户名、密码与令牌；您选择的媒体库。")),
            Row(name: L("观看", "privacy"), text: L("观看进度、想看，以及相应的片名与文件名。")),
            Row(name: L("服务器状态"), text: L("是否在线、响应时间，以及新加入的影片。")),
            Row(name: L("分享", "privacy"), text: L("您分享的影片，以及打开过它的人与时间。")),
            Row(name: L("诊断"), text: L("登录、载入影片列表、播放与下载是否成功，以及错误代码、用时、影片格式与 App 版本。")),
        ], texts: [
            L("服务器没有提供的封面与标志，会凭片名与年份查找。服务器的影片列表也会存储到云端，供能够登录同一台服务器的其他用户快速添加，其中不含您的账户与观看记录，也不含标为家庭视频的媒体库。"),
            L("打开您分享的链接的人，可以看到您的姓名、片名，以及文件名、大小等影片信息，看不到服务器的地址、用户名与登录令牌。经云端分享 http 服务器上的影片时，云端与该服务器之间的连接不加密。"),
            L("您可以随时关闭 Cuven Max Cloud。关闭之后，上述信息会从云端删除，已发出的分享随之停止；已由其他用户更新过的影片列表除外。关闭时没有网络的，恢复连接后删除；在此之前，请不要退出登录或删除 App。"),
        ]))
        all.append(Part(title: L("翻译综艺字幕"), texts: [
            L("开启 Cuven Max Cloud 后，播放您自己服务器上或他人分享的综艺，若没有中文字幕，字幕文字、语言与节目编号会发送给 Cuven 的字幕服务，由 DeepL 和 Gemma 翻译成中文。没有任何字幕的，发送的是这台设备听写出的文字，声音不会离开设备。译文不与您的账户关联，超过 180 天无人使用即删除。关闭 Cuven Max Cloud 后，随即停止发送。"),
        ]))
        all.append(Part(title: L("由谁处理，在哪里处理"), texts: [
            L("Cuven 是一个团队，Cuven Max 的所有者是一位个人开发者。为我们运行服务器与发送邮件的服务商，代我们处理您的信息。您的账户信息存储在北美，其他信息也可能在您所在的国家或地区以外处理。"),
            L("查询影片资料与字幕时，Cuven 会将影片编号、片名或文件指纹转交 Apple 与提供影片资料、字幕的服务；在短剧中搜索时，输入的文字会转交内容的提供方。两者都不附带您的账户。部分图片、预告片与短剧，由 App 直接向 Apple、提供影片资料的服务或内容的提供方获取；添加或使用 Plex 服务器时，App 会直接连接 Plex，并提供设备编号、设备名称与系统版本。App 直接连接的这些服务，可以得知您的 IP 地址。影片资料与字幕来自哪些服务，见 www.cuven.us/policies/privacy。"),
            L("知道您用户名或电子邮件的人，可以看到您的姓名与用户名。一起看时，同伴可以看到您的姓名、头像、设备类型与聊天内容；拿到邀请链接的人，可以看到发起人的姓名与片名。打开他人分享的链接时，分享的人可以看到您的姓名。"),
            L("除这份说明所述与法律要求外，我们不会将您的信息提供给他人，也不会出售。"),
        ]))
        all.append(Part(title: L("保留多久"), texts: [
            L("观看进度、想看、收藏与设置，在账户存续期间保留。设备信息、使用情况与安全记录，自最后一次使用起，通常保留不超过一年。请求添加影片的记录会长期保留。一起看的播放位置与聊天，在结束后清除，最长保留 12 小时。"),
        ]))
        all.append(Part(title: L("传输安全"), texts: [
            L("您发送给 Cuven 的信息，在传输过程中全程加密。"),
        ]))
        all.append(Part(title: L("您的权利"), texts: [
            L("姓名、用户名、头像、电子邮件与密码，可以在 App 中更改。若要查看、更正或删除其他信息，请用登录所用的电子邮件写信至 customer@cuven.us，确认为您本人后办理。"),
            L("注销账户，同样写信办理。账户、同步的观看记录、设备信息，以及存储在 Cuven Max Cloud 中的内容，会一并删除；账户安全与服务运行所需的少量记录会继续保留，通常不超过一年，其中可能含有您的电子邮件地址。退订记录会一直保留，只用于不再向您发送这类邮件。"),
            L("您所在地的法律赋予您的权利，不受这份说明影响。"),
        ]))
        all.append(Part(title: L("谁可以使用"), texts: [
            L("您须年满 18 岁；当地法律要求更高年龄的，以当地法律为准。Cuven Max 仅在支持的国家和地区提供，名单见 www.cuven.us/policies/trust；中国大陆另有豁免，见服务协议。在其他国家或地区使用的，账户可能会被停用。"),
        ]))
        return all
    }

    var body: some View {
        let all = parts
        VStack(alignment: .leading, spacing: 0) {
            ForEach(all) { p in
                Text(p.title)
                    .font(.system(size: 16 * ts, weight: .semibold))
                    .tracking(-0.19)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, p.id == all.first?.id ? 4 : 32)
                    .accessibilityAddTraits(.isHeader)
                if let lead = p.lead { paragraph(lead).padding(.top, 8) }
                ForEach(p.rows) { r in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.name)
                            .font(.system(size: 14.5 * ts, weight: .medium))
                            .foregroundStyle(.white)
                        paragraph(r.text)
                    }
                    .padding(.top, 12)
                    .accessibilityElement(children: .combine)
                }
                ForEach(p.texts, id: \.self) { t in
                    paragraph(t).padding(.top, t == p.texts.first ? 8 : 12)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 正文：14.5 号、行高 1.64、65% 白（网页版 .pg-prose）；邮箱和网址能点
    private func paragraph(_ t: String) -> some View {
        Text(Self.linked(t))
            .font(.system(size: 14.5 * ts))
            .lineSpacing(14.5 * 0.64 - 5)
            .foregroundStyle(PrivacyGateView.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func linked(_ t: String) -> AttributedString {
        var a = AttributedString(t)
        let site = CuvenSite.root
        for (s, to) in [("customer@cuven.us", "mailto:customer@cuven.us"), ("www.cuven.us/policies/trust", site + "/policies/trust#places"), ("www.cuven.us/policies/privacy", site + "/policies/privacy")] {
            guard let r = a.range(of: s) else { continue }
            a[r].link = URL(string: to)
        }
        return a
    }
}

// MARK: - 小部件

/// 网页版 pgRise：10 往上、透明到清楚（silk-settle 0.365 秒），各自的延时；「减弱动态效果」时直接出现
private struct Rise: ViewModifier {
    let on: Bool
    let delay: Double
    let reduce: Bool

    func body(content: Content) -> some View {
        content
            .opacity(on ? 1 : 0)
            .offset(y: on ? 0 : 10)
            .animation(reduce ? nil : .timingCurve(0.24, 0.17, 0.17, 1.04, duration: 0.365).delay(delay), value: on)
    }
}

/// 网页版 --glass-edge：上沿半像素高光 + 一圈极淡的描边
private struct GlassEdge: View {
    let radius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(LinearGradient(colors: [.white.opacity(0.2), .white.opacity(0.07)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.12)),
                          lineWidth: 0.5)
            .allowsHitTesting(false)
    }
}

/// 行按下去：一层白 6% 的底（网页版 :active）
private struct PressTint: ButtonStyle {
    let radius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.white.opacity(configuration.isPressed ? 0.06 : 0), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// 大按钮按下去缩到 97.5%
private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.timingCurve(0.24, 0.17, 0.17, 1.04, duration: 0.2), value: configuration.isPressed)
    }
}
