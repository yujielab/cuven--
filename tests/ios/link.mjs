// 自己的几台设备互相叫着放片、当遥控器（DeviceLink、ExternalRemote）。
// App 自己的两份原样编进来，手机和 iPad 各一个 DeviceLink，中间的房间服务照 watch/worker.js 的规矩转话（真的那一头在 watch/test-cloud.mjs）
export default ({ read, code, cut, ok, swift }) => {
  const plain = s => s.replace(/@ObservationIgnored |@Observable\n?/g, '').replace(/^import .*$/gm, '').replace(/private(\(set\))? /g, '').replace(/static let shared/g, 'static var shared');
  const link = code('Cuven/Core/DeviceLink.swift'), rs = code('Cuven/External/ExternalStore+Remote.swift'), pl = code('Cuven/Core/Player.swift');
  const inbox = code('Cuven/UI/WatchInvite.swift'), sheet = code('Cuven/UI/ExternalRemoteView.swift'), detail = code('Cuven/UI/WebDetail.swift'), arc = code('Cuven/UI/DetailArcMenu.swift');

  ok(/URLQueryItem\(name: "m", value: DeviceModel\.name\)/.test(inbox) && /if ExternalCloud\.shared\.agreed, ExternalStore\.shared\.servers\.contains\(where: \{ \$0\.kind == \.emby \|\| \$0\.kind == \.jellyfin \}\) \{ query\.append\(URLQueryItem\(name: "e"/.test(inbox), '收件箱：报上这台叫什么；同意了 Cuven Max Cloud、有 Emby 或 Jellyfin 的才说它在那里的编号');
  ok((inbox.match(/DeviceLink\.shared\.lost\(\)/g) || []).length === 2 && /DeviceLink\.shared\.clear\(\)/.test(cut(inbox, 'private func clear()')) && /DeviceLink\.shared\.found\(o\["list"\], others: n\)/.test(inbox) && /case "cast":\s*DeviceLink\.shared\.heard\(o\)/.test(inbox), '断开、连不上都说一声；换了人清掉');
  ok(!/title|name/.test(cut(link, 'func say(').replace(/"[a-z]+"/g, '')) && !/Perf\.log\([^)]*(path|title|name)/.test(link), '说出去的没有片名，诊断里也没有');
  ok(/onRemote: remoteAction\(meta\)/.test(detail) && /onRemote: remoteAction\(next\)/.test(detail) && /Stop\(id: "remote"/.test(arc) && /case "remote":[\s\S]{0,80}onRemote\?\(\)/.test(arc), '电影、剧集的详情页和 iPhone Duo 的「+」里都有');
  ok(/onRestart != nil \|\| onShare != nil \|\| onRemote != nil/.test(detail), '没看过的片库影片也有「…」');
  ok(/PlayerCoordinator\.shared\.summoned\(next, model: model\)/.test(sheet), '在此设备上继续：从那台停下的那一处、那一集起');

  ok(/if remote \{ RemoteSeasonMenuItem\(series: series\) \}/.test(code('Cuven/UI/Motion.swift')) && (code('Cuven/UI/HomeView.swift').match(/remote: false/g) || []).length === 1, '剧集的海报都有这一项；只有主页「继续观看」那张卡已经有正看着的那一集，不多出一项');
  ok(/turnNumber = Int\.random\(in: 1\.\.\.900_000_000\)/.test(pl) && /closeGen \+= 1\s*turnNumber \+= 1/.test(cut(pl, 'func play(_ req: PlayRequest')) && /\(self\.resumeOverride, self\.turnNumber\) = \(position, turn\)/.test(cut(pl, 'private func replace(')), '第几次播放：每次打开 App 从随便一个数起；换成顶替它的那个文件还是这一次');
  ok(/Keychain\.get\(account: key\)/.test(cut(code('Cuven/External/ExternalCloud.swift'), 'static let device: String')), '这台的编号放在钥匙串：拿旧手机的备份设好的新手机不和旧的同一个');

  // 顶上那颗小胶囊：和下载弹窗在同一层，一次一颗，遥控的在前；这台自己放着片子时不出，也不问
  const stage = cut(code('Cuven/UI/DownloadPill.swift'), 'struct DownloadPillStage');
  ok(/let far = chrome && !pill\.hushed && !playing \? DeviceLink\.shared\.session : nil/.test(stage) && /if let far \{[\s\S]*RemotePillView\(session: far\)[\s\S]*\} else if chrome, !pill\.hushed, let row = pill\.row/.test(stage) && /\.task\(id: scenePhase == \.active \? far\?\.id : nil\)/.test(stage), '收起遥控以后的小胶囊：和下载弹窗一次一颗，App 在前台、看得见时才问');

  // 播放器里：和「一起看」同一格，只会有一颗；先收播放器再升弹层
  ok(/remoteButton\.view \?\? self\?\.watchButton\.view/.test(pl) && /!WatchParty\.shared\.inRoom, !DeviceLink\.shared\.devices\.isEmpty/.test(cut(pl, 'var canSendAway')) && /vc\.dismiss\(animated: true\) \{[^{]*ExternalRemoteHost\.show\(sent\.path[^{]*from: at\)/.test(cut(pl, 'func sendAway(')), '播放器顶上换到别的设备：没有别的设备、送不过去、一起看时没有');

  // 加载画面：别的设备叫来的写片名和谁叫的；人自己点的（show 里清掉）和以前一模一样
  const cover = code('Cuven/UI/PlayerLoading.swift');
  ok(/if let caller \{ PlayerLoadingOverlay\.shared\.called\(by: caller\) \}/.test(cut(pl, 'func summoned(')) && /model\.caller = nil/.test(cut(cover, 'func show(')) && /if let caller = model\.caller \{[^}]*called\(by: caller[^}]*\} else \{\s*tipLine/.test(cover), '被别的设备叫来放的，加载画面上写着是哪一部、谁叫的；平常点的照旧');

  // 房间服务认得的几样，App 说的都在里面
  const worker = read('../watch/worker.js'), kept = /return \{ do: m\.do, ([\s\S]*?)\};/.exec(worker)?.[1] || '';
  const said = [...(cut(link, 'func say(') + cut(link, 'private func answer(')).matchAll(/o\["(\w+)"\]/g)].map(m => m[1]);
  ok(said.length > 6 && said.every(k => new RegExp(`\\b${k}: `).test(kept)), 'App 说的每一样房间服务都转', said.filter(k => !new RegExp(`\\b${k}: `).test(kept)));
  const verbs = /const CASTS = new Set\(\[([^\]]*)\]/.exec(worker)?.[1] || '';
  ok(['play', 'pause', 'resume', 'seek', 'stop', 'ask', 'state'].every(v => verbs.includes(`'${v}'`) && link.includes(`"${v}"`) || rs.includes(`"${v}"`)), '说的几句话也都认得');

  swift.push([['Cuven/External/ExternalModels.swift', 'Cuven/External/ExternalAddress.swift', 'Cuven/External/ExternalKept.swift', 'Cuven/Core/TitleText.swift'], `
    let phone = DeviceLink.shared, pad = DeviceLink(), air = Air(phone, pad), tv = PlayerCoordinator.shared, store = ExternalStore.shared
    let mine = AppModel(), theirs = AppModel()
    (phone.model, store.model, pad.model) = (mine, mine, theirs)
    for m in [mine, theirs] {
        m.videos = [Video(path: "/ram/沙丘.mkv", name: "沙丘.mkv"), Video(path: "ext:aaaaaaaa/7", name: "七.mkv")]
        m.series = [Series(path: "/tv/剧/S1", name: "某剧")]
    }
    store.servers = [ExternalServer(id: "aaaaaaaa", kind: .emby, name: "家", base: "https://nas", username: "a"), ExternalServer(id: "cccccccc", kind: .plex, name: "P", base: "https://p", username: "a"),
                     ExternalServer(id: "dddddddd", kind: .webdav, name: "盘", base: "https://d", username: "a")]
    (phone.pause, pad.pause, pad.doze) = (0.002, 0.002, 0.01)
    func rest(_ ms: Double = 30) async { try? await Task.sleep(nanoseconds: UInt64(ms * 1e6)) }
    /// 等它成了，最多一秒
    func till(_ f: () -> Bool) async -> Bool { for _ in 0..<200 { if f() { return true }; await rest(5) }; return f() }
    func sheet(_ path: String, _ title: String = "沙丘", series: String? = nil, episode: Int? = nil) -> (ExternalRemote, Task<Void, Never>) {
        let r = ExternalRemote(path, title: title, series: series, episode: episode)!
        (r.pace, r.silence, r.patience) = (0.02, (0.2, 0.3), 0.2)
        return (r, Task { await r.watch() })
    }
    let onPad = ExternalScreen(id: "pad", name: "iPad", isOwn: true)
    let dune = "/ram/沙丘.mkv", mine7 = "ext:aaaaaaaa/7"

    // ── 菜单里什么时候有 ──
    ok(!phone.offers(dune), "没见过别的设备：没有这一项")
    phone.found(nil); ok(!phone.offers(dune) && phone.isUp, "后台还是老的：当没有这回事")
    phone.found([], others: 1); ok(phone.offers(dune) && phone.isOutdated && ExternalRemote(dune, title: "")?.hint == .outdated, "那台连着、却是老版本：有这一项，点开说要更新"); phone.found([], others: 0); ok(!phone.offers(dune), "真的没有别的：没有")
    phone.found([["id": "phone", "name": "自己"], ["id": "pad", "name": " iPad Pro ", "e": "ab12"], ["id": "x"], ["name": "没有编号"]])
    same(phone.devices.map(\\.name), ["Cuven Max", "iPad Pro"], "列别的设备，不列自己；没名字的也认得出"); same(phone.devices.last?.outside, "ab12", "它在服务器那里的编号")
    ok(phone.offers(dune) && phone.offers(mine7) && phone.offers("ext:dddddddd/x"), "片库里的、自己服务器上的都能送过去")
    ok(!phone.offers("ext:cccccccc/1") && !phone.offers("ext:aaaaaaaa/tv/9/1") && !phone.offers("ext:aaaaaaaa/split") && !phone.offers("ext:aaaaaaaa/extra") && !phone.offers("ext:eeeeeeee/1") && !phone.offers(""), "Plex、一季、分成几段的、花絮、不认识的服务器：没有")
    ok(phone.offers("ext:ffffffff/gift"), "朋友分享来的也行")
    ok(phone.offers(season: "/tv/剧/S1") && phone.offers(season: "ext:aaaaaaaa/tv/9/1") && !phone.offers(season: "ext:aaaaaaaa/tv/9") && !phone.offers(season: "ext:cccccccc/tv/9/1"), "一季的海报也有：片库的、自己服务器上的；还不知道有哪几季的、Plex 的没有")
    phone.found([]); ok(phone.devices.isEmpty && phone.offers(dune) && ExternalRemote(dune, title: "")?.hint == .open, "它走了：菜单里还留着，点开教人怎么让它出现")
    phone.lost(); ok(ExternalRemote(dune, title: "")?.hint == .offline && ExternalRemote(dune, title: "")?.screens == nil, "这台自己没连上：先等几秒，不怪那台"); do { let (x, t) = sheet(dune); ok(await till { x.screens?.isEmpty == true }, "几秒还没连上：说出来"); t.cancel() }
    phone.clear(); ok(!phone.offers(dune) && !phone.offers(season: "/tv/剧/S1"), "换了人：不留")
    air.meet()

    // ── 叫 iPad 放片库里的一部，当遥控器 ──
    var (r, eyes) = sheet(dune)
    same(r.screens?.map(\\.name), ["iPad"], "片库里的一部：不用等哪台服务器，马上列出来"); ok(r.hint == .open, "也不教人去开电视")
    ok(await till { air.said("phone").contains("ask") }, "点开时问一声它在放什么")
    await rest(); ok(r.current == nil, "它什么都没放：等人挑")
    mine.playback.entries[dune] = entry(dune, 1830)
    await r.start(on: r.screens![0], at: 1830)
    ok(r.isStarting && r.current?.name == "iPad", "叫了，等它放起来")
    ok(await till { tv.summons.count == 1 }, "iPad 听到了")
    let asked = air.first("play")!
    ok(asked["path"] as? String == dune && asked["at"] as? Double == 1830 && asked["len"] as? Double == 7200 && asked["to"] as? String == "pad" && Set(asked.keys) == ["t", "to", "do", "k", "path", "at", "len"], "说的只有哪一部、从第几秒")
    same([tv.summons[0].path, tv.summons[0].title, tv.summons[0].name], [dune, "沙丘（片库）", "沙丘.mkv"], "片名是它自己片库里的"); same(tv.summons[0].position, 1830, "从那儿起")
    await rest(60); ok(r.isStarting && r.current != nil, "它还在打开：接着等，不算没动静")
    tv.showing?.isStarting = false; tv.showing?.at = 1831
    ok(await till { !r.isStarting && Int(r.position(at: Date())) == 1831 }, "放起来了，时间对得上"); same(r.current?.playing?.length, 7200, "多长也知道")
    r.toggle(); ok(r.current?.playing?.isPaused == true, "手机上马上变")
    ok(await till { tv.orders == ["pause 1"] }, "iPad 停了：说的是第几次播放")
    r.seek(to: 3000); ok(await till { tv.orders.last == "seek(3000.0) 1" }, "跳过去"); await rest(60)
    ok(r.current?.playing?.isPaused == true && Int(r.position(at: Date())) == 3000, "它报上来的对得上，不弹回去")
    ok(!air.log.contains { $0["do"] as? String != "play" && $0["from"] as? String == "phone" && $0["path"] != nil }, "放起来以后说的话里不再带是哪一部")
    // 叫它停之前就在路上的那句回话晚到了：不算
    air.slow = 40; await rest(120); r.toggle(); var flips = 0; for _ in 0..<25 { if r.current?.playing?.isPaused != false { flips += 1 }; await rest(5) }; same(flips, 0, "晚到的旧回话不把按钮弹回去"); air.slow = 0; await rest(90)
    // 手机刚解锁、还没连上就按了暂停：连上了补说
    phone.lost(); air.phoneUp = false; ok(r.isBehind && r.current != nil, "刚断开：时间是猜的，先不让跳"); let far = tv.orders.count; r.seek(to: 10); r.toggle(); ok(r.current?.playing?.isPaused == true, "按得动"); await rest(60); same(tv.orders.count, far, "断着，还没送到")
    air.phoneUp = true; air.meet(); ok(await till { tv.showing?.isPaused == true }, "一连上就送到"); same(Array(tv.orders.dropFirst(far)), ["pause 1"], "只有暂停那一句，断着时没有跳"); ok(await till { !r.isBehind } && r.current?.playing?.isPaused == true, "听到回话了：又能跳，按钮没弹回去")
    ok(await till { StayAwake.on == ["remote"] }, "被遥控着停下的：先不自动锁屏，不然连接一断，那边再按播放就没反应")
    // 断着时按了停、又重新叫它放：那句「停」不算了
    phone.lost(); air.phoneUp = false; phone.say("stop", to: "pad", path: dune); air.phoneUp = true; phone.say("play", to: "nobody", path: dune); air.meet(); await rest(40); ok(tv.showing != nil, "重新叫它放以后，前面没送到的「停」不再送")
    tv.showing = tv.showing.map { var x = $0; x.isPaused = true; return x }; await rest(60)
    // iPad 刚断了一下
    air.padUp = false; r.seek(to: 77); await rest(20); r.toggle(); await rest(40); ok(r.isBehind, "叫不到它：时间是猜的"); air.padUp = true; air.meet(); ok(await till { tv.showing?.isPaused == false }, "它一回来就补说"); ok(!tv.orders.contains { $0.hasPrefix("seek(77") }, "跳到哪儿不补：那边可能已经是下一集"); ok(await till { StayAwake.on.isEmpty }, "接着放了：锁屏照常")
    phone.keeps = 0; phone.lost(); air.phoneUp = false; r.toggle(); await rest(10); air.phoneUp = true; air.meet(); await rest(80); ok(tv.showing?.isPaused == false && r.current?.playing?.isPaused == false, "隔了太久的不补说，按钮照它现在的"); phone.keeps = 30
    // iPad 上的人自己停了、关了
    tv.showing?.isPaused = true; ok(await till { r.current?.playing?.isPaused == true }, "那边按了暂停，这边跟着")
    tv.showing?.at = 4000; ok(await till { Int(r.position(at: Date())) == 4000 }, "跳到了 4000")
    tv.showing = nil; ok(await till { r.current == nil }, "那边关了：回到挑设备"); same(r.trouble, nil, "不当成出错")
    await r.start(on: onPad, at: 1830); ok(await till { tv.summons.count == 2 } && tv.summons.last?.position == 4000, "再叫它放：从刚才那一处，不回到弹层打开时的 1830", ); tv.showing = nil; ok(await till { r.current == nil }, "没放起来就关了"); same(r.trouble?.kind, .closed, "听到了又关了：说没有开始播放，不说「请确认它已打开」")

    // ── 说不出去、没动静 ──
    air.padUp = false; await r.start(on: onPad, at: nil)
    ok(await till { r.trouble == .init(kind: .silent, name: "iPad") } && r.current == nil, "它已经不在了：马上说")
    air.padUp = true; air.deaf = true; await r.start(on: onPad, at: nil)
    ok(await till { r.trouble?.kind == .silent }, "连着却不吭声：过一会儿也说"); air.deaf = false
    phone.lost(); air.phoneUp = false; await r.start(on: onPad, at: nil)
    ok(r.trouble?.kind == .lost && !r.isStarting, "这台断着：说断开了"); air.phoneUp = true; air.meet()
    tv.isSummonable = false; await r.start(on: r.screens![0], at: nil); ok(await till { r.trouble?.kind == .busy }, "正一起看着：它说忙"); tv.isSummonable = true
    ok(tv.summons.count == 2, "这几回都没有放")
    await r.start(on: r.screens![0], at: nil); ok(await till { tv.summons.count == 3 } && r.trouble == nil, "再叫就放；上回的话收起来")
    WatchParty.shared.inRoom = true; ok(await till { r.current == nil && r.trouble?.kind == .busy }, "那边开始一起看了：叫不动它，说正在使用"); WatchParty.shared.inRoom = false; tv.showing = nil
    eyes.cancel(); (r, eyes) = sheet("/ram/没看过.mkv"); await r.start(on: r.screens![0], at: nil); ok(await till { tv.summons.last?.path == "/ram/没看过.mkv" }, "放一部没看过的"); same(tv.summons.last?.position, 0, "这台没看过、它也没看过：从头")
    // 手机锁了屏又解开：不算它没动静
    tv.showing?.isStarting = false; ok(await till { !r.isStarting }, "放着")
    phone.lost(); air.phoneUp = false; await rest(400); ok(r.current != nil, "手机断着的时候：遥控器留着"); air.phoneUp = true; air.meet(); await rest(100); ok(r.current != nil && r.trouble == nil, "连上接着遥控")
    tv.showing?.at = 2400; ok(await till { Int(r.position(at: Date())) == 2400 }, "放到 2400")
    air.deaf = true; ok(await till { r.current == nil && r.trouble == .init(kind: .lost, name: "iPad") }, "它断了好一会儿：说断开了"); air.deaf = false
    ok(await till { r.current?.name == "iPad" && r.trouble == nil }, "它回来了，还放着：自己接上，不用再点"); air.deaf = true; ok(await till { r.current == nil }, "又断了"); tv.showing = nil; air.deaf = false
    await r.start(on: onPad, at: nil); ok(await till { tv.showing != nil }, "它关了 App 又打开：点一下"); same(tv.summons.last?.position, 2400, "从断开前那一处起，不从头"); tv.showing?.isStarting = false
    eyes.cancel(); await rest(); ok(phone.remote == nil, "弹层收起来：不再听")
    ok(tv.showing != nil, "收起来，那边照放")

    // ── 再点开：它正放着的就是这一部，直接是遥控器 ──
    tv.show(dune); (r, eyes) = sheet(dune); ok(await till { r.current?.name == "iPad" && !r.isStarting }, "直接是遥控器")
    let left = await r.stop(); ok(left >= 0 && r.current == nil, "停下来"); ok(await till { tv.showing == nil }, "iPad 停了"); await rest(80); r.heard("pad", .init(on: .playing, path: dune, at: 9)); ok(r.current == nil, "停了以后不会又认回来")
    eyes.cancel()
    tv.show(mine7); store.agreed = false; (r, eyes) = sheet(mine7); await rest(80); ok(r.current == nil && Set(air.last("state")!.keys) == ["t", "to", "from", "do", "k", "on"] && air.last("state")?["on"] as? String == "idle", "没同意 Cuven Max Cloud、那边自己在放自己服务器上的：一个字都不说")
    tv.show("ext:cccccccc/5"); store.agreed = true; phone.say("ask", to: "pad"); await rest(); same(air.last("state")?["on"] as? String, "idle", "自己在放 Plex 上的：也不说"); store.agreed = false; tv.show(mine7)
    let plays = air.count("play"); ExternalCloud.shared.answer = false; await r.start(on: onPad, at: 5)
    ok(air.count("play") == plays && r.current == nil && ExternalCloud.shared.asks == 1, "送自己服务器上的：先问，不同意就不说"); ExternalCloud.shared.answer = true
    await r.start(on: onPad, at: 5); ok(await till { tv.summons.last?.path == mine7 }, "同意了才说"); eyes.cancel(); tv.showing = nil

    // ── iPad 上没有这一部：先去那台服务器上找 ──
    theirs.videos.removeAll { $0.path == mine7 }; store.onSeek = nil
    (r, eyes) = sheet(mine7); await r.start(on: onPad, at: nil)
    ok(await till { r.trouble?.kind == .missing } && store.sought.last == mine7, "找过了也没有：说清楚")
    store.onSeek = { theirs.videos.append(Video(path: mine7 + "~别的版本", name: "七 4K.mkv")) }
    await r.start(on: onPad, at: nil); ok(await till { tv.summons.last?.path == mine7 + "~别的版本" }, "那个版本没有，还是这一部"); eyes.cancel(); tv.showing = nil
    // 片库还在路上：等它；一直没有的照样按路径放
    (theirs.libraryFetched, theirs.videos) = (false, []); Task { await rest(40); theirs.videos = [Video(path: dune, name: "沙丘.mkv")]; theirs.libraryFetched = true }
    (r, eyes) = sheet(dune); await r.start(on: r.screens![0], at: nil); ok(r.isStarting, "等着"); ok(await till { tv.summons.last?.title == "沙丘（片库）" }, "刚打开 App、片库还没到：等到了再放"); tv.showing = nil
    await r.start(on: r.screens![0], at: nil); _ = await till { tv.showing != nil }
    theirs.videos = []; eyes.cancel(); tv.showing = nil
    // 那边刚上了新的一季，iPad 手上的片库是早先取的：再取一次
    let s2 = "/tv/剧/S2", fresh = theirs.refreshed; theirs.onRefresh = { theirs.series.append(Series(path: s2, name: "某剧")) }
    (r, eyes) = sheet(s2 + "/E01.mkv", "某剧 · 第 1 集", series: s2, episode: 1); await r.start(on: r.screens![0], at: nil); ok(await till { tv.summons.last?.seriesPath == s2 }, "新的一季也放得了"); same([tv.summons.last?.title, String(theirs.refreshed - fresh)], ["某剧（片库）", "1"], "片名、是哪一季都对，只多取一次，也只取剧集表"); eyes.cancel(); tv.showing = nil; theirs.onRefresh = nil
    (r, eyes) = sheet("/ram/没列出来的.mkv"); await r.start(on: r.screens![0], at: 60); ok(await till { tv.summons.last?.path == "/ram/没列出来的.mkv" } && tv.summons.last?.title == "没列出来的", "片库里没列的照样放"); eyes.cancel(); tv.showing = nil
    // 还在找，手机上点了停止：不放了
    (theirs.libraryFetched, theirs.videos) = (false, []); let n = tv.summons.count
    (r, eyes) = sheet(dune); await r.start(on: r.screens![0], at: nil); _ = await till { air.last("state")?["on"] as? String == "starting" }; await r.stop(); await rest(40); theirs.libraryFetched = true; await rest(300)
    same(tv.summons.count, n, "还在找就点了停止：不会过一会儿自己放起来"); eyes.cancel()
    theirs.videos = [Video(path: dune, name: "沙丘.mkv")]

    // ── 剧集：自己接了下一集，遥控器跟着；回到手机上放的是那一集 ──
    let e2 = "/tv/剧/S1/E02.mkv", e3 = "/tv/剧/S1/E03.mkv"
    (r, eyes) = sheet(e2, "某剧 · 第 2 集", series: "/tv/剧/S1", episode: 2); await r.start(on: r.screens![0], at: 100)
    ok(await till { tv.summons.last?.path == e2 }, "叫它放一集"); same([tv.summons.last?.seriesPath, tv.summons.last?.subtitle, tv.summons.last?.title], ["/tv/剧/S1", "第 2 集", "某剧（片库）"], "是哪一季的第几集：后面的会接着放")
    tv.showing?.isStarting = false; ok(await till { !r.isStarting }, "放着"); same(r.current?.playing?.title, "某剧 · 第 2 集", "片名照原来的")
    (tv.showing!.path, tv.showing!.episode, tv.showing!.at) = (e3, 3, 45); ok(await till { r.current?.playing?.title == "某剧（界面） · 第 3 集" }, "接了下一集：片名跟着换"); ok(r.current?.playing?.item == e3 && r.shown.path == e3 && r.shown.series == "/tv/剧/S1", "还是它的遥控器，海报也跟着它")
    // 断开的这会儿它又接了下一集：回来以后照样接得上
    air.deaf = true; ok(await till { r.current == nil && r.trouble?.kind == .lost }, "断了"); (tv.showing!.path, tv.showing!.episode, tv.showing!.at) = ("/tv/剧/S1/E04.mkv", 4, 10); air.deaf = false; ok(await till { r.current?.playing?.title == "某剧（界面） · 第 4 集" }, "回来时已经是第 4 集：还是那一次播放，接着遥控")
    (tv.showing!.path, tv.showing!.episode, tv.showing!.at) = (e3, 3, 45); ok(await till { r.current?.playing?.item == e3 }, "（换回第 3 集）")
    await r.stop(); ok(await till { tv.showing == nil }, "停下来"); await r.start(on: r.screens![0], at: 100); ok(await till { tv.summons.last?.path == e3 } && tv.summons.last?.position ?? 0 >= 45, "再叫它放：还是第 3 集，从停下的那儿起"); tv.showing?.isStarting = false; _ = await till { !r.isStarting }
    // 刚解锁、还没连上就点了「在此设备上继续」：iPad 早就暂停了，等它说了再接
    r.pace = 0.3; tv.showing?.at = 50; tv.showing?.isPaused = true; phone.lost(); air.phoneUp = false; Task { await rest(60); air.phoneUp = true; air.meet() }
    let next = await r.handOver(); same([next?.path, next?.seriesPath, next?.subtitle], [e3, "/tv/剧/S1", "第 3 集"], "在此设备上继续：放的是第 3 集"); same(next?.position, 50, "从它真的停着的那儿起")
    ok(await till { tv.showing == nil }, "iPad 停了，不会两台一起放"); eyes.cancel()
    // 一直连不上：照手上看到的接着放，那边连上了再停
    (r, eyes) = sheet(e2, "某剧 · 第 2 集", series: "/tv/剧/S1", episode: 2); await r.start(on: r.screens![0], at: 100); _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }
    phone.lost(); air.phoneUp = false; ok((await r.handOver())?.path == e2 && tv.showing != nil, "没连上也接得回来"); air.phoneUp = true; air.meet(); ok(await till { tv.showing == nil }, "一连上，iPad 就停"); eyes.cancel()
    // 它换到了别处的同一部（网慢）：还是遥控得动，回到手机放原来的
    (r, eyes) = sheet(e2, "某剧 · 第 2 集", series: "/tv/剧/S1", episode: 2); await r.start(on: r.screens![0], at: 100); _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }
    (tv.showing!.path, tv.showing!.series, tv.showing!.at) = ("ext:cccccccc/88", "ext:cccccccc/tv/8/1", 200)
    ok(await till { Int(r.position(at: Date())) >= 200 }, "它换到 Plex 那一份：不说是哪一部，照样看得见放到哪儿"); same(r.current?.playing?.title, "某剧 · 第 2 集", "片名不变"); same([r.shown.path, r.shown.series], [e2, "/tv/剧/S1"], "海报也不变"); r.toggle(); ok(await till { tv.showing?.isPaused == true }, "也停得住")
    tv.showing!.episode = 3; ok(await till { r.current?.playing?.title == "某剧（界面） · 第 3 集" }, "它在 Plex 那一份上接了第 3 集"); same((await r.handOver())?.path, e3, "回到手机放的也是第 3 集：同一季里按集号找"); eyes.cancel()
    // 它到了第 9 集，这一季里没有（没网、问不到也一样）：放原来那一集，不拿第 9 集停在的那一秒
    tv.showing = nil; mine.playback.entries[e2] = entry(e2, 66); (r, eyes) = sheet(e2, "某剧 · 第 2 集", series: "/tv/剧/S1", episode: 2); await r.start(on: r.screens![0], at: 66); _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }
    (tv.showing!.path, tv.showing!.series, tv.showing!.episode, tv.showing!.at) = ("ext:cccccccc/89", "ext:cccccccc/tv/8/1", 9, 1500); _ = await till { Int(r.position(at: Date())) >= 1500 }; let kept = await r.handOver(); same([kept?.path, kept.map { String(Int($0.position)) }], [e2, "66"], "找不到那一集：放原来的，从自己记着的那儿起，不记错地方"); eyes.cancel(); mine.playback.entries[e2] = nil
    (r, eyes) = sheet(e2, "某剧 · 第 2 集", series: "/tv/剧/S1", episode: 2); await r.start(on: r.screens![0], at: 100); _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }
    (tv.showing!.path, tv.showing!.series, tv.showing!.at) = ("ext:cccccccc/88", "ext:cccccccc/tv/8/1", 200); _ = await till { Int(r.position(at: Date())) >= 200 }; same((await r.handOver())?.path, e2, "还是那一集的，回到手机放原来那一份")
    // 那边的人自己换了别的看
    await r.start(on: r.screens![0], at: 0); _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }
    tv.show("/ram/别的.mkv"); ok(await till { r.current == nil } && r.trouble == nil, "那边换了别的看：不再当它的遥控器"); let had = tv.orders.count; r.toggle(); await rest(20); same(tv.orders.count, had, "也不去动它")
    eyes.cancel(); tv.showing = nil

    // ── 连接断了、还没人发现的那一会儿：说了没人听见，房间服务也不说叫不到 ──
    func on(_ p: String, _ at: Double?) async { (r, eyes) = p == e2 ? sheet(e2, "某剧 · 第 2 集", series: "/tv/剧/S1", episode: 2) : sheet(p); await r.start(on: onPad, at: at); _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }; await rest(50) }
    func off() async { eyes.cancel(); tv.showing = nil; await rest() }
    await on(dune, 100); air.deaf = true; ok(await till { r.current == nil && r.trouble?.kind == .lost }, "iPad 的网断了：过一会儿说断开了"); await rest(100); air.deaf = false; air.meet()
    ok(await till { r.current?.name == "iPad" && r.trouble == nil }, "隔了好几拍它才回来，还放着：照样自己接上")
    r.silence = (5, 5); air.deaf = true; await rest(30); r.toggle(); await rest(60); air.deaf = false; air.meet(); ok(await till { tv.showing?.isPaused == true }, "那会儿按的暂停：它一回来就补说"); await rest(60); ok(r.current?.playing?.isPaused == true, "按钮没弹回去")
    air.deaf = true; await rest(30); await r.stop(); await rest(40); air.deaf = false; air.meet(); ok(await till { tv.showing == nil }, "按的停也是"); await off()
    await on(dune, 100); r.silence = (5, 5); air.deaf = true; await rest(100); ok((await r.handOver())?.path == dune && tv.showing != nil, "点了「在此设备上继续」：手机先放"); await rest(40); air.deaf = false; air.meet(); ok(await till { tv.showing == nil }, "它一回来就停：不会两台一起放"); await off()

    // 叫它放的那一句没送到：它一回来就补说。那边的人正看着别的，不把别的当成这一部
    tv.show("/ram/别的.mkv"); (r, eyes) = sheet(dune); await rest(40); r.silence = (5, 5); air.deaf = true; await r.start(on: onPad, at: 100); await rest(60); air.deaf = false; pad.heard(["t": "cast", "from": "phone", "do": "ask", "k": 100_000]); await rest(20); ok(r.isStarting && r.current?.playing?.title == "沙丘", "它说的是自己在放的：不算")
    var calls = tv.summons.count; air.meet(); ok(await till { tv.showing?.path == dune }, "补说了一遍：放的是这一部"); tv.showing?.isStarting = false; ok(await till { !r.isStarting && r.current != nil }, "遥控得动"); same(tv.summons.count - calls, 1, "只放一次"); await off()
    // 挑设备时看得见它正放着别的（一点就换掉了）：弹层打开时问的那一声里就有，不多问
    tv.show(dune); tv.showing?.isPaused = true; var asks = air.count("ask"); (r, eyes) = sheet("/ram/没看过.mkv"); ok(await till { r.doing(r.screens![0])?.title == "沙丘" }, "名单上写着它正放着哪一部"); ok(r.doing(r.screens![0])?.isPaused == true && r.current == nil, "停着的说停着"); await rest(80); same(air.count("ask") - asks, 1, "只问过一声")
    tv.showing = nil; air.meet(); ok(await till { r.doing(r.screens![0]) == nil }, "它停了：名单重发时又问一声，那行字没有了"); tv.show("ext:cccccccc/5"); let sent = pad.sent; pad.sent = tv.turn; air.meet(); ok(await till { r.doing(r.screens![0])?.title == "" }, "说不出是哪一部的：只说正在播放"); pad.sent = sent
    tv.show(dune); air.meet(); _ = await till { r.doing(r.screens![0])?.title == "沙丘" }; await r.start(on: r.screens![0], at: nil); ok(r.others.isEmpty, "叫它放了：那行字不留着"); _ = await till { tv.showing?.path == "/ram/没看过.mkv" }; tv.showing?.isStarting = false; _ = await till { !r.isStarting }; tv.show(dune); ok(await till { r.current == nil && r.doing(r.screens![0])?.title == "沙丘" }, "那边的人又换了别的看：回到名单，写着换成了哪一部"); await off()
    // 它听到了，回话却没到：补说的那一遍不重新打开
    (r, eyes) = sheet(dune); await rest(40); calls = tv.summons.count; await r.start(on: onPad, at: 100); air.phoneUp = false; _ = await till { tv.showing != nil }; tv.showing?.isStarting = false; tv.showing?.at = 130; phone.lost(); await rest(40); air.phoneUp = true; air.meet()
    ok(await till { !r.isStarting && Int(r.position(at: Date())) >= 130 }, "一连上就知道它已经放着了"); same(tv.summons.count - calls, 1, "没有从头再打开一遍"); await off()
    // 没等到、说了没有动静以后：它回来了也不忽然放起来
    (r, eyes) = sheet(dune); await rest(40); calls = tv.summons.count; air.deaf = true; await r.start(on: onPad, at: 100); ok(await till { r.trouble?.kind == .silent }, "一直没有动静：说一声"); air.deaf = false; air.meet(); await rest(120); same(tv.summons.count - calls, 0, "那以后不再补说"); await off()

    // ── 手机锁着的那会儿 iPad 接着放、关了：从真的停着的那一处接 ──
    await on(dune, nil); tv.showing?.at = 60; _ = await till { Int(r.position(at: Date())) >= 60 }; phone.lost(); air.phoneUp = false; tv.showing = nil; air.padUp = false; await rest(60)
    for m in [mine, theirs] { m.playback.entries[dune] = entry(dune, 4800) }; air.phoneUp = true; phone.found([]); ok(await till { r.current == nil }, "解锁时它已经不在了"); air.padUp = true; air.meet()
    await r.start(on: onPad, at: nil); _ = await till { tv.showing != nil }; same(tv.summons.last?.position, 4800, "再叫谁放：从它后来记上来的 4800 起，不退回手机锁屏时的第 60 秒"); await off(); for m in [mine, theirs] { m.playback.entries[dune] = nil }
    await on(dune, 100); phone.lost(); air.phoneUp = false; tv.showing = nil; await rest(1500); air.phoneUp = true; air.meet(); ok(await till { r.current == nil }, "锁着的时候那边关了")
    await r.start(on: onPad, at: 50); _ = await till { tv.showing != nil }; ok((tv.summons.last?.position ?? 0) < 101, "没记上来的：按它最后说的那一处，不拿钟去推"); await off()
    // 自己服务器上的：记着的时间是什么时候开始放的，比最后说的早，位置却是新的
    var seen = entry(mine7, 700); mine.videos.append(Video(path: mine7, name: "七.mkv")); theirs.videos.append(Video(path: mine7, name: "七.mkv")); seen.updated = Date(timeIntervalSinceNow: -3600); mine.playback.entries[mine7] = seen
    await on(mine7, 700); tv.showing?.at = 760; _ = await till { Int(r.position(at: Date())) >= 760 }; phone.lost(); air.phoneUp = false; tv.showing?.isPaused = true; await rest(60); seen.position = 3000; mine.playback.entries[mine7] = seen; air.padUp = false; r.pace = 0.3; Task { await rest(40); air.phoneUp = true; phone.found([]) }
    same((await r.handOver())?.position, 3000, "自己服务器上的也认得出哪个新"); air.padUp = true; air.meet(); await off()
    await on(mine7, 3000); tv.showing?.at = 3100; _ = await till { Int(r.position(at: Date())) >= 3100 }; await r.stop(); await r.start(on: onPad, at: 3000); _ = await till { tv.summons.last?.position ?? 0 > 3001 }; ok((tv.summons.last?.position ?? 0) >= 3100, "记着的没变：还是按它最后说的"); await off(); mine.playback.entries[mine7] = nil
    // 片尾：接着看的还从片尾起，再叫谁放的从头
    await on(dune, 100); tv.showing?.at = 7000; _ = await till { Int(r.position(at: Date())) >= 7000 }; phone.lost(); air.phoneUp = false; await rest(200); ok((await r.handOver())?.position ?? 0 >= 7000, "片尾没听到回话就点了「在此设备上继续」：不从头放"); air.phoneUp = true; air.meet(); await off()
    await on(dune, 100); tv.showing?.at = 7000; _ = await till { Int(r.position(at: Date())) >= 7000 }; await r.stop(); _ = await till { tv.showing == nil }; await r.start(on: onPad, at: 100); _ = await till { tv.showing != nil }; same(tv.summons.last?.position, 0, "看到头了的再叫谁放：从头"); await off()

    // ── 正在打开下一集时停了、关了、打不开：下一次放的是下一集，不拿上一集的第几秒 ──
    func roll(_ n: Int) async { (tv.showing!.path, tv.showing!.episode, tv.showing!.at, tv.showing!.isStarting) = ("/tv/剧/S1/E0\\(n).mkv", n, 0, true); _ = await till { r.isStarting } }
    mine.playback.entries[e2] = nil; await on(e2, 1200); await roll(3); await r.stop(); _ = await till { tv.showing == nil }; await r.start(on: onPad, at: 1200); ok(await till { tv.summons.last?.path == e3 }, "放的是第 3 集"); same(tv.summons.last?.position, 0, "从头，不从第 2 集的 1200 秒")
    tv.showing?.isStarting = false; tv.showing?.at = 500; _ = await till { Int(r.position(at: Date())) >= 500 && !r.isStarting }; await roll(4); tv.showing = nil; ok(await till { r.current == nil }, "打开第 4 集时那边关了"); same(r.trouble, nil, "它放起来过的：不说「没有开始播放」")
    await r.start(on: onPad, at: 1200); ok(await till { tv.summons.last?.path == "/tv/剧/S1/E04.mkv" } && tv.summons.last?.position == 0, "第 4 集也从头"); await off()

    // ── 两台手机：乙叫 iPad 放别的，它还在找的那会儿，甲的弹层不把乙的当成自己的 ──
    await on(e2, 1200); tv.showing?.at = 1300; _ = await till { Int(r.position(at: Date())) >= 1300 }; theirs.libraryFetched = false; ok(tv.callers.allSatisfy { $0 == "" }, "叫它的那台不在名单里：没有名字，也不当成人自己点的"); pad.found([["id": "phone2", "name": "iPhone 17 Pro"]])
    pad.heard(["t": "cast", "from": "phone2", "do": "play", "k": 1, "path": "/tv/乙/S3/E05.mkv", "series": "/tv/乙/S3", "ep": 5, "at": 77]); await rest(80); same(r.current?.playing?.title, "某剧 · 第 2 集", "它在找乙要的：甲这边片名不变"); theirs.libraryFetched = true
    ok(await till { r.current == nil } && r.trouble == nil && tv.summons.last?.path == "/tv/乙/S3/E05.mkv", "乙的放起来了：甲不再是遥控器"); same(tv.callers.last ?? nil, "iPhone 17 Pro", "加载画面上写得出是哪台叫的"); await r.start(on: onPad, at: 1200); ok(await till { tv.summons.last?.path == e2 } && tv.summons.last?.position ?? 0 >= 1300, "甲再点：放回自己那一集"); await off()

    // ── 弹层收起来、那边还放着：顶上留一颗小胶囊，点了直接是遥控器 ──
    (phone.glance, phone.fades) = (0.03, 0.15)
    phone.leave(); await on(e2, 100); ok(phone.session == nil, "弹层开着的时候没有"); eyes.cancel(); ok(await till { phone.session != nil }, "一收起来就有")
    same([phone.session?.name, phone.session?.word.on.rawValue, phone.session?.film.path, phone.session.map { String(Int($0.word.at)) }], ["iPad", "playing", e2, "100"], "哪一台、放着、哪一部、第几秒"); asks = air.count("ask"); await rest(100); same(air.count("ask"), asks, "胶囊不在屏上（App 在后台、这台放着片子）：不问")
    var eye = Task { await phone.watchSession() }; ok(await till { air.count("ask") >= asks + 3 }, "在屏上：隔一阵问一句"); tv.showing?.isPaused = true; ok(await till { phone.session?.word.on == .paused }, "那边停着：跟着写已暂停")
    (tv.showing!.path, tv.showing!.episode, tv.showing!.at, tv.showing!.isPaused) = (e3, 3, 45, false); ok(await till { phone.session?.word.path == e3 && phone.session?.word.on == .playing }, "它自己接了下一集：还在"); await rest(200); ok(phone.session != nil, "一直有回话就一直在")
    // 点开：不经过名单，第一眼就是遥控器
    asks = air.count("ask"); r = ExternalRemote(phone.session!)!; (r.pace, r.silence, r.patience) = (0.02, (0.2, 0.3), 0.2)
    ok(r.current?.name == "iPad" && !r.isStarting && r.isBehind && Int(r.position(at: Date())) >= 45, "还没问就已经是它的遥控器；时间是上次听到的，先不让跳"); same([r.current?.playing?.title, r.shown.path], ["某剧（界面） · 第 3 集", e3], "片名、海报是现在这一集")
    tv.showing?.at = 60; eyes = Task { await r.watch() }; ok(await till { !r.isBehind && Int(r.position(at: Date())) >= 60 }, "它一回话就能跳了"); r.toggle(); ok(await till { tv.showing?.isPaused == true } && r.current?.playing?.isPaused == true, "遥控得动")
    // 刚按完就收起来
    r.toggle(); eyes.cancel(); ok(await till { phone.remote == nil } && phone.session?.word.on == .playing, "刚按了接着放就收起来：不退回已暂停"); await rest(80); ok(phone.session?.word.on == .playing && phone.session?.film.path == e2, "晚到的旧回话不算")
    // 另一部片的弹层：看一眼就收起来，这一颗还在；从那儿叫它放别的，换成那一部
    (r, eyes) = sheet(dune); await rest(250); eyes.cancel(); await rest(40); ok(phone.session?.word.path == e3, "点开别的片又收起来：还是原来那一颗")
    (r, eyes) = sheet(dune); await r.start(on: onPad, at: 5); ok(phone.session == nil, "叫它放别的了"); eyes.cancel(); ok(await till { phone.session?.film.path == dune && phone.session?.word.on == .starting }, "还在打开就收起来：写着正在打开"); eye.cancel(); eye = Task { await phone.watchSession() }; _ = await till { tv.showing?.path == dune }; tv.showing?.isStarting = false; ok(await till { phone.session?.word.on == .playing && phone.session?.turn == tv.turn }, "放起来了，记得是哪一次播放")
    tv.show("/ram/别的.mkv"); ok(await till { phone.session == nil }, "那边换了别的看：收走"); _ = await eye.value; asks = air.count("ask"); await rest(80); same(air.count("ask"), asks, "收走了就不再问")
    await on(dune, 100); eyes.cancel(); _ = await till { phone.session != nil }; eye = Task { await phone.watchSession() }; tv.showing = nil; ok(await till { phone.session == nil }, "那边停了、关了：收走"); eye.cancel()
    await on(dune, 100); eyes.cancel(); _ = await till { phone.session != nil }; eye = Task { await phone.watchSession() }; WatchParty.shared.inRoom = true; ok(await till { phone.session == nil }, "那边开始一起看了：叫不动它，收走"); WatchParty.shared.inRoom = false; eye.cancel(); tv.showing = nil
    // 锁着屏的那会儿没有回话不算；回来了还在名单里就马上问。一直见不到的收走
    await on(dune, 100); eyes.cancel(); _ = await till { phone.session != nil }; phone.lost(); air.phoneUp = false; await rest(300); ok(phone.session != nil, "手机锁着：留着"); eye = Task { await phone.watchSession() }; await rest(40); ok(phone.session != nil, "刚解锁、还没连上：从头等"); tv.showing?.isPaused = true; air.phoneUp = true; phone.glance = 5; await rest(40); asks = air.count("ask"); air.meet(); same(air.count("ask"), asks + 1, "一连上马上问，不等下一次"); ok(await till { phone.session?.word.on == .paused }, "现在怎么样就写什么")
    eye.cancel(); phone.glance = 0.03; eye = Task { await phone.watchSession() }; await rest(100); air.padUp = false; phone.found([]); ok(await till { phone.session == nil }, "好一会儿都不在名单里：收走"); eye.cancel(); air.padUp = true; air.meet(); tv.showing = nil
    // 这边停的、接回来放的、划走的、退出登录的
    await on(dune, 100); await r.stop(); eyes.cancel(); await rest(); ok(phone.session == nil, "停了再收起来：没有"); tv.showing = nil
    await on(dune, 100); eyes.cancel(); _ = await till { phone.session != nil }; r = ExternalRemote(phone.session!)!; r.pace = 0.02; eyes = Task { await r.watch() }; phone.lost(); air.phoneUp = false; _ = await r.handOver(); eyes.cancel(); await rest(); ok(phone.session == nil && tv.showing != nil, "断着时接回这台放：那边还没听见，也不再说它在放"); air.phoneUp = true; air.meet(); _ = await till { tv.showing == nil }
    await on(dune, 100); eyes.cancel(); _ = await till { phone.session != nil }; phone.leave(); ok(phone.session == nil && tv.showing != nil, "往上划走：只是不说了，那边照放"); await off()
    await on(dune, 100); eyes.cancel(); _ = await till { phone.session != nil }; phone.clear(); ok(phone.session == nil, "退出登录：收走"); air.meet(); tv.showing = nil

    // ── 同一台不列两遍；电视还在 ──
    store.tvs = [ExternalScreen(id: "s1", name: "iPad", app: "Cuven Max", device: "padE"), ExternalScreen(id: "s2", name: "客厅电视", app: "Emby", device: "tvE")]
    (r, eyes) = sheet(mine7); same(r.screens?.map(\\.name), ["iPad"], "自己的先列出来，不等那台服务器"); ok(await till { r.screens?.map(\\.id) == ["pad", "s2"] }, "同一台 iPad 只列一次，电视在后")
    store.down = true; await rest(80); same(r.problem, nil, "那台服务器连不上：有 iPad 可以挑就不说"); eyes.cancel(); store.down = false
    // 电视正放着这一部：点开也直接是遥控器
    store.tvs[1].playing = .init(item: "7", title: "七", show: nil, position: 500, length: 7200, isPaused: false)
    (r, eyes) = sheet(mine7); ok(await till { r.current?.name == "客厅电视" }, "电视正放着这一部：直接是遥控器"); eyes.cancel(); await rest(); ok(phone.session == nil, "电视上的不留胶囊：不去不停地问那台服务器"); (r, eyes) = sheet(mine7); _ = await till { r.current != nil }; let back = await r.handOver(); ok(store.told == ["stop"], "停的是电视"); same([back?.path, back.map { String(Int($0.position)) }], [mine7, "500"], "那台服务器没记上停在哪儿：按这里看到的接着放"); await rest(60); ok(r.current == nil, "停了以后不又认回来"); eyes.cancel()
    phone.lost(); (r, eyes) = sheet("ext:aaaaaaaa/8"); ok(r.screens == nil, "自己服务器上的、又没有别的设备：等那台服务器回话"); eyes.cancel()
    ok(ExternalRemote("ext:cccccccc/1", title: "x") == nil, "Plex 上的：没有这一项")
  `, `
${cut(code('Cuven/Core/Stores.swift'), 'struct WatchEntry')}
static func entry(_ p: String, _ at: Double) -> WatchEntry { WatchEntry(path: p, name: "", title: "", position: at, duration: 7200, updated: Date()) }
struct Video { var path: String, name: String }
struct Series { var path: String, name: String }
struct Meta { var backdrop: String? }
@MainActor final class PlaybackStore {
    var entries: [String: WatchEntry] = [:]
    func entry(_ p: String) -> WatchEntry? { entries[p] }
    func resumePosition(_ p: String) -> Double? { entries[p].map(\\.position) }
    func absorb(_ l: [WatchEntry], dropping: [String]) { for e in l { entries[e.path] = e } }
}
@MainActor final class AppModel {
    var videos: [Video] = [], series: [Series] = [], seriesMetas: [String: Meta] = [:], libraryFetched = true, seriesFetched = true, playback = PlaybackStore(), refreshed = 0, onRefresh: (() -> Void)?
    func refreshLibrary() async { refreshed += 100; try? await Task.sleep(nanoseconds: 5_000_000) }
    func refreshSeries() async { refreshed += 1; try? await Task.sleep(nanoseconds: 5_000_000); onRefresh?() }
    func video(path: String) -> Video? { videos.first { $0.path == path } }
    func season(path: String) -> Series? { series.first { $0.path == path } }
    func storedTitle(path: String, seriesPath: String?, fallback: String) -> String { seriesPath.flatMap { season(path: $0) }.map { $0.name + "（片库）" } ?? fallback }
    func displayTitle(path: String, seriesPath: String?, fallback: String) -> String { seriesPath.flatMap { season(path: $0) }.map { $0.name + "（界面）" } ?? (seriesPath == nil ? video(path: path).map { String($0.name.prefix { $0 != "." }) } : nil) ?? fallback }
    func rawTitle(_ v: Video) -> String { String(v.name.prefix { $0 != "." }) + "（片库）" }
    func year(_ v: Video) -> Int? { 2024 }
    func backgroundArtString(_ v: Video) -> String? { nil }
}
enum FileName { static func title(_ n: String) -> String { String(n.prefix { $0 != "." }) } }
enum L10n { static func t(_ s: String) -> String { s } }
enum Perf { static func log(_ s: String) {} }
enum DemoData { static let enabled = false }
enum ExternalCloudAPI { static let device = "phone" }
@MainActor final class WatchParty { static let shared = WatchParty(); var inRoom = false }
@MainActor final class MaintenanceLock { static let shared = MaintenanceLock(); var isUp = false }
@MainActor enum StayAwake { static var on = Set<String>(); static func set(_ why: String, _ yes: Bool) { if yes { on.insert(why) } else { on.remove(why) } } }
struct EpisodeFile: Sendable { var ep: Int; var path: String }
final class APIClient: Sendable { static let shared = APIClient(); func episodes(seriesPath s: String) async throws -> [EpisodeFile] { (1...5).map { EpisodeFile(ep: $0, path: s + "/E0\\($0).mkv") } } }
@MainActor final class ExternalMore { static let shared = ExternalMore(); func isExtra(_ p: String) -> Bool { p.hasSuffix("extra") } }
@MainActor final class ExternalShare { static let shared = ExternalShare(); func isGift(_ p: String) -> Bool { p.hasSuffix("gift") } }
@MainActor final class ExternalCloud { static let shared = ExternalCloud(); var answer = true, asks = 0
    var agreed: Bool { ExternalStore.shared.agreed }
    func consent() async -> Bool { if agreed { return true }; asks += 1; ExternalStore.shared.agreed = answer; return answer } }
struct EmbyClient: Sendable {
    enum RemoteOrder: Equatable, Sendable { case pause, resume, toggle, stop, seek(Double) }
    func screens() async throws -> [ExternalScreen] { if await ExternalStore.shared.down { throw ExternalError.unreachable }; return await ExternalStore.shared.tvs }
    func play(_ item: String, source: String?, at: Double, on id: String) async throws {}
    func tell(_ o: RemoteOrder, on id: String) async throws { await ExternalStore.shared.hear("\\(o)") }
}
${cut(code('Cuven/External/EmbyClient+Remote.swift'), 'struct ExternalScreen')}
@MainActor final class ExternalScreens { static let shared = ExternalScreens()
    static func server(_ id: String) -> ExternalServer? { ExternalStore.shared.server(id).flatMap { $0.kind == .emby ? $0 : nil } }
    func offers(_ p: String) -> Bool { false }; func met(_ id: String) {} }
@MainActor final class ExternalStore {
    static let shared = ExternalStore()
    var servers: [ExternalServer] = [], agreed = true, sought: [String] = [], onSeek: (() -> Void)?, tvs: [ExternalScreen] = [], told: [String] = [], down = false
    weak var model: AppModel?
    func server(_ id: String?) -> ExternalServer? { servers.first { $0.id == id } }
    func isSplit(_ p: String) -> Bool { p.hasSuffix("split") }
    func hear(_ s: String) { told.append(s); if s == "stop" { tvs[1].playing = nil } }
    func seek(_ p: String?, film: Int?) async { sought.append(p ?? ""); try? await Task.sleep(nanoseconds: 5_000_000); onSeek?() }
    func pullState(_ s: ExternalServer) async {}
    func media<T: Sendable>(_ s: ExternalServer, _ body: @Sendable (EmbyClient) async throws -> T) async throws -> T { try await body(EmbyClient()) }
    static func plain(_ e: Error) -> ExternalError { e as? ExternalError ?? .badResponse }
    ${cut(code('Cuven/External/ExternalStore.swift'), 'static func first<T: Sendable>(')}
}
/// iPad 上的播放器：被点名、听吩咐
@MainActor final class PlayerCoordinator {
    static let shared = PlayerCoordinator()
    ${cut(pl, 'struct Showing')}
    var showing: Showing?, summons: [WatchEntry] = [], callers: [String?] = [], orders: [String] = [], isSummonable = true, turn = 0
    var held = 0; func pauseForMaintenance() { held += 1 }
    func show(_ p: String) { turn += 1; showing = Showing(path: p, length: 7200, turn: turn) }
    func summoned(_ e: WatchEntry, model: AppModel, by caller: String? = nil) { summons.append(e); callers.append(caller); turn += 1; showing = Showing(path: e.path, series: e.seriesPath, episode: e.episode, at: e.position, length: 7200, isStarting: true, turn: turn) }
    func obey(_ o: EmbyClient.RemoteOrder, turn: Int) {
        guard turn == showing?.turn else { return }
        orders.append("\\(o) \\(turn)")
        switch o { case .pause: showing?.isPaused = true; case .resume, .toggle: showing?.isPaused = false; case .seek(let t): showing?.at = t; case .stop: showing = nil }
    }
}
/// 房间服务：只转认得的那几样，to 换成 from；叫不到的说一声
@MainActor final class Air {
    var log: [[String: Any]] = [], phoneUp = true, padUp = true, deaf = false, slow = 0.0
    let phone: DeviceLink, pad: DeviceLink
    init(_ a: DeviceLink, _ b: DeviceLink) {
        (phone, pad) = (a, b)
        a.send = { [unowned self] o in self.pass(o, "phone") }
        b.send = { [unowned self] o in self.pass(o, "pad") }
    }
    func meet() { phone.found([["id": "pad", "name": "iPad", "e": "padE"]]) }
    func said(_ who: String) -> [String] { log.filter { $0["from"] as? String == who }.compactMap { $0["do"] as? String } }
    func first(_ what: String) -> [String: Any]? { log.first { $0["do"] as? String == what }?.filter { $0.key != "from" } }
    func last(_ what: String) -> [String: Any]? { log.last { $0["do"] as? String == what } }
    func count(_ what: String) -> Int { log.filter { $0["do"] as? String == what }.count }
    func pass(_ o: [String: Any], _ from: String) -> Bool {
        guard phoneUp || from == "pad" else { return false }
        // 真的走一遍 JSON：放不进去的（无穷大、可选值）当场就看得出
        guard let d = try? JSONSerialization.data(withJSONObject: o), var m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { log.append(["do": "坏的"]); return false }
        let to = m.removeValue(forKey: "to") as? String
        m["from"] = from
        var kept = o; kept["from"] = from; log.append(kept)
        let wait = slow
        Task { [m] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e6)) }
            if to != "phone" {
                // 回给别的手机的，不归这一台
                if from == "pad" { return }
                guard padUp, to == "pad" else { return phone.heard(["t": "cast", "from": "pad", "do": "gone", "k": m["k"] ?? 0]) }
                if !deaf { pad.heard(m) }
            } else if phoneUp { phone.heard(m) }
        }
        return true
    }
}
${plain(link)}
@MainActor ${plain(cut(rs, 'final class ExternalRemote')).trim()}
`]);
};
