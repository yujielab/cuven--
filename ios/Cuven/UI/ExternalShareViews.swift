import SwiftUI
import UIKit

// MARK: - 分享（做的事在 External/ExternalShare.swift、ExternalGift.swift）
//
// 用户要求 2026-12-23「由分享人自行决定是否撤回分享令牌，令牌永久保存在Cuven云供用户分发，默认分享的一起看令牌为5天有效期允许用户调整期限5天/7天/30天/永久」：
// · 详情页「…」（「+」里）的「分享」：问过同意，交给云端，再升起系统的分享面板；
// · 「Cuven Smart Library」里两张卡：「我分享的」（再发一次链接、改有效期、停止）和「朋友分享的」（点开、移除），没有的不出现；
// · 等候室里自己分享的那一份也能改有效期（WatchPartyViews）。
// 谁打开过只写名字、不写几个人；朋友的服务器叫什么、在哪儿这边不知道，也不提

/// 分享里给人看的几句
@MainActor
enum ExternalShareText {
    /// 「5 天」「永久」
    static func term(_ days: Int) -> String { days == 0 ? L("永久") : L("\(days) 天") }

    /// 到什么时候（毫秒；nil 是永久）
    static func until(_ expires: Double?) -> String {
        guard let expires else { return L("永久有效") }
        let d = Date(timeIntervalSince1970: expires / 1000)
        guard d > Date() else { return L("已过期") }
        // 就在今天的写几点：写「今天的日期 + 前」像是已经过了
        if Calendar.current.isDateInToday(d) {
            let time: String = d.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
            return L("今天 \(time) 前有效")
        }
        return L("\(L10n.monthDay(d))前有效")
    }

    /// 「第 2 季」「特别篇」；电影是 nil
    static func season(_ path: String) -> String? {
        guard let n = ExternalPath.tv(path)?.season else { return nil }
        return Series.yearText(n) ?? (n > 0 ? L("第 \(n) 季") : L("特别篇"))
    }

    /// 片库里有的照界面语言，没有的用分享里写的
    private static func name(_ f: ExternalGift.Film, _ model: AppModel) -> String {
        model.displayTitle(path: f.path, seriesPath: ExternalPath.tv(f.path) == nil ? nil : f.path, fallback: f.title)
    }

    /// 「沙丘」「怪奇物语 · 第 2 季」
    static func title(_ f: ExternalGift.Film, _ model: AppModel) -> String {
        guard let s = season(f.path) else { return name(f, model) }
        return name(f, model) + " · " + s
    }

    static func icon(_ f: ExternalGift.Film) -> String { ExternalPath.tv(f.path) == nil ? "film" : "tv" }

    /// 链接前面那一句（和一起看的邀请同一个说法）
    static func message(_ f: ExternalGift.Film, _ model: AppModel) -> String {
        let t = name(f, model)
        guard let s = season(f.path) else { return L("来 Cuven 看《\(t)》，点链接就能打开。") }
        return L("来 Cuven 看《\(t)》\(s)，点链接就能打开。")
    }

    /// 打开过的人。没有名字的账户，房间服务写的就是「朋友」：换成界面语言，几个没名字的只写一次
    static func names(_ people: [String]) -> String {
        var list: [String] = []
        for p in people where !p.isEmpty {
            let n = L10n.t(p)
            if !list.contains(n) { list.append(n) }
        }
        return list.formatted(.list(type: .and, width: .narrow).locale(L10n.locale))
    }
}

// MARK: - 提示框、分享面板

struct ExternalShareAlert {
    let title: String
    let message: String

    init(_ title: String, _ error: Error) {
        self.title = title
        message = Self.rest((error as? ExternalShare.Trouble)?.text ?? L("暂时无法分享。请稍后再试。"), after: title)
    }

    /// 标题说过的那一整句，下面不再说一遍
    private static func rest(_ text: String, after title: String) -> String {
        guard let r = text.range(of: title, options: [.anchored, .caseInsensitive]) else { return text }
        let tail = text[r.upperBound...]
        guard let stop = tail.first, stop.isPunctuation else { return text }
        let rest = tail.dropFirst().trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? text : rest
    }
}

struct ExternalShareAlertModifier: ViewModifier {
    @Binding var alert: ExternalShareAlert?

    func body(content: Content) -> some View {
        content
            .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }), presenting: alert) { _ in
                Button(L("好"), role: .cancel) {}
            } message: { a in
                Text(a.message)
            }
    }
}

