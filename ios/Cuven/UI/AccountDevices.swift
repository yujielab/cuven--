import SwiftUI

// MARK: - 登录的设备（「我的」›「登录与安全」›「登录的设备」）
//
// 新后端（security.cuven.us）一台设备登录一次就是一条：这里列出来（哪台、怎么登录的、在哪儿、最近什么时候用过），
// 不认识的可以登出（那台设备下次联网就回到登录页）。新设备登录的提醒邮件里让用户来这里登出。
// 这台自己不能在这里登出（用页面底下的「退出登录」）。
// 上面那句话叫人更改密码：清单下面有一颗「更改密码」（ChangePasswordSheet）。以前 App 里没有改密码的地方，
// 只能退出登录、到登录页点「忘记密码？」，页面上又没说。
// 修（用户截图 2026-12-21「登录的设备列表和处理管线有问题」）：点「退出登录」回「没有这台设备」——路径里的 id 转义错了
// （SecurityAPI.removeDevice）；名字一律「iPhone · Cuven」认不出来——登录时改报机型（DeviceModel），这台用本机认出来的机型，
// 以前登录的那几条去掉「 · Cuven」尾巴；退出成功（或者后端说早就没有这一条）以后重新拉一次清单，和后端对齐。
// 确认框挂在每一行的「退出登录」上：iOS 26 起它是从按钮里弹出来的气泡，挂在整页上会指到别处

struct DevicesSheet: View {
    @Environment(AccountStore.self) private var account
    @State private var devices: [SecurityAPI.Device] = []
    @State private var loaded = false
    @State private var status = ProfileStatus.empty
    @State private var removing: String?
    @State private var confirm: SecurityAPI.Device?
    /// 确认框标题里那台设备的名字：单独存一份，确认框收起时 confirm 清空，标题不会跟着跳成「未知设备」
    @State private var confirmName = ""
    @State private var changingPassword = false

