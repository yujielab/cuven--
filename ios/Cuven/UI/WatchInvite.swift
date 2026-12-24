import SwiftUI
import UIKit

// MARK: - 与好友一起看：@ 邀请（用户要求 2026-12-18）
//
// · 详情页按住「播放」：那颗白色胶囊原地变成同样大小的输入框，前面固定一个「@」，后面输对方的用户名或电子邮件。
//   输着的时候停 0.45 秒就去认一下人（胶囊里右边一行小字：对方的姓名 / 找不到 / 这是你）。
//   按发送：还没有房间就先悄悄建一个，发出邀请；成了胶囊变回「播放」、打开等候室；不成胶囊左右抖一下，小字换成原因。
//   右边那颗圆钮：没输东西时是 ×（变回「播放」），输了是发送。输入框空着收起键盘也变回去。
// · 等候室、播放器里的一起看面板里也有一条同样的输入框（玻璃底）：再邀请别人。
// · 被邀请的人：App 在前台时连着收件箱（watch.cuven.us/v1/inbox/ws），有人邀请就从下面升起加入页（白色 sheet：谁、哪部片、
//   「加入」「这次来不了」）。用户 2026-12-20「移除顶部弹窗 仅sheet」：以前是从顶上弹一张卡。
//   每个邀请在这台设备上只自己升起一次，关掉以后在「我的 › 加入一起看」里；没开着的下次打开时补上（2 小时内有效）。
//   账户服务另外发一封邀请邮件。

/// @ 输入框里的内容（不带底：详情页由「播放」那颗白胶囊垫着，等候室和面板里由玻璃胶囊垫着）
struct WatchInviteField: View {
    enum Look { case onWhite, onGlass }
    var look: Look = .onWhite
    /// 发出邀请（带 @）：成了返回 nil，不成返回原因
    let send: (String) async -> String?
    /// 收起来（× 或者空着收起键盘）。没有（等候室、面板里一直摆着的那条）就不画 ×：空着时是一颗淡的发送键
    var onClose: (() -> Void)?
    /// 发出去了
    var onSent: () -> Void = {}
    var autoFocus = true
    /// 点进去 / 离开输入框（等候室用来把 sheet 拉到最高，键盘不挡）
    private var focusChanged: ((Bool) -> Void)?

    init(look: Look = .onWhite, send: @escaping (String) async -> String?, onClose: (() -> Void)? = nil,
         onSent: @escaping () -> Void = {}, autoFocus: Bool = true) {
        self.look = look
        self.send = send
        self.onClose = onClose
        self.onSent = onSent
        self.autoFocus = autoFocus
    }

    func onFocusChange(_ action: @escaping (Bool) -> Void) -> Self {
        var copy = self
        copy.focusChanged = action
        return copy
    }

    private enum Note: Equatable { case none, found(String), notFound, me, error(String) }

    @State private var text = ""
    @State private var busy = false
    @State private var done = false
    @State private var note: Note = .none
    @State private var lookup: Task<Void, Never>?
    @State private var shakes = 0
    @FocusState private var focused: Bool

    private var ink: Color { look == .onWhite ? .black : .white }
    private var faint: Color { look == .onWhite ? Color.black.opacity(0.35) : Color.white.opacity(0.45) }

    var body: some View {
        HStack(spacing: 6) {
            Text("@")
                .font(.headline)
                .foregroundStyle(ink)
                .accessibilityHidden(true)
            TextField("", text: $text, prompt: Text(L("用户名或电子邮件")).foregroundStyle(faint))
                .font(.headline)
                .foregroundStyle(ink)
                .tint(ink)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .focused($focused)
                .onSubmit { Task { await submit() } }
                .accessibilityLabel(L("邀请好友，输入对方的用户名或电子邮件"))
            noteView
            actionButton
        }
        .padding(.leading, 20)
        .padding(.trailing, 2)
        .frame(maxWidth: .infinity, minHeight: 48)
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .modifier(WatchShake(shakes: CGFloat(shakes)))
        .onChange(of: text) { _, v in textChanged(v) }
        .onChange(of: focused) { _, f in
            focusChanged?(f)
            if !f && text.isEmpty && !busy && !done { close() }
        }
        .task {
            guard autoFocus else { return }
            try? await Task.sleep(for: .milliseconds(60))
            focused = true
        }
    }

