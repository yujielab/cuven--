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
globalThis.__D1 = D;
const iso = t => new Date(t).toISOString().replace(/\.\d{3}Z$/, 'Z');
function put(p, id, db = D, hash) {
  db.clock += 60_000;
  const e = { '.tag': 'file', name: p.split('/').pop(), path_display: p, path_lower: p.toLowerCase(), id, size: SIZE,
    content_hash: hash || crypto.createHash('sha256').update(id).digest('hex'), server_modified: iso(db.clock), client_modified: '2009-01-01T00:00:00Z' };
  db.files.set(e.path_lower, e); db.log.push(e);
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
function listing(dir, recursive, db = D) {
  const d = String(dir || '').toLowerCase();
  const all = [...db.files.values()].filter(e => under(e.path_lower, d) && e.path_lower !== d);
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
const known = (d, db = D) => [...db.files.keys()].some(k => under(k, d.toLowerCase()) && k !== d.toLowerCase());
// v25.20：第二个 Dropbox 号（令牌 tok-new）；按请求带的令牌分开
const D2 = { files: new Map(), log: [], deletes: 0, clock: Date.parse('2026-07-01T00:00:00Z') };
const WHO = { tok: { account_id: 'dbid:env', email: 'old@example.com', name: { display_name: 'Old' }, account_type: { '.tag': 'pro' } },
  'tok-new': { account_id: 'dbid:new', email: 'new@example.com', name: { display_name: 'New' }, account_type: { '.tag': 'business' } } };
const base = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host === 'api.dropboxapi.com' && u.pathname === '/oauth2/token') {
    const f = new URLSearchParams(await req.clone().text());
    if (f.get('grant_type') === 'authorization_code') {
      const okAuth = req.headers.get('authorization') === 'Basic ' + btoa('appX:secX');
      return okAuth && f.get('code') === 'good-code' ? Response.json({ access_token: 'tok-new', refresh_token: 'rt-new', expires_in: 14400 })
        : Response.json({ error: 'invalid_grant' }, { status: 400 });
    }
    if (f.get('refresh_token') === 'rt-new') return f.get('client_id') === 'appX' && f.get('client_secret') === 'secX' ? Response.json({ access_token: 'tok-new', expires_in: 14400 }) : Response.json({ error: 'invalid_client' }, { status: 400 });
    return base(input, init);
  }
  if (u.host !== 'api.dropboxapi.com') return base(input, init);
  const tok = String(req.headers.get('authorization') || '').replace(/^Bearer /, '');
  const D = tok === 'tok-new' ? D2 : globalThis.__D1;
  if (u.pathname === '/2/users/get_current_account') return Response.json(WHO[tok] || WHO.tok);
  const listing2 = (dir, rec) => listing(dir, rec, D), known2 = d => known(d, D);
  const body = await req.clone().json().catch(() => ({}));
  const nf = () => new Response(JSON.stringify({ error_summary: 'path/not_found/..', error: { '.tag': 'path', path: { '.tag': 'not_found' } } }), { status: 409 });
  if (u.pathname === '/2/files/list_folder') {
    if (!known2(body.path || '')) return nf();
    return Response.json({ entries: listing2(body.path || '', !!body.recursive), has_more: false, cursor: `vd:${D.log.length}:${body.path || ''}:${body.recursive ? 1 : 0}` });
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
  if (u.pathname === '/2/files/get_metadata') {
    const p = String(body.path || '').toLowerCase();
    const f = D.files.get(p);
    if (f) return Response.json(f);
    const any = [...D.files.values()].find(e => under(e.path_lower, p) && e.path_lower !== p);
    if (!p || !any) return nf();
    const disp = any.path_display.slice(0, p.length);
    return Response.json({ '.tag': 'folder', name: disp.split('/').pop(), path_display: disp, path_lower: p, id: 'id:dir' + p });
  }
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
// 强制重列：不带后台口令的 5 分钟只算一次（v25.34），这里一口气要列好几遍，都带着口令
const BEARER = { authorization: 'Bearer ' + H.env.OS_ADMIN_TOKEN };
const tvList = async (refresh) => ((await get('/api/tv' + (refresh ? '?refresh=1' : ''), BEARER)).body?.series || []);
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
ok(st.status === 200 && st.body.lock.on === false && /^v25\.\d+$/.test(st.body.version), '状态：没锁', st.body && st.body.lock);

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
await H.call('/api/refresh', 'GET', { Cookie: cookie, ...BEARER }); await settle();
paths = await allPaths();
ok(paths.includes('/ram/Alpha.2020.1080p.mkv') && paths.includes('/ram/Beta.2021.2160p.mkv') && !paths.includes('/ram/Delta.2022.mkv'),
  '锁着：片库照锁定时的样子（cron、手动刷新都不动）', paths);
ok(paths.includes('/auto/Fresh.2025.mkv'), '锁着：/auto 新传的照样上架', paths);
tvs = await tvList(true);
ok(tvs.length === 1 && /show\.s01$/i.test(tvs[0].path) && tvs[0].episodes === 2, '锁着：剧集表照锁定时的样子（?refresh=1 也不重列）', tvs.map(s => [s.path, s.episodes]));
const prune = await H.call('/api/dupes/prune?confirm=1', 'POST', { Cookie: cookie, ...BEARER });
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
ok((await H.call('/api/dupes/prune?confirm=1', 'POST', { Cookie: cookie, ...BEARER })).status !== 423, '解锁：清理重复不再被挡');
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

// ── v25.19：电影可以放在好几个文件夹里（/ram 以外加 /ram-pack1；以后还能再加）
const roots = (body) => admin('roots', body ? 'PUT' : 'GET', body);
let rs = await roots();
ok(rs.status === 200 && rs.body.main === '/ram' && rs.body.extra.length === 0 && rs.body.tv === '/ram2', '文件夹：开始只有 /ram', rs.body);
ok((await roots({ extra: ['/ram-pack1'] })).status === 400, '文件夹：Dropbox 里还没有的加不进去');
ok((await roots({ extra: ['/ram2'] })).status === 400, '文件夹：和剧集文件夹重叠的不行');
ok((await roots({ extra: ['/ram/Movies'] })).status === 400, '文件夹：在 /ram 里面的不行');
ok((await roots({ extra: ['/'] })).status === 400 && (await roots({ extra: ['/auto'] })).status === 400, '文件夹：整个 Dropbox、/auto 不行');

// 锁着整理：一部按原来的 id 挪进 /ram-pack1，一部「复制一份再删掉」（Dropbox 给了新 id）；锁着的时候加上 /ram-pack1
await admin('lock', 'POST', { by: 'admin', note: '挪一部分进 ram-pack1' });
const deltaAdded = (await get('/api/all')).body.videos.find(v => v.path === '/ram/Delta.2022.mkv').added;
move('/ram/Beta (2021).mkv', '/ram-pack1/Beta (2021).mkv');
put('/ram-pack1/Packs/Delta.2022.mkv', 'id:d2');
D.files.delete('/ram/delta.2022.mkv');
D.log.push({ '.tag': 'deleted', name: 'Delta.2022.mkv', path_display: '/ram/Delta.2022.mkv', path_lower: '/ram/delta.2022.mkv' });
rs = await roots({ extra: ['  /RAM-PACK1/ '], by: 'admin' });
await settle();
ok(rs.status === 200 && rs.body.extra.length === 1 && rs.body.extra[0] === '/ram-pack1', '文件夹：加上 /ram-pack1（规整，照 Dropbox 里的大小写）', rs.body);
await cron();
paths = await allPaths();
ok(paths.includes('/ram/Beta (2021).mkv') && !paths.some(p => p.startsWith('/ram-pack1/')), '锁着：加了文件夹，片库也还是锁定时的样子', paths);
m = await (await H.call(`/hls/${H.token('/ram/Beta (2021).mkv')}/master.m3u8`)).text();
ok(m.startsWith('#EXTM3U'), '锁着：挪进 /ram-pack1 的片子按旧路径照样能播', m.slice(0, 120));

st = await admin('unlock', 'POST', { by: 'admin' });
await settle();
paths = await allPaths();
ok(paths.includes('/ram-pack1/Beta (2021).mkv') && paths.includes('/ram-pack1/Packs/Delta.2022.mkv') && !paths.includes('/ram/Beta (2021).mkv')
  && !paths.includes('/ram/Delta.2022.mkv') && paths.includes('/ram/Movies/Alpha.2020.1080p.mkv'), '解锁：/ram 和 /ram-pack1 的片子都在', paths);
ok(st.body.lock.last.moved === 2, '解锁：认出 2 个挪动（一个按 id，一个换了 id 按同名同大小）', st.body.lock.last);
const mv3 = new Map((await get('/api/lib/moves')).body.moves);
ok(mv3.get('/ram/Beta (2021).mkv') === '/ram-pack1/Beta (2021).mkv' && mv3.get('/ram/Delta.2022.mkv') === '/ram-pack1/Packs/Delta.2022.mkv', '挪动表：挪进 /ram-pack1 的接得上', [...mv3]);
const dPack = (await get('/api/all')).body.videos.find(v => v.path === '/ram-pack1/Packs/Delta.2022.mkv');
ok(dPack && dPack.added === deltaAdded, '解锁：换了 id 的那部也保留上新时间', [dPack && dPack.added, deltaAdded]);
const all3 = (await get('/api/all')).body;
ok(Array.isArray(all3.roots) && all3.roots.includes('/ram-pack1') && all3.folders.some(f => f.path === '/ram-pack1/Packs'), '/api/all：带上 roots，/ram-pack1 下面一级的文件夹也在', { roots: all3.roots, folders: all3.folders });
let ls = await get('/api/list?path=' + encodeURIComponent('/ram-pack1/Packs'));
ok(ls.status === 200 && ls.body.folder === '/ram-pack1/Packs' && ls.body.items.some(i => i.path === '/ram-pack1/Packs/Delta.2022.mkv'), '/api/list：额外文件夹里的绝对路径直接列', ls.body);
// v25.38：App（folderContents）和网页（enterFolder）真的发的是切掉 /ram 剩下的：-pack1/Packs。v25.34 起一律 404，点进去就是空的
ls = await get('/api/list?path=' + encodeURIComponent('/ram-pack1/Packs'.slice('/ram'.length)));
ok(ls.status === 200 && ls.body.folder === '/ram-pack1/Packs' && ls.body.items.some(i => i.path === '/ram-pack1/Packs/Delta.2022.mkv'), '/api/list：切掉 /ram 剩下的那种写法也列得出来', ls.body);
ok((await get('/api/list?path=' + encodeURIComponent('-pack1/../private'))).status === 404, '/api/list：带 .. 的照样不认');
ls = await get('/api/list?path=' + encodeURIComponent('/Movies'));
ok(ls.status === 200 && ls.body.folder === '/ram/Movies', '/api/list：相对路径照旧接在 /ram 后面', ls.body && ls.body.folder);
ls = await get('/api/list');
ok(ls.body.items.some(i => i.type === 'folder' && i.path === '/ram-pack1'), '/api/list 根目录：额外的文件夹也列出来', ls.body.items.map(i => i.path));

// 解锁以后增量照常：两个文件夹各一个游标
put('/ram-pack1/Epsilon.2023.mkv', 'id:e');
put('/ram/Zeta.2024.mkv', 'id:z');
await cron();
paths = await allPaths();
ok(paths.includes('/ram-pack1/Epsilon.2023.mkv') && paths.includes('/ram/Zeta.2024.mkv'), '增量：两个文件夹的新片都跟上', paths);
st = await admin('state');
ok(st.body.lib.roots.length === 2 && st.body.lib.missing.length === 0, '快照记下照哪两个文件夹列的', st.body.lib);
rs = await roots();
ok(rs.body.counts['/ram-pack1'] === 3 && rs.body.counts['/ram'] >= 3, '文件夹：每个文件夹多少部', rs.body.counts);

// 以后再加；加的文件夹后来在 Dropbox 里没了：当它是空的，片库照常；去掉一个：它里面的片子不在片库里了
put('/ram-pack2/Eta.2024.mkv', 'id:h');
rs = await roots({ extra: ['/ram-pack1', '/ram-pack2'] });
await settle();
ok(rs.status === 200 && rs.body.extra.length === 2, '文件夹：以后还能再加', rs.body);
ok((await allPaths()).includes('/ram-pack2/Eta.2024.mkv'), '没锁着：加上以后马上整库重列');
D.files.delete('/ram-pack2/eta.2024.mkv');
D.log.push({ '.tag': 'deleted', name: 'Eta.2024.mkv', path_display: '/ram-pack2/Eta.2024.mkv', path_lower: '/ram-pack2/eta.2024.mkv' });
await H.call('/api/refresh', 'GET', { Cookie: cookie, ...BEARER }); await settle();
st = await admin('state');
paths = await allPaths();
ok(st.body.lib.missing.includes('/ram-pack2') && paths.includes('/ram-pack1/Epsilon.2023.mkv') && paths.includes('/ram/Zeta.2024.mkv'),
  '文件夹在 Dropbox 里没了：当它是空的，片库照常', { missing: st.body.lib.missing, n: paths.length });
put('/ram/Theta.2024.mkv', 'id:th');
await cron();
ok((await allPaths()).includes('/ram/Theta.2024.mkv'), '有文件夹列不到时增量照常', await allPaths());
rs = await roots({ extra: ['/ram-pack2'] });
await settle();
paths = await allPaths();
ok(rs.status === 200 && !paths.some(p => p.startsWith('/ram-pack1/')) && paths.includes('/ram/Zeta.2024.mkv'), '去掉 /ram-pack1：它里面的片子不在片库里了', paths);

// ── v25.19：解锁前看一眼：剧集文件夹整个不见了（挪进别的账号）→ 先不解锁（409），「仍然解锁」才解
for (let i = 1; i <= 24; i++) put(`/ram2/Big/S01/Big.S01E${String(i).padStart(2, '0')}.mkv`, 'id:big' + i);
await cron(); await tvList(true);
await admin('lock', 'POST', { by: 'admin', note: '挪剧集' });
for (const k of [...D.files.keys()].filter(k => k.startsWith('/ram2/'))) {
  const e = D.files.get(k); D.files.delete(k); D.log.push({ '.tag': 'deleted', name: e.name, path_display: e.path_display, path_lower: e.path_lower });
}
let un = await admin('unlock', 'POST', { by: 'admin' });
ok(un.status === 409 && un.body.code === 'shrink' && /剧集文件从 \d+ 个变成 0 个/.test(un.body.error), '解锁前：剧集文件夹不见了 → 先不解锁、说清楚', un.body);
ok((await admin('state')).body.lock.on === true, '没解锁：还锁着');
un = await admin('unlock', 'POST', { by: 'admin', force: true });
ok(un.status === 200 && un.body.lock.on === false, '「仍然解锁」：照解', un.body && un.body.lock);

// ── v25.20：片库换 Dropbox 号（和传输「添加 Dropbox」一样：App Key / Secret + 授权码）
const acc = (sub, body) => admin(sub, body ? 'POST' : 'GET', body);
await admin('lock', 'POST', { by: 'admin', note: '搬到新号' });
const lockedNow = await allPaths();
// 新号里：同样的电影（内容一样 → 内容指纹一样，id 不一样）放在 /movies-new，剧集在 /tv-new
const envMovies = [...D.files.values()].filter(e => e.path_lower.startsWith('/ram/'));
for (const e of envMovies) put('/movies-new/' + e.name, 'id:n-' + e.id.slice(3), D2, e.content_hash);
for (let i = 1; i <= 3; i++) put(`/tv-new/Show2/S01/Show2.S01E0${i}.mkv`, 'id:tv2-' + i, D2);
let ac = await acc('accounts', { appKey: 'appX', appSecret: 'secX', code: 'bad-code' });
ok(ac.status === 400, '加号：授权码不对 → 400', ac.body);
ac = await acc('accounts', { appKey: 'appX', appSecret: 'secX', code: 'good-code', label: '新号' });
const newId = ac.body && ac.body.added;
ok(ac.status === 200 && newId && ac.body.list.length === 1 && ac.body.list[0].email === 'new@example.com' && ac.body.active === 'env', '加号：认出是哪个 Dropbox 号，先不换', ac.body);
ok(!JSON.stringify(ac.body).includes('secX') && !JSON.stringify(ac.body).includes('rt-new'), '加号：回包里没有 Secret、refresh token');
const raw = JSON.stringify(JSON.parse((await R2.get('lib-accounts.json').then(o => o.text()))));
ok(!raw.includes('secX') && !raw.includes('rt-new'), 'R2 里存的 Secret、refresh token 是加密的');
const dirs2 = await admin('dirs?acct=' + newId);
ok(dirs2.status === 200 && dirs2.body.dirs.map(d => d.path).join() === '/movies-new,/tv-new', '换号之前：看得到新号里的文件夹', dirs2.body);
ok((await acc('accounts/use', { id: newId, main: '/nope', tv: '/tv-new' })).status === 400, '换号：新号里没有的文件夹 → 400');
ac = await acc('accounts/use', { id: newId, main: '/movies-new', tv: '/tv-new' });
ok(ac.status === 200 && ac.body.active === newId && ac.body.folders.main === '/movies-new', '换号：片库改用新号', ac.body);
await cron();
const noAuto = l => l.filter(p => !p.startsWith('/auto/')).join();
ok(noAuto(await allPaths()) === noAuto(lockedNow), '锁着换号：片库本体还是锁定时的样子', await allPaths());
un = await admin('unlock', 'POST', { by: 'admin' });
await settle();
paths = await allPaths();
ok(un.status === 200 && paths.filter(p => p.startsWith('/movies-new/')).length === envMovies.length && !paths.some(p => p.startsWith('/ram/')), '解锁：片库照新号列（新号的电影都在，旧号的不在）', paths);
ok(un.body.lock.last.moved === envMovies.length, '解锁：按内容指纹认出每部片挪到了新号的哪儿', un.body.lock.last);
const mv4 = new Map((await get('/api/lib/moves')).body.moves);
ok(mv4.get(envMovies[0].path_display) === '/movies-new/' + envMovies[0].name, '挪动表：旧号的路径接到新号的路径', [...mv4].slice(-3));
tvs = await tvList(true);
ok(tvs.length === 1 && /show2\/s01$/i.test(tvs[0].path), '剧集照新号的 /tv-new 列', tvs.map(s => s.path));
m = await (await H.call(`/hls/${H.token('/movies-new/' + envMovies[0].name)}/master.m3u8`)).text();
ok(m.startsWith('#EXTM3U'), '新号里的片子能播（用新号的令牌）', m.slice(0, 80));
ok((await acc('accounts/remove', { id: newId })).status === 400, '正在用的号删不了');
ac = await acc('accounts/use', { id: 'env' });
await settle();
paths = await allPaths();
ok(ac.status === 200 && ac.body.active === 'env' && paths.some(p => p.startsWith('/ram/')) && !paths.some(p => p.startsWith('/movies-new/')), '换回 Worker 变量那个号：片库照旧号列', [ac.status, ac.body && (ac.body.error || ac.body.active), paths]);
ok(ac.body.warn && /剧集文件夹/.test(ac.body.warn), '旧号里剧集文件夹没了：照换，但说一声', ac.body.warn);
ac = await acc('accounts/remove', { id: newId });
ok(ac.status === 200 && ac.body.list.length === 0, '删号', ac.body);

console.log(`lib-lock: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
