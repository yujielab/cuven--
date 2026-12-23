import Foundation
import Network

// MARK: - 隔空播放：电视来取外接影片的那个监听
//
// 隔空播放视频时，片子是电视自己按地址去取的。外接影片走本机代理（PrecacheServer，只听 127.0.0.1），电视连不到，所以另开这一个：
// 只听手机在局域网里的那一个地址；放外接影片、而且正在隔空播放时才开（Player.swift），停了、播放器关了就收掉。
//
// 局域网里别的设备也连得上，所以只有一条路：/e/<令牌>/…，令牌是正在放的那几部的（一部一个，96 位随机数，猜不到）；
// 别的一律 404。下载（/c/）、兼容（/x/）那两条在 PrecacheServer 里，从这儿到不了。
// 等别人连进来不用「本地网络」权限（苹果 TN3179：Listening for and accepting incoming TCP connections 那一行是 no）。

extension Notification.Name {
    /// 给电视的地址变了（换了网络、监听被系统收了又开在别的端口）：播放器看看要不要换。在主线程发
    static let cuvenAirPlayMoved = Notification.Name("cuven.airplay.moved")
}

final class AirPlayServer: @unchecked Sendable {
    static let shared = AirPlayServer()

    /// 电视连得到的地址
    struct Place: Equatable, Sendable {
        var ip: String
        var port: UInt16

        /// 本机代理的地址换成局域网里的，后面的路径不动
        func url(_ local: URL) -> URL? {
            var c = URLComponents(url: local, resolvingAgainstBaseURL: false)
            c?.host = ip
            c?.port = Int(port)
            return c?.url
        }

        func holds(_ url: URL) -> Bool { url.host == ip && url.port == Int(port) }
    }

    /// 所有状态都只在这条队列上动
    private let q = DispatchQueue(label: "us.cuven.airplay.server")
    private var wanted = false
    private var listener: NWListener?
    private var ip = ""
    /// 现在能连的端口（0 = 还没开好）
    private var port: UInt16 = 0
    /// 重开时先用上一个：电视手里的地址还是它
    private var lastPort: UInt16 = 0
    private var fails = 0
    /// 上一回告诉播放器的
    private var told: Place?
    private var waiters: [UUID: CheckedContinuation<Place?, Never>] = [:]
    private var monitor: NWPathMonitor?
    /// 哪几块网卡是 Wi‑Fi、是有线（系统还没说之前是 nil）
    private var cards: (wifi: Set<String>, wired: Set<String>)?
    private var connections: [NWConnection] = []
    private var lastVisit = Date.distantPast

    private init() {}

    /// 开着（开着的、地址没变、还接得上就照旧用）。没有局域网、开不起来是 nil；最多等 3 秒。
    /// 和 close() 都在主线程上叫：先后就是叫的先后，不会关了以后又开起来
    @MainActor func start() async -> Place? {
        await withCheckedContinuation { (c: CheckedContinuation<Place?, Never>) in
            q.async {
                let key = UUID()
                self.waiters[key] = c
                self.q.asyncAfter(deadline: .now() + 3) { self.waiters.removeValue(forKey: key)?.resume(returning: nil) }
                self.wanted = true
                if self.monitor == nil { self.watchNetwork() } else { self.check() }
            }
        }
    }

    /// 停了隔空播放、播放器关了：收掉，还连着的也断开
    @MainActor func close() {
        q.async {
            guard self.wanted else { return }
            self.wanted = false
            self.monitor?.cancel()
            self.monitor = nil
            self.cards = nil
            self.drop()
            self.ip = ""
            self.lastPort = 0
            self.told = nil
            self.settle(nil)
            for c in self.connections { c.cancel() }
            self.connections = []
        }
    }

    /// 从那时起别的设备（电视）来取过没有
    func visited(since t: Date) -> Bool { q.sync { lastVisit >= t } }

    // MARK: 规矩（tests/ios/external.mjs 里真的跑）

    /// 试过不行的设备。unreachable：电视连不到手机；不然是只有声音的（HomePod、音箱）
    struct Skip: Equatable {
        var route: String
        var unreachable: Bool
    }

    /// 外接影片该不该用局域网里的地址。route：声音去了哪个隔空播放的设备（没有是 nil）；onTV：画面已经在电视上；now：现在用的就是。
    /// 只有声音的设备事先分不出来：换过去才知道，知道了就不再换——已经换过去的也不换回来（来回换要停两下）
    static func needed(route: String?, onTV: Bool, skip: Skip?, now: Bool) -> Bool {
        guard route != nil || onTV else { return false }
        guard let skip, skip.route == route ?? "" else { return true }
        return now && !skip.unreachable
    }

