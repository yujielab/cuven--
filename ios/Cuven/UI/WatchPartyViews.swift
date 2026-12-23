import SwiftUI
import UIKit
import DistortionWavesKit

// MARK: - 与好友一起看：界面（同步引擎在 Core/WatchParty.swift）
//
// · 等候室（WatchLobby）：从最上面那一层弹出的表单。详情页长按「播放」@ 邀请、邀请链接、账户页「一起看邀请」都走这里。
//   发起：@ 邀请 → 谁进来了、谁还在等 → 「开始播放」（自己看过一部分：「从 12:34 继续」/「从头开始」）；也可以发邀请链接。
//   不给人看房间码（用户要求「移除房间号概念，用户不需要知道」）：房间码只在链接里、程序里用。
//   被邀请：先看是什么房间（谁邀请的、哪部片、谁已经在）→「加入」→ 房间已经开始就直接进播放器跟上，没开始就在这里等。
//   加入页（用户要求 2026-12-20「参考UI/UX以改进 加入一起看 sheet」，参照 Libraries.dev 波纹演示里 USDC 那张 sheet）：
//   白底、右上灰色圆叉、正中一个圆图标、小灰字、大片名、浅灰明细卡（细线分隔）、黑色大胶囊「加入」；
//   加入成功后 Distortion waves（.center · 圆角 48 · mono，参数照用户给的不改）从图标扩开，图标原地变成绿勾，按钮换成「进入等候室」。
//   收到的邀请（弹出来的、账户页里的）点「加入」也走这一页：直接从「正在加入」开始。
//   用户反馈 2026-12-20「build 892 没有看到效果」后：房间已经在放时也先留在这一页把波纹放完（按钮是「跟上大家」，点了才进播放器）；
//   sheet 还在往上升的时候不放，等它升好（出现 0.5 秒后）再放。
//   在房间里时不能下滑关掉（免得一滑就悄悄离开了）：左上「离开」/「结束」。
// · 播放器上那一层（WatchOverlay）：单独一个透明窗口，只有胶囊和面板接手势，别的地方点下去还是播放器的。
//   顶上正中一颗胶囊（头像叠在一起、人数、聊天未读），一会儿没动静就变淡；下面是「某某暂停了」这类提示条、「等待 某某…」。
//   打开面板的是系统控件那一排里、3D 按钮旁边的「一起看」按钮（WatchChromeButton，用户要求做成系统播放控件）；
//   3D 打开、半折时系统控件不在，同样的按钮在 3D 顶上那一排、半折面板标签那一排（WatchPartyControl）；
//   面板（横着在右边，竖着在下半屏）：@ 邀请、谁在、聊天、离开 / 结束。画中画时不显示。

// MARK: 邀请链接

enum WatchLink {
    /// 房间码。一起看的邀请：cuven://watch/123456?key=…、落地页 https://watch.cuven.us/w/123456?key=…；
    /// 放的是分享的影片：cuven://share?key=…&w=123456、https://watch.cuven.us/s?key=…&w=123456（只分享影片、没有房间的不带 w）
    static func code(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        var raw: String?
        if isShare(url) {
            raw = item("w", url)
        } else if url.scheme == DeepLink.scheme, url.host == "watch" {
            raw = parts.first
        } else if url.host == WatchParty.base.host, parts.count >= 2, parts[0] == "w" {
            raw = parts[1]
        }
        guard let raw, raw.count == 6, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return raw
    }

    /// 链接里的钥匙：房间自己的（22 个字符），或者那一份分享的（长的）。放着分享的影片时，光有房间码进不去。老版本发出来的链接没有
    static func key(from url: URL) -> String? {
        guard let raw = item("key", url), raw.count == 22 || (50...260).contains(raw.count),
              raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else { return nil }
        return raw
    }

    /// 朋友分享的影片（带没带房间都算）：那一份的钥匙
    static func share(from url: URL) -> String? { isShare(url) ? key(from: url).flatMap { $0.count > 22 ? $0 : nil } : nil }

    /// 房间码和钥匙拼回完整的邀请链接（和后台给的同一个样子）
    static func url(code: String, key: String) -> URL? {
        var c = URLComponents(url: WatchParty.base, resolvingAgainstBaseURL: false)
        c?.path = key.count == 22 ? "/w/" + code : "/s"
        c?.queryItems = [URLQueryItem(name: "key", value: key)] + (key.count == 22 ? [] : [URLQueryItem(name: "w", value: code)])
        return c?.url
    }

    private static func isShare(_ url: URL) -> Bool {
        url.scheme == DeepLink.scheme && url.host == "share" || url.host == WatchParty.base.host && url.pathComponents.filter { $0 != "/" } == ["s"]
    }

    private static func item(_ name: String, _ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
}

// MARK: 等候室
//
// 用户要求 2026-12-18（Flighty「Passport」三张截图，「全新等待室设计参考」「忽略地图 等待室是 sheet」）：
// 等候室是一张从下面升起的白色 sheet——先停在七成高，往上拉满；里面照参考的样子：左上大标题、右上白色圆钮，
// 一排胶囊（从哪儿开始），一叠圆角卡片：浅灰的邀请卡（右边是这部片的海报斜着垫两张「票」，像参考里的护照和登机牌）、
// 深蓝渐变的「一起看通行证」（大数字：成员、邀请还有多久、影片）、红色的「在路上」（邀请了还没进来的人），
// 再下面是房间里的人；最下面钉着黑色的大胶囊「开始播放」。

@MainActor
enum WatchLobby {
    private static weak var controller: UIViewController?

    static var isShowing: Bool { controller?.presentingViewController != nil }
    /// 开着、而且不是正在收下去
    static var isUp: Bool {
        guard let c = controller, c.presentingViewController != nil else { return false }
        return !c.isBeingDismissed
    }

    /// invite：邀请链接里的房间（先看是什么房间再加入）；entry：收到的邀请（账户页「一起看邀请」）；
    /// joining：正在加入的那个邀请：加入页从「正在加入」开始，加入成功时放波纹；
    /// review：收到的邀请（offer）：加入页先照邀请里的显示（谁、哪部片），同时查房间补上「已加入」「状态」
    static func present(invite: String? = nil, entry: Bool = false, joining: WatchJoinTicket? = nil,
                        review: WatchJoinTicket? = nil, attempt: Int = 0) {
        if let c = controller, c.presentingViewController != nil, !c.isBeingDismissed { return }
        // 冷启动从邀请链接进来：窗口还没好，等一下再弹
        guard let top = UIApplication.topViewController(), top.viewIfLoaded?.window != nil, !top.isBeingDismissed else {
            guard attempt < 15 else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                present(invite: invite, entry: entry, joining: joining, review: review, attempt: attempt + 1)
            }
            return
        }
        let host = UIHostingController(rootView: WatchLobbyView(inviteCode: invite, entry: entry, joining: joining, review: review))
        // iPhone 是从下面升起的 sheet；iPad 是居中的卡片；横放（高度紧）时铺满，和以前一样
        host.modalPresentationStyle = .formSheet
        // 参考是白色的卡片（App 别处是深色的）
        host.overrideUserInterfaceStyle = .light
        // 等候室、正在加入时不能下滑关掉；播放器上升起的邀请可以
        host.isModalInPresentation = WatchParty.shared.inRoom && WatchParty.shared.phase != .watching
        if let sheet = host.sheetPresentationController {
            let rest = UISheetPresentationController.Detent.Identifier("lobby")
            sheet.detents = [.custom(identifier: rest) { ctx in ctx.maximumDetentValue * 0.7 }, .large()]
            sheet.selectedDetentIdentifier = rest
            sheet.prefersGrabberVisible = false
            // 和加入页波纹的圆角（48）一样：波纹留在边上的颜色顺着 sheet 的圆角走
            sheet.preferredCornerRadius = 48
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
        // 在房间里往下滑：问要不要离开（以前只是弹一下，不说为什么）
        host.presentationController?.delegate = LobbySheetDelegate.shared
        controller = host
        top.present(host, animated: true)
    }

    /// 收到的邀请：从下面升起加入页（用户 2026-12-20「移除顶部弹窗 仅sheet」，以前从顶上弹一张卡）。
    /// 一起看的 sheet 已经开着、或者就在这个房间里：不升起，返回 false（这条留在「一起看邀请」里）
    @discardableResult
    static func offer(_ t: WatchJoinTicket, model: AppModel) -> Bool {
        let party = WatchParty.shared
        guard !isUp, !(party.inRoom && party.code == t.code) else { return false }
        party.prepareOffer(model: model)
        present(invite: t.code, review: t)
        return true
    }

