// 没有网时下载好的影片还有什么：连着真的 Jellyfin / Emby，App 自己的 AppModel、ExternalStore、OfflineKit，一步一个进程（重开 App）。
// 中间垫一层转发，关掉它就是「服务器连不上」。
//   MAIN=offline OUT=/tmp/cuven-offline bash tools/typecheck/check.sh
//   APP=/tmp/cuven-offline/app BASE=http://127.0.0.1:18096 KIND=jellyfin VIEWER_USER=… VIEWER_PASS=… node tests/offline.mjs
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const { APP, BASE, KIND = 'jellyfin', VIEWER_USER, VIEWER_PASS } = process.env;
if (!APP || !BASE) { console.log('要写 APP、BASE'); process.exit(2); }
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
let good = await run('add') && await run('pin');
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
