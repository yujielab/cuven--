// [924] 按机器内存收并发（自动、内存紧、写死的）、about / dbxtest 的错误分类、每一项传了多少字节。rclone rc 全部模拟
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const MB = 1048576;

let calls = [], BUSY = 0, MEM = null, ABOUT = {}, DOWN = '', JOB = null, DONE = [];
const okj = o => new Response(JSON.stringify(o), { status: 200 });
const rcErr = (msg, st = 500) => new Response(JSON.stringify({ error: msg, status: st }), { status: st });
globalThis.fetch = async (url, init) => {
  const u = new URL(url), p = u.pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push([p, b]);
  if (DOWN === p) return new Response('<html>524</html>', { status: 524 });
  switch (p) {
    case 'core/version': return okj({ version: 'v1.71' });
    case 'config/listremotes': return okj({ remotes: ['dropbox'] });
    case 'config/get': return okj({ type: 'dropbox' });
    case 'core/memstats': return MEM ? okj(MEM) : rcErr('unknown', 404);
    case 'core/stats': return okj(b.group ? { bytes: 77, totalBytes: 100, transferring: (JOB && JOB.tr) || [] } : { transferring: Array.from({ length: BUSY }, (_, i) => ({ name: 'f' + i })) });
    case 'core/transferred': return okj({ transferred: DONE });
    case 'job/status': return okj({ group: JOB.group, finished: !!JOB.finished, success: !!JOB.success });
    case 'operations/about': return ABOUT[b.fs] ? rcErr(ABOUT[b.fs]) : okj({ total: 1e15, used: 1, free: 1e15 - 1 });
    case 'operations/list': return okj({ list: [{ Path: 'a.mkv', Name: 'a.mkv', Size: 5 }] });
    case 'operations/mkdir': return okj({});
    case 'sync/copy': return okj({ jobid: 9 });
  }
  return rcErr('unknown ' + p, 404);
};
class KV { constructor() { this.m = new Map(); this.puts = 0; } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.puts++; this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
const realNow = Date.now; let skew = 0; Date.now = () => realNow() + skew;
let env;
const next = (more) => { env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', CFG: new KV(), ...more }; skew += 61000; calls = []; BUSY = 0; MEM = null; ABOUT = {}; DOWN = ''; JOB = null; DONE = []; };
const call = async (p, b) => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b || {}) }), env);
  return [r.status, await r.json()];
};
const batch = async (x) => { calls = []; const r = await call('batch-copy', { items: [{ item: 'a.mkv', kind: 'file' }], transfers: 16, checkers: 16, ...x }); return [r[1], (calls.find(c => c[0] === 'sync/copy') || [0, {}])[1]._config || {}]; };
let s, j, cf;

/* ── 自动 ── */
next();
[j, cf] = await batch();
ok(cf.Transfers === 10 && cf.Checkers === 8 && cf.BufferSize === '8Mi' && j.transfers === 10 && /要 16 路，开 10 路/.test(j.limited), '没填内存当 1 GB：10 路、检查 8 路，回包说清楚', [j, cf]);
[j, cf] = await batch({ transfers: 3, checkers: 2 });
ok(cf.Transfers === 3 && cf.Checkers === 2 && !j.limited, '调用方要得少：照少的开', [j, cf]);
BUSY = 3; [j, cf] = await batch();
ok(cf.Transfers === 7, '已经在传 3 个：只剩 7 路', cf);
BUSY = 12; [j, cf] = await batch();
ok(cf.Transfers === 1, '占满了：至少 1 路', cf);
BUSY = 0; calls = [];
[s, j] = await call('copy', { item: 'show', kind: 'dir', transfers: 16 });
cf = calls.find(c => c[0] === 'sync/copy')[1]._config;
ok(cf.Transfers === 10 && cf.Checkers === 8 && j.transfers === 10, '单项文件夹一样', [j, cf]);
DOWN = 'core/stats'; [j, cf] = await batch(); DOWN = '';
ok(cf.Transfers === 10, '统计问不到：照内存算的开，不耽误', cf);
for (const [mb, n] of [['512', 2], ['2048', 16], ['8192', 16]]) { next({ VPS_MEM_MB: mb }); [j, cf] = await batch(); ok(cf.Transfers === n, mb + ' MB → ' + n + ' 路', cf); }

