// Plex（ios/Cuven/External/Plex*.swift、ExternalStore+Plex.swift）：App 自己的 ExternalStore、ExternalPlayback 对着假的 plex.tv 和假的 Plex 服务器
// （tests/plex/server.mjs，照官方的接口说明写的，故意严）走一遍：登录、找服务器、翻库、搜索、点开、取流、报进度、互通、不让放、换地址、移除。
// 真的 Plex 服务器没有连过：登录、中转、订阅那几样要真账户才试得出来。
// 先编：bash tools/typecheck/check.sh；再 node tests/plex.mjs（APP=<编出来的 app>）。走的步骤在 tools/typecheck/src/plex.swift
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { library, plexServer, plexTV } from './plex/server.mjs';

const APP = process.env.APP || '/tmp/cuven-typecheck/app', FILE = path.join(import.meta.dirname, 'samples', 'hdr10_multi.mkv');
if (!fs.existsSync(APP)) { console.log('plex: 还没编（bash tools/typecheck/check.sh），跳过'); process.exit(0); }
if (!fs.existsSync(FILE)) { console.log('plex: 没有样片（tests/make-samples.sh），跳过'); process.exit(0); }
const S = { machine: 'm1', token: 'server-token-1', account: 'account-token' }, L = library(FILE), P = plexServer(L, S), Q = plexServer(L, { ...S, machine: 'm2', token: 'server-token-2' });
const up = s => new Promise(r => s.listen(0, '0.0.0.0', () => r(s.address().port)));
const [a, b, dead] = [await up(P.server), await up(Q.server), await up(http.createServer(() => {}))];
// B：同一台服务器的另一个地址（换了 IP）
const again = http.createServer((q, r) => P.server.emit('request', q, r)), c = await up(again);
const place = (port, more = {}) => ({ protocol: 'http', address: '127.0.0.1', port, uri: `http://127.0.0.1:${port}`, local: true, relay: false, IPv6: false, ...more });
const list = () => S.unshared ? [] : [
  { name: '播放器', provides: 'player', clientIdentifier: 'x', accessToken: 'y', connections: [] },
  { name: '朋友的', provides: 'server', clientIdentifier: 'm2', owned: false, sourceTitle: '阿明', accessToken: 'server-token-2', productVersion: '1.43.6', publicAddressMatches: true, httpsRequired: false, connections: [place(b)] },
  { name: '家里', provides: 'server,sync-target', clientIdentifier: 'm1', owned: true, sourceTitle: null, accessToken: S.token, productVersion: '1.43.6', publicAddressMatches: true, httpsRequired: false, relay: true,
    connections: [{ protocol: 'https', address: '203.0.113.5', port: 8443, uri: 'https://203-0-113-5.abc.plex.direct:8443', local: false, relay: true, IPv6: false },
      { protocol: 'https', address: '203.0.113.9', port: 32400, uri: 'https://203-0-113-9.abc.plex.direct:32400', local: false, relay: false, IPv6: false }, place(S.moved ? c : a)] }];
const T = plexTV(S, list), t = await up(T.server);
const control = http.createServer((q, r) => {
  for (const [k, v] of new URL(q.url, 'http://x').searchParams) { if (k === 'forget') P.sessions.clear(); else if (k === 'closeA') { P.server.close(); P.server.closeAllConnections(); } else S[k] = v; }
  const v = [...T.log.map(x => 'tv ' + x), ...P.log]; T.log.length = 0; P.log.length = 0;
  r.writeHead(200, { 'content-type': 'application/json' }); r.end(JSON.stringify(v));
}), k = await up(control);
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-plex-')), env = { ...process.env, HOME: dir, NO_PROXY: '*', no_proxy: '*', PLEX: `http://127.0.0.1:${k}`, PLEX_TV: `http://127.0.0.1:${t}`, PORT_A: a, PORT_C: c, DEAD: dead, SIZE: L.size };
for (const x of ['http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY']) delete env[x];
const p = spawn(APP, [], { env, stdio: 'inherit' }), late = setTimeout(() => { console.log('✗ plex：100 秒还没走完'); p.kill('SIGKILL'); }, 100_000);
p.on('exit', code => {
  clearTimeout(late); fs.rmSync(dir, { recursive: true, force: true });
  const odd = [...new Set([...P.odd, ...Q.odd])];
  if (odd.length) console.log('✗ 问了 Plex 没有的：', odd.slice(0, 20));
  process.exit(code === 0 && !odd.length ? 0 : 1);
});
