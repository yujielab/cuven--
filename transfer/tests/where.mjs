// [922] 团队令牌只写进个人文件夹、后台能测（/api/link/dbxtest）；后台一键停掉所有作业（/api/link/stopall）。
// rclone rc 和 Dropbox 都是模拟的：团队空间里，成员自己的文件夹（H1，从根目录看是 /Boss）和团队空间的根目录（R1）各是一个命名空间；
// rclone 的远端没设 root_namespace 时建在 H1，设成 R1 时建在 R1（跟真 rclone 一样：路径不带开头的 /）
import { pathToFileURL, fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };

const SECRET = 'CSEC-very-secret', RT = 'RT-refresh-secret';
const live = t => JSON.stringify({ access_token: t, token_type: 'bearer', refresh_token: RT, expiry: '2099-01-01T00:00:00Z' });
const RC = {
  dropbox: { type: 'dropbox', client_id: 'cid', client_secret: SECRET, token: live('AT-team'), impersonate: 'boss@example.com' },
  dropbox3: { type: 'dropbox', client_id: 'cid', client_secret: SECRET, token: live('AT-team') },          // 团队令牌，还没补 impersonate
  dropbox4: { type: 'dropbox', client_id: 'cid', client_secret: SECRET, token: live('AT-user') },          // 个人号
  webdav: { type: 'webdav' }
};
// 命名空间里的文件夹：ns → Map(小写路径 → { path, id, shared })
const NS = { H1: new Map(), R1: new Map(), P1: new Map() };
let idn = 0;
const put = (ns, p, extra) => NS[ns].set(p.toLowerCase(), Object.assign({ path: p, id: 'id:' + (++idn) }, extra || {}));
const TEAM_ERR = 'Error in call to API function "users/get_current_account": This API function operates on a single Dropbox account, but the OAuth 2 access token you provided is for an entire Dropbox Business team. Since your API app key has team member file access permissions, you can operate on a team member\'s Dropbox by providing the "Dropbox-API-Select-User" HTTP header.';
let calls = [];
let jobs = { runningIds: [], finishedIds: [], withRunning: true }, stopFail = new Set(), stats = { transferring: [] };
const okj = o => new Response(JSON.stringify(o), { status: 200 });
const nf = p => new Response(JSON.stringify({ error_summary: 'path/not_found/..', error: { '.tag': 'path', path: { '.tag': 'not_found' } } }), { status: 409 });
const meta = (f, display) => okj(Object.assign({ '.tag': 'folder', name: f.path.split('/').pop(), id: f.id, path_display: display },
  f.shared ? { sharing_info: { read_only: false, shared_folder_id: f.shared } } : {}));
