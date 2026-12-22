// App（ios/）里几处「不看着就会悄悄坏掉」的地方：跨年时年份不少一节、令牌只给该给的服务器……
// 这台机器上编不了整个 App（要 Xcode）：能单独编的那几个文件（只用 Foundation）用 swiftc 真的编出来跑，其余的对着源码查。
// 用法：node tests/ios.mjs [仓库目录]；找不到 swiftc 时跳过要编的那几项（环境变量 SWIFTC 可以指定在哪）
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(process.argv[2] || path.join(path.dirname(fileURLToPath(import.meta.url)), '..'));
const read = f => { try { return fs.readFileSync(path.join(ROOT, 'ios', f), 'utf8'); } catch { return ''; } };
/** 去掉整行的注释：查的是代码，不是说明 */
const code = f => read(f).split('\n').filter(l => !/^\s*\/\//.test(l)).join('\n');

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 700) : ''); } };

/** 从源码里原样剪一段：从 mark 那一行起，到和它配对的右花括号 */
const cut = (src, mark) => {
  const at = src.indexOf(mark);
  if (at < 0) return '';
  for (let i = src.indexOf('{', at), n = 0; i >= 0 && i < src.length; i++) {
    if (src[i] === '{') n++;
    else if (src[i] === '}' && --n === 0) return src.slice(src.lastIndexOf('\n', at) + 1, i + 1);
  }
  return '';
};

/* 要编的：[用到的文件（剪一段出来编的写 null）, 测试代码, 放在最外层的代码]；最后一起编一次 */
const swift = [];

