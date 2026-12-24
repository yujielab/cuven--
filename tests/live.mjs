// 自己的服务器会自己说话、一处看完别处也标上、打不开时找另一份（ios/Cuven/External/ExternalStore+Live.swift、ExternalStore+Twin.swift）：App 自己的代码连着真的 Emby、Jellyfin 走一遍。
// 先编：MAIN=live OUT=/tmp/cuven-live bash tools/typecheck/check.sh；再 node tests/live.mjs（APP=<编出来的 app>）。走的步骤在 tools/typecheck/src/live.swift。
// 要 EMBY_URL、JELLYFIN_URL 和 *_ADMIN_USER / *_ADMIN_PASS（tests/emby/start-*.sh 打印的），两台上都有《沙丘》（TMDB 438631）、《盗火线》（949）和《人生切割术》（95396）第一季
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const APP = process.env.APP || '/tmp/cuven-live/app';
if (!fs.existsSync(APP)) { console.log('live: 还没编（MAIN=live bash tools/typecheck/check.sh），跳过'); process.exit(0); }
if (!process.env.EMBY_URL || !process.env.JELLYFIN_URL) { console.log('live: 要 EMBY_URL 和 JELLYFIN_URL，跳过'); process.exit(0); }
const who = 'live-' + Math.random().toString(36).slice(2, 8), head = 'MediaBrowser Client="cuven-test", Device="live", DeviceId="cuven-live", Version="1.0"';

/** 管理员：建一个临时用户，用完删掉 */
async function server(kind) {
  const K = kind.toUpperCase() + '_', root = process.env[K + 'URL'].replace(/\/emby\/?$|\/+$/, ''), base = root + (kind === 'emby' ? '/emby' : '');
  let token;
  const api = async (method, p, body) => {
    const auth = head + (token ? `, Token="${token}"` : ''), r = await fetch(base + p, { method, headers: { 'content-type': 'application/json', authorization: auth, 'x-emby-authorization': auth, ...token ? { 'x-emby-token': token } : {} }, body: body && JSON.stringify(body) });
    if (!r.ok) throw new Error(`${method} ${p.replace(/[0-9a-f]{32}/, '…')} ${r.status}`);
    return r.status === 204 ? null : r.json().catch(() => null);
  };
  token = (await api('POST', '/Users/AuthenticateByName', { Username: process.env[K + 'ADMIN_USER'], Pw: process.env[K + 'ADMIN_PASS'] })).AccessToken;
  const id = (await api('POST', '/Users/New', { Name: who, ...kind === 'jellyfin' ? { Password: 'p1' } : {} })).Id;
  if (kind === 'emby') await api('POST', `/Users/${id}/Password`, { Id: id, CurrentPw: '', NewPw: 'p1' });
  return { kind, root, drop: () => api('DELETE', `/Users/${id}`).catch(() => {}) };
}

/** 前面垫一层转发：记着来过什么，能关掉、再开（还是那个端口）。WebSocket 原样接过去 */
let log = [];
function relay(name, root) {
  const to = new URL(root), all = new Set(), s = http.createServer((q, r) => {
    log.push(`${name} ${q.method} ${q.url.split('?')[0]}`);
    const x = http.request(root + q.url, { method: q.method, headers: q.headers }, y => { r.writeHead(y.statusCode, y.headers); y.pipe(r); });
    x.on('error', () => r.destroy()); q.pipe(x);
  });
  s.on('upgrade', (q, c, first) => {
    log.push(`${name} WS ${q.url.split('?')[0]}`);
    const u = net.connect(to.port, to.hostname, () => {
      u.write(`GET ${q.url} HTTP/1.1\r\n` + q.rawHeaders.reduce((o, v, i) => o + (i % 2 ? `: ${v}\r\n` : v), '') + '\r\n'); u.write(first); c.pipe(u).pipe(c);
    });
    all.add(c); all.add(u);
    for (const [p, o] of [[c, u], [u, c]]) p.on('error', () => o.destroy()).on('close', () => { o.destroy(); all.delete(p); });
  });
  return {
    up: () => new Promise(r => s.listen(0, '127.0.0.1', () => r(`http://127.0.0.1:${s.address().port}`))),
    down: async () => { const p = s.address().port; for (const c of all) c.destroy(); await new Promise(r => { s.close(r); s.closeAllConnections(); }); return () => new Promise(r => s.listen(p, '127.0.0.1', r)); },
    end: () => { for (const c of all) c.destroy(); s.close(); s.closeAllConnections(); },
  };
}