    static func dismiss(then: (() -> Void)? = nil) {
        guard let c = controller, let presenter = c.presentingViewController else {
            controller = nil
            then?()
            return
        }
        // 还在往上升 / 已经在收：等这一下做完再说（升的过程中收，UIKit 会直接不理——房间开播了播放器却不开）
        if (c.isBeingPresented || c.isBeingDismissed), let tc = c.transitionCoordinator {
            tc.animate(alongsideTransition: nil) { _ in dismiss(then: then) }
            return
        }
        // 从下面那一层收：连同这张 sheet 上面弹着的（分享面板、确认框）一起收。
        // 以前对着 sheet 自己调 dismiss：上面弹着东西时只收掉那个，sheet 留着，而且再也关不掉
        presenter.dismiss(animated: true) {
            if controller === c { controller = nil }
            then?()
            // sheet 开着时到的邀请：收好以后再升起
            WatchInboxStore.shared.sheetClosed()
        }
    }

    /// 输入框点开了：拉到最高，键盘不挡输入框
    static func expand() {
        guard let sheet = controller?.sheetPresentationController, sheet.selectedDetentIdentifier != .large else { return }
        sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }

    /// 在房间里：不能下滑关掉
    static func lock(_ on: Bool) {
        controller?.isModalInPresentation = on
    }
}

/// 在房间里（不能下滑关掉）往下滑了：让等候室问一句「离开这次一起看？」
@MainActor
private final class LobbySheetDelegate: NSObject, UIAdaptivePresentationControllerDelegate {
    static let shared = LobbySheetDelegate()
    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        NotificationCenter.default.post(name: WatchLobby.askLeave, object: nil)
    }

    /// 往下滑收掉了（不在房间里时）：sheet 开着时到的邀请这时再升起
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        WatchInboxStore.shared.sheetClosed()
    }
}

extension WatchLobby {
    static let askLeave = Notification.Name("cuven.watch.lobby.askLeave")
}

struct WatchLobbyView: View {
    let inviteCode: String?
    let entry: Bool

    @State private var infoError: String?
    @State private var loadingInfo = false
    @State private var confirmEnd = false
    /// 往下滑了（在房间里）：问要不要离开
    @State private var askLeave = false
    /// 正在另一个一起看里、在加入页点了「加入」：先问
    @State private var askSwitch: WatchJoinTicket?
    /// 邀请链接里的房间（开着时又点开了别的邀请链接会换成那一个）
    @State private var linkCode: String?
    /// 有上次看到的位置时：从那儿接着（true）还是从头
    @State private var fromResume = true

    // 加入页
    /// 加入页上是哪个邀请：邀请链接查到房间后就有；收到的邀请点「加入」时有。进了等候室就清掉
    @State private var ticket: WatchJoinTicket?
    @State private var step: JoinStep
    /// 图标在波纹里的位置（波纹从这里扩开）
    @State private var iconFrame = CGRect.zero
    @State private var joinHeight: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    @State private var mainPressed = false
    @State private var closePressed = false
    /// 「这次来不了」（只在收到的邀请上）按下
    @State private var declinePressed = false
    /// 波纹放完了（边上的颜色、小点都没了）：看不见的那一面上的转圈停掉，不白白每帧重画
    @State private var waveSettled = false
    /// sheet 升好了（出现 0.5 秒以后）：房间在 sheet 往上升的时候就连上了的话，波纹等它升好再放，不在半路放掉一截
    @State private var sheetUp = false
    /// iPhone Duo 折起（或展开横拿）：侧边那一列在哪边、多宽（没有是 nil / 0）。sheet 连同那一列铺满整个宽，
    /// 内容按整个宽排、居中，波纹沿着 sheet 真正的边走（用户 2026-12-20 截图「没有适配iPhone Duo」：
    /// 以前按安全区排，那一列让出来的地方空着，图标、片名、明细卡、按钮都偏到一边）
    @State private var columnEdge: HorizontalEdge?
    @State private var columnWidth: CGFloat = 0
    /// sheet 的顶边在屏幕上的位置：拉到最高时顶边到了侧边那一列的时间、信号旁边，右上角的叉 / 菜单要让开那一列
    @State private var sheetTop: CGFloat = .greatestFiniteMagnitude
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    private var party: WatchParty { WatchParty.shared }

    init(inviteCode: String?, entry: Bool, joining: WatchJoinTicket? = nil, review: WatchJoinTicket? = nil) {
        self.inviteCode = inviteCode
        self.entry = entry
        _ticket = State(initialValue: joining ?? review)
        _step = State(initialValue: joining == nil ? .review : .joining)
        // 邀请链接打开的：一开始就是「正在查找房间…」（以前先闪一下「邀请 / 没有邀请」）；
        // 收到的邀请（review）一开始就照邀请里的显示，不转圈
        _loadingInfo = State(initialValue: inviteCode != nil && review == nil)
        _linkCode = State(initialValue: inviteCode)
        let c = Self.windowColumn
        _columnEdge = State(initialValue: c?.edge)
        _columnWidth = State(initialValue: c?.width ?? 0)
    }

