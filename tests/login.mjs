// 登录、权限、换线路（ios/Cuven/External/ExternalStore.swift、ExternalStore+Lines.swift）：App 自己的 ExternalStore 对着这里假的 Emby 走一遍。
// 给了 EMBY_URL / JELLYFIN_URL 和 *_ADMIN_USER / *_ADMIN_PASS（tests/emby/start-*.sh 打印的）就再对着真的走一遍：当场建一个用户，改密码、停用、关播放。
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
    if (how === 'moved' || lines[how]) return send(r, 301, '', { location: (how === 'moved' ? process.env.MOVED : lines[how]) + q.url });
    if (how) return send(r, +how, '<html>');
    if (p === '/emby/System/Info/Public') return send(r, 200, { ServerName: 'NAS', Version: '4.10.3.0', Id: serverId });
    if (p === '/emby/Users/AuthenticateByName') {
      if (S.login) return send(r, +S.login, 'locked');
      if (JSON.parse(body).Pw !== S.pass) return send(r, 401, 'Invalid username or password entered.');
      return send(r, 200, { User: user(), AccessToken: S.token });
    }
    // 图：平时不用登录；login 要登录才给，shut 带着登录也不给，away 跳到别的主机
    if (p.includes('/Images/')) {
      const known = q.headers['x-emby-token'] === S.token && /Client="Cuven max"/.test(q.headers['x-emby-authorization'] ?? '');
      log[log.length - 1] = `${name} 图 ${known ? '带着登录' : q.headers['x-emby-token'] || q.headers.authorization ? '带错了' : '空着手'}`;
      if (S.art === 'away') return send(r, 302, '', { location: process.env.MOVED + '/x.jpg' });
      if (S.art === 'shut' || S.art === 'login' && !known) return send(r, 403, { ErrorCode: 'CLIENT_BLOCKED', Message: 'this client is disabled by server administrator' });
      r.writeHead(200, { 'content-type': 'image/jpeg' });
      return r.end('jpg');
    }
    if (q.headers['x-emby-token'] !== S.token) return send(r, 401, 'Access token is invalid or expired.');
    // 影片的一截：slow 说的那几条一点点地给
    if (p === '/emby/Videos/1/stream') {
      const [, a, b] = /bytes=(\d+)-(\d+)/.exec(q.headers.range ?? '') ?? [0, 0, 1023], n = b - a + 1, slow = (S.slow ?? '').includes(name);
      r.writeHead(206, { 'content-length': n, 'content-range': `bytes ${a}-${b}/${1 << 30}` });
      if (!slow) return r.end(Buffer.alloc(n));
      let left = n; const t = setInterval(() => { const k = Math.min(left, 8 << 10); left -= k; r.write(Buffer.alloc(k)); if (!left) { clearInterval(t); r.end(); } }, 60);
      return r.on('close', () => clearInterval(t));
    }
    if (p === '/emby/Users/u') return send(r, 200, user());
    if (p === '/emby/System/Ext/ServerDomains') return send(r, 200, { data: [{ name: '甲', url: lines.A }, { name: '乙', url: lines.B }] });
    if (S.list) return send(r, +S.list, '<html>');
    if (p.endsWith('/Views')) return send(r, 200, { Items: [{ Id: 'm', Name: '电影', CollectionType: 'movies', Type: 'CollectionFolder' }], TotalRecordCount: 1 });
    const film = { Id: '1', Type: 'Movie', Name: '甲', DateCreated: '2026-01-01T00:00:00Z', ImageTags: { Primary: 'x' }, MediaSources: [{ Id: '1', Container: 'mkv', Path: '/甲.mkv' }] };
    if (p.includes('/Items')) { const items = /Movie/.test(u.searchParams.get('IncludeItemTypes') ?? '') ? [film] : []; return setTimeout(() => send(r, 200, { Items: items, TotalRecordCount: items.length }), S.late === name ? 400 : 0); }
    send(r, 404, '');
  });
};
const user = () => ({ Id: 'u', Name: 'me', Configuration: { MyMediaExcludes: [] }, Policy: { EnableMediaPlayback: S.plays === '1', EnableContentDownloading: true } });
const up = (s, host = '127.0.0.1', scheme = 'http') => new Promise(r => s.listen(0, '127.0.0.1', () => r(`${scheme}://${host}:${s.address().port}`)));
const control = http.createServer((q, r) => { for (const [k, v] of new URL(q.url, 'http://x').searchParams) S[k] = v; const l = log; log = []; send(r, 200, l); });
const list = [control];
for (const n of ['A', 'B', 'C']) { const s = http.createServer(emby(n, n === 'C' ? 'E2' : 'E1')); list.push(s); lines[n] = await up(s, 'localhost'); }
// 搬去的那台：同一个端口，主机的写法不同，就是「别的主机」
const there = http.createServer((q, r) => { if (q.url === '/x.jpg') log.push(`别处 图 ${Object.keys(q.headers).some(h => /token|authorization|cookie/.test(h)) ? '带着登录' : '空着手'}`); send(r, 401, ''); }); list.push(there);
process.env.MOVED = await up(there);

