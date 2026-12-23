import Foundation

/// 详情页、演员页上另外问媒体服务器的那几样：预告片和花絮、演员的作品、同类的几部。
/// 滚到、点开才问，十分钟内不重问，慢的不等
@MainActor
final class ExternalMore {
    static let shared = ExternalMore()

    private struct Kept<T> { var at = Date(), value: T }
    private static let fresh: Double = 600

    private var bonus: [String: Kept<[Trailer]>] = [:]
    private var similar: [String: Kept<[HomeEntry]>] = [:]
    private var artists: [String: Kept<Artist>] = [:]
    /// 预告片、花絮的路径：放它们不记进度、不报给服务器、不收进清单、不找字幕
    private var extras = Set<String>()

    /// 一位演员：找到的 TMDB 编号、服务器自己的简介、他在那几台上的作品
    struct Artist {
        var tmdb: Int?
        var info: PersonInfo?
        var works: [ActorWork] = []
    }

    private var store: ExternalStore { .shared }

    private init() {}

    func isExtra(_ path: String) -> Bool { extras.contains(path) }

    private func recall<T>(_ k: Kept<T>?) -> T? { k.flatMap { Date().timeIntervalSince($0.at) < Self.fresh ? $0.value : nil } }

    /// 自己拍的、音乐视频
    func isClip(_ path: String) -> Bool {
        guard let (id, key) = ExternalPath.split(path) else { return false }
        let item = String(key.prefix { $0 != "~" })
        return (store.catalog(id)?.movie(item) ?? store.guests[ExternalPath.file(id, item)]?.movie)?.clip == true
    }

    // MARK: 预告片、花絮

    /// 这一部的几份里，第一个有预告片或花絮的那台服务器上的。没说有的不问
    func bonus(of paths: [String]) async -> [Trailer] {
        guard !DemoData.enabled else { return [] }
        for path in paths {
            guard let id = ExternalPath.server(of: path), let s = store.server(id), store.reachable.contains(where: { $0.id == id }), let (key, film, trailers, extras) = counts(path, id), trailers + extras > 0 else { continue }
            let slot = "\(id)/\(key)"
            if let hit = recall(bonus[slot]) { return hit }
            let list = try? await store.media(s) { c in
                async let a = trailers > 0 ? c.extras(of: key, trailers: true) : []
                async let b = extras > 0 ? c.extras(of: key, trailers: false) : []
                // 一样没问成的，另一样照出
                return ((try? await a) ?? []) + ((try? await b) ?? [])
            }
            guard let list, !list.isEmpty else { continue }
            var seen = Set<String>()
            let out = list.filter { seen.insert($0.key).inserted }.map { x -> Trailer in
                let at = ExternalPath.file(id, x.key)
                self.extras.insert(at)
                // 4.10 的预告片名字前面带着片名
                let name = x.name.map { $0.hasPrefix(film + " - ") ? String($0.dropFirst(film.count + 3)) : $0 }
                return Trailer(title: name, hls: "", duration: x.duration, image: x.image, path: at, isExtra: !x.isTrailer)
            }
            bonus[slot] = Kept(value: out)
            return out
        }
        return []
    }

    private func counts(_ path: String, _ id: String) -> (key: String, title: String, trailers: Int, extras: Int)? {
        let c = store.catalogs[id]
        if let t = ExternalPath.tv(path) { return c?.show(t.show).map { ($0.key, $0.title, $0.trailers ?? 0, $0.extras ?? 0) } }
        guard let (_, key) = ExternalPath.split(path) else { return nil }
        return c?.movie(String(key.prefix { $0 != "~" })).map { ($0.key, $0.title, $0.trailers ?? 0, $0.extras ?? 0) }
    }

    // MARK: 演员

    /// 他在用户的几台媒体服务器上的作品。没有 TMDB 编号的先在他那台服务器上取一次条目，看有没有写着
    func artist(_ m: CastMember) async -> Artist {
        guard !DemoData.enabled, m.id != nil || m.place != nil else { return Artist() }
        await store.waitReady()
        let slot = "\(m.id ?? 0)|\(m.place ?? "")|\(store.reachable.map(\.id).joined(separator: ","))"
        if let hit = recall(artists[slot]) { return hit }
        var out = Artist(tmdb: m.id), whole = true
        // 从哪台服务器点进来的：那台上的编号就在手上
        let home = m.place.flatMap { ExternalPath.split($0) }, key = home.map { $0.rest.replacingOccurrences(of: "person/", with: "") }
        if m.id == nil, let home, let key, let s = store.server(home.server), store.reachable.contains(s) {
            if let one = await within({ try await self.store.media(s) { try await $0.artist(key) } }) {
                if let one {
                    out.tmdb = one.tmdb
                    out.info = PersonInfo(id: one.tmdb ?? 0, name: one.name.isEmpty ? nil : one.name, biography: one.overview, birthday: one.birthday)
                }
            } else { whole = false }
        }
        let tmdb = out.tmdb, name = m.name
        let got = await withTaskGroup(of: (String, [ExternalTitle]?).self) { g in
            for s in store.reachable {
                let here = s.id == home?.server ? key : nil
                guard here != nil || tmdb != nil else { continue }
                g.addTask {
                    (s.id, await self.within { try await self.store.media(s) { c in
                        var who = here
                        if who == nil, let tmdb { who = try await c.artist(tmdb: tmdb, name: name)?.key }
                        guard let who else { return [] }
                        return try await c.works(of: who)
                    } })
                }
            }
            var all: [String: [ExternalTitle]?] = [:]
            for await (id, l) in g { all[id] = l }
            return all
        }
        for s in store.reachable {
            guard let answer = got[s.id] else { continue }
            guard let list = answer else { whole = false; continue }
            for x in await store.cards(s.id, list) {
                out.works.append(ActorWork(entry: x.entry, character: nil, date: x.title.year.map(String.init)))
            }
        }
        // 有一台没回来的不记：下次打开再问
        if whole, !Task.isCancelled { artists[slot] = Kept(value: out) }
        return out
    }

