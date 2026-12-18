import SwiftUI
import UIKit

// MARK: - 与好友一起看：界面（同步引擎在 Core/WatchParty.swift）
//
// · 等候室（WatchLobby）：从最上面那一层弹出的表单。详情页长按「播放」@ 邀请、邀请链接、账户页「一起看邀请」都走这里。
//   发起：@ 邀请 → 谁进来了、谁还在等 → 「开始播放」（自己看过一部分：「从 12:34 继续」/「从头开始」）；也可以发邀请链接。
//   不给人看房间码（用户要求「移除房间号概念，用户不需要知道」）：房间码只在链接里、程序里用。
//   被邀请：先看是什么房间（海报、谁邀请的、谁已经在）→「加入」→ 房间已经开始就直接进播放器跟上，没开始就在这里等。
//   在房间里时不能下滑关掉（免得一滑就悄悄离开了）：左上「离开」/「结束」。
// · 播放器上那一层（WatchOverlay）：单独一个透明窗口，只有胶囊和面板接手势，别的地方点下去还是播放器的。
//   顶上正中一颗胶囊（头像叠在一起、人数、聊天未读），一会儿没动静就变淡；下面是「某某暂停了」这类提示条、「等待 某某…」。
//   打开面板的是系统控件那一排里、3D 按钮旁边的「一起看」按钮（WatchChromeButton，用户要求做成系统播放控件）；
//   3D 打开、半折时系统控件不在，同样的按钮在 3D 顶上那一排、半折面板标签那一排（WatchPartyControl）；
//   面板（横着在右边，竖着在下半屏）：@ 邀请、谁在、聊天、离开 / 结束。画中画时不显示。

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

    /// invite：邀请链接里的房间（先看是什么房间再加入）；entry：收到的邀请（账户页「一起看邀请」）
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

    @State private var info: WatchParty.RoomInfo?
    @State private var infoError: String?
    @State private var loadingInfo = false
    @State private var confirmEnd = false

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
            Button("好") { WatchLobby.dismiss() }
            .buttonStyle(.dsSecondary)
        }
        .padding(32)
        .frame(maxWidth: 420)
    }

    // MARK: 收到的邀请（账户页「一起看邀请」）

    private var codeEntry: some View {
        VStack(spacing: 20) {
            if WatchInboxStore.shared.invites.isEmpty {
                Spacer(minLength: 24)
                Image(systemName: "person.2.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("还没有人邀请你")
                    .font(.headline)
                Text("好友在影片详情页按住「播放」、@ 你的用户名或电子邮件，邀请就会出现在这里。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer()
            } else {
                receivedInvites
                Spacer()
            }
        }
        .padding(.horizontal, 24)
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

    /// 没有用户名的朋友：发一个邀请链接（点开就进 Cuven 加入）
    private var codeCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("也可以发邀请链接")
                    .font(.footnote.weight(.semibold))
                Text("对方点开链接就能加入。2 小时内有效，最多 8 人。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var inviteMessage: String {
        "来 Cuven 和我一起看《\(party.media?.title ?? "")》，点链接就能加入。"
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 560
            ZStack(alignment: .top) {
                Color.clear
                    .allowsHitTesting(false)
                if party.overlayVisible {
                    // 打开面板的按钮在系统控件那一排里（3D 按钮旁边，WatchChromeButton）；这里只放提示
                    VStack(spacing: 8) {
                        if party.reconnecting {
                            pill {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text("一起看正在重新连接…")
                            }
                        }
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
            .animation(Animation.easeInOut(duration: 0.25), value: party.reconnecting)
        }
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

/// 系统控件里的「一起看」按钮打开的面板：@ 邀请、谁在、聊天、离开 / 结束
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
                Text("\(party.members.count) 人在看")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let url = party.inviteURL {
                ShareLink(item: url, message: Text("来 Cuven 和我一起看《\(party.media?.title ?? "")》，点链接就能加入。")) {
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
                        // 和房间的时间线差多少（用户要求「毫秒级同步」：看得到）
                        if let ms = syncValue(m) {
                            Text(Self.syncText(ms))
                                .font(.system(size: 10, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(Self.syncColor(ms))
                                .lineLimit(1)
                                .fixedSize()
                                .contentTransition(.numericText())
                        }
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
        if let ms = syncValue(m) { s += "，和大家相差 \(Self.syncText(ms))" }
        return s
    }

    /// 和房间的时间线差多少（毫秒）：缓冲、掉线、没在放时不显示；自己的用这边量的，别人的是他那边量了带过来的
    private func syncValue(_ m: WatchParty.Member) -> Int? {
        if m.away || m.buffering { return nil }
        return m.id == party.meID ? party.mySync : m.sync
    }

    /// 「8 毫秒」「1.2 秒」
    private static func syncText(_ ms: Int) -> String {
        let a = abs(ms)
        return a < 1000 ? "\(a) 毫秒" : String(format: "%.1f 秒", Double(a) / 1000)
    }

    /// 一帧以内（40 毫秒）绿，0.25 秒以内黄，再多橙
    private static func syncColor(_ ms: Int) -> Color {
        let a = abs(ms)
        return a <= 40 ? .green : a <= 250 ? .yellow : .orange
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

// MARK: 自己画控件的地方（3D 画面顶上那一排、半折面板标签那一排）用的「一起看」按钮
//
// 系统控件那一排用的是下面的 WatchChromeButton；3D 打开、半折时系统控件不在，按钮就在这两处的控件里，
// 和旁边的玻璃键一样高。不在一起看时不出现

struct WatchPartyControl: View {
    var height: CGFloat = 44
    private var party: WatchParty { WatchParty.shared }

    var body: some View {
        if party.phase == .watching {
            let count = max(1, party.members.count)
            let unread = party.unread > 0
            Button {
                Haptics.selection()
                party.panelOpen.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.fill")
                    Text("\(count)")
                        .monospacedDigit()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: height)
                .overlay(alignment: .topTrailing) {
                    if unread {
                        Circle()
                            .fill(.red)
                            .frame(width: 10, height: 10)
                            .offset(x: -3, y: 3)
                    }
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Capsule())
            .accessibilityLabel("一起看，\(count) 人" + (unread ? "，有新消息" : ""))
            .accessibilityHint("打开一起看：邀请、成员、聊天")
        }
    }
}

// MARK: 播放器顶上那一排系统控件里的「一起看」按钮（用户要求：做成系统播放控件，放在 3D 按钮旁边）

/// 和立方体按钮一样的玻璃胶囊：两个人的图标 + 人数，有没看的聊天时右上角一个红点；点一下打开 / 收起一起看面板。
/// 位置、显隐跟着立方体按钮（ParallaxPlayerHost.companion 每一帧给）：系统控件收起时一起淡出；不在一起看时不出现
@MainActor
final class WatchChromeButton {
    private struct Look: Equatable {
        var show: Bool
        var count: Int
        var unread: Bool
    }

    private weak var root: UIView?
    private var button: UIButton?
    private let dot = UIView()
    private var look: Look?

    func install(in vc: UIViewController) {
        root = vc.view
        var cfg = UIButton.Configuration.glass()
        cfg.image = UIImage(systemName: "person.2.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        cfg.imagePadding = 6
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 16)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
            return a
        }
        let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in
            Haptics.selection()
            WatchParty.shared.panelOpen.toggle()
        })
        b.alpha = 0
        b.isHidden = true
        b.accessibilityHint = "打开一起看：邀请、成员、聊天"
        dot.backgroundColor = .systemRed
        dot.layer.cornerRadius = 5
        dot.isUserInteractionEnabled = false
        dot.isHidden = true
        b.addSubview(dot)
        vc.view.addSubview(b)
        button = b
    }

    /// 每一帧（立方体按钮那边调）：slot 是立方体右边那一格；visibility 是系统控件这会儿看得见多少（0…1）
    func place(_ slot: CGRect?, visibility: CGFloat) {
        guard let b = button else { return }
        let party = WatchParty.shared
        let now = Look(show: party.phase == .watching && slot != nil, count: max(1, party.members.count), unread: party.unread > 0)
        if now != look { apply(now) }
        guard now.show, let slot else {
            if b.alpha != 0 { b.alpha = 0 }
            return
        }
        let w = max(slot.height, ceil(b.intrinsicContentSize.width))
        let f = CGRect(x: slot.minX, y: slot.minY, width: w, height: slot.height)
        if b.frame != f { b.frame = f }
        if abs(b.alpha - visibility) > 0.01 { b.alpha = visibility }
        b.isUserInteractionEnabled = visibility > 0.5
        dot.frame = CGRect(x: f.width - 13, y: 3, width: 10, height: 10)
    }

    private func apply(_ l: Look) {
        look = l
        guard let b = button else { return }
        b.isHidden = !l.show
        var cfg = b.configuration
        cfg?.title = "\(l.count)"
        b.configuration = cfg
        dot.isHidden = !l.unread
        b.accessibilityLabel = "一起看，\(l.count) 人" + (l.unread ? "，有新消息" : "")
    }

    /// 系统播放器自己也往 view 里加东西：每次排版放回上面
    func keepOnTop() {
        if let b = button, let r = root { r.bringSubviewToFront(b) }
    }
}
