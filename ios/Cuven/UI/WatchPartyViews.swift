import SwiftUI
import UIKit

// MARK: - 与好友一起看：界面（同步引擎在 Core/WatchParty.swift）
//
// · 等候室（WatchLobby）：从最上面那一层弹出的表单。详情页长按「播放」、邀请链接（cuven://watch/房间码）、账户页「加入一起看」都走这里。
//   发起：建房 → 房间码 + 「邀请好友」（系统分享：链接 + 房间码）→ 谁进来了 → 「开始播放」（自己看过一部分：「从 12:34 继续」/「从头开始」）。
//   被邀请：先看是什么房间（海报、谁邀请的、谁已经在）→「加入」→ 房间已经开始就直接进播放器跟上，没开始就在这里等。
//   在房间里时不能下滑关掉（免得一滑就悄悄离开了）：左上「离开」/「结束」。
// · 播放器上那一层（WatchOverlay）：单独一个透明窗口，只有胶囊和面板接手势，别的地方点下去还是播放器的。
//   顶上正中一颗胶囊（头像叠在一起、人数、聊天未读），一会儿没动静就变淡；下面是「某某暂停了」这类提示条、「等待 某某…」。
//   点胶囊打开面板（横着在右边，竖着在下半屏）：房间码和邀请、谁在、聊天、离开 / 结束。画中画时不显示。

// MARK: 邀请链接

enum WatchLink {
    /// cuven://watch/123456，或者落地页 https://watch.cuven.us/w/123456 → 房间码
    static func code(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        var raw: String?
        if url.scheme == DeepLink.scheme, url.host == "watch" {
            raw = parts.first
        } else if url.host == WatchParty.base.host, parts.count >= 2, parts[0] == "w" {
            raw = parts[1]
        }
        guard let raw, raw.count == 6, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return raw
    }
}

// MARK: 等候室

@MainActor
enum WatchLobby {
    private static weak var controller: UIViewController?

    static var isShowing: Bool { controller?.presentingViewController != nil }

    /// invite：被邀请的房间码（先看是什么房间再加入）；entry：输入房间码
    static func present(invite: String? = nil, entry: Bool = false, attempt: Int = 0) {
        if let c = controller, c.presentingViewController != nil, !c.isBeingDismissed { return }
        // 冷启动从邀请链接进来：窗口还没好，等一下再弹
        guard let top = UIApplication.topViewController(), top.viewIfLoaded?.window != nil, !top.isBeingDismissed else {
            guard attempt < 15 else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                present(invite: invite, entry: entry, attempt: attempt + 1)
            }
            return
        }
        let host = UIHostingController(rootView: WatchLobbyView(inviteCode: invite, entry: entry))
        host.modalPresentationStyle = .formSheet
        host.overrideUserInterfaceStyle = .dark
        host.isModalInPresentation = WatchParty.shared.inRoom
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.preferredCornerRadius = 28
        }
        controller = host
        top.present(host, animated: true)
    }

    static func dismiss(then: (() -> Void)? = nil) {
        guard let c = controller, c.presentingViewController != nil else {
            controller = nil
            then?()
            return
        }
        controller = nil
        c.dismiss(animated: true) { then?() }
    }

    /// 在房间里：不能下滑关掉
    static func lock(_ on: Bool) {
        controller?.isModalInPresentation = on
    }
}

struct WatchLobbyView: View {
    let inviteCode: String?
    let entry: Bool

    @State private var code = ""
    @State private var info: WatchParty.RoomInfo?
    @State private var infoError: String?
    @State private var loadingInfo = false
    @State private var confirmEnd = false
    @FocusState private var codeFocused: Bool