    /// 一块网卡上的一个 IPv4 地址
    struct Address: Equatable {
        var card: String
        var ip: String
        var flags: Int32
    }

    /// 电视连得到的是哪个：局域网的网卡（能广播的；蜂窝、VPN 是点对点的，不算），Wi‑Fi 在前，再是有线，再是别的（开着个人热点时的那一块）。
    /// 哪块是 Wi‑Fi 由系统说，不看名字（TN3179：don’t hard code BSD interface names like en0）
    static func pick(_ all: [Address], wifi: Set<String>, wired: Set<String>) -> String? {
        let lan = all.filter { a in
            let on = Int32(IFF_UP) | Int32(IFF_RUNNING) | Int32(IFF_BROADCAST), off = Int32(IFF_LOOPBACK) | Int32(IFF_POINTOPOINT)
            // 169.254：没分到地址（比如只用线连着电脑）
            return a.flags & on == on && a.flags & off == 0 && !a.ip.hasPrefix("169.254.") && a.ip != "0.0.0.0"
        }
        return (lan.first { wifi.contains($0.card) } ?? lan.first { wired.contains($0.card) } ?? lan.first)?.ip
    }

    /// 要的是哪一部的哪一截
    struct Ask: Equatable {
        var token: String
        var rel: String
        var query: String?
        var range: String?
        var headOnly: Bool
    }

