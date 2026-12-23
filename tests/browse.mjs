// 服务器的页面（ios/Cuven/External/ExternalBrowse.swift）：榜单那样拼出来的库点开时换成真的那一部、没写编号的影片补封面和字标。
// App 自己的 ExternalStore 对着这里假的 Emby 和假的片库服务走一遍，步骤在 tools/typecheck/src/browse.swift
// 先编：bash tools/typecheck/check.sh；再 node tests/browse.mjs（APP=<编出来的 app>）
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const APP = process.env.APP || '/tmp/cuven-typecheck/app';
if (!fs.existsSync(APP)) { console.log('browse: 还没编（bash tools/typecheck/check.sh），跳过'); process.exit(0); }
const S = { fail: '', search: '' };
let asked = [];
const send = (r, code, v) => { r.writeHead(code, { 'content-type': 'application/json' }); r.end(JSON.stringify(v)); };
const read = q => new Promise(done => { let b = ''; q.on('data', d => { b += d; }).on('end', () => done(b)); });
const item = (Id, Type, Name, year, more = {}) => ({ Id, Type, Name, ProductionYear: year, DateCreated: '2026-01-01T00:00:00Z', ImageTags: { Primary: 'x' }, ...more });
const file = Id => ({ MediaSources: [{ Id, Container: 'mkv', Path: `/${Id}.mkv`, Size: 5e9 }] });
// 前两个库是榜单：问它要哪一部都只回自己那几条，按编号问（除了 w3）却没有
const lists = {
  v: [item('v1', 'Series', '剧一', 2026), item('v2', 'Series', '剧二', 2026), item('v3', 'Series', '剧三', 2025), item('v4', 'Series', '剧四', 2026)],
  w: [item('w1', 'Movie', '片一', 2024), item('w2', 'Movie', '片二', 2023), item('w3', 'Movie', '片三', 2022, { ProviderIds: { Tmdb: '303' }, ...file('w3') })],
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
  if (p.endsWith('/Items')) {
    const kinds = a('IncludeItemTypes').split(','), of = l => page(l.filter(i => !a('IncludeItemTypes') || kinds.includes(i.Type)));
    if (a('SearchTerm') && S.search) return send(r, +S.search, {});
    if (a('Ids')) return send(r, 200, of(real.filter(i => a('Ids').split(',').includes(i.Id))));
    if (a('ParentId')) { const l = lists[a('ParentId')] ?? []; return send(r, 200, of(a('SearchTerm') && ['t', 'm'].includes(a('ParentId')) ? l.filter(i => i.Name.includes(a('SearchTerm'))) : l)); }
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
const control = http.createServer((q, r) => { for (const [k, v] of new URL(q.url, 'http://x').searchParams) S[k] = v; const l = asked; asked = []; send(r, 200, l); });
const up = s => new Promise(r => s.listen(0, '127.0.0.1', () => r(`http://127.0.0.1:${s.address().port}`)));
const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-browse-')), env = { ...process.env, HOME, NO_PROXY: '*', no_proxy: '*', EMBY: await up(emby), STREAM: await up(stream), BROWSE: await up(control) };
for (const k of ['http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY']) delete env[k];
const p = spawn(APP, [], { env, stdio: 'inherit' }), late = setTimeout(() => { console.log('✗ 一分半还没走完'); p.kill('SIGKILL'); }, 90000);
p.on('exit', code => { clearTimeout(late); fs.rmSync(HOME, { recursive: true, force: true }); process.exit(code === 0 ? 0 : 1); });