/** 真的一台「电视」：另一个登录，开着 WebSocket，说自己能遥控；叫它放什么、暂停、跳，它照做并报上去 */
async function screen(kind, root) {
  const base = root + (kind === 'emby' ? '/emby' : ''), at = { pos: 0, item: null, paused: false, orders: [] };
  let t;
  const auth = () => `MediaBrowser Client="TV App", Device="Living Room", DeviceId="cuven-screen", Version="1.0"${t ? `, Token="${t}"` : ''}`;
  const call = async (p, b) => { const r = await fetch(base + p, { method: 'POST', headers: { 'content-type': 'application/json', authorization: auth(), 'x-emby-authorization': auth(), ...t && { 'x-emby-token': t } }, body: JSON.stringify(b ?? {}) }), x = await r.text(); return x[0] === '{' ? JSON.parse(x) : null; };
  t = (await call('/Users/AuthenticateByName', { Username: who, Pw: 'p1' })).AccessToken;
  const ws = new WebSocket(base.replace(/^http/, 'ws') + (kind === 'emby' ? '/embywebsocket' : '/socket') + `?api_key=${t}&deviceId=cuven-screen`, { headers: { authorization: auth() } });
  const say = what => call('/Sessions/Playing' + what, { ItemId: at.item, MediaSourceId: at.source, PlaySessionId: at.session, PositionTicks: Math.round(at.pos * 1e7), IsPaused: at.paused, CanSeek: true, PlayMethod: 'DirectPlay' });
  ws.onmessage = async e => {
    const m = JSON.parse(e.data), d = m.Data;
    if (m.MessageType === 'Play') {
      at.orders.push('Play'); Object.assign(at, { item: String(d.ItemIds[0]), pos: d.StartPositionTicks / 1e7, paused: false });
      const p = await call(`/Items/${at.item}/PlaybackInfo?IsPlayback=true`, {}); at.source = p?.MediaSources?.[0]?.Id; at.session = p?.PlaySessionId;
      await say('');  await say('/Progress');
    }
    if (m.MessageType === 'Playstate' && at.item) {
      at.orders.push(d.Command);
      if (/pause/i.test(d.Command)) at.paused = d.Command === 'Pause';
      if (d.Command === 'Seek') at.pos = d.SeekPositionTicks / 1e7;
      if (d.Command === 'Stop') { await say('/Stopped'); at.item = null; } else await say('/Progress');
    }
  };
  await new Promise((r, no) => { ws.onopen = r; ws.onerror = () => no(new Error('电视连不上')); });
  await call('/Sessions/Capabilities/Full', { PlayableMediaTypes: ['Video'], SupportedCommands: ['DisplayMessage'], SupportsMediaControl: true });
  // 反过来：叫 App 那一台放、暂停、跳
  const mine = async () => (await (await fetch(base + '/Sessions', { headers: { authorization: auth(), 'x-emby-authorization': auth(), 'x-emby-token': t } })).json()).find(s => s.DeviceId !== 'cuven-screen' && s.UserName === who && s.SupportsRemoteControl);
  const order = async q => { const s = await mine(); at.found = !!s; if (s) await call(`/Sessions/${s.Id}/Playing${q}`); };
  return { at, order, off: async () => { ws.close(); await call('/Sessions/Logout'); } };
}

const made = [], dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-live-'));
let good = true;
try {
  made.push(await server('emby'), await server('jellyfin'));
  // 两台轮着当「在这儿看的那台」
  for (const [a, b] of [[made[0], made[1]], [made[1], made[0]]]) {
    const A = relay('A', a.root), B = relay('B', b.root), ways = { A, B };
    let back = [], tv = null;
    const knob = http.createServer(async (q, r) => {
      const l = log, x = new URL(q.url, 'http://x').searchParams, d = x.get('down');
      // 开、关那台「电视」；问它听到过什么
      if (x.has('tv')) {
        if (x.get('tv') === 'on') tv = await screen(a.kind, a.root); else if (x.get('tv') === 'off') { await tv?.off(); tv = null; }
        if (x.has('order')) await tv.order(x.get('order'));
        return r.end(JSON.stringify(tv?.at ?? {}));
      }
      log = [];
      if (d) back.push(await ways[d].down()); else if (d === '') { for (const f of back) await f(); back = []; }
      r.end(JSON.stringify(l));
    });
    const env = { ...process.env, HOME: dir, NO_PROXY: '*', no_proxy: '*', KIND_A: a.kind, KIND_B: b.kind, BASE_A: await A.up(), BASE_B: await B.up(), USER: who, PASS: 'p1', TAG: `${a.kind} ${new URL(a.root).port}` };
    for (const k of Object.keys(env)) if (/_PASS$|_USER$|^https?_proxy$|^all_proxy$/i.test(k)) delete env[k];
    env.KNOB = await new Promise(r => knob.listen(0, '127.0.0.1', () => r(`http://127.0.0.1:${knob.address().port}`)));
    good = await new Promise(done => {
      const p = spawn(APP, [], { env, stdio: 'inherit' }), late = setTimeout(() => { console.log('✗ 两分钟还没走完'); p.kill('SIGKILL'); }, 120000);
      p.on('exit', c => { clearTimeout(late); done(c === 0); });
    }) && good;
    await tv?.off().catch(() => {}); A.end(); B.end(); knob.close(); knob.closeAllConnections();
  }
} catch (e) { good = false; console.log('✗', e.message); }
for (const m of made) await m.drop();
fs.rmSync(dir, { recursive: true, force: true });
process.exit(good ? 0 : 1);
