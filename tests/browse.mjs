// 服务器的页面（ios/Cuven/External/ExternalBrowse.swift）：榜单那样拼出来的库点开时换成真的那一部、没写编号的影片补封面和字标；
// 存在这台设备上的那几排（ExternalPages.swift），和「快速添加」：影片列表交给云端、从云端拉（ExternalPool.swift）。
// App 自己的 ExternalStore 对着这里假的 Emby、假的片库服务、假的云端走一遍，步骤在 tools/typecheck/src/browse.swift、pool.swift
// 先编：bash tools/typecheck/check.sh；再 node tests/browse.mjs（APP=<编出来的 app>）
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const APP = process.env.APP || '/tmp/cuven-typecheck/app';
if (!fs.existsSync(APP)) { console.log('browse: 还没编（bash tools/typecheck/check.sh），跳过'); process.exit(0); }
const S = { fail: '', search: '', picks: '', list: '', new: '' };
let asked = [];
const send = (r, code, v) => { r.writeHead(code, { 'content-type': 'application/json' }); r.end(JSON.stringify(v)); };
const read = q => new Promise(done => { let b = ''; q.on('data', d => { b += d; }).on('end', () => done(b)); });
const item = (Id, Type, Name, year, more = {}) => ({ Id, Type, Name, ProductionYear: year, DateCreated: '2026-01-01T00:00:00Z', ImageTags: { Primary: 'x' }, ...more });
const file = Id => ({ MediaSources: [{ Id, Container: 'mkv', Path: `/${Id}.mkv`, Size: 5e9 }] });
// 前两个库是榜单：问它要哪一部都只回自己那几条，按编号问（除了 w3）却没有
const lists = {
  v: [item('v1', 'Series', '剧一', 2026), item('v2', 'Series', '剧二', 2026), item('v3', 'Series', '剧三', 2025), item('v4', 'Series', '剧四', 2026)],
  w: [item('w1', 'Movie', '片一', 2024), item('w2', 'Movie', '片二', 2023), item('w3', 'Movie', '片三', 2022, { ProviderIds: { Tmdb: '303' }, Studios: [{ Name: '某厂', Id: 77 }], People: [{ Name: '某导演', Id: '88', Type: 'Director' }], ...file('w3') })],
  t: [item('r1', 'Series', '剧一', 2026)], m: [item('m1', 'Movie', '片一', 2024, file('m1'))],
};
const real = [...lists.t, ...lists.m, lists.w[2]];
const page = l => ({ Items: l, TotalRecordCount: l.length });
const season = (Id, of) => page([{ Id, Type: 'Season', Name: '第 1 季', IndexNumber: 1, SeriesId: of, ChildCount: 2, RecursiveItemCount: 2 }]);
const emby = http.createServer(async (q, r) => {
  const u = new URL(q.url, 'http://x'), p = u.pathname, a = k => u.searchParams.get(k) ?? '';
  await read(q);
  if (p === '/emby/System/Info/Public') return send(r, 200, { ServerName: 'NAS', Version: '4.10.3.0', Id: 'E1' });
  const user = { Id: 'u', Name: 'me', Configuration: { MyMediaExcludes: [] }, Policy: { EnableMediaPlayback: true, EnableContentDownloading: true } };
  if (p === '/emby/Users/AuthenticateByName') return send(r, 200, { User: user, AccessToken: 't0' });
  if (p === '/emby/Users/u') return send(r, 200, user);
  if (p.endsWith('/Views')) return send(r, 200, page([['v', '热门剧', 'tvshows'], ['w', '热门电影', 'movies'], ['t', '剧集', 'tvshows'], ['m', '电影', 'movies']]
    .map(([Id, Name, CollectionType]) => ({ Id, Name, CollectionType, Type: 'CollectionFolder' }))));
  const seasons = /\/Shows\/([^/]+)\/Seasons$/.exec(p)?.[1], episodes = /\/Shows\/([^/]+)\/Episodes$/.exec(p)?.[1];
  if (seasons) return ['r1', 'v3'].includes(seasons) ? send(r, 200, season('s-' + seasons, seasons)) : send(r, 404, {});
  if (episodes) return send(r, 200, page([1, 2].map(n => item(`e${n}-${episodes}`, 'Episode', `第 ${n} 集`, 2026, { IndexNumber: n, ParentIndexNumber: 1, SeriesId: episodes, SeasonId: 's-' + episodes, ...file(`e${n}`) }))));
  if (p.endsWith('/Items/Latest')) return send(r, 200, []);
  if (p === '/emby/Movies/Recommendations') {
    if (S.picks === '503') return send(r, 503, {});
    asked.push('推荐'); if (S.picks === '0') return send(r, 200, []);
    return send(r, 200, [{ RecommendationType: 'SimilarToRecentlyPlayed', BaselineItemName: '片甲', Items: [1, 2, 3].map(n => item(`y${n}`, 'Movie', `像${n}`, 2020)) }]); }
  if (p === '/emby/Users/u/HomeSections') return send(r, 200, [{ Id: 'ab'.repeat(16), SectionType: 'items', CustomName: '周末看' }, { Id: 'latestmedia_m', SectionType: 'latestmedia', ParentId: 'm', Name: '最新电影' }]);
  if (p.startsWith('/emby/Users/u/Sections/')) return send(r, 200, page(+a('StartIndex') ? [] : [lists.w[2], lists.m[0]]));
  if (p.endsWith('/Items')) {
    if (a('SortBy') === 'Random') asked.push(`随机 ${a('IncludeItemTypes')} ${a('ParentId')}`);
    if (a('SortBy') === 'Random' && !a('ParentId')) return send(r, 200, page([real[1]]));
    if (a('IncludeItemTypes') === 'Playlist') return send(r, 200, page([{ Id: 'pl', Type: 'Playlist', Name: '片单' }]));
    if (a('ParentId') === 'pl') return send(r, 200, page([lists.m[0]]));
    const kinds = a('IncludeItemTypes').split(','), of = l => page(l.filter(i => !a('IncludeItemTypes') || kinds.includes(i.Type)));
    if (a('SearchTerm') && S.search) return send(r, +S.search, {});
    if (a('Ids')) return send(r, 200, of(real.filter(i => a('Ids').split(',').includes(i.Id))));
    if (a('ParentId') && S.list) return send(r, +S.list, {});
    if (a('ParentId')) { const l = [...a('ParentId') === 'm' && S.new ? [item('m9', 'Movie', '刚到的', 2026, { DateCreated: '2026-05-01T00:00:00Z' })] : [], ...lists[a('ParentId')] ?? []]; return send(r, 200, of(a('SearchTerm') && ['t', 'm'].includes(a('ParentId')) ? l.filter(i => i.Name.includes(a('SearchTerm'))) : l)); }
    if (a('AnyProviderIdEquals')) return send(r, 200, of(real.filter(i => a('AnyProviderIdEquals').split(',').includes('tmdb.' + i.ProviderIds?.Tmdb))));
    // 整台一起：最新的（榜单里的不在），搜的
    return send(r, 200, of(a('SearchTerm') ? real.filter(i => i.Name.includes(a('SearchTerm'))) : []));
  }
  send(r, 404, {});
});
// 片库服务：按片名认、按编号给；剧二没有字标。字标头 fail 回回 503
const known = { '剧一': [101, 'tv'], '剧二': [102, 'tv'], '剧三': [103, 'tv'], '片一': [201, 'movie'], '片二': [202, 'movie'] };
const meta = (id, type, whole) => ({ id, type, title: 'TMDB ' + id, overview: 'TMDB 的简介', year: '2026', poster: `/p${id}.jpg`,
  ...whole ? { posterClean: `/c${id}.jpg`, logoChecked: true, ...id === 102 ? {} : { logo: `/l${id}.png` } } : {} });
