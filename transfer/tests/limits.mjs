// [923] 外部的限制是「等」，不是「重试」：PikPak 流量用完 / Dropbox 满了的 code、看见了就停作业、开之前先看装不装得下、
// 容量归一化（用的比总的多、溢出、全 0）、远端名字宽松收、config 的 remotes 不带任何配置值。rclone rc 全部模拟
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const href = pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href;
const worker = (await import(href)).default;
const worker2 = (await import(href + '?isolate=2')).default;       // 另一个 isolate：内存里什么都不记得，只剩 KV

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const T = 1024 ** 4, G = 1024 ** 3, EB8 = 9223372036854775000;
const TRAFFIC = 'failed to open source object: monthly_download_size_exceeded: Downstream Traffic 8.67 T has exceeded the limit 4 T, try again';
const FULL = 'batch upload failed: path/insufficient_space/..';
const SECRET = 'SECRET-token-value';
const REMOTES = { webdav: 'webdav', pikpak: 'pikpak', dropbox: 'dropbox', dropbox2: 'dropbox', dropbox3: 'dropbox', Backup: 'dropbox' };

/* ── 模拟的 rclone ── */
let calls = [], ABOUT = {}, JOBS = {}, LIST = {}, ERR = {}, STOPFAIL = false, STAT = {};
const okj = o => new Response(JSON.stringify(o), { status: 200 });
const rcErr = (msg, st = 500) => new Response(JSON.stringify({ error: msg, status: st }), { status: st });
const base = fs => String(fs || '').replace(/^([^,:]+)[^:]*:/, '$1:');
globalThis.fetch = async (url, init) => {
  const p = new URL(url).pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push([p, b]);
  if (ERR[p]) return rcErr(ERR[p]);
  switch (p) {
    case 'core/version': return okj({ version: 'v1.71' });
    case 'config/listremotes': return okj({ remotes: Object.keys(REMOTES) });
    case 'config/get': return okj({ type: REMOTES[b.name], token: SECRET, client_secret: SECRET, pass: SECRET });
    case 'operations/about': { const a = ABOUT[b.fs]; return a ? typeof a === 'string' ? rcErr(a) : okj(a) : rcErr('about not supported'); }
    case 'operations/list': { const l = LIST[b.fs]; return !l ? rcErr('directory not found', 404) : typeof l === 'string' ? rcErr(l) : okj({ list: l.map(([n, size]) => ({ Path: n, Name: n.split('/').pop(), Size: size })) }); }
    case 'operations/stat': { const z = STAT[b.fs + '/' + b.remote]; return okj({ item: z == null ? null : { Name: b.remote, Size: z } }); }
    case 'operations/mkdir': case 'job/stopgroup': return okj({});
    case 'core/group-list': return okj({ groups: Object.values(JOBS).map(j => j.group) });
    case 'job/list': return okj({ jobids: Object.keys(JOBS).map(Number), runningIds: Object.keys(JOBS).filter(k => !JOBS[k].finished).map(Number) });
    case 'job/status': { const j = JOBS[b.jobid]; return j ? okj({ id: b.jobid, group: j.group, finished: !!j.finished, success: !!j.success, error: j.error || '', endTime: j.endTime }) : rcErr('job not found'); }
    case 'core/stats': { const j = Object.values(JOBS).find(x => x.group === b.group) || {}; return okj({ bytes: j.bytes || 0, totalBytes: 100, lastError: j.lastError || '', transferring: j.tr || [] }); }
    case 'job/stop': { if (STOPFAIL) return new Response('<html>524</html>', { status: 524 }); const j = JOBS[b.jobid]; if (!j) return rcErr('job not found'); j.finished = true; j.error = 'context canceled'; j.lastError = 'context canceled'; return okj({}); }
    case 'sync/copy': case 'operations/copyfile': JOBS[900] = { group: b._group, bytes: 0 }; return okj({ jobid: 900 });
    case 'operations/deletefile': case 'core/stats-delete': return okj({});
  }
  return rcErr('unknown ' + p, 404);
};
class KV { constructor() { this.m = new Map(); this.puts = 0; } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.puts++; this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
let env;
const fresh = () => { env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', LINK_PROBE_WAIT_MS: '20', CFG: new KV() }; calls = []; ABOUT = {}; JOBS = {}; LIST = {}; ERR = {}; STAT = {}; STOPFAIL = false; };
const call = async (p, b, w = worker) => {
  const r = await w.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b || {}) }), env);
  return [r.status, await r.json()];
};
const did = p => calls.filter(x => x[0] === p).length;
/* isolate 里的「流量用完」记号会跟着上一段测试留下来：换一份 KV、把时钟往前拨 31 秒让它重读 */
const realNow = Date.now; let skew = 0; Date.now = () => realNow() + skew;
const next = () => { fresh(); skew += 31000; };
let s, j;

