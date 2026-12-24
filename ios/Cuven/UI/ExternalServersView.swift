import SwiftUI
import UIKit

// MARK: - Cuven Smart Library（「我的」›「观看」›「Cuven Smart Library」；2026-12-23 以前叫「我的服务器」，用户改的名字）
//
// 用户要求 2026-12-22「允许用户在设置中添加 webdav/emby/jellyfin/ 以扩展影片库」。
// · 名单页：加过的服务器一张卡，下面「添加服务器或文件夹」五行（WebDAV / Emby / Jellyfin / Plex / 文件夹），点哪行就填哪种的地址（Plex 是登录账户，见 PlexSignIn；文件夹是系统的选取器，见 FolderPicking）；
// · 单台的页：名称、收哪几个媒体库（WebDAV 是文件夹）、线路（同一台的几个地址）、登录信息、更新、移除；
// · 填地址、登录、挑媒体库在同一张弹层里换步（ExternalServerSheet），和更改电子邮件那张同一个样子；
// · 「我分享的」「朋友分享的」两张卡在 ExternalShareViews.swift。
// 里面的影片并进片库（ExternalStore）。这几页不写有多少部、多少个库（用户要求全局去掉影片计数），卡下面不放说明文字。
// 开着的时候「报告问题」不带截图：地址、用户名是用户自己的

extension ExternalKind {
    var symbol: String { self == .folder ? "folder" : isMediaServer ? "play.rectangle.on.rectangle" : "externaldrive.connected.to.line.below" }
}

private extension ExternalServer {
    /// 在哪儿：Plex 的主机名是一长串，写它指的 IP
    var place: String { kind == .plex ? PlexServer.host(base) : host }
}

/// 推进去的两页共用的外框：和「我的」同一种底，标题在导航栏里
private struct ServerSettingsFrame<Content: View>: View {
    let title: String
    let tint: Color
    @ViewBuilder var content: () -> Content
    @Environment(\.horizontalSizeClass) private var hsc
    @State private var navTop: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: hsc == .compact ? 44 : 52, content: content)
                // iPhone Duo 折起时顶上没有导航栏那一截：往下让一点（和「我的」的头部同一个算法）
                .padding(.top, 12 + max(0, 52 - navTop))
                .padding(.horizontal, hsc == .compact ? 16 : 24)
                .padding(.bottom, 56)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
        }
        .background { AccountBackdrop(tint: tint).ignoresSafeArea() }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { navTop = $0 }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ExternalPrivate())
    }
}

/// 这一页有用户自己的地址、用户名：开着时「报告问题」不截图
struct ExternalPrivate: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { FeedbackCenter.coverings += 1 }
            .onDisappear { FeedbackCenter.coverings -= 1 }
    }
}

struct ExternalServersView: View {
    let tint: Color
    @State private var sheet: ExternalServerSheet.Mode?
    /// 系统的选取器开着
    @State private var picking = false
    /// 刚加好的那一台：弹层收完直接推进它的页面
    @State private var added: String?
    @State private var opened: Route?
    @State private var isHere = false

    private var store: ExternalStore { .shared }

