// [930] 还在更新的季：不写 [Full-N]，写 [Up-8of36]；片库认不出总集数；真的齐了才写 [Full-36]。
// 两份解析（服务器的走 /api/link/rename，页面的从 HTML 里抠出来）同一张表都要过；片库那边用真的 Stream_v25.js 里的 tvParseName
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
import fs from 'node:fs';
const here = path.dirname(fileURLToPath(import.meta.url));
const worker = (await import(pathToFileURL(path.join(here, '..', 'worker.js')).href)).default;
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };

const FS = {}, calls = [];
let deny = false;
globalThis.fetch = async (url, init) => {
  const p = new URL(url).pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push([p, b]);
  const okj = o => new Response(JSON.stringify(o), { status: 200 });
  if (p === 'operations/list') {
    if (deny) return new Response('{"error":"boom"}', { status: 500 });
    if (!FS[b.fs]) return new Response('{"error":"error in ListJSON: directory not found"}', { status: 404 });
    return okj({ list: FS[b.fs].map(n => ({ Path: n, Name: n, Size: 9 })) });
  }
  if (p === 'operations/stat') return okj(b._async ? { jobid: 5 } : { item: FS[b.fs + '/' + b.remote] ? { Name: b.remote, IsDir: true } : null });
  if (p === 'sync/move') return okj({ jobid: 7 });
  return okj({});
};
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', VPS_MEM_MB: '4096' };
const call = async (p, b) => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b) }), env);
  return [r.status, await r.json()];
};
const eps = n => Array.from({ length: n }, (_, i) => 'Show.S01E' + String(i + 1).padStart(2, '0') + '.mkv');

// 页面那一份：从发给浏览器的脚本里抠出解析到判决这一段
const src = fs.readFileSync(path.join(here, '..', 'worker.js'), 'utf8');
const a0 = src.indexOf('\n  const RN_CND = '), a1 = src.indexOf('\n  function rnJunk(', a0);
ok(a0 > 0 && a1 > a0, '找得到页面那一份解析');
const pageSrc = new Function('return `' + src.slice(a0, a1) + '`')();
const PG = new Function(pageSrc + '\nreturn { rnParse, rnFormat, rnVerdict };')();
const page = n => PG.rnFormat(PG.rnParse(n), 'rel', 'en', 'Cuven®');

// 片库那一份：真的 tvParseName
const st = fs.readFileSync(path.join(here, '..', '..', 'Stream_v25.js'), 'utf8');
const cut = (a, b) => { const i = st.indexOf(a); return st.slice(i, st.indexOf(b, i)); };
const tvParseName = new Function(cut('const AUTO_TAG_STRIP', '\n') + '\n' + cut('const ZH_NUM', 'const TV_SKIP =') + '\nreturn tvParseName;')();
ok(tvParseName('Show.S01.1080p.[Full-36]-Cuven®').declared === 36, '（对照）片库把 [Full-36] 读成一共 36 集');

