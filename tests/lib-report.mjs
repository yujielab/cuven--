// v25.31：片库自己出的报告（GET /api/admin/lib/report）——和 App 会报的那一份要一模一样。
// 拿 App 的那三个接口（/api/all、/api/tmdb-batch、/api/tv）照 LibraryReport.swift 的算法算一份，和它比：node tests/lib-report.mjs
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 1200) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };

class MemR2 {
  constructor() { this.m = new Map(); this.puts = []; }
  async put(key, value, opts = {}) {
    const body = typeof value === 'string' ? value : Buffer.from(value instanceof ArrayBuffer ? new Uint8Array(value) : value).toString('utf8');
    this.puts.push(key);
    this.m.set(key, { body, meta: (opts && opts.customMetadata) || {}, etag: crypto.randomUUID() });
    return { etag: this.m.get(key).etag };
  }
  async get(key) {
    const e = this.m.get(key);
    return e ? { body: { cancel: async () => {} }, etag: e.etag, json: async () => JSON.parse(e.body), text: async () => e.body,
      arrayBuffer: async () => new TextEncoder().encode(e.body).buffer, customMetadata: e.meta, httpMetadata: {} } : null;
  }
  async head(key) { const e = this.m.get(key); return e ? { etag: e.etag, customMetadata: e.meta } : null; }
  async delete(key) { this.m.delete(key); }
  async list({ prefix = '' } = {}) { return { objects: [...this.m.keys()].filter(k => k.startsWith(prefix)).map(k => ({ key: k, size: this.m.get(k).body.length })), truncated: false }; }
}
const R2 = new MemR2();
Object.assign(H.env, { ROOT_FOLDER: '/ram', TV_FOLDER: '/ram2', FILE_CACHE: R2, OS_ADMIN_TOKEN: 'a'.repeat(32), TMDB_API_KEY: 'k' });

/* 只读的 Dropbox：列目录就够了 */
const GB = 1024 ** 3, files = new Map(), log = [];
let seq = 0;
function put(p, size) {
  const t = new Date(Date.now() - 30 * 86400_000 - seq * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
  const e = { '.tag': 'file', name: p.split('/').pop(), path_display: p, path_lower: p.toLowerCase(), id: 'id:' + (++seq), size,
    content_hash: crypto.createHash('sha256').update(p).digest('hex'), server_modified: t, client_modified: t };
  files.set(e.path_lower, e); log.push(e);
  return e;
}
function drop(p) { const e = files.get(p.toLowerCase()); files.delete(p.toLowerCase()); log.push({ '.tag': 'deleted', name: e.name, path_display: e.path_display, path_lower: e.path_lower }); }
const under = (p, dir) => { const d = dir.toLowerCase(); return !d || p === d || p.startsWith(d + '/'); };
const base = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init), u = new URL(req.url);
  if (u.host !== 'api.dropboxapi.com' || u.pathname === '/oauth2/token') return base(input, init);
  if (u.pathname === '/2/users/get_current_account') return Response.json({ account_id: 'dbid:x', email: 'x@example.com', account_type: { '.tag': 'pro' }, root_info: { '.tag': 'user', root_namespace_id: '1', home_namespace_id: '1' } });
  const b = await req.clone().json().catch(() => ({}));
  if (u.pathname === '/2/files/list_folder') {
    const dir = b.path || '', all = [...files.values()].filter(e => under(e.path_lower, dir) && e.path_lower !== dir.toLowerCase());
    if (dir && !all.length) return new Response(JSON.stringify({ error_summary: 'path/not_found/..', error: { '.tag': 'path', path: { '.tag': 'not_found' } } }), { status: 409 });
    const dirs = new Map();
    for (const e of all) {
      let acc = dir;
      for (const seg of e.path_display.slice(dir.length).split('/').filter(Boolean).slice(0, -1)) {
        acc += '/' + seg;
        if (!dirs.has(acc.toLowerCase())) dirs.set(acc.toLowerCase(), { '.tag': 'folder', name: seg, path_display: acc, path_lower: acc.toLowerCase(), id: 'id:dir' + acc });
        if (!b.recursive) break;
      }
    }
    return Response.json({ entries: [...dirs.values(), ...all.filter(e => b.recursive || !e.path_lower.slice(dir.length + 1).includes('/'))], has_more: false, cursor: `vd:${log.length}:${dir}:${b.recursive ? 1 : 0}` });
  }
  if (u.pathname === '/2/files/list_folder/continue') {
    const [, at, dir, rec] = String(b.cursor).split(':');
    return Response.json({ entries: log.slice(+at).filter(e => under(e.path_lower, dir) && (rec === '1' || !e.path_lower.slice(dir.length + 1).includes('/'))), has_more: false, cursor: `vd:${log.length}:${dir}:${rec}` });
  }
  return new Response('not mocked: ' + u.pathname, { status: 404 });
};

