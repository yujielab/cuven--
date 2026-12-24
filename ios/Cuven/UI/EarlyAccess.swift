import SwiftUI
import UIKit

// MARK: - 注册早期预览访问
//
// 用户要求：登录落地页标题和主按钮之间加一行字「还没有资格？注册早期预览访问 →」（示意图里选了 C：一行文字链接，不加胶囊），
// 点进来是这一页；「参考这个 HTML」——照 motion-replica.html 的 Early Access 做：
// · 整屏强调色（HTML 是红 #fd4042，用户要求换成 Apple 蓝 #0071E3），四周留 18 点色边的一张白色面板；面板下面一行白色小字，右边「Back」回落地页。
//   进来时面板带 10 点模糊、从 0.985 放大、淡入，1 秒（HTML 的 --enter-*）。
// · 面板里一句大字的句子表单（字号比 HTML 小约三成，用户要求不要拥挤）。空位是带编号的浅色胶囊（强调色 10% 的底、强调色的字），
//   填了或正在填就反色（实底白字、编号白底）；交的时候没填好的空位深一点（23%），整句左右抖一下，下面一行字说哪里不对（文案照 HTML）。
// · 句子是用户给的，用户说「你可以看着调整」：原句里「because I want ___」和「The reason I’m joining is ___」意思重复，并成一个空：
//     Hello, my name is ①. I’d like to try Cuven Max because I want ②. My email is ③, and I’d like my password to be ④.
// · 交上去以后：和原版一样，句子原样留在面板上，面板当场变成一张纸寄出去——原版的 three.js 场景原样跑在铺在上面的
//   透明网页里（EarlyAccessFilm.swift；用户要求「信封转场严格按照原 html 的来」，以前这里是 SwiftUI 的 2.5D 近似），
//   停在灰色台面上，底下一个「Back」。网页做不了时退回原版的文字切换：句子一个词一个词收走，换成「You’re on the list.」。
//   减弱动态效果时不抖，寄信直接停在最后一帧（原版的 skip）。
// · 密码：至少 8 个字符、有字母和数字，用户要求再「需要一个大写字母或一个特殊字符」（EarlyAccessPassword，和后端同一条）；
//   填了但还不合规矩时，句子下面那行先轻轻说缺哪一样，交的时候才算填错。
// · 交到哪：security.cuven.us 的 /v1/early-access（EarlyAccessAPI.submit；密码经 TLS 交过去，后端加胡椒再 PBKDF2）。
//   后端当场审，几秒内开好账户、发「已开通」邮件，就用这个邮箱和刚填的密码登录，不用再在邮件里确认（用户 2026-12-23）；
//   少数要先等一等的，信里会说。交不上：收掉寄信动画，回到表单，下面一行说为什么。

/// 句子里的四个空（编号从 1 起，画在胶囊左上角，和 HTML 一样）
enum EarlyAccessField: Int, CaseIterable, Hashable {
    case name, want, email, password

    var number: Int { rawValue + 1 }

    var placeholder: String {
        switch self {
        case .name: return "Full Name"
        case .want: return "cinema at home"
        case .email: return "Email"
        case .password: return "Password"
        }
    }

    /// 读屏念的名字
    var spoken: String {
        switch self {
        case .name: return "Full name"
        case .want: return "What you want from Cuven Max"
        case .email: return "Email"
        case .password: return "Password"
        }
    }

    /// UI 测试用的标识
    var testID: String {
        switch self {
        case .name: return "early-name"
        case .want: return "early-want"
        case .email: return "early-email"
        case .password: return "early-password"
        }
    }

    var next: EarlyAccessField? { EarlyAccessField(rawValue: rawValue + 1) }
}

// MARK: - 交申请

enum EarlyAccessAPI {
    /// 后端接上了（security.cuven.us 的 /v1/early-access）：面板下面那行小字不再写 nothing is sent yet
    static let connected = true

    static func isEmail(_ s: String) -> Bool {
        s.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
    }

    /// 交申请没成：面板下面那行字（这一页是英文的，后端的中文说明换成英文）
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// 交申请：姓名、想用来做什么、邮箱、密码（经 TLS 交给后端，后端加胡椒再 PBKDF2，不存明文）。
    /// 审批通过后用这个邮箱和密码登录；同一个邮箱再交会覆盖待审的那一份
    static func submit(name: String, want: String, email: String, password: String, platform: String) async throws {
        let r = await SecurityAPI.earlyAccess(name: name, want: want, email: email, password: password, platform: platform)
        guard case .failure(let f) = r else { return }
        let text: String
        switch f.code {
        case "network": text = "Could not reach Cuven. Check your connection and try again."
        case "bad_email": text = "Use a valid email address."
        // 后端的外部检查（2026-12-14 企业级后台）：一次性邮箱、收不到信的邮箱、出现在泄露库里的密码
        case "disposable_email": text = "Use an email address you check regularly. Temporary inboxes aren’t supported."
        case "bad_email_domain": text = "That address can’t receive email. Check it and try again."
        case "pwned_password": text = "This password has appeared in a data breach. Choose a different one."
        case "weak_password": text = "Use 8+ characters with letters, numbers, and an uppercase letter or a symbol."
        case "missing_name": text = "Enter your name."
        case "missing_want": text = "Enter what you want from Cuven Max."
        case "rate_limited": text = "Too many attempts. Try again in a minute."
        default: text = "Could not send. Please try again."
        }
        throw Failure(errorDescription: text)
    }
}

