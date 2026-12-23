// 登录、权限、换线路（ios/Cuven/External/ExternalStore.swift、ExternalStore+Lines.swift）：App 自己的 ExternalStore 对着这里假的 Emby 走一遍。
// 先编：bash tools/typecheck/check.sh；再 node tests/login.mjs（APP=<编出来的 app>）。走的步骤在 tools/typecheck/src/login.swift
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';

const APP = process.env.APP || '/tmp/cuven-typecheck/app';
if (!fs.existsSync(APP)) { console.log('login: 还没编（bash tools/typecheck/check.sh），跳过'); process.exit(0); }
const S = { plays: '1', list: '', login: '', pass: 'p', token: 't0', A: '', B: '', C: '', S: '' }, lines = {};
let log = [];
const send = (r, code, v, h = {}) => { r.writeHead(code, { 'content-type': 'application/json', ...h }); r.end(typeof v === 'string' ? v : JSON.stringify(v)); };
const emby = (name, serverId) => (q, r) => {
  const u = new URL(q.url, 'http://x'), p = u.pathname;
  let body = '';
  q.on('data', d => { body += d; }).on('end', () => {
    log.push(`${name} ${q.method} ${p}`);
    const how = S[name];
    if (how === 'moved' || how === 'secure') return send(r, 301, '', { location: (how === 'moved' ? process.env.MOVED : lines.S) + q.url });
    if (how) return send(r, +how, '<html>');
    if (p === '/emby/System/Info/Public') return send(r, 200, { ServerName: 'NAS', Version: '4.10.3.0', Id: serverId });
    if (p === '/emby/Users/AuthenticateByName') {
      if (S.login) return send(r, +S.login, 'locked');
      if (JSON.parse(body).Pw !== S.pass) return send(r, 401, 'Invalid username or password entered.');
      return send(r, 200, { User: user(), AccessToken: S.token });
    }
    if (q.headers['x-emby-token'] !== S.token) return send(r, 401, 'Access token is invalid or expired.');
    if (p === '/emby/Users/u') return send(r, 200, user());
    if (p === '/emby/System/Ext/ServerDomains') return send(r, 200, { data: [{ name: '甲', url: lines.A }, { name: '乙', url: lines.B }] });
    if (S.list) return send(r, +S.list, '<html>');
    if (p.endsWith('/Views')) return send(r, 200, { Items: [{ Id: 'm', Name: '电影', CollectionType: 'movies', Type: 'CollectionFolder' }], TotalRecordCount: 1 });
    const film = { Id: '1', Type: 'Movie', Name: '甲', DateCreated: '2026-01-01T00:00:00Z', ImageTags: { Primary: 'x' }, MediaSources: [{ Id: '1', Container: 'mkv', Path: '/甲.mkv' }] };
    if (p.includes('/Items')) { const items = /Movie/.test(u.searchParams.get('IncludeItemTypes') ?? '') ? [film] : []; return send(r, 200, { Items: items, TotalRecordCount: items.length }); }
    send(r, 404, '');
  });
};
const user = () => ({ Id: 'u', Name: 'me', Configuration: { MyMediaExcludes: [] }, Policy: { EnableMediaPlayback: S.plays === '1', EnableContentDownloading: true } });
const up = (s, host = '127.0.0.1', scheme = 'http') => new Promise(r => s.listen(0, '127.0.0.1', () => r(`${scheme}://${host}:${s.address().port}`)));
const control = http.createServer((q, r) => { for (const [k, v] of new URL(q.url, 'http://x').searchParams) S[k] = v; const l = log; log = []; send(r, 200, l); });
const list = [control];
for (const n of ['A', 'B', 'C']) { const s = http.createServer(emby(n, n === 'C' ? 'E2' : 'E1')); list.push(s); lines[n] = await up(s, 'localhost'); }
// 搬去的那台：同一个端口，主机的写法不同，就是「别的主机」
const there = http.createServer((q, r) => send(r, 401, '')); list.push(there);
process.env.MOVED = await up(there);

// 强制 https：当场签一张证书。Linux 的 URLSession 只认系统那份证书名单：在这个进程自己的挂载空间里换掉，系统的不动；开不了的跳过这一段
const ROOTS = '/etc/ssl/certs/ca-certificates.crt', own = c => ['-m', 'sh', '-c', `mount --bind "$1" ${ROOTS} && exec ${c}`, 'sh'];
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-login-')), pem = f => path.join(dir, f), env = { ...process.env, HOME: dir, NO_PROXY: '*', no_proxy: '*' };
for (const k of ['http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY']) delete env[k];
if (spawnSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost', '-keyout', pem('key'), '-out', pem('crt')]).status === 0
  && spawnSync('unshare', [...own('true'), pem('crt')]).status === 0) {
  const s = https.createServer({ key: fs.readFileSync(pem('key')), cert: fs.readFileSync(pem('crt')) }, emby('S', 'E1')); list.push(s);
  env.SECURE = lines.S = await up(s, 'localhost', 'https');
} else console.log('login: 开不了自己的挂载空间，跳过强制 https 那一段');
const p = spawn(...(env.SECURE ? ['unshare', [...own('"$2"'), pem('crt'), APP]] : [APP, []]), { env: { ...env, LOGIN: await up(control), LINE_A: lines.A, LINE_B: lines.B, LINE_C: lines.C }, stdio: 'inherit' });
const late = setTimeout(() => { console.log('✗ 一分半还没走完'); p.kill('SIGKILL'); }, 90000);
p.on('exit', code => { clearTimeout(late); for (const s of list) { s.close(); s.closeAllConnections(); } fs.rmSync(dir, { recursive: true, force: true }); process.exit(code ?? 1); });
