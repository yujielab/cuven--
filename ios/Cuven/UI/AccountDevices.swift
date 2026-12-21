import SwiftUI

// MARK: - 登录的设备（「我的」›「登录与安全」›「登录的设备」）
//
// 新后端（security.cuven.us）一台设备登录一次就是一条：这里列出来（哪台、怎么登录的、在哪儿、最近什么时候用过），
// 不认识的可以登出（那台设备下次联网就回到登录页）。新设备登录的提醒邮件里让用户来这里登出。
// 这台自己不能在这里登出（用页面底下的「退出登录」）。

struct DevicesSheet: View {
    @Environment(AccountStore.self) private var account
    @State private var devices: [SecurityAPI.Device] = []
    @State private var loaded = false
    @State private var status = ProfileStatus.empty
    @State private var removing: String?
    @State private var confirm: SecurityAPI.Device?
    /// 确认框标题里那台设备的名字：单独存一份，确认框收起时 confirm 清空，标题不会跟着跳成「未知设备」
    @State private var confirmName = ""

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
            }
        }
        .task { await load() }
        .confirmationDialog(L("要让「\(confirmName)」退出登录吗？"), isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { d in
            Button(L("退出登录"), role: .destructive) { Task { await remove(d) } }
            Button(L("取消"), role: .cancel) {}
        } message: { d in
            Text(L("它下次联网时会退出登录，回到登录页。"))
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
                    Text(d.name ?? L("未知设备"))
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
                    confirmName = d.name ?? L("未知设备")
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
                .accessibilityLabel(L("让 \(d.name ?? L("未知设备")) 退出登录"))
            }
        }
        .padding(.vertical, 12)
        // 长按（iPad 上右键）也能让它退出登录，和行尾那颗一样先确认；这台自己没有
        .contentShape(Rectangle())
        .contextMenu {
            if !d.current {
                Button(role: .destructive) {
                    confirmName = d.name ?? L("未知设备")
                    confirm = d
                } label: {
                    Label(L("退出登录"), systemImage: "rectangle.portrait.and.arrow.right")
                }
                .disabled(removing != nil)
            }
        }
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

    private func load() async {
        switch await SecurityAPI.devices() {
        case .success(let list):
            devices = list.sorted { a, b in a.current != b.current ? a.current : (a.lastSeenAt ?? 0) > (b.lastSeenAt ?? 0) }
            status = .empty
        case .failure(let f):
            status = .error(f.isNetwork ? L("未接入互联网。请检查网络连接后重试。") : L10n.t(f.message))
        }
        withAnimation(.easeInOut(duration: 0.25)) { loaded = true }
    }

    private func remove(_ d: SecurityAPI.Device) async {
        removing = d.id
        let r = await SecurityAPI.removeDevice(d.id)
        removing = nil
        switch r {
        case .success:
            withAnimation(.easeOut(duration: 0.25)) { devices.removeAll { $0.id == d.id } }
            status = .success(L("「\(d.name ?? L("未知设备"))」已退出登录"))
            Haptics.success()
        case .failure(let f):
            status = .error(f.isNetwork ? L("未接入互联网。请检查网络连接后重试。") : L10n.t(f.message))
            Haptics.error()
        }
    }
}