    @ViewBuilder
    private var noteView: some View {
        Group {
            switch note {
            case .none:
                EmptyView()
            case .found(let name):
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill")
                    Text(name).lineLimit(1)
                }
                .foregroundStyle(ink.opacity(0.6))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("找到了：\(name)"))
            case .notFound:
                Text(L("找不到")).foregroundStyle(faint)
            case .me:
                Text(L("这是你")).foregroundStyle(faint)
            case .error(let m):
                Text(m).foregroundStyle(.red).lineLimit(2).minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.footnote.weight(.semibold))
        .frame(maxWidth: 130, alignment: .trailing)
        .transition(.opacity)
    }

    private var actionButton: some View {
        let empty = text.isEmpty
        // 空着、又没有「收起来」可做（等候室、面板里）：淡的发送键，按不了
        let idle = empty && onClose == nil
        return Button {
            if empty { close() } else { Task { await submit() } }
        } label: {
            ZStack {
                Circle().fill(empty ? ink.opacity(0.08) : ink)
                if busy {
                    ProgressView().tint(look == .onWhite ? .white : .black)
                } else {
                    Image(systemName: empty && !idle ? "xmark" : "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(empty ? ink.opacity(idle ? 0.35 : 1) : (look == .onWhite ? Color.white : Color.black))
                }
            }
            .frame(width: 36, height: 36)
            // 画出来 36 点，按得到的有 44 点
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy || idle)
        .accessibilityLabel(empty ? (idle ? L("发送邀请") : L("取消邀请")) : L("发送邀请"))
        .animation(.snappy(duration: 0.2), value: empty)
    }

    private func textChanged(_ v: String) {
        // 不要空格、前面多打的 @（前面已经有一个了）
        let clean = v.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "^@+", with: "", options: .regularExpression)
        if clean != v {
            text = clean
            return
        }
        done = false
        lookup?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { note = .none }
        guard Self.lookable(clean) else { return }
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            let r = await SecurityAPI.findPerson("@" + clean)
            guard !Task.isCancelled, text == clean, !busy else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                switch r {
                case .success(let f): note = f.isSelf == true ? .me : .found(f.user.name)
                case .failure(let e): note = e.status == 404 ? .notFound : .none
                }
            }
        }
    }

    /// 像一个完整的用户名或电子邮件了才去认人（打字打到一半不问）
    static func lookable(_ s: String) -> Bool {
        if s.contains("@") { return s.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]{2,}$"#, options: .regularExpression) != nil }
        return s.range(of: #"^[A-Za-z][A-Za-z0-9_.]{2,19}$"#, options: .regularExpression) != nil
    }

    private func submit() async {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !busy else { return }
        if note == .me {
            fail(L("不能邀请自己"))
            return
        }
        lookup?.cancel()
        busy = true
        let err = await send("@" + q)
        busy = false
        if let err {
            fail(err)
            // 键盘留着，改一下马上能再发
            focused = true
            return
        }
        Haptics.success()
        done = true
        onSent()
        text = ""
        note = .none
        focused = false
    }

    private func fail(_ message: String) {
        withAnimation(.easeOut(duration: 0.15)) { note = .error(message) }
        Haptics.error()
        withAnimation(.linear(duration: 0.4)) { shakes += 1 }
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func close() {
        lookup?.cancel()
        done = true
        focused = false
        text = ""
        note = .none
        onClose?()
    }
}

/// 发不出去：左右抖两下（和系统输错密码一样的意思）
struct WatchShake: GeometryEffect {
    var animatableData: CGFloat

    init(shakes: CGFloat) { animatableData = shakes }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 9 * sin(animatableData * .pi * 4), y: 0))
    }
}

// MARK: - 收件箱：别人发来的邀请

@MainActor
@Observable
final class WatchInboxStore {
    static let shared = WatchInboxStore()

    struct Invite: Identifiable {
        let id: String
        let code: String
        /// 谁邀请的（账户）
        var fromID: String? = nil
        let fromName: String
        let fromAvatar: UIImage?
        let title: String
        let subtitle: String?
        let poster: String?
        let expires: Date
        /// 房间里那一部在片库里的路径（服务器 2026-12-21 起带上；老的邀请没有）：片名传的是中文名，
        /// 自己片库里找得到就换成界面语言的（displayTitle(_:)）
        var path: String? = nil
        var seriesPath: String? = nil
        /// 放的是朋友分享的影片：那一份的钥匙。一起看结束以后（over）分享还有效，点开就是那部影片
        var key: String? = nil
        var over = false
    }

