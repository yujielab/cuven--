import SwiftUI
import UIKit

// MARK: - 「报告问题」
//
// 用户要求「添加晃动 iPhone 反馈功能」，UI 照用户发的 ChatGPT「报告问题」那张：浅灰底（亮色，不跟 App 的深色）；
// 顶上居中「报告问题」、右上角一颗白色圆钮的叉；一张白卡片：左上角刚截的当前页面（右上角小叉可以去掉），下面写描述
// 「请描述问题及其复现步骤」；一张白卡片：「晃动 iPhone 报告问题」开关（「关闭开关即可禁用」）；深灰胶囊「提交」；
// 最底下一行灰字说会发什么、发给谁。提交中按钮里转圈；成功换成对勾「已提交，谢谢」，一会儿自己关；失败在按钮上面一行红字，再点重试。
// 数据、截图、上传在 Core/Feedback.swift。

/// 「报告问题」用 UIKit 从最上面那一层弹出来：播放器、别的弹层盖着的时候也能晃出来（SwiftUI 的 .sheet 挂在根上弹不出来）
final class FeedbackHost: UIHostingController<FeedbackSheet> {
    init(screenshot: UIImage?) {
        super.init(rootView: FeedbackSheet(screenshot: screenshot, onClose: {}, onShare: { _ in }))
        rootView = FeedbackSheet(screenshot: screenshot,
                                 onClose: { [weak self] in self?.dismiss(animated: true) },
                                 onShare: { [weak self] files in self?.share(files) },
                                 // 提交中不让下滑关掉（UIKit 弹出来的，SwiftUI 的 interactiveDismissDisabled 管不到）
                                 onBusy: { [weak self] busy in self?.isModalInPresentation = busy })
        modalPresentationStyle = .pageSheet
        overrideUserInterfaceStyle = .light
        if let sheet = sheetPresentationController {
            sheet.detents = [.large()]
            sheet.preferredCornerRadius = 38
        }
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 上传不了时改用系统的分享（iPad 上分享面板要指着一个地方，不然会闪退）
    private func share(_ files: [URL]) {
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }
}

struct FeedbackSheet: View {
    let screenshot: UIImage?
    let onClose: () -> Void
    /// 上传不了时改用系统的分享：报告 JSON 和截图两个文件
    let onShare: ([URL]) -> Void
    /// 正在提交：外面那个 UIKit 弹层据此不让下滑关掉
    var onBusy: (Bool) -> Void = { _ in }

    @AppStorage(FeedbackCenter.shakeKey) private var shake = true
    @State private var text = ""
    @State private var keepShot = true
    @State private var phase = Phase.editing
    @State private var failure: String?
    @FocusState private var editing: Bool

    enum Phase { case editing, sending, sent }

