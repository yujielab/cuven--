import Foundation
import Observation

/// 同一个 Cuven 账户的几台设备互相叫得动：手机上挑一部，让 iPad 放，手机当遥控器。
/// 用户 2026-12-24「我iPhone和ipad登录了但是我没有发现」：以前只有自己 Emby、Jellyfin 上的影片、那台设备还得正开着那台服务器的页面才行。
/// 现在两台都登录着、App 都开着就行：片库里的影片也能送过去，不用在同一个网络。
/// 电视上的 Emby、Jellyfin 还是走那台服务器（ExternalStore+Remote）；两条路合在同一张弹层里（ExternalRemote）。
/// · 走收件箱那条长连接（WatchInboxStore）。房间服务说现在叫得到哪几台，替它们转一句话：不存，不写日志；
/// · 说的只有放哪一部（路径）、第几秒，和暂停、跳、停；回来的是放到哪儿了。片名、服务器的地址都不说；
/// · 自己服务器上的影片：和同步看到哪儿一样，同意了 Cuven Max Cloud 才说。Plex、「文件」里的文件夹一句都不说；
/// · 被叫的那台正一起看着、整屏锁着时不听（PlayerCoordinator.isSummonable）
@MainActor
@Observable
final class DeviceLink {
    static let shared = DeviceLink()
    private static let metKey = "cuven_device_link_met"
    /// 见过别的设备以后这么久，菜单里都留着这一项：点开会说怎么让它出现
    private static let lasting: Double = 30 * 86_400

    struct Device: Equatable, Sendable, Identifiable {
        let id: String
        var name: String
        /// 它在 Emby、Jellyfin 那里的设备编号：同一台不列两遍
        var outside: String?
    }

    /// 一台说自己现在怎么样
    struct Word: Equatable, Sendable {
        enum On: String, Sendable {
            case playing, paused
            /// 正在打开
            case starting
            /// 什么都没放
            case idle
            /// 叫它放，放不成：正忙着（一起看、出着提示）、那台上没有这一部、打不开
            case busy, missing, failed
        }
        var on = On.idle
        /// 放着的不往云端说的（Plex、文件夹里的）没有路径
        var path: String?
        var series: String?
        var episode: Int?
        var at = 0.0
        var length: Double?
        /// 那台第几次点的播放：自己接了下一集、换了一份片源，还是这一次。还在找的没有
        var turn: Int?
        /// 照着第几句回的
        var reply = 0
    }

    /// 遥控的弹层收起来了、那台还放着：顶上那颗小胶囊说的就是它（UI/RemotePill.swift）
    struct Session: Equatable {
        let id: String
        var name: String
        /// 收起来时遥控器上是哪一部；那台后来放到哪一集在 word 里
        var film: ExternalRemote.Film
        /// 它最近说的一句，什么时候听到的
        var word: Word
        var heard: Date
        /// 它第几次点的播放；第几句起的回话才算；叫它放的那一句它回了没有、放起来过没有（同 ExternalRemote）
        var turn: Int?
        var since: Int
        var isTaken: Bool
        var ran: Bool
    }

