import SwiftUI

extension View {
    /// 这一页开着时听着这几份影片所在的服务器（ExternalLive）：在别的设备上看到哪儿、看完了，这里马上跟着。片库里的不用听
    func listens(to paths: [String]) -> some View { modifier(ExternalListening(servers: Set(paths.compactMap { ExternalPath.server(of: $0) }))) }

    func listens(toServer id: String) -> some View { modifier(ExternalListening(servers: [id])) }
}

/// 剧集页列着的那几集：别的设备上看完了、看到一半了，页上马上跟着变
struct ExternalMarksFollower: ViewModifier {
    @Binding var files: [EpisodeFile]

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: ExternalLive.marked)) { n in
            guard let marks = n.object as? [String: ExternalState] else { return }
            for i in files.indices {
                if let x = marks[String(files[i].path.prefix { $0 != "~" })] { files[i].state = x }
            }
        }
    }
}

private struct ExternalListening: ViewModifier {
    let servers: Set<String>
    @State private var held: Set<String> = []
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onAppear { shown = true; turn(to: servers) }
            .onChange(of: servers) { _, now in if shown { turn(to: now) } }
            .onDisappear { shown = false; turn(to: []) }
    }

    private func turn(to now: Set<String>) {
        for id in now.subtracting(held) { ExternalLive.shared.hold(id) }
        for id in held.subtracting(now) { ExternalLive.shared.release(id) }
        held = now
    }
}
