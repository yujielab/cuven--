// [934] 让片库读传输这个 Dropbox 的 /auto（/api/link/dbxlib）。rclone、Dropbox、片库都是模拟的。
// 要紧的是不漏：登录只从 rclone 到片库，口令只在那一次的请求头里；回包、日志、KV、错误记录里都不能有
import { pathToFileURL, fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import path from 'node:path';
const load = async q => (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href + '?' + q)).default;
let worker = await load('a');
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const out = [], said = [];                                // 所有回包、KV、日志（said：这个接口自己的回包）：最后查一遍有没有漏出去的
const log = console.log; for (const k of ['log', 'warn', 'error', 'info', 'debug']) console[k] = (...a) => out.push(a.map(String).join(' '));

const KEY = 'Lib-key-0123456789-abcdef', CID = 'appkey123456789', CSEC = 'appsec987654321';
const RT = n => 'RT' + n + '-refresh-token-that-is-long-enough', AT = n => 'AT' + n + '-access-token-that-is-long-enough';
const SECRETS = [KEY, CID, CSEC, 'RTuser', 'RTteam', 'ATuser', 'ATteam', 'boss@', 'me@example', 'example.com', 'dbmid:BOSS', 'dbid:', 'SECRET-IN-INPUT'];
const tok = (n, o) => JSON.stringify(Object.assign({ access_token: AT(n), token_type: 'bearer', refresh_token: RT(n), expiry: '2099-01-01T00:00:00Z' }, o));
const idOf = a => 'dbx-' + createHash('sha1').update('acct|' + a).digest('hex').slice(0, 10);      // 片库的算法，这里独立写一遍
const USER = () => ({ type: 'dropbox', client_id: CID, client_secret: CSEC, token: tok('user') });
const TEAM = () => ({ type: 'dropbox', client_id: CID, client_secret: CSEC, token: tok('team'), impersonate: 'boss@example.com' });

