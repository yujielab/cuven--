// [925] 换 PikPak 账号（pikpak-auth / pikpak-auth-status）整条路、VPS 自查（health）、重启、面板入口（/api/panel）。
// 模拟的 rclone 照 1.71 源码来：config/create 先把同名的整段删掉再写、没有 token 才登录、noObscure 时密码原样写、
// 登录失败时同名的那段已经只剩账号密码。登录走 _async，结果在 job/status 里
import { pathToFileURL, fileURLToPath } from 'node:url';
import { createHmac } from 'node:crypto';
import path from 'node:path';
const href = pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href;
const worker = (await import(href)).default, worker2 = (await import(href + '?isolate=2')).default;
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const jwt = sub => 'h.' + Buffer.from(JSON.stringify({ sub })).toString('base64url') + '.s';
const tok = u => JSON.stringify({ access_token: jwt('ID-' + u), refresh_token: 'RT-' + u });
const PW = { 'old@example.com': 'oldpw', 'new@example.com': 'S3cret!pw', 'other@example.com': 'p3' };
const userOf = c => { try { return JSON.parse(Buffer.from(JSON.parse(c.token).access_token.split('.')[1], 'base64url')).sub.slice(3); } catch { return ''; } };

let ROOT, LAG, WD, CONF, JOBS, calls, FILES, ERR, LOGIN, PROBE, IDS, STUCK, BREAK, ELAPSED, DISK, LOG, MEMS, SLOW, loginAt, nextId;
const reset = () => {
  CONF = { pikpak: { type: 'pikpak', user: 'old@example.com', pass: 'OBS(oldpw)', token: tok('old@example.com'), root_folder_id: 'OLDROOT', device_id: 'DEVOLD', use_trash: 'false' }, webdav: { type: 'webdav', url: 'https://dav.example.com', user: 'wd-old', pass: 'OBS(wo)' }, dropbox: { type: 'dropbox' } };
  JOBS = {}; calls = []; ERR = {}; LOGIN = ''; PROBE = { bytes: 5000 }; IDS = true; STUCK = new Set(); BREAK = ''; ELAPSED = 3000; SLOW = 0; loginAt = 0; nextId = 100;
  FILES = { 'old@example.com': ['Old.Show'], 'new@example.com': ['New.Show', 'b.srt'], 'other@example.com': null };
  ROOT = {}; LAG = false; WD = { 'wd-old': ['Old.Show'], 'wd-new': ['New.Show', 'b.srt'] }; DISK = { total: 25e9, used: 5e9, free: 20e9 }; LOG = 1e6; MEMS = { Sys: 2e8, HeapReleased: 5e7 };
};
const okj = (o, h) => new Response(JSON.stringify(o), { status: 200, headers: h });
const rcErr = (m, st = 500) => new Response(JSON.stringify({ error: m }), { status: st });
const login = (name) => { const c = CONF[name], u = c.user; if (LOGIN) return 'failed to retrieve token using username/password: ' + LOGIN + ' ' + u; if (c.pass !== 'OBS(' + PW[u] + ')') return 'failed to retrieve token using username/password: invalid_account_or_password (4022) ' + u; c.token = tok(u); c.device_id = 'DEV-' + u; return ''; };
globalThis.fetch = async (url, init) => {
  const p = new URL(url).pathname.slice(1), b = JSON.parse(init.body || '{}'); calls.push([p, b]);
  if (ERR[p]) return ERR[p] === 'down' ? new Response('<html>524</html>', { status: 524 }) : rcErr(ERR[p]);
  const fs = String(b.fs || ''), name = fs.split(':')[0], c = CONF[name], id = nextId++, H = { 'x-rclone-jobid': String(id) };
  const list = () => /webdav/.test(name) ? WD[(c || {}).user] : FILES[userOf(c || {})];
  if (/^operations\//.test(p) && /^[\w-]+:/.test(fs) && !c) return rcErr('didn\'t find section in config file ("' + name + '")');
  switch (p) {
    case 'core/version': return okj({ version: 'v1.72.0' });
    case 'config/listremotes': return okj({ remotes: Object.keys(CONF) });
    case 'config/get': return okj(Object.assign({}, CONF[b.name]));
    case 'config/delete': delete CONF[b.name]; return okj({});
    case 'config/create': {
      const o = CONF[b.name] = { type: b.type };
      for (const [k, v] of Object.entries(b.parameters)) o[k] = k === 'pass' && !b.opt.noObscure ? 'OBS(' + v + ')' : v;
      if (b.name === 'pikpak' && BREAK === 'write') { BREAK = ''; delete o.token; return rcErr('disk full'); }
      if (b.type !== 'pikpak') return okj({});
      if (o.token) return okj({ State: 'authorize_ok' });
      if (!b._async) { const e = login(b.name); return e ? rcErr(e) : okj({}); }
      JOBS[id] = { group: 'job/' + id, login: b.name, at: Date.now() }; return okj({ jobid: id });
    }
    case 'fscache/clear': return okj({});
    case 'job/list': return okj(Object.assign({ jobids: Object.keys(JOBS).map(Number) }, IDS ? { runningIds: Object.keys(JOBS).filter(k => !JOBS[k].finished).map(Number).concat(id) } : {}), H);
    case 'job/status': {
      const j = JOBS[b.jobid]; if (!j) return rcErr('job not found');
      if (j.login && !j.finished && Date.now() - j.at >= SLOW) { j.finished = true; j.error = login(j.login); j.success = !j.error; }
      return okj({ id: b.jobid, group: j.group, finished: !!j.finished, success: !!j.success, error: j.error || '' });
    }
    case 'job/stop': if (JOBS[b.jobid] && !STUCK.has(b.jobid)) JOBS[b.jobid].finished = true; return okj({});
    case 'job/stopgroup': for (const k in JOBS) if (JOBS[k].group === b.group && !STUCK.has(+k)) JOBS[k].finished = true; return okj({});
    case 'core/group-list': return okj({ groups: Object.values(JOBS).map(j => j.group) });
    case 'core/stats': return okj({ bytes: b.group ? PROBE.bytes : 0, elapsedTime: ELAPSED, transferring: b.group ? [] : Object.values(JOBS).filter(j => !j.finished && j.file).map(j => ({ name: j.file, group: j.group, percentage: 40, speedAvg: 1e6, size: 100, bytes: 40 })) }, H);
    case 'operations/copyfile': JOBS[id] = { group: b._group, finished: true, success: !PROBE.error, error: PROBE.error }; return okj({ jobid: id });
    case 'operations/stat': {
      if (/^cuven-check-/.test(b.remote)) { const o = /webdav/.test(name) ? LAG ? '' : { 'wd-old': 'old@example.com', 'wd-new': 'new@example.com' }[c.user] : userOf(c); return okj({ item: (ROOT[o] || new Set()).has(b.remote) ? { IsDir: true } : null }); }
      if (name === 'pikpak' && BREAK === 'read' && c.user === 'new@example.com') return rcErr('failed: unauthenticated');
      return okj({ item: list() ? { ID: 'AUTO-' + (userOf(c) || name).split('@')[0] } : null });
    }
    case 'operations/list': { if (fs === '/root') return okj({ list: LOG == null ? [] : [{ Name: 'panel.log', Size: LOG }] }); const l = list(); return l ? okj({ list: l.map((n, i) => ({ Path: n, Name: n, Size: 100 - i })) }) : rcErr('directory not found', 404); }
    case 'operations/rmdir': (ROOT[userOf(c)] || new Set()).delete(b.remote); return okj({});
    case 'operations/mkdir': if (/^cuven-check-/.test(b.remote)) { (ROOT[userOf(c)] = ROOT[userOf(c)] || new Set()).add(b.remote); return okj({}); } FILES[userOf(c)] = []; return okj({});
    case 'operations/about': return fs === '/' ? okj(DISK) : okj({ total: 1e13, used: 1, free: 1e13 - 1 });
    case 'core/memstats': return okj(MEMS);
    case 'core/quit': ELAPSED = 2; return okj({});
    case 'sync/copy': return okj({ jobid: id });
  }
  return okj({});
};
class KV { constructor() { this.m = new Map(); } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
const real = Date.now; let skew = 0; Date.now = () => real() + skew;
let env; const next = (o) => { reset(); env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', LINK_PROBE_WAIT_MS: '10', PK_SWAP_HOLD_MS: '0', CFG: new KV(), ...o }; skew += 40000; };
const call = async (p, b, w = worker) => { const r = await w.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b || {}) }), env); return [r.status, await r.json()]; };
const NEW = { user: 'new@example.com', pass: 'S3cret!pw' };
const did = p => calls.filter(x => x[0] === p).length;
const at = (p, f) => calls.findIndex(x => x[0] === p && (!f || f(x[1])));
const noLeak = j => { const t = JSON.stringify(j); return !/S3cret|oldpw|OBS\(|RT-|new@example|old@example|"h\./.test(t); };
let s, j;

/* ── 顺利换 ── */
next();
[s, j] = await call('pikpak-auth', { user: 'new@example.com' });
ok(s === 400, '没给密码：400', j);
JOBS[5] = { group: 'tjb/41', file: 'a.mkv' }; JOBS[6] = { group: 'tjc/X/1', file: 'b.mkv' };
[s, j] = await call('pikpak-auth', NEW);
ok(s === 200 && j.ok === 1 && j.state === 'done' && j.remote === 'pikpak:' && j.autoId === 'AUTO-new', '换好了（旧调用方看的 ok / remote / autoId 都在）', j);
ok(CONF.pikpak.user === 'new@example.com' && CONF.pikpak.pass === 'OBS(S3cret!pw)' && userOf(CONF.pikpak) === 'new@example.com', 'rclone 里是新账号，密码没被多混淆一遍', CONF.pikpak);
ok(!CONF.pikpak.root_folder_id && CONF.pikpak.device_id === 'DEV-new@example.com' && CONF.pikpak.use_trash === 'false', '旧的 root_folder_id、设备号清掉，不属于账号的选项留着', CONF.pikpak);
ok(Object.keys(CONF).join() === 'pikpak,webdav,dropbox' || !Object.keys(CONF).some(k => /^cuven-/.test(k)), '两个临时远端都删了', Object.keys(CONF));
ok(j.account.user === 'ne***@example.com' && j.account.match === 1 && /^[\w-]{16}$/.test(j.account.uid) && j.clean === 1, '对得上是不是这个账号（打码的用户名 + 账号散列）', j.account);
ok(j.probe.ok === 1 && j.probe.bytes === 5000, '真的下了一点', j.probe);
ok(JOBS[5].finished && JOBS[6].finished, '旧账号的作业都停了');
const iStop = at('job/stop'), iSwap = at('config/create', b => b.name === 'pikpak'), iLogin = at('config/create', b => b.name === 'cuven-pikpak-next');
ok(iLogin < iStop && iStop < iSwap && did('config/create') === 3, '先登上、再停、最后才换；只登录一次', { iLogin, iStop, iSwap });
ok(calls[iSwap][1].parameters.token && calls[iSwap][1].opt.noObscure === true, '换过去用的是登录好的令牌', Object.keys(calls[iSwap][1].parameters));
ok(did('fscache/clear') === 1, '清掉 rclone 缓存的旧远端');
ok(!/example\.com|S3cret|RT-/.test([...env.CFG.m.values()].join().replace(/ne\*\*\*@example\.com/g, '')), 'KV 里没有账号密码令牌', [...env.CFG.m.values()]);
const flat = JSON.stringify(j).replace(/ne\*\*\*@example\.com/, '');
ok(noLeak(flat), '回包里没有密码、令牌、完整账号', flat);
const uid1 = j.account.uid;
[s, j] = await call('pikpak-auth-status', {}, worker2);
ok(s === 200 && j.state === 'done' && j.account.uid === uid1, '换完再查：还说得出结果（换一个 isolate 也行）', j);
[s, j] = await call('copy', { item: 'X', kind: 'dir' });
ok(s === 200, '换完：传输照开', [s, j]);

/* [928] 换完再挡一会儿：请求添加一分钟才看一次，换得快的话一次 switching 都碰不上 */
next({ PK_SWAP_HOLD_MS: undefined }); await call('pikpak-auth', NEW); [s, j] = await call('copy', { item: 'X', kind: 'dir' });
ok(s === 503 && j.code === 'switching', '刚换完：接着挡', [s, j]); skew += 181000; [s, j] = await call('copy', { item: 'X', kind: 'dir' }); ok(s === 200, '3 分钟以后放开', [s, j]);

/* ── 登不上：旧账号原样 ── */
for (const [why, o, code, st] of [['密码错', { user: 'new@example.com', pass: 'wrong' }, 'auth', 422], ['要验证码', NEW, 'pk_verify', 422], ['太频繁', NEW, 'pk_busy', 422], ['网络', NEW, 'other', 502]]) {
  next(); const before = JSON.stringify(CONF.pikpak);
  LOGIN = { 要验证码: 'captcha_invalid (4002)', 太频繁: 'too_many_requests', 网络: 'dial tcp: i/o timeout' }[why] || '';
  JOBS[5] = { group: 'tjb/41', file: 'a.mkv' };
  [s, j] = await call('pikpak-auth', o);
  ok(s === st && j.ok === 0 && j.state === 'failed' && j.code === code && j.kept === 1 && noLeak(j), why + '：说清楚是 ' + code, [s, j]);
  ok(JSON.stringify(CONF.pikpak) === before && !JOBS[5].finished && !CONF['cuven-pikpak-next'], why + '：旧账号、正在传的都没动');
}
[s, j] = await call('ping');
ok(j.errors.some(e => e.path === 'config/create' && e.error === 'PikPak 远端重建失败') && noLeak(j.errors), '最近的错误里只记「重建失败」', j.errors);

/* ── 新账号流量也用完了 / 下载要验证 ── */
next(); PROBE = { bytes: 0, error: 'monthly_download_size_exceeded: Downstream Traffic 4.1 T has exceeded the limit 4 T' };
[s, j] = await call('pikpak-auth', NEW);
ok(s === 422 && j.code === 'pk_traffic' && j.limit === 4 * 1024 ** 4 && CONF.pikpak.user === 'old@example.com', '新账号流量也用完：不换', [s, j]);
[s, j] = await call('pikpak-auth', { ...NEW, force: 1 });
ok(s === 200 && j.ok === 1 && j.probe.code === 'pk_traffic' && CONF.pikpak.user === 'new@example.com', 'force：照换，回包写着', [s, j]);
next(); PROBE = { bytes: 0, error: 'captcha_invalid' };
[s, j] = await call('pikpak-auth', NEW);
ok(s === 422 && j.code === 'pk_verify' && CONF.pikpak.user === 'old@example.com', '下载要人机验证：不换', [s, j]);
/* 换之前旧账号在「等流量重置」：换好了就放开 */
next(); await env.CFG.put('tf:wait', JSON.stringify({ pikpak: { at: Date.now(), used: 1, limit: 1 } }));
await call('pikpak-auth', NEW);
ok(!JSON.parse(await env.CFG.get('tf:wait')).pikpak, '换好了：不再等旧账号的流量');

/* ── 停不下来：409，再问接着等 ── */
for (const ids of [true, false]) {
  next({ PK_SWAP_WAIT_MS: '300' }); IDS = ids; JOBS[5] = { group: 'tjb/41', file: 'ram2/S/stuck.mkv' }; STUCK.add(5);
  [s, j] = await call('pikpak-auth', NEW);
  for (let i = 0; i < 6 && s === 202; i++) { [s, j] = await call('pikpak-auth-status', { id: j.id }); s = j.state === 'waiting' ? 409 : 202; }
  ok(s === 409 && j.state === 'waiting' && j.code === 'busy' && j.waiting[0] === (ids ? '作业 5' : 'stuck.mkv') && CONF.pikpak.user === 'old@example.com', (ids ? '1.72 以后' : '1.71 以前') + '：停不下来回 waiting，说清楚等哪个，没换', [s, j]);
  const [s2, j2] = await call('copy', { item: 'X', kind: 'dir' });
  ok(s2 === 503 && j2.code === 'switching' && !did('sync/copy'), '等着的时候不许开新的传输', [s2, j2]);
  const [s3, j3] = await call('pikpak-auth', { user: 'other@example.com', pass: 'p3' });
  ok(s3 === 409 && j3.code === 'switching' && did('config/create') === 1, '这时候要换另一个账号：409', [s3, j3]);
  STUCK.clear(); const n = did('config/create');
  for (let i = 0; i < 8 && j.state !== 'done'; i++) [s, j] = i ? await call('pikpak-auth-status') : await call('pikpak-auth', NEW);
  ok(j.state === 'done' && j.account.match === 1 && CONF.pikpak.user === 'new@example.com', '停下来以后再问：接着换完', j);
  ok(calls.filter(x => x[0] === 'config/create' && x[1].name === 'cuven-pikpak-next').length === 1, '接着做的不重新登录（免得又要验证码）', n);
}
next({ PK_SWAP_WAIT_MS: '300' }); JOBS[5] = { group: 'tjb/41', file: 'a' }; STUCK.add(5);
[s, j] = await call('pikpak-auth', NEW); for (let i = 0; i < 5 && j.state !== 'waiting'; i++) [s, j] = await call('pikpak-auth-status');
skew += 11 * 60000; [s, j] = await call('pikpak-auth-status');
[s, j] = await call('copy', { item: 'X', kind: 'dir' });
ok(s === 200, '等过 10 分钟：作废，传输放开（旧账号）', [s, j]);

/* ── 慢：先回 202 ── */
next({ PK_SWAP_WAIT_MS: '60' }); SLOW = 400;
[s, j] = await call('pikpak-auth', NEW);
ok(s === 202 && j.state === 'switching' && j.step === 'login' && j.id && /正在登录/.test(j.error), '一次做不完：202 在换', [s, j]);
[s] = await call('copy', { item: 'X', kind: 'dir' });
ok(s === 200, '还在登录：旧账号照常传');
[s, j] = await call('pikpak-auth-status', { id: 'nope' }); ok(j.state === 'none', '编号不对：none', j);
for (let i = 0; i < 20 && j.state !== 'done'; i++) { await new Promise(r => setTimeout(r, 60)); [s, j] = await call('pikpak-auth-status', {}, i % 2 ? worker : worker2); }
ok(j.state === 'done' && CONF.pikpak.user === 'new@example.com' && did('config/create') === 3, '接着问：换完，只登录一次', j);

/* ── 换到一半坏了：退回去 ── */
for (const how of ['read', 'write']) {
  next(); const before = CONF.pikpak; BREAK = how;
  [s, j] = await call('pikpak-auth', NEW);
  ok(s === 502 && j.state === 'failed' && j.restored === 1 && /退回原来的账号/.test(j.error), how + ' 坏了：退回旧账号', [s, j]);
  ok(['user', 'pass', 'token', 'root_folder_id', 'device_id', 'use_trash'].every(k => CONF.pikpak[k] === before[k]) && !CONF['cuven-pikpak-prev'], '旧账号每一项都和原来一样（不用重新登录）', CONF.pikpak);
}

/* ── 同一个账号重新登录、auto 不在、WebDAV 对不对得上 ── */
next(); JOBS[5] = { group: 'tjb/41', file: 'a' };
[s, j] = await call('pikpak-auth', { user: 'OLD@example.com'.toLowerCase(), pass: 'oldpw' });
ok(s === 200 && j.account.same === 1 && !JOBS[5].finished, '同一个账号重新登录：不停作业', [s, j]);
next(); [s, j] = await call('pikpak-auth', { user: 'other@example.com', pass: 'p3' });
ok(s === 200 && j.ok === 0 && j.state === 'done' && /auto 文件夹不在/.test(j.error) && j.probe.ok === null, '换好了但没有 auto：ok 0、说原因（和以前一样）', [s, j]);
next(); [s, j] = await call('pikpak-auth', { user: 'other@example.com', pass: 'p3', mkauto: 1 });
ok(s === 200 && j.ok === 1 && j.autoId, 'mkauto：替它建好', [s, j]);

/* ── [926] webdav: 还连着旧账号 ── */
const last = p => calls.filter(x => x[0] === p).pop()[1];
next(); [s, j] = await call('copy', { item: 'X', kind: 'dir' });
ok(j.from === 'webdav' && last('sync/copy').srcFs === 'webdav:auto/X', '没换过：照旧走 WebDAV', j);
[s, j] = await call('pikpak-auth', NEW);
ok(j.ok === 1 && j.webdav.same === null && j.webdav.user === '***' && j.webdav.uid && j.source === 'pikpak' && j.sourceWhy, '换完：说清楚 WebDAV 还连着谁、默认来源改成原生', j);
[s, j] = await call('copy', { item: 'X', kind: 'dir' });
ok(j.from === 'pikpak' && last('sync/copy').srcFs === 'pikpak:auto/X' && last('sync/copy')._config.SizeOnly === true, '单项：自己改走原生，按大小认', [j, last('sync/copy')]);
[s, j] = await call('batch-copy', { key: '9', items: [{ item: 'New.Show', kind: 'file' }, { item: 'b.srt', kind: 'file' }] });
ok(s === 200 && j.from === 'pikpak' && last('sync/copy').srcFs === 'pikpak:auto' && last('sync/copy')._config.SizeOnly === true, '批量一样', [s, j]);
[s, j] = await call('verify', { item: 'X', kind: 'dir', src: 'webdav' }); ok(j.via === 'pikpak:', '核对也不看旧账号的 WebDAV', j);
[s, j] = await call('ping'); ok(j.source === 'pikpak', 'ping 说得出现在的来源', j.source);
[s, j] = await call('copy', { item: 'X', kind: 'dir' }, worker2); ok(j.from === 'pikpak', '别的 isolate 也知道', j);
ok(j.from === 'pikpak' && ROOT['new@example.com'].size === 1 && !FILES['new@example.com'].some(x => /cuven/.test(x)), '认账号的空文件夹建在根目录，不在 auto 里', [...ROOT['new@example.com']]);

/* ── [927] 认 WebDAV：随机名字的空文件夹，看得见才算 ── */
const bg = []; const ctx = { waitUntil: p => bg.push(p) };
const tend = async (p = 'ping', w = worker) => { const r = await w.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: '{}' }), env, ctx); const o = await r.json(); await Promise.all(bg.splice(0)); return o; };
const roots = () => Object.values(ROOT).reduce((s2, x) => s2 + x.size, 0);
next(); FILES['new@example.com'] = ['Old.Show', 'Same.2', 'Same.3']; WD['wd-old'] = ['Old.Show', 'Same.2', 'Same.3'];
[s, j] = await call('pikpak-auth', NEW);
ok(j.webdav.same === null && j.source === 'pikpak' && j.webdavIs === 'checking', '两个账号里全是同名的：不会当成同一个', j);
skew += 10 * 60000; j = await tend(); j = await tend();
ok(j.source === 'pikpak' && j.webdavIs === 'checking' && roots() === 1, '10 分钟还没看见：不下结论，继续走原生', j);
skew += 25 * 60000; await tend(); j = await tend();
ok(j.source === 'pikpak' && j.webdavIs === 'other' && roots() === 0, '半小时还没看见：不是同一个，文件夹删掉', j);
calls = []; await tend(); ok(!did('operations/mkdir'), '定了以后不再一直试');
CONF.webdav.user = 'wd-new'; skew += 11 * 60000; await tend(); skew += 60000; j = await tend('ping', worker2);
ok(j.source === 'webdav' && roots() === 0, 'WebDAV 后来改对了：自己重新认、切回去', j);
next(); LAG = true; await call('pikpak-auth', { ...NEW, webdavUser: 'wd-new', webdavPass: 'wp' });
ok(CONF.webdav.user === 'wd-new' && CONF.webdav.pass === 'OBS(wp)' && CONF.webdav.url === 'https://dav.example.com' && !CONF['cuven-webdav-next'], '给了 WebDAV 的账号密码：一起换，网址留着', CONF.webdav);
skew += 180000; j = await tend(); ok(j.source === 'pikpak', '列表还没刷新：先走原生', j);
LAG = false; skew += 180000; await tend(); j = await tend();
ok(j.source === 'webdav' && roots() === 0, '刷新了、看见了：切回 WebDAV', j);
next(); [s, j] = await call('pikpak-auth', { ...NEW, webdavUser: 'wd-new', webdavPass: 'wp' });
ok(j.webdav.rebuilt === 1 && j.webdav.same === 1 && j.source === 'webdav' && !JSON.stringify(j).includes('wd-new'), '当场就看得见：当场切，回包里没有完整用户名', j);
next(); await call('pikpak-auth', NEW); skew += 1000; [s, j] = await call('pikpak-auth', { user: 'old@example.com', pass: 'oldpw' });
ok(j.ok === 1 && j.webdav.same === 1 && j.source === 'webdav', '换回原来的账号：切回 WebDAV', j);
next(); [s, j] = await call('pikpak-auth', { ...NEW, webdavUser: 'wd-bad', webdavPass: 'x' });
ok(j.ok === 1 && /连不上/.test(j.webdav.error) && CONF.webdav.pass === 'OBS(wo)' && j.source === 'pikpak' && !CONF['cuven-webdav-next'], 'WebDAV 给错了：不换，走原生', j);

