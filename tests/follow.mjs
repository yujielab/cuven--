// 追剧：看到头的剧来了下一集，说一声、回到「继续观看」（ios/Cuven/Core/NewEpisodes.swift、External/ExternalStore+Follow.swift）。
// App 自己的 ExternalStore、AppModel 对着这里假的 Emby / Jellyfin、假的片库服务走一遍，步骤在 tools/typecheck/src/follow.swift
// 先编：bash tools/typecheck/check.sh；再 node tests/follow.mjs（APP=<编出来的 app>；KIND=emby 只走一种）
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const APP = process.env.APP || '/tmp/cuven-typecheck/app';
if (!fs.existsSync(APP)) { console.log('follow: 还没编（bash tools/typecheck/check.sh），跳过'); process.exit(0); }
const DAY = 86400e3, iso = t => new Date(t).toISOString().replace(/\.\d+Z$/, '.1234567Z');
const send = (r, code, v) => { r.writeHead(code, { 'content-type': 'application/json' }); r.end(JSON.stringify(v)); };
const read = q => new Promise(done => { let b = ''; q.on('data', d => { b += d; }).on('end', () => done(b)); });
const listen = s => new Promise(done => s.listen(0, '127.0.0.1', () => done(`http://127.0.0.1:${s.address().port}`)));

