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

  // ── 一起看放分享的影片（Emby / Jellyfin）。分享出去、收进来、换票整条走一遍的在 share.mjs ──
  const share = code('Cuven/External/ExternalShare.swift'), http = code('Cuven/External/ExternalHTTP.swift'), pl = code('Cuven/Core/Player.swift');
  const host = cut(engine, 'func hostAndInvite('), move = cut(engine, 'private func reshare(');
  ok(host.indexOf('ExternalShare.shared.allowed(given)') > 0 && host.indexOf('ExternalShare.shared.allowed(given)') < host.indexOf('createRoom('), '没同意过的不建房、不登录');
  ok(move.indexOf('ExternalShare.shared.allowed(req)') > 0 && move.indexOf('ExternalShare.shared.allowed(req)') < move.indexOf('.key(for: req)'), '一起看时换一部：也先问同意');
  ok(/if isGift\(req\.path\) \{ return true \}\s*return await ExternalCloud\.shared\.consent\(\)/.test(cut(share, 'func allowed(')), '自己服务器上的要同意；朋友分享来的没有自己的东西要交，不问');
  ok(!/Perf\.log\([^\n]*\\\((s|c|l|line|server|token|user|password|r)\b/.test(share) && !/plog\([^\n]*(token|base|url)/i.test(share), '诊断里没有地址、账户、令牌');
  ok(!/UserDefaults|DiskCache/.test(share) && /Keychain\.set/.test(cut(share, 'extension ExternalVault {')), '交给云端的那个登录只放钥匙串');
  ok(/"Cookie", ExternalLoan\.header\]/.test(http), '跳到别的主机时，票也去掉');
  ok(!/isBorrowed|ExternalShare/.test(cut(pl, 'private func saveProgress()') + cut(pl, 'private func finished()')), '朋友分享来的和自己的一样记进度');
  ok(/client: nil\)/.test(cut(share, 'private func opened(')), '不往别人的服务器报进度');
  swift.push([['Cuven/External/ExternalLoan.swift', 'Cuven/External/ExternalModels.swift', 'Cuven/Core/TitleText.swift'], `
    func server(_ base: String, _ lines: [ExternalLine]? = nil, trusted: String? = nil) -> ExternalServer {
        var s = ExternalServer(id: "ab12cd34", kind: .emby, name: "n", base: base, username: "u", trusted: trusted); s.lines = lines; return s
    }
    for b in ["http://192.168.1.2:8096", "https://8.8.8.8", "http://nas:8096", "https://nas.local", "http://[fd00::1]:8096", "https://box.ts.net", "https://nas.local.", ""] { ok(isHome(b), "云端连不上：" + b) }
    for b in ["https://emby.example.com", "http://m.example.com:8096/emby", "https://1.example.com"] { ok(!isHome(b), "云端连得上：" + b) }
    ok(line(server("http://192.168.1.2:8096")) == nil, "只有家里的地址：没有能用的线路")
    same(line(server("https://a.example.com", trusted: "ff"))?.trusted, "ff", "只有一条的：就是它，认过的证书带着")
    let home = ExternalLine(base: "http://192.168.1.2:8096"), a1 = ExternalLine(base: "https://a.example.com"), b1 = ExternalLine(base: "https://b.example.com")
    same(line(server(home.base, [home, .init(base: "http://a.example.com"), b1]))?.base, "https://b.example.com", "正在用家里的那条：换外网的，加密的在前")
    same(line(server("https://a.example.com", [.init(base: "https://a.example.com", trusted: "ff"), b1], trusted: "ff"))?.base, "https://b.example.com", "自签证书的排后面")
    same([a1.base, b1.base, home.base].map { line(server($0, [home, a1, b1]))?.base }, Array(repeating: "https://a.example.com", count: 3), "都行的照名单的先后，不管手机这会儿用着哪条：换一次就要重新登录一次")
    same(lines(server(home.base, [home, .init(base: "http://d.example.com", trusted: "ff"), .init(base: "https://c.example.com", trusted: "ff"), .init(base: "HTTP://e.example.com"), b1, a1])).map(\\.base),
         ["https://b.example.com", "https://a.example.com", "HTTP://e.example.com", "https://c.example.com", "http://d.example.com"], "几条线路的先后：加密的、没加密的、自签的；家里的不在里面")
    ok(sameShow("ext:ab12cd34/tv/9/1", "ext:ab12cd34/tv/9/2") && !sameShow("ext:ab12cd34/tv/9/1", "ext:ffffffff/tv/9/1") && !sameShow("/tv/x", "/tv/x") && !sameShow(nil, nil), "同一部剧的两季")
    ok(publicArt("https://image.tmdb.org/t/p/w342/a.jpg") != nil && publicArt("https://x.cuven.us/a.jpg") != nil && publicArt("https://is1-ssl.mzstatic.com/a.jpg") != nil, "TMDB、Cuven、Apple 的海报可以发")
    for u in ["https://emby.example.com/Items/1/Images/Primary", "http://image.tmdb.org/a", "https://image.tmdb.org.example.com/a", "https://notcuven.us/a", "https://notmzstatic.com/a", "https://u:p@image.tmdb.org/a"] { ok(publicArt(u) == nil, "不发：" + u) }

    // 清单和票
    typealias Item = ExternalDesk.Item
    let desk = ExternalDesk(), a = "ext:ab12cd34/1", b = "ext:ab12cd34/2~x/y&z", raw = "[{'n':3,'path':'ext:ab12cd34/9','name':'a.mkv','container':'MKV','size':0,'duration':0,'ep':2,'last':3,'title':'一','subs':[{'n':0,'ext':'ass','lang':'','name':''},{'n':1,'ext':'srt','lang':'zh','name':'简体'}]},{'n':4,'path':'ext:ab12cd34/8','name':'b','container':'','size':5000000000,'duration':61.5,'label':'番外','subs':[]}]"
    let got = (try? JSONDecoder().decode([Item].self, from: Data(raw.replacingOccurrences(of: "'", with: "\\"").utf8))) ?? []
    same(got, [Item(n: 3, path: "ext:ab12cd34/9", name: "a.mkv", container: "mkv", ep: 2, last: 3, title: "一", subs: [.init(n: 0, ext: "ass"), .init(n: 1, ext: "srt", lang: "zh", name: "简体")]),
               Item(n: 4, path: "ext:ab12cd34/8", name: "b", size: 5_000_000_000, duration: 61.5, label: "番外")], "云端回的清单：写 0 的、空的当没有")
    func items(_ paths: [String]) -> [Item] { paths.enumerated().map { Item(n: $0.offset, path: $0.element, name: "x.mkv", container: "mkv") } }
    desk.put("S1", ticket: "T1", items: items([a, b]))
    same(desk.item(b)?.n, 1, "收下清单"); same(desk.pass(b), .init(share: "S1", n: 1, ticket: "T1"), "哪一份、第几条、哪张票")
    /// 换票的那一头：问过哪几份、怎么答
    final class Renew: @unchecked Sendable { var asked: [String] = [], answer: (String) -> ExternalLoan.Renewed = { _ in .offline } }
    let renew = Renew(), loan = ExternalLoan(desk: desk, base: "https://watch.example") { renew.asked.append($0); return renew.answer($0) }
    final class Log: @unchecked Sendable { var seen: [String] = [], dropped = 0 }
    let log = Log()
    func go(_ u: URL?, _ reply: @escaping (String) -> Int) async -> String {
        log.seen = []; log.dropped = 0; renew.asked = []
        do {
            let got: Int = try await loan.open(URLRequest(url: u ?? URL(string: "x:")!), status: { $0 }, drop: { _ in log.dropped += 1 }) { r in
                let t = r.value(forHTTPHeaderField: ExternalLoan.header) ?? "-"
                log.seen.append((r.url?.absoluteString ?? "") + " " + t)
                return reply(t)
            }
            return String(got)
        } catch { return (error as? ExternalError)?.code ?? "?" }
    }
    var r = await go(loan.url(b)) { _ in 206 }
    same(r + " " + log.seen.joined(), "206 https://watch.example/v1/share/film/1 T1", "地址按清单现拼，票放在头里")
    r = await go(loan.url(a, sub: 2)) { _ in 200 }
    same(log.seen, ["https://watch.example/v1/share/film/0/subs/2 T1"], "字幕")
    for u in ["https://evil.example/film?p=" + a, "https://watch.example.evil.example/film?p=" + a, "https://watch.example/v1/rooms?p=" + a] {
        r = await go(URL(string: u)) { _ in 200 }
        ok(r != "200" && log.seen.isEmpty, "别的地址：票不发出去 " + u)
    }
    renew.answer = { _ in desk.put("S1", ticket: "T2", items: items([b, a])); return .fresh }
    r = await go(loan.url(a)) { $0 == "T1" ? 401 : 206 }
    same(log.seen, ["https://watch.example/v1/share/film/0 T1", "https://watch.example/v1/share/film/1 T2"], "票到时候了：换一张，位置也照新的清单"); same(r, "206", "接着读"); same(renew.asked, ["S1"], "换一次"); same(log.dropped, 1, "不要的回应关掉")
    r = await go(loan.url(a)) { _ in 206 }; same(renew.asked, [], "换好以后不再换")
    renew.answer = { _ in desk.put("S1", ticket: "T3", items: items([a, b])); return .fresh }
    r = await go(loan.url(a)) { _ in 401 }
    same(r + " \\(log.seen.count) \\(renew.asked.count)", "unreachable 2 1", "刚换的又不认：不一直换，算连不上"); ok(desk.item(a) != nil, "清单还在")
    renew.answer = { _ in .offline }
    r = await go(loan.url(a)) { _ in 401 }
    same(r + " \\(log.seen.count)", "unreachable 1", "这会儿问不到：同一张不反复试，算连不上（播放器会再来）"); ok(desk.item(a) != nil, "清单还在，有网了接着放")
    for c in [200, 403, 404, 416, 429, 502] { r = await go(loan.url(a)) { _ in c }; same(r + " \\(renew.asked.count) \\(log.dropped)", "\\(c) 0 0", "别的回答原样交回去：\\(c)") }
    // 同一部有两个人分享过
    desk.put("S2", ticket: "U1", items: items([a]))
    r = await go(loan.url(a)) { _ in 206 }; same(log.seen, ["https://watch.example/v1/share/film/0 U1"], "后来的那份在前")
    renew.answer = { $0 == "S2" ? .gone(expired: true) : .offline }
    r = await go(loan.url(a)) { $0 == "U1" ? 410 : 206 }
    same(r + " " + log.seen.map { String($0.suffix(2)) }.joined(separator: " "), "206 U1 T3", "一个人停了：接着放另一份，不断"); same(desk.pass(a)?.share, "S1", "停了的那份拿掉")
    renew.answer = { _ in .gone(expired: true) }; r = await go(loan.url(a)) { _ in 410 }
    same(r, ExternalError.lent(expired: true).code, "只是过期：照这个说"); ok(desk.item(a) == nil && desk.item(b) == nil, "没得放了")
    r = await go(loan.url(a)) { _ in 206 }; ok(r == ExternalError.lent(expired: false).code && log.seen.isEmpty, "手上没有的：不去取")
    desk.put("S3", ticket: "V1", items: items([a])); renew.answer = { _ in .gone(expired: false) }
    r = await go(loan.url(a)) { _ in 410 }; same(r, ExternalError.lent(expired: false).code, "停止分享了：照这个说")
    desk.put("S3", ticket: "V1", items: items([a])); desk.drop("S3"); ok(desk.item(a) == nil, "拿掉一份"); desk.put("S4", ticket: "W1", items: items([a, b])); desk.clear(); ok(desk.pass(b) == nil, "换了人：全忘掉")
    // 换票的这会儿里播放器关了
    desk.put("S5", ticket: "X1", items: items([a]))
    let job = Task { () -> String in
        do { return String(try await loan.open(URLRequest(url: loan.url(a)!), status: { $0 }, drop: { _ in }) { _ -> Int in withUnsafeCurrentTask { $0?.cancel() }; return 401 }) } catch { return (error as? ExternalError)?.code ?? "?" }
    }
    same(await job.value, ExternalError.cancelled.code, "取消了的不算出错")
  `, `
${['static func isHome(', 'static func lines(', 'static func line(', 'static func sameShow(', 'static func publicArt('].map(m => cut(share, m).replace('nonisolated ', '')).join('\n')}`]);
};
