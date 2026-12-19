// v25.18：片库锁定——锁着时片库照锁定那一刻的样子、挪走的片子按 id 照样能播、不删文件；
// 解锁后整库重对、按 id 认出挪动、上新时间不变、在线字幕记录跟过去、挪动表给 App。
// 用一个内存里的 Dropbox 替身（/ram 电影、/ram2 剧集、/auto 待归档）：node tests/lib-lock.mjs
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 700) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };

/* R2 替身：get / head / put / list / delete（够 Worker 用的那几个） */
class MemR2 {
  constructor() { this.m = new Map(); }
  async put(key, value, opts = {}) {
    const body = typeof value === 'string' ? value : Buffer.from(value instanceof ArrayBuffer ? new Uint8Array(value) : value).toString('utf8');
    this.m.set(key, { body, meta: (opts && opts.customMetadata) || {}, http: (opts && opts.httpMetadata) || {}, etag: crypto.randomUUID() });
    return { etag: this.m.get(key).etag };
  }
  async get(key) {
    const e = this.m.get(key);
    if (!e) return null;
    return { body: { cancel: async () => {} }, etag: e.etag, json: async () => JSON.parse(e.body), text: async () => e.body,
      arrayBuffer: async () => new TextEncoder().encode(e.body).buffer, customMetadata: e.meta, httpMetadata: e.http };
  }
  async head(key) { const e = this.m.get(key); return e ? { etag: e.etag, customMetadata: e.meta } : null; }
  async delete(key) { this.m.delete(key); }
  async list({ prefix = '', limit = 1000, cursor } = {}) {
    const keys = [...this.m.keys()].filter(k => k.startsWith(prefix)).sort();
    const start = cursor ? +cursor : 0, page = keys.slice(start, start + limit), more = start + limit < keys.length;
    return { objects: page.map(k => ({ key: k, size: this.m.get(k).body.length })), truncated: more, cursor: more ? String(start + limit) : undefined };
  }
}
const R2 = new MemR2();
Object.assign(H.env, { ROOT_FOLDER: '/ram', TV_FOLDER: '/ram2', FILE_CACHE: R2, OS_ADMIN_TOKEN: 'a'.repeat(32) });

