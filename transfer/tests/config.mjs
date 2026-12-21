// [912] 传输设置从控制台编辑：/api/link/config（看 / 改 / 清掉）、KV 覆盖变量、密码加密、/api/link/stats
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const seen = [];
globalThis.fetch = async (url, init) => {
  const u = new URL(url);
  seen.push({ host: u.host, path: u.pathname.slice(1), auth: init.headers.Authorization });
  const okj = (o) => new Response(JSON.stringify(o), { status: 200 });
  const good = init.headers.Authorization === 'Basic ' + btoa('admin:pw') || init.headers.Authorization === 'Basic ' + btoa('ops:new-pass');
  if (!good) return new Response('no', { status: 401 });
  if (u.pathname === '/core/version') return okj({ version: 'v1.76' });
  if (u.pathname === '/core/stats') return okj({ bytes: 5, speed: 2, transferring: [] });
  if (u.pathname === '/job/list') return okj({ jobids: [3, 4] });
  if (u.pathname === '/operations/list') return okj({ list: [] });
  return new Response('{"error":"unknown"}', { status: 404 });
};
class KV { constructor() { this.m = new Map(); } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
const call = async (env, p, b, key = 'k') => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': key }, body: JSON.stringify(b || {}) }), env);
  return [r.status, await r.json()];
};

// 没绑 KV：只能看，不能改
const bare = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0' };
let [s, j] = await call(bare, 'config');
ok(s === 200 && j.config.store === false && j.config.host === 'vps2.cuven.us' && j.config.pass === true && j.config.src.host === 'default' && j.config.src.pass === 'env', '没绑 KV：看得到（默认 / 变量），密码只说设了', j);
[s, j] = await call(bare, 'config', { set: { host: 'vps3.example.com' } });
ok(s === 409 && /没绑 KV/.test(j.error), '没绑 KV：改不了（409）', j);
[s, j] = await call(bare, 'config', {}, 'bad');
ok(s === 401, '口令不对：401');

// 绑了 KV：改
const kv = new KV();
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', CFG: kv };
[s, j] = await call(env, 'config', { set: { host: '10.0.0.1' } });
ok(s === 400 && /公网 IP/.test(j.error), '内网地址：拒绝', j);
[s, j] = await call(env, 'config', { set: { port: '1234', webdav: 'web/dav', tv: 'a/b' } });
ok(s === 400 && /端口/.test(j.error) && /远端/.test(j.error) && /剧集区/.test(j.error), '端口不在白名单、远端名字带斜杠、剧集区带斜杠：一起说清楚', j);
ok(!(await kv.get('tf:cfg')), '校验不过：什么都没存');
seen.length = 0;
[s, j] = await call(env, 'config', { set: { host: 'vps3.example.com', port: 8880, user: 'ops', pass: 'new-pass', dropbox: 'dbx:', auto: '/auto2/', tv: 'shows' } });
ok(s === 200 && j.saved === 1 && j.ping.ok === 1 && j.ping.version === 'v1.76', '改了马上用新设置连一次 rclone', j);
ok(seen.some(x => x.host === 'vps3.example.com:8880' && x.auth === 'Basic ' + btoa('ops:new-pass')), '连的是新地址、新端口、新账号密码', seen);
ok(j.config.host === 'vps3.example.com' && j.config.port === 8880 && j.config.user === 'ops' && j.config.pass === true && j.config.dropbox === 'dbx:' && j.config.auto === 'auto2' && j.config.tv === 'shows', '回包是新设置（落点去掉首尾斜杠）', j.config);
ok(j.config.src.host === 'console' && j.config.src.pass === 'console' && j.config.src.webdav === 'default', '每一项写着从哪来', j.config.src);
ok(!JSON.stringify(j).includes('new-pass') && !(await kv.get('tf:cfg')).includes('new-pass'), '回包和 KV 里都没有明文密码');
// 新设置真的被用上：复制走新的 remote 和落点
seen.length = 0;
[s, j] = await call(env, 'ping');
ok(s === 200 && seen[0].host === 'vps3.example.com:8880', 'ping 也走新地址');
// 只改一项：别的不动，密码留空 = 不改
[s, j] = await call(env, 'config', { set: { alt: 'alt.example.com', pass: '' } });
ok(s === 200 && j.config.alt === 'alt.example.com' && j.config.host === 'vps3.example.com' && j.config.src.pass === 'console' && j.ping.ok === 1, '只改备用入口：别的不动，密码留空不改', j.config);
// 统计
[s, j] = await call(env, 'stats');
ok(s === 200 && j.stats.speed === 2 && j.jobs.jobids.join() === '3,4', 'stats：rclone 的统计和作业列表', j);
// 换了 LINK_KEY：存的密码解不开，回到 VPS_PASS
const env2 = { LINK_KEY: 'k2', VPS_PASS: 'pw', CFG: kv };
[s, j] = await call(env2, 'config', {}, 'k2');
ok(s === 200 && j.config.src.pass === 'env' && j.config.src.host === 'console', '换了 LINK_KEY：密码回到 VPS_PASS，别的照旧', j.config.src);
// 清掉
[s, j] = await call(env, 'config', { reset: true });
ok(s === 200 && j.config.host === 'vps2.cuven.us' && j.config.src.host === 'default' && j.config.src.pass === 'env' && !(await kv.get('tf:cfg')), '清掉：回到变量和默认值', j.config);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 传输设置 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