    var body: some View {
        ServerSettingsFrame(title: "Cuven Smart Library", tint: tint) {
            SmartLibraryIntro()
            if !store.servers.isEmpty {
                AccountCard {
                    ForEach(store.servers) { s in
                        if s.id != store.servers.first?.id { AccountDivider() }
                        NavigationLink {
                            ExternalServerView(id: s.id, tint: tint)
                                .duoHidesTabBar()
                                .dsSoftTopEdge()
                                .blurPopPage()
                        } label: {
                            ExternalServerRow(server: s)
                        }
                        .buttonStyle(AccountRowPress())
                    }
                }
            }
            AccountGroup(title: L("添加服务器或文件夹")) {
                ForEach(ExternalKind.allCases, id: \.self) { k in
                    if k != ExternalKind.allCases.first { AccountDivider() }
                    Button { if k == .folder { picking = true } else { sheet = .add(k) } } label: {
                        AccountRow(icon: k.symbol, title: k.title) {
                            Image(systemName: "plus")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(DSInk.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(AccountRowPress())
                    .accessibilityIdentifier("servers-add-\(k.rawValue)")
                }
            }
            .modifier(FolderPicking(isPresented: $picking) { sheet = .folder(PickedFolder($0)) })
            // 分享都存在 Cuven Max Cloud：挨着它的开关
            ExternalSharesCards()
            ExternalCloudCard(asks: sheet == nil && store.servers.contains { $0.kind.joinsCloud })
        }
        .animation(.easeOut(duration: 0.25), value: store.servers)
        .modifier(ExternalSharesRefresh())
        .sheet(item: $sheet, onDismiss: open) { mode in ServerSheet(mode: mode, added: { added = $0 }) }
        .navigationDestination(item: $opened) { r in RouteView(route: r).duoHidesTabBar().dsSoftTopEdge().blurPopPage() }
        .onAppear { isHere = true }
        .onDisappear { isHere = false }
    }

    private func open() {
        guard let id = added else { return }
        added = nil
        Task {
            // 数据单子还没问过的先问：推走以后这一页就不问了
            if store.server(id)?.kind.joinsCloud == true { await ExternalCloud.shared.offer() }
            guard isHere, sheet == nil, opened == nil, store.server(id) != nil else { return }
            opened = .server(id)
        }
    }
}

/// 这一页是什么（用户 2026-12-23 要求写给人看的那段话）：最上面一张卡，符号和下面几行的对齐
private struct SmartLibraryIntro: View {
    @ScaledMetric(relativeTo: .title3) private var iconSize: CGFloat = 21
    @ScaledMetric(relativeTo: .title3) private var iconColumn: CGFloat = AccountMetrics.iconColumn
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let big = typeSize.isAccessibilitySize
        let layout = big ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: AccountMetrics.gap))
        AccountCard {
            layout {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: iconSize, weight: .regular))
                    .foregroundStyle(.white)
                    .frame(width: big ? nil : iconColumn)
                    .accessibilityHidden(true)
                Text(L("Cuven Smart Library 是集成尖端技术的媒体库管理服务，允许你通过 Emby、Plex 或其它第三方服务器中读取影片剧集并接入 Cuven Max Cloud 以面对未来的扩展功能。"))
                    .font(.subheadline)
                    .lineSpacing(3)
                    .foregroundStyle(DSInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, AccountMetrics.inset)
            .padding(.vertical, 16)
        }
        .accessibilityIdentifier("servers-intro")
    }
}

/// 名单里的一行：名字，下面一行是哪种、在哪儿；正在读、连不上时换成那句
private struct ExternalServerRow: View {
    let server: ExternalServer

    var body: some View {
        AccountRow(icon: server.kind.symbol, title: server.name, subtitle: subtitle, subtitleLines: 1, subtitleTruncation: .middle) { AccountChevron() }
    }

    private var subtitle: String {
        let cloud = ExternalCloud.shared
        if cloud.isEntering(server.id) { return L("正在登录…") }
        switch ExternalStore.shared.status[server.id] ?? .idle {
        case .idle where cloud.refused.contains(server.id), .failed(.blocked), .failed(.challenged), .failed(.forbidden): return L("服务器拒绝了访问")
        case .idle where server.kind == .folder: return server.kind.title
        case .idle: return server.name == server.host ? server.kind.title : "\(server.kind.title) · \(server.place)"
        case .syncing: return L("正在更新…")
        case .failed(let e): return cloud.offline(server.id, e) ?? e.brief
        }
    }
}

// MARK: - 一台服务器

struct ExternalServerView: View {
    let id: String
    let tint: Color
    @Environment(\.dismiss) private var dismiss
    @State private var sheet: ExternalServerSheet.Mode?
    @State private var renaming = false
    @State private var name = ""
    @State private var confirming = false
    @State private var picking = false

    private var store: ExternalStore { .shared }

    var body: some View {
        // 移除的那一下它已经不在名单里了，这一页还在往回收
        let s = store.servers.first { $0.id == id }
        ServerSettingsFrame(title: s?.name ?? "", tint: tint) {
            if let s {
                AccountCard {
                    NavigationLink(value: Route.server(s.id)) {
                        AccountRow(icon: "rectangle.grid.2x2", title: L("浏览")) { AccountChevron() }
                    }
                    .buttonStyle(AccountRowPress())
                    .accessibilityIdentifier("server-browse")
                    AccountDivider()
                    Button { name = s.name; renaming = true } label: {
                        AccountRow(icon: "pencil", title: L("名称")) { AccountValue(s.name) }
                    }
                    .buttonStyle(AccountRowPress())
                    AccountDivider()
                    Button { sheet = .roots(s) } label: {
                        AccountRow(icon: s.kind.isMediaServer ? "square.stack" : "folder", title: s.kind.isMediaServer ? L("媒体库") : L("文件夹"),
                                   subtitle: s.roots.isEmpty ? L("全部") : s.roots.map(\.name).formatted(.list(type: .and, width: .narrow).locale(L10n.locale))) {
                            AccountChevron()
                        }
                    }
                    .buttonStyle(AccountRowPress())
                    AccountDivider()
                    if s.kind.isMediaServer {
                        linesRow(s)
                        AccountDivider()
                    }
                    if s.kind == .folder { pickRow } else { signInRow(s) }
                    AccountDivider()
                    updateRow(s)
                }
                AccountCard {
                    Button { confirming = true } label: {
                        AccountRow(icon: "minus.circle", title: s.kind == .folder ? L("移除文件夹") : L("移除服务器"), titleColor: ProfileInk.bad) { EmptyView() }
                    }
                    .buttonStyle(AccountRowPress())
                    .accessibilityIdentifier("server-remove")
                    .confirmationDialog(L("移除「\(s.name)」？"), isPresented: $confirming, titleVisibility: .visible) {
                        Button(L("移除"), role: .destructive) {
                            Haptics.success()
                            dismiss()
                            store.remove(id)
                        }
                        Button(L("取消"), role: .cancel) {}
                    } message: {
                        Text(s.kind == .folder ? L("它的影片会从片库中移除，文件夹里的文件不受影响。") : L("它的影片会从片库中移除，服务器上的文件不受影响。"))
                    }
                }
            }
        }
        .sheet(item: $sheet) { ServerSheet(mode: $0) }
        .modifier(FolderPicking(isPresented: $picking, id: id) { d in
            d.close()
            store.add(d.server, secret: d.secret)
            Haptics.success()
        })
        .alert(L("名称"), isPresented: $renaming) {
            TextField(L("名称"), text: $name)
            Button(L("取消"), role: .cancel) {}
            Button(L("保存")) { rename() }
        }
    }