    /// 现在叫得到的别的设备
    private(set) var devices: [Device] = []
    /// 有别的设备开着，可那边是老版本：叫不动，要更新
    private(set) var isOutdated = false
    /// 这台自己连上了没有
    private(set) var isUp = false
    private(set) var session: Session?
    /// 上次和别的设备一起开着是什么时候
    private var met: Double
    /// 这条连接什么时候通的；断着是 nil
    @ObservationIgnored private(set) var since: Date?
    @ObservationIgnored weak var model: AppModel?
    /// 开着的那张遥控弹层：别的设备回的话给它
    @ObservationIgnored weak var remote: ExternalRemote?
    /// 说出去；说不出去（断着）回 false。reconnect：断着的马上再连（都由 WatchInboxStore 接上）
    @ObservationIgnored var send: ([String: Any]) -> Bool = { _ in false }
    @ObservationIgnored var reconnect: () -> Void = {}
    /// 跳、暂停以后等多久再回话；停着时多久看一眼要不要还亮着屏（秒；测试里缩短）
    @ObservationIgnored var pause = 0.35
    @ObservationIgnored var doze = 5.0
    /// 胶囊在屏上时多久问一句；这么久没有一句回话（它走了、这台断着）就收走（秒）
    @ObservationIgnored var glance = 20.0
    @ObservationIgnored var fades = 60.0
    @ObservationIgnored private var quiet = Date()
    /// 几处正看着（换的那一下可能有两处）
    @ObservationIgnored private var lookers = 0
    @ObservationIgnored private var count = 0
    /// 最近吩咐的那一句（放、停着、接着放、停下来），还没听到它回话的：可能没送到（这台刚解锁还没连上；那台刚断了，还没人发现），
    /// 名单再来时补说，半分钟以内的才算；叫它放的只等十秒，再晚就说没有动静了。跳到哪儿不补：那边可能已经是下一集了
    @ObservationIgnored private var order: (words: [String: Any], at: Date)?
    @ObservationIgnored var keeps = 30.0
    /// 别的设备叫这台放的，正在找；放起来的是第几次播放；最近是谁的哪一句
    @ObservationIgnored private var opening: Word?
    @ObservationIgnored private var sent: Int?
    @ObservationIgnored private var call: (from: String, k: Int, path: String, at: Date)?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var awake: Task<Void, Never>?

    @MainActor private final class Flag { var isUp = false }

    init() { met = UserDefaults.standard.double(forKey: Self.metKey) }

    // MARK: 哪几台（WatchInboxStore 叫）