/* ── [929] 两边同时在认：先到的认完了，后到的不能把旧状态写回去 ── */
for (const how of ['看之前', '看之后']) {
  next(); LAG = true; await call('pikpak-auth', { ...NEW, webdavUser: 'wd-new', webdavPass: 'wp' }); const g0 = globalThis.fetch; let hit = 0;
  LAG = how === '看之后'; skew += 180000;
  globalThis.fetch = async (u, i) => { const b = JSON.parse(i.body || '{}'), mine = /operations\/stat$/.test(String(u)) && /^webdav:/.test(b.fs || '') && /^cuven-check/.test(b.remote || '');
    if (!mine || hit++) return g0(u, i);
    if (how === '看之后') { const r = await g0(u, i); LAG = false; const s0 = JSON.parse(await env.CFG.get('tf:src')); await env.CFG.put('tf:src', JSON.stringify({ ...s0, next: 0 })); await tend('stats', worker2); return r; }
    await tend('stats', worker2); return g0(u, i); };
  await tend('ping'); globalThis.fetch = g0;
  j = await tend('ping'); const k = await tend('ping', worker2);
  ok(hit >= 1 && j.source === 'webdav' && k.source === 'webdav' && roots() === 0, '两边同时认（别人在我' + how + '认完）：还是 webdav', [hit, j.source, k.source, roots()]);
}
next(); LAG = true; await call('pikpak-auth', NEW); for (const x of Object.values(ROOT)) x.clear(); skew += 180000; await tend(); await tend(); ok(JSON.parse(await env.CFG.get('tf:src')).mark && roots() === 1, '记号文件夹被人删了：重新建一个，不当成认完');