/// 早期访问的密码规矩：8 个字符以上、有字母和数字，再要一个大写字母或一个特殊字符（用户要求；和后端同一条）；
/// 不符合时说缺哪一样（文案和 HTML 的提示一个口气）
enum EarlyAccessPassword {
    static func issue(_ p: String) -> String? {
        guard PasswordRule.lettersAndDigits(p) else {
            return p.count < 8 ? "Use 8 or more characters." : "Use both letters and numbers."
        }
        return PasswordRule.upperOrSymbol(p) ? nil : "Add an uppercase letter or a symbol."
    }
}

// MARK: - 颜色、字、动效

private enum EAInk {
    /// HTML 的 --accent、浅色空位、填错的空位、--ink。用户要求「强调色和背景颜色更新为 Apple 蓝」：
    /// 红（#fd4042）换成 Apple 蓝（#0071E3，和撕膜卡片上「Cuven Max」同一个蓝）；两种浅色空位按 HTML 的比例跟着换
    /// （浅色空位是强调色在白底上 10%，填错的 23%）
    static let accent = LoginInk.rgb(0x0071e3)
    static let field = LoginInk.rgb(0xe6f1fc)
    static let invalid = LoginInk.rgb(0xc4def9)
    static let ink = LoginInk.rgb(0x151515)
    /// 交给寄信动画的网页（整屏底色从它渐变到台面灰）
    static let accentCSS = "#0071e3"

    /// HTML 的 --spring（420 毫秒，cubic-bezier(.2,.9,.25,1)）
    static let spring = Animation.timingCurve(0.2, 0.9, 0.25, 1, duration: 0.42)
    /// HTML 的 --enter-*（1 秒，cubic-bezier(.25,.1,.25,1)）
    static let enter = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 1)

    /// HTML 用 Helvetica Neue 500；字号按屏幕算好了，不再跟动态字体放大（大字本来就有 24 点以上）
    static func medium(_ size: CGFloat) -> Font { .custom("HelveticaNeue-Medium", fixedSize: size) }
    static func regular(_ size: CGFloat) -> Font { .custom("HelveticaNeue", fixedSize: size) }
}

/// 尺寸都照 HTML 的 token 算（vw、vh 换成这块屏的宽和整屏高）
private struct EAMetrics {
    /// 安全区里的大小（键盘出来时变矮）
    let size: CGSize
    /// 整屏高（含状态栏和底部横条）：字号跟它走，键盘出来时不变
    let screenHeight: CGFloat

    /// --inset
    var inset: CGFloat { 18 }
    /// 句子的字号。HTML 的 --title 是 clamp(35px, min(30px + 1.7vw, 6.5vh), 78px)，手机上最小也有 35 点，
    /// 用户反馈「调整文字大小不要拥挤」：缩到约七成——clamp(24, min(20 + 1.6vw, 4.4vh), 56)，
    /// 手机上约 26 点、iPad 竖着约 33 点（空位、编号、行距都跟着它按比例缩）
    var title: CGFloat { min(56, max(24, min(20 + size.width * 0.016, screenHeight * 0.044))) }
    /// --small：clamp(15px, min(13.5px + .7vw, 3.1vh), 32.5px)
    var small: CGFloat { min(32.5, max(15, min(13.5 + size.width * 0.007, screenHeight * 0.031))) }
    /// --panel-round：clamp(28px, 6vw, 34px) − 18px
    var radius: CGFloat { min(34, max(28, size.width * 0.06)) - 18 }
    /// 面板上面那一条（和下面那行字一样高，面板上下对称）
    var band: CGFloat { inset + small * 1.25 }
    /// 面板下面那行字：上 13、下 5（HTML 的 .eap-caption）
    var captionHeight: CGFloat { 13 + small * 1.25 + 5 }
    /// 面板内边距：max(--inset, --title / 2)
    var pad: CGFloat { max(inset, title / 2) }
    var card: CGRect {
        CGRect(x: inset, y: band, width: max(1, size.width - inset * 2), height: max(1, size.height - band - captionHeight))
    }
}

