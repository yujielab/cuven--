// 分享：自己服务器上的影片分享到 Cuven Max Cloud；朋友分享来的收进片库、在有效期里放；票到时候了换一张。
// App 自己的 ExternalShare、ExternalGift、ExternalLoan、ExternalShelf 原样编进来跑，用户的服务器和 Cuven 云端是假的：
// 云端照 watch/worker.js 的「分享」（/v1/shares、/v1/share、/v1/share/film），规矩改了这里跟着改
import { shelfKit } from './external.mjs';

export default ({ read, code, cut, ok, swift }) => {
  const gift = code('Cuven/External/ExternalGift.swift'), share = code('Cuven/External/ExternalShare.swift'), xs = code('Cuven/External/ExternalStore.swift');
  const lend = code('Cuven/External/EmbyClient+Share.swift'), md = code('Cuven/Core/Models.swift'), pl = code('Cuven/Core/Player.swift');
  const plain = s => s.replace(/@ObservationIgnored |@Observable\n?|nonisolated /g, '').replace(/^import .*$/gm, '').replace(/(file)?private(\(set\))? /g, '').replace(/static let shared/g, 'static var shared');
  /** 一个扩展里面的那些，去掉头尾 */
  const inside = (src, mark) => { const s = cut(src, mark); return plain(s.slice(s.indexOf('{') + 1, s.lastIndexOf('}'))); };
  const drop = (src, mark) => src.replace(cut(src, mark), '');

  // ── 接在哪几处 ──
  ok(/ExternalShare\.shared\.close\(\)/.test(cut(xs, 'private func close()')) && /ExternalGifts\.shared\.signedOut\(\)/.test(cut(xs, 'func signedOut()')), '退出登录：收到过的、分享出去的都忘掉');
  const open = cut(xs, 'private func open(_ uid: String)');
  ok(open.indexOf('ExternalGifts.shared.begin(uid)') > open.indexOf('close()') && open.indexOf('ExternalGifts.shared.begin(uid)') < open.indexOf('guard hasAny'), '换了人：先忘掉上一个的，再读这个人的；一台服务器都没加的也有朋友分享的');
  const remove = cut(xs, 'func remove(_ id: String)');
  ok(remove.indexOf('ExternalShare.shared.forget(id)') > 0 && remove.indexOf('ExternalShare.shared.forget(id)') < remove.indexOf('servers.remove('), '移除服务器：交给云端的那个登录也登出');
  const add = cut(xs, 'func add(_ server: ExternalServer');
  ok(add.indexOf('ExternalShare.shared.signedInAgain(s.id)') > add.indexOf('servers.append(s)') && add.indexOf('ExternalShare.shared.signedInAgain(s.id)') > add.indexOf('ExternalVault.save(secret'), '人重新登录了一台：存好了再告诉分享那边');
  ok(/ExternalShare\.shared\.withdrawn\(\)/.test(cut(code('Cuven/External/ExternalCloud.swift'), 'func stopped()') || code('Cuven/External/ExternalCloud.swift')), '关掉云端：分享跟着没有');
  ok(!/Perf\.log\([^\n]*\\\((?!e\.code)/.test(share + gift), '诊断里只写错误码');
  ok(/private enum CodingKeys: String, CodingKey \{ case id, server, kind, by, film, items, days, expires, at, own \}/.test(gift), '存在本机的那一份：没有钥匙');

  // 等的时间缩短；上面那几样里用到的 AppModel 换成并片库的那个
  const fast = s => s.replace('within: 8)', 'within: 0.15)').replace('nanoseconds: 2_000_000_000', 'nanoseconds: 3_000_000').replace(/\bAppModel\b/g, 'Films');
  const { model, types } = shelfKit({ code, cut });
  const store = ['private var hasAny: Bool {', 'private var given: ', 'func catalog(_ id: String)', 'func shelve() async', 'private func find(_ seriesPath', 'private func episodes(_ seriesPath',
    'func episodeFiles(_ seriesPath', 'private func webdavFile(', 'func hasOriginal(', 'static func plain(_ e: Error)', 'static func first<T: Sendable>(', 'struct Opened {', 'func listed(_ id: String', 'static func guess('].map(m => plain(cut(xs, m)))
    .concat(['func mayDownload(', 'func isSplit('].map(m => cut(code('Cuven/External/ExternalMore.swift'), m)), cut(code('Cuven/External/ExternalParts.swift'), 'func season(after path'),
      cut(code('Cuven/External/ExternalBrowse.swift'), 'func open(show path'), cut(code('Cuven/External/ExternalStore+Lines.swift'), 'static func isLineDown(')).join('\n');

  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalShelf.swift', 'Cuven/External/ExternalLoan.swift', 'Cuven/External/ExternalKept.swift', 'Cuven/External/ExternalNaming.swift',
    'Cuven/Core/TitleText.swift'], `
    let secretWords = ["nas.example.com", "backup.example.com", "192.168.", "hunter2", "alice", "tok-", "app-token"]
    func leak(_ s: String) -> [String] { secretWords.filter { s.contains($0) } }
    func said(_ f: () async throws -> Void) async -> String {
        do { try await f(); return "-" } catch let e as ExternalShare.Trouble { return e.text } catch let e as ExternalGifts.Trouble { return e.text } catch let e as ExternalError { return e.code } catch { return "\\(error)" }
    }
    let nasID = "aaaaaaaa"
    func nas() -> ExternalServer {
        var s = ExternalServer(id: nasID, kind: .emby, name: "家", base: "http://192.168.1.2:8096", username: "alice", userId: "u-1", serverId: "S1")
        s.lines = [.init(base: "http://192.168.1.2:8096"), .init(base: "https://nas.example.com"), .init(base: "https://backup.example.com")]
        return s
    }
    func films() -> ExternalCatalog {
        func f(_ k: String, _ n: String) -> ExternalFile { ExternalFile(key: k, name: n, size: 9_000, container: "mkv", item: String(k.prefix { $0 != "~" })) }
        return ExternalCatalog(movies: [
            ExternalMovie(key: "10", title: "沙丘", original: "Dune", year: 2021, tmdb: 438631, overview: "沙漠里的星球。", images: ExternalImages(poster: "https://nas.example.com/Items/10/Images/Primary"), files: [f("10", "沙丘.2160p.mkv"), f("10~b", "沙丘.1080p.mkv")]),
            ExternalMovie(key: "11", title: "降临", year: 2016, files: [f("11", "降临.mkv")]), ExternalMovie(key: "12", title: "家庭录像", files: [f("12", "a.mkv")], clip: true)],
            shows: [ExternalShow(key: "77", title: "某剧", year: 2020, tmdb: 555, seasons: [ExternalSeason(number: 1, count: 3, episodes: []), ExternalSeason(number: 2, count: 2, episodes: [])])])
    }
    func film(_ k: String, _ n: String, _ t: String) -> PlayRequest { PlayRequest(path: ExternalPath.file(nasID, k), name: n, title: t) }
    func episode(_ k: String, season: Int, _ n: Int?) -> PlayRequest { PlayRequest(path: ExternalPath.file(nasID, k), name: "某剧 \\(k).mkv", title: "某剧", seriesPath: ExternalPath.season(nasID, "77", season), episode: n) }

    // ── 分享出去 ──
    let ming = Phone("小明"); ming.use()
    ExternalStore.shared.servers = [nas()]; ExternalStore.shared.catalogs[nasID] = films(); ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token"), "u1", nasID)
    ming.sign("u1"); ExternalStore.shared.servers = [nas()]; ExternalStore.shared.catalogs[nasID] = films(); await ExternalStore.shared.shelve()
    Cloud.consent = ["u1"]
    func posts() -> [Cloud.Call] { Cloud.log.filter { $0.method == "POST" } }
    let s1 = film("10", "沙丘.2160p.mkv", "沙丘")
    ok(ExternalShare.shared.shares(s1.path, series: nil) && !ExternalShare.shared.shares(ExternalPath.file(nasID, "12"), series: nil) && !ExternalShare.shared.shares("ext:ffffffff/1", series: nil), "能分享的：自己服务器上的；自己拍的、没有那台服务器的不行")
    let one = try? await ExternalShare.shared.share(s1)
    same(posts().map { ($0.server["token"] as? String) == nil ? "不带" : "带着" }, ["不带", "带着"], "头一次：先不带登录问，说要才登录一次")
    same(Home.logins, 1, "只登录了一次"); same(Home.devices.first?.name, "Cuven Max Cloud", "服务器的设备列表里看得出是哪一个"); ok(Home.devices.first?.id != ExternalStore.device.id, "和 App 自己的登录分开")
    same(posts().last?.server["base"] as? String, "https://nas.example.com", "手机在家用着内网那条：交的是外网的")
    same([one?.days ?? -1, one?.people.count ?? -1], [5, 0], "默认 5 天"); ok(one?.key != nil && one?.isOver == false, "有链接")
    ok(posts().allSatisfy { $0.json["days"] == nil }, "没挑有效期：不写，照云端的默认")
    same(one?.film.path, "ext:aaaaaaaa/10", "影片的路径"); same(one?.film.tmdb, 438631, "编号"); same(one?.film.poster, nil, "自己服务器上的海报不发")
    same(ExternalShare.shared.sent?.map(\\.id), [one?.id ?? "?"], "「我分享的」里有了")
    ok(posts().allSatisfy { !$0.body.contains("hunter2") && !$0.body.contains("alice") && leak($0.outside).isEmpty }, "口令、用户名不交；地址、令牌只在 server 里")
    ok(posts().allSatisfy { Set($0.server.keys).isSubset(of: ["id", "kind", "base", "serverId", "userId", "token"]) }, "server 里只有这几样")
    let sentItem = (posts().last?.json["share"] as? [String: Any])?["items"] as? [[String: Any]]
    same(sentItem?.first?["file"] as? String, "/Videos/10/stream.mkv?static=true&MediaSourceId=s10", "影片的地址从 base 往后写，不带令牌")
    ok(ExternalVault.lent("u1", nasID)?.token == Home.alive(as: "Cuven Max Cloud").first, "交出去的那个登录自己也记着（钥匙串里），停的时候登出")

    Cloud.log = []
    let two = try? await ExternalShare.shared.share(film("11", "降临.mkv", "降临"), days: 0)
    same(posts().count, 1, "第二部：不再登录，一次就成"); same(Home.logins, 1, "还是那一个登录"); same(two?.days, 0, "挑了永久"); same(two?.expires, nil, "永久的没有到期"); same(posts().first?.json["days"] as? Int, 0, "days 带上了")
    let again = try? await ExternalShare.shared.share(film("10~b", "沙丘.1080p.mkv", "沙丘"), days: 7)
    same(again?.id, one?.id, "同一部再分享：还是那一份"); ok(again?.url != one?.url && Cloud.opens(one?.key) == one?.id && Cloud.opens(again?.key) == one?.id, "链接不一样，都能用"); same(again?.days, 7, "有效期取长的")
    same(ExternalShare.shared.sent?.count, 2, "名单里不重复"); same(ExternalShare.shared.sent?.first?.id, one?.id, "刚分享的排在前面")
    let shorter = try? await ExternalShare.shared.share(s1, days: 5); same(shorter?.days, 7, "再选短的：不缩短")

    // 云端刚清空过、没记着同意：告诉它一次再来
    Cloud.consent = []; Cloud.log = []; ExternalCloud.shared.retold = 0
    let told = try? await ExternalShare.shared.share(s1); ok(told != nil && ExternalCloud.shared.retold == 1, "consent_required：再告诉它一次，就成了")
    Cloud.consent = []; ExternalCloud.shared.deaf = true; Cloud.log = []; ExternalCloud.shared.retold = 0
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "暂时无法分享。请稍后再试。", "还是说没记着：说一声"); same(posts().count, 2, "不一直来"); ExternalCloud.shared.deaf = false; Cloud.consent = ["u1"]

    // 有效期、停止
    let id1 = one!.id
    same(await said { try await ExternalShare.shared.change(id1, days: 30) }, "-", "改成 30 天"); same(ExternalShare.shared.sent?.first { $0.id == id1 }?.days, 30, "名单里跟着变")
    ok(abs((ExternalShare.shared.sent?.first { $0.id == id1 }?.expires ?? 0) - Cloud.now - 30 * 86_400_000) < 60_000, "从现在算起")
    same(await said { try await ExternalShare.shared.change(id1, days: 0) }, "-", "改成永久"); same(ExternalShare.shared.sent?.first { $0.id == id1 }?.expires, nil, "没有到期")
    Cloud.down = true
    same(await said { try await ExternalShare.shared.stop(id1) }, "无法连接 Cuven Max Cloud。请检查网络连接后重试。", "没网：停不了要说"); same(await said { try await ExternalShare.shared.change(id1, days: 5) }, "无法连接 Cuven Max Cloud。请检查网络连接后重试。", "改不了也说")
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "无法连接 Cuven Max Cloud。请检查网络连接后重试。", "分享不了也说"); Cloud.down = false
    same(ExternalShare.shared.sent?.first { $0.id == id1 }?.days, 0, "没改成的不变")
    same(await said { try await ExternalShare.shared.stop(id1) }, "-", "停止分享"); same(ExternalShare.shared.sent?.map(\\.id), [two!.id], "名单里没有了"); same(Cloud.opens(one?.key), nil, "链接当场没用")
    same(await said { try await ExternalShare.shared.stop(id1) }, "-", "已经停了的再停：不报错")
    same(Home.alive(as: "Cuven Max Cloud").count, 1, "还有别的分享：登录留着"); try? await ExternalShare.shared.stop(two!.id); same(Home.alive(as: "Cuven Max Cloud").count, 0, "都停了：那个登录登出了")

    // 换线路、被拒
    func anew() { Cloud.log = []; Home.logins = 0; Home.outs = [] }
    anew(); Cloud.unreachable = ["https://nas.example.com"]
    let far = try? await ExternalShare.shared.share(s1)
    same(posts().map { "\\($0.server["base"] ?? "") \\($0.server["token"] == nil ? "不带" : "带着")" }, ["https://nas.example.com 不带", "https://nas.example.com 带着", "https://backup.example.com 不带", "https://backup.example.com 带着"], "这条线路云端连不上：换下一条")
    ok(far != nil && Home.alive(as: "Cuven Max Cloud").count == 1, "没收下的那个登录登出了，只留下用着的"); try? await ExternalShare.shared.stop(far!.id)
    anew(); Cloud.unreachable = []; Home.unreachable = ["https://nas.example.com"]
    let other = try? await ExternalShare.shared.share(s1); ok(other != nil && posts().last?.server["base"] as? String == "https://backup.example.com", "头一条手机也连不上、登录不了：换下一条"); try? await ExternalShare.shared.stop(other?.id ?? "")
    anew(); Home.unreachable = ["https://nas.example.com", "https://backup.example.com"]
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "无法连接服务器。请检查网络连接后重试。", "几条都连不上：照自己的服务器连不上说"); Home.unreachable = []
    anew(); Cloud.unreachable = ["https://nas.example.com", "https://backup.example.com"]
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "Cuven Max Cloud 无法连接此服务器，无法分享。", "都连不上：说清楚"); same(Home.alive(as: "Cuven Max Cloud").count, 0, "新登录的都登出")
    anew(); Cloud.unreachable = []; Cloud.refused = ["https://nas.example.com", "https://backup.example.com"]
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "服务器拒绝了 Cuven Max Cloud 的访问，无法分享。", "服务器拒绝了"); same([Home.logins, Home.outs.count], [2, 2], "登录过几次就登出几次"); same(ExternalVault.lent("u1", nasID)?.token.map { Home.tokens[$0] == nil }, true, "没收下的不当成交出去了")
    anew(); Cloud.refused = []; Cloud.fails = (409, "too_many")
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "分享的影片太多了。请先停止分享其中一部。", "太多了"); same(posts().count, 1, "换线路也没用的：不换"); Cloud.fails = nil
    ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token", stale: true), "u1", nasID); anew()
    ok(await said { _ = try await ExternalShare.shared.share(s1) } != "-" && Home.logins == 0, "存着的口令已经不对了：不再拿它去登录"); ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token"), "u1", nasID)
    ExternalVault.save(ExternalSecret(password: "旧的", token: "app-token"), "u1", nasID); anew()
    for _ in 0..<3 { same(await said { _ = try await ExternalShare.shared.share(s1) }, "无法登录服务器。请在「Cuven Smart Library」中重新登录。", "口令在服务器上改过了：说要重新登录") }
    await ExternalShare.shared.relogin(nasID); same(Home.logins, 1, "服务器不认的口令只试一次：反复错会把账户锁住"); ExternalShare.shared.relogged = [:]
    ming.reopen("u1"); ExternalStore.shared.servers = [nas()]; _ = await said { _ = try await ExternalShare.shared.share(s1) }; same(Home.logins, 1, "记在钥匙串里：重开 App 也不再试")
    ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token"), "u1", nasID); let fixed = try? await ExternalShare.shared.share(s1); ok(fixed != nil && Home.logins == 2, "改对了：马上能用"); try? await ExternalShare.shared.stop(fixed?.id ?? "")
    same(ExternalHTTP.open, 0, "另外登录用的连接都关了")
    // 用代码登录的服务器没有密码：云端那一次由手上这个登录批准；手上的也失效了就说重新登录，不拿空密码去试
    Home.tokens["code-token"] = "小明的 iPhone"; ExternalVault.save(ExternalSecret(password: nil, token: "code-token"), "u1", nasID); anew()
    let coded = try? await ExternalShare.shared.share(s1); ok(coded != nil && Home.logins == 1 && Home.devices.last?.name == "Cuven Max Cloud", "代码登录的也能分享"); try? await ExternalShare.shared.stop(coded?.id ?? "")
    Home.tokens["code-token"] = nil; anew()
    same(await said { _ = try await ExternalShare.shared.share(s1) }, "无法登录服务器。请在「Cuven Smart Library」中重新登录。", "手上的登录失效了"); same(Home.logins, 0, "没去试"); ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token"), "u1", nasID)

    // 剧集：这一季一起交，编的集号不交
    anew()
    let season = try? await ExternalShare.shared.share(episode("701", season: 1, 1))
    let handed = Cloud.shares.first { $0.id == season?.id }?.items ?? []
    same(season?.film.path, "ext:aaaaaaaa/tv/77/1", "分享的是这一季"); same(handed.map { $0["path"] as? String }, ["ext:aaaaaaaa/701", "ext:aaaaaaaa/702", "ext:aaaaaaaa/703"], "一季的都交了")
    same(handed.map { $0["ep"] as? Int }, [1, 2, nil], "没写集号的不写"); same(handed.map { $0["label"] as? String }, [nil, nil, "番外"], "写它叫什么"); same(handed.map { $0["last"] as? Int }, [nil, 3, nil], "一个文件两集的写到第几集"); same(handed.map { $0["title"] as? String }, ["第一章", "第二章", "番外"], "标题")

    // 我分享的、重新登录
    ExternalShare.shared.sent = nil; await ExternalShare.shared.refresh(); same(ExternalShare.shared.sent?.count, 1, "问得回来")
    anew(); Home.tokens = Home.tokens.filter { $0.value != "Cuven Max Cloud" }; Cloud.kill("u1", nasID)
    await ExternalShare.shared.refresh(); same(Home.logins, 0, "刚交过登录的这一小时里不来"); ExternalShare.shared.relogged = [:]
    await ExternalShare.shared.refresh()
    same(Home.logins, 1, "服务器不认那个登录了：重新登录一次"); same(ExternalShare.shared.sent?.first?.relogin, nil, "不再写着要重新登录"); ok(posts().count == 1 && (posts()[0].json["share"] as? [String: Any])?["film"] == nil, "只换令牌，不交影片")
    Cloud.kill("u1", nasID); await ExternalShare.shared.refresh(); await ExternalShare.shared.relogin(nasID); same(Home.logins, 1, "一小时里不再来")
    ExternalShare.shared.relogged[nasID] = Date(timeIntervalSinceNow: -3_700); await ExternalShare.shared.relogin(nasID); same(Home.logins, 2, "过了一小时再来一次")
    // 口令在服务器上改过了：云端说要重新登录，存着的登录不上；人重新登录以后马上换，不用等满一小时
    ExternalShare.shared.relogged = [:]; anew(); Home.tokens = Home.tokens.filter { $0.value != "Cuven Max Cloud" }; Cloud.kill("u1", nasID); ExternalVault.save(ExternalSecret(password: "旧的", token: "app-token"), "u1", nasID)
    await ExternalShare.shared.refresh(); same(ExternalShare.shared.sent?.first?.relogin, true, "旧口令登录不上：写着「需要重新登录」"); await ExternalShare.shared.refresh(); same(Home.logins, 1, "不反复试")
    ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token"), "u1", nasID); ExternalShare.shared.signedInAgain(nasID); await settle(); same(ExternalShare.shared.sent?.first?.relogin, nil, "人重新登录了：马上换好，不再写着"); same(Home.logins, 2, "只多登录一次")
    anew(); ExternalShare.shared.signedInAgain(nasID); await settle(); same([Home.logins, Cloud.log.count], [0, 0], "没有分享等着的：不登录")
    // 手机换了一条线路：交的还是原来那条，不用重新登录
    var moved = nas(); moved.base = "https://backup.example.com"; ExternalStore.shared.servers = [moved]; anew(); _ = try? await ExternalShare.shared.share(s1); same([Home.logins, posts().count], [0, 1], "手机这会儿用着哪条线路不算：不重新登录"); ExternalStore.shared.servers = [nas()]
    if let x = ExternalShare.shared.sent?.first(where: { $0.film.path == "ext:aaaaaaaa/10" }) { try? await ExternalShare.shared.stop(x.id) }
    anew(); ExternalShare.shared.forget(nasID); await settle(); same(Home.outs.count, 1, "移除服务器：自己也登出一次兜底"); ok(ExternalVault.lent("u1", nasID) == nil, "钥匙串里也没有了")
    let marks = Keychain.all.filter { $0.key.contains("lent") }.count; same(marks, 0, "不留着")
    try? await ExternalShare.shared.stop(season?.id ?? ""); ExternalShare.shared.relogged = [:]; anew(); await ExternalShare.shared.relogin(nasID); same([Home.logins, posts().count, Home.alive(as: "Cuven Max Cloud").count], [1, 1, 0], "重新登录的时候分享刚好都停了：云端不要，不留一个没人用的登录")

    // ── 朋友打开 ──
    Cloud.reset(); Cloud.consent = ["u1"]; ExternalShare.shared.close()
    let a = try! await ExternalShare.shared.share(s1); _ = try? await ExternalShare.shared.share(film("10~b", "沙丘.1080p.mkv", "沙丘")); let b = try! await ExternalShare.shared.share(episode("701", season: 1, 1))
    await settle()
    let hong = Phone("小红"); hong.use(); hong.sign("u2"); await settle()
    func shelfPaths() -> [String] { ExternalStore.shared.model!.shelf.videos.map(\\.path).sorted() + ExternalStore.shared.model!.shelf.series.map(\\.path).sorted() }
    same(shelfPaths(), [], "没打开过：什么都没有")
    let g = try? await ExternalGifts.shared.open(a.key!)
    same(g?.by, "小明", "谁分享的"); same(shelfPaths(), ["ext:aaaaaaaa/10", "ext:aaaaaaaa/10~b"], "电影进了片库，两个版本"); same(ExternalStore.shared.model!.movies.count, 1, "一张卡")
    same(ExternalStore.shared.model!.metas["ext:aaaaaaaa/10"]?.id, 438631, "资料照编号问"); same(ExternalGifts.shared.name(nasID), "小明", "版本菜单里写分享的人")
    ok(!ExternalStore.shared.mayDownload("ext:aaaaaaaa/10") && !ExternalStore.shared.hasOriginal("ext:aaaaaaaa/10"), "只能看，不给下载"); ok(ExternalShare.shared.isGift("ext:aaaaaaaa/10") && !ExternalShare.shared.owns("ext:aaaaaaaa/10"), "认得出是朋友的")
    ok(ExternalShare.shared.refusal(PlayRequest(path: "ext:aaaaaaaa/10", name: "", title: "")) == nil, "拿来发起一起看也行"); ok(!ExternalShare.shared.shares("ext:aaaaaaaa/10", series: nil), "不能再分享出去当自己的")
    let gb = try? await ExternalGifts.shared.open(b.key!), sp = "ext:aaaaaaaa/tv/77/1"
    ok(shelfPaths().contains(sp), "一季进了片库")
    let list = (try? await ExternalStore.shared.episodeFiles(sp)) ?? []
    same(list.map(\\.path), ["ext:aaaaaaaa/701", "ext:aaaaaaaa/702", "ext:aaaaaaaa/703"], "分集列表"); same(list.map(\\.text), ["第 1 集", "第 2–3 集", "番外"], "第几集、合在一起的、没写集号的"); same(gb?.files.map(\\.path), list.map(\\.path), "这一份里有哪些，先后一样")
    ok(ExternalGifts.shared.gift(of: "ext:aaaaaaaa/tv/77")?.id == b.id && ExternalGifts.shared.gift(of: sp)?.id == b.id && ExternalGifts.shared.gift(of: "ext:aaaaaaaa/702")?.id == b.id && ExternalGifts.shared.gift(of: "ext:aaaaaaaa/tv/77/2") == nil, "整部剧、这一季、某一集都认得；没分享的那一季不认")
    ok(await said { try await ExternalStore.shared.open(show: "ext:aaaaaaaa/tv/77") } == "-", "点开整部剧：不去问那台服务器"); same(ExternalStore.shared.season(after: sp), nil, "没有下一季")
    // 又分享了第二季
    ming.use(); let c = try! await ExternalShare.shared.share(episode("801", season: 2, 1)); await settle(); hong.use(); _ = try? await ExternalGifts.shared.open(c.key!)
    same(ExternalGifts.shared.catalog(nasID)?.shows.map { $0.seasons.map(\\.number) }, [[1, 2]], "一部剧的两季并在一起"); same(ExternalStore.shared.season(after: sp), "ext:aaaaaaaa/tv/77/2", "这一季放完接下一季")
    same(ExternalGifts.shared.shelves.count, 1, "同一台服务器只算一台")
    ok(Cloud.shares.first { $0.id == a.id }?.guests == ["小红"], "分享的人看得到谁打开过")
    // 存在本机的那一份
    let saved = DiskCache.all["external-gifts.json"].map { String(decoding: $0, as: UTF8.self) } ?? ""
    ok(saved.contains(a.id) && !saved.contains("t-") && !saved.contains("k-") && leak(saved).isEmpty, "存在本机的没有票、没有钥匙、没有地址")
    ok(ExternalGifts.shared.gift(of: "ext:aaaaaaaa/10")?.key != nil, "手上的有钥匙：能转给别人、发起一起看")
    let asks = Cloud.log.count; hong.reopen("u2"); same(shelfPaths().isEmpty, false, "重开 App：先用存着的"); await settle(); same(Cloud.log.count, asks, "刚问过的不再问")
    ok(ExternalGifts.shared.desk.item("ext:aaaaaaaa/10") == nil, "票没存着")

    // ── 放：先自己的服务器，没有的从云端拿 ──
    func play(_ p: String) async -> String {
        do {
            let o = try await ExternalShare.shared.open(p, name: "x.mkv")
            guard let loan = o.http.loan else { return "自己的" }
            ok(o.client == nil && leak(o.stream.url?.absoluteString ?? "").isEmpty, "不往服务器报进度，地址里没有别人的服务器")
            let code: Int = try await loan.open(URLRequest(url: o.stream.url!), status: { $0 }, drop: { _ in }) { await Cloud.film($0) }
            return String(code)
        } catch { return (error as? ExternalError)?.code ?? "\\(error)" }
    }
    same(await play("ext:aaaaaaaa/10"), "206", "没有票：换一张，放得出来"); ok(ExternalShare.shared.isBorrowed("ext:aaaaaaaa/10"), "是从分享里放的"); same(ExternalStore.shared.opens, [], "没去找自己没有的那台服务器")
    var before = Cloud.log.count; same(await play("ext:aaaaaaaa/10~b"), "206", "另一个版本"); same(Cloud.log.count, before, "手上有票：不再问")
    same(await play("ext:aaaaaaaa/999"), "not found", "没收到过的：照没有这台服务器说")

    // 票到时候了：几个请求一起，只换一次
    Cloud.tickets = [:]; Cloud.log = []; Cloud.slow = true
    let o = try! await ExternalShare.shared.open("ext:aaaaaaaa/10", name: "x"), loan = o.http.loan!, url = o.stream.url!
    let all = await withTaskGroup(of: String.self) { gr in
        for _ in 0..<12 { gr.addTask { do { return String(try await loan.open(URLRequest(url: url), status: { $0 }, drop: { _ in }) { await Cloud.film($0) }) } catch { return (error as? ExternalError)?.code ?? "?" } } }
        return await gr.reduce(into: [String]()) { $0.append($1) }
    }
    Cloud.slow = false
    same(Set(all), ["206"], "十二个请求都接上了"); same(Cloud.log.count, 1, "票只换一次")
    // 刚换的又不认：不一直换
    Cloud.stubborn = true; Cloud.log = []; same(await play("ext:aaaaaaaa/10"), "unreachable", "换来的也不认：算连不上"); same(Cloud.log.count, 1, "只换一次"); Cloud.stubborn = false
    // 没网
    Cloud.tickets = [:]; Cloud.down = true; same(await play("ext:aaaaaaaa/10"), "unreachable", "换票时没网：算连不上，会再试"); Cloud.down = false; same(await play("ext:aaaaaaaa/10"), "206", "有网了接着放")
    // 过期、延长
    Cloud.expire(a.id); same(await play("ext:aaaaaaaa/10"), "share expired", "放着放着过期了")
    ok(!shelfPaths().contains("ext:aaaaaaaa/10") && ExternalGifts.shared.list.contains { $0.id == a.id }, "过期的先藏起来，还留着"); ok(!ExternalShare.shared.isGift("ext:aaaaaaaa/10"), "这会儿不算有")
    same(await said { _ = try await ExternalGifts.shared.open(a.key!) }, "这个分享已过期。请对方再发一次。", "链接点开：说过期了")
    hong.reopen("u2"); await settle(); ok(!shelfPaths().contains("ext:aaaaaaaa/10") && ExternalGifts.shared.knows("ext:aaaaaaaa/10"), "重开也藏着，还记着")
    ming.use(); same(await said { try await ExternalShare.shared.change(a.id, days: 7) }, "-", "对方改了有效期"); hong.use()
    same(await play("ext:aaaaaaaa/10"), "206", "再点就放得了"); ok(shelfPaths().contains("ext:aaaaaaaa/10"), "又出来了")
    Cloud.expire(a.id); await ExternalGifts.shared.ask(); ok(!shelfPaths().contains("ext:aaaaaaaa/10"), "平时问到过期了：藏起来"); Cloud.extend(a.id); await ExternalGifts.shared.ask(); ok(shelfPaths().contains("ext:aaaaaaaa/10"), "平时问到延长了：又出来")
    // 到点：没有网也自己藏起来
    Cloud.shares.first { $0.id == a.id }?.expires = Cloud.now + 60; await ExternalGifts.shared.ask(); ok(shelfPaths().contains("ext:aaaaaaaa/10"), "还没到点"); try? await Task.sleep(nanoseconds: 80_000_000)
    before = Cloud.log.count; ExternalGifts.shared.refresh(); await settle(); ok(!shelfPaths().contains("ext:aaaaaaaa/10") && Cloud.log.count == before, "到点了：不用问也藏起来"); Cloud.extend(a.id); await ExternalGifts.shared.ask()

    // 停止分享
    _ = await play("ext:aaaaaaaa/10"); ming.use(); try? await ExternalShare.shared.stop(a.id); await settle(); hong.use()
    same(await play("ext:aaaaaaaa/10"), "share ended", "放着的时候停了：说停止分享了"); func listed(_ p: String) -> Bool { ExternalGifts.shared.list.contains { $0.holds(p) } }
    ok(!listed("ext:aaaaaaaa/10") && !shelfPaths().contains("ext:aaaaaaaa/10"), "停了的就没有了"); same(await play("ext:aaaaaaaa/10"), "share ended", "再点开还是这么说，不说找不到")
    ok(shelfPaths().contains(sp), "别的还在"); same(await said { _ = try await ExternalGifts.shared.open(a.key!) }, "对方已停止分享这部影片。", "链接点开：说停止分享了")
    ming.use(); try? await ExternalShare.shared.stop(c.id); await settle(); hong.use(); await ExternalGifts.shared.ask(); same(ExternalStore.shared.season(after: sp), nil, "平时问到停了：拿掉")

    // 没在放、直接点开链接才知道过期了、停了：片库里也跟着拿掉（链接上的钥匙和手上记着的不是同一把）
    ming.use(); let e = try! await ExternalShare.shared.share(film("11", "降临.mkv", "降临")); await settle(); hong.use(); _ = try? await ExternalGifts.shared.open(e.key!); ok(shelfPaths().contains("ext:aaaaaaaa/11"), "又收到一部")
    Cloud.expire(e.id); _ = await said { _ = try await ExternalGifts.shared.open(e.key!) }; await settle(); ok(!shelfPaths().contains("ext:aaaaaaaa/11") && ExternalGifts.shared.knows("ext:aaaaaaaa/11"), "说了过期：片库里也藏起来")
    Cloud.extend(e.id); _ = try? await ExternalGifts.shared.open(e.key!); ok(shelfPaths().contains("ext:aaaaaaaa/11"), "延长了：点开就又有了")
    ming.use(); try? await ExternalShare.shared.stop(e.id); await settle(); hong.use(); _ = await said { _ = try await ExternalGifts.shared.open(e.key!) }; await settle(); ok(!listed("ext:aaaaaaaa/11") && !shelfPaths().contains("ext:aaaaaaaa/11"), "说了停止分享：片库里也没有了")
    // 对方又交了几集：这边跟着多
    ming.use(); Home.short = true; ExternalStore.shared.seasons = [:]; let f1 = try! await ExternalShare.shared.share(episode("801", season: 2, 1)); await settle(); hong.use(); _ = try? await ExternalGifts.shared.open(f1.key!); let sp2 = "ext:aaaaaaaa/tv/77/2"
    same((try? await ExternalStore.shared.episodeFiles(sp2))?.count, 1, "先只有一集"); ming.use(); Home.short = false; ExternalStore.shared.seasons = [:]; let f2 = try! await ExternalShare.shared.share(episode("802", season: 2, 2)); same(f2.id, f1.id, "同一季：还是那一份"); await settle()
    hong.use(); await ExternalGifts.shared.ask(); same((try? await ExternalStore.shared.episodeFiles(sp2))?.map(\\.path), ["ext:aaaaaaaa/801", "ext:aaaaaaaa/802"], "对方又交了一集：跟着多"); same(await play("ext:aaaaaaaa/802"), "206", "放得了"); ming.use(); try? await ExternalShare.shared.stop(f1.id); await settle(); hong.use(); await ExternalGifts.shared.ask()

    // ── 两个人分享过同一部 ──
    ming.use(); let a2 = try! await ExternalShare.shared.share(s1); await settle()
    let gang = Phone("小刚"); gang.use(); gang.sign("u3"); Cloud.consent.insert("u3"); ExternalStore.shared.servers = [nas()]; ExternalStore.shared.catalogs[nasID] = films(); ExternalVault.save(ExternalSecret(password: "hunter2", token: "app-token"), "u3", nasID)
    let d = try! await ExternalShare.shared.share(s1); await settle()
    hong.use(); _ = try? await ExternalGifts.shared.open(a2.key!); _ = try? await ExternalGifts.shared.open(d.key!)
    same(shelfPaths().filter { !$0.contains("/tv/") }, ["ext:aaaaaaaa/10"], "两个人分享同一部：不列两遍"); same(ExternalGifts.shared.name(nasID), "小刚", "写最近的那个人"); same(await play("ext:aaaaaaaa/10"), "206", "放得了")
    gang.use(); try? await ExternalShare.shared.stop(d.id); await settle(); hong.use()
    same(await play("ext:aaaaaaaa/10"), "206", "一个人停了：接着放另一份，不断"); ok(shelfPaths().contains("ext:aaaaaaaa/10"), "还在片库里"); same(ExternalGifts.shared.name(nasID), "小明", "名字换成还分享着的那个")

    // ── 自己也有那台服务器 ──
    ok(ExternalStore.shared.model!.shelf.videos.count == 1, "先是朋友的")
    ExternalStore.shared.servers = [nas()]; var mine = films(); mine.movies.removeLast(2); mine.shows = []; ExternalStore.shared.catalogs[nasID] = mine; await ExternalStore.shared.shelve()
    same(shelfPaths(), ["ext:aaaaaaaa/10", "ext:aaaaaaaa/10~b"], "自己也加了：用自己的清单，朋友的不另外列"); ok(!ExternalShare.shared.isGift("ext:aaaaaaaa/10") && ExternalStore.shared.mayDownload("ext:aaaaaaaa/10"), "自己的能下载")
    ExternalStore.shared.opens = []; same(await play("ext:aaaaaaaa/10"), "自己的", "用自己的账户放"); ok(!ExternalShare.shared.isBorrowed("ext:aaaaaaaa/10"), "不算借的")
    ExternalStore.shared.opener = { throw ExternalError.unreachable }; same(await play("ext:aaaaaaaa/10"), "206", "自己这边连不上：从朋友分享的放")
    ExternalStore.shared.opens = []; same(await play("ext:aaaaaaaa/10"), "206", "再放"); same(ExternalStore.shared.opens, [], "十分钟里不一遍遍试")
    ExternalStore.shared.opener = {}; ExternalGifts.shared.desk.clear(); Cloud.down = true; same(await play("ext:aaaaaaaa/10"), "自己的", "这时云端也连不上、自己的又好了：用自己的"); Cloud.down = false
    ExternalShare.shared.lean[nasID] = Date(); Cloud.expire(a2.id); ExternalGifts.shared.desk.clear(); same(await play("ext:aaaaaaaa/10"), "自己的", "朋友那份刚过期、自己的又好了：用自己的"); Cloud.extend(a2.id); await ExternalGifts.shared.ask(); ExternalShare.shared.lean = [:]
    ExternalStore.shared.opens = []; ExternalStore.shared.opener = { throw ExternalError.unreachable }; Cloud.down = true; ExternalGifts.shared.desk.clear(); same(await play("ext:aaaaaaaa/10"), "unreachable", "两边都连不上"); Cloud.down = false; same(ExternalStore.shared.opens.count, 1, "自己的一次只试一遍")
    ExternalShare.shared.lean = [:]; ExternalStore.shared.opener = { try await Task.sleep(nanoseconds: 2_000_000_000) }; let t0 = Date(); same(await play("ext:aaaaaaaa/10"), "206", "自己的服务器半天不出声：不等了"); ok(Date().timeIntervalSince(t0) < 1.5, "只等说好的那么久")
    ExternalShare.shared.lean = [:]; ExternalStore.shared.opener = { throw ExternalError.refused }; same(await play("ext:aaaaaaaa/10"), ExternalError.refused.code, "管理员不许这个账户放的：不从别人那儿绕")
    ExternalStore.shared.opener = { throw ExternalError.unreachable }; same(await play("ext:aaaaaaaa/11"), "unreachable", "朋友没分享过的：照自己的说"); ExternalStore.shared.opener = {}
    ExternalStore.shared.servers = []; ExternalStore.shared.catalogs = [:]; ExternalShare.shared.lean = [:]; await ExternalStore.shared.shelve(); ok(shelfPaths().contains("ext:aaaaaaaa/10"), "又移除了自己的：朋友分享的出来")

    // ── 一起看 ──
    let sh = ExternalShare.shared
    sh.enter(["id": b.id, "key": b.key!]); ok(sh.isEntered, "房间说了放的是哪一份"); same(await sh.entered(), .open, "打开了")
    ok(sh.has("ext:aaaaaaaa/702") && !sh.has("ext:aaaaaaaa/10"), "在不在那一份里"); same(sh.name(of: "ext:aaaaaaaa/702"), "某剧 702.mkv", "文件名")
    let next = sh.queue(after: episode("701", season: 1, 1)); same(next.map(\\.path), ["ext:aaaaaaaa/702", "ext:aaaaaaaa/703"], "后面的几集"); same(next.map(\\.subtitle), ["第 2–3 集", "番外"], "写着第几集"); ok(next.allSatisfy { $0.seriesPath == sp && $0.title == "某剧" }, "还是这一季")
    same(sh.queue(after: episode("703", season: 1, nil)).count, 0, "最后一集后面没有了"); same(sh.queue(after: film("10", "x", "沙丘")).count, 0, "电影没有")
    same(try? await sh.key(for: PlayRequest(path: "ext:aaaaaaaa/10", name: "", title: "")), ExternalGifts.shared.gift(of: "ext:aaaaaaaa/10")?.key, "拿朋友分享的来发起：用收到的那一把钥匙")
    hong.reopen("u2"); let k = try? await ExternalShare.shared.key(for: PlayRequest(path: "ext:aaaaaaaa/10", name: "", title: "")); same(Cloud.opens(k), a2.id, "刚重开、手上没有钥匙：先去要一把")
    ExternalShare.shared.enter(["id": "没有的", "key": "k-0-没有的"]); same(await ExternalShare.shared.entered(), .gone("对方已停止分享这部影片。"), "房间里的那一份停了：说清楚")
    Cloud.down = true; ExternalShare.shared.enter(["id": "x", "key": "k-1-x"]); same(await ExternalShare.shared.entered(), .unknown, "没网：说不准"); Cloud.down = false
    ExternalShare.shared.enter(nil); same(await ExternalShare.shared.entered(), Optional.some(ExternalShare.Entered.none), "没有放着分享的"); ok(!ExternalShare.shared.isEntered, "离开了")
    ming.use(); same(ExternalShare.shared.playing?.id, nil, "没在房间里"); ExternalShare.shared.enter(["id": b.id, "key": b.key!]); same(ExternalShare.shared.playing?.id, b.id, "自己分享的那一份：等候室里能改有效期"); before = Cloud.log.count; same(await ExternalShare.shared.entered(), .open, "自己刚交的不用问"); same(Cloud.log.count, before, "没发请求"); ExternalShare.shared.leave(); await settle()

    // 房间放着的那一份停了：朋友停的，片库里跟着拿掉；自己停的，换集时不能又悄悄分享出去
    ming.use(); let r1 = try! await ExternalShare.shared.share(film("11", "降临.mkv", "降临")); await settle(); hong.use(); ExternalShare.shared.enter(["id": r1.id, "key": r1.key!]); same(await ExternalShare.shared.entered(), .open, "进了放着它的房间"); ok(shelfPaths().contains("ext:aaaaaaaa/11"), "也收进来了")
    ming.use(); try? await ExternalShare.shared.stop(r1.id); await settle(); hong.use(); ExternalShare.shared.enter(nil); ok(ExternalShare.shared.isStopped && !ExternalShare.shared.isEntered, "房间说停了"); await settle(); ok(!shelfPaths().contains("ext:aaaaaaaa/11"), "片库里那一部跟着拿掉"); same(await play("ext:aaaaaaaa/11"), "share ended", "再点开：说得清为什么")
    ExternalShare.shared.enter(nil); ok(ExternalShare.shared.isStopped, "再说一遍也一样"); ExternalShare.shared.leave(); ok(!ExternalShare.shared.isStopped, "离开了：不算了")
    ming.use(); let r2 = try! await ExternalShare.shared.share(film("11", "降临.mkv", "降临")); ExternalShare.shared.enter(["id": r2.id, "key": r2.key!]); await settle(); try? await ExternalShare.shared.stop(r2.id); ExternalShare.shared.enter(nil); await settle()
    ok(ExternalShare.shared.isStopped, "自己停的：记着"); ExternalShare.shared.enter(["id": b.id, "key": b.key!]); ok(!ExternalShare.shared.isStopped, "换了一份：又算有"); ExternalShare.shared.leave(); await settle()

    // ── 不要了 ──
    hong.use(); await settle(); Cloud.down = true; ExternalGifts.shared.remove(b.id); await settle()
    ok(!shelfPaths().contains(sp) && Cloud.inbox["u2"]?.contains(b.id) == true, "没网时不要了：先从这台拿掉")
    Cloud.down = false; hong.reopen("u2"); await settle(); ok(!shelfPaths().contains(sp), "重开也没有"); ok(Cloud.inbox["u2"]?.contains(b.id) == true, "刚没连上：先歇一阵")
    DiskCache.edit("external-gifts.json") { $0["quiet"] = 0; $0["asked"] = 0 }; hong.reopen("u2"); await settle()
    ok(Cloud.inbox["u2"]?.contains(b.id) == false && !shelfPaths().contains(sp), "过一阵再告诉云端"); ok(Cloud.shares.first { $0.id == b.id }?.guests.isEmpty == true, "分享的人那边也不再写着 TA")
    _ = try? await ExternalGifts.shared.open(b.key!); ok(shelfPaths().contains(sp), "又点开链接：收得回来"); ExternalGifts.shared.remove(b.id); await settle(); ok(Cloud.inbox["u2"]?.contains(b.id) == false, "有网：当场就说了")

    // ── 换账户 ──
    _ = try? await ExternalGifts.shared.open(b.key!); ok(!shelfPaths().isEmpty, "有几部"); hong.sign("u4"); await settle()
    same(shelfPaths(), [], "换了人：上一个人的都不在了"); same(ExternalGifts.shared.list.count, 0, "名单也是"); ok(ExternalGifts.shared.desk.item("ext:aaaaaaaa/10") == nil, "票也是"); same(DiskCache.all["external-gifts.json"].map { String(decoding: $0, as: UTF8.self).contains(b.id) }, false, "本机存着的也不是上一个人的")
    ok(!ExternalShare.shared.isBorrowed("ext:aaaaaaaa/10") && ExternalShare.shared.sent == nil, "放过的、分享出去的也忘掉")
    ExternalStore.shared.signedOut(); same(DiskCache.all["external-gifts.json"], nil, "退出登录：删掉"); hong.sign("u2"); await settle(); ok(shelfPaths().contains("ext:aaaaaaaa/10"), "回来：云端记着，又有了")
    // 正在打开的时候换了人：回来的不算
    Cloud.slow = true; let late = Task { await said { _ = try await ExternalGifts.shared.open(b.key!) } }; try? await Task.sleep(nanoseconds: 10_000_000); hong.sign("u4"); same(await late.value, "无法打开这个分享。请检查网络连接后重试。", "正打开着换了人：作罢"); same(ExternalGifts.shared.list.count, 0, "不塞给下一个人"); ok(ExternalGifts.shared.desk.item("ext:aaaaaaaa/701") == nil, "票也不留"); Cloud.slow = false; await settle()

    // ── 后台还没上线、歇着 ──
    for code in [404, 503] {
        let p = Phone("新\\(code)"); p.use(); Cloud.only = code; Cloud.log = []; p.sign("n\\(code)"); await settle()
        same(Cloud.log.count, 1, "\\(code)：问了一次"); for _ in 0..<5 { ExternalGifts.shared.refresh(); await settle() }; p.reopen("n\\(code)"); await settle()
        same(Cloud.log.count, 1, "\\(code)：歇着，重开也不敲"); ok(DiskCache.number("external-gifts.json", "quiet") > Date().timeIntervalSince1970 + 5 * 3_600, "歇六个小时"); same(shelfPaths(), [], "不出声")
        same(await said { _ = try await ExternalGifts.shared.open("k-1-x") }, "无法打开这个分享。请检查网络连接后重试。", "人点开链接的照样去问、说一句")
        Cloud.only = nil; DiskCache.edit("external-gifts.json") { $0["quiet"] = 0 }; p.reopen("n\\(code)"); await settle(); ok(Cloud.log.count > 1 && DiskCache.number("external-gifts.json", "quiet") == 0, "上线了：照常")
    }
    let quiet = Phone("静"); quiet.use(); Cloud.down = true; quiet.sign("q"); await settle(); let rest = DiskCache.number("external-gifts.json", "quiet") - Date().timeIntervalSince1970; ok(rest > 500 && rest < 700, "没网：歇十分钟"); Cloud.down = false
    // 没有收到过的：一天问一次；有的一小时一次
    DiskCache.edit("external-gifts.json") { $0["quiet"] = 0; $0["asked"] = Date().timeIntervalSince1970 - 7_200 }; Cloud.log = []; quiet.reopen("q"); await settle(); same(Cloud.log.count, 0, "没收到过：两小时前问过的不问")
    DiskCache.edit("external-gifts.json") { $0["asked"] = Date().timeIntervalSince1970 - 90_000 }; quiet.reopen("q"); await settle(); same(Cloud.log.count, 1, "过了一天：问一次")
    _ = try? await ExternalGifts.shared.open(b.key!); DiskCache.edit("external-gifts.json") { $0["asked"] = Date().timeIntervalSince1970 - 3_000 }; Cloud.log = []; quiet.reopen("q"); await settle(); same(Cloud.log.count, 0, "收到过的：不到一小时不问")
    DiskCache.edit("external-gifts.json") { $0["asked"] = Date().timeIntervalSince1970 - 3_700 }; quiet.reopen("q"); await settle(); same(Cloud.log.count, 1, "过了一小时：问一次")

    DiskCache.edit("external-gifts.json") { $0["asked"] = Date().timeIntervalSince1970 - 70 }; Cloud.log = []; quiet.reopen("q"); await settle(); ExternalGifts.shared.refresh(); await settle(); same(Cloud.log.count, 0, "刚问过一分钟多：自己不问"); ExternalGifts.shared.refresh(pulled: true); await settle(); same(Cloud.log.count, 1, "人下拉的：问"); ExternalGifts.shared.refresh(pulled: true); await settle(); same(Cloud.log.count, 1, "一分钟里只问一次")

    // 说清楚为什么打不开
    Cloud.fails = (403, "share_full"); same(await said { _ = try await ExternalGifts.shared.open("k-1-x") }, "打开这个分享的人太多了。", "人满了"); Cloud.fails = (429, "rate_limited"); same(await said { _ = try await ExternalGifts.shared.open("k-1-x") }, "尝试次数过多。请过几分钟再试。", "太频繁了"); Cloud.fails = nil
    // 自己点开自己的链接
    ming.use(); let self1 = try? await ExternalGifts.shared.open(b.key!); same(self1?.own, true, "自己的那一份"); same(ExternalStore.shared.model!.shelf.series.filter { $0.path == sp }.count, 1, "不多出一份"); ok(!ExternalShare.shared.isGift(sp), "不算朋友的"); same(DiskCache.all["external-gifts.json"].map { String(decoding: $0, as: UTF8.self).contains(b.id) } ?? false, false, "不记成收到的")

    same(leak(Perf.lines.joined(separator: "\\n")), [], "诊断里没有地址、账户、令牌"); ok(!Perf.lines.contains { $0.contains("沙丘") || $0.contains("某剧") || $0.contains("k-") || $0.contains("t-") }, "也没有片名、钥匙、票")
  `, `
enum DemoData { static let enabled = false }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var offline = false }
enum Backend { static let watchBase = "https://watch.example.com" }
enum ContentLanguage { static let current: String? = nil }
@MainActor enum Perf { static var lines: [String] = []; static func log(_ s: String) { lines.append(s) }; static func ms(since: Date) -> Int { 0 } }
/// 一台设备、登录着一个人：自己的名单、钥匙串、缓存
@MainActor final class Phone {
    static var now: Phone!
    let name: String
    var store = ExternalStore(), gifts = ExternalGifts(), share = ExternalShare(), cloud = ExternalCloud(), disk: [String: Data] = [:], keys: [String: Data] = [:], secrets: [String: ExternalSecret] = [:]
    init(_ n: String) { name = n }
    func use() { Phone.now = self; ExternalStore.shared = store; ExternalGifts.shared = gifts; ExternalShare.shared = share; ExternalCloud.shared = cloud }
    func sign(_ u: String) { use(); Cloud.names[u] = name; store.open(u) }
    /// 杀掉重开：内存里的都没了
    func reopen(_ u: String) { let old = store; (store, gifts, share) = (ExternalStore(), ExternalGifts(), ExternalShare()); use(); store.servers = old.servers; store.catalogs = old.catalogs; store.open(u, keep: true) }
}
/// 等到什么都不在做了
@MainActor static func settle() async {
    var calm = 0
    for _ in 0..<1500 where calm < 8 {
        try? await Task.sleep(nanoseconds: 2_000_000)
        calm = Cloud.flying == 0 && ExternalGifts.shared.asking == nil && !ExternalStore.shared.building ? calm + 1 : 0
    }
}
@MainActor enum DiskCache {
    static var all: [String: Data] { get { Phone.now.disk } set { Phone.now.disk = newValue } }
    static func save<T: Encodable>(_ v: T, _ n: String) { all[n] = try? JSONEncoder().encode(v) }
    static func load<T: Decodable>(_ t: T.Type, _ n: String) -> T? { all[n].flatMap { try? JSONDecoder().decode(t, from: $0) } }
    static func remove(_ n: String) { all[n] = nil }
    static func object(_ n: String) -> [String: Any] { all[n].flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:] }
    static func number(_ n: String, _ k: String) -> Double { (object(n)[k] as? NSNumber)?.doubleValue ?? -1 }
    static func edit(_ n: String, _ f: (inout [String: Any]) -> Void) { var o = object(n); f(&o); all[n] = try? JSONSerialization.data(withJSONObject: o) }
}
@MainActor enum Keychain {
    static var all: [String: Data] { get { Phone.now.keys } set { Phone.now.keys = newValue } }
    static func get(account: String) -> Data? { all[account] }
    static func set(_ d: Data, account: String) -> Bool { all[account] = d; return true }
    static func delete(account: String) { all[account] = nil }
}
@MainActor enum ExternalVault {
    static func load(_ u: String, _ id: String) -> ExternalSecret? { Phone.now.secrets[u + id] }
    static func save(_ s: ExternalSecret, _ u: String, _ id: String) { Phone.now.secrets[u + id] = s }
${inside(share, 'extension ExternalVault {')}
}
@MainActor enum ExternalCloudAPI { static let device = "device-0001"; static func send(_ u: String, _ m: String, _ p: String, _ b: Data?) async -> (Int, Data) { await Cloud.send(u, m, p, b) } }
/// 同意、告诉云端：真的那一套在 cloud.mjs 里跑
@MainActor final class ExternalCloud {
    static var shared = ExternalCloud()
    var agreed = true, retold = 0, deaf = false
    func consent() async -> Bool { agreed }
    func confirmed(again: Bool = false) async -> Bool { if again { retold += 1; if !deaf, let u = ExternalStore.shared.user { Cloud.consent.insert(u) } }; return agreed }
}
@MainActor final class APIClient { static let shared = APIClient(); func episodes(seriesPath: String) async throws -> [EpisodeFile] { [] } }
@MainActor final class Precache { static let shared = Precache(); func episodes(of: String) -> [EpisodeFile] { [] } }
final class ExternalHTTP: @unchecked Sendable {
    nonisolated(unsafe) static var open = 0
    let base: String; var loan: ExternalLoan?, shut = false
    init(base: String, login: Int?, trusted: String?) { self.base = base; if base != Backend.watchBase { Self.open += 1 } }
    func shutdown() { if !shut { shut = true; if base != Backend.watchBase { Self.open -= 1 } } }
}
struct FilmPart {}
${cut(pl, 'struct PlayRequest {')}
${cut(md, 'struct EpisodeFile:')}
${plain(cut(lend, 'struct ExternalShareItem:'))}
struct EmbyClient: Sendable {
    let kind: ExternalKind, base: String; let transport: any AnyObject & Sendable; let device: ExternalDevice; var userId: String?, token: String?
    init(kind: ExternalKind, base: String, transport: ExternalHTTP, device: ExternalDevice, userId: String? = nil, token: String? = nil) { self.kind = kind; self.base = base; self.transport = transport; self.device = device; self.userId = userId; self.token = token }
${cut(code('Cuven/External/EmbyClient.swift'), 'static func escape(')}
${cut(code('Cuven/External/EmbyClient.swift'), 'static func percent(').replace('private ', '')}
    func signIn(username: String, password: String) async throws -> (userId: String, token: String, policy: ExternalPolicy?) { try await Task.sleep(nanoseconds: 1_000_000); return try await Home.signIn(base, username, password, device) }
    func enter(approvedBy me: EmbyClient) async throws -> (userId: String, token: String) { guard await Home.tokens[me.token ?? ""] != nil else { throw ExternalError.signIn }; let r = try await Home.signIn(base, "alice", "hunter2", device); return (r.userId, r.token) }
    func signOut() async { await Home.signOut(token) }
    func stream(_ f: ExternalFile) async throws -> ExternalStream {
        ExternalStream(url: URL(string: base + "/Videos/" + (f.item ?? "") + "/stream.mkv?static=true&api_key=app-token"), container: "mkv", size: 9_000, item: f.item, source: f.source ?? "s" + (f.item ?? ""), duration: 7200)
    }
    func show(_ id: String, card: ExternalShow? = nil) async throws -> ExternalShow? { nil }
    func episodes(show: ExternalShow, season: ExternalSeason) async throws -> [ExternalEpisode] { let l = Home.season(season.number); return await Home.short ? Array(l.prefix(1)) : l }
    func lendable(show: String, season: ExternalSeason, on server: String, wanted: [EpisodeFile]) async throws -> [ExternalShareItem] {
        wanted.map { w in
            let k = ExternalPath.split(w.path)!.rest
            var one = ExternalShareItem(path: w.path, item: k, source: "s" + k, name: w.name, container: "mkv", size: w.size, duration: 2400, subs: [.init(index: 3, ext: "ass", lang: "zh-Hans", name: "简体")])
            (one.ep, one.last, one.label, one.title) = (w.ep, w.last, w.label, Home.season(season.number).first { $0.file.key == k }?.name)
            return one
        }
    }
}
/// 用户自己的服务器：登录着哪几个
@MainActor enum Home {
    static var short = false, unreachable: Set<String> = []
    static var tokens: [String: String] = [:], logins = 0, outs: [String] = [], devices: [ExternalDevice] = [], serial = 0
    static func signIn(_ base: String, _ u: String, _ p: String, _ d: ExternalDevice) throws -> (userId: String, token: String, policy: ExternalPolicy?) {
        if unreachable.contains(base) { throw ExternalError.unreachable }
        logins += 1; serial += 1; devices.append(d)
        guard u == "alice", p == "hunter2" else { throw ExternalError.signIn }
        tokens["tok-\\(serial)"] = d.name
        return ("u-1", "tok-\\(serial)", nil)
    }
    static func signOut(_ t: String?) { if let t { tokens[t] = nil; outs.append(t) } }
    static func alive(as name: String) -> [String] { tokens.filter { $0.value == name }.keys.sorted() }
    nonisolated static func season(_ n: Int) -> [ExternalEpisode] {
        func e(_ k: String, _ n: Int, _ t: String, last: Int? = nil, label: String? = nil) -> ExternalEpisode { ExternalEpisode(number: n, name: t, runtime: 40, file: ExternalFile(key: k, name: "某剧 " + k + ".mkv", size: 1_000, container: "mkv", item: k), last: last, label: label) }
        return n == 1 ? [e("701", 1, "第一章"), e("702", 2, "第二章", last: 3), e("703", 1003, "番外", label: "番外")] : [e("801", 1, "新的开始"), e("802", 2, "结局")]
    }
}
/// Cuven 云端：照 watch/worker.js 的「分享」
@MainActor enum Cloud {
    struct Call { var user: String, method: String, path: String, body: String
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:] }
        var server: [String: Any] { (json["share"] as? [String: Any])?["server"] as? [String: Any] ?? [:] }
        /// 除了 server 以外的那些
        var outside: String { var o = json; if var s = o["share"] as? [String: Any] { s["server"] = nil; o["share"] = s }; return path + (try! String(decoding: JSONSerialization.data(withJSONObject: o, options: .withoutEscapingSlashes), as: UTF8.self)) } }
    final class Share { var id = "", owner = "", server = "", kind = "", film: [String: Any] = [:], items: [[String: Any]] = [], next = 0, days = 5, expires: Double?, created = 0.0, guests: [String] = [], who: [String] = [] }
    struct Login { var token: String, base: String, dead = false }
    static var names: [String: String] = [:], log: [Call] = [], consent: Set<String> = [], shares: [Share] = [], logins: [String: Login] = [:], inbox: [String: [String]] = [:], tickets: [String: (sid: String, user: String)] = [:]
    static var down = false, slow = false, stubborn = false, flying = 0, serial = 0, unreachable: Set<String> = [], refused: Set<String> = [], fails: (Int, String)?, only: Int?
    static var now: Double { (Date().timeIntervalSince1970 * 1000).rounded() }
    static func reset() { shares = []; logins = [:]; inbox = [:]; tickets = [:]; log = []; consent = [] }
    static func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
    static func no(_ c: Int, _ e: String, _ more: [String: Any] = [:]) -> (Int, Data) { (c, json(more.merging(["error": e, "message": ""]) { a, _ in a })) }
    static func key(_ s: Share) -> String { serial += 1; return "k-\\(serial)-\\(s.id)" }
    static func opens(_ k: String?) -> String? { k.flatMap { k in shares.first { $0.id == String(k.split(separator: "-", maxSplits: 2).last ?? "") } }?.id }
    static func over(_ s: Share) -> Bool { s.expires.map { now >= $0 } ?? false }
    static func kill(_ u: String, _ server: String) { logins[u + server]?.dead = true }
    static func expire(_ id: String) { shares.first { $0.id == id }?.expires = now - 1 }
    static func extend(_ id: String) { shares.first { $0.id == id }?.expires = now + 86_400_000 }

    static func send(_ u: String, _ method: String, _ path: String, _ body: Data?) async -> (Int, Data) {
        flying += 1; defer { flying -= 1 }
        try? await Task.sleep(nanoseconds: slow ? 40_000_000 : 300_000)
        if down { return (0, Data()) }
        log.append(Call(user: u, method: method, path: path, body: body.map { String(decoding: $0, as: UTF8.self) } ?? ""))
        if let only { return no(only, "not_found") }
        if let fails { return no(fails.0, fails.1) }
        let c = URLComponents(string: path)!, id = String(c.path.split(separator: "/").last!), q = c.queryItems?.first { $0.name == "key" }?.value, o = log.last!.json
        switch (method, c.path) {
        case ("POST", "/v1/shares"): return offer(u, o)
        case ("GET", "/v1/shares"): return (200, json(["shares": shares.filter { $0.owner == u && consent.contains(u) }.sorted { $0.created > $1.created }.map(mine)]))
        case ("GET", "/v1/share"):
            guard c.queryItems?.contains(where: { $0.name == "d" && $0.value == "device-0001" }) == true else { return no(400, "bad") }
            guard let q else {
                var gone: [String] = []
                let list = (inbox[u] ?? []).map { sid -> [String: Any] in
                    let s = shares.first { $0.id == sid }
                    if let s, !over(s) { return given(s, u) }
                    if s == nil { gone.append(sid) }
                    return ["id": sid, "gone": s == nil ? "stopped" : "expired"]
                }
                inbox[u]?.removeAll { gone.contains($0) }
                return (200, json(["shares": list]))
            }
            guard let s = shares.first(where: { $0.id == opens(q) }) else { return no(410, "share_gone") }
            if over(s) { return no(410, "share_gone", ["expired": true]) }
            if s.owner != u { if !s.who.contains(u) { s.who.append(u); s.guests.append(names[u] ?? "朋友") }; if inbox[u]?.contains(s.id) != true { inbox[u, default: []].insert(s.id, at: 0) } }
            return (200, json(["share": given(s, u)]))
        case ("DELETE", _) where c.path.hasPrefix("/v1/share/"):
            inbox[u]?.removeAll { $0 == id }
            if let s = shares.first(where: { $0.id == id }), let i = s.who.firstIndex(of: u) { s.who.remove(at: i); s.guests.remove(at: i) }
            return (200, json(["ok": true]))
        case ("DELETE", _) where c.path.hasPrefix("/v1/shares/"):
            if let s = shares.first(where: { $0.id == id && $0.owner == u }) { shares.removeAll { $0.id == id }; if !shares.contains(where: { $0.owner == u && $0.server == s.server }), let l = logins.removeValue(forKey: u + s.server) { Home.tokens[l.token] = nil } }
            return (200, json(["ok": true]))
        case ("PUT", _) where c.path.hasPrefix("/v1/shares/"):
            guard consent.contains(u) else { return no(403, "consent_required") }
            guard let days = o["days"] as? Int, [5, 7, 30, 0].contains(days) else { return no(400, "bad_days") }
            guard let s = shares.first(where: { $0.id == id && $0.owner == u }) else { return no(410, "share_gone") }
            s.days = days; s.expires = days > 0 ? now + Double(days) * 86_400_000 : nil
            return (200, json(["ok": true, "share": mine(s)]))
        default: return no(404, "not_found")
        }
    }
    static func offer(_ u: String, _ b: [String: Any]) -> (Int, Data) {
        guard let s = b["share"] as? [String: Any], let v = s["server"] as? [String: Any], let id = v["id"] as? String, id.count == 8, let base = v["base"] as? String, v["serverId"] is String, v["userId"] is String, let kind = v["kind"] as? String else { return no(400, "share_invalid") }
        guard s["consent"] as? Int == 1 else { return no(403, "consent_required") }
        let token = v["token"] as? String, film = s["film"] as? [String: Any], items = s["items"] as? [[String: Any]] ?? []
        if film == nil, token == nil { return no(400, "share_invalid") }
        if let film, (film["title"] as? String ?? "").isEmpty || items.isEmpty || items.contains(where: { ($0["path"] as? String)?.hasPrefix("ext:" + id + "/") != true || $0["item"] == nil || $0["source"] == nil || !($0["file"] as? String ?? "").hasPrefix("/Videos/") }) { return no(400, "share_invalid") }
        guard consent.contains(u) else { return no(403, "consent_required") }
        // 存着的那个只在交它来的那条线路上算数；新带来的先验
        let old = logins[u + id], login = old?.dead == false && old?.base == base ? old : nil
        if login == nil, token == nil { return no(409, "login_needed") }
        if let token {
            if unreachable.contains(base) { return no(422, "share_unreachable") }
            if refused.contains(base) || Home.tokens[token] == nil { return no(422, "share_refused") }
            // 只换登录，上面却一份分享都没有了：不要，它登出
            if film == nil, !shares.contains(where: { $0.owner == u && $0.server == id }) { Home.tokens[token] = nil; return no(410, "share_gone") }
        }
        logins[u + id] = Login(token: token ?? login!.token, base: base)
        if let old, let token, old.token != token { Home.tokens[old.token] = nil }
        guard let film else { return (200, json(["ok": true])) }
        let days = [5, 7, 30, 0].contains(b["days"] as? Int ?? -1) ? b["days"] as! Int : 5, until = days > 0 ? now + Double(days) * 86_400_000 : nil
        var one = shares.first { $0.owner == u && $0.film["path"] as? String == film["path"] as? String }
        if let was = one, over(was) { shares.removeAll { $0.id == was.id }; one = nil }
        let had = one, h = one ?? Share()
        if had == nil { serial += 1; h.id = "s\\(serial)"; h.owner = u; h.server = id; h.kind = kind; h.created = now + Double(serial); shares.append(h) }
        if had == nil || !(h.expires == nil || until != nil && h.expires! >= until!) { h.days = days; h.expires = until }
        h.film = film
        for i in items {
            var i = i; let at = h.items.firstIndex { $0["path"] as? String == i["path"] as? String }
            i["n"] = at.map { h.items[$0]["n"]! } ?? h.next; if let at { h.items.remove(at: at) } else { h.next += 1 }
            h.items.append(i)
        }
        return (200, json(["ok": true, "share": mine(h)]))
    }
    static func mine(_ s: Share) -> [String: Any] {
        let l = logins[s.owner + s.server]
        return ["id": s.id, "url": "https://watch.example.com/s?key=" + key(s), "server": s.server, "film": s.film, "days": s.days, "expires": s.expires.map { $0 as Any } ?? NSNull(), "created": s.created, "people": s.guests].merging(l == nil || l!.dead ? ["relogin": true] : [:]) { a, _ in a }
    }
    /// 给打开的人看的：没有服务器的地址、账户，也没有 item、source、file
    static func given(_ s: Share, _ u: String) -> [String: Any] {
        serial += 1; let t = "t-\\(serial)"; if !stubborn { tickets[t] = (s.id, u) }
        let items = s.items.map { i -> [String: Any] in
            var o = i.filter { ["n", "path", "name", "container", "ep", "last", "label", "title"].contains($0.key) }
            o["size"] = i["size"] ?? 0; o["duration"] = i["duration"] ?? 0
            o["subs"] = (i["subs"] as? [[String: Any]] ?? []).enumerated().map { n, x in ["n": n, "ext": x["ext"]!, "lang": x["lang"] ?? "", "name": x["name"] ?? ""] as [String: Any] }
            return o
        }
        return ["id": s.id, "server": s.server, "kind": s.kind, "by": ["name": names[s.owner] ?? "朋友"], "film": s.film, "items": items, "days": s.days, "expires": s.expires.map { $0 as Any } ?? NSNull(), "own": s.owner == u, "key": key(s), "ticket": t]
    }
    /// 取影片：/v1/share/film/<第几条>
    static func film(_ r: URLRequest) async -> Int {
        try? await Task.sleep(nanoseconds: 500_000)
        guard let u = r.url, u.host == "watch.example.com", u.path.hasPrefix("/v1/share/film/"), let n = Int(u.path.split(separator: "/")[3]) else { return 400 }
        if stubborn { return 401 }
        guard let t = tickets[r.value(forHTTPHeaderField: ExternalLoan.header) ?? ""] else { return 401 }
        guard let s = shares.first(where: { $0.id == t.sid }), !over(s), s.owner == t.user || s.who.contains(t.user) else { return 410 }
        return s.items.contains { $0["n"] as? Int == n } ? 206 : 404
    }
}
@MainActor final class ExternalStore {
    static var shared = ExternalStore()
    static let device = ExternalDevice(name: "手机", id: "dev-1", version: "1"), fresh = 600.0
    var servers: [ExternalServer] = [], catalogs: [String: ExternalCatalog] = [:], guests: [String: ExternalTitle] = [:], user: String?, ready = true, model: Films? = Films(), book = ExternalBook()
    var building = false, buildAgain = false, waiting: [CheckedContinuation<Void, Never>] = [], seasons: [String: (at: Date, list: [ExternalEpisode])] = [:], files: [String: [String: ExternalFile]] = [:]
    var opens: [String] = [], opener: @Sendable () async throws -> Void = {}
    func waitReady() async {}
    func review() {}
    func welcome() {}
    func ask() {}
    func put(_ l: [ExternalTitle], _ id: String) async {}
    func server(_ id: String?) -> ExternalServer? { servers.first { $0.id == id } }
    func media<T: Sendable>(_ s: ExternalServer, _ body: @Sendable (EmbyClient) async throws -> T) async throws -> T {
        let h = ExternalHTTP(base: s.base, login: nil, trusted: nil); defer { h.shutdown() }
        return try await body(EmbyClient(kind: s.kind, base: s.base, transport: h, device: Self.device, userId: s.userId, token: "app-token"))
    }
    func client(_ s: ExternalServer) -> EmbyClient { EmbyClient(kind: s.kind, base: s.base, transport: ExternalHTTP(base: s.base, login: nil, trusted: nil), device: Self.device, userId: s.userId, token: ExternalVault.load("u1", s.id)?.token) }
    /// 换了人：先后同 ExternalStore.open(_ uid:)
    func open(_ u: String, keep: Bool = false) {
        ExternalShare.shared.close(); if !keep { servers = []; catalogs = [:] }; seasons = [:]; user = u
        ExternalGifts.shared.begin(u)
        Task { await shelve() }
        if !hasAny { model?.setShelf(ExternalShelf()) } else { model?.setShelf(ExternalShelf.build(given, book: book, english: false)) }
    }
    func signedOut() { ExternalShare.shared.close(); servers = []; catalogs = [:]; ExternalGifts.shared.signedOut(); user = nil; model?.setShelf(ExternalShelf()) }
    func open(_ path: String, name: String) async throws -> Opened {
        guard let s = server(ExternalPath.server(of: path)) else { throw ExternalError.notFound }
        opens.append(path); try await opener()
        let h = ExternalHTTP(base: Backend.watchBase, login: nil, trusted: nil)
        return Opened(http: h, file: ExternalFile(key: "", name: name, container: "mkv"), stream: ExternalStream(url: URL(string: s.base), container: "mkv"), client: EmbyClient(kind: s.kind, base: s.base, transport: h, device: Self.device))
    }
${store}
}
${model.replace('final class Model', 'class Model')}
@MainActor final class Films: Model {
    func setShelf(_ s: ExternalShelf) { shelf = s; refresh() }
    func storedTitle(path: String, seriesPath: String?, fallback: String) -> String { seriesPath.flatMap { seriesMetas[$0]?.title } ?? video(path: path).flatMap { meta($0)?.title } ?? fallback }
}
${fast(plain(drop(gift, 'private extension ExternalSeason {')))}
${fast(plain(drop(share, 'extension ExternalVault {')))}
`, types]);
  // 扩展只能放在最外层
  const text = code('Cuven/External/ExternalText.swift');
  swift.push([null, '', '', `${cut(gift, 'private extension ExternalSeason {').replace('private ', '')}
extension ExternalError {
${cut(text, 'var message: String')}
${cut(text, 'var playbackMessage: String')}
}
extension ExternalStreamSubtitle {
    static let embedded = "${/static let embedded = "([^"]*)"/.exec(code('Cuven/External/EmbyClient+Stream.swift'))?.[1]}"
${cut(code('Cuven/External/EmbyClient+Stream.swift'), 'var isEmbedded: Bool')}
}
/// ExternalText.swift 里说「有加密」的那一句要
enum ExternalDisc { static let locked = "disc: encrypted" }
/// ExternalNaming.swift 里收 WebDAV 的文件夹那一段要
enum WebDAVClient {
${cut(code('Cuven/External/WebDAVClient.swift'), 'struct Entry: Equatable')}
}`]);
};
