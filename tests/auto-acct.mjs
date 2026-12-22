// v25.35：/auto 在传输送达的那个 Dropbox 里（用户 2026-12-22：「你直接叫片库读传输到达的那个账户的auto」）。
// 三个内存里的 Dropbox：片库自己的（令牌 tok）、传输送达的（整个 Business 团队的令牌，要带成员）、传输后来又换的那个（个人号）。
// 看：交过来以后 /auto 从哪儿读、放的时候用谁的令牌、换号以后以前的片子还在不在、授权没了怎么办、删 / 还原 / 字幕各去哪个号。
// node tests/auto-acct.mjs
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 900) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
const logs = [], real = console.error;
console.error = (...a) => { logs.push(a.map(String).join(' ')); };

class MemR2 {
  constructor() { this.m = new Map(); }
  async put(key, value, opts = {}) {
    if (this.noPut && this.noPut.test(key)) throw new Error('r2 internal error');
    const body = typeof value === 'string' ? value : Buffer.from(value instanceof ArrayBuffer ? new Uint8Array(value) : value).toString('utf8');
    this.m.set(key, { body, meta: (opts && opts.customMetadata) || {}, http: (opts && opts.httpMetadata) || {}, etag: crypto.randomUUID() });
    return { etag: this.m.get(key).etag };
  }
  async get(key) {
    if (this.down && this.down.test(key)) throw new Error('r2 internal error');
    if (this.failNext && this.failNext(key)) throw new Error('r2 internal error');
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

/* 几个 Dropbox */
const SAMPLE = '/Movies/still_hevc.mkv', SIZE = fs.statSync(path.join(H.SAMPLES, 'still_hevc.mkv')).size;
const DAY = 86400_000, GB = 1024 ** 3;
const box = (o) => ({ files: new Map(), old: new Map(), log: [], calls: [], deleted: [], ...o });
const B = {
  own: box({ who: { account_id: 'dbid:own', email: 'own@example.com', name: { display_name: 'Own' }, account_type: { '.tag': 'pro' } }, tok: 'tok' }),
  team: box({ who: { account_id: 'dbid:team', email: 'boss@example.com', name: { display_name: 'Boss' }, account_type: { '.tag': 'business' } }, tok: 'tok-team',
    app: 'appT', sec: 'SECRET-team', rt: 'REFRESH-team', member: 'dbmid:boss' }),
  next: box({ who: { account_id: 'dbid:next', email: 'next@example.com', name: { display_name: 'Next' }, account_type: { '.tag': 'pro' } }, tok: 'tok-next', app: 'appN', sec: 'SECRET-next', rt: 'REFRESH-next' }),
};
const idOf = a => 'dbx-' + crypto.createHash('sha1').update('acct|' + a).digest('hex').slice(0, 10);
const iso = t => new Date(t).toISOString().replace(/\.\d{3}Z$/, 'Z');
let seq = 0;
function put(b, p, { size = SIZE, age = 30, hash, text } = {}) {
  const t = Date.now() - age * DAY;
  const e = { '.tag': 'file', name: p.split('/').pop(), path_display: p, path_lower: p.toLowerCase(), id: 'id:' + (++seq), rev: 'rev' + seq, size,
    content_hash: hash || crypto.createHash('sha256').update(b.tok + p).digest('hex'), server_modified: iso(t), client_modified: iso(t), text };
  b.files.set(e.path_lower, e); b.log.push(e);
  return e;
}
const under = (p, dir) => { const d = dir.toLowerCase(); return !d || p === d || p.startsWith(d + '/'); };
function listing(b, dir, recursive) {
  const d = String(dir || '').toLowerCase();
  const all = [...b.files.values()].filter(e => under(e.path_lower, d) && e.path_lower !== d);
  const files = all.filter(e => recursive || !e.path_lower.slice(d.length + 1).includes('/'));
  const folders = new Map();
  for (const e of all) {
    let acc = dir;
    for (const seg of e.path_display.slice(dir.length).split('/').filter(Boolean).slice(0, -1)) {
      acc += '/' + seg;
      if (!folders.has(acc.toLowerCase())) folders.set(acc.toLowerCase(), { '.tag': 'folder', name: seg, path_display: acc, path_lower: acc.toLowerCase(), id: 'id:dir' + acc });
      if (!recursive) break;
    }
  }
  return [...folders.values(), ...files].map(({ text, ...e }) => e);
}
const known = (b, d) => !d || [...b.files.keys()].some(k => under(k, d.toLowerCase()) && k !== d.toLowerCase());
// Dropbox 的原话，前面带着接口的名字（v25.35 只看前 100 个字，正好把认团队令牌的那几个字切掉了）
const TEAM_ERR = ep => 'Error in call to API function "' + ep + '": This API function operates on a single Dropbox account, but the OAuth 2 access token you provided is for an entire Dropbox Business team. '
  + 'Since your API app key has team member file access permissions, you can operate on a team member\'s Dropbox by providing the "Dropbox-API-Select-User" HTTP header.';
const j409 = s => new Response(JSON.stringify({ error_summary: s }), { status: 409 });
const base = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host === 'dl.mock' && u.searchParams.get('t')) return new Response(u.searchParams.get('t'), { status: 200 });
  if (u.host !== 'api.dropboxapi.com') return base(input, init);
  if (u.pathname === '/oauth2/token') {
    const f = new URLSearchParams(await req.clone().text());
    const b = Object.values(B).find(x => x.rt && x.rt === f.get('refresh_token'));
    if (!b) return base(input, init);
    b.calls.push('token');
    if (b.tokenDown) return new Response('x', { status: 503 });
    if (b.dead || f.get('client_id') !== b.app || f.get('client_secret') !== b.sec) return Response.json({ error: 'invalid_grant' }, { status: 400 });
    return Response.json({ access_token: b.tok, expires_in: 14400 });
  }
  const tok = String(req.headers.get('authorization') || '').replace(/^Bearer /, '');
  const b = Object.values(B).find(x => x.tok === tok);
  if (!b) return new Response('{"error_summary":"expired_access_token/.."}', { status: 401 });
  const body = await req.clone().json().catch(() => ({}));
  const ep = u.pathname.slice(3), p = String(body.path || '').toLowerCase();
  b.calls.push(ep + ' ' + p);
  if (b.down) return new Response('down', { status: 500 });
  const hook = b.hook && b.hook(ep, p);
  if (hook) return hook;
  if (b.dead) return new Response('{"error_summary":"invalid_access_token/.."}', { status: 401 });
  if (b.member) {
    if (ep === 'team/members/get_info_v2') return Response.json({ members_info: [body.members[0].email === b.who.email ? { '.tag': 'member_info', profile: { team_member_id: b.member, email: b.who.email } } : { '.tag': 'id_not_found' }] });
    if (ep === 'team/token/get_authenticated_admin') return Response.json({ admin_profile: { team_member_id: b.member, email: b.who.email } });
    if (req.headers.get('dropbox-api-select-user') !== b.member) return new Response(TEAM_ERR(ep), { status: 400 });
  } else if (req.headers.get('dropbox-api-select-user')) return new Response('select_user not allowed', { status: 400 });
  const strip = e => { const { text, ...x } = e; return x; };
  if (ep === 'users/get_current_account') return Response.json(b.who);
  if (ep === 'users/get_space_usage') return Response.json(b.member ? { used: 5, allocation: { '.tag': 'team', used: 700, allocated: 1000 } } : { used: 40, allocation: { '.tag': 'individual', allocated: 100 } });
  if (ep === 'files/list_folder') {
    if (!known(b, body.path || '')) return j409('path/not_found/..');
    return Response.json({ entries: listing(b, body.path || '', !!body.recursive), has_more: false, cursor: `${b.tok}:${b.log.length}:${body.path || ''}:${body.recursive ? 1 : 0}` });
  }
  if (ep === 'files/list_folder/continue') {
    const [who, at, dir, rec] = String(body.cursor).split(':');
    if (who !== b.tok) return j409('reset/..');
    return Response.json({ entries: b.log.slice(+at).filter(e => under(e.path_lower, dir.toLowerCase())), has_more: false, cursor: `${b.tok}:${b.log.length}:${dir}:${rec}` });
  }
  if (ep === 'files/get_temporary_link') {
    if (b.noRead) return new Response('{"error_summary":"missing_scope/..","error":{".tag":"missing_scope","required_scope":"files.content.read"}}', { status: 401 });
    const e = p.startsWith('id:') ? [...b.files.values()].find(x => x.id === p) : b.files.get(p);
    return e ? Response.json({ link: e.text ? 'https://dl.mock/f?t=' + encodeURIComponent(e.text) : 'https://dl.mock/f?p=' + encodeURIComponent(SAMPLE), metadata: strip(e) }) : j409('path/not_found/..');
  }
  if (ep === 'files/get_metadata') {
    const e = b.files.get(p);
    if (e) return Response.json(strip(e));
    if (!p || !known(b, p)) return j409('path/not_found/..');
    return Response.json({ '.tag': 'folder', name: p.split('/').pop(), path_display: body.path, path_lower: p });
  }
  if (ep === 'files/delete_v2') {
    const hit = [...b.files.keys()].filter(k => under(k, p));
    if (!hit.length) return j409('path_lookup/not_found/..');
    if (body.parent_rev && b.files.get(p)?.rev !== body.parent_rev) return j409('path_write/conflict/file/..');
    for (const k of hit) { b.old.set(k, b.files.get(k)); b.files.delete(k); b.log.push({ '.tag': 'deleted', name: k.split('/').pop(), path_display: k, path_lower: k }); }
    b.deleted.push(p);
    return Response.json({ metadata: {} });
  }
  if (ep === 'files/list_revisions') { const e = b.old.get(p); return e ? Response.json({ is_deleted: true, entries: [strip(e)] }) : j409('path/not_found/..'); }
  if (ep === 'files/restore') {
    const e = b.old.get(p);
    if (!e || e.rev !== body.rev) return j409('invalid_revision/..');
    b.files.set(p, e); b.log.push(e); return Response.json(strip(e));
  }
  return new Response('not mocked: ' + u.pathname, { status: 404 });
};

