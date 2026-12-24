import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 用户自己的服务器有变化时它自己会说：电视上看到哪儿、看完了、收藏了，新加了影片。
/// 只在 App 在前台、用得着它的页面开着时（那台服务器的页、上面某一部的详情页、有它的「继续观看」）连一条，
/// 一次打开（或一次回到前台）只试一回，连不上就当没有这回事：和以前一样，回到前台、下拉时再问。
/// 只是仿着 Emby 的接口写的、朋友分享来的不连。地址里可能带着令牌：一个字都不写进日志
@MainActor
final class ExternalLive {
    static let shared = ExternalLive()
    /// 哪几份的记录变了：路径 → 现在的样子（object）。开着的剧集页听它
    nonisolated static let marked = Notification.Name("cuven.external.marked")

    @MainActor
    private final class Ear {
        /// 几处页面开着
        var holds = 0
        var socket: ExternalSocket?
        /// 这一次打开、这一次回到前台已经试过了
        var tried = false
        /// 说变了、还没去问的（条目 → 它说的）
        var changed: [String: ExternalState] = [:]
        var asking: Task<Void, Never>?
        var reading: Task<Void, Never>?
        var read = Date.distantPast
        var leaving: Task<Void, Never>?
    }

    private var ears: [String: Ear] = [:]
    private var awake = true
    private var watching: NSObjectProtocol?

    /// 攒多久再问、再重读；两次重读最少隔多久（秒）
    var patience = (marks: 1.5, library: 10.0, apart: 60.0)

    // MARK: 哪几页开着

    func hold(_ id: String) {
        let e = ears[id] ?? Ear()
        ears[id] = e
        e.holds += 1
        e.leaving?.cancel()
        e.leaving = nil
        if e.holds == 1, e.socket == nil { e.tried = false }
        connect(id)
        ExternalScreens.shared.look(id)
    }

    /// 从一页点进另一页会先离开再进来：等一会儿再关
    func release(_ id: String) {
        guard let e = ears[id], e.holds > 0 else { return }
        e.holds -= 1
        guard e.holds == 0, e.leaving == nil else { return }
        e.leaving = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self, self.ears[id] === e, e.holds == 0 else { return }
            self.hush(e)
            self.ears[id] = nil
        }
    }

    /// 回到前台
    func wake() {
        awake = true
        resume()
    }

    /// 名单读进来了、重新登录了：页面还开着的那几台（id 不写是全部）接着听
    func resume(_ id: String? = nil) {
        for (k, e) in ears where e.socket == nil && (id == nil || k == id) {
            e.tried = false
            connect(k)
        }
    }

    /// 去后台了：都关掉。页面还开着的记着，回来再连
    func sleep() {
        awake = false
        for e in ears.values { hush(e) }
    }

    /// 删掉了、换了登录、换了线路：手上这条不算数了。again：接着连新的
    func drop(_ id: String, again: Bool = false) {
        guard let e = ears[id] else { return }
        let was = e.socket != nil
        hush(e)
        guard again, was else { return }
        e.tried = false
        connect(id)
    }

    /// 换了账户、刚打开。页面还开着的记着：它自己收起来时才来说一声，忘了它就再也连不上
    func close() {
        for (id, e) in ears {
            hush(e)
            guard e.holds == 0 else { continue }
            e.leaving?.cancel()
            ears[id] = nil
        }
    }

    func isListening(_ id: String) -> Bool { ears[id]?.socket?.isOpen == true }

    private func hush(_ e: Ear) {
        e.socket?.close()
        e.socket = nil
        e.asking?.cancel()
        e.reading?.cancel()
        (e.asking, e.reading, e.changed) = (nil, nil, [:])
    }

    // MARK: 连

    private func connect(_ id: String) {
        guard awake, let e = ears[id], e.holds > 0, e.socket == nil, !e.tried, !DemoData.enabled else { return }
        let store = ExternalStore.shared
        // Emby 要问过、确实是真的才连（loose 还没问的先不连）
        guard let s = store.server(id), s.kind == .jellyfin || s.kind == .emby && s.loose == false, !store.needsHand(id), store.status[id] != .failed(.unreachable),
              let r = store.client(s).live() else { return }
        e.tried = true
        let socket = ExternalSocket()
        e.socket = socket
        socket.heard = { [weak self, weak e, weak socket] word in Task { @MainActor in if let e, let socket, e.socket === socket { self?.heard(word, on: id) } } }
        // 连上了：告诉它这台能被点名放片（ExternalStore+Summon）
        socket.ready = { Task { @MainActor in if let s = ExternalStore.shared.server(id) { try? await ExternalStore.shared.media(s) { try await $0.offer() } } } }
        socket.ended = { [weak e, weak socket] in Task { @MainActor in if let e, let socket, e.socket === socket { e.socket = nil } } }
        store.http(s).socket(r) { socket.start($0) }
    }

    // MARK: 它说了什么

    func heard(_ word: ExternalWord, on id: String) {
        guard let e = ears[id] else { return }
        switch word {
        case .marks(let user, let list):
            // 同一台服务器上别的用户的不该来；来了也不当自己的
            guard let me = ExternalStore.shared.server(id)?.userId, user == nil || user?.caseInsensitiveCompare(me) == .orderedSame else { return }
            e.changed.merge(list) { _, new in new }
            ask(id, e)
        case .library(let ids, let grown):
            // 只是改了资料的：手上有它才值得重读
            let c = ExternalStore.shared.catalogs[id]
            guard grown || ids.contains(where: { c?.movie($0) != nil || c?.show($0) != nil }) else { return }
            read(id, e)
        case .play(let item, let at, let by):
            guard let s = own(by, id) else { return }
            Task { await ExternalStore.shared.summoned(s, item, at: at) }
        case .order(let o, let by):
            if own(by, id) != nil { PlayerCoordinator.shared.obey(o, from: id) }
        case .alive: break
        }
    }

    /// 是这个账户自己说的（管理员也能点名别人的设备：不听）
    private func own(_ by: String?, _ id: String) -> ExternalServer? {
        guard let s = ExternalStore.shared.server(id), let me = s.userId, by == nil || by?.caseInsensitiveCompare(me) == .orderedSame else { return nil }
        return s
    }

    /// 攒一下，只问变了的那几条。正放着片的，播放器关了再说
    private func ask(_ id: String, _ e: Ear) {
        guard e.asking == nil, !e.changed.isEmpty else { return }
        e.asking = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.patience.marks ?? 1.5) * 1e9))
            guard !Task.isCancelled, let self, self.ears[id] === e else { return }
            e.asking = nil
            guard !PlayerCoordinator.shared.isOpen else { return self.later() }
            let list = e.changed
            e.changed = [:]
            if let s = ExternalStore.shared.server(id) { await ExternalStore.shared.freshen(s, list) }
        }
    }

    private func read(_ id: String, _ e: Ear) {
        guard e.reading == nil else { return }
        let wait = max(patience.library, patience.apart - Date().timeIntervalSince(e.read))
        e.reading = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            guard !Task.isCancelled, let self, self.ears[id] === e else { return }
            (e.reading, e.read) = (nil, Date())
            let store = ExternalStore.shared
            if !store.needsHand(id) { store.refresh(id) }
        }
    }

    private func later() {
        guard watching == nil else { return }
        watching = NotificationCenter.default.addObserver(forName: .cuvenPlayerClosed, object: nil, queue: .main) { _ in
            Task { @MainActor in
                let me = ExternalLive.shared
                if let w = me.watching { NotificationCenter.default.removeObserver(w) }
                me.watching = nil
                for (id, e) in me.ears { me.ask(id, e) }
            }
        }
    }
}

