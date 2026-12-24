import Foundation
import Observation

/// 手机挑片，让电视放：同一个账户在电视上开着 Emby / Jellyfin 的，可以叫它放这一部，手机当遥控器。
/// （自己的另一台 iPhone、iPad 不走这条，见 DeviceLink。）
/// 平时不出现：在那台服务器上见过能遥控的设备，长按菜单里才多一项「在其他设备上播放」。
/// 有没有这样的设备，在那台服务器的页面打开时顺便问一句（ExternalLive）：见到了的十分钟里不再问，没见到的隔一分钟
@MainActor
@Observable
final class ExternalScreens {
    static let shared = ExternalScreens()
    private static let key = "cuven_external_screens_v1"
    /// 见过以后这么久都没再见到，就当没有了
    private static let lasting: Double = 30 * 86_400

    /// 服务器 → 上次见到是什么时候
    private var seen: [String: Double]
    @ObservationIgnored private var asked: [String: (at: Date, found: Bool)] = [:]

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
        if let a = asked[id], Date().timeIntervalSince(a.at) < (a.found ? 600 : 60) { return }
        guard let s = Self.server(id) else { return }
        asked[id] = (Date(), false)
        Task {
            guard let l = try? await ExternalStore.shared.media(s, { try await $0.screens() }), !l.isEmpty else { return }
            asked[id] = (Date(), true)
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

/// 「在其他设备上播放」那张弹层开着的这一会儿。能放的有两种：自己别的 iPhone、iPad（DeviceLink），
/// 和这一部所在的那台服务器上的电视（Emby、Jellyfin 的 App）
@MainActor
@Observable
final class ExternalRemote {
    let path: String
    let title: String
    let series: String?
    let episode: Int?
    /// 那台服务器上能放的设备；nil：还没问回来
    private(set) var there: [ExternalScreen]?
    /// 正遥控哪一台
    private(set) var current: ExternalScreen?
    /// 叫它放了，它还没放起来
    private(set) var isStarting = false
    private(set) var problem: ExternalError?
    private(set) var trouble: Trouble?

    /// 没放成、断了：哪一台，怎么了
    struct Trouble: Equatable {
        enum Kind: Equatable {
            /// 叫了，它没有动静
            case silent
            /// 正忙着、那台上没有这一部、打不开
            case busy, missing, failed
            /// 遥控着的断了
            case lost
        }
        var kind: Kind
        var name: String
    }

    /// 这一部在哪台服务器上能找电视：片库里的没有
    @ObservationIgnored private let server: String?
    @ObservationIgnored private let item: String
    @ObservationIgnored private let source: String?
    /// 能不能送到自己别的设备上
    @ObservationIgnored private let isLinked: Bool
    /// 上次问到的位置是什么时候的：两次之间自己往前走
    @ObservationIgnored private var heard = Date()
    @ObservationIgnored private var told = Date.distantPast
    @ObservationIgnored private var began = Date.distantPast
    /// 在这张弹层上叫谁放过、停过了：不再自己认出「正放着这一部」的
    @ObservationIgnored private var touched = false
    @ObservationIgnored private var greeted = Set<String>()
    /// 自己的另一台：叫它做事的是第几句（在那以前的回话不算）、它第几次点的播放、上次回话是什么时候、最近一次说了什么
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var turn: Int?
    @ObservationIgnored private var answered = Date.distantPast
    @ObservationIgnored private var word = DeviceLink.Word()
    /// 正问着能不能把这一部交给云端
    @ObservationIgnored private var isAsking = false
    /// 多久问一次（秒）；叫它放了多久还没动静就算没放成
    @ObservationIgnored var pace = 3.0
    @ObservationIgnored var patience = 25.0
    /// 自己的另一台：叫它放以后、遥控着时，这么多秒一句回话都没有就算不在了
    @ObservationIgnored var silence = (starting: 10.0, playing: 20.0)

    init?(_ path: String, title: String, series: String? = nil, episode: Int? = nil) {
        let (id, key) = ExternalPath.split(path) ?? ("", ""), ids = key.split(separator: "~", maxSplits: 1).map(String.init)
        (self.path, self.title, self.series, self.episode) = (path, title, series, episode)
        (item, source) = (ids.first ?? "", ids.count > 1 ? ids[1] : nil)
        server = ids.isEmpty || ExternalScreens.server(id) == nil ? nil : id
        isLinked = DeviceLink.shared.carries(path)
        guard isLinked || server != nil else { return nil }
    }

    /// 菜单里要不要有「在其他设备上播放」
    static func offers(_ path: String) -> Bool { DeviceLink.shared.offers(path) || ExternalScreens.shared.offers(path) }

    /// 能放的设备：自己别的 iPhone、iPad 在前，那台服务器上的在后（同一台只列一次）。nil：还没问回来
    var screens: [ExternalScreen]? {
        let own = isLinked ? DeviceLink.shared.devices.map { ExternalScreen(id: $0.id, name: $0.name, app: "Cuven Max", device: $0.outside, isOwn: true) } : []
        guard let there else { return own.isEmpty && server != nil ? nil : own }
        return own + there.filter { s in !own.contains { $0.device != nil && $0.device == s.device } }
    }

    /// 自己服务器上的，也能找电视放
    var findsTV: Bool { server != nil }

    /// 弹层开着时隔几秒问一次；收起来就停
    func watch() async {
        let link = DeviceLink.shared
        if isLinked {
            link.remote = self
            link.reconnect()
        }
        async let far: Void = poll()
        await listen()
        await far
        if link.remote === self { link.remote = nil }
    }

    // MARK: 那台服务器上的电视

    private func poll() async {
        while server != nil, !Task.isCancelled {
            await ask()
            try? await Task.sleep(nanoseconds: UInt64(pace * 1e9))
        }
    }

    private func ask() async {
        guard let server, current?.isOwn != true else { return }
        do {
            let l = try await run { try await $0.screens() }
            guard !Task.isCancelled else { return }
            there = l
            if !l.isEmpty { ExternalScreens.shared.met(server) }
            guard current?.isOwn != true else { return }
            guard let c = current else {
                problem = nil
                // 点开时它正放着的就是这一部：直接当遥控器
                if !touched, !isAsking, let now = screens?.first(where: { !$0.isOwn && $0.playing?.item == item }) { (touched, current, heard) = (true, now, Date()) }
                return
            }
            // 刚叫它跳、暂停，它还没报上来：先信自己的
            guard Date().timeIntervalSince(told) > 2 else { return }
            // 会话的编号可能换了（那边重开过）：按设备名认
            let now = l.first { $0.id == c.id } ?? l.first { $0.name == c.name && $0.app == c.app }
            heard = Date()
            if let now, now.playing?.item == item {
                if isStarting { yield() }
                (current, isStarting, problem) = (now, false, nil)
                return
            }
            if isStarting {
                if Date().timeIntervalSince(began) > patience { drop(.silent) }
            } else {
                // 那边停了、换了别的，或者关了
                current = nil
            }
        } catch {
            let e = ExternalStore.plain(error)
            guard !Task.isCancelled, e != .cancelled, current?.isOwn != true else { return }
            // 遥控着的偶尔问不到，下一次再说。那台服务器已经移除了、要重新登录的，再问也问不到
            if ExternalScreens.server(server) == nil { (current, isStarting) = (nil, false) }
            guard current == nil else { return }
            there = there ?? []
            // 有自己别的设备可以挑：那台服务器连不连得上不要紧
            problem = isLinked && !DeviceLink.shared.devices.isEmpty ? nil : e
        }
    }

    private func run<T: Sendable>(_ body: @Sendable (EmbyClient) async throws -> T) async throws -> T {
        guard let s = server.flatMap(ExternalScreens.server) else { throw ExternalError.notFound }
        return try await ExternalStore.shared.media(s, body)
    }

    // MARK: 自己别的 iPhone、iPad（DeviceLink）

    private func listen() async {
        while isLinked, !Task.isCancelled {
            if let c = current {
                if c.isOwn { check(c) }
            } else if !touched {
                // 问一声：正放着这一部的，直接当它的遥控器
                for d in DeviceLink.shared.devices where greeted.insert(d.id).inserted { DeviceLink.shared.say("ask", to: d.id) }
            }
            try? await Task.sleep(nanoseconds: UInt64(pace * 1e9))
        }
    }

    /// 放到哪儿了。这台断着的时候（刚解锁）不算它没动静：连上以后从头数
    private func check(_ c: ExternalScreen) {
        let link = DeviceLink.shared
        link.say("ask", to: c.id)
        guard let since = link.since, Date().timeIntervalSince(max(since, answered)) > (isStarting ? silence.starting : silence.playing) else { return }
        drop(isStarting ? .silent : .lost)
    }

    /// 它回话了
    func heard(_ id: String, _ w: DeviceLink.Word) {
        let isOn = [.playing, .paused, .starting].contains(w.on)
        var c: ExternalScreen
        if let now = current {
            // 叫它做这一下以前说的不算
            guard now.isOwn, now.id == id, w.reply >= asked else { return }
            c = now
        } else {
            // 点开时它正放着的就是这一部：直接当遥控器
            guard !touched, !isAsking, isOn, w.path == path, let s = screens?.first(where: { $0.isOwn && $0.id == id }) else { return }
            (touched, turn, asked, c) = (true, nil, w.reply, s)
        }
        answered = Date()
        // 那边的人已经换了别的看
        if let turn, let now = w.turn, now != turn { return drop(nil) }
        turn = w.turn ?? turn
        switch w.on {
        case .playing, .paused, .starting:
            if isStarting, w.on != .starting { yield() }
            word = w
            c.playing = .init(item: w.path ?? path, title: named(w), show: nil, position: w.at, length: w.length ?? c.playing?.length, isPaused: w.on == .paused)
            (current, heard, isStarting, problem, trouble) = (c, Date(), w.on == .starting, nil, nil)
        case .idle: drop(nil)
        case .busy: drop(.busy)
        case .missing: drop(.missing)
        case .failed: drop(.failed)
        }
    }

    /// 房间服务说叫不到它：正等着它放的马上说；遥控着的可能只是断了一下，过一会儿还没回话才算
    func missed(_ id: String, _ k: Int) {
        guard let c = current, c.isOwn, c.id == id, isStarting, k >= asked else { return }
        drop(.silent)
    }

    /// 它自己接了下一集：片名跟着换
    private func named(_ w: DeviceLink.Word) -> String {
        guard let sp = w.series ?? series, let n = w.episode, n != episode, n < 1000 else { return title }
        let show = ExternalStore.shared.model?.displayTitle(path: w.path ?? path, seriesPath: sp, fallback: "") ?? ""
        return [show, L10n.t("第 \(n) 集")].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 那边放起来了：这台的小窗里正放着同一部的停下
    private func yield() {
        if PlayerCoordinator.shared.showing?.path == path { PlayerCoordinator.shared.pauseForMaintenance() }
    }

    private func drop(_ why: Trouble.Kind?) {
        trouble = why.map { Trouble(kind: $0, name: current?.name ?? "") }
        (current, isStarting, turn) = (nil, false, nil)
    }

    // MARK: 吩咐

    /// 叫 s 放。position 是 nil：这台没看过，从它自己记着的那儿起
    func start(on s: ExternalScreen, at position: Double?) async {
        guard !isStarting, !isAsking else { return }
        let length = ExternalStore.shared.model?.playback.entry(path)?.duration
        var now = s
        now.playing = .init(item: s.isOwn ? path : item, title: title, show: nil, position: position ?? 0, length: s.isOwn ? length.flatMap { $0 > 0 ? $0 : nil } : nil, isPaused: false)
        if s.isOwn {
            isAsking = true
            let may = await DeviceLink.shared.allowed(path)
            isAsking = false
            guard may else { return }
            (touched, turn, trouble, problem) = (true, nil, nil, nil)
            guard let k = DeviceLink.shared.say("play", to: s.id, path: path, series: series, episode: episode, at: position, length: length) else {
                trouble = Trouble(kind: .lost, name: s.name)
                return
            }
            (asked, word, current, isStarting, answered, heard) = (k, DeviceLink.Word(), now, true, Date(), Date())
            return
        }
        (touched, current, isStarting, problem, trouble) = (true, now, true, nil, nil)
        (began, heard) = (Date(), Date())
        do { try await run { [item, source] in try await $0.play(item, source: source, at: position ?? 0, on: s.id) } } catch {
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
        if c.isOwn { order(.stop) } else { try? await run { try await $0.tell(.stop, on: c.id) } }
        (current, isStarting, turn) = (nil, false, nil)
        return at
    }

    /// 停下来，接着在这台设备上放。回要放的那一条（自己的另一台放着的，可能已经是下一集了）；nil：还是原来那一部，位置记好了。
    /// 电视的等那台服务器记好停在哪儿，就从那儿起。它没记上的（那边没报），按这里看到的算
    func handOver() async -> WatchEntry? {
        let c = current, w = word, at = await stop(), store = ExternalStore.shared
        if c?.isOwn == true {
            // 它换到了别处那一份的（网慢、连不上），这台还是放原来的
            let next = w.series != nil && w.episode != nil && w.episode != episode
            return await DeviceLink.shared.entry(next ? w.path ?? path : path, series: next ? w.series : series, episode: next ? w.episode : episode, at: at, length: w.length)
        }
        func near() -> Bool { store.model?.playback.entries[path].map { abs($0.position - at) < 15 } == true }
        for _ in 0..<3 where !near() {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if let s = store.server(server) { await store.pullState(s) }
        }
        guard !near(), at > 30, var e = store.model?.playback.entries[path] else { return nil }
        (e.position, e.updated) = (at, Date())
        store.model?.playback.absorb([e], dropping: [])
        return nil
    }

    private func change(_ f: (inout ExternalScreen.Playing) -> Void) {
        guard var c = current, var p = c.playing else { return }
        f(&p)
        c.playing = p
        (current, heard, told) = (c, Date(), Date())
    }

    private func order(_ o: EmbyClient.RemoteOrder) {
        guard let c = current else { return }
        if c.isOwn {
            var at: Double?
            let what: String
            switch o {
            case .pause: what = "pause"
            case .resume, .toggle: what = "resume"
            case .stop: what = "stop"
            case .seek(let t): (what, at) = ("seek", t)
            }
            // 还不知道它第几次点的播放：说是哪一部
            if let k = DeviceLink.shared.say(what, to: c.id, turn: turn, path: turn == nil ? path : nil, at: at) { asked = k }
            return
        }
        Task { do { try await run { try await $0.tell(o, on: c.id) } } catch { problem = ExternalStore.plain(error) } }
    }
}