    /// 同一台的几个地址：现在走的是哪一条
    private func linesRow(_ s: ExternalServer) -> some View {
        NavigationLink {
            ExternalLinesView(id: s.id)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
                .background { AccountBackdrop(tint: tint).ignoresSafeArea() }
                .modifier(ExternalPrivate())
                .duoHidesTabBar()
                .dsSoftTopEdge()
                .blurPopPage()
        } label: {
            AccountRow(icon: "point.3.connected.trianglepath.dotted", title: L("线路"), subtitle: s.routes.first { $0.base == s.base }?.title ?? s.place,
                       subtitleLines: 1, subtitleTruncation: .middle) { AccountChevron() }
        }
        .buttonStyle(AccountRowPress())
        .accessibilityIdentifier("server-lines")
    }

    private func signInRow(_ s: ExternalServer) -> some View {
        Button { sheet = .signIn(s) } label: {
            AccountRow(icon: "key", title: L("登录信息"), subtitle: s.username.isEmpty ? s.place : "\(s.username) · \(s.place)",
                       subtitleLines: 1, subtitleTruncation: .middle) { AccountChevron() }
        }
        .buttonStyle(AccountRowPress())
    }

    /// 换了硬盘、挪了地方：名字、看到哪儿了都留着
    private var pickRow: some View {
        Button { picking = true } label: {
            AccountRow(icon: "folder.badge.gearshape", title: L("重新选取文件夹")) { AccountChevron() }
        }
        .buttonStyle(AccountRowPress())
        .accessibilityIdentifier("server-folder")
    }

    private func updateRow(_ s: ExternalServer) -> some View {
        let status = store.status[s.id] ?? .idle
        var subtitle: String?
        // 登录以后别的请求回的 403 多半是防火墙拦了一下，不是账户的事
        if case .failed(let e) = status { subtitle = e == .forbidden || s.kind == .plex && e.needsSignIn ? e.brief : store.message(e, s.id) }
        return Button {
            Haptics.selection()
            // 口令的事重试也没用：直接去改
            if case .failed(let e) = status, e.needsSignIn { if s.kind == .folder { picking = true } else { sheet = .signIn(s) } } else { store.refresh(s.id) }
        } label: {
            AccountRow(icon: "arrow.clockwise", title: status == .syncing ? L("正在更新…") : L("更新"), subtitle: subtitle, subtitleLines: 3) {
                if status == .syncing { ProgressView().controlSize(.small) }
            }
        }
        .buttonStyle(AccountRowPress())
        .disabled(status == .syncing)
        .animation(.easeOut(duration: 0.2), value: status)
        .accessibilityIdentifier("server-update")
    }

    private func rename() {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, var s = store.servers.first(where: { $0.id == id }) else { return }
        s.name = String(n.prefix(60))
        store.update(s)
    }
}

// MARK: - 弹层：填地址、登录、挑媒体库

/// Plex 不填地址，去它自己的网页登录；别的都在 ExternalServerSheet
struct ServerSheet: View {
    let mode: ExternalServerSheet.Mode
    /// 新加好了一台（Plex 一次加几台的不说）
    var added: (String) -> Void = { _ in }

    var body: some View {
        switch mode {
        case .add(.plex): PlexSignInSheet(editing: nil, added: added)
        case .signIn(let s) where s.kind == .plex: PlexSignInSheet(editing: s, added: added)
        default: ExternalServerSheet(mode: mode, added: added)
        }
    }
}