// MARK: - 句子

/// 句子拆成一个个排版单位：词；空位（后面紧跟的标点和它绑在一起，不会单独掉到下一行开头）；确认键
private enum EAToken {
    case word(String)
    case field(EarlyAccessField, String)
    case confirm
}

private enum EASentence {
    static let tokens: [EAToken] = {
        var out: [EAToken] = []
        func words(_ s: String) {
            for w in s.split(separator: " ") { out.append(.word(String(w))) }
        }
        words("Hello, my name is")
        out.append(.field(.name, "."))
        words("I’d like to try Cuven Max because I want")
        out.append(.field(.want, "."))
        words("My email is")
        out.append(.field(.email, ","))
        words("and I’d like my password to be")
        out.append(.field(.password, "."))
        out.append(.confirm)
        return out
    }()

    /// 交上去以后那一句（HTML 的 #eap-joined：「the list.」两个词连在一起滚）
    static let joined = ["You’re", "on", "the list."]
}

private enum EAPhase {
    /// 填着；交上去了、正在截图交给网页（句子原样留着，确认键还是对勾）；退回文字切换；寄信中；寄完停在台面上
    case form, sealing, joined, mailing, done

    /// 句子还在
    var editing: Bool { self == .form || self == .sealing }
    /// 寄信动画在场上（原生的面板和那行字收起，网页接手势）
    var filming: Bool { self == .mailing || self == .done }
}

// MARK: - 页面

/// 交了一次申请。单独一个对象：人离开以后这一页的 @State 就作不得数了，路上的那次请求手里拿着它才问得到
@MainActor
private final class EATrip {
    var left = false
}

struct EarlyAccessView: View {
    /// 回到落地页
    let onBack: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: EarlyAccessField?
    @State private var values: [EarlyAccessField: String] = [:]
    @State private var invalid: Set<EarlyAccessField> = []
    @State private var feedback = ""
    @State private var phase = EAPhase.form
    @State private var entered = false
    /// 寄信动画（原版 HTML 的 FolderFilm，跑在铺在上面的透明网页里；EarlyAccessFilm.swift）
    @State private var film: EAFilm?
    /// 这一刻的大小（键盘出来时变矮）、整屏高和在窗口里的起点：交给网页摆替身、截图用
    @State private var liveSize = CGSize.zero
    @State private var screenHeight: CGFloat = 0
    @State private var origin = CGPoint.zero
    /// 句子那一块在窗口里的位置（镜头对焦的地方，原版的 title）
    @State private var sentenceFrame = CGRect.zero
    /// 交上去那一刻的大小：键盘收起时面板不跟着变高（截图、动画里的纸和这一刻看到的一样大）
    @State private var frozen: CGSize?
    @State private var warming: Task<Void, Never>?
    @State private var watchdog: Task<Void, Never>?
    /// 触感：填错、交上去了
    @State private var shakes = 0
    @State private var sent = 0
    /// 这一次交上去以后人走了没有（点了「Back」）
    @State private var trip: EATrip?

    private static let top = "early-top"

    var body: some View {
        GeometryReader { geo in
            let fullHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            formStage(EAMetrics(size: frozen ?? geo.size, screenHeight: fullHeight))
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin = $0 }
                .onChange(of: geo.size, initial: true) { _, size in
                    liveSize = size
                    screenHeight = size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
                    // 键盘收起、转屏：面板大小变了，预热好的场景对不上（原版的 fits），按新的大小再预热
                    planWarm()
                }
        }
        .background { EAInk.accent.ignoresSafeArea() }
        .overlay {
            if let film {
                EAFilmLayer(film: film)
                    .ignoresSafeArea()
                    .allowsHitTesting(phase.filming)
                    .opacity(phase == .joined ? 0 : 1)
                    .accessibilityHidden(!phase.filming)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("early-access")
        .sensoryFeedback(.error, trigger: shakes)
        .sensoryFeedback(.success, trigger: sent)
        .onChange(of: values) { _, _ in planWarm() }
        .onDisappear {
            // 网页的事件回调拽着这一页：离开时断开，网页（和它的 WebGL）跟着这一页一起释放
            warming?.cancel()
            watchdog?.cancel()
            film?.onEvent = { _ in }
            film?.onReady = {}
        }
        .onAppear {
            if film == nil { film = EAFilm() }
            // 网页载好（刚打开、交不上重新载入以后）补一次预热：四个空早就填好的话，之前那次预热因为网页没载好落空了
            film?.onReady = { planWarm() }
            if reduceMotion {
                entered = true
            } else {
                withAnimation(EAInk.enter.delay(0.1)) { entered = true }
            }
        }
    }

    // MARK: 表单

    private func formStage(_ m: EAMetrics) -> some View {
        ZStack(alignment: .topLeading) {
            card(m)
                .frame(width: m.card.width, height: m.card.height)
                .opacity(entered && !phase.filming ? 1 : 0)
                .scaleEffect(entered ? 1 : 0.985)
                .blur(radius: entered ? 0 : 10)
                .offset(x: m.card.minX, y: m.card.minY)
            EACaption(small: m.small, dark: false, enabled: phase == .form || phase == .joined, onBack: leave)
                .frame(width: m.card.width, height: m.captionHeight)
                .opacity(entered && !phase.filming ? 1 : 0)
                .offset(x: m.card.minX, y: m.card.maxY)
        }
    }

    private func card(_ m: EAMetrics) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        sentence(m)
                        // 一直占着一行（HTML 的 .feedback 有最小高度）：出字的时候下面不跳
                        // 交的时候说哪里不对；还没交、密码填了却不合规矩时，先轻轻说缺哪一样
                        let note = feedback.isEmpty ? passwordHint : feedback
                        Text(verbatim: note ?? " ")
                            .font(EAInk.regular(m.small))
                            .foregroundStyle(EAInk.accent)
                            .padding(.top, m.small * 0.35)
                            .opacity(note == nil ? 0 : 1)
                            .animation(.easeOut(duration: 0.2), value: note)
                            .accessibilityHidden(note == nil)
                    }
                    .modifier(EAShake(travel: m.title * 0.16, animatableData: CGFloat(shakes)))
                    .allowsHitTesting(phase == .form)
                    .accessibilityHidden(!phase.editing)

