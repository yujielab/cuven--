// 没有网时下载好的影片还有什么：连着真的 Jellyfin / Emby，App 自己的 AppModel、ExternalStore、OfflineKit，一步一个进程（重开 App）。
// 中间垫一层转发，关掉它就是「服务器连不上」。
//   MAIN=offline OUT=/tmp/cuven-offline bash tools/typecheck/check.sh
//   APP=/tmp/cuven-offline/app node tests/offline.mjs      只走「只有片库、没有自己的服务器」那一段（片库服务是假的，就在这里）
//   APP=/tmp/cuven-offline/app BASE=http://127.0.0.1:18096 KIND=jellyfin VIEWER_USER=… VIEWER_PASS=… node tests/offline.mjs
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const { APP, BASE, KIND = 'jellyfin', VIEWER_USER, VIEWER_PASS } = process.env;
if (!APP) { console.log('要写 APP'); process.exit(2); }

// 只有片库的人：下载过一部，缓存清掉以后重开。片库服务的回答有先后：清单先到，资料一秒多以后才到
let owned = true;
{
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-own-')), names = ['下载好的.2160p.mkv', '乙.mkv', '丙.mkv'];
  const lib = http.createServer((q, r) => {
    const p = new URL(q.url, 'http://x').pathname, say = (v, ms = 0) => setTimeout(() => { r.writeHead(200, { 'content-type': 'application/json' }); r.end(JSON.stringify(v)); }, ms);
    q.resume();
    if (p === '/api/all') return say({ root: '/ram', folders: [], videos: names.map((name, i) => ({ name, path: '/ram/' + name, size: 1, added: `2026-12-0${3 - i}T00:00:00Z` })) });
    if (p === '/api/tv') return say({ series: [] });
    if (p === '/api/tmdb-batch') return say(Object.fromEntries(names.map((n, i) => [n, { id: i + 1, title: n.split('.')[0], year: '2026', poster: `/p${i + 1}.jpg`, type: 'movie' }])), 1200);
    r.writeHead(404).end('{}');
  });
  await new Promise(ok => lib.listen(0, '127.0.0.1', ok));
  const go = (step, STREAM) => new Promise(ok => {
    const c = spawn(APP, [], { env: { PATH: process.env.PATH, HOME: home, KEYS: path.join(home, 'keys.json'), STEP: step, STREAM }, stdio: 'inherit' }), t = setTimeout(() => { console.log('✗ ' + step + '：超时'); c.kill(); }, 60_000);
    c.on('exit', code => { clearTimeout(t); ok(code === 0); });
  });
  const up = `http://127.0.0.1:${lib.address().port}`;
  for (const [step, at] of [['own', up], ['ownup', up], ['ownoff', 'http://127.0.0.1:9']]) owned = await go(step, at) && owned;
  lib.closeAllConnections(); lib.close();
  fs.rmSync(home, { recursive: true, force: true });
}
if (!BASE) { console.log('offline: ' + (owned ? '片库那一段通过' : '有没通过的') + '；没写 BASE，自己服务器那一段没走'); process.exit(owned ? 0 : 1); }

const home = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-offline-')), to = new URL(BASE);
let asked = 0;
const relay = http.createServer((q, r) => {
  asked++;
  const p = http.request({ host: to.hostname, port: to.port, path: q.url, method: q.method, headers: { ...q.headers, host: to.host } }, a => { r.writeHead(a.statusCode, a.headers); a.pipe(r); });
  p.on('error', () => r.destroy());
  q.pipe(p);
});
const listen = port => new Promise(ok => relay.listen(port, '127.0.0.1', () => ok(relay.address().port)));
const port = await listen(0);
const env = { PATH: process.env.PATH, HOME: home, KEYS: path.join(home, 'keys.json'), BASE: `http://127.0.0.1:${port}${to.pathname === '/' ? '' : to.pathname}`, KIND, VIEWER_USER, VIEWER_PASS };
const run = step => new Promise(ok => {
  const c = spawn(APP, [], { env: { ...env, STEP: step }, stdio: 'inherit' }), t = setTimeout(() => { console.log('✗ ' + step + '：超时'); c.kill(); }, 110_000);
  c.on('exit', code => { clearTimeout(t); ok(code === 0); });
});
let good = owned && await run('add') && await run('pin');
if (good) {
  relay.closeAllConnections(); await new Promise(ok => relay.close(ok));
  good = await run('off');
  await listen(port);
  good = await run('back') && good;
}
relay.closeAllConnections(); relay.close();
fs.rmSync(home, { recursive: true, force: true });
console.log('offline: ' + (good ? '都通过' : '有没通过的') + `（问了服务器 ${asked} 次）`);
process.exit(good ? 0 : 1);
