import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking        // 只有 Linux 上测的时候要
#endif

/// 一起看借来的清单和票（房间服务的 share）：只在内存里。读影片的不在主线程上，也来这里问
final class ExternalDesk: @unchecked Sendable {
    struct Sub: Equatable, Sendable { var n: Int; var ext: String; var lang: String?; var name: String? }

    struct Item: Equatable, Sendable {
        /// 房间服务上的第几个。对方换了季，清单整份换掉，同一个 n 就是别的影片了：每次要用时按 path 现查
        var n: Int
        var path: String
        var name: String
        var container: String
        var size: Int64?
        var duration: Double?
        var subs: [Sub]
    }

    private let lock = NSLock()
    private var room = "", ticket = "", list: [Item] = []

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// share：房间服务发来的那一项。没有、看不懂的是收回了。回有没有借到
    @discardableResult
    func put(_ share: [String: Any]?, room code: String) -> Bool {
        let t = share?["ticket"] as? String ?? ""
        let l = (share?["items"] as? [[String: Any]] ?? []).compactMap(Self.item)
        return sync {
            (room, ticket, list) = l.isEmpty ? ("", "", []) : (code, t, l)
            return !l.isEmpty
        }
    }

    func clear() { put(nil, room: "") }

    var items: [Item] { sync { list } }
    func item(_ path: String) -> Item? { sync { list.first { $0.path == path } } }

    /// 现在该去哪儿取、带哪张票
    fileprivate func pass(_ path: String) -> (at: String, ticket: String)? {
        sync {
            guard !ticket.isEmpty, let i = list.first(where: { $0.path == path }) else { return nil }
            return ("/v1/rooms/\(room)/film/\(i.n)", ticket)
        }
    }

    private static func item(_ d: [String: Any]) -> Item? {
        guard let n = (d["n"] as? NSNumber)?.intValue, let path = d["path"] as? String, ExternalPath.isExternal(path) else { return nil }
        let subs = (d["subs"] as? [[String: Any]] ?? []).compactMap { s -> Sub? in
            guard let n = (s["n"] as? NSNumber)?.intValue, let ext = s["ext"] as? String else { return nil }
            return Sub(n: n, ext: ext, lang: s["lang"] as? String, name: s["name"] as? String)
        }
        return Item(n: n, path: path, name: d["name"] as? String ?? "", container: (d["container"] as? String ?? "").lowercased(),
                    size: (d["size"] as? NSNumber).flatMap { $0.int64Value > 0 ? $0.int64Value : nil },
                    duration: (d["duration"] as? NSNumber).flatMap { $0.doubleValue > 0 ? $0.doubleValue : nil }, subs: subs)
    }
}

/// 借来的影片怎么取：ExternalHTTP 的每个请求先过这里，换上现在的地址和票。票只给 Cuven 的房间服务。
/// 断线重连、换季以后票会换：旧的不认了就等新的，手上开着的影片接着读，不用重开
struct ExternalLoan: Sendable {
    static let header = "X-Watch-Ticket"

    let desk: ExternalDesk
    /// 房间服务（Backend.watchBase）
    let base: String
    /// 票不认了，最多等新的多久；多久看一次
    var patience = 15.0, step = 0.25

    /// 影片的地址（sub：第几条字幕）。里面写的是哪一部，不是房间服务上的地址：真去取时才换上
    func url(_ path: String, sub: Int? = nil) -> URL? {
        URL(string: base + "/film" + (sub.map { "/subs/\($0)" } ?? "") + "?p=" + (path.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
    }

    /// 换好地址、带上票发出去。status：回的是几百；drop：这个回应不要了
    func open<T>(_ request: URLRequest, status: (T) -> Int, drop: (T) -> Void, _ start: (URLRequest) async throws -> T) async throws -> T {
        guard let u = request.url, let c = URLComponents(url: u, resolvingAgainstBaseURL: false), u.absoluteString.hasPrefix(base + "/film"),
              let path = c.queryItems?.first(where: { $0.name == "p" })?.value else { throw ExternalError.badAddress }
        let tail = c.path.components(separatedBy: "/film").last ?? ""
        var tried: (at: String, ticket: String)?, waited = 0.0
        while true {
            if let p = desk.pass(path), tried == nil || p != tried!, let to = URL(string: base + p.at + tail) {
                var r = request
                r.url = to
                r.setValue(p.ticket, forHTTPHeaderField: Self.header)
                let got = try await start(r)
                guard [401, 403].contains(status(got)) else { return got }
                drop(got)
                tried = p
                continue
            }
            // 收回了的也从这里出去：播放器过一会儿再来问，那时说「一起看已结束。」
            guard waited < patience else { throw ExternalError.unreachable }
            do { try await Task.sleep(nanoseconds: UInt64(step * 1e9)) } catch { throw ExternalError.cancelled }
            waited += step
        }
    }
}
