// 「Cuven 云端」的本机测试：外接服务器的保管、监控、遥测，一起看借用。Miniflare 跑真的 Worker + Durable Object，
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

/** 只给测试用的一扇窗：把存储里的东西全倒出来看；叫房间出几次错、慢一点（film-trouble）。线上的代码里没有 */
function windowed(s) {
  const put = (a, more) => { if (s.split(a).length !== 2) throw new Error('没找到 ' + a); s = s.replace(a, () => a + more); };
  const dump = "    if (op.endsWith('dump')) return json([...(await this.ctx.storage.list())].map(([k, v]) => [k, v instanceof Uint8Array ? 'bytes:' + btoa(String.fromCharCode(...v)) : v]));\n";
  put('  async act(op, b) {\n', dump + "    if (op === 'age') { await this.ctx.storage.put('quota', this.quota = { ...this.quota, day: 1 }); return json({}); }\n");
  put('  async lend(op, b) {\n', dump + "    if (op === 'film-trouble') { this.trouble = b; return json({}); }\n    if (this.trouble && this.trouble.op === op && this.trouble.times-- > 0) throw new Error('trouble');\n");
  put('  async alarm() {\n    const s = this.ctx.storage;\n', "    console.log('ring');\n");
  put('  async bind(v, code) {\n', '    const pause = BIND_PAUSE;\n');
  put("      const r = await toVault(this.env, v.uid, 'loan-bind', { lid: v.lid, code });\n", '      if (pause) await new Promise(r => setTimeout(r, pause));\n');
  return s + '\nconst BIND_PAUSE = 0;\n';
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
function emby(origin, { id = 'srv' + hosts.size + 'abcdef0123', kind = 'emby', token = 'tok-' + Math.random().toString(16).slice(2) + 'abcd', user = 'usr' + hosts.size + 'fedcba98', items = [] } = {}) {
  const s = { origin, id, kind, token, user, items, over: {}, dead: new Set(), version: kind === 'emby' ? '4.10.3.0' : '12.4.0' };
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
  async trouble(code, op, times) { const n = await mf.getDurableObjectNamespace('WATCH'); await n.get(n.idFromName('room:' + code)).fetch('https://room/film-trouble', { method: 'POST', body: JSON.stringify({ op, times }) }); },
  async dump(ns, name) { return (await (await (await mf.getDurableObjectNamespace(ns)).get((await mf.getDurableObjectNamespace(ns)).idFromName(name))).fetch(ns === 'VAULT' ? 'https://vault/dump' : 'https://room/film-dump', { method: 'POST', body: '{}' })).json(); },
  /** x：会放借来的影片的 App；key：链接里的钥匙（null：只知道房间码）；hello：接上就打招呼 */
  async join(code, who, dev = 'dev-' + who + '-0001', x = true, { key = x ? this.keys.get(code) : null, hello = true } = {}) {
    const r = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code}/ws?d=${dev}${x ? '&x=1' : ''}${key ? '&key=' + key : ''}`, { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-' + who } });
    if (r.status !== 101) return { status: r.status, err: (await r.json().catch(() => ({}))).error };
    const all = [], box = [], ws = r.webSocket, c = { ws, all, status: 101, closed: null, send: o => ws.send(JSON.stringify(o)),
      next: (t, ms = 3000) => until(() => { const i = box.findIndex(m => m.t === t); return i >= 0 ? box.splice(i, 1)[0] : null; }, ms) };
    ws.addEventListener('message', e => { all.push(e.data); box.push(JSON.parse(e.data)); });
    ws.addEventListener('close', e => { c.closed = e.code; });
    ws.accept();
    c.hello = async () => {
      c.send({ t: 'hello', device: dev });
      if (x) { c.welcome = await until(() => box.some(m => m.t === 'error') || c.next('welcome', 0)); if (c.welcome === true) c.welcome = null; c.ticket = c.welcome?.share?.ticket; }
      return c;
    };
    return hello ? await c.hello() : c;
  },
  film(code, ticket, n = 0, headers = {}, tail = '') { return this.call('GET', `/v1/rooms/${code}/film/${n}${tail}`, null, null, { 'X-Watch-Token': ticket, ...headers }); },
});
const record = (s, over = {}) => ({ kind: s.kind, name: 'Grandma NAS', base: s.origin, username: 'grandpa', password: 'hunter2 horse', token: s.token, userId: s.user, serverId: s.id, version: s.version, added: 1, updated: Date.now(), lan: false, ...over });
const item = (n, over = {}) => ({ path: `ext:ab12cd34/${n}`, item: String(n), source: 'mediasource_' + n, file: `/Videos/${n}/stream.mkv?static=true&MediaSourceId=mediasource_${n}`, name: `Film ${n}.mkv`, container: 'mkv', size: film.length, duration: 60, subs: [{ index: 3, ext: 'ass', lang: 'zh-Hans', name: '简体' }], ...over });
const share = (s, items = [item(1), item(2)], over = {}) => ({ consent: 1, server: { kind: s.kind, base: s.origin, serverId: s.id, userId: s.user, token: s.token, ...over }, items });
const media = (n, over = {}) => ({ path: `ext:ab12cd34/${n}`, title: '外接影片', kind: 'movie', ...over });

const base = windowed(source);
const slowOnes = { CHECK_SOON: 100, CHECK_EVERY: 1200, CHECK_SPREAD: 1, CHECK_GAP: 300, CHECK_RETRY: '[600, 1200, 1800]', CHECK_BLOCKED: 3000, AWAY_GRACE: 1200, FILM_CHECK: 250, FILM_IDLE: 900, FILM_STALE: 700, OWED_RETRY: '[400, 800]', NOBODY_MAX: 60_000 };
const M = client(start(quick(base, { SMALL_TIMEOUT: 1500 })));                                  // 平常的
const F = client(start(quick(base, { ...slowOnes, SMALL_TIMEOUT: 1500 })));                      // 时限缩短的
const L = client(start(quick(base, { FILM_BYTES: 300_000, FILM_ROOM_BYTES: 450_000, FILM_REQS: 5, FILM_FLOWS: 2, FILM_ACCOUNT_FLOWS: 3, FILM_CHECK_BYTES: 1000, FILM_SITES: 3 })));   // 上限缩小的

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
    ok((await M.call('PUT', '/v1/servers', who, { consent: { version: 2, at: 1 } })).err === 'bad_consent', '不认得的同意不收');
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
    const codes = [];
    for (let i = 0; i < 190; i += 38) codes.push(...await Promise.all(Array.from({ length: 38 }, () => put({ updated: 6 }, 'bbbb0000'))));
    ok(codes.filter(x => x.status === 429).length >= 5 && (await M.call('DELETE', '/v1/servers/bbbb0000?at=99', who)).status === 200, '一天写 200 次：再写 429；删照样能删');
  },

  async '没有 VAULT_KEY、换了钥匙'() {
    const n = client(start(base, { bindings: { VAULT_KEY: '' } }));
    const s = emby('https://nokey.example.com');
    const r = await Promise.all([n.consent('dan'), n.call('GET', '/v1/servers', 'dan'), n.call('PUT', '/v1/servers/ab12cd34', 'dan', record(s)), n.call('POST', '/v1/servers/events', 'dan', { events: [] }), n.call('POST', '/v1/rooms', 'dan', { media: media(1), share: share(s) })]);
    ok(r.every(x => x.status === 503 && x.err === 'cloud_unavailable'), '没有机密：保管、借用回 503');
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
    const refuse = async bases => (await Promise.all(bases.map(b => M.call('POST', '/v1/rooms', who, { media: media(1), share: share(s, undefined, { base: b }) })))).map((r, i) => (r.status === 200 || !['share_unreachable', 'share_invalid'].includes(r.err) ? bases[i] + ' → ' + (r.err || r.status) : null)).filter(Boolean);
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
      const from = wire.length, r = await M.call('POST', '/v1/rooms', who + to.length, { media: media(1), share: share(via) });
      if (r.err !== 'consent_required') bad.push(to);
      await M.consent('hop' + to.length);
      const r2 = await M.call('POST', '/v1/rooms', 'hop' + to.length, { media: media(1), share: share(via) });
      if (r2.err !== 'share_unreachable' || wire.slice(from).some(x => x.host !== 'redir.example.com' && x.host === new URL(to, 'https://redir.example.com').host && x.h['user-agent'] && x.path === new URL(to, 'https://redir.example.com').pathname && x.host !== 'addr.example.com')) bad.push(to);
    }
    ok(!bad.length, '跳到内网、自己的服务、http、带口令的：都不跟 ' + bad.join('；'));
    via.over['/System'] = u => new Response(null, { status: 302, headers: { Location: u.pathname + '?' + (Number(u.search.slice(1)) + 1) } });
    await M.consent('loop');
    const from = wire.length;
    ok((await M.call('POST', '/v1/rooms', 'loop', { media: media(1), share: share(via) })).err === 'share_unreachable' && wire.slice(from).filter(x => x.host === 'redir.example.com').length === 6, '一直跳：最多跟 5 次');
  },

  async '借出去：验、写错的、上限'() {
    const s = emby('https://lend.example.com'), who = 'host2';
    const make = (sh, m = media(1), w = who) => M.call('POST', '/v1/rooms', w, { media: m, share: sh });
    ok((await make(share(s))).err === 'consent_required', '云端没同意过：不借');
    await M.consent(who);
    ok((await make({ ...share(s), consent: undefined })).err === 'consent_required', '没带同意：不借');
    const files = ['/Items/1/Download', '/emby/Items/1/Download', '/Videos/1/stream.m3u8?static=true', '/Videos/1/stream.M3U?static=true', '/Videos/1/original.srt', '/Videos/1/original.jpg', '/Videos/1/stream?static=true&container=m3u8', '/Videos/1/stream?static=true&Container=html',
      '/Videos/1/../../etc', '/Videos/1/stream.mkv?static=true&api_key=x', '/Videos/1/stream.mkv', '/Videos/1/stream.mkv?static=false', '/Videos/%2e%2e/stream?static=true', '//evil.example.net/Videos/1/stream?static=true', '/Videos/1/stream.mkv?static=true&static=true', '/Videos/1\\x/stream?static=true', '/Videos/1/stream.mkv?static=true\r\nX: 1', '/Videos/1/stream.mkv?static=true\n', '/Videos/1/master.m3u8', '/Users/1/Items', '/System/Shutdown', '/Items/1/Download?tag=a%0d', '/Items/1/Download#x', '/Items/1/Download/x', '@evil.example.net/Videos/1/stream?static=true', '/emby/emby/Videos/1/stream?static=true', '/Videos/1/stream.mkv?static=true&tag=http://x', '', null, 5];
    const ours = () => wire.filter(x => x.host === 'lend.example.com').length, n = ours(), r1 = await Promise.all(files.map(f => make(share(s, [item(1, { file: f })]))));
    ok(r1.every(r => r.err === 'share_invalid') && ours() === n, `影片地址 ${files.length} 种写法都不收 ${files.filter((f, i) => r1[i].err !== 'share_invalid').join('；')}`);
    const good = ['/emby/Videos/1/original.mkv?mediaSourceId=mediasource_1&tag=ab_c.d-1', '/Videos/1/stream.ts?static=true', '/videos/1/stream?Static=TRUE&container=mkv'];
    const r2 = [];
    for (const [i, f] of good.entries()) { await M.consent('fg' + i); r2.push(await make(share(s, [item(1, { file: f })]), media(1), 'fg' + i)); }
    ok(r2.every(r => r.status === 200), '认得的写法都收');
    const items = [[], Array.from({ length: 201 }, (_, i) => item(i + 1)), [item(1), item(1)], [item(1), item(2, { path: 'ext:ffffffff/2' })], [item(1, { path: '/片库/a.mkv' })], [item(1, { source: 'a/b' })], [item(1, { item: '../1' })], [item(1, { subs: [{ index: 1, ext: 'exe' }] })], [item(1, { subs: [{ index: '../1', ext: 'srt' }] })], [item(1, { subs: Array(61).fill({ index: 1, ext: 'srt' }) })], 'x', [null]];
    ok((await Promise.all(items.map(i => make(share(s, i))))).every(r => r.err === 'share_invalid'), '清单写得不对的：都不收');
    ok((await make(share(s), media(9))).err === 'share_invalid', '正要放的不在清单里：不收');
    for (const over of [{ token: 'a\r\nb: ccccc' }, { token: '' }, { userId: '' }, { serverId: 'x/y' }, { kind: 'webdav' }]) if ((await make(share(s, undefined, over))).err !== 'share_invalid') ok(false, '服务器写得不对 ' + JSON.stringify(over));
    ok((await make(share(s, undefined, { serverId: 'another1' }))).err === 'share_mismatch', '不是这台：share_mismatch');
    ok((await make(share(s, undefined, { token: 'wrong-token-1' }))).err === 'share_refused', '令牌不行：share_refused');
    ok((await make(share(s, undefined, { base: 'https://gone.example.com' }))).err === 'share_unreachable', '连不上：share_unreachable');
    const slow = emby('https://slow.example.com');
    slow.over['/System'] = async () => { await sleep(4000); return null; };
    const t = Date.now();
    ok((await make(share(slow))).err === 'share_unreachable' && Date.now() - t < 3500, '太慢的：不一直等');
    const rooms = await Promise.all(Array.from({ length: 5 }, () => make(share(s))));
    ok(rooms.filter(r => r.status === 200).length === 3 && rooms.filter(r => r.err === 'too_many').length === 2, '同时 5 场：只借 3 场');
    const code = rooms.find(r => r.status === 200).data.code;
    ok((await M.call('DELETE', `/v1/rooms/${code}/share`, 'other2')).err === 'not_host' && (await M.call('PUT', `/v1/rooms/${code}/share`, 'fg0', { share: share(s) })).err === 'not_host', '不是发起人：不能换、不能收');
    ok((await M.call('PUT', `/v1/rooms/${code}/share`, who, { share: share(s, [item(5)]) })).status === 200, '名额满了，同一个房间照样能换一份');
    ok((await make(share(s))).err === 'too_many' && (await M.call('DELETE', `/v1/rooms/${code}/share`, who)).status === 200 && await until(async () => (await make(share(s, undefined))).status !== 429), '收回一场：名额还回来');
    ok((await M.call('PUT', '/v1/rooms/000002/share', who, { share: share(s) })).status === 404, '没有的房间：404');
    const p = await M.call('POST', '/v1/rooms', 'post1', { media: { path: '/a', title: 'a', poster: 'https://nas.example.com/x.jpg' } });
    const p2 = await Promise.all(['http://image.tmdb.org/a', 'https://image.tmdb.org.evil.com/a', 'https://image.tmdb.org@evil.com/a', 'https://image.tmdb.org:8443/a', 'https://evilcuven.us/a'].map(x => M.call('POST', '/v1/rooms', 'post1', { media: { path: '/a', title: 'a', poster: x } })));
    ok([p, ...p2].every(r => r.status === 200 && !r.data.room.media.poster), '海报：别的地址丢掉');
    for (const x of ['https://image.tmdb.org/t/p/w500/x.jpg', 'https://is1-ssl.mzstatic.com/image/thumb/a/600x900.jpg']) ok((await M.call('POST', '/v1/rooms', 'post1', { media: { path: '/a', title: 'a', poster: x } })).data.room.media.poster === x, '海报：留着 ' + new URL(x).host);
  },

  async '一整场：转发、换集、换季、收回，哪儿都不露出服务器'() {
    const s = emby('https://hidden-host.example.com'), seen = [];
    const see = r => { seen.push(r.raw.toString('latin1'), JSON.stringify([...r.h])); return r; };
    await M.consent('hana');
    const made = see(await M.call('POST', '/v1/rooms', 'hana', { media: media(1, { poster: s.origin + '/Items/1/Images/Primary' }), share: share(s) })), code = made.data.code;
    ok(made.status === 200, '带着借的建房');
    const stored = JSON.stringify(await M.dump('WATCH', 'room:' + code));
    ok(!new RegExp(`hidden-host|${s.token}|${s.id}|${s.user}`).test(stored), '房间存储里是密文');
    const A = await M.join(code, 'hana'), B = await M.join(code, 'gus');
    ok(/^[A-Za-z0-9_-]{43}$/.test(A.ticket) && /^[A-Za-z0-9_-]{43}$/.test(B.ticket) && A.ticket !== B.ticket, '每台设备各一张票');
    const it = B.welcome.share.items[0];
    ok(JSON.stringify(it) === JSON.stringify({ n: 0, path: 'ext:ab12cd34/1', name: 'Film 1.mkv', container: 'mkv', size: film.length, duration: 60, subs: [{ n: 0, ext: 'ass', lang: 'zh-Hans', name: '简体' }] }), '清单只有契约里那几项');
    const get = async (...a) => see(await M.film(code, ...a));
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
    ok((await Promise.all(['x'.repeat(43), '', B.ticket.slice(1), B.ticket + 'a', B.ticket.toLowerCase()].map(t => get(t)))).every(x => x.status === 401 && x.err === 'share_ticket'), '票不对：401');
    ok((await M.call('POST', `/v1/rooms/${code}/film/0`, null, '{}', { 'X-Watch-Token': B.ticket })).status === 404, '只有 GET');
    const other = await M.call('POST', '/v1/rooms', 'hana', { media: media(1), share: share(emby('https://second.example.com')) });
    ok(see(await M.film(other.data.code, B.ticket)).status === 401, '票只在自己那个房间有用');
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
    r = see(await M.call('PUT', `/v1/rooms/${code}/share`, 'hana', { share: share(s, [item(21), item(22)]) }));
    const again = await B.next('share');
    ok(r.data.ok && again.share.items.length === 2 && again.share.items[0].path === 'ext:ab12cd34/21' && again.share.ticket !== B.ticket, '换一份：大家收到新的清单和票');
    ok((await get(B.ticket)).status === 401 && (await get(again.share.ticket, 0, { Range: 'bytes=0-1' })).status === 206 && !s.dead.size, '旧的票作废，新的能用；同一个令牌不登出');
    see(await M.call('GET', '/v1/rooms/' + code, 'gus')); see(await M.call('GET', '/w/' + code)); see(await M.call('GET', '/v1/servers', 'hana'));
    // 收回
    A.inbox = 0;
    r = see(await M.call('DELETE', `/v1/rooms/${code}/share`, 'hana'));
    ok(r.data.ok && (await B.next('share'))?.share === null && (await get(again.share.ticket)).status === 401, '收回：大家知道，票当场作废');
    ok(await until(() => s.dead.has(s.token)), '收回：令牌在服务器上登出了');
    ok(!(await M.dump('WATCH', 'room:' + code)).some(x => x[0] === 'share'), '收回：存的删了');
    const all = [...A.all, ...B.all, ...seen, ...logs].join('\n');
    const hit = ['hidden-host', s.token, s.id, s.user, 'Grandma', 'grandpa', 'hunter2', 'secret-host', 'mediasource'].filter(x => all.toLowerCase().includes(x.toLowerCase()));
    ok(all.length > 5000 && !hit.length, `所有人收到的、所有接口回的、日志里（${all.length} 字）：没有服务器的地址、名字、用户、令牌、编号 ${hit.join()}`);
    A.ws.close(); B.ws.close();
  },

  async '老版本的 App、长的清单'() {
    const s = emby('https://long.example.com'), many = Array.from({ length: 150 }, (_, i) => item(i + 1, { name: `E${i + 1} ${'x'.repeat(150)}.mkv`, subs: [] }));
    await M.consent('lena');
    const r = await M.call('POST', '/v1/rooms', 'lena', { media: media(100), share: share(s, many.map(({ duration, ...x }) => x)) });
    ok(r.status === 200, '一季 150 集：收得下 ' + (r.err || ''));
    const A = await M.join(r.data.code, 'lena'), it = A.welcome.share.items;
    ok(it.length === 61 && it[0].n === 69 && it.at(-1).n === 129, '清单太长：只发正在放的前后各 30 集');
    A.send({ t: 'media', media: media(140) });
    const n = (await A.next('share')).share;
    ok(n.items[0].n === 109 && n.items.at(-1).n === 149 && n.ticket === A.ticket, '换集时补上那前后的，票不变');
    const old = await M.join(r.data.code, 'olaf', 'dev-olaf-0001', false), e = await old.next('error');
    ok(e?.code === 'update_required' && e.message === '请先更新 Cuven，再加入这次一起看。' && await until(() => old.closed) && old.all.length === 1, '没带 x=1：叫 TA 更新，断开，别的什么都没收到');
    const p = (await M.call('POST', '/v1/rooms', 'lena', { media: { path: '/a', title: 'a' } })).data.code;
    const B = await M.join(p, 'olaf', 'dev-olaf-0001', false);
    ok((await B.next('welcome')) && !B.all[0].includes('"share"'), '没有借来的房间：老版本照常');
    await M.join(p, 'lena');
    await M.call('PUT', `/v1/rooms/${p}/share`, 'lena', { share: share(s) });
    ok((await B.next('error'))?.code === 'update_required' && await until(() => B.closed), '半路才借来的：老版本的请出去');
    A.ws.close();
  },

  async '票：断开、被顶掉、离开、结束、关掉云端'() {
    const s = emby('https://ticket.example.com');
    await F.consent('tina');
    const mk = async (o = s) => (await F.call('POST', '/v1/rooms', 'tina', { media: media(1), share: share(o) })).data.code;
    const st = async (c, t) => (await F.film(c, t, 0, { Range: 'bytes=0-1' })).status;
    let c = await mk();
    const A = await F.join(c, 'tina'); let B = await F.join(c, 'gail');
    B.ws.close(1000, 'net');
    await A.next('member'); await sleep(200);
    ok(await st(c, B.ticket) === 206, '掉线：票还能用');
    let B2 = await F.join(c, 'gail');
    ok(B2.ticket === B.ticket, '很快回来：还是那张');
    const B3 = await F.join(c, 'gail');
    ok(B3.ticket !== B2.ticket && await st(c, B2.ticket) === 401 && await st(c, B3.ticket) === 206, '同一台设备又连一条，旧的被顶掉：旧票作废');
    B3.ws.close(1000, 'net');
    await sleep(1500);
    ok(await st(c, B3.ticket) === 401, '过了时限没回来：作废');
    B = await F.join(c, 'gail'); B.send({ t: 'bye' });
    ok(await until(async () => await st(c, B.ticket) === 401), '离开：作废');
    B = await F.join(c, 'gail');
    A.ws.close(1000, 'net'); await sleep(1800);
    ok(await st(c, B.ticket) === 206 && !s.dead.size, '发起人只是掉线：不收回');
    const A2 = await F.join(c, 'tina'), pad = await F.join(c, 'tina', 'dev-ipad-0001');
    pad.send({ t: 'bye' }); await sleep(300);
    ok(await st(c, B.ticket) === 206, '发起人的一台设备离开、另一台还在：不收回');
    A2.send({ t: 'bye' });
    ok((await B.next('share'))?.share === null && await st(c, B.ticket) === 401 && await until(() => s.dead.size), '发起人离开：收回、登出');
    const e = emby('https://end.example.com'); c = await mk(e);
    const H = await F.join(c, 'tina'), G = await F.join(c, 'gail');
    H.send({ t: 'end' });
    ok((await G.next('ended')) && await st(c, G.ticket) === 401 && await until(() => e.dead.size), '结束：作废、登出');
    // 正放着时关掉云端：放到一半的也掐断
    const w = emby('https://withdraw.example.com'); c = await mk(w);
    const X = await F.join(c, 'gail');
    w.over['/Videos/1/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 1000)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const t0 = Date.now(), going = F.film(c, X.ticket).then(r => r.raw.length, () => -1);
    await sleep(500);
    ok((await F.call('DELETE', '/v1/servers', 'tina')).data.ok && (await X.next('share'))?.share === null && await st(c, X.ticket) === 401 && await until(() => w.dead.size), '关掉云端：正借着的收回、登出');
    const n = await going;
    ok(n < 200_000 && Date.now() - t0 < 6000, '正在转的那一条：掐断');
    ok((await F.call('POST', '/v1/rooms', 'tina', { media: media(1), share: share(w) })).err === 'consent_required', '关掉以后：不再借');
    // 验的当中关掉
    const v = emby('https://race.example.com'); await F.consent('rae');
    v.over['/Users/'] = async () => { await sleep(500); return null; };
    const racing = F.call('POST', '/v1/rooms', 'rae', { media: media(1), share: share(v) });
    await sleep(200); await F.call('DELETE', '/v1/servers', 'rae');
    ok((await racing).err === 'consent_required' && await until(() => v.dead.size), '正验着时关掉：不借，令牌登出');
    // 一直不出声的
    const q = emby('https://silent.example.com'); await F.consent('sid');
    c = (await F.call('POST', '/v1/rooms', 'sid', { media: media(1), share: share(q) })).data.code;
    const Q = await F.join(c, 'sid');
    q.over['/Videos/1/'] = () => new Response(new ReadableStream({ start(k) { k.enqueue(film.subarray(0, 10)); } }), { headers: { 'Content-Length': '200000' } });
    const t1 = Date.now(); await F.film(c, Q.ticket).catch(() => {});
    ok(Date.now() - t1 < 5000, '对方服务器收了请求不出声：断开，不一直占着');
    // 令牌坏了就停
    q.over = {}; q.dead.add(q.token);
    const s1 = await F.film(c, Q.ticket), before = wire.length, s2 = await F.film(c, Q.ticket);
    ok(s1.status === 502 && await until(async () => (await F.film(c, Q.ticket)).status === 502) && s2.status === 502 && wire.slice(before).filter(x => x.host === 'silent.example.com').length <= 1, '服务器说 401：停下，不一遍遍去问');
  },

  async '用量上限'() {
    const s = emby('https://quota.example.com');
    await L.consent('quin');
    const c = (await L.call('POST', '/v1/rooms', 'quin', { media: media(1), share: share(s) })).data.code;
    const A = await L.join(c, 'quin'), B = await L.join(c, 'gwen');
    await L.film(c, A.ticket); await sleep(100);
    await L.film(c, A.ticket).catch(() => {}); await sleep(100);
    let r = await L.film(c, A.ticket);
    ok(r.status === 429 && r.err === 'share_limit', '一台设备用够了：429');
    A.ws.close(1000, 'x'); await sleep(100); const A2 = await L.join(c, 'quin'), A3 = await L.join(c, 'quin');
    ok((await L.film(c, A3.ticket)).status === 429 && (await L.film(c, (await L.join(c, 'quin', 'dev-quin-0002')).ticket)).status === 429, '重新连上、换了票、换一台设备：用量不清零');
    r = await L.film(c, B.ticket).catch(() => null); await sleep(100);
    ok((await L.film(c, B.ticket)).status === 429, '整个房间一天的用够了：别人也 429');
    const d = (await L.call('POST', '/v1/rooms', 'quin', { media: media(1), share: share(s) })).data.code, D = await L.join(d, 'quin');
    const n = []; for (let i = 0; i < 6; i++) n.push((await L.film(d, D.ticket, 0, { Range: 'bytes=0-1' })).status);
    ok(n.join() === '206,206,206,206,206,429', '次数上限');
    const E = await L.join(d, 'gwen');
    s.over['/Videos/1/'] = async (u, h) => { await sleep(500); return bytes(h); };
    const p = await Promise.all([1, 2, 3, 4].map(() => L.film(d, E.ticket, 0, { Range: 'bytes=0-1' })));
    ok(p.filter(x => x.status === 206).length === 2 && p.filter(x => x.err === 'share_busy').length === 2, '同时几条的上限');
    const G = await L.join(d, 'gary'), G2 = await L.join(d, 'gary', 'dev-gary-0002'), p2 = await Promise.all([G, G2, G, G2].map(x => L.film(d, x.ticket, 0, { Range: 'bytes=0-1' })));
    ok(p2.filter(x => x.status === 206).length === 3 && p2.filter(x => x.err === 'share_busy').length === 1, '一个账户的几台设备合在一起也有上限 ' + p2.map(x => x.err || x.status));
  },

  async '再当一回攻击者'() {
    const s = emby('https://attack.example.com'), who = 'mallory';
    await M.consent(who);
    await M.call('PUT', '/v1/servers/ab12cd34', who, record(s));
    const inside = await Promise.all(['loan', 'dump', 'withdraw', 'admin', 'list', 'secrets', '../servers', 'ab12cd34/x', '%61b12cd34'].map(x => M.call('POST', '/v1/servers/' + x, who, {})));
    const rooms = await Promise.all(['film-meter', 'film-dump', 'share-end', 'share-put', 'admin-info', 'film/0/../../share-end', 'film/-1', 'film/0/subs/../0', 'film/0x0'].map(x => M.call('GET', '/v1/rooms/000003/' + x, who)));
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
      const t = Date.now(), r = await M.call('POST', '/v1/rooms', who, { media: media(1), share: share(s) });
      ok(['share_unreachable', 'share_mismatch'].includes(r.err) && Date.now() - t < 5000, '对方服务器回得' + name + '：' + r.err);
    }
    s.over = {};
    // 密文挪给别的账户、别的一台、别的用途，改一个字节、改版本号：都解不开
    const x = await import('data:text/javascript;base64,' + Buffer.from(source + '\nexport { seal, unseal };').toString('base64')), env = { VAULT_KEY: KEY };
    const blob = await x.seal(env, 'a', 'server|a|1', { v: 1 }), flip = i => { const b = blob.slice(); b[i] ^= 1; return b; };
    const open = await Promise.all([['a', 'server|a|1', blob], ['b', 'server|a|1', blob], ['a', 'server|a|2', blob], ['a', 'news|a|1', blob], ['a', 'server|a|1', flip(0)], ['a', 'server|a|1', flip(5)], ['a', 'server|a|1', flip(20)], ['a', 'server|a|1', blob.slice(0, 9)]].map(v => x.unseal(env, ...v)));
    ok(open[0]?.v === 1 && open.slice(1).every(v => v === null), '密文挪了地方、改过：都解不开');
    // 冒充发起人
    const c = (await M.call('POST', '/v1/rooms', who, { media: media(1), share: share(s) })).data.code;
    const fake = await M.mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${c}/ws?x=1&key=${M.keys.get(c)}`, { headers: { Upgrade: 'websocket', Authorization: 'Bearer u-guest9', 'X-Watch-User': encodeURIComponent(JSON.stringify({ id: 'acc_mallory', name: 'x' })) } });
    const G = []; fake.webSocket.addEventListener('message', e => G.push(JSON.parse(e.data))); fake.webSocket.accept();
    fake.webSocket.send('{"t":"hello"}');
    ok((await until(() => G.find(m => m.t === 'welcome'))).you.uid === 'acc_guest9', '自己带 X-Watch-User 冒充发起人：不认');
    fake.webSocket.send('{"t":"end"}'); fake.webSocket.send('{"t":"bye"}');
    await sleep(200);
    ok(!s.dead.size, '客人说结束、离开：收不走发起人的');
    ok((await M.call('GET', `/v1/rooms/${c}/film/0?ticket=${G.find(m => m.t === 'welcome').share.ticket}`)).status === 401, '票写在地址里：不认');
  },

  async '到期、空了：收回'() {
    const c = client(start(quick(base, { MAX_AGE: 2500, JOIN_WINDOW: 1000, FILM_CHECK: 400, NOBODY_MAX: 700 }))), s = emby('https://expire.example.com');
    await c.consent('exa');
    const code = (await c.call('POST', '/v1/rooms', 'exa', { media: media(1), share: share(s) })).data.code, A = await c.join(code, 'exa');
    // 到期的时候正转着一条
    s.over['/Videos/2/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 1000)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const going = c.film(code, A.ticket, 1).then(r => r.raw.length, () => -1);
    // 建好了却一个人都没来过
    const lone = emby('https://lonely.example.com'), left = (await c.call('POST', '/v1/rooms', 'exa', { media: media(1), share: share(lone) })).data.code;
    ok(await until(() => lone.dead.size, 2500) && !(await c.dump('WATCH', 'room:' + left)).length && !s.dead.size, '借着影片、一个人都没进来过的房间：过一会儿清掉、登出；有人来过的不动');
    ok(await until(() => s.dead.size, 6000) && (await c.film(code, A.ticket)).status === 401 && !(await c.dump('WATCH', 'room:' + code)).length, '到期：收回、登出、删光');
    ok(await going < 200_000, '到期时正转着的那条：掐断');
    await sleep(900);
    ok(!(await c.dump('WATCH', 'room:' + code)).length && !Object.keys(Object.fromEntries(await c.dump('VAULT', 'vault:acc_exa')).loans).length, '掐断以后也不再写进来；名额都还了');
    await c.mf.dispose();
  },

  async '谁进得来：房间码、链接、@ 邀请'() {
    const s = emby('https://doors.example.com'), secret = /hugo|外婆家/;
    await M.consent('hugo');
    const made = await M.call('POST', '/v1/rooms', 'hugo', { media: media(1, { title: '外婆家的录像' }), share: share(s) }), code = made.data.code, key = M.keys.get(code), bare = { key: null };
    ok(new RegExp(`^https://watch\\.cuven\\.us/w/${code}\\?key=[A-Za-z0-9_-]{22}$`).test(made.data.url) && !JSON.stringify(made.data.room).includes(key), '建房：链接带着钥匙，房间信息里没有');
    const page = async (q, lang = 'zh') => { const r = await M.call('GET', `/w/${code}${q}`, null, null, { 'Accept-Language': lang }); return { r, html: String(r.raw) }; };
    const less = [await page(''), await page('?key=' + 'A'.repeat(22)), await page('?key=x')], full = await page('?key=' + key), en = await page('', 'en');
    ok(less.every(p => p.html.includes('有人邀请你一起看') && !secret.test(p.html)) && en.html.includes('You’re invited to watch together') && !secret.test(en.html), '落地页：没有钥匙、钥匙不对，不说是谁、看什么');
    ok(full.html.includes('hugo 邀请你一起看') && full.html.includes('外婆家的录像') && full.html.includes(`cuven://watch/${code}?key=${key}`) && full.r.h.get('referrer-policy') === 'no-referrer', '落地页：完整的链接照常，打开 App 时把钥匙带过去，不带给别的网站');
    const info = (who, q = '') => M.call('GET', `/v1/rooms/${code}${q}`, who);
    let r = await info('zoe', '?x=1');
    ok(r.status === 403 && r.err === 'link_required' && !secret.test(String(r.raw)), '房间信息：只知道房间码的看不到');
    r = await info('zoe');
    ok(r.status === 200 && r.data.room.media.title === '请先更新 Cuven' && r.data.room.host.name && !secret.test(String(r.raw)) && !r.data.members.length, '老版本的 App 来问：叫 TA 更新，也看不到');
    ok((await info('zoe', `?x=1&key=${key}`)).data.room.media.title === '外婆家的录像' && (await info('hugo', '?x=1')).status === 200, '带着钥匙的、发起人：照常');
    const H = await M.join(code, 'hugo'), quiet = H.all.length;
    const z = await M.join(code, 'zoe', undefined, true, bare), z2 = await M.join(code, 'zoe', undefined, true, { key: 'B'.repeat(22) });
    ok([z, z2].every(c => !c.welcome && c.all.length === 1 && JSON.parse(c.all[0]).code === 'link_required') && await until(() => z.closed && z2.closed) && H.all.length === quiet, '只知道房间码的：进不来，房间里的人也看不见 TA 来过');
    const g = await M.join(code, 'gil');
    ok(g.ticket && g.welcome.link === made.data.url && H.welcome.link === made.data.url, '带着完整链接：进得来，手里也有完整的链接能转给别人');
    ok((await M.join(code, 'gil', 'dev-gil-0002', true, bare)).ticket, '来过的账户：换一台设备，光凭房间码也行');
    await M.call('POST', `/v1/rooms/${code}/invite`, 'hugo', { to: 'ivan' });
    ok((await M.join(code, 'ivan', undefined, true, bare)).ticket, '@ 邀请的：不用链接');
    // 放片库影片的房间有码就能进；半路放起借来的
    const p = (await M.call('POST', '/v1/rooms', 'hugo', { media: { path: '/a', title: 'a' } })).data.code;
    const a = await M.join(p, 'hugo'), b = await M.join(p, 'gil'), c = await M.join(p, 'zoe', undefined, true, bare);
    ok(a.welcome && b.welcome.link && c.welcome && !('link' in c.welcome), '放片库影片的房间：有码就能进，只是拿不到完整的链接');
    await M.call('POST', `/v1/rooms/${p}/invite`, 'zoe', { to: 'yan' });
    await M.call('PUT', `/v1/rooms/${p}/share`, 'hugo', { share: share(s) });
    ok((await c.next('error'))?.code === 'link_required' && await until(() => c.closed) && !c.all.some(x => x.includes('ticket')) && (await b.next('share'))?.share.ticket && (await a.next('member'))?.ev !== 'away', '半路放起借来的：只知道房间码的请出去，别的人照常');
    ok(!(await M.join(p, 'yan', undefined, true, bare)).welcome, '自己都是猜着码进来的，TA 邀请的人不算');
    await M.call('DELETE', `/v1/rooms/${p}/share`, 'hugo');
    ok(!(await M.join(p, 'zoe', undefined, true, bare)).welcome && (await M.join(p, 'zoe')).welcome, '收回以后也一样：要完整的链接');
  },

  async '猜房间码：数着'() {
    const c = client(start(base, { knocks: 6 })), s = emby('https://knock.example.com');
    await c.consent('kim');
    const code = (await c.call('POST', '/v1/rooms', 'kim', { media: media(1), share: share(s) })).data.code, key = c.keys.get(code);
    const from = ip => ({ 'CF-Connecting-IP': ip }), six = '200,200,200,200,200,200,429,429', miss = [], hit = [], v6 = [], ask = [], mine = [];
    for (let i = 0; i < 8; i++) {
      miss.push((await c.call('GET', '/w/90000' + i, null, null, from('203.0.113.7'))).status);
      hit.push((await c.call('GET', '/w/' + code, null, null, from('203.0.113.8'))).status);
      v6.push((await c.call('GET', '/w/90000' + i, null, null, from(`2001:db8:1:2:${i}::${i}`))).status);
      ask.push((await c.call('GET', '/v1/rooms/90000' + i, 'sly', null, from('198.51.100.' + i))).status);
      mine.push((await c.call('GET', '/v1/rooms/' + code, 'kim')).status);
    }
    ok(miss.join() === six && hit.join() === six, '落地页：有没有这个房间都一样数，超了 429 ' + miss + ' ' + hit);
    ok((await c.call('GET', `/w/${code}?key=${key}`, null, null, from('203.0.113.8'))).status === 200 && String((await c.call('GET', '/w/900001', null, null, from('203.0.113.7'))).raw).includes('请稍后再试'), '带着完整链接的不数；超了的那一页说稍后再试');
    ok(v6.join() === six && (await c.call('GET', '/w/900001', null, null, from('2001:db8:1:3::1'))).status === 200, 'IPv6：同一户（前 64 位）算一个');
    ok(ask.join() === six.replaceAll('200', '404'), '登录了的按账户数，换网络也一样 ' + ask);
    const more = await Promise.all([c.join(code, 'sly', undefined, true, { key: null }), c.call('POST', `/v1/rooms/${code}/invite`, 'sly', { to: 'kim' }), c.call('DELETE', `/v1/rooms/${code}/share`, 'sly'), c.call('PUT', `/v1/rooms/${code}/share`, 'sly', { share: share(s) })]);
    ok(more.every(r => r.status === 429 && r.err === 'rate_limited'), '进房间、邀请、借出去、收回：一样数');
    ok(mine.every(x => x === 200) && (await c.join(code, 'sly')).welcome, '自己的房间、带着完整链接的：不数');
    await c.mf.dispose();
  },

  async '关掉：没收回来的接着收'() {
    const s = emby('https://owed.example.com'), t = emby('https://owed2.example.com'), who = 'olga';
    await F.consent(who);
    const code = (await F.call('POST', '/v1/rooms', who, { media: media(1), share: share(s) })).data.code, G = await F.join(code, 'gail');
    await F.trouble(code, 'share-end', 2);
    const w = (await F.call('DELETE', '/v1/servers', who)).data, rest = Object.fromEntries(await F.dump('VAULT', 'vault:acc_olga'));
    ok(w.ok && Object.keys(rest).join() === 'owed,quota,withdrawn' && Object.values(rest.owed.loans)[0].code === code && !s.dead.size, '房间一时叫不到：别的都删了，只记着哪个房间还没收回来');
    ok(await until(() => s.dead.size) && (await F.film(code, G.ticket)).status === 401 && (await G.next('share'))?.share === null, '隔一会儿再叫：收回来了、登出');
    ok(await until(async () => (await F.dump('VAULT', 'vault:acc_olga')).length === 2), '收回来了：记着的也删掉');
    await M.consent(who);
    const c2 = (await M.call('POST', '/v1/rooms', who, { media: media(1), share: share(t) })).data.code;
    await M.trouble(c2, 'share-end', 1);
    const w1 = (await M.call('DELETE', '/v1/servers', who)).data.withdrawn, still = !t.dead.size, w2 = (await M.call('DELETE', '/v1/servers', who)).data.withdrawn;
    ok(still && w1 === w2 && await until(() => t.dead.size) && (await M.dump('VAULT', 'vault:acc_olga')).length === 2, '再按一次关：马上再收，时刻不变');
  },

  async '刚写上是哪个房间就关掉'() {
    const c = client(start(quick(base, { BIND_PAUSE: 500, SMALL_TIMEOUT: 1500 }))), who = 'bea';
    const [s, t, v] = ['bind1', 'bind2', 'bind3'].map(n => emby(`https://${n}.example.com`));
    const asked = o => until(() => wire.some(x => x.host === new URL(o.origin).host && x.path.includes('/Users/')));
    await c.consent(who);
    let going = c.call('POST', '/v1/rooms', who, { media: media(1), share: share(s) });
    await asked(s); await sleep(200);
    const off = (await c.call('DELETE', '/v1/servers', who)).data.withdrawn;
    ok((await going).err === 'consent_required' && await until(() => s.dead.size) && (await c.dump('VAULT', 'vault:acc_bea')).length === 2, '建房：不借，令牌登出');
    await c.consent(who, Date.now(), off);
    const code = (await c.call('POST', '/v1/rooms', who, { media: media(1), share: share(t) })).data.code, B = await c.join(code, 'gus');
    going = c.call('PUT', `/v1/rooms/${code}/share`, who, { share: share(v) });
    await asked(v); await sleep(200);
    await c.call('DELETE', '/v1/servers', who);
    ok((await going).err === 'consent_required' && await until(() => t.dead.size && v.dead.size) && (await c.film(code, B.ticket)).status === 401 && !(await c.dump('WATCH', 'room:' + code)).some(x => ['share', 'lent'].includes(x[0])), '换一份：新的不借，旧的收回，两个令牌都登出');
    await c.mf.dispose();
  },

  async '转发：别的网站、文字、字幕'() {
    const c = client(start(quick(base, { FILM_SITES: 3, SUBS_MAX: 50_000, SMALL_TIMEOUT: 1500 }))), s = emby('https://relay.example.com');
    await c.consent('rex');
    const code = (await c.call('POST', '/v1/rooms', 'rex', { media: media(1), share: share(s) })).data.code, G = await c.join(code, 'rex');
    const get = async (f, tail = '', head = { Range: 'bytes=0-199' }) => { s.over[tail ? '/Subtitles/' : '/Videos/1/stream'] = f; return await c.film(code, G.ticket, 0, tail ? {} : head, tail).catch(() => ({ status: 'cut' })); };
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
    const code = (await M.call('POST', '/v1/rooms', 'sue', { media: media(1), share: share(s) })).data.code, own = [];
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

  async '转着的：一直问不到房间'() {
    const s = emby('https://stale.example.com');
    await F.consent('stan');
    const code = (await F.call('POST', '/v1/rooms', 'stan', { media: media(1), share: share(s) })).data.code, G = await F.join(code, 'stan');
    s.over['/Videos/1/'] = () => new Response(new ReadableStream({ async pull(k) { await sleep(60); try { k.enqueue(film.subarray(0, 1000)); } catch {} } }), { headers: { 'Content-Length': '200000' } });
    const usage = async () => (await F.dump('WATCH', 'room:' + code)).find(x => x[0] === 'usage')?.[1];
    let going = F.film(code, G.ticket).then(r => r.raw.length, () => -1);
    ok(await until(async () => { const f = Object.values((await usage())?.flows || {}); return f.length === 1 && f[0].uid === 'acc_stan' && (await usage()).bytes > 1000; }), '正在转的几条写在存储里：房间睡着再醒，上限照样算数');
    await F.trouble(code, 'film-meter', 1000);
    const t0 = Date.now();
    ok(await going < 200_000 && Date.now() - t0 < 4000, '一直报不成用量：不知道是不是收回了，掐断');
    await F.trouble(code, 'film-meter', 1);
    going = F.film(code, G.ticket).then(r => r.raw.length, () => -1);
    ok(await Promise.race([going, sleep(1500).then(() => 'still')]) === 'still', '只有一次报不成：不掐');
    G.send({ t: 'end' });
    ok(await going < 200_000, '（结束了：掐断）');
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
    ok((await Promise.all(over.map(([i, v]) => M.call('POST', '/v1/rooms', who, { media: media(1), share: share(s, i, v) })))).every(x => x.err === 'share_invalid'), '借出去的写成数组：不收');
  },

  async '后台替注销的账户清掉；合计灌不满；移除没有的'() {
    const s = emby('https://closed.example.com'), who = 'otto', key = { 'X-Watch-Admin-Key': ADMIN };
    await M.consent(who); await M.call('PUT', '/v1/servers/ab12cd34', who, record(s));
    await M.call('POST', '/v1/rooms', who, { media: media(1), share: share(s) });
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
    const names = m => (m.migrations?.new_sqlite_classes || []).join(), a = run(null, []), b = run('v1', ['VAULT_KEY']), c = run('v2', ['WATCH_ADMIN_KEY']), d = run('v3', ['VAULT_KEY']);
    ok(names(a) === 'WatchRoom,WatchInbox,ServerVault,ServerIndex' && names(b) === 'WatchInbox,ServerVault,ServerIndex' && names(c) === 'ServerVault,ServerIndex' && c.migrations.old_tag === 'v2' && !d.migrations, '迁移：从没有、v1、v2 到 v3');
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

/** 真的服务器：借出 → 转一段 → 字幕 → 收回 → 令牌真的作废；监控也走一遍 */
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
  const sh = { consent: 1, server: { kind, base: url, serverId: info.Id, userId: user, token: t }, items: [{ path: 'ext:ab12cd34/' + it.Id, item: it.Id, source: src.Id, file, name: 'a.mkv', container: src.Container, size: src.Size, subs: sub ? [{ index: sub.Index, ext: sub.Codec === 'ass' ? 'ass' : 'srt', lang: 'zh', name: '' }] : [] }] };
  const made = await c.call('POST', '/v1/rooms', 'real', { media: { path: 'ext:ab12cd34/' + it.Id, title: 'x' }, share: sh });
  ok(made.status === 200, `${kind}：借出 ${made.err || ''}`);
  const A = await c.join(made.data.code, 'real'), G = await c.join(made.data.code, 'guest');
  const r = await c.film(made.data.code, G.ticket, 0, { Range: 'bytes=1000-66535' });
  const want = Buffer.from(await (await fetch(url + file, { headers: { ...auth('iPhone', phone.AccessToken), Range: 'bytes=1000-66535' } })).arrayBuffer());
  ok(r.status === 206 && r.raw.equals(want) && r.raw.length === 65536, `${kind}：转发的一段和直接取的一样`);
  if (sub) { const x = await c.film(made.data.code, G.ticket, 0, {}, '/subs/0'); ok(x.status === 200 && x.raw.length > 10, `${kind}：字幕`); }
  ok((await ask('/Users/' + user, t)).status === 200, `${kind}：（收回以前令牌有效）`);
  await c.call('DELETE', `/v1/rooms/${made.data.code}/share`, 'real');
  ok(await until(async () => (await ask('/Users/' + user, t)).status === 401) && (await ask('/Users/' + user, phone.AccessToken)).status === 200, `${kind}：收回以后令牌真的作废，用户自己的那个还在`);
  await fetch(url + '/Sessions/Logout', { method: 'POST', headers: auth('iPhone', phone.AccessToken) });
  A.ws.close(); await c.mf.dispose();
}
for (const k of ['EMBY', 'JELLYFIN']) if (process.env[k + '_URL']) parts['真的 ' + k] = () => real(k.toLowerCase(), process.env[k + '_URL'], process.env[k + '_ACCOUNTS']);

// 各段用各自的账户、各自的假服务器：一起跑
await Promise.all(Object.entries(parts).filter(([k]) => !process.env.ONLY || k.includes(process.env.ONLY)).map(async ([name, f]) => {
  try { await f(); console.log('■', name); } catch (e) { fail++; console.log('  ✗', name, e.stack); }
}));
ok(!logs.join('').match(/example\.(com|net|org)|hunter2|tok-/), '日志里没有地址、口令、令牌');
console.log(`\n云端：${pass} 通过，${fail} 失败`);
await Promise.all([M, F, L].map(c => c.mf.dispose()));
process.exit(fail ? 1 : 0);
