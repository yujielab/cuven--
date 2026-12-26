import Foundation

/// 这台也能被点名：自己的另一台设备「在其他设备上播放」、电视遥控、家里的自动化，都可以叫它放。
/// 只在 App 开着、和那台服务器的长连接连着时（ExternalLive）；只听这个账户自己说的；正一起看着的不听
extension ExternalStore {
    /// 服务器说：放这一个条目，从 position 起
    func summoned(_ s: ExternalServer, _ item: String, at position: Double) async {
        guard ready, let model, let uid = user, PlayerCoordinator.shared.isSummonable, let r = try? await media(s, { try await $0.marks(of: [item]) }).list.first(where: { $0.item == item }) else { return }
        // 清单里还没有的先收进来：片名、是哪一季的都从那儿来
        let c = catalogs[s.id] ?? ExternalCatalog(), lacks = r.movie ? c.movie(item) == nil ? item : nil : r.show.flatMap { c.show($0) == nil ? $0 : nil }
        if let lacks {
            guard let found = try? await media(s, { try await $0.titles([lacks], brief: true) }), !found.isEmpty else { return }
            for t in found { catalogs[s.id, default: ExternalCatalog()].put(t, now: 0) }
        }
        _ = grow(s.id, [r])
        // 不听的话进度也不能动：等着的这会儿里可能开始一起看了
        guard user == uid, PlayerCoordinator.shared.isSummonable, server(s.id) != nil, let cat = catalogs[s.id],
              var e = Self.entry(r, s.id, cat, model.playback.entries.values.filter { ExternalPath.server(of: $0.path) == s.id }) else { return }
        (e.position, e.updated, e.queued) = (max(0, position), Date(), nil)
        model.playback.absorb([e], dropping: [])
        Perf.log("external \(s.kind.rawValue) asked this device to play")
        PlayerCoordinator.shared.summoned(e, model: model, by: "")
    }
}

extension EmbyClient {
    /// 告诉服务器这台能被点名放片
    func offer() async throws {
        _ = try await call("POST", "/Sessions/Capabilities/Full", body: ["PlayableMediaTypes": ["Video"], "SupportedCommands": [String](), "SupportsMediaControl": true, "SupportsPersistentIdentifier": true], timeout: 10)
    }
}
