import SwiftUI
import UIKit

// MARK: - 与好友一起看：@ 邀请（用户要求 2026-12-18）
//
// · 详情页按住「播放」：那颗白色胶囊原地变成同样大小的输入框，前面固定一个「@」，后面输对方的用户名或电子邮件。
//   输着的时候停 0.45 秒就去认一下人（胶囊里右边一行小字：对方的姓名 / 找不到 / 这是你）。
//   按发送：还没有房间就先悄悄建一个，发出邀请；成了胶囊变回「播放」、打开等候室；不成胶囊左右抖一下，小字换成原因。
//   右边那颗圆钮：没输东西时是 ×（变回「播放」），输了是发送。输入框空着收起键盘也变回去。
// · 等候室、播放器里的一起看面板里也有一条同样的输入框（玻璃底）：再邀请别人。
// · 被邀请的人：App 在前台时连着收件箱（watch.cuven.us/v1/inbox/ws），有人邀请就从顶上弹出一张卡：谁、哪部片、「加入」「×」；
//   往上一推先收起来（下次打开 App 还会出来）；没开着的下次打开时补上（2 小时内有效）。账户服务另外发一封邀请邮件。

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
            TextField("", text: $text, prompt: Text("用户名或电子邮件").foregroundStyle(faint))
                .font(.headline)
                .foregroundStyle(ink)
                .tint(ink)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .focused($focused)
                .onSubmit { Task { await submit() } }
                .accessibilityLabel("邀请好友，输入对方的用户名或电子邮件")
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
                .accessibilityLabel("找到了：\(name)")
            case .notFound:
                Text("找不到").foregroundStyle(faint)
            case .me:
                Text("这是你").foregroundStyle(faint)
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
        .accessibilityLabel(empty ? (idle ? "发送邀请" : "取消邀请") : "发送邀请")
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
            fail("不能邀请自己")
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
        let fromName: String
        let fromAvatar: UIImage?
        let title: String
        let subtitle: String?
        let poster: String?
        let expires: Date
    }

    /// 还有效的邀请（新的在前）
    private(set) var invites: [Invite] = []
    /// 顶上那张卡是哪一条
    private(set) var shown: Invite?

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let session = URLSession(configuration: .default)
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var gen = 0
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var started = false
    /// 这次打开 App 里往上推掉的：先不再弹（下次打开还会出来）
    @ObservationIgnored private var snoozed: Set<String> = []
    /// 这次打开 App 里已经加入 / 回绝的：重连时服务器补发的列表里再有也不弹（收起的消息可能还没送到）
    @ObservationIgnored private var handled: Set<String> = []
    /// 断着时要收起的（房间码 → 是不是回绝）：连上就补发（以前断着时直接丢了，重连后那张卡又弹出来）
    @ObservationIgnored private var pendingDismiss: [String: Bool] = [:]
    /// 这条连接什么时候连上的：连稳了（≥60 秒）才把重试的间隔清零
    @ObservationIgnored private var connectedAt: Date?
    /// 顶上那张卡过一会儿自己收起（还在「一起看邀请」里）
    @ObservationIgnored private var autoHide: Task<Void, Never>?
    /// 进过房间的那几条（离开时放回「一起看邀请」用）
    @ObservationIgnored private var joinedCards: [String: Invite] = [:]
    /// 离开以后放回来的：服务器那边已经收起了（重连时补发的列表里没有），这里接着留着
    @ObservationIgnored private var restored: [String: Invite] = [:]

    private init() {}

    /// 登录着就调（换了账户再调一次）：前台时连着，退到后台断开（后台收不到，靠下次打开时补上和邮件）
    func start(model: AppModel) {
        self.model = model
        guard !started else {
            // 换了账户：断开、清掉上一个账户的，按新账户重新连
            disconnect()
            clear()
            if UIApplication.shared.applicationState == .active { connect() }
            return
        }
        started = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.connect() }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.disconnect() }
        }
        if UIApplication.shared.applicationState == .active { connect() }
    }

    private func connect() {
        guard !DemoData.enabled, socket == nil else { return }
        gen += 1
        let g = gen
        retryTask?.cancel()
        Task {
            // 没登录（或者登录过期）：不连，下次回到前台再看
            guard case .success(let token) = await TokenBroker.shared.token() else { return }
            guard g == self.gen, self.socket == nil, UIApplication.shared.applicationState != .background else { return }
            var r = URLRequest(url: WatchParty.base.appendingPathComponent("v1/inbox/ws"))
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            // WebSocket 的这个时限是「多久没收到东西就断」：以前 20 秒、心跳却 25 秒一次，
            // 连上收到列表以后没人邀请就 20 秒超时、5 秒后重连——线上每 27 秒左右断一次，邀请在空档里会晚到、没有提示。
            // 现在心跳 15 秒（服务器直接回 pong），时限 60 秒
            r.timeoutInterval = 60
            let task = self.session.webSocketTask(with: r)
            self.socket = task
            self.connectedAt = nil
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
        snoozed = []
        handled = []
        pendingDismiss = [:]
        joinedCards = [:]
        restored = [:]
        failures = 0
        setShown(nil)
    }

    private func disconnect() {
        gen += 1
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
                    self.pingTask?.cancel()
                    // 没登录 / 令牌失效（4xx）：不重试；网络断了：过一会儿再连（5、10、20、40、60 秒）
                    if let http = task.response as? HTTPURLResponse, (400..<500).contains(http.statusCode) { return }
                    self.failures += 1
                    let delay = min(60, 5 * pow(2, Double(min(self.failures, 5) - 1)))
                    self.retryTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(delay))
                        guard let self, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                        self.connect()
                    }
                }
            }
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
            pickBanner(announce: false)
        case "invite":
            guard let inv = Self.invite(from: o["invite"] as? [String: Any]) else { return }
            // 同一个房间又邀请了一次：当新的看
            handled.remove(inv.code)
            invites.removeAll { $0.code == inv.code }
            invites.insert(inv, at: 0)
            snoozed.remove(inv.code)
            pickBanner(announce: true)
        case "removed":
            guard let code = o["code"] as? String else { return }
            restored.removeValue(forKey: code)
            invites.removeAll { $0.code == code }
            if shown?.code == code { setShown(nil) }
        default:
            break
        }
    }

    /// 顶上那张卡放哪一条：最新的、没推掉的、不是自己正在的那个房间的
    private func pickBanner(announce: Bool) {
        let mine = WatchParty.shared.code
        let next = invites.first { !snoozed.contains($0.code) && $0.code != mine && $0.expires > Date() }
        guard let next else {
            setShown(nil)
            return
        }
        guard shown?.code != next.code else { return }
        setShown(next)
        if announce {
            Haptics.success()
            UIAccessibility.post(notification: .announcement, argument: "\(next.fromName) 邀请你一起看《\(next.title)》")
        }
    }

    private func setShown(_ inv: Invite?) {
        shown = inv
        WatchBanner.shared.update()
        // 像系统的通知横幅：过一会儿自己收起（还在「我的 › 一起看邀请」里，邮件也发了）。旁白开着时不收，留够时间
        autoHide?.cancel()
        guard let inv, !UIAccessibility.isVoiceOverRunning else { return }
        autoHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, self.shown?.code == inv.code else { return }
            self.snooze(inv)
        }
    }

    /// 「加入」：先进房间；进去了（房间说欢迎）才把这个账户所有设备上的这条收起（WatchParty 调 joined）——
    /// 以前一点就收，加入没成就再也找不回来
    func accept(_ inv: Invite) {
        snoozed.insert(inv.code)
        setShown(nil)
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
        if shown?.code == code { setShown(nil) }
    }

    /// ×：不去了（所有设备上都收起来；房间里会看到「某某 这次来不了」）
    func decline(_ inv: Invite) {
        handled.insert(inv.code)
        dismissRemote(inv.code, declined: true)
        invites.removeAll { $0.code == inv.code }
        setShown(nil)
        pickBanner(announce: false)
    }

    /// 离开了还在进行的一起看（关掉播放器、点了「离开」）：这条邀请放回「一起看邀请」，想回去还能回去（这台设备上；过期了就不放）。
    /// 以前进去时就收起了，离开以后再也找不到
    func restore(code: String) {
        guard let inv = joinedCards.removeValue(forKey: code), inv.expires > Date() else { return }
        handled.remove(code)
        restored[code] = inv
        invites.removeAll { $0.code == code }
        invites.insert(inv, at: 0)
        // 自己刚离开的：不从顶上弹出来
        snoozed.insert(code)
    }

    /// 这个房间进不去了（没有了、结束了、过期了）：这条邀请拿掉（以前一直留在列表里，点一次失败一次）
    func drop(code: String) {
        handled.insert(code)
        restored.removeValue(forKey: code)
        joinedCards.removeValue(forKey: code)
        dismissRemote(code, declined: false)
        invites.removeAll { $0.code == code }
        if shown?.code == code { setShown(nil) }
    }

    /// 正在问「离开现在的一起看？」：先别自己收起
    func holdBanner() { autoHide?.cancel() }

    /// 往上推：先收起来（这次打开 App 里不再弹；「我的 › 加入一起看」里还能看到）
    func snooze(_ inv: Invite) {
        snoozed.insert(inv.code)
        setShown(nil)
        pickBanner(announce: false)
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
        return Invite(id: d["id"] as? String ?? code, code: code, fromName: from?["name"] as? String ?? "朋友", fromAvatar: avatar,
                      title: title, subtitle: media["subtitle"] as? String, poster: media["poster"] as? String, expires: expires)
    }
}

