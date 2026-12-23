import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 朋友分享来的影片去哪儿取：每一份分享的票和清单。只在内存里。读影片的不在主线程上，也来这里问
final class ExternalDesk: @unchecked Sendable {
    struct Sub: Codable, Equatable, Sendable { var n: Int; var ext: String; var lang: String?; var name: String? }

    struct Item: Codable, Equatable, Sendable {
        /// 这份分享里的第几条：一直不变
        var n: Int
        var path: String
        var name: String
        var container: String
        var size: Int64?
        var duration: Double?
        /// 剧集的：第几集、到第几集为止、没写集号的叫什么、这一集的标题（同 ExternalEpisode）
        var ep: Int?
        var last: Int?
        var label: String?
        var title: String?
        var subs: [Sub] = []

        init(n: Int, path: String, name: String, container: String = "", size: Int64? = nil, duration: Double? = nil, ep: Int? = nil, last: Int? = nil,
             label: String? = nil, title: String? = nil, subs: [Sub] = []) {
            self.n = n; self.path = path; self.name = name; self.container = container; self.size = size; self.duration = duration
            self.ep = ep; self.last = last; self.label = label; self.title = title; self.subs = subs
        }

        /// 后台回的那一条。没写大小、片长的它写 0
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            n = try c.decode(Int.self, forKey: .n)
            path = try c.decode(String.self, forKey: .path)
            name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
            container = ((try? c.decodeIfPresent(String.self, forKey: .container)) ?? "").lowercased()
            size = (try? c.decodeIfPresent(Int64.self, forKey: .size)).flatMap { $0 > 0 ? $0 : nil }
            duration = (try? c.decodeIfPresent(Double.self, forKey: .duration)).flatMap { $0 > 0 ? $0 : nil }
            ep = try? c.decodeIfPresent(Int.self, forKey: .ep)
            last = try? c.decodeIfPresent(Int.self, forKey: .last)
            label = try? c.decodeIfPresent(String.self, forKey: .label)
            title = try? c.decodeIfPresent(String.self, forKey: .title)
            subs = ((try? c.decodeIfPresent([Sub].self, forKey: .subs)) ?? []).map { s in
                Sub(n: s.n, ext: s.ext, lang: s.lang.flatMap { $0.isEmpty ? nil : $0 }, name: s.name.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    /// 拿哪一份分享的、第几条、哪张票
    struct Pass: Equatable, Sendable { var share: String; var n: Int; var ticket: String }

    private let lock = NSLock()
    /// 后来的在前：同一部有两个人分享过的，先用新的那份
    private var list: [(id: String, ticket: String, items: [String: Item])] = []

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// 打开了一份，或者换了一张新票
    func put(_ id: String, ticket: String, items: [Item]) {
        let by = Dictionary(items.map { ($0.path, $0) }) { a, _ in a }
        sync {
            if let i = list.firstIndex(where: { $0.id == id }) { list[i] = (id, ticket, by) } else { list.insert((id, ticket, by), at: 0) }
        }
    }

    /// 停止分享了、过期了、不要了
    func drop(_ id: String) { sync { list.removeAll { $0.id == id } } }
    func clear() { sync { list = [] } }

    func item(_ path: String) -> Item? { sync { list.lazy.compactMap { $0.items[path] }.first } }

    /// 现在该拿哪张票去取
    func pass(_ path: String) -> Pass? {
        sync { list.lazy.compactMap { s in s.items[path].map { Pass(share: s.id, n: $0.n, ticket: s.ticket) } }.first }
    }
}

/// 借来的影片怎么取：ExternalHTTP 的每个请求先过这里，换上现在的地址和票。票只给 Cuven 的房间服务。
/// 票用 12 小时，不认了就去换一张：手上开着的影片接着读，不用重开
struct ExternalLoan: Sendable {
    static let header = "X-Watch-Token"

    /// 换票换得怎么样：换到了；没得换了（expired：只是过期，对方改一下有效期又能看）；这会儿问不到
    enum Renewed: Equatable, Sendable { case fresh, gone(expired: Bool), offline }

    let desk: ExternalDesk
    /// 房间服务（Backend.watchBase）
    let base: String
    /// 哪一份分享要换票。换到的放进 desk
    let renew: @Sendable (String) async -> Renewed

    /// 影片的地址（sub：第几条字幕）。里面写的是哪一部，不是房间服务上的地址：真去取时才换上
    func url(_ path: String, sub: Int? = nil) -> URL? {
        URL(string: base + "/film" + (sub.map { "/subs/\($0)" } ?? "") + "?p=" + (path.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
    }

    /// 换好地址、带上票发出去。status：回的是几百；drop：这个回应不要了
    func open<T>(_ request: URLRequest, status: (T) -> Int, drop: (T) -> Void, _ start: (URLRequest) async throws -> T) async throws -> T {
        guard let u = request.url, let c = URLComponents(url: u, resolvingAgainstBaseURL: false), u.absoluteString.hasPrefix(base + "/film"),
              let path = c.queryItems?.first(where: { $0.name == "p" })?.value else { throw ExternalError.badAddress }
        let tail = c.path.components(separatedBy: "/film").last ?? ""
        var refused: [ExternalDesk.Pass] = [], asked = Set<String>(), expired = false
        while true {
            guard let p = desk.pass(path) else { throw ExternalError.lent(expired: expired) }
            if !refused.contains(p), let to = URL(string: "\(base)/v1/share/film/\(p.n)\(tail)") {
                var r = request
                r.url = to
                r.setValue(p.ticket, forHTTPHeaderField: Self.header)
                let got = try await start(r)
                // 401：票到时候了；410：停止分享了、过期了（也可能刚改过有效期）。别的照样交回去
                guard [401, 410].contains(status(got)) else { return got }
                drop(got)
                refused.append(p)
                continue
            }
            // 刚换过的又不认：不一直换下去
            guard asked.insert(p.share).inserted else { throw ExternalError.unreachable }
            switch await renew(p.share) {
            case .fresh: break
            case .gone(let e):
                expired = e
                desk.drop(p.share)
            case .offline: throw Task.isCancelled ? ExternalError.cancelled : ExternalError.unreachable
            }
            if Task.isCancelled { throw ExternalError.cancelled }
        }
    }
}
