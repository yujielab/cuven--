import AuthenticationServices
import SwiftUI
import UIKit

// 「添加 Plex」和它的「登录信息」：在 Plex 自己的网页上登录（App 里不输密码），回来列出这个账户能看的服务器，挑哪几台收哪几台。
// 样子和添加别的服务器那张弹层一样（ExternalServerSheet）。登录、找服务器、哪条地址通在 External/PlexAccount.swift

/// 盖在 App 上面的那张网页。登录好了由这里收起来，人自己关掉的告诉外面
@MainActor
private final class PlexWeb: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    var isOpen: Bool { session != nil }

    func open(_ url: URL, closed: @escaping @MainActor () -> Void) -> Bool {
        // Plex 的那一页不跳回 App（轮着问登录好了没有）：这个名字只是系统要填
        let s = ASWebAuthenticationSession(url: url, callbackURLScheme: "cuven") { _, _ in Task { @MainActor in closed() } }
        s.presentationContextProvider = self
        session = s
        return s.start()
    }

    func close() {
        session?.cancel()
        session = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.topViewController()?.view.window ?? ASPresentationAnchor()
    }
}

struct PlexSignInSheet: View {
    /// 重新登录的是哪一台；新添加的是 nil
    let editing: ExternalServer?

    private enum Step { case start, pick }
    private enum Reach { case testing, up(ExternalLine), down }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var web = PlexWeb()
    @State private var step = Step.start
    @State private var status = ProfileStatus.empty
    @State private var work: Task<Void, Never>?
    @State private var token = ""
    @State private var user: (id: String, name: String) = ("", "")
    @State private var servers: [PlexServer] = []
    @State private var reached: [String: Reach] = [:]
    @State private var picked = Set<String>()
    @State private var done = false
    /// 系统的提示盖上来过几次（ExternalServerSheet.patiently 也这么看）
    @State private var interruptions = 0