                    VStack(alignment: .leading, spacing: m.title * 0.6) {
                        EAJoinedLine(size: m.title, shown: phase == .joined, reduceMotion: reduceMotion)
                        // 没有动画的样子也要说：接着怎么做
                        Text(verbatim: phase == .joined ? note ?? "" : "")
                            .font(EAInk.regular(m.small))
                            .foregroundStyle(EAInk.ink.opacity(0.7))
                            .fixedSize(horizontal: false, vertical: true)
                            .transition(.opacity)
                    }
                    .allowsHitTesting(false)
                }
                .padding(m.pad)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .id(Self.top)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)
            .onChange(of: phase) { _, now in
                // 「You’re on the list.」在最上面：键盘收起时要是滚在半路，先滚回顶上（接着这张面板就要变成纸）
                if now == .joined {
                    withAnimation(EAInk.spring) { proxy.scrollTo(Self.top, anchor: .top) }
                }
            }
        }
        .background { Color.white.overlay { Seal(light: true).allowsHitTesting(false).accessibilityHidden(true) } }
        .clipShape(RoundedRectangle(cornerRadius: m.radius, style: .continuous))
    }

    private func sentence(_ m: EAMetrics) -> some View {
        // 行距：HTML 是 1.2 倍，空位（带上下内边距）会顶到上下两行；用户要求「调整行距」：拉到 1.42 倍
        EAFlow(spacing: m.title * 0.26, pitch: m.title * 1.42) {
            ForEach(Array(EASentence.tokens.enumerated()), id: \.offset) { item in
                token(item.element, m)
                    .modifier(EARoll(shown: phase.editing, index: item.offset, em: m.title, rise: -1, reduceMotion: reduceMotion))
            }
        }
        .font(EAInk.medium(m.title))
        .kerning(-0.012 * m.title)
        .foregroundStyle(EAInk.accent)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { sentenceFrame = $0 }
    }

    @ViewBuilder
    private func token(_ t: EAToken, _ m: EAMetrics) -> some View {
        switch t {
        case .word(let w):
            // 读屏只念四个空和确认键（各自带名字），一个个词不念
            Text(verbatim: w)
                .accessibilityHidden(true)
        case .field(let f, let mark):
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                EAChip(field: f, text: binding(f), invalid: invalid.contains(f), em: m.title, focus: $focus,
                       onSubmit: { advance(from: f) })
                Text(verbatim: mark)
                    .accessibilityHidden(true)
            }
        case .confirm:
            confirm(m)
        }
    }

    /// 确认键：16:9 的胶囊（HTML 的 .confirm，1.96em × 1.1em），四个空都填好之前压到 35%
    private func confirm(_ m: EAMetrics) -> some View {
        Button(action: submit) {
            ZStack {
                Capsule().fill(EAInk.accent)
                Image(systemName: "checkmark")
                    .font(.system(size: m.title * 0.4, weight: .bold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: m.title * 1.96, height: m.title * 1.1)
            .opacity(ready || phase != .form ? 1 : 0.35)
            .contentShape(Capsule())
        }
        .buttonStyle(EAPressStyle())
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        .disabled(phase != .form)
        // HTML：vertical-align -.19em，胶囊底边比字的基线低 0.19em
        .alignmentGuide(.firstTextBaseline) { d in d.height * 0.83 }
        .accessibilityLabel("Join the List")
        .accessibilityIdentifier("early-submit")
    }

    // MARK: 填、查、交

    private func value(_ f: EarlyAccessField) -> String { values[f] ?? "" }

    private func binding(_ f: EarlyAccessField) -> Binding<String> {
        Binding(get: { values[f] ?? "" }, set: { new in
            values[f] = new
            // 和 HTML 一样：一改就不再标成填错；都改好了，下面那行红字也收掉
            if invalid.contains(f) { invalid.remove(f) }
            if invalid.isEmpty && !feedback.isEmpty { feedback = "" }
        })
    }

    private enum EAProblem { case missing, wrong, weak }

    private func problem(of f: EarlyAccessField) -> EAProblem? {
        let v = value(f).trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return .missing }
        switch f {
        case .email: return EarlyAccessAPI.isEmail(v) ? nil : .wrong
        case .password: return EarlyAccessPassword.issue(value(f)) == nil ? nil : .weak
        case .name, .want: return nil
        }
    }

    private var ready: Bool { EarlyAccessField.allCases.allSatisfy { problem(of: $0) == nil } }

    /// 密码填了但还不合规矩：缺哪一样（还没交的时候，句子下面那行轻轻说）
    private var passwordHint: String? {
        let p = value(.password)
        guard phase == .form, !p.isEmpty else { return nil }
        return EarlyAccessPassword.issue(p)
    }

    /// 键盘上的「下一项」：跳到下一个空；最后一个空按「前往」就交
    private func advance(from f: EarlyAccessField) {
        if let n = f.next { focus = n } else { submit() }
    }

    private func submit() {
        guard phase == .form else { return }
        let bad = EarlyAccessField.allCases.filter { problem(of: $0) != nil }
        guard bad.isEmpty else {
            let kinds = bad.compactMap { problem(of: $0) }
            if kinds.contains(.wrong) {
                complain("Enter a valid email address.")
            } else if kinds.contains(.weak) {
                complain(EarlyAccessPassword.issue(value(.password)) ?? "Use 8 or more characters with letters and numbers.")
            } else {
                complain("Fill in all four blanks to continue.")
            }
            invalid = Set(bad)
            focus = bad.first
            return
        }
        invalid = []
        feedback = ""
        focus = nil
        warming?.cancel()
        frozen = layout?.size
        phase = .sealing
        sent += 1
        let name = value(.name).trimmingCharacters(in: .whitespacesAndNewlines)
        let want = value(.want).trimmingCharacters(in: .whitespacesAndNewlines)
        let email = value(.email).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let password = value(.password)
        let trip = EATrip()
        self.trip = trip
        Task {
            // 和原版一样一点确认就开播；交申请同时走。先等一两帧：光标收掉、正在填的空位换回平常的样子再截图
            try? await Task.sleep(for: .milliseconds(80))
            mail()
            do {
                let platform = UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
                try await EarlyAccessAPI.submit(name: name, want: want, email: email, password: password, platform: platform)
            } catch {
                // 交不上（断网、后端说哪里不对）：收掉动画，回到表单
                watchdog?.cancel()
                film?.reset()
                frozen = nil
                phase = .form
                let why = (error as? LocalizedError)?.errorDescription ?? "Could not send. Please try again."
                // 网很慢时动画先放完、露出「Back」，请求过一会儿才失败：人已经不在这一页，红字没人看得到——
                // 他会以为交上了，一直等一封不会来的邮件。这时用系统弹窗说
                if trip.left { Self.tell(why) } else { complain(why) }
            }
        }
    }

    /// 点了「Back」：回落地页；申请要是还在路上，记下人已经走了
    private func leave() {
        trip?.left = true
        onBack()
    }

    private static func tell(_ why: String) {
        let a = UIAlertController(title: "Your application wasn’t sent", message: why, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        UIApplication.topViewController()?.present(a, animated: true)
    }

    /// 填错：下面一行红字（读屏念出来），整句抖一下
    private func complain(_ message: String) {
        feedback = message
        UIAccessibility.post(notification: .announcement, argument: message)
        if reduceMotion {
            shakes += 1
        } else {
            withAnimation(.linear(duration: 0.45)) { shakes += 1 }
        }
    }

    /// 版面：交上去以后用冻住的大小（键盘收起时面板不跟着变高），平时跟着这一刻的大小
    private var layout: EAMetrics? {
        guard liveSize.width > 0, liveSize.height > 0 else { return nil }
        return EAMetrics(size: frozen ?? liveSize, screenHeight: screenHeight)
    }

    /// 舞台：面板、句子、下面那行字在窗口里的位置（预热时不带截图）
    private func stage(_ m: EAMetrics, cardImage: String? = nil, captionImage: String? = nil) -> EAFilmStage {
        let card = m.card.offsetBy(dx: origin.x, dy: origin.y)
        let caption = CGRect(x: card.minX, y: card.maxY, width: card.width, height: m.captionHeight)
        let sentence = sentenceFrame.width > 1 ? sentenceFrame : card.insetBy(dx: m.pad, dy: m.pad)
        return EAFilmStage(card: .init(card), radius: Double(m.radius), sentence: .init(sentence), caption: .init(caption),
                           cardImage: cardImage, captionImage: captionImage, accent: EAInk.accentCSS, reduceMotion: reduceMotion, note: note)
    }

    /// 交上去以后那句：多半几秒就通过，看一眼邮箱就能登录。写上他填的地址，填错了当场看得出来；
    /// 没当场通过的也说得通（信里写着等什么），所以不说「已经开好了」。两行放得下，再长会顶到信封上
    private var note: String? {
        let email = value(.email).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard EarlyAccessAPI.connected, !email.isEmpty else { return nil }
        return "Check \(email) in a minute, then sign in with the password you just set."
    }

    /// 预热（原版：填好并停一下手就预热）：四个空都填好 0.45 秒后先把场景搭好、着色器编好，点确认时立刻开播
    private func planWarm() {
        warming?.cancel()
        guard phase == .form, !reduceMotion, EarlyAccessField.allCases.allSatisfy({ problem(of: $0) == nil }) else { return }
        warming = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, phase == .form, let film, film.supported, let m = layout else { return }
            film.prepare(stage(m))
        }
    }

    /// 寄信：截下面板和下面那行字，交给网页开播（原版的 FolderFilm）；做不了就退回原版的文字切换
    private func mail() {
        guard phase == .sealing else { return }
        guard let film else { showJoined(); return }
        if film.ready {
            roll(film)
            return
        }
        // 网页还没载好（刚打开就交、上一次交不上正在重新载入）：等它说完能不能播，最多 5 秒；
        // 以前这里直接退回文字切换，动画就没了。等的时候面板照原样留在屏上（确认键是对勾）
        watchdog = Task {
            let ok = await film.whenReady(timeout: .seconds(5))
            guard !Task.isCancelled, phase == .sealing else { return }
            if ok { roll(film) } else { showJoined() }
        }
    }

    /// 开播：网页已经说过能不能播
    private func roll(_ film: EAFilm) {
        guard film.supported, let m = layout else { showJoined(); return }
        let card = m.card.offsetBy(dx: origin.x, dy: origin.y)
        let caption = CGRect(x: card.minX, y: card.maxY, width: card.width, height: m.captionHeight)
        guard let cardImage = EAFilm.jpegURL(EAFilm.snapshot(card)) else { showJoined(); return }
        film.onEvent = { event in filmEvent(event) }
        film.play(stage(m, cardImage: cardImage, captionImage: EAFilm.pngURL(EAFilm.snapshot(caption))))
        // 没预热到（填完马上点确认、预热还在编着色器）：网页开播前要现场搭场景、编着色器，iPhone 上可能要两三秒，
        // 以前两秒就放弃、退回文字切换，动画就没了。现在等到 10 秒还没开播才算卡住；网页出错会马上说 failed，不用等这么久
        watchdog = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled, phase == .sealing {
                Perf.log("early access film: no start in 10 s")
                showJoined()
            }
        }
    }

    private func filmEvent(_ event: String) {
        switch event {
        case "started":
            watchdog?.cancel()
            if phase == .sealing { phase = .mailing }
        case "rested":
            if phase == .mailing { phase = .done }
        case "failed":
            if phase == .sealing || phase == .mailing { showJoined() }
        case "back":
            leave()
        default:
            break
        }
    }

    /// 原版做不了动画时的样子（showJoined）：句子收走、「You’re on the list.」上来，下面那行字和「Back」照旧
    private func showJoined() {
        watchdog?.cancel()
        film?.reset()
        if reduceMotion {
            phase = .joined
        } else {
            withAnimation(EAInk.spring) { phase = .joined }
        }
    }
}

