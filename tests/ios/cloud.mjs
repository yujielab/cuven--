// Cuven 云端：同意、关掉、换设备恢复、几台设备之间、监控、遥测。
// App 自己的 ExternalCloud、CloudSync 原样编进来跑，两头的后端（保管处 /v1/servers、账户数据 /v1/data）和设备是假的
export default ({ code, cut, ok, swift }) => {
  const cloud = code('Cuven/External/ExternalCloud.swift'), cs = code('Cuven/Core/CloudSync.swift'), st = code('Cuven/Core/Stores.swift'), nt = code('Cuven/Core/NewTitles.swift');
  const nudge = code('Cuven/External/ExternalCloudNudge.swift');
  const xs = code('Cuven/External/ExternalStore.swift'), xp = code('Cuven/External/ExternalPlayback.swift'), views = code('Cuven/UI/ExternalCloudViews.swift');
  const plain = s => s.replace(/@ObservationIgnored |@Observable\n?/g, '').replace(/^import .*$/gm, '').replace(/private(\(set\))? /g, '').replace(/static let shared/g, 'static var shared');

  ok(/trustImages\(\)\s*ExternalCloud\.shared\.serversChanged\(\)/.test(cut(xs, 'func save()')), '名单一存就告诉云端那边');
  ok((cut(xs, 'private func login(').match(/ExternalCloud\.shared\.serversChanged\(\)/g) || []).length === 1, '换了令牌也交');
  ok(/stream\.url\?\.isFileURL != true \{ ExternalCloud\.shared\.played/.test(xp), '放下载好的那一份不算服务器的');
  ok((views.match(/Toggle\(/g) || []).length === 1, '只有一个开关');
  ok(!/Perf\.log|print\(/.test(cloud), '云端这一份什么都不写进诊断');

  const inbox = code('Cuven/UI/WatchInvite.swift'), state = code('Cuven/External/ExternalStore+State.swift');
  ok(/URLQueryItem\(name: "n", value: "1"\), URLQueryItem\(name: "d", value: ExternalCloudAPI\.device\)/.test(inbox) && (inbox.match(/CloudNudge\.shared\.alone\(\)/g) || []).length === 2, '收件箱：报上是哪台设备；断开了、连不上了就不再叫别的设备');
  ok(/CloudNudge\.shared\.clear\(\)/.test(cut(inbox, 'private func clear()')) && /await CloudSync\.shared\.wrote\(\)\s*CloudNudge\.shared\.flush\(\)/.test(cut(inbox, 'private func leave()')), '换了人清掉；退到后台：写完、叫过再断');
  ok(/if wrong == nil, s\.calls, let id/.test(cut(xp, 'private func send(_ event')) && /try await media\(s, body\); CloudNudge\.shared\.tell\(state: s\.id\)/.test(state), '看到哪儿：报上去了才叫别的设备去问那台服务器');

  const prof = code('Cuven/Core/Profile.swift');
  ok(/guard let saved, owner == key else \{ return \}\s*CloudNudge\.shared\.tell\("playback"\)/.test(cut(prof, 'private func flushSettings()')) && /settingsAt = nil\s*Task \{ await refreshSettings/.test(cut(prof, 'func nudged()')), '拖过网络速度：存成了就叫别的设备，那边马上再拉');
  for (const [f, k] of [['Cuven/UI/Player/PlayerSkip.swift', 'autoKey'], ['Cuven/External/ExternalEase.swift', 'key']])
    ok(cut(cs, 'final class CloudSync {').includes((new RegExp(`static let ${k} = ("[a-z_]+")`).exec(code(f)) || [, '?'])[1]), f + '：这一项开关跟到别的设备');

  // 等的时间都缩成百分之一
  const fast = s => s.replace('UInt64(seconds * 1e9)', 'UInt64(seconds * 1e7)').replace('nanoseconds: 200_000_000', 'nanoseconds: 2_000_000').replace(/for: \.seconds\(seconds\)/g, 'for: .seconds(seconds / 100)');
  const sync = plain(cut(cs, 'final class CloudSync {'))
    .replace(/observer = NotificationCenter[\s\S]*?\n        \}\n/, '').replace('var observer: NSObjectProtocol?', '')
    .replace(cut(plain(cs), 'static func read(_ k: String)'), 'static func read(_ k: String) -> PrefEntry? { nil }')
    .replace(cut(plain(cs), 'func appBackground()'), 'func appBackground() async { for n in Array(dirty) { await runNow(n) }; await ExternalCloud.shared.flush() }');
  const stores = (name, list) => list.map(m => plain(cut(cut(st, name), m))).join('\n');

  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalAddress.swift', 'Cuven/External/ExternalKept.swift', 'Cuven/Core/TitleText.swift'], `
    let secretWords = ["nas.example.com", "hunter2", "alice", "沙丘", "/movies/"]
    func leak(_ s: String) -> [String] { secretWords.filter { s.contains($0) } }
    func film(_ p: String, _ pos: Double = 900, at: Double = 0, title: String = "沙丘", series: String? = nil) -> WatchEntry {
        WatchEntry(path: p, name: "a.mkv", title: title, artwork: "https://nas.example.com/x.jpg", position: pos, duration: 7200, updated: Date().addingTimeInterval(at), seriesPath: series)
    }
    let emby = ExternalServer(id: "aaaaaaaa", kind: .emby, name: "家", base: "https://nas.example.com/emby", username: "alice", userId: "u", serverId: "S1", version: "4.10", roots: [ExternalRoot(id: "3", name: "电影", type: "movies")], added: Date(timeIntervalSinceNow: -86400))
    let dav = ExternalServer(id: "bbbbbbbb", kind: .webdav, name: "盘", base: "http://192.168.1.2/dav", username: "alice", added: Date(timeIntervalSinceNow: -86400))
    let pass = ExternalSecret(password: "hunter2", token: "tok-a")

    // ── 没同意以前一个字都不传 ──
    let a = Phone("a"); a.use()
    let store = ExternalStore.shared
    store.servers = [emby, dav]; ExternalVault.save(pass, "u1", emby.id); ExternalVault.save(ExternalSecret(password: "hunter2"), "u1", dav.id)
    store.catalogs[emby.id] = ExternalCatalog(movies: [ExternalMovie(key: "1", title: "沙丘", files: []), ExternalMovie(key: "9", title: "家庭录像", files: [], clip: true)])
    a.sign("u1"); await settle()
    a.model.playback.set(film("ext:bbbbbbbb/x1")); ExternalCloud.shared.filmsChanged()
    ExternalCloud.shared.note(.open, emby.id, since: Date())
    store.save(); CloudSync.shared.touch(.external); await settle()
    ok(!Net.log.contains { $0.path.hasPrefix("/v1/servers") }, "没同意：保管处一次都没去过")
    ok(!Net.log.contains { $0.method == "PUT" && $0.path.hasSuffix("external") }, "也不写账户数据的 external")
    same(ExternalCloud.shared.state.events.count, 0, "没同意不攒遥测")

    // ── 问一次 ──
    Prompt.answer = false
    await ExternalCloud.shared.offer(); await ExternalCloud.shared.offer()
    same(Prompt.asked, 1, "「暂不」以后不再自己弹出来")
    same(await ExternalCloud.shared.consent(), false, "一起看用到时可以再问"); same(Prompt.asked, 2, "问了")
    ok(!Net.log.contains { $0.path.hasPrefix("/v1/servers") }, "说了「暂不」：还是什么都没传")
    Prompt.answer = true; same(store.asks, 0, "没同意：不拿片名去补封面")
    same(await ExternalCloud.shared.consent(), true, "同意"); await settle(); same(store.asks, 1, "同意了：服务器没写编号的那些，封面和字标这就去补")
    same(await ExternalCloud.shared.consent(), true, "同意过了"); same(Prompt.asked, 3, "不再问")
    same(Net.vault["u1"]?.servers.keys.sorted(), [emby.id, dav.id], "现有的服务器都交了"); same(Net.vault["u1"]?.terms, 2, "同意的是第 2 版说明"); same(Net.doc("external")?.terms, 2, "账户数据里也写着")
    let kept = Net.vault["u1"]!.servers[emby.id]!
    ok(kept["password"] as? String == "hunter2" && kept["token"] as? String == "tok-a" && kept["lan"] as? Bool == false, "地址、凭证、挑过的库")
    ok(Net.vault["u1"]!.servers[dav.id]!["lan"] as? Bool == true, "家里的那台：云端不去查")
    var doc = Net.doc("external")
    same(doc?.entries.map(\\.path), ["ext:bbbbbbbb/x1"], "外接影片看到哪儿也交了"); ok(doc?.agreed == true, "同意的那一刻在账户数据里")
    ok(!Net.text("external").contains("nas.example.com"), "账户数据里没有服务器的地址（封面的地址去掉了）")
    ok(!Net.text("progress").contains("ext:"), "progress 里没有外接的"); ok(!Net.text("watchlist").contains("ext:"), "watchlist 里也没有")
    let puts = Net.log.filter { $0.method == "PUT" }.count
    store.save(); await settle(); same(Net.log.filter { $0.method == "PUT" }.count, puts, "没有变的不重交")

    // 片库自己的不进 external，自己拍的不出门
    a.model.playback.set(film("/ram/片库里的.mkv")); a.model.playback.set(film("ext:aaaaaaaa/9", title: "家庭录像")); a.model.playback.set(film("ext:aaaaaaaa/1")); a.model.watchlist.add("ext:aaaaaaaa/1")
    ExternalCloud.shared.filmsChanged(); CloudSync.shared.progressSettled(); await settle()
    doc = Net.doc("external")
    same(doc?.entries.map(\\.path), ["ext:aaaaaaaa/1", "ext:bbbbbbbb/x1"], "没有片库里的，也没有自己拍的"); same(doc?.items.map(\\.key), ["ext:aaaaaaaa/1"], "想看")
    ok(!Net.text("external").contains("家庭录像"), "家庭视频的名字没出去")

    // ── 遥测 ──
    ExternalCloud.shared.note(.play, "ext:aaaaaaaa/1", since: Date(), how: "remux", container: "mkv", video: CloudEvent.video("hvc1.2.4.L153"), audio: "truehd")
    ExternalCloud.shared.note(.open, emby.id, since: Date(), .unsupported("沙丘 /movies/ nas.example.com"))
    ExternalCloud.shared.note(.browse, emby.id, since: Date(), .untrusted("hunter2")); ExternalCloud.shared.note(.browse, emby.id, since: Date(), .cancelled)
    await CloudSync.shared.appBackground(); await settle()
    let told = Net.log.filter { $0.path == "/v1/servers/events" }.map(\\.body).joined()
    same(leak(told), [], "遥测里搜不到片名、地址、用户名、口令"); ok(told.contains("\\"hevc\\"") && told.contains("\\"certificate\\"") && !told.contains("cancelled"), "格式、错误码在；取消了的不算")
    same(ExternalCloud.shared.state.events.count, 0, "发掉的不留")
    Net.down = true
    for _ in 0..<230 { ExternalCloud.shared.note(.browse, emby.id, since: Date()) }
    await settle(); same(ExternalCloud.shared.state.events.count, 200, "发不出去的最多留两百条"); Net.down = false

    // ── 换设备恢复 ──
    let b = Phone("b"); b.use(); let blank = Net.log.count
    b.sign("u1"); await settle()
    same(Net.log[blank...].filter { $0.path.hasPrefix("/v1/servers") }.map { $0.method + $0.path }, ["GET/v1/servers?secrets=1"], "空的新设备：只要一趟，不先说一遍同意、不先问一遍名单")
    same(Prompt.asked, 3, "账户里同意过了：新设备不再问"); ok(ExternalCloud.shared.agreed, "跟着是同意的")
    same(ExternalStore.shared.servers.map(\\.id).sorted(), [emby.id, dav.id], "两台都回来了")
    let back = ExternalStore.shared.servers.first { $0.id == emby.id }!
    ok(back.roots == emby.roots && back.name == "家" && back.base == emby.base, "名字、挑过的库照旧")
    same(ExternalVault.load("u1", emby.id)?.token, "tok-b", "自己登录的，不用别的设备的令牌"); same(EmbyClient.logins, 1, "只登录一次")
    same(b.model.playback.entries.keys.filter { $0.hasPrefix("ext:") }.sorted(), ["ext:aaaaaaaa/1", "ext:bbbbbbbb/x1"], "看到哪儿也回来了"); same(b.model.watchlist.items.map(\\.key), ["ext:aaaaaaaa/1"], "想看也是")
    ok(Net.vault["u1"]!.servers[emby.id]!["token"] as? String == "tok-a", "刚恢复的不又交一遍")
    let calls = Net.log.filter { $0.path.contains("secrets") }.count
    ExternalCloud.shared.state.pulled = 0; ExternalCloud.shared.appActive(); await settle()
    same(Net.log.filter { $0.path.contains("secrets") }.count, calls, "没有变的不再拿带口令的那一份")

    // 保管处记着的是更早的一次同意（这台的钟快一些）：名单照用，只多说一遍
    let b2 = Phone("b2"); Net.vault["u1"]!.consent! -= 5000; b2.use(); let blank2 = Net.log.count; b2.sign("u1"); await settle()
    same(Net.log[blank2...].filter { $0.path.hasPrefix("/v1/servers") }.map { $0.method + $0.path }, ["GET/v1/servers?secrets=1", "PUT/v1/servers"], "再说一遍，不再拿一遍"); same(ExternalStore.shared.servers.count, 2, "照样都回来了")

    // ── 好几台一起恢复 ──
    let c5 = Phone("c5"), five = (0..<5).map { ExternalServer(id: "e000000\\($0)", kind: .emby, name: "第\\($0)台", base: "https://s\\($0).example.com", username: "alice", serverId: "S\\($0)", added: Date(timeIntervalSinceNow: -86400)) }
    let k5 = Phone("k5"); k5.sign("u5"); await settle(); ExternalStore.shared.servers = five; for x in five { ExternalVault.save(pass, "u5", x.id) }
    await ExternalCloud.shared.consent(); await settle(); same(Net.vault["u5"]?.servers.count, 5, "交了五台")
    c5.use(); c5.store.dead = ["e0000000"]; c5.store.pause = 40_000_000; EmbyClient.logins = 0
    c5.sign("u5"); while ExternalStore.shared.servers.isEmpty { try? await Task.sleep(nanoseconds: 500_000) }
    ok(ExternalStore.shared.servers.count == 5 && ExternalCloud.shared.entering.count == 5 && ExternalStore.shared.entered.isEmpty, "五行一起摆出来，还没登录")
    ExternalStore.shared.save(); while ExternalStore.shared.entered.count < 4 { try? await Task.sleep(nanoseconds: 2_000_000) }
    ok(ExternalCloud.shared.isEntering("e0000000"), "四台都好了，连不上的那台还在等：没耽误别的"); await settle()
    same([ExternalStore.shared.most, EmbyClient.logins], [3, 4], "同时最多三台，一台只登录一次"); same(ExternalStore.shared.tries.sorted(), five.map(\\.id), "没有第二次")
    same(ExternalStore.shared.status["e0000000"], .failed(.unreachable), "连不上的写着连不上"); same(ExternalVault.load("u5", "e0000000")?.password, "hunter2", "口令留着，连上了再登录")
    ok(!Net.log.contains { $0.user == "u5" && $0.method == "PUT" && $0.path.hasPrefix("/v1/servers/") && $0.body.contains("tok-c5") }, "各台自己换来的令牌不又交一遍")
    // 登录着的时候人改了密码：听人的，要交
    let d5 = Phone("d5"); d5.store.pause = 40_000_000; d5.sign("u5"); while ExternalStore.shared.servers.isEmpty { try? await Task.sleep(nanoseconds: 500_000) }
    ExternalStore.shared.add(five[1], secret: ExternalSecret(password: "changed", token: "mine")); await settle()
    same(Net.vault["u5"]!.servers["e0000001"]!["password"] as? String, "changed", "正登录着时人改过的：交上去")

    // ── 两台各加一台、各改一处 ──
    b.use()
    let cc = ExternalServer(id: "cccccccc", kind: .jellyfin, name: "丙", base: "https://c.example.com", username: "alice"), dd = ExternalServer(id: "dddddddd", kind: .webdav, name: "丁", base: "https://d.example.com", username: "alice")
    ExternalStore.shared.add(cc, secret: pass); await settle()
    a.use(); ExternalStore.shared.add(dd, secret: pass)
    await settle(); await a.pull(); await b.pull(); await a.pull()
    for p in [a, b] { p.use(); same(ExternalStore.shared.servers.map(\\.id).sorted(), ["aaaaaaaa", "bbbbbbbb", "cccccccc", "dddddddd"], "两台设备都有四台 " + p.name) }
    a.use(); var one = ExternalStore.shared.servers.first { $0.id == emby.id }!; one.name = "新名字"; ExternalStore.shared.update(one); await settle()
    await b.pull()
    same(ExternalStore.shared.servers.first { $0.id == emby.id }?.name, "新名字", "改了名字：跟着改"); same(ExternalVault.load("u1", emby.id)?.token, "tok-b", "登录的那一份不动")

    // 一台加了线路：别的设备跟着有，不拿自己手上旧的又盖回去
    a.use(); let twoLines = [ExternalLine(base: emby.base), ExternalLine(base: "https://spare.example.com", name: "备用")]
    a.store.servers[a.store.servers.firstIndex { $0.id == emby.id }!].lines = twoLines; a.store.save(); await settle(); var linePuts = Net.log.count
    await b.pull(); same(ExternalStore.shared.servers.first { $0.id == emby.id }?.lines, twoLines, "加了线路：跟着有")
    await a.pull(); await b.pull(); same(Net.log[linePuts...].filter { $0.method == "PUT" && $0.path.hasSuffix(emby.id) }.count, 0, "不来回盖")
    a.use(); a.store.servers[a.store.servers.firstIndex { $0.id == emby.id }!].lines = nil; a.store.save(); await settle(); linePuts = Net.log.count
    await b.pull(); await a.pull(); await b.pull(); ok(b.store.servers.first { $0.id == emby.id }?.lines == nil && !Net.log[linePuts...].contains { $0.method == "PUT" && $0.path.hasSuffix(emby.id) }, "删到只剩一条：跟着删")

    // ── 移除 ──
    // 还没说成移除、又要重新说一遍同意的：先拿来的名单里还有它，不能又加回来
    let c6 = Phone("c6"); c6.sign("u1"); await settle(); let back6 = Net.vault["u1"]!
    Net.down = true; c6.store.servers = []; c6.store.save(); await settle(); Net.down = false; ExternalCloud.shared.state.told = false; ExternalCloud.shared.state.opened = 0; c6.store.entered = []
    await c6.pull(); ok(c6.store.servers.isEmpty && c6.store.entered.isEmpty, "没网时移除的：连上了不又冒出来"); Net.vault["u1"] = back6; Net.log.removeAll { $0.method == "DELETE" }; b.use()
    ExternalStore.shared.remove(emby.id); await settle()
    ok(Net.vault["u1"]!.servers[emby.id] == nil && Net.vault["u1"]!.removed[emby.id] != nil, "移除：云端当场删")
    await a.pull(); ok(!ExternalStore.shared.servers.contains { $0.id == emby.id }, "别的设备也移除")
    same(Net.log.filter { $0.method == "DELETE" && $0.path.contains(emby.id) }.count, 1, "跟着移除的不再说一遍")
    var anew = emby; anew.added = Date(); ExternalStore.shared.add(anew, secret: pass); await settle(); await a.pull()
    ok(ExternalStore.shared.servers.contains { $0.id == emby.id } && Net.vault["u1"]!.servers[emby.id] != nil, "移除以后又加回来：留得住")
    await b.pull(); ok(ExternalStore.shared.servers.contains { $0.id == emby.id }, "那一台也回来了")

    // ── 进度：409 合并、墓碑、服务器赢 ──
    a.use(); a.model.playback.set(film("ext:dddddddd/y", 100, at: 1)); ExternalCloud.shared.filmsChanged()
    Net.before = { Net.edit("external") { d in d.entries.append(CloudExternalEntry(film("ext:dddddddd/z", 200, at: 2))) } }
    CloudSync.shared.push(.external); await settle()
    ok(Set(Net.doc("external")!.entries.map(\\.path)).isSuperset(of: ["ext:dddddddd/y", "ext:dddddddd/z"]), "写的时候别处刚改过：两边的都在")
    same(a.model.playback.entries["ext:dddddddd/z"]?.position, 200, "也合进了本机")
    a.model.playback.finish("ext:dddddddd/y"); ExternalCloud.shared.filmsChanged(); CloudSync.shared.push(.external); await settle()
    ok(Net.doc("external")!.removed["ext:dddddddd/y"] != nil, "看完的记一笔")
    Net.edit("external") { d in
        d.entries.removeAll { $0.path == "ext:aaaaaaaa/1" || $0.path == "ext:dddddddd/z" }
        d.entries += [CloudExternalEntry(film("ext:aaaaaaaa/1", 5000, at: 50)), CloudExternalEntry(film("ext:dddddddd/z", 5000, at: 50))]
    }
    a.model.playback.set(film("ext:aaaaaaaa/1", 300, at: 5)); await a.pull()
    same(a.model.playback.entries["ext:aaaaaaaa/1"]?.position, 300, "媒体服务器的：本机已经有的不动"); same(a.model.playback.entries["ext:dddddddd/z"]?.position, 5000, "WebDAV 的：谁新用谁")
    same(Net.doc("external")!.entries.first { $0.path == "ext:aaaaaaaa/1" }?.position, 5000, "云端更新的那一份没被盖掉")
    ok(!Net.text("progress").contains("ext:"), "到最后 progress 里也没有外接的")

    // ── 看不懂的不冲掉 ──
    let saved = Net.data["u1"]!["external"]!
    for bad in [#"{"version":9,"consent":\\#(CloudClock.now + 5),"entries":{"new":1}}"#, #"{"version":1,"entries":[{"path":5}]}"#] {
        Net.data["u1"]!["external"] = (bad, "vx"); a.model.playback.set(film("ext:dddddddd/w", 60)); ExternalCloud.shared.filmsChanged(); await a.pull()
        CloudSync.shared.push(.external); await settle()
        same(Net.data["u1"]!["external"]!.0, bad, "云端那份看不懂：不写"); ok(ExternalCloud.shared.agreed, "也不当成关掉了")
    }
    Net.data["u1"]!["external"] = (saved.0, "vy"); await a.pull()

    // ── 监控、新加入的 ──
    func news(_ keys: [String]) -> [[String: Any]] { keys.map { ["key": $0, "kind": "movie", "tmdb": 100 + Int($0)!, "title": "片" + $0, "year": 2026, "added": CloudClock.now] } }
    NewTitles.on = true
    Net.vault["u1"]!.extra[emby.id] = ["news": news(["1", "2"]), "status": ["state": "down", "since": 1000]]; await a.pull()
    same(NewTitles.log, [], "头一次只记下"); same(ExternalCloud.shared.health[emby.id], CloudHealth(state: "down", since: 1000), "离线、从什么时候起")
    Net.vault["u1"]!.extra[emby.id] = ["news": news(["5", "2", "1"])]; await a.pull(); await a.pull()
    same(NewTitles.log, ["《片5》已上架，现在可以观看。"], "新来的说一次")
    Net.vault["u1"]!.extra[emby.id] = ["news": news(["11", "12", "13", "14"])]; await a.pull()
    same(NewTitles.log.last, "新名字有新的影片".replacingOccurrences(of: "新名字", with: "家"), "多的合成一条"); same(NewTitles.log.count, 2, "只有一条")
    NewTitles.on = false; Net.vault["u1"]!.extra[emby.id] = ["news": news(["21"])]; await a.pull(); same(NewTitles.log.count, 2, "开关关着的不发")
    // 有新加入的：那台最新的一排重读一遍，只读一遍
    a.store.refreshed = []; await a.pull(); same(a.store.refreshed, [], "没有新的：不读")
    Net.vault["u1"]!.extra[emby.id] = ["news": news(["31", "21"])]; ExternalCloud.shared.state.pulled = 0; await ExternalCloud.shared.checkInBackground(); await settle()
    same([a.store.refreshed.count, ExternalCloud.shared.state.fresh?.count ?? 0], [0, 1], "后台看到的：先记着，不在后台读"); a.reopen("u1"); await settle()
    same(a.store.refreshed.filter { $0 == emby.id }.count, 1, "点通知进来：那一排马上重读"); await a.pull(); same(a.store.refreshed.filter { $0 == emby.id }.count, 1, "只读一次")

    // ── 云端说登录不认了、被拦了 ──
    func says(_ state: String, _ since: Int, line: String? = nil) { var h: [String: Any] = ["state": state, "since": since]; h["line"] = line; Net.vault["u1"]!.extra[emby.id] = ["status": h] }
    a.store.looks = []; a.store.answer = nil; let handed = Net.log.count
    says("signin", 5000); await a.pull(); await a.pull()
    same(a.store.looks, [emby.id], "说登录不认了：这台设备自己看一眼，只看一回")
    let proofs = Net.log[handed...].filter { $0.method == "PUT" && $0.path.hasSuffix(emby.id) }.map(\\.body)
    ok(proofs.count == 1 && proofs[0].contains("\\"proved\\":true"), "自己的令牌是好的：交一次让云端用它"); same(ExternalCloud.shared.health[emby.id]?.state, "up", "不算有事")
    ok(Net.log[handed...].filter { $0.path.contains("secrets") }.isEmpty, "不为它去拿口令")
    a.store.answer = .signIn; says("signin", 6000); await a.pull(); await a.pull(); same(a.store.looks.count, 2, "又一次：再看一回，密码也不对就停下等人"); same(ExternalCloud.shared.health[emby.id]?.state, "signin", "照云端说的")
    a.store.answer = .unreachable; says("signin", 7000); await a.pull(); await a.pull(); same(a.store.looks.count, 4, "这会儿没连上：下次再看")
    a.store.answer = .blocked; says("blocked", 8000); await a.pull(); await a.pull(); ok(ExternalCloud.shared.refused == [emby.id] && a.store.looks.count == 5, "这台也被拦：名单里写着")
    ExternalCloud.shared.note(.browse, emby.id, since: Date()); ok(ExternalCloud.shared.refused.isEmpty, "后来连上了：不写了"); await a.pull(); ok(ExternalCloud.shared.refused.isEmpty && ExternalCloud.shared.health[emby.id]?.state == "up", "云端还说着同一次的：不信")
    a.store.answer = nil; says("blocked", 9000); await a.pull(); ok(ExternalCloud.shared.refused.isEmpty && ExternalCloud.shared.health[emby.id]?.state == "up", "只拦云端、不拦手机的：什么都不写")

    // ── 主要的那条不通：云端说哪条还通 ──
    let l1 = ExternalLine(base: "https://one.example.com"), l2 = ExternalLine(base: "https://two.example.com"), l3 = ExternalLine(base: "https://three.example.com")
    a.store.refreshed = []; a.store.status[emby.id] = .failed(.unreachable); says("down", 10_000, line: ExternalPath.hash(l3.base)); await a.pull(); await a.pull()
    same(ExternalCloud.shared.leading([l1, l2, l3], on: emby.id), [l3, l1, l2], "那条先试"); same(a.store.refreshed, [emby.id], "正连不上的：这就再试一次"); same(ExternalCloud.shared.leading([l1, l2], on: emby.id), [l1, l2], "名单里没有它：照旧")
    a.store.status = [:]; says("up", 11_000); await a.pull(); same(ExternalCloud.shared.leading([l1, l2, l3], on: emby.id), [l1, l2, l3], "好了：照旧")

    // ── 几台设备互相叫一声 ──
    /// 收件箱：说还有一台连着；发出来的先记着
    for p in [a, b] { p.nudge.send = { p.said.append($0) }; (p.nudge.calm, p.nudge.gap, p.nudge.rest) = (0.004, 0.03, 0.01) }
    await b.pull(); await a.pull(); a.use(); let there = Net.log.count
    a.model.watchlist.add("/ram/一.mkv"); a.model.watchlist.save(); await settle(); same(a.said, [], "只有自己一台：不说")
    CloudNudge.shared.peers(1); a.model.watchlist.add("/ram/二.mkv"); a.model.watchlist.save(); a.model.playback.set(film("/ram/二.mkv", 100)); CloudSync.shared.progressSettled(); for _ in 0..<500 where a.said.joined().count < 2 { try? await Task.sleep(nanoseconds: 4_000_000) }; await settle()
    same(Set(a.said.joined()), ["watchlist", "progress"], "写上去了哪几份就说哪几份"); ok(there < Net.log.count, "")
    b.use(); var since = Net.log.count; for m in a.said { CloudNudge.shared.heard(m) }; await settle()
    same(Net.log[since...].map { $0.method + $0.path }, ["GET/v1/data?include=watchlist,progress"], "那台只拉这两份，一趟"); ok(b.model.watchlist.items.contains { $0.key == "/ram/二.mkv" } && b.model.playback.entries["/ram/二.mkv"]?.position == 100, "马上有了")
    // 连着叫：隔一会儿才再拉
    since = Net.log.count; for _ in 0..<20 { CloudNudge.shared.heard(["progress"]); try? await Task.sleep(nanoseconds: 1_000_000) }; await settle(); ok(Net.log.count - since <= 3, "连着叫的合成几次")
    // 两边对不齐也不会没完没了地互相叫
    b.model.playback.entries["/ram/三.mkv"] = film("/ram/三.mkv", 7); CloudNudge.shared.peers(1); b.said = []; CloudNudge.shared.heard(["progress"]); await settle()
    ok(Net.text("progress").contains("三"), "本机多的照样补上去"); same(b.said, [], "是别的设备叫来的：写回去不再叫它")
    // 正放着：看到哪儿先不动，关了再拉
    Net.edit2("progress") { $0.replacingOccurrences(of: "\\"position\\":100", with: "\\"position\\":222").replacingOccurrences(of: "\\"updated\\":", with: "\\"updated\\":9") }
    PlayerCoordinator.shared.isOpen = true; since = Net.log.count; CloudNudge.shared.heard(["progress", "state:aaaaaaaa", "watchlist"]); await settle()
    same(Net.log[since...].map(\\.path), ["/v1/data?include=watchlist"], "正放着影片：进度先不动"); same(b.model.playback.entries["/ram/二.mkv"]?.position, 100, "没动")
    PlayerCoordinator.shared.isOpen = false; CloudSync.shared.progressSettled(); await settle(); same(b.model.playback.entries["/ram/二.mkv"]?.position, 222, "关了播放器：拉来"); same(ExternalStore.shared.pulledStates, ["aaaaaaaa"], "那台服务器上看到哪儿：再问一次")
    let speed = ProfileStore.shared.asked; CloudNudge.shared.heard(["playback"]); await settle(); same(ProfileStore.shared.asked, speed + 1, "播放设置变了：网络速度也再拉一次")
    // 比云端新的不会被盖掉
    b.model.playback.set(film("/ram/二.mkv", 333, at: 2e11)); CloudNudge.shared.heard(["progress"]); await settle(); same(b.model.playback.entries["/ram/二.mkv"]?.position, 333, "本机更新的留着")
    // 名单、分享变了：只去问那一样；断开了、换了人：不再说
    since = Net.log.count; b.cloud.quiet = .distantPast; CloudNudge.shared.heard(["servers"]); await settle(); ok(Net.log[since...].contains { $0.path == "/v1/servers" }, "名单变了：马上去拿"); let g0 = ExternalGifts.shared.asked; CloudNudge.shared.heard(["gifts", "不认得的"]); await settle(); same(ExternalGifts.shared.asked, g0 + 1, "朋友分享的变了")
    CloudNudge.shared.peers(1); b.said = []; CloudNudge.shared.tell(state: emby.id); CloudNudge.shared.flush(); same(b.said, [["state:" + emby.id]], "只说编号")
    var px = emby; px.id = "pppppppp"; px.kind = .plex; ExternalStore.shared.servers.append(px); b.said = []; CloudNudge.shared.tell(state: px.id); CloudNudge.shared.flush(); same(b.said, [], "Plex 不进云端：一句都不说"); ExternalStore.shared.servers.removeLast(); b.said = [[]]
    CloudNudge.shared.alone(); CloudNudge.shared.tell("progress"); CloudNudge.shared.flush(); same(b.said.count, 1, "断开了不说")
    b.sync.lastPull = Date().addingTimeInterval(-15); since = Net.log.count; b.sync.appActive(); await settle(); ok(Net.log.count > since, "刚才还有别的设备开着：回到前台离上次十秒就再拉"); CloudNudge.shared.clear(); b.sync.lastPull = Date().addingTimeInterval(-15); since = Net.log.count; b.sync.appActive(); await settle(); same(Net.log.count, since, "只有一台的：照旧一分钟")
    // 刚唤醒、网还没接上：第一次没拉到的不算数，收件箱一连上就再拉，没写成的也补上
    CloudNudge.shared.clear(); b.sync.lastPull = Date().addingTimeInterval(-90); let was = b.sync.lastPull; Net.down = true; b.sync.appActive(); await settle(); same(b.sync.lastPull, was, "没拉到：不记成刚拉过")
    b.model.watchlist.add("/ram/四.mkv"); b.model.watchlist.save(); try? await Task.sleep(nanoseconds: 40_000_000); await settle(); ok(b.sync.dirty.contains(.watchlist), "没网：还欠着"); Net.down = false
    since = Net.log.count; b.sync.reconnected(); await settle(); ok(Net.log[since...].contains { $0.path.hasPrefix("/v1/data?include=watchlist,progress,playback") }, "网回来了：马上整份再拉")
    ok(Net.text("watchlist").contains("四") && b.sync.dirty.isEmpty, "没写成的也写上去了")
    since = Net.log.count; b.sync.reconnected(); await settle(); same(Net.log.count, since, "刚拉到的不重来")
    b.sync.lastPull = Date().addingTimeInterval(-3); since = Net.log.count; b.sync.reconnected(); await settle(); same(Net.log.count, since + 1, "三秒前拉的：那台可能刚写上去，再拉一次")
    b.sync.lastPull = Date().addingTimeInterval(-90); PlayerCoordinator.shared.isOpen = true; since = Net.log.count; b.sync.reconnected(); await settle()
    same(Net.log[since...].map(\\.path), ["/v1/data?include=watchlist,preferences"], "正放着影片：看到哪儿先不动"); PlayerCoordinator.shared.isOpen = false; CloudNudge.shared.clear()
    // 退出登录、换了人：还没回来的那一次不算新的这个人的
    b.sync.lastPull = .distantPast; b.sync.appActive(); ok(b.sync.pulling != nil, "正在拉"); b.sync.appActive(); since = Net.log.count; await settle(); same(Net.log.count, since + 1, "同时又要拉的只去一趟")

    // ── 「继续观看」快捷指令：先等别的设备上看到哪儿合进来 ──
    b.use(); b.model.playback.set(film("/ram/五.mkv", 600, at: -90)); await b.pull(); a.use(); a.model.playback.set(film("/ram/五.mkv", 4800)); await a.pull(); b.use()
    same(b.model.playback.entries["/ram/五.mkv"]?.position, 600, "这台记着的还是十分钟处")
    b.sync.lastPull = Date().addingTimeInterval(-60); await b.sync.caughtUp(within: 2); same(b.model.playback.entries["/ram/五.mkv"]?.position, 4800, "等完就是另一台上看到的那儿"); await settle()
    since = Net.log.count; var from0 = Date(); await b.sync.caughtUp(within: 2); ok(Net.log.count == since && Date().timeIntervalSince(from0) < 0.04, "刚拉过：不再拉、不等")
    b.sync.lastPull = .distantPast; Net.down = true; from0 = Date(); await b.sync.caughtUp(within: 0.2); ok((0.15...1).contains(Date().timeIntervalSince(from0)), "拉不到：到点就放"); Net.down = false; await b.sync.caughtUp(within: 5); ok(Date().timeIntervalSince(b.sync.lastPull) < 5, "网接上了：再试就拉到了"); await settle()
    NetworkAuto.shared.offline = true; b.sync.lastPull = .distantPast; from0 = Date(); await b.sync.caughtUp(within: 2); ok(Date().timeIntervalSince(from0) < 0.04, "没有网：不等"); NetworkAuto.shared.offline = false

    // ── 等多久才写上去 ──
    func waits(_ n: CloudSync.Name) async -> Bool { try? await Task.sleep(nanoseconds: 150_000_000); defer { b.sync.timers[n]?.cancel(); b.sync.timers[n] = nil }; return b.sync.timers[n] != nil }
    b.sync.touch(.progress); same(await waits(.progress), false, "没在放片时清掉的：两秒就写")
    PlayerCoordinator.shared.isOpen = true; b.sync.touch(.progress); same(await waits(.progress), true, "放着时：一分钟一次"); PlayerCoordinator.shared.isOpen = false
    b.cloud.agreed = true; func outside() { ExternalCloud.shared.filmsChanged() }
    b.model.playback.set(film("ext:aaaaaaaa/77", 100)); outside(); same(await waits(.external), true, "外接的看到哪儿变了（多半是别的设备在放）：一分钟一次")
    b.model.watchlist.add("ext:aaaaaaaa/77"); outside(); same(await waits(.external), false, "外接的加「想看」：两秒就写")
    b.model.playback.set(film("ext:aaaaaaaa/77", 200)); outside(); b.model.playback.finish("ext:aaaaaaaa/77"); outside(); same(await waits(.external), false, "刚变过、又清掉的：不跟着等一分钟")
    b.model.watchlist.items.removeAll { $0.key == "ext:aaaaaaaa/77" }; outside(); await settle(); await settle()
    a.use()

    // ── 没网时关掉 ──
    Net.down = true
    await ExternalCloud.shared.withdraw(); await settle()
    ok(!ExternalCloud.shared.agreed && Net.vault["u1"]!.servers.count > 0, "没网：本机先停")
    let from = Net.log.count
    Net.down = false
    a.reopen("u1"); ExternalStore.shared.save(); await settle(); CloudSync.shared.touch(.external); await settle()
    ok(Net.vault["u1"]!.servers.isEmpty && Net.vault["u1"]!.consent == nil && Net.vault["u1"]!.withdrawn != nil, "重开 App、有网了：接着删")
    doc = Net.doc("external"); ok(doc!.entries.isEmpty && doc!.items.isEmpty && doc!.withdrawn != nil && doc!.consent == nil, "账户数据里也是空的")
    same(leak(Net.log[from...].filter { $0.method != "GET" }.map { $0.path + $0.body }.joined()), [], "关掉以后什么都没再传")
    let n = Prompt.asked; await ExternalCloud.shared.offer(); same(Prompt.asked, n, "关掉的不再自己弹")
    ok(ExternalStore.shared.servers.count == 4 && a.model.playback.entries.count > 3, "这台设备上的都还在")
    await b.pull(); ok(!ExternalCloud.shared.agreed, "别的设备跟着停"); ExternalStore.shared.save(); await settle(); ok(Net.vault["u1"]!.servers.isEmpty, "也不往上传")

    // ── 没网时关掉，别的设备后来又打开了：后来的算数 ──
    await b.pull(); await ExternalCloud.shared.turnOn(); await settle(); same(Net.vault["u1"]!.servers.count, 4, "又打开：重新交")
    await a.pull(); ok(ExternalCloud.shared.agreed, "这台也跟着开")
    Net.down = true; await ExternalCloud.shared.withdraw(); await settle(); Net.down = false
    b.use(); try? await Task.sleep(nanoseconds: 5_000_000)
    await ExternalCloud.shared.withdraw(); await settle(); await ExternalCloud.shared.turnOn(); await settle(); same(Net.vault["u1"]!.servers.count, 4, "那台关了又开")
    a.reopen("u1"); await settle(); await a.pull()
    same(Net.vault["u1"]!.servers.count, 4, "晚到的「删掉」不删后来又同意的"); ok(ExternalCloud.shared.agreed, "跟着那边的")

    // ── 正在交的时候关掉：晚到的那一份不会留在云端 ──
    Net.slow = true
    ExternalStore.shared.servers[0].name = "改"; ExternalStore.shared.save(); try? await Task.sleep(nanoseconds: 40_000_000)
    await ExternalCloud.shared.withdraw(); Net.slow = false; await settle()
    ok(Net.vault["u1"]!.servers.isEmpty, "先等手上那个做完再删")

    // ── 换账户 ──
    await ExternalCloud.shared.turnOn(); await settle()
    ExternalCloud.shared.note(.open, emby.id, since: Date()); same(ExternalCloud.shared.state.events.count, 1, "攒着一条")
    a.sign("u2"); await settle()
    ok(!ExternalCloud.shared.agreed && ExternalCloud.shared.state.events.isEmpty && ExternalCloud.shared.health.isEmpty, "上一个人的同意、没发完的不带过来")
    ExternalStore.shared.add(dd, secret: pass); await settle()
    ok(Net.vault["u2"] == nil && Net.data["u2"]?["external"] == nil, "另一个人没同意：什么都没交"); ok(!Net.log.contains { $0.user == "u2" && !leak($0.body).isEmpty }, "上一个人的东西没有用这个人的名义传")
    a.sign("u1"); await settle(); ok(ExternalCloud.shared.agreed && ExternalCloud.shared.state.events.count <= 1, "回来还是同意的")

    // ── 后台没上线 ──
    let e = Phone("e"); e.use(); Net.missing = true; Net.log = []
    e.sign("u3"); await settle(); ExternalStore.shared.add(dd, secret: pass); await ExternalCloud.shared.turnOn(); await settle()
    ok(ExternalCloud.shared.agreed, "404：照常当成同意了"); let m = Net.log.count
    for _ in 0..<5 { ExternalStore.shared.save(); ExternalCloud.shared.appActive(); await settle() }
    ok(Net.log.count - m <= 1, "过一阵再试，不一直敲"); Net.missing = false
    ExternalCloud.shared.quiet = .distantPast; ExternalCloud.shared.appActive(); await settle(); same(Net.vault["u3"]?.servers.count, 1, "上线了：补上")

    // ── 设备的钟不准：先后不靠它 ──
    let f = Phone("f"), g = Phone("g"), hour: Int64 = 3_600_000
    for skew in [-hour, 0, hour] {
        let u = "k\\(skew)", what = " 钟差 \\(skew / hour) 小时"
        Net.skew = skew
        for p in [f, g] { p.model.playback.entries = [:]; p.store.lists = [:]; p.store.servers = [] ; p.sign(u); await settle() }
        f.use(); ExternalStore.shared.add(dd, secret: pass); await ExternalCloud.shared.turnOn(); await settle(); await g.pull()
        ok(ExternalCloud.shared.agreed && Net.vault[u]!.servers.count == 1, "两台都开着" + what)
        // 一台关了，马上又开
        f.use(); await ExternalCloud.shared.withdraw(); await settle(); await ExternalCloud.shared.turnOn(); await settle()
        ok(ExternalCloud.shared.agreed && Net.vault[u]!.consent != nil && Net.vault[u]!.servers.count == 1, "关了马上又开：开得了" + what)
        await g.pull(); ok(ExternalCloud.shared.agreed && ExternalCloud.shared.state.told, "另一台跟着，也说过了" + what)
        // 只有另一台上才有的：云端清空过，它要重新交
        ExternalStore.shared.add(cc, secret: pass); await settle()
        f.use(); await ExternalCloud.shared.withdraw(); await settle(); await ExternalCloud.shared.turnOn(); await settle(); await g.pull()
        same(Net.vault[u]!.servers.count, 2, "别处关了又开：只有这台才有的重新交" + what)
        // 后台替 TA 清掉的（账户数据里没有记）：两台都停，也不会互相又打开
        Net.vault[u] = Net.Vault(withdrawn: max(CloudClock.now + skew, Net.vault[u]!.consent! + 1))
        await g.pull(); ok(!ExternalCloud.shared.agreed, "后台清掉的：这台停" + what)
        await f.pull(); ok(!ExternalCloud.shared.agreed, "那台也停" + what); await g.pull()
        ok(!ExternalCloud.shared.agreed && Net.vault[u]!.consent == nil && Net.vault[u]!.servers.isEmpty, "没有又打开" + what)
        // 没网时点的同意，后来在别处关掉了：点得早，不算
        f.use(); await ExternalCloud.shared.turnOn(); await settle(); await g.pull(); ok(ExternalCloud.shared.agreed, "又开了" + what)
        f.use(); await ExternalCloud.shared.withdraw(); await settle()
        Net.down = true; await ExternalCloud.shared.turnOn(); await settle(); Net.down = false
        ExternalCloud.shared.state.tapped! -= 1200
        Net.vault[u]!.withdrawn = CloudClock.now + skew - 600_000
        await f.pull(); ok(!ExternalCloud.shared.agreed && Net.vault[u]!.consent == nil, "没网时点的、后来在别处关掉了：不算" + what)
        // 没网时点的，在关掉以后：算
        Net.down = true; await ExternalCloud.shared.turnOn(); await settle(); Net.down = false
        ExternalCloud.shared.state.tapped! -= 1200
        Net.vault[u]!.withdrawn = CloudClock.now + skew - 1_800_000
        await f.pull(); ok(ExternalCloud.shared.agreed && Net.vault[u]!.consent != nil, "没网时点的、比关掉晚：算" + what)
    }
    Net.skew = 0
    // 关掉的那台没说成，也再没打开过：别的设备过一阵替它删
    let h = "k\\(hour)"
    f.use(); await ExternalCloud.shared.withdraw(); await settle(); await ExternalCloud.shared.turnOn(); await settle(); await g.pull(); await g.pull()
    f.use(); Net.missing = true; await ExternalCloud.shared.withdraw(); await settle(); Net.missing = false
    await g.pull(); ok(!ExternalCloud.shared.agreed && Net.vault[h]!.consent != nil, "云端还开着，这台知道关掉了")
    await g.pull(); ok(Net.vault[h]!.consent != nil && ExternalCloud.shared.state.sweep != nil, "先等一阵：那台也许正要说")
    ExternalCloud.shared.state.sweep! -= 700; await g.pull()
    ok(Net.vault[h]!.consent == nil && Net.vault[h]!.servers.isEmpty && ExternalCloud.shared.state.erase == nil, "替它删掉了")
    await f.pull(); ok(!ExternalCloud.shared.agreed && ExternalCloud.shared.state.erase == nil, "那台回来：没有别的事")
    // 账户里有新的同意，点的那台还没告诉云端：等它，不替 TA 关掉
    let k = "k\\(hour)"
    f.use(); await ExternalCloud.shared.withdraw(); await settle(); await g.pull()
    Net.vault[k]!.withdrawn! -= 7
    Net.data[k]!["external"] = (String(decoding: try! JSONEncoder().encode(ExternalDoc(consent: Net.vault[k]!.withdrawn! + 60_000, withdrawn: 5, terms: 2)), as: UTF8.self), "vz")
    await g.pull(); ok(ExternalCloud.shared.agreed && Net.vault[k]!.consent == nil && Net.doc("external", k)!.agreed, "点的那台还没说：先等着")
    Net.vault[k]!.consent = CloudClock.now; await g.pull(); ok(ExternalCloud.shared.state.told && Net.vault[k]!.servers.count == 2, "它说了：接着交")
    e.use()

    // ── 口令不对的：加进来，只试一次 ──
    Net.vault["u3"]!.servers["ffffffff"] = ["id": "ffffffff", "kind": "emby", "name": "己", "base": "https://f.example.com", "username": "alice", "password": "wrong", "updated": CloudClock.now, "lan": false]
    EmbyClient.logins = 0; ExternalCloud.shared.state.opened = 0; await e.pull(); await e.pull()
    ok(ExternalStore.shared.servers.contains { $0.id == "ffffffff" } && ExternalVault.load("u3", "ffffffff")?.stale == true, "收进名单，等人重新输"); same(EmbyClient.logins, 1, "不反复试")
    same(Net.vault["u3"]!.servers["ffffffff"]!["password"] as? String, "wrong", "坏口令的这一台不往上交")
    // 在别的设备上用代码登录的：没有密码，收进名单等人自己登录，不拿空的去试
    Net.vault["u3"]!.servers["abababab"] = ["id": "abababab", "kind": "jellyfin", "name": "庚", "base": "https://g.example.com", "username": "alice", "updated": CloudClock.now, "lan": false]
    EmbyClient.logins = 0; ExternalCloud.shared.state.opened = 0; await e.pull(); await e.pull()
    ok(ExternalStore.shared.servers.contains { $0.id == "abababab" } && ExternalVault.load("u3", "abababab") == ExternalSecret(stale: true), "代码登录的：收进名单，等人登录"); same(EmbyClient.logins, 0, "一次都不试")
    ExternalStore.shared.add(ExternalStore.shared.servers.first { $0.id == "abababab" }!, secret: ExternalSecret(password: nil, token: "tok-code")); await settle()
    ok(Net.vault["u3"]!.servers["abababab"]!["token"] as? String == "tok-code" && Net.vault["u3"]!.servers["abababab"]!["password"] == nil, "登录好了：只有令牌")
    ExternalStore.shared.servers.removeAll { $0.id == "abababab" }; ExternalStore.shared.save(); await settle()

    // ── 分享要用到的几处（ExternalShare、ExternalGifts 自己在 share.mjs 里跑）──
    let w = Phone("w"), x = Phone("x"), share = ExternalShare.shared, friend = "ext:eeeeeeee/5"
    w.sign("u7"); await settle(); ExternalStore.shared.add(emby, secret: pass); await settle()
    same(await ExternalCloud.shared.confirmed(), false, "没同意过：不能交"); ok(!Net.log.contains { $0.user == "u7" && $0.path.hasPrefix("/v1/servers") }, "也没去问")
    let asked = ExternalGifts.shared.asked; ExternalCloud.shared.appActive(); same(ExternalGifts.shared.asked, asked + 1, "回到前台：没同意过的也看看朋友分享的")
    Prompt.answer = true; let tap = Task { await ExternalCloud.shared.consent() }; _ = await tap.value
    same(await ExternalCloud.shared.confirmed(), true, "刚点的同意还在路上：等它记下"); ok(Net.vault["u7"]?.consent != nil, "云端记着了"); await settle()
    var many = Net.log.count; same(await ExternalCloud.shared.confirmed(), true, "记着的"); same(Net.log.count, many, "不再说一遍")
    Net.vault["u7"]!.consent = nil; same(await ExternalCloud.shared.confirmed(again: true), true, "它说没记着：再告诉它一次"); ok(Net.vault["u7"]?.consent != nil, "又记着了"); await settle()
    Net.down = true; same(await ExternalCloud.shared.confirmed(again: true), false, "说不成：过一会儿就不等了"); Net.down = false; await w.pull(); same(await ExternalCloud.shared.confirmed(), true, "有网了：补上")
    // 服务器不认分享用的那个登录了
    same(share.relogins, [], "平时不登录"); Net.vault["u7"]!.extra[emby.id] = ["relogin": true]; await w.pull(); same(share.relogins, [emby.id], "云端说要重新登录：叫它登录一次"); Net.vault["u7"]!.extra = [:]
    // 朋友分享来的：看到哪儿、想看也跟着账户走
    w.model.playback.set(film(friend, title: "朋友的")); ExternalCloud.shared.filmsChanged(); CloudSync.shared.push(.external); await settle()
    ok(!Net.text("external", "u7").contains(friend), "没有这台服务器、也不是分享来的：不交")
    share.gifts = [friend]; w.model.playback.set(film(friend, 1200, title: "朋友的")); w.model.watchlist.add(friend); ExternalCloud.shared.filmsChanged(); CloudSync.shared.push(.external); await settle()
    ok(Net.doc("external", "u7")?.entries.map(\\.path) == [friend] && Net.doc("external", "u7")?.items.map(\\.key) == [friend], "分享来的：交")
    share.gifts = []; w.model.playback.set(film("ext:aaaaaaaa/tv", series: "ext:aaaaaaaa/tv/1/1")); ExternalCloud.shared.filmsChanged(); CloudSync.shared.push(.external); await settle()
    ok(Net.doc("external", "u7")?.entries.contains { $0.path == friend } == true, "这会儿过期、藏起来了：云端记着的进度不丢"); same(w.model.playback.entries[friend]?.position, 1200, "本机的也还在")
    // 移除了的 Plex：重开 App 以后分不出它是哪种了，再清掉它上面的进度也不往云端记
    w.model.playback.set(film("ext:pppppppp/77")); w.reopen("u7"); await settle(); w.model.playback.finish("ext:pppppppp/77"); ExternalCloud.shared.filmsChanged(); CloudSync.shared.push(.external); await settle()
    ok(!Net.text("external", "u7").contains("pppppppp"), "移除了的 Plex：一个字都不进云端"); w.model.playback.finish("ext:aaaaaaaa/tv"); ExternalCloud.shared.filmsChanged(); CloudSync.shared.push(.external); await settle()
    ok(Net.doc("external", "u7")?.removed["ext:aaaaaaaa/tv"] != nil, "别的照样记着是拿掉的")
    // 关掉：上面的分享都停了
    x.sign("u7"); await settle(); ok(ExternalCloud.shared.agreed, "另一台跟着是同意的"); share.withdrawals = 0
    w.use(); await ExternalCloud.shared.withdraw(); await settle(); same(share.withdrawals, 1, "关掉云端：分享跟着停"); await x.pull(); same(share.withdrawals, 2, "别的设备知道了：也停"); same(await ExternalCloud.shared.confirmed(), false, "关掉以后：不能交")

    // ── 同意的是以前那一版说明：那时说好的照旧，只有影片列表那一样要在新的一版上点过头 ──
    /// 装着老版本时同意过的：这台记着，账户里、保管处也记着
    func before(_ p: Phone, _ u: String, at: Int64, _ servers: [ExternalServer]) {
        p.use(); var st = ExternalCloud.State(); (st.consent, st.asked, st.told) = (at, true, true)
        p.defaults.set(try! JSONEncoder().encode(st), forKey: "cuven.external.cloud." + u); p.store.servers = servers
        Net.data[u] = ["external": (String(decoding: try! JSONEncoder().encode(ExternalDoc(consent: at)), as: UTF8.self), "v-old")]
        Net.vault[u] = Net.Vault(consent: at, terms: 1)
        for s in servers { ExternalVault.save(pass, u, s.id); Net.vault[u]!.servers[s.id] = ["kind": s.kind.rawValue, "name": s.name, "base": s.base, "username": "alice", "password": "hunter2", "updated": CloudClock.ms(s.added)] }
        p.keys["external-cloud-" + u] = try! JSONEncoder().encode(Dictionary(uniqueKeysWithValues: servers.map { ($0.id, ExternalCloud.Mark(content: CloudServer($0, pass).mark, at: CloudClock.ms($0.added), sent: true)) }))
    }
    /// 保管处那几台各是什么时候交的
    func handedAt(_ u: String) -> [String: Int64] { (Net.vault[u]?.servers ?? [:]).mapValues { ($0["updated"] as! NSNumber).int64Value } }
    let past = CloudClock.now - 1_000_000, y = Phone("y"), z = Phone("z"), pool = ExternalPool.shared; before(y, "u8", at: past, [emby, dav]); before(z, "u8", at: past, [emby, dav]); let first = handedAt("u8")
    Net.log = []; Prompt.asked = 0; Prompt.answer = false; y.sign("u8"); await settle()
    ok(ExternalCloud.shared.agreed && !ExternalCloud.shared.pools, "以前那一版：还是同意着的，影片列表那一样没有"); same(Prompt.asked, 0, "更新了 App 不马上弹")
    y.model.playback.set(film("ext:bbbbbbbb/x1", 4000)); ExternalCloud.shared.filmsChanged(); ExternalCloud.shared.note(.open, emby.id, since: Date()); CloudSync.shared.push(.external); await CloudSync.shared.appBackground(); await settle()
    ok(Net.doc("external", "u8")?.entries.map(\\.path) == ["ext:bbbbbbbb/x1"] && Net.log.contains { $0.path == "/v1/servers/events" }, "看到哪儿、遥测照旧交，没有断"); ok(Net.doc("external", "u8")?.terms == nil && Net.vault["u8"]?.terms == 1, "没有替 TA 写成新的一版")
    same(await ExternalCloud.shared.consent(), true, "一起看、分享用到时不用再问"); same(await ExternalCloud.shared.confirmed(again: true), true, "再说一次也还是第 1 版"); same([Prompt.asked, Net.vault["u8"]!.terms ?? 0], [0, 1], "没弹")
    // 「暂不」、往下滑收掉：什么都不停、不删，也不再自己弹
    await ExternalCloud.shared.offer(); same(Prompt.asked, 1, "打开那一页：问一次新的一版")
    await ExternalCloud.shared.offer(); await y.pull(); await ExternalCloud.shared.offer(); y.reopen("u8"); await settle(); await ExternalCloud.shared.offer(); same(Prompt.asked, 1, "说了「暂不」：不再自己弹")
    ok(ExternalCloud.shared.agreed && !ExternalCloud.shared.pools && Net.vault["u8"]!.consent != nil && handedAt("u8") == first && share.withdrawals == 2, "开关还开着，云端的、分享都没动")
    // 要用快速添加：再给看一次，点了就升到新的一版
    await ExternalCloud.shared.turnOn(); same(Prompt.asked, 2, "自己点开的：再给看"); ok(!ExternalCloud.shared.pools && ExternalCloud.shared.agreed, "还是「暂不」"); let starts = pool.starts
    Prompt.answer = true; await ExternalCloud.shared.turnOn(); ok(ExternalCloud.shared.pools, "点了「同意」：马上就有"); await settle()
    same([Net.vault["u8"]!.terms ?? 0, Net.doc("external", "u8")?.terms ?? 0, pool.starts - starts], [2, 2, 1], "告诉了保管处，写进了账户，影片列表那一份跟着开")
    ok(Net.doc("external", "u8")?.consent == past && handedAt("u8") == first, "还是那一次同意：服务器不用重交"); await ExternalCloud.shared.turnOn(); same(Prompt.asked, 3, "同意过了不再问")
    // 别的设备：跟着账户里的
    z.sign("u8"); await settle(); ok(ExternalCloud.shared.pools && Prompt.asked == 3, "别的设备跟着，不再问"); let x8 = Phone("x8"); x8.sign("u8"); await settle(); ok(ExternalCloud.shared.pools, "新设备也是"); same(pool.filled.last, emby.id, "恢复的那台：影片列表也拿一份")
    // 老版本的 App 重写账户里那一份，丢了是哪一版：同意过的这台不受影响，补回去
    z.use(); var olds = Net.doc("external", "u8")!; olds.terms = nil; Net.data["u8"]!["external"] = (String(decoding: try! JSONEncoder().encode(olds), as: UTF8.self), "v-o1")
    await z.pull(); ok(ExternalCloud.shared.pools, "老版本写过：还是新的一版"); same(Net.doc("external", "u8")?.terms, 2, "补回去了"); z.reopen("u8"); await settle(); ok(ExternalCloud.shared.pools, "重开也是")
    // 老版本上关掉、又打开：那次同意的是以前那一版
    let stops = pool.stops, off = CloudClock.now + 5
    Net.vault["u8"] = Net.Vault(consent: off + 10, terms: 1); Net.data["u8"]!["external"] = (String(decoding: try! JSONEncoder().encode(ExternalDoc(consent: off + 10, withdrawn: off)), as: UTF8.self), "v-o2")
    await z.pull(); ok(ExternalCloud.shared.agreed && !ExternalCloud.shared.pools && pool.stops > stops, "关掉过又在老版本上打开的：影片列表停下来，别的照旧")
    await ExternalCloud.shared.offer(); await settle(); ok(Prompt.asked == 4 && ExternalCloud.shared.pools && Net.vault["u8"]!.terms == 2, "再问一次，点了就是")
    // 关掉：以前那一版的也全部删掉
    let q = Phone("q"); before(q, "u9", at: past, [emby]); q.sign("u9"); await settle(); await ExternalCloud.shared.withdraw(); await settle()
    ok(!ExternalCloud.shared.agreed && Net.vault["u9"]!.servers.isEmpty && Net.vault["u9"]!.consent == nil && Net.doc("external", "u9")!.withdrawn != nil, "以前那一版上同意的，关得掉、删得干净")
    // 没同意过的只问一次，点了就是新的一版；房间服务还没换新的：照它认得的说，别的照常能用
    let r8 = Phone("r"); Net.old = true; r8.sign("u10"); await settle(); ExternalStore.shared.add(emby, secret: pass); Prompt.asked = 0; await ExternalCloud.shared.offer(); await settle(); await ExternalCloud.shared.offer(); same(Prompt.asked, 1, "只问一次")
    ok(ExternalCloud.shared.pools && Net.vault["u10"]?.terms == 1 && Net.vault["u10"]?.servers.count == 1 && ExternalCloud.shared.holds(emby.id), "后台是老的：服务器照样交得上去"); Net.old = false
    same(await ExternalCloud.shared.confirmed(again: true), true, "换了新的，再说一次"); same(Net.vault["u10"]?.terms, 2, "这回是第 2 版")
    // 以后说明又出新的一版：以前那几样照旧能用，新的一版只问一次；后台还不认得它的，照它认得的最新的说
    ExternalCloud.version = 3; r8.reopen("u10"); await settle(); ok(ExternalCloud.shared.agreed && ExternalCloud.shared.pools, "说明出了第 3 版：同意过第 2 版的，快速添加没有停")
    Prompt.asked = 0; Prompt.answer = false; await ExternalCloud.shared.offer(); await ExternalCloud.shared.offer(); same(Prompt.asked, 1, "新的一版问一次"); ok(ExternalCloud.shared.pools, "说了「暂不」：还是没有停")
    ExternalCloud.shared.state.passed = nil; Prompt.answer = true; await ExternalCloud.shared.offer(); await settle(); same([Net.doc("external", "u10")?.terms ?? 0, Net.vault["u10"]?.terms ?? 0], [3, 2], "同意了第 3 版；后台只认到第 2 版：说第 2 版"); ok(ExternalCloud.shared.pools, "照样能用")
    ExternalCloud.version = 2
  `, `
struct WatchEntry: Equatable { var path: String, name: String, title: String, subtitle: String? = nil, artwork: String? = nil, position: Double, duration: Double, updated: Date, seriesPath: String? = nil, episode: Int? = nil, queued: Bool? = nil, hidden: Bool? = nil, hiddenAt: Int64? = nil
    var fraction: Double { duration > 0 ? position / duration : 0 } }
struct WatchItem: Codable, Hashable { enum Kind: String, Codable { case movie, series }; var key: String, kind: Kind, added: Date }
enum DemoData { static let enabled = false }
enum Hardening { static let blocksNetwork = false }
enum Backend { static let watchBase = "" }
struct RequestStatus { ${cut(code('Cuven/Core/Requests.swift'), 'static func key(src: String')} }
/// 一台设备：自己的钥匙串、UserDefaults、名单、进度
@MainActor final class Phone {
    let name: String, model = AppModel(), defaults = UserDefaults(), store = ExternalStore()
    var keys: [String: Data] = [:], secrets: [String: ExternalSecret] = [:], cloud = ExternalCloud(), sync = CloudSync(), nudge = CloudNudge(), said: [[String]] = []
    nonisolated(unsafe) static var now: Phone!
    init(_ n: String) { name = n }
    func use() { Phone.now = self; UserDefaults.standard = defaults; ExternalStore.shared = store; ExternalCloud.shared = cloud; CloudSync.shared = sync; CloudNudge.shared = nudge }
    func sign(_ u: String) {
        use(); CloudSync.shared.signedOut(); store.switchTo(u)
        if sync.model == nil { sync.model = model; cloud.send = Net.servers }
        sync.signedIn(u)
    }
    /// 杀掉重开：内存里的都没了
    func reopen(_ u: String) { sync.signedOut(); cloud = ExternalCloud(); sync = CloudSync(); sign(u) }
    func pull() async { use(); cloud.state.pulled = 0; cloud.state.opened = 0; cloud.quiet = .distantPast; sync.lastPull = .distantPast; sync.appActive(); await settle() }
}
/// 等到什么都不在做了
@MainActor static func settle() async {
    var calm = 0
    for _ in 0..<2000 where calm < 12 {
        try? await Task.sleep(nanoseconds: 4_000_000)
        let c = ExternalCloud.shared, s = CloudSync.shared
        calm = c.running == nil && c.entering.isEmpty && !c.waking && s.busy.isEmpty && Net.flying == 0 && CloudNudge.shared.pulling == nil && CloudNudge.shared.sending == nil ? calm + 1 : 0
    }
}
final class UserDefaults { nonisolated(unsafe) static var standard = UserDefaults(); var all: [String: Any] = [:]
    func data(forKey k: String) -> Data? { all[k] as? Data }; func string(forKey k: String) -> String? { all[k] as? String }; func object(forKey k: String) -> Any? { all[k] }
    func set(_ v: Any?, forKey k: String) { all[k] = v }; func removeObject(forKey k: String) { all[k] = nil } }
enum Keychain { static func get(account: String) -> Data? { MainActor.assumeIsolated { Phone.now.keys[account] } }; static func set(_ d: Data, account: String) -> Bool { MainActor.assumeIsolated { Phone.now.keys[account] = d }; return true }; static func delete(account: String) { MainActor.assumeIsolated { Phone.now.keys[account] = nil } } }
@MainActor enum ExternalVault { static func load(_ u: String, _ id: String) -> ExternalSecret? { Phone.now.secrets[u + id] }; static func save(_ s: ExternalSecret, _ u: String, _ id: String) { Phone.now.secrets[u + id] = s } }
enum DiskCache { static func load<T>(_ t: T.Type, _ n: String) -> T? { nil } }
@MainActor enum Prompt { static var answer = true, asked = 0 }
@MainActor enum ExternalCloudPrompt { static func ask() async -> Bool? { Prompt.asked += 1; return Prompt.answer } }
struct Path { enum K { case wifi, cellular }; var kind = K.wifi }
@MainActor final class NetworkAuto { static let shared = NetworkAuto(); var currentPath: Path? = Path(), offline = false }
final class ExternalHTTP { init(server: ExternalServer, secret: ExternalSecret) {}; func shutdown() {}; func send(_ r: URLRequest, limit: Int) async throws -> Int { 0 } }
struct RemuxAudioTrack { var codec: String }
struct FilmIndex { var audio: [RemuxAudioTrack] }
struct ExternalFilm { enum Film { case remux, engine; var index: FilmIndex? { nil } }; struct Reel { var film: Film }; struct V { var codecs: String? }; var reel: Reel, isHLS: Bool, video: V }
struct EmbyClient {
    nonisolated(unsafe) static var logins = 0
    init(kind: ExternalKind, base: String, transport: ExternalHTTP, device: Int) {}
    func signIn(username: String, password: String) async throws -> (userId: String, token: String, policy: ExternalPolicy?) {
        Self.logins += 1; try await Task.sleep(nanoseconds: 1_000_000)
        guard password == "hunter2" else { throw ExternalError.signIn }
        return ("u", "tok-" + (await Phone.now.name), nil)
    }
}
@MainActor final class ExternalStore {
    static var shared = ExternalStore(); static let device = 0
    enum Status: Equatable { case idle, syncing, failed(ExternalError) }
    var servers: [ExternalServer] = [], status: [String: Status] = [:], catalogs: [String: ExternalCatalog] = [:], user: String?, lists: [String: [ExternalServer]] = [:]
    var reachable: [ExternalServer] { servers.filter { $0.kind.isMediaServer } }
    func switchTo(_ u: String) { if let user, user != u { lists[user] = servers; servers = lists[u] ?? [] }; user = u }
    func save() { ExternalCloud.shared.serversChanged() }
    var asks = 0
    func waitReady() async {}
    var refreshed: [String] = [], rerouted: [String: Date] = [:], looks: [String] = [], answer: ExternalError?, pulledStates: [String] = []
    /// 换设备恢复：叫谁登录过、哪几台好了、同时最多几台；连不上的（一直等着）、一次登录多久
    var tries: [String] = [], entered: [String] = [], most = 0, at = 0, dead: Set<String> = [], pause: UInt64 = 0
    func refresh(_ id: String) { refreshed.append(id) }
    var filed = 0
    func refile() { filed += 1 }
    func pullStates(least: Double, only: String) { pulledStates.append(only) }
    func look(_ id: String) async -> ExternalError? { looks.append(id); return answer }
    func place(_ s: ExternalServer, secret: ExternalSecret) { ExternalVault.save(secret, user!, s.id); servers.append(s); status[s.id] = .syncing; save() }
    func entered(_ id: String) { entered.append(id) }
    func enter(_ id: String) async -> ExternalError? {
        tries.append(id); at += 1; most = max(most, at); defer { at -= 1 }
        try? await Task.sleep(nanoseconds: dead.contains(id) ? pause * 10 : pause)
        guard !dead.contains(id) else { status[id] = .failed(.unreachable); return .unreachable }
        guard let user, var k = ExternalVault.load(user, id), let i = servers.firstIndex(where: { $0.id == id }) else { return .cancelled }
        do {
            let r = try await EmbyClient(kind: .emby, base: "", transport: ExternalHTTP(server: servers[i], secret: k), device: 0).signIn(username: "", password: k.password ?? "")
            guard ExternalVault.load(user, id) == k else { return .cancelled }
            (k.token, servers[i].userId, status[id]) = (r.token, r.userId, .idle); ExternalVault.save(k, user, id); save()
            return nil
        } catch { k.stale = true; ExternalVault.save(k, user, id); status[id] = .failed(.signIn); return .signIn }
    }
    func ask() { asks += 1 }
    func add(_ s: ExternalServer, secret: ExternalSecret) { ExternalVault.save(secret, user!, s.id); if let i = servers.firstIndex(where: { $0.id == s.id }) { servers[i] = s } else { servers.append(s) }; save() }
    /// 和真的一样：只收名字、挑过的库
    func update(_ s: ExternalServer) { if let i = servers.firstIndex(where: { $0.id == s.id }), servers[i].name != s.name || servers[i].roots != s.roots { (servers[i].name, servers[i].roots) = (s.name, s.roots); save() } }
    func take(_ s: ExternalServer) { guard let i = servers.firstIndex(where: { $0.id == s.id }) else { return }; let old = servers[i].lines; servers[i].lines = s.lines; update(s); if old != s.lines { save() } }
    func remove(_ id: String) { servers.removeAll { $0.id == id }; save() }
    static func plain(_ e: Error) -> ExternalError { e as? ExternalError ?? .unreachable }
}
/// 影片列表那一份（tests/browse.mjs 里走）：这里只看叫没叫它
@MainActor final class ExternalPool {
    static let shared = ExternalPool()
    var stops = 0, starts = 0, filled: [String] = []
    func stop() { stops += 1 }
    func agreed() { starts += 1 }
    func fill(_ id: String) { filled.append(id) }
    func handed(_ id: String) {}
    func flush() async {}
}
/// 分享出去的、朋友分享来的：这里只看叫没叫它们
@MainActor final class ExternalGifts { static let shared = ExternalGifts(); var asked = 0; func refresh(force: Bool = false) { asked += 1 } }
@MainActor final class ExternalShare {
    static let shared = ExternalShare()
    var sent: [Int]?
    func refresh() async {}
    var gifts: Set<String> = [], relogins: [String] = [], withdrawals = 0
    func isGift(_ p: String) -> Bool { gifts.contains(p) }
    func relogin(_ id: String) async { relogins.append(id) }
    func withdrawn() { withdrawals += 1 }
}
@MainActor final class PlayerCoordinator { static let shared = PlayerCoordinator(); var isOpen = false }
@MainActor final class ProfileStore { static let shared = ProfileStore(); var asked = 0; func nudged() { asked += 1 } }
@MainActor final class PlaybackStore {
    var entries: [String: WatchEntry] = [:], removed: [String: Int64] = [:]
    func set(_ e: WatchEntry) { entries[e.path] = e; persist(upload: !ExternalPath.isExternal(e.path)) }
    func saveRemoved() {}
    func persist(upload: Bool = true) { if upload { CloudSync.shared.touch(.progress) } }
${stores('final class PlaybackStore {', ['func finish(_ path', 'private func tomb(', 'func cloudDoc() -> ProgressDoc', 'func applyCloud(_ doc: ProgressDoc)', 'func applyExternal(', 'func resetLocal()'])}
}
@MainActor final class WatchlistStore {
    var items: [WatchItem] = [], removed: [String: Int64] = [:]
    func add(_ k: String) { items.insert(WatchItem(key: k, kind: .movie, added: Date()), at: 0) }
    func saveRemoved() {}
    func save(upload: Bool = true) { if upload { CloudSync.shared.touch(.watchlist) } }
${stores('final class WatchlistStore {', ['func cloudDoc() -> WatchlistDoc', 'func applyCloud(_ doc: WatchlistDoc)', 'func applyExternal(', 'func resetLocal()'])}
}
@MainActor final class AppModel { let playback = PlaybackStore(), watchlist = WatchlistStore() }
enum NewTitles {
    nonisolated(unsafe) static var on = false, log: [String] = [], kept: Seen? = Seen(keys: [])
    static let window: TimeInterval = 14 * 86_400
    static var wanted: Bool { on }
    struct Seen { var keys: Set<String> }
    static func load() -> Seen? { kept }
    static func save(_ s: Seen) -> Bool { kept = s; return true }
    static func post(_ b: String, of: [Item]) { log.append(b) }
${cut(nt, 'struct Item:')}
${cut(nt, 'static func text(')}
${cut(nt, 'static func arrived(')}
}
/// 两头的后端
@MainActor enum Net {
    struct Call { var user: String, method: String, path: String, body: String }
    struct Vault { var consent: Int64?, withdrawn: Int64?, terms: Int?, servers: [String: [String: Any]] = [:], removed: [String: Int64] = [:], extra: [String: [String: Any]] = [:] }
    static var log: [Call] = [], vault: [String: Vault] = [:], data: [String: [String: (String, String)]] = [:], down = false, missing = false, slow = false, flying = 0, serial = 0
    /// 房间服务还没换成新的那一版：只认第 1 版的同意
    static var old = false
    static var before: (() -> Void)?
    /// 云端的钟比设备快多少（设备的钟快一小时 = -3600_000）
    static var skew: Int64 = 0
    static func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
    static func servers(_ u: String, _ method: String, _ path: String, _ body: Data?) async -> (Int, Data) {
        flying += 1; defer { flying -= 1 }
        try? await Task.sleep(nanoseconds: slow ? 60_000_000 : 500_000)
        if down { return (0, Data()) }
        log.append(Call(user: u, method: method, path: path, body: body.map { String(decoding: $0, as: UTF8.self) } ?? ""))
        if missing { return (404, Data()) }
        let o = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:], bare = String(path.split(separator: "?")[0])
        var v = vault[u] ?? Vault()
        defer { if v.consent != nil || v.withdrawn != nil { vault[u] = v } }
        let now = CloudClock.now + skew
        func no(_ c: Int, _ e: String) -> (Int, Data) { (c, json(["error": e, "message": "", "withdrawn": v.withdrawn.map { $0 as Any } ?? NSNull(), "now": now])) }
        if bare == "/v1/servers" {
            switch method {
            case "PUT":
                let c = o["consent"] as! [String: Any], at = (c["at"] as! NSNumber).int64Value, terms = c["version"] as? Int ?? 0
                if terms != 1, terms != 2 || old { return no(400, "bad_consent") }
                // 关掉过的：要说得出最后一次是什么时候关的
                if v.consent == nil, let w = v.withdrawn, (c["withdrawn"] as? NSNumber)?.int64Value != w { return no(409, "withdrawn") }
                v.consent = max(min(at, now), (v.withdrawn ?? 0) + 1, v.consent ?? 0); v.withdrawn = nil; v.terms = terms
                return (200, json(["ok": true]))
            case "DELETE":
                if v.consent != nil || v.withdrawn == nil { v = Vault(withdrawn: max(now, (v.consent ?? 0) + 1)) }
                return (200, json(["ok": true, "withdrawn": v.withdrawn!]))
            default:
                let all = path.contains("secrets=1")
                let l = v.servers.map { id, s -> [String: Any] in
                    var r = all ? s : s.filter { ["kind", "name", "updated"].contains($0.key) }
                    r["token"] = nil; r["id"] = id
                    return r.merging(v.extra[id] ?? [:]) { _, b in b }
                }
                return (200, json(["consent": v.consent.map { ["version": v.terms ?? 1, "at": $0] as Any } ?? NSNull(), "withdrawn": v.withdrawn.map { $0 as Any } ?? NSNull(), "servers": l, "removed": v.removed]))
            }
        }
        guard v.consent != nil else { return no(403, "consent_required") }
        if bare == "/v1/servers/events" { return (204, Data()) }
        let id = String(bare.split(separator: "/").last!)
        if method == "DELETE" { v.servers[id] = nil; v.removed[id] = Int64(path.split(separator: "=").last!)!; return (200, json(["ok": true])) }
        let at = (o["updated"] as! NSNumber).int64Value
        if let r = v.removed[id], r >= at { return no(409, "removed") }
        if let old = v.servers[id]?["updated"] as? NSNumber, old.int64Value > at { return no(409, "older") }
        v.servers[id] = o; v.removed[id] = nil
        return (200, json(["ok": true]))
    }
    static func text(_ n: String, _ u: String = "u1") -> String { data[u]?[n]?.0 ?? "" }
    static func doc(_ n: String, _ u: String = "u1") -> ExternalDoc? { try? JSONDecoder().decode(ExternalDoc.self, from: Data(text(n, u).utf8)) }
    static func edit2(_ n: String, _ f: (String) -> String) { serial += 1; data["u1"]![n] = (f(text(n)), "v\\(serial)") }
    static func edit(_ n: String, _ f: (inout ExternalDoc) -> Void) { var d = doc(n)!; f(&d); serial += 1; data["u1"]![n] = (String(decoding: try! JSONEncoder().encode(d), as: UTF8.self), "v\\(serial)") }
}
@MainActor enum SecurityAPI {
    struct Failure: Error { var status: Int, code: String, body: Data? = nil; static let badReply = Failure(status: 0, code: "") }
    static func authed(_ method: String, _ path: String, body: Data? = nil) async -> Result<Data, Failure> {
        let u = CloudSync.shared.user ?? ""
        Net.flying += 1; defer { Net.flying -= 1 }
        try? await Task.sleep(nanoseconds: 500_000)
        if Net.down { return .failure(Failure(status: 0, code: "network")) }
        Net.log.append(.init(user: u, method: method, path: path, body: body.map { String(decoding: $0, as: UTF8.self) } ?? ""))
        func one(_ n: String) -> [String: Any] {
            guard let d = Net.data[u]?[n] else { return ["version": NSNull(), "value": NSNull()] }
            return ["version": d.1, "value": try! JSONSerialization.jsonObject(with: Data(d.0.utf8))]
        }
        if let q = path.range(of: "include=") { return .success(Net.json(["data": Dictionary(uniqueKeysWithValues: path[q.upperBound...].split(separator: ",").map { (String($0), one(String($0))) })])) }
        let n = String(path.split(separator: "/").last!)
        guard method == "PUT", let body else { return .success(Net.json(one(n))) }
        if n == "external", let f = Net.before { Net.before = nil; f() }
        let o = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
        if o["baseVersion"] as? String != Net.data[u]?[n]?.1 { return .failure(Failure(status: 409, code: "conflict", body: Net.json(["current": one(n)]))) }
        Net.serial += 1
        Net.data[u, default: [:]][n] = (String(decoding: Net.json(o["value"]!), as: UTF8.self), "v\\(Net.serial)")
        return .success(Net.json(["version": "v\\(Net.serial)"]))
    }
}
struct Token { var userId: String }
actor TokenBroker { static let shared = TokenBroker(); static func stored() -> Token? { nil }; func token(force: Bool = false) async -> Result<String, SecurityAPI.Failure> { .failure(.badReply) } }
${['enum CloudClock {', 'struct CloudWatchItem:', 'struct WatchlistDoc:', 'struct CloudProgress:', 'struct ProgressDoc:', 'struct PrefEntry:', 'struct PrefsDoc:', 'enum CloudMerge {'].map(m => cut(cs, m)).join('\n')}
@MainActor ${cut(cs, 'enum CloudData {')}
${plain(code('Cuven/External/ExternalCloudDoc.swift'))}
@MainActor ${fast(sync)}
${plain(nudge)}
${fast(plain(cloud)).replace('static let version = 2', 'static var version = 2').replace(/withObservationTracking \{[\s\S]*?\} onChange: \{[\s\S]*?\n        \}\n/, '').replace('let turn = watching', '').replace(/\be\.needsSignIn/g, 'e == .signIn')}
`]);
};