/// 服务器说的一句（用得着的那几种）
enum ExternalWord: Equatable, Sendable {
    /// 这个用户的记录变了：条目 → 现在的样子
    case marks(user: String?, [String: ExternalState])
    /// 库变了：哪几条；grown：有新加的、拿掉的（不只是改了资料）
    case library([String], grown: Bool)
    /// Jellyfin 要人隔一阵说一声还在：几秒
    case alive(Double)
    /// 别处叫这台放这个条目，从第几秒起；叫它暂停、跳、停。by：是谁说的
    case play(String, at: Double, by: String?)
    case order(EmbyClient.RemoteOrder, by: String?)

    init?(_ text: String) {
        guard let w = try? JSONDecoder().decode(Raw.self, from: Data(text.utf8)), let v = w.value else { return nil }
        self = v
    }

    private struct Raw: Decodable {
        var value: ExternalWord?

        private struct Marks: Decodable {
            struct One: Decodable {
                var id: String?, state: ExternalState?
                init(from d: Decoder) throws {
                    id = try EmbyFields(d).text("ItemId")
                    state = try? EmbyMemory(from: d).value
                }
            }
            var user: String?, list: [One]
            init(from d: Decoder) throws {
                let f = try EmbyFields(d)
                user = f.text("UserId")
                list = f.list("UserDataList")
            }
        }