    /// 房间服务说现在叫得到哪几台；others：一共几台别的设备连着（老版本的不在名单里）。list 是 nil：后台还是老的，没有这回事
    func found(_ list: Any?, others: Int = 0) {
        since = since ?? Date()
        if !isUp { isUp = true }
        guard let list = list as? [[String: Any]] else { return }
        let now = list.compactMap { o -> Device? in
            guard let id = o["id"] as? String, !id.isEmpty, id != ExternalCloudAPI.device else { return nil }
            let name = (o["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Device(id: id, name: name.isEmpty ? "Cuven Max" : name, outside: o["e"] as? String)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let back = session.map { s in now.contains { $0.id == s.id } && !devices.contains { $0.id == s.id } } == true
        if now != devices { devices = now }
        let old = now.isEmpty && others > 0
        if old != isOutdated { isOutdated = old }
        // 没送到的补说，再问它现在怎么样
        if let o = order, now.contains(where: { $0.id == o.words["to"] as? String }) {
            if Date().timeIntervalSince(o.at) < (o.words["do"] as? String == "play" ? keeps / 3 : keeps) { _ = send(o.words) } else { order = nil }
        }
        remote?.ask(again: true)
        // 它刚回到名单里（多半是这台刚解锁）：马上问，不等下一个二十秒
        if back, remote == nil, lookers > 0, let s = session { say("ask", to: s.id) }
        let t = Date().timeIntervalSince1970
        guard !now.isEmpty, t - met > 86_400 else { return }
        met = t
        UserDefaults.standard.set(t, forKey: Self.metKey)
    }

    /// 断开了
    func lost() {
        since = nil
        if isUp { isUp = false }
        if !devices.isEmpty { devices = [] }
        if isOutdated { isOutdated = false }
        remote?.linkLost()
    }

    /// 换了人、退出登录
    func clear() {
        lost()
        job?.cancel()
        (job, opening, sent, call, met, order, session) = (nil, nil, nil, nil, 0, nil, nil)
        UserDefaults.standard.removeObject(forKey: Self.metKey)
    }

    // MARK: 哪几部能送过去

    /// 菜单里要不要有这一项：有别的设备开着，或者最近一起开着过
    func offers(_ path: String) -> Bool { isMet && carries(path) }

    /// 一季的海报：送的是接着该看的那一集。还不知道有哪几季的整部剧不行
    func offers(season path: String) -> Bool {
        guard isMet, !DemoData.enabled, !path.isEmpty, ExternalPath.isExternal(path) else { return isMet && !DemoData.enabled && !path.isEmpty }
        guard let t = ExternalPath.tv(path), t.season != nil else { return false }
        return ExternalStore.shared.server(t.server)?.kind.joinsCloud ?? ExternalShare.shared.isGift(path)
    }

    private var isMet: Bool { !devices.isEmpty || isOutdated || Date().timeIntervalSince1970 - met < Self.lasting }

    /// 片库里的都行；自己服务器上的，那种服务器和 Cuven Max Cloud 有往来才行；朋友分享来的也行。
    /// 要放的是一部片、一集：一季、整部剧的不行，分成几段的、预告片不行
    func carries(_ path: String) -> Bool {
        guard !DemoData.enabled, !path.isEmpty, ExternalPath.tv(path) == nil else { return false }
        guard ExternalPath.isExternal(path) else { return true }
        guard !ExternalStore.shared.isSplit(path), !ExternalMore.shared.isExtra(path) else { return false }
        return ExternalStore.shared.server(ExternalPath.server(of: path))?.kind.joinsCloud ?? ExternalShare.shared.isGift(path)
    }

    /// 说出去以前：自己服务器上的影片要同意 Cuven Max Cloud，没问过的这时问
    func allowed(_ path: String) async -> Bool {
        guard ExternalPath.isExternal(path), !ExternalShare.shared.isGift(path) else { return true }
        return await ExternalCloud.shared.consent()
    }

    /// 回话里能不能说出是哪一部
    private func tells(_ path: String) -> Bool {
        carries(path) && (!ExternalPath.isExternal(path) || ExternalCloud.shared.agreed || ExternalShare.shared.isGift(path))
    }

    // MARK: 说（当遥控器的这台）

    /// 对那台说一句，回这是第几句；说不出去是 nil。暂停、接着放、停这几样断着时先记下，连上了补说
    @discardableResult
    func say(_ what: String, to device: String, turn: Int? = nil, path: String? = nil, series: String? = nil, episode: Int? = nil, at: Double? = nil, length: Double? = nil) -> Int? {
        count += 1
        var o: [String: Any] = ["t": "cast", "to": device, "do": what, "k": count]
        o["s"] = turn
        o["path"] = path
        o["series"] = series
        o["ep"] = episode
        o["at"] = at.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        o["len"] = length.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        switch what {
        case "play":
            // 重新叫它放：前面没送到的「停」不算了
            order = send(o) ? (o, Date()) : nil
            return order == nil ? nil : count
        case "pause", "resume", "stop":
            order = (o, Date())
            if !send(o) { reconnect() }
            return count
        default: break
        }
        return send(o) ? count : nil
    }

    /// 叫它放的那一句不等了：它再连上时不补说，不然没人等着的时候忽然放起来
    func forget() { if order?.words["do"] as? String == "play" { order = nil } }

    // MARK: 弹层收起来以后（顶上的小胶囊）

    func keep(_ s: Session) { (session, quiet) = (s, Date()) }

    /// 不再说那台了：这边按了停、又叫它放别的；nil：人把胶囊划走了
    func leave(_ id: String? = nil) { if id == nil || session?.id == id { session = nil } }

    /// 胶囊在屏上、App 在前台时跑着：隔二十秒问一句，好一会儿没有回话就收走。弹层开着时它自己会问
    func watchSession() async {
        lookers += 1
        defer { lookers -= 1 }
        // 锁着屏的那会儿不算它没动静
        quiet = Date()
        while !Task.isCancelled, let s = session {
            if remote != nil {
                quiet = Date()
            } else if Date().timeIntervalSince(quiet) >= fades {
                // 叫它放的那一句也不再补说
                forget()
                session = nil
            } else {
                say("ask", to: s.id)
            }
            try? await Task.sleep(nanoseconds: UInt64(glance * 1e9))
        }
    }

    /// 那台说话了：停了、换了别的看、正忙着的收走；自己接了下一集的跟着它
    private func follow(_ id: String, _ w: Word) {
        guard var s = session, s.id == id, w.reply >= s.since, s.isTaken || w.reply == s.since else { return }
        quiet = Date()
        guard [.playing, .paused, .starting].contains(w.on), s.turn == nil || w.turn == nil || w.turn == s.turn else { return session = nil }
        // 别的手机叫它放别的，它还在找：放起来了再说
        if s.turn != nil, w.turn == nil { return }
        (s.word, s.heard, s.turn, s.isTaken, s.ran) = (w, Date(), w.turn ?? s.turn, true, s.ran || w.on != .starting)
        session = s
    }

    // MARK: 听

    func heard(_ o: [String: Any]) {
        guard let from = o["from"] as? String, let what = o["do"] as? String else { return }
        func number(_ key: String) -> Int? { (o[key] as? NSNumber)?.intValue }
        let k = number("k") ?? 0, turn = number("s"), path = o["path"] as? String, at = (o["at"] as? NSNumber)?.doubleValue
        var w = Word(on: .starting, path: path, series: o["series"] as? String, episode: number("ep"), at: at ?? -1, length: (o["len"] as? NSNumber)?.doubleValue, turn: turn, reply: k)
        switch what {
        case "state":
            (w.on, w.at) = ((o["on"] as? String).flatMap(Word.On.init) ?? .idle, at ?? 0)
            // 回的就是那一句才算送到：先回了后面的，说明前面那一句没听到
            if let x = order?.words, x["to"] as? String == from, x["k"] as? Int == k { order = nil }
            remote?.heard(from, w)
            follow(from, w)
        case "gone":
            remote?.missed(from, k)
        case "ask":
            answer(from, k)
        case "play":
            (w.turn, w.reply) = (nil, 0)
            open(w, for: from, k)
        case "pause", "resume", "seek", "stop":
            if what == "stop", let path, opening?.path == path {
                // 还在找的不找了
                job?.cancel()
                (job, opening) = (nil, nil)
            }
            // 刚叫它放、还不知道是第几次的：说的是哪一部，对得上才听
            let order: EmbyClient.RemoteOrder = what == "pause" ? .pause : what == "resume" ? .resume : what == "stop" ? .stop : .seek(at ?? 0), shown = PlayerCoordinator.shared.showing
            if let t = turn ?? (path != nil && shown?.path == path ? shown?.turn : nil) { PlayerCoordinator.shared.obey(order, turn: t) }
            // 收起播放器、跳过去都要一会儿：做完了再回
            Task {
                try? await Task.sleep(nanoseconds: UInt64((what == "stop" ? 3 : 1) * pause * 1e9))
                answer(from, k)
                if what == "pause" { stayAwake() }
            }
        default:
            break
        }
    }

    /// 告诉它这台现在怎么样
    private func answer(_ to: String, _ k: Int, _ on: Word.On? = nil) {
        let w = on.map { Word(on: $0) } ?? now
        var o: [String: Any] = ["t": "cast", "to": to, "do": "state", "k": k, "on": w.on.rawValue]
        o["s"] = w.turn
        o["path"] = w.path
        o["series"] = w.series
        o["ep"] = w.episode
        if [.playing, .paused, .starting].contains(w.on) { (o["at"], o["len"]) = (max(0, w.at), w.length) }
        _ = send(o)
    }

    /// 这台现在放着什么、到哪儿了。正一起看着、整屏锁着的叫不动，说忙；
    /// 不往云端说的（Plex、文件夹里的），又不是别的设备叫它放的，一个字都不说
    private var now: Word {
        if WatchParty.shared.inRoom || MaintenanceLock.shared.isUp { return Word(on: .busy) }
        if let opening { return opening }
        guard let s = PlayerCoordinator.shared.showing else { return Word() }
        let named = !s.isPart && tells(s.path)
        guard named || s.turn == sent else { return Word() }
        return Word(on: s.isFailed ? .failed : s.isStarting ? .starting : s.isPaused ? .paused : .playing,
                    path: named ? s.path : nil, series: named ? s.series : nil, episode: s.episode, at: s.at, length: s.length, turn: s.turn)
    }

    /// 被遥控着停下的先不自动锁屏：系统只在片子正放着时不锁，一锁连接就断，那边再按「播放」就没有反应。
    /// 接着放了、关了就放开，最多二十分钟
    private func stayAwake() {
        awake?.cancel()
        StayAwake.set("remote", true)
        awake = Task {
            for _ in 0..<240 where PlayerCoordinator.shared.showing?.isPaused == true && !Task.isCancelled { try? await Task.sleep(nanoseconds: UInt64(doze * 1e9)) }
            if !Task.isCancelled { StayAwake.set("remote", false) }
        }
    }

    // MARK: 放（被叫的那台）

    private func open(_ w: Word, for device: String, _ k: Int) {
        // 同一句又说了一遍（回话它没听到）：已经在放了，不重新打开
        if let c = call, (c.from, c.k, c.path) == (device, k, w.path ?? ""), Date().timeIntervalSince(c.at) < keeps { return answer(device, k) }
        guard let model, let path = w.path, PlayerCoordinator.shared.isSummonable else { return answer(device, k, .busy) }
        job?.cancel()
        (opening, call) = (w, (device, k, path, Date()))
        answer(device, k)
        job = Task {
            let e = await entry(path, series: w.series, episode: w.episode, at: w.at < 0 ? nil : w.at, length: w.length)
            guard !Task.isCancelled else { return }
            (job, opening) = (nil, nil)
            guard let e else { return answer(device, k, .missing) }
            // 找的这会儿里开始一起看了、锁上了
            guard PlayerCoordinator.shared.isSummonable else { return answer(device, k, .busy) }
            Perf.log("another device asked this one to play")
            PlayerCoordinator.shared.summoned(e, model: model, by: devices.first { $0.id == device }?.name ?? "")
            sent = PlayerCoordinator.shared.showing?.turn
            answer(device, k)
        }
    }

    /// 要放的那一部在这台设备上是哪一条；没有的是 nil。at 是 nil：从这台自己记着的那儿起
    func entry(_ path: String, series: String?, episode: Int?, at: Double?, length: Double?) async -> WatchEntry? {
        guard let model else { return nil }
        let outside = ExternalPath.isExternal(path)
        // 外接的一部片，说的那个版本这台上没有：还是这一部
        func film() -> Video? {
            if let v = model.video(path: path) { return v }
            guard outside else { return nil }
            let whole = String(path.prefix { $0 != "~" })
            return model.video(path: whole) ?? model.videos.first { $0.path.hasPrefix(whole + "~") }
        }
        func isListed() -> Bool { series.map { model.season(path: $0) != nil } ?? (film() != nil) }
        if !isListed() {
            if outside {
                // 这台上还没翻到过的：去那台服务器上问一遍
                _ = try? await ExternalStore.first(Task { await ExternalStore.shared.seek(series ?? path, film: nil) }, within: 12)
                guard isListed() else { return nil }
            } else {
                // 刚打开 App，片库还在路上；或者那边有刚上的新一季，这台手上的是早先取的：取一次，等一等。
                // 一直没有的照样放，路径说的是同一个片库
                let late = !(model.libraryFetched && model.seriesFetched), fresh = Flag()
                if !late { Task { if series == nil { await model.refreshLibrary() } else { await model.refreshSeries() }; fresh.isUp = true } }
                for _ in 0..<25 where !isListed() && !(late ? model.libraryFetched && model.seriesFetched : fresh.isUp) {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if Task.isCancelled { return nil }
                }
            }
        }
        let v = series == nil ? film() : nil, there = v?.path ?? path, old = model.playback.entry(there)
        var e = WatchEntry(path: there, name: v?.name ?? old?.name ?? (outside ? "" : (path as NSString).lastPathComponent), title: old?.title ?? "", subtitle: old?.subtitle, artwork: old?.artwork,
                           position: at ?? model.playback.resumePosition(there) ?? 0, duration: length ?? old?.duration ?? 0, updated: Date(), seriesPath: series, episode: episode)
        // 存下来的片名写中文的，给人看时再换成界面语言的（AppModel.displayTitle）
        if let series {
            e.title = model.storedTitle(path: there, seriesPath: series, fallback: old?.title ?? "")
            e.subtitle = old?.subtitle ?? episode.flatMap { $0 < 1000 ? "第 \($0) 集" : nil }
            e.artwork = old?.artwork ?? model.seriesMetas[series]?.backdrop
        } else if let v {
            (e.title, e.subtitle, e.artwork) = (model.rawTitle(v), model.year(v).map { String($0) }, model.backgroundArtString(v))
        } else if e.title.isEmpty {
            e.title = FileName.title(e.name)
        }
        return e
    }
}