let RC, H, calls, sent;                                   // H：这一次哪里坏；sent：片库收到的
const okj = (o, s = 200) => new Response(JSON.stringify(o), { status: s });
const rcBad = (m, s = 500) => okj({ error: m, input: { token: 'SECRET-IN-INPUT' } }, s);
const reset = o => { RC = Object.assign({ dropbox: USER(), webdav: { type: 'webdav' }, pikpak: { type: 'pikpak' } }, o); H = {}; calls = []; sent = []; };
globalThis.fetch = async (url, init = {}) => {
  const u = new URL(url), h = new Headers(init.headers), body = typeof init.body === 'string' ? init.body : '';
  if (u.hostname === 'api.dropbox.com') {
    calls.push(['oauth']);
    if (H.oauthDown) return new Response('<html>' + H.oauthDown + '</html>', { status: H.oauthDown });
    if (H.oauth) return okj({ error: 'invalid_grant', error_description: H.oauth }, 400);
    return okj({ access_token: AT(new URLSearchParams(body).get('refresh_token') === RT('team') ? 'team' : 'user'), expires_in: 14400 });
  }
  if (u.hostname === 'api.dropboxapi.com') {
    const p = u.pathname.slice(3), a = h.get('authorization') || '', sel = h.get('dropbox-api-select-user') || '', team = a === 'Bearer ' + AT('team');
    calls.push(['dbx', p, sel]);
    if (H.dbx) return okj({ error_summary: H.dbx }, 500);
    if (H.hang) return new Promise((_, no) => init.signal && init.signal.addEventListener('abort', () => no(new DOMException('timed out', 'TimeoutError'))));
    if (H.dbxDown) return new Response('<!DOCTYPE html><html>oops</html>', { status: 503 });
    if (H.scope) return okj({ error_summary: 'missing_scope/.', error: { '.tag': 'missing_scope', required_scope: H.scope } }, 401);
    if (!team && a !== 'Bearer ' + AT('user')) return okj({ error_summary: 'invalid_access_token/' }, 401);
    if (team && !sel && !/^team\//.test(p)) return new Response('Error in call to API function "' + p + '": This API function operates on a single Dropbox account, but the OAuth 2 access token you provided is for an entire Dropbox Business team.', { status: 400 });
    const pf = { team_member_id: 'dbmid:BOSS', email: 'boss@example.com' };
    if (p === 'team/token/get_authenticated_admin') return okj({ admin_profile: pf });
    if (p === 'team/members/get_info_v2') return okj({ members_info: [{ '.tag': 'member_info', profile: pf }] });
    if (p === 'users/get_current_account') return okj({ account_id: team ? 'dbid:BOSS' : 'dbid:ME', email: team ? 'boss@example.com' : 'me@example.com', name: { display_name: 'Boss' } });
    return okj({});
  }
  if (u.port !== '8080') {                                 // 不是 VPS、不是 Dropbox：只该是片库那一个地址
    sent.push({ url: String(url), method: init.method, redirect: init.redirect, auth: h.get('authorization'), body: body ? JSON.parse(body) : null });
    if (H.lib) return H.lib(JSON.parse(body));
    const b = JSON.parse(body), id = idOf(b.member ? 'dbid:BOSS' : 'dbid:ME');
    return okj({ added: id, account: { id, name: 'Boss', email: 'boss@example.com', type: 'business', team: !!b.member }, active: 'env', broken: '',
                 env: { email: 'me@example.com' }, list: [{ id, email: 'boss@example.com', appKey: b.appKey }], auto: { id, folder: '/auto', label: b.label, broken: false } });
  }
  const p = u.pathname.slice(1), b = JSON.parse(body || '{}'); calls.push([p, b]);
  if (H.down) throw new TypeError('connect ECONNREFUSED ' + u.host);
  switch (p) {
    case 'core/version': return okj({ version: 'v1.72.0' });
    case 'config/listremotes': return okj({ remotes: Object.keys(RC) });
    case 'config/get': return H.get ? rcBad(H.get) : okj(RC[b.name] || {});
    case 'config/update': if (H.update) return rcBad(H.update); Object.assign(RC[b.name], b.parameters); return okj({});
  }
  return okj({});
};
const mkEnv = o => { const kv = new Map(); return Object.assign({ kv, LINK_KEY: 'k', VPS_PASS: 'pw', VPS_MEM_MB: '4096',
  CFG: { get: async k => kv.get(k) ?? null, put: async (k, v) => void kv.set(k, String(v)), delete: async k => void kv.delete(k) } }, o); };
let env = mkEnv();
const call = async (p, b, key = 'k') => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': key }, body: JSON.stringify(b || {}) }), env, { waitUntil: x => void Promise.resolve(x).catch(() => {}) });
  const t = await r.text(); out.push(t.replace(/"(me|bo)\*{3}@example\.com"/g, '""')); return [r.status, JSON.parse(t)];       // dbxtest 本来就回打码的邮箱
};
const dbxlib = async b => { const x = await call('dbxlib', Object.assign({ key: KEY, by: 'automation' }, b)); said.push(JSON.stringify(x[1])); return x; };
const fresh = async (o, e) => { reset(o); if (env) out.push(JSON.stringify([...env.kv])); env = mkEnv(e); worker = await load(Math.random()); };
const keys = o => Object.keys(o).sort().join();
let s, j;

// ── 个人号：登录从 rclone 到片库，回包里只有编号 ──
await fresh();
[s, j] = await dbxlib();
ok(s === 200 && j.ok === 1 && j.team === 0 && j.id === idOf('dbid:ME') && keys(j) === 'id,ok,team', '个人号：接上了，只回编号', j);
ok(sent.length === 1 && sent[0].url === 'https://stream.cuven.online/api/admin/lib/accounts' && sent[0].method === 'POST' && sent[0].redirect === 'manual' && sent[0].auth === 'Bearer ' + KEY, '只问片库那一个地址，口令在请求头里', sent[0]);
ok(sent[0].body.appKey === CID && sent[0].body.appSecret === CSEC && sent[0].body.refreshToken === RT('user') && sent[0].body.auto === true && sent[0].body.by === 'automation'
   && /传输/.test(sent[0].body.label) && keys(sent[0].body) === 'appKey,appSecret,auto,by,label,refreshToken', '交的是 rclone 里的 App Key、Secret 和令牌里的 refresh_token；没有 member、没有口令', sent[0].body);
