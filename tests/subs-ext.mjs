// v25.49：用户自己服务器上的影片的在线字幕：/api/subs/ext、/api/subs/ext/vtt。
// 这边没有文件：App 报 TMDB 编号、季集、文件哈希。node tests/subs-ext.mjs
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 700) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };

class MemR2 {
  constructor() { this.m = new Map(); }
  async put(key, value, opts = {}) { this.m.set(key, { body: String(value), meta: (opts && opts.customMetadata) || {} }); return {}; }
  async get(key) { const e = this.m.get(key); return e ? { body: e.body, json: async () => JSON.parse(e.body), text: async () => e.body, customMetadata: e.meta } : null; }
  async delete(key) { this.m.delete(key); }
  async list({ prefix = '' } = {}) { return { objects: [...this.m.keys()].filter(k => k.startsWith(prefix)).map(key => ({ key })), truncated: false }; }
}
const R2 = H.env.FILE_CACHE = new MemR2();
Object.assign(H.env, { OPENSUBTITLES_API_KEY: 'test-key-abc123', OPENSUBTITLES_USERNAME: 'someuser1', OPENSUBTITLES_PASSWORD: 'secret-pass-xyz' });
const exp = Math.floor(Date.now() / 1000) + 30 * 86400;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;

const ask = (q, path = '/api/subs/ext', init = {}) => H.worker.fetch(new Request(`https://w.test${path}?${new URLSearchParams(q)}`,
  { ...init, headers: { Cookie: cookie, ...(init.headers || {}) } }), H.env, H.ctx);
const list = async q => { const r = await ask(q); return { st: r.status, ...(await r.json()) }; };
const vtt = async (q, body) => {
  const r = await ask(q, '/api/subs/ext/vtt', body === undefined ? {} : { method: 'POST', body: typeof body === 'string' ? body : JSON.stringify(body) });
  const text = await r.text();
  const at = s => { const [h, m, x] = s.split(':'); return h * 3600 + m * 60 + +x; };
  return { st: r.status, sync: r.headers.get('x-subs-sync'), text, cues: [...text.matchAll(/^(\d\d:\d\d:\d\d\.\d{3}) --> (\d\d:\d\d:\d\d\.\d{3}).*\n([^]*?)(?:\n\n|\n?$)/gm)].map(m => ({ s: at(m[1]), e: at(m[2]), t: m[3] })) };
};
const searches = () => H.os.calls.filter(c => c.path === '/subtitles'), downloads = () => H.os.calls.filter(c => c.path === '/download').map(c => c.body.file_id);