    /// 窗口的侧边那一列（iPhone Duo 折起 / 展开横拿）：在哪边、多宽；别的机型是 nil
    private static var windowColumn: (edge: HorizontalEdge, width: CGFloat)? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let i = scene?.keyWindow?.safeAreaInsets, DuoLayout.hasSideColumn(leading: i.left, trailing: i.right) else { return nil }
        return i.right > i.left ? (.trailing, i.right) : (.leading, i.left)
    }

    /// 窗口顶上的安全区（侧边那一列的状态栏在它下面这一段：系统返回钮在往下 172 点处）
    private static var windowTop: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow?.safeAreaInsets.top ?? 0
    }

    /// 右上角的叉 / 菜单往里让多少：侧边那一列在右边、sheet 拉到最高（顶边到了那一列的时间、信号旁边）时让开一列宽；
    /// 平时（升到 70%，顶边在状态栏下面）贴着 sheet 的右上角
    private var cornerInset: CGFloat {
        guard columnEdge == .trailing, sheetTop < Self.windowTop + 160 else { return 0 }
        return columnWidth
    }

    /// 侧边那一列在左边时同理：拉到最高时大标题让开那一列
    private var leadInset: CGFloat {
        guard columnEdge == .leading, sheetTop < Self.windowTop + 160 else { return 0 }
        return columnWidth
    }

    var body: some View {
        content
            .ignoresSafeArea(.container, edges: columnEdge == .trailing ? .trailing : (columnEdge == .leading ? .leading : []))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(uiColor: .systemBackground))
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY.rounded() } action: { sheetTop = $0 }
            // 转向、折起 / 展开：重新看有没有侧边那一列
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                let c = Self.windowColumn
                columnEdge = c?.edge
                columnWidth = c?.width ?? 0
            }
            .task {
                if let inviteCode { await load(inviteCode) }
            }
            .onAppear { joinAppeared() }
            .onChange(of: party.phase) { _, now in
                WatchLobby.lock(now == .joining || now == .lobby)
                joinPhaseChanged(now)
            }
            .onChange(of: party.lobbyJoin?.code) { _, _ in adoptJoin() }
            .onChange(of: party.lobbyInvite) { _, _ in adoptInvite() }
            .onChange(of: party.crossInvite?.code) { _, _ in crossChanged() }
            .confirmationDialog(L("结束这次一起看？"), isPresented: $confirmEnd, titleVisibility: .visible) {
                Button(L("结束一起看"), role: .destructive) {
                    party.endForAll()
                    WatchLobby.dismiss()
                }
                Button(L("只有我离开")) {
                    party.leave()
                    WatchLobby.dismiss()
                }
            } message: {
                Text(L("如果只有你离开，已加入的人会留下；如果结束一起看，所有人都会退出。"))
            }
            .confirmationDialog(party.aloneHost ? L("结束这次一起看？") : L("离开这次一起看？"), isPresented: $askLeave, titleVisibility: .visible) {
                Button(party.aloneHost ? L("结束一起看") : L("离开"), role: .destructive) {
                    party.leave()
                    WatchLobby.dismiss()
                }
            } message: {
                // 发起人一个人：离开就是结束（还没来的人进不来了）；有别人在：他们接着看
                if party.aloneHost {
                    Text(L("还没加入的人将无法加入。"))
                } else if party.members.count > 1 {
                    Text(L("其他人会继续一起看。"))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: WatchLobby.askLeave)) { _ in
                guard party.inRoom else { return }
                if party.isHost && party.members.count > 1 { confirmEnd = true } else { askLeave = true }
            }
            .alert(switchTitle, isPresented: Binding(get: { askSwitch != nil }, set: { if !$0 { askSwitch = nil } }), presenting: askSwitch) { t in
                Button(L("加入")) { startJoin(t) }
                Button(t.cross ? L("留在这里") : L("取消"), role: .cancel) {}
            } message: { t in
                Text(t.cross ? L("TA 在自己的等候室里等你。加入会离开你现在的等候室。") : L("加入这个邀请会离开你现在的一起看。"))
            }
    }

    /// 问要不要离开现在这个房间：等的那个人也邀请了自己时，写是谁、哪一部
    private var switchTitle: String {
        guard let t = askSwitch, t.cross else { return L("离开现在的一起看？") }
        return L("\(t.host) 也邀请了你一起看《\(party.displayTitle(t.title, path: t.path, seriesPath: t.seriesPath))》")
    }

    /// 等的那个人也邀请了自己（两个人同时互相邀请）：问一句；TA 过来了、不等了就收起来
    private func crossChanged() {
        if let inv = party.crossInvite {
            var t = WatchJoinTicket(invite: inv)
            t.cross = true
            askSwitch = t
        } else if askSwitch?.cross == true {
            askSwitch = nil
        }
    }

    @ViewBuilder
    private var content: some View {
        if let ticket, showsJoin {
            joinSheet(ticket)
        } else {
            switch party.phase {
            case .joining:
                status(party.code == nil ? L("正在创建房间…") : L("正在加入…"))
            case .lobby:
                lobby
            case .watching:
                lobby
            case .idle:
                if let e = party.lastError {
                    failure(e)
                } else if loadingInfo {
                    status(L("正在查找房间…"))
                } else if let infoError {
                    failure(infoError)
                } else {
                    received
                }
            }
        }
    }

    /// 加入页还显示着吗（有 ticket 时）：出错了让给出错页；在等候室里要等点了「进入等候室」才换过去；
    /// 房间已经开始、直接进播放器（.watching）时留着这一页，跟着 sheet 一起收下去，不闪别的
    private var showsJoin: Bool {
        switch party.phase {
        case .idle: return party.lastError == nil
        case .joining, .watching: return true
        case .lobby: return step != .review
        }
    }

    // MARK: 大标题那一行

    private func header(_ title: String, share: Bool = false) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(.system(size: 40, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if share, let url = party.inviteURL {
                ShareLink(item: url, subject: Text(L("一起看《\(party.media.map { party.displayTitle($0) } ?? "")》")), message: Text(inviteMessage)) {
                    LobbyCircle(symbol: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("发送邀请链接"))
            }
            corner
        }
        .padding(.horizontal, 24)
        .padding(.trailing, cornerInset)
        .padding(.leading, leadInset)
        .animation(.smooth(duration: 0.25), value: cornerInset + leadInset)
        .padding(.top, 30)
        .padding(.bottom, 4)
    }

    /// 右上角：在房间里是「更多」（结束 / 离开）；别的时候是关闭
    @ViewBuilder
    private var corner: some View {
        switch party.phase {
        case .lobby:
            Menu {
                if party.isHost {
                    Button(role: .destructive) { endTapped() } label: {
                        Label(L("结束一起看"), systemImage: "xmark.circle")
                    }
                } else {
                    Button(role: .destructive) {
                        party.leave()
                        WatchLobby.dismiss()
                    } label: {
                        Label(L("离开"), systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } label: {
                LobbyCircle(symbol: "ellipsis")
            }
            .accessibilityLabel(L("更多"))
        case .joining:
            Button {
                party.leave()
                WatchLobby.dismiss()
            } label: {
                LobbyCircle(symbol: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("取消"))
        default:
            Button { WatchLobby.dismiss() } label: {
                LobbyCircle(symbol: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("关闭"))
        }
    }

    private func endTapped() {
        if party.members.count > 1 {
            confirmEnd = true
        } else {
            party.endForAll()
            WatchLobby.dismiss()
        }
    }

    // MARK: 状态

    private func status(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(L("一起看"))
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func failure(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            header(L("一起看"))
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "person.2.slash")
                    .font(.system(size: 34, weight: .regular))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.system(size: 19, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .lobbyCard()
            .padding(.horizontal, 16)
            Spacer(minLength: 0)
            VStack(spacing: 10) {
                if text == WatchParty.WatchError.network.errorDescription, let c = ticket?.code ?? linkCode {
                    LobbyCapsuleButton(title: L("重试"), symbol: nil) { retry(c) }
                }
                LobbyCapsuleButton(title: L("好"), symbol: nil) { WatchLobby.dismiss() }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    // MARK: 收到的邀请（账户页「一起看邀请」）

    private var received: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header(L("邀请", "list"))
                VStack(spacing: 14) {
                    if WatchInboxStore.shared.invites.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            LobbyTag(text: L("一起看"))
                            Text(L("没有邀请"))
                                .font(.system(size: 22, weight: .semibold))
                            Text(L("好友在影片详情页按住「播放」并输入你的用户名或电子邮件后，邀请会显示在这里。"))
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .lobbyCard()
                    } else {
                        ForEach(WatchInboxStore.shared.invites) { inv in
                            HStack(spacing: 14) {
                                WatchAvatar(image: inv.fromAvatar, size: 46)
                                VStack(alignment: .leading, spacing: 2) {
                                    // 散场了、分享还有效的：点开就是那部影片
                                    Text(inv.over ? L("\(inv.fromName) 分享的影片") : L("\(inv.fromName) 邀请你一起看"))
                                        .font(.system(size: 17, weight: .semibold))
                                        .lineLimit(1)
                                    Text(L("《\(WatchInboxStore.shared.displayTitle(inv))》", "title"))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Button { acceptInvite(inv) } label: {
                                    Text(inv.over ? L("打开") : L("加入"))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 18)
                                        .frame(minHeight: 38)
                                        .background(Color.black, in: Capsule())
                                        // 画出来 38 点高，按得到的有 44 点
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(PressableStyle(scale: 0.95))
                                .accessibilityLabel(inv.over ? L("打开《\(WatchInboxStore.shared.displayTitle(inv))》") : L("加入\(inv.fromName)的一起看"))
                            }
                            .lobbyCard(padding: 16)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    /// 出错页上点了「重试」（连不上）：再加入一次；有加入页的话回到「正在加入」
    private func retry(_ c: String) {
        // 邀请链接查房间时连不上：再查一次（回到确认页，不直接加入）
        guard ticket != nil else {
            Task { await load(c) }
            return
        }
        guard let model = party.model else { return }
        step = .joining
        party.join(code: c, model: model)
        if party.phase == .joining { party.holdJoin = true }
    }

    /// 开着这张 sheet（收到的邀请、出错页）时点开了另一个邀请链接：换成那个邀请的确认页（以前链接被忽略）
    private func adoptInvite() {
        guard let c = party.lobbyInvite else { return }
        party.lobbyInvite = nil
        guard c != party.code else { return }
        // 开着的是自己的等候室：查到是什么房间以后，问一句要不要离开现在这个（以前点了链接没有反应）
        if party.phase == .joining || party.phase == .lobby {
            Task {
                switch await party.info(code: c) {
                case .success(let i): askSwitch = WatchJoinTicket(info: i)
                case .failure(let e): party.toast(e.errorDescription ?? L("无法连接一起看。请检查网络连接后重试。"))
                }
            }
            return
        }
        withAnimation(.smooth(duration: 0.3)) {
            ticket = nil
            step = .review
            linkCode = c
        }
        Task { await load(c) }
    }

    private func load(_ c: String) async {
        let had = ticket != nil
        loadingInfo = !had
        infoError = nil
        let r = await party.info(code: c)
        loadingInfo = false
        switch r {
        case .success(let i):
            if ticket == nil {
                var t = WatchJoinTicket(info: i)
                t.back = party.isReturning(c)
                ticket = t
                step = .review
            } else if var t = ticket, t.code == i.code, step == .review {
                // 收到的邀请先照邀请里的显示：查到房间以后补上「已加入」「状态」两行
                t.members = i.members
                t.started = i.started
                withAnimation(.smooth(duration: 0.3)) { ticket = t }
            }
        case .failure(let e):
            // 散场了，可是链接里带着那一份分享：直接打开那部影片
            if ticket == nil, [.ended, .expired, .notFound].contains(e), let key = party.shareKey(of: c) {
                party.forgetRoom(c)
                WatchLobby.dismiss { SharedFilm.shared.open(key, model: party.model) }
                return
            }
            infoError = e.errorDescription
            // 刚离开的那个房间没了：详情页上的「回到一起看」也收掉
            if [.ended, .expired, .notFound].contains(e) { party.forgetRoom(c) }
            // 收到的邀请先显示着、房间却已经没有了（结束、过期）：换成出错页，这条邀请拿掉。连不上就先照邀请里的显示
            if had, step == .review, [.ended, .expired, .notFound].contains(e) {
                WatchInboxStore.shared.drop(code: c)
                withAnimation(.smooth(duration: 0.3)) { ticket = nil }
            }
        }
    }

    // MARK: 加入页（被邀请：先看是什么房间，点「加入」；加入成功放波纹）

    /// 波纹的坐标系：图标、叉、大按钮的位置都量在这里面（量位置的闭包不在主线程的隔离里，所以 nonisolated）
    nonisolated private static let joinSpace = "watch-join"

    /// 用户要求 2026-12-20：Libraries.dev 的 Distortion waves，配置照给的原样用（在 Libraries.dev Studio 里手调的），只换两面的内容。
    /// 两面都是不透明的白底，里面不放 UIKit 撑着的视图和材质（滚动视图、系统转圈、菜单、毛玻璃），着色器才能把它们整个带过去。
    /// 按钮：波纹走的那几秒里两面都不接手势，所以叉和大按钮只画在两面里，真正接手势的是盖在上面的那一层（joinPage(hit: true)）。
    private func joinSheet(_ t: WatchJoinTicket) -> some View {
        var style = DistortionWaveStyle.center
        style.cornerRadius = 48   // your sheet's corners
        style.palette = .mono
        return DistortionWave(isRevealed: step == .joined, source: iconFrame, style: style,
                              onLaunch: { _ in Haptics.success() }, onFinish: { waveSettled = step == .joined }) {
            joinPage(t, done: false)
        } revealed: {
            joinPage(t, done: true)
        }
        .coordinateSpace(.named(Self.joinSpace))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { joinHeight = $0 }
        // 接手势的一层：和看得见的那一面用同一份排版（字和图透明、三个按钮换成透明的真按钮），按钮画在哪儿就在哪儿点得到。
        // 以前是按量出来的坐标摆透明按钮：量的和摆的一对不上（用户 2026-12-20 iPhone Duo 折起时「加入无反应」），按钮就点不动
        .overlay { joinPage(t, done: false, hit: true) }
        // 铺到 sheet 的底边：波纹留在边上的颜色贴着 sheet 的边走；底下的安全区自己留（bottomInset）
        .ignoresSafeArea(.container, edges: .bottom)
    }

    /// 加入页的一面：done 是加入以后那一面（绿勾、「你已加入」、「进入等候室」）。两面排版一样，波纹扩开时图标原地换掉。
    /// hit：盖在上面接手势的那一层——排版一模一样，字和图透明、不接手势、不给旁白读，叉 / 大按钮 /「这次来不了」换成透明的真按钮
    private func joinPage(_ t: WatchJoinTicket, done: Bool, hit: Bool = false) -> some View {
        let m = JoinMetrics.of(joinHeight)
        return VStack(spacing: 0) {
            JoinIcon(done: done, size: m.icon)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.joinSpace)) } action: { r in
                    if !done, !hit { iconFrame = r }
                }
                .modifier(JoinGhost(on: hit))
                .padding(.top, m.top)
            Text(done ? L("你已加入") : (t.back ? L("回到一起看") : L("\(t.host) 邀请你一起看")))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.black.opacity(0.5))
                .lineLimit(1)
                .modifier(JoinGhost(on: hit))
                .padding(.top, m.gap)
            Text(party.displayTitle(t.title, path: t.path, seriesPath: t.seriesPath))
                .font(.system(size: m.title, weight: .bold))
                .foregroundStyle(Color.black)
                .multilineTextAlignment(.center)
                .lineLimit(m.tight ? 1 : 2)
                .minimumScaleFactor(0.6)
                .modifier(JoinGhost(on: hit))
                .padding(.top, 6)
            if let sub = t.subtitle, !sub.isEmpty, !m.tight {
                Text(L10n.t(sub))
                    .font(.system(size: 15))
                    .foregroundStyle(Color.black.opacity(0.5))
                    .lineLimit(1)
                    .modifier(JoinGhost(on: hit))
                    .padding(.top, 6)
            }
            Spacer(minLength: m.gap)
            joinDetails(t, done: done, row: m.row)
                .modifier(JoinGhost(on: hit))
            joinButton(t, done: done, height: m.button, hit: hit)
                .padding(.top, m.gap)
                .padding(.bottom, t.fromInbox ? 0 : bottomInset + m.bottom)
            if t.fromInbox {
                joinDecline(t, done: done, height: m.secondary, hit: hit)
                    .padding(.top, 4)
                    .padding(.bottom, bottomInset + max(0, m.bottom - 6))
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) { joinClose(done: done, hit: hit) }
        .background(hit ? Color.clear : Color.white)
        .accessibilityElement(children: .contain)
        // 看不见的那一面不给旁白读；接手势那一层只读三个按钮（字在看得见的那一面上读）
        .accessibilityHidden(hit ? false : done != (step == .joined))
    }

    /// 浅灰的明细卡（参照里 To / Onchain transaction / fees 那几行）：左边灰字、右边黑字、中间细线
    private func joinDetails(_ t: WatchJoinTicket, done: Bool, row: CGFloat) -> some View {
        let rows = joinRows(t, done: done)
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                if i > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(height: 1 / max(displayScale, 1))
                        .padding(.horizontal, 18)
                }
                HStack(spacing: 12) {
                    Text(r.label)
                        .foregroundStyle(Color.black.opacity(0.5))
                    Spacer(minLength: 12)
                    if let a = r.avatar {
                        WatchAvatar(image: a, size: 22)
                    }
                    Text(r.value)
                        .foregroundStyle(Color.black)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 16))
                .padding(.horizontal, 18)
                .frame(minHeight: row)
                .accessibilityElement(children: .combine)
            }
        }
        .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private struct JoinRow {
        let label: String
        let value: String
        var avatar: UIImage? = nil
    }

    /// 加入前：邀请里知道的（收到的邀请没有成员和状态，就只有邀请人）；加入后：房间里现在的样子
    private func joinRows(_ t: WatchJoinTicket, done: Bool) -> [JoinRow] {
        // 回到刚离开的那个房间：不写邀请人（可能就是自己）
        var rows = t.back ? [] : [JoinRow(label: L("邀请人"), value: t.host, avatar: t.hostAvatar)]
        if done {
            let names = party.members.map { $0.id == party.meID ? L("你") : party.displayName($0) }
            rows.append(JoinRow(label: L("已加入", "party"), value: names.isEmpty ? L("你") : Self.names(names)))
            rows.append(JoinRow(label: L("状态"), value: joinStatus))
        } else {
            if let members = t.members {
                rows.append(JoinRow(label: L("已加入", "party"), value: members.isEmpty ? L("你会是第一个") : Self.names(members)))
            }
            if let started = t.started {
                rows.append(JoinRow(label: L("状态"), value: started ? L("正在播放", "status") : L("还没开始")))
            }
        }
        return rows
    }

    /// 加入以后房间的状态（以前开始过就一直写「正在播放」，停着也是）
    private var joinStatus: String {
        let s = party.state
        if s.playing { return L("正在播放", "status") }
        guard party.started else { return L("等待开始") }
        return s.cause == "start" || s.cause == "media" ? L("正在准备", "status") : L("已暂停")
    }

    /// 黑色大胶囊（参照里的「Send」/「Done」）：加入 → 正在加入（转圈）→ 进入等候室。
    /// 两面里只是画出来的；hit 那一层是同样大小的透明真按钮（波纹走的时候、走完以前也接得住）
    private func joinButton(_ t: WatchJoinTicket, done: Bool, height: CGFloat, hit: Bool) -> some View {
        Group {
            if hit {
                Button { joinMainTapped(t) } label: {
                    Color.clear.contentShape(Capsule())
                }
                .buttonStyle(JoinPressReport(pressed: $mainPressed))
                .disabled(step == .joining)
                .accessibilityLabel(step == .joined ? doneTitle : (step == .joining ? L("正在加入") : L("加入")))
                .accessibilityHint(step == .review ? (t.started == true ? L("加入后跳到大家正在看的位置。") : L("加入后在等候室里一起开始。")) : "")
            } else {
                let joining = !done && step != .review
                HStack(spacing: 10) {
                    if joining && !waveSettled { JoinSpinner() }
                    Text(done ? doneTitle : (joining ? L("正在加入") : L("加入")))
                }
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(Color.black, in: Capsule())
                .scaleEffect(mainPressed && !reduceMotion ? 0.97 : 1)
                .brightness(mainPressed ? 0.12 : 0)
                .animation(DSMotion.press, value: mainPressed)
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    /// 大按钮下面的「这次来不了」（只在收到的邀请上）：回绝，房间里会看到「某某 这次来不了」（以前在顶上那张卡的「×」上）。
    /// 两面都留着这一行的位置（加入以后那一面上是空的），排版一样，波纹扩开时不跳；点了「加入」就淡掉。
    /// 两面里只是画出来的；hit 那一层是同样大小的透明真按钮，只在看邀请那一步接手势
    private func joinDecline(_ t: WatchJoinTicket, done: Bool, height: CGFloat, hit: Bool) -> some View {
        Group {
            if hit {
                Button { declineTapped(t) } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(JoinPressReport(pressed: $declinePressed))
                .allowsHitTesting(step == .review)
                .accessibilityHidden(step != .review)
                .accessibilityLabel(L("这次来不了"))
                .accessibilityHint(L("告诉\(t.host)你这次不加入。"))
            } else {
                Text(L("这次来不了"))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.black.opacity(0.5))
                    .opacity(!done && step == .review ? (declinePressed ? 0.45 : 1) : 0)
                    .animation(.smooth(duration: 0.25), value: step == .review)
                    .animation(DSMotion.press, value: declinePressed)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    /// 右上角的灰色圆叉（参照里那颗）。两面里只是画出来的（34 点）；hit 那一层是 44 点的透明真按钮，中心和画出来的对齐
    private func joinClose(done: Bool, hit: Bool) -> some View {
        Group {
            if hit {
                Button { joinCloseTapped() } label: {
                    Color.clear.contentShape(Circle())
                }
                .buttonStyle(JoinPressReport(pressed: $closePressed))
                .frame(width: 44, height: 44)
                .accessibilityLabel(step == .joined ? L("完成") : (step == .joining ? L("取消") : L("关闭")))
                .padding(.top, 13)
                .padding(.trailing, 13 + cornerInset)
            } else {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color.black.opacity(0.55))
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.06), in: Circle())
                    .scaleEffect(closePressed && !reduceMotion ? 0.88 : 1)
                    .animation(DSMotion.press, value: closePressed)
                    .padding(.top, 18)
                    .padding(.trailing, 18 + cornerInset)
                    .accessibilityHidden(true)
            }
        }
        .animation(.smooth(duration: 0.25), value: cornerInset)
    }

    /// 「这次来不了」：回绝这个邀请（所有设备上都收起；房间里会看到「某某 这次来不了」），收下 sheet
    private func declineTapped(_ t: WatchJoinTicket) {
        if let inv = WatchInboxStore.shared.invites.first(where: { $0.code == t.code }) {
            WatchInboxStore.shared.decline(inv)
        }
        Haptics.light()
        WatchLobby.dismiss()
    }

    private func joinMainTapped(_ t: WatchJoinTicket) {
        switch step {
        case .review:
            // 正在另一个一起看里：先问一句（和收到邀请时点「加入」一样；以前直接悄悄离开了原来那个）。里面只剩自己、也没有在等谁的不用问
            if party.inRoom, party.code != t.code, !(party.alone && party.invited.isEmpty) {
                askSwitch = t
                return
            }
            startJoin(t)
        case .joining:
            break
        case .joined:
            finishJoin()
        }
    }

    private func startJoin(_ t: WatchJoinTicket) {
        guard let model = party.model else { return }
        // 自己正在看的片子先停下（不然加入页、等候室底下还在出声）：以前只有顶上那张卡点「加入」时停
        PlayerCoordinator.shared.pauseForMaintenance()
        // 从自己的等候室里过去的（点了别的邀请链接、等的人也邀请了自己）：换成加入页
        ticket = t
        step = .joining
        party.join(code: t.code, model: model)
        if party.phase == .idle { step = .review }
        // 房间已经在放也先留在这一页放波纹（join 里先离开旧房间会清掉，所以在它后面设）
        if party.phase == .joining { party.holdJoin = true }
    }

    /// 加入以后那一面的大按钮：房间已经在放是「跟上大家」，没开始是「进入等候室」
    private var doneTitle: String {
        party.started || party.state.playing ? L("跟上大家") : L("进入等候室")
    }

    /// 加入以后点大按钮（或者右上角的叉）：房间已经在放就进播放器跟上大家，没开始就换成等候室
    private func finishJoin() {
        party.holdJoin = false
        if party.phase == .lobby, party.started || party.state.playing {
            party.start(from: 0)
        } else {
            enterLobby()
        }
    }

    private func joinCloseTapped() {
        switch step {
        case .review:
            WatchLobby.dismiss()
        case .joining:
            // 先回到加入前那一面，收下去的时候不闪别的页
            step = .review
            party.leave()
            WatchLobby.dismiss()
        case .joined:
            finishJoin()
        }
    }

    /// 收到的邀请（账户页列表里）点「加入」：换到加入页，从「正在加入」开始
    private func acceptInvite(_ inv: WatchInboxStore.Invite) {
        withAnimation(.smooth(duration: 0.3)) {
            ticket = WatchJoinTicket(invite: inv)
            step = .joining
        }
        WatchInboxStore.shared.accept(inv)
        // 没能开始加入（比如已经在这个房间里）：不停在转圈上
        if party.phase != .joining {
            ticket = nil
            step = .review
        } else {
            // 房间已经在放也先留在这一页放波纹
            party.holdJoin = true
        }
    }

    /// 开着这张 sheet 时在邀请弹窗上点了「加入」：换成加入页，从「正在加入」开始（房间已经在放也先留在这一页放波纹）
    private func adoptJoin() {
        guard let t = party.lobbyJoin else { return }
        party.lobbyJoin = nil
        guard party.phase == .joining else { return }
        withAnimation(.smooth(duration: 0.3)) {
            ticket = t
            step = .joining
        }
        party.holdJoin = true
    }

    /// 收起加入页、换成等候室（step 留着不动：要是这时改回去，正在淡出的这一页上波纹会倒着收回来）
    private func enterLobby() {
        party.holdJoin = false
        withAnimation(.smooth(duration: 0.35)) {
            ticket = nil
        }
    }

    /// 加入成功（进了等候室）就放波纹；失败、被结束就回到加入前
    private func joinPhaseChanged(_ now: WatchParty.Phase) {
        guard ticket != nil else { return }
        switch now {
        case .lobby where step == .joining:
            // sheet 还在往上升：等它升好再放（joinAppeared 到时候补上）
            guard sheetUp else { return }
            waveSettled = false
            step = .joined
            UIAccessibility.post(notification: .announcement, argument: L("已加入", "party"))
        case .idle:
            // 出错 / 被结束时出错页会盖上来；自己取消时 sheet 正在收下去：都停在加入前那一面，不闪别的页
            step = .review
        default:
            break
        }
    }

    /// sheet 出现 0.5 秒（升好了）以后才放波纹：弹出来的邀请点了「加入」才打开这张 sheet，房间常常在它往上升的时候就连上了，
    /// 那时先不放（joinPhaseChanged 等着），升好了在这里补上；出错了也在这里补上
    private func joinAppeared() {
        guard !sheetUp else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            sheetUp = true
            guard ticket != nil, step == .joining else { return }
            switch party.phase {
            case .lobby: joinPhaseChanged(.lobby)
            case .idle: joinPhaseChanged(.idle)
            default: break
            }
        }
    }

    // MARK: 等候室

    private var lobby: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(L("一起看"), share: true)
                    startPills
                        .padding(.horizontal, 20)
                    VStack(spacing: 14) {
                        inviteCard
                        LobbyPassCard(stats: passStats, film: party.media, share: party.inviteURL.map { ($0, inviteMessage) },
                                      action: (L("全部成员"), { withAnimation(.snappy) { proxy.scrollTo("members", anchor: .top) } }))
                        // 放的是自己分享的：多久有效就在这儿改（朋友分享来的、片库里的没有）
                        if let one = ExternalShare.shared.playing { LobbyShareTerm(one: one).padding(.horizontal, 4) }
                        if !party.invited.isEmpty { onTheWay }
                        members
                            .id("members")
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .safeAreaInset(edge: .bottom) {
                bottomBar(caption: lobbyCaption) {
                    LobbyCapsuleButton(title: startTitle, symbol: "play.fill") { startTapped() }
                        .disabled(!party.connected)
                        .opacity(party.connected ? 1 : 0.4)
                        .animation(.easeInOut(duration: 0.2), value: party.connected)
                }
            }
            .overlay(alignment: .top) { lobbyToast }
            .animation(reduceMotion ? Animation.easeInOut(duration: 0.2) : Animation.snappy(duration: 0.32), value: party.toasts)
        }
        // 重开 App 又回到自己的房间：还没问过我分享了哪些，不知道放着的是不是自己的
        .task { if ExternalShare.shared.isEntered, ExternalShare.shared.sent == nil { await ExternalShare.shared.refresh() } }
    }

    /// 等候室底下那一行（以前大家已经开始了也写「任何人都可以开始」）
    private var lobbyCaption: String {
        let started = party.started || party.state.playing
        if !party.connected { return started ? L("正在重新连接…连上以后就能跟上大家。") : L("正在重新连接…连上以后才能开始。") }
        if started { return L("大家已经开始了。") }
        return party.isHost ? L("开始后，所有人准备好时会同时播放。") : L("任何人都可以开始。开始后，所有人准备好时会同时播放。")
    }

    /// 房间里的动静（谁加入了、谁离开了、谁这次来不了）：等候室顶上也显示一下（以前只在播放器里显示，等候室里看不到）
    @ViewBuilder
    private var lobbyToast: some View {
        if let t = party.toasts.last {
            HStack(spacing: 8) {
                if let m = party.member(t.memberID) { WatchAvatar(image: m.avatar, size: 22) }
                Text(t.text)
                    .lineLimit(2)
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .allowsHitTesting(false)
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            .id(t.id)
        }
    }

    /// 上次看到的位置（房间还没开始、看过 30 秒以上才有）
    private var resumeAt: Double? {
        guard !(party.started || party.state.playing), let m = party.media,
              let r = party.model?.playback.resumePosition(m.path), r > 30 else { return nil }
        return r
    }

    /// 参考里「All-Time / 2026」那排胶囊：这里是从哪儿开始
    @ViewBuilder
    private var startPills: some View {
        HStack(spacing: 8) {
            if party.started || party.state.playing {
                LobbyPill(title: L("已开始播放"), selected: true) {}
            } else if let r = resumeAt {
                LobbyPill(title: L("从 \(WatchParty.clock(r)) 继续", "pill"), selected: fromResume) { fromResume = true }
                LobbyPill(title: L("从头开始"), selected: !fromResume) { fromResume = false }
            } else {
                LobbyPill(title: L("从头开始"), selected: true) {}
            }
        }
    }

    private var startTitle: String {
        if party.started || party.state.playing { return L("跟上大家") }
        if let r = resumeAt, fromResume { return L("从 \(WatchParty.clock(r)) 继续") }
        return L("开始播放")
    }

    private func startTapped() {
        if party.started || party.state.playing {
            party.start(from: 0)
        } else if let r = resumeAt, fromResume {
            party.start(from: r)
        } else {
            party.start(from: 0)
        }
    }

    /// 浅灰的邀请卡（参考里「NEW · Your 2026 Passport」那张）：@ 用户名或电子邮件
    private var inviteCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    LobbyTag(text: L("邀请"))
                    Text(L("邀请好友一起看"))
                        .font(.system(size: 22, weight: .semibold))
                    Text(L("输入对方的用户名或电子邮件。对方正在使用 Cuven 时会立即收到邀请，同时也会收到一封电子邮件。"))
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                LobbyTicketArt(poster: party.media?.poster)
                    .frame(width: 112, height: 132)
            }
            WatchInviteField(look: .onWhite, send: { await party.invite($0) }, autoFocus: false)
                .onFocusChange { if $0 { WatchLobby.expand() } }
                .padding(.horizontal, 4)
                .background(Color(uiColor: .systemBackground), in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
        }
        .lobbyCard()
    }

    /// 深蓝的「一起看通行证」上的几格
    private var passStats: [LobbyPassCard.Stat] {
        let invited = party.invited.count
        // 「在路上」只算最近 10 分钟邀请的（和下面那一行一样：久了是「已邀请」）
        let coming = party.invited.filter { Date().timeIntervalSince($0.at ?? Date()) < 600 }.count
        return [
            .init(label: L("成员"), value: "\(party.members.count)",
                  sub: coming > 0 ? L("\(coming) 人在路上") : (invited > 0 ? L("已邀请 \(invited) 人") : L("最多 8 人"))),
            .init(label: L("邀请有效期"), value: nil, sub: L("过期后，房间里有人时仍可加入"), until: party.joinUntil),
        ]
    }

    /// 红色的「在路上」（参考里「2 hours lost from delays」那张）：邀请了、还没进来的人
    private var onTheWay: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(party.invited.count)")
                .font(.system(size: 72, weight: .heavy, design: .rounded))
                .contentTransition(.numericText())
            // 英文要分单复数（1 friend / 2 friends）：数字在上面那一行，这里按它挑一句
            Text(party.invited.count == 1 ? L("位好友在路上", "one") : L("位好友在路上"))
                .font(.system(size: 24, weight: .semibold))
            Text(Self.names(party.invited.map(\.name)))
                .font(.system(size: 16))
                .opacity(0.8)
                .lineLimit(2)
        }
        .foregroundStyle(.white)
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.62, green: 0.13, blue: 0.11), Color(red: 0.33, green: 0.05, blue: 0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var inviteMessage: String {
        L("来 Cuven 和我一起看《\(party.media.map { party.displayTitle($0) } ?? "")》，点链接就能加入。")
    }

    /// 房间里的人（浅灰卡）
    private var members: some View {
        VStack(alignment: .leading, spacing: 14) {
            LobbyTag(text: L("房间里 · \(party.members.count)"))
            ForEach(party.members) { m in
                HStack(spacing: 12) {
                    WatchAvatar(image: m.avatar, size: 42)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(party.displayName(m))
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                        let tags = [m.uid == party.hostID ? L("发起人") : nil, m.id == party.meID ? L("你") : nil].compactMap { $0 }
                        if !tags.isEmpty {
                            Text(tags.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if m.away {
                        Text(L("已断开连接"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .opacity(m.away ? 0.5 : 1)
                .accessibilityElement(children: .combine)
            }
            ForEach(party.invited) { inv in
                HStack(spacing: 12) {
                    WatchAvatar(image: nil, size: 42)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(inv.name)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                        if let u = inv.username {
                            Text("@" + u)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    TimelineView(.periodic(from: .now, by: 60)) { ctx in
                        HStack(spacing: 6) {
                            if ctx.date.timeIntervalSince(inv.at ?? ctx.date) < 600 {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(L("等待加入"))
                            } else {
                                Text(L("已邀请"))
                            }
                        }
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
                    Text(L("正在等待好友加入…"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .lobbyCard()
        .animation(.snappy, value: party.members.map(\.id))
        .animation(.snappy, value: party.invited.map(\.id))
    }

    /// 底下钉着的那条：黑色大胶囊 + 一行说明
    private func bottomBar<B: View>(caption: String, @ViewBuilder button: () -> B) -> some View {
        VStack(spacing: 8) {
            button()
            Text(caption)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    static func names(_ list: [String]) -> String {
        guard list.count > 3 else { return list.joined(separator: L("、")) }
        let head = list.prefix(3).joined(separator: L("、"))
        // 中文说总数（「等 5 人」），英文说另外还有几位（and 2 others）：数不一样，各写一句
        return L10n.isEnglish ? L("\(head) 和另外 \(list.count - 3) 人") : "\(head) 等 \(list.count) 人"
    }
}

// MARK: 等候室的零件

/// 参考里的白色圆钮：白底、细灰边、一点影子
private struct LobbyCircle: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: 46, height: 46)
            .background(Color(uiColor: .systemBackground), in: Circle())
            .overlay(Circle().stroke(Color.primary.opacity(0.1), lineWidth: 1))
            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
            .contentShape(Circle())
    }
}

/// 参考里「All-Time / 2026」的胶囊：选中的白底细边带影子，没选中的只有灰字
private struct LobbyPill: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 18, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .padding(.horizontal, 20)
                .frame(height: 48)
                .background {
                    if selected {
                        Capsule()
                            .fill(Color(uiColor: .systemBackground))
                            .overlay(Capsule().stroke(Color.primary.opacity(0.1), lineWidth: 1))
                            .shadow(color: .black.opacity(0.07), radius: 8, y: 3)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.snappy, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 自己分享的那一份多久有效（用户要求「默认…5天有效期允许用户调整期限5天/7天/30天/永久」）：点开换一种，从现在起重新算。
/// 上面通行证里的「邀请有效期」是这个房间的，这里写明是分享的
private struct LobbyShareTerm: View {
    let one: ExternalShare.Sent
    @State private var busy = false
    @State private var alert: ExternalShareAlert?

    var body: some View {
        Menu {
            ExternalShareTerms(one: one) { change($0) }
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                mark
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .background {
                Capsule()
                    .fill(Color(uiColor: .systemBackground))
                    .overlay(Capsule().stroke(Color.primary.opacity(0.1), lineWidth: 1))
                    .shadow(color: .black.opacity(0.07), radius: 8, y: 3)
            }
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(title)
        .accessibilityIdentifier("lobby-share-term")
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ExternalShareAlertModifier(alert: $alert))
    }

    private var title: String {
        if one.isOver { return L("分享已过期") }
        return one.days == 0 ? L("分享永久有效") : L("分享有效期 \(one.days) 天")
    }

    @ViewBuilder
    private var mark: some View {
        if busy {
            ProgressView().controlSize(.mini)
        } else {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func change(_ days: Int) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await ExternalShare.shared.change(one.id, days: days)
                Haptics.success()
            } catch {
                Haptics.error()
                alert = ExternalShareAlert(L("无法更改有效期"), error)
            }
            busy = false
        }
    }
}

/// 参考里「NEW」那种描边小标签
private struct LobbyTag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .tracking(1)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .overlay(Capsule().stroke(Color.primary.opacity(0.16), lineWidth: 1.5))
    }
}

/// 黑色的大胶囊按钮（白色的 sheet 上：参考里的主按钮是深色的）
private struct LobbyCapsuleButton: View {
    let title: String
    let symbol: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(Color.black, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle(scale: 0.97))
    }
}

/// 参考里护照 + 登机牌的小插画：这部片的海报斜着放，后面垫两张白色的「票」
private struct LobbyTicketArt: View {
    let poster: String?

    var body: some View {
        ZStack {
            ticket
                .rotationEffect(.degrees(-16))
                .offset(x: -24, y: 6)
            ticket
                .rotationEffect(.degrees(-7))
                .offset(x: -12, y: 2)
            WatchPoster(url: poster, width: 80)
                .rotationEffect(.degrees(5))
                .shadow(color: .black.opacity(0.28), radius: 9, y: 5)
                .offset(x: 12)
        }
        .accessibilityHidden(true)
    }

    private var ticket: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.white)
            .frame(width: 70, height: 114)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(0..<5, id: \.self) { i in
                        Capsule()
                            .fill(Color.black.opacity(i == 0 ? 0.55 : 0.16))
                            .frame(width: i == 0 ? 36 : CGFloat(18 + (i * 9) % 22), height: 3)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "barcode")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.black.opacity(0.55))
                }
                .padding(9)
            }
            .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
    }
}

/// 深蓝渐变的「一起看通行证」（参考里「2026 FLIGHTY PASSPORT」那张）：标题、三种语言的小字、两格大数字、影片、底下一条按钮
private struct LobbyPassCard: View {
    struct Stat: Identifiable {
        let label: String
        let value: String?
        let sub: String?
        /// 倒计时（「邀请还有」）：给了就按它显示剩多久
        var until: Date? = nil
        var id: String { label }
    }

    let stats: [Stat]
    let film: WatchParty.Media?
    var share: (URL, String)? = nil
    var action: (String, () -> Void)? = nil

    private static let lavender = Color(red: 0.7, green: 0.69, blue: 0.98)

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("一起看通行证"))
                        .font(.system(size: 26, weight: .medium).width(.condensed))
                    HStack(spacing: 6) {
                        Image(systemName: "ticket.fill")
                        Text("WATCH PARTY · 一起看 · ENSEMBLE")
                    }
                    .font(.system(size: 14, weight: .semibold).width(.condensed))
                    .foregroundStyle(Self.lavender)
                }
                Spacer(minLength: 0)
                if let share {
                    ShareLink(item: share.0, message: Text(share.1)) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 20, weight: .medium))
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("发送邀请链接"))
                }
            }
            HStack(alignment: .top, spacing: 12) {
                ForEach(stats) { s in
                    cell(s)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let film {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("影片", "one"))
                        .font(.system(size: 15, weight: .medium).width(.condensed))
                        .foregroundStyle(Self.lavender)
                    Text(WatchParty.shared.displayTitle(film))
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                    if let s = film.subtitle, !s.isEmpty {
                        Text(L10n.t(s))
                            .font(.system(size: 15, weight: .medium).width(.condensed))
                            .foregroundStyle(Self.lavender)
                            .lineLimit(1)
                    }
                }
            }
            if let action {
                Button(action: action.1) {
                    HStack {
                        Text(action.0)
                            .font(.system(size: 18, weight: .medium))
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 52)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle(scale: 0.98))
            }
        }
        .foregroundStyle(.white)
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.08, green: 0.04, blue: 0.27),
                                            Color(red: 0.11, green: 0.15, blue: 0.45),
                                            Color(red: 0.24, green: 0.33, blue: 0.62)],
                                   startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    @ViewBuilder
    private func cell(_ s: Stat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(s.label)
                .font(.system(size: 15, weight: .medium).width(.condensed))
                .foregroundStyle(Self.lavender)
            if let until = s.until {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    big(Self.remaining(until, now: ctx.date))
                }
            } else {
                big(s.value ?? "—")
            }
            if let sub = s.sub, !sub.isEmpty {
                Text(sub)
                    .font(.system(size: 15, weight: .medium).width(.condensed))
                    .foregroundStyle(Self.lavender)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func big(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 44, weight: .bold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }

    /// 「1小时43分」「2小时」；不到一小时「43分钟」；过了「已过期」（以前「2:00」读起来像两分钟）
    static func remaining(_ until: Date, now: Date) -> String {
        let s = Int(until.timeIntervalSince(now))
        guard s > 0 else { return L("已过期") }
        let m = (s + 59) / 60
        guard m >= 60 else { return L("\(m)分钟") }
        return m % 60 == 0 ? L("\(m / 60)小时") : L("\(m / 60)小时\(m % 60)分")
    }
}

