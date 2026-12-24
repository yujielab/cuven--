// 连着真的 Jellyfin / Emby 走一遍「没有网」：下载好的片、几集 → 清除缓存 → 服务器连不上时重开 App，页面上要的都还在 → 连回来把标过的补上。
// 一步一个进程（重开 App），由 tests/offline.mjs 起；编：MAIN=offline OUT=/tmp/cuven-offline bash tools/typecheck/check.sh
import Foundation
import Observation

@MainActor final class T {
    static var fail = 0, pass = 0
    static func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { if c { pass += 1 } else { fail += 1; print("✗", n, x.map { "\($0)".prefix(700) } ?? "") } }
    static func wait(_ s: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while !done() { if Date() > end { return false }; try? await Task.sleep(nanoseconds: 50_000_000) }
        return true
    }
}

/// 几步之间记着的
struct Memo: Codable { var film = "", season = "", episodes: [String] = [], title = "", names: [Int: String] = [:], overview = "", marks = 0, items: [String] = [] }

@main struct Main {
    static let memoAt = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("memo.json")
    static var memo: Memo {
        get { (try? Data(contentsOf: memoAt)).flatMap { try? JSONDecoder().decode(Memo.self, from: $0) } ?? Memo() }
        set { try? JSONEncoder().encode(newValue).write(to: memoAt) }
    }

