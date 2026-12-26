// 「文件」里的文件夹在片库那一层（ExternalStore+Folder）：App 自己的 ExternalStore 从加进来走到移除，文件夹是这台机器上普通的目录，书签、iCloud 用替身。
//   MAIN=folder OUT=/tmp/cuven-folder bash tools/typecheck/check.sh
//   再 APP=/tmp/cuven-folder/app node tests/folder.mjs（带着跑：<空目录> <一部真的能放的 mkv>）
import Foundation
import Observation

@MainActor final class T {
    static var pass = 0, fail = 0
    static func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { if c { pass += 1 } else { fail += 1; print("✗", n, x.map { "\($0)".prefix(700) } ?? "") } }
    static func wait(_ s: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while !done() { if Date() > end { return false }; await rest(0.02) }
        return true
    }
    static func rest(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
}

/// 书签就是路径；away：内容还在网上的
final class Gate: FolderGate, @unchecked Sendable {
    private let lock = NSLock()
    private var gone: Set<String> = []
    private var inside = 0
    var broken = false, fails = false, asked = 0, made = 0
    func hide(_ n: String, _ on: Bool) { lock.withLock { if on { gone.insert(n) } else { gone.remove(n) } } }
    var busy: Int { lock.withLock { inside } }
    func resolve(_ mark: Data) throws -> (url: URL, stale: Bool) {
        if broken { throw NSError(domain: NSCocoaErrorDomain, code: 259) }
        let p = String(decoding: mark, as: UTF8.self).split(separator: "|").map(String.init)
        guard FileManager.default.fileExists(atPath: p[0]) else { throw NSError(domain: NSCocoaErrorDomain, code: 4) }
        return (URL(fileURLWithPath: p[0]), p.count == 1)
    }
    /// 头一次给的是旧的：用一次就换
    func bookmark(_ url: URL) throws -> Data { Data((url.path + (lock.withLock { made += 1; return made } > 1 ? "|new" : "")).utf8) }
    func enter(_ url: URL) -> Bool { lock.withLock { inside += 1 }; return true }
    func leave(_ url: URL) { lock.withLock { inside -= 1 } }
    func seed(_ url: URL) -> String { url.path }
    func name(_ url: URL) -> String { url.lastPathComponent }
    func isAway(_ url: URL) -> Bool { lock.withLock { gone.contains(url.lastPathComponent) } }
    func fetch(_ url: URL) throws { lock.withLock { asked += 1 } }
    func isFailed(_ url: URL) -> Bool { fails }
}

@main struct Main {
    @MainActor static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        do { try await go(URL(fileURLWithPath: CommandLine.arguments[1]), CommandLine.arguments[2]) } catch { T.ok(false, "出错", error) }
        print("folder:", T.pass, "passed,", T.fail, "failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    static func put(_ dir: URL, _ rel: String) throws {
        let u = dir.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: u.path, contents: nil)
        let h = try FileHandle(forWritingTo: u)
        try h.truncate(atOffset: 30_000_000)
        try h.close()
    }