const T = 'Show.Name.S01.1080p.', G = '-Cuven®', TAIL = '.Show.Name.S01.1080p.WEB-DL.H265-XYZ';
for (const [name, tag] of [
  ['某剧[更新至08集/共36集]' + TAIL, '[Up-8of36]'],
  ['某剧.更新至08集.全36集' + TAIL, '[Up-8of36]'],
  ['某剧[共36集/更新至第8集][国语中字]' + TAIL, '[Up-8of36][CN]'],
  ['[更新至08集 共36集]某剧' + TAIL, '[Up-8of36]'],
  ['某剧 更至EP08 共36集 ' + TAIL, '[Up-8of36]'],
  ['某剧[连载至十二集][全36集]' + TAIL, '[Up-12of36]'],
  ['某剧[已更8集][全36集]' + TAIL, '[Up-8of36]'],
  ['某剧[连载中][全36集]' + TAIL, '[Up-of36]'],
  ['某剧[连载][全36集]' + TAIL, '[Up-of36]'],
  ['某剧[未完结][全36集]' + TAIL, '[Up-of36]'],
  ['某剧[全36集].Show.Name.S01.Ongoing.1080p.WEB-DL-XYZ', '[Up-of36]'],
  ['某剧[01-08][更新中]' + TAIL, '[Up-8]'],
  ['Show.Name.S01.E01-E08.1080p.WEB-DL.更新中', '[Up-8]'],
  ['某剧[更新至08集]' + TAIL, '[Up-8]'],
  ['某剧[更新中]' + TAIL, '[Updating]'],
  // 更到头了 = 齐的
  ['某剧[更新至36集/共36集]' + TAIL, '[Full-36]'],
  // 没说还在更新的照旧
  ['某剧[全36集]' + TAIL, '[Full-36]'],
  ['某剧[全36集][已完结]' + TAIL, '[Full-36]'],
]) {
  const want = T + tag + G, dir = name.replace(/\//g, ' ');      // 真的文件夹名里没有斜杠
  const [s, j] = await call('rename', { dir });
  ok(s === 200 && j.name === want, '改名（服务器）' + dir, j);
  ok(page(name) === want, '改名（页面）' + name, page(name));
  if (tag[1] === 'U') {
    const v = tvParseName(want + '.[auto-tv1s1-r2]');
    ok(v.declared === 0 && !v.full && v.en === 'Show Name' && v.season === 1, '片库读不出总集数、也不当成全集：' + want, v);
    ok(page(want) === want, '自己写的认得回来，再改一次不变：' + want, page(want));
  }
}
// 片名里的字不能误伤
for (const [name, want] of [
  ['连载小说.S01.1080p.[全12集]', '连载小说.S01.1080p.[Full-12]-Cuven®'],
  ['The.Ongoing.War.S01.1080p.[全12集]', 'The.Ongoing.War.S01.1080p.[Full-12]-Cuven®'],
  ['[Up].2009.1080p', page('[Up].2009.1080p')],
]) ok(page(name) === want && !/Up-|Updating/.test(page(name)), '片名不误伤：' + name, page(name));

// 名字没改、文件补齐了
const D8 = 'Show.Name.S01.1080p.[Up-8of36]-Cuven®', FULL = 'Show.Name.S01.1080p.[Full-36]-Cuven®';
let s, j;
FS['pikpak:auto/' + D8] = eps(8);
[s, j] = await call('check', { dir: D8 });
ok(s === 200 && j.k === 'skip' && j.ongoing === true && j.total === 36, '核对：没齐的不说缺集，标着还在更新', j);
[s, j] = await call('rename', { dir: D8 });
ok(j.same === 1 && j.name === D8, '没齐：名字不变', j);
FS['pikpak:auto/' + D8] = eps(36);
[s, j] = await call('check', { dir: D8 });
ok(j.k === 'ok' && j.ongoing === false, '核对：齐了回 ok，不再说还在更新', j);
[s, j] = await call('rename', { dir: D8 });
ok(j.name === FULL && j.jobid === 7, '齐了：改成 [Full-36]', j);
deny = true;
[s, j] = await call('rename', { dir: D8 });
ok(j.name === D8, '列不出文件：不敢说齐，照旧 [Up-…]', j);
deny = false;
delete FS['pikpak:auto/' + D8]; FS['pikpak:auto/' + FULL] = eps(36); calls.length = 0;
[s, j] = await call('rename', { dir: D8 });
ok(j.done === 1 && j.name === FULL && !calls.some(c => c[0] === 'sync/move'), '上一次其实挪完了：认出齐的那个名字，回 done', j);
ok(PG.rnVerdict(PG.rnParse(D8), eps(36)).k === 'ok' && PG.rnVerdict(PG.rnParse(D8), eps(8)).k === 'skip', '页面的判决一样');

console.log(fail ? `✗ 还在更新的季 ${pass} 项通过，${fail} 项失败` : `✓ 还在更新的季 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