    /// 8 秒没回来就算了
    private func within<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async -> T? {
        let job = Task { try await body() }
        let r = try? await ExternalStore.first(job, within: 8)
        if r == nil { job.cancel() }
        return r
    }

    /// 片库里的在前面挑，服务器上的按 TMDB 编号去重后接进来，新的在前
    func merged(_ own: [ActorWork], _ more: [ActorWork], _ credits: [PersonCredit]?, _ model: AppModel) -> [ActorWork] {
        guard !more.isEmpty else { return own }
        var seen = Set(own.map { slot($0.entry, model) }), out = own
        let roles = Dictionary((credits ?? []).map { (($0.mediaType == "tv" ? "t" : "m") + String($0.id), $0) }) { a, _ in a }
        for w in more {
            let k = slot(w.entry, model)
            guard seen.insert(k).inserted else { continue }
            out.append(ActorWork(entry: w.entry, character: roles[k]?.character, date: roles[k]?.date ?? w.date))
        }
        return out.enumerated().sorted { ($0.element.date ?? "", $1.offset) > ($1.element.date ?? "", $0.offset) }.map(\.element)
    }

    /// 是哪一部：认得出 TMDB 编号的看编号
    private func slot(_ e: HomeEntry, _ model: AppModel) -> String {
        switch e {
        case .movie(let v): return ExternalShelf.known(model.meta(v)?.id).map { "m\($0)" } ?? e.id
        case .series(let s): return ExternalShelf.known(s.tmdbId ?? model.seriesMetas[s.path]?.id).map { "t\($0)" } ?? e.id
        }
    }

    // MARK: 某一年、某一类：片库的列完以后接着列服务器上的

    /// 没有媒体服务器的是 nil
    func feed(years: [Int] = [], genre: String? = nil) -> ServerFeed? {
        guard !DemoData.enabled, !store.reachable.isEmpty else { return nil }
        return ServerFeed(.everywhere(movies: true, shows: true, years: years, genres: genre.map(ExternalGenre.names) ?? []))
    }

    /// 片库的在前；服务器上的接在后面，片库里已经有的不再出
    func following(_ own: [HomeEntry], _ feed: ServerFeed?, _ model: AppModel) -> [HomeEntry] {
        guard let more = feed?.entries, !more.isEmpty else { return own }
        var seen = Set(own.map { slot($0, model) })
        return own + more.filter { seen.insert(slot($0, model)).inserted }
    }

    // MARK: 同类的几部

    /// 和它同类的几部（同一台服务器上的）。没问成、没有的是空的
    func similar(to path: String) async -> [HomeEntry] {
        guard !DemoData.enabled, let (id, rest) = ExternalPath.split(path), let s = store.server(id), store.reachable.contains(s), s.kind.isMediaServer else { return [] }
        let show = ExternalPath.tv(path)?.show, key = show ?? String(rest.prefix { $0 != "~" }), slot = "\(id)/\(key)"
        if let hit = recall(similar[slot]) { return hit }
        guard let list = await within({ try await self.store.media(s) { try await $0.similar(to: key, movie: show == nil) } }) else { return [] }
        // 老版本拿不相干的凑数：至少有一种类型一样的才算
        let c = store.catalogs[id], mine = Set(show.map { c?.show($0)?.genres ?? [] } ?? c?.movie(key)?.genres ?? [])
        let out = await store.host(id, list.filter { !mine.isDisjoint(with: ($0.movie?.genres ?? $0.show?.genres) ?? []) })
        similar[slot] = Kept(value: out)
        return out
    }
}

extension ExternalStore {
    /// 管理员让不让这个账户下载。没说过的当让。朋友分享来的只能看，不能下载：停止分享了就该没有了
    func mayDownload(_ path: String) -> Bool { server(ExternalPath.server(of: path)).map { $0.policy?.downloads != false && $0.kind != .folder } ?? true && !ExternalShare.shared.isGift(path) }

    /// 分成几个文件的（cd1、cd2）：下载只会下到其中一段，先不给
    func isSplit(_ path: String) -> Bool {
        guard ExternalPath.tv(path) == nil, let (id, key) = ExternalPath.split(path) else { return false }
        return (catalogs[id]?.movie(String(key.prefix { $0 != "~" }))?.parts ?? 1) > 1
    }
}

/// 详情页「导演」「出品」点进去看的：那台服务器上他的、它的别的作品
struct ExternalMakers: Hashable {
    var director: Route?
    var studio: String?
    var studioRoute: Route?
}

extension ExternalStore {
    /// 仿 Emby 的服务不认按人、按出品方问的：没有
    func makers(of path: String) -> ExternalMakers? {
        guard !DemoData.enabled, let (id, key) = ExternalPath.split(path), let s = server(id), s.kind.isMediaServer, s.loose != true else { return nil }
        let show = ExternalPath.tv(path).flatMap { catalogs[id]?.show($0.show) }, film = show == nil ? catalogs[id]?.movie(String(key.prefix { $0 != "~" })) : nil
        let studio = (show?.studios ?? film?.studios)?.first
        guard studio != nil || film?.directorID != nil else { return nil }
        return ExternalMakers(director: film?.directorID.map { .person(CastMember(name: film?.director ?? "", place: ExternalPath.file(id, "person/\($0)"))) },
                              studio: studio?.name, studioRoute: studio.map { .serverLibrary(id, ExternalRoot(id: $0.id, name: $0.name, type: "studio")) })
    }
}