struct ExternalServerSheet: View {
    enum Mode: Identifiable, Hashable {
        case add(ExternalKind)
        /// 刚在系统的选取器里选好的：没有地址、没有登录，直接到挑里面哪几个那一步
        case folder(PickedFolder)
        /// 换地址、换口令
        case signIn(ExternalServer)
        case roots(ExternalServer)

        var id: String {
            switch self {
            case .add(let k): return "add-\(k.rawValue)"
            case .folder: return "folder"
            case .signIn(let s): return "sign-\(s.id)"
            case .roots(let s): return "roots-\(s.id)"
            }
        }
    }

    /// 要人点头才能往下走的
    private enum Question: Equatable {
        case trust(String)
        case plain(ExternalConnect.Found)
    }

    private enum Step { case form, code, roots }
    private enum Field: Hashable { case address, username, password }

    let mode: Mode
    let added: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step: Step
    @State private var address: String
    @State private var username: String
    @State private var password = ""
    @State private var roots: [ExternalRoot]
    @State private var problem: ExternalError?
    @State private var question: Question?
    @State private var draft: ExternalConnect.Draft?
    @State private var work: Task<Void, Never>?
    @State private var done = false
    /// 密码留空，可是换了服务器或用户：存着的那个用不上
    @State private var missing = false
    /// 「从 Cuven Max Cloud 快速添加」（用户要求 2026-12-23）：别人接入过同一台的，影片列表、封面和标志直接拉来，不用挑媒体库
    @State private var quick = false
    /// 照这个地址问过云端：有没有这台。地址改了重问；nil 是还没问
    @State private var known: (address: String, has: Bool)?
    /// 照这个地址刚找到的那台：点「连接」时不用再找一遍
    @State private var spotted: (address: String, found: ExternalConnect.Found, at: Date)?
    /// App 被系统的提示挡住过几次（头一次连家里的服务器会问「本地网络」）
    @State private var interruptions = 0
    /// 「使用代码登录」（ServerCodeStep）：照这个地址问过，那边开没开；正在等批准的那个代码；这回连是为了要代码；要了没给
    @State private var coded: (address: String, offers: Bool)?
    @State private var pairing: ExternalPairing?
    @State private var pairs = false
    @State private var noCode = false
    @FocusState private var focus: Field?

    init(mode: Mode, added: @escaping (String) -> Void) {
        self.mode = mode
        self.added = added
        switch mode {
        case .folder(let p):
            _draft = State(initialValue: p.draft)
            (_step, _address, _username, _roots) = (State(initialValue: .roots), State(initialValue: ""), State(initialValue: ""), State(initialValue: p.draft.server.roots))
        case .add:
            (_step, _address, _username, _roots) = (State(initialValue: .form), State(initialValue: ""), State(initialValue: ""), State(initialValue: []))
        case .signIn(let s):
            // 服务器搬了家：新地址先填好，人看过再连
            var to = s.base
            if case .failed(.moved(let b))? = ExternalStore.shared.status[s.id] { to = b }
            (_step, _address, _username, _roots) = (State(initialValue: .form), State(initialValue: to), State(initialValue: s.username), State(initialValue: s.roots))
        case .roots(let s):
            (_step, _address, _username, _roots) = (State(initialValue: .roots), State(initialValue: s.base), State(initialValue: s.username), State(initialValue: s.roots))
        }
    }

    private var kind: ExternalKind {
        switch mode {
        case .add(let k): return k
        case .folder: return .folder
        case .signIn(let s), .roots(let s): return s.kind
        }
    }

    private var title: String {
        switch mode {
        case .add: return L("添加 \(kind.title)")
        case .folder: return L("添加文件夹")
        case .signIn: return L("登录信息")
        case .roots(let s): return s.kind.isMediaServer ? L("媒体库") : L("文件夹")
        }
    }

    private var saved: String { isNew ? L("已添加") : L("已保存") }

    private var status: ProfileStatus {
        if done { return .success(saved) }
        if noCode { return .error(L("无法使用代码登录。请使用密码登录。")) }
        // 密码留空、用着原来那个登录的：不说「密码不正确」
        if let problem { return .error(password.isEmpty ? ExternalStore.shared.message(problem, editing?.id ?? "") : problem.message) }
        if missing { return .error(L("请输入密码。")) }
        return .empty
    }

    /// 改的是哪一台
    private var editing: ExternalServer? { if case .signIn(let s) = mode { return ExternalStore.shared.server(s.id) ?? s } else { return nil } }

    /// 密码留空就用存着的
    private var keeps: Bool { editing.map { $0.kind.isMediaServer && ExternalStore.shared.keepsPassword($0.id) } ?? false }

    private var isNew: Bool {
        switch mode {
        case .add, .folder: return true
        default: return false
        }
    }