    /// 认不认这个请求：只认 GET / HEAD 的 /e/<令牌>/…。别的都是 nil（回 404）
    static func ask(_ head: String) -> Ask? {
        let lines = head.components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
        guard first.count == 3, ["GET", "HEAD"].contains(first[0]) else { return nil }
        let target = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let parts = target[0].split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "e", !parts[2].isEmpty, parts[2].allSatisfy(\.isHexDigit), !parts[3].isEmpty else { return nil }
        // 往上走的不认，转义过的也不认
        let low = parts[3].lowercased()
        guard !["..", "%2e", "%2f", "%5c", "\\"].contains(where: { low.contains($0) }) else { return nil }
        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }.map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        return Ask(token: parts[2], rel: parts[3], query: target.count > 1 ? target[1] : nil,
                   range: range.flatMap { $0.lowercased().hasPrefix("bytes=") && !$0.contains(",") ? $0 : nil }, headOnly: first[0] == "HEAD")
    }

    // MARK: 监听

    /// 哪块网卡是 Wi‑Fi、换没换网络：都听系统的
    private func watchNetwork() {
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self, weak m] path in
            guard let self, let m, self.monitor === m else { return }
            self.cards = (Set(path.availableInterfaces.filter { $0.type == .wifi }.map(\.name)),
                          Set(path.availableInterfaces.filter { $0.type == .wiredEthernet }.map(\.name)))
            self.check()
        }
        m.start(queue: q)
    }

    /// 该听哪个地址：没变、还接得上的照旧，变了换过去
    private func check() {
        guard wanted, let cards else { return }
        let now = Self.pick(Self.addresses(), wifi: cards.wifi, wired: cards.wired)
        if let l = listener, ip == now {
            guard port != 0 else { return }                // 正在开
            // App 挂起过的话，监听看着还在，其实可能被系统收了：自己连一下
            probe { ok in
                guard self.listener === l else { return }
                if ok { return self.settle(Place(ip: self.ip, port: self.port)) }
                Perf.log("airplay: listener gone, relisten")
                self.drop()
                self.fails = 0
                self.listen()
            }
            return
        }
        drop()
        ip = now ?? ""
        fails = 0
        if now == nil { settle(nil) } else { listen() }
    }

    private func listen() {
        guard let at = IPv4Address(ip) else { return settle(nil) }
        let params = NWParameters.tcp
        let again: NWEndpoint.Port? = fails < 2 && lastPort != 0 ? NWEndpoint.Port(rawValue: lastPort) : nil
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(at), port: again ?? .any)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return failed() }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, self.listener === l else { return }
            switch state {
            case .ready:
                guard let p = l.port?.rawValue, p != 0 else { return }
                self.port = p
                self.settle(Place(ip: self.ip, port: p))
            case .failed, .waiting:
                // 在后台被系统收了、端口被占了
                self.drop()
                self.failed()
            default:
                break
            }
        }
        listener = l
        l.start(queue: q)
    }

    private func drop() {
        guard let l = listener else { return }
        listener = nil
        if port != 0 { lastPort = port }
        port = 0
        l.stateUpdateHandler = nil
        l.newConnectionHandler = nil
        l.cancel()
    }

    /// 开不起来：隔一会儿再开；三次都不行就算了（只送声音）
    private func failed() {
        fails += 1
        let delays: [TimeInterval] = [0.15, 0.5, 1.5]
        guard wanted, fails <= delays.count else {
            Perf.log("airplay: listen failed")
            return settle(nil)
        }
        q.asyncAfter(deadline: .now() + delays[fails - 1]) {
            if self.wanted, self.listener == nil, !self.ip.isEmpty { self.listen() }
        }
    }

    /// 开好了，或者没得开：等着的都给它；和上一回的不一样，告诉播放器
    private func settle(_ p: Place?) {
        let w = waiters
        waiters = [:]
        for c in w.values { c.resume(returning: p) }
        guard told != p else { return }
        told = p
        DispatchQueue.main.async { NotificationCenter.default.post(name: .cuvenAirPlayMoved, object: nil) }
    }

    /// 自己连一下，回 404 就是还活着。连的是手机自己的地址，不会问「本地网络」权限
    private func probe(_ done: @escaping (Bool) -> Void) {
        guard let at = IPv4Address(ip), let p = NWEndpoint.Port(rawValue: port) else { return done(false) }
        let c = NWConnection(host: .ipv4(at), port: p, using: .tcp)
        let once = Once()
        let finish: (Bool) -> Void = { ok in
            guard once.claim() else { return }
            c.stateUpdateHandler = nil
            c.cancel()
            done(ok)
        }
        c.stateUpdateHandler = { state in
            switch state {
            case .ready:
                c.send(content: Data("HEAD / HTTP/1.1\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                c.receive(minimumIncompleteLength: 12, maximumLength: 256) { data, _, _, _ in
                    finish(data.map { String(decoding: $0, as: UTF8.self).hasPrefix("HTTP/1.1 404") } ?? false)
                }
            case .failed, .waiting, .cancelled:
                finish(false)
            default:
                break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 0.8) { finish(false) }
    }

    private static func addresses() -> [Address] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var out: [Address] = [], next = list
        while let one = next?.pointee {
            next = one.ifa_next
            guard let a = one.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let v = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            out.append(Address(card: String(cString: one.ifa_name), ip: "\(v >> 24).\(v >> 16 & 255).\(v >> 8 & 255).\(v & 255)",
                               flags: Int32(bitPattern: one.ifa_flags)))
        }
        return out
    }

    // MARK: 一个连接

    /// 只在 q 上用：几条路里谁先到谁算
    private final class Once: @unchecked Sendable {
        private var done = false
        func claim() -> Bool {
            if done { return false }
            done = true
            return true
        }
    }

    private func accept(_ c: NWConnection) {
        connections.removeAll {
            switch $0.state {
            case .cancelled, .failed: return true
            default: return false
            }
        }
        guard wanted, connections.count < 32 else { return c.cancel() }
        connections.append(c)
        fails = 0
        c.start(queue: q)
        // 连上来半天不说要什么的：断开
        let heard = Once()
        q.asyncAfter(deadline: .now() + 10) { if heard.claim() { c.cancel() } }
        read(c, Data(), heard)
    }

    private func read(_ c: NWConnection, _ buffer: Data, _ heard: Once) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { [weak self] data, _, done, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data([13, 10, 13, 10])) {
                if heard.claim() { self.answer(c, String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)) }
            } else if done || error != nil || buf.count > 16 << 10 {
                c.cancel()
            } else {
                self.read(c, buf, heard)
            }
        }
    }

    private func answer(_ c: NWConnection, _ head: String) {
        guard let a = Self.ask(head) else { return refuse(c) }
        PrecacheServer.shared.reel(a.token) { reel in
            self.q.async {
                guard let reel, self.wanted else { return self.refuse(c) }
                if self.isOutside(c) { self.lastVisit = Date() }
                ReelConnection.serve(c, reel, rel: a.rel, query: a.query, range: a.range, headOnly: a.headOnly)
            }
        }
    }

    /// 别的设备连进来的（不是手机自己）
    private func isOutside(_ c: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = c.endpoint, case .ipv4(let from) = host else { return true }
        return from.rawValue != IPv4Address(ip)?.rawValue
    }

    private func refuse(_ c: NWConnection) {
        c.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), contentContext: .finalMessage,
               isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }
}