/* ── [929] 过了 10 分钟才有人问 ── */
next({ PK_SWAP_WAIT_MS: '300' }); JOBS[5] = { group: 'tjb/41', file: 'a' }; STUCK.add(5); [s, j] = await call('pikpak-auth', NEW); for (let i = 0; i < 5 && j.state !== 'waiting'; i++) [s, j] = await call('pikpak-auth-status');
STUCK.clear(); JOBS[5].finished = true; skew += 11 * 60000; for (let i = 0; i < 5 && j.state !== 'done'; i++) [s, j] = await call('pikpak-auth-status');
ok(j.state === 'done' && CONF.pikpak.user === 'new@example.com', '作业早停了：接着换完，不作废', j);
next({ PK_SWAP_WAIT_MS: '60' }); SLOW = 100; [s, j] = await call('pikpak-auth', NEW); ok(j.step === 'login', '（停在登录）', j); skew += 12 * 60000; for (let i = 0; i < 8 && j.state !== 'done'; i++) [s, j] = await call('pikpak-auth-status');
ok(j.state === 'done', '登录早成了、12 分钟后才有人问：接着换完', j);
next({ PK_SWAP_WAIT_MS: '300' }); JOBS[5] = { group: 'tjb/41', file: 'a' }; STUCK.add(5); [s, j] = await call('pikpak-auth', NEW); for (let i = 0; i < 5 && j.state !== 'waiting'; i++) [s, j] = await call('pikpak-auth-status');
JOBS[5].finished = true; JOBS[6] = { group: 'tjb/42', file: 'b' }; STUCK.clear(); skew += 31 * 60000; [s, j] = await call('pikpak-auth-status');
ok(j.state === 'failed' && j.code === 'busy' && !JOBS[6].finished && CONF.pikpak.user === 'old@example.com', '半小时没人问：作废，不去停后来开的作业', j);