// MARK: - 空位

/// 一个空：编号圆点 + 输入框。框的宽度跟着字走（底下垫一份看不见的同样的字把宽度撑出来，和 HTML 的做法一样），
/// 太长就在框里横着滚
private struct EAChip: View {
    let field: EarlyAccessField
    @Binding var text: String
    let invalid: Bool
    /// 句子的字号
    let em: CGFloat
    var focus: FocusState<EarlyAccessField?>.Binding
    let onSubmit: () -> Void

    /// 填了，或者正在填。正在填的时候也按「填了」画（实底、白字），输入框里的字一直是白的、从不换颜色：
    /// 系统的输入框在编辑中途不换字的颜色——以前空着是强调色的字、打了第一个字才换白，字落在同色的底上看不见，
    /// 要退出编辑才显示（用户反馈）；中文拼音还没上屏（绑定的值还是空的）时也一样看得见
    private var filled: Bool { !text.isEmpty || focus.wrappedValue == field }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: em * 0.22) {
            badge
            entry
        }
        .padding(EdgeInsets(top: em * 0.05, leading: em * 0.16, bottom: em * 0.05, trailing: em * 0.18))
        .background(RoundedRectangle(cornerRadius: em * 0.14, style: .continuous).fill(fill))
        .foregroundStyle(filled ? Color.white : EAInk.accent)
        .animation(EAInk.spring, value: filled)
        .animation(EAInk.spring, value: invalid)
    }

    private var fill: Color {
        if filled { return EAInk.accent }
        return invalid ? EAInk.invalid : EAInk.field
    }

    /// 编号：实心圆，抬到大写字母的中线上（HTML 的 .badge）
    private var badge: some View {
        Text(verbatim: "\(field.number)")
            .font(.system(size: em * 0.39, weight: .medium))
            .foregroundStyle(filled ? EAInk.accent : Color.white)
            .frame(width: em * 0.68, height: em * 0.68)
            .background(Circle().fill(filled ? Color.white : EAInk.accent))
            .offset(y: -em * 0.22)
            .onTapGesture { focus.wrappedValue = field }
            .accessibilityHidden(true)
    }

    /// 撑宽度的那份字：没填时是提示字，密码填的是圆点
    private var measure: String {
        if text.isEmpty { return field.placeholder }
        return field == .password ? String(repeating: "●", count: text.count) : text
    }

    private var entry: some View {
        Text(verbatim: measure)
            .lineLimit(1)
            .padding(.trailing, em * 0.08)
            .opacity(0)
            .accessibilityHidden(true)
            .overlay(alignment: .leading) {
                // 提示字只在空着、没在填的时候显示：正在填的时候，输入法还没上屏的字（绑定的值还是空的）不和它叠在一起（用户截图）
                if text.isEmpty && focus.wrappedValue != field {
                    Text(verbatim: field.placeholder)
                        .lineLimit(1)
                        .opacity(0.55)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .leading) { editor }
    }

    @ViewBuilder
    private var editor: some View {
        Group {
            // 系统输入框自己的占位字给空：不给（nil）的话 iOS 拿读屏用的名字（「What you want from Cuven Max」「Full name」）
            // 当占位字画出来，和上面那份提示字叠成重影（用户截图圈出来的两处）
            if field == .password {
                SecureField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: field.spoken) }
            } else {
                TextField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: field.spoken) }
            }
        }
        .textFieldStyle(.plain)
        .focused(focus, equals: field)
        // 字和光标一直是白的（正在填的空位一直是实底，见 filled）
        .foregroundStyle(Color.white)
        .tint(Color.white)
        .submitLabel(field == .password ? .go : .next)
        .onSubmit(onSubmit)
        .modifier(EAKeyboard(field: field))
        .accessibilityIdentifier(field.testID)
    }
}

