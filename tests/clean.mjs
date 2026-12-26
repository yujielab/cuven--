// v25.26 – v25.33：片库自动清理（POST /api/admin/lib/clean）——重复的电影删规格低的那份、缺集的季整个删；
// 每一条都按片库现在的样子再对一遍，对不上的不删、说为什么。用一个内存里的 Dropbox 替身：node tests/clean.mjs
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 900) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };

class MemR2 {
  constructor() { this.m = new Map(); }
  async put(key, value, opts = {}) {
    const body = typeof value === 'string' ? value : Buffer.from(value instanceof ArrayBuffer ? new Uint8Array(value) : value).toString('utf8');
    this.m.set(key, { body, meta: (opts && opts.customMetadata) || {}, etag: crypto.randomUUID() });
    return { etag: this.m.get(key).etag };
  }
  async get(key) {
    const e = this.m.get(key);
    if (!e) return null;
    return { body: { cancel: async () => {} }, etag: e.etag, json: async () => JSON.parse(e.body), text: async () => e.body,
      arrayBuffer: async () => new TextEncoder().encode(e.body).buffer, customMetadata: e.meta, httpMetadata: {} };
  }
  async head(key) { const e = this.m.get(key); return e ? { etag: e.etag, customMetadata: e.meta } : null; }
  async delete(key) { this.m.delete(key); }
  async list({ prefix = '', limit = 1000, cursor } = {}) {
    const keys = [...this.m.keys()].filter(k => k.startsWith(prefix)).sort();
    const start = cursor ? +cursor : 0, page = keys.slice(start, start + limit), more = start + limit < keys.length;
    return { objects: page.map(k => ({ key: k, size: this.m.get(k).body.length })), truncated: more, cursor: more ? String(start + limit) : undefined };
  }
}
Object.assign(H.env, { ROOT_FOLDER: '/ram', TV_FOLDER: '/ram2', FILE_CACHE: new MemR2(), OS_ADMIN_TOKEN: 'a'.repeat(32) });

/* 内存里的 Dropbox：files（小写路径 → 条目）；delete_v2 真的删（文件或整个文件夹），删过的记在 trash */
const GB = 1024 ** 3, MB = 1024 ** 2, DAY = 86400_000;
const D = { files: new Map(), log: [], trash: [], deleteFail: new Set(), run: new Map(), old: new Map(), linkFail: new Set(), readFail: new Set(), reads: 0, now: 0, peak: 0, lag: 0, delMode: new Map(), restoreBusy: 0, restoring: 0, au: new Map(), seg: new Map(), on: {} };
/** 只有开头的 mkv：EBML 头 + Segment › Info › Duration（毫秒，TimestampScale 1e6）+ Tracks（au：每条音轨的语言，空的 = 没写）；size：Segment 写着自己多长 */
function mkvHead(sec, au, size) {
  const el = (id, body) => { const b = Buffer.from(body); return Buffer.concat([Buffer.from(id, 'hex'), Buffer.from([0x40 | b.length >> 8, b.length & 255]), b]); };
  const f = Buffer.alloc(8); f.writeDoubleBE(sec * 1000);
  const info = el('1549a966', Buffer.concat([el('2ad7b1', [15, 66, 64]), el('4489', f)]));
  const tr = au ? [el('1654ae6b', Buffer.concat([el('ae', el('83', [1])), ...au.map(l => el('ae', Buffer.concat([el('83', [2]), ...(l ? [el('22b59c', Buffer.from(l))] : [])])))]))] : [];
  const seg = Buffer.concat([info, ...tr]), n = Buffer.alloc(8); n.writeBigUInt64BE(BigInt(size || seg.length) | 1n << 56n);
  return Buffer.concat([Buffer.from('1a45dfa380', 'hex'), Buffer.from('18538067', 'hex'), n, seg]);
}
const iso = t => new Date(t).toISOString().replace(/\.\d{3}Z$/, 'Z');
let seq = 0;
function put(p, size, ageDays = 30) {
  const t = Date.now() - ageDays * DAY;
  const e = { '.tag': 'file', name: p.split('/').pop(), path_display: p, path_lower: p.toLowerCase(), id: 'id:' + (++seq), size, rev: 'rev' + seq,
    content_hash: crypto.createHash('sha256').update(p).digest('hex'), server_modified: iso(t), client_modified: iso(t) };
  D.files.set(e.path_lower, e); D.log.push(e);
  return e;
}
const under = (p, dir) => { const d = dir.toLowerCase(); return !d || p === d || p.startsWith(d + '/'); };
function listing(dir, recursive) {
  const d = String(dir || '').toLowerCase();
  const all = [...D.files.values()].filter(e => under(e.path_lower, d) && e.path_lower !== d);
  const files = all.filter(e => recursive || !e.path_lower.slice(d.length + 1).includes('/'));
  const folders = new Map();
  for (const e of all) {
    const parts = e.path_display.slice(dir.length).split('/').filter(Boolean).slice(0, -1);
    let acc = dir;
    for (const seg of parts) {
      acc += '/' + seg;
      if (!folders.has(acc.toLowerCase())) folders.set(acc.toLowerCase(), { '.tag': 'folder', name: seg, path_display: acc, path_lower: acc.toLowerCase(), id: 'id:dir' + acc });
      if (!recursive) break;
    }
  }
  return [...folders.values(), ...files];
}
const known = d => !d || [...D.files.keys()].some(k => under(k, d.toLowerCase()) && k !== d.toLowerCase());
const base = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host === 'dl.test') {
    const p = decodeURIComponent(u.pathname.slice(1)); D.reads++; D.now++; D.peak = Math.max(D.peak, D.now);
    if (D.lag) await new Promise(r => setTimeout(r, D.lag)); D.now--;
    if (D.readFail.has(p)) return new Response('x', { status: 500 });
    return new Response(mkvHead(D.run.get(p) ?? 6000, D.au.get(p), D.seg.get(p)), { status: 206 });
  }
  if (u.host !== 'api.dropboxapi.com' || u.pathname === '/oauth2/token') return base(input, init);
  if (u.pathname === '/2/users/get_current_account') return Response.json({ account_id: 'dbid:x', email: 'x@example.com', account_type: { '.tag': 'pro' }, root_info: { '.tag': 'user', root_namespace_id: '1', home_namespace_id: '1' } });
  const body = await req.clone().json().catch(() => ({}));
  const nf = () => new Response(JSON.stringify({ error_summary: 'path_lookup/not_found/..', error: { '.tag': 'path_lookup', path_lookup: { '.tag': 'not_found' } } }), { status: 409 });
  if (u.pathname === '/2/files/list_folder') {
    await D.on.list?.(String(body.path || '').toLowerCase());
    if (!known(body.path || '')) return nf();
    return Response.json({ entries: listing(body.path || '', !!body.recursive), has_more: false, cursor: `vd:${D.log.length}:${body.path || ''}:${body.recursive ? 1 : 0}` });
  }
  if (u.pathname === '/2/files/list_folder/continue') {
    const [, at, dir, rec] = String(body.cursor).split(':');
    const entries = D.log.slice(+at).filter(e => under(e.path_lower, dir.toLowerCase()) && (rec === '1' || !e.path_lower.slice(dir.length + 1).includes('/')));
    return Response.json({ entries, has_more: false, cursor: `vd:${D.log.length}:${dir}:${rec}` });
  }
  if (u.pathname === '/2/files/delete_v2') {
    const p = String(body.path || '').toLowerCase();
    await D.on.del?.(p);
    const mode = D.delMode.get(p); D.delMode.delete(p);
    if (mode === '503') return new Response('{}', { status: 503 });
    if (D.deleteFail.has(p)) return new Response(JSON.stringify({ error_summary: 'too_many_write_operations/..' }), { status: 429 });
    const hit = [...D.files.keys()].filter(k => under(k, p));
    if (!hit.length) return nf();
    if (body.parent_rev && D.files.get(p)?.rev !== body.parent_rev) return new Response(JSON.stringify({ error_summary: 'path_write/conflict/file/..' }), { status: 409 });
    for (const k of hit) { const e = D.files.get(k); D.old.set(k, e); D.files.delete(k); D.log.push({ '.tag': 'deleted', name: e.name, path_display: e.path_display, path_lower: e.path_lower }); }
    D.trash.push(body.path);
    if (mode === 'gone503') return new Response('{}', { status: 503 });
    if (mode === 'drop') throw new Error('socket hang up');
    return Response.json({ metadata: { '.tag': hit.length === 1 && hit[0] === p ? 'file' : 'folder', path_display: body.path } });
  }
  if (u.pathname === '/2/files/get_temporary_link') {
    const p = String(body.path || '').toLowerCase(), e = D.files.get(p);
    await D.on.link?.(p);
    if (D.linkFail.has(p)) return new Response('{}', { status: 400 });
    return e ? Response.json({ link: 'https://dl.test/' + encodeURIComponent(p), metadata: e }) : nf();
  }
  if (u.pathname === '/2/files/list_revisions') { const e = D.old.get(String(body.path).toLowerCase()); return e ? Response.json({ is_deleted: true, entries: [e] }) : nf(); }
  if (u.pathname === '/2/files/restore') {
    if (D.restoreBusy) { D.restoring++; await new Promise(r => setTimeout(r, 5)); const n = D.restoring--; if (n > 1) return new Response(JSON.stringify({ error_summary: 'too_many_write_operations/..' }), { status: 409 }); }
    const e = D.old.get(String(body.path).toLowerCase());
    if (!e || e.rev !== body.rev) return new Response(JSON.stringify({ error_summary: 'invalid_revision/..' }), { status: 409 });
    D.files.set(e.path_lower, e); D.log.push(e); return Response.json(e);
  }
  if (u.pathname === '/2/files/get_metadata') {
    const p = String(body.path || '').toLowerCase();
    const f = D.files.get(p);
    if (f) return Response.json(f);
    if (!p || !known(p)) return nf();
    return Response.json({ '.tag': 'folder', name: p.split('/').pop(), path_display: body.path, path_lower: p, id: 'id:dir' + p });
  }
  return new Response('not mocked: ' + u.pathname, { status: 404 });
};

