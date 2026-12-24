// Plex：App 自己的 ExternalStore、ExternalPlayback 对着假的 plex.tv 和 Plex 服务器（tests/plex.mjs）走一遍
import Foundation
import FoundationNetworking

@MainActor enum PlexCheck {
    static func run(_ env: [String: String]) async {
        let ctl = env["PLEX"]!, store = ExternalStore.shared, model = AppModel(), size = Int64(env["SIZE"]!)!, a = "http://127.0.0.1:" + env["PORT_A"]!
        for d in UserDefaults.standard.dictionaryRepresentation().keys where d.hasPrefix("cuven") { UserDefaults.standard.removeObject(forKey: d) }
        PlexAccount.home = env["PLEX_TV"]!
        /// 改两边的样子；回来的是上次以后来过什么
        @discardableResult func set(_ q: String) async -> [String] {
            let (d, _) = try! await URLSession.shared.data(from: URL(string: "\(ctl)/?\(q)")!)
            return (try? JSONDecoder().decode([String].self, from: d)) ?? []
        }
        func code<X>(_ body: () async throws -> X) async -> String { do { _ = try await body(); return "-" } catch { return ExternalStore.plain(error).code } }
        func same<X: Equatable>(_ x: X, _ y: X, _ n: String) { T.ok(x == y, n, "得到 \(x)，应是 \(y)") }
        ExternalCloud.shared.send = { _, _, _, _ in (404, Data()) }
        store.attach(model, user: "u1")
        let device = ExternalStore.device

        // ── 登录 ──
        let plex = PlexAccount(device: device)
        guard let pin = try? await plex.pin() else { T.ok(false, "要一个登录编号"); exit(1) }
        let page = plex.page(pin)?.absoluteString ?? ""
        T.ok(page.hasPrefix("https://app.plex.tv/auth#?clientID=\(device.id)&code=\(pin.code)&") && page.contains("context%5Bdevice%5D%5Bproduct%5D=Cuven%20Max"), "登录页的地址", page)
        same(try? await plex.claimed(pin), nil, "还没登录")
        await set("claims=3")
        let account = (try? await plex.wait(pin, every: 0.05)) ?? ""
        same(account, "account-token", "登录好了")
        await set("expired=1")
        same(await code { try await plex.wait(pin, every: 0.05) }, "sign-in", "过期了")
        await set("expired=")
        let user = (try? await plex.user(account)) ?? ("", "")
        same(user.1, "我", "是谁")
        same(await code { try await plex.user("bad") }, "sign-in", "令牌不对")
        let servers = (try? await plex.servers(account)) ?? []
        same(servers.map(\.name), ["家里", "朋友的"], "能看的服务器：自己的在前，播放器不算")
        same(servers.first?.lines.map { "\(PlexServer.host($0.base)) \($0.name ?? "")" } ?? [], ["127.0.0.1 ", "203.0.113.9 ", "203.0.113.5 Plex Relay"], "线路：家里的、外网的、中转的")
        same([PlexServer.isHome("https://192-168-1-10.abc.plex.direct:32400"), PlexServer.isHome("https://203-0-113-9.abc.plex.direct:32400"), PlexServer.isHome("https://100-100-1-2.abc.plex.direct:32400")], [true, false, false], "在不在家")
        guard let mine = servers.first, let line = await PlexServer.reach(mine.lines, machine: "m1", patience: 2) else { T.ok(false, "连得上"); exit(1) }
        same(line.base, a, "用家里那条")
        same(await PlexServer.reach([ExternalLine(base: a)], machine: "别的", patience: 2)?.base, nil, "编号对不上的不用")
        same(await PlexServer.reach([ExternalLine(base: "http://127.0.0.1:" + env["DEAD"]!), line], machine: "m1", patience: 3, grace: 0.3)?.base, a, "前面那条不回话：等一小会儿就用后面的")
        same(await code { try await EmbyClient.identify("http://127.0.0.1:" + ctl.split(separator: ":").last!, kind: .plex, transport: ExternalHTTP(base: ctl, login: nil, trusted: nil), device: device) }, "not a server", "不是 Plex")

        // ── 收进来 ──
        await set("")
        store.add(plex: mine.draft(line, account: account, user: user, device: device))
        guard let id = store.servers.first?.id else { T.ok(false, "收进来"); exit(1) }
        func settled() async { _ = await T.wait(20) { store.status[id] != .syncing }; try? await Task.sleep(nanoseconds: 200_000_000) }
        await settled()
        same(store.status[id], .idle, "清单取好了")
        same(store.servers.map { [$0.name, $0.username, $0.host, "\($0.lines?.count ?? 0)", "\($0.policy?.downloads ?? true)"] }, [["家里", "我", "127.0.0.1", "3", "false"]], "名字、账户、线路、权限")
        let c = store.catalogs[id] ?? ExternalCatalog()
        same([c.movies.first?.title, c.shows.first?.title], ["片130", "丙剧"], "最新加入的在前")
        T.ok(c.movies.count <= 40 && !c.movies.contains { $0.title == "生日" }, "只取一小批，自己拍的不进片库", c.movies.count)
        same(c.movies.first?.tmdb, 5130, "TMDB 编号")
        let first = await set("")
        T.ok(first.count < 20 && first.allSatisfy { !$0.contains("limit=1000") }, "请求不多", first)
        let saved = String(data: (try? JSONEncoder().encode(c)) ?? Data(), encoding: .utf8) ?? ""
        T.ok(!saved.contains("token") && !(String(data: (try? JSONEncoder().encode(store.servers)) ?? Data(), encoding: .utf8) ?? "token").contains("token"), "存着的清单、名单里没有令牌")

        // ── 图 ──
        func picture(_ s: String?) async -> (String, String) {
            guard let u = s.flatMap({ URL(string: $0) }), let h = ExternalImageTrust.http(for: u), let (d, r) = try? await h.send(URLRequest(url: u), limit: 1 << 20) else { return ("没取到", "") }
            return (String(decoding: d, as: UTF8.self), r.url?.absoluteString ?? "")
        }
        let poster = await picture(c.movies.first?.images?.poster), back = await picture(c.movies.first?.images?.backdrop)
        T.ok(poster.0.hasPrefix("/library/metadata/1130/thumb/") && poster.0.hasSuffix(" 780x1170 jpg 1"), "海报：请服务器缩好", poster.0)
        T.ok(back.0.hasSuffix(" 1280x720 jpg 1"), "背景", back.0)
        T.ok(await picture(a + "/Items/1001/Images/Primary?maxWidth=780&quality=90").0.hasPrefix("/library/metadata/1001/thumb/"), "只记着有海报的那几条")
        T.ok(!poster.1.contains("token") && poster.1 == c.movies.first?.images?.poster, "回来的地址里没有令牌", poster.1)
        await set("nophoto=1")
        T.ok(await picture(c.movies.last?.images?.poster).0.hasPrefix("raw /library/metadata/"), "它缩不了：取原图")
        await set("nophoto=")

        // ── 翻库 ──
        let roots = (try? await store.libraries(id)) ?? []
        same(roots.map { "\($0.name) \($0.type ?? "")" }, ["电影 movies", "剧集 tvshows", "家庭录像 homevideos"], "有哪几个库：音乐不要")
        guard let s = store.server(id), let films = roots.first, let shows = roots.dropFirst().first else { exit(1) }
        func pages(_ r: ExternalRoot, _ sort: ExternalSort, _ f: ExternalFilter = ExternalFilter()) async -> [ExternalTitle] {
            var out: [ExternalTitle] = [], at: Int? = 0
            while let n = at, out.count < 500, let p = try? await store.media(s, { try await $0.page(in: r, sort: sort, filter: f, at: n) }) { out += p.titles; at = p.next }
            return out
        }
        await set("")
        let all = await pages(films, .added)
        same([all.count, Set(all.map(\.key)).count], [130, 130], "一页页翻到底，不重不漏")
        same(await set("").filter { $0.contains("/library/sections/1/all") }.count, 4, "一页 60 部：三页，再一页空的")
        same(await pages(films, .name).prefix(2).map(\.title), ["两段片", "片003"], "按名称")
        same(await pages(films, .runtime).first?.title, "两段片", "按片长：最长的在前")
        // 随机：每回不一样，照着筛的条件；不会随便挑的服务器，自己挑一个位置
        func lucky(_ r: ExternalRoot, _ f: ExternalFilter = ExternalFilter(), _ n: Int = 12) async -> [ExternalTitle] {
            var out: [ExternalTitle] = []
            for _ in 0..<n { if let t = try? await store.media(s, { try await $0.surprise(in: r, filter: f) }) { out.append(t) } }
            return out
        }
        var rare = ExternalFilter()
        rare.years = [2003]
        for no in ["", "1"] {
            await set("norandom=\(no)")
            let one = await lucky(films), some = await lucky(films, rare), any = await lucky(ExternalRoot(id: "", name: ""), ExternalFilter(), 40)
            T.ok(one.count == 12 && Set(one.map(\.key)).count > 1, "随机一部，每回不一样 \(no)", one.map(\.title))
            same([some.count, some.filter { $0.year != 2003 }.count], [12, 0], "照着筛的条件 \(no)")
            T.ok(any.count == 40 && any.contains(where: \.isMovie) && any.contains { !$0.isMovie } && !any.contains(where: \.isClip), "整台里挑：电影、剧都有，不会是自己拍的 \(no)", any.map(\.title))
        }
        await set("norandom=")
        var f = ExternalFilter()
        f.unplayed = true
        same(await pages(films, .added, f).count, 129, "没看过")
        f = ExternalFilter(); f.years = [2003, 2004]
        same(Set(await pages(films, .released, f).compactMap(\.year)), [2003, 2004], "按年份")
        f = ExternalFilter(); f.genres = ["科幻"]
        same(await pages(films, .rating, f).count, 65, "按类型")
        await set("longgenre=1")
        same((try? await store.media(s) { try await $0.genres(in: films) })?.sorted(), ["剧情", "科幻"], "有哪几种类型")
        await set("longgenre=")
        f = ExternalFilter(); f.genres = ["没有的"]
        same(await pages(films, .added, f).count, 0, "没有这种类型：空的，不是全部")
        f = ExternalFilter(); f.uhd = true
        same(await pages(films, .added, f).count, 130, "4K")
        f = ExternalFilter(); f.unplayed = true
        same(await pages(shows, .added, f).map(\.title), ["丙剧", "乙剧"], "剧：没看完的")
        // 两种一起问的（年份页）：电影列完接着列剧
        var mixed: [ExternalTitle] = [], at: Int? = 0
        while let n = at, let p = try? await store.media(s, { try await $0.page(in: nil, years: [2022], genres: [], movies: true, shows: true, at: n, limit: 4) }) { mixed += p.titles; at = p.next }
        same([mixed.count, Set(mixed.map(\.slot)).count, mixed.filter { !$0.isMovie }.count], [7, 7, 2], "某一年的电影和剧，翻页不重不漏")
        same(await pages(roots[2], .added).map { "\($0.title) \($0.isClip)" }, ["生日 true"], "家庭视频")

        // ── 搜索、点开 ──
        same(((try? await store.search(TitleText.Query("片05"), on: s)) ?? []).count, 10, "搜索")
        let alpha = (try? await store.search(TitleText.Query("Alpha"), on: s)) ?? []
        same(alpha.map { "\($0.title) \($0.tmdb ?? 0)" }, ["甲片 5001"], "按原名搜；搜来的不带编号，补上")
        same(((try? await store.search(TitleText.Query("没有的片"), on: s)) ?? [.movie(c.movies[0])]).count, 0, "搜不到")
        same((try? await store.matching([ExternalWanted(isMovie: true, tmdb: 5001, names: ["甲片"])], on: s, full: true))?.first?.movie?.files.count, 2, "别处点开同一部：按名字找、核编号")
        let path = ExternalPath.file(id, "1001")
        await store.open(film: path)
        guard let film = store.catalogs[id]?.movie("1001") else { T.ok(false, "点开"); exit(1) }
        same(film.files.map(\.key), ["1001", "1001~100101"], "两个版本")
        T.ok(film.files[0].name.contains("DV") && film.files[0].name.contains("Atmos") && film.files[0].size == size, "规格写进文件名", film.files[0])
        same([film.director, film.people?.first?.name, film.people?.first?.role, film.overview], ["导演乙", "演员甲", "主角", "片001的简介"], "演员、导演、简介")
        same([film.trailers, film.extras], [1, 1], "预告片、花絮：网上的不算")
        T.ok(await picture(film.images?.logo).0.contains("/clearLogo/"), "字标")
        T.ok(await picture(film.images?.logo).0.hasSuffix("500x250 png 0"), "字标是透明的 PNG")
        T.ok(await picture(film.people?.first?.image).0.hasPrefix("/people/1.jpg "), "演员的头像在网上：请服务器取")
        same((try? await store.media(s) { try await $0.extras(of: "1001", trailers: true) })?.map(\.key), ["4001"], "预告片")
        same((try? await store.media(s) { try await $0.similar(to: "1001", movie: true) })?.count, 12, "同类的几部")
        same((try? await store.media(s) { try await $0.works(of: "501") })?.map(\.title), ["甲片", "乙剧"], "演员的作品")
        same((try? await store.media(s) { try await $0.artist("501") })??.name, "演员甲", "演员")
        same((try? await store.media(s) { try await $0.titles(["1004"]) })?.first?.tmdb, 777, "老的刮削器写的编号")
        same((try? await store.media(s) { try await $0.titles(["999999"]) })?.count, 0, "没有了的")
        await store.look(for: ExternalWanted(isMovie: false, tmdb: 8801, names: ["乙剧"], year: 2022))
        let show = ExternalPath.show(id, "2001")
        let seasons = (try? await store.seasons(opening: show, ExternalWanted(isMovie: false, tmdb: 8801, names: ["乙剧"], year: 2022))) ?? []
        same(seasons.map(\.path), [0, 1, 2].map { ExternalPath.season(id, "2001", $0) }, "有哪几季")
        let one = ExternalPath.season(id, "2001", 1)
        let eps = (try? await store.episodeFiles(one)) ?? []
        same(eps.map(\.ep), [1, 2, 3], "一季的集")
        same(eps.map { $0.size ?? 0 }, [size, size, size], "一集多大")
        let info = await store.episodeInfo(one)
        same([info[1]?.name, info[1]?.overview], ["集1", "这一集"], "集名、简介")
        T.ok(await picture(info[1]?.still).0.hasSuffix(" 780x438 jpg 1"), "剧照按横的要")

        // ── 放 ──
        await set("")
        guard let o = try? await store.open(path, name: "x.mkv") else { T.ok(false, "取流"); exit(1) }
        let asked = await set("")
        T.ok(asked.last?.contains("/decision?") == true && asked.last?.contains("location=lan") == true && asked.last?.contains("mediaIndex=0") == true, "先问让不让放", asked)
        same(o.stream.url?.path, "/library/parts/1001000/1760000000/file.mkv", "原文件")
        same([o.stream.headers["X-Plex-Token"], o.stream.headers["X-Emby-Token"]], ["server-token-1", nil], "令牌在请求头里")
        same(o.stream.chapters.map { "\($0.kind.rawValue) \(Int($0.start))" }, ["chapter 0", "introStart 5", "introEnd 15", "adStart 20", "adEnd 28", "chapter 30", "credits 50"], "片头、广告、片尾、章节；还有彩蛋的那段片尾不算")
        let marks = ExternalMarks(o.stream.chapters, duration: 60)
        same([marks.prompt(at: 6), marks.prompt(at: 21), marks.prompt(at: 41), marks.prompt(at: 51)], [.intro(15), .ad(28), nil, .credits], "什么时候出哪个按钮")
        same(o.stream.subtitles.map { "\($0.ext) \($0.lang ?? "") \($0.isEmbedded)" }, ["srt zh-Hans false"], "旁边的字幕；片子里带的从文件里读")
        if let sub = o.stream.subtitles.first?.url {
            var r = URLRequest(url: sub)
            for (k, v) in o.stream.access { r.setValue(v, forHTTPHeaderField: k) }
            same(((try? await o.http.send(r, limit: 1 << 20))?.0).map { String(decoding: $0, as: UTF8.self).contains("你好") }, true, "取字幕")
        }
        func read(_ o: ExternalStore.Opened) async -> String {
            await code {
                let r = try await ExternalFileReader.open(http: o.http, url: o.stream.url!, headers: o.stream.headers)
                let tail = try await r.read((r.size - 1000)..<r.size)
                guard r.size == size, tail.count == 1000 else { throw ExternalError.badResponse }
                _ = try await RemuxIndex.build(from: r)
            }
        }
        same(await read(o), "-", "整份读得到、索引建得起来")
        await set("forget=1&x=")
        same(await read(o), "-", "停了很久、服务器忘了问过：再问一次接着放")
        T.ok(await set("").contains { $0.contains("/decision?") }, "真的又问了一次")
        await set("busy=1")
        same(await read(o), "stream limit", "带宽不够")
        await set("busy=&away=1&x=")
        same(await read(o), "playback refused", "在家里还不让放：主人不许")
        same(await set("").filter { $0.contains("/library/parts/") }.count, 1, "不反复试")
        // 第二个版本
        same((try? await store.open(path + "~100101", name: "x.mkv"))?.stream.url?.path, "/library/parts/1001010/1760000000/file.mkv", "第二个版本")
        await set("away=")

        // ── 不在家，没有订阅 ──
        let out = ExternalHTTP(server: { var x = s; x.base = a.replacingOccurrences(of: "127.0.0.1", with: "0.0.0.0"); return x }(), secret: store.secret(id))
        var far = EmbyClient(kind: .plex, base: a.replacingOccurrences(of: "127.0.0.1", with: "0.0.0.0"), transport: out, device: device, userId: "u7", token: "server-token-1")
        far.policy = s.policy
        await set("away=1&x=")
        if let st = try? await far.stream(film.files[0]) {
            same(await code { try await ExternalFileReader.open(http: out, url: st.url!, headers: st.headers) }, "remote playback refused", "不在家、没有订阅")
            let asks = await set("")
            T.ok(asks.contains { $0.contains("location=wan") } && asks.filter { $0.contains("/library/parts/") }.count == 1, "只试一次", asks)
        } else { T.ok(false, "元数据照给") }
        T.ok(ExternalError.away.isFinal && !ExternalError.away.playbackMessage.isEmpty, "直接说，不自动重连")
        await set("away=")

        // ── 网速撑不住：请它压小一点 ──
        let whole = try? await store.open(path, name: "x.mkv")
        T.ok(((try? await whole?.stream.convert?.eased(4_000_000)) ?? nil)?.query?.contains("maxVideoBitrate=3600&") == true, "一共 4 兆：画面最多 3600 千比特")
        T.ok(((try? await whole?.stream.convert?.url()) ?? nil)?.query?.contains("maxVideoBitrate") == false, "平常转的不限")

        // ── 请它转码 ──
        await set("nodirect=1")
        let conv = try? await store.open(path, name: "x.mkv")
        T.ok(conv?.stream.url == nil && conv?.stream.transcode?.path == "/video/:/transcode/universal/start.m3u8" && conv?.stream.sounds.isEmpty == true, "不给原文件、肯转的：转码的地址", conv?.stream.transcode as Any)
        if let u = conv?.stream.transcode {
            var r = URLRequest(url: u)
            for (k, v) in conv!.stream.access { r.setValue(v, forHTTPHeaderField: k) }
            same((try? await conv!.http.send(r, limit: 1 << 20))?.1.statusCode, 200, "和问的时候一样的参数，取得到")
        }
        await set("notranscode=1")
        same(await code { try await store.open(path, name: "x.mkv") }, "no stream", "也不肯转")
        await set("nodirect=&notranscode=")

        // ── 分成两个文件的 ──
        let two = ExternalPath.file(id, "1002")
        await store.open(film: two)
        same(store.catalogs[id]?.movie("1002")?.parts, 2, "两段")
        let parts = await store.parts(of: two)
        same(parts?.parts.map { "\(ExternalPath.split($0.path)?.rest ?? "") \(Int($0.length))" }, ["1002 60", "1002.1 60"], "各多长")
        if let p2 = parts?.parts.last?.path, let o2 = try? await store.open(p2, name: "x.mkv") {
            same(o2.stream.url?.path, "/library/parts/1002001/1760000000/file.mkv", "第二段的文件")
            await set("")
            same(await o2.client?.report(.progress, stream: o2.stream, position: 20, paused: false), nil, "报第二段")
            T.ok(await set("").contains { $0.contains("ratingKey=1002&") && $0.contains("time=80000&duration=120000") }, "位置按整部算")
        } else { T.ok(false, "第二段") }

        // ── 报进度、主人停掉 ──
        let play = ExternalPlayback.shared
        var ended: (String, ExternalError)?
        play.onEnded = { ended = ($0, $1) }
        _ = try? await play.open(path, name: "x.mkv")          // 这里没有本机代理：到拼地址那一步才停，那一份已经开好了
        await set("")
        play.progress(path, position: 0.4, paused: false, length: 60)
        play.progress(path, position: 12, paused: true, length: 60)
        play.progress(path, position: 13, paused: false, length: 60)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let lines = await set("").filter { $0.contains("/:/timeline") }
        same(lines.map { l in ["playing", "paused", "stopped"].first { l.contains("state=\($0)") } ?? "?" }, ["playing", "paused", "playing"], "开始、暂停、接着放")
        T.ok(lines.first?.contains("time=") == false && lines.dropFirst().first?.contains("time=12000&duration=60000&X-Plex-Session-Identifier=") == true, "刚打开的不写位置", lines)
        play.finished(path, position: 20)
        try? await Task.sleep(nanoseconds: 500_000_000)
        T.ok(await set("").last { $0.contains("timeline") }?.contains("state=stopped&time=20000") == true, "停了")
        if let again = play.opened(path) { same(await read(again), "-", "说了停又拖回去看的，还是这一份：再问一次就给") } else { T.ok(false, "放完了那一份还在") }
        await set("ended=%E4%BB%8A%E6%99%9A%E5%88%B0%E8%BF%99%E5%84%BF")
        play.progress(path, position: 5, paused: false, length: 60)
        try? await Task.sleep(nanoseconds: 700_000_000)
        same([ended?.0, ended?.1.playbackMessage], [path, "今晚到这儿"], "主人停掉了：停下来，说他写的那句话")
        await set("ended=")
        play.closed()
        try? await Task.sleep(nanoseconds: 400_000_000)
        T.ok(play.opened(path) == nil, "主人停掉的那一份不留着")
        // 关了两分钟内再点开，接着用刚才那一份；这会儿里换了网络的重开
        func turn(_ k: NetworkPath.Kind) { store.networkChanged(NetworkPath(online: true, kind: k, expensive: false, constrained: false)) }
        turn(.wifi)
        _ = try? await play.open(path, name: "x.mkv")
        play.progress(path, position: 5, paused: false, length: 60)
        play.closed()
        let once = play.opened(path)?.stream.playSession
        _ = try? await play.open(path, name: "x.mkv")
        T.ok(once != nil && play.opened(path)?.stream.playSession == once, "关了马上又点开：不从头打开", once as Any)
        if let o = play.opened(path) { same(await read(o), "-", "也读得到") }
        turn(.cellular)
        _ = try? await play.open(path, name: "x.mkv")
        T.ok(play.opened(path) != nil && play.opened(path)?.stream.playSession != once, "换了网络：不用原来那条线路上的")
        play.progress(path, position: 5, paused: false, length: 60)
        let held = play.opened(path)?.stream.playSession
        turn(.wifi)
        _ = try? await play.open(path, name: "x.mkv")
        same(play.opened(path)?.stream.playSession, held, "正在放的不为这个重开")
        T.ok(play.hasMoved(path), "断了重新接的时候知道换过网络")
        play.closed()
        // 网速撑不住，请它压小，它不肯：问一回就算了，往后打开不再问；肯的下一回一打开就问
        func opens() async -> Int { await set(""); _ = try? await play.open(path, name: "x.mkv", fresh: true); return await set("").filter { $0.contains("maxVideoBitrate") }.count }
        same(await opens(), 0, "没说过网慢：照原来的开")
        let need = play.need(path) ?? 0, step = ExternalEase.cap(need: need, pace: need * 0.5)
        await set("notranscode=1")
        let refused = await play.ease(path, pace: need * 0.5), later = await opens()
        same([step != nil, refused], [true, false], "不肯压")
        same(later, 0, "不肯的，再打开不再问")
        await set("notranscode=")
        let agreed = await play.ease(path, pace: need * 0.5), taken = await opens(), anew = await opens()
        same([agreed, taken == 0, anew == 1], [true, true, true], "肯压：重新打开拿的就是说好的那一份；再开还是压过的")
        same(play.isEased(path), true, "是压过的")
        play.uneased(path, late: true)
        same([await play.ease(path, pace: need * 0.5), await opens() == 0], [false, true], "它转不过来的：这回不再请它压")
        play.closed()
        play.forget()
        store.trips.reset()
        try? await Task.sleep(nanoseconds: 400_000_000)

        // ── 看过的，和 Plex 互通 ──
        await store.pullState(s)
        var e = model.playback.entries[path]
        T.ok(e.map { abs($0.position - 5) < 1.5 && $0.duration == 60 } == true, "继续观看里有它", e as Any)
        let next = model.playback.entries[ExternalPath.file(id, "2112")]
        same([next?.queued, next?.episode == 2], [true, true], "看完第 1 集：下一集排着")
        store.mark(path, watched: true)
        try? await Task.sleep(nanoseconds: 900_000_000)
        T.ok(await set("").contains { $0.hasPrefix("PUT /:/scrobble?identifier=com.plexapp.plugins.library&key=1001") }, "标为已看")
        await set("old=1")
        store.mark(path, watched: false)
        try? await Task.sleep(nanoseconds: 900_000_000)
        T.ok(await set("old=").contains { $0.hasPrefix("GET /:/unscrobble?") }, "标为未看；老的服务器只认 GET")
        // 没网时看的：补上；写明是补的、什么时候看的
        store.owe(path, item: "1001", position: 33, length: 60, began: Date(timeIntervalSinceNow: -40))
        await store.pullState(s)
        T.ok(await set("").contains { $0.contains("/:/timeline?ratingKey=1001") && $0.contains("time=33000&offline=1&duration=60000&updated=") }, "没网时看的补上")
        await store.pullState(s)
        e = model.playback.entries[path]
        T.ok(e.map { abs($0.position - 33) < 1 } == true, "补上以后两边一样", e as Any)
        if let e { store.hideWatching([e]) }
        try? await Task.sleep(nanoseconds: 700_000_000)
        T.ok(await set("").contains("PUT /actions/removeFromContinueWatching?ratingKey=1001"), "从继续观看移除")
        same(store.canMark(path) && s.kind.hasFavorites == false, true, "能标看过；没有收藏")

        // ── 不进 Cuven Max Cloud、不能分享、不能下载 ──
        var sent: [String] = []
        ExternalCloud.shared.send = { _, m, p, _ in sent.append("\(m) \(p)"); return (404, Data()) }
        ExternalCloud.shared.begin("u1", model)
        await ExternalCloud.shared.agree()
        ExternalCloud.shared.serversChanged()
        try? await Task.sleep(nanoseconds: 2_600_000_000)
        T.ok(!sent.contains { $0.contains(id) } && !ExternalCloud.shared.holds(id), "不交给云端", sent)
        T.ok(ExternalCloud.shared.upload().map { !String(decoding: $0, as: UTF8.self).contains(id) } ?? true, "看过的也不存进云端")
        same([ExternalShare.shared.shares(path, series: nil), store.mayDownload(path)], [false, false], "不能分享、不能下载")

        // ── 令牌换了、共享停了 ──
        await set("token=server-token-9&x=")
        same(await code { try await store.libraries(id) }, "-", "服务器的令牌不认了：拿账户的再要一个")
        same(await set("").filter { $0.hasPrefix("tv ") }, ["tv GET /api/v2/resources"], "只去问一次")
        same(store.secret(id).token, "server-token-9", "换成新的存着")
        T.ok(await picture(c.movies.first?.images?.poster).0.hasPrefix("/library/"), "取图的也换了")
        same(await code { try await store.open(path, name: "x.mkv") }, "-", "照样放")

        // 服务器不认，账户给的又还是那一个：歇着，不每次都去问
        await set("sour=1&x=")
        same(await code { try await store.libraries(id) }, "sign-in denied", "账户给的还是那个令牌")
        same(await code { try await store.libraries(id) }, "sign-in denied", "歇着")
        same(await set("").filter { $0.hasPrefix("tv ") }.count, 1, "也只问一次")
        await set("sour=")
        store.add(store.server(id)!, secret: store.secret(id))
        await settled()
        same(await code { try await store.libraries(id) }, "-", "重新登录以后照常")

        // ── 正在启动 ──
        await set("starting=1&x=")
        let began = Date()
        same(await code { try await store.libraries(id) }, "http 503", "正在启动：不当成要重新登录")
        T.ok(Date().timeIntervalSince(began) < 15 && !store.needsHand(id), "没有等太久", Date().timeIntervalSince(began))
        await set("starting=")
        store.rerouted[id] = nil

        // ── 换了地址 ──
        await set("moved=1&closeA=1&x=")
        same(await code { try await store.libraries(id) }, "-", "原来的地址不通：问账户要现在的")
        same(store.server(id)?.base, "http://127.0.0.1:" + env["PORT_C"]!, "换过去了")
        T.ok(store.catalogs[id]?.movies.first?.images?.poster?.hasPrefix("http://127.0.0.1:" + env["PORT_C"]!) == true, "图的地址跟着换")

        await set("unshared=1&token=server-token-10&x=")
        same(await code { try await store.libraries(id) }, "sign-in denied", "主人停止了共享")
        same(await code { try await store.libraries(id) }, "sign-in denied", "再来")
        same(await set("").filter { $0.hasPrefix("tv ") }.count, 1, "不反复去问")

        // ── 移除：正问着的停下 ──
        await set("unshared=&token=server-token-9")
        let old = store.client(store.server(id)!), asking = Task { for _ in 0..<200 { _ = try await old.titles((1001...1100).map(String.init)) } }
        try? await Task.sleep(nanoseconds: 60_000_000)
        store.remove(id)
        T.ok(await code { try await asking.value } != "-", "正问着就移除了")
        try? await Task.sleep(nanoseconds: 500_000_000)
        T.ok(await set("").contains("tv DELETE /api/v2/users/signout"), "最后一台移除了：账户的令牌作废")
        T.ok(store.servers.isEmpty && ExternalVault.load("u1", id) == nil, "本机也不留")
        plex.close()
        print("plex: \(T.pass) passed, \(T.fail) failed")
        exit(T.fail == 0 ? 0 : 1)
    }
}