private extension View {
    /// 浅灰的圆角卡（参考里「NEW」那张的底）
    func lobbyCard(padding: CGFloat = 20) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
}

// MARK: 加入页的零件

/// 加入页上显示的那个邀请：邀请链接查到的房间，或者收到的邀请（弹出来的、账户页里的）
struct WatchJoinTicket {
    let code: String
    let title: String
    let subtitle: String?
    let host: String
    var hostAvatar: UIImage? = nil
    /// 已经在房间里的人；收到的邀请里没有（nil：这一行不显示）
    var members: [String]? = nil
    /// 是不是已经开始播放；收到的邀请里没有
    var started: Bool? = nil
    /// 收到的邀请（收件箱里的）：加入页上多一行「这次来不了」
    var fromInbox = false
    /// 回到自己刚离开的那个房间（不是新的邀请）
    var back = false
    /// 自己在等的那个人发来的（两个人同时互相邀请）
    var cross = false
    /// 房间里的那一部（邀请链接查到的房间、新服务器发来的邀请才有）：片名传的是中文名，自己片库里找得到就换成界面语言的（WatchParty.displayTitle）
    var path: String? = nil
    var seriesPath: String? = nil

    init(info: WatchParty.RoomInfo) {
        code = info.code
        title = info.media.title
        subtitle = info.media.subtitle
        path = info.media.path
        seriesPath = info.media.seriesPath
        host = info.hostName
        members = info.members
        started = info.started
    }