/// 系统的分享面板。链接要先问云端才有，用不了 ShareLink：从最上面那一层弹
@MainActor
enum ExternalShareSheet {
    /// 「拷贝」只要链接：那一句和链接在剪贴板里是两条，有的 App 粘出来只有那一句
    private final class Line: NSObject, UIActivityItemSource {
        let text: String
        init(_ text: String) { self.text = text }
        func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { text }
        func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
            activityType == .copyToPasteboard ? nil : text
        }
    }

    static func show(_ one: ExternalShare.Sent, _ model: AppModel) {
        guard let url = URL(string: one.url), let top = UIApplication.topViewController(), !(top is UIAlertController), !top.isBeingDismissed,
              top.viewIfLoaded?.window != nil else { return }
        let sheet = UIActivityViewController(activityItems: [Line(ExternalShareText.message(one.film, model)), url], applicationActivities: nil)
        // iPad 上要指着一个地方，不然会闪退（同 FeedbackHost）
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }
}

// MARK: - 详情页的「分享」

/// 一次分享。云端要先连一次用户的服务器，得等几秒：这时「…」（「+」）转圈
@MainActor
@Observable
final class ExternalSharing {
    private(set) var busy = false
    var alert: ExternalShareAlert?
    /// 离开过这一页几次
    @ObservationIgnored private var visit = 0

    func begin(_ req: PlayRequest, _ model: AppModel) {
        guard !busy else { return }
        busy = true
        let mine = visit
        Task {
            defer { busy = false }
            // 从菜单里点的：等菜单收好，数据单子、分享面板才弹得出来
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard mine == visit, await ExternalCloud.shared.consent(), mine == visit else { return }
            UIAccessibility.post(notification: .announcement, argument: L("正在准备…"))
            do {
                let one = try await ExternalShare.shared.share(req)
                guard mine == visit else { return }
                Haptics.success()
                ExternalShareSheet.show(one, model)
            } catch {
                guard mine == visit, (error as? ExternalShare.Trouble)?.text != L("已取消。") else { return }
                Haptics.error()
                alert = ExternalShareAlert(L("无法分享"), error)
            }
        }
    }

    /// 离开这一页了（返回、开始播放）：照样分享好，在「我分享的」里；不在别的页面上弹东西
    func leave() { visit += 1 }
}

/// 挂在详情页上：出错的提示框，离开时说一声
struct ExternalSharingModifier: ViewModifier {
    @Bindable var sharing: ExternalSharing

    func body(content: Content) -> some View {
        content
            .modifier(ExternalShareAlertModifier(alert: $sharing.alert))
            .onDisappear { sharing.leave() }
    }
}

// MARK: - 有效期

/// 「有效期」里的几项，现在这一种打勾。点现在这一种也算数：从现在起重新算，过期了的又能看
struct ExternalShareTerms: View {
    let one: ExternalShare.Sent
    let pick: (Int) -> Void

    var body: some View {
        ForEach(ExternalShare.terms, id: \.self) { d in
            Toggle(ExternalShareText.term(d), isOn: Binding(get: { d == one.days && !one.isOver }, set: { _ in pick(d) }))
        }
    }
}

// MARK: - 「Cuven Smart Library」里的两张卡

struct ExternalSharesCards: View {
    var body: some View {
        let mine: [ExternalShare.Sent] = ExternalCloud.shared.agreed ? ExternalShare.shared.sent ?? [] : []
        let given: [ExternalGift] = ExternalGifts.shared.list.filter { !$0.own }
        if !mine.isEmpty {
            AccountGroup(title: L("我分享的")) {
                ForEach(mine) { one in
                    if one.id != mine.first?.id { AccountDivider() }
                    ExternalSentRow(one: one)
                }
            }
        }
        if !given.isEmpty {
            AccountGroup(title: L("朋友分享的")) {
                ForEach(given) { g in
                    if g.id != given.first?.id { AccountDivider() }
                    ExternalGiftRow(gift: g)
                }
            }
        }
    }
}