    var body: some View {
        ProfileSheetFrame(title: editing == nil ? L("添加 \(ExternalKind.plex.title)") : L("登录信息")) {
            ZStack(alignment: .topLeading) {
                switch step {
                case .start: start.transition(.opacity)
                case .pick: picker.transition(.opacity)
                }
            }
        }
        .modifier(ExternalPrivate())
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in interruptions += 1 }
        .onDisappear {
            // 横着拿的 iPhone 上那张网页铺满全屏，这一页也会收到「不见了」：不是关掉了
            guard !web.isOpen else { return }
            work?.cancel()
            web.close()
            // 登录了又不加：没有别的 Plex 服务器在用的，让它作废
            if !done { ExternalStore.shared.leavePlex(token) }
        }
    }

    private var stepAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .timingCurve(0.16, 1, 0.3, 1, duration: 0.45)
    }

    // MARK: 第一步：去 Plex 登录

    private var start: some View {
        VStack(alignment: .leading, spacing: 12) {
            ProfilePrimaryButton(title: L("使用 Plex 账户登录"), enabled: !done, busy: work != nil) { signIn() }
                .accessibilityIdentifier("plex-sign-in")
            ProfileStatusLine(status: status)
                .padding(.horizontal, 4)
            if let s = editing {
                AccountCard {
                    NavigationLink { ExternalLinesView(id: s.id) } label: {
                        AccountRow(icon: "point.3.connected.trianglepath.dotted", title: L("线路"), subtitle: lineTitle(s), subtitleLines: 1, subtitleTruncation: .middle) { AccountChevron() }
                    }
                    .buttonStyle(AccountRowPress())
                }
                .padding(.bottom, 12)
            }
            Text(L("Plex 是 Plex, Inc. 的商标。"))
                .font(.footnote)
                .foregroundStyle(DSInk.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private func lineTitle(_ s: ExternalServer) -> String {
        let now = ExternalStore.shared.server(s.id) ?? s
        return now.routes.first { $0.base == now.base }?.title ?? now.host
    }

    private func signIn() {
        guard work == nil, !done else { return }
        status = .empty
        work = Task { @MainActor in
            defer { work = nil }
            let plex = PlexAccount(device: ExternalStore.device)
            defer { plex.close() }
            do {
                guard let got = try await claimed(plex) else { return }          // 人自己关掉的
                token = got
                user = try await plex.user(got)
                let all = try await plex.servers(got)
                guard !Task.isCancelled else { return }
                if let old = editing { return try await renew(old, all) }
                guard !all.isEmpty else {
                    status = .error(L("此账户中没有可用的服务器。"))
                    return Haptics.error()
                }
                servers = all
                withAnimation(stepAnimation) { step = .pick }
                await test(all)
            } catch {
                let e = ExternalStore.plain(error)
                guard !Task.isCancelled, e != .cancelled else { return }
                status = .error(e == .signIn ? L("登录已过期。请重新登录。") : e == .unreachable ? L("无法连接网络。请检查网络连接后重试。") : e.message)
                Haptics.error()
            }
        }
    }

    /// 打开那张网页，隔两秒问一次登录好了没有。人关掉的再问最后一次：有的登录好了自己随手就关
    private func claimed(_ plex: PlexAccount) async throws -> String? {
        let pin = try await plex.pin()
        guard let page = plex.page(pin) else { throw ExternalError.badResponse }
        let waiting = Task { try await plex.wait(pin) }
        guard web.open(page, closed: { waiting.cancel() }) else { waiting.cancel(); throw ExternalError.badResponse }
        defer { web.close() }
        do {
            return try await withTaskCancellationHandler { try await waiting.value } onCancel: { waiting.cancel() }
        } catch {
            guard ExternalStore.plain(error) == .cancelled else { throw error }
            guard !Task.isCancelled else { return nil }
            return try await plex.claimed(pin)
        }
    }

    /// 重新登录的：还是那一台才收，挑过的库、名字都留着
    private func renew(_ old: ExternalServer, _ all: [PlexServer]) async throws {
        guard let s = all.first(where: { $0.id == old.serverId }) else {
            status = .error(L("此账户无法访问这台服务器。"))
            return Haptics.error()
        }
        guard let line = await reach(s) else { throw ExternalError.unreachable }
        guard !Task.isCancelled else { return }
        finish([s.draft(line, account: token, user: user, device: ExternalStore.device)])
    }

    // MARK: 第二步：收哪几台

    private var picker: some View {
        VStack(alignment: .leading, spacing: 16) {
            AccountCard {
                ForEach(servers) { s in
                    if s.id != servers.first?.id { AccountDivider() }
                    row(s)
                }
            }
            ProfileStatusLine(status: status)
                .padding(.horizontal, 4)
            ProfilePrimaryButton(title: L("添加"), enabled: !done && !picked.isEmpty) { add() }
                .accessibilityIdentifier("plex-add")
        }
    }

    private func row(_ s: PlexServer) -> some View {
        let on = picked.contains(s.id)
        return Button {
            Haptics.selection()
            // 连不上的：点一下再看一次
            guard line(s) != nil else { Task { await one(s) }; return }
            if on { picked.remove(s.id) } else { picked.insert(s.id) }
        } label: {
            AccountRow(icon: ExternalKind.plex.symbol, title: s.name, subtitle: subtitle(s), subtitleLines: 1) { mark(s, on) }
        }
        .buttonStyle(AccountRowPress())
        .disabled(isTesting(s))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func mark(_ s: PlexServer, _ on: Bool) -> some View {
        switch reached[s.id] {
        case .up:
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(on ? Color.white : DSInk.tertiary)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
        case .down:
            Image(systemName: "arrow.clockwise")
                .font(.body)
                .foregroundStyle(DSInk.tertiary)
                .accessibilityLabel(L("重试"))
        default: ProgressView().controlSize(.small)
        }
    }

    private func subtitle(_ s: PlexServer) -> String? {
        if case .down = reached[s.id] { return L("无法连接") }
        guard !s.isOwned, let owner = s.owner, !owner.isEmpty else { return nil }
        return L("由 \(owner) 共享")
    }

    private func line(_ s: PlexServer) -> ExternalLine? { if case .up(let l) = reached[s.id] { return l } else { return nil } }
    private func isTesting(_ s: PlexServer) -> Bool { if case .testing? = reached[s.id] { return true } else { return reached[s.id] == nil } }

    /// 各台各看一眼通不通，通了的里面自己的先挑上
    private func test(_ all: [PlexServer]) async {
        for s in all { reached[s.id] = .testing }
        await withTaskGroup(of: Void.self) { g in
            for s in all { g.addTask { await one(s) } }
        }
    }

    private func one(_ s: PlexServer) async {
        reached[s.id] = .testing
        let l = await reach(s)
        guard !Task.isCancelled else { return }
        reached[s.id] = l.map { .up($0) } ?? .down
        if l != nil, s.isOwned { picked.insert(s.id) }
    }

    /// 头一次连家里的服务器，系统会问「要不要允许访问本地网络」：人还没点，家里那几条已经当成不通了。等那个提示收起来再看一次
    private func reach(_ s: PlexServer) async -> ExternalLine? {
        let before = interruptions, l = await PlexServer.reach(s.lines, machine: s.id)
        if let l, PlexServer.isHome(l.base) { return l }
        guard s.lines.contains(where: { PlexServer.isHome($0.base) }) else { return l }
        // 提示要过一会儿才弹出来
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard !Task.isCancelled, interruptions != before || UIApplication.shared.applicationState != .active else { return l }
        while UIApplication.shared.applicationState != .active, !Task.isCancelled { try? await Task.sleep(nanoseconds: 300_000_000) }
        return await PlexServer.reach(s.lines, machine: s.id) ?? l
    }

    private func add() {
        let device = ExternalStore.device
        var list: [ExternalConnect.Draft] = []
        for s in servers where picked.contains(s.id) {
            if let l = line(s) { list.append(s.draft(l, account: token, user: user, device: device)) }
        }
        finish(list)
    }

    private func finish(_ list: [ExternalConnect.Draft]) {
        guard !list.isEmpty, !done else { return }
        done = true
        for d in list { ExternalStore.shared.add(plex: d) }
        status = .success(editing == nil ? L("已添加") : L("已保存"))
        Haptics.success()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            dismiss()
        }
    }
}
