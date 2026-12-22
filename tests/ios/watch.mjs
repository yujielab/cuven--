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
};