// ── 全部影片：跨了年不少掉 2020 年 ─────────────────────────────────
{
  const all = code('Cuven/UI/AllFilmsView.swift'), cat = code('Cuven/UI/FilmCategoryPage.swift');
  ok(!/y - 6/.test(all) && !/y - 6/.test(cat), '不再按「今年往前数七年」算');
  ok(/FilmYears\.sections\(newest: model\.newestYear\)/.test(all), '全部影片的年份从 FilmYears 来');
  ok(/mode == \.playable \? years \+ \[FilmYears\.earlier\] : years/.test(all), '可立即播放的最后一节是「更早」，可请求的没有');
  ok(/RequestAPI\.years\(from: FilmYears\.firstAsked\(years\)/.test(all), '一次最多问八年（服务器的上限）');
  const max = +(/yearsMax:\s*(\d+)/.exec(fs.readFileSync(path.join(ROOT, 'request/worker.js'), 'utf8')) || [])[1];
  ok(max === +(/static let perAsk = (\d+)/.exec(read('Cuven/Core/FilmYears.swift')) || [])[1], 'App 一次问几年和服务器的 yearsMax 一样', max);
  swift.push(['Cuven/Core/FilmYears.swift', `
    let utc = TimeZone(secondsFromGMT: 0)!
    func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = utc
        return c.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }
    same(FilmYears.sections(now: day(2026, 12, 22)), Array((2020...2026).reversed()), "2026 年：2026 … 2020，和以前一样")
    same(FilmYears.sections(now: day(2027, 1, 2)), Array((2020...2027).reversed()), "过了年：顶上多一节 2027，2020 还在")
    same(FilmYears.sections(now: day(2031, 6, 1)), Array((2020...2031).reversed()), "再过几年也不少")
    same(FilmYears.sections(newest: 2026, now: day(2027, 1, 2)).first, 2027, "片库里还没有今年的片子：今年照样有一节（没有片子的不画）")
    same(FilmYears.sections(newest: 2027, now: day(2026, 12, 22)).first, 2027, "明年的片子提前到了：顶上多一节明年")
    same(FilmYears.sections(newest: 2049, now: day(2026, 12, 22)).first, 2027, "片名里的数字当成的年份不认：最多到明年")
    same(FilmYears.sections(now: day(1970, 1, 2)), [2020], "手机的钟不对也不崩")
    same(FilmYears.firstAsked(FilmYears.sections(now: day(2026, 12, 22))), 2020, "2026 年从 2020 年问起")
    same(FilmYears.firstAsked(FilmYears.sections(now: day(2027, 1, 2))), 2020, "2027 年正好八年，还是从 2020 年问起")
    same(FilmYears.firstAsked(FilmYears.sections(now: day(2030, 1, 2))), 2023, "再往后只问最近八年")
  `]);
}

// ── 问请求添加时带登录的令牌，只给 tj.cuven.us ─────────────────────
{
  const req = code('Cuven/Core/Requests.swift');
  for (const [name, mark] of [['我的请求', 'static func mine('], ['整个请求篮', 'static func createBatch('], ['凑批进度', 'static func flow('], ['单独一部', 'static func create(']])
    ok(/await signed\(url\("\/app\/(requests|requests\/batch|flow)", \[\]\), as: user\)/.test(cut(req, mark)), name + '：带令牌');
  ok((req.match(/"x-cuven-user"/g) || []).length === 1 && (req.match(/"Authorization"/g) || []).length === 1, '写这两个头的只有一处');
  ok(!/as: user/.test(cut(req, 'static func years(') + cut(req, 'static func catalogPage(') + cut(req, 'static func detail(')), '看目录的接口不用说是谁，不带');
  swift.push([null, `
    func head(_ u: String, _ user: String) async -> (String?, String?) {
        let r = await RequestAPI.signed(URL(string: u)!, as: user)
        return (r.value(forHTTPHeaderField: "x-cuven-user"), r.value(forHTTPHeaderField: "Authorization"))
    }
    let here = "https://tj.cuven.us/app/requests"
    var h = await head(here, "u_12345678")
    ok(h.0 == "u_12345678" && h.1 == "Bearer t0", "登录着：编号照旧，再带上令牌")
    h = await head("https://example.com/app/requests", "u_12345678")
    ok(h.1 == nil, "别的服务器：不带令牌")
    h = await head("https://tj.cuven.us.example.com/app/requests", "u_12345678")
    ok(h.1 == nil, "名字像的服务器：不带令牌")
    h = await head("http://tj.cuven.us/app/requests", "u_12345678")
    ok(h.1 == nil, "没加密的地址：不带令牌")
    h = await head(here, "u_87654321")
    ok(h.0 == "u_87654321" && h.1 == nil, "正在换账户：不拿这个账户的令牌去问那个账户")
    TokenBroker.offline = true
    h = await head(here, "u_12345678")
    ok(h.0 == "u_12345678" && h.1 == nil, "一时换不到令牌：请求照样发")
    TokenBroker.user = nil
    h = await head(here, "小明")
    ok(h.0 == "%E5%B0%8F%E6%98%8E" && h.1 == nil, "没有令牌的（演示账户）：和以前一样")
  `, `struct RefreshState { var userId: String }
struct Down: Error {}
actor TokenBroker {
    static let shared = TokenBroker()
    nonisolated(unsafe) static var user: String? = "u_12345678"
    nonisolated(unsafe) static var offline = false
    static func stored() -> RefreshState? { user.map { RefreshState(userId: $0) } }
    func token(force: Bool = false) async -> Result<String, Down> { Self.offline ? .failure(Down()) : .success("t0") }
}
enum RequestAPI {
${(/static let host = .*/.exec(req) || [''])[0]}
${cut(req, 'static func userHeader(')}
${cut(req, 'static func signed(').replace('private ', '')}
}`]);
}

// ── 把能单独编的那几个文件编出来跑一遍 ─────────────────────────────
{
  const cc = [process.env.SWIFTC, 'swiftc'].filter(Boolean).find(c => spawnSync(c, ['--version']).status === 0);
  if (!cc) console.log('· 没有 swiftc：跳过要编的 ' + swift.length + ' 组');
  else {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-ios-'));
    const main = path.join(dir, 'main.swift'), bin = path.join(dir, 't');
    fs.writeFileSync(main, `import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
nonisolated(unsafe) var pass = 0
nonisolated(unsafe) var fail = 0
func ok(_ c: Bool, _ n: String) { if c { pass += 1 } else { fail += 1; print("✗", n) } }
func same<T: Equatable>(_ a: T, _ b: T, _ n: String) { ok(a == b, a == b ? n : "\\(n)：要 \\(b)，得到 \\(a)") }
${swift.map(([, body, top], i) => `${top || ''}\nfunc t${i}() async {${body}}\nawait t${i}()`).join('\n')}
print("swift \\(pass) \\(fail)")
`);
    const files = [...new Set(swift.map(([f]) => f).filter(Boolean))].map(f => path.join(ROOT, 'ios', f)).filter(f => fs.existsSync(f));
    const c = spawnSync(cc, ['-swift-version', '5', '-o', bin, main, ...files], { encoding: 'utf8' });
    ok(c.status === 0, '能单独编的那几个文件编得过', (c.stderr || '') + (c.stdout || ''));
    if (c.status === 0) {
      const r = spawnSync(bin, { encoding: 'utf8' });
      const m = /swift (\d+) (\d+)/.exec(r.stdout || '');
      process.stdout.write((r.stdout || '').replace(/swift \d+ \d+\n/, ''));
      ok(!!m, '跑得完', r.stderr);
      if (m) { pass += +m[1]; fail += +m[2]; }
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

console.log(`ios: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