    private var ready: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty && (!kind.isMediaServer || !username.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        ProfileSheetFrame(title: title) {
            ZStack(alignment: .topLeading) {
                switch step {
                case .form: form.transition(stepTransition)
                case .code: codeStep.transition(stepTransition)
                case .roots: picker.transition(stepTransition)
                }
            }
        }
        .modifier(ExternalPrivate())
        .alert(question.map(asks) ?? "", isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }), presenting: question) { q in
            Button(L("取消"), role: .cancel) {}
            switch q {
            case .trust(let mark): Button(L("信任")) { if pairs { pair(trusting: mark) } else { connect(trusting: mark) } }
            case .plain(let found): Button(L("仍要连接")) { if pairs { pair(to: found) } else { connect(to: found) } }
            }
        } message: { q in
            switch q {
            case .trust: Text(L("它的证书不是由受信任的机构签发的。仅当这是你自己的服务器时才信任它。"))
            case .plain: Text(pairs ? L("你的登录信息会以明文发送，经过的网络都可能看到它。") : L("你的密码会以明文发送，经过的网络都可能看到它。"))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in interruptions += 1 }
        .task {
            guard step == .form else { return }
            try? await Task.sleep(nanoseconds: 350_000_000)
            // 只是来换地址的：不弹键盘
            if isNew { focus = .address } else if !keeps { focus = .password }
        }
        .onDisappear {
            work?.cancel()
            if !done { draft?.discard() }
        }
    }

    private func asks(_ q: Question) -> String {
        switch q {
        case .trust: return L("无法验证服务器的身份")
        case .plain: return L("此连接未加密")
        }
    }

    private var stepTransition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity)
    }

    private var stepAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .timingCurve(0.16, 1, 0.3, 1, duration: 0.45)
    }

    // MARK: 第一步：地址、用户名、密码

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("", text: $address, prompt: prompt(L("服务器地址")))
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .focused($focus, equals: .address)
                .onSubmit { focus = .username }
                .onChange(of: address) { _, a in typed(a) }
                .modifier(ProfileFieldStyle(focused: focus == .address, error: problem == .badAddress))
                .accessibilityLabel(L("服务器地址"))
                .accessibilityIdentifier("server-address")
            TextField("", text: $username, prompt: prompt(L("用户名")))
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .focused($focus, equals: .username)
                .onSubmit { focus = .password }
                .onChange(of: username) { _, _ in problem = nil; missing = false }
                .modifier(ProfileFieldStyle(focused: focus == .username, error: problem == .signIn))
                .accessibilityLabel(L("用户名"))
                .accessibilityIdentifier("server-username")
            SecureField("", text: $password, prompt: prompt(keeps ? L("密码（不改可留空）") : L("密码")))
                .textContentType(.password)
                .submitLabel(.go)
                .focused($focus, equals: .password)
                .onSubmit { connect() }
                .onChange(of: password) { _, _ in problem = nil; missing = false }
                .modifier(ProfileFieldStyle(focused: focus == .password, error: problem == .signIn || missing))
                .accessibilityLabel(L("密码"))
                .accessibilityIdentifier("server-password")
            if offersQuick { quickRow }
            ProfileStatusLine(status: status)
                .padding(.horizontal, 4)
            ProfilePrimaryButton(title: L("连接"), enabled: ready && !done, busy: work != nil) { connect() }
                .accessibilityIdentifier("server-connect")
            if offersCode {
                ProfileLinkButton(title: L("使用代码登录")) { pair() }
                    .accessibilityIdentifier("server-code-start")
                    .transition(.opacity)
            }
            if problem == .localNetworkDenied {
                ProfileLinkButton(title: L("打开设置")) {
                    if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
                }
            }
        }
        // 正在连的时候不让改；关掉弹层就是取消
        .disabled(work != nil)
        .animation(DSMotion.fade, value: offersQuick)
        .animation(DSMotion.fade, value: offersCode)
        // 地址填完（光标挪走了）才问，不拿填到一半的域名到处试。没接入云端的不问：地址不发出去
        .task(id: focus == .address ? nil : place) {
            guard let place, ExternalCloud.shared.pools, known?.address != place else { return }
            await look(place)
            if known?.has == true { quick = true }
        }
        .task(id: focus == .address ? nil : codePlace) { await askCode() }
    }

    // MARK: 使用代码登录

    /// 填着的地址。只有 Jellyfin 有这一样
    private var codePlace: String? {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return kind == .jellyfin && !a.isEmpty ? a : nil
    }

    private var offersCode: Bool { !done && coded.map { $0.address == codePlace && $0.offers } == true }

    /// 地址填完了（光标挪走了）问一句开没开。证书还没人认的问不到：先给着，点了再说
    private func askCode() async {
        guard let a = codePlace, coded?.address != a else { return }
        var trusted: String?
        if case .signIn(let s) = mode { trusted = s.trusted }
        var offers = false
        do {
            // 家里的服务器，头一次会在这儿弹「本地网络」的提示：人点完再问一次
            let found = try await patiently { try await ExternalConnect.find(kind, address: a, trusted: trusted, device: ExternalStore.device) }
            offers = await ExternalPairing.isOffered(found, device: ExternalStore.device)
        } catch {
            // 这会儿连不上的不记：下次光标离开地址再问
            guard case .untrusted = ExternalStore.plain(error) else { return }
            offers = true
        }
        guard !Task.isCancelled, codePlace == a else { return }
        coded = (a, offers)
    }

    @ViewBuilder private var codeStep: some View {
        if let pairing {
            ServerCodeStep(pairing: pairing, saved: done ? saved : nil, signedIn: { await connected($0) }) {
                self.pairing = nil
                withAnimation(stepAnimation) { step = .form }
            }
        }
    }

    /// 要一个代码。证书、没加密的那两问和 connect 一样
    private func pair(trusting mark: String? = nil, to known: ExternalConnect.Found? = nil) {
        guard work == nil, !done, let address = codePlace else { return }
        focus = nil
        problem = nil
        (missing, noCode, pairs) = (false, false, true)
        let device = ExternalStore.device, kind = kind
        var trusted = mark
        if trusted == nil, case .signIn(let s) = mode { trusted = s.trusted }
        work = Task { @MainActor in
            defer { work = nil }
            do {
                let found: ExternalConnect.Found
                if let known { found = known } else {
                    found = try await patiently { try await ExternalConnect.find(kind, address: address, trusted: trusted, device: device) }
                }
                if known == nil, found.exposed {
                    question = .plain(found)
                    return
                }
                guard await ExternalPairing.isOffered(found, device: device) else {
                    noCode = true
                    coded = (address, false)
                    Haptics.error()
                    return
                }
                let p = try await ExternalPairing.begin(found, device: device)
                guard !Task.isCancelled else { return p.close() }
                pairing = p
                withAnimation(stepAnimation) { step = .code }
            } catch {
                let e = ExternalStore.plain(error)
                guard !Task.isCancelled, e != .cancelled else { return }
                if case .untrusted(let print) = e, print != mark { question = .trust(print); return }
                problem = e
                Haptics.error()
            }
        }
    }

    // MARK: 从 Cuven Max Cloud 快速添加

    private var quickRow: some View {
        let title = L("从 Cuven Max Cloud 快速添加"), none = asked == false
        return AccountCard {
            AccountRow(icon: "icloud.and.arrow.down", title: title, subtitle: none ? L("还没有人接入过这台服务器") : nil) {
                Toggle(title, isOn: Binding(get: { quick }, set: { switchQuick($0) }))
                    .labelsHidden()
                    .tint(.green)
                    .disabled(none)
                    .accessibilityIdentifier("server-quick")
            }
        }
        .transition(.opacity)
    }

    /// 填着的地址，去掉空白。只有新加 Emby、Jellyfin、又是外网域名的才有
    private var place: String? {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return isNew && kind.isMediaServer && ExternalPool.isPublic(a) ? a : nil
    }

    /// 照现在的地址问过的：有没有
    private var asked: Bool? { known.flatMap { $0.address == place ? $0.has : nil } }

    /// 同意过新的说明的：云端有这台才出现。还没有的：填了地址就出现，打开时先看数据单子
    private var offersQuick: Bool {
        guard place != nil, ExternalCloud.shared.user != nil, !done else { return false }
        return ExternalCloud.shared.pools ? asked == true || asked == false && quickAsked : focus != .address
    }
    /// 是人打开了开关、才去问的：没有的话要说一声，不能悄悄不见了
    @State private var quickAsked = false

    private func switchQuick(_ on: Bool) {
        guard on else { return quick = false }
        guard let place else { return }
        quick = true
        guard asked == nil else { return }
        quickAsked = true
        Task {
            if !ExternalCloud.shared.pools { await ExternalCloud.shared.turnOn() }
            guard ExternalCloud.shared.pools else { quick = false; quickAsked = false; return }
            await look(place)
            quick = asked == true
        }
    }

    private func look(_ a: String) async {
        let found = try? await ExternalConnect.find(kind, address: a, trusted: nil, device: ExternalStore.device)
        guard !Task.isCancelled else { return }
        var has = false
        if let found {
            spotted = (a, found, Date())
            has = await ExternalPool.shared.has(found)
        }
        guard !Task.isCancelled, place == a else { return }
        known = (a, has)
    }

    private func prompt(_ s: String) -> Text { Text(s).foregroundStyle(DSInk.tertiary) }

    /// 整条贴进来的地址里夹着「用户名:密码@」：拆到下面两格里
    private func typed(_ a: String) {
        // 刚替人填上的新地址：那句话先留着
        if case .moved(let to)? = problem, to == a { return }
        problem = nil
        missing = false
        noCode = false
        guard a.contains("@"), let c = ExternalAddress.credentials(a) else { return }
        if username.isEmpty { username = c.username }
        if password.isEmpty { password = c.password }
    }

    // MARK: 第二步：收哪几个

    private var picker: some View {
        VStack(alignment: .leading, spacing: 16) {
            ExternalRootsPicker(drills: !kind.isMediaServer, roots: $roots) { folder in
                if let draft { return try await draft.roots(in: folder) }
                guard case .roots(let s) = mode else { return [] }
                return try await ExternalStore.shared.roots(s, in: folder)
            }
            ProfileStatusLine(status: status)
                .padding(.horizontal, 4)
            ProfilePrimaryButton(title: isNew ? L("添加") : L("完成"), enabled: !done) { picked() }
                .accessibilityIdentifier("server-roots-done")
        }
    }

    private func picked() {
        if var d = draft {
            d.server.roots = roots
            finish(d)
        } else if case .roots(var s) = mode {
            s.roots = roots
            ExternalStore.shared.update(s)
            Haptics.success()
            dismiss()
        }
    }

    // MARK: 连接

    /// trusting：用户刚点了信任的那张证书；to：问过「没加密」、找到的那台
    private func connect(trusting mark: String? = nil, to known: ExternalConnect.Found? = nil) {
        guard work == nil, !done, ready else { return }
        focus = nil
        problem = nil
        (missing, noCode, pairs) = (false, false, false)
        let old = editing, keeps = keeps
        let device = ExternalStore.device, kind = kind, address = address, username = username, password = password
        // 刚问过云端时找到的，只用一次：连不上的话，再点就重新找
        let seen: ExternalConnect.Found? = spotted.flatMap { mark == nil && $0.address == place && Date().timeIntervalSince($0.at) < 300 ? $0.found : nil }
        spotted = nil
        var trusted = mark
        if trusted == nil, case .signIn(let s) = mode { trusted = s.trusted }
        work = Task { @MainActor in
            defer { work = nil }
            do {
                let found: ExternalConnect.Found
                if let known { found = known } else if let seen { found = seen } else {
                    found = try await patiently { try await ExternalConnect.find(kind, address: address, trusted: trusted, device: device) }
                }
                if known == nil, found.exposed, !password.isEmpty || keeps {
                    question = .plain(found)
                    return
                }
                let drafted = try await patiently { try await ExternalStore.shared.signIn(found, username: username, password: password, editing: old) }
                guard let d = drafted else {
                    missing = true
                    focus = .password
                    Haptics.error()
                    return
                }
                guard !Task.isCancelled else { return d.discard() }
                await connected(d)
            } catch {
                let e = ExternalStore.plain(error)
                guard !Task.isCancelled, e != .cancelled else { return }
                if case .untrusted(let print) = e, print != mark { question = .trust(print); return }
                problem = e
                if case .moved(let to) = e { self.address = to }
                Haptics.error()
            }
        }
    }

    /// 头一次连家里的服务器，系统会问「要不要允许访问本地网络」：人还没点，请求已经失败了。等那个提示收起来再试一次
    private func patiently<T>(_ body: () async throws -> T) async throws -> T {
        var turns = 0
        while true {
            let before = interruptions
            do { return try await body() } catch let e as ExternalError where (e == .localNetworkDenied || e == .unreachable) && turns < 2 {
                turns += 1
                // 提示要过一会儿才弹出来
                try await Task.sleep(nanoseconds: 800_000_000)
                guard interruptions != before || UIApplication.shared.applicationState != .active || (e == .localNetworkDenied && turns == 1) else { throw e }
                while UIApplication.shared.applicationState != .active { try await Task.sleep(nanoseconds: 300_000_000) }
            }
        }
    }

    private func connected(_ d: ExternalConnect.Draft) async {
        var d = d
        if case .signIn(let old) = mode {
            // 改的是同一台：名字、挑过的库都留着。WebDAV 的编号是拿地址算的，换了地址也还用原来的：看到哪儿了才对得上
            if old.kind == .webdav, d.server.kind == .webdav { d.server.id = old.id }
            if d.server.id == old.id {
                d.server.name = old.name
                d.server.roots = old.roots
            } else {
                ExternalStore.shared.remove(old.id)
            }
            return finish(d)
        }
        // 云端有现成的：媒体库、影片列表、封面和标志都拉来了，不用挑。没拉成就照旧
        if quick, asked == true, await ExternalPool.shared.pull(d) != nil {
            guard !Task.isCancelled else { return d.discard() }
            return finish(d)
        }
        // 只有一个库的不用挑
        if d.server.kind.isMediaServer, let all = try? await d.roots(), all.count <= 1 { return finish(d) }
        guard !Task.isCancelled else { return d.discard() }
        draft = d
        withAnimation(stepAnimation) { step = .roots }
    }

    private func finish(_ d: ExternalConnect.Draft) {
        done = true
        draft = nil
        d.close()
        ExternalStore.shared.add(d.server, secret: d.secret)
        if isNew { added(d.server.id) }
        Haptics.success()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            dismiss()
            ServerNotice.check(d.server.id, added: true)
        }
    }
}