const exp = Math.floor(Date.now() / 1000) + 3600;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const app = async (u, method = 'GET', body) => {
  const r = await H.worker.fetch(new Request('https://w.test' + u, { method, headers: { Cookie: cookie, 'content-type': 'application/json', ...(/refresh/.test(u) ? { authorization: 'Bearer ' + H.env.OS_ADMIN_TOKEN } : {}) }, body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);
  const out = await r.json().catch(() => null); await settle(); return out;
};
const admin = async (sub, method = 'GET', body, token = H.env.OS_ADMIN_TOKEN) => {
  const r = await H.worker.fetch(new Request(`https://w.test/api/admin/lib/${sub}`, { method, headers: token ? { authorization: 'Bearer ' + token, 'content-type': 'application/json' } : {}, body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);
  const out = { status: r.status, body: await r.json().catch(() => null) }; await settle(); return out;
};

/* App 的算法（LibraryReport.swift 的 libraryReportBody、Stores.swift 的 derive / higherSpec），从 App 用的那三个接口算 */
async function appReport() {
  const C = await H.internals();
  const videos = (await app('/api/all')).videos, metas = {}, hidden = new Set();
  const names = videos.map(v => v.name);
  for (let i = 0; i < names.length; i += 80) {
    const r = await app('/api/tmdb-batch', 'POST', { queries: names.slice(i, i + 80).map(name => ({ name })) });
    for (const n of names.slice(i, i + 80)) if (r[n]) metas[n] = r[n]; else hidden.add(n);
  }
  const groups = new Map(), slot = new Map();
  for (const v of videos) {
    const m = metas[v.name];
    if (!m || m.type === 'tv' || !m.id) continue;
    groups.set(m.id, [...(groups.get(m.id) || []), v]);
    const cur = slot.get(m.id), a = C.appSpecRank(v.name), b = cur ? C.appSpecRank(cur.name) : -1;
    if (!cur || a > b || (a === b && (v.size || 0) > (cur.size || 0))) slot.set(m.id, v);
  }
  const dups = [...groups].filter(([, f]) => f.length > 1).sort((x, y) => x[0] - y[0]).map(([id, f]) => ({ id, title: metas[f[0].name].title, year: metas[f[0].name].year,
    files: f.slice().sort((x, y) => (x.path < y.path ? -1 : 1)).map(v => ({ path: v.path, size: v.size, shown: slot.get(id) === v })) }));
  const shows = new Map();
  let unmatched = 0;
  for (const s of (await app('/api/tv')).series.filter(x => x.tmdbMiss !== true && (x.episodes || 0) > 0)) {
    if (!s.tmdbId) { unmatched++; continue; }
    const g = shows.get(s.tmdbId) || { id: s.tmdbId, title: s.zh || s.title || s.name, year: s.year || '', folders: [] };
    g.folders.push({ season: s.season ?? 1, path: s.path, ep: s.episodes || 0, total: s.total || 0, declared: s.declared || 0, size: s.size || 0, res: s.res || '' });
    shows.set(s.tmdbId, g);
  }
  const list = [...shows.values()].sort((x, y) => x.id - y.id);
  for (const g of list) g.folders.sort((x, y) => x.season - y.season || (x.path < y.path ? -1 : 1));
  return { videos: videos.length, hidden: hidden.size, unmatchedShows: unmatched, movies: [...groups.keys()].sort((x, y) => x - y), dups, shows: list };
}
const strip = r => ({ videos: r.videos, hidden: r.hidden, unmatchedShows: r.unmatchedShows, movies: r.movies, shows: r.shows,
  dups: r.dups.map(d => ({ ...d, files: d.files.map(({ path, size, shown }) => ({ path, size, shown })) })) });
const same = (a, b) => JSON.stringify(strip(a)) === JSON.stringify(strip(b));

// ── 片库
H.tmdb.movies.push(
  { id: 91, title: '沙丘', query: 'Dune', date: '2021-09-15' }, { id: 92, title: '降临', query: 'Arrival', date: '2016-11-10' },
  { id: 93, title: '米纳里', query: 'Minari', date: '2020-02-14' }, { id: 94, title: '另一条路', query: 'Another Way', date: '2022-01-01' });
H.tmdb.shows.push({ id: 501, name: '缺集的剧', original: 'Gap Show', first: '2020-01-01', seasons: [{ n: 1, air: '2020-01-01', count: 10 }, { n: 2, air: '2021-01-01', count: 8 }] });
put('/ram/Dune.2021.1080p.BluRay.x264.DTS.5.1.mkv', 12 * GB);
put('/ram/Dune.2021.2160p.UHD.BluRay.REMUX.DV.HDR.TrueHD.Atmos.7.1.mkv', 60 * GB);
put('/ram/Sub/Dune (2021) 1080p WEB-DL.mkv', 8 * GB);
put('/ram/Arrival.2016.2160p.WEB-DL.DV.DDP5.1.Atmos.mkv', 20 * GB);
put('/ram/Minari.2020.1080p.WEB-DL.DDP5.1.mkv', 7 * GB);
put('/ram/Minari.2020.1080p.WEB-DL.DDP5.1-GRP.mkv', 9 * GB);               // 一样高：App 留大的那份
put('/ram/Ling.Yi.Tiao.Lu.2022.1080p.WEB-DL.[auto-m94-r9].mkv', 7 * GB);    // 编号写在名字里：不靠片名认
put('/ram/Another.Way.2022.2160p.WEB-DL.mkv', 18 * GB);
put('/ram/Nobody.Knows.This.One.2023.1080p.mkv', 5 * GB);                   // TMDB 上没有
put('/ram/Dune.2021.Trailer.1080p.mkv', 1 * GB);                            // 预告
for (let i = 1; i <= 5; i++) put(`/ram2/Gap.Show.S01.[全10集].1080p/Gap.Show.S01E0${i}.1080p.mkv`, 2 * GB);
for (let i = 1; i <= 8; i++) put(`/ram2/Gap.Show.S02.2160p/Gap.Show.S02E0${i}.2160p.mkv`, 4 * GB);
for (let i = 1; i <= 2; i++) put(`/ram2/Mystery.Thing.S01/Mystery.Thing.S01E0${i}.mkv`, 2 * GB);   // TMDB 上没有的剧
await app('/api/all'); await app('/api/tv?refresh=1');

// ── 门
ok((await admin('report', 'GET', null, '')).status === 401 && (await admin('report', 'GET', null, 'b'.repeat(32))).status === 401, '不带机密、机密不对：401');
ok((await admin('report', 'POST', {})).status === 404, '只读：POST 没有这个接口');

// ── 和 App 会报的一模一样
let r = await admin('report');
ok(r.status === 200 && r.body.ok && r.body.v === 1 && r.body.source === 'worker' && r.body.pending === 0 && Date.now() - r.body.at < 60_000, '齐了：带版本、来源、片库的时间', r);
const want = await appReport();
ok(same(r.body, want), '和 App 照三个接口算出来的一样', { worker: strip(r.body), app: want });
ok(r.body.movies.join() === '91,92,93,94' && r.body.hidden === 2, '四部电影；TMDB 没有的、预告算认不出', r.body);
const shown = id => (r.body.dups.find(d => d.id === id)?.files || []).filter(f => f.shown).map(f => f.path);
ok(/REMUX/.test(shown(91)[0]) && shown(91).length === 1 && r.body.dups.find(d => d.id === 91).files.length === 3, '三份《沙丘》：显示规格最高的那一份', r.body.dups);
ok(/-GRP/.test(shown(93)[0]), '规格一样高：显示大的那份', shown(93));
ok(r.body.dups.some(d => d.id === 94 && d.files.length === 2), '名字里写着编号的和照片名认的归到一起');
ok(r.body.dups.find(d => d.id === 91).files.find(f => f.shown).spec === '4K · 杜比视界 · 杜比全景声（TrueHD 7.1）', '规格写得和 App 一样', r.body.dups.find(d => d.id === 91).files.map(f => f.spec));
const gap = r.body.shows.find(s => s.id === 501);
ok(gap && gap.folders.length === 2 && gap.folders[0].season === 1 && gap.folders[0].ep === 5 && gap.folders[0].declared === 10 && gap.folders[1].ep === 8, '剧集按季，带现有几集、写着几集', r.body.shows);
ok(!r.body.shows.some(s => s.folders.some(f => /Mystery/.test(f.path))), 'TMDB 上没有的剧不报（App 也不显示）');

// ── 认过的记着：第二次一下 TMDB 都不问，也不重写
let n = H.tmdb.calls.length, w = R2.puts.filter(k => k === 'lib-ids-v1.json').length;
H.resetCaches?.();
r = await admin('report');
ok(same(r.body, want) && H.tmdb.calls.length === n && R2.puts.filter(k => k === 'lib-ids-v1.json').length === w, '第二次：不问 TMDB、不重写那份记录', [H.tmdb.calls.length - n]);

// ── 删掉一份、加一份：报告跟着片库走
drop('/ram/Dune.2021.1080p.BluRay.x264.DTS.5.1.mkv');
put('/ram/Arrival.2016.1080p.WEB-DL.mkv', 6 * GB);
await app('/api/refresh'); await app('/api/all');
r = await admin('report');
ok(r.body.dups.find(d => d.id === 91).files.length === 2 && r.body.dups.some(d => d.id === 92), '删一份、加一份以后跟着变', r.body.dups?.map(d => [d.id, d.files.length]));

// ── TMDB 出错：不把「没问成」记成「没有」，也不报半份
put('/ram/Brand.New.Film.2024.1080p.mkv', 5 * GB);
H.tmdb.movies.push({ id: 95, title: '新片', query: 'Brand New Film', date: '2024-05-01' });
await app('/api/refresh'); await app('/api/all');
H.tmdb.fail = () => true;
r = await admin('report');
ok(r.status === 200 && r.body.pending === 1 && !r.body.movies && !r.body.dups && !r.body.shows, 'TMDB 出错：还差 1 个，不报半份', r.body);
H.tmdb.fail = null;
r = await admin('report');
ok(r.body.pending === 0 && r.body.movies.includes(95), 'TMDB 好了：接着认，齐了才报', r.body.pending);

// ── 片子很多：一次认一批，几次认完
for (let i = 0; i < 520; i++) { put(`/ram/Bulk.Film.${1000 + i}.Title.2001.1080p.mkv`, 3 * GB); H.tmdb.movies.push({ id: 7000 + i, title: `片 ${i}`, query: `Bulk Film ${1000 + i} Title`, date: '2001-01-01' }); }
await app('/api/refresh'); await app('/api/all');
const left = [];
for (let i = 0; i < 6; i++) { r = await admin('report'); left.push(r.body.pending); if (!r.body.pending) break; }
ok(left.length >= 3 && left.length <= 5 && left.every((x, i) => !i || x < left[i - 1]) && left[left.length - 1] === 0, '520 个新文件：每次少一批，几次认完', left);
ok(r.body.movies.length === 525 && r.body.videos === 531, '认完以后一部不少', [r.body.movies.length, r.body.videos]);

// ── v25.40 以前下错的几部（要的是一部、下来的是另一部，追踪码里写着当初要的那部）：照真的那一部认；以前记着的认错的编号不作数；当初要的那部算没有
H.tmdb.movies.push({ id: 409, title: '英国病人', query: 'The English Patient', date: '1996-11-15' }, { id: 1204680, title: '歪心狼对阵ACME', query: 'Coyote vs Acme', date: '2026-08-28' });
H.tmdb.shows.push({ id: 218642, name: '师兄啊师兄', original: 'Senior Brother', first: '2023-01-01', seasons: [{ n: 1, air: '2023-01-01', count: 3 }] },
  { id: 207484, name: '古战场传奇：吾血之亲', original: 'Blood of My Blood', first: '2025-08-08', seasons: [{ n: 1, air: '2025-08-08', count: 10 }, { n: 2, air: '2026-09-01', count: 10 }] });
const wrongM = 'The English Patient 1996 2160p DTS-HDMA5.1 DoVi x265-DreamHD.[auto-m1204680-r84].mkv', wrongT = '01-169.2023.1080p.[CN]-Cuven®.[auto-tv207484s2-r108]';
{ const saved = JSON.parse(await (await R2.get('lib-ids-v1.json')).text()); saved.names[wrongM] = [1204680, 'm', '2026', '歪心狼对阵ACME', Math.floor(Date.now() / 86400_000)]; await R2.put('lib-ids-v1.json', JSON.stringify(saved)); }
put('/ram/' + wrongM, 35 * GB); for (let i = 1; i <= 3; i++) put(`/ram2/${wrongT}/师兄啊师兄.2023.S01E0${i}.1080p.mkv`, GB);
await app('/api/refresh'); await app('/api/all'); await app('/api/tv?refresh=1');
for (let i = 0; i < 3; i++) { r = await admin('report'); if (!r.body.pending) break; }
const tv169 = r.body.shows?.find(s => s.id === 218642);
ok(r.body.movies.includes(409) && !r.body.movies.includes(1204680), 'v25.40：标着《歪心狼对阵ACME》的《英国病人》算《英国病人》', r.body.movies?.filter(x => x < 7000));
ok(tv169 && tv169.folders[0].season === 1 && tv169.folders[0].ep === 3 && !r.body.shows.some(s => s.id === 207484), 'v25.40：标着《古战场传奇》第 2 季的《师兄啊师兄》算《师兄啊师兄》第 1 季', r.body.shows);
ok(same(r.body, await appReport()), 'v25.40：和 App 照三个接口算出来的一样');
{ const st = (await app('/api/tv')).series.find(s => s.path.endsWith('-r108]')); ok(st.title === '师兄啊师兄' && st.season === 1 && st.code === 'x108', 'v25.40：剧集表里的片名、季也是对的', st); }

// ── v25.41 名字认不出、认错的几部写明是哪一部（NAME_FIX）；以前记着「认不出」的，规矩改了全部重认
H.tmdb.movies.push({ id: 1366558, title: '独一无二', query: 'Du Yi Wu Er', date: '2025-05-17' }, { id: 1508054, title: 'The 1%', query: 'The One', date: '2025-01-01' },
  { id: 814889, title: '千万别松手', query: 'Never Let Go', date: '2024-09-18' }, { id: 1137844, title: '求救信号', query: 'Mayday', date: '2026-09-04' }, { id: 672521, title: '求救信号', query: 'Mayday Old', date: '2021-10-01' });
H.tmdb.shows.push({ id: 113962, name: '母狮', original: 'Lioness', first: '2023-07-23', seasons: [{ n: 3, air: '2026-08-02', count: 8 }] });
const one25 = 'The.One.2025.2160p.HQ.WEB-DL.H265.DV.60fps.DTS5.1-DreamHD.mkv', twice = 'Never.Let.Go.2024.2024.1080p.BluRay.x264-GRP.mkv', mayday = '求救信号.Mayday.2026.2160p.WEB-DL.[auto-m672521-r46].mkv';
{ const saved = JSON.parse(await (await R2.get('lib-ids-v1.json')).text()), day = Math.floor(Date.now() / 86400_000);
  ok(saved.v === 2, 'v25.41：记着的编号带着规矩的版本', saved.v);
  delete saved.v; saved.names[one25] = [1508054, 'm', '2025', 'The 1%', day]; saved.names[twice] = [0, '', '', '', day]; saved.names[mayday] = [672521, 'm', '2021', '求救信号', day];
  await R2.put('lib-ids-v1.json', JSON.stringify(saved)); }
for (const f of [one25, twice, mayday]) put('/ram/' + f, 12 * GB);
for (let i = 1; i <= 8; i++) put(`/ram2/Special.Ops.Lioness.S03.1080p.[Full-8][CN-HK-EN]-Cuven®/Special.Ops.Lioness.S03E0${i}.1080p.mkv`, GB);
await app('/api/refresh'); await app('/api/all'); await app('/api/tv?refresh=1');
for (let i = 0; i < 3; i++) { r = await admin('report'); if (!r.body.pending) break; }
ok([1366558, 814889, 1137844].every(x => r.body.movies.includes(x)) && ![1508054, 672521].some(x => r.body.movies.includes(x)), 'v25.41：写明的那几部照写明的算；记着「认不出」的重新认', r.body.movies?.filter(x => x > 100000 || x < 7000));
ok(same(r.body, await appReport()), 'v25.41：和 App 照三个接口算出来的一样');
{ const st = (await app('/api/tv')).series.find(s => /Lioness/.test(s.path));
  ok(st.title === '母狮' && st.en === 'Lioness' && st.season === 3 && st.tmdbId === 113962 && !st.tmdbMiss && !st.code && !st.tagId, 'v25.41：目录名认不出的季：片名、季、编号都对，不当成带追踪码的', st); }

// ── 片库锁着：不出报告（文件夹正在挪）
await admin('lock', 'POST', { by: 'test', note: '整理' });
r = await admin('report');
ok(r.status === 423 && r.body.code === 'locked', '片库锁着：423', r);
await admin('unlock', 'POST', {});
ok((await admin('report')).body.pending === 0, '解锁以后照常');

// ── v25.42 照片长、集数对出来的几部：记号写着哪一部，下来的是另一部
H.tmdb.movies.push({ id: 964819, title: '99个月亮', query: '99 Moons', date: '2023-02-09' }, { id: 1023755, title: 'The Moons', query: 'The Moons', date: '2021-01-01' });
H.tmdb.shows.push({ id: 114410, name: 'チェンソーマン', original: 'Chainsaw Man', first: '2022-10-12', seasons: [{ n: 1, air: '2022-10-12', count: 12 }] }, { id: 299555, name: '电锯人 总集篇', original: 'Chainsaw Man Compilation', first: '2025-09-05', seasons: [{ n: 1, air: '2025-09-05', count: 2 }] });
put('/ram/99.Moons.2022.1080p.CATCHPLAY.WEB-DL.H264.AAC-QuickIO.[auto-m1023755-r49].mkv', 3 * GB);
const saw = '/ram2/Chainsaw.Man.S01.1080p.[Full-12][CN-HK]-Cuven®.[auto-tv299555s1-r99]';
for (let i = 1; i <= 12; i++) put(`${saw}/Chainsaw.Man.S01E${String(i).padStart(2, '0')}.1080p.mkv`, GB);
await app('/api/refresh'); await app('/api/all'); await app('/api/tv?refresh=1');
for (let i = 0; i < 3; i++) { r = await admin('report'); if (!r.body.pending) break; }
ok(r.body.movies.includes(964819) && !r.body.movies.includes(1023755), 'v25.42：《The Moons》的记号，片子是《99个月亮》');
{ const st = (await app('/api/tv')).series.find(x => x.path === saw), sh = r.body.shows.find(x => x.id === 114410);
  ok(st.title === '电锯人', 'v25.43：TMDB 上没有中文名的，用写明的那个', st);
  ok(st.tmdbId === 114410 && st.season === 1 && st.total === 12 && sh && sh.folders.some(f => f.path === saw && f.season === 1) && !r.body.shows.some(x => x.id === 299555), 'v25.42：「总集篇」的记号，下来的是《电锯人》第 1 季', { st, sh }); }

// ── v25.44 两份一模一样的文件，一份带记号、一份不带：名字里写的是电影节那年，不带记号的认成了同名的另一部
H.tmdb.movies.push({ id: 1339713, title: '痴迷', query: 'Obsession', date: '2026-05-15' }, { id: 1436161, title: 'Obsession', query: 'Obsession', date: '2025-03-01' });
const obs = '/ram/Obsession 2025 USA BluRay REMUX UHD DoVi HDR10 2160p Atmos TrueHD7.1-DreamHD';
put(`${obs}.mkv`, 52 * GB); put(`${obs}.[auto-m1339713-r81].mkv`, 52 * GB);
put('/ram/Obsession.2025.1080p.WEB-DL.H264-GRP.mkv', 4 * GB);
await app('/api/refresh'); await app('/api/all');
for (let i = 0; i < 3; i++) { r = await admin('report'); if (!r.body.pending) break; }
ok(r.body.dups.find(d => d.id === 1339713)?.files.length === 2, 'v25.44：两份《痴迷》归成一部', r.body.dups.map(d => [d.id, d.files.map(f => f.path)]).slice(-3));
ok(r.body.movies.includes(1436161) && r.body.dups.find(d => d.id === 1436161) === undefined, 'v25.44：真的那部 2025 年的《Obsession》还是它自己');
ok(same(r.body, await appReport()), 'v25.44：和 App 照三个接口算出来的一样');

// ── v25.46 目录名认不出的剧集照里面的文件名认；还认不出的写进报告；种子里带着的广告小片不算一集；《骸骨骑士》归位
H.tmdb.shows.push({ id: 123528, name: '骸骨骑士大人异世界冒险中', original: 'Skeleton Knight in Another World', first: '2022-04-07', seasons: [{ n: 1, air: '2022-04-07', count: 12 }, { n: 2, air: '2026-10-01', count: 12 }] },
  { id: 225303, name: '积木熊', original: 'BE@RBRICK', first: '2025-03-21', seasons: [{ n: 1, air: '2025-03-21', count: 13 }] },
  { id: 30984, name: '死神', original: 'BLEACH', first: '2004-10-05', seasons: [{ n: 1, air: '2004-10-05', count: 366 }] },
  { id: 7001, name: '别的剧', original: 'Re', first: '2001-01-01', seasons: [{ n: 9, air: '2001-01-01', count: 5 }] });
const ep2 = i => String(i).padStart(2, '0'), ads = ['【更多电视剧集下载请访问 www.BPHDTV.com】【更多剧集打包下载请访问 www.BPHDTV.com】.MKV', '【更多无水印高品质资源请访问 www.Butailing.com】【更多无水印高品质资源请访问 www.Butailing.com】.MP4'];
const sk = '/ram2/Ⅱ.1080p.[Full-12][CN]-Cuven®', sk57 = `${sk}.[auto-tv123528s1-r57]`, bear = '/ram2/Be.BE.S01.2160p.DV.[Full-13][CN-HK-EN]-Cuven®', bleach = '/ram2/BLEACH.Thousand-Year.Blood.War.S04.1080p.[Full-10][CN-HK-EN]-Cuven®';
const one1 = '/ram2/Qy.1080p.[Full-3]-Cuven®', odd = '/ram2/Zz.1080p.[Full-3]-Cuven®', bare = '/ram2/Qx.1080p.[Full-3]-Cuven®', gents = '/ram2/绅士们.The.Gentlemen.S01.2160p.[Full-10]-Cuven®';
for (let i = 1; i <= 12; i++) { put(`${sk}/Skeleton.Knight.in.Another.World.S02E${ep2(i)}.1080p.WEB-DL.mkv`, GB); put(`${sk57}/Skeleton.Knight.in.Another.World.S02E${ep2(i)}.1080p.WEB-DL.mkv`, GB); }
for (let i = 1; i <= 13; i++) put(`${bear}/积木熊.BE@RBRICK.S01E${ep2(i)}.2025.2160p.ATVP.WEB-DL.mkv`, 4 * GB);
for (let i = 1; i <= 10; i++) put(`${bleach}/BLEACH.Thousand-Year.Blood.War.S04E${ep2(i)}.1080p.DSNP.mkv`, GB);
for (let i = 1; i <= 3; i++) { put(`${odd}/Nobody.Knows.This.Show.S01E${ep2(i)}.1080p.mkv`, GB); put(`${bare}/${ep2(i)}.mkv`, GB); }
// 只有一个文件写着别的片名（混进来的一集、一段介绍）：不算数；TMDB 搜出来的名字只有几分像：也不算
for (const n of ['Lioness.S01E01', 'Qy.S01E02', 'Qy.S01E03']) put(`${one1}/${n}.1080p.mkv`, GB);
H.tmdb.shows.push({ id: 7004, name: '别人都知道的节目', original: 'Nobody Knows These Shows', q: ['Nobody Knows This Show'], first: '2020-01-01', seasons: [{ n: 1, air: '2020-01-01', count: 3 }] });
// 目录名写着 10 集，其实只有 8 集正片，另外两个是广告
H.tmdb.shows.push({ id: 7002, name: '绅士们', original: 'The Gentlemen', first: '2024-03-07', seasons: [{ n: 1, air: '2024-03-07', count: 10 }] });
for (let i = 1; i <= 8; i++) put(`${gents}/The.Gentlemen.S01E${ep2(i)}.2160p.mkv`, 5 * GB);
for (const d of [bear, gents]) for (const a of ads) put(`${d}/${a}`, 636976);
put('/ram/' + ads[0], 636976);
put('/ram/Qwx.Zzyv.Unknown.2019.1080p.mkv', 7 * GB); put('/ram/Qwx.Zzyv.Unknown.2019.1080p.sample.mkv', GB / 10);
await app('/api/refresh'); await app('/api/all');
for (let i = 0; i < 4; i++) await app('/api/tv?refresh=1');                    // 目录名先问一轮，认不出的下一轮照文件名问
for (let i = 0; i < 3; i++) { r = await admin('report'); if (!r.body.pending) break; }
{ const all = (await app('/api/tv')).series, of = p => all.find(x => x.path === p) || {}, eps = async p => (await app('/api/tv/episodes?path=' + encodeURIComponent(p))).episodes;
  ok(of(sk).tmdbId === 123528 && of(sk).season === 2 && of(sk).title === '骸骨骑士大人异世界冒险中' && of(sk).total === 12 && !of(sk).tmdbMiss, 'v25.46：目录名只剩「Ⅱ」的，照文件名认出来，片名用 TMDB 的', of(sk));
  ok(of(sk57).season === 2 && of(sk57).code === 'x57' && of(sk57).tmdbId === 123528, 'v25.46：标着第 1 季、下来的是第 2 季：算第 2 季，第 1 季还能请求', of(sk57));
  ok(of(bear).tmdbId === 225303 && of(bear).title === '积木熊', 'v25.46：「Be.BE」照文件名认成《积木熊》', of(bear));
  ok(of(bleach).tmdbId === 30984 && of(bleach).title === '死神' && of(bleach).season === 4, 'v25.46：千年血战篇写明是《死神》', of(bleach));
  ok(of(bear).episodes === 13 && (await eps(bear)).every(e => !/请访问/.test(e.name)), 'v25.46：广告小片不当成第 14、15 集', of(bear).episodes);
  ok(of(gents).episodes === 8 && of(gents).complete === false, 'v25.46：广告凑成「齐了」的，照实写缺两集', of(gents));
  ok(of(odd).tmdbMiss === true && of(bare).tmdbMiss === true && of(one1).tmdbMiss === true && of(odd).title === 'Zz', 'v25.46：文件名也认不出的、只有集号的、只有一集写着别的片名的，照旧认不出，不乱挂', [of(odd), of(bare), of(one1)]);
  const lost = (r.body.lost || []).map(x => `${x.kind}:${x.path.split('/').pop()}${x.ep ? ':' + x.ep : ''}`).sort();
  ok(JSON.stringify(lost) === JSON.stringify(['movie:Qwx.Zzyv.Unknown.2019.1080p.mkv', `show:${bare.split('/').pop()}:3`, `show:${odd.split('/').pop()}:3`, `show:${one1.split('/').pop()}:3`].concat(lost.filter(x => !/Qwx|Qx\.|Zz\.|Qy\./.test(x))).sort()) && !lost.some(x => /sample|请访问/i.test(x)), 'v25.46：App 里看不到的列出来；样片、广告不列', lost);
  ok(!(await app('/api/all')).videos.some(v => /请访问/.test(v.name)), 'v25.46：电影文件夹里的广告也不算影片');
  ok(same(r.body, await appReport()), 'v25.46：和 App 照三个接口算出来的一样'); }
// 照文件名认的记在文件名那个片名下，不记在「Re」这种半截名字下：另一部也叫「Re」的不会跟着认错
{ const re1 = '/ram2/Re.1080p.[Full-2]-Cuven®', re2 = '/ram2/Re.1080p.[Full-2][CN]-Cuven®';
  H.tmdb.shows.push({ id: 65942, name: 'Re：从零开始的异世界生活', original: 'Re ZERO Starting Life in Another World', first: '2016-04-04', seasons: [{ n: 1, air: '2016-04-04', count: 85 }] }, { id: 7003, name: '创作者', original: 'Re CREATORS', first: '2017-04-08', seasons: [{ n: 1, air: '2017-04-08', count: 22 }] });
  H.tmdb.shows.splice(H.tmdb.shows.findIndex(x => x.id === 7001), 1);
  for (let i = 1; i <= 2; i++) { put(`${re1}/Re.ZERO.Starting.Life.in.Another.World.S04E${ep2(i)}.1080p.mkv`, GB); put(`${re2}/Re.CREATORS.S04E${ep2(i)}.1080p.mkv`, GB); }
  await app('/api/refresh'); for (let i = 0; i < 4; i++) await app('/api/tv?refresh=1');
  const all = (await app('/api/tv')).series, of = p => all.find(x => x.path === p) || {};
  ok(of(re1).tmdbId === 65942 && of(re2).tmdbId === 7003, 'v25.46：目录名都只剩「Re」的两部，各认各的', [of(re1), of(re2)]); }

// ── v25.47 片名和另一条没日期、没海报的条目一模一样：App 不显示没有海报的，等于看不到，写明是哪一部
H.tmdb.movies.push({ id: 495764, title: '猛禽小队和哈莉·奎茵', query: 'Birds of Prey (and the Fantabulous Emancipation of One Harley Quinn)', q: ['Birds of Prey'], date: '2020-02-05' }, { id: 1125037, title: 'Birds of Prey', query: 'Birds of Prey', date: '', poster: null });
put('/ram/Birds of Prey 2020 USA BluRay Remux UHD DoVi HDR10 2160p Atmos TrueHD7.1-DreamHD.mkv', 53 * GB);
await app('/api/refresh'); r = await admin('report');
ok(r.body.movies.includes(495764) && !r.body.movies.includes(1125037), 'v25.47：《猛禽小队和哈莉·奎茵》认对', r.body.movies);

console.log(fail ? `✗ 片库自己出的报告 ${pass} 项通过，${fail} 项失败` : `✓ 片库自己出的报告 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