const stream = http.createServer(async (q, r) => {
  const b = await read(q);
  if (new URL(q.url, 'http://x').pathname !== '/api/tmdb-batch') return send(r, 404, {});
  const out = { __match: 2, __byId: 1 }, l = JSON.parse(b).queries;
  asked.push(...l.map(x => x.name ?? `${x.type}:${x.id}${x.logo ? ' logo' : ''}`));
  if (l.some(x => x.logo) && +S.fail > 0) { S.fail = String(+S.fail - 1); return send(r, 503, {}); }
  for (const x of l) {
    if (x.name) { const k = known[x.name.split(' (')[0]]; out[x.name] = k ? meta(...k) : null; } else out[`${x.type}:${x.id}`] = meta(x.id, x.type, x.logo);
  }
  send(r, 200, out);
});

// ── 第二台、第三台 Emby：看「快速添加」。每次问了什么都记着；hold 着的先不回话，down 的一概 502 ──
const P = { hold: '', down: '', pool: '', no: '' }, tail = (n, f) => Array.from({ length: n }, (_, i) => f(i)), day = n => new Date(Date.UTC(2026, 10, 30) - n * 86400e3).toISOString().replace('Z', '0000Z');
const film = (Id, Name, year, more = {}) => ({ Id, Type: 'Movie', Name, ProductionYear: year, ImageTags: { Primary: 'p' + Id, Logo: 'g' + Id }, BackdropImageTags: ['b' + Id], Container: 'mkv', Path: `/mnt/secret/${Name}.2160p.mkv`,
  CommunityRating: 8.1, RunTimeTicks: 72e9, Genres: ['Action'], UserData: { Played: true, PlaybackPositionTicks: 4242e7, IsFavorite: true }, ...more });