// MARK: - 挑媒体库、文件夹

/// 一个都没挑 = 全部（以后新加的也算）。WebDAV 的能一层层往里翻：点名字是挑，点右边的「›」是进去
private struct ExternalRootsPicker: View {
    let drills: Bool
    @Binding var roots: [ExternalRoot]
    let load: (String?) async throws -> [ExternalRoot]

    /// 从最上面一层走到这里经过的文件夹
    @State private var trail: [ExternalRoot] = []
    @State private var pages: [String: [ExternalRoot]] = [:]
    @State private var problem: ExternalError?
    @State private var attempt = 0

    private struct Place: Equatable { var id: String; var attempt: Int }
    private var here: String { trail.last?.id ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let now = trail.last {
                HStack(spacing: 12) {
                    Button { withAnimation(.easeOut(duration: 0.2)) { _ = trail.popLast() } } label: {
                        Image(systemName: "chevron.backward")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(DSInk.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("返回"))
                    Text(now.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                }
                .padding(.leading, -10)
            }
            AccountCard {
                if trail.isEmpty {
                    row(name: L("全部"), picked: roots.isEmpty) { roots = [] }
                }
                if let list = pages[here] {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { r in
                            if !trail.isEmpty || !list.isEmpty, r.id != list.first?.id || trail.isEmpty { AccountDivider() }
                            row(name: r.name, picked: isPicked(r), open: drills ? { withAnimation(.easeOut(duration: 0.2)) { trail.append(r) } } : nil) { toggle(r) }
                        }
                    }
                    if list.isEmpty, !trail.isEmpty { note(L("没有其他文件夹")) }
                } else if let problem {
                    if trail.isEmpty { AccountDivider() }
                    note(problem.message)
                } else {
                    placeholder
                }
            }
            if problem != nil, pages[here] == nil {
                ProfileLinkButton(title: L("重试")) { attempt += 1 }
            }
        }
        .task(id: Place(id: here, attempt: attempt)) { await fetch() }
    }