globalThis.fetch = async (url, init) => {
  const u = new URL(url), h = init.headers || {};
  const body = typeof init.body === 'string' ? init.body : '';
  if (u.hostname === 'api.dropboxapi.com') {
    const p = u.pathname.replace(/^\/2\//, ''), b = body ? JSON.parse(body) : null;
    const sel = h['Dropbox-API-Select-User'] || '', root = h['Dropbox-API-Path-Root'] ? JSON.parse(h['Dropbox-API-Path-Root']) : null;
    calls.push(['dbx', p, sel, root ? root.root : '']);
    const team = h.Authorization === 'Bearer AT-team', user = h.Authorization === 'Bearer AT-user';
    if (!team && !user) return new Response('{"error_summary":"invalid_access_token/"}', { status: 401 });
    if (team && !sel && !/^team\//.test(p)) return new Response(TEAM_ERR, { status: 400 });
    if (sel && sel !== 'dbmid:BOSS') return new Response('{"error_summary":"invalid_select_user/"}', { status: 400 });
    switch (p) {
      case 'team/token/get_authenticated_admin': return okj({ admin_profile: { team_member_id: 'dbmid:BOSS', email: 'boss@example.com', status: { '.tag': 'active' } } });
      case 'team/members/get_info_v2':
        return okj({ members_info: b.members.map(m => m.email === 'boss@example.com'
          ? { '.tag': 'member_info', profile: { team_member_id: 'dbmid:BOSS', email: 'boss@example.com' }, roles: [] } : { '.tag': 'id_not_found', id_not_found: m.email }) });
      case 'users/get_space_usage': return okj({ used: 1, allocation: { '.tag': 'team', used: 1, allocated: 10 } });
      case 'users/get_current_account':
        return okj(team ? { account_id: 'dbid:B', email: 'boss@example.com', name: { display_name: 'Boss' },
                            root_info: { '.tag': 'team', root_namespace_id: 'R1', home_namespace_id: 'H1', home_path: '/Boss' } }
                        : { account_id: 'dbid:U', email: 'me@example.com', root_info: { '.tag': 'user', root_namespace_id: 'P1', home_namespace_id: 'P1' } });
      case 'files/get_metadata': {
        const q = String(b.path);
        if (user) { const f = NS.P1.get(q.toLowerCase()); return f ? meta(f, f.path) : nf(q); }
        if (root) {                    // 从团队空间的根目录看：R1 的，加上 /Boss 底下的 H1
          if (root.root !== 'R1') return new Response('{"error_summary":"invalid_root/"}', { status: 400 });
          for (const [ns, pre] of [['R1', ''], ['H1', '/Boss']]) for (const f of NS[ns].values())
            if (f.id === q || (pre + f.path).toLowerCase() === q.toLowerCase()) return meta(f, pre + f.path);
          return nf(q);
        }
        for (const f of NS.H1.values()) if (f.id === q || f.path.toLowerCase() === q.toLowerCase()) return meta(f, f.path);
        return nf(q);
      }
    }
    return new Response('{}', { status: 404 });
  }
  // rclone rc
  const p = u.pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push(['rc', p, b]);
  if (h.Authorization !== 'Basic ' + btoa('admin:pw')) return new Response('no', { status: 401 });
  const name = String(b.fs || b.name || '').replace(/:.*$/, '');
  switch (p) {
    case 'core/version': return okj({ version: 'v1.76.0' });
    case 'config/listremotes': return okj({ remotes: Object.keys(RC) });
    case 'config/get': return okj(RC[b.name] ? Object.assign({}, RC[b.name]) : {});
    case 'config/update': Object.assign(RC[b.name], b.parameters); return okj({});
    case 'fscache/clear': return okj({});
    case 'operations/mkdir': case 'operations/rmdir': {
      const cf = RC[name];
      const ns = cf.token.includes('AT-user') ? 'P1' : cf.root_namespace || 'H1';
      const full = '/' + String(b.remote).replace(/^\/+/, '');
      if (p === 'operations/mkdir') {
        const parts = full.split('/').filter(Boolean);
        for (let i = 1; i <= parts.length; i++) { const sub = '/' + parts.slice(0, i).join('/'); if (!NS[ns].has(sub.toLowerCase())) put(ns, sub); }
        return okj({});
      }
      return NS[ns].delete(full.toLowerCase()) ? okj({}) : new Response(JSON.stringify({ error: 'directory not found' }), { status: 404 });
    }
    case 'job/list': {
      // 真 rclone：同步调用也占一个作业号（X-Rclone-Jobid），问的那一刻它自己也在 runningIds 里
      const me = jobs.selfId ? ++jobs.selfId : 0;
      const run = jobs.runningIds.concat(me ? [me] : []);
      return new Response(JSON.stringify(Object.assign({ jobids: run.concat(jobs.finishedIds), executeId: 'x' },
        jobs.withRunning ? { runningIds: run, finishedIds: jobs.finishedIds } : {})), { status: 200, headers: me ? { 'x-rclone-jobid': String(me) } : {} });
    }
    case 'job/stop':
      if (stopFail.has(b.jobid)) return new Response(JSON.stringify({ error: 'boom' }), { status: 500 });
      if (!jobs.runningIds.includes(b.jobid)) return new Response(JSON.stringify({ error: 'job not found' }), { status: 500 });
      jobs.runningIds = jobs.runningIds.filter(x => x !== b.jobid); return okj({});
    case 'job/stopgroup': return okj({});
    case 'core/stats': return okj(stats);
  }
  return new Response('{"error":"nope"}', { status: 404 });
};
class KV { constructor() { this.m = new Map(); } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', CFG: new KV(), RC_DROPBOX_MORE: 'dropbox3:,dropbox4:' };
const call = async (p, b, key = 'k') => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': key }, body: JSON.stringify(b || {}) }), env);
  return [r.status, await r.json()];
};
const rcCalls = p => calls.filter(c => c[0] === 'rc' && c[1] === p);
const leak = s => [SECRET, RT, 'AT-team', 'AT-user', 'boss@example.com', 'me@example.com'].filter(x => s.includes(x));
const by = (j, r) => (j.dropboxes || []).find(x => x.remote === r) || {};

// ── 1. 只看：团队令牌（设好了成员）写进成员自己的文件夹；还没补 impersonate 的先补；个人号照旧 ──
let [s, j] = await call('dbxtest');
let d = by(j, 'dropbox:');
ok(s === 200 && j.dropboxes.length === 3 && d.ok === 1 && d.team === 1 && d.where === 'personal' && d.teamSpace === 1 && d.home === '/Boss'
   && d.path === '/Boss/auto' && d.auto === 'none' && d.member === 'bo***@example.com' && !d.test && !d.fixed, '团队令牌：写进个人文件夹 /Boss/auto（落点还没建）', d);
let d3 = by(j, 'dropbox3:');
ok(d3.ok === 1 && d3.team === 1 && d3.where === 'personal' && RC.dropbox3.impersonate === 'boss@example.com', '还没补 impersonate 的：先补上，再测', d3);
let d4 = by(j, 'dropbox4:');
ok(d4.ok === 1 && !d4.team && d4.where === 'personal' && d4.teamSpace === 0 && d4.home === '' && d4.path === '/auto' && d4.member === 'me***@example.com', '个人号：写进自己的 Dropbox', d4);
// [934] acct：账号的编号（片库的算法，这里独立写一遍）。同一位成员的两个远端是同一个号，个人号是另一个
const acctOf = a => 'dbx-' + createHash('sha1').update('acct|' + a).digest('hex').slice(0, 10);
ok(d.acct === acctOf('dbid:B') && d3.acct === d.acct && d4.acct === acctOf('dbid:U') && d4.acct !== d.acct, '每个目标都回账号的编号', [d.acct, d3.acct, d4.acct]);
ok(rcCalls('operations/mkdir').length === 0 && rcCalls('config/update').length === 1, '只看的时候不建文件夹，只补了 impersonate', rcCalls('config/update').map(c => c[2]));
ok(leak(JSON.stringify(j)).length === 0, '回包里没有令牌、密钥、完整邮箱', leak(JSON.stringify(j)));

// ── 2. 写入测试：真建一个，从团队空间的根目录看它在 /Boss/auto 底下，再删掉 ──
calls = [];
[s, j] = await call('dbxtest', { dst: 'dropbox:', write: 1 });
d = by(j, 'dropbox:');
ok(s === 200 && j.dropboxes.length === 1 && d.test && d.test.ok === 1 && d.test.personal === 1 && /^\/Boss\/auto\/\.cuven-check-[a-z0-9]+$/.test(d.test.path) && d.test.cleaned === 1,
   '写入测试：建在 /Boss/auto/.cuven-check-…，删掉了', d.test);
const mk = rcCalls('operations/mkdir')[0];
ok(mk && mk[2].fs === 'dropbox:' && /^auto\/\.cuven-check-/.test(mk[2].remote), 'rclone 建的路径不带开头的 /（成员自己的文件夹）', mk && mk[2]);
ok(![...NS.H1.keys()].some(k => k.includes('.cuven-check')) && NS.H1.has('/auto'), '测试文件夹删掉了，落点文件夹留着', [...NS.H1.keys()]);
ok(calls.some(c => c[0] === 'dbx' && c[1] === 'files/get_metadata' && c[2] === 'dbmid:BOSS' && c[3] === 'R1'), '从团队空间的根目录看过完整路径（Path-Root）');

// ── 3. root_namespace 指着团队空间的根目录：只看 = 报告；fix = 清掉，之后写进个人文件夹 ──
RC.dropbox.root_namespace = 'R1';
calls = [];
[s, j] = await call('dbxtest', { dst: 'dropbox:' });
d = by(j, 'dropbox:');
ok(d.ok === 1 && d.where === 'team' && d.path === '' && !d.fixed && RC.dropbox.root_namespace === 'R1' && rcCalls('config/update').length === 0, '指着团队空间：报告 where team，不 fix 不改', d);
ok(d.acct === acctOf('dbid:B'), '指着别处的也回编号', d.acct);
calls = [];
[s, j] = await call('dbxtest', { dst: 'dropbox:', fix: 1, write: 1 });
d = by(j, 'dropbox:');
const upd = rcCalls('config/update');
ok(d.ok === 1 && d.fixed === 1 && d.was === 'team' && d.where === 'personal' && d.path === '/Boss/auto' && RC.dropbox.root_namespace === ''
   && upd.length === 1 && Object.keys(upd[0][2].parameters).join() === 'root_namespace' && upd[0][2].opt.nonInteractive === true, 'fix：清掉 root_namespace', { d, upd: upd.map(c => c[2]) });
ok(rcCalls('fscache/clear').length === 1 && d.test && d.test.personal === 1 && /^\/Boss\/auto\//.test(d.test.path) && NS.R1.size === 0, '清了 rclone 的远端缓存，测试文件夹建在个人文件夹（团队空间根目录没东西）', d.test);
// 万一 rclone 还按团队空间写（老缓存）：测试能认出来
RC.dropbox.root_namespace = 'R1';
const f0 = globalThis.fetch;
globalThis.fetch = async (url, init) => {      // config/update 不生效
  if (new URL(url).pathname === '/config/update') return new Response('{}', { status: 200 });
  return f0(url, init);
};
[s, j] = await call('dbxtest', { dst: 'dropbox:', fix: 1, write: 1 });
d = by(j, 'dropbox:');
ok(d.test && d.test.ok === 1 && d.test.personal === 0 && /^\/auto\/\.cuven-check-/.test(d.test.path), 'rclone 其实还写进团队空间根目录：测试说不是个人文件夹，路径是 /auto/…', d.test);
globalThis.fetch = f0;
RC.dropbox.root_namespace = '';
for (const k of [...NS.R1.keys()]) NS.R1.delete(k);

// ── 4. 落点文件夹是团队 / 共享文件夹 ──
NS.H1.get('/auto').shared = 'S9';
[s, j] = await call('dbxtest', { dst: 'dropbox:', write: 1 });
d = by(j, 'dropbox:');
ok(d.ok === 1 && d.where === 'personal' && d.auto === 'shared' && d.test.ok === 1 && d.test.personal === 0, '落点是共享 / 团队文件夹：auto shared，测试不算个人文件夹', d);
NS.H1.get('/auto').shared = 'H1';           // 成员文件夹自己的 ID 不算
[s, j] = await call('dbxtest', { dst: 'dropbox:' });
ok(by(j, 'dropbox:').auto === 'personal', '共享 ID 就是成员文件夹自己的：照样是个人的', by(j, 'dropbox:'));
delete NS.H1.get('/auto').shared;

// ── 5. dst 不对、口令不对 ──
[s, j] = await call('dbxtest', { dst: 'dropbox2:' });
ok(s === 400, 'dst 不是 Dropbox 目标：400', j);
[s, j] = await call('dbxtest', {}, 'bad');
ok(s === 401, '口令不对：401', j);
[s, j] = await call('stopall', {}, 'bad');
ok(s === 401 && rcCalls('job/stop').length === 0, 'stopall 口令不对：401，什么都不停', j);

// ── 6. 全部停止：runningIds 新的先停；没了算停了；停不了的列出来 ──
jobs = { runningIds: [3, 10, 7, 12], finishedIds: [1, 2, 4], withRunning: true };
stopFail = new Set([7]);
calls = [];
[s, j] = await call('stopall');
ok(s === 200 && j.ok === 1 && JSON.stringify(j.stopped) === '[12,10,3]' && j.failed.length === 1 && j.failed[0].id === 7 && /boom/.test(j.failed[0].error) && j.more === 0,
   '全部停止：停了在跑的（新的先停），停不了的列出来', j);
ok(rcCalls('job/stop').map(c => c[2].jobid).sort((a, b) => b - a).join() === '12,10,7,3' && !rcCalls('job/stop').some(c => [1, 2, 4].includes(c[2].jobid)), '只停 runningIds，不碰跑完的', rcCalls('job/stop').map(c => c[2].jobid));
stopFail = new Set();
// 列出来以后、停之前它自己跑完了（rclone 回 job not found）：算停了
jobs = { runningIds: [20], finishedIds: [], withRunning: true };
const f1 = globalThis.fetch;
globalThis.fetch = async (url, init) => {
  if (new URL(url).pathname === '/job/stop') jobs.runningIds = [];
  return f1(url, init);
};
[s, j] = await call('stopall');
ok(s === 200 && JSON.stringify(j.stopped) === '[20]' && j.failed.length === 0, '停之前自己跑完了：算停了', j);
globalThis.fetch = f1;
// 超过一次的上限：回 more，再叫一次停完
jobs = { runningIds: Array.from({ length: 45 }, (_, i) => i + 100), finishedIds: [], withRunning: true };
calls = [];
[s, j] = await call('stopall');
ok(s === 200 && j.stopped.length === 30 && j.more === 1 && j.stopped[0] === 144 && rcCalls('job/stop').length === 30, '一次最多 30 个，多了回 more', { n: j.stopped.length, more: j.more });
[s, j] = await call('stopall');
ok(s === 200 && j.stopped.length === 15 && j.more === 0 && jobs.runningIds.length === 0, '再叫一次停完', { n: j.stopped.length, more: j.more });
// 自己这次的 job/list 也在 runningIds 里（按 X-Rclone-Jobid 跳过）；/api/link/stats 也不把它当成在跑的作业
jobs = { runningIds: [30, 31], finishedIds: [], withRunning: true, selfId: 900 };
calls = [];
[s, j] = await call('stopall');
ok(s === 200 && JSON.stringify(j.stopped) === '[31,30]' && !rcCalls('job/stop').some(c => c[2].jobid > 900), '自己这次的 job/list 不算、不停', j);
jobs = { runningIds: [40], finishedIds: [1], withRunning: true, selfId: 950 };
[s, j] = await call('stats');
ok(s === 200 && JSON.stringify(j.jobs.runningIds) === '[40]' && j.jobs.jobids.includes(951), 'stats：runningIds 去掉问的这一次自己，jobids 照旧', j.jobs);
// 老 rclone（没有 runningIds）：按正在传的文件所属的组停
jobs = { runningIds: [5, 6], finishedIds: [], withRunning: false };
stats = { transferring: [{ name: 'a.mkv', group: 'job/5' }, { name: 'b.mkv', group: 'tjb/x' }, { name: 'c.mkv', group: 'tjb/x' }] };
calls = [];
[s, j] = await call('stopall');
ok(s === 200 && j.partial === 1 && JSON.stringify(j.groups) === '["job/5","tjb/x"]' && rcCalls('job/stopgroup').length === 2 && rcCalls('job/stop').length === 0,
   '老 rclone：一组一个 job/stopgroup，回 partial', j);
// VPS 连不上：回错误，不假装停了
const f2 = globalThis.fetch;
globalThis.fetch = async (url, init) => {
  if (new URL(url).hostname !== 'api.dropboxapi.com') throw new Error('connect ECONNREFUSED');
  return f2(url, init);
};
[s, j] = await call('stopall');
ok(s >= 500 && j.error && !j.stopped, 'VPS 连不上：回错误', { s, j });
globalThis.fetch = f2;

console.log(fail ? `✗ 落点和全部停止 ${pass} 项通过，${fail} 项失败` : `✓ 落点和全部停止 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
