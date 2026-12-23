// 音轨、字幕：亲手选过的一部一部记着（TrackMemory），播放器里的「跳过片头」「自动跳过片头」（PlayerSkip）
export default ({ read, code, cut, ok, swift }) => {
  const prefs = code('Cuven/Core/TrackPrefs.swift'), player = code('Cuven/Core/Player.swift'), skip = code('Cuven/UI/Player/PlayerSkip.swift'), memory = read('Cuven/Core/TrackMemory.swift');

  swift.push([null, `
    func a(_ tag: String, _ name: String = "", _ m: TrackLabel.Marks = .init()) -> TrackLabel { TrackLabel(tag: tag, name: name, audio: true, m) }
    func s(_ tag: String, _ name: String = "", _ m: TrackLabel.Marks = .init()) -> TrackLabel { TrackLabel(tag: tag, name: name, audio: false, m) }
    // 认是哪一种
    same([a("zh", "国语 · 5.1"), a("zh", "粤语"), a("yue"), a("chi", "台配"), a("cmn-TW"), a("eng"), a("und", "原声")].map(\\.lang), ["zh", "yue", "yue", "zh-TW", "zh-TW", "en", ""], "音轨的语言")
    same([s("zh-Hans"), s("zh", "繁體"), s("chi", "简体中文"), s("zh_HK"), s("zh"), s("yue-Hans"), s("zh-Hans", "粤语（简体）"), s("mul", "繁体中文 + English"), s("eng")].map(\\.lang), ["zh-Hans", "zh-Hant", "zh-Hans", "zh-Hant", "zh", "yue-Hans", "yue-Hans", "zh-Hant", "en"], "字幕的语言")
    same([a("en", "Director's Commentary"), a("en", "", .init(described: true)), a("en", "", .init(auxiliary: true)), a("en")].map(\\.kind), [.commentary, .described, .commentary, nil], "音轨：评论、口述影像")
    same([s("en", "SDH"), s("en", "", .init(hearing: true)), s("en", "", .init(forced: true)), s("en", "英语（强制）"), s("zh-Hans", "简英双语"), s("mul", "简体中文 + English"), s("en", "Success")].map(\\.kind), [.hearing, .hearing, .forced, .forced, .dual, .dual, nil], "字幕：听障、强制、双语；词里碰巧有 cc 的不算")
    // 换一集找同一种
    same(a("ja", "日语").best([a("en"), a("ja", "解说"), a("ja", "日语 · 2.0"), a("ja", "日语")]), 3, "同名的先")
    same(a("ja", "日语").best([a("en"), a("ja", "评论"), a("ja", "日语 · 2.0")]), 2, "没有同名的：同语言，不要评论")
    same(a("en", "Commentary").best([a("en", "English"), a("ja")]), nil, "选过评论音轨，这一集没有：不硬凑")
    same(a("yue").best([a("zh", "国语"), a("zh", "粤语 5.1")]), 1, "粤语")
    same(a("yue").best([a("zh", "国语")]), nil, "粤语不拿国语顶")
    same(a("und", "原声").best([a("und", "国配"), a("und", "原声")]), 1, "没写语言的只认名字")
    same(a("und").best([a("und")]), nil, "什么都没写的不认")
    same(s("zh-Hans").best([s("zh-Hant"), s("zh"), s("en")]), 1, "简体：没写简繁的也行，繁体不行")
    same(s("zh-Hans").best([s("zh-Hant"), s("en")]), nil, "只有繁体：照首选项")
    same(s("en", "SDH").best([s("en", "", .init(forced: true)), s("en")]), 1, "听障的没有：普通的")
    same(s("mul", "简体中文 + English").best([s("en"), s("zh-Hans"), s("mul", "简体中文 + 日本語")]), 2, "并成的那条")
    same(s("mul", "简体中文 + English").best([s("en"), s("zh-Hans")]), 1, "这一集凑不成双语：中文那条")
    // 记几百部
    var b = TrackBook()
    b.change(["tv1", "ext:a/tv/9"], now: 1) { $0.audio = a("ja") }
    same(b.choice(["ext:a/tv/9"])?.audio?.lang, nil, "只记在准的那个名下")
    same(b.choice(["tv1"])?.audio?.lang, "ja", "记住了")
    b.change(["ext:a/tv/9"], now: 1) { $0.off = true }
    b.change(["tv2", "ext:a/tv/9"], now: 2) { $0.audio = a("en") }
    same([b.choice(["tv2"])?.off, b.choice(["ext:a/tv/9"])?.off], [true, nil], "后来才认出编号：以前按路径记的搬过去")
    b.change(["tv1"], now: 3) { $0.audio = nil }
    same(b.choice(["tv1"]), nil, "选回首选项那条：忘掉")
    b.change([], now: 3) { $0.off = true }
    for i in 0..<400 { b.change(["m\\(i)"], now: Double(10 + i)) { $0.off = true } }
    same(b.list.count, TrackBook.limit, "最多记这么多")
    same([b.choice(["tv2"]) == nil, b.choice(["m99"]) == nil, b.choice(["m399"])?.off == true], [true, true, true], "丢最早的")
    b.change(["ext:a/7"], now: 999) { $0.off = true }
    b.drop(prefix: "ext:a/")
    same(b.choice(["ext:a/7"]), nil, "移除了那台服务器")
    let again = (try? JSONEncoder().encode(b)).flatMap { try? JSONDecoder().decode(TrackBook.self, from: $0) }
    same(again, b, "存得下、读得回")
  `, `${cut(memory, 'struct TrackLabel')}
${cut(memory, 'struct TrackChoice')}
${cut(memory, 'struct TrackBook')}
enum TrackPrefs {
${cut(prefs, 'static func canonical(')}
${prefs.slice(prefs.indexOf('    private static let iso639_2'), prefs.indexOf('    ]\n', prefs.indexOf('    private static let iso639_2')) + 6)}
}
enum ExternalTongue {
${cut(code('Cuven/External/ExternalText.swift'), 'static func isDual(')}
}`]);

  // 系统、App 自己换的，一起看里换的，不当成人选的
  const watch = code('Cuven/Core/TrackWatch.swift');
  ok(/guard armed else \{ return \}/.test(watch) && /guard !isBusy\(\)/.test(watch), '放起来以后才看；重连、一起看时变了不记');
  ok(/trackWatch\.isBusy = .*recovering.*reloadTask != nil.*WatchParty\.shared\.inRoom/.test(player), '什么时候不算人选的');
  ok(/trackWatch\.stop\(flush: true\)[\s\S]{0,400}TrackMemory\.shared\.begin\(trackKeys\(req\)\)/.test(cut(player, 'private func begin(')) || cut(player, 'private func begin(').indexOf('trackWatch.stop(flush: true)') < cut(player, 'private func begin(').indexOf('TrackMemory.shared.begin('), '换集：先把上一集刚选的记完，再换到这一集名下');
  ok(/isExtra\(req\.path\)/.test(cut(player, 'private func trackKeys(')), '预告片、花絮不记');
  ok(/TrackMemory\.shared\.forgetAll\(\)/.test(cut(code('Cuven/Core/Account.swift'), 'private func clearLocal(')), '退出登录就清掉');
  ok(/TrackMemory\.shared\.forget\(server: id\)/.test(cut(code('Cuven/External/ExternalStore.swift'), 'func remove(')), '移除服务器：它的那几部不留');
  const sync = code('Cuven/Core/CloudSync.swift');
  ok(!/cuven_track_choices|auto_skip_intro/.test(sync), '记着的、自动跳过片头都只在这台设备上');

  // 自动跳过片头
  ok(/AppStorage\(PlayerSkip\.autoKey\) private var autoSkipIntro = false/.test(code('Cuven/UI/AccountView.swift')), '默认关着');
  const check = cut(skip, 'func check(');
  ok(/bool\(forKey: Self\.autoKey\), !WatchParty\.shared\.inRoom/.test(check) && check.indexOf('isInPictureInPicture') < check.indexOf('auto.skip'), '一起看里不自己跳；看不见「返回片头」的地方也不跳');
};