/* ── [927] 换到一半没人再问：别的接口顺手做完 ── */
const KVS = () => JSON.parse(env.CFG.m.get('tf:swap'));
for (const step of ['login', 'stop', 'backup', 'swap', 'clean']) {
  next(); await call('pikpak-auth', NEW); const done = KVS();
  // 倒回到这一步开始之前的样子：控制台就在这时候重启了
  const { ended, match, clean, webdav, src, ...mid } = done; const old = { type: 'pikpak', user: 'old@example.com', pass: 'OBS(oldpw)', token: tok('old@example.com'), root_folder_id: 'OLDROOT' };
  const nw = { ...CONF.pikpak };
  if (step !== 'clean') CONF.pikpak = old;
  CONF['cuven-pikpak-next'] = nw; if (step === 'swap' || step === 'clean') CONF['cuven-pikpak-prev'] = old;
  await env.CFG.put('tf:swap', JSON.stringify({ ...mid, step, at: Date.now(), lease: Date.now() + 40000 }));
  await tend('about'); ok(KVS().step === step, step + '：上一个还占着，不插手');
  skew += (step === 'swap' || step === 'clean' ? 5 * 3600000 : 60000); await tend(step === 'swap' ? 'now' : 'about'); if (step === 'login') await tend();
  ok(KVS().step === 'done' && CONF.pikpak.user === 'new@example.com' && !Object.keys(CONF).some(k => /^cuven-/.test(k)), '停在 ' + step + '：平常的接口顺手做完', [KVS().step, KVS().error, Object.keys(CONF)]);
}
next(); { const b4 = { ...CONF.pikpak }; CONF['cuven-pikpak-prev'] = b4; CONF.pikpak = { type: 'pikpak' };
  await env.CFG.put('tf:swap', JSON.stringify({ id: 'x', at: Date.now(), step: 'restore', tag: 't', mask: '***', backup: 1, lease: 0 })); skew += 5 * 3600000;
  await tend('health'); ok(KVS().step === 'failed' && KVS().restored === 1 && CONF.pikpak.user === 'old@example.com' && CONF.pikpak.pass === 'OBS(oldpw)', '停在 restore：顺手退回旧账号', KVS()); }
