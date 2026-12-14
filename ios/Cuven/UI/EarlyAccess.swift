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
// · 交上去以后：句子一个词一个词收走，换成「You’re on the list.」；约 1 秒后白色面板缩成一张纸，滑进黑色硬壳信封（橙色内衬），
//   封盖合上，信封翻面，停在灰色台面上，下面一行字和「Back」。HTML 这一段是 three.js 的 3D 场景（纸会弯、有景深和颗粒），
//   这里用 SwiftUI 的 2.5D 变换做近似。减弱动态效果时不抖、不寄信，直接换成结果。
// · 密码和注册账户同一条规矩（PasswordHash.isStrong：至少 8 个字符，有字母和数字），只在本机做 PBKDF2，交出去的是哈希。
// · 交到哪：EarlyAccessAPI.submit。后端等用户给源码再接；接上以前不联网（只在本机走一遍，好在真机上看界面和动画），
//   面板下面那行小字写明 nothing is sent yet。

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

/// 一份申请。密码只放哈希（和注册账户同一套 PBKDF2，就是账户档 v2 的 pass 字段）
struct EarlyAccessApplication: Encodable {
    let name: String
    let want: String
    let email: String
    let pass: AccountRecord.PassHash
    let platform: String
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case name, want, email, pass, platform
        case createdAt = "created_at"
    }
}

enum EarlyAccessAPI {
    /// 后端接上了没有（等用户给源码）。没接上：不联网，面板下面那行小字写明
    static let connected = false

    static func isEmail(_ s: String) -> Bool {
        s.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
    }

    /// 在本机把申请做好：密码换成哈希（PBKDF2 31 万轮，PasswordHash.make 自己放到后台线程算）
    static func application(name: String, want: String, email: String, password: String) async -> EarlyAccessApplication {
        let pass = await PasswordHash.make(password)
        return EarlyAccessApplication(name: name, want: want, email: email, pass: pass, platform: "ios",
                                      createdAt: ISO8601DateFormatter().string(from: Date()))
    }

    /// 交申请。后端没接上以前只停一下（确认键上的转圈露个脸），不发请求
    static func submit(_ application: EarlyAccessApplication) async throws {
        _ = application
        try await Task.sleep(for: .milliseconds(500))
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
    /// 寄信：灰色台面、黑色硬壳、橙色内衬
    static let table = LoginInk.rgb(0xd2d2cf)
    static let shell = LoginInk.rgb(0x18181a)
    static let shellLight = LoginInk.rgb(0x2b2b2e)
    static let lining = LoginInk.rgb(0xff7a2e)
    static let liningDeep = LoginInk.rgb(0xd95a17)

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
    case form, sending, joined, mailing, done

    /// 句子还在（没交上去）
    var editing: Bool { self == .form || self == .sending }
}

// MARK: - 页面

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
    /// 寄信动画开始的那一刻
    @State private var mailStart = Date.distantFuture
    /// 触感：填错、交上去了、封盖合上和信封落下
    @State private var shakes = 0
    @State private var sent = 0
    @State private var thuds = 0

    private static let top = "early-top"

