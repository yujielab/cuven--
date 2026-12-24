// 追剧（Core/NewEpisodes、External/ExternalStore+Follow）：下一集到了说一声、排回「继续观看」。
// App 自己的 ExternalStore、AppModel 对着假的 Emby / Jellyfin 和假的片库服务（tests/follow.mjs）走一遍
import Foundation
import FoundationNetworking
import UserNotifications

@MainActor enum FollowCheck {
    static func run(_ env: [String: String]) async {
        let ctl = env["FOLLOW"]!, kind = ExternalKind(rawValue: env["KIND"] ?? "emby")!, store = ExternalStore.shared, model = AppModel(), play = model.playback
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, "\(kind) \(n)", "得到 \(x)，应是 \(y)") }
        /// 改两边的样子；回来的是上次以后问过什么
        @discardableResult func set(_ q: String = "") async -> [String] {
            let (d, _) = try! await URLSession.shared.data(from: URL(string: "\(ctl)/?\(q)")!)
            return (try? JSONDecoder().decode([String].self, from: d)) ?? []
        }
        func told() -> [String] { defer { UNUserNotificationCenter.sent = [] }; return UNUserNotificationCenter.sent.map(\.content.body) }
        func cards() -> [String] { model.continueWatching.map { "\($0.title) \(ExternalPath.tv($0.seriesPath ?? "")?.season ?? 0)-\($0.episode ?? 0)" } }
        func wanted(_ on: Bool) { UserDefaults.standard.set(on, forKey: NewTitles.key) }
        ExternalCloud.shared.send = { _, _, _, _ in (404, Data()) }
        wanted(true)
        store.attach(model, user: "u1")
        guard let found = try? await ExternalConnect.find(kind, address: env["SERVER"]!, device: ExternalStore.device),
              let draft = try? await store.signIn(found, username: "me", password: "p", editing: nil) else { T.ok(false, "连上"); exit(1) }
        store.add(draft.server, secret: draft.secret)
        let s = draft.server, k = ExternalLedgers.key("u1", s)
        T.ok(await T.wait(20) { ExternalLedgers.shared[k].pulled > 0 }, "拉过一轮")
        func pull() async { await store.pullState(s) }

        // ── 头一次只记下 ──
        same(cards(), ["乙 1-2", "丙 1-2"], "头一次：没看完的剧列出来，看到头的不列")
        same(told(), [], "头一次：不说")

        // ── 甲看到第 5 集，来了第 6 集 ──
        await set("add=甲,1,6")
        await pull()
        same(cards().first, "甲 1-6", "看到头的剧来了下一集：回到继续观看，排最前")
        let sent = UNUserNotificationCenter.sent.first
        same(told(), ["《甲》第 1 季第 6 集可以看了"], "说一声")
        same((sent?.content.userInfo[DeepLink.noticeKey] as? String).flatMap { URL(string: $0) }, DeepLink.series(path: ExternalPath.season(s.id, "甲", 1)), "点了打开这一季")
        await set()
        await pull()
        same(told(), [], "说过的不再说")
        same(await set().filter { !$0.hasPrefix("GET /Users/u/Items/Resume") && !$0.hasPrefix("GET /Shows/NextUp") }, [], "没有新的：不多问")
        await set("add=甲,1,7")
        await pull()
        same(told(), [], "还没看第 6 集，又来了第 7 集：不说")
        await set("watch=甲,1,6")
        await pull()
        same([told(), [cards().first ?? ""]], [[], ["甲 1-7"]], "看完第 6 集接第 7 集：早就有的，不说")
        await set("watch=甲,1,7&add=甲,2,1&add=甲,2,2")
        await pull()
        same([told(), [cards().first ?? ""]], [["《甲》第 2 季第 1 集可以看了"], ["甲 2-1"]], "一季看完来了下一季：一次来了两集只说头一集")

        // ── 不该说的 ──
        await set("add=丁,1,4,20")
        await pull()
        same([told(), [cards().contains("丁 1-4") ? "列" : "不列"]], [[], ["列"]], "三个星期前就进了库的：不说，照样列")
        await set("swap=丁,1,4")
        await pull()
        same([told(), [cards().contains("丁 1-4") ? "列" : "不列"]], [[], ["列"]], "排着的那一集换了更好的版本（编号、进库时间都新了）：不说")
        await set("add=戊,1,3")
        await pull()
        same(told(), [], "三个多月没看的剧：不说")
        wanted(false)
        await set("watch=丙,1,2&add=丙,1,3")
        await pull()
        wanted(true)
        await pull()
        same([told(), [cards().contains("丙 1-3") ? "列" : "不列"]], [[], ["列"]], "开关关着：只记不说，再打开也不补")

        // ── 上一集是在这台设备上看完的：本机记的是停下的时间，比服务器记的开始的时间晚 ──
        await set("watch=乙,1,2&watch=乙,1,3")
        await pull()
        let sp = ExternalPath.season(s.id, "乙", 1)
        play.watched(WatchEntry(path: ExternalPath.file(s.id, "乙-1-3"), name: "", title: "乙", subtitle: "第 3 集", artwork: nil, position: 2700, duration: 2700, updated: Date().addingTimeInterval(1), seriesPath: sp, episode: 3), next: nil)
        T.ok(!cards().contains { $0.hasPrefix("乙") }, "\(kind) 乙看到头了", cards())
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        await set("add=乙,1,4")
        await pull()
        same([told(), [cards().first ?? ""]], [["《乙》第 1 季第 4 集可以看了"], ["乙 1-4"]], "在这台设备上看完的：下一集照样回到继续观看")

        // ── 问不成的那一轮不算：下次接着说 ──
        await set("watch=乙,1,4&add=乙,1,5&fail=lately")
        await pull()
        same(told(), [], "没问成：先不说")
        await set("fail=")
        await pull()
        same(told(), ["《乙》第 1 季第 5 集可以看了"], "下一轮补上")

        // 四十天没看的，不在最近看完的那些里：单独问一句。没问成的下次再问
        await set("add=己,1,3&fail=show")
        await pull()
        same([told(), [cards().contains("己 1-3") ? "列" : "不列"]], [[], ["列"]], "单独问的那句没问成：先不说，照样列")
        await set("fail=")
        await pull()
        same(told(), ["《己》第 1 季第 3 集可以看了"], "很久没看的那部")

        // ── 后台：六小时一次，一个请求 ──
        await set("watch=甲,2,1&watch=甲,2,2&watch=己,1,3")
        await pull()
        // 己以前看到过更后面的：在后台、打开以后都不说
        play.absorb([WatchEntry(path: ExternalPath.file(s.id, "x"), name: "", title: "己", subtitle: nil, artwork: nil, position: 2700, duration: 2700, updated: Date(timeIntervalSinceNow: -80 * 86_400), seriesPath: ExternalPath.season(s.id, "己", 1), episode: 9)], dropping: [])
        await set("add=甲,2,3&add=己,1,4")
        await store.peek()
        same([told(), await set()], [[], []], "刚拉过：后台不问")
        ExternalLedgers.shared[k].pulled = Date().timeIntervalSince1970 - 7 * 3600
        await store.peek()
        same(told(), ["《甲》第 2 季第 3 集可以看了"], "后台看到了：说一声")
        same(await set().count, 1, "一个请求")
        await store.peek()
        same([told(), await set()], [[], []], "六小时里不再问")
        await pull()
        same([told(), [cards().first ?? ""]], [[], ["甲 2-3"]], "打开 App：排进继续观看，不再说一遍；以前看到过更后面的也不说")

        await library(model, set: set, told: told, same: same)

        // ── 正拉着的时候移除了这台 ──
        await set("watch=甲,2,3&add=甲,2,4&slow=1")
        let job = Task { await pull() }
        try? await Task.sleep(nanoseconds: 300_000_000)
        store.remove(s.id)
        await job.value
        T.ok(await T.wait(5) { cards().allSatisfy { $0.hasPrefix("片库") } }, "\(kind) 半路移除了：不列", cards())
        same(told(), [], "半路移除了：不说")
        print("follow \(kind.rawValue):", T.pass, "passed,", T.fail, "failed")
        exit(T.fail == 0 ? 0 : 1)
    }

    /// 片库的：剧集表里集数多了才去取那一季
    private static func library(_ model: AppModel, set: (String) async -> [String], told: () -> [String], same: ([String], [String], String) -> Void) async {
        let play = model.playback, one = "/ram2/片库剧.S01", two = "/ram2/片库剧.S02"
        func refresh() async { await model.refreshSeries(); try? await Task.sleep(nanoseconds: 400_000_000) }
        func front() -> [String] { model.continueWatching.prefix(1).map { "\($0.seriesPath ?? "") \($0.episode ?? 0)" } }
        func finish(_ sp: String, _ n: Int, _ ago: Double, at: Double = 2700) {
            play.watched(WatchEntry(path: "\(sp)/E\(n).mkv", name: "", title: "片库剧", subtitle: "第 \(n) 集", artwork: nil, position: at, duration: 2700, updated: Date().addingTimeInterval(-ago), seriesPath: sp, episode: n), next: nil)
        }
        _ = await set("own=1,5&own=9,5")
        finish(one, 5, 86_400)
        finish("/ram2/片库剧.S09", 2, 86_400)          // 另一部，后面几集早就有
        await refresh()
        same(told(), [], "片库：头一次只记下")
        _ = await set("own=1,6&fail=episodes")
        await refresh()
        same(told(), [], "片库：分集没取到，先不说")
        let asked = await set("fail=")
        same(asked.filter { $0.contains("/api/tv/episodes") }.map { $0.contains("S01") ? "S01" : "别的" }, ["S01"], "片库：只取多了集的那一季")
        await refresh()
        same(told(), ["《片库剧》第 1 季第 6 集可以看了"], "片库：多了一集")
        same(front(), ["\(one) 6"], "片库：排最前")
        await refresh()
        same(told(), [], "片库：不说第二遍")
        finish(one, 6, 60)
        _ = await set("own=2,3")
        await refresh()
        same(told(), [], "片库：新的一季由「新片上架」说")
        same(front(), ["\(two) 1"], "片库：下一季第 1 集排进来")
        play.applyCloud(play.cloudDoc())
        same(front(), ["\(two) 1"], "片库：云同步走一圈还在")
        // 系统在后台把 App 重新启动起来（没有 AppModel）：照存着的进度说；打开以后排进来，不再说一遍。
        // 看到片尾字幕就关掉的（92%）：卡上写着「已看」，照样算看到头
        finish(two, 3, 30, at: 2484)
        try? await Task.sleep(nanoseconds: 900_000_000)
        _ = await set("own=2,4")
        await NewEpisodes.shared.library((try? await APIClient.shared.tvList()) ?? [], nil)
        same(told(), ["《片库剧》第 2 季第 4 集可以看了"], "片库：后台也说")
        same(front().filter { $0.hasSuffix(" 4") }, [], "片库：后台不动进度")
        await refresh()
        same(told(), [], "片库：打开以后不再说")
        same(front(), ["\(two) 4"], "片库：打开以后排进来")
    }
}