// MARK: - 顶上弹出的邀请卡

/// 单独一个透明窗口（在播放器、弹层上面也看得到）：只有那张卡接手势；方向跟着底下那一层走
@MainActor
final class WatchBanner {
    static let shared = WatchBanner()
    private var window: WatchOverlayWindow?
    private var rect: CGRect = .zero
    private var hideTask: Task<Void, Never>?

    func setRect(_ r: CGRect?) { rect = r ?? .zero }

    func update() {
        if WatchInboxStore.shared.shown != nil {
            hideTask?.cancel()
            show()
        } else {
            // 等卡片滑出去再拿掉窗口
            hideTask?.cancel()
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, WatchInboxStore.shared.shown == nil else { return }
                self.window?.isHidden = true
                self.window = nil
                self.rect = .zero
            }
        }
    }

    private func show() {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let w = WatchOverlayWindow(windowScene: scene)
        // 在一起看那一层（.normal + 1）上面，系统提醒和加载画面下面
        w.windowLevel = .normal + 2
        w.backgroundColor = .clear
        w.overrideUserInterfaceStyle = .dark
        w.hitRects = { [weak self] in self.map { [$0.rect] } ?? [] }
        let host = FollowingHostingController(rootView: WatchInviteBannerView())
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }
}

/// 方向、状态栏都跟着底下那一层（主页竖着、播放器横着……），自己不另说一套
final class FollowingHostingController<Content: View>: UIHostingController<Content> {
    private var below: UIViewController? {
        guard let top = UIApplication.topViewController(), top !== self else { return nil }
        return top
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { below?.supportedInterfaceOrientations ?? .allButUpsideDown }
    override var prefersStatusBarHidden: Bool { below?.prefersStatusBarHidden ?? false }
    override var preferredStatusBarStyle: UIStatusBarStyle { below?.preferredStatusBarStyle ?? .lightContent }
}

struct WatchInviteBannerView: View {
    private var inbox: WatchInboxStore { WatchInboxStore.shared }
    @State private var drag: CGFloat = 0
    /// 已经在另一个一起看里时点了「加入」：先问一句
    @State private var confirmSwitch: WatchInboxStore.Invite?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if let inv = inbox.shown {
                card(inv)
                    .id(inv.code)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? Animation.easeInOut(duration: 0.2) : Animation.snappy(duration: 0.42), value: inbox.shown?.code)
        .alert("离开现在的一起看？", isPresented: Binding(get: { confirmSwitch != nil }, set: { if !$0 { confirmSwitch = nil } }), presenting: confirmSwitch) { inv in
            Button("加入") { inbox.accept(inv) }
            // 不加入：这张卡收起来（还在「一起看邀请」里）。以前取消以后卡片一直挂在顶上（自动收起已经停了）
            Button("取消", role: .cancel) { inbox.snooze(inv) }
        } message: { _ in
            Text("加入这个邀请会离开你现在的一起看，其他人会继续观看。")
        }
    }