    var body: some View {
        ProfileSheetFrame(title: L("登录的设备"), busy: removing != nil) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L("你的 Cuven 账户已在这些设备上登录。如果有不认识的设备，请让它退出登录并更改密码。"))
                    .font(.subheadline)
                    .foregroundStyle(DSInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 18)
                // 载入中：先放三行和设备行一样高的占位（HIG Loading：尽快显示点东西），载入完淡成真的列表
                if !loaded {
                    placeholder
                        .transition(.opacity)
                }
                ForEach(devices) { d in
                    row(d)
                    if d.id != devices.last?.id {
                        Rectangle().fill(Color.white.opacity(0.1)).frame(height: 0.5)
                    }
                }
                ProfileStatusLine(status: status)
                    .padding(.top, 10)
                // 没载入成功（断网等）：给一颗「重试」，不用关掉弹层再打开
                if loaded && devices.isEmpty && status.isError {
                    Button(L("重试")) {
                        loaded = false
                        status = .empty
                        Task { await load() }
                    }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("devices-retry")
                }
                Button(L("更改密码")) { changingPassword = true }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(removing != nil)
                    .accessibilityIdentifier("devices-change-password")
            }
        }
        .task { await load() }
        .sheet(isPresented: $changingPassword) {
            ChangePasswordSheet {
                status = .success(L("密码已更改。其他设备会退出登录。"))
                Task { await load(keepStatus: true) }
            }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { i in
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: "iphone")
                        .font(.title3)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L("iPhone 设备名称"))
                            .font(.body.weight(.semibold))
                        Text(L("电子邮件验证码 · 城市 · 最近使用"))
                            .font(.footnote)
                    }
                    Spacer(minLength: 8)
                }
                .padding(.vertical, 12)
                if i < 2 {
                    Rectangle().fill(Color.white.opacity(0.1)).frame(height: 0.5)
                }
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("正在载入登录的设备"))
    }

    private func row(_ d: SecurityAPI.Device) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon(d))
                .font(.title3)
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name(d))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if d.current {
                        Text(L("这台设备"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ProfileInk.good)
                    }
                }
                Text(detail(d))
                    .font(.footnote)
                    .foregroundStyle(DSInk.tertiary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if !d.current {
                Button {
                    confirmName = name(d)
                    confirm = d
                } label: {
                    if removing == d.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L("退出登录"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(ProfileInk.bad)
                    }
                }
                .buttonStyle(.plain)
                // 字只有一行高：点按区撑到 44 点（HIG）
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .disabled(removing != nil)
                .accessibilityLabel(L("让 \(name(d)) 退出登录"))
                // 从这一颗弹出来（iOS 26 的确认框是指着来源的气泡）；长按菜单里选的也从这里出来
                .confirmationDialog(L("要让「\(confirmName)」退出登录吗？"),
                                    isPresented: Binding(get: { confirm?.id == d.id }, set: { if !$0 { confirm = nil } }),
                                    titleVisibility: .visible) {
                    Button(L("退出登录"), role: .destructive) { Task { await remove(d) } }
                    Button(L("取消"), role: .cancel) {}
                } message: {
                    Text(L("它下次联网时会退出登录，回到登录页。"))
                }
            }
        }
        .padding(.vertical, 12)
        // 长按（iPad 上右键）也能让它退出登录，和行尾那颗一样先确认；这台自己没有
        .contentShape(Rectangle())
        .contextMenu {
            if !d.current {
                Button(role: .destructive) {
                    confirmName = name(d)
                    confirm = d
                } label: {
                    Label(L("退出登录"), systemImage: "rectangle.portrait.and.arrow.right")
                }
                .disabled(removing != nil)
            }
        }
    }

    /// 这一条叫什么：这台用本机认出来的机型（它登录时可能还是旧版，报的是「iPhone · Cuven」）；
    /// 别的照后端存的，以前那个「 · Cuven」尾巴去掉（每一条都有，读着像机型的一部分）
    private func name(_ d: SecurityAPI.Device) -> String {
        if d.current { return DeviceModel.name }
        guard var n = d.name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return L("未知设备") }
        if n.hasSuffix(" · Cuven") { n.removeLast(" · Cuven".count) }
        return L10n.t(n)
    }

    private func icon(_ d: SecurityAPI.Device) -> String {
        switch d.platform {
        case "ipados": return "ipad"
        case "ios": return "iphone"
        case "web": return "safari"
        case "tvos": return "appletv"
        default: return "desktopcomputer"
        }
    }

    private func detail(_ d: SecurityAPI.Device) -> String {
        var parts: [String] = [AccountView.methodName(d.method ?? "", bio: account.biometryName)].filter { !$0.isEmpty }
        let place = [d.city, d.country.map(Self.region)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: L("，"))
        if !place.isEmpty { parts.append(place) }
        if let t = d.lastSeenAt, t > 0 {
            let date = Date(timeIntervalSince1970: t / 1000)
            let ago = date.formatted(.relative(presentation: .named).locale(L10n.locale))
            parts.append(d.current ? L("正在使用") : L("最近使用 \(ago)"))
        }
        return parts.joined(separator: " · ")
    }

    private static func region(_ cc: String) -> String {
        L10n.locale.localizedString(forRegionCode: cc.uppercased()) ?? cc
    }

    /// 拉清单。keepStatus：刚退出了一台，「已退出登录」那一行留着（只有拉失败才换成出错）
    private func load(keepStatus: Bool = false) async {
        switch await SecurityAPI.devices() {
        case .success(let list):
            let sorted = list.sorted { a, b in a.current != b.current ? a.current : (a.lastSeenAt ?? 0) > (b.lastSeenAt ?? 0) }
            withAnimation(.easeInOut(duration: 0.25)) { devices = sorted }
            if !keepStatus { status = .empty }
        case .failure(let f):
            if !keepStatus {
                status = .error(f.isNetwork ? L("未接入互联网。请检查网络连接后重试。") : L10n.t(f.message))
            }
        }
        withAnimation(.easeInOut(duration: 0.25)) { loaded = true }
    }

    private func remove(_ d: SecurityAPI.Device) async {
        let label = name(d)
        removing = d.id
        let r = await SecurityAPI.removeDevice(d.id)
        removing = nil
        switch r {
        case .success:
            gone(d, label: label)
        case .failure(let f) where f.status == 404:
            // 后端说没有这一条：早就退出了（过期、在别处登出过）。对用户来说一样是「已经退出」，清单里拿掉
            gone(d, label: label)
        case .failure(let f):
            status = .error(f.isNetwork ? L("未接入互联网。请检查网络连接后重试。") : L10n.t(f.message))
            Haptics.error()
        }
    }

    /// 这一条没了：先从清单里拿掉，再拉一次和后端对齐
    private func gone(_ d: SecurityAPI.Device, label: String) {
        withAnimation(.easeOut(duration: 0.25)) { devices.removeAll { $0.id == d.id } }
        status = .success(L("「\(label)」已退出登录"))
        Haptics.success()
        Task { await load(keepStatus: true) }
    }
}