/* 拿着旧状态（KV 晚到）又做一遍：不能把换好的写坏 */
for (const step of ['probe', 'stop', 'backup', 'swap', 'restore']) {
  next(); await call('pikpak-auth', NEW); const good = JSON.stringify(CONF.pikpak);
  await env.CFG.put('tf:swap', JSON.stringify({ ...KVS(), step, ended: 0, lease: 0 }));
  await tend('jobs'); ok(JSON.stringify(CONF.pikpak) === good && KVS().step === 'done', '旧状态 ' + step + '：pikpak: 一个字没动，还是「换好了」', [CONF.pikpak, KVS().step]);
}
next(); JOBS[5] = { group: 'tjb/41', file: 'a' }; await call('pikpak-auth', NEW);
const loginId = +Object.keys(JOBS).find(k => JOBS[k].login);
ok(loginId > 0 && calls.some(x => x[0] === 'job/stop' && x[1].jobid === 5) && !calls.some(x => x[0] === 'job/stop' && x[1].jobid === loginId), '停作业不会停到自己的登录作业');
ERR['config/create'] = 'boom'; const f1 = globalThis.fetch; globalThis.fetch = async (u, i) => /config\/create$/.test(String(u)) ? new Response(JSON.stringify({ error: 'boom', input: JSON.parse(i.body), path: 'config/create' }), { status: 500 }) : f1(u, i);
next(); ERR['config/create'] = 1; [s, j] = await call('pikpak-auth', NEW); const [, pj] = await call('ping'); globalThis.fetch = f1;
ok(s === 502 && !/S3cret|input/.test(JSON.stringify([j, pj, [...env.CFG.m.values()]])), 'rclone 出错时原样带回来的参数（有密码）：不进回包、错误记录、KV', [j, pj, [...env.CFG.m.entries()]]);