    private static let page = Color(red: 0.95, green: 0.95, blue: 0.97)
    private static let button = Color(red: 0.28, green: 0.28, blue: 0.29)
    private static let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                header
                    .padding(.bottom, 4)
                reportCard
                shakeCard
                    .padding(.top, 12)
                VStack(spacing: 10) {
                    if let failure {
                        Text(failure)
                            .font(.footnote)
                            .foregroundStyle(Color.red)
                            .multilineTextAlignment(.center)
                        // 上传不了（服务器拦着、没网）：改用系统的分享，把报告和截图直接发出去
                        Button(action: share) {
                            Text(L("改用分享发送"))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color(red: 0.2, green: 0.52, blue: 1))
                            .buttonStyle(.plain)
                            .disabled(phase != .editing)
                    }
                    submitButton
                }
                .padding(.top, 12)
                Text(L("提交的截图、描述和诊断信息（设备与 App 状态、最近的日志）会发给 Cuven，只用来诊断问题和改进 App。"))
                    .font(.footnote)
                    .foregroundStyle(Color(white: 0.45))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 28)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Self.page.ignoresSafeArea())
        .environment(\.colorScheme, .light)
        .interactiveDismissDisabled(phase == .sending)
        .onChange(of: phase) { _, p in onBusy(p == .sending) }
    }

    /// 顶上：居中「报告问题」，右上角白色圆钮的叉
    private var header: some View {
        ZStack {
            Text(L("报告问题"))
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.black)
                .accessibilityAddTraits(.isHeader)
            HStack {
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Color.black)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(Color.white))
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 1))
                        .shadow(color: Color.black.opacity(0.12), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
                // 外接键盘：Esc 关闭
                .keyboardShortcut(.cancelAction)
                .disabled(phase == .sending)
                .accessibilityLabel(L("关闭"))
            }
        }
    }

    /// 白卡片：截图（能去掉）+ 描述
    private var reportCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let screenshot, keepShot {
                thumbnail(screenshot)
            }
            TextField(L("描述遇到的问题，以及怎样操作会出现"), text: $text, axis: .vertical)
                .font(.body)
                .foregroundStyle(Color.black)
                .lineLimit(3...10)
                .focused($editing)
                .disabled(phase != .editing)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(Color.white))
    }

    private func thumbnail(_ image: UIImage) -> some View {
        let width: CGFloat = 128
        let height = min(190, max(80, width * image.size.height / max(1, image.size.width)))
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height, alignment: .top)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.black.opacity(0.12), lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { keepShot = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                        // 画出来还是 30 点的圆，点按区放到 44（HIG 最小点按区）
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(-1)
                .disabled(phase != .editing)
                .accessibilityLabel(L("去掉截图"))
            }
            .accessibilityLabel(L("当前页面的截图"))
    }

    /// 白卡片：晃动开关
    private var shakeCard: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("晃动 \(Self.device) 报告问题"))
                    .font(.body)
                    .foregroundStyle(Color.black)
                Text(L("在任意页面晃动 \(Self.device) 即可报告问题。"))
                    .font(.subheadline)
                    .foregroundStyle(Color(white: 0.45))
            }
            Spacer(minLength: 0)
            Toggle(L("晃动 \(Self.device) 报告问题"), isOn: $shake)
                .labelsHidden()
                .tint(Color(red: 0.2, green: 0.52, blue: 1))
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(Color.white))
    }

    /// 深灰胶囊「提交」：写了描述或带着截图才能点
    private var submitButton: some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !(keepShot && screenshot != nil)
        return Button(action: submit) {
            ZStack {
                switch phase {
                case .editing:
                    Text(L("提交"))
                case .sending:
                    ProgressView()
                        .tint(Color.white)
                case .sent:
                    Label(L("已提交，谢谢"), systemImage: "checkmark")
                }
            }
            .font(.title3.weight(.semibold))
            .foregroundStyle(Color.white)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 62)
            .background(Capsule().fill(Self.button.opacity(empty && phase == .editing ? 0.45 : 1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        // 外接键盘：⌘↩ 提交（描述框里回车是换行）
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(empty || phase != .editing)
    }

    private func share() {
        editing = false
        let shot = keepShot ? screenshot : nil
        let description = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let files = FeedbackCenter.shared.exportFiles(description: description, screenshot: shot) else { return }
        onShare(files)
    }

    private func submit() {
        guard phase == .editing else { return }
        editing = false
        failure = nil
        withAnimation(.easeOut(duration: 0.2)) { phase = .sending }
        let shot = keepShot ? screenshot : nil
        let description = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            do {
                _ = try await FeedbackCenter.shared.submit(description: description, screenshot: shot)
                Haptics.success()
                withAnimation(.easeOut(duration: 0.25)) { phase = .sent }
                UIAccessibility.post(notification: .announcement, argument: L("已提交，谢谢"))
                try? await Task.sleep(for: .milliseconds(1100))
                onClose()
            } catch {
                Haptics.error()
                // 服务器说了原因的照用；网络出错说清楚怎么了（不露系统的原话）
                let why: String
                if let e = error as? FeedbackError, let m = e.errorDescription {
                    why = m
                } else if (error as NSError).domain == NSURLErrorDomain {
                    why = FriendlyError.message(error)
                } else {
                    why = L("无法提交。请稍后再试。")
                }
                withAnimation(.easeOut(duration: 0.2)) {
                    failure = why
                    phase = .editing
                }
                // 旁白：红字出现在按钮上面，看不到的人也要知道没提交成
                UIAccessibility.post(notification: .announcement, argument: why)
            }
        }
    }
}