    var body: some View {
        GeometryReader { geo in
            let m = EAMetrics(size: geo.size,
                              screenHeight: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
            Group {
                if phase == .mailing || phase == .done {
                    TimelineView(.animation(paused: phase == .done)) { tl in
                        EAMailScene(t: phase == .done ? EAMail.total : max(0, tl.date.timeIntervalSince(mailStart)),
                                    m: m, email: value(.email), onBack: onBack)
                    }
                } else {
                    formStage(m)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background { EAInk.accent.ignoresSafeArea() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("early-access")
        .sensoryFeedback(.error, trigger: shakes)
        .sensoryFeedback(.success, trigger: sent)
        .sensoryFeedback(.impact(weight: .light), trigger: thuds)
        .onAppear {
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
                .opacity(entered ? 1 : 0)
                .scaleEffect(entered ? 1 : 0.985)
                .blur(radius: entered ? 0 : 10)
                .offset(x: m.card.minX, y: m.card.minY)
            EACaption(small: m.small, dark: false, enabled: phase == .form, onBack: onBack)
                .frame(width: m.card.width, height: m.captionHeight)
                .opacity(entered ? 1 : 0)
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
                        Text(verbatim: feedback.isEmpty ? " " : feedback)
                            .font(EAInk.regular(m.small))
                            .foregroundStyle(EAInk.accent)
                            .padding(.top, m.small * 0.35)
                            .opacity(feedback.isEmpty ? 0 : 1)
                            .accessibilityHidden(feedback.isEmpty)
                    }
                    .modifier(EAShake(travel: m.title * 0.16, animatableData: CGFloat(shakes)))
                    .allowsHitTesting(phase == .form)
                    .accessibilityHidden(!phase.editing)

                    EAJoinedLine(size: m.title, shown: phase == .joined, reduceMotion: reduceMotion)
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
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: m.radius, style: .continuous))
    }

    private func sentence(_ m: EAMetrics) -> some View {
        EAFlow(spacing: m.title * 0.26, pitch: m.title * 1.2) {
            ForEach(Array(EASentence.tokens.enumerated()), id: \.offset) { item in
                token(item.element, m)
                    .modifier(EARoll(shown: phase.editing, index: item.offset, em: m.title, rise: -1, reduceMotion: reduceMotion))
            }
        }
        .font(EAInk.medium(m.title))
        .kerning(-0.012 * m.title)
        .foregroundStyle(EAInk.accent)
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
                if phase == .sending {
                    ProgressView()
                        .tint(Color.white)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: m.title * 0.4, weight: .bold))
                        .foregroundStyle(Color.white)
                }
            }
            .frame(width: m.title * 1.96, height: m.title * 1.1)
            .opacity(ready || phase == .sending ? 1 : 0.35)
            .contentShape(Capsule())
        }
        .buttonStyle(EAPressStyle())
        .disabled(phase != .form)
        // HTML：vertical-align -.19em，胶囊底边比字的基线低 0.19em
        .alignmentGuide(.firstTextBaseline) { d in d.height * 0.83 }
        .accessibilityLabel("Submit")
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
        case .password: return PasswordHash.isStrong(value(f)) ? nil : .weak
        case .name, .want: return nil
        }
    }

    private var ready: Bool { EarlyAccessField.allCases.allSatisfy { problem(of: $0) == nil } }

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
                complain("That email does not look right.")
            } else if kinds.contains(.weak) {
                complain("Use 8 or more characters with letters and numbers.")
            } else {
                complain("Fill in every field first.")
            }
            invalid = Set(bad)
            focus = bad.first
            return
        }
        invalid = []
        feedback = ""
        focus = nil
        phase = .sending
        let name = value(.name).trimmingCharacters(in: .whitespacesAndNewlines)
        let want = value(.want).trimmingCharacters(in: .whitespacesAndNewlines)
        let email = value(.email).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let password = value(.password)
        Task {
            do {
                let application = await EarlyAccessAPI.application(name: name, want: want, email: email, password: password)
                try await EarlyAccessAPI.submit(application)
                arrive()
            } catch {
                phase = .form
                complain((error as? LocalizedError)?.errorDescription ?? "Could not send. Please try again.")
            }
        }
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

    /// 交上去了：句子收走、「You’re on the list.」上来；约 1.1 秒后面板变成纸开始寄信
    private func arrive() {
        sent += 1
        guard !reduceMotion else {
            phase = .done
            return
        }
        withAnimation(EAInk.spring) { phase = .joined }
        Task {
            try? await Task.sleep(for: .milliseconds(1100))
            mailStart = Date()
            phase = .mailing
            try? await Task.sleep(for: .seconds(EAMail.shut.1))
            thuds += 1
            try? await Task.sleep(for: .seconds(EAMail.flip.1 - EAMail.shut.1))
            thuds += 1
            try? await Task.sleep(for: .seconds(EAMail.total - EAMail.flip.1))
            phase = .done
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
                if text.isEmpty {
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
            if field == .password {
                SecureField(text: $text, prompt: nil) { Text(verbatim: field.spoken) }
            } else {
                TextField(text: $text, prompt: nil) { Text(verbatim: field.spoken) }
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
    /// 相邻两行基线的距离（HTML 的 line-height 1.2）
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
            .disabled(!enabled)
            .accessibilityIdentifier("early-back")
        }
        .font(EAInk.regular(small))
        .foregroundStyle(dark ? EAInk.ink : Color.white)
        .padding(.top, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - 寄信

/// 寄信动画的时间点（秒，从面板开始变成纸算）
private enum EAMail {
    /// 底色红淡成台面灰
    static let fade = (0.0, 0.7)
    /// 面板缩成纸
    static let morph = (0.05, 0.85)
    /// 信封从屏幕下面上来
    static let rise = (0.3, 1.0)
    /// 纸滑进信封
    static let insert = (1.0, 1.75)
    /// 封盖合上
    static let shut = (1.8, 2.3)
    /// 信封翻面、落下
    static let flip = (2.45, 3.25)
    /// 结尾的字和「Back」
    static let outro = (3.25, 3.7)
    static let total = 3.7
    static let inOut = CSSBezier(0.45, 0, 0.2, 1)

    /// t 在这一段里走到哪了（0…1，过了缓动）
    static func p(_ t: Double, _ span: (Double, Double), _ ease: CSSBezier = .ios) -> Double {
        ease(min(1, max(0, (t - span.0) / (span.1 - span.0))))
    }
}

private struct EAMailScene: View {
    let t: Double
    let m: EAMetrics
    let email: String
    let onBack: () -> Void

    var body: some View {
        let W = m.size.width
        let H = m.size.height
        let card = m.card
        // 信封：竖着的硬壳，宽 58% 屏宽（最宽 280；矮窗口按高再限），停在屏高 56% 附近
        let ew = max(80, min(280, W * 0.58, H * 0.5 / 1.24))
        let eh = ew * 1.24
        let ex = (W - ew) / 2
        let restY = H * 0.56 - eh / 2
        let rise = EAMail.p(t, EAMail.rise, .easeOut)
        let ey = restY + CGFloat(1 - rise) * (H - restY + 60)
        // 纸：就是那张白色面板，等比缩小（不宽过信封的 86%；进信封以前整张露在信封上面）
        let room = restY + eh * 0.36 - m.band - 8
        let s = max(0.05, min(ew * 0.86 / card.width, room / card.height))
        let morph = EAMail.p(t, EAMail.morph)
        let insert = EAMail.p(t, EAMail.insert, EAMail.inOut)
        let top0 = restY + eh * 0.36 - card.height * s
        let top1 = restY + eh * 0.12 + 4
        let paperTop = top0 + (top1 - top0) * CGFloat(insert)
        let k = CGFloat(morph)
        let scale = 1 + (s - 1) * k
        let px = card.minX + ((W - card.width * s) / 2 - card.minX) * k
        let py = card.minY + (paperTop - card.minY) * k
        // 封盖：180 是完全打开（朝上），0 是合上
        let flap = 180 * (1 - EAMail.p(t, EAMail.shut, EAMail.inOut))
        let turn = EAMail.p(t, EAMail.flip, EAMail.inOut)
        let lift = CGFloat(sin(turn * Double.pi))
        let outro = EAMail.p(t, EAMail.outro, .easeOut)

        ZStack(alignment: .topLeading) {
            // 红底在外面一直垫着，这里盖一层台面的灰
            EAInk.table
                .opacity(EAMail.p(t, EAMail.fade, .linear))
                .ignoresSafeArea()
            // 信封在台面上的影子；翻面抬起来时影子淡一点、散一点
            RoundedRectangle(cornerRadius: ew * 0.06, style: .continuous)
                .fill(Color.black.opacity(0.24 * rise * (1 - 0.4 * Double(lift))))
                .frame(width: ew, height: eh)
                .blur(radius: 14 + 12 * lift)
                .offset(x: ex, y: ey + 12 + 16 * lift)
            if t < EAMail.flip.0 {
                // 从后往前：内衬、打开的封盖、纸、口袋、合上的封盖
                EALining(width: ew, height: eh)
                    .offset(x: ex, y: ey)
                if flap > 90 {
                    EAFlap(width: ew, height: eh, angle: flap)
                        .offset(x: ex, y: ey)
                }
                // 纸滑进去以后，伸到信封底边下面的那一截藏起来（当它在信封里）
                ZStack(alignment: .topLeading) {
                    EAPaper(m: m, shadow: morph * (1 - insert))
                        .scaleEffect(scale, anchor: .topLeading)
                        .offset(x: px, y: py)
                }
                .frame(width: W, height: H, alignment: .topLeading)
                .mask(alignment: .topLeading) {
                    Rectangle().frame(width: W, height: max(0, t < EAMail.insert.0 ? H * 4 : restY + eh))
                }
                EAPocket(width: ew, height: eh)
                    .offset(x: ex, y: ey + eh * 0.12)
                if flap <= 90 {
                    EAFlap(width: ew, height: eh, angle: flap)
                        .offset(x: ex, y: ey)
                }
            } else {
                EAClosedEnvelope(width: ew, height: eh, front: turn > 0.5)
                    .rotation3DEffect(.degrees(180 * turn), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
                    .scaleEffect(1 + 0.06 * lift)
                    .offset(x: ex, y: ey - 10 * lift)
            }
            VStack(spacing: m.small * 0.45) {
                Text(verbatim: "You’re on the list.")
                    .font(EAInk.medium(m.title * 0.62))
                    .kerning(-0.012 * m.title * 0.62)
                    .foregroundStyle(EAInk.ink)
                Text(verbatim: "We’ll write to \(email) when you’re in.")
                    .font(EAInk.regular(m.small))
                    .foregroundStyle(EAInk.ink.opacity(0.6))
            }
            .multilineTextAlignment(.center)
            .frame(width: max(1, W - m.inset * 2))
            .offset(x: m.inset, y: restY + eh + 24)
            .opacity(outro)
            .accessibilityElement(children: .combine)
            .accessibilityHidden(outro < 0.5)
            // 面板下面那行：红底时的白字先淡掉，结尾换成台面上的深色字
            if t < 0.3 {
                EACaption(small: m.small, dark: false, enabled: false, onBack: onBack)
                    .frame(width: card.width, height: m.captionHeight)
                    .offset(x: card.minX, y: card.maxY)
                    .opacity(1 - EAMail.p(t, (0, 0.25), .linear))
            }
            if t >= EAMail.outro.0 {
                EACaption(small: m.small, dark: true, enabled: true, onBack: onBack)
                    .frame(width: card.width, height: m.captionHeight)
                    .offset(x: card.minX, y: card.maxY)
                    .opacity(outro)
            }
        }
        .frame(width: W, height: H, alignment: .topLeading)
    }
}

/// 交上去以后的白色面板（就是变成纸的那一张）：和表单页的面板一样大、那句字在同一个位置，交接时对得上
private struct EAPaper: View {
    let m: EAMetrics
    /// 拿起来时的影子（0…1）
    let shadow: Double

    var body: some View {
        RoundedRectangle(cornerRadius: m.radius, style: .continuous)
            .fill(Color.white)
            .frame(width: m.card.width, height: m.card.height)
            .overlay(alignment: .topLeading) {
                EAJoinedLine(size: m.title, shown: true, reduceMotion: true)
                    .frame(width: max(1, m.card.width - m.pad * 2), alignment: .topLeading)
                    .padding(m.pad)
            }
            .shadow(color: Color.black.opacity(0.22 * shadow), radius: 18, y: 10)
    }
}

/// 信封远的那一片：朝着我们的是橙色内衬
private struct EALining: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: width * 0.05, style: .continuous)
            .fill(LinearGradient(colors: [EAInk.lining, EAInk.liningDeep], startPoint: .top, endPoint: .bottom))
            .frame(width: width, height: height)
    }
}

/// 信封近的那一片（口袋）：从信封上沿往下 12% 开始，口上正中一个拇指缺口
private struct EAPocket: View {
    let width: CGFloat
    /// 整个信封的高
    let height: CGFloat

    var body: some View {
        EAPocketShape(corner: width * 0.05)
            .fill(LinearGradient(colors: [EAInk.shellLight, EAInk.shell], startPoint: .top, endPoint: .bottom))
            .frame(width: width, height: height * 0.88)
    }
}

/// 封盖：挂在信封上沿，合上时盖住上面 34%；转过 90° 以后看到的是里面（内衬）
private struct EAFlap: View {
    let width: CGFloat
    /// 整个信封的高
    let height: CGFloat
    /// 0 合上，180 完全打开（朝上）
    let angle: Double

    var body: some View {
        EAFlapShape()
            .fill(angle > 90 ? EAInk.lining : EAInk.shellLight)
            .frame(width: width, height: height * 0.34)
            .shadow(color: Color.black.opacity(angle < 90 ? 0.35 : 0), radius: 4, y: 2)
            .rotation3DEffect(.degrees(angle), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.5)
    }
}

/// 合上的信封，翻面用：背面是口袋和封盖，正面印着字（转过 90° 以后 SwiftUI 画的是镜像，先镜像回来）
private struct EAClosedEnvelope: View {
    let width: CGFloat
    let height: CGFloat
    let front: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if front {
                face
                    .scaleEffect(x: -1, y: 1)
            } else {
                EALining(width: width, height: height)
                EAPocket(width: width, height: height)
                    .offset(y: height * 0.12)
                EAFlap(width: width, height: height, angle: 0)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }

    /// 正面：印的字（HTML 的 imprint：title + maker 两行；这里换成 Cuven 的）
    private var face: some View {
        RoundedRectangle(cornerRadius: width * 0.05, style: .continuous)
            .fill(LinearGradient(colors: [EAInk.shellLight, EAInk.shell], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: width, height: height)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: "Sent to")
                    Text(verbatim: "Cuven Max")
                    Spacer(minLength: 0)
                    Text(verbatim: "Cuven")
                        .font(EAInk.regular(width * 0.055))
                        .foregroundStyle(Color.white.opacity(0.5))
                    Text(verbatim: "Early Access")
                        .font(EAInk.regular(width * 0.055))
                        .foregroundStyle(Color.white.opacity(0.5))
                }
                .font(EAInk.medium(width * 0.09))
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(width * 0.09)
                .frame(width: width, height: height, alignment: .topLeading)
            }
    }
}

private struct EAPocketShape: Shape {
    var corner: CGFloat

    func path(in r: CGRect) -> Path {
        var p = Path()
        let notch = r.width * 0.09
        let c = min(corner, r.height / 2)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.midX - notch * 1.4, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.midX + notch * 1.4, y: r.minY), control: CGPoint(x: r.midX, y: r.minY + notch * 1.6))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
        p.addQuadCurve(to: CGPoint(x: r.maxX - c, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + c, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - c), control: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

private struct EAFlapShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let taper = r.width * 0.08
        let c = min(r.height * 0.3, r.width * 0.06)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - taper, y: r.maxY - c))
        p.addQuadCurve(to: CGPoint(x: r.maxX - taper - c, y: r.maxY), control: CGPoint(x: r.maxX - taper, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + taper + c, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX + taper, y: r.maxY - c), control: CGPoint(x: r.minX + taper, y: r.maxY))
        p.closeSubpath()
        return p
    }
}