    init(invite: WatchInboxStore.Invite) {
        code = invite.code
        title = invite.title
        subtitle = invite.subtitle
        path = invite.path
        seriesPath = invite.seriesPath
        host = invite.fromName
        hostAvatar = invite.fromAvatar
        fromInbox = true
    }
}

/// 加入页走到哪一步：看邀请 → 正在加入（转圈）→ 已加入（波纹放完是绿勾那一面）
fileprivate enum JoinStep {
    case review, joining, joined
}

/// 加入页的尺寸：sheet 矮（小屏、横放）时收紧，不用滚动视图也放得下
fileprivate struct JoinMetrics {
    var top: CGFloat = 44
    var icon: CGFloat = 76
    var gap: CGFloat = 18
    var title: CGFloat = 34
    var row: CGFloat = 54
    var button: CGFloat = 56
    var bottom: CGFloat = 20
    /// 大按钮下面「这次来不了」那一行（收到的邀请才有）；手势区域至少 44 点
    var secondary: CGFloat = 44
    /// 很矮（横放）：片名一行、不要副标题
    var tight = false

    static func of(_ height: CGFloat) -> JoinMetrics {
        if height > 0 && height < 440 {
            return JoinMetrics(top: 16, icon: 52, gap: 10, title: 24, row: 42, button: 48, bottom: 10, secondary: 34, tight: true)
        }
        if height > 0 && height < 580 {
            return JoinMetrics(top: 28, icon: 62, gap: 14, title: 28, row: 46, button: 52, bottom: 14, secondary: 40)
        }
        return JoinMetrics()
    }
}