/* 内存里的 Dropbox：files（小写路径 → 条目），log（改动记录，增量游标 = 下标） */
const SAMPLE = '/Movies/still_hevc.mkv';
const SIZE = fs.statSync(path.join(H.SAMPLES, 'still_hevc.mkv')).size;
const D = { files: new Map(), log: [], deletes: 0, clock: Date.parse('2026-06-01T00:00:00Z') };
const iso = t => new Date(t).toISOString().replace(/\.\d{3}Z$/, 'Z');
function put(p, id) {
  D.clock += 60_000;
  const e = { '.tag': 'file', name: p.split('/').pop(), path_display: p, path_lower: p.toLowerCase(), id, size: SIZE,
    content_hash: crypto.createHash('sha256').update(id).digest('hex'), server_modified: iso(D.clock), client_modified: '2009-01-01T00:00:00Z' };
  D.files.set(e.path_lower, e); D.log.push(e);
  return e;
}
function move(from, to) {
  const e = D.files.get(from.toLowerCase());
  D.files.delete(from.toLowerCase());
  D.clock += 60_000;
  // 挪文件时 server_modified 往后推（最坏的情况：Dropbox 把它当成新放进来的）
  const n = { ...e, name: to.split('/').pop(), path_display: to, path_lower: to.toLowerCase(), server_modified: iso(D.clock) };
  D.files.set(n.path_lower, n);
  D.log.push({ '.tag': 'deleted', name: e.name, path_display: e.path_display, path_lower: e.path_lower }, n);
  return n;
}
const under = (p, dir) => { const d = dir.toLowerCase(); return !d || p === d || p.startsWith(d + '/'); };
function listing(dir, recursive) {
  const d = String(dir || '').toLowerCase();
  const files = [...D.files.values()].filter(e => under(e.path_lower, d) && e.path_lower !== d
    && (recursive || !e.path_lower.slice(d.length + 1).includes('/')));
  const folders = new Map();
  for (const e of files) {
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
const known = d => [...D.files.keys()].some(k => under(k, d.toLowerCase()) && k !== d.toLowerCase());
const base = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host !== 'api.dropboxapi.com' || u.pathname === '/oauth2/token') return base(input, init);
  const body = await req.clone().json().catch(() => ({}));
  const nf = () => new Response(JSON.stringify({ error_summary: 'path/not_found/..', error: { '.tag': 'path', path: { '.tag': 'not_found' } } }), { status: 409 });
  if (u.pathname === '/2/files/list_folder') {
    if (!known(body.path || '')) return nf();
    return Response.json({ entries: listing(body.path || '', !!body.recursive), has_more: false, cursor: `vd:${D.log.length}:${body.path || ''}:${body.recursive ? 1 : 0}` });
  }
  if (u.pathname === '/2/files/list_folder/continue') {
    const [, at, dir, rec] = String(body.cursor).split(':');
    const entries = D.log.slice(+at).filter(e => under(e.path_lower, dir.toLowerCase()) && (rec === '1' || !e.path_lower.slice(dir.length + 1).includes('/')));
    return Response.json({ entries, has_more: false, cursor: `vd:${D.log.length}:${dir}:${rec}` });
  }
  if (u.pathname === '/2/files/get_temporary_link') {
    const p = String(body.path || '');
    const e = p.startsWith('id:') ? [...D.files.values()].find(x => x.id === p) : D.files.get(p.toLowerCase());
    if (!e) return nf();
    return Response.json({ link: 'https://dl.mock/f?p=' + encodeURIComponent(SAMPLE), metadata: { ...e } });
  }
  if (u.pathname === '/2/files/delete_v2') { D.deletes++; return Response.json({ metadata: {} }); }
  return new Response('not mocked: ' + u.pathname, { status: 404 });
};