    private var party: WatchParty { WatchParty.shared }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("与好友一起看")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { closeButton }
                }
        }
        .task {
            if let inviteCode { await load(inviteCode) }
        }
        .onChange(of: party.inRoom) { _, v in WatchLobby.lock(v) }
        .confirmationDialog("结束这次一起看？", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("结束一起看", role: .destructive) {
                party.endForAll()
                WatchLobby.dismiss()
            }
            Button("只有我离开") {
                party.leave()
                WatchLobby.dismiss()
            }
        } message: {
            Text("已经加入的人会留在房间里，你结束后他们也会退出。")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch party.phase {
        case .joining:
            progress(party.code == nil ? "正在创建房间…" : "正在加入…")
        case .lobby:
            lobby
        case .watching:
            progress("正在打开…")
        case .idle:
            if let e = party.lastError {
                failure(e)
            } else if let info {
                invite(info)
            } else if loadingInfo {
                progress("正在查找房间…")
            } else if let infoError {
                failure(infoError)
            } else {
                codeEntry
            }
        }
    }

    // MARK: 左上角

    @ViewBuilder
    private var closeButton: some View {
        switch party.phase {
        case .lobby:
            if party.isHost {
                Button("结束") {
                    if party.members.count > 1 {
                        confirmEnd = true
                    } else {
                        party.endForAll()
                        WatchLobby.dismiss()
                    }
                }
            } else {
                Button("离开") {
                    party.leave()
                    WatchLobby.dismiss()
                }
            }
        case .joining:
            Button("取消") {
                party.leave()
                WatchLobby.dismiss()
            }
        default:
            Button("取消") { WatchLobby.dismiss() }
        }
    }

    // MARK: 状态

    private func progress(_ text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func failure(_ text: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "person.2.slash")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.body)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("好") {
                if entry && infoError != nil {
                    // 输入的房间码不对：回到输入
                    infoError = nil
                    code = ""
                    codeFocused = true
                } else {
                    WatchLobby.dismiss()
                }
            }
            .buttonStyle(.dsSecondary)
        }
        .padding(32)
        .frame(maxWidth: 420)
    }

    // MARK: 输入房间码

    private var codeEntry: some View {
        VStack(spacing: 20) {
            if !WatchInboxStore.shared.invites.isEmpty {
                receivedInvites
            }
            Spacer(minLength: 24)
            Image(systemName: "person.2.fill")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("输入好友发来的 6 位房间码")
                .font(.headline)
            TextField("", text: $code, prompt: Text("000000").foregroundStyle(.white.opacity(0.18)))
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .kerning(6)
                .multilineTextAlignment(.center)
                .keyboardType(.numberPad)
                .focused($codeFocused)
                .frame(maxWidth: 280)
                .padding(.vertical, 10)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityLabel("房间码")
                .onChange(of: code) { _, v in
                    let digits = String(v.filter { $0.isASCII && $0.isNumber }.prefix(6))
                    if digits != v { code = digits; return }
                    if digits.count == 6 {
                        codeFocused = false
                        Task { await load(digits) }
                    }
                }
            Text("要发起一起看，在影片详情页按住「播放」。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(.horizontal, 24)
        .onAppear { codeFocused = true }
    }

    /// 收到的邀请（往上推掉的、App 关着时收到的都在这里）：点「加入」直接进
    private var receivedInvites: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收到的邀请")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(WatchInboxStore.shared.invites) { inv in
                HStack(spacing: 12) {
                    WatchAvatar(image: inv.fromAvatar, size: 38)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(inv.fromName) 邀请你一起看")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("《\(inv.title)》")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button { WatchInboxStore.shared.accept(inv) } label: {
                        Text("加入")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 34)
                            .background(Color.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 480, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.top, 12)
    }

    private func load(_ c: String) async {
        loadingInfo = true
        infoError = nil
        let r = await party.info(code: c)
        loadingInfo = false
        switch r {
        case .success(let i): info = i
        case .failure(let e): infoError = e.errorDescription
        }
    }

    // MARK: 被邀请：先看是什么房间

    private func invite(_ info: WatchParty.RoomInfo) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                WatchPoster(url: info.media.poster, width: 150)
                    .padding(.top, 12)
                Text("\(info.hostName) 邀请你一起看")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(info.media.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                if let s = info.media.subtitle, !s.isEmpty {
                    Text(s)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !info.members.isEmpty {
                    Text("\(Self.names(info.members)) 已经在房间里")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Text(info.started ? "大家已经开始看了。加入后会跳到同一个位置。" : "加入后在这里等大家，一起开始。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                guard let model = party.model else { return }
                party.join(code: info.code, model: model)
            } label: {
                Text("加入")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.dsPlay)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .frame(maxWidth: 480)
        }
    }

    // MARK: 等候室

    private var lobby: some View {
        ScrollView {
            VStack(spacing: 24) {
                if let m = party.media {
                    HStack(spacing: 16) {
                        WatchPoster(url: m.poster, width: 76)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(m.title)
                                .font(.title3.bold())
                                .lineLimit(2)
                            if let s = m.subtitle, !s.isEmpty {
                                Text(s)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                inviteSection
                memberList
                codeCard
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) { startButtons }
    }

    /// @ 邀请（用户要求：输对方的用户名或电子邮件）：对方开着 Cuven 马上弹出，另外收到一封邮件
    private var inviteSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("邀请好友")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            WatchInviteField(look: .onGlass, send: { await party.invite($0) }, autoFocus: false)
                .glassEffect(.regular.interactive(), in: Capsule())
            Text("输入对方的用户名或电子邮件。对方开着 Cuven 会马上收到，同时会收到一封邮件。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 没有用户名、不在 Cuven 里的朋友：发邀请链接（房间码也写着，可以念给对方）
    private var codeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("也可以发邀请链接")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("房间码")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(party.displayCode)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .textSelection(.enabled)
                        .accessibilityLabel(Text(spokenCode))
                }
                Spacer(minLength: 0)
                if let url = party.inviteURL {
                    ShareLink(item: url, subject: Text("一起看《\(party.media?.title ?? "")》"), message: Text(inviteMessage)) {
                        Label("发送链接", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glassEffect(.regular.interactive(), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("链接 2 小时内有效，最多 8 人，对方也需要登录 Cuven。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    /// 旁白一位一位念房间码
    private var spokenCode: String {
        "房间码 " + (party.code ?? "").map { String($0) }.joined(separator: " ")
    }

    private var inviteMessage: String {
        "来 Cuven 和我一起看《\(party.media?.title ?? "")》。点链接加入，或者在 Cuven 里输入房间码 \(party.displayCode)。"
    }

    private var memberList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("已加入 · \(party.members.count)")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(party.members) { m in
                HStack(spacing: 12) {
                    WatchAvatar(image: m.avatar, size: 38)
                    Text(party.displayName(m))
                        .font(.body)
                        .lineLimit(1)
                    if m.uid == party.hostID {
                        Text("发起人")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if m.id == party.meID {
                        Text("你")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if m.away {
                        Text("网络断了")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .opacity(m.away ? 0.5 : 1)
                .accessibilityElement(children: .combine)
            }
            ForEach(party.invited) { inv in
                HStack(spacing: 12) {
                    WatchAvatar(image: nil, size: 38)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(inv.name)
                            .font(.body)
                            .lineLimit(1)
                        if let u = inv.username {
                            Text("@" + u)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("等待加入")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .opacity(0.7)
                .accessibilityElement(children: .combine)
            }
            if party.members.count < 2 && party.invited.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("等好友加入…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy, value: party.members.map(\.id))
        .animation(.snappy, value: party.invited.map(\.id))
    }

    private var startButtons: some View {
        let resume = party.media.flatMap { m in party.model?.playback.resumePosition(m.path) }
        return VStack(spacing: 10) {
            if party.started || party.state.playing {
                Button { party.start(from: 0) } label: {
                    Label("跟上大家", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.dsPlay)
            } else if let r = resume, r > 30 {
                Button { party.start(from: r) } label: {
                    Label("从 \(WatchParty.clock(r)) 继续", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.dsPlay)
                Button { party.start(from: 0) } label: {
                    Text("从头开始").frame(maxWidth: .infinity)
                }
                .buttonStyle(.dsSecondary)
            } else {
                Button { party.start(from: 0) } label: {
                    Label("开始播放", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.dsPlay)
            }
            Text(party.isHost ? "开始以后大家会一起准备，都好了再同时开始。" : "谁都可以开始；开始以后大家一起准备，都好了再同时开始。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    static func names(_ list: [String]) -> String {
        list.count <= 3 ? list.joined(separator: "、") : list.prefix(3).joined(separator: "、") + " 等 \(list.count) 人"
    }
}

// MARK: 小零件

/// 海报（片名的海报；没有就是一块深色）
struct WatchPoster: View {
    let url: String?
    let width: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: width * 0.08, style: .continuous)
            .fill(.white.opacity(0.08))
            .frame(width: width, height: width * 1.5)
            .overlay {
                if let s = url, let u = URL(string: s) {
                    AsyncImage(url: u) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Color.clear
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: width * 0.08, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// 房间里的人的头像（服务器给的小图；没有就是一个人形）
struct WatchAvatar: View {
    let image: UIImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.16)
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.48))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// 几个头像叠在一起（胶囊里）
struct WatchAvatarStack: View {
    let members: [WatchParty.Member]
    let size: CGFloat

    var body: some View {
        HStack(spacing: -size * 0.34) {
            ForEach(members.prefix(3)) { m in
                WatchAvatar(image: m.avatar, size: size)
                    .overlay(Circle().stroke(.black.opacity(0.55), lineWidth: 1.5))
                    .opacity(m.away ? 0.45 : 1)
            }
        }
    }
}

// MARK: 播放器上那一层

/// 只有登记过的几块（胶囊、面板）接手势；弹出的分享 / 确认框开着时整层都接
final class WatchOverlayWindow: UIWindow {
    var hitRects: () -> [CGRect] = { [] }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if rootViewController?.presentedViewController != nil { return super.hitTest(point, with: event) }
        guard hitRects().contains(where: { $0.insetBy(dx: -6, dy: -6).contains(point) }) else { return nil }
        return super.hitTest(point, with: event)
    }
}

@MainActor
final class WatchOverlay {
    static let shared = WatchOverlay()
    private var window: WatchOverlayWindow?
    private weak var previousKey: UIWindow?
    private var rects: [String: CGRect] = [:]

    func setHit(_ key: String, _ rect: CGRect?) {
        rects[key] = rect
    }

    func update() {
        let party = WatchParty.shared
        if party.overlayVisible || party.notice != nil { show() } else { hide() }
        guard let window else { return }
        // 打开面板（要打字）：这一层当键盘窗口；关上还给底下的播放器
        if party.panelOpen && party.overlayVisible {
            if !window.isKeyWindow {
                previousKey = window.windowScene?.windows.first { $0.isKeyWindow && $0 !== window }
                window.makeKey()
            }
        } else if window.isKeyWindow {
            restoreKey()
        }
    }

    private func show() {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let w = WatchOverlayWindow(windowScene: scene)
        // 在播放器（主窗口）上面、加载画面（.alert + 1）下面
        w.windowLevel = .normal + 1
        w.backgroundColor = .clear
        w.overrideUserInterfaceStyle = .dark
        w.hitRects = { [weak self] in self.map { Array($0.rects.values) } ?? [] }
        // 方向和底下的播放器一样（VideoOrientation.swift）
        let host = VideoHostingController(rootView: WatchOverlayView())
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }

    private func hide() {
        guard let w = window else { return }
        if w.isKeyWindow { restoreKey() }
        w.isHidden = true
        window = nil
        rects = [:]
    }

    private func restoreKey() {
        let main = previousKey ?? window?.windowScene?.windows.first { $0 !== window && $0.windowLevel == .normal }
        main?.makeKey()
        previousKey = nil
    }
}

struct WatchOverlayView: View {
    private var party: WatchParty { WatchParty.shared }
    @State private var dimmed = false
    @State private var dimTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 560
            ZStack(alignment: .top) {
                Color.clear
                    .allowsHitTesting(false)
                if party.overlayVisible {
                    VStack(spacing: 8) {
                        capsule
                        if let wait = party.waitingText {
                            pill {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text(wait)
                            }
                        }
                        ForEach(party.toasts) { t in
                            pill {
                                if let m = party.member(t.memberID) { WatchAvatar(image: m.avatar, size: 22) }
                                Text(t.text)
                                    .lineLimit(2)
                            }
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity)
                }
                if let n = party.notice {
                    pill {
                        Image(systemName: "person.2.slash")
                        Text(n)
                            .lineLimit(2)
                    }
                    .padding(.top, 6)
                    .transition(.opacity)
                }
                if party.panelOpen && party.overlayVisible {
                    WatchPanel(narrow: narrow, maxHeight: geo.size.height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: narrow ? .bottom : .trailing)
                        .transition(.move(edge: narrow ? .bottom : .trailing))
                }
            }
            .animation(reduceMotion ? Animation.easeInOut(duration: 0.2) : Animation.snappy(duration: 0.32), value: party.toasts)
            .animation(reduceMotion ? Animation.easeInOut(duration: 0.2) : Animation.snappy(duration: 0.36), value: party.panelOpen)
            .animation(Animation.easeInOut(duration: 0.25), value: party.notice)
        }
        .onChange(of: activity) { _, _ in wake() }
        .onAppear { wake() }
    }

    /// 有动静（提示、有人进出、新消息、等人、重连）：胶囊亮起来，5 秒没动静再变淡
    private var activity: String {
        "\(party.toasts.count)|\(party.members.count)|\(party.unread)|\(party.waitingName ?? "")|\(party.reconnecting)|\(party.panelOpen)"
    }

    private func wake() {
        withAnimation(.easeOut(duration: 0.2)) { dimmed = false }
        dimTask?.cancel()
        dimTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, !party.panelOpen, party.waitingName == nil, !party.reconnecting else { return }
            withAnimation(.easeInOut(duration: 0.6)) { dimmed = true }
        }
    }

    private var capsule: some View {
        Button {
            Haptics.selection()
            party.panelOpen.toggle()
        } label: {
            HStack(spacing: 8) {
                WatchAvatarStack(members: party.members, size: 24)
                if party.reconnecting {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text("正在重新连接")
                } else {
                    Text("一起看 · \(party.members.count)")
                        .monospacedDigit()
                }
                if party.unread > 0 {
                    Text("\(min(party.unread, 99))")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.red, in: Capsule())
                } else {
                    Image(systemName: "bubble.left.fill")
                        .font(.caption)
                }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular.interactive(), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.42 : 1)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WatchOverlay.shared.setHit("capsule", $0) }
        .onDisappear { WatchOverlay.shared.setHit("capsule", nil) }
        .accessibilityLabel(Text(capsuleLabel))
        .accessibilityHint(Text(party.panelOpen ? "关闭一起看面板" : "打开一起看面板：成员、聊天、邀请"))
    }

    private var capsuleLabel: String {
        if party.reconnecting { return "一起看，正在重新连接" }
        var s = "一起看，\(party.members.count) 人"
        if party.unread > 0 { s += "，\(party.unread) 条新消息" }
        return s
    }

    private func pill<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 8) { content() }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: 380)
            .glassEffect(.regular, in: Capsule())
            .allowsHitTesting(false)
    }
}

/// 点胶囊打开的面板：房间码和邀请、谁在、聊天、离开 / 结束
struct WatchPanel: View {
    let narrow: Bool
    let maxHeight: CGFloat
    @State private var text = ""
    @State private var confirmEnd = false
    @FocusState private var typing: Bool

    private var party: WatchParty { WatchParty.shared }

    var body: some View {
        VStack(spacing: 0) {
            header
            WatchInviteField(look: .onGlass, send: { await party.invite($0) }, autoFocus: false)
                .glassEffect(.regular.interactive(), in: Capsule())
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            members
            Divider().opacity(0.4)
            chat
            input
        }
        .frame(width: narrow ? nil : 350)
        .frame(maxHeight: narrow ? maxHeight * 0.62 : .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.5))
        .padding(narrow ? 8 : 12)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WatchOverlay.shared.setHit("panel", $0) }
        .onDisappear { WatchOverlay.shared.setHit("panel", nil) }
        .confirmationDialog("结束这次一起看？", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("结束一起看", role: .destructive) {
                party.endForAll()
                party.showNotice("一起看已结束，你可以接着自己看。")
            }
            Button("只有我离开") { leave() }
        } message: {
            Text("结束后其他人会接着自己看。")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("一起看")
                    .font(.headline)
                Text("房间码 \(party.displayCode)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let url = party.inviteURL {
                ShareLink(item: url, message: Text("来 Cuven 和我一起看《\(party.media?.title ?? "")》。房间码 \(party.displayCode)")) {
                    Image(systemName: "person.badge.plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .glassEffect(.regular.interactive(), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("邀请好友")
            }
            Menu {
                Button(role: .destructive) {
                    if party.isHost { confirmEnd = true } else { leave() }
                } label: {
                    Label(party.isHost ? "结束一起看…" : "离开一起看", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .accessibilityLabel("更多")
            Button {
                typing = false
                party.panelOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var members: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(party.members) { m in
                    VStack(spacing: 4) {
                        WatchAvatar(image: m.avatar, size: 40)
                            .overlay(alignment: .bottomTrailing) {
                                if m.buffering {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(.white)
                                        .padding(2)
                                        .background(.black.opacity(0.6), in: Circle())
                                }
                            }
                        Text(m.id == party.meID ? "你" : party.displayName(m))
                            .font(.caption2)
                            .lineLimit(1)
                            .frame(maxWidth: 56)
                    }
                    .opacity(m.away ? 0.45 : 1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(memberLabel(m))
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    private func memberLabel(_ m: WatchParty.Member) -> String {
        var s = m.id == party.meID ? "你" : party.displayName(m)
        if m.uid == party.hostID { s += "，发起人" }
        if m.away { s += "，网络断了" } else if m.buffering { s += "，正在缓冲" }
        return s
    }

    private var chat: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if party.messages.isEmpty {
                        Text("还没有消息。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    }
                    ForEach(party.messages) { m in
                        WatchChatBubble(message: m, mine: m.fromID == party.meID, avatar: party.member(m.fromID)?.avatar)
                            .id(m.id)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: party.messages.last?.id) { _, id in
                guard let id else { return }
                withAnimation(.snappy) { proxy.scrollTo(id, anchor: .bottom) }
            }
            .onAppear {
                if let id = party.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }

    private var input: some View {
        HStack(spacing: 8) {
            TextField("发消息", text: $text)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.white.opacity(0.08), in: Capsule())
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.black, .white)
            }
            .buttonStyle(.plain)
            .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || !party.connected)
            .opacity(text.trimmingCharacters(in: .whitespaces).isEmpty || !party.connected ? 0.4 : 1)
            .accessibilityLabel("发送")
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func send() {
        party.send(chat: text)
        text = ""
        typing = true
    }

    private func leave() {
        typing = false
        party.leave()
        party.showNotice("你已离开一起看，可以接着自己看。")
    }
}

struct WatchChatBubble: View {
    let message: WatchParty.Message
    let mine: Bool
    let avatar: UIImage?

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if mine {
                Spacer(minLength: 36)
            } else {
                WatchAvatar(image: avatar, size: 26)
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if !mine {
                    Text(message.fromName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(message.text)
                    .font(.subheadline)
                    .foregroundStyle(mine ? .black : .white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(mine ? Color.white : Color.white.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                    .textSelection(.enabled)
            }
            if !mine { Spacer(minLength: 36) }
        }
        .accessibilityElement(children: .combine)
    }
}