/// 打开这一页时问一遍。挂在整页上：两张卡没有内容时不在画面里，挂在它们上面不会跑
struct ExternalSharesRefresh: ViewModifier {
    func body(content: Content) -> some View {
        content
            // 开关刚打开、刚关掉：我分享的跟着变
            .task(id: ExternalCloud.shared.agreed) { await ExternalShare.shared.refresh() }
            .task { ExternalGifts.shared.refresh(force: true) }
            .animation(.easeOut(duration: 0.25), value: ExternalShare.shared.sent?.map(\.id))
            .animation(.easeOut(duration: 0.25), value: ExternalGifts.shared.list.map(\.id))
    }
}

/// 我分享的一份：片名，下面是有效期和打开过的人。整行是一颗系统菜单
private struct ExternalSentRow: View {
    let one: ExternalShare.Sent
    @Environment(AppModel.self) private var model
    @State private var busy = false
    @State private var stopping = false
    @State private var alert: ExternalShareAlert?

    var body: some View {
        let title = ExternalShareText.title(one.film, model)
        Menu {
            actions
        } label: {
            AccountRow(icon: ExternalShareText.icon(one.film), title: title, subtitle: detail) { trailing }
        }
        .menuStyle(.button)
        .buttonStyle(AccountRowPress())
        .disabled(busy)
        .accessibilityLabel(title)
        .accessibilityValue(detail)
        .accessibilityIdentifier("servers-shared")
        .confirmationDialog(L("停止分享「\(title)」？"), isPresented: $stopping, titleVisibility: .visible) {
            Button(L("停止分享"), role: .destructive) { stop() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("朋友将不能再观看，已发出的链接也会失效。"))
        }
        .modifier(ExternalShareAlertModifier(alert: $alert))
    }

    private var detail: String {
        var parts = [one.relogin == true && !one.isOver ? L("需要重新登录") : ExternalShareText.until(one.expires)]
        let names = ExternalShareText.names(one.people)
        if !names.isEmpty { parts.append(L("\(names) 打开过")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var trailing: some View {
        if busy {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: "ellipsis")
                .font(.callout.weight(.semibold))
                .foregroundStyle(DSInk.tertiary)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var actions: some View {
        // 过期了的链接发出去打不开：先改有效期
        Button { send() } label: { Label(L("发送链接"), systemImage: "square.and.arrow.up") }
            .disabled(one.isOver)
        Menu {
            ExternalShareTerms(one: one) { change($0) }
        } label: {
            Label(L("有效期"), systemImage: "calendar")
        }
        Section {
            Button(role: .destructive) { stopping = true } label: { Label(L("停止分享"), systemImage: "stop.circle") }
        }
    }

    private func send() {
        Task {
            // 等菜单收好
            try? await Task.sleep(nanoseconds: 350_000_000)
            ExternalShareSheet.show(one, model)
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

    private func stop() {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await ExternalShare.shared.stop(one.id)
                Haptics.success()
            } catch {
                Haptics.error()
                alert = ExternalShareAlert(L("无法停止分享"), error)
            }
            busy = false
        }
    }
}

/// 朋友分享来的一份：点开是详情页，长按能移除（再点一次链接又会收进来，不用先确认）
private struct ExternalGiftRow: View {
    let gift: ExternalGift
    @Environment(AppModel.self) private var model
    @State private var opening = false

    var body: some View {
        Button { open() } label: {
            AccountRow(icon: ExternalShareText.icon(gift.film), title: ExternalShareText.title(gift.film, model), subtitle: detail) { trailing }
        }
        .buttonStyle(AccountRowPress())
        .disabled(opening)
        .contextMenu {
            Button(role: .destructive) { remove() } label: { Label(L("移除"), systemImage: "trash") }
        }
        .accessibilityAction(named: L("移除")) { remove() }
        .accessibilityIdentifier("servers-given")
    }

    private var detail: String {
        let who = gift.by.map { L("\($0) 分享") } ?? L("朋友分享")
        return who + " · " + ExternalShareText.until(gift.expires)
    }

    @ViewBuilder
    private var trailing: some View {
        if opening { ProgressView().controlSize(.small) } else { AccountChevron() }
    }

    private func remove() {
        Haptics.success()
        ExternalGifts.shared.remove(gift.id)
    }

    private func open() {
        let film = SharedFilm.shared
        film.model = model
        // 过期了的再问一次：对方可能刚改了有效期。还是过期的，根上那个提示框会说
        if gift.isOver {
            if let key = gift.key { film.open(key) } else { film.problem = ExternalGifts.Trouble.gone(expired: true).text }
            return
        }
        opening = true
        Task {
            await film.show(gift)
            opening = false
        }
    }
}