next(); LOGIN = 'captcha_invalid'; await call('pikpak-auth', { ...NEW, webdavUser: 'wd-new', webdavPass: 'x' });
ok(CONF.webdav.user === 'wd-old' && !CONF['cuven-webdav-next'], '登不上：WebDAV 也没动');
next({ RC_WEBDAV: 'pikpak:' }); [s, j] = await call('pikpak-auth', NEW);
ok(j.source === 'pikpak' && j.webdav.same === 1, '来源本来就设成 pikpak:：照常', j);

/* ── [926] 人机验证：停下来等 ── */
next(); ERR['operations/list'] = 'captcha_invalid: Verification code is invalid';
[s, j] = await call('batch-copy', { key: '1', from: 'pikpak', items: [{ item: 'a', kind: 'file' }] });
ok(s === 502 && j.code === 'pk_verify', '列来源时要验证：带 code', [s, j]);
delete ERR['operations/list']; calls = [];
[s, j] = await call('batch-copy', { key: '1', from: 'pikpak', items: [{ item: 'a', kind: 'file' }] });
ok(s === 422 && j.code === 'pk_verify' && j.retryAt && !did('operations/list') && !did('sync/copy'), '半小时内不再去撞（连目录都不列）', [s, j]);
[s, j] = await call('copy', { item: 'X', kind: 'dir' }); ok(s === 200, 'WebDAV 没被拦：照样开', [s, j]);
[s, j] = await call('pikpak-probe', { item: 'x', kind: 'file' });
ok(j.ok === 1, '探通了', j); [s, j] = await call('copy', { item: 'X', kind: 'dir', from: 'pikpak' }); ok(s === 200, '当场放开', [s, j]);
const f0 = globalThis.fetch; JOBS[8] = { group: 'tjb/3' };
globalThis.fetch = async (u, i) => /core\/stats$/.test(String(u)) ? okj({ lastError: 'can\'t download: Error "captcha_invalid" (9)', transferring: [] }) : f0(u, i);
[s, j] = await call('job', { jobid: 8 }); globalThis.fetch = f0;
ok(j.finished && j.stopped === 1 && j.code === 'pk_verify' && /captcha_invalid/.test(j.error), '传到一半要验证：停作业，原话还在', j);

