// 追剧：哪一集算刚到的、说没说过、今天排最前；分集那一排最后「下一集哪天播」
export default ({ read, code, cut, ok, swift }) => {
  const ne = code('Cuven/Core/NewEpisodes.swift'), nt = code('Cuven/Core/NewTitles.swift'), st = code('Cuven/Core/Stores.swift'), web = code('Cuven/UI/WebDetail.swift');
  ok(!/requestAuthorization|AppStorage/.test(ne) && /NewTitles\.wanted/.test(ne), '跟新片通知同一个开关，自己不去问权限');
  ok(/lead\(l\.filter \{ seen\.insert\(continueKey\(\$0\)\)\.inserted \}\)/.test(st), '继续观看：先去掉重复的，再把今天刚到的排前面（不会顶掉在别处正看着的那一条）');
  ok(/NewTitles\.check\(self\)\s*Task \{ await NewEpisodes\.shared\.library\(ownSeries, self\) \}/.test(st), '剧集表取到了就看一眼');
  ok(/if wanted \{ await ExternalStore\.shared\.peek\(\) \}/.test(nt), '开关关着：后台不去问用户的服务器');
  ok(/if let next = NextAir\.after\(files, info\)/.test(web), '分集那一排的最后一张');

  swift.push([null, `
    let t0 = 1_780_000_000.0, day = 86_400.0
    func e(_ n: Int, _ pos: Double = 2700, ago: Double = 1, hidden: Bool? = nil) -> WatchEntry { WatchEntry(path: "E\\(n)", position: pos, duration: 2700, updated: Date(timeIntervalSince1970: t0 - ago * day), seriesPath: "S", episode: n, hidden: hidden) }
    func files(_ n: [Int]) -> [EpisodeFile] { n.map { EpisodeFile(ep: $0, path: "E\\($0)") } }
    ok(EpisodeBook.isCaughtUp(e(5), now: t0), "看到头了：追着")
    ok(EpisodeBook.isCaughtUp(e(5, 2484), now: t0) && !EpisodeBook.isCaughtUp(e(5, 2400), now: t0), "看到片尾字幕就关掉的（92%）：卡上写「已看」，也算看到头")
    ok(!EpisodeBook.isCaughtUp(e(5, 900), now: t0) && !EpisodeBook.isCaughtUp(e(5, ago: 91), now: t0) && !EpisodeBook.isCaughtUp(e(5, hidden: true), now: t0), "没看完的、三个月没看的、拿掉的：不算")

    var b = EpisodeBook()
    b.note([("S", 5, t0)], now: t0)
    ok(b.steps.isEmpty && b.counts == ["S": 5], "头一次只记下")
    b.note([("S", 5, t0)], now: t0)
    ok(b.steps.isEmpty, "集数没变：换成更好的版本不算")
    b.note([("S", 7, t0 + 3600)], now: t0 + 7200)
    same(b.steps["S"] ?? [], [.init(from: 5, at: t0 + 3600)], "多了两集：记下从哪一集起、什么时候")
    ok(b.isNew("S", index: 5, after: e(5), now: t0 + 5 * day) && !b.isNew("S", index: 4, after: e(4), now: t0 + 5 * day), "第 6 集是新的，第 5 集早就有")
    ok(!b.isNew("S", index: 5, after: e(5, ago: -1), now: t0 + 5 * day), "一天以后才看完第 5 集的：那时第 6 集已经在了")
    ok(b.isNew("S", index: 5, after: e(5, ago: -0.1), now: t0 + 5 * day), "放着第 5 集的时候到的：算")
    b.note([("S", 0, nil)], now: t0 + 8000); b.note([("S", 7, nil)], now: t0 + 9000)
    same(b.steps["S"]?.count, 1, "一时没列出来又回来的：不算新的")
    b.note([("S", 7, nil), ("S2", 3, t0 + 4 * day)], now: t0 + 5 * day)
    ok(b.isNew("S2", index: 0, after: e(7, ago: -2), now: t0 + 5 * day), "新的一季")
    ok(!b.isNew("S2", index: 1, after: e(7, ago: -2), skips: true, now: t0 + 4.1 * day) && b.isNew("S2", index: 1, after: e(7, ago: -2), skips: true, now: t0 + 4.5 * day), "中间缺着的：等六小时再算")
    b.note([], now: t0 + 16 * day)
    same(Array(b.steps.keys), ["S2"], "两周以前的忘掉")

    same(EpisodeBook.next(after: 5, in: files([7, 6, 1, 2, 3, 4, 5])).map { "\\($0.index) \\($0.file.path)" }, "5 E6", "接着看的是第 6 集，不是最新的")
    same(EpisodeBook.next(after: 5, in: files([5, 5, 6])).map(\\.index), 1, "同一集有两份的算一集")
    ok(EpisodeBook.next(after: 7, in: files([1, 7])) == nil && EpisodeBook.next(after: 1, in: [EpisodeFile(ep: 2, path: "x", label: "2024-05-06")]) == nil, "后面没有了的、按日期播的：没有")

    ok(b.tell(["t1|1|6", "ext:a/tv/1/1|1|6"], now: t0) && !b.tell(["ext:a/tv/1/1|1|6"], now: t0) && !b.tell(["t1|1|6", "ext:b/tv/9/1|1|6"], now: t0), "同一集只说一次，哪台服务器的都算")
    ok(!b.tell(["ext:b/tv/9/1|1|6"], now: t0), "跟着记下的叫法以后也认")
    for i in 0..<900 { _ = b.tell(["k\\(i)"], now: t0 + Double(i)) }
    ok(b.told.count <= 800 && b.told["k899"] != nil, "不会越记越多")

    b.arrive("E6", now: t0)
    same(EpisodeBook.lead([e(1, 900), e(6, 0), e(2, 900)], b.today, now: t0 + 3600).map(\\.path), ["E6", "E1", "E2"], "今天刚到的排最前，别的不变")
    same(EpisodeBook.lead([e(1, 900), e(6, 0)], b.today, now: t0 + 1.1 * day).map(\\.path), ["E1", "E6"], "过了一天照原来的先后")
    same(EpisodeBook.lead([e(1, 900), e(6, 700)], b.today, now: t0 + 3600).map(\\.path), ["E1", "E6"], "开始看了的照平常排")
    same([EpisodeBook.isFresh(e(6, 0), b.today, now: t0 + 3600), EpisodeBook.isFresh(e(6, 700), b.today, now: t0 + 3600), EpisodeBook.isFresh(e(6, 0), b.today, now: t0 + 1.1 * day), EpisodeBook.isFresh(e(5, 0), b.today, now: t0)], [true, false, false, false], "「新一集」：今天刚到、还没开始看的")
    same(EpisodeBook.lead([e(1, 900), e(6, 0), e(7, 0)], ["E6": t0, "E7": t0 + 60], now: t0 + 3600).map(\\.path), ["E7", "E6", "E1"], "今天到了两部的：后到的在前")
    b.arrive("E6", now: t0 + 0.9 * day)
    same(b.today["E6"], t0, "又看到一次：不从头算一天")

    // 清单重收以后（认名字的规矩改了），原来就有的几集换了季：不是新到的
    var m = EpisodeBook()
    m.note([("鬼灭/1", 3, t0)], now: t0)
    m.refile(["鬼灭/1": -3, "鬼灭/202301": 3])
    m.note([("鬼灭/202301", 3, t0 + day), ("鬼灭/202304", 2, t0 + day)], now: t0 + day)
    ok(m.counts?["鬼灭/1"] == nil && m.steps["鬼灭/202301"] == nil && m.steps["鬼灭/202304"] == [.init(from: 0, at: t0 + day)], "换了季的照旧算有的，头一回看到的那一季才是新的")
    m.note([("鬼灭/202301", 4, t0 + 2 * day)], now: t0 + 2 * day)
    same(m.steps["鬼灭/202301"] ?? [], [.init(from: 3, at: t0 + 2 * day)], "以后真的多了一集：照样说")
    var none = EpisodeBook(); none.refile(["鬼灭/1": -3]); ok(none.counts == nil, "还没记过的：不管")
    same([EpisodeBook.text("狂飙", season: 2, episode: 3), EpisodeBook.text("脱口秀大会", season: 2023, episode: 4), EpisodeBook.text("鬼灭之刃", season: 202304, episode: 3)],
         ["《狂飙》第 2 季第 3 集可以看了", "《脱口秀大会》2023 年第 4 集可以看了", "《鬼灭之刃》2023 年 4 月第 3 集可以看了"], "通知里：按年份、按月份放的不写第几季")

    // 下一集哪天播
    func eps(_ l: [Int: String?]) -> [Int: SeasonEpisode] { l.mapValues { SeasonEpisode(airDate: $0) } }
    let cal = Calendar.current, now = cal.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 21))!
    func air(_ l: [Int: String?], _ have: [Int] = [1, 2, 3, 4, 5]) -> String? {
        NextAir.after(files(have), eps(l), now: now).map { a in let c = cal.dateComponents([.month, .day], from: a.day); return "\\(a.episode) \\(c.month!)-\\(c.day!)" }
    }
    same(air([5: "2026-12-19", 6: "2026-12-26", 7: "2027-01-02"]), "6 12-26", "手上最后一集的后面那一集")
    same(air([6: "2026-12-23"]), "6 12-23", "今天播的也写")
    ok(air([6: "2026-12-22", 7: "2026-12-29"]) == nil, "第 6 集已经播了、只是还没有：不说")
    ok(air([6: nil]) == nil && air([6: ""]) == nil && air([6: "2027-04-02"]) == nil && air([5: "2026-12-19"]) == nil, "不知道哪天、三个月以外、这一季播完了：不说")
    ok(air([6: "2026-12-26"], []) == nil, "一集都没有：不说")
    ok(NextAir.after([EpisodeFile(ep: 1, path: "x", label: "2026-12-20")], eps([2: "2026-12-26"]), now: now) == nil, "按日期播的：编的号对不上，不说")
    same(NextAir.after([EpisodeFile(ep: 4, path: "x", last: 5)], eps([5: "2026-12-26", 6: "2026-12-27"]), now: now)?.episode, 6, "一个文件里有两集的照后面那一集")
  `, `struct EpisodeFile { var ep: Int?; var path: String, last: Int? = nil, label: String? = nil }
struct SeasonEpisode { var airDate: String? }
struct WatchEntry: Equatable {
    var path: String, position: Double, duration: Double, updated: Date, seriesPath: String?, episode: Int?, hidden: Bool? = nil
${/ *static let seen = .*/.exec(st)[0]}
    var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 }
}
enum L10n { static func yearMonth(_ y: Int, _ m: Int) -> String { "\\(y) 年 \\(m) 月" } }
enum Series { ${cut(read('Cuven/Core/Models.swift'), 'static func yearText(_ n: Int)')} }
${cut(read('Cuven/Core/NewEpisodes.swift'), 'struct EpisodeBook:')}
${cut(read('Cuven/UI/NextAirCard.swift'), 'struct NextAir:')}`]);
};