const exp = Math.floor(Date.now() / 1000) + 3600;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const get = async (u, h = {}) => { const r = await H.call(u, 'GET', { Cookie: cookie, ...h }); return { status: r.status, body: await r.json().catch(() => null) }; };
const admin = async (sub, method = 'GET', body, token = H.env.OS_ADMIN_TOKEN) => {
  const r = await H.worker.fetch(new Request(`https://w.test/api/admin/lib/${sub}`, { method, headers: { authorization: 'Bearer ' + token, 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);
  const out = { status: r.status, body: await r.json().catch(() => null) };
  await settle();
  return out;
};
const clean = b => admin('clean', 'POST', b);
const allPaths = async () => ((await get('/api/all')).body?.videos || []).map(v => v.path).sort();
const tvList = async () => ((await get('/api/tv?refresh=1', { authorization: 'Bearer ' + H.env.OS_ADMIN_TOKEN })).body?.series || []);   // v25.34：带后台口令的强制重列不限次数
const has = p => D.files.has(p.toLowerCase());
const movesNow = async () => new Map((await get('/api/lib/moves')).body?.moves || []);
const why = (r, p) => ((r.body?.held || []).find(x => x.path === p) || {}).why || '';

// ── 片库：电影（重复的几组）、剧集（几季）
const M = {
  uhd: put('/ram/Dune.2021.2160p.UHD.BluRay.REMUX.DV.HDR.TrueHD.Atmos.7.1.mkv', 60 * GB),
  hd: put('/ram/Dune.2021.1080p.BluRay.x264.DTS.5.1.mkv', 12 * GB),
  hd2: put('/ram/Sub/Dune (2021) 1080p WEB-DL.mkv', 8 * GB),
  aLo: put('/ram/Arrival.2016.1080p.WEB-DL.DDP5.1.mkv', 6 * GB),
  aHi: put('/ram/Arrival.2016.2160p.WEB-DL.DV.DDP5.1.Atmos.mkv', 20 * GB),
  cd1: put('/ram/Heat.1995.CD1.1080p.mkv', 4 * GB),
  cd2: put('/ram/Heat.1995.CD2.1080p.mkv', 4 * GB),
  dc: put("/ram/Blade.Runner.1982.Director's.Cut.1080p.mkv", 9 * GB),
  th: put('/ram/Blade.Runner.1982.1080p.BluRay.mkv', 8 * GB),
  big: put('/ram/Tiny.2020.2160p.mkv', 30 * GB),
  small: put('/ram/Tiny.2020.1080p.mkv', 150 * MB),
  fat: put('/ram/Fat.2020.1080p.mkv', 40 * GB),
  thin: put('/ram/Fat.2020.2160p.mkv', 3 * GB),
  web: put('/ram/飞驰人生2.Pegasus.2.2024.2160p.WEB-DL.H.265.DV.HDR.HFR.DDP7.1.Atmos-PandaQT.mp4', 19 * GB),
  own: put('/ram/Pegasus.2.2024.YUJIELAB.正版授权.mkv', 19 * GB),
  rmx: put('/ram/Bac.Nord.2020.UHD.BluRay.REMUX.2160p.HEVC.DTS-HD.MA5.1-DreamHD.mkv', 46 * GB),
  enc: put('/ram/The.Stronghold.2020.UHD.BluRay.2160p.x265.10bit.HDR-MiniHD.mkv', 20 * GB),
  r1080: put('/ram/Up.2009.1080p.BluRay.REMUX.AVC.DTS-HD.MA.5.1.mkv', 25 * GB),
  u2160: put('/ram/Up.2009.2160p.WEB-DL.DV.HDR.DDP5.1.mkv', 15 * GB)
};
// v25.28：同一部片、不是同一部片的几对
const T = {
  nom: put('/ram/Nomadland.2020.2160p.WEB-DL.DV.HDR.DDP5.1.mkv', 18 * GB), min: put('/ram/Minari.2020.1080p.WEB-DL.DDP5.1.mkv', 7 * GB),
  bigK: put('/ram/The.Round.Up.2024.2160p.WEB-DL.DV.HDR.DDP5.1.mkv', 18 * GB), bigD: put('/ram/Beomjoe.Dosi.2024.1080p.WEB-DL.DDP5.1.mkv', 7 * GB), bigX: put('/ram/Beomjoe.Dosi.2024.720p.WEB-DL.mkv', 3 * GB),
  t1: put('/ram/Same.Name.2024.2160p.WEB-DL.DV.HDR.DDP5.1.[auto-m111-r1].mkv', 18 * GB), t2: put('/ram/Same.Name.2024.1080p.WEB-DL.[auto-m222-r2].mkv', 7 * GB),
  t3: put('/ram/Same.Name.2024.720p.WEB-DL.mkv', 3 * GB),
  zh: put('/ram/一部片.One.Film.2023.2160p.WEB-DL.DV.HDR.mkv', 18 * GB), en: put('/ram/一部片.2023.1080p.WEB-DL.mkv', 7 * GB),
  tagK: put('/ram/Another.Way.2022.2160p.WEB-DL.DV.HDR.mkv', 18 * GB), tagD: put('/ram/Ling.Yi.Tiao.Lu.2022.1080p.WEB-DL.[auto-m333-r9].mkv', 7 * GB),
  y1: put('/ram/Twin.Title.2019.2160p.WEB-DL.DV.HDR.mkv', 18 * GB), y2: put('/ram/Twin.Title.1979.1080p.BluRay.mkv', 7 * GB)
};
// 剧集：/ram2 底下
const S = {
  gap: '/ram2/Gap.Show.S01.[全10集].1080p.[auto-tv801s1-r1]', full: '/ram2/Full.Show.S01.Full-6', loose: '/ram2/Loose.Show.S01.[全8集]',
  fresh: '/ram2/Fresh.Show.S01.[全10集]', nodecl: '/ram2/Plain.Show.S01', multi: '/ram2/Multi.Show.S01.[全6集].[auto-tv802s1-r1]',
  lic: '/ram2/Lic.Show.S01.[全10集].正版授权'
};
for (let i = 1; i <= 5; i++) put(`${S.gap}/Gap.Show.S01E0${i}.1080p.mkv`, 2 * GB);
put(`${S.full}/Full.Show.S01E01-E02.mkv`, 2 * GB);                                // 一个文件两集
for (let i = 3; i <= 6; i++) put(`${S.full}/Full.Show.S01E0${i}.mkv`, 2 * GB);
for (let i = 1; i <= 3; i++) put(`${S.loose}/Loose.Show.S01E0${i}.mkv`, 2 * GB);
put(`${S.loose}/Loose.Show.Finale.Uncut.mkv`, 2 * GB);                              // 认不出集号
for (let i = 1; i <= 2; i++) put(`${S.fresh}/Fresh.Show.S01E0${i}.mkv`, 2 * GB);
put(`${S.fresh}/Fresh.Show.S01E03.mkv`, 2 * GB, 1);                                 // 昨天才传进来
for (let i = 1; i <= 2; i++) put(`${S.nodecl}/Plain.Show.S01E0${i}.mkv`, 2 * GB);
put(`${S.multi}/Multi.Show.S01E01E02.mkv`, 2 * GB);
put(`${S.multi}/Multi.Show.S01E03.mkv`, 2 * GB);
for (let i = 1; i <= 3; i++) put(`${S.lic}/Lic.Show.S01E0${i}.mkv`, 2 * GB);

// 4K 原盘和同分辨率的几份压制版（v25.30）
const RX = put('/ram/Nord.Film.2020.UHD.BluRay.REMUX.2160p.HEVC.DTS-HD.MA5.1.mkv', 46 * GB), RE = put('/ram/Nord.Film.2020.UHD.BluRay.2160p.x265.10bit.HDR.mkv', 20 * GB);
const RD = put('/ram/Nord.Film.2020.2160p.WEB-DL.DV.H.265.mkv', 20 * GB), RA = put('/ram/Nord.Film.2020.2160p.HDR.TrueHD.Atmos.mkv', 30 * GB);
for (const id of [70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 801, 802]) H.tmdb.shows.push({ id, name: 'T' + id, original: 'T' + id, first: '2020-01-01', seasons: [{ n: 1, air: '2020-01-01', count: 8, eps: Array.from({ length: 8 }, () => ({ zh: 'x', en: 'x' })) }] });
H.env.TMDB_API_KEY = H.env.TMDB_API_KEY || 'k';
// v25.33 用的几对（开头就得在，快照里才有）
const film = (n, gb = 5) => put('/ram/v33/' + n, gb * GB);
const F = {
  k4: film('Live.Keep.2020.2160p.mkv', 20), d4: film('Live.Keep.2020.1080p.mkv'), k4b: film('Size.Keep.2020.2160p.mkv', 20), d4b: film('Size.Keep.2020.1080p.mkv'),
  k8: film('Blind.One.2020.2160p.mkv', 20), d8: film('Blind.One.2020.1080p.mkv'), k13: film('Late.Answer.2020.2160p.mkv', 20), d13: film('Late.Answer.2020.1080p.mkv'), d13b: film('Late.Answer.2020.720p.mkv', 3),
  kr: film('Retry.Read.2020.2160p.mkv', 20), dr: film('Retry.Read.2020.1080p.mkv')
};
const AU = [film('Auto.Film.2020.2160p.mkv', 20), put('/auto/Auto.Film.2020.1080p.mkv', 5 * GB), put('/auto/Auto.Film.2020.720p.mkv', 3 * GB, 1)];
const many = Array.from({ length: 10 }, (_, i) => [film(`Many.Film.${String.fromCharCode(97 + i).repeat(3)}.2020.2160p.mkv`, 20), film(`Many.Film.${String.fromCharCode(97 + i).repeat(3)}.2020.1080p.mkv`)]);
// 第二轮独立审查用的几对
const w2 = (dir, a, b, o = {}) => [put(`/ram/${dir}${a}`, (o.k || 20) * GB), put(`/ram/${o.dd || ''}${b}`, (o.d || 5) * GB)];
const W = {
  dub: w2('', '冰雪奇缘.2013.2160p.mkv', '冰雪奇缘.2013.1080p.mkv', { dd: '国语配音版/' }), dc: w2('', 'Alien.1979.2160p.mkv', 'Alien.1979.1080p.mkv', { dd: "Alien.1979.Director's.Cut/" }),
  cd: w2('Tora.1970.2160p/CD1/', 'Tora.1970.2160p.mkv', 'Tora.1970.1080p.mkv', { dd: 'Tora.1970.1080p/CD2/' }), own: w2('', 'Own.Film.2024.2160p.mkv', 'Own.Film.2024.1080p.mkv', { dd: 'YUJIELAB.正版授权/' }),
  raw: w2('', '沙丘.2021.1080p.WEB-DL.mkv', '沙丘.2021.mkv', { k: 3, d: 20 }), en: w2('', 'Voice.Film.2020.2160p.mkv', 'Voice.Film.2020.1080p.mkv'), yue: w2('', 'Canton.Film.2020.2160p.mkv', 'Canton.Film.2020.1080p.mkv'),
  one: w2('', 'Track.Film.2020.2160p.mkv', 'Track.Film.2020.1080p.mkv'), same: w2('', 'Both.Film.2020.2160p.mkv', 'Both.Film.2020.1080p.mkv'),
  half: w2('', 'Broken.Film.2020.2160p.mkv', 'Broken.Film.2020.1080p.mkv'), year: w2('GITS (1995)/', 'GITS.2160p.mkv', 'GITS.1080p.mkv', { dd: 'GITS (2017)/' }),
  nth: w2('指环王1/', 'LOTR.2160p.mkv', 'LOTR.1080p.mkv', { dd: '指环王2/' }), feat: w2('Alpha Story/', 'Feature.2160p.mkv', 'Feature.1080p.mkv', { dd: 'Beta Story/' }), two: w2('丙片/', 'Gamma.2160p.mkv', 'Gamma.1080p.mkv', { dd: 'Gamma/' })
};
const X2 = [put('/ram/Equal.Film.2020.1080p.mkv', 5 * GB), put('/ram/Equal.Film.2020.1080p (1).mkv', 5 * GB)]; X2[1].content_hash = X2[0].content_hash;
const L3 = [put('/ram/Chain.Film.2020.2160p.mkv', 20 * GB), put('/ram/Chain.Film.2020.1080p.mkv', 8 * GB), put('/ram/Chain.Film.2020.720p.mkv', 3 * GB)];
const R3 = ['Swap', 'Lock', 'Blind'].map(n => [put(`/ram/${n}.Film.2020.2160p.mkv`, 20 * GB), put(`/ram/${n}.Film.2020.1080p.mkv`, 5 * GB)]);
let paths = await allPaths();
ok(paths.length === 110 && paths.includes(M.hd.path_display), '开始：片库里的电影文件都在', paths.length);
const tvs = await tvList();
const sp = p => tvs.find(s => String(s.path || '').toLowerCase() === p.toLowerCase());
ok(sp(S.gap) && sp(S.gap).declared === 10 && sp(S.gap).episodes === 5, '开始：缺集的季在剧集表里（10 集只有 5 集）', tvs.map(s => [s.path, s.episodes, s.declared]));

// ── 门
ok((await H.worker.fetch(new Request('https://w.test/api/admin/lib/clean', { method: 'POST', body: '{}' }), H.env, H.ctx)).status === 401, '不带机密：401');
ok((await admin('clean', 'POST', {}, 'b'.repeat(32))).status === 401, '机密不对：401');

// ── 只核对（dry）：不删，回会删哪些
let r = await clean({ dry: true, movies: [{ keep: M.uhd.path_display, drop: [M.hd.path_display] }], seasons: [S.gap] });
ok(r.status === 200 && r.body.dry === true && r.body.would.length === 2 && r.body.deleted.length === 0 && has(M.hd.path_display) && has(`${S.gap}/Gap.Show.S01E01.1080p.mkv`),
   'dry：只回会删的，一个都不删', r.body);

// ── 电影：留规格高的、删规格低的；各种不该删的说为什么
r = await clean({ movies: [
  { keep: M.uhd.path_display, drop: [M.hd.path_display, M.hd2.path_display] },     // 两份低的都删
  { keep: M.aLo.path_display, drop: [M.aHi.path_display] },                         // 上报旧了：要删的更高
  { keep: M.cd1.path_display, drop: [M.cd2.path_display] },                         // 分卷
  { keep: M.th.path_display, drop: [M.dc.path_display] },                           // 版本
  { keep: M.big.path_display, drop: [M.small.path_display] },                       // 太小（样片）
  { keep: M.thin.path_display, drop: [M.fat.path_display] },                        // 留下的不到十分之一
  { keep: '/ram/Gone.2020.2160p.mkv', drop: [M.th.path_display] },                  // 留下的那份不在了
  { keep: M.uhd.path_display, drop: ['/ram/Never.Was.2020.1080p.mkv'] },            // 要删的本来就没有
  { keep: M.web.path_display, drop: [M.own.path_display] },                         // v25.27：正版授权 / 自己的标记
  { keep: M.enc.path_display, drop: [M.rmx.path_display] },                         // v25.27：REMUX 换同分辨率的压制版
  { keep: M.u2160.path_display, drop: [M.r1080.path_display] }                      // 1080p REMUX 换 2160p：删
] });
const del = (r.body?.deleted || []).map(x => x.path).sort();
ok(r.status === 200 && del.length === 3 && del.includes(M.hd.path_display) && del.includes(M.hd2.path_display) && del.includes(M.r1080.path_display), '删了规格低的三份（1080p 的 REMUX 换 2160p 也删）', r.body);
ok(/REMUX/.test(why(r, M.rmx.path_display)) && has(M.rmx.path_display), 'v25.27：REMUX 换同分辨率的压制版：不删', why(r, M.rmx.path_display));
ok(!has(M.hd.path_display) && !has(M.hd2.path_display) && has(M.uhd.path_display) && D.trash.includes(M.hd.path_display), 'Dropbox 里删掉了（进回收站），高的留着');
ok(/规格更高/.test(why(r, M.aHi.path_display)) && has(M.aHi.path_display), '要删的那份规格更高：不删', why(r, M.aHi.path_display));
ok(/分卷/.test(why(r, M.cd2.path_display)) && has(M.cd2.path_display), 'CD1 / CD2：不删', why(r, M.cd2.path_display));
ok(/版本/.test(why(r, M.dc.path_display)) && has(M.dc.path_display), '导演剪辑和普通版：不删', why(r, M.dc.path_display));
ok(/小于 200MB/.test(why(r, M.small.path_display)) && has(M.small.path_display), '有一份小于 200MB：不删', why(r, M.small.path_display));
ok(/十分之一/.test(why(r, M.fat.path_display)) && has(M.fat.path_display), '留下的不到要删的十分之一：不删', why(r, M.fat.path_display));
ok(/留下的那份不在/.test(why(r, M.th.path_display)) && has(M.th.path_display), '留下的那份不在片库里：不删', why(r, M.th.path_display));
ok((r.body.gone || []).some(x => x.path === '/ram/Never.Was.2020.1080p.mkv'), '要删的本来就没有：gone');
ok(/正版 \/ 授权/.test(why(r, M.own.path_display)) && has(M.own.path_display), 'v25.27：名字写着正版授权 / YUJIELAB：不删', why(r, M.own.path_display));
paths = await allPaths();
ok(!paths.includes(M.hd.path_display) && !paths.includes(M.hd2.path_display) && paths.includes(M.uhd.path_display), '片库快照里摘掉了删的两份', paths);
// v25.45：有人在删掉的那份上看到一半：挪动表里记着它换成了留下的那份（App、网页版照它接「继续观看」）；没删的不记
let went = await movesNow();
ok(went.size === 3 && went.get(M.hd.path_display) === M.uhd.path_display && went.get(M.hd2.path_display) === M.uhd.path_display && went.get(M.r1080.path_display) === M.u2160.path_display,
   'v25.45：删掉的三份各自接到留下的那份上，没删的不记', [...went]);
// 再叫一次同样的：已经删了 → gone，不报错
r = await clean({ movies: [{ keep: M.uhd.path_display, drop: [M.hd.path_display] }] });
ok(r.status === 200 && r.body.deleted.length === 0 && r.body.gone.some(x => x.path === M.hd.path_display), '再叫一次：已经删了的算 gone', r.body);

// ── v25.28：留的和删的得是同一部片，片库自己认（后台给的那一对可能是错的，或者有人乱报）
H.env.TMDB_API_KEY = H.env.TMDB_API_KEY || 'k';
H.tmdb.movies.push({ id: 91, title: '无依之地', query: 'Nomadland', date: '2020-09-11' }, { id: 92, title: '米纳里', query: 'Minari', date: '2020-02-14' },
  { id: 93, title: '犯罪都市4', query: 'The Round Up', en: 'The Round Up', original: 'Beomjoe Dosi', q: ['Beomjoe Dosi'], date: '2024-04-24' },
  { id: 333, title: '另一条路', query: 'Another Way', date: '2022-05-01' },
  { id: 94, title: '同名片', query: 'Twin Title', date: '2019-05-01' }, { id: 95, title: '同名老片', query: 'Twin Title', date: '1979-05-01' });
// v25.32：片名写法不同的，光编号一样不删，要片长也一样
const run = (e, sec) => D.run.set(e.path_lower, sec);
run(T.bigK, 6540); run(T.bigX, 6900); run(T.bigD, 0); run(T.tagK, 7000); run(T.tagD, 7003); run(T.zh, 6000);
r = await clean({ movies: [{ keep: T.bigK.path_display, drop: [T.bigD.path_display, T.bigX.path_display] }] });
ok(/读不出片长/.test(why(r, T.bigD.path_display)) && has(T.bigD.path_display), 'v25.32：片名不同、TMDB 说是同一部，量不出片长：不删', why(r, T.bigD.path_display));
ok(/片长也差 360 秒/.test(why(r, T.bigX.path_display)) && has(T.bigX.path_display), 'v25.32：片名不同、片长差 6 分钟：不删', why(r, T.bigX.path_display));
run(T.bigD, 6544); T.bigD.rev += 'x';                                                    // 换了一版（量过的按 rev 记着，不会拿旧的）
r = await clean({ movies: [
  { keep: T.nom.path_display, drop: [T.min.path_display, M.aLo.path_display, M.th.path_display] },   // 三部别的片
  { keep: T.bigK.path_display, drop: [T.bigD.path_display] },                                         // 同一部：一份英文名、一份原名
  { keep: T.t1.path_display, drop: [T.t2.path_display, T.t3.path_display] },                          // 编号不一样的不删；没编号、名字一样的删
  { keep: T.zh.path_display, drop: [T.en.path_display] },                                             // 中文名一样
  { keep: T.tagK.path_display, drop: [T.tagD.path_display] },                                         // 一份只有编号认得出
  { keep: T.y1.path_display, drop: [T.y2.path_display] }                                              // 同名、差四十年
] });
const sf = (r.body?.deleted || []).map(x => x.path).sort();
ok(r.status === 200 && has(T.min.path_display) && has(M.aLo.path_display) && has(M.th.path_display) && /认不出是同一部/.test(why(r, T.min.path_display))
   && /年份不一样/.test(why(r, M.aLo.path_display)), 'v25.28：不是同一部片：一份都不删', r.body);
ok(sf.length === 3 && !has(T.bigD.path_display) && !has(T.t3.path_display) && !has(T.en.path_display),
   'v25.28：名字写法不同、TMDB 认出来是同一部：照删；中文名一样的也删', sf);
ok(/按名字问 TMDB 也认不出/.test(why(r, T.tagD.path_display)) && has(T.tagD.path_display), 'v25.33：只有请求添加的编号对得上、名字自己认不出来：不删', why(r, T.tagD.path_display));
ok(/编号不一样/.test(why(r, T.t2.path_display)) && has(T.t2.path_display), 'v25.28：请求添加的编号不一样：不删', why(r, T.t2.path_display));
ok(/年份不一样/.test(why(r, T.y2.path_display)) && has(T.y2.path_display), 'v25.28：同名、差几十年的两部：不删', why(r, T.y2.path_display));
H.tmdb.fail = () => true;
r = await clean({ movies: [{ keep: T.nom.path_display, drop: [T.min.path_display] }, { keep: T.y1.path_display, drop: [M.aLo.path_display] }] });
ok(r.status === 200 && r.body.deleted.length === 0 && /问不到 TMDB/.test(why(r, T.min.path_display)) && has(T.min.path_display), 'v25.28：TMDB 问不成：不删', r.body);
H.tmdb.fail = null;

// ── 季：缺集的整个删；齐的、认不出集号的、刚传进来的、没写一共几集的不删
r = await clean({ seasons: [S.gap, S.full, S.loose, S.fresh, S.nodecl, S.multi, S.lic, '/ram2/Nope.Show.S01'] });
const sd = (r.body?.deleted || []).map(x => x.path.toLowerCase()).sort();
ok(r.status === 200 && sd.length === 2 && sd.includes(S.gap.toLowerCase()) && sd.includes(S.multi.toLowerCase()) && !known(S.gap) && !known(S.multi)
   && D.trash.some(x => x.toLowerCase() === S.gap.toLowerCase()), '缺集的季整个删（进回收站）', r.body);
const gd = r.body.deleted.find(x => x.path.toLowerCase() === S.gap.toLowerCase()) || {};
ok(gd.want === 10 && gd.have === 5 && gd.files === 5, '记下一共几集、有几集', gd);
went = await movesNow();
ok(![...went.keys()].some(p => p.startsWith(S.gap + '/') || p.startsWith(S.multi + '/')) && went.get(M.hd.path_display) === M.uhd.path_display, 'v25.45：缺集的季整个删、没有另一份：没有地方可接，以前记的还在', [...went].slice(-8));
const md = r.body.deleted.find(x => x.path.toLowerCase() === S.multi.toLowerCase()) || {};
ok(md.want === 6 && md.have === 3 && md.files === 2, 'S01E01E02 算两集：6 集只有 3 集，照样是缺集', md);
ok(/齐/.test(why(r, S.full)) && known(S.full), '一个文件两集算两集：齐的不删', why(r, S.full));
ok(/认不出/.test(why(r, S.loose)) && known(S.loose), '有认不出集号的文件：不删', why(r, S.loose));
ok(/3 天内/.test(why(r, S.fresh)) && known(S.fresh), '3 天内有新文件：不删', why(r, S.fresh));
ok(/没写一共几集/.test(why(r, S.nodecl)) && known(S.nodecl), '目录名没写一共几集：不删', why(r, S.nodecl));
ok((r.body.gone || []).some(x => x.path === '/ram2/Nope.Show.S01'), '剧集表里没有的季：gone');
ok(/正版 \/ 授权/.test(why(r, S.lic)) && known(S.lic), 'v25.27：季的目录名写着正版授权：不删', why(r, S.lic));
const tv2 = await tvList();
ok(!tv2.some(s => String(s.path || '').toLowerCase() === S.gap.toLowerCase()) && tv2.some(s => String(s.path || '').toLowerCase() === S.full.toLowerCase()),
   '删完重建了剧集表：缺集的那季没了，别的还在', tv2.map(s => s.path));
// ── 4K 原盘胜过压制版（v25.30）
r = await clean({ movies: [{ keep: RX.path_display, drop: [RE.path_display, RD.path_display, RA.path_display] }] });
ok(r.body.deleted.length === 1 && r.body.deleted[0].path === RE.path_display && has(RX.path_display), '留 4K 原盘、删同分辨率的 HDR 压制版', r.body);
ok(/规格更高/.test(why(r, RD.path_display)) && /规格更高/.test(why(r, RA.path_display)) && has(RD.path_display) && has(RA.path_display), '杜比视界的、音轨更好的压制版：不删', r.body.held);
const W30 = await H.internals(), rk = W30.appSpecRank;
ok(!W30.cleanRemuxWins(rk('X.1080p.REMUX.mkv'), rk('X.1080p.HDR.mkv'), 9, 1) && !W30.cleanRemuxWins(rk('X.2160p.REMUX.mkv'), rk('X.2160p.HDR.mkv'), 1, 9), '1080p 的、压制版更大的：不算原盘赢');

// ── 同一季有好几份（v25.29，dups）：两份都现列一遍；对不上的不删
const tag = n => `[auto-tv${n}s1-r${n}]`;
const season = (dir, eps, gb = 2, age = 30, spec = '') => { for (const i of eps) put(`${dir}/Show.S01E${String(i).padStart(2, '0')}${spec}.mkv`, gb * GB, age); return dir; };
const E = [1, 2, 3, 4];
const P = (n, x) => `/ram2/Dup${n}.S01.${x}.${tag(n)}`;
const Q = {
  a: [season(P(1, '2160p.DV.[Full-4]'), E, 5), season(P(1, '1080p.[Full-4]'), E)],            // 规格高的留
  b: [season(P(2, '1080p.[Full-4]'), E), season(P(2, '2160p.[Full-4]'), E, 5)],               // 上报旧了：要删的更高
  c: [season(P(3, '2160p.[Full-4]'), [1, 2, 3], 5), season(P(3, '1080p.[Full-4]'), E)],       // 留下的不齐
  d: [season(P(4, '2160p.[Full-4]'), E, 5), season(P(4, '1080p.[Full-5]'), [1, 2, 3, 4, 5])], // 要删的多一集
  e: [season(P(5, '2160p.[Full-4]'), E, 5), season(P(5, '1080p.[Full-4].正版授权'), E)],
  f: [season(P(6, '2160p.[Full-4].[CN]'), E, 5), season(P(6, '1080p.[Full-4].[CN-HK]'), E)],  // 语言少了
  g: [season(P(7, '2160p.[Full-4]'), E, 5, 1), season(P(7, '1080p.[Full-4]'), E)],            // 留下的昨天才传完
  h: [season(P(8, '2160p.[Full-4]'), E, 5), season(P(9, '1080p.[Full-4]'), E)],               // 不是同一部剧
  i: [season(P(10, '1080p.[Full-4]'), E), season(P(10, '1080p.(1).[Full-4]'), E)],            // 一模一样的两份
  j: [season(P(11, '1080p.[Full-4]'), E, 1), season(P(11, '1080p.x.[Full-4]'), E, 3)],        // 小了一半以上
  k: [season(P(12, '2160p.HDR.[Full-4]'), E, 5), season(P(12, '2160p.REMUX.[Full-4]'), E, 9)],
  l: [season(P(13, '2160p.[Full-4]'), E, 5), season(P(13, "1080p.Director's.Cut.[Full-4]"), E)]
};
await tvList();
const dups = Object.values(Q).map(([keep, drop]) => ({ keep, drop: [drop] }));
r = await clean({ dups: dups.slice(0, 1), dry: true });
ok(r.body.dups === true && r.body.would.length === 1 && r.body.would[0].kind === 'seasondup' && known(Q.a[1]), 'dups dry：只核对', r.body);
r = await clean({ dups });
const dd = r.body.deleted.map(x => x.path).sort();
ok(dd.length === 2 && dd.includes(Q.a[1]) && dd.includes(Q.i[1]) && !known(Q.a[1]) && known(Q.a[0]) && known(Q.i[0]), 'dups：规格低的、一模一样的那份删了，留下的还在', r.body);
went = await movesNow();
ok(E.every(i => went.get(`${Q.a[1]}/Show.S01E0${i}.mkv`) === `${Q.a[0]}/Show.S01E0${i}.mkv` && went.get(`${Q.i[1]}/Show.S01E0${i}.mkv`) === `${Q.i[0]}/Show.S01E0${i}.mkv`) && ![...went.keys()].some(p => p.startsWith(Q.b[1] + '/')),
   'v25.45：删掉的那一季，每一集接到留下的同一集上', [...went].slice(-9));
for (const [k, re] of Object.entries({ b: /规格更高/, c: /也不齐/, d: /没有第 5 集/, e: /正版/, f: /语言/, g: /3 天内/, h: /同一部剧/, j: /小了一半/, k: /REMUX/, l: /版本不一样/ }))
  ok(re.test(why(r, Q[k][1])) && known(Q[k][1]) && known(Q[k][0]), 'dups 不删：' + re, why(r, Q[k][1]));
r = await clean({ dups: [{ keep: Q.b[0], drop: [Q.b[1]] }, { keep: Q.b[1], drop: [Q.b[0]] }] });
ok(r.body.deleted.length === 0 && known(Q.b[0]) && known(Q.b[1]), '两条互相矛盾（又留又删）：一个都不删', r.body);
const C2 = await H.internals();
ok(C2.cleanSameShow('The.Brothers.Sun.S01.2160p.DV.[Full-8]', '兄弟之道.The.Brothers.Sun.S01.2160p.DV.[Full-8]') && C2.cleanSameShow('Neagley.S01.2160p.DV (1).[Full-8]', 'Neagley.S01.2160p.DV.[Full-8]')
   && !C2.cleanSameShow('The.Heart.S02.2160p', 'The.Heat.S02.2160p') && !C2.cleanSameShow('命中婚劫.2160p', '命中注定.2160p'), '是不是同一部剧：中文名、英文名有一个一样才算');
r = await clean({ dups: [{ keep: '/ram2/Nope', drop: [Q.c[1]] }, { keep: Q.a[0], drop: [Q.a[1], Q.a[0]] }] });
ok(r.body.deleted.length === 0 && /留下的那份不在/.test(why(r, Q.c[1])) && r.body.gone.some(x => x.path === Q.a[1]) && known(Q.a[0]), '留下的不在：不删；删过的算 gone；自己删自己：不删', r.body);

// ── v25.32 对抗：编号一样（后台照编号配的对）、其实不是同一部 / 不是同一版
const A = [
  ['同名不同年', 'King.Kong.2005.2160p.mkv', 'King.Kong.1976.1080p.mkv', /年份不一样/],
  ['年份差一年', 'The.Girl.2012.2160p.mkv', 'The.Girl.2013.1080p.mkv', /年份不一样/],
  ['都没写年份', 'King.Kong.2160p.WEB-DL.mkv', 'King.Kong.1080p.BluRay.mkv', /没写年份/],
  ['一边没写年份', 'King.Kong.2005.2160p.mkv', 'King.Kong.1080p.mkv', /没写年份/],
  ['片名自带年份、没写上映年', 'Wonder.Woman.1984.2020.2160p.mkv', 'Wonder.Woman.1984.1080p.mkv', /年份不一样/],
  ['1920x1080 不当年份', 'Heat.2160p.mkv', 'Heat.1920x1080.mkv', /没写年份/],
  ['导演剪辑', 'Kingdom.of.Heaven.2005.2160p.mkv', "Kingdom.of.Heaven.2005.Director's.Cut.1080p.mkv", /版本不一样/],
  ['加长', 'Aliens.1986.2160p.mkv', 'Aliens.1986.Extended.1080p.mkv', /版本不一样/],
  ['IMAX', 'Dune.2021.2160p.mkv', 'Dune.2021.IMAX.1080p.mkv', /版本不一样/],
  ['扎导版', 'Justice.League.2021.2160p.mkv', 'Justice.League.2021.Snyder.Cut.1080p.mkv', /版本不一样/],
  ['黑白版', 'Logan.2017.2160p.mkv', 'Logan.2017.Noir.Edition.1080p.mkv', /版本不一样/],
  ['粤语版', '无间道.2002.2160p.国语版.mkv', '无间道.2002.1080p.粤语版.mkv', /语言/],
  ['上下部（中文）', '战争与和平.1966.上.2160p.mkv', '战争与和平.1966.下.1080p.mkv', /分卷不一样/],
  ['Part One / Two 写在年份后面', 'It.2017.Part.One.2160p.mkv', 'It.2017.Part.Two.1080p.mkv', /分卷不一样/],
  ['Vol. 1 / 2', 'Nymphomaniac.2013.Vol.1.2160p.mkv', 'Nymphomaniac.2013.Vol.2.1080p.mkv', /分卷不一样/],
  ['A / B 两半', 'Old.Film.1950.2160p.A.mkv', 'Old.Film.1950.1080p.B.mkv', /分卷不一样/],
  ['-1 / -2 两半', 'Old.Film.1950.HD-1.mkv', 'Old.Film.1950.HD-2.mkv', /分卷不一样/],
  ['续集数字', '流浪地球.2.2023.2160p.mkv', '流浪地球.2023.1080p.mkv', /片名对不上/],
  ['译名相同、英文名不同', '误杀.Sheep.Without.a.Shepherd.2019.2160p.mkv', '误杀.The.Guilty.2019.1080p.mkv', /片名对不上/],
  ['英文名相同、中文名不同', '寄生.Parasite.2019.2160p.mkv', '变异寄生.Parasite.2019.1080p.mkv', /片名对不上/],
  ['同名的剧集混进来', 'Fargo.1996.2160p.mkv', 'Fargo.1996.S01E01.1080p.mkv', /像剧集/],
  ['没有片名', '2019.2160p.mkv', '2019.1080p.mkv', /片名对不上|没写年份/]
];
// 直接问 cleanSameFilm：两份现放进 Dropbox 替身，片长 x / y 秒（0 = 读不出来），按名字问 TMDB 各得 id
let sfN = 0;
const sfOf = async (a, b, ids, x = 6000, y = 6000, same) => {
  const dir = `/ram/adv${++sfN}`, k = put(`${dir}/k/${a}`, 9 * GB), d = put(`${dir}/d/${b}`, same ? 9 * GB : 5 * GB);
  run(k, x); run(d, y); if (same) d.content_hash = k.content_hash;
  const id = Array.isArray(ids) ? ids : [ids, ids];
  return C2.cleanSameFilm({ name: a, size: k.size, path: k.path_display }, { name: b, size: d.size, path: d.path_display }, typeof ids === 'function' ? ids : async n => (n === a.replace(/\[auto-[^\]]*\]/, '') ? id[0] : id[1]), Object.assign(async v => D.run.get(v.path.toLowerCase()) || null, { map: {} }), H.env);   // 当函数用是给 v25.32 的（拿旧代码跑这一份看哪几条是红的）
};
for (const [n, a, b, re] of A) { const v = C2.cleanNames(a, b), w = await sfOf(a, b, 0); ok(!v.ok && re.test(w.why || ''), '对抗·' + n, [v, w]); }
for (const [n, a, b] of [['大小写、标点', 'Spider-Man.No.Way.Home.2021.2160p.mkv', 'spider man no way home (2021) 1080p.mkv'], ['带中文名 / 不带', '沙丘.Dune.2021.2160p.mkv', 'Dune.2021.1080p.mkv'], ['拷贝留下的 (1)', 'Dune.2021.2160p.mkv', 'Dune.2021.2160p (1).mkv'],
  ['片名里有年份', 'Blade.Runner.2049.2017.2160p.mkv', 'Blade.Runner.2049.2017.1080p.mkv'], ['重音字母', 'Amélie.2001.2160p.mkv', 'Amelie.2001.1080p.mkv'], ['& 和 and', 'Fast.&.Furious.2009.2160p.mkv', 'Fast.and.Furious.2009.1080p.mkv'], ['声道 5.1 结尾不当分卷', 'Dune.2021.2160p.DDP5.1.mkv', 'Dune.2021.1080p.DDP5.1.mkv'],
  ['请求添加的记号', 'Dune.2021.2160p.[auto-m438631-r3].mkv', 'Dune.2021.1080p.mkv'], ['片名是数字', '1917.2019.2160p.mkv', '1917.2019.1080p.mkv']]) ok(C2.cleanNames(a, b).ok, '同一部·' + n, [C2.cleanName(a), C2.cleanName(b)]);
ok(/片长差 35 分钟/.test((await sfOf('Dune.2021.2160p.mkv', 'Dune.2021.1080p.mkv', 1, 9300, 7200)).why), '片名年份都一样、片长差 35 分钟：不删');
ok((await sfOf('Dune.2021.2160p.mkv', 'Dune.2021.1080p.mkv', 1, 9300, 9320)).proof === 'name', '片长差一点点：片名年份对得上就行');
ok((await sfOf('Bac.Nord.2020.2160p.mkv', 'The.Stronghold.2020.2160p.HDR.mkv', 7, 6300, 6302)).proof === 'runtime' && /年份不一样/.test((await sfOf('Bac.Nord.2020.mkv', 'The.Stronghold.2021.mkv', 7, 6300, 6300)).why), '片名不同：编号、年份、片长三样都一样才删');
ok((await sfOf('Some.Film.2020.2160p.mkv', 'Another.Name.2020.2160p.mkv', 0, 0, 0, true)).proof === 'size', '一个字节不差：就是同一个文件');

// ── v25.32 对抗：其实不缺集的季
const SP = {
  abs: season('/ram2/AbsOk.S02.[全4集]', [13, 14, 15, 16]),                                         // 绝对集数：13–16 就是 4 集
  spec: season('/ram2/Spec.S01.[全5集]', E), half1: season('/ram2/Half.S01.[全8集].x.[auto-tv70s1-r1]', [1, 2, 3, 4]), half2: season('/ram2/Half.S01.[全8集].y.[auto-tv70s1-r2]', [5, 6, 7, 8]),
  up: season('/ram2/Updown.S04.上.[全16集]', [1, 2, 3, 4]), res: season('/ram2/Reso.S01.Full.720p', E), again: season('/ram2/Again.S01.[全5集]', E),
  iso: season('/ram2/Iso.S01.[全5集]', E), clip: season('/ram2/Clip.S01.[全5集]', E), multi3: '/ram2/Triple.S01.[全6集]', real: season('/ram2/Real.S01.[全8集].[auto-tv71s1-r1]', E)
};
put(`${SP.spec}/Show.S00E01.mkv`, GB); put(`${SP.again}/Alt.S01E03.v2.mkv`, 2 * GB); put(`${SP.iso}/Show.S01E05.iso`, 4 * GB); put(`${SP.clip}/Trailer.Park.S01E05.mkv`, 2 * GB);
put(`${SP.multi3}/T.S01E01E02E03.mkv`, 6 * GB); put(`${SP.multi3}/T.S01E04&E05&E06.mkv`, 6 * GB); put(`${SP.real}/Show.S01E01.zh.srt`, 1000);
await tvList();
r = await clean({ seasons: Object.values(SP).slice(0, 8) });
for (const [k, re] of Object.entries({ abs: /其实是齐的/, spec: /算上特别篇/, half1: /合起来是齐的/, half2: /合起来是齐的/, up: /上半季/, res: /不像真的/, again: /重复的集号/, iso: /不认的大文件/ })) ok(re.test(why(r, SP[k])) && known(SP[k]), '对抗·季·' + k, why(r, SP[k]) || r.body);
r = await clean({ seasons: [SP.clip, SP.multi3, SP.real] });
ok(/像花絮/.test(why(r, SP.clip)) && /其实是齐的/.test(why(r, SP.multi3)), '对抗·季：片名里有 Trailer 的、一个文件三集的', r.body.held);
const rd = r.body.deleted[0] || {};
ok(r.body.deleted.length === 1 && rd.path === SP.real && rd.undo.length === 5 && rd.undo.every(x => x.rev), '真缺集的照删，记下每个文件（带字幕）的 rev', r.body);

// ── v25.32 还原
ok(!known(SP.real), '删掉了');
r = await admin('restore', 'POST', { files: [...rd.undo, { path: '/etc/x', rev: '1' }, { path: `${SP.abs}/Show.S01E13.mkv`, rev: 'x' }, { path: '/ram2/没有过.mkv' }] });
ok(r.status === 200 && r.body.restored.length === 5 && known(SP.real) && r.body.there.length === 1 && r.body.failed.length === 2 && r.body.failed.some(x => /不在片库/.test(x.error)), '还原：整季回来；已经有的不动、片库外面的不碰、没有旧版本的说清楚', r.body);
ok((await tvList()).some(s => s.path === SP.real), '还原完剧集表里又有了');
r = await admin('restore', 'POST', { files: [{ path: M.hd.path_display }] });
ok(r.body.restored.length === 1 && has(M.hd.path_display), '老记录没有 rev：问最近一版再还原', r.body);

// ── v25.33（独立审查挑出来的 21 条，编号照那份清单）
const mv = async (keep, drops, o = {}) => clean({ movies: [{ keep: keep.path_display, drop: drops.map(d => d.path_display) }], ...o });
// 4：留下的那份现场再看一眼。清单里还有、Dropbox 里已经没有 / 变小了 → 不删
D.files.delete(F.k4.path_lower);
r = await mv(F.k4, [F.d4]);
ok(r.body.deleted.length === 0 && has(F.d4.path_display) && /没有了/.test(why(r, F.d4.path_display)) && !r.body.held[0].final, '4：留下的那份其实已经没有了：不删，下一轮再看', r.body);
D.files.set(F.k4b.path_lower, { ...F.k4b, size: 1 * GB });
r = await mv(F.k4b, [F.d4b]);
ok(r.body.deleted.length === 0 && has(F.d4b.path_display) && /大小/.test(why(r, F.d4b.path_display)), '4：留下的那份大小变了：不删', r.body);
// 8：有一份这会儿量不出 / 读不出来
D.readFail.add(F.k8.path_lower);
r = await mv(F.k8, [F.d8]);
ok(r.body.deleted.length === 0 && /量不出片长/.test(why(r, F.d8.path_display)) && !r.body.held[0].final && !r.body.held[0].month, '8：有一份这会儿量不出片长：不删，不当成定了', r.body);
D.readFail.clear(); run(F.k8, 0);
r = await mv(F.k8, [F.d8]);
ok(r.body.deleted.length === 0 && /读不出片长/.test(why(r, F.d8.path_display)), '8：读不出片长、内容又不一样：不删', r.body);
F.d8.content_hash = F.k8.content_hash; F.d8.size = F.k8.size = 5 * GB;
ok(/读不出片长/.test((await sfOf('Pinocchio.2022.DSNP.2160p.mkv', 'Pinocchio.2022.NF.1080p.mkv', 1, 0, 6000)).why), '8：Pinocchio 2022 两部不同的，有一份读不出片长：不删');
// 13：头一次没给准话（5xx、断线），再问说没有 = 就是我们删的
D.delMode.set(F.d13.path_lower, 'gone503'); D.delMode.set(F.d13b.path_lower, 'drop');
r = await mv(F.k13, [F.d13, F.d13b]);
ok(r.body.deleted.length === 2 && r.body.gone.length === 0 && r.body.deleted.every(x => x.undo.length === 1 && x.undo[0].rev), '13：没给准话、其实删成了：算删了，还原清单在', r.body);
// 1：一次最多 4 对一起量；量过的记着；到点就停，剩下的说「下一轮」
const pairs = many.map(([k, d]) => ({ keep: k.path_display, drop: [d.path_display] }));
D.lag = 30; D.peak = 0; D.reads = 0;
r = await clean({ dry: true, undo: 1, movies: pairs });
ok(r.body.would.length === 10 && D.peak > 1 && D.peak <= 8 && r.body.would.every(x => x.undo && x.undo[0].rev), '1：最多 4 对（8 份）一起量；核对那一遍就把还原清单带回来', [r.body.would.length, D.peak]);
const reads = D.reads;
r = await clean({ dry: true, movies: pairs });
ok(reads >= 20 && D.reads === reads && r.body.would.length === 10 && !r.body.would[0].undo, '1：量过的（路径 + 大小 + rev 没变）不再量', [reads, D.reads]);
D.lag = 0;
r = await clean({ deadlineMs: 0, movies: pairs });
ok(r.body.deleted.length === 0 && r.body.held.length === 10 && r.body.held.every(x => x.later && /下一轮/.test(x.why)), '1：到点了：剩下的下一轮，一个不删', r.body);
// 15：/auto 里的（请求添加传进来的）也认得；3 天内刚传进来的先不动
r = await mv(AU[0], [AU[1], AU[2]]);
ok(r.body.deleted.length === 1 && r.body.deleted[0].path === AU[1].path_display && /3 天内/.test(why(r, AU[2].path_display)) && has(AU[2].path_display), '15：/auto 里的多余那份也删；昨天才传进来的不动', r.body);
// 5：语言 / 版本。留下的那份没有的，不删
for (const [n, a, b] of [['黑白', 'Mad.Max.Fury.Road.2015.2160p.mkv', 'Mad.Max.Fury.Road.2015.Black.and.Chrome.1080p.mkv'], ['Noir', 'Logan.2017.2160p.mkv', 'Logan.2017.Noir.1080p.mkv'], ['Minus Color', 'Godzilla.Minus.One.2023.2160p.mkv', 'Godzilla.Minus.One.2023.Minus.Color.1080p.mkv'],
  ['国英双语', 'Coco.2017.2160p.mkv', 'Coco.2017.1080p.BluRay.国英双语.mkv'], ['国语', '千与千寻.Spirited.Away.2001.2160p.mkv', '千与千寻.Spirited.Away.2001.国语.1080p.mkv'], ['Mandarin Dubbed', 'Amelie.2001.2160p.mkv', 'Amelie.2001.Mandarin.Dubbed.1080p.mkv'],
  ['国粤双语', '无间道.2002.2160p.mkv', '无间道.2002.国粤双语.1080p.mkv'], ['国语配音', '寻梦环游记.2017.2160p.mkv', '寻梦环游记.2017.1080p.国语配音.mkv'], ['台配', '寻梦环游记.2017.2160p.mkv', '寻梦环游记.2017.1080p.台配.mkv'],
  ['DUAL', 'Coco.2017.2160p.mkv', 'Coco.2017.1080p.DUAL.mkv'], ['MULTI', 'Coco.2017.2160p.mkv', 'Coco.2017.MULTI.1080p.mkv'], ['Cantonese', 'Infernal.Affairs.2002.2160p.mkv', 'Infernal.Affairs.2002.Cantonese.1080p.mkv']]) {
  const w = await sfOf(a, b, 1); ok(!w.proof && /语言|版本/.test(w.why || ''), '5：' + n, w);
}
// 名字里带这些词、其实没事的，不能误伤
for (const [n, a, b] of [['The International', 'The.International.2009.2160p.mkv', 'The.International.2009.1080p.mkv'], ['Rogue One', 'Rogue.One.2016.2160p.mkv', 'Rogue.One.2016.1080p.mkv'], ['DVD9', 'Heat.1995.2160p.mkv', 'Heat.1995.DVD9.mkv'],
  ['中英字幕', 'Coco.2017.2160p.mkv', 'Coco.2017.1080p.中英双语字幕.mkv'], ['两份都是国英双语', 'Coco.2017.2160p.国英双语.mkv', 'Coco.2017.1080p.国英双语.mkv']]) { const w = await sfOf(a, b, 0); ok(w.proof === 'name', '5：不误伤 ' + n, w); }
// 7：名字写法不同，各按自己的名字问出来是同一部、片长也差不到 10 秒 / 0.2%
const seven = [['Dune.Part.Two.2024.2160p.UHD.BluRay.REMUX.mkv', '沙丘2.2024.1080p.mkv'], ['Guardians.of.the.Galaxy.Vol.3.2023.2160p.mkv', '银河护卫队3.2023.1080p.mkv'], ['疾速追杀4.John.Wick.Chapter.4.2023.2160p.mkv', '疾速追杀4.2023.1080p.mkv'],
  ['Kill.Bill.Vol.1.2003.2160p.mkv', '杀死比尔.2003.1080p.mkv'], ['Rogue.One.2016.2160p.mkv', '侠盗一号.2016.1080p.mkv'], ['Oppenheimer.2023.2160p.mkv', '奥本海默.2023.1080p.mkv', 10820, 10831], ['Interstellar.2160p.BluRay.REMUX.mkv', 'Interstellar.1080p.BluRay.mkv'], ['The.International.2009.2160p.mkv', '跨国银行.2009.1080p.mkv']];
for (const [a, b, x, y] of seven) { const w = await sfOf(a, b, 9, x, y); ok(['runtime', 'name'].includes(w.proof), '7：该删 ' + a, w); }
ok(/片长也差/.test((await sfOf('Dune.Part.Two.2024.2160p.mkv', '沙丘2.2024.1080p.mkv', 9, 9960, 9990)).why), '7：片长差 30 秒：不删');
{ const w = await sfOf('Dune.Part.Two.2024.2160p.mkv', '沙丘2.2024.1080p.mkv', [9, 8]); ok(!w.proof && w.month && !w.final, '7：编号不一样：不删，一个月后再看', w); }
{ const w = await sfOf('Dune.Part.Two.2024.2160p.mkv', '沙丘1.2024.1080p.mkv', 9); ok(!w.proof && w.final, '7：两边写着不同的第几部：定了，不删', w); }
// 21：TMDB 别名表没问成 = 这会儿不知道，不当成「认不出」
H.tmdb.movies.push({ id: 146, title: '卧虎藏龙', query: 'Crouching Tiger Hidden Dragon', en: 'Crouching Tiger, Hidden Dragon', original: '臥虎藏龍', q: ['Wo hu cang long'], aliases: ['Wo hu cang long'], date: '2000-07-06' });
H.tmdb.fail = p => /movie\/\d+$/.test(p);
{ const w = await sfOf('Crouching.Tiger.Hidden.Dragon.2000.2160p.mkv', 'Wo.hu.cang.long.2000.1080p.mkv', C2.cleanAsker(H.env)); ok(!w.proof && /问不到 TMDB/.test(w.why) && !w.final && !w.month, '21：别名表没问成：这会儿不知道，不算定了', w); }
H.tmdb.fail = null;

// 季
const T3 = n => `[auto-tv${n}s1-r1]`;
for (const id of [901, 902, 903, 904, 905, 906, 907, 908]) H.tmdb.shows.push({ id, name: 'V' + id, original: 'V' + id, first: '2020-01-01', seasons: [{ n: 1, air: id === 902 ? iso(Date.now() - 5 * DAY).slice(0, 10) : id === 903 ? iso(Date.now() + 9 * DAY).slice(0, 10) : '2020-01-01', count: 8, eps: Array.from({ length: 8 }, () => ({ zh: 'x', en: 'x' })) }] });
const Z = {
  sk: season(`/ram2/Side.S01.2160p.[Full-4].${T3(901)}`, E, 5), sd: season(`/ram2/Side.S01.1080p.[Full-4].${T3(901)}`, E),
  up: season(`/ram2/庆余年.第一季.[更新至08集].[共36集].${T3(904)}`, E), new: season(`/ram2/New.S01.[全8集].${T3(902)}`, E), air: season(`/ram2/Air.S01.[全8集].${T3(903)}`, E), notag: season('/ram2/Notag.S01.[全8集]', E),
  spec: season(`/ram2/Sp.S01.[全8集].${T3(905)}`, E), vol: season(`/ram2/怪奇物语.Stranger.Things.S01.[全9集].2160p.Vol.1`, E), shang: season('/ram2/怪奇物语.Stranger.Things.S01.[全9集].2160p.上', E), p1: season('/ram2/怪奇物语.Stranger.Things.S01.[全9集].2160p.Part1', E), half: season('/ram2/怪奇物语.Stranger.Things.S01.[全9集].2160p.上半季', E),
  rep: season(`/ram2/权力的游戏.S01.[全6集].${T3(906)}`, [1, 2, 3, 5]), fk: season(`/ram2/Fk.S01.2160p.[Full-8].${T3(907)}`, [1, 2, 3, 4, 5, 6, 7, 8], 5), fd: season(`/ram2/Fk.S01.1080p.[Full-8].${T3(907)}`, [1, 2, 3])
};
put(`${Z.sd}/Specials/Show.S00E01.mkv`, 1 * GB); put(`${Z.sd}/Show.S01E01.chs.srt`, 9000); put(`${Z.sd}/Disc.iso`, 3 * GB);
put(`${Z.spec}/Specials/Show.S00E01.mkv`, 1 * GB); put(`${Z.rep}/Show.S01E03.REPACK.mkv`, 2 * GB); put(`${Z.fd}/Show.S01E03.REPACK.mkv`, 2 * GB);
await tvList();
r = await clean({ dups: [{ keep: Z.sk, drop: [Z.sd] }] });
ok(r.body.deleted.length === 0 && known(Z.sd) && /特别篇/.test(why(r, Z.sd)) && /外挂字幕/.test(why(r, Z.sd)) && /不认的大文件/.test(why(r, Z.sd)), '3：要删的那份里有留下的没有的（特别篇、外挂字幕、大文件）：不删', why(r, Z.sd));
put(`${Z.sk}/Specials/Show.S00E01.mkv`, 1 * GB); put(`${Z.sk}/Show.S01E01.chs.srt`, 9000); D.files.delete(`${Z.sd}/Disc.iso`.toLowerCase());
r = await clean({ dups: [{ keep: Z.sk, drop: [Z.sd] }], dry: true, undo: 1 });
ok(r.body.would.length === 1 && r.body.would[0].files === 6 && r.body.would[0].undo.length === 6 && /mkv$/.test(r.body.would[0].undo[0].path) && /srt$/.test(r.body.would[0].undo[5].path), '3 / 11：留下的都有了：能删；文件数、还原清单算上特别篇和字幕，视频排前面', r.body);
put(`${Z.sd}/Show.S01E02.chs.srt`, 9000, 1); put(`${Z.sk}/Show.S01E02.chs.srt`, 9000);
ok(/3 天内/.test(why(await clean({ dups: [{ keep: Z.sk, drop: [Z.sd] }] }), Z.sd)) && known(Z.sd), '3：昨天刚放进来一个字幕：算有新东西，不删');
r = await clean({ seasons: [Z.up, Z.new, Z.air, Z.notag, Z.spec, Z.vol, Z.shang, Z.p1, Z.half] });
for (const [k, re, n] of [['up', /还在更新/, '12：目录名写着更新至'], ['new', /不到 14 天/, '12：最后一集播了 5 天'], ['air', /还没播完/, '12：还没播完'], ['notag', /问不到这一季/, '12：问不到播出日期'], ['spec', /特别篇/, '3：缺集的季里有特别篇'],
  ['vol', /上半季/, '18：Vol.1'], ['shang', /上半季/, '18：上'], ['p1', /上半季/, '18：Part1'], ['half', /上半季/, '18：上半季']]) ok(re.test(why(r, Z[k])) && known(Z[k]), n + '：不删', why(r, Z[k]) || r.body);
r = await clean({ seasons: [Z.rep, Z.fd] });
ok(/重复的集号/.test(why(r, Z.fd)) === false && r.body.deleted.some(x => x.path === Z.fd && x.full === Z.fk) && known(Z.fk), '6：另有一份齐的：缺集又有重复集号的那份能删', r.body);
went = await movesNow();
ok([1, 2, 3].every(i => went.get(`${Z.fd}/Show.S01E0${i}.mkv`) === `${Z.fk}/Show.S01E0${i}.mkv`) && went.get(`${Z.fd}/Show.S01E03.REPACK.mkv`) === `${Z.fk}/Show.S01E03.mkv`, 'v25.45：缺集的那份删了、另有一份齐的：有的那几集接过去', [...went].slice(-5));
{ const h = r.body.deleted.find(x => x.path === Z.rep) || r.body.held.find(x => x.path === Z.rep) || {}; ok(h.have === 4 && h.want === 6, '6：全 6 集里有 1、2、3、5，重复一个：缺两集，重复的那个补不满，照缺集算', h); }
// 10：同时还原太多个 → 一个一个来
r = await clean({ dups: [{ keep: Z.fk, drop: [] }], movies: many.slice(0, 5).map(([k, d]) => ({ keep: k.path_display, drop: [d.path_display] })) });
const un = r.body.deleted.flatMap(x => x.undo);
D.restoreBusy = 1;
r = await admin('restore', 'POST', { files: un });
ok(un.length === 5 && r.body.restored.length === 5 && !r.body.failed.length, '10：同时写得太多：改成一个一个来，都还原了', r.body);
D.restoreBusy = 0;

// ── 第二轮独立审查（v25.33 上线前）：下面这些改之前都会删错
// 名字：该拦的
for (const [n, a, b, re] of [
  ['国语粘着字幕词', '寻梦环游记.2017.2160p.WEB-DL.mkv', '寻梦环游记.2017.1080p.国语中英双字.mkv', /语言/], ['国配粘着字幕词', '寻梦环游记.2017.2160p.WEB-DL.mkv', '寻梦环游记.2017.1080p.国配简繁字幕.mkv', /语言/],
  ['留的是国语配音', '疯狂动物城.2016.2160p.国语配音.mkv', '疯狂动物城.2016.1080p.mkv', /可能是原声/], ['留的是台配国语', '超人总动员.2004.2160p.台配国语.mkv', '超人总动员.2004.1080p.mkv', /可能是原声/],
  ['留的是印地语配音', 'Baby.Film.2017.2160p.Hindi.Dubbed.mkv', 'Baby.Film.2017.1080p.mkv', /可能是原声/], ['两种外语不当一种', 'Anna.Film.2017.2160p.French.mkv', 'Anna.Film.2017.1080p.English.mkv', /语言/],
  ['导演版', '银翼杀手.1982.2160p.mkv', '银翼杀手.1982.1080p.导演版.mkv', /版本/], ['黑白', '寄生虫.2019.2160p.mkv', '寄生虫.2019.1080p.黑白.mkv', /版本/], ['Justice is Gray', 'Zack.Film.2021.2160p.mkv', 'Zack.Film.2021.Justice.is.Gray.1080p.mkv', /版本/],
  ['未分级', 'Hostel.2005.2160p.mkv', 'Hostel.2005.1080p.未分级.mkv', /版本/], ['没见过的 Cut', 'Midsommar.2019.2160p.mkv', 'Midsommar.2019.Festival.Midnight.Cut.1080p.mkv', /版本/], ['1of2 / 2of2', 'Half.Film.1995.1080p.1of2.mkv', 'Half.Film.1995.720p.2of2.mkv', /分卷/],
  ['枪版', 'New.Film.2026.2160p.HDCAM.x265.mkv', 'New.Film.2026.1080p.WEB-DL.mkv', /枪版/], ['抢先版', 'New.Film.2026.2160p.抢先版.mkv', 'New.Film.2026.1080p.WEB-DL.mkv', /枪版/], ['TC', 'New.Film.2026.2160p.TC.国语.mkv', 'New.Film.2026.1080p.WEB-DL.国语.mkv', /枪版/],
  ['AI 放大', 'Old.Film.1990.2160p.AI.Upscale.mkv', 'Old.Film.1990.1080p.BluRay.mkv', /枪版/]
]) { const w = await sfOf(a, b, 1); ok(!w.proof && re.test(w.why || ''), '名字·' + n + '：不删', w); }
// 名字：不能误伤的
for (const [n, a, b] of [['内封中英双语（字幕）', 'Coco.2017.2160p.mkv', 'Coco.2017.1080p.内封中英双语.mkv'], ['Eng.Subs', 'Coco.2017.2160p.Eng.Subs.mkv', 'Coco.2017.1080p.mkv'], ['两份都是国语中字', 'Coco.2017.2160p.国语中字.mkv', 'Coco.2017.1080p.国语中字.mkv'],
  ['加长版就是 Extended', '异形2.1986.2160p.Extended.Cut.mkv', '异形2.1986.1080p.加长版.mkv'], ['JPN 是盘的区', 'Coco.2017.2160p.JPN.UHD.Blu-ray.mkv', 'Coco.2017.1080p.mkv'], ['DTS、片名叫 Cam', 'Cam.2018.2160p.WEB-DL.mkv', 'Cam.2018.1080p.DTS.mkv']]) {
  const w = await sfOf(a, b, 0); ok(w.proof === 'name', '名字·不误伤 ' + n, w);
}

const pd = n => String(n).padStart(2, '0'), day = n => iso(Date.now() - n * DAY).slice(0, 10), upto = (a, b) => Array.from({ length: b - a + 1 }, (_, i) => a + i);
const au = (e, ...l) => D.au.set(e.path_lower, l);
au(W.en[0], 'eng'); au(W.en[1], 'eng', 'chi'); au(W.yue[0], 'chi'); au(W.yue[1], 'yue'); au(W.one[0], ''); au(W.one[1], 'eng', 'chi'); au(W.same[0], 'eng', 'zho'); au(W.same[1], 'eng', 'spa');
D.seg.set(W.half[0].path_lower, 60 * GB);                                            // 开头写着整个文件 60 GB，实际只有 20 GB
H.tmdb.movies.push(...['GITS', 'LOTR', 'Feature', 'Alpha Story', 'Beta Story'].map((x, i) => ({ id: 601 + i, title: x, query: x, date: '2001-01-01' })), { id: 606, title: '丙片', query: 'Gamma', q: ['丙片'], date: '2001-01-01' });
const pair = ([k, d]) => ({ keep: k.path_display, drop: [d.path_display] });
r = await clean({ movies: Object.values(W).map(pair) });
for (const [k, re, n] of [['dub', /语言/, '「国语配音版」只写在文件夹上'], ['dc', /版本/, "「Director's Cut」只写在文件夹上"], ['cd', /分卷/, 'CD1 / CD2 只写在文件夹上'], ['own', /正版/, '正版授权写在文件夹上'], ['raw', /没写分辨率/, '要删的没写分辨率、又大得多'],
  ['en', /音轨（中文）/, 'mkv 里写着：要删的有中文音轨、留下的只有英语'], ['yue', /音轨（粤语）/, 'mkv 里写着：要删的是粤语、留下的是国语'], ['one', /音轨/, '留下的只有一条没写语言的，要删的有英语和国语'], ['half', /读不出片长/, '留下的那份没传完（开头写着的比文件还长）'],
  ['year', /1995.*2017/, '文件名都没写年份，文件夹写的是 1995 和 2017 两部'], ['nth', /第 1 部/, '第几部只写在文件夹上'], ['feat', /认不出/, '两个文件夹里都叫 Feature，文件夹的名字是两部片']]) ok(has(W[k][1].path_display) && re.test(why(r, W[k][1].path_display)), n + '：不删', why(r, W[k][1].path_display) || r.body);
ok(r.body.deleted.length === 2 && !has(W.same[1].path_display) && !has(W.two[1].path_display), '留下的英语、国语都有：照删；文件名没写年份、文件夹一个中文名一个英文名的是同一部：照删', r.body.deleted.map(x => x.path));
r = await clean({ movies: [pair(X2), pair([X2[1], X2[0]])] });
ok(r.body.deleted.length === 0 && X2.every(x => has(x.path_display)), '互相矛盾的两对（你留我删、我留你删）：两份都在', r.body);
r = await clean({ movies: [pair([L3[1], L3[2]]), pair([L3[0], L3[1]])] });
ok(has(L3[0].path_display) && has(L3[1].path_display) && !has(L3[2].path_display), '一条链（乙留丙删、甲留乙删）：乙这一轮先不动', r.body);
// 核对完到动手之间
D.on.del = p => { if (p === R3[0][1].path_lower) { D.on.del = null; put(R3[0][1].path_display, 40 * GB, 0); } };
r = await clean({ movies: [pair(R3[0])] }); D.on.del = null;
ok(has(R3[0][1].path_display) && r.body.deleted.length === 0 && r.body.held[0].later, '看过以后换成了新的一版：不删那一版，下一轮再看', r.body);
D.on.link = async p => { if (p === R3[1][1].path_lower) { D.on.link = null; await admin('lock', 'POST', { by: 'test' }); } };
r = await clean({ movies: [pair(R3[1])] }); D.on.link = null;
ok(has(R3[1][1].path_display) && r.body.deleted.length === 0 && /锁/.test(why(r, R3[1][1].path_display)), '核对的时候锁了片库：不删', r.body);
await admin('unlock', 'POST', {});
{ const g = H.env.FILE_CACHE.get; H.env.FILE_CACHE.get = async function (k) { if (/^lib-lock\/state/.test(k)) throw new Error('R2 internal error'); return g.call(this, k); };
  r = await clean({ movies: [pair(R3[2])] }); H.env.FILE_CACHE.get = g;
  ok(r.status === 423 && has(R3[2][1].path_display), '读不出锁没锁：当锁着', r); }

// 季：其实不缺、还在播、还在传的
const files = (dir, names, gb = 2, age = 30) => { for (const n of names) put(`${dir}/${n}`, gb * GB, age); return dir; };
const eps = (a, b, f = i => `S01E${pd(i)}.mkv`) => upto(a, b).map(f);
let sid = 920;
const tv = (name, original, seasons, first) => H.tmdb.shows.push({ id: sid++, name, original, first: first || seasons[0][1], seasons: seasons.map(([n, air, count]) => ({ n, air, count, eps: Array.from({ length: count }, () => ({ zh: 'x', en: 'x' })) })) });
const N2 = {};
tv('欢乐测试', 'Ode Test', [[1, '2016-04-18', 42], [5, day(3), 34]]); files('/ram2/欢乐测试.Ode.Test.S01.2016.[全42集]', eps(1, 42));
N2.sequel = [files('/ram2/欢乐测试5.Ode.Test.2026.[全34集].2160p', eps(1, 20, i => `E${pd(i)}.mkv`)), /合起来是齐的|不到 14 天/, '续季没写季号，第 1 季全份在库：那不是同一季'];
tv('翻拍新版', 'Condor Remake', [[1, '2017-01-09', 52]]); N2.remake = [files('/ram2/翻拍新版.Condor.Remake.2026.[全36集]', eps(1, 20, i => `E${pd(i)}.mkv`)), /重拍/, '重拍的，TMDB 上只有老的那部'];
tv('同名老剧', 'Same Old', [[1, '2003-03-01', 42]]); N2.old = [files('/ram2/同名老剧.[全30集]', eps(1, 12, i => `第${pd(i)}集.mkv`)), /没写年份/, '没写年份、集数又对不上：可能认成了同名的老剧'];
tv('季中停播', 'Mid Break', [[1, day(20), 8]], '2025-10-01'); N2.mid = [files('/ram2/Mid.Break.S01.[全22集]', eps(1, 7)), /可能还没播完/, 'TMDB 只列了播过的几集'];
tv('整套合集', 'Box Set', [[1, '2015-01-01', 10], [2, '2016-01-01', 10]]); for (const n of [1, 2]) N2['box' + n] = [files(`/ram2/Box.Set.S01-S02.[全20集]/Season ${n}`, eps(1, 10, i => `Box.Set.S0${n}E${pd(i)}.mkv`)), /按 TMDB 已经齐了/, '合集里的一季（TMDB 详情那次没问成）'];
for (const [k, name, en, f, re] of [['p1', '两集甲', 'Pair Bare', i => `${pd(i * 2 - 1)}-${pd(i * 2)}.mkv`], ['p2', '两集乙', 'Pair Cross', i => `Pair.Cross.1x${pd(i * 2 - 1)}-${pd(i * 2)}.mkv`], ['p3', '两集丙', 'Pair Plus', i => `Pair.Plus.S01E${pd(i * 2 - 1)}+${pd(i * 2)}.mkv`],
  ['p4', '两集丁', 'Pair Glue', i => `Pair.Glue.S01E${pd(i * 2 - 1)}${pd(i * 2)}.mkv`, /认不出是第几集/], ['p5', '两集戊', 'Pair First', i => `Pair.First.S01E${pd(i * 2 - 1)}.mkv`, /隔一集/]]) { tv(name, en, [[1, '2015-01-01', 20]]); N2[k] = [files(`/ram2/${en.replace(' ', '.')}.S01.[全20集]`, upto(1, 10).map(f)), re || /其实是齐的/, `一个文件两集：${f(1)}`]; }
tv('两半', 'Two Halves', [[1, '2015-01-01', 20]]); N2.half = [files('/ram2/Two.Halves.S01.[全20集].1080p', eps(1, 10)), /可能还在传/, '后一半今天正往另一个目录里传']; files('/ram2/Two.Halves.S01.[全20集].2160p', eps(11, 13), 2, 0);
tv('小文件全份', 'Tiny Junk', [[1, '2015-01-01', 20]]); N2.junk = [files('/ram2/Tiny.Junk.S01.[全20集].1080p', eps(1, 18)), /合起来是齐的/, '「全的那份」每集只有 5 MB']; files('/ram2/Tiny.Junk.S01.[全20集].2160p', eps(1, 20), 0.005);
tv('六份', 'Six Parts', [[1, '2015-01-01', 12]]); for (const [i, g] of ['NTb', 'FLUX', 'CMCT', 'HHWEB', 'DDHD', 'SMURF'].entries()) { const d = files(`/ram2/Six.Parts.S01.[全12集].1080p-${g}`, eps(2 * i + 1, 2 * i + 2)); if (!i) N2.six = [d, /数不过来/, '一季拆成六个目录']; }
tv('错放', 'Wrong Folder', [[1, '2015-01-01', 8], [2, '2016-01-01', 10]]); N2.wrong = [files('/ram2/Wrong.Folder.S02.[全10集]', eps(1, 8)), /文件里写的是第 1 季/, '目录名写第 2 季、里面是第 1 季'];
tv('上层更新', 'Still Going', [[1, '2015-01-01', 12]]); N2.going = [files('/ram2/Still.Going.S01.更新至09集.[全12集]/Season 1', eps(1, 9)), /还在更新/, '「更新至」写在上一层'];
tv('上层授权', 'Placed Hand', [[1, '2015-01-01', 12]]); N2.hand = [files('/ram2/Placed.Hand.S01.[全12集].YUJIELAB.正版授权/Season 1', eps(1, 9)), /正版/, '「正版授权」写在上一层'];
tv('某剧', 'Extra Show', [[1, '2015-01-01', 12]]); N2.extra = [files('/ram2/某剧.Extra.Show.2015.番外篇.[全5集]', eps(1, 3, i => `E${pd(i)}.mkv`)), /番外/, '番外篇单独一个目录，还在一周一集'];
tv('两种语言', 'Two Tongues', [[1, '2015-01-01', 20]]); files('/ram2/Two.Tongues.S01.[全20集].国语.2160p', eps(1, 20), 5); N2.other = [files('/ram2/Two.Tongues.S01.[全20集].粤语.1080p', eps(1, 15)), /另有一份全的.*粤语/, '全的那份是国语、缺的这份是粤语'];
tv('只看音轨', 'Header Tongue', [[1, '2015-01-01', 20]]); files('/ram2/Header.Tongue.S01.[全20集].2160p', eps(1, 20), 5); N2.track = [files('/ram2/Header.Tongue.S01.[全20集].1080p', eps(1, 15)), /另有一份全的.*音轨（粤语）/, '全的那份是国语、缺的这份是粤语（只写在 mkv 里）'];
for (const e of D.files.values()) if (/header\.tongue/.test(e.path_lower)) au(e, /2160p\//.test(e.path_lower) ? 'chi' : 'yue');
tv('主剧', 'Main Show', [[1, '2015-01-01', 10]]); const MAIN = files('/ram2/Main.Show.S01.2015.[全10集].1080p', eps(1, 8)); files('/ram2/Main.Show.S01.2015.番外.[全10集].1080p', eps(1, 10));
tv('武林外传', 'Swordsman', [[1, '2006-01-02', 80]]); const WLWZ = files('/ram2/武林外传.2006.[全80集]', eps(1, 30, i => `E${pd(i)}.mkv`));
tv('正在补', 'Being Filled', [[1, '2015-01-01', 6]]); const FILL = files('/ram2/Being.Filled.S01.[全6集]', eps(1, 4));
const SHORT = [['真缺', 'Really Short', '', 20], ['真缺带年份', 'Short Year', '.2015', 18]].map(([z, e, y, n]) => (tv(z, e, [[1, '2015-01-01', n]]), files(`/ram2/${z}.${e.replace(' ', '.')}${y}.S01.[全20集]`, eps(1, 12))));
H.tmdb.fail = p => /^\/tv\/\d+$/.test(p); await tvList(); H.tmdb.fail = null;       // 列剧集表那次 TMDB 详情没问成：total 都是 0
const nl = Object.values(N2);
for (let i = 0; i < nl.length; i += 10) {
  r = await clean({ seasons: nl.slice(i, i + 10).map(x => x[0]) });
  for (const [d, re, n] of nl.slice(i, i + 10)) ok(known(d) && re.test(why(r, d)), '季·' + n + '：不删', why(r, d) || r.body.deleted.filter(x => x.path === d));
}
D.on.list = p => { if (p === SHORT[0].toLowerCase()) { D.on.list = null; files(FILL, eps(5, 6), 2, 0); } };      // 核对后面那条的时候，前面那条补齐了
r = await clean({ seasons: [FILL, ...SHORT] }); D.on.list = null;
ok(known(FILL) && /又变了/.test(why(r, FILL)), '季·刚核对完就补齐了：不删', r.body);
ok(r.body.deleted.length === 2 && SHORT.every(d => !known(d)), '季·真缺集的照删（没写年份、集数对得上；写着年份、集数差两集）', r.body);
r = await clean({ dry: true, seasons: [MAIN, WLWZ] });
ok(r.body.would.length === 2 && r.body.would.every(x => !x.full), '季·正片缺集照删、番外那个目录不当「全的那份」；片名自己带「外传」的不算番外', r.body);

// 同一季两份：其实不是同一版
const U = {};
const two = (k, re, note, zh, en, seasons, a, af, b, bf, ga = 5, gb = 2) => {
  tv(zh, en, seasons || [[1, '2015-01-01', 10]]);
  const h = x => `/ram2/${zh}${/^\d/.test(x) ? '' : '.' + en.replace(' ', '.')}${x}`;
  U[k] = [files(h(a), af, ga), files(h(b), bf, gb), re, note];
};
two('cut', /集数不一样/, '网络版 12 集、电视台版 10 集', '两种剪法', 'Two Cuts', null, '.S01.[全12集].2160p', eps(1, 12), '.S01.[全10集].1080p', eps(1, 10));
two('bit', /也不齐/, '-10bit 不是第 10 集：留的其实只有 9 集', '十比特', 'Ten Bit', null, '.S01.[全10集].2160p', eps(1, 9, i => `S01E${pd(i)}-10bit.mkv`), '.S01.[全10集].1080p', eps(1, 10));
two('dub', /可能是原声/, '留的是国语配音', '请回答', 'Reply Test', null, '.S01.[全10集].国语配音.2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10));
two('next', /同一季/, '续季没写季号', '欢乐两部', 'Ode Twice', [[1, '2016-04-18', 10], [5, '2024-01-01', 10]], '.2016.[全10集].2160p', eps(1, 10, i => `E${pd(i)}.mkv`), '5.Ode.Twice.2024.[全10集].1080p', eps(1, 10, i => `E${pd(i)}.mkv`));
two('year', /年份对不上/, '重拍的：只有年份不一样', '射雕测试', 'Condor Test', [[1, '2003-01-01', 10]], '.2017.[全10集].2160p', eps(1, 10, i => `E${pd(i)}.mkv`), '.2003.[全10集].1080p', eps(1, 10, i => `E${pd(i)}.mkv`));
two('file', /粤语/, '粤语只写在文件名里', '文件语言', 'File Lang', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10, i => `S01E${pd(i)}.粤语.mkv`));
two('tiny', /十分之一/, '留的每集都是坏的小文件', '小文件', 'Tiny Files', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10), 0.01, 2);
two('head', /音轨（中文）/, 'mkv 里写着：要删的有中文音轨', '音轨甲', 'Audio One', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10));
two('len', /片长又对不上/, '同名、集数一样、没写年份，片长差 50 秒', '倚天测试', 'Heaven Sword', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10));
two('lost', /又变了/, '刚核对完，留下的那份没了', '留的没了', 'Lost Keep', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10));
two('extra', /番外/, '要删的那份是番外', '主剧两份', 'Extra Twice', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.番外篇.[全10集].1080p', eps(1, 10));
two('same', null, '', '同一部', 'Same One', null, '.S01.[全10集].2160p', eps(1, 10), '.S01.[全10集].1080p', eps(1, 10));
for (const i of upto(1, 10)) { const f = d => `${d}/S01E${pd(i)}.mkv`.toLowerCase(); D.au.set(f(U.head[0]), ['eng']); D.au.set(f(U.head[1]), ['eng', 'chi']); D.run.set(f(U.len[1]), 5950); D.run.set(f(U.same[1]), 5998); }
await tvList();
D.on.list = p => { if (p === U.same[1].toLowerCase()) { D.on.list = null; for (const k of [...D.files.keys()]) if (under(k, U.lost[0])) D.files.delete(k); } };
for (const l of [Object.values(U).slice(0, 6), Object.values(U).slice(6)]) {       // 一次最多删 6 季
  r = await clean({ dups: l.map(([keep, d]) => ({ keep, drop: [d] })) });
  for (const [, d, re, n] of l) if (re) ok(known(d) && re.test(why(r, d)), 'dups·' + n + '：不删', why(r, d) || r.body.deleted.filter(x => x.path === d));
}
D.on.list = null;
ok(r.body.deleted.length === 1 && !known(U.same[1]) && known(U.same[0]), 'dups·真是同一季的两份：照删', r.body.deleted.map(x => x.path));

// 剧集根目录本身不删
r = await clean({ seasons: ['/ram2'] });
ok(r.status === 200 && r.body.deleted.length === 0 && known('/ram2'), '剧集根目录本身：不删', r.body);

// ── 删失败：说出来，文件还在
D.deleteFail.add(M.aLo.path_lower);
r = await clean({ movies: [{ keep: M.aHi.path_display, drop: [M.aLo.path_display] }] });
ok(r.status === 200 && r.body.deleted.length === 0 && r.body.failed.length === 1 && /too_many_write/.test(r.body.failed[0].error) && has(M.aLo.path_display), '删失败：列在 failed，文件还在', r.body);
D.deleteFail.clear();

// ── 片库锁着：一律不删（423）
let st = await admin('lock', 'POST', { by: 'test', note: '整理' });
ok(st.status === 200 && st.body.lock && st.body.lock.on === true, '锁上片库', st.body);
r = await clean({ movies: [{ keep: M.aHi.path_display, drop: [M.aLo.path_display] }] });
ok(r.status === 423 && has(M.aLo.path_display), '片库锁着：423，不删', r);
st = await admin('unlock', 'POST', {});
r = await clean({ movies: [{ keep: M.aHi.path_display, drop: [M.aLo.path_display] }] });
ok(r.status === 200 && r.body.deleted.length === 1 && !has(M.aLo.path_display), '解锁以后照常删', r.body);
// 留下的那份后来又换成更好的一份：最早的路径也指到最新的那份
const top = put('/ram/Arrival.2016.2160p.UHD.BluRay.REMUX.DV.TrueHD.Atmos.mkv', 60 * GB);
await admin('lock', 'POST', { by: 'test' }); await admin('unlock', 'POST', {});
r = await clean({ movies: [{ keep: top.path_display, drop: [M.aHi.path_display] }] });
went = await movesNow();
ok(r.body.deleted.length === 1 && went.get(M.aHi.path_display) === top.path_display && went.get(M.aLo.path_display) === top.path_display, 'v25.45：接连换了两次：最早的那份也接到最新的那份上', [r.body, [...went].slice(-3)]);
const recent = (await admin('state')).body.moves.recent[0] || {};
ok(recent.gone === 1 && recent.from === M.aHi.path_display, 'v25.45：后台的挪动记录里看得出这是删掉的，不是挪的', recent);

// ── 规格排序和 App 一致（appSpecRank）、多集文件认几集（cleanEpSpan）
const C = await H.internals();
const rank = n => C.appSpecRank(n);
ok(rank('X.2160p.DV.mkv') > rank('X.2160p.HDR10.mkv') && rank('X.2160p.HDR10.mkv') > rank('X.2160p.mkv') && rank('X.2160p.mkv') > rank('X.1080p.DV.Atmos.mkv'),
   '分辨率 → 动态范围', [rank('X.2160p.DV.mkv'), rank('X.2160p.HDR10.mkv'), rank('X.2160p.mkv'), rank('X.1080p.DV.Atmos.mkv')]);
ok(rank('X.1080p.TrueHD.Atmos.mkv') > rank('X.1080p.DTS-HD.MA.mkv') && rank('X.1080p.DTS-HD.MA.mkv') > rank('X.1080p.AAC.mkv') && rank('X.1080p.AAC.mkv') > rank('X.1080p.mkv'),
   '音轨：全景声 > 无损 > 有损 > 没写');
ok(rank('X.1080p.BluRay.REMUX.mkv') === rank('X.1080p.BluRay.mkv') + 1, 'REMUX 加 1');
// 杜比视界第二代的写法认得，不会排到普通版后面去（那样会被当成差的那份删掉）；「杜比视界 2声道」不是第二代
ok(['X.2160p.DV2.mkv', 'X.2160p.DoVi2.mkv', 'X.2160p.Dolby.Vision.2.mkv', '某片 2160p 杜比视界2.mkv'].every(n => rank(n) === rank('X.2160p.DV.mkv') && /杜比视界 2/.test(C.appSpecText(n))),
   '杜比视界第二代和杜比视界一样高', ['X.2160p.DV2.mkv', 'X.2160p.DoVi2.mkv', 'X.2160p.Dolby.Vision.2.mkv', '某片 2160p 杜比视界2.mkv'].map(n => [n, rank(n), C.appSpecText(n)]));
ok(['某片 2160p 杜比视界 2声道.mkv', 'X.DoVi.2160p.mkv', 'X.2160p.Dolby.Vision.2.0.mkv'].every(n => !/杜比视界 2/.test(C.appSpecText(n))), '后面的 2 说的是别的，不是第二代');
const span = n => JSON.stringify(C.cleanEpSpan(n));
ok(span('S.S01E01-E03.mkv') === '[1,2,3]' && span('S.S01E04E05.mkv') === '[4,5]' && span('S.E06-07.mkv') === '[6,7]' && span('第8-9集.mkv') === '[8,9]',
   '一个文件几集：S01E01-E03 / S01E04E05 / E06-07 / 第8-9集', [span('S.S01E01-E03.mkv'), span('S.S01E04E05.mkv'), span('S.E06-07.mkv'), span('第8-9集.mkv')]);
for (const [n, w] of [['Show - S01E03 - 24 Hours.mkv', '[3]'], ['Show.S01E05-10bit.1080p.mkv', '[5]'], ['Show.S01E01-4K.HDR.mkv', '[1]'], ['E01 - 10 Years Later.mkv', '[1]'], ['Show.S01E01.-.12.Monkeys.mkv', '[1]'], ['S01E05 - 6 Feet Under.mkv', '[5]'],
  ['[Group] Show - 05-06 [1080p].mkv', '[5,6]'], ['01-02.mkv', '[1,2]'], ['Show.1x05-06.mkv', '[5,6]'], ['Show.S01E01-S01E02.mkv', '[1,2]'], ['Show.S01E01 - 02 - Title.mkv', '[1,2]'], ['Show.S01.E05-E08.mkv', '[5,6,7,8]'], ['第01、02集.mkv', '[1,2]'],
  ['Show.S01E0102.mkv', 'null'], ['12-25.mkv', 'null'], ['Show.S01E08-2160p.mkv', '[8]'], ['Show.S01E11.12.Angry.Men.mkv', '[11]'], ['01-4K.mkv', '[1]']]) ok(span(n) === w, '一个文件几集：' + n, span(n));
ok(span('S.S01E10.mkv') === '[10]' && span('Finale.Uncut.mkv') === 'null' && span('S.S01E01-E99.mkv') === '[1]', '一集；认不出 → null；跨度离谱只算第一集');

console.log(fail ? `✗ 片库自动清理 ${pass} 项通过，${fail} 项失败` : `✓ 片库自动清理 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