async function run(kind) {
  let asked = [], fail = '', slow = false, own = {};
  const all = [], old = Date.now() - 60 * DAY;
  // 服务器的时间只比到秒：一件事往后拨 10 秒，从一小时以前起
  let clock = Date.now() - 3600e3;
  const tick = () => (clock += 10e3);
  const put = (show, season, n, added) => all.push({ id: `${show}-${season}-${n}`, show, season, n, added, at: 0 });
  // 甲、丁、己看到头了，乙、丙还有没看的，戊看到头是一百多天以前
  for (const [show, have, seen, ago] of [['甲', 5, 5, 3], ['乙', 3, 1, 1], ['丙', 2, 1, 2], ['丁', 3, 3, 30], ['戊', 2, 2, 120], ['己', 2, 2, 40]])
    for (let n = 1; n <= have; n++) { put(show, 1, n, Math.min(old, Date.now() - (ago + 40) * DAY)); if (n <= seen) all.at(-1).at = Date.now() - ago * DAY + n * 60e3; }
  const item = e => ({ Id: e.id, Type: 'Episode', Name: `第 ${e.n} 集`, SeriesId: e.show, SeriesName: e.show, SeasonId: `${e.show}-${e.season}`, ParentIndexNumber: e.season, IndexNumber: e.n, RunTimeTicks: 27e9, DateCreated: iso(e.added),
    MediaSources: [{ Id: e.id, Container: 'mkv', Path: `/${e.id}.mkv`, Size: 1e9 }], UserData: { PlaybackPositionTicks: 0, Played: e.at > 0, ...(e.at ? { LastPlayedDate: iso(e.at) } : {}) } });
  const shows = () => [...new Set(all.map(e => e.show))], order = e => e.season * 1000 + e.n;
  const next = () => shows().flatMap(s => {
    const l = all.filter(e => e.show === s).sort((a, b) => order(a) - order(b)), last = l.filter(e => e.at).sort((a, b) => b.at - a.at)[0];
    const n = last && l.find(e => order(e) > order(last) && !e.at);
    return n ? [{ n, at: last.at }] : [];
  }).sort((a, b) => b.at - a.at).map(x => item(x.n));
  const show = s => ({ Id: s, Type: 'Series', Name: s, ProductionYear: 2026, DateCreated: iso(old), UserData: {} });
  const page = l => ({ Items: l, TotalRecordCount: l.length });
  const server = http.createServer(async (q, r) => {
    const u = new URL(q.url, 'http://x'), p = decodeURIComponent(u.pathname).replace(/^\/emby/, ''), a = k => u.searchParams.get(k) ?? '';
    await read(q);
    if (p === '/System/Info/Public') return send(r, 200, { ServerName: 'NAS', Version: kind === 'emby' ? '4.10.3.0' : '10.11.0', Id: 'E1', ...(kind === 'emby' ? {} : { ProductName: 'Jellyfin Server' }) });
    const user = { Id: 'u', Name: 'me', Configuration: {}, Policy: { EnableMediaPlayback: true } };
    if (p === '/Users/AuthenticateByName') return send(r, 200, { User: user, AccessToken: 't0' });
    if (p === '/Users/u' || p === '/Users/Me') return send(r, 200, user);
    if (p.endsWith('/Views')) return send(r, 200, page([{ Id: 't', Name: '剧集', CollectionType: 'tvshows', Type: 'CollectionFolder' }]));
    asked.push(`${q.method} ${p}${a('ParentId') ? ' ' + a('ParentId') : ''}`);
    if (slow) await new Promise(done => setTimeout(done, 800));
    if (p.endsWith('/Items/Resume')) return send(r, 200, page(kind === 'emby' ? next() : []));
    if (p === '/Shows/NextUp') return send(r, 200, page(next()));
    const of = /\/Shows\/([^/]+)\/(Seasons|Episodes)$/.exec(p);
    if (of) {
      const l = all.filter(e => e.show === of[1]);
      if (of[2] === 'Episodes') return send(r, 200, page(l.filter(e => !a('SeasonId') || a('SeasonId') === `${e.show}-${e.season}`).map(item)));
      return send(r, 200, page([...new Set(l.map(e => e.season))].map(n => ({ Id: `${of[1]}-${n}`, Type: 'Season', Name: `第 ${n} 季`, IndexNumber: n, SeriesId: of[1], ChildCount: l.filter(e => e.season === n).length }))));
    }
    if (p.endsWith('/Items/Latest')) return send(r, 200, []);
    if (p.endsWith('/Items')) {
      if (a('Filters') === 'IsPlayed') {
        if (fail && fail === (a('ParentId') ? 'show' : 'lately')) return send(r, 500, {});
        return send(r, 200, page(all.filter(e => e.at && (!a('ParentId') || a('ParentId') === e.show)).sort((x, y) => y.at - x.at).slice(0, a('ParentId') ? 30 : 6).map(item)));
      }
      const ids = a('Ids').split(','), l = [...shows().map(show), ...all.map(item)];
      return send(r, 200, page(a('Ids') ? l.filter(i => ids.includes(i.Id) && a('IncludeItemTypes').split(',').includes(i.Type)) : []));
    }
    send(r, 404, {});
  });
  const lib = http.createServer(async (q, r) => {
    const u = new URL(q.url, 'http://x');
    await read(q);
    asked.push(`${u.pathname}${u.searchParams.get('path') ?? ''}`);
    const name = s => (s === '9' ? '片库另一部' : '片库剧'), dir = s => `/ram2/片库剧.S0${s}`;
    if (u.pathname === '/api/tv') return send(r, 200, { series: Object.entries(own).map(([s, n]) => ({ id: s, path: dir(s), title: name(s), zh: name(s), season: +s, tmdbId: s === '9' ? 9 : 7, episodes: n, added: new Date().toISOString().slice(0, 19) + 'Z' })) });
    if (u.pathname === '/api/tv/episodes') {
      if (fail === 'episodes') return send(r, 500, {});
      const s = Object.keys(own).find(s => dir(s) === u.searchParams.get('path'));
      return send(r, 200, { episodes: Array.from({ length: own[s] ?? 0 }, (_, i) => ({ ep: i + 1, path: `${dir(s)}/E${i + 1}.mkv`, name: `E${i + 1}.mkv` })) });
    }
    send(r, 404, {});
  });
  const ctl = http.createServer((q, r) => {
    for (const [k, v] of new URL(q.url, 'http://x').searchParams) {
      const [name, a, b, ago] = v.split(',');
      if (k === 'add') put(name, +a, +b, tick() - (ago ?? 0) * DAY);
      if (k === 'watch') all.find(e => e.id === `${name}-${a}-${b}`).at = tick();
      if (k === 'swap') Object.assign(all.find(e => e.id === `${name}-${a}-${b}`), { id: `${name}-${a}-${b}x`, added: tick() });
      if (k === 'fail') fail = v;
      if (k === 'slow') slow = true;
      if (k === 'own') own[name] = +a;
    }
    send(r, 200, asked);
    asked = [];
  });
  const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-follow-'));
  const env = { PATH: process.env.PATH, HOME, KIND: kind, FOLLOW: await listen(ctl), SERVER: await listen(server), STREAM: await listen(lib), NO_PROXY: '*', no_proxy: '*' };
  const code = await new Promise(done => spawn(APP, [], { env, stdio: 'inherit', timeout: 110000 }).on('exit', (c, sig) => done(sig ?? c)));
  for (const s of [ctl, server, lib]) { s.closeAllConnections(); s.close(); }
  fs.rmSync(HOME, { recursive: true, force: true });
  return code === 0;
}
let ok = true;
for (const kind of process.env.KIND ? [process.env.KIND] : ['emby', 'jellyfin']) if (!await run(kind)) ok = false;
process.exit(ok ? 0 : 1);
