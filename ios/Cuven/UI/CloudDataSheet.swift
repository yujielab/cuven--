import SwiftUI
import UIKit

// MARK: - 交给 Cuven Max Cloud 的数据
//
// 用户要求 2026-12-23「用白色的数据分享sheet提示用户与Cuven Max Cloud分享的信息」，样子照 App Store 的「App 隐私」（截图 IMG_4325 / 4326，尺寸从截图上量的）：
// 白底，蓝色圆圈里的人像、大标题、一段灰字；下面按用途分组，一类数据一行图标加标题，灰字写具体是什么。
// 问的时候底下有「同意」「暂不」，仍然只问一次；「Cuven Smart Library」里点「数据与隐私」再看时没有这两颗。
// 这张单子要和真的交出去的一致：CloudServer、CloudEvent、ExternalDoc、分享里加了东西，这里跟着加

struct CloudDataSheet: View {
    /// 只是再看一眼的没有
    var answer: ((Bool) -> Void)?
    var close: () -> Void = {}

    @State private var scrolled = false
    @ScaledMetric(relativeTo: .title2) private var person: CGFloat = 32
    @ScaledMetric(relativeTo: .subheadline) private var symbol: CGFloat = 16
    @ScaledMetric(relativeTo: .subheadline) private var column: CGFloat = 22
    @Environment(\.displayScale) private var displayScale

    private struct Kind: Identifiable {
        let icon: String
        let title: String
        let lines: [String]
        var id: String { title }
    }

    private struct Purpose: Identifiable {
        let title: String
        let kinds: [Kind]
        var id: String { title }
    }

    private var purposes: [Purpose] {
        [
            Purpose(title: L("多设备同步"), kinds: [
                Kind(icon: "server.rack", title: L("服务器"), lines: [L("地址和线路"), L("名称、类型和版本"), L("你选择的媒体库")]),
                Kind(icon: "key.fill", title: L("登录凭证"), lines: [L("用户名"), L("密码"), L("登录令牌")]),
                Kind(icon: "play.rectangle.fill", title: L("观看记录"), lines: [L("观看进度"), L("想看"), L("影片名称和文件名")]),
            ]),
            Purpose(title: L("后台监控"), kinds: [
                Kind(icon: "antenna.radiowaves.left.and.right", title: L("服务器状态"), lines: [L("是否在线"), L("响应时间")]),
                Kind(icon: "film.fill", title: L("新加入的影片"), lines: [L("影片名称和年份")]),
            ]),
            Purpose(title: L("封面和标志"), kinds: [
                Kind(icon: "photo.fill", title: L("影片"), lines: [L("影片名称和年份"), L("不与你的账户关联")]),
            ]),
            // 用户要求 2026-12-23：同一台服务器的别的用户，添加时可以直接拉（ExternalPool）
            Purpose(title: L("快速添加"), kinds: [
                Kind(icon: "square.grid.2x2.fill", title: L("与同一台服务器的用户共享"), lines: [L("影片编号"), L("影片名称和年份"), L("列表中不含你的账户")]),
            ]),
            // 用户要求 2026-12-24：没有中文字幕的综艺翻成中文（ExternalGloss、captions/worker.js）
            Purpose(title: L("翻译综艺字幕"), kinds: [
                Kind(icon: "captions.bubble.fill", title: L("没有中文字幕的综艺"), lines: [L("字幕文字，由 DeepL 和 Gemma 翻译"), L("没有字幕时，这台设备听写出来的文字，不含声音"), L("字幕的语言"), L("节目编号"), L("译文不与你的账户关联，超过 180 天无人使用即删除")]),
            ]),
            Purpose(title: L("一起看和分享"), kinds: [
                Kind(icon: "film.stack.fill", title: L("分享的影片"), lines: [L("影片名称、简介和海报"), L("文件名、格式和大小"), L("字幕名称"), L("分享有效期")]),
                Kind(icon: "key.fill", title: L("登录凭证"), lines: [L("分享专用的登录令牌")]),
                Kind(icon: "person.2.fill", title: L("打开分享的人"), lines: [L("Cuven 账户名称"), L("打开时间")]),
            ]),
            Purpose(title: L("诊断和改进"), kinds: [
                Kind(icon: "gearshape.fill", title: L("诊断"), lines: [L("登录、载入影片列表、播放和下载是否成功"), L("错误代码和用时"), L("影片格式"), L("App 版本")]),
            ]),
        ]
    }