    @MainActor static func go(_ top: URL, _ film: String) async throws {
        let gate = Gate(), store = ExternalStore.shared, model = AppModel(), fm = FileManager.default, d = top.appendingPathComponent("移动硬盘")
        func ok(_ c: Bool, _ n: String, _ x: Any? = nil) { T.ok(c, n, x) }
        FolderSystem.gate = gate
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        try fm.copyItem(atPath: film, toPath: d.appendingPathComponent("Dune (2021).mkv").path)
        try put(d, "Heat (1995).mkv"); try put(d, "Show (2020)/S01E01.mkv"); try put(d, "Show (2020)/S01E02.mkv")
        // 修改日期：Heat 最新，剧第二，Dune 最早
        for (rel, y) in [("Dune (2021).mkv", 1.0), ("Show (2020)/S01E01.mkv", 2), ("Show (2020)/S01E02.mkv", 2), ("Heat (1995).mkv", 3)] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000 + y * 86400)], ofItemAtPath: d.appendingPathComponent(rel).path)
        }
        store.attach(model, user: "u1")
        ok(await T.wait(3) { store.ready }, "开始了", nil)

        // ── 排队的：等的那件刚做完、后来的正好到点，不能从此当成一直卡着 ──
        var jammed = 0
        for i in 0..<60 {
            let lane = FolderLane(), slow = Task { try await lane.run(within: 5) { _ in usleep(10_000) } }
            await T.rest(0.002)
            _ = try? await lane.run(within: 0.0075 + Double(i % 6) * 0.0002) { _ in }
            _ = try? await slow.value
            await T.rest(0.02)
            if lane.isStuck { jammed += 1 }
        }
        ok(jammed == 0, "排队到点的不算卡住", jammed)

        // ── 加进来 ──
        func add(_ u: URL) async throws -> String {
            let x = try await store.picked(u)
            x.close()
            store.add(x.server, secret: x.secret)
            return x.server.id
        }
        let id = try await add(d)
        func has(_ t: String) -> Bool { model.videos.contains { $0.name.hasPrefix(t) } }
        ok(await T.wait(5) { has("Dune") && has("Heat") && store.status[id] == .idle }, "并进片库", (model.videos.map(\.name), store.status))
        let s = store.server(id)!, dune = model.videos.first { $0.name.hasPrefix("Dune") }!.path
        func row(_ l: [HomeEntry]?) -> [String] { (l ?? []).map { e in switch e { case .movie(let v): return String(v.name.prefix(4)); case .series(let x): return ExternalPath.isExternal(x.path) ? "Show" : "?" } } }
        ok(row(store.listed(on: id)) == ["Heat", "Show", "Dune"], "它的页面：电影和剧合在一起，新的在前", row(store.listed(on: id)))
        ok(row(store.newcomers[id]) == ["Heat", "Show", "Dune"] && row(store.listed(on: id, most: 1)) == ["Heat"], "主页也有它的一排", store.newcomers)
        let bare = top.appendingPathComponent("空的")
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        let none = try await add(bare)
        ok(await T.wait(5) { store.catalogs[none] != nil && store.status[none] == .idle } && store.newcomers[none]?.isEmpty != false, "什么都没有的：主页上没有它的一排", store.newcomers)
        store.remove(none)
        ok(await T.wait(5) { store.newcomers[none] == nil }, "移除了就不留")
        // 头一次读得慢的：读到一半就有得看，存着的只有整份
        let big = top.appendingPathComponent("大的")
        for i in 0..<1500 { try put(big, "片\(i) (2020)/x.mkv") }
        WebDAVClient.lead = 0
        let slow = try await add(big)
        ok(await T.wait(20) { store.partly.contains(slow) && !store.listed(on: slow).isEmpty }, "还没读完，先看得到一部分", (store.status[slow] as Any, store.catalogs[slow]?.movies.count as Any))
        ok(DiskCache.load(ExternalCatalog.self, "external-\(slow).json") == nil || !store.partly.contains(slow), "一部分的不存")
        do { _ = try await store.open(ExternalPath.file(slow, "还没读到"), name: ""); ok(false, "没读到的") } catch { ok(!store.partly.contains(slow) || ExternalStore.plain(error) == .unreachable, "还没读到的，不说没了", error) }
        ok(await T.wait(60) { store.status[slow] == .idle && store.listed(on: slow).count == 1500 } && store.partly.isEmpty && store.catalogs[slow]?.truncated == false, "读完换成整份", store.catalogs[slow]?.movies.count as Any)
        WebDAVClient.lead = 5
        store.remove(slow)
        ok(await T.wait(5) { store.newcomers[slow] == nil }, "移除了")
        ok(s.kind == .folder && s.name == "移动硬盘" && !s.base.contains(top.path), "名单里那一条", s)
        ok(await T.wait(2) { String(decoding: store.secret(id).bookmark ?? Data(), as: UTF8.self).hasSuffix("|new") }, "旧书签换来的新的存回去了")
        let saved = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("cuven") }.map { v in (v.value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(v.value)" }.joined()
        ok(saved.contains(id) && !saved.contains(top.path) && !saved.contains(top.path.replacingOccurrences(of: "/", with: "\\/")), "存着的名单里没有路径，也没有书签")
        let again = try await add(d)
        ok(again == id && store.servers.count == 1, "同一个再加一次还是一条")
        // 退回老版本：它不认得文件夹、Plex，名单里有一条看不懂就整份读不出来
        struct Old: Decodable { enum Kind: String, Decodable { case webdav, emby, jellyfin }; var id: String, kind: Kind }
        func old() -> [Old]? { UserDefaults.standard.data(forKey: "cuven.external.servers.u1").flatMap { try? JSONDecoder().decode([Old].self, from: $0) } }
        store.servers.append(ExternalServer(id: "nas00000", kind: .webdav, name: "NAS", base: "http://127.0.0.1:9/dav", username: "")); store.save()
        ok(old()?.map(\.id) == ["nas00000"] && ExternalStore.stored("u1") == store.servers, "老版本还读得出别的几台，这一版读回来先后不变", (old() as Any, ExternalStore.stored("u1").map(\.id)))
        store.servers.removeLast(); store.save()
        ok(old() == nil && ExternalStore.stored("u1") == store.servers, "只剩文件夹也读得回来")
        _ = await T.wait(5) { store.status[id] == .idle }

        // ── 和云端、分享、下载都没有关系 ──
        ok(!s.kind.joinsCloud && !s.kind.isMediaServer, "不进云端")
        let v = model.videos.first { $0.path == dune }!
        ok(!ExternalShare.shared.invites(v, model) && !ExternalShare.shared.shares(dune, series: nil), "不能一起看、不能分享")
        ok(!Precache.shared.offersDownload(dune) && !store.mayDownload(dune), "没有下载钮")
        ok(await store.weigh(dune) == nil, "不为了知道多大去开它")
        ok(store.reachable.isEmpty && s.lines == nil, "没有线路，搜索不去问它")

        // ── 打开 ──
        let o = try await store.open(dune, name: "")
        ok(o.client == nil && o.stream.url?.absoluteString.contains(top.path) == false, "打得开", o.stream.url as Any)
        let r = try await ExternalFileReader.open(http: o.http, url: o.stream.url!, headers: [:])
        ok(r.size == (try fm.attributesOfItem(atPath: film)[.size] as? NSNumber)?.int64Value, "读得到")
        let season = model.series.first { ExternalPath.isExternal($0.path) }!, eps = try await store.episodeFiles(season.path)
        ok(eps.map(\.ep) == [1, 2], "剧集", eps)

        // ── 内容还在网上 ──
        gate.hide("Dune (2021).mkv", true)
        var said: [Bool] = []
        ExternalPlayback.shared.onFetching = { p, on in if p == dune { said.append(on) } }
        do { _ = try await store.open(dune, name: "", ahead: true); ok(false, "先打开着的不去下") } catch { ok(ExternalStore.plain(error) == .cancelled && gate.asked == 0, "先打开着的不去下", error) }
        let job = Task { try await store.open(dune, name: "") }
        ok(await T.wait(2) { said == [true] } && gate.asked == 1, "说一声正在下，叫系统去下一次", (said, gate.asked))
        gate.hide("Dune (2021).mkv", false)
        ok((try? await job.value) != nil && said.last == false, "下完了接着放", said)
        gate.hide("Dune (2021).mkv", true)
        let quit = Task { try await store.open(dune, name: "") }
        await T.rest(0.3); quit.cancel()
        do { _ = try await quit.value; ok(false, "关了播放器就不等") } catch { ok(ExternalStore.plain(error) == .cancelled, "关了播放器就不等", error) }
        gate.fails = true
        do { _ = try await store.open(dune, name: ""); ok(false, "下不来的说一声") } catch { ok(ExternalStore.plain(error) == .fetching, "下不来的说一声", error) }
        gate.fails = false; gate.hide("Dune (2021).mkv", false)

        // ── 只是文件没了 ──
        let heat = model.videos.first { $0.name.hasPrefix("Heat") }!, at = d.appendingPathComponent("Heat (1995).mkv"), aside = top.appendingPathComponent("挪开.mkv")
        try fm.moveItem(at: at, to: aside)
        do { _ = try await store.open(heat.path, name: ""); ok(false, "文件没了") } catch { ok(ExternalStore.plain(error) == .removed, "文件没了，说的是文件", error) }
        try fm.moveItem(at: aside, to: at)

        // ── 拔了、插回去 ──
        model.playback.update(WatchEntry(path: dune, name: "Dune (2021).mkv", title: "Dune", position: 600, duration: 6000, updated: Date()))
        let away = top.appendingPathComponent("拔了")
        try fm.moveItem(at: d, to: away)
        store.disk(s).close(); store.http(store.server(id)!).disk?.close(); store.links[id] = nil
        store.refresh(id)
        ok(await T.wait(5) { store.status[id] == .failed(.unplugged) }, "说没连上", store.status)
        ok(has("Dune") && has("Heat") && !store.needsHand(id), "片库里的都留着，也不用人去改")
        do { _ = try await ExternalPlayback.shared.open(dune, name: ""); ok(false, "放不了") } catch { ok((error as? ExternalError) == .unplugged && ExternalError.unplugged.isFinal, "放的时候直说", error) }
        try fm.moveItem(at: away, to: d)
        try put(d, "Arrival (2016).mkv"); try fm.removeItem(at: d.appendingPathComponent("Heat (1995).mkv"))
        store.refresh(id)
        ok(await T.wait(5) { has("Arrival") && !has("Heat") && store.status[id] == .idle }, "插回去：加了的有，删了的没有", model.videos.map(\.name))

        // ── 书签坏了，重新选取到搬了家的那一个 ──
        gate.broken = true
        store.links[id]?.shutdown(); store.links[id] = nil
        store.refresh(id)
        ok(await T.wait(5) { store.status[id] == .failed(.unpicked) } && store.needsHand(id), "请人重新选取", store.status)
        gate.broken = false
        var mine = store.server(id)!; mine.name = "我的硬盘"; store.update(mine)
        let moved = top.appendingPathComponent("新的硬盘")
        try fm.moveItem(at: d, to: moved)
        let back = try await store.picked(moved, for: id)
        back.close(); store.add(back.server, secret: back.secret)
        ok(await T.wait(5) { store.status[id] == .idle && has("Dune") }, "重新选取以后接着用", store.status)
        ok(store.servers.count == 1 && store.server(id)?.name == "我的硬盘" && model.videos.first { $0.name.hasPrefix("Dune") }?.path == dune && model.playback.resumePosition(dune) == 600, "名字、看到哪儿了都在", store.servers.map(\.name))

        // 原来那个地方又有了一个文件夹（旧硬盘插回来了）：是另一条，不能把重新选取过的那条顶掉
        let shot = store.secret(id).bookmark
        try put(d, "Alien (1979).mkv")
        let second = try await add(d)
        ok(second != id && store.servers.count == 2 && store.secret(id).bookmark == shot, "重新选取过的那条指着别处：旧的再加进来是新的一条", store.servers.map(\.base))
        ok(await T.wait(5) { has("Alien") && has("Dune") && store.status[second] == .idle }, "两条都在", model.videos.map(\.name))
        let third = try await add(d)
        ok(third == second && store.servers.count == 2, "再加一次还是那一条")
        store.remove(second)
        do { _ = try await store.open(ExternalPath.file(id, "没有这一份"), name: ""); ok(false, "清单里没有的") } catch { ok(ExternalStore.plain(error) == .removed, "清单里没有的，说的也是文件夹", error) }

        // ── 换了人、移除 ──
        store.signedIn("u2")
        ok(store.servers.isEmpty && store.secret(id).bookmark == nil, "别人的账户里没有")
        store.signedIn("u1")
        ok(await T.wait(5) { has("Dune") && store.server(id)?.name == "我的硬盘" }, "自己再登录又回来")
        store.refresh(id); store.remove(id)
        await T.rest(0.5)
        ok(store.servers.isEmpty && !has("Dune") && store.catalogs[id] == nil && store.secret(id).bookmark == nil, "收着的时候移除：什么都不剩", model.videos.map(\.name))
        ok(fm.fileExists(atPath: moved.appendingPathComponent("Dune (2021).mkv").path), "文件一个没动")
        ExternalPlayback.shared.closed()
        ok(await T.wait(3) { gate.busy <= 1 }, "都从文件夹里出来了", gate.busy)
        _ = o; _ = r
    }
}
