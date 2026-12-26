import SwiftUI

// 一台服务器的设置 ›「线路」：同一台 Emby / Jellyfin 的几个地址（Plex 的由账户给，不用人加）。点哪条用哪条，左滑删除；正在用的那条不能删。
// 进来时各问一次要多久，只给人看。正在用的不通时按先后换（ExternalStore.reroute），换了网络换回那儿该用的（ExternalStore+Net）；人在这里挑的先不动

extension ExternalLine {
    /// 名单里叫什么：服务器起的名字，没有的写主机（带端口：同一台主机上可能有两条）
    var title: String { name ?? address }

    var address: String {
        guard let u = URL(string: base), var h = u.host else { return base }
        // 「192-168-1-10.<一串>.plex.direct」：写它指的 IP
        if h.hasSuffix(".plex.direct") { h = PlexServer.host(base) }
        return u.port.map { "\(h):\($0)" } ?? h
    }
}

struct ExternalLinesView: View {
    let id: String

    private enum Speed: Equatable { case testing, took(Int), down }
    /// 要人点头才能往下走的
    private enum Question: Equatable { case trust(String), plain(ExternalConnect.Found) }
    /// 正在加的那一条：人写的，或者服务器列着的
    private struct Wish: Equatable { var address: String; var name: String? }

    @State private var speeds: [String: Speed] = [:]
    @State private var offered: [ExternalLine] = []
    @State private var typing = false
    @State private var typed = ""
    @State private var wish: Wish?
    @State private var question: Question?
    @State private var status = ProfileStatus.empty
    @State private var work: Task<Void, Never>?

    private var store: ExternalStore { .shared }

    var body: some View {
        // 开着时把它移除了：空着
        let s = store.server(id), lines = s?.routes ?? []
        List {
            Section {
                ForEach(lines) { l in
                    Button { pick(l) } label: { row(l, picked: l.base == s?.base) }
                        .accessibilityAddTraits(l.base == s?.base ? .isSelected : [])
                        .swipeActions(edge: .trailing) {
                            if l.base != s?.base {
                                Button(L("删除"), role: .destructive) { store.remove(line: l.base, from: id) }
                            }
                        }
                }
            }
            .listRowBackground(Color.white.opacity(0.07))
            let more = offered.filter { o in !lines.contains { ExternalStore.place($0.base) == ExternalStore.place(o.base) } }
            if !more.isEmpty {
                Section(L("服务器提供的线路")) {
                    ForEach(more) { l in
                        Button { add(Wish(address: l.base, name: l.name)) } label: {
                            HStack(spacing: 12) {
                                names(l)
                                Spacer(minLength: 8)
                                if wish?.address == l.base, work != nil { ProgressView().controlSize(.small) } else {
                                    Image(systemName: "plus").foregroundStyle(DSInk.tertiary).accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
                .listRowBackground(Color.white.opacity(0.07))
            }
            if s?.kind != .plex { adding }
        }
        .foregroundStyle(.white)
        .scrollContentBackground(.hidden)
        .disabled(work != nil)
        .navigationTitle(L("线路"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await measure() }
        .task { offered = await store.offered(id) }
        .onDisappear { work?.cancel() }
        .alert(L("添加线路"), isPresented: $typing) {
            TextField(L("服务器地址"), text: $typed)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(L("取消"), role: .cancel) {}
            Button(L("添加")) { add(Wish(address: typed, name: nil)) }
        }
        .alert(asks, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }), presenting: question) { q in
            Button(L("取消"), role: .cancel) {}
            switch q {
            case .trust(let mark): Button(L("信任")) { if let wish { add(wish, trusting: mark) } }
            case .plain(let found): Button(L("仍要连接")) { if let wish { add(wish, to: found) } }
            }
        } message: { q in
            switch q {
            case .trust: Text(L("它的证书不是由受信任的机构签发的。仅当这是你自己的服务器时才信任它。"))
            case .plain: Text(L("你的登录信息会以明文发送，经过的网络都可能看到它。"))
            }
        }
    }

    private var adding: some View {
        Section {
            Button { typed = ""; typing = true } label: {
                HStack {
                    Label(L("添加线路"), systemImage: "plus")
                    Spacer(minLength: 8)
                    if work != nil, wish?.name == nil { ProgressView().controlSize(.small) }
                }
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("server-line-add")
        } footer: {
            if !status.text.isEmpty { ProfileStatusLine(status: status) }
        }
        .listRowBackground(Color.white.opacity(0.07))
    }

    private var asks: String {
        switch question {
        case .trust: return L("无法验证服务器的身份")
        case .plain: return L("此连接未加密")
        case nil: return ""
        }
    }

    // MARK: 行

    private func names(_ l: ExternalLine) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(l.title).font(.body.weight(.medium))
            if l.name != nil { Text(l.address).font(.subheadline).foregroundStyle(DSInk.secondary) }
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }

    private func row(_ l: ExternalLine, picked: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .opacity(picked ? 1 : 0)
                .accessibilityHidden(true)
            names(l)
            Spacer(minLength: 8)
            switch speeds[l.base] {
            case .took(let ms): Text(L("\(String(ms)) 毫秒")).font(.callout).monospacedDigit().foregroundStyle(DSInk.tertiary)
            case .down: Text(L("无法连接")).font(.callout).foregroundStyle(DSInk.tertiary)
            case .testing: ProgressView().controlSize(.small)
            case nil: EmptyView()
            }
        }
        .contentShape(Rectangle())
    }

    // MARK: 做

    private func pick(_ l: ExternalLine) {
        guard store.server(id)?.base != l.base else { return }
        Haptics.selection()
        store.use(line: l.base, on: id)
    }

    /// 每条各问一次
    private func measure() async {
        let lines = store.server(id)?.routes ?? []
        for l in lines { speeds[l.base] = .testing }
        await withTaskGroup(of: Void.self) { g in
            for l in lines { g.addTask { await time(l) } }
        }
    }

    private func time(_ l: ExternalLine) async {
        speeds[l.base] = .testing
        let ms = await store.time(l, on: id)
        speeds[l.base] = ms.map { .took($0) } ?? .down
    }

    /// 找得到、是同一台服务器才收
    private func add(_ w: Wish, trusting mark: String? = nil, to known: ExternalConnect.Found? = nil) {
        guard work == nil, let s = store.server(id), !w.address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        wish = w
        status = .empty
        work = Task { @MainActor in
            defer { work = nil }
            do {
                let found: ExternalConnect.Found
                if let known { found = known } else { found = try await ExternalConnect.find(s.kind, address: w.address, trusted: mark, device: ExternalStore.device) }
                guard !Task.isCancelled else { return }
                guard let theirs = found.serverId, theirs == s.serverId else {
                    status = .error(L("此地址是另一台服务器。"))
                    return Haptics.error()
                }
                // 走这条时令牌是明文
                if known == nil, found.exposed { question = .plain(found); return }
                let line = ExternalLine(base: found.base, name: w.name, trusted: found.trusted)
                store.add(line: line, to: id)
                Haptics.success()
                Task { await time(line) }
            } catch {
                let e = ExternalStore.plain(error)
                guard !Task.isCancelled, e != .cancelled else { return }
                if case .untrusted(let print) = e, print != mark { question = .trust(print); return }
                status = .error(e.message)
                Haptics.error()
            }
        }
    }
}