/// 更改密码：先输现在的，再输两遍新的（规矩和登录页「设定新密码」同一条：PasswordRule）。
/// 改好以后后端让别的设备都退出登录，这台留着，并且给账户的电子邮件发一封说明
private struct ChangePasswordSheet: View {
    let onChanged: () -> Void
    private enum Field: Hashable { case current, new, again }

    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var new = ""
    @State private var again = ""
    @State private var saving = false
    /// 没改成的那一句（红字）；接着打字就收掉
    @State private var failure: String?
    @FocusState private var focus: Field?

    private var ready: Bool { !current.isEmpty && PasswordRule.isStrong(new) && new == again }

    /// 按钮上面那一行：没改成的原因；边打边核对的提示是灰字
    private var status: ProfileStatus {
        if let failure { return .error(failure) }
        if !new.isEmpty, let issue = PasswordRule.issue(new) { return .info(issue) }
        if !again.isEmpty, new != again { return .info(L("两次输入的密码不一致。")) }
        return .empty
    }

    var body: some View {
        ProfileSheetFrame(title: L("更改密码"), busy: saving) {
            VStack(alignment: .leading, spacing: 12) {
                Text(PasswordRule.hint)
                    .font(.subheadline)
                    .foregroundStyle(DSInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
                box(L("当前密码"), text: $current, .current)
                box(L("新密码"), text: $new, .new)
                box(L("再次输入密码"), text: $again, .again)
                ProfileStatusLine(status: status)
                    .padding(.horizontal, 4)
                ProfilePrimaryButton(title: L("更改密码"), enabled: ready, busy: saving) { save() }
                    .accessibilityIdentifier("change-password-save")
            }
        }
        .onAppear { focus = .current }
    }

    private func box(_ title: String, text: Binding<String>, _ f: Field) -> some View {
        SecureField("", text: text, prompt: Text(title).foregroundStyle(DSInk.tertiary))
            .textContentType(f == .current ? .password : .newPassword)
            .submitLabel(f == .again ? .done : .next)
            .focused($focus, equals: f)
            .onSubmit { submitted(f) }
            .onChange(of: text.wrappedValue) { _, _ in failure = nil }
            .modifier(ProfileFieldStyle(focused: focus == f))
            .disabled(saving)
            .accessibilityLabel(title)
    }

    private func submitted(_ f: Field) {
        switch f {
        case .current: focus = .new
        case .new: focus = .again
        case .again: save()
        }
    }

    private func save() {
        guard ready, !saving else { return }
        saving = true
        failure = nil
        focus = nil
        Task {
            let r = await SecurityAPI.changePassword(current: current, new: new)
            saving = false
            switch r {
            case .success:
                Haptics.success()
                onChanged()
                dismiss()
            case .failure(let f):
                failure = f.isNetwork ? L("未接入互联网。请检查网络连接后重试。") : L10n.t(f.message)
                Haptics.error()
            }
        }
    }
}