    @MainActor static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment, step = env["STEP"] ?? ""
        let up = NetworkPath(online: true, kind: .wifi, expensive: false, constrained: false)
        NetworkAuto.shared.currentPath = up
        ImagePipeline.shared.fetch = { u in
            guard let own = ExternalImageTrust.http(for: u) else { return Data("tmdb".utf8) }
            return try? await own.send(URLRequest(url: u), limit: 8 << 20).0
        }
        if step.hasSuffix("off") {
            NetworkAuto.shared.offline = true
            NetworkAuto.shared.currentPath = NetworkPath(online: false, kind: .other, expensive: false, constrained: false)
        }
        do {
            switch step {
            case "add": try await add(env)
            case "pin": await pin()
            case "off": await off()
            case "own": try own()
            case "ownup": await ownUp()
            case "ownoff": await ownOff()
            default: await back()
            }
        } catch { T.ok(false, "出错", error) }
        // 排着写的（DiskCache、OfflineKit）写完再走
        try? await Task.sleep(nanoseconds: 700_000_000)
        UserDefaults.standard.synchronize()
        print("offline \(step):", T.pass, "passed,", T.fail, "failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    /// 加上服务器，挑一部电影、一季里的两集，当成下载好了（文件是假的，几百个字节）
    @MainActor static func add(_ env: [String: String]) async throws {
        let model = AppModel(), store = ExternalStore.shared, kind = ExternalKind(rawValue: env["KIND"]!)!
        store.attach(model, user: "me")
        let f = try await ExternalConnect.find(kind, address: env["BASE"]!, device: ExternalStore.device)
        let d = try await ExternalConnect.signIn(f, username: env["VIEWER_USER"]!, password: env["VIEWER_PASS"]!, device: ExternalStore.device)
        store.add(d.server, secret: d.secret)
        T.ok(await T.wait(20) { store.status[d.server.id] == .idle && !model.videos.isEmpty }, "连上、取到清单", store.status[d.server.id] as Any)
        var m = Memo()
        for v in model.videos.prefix(12) where m.film.isEmpty {
            await store.open(film: v.path)
            if let x = model.video(path: v.path), let i = model.meta(x), (i.overview ?? "").count > 5 { m.film = x.path; m.title = model.title(x); m.overview = i.overview ?? "" }
        }
        var chosen: [EpisodeFile] = []
        for s in model.series.prefix(8) where chosen.isEmpty {
            let seasons = try await store.seasons(opening: s.path, ExternalWanted(s, model)).filter { $0.seasonSlot > 0 && ($0.episodes ?? 0) > 1 }
            guard let one = seasons.first else { continue }
            chosen = Array(try await store.episodeFiles(one.path).prefix(2))
            m.season = one.path
        }
        T.ok(!m.film.isEmpty && chosen.count == 2, "服务器上有能试的一部电影、一部剧", m)
        m.episodes = chosen.map(\.path)
        var items: [Precache.Item] = [item(m.film, nil)]
        items += chosen.map { item($0.path, m.season, $0) }
        for i in items {
            let film = ExternalCopy(size: 300, etag: "a", container: "mkv"), dir = PrecacheFiles.dir(i.id)
            var c = film
            c.item = String((ExternalPath.split(i.path)?.rest ?? "").prefix { $0 != "~" })
            for p in c.pieces {
                try FileManager.default.createDirectory(at: dir.appendingPathComponent(p.rel).deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(count: Int(p.length)).write(to: dir.appendingPathComponent(p.rel))
            }
            T.ok(c.save(in: dir), "清单写上")
        }
        try JSONEncoder().encode(items).write(to: PrecacheFiles.root.appendingPathComponent("index.json"))
        memo = m
    }

    @MainActor static func item(_ path: String, _ series: String?, _ f: EpisodeFile? = nil) -> Precache.Item {
        let id = PrecacheFiles.id(for: path), now = Date().timeIntervalSince1970
        return Precache.Item(id: id, path: path, name: f?.name ?? "片.mkv", size: 300, target: 300, bytes: 300, start: 0, cursor: 0, phase: .done, created: now, used: now,
                             full: true, series: series, episode: f?.ep)
    }

    /// 重开 App、有网：资料、图、片头存在旁边。再清除缓存
    @MainActor static func pin() async {
        var m = memo
        let model = AppModel(), store = ExternalStore.shared, kit = OfflineKit.shared
        model.start()
        store.attach(model, user: "me")
        await store.waitReady()
        kit.attach(model)
        T.ok(await T.wait(40) { kit.cards.count == 2 && kit.episodes(m.season).count == 2 }, "一部电影、一季各存了一份", kit.cards.keys)
        T.ok(await T.wait(20) { ([m.film] + m.episodes).allSatisfy { p in Precache.shared.folder(of: p).map { ExternalCopy.hasMarks(in: $0) } == true } }, "片头、章节问过了")
        for (n, e) in kit.episodes(m.season) { m.names[n] = e.name ?? "" }
        m.items = kit.cards.values.flatMap(\.art)
        T.ok(!m.items.isEmpty && m.items.allSatisfy { URL(string: $0).map(OfflineArt.has) == true }, "用得着的图都在", m.items)
        if let d = Precache.shared.folder(of: m.film) {
            // 有没有标记看服务器：放一条进去，好看没有网时拿不拿得到
            ExternalCopy.load(in: d)?.keep(marks: [ExternalChapter(kind: .introStart, start: 5), ExternalChapter(kind: .introEnd, start: 65)], in: d)
        }
        let cards = (try? FileManager.default.contentsOfDirectory(at: OfflineCard.root.appendingPathComponent("cards"), includingPropertiesForKeys: nil)) ?? []
        let text = cards.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
        let e = ProcessInfo.processInfo.environment
        T.ok(!text.isEmpty && !text.contains(store.secret(store.servers[0].id).token ?? "没有") && !text.contains(e["VIEWER_PASS"]!), "存着的里面没有令牌、密码")
        memo = m
        DiskCache.clear()
        T.ok(DiskCache.load(ExternalShelf.self, ExternalShelf.file) == nil, "缓存清掉了")
    }

    /// 重开 App、服务器连不上
    @MainActor static func off() async {
        let m = memo, model = AppModel(), store = ExternalStore.shared
        model.start()
        store.attach(model, user: "me")
        await store.waitReady()
        await store.shelve()
        let picks = OfflinePick.all(Array(Precache.shared.items.values), servers: Set(store.servers.map(\.id)))
        let cards = model.entries(offline: picks)
        T.ok(cards.count == 2, "「已下载」：一部电影、一季", cards.map(\.id))
        let v = model.video(path: m.film)
        T.ok(v.map { model.title($0) } == m.title && v.flatMap { model.meta($0) }?.overview == m.overview, "电影：片名、简介都在", v as Any)
        T.ok(model.season(path: m.season)?.path == m.season && model.seriesMetas[m.season] != nil, "那一季也在")
        let t0 = Date(), files = (try? await store.episodeFiles(m.season)) ?? [], info = await model.episodeInfo(m.season)
        T.ok(files.map(\.path) == m.episodes, "分集：列下载好的那几集", files)
        T.ok(info.count == 2 && m.names.allSatisfy { info[$0.key]?.name ?? "" == $0.value }, "分集的名字、简介都在", info)
        T.ok(Date().timeIntervalSince(t0) < 1, "马上就有，不等服务器", Date().timeIntervalSince(t0))
        let kept = await store.kept(m.film)
        T.ok(kept?.stream.chapters.map(\.start) == [5, 65] && kept?.client != nil, "片头跳得了，进度照样记给那台服务器", kept?.stream.chapters as Any)
        T.ok(m.items.allSatisfy { URL(string: $0).flatMap(OfflineArt.data) != nil }, "图都在")
        T.ok(store.canMark(m.episodes[0]), "没有网也标得了")
        store.mark(m.episodes[0], series: m.season, watched: true)
        // 服务器还在名单里、只是连不上：不当成没有了
        T.ok(Precache.shared.items.values.allSatisfy { $0.gone != true }, "下载的不标成「服务器上没有了」")
    }

    // MARK: 只有片库、没有自己服务器的人：下载好一部，缓存被清掉了

    static let film = Video(name: "下载好的.2160p.mkv", path: "/ram/下载好的.2160p.mkv", added: "2026-12-01T00:00:00Z")

    static let show = "/ram/剧.S01"

    @MainActor static func own() throws {
        let i = item(film.path, nil), dir = OfflineCard.root.appendingPathComponent("cards", isDirectory: true)
        var c = OfflineCard(key: i.id)
        (c.film, c.meta) = (film, Meta(id: 1, title: "下载好的", year: "2026", poster: "/p1.jpg", type: "movie"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(c).write(to: dir.appendingPathComponent(i.id + ".json"))
        try FileManager.default.createDirectory(at: PrecacheFiles.dir(i.id), withIntermediateDirectories: true)
        // 片库剧集的两集：没有网也列得出来，片库的电影清单里没有它们也不算「已从片库移除」
        let two = [2, 1].map { (n: Int) in item("\(show)/E\(n).mkv", show, EpisodeFile(ep: n, path: "\(show)/E\(n).mkv", name: "E\(n).mkv")) }
        for x in two { try FileManager.default.createDirectory(at: PrecacheFiles.dir(x.id), withIntermediateDirectories: true) }
        try JSONEncoder().encode([i] + two).write(to: PrecacheFiles.root.appendingPathComponent("index.json"))
        T.ok(OfflineKit.shared.films.count == 1, "存着一部", OfflineKit.shared.films)
    }

    /// 有网时打开：资料问回来以前一直是占位，不先闪一下只有那一部的主页，也不先把头图定下来
    @MainActor static func ownUp() async {
        let model = AppModel()
        model.start()
        var early: [String] = []
        T.ok(await T.wait(15) {
            let n = model.movies.count
            if n == 1 { early.append("只有一部") }
            if model.heroResolved, n < 3 { early.append("头图先定了") }
            return n == 3
        }, "三部都来了", model.movies.count)
        T.ok(early.isEmpty, "来齐以前一直是占位", Set(early))
        T.ok(await T.wait(15) { model.heroResolved }, "来齐以后才挑头图")
        let l = (try? await APIClient.shared.episodes(seriesPath: show)) ?? []
        T.ok(l.map(\.ep) == [1, 2], "片库的剧问不到分集：列下载好的那几集", l)
        T.ok(Precache.shared.orphans.isEmpty, "下载好的分集不当成从片库移除了", Precache.shared.orphans)
        DiskCache.clear()
    }

    /// 没有网时打开：垫上下载好的那一部，片名、海报都在
    @MainActor static func ownOff() async {
        let model = AppModel()
        model.start()
        T.ok(await T.wait(15) { model.movies.count == 1 }, "下载好的那一部在主页上", model.movies.count)
        T.ok(model.title(film) == "下载好的" && model.phase == .ready, "片名也在，不说无法载入", model.title(film))
        T.ok(await T.wait(15) { model.heroResolved }, "头图的位置不一直占着")
        let t0 = Date(), l = (try? await APIClient.shared.episodes(seriesPath: show)) ?? []
        T.ok(l.map(\.path) == ["\(show)/E1.mkv", "\(show)/E2.mkv"] && Date().timeIntervalSince(t0) < 1, "片库的剧：没有网马上列下载好的那几集", l)
    }

    /// 连回来：标过的补上去，清单重新读
    @MainActor static func back() async {
        let m = memo, model = AppModel(), store = ExternalStore.shared
        model.start()
        store.attach(model, user: "me")
        await store.waitReady()
        T.ok(await T.wait(25) { store.servers.first.map { store.status[$0.id] == .idle } == true && model.videos.count > 1 }, "清单重新读了", model.videos.count)
        var seen = false
        for _ in 0..<20 where !seen {
            store.forgetSeasons(store.servers[0].id)
            seen = (try? await store.episodeFiles(m.season))?.first { $0.path == m.episodes[0] }?.state?.played == true
            if !seen { try? await Task.sleep(nanoseconds: 500_000_000) }
        }
        T.ok(seen, "没有网时标的已看，连上以后补到了服务器上")
        // 收拾：标回没看过
        store.mark(m.episodes[0], series: m.season, watched: false)
        try? await Task.sleep(nanoseconds: 4_000_000_000)
    }
}