/* ── ① 作业里看见 Dropbox 满了 ── */
fresh();
JOBS[5] = { group: 'tjb/9', bytes: 700, lastError: FULL, tr: [{ name: 'a.mkv', bytes: 50, size: 100, srcFs: 'webdav:auto', dstFs: 'dropbox:auto' }] };
[s, j] = await call('job', { jobid: 5, detail: 1 });
ok(s === 200 && j.finished === true && j.success === false && j.code === 'dst_full' && j.stopped === 1 && /insufficient_space/.test(j.error), 'Dropbox 满了：作业当场停，回 dst_full、原话还在', j);
ok(did('job/stop') === 1 && j.bytes === 700, '真的停了一次；bytes 照回', calls.map(x => x[0]));
[s, j] = await call('job', { jobid: 5 });
ok(j.finished && j.code === 'dst_full' && j.stopped === 1 && /insufficient_space/.test(j.error), '停完再问（rclone 只说 context canceled）：还说得出为什么', j);
[s, j] = await call('jobs', { ids: [5] }, worker2);
ok(j.jobs[5].code === 'dst_full' && /insufficient_space/.test(j.jobs[5].error), '换一个 isolate：从 KV 里认得出来', j);
JOBS[5].group = 'tjb/other';
[s, j] = await call('job', { jobid: 5 }, worker2);
ok(!j.code && /canceled/.test(j.error), 'rclone 重启后作业号重用（统计组不一样）：不张冠李戴', j);
JOBS[6] = { group: 'tjb/10', lastError: FULL }; STOPFAIL = true;
[s, j] = await call('jobs', { ids: [6] });
ok(j.jobs[6].finished === false && j.jobs[6].code === 'dst_full' && !j.jobs[6].stopped, '没停成：照实说还在跑，下一轮再停', j);
STOPFAIL = false;
JOBS[7] = { group: 'tjb/11', bytes: 5, lastError: 'connection reset by peer' }; calls = [];
[s, j] = await call('job', { jobid: 7 });
ok(!j.finished && !j.code && !did('job/stop'), '普通的错：不停、没有 code', j);
JOBS[8] = { group: 'job/8', finished: true, error: FULL };
[s, j] = await call('jobs', { ids: [8] });
ok(j.jobs[8].code === 'dst_full' && !j.jobs[8].stopped, '自己跑完、报满的：也带 code', j);
ERR['operations/copyfile'] = 'open: no space left on device';
STAT['webdav:auto/x.mkv'] = 5;
[s, j] = await call('copy', { item: 'x.mkv', kind: 'file' });
ok(s === 422 && !j.code, 'VPS 自己的磁盘满：不当成 Dropbox 满', [s, j]);

