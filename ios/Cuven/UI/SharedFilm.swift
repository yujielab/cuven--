import SwiftUI

/// 点开了朋友分享的影片（https://watch.cuven.us/s?key=…、cuven://share?key=…）：收进来，打开它的详情页
/// （用户要求「分享仅让对方打开相同的详情页就可以了」）。链接里带着房间的先去加入页，散场了才到这里（WatchLobbyView.load）
@MainActor
@Observable
final class SharedFilm {
    static let shared = SharedFilm()

    /// 要推进哪一页（RootView 接过去就清掉）
    var route: Route?
    /// 打不开的：说这一句（RootView 弹出来）
    var problem: String?

    @ObservationIgnored weak var model: AppModel?
    /// 还没登录时点开的：登录以后再打开
    @ObservationIgnored private var pending: String?
    @ObservationIgnored private var job: Task<Void, Never>?

    private init() {}

    func open(_ key: String, model m: AppModel? = nil) {
        model = m ?? model
        guard !DemoData.enabled else { return }
        guard TokenBroker.stored() != nil else {
            pending = key
            return
        }
        pending = nil
        job?.cancel()
        job = Task {
            do {
                let g = try await ExternalGifts.shared.open(key)
                guard !Task.isCancelled else { return }
                await show(g)
            } catch {
                guard !Task.isCancelled else { return }
                problem = (error as? ExternalGifts.Trouble ?? .offline).text
            }
        }
    }

    /// 登录了（CuvenApp）
    func loggedIn() { if let key = pending { open(key) } }

    /// 收到过的、自己分享的里点了一部
    func show(_ g: ExternalGift) async { await show(g.film.path, or: g.items.first?.path) }

    /// 打开这一部、这一季的详情页。在自己服务器上的，清单里可能还没有它：先去取一次，最多等 8 秒
    func show(_ path: String, or file: String? = nil) async {
        guard let model else { return }
        let store = ExternalStore.shared
        await store.waitReady()
        if store.server(ExternalPath.server(of: path)) != nil {
            _ = try? await ExternalStore.first(Task {
                if ExternalPath.tv(path) != nil { try? await store.open(show: path) } else { await store.open(film: path) }
            }, within: 8)
        } else {
            await store.shelve()
        }
        guard !Task.isCancelled else { return }
        if ExternalPath.tv(path) != nil {
            route = model.season(path: path).map { .series($0) }
        } else {
            route = (model.video(path: path) ?? file.flatMap { model.video(path: $0) } ?? model.videos.first { $0.path.hasPrefix(path + "~") }).map { .movie(model.lead(of: $0)) }
        }
        if route == nil { problem = ExternalGifts.Trouble.offline.text }
    }
}

/// 挂在 RootView 上：收进来了就推进那一页，打不开的说一声
struct SharedFilmOpener: ViewModifier {
    let go: (Route) -> Void

    private var film: SharedFilm { .shared }

    func body(content: Content) -> some View {
        content
            .onChange(of: film.route) { _, r in
                guard let r else { return }
                film.route = nil
                go(r)
            }
            .alert(L("无法打开这个分享"), isPresented: Binding(get: { film.problem != nil }, set: { if !$0 { film.problem = nil } })) {
                Button(L("好"), role: .cancel) {}
            } message: {
                Text(film.problem ?? "")
            }
    }
}