private struct EAKeyboard: ViewModifier {
    let field: EarlyAccessField

    @ViewBuilder
    func body(content: Content) -> some View {
        switch field {
        case .name:
            content
                .textContentType(.name)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
        case .want:
            content
                .textInputAutocapitalization(.never)
        case .email:
            content
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        case .password:
            content
                .textContentType(.newPassword)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }
}

// MARK: - 排版：一句话按词换行，所有东西对齐到字的基线

private struct EAFlow: Layout {
    /// 词与词之间的空格
    var spacing: CGFloat
    /// 相邻两行基线的距离（HTML 的 line-height 是 1.2；这一页用 1.42，见 sentence）
    var pitch: CGFloat

    private struct Item {
        var index: Int
        var size: CGSize
        var base: CGFloat
        var x: CGFloat
    }

    private struct Row {
        var items: [Item] = []
        var width: CGFloat = 0
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let limit = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? .greatestFiniteMagnitude
        let rs = rows(limit, subviews)
        let used = rs.map { $0.width }.max() ?? 0
        return CGSize(width: limit == .greatestFiniteMagnitude ? used : limit, height: height(rs))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rs = rows(bounds.width, subviews)
        var y: CGFloat = 0
        for (k, r) in rs.enumerated() {
            y = k == 0 ? r.ascent : y + max(pitch, rs[k - 1].descent + r.ascent)
            for it in r.items {
                subviews[it.index].place(at: CGPoint(x: bounds.minX + it.x, y: bounds.minY + y - it.base),
                                         anchor: .topLeading,
                                         proposal: ProposedViewSize(width: it.size.width, height: it.size.height))
            }
        }
    }