/* ── ② PikPak 流量用完 ── */
next();
JOBS[20] = { group: 'tjb/20', bytes: 10, lastError: TRAFFIC, tr: [{ name: 'a.mkv', bytes: 50, size: 100, srcFs: 'pikpak:auto' }, { name: 'b.mkv', bytes: 0, size: 100, srcFs: 'pikpak:auto' }] };
[s, j] = await call('job', { jobid: 20, detail: 1 });
ok(!j.finished && j.code === 'pk_traffic' && j.draining === 1 && !did('job/stop'), '有文件已经在写：先不停，等它收尾', j);
ok(Math.abs(j.used / T - 8.67) < 0.001 && j.limit === 4 * T && /等 PikPak 流量重置/.test(j.say), '带用了多少、上限多少（字节）', j);
JOBS[20].tr = [{ name: 'b.mkv', bytes: 0, size: 100, srcFs: 'pikpak:auto' }];
[s, j] = await call('job', { jobid: 20 });
ok(j.finished && j.stopped === 1 && j.code === 'pk_traffic' && did('job/stop') === 1, '在写的收完了：停', j);
[s, j] = await call('ping');
ok(j.waits.pikpak.limit === 4 * T && !j.waits.webdav && j.caps.includes('code'), 'ping 说得出在等什么', j);
calls = [];
[s, j] = await call('copy', { item: 'x.mkv', kind: 'file', from: 'pikpak' });
ok(s === 422 && j.code === 'pk_traffic' && j.limit === 4 * T && j.retryAt > j.since && !did('operations/copyfile'), '刚报过用完：原生接口不开，回 422 pk_traffic', [s, j]);
[s, j] = await call('batch-copy', { key: '21', from: 'pikpak', items: [{ item: 'x.mkv', kind: 'file' }] });
LIST['pikpak:auto'] = [['x.mkv', 5]];
[s, j] = await call('batch-copy', { key: '21', from: 'pikpak', items: [{ item: 'x.mkv', kind: 'file' }] });
ok(s === 422 && j.code === 'pk_traffic' && !did('sync/copy'), '批量一样', [s, j]);
[s, j] = await call('copy', { item: 'x.mkv', kind: 'file' });
ok(s === 200 && j.jobid === 900, 'WebDAV 没被拦：照样开', [s, j]);
JOBS[901] = { group: 'tjb/22', bytes: 1 };
[s, j] = await call('batch-copy', { key: '22', from: 'pikpak', items: [{ item: 'x.mkv', kind: 'file' }] });
ok(s === 200 && j.reused && j.jobid === 901, '已经在跑的那一批：照样接上，不拦', [s, j]);
skew += 31 * 60000;
[s, j] = await call('copy', { item: 'x.mkv', kind: 'file', from: 'pikpak' });
ok(s === 200, '过了半小时：放一次过去看看重置了没有', [s, j]);
next();
JOBS[30] = { group: 'job/30', finished: true, error: TRAFFIC, endTime: new Date(Date.now() - 3600000).toISOString() };
[s, j] = await call('job', { jobid: 30 });
ok(j.code === 'pk_traffic' && !(await env.CFG.get('tf:wait')), '一小时前结束的作业：说得出原因，但不当成现在还在限', j);
JOBS[31] = { group: 'job/31', lastError: TRAFFIC, tr: [{ name: 'b', bytes: 0, srcFs: 'webdav:auto' }] };
await call('job', { jobid: 31 });
ok(Object.keys(JSON.parse(await env.CFG.get('tf:wait'))).join() === 'webdav', '是 WebDAV 那条路报的：记在 WebDAV 上');
next();
ERR['sync/copy'] = TRAFFIC; LIST['webdav:auto/show'] = [['e1.mkv', 5]];
[s, j] = await call('copy', { item: 'show', kind: 'dir' });
ok(s === 422 && j.code === 'pk_traffic' && j.used > 8 * T, '开的时候当场报：422（带「try again」也不算 VPS 抖了）', [s, j]);
ok(!!JSON.parse(await env.CFG.get('tf:wait')).webdav, '926：开的时候报的也记下');
next(); LIST['webdav:auto/show'] = [['e1.mkv', 5]];
ERR['sync/copy'] = 'too many requests, try again';
[s, j] = await call('copy', { item: 'show', kind: 'dir' });
ok(s === 502 && !j.code, '真的限流：照旧 502', [s, j]);
/* 探针 */
next(); STAT['pikpak:auto/x.mkv'] = 5;
JOBS[900] = null; const cf = globalThis.fetch;
const probeJob = o => { globalThis.fetch = async (u, i) => { const r = await cf(u, i); if (/copyfile/.test(String(u))) Object.assign(JOBS[900], o); return r; }; };
probeJob({ finished: true, error: TRAFFIC });
JOBS = {};
[s, j] = await call('pikpak-probe', { item: 'x.mkv', kind: 'file' });
ok(s === 200 && j.ok === 0 && j.code === 'pk_traffic' && !j.verify && j.limit === 4 * T, '探针：流量用完，不说成要人机验证', j);
ok(!!JSON.parse(await env.CFG.get('tf:wait')).pikpak, '探针也记下在等');
probeJob({ finished: true, success: true });
JOBS = {};
[s, j] = await call('pikpak-probe', { item: 'x.mkv', kind: 'file' });
ok(j.ok === 1 && !JSON.parse(await env.CFG.get('tf:wait')).pikpak, '探通了：当场放开', j);
globalThis.fetch = cf;

