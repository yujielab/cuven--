import Foundation
import Observation

/// 手机挑片，让电视放：同一个账户在电视上开着 Emby / Jellyfin 的，可以叫它放这一部，手机当遥控器。
/// 平时不出现：在那台服务器上见过能遥控的设备，长按菜单里才多一项「在其他设备上播放」。
/// 有没有这样的设备，在那台服务器的页面打开时顺便问一句（ExternalLive），一台十分钟里只问一次
@MainActor
@Observable
final class ExternalScreens {
    static let shared = ExternalScreens()
    private static let key = "cuven_external_screens_v1"
    /// 见过以后这么久都没再见到，就当没有了
    private static let lasting: Double = 30 * 86_400

    /// 服务器 → 上次见到是什么时候
    private var seen: [String: Double]
    @ObservationIgnored private var asked: [String: Date] = [:]

    private init() { seen = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Double] ?? [:] }

    /// 菜单里要不要有这一项。一季、整部剧的没有：要放的是一部片、一集
    func offers(_ path: String) -> Bool {
        guard let (id, _) = ExternalPath.split(path), ExternalPath.tv(path) == nil, let at = seen[id], Date().timeIntervalSince1970 - at < Self.lasting else { return false }
        return Self.server(id) != nil && !ExternalStore.shared.isSplit(path) && !ExternalMore.shared.isExtra(path)
    }

    /// 只有真的 Emby、Jellyfin 有这个；要人重新登录的不问
    fileprivate static func server(_ id: String) -> ExternalServer? {
        guard let s = ExternalStore.shared.server(id), s.kind == .jellyfin || s.kind == .emby && s.loose == false, !ExternalStore.shared.needsHand(id) else { return nil }
        return s
    }

    func look(_ id: String) {
        guard Date().timeIntervalSince(asked[id] ?? .distantPast) > 600, let s = Self.server(id) else { return }
        asked[id] = Date()
        Task {
            guard let l = try? await ExternalStore.shared.media(s, { try await $0.screens() }), !l.isEmpty else { return }
            met(id)
        }
    }

    fileprivate func met(_ id: String) {
        let now = Date().timeIntervalSince1970
        guard now - (seen[id] ?? 0) > 86_400 else { return }
        seen = seen.filter { now - $0.value < Self.lasting }
        seen[id] = now
        UserDefaults.standard.set(seen, forKey: Self.key)
    }
}

/// 「在其他设备上播放」那张弹层开着的这一会儿
@MainActor
@Observable
final class ExternalRemote {
    let path: String
    let title: String
    /// 能放的设备；nil：还没问回来
    private(set) var screens: [ExternalScreen]?
    /// 正遥控哪一台
    private(set) var current: ExternalScreen?
    /// 叫它放了，它还没放起来
    private(set) var isStarting = false
    private(set) var problem: ExternalError?
    /// 叫了，它没有动静
    private(set) var isSilent = false

    @ObservationIgnored private let server: String
    @ObservationIgnored private let item: String
    @ObservationIgnored private let source: String?
    /// 上次问到的位置是什么时候的：两次之间自己往前走
    @ObservationIgnored private var heard = Date()
    @ObservationIgnored private var told = Date.distantPast
    @ObservationIgnored private var began = Date.distantPast
    /// 多久问一次（秒）；叫它放了多久还没动静就算没放成
    @ObservationIgnored var pace = 3.0
    @ObservationIgnored var patience = 25.0

    init?(_ path: String, title: String) {
        guard let (id, key) = ExternalPath.split(path) else { return nil }
        let ids = key.split(separator: "~", maxSplits: 1).map(String.init)
        guard let item = ids.first else { return nil }
        (self.path, self.title, server, self.item, source) = (path, title, id, item, ids.count > 1 ? ids[1] : nil)
    }

    /// 弹层开着时隔几秒问一次；收起来就停
    func watch() async {
        while !Task.isCancelled {
            await ask()
            try? await Task.sleep(nanoseconds: UInt64(pace * 1e9))
        }
    }

