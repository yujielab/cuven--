// 一起看：引擎的行为在 tests/watch-sim.mjs 里真的跑（配假的播放器和房间服务器），这里只查界面和接线的几处；
// 还有播放器收起、半折面板接手时的两处接线
export default ({ code, cut, ok, swift }) => {
  const views = code('Cuven/UI/WatchPartyViews.swift'), engine = code('Cuven/Core/WatchParty.swift');
  const tip = cut(views, 'struct WatchTip: View');
  ok(/\n {12}Text\(L\("您可以按住上方播放按钮邀请好友同您一起观看"\)\)/.test(tip), '详情页那句提示一直在（用户定的），不放在条件里');
  ok(/if let room \{[\s\S]*?detail-watch-return[\s\S]*?\n {12}\}\n {12}Text\(/.test(tip), '回到一起看的入口是上面多出来的一行，不顶掉那句提示');
  ok(!/房间码|房间号/.test([...views.matchAll(/L\("([^"]*)"/g)].map(m => m[1]).join('\n')), '界面上不提房间码');

  const player = code('Cuven/Core/Player.swift');
  ok(/isBeingDismissed[\s\S]*?remote\.follow\(nil, handedOff: false/.test(cut(player, 'override func viewDidDisappear')), '播放器收起时把耳机键还回去');
  const bind = cut(code('Cuven/UI/Player/PlayerViewModel.swift'), 'private func bind()');
  ok(bind.indexOf('unbind()') >= 0 && bind.indexOf('unbind()') < bind.indexOf('volumeObservation ='), '半折面板：先拆旧的再挂音量，刚挂上的不被拆掉');

  swift.push([null, `
    let film = LastRoom(code: "A", path: "/m/a.mkv", seriesPath: nil, uid: "u", me: "d", joined: Date(), inside: true)
    ok(film.isAbout("/m/a.mkv"), "回到一起看：电影按文件路径认")
    ok(!film.isAbout("/m/b.mkv"), "别的电影的详情页上不出")
    let show = LastRoom(code: "B", path: "/tv/x/e2.mkv", seriesPath: "/tv/x", uid: "u", me: "d", joined: Date(), inside: false)
    ok(show.isAbout("/tv/x"), "剧集按那一季的目录认")
    let back = (try? JSONEncoder().encode(show)).flatMap { try? JSONDecoder().decode(LastRoom.self, from: $0) }
    same(back, show, "存在本机、重开后读得回来")
  `, cut(engine, 'struct LastRoom: Codable')]);

  // ── 一起看借用自己的服务器（Emby / Jellyfin）──
  const share = code('Cuven/External/ExternalShare.swift'), http = code('Cuven/External/ExternalHTTP.swift'), pl = code('Cuven/Core/Player.swift');
  const host = cut(engine, 'func hostAndInvite(');
  ok(host.indexOf('ExternalCloud.shared.consent()') > 0 && host.indexOf('ExternalCloud.shared.consent()') < host.indexOf('createRoom('), '没同意过的不建房、不登录');
  ok(!/Perf\.log\([^\n]*\\\((s|c|l|line|server|token|user|password|r)\b/.test(share) && !/plog\([^\n]*(token|base|url)/i.test(share), '诊断里没有地址、账户、令牌');
  ok(!/token/i.test(cut(share, 'private struct Mark')) && !/base|url/i.test(cut(share, 'private struct Mark')), '记在本机的没有令牌、没有地址');
  ok(/"Cookie", ExternalLoan\.header\]/.test(http), '跳到别的主机时，票也去掉');
  ok(/isBorrowed\(req\.path\) \{ return \}/.test(cut(pl, 'private func saveProgress()')) && /if ExternalShare\.shared\.isBorrowed\(req\.path\)/.test(cut(pl, 'private func finished()')), '借来放的不记进度');
  ok(/client: nil\)/.test(cut(share, 'private func opened(')), '借来放的不往服务器报进度');
  swift.push([['Cuven/External/ExternalLoan.swift', 'Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    func server(_ base: String, _ lines: [ExternalLine]? = nil, trusted: String? = nil) -> ExternalServer {
        var s = ExternalServer(id: "ab12cd34", kind: .emby, name: "n", base: base, username: "u", trusted: trusted); s.lines = lines; return s
    }
    for b in ["http://192.168.1.2:8096", "https://8.8.8.8", "http://nas:8096", "https://nas.local", "http://[fd00::1]:8096", "https://box.ts.net", "https://nas.local.", ""] { ok(isHome(b), "云端连不上：" + b) }
    for b in ["https://emby.example.com", "http://m.example.com:8096/emby", "https://1.example.com"] { ok(!isHome(b), "云端连得上：" + b) }
    ok(line(server("http://192.168.1.2:8096")) == nil, "只有家里的地址：没有能用的线路")
    same(line(server("http://192.168.1.2:8096", [.init(base: "http://a.example.com"), .init(base: "https://b.example.com")]))?.base, "https://b.example.com", "正在用家里的那条：换外网的，加密的在前")
    same(line(server("https://a.example.com", [.init(base: "https://b.example.com")], trusted: "ff"))?.base, "https://b.example.com", "自签证书的排后面")
    same(line(server("https://a.example.com", [.init(base: "https://b.example.com")]))?.base, "https://a.example.com", "都行的用正在用的")
    ok(sameShow("ext:ab12cd34/tv/9/1", "ext:ab12cd34/tv/9/2") && !sameShow("ext:ab12cd34/tv/9/1", "ext:ffffffff/tv/9/1") && !sameShow("/tv/x", "/tv/x") && !sameShow(nil, nil), "同一部剧的两季")
    ok(publicArt("https://image.tmdb.org/t/p/w342/a.jpg") != nil && publicArt("https://x.cuven.us/a.jpg") != nil && publicArt("https://is1-ssl.mzstatic.com/a.jpg") != nil, "TMDB、Cuven、Apple 的海报可以发")
    for u in ["https://emby.example.com/Items/1/Images/Primary", "http://image.tmdb.org/a", "https://image.tmdb.org.example.com/a", "https://notcuven.us/a", "https://notmzstatic.com/a", "https://u:p@image.tmdb.org/a"] { ok(publicArt(u) == nil, "不发：" + u) }

    // 清单和票
    let desk = ExternalDesk(), a = "ext:ab12cd34/1", b = "ext:ab12cd34/2~x/y&z"
    func list(_ t: String, _ paths: [String]) -> [String: Any] { ["ticket": t, "items": paths.enumerated().map { ["n": $0.offset, "path": $0.element, "container": "MKV", "size": 0, "subs": [["n": 0, "ext": "ass"]]] as [String: Any] }] }
    ok(desk.put(list("T1", [a, b]), room: "R") && desk.item(b)?.n == 1 && desk.item(a)?.size == nil && desk.item(a)?.container == "mkv", "收下清单")
    var loan = ExternalLoan(desk: desk, base: "https://watch.example"); loan.patience = 0.3; loan.step = 0.05
    final class Log: @unchecked Sendable { var seen: [String] = [] }
    let log = Log()
    func go(_ u: URL?, _ reply: @escaping (String) -> Int) async -> String {
        log.seen = []
        do {
            let got: Int = try await loan.open(URLRequest(url: u ?? URL(string: "x:")!), status: { $0 }, drop: { _ in }) { r in
                let t = r.value(forHTTPHeaderField: ExternalLoan.header) ?? "-"
                log.seen.append((r.url?.absoluteString ?? "") + " " + t)
                return reply(t)
            }
            return String(got)
        } catch { return (error as? ExternalError)?.code ?? "?" }
    }
    var r = await go(loan.url(b)) { _ in 206 }
    same(r + " " + log.seen.joined(), "206 https://watch.example/v1/rooms/R/film/1 T1", "地址按清单现拼，票放在头里")
    r = await go(loan.url(a, sub: 2)) { _ in 200 }
    same(log.seen, ["https://watch.example/v1/rooms/R/film/0/subs/2 T1"], "字幕")
    r = await go(URL(string: "https://evil.example/film?p=" + a)) { _ in 200 }
    ok(r != "200" && log.seen.isEmpty, "别的主机：票不发出去")
    r = await go(loan.url(a)) { t in if t == "T1" { desk.put(list("T2", [b, a]), room: "R"); return 401 }; return 206 }
    same(log.seen, ["https://watch.example/v1/rooms/R/film/0 T1", "https://watch.example/v1/rooms/R/film/1 T2"], "票作废：等新的，位置也照新的清单")
    r = await go(loan.url(a)) { _ in 403 }
    same(r + " \\(log.seen.count)", "unreachable 1", "没有新的票：同一张不反复试，等够了算连不上")
    desk.put(nil, room: "R"); r = await go(loan.url(a)) { _ in 206 }
    ok(r == "unreachable" && log.seen.isEmpty && desk.items.isEmpty, "收回了：不再去取")
  `, `
${['static func isHome(', 'static func line(', 'static func sameShow('].map(m => cut(share, m).replace('nonisolated ', '')).join('\n')}
${cut(engine, 'static func publicArt(').replace('nonisolated ', '')}`]);
};