    var body: some View {
        let list = purposes
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: person, weight: .medium))
                    .foregroundStyle(Color.blue)
                    .accessibilityHidden(true)
                heading(L("与 Cuven Max Cloud 分享的数据"))
                    .padding(.top, 8)
                Text(L("接入后，以下数据会加密传输并存储到 Cuven Max Cloud，用于以下用途。除另有注明的以外，均与你的 Cuven 账户关联："))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                ForEach(list) { p in
                    heading(p.title)
                        .padding(.top, p.id == list.first?.id ? 36 : 46)
                        .padding(.bottom, 16)
                    VStack(alignment: .leading, spacing: 30) {
                        ForEach(p.kinds) { row($0) }
                    }
                }
                Text(L("一起看的成员和收到分享的人看不到你的服务器地址、账户和令牌。你可以随时在「Cuven Smart Library」中关闭 Cuven Max Cloud 并删除这些数据，已发出的分享会同时停止。已由其他用户更新过的影片列表，以及不与你的账户关联的译文，不会随之删除。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 46)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 32)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 2 } action: { _, now in
            withAnimation(.easeOut(duration: 0.15)) { scrolled = now }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let answer { footer(answer) }
        }
        .pageGround(.white)
        .environment(\.colorScheme, .light)
        .accessibilityIdentifier("cloud-data")
    }

    private func heading(_ t: String) -> some View {
        Text(t)
            .font(.title2.bold())
            .foregroundStyle(Color.black)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ k: Kind) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: k.icon)
                .font(.system(size: symbol, weight: .semibold))
                .foregroundStyle(Color.black)
                .frame(width: column)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(k.title)
                    .font(.subheadline)
                    .foregroundStyle(Color.black)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(k.lines, id: \.self) { Text($0) }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// 顶上一行：左边标题；往下滚了才有毛玻璃和底下那条细线
    private var header: some View {
        HStack(spacing: 12) {
            Text(L("数据分享"))
                .font(.headline)
                .foregroundStyle(Color.black)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if answer == nil {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.55))
                        .frame(width: 32, height: 32)
                        .background(Color.black.opacity(0.06), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(L("关闭"))
                .padding(.trailing, -6)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .frame(minHeight: 64)
        .background { Rectangle().fill(.bar).opacity(scrolled ? 1 : 0).ignoresSafeArea() }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.black.opacity(0.15))
                .frame(height: 1 / max(displayScale, 1))
                .opacity(scrolled ? 1 : 0)
                .ignoresSafeArea(edges: .horizontal)
        }
    }

    private func footer(_ answer: @escaping (Bool) -> Void) -> some View {
        VStack(spacing: 2) {
            Button { answer(true) } label: {
                Text(L("同意"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Color.black, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(PressableStyle(scale: 0.97))
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("cloud-data-agree")
            Button { answer(false) } label: {
                Text(L("暂不"))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background { Rectangle().fill(.bar).ignoresSafeArea() }
    }
}

/// 从最上面那一层升起来：一起看、别的页面上要用到云端时也弹得出来
@MainActor
enum ExternalCloudPrompt {
    /// 没点就被别处收走的（换了页、进了维护屏）：当没问过，不然一直等着
    fileprivate final class Answer: @unchecked Sendable {
        private var done: CheckedContinuation<Bool?, Never>?
        init(_ d: CheckedContinuation<Bool?, Never>) { done = d }
        func give(_ yes: Bool?) { done?.resume(returning: yes); done = nil }
        deinit { done?.resume(returning: nil) }
    }

    private static var top: UIViewController? {
        guard let top = UIApplication.topViewController(), !(top is UIAlertController), !(top is CloudDataHost), !(top is ServerNoticeHost), !top.isBeingDismissed, top.viewIfLoaded?.window != nil else { return nil }
        return top
    }

    /// 弹不出来是 nil；往下滑收掉的当「暂不」
    static func ask() async -> Bool? {
        guard let top else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool?, Never>) in
            top.present(CloudDataHost(Answer(c)), animated: true)
        }
    }

    /// 再看一眼
    static func show() { top?.present(CloudDataHost(nil), animated: true) }
}

private final class CloudDataHost: UIHostingController<CloudDataSheet>, UIAdaptivePresentationControllerDelegate {
    private var answer: ExternalCloudPrompt.Answer?

    init(_ a: ExternalCloudPrompt.Answer?) {
        answer = a
        super.init(rootView: CloudDataSheet())
        rootView = CloudDataSheet(answer: a == nil ? nil : { [weak self] in self?.done($0) }, close: { [weak self] in self?.dismiss(animated: true) })
        // iPhone 是从下面升起的 sheet，iPad 是居中的卡片
        modalPresentationStyle = .formSheet
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .white
        if let sheet = sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 38
        }
        presentationController?.delegate = self
    }

    required init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 收好了再回话：接着要弹的（等候室、分享面板）才弹得出来
    private func done(_ yes: Bool) {
        guard let a = answer else { return }
        answer = nil
        if yes { Haptics.success() }
        dismiss(animated: true) { a.give(yes) }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        answer?.give(false)
        answer = nil
    }
}