/* ── ③ 容量归一化 ── */
const about = async a => { ABOUT = { 'dropbox:': a, 'pikpak:': { total: 10 * T, used: 4 * T, free: 6 * T } }; return (await call('about'))[1]; };
next();
j = await about({ total: 2 * T, used: 2.1 * T, free: EB8 });
ok(j.dropbox.ok === 1 && j.dropbox.free === 0 && j.dropboxes[0].free === 0, '用的比总的多、剩余溢出：剩 0', j.dropbox);
j = await about({ total: 2 * T, used: T, free: EB8 });
ok(j.dropbox.free === T, '只有剩余溢出：总 − 用', j.dropbox);
j = await about({ total: 2 * T, used: T, free: 1.5 * T });
ok(j.dropbox.free === T, '剩余比总 − 用大：取总 − 用', j.dropbox);
j = await about({ total: 2 * T, used: T, free: -5 });
ok(j.dropbox.free === T, '剩余是负数：总 − 用', j.dropbox);
j = await about({ total: 2 * T, used: 2 * T, free: 0, trashed: 7 });
ok(j.dropbox.ok === 1 && j.dropbox.free === 0 && !j.dropbox.unknown && j.dropbox.trashed === 7, '正好满：剩 0，不是没问到', j.dropbox);
j = await about({ total: 2 * T, used: T, free: 0.9 * T });
ok(j.dropbox.free === 0.9 * T && j.pikpak.free === 6 * T, '正常的数原样回', j);
for (const a of [{ total: 0, used: 0, free: 0 }, {}, { free: EB8 }, { total: 0, used: 5, free: 0 }]) {
  j = await about(a);
  ok(j.dropbox.ok === 0 && j.dropbox.unknown === true && j.dropbox.free === null && !!j.dropbox.error, '没问到：unknown，剩余是 null ' + JSON.stringify(a), j.dropbox);
}

/* ── ④ 开之前先看装不装得下 ── */
const item = [{ item: 'a.mkv', kind: 'file' }, { item: 'b.mkv', kind: 'file' }];
next();
ABOUT['dropbox:'] = { total: 2 * T, used: 2.1 * T, free: EB8 };           // 线上那次：满了、剩余溢出
LIST['webdav:auto'] = [['a.mkv', 60 * G], ['b.mkv', 40 * G]]; LIST['dropbox:auto'] = [['A.mkv', 60 * G]];
[s, j] = await call('batch-copy', { key: '40', items: item });
ok(s === 422 && j.code === 'dst_full' && j.need === 40 * G && j.free === 0 && /insufficient_space/.test(j.error) && !did('sync/copy'), '满了：批量不开，need 只算还没传的', [s, j]);
LIST['dropbox:auto'] = [['a.mkv', 60 * G], ['b.mkv', 40 * G]];
[s, j] = await call('batch-copy', { key: '40', items: item });
ok(s === 200 && did('sync/copy') === 1, '都传过去了、只是满了：照样开（什么都不用下，跑完去核对）', [s, j]);
next(); LIST['webdav:auto'] = [['a.mkv', 60 * G], ['b.mkv', 40 * G]];
ABOUT['dropbox:'] = { total: 2 * T, used: T }; 
[s, j] = await call('batch-copy', { key: '41', items: item });
ok(s === 200 && calls.filter(x => x[0] === 'operations/list').length === 1, '装得下：不多列一次目标', [s, j]);
next(); LIST['webdav:auto'] = [['a.mkv', 60 * G]]; LIST['dropbox:auto'] = 'timeout'; ABOUT['dropbox:'] = { total: 10, used: 10 };
[s, j] = await call('batch-copy', { key: '42', items: item });
ok(s === 503 && j.retry === 1 && !did('sync/copy'), '快满了又列不出目标：这一轮不开，下一轮再来', [s, j]);
for (const a of [{ total: 0, used: 0, free: 0 }, 'boom']) {
  next(); LIST['webdav:auto'] = [['a.mkv', 60 * G]]; ABOUT['dropbox:'] = a;
  [s, j] = await call('batch-copy', { key: '43', items: item });
  ok(s === 200, '没问到剩多少：不拦（和以前一样开）', [s, j]);
}
next(); ABOUT['dropbox:'] = { total: 100 * G, used: 95 * G }; LIST['webdav:auto/show'] = [['e1.mkv', 4 * G], ['e2.mkv', 4 * G]];
[s, j] = await call('copy', { item: 'show', kind: 'dir' });
ok(s === 422 && j.code === 'dst_full' && j.need === 8 * G && j.free === 5 * G && !did('sync/copy'), '单项文件夹：装不下不开', [s, j]);
LIST['dropbox:auto/show'] = [['e1.mkv', 4 * G]];
[s, j] = await call('copy', { item: 'show', kind: 'dir' });
ok(s === 200, '第一集传过了、剩下的装得下：开', [s, j]);
next(); ABOUT['dropbox:'] = { total: 100 * G, used: 95 * G }; STAT['webdav:auto/m.mkv'] = 6 * G;
[s, j] = await call('copy', { item: 'm.mkv', kind: 'file' });
ok(s === 422 && j.code === 'dst_full' && j.need === 6 * G && !did('operations/copyfile'), '单个文件：一样', [s, j]);
STAT['dropbox:auto/m.mkv'] = 6 * G;
[s, j] = await call('copy', { item: 'm.mkv', kind: 'file' });
ok(s === 200, '单个文件已经在了：照样开', [s, j]);