/* ── 自查、重启 ── */
next(); [s, j] = await call('health');
ok(s === 200 && j.ok === 1 && !j.todo.length && j.disk.free === 20e9 && j.log.bytes === 1e6 && j.starts === 1 && j.did.includes('memlimit'), '好好的：没有要办的', j);
ok(calls.find(x => x[0] === 'debug/set-soft-memory-limit')[1]['mem-limit'] === Math.round(1024 * 0.6) * 1048576, '内存软上限 = 机器的六成');
DISK = { total: 25e9, used: 24.9e9, free: 0.1e9 }; LOG = 9e9; MEMS = { Sys: 9e8, HeapReleased: 0 }; ELAPSED = 60; skew += 3600000;
await call('health'); skew += 3600000; [s, j] = await call('health');
ok(j.todo.map(x => x.code).sort().join() === 'disk,restarts' && /日志占/.test(j.todo[0].say) && j.did.includes('gc') && j.starts === 3, '磁盘快满、反复重启：说得出来；内存高顺手回收', j);
ERR['core/version'] = 'down'; [s, j] = await call('health');
ok(s >= 500 && j.code === 'vps_down' && j.todo.length === 1, '连不上：vps_down', [s, j]);
/* [935] 机器重装过、换过：rclone 起来了、连得上，网盘的登录没了。以前自查照样说没事 */
const lost = () => (j.todo.find(x => x.code === 'remote_missing') || {}).say || '';
const KSRC = () => JSON.parse(env.CFG.m.get('tf:src') || 'null');
next(); CONF = {}; [s, j] = await call('health');
ok(s === 200 && j.ok === 1 && j.todo.length === 1 && j.missing.join() === 'pikpak:,dropbox:' && /没有 pikpak:、dropbox: 了/.test(lost()), '登录都没了：自查说出来少了哪几个', j);
ok(/「服务 › 索引库」/.test(lost()) && /「配置 › Remote 设置 › 新建 › Dropbox」/.test(lost()) && /名称填 dropbox。/.test(lost()) && !/WebDAV/.test(lost()) && lost().length < 300, '去哪儿点、填什么名字都有（控制台只收 300 字）', lost());
[s, j] = await call('pikpak-check');
ok(j.pikpak.ok === 0 && j.pikpak.exists === 0 && j.pikpak.missing === 1 && /没有 pikpak: 这个远端/.test(j.pikpak.error), 'pikpak-check 也说远端没了（exists 0）：控制台照「不一致」把存着的账号推过来', j);
SLOW = 1e9; env.PK_SWAP_WAIT_MS = '60'; await call('pikpak-auth', NEW); [s, j] = await call('health');
ok(j.missing.join() === 'dropbox:', '正在重新登录 PikPak：先不提它', j); SLOW = 0; delete env.PK_SWAP_WAIT_MS; await call('pikpak-auth-status');
ok(userOf(CONF.pikpak) === 'new@example.com' && !CONF.webdav && KSRC().use === 'pikpak', 'PikPak 账号重新保存一次：pikpak: 建回来了，来源改走它', [Object.keys(CONF), KSRC()]);
[s, j] = await call('health'); ok(j.missing.join() === 'dropbox:' && !/PikPak|WebDAV/.test(lost()), '只剩 Dropbox', j);
CONF.dropbox = { type: 'dropbox' }; [s, j] = await call('health'); ok(!j.missing && !j.todo.length, 'Dropbox 也建好了：没有要办的（没有 webdav: 不算少）', j);
next({ RC_DROPBOX_MORE: 'dropbox3:,dropbox4:' }); delete CONF.webdav; CONF.dropbox4 = { type: 'dropbox' }; [s, j] = await call('health');
ok(j.missing.join() === 'webdav:,dropbox3:' && /「配置 › Remote 设置 › 新建 › WebDAV」/.test(lost()) && /名称填 webdav，/.test(lost()) && /名称填 dropbox3。/.test(lost()) && !/索引库/.test(lost()), '来源就是 webdav: 的要它；更多 Dropbox 目标也看', j);
env.RC_WEBDAV = 'pikpak:'; [s, j] = await call('health'); ok(j.missing.join() === 'dropbox3:', '来源设成 pikpak: 的不要 webdav:', j);
for (const [n, r] of [['没问到', () => rcErr('boom')], ['回的不像名单', () => okj({})], ['名单不是数组', () => okj({ remotes: 'x' })], ['连不上', () => new Response('<html>524</html>', { status: 524 })]]) {
  next(); CONF = {}; const f1 = globalThis.fetch; globalThis.fetch = async (u, i) => /config\/listremotes$/.test(String(u)) ? r() : f1(u, i);
  [s, j] = await call('health'); globalThis.fetch = f1; ok(j.ok === 1 && !j.missing && !j.todo.length, n + '：不下结论', j);
}
next(); { const f1 = globalThis.fetch; globalThis.fetch = async (u, i) => /config\/listremotes$/.test(String(u)) ? okj({ remotes: null }) : f1(u, i);
  [s, j] = await call('health'); globalThis.fetch = f1; ok(j.missing.join() === 'pikpak:,dropbox:', '一个都没有时 rclone 回 null：算没有', j); }

