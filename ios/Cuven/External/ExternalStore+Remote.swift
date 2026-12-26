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
    /// 说的是哪一部。那边自己接了下一集，再叫谁放、回到这台放，都是那一集
    struct Film: Equatable {
        var path: String
        var title: String
        var series: String?
        var episode: Int?
    }
    private(set) var film: Film
    var path: String { film.path }
    var title: String { film.title }
    /// 那台服务器上能放的设备；nil：还没问回来
    private(set) var there: [ExternalScreen]?
    /// 正遥控哪一台
    private(set) var current: ExternalScreen?
    /// 叫它放了，它还没放起来
    private(set) var isStarting = false
    /// 自己的另一台：刚才断过，还没听它说现在放到哪儿。这时候的时间是猜的，先不让跳
    private(set) var isBehind = false
    /// 弹层刚打开，这台自己还没连上：先等几秒，不说没有设备
    private(set) var isSettling = true
    private(set) var problem: ExternalError?
    private(set) var trouble: Trouble?
    /// 还没挑的几台正放着什么（弹层打开时问的那一声，它们回的）：一点就把那边的换掉了，先看得见
    private(set) var others: [String: DeviceLink.Word] = [:]

    /// 没放成、断了：哪一台，怎么了
    struct Trouble: Equatable {
        enum Kind: Equatable {
            /// 叫了，它没有动静
            case silent
            /// 听到了，那边的人又点了取消（没放起来就关了）
            case closed
            /// 正忙着、那台上没有这一部、打不开
            case busy, missing, failed
            /// 遥控着的断了
            case lost
        }
        var kind: Kind
        var name: String
    }

    /// 能不能送到自己别的设备上、能不能在那台服务器上找电视（片库里的没有）
    @ObservationIgnored private let isLinked: Bool
    @ObservationIgnored private let server: String?
    /// 弹层打开时说的那一份：那时看到哪儿了只算它的
    @ObservationIgnored private let before: String
    /// 上次问到的位置是什么时候的：两次之间自己往前走。noted：那时候自己这边记着这一部第几秒
    @ObservationIgnored private var heard = Date()
    @ObservationIgnored private var noted: (path: String, at: Double?) = ("", nil)
    @ObservationIgnored private var told = Date.distantPast
    @ObservationIgnored private var began = Date.distantPast
    /// 在这张弹层上叫谁放过、停过了：不再自己认出「正放着这一部」的
    @ObservationIgnored private var touched = false
    @ObservationIgnored private var greeted = Set<String>()
    /// 停下来、断开时放到哪儿（哪一集、第几秒，和上面那两样）：再叫谁放就从这儿起，不回到弹层刚打开时的那一处
    @ObservationIgnored private var left: (episode: Int?, at: Double, heard: Date, noted: (path: String, at: Double?))?
    /// 自己的另一台：叫它做事的是第几句（在那以前的回话不算）、它第几次点的播放、上次回话是什么时候、最近一次说了什么
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var turn: Int?
    /// 断开的那一台、那一次播放：它回来了、还是那一次，就接着当它的遥控器（可能已经放到后面几集了）
    @ObservationIgnored private var parted: (id: String, turn: Int)?
    @ObservationIgnored private var answered = Date.distantPast
    @ObservationIgnored private var word = DeviceLink.Word()
    /// 这一次叫它放的：那一句它回了没有；放起来过没有（放起来以后再「正在打开」，是它自己接下一集）
    @ObservationIgnored private var isTaken = false
    @ObservationIgnored private var ran = false
    /// 正问着能不能把这一部交给云端
    @ObservationIgnored private var isAsking = false
    /// 多久问一次（秒）；叫它放了多久还没动静就算没放成
    @ObservationIgnored var pace = 3.0
    @ObservationIgnored var patience = 25.0
    /// 自己的另一台：叫它放以后、遥控着时，这么多秒一句回话都没有就算不在了
    @ObservationIgnored var silence = (starting: 10.0, playing: 20.0)

    init?(_ path: String, title: String, series: String? = nil, episode: Int? = nil) {
        film = Film(path: path, title: title, series: series, episode: episode)
        before = path
        server = ExternalPath.server(of: path).flatMap { ExternalScreens.server($0)?.id }
        isLinked = DeviceLink.shared.carries(path)
        guard isLinked || server != nil else { return nil }
    }

    /// 从顶上那颗小胶囊打开的：已经知道是哪一台、哪一次播放，直接是它的遥控器。时间是上次听到的，等它说了再让跳
    convenience init?(_ s: DeviceLink.Session) {
        self.init(s.film.path, title: s.film.title, series: s.film.series, episode: s.film.episode)
        (word, touched, isTaken, ran, turn, asked) = (s.word, true, s.isTaken, s.ran, s.turn, s.since)
        let item = s.word.path ?? path
        current = ExternalScreen(id: s.id, name: s.name, app: "Cuven Max", playing: .init(item: item, title: named(s.word), show: nil, position: s.word.at, length: s.word.length, isPaused: s.word.on == .paused), isOwn: true)
        isStarting = s.word.on == .starting
        isBehind = !isStarting
        listened(item)
        (heard, answered) = (s.heard, Date())
    }

    /// 收起来时自己的那台还放着：留给顶上那颗小胶囊。电视的不留（要去问那台服务器）
    private var session: DeviceLink.Session? {
        guard let c = current, c.isOwn, let p = c.playing else { return nil }
        var w = isTaken ? word : DeviceLink.Word(on: .starting, path: path, series: film.series, episode: film.episode)
        // 刚按的暂停、跳，它还没报上来：信自己的
        if !isStarting { w.on = p.isPaused ? .paused : .playing }
        (w.at, w.length) = (p.position, p.length)
        return DeviceLink.Session(id: c.id, name: c.name, film: film, word: w, heard: heard, turn: turn, since: asked, isTaken: isTaken, ran: ran)
    }

    /// 在那台服务器上是哪个条目、哪一份
    private var item: String { ExternalPath.split(path).map { String($0.rest.prefix { $0 != "~" }) } ?? "" }
    private var source: String? { path.firstIndex(of: "~").map { String(path[path.index(after: $0)...]) } }

    /// 菜单里要不要有「在其他设备上播放」
    static func offers(_ path: String) -> Bool { DeviceLink.shared.offers(path) || ExternalScreens.shared.offers(path) }

    /// 能放的设备：自己别的 iPhone、iPad 在前，那台服务器上的在后（同一台只列一次）。nil：还没问回来
    var screens: [ExternalScreen]? {
        let link = DeviceLink.shared
        let own = isLinked ? link.devices.map { ExternalScreen(id: $0.id, name: $0.name, app: "Cuven Max", device: $0.outside, isOwn: true) } : []
        if own.isEmpty, isLinked, isSettling, !link.isUp, there?.isEmpty != false { return nil }
        guard let there else { return own.isEmpty && server != nil ? nil : own }
        return own + there.filter { s in !own.contains { $0.device != nil && $0.device == s.device } }
    }

    /// 一台都没有时说什么
    enum Hint { case offline, outdated, open, openTV }
    var hint: Hint {
        let link = DeviceLink.shared
        if isLinked, link.isOutdated { return .outdated }
        if isLinked, !link.isUp, server == nil { return .offline }
        return server == nil ? .open : .openTV
    }

    /// 名单上的这一台正放着什么、停没停着；没在放的是 nil，说不出片名的是空的
    func doing(_ s: ExternalScreen) -> (title: String, isPaused: Bool)? {
        guard s.isOwn else { return s.playing.map { (($0.show ?? "").isEmpty ? $0.title : $0.show ?? "", $0.isPaused) } }
        return others[s.id].map { w in
            (w.path.flatMap { ExternalStore.shared.model?.displayTitle(path: $0, seriesPath: w.series, fallback: "") } ?? "", w.on == .paused)
        }
    }

    /// 弹层开着时隔几秒问一次；收起来就停
    func watch() async {
        let link = DeviceLink.shared
        if isLinked {
            link.remote = self
            link.reconnect()
        }
        async let far: Void = poll()
        async let calm: Void = settle()
        await listen()
        _ = await (far, calm)
        guard link.remote === self else { return }
        link.remote = nil
        if let session { link.keep(session) }
    }

    private func settle() async {
        try? await Task.sleep(nanoseconds: UInt64(pace * 1.7e9))
        isSettling = false
    }

    // MARK: 那台服务器上的电视

    private func poll() async {
        while server != nil, !Task.isCancelled {
            await inquire()
            try? await Task.sleep(nanoseconds: UInt64(pace * 1e9))
        }
    }

    private func inquire() async {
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
                if !touched, !isAsking, let now = screens?.first(where: { !$0.isOwn && $0.playing?.item == item }) {
                    (touched, current) = (true, now)
                    listened(path)
                }
                return
            }
            // 刚叫它跳、暂停，它还没报上来：先信自己的
            guard Date().timeIntervalSince(told) > 2 else { return }
            // 会话的编号可能换了（那边重开过）：按设备名认
            let now = l.first { $0.id == c.id } ?? l.first { $0.name == c.name && $0.app == c.app }
            if let now, now.playing?.item == item {
                if isStarting { yield() }
                (current, isStarting, problem) = (now, false, nil)
                listened(path)
                return
            }
            if isStarting {
                if Date().timeIntervalSince(began) > patience { drop(.silent) }
            } else {
                // 那边停了、换了别的，或者关了
                drop(nil)
            }
        } catch {
            let e = ExternalStore.plain(error)
            guard !Task.isCancelled, e != .cancelled, current?.isOwn != true else { return }
            // 遥控着的偶尔问不到，下一次再说。那台服务器已经移除了、要重新登录的，再问也问不到
            if current != nil, ExternalScreens.server(server) == nil { drop(nil) }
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
            ask()
            try? await Task.sleep(nanoseconds: UInt64(pace * 1e9))
        }
    }

    /// 遥控着的问它放到哪儿了；还没挑的问一声正放着什么：就是这一部的，直接当它的遥控器。
    /// again：刚连上，名单刚变
    func ask(again: Bool = false) {
        let link = DeviceLink.shared
        guard let c = current else {
            guard !touched else { return }
            // 名单重发过：刚才那一声可能没人听见（那条连接早断了），再问一遍
            if again { greeted = [] }
            for d in link.devices where greeted.insert(d.id).inserted { link.say("ask", to: d.id) }
            return
        }
        guard c.isOwn else { return }
        link.say("ask", to: c.id)
        // 这台断着的时候（刚解锁）不算它没动静：连上以后从头数
        guard !again, let since = link.since, Date().timeIntervalSince(max(since, answered)) > (isStarting && !ran ? silence.starting : silence.playing) else { return }
        drop(isStarting && !ran ? .silent : .lost)
    }

    /// 这台断开了：手上的时间是老的
    func linkLost() {
        if current?.isOwn == true, !isStarting { isBehind = true }
    }

    /// 它回话了
    func heard(_ id: String, _ w: DeviceLink.Word) {
        let isOn = [.playing, .paused, .starting].contains(w.on)
        var c: ExternalScreen
        if let now = current {
            // 叫它做这一下以前说的不算
            guard now.isOwn, now.id == id, w.reply >= asked else { return }
            // 还没回「放」那一句，先回了后面的：那一句没送到，说的是它自己在放的
            guard isTaken || w.reply == asked else { return }
            (isTaken, c) = (true, now)
        } else {
            if (isOn ? w : nil) != others[id] { others[id] = isOn ? w : nil }
            // 点开时它正放着的就是这一部，或者刚才断开的那一次还放着：直接当遥控器
            guard !touched, !isAsking, isOn, w.path == path || parted.map({ $0.id == id && $0.turn == w.turn }) == true, let s = screens?.first(where: { $0.isOwn && $0.id == id }) else { return }
            (touched, isTaken, turn, asked, c) = (true, true, nil, w.reply, s)
        }
        (answered, isBehind) = (Date(), false)
        // 那边的人已经换了别的看
        if let turn, let now = w.turn, now != turn {
            others[id] = isOn ? w : nil
            return drop(nil)
        }
        // 别的手机叫它放别的，它还在找：说的不是这一次，放起来了（不是这一次的）再说
        if turn != nil, w.turn == nil, isOn { return }
        turn = w.turn ?? turn
        switch w.on {
        case .playing, .paused, .starting:
            if isStarting, w.on != .starting { yield() }
            if w.on != .starting { ran = true }
            word = w
            c.playing = .init(item: w.path ?? path, title: named(w), show: nil, position: w.at, length: w.length ?? c.playing?.length, isPaused: w.on == .paused)
            (current, isStarting, problem, trouble) = (c, w.on == .starting, nil, nil)
            listened(w.path ?? path)
        // 没放起来就关了的（那边的人点了取消）说一声；放着放着关了的不用
        case .idle: drop(isStarting && !ran ? .closed : nil)
        case .busy: drop(.busy)
        case .missing: drop(.missing)
        case .failed: drop(.failed)
        }
    }

    /// 房间服务说叫不到它：正等着它放的马上说；遥控着的可能只是断了一下，过一会儿还没回话才算
    func missed(_ id: String, _ k: Int) {
        guard let c = current, c.isOwn, c.id == id, k >= asked else { return }
        if isStarting, !ran { drop(.silent) } else { isBehind = true }
    }

    private func listened(_ p: String) { (heard, noted) = (Date(), (p, ExternalStore.shared.model?.playback.entry(p)?.position)) }

    /// 它自己接了下一集：片名跟着换
    private func named(_ w: DeviceLink.Word) -> String {
        guard let sp = w.series ?? film.series, let n = w.episode, n != film.episode, n < 1000 else { return title }
        let show = ExternalStore.shared.model?.displayTitle(path: w.path ?? path, seriesPath: sp, fallback: "") ?? ""
        return [show, L10n.t("第 \(n) 集")].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 那边放起来了：这台的小窗里正放着同一部的停下
    private func yield() {
        if PlayerCoordinator.shared.showing?.path == path { PlayerCoordinator.shared.pauseForMaintenance() }
    }

    private func drop(_ why: Trouble.Kind?) {
        let gone = current
        DeviceLink.shared.forget()
        trouble = why.map { Trouble(kind: $0, name: gone?.name ?? "") }
        // 断开的不知道它后来放没放：按它最后说的那一处
        if !isStarting, let p = gone?.playing { leave(at: why == .lost ? p.position : reached) }
        // 只是断了：它回来了、还放着，再认回来
        if why == .lost, let gone {
            (touched, parted) = (false, turn.map { (gone.id, $0) })
            greeted.remove(gone.id)
        }
        (current, isStarting, isBehind, turn) = (nil, false, false, nil)
    }

    private func leave(at t: Double) { left = (word.episode ?? film.episode, t, heard, noted) }

    /// 停在哪儿了：它最后说的那一处；它说完以后自己这边又记上来新的（手机锁着的那会儿它一直在放），听记着的。
    /// 自己服务器上的，记着的时间是什么时候开始放的，比不出先后（ExternalMark）：看那一处变没变。nil：说的不是现在这一集
    private var place: Double? {
        guard let left, left.episode == film.episode else { return nil }
        guard let e = ExternalStore.shared.model?.playback.entry(path), e.updated > left.heard || ExternalPath.isExternal(path) && left.noted.path == path && left.noted.at != e.position else { return left.at }
        return e.position
    }

    /// 那边后来换成了哪一集：再叫谁放、回到这台放的就是它。换到别处那一份的（网慢、连不上），这台还是放原来的。
    /// 回 false：找不到是哪一份，还是原来那一集——那边停在第几秒说的是另一集，不能用
    private func follow() async -> Bool {
        guard let n = word.episode, n != film.episode, let sp = film.series else { return true }
        let name = named(word), listed = word.series.map { ExternalStore.shared.model?.season(path: $0) != nil } == true
        let there = word.path.flatMap { p in listed ? Film(path: p, title: name, series: word.series, episode: n) : nil }
        // 同一处的：就是它说的那一集（也可能是下一季的）
        if let there, ExternalPath.server(of: there.path) == ExternalPath.server(of: path) {
            film = there
            return true
        }
        // 在别处那一份上、说不出是哪一部的：原来那一季里找第几集
        let files = try? await ExternalStore.first(Task { try await APIClient.shared.episodes(seriesPath: sp) }, within: 6)
        guard let found = files?.first(where: { $0.ep == n }).map({ Film(path: $0.path, title: name, series: sp, episode: n) }) ?? there else { return false }
        film = found
        return true
    }

    // MARK: 吩咐

    /// 叫 s 放。position：弹层打开时看到哪儿了；nil：这台没看过，从它自己记着的那儿起。在这张弹层上停过的从停的那儿起
    func start(on s: ExternalScreen, at position: Double?) async {
        guard !isStarting, !isAsking else { return }
        isAsking = true
        let same = await follow()
        let may = s.isOwn ? await DeviceLink.shared.allowed(path) : true
        isAsking = false
        guard may, current == nil else { return }
        let length = (same ? word.length : nil) ?? ExternalStore.shared.model?.playback.entry(path)?.duration
        var at = place ?? (film.path == before ? position : nil)
        // 看到头了的，再放从头起
        if let t = at, let length, length > 0, t / length >= 0.95 { at = 0 }
        var now = s
        now.playing = .init(item: s.isOwn ? path : item, title: title, show: nil, position: at ?? 0, length: s.isOwn ? length.flatMap { $0 > 0 ? $0 : nil } : nil, isPaused: false)
        (touched, isTaken, ran, turn, parted, trouble, problem, isBehind) = (true, false, false, nil, nil, nil, nil, false)
        others[s.id] = nil
        if s.isOwn {
            guard let k = DeviceLink.shared.say("play", to: s.id, path: path, series: film.series, episode: film.episode, at: at, length: length) else {
                trouble = Trouble(kind: .lost, name: s.name)
                return
            }
            (asked, current, isStarting, answered) = (k, now, true, Date())
            DeviceLink.shared.leave(s.id)
            listened(path)
            return
        }
        (current, isStarting, began, word) = (now, true, Date(), DeviceLink.Word())
        listened(path)
        do { try await run { [item, source] in try await $0.play(item, source: source, at: at ?? 0, on: s.id) } } catch {
            (current, isStarting, problem) = (nil, false, ExternalStore.plain(error))
        }
    }

    /// 屏上那张小海报是哪一部、哪一季的：那台自己接了下一集、换了一份，跟着它；说不出是哪一部的照原来的
    var shown: (path: String, series: String?) {
        guard let c = current, c.isOwn, let p = c.playing?.item, p != path else { return (path, film.series) }
        return (p, word.series ?? film.series)
    }

    /// 现在放到第几秒
    func position(at now: Date) -> Double {
        guard let p = current?.playing else { return 0 }
        let t = p.isPaused || isStarting ? p.position : p.position + max(0, now.timeIntervalSince(heard))
        return min(max(0, t), p.length ?? .greatestFiniteMagnitude)
    }

    /// 停下来、断开时算它放到哪儿。好一会儿没听到它说话的，不拿钟去推：它可能早就停了
    private var reached: Double {
        Date().timeIntervalSince(heard) > 4 * pace ? current?.playing?.position ?? 0 : position(at: Date())
    }

    func toggle() {
        guard let p = current?.playing else { return }
        let at = position(at: Date())
        change { $0.position = at; $0.isPaused.toggle() }
        order(p.isPaused ? .resume : .pause)
    }

    func seek(to t: Double) {
        guard !isBehind, let p = current?.playing else { return }
        let t = min(max(0, t), p.length.map { max(0, $0 - 1) } ?? t)
        change { $0.position = t }
        order(.seek(t))
    }

    /// 停下来；回它停在第几秒
    @discardableResult
    func stop() async -> Double {
        let at = reached
        guard let c = current else { return at }
        if c.isOwn {
            DeviceLink.shared.leave(c.id)
            order(.stop)
        } else {
            try? await run { try await $0.tell(.stop, on: c.id) }
        }
        if !isStarting { leave(at: at) }
        (current, isStarting, isBehind, turn) = (nil, false, false, nil)
        return at
    }

    /// 停下来，接着在这台设备上放。回要放的那一条；nil：还是原来那一部，位置记好了。
    /// 电视的等那台服务器记好停在哪儿，就从那儿起。它没记上的（那边没报），按这里看到的算
    func handOver() async -> WatchEntry? {
        guard let c = current else { return nil }
        let store = ExternalStore.shared
        if c.isOwn {
            // 刚解锁、断过的：先听它说现在到哪儿了
            if isBehind || Date().timeIntervalSince(answered) > 2.5 * pace {
                let since = answered
                DeviceLink.shared.reconnect()
                DeviceLink.shared.say("ask", to: c.id)
                for _ in 0..<30 where answered == since { try? await Task.sleep(nanoseconds: UInt64(pace / 30 * 1e9)) }
            }
            // 还是没听到、等的这会儿里它关了的：它后来自己记上来的更准
            let late = isBehind || current == nil || Date().timeIntervalSince(answered) > 2.5 * pace, now = current == nil ? nil : await stop(), same = await follow()
            return await DeviceLink.shared.entry(path, series: film.series, episode: film.episode, at: same ? (late ? place : nil) ?? now : nil, length: same ? word.length : nil)
        }
        let at = await stop()
        func near() -> Bool { store.model?.playback.entries[path].map { abs($0.position - at) < 15 } == true }
        for _ in 0..<3 where !near() {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if let s = store.server(server) { await store.pullState(s) }
        }
        guard !near(), at > 30 else { return nil }
        return await DeviceLink.shared.entry(path, series: film.series, episode: film.episode, at: at, length: c.playing?.length)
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