/* ── ⑤ 远端名字、remotes ── */
next();
[s, j] = await call('config', { set: { more: 'dropbox3' } });
ok(s === 200 && j.config.more.join() === 'dropbox3:' && j.fixed.length === 1 && /dropbox3 → dropbox3:/.test(j.fixed[0]), '少写冒号：补上、说清楚', j);
[s, j] = await call('config', { set: { more: ' DROPBOX3： , backup，dropbox3: ' } });
ok(s === 200 && j.config.more.join() === 'dropbox3:,Backup:' && j.fixed.some(x => /backup → Backup:/.test(x)) && j.fixed.some(x => /重复/.test(x)), '大小写按 rclone 里的、全角逗号冒号、去重', j);
[s, j] = await call('config', { set: { more: ['dropbox3 :', 'Backup:'] } });
ok(s === 200 && j.config.more.join() === 'dropbox3:,Backup:', '数组、冒号前有空格', j);
[s, j] = await call('config', { set: { more: 'dropbox3:' , dropbox: ' Dropbox ' } });
ok(s === 200 && j.config.dropbox === 'dropbox:' && j.fixed.length === 1, '主目标也一样；本来就对的不提', j);
for (const v of ['dropbox2', 'DropBox2：', 'dropbox3, dropbox2 ']) { [s, j] = await call('config', { set: { more: v } }); ok(s === 400 && /锁定/.test(j.error), 'dropbox2 照旧拒绝：' + v, j); }
[s, j] = await call('config', { set: { dropbox: 'Dropbox2' } });
ok(s === 400 && /锁定/.test(j.error), 'dropbox2 当主目标也拒绝', j);
[s, j] = await call('config', { set: { more: 'nope' } });
ok(s === 400 && j.missing.join() === 'nope:', 'rclone 里没有的照旧不存', j);
[s, j] = await call('config', { set: { more: 'a/b' } });
ok(s === 400 && /a\/b/.test(j.error), '认不出来的照旧说哪个不对', j);
[s, j] = await call('config');
ok(j.remotes.length === 6 && j.remotes[0].name === 'webdav:' && j.remotes[0].type === 'webdav' && j.remotes.find(x => x.name === 'dropbox2:').locked === 1, 'config 回 remotes', j.remotes);
ok(j.remotes.every(x => Object.keys(x).every(k => ['name', 'type', 'locked'].includes(k))) && !JSON.stringify(j).includes(SECRET), 'remotes 只有名字和类型，令牌、密钥都不在回包里', j.remotes);
next(); skew += 61000; ERR['config/listremotes'] = 'boom';
[s, j] = await call('config');
ok(s === 200 && j.config && j.remotes === null && /boom/.test(j.remotesError), 'rclone 问不到：设置照样看得到', j);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 流量、空间、远端名字 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
