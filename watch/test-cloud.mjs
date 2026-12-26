// 「Cuven 云端」的本机测试：外接服务器的保管、监控、遥测，分享和一起看。Miniflare 跑真的 Worker + Durable Object，
// 账户服务和外面的服务器（假的 Emby / Jellyfin / WebDAV / 网盘）都是替身：Worker 发出去的每一个请求都落到 net() 里，出不了本机。
// 用法：node watch/test-cloud.mjs watch/worker.js（test.mjs 会一起跑它）
// 真的服务器也走一遍：EMBY_URL= JELLYFIN_URL= 加上账号文件 EMBY_ACCOUNTS= JELLYFIN_ACCOUNTS=（tests/emby/start-*.sh 编的 accounts.env）
import { createRequire } from 'node:module';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
const { Miniflare, Response } = createRequire(path.join(process.cwd(), '/'))('miniflare');

const file = process.argv[2], here = path.dirname(new URL(import.meta.url).pathname);
const source = fs.readFileSync(file, 'utf8');
let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 8000) => { for (const end = Date.now() + ms; ;) { const v = await f(); if (v || Date.now() > end) return v; await sleep(40); } };
const KEY = Buffer.alloc(32, 7).toString('base64'), ADMIN = 'test-admin-key-0123456789abcdef';