next(); JOBS[5] = { group: 'tjb/41', file: 'x/a.mkv' }; [s, j] = await call('restart');
ok(s === 409 && j.waiting[0] === 'a.mkv' && !did('core/quit'), '有东西在传：不重启', [s, j]);
JOBS = {}; env.PK_SWAP_WAIT_MS = '300'; [s, j] = await call('restart');
ok(s === 200 && j.ok === 1 && did('core/quit') === 1, '空着：重启，等它起来', [s, j]);

/* ── 面板入口 ── */
next(); JOBS[5] = { group: 'tjb/41', file: 'ram2/S/' + 'L'.repeat(200) + '.mkv' }; JOBS[7] = { group: 'tjc/Movie.X/17' };
const panel = (b, h) => worker.fetch(new Request('https://transfer.cuven.us/api/panel', { method: 'POST', headers: h || {}, body: JSON.stringify(b) }), env);
ok((await panel({ op: 'now' })).status === 401, '没登录：401');
const hd = Buffer.from(JSON.stringify({ exp: Date.now() + 1e6, sub: 'x', k: 's' })).toString('base64url');
const ck = { cookie: 'tf_s=' + hd + '.' + createHmac('sha256', 'k').update('sess.' + hd).digest('base64url') };
ok((await panel({ op: 'now' }, { ...ck, origin: 'https://evil.cuven.us' })).status === 403, '别的来源：403');
ok((await panel({ op: 'config' }, ck)).status === 400 && (await panel({ op: 'restart' }, ck)).status === 400, '不在名单里的：400');
j = await (await panel({ op: 'now' }, ck)).json();
ok(j.host && j.jobs.length === 2 && j.jobs[0].name === '批量 #41' && j.jobs[0].id === 5 && j.jobs[0].files[0].pct === 40 && j.jobs[1].name === 'Movie.X' && !j.jobs[1].files.length, 'now：在传什么、还在列目录的也有', j);
IDS = false; j = await (await panel({ op: 'now' }, ck)).json();
ok(j.jobs.length === 1 && j.jobs[0].group === 'tjb/41', '老 rclone 没有作业号：按组列');
await panel({ op: 'stop', body: { group: 'tjb/41' } }, ck); ok(JOBS[5].finished && !JOBS[7].finished, '按组停一个，别的不动');
ok((await panel({ op: 'stop', body: { group: 'x' } }, ck)).status === 400, '组名不对：400');

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 换账号、自查、面板入口 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