    /// 量一个排版单位：本来多宽就多宽；比一行还宽（很长的邮箱）就按一行宽重量
    private func measure(_ s: LayoutSubview, _ limit: CGFloat) -> (size: CGSize, base: CGFloat) {
        var proposal = ProposedViewSize.unspecified
        var size = s.sizeThatFits(proposal)
        if size.width > limit {
            proposal = ProposedViewSize(width: limit, height: nil)
            size = s.sizeThatFits(proposal)
        }
        let base = s.dimensions(in: proposal)[VerticalAlignment.firstTextBaseline]
        return (CGSize(width: min(size.width, limit), height: size.height), base)
    }

    private func rows(_ limit: CGFloat, _ subviews: Subviews) -> [Row] {
        var out: [Row] = []
        var row = Row()
        for (i, s) in subviews.enumerated() {
            let (size, base) = measure(s, limit)
            let x = row.items.isEmpty ? 0 : row.width + spacing
            if !row.items.isEmpty && x + size.width > limit + 0.5 {
                out.append(row)
                row = Row()
                row.items.append(Item(index: i, size: size, base: base, x: 0))
                row.width = size.width
            } else {
                row.items.append(Item(index: i, size: size, base: base, x: x))
                row.width = x + size.width
            }
            row.ascent = max(row.ascent, base)
            row.descent = max(row.descent, size.height - base)
        }
        if !row.items.isEmpty { out.append(row) }
        return out
    }