const show = (Id, Name, year, more = {}) => ({ ...film(Id, Name, year), Type: 'Series', Path: `/mnt/secret/${Name}`, ...more });
const two = {
  id: 'E2', views: [['100', '电影', 'movies'], ['200', '剧集', 'tvshows'], ['300', '家里的录像', 'homevideos'], ['400', '演唱会', 'musicvideos'], ['500', '合集', 'boxsets'], ['600', '纪录片', 'movies'], ['700', '杂的', ''], ['800', '藏着的', 'movies']],
  100: tail(90, i => film(String(5000 + i * 7), `影片${i}`, 2000 + i % 20, { DateCreated: day(i), ProviderIds: { Tmdb: String(10000 + i) } })),
  200: [show('61', '剧一', 2026, { DateCreated: day(1) }), show('62', '没人认得的剧', 2020, { DateCreated: day(2) }), show('63', '写了编号的剧', 2019, { DateCreated: day(3), ProviderIds: { Tmdb: '777' } })],
  300: [film('71', '宝宝一岁', undefined, { Type: 'Video', DateCreated: day(1) })], 400: [film('72', '某某演唱会', 2020, { Type: 'MusicVideo', DateCreated: day(1) })],
  500: [{ Id: '73', Type: 'BoxSet', Name: '某系列', ImageTags: {} }],
  600: tail(70, i => film(String(9000 - i), `纪录${i}`, 2010, { DateCreated: day(i), ProviderIds: { Tmdb: String(30000 + i) } })),
  700: [film('81', '杂一', 2011, { DateCreated: day(1), ProviderIds: { Tmdb: '40001' } }), show('82', '杂二', 2012, { DateCreated: day(2), ProviderIds: { Tmdb: '40002' } })],
  800: [film('91', '藏一', 2011, { DateCreated: day(1), ProviderIds: { Tmdb: '50001' } })],
};
// 只是样子像 Emby 的那种（真有这样的服务器）：Fields 不理，列表里没有编号、日期、字标；库的编号是 32 位十六进制，条目的是数字；Ids 不理，回一条不相干的
const L1 = 'f137a2dd21bbc1b99aa5c0f6bf02a805', L2 = 'a656b907eb3a73532e40e44b968d0225';
const odd = { id: 'E3', odd: true, views: [[L1, '热门电影', 'movies'], [L2, '连载剧集', 'tvshows']], [L2]: ['剧二', '剧三', '没名堂'].map((n, i) => show(String(800 + i), n, 2026 - i)), [L1]: ['片一', '片二', '谁也不认得'].map((n, i) => film(String(700 + i), n, 2024 - i, { ProviderIds: { Tmdb: String(900 + i) }, DateCreated: day(i) })) };
let calls = [], held = [];
const lean = i => ({ Id: i.Id, Type: i.Type, Name: i.Name, ProductionYear: i.ProductionYear, ImageTags: { Primary: 'x' } });
const nas = data => http.createServer(async (q, r) => {
  const u = new URL(q.url, 'http://x'), p = u.pathname, a = k => u.searchParams.get(k) ?? '', body = await read(q), kinds = a('IncludeItemTypes').split(',');
  if (p === '/emby/System/Info/Public') return send(r, 200, { ServerName: '某某的 NAS', Version: '4.9.1.0', Id: data.id });
  const user = { Id: 'user-7', Name: 'xiaoming', Configuration: { MyMediaExcludes: [] }, Policy: { EnableMediaPlayback: true } };
  if (p === '/emby/Users/AuthenticateByName') return JSON.parse(body).Pw === 'hunter2' ? send(r, 200, { User: user, AccessToken: 'tok-secret' }) : send(r, 401, '');
  if (q.headers['x-emby-token'] !== 'tok-secret') return send(r, 401, '');
  const parent = a('ParentId');
  calls.push(p.endsWith('/Views') ? 'views' : parent ? `${parent} ${a('StartIndex') || 0}+${a('Limit')}` : p.replace('/emby', ''));
  if (P.down) return send(r, 502, '');
  if (p === '/emby/Users/user-7') return send(r, 200, user);
  if (p.endsWith('/Views')) return send(r, 200, page(data.views.filter(v => !P.no.split(',').includes(v[0])).map(([Id, Name, CollectionType]) => ({ Id, Name, ...(CollectionType ? { CollectionType } : {}), Type: 'CollectionFolder' }))));
  const one = /\/Items\/([^/]+)$/.exec(p)?.[1], all = Object.values(data).filter(Array.isArray).flat().filter(i => i.Id);
  if (one && one !== 'Latest') return all.some(i => i.Id === one) ? send(r, 200, all.find(i => i.Id === one)) : send(r, 404, '');
  if (!p.endsWith('/Items')) return send(r, 200, []);
  if (a('Ids')) return send(r, 200, page(data.odd ? [show('999', ' ', 2000)] : all.filter(i => a('Ids').split(',').includes(i.Id))));
  let l = parent ? data[parent] ?? [] : [];
  if (a('IncludeItemTypes')) l = l.filter(i => kinds.includes(i.Type));
  l = l.slice(+a('StartIndex') || 0).slice(0, +a('Limit') || 100).map(i => data.odd ? lean(i) : i);
  const say = () => send(r, 200, page(l));
  if (P.hold && parent) held.push(say); else say();
});