/// 加入页正中的圆图标（参照里 USDC 的币标）：加入前蓝底「两个人」，加入后同一个位置换成绿底的勾。波纹从它扩开，它自己不变形
fileprivate struct JoinIcon: View {
    let done: Bool
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(done ? Color(red: 0.2, green: 0.74, blue: 0.36) : Color(red: 0.16, green: 0.46, blue: 0.86))
            Image(systemName: done ? "checkmark" : "person.2.fill")
                .font(.system(size: size * (done ? 0.4 : 0.34), weight: .bold))
                .foregroundStyle(Color.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 白色转圈（大按钮里）。不用 ProgressView：系统的转圈是 UIKit 的，过不了波纹的着色器；按时间算角度，几份拷贝转得一样
fileprivate struct JoinSpinner: View {
    var body: some View {
        TimelineView(.animation) { ctx in
            let turn = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            Circle()
                .trim(from: 0.1, to: 0.78)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                .frame(width: 18, height: 18)
                .rotationEffect(.degrees(turn * 360))
        }
        .accessibilityHidden(true)
    }
}

/// 透明按钮用的样式：自己什么都不画，只把「按下去了」告诉画出来的那个按钮
/// 加入页接手势那一层里的字和图：占着位置（排版和看得见的那一面一样），但不画、不接手势、不给旁白读
fileprivate struct JoinGhost: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content
            .opacity(on ? 0 : 1)
            .allowsHitTesting(!on)
            .accessibilityHidden(on)
    }
}