    private func fetch() async {
        problem = nil
        guard pages[here] == nil else { return }
        let id = trail.last?.id
        do {
            let list = try await load(id)
            pages[id ?? ""] = list
        } catch {
            let e = ExternalStore.plain(error)
            if !Task.isCancelled, e != .cancelled { problem = e }
        }
    }

    // MARK: 挑

    /// folder 在不在挑过的某个文件夹里面
    private func covering(_ r: ExternalRoot) -> ExternalRoot? {
        drills ? roots.first { r.id.hasPrefix($0.id == "/" ? "/" : $0.id + "/") } : nil
    }

    private func isPicked(_ r: ExternalRoot) -> Bool { roots.contains { $0.id == r.id } || covering(r) != nil }

    private func toggle(_ r: ExternalRoot) {
        if let i = roots.firstIndex(where: { $0.id == r.id }) { roots.remove(at: i); return }
        // 上面一层已经挑了：换成只要这一个；挑了上面一层，里面挑过的就不用再记
        if let up = covering(r) { roots.removeAll { $0.id == up.id } }
        if drills { roots.removeAll { $0.id.hasPrefix(r.id + "/") } }
        roots.append(r)
    }

    // MARK: 行

    private func row(name: String, picked: Bool, open: (() -> Void)? = nil, pick: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button {
                Haptics.selection()
                pick()
            } label: {
                HStack(spacing: AccountMetrics.gap) {
                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(picked ? Color.white : DSInk.tertiary)
                        .frame(width: AccountMetrics.iconColumn)
                        .contentTransition(.symbolEffect(.replace))
                        .accessibilityHidden(true)
                    Text(name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                }
                .padding(.leading, AccountMetrics.inset)
                .padding(.vertical, 10)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(AccountRowPress())
            .accessibilityAddTraits(picked ? .isSelected : [])
            if let open {
                Button(action: open) {
                    AccountChevron()
                        .frame(width: 56)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AccountRowPress())
                .accessibilityLabel(L("打开「\(name)」"))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(DSInk.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, AccountMetrics.inset)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var placeholder: some View {
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { i in
                if i > 0 || trail.isEmpty { AccountDivider() }
                row(name: ["Movies", "TV Shows", "Documentary"][i], picked: false) {}
            }
        }
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("正在载入"))
    }
}