    private func ask() async {
        do {
            let l = try await run { try await $0.screens() }
            guard !Task.isCancelled else { return }
            screens = l
            if !l.isEmpty { ExternalScreens.shared.met(server) }
            guard let c = current else { problem = nil; return }
            // 刚叫它跳、暂停，它还没报上来：先信自己的
            guard Date().timeIntervalSince(told) > 2 else { return }
            // 会话的编号可能换了（那边重开过）：按设备名认
            let now = l.first { $0.id == c.id } ?? l.first { $0.name == c.name && $0.app == c.app }
            heard = Date()
            if let now, now.playing?.item == item { (current, isStarting, problem) = (now, false, nil); return }
            if isStarting {
                if Date().timeIntervalSince(began) > patience { (isStarting, current, isSilent) = (false, nil, true) }
            } else {
                // 那边停了、换了别的，或者关了
                current = nil
            }
        } catch {
            let e = ExternalStore.plain(error)
            guard !Task.isCancelled, e != .cancelled else { return }
            // 遥控着的偶尔问不到，下一次再说。那台服务器已经移除了、要重新登录的，再问也问不到
            if ExternalScreens.server(server) == nil { (current, isStarting) = (nil, false) }
            if current == nil { (screens, problem) = (screens ?? [], e) }
        }
    }

    private func run<T: Sendable>(_ body: @Sendable (EmbyClient) async throws -> T) async throws -> T {
        guard let s = ExternalScreens.server(server) else { throw ExternalError.notFound }
        return try await ExternalStore.shared.media(s, body)
    }

    /// 叫 s 从 position 放
    func start(on s: ExternalScreen, at position: Double) async {
        guard !isStarting else { return }
        var now = s
        now.playing = .init(item: item, title: title, show: nil, position: position, length: nil, isPaused: false)
        (current, isStarting, problem, isSilent) = (now, true, nil, false)
        (began, heard) = (Date(), Date())
        do { try await run { [item, source] in try await $0.play(item, source: source, at: position, on: s.id) } } catch {
            (current, isStarting, problem) = (nil, false, ExternalStore.plain(error))
        }
    }

    /// 现在放到第几秒
    func position(at now: Date) -> Double {
        guard let p = current?.playing else { return 0 }
        let t = p.isPaused || isStarting ? p.position : p.position + max(0, now.timeIntervalSince(heard))
        return min(max(0, t), p.length ?? .greatestFiniteMagnitude)
    }

    func toggle() {
        guard let p = current?.playing else { return }
        let at = position(at: Date())
        change { $0.position = at; $0.isPaused.toggle() }
        order(p.isPaused ? .resume : .pause)
    }

    func seek(to t: Double) {
        guard let p = current?.playing else { return }
        let t = min(max(0, t), p.length.map { max(0, $0 - 1) } ?? t)
        change { $0.position = t }
        order(.seek(t))
    }

    /// 停下来；回它停在第几秒
    @discardableResult
    func stop() async -> Double {
        let at = position(at: Date())
        guard let c = current else { return at }
        try? await run { try await $0.tell(.stop, on: c.id) }
        current = nil
        return at
    }

    /// 停下来，等那台服务器记好停在哪儿：接着在这台设备上放，就从那儿起。它没记上的（那边没报），按这里看到的算
    func handOver() async {
        let at = await stop(), store = ExternalStore.shared
        func near() -> Bool { store.model?.playback.entries[path].map { abs($0.position - at) < 15 } == true }
        for _ in 0..<3 where !near() {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if let s = store.server(server) { await store.pullState(s) }
        }
        guard !near(), at > 30, var e = store.model?.playback.entries[path] else { return }
        (e.position, e.updated) = (at, Date())
        store.model?.playback.absorb([e], dropping: [])
    }

    private func change(_ f: (inout ExternalScreen.Playing) -> Void) {
        guard var c = current, var p = c.playing else { return }
        f(&p)
        c.playing = p
        (current, heard, told) = (c, Date(), Date())
    }

    private func order(_ o: EmbyClient.RemoteOrder) {
        guard let c = current else { return }
        Task { do { try await run { try await $0.tell(o, on: c.id) } } catch { problem = ExternalStore.plain(error) } }
    }
}