const exp = Math.floor(Date.now() / 1000) + 3600;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const get = async (u, h = {}) => { const r = await H.call(u, 'GET', { Cookie: cookie, ...h }); return { status: r.status, body: await r.json().catch(() => null) }; };
const admin = async (sub, method = 'GET', body) => {
  const r = await H.worker.fetch(new Request(`https://w.test/api/admin/lib/${sub}`, { method, headers: { authorization: 'Bearer ' + H.env.OS_ADMIN_TOKEN, 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);
  return { status: r.status, body: await r.json().catch(() => null) };
};
const cron = async () => { await H.worker.scheduled({ scheduledTime: Date.now() }, H.env, H.ctx); await settle(); };
const allPaths = async () => ((await get('/api/all')).body?.videos || []).map(v => v.path).sort();
const tvList = async (refresh) => ((await get('/api/tv' + (refresh ? '?refresh=1' : ''))).body?.series || []);
const sha1 = s => crypto.createHash('sha1').update(s).digest('hex');

// ── 片库：电影 3 部、剧集 1 季 2 集、/auto 1 部
const A = put('/ram/Alpha.2020.1080p.mkv', 'id:a');
put('/ram/Beta.2021.2160p.mkv', 'id:b');
put('/ram/Gamma.2019.mkv', 'id:g');
put('/ram2/Show.S01/Show.S01E01.mkv', 'id:t1');
put('/ram2/Show.S01/Show.S01E02.mkv', 'id:t2');
put('/auto/New.2025.mkv', 'id:n');

let paths = await allPaths();
ok(paths.length === 4 && paths.includes('/ram/Alpha.2020.1080p.mkv') && paths.includes('/auto/New.2025.mkv'), '开始：片库 3 部 + /auto 1 部', paths);
const addedBefore = ((await get('/api/all')).body.videos.find(v => v.path === A.path_display) || {}).added;
let tvs = await tvList(true);
ok(tvs.length === 1 && tvs[0].episodes === 2 && /show\.s01$/i.test(tvs[0].path), '开始：剧集 1 季 2 集', tvs.map(s => [s.path, s.episodes]));

// ── 门：没带机密 401；状态
ok((await H.worker.fetch(new Request('https://w.test/api/admin/lib/state'), H.env, H.ctx)).status === 401, '后台接口不带机密 → 401');
let st = await admin('state');
ok(st.status === 200 && st.body.lock.on === false && st.body.version === 'v25.18', '状态：没锁', st.body && st.body.lock);

// ── 锁定
st = await admin('lock', 'POST', { by: 'admin', note: '整理 /ram' });
ok(st.status === 200 && st.body.lock.on === true && st.body.lock.ids === 5 && st.body.lock.videos === 3, '锁定：记下 5 个文件的 id、片库 3 部', st.body && st.body.lock);
ok(st.body.lock.note === '整理 /ram' && st.body.lock.by === 'admin', '锁定：记下谁、为什么');
ok((await admin('lock', 'POST', {})).body.already === true, '已经锁着再锁：不重来');

// ── 锁着的时候整理：挪、改名、新加；剧集换目录；/auto 新传一部
move('/ram/Alpha.2020.1080p.mkv', '/ram/Sci-Fi/Alpha.2020.1080p.mkv');
move('/ram/Beta.2021.2160p.mkv', '/ram/Beta (2021).mkv');
put('/ram/Delta.2022.mkv', 'id:d');
move('/ram2/Show.S01/Show.S01E01.mkv', '/ram2/Show/Season 1/Show.S01E01.mkv');
move('/ram2/Show.S01/Show.S01E02.mkv', '/ram2/Show/Season 1/Show.S01E02.mkv');
put('/auto/Fresh.2025.mkv', 'id:f');

await cron();
await H.call('/api/refresh', 'GET', { Cookie: cookie }); await settle();
paths = await allPaths();
ok(paths.includes('/ram/Alpha.2020.1080p.mkv') && paths.includes('/ram/Beta.2021.2160p.mkv') && !paths.includes('/ram/Delta.2022.mkv'),
  '锁着：片库照锁定时的样子（cron、手动刷新都不动）', paths);
ok(paths.includes('/auto/Fresh.2025.mkv'), '锁着：/auto 新传的照样上架', paths);
tvs = await tvList(true);
ok(tvs.length === 1 && /show\.s01$/i.test(tvs[0].path) && tvs[0].episodes === 2, '锁着：剧集表照锁定时的样子（?refresh=1 也不重列）', tvs.map(s => [s.path, s.episodes]));
const prune = await H.call('/api/dupes/prune?confirm=1', 'POST', { Cookie: cookie });
ok(prune.status === 423, '锁着：清理重复回 423', prune.status);
ok(D.deletes === 0, '锁着：一个文件都没删');

// 挪走的片子按旧路径照样能播（锁定时记下的 id）
let m = await (await H.call(`/hls/${H.token('/ram/Alpha.2020.1080p.mkv')}/master.m3u8`)).text();
ok(m.startsWith('#EXTM3U'), '锁着：挪走的片子按旧路径照样能播', m.slice(0, 120));

// 在线字幕的记录（键里有旧路径）：解锁后要跟过去
const oldKey = sha1(`/ram/Alpha.2020.1080p.mkv|${A.content_hash}`);
const newKey = sha1(`/ram/Sci-Fi/Alpha.2020.1080p.mkv|${A.content_hash}`);
await R2.put(`opensubs/v1/${oldKey}.json`, JSON.stringify({ status: 'ok', lang: 'zh-Hans', cues: [[0, 1, 'x']] }));
await R2.put(`opensubs/cat/v1/${oldKey}.json`, JSON.stringify({ status: 'ok', langs: [{ code: 'fr' }] }));
await R2.put(`opensubs/cat/v1/${oldKey}/fr.json`, JSON.stringify({ cues: [[0, 1, 'bonjour']] }));

// ── 解锁
st = await admin('unlock', 'POST', { by: 'admin' });
await settle();
const last = st.body && st.body.lock && st.body.lock.last;
ok(st.status === 200 && st.body.lock.on === false && last && last.moved === 4, '解锁：按 id 认出 4 个挪动（2 部电影、2 集）', last);
paths = await allPaths();
ok(paths.includes('/ram/Sci-Fi/Alpha.2020.1080p.mkv') && paths.includes('/ram/Beta (2021).mkv') && paths.includes('/ram/Delta.2022.mkv')
  && !paths.includes('/ram/Alpha.2020.1080p.mkv'), '解锁：整库重对，新位置、新加的都在', paths);
const aNow = (await get('/api/all')).body.videos.find(v => v.path === '/ram/Sci-Fi/Alpha.2020.1080p.mkv');
ok(aNow && aNow.added === addedBefore, '解锁：挪过的片子上新时间不变', [aNow && aNow.added, addedBefore]);
const dNow = (await get('/api/all')).body.videos.find(v => v.path === '/ram/Delta.2022.mkv');
ok(dNow && dNow.added > addedBefore, '解锁：锁着时新加的片子照常算新片');
ok(R2.m.has(`opensubs/v1/${newKey}.json`) && R2.m.has(`opensubs/cat/v1/${newKey}.json`) && R2.m.has(`opensubs/cat/v1/${newKey}/fr.json`),
  '解锁：在线字幕的记录跟到新路径的键下', [...R2.m.keys()].filter(k => k.startsWith('opensubs/')));
st = await admin('state');
ok(st.body.migrate && st.body.migrate.left === 0 && st.body.migrate.copied === 3, '在线字幕记录挪完了（3 个对象）', st.body.migrate);
const mv = await get('/api/lib/moves');
const pairs = new Map((mv.body && mv.body.moves) || []);
ok(pairs.get('/ram/Alpha.2020.1080p.mkv') === '/ram/Sci-Fi/Alpha.2020.1080p.mkv' && pairs.get('/ram/Beta.2021.2160p.mkv') === '/ram/Beta (2021).mkv',
  '挪动表：App 拿得到 旧路径 → 新路径', mv.body);
tvs = await tvList(true);
ok(tvs.length === 1 && /show\/season 1$/i.test(tvs[0].path) && tvs[0].episodes === 2, '解锁：剧集表重扫到新目录', tvs.map(s => [s.path, s.episodes]));
ok((await H.call('/api/dupes/prune?confirm=1', 'POST', { Cookie: cookie })).status !== 423, '解锁：清理重复不再被挡');
m = await (await H.call(`/hls/${H.token('/ram/Alpha.2020.1080p.mkv')}/master.m3u8`)).text();
ok(m.startsWith('#EXTM3U'), '解锁后：拿着旧路径的 App 也播得了', m.slice(0, 120));

// ── 解锁以后照常：再挪一次 → cron 增量就看得到
move('/ram/Gamma.2019.mkv', '/ram/Old/Gamma.2019.mkv');
await cron();
paths = await allPaths();
ok(paths.includes('/ram/Old/Gamma.2019.mkv') && !paths.includes('/ram/Gamma.2019.mkv'), '解锁后：cron 照常跟上改动', paths);

// ── 第二次锁定 + 解锁：A→B 以后又 B→C，挪动表里 A 也指向 C
await admin('lock', 'POST', { by: 'admin' });
move('/ram/Sci-Fi/Alpha.2020.1080p.mkv', '/ram/Movies/Alpha.2020.1080p.mkv');
await admin('unlock', 'POST', { by: 'admin' });
await settle();
const mv2 = new Map((await get('/api/lib/moves')).body.moves);
ok(mv2.get('/ram/Alpha.2020.1080p.mkv') === '/ram/Movies/Alpha.2020.1080p.mkv' && mv2.get('/ram/Sci-Fi/Alpha.2020.1080p.mkv') === '/ram/Movies/Alpha.2020.1080p.mkv',
  '两次挪动连起来：最早的路径也指向最新的', [...mv2]);

console.log(`lib-lock: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
