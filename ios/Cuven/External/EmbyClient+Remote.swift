import Foundation

/// 同一个账户在别的设备上开着的 Emby / Jellyfin（多半是电视）。只有这个账户自己的、说了能遥控的：管理员看得见别人的，一概不列
struct ExternalScreen: Equatable, Sendable, Identifiable {
    struct Playing: Equatable, Sendable {
        var item: String
        /// 电影名、集名；一集的另有剧名
        var title: String
        var show: String?
        var position: Double
        var length: Double?
        var isPaused: Bool
    }

    /// 服务器给这个会话的编号
    var id: String
    /// 设备叫什么（「客厅电视」）；上面开着的是哪个 App
    var name: String
    var app: String?
    var playing: Playing?
    /// 它报给服务器的设备编号
    var device: String?
    /// 自己的另一台 iPhone、iPad：不经那台服务器（DeviceLink），id 是它在 Cuven 的编号
    var isOwn = false
}

private struct EmbySession: Decodable {
    private struct Item: Decodable {
        var id: String?, name: String?, show: String?, ticks: Int64?
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            (id, name, show, ticks) = (f.text("Id"), f.text("Name"), f.text("SeriesName"), f.long("RunTimeTicks"))
        }
    }
    private struct State: Decodable {
        var ticks: Int64?, paused: Bool
        init(from d: Decoder) throws {
            let f = try EmbyFields(d)
            (ticks, paused) = (f.long("PositionTicks"), f.flag("IsPaused"))
        }
    }
    var user: String?, device: String?, screen: ExternalScreen?

    init(from d: Decoder) throws {
        let f = try EmbyFields(d), item: Item? = f.one("NowPlayingItem"), state: State? = f.one("PlayState"), kinds: [String] = f.list("PlayableMediaTypes")
        (user, device) = (f.text("UserId"), f.text("DeviceId"))
        guard let id = f.text("Id"), f.flag("SupportsRemoteControl"), kinds.isEmpty || kinds.contains("Video") else { return }
        var one = ExternalScreen(id: id, name: f.text("DeviceName") ?? f.text("Client") ?? "", app: f.text("Client"), device: device)
        if let i = item?.id {
            one.playing = .init(item: i, title: item?.name ?? "", show: item?.show, position: Double(state?.ticks ?? 0) / 10_000_000,
                                length: item?.ticks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil }, isPaused: state?.paused == true)
        }
        screen = one
    }
}

extension EmbyClient {
    enum RemoteOrder: Equatable, Sendable { case pause, resume, toggle, stop, seek(Double) }

    /// 能叫它放片的别的设备
    func screens() async throws -> [ExternalScreen] {
        guard let me = userId else { throw ExternalError.signIn }
        let l: [EmbySession] = try Self.decode(try await call("GET", "/Sessions", [("ControllableByUserId", me)], limit: 4 << 20, timeout: 10))
        return l.compactMap { $0.user?.caseInsensitiveCompare(me) == .orderedSame && $0.device != device.id ? $0.screen : nil }
    }

    /// 叫那台设备从 position 放这一份
    func play(_ item: String, source: String?, at position: Double, on screen: String) async throws {
        let q = [("ItemIds", item), ("StartPositionTicks", String(Int64(max(0, position) * 10_000_000))), ("PlayCommand", "PlayNow")]
        _ = try await call("POST", "/Sessions/\(Self.escape(screen))/Playing", q + (source.map { [("MediaSourceId", $0)] } ?? []), timeout: 10)
    }

    func tell(_ o: RemoteOrder, on screen: String) async throws {
        let (name, q): (String, [(String, String)])
        switch o {
        case .pause: (name, q) = ("Pause", [])
        case .resume: (name, q) = ("Unpause", [])
        case .toggle: (name, q) = ("PlayPause", [])
        case .stop: (name, q) = ("Stop", [])
        case .seek(let t): (name, q) = ("Seek", [("SeekPositionTicks", String(Int64(max(0, t) * 10_000_000)))])
        }
        _ = try await call("POST", "/Sessions/\(Self.escape(screen))/Playing/\(name)", q, timeout: 10)
    }
}