/* ── 内存紧 ── */
next();
[s, j] = await call('mem', { pct: 97 });
ok(s === 200 && j.load.hot === 1 && j.load.transfers === 5 && j.load.checkers === 4, '后台报 97%：减半', j);
[j, cf] = await batch();
ok(cf.Transfers === 5 && cf.Checkers === 4 && /内存紧/.test(j.limited), '新开的作业减半', [j, cf]);
MEM = { Sys: 100 * MB, HeapReleased: 0 }; [j, cf] = await batch();
ok(cf.Transfers === 5, '15 分钟内以后台报的为准，估的不算', cf);
await call('mem', { pct: 85 }); [j, cf] = await batch();
ok(cf.Transfers === 5, '回到 85%：还不放开', cf);
await call('mem', { pct: 79 }); [j, cf] = await batch();
ok(cf.Transfers === 10, '低于 80%：放开', cf);
const n0 = env.CFG.puts; for (let i = 0; i < 5; i++) await call('mem', { pct: 60 });
ok(env.CFG.puts === n0, '状态没变不写 KV');
[s, j] = await call('mem', { pct: 'x' }); ok(s === 400, 'pct 不对：400', j);
next(); MEM = { Sys: 900 * MB, HeapReleased: 50 * MB }; [j, cf] = await batch();
ok(cf.Transfers === 5, '后台没报：按 rclone 自己的内存估，紧了一样减半', cf);
MEM = { Sys: 900 * MB, HeapReleased: 500 * MB }; [j, cf] = await batch();
ok(cf.Transfers === 10, '还给系统的不算占用', cf);
next(); await call('mem', { pct: 97 }); skew += 3 * 3600000; [j, cf] = await batch();
ok(cf.Transfers === 10, '两小时没消息：不一直减半', cf);

/* ── 写死的 ── */
next();
[s, j] = await call('config', { set: { xfers: 12, checkers: '16', mem: '1024' } });
ok(s === 200 && j.config.xfers === 12 && j.config.checkers === 16 && j.config.mem === 1024 && j.load.manual === 1 && j.load.warn.length === 2 && /写死成 12 路/.test(j.load.warn[0]), '写死的存下来、给提醒', j);
await call('mem', { pct: 97 }); [j, cf] = await batch();
ok(cf.Transfers === 12 && cf.Checkers === 16, '写死的照写死的开，内存紧也不减', cf);
[s, j] = await call('ping');
ok(j.load.warn.length === 2 && j.load.pct === 97 && !j.waits.mem, 'ping 也带提醒', j);
[s, j] = await call('config', { set: { xfers: '', checkers: '' } });
ok(j.config.xfers === null && j.load.manual === 0 && !j.load.warn.length, '清空 = 回到自动', j);
[s, j] = await call('config', { set: { xfers: 40, mem: 'big' } });
ok(s === 400 && /1–16/.test(j.error) && /MB/.test(j.error), '不对的说清楚', j);

/* ── about 的错误分类 ── */
next();
for (const [msg, code] of [
  ['couldn\'t fetch token: invalid_grant: maybe token expired? - try refreshing with "rclone config reconnect dropbox:"', 'auth'],
  ['expired_access_token/..', 'auth'], ['empty token found - please run "rclone config reconnect dropbox:"', 'auth'],
  ['couldn\'t fetch token: Post "https://api.dropboxapi.com/oauth2/token": i/o timeout', 'other'],
  ['too_many_requests/..', 'other'], ['something else', 'other']]) {
  ABOUT = { 'dropbox:': msg }; [s, j] = await call('about');
  ok(j.dropbox.ok === 0 && j.dropbox.code === code && j.dropboxes[0].code === code && !j.pikpak.code, code + '：' + msg.slice(0, 40), j.dropbox);
}
DOWN = 'operations/about'; [s, j] = await call('about'); DOWN = '';
ok(j.dropbox.code === 'other', 'VPS 不通：other', j.dropbox);

/* ── 每一项传了多少 ── */
next(); JOB = { group: 'tjb/5', tr: [{ name: 'a.mkv', bytes: 10, size: 50 }] };
DONE = [{ name: 'ram2/Show/e1.mkv', bytes: 100 }, { name: 'ram2/Show/e2.mkv', bytes: 40, error: 'x' }, { name: 'a.mkv', bytes: 5 }, { name: 'b.mkv', bytes: 0, checked: true }];
[s, j] = await call('job', { jobid: 9, per: 1 });
ok(j.itemBytes['ram2/Show'] === 140 && j.itemBytes['a.mkv'] === 15 && !('b.mkv' in j.itemBytes) && !j.itemsCut && j.bytes === 77, 'per：按项加起来（失败的也算，只核对的不算）', j);
[s, j] = await call('job', { jobid: 9, detail: 1 });
ok(!('itemBytes' in j), '不要就不多问', j);
JOB.finished = true; JOB.success = true;
[s, j] = await call('jobs', { ids: [9] });
ok(!('bytes' in j.jobs[9]), 'jobs 照旧：跑完的不带 bytes', j);
[s, j] = await call('jobs', { ids: [9], bytes: 1 });
ok(j.jobs[9].bytes === 77 && j.jobs[9].success === true, 'jobs { bytes: 1 }：跑完的也带', j);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 并发、错误分类 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