fileprivate struct JoinPressReport: ButtonStyle {
    @Binding var pressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, now in pressed = now }
    }
}

// MARK: 小零件

/// 海报（片名的海报；没有就是一块深色）
struct WatchPoster: View {
    let url: String?
    let width: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: width * 0.08, style: .continuous)
            .fill(Color.primary.opacity(0.08))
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
                    Color.primary.opacity(0.16)
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.48))
                        .foregroundStyle(Color.primary.opacity(0.8))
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
        if party.overlayVisible || party.noticeVisible { show() } else { hide() }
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
            // iPhone Duo 半折：桌面形态（横着的折痕）面板只放在折痕下面那一块；书本形态（竖着的折痕）提示条放在右页（画面那页）、
            // 面板放在左页（控制那页）。都不跨折痕（以前面板、提示条压在折痕上）
            let fold = TabletopFold.detect(in: geo)
            let table = fold.map { $0.width > $0.height } ?? false
            let bookLead: CGFloat = fold.map { $0.height > $0.width ? $0.maxX : 0 } ?? 0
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
                                Text(L("一起看正在重新连接…"))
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
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity)
                    // 面板在右边（横放）时，提示条放在左边剩下的地方，不压着面板
                    .padding(.trailing, party.panelOpen && !narrow && fold == nil ? 374 : 0)
                    .padding(.leading, bookLead)
                }
                if party.noticeVisible, let n = party.notice {
                    pill {
                        Image(systemName: "person.2.slash")
                        Text(n)
                            .lineLimit(2)
                    }
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, bookLead)
                    .transition(.opacity)
                }
                if party.panelOpen && party.overlayVisible {
                    if let f = fold, table {
                        WatchPanel(narrow: narrow, maxHeight: geo.size.height, heightCap: geo.size.height - f.maxY)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: narrow ? .bottom : .bottomTrailing)
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                    } else if let f = fold, bookLead > 0 {
                        WatchPanel(narrow: false, maxHeight: geo.size.height, width: max(240, min(350, f.minX - 24)))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .transition(reduceMotion ? .opacity : .move(edge: .leading))
                    } else {
                        WatchPanel(narrow: narrow, maxHeight: geo.size.height)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: narrow ? .bottom : .trailing)
                            .transition(reduceMotion ? .opacity : .move(edge: narrow ? .bottom : .trailing))
                    }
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
            // 玻璃按内容宽（以前先定了 380 宽再上玻璃：「某某暂停了」也是一条 380 宽的玻璃条）
            .glassEffect(.regular, in: Capsule())
            .frame(maxWidth: 380)
            .allowsHitTesting(false)
    }
}

