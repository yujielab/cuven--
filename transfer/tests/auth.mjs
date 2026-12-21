// [913] 面板登录：通行证（过期、签名不对、重放）、会话 cookie、/api/rc 没登录被拒、密码只在服务器端、/api/link/* 照旧、ping 的健康信息
import { pathToFileURL, fileURLToPath } from 'node:url';
import { createHmac, randomBytes } from 'node:crypto';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const seen = [];
let goodAuth = 'Basic ' + btoa('admin:pw');
let down = 0;
globalThis.fetch = async (url, init) => {
  const u = new URL(url);
  seen.push({ host: u.hostname, port: u.port, path: u.pathname.slice(1), auth: init.headers.Authorization });
  if (down > 0) { down--; throw new TypeError('Network connection lost'); }
  if (init.headers.Authorization !== goodAuth) return new Response('no', { status: 401 });
  if (u.pathname === '/core/version') return new Response(JSON.stringify({ version: 'v1.71' }), { status: 200 });
  return new Response('{"error":"nope"}', { status: 404 });
};
class KV { constructor() { this.m = new Map(); this.throwNext = 0; }
  async get(k) { if (this.throwNext > 0) { this.throwNext--; throw new Error('kv hiccup'); } return this.m.has(k) ? this.m.get(k) : null; }
  async put(k, v) { this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }

// 控制台那边的签法（README 里写的格式），这里用 node:crypto 独立实现一遍
const b64u = b => Buffer.from(b).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const pass_ = (key, o) => { const h = b64u(JSON.stringify(o)); return h + '.' + b64u(createHmac('sha256', key).update(h).digest()); };
const fresh = (key = 'k', extra = {}) => pass_(key, { exp: Date.now() + 5 * 60 * 1000, sub: 'owner', n: randomBytes(12).toString('hex'), ...extra });
const get = (p, env, headers = {}) => worker.fetch(new Request('https://transfer.cuven.us' + p, { headers, redirect: 'manual' }), env);
const rc = (env, body, headers = {}) => worker.fetch(new Request('https://transfer.cuven.us/api/rc', { method: 'POST',
  headers: { 'content-type': 'application/json', ...headers }, body: JSON.stringify(body) }), env);
const cookieOf = r => ((r.headers.get('set-cookie') || '').match(/tf_s=([^;]*)/) || [])[1];

const kv = new KV();
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', CFG: kv };

// 没登录：面板、/api/rc、/api/dropbox/token 都不给
let r = await get('/', env);
let t = await r.text();
ok(r.status === 401 && /请从账户控制台打开/.test(t) && !/const FIX/.test(t), '没登录：面板是「请从账户控制台打开」', r.status);
seen.length = 0;
r = await rc(env, { target: { host: 'vps2.cuven.us', port: 8080 }, path: 'core/version' });
ok(r.status === 401 && (await r.json()).login === 1 && seen.length === 0, '没登录：/api/rc 拒绝，一次 VPS 都不连');
r = await worker.fetch(new Request('https://transfer.cuven.us/api/dropbox/token', { method: 'POST', body: '{}' }), env);
ok(r.status === 401, '没登录：/api/dropbox/token 拒绝');
ok((await get('/version', env)).status === 200 && (await get('/icon-192.png', env)).status === 200, '/version、图标照旧不用登录');

// 通行证
const tok = fresh();
r = await get('/auth?t=' + tok, env);
const ck = cookieOf(r), sc = r.headers.get('set-cookie') || '';
ok(r.status === 302 && r.headers.get('location') === '/' && ck, '通行证对：302 回 /，发会话 cookie', [r.status, sc]);
ok(/HttpOnly/.test(sc) && /Secure/.test(sc) && /SameSite=Strict/.test(sc) && /Max-Age=43200/.test(sc) && /Path=\//.test(sc), 'cookie：HttpOnly、Secure、SameSite=Strict、12 小时', sc);
r = await get('/auth?t=' + tok, env);
ok(r.status === 403 && r.headers.get('x-cuven-auth') === 'used' && /已经用过/.test(await r.text()), '同一张通行证再用一次：拒绝（重放）');
r = await get('/auth?t=' + pass_('k', { exp: Date.now() - 1000, n: 'abcdefgh1' }), env);
ok(r.status === 403 && r.headers.get('x-cuven-auth') === 'expired' && /已过期/.test(await r.text()), '过期的通行证：拒绝');
r = await get('/auth?t=' + fresh('wrong-key'), env);
ok(r.status === 403 && r.headers.get('x-cuven-auth') === 'sig', '签名不对：拒绝');
const [h0, s0] = fresh().split('.');
const forged = b64u(JSON.stringify({ exp: Date.now() + 60000, n: 'zzzzzzzzzz', sub: 'x' })) + '.' + s0;
r = await get('/auth?t=' + forged, env);
ok(r.status === 403 && r.headers.get('x-cuven-auth') === 'sig', '换了前半段、签名照搬：拒绝');
r = await get('/auth?t=' + pass_('k', { exp: Date.now() + 3600 * 1000, n: 'abcdefgh2' }), env);
ok(r.status === 403 && r.headers.get('x-cuven-auth') === 'format', '有效期超过 5 分钟：拒绝');
r = await get('/auth?t=' + pass_('k', { exp: Date.now() + 60000, n: 'x' }), env);
ok(r.status === 403, '随机数太短：拒绝');
r = await get('/auth', env);
ok(r.status === 403 && !cookieOf(r), '没带通行证：拒绝');
// 没绑 KV：只靠过期，同一张在 5 分钟内能用两次
const bare = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0' };
const tb = fresh();
ok((await get('/auth?t=' + tb, bare)).status === 302 && (await get('/auth?t=' + tb, bare)).status === 302, '没绑 KV：只靠 5 分钟过期');
ok((await get('/auth?t=' + fresh(), {})).status === 503, '没配 LINK_KEY：登录关着');

// 登录以后
const C = { cookie: 'other=1; tf_s=' + ck };
r = await get('/', env, C);
t = await r.text();
ok(r.status === 200 && /const FIX = \{ port: '8080' \}/.test(t), '登录了：面板打开', r.status);
ok(!/--rc-pass=[A-Za-z0-9]/.test(t) && !/FIX\s*=\s*\{[^}]*pass/.test(t) && !/pass: FIX/.test(t) && /RC_PASS/.test(t), '页面里没有 rclone 密码（部署命令在 VPS 上现场输入）');
ok((await get('/', env, { cookie: 'tf_s=' + tok })).status === 401, '通行证拿来当 cookie：不认');
ok((await get('/', env, { cookie: 'tf_s=' + ck.slice(0, -2) + 'AA' })).status === 401, 'cookie 改过：不认');
ok((await get('/', { ...env, LINK_KEY: 'k2' }, C)).status === 401, '换了 LINK_KEY：会话作废');
const realNow = Date.now;
Date.now = () => realNow() + 13 * 3600 * 1000;
ok((await get('/', env, C)).status === 401, '12 小时以后：会话过期');
Date.now = realNow;

// /api/rc：账号密码从服务器拿，浏览器给的不认
seen.length = 0;
r = await rc(env, { target: { host: 'vps2.cuven.us', port: 8080, user: 'evil', pass: 'guess' }, path: 'core/version' }, C);
ok(r.status === 200 && (await r.json()).version === 'v1.71', '登录了：/api/rc 能用');
ok(seen.length === 1 && seen[0].auth === goodAuth && seen[0].host === 'vps2.cuven.us', '用的是服务器端的密码（VPS_PASS），浏览器带的不认', seen);
// [916] dropbox2 锁着：面板不能新建同名的、删除它（一次 VPS 都不连）；别的名字照常
seen.length = 0;
r = await rc(env, { target: {}, path: 'config/create', payload: { name: 'dropbox2', type: 'dropbox', parameters: {} } }, C);
ok(r.status === 400 && /锁定/.test((await r.json()).error) && seen.length === 0, '面板新建 dropbox2：拒绝，不连 VPS');
r = await rc(env, { target: {}, path: 'config/delete', payload: { name: 'Dropbox2:' } }, C);
ok(r.status === 400 && /锁定/.test((await r.json()).error) && seen.length === 0, '面板删除 dropbox2：拒绝');
r = await rc(env, { target: {}, path: 'config/delete', payload: { name: 'dropbox3' } }, C);
ok(seen.length === 1 && seen[0].path === 'config/delete', '别的名字照常');
const page = await (await get('/', env, C)).text();
ok(/const LOCKED = \['dropbox2'\]/.test(page) && /class="rlock"/.test(page) && /nextDbx/.test(page), '面板：锁住的那一行是锁、名字不填自动取名');
seen.length = 0;
r = await rc(env, { target: { port: 8080 }, path: 'core/version' }, C);
ok(r.status === 200 && seen[0].host === 'vps2.cuven.us', '不填地址：连设置里的那台');
seen.length = 0;
r = await rc(env, { target: { host: 'attacker.example.com', port: 8080 }, path: 'core/version' }, C);
ok(r.status === 400 && seen.length === 0 && /只能连传输设置里的那台/.test((await r.json()).error), '别的地址：拒绝，密码不会带去别的机器');
r = await rc(env, { target: {}, path: 'core/version' }, { ...C, origin: 'https://evil.cuven.us' });
ok(r.status === 403, '别的网站发的（Origin 不对）：拒绝');
r = await rc(env, { target: {}, path: 'core/version' }, { ...C, origin: 'https://transfer.cuven.us' });
ok(r.status === 200, '本站发的（Origin 对）：照常');
r = await rc({ LINK_KEY: 'k' }, { target: {}, path: 'core/version' }, C);
ok(r.status === 500 && /还没设 rclone 密码/.test((await r.json()).error), '没设密码：说清楚去哪里填');

// /logout
r = await get('/logout', env, C);
ok(r.status === 200 && /Max-Age=0/.test(r.headers.get('set-cookie') || '') && /已退出/.test(await r.text()), '/logout：清掉 cookie');

// /api/link/* 不受影响：不要 cookie，只认 x-cuven-link
const link = (p, b, e = env, key = 'k') => worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': key }, body: JSON.stringify(b || {}) }), e);
r = await link('ping');
let j = await r.json();
ok(r.status === 200 && j.ok === 1 && j.version === 'v1.71' && /929/.test(j.core) && j.build === '929 / (S)', '/api/link/ping 照旧（不要 cookie）', j);
ok(typeof j.ms === 'number' && j.retried === 0 && j.via === 'vps2.cuven.us' && Array.isArray(j.errors) && j.pass === true && j.login === 1, 'ping 带健康信息：延迟、重试、入口、最近的错误', j);
ok((await link('ping', {}, env, 'bad')).status === 401, '/api/link/* 口令不对照旧 401');
// 连不上一次：重试接上；一直连不上：ping 回 ok: 0、最近的错误里有它
down = 1;
j = await (await link('ping')).json();
ok(j.ok === 1 && j.retried === 1, '抖一下：自动重试接上', j);
down = 99;
r = await link('ping');
j = await r.json();
down = 0;
ok(r.status === 502 && j.ok === 0 && j.errors.length >= 1 && j.errors[0].path === 'core/version' && /929/.test(j.core), '连不上：ping 回 ok: 0 和最近的错误', j);
ok(/tf:err/.test([...kv.m.keys()].join()), '最近的错误存进 KV（别的 isolate 也看得到）');

// 控制台刚改了密码、这个 isolate 还拿着旧的：401 自己重读设置再试一次
let s1 = await link('config', { set: { pass: 'old' } });
const rawOld = kv.m.get('tf:cfg');
await link('config', { set: { pass: 'new' } });
const rawNew = kv.m.get('tf:cfg');
kv.m.set('tf:cfg', rawOld);
goodAuth = 'Basic ' + btoa('admin:old');
await link('ping');                                   // 缓存里是 old
kv.m.set('tf:cfg', rawNew);                           // 别处改成了 new
goodAuth = 'Basic ' + btoa('admin:new');
j = await (await link('ping')).json();
ok(j.ok === 1, 'link：密码刚改过，401 后重读设置接上', j);
kv.m.set('tf:cfg', rawOld); goodAuth = 'Basic ' + btoa('admin:old');
await link('ping');
kv.m.set('tf:cfg', rawNew); goodAuth = 'Basic ' + btoa('admin:new');
r = await rc(env, { target: {}, path: 'core/version' }, { cookie: 'tf_s=' + ck });
ok(r.status === 200, '面板：密码刚改过，401 后重读设置接上', r.status);

// KV 偶发读失败：再读一次，不会把控制台设的东西当没有
const kv2 = new KV();
kv2.m.set('tf:cfg', JSON.stringify({ host: 'vps9.example.com' }));
kv2.throwNext = 1;
j = await (await link('config', {}, { LINK_KEY: 'k9', VPS_PASS: 'pw', CFG: kv2 }, 'k9')).json();
ok(j.config && j.config.host === 'vps9.example.com' && j.config.src.host === 'console', 'KV 读一次失败：再读一次接上', j);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 面板登录 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