[s, j] = await call('dbxtest', {});
ok(j.dropboxes.length === 1 && j.dropboxes[0].acct === idOf('dbid:ME'), 'dbxtest 回的 acct 和片库的编号是同一个', j.dropboxes[0]);

// ── 团队令牌：那位成员一起交；还没补 impersonate 的先补上 ──
await fresh({ dropbox: TEAM() });
[s, j] = await dbxlib();
ok(s === 200 && j.ok === 1 && j.team === 1 && j.id === idOf('dbid:BOSS') && sent[0].body.member === 'boss@example.com' && sent[0].body.refreshToken === RT('team'), '团队令牌：成员一起交，编号是那位成员的', [j, sent[0]]);
[s, j] = await call('dbxtest', {});
ok(j.dropboxes[0].acct === idOf('dbid:BOSS') && j.dropboxes[0].team === 1, 'dbxtest 的 acct 也是那位成员的', j.dropboxes[0]);
await fresh({ dropbox: Object.assign(TEAM(), { impersonate: '' }) });
[s, j] = await dbxlib();
ok(j.ok === 1 && j.team === 1 && sent[0].body.member === 'boss@example.com' && RC.dropbox.impersonate === 'boss@example.com', '以前建的、还没补成员身份：先补上再交', [j, sent[0]]);
await fresh({ dropbox: Object.assign(TEAM(), { impersonate: '' }) }); H.update = 'could not save impersonate=boss@example.com token ' + RT('team');
[s, j] = await dbxlib();
ok(j.ok === 0 && j.error && !sent.length, '补不上：说原因，不交', j);

// ── 只认第一个 Dropbox 目标；请求里给的地址不认 ──
await fresh({ dropbox3: TEAM() }, { RC_DROPBOX_MORE: 'dropbox3:' });
[s, j] = await dbxlib({ dst: 'dropbox3:', url: 'https://evil.example', base: 'https://evil.example', host: 'evil.example', stream: 'https://evil.example', member: 'x@evil.example', label: 'evil' });
ok(j.ok === 1 && j.id === idOf('dbid:ME') && sent.length === 1 && new URL(sent[0].url).hostname === 'stream.cuven.online' && !JSON.stringify(sent[0]).includes('evil'), '只交第一个目标；地址写死，请求里的不认', sent[0]);

// ── 令牌过期了：先续一个来认账号，交的还是 refresh_token ──
await fresh({ dropbox: Object.assign(USER(), { token: tok('user', { access_token: 'old', expiry: '2020-01-01T00:00:00Z' }) }) });
[s, j] = await dbxlib();
ok(j.ok === 1 && calls.some(c => c[0] === 'oauth') && sent[0].body.refreshToken === RT('user'), '访问令牌过期：续一个再认账号', j);
await fresh({ dropbox: Object.assign(USER(), { token: tok('user', { expiry: '2020-01-01T00:00:00Z' }) }) }); H.oauth = 'refresh token ' + RT('user') + ' is invalid for ' + CID;
[s, j] = await dbxlib();
ok(j.ok === 0 && /重新授权/.test(j.error) && !sent.length, '授权被收回：叫人重新授权，不交', j);
// 看着没过期、Dropbox 却不认（授权被收回了，或者 VPS 的钟不准）：当场续一个再问，续不上的说去哪儿重新授权
for (const [n, f, who] of [['user', USER, 'dbid:ME'], ['team', TEAM, 'dbid:BOSS']]) {
  const stale = { dropbox: Object.assign(f(), { token: tok(n, { access_token: 'stale-access-token-that-is-long' }) }) };
  await fresh(stale);
  [s, j] = await dbxlib();
  ok(j.ok === 1 && j.id === idOf(who) && calls.filter(c => c[0] === 'oauth').length === 1 && sent[0].body.refreshToken === RT(n), n + '：令牌没过期可是不认了：续一个再接', j);
  await fresh(stale); H.oauth = 'refresh token is invalid or revoked';
  [s, j] = await dbxlib();
  ok(j.ok === 0 && /到传输面板「配置」.*重新授权/.test(j.error) && !/invalid_access_token/.test(j.error) && !sent.length, n + '：授权收回了：说去哪儿重新授权', j);
  [s, j] = await call('dbxtest', {});
  ok(/到传输面板「配置」.*重新授权/.test(j.dropboxes[0].error), n + '：「测试 Dropbox」也这么说', j.dropboxes[0]);
}
await fresh(); H.scope = 'account_info.read';
[s, j] = await dbxlib();
ok(j.ok === 0 && /account_info\.read/.test(j.error) && /重新授权/.test(j.error) && !/团队/.test(j.error) && !sent.length && !calls.some(c => c[0] === 'oauth'), '个人号的 App 少了权限：说是哪个、去哪儿勾', j);
// Dropbox 自己出错、限流：过一会儿就好，别叫人去重新授权
for (const st of [500, 503, 429]) {
  await fresh({ dropbox: Object.assign(USER(), { token: tok('user', { expiry: '2020-01-01T00:00:00Z' }) }) }); H.oauthDown = st;
  [s, j] = await dbxlib();
  ok(j.ok === 0 && j.error.includes('HTTP ' + st) && /过几分钟/.test(j.error) && !/重新授权|</.test(j.error) && !sent.length, 'Dropbox 续令牌时回 ' + st + '：只说过几分钟再试', j);
}
await fresh(); H.dbxDown = 1;
[s, j] = await dbxlib();
ok(j.ok === 0 && /HTTP 503/.test(j.error) && !/重新授权|</.test(j.error) && !sent.length, 'Dropbox 回了一页网页：只说状态码', j);