/** 只给测试用的一扇窗：把存储里的东西全倒出来看，封着的分享解开来看；叫取影片的那头出几次错、慢一点。线上的代码里没有 */
function windowed(s) {
  const put = (a, more, before) => { if (s.split(a).length !== 2) throw new Error('没找到 ' + a); s = s.replace(a, () => (before ? more + a : a + more)); };
  const dump = "return json([...(await this.ctx.storage.list())].map(([k, v]) => [k, v instanceof Uint8Array ? 'bytes:' + btoa(String.fromCharCode(...v.subarray(0, 9000))) : v]));\n";
  put('  async act(op, b) {\n', "    if (op === 'dump') " + dump + "    if (op === 'opened') return json(await this.shares(b.uid));\n    if (op === 'age') { await this.ctx.storage.put('quota', this.quota = { ...this.quota, day: 1 }); return json({}); }\n    if (op === 'share-leave' && this.trouble?.op === op && this.trouble.times-- > 0) throw new Error('trouble');\n");
  put("    if (path === '/create') {\n", "    if (path === '/dump') " + dump, true);
  put("    if (path === '/gift') {\n", "    if (path === '/dump') " + dump, true);
  put('  async alarm() {\n    const s = this.ctx.storage;\n    // 先记下', "\n    console.log('ring');\n    //");
  put('  async film(op, b) {\n', "    if (op === 'film-trouble') { this.trouble = b; return json({}); }\n    if (this.trouble && this.trouble.op === op && this.trouble.times-- > 0) throw new Error('trouble');\n");
  put("      const gen = this.gen, v = await unseal(this.env, uid, `${key}|${uid}`, await this.ctx.storage.get(key));\n", '      if (PEEK_PAUSE) await new Promise(r => setTimeout(r, PEEK_PAUSE));\n');
  put(/^async function placed\(.*\n/m.exec(s)[0], '  if (PLACE_PAUSE) await new Promise(r => setTimeout(r, PLACE_PAUSE));\n');
  return s + '\nconst PEEK_PAUSE = 0;\nconst PLACE_PAUSE = 0;\n';
}
function quick(s, over) {
  for (const [name, v] of Object.entries(over)) {
    const re = new RegExp(`^const ${name} = [^;]+;`, 'm');
    if (!re.test(s)) throw new Error('没找到 ' + name);
    s = s.replace(re, `const ${name} = ${v};`);
  }
  return s;
}

// ———— 外面的世界 ————
const hosts = new Map(), wire = [];
async function net(req) {
  const u = new URL(req.url), h = Object.fromEntries(req.headers);
  wire.push({ url: req.url, host: u.host, method: req.method, path: u.pathname, h, at: Date.now() });
  const f = hosts.get(u.origin);
  if (!f) return new Response('error code: 1016', { status: 530 });
  return await f(u, h, req);
}
const film = Buffer.from(Array.from({ length: 200_000 }, (_, i) => (i * 7 + (i >> 8)) & 255));
const J = (v, status = 200, headers = {}) => new Response(JSON.stringify(v), { status, headers: { 'Content-Type': 'application/json', ...headers } });
function bytes(h, extra = {}) {
  const m = /^bytes=(\d+)-(\d*)$/.exec(h.range || '');
  const base = { 'Accept-Ranges': 'bytes', ETag: '"abc-1"', 'Content-Type': 'video/x-matroska', ...extra };
  if (!m) return new Response(film, { headers: { ...base, 'Content-Length': String(film.length) } });
  if (+m[1] >= film.length) return new Response('nope at secret-host', { status: 416, headers: { 'Content-Range': `bytes */${film.length}` } });
  const b = m[2] ? Math.min(+m[2], film.length - 1) : film.length - 1, part = film.subarray(+m[1], b + 1);
  return new Response(part, { status: 206, headers: { ...base, 'Content-Length': String(part.length), 'Content-Range': `bytes ${m[1]}-${b}/${film.length}` } });
}
/** 一台假的 Emby / Jellyfin。over：按路径改它怎么回 */
function emby(origin, { id = 'srv' + hosts.size + 'abcdef0123', kind = 'emby', token = 'tok-' + Math.random().toString(16).slice(2) + 'abcd', user = 'usr' + hosts.size + 'fedcba98', items = [], at = 'ab12cd34' } = {}) {
  const s = { origin, id, kind, token, user, items, at, over: {}, dead: new Set(), version: kind === 'emby' ? '4.10.3.0' : '12.4.0' };
  hosts.set(origin, async (u, h, req) => {
    for (const [k, f] of Object.entries(s.over)) if (u.pathname.includes(k)) { const r = await f(u, h, req); if (r) return r; }
    if (u.pathname.endsWith('/System/Info/Public')) return J({ Id: s.id, Version: s.version, ServerName: 'Grandma NAS' });
    const got = /Token="([^"]+)"/.exec(h.authorization || '')?.[1] || h['x-emby-token'];
    if (got !== s.token || s.dead.has(got)) return new Response('Access token is invalid', { status: 401 });
    if (u.pathname.endsWith('/Sessions/Logout')) { s.dead.add(got); return new Response(null, { status: 204 }); }
    if (u.pathname.endsWith('/Users/' + s.user)) return J({ Id: s.user, Name: 'grandpa' });
    if (u.pathname.endsWith('/Items')) return J({ Items: s.items });
    if (/\/Subtitles\//.test(u.pathname)) return new Response('1\n00:00:01,000 --> 00:00:02,000\n你好\n', { headers: { 'Content-Type': 'text/x-ssa', 'Set-Cookie': 'a=1' } });
    if (/^\/(emby\/)?(Videos|Items)\//.test(u.pathname)) return bytes(h, { 'Set-Cookie': 'sid=secret', Server: 'secret-host', 'X-Real': origin });
    return new Response('x', { status: 404 });
  });
  return s;
}

// ———— 起 Worker ————
const logs = [];
function start(script, { bindings = {}, knocks = 30 } = {}) {
  return new Miniflare({
    modules: true, script, compatibilityDate: '2026-07-01', compatibilityFlags: ['global_fetch_strictly_public', 'enable_request_signal'],
    durableObjects: { WATCH: 'WatchRoom', INBOX: 'WatchInbox', VAULT: 'ServerVault', SERVERS: 'ServerIndex' },
    bindings: { WATCH_ADMIN_KEY: ADMIN, VAULT_KEY: KEY, ...bindings },
    ratelimits: { KNOCK: { namespace_id: '1', simple: { limit: knocks, period: 60 } } },
    outboundService: net,
    handleRuntimeStdio(out, err) { for (const s of [out, err]) s.on('data', d => logs.push(String(d))); },
    serviceBindings: { SECURITY: async req => {
      const t = /^Bearer u-(\w+)/.exec(req.headers.get('Authorization') || '');
      if (!t) return J({ error: 'unauthorized' }, 401);
      if (new URL(req.url).pathname === '/v1/watch/invite') { const to = (await req.json()).to; return J({ user: { id: 'acc_' + to, name: to, username: to }, mailed: true }); }
      return J({ user: { id: 'acc_' + t[1], name: t[1] } });
    } },
  });
}
const client = mf => ({
  mf,
  keys: new Map(),      // 房间码 → 邀请链接里的钥匙：平常的朋友是点着链接来的
  async call(method, p, who, body, headers = {}) {
    const r = await mf.dispatchFetch('https://watch.cuven.us' + p, { method, headers: { ...(who ? { Authorization: 'Bearer u-' + who } : {}), ...headers }, ...(body == null ? {} : { body: typeof body === 'string' ? body : JSON.stringify(body) }) });
    const raw = Buffer.from(await r.arrayBuffer());
    let data = null;
    try { data = JSON.parse(raw); } catch {}
    if (p === '/v1/rooms' && r.status === 200) this.keys.set(data.code, new URL(data.url).searchParams.get('key'));
    return { status: r.status, h: r.headers, raw, data, err: data && data.error };
  },
  consent(who, at = Date.now(), withdrawn) { return this.call('PUT', '/v1/servers', who, { consent: { version: 1, at, withdrawn } }); },
  /** 关掉 / 再打开（看见是什么时候关的，再点同意） */
  async again(who) { return this.consent(who, Date.now(), (await this.call('DELETE', '/v1/servers', who)).data.withdrawn); },
  async inside(ns, name, op, data = {}) { const n = await mf.getDurableObjectNamespace(ns); return await n.get(n.idFromName(name)).fetch('https://in/' + op, { method: 'POST', body: JSON.stringify(data) }); },
  trouble(who, op, times) { return this.inside('VAULT', 'vault:acc_' + who, 'film-trouble', { op, times }); },
  async dump(ns, name) { return (await this.inside(ns, name, 'dump')).json(); },
  /** 这个人分享的，和它们的用量，都写着什么（封着的解开来看） */
  async lent(who) { return JSON.stringify([await (await this.inside('VAULT', 'vault:acc_' + who, 'opened', { uid: 'acc_' + who })).json(), (await this.dump('VAULT', 'vault:acc_' + who)).filter(x => x[0].startsWith('u:'))]); },
  /** 账户服务来叫：这个账户注销了 */
  close(who) { return this.call('DELETE', '/v1/admin/servers/acc_' + who, null, null, { 'X-Watch-Admin-Key': ADMIN }); },
  /** 分享一部。sh 里没有令牌的：先来问问有没有现成的登录 */
  async lend(who, sh, days) { const r = await this.call('POST', '/v1/shares', who, { share: sh, days }); if (r.data?.share) { r.id = r.data.share.id; r.key = new URL(r.data.share.url).searchParams.get('key'); } return r; },
  /** 分享了再开一场一起看 */
  async party(who, sh, m = media(1)) { const r = await this.lend(who, sh); return r.key ? Object.assign(await this.call('POST', '/v1/rooms', who, { media: m, key: r.key }), { id: r.id, key: r.key }) : r; },
  /** 打开别人的一份 */
  async take(who, key, dev = 'dev-' + who + '-0001') { const r = await this.call('GET', `/v1/share?key=${key}&d=${dev}`, who); r.share = r.data?.share; r.ticket = r.share?.ticket; return r; },
  /** x：会放分享的影片的 App；key：链接里的钥匙（null：只知道房间码）；hello：接上就打招呼。放的是分享的影片：进来以后自己去打开那一份 */
  async join(code, who, dev = 'dev-' + who + '-0001', x = true, { key = x ? this.keys.get(code) : null, hello = true } = {}) {
    const r = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code}/ws?d=${dev}${x ? '&x=2' : ''}${key ? '&key=' + key : ''}`, { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-' + who } });
    if (r.status !== 101) return { status: r.status, err: (await r.json().catch(() => ({}))).error };
    const all = [], box = [], ws = r.webSocket, c = { ws, all, status: 101, closed: null, send: o => ws.send(JSON.stringify(o)),
      next: (t, ms = 3000) => until(() => { const i = box.findIndex(m => m.t === t); return i >= 0 ? box.splice(i, 1)[0] : null; }, ms) };
    ws.addEventListener('message', e => { all.push(e.data); box.push(JSON.parse(e.data)); });
    ws.addEventListener('close', e => { c.closed = e.code; });
    ws.accept();
    c.hello = async () => {
      c.send({ t: 'hello', device: dev });
      if (x) { c.welcome = await until(() => box.some(m => m.t === 'error') || c.next('welcome', 0)); if (c.welcome === true) c.welcome = null; if (c.welcome?.share) c.ticket = (await this.take(who, c.welcome.share.key, dev)).ticket; }
      return c;
    };
    return hello ? await c.hello() : c;
  },
  /** 收件箱。dev 是空的：老版本的 App，不认得别的设备。name：能被别的设备叫去放片；e：它在 Emby 那里的设备编号 */
  async box(who, dev, name, e) {
    const r = await mf.dispatchFetch('https://watch.cuven.us/v1/inbox/ws?x=2' + (dev ? '&n=1&d=' + dev : '') + (name ? '&m=' + encodeURIComponent(name) : '') + (e ? '&e=' + e : ''), { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-' + who } }), ws = r.webSocket, all = [];
    ws.addEventListener('message', e => all.push(JSON.parse(e.data)));
    ws.accept();
    return { ws, all, send: o => ws.send(typeof o === 'string' ? o : JSON.stringify(o)), of: t => all.filter(m => m.t === t), peers: n => until(() => all.filter(m => m.t === 'peers').at(-1)?.n === n, 2000),
      /** 别的设备说的，一次一行 */
      said: () => all.filter(m => m.t === 'changed').map(m => m.what.join()).join(' | ') };
  },
  film(ticket, n = 0, headers = {}, tail = '') { return this.call('GET', `/v1/share/film/${n}${tail}`, null, null, { 'X-Watch-Token': ticket, ...headers }); },
});
const record = (s, over = {}) => ({ kind: s.kind, name: 'Grandma NAS', base: s.origin, username: 'grandpa', password: 'hunter2 horse', token: s.token, userId: s.user, serverId: s.id, version: s.version, added: 1, updated: Date.now(), lan: false, ...over });
const item = (n, over = {}) => ({ path: `ext:ab12cd34/${n}`, item: String(n), source: 'mediasource_' + n, file: `/Videos/${n}/stream.mkv?static=true&MediaSourceId=mediasource_${n}`, name: `Film ${n}.mkv`, container: 'mkv', size: film.length, duration: 60, subs: [{ index: 3, ext: 'ass', lang: 'zh-Hans', name: '简体' }], ...over });
const share = (s, items = [item(1), item(2)], over = {}) => ({ consent: 1, server: { id: s.at, kind: s.kind, base: s.origin, serverId: s.id, userId: s.user, token: s.token, ...over },
  film: { path: Array.isArray(items) && items.length === 1 && items[0] ? on(s, items[0].path) : `ext:${s.at}/tv/show/1`, title: '外接影片' }, items: Array.isArray(items) ? items.map(i => (i ? { ...i, path: on(s, i.path) } : i)) : items });
/** 一个账户有几台的，各有各的编号（s.at） */
const on = (s, p) => (typeof p === 'string' ? p.replace('ab12cd34', s.at) : p);
const media = (n, over = {}) => ({ path: `ext:ab12cd34/${n}`, title: '外接影片', kind: 'movie', ...over });

const base = windowed(source);
const slowOnes = { CHECK_SOON: 100, CHECK_EVERY: 1200, CHECK_SPREAD: 1, CHECK_GAP: 300, CHECK_RETRY: '[600, 1200, 1800]', CHECK_BLOCKED: 3000, AWAY_GRACE: 1200, FILM_CHECK: 250, FILM_IDLE: 900, FILM_STALE: 700, OWED_RETRY: '[400, 800]' };
const M = client(start(quick(base, { SMALL_TIMEOUT: 1500 })));                                  // 平常的
const F = client(start(quick(base, { ...slowOnes, SMALL_TIMEOUT: 1500 })));                      // 时限缩短的
const L = client(start(quick(base, { FILM_BYTES: 300_000, FILM_SHARE_BYTES: 450_000, FILM_REQS: 5, FILM_FLOWS: 2, FILM_ACCOUNT_FLOWS: 3, FILM_CHECK_BYTES: 1000, FILM_SITES: 3 })));   // 上限缩小的

const parts = {
  async '保管：同意、存取、墓碑、关掉'() {
    const s = emby('https://nas.example.com'), who = 'alice', url = '/v1/servers/ab12cd34';
    let r = await M.call('GET', '/v1/servers', who);
    ok(r.status === 200 && r.data.consent === null && r.data.withdrawn === null && r.data.servers.length === 0, '没同意过：名单是空的');
    r = await M.call('PUT', url, who, record(s));
    ok(r.status === 403 && r.err === 'consent_required' && r.data.withdrawn === null, '没同意过：不收服务器');
    ok((await M.call('POST', '/v1/servers/events', who, { events: [] })).err === 'consent_required', '没同意过：不收遥测');
    ok(!(await M.dump('VAULT', 'vault:acc_alice')).length, '没同意过：什么也没存');
    ok((await M.call('GET', '/v1/servers')).status === 401, '没登录：401');
    ok((await M.call('PUT', '/v1/servers', who, { consent: { version: 3, at: 1 } })).err === 'bad_consent', '不认得的同意不收');
    ok((await M.consent(who)).status === 200, '同意');
    const rec = record(s, { lines: [{ base: 'http://192.168.1.2:8096/', name: '家里' }], roots: [{ id: '7', name: '电影', type: 'movies' }], updated: 1000 });
    r = await M.call('PUT', url, who, rec);
    ok(r.status === 200 && r.data.ok, '存一台');
    r = await M.call('GET', '/v1/servers', who);
    const one = r.data.servers[0];
    ok(one.id === 'ab12cd34' && one.kind === 'emby' && one.name === 'Grandma NAS' && one.updated === 1000 && one.status.state === 'unknown' && Array.isArray(one.news), '名单：编号、种类、名字、状态');
    ok(!/nas\.example|192\.168|grandpa|hunter2|tok-|srv\d|usr\d/.test(r.raw), '名单里没有地址、用户名、口令、令牌、编号');
    r = await M.call('GET', '/v1/servers?secrets=1', who);
    const full = r.data.servers[0];
    ok(full.base === s.origin && full.password === 'hunter2 horse' && full.lines[0].base === 'http://192.168.1.2:8096' && full.roots[0].id === '7' && !('token' in full) && !r.raw.includes(s.token), '换设备恢复：带地址、口令、线路、库，不带令牌');
    ok((await M.call('GET', '/v1/servers?secrets=1', 'bob')).data.servers.length === 0, '别的账户看不到');
    r = await M.call('PUT', url, who, { ...rec, updated: 999 });
    ok(r.status === 409 && r.err === 'older', '比存着的旧：不收');
    const dump = JSON.stringify(await M.dump('VAULT', 'vault:acc_alice'));
    ok(![ 'nas.example', '192.168', 'Grandma', 'grandpa', 'hunter2', s.token, s.id, s.user].some(x => dump.includes(x)) && /bytes:A[Q-Za-f]/.test(dump), '存储里是密文：搜不到地址、名字、用户、口令、令牌');
    await M.call('PUT', url, who, { ...rec, updated: 1000 });
    const again = await M.dump('VAULT', 'vault:acc_alice');
    ok(JSON.parse(dump).find(x => x[0].startsWith('s:'))[1] !== again.find(x => x[0].startsWith('s:'))[1], '同样的内容再存一次：密文不一样（每次新的随机数）');
    for (let i = 0; i < 9; i++) await M.call('GET', '/v1/servers?secrets=1', who);
    ok((await M.call('GET', '/v1/servers?secrets=1', who)).status === 429 && (await M.call('GET', '/v1/servers', who)).status === 200, '恢复一天最多 10 次；平常的名单不受影响');
    ok((await M.call('DELETE', url + '?at=500', who)).err === 'older', '移除的时刻比存着的旧：不删');
    ok((await M.call('DELETE', url + '?at=2000', who)).status === 200, '移除');
    r = await M.call('GET', '/v1/servers', who);
    ok(!r.data.servers.length && r.data.removed.ab12cd34 === 2000 && !(await M.dump('VAULT', 'vault:acc_alice')).some(x => /^[smn]:/.test(x[0])), '只留编号和时刻');
    ok((await M.call('PUT', url, who, { ...rec, updated: 1500 })).err === 'removed' && (await M.call('PUT', url, who, { ...rec, updated: 3000 })).status === 200, '比墓碑旧的不收，新的收');
    ok(!('ab12cd34' in (await M.call('GET', '/v1/servers', who)).data.removed), '加回来：墓碑去掉');
    r = await M.call('DELETE', '/v1/servers', who);
    const w = r.data.withdrawn;
    const rest = Object.fromEntries(await M.dump('VAULT', 'vault:acc_alice'));
    ok(r.data.ok && w > 0 && Object.keys(rest).join() === 'quota,withdrawn' && rest.withdrawn === w && Object.values(rest.quota).every(n => typeof n === 'number'), '关掉：存储里只剩关掉的时刻，和今天用了几次（只有数字）');
    ok((await M.call('DELETE', '/v1/servers', who)).data.withdrawn === w, '再关一次：照样成功，时刻不变');
    r = await M.call('PUT', url, who, { ...rec, updated: Date.now() });
    ok(r.err === 'consent_required' && r.data.withdrawn === w, '关掉以后：不收，告诉是什么时候关的');
    r = await M.consent(who, Date.now() + 5000);
    ok(r.err === 'withdrawn' && r.data.withdrawn === w && (await M.consent(who, w - 1)).err === 'withdrawn' && (await M.consent(who, Date.now(), w - 1)).err === 'withdrawn', '没看见它关了的设备再交来的同意不算，钟快了也不算；告诉是什么时候关的');
    ok((await M.consent(who, w - 5000, w)).status === 200 && (await M.call('GET', '/v1/servers', who)).data.consent.at > w, '看见了、又点了同意的才算');
  },

  async '保管：写错的、太多的、太大的'() {
    const s = emby('https://limits.example.com'), who = 'carl';
    await M.consent(who);
    const put = (over, id = 'aaaa0000') => M.call('PUT', '/v1/servers/' + id, who, record(s, over));
    const bad = { kind: [{ kind: 'plex' }], 地址: [{ base: 'ftp://a.example.com' }, { base: 'javascript:alert(1)' }, { base: 'https://u:p@a.example.com' }, { base: 'https://@a.example.com' }, { base: 'https://a.example.com/#x' }, { base: 'https://a.example.com/\\x' }, { base: 'https://a.example.com/a b' },
      { base: 'https://a.example.com/?a=1' }, { base: 'https://security.cuven.us' }, { base: 'https://CUVEN.us.' }, { base: 'https://x.workers.dev' }, { base: 'https:a.example.com' }, { base: 'https://' + 'a'.repeat(600) + '.com' }, { base: 5 }],
      令牌: [{ token: 'a\r\nX-Evil: 1' }, { token: 'a"b"c"d"e' }, { userId: '../x' }, { serverId: 'a/b' }], 其他: [{ updated: 'x' }, { updated: -1 }, { lines: Array(11).fill({ base: s.origin }) }, { roots: Array(201).fill({ id: '1' }) }, { lines: 'x' }, { password: 'x'.repeat(2000) }] };
    for (const [name, list] of Object.entries(bad)) {
      const codes = await Promise.all(list.map(o => put(o)));
      ok(codes.every(r => r.status === 400), `${name}写得不对的 ${list.length} 种：都不收`);
    }
    ok((await M.call('PUT', '/v1/servers/ZZZZ', who, record(s))).status === 404 && (await M.call('PUT', '/v1/servers/ab12cd3g', who, record(s))).status === 404, '编号不是 8 位十六进制：没有这个接口');
    let r = await put({ name: 'x'.repeat(70_000) });
    ok(r.status === 413 && r.err === 'too_large', '超过 64 KB：413');
    const deep = '{"a":'.repeat(40) + '1' + '}'.repeat(40);
    ok((await M.call('PUT', '/v1/servers/aaaa0000', who, deep)).err === 'bad_json' && (await M.call('PUT', '/v1/servers/aaaa0000', who, '[1]')).err === 'bad_json' && (await M.call('PUT', '/v1/servers/aaaa0000', who, `{"a":[${'1,'.repeat(20000)}1]}`)).err === 'bad_json', '太深、不是对象、东西太多：不收');
    const many = await Promise.all(Array.from({ length: 24 }, (_, i) => put({ name: 'a\u0000b\u202ec\nd', updated: 5 }, (0xbbbb0000 + i).toString(16))));
    ok(many.filter(x => x.status === 200).length === 20 && many.filter(x => x.err === 'too_many').length === 4, '同时来 24 台：只收 20 台');
    ok((await M.call('GET', '/v1/servers', who)).data.servers[0].name === 'a b c d', '名字里的控制字符去掉');
    const codes = [], one = (0xbbbb0000 + many.findIndex(x => x.status === 200)).toString(16);     // 收下的是哪 20 台不一定
    for (let i = 0; i < 190; i += 38) codes.push(...await Promise.all(Array.from({ length: 38 }, () => put({ updated: 6 }, one))));
    ok(codes.filter(x => x.status === 429).length >= 5 && (await M.call('DELETE', `/v1/servers/${one}?at=99`, who)).status === 200, '一天写 200 次：再写 429；删照样能删');
  },

  async '没有 VAULT_KEY、换了钥匙'() {
    const n = client(start(base, { bindings: { VAULT_KEY: '' } }));
    const s = emby('https://nokey.example.com');
    const r = await Promise.all([n.consent('dan'), n.call('GET', '/v1/servers', 'dan'), n.call('PUT', '/v1/servers/ab12cd34', 'dan', record(s)), n.call('POST', '/v1/servers/events', 'dan', { events: [] }), n.lend('dan', share(s)), n.call('GET', '/v1/shares', 'dan'), n.call('PUT', '/v1/shares/aaaaaaaaaaaa', 'dan', { days: 7 }), n.call('POST', '/v1/rooms', 'dan', { media: media(1), key: 'A'.repeat(130) })]);
    ok(r.every(x => x.status === 503 && x.err === 'cloud_unavailable'), '没有机密：保管、分享回 503 ' + r.map(x => x.err || x.status));
    ok((await n.call('POST', '/v1/rooms', 'dan', { media: media(1) })).status === 200 && (await n.call('DELETE', '/v1/servers', 'dan')).status === 200, '没有机密：平常的一起看照常，删照样能删');
    await n.mf.dispose();
    // 换了钥匙：旧的解不开，当没有，不报错
    const dir = fs.mkdtempSync(path.join(process.cwd(), 'vault-'));
    const opt = k => ({ modules: true, script: quick(base, { CHECK_SOON: 1500 }), compatibilityDate: '2026-07-01', durableObjects: { WATCH: 'WatchRoom', INBOX: 'WatchInbox', VAULT: 'ServerVault', SERVERS: 'ServerIndex' }, durableObjectsPersist: dir, bindings: { VAULT_KEY: k }, outboundService: net, serviceBindings: { SECURITY: () => J({ user: { id: 'acc_eve', name: 'eve' } }) } });
    let c = client(new Miniflare(opt(KEY)));
    await c.consent('eve'); await c.call('PUT', '/v1/servers/ab12cd34', 'eve', record(s));
    ok((await c.call('GET', '/v1/servers', 'eve')).data.servers.length === 1, '（存了一台）');
    await c.mf.dispose();
    c = client(new Miniflare(opt(Buffer.alloc(32, 9).toString('base64'))));
    const x = await c.call('GET', '/v1/servers', 'eve');
    ok(x.status === 200 && x.data.servers.length === 0, '钥匙不对：当没有，不报错');
    ok((await c.call('PUT', '/v1/servers/ab12cd34', 'eve', record(s))).status === 200 && (await c.call('GET', '/v1/servers', 'eve')).data.servers.length === 1, '再存一次就好');
    await c.mf.dispose();
    // 存着东西、到点该查了，机密却不见了：不一直醒着
    c = client(new Miniflare({ ...opt(''), handleRuntimeStdio(out, err) { for (const s of [out, err]) s.on('data', d => logs.push(String(d).replaceAll('ring', 'RING'))); } }));
    await c.call('GET', '/v1/health');
    await sleep(3500);
    const n1 = logs.join('').split('RING').length - 1;
    ok(n1 > 0 && n1 <= 2, '机密不见了：到点醒一次，然后一小时看一次 ' + n1);
    ok((await c.call('DELETE', '/v1/servers', 'eve')).data.ok && (await c.dump('VAULT', 'vault:acc_eve')).map(x => x[0]).join() === 'quota,withdrawn', '机密不见了：照样关得掉，删光');
    await c.mf.dispose();
    fs.rmSync(dir, { recursive: true });
  },

  async '一台叫另一台放片、当它的遥控器'() {
    const who = 'rita', A = 'phone-aaaa-0001', B = 'tablet-bbbb-0002', C = 'other-cccc-0003', film = '/ram/沙丘：第二部 (2024)/Dune.Part.Two.mkv';
    const a = await M.box(who, A, 'iPhone Duo', 'ab12cd34ab12cd34'), last = c => c.of('peers').at(-1), casts = c => c.of('cast');
    ok(await a.peers(0) && last(a).list.length === 0, '只有一台：没有叫得到的');
    const old = await M.box(who, C), b = await M.box(who, B, ' iPad\u202e Pro\n13 英寸' + '长'.repeat(60), 'https://nas');
    ok(await a.peers(2) && last(a).list.length === 1 && last(a).list[0].id === B && last(a).list[0].name.startsWith('iPad Pro 13 英寸') && last(a).list[0].name.length === 40 && !('e' in last(a).list[0]), '来了一台：说得出名字；写得不对的编号不要；没报名字的（老版本）不列 ' + JSON.stringify(last(a)));
    ok(await b.peers(2) && last(b).list[0].e === 'ab12cd34ab12cd34' && await old.peers(2) && !('list' in last(old)), '那一台也看得见这一台；老版本照旧只有几台');
    a.send({ t: 'cast', to: B, do: 'play', k: 7, path: film, series: '', at: 1830.5, len: 9960, ep: 2.5, title: '沙丘', url: 'https://nas.example.com', on: 'https://x' });
    ok(await until(() => casts(b).length === 1) && JSON.stringify(casts(b)[0]) === JSON.stringify({ t: 'cast', from: A, do: 'play', k: 7, path: film, at: 1830.5, len: 9960 }), '放哪一部、从第几秒：转过去，认不得的几样不带 ' + JSON.stringify(casts(b)[0]));
    b.send({ t: 'cast', to: A, do: 'state', k: 7, on: 'playing', path: film, at: 1831, len: 9960 });
    ok(await until(() => casts(a).length === 1) && casts(a)[0].from === B && casts(a)[0].on === 'playing' && casts(a)[0].at === 1831, '回话也转得回来');
    await sleep(80);
    ok(!casts(old).length && casts(b).length === 1, '只给那一台，别的听不到');
    for (const x of [{ do: 'format' }, { do: 'play' }, { do: 'play', path: 'a\nb' }, { do: 'play', path: 'x'.repeat(1001) }, { do: 'play', path: ['/ram/a'] }]) a.send({ t: 'cast', to: B, ...x });
    a.send({ t: 'cast', to: A, do: 'ask' }); a.send({ t: 'cast', to: ['x'], do: 'ask' }); a.send({ t: 'cast', do: 'ask' }); old.send({ t: 'cast', to: B, do: 'stop' });
    a.send(JSON.stringify({ t: 'cast', to: B, do: 'ask', pad: 'x'.repeat(3000) }));
    a.send({ t: 'cast', to: B, do: 'seek', at: -1, k: 8 }); a.send({ t: 'cast', to: B, do: 'seek', at: 'NaN', k: 9 }); a.send({ t: 'cast', to: B, do: 'seek', at: 60, k: 10 });
    ok(await until(() => casts(b).some(m => m.k === 10)) && casts(b).slice(1).map(m => m.k + ':' + m.at).join() === '8:undefined,9:undefined,10:60', '写错的、对自己说的、没报名字的说的：不转 ' + JSON.stringify(casts(b).slice(1)));
    a.send({ t: 'cast', to: C, do: 'play', path: film, k: 11 }); a.send({ t: 'cast', to: 'nobody-0009', do: 'ask', k: 12 }); a.send({ t: 'cast', to: 'nobody-0009', do: 'state', k: 13, on: 'idle' });
    ok(await until(() => casts(a).filter(m => m.do === 'gone').length === 2) && casts(a).filter(m => m.do === 'gone').map(m => m.k).join() === '11,12', '叫不到的马上说（老版本的也叫不到）；回话的不用');
    const stranger = await M.box('mallory', 'evil-dddd-0004', 'iPhone');
    ok(await stranger.peers(0) && last(stranger).list.length === 0, '别的账户看不见');
    stranger.send({ t: 'cast', to: B, do: 'stop' });
    ok(await until(() => casts(stranger).some(m => m.do === 'gone')) && !casts(b).some(m => m.do === 'stop'), '也叫不动');
    const b2 = await M.box(who, B, 'iPad');
    ok(await until(() => last(a).list.length === 1 && last(a).list[0].name === 'iPad'), '同一台重连：只列一次，用新的 ' + JSON.stringify(last(a)));
    const had = casts(b2).length;
    for (let i = 0; i < 120; i++) a.send({ t: 'cast', to: B, do: 'ask', k: 100 + i });
    await until(() => casts(b2).length >= 60); await sleep(250);
    ok(casts(b2).length - had > 50 && casts(b2).length - had < 90, '一分钟最多转这么多句 ' + casts(b2).length);
    a.send({ t: 'changed', what: ['progress'] });
    ok(await until(() => b2.said() === 'progress'), '说多了一种，别的照说');
    b2.ws.close(1000); b.ws.close(1000);
    ok(await a.peers(1) && last(a).list.length === 0, '那台走了：叫不到了');
    ok((await M.dump('INBOX', 'inbox:acc_' + who)).length === 0, '一个字都没存');
    ok(!/沙丘|Dune/.test(logs.join('')), '日志里也没有');
  },

  async '几台设备互相叫一声'() {
    const who = 'nina', A = 'device-aaaa-0001', B = 'device-bbbb-0002', C = 'device-cccc-0003';
    const a = await M.box(who, A);
    ok(await a.peers(0), '只有一台：告诉它没有别的，不用发');
    const old = await M.box(who), b = await M.box(who, B);
    ok(await a.peers(1) && await b.peers(1), '又来一台：两边都知道');
    a.send({ t: 'changed', what: ['progress', 'state:ab12cd34', 'progress', 'title:沙丘', 'https://nas.example.com', 7] });
    ok(await until(() => b.said()) && b.said() === 'progress,state:ab12cd34', '只转认得的那几个词 ' + b.said());
    await sleep(100);
    ok(!a.said() && !old.of('changed').length && !old.of('peers').length, '不转给自己，老版本的收不到不认得的');
    const again = await M.box(who, A);
    ok(await again.peers(1) && await b.peers(1), '同一台重连，断的那条还没关：不当成两台');
    again.send({ t: 'changed', what: ['watchlist'] });
    ok(await until(() => b.said().endsWith('watchlist')) && !a.said(), '也不转给自己还没关的那条');
    for (const x of ['null', '[]', '{"t":"changed"}', '{"t":"changed","what":"progress"}', JSON.stringify({ t: 'changed', what: Array(30).fill('progress') }), JSON.stringify({ t: 'changed', what: ['progress'], pad: 'x'.repeat(1200) }), '{']) again.send(x);
    old.send({ t: 'changed', what: ['progress'] });
    await sleep(150);
    ok(b.of('changed').length === 2, '写错的、太长的、没报设备的：不转');
    for (let i = 0; i < 40; i++) again.send({ t: 'changed', what: ['external'] });
    await until(() => b.of('changed').length >= 31); await sleep(200);
    ok(b.of('changed').length === 31, '一分钟最多三十次 ' + b.of('changed').length);
    b.ws.close(1000); a.ws.close(1000);
    ok(await again.peers(0), '那台走了：又没有别的了');
    // 服务器、分享、收到的分享变了：云端来说
    const s = emby('https://nudge.example.com'), url = '/v1/servers/ab12cd34', d = await M.box(who, B), from = h => ({ 'X-Watch-Device': h }), said = async (box, what, m) => { ok(await until(() => box.said() === what, 1500) && (await sleep(60), box.said() === what), m + '：' + box.said()); box.all.length = 0; };
    await d.peers(1);
    again.all.length = 0; d.all.length = 0;
    await M.consent(who);
    await M.call('PUT', url, who, record(s, { updated: 1000 }), from(A));
    await said(d, 'servers', '加了一台：叫别的设备来拿'); ok(!again.said(), '不叫刚加的那台');
    await M.call('PUT', url, who, record(s, { updated: 1001, token: 'tok-another-1234', version: '4.10.4' }), from(A));
    await said(d, '', '只换了令牌、版本：各台自己的事');
    s.token = 'tok-another-1234';
    await M.call('PUT', url, who, record(s, { updated: 1002, name: '新名字', token: s.token }));
    await said(d, 'servers', '改了名字'); await said(again, 'servers', '没说是哪台改的：都叫');
    const lent = await M.lend(who, share(s)), g1 = await M.box('gina', C);
    await said(d, 'shares', '分享了一部');
    again.all.length = 0;
    await g1.peers(0);
    const g2 = await M.box('gina', B);
    await g2.peers(1); g1.all.length = 0;
    await M.take('gina', lent.key, B);
    await said(g1, 'gifts', '收到了一份：TA 的别的设备也去看'); ok(!g2.said(), '打开的那台不用');
    await M.call('PUT', '/v1/shares/' + lent.id, who, { days: 7 }, from(B));
    await said(g1, 'gifts', '对方改了有效期'); ok(await until(() => again.said() === 'shares') && !d.said(), '分享的人自己的别的设备也知道');
    again.all.length = 0; g2.all.length = 0;
    await M.call('DELETE', '/v1/shares/' + lent.id, who, null, from(B));
    await said(g1, 'gifts', '停止分享：打开过的人马上知道'); await said(again, 'shares', '停止分享');
    const two = await M.lend(who, share(s, [item(1), item(2)], { token: undefined })); await M.take('gina', two.key, B); await until(() => g1.said()); g1.all.length = 0;
    await M.call('DELETE', '/v1/share/' + two.id, 'gina', null, from(C));
    await said(g2, 'gifts', '不要了：TA 的别的设备也去掉'); ok(!g1.said(), '点的那台不用');
    d.all.length = 0; again.all.length = 0;
    await M.call('DELETE', url + '?at=' + (Date.now() + 1), who, null, from(A));
    await said(d, 'servers', '移除了一台');
    const kept = JSON.stringify(await M.dump('INBOX', 'inbox:acc_nina'));
    ok(kept === '[]', '叫一声不留下什么 ' + kept);
    ok(!/example|tok-|Grandma|外接/.test(JSON.stringify([again.all, d.all, g1.all, g2.all])), '里面没有地址、片名');
    for (const x of [again, d, old, g1, g2]) x.ws.close(1000);
  },

  async '监控：换一条线路、变了就说'() {
    const id = 'multilineabcdef0', main = emby('https://main.example.com', { id }), who = 'lina', dead = 'https://dead.example.com', url = '/v1/servers/b0000000';
    const spare = emby('https://spare.example.com', { id, kind: 'jellyfin' }), wrong = emby('https://wrong.example.com'), far = emby('https://far.example.com', { id });
    let down = true;
    main.over['/System'] = () => (down ? new Response('bad gateway', { status: 502 }) : null);
    const lines = [{ base: 'http://192.168.1.2:8096' }, { base: main.origin }, { base: dead }, { base: 'https://self.example.com', trusted: 'ab'.repeat(32) }, { base: wrong.origin }, { base: spare.origin + '/' }, { base: far.origin }];
    const app = await F.box(who, 'device-lina-0001');
    await F.consent(who);
    await F.call('PUT', url, who, record(main, { lines, updated: 1 }), { 'X-Watch-Device': 'device-lina-0001' });
    const get = async () => (await F.call('GET', '/v1/servers', who)).data.servers[0], at = h => wire.filter(x => x.host === h);
    const one = await until(async () => { const x = await get(); return x.status.checked && x.status; });
    // App 的 ExternalPath.hash('https://spare.example.com')，拿 Swift 算的
    ok(one.state === 'down' && one.line === 'bf1c88bbe457b9bd', '主要的那条不通：说哪一条还通 ' + JSON.stringify(one));
    ok(!JSON.stringify(await get()).includes('example.com'), '名单里还是没有地址');
    ok(at('spare.example.com').every(x => x.path.endsWith('/System/Info/Public') && !x.h.authorization && !x.h['x-emby-token']), '只问是不是这台，不带令牌');
    ok(at('dead.example.com').length && at('wrong.example.com').length && !at('self.example.com').length && !at('192.168.1.2:8096').length && !at('far.example.com').length, '家里的、自签证书的不问，有一条通了就不再往下问');
    ok(!app.said(), '头一次查的不说');
    down = false;
    ok(await until(async () => (await get()).status.state === 'up') && !('line' in (await get()).status), '好了：不再写别的线路');
    ok(await until(() => app.said() === 'servers'), '在线没有变了：开着的 App 马上知道 ' + app.said());
    const n = at('spare.example.com').length;
    await sleep(1500);
    ok(at('spare.example.com').length === n, '主要的那条通着：别的一次也不问');
    // 新加入的
    app.all.length = 0;
    main.items = [{ Id: '11', Type: 'Movie', Name: 'One', DateCreated: '2026-12-01T00:00:00Z' }];
    await until(async () => (await get()).news.length === 1); await sleep(100);
    ok(!app.said(), '头一回看到的那几部不说');
    main.items = [{ Id: '12', Type: 'Movie', Name: 'Two', DateCreated: '2026-12-02T00:00:00Z' }, ...main.items];
    ok(await until(() => app.said() === 'servers', 4000), '有新加入的：说一声');
    await sleep(1500); ok(app.of('changed').length === 1, '没有别的变化：不再说');
    // 全都不通、换过线路的名单
    down = true; spare.over['/System'] = far.over['/System'] = () => new Response('x', { status: 503 });
    ok(await until(async () => (await get()).status.state === 'down') && !('line' in (await get()).status), '都不通：没有可说的');
    // 令牌云端不认了，App 说刚问过、服务器认：接着用
    const shy = emby('https://shy.example.com', { items: main.items }), u2 = '/v1/servers/b1000000';
    shy.dead.add(shy.token);
    await F.call('PUT', u2, who, record(shy, { updated: 1 }));
    const two = async () => (await F.call('GET', '/v1/servers', who)).data.servers.find(x => x.id === 'b1000000').status.state;
    ok(await until(async () => await two() === 'signin'), '令牌不认了');
    shy.dead.clear();
    await F.call('PUT', u2, who, record(shy, { updated: 2 })); await sleep(700);
    ok(await two() === 'signin', '同一个令牌又交一次：不当它好了');
    await F.call('PUT', u2, who, { ...record(shy, { updated: 3 }), proved: true });
    ok(await until(async () => await two() === 'up'), 'App 说刚问过：再用它查');
    app.ws.close(1000);
  },

  async '监控'() {
    const items = [{ Id: '11', Type: 'Movie', Name: 'Secret Film', ProductionYear: 1999, ProviderIds: { Tmdb: '603' }, DateCreated: '2026-12-01T00:00:00.0000000Z' }, { Id: '12', Type: 'Series', Name: '某剧', DateCreated: '2026-12-02T00:00:00Z' }, { Id: '../x', Type: 'Movie', Name: 'bad' }, { Id: '13', Type: 'Video', Name: '家庭视频' }];
    const good = emby('https://good.example.com', { items }), jf = emby('https://jf.example.com', { kind: 'jellyfin', items }), plain = emby('http://plain.example.com', { items }), old = emby('https://expired.example.com', { items }),
      wall = emby('https://wall.example.com'), other = emby('https://other.example.com'), hop = emby('https://hop.example.com', { items }), flaky = emby('https://flaky.example.com');
    old.dead.add(old.token);
    wall.over['/System'] = () => new Response('<html>Just a moment', { status: 403, headers: { 'cf-mitigated': 'challenge' } });
    hosts.set('https://evil.example.net', () => J({ Id: hop.id, Version: '4.9.1' }));
    hop.over['/System'] = u => new Response(null, { status: 302, headers: { Location: 'https://evil.example.net' + u.pathname } });
    hop.over['/Items'] = u => new Response(null, { status: 302, headers: { Location: 'https://evil.example.net/x' } });
    let down = true;
    flaky.over['/System'] = () => (down ? new Response('bad gateway', { status: 502 }) : null);
    hosts.set('https://dav.example.com', () => new Response('login', { status: 401 }));
    const who = 'mona', list = { a0: good, a1: jf, a2: plain, a3: old, a4: wall, a5: other, a6: hop, a7: flaky };
    await F.consent(who);
    for (const [k, s] of Object.entries(list)) await F.call('PUT', `/v1/servers/${k}000000`, who, record(s, k === 'a5' ? { serverId: 'somebodyelse' } : k === 'a0' ? { roots: [{ id: '5', name: 'm', type: 'movies' }, { id: '6', name: 's', type: 'tvshows' }, { id: '8', name: 'home', type: 'homevideos' }] } : {}));
    await F.call('PUT', '/v1/servers/a8000000', who, { kind: 'webdav', name: 'dav', base: 'https://dav.example.com/dav', username: 'grandpa', password: 'hunter2 horse', updated: 5 });
    await F.call('PUT', '/v1/servers/a9000000', who, record(good, { base: 'http://192.168.1.9:8096' }));
    await F.call('PUT', '/v1/servers/aa000000', who, record(good, { base: 'https://nas.example.org', lan: true }));
    const get = async () => Object.fromEntries((await F.call('GET', '/v1/servers', who)).data.servers.map(x => [x.id.slice(0, 2), x]));
    await until(async () => { const g = await get(); return Object.entries(g).every(([k, x]) => x.status.checked || k === 'a9' || k === 'aa'); });
    let g = await get();
    const states = Object.fromEntries(Object.entries(g).map(([k, x]) => [k, x.status.state]));
    ok(JSON.stringify(states) === JSON.stringify({ a0: 'up', a1: 'up', a2: 'up', a3: 'signin', a4: 'blocked', a5: 'down', a6: 'up', a7: 'down', a8: 'up', a9: 'lan', aa: 'lan' }), '在线 / 要登录 / 被拦 / 不是这台 / 连不上 / 只在家里：' + JSON.stringify(states));
    ok(g.a0.status.version === '4.10.3.0' && g.a0.status.ms >= 0 && g.a0.status.since > 0, '版本、毫秒、什么时候起');
    const n = g.a1.news;
    ok(n.length === 2 && n[0].title === '某剧' && n[0].kind === 'show' && n[1].tmdb === 603 && n[1].year === 1999 && n[1].added === Date.parse('2026-12-01'), '新加入的：电影和剧，编号不对的、家庭视频不要');
    const at = h => wire.filter(x => x.host === h);
    ok(at('plain.example.com').length && at('plain.example.com').every(x => !JSON.stringify(x).includes(plain.token) && x.path.endsWith('/Public')), 'http 的：只看在不在线，不带令牌');
    ok(at('evil.example.net').length && at('evil.example.net').every(x => !JSON.stringify(x).includes(hop.token) && !x.h.authorization), '跳到别的主机：令牌没跟过去');
    ok(!at('192.168.1.9:8096').length && !at('nas.example.org').length, '只在家里的：一次也没去');
    ok(at('dav.example.com').length && at('dav.example.com').every(x => x.method === 'PROPFIND' && x.h.depth === '0' && !x.h.authorization), 'WebDAV：PROPFIND，不带口令');
    ok(at('other.example.com').every(x => x.path.endsWith('/Public')), '编号对不上的：令牌不给');
    ok(at('good.example.com').every(x => x.h['user-agent'] === 'CuvenMax-Cloud/1' && !/Device=/.test(x.h.authorization || '')), '报自己的名字，不改用户设备在服务器上的名字');
    ok(!wire.some(x => /AuthenticateByName/.test(x.path) || JSON.stringify(x).includes('hunter2')), '从不拿密码去登录');
    await sleep(3000);
    ok(at('expired.example.com').filter(x => x.path.endsWith('/Items')).length === 1 && at('expired.example.com').length > 1, '401 以后：不再用那个令牌，在不在线照查');
    ok(new Set(at('good.example.com').map(x => new URL(x.url).searchParams.get('ParentId')).filter(Boolean)).size === 2, '挑过库的：一次问一个，轮着来，家庭视频的库不问');
    const calls = at('good.example.com'), rounds = calls.filter(x => x.path.endsWith('/Public'));
    ok(rounds.length >= 2 && calls.length <= rounds.length * 2 && rounds.slice(1).every((x, i) => x.at - rounds[i].at >= 1100), '每一轮最多两个请求，隔够了才下一轮');
    down = false;
    ok(await until(async () => (await get()).a7.status.state === 'up'), '连不上的：过一会儿再试，好了就写在线');
    const raw = JSON.stringify(await F.dump('VAULT', 'vault:acc_mona'));
    ok(!/Secret Film|某剧|good\.example/.test(raw), '新加入的片名也是密文');
    // 换了新的令牌：接着用
    old.token = 'tok-renewed-99887766'; old.dead.clear();
    await F.call('PUT', '/v1/servers/a3000000', who, record(old));
    ok(await until(async () => (await get()).a3.status.state === 'up'), 'App 交来新的令牌：接着查');
    // 后台界面
    let r = await F.call('GET', '/v1/admin/servers', null, null, { 'X-Watch-Admin': ADMIN });
    ok(r.data.accounts >= 1 && r.data.kinds.emby >= 7 && r.data.states.up >= 1 && r.data.versions.some(v => v.kind === 'emby' && v.version === '4.10' && v.count >= 5) && r.data.checked > 0, '后台界面：合计');
    r = await F.call('GET', '/v1/admin/servers/acc_mona', null, null, { 'X-Watch-Admin': ADMIN });
    ok(r.data.servers.length === 11 && !/example|Grandma|grandpa|hunter|tok-|srv|usr|Secret|某剧|a0000000/.test(r.raw), '后台界面：一个账户的，没有地址、名字、口令、令牌、片名、编号');
    ok((await F.call('GET', '/v1/admin/servers', null, null, { 'X-Watch-Admin': ADMIN + 'x' })).status === 404 && (await F.call('GET', '/v1/admin/servers/acc_mona', who)).status === 404, '密钥不对、拿账户令牌来：当没有这个接口');
    // 查到一半关掉
    let go; const gate = new Promise(res => { go = res; });
    good.over['/System'] = async () => { await gate; return null; };
    const n0 = at('good.example.com').length;
    await until(() => at('good.example.com').length > n0, 5000);
    await F.call('DELETE', '/v1/servers', who);
    go();
    await sleep(300);
    const mark = wire.length;
    await sleep(1800);
    const left = await F.dump('VAULT', 'vault:acc_mona');
    ok(left.map(x => x[0]).join() === 'quota,withdrawn' && !wire.slice(mark).some(x => Object.values(list).some(s => s.origin.endsWith(x.host))), '正查着时关掉：结果不写回去，以后一次也不查');
    r = await F.call('GET', '/v1/admin/servers', null, null, { 'X-Watch-Admin': ADMIN });
    ok(!(r.data.states.lan), '关掉以后：合计里没有这个账户了');
  },

  async '停了 30 天的账户'() {
    const c = client(start(quick(base, { ...slowOnes, IDLE_MAX: 1500, CHECK_EVERY: 300 })));
    const s = emby('https://idle.example.com');
    await c.consent('ida'); await c.call('PUT', '/v1/servers/ab12cd34', 'ida', record(s));
    await sleep(2500);
    const n = wire.filter(x => x.host === 'idle.example.com').length;
    await sleep(1200);
    ok(n > 0 && wire.filter(x => x.host === 'idle.example.com').length === n, '很久没有 App 来过：不再查');
    await c.mf.dispose();
  },

  async '遥测'() {
    const who = 'tele', now = Date.now();
    await M.consent(who);
    const e = { server: 'ab12cd34', kind: 'emby', version: '4.10.3.0', at: now, what: 'play', ok: false, ms: 840, code: 'http 502', how: 'direct', container: 'mkv', video: 'hevc', audio: 'truehd' };
    let r = await M.call('POST', '/v1/servers/events', who, { app: '8.4.0', events: [e, { ...e, ok: true }, { ...e, title: 'Secret Film', url: 'https://nas.example.com', container: 'My Home Movie.mkv', code: 'unsupported Secret Film', version: 'nas.example.com', server: 'https://x', how: '../../' }, { ...e, code: 'Secret Film' }, { ...e, kind: 'plex' }, 5, null] });
    ok(r.status === 204 && !r.raw.length, '收下，回 204');
    const raw = JSON.stringify((await M.dump('VAULT', 'vault:acc_tele')).find(x => x[0] === 'events')[1]);
    ok(JSON.parse(raw).length === 4 && !/Secret|nas\.example|Home Movie|https/.test(raw), '只留认得的那几项：片名、地址、文件名混在哪一项里都留不下');
    ok((await M.call('POST', '/v1/servers/events', who, { events: Array(51).fill(e) })).status === 400, '一次最多 50 条');
    await Promise.all(Array.from({ length: 5 }, () => M.call('POST', '/v1/servers/events', who, { events: Array(50).fill(e) })));
    ok((await M.dump('VAULT', 'vault:acc_tele')).find(x => x[0] === 'events')[1].length === 200, '最多留 200 条');
    r = await M.call('GET', '/v1/admin/servers', null, null, { 'X-Watch-Admin': ADMIN });
    const x = r.data.errors.find(v => v.code === 'http 502');
    ok(x.kind === 'emby' && x.version === '4.10' && x.what === 'play' && x.count === 251 && r.data.errors.some(v => v.code === 'unsupported') && r.data.errors.some(v => v.code === 'other') && !/Secret/.test(r.raw), '合计：哪一种、哪个版本、什么错、几次');
  },

  async '地址：绕不进来'() {
    const who = 'host1', s = emby('https://addr.example.com');
    await M.consent(who);
    const refuse = async bases => (await Promise.all(bases.map(b => M.lend(who, share(s, undefined, { base: b }))))).map((r, i) => (r.status === 200 || !['share_unreachable', 'share_invalid'].includes(r.err) ? bases[i] + ' → ' + (r.err || r.status) : null)).filter(Boolean);
    const sent = () => wire.filter(x => !x.host.endsWith('.example.com') || x.host === 'addr.example.com').filter(x => !/example\.(net|org)$|\.test$/.test(x.host)).length, n = sent();
    const list = ['http://127.0.0.1:18097', 'http://192.168.1.2', 'http://2130706433', 'http://0x7f.1', 'http://0177.0.0.1', 'http://127.1', 'http://[::1]', 'http://[::ffff:127.0.0.1]', 'http://[::ffff:7f00:1]', 'http://169.254.169.254', 'http://１２７.0.0.1', 'http://127.0.0.1.', 'http://8.8.8.8', 'http://%31%32%37.0.0.1',
      'http://localhost', 'http://LOCALHOST:80', 'http://a.localhost', 'http://localhost.', 'http://nas', 'http://nas.local', 'http://NAS.LOCAL', 'http://nas.local.', 'http://x.internal', 'http://x.lan', 'http://x.home.arpa', 'http://nas。local',
      'https://watch.cuven.us', 'https://CUVEN.US', 'https://cuven.us.', 'https://a.cuven.online', 'https://x.workers.dev', 'https://cuven%2eus', 'https://ⓒuven.us',
      'https://u:p@addr.example.com', 'https://addr.example.com@127.0.0.1', 'https://addr.example.com#x', 'https://addr.example.com\\@127.0.0.1', 'https://addr.example.com/?x=1', 'ftp://addr.example.com', 'file:///etc/passwd', 'data:text/html,x', '//addr.example.com', 'https:addr.example.com', ' https://addr.example.com', 'https://addr.example.com\n', '', null, {}, ['https://addr.example.com']];
    const slipped = await refuse(list);
    ok(!slipped.length && sent() === n, `${list.length} 种写法都不收，一个请求也没发出去 ${slipped.join('；')}`);
    ok(!source.includes('CLOUD_TEST_ORIGINS:') && !fs.readFileSync(path.join(here, 'deploy.py'), 'utf8').includes('CLOUD_TEST'), '测试开关：发布的脚本里没有');
    // 验过的地址跳到不许去的地方
    let to;
    const via = emby('https://redir.example.com');
    via.over['/System'] = () => new Response(null, { status: 302, headers: { Location: to } });
    const bad = [];
    for (to of ['http://127.0.0.1:18097/', 'https://169.254.169.254/x', 'https://watch.cuven.us/v1/health', 'http://redir.example.com/System/Info/Public', 'https://x:y@addr.example.com/', 'https://nas.local/', 'gopher://a.example.com/', '//localhost/', 'https://addr.example.com/#a']) {
      const from = wire.length, r = await M.lend(who + to.length, share(via));
      if (r.err !== 'consent_required') bad.push(to);
      await M.consent('hop' + to.length);
      const r2 = await M.lend('hop' + to.length, share(via));
      if (r2.err !== 'share_unreachable' || wire.slice(from).some(x => x.host !== 'redir.example.com' && x.host === new URL(to, 'https://redir.example.com').host && x.h['user-agent'] && x.path === new URL(to, 'https://redir.example.com').pathname && x.host !== 'addr.example.com')) bad.push(to);
    }
    ok(!bad.length, '跳到内网、自己的服务、http、带口令的：都不跟 ' + bad.join('；'));
    via.over['/System'] = u => new Response(null, { status: 302, headers: { Location: u.pathname + '?' + (Number(u.search.slice(1)) + 1) } });
    await M.consent('loop');
    const from = wire.length;
    ok((await M.lend('loop', share(via))).err === 'share_unreachable' && wire.slice(from).filter(x => x.host === 'redir.example.com').length === 6, '一直跳：最多跟 5 次');
  },

  async '分享：验、写错的、上限'() {
    const s = emby('https://lend.example.com'), who = 'host2', make = (sh, w = who, days) => M.lend(w, sh, days);
    const ours = () => wire.filter(x => x.host === 'lend.example.com').length;
    ok((await make(share(s))).err === 'consent_required', '云端没同意过：不收');
    await M.consent(who);
    ok((await make({ ...share(s), consent: undefined })).err === 'consent_required', '没带同意：不收');
    const files = ['/Items/1/Download', '/emby/Items/1/Download', '/Videos/1/stream.m3u8?static=true', '/Videos/1/stream.M3U?static=true', '/Videos/1/original.srt', '/Videos/1/original.jpg', '/Videos/1/stream?static=true&container=m3u8', '/Videos/1/stream?static=true&Container=html',
      '/Videos/1/../../etc', '/Videos/1/stream.mkv?static=true&api_key=x', '/Videos/1/stream.mkv', '/Videos/1/stream.mkv?static=false', '/Videos/%2e%2e/stream?static=true', '//evil.example.net/Videos/1/stream?static=true', '/Videos/1/stream.mkv?static=true&static=true', '/Videos/1\\x/stream?static=true', '/Videos/1/stream.mkv?static=true\r\nX: 1', '/Videos/1/stream.mkv?static=true\n', '/Videos/1/master.m3u8', '/Users/1/Items', '/System/Shutdown', '/Items/1/Download?tag=a%0d', '/Items/1/Download#x', '/Items/1/Download/x', '@evil.example.net/Videos/1/stream?static=true', '/emby/emby/Videos/1/stream?static=true', '/Videos/1/stream.mkv?static=true&tag=http://x', '', null, 5];
    const n = ours(), r1 = await Promise.all(files.map(f => make(share(s, [item(1, { file: f })]))));
    ok(r1.every(r => r.err === 'share_invalid') && ours() === n, `影片地址 ${files.length} 种写法都不收 ${files.filter((f, i) => r1[i].err !== 'share_invalid').join('；')}`);
    const good = ['/emby/Videos/1/original.mkv?mediaSourceId=mediasource_1&tag=ab_c.d-1', '/Videos/1/stream.ts?static=true', '/videos/1/stream?Static=TRUE&container=mkv'], r2 = [];
    for (const [i, f] of good.entries()) { await M.consent('fg' + i); r2.push(await make(share(s, [item(1, { file: f })]), 'fg' + i)); }
    ok(r2.every(r => r.status === 200), '认得的写法都收');
    const items = [[], Array.from({ length: 201 }, (_, i) => item(i + 1)), [item(1), item(1)], [item(1), item(2, { path: 'ext:ffffffff/2' })], [item(1, { path: '/片库/a.mkv' })], [item(1, { source: 'a/b' })], [item(1, { item: '../1' })], [item(1, { subs: [{ index: 1, ext: 'exe' }] })], [item(1, { subs: [{ index: '../1', ext: 'srt' }] })], [item(1, { subs: Array(61).fill({ index: 1, ext: 'srt' }) })], 'x', [null]];
    ok((await Promise.all(items.map(i => make(share(s, i))))).every(r => r.err === 'share_invalid'), '清单写得不对的：都不收');
    const films = [null, 'x', { path: 'ext:ab12cd34/1' }, { path: 'ext:ab12cd34/1', title: ' ' }, { path: 'ext:ffffffff/1', title: 'a' }, { path: '/a', title: 'a' }, { path: 'ext:ab12cd34/', title: 'a' }, { path: ['ext:ab12cd34/1'], title: 'a' }];
    ok((await Promise.all(films.map(film => make({ ...share(s, undefined, film == null ? { token: undefined } : {}), film })))).every(r => r.err === 'share_invalid'), '影片写得不对的：都不收');
    for (const over of [{ token: 'a\r\nb: ccccc' }, { token: '' }, { userId: '' }, { serverId: 'x/y' }, { kind: 'webdav' }, { id: 'AB12CD34' }, { id: 'ab12cd35' }]) if ((await make(share(s, undefined, over))).err !== 'share_invalid') ok(false, '服务器写得不对 ' + JSON.stringify(over));
    ok((await make(share(s, undefined, { serverId: 'another1' }))).err === 'share_mismatch', '不是这台：share_mismatch');
    ok((await make(share(s, undefined, { token: 'wrong-token-1' }))).err === 'share_refused', '令牌不行：share_refused');
    ok((await make(share(s, undefined, { base: 'https://gone.example.com' }))).err === 'share_unreachable', '连不上：share_unreachable');
    const slow = emby('https://slow.example.com');
    slow.over['/System'] = async () => { await sleep(4000); return null; };
    const t = Date.now();
    ok((await make(share(slow))).err === 'share_unreachable' && Date.now() - t < 3500, '太慢的：不一直等');
    ok(!(await M.call('GET', '/v1/shares', who)).data.shares.length && !(await M.dump('VAULT', 'vault:acc_host2')).some(x => /^[hku]:/.test(x[0])), '没验过的：什么也没存');
    // 上限
    const c = client(start(quick(base, { SHARES_MAX: 3, SHARES_DAY: 9, GUESTS_MAX: 2, TERM_DAY: 100, SMALL_TIMEOUT: 1500 })));
    await c.consent('max');
    const some = [];
    for (const [i, d] of [30, 5, 0].entries()) some.push(await c.lend('max', share(s, [item(i + 1)]), d));
    ok(some.every(r => r.status === 200) && (await c.lend('max', share(s, [item(4)]))).err === 'too_many' && (await c.lend('max', share(s, [item(1)]))).status === 200, '最多 3 份：多的不收，已经有的照样能再分享');
    await sleep(600);
    ok((await c.lend('max', share(s, [item(4)]))).status === 200 && (await c.call('GET', '/v1/shares', 'max')).data.shares.map(x => x.film.path.slice(-1)).sort().join() === '1,3,4', '满了：过期的那份让出位置');
    ok((await c.take('p1', some[2].key)).status === 200 && (await c.take('p2', some[2].key)).status === 200 && (await c.take('p3', some[2].key)).err === 'share_full' && (await c.take('p1', some[2].key)).status === 200, '一份最多几个账户打开：满了，来过的照样能看');
    await c.call('DELETE', '/v1/share/' + some[2].id, 'p1');
    ok((await c.take('p3', some[2].key)).status === 200, '有人不要了：空出位置');
    for (let i = 0; i < 4; i++) await c.lend('max', share(s, [item(4)]));
    ok((await c.lend('max', share(s, [item(4)]))).status === 429, '一天只去验那么多回');
    await c.mf.dispose();
    const p = await M.call('POST', '/v1/rooms', 'post1', { media: { path: '/a', title: 'a', poster: 'https://nas.example.com/x.jpg' } });
    const p2 = await Promise.all(['http://image.tmdb.org/a', 'https://image.tmdb.org.evil.com/a', 'https://image.tmdb.org@evil.com/a', 'https://image.tmdb.org:8443/a', 'https://evilcuven.us/a'].map(x => M.call('POST', '/v1/rooms', 'post1', { media: { path: '/a', title: 'a', poster: x } })));
    ok([p, ...p2].every(r => r.status === 200 && !r.data.room.media.poster), '海报：别的地址丢掉');
    for (const x of ['https://image.tmdb.org/t/p/w500/x.jpg', 'https://is1-ssl.mzstatic.com/image/thumb/a/600x900.jpg']) ok((await M.call('POST', '/v1/rooms', 'post1', { media: { path: '/a', title: 'a', poster: x } })).data.room.media.poster === x, '海报：留着 ' + new URL(x).host);
  },

  async '分享：有效期、再次分享、停止'() {
    const c = client(start(quick(base, { TERM_DAY: 200, SMALL_TIMEOUT: 1500, LOGIN_TRUST: 0 }))), s = emby('https://terms.example.com'), who = 'tara', at = () => wire.filter(x => x.host === 'terms.example.com').length;
    await c.consent(who);
    const bare = (...i) => share(s, i, { token: undefined }), n0 = at();
    ok((await c.lend(who, bare(item(1)))).err === 'login_needed' && at() === n0, '没有现成的登录：请 App 另外登录一次，还没去问服务器');
    const a = await c.lend(who, share(s, [item(1)])), one = a.data.share;
    ok(one.days === 5 && Math.abs(one.expires - Date.now() - 1000) < 300 && one.film.title === '外接影片' && one.server === s.at && !one.people.length && /^https:\/\/watch\.cuven\.us\/s\?key=[A-Za-z0-9_-]{50,260}$/.test(one.url), '默认 5 天');
    const list = async w => (await c.call('GET', '/v1/shares', w || who)).data.shares, days = (id, d, w = who) => c.call('PUT', '/v1/shares/' + id, w, { days: d });
    ok((await c.lend(who, bare(item(1)), 30)).id === a.id && (await list())[0].days === 30, '同一部再分享：不用再登录，还是那一份，有效期往后延');
    ok((await c.lend(who, bare(item(1)), 5)).data.share.days === 30, '……不会缩短');
    const terms = [];
    for (const d of [5, 30, 0]) terms.push((await days(a.id, d)).data.share);
    ok(terms.map(x => x.days).join() === '5,30,0' && terms[0].expires < terms[1].expires && terms[2].expires === null, '改有效期：5 天、30 天、永久');
    ok((await c.lend(who, bare(item(1)), 5)).data.share.expires === null, '永久的再分享：还是永久');
    ok((await Promise.all([1, 6, -5, '5', null, 365].map(d => days(a.id, d)))).every(r => r.err === 'bad_days') && (await c.lend(who, bare(item(2)), 99)).data.share.days === 5, '别的天数：不收；分享时写错的按默认');
    // 别人动不了
    await c.consent('eve');
    ok((await days(a.id, 5, 'eve')).status === 410 && (await c.call('DELETE', '/v1/shares/' + a.id, 'eve')).status === 200 && !(await list('eve')).length && (await list()).some(x => x.id === a.id), '不是自己的：改不了、停不掉，也看不到');
    // 过期：看不了；记录还在；改有效期又能看
    await days(a.id, 5);
    const G = await c.take('gigi', a.key), other = (await c.lend(who, bare(item(1)))).key;
    ok(G.status === 200 && G.share.id === a.id && other !== a.key && (await c.film(G.ticket, 0, { Range: 'bytes=0-9' })).status === 206 && (await c.take('gigi', other)).share.id === a.id, '同一份要几把钥匙都行，把把能用');
    await sleep(1200);
    const late = await c.take('gigi', a.key), mine = async w => (await c.call('GET', '/v1/share', w)).data.shares;
    ok(late.status === 410 && late.err === 'share_gone' && late.data.expired === true && (await c.film(G.ticket)).status === 410 && (await c.take('new1', a.key)).status === 410, '过期：钥匙、票都不行了');
    ok((await list()).some(x => x.id === a.id && x.expires < Date.now() && x.people.join() === 'gigi') && JSON.stringify(await mine('gigi')) === JSON.stringify([{ id: a.id, gone: 'expired' }]), '过期：分享的人那边还在，看得到谁打开过；收到的人知道是过期了');
    await days(a.id, 0);
    ok((await c.take('gigi', a.key)).status === 200 && (await c.film(G.ticket, 0, { Range: 'bytes=0-9' })).status === 206, '改有效期：以前的链接又能看');
    await days(a.id, 5); await sleep(1200);
    const b = await c.lend(who, bare(item(1)));
    ok(b.status === 200 && b.id !== a.id && (await c.take('gigi', a.key)).status === 410 && (await c.take('gigi', b.key)).status === 200 && (await list()).filter(x => x.film.path.endsWith('/1')).length === 1, '过期以后重新分享：是新的一份，以前发出去的链接不跟着又能看');
    // 停止
    const T = await c.take('gigi', b.key), left = await c.take('hal', b.key), two = (await list()).find(x => x.film.path.endsWith('/2')).id;
    ok(JSON.stringify((await list()).find(x => x.id === b.id).people) === '["gigi","hal"]', '看得到谁打开过');
    ok((await c.call('DELETE', '/v1/shares/' + b.id, who)).data.ok && (await c.take('gigi', b.key)).status === 410 && (await c.film(T.ticket)).status === 410 && (await c.film(left.ticket)).status === 410, '停止分享：钥匙、票马上都没用了');
    ok(!('expired' in (await c.take('gigi', b.key)).data) && (await mine('gigi')).some(x => x.id === b.id && x.gone === 'stopped') && !(await mine('gigi')).some(x => x.id === b.id), '停止分享：收到的人问一次就知道，以后不再列');
    await sleep(200);
    ok(!s.dead.size, '那台服务器还有别的分享：令牌留着');
    await c.call('DELETE', '/v1/shares/' + two, who);
    ok(await until(() => s.dead.has(s.token)) && !(await c.dump('VAULT', 'vault:acc_tara')).some(x => /^[hku]:/.test(x[0])), '最后一份也停了：令牌登出，什么都不留');
    // 登录不认了：换一个
    const d = emby('https://relogin.example.com', { at: 'ab12cd36' }), old = d.token, D = await c.party(who, share(d, [item(1)]), media(1, { path: 'ext:ab12cd36/1' })), E = await c.take('gigi', D.key);
    await c.call('PUT', '/v1/servers/ab12cd36', who, record(d));
    d.token = 'tok-second-abcd';
    ok((await c.film(E.ticket)).status === 502 && await until(async () => (await list())[0].relogin) && (await c.call('GET', '/v1/servers', who)).data.servers[0].relogin === true, '服务器不认那个令牌了：分享的人看得到要重新登录');
    const n1 = wire.length; await c.film(E.ticket);
    ok(!wire.slice(n1).some(x => x.host === 'relogin.example.com') && (await c.lend(who, share(d, [item(1)], { token: undefined }))).err === 'login_needed', '……不再拿旧的去问；再分享时请 App 登录');
    const renew = { consent: 1, server: share(d).server };
    ok((await c.call('POST', '/v1/shares', who, { share: { ...renew, server: { ...renew.server, token: old } } })).err === 'share_refused' && (await c.call('POST', '/v1/shares', who, { share: renew })).data.ok && (await c.film(E.ticket, 0, { Range: 'bytes=0-9' })).status === 206 && !(await list())[0].relogin, '只换登录：以前的链接、票接着能用');
    await c.mf.dispose();
  },

  async '分享：一季一季地补，收到的人看到的'() {
    const s = emby('https://season.example.com'), who = 'sean', eps = (a, b, over = {}) => Array.from({ length: b - a + 1 }, (_, i) => item(a + i, { ep: a + i, title: '第 ' + (a + i) + ' 集的名字', subs: [], ...over }));
    const sh = (list, over = {}) => ({ ...share(s, list, over), film: { path: 'ext:ab12cd34/tv/show/2', title: '某剧', original: 'Some Show', year: 2020, tmdb: 1399, overview: '简介', poster: 'https://image.tmdb.org/t/p/w500/x.jpg', secret: s.origin } });
    await M.consent(who);
    const a = await M.lend(who, sh(eps(1, 3))), T = (await M.take('viv', a.key)).share;
    ok(JSON.stringify(T.items.map(i => [i.n, i.ep])) === '[[0,1],[1,2],[2,3]]' && JSON.stringify(Object.keys(T.items[0]).sort()) === '["container","duration","ep","n","name","path","size","subs","title"]', '清单只有那几项');
    ok(JSON.stringify(T.film) === JSON.stringify({ path: 'ext:ab12cd34/tv/show/2', title: '某剧', original: 'Some Show', year: 2020, tmdb: 1399, overview: '简介', poster: 'https://image.tmdb.org/t/p/w500/x.jpg' }) && T.by.name === 'sean' && T.kind === 'emby' && T.server === 'ab12cd34', '影片只有那几项');
    const b = await M.lend(who, sh(eps(3, 5, { size: 7 }), { token: undefined })), U = (await M.take('viv', a.key)).share;
    ok(b.id === a.id && JSON.stringify(U.items.map(i => [i.n, i.ep, i.size])) === JSON.stringify([[0, 1, film.length], [1, 2, film.length], [2, 3, 7], [3, 4, 7], [4, 5, 7]]), '出了新的几集：补进同一份，原来的编号不变');
    let r;
    for (let i = 0; i < 4; i++) r = await M.lend(who, sh(eps(101 + i * 150, 250 + i * 150), { token: undefined }));
    const W = (await M.take('viv', a.key)).share.items;
    ok(r.status === 200 && W.length === 400 && W.at(-1).ep === 700 && W[0].ep === 301 && new Set(W.map(i => i.n)).size === 400, '一季特别长：最多留 400 集，先丢最早交的 ' + (r.err || W.length));
    ok((await M.film((await M.take('viv', a.key)).ticket, W.at(-1).n, { Range: 'bytes=0-9' })).status === 206 && (await M.film(T.ticket, 0)).status === 404, '最后一集取得到；丢掉了的那集 404');
    // 收到过的：换一台设备、重装了都还在
    const s2 = emby('https://season2.example.com', { at: 'ab12cd38' }), z = await M.lend(who, share(s2, [item(1)]));
    await M.take('viv', z.key, 'dev-viv-phone1'); await M.take('viv', z.key, 'dev-viv-phone1');
    const got = (await M.call('GET', '/v1/share?d=dev-viv-ipad01', 'viv')).data.shares;
    ok(got.map(x => x.id).join() === [z.id, a.id].join() && (await M.film(got[0].ticket, 0, { Range: 'bytes=0-9' })).status === 206 && got[0].key && !(await M.call('GET', '/v1/share', who)).data.shares.length, '收到过的列得出来，新的在前，带着这台设备的票；自己的不列');
    ok((await M.take(who, z.key)).share.own === true && got[0].own === false && !(await M.call('GET', '/v1/shares', who)).data.shares.find(x => x.id === z.id).people.includes('sean'), '自己打开自己的：不算进打开过的人');
    ok((await M.call('DELETE', '/v1/share/' + z.id, 'viv')).data.ok && (await M.call('GET', '/v1/share', 'viv')).data.shares.length === 1 && (await M.film(got[0].ticket)).status === 410 && (await M.take('viv', z.key)).status === 200, '不要了：列表里没有了，票也不行了；再点链接又回来');
    ok((await M.call('GET', '/v1/share', 'nobody1')).data.shares.length === 0 && (await M.call('GET', '/v1/share')).status === 401 && (await M.call('GET', '/v1/shares')).status === 401 && (await M.call('POST', '/v1/shares', null, {})).status === 401, '没登录：401');
    // 一直重复的邀请收件箱清空时，收到过的不跟着没
    const inbox = await M.dump('INBOX', 'inbox:acc_viv');
    ok(inbox.map(x => x[0]).join() === 'gifts' && inbox[0][1].every(g => Object.keys(g).sort().join() === 'at,owner,sid'), '只记着谁的哪一份');
  },

  async '一整场：转发、换集、换季、散场、停止，哪儿都不露出服务器'() {
    const s = emby('https://hidden-host.example.com'), seen = [];
    const see = r => { seen.push(r.raw.toString('latin1'), JSON.stringify([...r.h])); return r; };
    await M.consent('hana');
    const lent = see(await M.lend('hana', { ...share(s), film: { path: 'ext:ab12cd34/tv/s/1', title: '外接影片', poster: s.origin + '/Items/1/Images/Primary' } }));
    const made = see(await M.call('POST', '/v1/rooms', 'hana', { media: media(1, { poster: s.origin + '/Items/1/Images/Primary' }), key: lent.key })), code = made.data.code;
    ok(made.status === 200 && (await M.call('POST', '/v1/rooms', 'hana', { media: media(9), key: lent.key })).err === 'share_invalid', '放分享的影片建房；不在那一份里的不行');
    const stored = JSON.stringify([await M.dump('WATCH', 'room:' + code), await M.dump('VAULT', 'vault:acc_hana')]);
    ok(!new RegExp(`hidden-host|${s.token}|${s.id}|${s.user}|外接影片.{0,40}overview`).test(stored), '房间里没有服务器的东西；保管那边是密文');
    const A = await M.join(code, 'hana'), B = await M.join(code, 'gus');
    ok(A.ticket && B.ticket && A.ticket !== B.ticket && B.welcome.share.id === lent.id && Object.keys(B.welcome.share).sort().join() === 'id,key' && !B.all[0].includes(B.ticket), '房间只给钥匙，票各自去要');
    const get = async (...a) => see(await M.film(...a)); see(await M.take('gus', B.welcome.share.key));
    let r = await get(B.ticket, 0, { Range: 'bytes=100-299', Cookie: 'x=1', 'X-Forwarded-For': '1.2.3.4', Authorization: 'Bearer u-gus' });
    ok(r.status === 206 && r.raw.equals(film.subarray(100, 300)) && r.h.get('content-range') === `bytes 100-299/${film.length}` && r.h.get('content-length') === '200' && r.h.get('etag') === '"abc-1"' && r.h.get('accept-ranges') === 'bytes', '转一段：206，一个字节不差');
    ok(r.h.get('content-type') === 'application/octet-stream' && r.h.get('x-content-type-options') === 'nosniff' && r.h.get('content-disposition') === 'attachment' && r.h.get('content-security-policy') === "default-src 'none'; sandbox" && r.h.get('cache-control') === 'private, no-store' && !r.h.get('set-cookie') && !r.h.get('server') && !r.h.get('x-real'), '回的头只有那几个');
    const up = wire.filter(x => x.host === 'hidden-host.example.com' && x.path === '/Videos/1/stream.mkv').pop();
    ok(up.h['x-emby-token'] === s.token && !up.url.includes(s.token) && up.h.range === 'bytes=100-299' && !up.h.cookie && !/u-gus/.test(JSON.stringify(up)) && !up.h['x-forwarded-for'] && !up.h['x-watch-token'], '往上只带令牌和要哪一段：令牌在头里，客人的东西一样不带');
    r = await get(B.ticket);
    ok(r.status === 200 && r.raw.equals(film) && r.h.get('content-length') === String(film.length), '整部：200');
    r = await get(B.ticket, 0, { Range: 'bytes=999999-' });
    ok(r.status === 416 && r.h.get('content-range') === `bytes */${film.length}` && !r.raw.length, '超出去：416');
    const weird = await Promise.all(['bytes=0-1,5-9', 'bytes=9-1', 'bytes=-0', 'bytes=a-b', 'items=0-1', 'bytes=0-1\u00a0', 'bytes=' + '9'.repeat(30) + '-'].map(x => get(B.ticket, 0, { Range: x })));
    ok(weird.every(x => x.status === 416), '几段的、写错的：不往上带');
    r = await get(B.ticket, 0, {}, '/subs/0');
    ok(r.status === 200 && r.raw.toString().includes('你好') && r.h.get('content-type').startsWith('text/plain') && wire.filter(x => x.host === 'hidden-host.example.com').at(-1).path === '/Videos/1/mediasource_1/Subtitles/3/0/Stream.ass', '字幕：地址由后台拼');
    ok((await get(B.ticket, 9)).status === 404 && (await get(B.ticket, 0, {}, '/subs/7')).status === 404, '没有的那一条：404');
    const flip = i => { const t = B.ticket.split(''); t[i] = t[i] === 'A' ? 'B' : 'A'; return t.join(''); };
    ok((await Promise.all(['x'.repeat(43), '', B.ticket.slice(1), B.ticket.slice(0, -4), B.ticket + 'AAAA', flip(3), flip(30), flip(B.ticket.length - 3), B.ticket.toLowerCase(), B.welcome.share.key, lent.key, '%00', '👀'.length + ''].map(t => get(t)))).every(x => x.status === 401 && x.err === 'share_ticket'), '票不对、拿钥匙当票：401');
    ok((await M.call('GET', '/v1/share?key=' + B.ticket, 'gus')).status === 410 && (await M.call('GET', '/v1/share?key=' + flip(9), 'gus')).status === 410 && (await M.call('GET', '/v1/share?key=', 'gus')).status === 410, '拿票当钥匙、改过的钥匙：打不开');
    ok((await M.call('POST', `/v1/share/film/0`, null, '{}', { 'X-Watch-Token': B.ticket })).status === 404 && (await M.call('GET', '/v1/share/film/0?ticket=' + B.ticket)).status === 401, '只有 GET；票写在地址里不认');
    // 服务器出各种毛病
    let turn; s.over['/Videos/2/'] = (u, h) => turn(u, h);
    const how = async f => { turn = f; return await get(B.ticket, 1, { Range: 'bytes=0-9' }); };
    const st = [];
    for (const c of [404, 429, 500, 503]) st.push((await how(() => new Response('at ' + s.origin, { status: c, headers: { 'Retry-After': '7', Location: s.origin } }))));
    ok(st.map(x => x.status).join() === '404,429,500,503' && st.every(x => x.err === 'share_failed') && st[1].h.get('retry-after') === '7', '404、429、5xx 照样回，不带原话');
    const f502 = [];
    f502.push(await how(() => new Response('denied ' + s.origin, { status: 403 })), await how(() => new Response('<html>login', { headers: { 'Content-Type': 'text/html; charset=utf-8' } })), await how(() => new Response(film.subarray(5, 15), { status: 206, headers: { 'Content-Range': 'bytes 5-14/200' } })), await how(() => new Response('abc', { status: 206 })));
    ok(f502.every(x => x.status === 502 && x.err === 'share_failed'), '403、网页、给错了段的：502');
    hosts.set('https://pan.example.net', (u, h) => bytes(h));
    r = await how(() => new Response(null, { status: 302, headers: { Location: 'https://pan.example.net/direct?sign=1' } }));
    const pan = wire.filter(x => x.host === 'pan.example.net').pop();
    ok(r.status === 206 && r.raw.equals(film.subarray(0, 10)) && !JSON.stringify(pan).includes(s.token) && !pan.h.authorization && pan.h.range === 'bytes=0-9', '跳到网盘：跟过去，令牌不跟');
    hosts.set('https://back.example.net', () => new Response(null, { status: 302, headers: { Location: s.origin + '/Videos/9/stream' } }));
    const w0 = wire.length;
    r = await how(() => new Response(null, { status: 302, headers: { Location: 'https://back.example.net/' } }));
    ok(r.status === 502 && wire.slice(w0).filter(x => x.host === 'hidden-host.example.com').length === 2 && !wire.slice(w0).filter(x => x.host === 'hidden-host.example.com' || x.host === 'back.example.net').slice(1).some(x => JSON.stringify(x.h).includes(s.token)), '绕一圈回来：令牌也不再给');
    hosts.set('https://pan401.example.net', () => new Response('x', { status: 401 }));
    r = await how(() => new Response(null, { status: 302, headers: { Location: 'https://pan401.example.net/' } }));
    ok(r.status === 502 && (await get(B.ticket, 0, { Range: 'bytes=0-1' })).status === 206, '网盘说 401：不算令牌坏了');
    r = await how(() => new Response(new ReadableStream({ start(c) { c.enqueue(film.subarray(0, 5)); setTimeout(() => c.error(new Error('cut')), 50); } }), { status: 206, headers: { 'Content-Range': `bytes 0-9/${film.length}` } })).catch(() => 'cut');
    ok(r === 'cut' || r.raw.length < 10, '传到一半断了：对方看得出来断了，不会当成完整的');
    // 换集
    const quiet = B.all.length;
    A.send({ t: 'media', media: media(77) });
    ok((await A.next('error'))?.code === 'not_shared' && !B.all.slice(quiet).some(x => x.includes('/77')), '换到清单外的：不收');
    A.send({ t: 'media', media: media(2) });
    ok((await B.next('media'))?.media.path === 'ext:ab12cd34/2', '换到清单里的：照常');
    // 换季
    const next = see(await M.lend('hana', { ...share(s, [item(21), item(22)], { token: undefined }), film: { path: 'ext:ab12cd34/tv/s/2', title: '外接影片' } }));
    r = see(await M.call('PUT', `/v1/rooms/${code}/share`, 'hana', { key: next.key }));
    const again = await B.next('share'), N = await M.take('gus', again.share.key);
    ok(r.data.ok && again.share.id === next.id && N.share.items[0].path === 'ext:ab12cd34/21' && (await get(N.ticket, 0, { Range: 'bytes=0-1' })).status === 206 && (await get(B.ticket, 0, { Range: 'bytes=0-1' })).status === 206, '换一份：大家收到新的钥匙；上一季照样能看');
    A.send({ t: 'media', media: media(21) });
    ok((await B.next('media'))?.media.path === 'ext:ab12cd34/21', '换到下一季');
    ok((await M.call('PUT', `/v1/rooms/${code}/share`, 'gus', { key: next.key })).err === 'not_host' && (await M.call('PUT', '/v1/rooms/000002/share', 'hana', { key: next.key })).status === 404 && (await M.call('PUT', `/v1/rooms/${code}/share`, 'hana', { key: 'x' })).err === 'share_invalid', '不是发起人、没有的房间、钥匙不对：换不了');
    see(await M.call('GET', '/v1/rooms/' + code, 'gus')); see(await M.call('GET', '/w/' + code)); see(await M.call('GET', `/s?key=${lent.key}&w=${code}`)); see(await M.call('GET', '/s?key=' + lent.key)); see(await M.call('GET', '/v1/servers', 'hana')); see(await M.call('GET', '/v1/shares', 'hana')); see(await M.call('GET', '/v1/share', 'gus'));
    // 停止分享：正放着的
    const over = (await M.call('DELETE', '/v1/shares/' + next.id, 'hana')).data.ok && await B.next('share');
    ok(over?.link?.includes(`/w/${code}?key=`) && again.link?.includes('/s?key=') && again.link.endsWith('&w=' + code) && !again.link.includes(again.share.key), '邀请链接跟着换：换一份是新的、带着这个房间自己的钥匙；停了以后只是房间的');
    ok(over?.share === null && (await get(N.ticket)).status === 410 && !s.dead.size, '停止分享：房间里的人知道，票当场不行；还有别的分享，令牌留着');
    // 散场：分享照旧
    A.send({ t: 'end' });
    ok((await B.next('ended')) && (await get(B.ticket, 0, { Range: 'bytes=0-1' })).status === 206 && (await M.take('late1', lent.key)).status === 200, '一起看结束：分享照旧，链接照样能打开');
    ok(String((await M.call('GET', `/s?key=${lent.key}&w=${code}`)).raw).includes('hana 分享给你《外接影片》'), '散场以后点开那条链接：是分享的影片');
    await M.call('DELETE', '/v1/shares/' + lent.id, 'hana');
    ok(await until(() => s.dead.has(s.token)) && (await get(B.ticket)).status === 410 && String(see(await M.call('GET', `/s?key=${lent.key}&w=${code}`)).raw).includes('这个分享已失效'), '最后一份也停了：令牌在服务器上登出');
    const all = [...A.all, ...B.all, ...seen, ...logs].join('\n');
    const hit = ['hidden-host', s.token, s.id, s.user, 'Grandma', 'grandpa', 'hunter2', 'secret-host', 'mediasource'].filter(x => all.toLowerCase().includes(x.toLowerCase()));
    ok(all.length > 5000 && !hit.length, `所有人收到的、所有接口回的、日志里（${all.length} 字）：没有服务器的地址、名字、用户、令牌、编号 ${hit.join()}`);
    A.ws.close(); B.ws.close();
  },

  async '老版本的 App'() {
    const s = emby('https://long.example.com');
    await M.consent('lena');
    const r = await M.party('lena', share(s)), old = await M.join(r.data.code, 'olaf', 'dev-olaf-0001', false), e = await old.next('error');
    ok(e?.code === 'update_required' && e.message === '请先更新 Cuven，再加入这次一起看。' && await until(() => old.closed) && old.all.length === 1, '没带 x=2：叫 TA 更新，断开，别的什么都没收到');
    const x1 = await M.mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${r.data.code}/ws?d=dev-olaf-0002&x=1&key=${r.key}`, { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-olaf' } }), got = [];
    x1.webSocket.addEventListener('message', m => got.push(JSON.parse(m.data))); x1.webSocket.accept();
    ok(await until(() => got[0]?.code === 'update_required') && (await M.call('POST', '/v1/rooms', 'lena', { media: media(1), share: { consent: 1 } })).err === 'update_required', '令牌跟着房间走的那一版（x=1、直接交 share）：也叫 TA 更新');
    const p = (await M.call('POST', '/v1/rooms', 'lena', { media: { path: '/a', title: 'a' } })).data.code;
    const B = await M.join(p, 'olaf', 'dev-olaf-0001', false);
    ok((await B.next('welcome')) && !B.all[0].includes('"share"'), '放片库影片的房间：老版本照常');
    await M.join(p, 'lena');
    await M.call('PUT', `/v1/rooms/${p}/share`, 'lena', { key: r.key });
    ok((await B.next('error'))?.code === 'update_required' && await until(() => B.closed), '半路放起分享的影片：老版本的请出去');
  },

  async '分享和一起看：各走各的'() {
    const s = emby('https://ticket.example.com');
    await F.consent('tina');
    const st = async t => (await F.film(t, 0, { Range: 'bytes=0-1' })).status, a = await F.party('tina', share(s)), c = a.data.code;
    const A = await F.join(c, 'tina'), B = await F.join(c, 'gail');
    B.ws.close(1000, 'net'); await sleep(1500);
    ok(await st(B.ticket) === 206, '掉线、过了时限没回来：分享照样能看');
    const B2 = await F.join(c, 'gail'); B2.send({ t: 'bye' }); A.send({ t: 'bye' });
    await until(() => A.closed && B2.closed); await sleep(300);
    ok(await st(B2.ticket) === 206 && !s.dead.size, '大家都走了、发起人走了：不收回');
    // 收到的人自己开一场，请别人来看
    const own = await F.call('POST', '/v1/rooms', 'gail', { media: media(1), key: a.key }), H = await F.join(own.data.code, 'gail'), I = await F.join(own.data.code, 'ivy');
    ok(own.status === 200 && H.welcome.room.host.id === 'acc_gail' && I.ticket && await st(I.ticket) === 206 && (await F.call('GET', '/v1/shares', 'tina')).data.shares[0].people.join() === 'gail,ivy', '收到的人拿着它自己开一场：请来的人也看得了，分享的人知道是谁');
    // 正放着时关掉云端：放到一半的也掐断
    const w = emby('https://withdraw.example.com', { at: 'ab12cd35' }), W = await F.party('tina', share(w), media(1, { path: 'ext:ab12cd35/1' })), X = await F.join(W.data.code, 'gail');
    w.over['/Videos/1/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 1000)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const t0 = Date.now(), going = F.film(X.ticket).then(r => r.raw.length, () => -1);
    await sleep(500);
    ok((await F.call('DELETE', '/v1/servers', 'tina')).data.ok && (await X.next('share'))?.share === null && (await H.next('share'))?.share === null && await st(X.ticket) === 410 && await st(I.ticket) === 410 && await until(() => w.dead.size && s.dead.size), '关掉云端：分享全停了，令牌都登出，正放着的房间都知道');
    const n = await going;
    ok(n < 200_000 && Date.now() - t0 < 6000, '正在转的那一条：掐断');
    await until(async () => (await F.dump('VAULT', 'vault:acc_tina')).length === 2); await sleep(600);
    ok((await F.dump('VAULT', 'vault:acc_tina')).map(x => x[0]).join() === 'quota,withdrawn' && (await F.lend('tina', share(w))).err === 'consent_required' && (await F.take('gail', a.key)).status === 410, '关掉以后：只剩关掉的时刻，掐断以后也不再写进来');
    // 移除那台服务器
    const m = emby('https://moved.example.com'); await F.consent('moira'); await F.call('PUT', '/v1/servers/ab12cd34', 'moira', record(m));
    const P = await F.lend('moira', share(m)), Q = await F.take('gail', P.key);
    ok(await st(Q.ticket) === 206 && (await F.call('DELETE', '/v1/servers/ab12cd34?at=' + (Date.now() + 1000), 'moira')).data.ok && await st(Q.ticket) === 410 && await until(() => m.dead.size) && !(await F.dump('VAULT', 'vault:acc_moira')).some(x => /^[hku]:/.test(x[0])), '移除那台服务器：它的分享也停了、登出');
    // 验的当中关掉
    const v = emby('https://race.example.com'); await F.consent('rae');
    v.over['/Users/'] = async () => { await sleep(500); return null; };
    const racing = F.lend('rae', share(v));
    await sleep(200); await F.call('DELETE', '/v1/servers', 'rae');
    ok((await racing).err === 'consent_required' && await until(() => v.dead.size), '正验着时关掉：不存，令牌登出');
    // 一直不出声的
    const q = emby('https://silent.example.com'); await F.consent('sid');
    const S = await F.take('gail', (await F.lend('sid', share(q))).key);
    q.over['/Videos/1/'] = () => new Response(new ReadableStream({ start(k) { k.enqueue(film.subarray(0, 10)); } }), { headers: { 'Content-Length': '200000' } });
    const t1 = Date.now(); await F.film(S.ticket).catch(() => {});
    ok(Date.now() - t1 < 5000, '对方服务器收了请求不出声：断开，不一直占着');
    // 令牌坏了就停
    q.over = {}; q.dead.add(q.token);
    const s1 = await F.film(S.ticket), known = await until(async () => (await F.call('GET', '/v1/shares', 'sid')).data.shares[0].relogin), before = wire.length, s2 = await F.film(S.ticket);
    ok(s1.status === 502 && known && s2.status === 502 && !wire.slice(before).some(x => x.host === 'silent.example.com'), '服务器说 401：停下，不一遍遍去问');
  },

  async '停止分享的那一刻：正解着密、正写着是哪个房间'() {
    const c = client(start(quick(base, { PEEK_PAUSE: 250, PLACE_PAUSE: 600, SMALL_TIMEOUT: 1500 }))), s = emby('https://moment.example.com');
    await c.consent('mia');
    const a = await c.lend('mia', share(s)), G = await c.take('gus', a.key);
    // 新起一个保管的实例：内存里什么都没有，正从存储里解的时候停止分享
    const n = await c.mf.getDurableObjectNamespace('VAULT'), box = n.get(n.idFromName('vault:acc_mia')), at = wire.length;
    const film0 = c.film(G.ticket, 0, { Range: 'bytes=0-9' });
    const bit = await Promise.all(Array.from({ length: 6 }, (_, i) => sleep(i * 40).then(() => c.film(G.ticket, 0, { Range: 'bytes=0-9' })))), first = await film0;
    ok(first.status === 206 && bit.every(r => r.status === 206), '（停止以前照常）');
    const b = await c.lend('mia', share(s, [item(5)], { token: undefined })), H = await c.take('gus', b.key);
    const drop = c.call('DELETE', '/v1/shares/' + b.id, 'mia'), many = await Promise.all(Array.from({ length: 12 }, (_, i) => sleep(i * 30).then(async () => [Date.now(), await c.film(H.ticket, 0, { Range: 'bytes=0-9' })])));
    await drop; const done = Date.now();
    ok((await c.film(H.ticket)).status === 410 && many.filter(([t]) => t > done).every(([, r]) => r.status === 410) && !(await c.dump('VAULT', 'vault:acc_mia')).some(x => x[0] === 'u:' + b.id || x[0] === 'h:' + b.id), '停止以后再来的：一个也拿不到，用量也不再写');
    // 建房的当中停了：房间知道
    const d = await c.lend('mia', share(s, [item(6)], { token: undefined })), going = c.call('POST', '/v1/rooms', 'mia', { media: media(6), key: d.key });
    await sleep(700); await c.call('DELETE', '/v1/shares/' + d.id, 'mia');
    const made = await going, A = made.status === 200 && await c.join(made.data.code, 'mia');
    ok(made.status !== 200 || (A.welcome && !A.welcome.share), '建房的当中停了：房间里不再说有这一份 ' + made.status);
    await c.mf.dispose();
  },

  async '用量上限'() {
    const s = emby('https://quota.example.com');
    await L.consent('quin');
    const a = await L.lend('quin', share(s)), A = await L.take('quinn', a.key), B = await L.take('gwen', a.key);
    await L.film(A.ticket); await sleep(100);
    await L.film(A.ticket).catch(() => {}); await sleep(100);
    let r = await L.film(A.ticket);
    ok(r.status === 429 && r.err === 'share_limit', '一个账户用够了：429');
    ok((await L.film((await L.take('quinn', a.key)).ticket)).status === 429 && (await L.film((await L.take('quinn', a.key, 'dev-quin-0002')).ticket)).status === 429, '换了票、换一台设备：用量不清零');
    r = await L.film(B.ticket).catch(() => null); await sleep(100);
    ok((await L.film(B.ticket)).status === 429, '这一份一天的用够了：别人也 429');
    const d = await L.lend('quin', share(s, [item(7)], { token: undefined })), D = await L.take('quinn', d.key);
    const n = []; for (let i = 0; i < 6; i++) n.push((await L.film(D.ticket, 0, { Range: 'bytes=0-1' })).status);
    ok(n.join() === '206,206,206,206,206,429', '次数上限');
    const E = await L.take('gwen', d.key);
    s.over['/Videos/7/'] = async (u, h) => { await sleep(500); return bytes(h); };
    const p = await Promise.all([1, 2, 3, 4].map(() => L.film(E.ticket, 0, { Range: 'bytes=0-1' })));
    ok(p.filter(x => x.status === 206).length === 2 && p.filter(x => x.err === 'share_busy').length === 2, '同时几条的上限');
    const G = await L.take('gary', d.key), G2 = await L.take('gary', d.key, 'dev-gary-0002'), p2 = await Promise.all([G, G2, G, G2].map(x => L.film(x.ticket, 0, { Range: 'bytes=0-1' })));
    ok(p2.filter(x => x.status === 206).length === 3 && p2.filter(x => x.err === 'share_busy').length === 1, '一个账户的几台设备合在一起也有上限 ' + p2.map(x => x.err || x.status));
    await L.consent('iris');
    const f = emby('https://flows.example.com'), many = [];
    for (const i of [1, 2, 3]) many.push((await L.take('gwen', (await L.lend('iris', share(f, [item(i)], i > 1 ? { token: undefined } : {}))).key)).ticket);
    let go, busy = 0; const held = new Promise(r => { go = r; });
    f.over['/Videos/'] = async (u, h) => { await held; return bytes(h); };
    const asked = [...many, ...many].map(t => L.film(t, 0, { Range: 'bytes=0-1' }).then(x => { busy += x.err === 'share_busy'; return x; }));
    await until(() => busy === 3, 3000); go();
    const p3 = await Promise.all(asked);
    ok(p3.filter(x => x.status === 206).length === 3 && p3.filter(x => x.err === 'share_busy').length === 3, '……同一个人分享的几份也合着算 ' + p3.map(x => x.err || x.status));
    // 一个人分享出去的合在一起也有上限；停了重新分享、关掉再打开都不清零
    const c = client(start(quick(base, { FILM_OWNER_BYTES: 300_000, SMALL_TIMEOUT: 1500 })));
    await c.consent('owen');
    const o1 = await c.lend('owen', share(s)), o2 = await c.lend('owen', share(s, [item(8)], { token: undefined }));
    await c.film((await c.take('gwen', o1.key)).ticket); await c.film((await c.take('gwen', o2.key)).ticket); await sleep(100);
    ok((await c.film((await c.take('gary', o2.key)).ticket)).status === 429, '一个人分享出去的：几份合在一起有上限');
    await c.call('DELETE', '/v1/shares/' + o2.id, 'owen'); await c.again('owen');
    s.dead.clear();
    ok((await c.film((await c.take('gwen', (await c.lend('owen', share(s, [item(9)]))).key)).ticket)).status === 429, '停了重新分享、关掉云端再打开：不清零');
    await c.mf.dispose();
  },

  async '再当一回攻击者'() {
    const s = emby('https://attack.example.com'), who = 'mallory';
    await M.consent(who);
    await M.call('PUT', '/v1/servers/ab12cd34', who, record(s));
    const inside = await Promise.all(['share-put', 'share-open', 'film', 'dump', 'withdraw', 'admin', 'list', 'secrets', '../servers', 'ab12cd34/x', '%61b12cd34'].map(x => M.call('POST', '/v1/servers/' + x, who, {})));
    const rooms = await Promise.all(['film-meter', 'dump', 'share-end', 'share-put', 'admin-info', 'film/0', 'share'].map(x => M.call('GET', '/v1/rooms/000003/' + x, who)).concat(['film/0/../../share-end', 'film/-1', 'film/0/subs/../0', 'film/0x0', 'film', 'dump', 'gifts', '../rooms'].map(x => M.call('GET', '/v1/share/' + x, who))));
    ok([...inside, ...rooms].every(r => r.status === 404), '里面用的操作，外面叫不到');
    const got = await Promise.all(Array.from({ length: 30 }, () => M.call('GET', '/v1/servers?secrets=1', who)));
    ok(got.filter(r => r.status === 200).length === 10, '同时要 30 次恢复：只给 10 次');
    await M.again(who);
    ok((await M.call('GET', '/v1/servers?secrets=1', who)).status === 429, '关掉再同意：次数不清零');
    const now = Date.now(), mix = await Promise.all([M.call('PUT', '/v1/servers/ab12cd34', who, record(s)), M.call('DELETE', '/v1/servers', who), M.call('PUT', '/v1/servers/ab12cd35', who, record(s)), M.call('POST', '/v1/servers/events', who, { events: [] })]);
    ok(mix[1].status === 200 && (await M.dump('VAULT', 'vault:acc_mallory')).map(x => x[0]).join() === 'quota,withdrawn', '关掉的同时又在存：存储里还是只剩关掉的时刻');
    await M.consent(who, now + 1e12, mix[1].data.withdrawn);
    ok((await M.call('GET', '/v1/servers', who)).data.consent.at <= Date.now(), '写在将来的同意：照现在算，以后还关得掉');
    await M.call('PUT', '/v1/servers/ab12cd34', who, record(s, { updated: 9e13 }));
    ok((await M.call('DELETE', '/v1/servers/ab12cd34?at=' + (Date.now() + 61_000), who)).status === 200, '写在将来的服务器：照样移除得了');
    // 回一大堆、慢慢吐、跳转地址很长
    const sizes = {
      很大: () => new Response('{"Id":"' + 'x'.repeat(3 << 20) + '"}'),
      不停地吐: () => new Response(new ReadableStream({ async pull(c) { await sleep(100); try { c.enqueue(new Uint8Array([32])); } catch {} } })),
      跳转地址很长: () => new Response(null, { status: 302, headers: { Location: 'https://attack.example.com/' + 'a'.repeat(5000) } }),
      不是JSON: () => new Response('<html>'), 空的: () => new Response(null, { status: 200 }), 编号不是字: () => J({ Id: { a: 1 } }),
    };
    for (const [name, f] of Object.entries(sizes)) {
      s.over['/System'] = f;
      const t = Date.now(), r = await M.lend(who, share(s));
      ok(['share_unreachable', 'share_mismatch'].includes(r.err) && Date.now() - t < 5000, '对方服务器回得' + name + '：' + r.err);
    }
    s.over = {};
    // 密文挪给别的账户、别的一台、别的用途，改一个字节、改版本号：都解不开
    const x = await import('data:text/javascript;base64,' + Buffer.from(source + '\nexport { seal, unseal };').toString('base64')), env = { VAULT_KEY: KEY };
    const blob = await x.seal(env, 'a', 'server|a|1', { v: 1 }), flip = i => { const b = blob.slice(); b[i] ^= 1; return b; };
    const open = await Promise.all([['a', 'server|a|1', blob], ['b', 'server|a|1', blob], ['a', 'server|a|2', blob], ['a', 'news|a|1', blob], ['a', 'server|a|1', flip(0)], ['a', 'server|a|1', flip(5)], ['a', 'server|a|1', flip(20)], ['a', 'server|a|1', blob.slice(0, 9)]].map(v => x.unseal(env, ...v)));
    ok(open[0]?.v === 1 && open.slice(1).every(v => v === null), '密文挪了地方、改过：都解不开');
    // 冒充发起人
    const c = (await M.party(who, share(s))).data.code;
    const fake = await M.mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${c}/ws?x=2&key=${M.keys.get(c)}`, { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-guest9', 'X-Watch-User': encodeURIComponent(JSON.stringify({ id: 'acc_mallory', name: 'x' })) } });
    const G = []; fake.webSocket.addEventListener('message', e => G.push(JSON.parse(e.data))); fake.webSocket.accept();
    fake.webSocket.send('{"t":"hello"}');
    ok((await until(() => G.find(m => m.t === 'welcome'))).you.uid === 'acc_guest9', '自己带 X-Watch-User 冒充发起人：不认');
    fake.webSocket.send('{"t":"end"}'); fake.webSocket.send('{"t":"bye"}');
    await sleep(200);
    ok(!s.dead.size && (await M.call('GET', '/v1/rooms/' + c, who)).status === 200, '客人说结束、离开：动不了发起人的');
    // 存着的密文挪到自己这边：解不开；别人的那一份也列不出来
    ok(!(await M.call('GET', '/v1/shares', 'guest9')).data.shares.length && (await M.call('GET', '/v1/shares', who)).data.shares.length === 1, '别人分享的：看不到是哪些');
  },

  async '分享到期'() {
    const c = client(start(quick(base, { MAX_AGE: 1500, JOIN_WINDOW: 1000, FILM_CHECK: 300, TERM_DAY: 800 }))), s = emby('https://expire.example.com');
    await c.consent('exa');
    const a = await c.party('exa', share(s)), A = await c.join(a.data.code, 'exa'), G = await c.take('gus', a.key);
    ok(await until(() => A.closed, 4000) && !(await c.dump('WATCH', 'room:' + a.data.code)).length && (await c.film(G.ticket, 0, { Range: 'bytes=0-1' })).status === 206, '房间到期、清掉了：分享照旧');
    // 到期的时候正转着一条
    s.over['/Videos/2/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 600)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const going = c.film(G.ticket, 1).then(r => r.raw.length, () => -1);
    ok(await until(async () => (await c.film(G.ticket, 0, { Range: 'bytes=0-1' })).status === 410, 6000) && await going < 200_000 && !s.dead.size, '分享到期：正转着的也掐断；令牌留着，改了有效期还能接着看');
    await c.mf.dispose();
  },

  async '谁进得来：房间码、链接、@ 邀请'() {
    const s = emby('https://doors.example.com'), secret = /hugo|外婆家/;
    await M.consent('hugo');
    const lent = await M.lend('hugo', { ...share(s), film: { path: 'ext:ab12cd34/tv/d/1', title: '外婆家的录像' } }), made = await M.call('POST', '/v1/rooms', 'hugo', { media: media(1, { title: '外婆家的录像' }), key: lent.key }), code = made.data.code, key = M.keys.get(code), bare = { key: null };
    ok(new RegExp(`^https://watch\\.cuven\\.us/s\\?key=[A-Za-z0-9_-]{50,260}&w=${code}$`).test(made.data.url) && !JSON.stringify(made.data.room).includes(key), '建房：链接带着钥匙和房间码，房间信息里没有钥匙');
    const page = async (q, lang = 'zh') => { const r = await M.call('GET', q, null, null, { 'Accept-Language': lang }); return { r, html: String(r.raw) }; };
    const less = [await page('/w/' + code), await page(`/w/${code}?key=` + 'A'.repeat(22)), await page(`/w/${code}?key=` + 'A'.repeat(130)), await page(`/w/${code}?key=x`)], full = await page(`/w/${code}?key=${key}`), en = await page('/w/' + code, 'en');
    ok(less.every(p => p.html.includes('有人邀请你一起看') && !secret.test(p.html)) && en.html.includes('You’re invited to watch together') && !secret.test(en.html), '落地页：没有钥匙、钥匙不对，不说是谁、看什么');
    ok(full.html.includes('hugo 邀请你一起看') && full.html.includes('外婆家的录像') && full.r.h.get('referrer-policy') === 'no-referrer', '落地页：带着钥匙的照常，不带给别的网站');
    const party = await page(`/s?key=${key}&w=${code}`), alone = await page('/s?key=' + key), wrong = await page(`/s?key=${key}&w=999999`), bad = [await page('/s'), await page('/s?key=' + 'A'.repeat(130)), await page(`/s?w=${code}`)], en2 = await page('/s?key=' + key, 'en');
    ok(party.html.includes('hugo 邀请你一起看') && party.html.includes(`cuven://share?key=${key}&amp;w=${code}`) && party.html.includes(JSON.stringify(`cuven://share?key=${key}&w=${code}`)), '分享的链接：正一起看着的，是一起看的邀请');
    ok(alone.html.includes('hugo 分享给你《外婆家的录像》') && wrong.html.includes('hugo 分享给你') && alone.r.h.get('referrer-policy') === 'no-referrer' && en2.html.includes('hugo shared “外婆家的录像” with you'), '……没有房间、房间散了的：是分享的影片');
    ok(bad.every(p => p.html.includes('这个分享已失效') && !p.html.includes('cuven://') && !secret.test(p.html)), '……钥匙不对：说失效了，不打开 App');
    const info = (who, q = '') => M.call('GET', `/v1/rooms/${code}${q}`, who);
    let r = await info('zoe', '?x=2');
    ok(r.status === 403 && r.err === 'link_required' && !secret.test(String(r.raw)), '房间信息：只知道房间码的看不到');
    r = await info('zoe');
    ok(r.status === 200 && r.data.room.media.title === '请先更新 Cuven' && r.data.room.host.name && !secret.test(String(r.raw)) && !r.data.members.length, '老版本的 App 来问：叫 TA 更新，也看不到');
    ok((await info('zoe', `?x=2&key=${key}`)).data.room.media.title === '外婆家的录像' && (await info('hugo', '?x=2')).status === 200, '带着钥匙的、发起人：照常');
    const H = await M.join(code, 'hugo'), quiet = H.all.length;
    const strange = await M.lend('hugo', share(s, [item(8)], { token: undefined }));
    const z = await M.join(code, 'zoe', undefined, true, bare), z2 = await M.join(code, 'zoe', undefined, true, { key: 'B'.repeat(22) }), z3 = await M.join(code, 'zoe', undefined, true, { key: strange.key });
    ok([z, z2, z3].every(c => !c.welcome && c.all.length === 1 && JSON.parse(c.all[0]).code === 'link_required') && await until(() => z.closed && z2.closed && z3.closed) && H.all.length === quiet, '只知道房间码的、拿着另一份分享的：进不来，房间里的人也看不见 TA 来过');
    const g = await M.join(code, 'gil'), at = new URL(g.welcome.link);
    ok(g.ticket && at.pathname === '/s' && at.searchParams.get('w') === code && (await M.join(code, 'gia', undefined, true, { key: at.searchParams.get('key') })).welcome, '带着完整链接：进得来，手里也有完整的链接能转给别人');
    ok((await M.join(code, 'gil', 'dev-gil-0002', true, bare)).ticket, '来过的账户：换一台设备，光凭房间码也行');
    // @ 邀请：收件箱里的那张卡带着钥匙，散场以后点开还能看
    const box = async (who, x = true) => { const r = await M.mf.dispatchFetch('https://watch.cuven.us/v1/inbox/ws' + (x ? '?x=2' : ''), { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-' + who } }), all = []; r.webSocket.addEventListener('message', e => all.push(JSON.parse(e.data))); r.webSocket.accept(); await until(() => all.length); return { ws: r.webSocket, all }; };
    await M.call('POST', `/v1/rooms/${code}/invite`, 'hugo', { to: 'ivan' }); await M.call('POST', `/v1/rooms/${code}/invite`, 'hugo', { to: 'ines' });
    ok((await M.join(code, 'ivan', undefined, true, bare)).ticket, '@ 邀请的：不用链接');
    const I = await box('ines'), I0 = await box('ines', false), card = I.all[0].list[0], card0 = I0.all[0].list[0];
    ok(card.key && card.expires > Date.now() + 4 * 86400_000 && !card.over && !('key' in card0) && card0.expires <= Date.now() + 2 * 3600_000, '邀请卡：新版带着钥匙、跟着分享的有效期；老版本看到的和以前一样');
    H.send({ t: 'end' });
    ok(await until(() => I.all.find(m => m.t === 'over' && m.code === code)) && await until(() => I0.all.find(m => m.t === 'removed')) && (await box('ines')).all[0].list[0].over === true && !(await box('ines', false)).all[0].list.length && (await M.take('ines', card.key)).status === 200, '散场了：邀请留着，点开就是那部影片；老版本那边收起来');
    I.ws.send(JSON.stringify({ t: 'dismiss', code, declined: true }));
    ok(await until(async () => !(await box('ines')).all[0].list.length), '不要了：收起来');
    // 放片库影片的房间有码就能进；半路放起分享的
    const p = (await M.call('POST', '/v1/rooms', 'hugo', { media: { path: '/a', title: 'a' } })).data.code;
    const a = await M.join(p, 'hugo'), b = await M.join(p, 'gil'), c = await M.join(p, 'zoe', undefined, true, bare);
    ok(a.welcome && /\/w\/\d{6}\?key=[A-Za-z0-9_-]{22}$/.test(b.welcome.link) && c.welcome && !('link' in c.welcome), '放片库影片的房间：有码就能进，只是拿不到完整的链接');
    await M.call('POST', `/v1/rooms/${p}/invite`, 'zoe', { to: 'yan' });
    await M.call('PUT', `/v1/rooms/${p}/share`, 'hugo', { key });
    ok((await c.next('error'))?.code === 'link_required' && await until(() => c.closed) && !c.all.some(x => x.includes('"share"')) && (await b.next('share'))?.share.key && (await a.next('member'))?.ev !== 'away', '半路放起分享的：只知道房间码的请出去，别的人照常');
    ok(!(await M.join(p, 'yan', undefined, true, bare)).welcome, '自己都是猜着码进来的，TA 邀请的人不算');
    await M.call('DELETE', '/v1/shares/' + lent.id, 'hugo');
    ok((await b.next('share'))?.share === null && !(await M.join(p, 'zoe', undefined, true, bare)).welcome && (await M.join(p, 'zoe')).welcome && !(await M.join(p, 'yan', undefined, true, { key })).welcome, '停止分享以后也一样：要完整的链接；那一份的钥匙也不再能进房间');
  },

  async '猜房间码：数着'() {
    const c = client(start(base, { knocks: 6 })), s = emby('https://knock.example.com');
    await c.consent('kim');
    const made = await c.party('kim', share(s)), code = made.data.code, key = c.keys.get(code);
    const from = ip => ({ 'CF-Connecting-IP': ip }), six = '200,200,200,200,200,200,429,429', miss = [], hit = [], v6 = [], ask = [], mine = [], half = [];
    if (Date.now() % 60_000 > 50_000) await sleep(60_100 - Date.now() % 60_000);       // 次数按整分钟算：别数到一半换了一分钟
    for (let i = 0; i < 8; i++) {
      miss.push((await c.call('GET', '/w/90000' + i, null, null, from('203.0.113.7'))).status);
      hit.push((await c.call('GET', '/w/' + code, null, null, from('203.0.113.8'))).status);
      v6.push((await c.call('GET', '/w/90000' + i, null, null, from(`2001:db8:1:2:${i}::${i}`))).status);
      ask.push((await c.call('GET', '/v1/rooms/90000' + i, 'sly', null, from('198.51.100.' + i))).status);
      mine.push((await c.call('GET', '/v1/rooms/' + code, 'kim')).status);
      half.push((await c.call('GET', `/v1/rooms/${code}?x=2&key=${made.key}`, 'sam')).status);
    }
    ok(miss.join() === six && hit.join() === six, '落地页：有没有这个房间都一样数，超了 429 ' + miss + ' ' + hit);
    ok((await c.call('GET', `/w/${code}?key=${key}`, null, null, from('203.0.113.8'))).status === 200 && String((await c.call('GET', '/w/900001', null, null, from('203.0.113.7'))).raw).includes('请稍后再试'), '带着完整链接的不数；超了的那一页说稍后再试');
    ok(v6.join() === six && (await c.call('GET', '/w/900001', null, null, from('2001:db8:1:3::1'))).status === 200, 'IPv6：同一户（前 64 位）算一个');
    ok(ask.join() === six.replaceAll('200', '404'), '登录了的按账户数，换网络也一样 ' + ask);
    ok(half.join() === six.replaceAll('200', '403'), '只有那一份分享的钥匙：也算在猜 ' + half);
    const more = await Promise.all([c.join(code, 'sly', undefined, true, { key: null }), c.call('POST', `/v1/rooms/${code}/invite`, 'sly', { to: 'kim' }), c.call('PUT', `/v1/rooms/${code}/share`, 'sly', { key })]);
    ok(more.every(r => r.status === 429 && r.err === 'rate_limited'), '进房间、邀请、换一份：一样数');
    ok(mine.every(x => x === 200) && (await c.join(code, 'sly')).welcome, '自己的房间、带着完整链接的：不数');
    const open = []; for (let i = 0; i < 8; i++) open.push((await c.take('ollie', key)).status);
    ok(open.join() === six && (await c.call('POST', '/v1/rooms', 'ollie', { media: media(1), key })).err === 'rate_limited', '打开分享、拿着它开房间：一个账户一分钟有上限 ' + open);
    await c.mf.dispose();
  },

  async '转发：别的网站、文字、字幕'() {
    const c = client(start(quick(base, { FILM_SITES: 3, SUBS_MAX: 50_000, SMALL_TIMEOUT: 1500 }))), s = emby('https://relay.example.com');
    await c.consent('rex');
    const G = await c.take('gus', (await c.lend('rex', share(s))).key);
    const get = async (f, tail = '', head = { Range: 'bytes=0-199' }) => { s.over[tail ? '/Subtitles/' : '/Videos/1/stream'] = f; return await c.film(G.ticket, 0, tail ? {} : head, tail).catch(() => ({ status: 'cut' })); };
    const to = at => () => new Response(null, { status: 302, headers: { Location: at } }), been = h => wire.some(x => x.host === h);
    for (const h of ['n1.pan-a.test', 'n2.pan-a.test', 'x.pan-b.test', 'x.pan-c.test', 'x.pan-d.test']) hosts.set('https://' + h, (u, h) => bytes(h));
    const st = [];
    for (const h of ['n1.pan-a.test', 'n2.pan-a.test', 'x.pan-b.test', 'x.pan-c.test', 'x.pan-d.test', 'n2.pan-a.test']) st.push((await get(to(`https://${h}/f`))).status);
    ok(st.join() === '206,206,206,206,502,206' && !been('x.pan-d.test'), '一天最多跟到 3 家网盘（线上 40）：同一家的几个节点算一家，多出来的去都不去 ' + st);
    const same = [];
    for (const f of [() => new Response('nope', { status: 404 }), () => new Response('slow', { status: 429, headers: { 'Retry-After': '9' } }), () => new Response('x', { status: 500 }), () => new Response('x', { status: 403 }), () => new Response('x', { status: 401 })]) { hosts.set('https://n1.pan-a.test', f); same.push(await get(to('https://n1.pan-a.test/f'))); }
    ok(same.every(r => r.status === 502 && r.err === 'share_failed' && !r.h.get('retry-after')), '别的网站回了什么错：一律 502，看不出是哪一种');
    const text = '# 一段文字\n' + 'hello world '.repeat(20), say = (b, type) => () => new Response(b, { headers: { 'Content-Type': type, 'Content-Length': String(b.length) } });
    const no = [];
    for (const f of [say(text, 'video/mp4'), say('#EXTM3U\n'.repeat(20), 'application/octet-stream'), say(film, 'application/json'), say(film, 'application/vnd.apple.mpegurl'), say(film, 'application/dash+xml'), say(film, 'text/html')]) no.push((await get(f, '', {})).status);
    ok(no.every(x => x === 502), '文字、网页、清单、接口的回答：写成影片也不转 ' + no);
    ok((await get(say(film, 'text/plain'), '', {})).raw.equals(film), '不是文字的：类型写得怪也照转');
    const drip = () => new Response(new ReadableStream({ async start(k) { for (const [a, b] of [[0, 10], [10, 30], [30, 200]]) { k.enqueue(film.subarray(a, b)); await sleep(60); } k.close(); } }), { status: 206, headers: { 'Content-Range': `bytes 0-199/${film.length}` } });
    ok((await get(drip)).raw?.equals(film.subarray(0, 200)), '头几个字节来得零碎：一个字节不差');
    const subs = [];
    for (const f of [say('<html>', 'text/html'), say('{}', 'application/json'), to('https://n2.pan-a.test/s'), say('a'.repeat(60_000), 'text/plain')]) subs.push((await get(f, '/subs/0')).status);
    const n = wire.filter(x => x.path === '/s').length, big = await get(() => new Response(new ReadableStream({ async pull(k) { await sleep(5); try { k.enqueue(new Uint8Array(10_000).fill(65)); } catch {} } }), { headers: { 'Content-Type': 'text/plain' } }), '/subs/0');
    ok(subs.every(x => x === 502) && !n && (big.status === 'cut' || big.raw.length <= 50_000), '字幕：网页不转，不跟到别的网站，太长的不转、没写多长的到上限掐断 ' + subs);
    await c.mf.dispose();
  },

  async '座位：没打招呼的、一个账户很多台、同时来的'() {
    const s = emby('https://seats.example.com');
    await M.consent('sue');
    const code = (await M.party('sue', share(s))).data.code, own = [];
    for (let i = 0; i < 6; i++) own.push(await M.join(code, 'sue', 'dev-sue-000' + i));
    ok(own.slice(0, 5).every(c => c.welcome) && own[5].status === 409 && own[5].err === 'full', '一个账户最多 5 台');
    const lurk = await M.join(code, 'len', undefined, true, { hello: false }), quiet = own[4].all.length;
    for (const t of [{ t: 'pause', pos: 5 }, { t: 'chat', text: 'boo' }, { t: 'media', media: media(2) }, { t: 'start', pos: 0 }, { t: 'bye' }]) lurk.send(t);
    await sleep(200); lurk.ws.close(1000, 'x'); await sleep(300);
    ok(own[4].all.length === quiet && lurk.all.length === 0, '接上了不打招呼：动不了房间，来去也没人看见');
    const rest = await Promise.all(['r1', 'r2', 'r3', 'r4', 'r5'].map(w => M.join(code, w, undefined, true, { hello: false })));
    await Promise.all(rest.map(c => c.hello()));
    ok(rest.every(c => c.status === 101) && rest.filter(c => c.welcome).length === 3 && await until(() => rest.filter(c => c.closed === 4009 && JSON.parse(c.all[0]).code === 'full').length === 2), '只剩 3 个位置、同时来 5 个：只坐得下 3 个，另外两个说房间已满');
    own[4].ws.close(1000, 'net'); await sleep(200);
    ok((await M.join(code, 'r9')).status === 409 && (await M.join(code, 'sue', 'dev-sue-0004')).welcome, '掉线的那台：位置给 TA 留着');
  },

  async '转着的：一直问不到保管那边'() {
    const s = emby('https://stale.example.com');
    await F.consent('stan');
    const a = await F.lend('stan', share(s)), G = await F.take('gus', a.key);
    s.over['/Videos/1/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 1000)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const usage = async () => (await F.dump('VAULT', 'vault:acc_stan')).find(x => x[0] === 'u:' + a.id)?.[1];
    let going = F.film(G.ticket).then(r => r.raw.length, () => -1);
    ok(await until(async () => (await usage())?.each.acc_gus?.bytes > 1000), '用了多少写在存储里：保管那边睡着再醒，上限照样算数');
    await F.trouble('stan', 'film-meter', 1000);
    const t0 = Date.now();
    ok(await going < 200_000 && Date.now() - t0 < 4000, '一直报不成用量：不知道是不是停了，掐断');
    await F.trouble('stan', 'film-meter', 1);
    going = F.film(G.ticket).then(r => r.raw.length, () => -1);
    ok(await Promise.race([going, sleep(1500).then(() => 'still')]) === 'still', '只有一次报不成：不掐');
    await F.call('DELETE', '/v1/shares/' + a.id, 'stan');
    ok(await going < 200_000 && !(await usage()), '停止分享：掐断，也不再写');
  },

  async '种类不对：数组、对象'() {
    const s = emby('https://types.example.com'), who = 'vic', put = over => M.call('PUT', '/v1/servers/ab12cd34', who, record(s, over));
    await M.consent(who);
    const r = [await put({ version: ['4.9.1'] }), await put({ version: { a: 1 } }), await put({})];
    ok(r.every(x => x.status === 200) && (await M.call('GET', '/v1/servers', who)).data.servers.length === 1 && (await M.call('GET', '/v1/admin/servers/acc_vic', null, null, { 'X-Watch-Admin-Key': ADMIN })).status === 200, '版本写成数组：当没写，这个账户以后照常');
    ok((await Promise.all([{ token: ['tok-aaaaaaaa'] }, { token: { a: 1 } }, { token: 5 }, { userId: ['a'] }, { serverId: { a: 1 } }].map(put))).every(x => x.err === 'bad_server'), '令牌、编号写成数组：不收');
    const e = { server: ['ab12cd34'], kind: 'emby', version: ['4.9'], what: 'play', ok: false, code: ['http 502'], container: ['mkv'], at: [1] };
    ok((await M.call('POST', '/v1/servers/events', who, { events: [e] })).status === 204 && JSON.stringify(Object.keys((await M.dump('VAULT', 'vault:acc_vic')).find(x => x[0] === 'events')[1][0]).sort()) === '["at","code","kind","ok","what"]', '遥测里写成数组的那几项：不留');
    const over = [[undefined, { serverId: [s.id] }], [undefined, { userId: [s.user] }], [undefined, { token: [s.token] }], [[item(1, { item: ['1'] })]], [[item(1, { source: ['a'] })]], [[item(1, { file: ['/Videos/1/stream?static=true'] })]], [[item(1, { path: ['ext:ab12cd34/1'] })]]];
    ok((await Promise.all(over.map(([i, v]) => M.lend(who, { ...share(s, undefined, v), ...(i ? { items: i } : {}) })))).every(x => x.err === 'share_invalid'), '分享的写成数组：不收');
  },

  async '注销的人：打开过谁的分享，对方那边不再写着'() {
    const c = client(start(quick(base, { SMALL_TIMEOUT: 1500, GIFTS_MAX: 2 }))), key = { 'X-Watch-Admin-Key': ADMIN }, n = ['lena', 'luis', 'lars'], lent = [], tickets = [];
    for (const [i, who] of n.entries()) { const s = emby(`https://lender${i}.example.com`); await c.consent(who); lent.push(await c.lend(who, share(s))); }
    for (const l of lent) { tickets.push((await c.take('quit', l.key)).ticket); await c.take('stay', l.key); }
    ok((await c.film(tickets[1], 0, { Range: 'bytes=0-9' })).status === 206, '（注销以前看得了）');
    const room = await c.call('POST', '/v1/rooms', 'lena', { media: media(1), key: lent[0].key });
    await c.call('POST', `/v1/rooms/${room.data.code}/invite`, 'lena', { to: 'quit' });
    const people = async () => (await Promise.all(n.map(async w => (await c.call('GET', '/v1/shares', w)).data.shares[0].people.join('+')))).join(), box = async () => (await c.dump('INBOX', 'inbox:acc_quit')).map(x => x[0]).sort().join();
    const vaults = async () => JSON.stringify(await Promise.all(n.map(w => c.dump('VAULT', 'vault:acc_' + w))));
    ok(await people() === 'quit+stay,quit+stay,quit+stay' && await box() === 'gifts,invites,past' && (await vaults()).includes('acc_quit'), '列不下的那一份也记着，注销时找得到 ' + await box());
    const close = () => c.call('DELETE', '/v1/admin/servers/acc_quit', null, null, key);
    await c.trouble('luis', 'share-leave', 1);
    const first = await close();
    ok(first.status === 503 && await people() === 'stay,quit+stay,stay' && await box() !== '' && !(await box()).includes('invites'), '有一份没说成：回 503，没说成的那份还记着，邀请先清掉 ' + first.status);
    ok((await close()).data.ok && await people() === 'stay,stay,stay' && await box() === 'shut' && !(await vaults()).includes('acc_quit'), '再叫一次：都拿掉了，收件箱只剩注销的时刻，用量里也没有 TA');
    ok((await c.film(tickets[1], 0)).status === 410 && (await c.call('GET', '/v1/shares', 'luis')).data.shares.length === 1 && (await c.take('stay', lent[1].key)).status === 200, 'TA 手里的票没用了；别人的分享、别的朋友不受影响');
    ok((await close()).data.ok && (await c.call('DELETE', '/v1/admin/servers/acc_nobody', null, null, key)).data.ok, '清完了再叫、从没来过的：一样回好');
    await c.mf.dispose();
  },

  async '注销的人：早过期的、隔了一天的、说过不要了的、正看着的，一样拿干净'() {
    // 一天缩成 1.5 秒；有效期的一天算 0.1 秒，过期 0.3 秒就算很久
    const c = client(start(quick(base, { SMALL_TIMEOUT: 1500, TERM_DAY: 100, OVER_KEEP: 300, FILM_CHECK: 300, day: 'now => Math.floor(now / 1500)' }))), lent = {}, tickets = {}, hosts = {};
    const box = async () => Object.fromEntries((await c.dump('INBOX', 'inbox:acc_quit')).map(([k, v]) => [k, Array.isArray(v) ? v.length : v]));
    for (const [who, days] of [['old', 5], ['ended', 0], ['day', 0], ['left', 0], ['now', 0]]) {
      hosts[who] = emby(`https://lend-${who}.example.com`); await c.consent(who);
      lent[who] = await c.lend(who, share(hosts[who]), days); tickets[who] = (await c.take('quit', lent[who].key)).ticket;
    }
    for (const who of ['day', 'left']) { await c.film(tickets[who], 0, { Range: 'bytes=0-9' }); await until(async () => (await c.lent(who)).includes('"bytes":10')); }
    // 说过不要了的：名字当时就拿掉，在哪个房间放过、用了多少还记着
    await c.call('POST', '/v1/rooms', 'quit', { media: media(1), key: lent.left.key });
    await c.call('DELETE', '/v1/share/' + lent.left.id, 'quit');
    const left = JSON.parse(await c.lent('left'));
    ok(!left[0][0].guests.acc_quit && left[0][0].rooms.some(r => r.who === 'acc_quit') && left[1][0][1].each.acc_quit, '（不要了的：名字没了，房间、用量还记着）');
    // 停止分享了的、过期很久的：App 刷新一次就都不列了。过期的那一份对方那边还在，要记着；停止了的没有了，不用记
    await c.call('DELETE', '/v1/shares/' + lent.ended.id, 'ended');
    await sleep(1800);
    const seen = (await c.call('GET', '/v1/share', 'quit')).data.shares;
    ok(seen.filter(x => x.gone === 'stopped').length === 2 && !JSON.stringify(seen).includes('kept') && (await box()).gifts === 2 && (await box()).past === 2 && (await c.lent('old')).includes('acc_quit'), '（过期很久的不再列，对方那边还写着 TA）' + JSON.stringify(await box()));
    ok(!('kept' in (await c.take('quit', lent.old.key)).data), '（点开早过期的链接：只说失效了）');
    // 正看着的
    hosts.now.over['/Videos/1/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 1000)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const r = await c.mf.dispatchFetch('https://watch.cuven.us/v1/share/film/0', { headers: { 'X-Watch-Token': tickets.now } }), reader = r.body.getReader();
    await reader.read();
    await until(async () => (await c.lent('now')).includes('"bytes":1000'), 3000);
    const gone = await c.close('quit'), cut = await Promise.race([(async () => { try { for (;;) if ((await reader.read()).done) return 'end'; } catch { return 'cut'; } })(), sleep(4000).then(() => 'still')]);
    await sleep(500);
    ok(gone.status === 200 && cut !== 'still', '正看着的：注销以后掐断 ' + cut);
    for (const [who, what] of [['old', '过期很久、刷新过的'], ['day', '隔了一天的'], ['left', '先说不要了的'], ['now', '正看着的']]) ok(!(await c.lent(who)).includes('acc_quit'), what + '：名字、房间、用量里都没有 TA 了');
    ok(JSON.parse(await c.lent('now'))[1].every(([, u]) => u.bytes > 0 && !Object.keys(u.each).length), '最后报来的用量照算进合计，只是不记是谁');
    await c.mf.dispose();
  },

  async '注销的那一刻：正在打开的、机密不在的、一次说不完的；记号到时候也删掉'() {
    const c = client(start(quick(base, { SMALL_TIMEOUT: 1500, CLOSE_MAX: 20, SHUT_KEEP: 1500 }), { knocks: 100000 })), s = emby('https://lend-race.example.com');
    const box = async who => (await c.dump('INBOX', 'inbox:acc_' + who)).map(([k, v]) => k + (Array.isArray(v) ? v.length : '')).sort().join();
    await c.consent('lena');
    const l = await c.lend('lena', share(s), 0), st = [];
    for (let i = 0; i < 12; i++) st.push((await Promise.all([c.take('r' + i, l.key), c.close('r' + i)]))[1].status);
    ok(st.every(x => x === 200) && !/acc_r\d/.test(await c.lent('lena')), '同一刻正打开一份新的：名字没有留下 ' + st.filter(x => x !== 200));
    for (let i = 0; i < 12; i++) { await c.take('f' + i, l.key); st.push((await Promise.all([c.call('GET', '/v1/share', 'f' + i), c.close('f' + i)]))[1].status); }
    ok(st.every(x => x === 200) && !/acc_f\d/.test(await c.lent('lena')), '同一刻正在刷新列表：名字没有回来');
    // 一次最多说 20 份：说完一批划掉一批，下次接着来
    for (let i = 0; i < 30; i++) await c.inside('INBOX', 'inbox:acc_many', 'gift', { owner: 'acc_none' + i, sid: 'sid' + i });
    const one = (await c.close('many')).status, rest = await box('many'), two = (await c.close('many')).status;
    ok(one === 503 && rest === 'gifts10,past0,shut' && two === 200, '一次说不完的：记着剩下的，再叫一次接着来 ' + [one, rest, two]);
    const push = await (await c.inside('INBOX', 'inbox:acc_many', 'push', { code: '123456', expires: Date.now() + 1e6 })).json(), had = await box('many');
    ok(push.ok && push.online === 0 && had === 'shut' && await until(async () => await box('many') === '', 4000), '注销以后不再收邀请；十分钟后那个记号也删掉 ' + had);
    // 机密不在：解不开，不说「好了」
    const k = client(start(quick(base, { SMALL_TIMEOUT: 1500 }), { bindings: { VAULT_KEY: '' } }));
    await k.inside('INBOX', 'inbox:acc_quit', 'gift', { owner: 'acc_lena', sid: 'abc' });
    const no = await k.close('quit');
    ok(no.status === 503 && (await k.dump('INBOX', 'inbox:acc_quit')).some(x => x[0] === 'gifts' && x[1].length === 1) && (await k.close('nobody')).status === 200, '机密不在：回 503，还记着；没打开过谁的照样清得掉 ' + no.status);
    await Promise.all([c.mf.dispose(), k.mf.dispose()]);
  },

  async '后台替注销的账户清掉；合计灌不满；移除没有的'() {
    const s = emby('https://closed.example.com'), who = 'otto', key = { 'X-Watch-Admin-Key': ADMIN };
    await M.consent(who); await M.call('PUT', '/v1/servers/ab12cd34', who, record(s));
    await M.lend(who, share(s));
    const no = await Promise.all([M.call('DELETE', '/v1/admin/servers/acc_otto', who), M.call('DELETE', '/v1/admin/servers/acc_otto', null, null, { 'X-Watch-Admin-Key': 'x' }), M.call('DELETE', '/v1/admin/servers', null, null, key), M.call('PUT', '/v1/admin/servers/acc_otto', null, '{}', key)]);
    ok(no.every(r => r.status === 404) && (await M.dump('VAULT', 'vault:acc_otto')).length > 3, '没有口令、不说是哪个账户的：什么也没删');
    ok((await M.call('DELETE', '/v1/admin/servers/acc_otto', null, null, key)).data.ok && (await M.dump('VAULT', 'vault:acc_otto')).map(x => x[0]).join() === 'quota,withdrawn' && await until(() => s.dead.size), '账户注销：和 TA 自己关掉一样，删光、收回');
    await M.consent('erin');
    const bad = i => ({ kind: 'webdav', version: '9.' + i, what: 'play', ok: false, at: Date.now(), code: 'http 500' }), post = list => M.call('POST', '/v1/servers/events', 'erin', { events: list });
    await post(Array.from({ length: 50 }, (_, i) => bad(i))); await post(Array.from({ length: 50 }, (_, i) => bad(50 + i))); await post([bad(0), bad(99)]);
    const sum = (await M.call('GET', '/v1/admin/servers', null, null, key)).data.errors.filter(x => x.kind === 'webdav' && x.version.startsWith('9.'));
    ok(sum.length === 60 && sum.find(x => x.version === '9.0').count === 2, '一个账户一天最多 60 种错进合计，报过的照数 ' + sum.length);
    const writes = async () => Object.fromEntries(await M.dump('VAULT', 'vault:acc_erin')).quota.writes, del = (id, at) => M.call('DELETE', `/v1/servers/${id}?at=${at}`, 'erin');
    const w0 = await writes();
    await del('00000001', 500); const w1 = await writes(); await del('00000001', 500); await del('00000001', 400);
    ok(w1 === w0 + 1 && await writes() === w1, '移除没有的：记一次墓碑算一次写，重复的不写');
    const many = [];
    for (let i = 0; i < 205; i += 41) many.push(...await Promise.all(Array.from({ length: 41 }, (_, j) => del((0xcc000000 + i + j).toString(16), 500))));
    ok(many.filter(r => r.status === 429).length >= 5, '不停地移除没有的：一样有上限');
    // 今天的次数过了今天就删
    const n = await M.mf.getDurableObjectNamespace('VAULT'), box = n.get(n.idFromName('vault:acc_erin'));
    await box.fetch('https://vault/age', { method: 'POST', body: '{}' });
    ok((await del('00000002', 500)).status === 200 && await writes() === 1, '过了一天：重新数');
  },

  async '发布的脚本'() {
    const run = (tag, has) => JSON.parse(execFileSync('python3', ['-I', '-B', '-c', `import sys,json,importlib.util as u
s=u.spec_from_file_location('d',sys.argv[1]);m=u.module_from_spec(s);s.loader.exec_module(m)
print(json.dumps(m.metadata(json.loads(sys.argv[2]),json.loads(sys.argv[3]))))`, path.join(here, 'deploy.py'), JSON.stringify(tag), JSON.stringify(has)], { encoding: 'utf8' }));
    const names = m => (m.migrations?.new_sqlite_classes || []).join(), a = run(null, []), b = run('v1', ['VAULT_KEY']), c = run('v2', ['WATCH_ADMIN_KEY']), three = run('v3', ['VAULT_KEY']), d = run('v4', ['VAULT_KEY']);
    ok(names(a) === 'WatchRoom,WatchInbox,ServerVault,ServerIndex,ServerPool' && names(b) === 'WatchInbox,ServerVault,ServerIndex,ServerPool' && names(c) === 'ServerVault,ServerIndex,ServerPool' && c.migrations.old_tag === 'v2' && names(three) === 'ServerPool' && three.migrations.old_tag === 'v3' && three.migrations.new_tag === 'v4' && !d.migrations, '迁移：从没有、v1、v2、v3 到 v4');
    // 以后加了类、TAG 往上走：线上是 v4 的也接得上，标签按数字比
    const go = (tag, top) => execFileSync('python3', ['-I', '-B', '-c', `import sys,json,importlib.util as u
s=u.spec_from_file_location('d',sys.argv[1]);m=u.module_from_spec(s);s.loader.exec_module(m)
top=json.loads(sys.argv[3])
if top: m.TAG=top; m.CLASSES+=[(top,'Later')]
t=json.loads(sys.argv[2])
print(json.dumps([m.known(t),m.metadata(t,['VAULT_KEY']).get('migrations') if m.known(t) else None]))`, path.join(here, 'deploy.py'), JSON.stringify(tag), JSON.stringify(top)], { encoding: 'utf8' }).trim();
    ok(go('v4', null) === '[true, null]' && go('v4', 'v5') === '[true, {"new_tag": "v5", "new_sqlite_classes": ["Later"], "old_tag": "v4"}]' && go('v4', 'v10').includes('["Later"]') && go('v3', 'v10').includes('["ServerPool", "Later"]') && go('v10', 'v10') === '[true, null]', '线上 v4、脚本往上走：只补后来的');
    ok([['v5', null], ['v11', 'v10'], ['v7', 'v10'], ['x', null], ['v04', null], ['4', null]].every(([t, top]) => go(t, top) === '[false, null]') && go(null, null).startsWith('[true'), '比脚本新的、不认得的标签：停下来');
    const made = [...source.matchAll(/^export class (\w+)/gm)].map(x => x[1]).sort().join();
    ok(d.bindings.filter(x => x.type === 'durable_object_namespace').map(x => x.class_name).sort().join() === made && names(a).split(',').sort().join() === made, '脚本里的每个类都绑上了，迁移里也都有 ' + made);
    const key = m => m.bindings.find(x => x.name === 'VAULT_KEY');
    ok(!key(b) && !key(d) && Buffer.from(key(c).text, 'base64').length === 32 && key(c).text !== key(run('v2', [])).text && d.keep_bindings.includes('secret_text'), 'VAULT_KEY：线上有就绝不带，没有才当场编一个');
    ok(d.bindings.every(x => x.type !== 'plain_text') && d.compatibility_flags.includes('global_fetch_strictly_public'), '没有测试用的变量');
    const knock = d.bindings.find(x => x.name === 'KNOCK');
    ok(knock.type === 'ratelimit' && knock.simple.limit === 30 && knock.simple.period === 60 && d.observability.logs.invocation_logs === false && d.observability.traces.enabled === false, '猜房间码有上限；日志不记请求的地址和头');
    const x = await import('data:text/javascript;base64,' + Buffer.from(source + '\nexport { site, network, plain };').toString('base64')), at = u => x.site(new URL(u));
    ok(at('https://a.b.pan.com') === 'pan.com:' && at('https://x.pan.com:8443') === 'pan.com:8443' && at('https://a.one.com.cn') === 'one.com.cn:' && at('https://a.two.co.uk') === 'two.co.uk:' && at('https://pan.cn') === 'pan.cn:', '哪几个主机算同一家');
    ok(x.network('203.0.113.7') === '203.0.113.7' && x.network('2001:db8:1:2:3:4:5:6') === '2001:db8:1:2' && x.network('2001:db8::1') === '2001:db8:0:0' && x.network('::1') === '0:0:0:0', '哪几个地址算同一个网络');
  },
};

// ———— 2026-12-23 安全检查里改的，一处一段 ————
const checks = {
  async '只有分享的钥匙：试着了房间码也进不去'() {
    const s = emby('https://guess.example.com');
    await M.consent('hedy');
    const a = await M.lend('hedy', share(s)), b = await M.lend('hedy', share(s, [item(5)], { token: undefined })), open = async () => (await M.call('POST', '/v1/rooms', 'hedy', { media: media(1), key: a.key })).data.code;
    const code = await open(), first = M.keys.get(code), other = M.keys.get(await open());
    await M.join(code, 'hedy');
    const page = async q => String((await M.call('GET', q, null, null, { 'Accept-Language': 'zh' })).raw), info = async q => String((await M.call('GET', `/v1/rooms/${code}?x=2${q}`, 'xena')).raw), enter = async key => (await M.join(code, 'xena', undefined, true, { key })).all.join();
    const bare = [await page('/w/' + code), await info(''), await enter(null)];
    for (const [name, key] of [['那一份的钥匙', a.key], ['同一份、另一个房间的链接', other]]) {
      const got = [(await page(`/w/${code}?key=${key}`)).replaceAll('?key=' + key, ''), await info('&key=' + key), await enter(key)];
      ok(got.join() === bare.join() && (await page(`/s?key=${key}&w=${code}`)).replaceAll(code, '999999') === await page(`/s?key=${key}&w=999999`), name + '：和什么都没带一样，看不出猜没猜着');
    }
    // 完整的链接：建房回的、房间里给的、换了一份以前的，都进得来，里面的钥匙也都打得开那一份
    const given = c => new URL(c.welcome.link).searchParams.get('key'), opens = async key => (await M.take('kate', key)).share?.id;
    const K = await M.join(code, 'kate', undefined, true, { key: first }), before = given(K);
    await M.call('PUT', `/v1/rooms/${code}/share`, 'hedy', { key: b.key });
    const old = await M.join(code, 'lars', undefined, true, { key: before }), after = given(old), late = await M.join(code, 'lily', undefined, true, { key: after });
    ok(K.welcome && old.welcome && late.welcome && [await opens(first), await opens(before), await opens(after)].join() === [a.id, a.id, b.id].join() && await enter(b.key) === bare[2], '完整的链接照常：换了一份以前的也进得来，每一把都打得开自己那一份');
  },

  async '半路放起分享的：只知道房间码的，那一会儿也请不了人'() {
    const s = emby('https://lurk.example.com');
    await M.consent('hugh');
    const lent = await M.lend('hugh', share(s)), p = (await M.call('POST', '/v1/rooms', 'hugh', { media: { path: '/a', title: 'a' } })).data.code, H = await M.join(p, 'hugh'), Z = await M.join(p, 'zara', undefined, true, { key: null }), ask = (who, to) => M.call('POST', `/v1/rooms/${p}/invite`, who, { to });
    Z.ws.close(1000, 'net');
    ok(Z.welcome && await until(() => H.all.some(x => x.includes('"away"'))) && (await M.call('PUT', `/v1/rooms/${p}/share`, 'hugh', { key: lent.key })).status === 200, '（放片库影片时凭房间码进来的，刚掉线，位置还留着）');
    ok((await ask('zara', 'zara')).err === 'not_member' && !(await M.dump('INBOX', 'inbox:acc_zara')).length && (await ask('hugh', 'zed')).status === 200, '请不了自己，拿不到那一份的钥匙；发起人照常请');
  },

  async '存着的令牌只给登录时的那台'() {
    const s = emby('https://bound.example.com'), lend = over => M.lend('olga', share(s, [item(3)], { token: undefined, ...over })), far = 'https://elsewhere.example.net';
    hosts.set(far, u => J({ Id: u.pathname.endsWith('/Public') ? 'whatever1' : s.user }));
    await M.consent('olga'); await M.lend('olga', share(s));
    const r = [await lend({ base: far, serverId: 'whatever1' }), await lend({ base: far }), await lend({ serverId: 'whatever1' }), await lend({ userId: 'someone1' })];
    ok(r.every(x => x.err === 'login_needed') && !wire.some(x => x.host === 'elsewhere.example.net') && (await lend({})).status === 200, '换了地址、换了一台、换了用户：请 App 重新登录，存着的不往别处送 ' + r.map(x => x.err || x.status));
  },

  async '正验着的时候：移除了那台、关掉又打开、换了登录、登出了；没有分享的服务器不留登录'() {
    const c = client(start(quick(base, { LOGIN_TRUST: 0, SHARES_MAX: 3, TERM_DAY: 60 }))), stored = async who => (await c.dump('VAULT', 'vault:acc_' + who)).map(x => x[0]).filter(k => /^[hku]:/.test(k));
    // 服务器认了，回答先扣着：做完 f 再放
    const during = async (s, who, sh, f) => {
      let go; const asked = new Promise(r => { s.over['/Users/'] = async () => { r(); await new Promise(done => { go = done; }); return J({ Id: s.user }); }; });
      const going = c.lend(who, sh, 0);
      await Promise.race([asked, going]); s.over = {}; await f(); go?.();
      return await going;
    };
    const cut = { 移除了那台: w => c.call('DELETE', '/v1/servers/ab12cd34?at=' + Date.now(), w), 关掉又打开: w => c.again(w) };
    for (const [i, [name, f]] of Object.entries(cut).entries()) {
      const s = emby(`https://undone${i}.example.com`), who = 'dora' + i;
      await c.consent(who); await c.call('PUT', '/v1/servers/ab12cd34', who, record(s, { lan: true }));
      const r = await during(s, who, share(s), () => f(who));
      ok(r.status === 410 && r.err === 'share_gone' && await until(() => s.dead.size) && !(await stored(who)).length, `正验着时${name}：不算，新登录的登出，什么都不留 ${r.err || r.status}`);
    }
    // 拿存着的登录去验，这当中另一台设备换了新的
    const s = emby('https://swap.example.com'), who = 'hope', bare = n => share(s, [item(n)], { token: undefined });
    await c.consent(who);
    const a = await c.lend(who, share(s, [item(1)]), 0), G = await c.take('gus', a.key);
    let b;
    const r = await during(s, who, bare(2), async () => { s.token = 'tok-second-abcd'; b = await c.lend(who, share(s, [item(3)]), 0); });
    ok(r.err === 'login_needed' && b.status === 200 && (await c.film(G.ticket, 0, { Range: 'bytes=0-9' })).status === 206 && !s.dead.has(s.token), '换了新的登录：旧的不写回去，新的不登出，以前的票接着能用 ' + (r.err || r.status));
    const r2 = await during(s, who, bare(4), async () => { for (const x of [a, b]) await c.call('DELETE', '/v1/shares/' + x.id, who); });
    ok(r2.err === 'login_needed' && await until(() => s.dead.has(s.token)) && !(await stored(who)).length, '最后一份停了、登出了：不写回去 ' + (r2.err || r2.status));
    // 没有分享的服务器：不留登录
    const x = emby('https://idle1.example.com', { at: 'bb000001' }), y = emby('https://idle2.example.com', { at: 'bb000002' }), logins = async () => (await stored('fay')).filter(k => k.startsWith('k:')).join();
    await c.consent('fay');
    const r3 = await c.call('POST', '/v1/shares', 'fay', { share: { consent: 1, server: share(x).server } });
    ok(r3.err === 'share_gone' && !(await logins()) && await until(() => x.dead.size), '一份都没分享，只交登录：不收，登出 ' + (r3.err || r3.status));
    x.dead.clear();
    await c.lend('fay', share(x, [item(1)]), 5); for (const n of [1, 2]) await c.lend('fay', share(y, [item(n)]), 0);
    await sleep(400);
    ok((await c.lend('fay', share(y, [item(3)], { token: undefined }), 0)).status === 200 && await until(() => x.dead.size, 2000) && await logins() === 'k:bb000002' && !y.dead.size, '过期的让出位置：它那台没有别的分享了，登录也登出');
    await c.mf.dispose();
  },

  async '停止分享：谁开的房间都知道'() {
    const s = emby('https://rooms.example.com'), more = [];
    await M.consent('gina');
    const a = await M.party('gina', share(s)), O = await M.join(a.data.code, 'gina');
    for (let i = 0; i < 20; i++) more.push(await M.call('POST', '/v1/rooms', 'fritz', { media: media(1), key: a.key }));
    const N = await M.join(more[19].data?.code, 'fritz');
    await M.call('DELETE', '/v1/shares/' + a.id, 'gina');
    ok(more.every(r => r.status === 200) && (await O.next('share'))?.share === null && (await N.next('share'))?.share === null, '朋友拿着它开了 20 个房间：分享的人自己的那个照样知道停了');
  },

  async '回 401 的不一定是令牌坏了'() {
    const s = emby('https://partly.example.com'), lend = (n, over) => M.lend('omar', share(s, [item(n)], over)), relogin = async () => (await M.call('GET', '/v1/shares', 'omar')).data.shares.some(x => x.relogin);
    await M.consent('omar');
    const A = await M.take('noel', (await lend(1)).key), B = await M.take('nina', (await lend(2, { token: undefined })).key), subs = () => M.film(A.ticket, 0, {}, '/subs/0'), st = [];
    hosts.set('https://signin.example.net', () => new Response('x', { status: 401 }));
    s.over['/Subtitles/'] = () => new Response('x', { status: 401 });
    // 自己是谁：认的，问不出来，被转到别处（那里说不行）
    for (const f of [() => null, () => new Response('x', { status: 503 }), () => new Response(null, { status: 302, headers: { Location: 'https://signin.example.net/' } })]) { s.over['/Users/'] = f; st.push((await subs()).status); }
    delete s.over['/Users/']; await sleep(200);
    ok(st.join() === '502,502,502' && !(await relogin()) && (await M.film(B.ticket, 0, { Range: 'bytes=0-9' })).status === 206, '只是字幕那一条不给：别的照常，不叫分享的人重新登录 ' + st);
    s.dead.add(s.token);
    ok((await subs()).status === 502 && await until(relogin), '自己是谁那里也不认：才算坏了');
  },

  async '清单按字节数着，一个账户合起来也有上限'() {
    const c = client(start(quick(base, { ITEMS_TEXT: 3000, SHARES_TEXT: 6000, TERM_DAY: 60, SMALL_TIMEOUT: 1500 }))), s = emby('https://bytes.example.com'), who = 'mimi';
    // 一条约 1000 字节（500 个字）
    const lend = (t, list, over = { token: undefined }) => c.lend(who, { ...share(s, list.map(n => item(n, { name: '片'.repeat(255) })), over), film: { path: `ext:ab12cd34/tv/${t}/1`, title: '片' } }, 0);
    const keys = async () => (await c.dump('VAULT', 'vault:acc_mimi')).map(x => x[0]), films = async () => (await c.call('GET', '/v1/shares', who)).data.shares.map(x => x.film.path.split('/')[2]).sort().join();
    await c.consent(who);
    const a = await lend('a', [1, 2], {});
    await lend('a', [3]);
    ok((await c.take('ned', a.key)).share.items.map(i => i.path.slice(-1)).join() === '2,3', '一份的长短按字节算，不按几个字：先丢最早交的');
    const b = await lend('b', [4, 5]), no = await lend('c', [6, 7]);
    ok(b.status === 200 && no.status === 409 && no.err === 'too_many' && (await lend('b', [4, 5])).id === b.id && await films() === 'a,b', '合起来放不下了：不收新的，已经有的照样能再分享');
    await c.call('PUT', '/v1/shares/' + a.id, who, { days: 5 }); await sleep(400);
    ok((await lend('c', [6, 7])).status === 200 && await films() === 'b,c', '过期的让出位置');
    ok((await c.call('DELETE', '/v1/shares/' + b.id, who)).status === 200 && await films() === 'c' && (await lend('b', [4, 5])).status === 200 && (await c.call('DELETE', '/v1/servers/ab12cd34?at=' + Date.now(), who)).status === 200 && !(await keys()).some(k => /^[hku]:/.test(k)) && await until(() => s.dead.size), '满了：照样停得掉，移除得了');
    s.dead.clear(); await lend('a', [1, 2], {}); await lend('b', [4, 5]);
    ok((await lend('c', [6, 7])).err === 'too_many' && (await c.call('DELETE', '/v1/servers', who)).status === 200 && (await keys()).join() === 'quota,withdrawn', '……关得掉');
    await c.mf.dispose();
  },
};

/** 真的服务器：分享 → 转一段 → 字幕 → 停止分享 → 令牌真的作废；监控也走一遍 */
async function real(kind, url, accounts) {
  const env = Object.fromEntries(fs.readFileSync(accounts, 'utf8').split('\n').filter(Boolean).map(l => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
  const auth = (dev, t) => ({ Authorization: `MediaBrowser Client="Cuven max", Device="${dev}", DeviceId="${dev.length}-watch", Version="1"${t ? `, Token="${t}"` : ''}`, 'Content-Type': 'application/json' });
  const login = async dev => (await fetch(url + '/Users/AuthenticateByName', { method: 'POST', headers: auth(dev), body: JSON.stringify({ Username: env.VIEWER_USER, Pw: env.VIEWER_PASS }) })).json();
  const phone = await login('iPhone'), lent = await login('Cuven Watch'), t = lent.AccessToken, user = lent.User.Id;
  const ask = async (p, tok) => fetch(url + p, { headers: auth('iPhone', tok) });
  const info = await (await ask('/System/Info/Public')).json();
  const list = await (await ask(`/Items?Recursive=true&IncludeItemTypes=Movie,Episode&Fields=MediaSources,MediaStreams&userId=${user}`, phone.AccessToken).then(r => (r.ok ? r : ask(`/Users/${user}/Items?Recursive=true&IncludeItemTypes=Movie,Episode&Fields=MediaSources,MediaStreams`, phone.AccessToken)))).json();
  const text = m => m.MediaStreams.find(x => x.Type === 'Subtitle' && x.IsExternal && ['srt', 'subrip', 'ass'].includes(x.Codec));
  const it = list.Items.find(i => i.MediaSources?.[0] && text(i.MediaSources[0])) || list.Items.find(i => i.MediaSources?.[0]), src = it.MediaSources[0], sub = text(src);
  const c = client(start(quick(base, { CHECK_SOON: 100 }), { bindings: { CLOUD_TEST_ORIGINS: url } }));
  hosts.set(url, async (u, h, req) => fetch(u, { method: req.method, headers: Object.fromEntries(Object.entries(h).filter(([k]) => !['host', 'connection', 'content-length', 'transfer-encoding'].includes(k))), redirect: 'manual' }).then(r => new Response(r.body, { status: r.status, headers: Object.fromEntries([...r.headers].filter(([k]) => !['transfer-encoding', 'connection'].includes(k) && !(r.headers.has('content-encoding') && /^content-(encoding|length)$/.test(k)))) })));
  // 监控只在 https 上带令牌：给它一个 https 的名字，替身里转到真的那台
  const alias = `https://real-${kind}.example.com`;
  hosts.set(alias, (u, h, req) => hosts.get(url)(new URL(u.pathname + u.search, url), h, req));
  await c.consent('real');
  await c.call('PUT', '/v1/servers/ab12cd34', 'real', { kind, name: 'x', base: alias, token: phone.AccessToken, userId: user, serverId: info.Id, updated: 5 });
  const mon = await until(async () => { const x = (await c.call('GET', '/v1/servers', 'real')).data.servers[0]; return x.status.checked && x; });
  ok(mon.status.state === 'up' && mon.status.version === info.Version && mon.news.length > 0 && mon.news.every(x => x.added > 0 && x.title), `${kind} ${info.Version}：监控在线，新加入的 ${mon.news.length} 部`);
  const file = `/Videos/${it.Id}/stream.${src.Container}?static=true&MediaSourceId=${src.Id}`;
  const sh = { consent: 1, server: { id: 'ab12cd34', kind, base: url, serverId: info.Id, userId: user, token: t }, film: { path: 'ext:ab12cd34/' + it.Id, title: 'x' }, items: [{ path: 'ext:ab12cd34/' + it.Id, item: it.Id, source: src.Id, file, name: 'a.mkv', container: src.Container, size: src.Size, subs: sub ? [{ index: sub.Index, ext: sub.Codec === 'ass' ? 'ass' : 'srt', lang: 'zh', name: '' }] : [] }] };
  const made = await c.lend('real', sh), G = await c.take('guest', made.key);
  ok(made.status === 200 && G.status === 200, `${kind}：分享 ${made.err || ''}`);
  const r = await c.film(G.ticket, 0, { Range: 'bytes=1000-66535' });
  const want = Buffer.from(await (await fetch(url + file, { headers: { ...auth('iPhone', phone.AccessToken), Range: 'bytes=1000-66535' } })).arrayBuffer());
  ok(r.status === 206 && r.raw.equals(want) && r.raw.length === 65536, `${kind}：转发的一段和直接取的一样`);
  if (sub) { const x = await c.film(G.ticket, 0, {}, '/subs/0'); ok(x.status === 200 && x.raw.length > 10, `${kind}：字幕`); }
  ok((await ask('/Users/' + user, t)).status === 200, `${kind}：（停止以前令牌有效）`);
  await c.call('DELETE', '/v1/shares/' + made.id, 'real');
  ok(await until(async () => (await ask('/Users/' + user, t)).status === 401) && (await ask('/Users/' + user, phone.AccessToken)).status === 200, `${kind}：停止以后令牌真的作废，用户自己的那个还在`);
  await fetch(url + '/Sessions/Logout', { method: 'POST', headers: auth('iPhone', phone.AccessToken) });
  await c.mf.dispose();
}
for (const k of ['EMBY', 'JELLYFIN']) if (process.env[k + '_URL']) parts['真的 ' + k] = () => real(k.toLowerCase(), process.env[k + '_URL'], process.env[k + '_ACCOUNTS']);

// 各段用各自的账户、各自的假服务器：一起跑。分成两组：同时起的 Worker 太多，掐着时间的那几段会超
for (const list of [parts, checks]) await Promise.all(Object.entries(list).filter(([k]) => !process.env.ONLY || k.includes(process.env.ONLY)).map(async ([name, f]) => {
  try { await f(); console.log('■', name); } catch (e) { fail++; console.log('  ✗', name, e.stack); }
}));
ok(!logs.join('').match(/example\.(com|net|org)|hunter2|tok-/), '日志里没有地址、口令、令牌');
console.log(`\n云端：${pass} 通过，${fail} 失败`);
await Promise.all([M, F, L].map(c => c.mf.dispose()));
process.exit(fail ? 1 : 0);