    /// 邀请里那一部给人看的片名：按自己这边的界面语言；邀请没带路径、自己片库里找不到，就照传来的显示
    func displayTitle(_ inv: Invite) -> String {
        guard let path = inv.path, let model else { return inv.title }
        return model.displayTitle(path: path, seriesPath: inv.seriesPath, fallback: inv.title)
    }

    /// 还有效的邀请（新的在前）
    private(set) var invites: [Invite] = []
    /// 顶上那张卡是哪一条
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let session = URLSession(configuration: .default)
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var gen = 0
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var started = false
    /// 自己升起过加入页的邀请（房间码 → 到期时间，存在本机）：每个邀请在这台设备上只自己升起一次，
    /// 关掉以后在「我的 › 加入一起看」里，重开 App 也不再升起来
    @ObservationIgnored private var offered: [String: Date] = WatchInboxStore.loadOffered()
    /// 一起看的 sheet 收下去以后再看看有没有还没升起的邀请
    @ObservationIgnored private var offerTask: Task<Void, Never>?
    /// 两个人同时互相邀请：过一会儿在等候室上问（见 offerCross）
    @ObservationIgnored private var crossTask: Task<Void, Never>?
    /// 这次打开 App 里已经加入 / 回绝的：重连时服务器补发的列表里再有也不弹（收起的消息可能还没送到）
    @ObservationIgnored private var handled: Set<String> = []
    /// 断着时要收起的（房间码 → 是不是回绝）：连上就补发（以前断着时直接丢了，重连后那张卡又弹出来）
    @ObservationIgnored private var pendingDismiss: [String: Bool] = [:]
    /// 这条连接什么时候连上的：连稳了（≥60 秒）才把重试的间隔清零
    @ObservationIgnored private var connectedAt: Date?
    /// 这条连接刚连上，还没听它说过还有几台别的设备（CloudNudge）
    @ObservationIgnored private var greeted = false
    /// 进过房间的那几条（离开时放回「一起看邀请」用）
    @ObservationIgnored private var joinedCards: [String: Invite] = [:]
    /// 离开以后放回来的：服务器那边已经收起了（重连时补发的列表里没有），这里接着留着
    @ObservationIgnored private var restored: [String: Invite] = [:]

    private init() {}