// ── 交不了的：说清楚缺什么、去哪儿点 ──
for (const [n, cf] of [['没有 refresh_token', { token: tok('user', { refresh_token: undefined }) }], ['没有 App Secret', { client_secret: '' }], ['没有 App Key', { client_id: '' }], ['令牌读不懂', { token: '{oops' }]]) {
  await fresh({ dropbox: Object.assign(USER(), cf) });
  [s, j] = await dbxlib();
  ok(s === 200 && j.ok === 0 && /传输面板「配置」/.test(j.error) && /重新授权/.test(j.error) && !sent.length && keys(j) === 'error,ok', n + '：说去哪儿重新授权，不交', j);
}
await fresh({ dropbox: undefined });
[s, j] = await dbxlib();
ok(j.ok === 0 && /没有 dropbox: 这个远端/.test(j.error) && !sent.length, 'VPS 上没有这个远端', j);
await fresh({ dropbox: { type: 'webdav' } });
[s, j] = await dbxlib();
ok(j.ok === 0 && /不是 Dropbox/.test(j.error) && !sent.length, '不是 Dropbox', j);
await fresh({}, { AUTO_DIR: 'auto2' });
[s, j] = await dbxlib();
ok(j.ok === 0 && /auto2/.test(j.error) && !sent.length, '传输写进的不是 /auto：接了也看不到，不接', j);
await fresh(); env.kv.set('tf:dbxswap', JSON.stringify({ id: 'x', remote: 'dropbox', step: 'swap', t: Date.now(), lease: Date.now() + 60000 }));
[s, j] = await dbxlib();
ok(j.ok === 0 && /换授权/.test(j.error) && !sent.length, '正在重新授权：换完再来，别把旧的交出去', j);

// ── 口令不像样：什么都不碰 ──
for (const key of [undefined, '', 'short', 'has space 0123456789', KEY + '\r\nX-Evil: 1', '中文口令中文口令', { a: 1 }, 'x'.repeat(600)]) {
  await fresh();
  [s, j] = await call('dbxlib', { key, by: 'x' });
  ok(s === 400 && j.ok === 0 && /口令/.test(j.error) && !sent.length && !calls.length, '口令不像样：400，rclone 和片库都不碰', [s, j]);
}
await fresh();
[s, j] = await call('dbxlib', { key: KEY }, 'bad');
ok(s === 401 && !sent.length && !calls.length, '传输自己的口令不对：401', j);