// 强制 https：当场签一张证书。Linux 的 URLSession 只认系统那份证书名单：在这个进程自己的挂载空间里换掉，系统的不动；开不了的跳过这一段
const ROOTS = '/etc/ssl/certs/ca-certificates.crt', own = c => ['-m', 'sh', '-c', `mount --bind "$1" ${ROOTS} && exec ${c}`, 'sh'];
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-login-')), pem = f => path.join(dir, f), env = { ...process.env, HOME: dir, NO_PROXY: '*', no_proxy: '*' };
for (const k of ['http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY']) delete env[k];
if (spawnSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1', '-keyout', pem('key'), '-out', pem('crt')]).status === 0
  && spawnSync('unshare', [...own('true'), pem('crt')]).status === 0) {
  // S：同一台主机的 https；M：加密的另一个域名
  for (const n of ['S', 'M']) {
    const s = https.createServer({ key: fs.readFileSync(pem('key')), cert: fs.readFileSync(pem('crt')) }, emby(n, 'E1')); list.push(s);
    lines[n] = await up(s, n === 'S' ? 'localhost' : '127.0.0.1', 'https');
  }
  [env.SECURE, env.MOVED_TLS] = [lines.S, lines.M];
} else console.log('login: 开不了自己的挂载空间，跳过强制 https 那一段');
const go = (cmd, args, e, name) => new Promise(done => {
  const p = spawn(cmd, args, { env: e, stdio: 'inherit' }), late = setTimeout(() => { console.log(`✗ ${name}：一分半还没走完`); p.kill('SIGKILL'); }, 90000);
  p.on('exit', code => { clearTimeout(late); done(code === 0); });
});