// 对白的时刻：间隔有长有短（一样长的对不出偏移）
let seed = 7;
const rnd = () => (seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648;
const talk = [];
for (let t = 20; t < 5200;) { const n = 1 + rnd() * 3; talk.push([t, t + n]); t += n + 0.3 + rnd() * rnd() * 40; }
const tc = t => { const ms = Math.max(0, Math.round(t * 1000)), p = (v, n = 2) => String(v).padStart(n, '0'); return `${p(Math.floor(ms / 3600000))}:${p(Math.floor(ms / 60000) % 60)}:${p(Math.floor(ms / 1000) % 60)},${p(ms % 1000, 3)}`; };
const srt = (say, shift = 0) => talk.map(([a, b], i) => `${i + 1}\n${tc(a + shift)} --> ${tc(b + shift)}\n${say(i)}\n`).join('\n');
const HASH = '00112233aabbccdd', DUNE = { kind: 'movie', id: '693134', hash: HASH, dur: '5400', fps: '23.976', rel: 'bluray,extended' };

H.os.subs = [
  { id: 1, file_id: 101, language: 'zh-cn', tmdb_id: 693134, downloads: 9000, release: 'Dune.Part.Two.2024.1080p.WEB-DL.x264-AA' },
  { id: 2, file_id: 102, language: 'zh-cn', tmdb_id: 693134, downloads: 9000, release: 'Dune.Part.Two.2024.EXTENDED.1080p.BluRay.x264-BB' },
  { id: 3, file_id: 103, language: 'fr', tmdb_id: 693134, downloads: 50, release: 'Dune.Part.Two.2024.BluRay' },
  { id: 4, file_id: 104, language: 'en', tmdb_id: 693134, moviehash: HASH, downloads: 800, release: 'Dune.Part.Two.2024.BluRay' },
  { id: 5, file_id: 105, language: 'zh-cn', parent_tmdb_id: 1399, downloads: 10, release: 'GoT.S01E02', feature: { season_number: 1, episode_number: 2 } },
  { id: 6, file_id: 106, language: 'zh-cn', parent_tmdb_id: 1399, downloads: 999, release: 'GoT.S01E03', feature: { season_number: 1, episode_number: 3 } },
  { id: 7, file_id: 107, language: 'zh-tw', imdb_id: 111161, downloads: 5, release: 'Shawshank' },
  { id: 8, file_id: 108, language: 'en', tmdb_id: 42, downloads: 5, release: 'English only' },
  { id: 9, file_id: 109, language: 'zh-cn', query: 'odd one', downloads: 5, release: 'Odd.One.2020' },
];
const zh = i => (i === 0 ? '字幕组：某某字幕组 www.example-subs.com' : `第${i}句，我们说的是简体中文，这样没问题`);
H.os.files = { 101: { text: srt(zh) }, 102: { text: srt(zh, 3.2) }, 103: { text: srt(i => `Bonjour ${i}`, -2) }, 104: { text: srt(i => `Hello ${i}`) }, 105: { text: srt(i => `第二集第${i}句，我们说的话`) },
  106: { text: srt(i => `第三集第${i}句`) }, 107: { text: srt(i => `第${i}句：這裡說的是繁體中文，對嗎？沒錯，請聽我說`) }, 108: { text: srt(i => `Hello ${i}`) }, 109: { text: srt(i => `怪片第${i}句，我们说的话`) } };

/* ── 门、参数 ── */
{
  const r = await H.call('/api/subs/ext?kind=movie&id=1');
  ok(r.status === 401, '没登录的不给', r.status);
  for (const q of [{ kind: 'movie' }, { kind: 'tv', id: '1399' }, { kind: 'movie', hash: '0000000000000000' }, { kind: 'movie', id: '-5', hash: 'zz' }])
    ok((await list(q)).st === 400, '不够拿来找的回 400', q);
  ok(!H.os.calls.length, '这些都没去问 OpenSubtitles', H.os.calls.length);
}

/* ── 打开详情页：只查目录，不花下载额度 ── */
{
  const a = await list({ ...DUNE, warm: '1' });
  ok(a.st === 200 && !a.subs.length && a.pending === true, '第一次：马上回，后台在查', a);
  await settle();
  const s = searches();
  ok(s.some(c => c.q.moviehash === HASH) && s.some(c => c.q.tmdb_id === '693134') && s.every(c => !c.q.languages && !c.q.query), '按哈希和编号查，不限语言，没有片名', s.map(c => c.search));
  ok(!downloads().length, '没有下载');
  const b = await list({ ...DUNE, warm: '1' });
  ok(b.subs[0]?.main && b.subs[0].srclang === 'zh-Hans' && b.subs[0].label === '简体中文-(智能)' && b.subs[0].ready === false && !b.pending, '查好了：中文那条排第一，还没下载', b);
  ok(b.subs.map(x => x.srclang).join() === 'zh-Hans,en,fr' && b.subs[2].label === '法语-(智能)' && b.subs[1].hash === true, '别的语言各一条', b.subs);
}

/* ── 放片：目录里有就不用等；下载一次，挑同一种片源的 ── */
{
  const t0 = Date.now(), a = await list({ ...DUNE, own: '1' });
  ok(a.subs[0]?.main && Date.now() - t0 < 300, '目录里已经有中文：马上列出来', { ms: Date.now() - t0, a: a.subs[0] });
  await settle();
  ok(downloads().join() === '102', '下载一次：挑的是蓝光加长版那条；片子自己有字幕，不再花一次下同哈希的当参照', downloads());
  const v = await vtt(DUNE);
  ok(v.st === 200 && v.cues.length === talk.length - 1 && !/字幕组|www\./.test(v.text) && Math.abs(v.cues[0].s - talk[1][0] - 3.2) < 0.01, '整份 WebVTT：清洗过，时间照原样', { n: v.cues.length, want: talk.length - 1, first: v.cues[0], how: v.sync });
  const c = await list(DUNE);
  ok(c.subs[0].ready === true && c.subs[0].srclang === 'zh-Hans' && !c.pending && downloads().length === 1, '下载好了；再放不再下载', c.subs[0]);
}

/* ── 拿片子自己的字幕的时刻对齐 ── */
{
  // 片子自带的（英文）字幕：句子断得不一样，有的多有的少
  const mine = talk.filter((_, i) => i % 7).map(([a, b]) => [a + 0.04, b - 0.1]);
  const ref = { s: mine.map(x => Math.round(x[0] * 1000)), e: mine.map(x => Math.round(x[1] * 1000)) };
  const off = v => { const d = v.cues.map((c, i) => c.s - talk[i + 1][0]).sort((a, b) => a - b); return d[d.length >> 1]; };
  let v = await vtt(DUNE, ref);
  ok(v.st === 200 && v.sync === 'applied' && Math.abs(off(v)) < 0.08, '慢 3.2 秒的对回来了', { sync: v.sync, off: off(v) });
  v = await vtt(DUNE, { s: ref.s });
  ok(v.sync === 'applied' && Math.abs(off(v)) < 0.08, '只知道什么时候出现的（图形字幕）也对得回来', { sync: v.sync, off: off(v) });
  v = await vtt(DUNE);
  ok(Math.abs(off(v) - 3.2) < 0.01, '大家共用的那份没有动', off(v));
  const late = { s: ref.s.map(x => x + 3200), e: ref.e.map(x => x + 3200) };
  v = await vtt(DUNE, late);
  ok(v.sync === 'in-sync' && Math.abs(off(v) - 3.2) < 0.01, '本来就准的不动', { sync: v.sync, off: off(v) });
  const noise = { s: Array.from({ length: 400 }, (_, i) => i * 13000), e: Array.from({ length: 400 }, (_, i) => i * 13000 + 1000) };
  v = await vtt(DUNE, noise);
  ok(v.st === 200 && !/applied/.test(v.sync) && Math.abs(off(v) - 3.2) < 0.01, '对不上的不动', { sync: v.sync, off: off(v) });
  for (const bad of ['', '{', '[]', '{"s":[1,2,3]}', JSON.stringify({ s: ref.s.map(() => 'x') }), JSON.stringify({ s: [...ref.s.slice(0, 60), -1] })]) {
    v = await vtt(DUNE, bad);
    ok(v.st === 200 && Math.abs(off(v) - 3.2) < 0.01, '报来的不像样：照原样给', { bad: bad.slice(0, 30), st: v.st });
  }
  ok((await vtt(DUNE, 'x'.repeat(500_000))).st === 413, '太大的不收');
  ok(downloads().length === 1, '一次都没再下载', downloads());
  v = await vtt({ ...DUNE, lang: 'fr' }, ref);
  ok(v.st === 200 && /Bonjour/.test(v.text) && v.sync === 'applied' && downloads().at(-1) === 103 && Math.abs(v.cues[5].s - talk[5][0]) < 0.08, '别的语言：选了才下载，一样对齐', { sync: v.sync, c: v.cues[5], want: talk[5] });
  await settle();
  await vtt({ ...DUNE, lang: 'fr' }, ref);
  ok(downloads().length === 2, '法语只下载一次', downloads());
  ok((await vtt({ ...DUNE, lang: '../x' })).st === 400 && (await vtt({ ...DUNE, lang: 'de' })).st === 404, '不像语言的 400，没有的 404');
}

/* ── 一集 ── */
{
  const q = { kind: 'tv', id: '1399', s: '1', e: '2', dur: '5400' }, n = searches().length;
  const a = await list(q);
  await settle();
  const s = searches().slice(n);
  ok(s.length && s.every(c => c.q.parent_tmdb_id === '1399' && c.q.season_number === '1' && c.q.episode_number === '2'), '一集：剧的编号 + 季集', s.map(c => c.search));
  ok(a.subs[0]?.main && /第二集/.test((await vtt(q)).text) && downloads().at(-1) === 105, '给的是这一集的（下载多的那条是别的集）', { a, d: downloads().at(-1) });
}

/* ── 只有 IMDb 编号；繁体转简体；按编号一条都没有时按片名 ── */
{
  const q = { kind: 'movie', imdb: 'tt0111161', dur: '5400' };
  await list(q); await settle();
  const v = await vtt(q);
  ok(searches().some(c => c.q.imdb_id === '111161') && /这里说的是繁体中文，对吗/.test(v.text), '只有 IMDb 编号也找得到；繁体逐字转简体', v.text.slice(0, 120));
  H.env.TMDB_API_KEY = 'k';
  H.tmdb.movies = [{ id: 77, title: 'Odd One', name: 'Odd One', original: 'Odd One', original_title: 'Odd One', release_date: '2020-01-01' }];
  const n = searches().length, a = await list({ kind: 'movie', id: '77', dur: '5400' });
  await settle();
  const s = searches().slice(n);
  ok(s.some(c => c.q.query === 'odd one') && /怪片/.test((await vtt({ kind: 'movie', id: '77', dur: '5400' })).text), '按编号没有：去 TMDB 问片名，再按片名找', { s: s.map(c => c.search), a });
  delete H.env.TMDB_API_KEY;
}

/* ── 只有英文的：片子自己一条字幕都没有时才默认给 ── */
{
  const q = { kind: 'movie', id: '42', dur: '5400' };
  await list(q); await settle();
  let a = await list(q);
  ok(!a.subs.some(x => x.main) && a.subs.some(x => x.srclang === 'en'), '自己有字幕的：英文只是可以选的一条', a.subs);
  await list({ ...q, en: '1' }); await settle();
  a = await list({ ...q, en: '1' });
  ok(a.subs[0]?.main && a.subs[0].srclang === 'en' && a.subs.length === 1, '一条字幕都没有的：给英文，不重复列', a.subs);
}

/* ── 打开详情页时只有编号：放的时候文件的那份还没查过，先照着它列 ── */
{
  H.os.subs.push({ id: 11, file_id: 111, language: 'zh-cn', tmdb_id: 888, downloads: 10, release: 'Warm.2024.WEB-DL' }, { id: 12, file_id: 112, language: 'fr', tmdb_id: 888, downloads: 10, release: 'Warm.2024.WEB-DL' });
  Object.assign(H.os.files, { 111: { text: srt(i => `先查好的第${i}句，我们说的话`) }, 112: { text: srt(i => `Salut ${i}`) } });
  await list({ kind: 'movie', id: '888', warm: '1' });
  await settle();
  ok(!downloads().includes(111), '详情页：不下载');
  const file = { kind: 'movie', id: '888', hash: 'aa112233aabbccdd', dur: '5400' };
  H.os.slow = () => 900;
  const t0 = Date.now(), a = await list(file), ms = Date.now() - t0;
  ok(ms < 400 && a.subs.map(x => x.srclang).join() === 'zh-Hans,fr' && a.subs[0].main && !a.subs[0].ready, '放的时候：按编号查的那份马上列出来', { ms, a });
  const fr = await vtt({ ...file, lang: 'fr' });
  ok(fr.st === 200 && /Salut/.test(fr.text), '别的语言也取得到，不等文件的那份', fr.st);
  ok(/先查好的/.test((await vtt(file)).text), '中文那条照样取得到');
  await settle();
  // 中文那条先查完、说没有；目录慢一点：等得到别的语言
  H.os.subs.push({ id: 13, file_id: 113, language: 'de', tmdb_id: 889, downloads: 10, release: 'Only.German' });
  H.os.slow = q => (q.languages ? 0 : 700);
  const b = await list({ kind: 'movie', id: '889', hash: 'ab112233aabbccdd', dur: '5400' });
  ok(b.subs.map(x => x.srclang).join() === 'de' && !b.pending, '没有中文的：等目录查完，别的语言列得出来', b);
  H.os.slow = null;
  await settle();
}

/* ── 一样的文件，谁放都用同一份；片长差很多的另算 ── */
{
  const n = downloads().length;
  await list({ ...DUNE, fps: '24' }); await settle();
  ok(downloads().length === n, '同一个哈希：不再下载');
  const keys = [...R2.m.keys()].filter(k => /^opensubs\/v1\/x[0-9a-f]{40}\.json$/.test(k));
  ok(keys.length >= 4 && ![...R2.m.keys()].some(k => /^opensubs\/v1\/(?!x)[0-9a-f]{40}/.test(k)), '记录另放一处（x 开头），和片库的不混', keys.length);
}

/* ── 什么都不漏：报多了的不收；调用记录里只有编号 ── */
{
  await list({ ...DUNE, id: '555', hash: '99112233aabbccdd', path: '/私人/片名.mkv', name: 'secret-film-name', server: 'https://nas.example.org', rel: 'bluray,secret-film-name' });
  await settle();
  const all = [...R2.m.entries()].map(([k, v]) => k + v.body + JSON.stringify(v.meta)).join('\n') + JSON.stringify(H.os.calls);
  ok(!/secret-film-name|nas\.example|私人/.test(all), '多报的路径、名字、服务器：哪儿都没有');
  const logs = [...R2.m.entries()].filter(([k]) => k.startsWith('oslog/')).map(([, v]) => v.meta.file);
  ok(logs.includes('movie 693134') && logs.includes('tv 1399 S1E2') && logs.every(f => /^(movie|tv) \w+( S\d+E\d+)?$/.test(f)), '调用记录里写的是编号', [...new Set(logs)]);
}

/* ── 额度用完：没下载好的不列；没配：什么都没有 ── */
{
  H.os.quota = true;
  const q = { kind: 'movie', id: '693134', dur: '5400' };
  await list(q); await settle();
  const a = await list(q);
  ok(!a.subs.length, '额度用完：放不出来的不列', a.subs);
  ok((await vtt(q)).st === 404, '取也是没有');
  ok((await list(DUNE)).subs.map(x => x.srclang).join() === 'zh-Hans,fr', '下载好的照样有', (await list(DUNE)).subs.map(x => x.srclang));
  H.os.quota = false;
  const key = H.env.OPENSUBTITLES_API_KEY;
  delete H.env.OPENSUBTITLES_API_KEY;
  const b = await list(DUNE);
  ok(b.st === 200 && !b.subs.length && b.pending === false && (await vtt(DUNE)).st === 404, '没配在线字幕：空的', b);
  H.env.OPENSUBTITLES_API_KEY = key;
}

/* ── 片源的种类 ── */
{
  const I = await H.internals(), k = (mine, rel) => I.osKindScore(new Set(mine), rel);
  ok(k(['bluray'], 'A.2020.1080p.BluRay.x264') === 8 && k(['bluray'], 'A.2020.WEB-DL') === -4 && k(['web'], 'A 2020 WEBRip') === 8 && k(['bluray'], 'A.2020') === 0, '来源一样加分，不一样减分，看不出来不管');
  ok(k(['bluray', 'extended'], 'A.EXTENDED.BluRay') === 14 && k(['bluray'], 'A.EXTENDED.BluRay') === 0 && k([], 'A.Uncut') === -8, '加长版、未删减要对上');
}

console.log(`subs-ext ${pass} ${fail}`);
process.exit(fail ? 1 : 0);