    /// 已经在别的一起看里（正在看或者在等候室）：先问；以前直接悄悄离开了原来那个
    private func tapJoin(_ inv: WatchInboxStore.Invite) {
        let party = WatchParty.shared
        if party.inRoom, party.code != inv.code {
            inbox.holdBanner()
            confirmSwitch = inv
        } else {
            inbox.accept(inv)
        }
    }

    private func card(_ inv: WatchInboxStore.Invite) -> some View {
        HStack(spacing: 12) {
            WatchAvatar(image: inv.fromAvatar, size: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(inv.fromName) 邀请你一起看")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("《\(inv.title)》" + (inv.subtitle.map { " · " + $0 } ?? ""))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { tapJoin(inv) } label: {
                Text("加入")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 34)
                    .background(Color.white, in: Capsule())
                    // 画出来 34 点高，按得到的有 44 点
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("加入\(inv.fromName)的一起看")
            Button { inbox.decline(inv) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.12), in: Circle())
                    // 画出来 30 点，按得到的有 44 点（离「加入」也远一点，免得按错）
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("拒绝")
        }
        .foregroundStyle(.white)
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 5)
        .frame(maxWidth: 520)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .offset(y: min(0, drag))
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { drag = $0.translation.height }
                .onEnded { v in
                    if v.translation.height < -28 { inbox.snooze(inv) }
                    withAnimation(.snappy) { drag = 0 }
                }
        )
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WatchBanner.shared.setRect($0) }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "稍后再说") { inbox.snooze(inv) }
    }
}