    private func height(_ rs: [Row]) -> CGFloat {
        guard let first = rs.first, let last = rs.last else { return 0 }
        var y = first.ascent
        for k in rs.indices.dropFirst() {
            y += max(pitch, rs[k - 1].descent + rs[k].ascent)
        }
        return y + last.descent
    }
}

// MARK: - 小动效

/// HTML 的 .rollable：收走时往上走、缩到 0.75、糊掉、淡出；进来时反过来。一个词一个词错开 24 毫秒
private struct EARoll: ViewModifier {
    let shown: Bool
    let index: Int
    /// 字号
    let em: CGFloat
    /// 藏起来时在哪边：-1 上面，1 下面
    let rise: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let still = shown || reduceMotion
        return content
            .opacity(shown ? 1 : 0)
            .scaleEffect(still ? 1 : 0.75)
            .blur(radius: still ? 0 : em * 0.2)
            .offset(y: still ? 0 : rise * em * 0.211)
            .animation(reduceMotion ? Animation.linear(duration: 0.2) : EAInk.spring.delay(Double(index) * 0.024), value: shown)
    }
}

/// 填错时整句左右抖：三个来回，越抖越小
private struct EAShake: GeometryEffect {
    var travel: CGFloat
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let p = animatableData - animatableData.rounded(.down)
        let x = travel * sin(p * .pi * 6) * (1 - p)
        return ProjectionTransform(CGAffineTransform(translationX: x, y: 0))
    }
}

private struct EAPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// 交上去以后那一句（HTML 的 #eap-joined）
private struct EAJoinedLine: View {
    let size: CGFloat
    let shown: Bool
    let reduceMotion: Bool

    var body: some View {
        EAFlow(spacing: size * 0.26, pitch: size * 1.2) {
            ForEach(Array(EASentence.joined.enumerated()), id: \.offset) { item in
                Text(verbatim: item.element)
                    .modifier(EARoll(shown: shown, index: item.offset, em: size, rise: 1, reduceMotion: reduceMotion))
            }
        }
        .font(EAInk.medium(size))
        .kerning(-0.012 * size)
        .foregroundStyle(EAInk.accent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("You’re on the list.")
        .accessibilityHidden(!shown)
    }
}

/// 面板下面那一行：左边一行小字，右边「Back」（下划线）。点按区域上下各多 12 点，不改排版
private struct EACaption: View {
    let small: CGFloat
    /// 灰色台面上用深色字
    let dark: Bool
    let enabled: Bool
    let onBack: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(verbatim: EarlyAccessAPI.connected ? "Early Access · Cuven Max" : "Early Access · nothing is sent yet")
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 0)
            Button(action: onBack) {
                Text(verbatim: "Back")
                    .underline()
                    .padding(.vertical, 12)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                    .padding(.vertical, -12)
                    .padding(.horizontal, -10)
            }
            .buttonStyle(EAPressStyle())
            .hoverEffect(.highlight)
            .keyboardShortcut(.cancelAction)
            .disabled(!enabled)
            .accessibilityIdentifier("early-back")
        }
        .font(EAInk.regular(small))
        .foregroundStyle(dark ? EAInk.ink : Color.white)
        .padding(.top, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