/// 系统控件里的「一起看」按钮打开的面板：@ 邀请、谁在、聊天、离开 / 结束
struct WatchPanel: View {
    let narrow: Bool
    let maxHeight: CGFloat
    /// iPhone Duo 半折：最多多高（桌面形态只放在折痕下面那一块）
    var heightCap: CGFloat? = nil
    /// iPhone Duo 半折：多宽（书本形态只放在左页）
    var width: CGFloat? = nil
    @State private var text = ""
    @State private var confirmEnd = false
    /// 正在 @ 邀请（输入框点开了）
    @State private var inviting = false
    @FocusState private var typing: Bool

    private var party: WatchParty { WatchParty.shared }

    var body: some View {
        VStack(spacing: 0) {
            header
            // 打字时（键盘起来了）只留标题、消息和输入框：横放时键盘上面只剩一百多点高，以前输入框被压到键盘底下
            if !typing {
                WatchInviteField(look: .onGlass, send: { await party.invite($0) }, autoFocus: false)
                    .onFocusChange { inviting = $0 }
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                // 正在 @ 邀请（键盘起来了）：只留标题和输入框——横放时放得下（以前整块撑出了面板、标题被挤出屏幕）
                if !inviting { members }
            }
            if !inviting {
                Divider().opacity(0.4)
                chat
                input
            }
        }
        .frame(width: width ?? (narrow ? nil : 350))
        .frame(maxHeight: heightCap.map { max(120, $0 - (narrow ? 16 : 24)) } ?? (narrow ? maxHeight * 0.62 : .infinity))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.5))
        .padding(narrow ? 8 : 12)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WatchOverlay.shared.setHit("panel", $0) }
        .onDisappear { WatchOverlay.shared.setHit("panel", nil) }
        .confirmationDialog(L("结束这次一起看？"), isPresented: $confirmEnd, titleVisibility: .visible) {
            Button(L("结束一起看"), role: .destructive) {
                party.endForAll()
                party.showNotice(L("一起看已结束。你可以继续观看。"))
            }
            Button(L("只有我离开")) { leave() }
        } message: {
            Text(L("如果只有你离开，已加入的人会留下；如果结束一起看，所有人都会退出，并继续各自观看。"))
        }
        .animation(.snappy(duration: 0.25), value: typing)
        .animation(.snappy(duration: 0.25), value: inviting)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("一起看"))
                    .font(.headline)
                Text(L("\(party.members.count) 人在看"))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let url = party.inviteURL {
                ShareLink(item: url, message: Text(L("来 Cuven 和我一起看《\(party.media.map { party.displayTitle($0) } ?? "")》，点链接就能加入。"))) {
                    Image(systemName: "person.badge.plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .glassEffect(.regular.interactive(), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("邀请好友"))
            }
            Menu {
                Button(role: .destructive) {
                    if party.isHost { confirmEnd = true } else { leave() }
                } label: {
                    Label(party.isHost ? L("结束一起看…") : L("离开一起看"), systemImage: "rectangle.portrait.and.arrow.right")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L("更多"))
            Button {
                typing = false
                party.panelOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("关闭"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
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
                        Text(m.id == party.meID ? L("你") : party.displayName(m))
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
        var parts = [m.id == party.meID ? L("你") : party.displayName(m)]
        if m.uid == party.hostID { parts.append(L("发起人")) }
        if m.away { parts.append(L("已断开连接")) } else if m.buffering { parts.append(L("正在缓冲")) }
        if let ms = syncValue(m) { parts.append(L("和大家相差 \(Self.syncText(ms))")) }
        return parts.joined(separator: L("，"))
    }

    /// 和房间的时间线差多少（毫秒）：缓冲、掉线、没在放时不显示；自己的用这边量的，别人的是他那边量了带过来的
    private func syncValue(_ m: WatchParty.Member) -> Int? {
        if m.away || m.buffering { return nil }
        return m.id == party.meID ? party.mySync : m.sync
    }

    /// 「8 毫秒」「1.2 秒」
    private static func syncText(_ ms: Int) -> String {
        let a = abs(ms)
        return a < 1000 ? L("\(a) 毫秒") : L("\(String(format: "%.1f", Double(a) / 1000)) 秒")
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
                        Text(L("还没有消息。"))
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
            TextField(party.connected ? L("发消息") : L("正在重新连接…"), text: $text)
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
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || !party.connected)
            .opacity(text.trimmingCharacters(in: .whitespaces).isEmpty || !party.connected ? 0.4 : 1)
            .accessibilityLabel(L("发送"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private func send() {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        // 断着的时候（回车也会走到这里）：字留着，连上再发（以前直接清掉了）
        guard party.send(chat: text) else {
            Haptics.error()
            return
        }
        text = ""
        typing = true
    }

    private func leave() {
        typing = false
        party.leave()
        party.showNotice(L("你已离开一起看。你可以继续观看。"))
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
            .accessibilityLabel(unread ? L("一起看，\(count) 人，有新消息") : L("一起看，\(count) 人"))
            .accessibilityHint(L("打开一起看：邀请、成员、聊天"))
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
    /// 按钮本身（立方体那边找系统控件时跳过它，不然两个一起往右跑）
    var view: UIView? { button }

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
        b.accessibilityHint = L("打开一起看：邀请、成员、聊天")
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
        b.accessibilityLabel = l.unread ? L("一起看，\(l.count) 人，有新消息") : L("一起看，\(l.count) 人")
    }

    /// 系统播放器自己也往 view 里加东西：每次排版放回上面
    func keepOnTop() {
        if let b = button, let r = root { r.bringSubviewToFront(b) }
    }
}

// MARK: 详情页「播放」下面那一行

/// 怎么邀请好友一起看（用户要求 2026-12-21：一直在、照这句写）。刚离开的一起看还在进行（里面还有人）、
/// 放的就是这一部时，上面多一行「回到一起看」：关掉播放器、断网、App 被杀掉以后，从这里回去
struct WatchTip: View {
    /// 这一页是哪一部：电影是文件路径，剧集是剧集目录
    let key: String?
    @Environment(AppModel.self) private var model

    private var room: WatchParty.LastRoom? {
        guard let key, let r = WatchParty.shared.returnable, r.isAbout(key) else { return nil }
        return r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let room {
                Button { WatchParty.shared.openInvite(code: room.code, model: model) } label: {
                    Label(L("一起看还在进行，点这里回去"), systemImage: "person.2.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        // 画出来一行小字高，按得到的有 44 点
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle(scale: 0.97))
                .padding(.vertical, -14)
                .accessibilityIdentifier("detail-watch-return")
            }
            Text(L("您可以按住上方播放按钮邀请好友同您一起观看"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("detail-watch-tip")
        }
        .task(id: key) { await WatchParty.shared.refreshReturn(for: key) }
    }
}