// ── 片库不收：把原因带回来，原话里的登录、令牌、邮箱打掉 ──
const tell = `登录不上：App Key ${CID} / Secret ${CSEC} / ${RT('user')} / ${KEY} / me@example.com / boss@example.com 不对`;
const lib = async (f, o) => { await fresh(o); H.lib = f; return dbxlib(); };
[s, j] = await lib(() => okj({ error: tell }, 400));
ok(s === 200 && j.ok === 0 && /登录不上/.test(j.error) && /\*\*\*/.test(j.error) && !SECRETS.some(x => j.error.includes(x)), '片库说登录不上：原因带回来，打码', j);
[s, j] = await lib(() => okj({ error: tell }, 400), { dropbox: TEAM() });
ok(j.ok === 0 && !SECRETS.some(x => j.error.includes(x)), '团队的也打码', j);
[s, j] = await lib(() => okj({ error: 'unauthorized' }, 401));
ok(j.ok === 0 && /口令/.test(j.error), '片库不认口令', j);
[s, j] = await lib(() => new Response('Not found', { status: 404 }));
ok(j.ok === 0 && /OS_ADMIN_TOKEN/.test(j.error), '片库的后台接口没开', j);
[s, j] = await lib(() => okj({ error: 'App Key、App Secret、授权码都要填' }, 400));
ok(j.ok === 0 && /v25\.36/.test(j.error), '片库还是旧版：说升级', j);
[s, j] = await lib(b => okj({ added: idOf('dbid:ME'), list: [] }));
ok(j.ok === 0 && /v25\.36/.test(j.error), '收下了，可是没有 auto 这一项：也是旧版', j);
[s, j] = await lib(() => new Response('<html>' + KEY + '</html>', { status: 502 }));
ok(j.ok === 0 && /502/.test(j.error), '片库出错（网页）：只说状态码', j);
[s, j] = await lib(() => new Response('<html>' + KEY + '</html>', { status: 200 }));
ok(j.ok === 0 && j.error, '片库回的看不懂：不当成接上了', j);
[s, j] = await lib(() => new Response(null, { status: 302, headers: { location: 'https://evil.example/?k=' + KEY } }));
ok(j.ok === 0 && /302/.test(j.error) && sent.length === 1, '片库让跳走：不跟', [j, sent.length]);
[s, j] = await lib(b => okj({ added: 'dbx-0000000000', auto: { id: 'dbx-0000000000', folder: '/auto', broken: false } }));
ok(j.ok === 0 && /不是同一个/.test(j.error), '片库认出来的是另一个账号：不当成接上了', j);
[s, j] = await lib(b => okj({ added: idOf('dbid:ME'), auto: { id: 'dbx-1111111111', folder: '/auto', broken: false } }));
ok(j.ok === 0, '片库还在读别的号的 /auto：不当成接上了', j);
[s, j] = await lib(b => okj({ added: idOf('dbid:ME'), auto: { id: idOf('dbid:ME'), folder: '/auto', broken: true } }));
ok(j.ok === 0, '片库说这个号读不了：不当成接上了', j);
[s, j] = await lib(b => okj({ added: idOf('dbid:ME'), auto: null }));
ok(j.ok === 1 && j.id === idOf('dbid:ME'), '本来就是片库自己的号（auto 是空的）：算接上了', j);
[s, j] = await lib(() => { throw new TypeError('fetch failed: Bearer ' + KEY + ' ' + RT('user')); });
ok(s === 200 && j.ok === 0 && /连不上片库/.test(j.error), '片库连不上：程序的报错不往外说', j);
[s, j] = await lib(() => { throw new DOMException('timed out ' + KEY, 'TimeoutError'); });
ok(j.ok === 0 && /可能已经接上/.test(j.error), '等片库超时：可能已经成了，照实说', j);

