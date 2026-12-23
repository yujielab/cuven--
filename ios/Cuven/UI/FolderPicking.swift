import SwiftUI
import UniformTypeIdentifiers

// MARK: - 「Cuven Smart Library」里选取文件夹
//
// 用户加「文件」里的文件夹（移动硬盘、连着的共享、我的 iPhone、iCloud 云盘）时没有地址要填、没有登录：开的就是系统的选取器。
// 选好了记下书签，交回来一份还没收进来的（ExternalStore.picked）；往下和别的几种一样。记不下的说一声

/// 选好了、等着收进来的那一个：放得进 sheet(item:)
final class PickedFolder: Hashable {
    let draft: ExternalConnect.Draft
    init(_ d: ExternalConnect.Draft) { draft = d }
    static func == (a: PickedFolder, b: PickedFolder) -> Bool { a === b }
    func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
}

struct FolderPicking: ViewModifier {
    @Binding var isPresented: Bool
    /// 给加过的哪一个重新选取；新加的是 nil
    var id: String?
    let picked: (ExternalConnect.Draft) -> Void
    @State private var problem: ExternalError? = nil

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): take(url)
                case .failure: problem = .unplugged
                }
            }
            .alert(L("无法打开此文件夹"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), presenting: problem) { _ in
                Button(L("好"), role: .cancel) {}
            } message: { e in
                Text(e.message)
            }
    }

    private func take(_ url: URL) {
        Task { @MainActor in
            do {
                let d = try await ExternalStore.shared.picked(url, for: id)
                // 选取器还在往下收：等它收完再升起下一张
                try? await Task.sleep(nanoseconds: 600_000_000)
                picked(d)
            } catch {
                let e = ExternalStore.plain(error)
                guard e != .cancelled else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                problem = e
                Haptics.error()
            }
        }
    }
}