// ── 假的云端：保管处记下同意、服务器；池里的影片列表照说好的写法读、写（和 App 那边各写各的）──
const sha = l => crypto.createHash('sha256').update(l.slice(0, 60).join(',')).digest('hex').slice(0, 8);
function unpack(text) {
  const b = Buffer.from(text, 'base64url');
  let at = 0;
  const num = () => { let n = 0, m = 1; for (;;) { const x = b[at++]; if (x === undefined) throw Error('短了'); n += (x & 127) * m; if (x < 128) return n; m *= 128; } };
  const take = n => { const x = b.subarray(at, at += n); if (x.length < n) throw Error('短了'); return x; };
  if (/[^A-Za-z0-9_-]/.test(text) || take(1)[0] !== 1) throw Error('不是这种写法');
  const n = num(), how = take(1)[0], out = [];
  if (n > 300) throw Error('太多');
  for (let i = 0, last = 0; i < n; i++) {
    if (how === 0) { const z = num(); last += z % 2 ? -(z + 1) / 2 : z / 2; out.push({ id: String(last) }); }
    else if (how === 1) out.push({ id: take(16).toString('hex') });
    else out.push({ id: take(num()).toString('latin1') });
  }
  if (new Set(out.map(i => i.id)).size !== n || out.some(i => !/^[A-Za-z0-9-]{1,64}$/.test(i.id))) throw Error('编号不对');
  const bits = () => { const x = take(Math.ceil(n / 8)); return i => x[i >> 3] >> (i & 7) & 1; };
  const kind = bits(); out.forEach((i, k) => { i.show = kind(k); }); for (const i of out) i.tmdb = num();
  const named = bits(); out.forEach((i, k) => { i.byName = named(k); if (i.byName && !i.tmdb) throw Error('没有编号却说是认出来的'); });
  for (const i of out) if (!i.tmdb) { i.year = num(); i.poster = take(1)[0]; const k = num(); if (k < 1 || k > 600) throw Error('片名'); i.title = new TextDecoder('utf-8', { fatal: true }).decode(take(k)); }
  if (at !== b.length) throw Error('多出来的');
  return out;
}
function pack(l) {
  const out = [1], num = n => { while (n > 127) { out.push(n % 128 + 128); n = Math.floor(n / 128); } out.push(n); }, bits = f => { for (let i = 0; i < l.length; i += 8) out.push(l.slice(i, i + 8).reduce((x, v, k) => x + (f(v) ? 1 << k : 0), 0)); };
  num(l.length); out.push(0);
  let last = 0;
  for (const i of l) { const d = +i.id - last; num(d < 0 ? -d * 2 - 1 : d * 2); last = +i.id; }
  bits(i => i.show); for (const i of l) num(i.tmdb || 0);
  bits(i => i.byName);
  for (const i of l) if (!i.tmdb) { const t = Buffer.from(i.title); num(i.year || 0); out.push(i.poster ? 1 : 0); num(t.length); out.push(...t); }
  return Buffer.from(out).toString('base64url');
}
let cloudLog = [], told = {}, vault = {}, pools = {};
const cloud = http.createServer(async (q, r) => {
  const raw = await read(q), u = new URL(q.url, 'http://x'), p = u.pathname, who = q.headers['x-user'], b = raw ? JSON.parse(raw) : {}, now = Date.now(), mine = vault[who] ??= {};
  cloudLog.push({ user: who, method: q.method, path: q.url, body: raw });
  if (p === '/v1/servers') {
    if (q.method === 'PUT') { told[who] = b.consent; return send(r, 200, { ok: true }); }
    if (q.method === 'DELETE') { delete told[who]; vault[who] = {}; return send(r, 200, { ok: true, withdrawn: now }); }
    const all = u.searchParams.has('secrets');
    return send(r, 200, { consent: told[who] ?? null, withdrawn: null, servers: Object.entries(mine).map(([id, s]) => ({ ...(all ? s : { kind: s.kind, name: s.name, updated: s.updated }), id, token: undefined })), removed: {} });
  }
  const id = /^\/v1\/servers\/([0-9a-f]{8})$/.exec(p)?.[1];
  if (id) { if (q.method === 'PUT') mine[id] = b; else delete mine[id]; return send(r, 200, { ok: true }); }
  if (!p.startsWith('/v1/pool/')) return send(r, 204, {});
  if (P.pool === 'none') return q.socket.destroy();
  if (P.pool === 'junk') { r.writeHead(200); return r.end('<html>什么都不是</html>'); }
  const why = { 404: 'not_found', 503: 'cloud_unavailable', 422: 'pool_unreachable', 429: 'rate_limited', 400: 'bad_pool', 403: 'pool_restricted' }[P.pool];
  if (why) return send(r, +P.pool, { error: why });
  if (told[who]?.version !== 2) return send(r, 403, { error: 'consent_required' });
  const s = b.server?.id ? mine[b.server.id] : b.server ?? mine[p.slice(9)], key = s && `${s.kind}|${s.serverId}|${new URL(s.base).host}`, pool = pools[key] ??= {}, data = { E2: two, E3: odd }[s?.serverId];
  const seen = () => data.views.filter(v => ['movies', 'tvshows', ''].includes(v[2]) && !P.no.split(',').includes(v[0]));
  const what = () => send(r, 200, { libraries: Object.fromEntries(Object.entries(pool).map(([k, l]) => [k, { at: l.at, n: l.items.length, top: sha(l.items.map(i => i.id)) }])) });
  if (p === '/v1/pool/find') return send(r, 200, { found: Object.keys(pool).length > 0 });
  if (p === '/v1/pool/open') {
    if (!b.server.id && b.server.token !== 'tok-secret') return send(r, 422, { error: 'pool_refused' });
    if (!Object.keys(pool).length) return send(r, 404, { error: 'pool_empty' });
    return send(r, 200, { libraries: seen().map(([k, name, type]) => ({ id: k, name, type: type || 'mixed', ...(pool[k] ? { at: pool[k].at, list: pack(pool[k].items) } : {}) })) });
  }
  if (q.method === 'PUT') {
    if (raw.length > 200 * 1024 || b.libraries.length > 40) return send(r, 400, { error: 'bad_pool' });
    try {
      for (const l of b.libraries) {
        if (Object.keys(l).sort().join() !== 'end,id,list') throw Error('多了少了哪一样');
        if (!seen().some(v => v[0] === l.id)) continue;
        const items = unpack(l.list), old = l.end ? [] : pool[l.id]?.items ?? [], fresh = new Set(items.map(i => i.id)), last = old.findLastIndex(i => fresh.has(i.id));
        pool[l.id] = { end: l.end, at: now, items: [...items, ...old.slice(last + 1)].slice(0, 300) };
      }
    } catch (e) { return send(r, 400, { error: 'bad_pool', message: e.message }); }
  }
  what();
});
// 改样子、看记下了什么：/ 是上面那一台的；/pool 改这几台的，回来的是问过服务器什么、问过片库服务什么、来过云端什么；/list 看池里有什么；/add 服务器上新来了一部
const control = http.createServer((q, r) => {
  const u = new URL(q.url, 'http://x'), a = k => u.searchParams.get(k);
  if (u.pathname === '/') { for (const [k, v] of u.searchParams) S[k] = v; const l = asked; asked = []; return send(r, 200, l); }
  if (u.pathname === '/pool') {
    for (const [k, v] of u.searchParams) P[k] = v;
    if (!P.hold) { for (const f of held) f(); held = []; }
    const l = { calls, asked, cloud: cloudLog.map(c => `${c.user} ${c.method} ${c.path}`), bodies: cloudLog.filter(c => c.path.startsWith('/v1/pool/')).map(c => c.body).join('\n') };
    [calls, asked, cloudLog] = [[], [], []];
    return send(r, 200, l);
  }
  if (u.pathname === '/add') { const l = (a('to') === 'E3' ? odd : two)[a('lib')]; if (a('gone')) l.splice(l.findIndex(i => i.Id === a('gone')), 1); if (a('id')) l.unshift(film(a('id'), a('name'), 2026, { DateCreated: day(-1), ProviderIds: { Tmdb: a('tmdb') } })); return send(r, 200, l.length); }
  if (u.pathname === '/told') { for (const t of Object.values(told)) t.version = +a('version'); return send(r, 200, {}); }
  const x = Object.entries(pools).find(([k]) => k.includes(`|${a('id')}|`))?.[1] ?? {};
  send(r, 200, Object.fromEntries(Object.entries(x).map(([k, l]) => [k, { end: l.end, items: l.items.map(i => `${i.show ? '剧' : '影'} ${i.id} ${i.tmdb}${i.byName ? '~' : ''}${i.title ? ` ${i.title} ${i.year} ${i.poster}` : ''}`) }])));
});
// 说好的那一份（4 条）照后台的写法写一遍，App 那边要一字不差
const sample = [{ id: '1204', tmdb: 27205 }, { id: '1198', show: 1, tmdb: 101, byName: 1 }, { id: '990017', title: 'Film é' }, { id: '12', tmdb: 550 }];
const VECTOR = JSON.stringify([pack(sample), sha(sample.map(i => i.id))]);
const up = s => new Promise(r => s.listen(0, '127.0.0.1', () => r(`http://127.0.0.1:${s.address().port}`)));
const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-browse-')), env = { ...process.env, HOME, NO_PROXY: '*', no_proxy: '*', EMBY: await up(emby), STREAM: await up(stream), BROWSE: await up(control),
  EMBY2: await up(nas(two)), EMBY3: await up(nas(odd)), CLOUD: await up(cloud), VECTOR };
for (const k of ['http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY']) delete env[k];
const p = spawn(APP, [], { env, stdio: 'inherit' }), late = setTimeout(() => { console.log('✗ 三分钟还没走完'); p.kill('SIGKILL'); }, 180000);
p.on('exit', code => { clearTimeout(late); fs.rmSync(HOME, { recursive: true, force: true }); process.exit(code === 0 ? 0 : 1); });