// ── rclone、Dropbox 出错：一样不漏 ──
await fresh(); H.down = 1;
[s, j] = await dbxlib();
ok(s === 200 && j.ok === 0 && /连不上 VPS/.test(j.error) && !/ECONN/.test(j.error) && !sent.length, 'rclone 连不上：说清楚，不带地址', j);
env.kv.delete('tf:err');                                  // 「连不上 VPS（原话）」这条错误记录是老规矩（linkRc 记的，原话里可能有 VPS 地址），不归这里管
await fresh(); H.get = 'i/o timeout token=' + RT('user') + ' secret=' + CSEC + ' me@example.com';
[s, j] = await dbxlib();
ok(j.ok === 0 && /HTTP 500/.test(j.error) && !sent.length, 'rclone 读设置出错：不带原话（那一份里有登录）', j);
H = {}; [s, j] = await call('ping');
ok(!(j.errors || []).some(e => e.path === 'config/get') && !env.kv.has('tf:err'), '也不进错误记录', j.errors);
await fresh(); H.dbx = 'internal_error for me@example.com ' + AT('user');
[s, j] = await dbxlib();
ok(j.ok === 0 && /internal_error/.test(j.error) && !sent.length, 'Dropbox 出错：原话打码', j);

// ── 现在送达哪个号（ping 带 acct: 1）：登录没变只读一次设置，换了号马上看得出 ──
await fresh();
[s, j] = await call('ping'); ok(!('dbxAcct' in j) && !calls.some(x => x[0] === 'config/get'), '没要就不看', j);
[s, j] = await call('ping', { acct: 1 });
ok(s === 200 && j.ok === 1 && j.dbxAcct === idOf('dbid:ME') && calls.some(x => x[1] === 'users/get_current_account'), '带 acct：回现在送达的号的编号，和 dbxlib、dbxtest 的一样', j);
calls = []; [s, j] = await call('ping', { acct: 1 });
ok(j.dbxAcct === idOf('dbid:ME') && calls.filter(x => x[0] === 'config/get').length === 1 && !calls.some(x => x[0] === 'dbx' || x[0] === 'oauth'), '登录没变：只读一次设置，不再问 Dropbox', calls);
RC.dropbox = TEAM(); [s, j] = await call('ping', { acct: 1 });
ok(j.dbxAcct === idOf('dbid:BOSS'), '换了号：下一次就看得出来', j);
RC.dropbox = USER(); H.dbxDown = 1; [s, j] = await call('ping', { acct: 1 });
ok(s === 200 && j.ok === 1 && !('dbxAcct' in j), 'Dropbox 没答：照常回，不乱说是哪个号', j);
H = {}; calls = []; [s, j] = await call('ping', { acct: 1 });
ok(!('dbxAcct' in j) && !calls.some(x => x[0] === 'dbx'), '没问成的半小时里不再问', calls);
/* [936] Dropbox 不回话：ping 最多等 4 秒，照样说 VPS 好好的 */
await fresh(); H.hang = 1; const t936 = Date.now(); [s, j] = await call('ping', { acct: 1 });
ok(s === 200 && j.ok === 1 && !('dbxAcct' in j) && Date.now() - t936 < 6000, 'Dropbox 不回话：ping 4 秒就回，不带账号', [Date.now() - t936, j]);
H = {}; H.down = 1; [s, j] = await call('ping', { acct: 1 });
ok(s !== 200 && j.ok === 0 && !('dbxAcct' in j), 'VPS 连不上：照旧说连不上', [s, j]);
env.kv.delete('tf:err');

// ── 谁能用、怎么认 ──
await fresh();
[s, j] = await call('ping'); ok(j.caps.includes('dbxlib') && j.core.includes('936'), 'ping 的 caps 有 dbxlib', [j.caps, j.core]);
await dbxlib(); [s, j] = await call('ping', {});
ok(!(j.errors || []).some(e => /dbxlib/.test(e.path)), '接上了不留错误记录', j.errors);
const src = (await import('node:fs')).readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js'), 'utf8');
ok(!/dbxlib/.test(src.match(/const PANEL_OPS = .*/)[0]), '面板（浏览器）用不了这个接口');

out.push(JSON.stringify([...env.kv]));
const leak = out.filter(x => SECRETS.some(k => x.includes(k)));
ok(out.length > 60 && !leak.length, '口令、登录、令牌、邮箱：回包、KV、日志里都没有', leak.slice(0, 3));
ok(said.length > 30 && !said.some(x => /cuven\.(us|online)|Bearer|evil/.test(x)), '回包里也没有地址', said.filter(x => /cuven\.|Bearer|evil/.test(x)));
log(fail ? `✗ 接到片库 ${pass} 项通过，${fail} 项失败` : `✓ 接到片库 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