/** 真的服务器：两个反代当两条线路，管理员替它改账户 */
async function real(kind) {
  const K = kind.toUpperCase() + '_', root = process.env[K + 'URL'].replace(/\/+$/, ''), base = root + (kind === 'emby' ? '/emby' : '');
  const who = 'login-' + Math.random().toString(36).slice(2, 8), head = 'MediaBrowser Client="cuven-test", Device="login", DeviceId="cuven-login", Version="1.0"';
  let token, asks = [];
  const api = async (method, p, body) => {
    const auth = head + (token ? `, Token="${token}"` : ''), r = await fetch(base + p, { method, headers: { 'content-type': 'application/json', authorization: auth, 'x-emby-authorization': auth, ...token ? { 'x-emby-token': token } : {} }, body: body && JSON.stringify(body) });
    if (!r.ok) throw new Error(`${method} ${p.replace(/[0-9a-f]{32}/, '…')} ${r.status}`);
    return r.status === 204 ? null : r.json().catch(() => null);
  };
  token = (await api('POST', '/Users/AuthenticateByName', { Username: process.env[K + 'ADMIN_USER'], Pw: process.env[K + 'ADMIN_PASS'] })).AccessToken;
  const id = (await api('POST', '/Users/New', { Name: who, ...kind === 'jellyfin' ? { Password: 'p1' } : {} })).Id;
  let word = 'p1';
  /** 本人在另一台设备上批准一个代码（Jellyfin 的「快速连接」） */
  const approve = async code => {
    const go = (p, body, t) => fetch(base + p, { method: 'POST', headers: { 'content-type': 'application/json', authorization: head.replace('cuven-login', 'cuven-tv') + (t ? `, Token="${t}"` : '') }, body: body && JSON.stringify(body) });
    const t = (await (await go('/Users/AuthenticateByName', { Username: who, Pw: word })).json()).AccessToken, r = await go('/QuickConnect/Authorize?code=' + code, null, t);
    if (!r.ok) throw new Error('批准 ' + r.status);
  };
  const pass = async v => { word = v; if (kind === 'emby') await api('POST', `/Users/${id}/Password`, { Id: id, ResetPassword: true }); await api('POST', `/Users/${id}/Password`, { Id: id, CurrentPw: '', NewPw: v }); };
  const policy = async more => api('POST', `/Users/${id}/Policy`, { ...(await api('GET', `/Users/${id}`)).Policy, ...more });
  const mine = [], ways = {}, ports = {};
  const line = async n => { const s = http.createServer((q, r) => {
    asks.push(`${n} ${q.method} ${q.url.split('?')[0]}`);
    const to = http.request(root + q.url, { method: q.method, headers: q.headers }, x => { r.writeHead(x.statusCode, x.headers); x.pipe(r); });
    to.on('error', () => r.destroy()); q.pipe(to);
  }); mine.push(s); ways[n] = s; return up(s); };
  /** 一条线路关掉（连不上）、再开（还是那个端口） */
  const shut = async n => {
    if (n) { const s = ways[n]; ports[n] = s.address().port; await new Promise(r => { s.close(r); s.closeAllConnections(); }); }
    else for (const k of Object.keys(ports)) { await new Promise(r => ways[k].listen(ports[k], '127.0.0.1', r)); delete ports[k]; }
  };
  const knob = http.createServer(async (q, r) => {
    const l = asks; asks = [];
    try {
      for (const [k, v] of new URL(q.url, 'http://x').searchParams) {
        if (k === 'down') await shut(v); else if (k === 'pass') await pass(v); else if (k === 'approve') await approve(v); else await policy(k === 'off' ? { IsDisabled: v === 'true' } : { EnableMediaPlayback: v === 'true' });
      }
    } catch (e) { console.log('✗ 管理员那边', e.message); }
    send(r, 200, l);
  });
  mine.push(knob);
  try {
    if (kind === 'emby') await pass('p1');
    return await go(APP, [], { ...env, LOGIN: await up(knob), LINE_A: await line('A'), LINE_B: await line('B'), REAL: kind, WHO: who, TAG: `${kind} ${root.split(':').pop()}` }, kind);
  } finally { for (const s of mine) { s.close(); s.closeAllConnections(); } await api('DELETE', `/Users/${id}`).catch(() => {}); }
}

const fake = { ...env, LOGIN: await up(control), LINE_A: lines.A, LINE_B: lines.B, LINE_C: lines.C };
const all = await Promise.all([env.SECURE ? go('unshare', [...own('"$2"'), pem('crt'), APP], fake, '假的') : go(APP, [], fake, '假的'),
  ...['emby', 'jellyfin'].filter(k => process.env[k.toUpperCase() + '_URL']).map(k => real(k).catch(e => { console.log('✗', k, e.message); return false; }))]);
for (const s of list) { s.close(); s.closeAllConnections(); }
fs.rmSync(dir, { recursive: true, force: true });
process.exit(all.every(Boolean) ? 0 : 1);