    /// 登录着就调（换了账户再调一次）：前台时连着，退到后台断开（后台收不到，靠下次打开时补上和邮件）
    func start(model: AppModel) {
        self.model = model
        DeviceLink.shared.model = model
        guard !started else {
            // 换了账户：断开、清掉上一个账户的，按新账户重新连
            disconnect()
            clear()
            if UIApplication.shared.applicationState == .active { connect() }
            return
        }
        started = true
        CloudNudge.shared.send = { [weak self] what in self?.post(["t": "changed", "what": what]) }
        DeviceLink.shared.send = { [weak self] o in self?.post(o) ?? false }
        DeviceLink.shared.reconnect = { [weak self] in if UIApplication.shared.applicationState == .active { self?.connect() } }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.connect() }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.leave() }
        }
        if UIApplication.shared.applicationState == .active { connect() }
    }

    private func connect() {
        guard !DemoData.enabled, socket == nil else { return }
        gen += 1
        let g = gen
        retryTask?.cancel()
        Task {
            let token: String
            switch await TokenBroker.shared.token() {
            case .success(let t): token = t
            case .failure(let f):
                // 没登录（或者登录过期）：不连，下次回到前台再看。只是这会儿换不到令牌（刚打开 App 网络还没通、账户服务一时没回）：
                // 过一会儿再试——以前也不试了，这一整次打开都连不上收件箱，别人的邀请不会升起来
                if f.status != 401, g == self.gen, self.socket == nil { self.retryLater() }
                return
            }
            guard g == self.gen, self.socket == nil, UIApplication.shared.applicationState != .background else { return }
            // x=2：认得分享的影片（带着钥匙、散场以后还留着的那几条）；n=1、d：自己的几台设备互相叫一声（CloudNudge），d 是这台的编号；
            // m：这台叫什么，别的设备能叫它放片（DeviceLink）；e：它在自己的 Emby、Jellyfin 那里的编号，同意了 Cuven Max Cloud 才说
            var query = [URLQueryItem(name: "x", value: "2"), URLQueryItem(name: "n", value: "1"), URLQueryItem(name: "d", value: ExternalCloudAPI.device)]
            query.append(URLQueryItem(name: "m", value: DeviceModel.name))
            if ExternalCloud.shared.agreed, ExternalStore.shared.servers.contains(where: { $0.kind == .emby || $0.kind == .jellyfin }) { query.append(URLQueryItem(name: "e", value: ExternalStore.device.id)) }
            var r = URLRequest(url: WatchParty.base.appendingPathComponent("v1/inbox/ws").appending(queryItems: query))
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            // WebSocket 的这个时限是「多久没收到东西就断」：以前 20 秒、心跳却 25 秒一次，
            // 连上收到列表以后没人邀请就 20 秒超时、5 秒后重连——线上每 27 秒左右断一次，邀请在空档里会晚到、没有提示。
            // 现在心跳 15 秒（服务器直接回 pong），时限 60 秒
            r.timeoutInterval = 60
            let task = self.session.webSocketTask(with: r)
            self.socket = task
            self.connectedAt = nil
            self.greeted = false
            task.resume()
            self.receive(task, g)
            self.startPing(g)
        }
    }

    /// 退出登录：断开、清掉
    func stop() {
        disconnect()
        clear()
    }

    private func clear() {
        invites = []
        handled = []
        pendingDismiss = [:]
        joinedCards = [:]
        restored = [:]
        failures = 0
        offerTask?.cancel()
        CloudNudge.shared.clear()
        DeviceLink.shared.clear()
    }

    /// 退到后台：断开。别的设备也开着的，等刚才看到哪儿写上去、叫过它们再断（最多几秒）
    private func leave() async {
        guard CloudNudge.shared.others > 0, socket != nil else { return disconnect() }
        let bg = UIApplication.shared.beginBackgroundTask(withName: "cuven-inbox")
        await CloudSync.shared.wrote()
        CloudNudge.shared.flush()
        try? await Task.sleep(for: .milliseconds(300))
        // 这一会儿里又回到前台了：接着连着
        if UIApplication.shared.applicationState == .background { disconnect() }
        if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) }
    }

    /// 对自己别的设备说：这台刚写过哪几份、叫它放哪一部。断着的回 false
    @discardableResult
    private func post(_ o: [String: Any]) -> Bool {
        guard let s = socket, connectedAt != nil,
              let d = try? JSONSerialization.data(withJSONObject: o),
              let str = String(data: d, encoding: .utf8) else { return false }
        s.send(.string(str)) { _ in }
        return true
    }

    private func disconnect() {
        gen += 1
        CloudNudge.shared.alone()
        DeviceLink.shared.lost()
        pingTask?.cancel()
        retryTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    private func receive(_ task: URLSessionWebSocketTask, _ g: Int) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, g == self.gen else { return }
                switch result {
                case .success(let message):
                    if self.connectedAt == nil {
                        self.connectedAt = Date()
                        self.flushDismiss()
                    } else if let at = self.connectedAt, Date().timeIntervalSince(at) > 60 {
                        // 连稳了才清零（以前收到任何一条就清零，连上就断的话间隔永远是 5 秒）
                        self.failures = 0
                    }
                    if case .string(let s) = message { self.handle(s) }
                    self.receive(task, g)
                case .failure:
                    self.socket = nil
                    self.connectedAt = nil
                    CloudNudge.shared.alone()
                    DeviceLink.shared.lost()
                    self.pingTask?.cancel()
                    // 没登录 / 令牌失效（4xx）：不重试；网络断了：过一会儿再连
                    if let http = task.response as? HTTPURLResponse, (400..<500).contains(http.statusCode) { return }
                    self.retryLater()
                }
            }
        }
    }

    /// 过一会儿再连（5、10、20、40、60 秒；连稳了才从头算，见 receive）。到时候不在前台就不连了，回到前台时会连
    private func retryLater() {
        failures += 1
        let delay = min(60, 5 * pow(2, Double(min(failures, 5) - 1)))
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
            self.connect()
        }
    }

    /// 心跳：服务器那边由运行时直接回 pong（不叫醒收件箱），几乎不花钱
    private func startPing(_ g: Int) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, g == self.gen, let s = self.socket else { return }
                s.send(.string(#"{"t":"ping"}"#)) { _ in }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = o["t"] as? String else { return }
        switch t {
        case "invites":
            var list = (o["list"] as? [[String: Any]] ?? []).compactMap { Self.invite(from: $0) }
                .filter { $0.expires > Date() && !handled.contains($0.code) && pendingDismiss[$0.code] == nil }
            for inv in restored.values where inv.expires > Date() && !list.contains(where: { $0.code == inv.code }) { list.append(inv) }
            invites = list
            offerNext(announce: false)
        case "invite":
            guard let inv = Self.invite(from: o["invite"] as? [String: Any]) else { return }
            // 同一个房间又邀请了一次：当新的看
            handled.remove(inv.code)
            invites.removeAll { $0.code == inv.code }
            invites.insert(inv, at: 0)
            offered.removeValue(forKey: inv.code)
            offerNext(announce: true)
        case "removed":
            guard let code = o["code"] as? String else { return }
            restored.removeValue(forKey: code)
            invites.removeAll { $0.code == code }
            // 等候室上正问着要不要去 TA 那边：TA 过来了、不等了，不用问了
            if WatchParty.shared.crossInvite?.code == code { WatchParty.shared.crossInvite = nil }
        case "over":
            // 散场了，分享还有效：留着，点开就是那部影片
            guard let code = o["code"] as? String else { return }
            restored.removeValue(forKey: code)
            for i in invites.indices where invites[i].code == code { invites[i].over = true }
            if WatchParty.shared.crossInvite?.code == code { WatchParty.shared.crossInvite = nil }
        case "peers":
            let n = o["n"] as? Int ?? 0
            CloudNudge.shared.peers(n)
            DeviceLink.shared.found(o["list"], others: n)
            // 刚连上：断着的那一会儿别的设备可能改过，这台打开时也可能没拉到（那台锁了屏，n 就是 0）
            if !greeted { CloudSync.shared.reconnected() }
            greeted = true
        case "changed":
            CloudNudge.shared.heard(o["what"] as? [String] ?? [])
        case "cast":
            DeviceLink.shared.heard(o)
        default:
            break
        }
    }

    /// 收到邀请：从下面升起加入页（最新的、没升起过的、不是自己正在的那个房间的）。
    /// 正和别人一起看、在等候室里等别人时不打断：说一声谁邀请了，离开以后再升起（以前什么都不出现）。
    /// 房间里只剩自己（朋友走了又重新邀请）时照常升起；等的就是 TA（两个人同时互相邀请）时在等候室上问一句
    private func offerNext(announce: Bool) {
        let party = WatchParty.shared
        let now = Date()
        guard let next = invites.first(where: { !$0.over && offered[$0.code] == nil && $0.code != party.code && $0.expires > now }), let model else { return }
        if party.inRoom {
            if party.isWaiting(for: next.fromID) {
                offerCross(next)
                return
            }
            guard party.phase == .watching, party.alone, party.invited.isEmpty else {
                if announce { party.toast(L("\(next.fromName) 邀请你一起看《\(displayTitle(next))》")) }
                return
            }
        }
        guard WatchLobby.offer(WatchJoinTicket(invite: next), model: model) else { return }
        markOffered(next.code, until: next.expires)
        if announce {
            Haptics.success()
            UIAccessibility.post(notification: .announcement, argument: L("\(next.fromName) 邀请你一起看《\(displayTitle(next))》"))
        }
    }

    /// 等的那个人也邀请了自己（两个人差不多同时发的）：各自在自己的等候室里等，谁也等不到谁。在等候室上问一句要不要去 TA 那边。
    /// 两边一起问、一起点「加入」会互换房间：房间码大的那一边马上问；小的那一边过 20 秒 TA 还没来再问（对方是老版本就不会问）
    private func offerCross(_ inv: Invite) {
        guard let mine = WatchParty.shared.code else { return }
        crossTask?.cancel()
        let wait: Double = mine > inv.code ? 0.6 : 20
        crossTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            let party = WatchParty.shared
            guard let self, !Task.isCancelled, party.code == mine, party.isWaiting(for: inv.fromID),
                  self.invites.contains(where: { $0.code == inv.code }), self.offered[inv.code] == nil else { return }
            self.markOffered(inv.code, until: inv.expires)
            party.crossInvite = inv
        }
    }

    /// 一起看的 sheet 收下去了：等它收好，再看看有没有还没升起的邀请（sheet 开着时到的）
    func sheetClosed() {
        offerTask?.cancel()
        offerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
            self.offerNext(announce: false)
        }
    }

    private func markOffered(_ code: String, until: Date) {
        offered[code] = until
        let now = Date()
        offered = offered.filter { $0.value > now }
        UserDefaults.standard.set(offered.mapValues { $0.timeIntervalSince1970 }, forKey: Self.offeredKey)
    }

    private static let offeredKey = "watch_invites_offered"

    private static func loadOffered() -> [String: Date] {
        let raw = UserDefaults.standard.dictionary(forKey: offeredKey) as? [String: Double] ?? [:]
        let now = Date()
        return raw.mapValues { Date(timeIntervalSince1970: $0) }.filter { $0.value > now }
    }

    /// 「加入」：先进房间；进去了（房间说欢迎）才把这个账户所有设备上的这条收起（WatchParty 调 joined）——
    /// 以前一点就收，加入没成就再也找不回来
    func accept(_ inv: Invite) {
        if inv.over, let key = inv.key {
            WatchLobby.dismiss { [model] in SharedFilm.shared.open(key, model: model) }
            return
        }
        markOffered(inv.code, until: inv.expires)
        guard let model else { return }
        // 自己正在看的片子先停下（不然加入页、等候室底下还在出声）
        PlayerCoordinator.shared.pauseForMaintenance()
        WatchParty.shared.joinFromInvite(code: inv.code, model: model, ticket: WatchJoinTicket(invite: inv))
    }

    /// 进了房间：所有设备上的这条都收起来（这台记着，离开时放回来）
    func joined(code: String) {
        if let inv = invites.first(where: { $0.code == code }) ?? restored[code] { joinedCards[code] = inv }
        restored.removeValue(forKey: code)
        handled.insert(code)
        dismissRemote(code, declined: false)
        invites.removeAll { $0.code == code }
    }

    /// 「这次来不了」：不去了（所有设备上都收起来；房间里会看到「某某 这次来不了」）
    func decline(_ inv: Invite) {
        handled.insert(inv.code)
        markOffered(inv.code, until: inv.expires)
        dismissRemote(inv.code, declined: true)
        invites.removeAll { $0.code == inv.code }
    }

    /// 离开了还在进行的一起看（关掉播放器、点了「离开」）：这条邀请放回「一起看邀请」，想回去还能回去（这台设备上；过期了就不放）。
    /// 以前进去时就收起了，离开以后再也找不到
    func restore(code: String) {
        guard let inv = joinedCards.removeValue(forKey: code), inv.expires > Date() else { return }
        handled.remove(code)
        restored[code] = inv
        invites.removeAll { $0.code == code }
        invites.insert(inv, at: 0)
        // 自己刚离开的：不再升起加入页
        markOffered(code, until: inv.expires)
    }

    /// 这个房间进不去了（没有了、结束了、过期了）：这条邀请拿掉（以前一直留在列表里，点一次失败一次）
    func drop(code: String) {
        handled.insert(code)
        restored.removeValue(forKey: code)
        joinedCards.removeValue(forKey: code)
        dismissRemote(code, declined: false)
        invites.removeAll { $0.code == code }
    }

    /// 告诉收件箱收起这一条（declined：回绝，房间会告诉邀请的人）。断着时先记下，连上再发
    private func dismissRemote(_ code: String, declined: Bool) {
        var o: [String: Any] = ["t": "dismiss", "code": code]
        if declined { o["declined"] = true }
        guard let s = socket, connectedAt != nil,
              let d = try? JSONSerialization.data(withJSONObject: o),
              let str = String(data: d, encoding: .utf8) else {
            pendingDismiss[code] = declined || (pendingDismiss[code] ?? false)
            return
        }
        s.send(.string(str)) { _ in }
    }

    private func flushDismiss() {
        let todo = pendingDismiss
        pendingDismiss = [:]
        for (code, declined) in todo { dismissRemote(code, declined: declined) }
    }

    private static func invite(from d: [String: Any]?) -> Invite? {
        guard let d, let code = d["code"] as? String, let media = d["media"] as? [String: Any], let title = media["title"] as? String else { return nil }
        let from = d["from"] as? [String: Any]
        var avatar: UIImage?
        if let a = from?["avatar"] as? String, let data = Data(base64Encoded: a) { avatar = UIImage(data: data) }
        let expires = (d["expires"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date().addingTimeInterval(7200)
        return Invite(id: d["id"] as? String ?? code, code: code, fromID: from?["id"] as? String,
                      fromName: WatchParty.personName(from?["name"]) ?? L("朋友"), fromAvatar: avatar,
                      title: title, subtitle: media["subtitle"] as? String, poster: media["poster"] as? String, expires: expires,
                      path: media["path"] as? String, seriesPath: media["seriesPath"] as? String, key: d["key"] as? String, over: d["over"] as? Bool ?? false)
    }
}
