// App（ios/）里几处「不看着就会悄悄坏掉」的地方：跨年时年份不少一节……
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

/* 要编的：[用到的文件, 测试代码]；最后一起编一次 */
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

// ── 把能单独编的那几个文件编出来跑一遍 ─────────────────────────────
{
  const cc = [process.env.SWIFTC, 'swiftc'].filter(Boolean).find(c => spawnSync(c, ['--version']).status === 0);
  if (!cc) console.log('· 没有 swiftc：跳过要编的 ' + swift.length + ' 组');
  else {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-ios-'));
    const main = path.join(dir, 'main.swift'), bin = path.join(dir, 't');
    fs.writeFileSync(main, `import Foundation
nonisolated(unsafe) var pass = 0
nonisolated(unsafe) var fail = 0
func ok(_ c: Bool, _ n: String) { if c { pass += 1 } else { fail += 1; print("✗", n) } }
func same<T: Equatable>(_ a: T, _ b: T, _ n: String) { ok(a == b, a == b ? n : "\\(n)：要 \\(b)，得到 \\(a)") }
${swift.map(([, body], i) => `func t${i}() {${body}}\nt${i}()`).join('\n')}
print("swift \\(pass) \\(fail)")
`);
    const files = [...new Set(swift.flatMap(([f]) => f))].map(f => path.join(ROOT, 'ios', f)).filter(f => fs.existsSync(f));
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