const exp = Math.floor(Date.now() / 1000) + 30 * 86400;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const BEARER = { authorization: 'Bearer ' + H.env.OS_ADMIN_TOKEN };
const get = async (u, h = {}) => { const r = await H.call(u, 'GET', { Cookie: cookie, ...h }); const t = await r.text(); let body = t; try { body = JSON.parse(t); } catch {} return { status: r.status, body, r }; };
const admin = async (sub, body) => {
  const r = await H.worker.fetch(new Request(`https://w.test/api/admin/lib/${sub}`, { method: body ? 'POST' : 'GET', headers: { ...BEARER, 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);
  const out = { status: r.status, body: await r.json().catch(() => null) };
  await settle();
  return out;
};
const sync = async q => { const r = await H.worker.fetch(new Request('https://w.test/api/auto/sync?' + q, { method: 'POST' }), H.env, H.ctx); const b = await r.json(); await settle(); return b; };
const cron = async () => { await H.worker.scheduled({ scheduledTime: Date.now() }, H.env, H.ctx); await settle(); };
const paths = async () => ((await get('/api/all')).body?.videos || []).map(v => v.path).sort();
const series = async () => ((await get('/api/tv?refresh=1', BEARER)).body?.series || []).map(s => s.path).sort();
const quiet = () => { for (const b of Object.values(B)) b.calls.length = 0; };
const files = b => b.calls.filter(c => !/^(token|team\/|users\/)/.test(c));
/* 过一会儿：Worker 里 10 秒、15 秒、30 秒的记忆都过期（只拨 Date.now，不真等） */
const T0 = Date.now, skip = { ms: 0 };
Date.now = () => T0() + skip.ms;
const later = (ms = 60_000) => { skip.ms += ms; };
const play = async p => {
  const r = await H.worker.fetch(new Request('https://w.test/stream?path=' + encodeURIComponent(p), { headers: { range: 'bytes=0-9', Cookie: cookie } }), H.env, H.ctx);
  const t = await r.arrayBuffer().catch(() => null);
  await settle();
  return { status: r.status, size: t ? t.byteLength : 0, err: r.status >= 400 && t ? new TextDecoder().decode(t).slice(0, 80) : '' };
};

// ── 片库自己的号：电影、剧集、/auto 里还剩一部
put(B.own, '/ram/Film.A.2020.1080p.mkv');
for (const i of [1, 2]) put(B.own, `/ram2/Old.Show.S01.[Full-2]/Old.Show.S01E0${i}.mkv`);
const oldAuto = put(B.own, '/auto/Left.Over.2019.1080p.[auto-m501-r1].mkv');
const both = put(B.own, '/auto/Same.Name.2018.1080p.mkv');
// ── 传输送达的号：两部电影、一季剧（带外挂字幕）
put(B.team, '/auto/New.Film.2026.2160p.[auto-m601-r146].mkv');
put(B.team, '/auto/Same.Name.2018.1080p.mkv');
const SEASON = '/auto/ram2/New.Show.S01.2160p.[Full-2].[auto-tv602s1-r147]';
for (const i of [1, 2]) put(B.team, `${SEASON}/New.Show.S01E0${i}.mkv`);
put(B.team, `${SEASON}/New.Show.S01E01.zh.srt`, { size: 60, text: '1\n00:00:00,000 --> 00:00:02,000\n新号里的字幕\n' });
put(B.team, '/私人/身份证.mkv');                              // /auto 外面的：不关片库的事

// 1. 没交过：和以前一样，只有片库自己的号
await cron();
let r = await admin('accounts');
ok(r.status === 200 && r.body.autoFrom === idOf('dbid:own') && r.body.auto === null && r.body.autoOld.length === 0, '没交过：/auto 从片库自己的号读，说得出是哪个号', r.body);
let all = await paths();
ok(all.length === 3 && all.includes(oldAuto.path_display) && !all.some(p => /New\.Film/.test(p)), '没交过：只有自己号里的', all);
ok(B.team.calls.length === 0 && B.next.calls.length === 0, '没交过：别的号一次都不碰');

// 2. 交过来
r = await admin('accounts', { appKey: 'appT', appSecret: 'SECRET-wrong', refreshToken: 'REFRESH-team', member: 'boss@example.com', auto: true, by: 'x' });
ok(r.status === 400 && /授权不能用了/.test(r.body.error) && !R2.m.has('lib-accounts.json') || r.status === 400 && !/"auto":"dbx/.test(R2.m.get('lib-accounts.json')?.body || ''), '授权不对：400，什么都不改', r.body);
B.team.noRead = 1;
r = await admin('accounts', { appKey: 'appT', appSecret: 'SECRET-team', refreshToken: 'REFRESH-team', member: 'boss@example.com', auto: true });
ok(r.status === 400 && /files\.content\.read/.test(r.body.error) && (await admin('accounts')).body.auto === null, 'App 少勾了读文件的权限：说清楚缺什么，不改', r.body);
B.team.noRead = 0;
later(70_000);
r = await admin('accounts', { appKey: 'appT', appSecret: 'SECRET-team', refreshToken: 'REFRESH-team', member: 'boss@example.com', label: '传输', by: '后台', auto: true });
const TEAM = idOf('dbid:team');
ok(r.status === 200 && r.body.added === TEAM && r.body.autoFrom === TEAM && r.body.auto.id === TEAM && r.body.auto.broken === false && r.body.auto.folder === '/auto' && r.body.active === 'env' && r.body.account.team === true,
  '交过来：/auto 从那个号读，片库自己用的号不变；团队令牌认出是哪位成员', r.body);
const raw = R2.m.get('lib-accounts.json').body;
ok(!/SECRET|REFRESH|tok-team/.test(JSON.stringify(r.body)) && !/SECRET|REFRESH|tok-team/.test(raw) && !logs.some(l => /SECRET|REFRESH|tok-team/.test(l)), '回包、R2、日志里都没有凭据');

// 3. 马上看得到（交过来那一刻就重列，不等下一轮）
all = await paths();
ok(all.includes('/auto/New.Film.2026.2160p.[auto-m601-r146].mkv') && all.includes(oldAuto.path_display) && all.filter(p => p === both.path_display).length === 1 && !all.some(p => /私人/.test(p)),
  '电影：新号 /auto 里的有了，自己号 /auto 里剩的还在，两边都有的只算一份，/auto 外面的不收', all);
let tv = await series();
ok(tv.includes(SEASON) && tv.some(p => /Old\.Show/.test(p)), '剧集：新号 /auto/ram2 里的那一季有了', tv);
later(20_000);
let s = await sync('item=' + encodeURIComponent('New.Film.2026.2160p.[auto-m601-r146].mkv') + '&code=147&tv=1');
ok(s.ok && s.has['New.Film.2026.2160p.[auto-m601-r146].mkv'] === true && s.where['147']?.path === SEASON, '请求添加来问：收录了，追踪码找得到', s);

// 4. 放：用对的号
quiet();
let pl = await play('/auto/New.Film.2026.2160p.[auto-m601-r146].mkv');
ok(pl.status === 206 && B.team.calls.some(c => /get_temporary_link \/auto\/new\.film/.test(c)) && !files(B.own).length, '放新号里的：只问新号', [pl, B.own.calls]);
quiet();
pl = await play(oldAuto.path_display);
ok(pl.status === 206 && B.own.calls.some(c => /get_temporary_link \/auto\/left/.test(c)), '放自己号 /auto 里剩的：新号没有，再问自己的号', [pl, B.team.calls, B.own.calls]);
quiet();
pl = await play('/ram/Film.A.2020.1080p.mkv');
ok(pl.status === 206 && !B.team.calls.length, '放片库本体的：不碰新号', [pl, B.team.calls]);
pl = await play('/auto/Nothing.Here.2020.mkv');
ok(pl.status === 404 && /moved/.test(pl.err), '哪个号里都没有：404 moved', pl);
pl = await play('/私人/身份证.mkv');
ok(pl.status === 404, '新号里 /auto 以外的：放不出来', pl);

// 5. 外挂字幕
const ep = `${SEASON}/New.Show.S01E01.mkv`;
let sub = (await get('/api/subs?path=' + encodeURIComponent(ep))).body;
ok((sub.subs || []).some(x => /S01E01\.zh\.srt/.test(x.path || x.name || '')), '新号里的外挂字幕列得出来', sub);
const vtt = (await get('/api/subs/vtt?path=' + encodeURIComponent(`${SEASON}/New.Show.S01E01.zh.srt`))).body;
ok(/新号里的字幕/.test(String(vtt)), '字幕内容读得到', vtt);

// 6. 平常的轮次：片库本体照旧走增量，/auto 两边都列；新送到的一轮就有
put(B.team, '/auto/Just.Landed.2026.1080p.[auto-m603-r148].mkv', { age: 0 });
later(5 * 60_000); quiet();
await cron();
all = await paths();
ok(all.some(p => /Just\.Landed/.test(p)) && all.includes('/ram/Film.A.2020.1080p.mkv'), '下一轮：刚送到的有了，片库本体不受影响', all);
ok(B.own.calls.some(c => /^files\/list_folder \/auto/.test(c)) && B.team.calls.every(c => /^token|\/auto/.test(c)), '新号里只看 /auto', B.team.calls);

// 7. 新号一时连不上：手里的列表不变；自己号里的照样放；新号里的不说成「挪走了」
B.team.down = 1; later(5 * 60_000);
await cron();
ok((await paths()).length === all.length, '新号连不上：列表照旧', await paths());
later(4 * 3600_000);                                           // 手里的播放链接也过期
put(B.own, '/ram/Film.A.2020.1080p.mkv');
pl = await play('/auto/New.Film.2026.2160p.[auto-m601-r146].mkv');
ok(pl.status >= 500 && !/moved/.test(pl.err), '新号连不上时放它里面的：是「一时连不上」，不是「挪走了」', pl);
pl = await play(oldAuto.path_display);
ok(pl.status === 206, '新号连不上时放自己号里的：照放', pl);
B.team.down = 0;

// 8. 设置一时读不出来（R2 不行）：接着用手里那份，不当成「没交过」
R2.down = /lib-accounts/; later(5 * 60_000);
await cron();
ok((await paths()).length === all.length && (await paths()).some(p => /New\.Film/.test(p)), 'R2 读不出设置：/auto 照旧从新号读', await paths());
R2.down = null; later(60_000);

// 授权没了：说得出来（手里的令牌没过期也看得出来）；重新交一次就好
await admin('accounts');
B.team.dead = 1;
r = await admin('accounts');
ok(r.body.auto.broken === true, '授权刚被收回：手里的令牌还没过期，也看得出来', r.body);
later(4 * 3600_000 + 120_000);
r = await admin('accounts');
ok(r.body.auto.broken === true && r.body.autoFrom === TEAM, '授权被收回：broken，后台看到就重新接', r.body);
await cron();
ok((await paths()).some(p => /New\.Film/.test(p)), '授权没了的时候列表先不动（上一份）', await paths());
const h = (await get('/health')).body;
ok(/传输送达的 Dropbox/.test(h) && /❌/.test(h) && !/example\.com|Boss/.test(h), '自检页：说连不上，不写是谁的', String(h).slice(-900));
Object.assign(B.team, { dead: 0, rt: 'REFRESH-team2', tok: 'tok-team2' }); later(70_000);
r = await admin('accounts', { appKey: 'appT', appSecret: 'SECRET-team', refreshToken: 'REFRESH-team2', auto: true });
ok(r.status === 200 && r.body.auto.id === TEAM && r.body.auto.broken === false && r.body.list.length === 1 && r.body.autoOld.length === 0, '重新交一次（没说成员：用授权的那位管理员）：同一个号，好了', r.body);
ok(r.body.list[0].label === '传输' && r.body.list[0].team === true, '名字留着', r.body.list);
B.team.tokenDown = 1;
r = await admin('accounts', { appKey: 'appT', appSecret: 'SECRET-team', refreshToken: 'REFRESH-team2', auto: true });
ok(r.status === 503 && /过几分钟再试/.test(r.body.error) && !/重新授权/.test(r.body.error), 'Dropbox 换令牌那边一时不行：不说成授权坏了（后台会当成要人去弄的）', [r.status, r.body]);
B.team.tokenDown = 0;

// 9. 清理：/auto 里多余的那份在新号里删，自己号里同名的不动；还原也回到新号
const keep = put(B.own, '/ram/Dupe.Film.2021.2160p.WEB-DL.mkv', { size: 20 * GB, hash: 'same' });
const drop = put(B.team, '/auto/Dupe.Film.2021.1080p.WEB-DL.mkv', { size: 6 * GB });
put(B.own, '/auto/Dupe.Film.2021.1080p.WEB-DL.mkv', { size: 6 * GB });
later(5 * 60_000); await cron(); await get('/api/refresh', BEARER); await settle();
quiet();
r = await admin('clean', { movies: [{ keep: keep.path_display, drop: [drop.path_display] }] });
ok(r.status === 200 && r.body.deleted.length === 1 && B.team.deleted.length === 1 && !B.own.deleted.length && B.own.files.has(drop.path_lower), '清理：只删新号里那一份', [r.body, B.own.deleted]);
const undo = r.body.deleted[0]?.undo || [];
B.own.files.delete(drop.path_lower);
r = await admin('restore', { files: undo });
ok(r.body.restored.length === 1 && B.team.files.has(drop.path_lower), '还原：回到新号里', r.body);
r = await admin('restore', { files: [{ path: '/auto/Never.Was.2020.mkv' }] });
ok(r.body.failed.length === 1 && r.body.failed[0].error, '哪个号的回收站里都没有：说清楚', r.body);

// 10. 传输又换了一个号：跟过去；以前那个号里的还在
put(B.next, '/auto/Third.Home.2027.1080p.[auto-m700-r200].mkv');
later(70_000);
r = await admin('accounts', { appKey: 'appN', appSecret: 'SECRET-next', refreshToken: 'REFRESH-next', auto: true });
const NEXT = idOf('dbid:next');
ok(r.status === 200 && r.body.autoFrom === NEXT && r.body.autoOld.length === 1 && r.body.autoOld[0].id === TEAM && r.body.account.team === false, '传输又换号：跟过去，以前那个记着', r.body);
all = await paths();
ok(all.some(p => /Third\.Home/.test(p)) && all.some(p => /New\.Film/.test(p)) && all.includes(oldAuto.path_display), '三个号里的 /auto 都在', all);
pl = await play('/auto/New.Film.2026.2160p.[auto-m601-r146].mkv');
ok(pl.status === 206, '以前那个号里的照样放', pl);
const sp = (await admin('space')).body;
ok(sp.main.used === 40 && sp.main.total === 100 && sp.auto.id === NEXT && sp.old.length === 1 && sp.old[0].used === 700 && sp.old[0].total === 1000, '几个号各用了多少（团队的看整个团队）', sp);

// 10b. 清理（v25.38）：留下的那份只在以前送达过的号里 → 不删片库自己号里的（那个号的授权哪天没了，片子就彻底没了）；留在现在送达的号里、或者两份都在以前那个号里的照删
{
  const own2 = put(B.own, '/ram/Far.Copy.2020.1080p.WEB-DL.mkv', { size: 6 * GB }), far = put(B.team, '/auto/Far.Copy.2020.2160p.WEB-DL.mkv', { size: 20 * GB });
  const own3 = put(B.own, '/ram/Near.Copy.2020.1080p.WEB-DL.mkv', { size: 6 * GB }), near = put(B.next, '/auto/Near.Copy.2020.2160p.WEB-DL.mkv', { size: 20 * GB });
  const old1 = put(B.team, '/auto/Both.Old.2020.1080p.WEB-DL.mkv', { size: 6 * GB }), old2 = put(B.team, '/auto/Both.Old.2020.2160p.WEB-DL.mkv', { size: 20 * GB });
  later(5 * 60_000); await cron(); await get('/api/refresh', BEARER); await settle();
  r = await admin('clean', { movies: [[far, own2], [near, own3], [old2, old1]].map(([k, d]) => ({ keep: k.path_display, drop: [d.path_display] })) });
  const h = r.body.held.find(x => x.path === own2.path_display);
  ok(h && /以前送达过的 Dropbox（传输）里/.test(h.why) && h.month === 1 && B.own.files.has(own2.path_lower), '留下的那份在以前送达过的号里：不删自己号里的', r.body);
  ok(r.body.deleted.map(x => x.path).sort().join() === [old1.path_display, own3.path_display].sort().join(), '留在现在送达的号里、两份都在以前那个号里：照删', r.body);
  const G = '/auto/ram2/Far.Season.S01.2020.2160p.WEB-DL.[Full-3].[auto-tv605s1-r148]', D = '/ram2/Far.Season.S01.2020.1080p.WEB-DL.[Full-3].[auto-tv605s1-r149]', S = '/ram2/Far.Season.S01.2020.1080p.WEB.[Full-3].[auto-tv605s1-r151]';
  H.tmdb.shows.push({ id: 605, name: 'Far Season', original: 'Far Season', first: '2020-01-01', seasons: [{ n: 1, air: '2020-01-01', count: 3, eps: Array.from({ length: 3 }, () => ({ zh: 'x', en: 'x' })) }] });
  for (const i of [1, 2, 3]) { put(B.team, `${G}/Far.Season.S01E0${i}.2160p.WEB-DL.mkv`, { size: 6 * GB }); put(B.own, `${D}/Far.Season.S01E0${i}.1080p.WEB-DL.mkv`, { size: 2 * GB }); if (i < 3) put(B.own, `${S}/Far.Season.S01E0${i}.1080p.WEB.mkv`, { size: 2 * GB }); }
  later(5 * 60_000); await cron(); await get('/api/refresh', BEARER); await settle(); await series();
  r = await admin('clean', { dups: [{ keep: G, drop: [D] }] });
  ok(!r.body.deleted.length && /以前送达过的 Dropbox/.test(r.body.held[0]?.why || ''), '整季的也一样', r.body);
  for (const i of [1, 2, 3]) B.own.files.delete(`${D}/Far.Season.S01E0${i}.1080p.WEB-DL.mkv`.toLowerCase());
  later(5 * 60_000); await cron(); await get('/api/refresh', BEARER); await settle(); await series();
  r = await admin('clean', { seasons: [S] });
  ok(!r.body.deleted.length && /另有一份全的，可是留下的那份在以前送达过的 Dropbox/.test(r.body.held[0]?.why || ''), '缺集的那一季：全的那份在以前送达过的号里，也不删', r.body);
  for (const b of [B.own, B.team, B.next]) for (const k of [...b.files.keys()]) if (/far\.|near\.copy|both\.old/.test(k)) b.files.delete(k);
  B.own.deleted.length = 0; B.team.deleted.length = 0;
  later(70_000); await cron(); await get('/api/refresh', BEARER); await settle();
}

// 11. 以前那个号的授权没了：不挡着新片
B.team.dead = 1; later(4 * 3600_000 + 120_000);
put(B.next, '/auto/After.That.2027.1080p.[auto-m701-r201].mkv', { age: 0 });
await cron();
all = await paths();
ok(all.some(p => /After\.That/.test(p)) && !all.some(p => /New\.Film/.test(p)), '以前那个号授权没了：新片照样出来，那边的先看不到', all);
r = await admin('accounts');
ok(r.body.autoOld[0].broken === true && r.body.auto.broken === false, '说得出是哪个号没了', r.body.autoOld);
B.team.dead = 0;

// 12. 删号
ok((await admin('accounts/remove', { id: NEXT })).status === 400, '正在收片的号删不了');
r = await admin('accounts/remove', { id: TEAM });
ok(r.status === 200 && r.body.autoOld.length === 0 && r.body.list.length === 1, '以前那个号可以删', r.body);

// 13. 传输送达的就是片库自己的号：什么都不用接
Object.assign(B.own, { app: 'appO', sec: 'SECRET-own', rt: 'REFRESH-own' });
r = await admin('accounts', { appKey: 'appO', appSecret: 'SECRET-own', refreshToken: 'REFRESH-own', auto: true });
ok(r.status === 200 && r.body.auto === null && r.body.autoFrom === idOf('dbid:own') && r.body.active === 'env' && r.body.list.length === 1 && r.body.autoOld[0]?.id === NEXT, '传输换回片库自己的号：/auto 就在自己号里，不多记一个号', r.body);
all = await paths();
ok(all.includes(oldAuto.path_display) && all.some(p => /Third\.Home/.test(p)), '自己号里的有，以前那个号里的也还在', all);

// 14. 手动改回来；没有的号不认
r = await admin('accounts/auto', { id: 'dbx-nope' });
ok(r.status === 404, '没有这个号：404', r.body);
r = await admin('accounts/auto', { id: NEXT });
ok(r.status === 200 && r.body.auto.id === NEXT && r.body.autoOld.length === 0, '手动指过去', r.body);

// 14a. 交过来的时候 R2 出了一次错：读不出来、写不进去都不能把别的号抹掉，也不能回「好了」
const saved = () => JSON.parse(R2.m.get('lib-accounts.json').body);
const hand = { appKey: 'appT', appSecret: 'SECRET-team', refreshToken: 'REFRESH-team2', auto: true };
for (let k = 1; k <= 6; k++) {
  let n = 0;
  later(k % 2 ? 1000 : 40_000);
  R2.failNext = key => key === 'lib-accounts.json' && ++n === k;
  await admin('accounts', hand);
  R2.failNext = null;
  if (!saved().list.some(x => x.id === NEXT)) { ok(false, `第 ${k} 次读 R2 出错：别的号还在`, saved().list.map(x => x.id)); break; }
  if (k === 6) ok(true, 'R2 哪一次读不出来都不抹掉别的号');
}
await admin('accounts/auto', { id: NEXT });
R2.noPut = /lib-accounts\.json/;
r = await admin('accounts', hand);
R2.noPut = null;
ok(r.status >= 500 && saved().auto === NEXT, '写不进去：不回「好了」，还是原来那个号', r.body);
r = await admin('accounts', hand);
ok(r.status === 200 && r.body.auto.id === TEAM && r.body.autoOld.some(x => x.id === NEXT), '再交一次就好', r.body);

// 14b. 以前那个号被停了（令牌还换得到，问什么都 401）：不挡着新片；片子从 /auto 挪进了片库，照它的 id 放得出来
later(70_000);
put(B.team, '/auto/While.Old.Stopped.2027.1080p.[auto-m702-r202].mkv', { age: 0 });
B.next.hook = () => new Response('{"error_summary":"user_suspended/.."}', { status: 401 });
await cron();
all = await paths();
ok(all.some(p => /While\.Old/.test(p)), '以前那个号被停了：新片照样出来', all);
B.next.hook = null; B.next.dead = 1; B.own.rt = null;
const left = B.own.files.get(oldAuto.path_lower);
later(70_000); await cron();
ok((await play(oldAuto.path_display)).status === 206, '（先放一次，记下它的 id）');
B.own.files.delete(oldAuto.path_lower);
B.own.files.set('/ram/left.over.2019.mkv', { ...left, path_display: '/ram/Left.Over.2019.mkv', path_lower: '/ram/left.over.2019.mkv' });
later(4 * 3600_000 + 120_000);
pl = await play(oldAuto.path_display);
ok(pl.status === 206, '片子挪走了、以前那个号又没了授权：照 id 放得出来（继续观看里存的是老路径）', pl);
pl = await play('/auto/Never.Existed.2001.mkv');
ok(pl.status === 404 && /moved/.test(pl.err), '哪儿都没有的：还是 404 moved，不是 503', pl);
B.own.files.delete('/ram/left.over.2019.mkv'); B.own.files.set(oldAuto.path_lower, left); B.next.dead = 0;

// 14c. 同一季在两个号的 /auto 里都有：删之前没看清在哪个号里，就不删（文件夹没有版本号可核对，删错了找不回特别篇）
H.tmdb.shows.push({ id: 604, name: 'Two Homes', original: 'Two Homes', first: '2020-01-01', seasons: [{ n: 1, air: '2020-01-01', count: 3, eps: Array.from({ length: 3 }, () => ({ zh: 'x', en: 'x' })) }] });
const good = '/ram2/Two.Homes.S01.2020.2160p.WEB-DL.[Full-3].[auto-tv604s1-r147]', dup = '/auto/ram2/Two.Homes.S01.2020.1080p.WEB-DL.[Full-3].[auto-tv604s1-r150]';
for (const i of [1, 2, 3]) {
  put(B.own, `${good}/Two.Homes.S01E0${i}.2160p.WEB-DL.mkv`, { size: 6 * GB });
  put(B.team, `${dup}/Two.Homes.S01E0${i}.1080p.WEB-DL.mkv`, { size: 2 * GB });
  put(B.own, `${dup}/Two.Homes.S01E0${i}.1080p.WEB-DL.mkv`, { size: 2 * GB });
}
put(B.own, `${dup}/Specials/Two.Homes.S00E01.Only.Here.1080p.mkv`, { size: 2 * GB });
later(5 * 60_000); await cron(); await get('/api/refresh', BEARER); await settle(); await series();
for (let k = 1; k <= 5; k++) {
  let asks = 0;
  B.team.hook = (ep, p) => ep === 'files/get_metadata' && p === dup.toLowerCase() && ++asks >= k ? new Response('{"error_summary":"internal_error/"}', { status: 500 }) : null;
  r = await admin('clean', { dups: [{ keep: good, drop: [dup] }] });
  B.team.hook = null;
  if (B.own.deleted.some(x => x.includes('two.homes'))) break;
}
ok(!B.own.deleted.some(x => x.includes('two.homes')), '现在送达的号那一下没答上来：不去删片库自己号里同名的那一季', [B.own.deleted, r.body]);
r = await admin('clean', { dups: [{ keep: good, drop: [dup] }] });
ok(r.status === 200 && !B.own.deleted.some(x => x.includes('two.homes')) && (B.team.deleted.some(x => x.includes('two.homes')) || r.body.held?.length > 0 || !r.body.deleted?.length), '答得上来时：只动现在送达的那个号里的', [B.team.deleted, r.body]);
for (const b of [B.own, B.team]) for (const k of [...b.files.keys()]) if (k.includes('two.homes')) b.files.delete(k);
await admin('accounts/auto', { id: NEXT }); await admin('accounts/remove', { id: TEAM });
later(70_000); await cron();

// 15. 口令不对一律不认；片库自己换成团队的号也读得了（带着成员）
const no = await H.worker.fetch(new Request('https://w.test/api/admin/lib/accounts', { method: 'POST', body: '{}' }), H.env, H.ctx);
ok(no.status === 401, '没带后台口令：401');
r = await admin('accounts', { appKey: 'appT', appSecret: 'SECRET-team', refreshToken: 'REFRESH-team2', member: 'boss@example.com' });
put(B.team, '/films/Team.Own.2022.mkv');
r = await admin('accounts/use', { id: TEAM, main: '/films', tv: '/auto/ram2' });
ok(r.status === 200 && r.body.active === TEAM, '片库自己也能用团队的号', r.body);
later(70_000); await get('/api/refresh', BEARER); await settle();
all = await paths();
ok(all.includes('/films/Team.Own.2022.mkv') && all.some(p => /Third\.Home/.test(p)), '本体从团队号里列（带着成员的身份）', all);
pl = await play('/films/Team.Own.2022.mkv');
ok(pl.status === 206, '也放得出来', pl);
ok(!logs.some(l => /SECRET|REFRESH/.test(l)), '从头到尾日志里没有凭据');

console.error = real;
console.log(fail ? `✗ ${fail} 项没过，${pass} 项通过` : `✓ /auto 跟着传输走 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