        private struct Library: Decodable {
            var added: [String], gone: [String], changed: [String]
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: EmbyFields.Key.self)
                func ids(_ k: String) -> [String] { (try? c.decode([String].self, forKey: EmbyFields.Key(k))) ?? [] }
                (added, gone, changed) = (ids("ItemsAdded"), ids("ItemsRemoved"), ids("ItemsUpdated"))
            }
        }

        private struct Play: Decodable {
            /// Emby 给的是数字，Jellyfin 是字
            private struct ID: Decodable {
                var text: String
                init(from d: Decoder) throws {
                    let c = try d.singleValueContainer()
                    text = try (try? c.decode(String.self)) ?? String(c.decode(Int64.self))
                }
            }
            var item: String?, at: Double, now: Bool, by: String?
            init(from d: Decoder) throws {
                let f = try EmbyFields(d), ids: [ID] = f.list("ItemIds", most: 1000), i = f.int("StartIndex") ?? 0
                item = ids.indices.contains(i) ? ids[i].text : ids.first?.text
                (at, now, by) = (Double(f.long("StartPositionTicks") ?? 0) / 10_000_000, f.text("PlayCommand") == "PlayNow", f.text("ControllingUserId"))
            }
        }

        private struct Order: Decodable {
            var order: EmbyClient.RemoteOrder?, by: String?
            init(from d: Decoder) throws {
                let f = try EmbyFields(d)
                by = f.text("ControllingUserId")
                switch f.text("Command") {
                case "Pause": order = .pause
                case "Unpause": order = .resume
                case "PlayPause": order = .toggle
                case "Stop": order = .stop
                case "Seek": order = f.long("SeekPositionTicks").map { .seek(Double($0) / 10_000_000) }
                default: break
                }
            }
        }

        init(from d: Decoder) throws {
            let f = try EmbyFields(d), c = try d.container(keyedBy: EmbyFields.Key.self), data = EmbyFields.Key("Data")
            switch f.text("MessageType") {
            case "UserDataChanged":
                guard let m = try? c.decode(Marks.self, forKey: data) else { return }
                value = .marks(user: m.user, Dictionary(m.list.compactMap { o in o.id.flatMap { i in o.state.map { (i, $0) } } }) { _, new in new })
            case "LibraryChanged":
                guard let l = try? c.decode(Library.self, forKey: data) else { return }
                value = .library(l.added + l.gone + l.changed, grown: !l.added.isEmpty || !l.gone.isEmpty)
            case "Play":
                guard let p = try? c.decode(Play.self, forKey: data), p.now, let i = p.item, !i.isEmpty else { return }
                value = .play(i, at: max(0, p.at), by: p.by)
            case "Playstate":
                guard let o = try? c.decode(Order.self, forKey: data), let order = o.order else { return }
                value = .order(order, by: o.by)
            case "ForceKeepAlive":
                value = .alive(min(max((f.number("Data") ?? 60) / 2, 5), 60))
            default: break
            }
        }
    }
}

/// 一条连接。出什么错都一样：关掉，不再试
final class ExternalSocket: @unchecked Sendable {
    /// 说了一句；连上了；断了。建好就定下，不再改
    var heard: (@Sendable (ExternalWord) -> Void)?
    var ready: (@Sendable () -> Void)?
    var ended: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var beat: Task<Void, Never>?
    private var over = false
    private var opened = false

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return opened && !over }

    /// t：没能开（出口关了）是 nil
    func start(_ t: URLSessionWebSocketTask?) {
        lock.lock()
        let dead = over
        if !dead { task = t }
        lock.unlock()
        guard let t, !dead else {
            t?.cancel()
            return end()
        }
        t.resume()
        receive(t)
        beat = Task { [weak self] in
            // 握上手没有，它不一定马上说话：隔两秒问一声，十五秒还没有回音的算了
            for _ in 0..<7 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self else { return }
                if (t.response as? HTTPURLResponse)?.statusCode == 101 { self.up() }
                if self.isOpen { break }
                self.ping(t, sure: false)
            }
            guard let self, !Task.isCancelled else { return }
            guard self.isOpen else { return self.end() }
            // 半天没有动静的，路上的设备会把它掐掉：隔一阵问一声还在不在
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                self.ping(t, sure: true)
            }
        }
    }

    func close() {
        lock.lock()
        let t = task
        (over, task) = (true, nil)
        lock.unlock()
        beat?.cancel()
        t?.cancel(with: .goingAway, reason: nil)
    }

    private func end() {
        lock.lock()
        let was = over
        lock.unlock()
        close()
        if !was { ended?() }
    }

    private func up() {
        lock.lock()
        let first = !opened && !over
        opened = true
        lock.unlock()
        if first { ready?() }
    }

    /// sure：连上过了，没有回音就是断了
    private func ping(_ t: URLSessionWebSocketTask, sure: Bool) {
        t.sendPing { [weak self] e in if e == nil { self?.up() } else if sure { self?.end() } }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] r in
            guard let self else { return }
            guard case .success(let m) = r else { return self.end() }
            self.up()
            var text: String?
            switch m {
            case .string(let s): text = s
            case .data(let d): text = String(data: d, encoding: .utf8)
            @unknown default: break
            }
            if let w = text.flatMap({ ExternalWord($0) }) {
                if case .alive = w { t.send(.string("{\"MessageType\":\"KeepAlive\"}")) { _ in } }
                self.heard?(w)
            }
            self.receive(t)
        }
    }
}

extension EmbyClient {
    /// 听它说话的那条连接。没登录的是 nil。
    /// Jellyfin 从请求头里认（12 起地址里带令牌的一律 403）；Emby 只认地址里的（只在请求头里带，握得上手，可什么都不说）
    func live() -> URLRequest? {
        guard kind != .plex, let t = token, !t.isEmpty, userId?.isEmpty == false, base.lowercased().hasPrefix("http") else { return nil }
        let at = "ws" + base.dropFirst(4), id = "deviceId=" + Self.escape(device.id)
        guard let u = URL(string: kind == .jellyfin ? "\(at)/socket?\(id)" : "\(at)/embywebsocket?api_key=\(Self.escape(t))&\(id)") else { return nil }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: ExternalHTTP.quiet)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }
}
