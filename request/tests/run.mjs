// 请求添加 Worker 回归测试：node request/tests/run.mjs
// 不需要网络：D1 用 node:sqlite 的内存库模拟；影片库 / 传输 / PikPak / TMDB 分季 / 账户核对全部在这里模拟。
// 时钟是假的（Date.now 可拨），定时任务一轮一轮手动跑。
// 2.9：整套跑两遍 —— 先照默认开着「智能凑批」跑，最后再开一个子进程（TJ_SMART=0）把智能凑批关掉、从头再跑一遍：
// 关了就该和 2.8 一模一样，2.8 以前的每一条检查都照原样过（只有几条结果因为智能凑批本来就该变的，开着时换成 2.9 的检查，旁边写着为什么）。
import { DatabaseSync } from 'node:sqlite';
import { spawn } from 'node:child_process';
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';

const HERE = path.dirname(fileURLToPath(import.meta.url));
/** 2.9：这一遍智能凑批开没开（子进程那一遍 TJ_SMART=0 = 关了，2.8 的样子） */
const SMART = process.env.TJ_SMART !== '0';
let pass = 0, failN = 0;
/* 3.5：子进程一开头就开，和这一遍同时跑（关了智能凑批的一遍、没人看的时候的两样），最后一起收 */
const child = (args, env) => new Promise(res => { const p = spawn(process.execPath, args, { env: { ...process.env, ...env } }); let o = '', e = ''; p.stdout.on('data', x => { o += x; }); p.stderr.on('data', x => { e += x; }); p.on('close', () => res({ stdout: o, stderr: e })); });
const KIDS = process.env.TJ_SMART ? null : [child([fileURLToPath(import.meta.url)], { TJ_SMART: '0' }), ...['cases', 'soak', 'slow'].map(x => child([path.join(HERE, 'unattended.mjs'), x], {}))];
const ok = (cond, name, extra) => { if (cond) pass++; else { failN++; console.log('✗', name, extra !== undefined ? JSON.stringify(extra) : ''); } };

/* ── 假时钟 ── */
const realNow = Date.now;
let OFF = 0;
Date.now = () => realNow() + OFF;
const advance = (ms) => { OFF += ms; };

/* ── D1 ── */
/** 线上的 D1：LIKE / GLOB 一个模式最多 50 个字节，超了就报错（本地的 SQLite 是 5 万）。照线上的来：3.5.15 有一句写长了，本地全过、线上每次都停在那儿 */
const d1Like = (sql) => { for (const m of String(sql).matchAll(/\b(?:LIKE|GLOB)\s+'((?:[^']|'')*)'/gi)) if (Buffer.byteLength(m[1]) > 50) throw new Error('D1_ERROR: LIKE or GLOB pattern too complex: SQLITE_ERROR'); };
class D1 {
  constructor(){ this.db = new DatabaseSync(':memory:'); }
  prepare(sql){
    const db = this.db; d1Like(sql);
    const st = { args: [],
      bind(...a){ st.args = a; return st; },
      async first(){ return db.prepare(sql).get(...st.args) ?? null; },
      async all(){ return { results: db.prepare(sql).all(...st.args) }; },
      async run(){ const r = db.prepare(sql).run(...st.args); return { meta: { changes: Number(r.changes), last_row_id: Number(r.lastInsertRowid) } }; },
    };
    return st;
  }
  async batch(list){ const out = []; for (const s of list) out.push(await s.run()); return out; }
}

/* ── 模拟的外部世界 ── */
const PEOPLE = ['u_Carol0000001', 'u_alice00001', 'u_bob0000001', 'u_ming000001'];
const W = {
  files: new Map(),          // PikPak 文件：id → { id, name, kind, parent_id, size, phase, trashed }
  tasks: new Map(),          // PikPak 云下载任务：id → { id, phase, progress, file_id, file_name }
  seq: 1,
  versions: {},              // 'movie:550' / 'tv:1399:2' → items
  push: [],                  // 影片库收到的推送
  tf: [],                    // 传输收到的调用
  check: [],                 // 传输 check 依次回什么
  job: {},                   // jobid → { finished, success, bytes, total }
  exists: new Set(),         // dropbox:auto 下面有什么
  verifyOK: true,
  pkCalls: [],
  signins: 0,
  catalog: { movie: [], tv: [] },
  aired: { '1399:2': { total: 6, aired: 4 } },
  lib: { mode: 404, seen: new Set() },   // 片库（Stream Worker）：404 = 老版本没有 /api/auto/sync；'on' / 'off' / 'down'
                                         //   lib.tvSub：v25.4 起回包带它读的剧集区（字符串）；没有这一项 = 更老的版本，回包里没有 tvSub
  sync: [],                  // 片库收到的 /api/auto/sync
  acct: {},                  // 账户服务里的人：编号 → 'active' / 'paused'（没列的 = 没有这个人；PEOPLE 里的一直在）
  renames: [],               // PikPak 上的改名（加追踪码）
  /* 2.6 批量 */
  caps: null,                // 传输 Worker ping 回的 caps（null = 909，没有 caps）
  tvName: 'ram2',            // 传输 Worker 的 AUTO_TV_DIR
  nofilter: false,           // batch-copy 回 409 nofilter
  batchJobs: [],             // batch-copy 依次给的作业号
  batchCalls: [],            // 真开了的 batch-copy（不算 reused）
  batchRun: {},              // key → 作业号
  bverify: [], bpurge: [],   // batch-verify / batch-purge 收到的
  vbad: new Map(),           // 'sub/名字' → 还要对不上几次（batch-verify）
  copyWhileBatch: 0,         // 有批量作业在跑时开了单个 copy（不该有）
  existsTv: new Set(),       // dropbox:auto/ram2 下面有什么
  mkdirs: [],                // 影片库收到的 do=mkdir
  lbCalls: 0,
  fileGetDown: 0,            // PikPak 读单个文件（GET /drive/v1/files/<id>）接下来几次回 500
  /* 2.7 */
  quota: null,               // 3.4：/vip/v1/quantity/list 回什么（null = 404）
  about: null,               // 3.4：/drive/v1/about 的 quota
  over: '',                  // 3.4：PikPak 本月下载流量用完：对单个文件的详情回这个错（文件夹、列表、挪、改名照常）
  hook: null,                // (url, method, body) → 回一个 Response 就用它，不回就照常模拟（中途掐一下、拨时钟、模拟有人跟上）
  batchJobless: false,       // batch-copy：这一批在跑、作业号没找到 → { jobid: 0, reused, running: 1 }（910）
  renameDone: false,         // rename：上一次其实改完了 → { name, sub, jobid, done: 1 }（910）
  /* 2.8（影片库 v7.2、传输 911） */
  pushSeq: [],               // /api/pikpush 接下来几次怎么回：'unsure'（建成了、回 unsure）/ 'lost'（建成了、回包路上断了）/ 'busy'（409 + Retry-After）/
                             //   'gone'（404 文件夹不在了）/ 'forum'（stop + forum: 1）/ 'auth'（503 PikPak 登录不上）；空 = 照常建
                             //   2.8 复查：'pk502'（502 + pk，没建）/ 'bad'（ok: 0 推不了）/ 'empty' / 'bodyerr' / 'cut'（建成了，200 的回包是空的 / 断了 / 半截）/
                             //   'crash'（建成了，500 没有 pk）/ 'othertid'（建成了，200 可回包里只有别的 tid 的结果）
  pushRec: {},               // 影片库记着的推送（parent:tid → 任务）：带 check 的先按它认领（adopted）
  pushNew: 0,                // 影片库真建了几个云下载任务
  busyWait: 7,               // 409 的 Retry-After（秒）
  orgLeft: [],               // organize 接下来几次回的 left（911）；空 = 不回 left（910 以前）
  copyOpen: {},              // 单项 copy 每一项最近开的作业号（911 的 retry: 1 按它接上）
  copyLost: 0,               // 单项 copy 接下来几次：那边开了，回包丢了（502）
};
const pkFolderWith = (name, children, parent = 'AUTO') => {
  const id = 'F' + (W.seq++);
  W.files.set(id, { id, name, kind: 'drive#folder', parent_id: parent, size: '0', phase: 'PHASE_TYPE_RUNNING', trashed: false });
  for (const [n, size] of children){
    const fid = 'f' + (W.seq++);
    W.files.set(fid, { id: fid, name: n, kind: 'drive#file', parent_id: id, size: String(size), phase: 'PHASE_TYPE_COMPLETE', trashed: false });
  }
  return id;
};
W.files.set('AUTO', { id: 'AUTO', name: 'auto', kind: 'drive#folder', parent_id: '', size: '0', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
/* 推送一个 tid 时 PikPak 上落成什么：电影是带垃圾的文件夹，剧集是整季文件夹 */
const LAYOUT = {
  1: () => ['Fight.Club.1999.2160p.Remux', [['Fight.Club.1999.2160p.mkv', 60e9], ['sample.mkv', 2e8], ['最新地址.txt', 100]]],
  2: () => ['Fight.Club.1999.1080p.BluRay', [['Fight.Club.1999.1080p.mkv', 12e9], ['Fight.Club.sample.mkv', 1e8], ['www.ads.url', 50]]],
  10: () => ['权力的游戏.第2季[全4集].Game.of.Thrones.S02.2160p', [['S02E01.mkv', 5e9], ['S02E02.mkv', 5e9]]],
  11: () => ['Game.of.Thrones.S02.1080p.WEB-DL', [['S02E01.mkv', 2e9], ['S02E02.mkv', 2e9], ['S02E03.mkv', 2e9], ['S02E04.mkv', 2e9]]],
  30: () => ['Heat.1995.1080p.BluRay', [['Heat.1995.1080p.mkv', 9e9]]],
  31: () => ['Ronin.1998.1080p.BluRay', [['Ronin.1998.1080p.mkv', 8e9]]],
  32: () => ['Collateral.2004.1080p.BluRay', [['Collateral.2004.1080p.mkv', 8e9]]],
};
const finishTask = (taskId) => {
  const t = W.tasks.get(taskId);
  W.tasks.delete(taskId);
  const f = W.files.get(t.file_id); if (f) f.phase = 'PHASE_TYPE_COMPLETE';
};

const J = (o, status = 200) => new Response(JSON.stringify(o), { status, headers: { 'content-type': 'application/json' } });
globalThis.fetch = async (url, init = {}) => {
  const u = new URL(url), p = u.pathname, m = (init.method || 'GET').toUpperCase();
  const body = init.body ? JSON.parse(init.body) : null;
  const H = init.headers || {};
  if (W.hook){ const h = await W.hook(u, m, body); if (h) return h; }
  /* 影片库 */
  if (u.host === 'lb.cuven.us'){
    if (H['x-gate'] !== 'gate') return J({ error: '口令不正确' }, 401);
    W.lbCalls++;
    if (p === '/api/link/versions'){
      const src = u.searchParams.get('src'), id = u.searchParams.get('id'), season = u.searchParams.get('season');
      const key = src + ':' + id + (src === 'tv' ? ':' + (season || 2) : '');
      const items = W.versions[key];
      if (!items) return J({ error: '索引里没有这部影片' }, 404);
      return J({ id: +id, src, title: src === 'tv' ? '权力的游戏' : '搏击俱乐部', original: 'X', year: src === 'tv' ? '2011' : '1999', poster: '/p.jpg',
                 own: 0, seasons: src === 'tv' ? [1, 2] : [], season: src === 'tv' ? +(season || 2) : 0, items,
                 ...(W.fit ? { fit: 1, ...((W.fit[key] || []).length ? { skipped: W.fit[key] } : {}) } : {}) });      // v7.7 起：认错的帖子在 skipped 里
    }
    if (p === '/api/pikpush'){
      const it = body.items[0];
      const chk = !!(it.check || body.check);
      W.push.push({ src: u.searchParams.get('src'), parent: body.parent, tid: it.tid, t: it.t || '', check: chk ? 1 : 0, btih: it.btih || '', deadlineMs: body.deadlineMs });
      if (W.pushStop){ return J({ items: [{ tid: it.tid, ok: 0, retry: 1, held: 1 }], ok: 0, stop: W.pushStop }); }
      /* v7.2 的几种回法 */
      const mode = W.pushSeq.length ? W.pushSeq.shift() : '';
      if (mode === 'busy') return new Response(JSON.stringify({ error: '另一个源正在用，稍后再试', kind: 'busy', busy: 1, wait: W.busyWait }),
                                               { status: 409, headers: { 'content-type': 'application/json', 'retry-after': String(W.busyWait) } });
      if (mode === 'gone') return J({ items: [{ tid: it.tid, ok: 0, retry: 1, held: 1 }], ok: 0, stop: '目标文件夹不在了（可能被删了），换一个文件夹', gone: 1,
                                      error: '目标文件夹不在了（可能被删了），换一个文件夹', pk: 1 }, 404);
      if (mode === 'forum') return J({ items: [{ tid: it.tid, ok: 0, retry: 1, held: 1 }], ok: 0, stop: '论坛：登录失败（要验证码）', forum: 1 });
      if (mode === 'auth') return J({ error: 'PikPak 登录冷却中，稍后再试', pk: 1, conf: 0, auth: 1, captcha: 0, gone: 0 }, 503);
      /* 2.8 复查：502 + pk（v7.2 pkResp：PikPak 那头连不上，只会在一开头登录那一下，任务还没建）；ok: 0（不是 retry，这一部推不了） */
      if (mode === 'pk502') return J({ error: '连不上 PikPak：timeout', pk: 1, conf: 0, auth: 0, captcha: 0, gone: 0 }, 502);
      if (mode === 'bad') return J({ items: [{ tid: it.tid, ok: 0, err: '该帖没有种子附件，也没有磁力链接' }], ok: 0, stop: '' });
      /* 带 check：先在「任务列表」里找（影片库按 info hash 找；这里按 parent:tid），任务还在就认领 */
      const rec = W.pushRec[body.parent + ':' + it.tid];
      if (chk && rec && W.tasks.has(rec.task))
        return J({ items: [{ tid: it.tid, ok: 1, adopted: 1, task: rec.task, name: rec.name, file: rec.file, fileName: rec.name, btih: 'bt' + it.tid }], ok: 1, stop: '' });
      const [name, children] = (LAYOUT[it.tid] || (() => ['Movie.' + it.tid + '.1080p.BluRay', [['Movie.' + it.tid + '.1080p.mkv', 5e9]]]))();
      const fid = pkFolderWith(name, children, body.parent || 'AUTO');
      const task = 'T' + (W.seq++);
      W.tasks.set(task, { id: task, phase: 'PHASE_TYPE_RUNNING', progress: 0, file_id: fid, file_name: name });
      W.pushRec[body.parent + ':' + it.tid] = { task, file: fid, name }; W.pushNew++;
      if (mode === 'unsure') return J({ items: [{ tid: it.tid, ok: 0, retry: 1, soft: 1, unsure: 1, btih: 'bt' + it.tid, err: 'PikPak 超时' }], ok: 0, stop: '' });
      if (mode === 'lost') throw new TypeError('fetch failed');          // 建成了，回包路上断了（这边看到的是连不上 / 超时）
      /* 2.8 复查：建成了，回 200，可回包是空的 / 读到一半断了 / 半截 JSON；建成了以后影片库自己出了事（500，没有 pk） */
      if (mode === 'empty') return new Response('', { status: 200, headers: { 'content-type': 'application/json' } });
      if (mode === 'bodyerr') return new Response(new ReadableStream({ start(c){ c.error(new Error('stream reset')); } }), { status: 200, headers: { 'content-type': 'application/json' } });
      if (mode === 'cut') return new Response('{"items":[{"tid":' + it.tid + ',"ok":1,"task":"', { status: 200, headers: { 'content-type': 'application/json' } });
      if (mode === 'crash') return J({ error: 'Worker threw exception' }, 500);
      if (mode === 'othertid') return J({ items: [{ tid: it.tid + 1000, ok: 1, task: 'TX', name: 'other', file: 'FX', fileName: 'other' }], ok: 1, stop: '' });
      return J({ items: [{ tid: it.tid, ok: 1, task, name, file: fid, fileName: name }], ok: 1, stop: '' });
    }
    if (p === '/api/pikpak'){
      const act = u.searchParams.get('do');
      const parent = u.searchParams.get('parent') || '';
      if (act === 'ls' && !parent) return J({ parent: '', folders: [{ id: 'AUTO', name: 'auto' }, { id: 'X', name: 'other' }] });
      if (act === 'ls') return J({ parent, folders: [...W.files.values()].filter(f => f.parent_id === parent && f.kind === 'drive#folder' && !f.trashed).map(f => ({ id: f.id, name: f.name })) });
      if (act === 'mkdir'){
        W.mkdirs.push(body);
        const id = 'D' + (W.seq++);
        W.files.set(id, { id, name: body.name, kind: 'drive#folder', parent_id: body.parent, size: '0', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
        return J({ id, name: body.name });
      }
      if (act === 'status') return J({ on: 1, ok: 1, user: 'pk***@x.com' });
    }
    if (p === '/api/catalog'){
      const src = u.searchParams.get('src');
      W.lastCatalogQ = u.searchParams;
      return J({ total: W.catalog[src].length, hidden: 0, page: 1, pages: 1, items: W.catalog[src], src });
    }
    return J({ error: 'lb 404 ' + p }, 404);
  }
  /* 传输 */
  if (u.host === 'transfer.cuven.us'){
    if (H['x-cuven-link'] !== 'link') return J({ error: '口令不对' }, 401);
    const op = p.replace('/api/link/', '');
    W.tf.push([op, body]);
    if (W.tfDown > 0){ W.tfDown--; return J({ error: 'HTTP 523 · Cloudflare 连不上 VPS（已自动重试 2 次）' }, 502); }
    const jobOf = (id) => W.job[id] || { finished: true, success: true, bytes: 1, total: 1 };
    const keyOf = (x) => (x.sub ? x.sub + '/' : '') + x.item;
    const batchBusy = () => Object.values(W.batchRun).some(id => W.job[id] && W.job[id].finished === false);
    switch (op){
      case 'ping': return J({ ok: 1, version: 'v1.68', core: 'test', ...(W.caps ? { caps: W.caps, tv: W.tvName } : {}), ...(W.dsts ? { dsts: W.dsts } : {}) });
      case 'about': W.abouts = (W.abouts || 0) + 1; return J({ dropboxes: W.space || [] });
      case 'organize': {
        /* 911：一次最多删 40 个，没删完的回 left */
        const left = W.orgLeft.length ? W.orgLeft.shift() : null;
        return J({ files: 3, deleted: ['ad.txt'], failed: [], ...(left != null ? { left } : {}) });
      }
      case 'check': return J(W.check.shift() || { k: 'ok', total: 4, vids: 4, have: [1, 2, 3, 4], miss: [], ongoing: false });
      case 'rename': {
        /* 910：sub = 现在在哪个区，to = 改完放哪个区（剧集区的文件夹在 /auto/ram2 下面） */
        const area = body.sub ? ([...W.files.values()].find(f => f.parent_id === 'AUTO' && f.name === body.sub && f.kind === 'drive#folder') || {}).id : 'AUTO';
        const name = /^Show\./.test(body.dir) ? body.dir.replace('.WEB-DL', '.[Full-4]-Cuven®') : 'Game.of.Thrones.S02.1080p.[Full-4]-Cuven®';
        const dir = [...W.files.values()].find(f => f.parent_id === area && f.name === body.dir && !f.trashed);
        if (dir) dir.name = name;            // rclone 在 PikPak 上把文件夹改了名
        if (W.renameDone) return J({ name, jobid: 79, done: 1, sub: body.to || '' });
        return J({ name, jobid: 77, ...(body.sub ? { sub: body.to || '' } : {}) });
      }
      case 'copy': {
        if (batchBusy()) W.copyWhileBatch++;
        /* 911 retry: 1：这一项最近开的那个作业还在跑就接上（reused），不开第二个 */
        const key = keyOf(body);
        if (body.retry){ const o = W.copyOpen[key]; if (o && W.job[o] && W.job[o].finished === false) return J({ jobid: o, reused: true, from: body.from || 'webdav' }); }
        const jobid = (W.copyJobs || []).shift() || 88;
        W.copyOpen[key] = jobid;
        if (W.copyLost > 0){ W.copyLost--; return J({ error: 'HTTP 520 · 连接中途断了（已经发出去了，不重试）' }, 502); }
        return J({ jobid });
      }
      case 'batch-copy': {
        if (!(W.caps || []).includes('batch')) return J({ error: 'item 不对' }, 400);      // 909：不认识的接口落到单条校验
        if (W.nofilter) return J({ error: '试列时列出了不在这一批里的东西：rclone 不认筛选规则', nofilter: 1 }, 409);
        const items = body.items || [];
        if (!items.length || items.length > 16) return J({ error: '一批 1–16 个' }, 400);
        const run = W.batchRun[body.key];
        if (run && W.job[run] && W.job[run].finished === false)
          return J(W.batchJobless ? { jobid: 0, reused: true, group: 'tjb/' + body.key, running: 1 } : { jobid: run, reused: true });
        const jobid = W.batchJobs.shift() || (4000 + W.batchCalls.length + 1);
        W.batchCalls.push(body); W.batchRun[body.key] = jobid;
        return J({ jobid, total: items.length * 1e9, files: items.reduce((s, x) => s + (x.kind === 'dir' ? 4 : 1), 0),
                   items: Object.fromEntries(items.map(x => [keyOf(x), { count: x.kind === 'dir' ? 4 : 1, bytes: 1e9 }])) });
      }
      case 'batch-verify': {
        W.bverify.push(body);
        const results = {};
        for (const x of body.items){
          const k = keyOf(x), bad = (W.vbad.get(k) || 0) > 0;
          if (bad) W.vbad.set(k, W.vbad.get(k) - 1);
          results[k] = bad ? { ok: 0, src: { count: 4, bytes: 9 }, dst: { count: 3, bytes: 7 }, missing: ['E04.mkv'], missingCount: 1, differ: [], differCount: 0, extra: 0 }
                           : { ok: 1, src: { count: 4, bytes: 9 }, dst: { count: 4, bytes: 9 }, missing: [], missingCount: 0, differ: [], differCount: 0, extra: 0 };
        }
        return J({ results });
      }
      case 'batch-purge': {
        if (body.items.length > 8) return J({ error: '一次最多 8 个' }, 400);
        W.bpurge.push(body);
        for (const x of body.items) (x.sub ? W.existsTv : W.exists).add(x.item);
        return J({ results: Object.fromEntries(body.items.map(x => [keyOf(x), { ok: 1 }])) });
      }
      case 'job': return J({ error: '', speed: 2097152, ...jobOf(body.jobid) });
      case 'jobs': return J({ jobs: Object.fromEntries(body.ids.map(id => [id, { error: '', speed: 1, ...jobOf(id) }])) });
      case 'stop':
        if (!body.jobid && (!body.group || W.stopOld)) return J({ error: '缺 jobid' }, 400);
        if (W.stopDown && W.stopDown(body.jobid || body.group)) return J({ error: '连不上 VPS' }, 503);      // 3.5.7
        (W.stopped = W.stopped || []).push(body.jobid || body.group); return J({ ok: 1 });
      case 'pikpak-probe': return J(W.probe ? W.probe(body) : { ok: 1, bytes: 2097152 });   // 3.3.11（传输 920）
      case 'verify': {
        if (W.verifyDown){ W.verifyDown--; return J({ error: '核对时列 Dropbox 那边失败：HTTP 524', side: 'dst' }, 502); }
        const good = W.verifySeq && W.verifySeq.length ? W.verifySeq.shift() : W.verifyOK;
        if (W.verifyNone && W.verifyNone.has(body.item)) return J({ ok: 0, src: { count: 1, bytes: 9 }, dst: { count: 0, bytes: 0 }, missing: [body.item], missingCount: 1, differ: [], differCount: 0, extra: 0 });
        return J(good
          ? { ok: 1, src: { count: 2, bytes: 9 }, dst: { count: 3, bytes: 10 }, missing: [], missingCount: 0, differ: [], differCount: 0, extra: 1 }
          : { ok: 0, src: { count: 2, bytes: 9 }, dst: { count: 1, bytes: 4 }, missing: ['E02.mkv'], missingCount: 1, differ: [], differCount: 0, extra: 0 });
      }
      case 'purge': (body.sub ? W.existsTv : W.exists).add(body.item); return J({ ok: 1 });
      case 'drop': (W.drops = W.drops || []).push(body); return J({ ok: 1 });
      case 'exists': return Array.isArray(body.items)
        ? J({ exists: Object.fromEntries(body.items.map(n => [n, W.exists.has(n) ? 1 : 0])),
              ...(Array.isArray(body.tv) && body.tv.length ? { tv: Object.fromEntries(body.tv.map(n => [n, W.existsTv.has(n) ? 1 : 0])) } : {}) })
        : J({ exists: (body.sub ? W.existsTv : W.exists).has(body.item) ? 1 : 0 });
    }
    return J({ error: 'tf 404' }, 404);
  }
  /* 片库：重看一眼 /auto，回这几个名字收录了没有 */
  if (u.host === 'stream.cuven.online' && p === '/api/auto/sync'){
    const items = u.searchParams.getAll('item');
    W.sync.push({ items, codes: u.searchParams.getAll('code'), tmdbs: u.searchParams.getAll('tmdb'), tv: u.searchParams.get('tv') === '1', key: H['x-sync-key'] || '' });
    if (W.lib.mode === 404) return J({ error: 'Not found', path: p }, 404);
    if (W.lib.mode === 'down') return J({ error: 'Internal error' }, 500);
    if (W.lib.mode === 'off') return J({ ok: false, off: 1 });
    const codes = u.searchParams.getAll('code'), tmdbs = u.searchParams.getAll('tmdb');
    const where = Object.fromEntries(codes.filter(k => W.lib.where && W.lib.where[k]).map(k => [k, W.lib.where[k]]));
    const found = Object.fromEntries(tmdbs.filter(k => W.lib.found && W.lib.found[k]).map(k => [k, W.lib.found[k]]));
    return J({ ok: true, root: '/auto', movies: W.lib.seen.size, has: Object.fromEntries(items.map(n => [n, W.lib.seen.has(n)])), where, found,
               ...(typeof W.lib.tvSub === 'string' ? { tvSub: W.lib.tvSub } : {}), ...(W.lib.stale ? { stale: 1 } : {}) });
  }
  /* TMDB 分季 */
  if (u.host === 'stream.cuven.online' && p === '/api/tmdb/season'){
    const a = W.aired[u.searchParams.get('id') + ':' + u.searchParams.get('season')] || { total: 0, aired: 0 };
    const eps = [];
    for (let i = 1; i <= a.total; i++) eps.push({ ep: i, air_date: i <= a.aired ? '2020-01-0' + i : '2999-01-01' });
    return J({ episodes: eps });
  }
  /* 账户（新：security.cuven.us 认账户编号；老：check.cuven.us 认用户名） */
  if (u.host === 'security.cuven.us'){
    const m2 = p.match(/^\/v1\/users\/([^/]+)\/exists$/);
    const a = m2 && W.acct[decodeURIComponent(m2[1])];       // 3.5.14：停用的回 known（后台 v132 起）
    return J({ exists: a === 'active' || !!m2 && PEOPLE.includes(decodeURIComponent(m2[1])), ...(a ? { known: true } : {}) });
  }
  if (u.host === 'check.cuven.us'){
    const name = decodeURIComponent(p.replace('/check/', ''));
    return J(name === 'laowang' ? { exists: true, data: { username: name } } : { exists: false });
  }
  /* PikPak */
  if (u.host === 'user.mypikpak.com'){
    if (p === '/v1/shield/captcha/init') return J({ captcha_token: 'ct' });
    if (p === '/v1/auth/signin'){ W.signins++; return body.password === 'pkpass' ? J({ access_token: 'AT', refresh_token: 'RT', sub: 'S', expires_in: 7200 }) : J({ error: 'invalid_account_or_password' }, 400); }
    if (p === '/v1/auth/token'){ W.refreshes = (W.refreshes || 0) + 1; return J({ access_token: 'AT2', refresh_token: 'RT', expires_in: 7200 }); }
  }
  if (u.host === 'api-drive.mypikpak.com'){
    if (!String(H.authorization || '').startsWith('Bearer AT')) return J({ error: 'unauthenticated', error_code: 16 }, 401);
    W.pkCalls.push(m + ' ' + p);
    if (p === '/drive/v1/about') return J({ quota: W.about || { limit: '6597069766656', usage: '1099511627776' } });
    if (p === '/vip/v1/quantity/list') return W.quota ? J(W.quota) : J({ error: 'not_found', error_code: 5 }, 404);
    if (p === '/drive/v1/tasks' && m === 'GET') return J({ tasks: [...W.tasks.values()], next_page_token: '' });
    if (p === '/drive/v1/tasks' && m === 'DELETE'){
      for (const id of u.searchParams.getAll('task_ids')){
        const t = W.tasks.get(id); W.tasks.delete(id);
        if (t && u.searchParams.get('delete_files') === 'true'){ const f = W.files.get(t.file_id); if (f) f.trashed = true; }
      }
      return J({});
    }
    if (p.startsWith('/drive/v1/files/')){
      const f = W.files.get(decodeURIComponent(p.slice('/drive/v1/files/'.length)));
      if (m === 'GET' && W.fileGetDown > 0){ W.fileGetDown--; return J({ error: 'internal_error', error_code: 500 }, 500); }
      if (f && m === 'PATCH'){ W.renames.push([f.name, body.name]); if (W.renameDeny) return J({ error: 'permission_denied', error_code: 7 }, 403); f.name = body.name; }
      if (f && m === 'GET' && W.over && f.kind !== 'drive#folder') return J({ error: 'monthly_download_size_exceeded', error_code: 3, error_description: W.over }, 400);
      return f ? J(f) : J({ error: 'file_not_found', error_code: 3 }, 404);
    }
    if (p === '/drive/v1/files' && m === 'GET'){
      const parent = u.searchParams.get('parent_id');
      return J({ files: [...W.files.values()].filter(f => f.parent_id === parent && !f.trashed), next_page_token: '' });
    }
    if (p === '/drive/v1/files:batchMove'){ for (const id of body.ids) W.files.get(id).parent_id = body.to.parent_id; return J({}); }
    if (p === '/drive/v1/files:batchTrash'){ for (const id of body.ids){ const f = W.files.get(id); if (f) f.trashed = true; } return J({}); }
  }
  throw new Error('unexpected fetch ' + m + ' ' + url);
};

const env = { DB: new D1(), ADMIN_KEY: 'admin-secret', LB_GATE: 'gate', LINK_KEY: 'link' };
/* 用户实测：D1 库是共用的，里面原来就有别人的 kv（没有 exp 列）、log（列也不一样）——
   v1.0 的 CREATE TABLE IF NOT EXISTS 跳过它们，一查就是 no such column: exp。
   现在表名带 tj_ 前缀，别人的表一点不碰；tj_kv 万一是缺列的老样子，自己补上 */
env.DB.db.exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)");
env.DB.db.exec("INSERT INTO kv (k, v) VALUES ('theirs', 'keep me')");
env.DB.db.exec("CREATE TABLE log (id INTEGER PRIMARY KEY, line TEXT)");
env.DB.db.exec("CREATE TABLE tj_kv (k TEXT PRIMARY KEY, v TEXT)");
const worker = (await import(pathToFileURL(process.env.TJ_WORKER || path.join(HERE, '..', 'worker.js')).href)).default;
const call = async (method, p, { body, user, admin, headers } = {}) => {
  const h = { 'content-type': 'application/json', ...headers };
  if (user) h['x-cuven-user'] = encodeURIComponent(user);
  if (admin) h['x-admin-key'] = admin === true ? env.ADMIN_KEY : admin;
  const r = await worker.fetch(new Request('https://tj.cuven.us' + p, { method, headers: h, body: body ? JSON.stringify(body) : undefined }), env, { waitUntil(){} });
  const txt = await r.text();
  let j; try { j = JSON.parse(txt); } catch { j = txt; }
  return [r.status, j];
};
/* OVERS：每一轮 tick:last 的 over（2.6：这一轮有几个子请求被预算挡回去），给「从开批到就绪没有一轮被掐」那样的检查用 */
const OVERS = [];
const tick = async () => {
  advance(3 * 60000 + 6000); let pr; await worker.scheduled({}, env, { waitUntil(p){ pr = p; } }); await pr;
  const v = env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'tick:last'").get();
  OVERS.push(v ? JSON.parse(v.v).over || 0 : 0);
};
const mine = async (user = 'u_alice00001') => (await call('GET', '/app/requests', { user }))[1].items;
const one = async (id) => (await call('GET', '/admin/api/state', { admin: true }))[1].reqs.find(r => r.id === id);

/* ── 面板口令、设置、PikPak 密码加密 ── */
{
  const [s1] = await call('GET', '/admin/api/state', { admin: 'wrong' });
  ok(s1 === 401, '面板：错口令 401');
  // 前面几段测的是「等工作人员发行」那条老路：先关掉「抵达 /auto 自动通过」，到 v2.2 那一段再打开。
  // 2.6 以前的几段测的都是一部一部传的那条路：关掉批量传输（batch:false），限额用 2.5 的默认值（5 / 30），到 2.6 那几段再打开
  // 2.9：smart = 这一遍智能凑批开不开（之后各段的 cfg 都不碰它，2.9 那一段自己开关、用完放回来）
  const [s2, st] = await call('POST', '/admin/api/cfg', { admin: true, body: { pkUser: 'pk@x.com', pkPass: 'pkpass', grp: 'Cuven®', autoReady: false,
    batch: false, userCap: 5, globalCap: 30, smart: SMART } });
  ok(s2 === 200 && st.cfg.pkSet && st.cfg.pkUser === 'pk***@x.com', '面板：保存 PikPak 账号（只回打码的）', st.cfg);
  const raw = env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'cfg'").get().v;
  ok(!raw.includes('pkpass') && raw.includes('pkPassEnc'), 'D1 里的 PikPak 密码是加密的');
  const [, pk] = await call('POST', '/admin/api/pk', { admin: true, body: {} });
  ok(pk.ok === 1 && pk.auto && pk.auto.same === 1, '面板：测试 PikPak 登录 + /auto 对得上', pk);
  const [, links] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(links.lb.ok && links.transfer.ok, '面板：影片库 / 传输都通', links);
}

/* ── 请求：账户核对、没资源、创建、跟上 ── */
W.versions['movie:550'] = [
  { tid: 1, title: 'Fight Club 1999 2160p Remux', mb: 60000, size: '58.6 GB', labels: ['4K', 'DV'], res: '2160p' },
  { tid: 2, title: 'Fight Club 1999 1080p BluRay', mb: 12000, size: '11.7 GB', labels: ['1080p'], res: '1080p' },
];
W.versions['movie:551'] = [];
let movieId;
{
  ok((await call('POST', '/app/requests', { body: { src: 'movie', id: 550 } }))[0] === 401, '没登录 401');
  ok((await call('POST', '/app/requests', { user: 'mallory', body: { src: 'movie', id: 550 } }))[0] === 401, '不存在的用户名 401');
  ok((await call('POST', '/app/requests', { user: 'u_Mallory000001', body: { src: 'movie', id: 550 } }))[0] === 401, '不存在的账户编号 401');
  const [s0, none] = await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 551 } });
  ok(s0 === 404 && none.none === 1, '没有资源的不收', none);
  const [s0b, noneB] = await call('POST', '/app/requests', { user: 'u_Carol0000001', body: { src: 'movie', id: 551 } });
  ok(s0b === 404 && noneB.none === 1, '新账户（security.cuven.us 的账户编号）核对得上', noneB);
  ok((await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 999 } }))[0] === 404, '索引里没有的 404');
  const [s1, a] = await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 550 } });
  ok(s1 === 200 && a.created === 1 && a.request.step === 1 && a.request.pct === 0 && a.request.label === '等待制片商', '创建：STEP 1 / 0%', a);
  ok(!('note' in a.request) && !('spec' in a.request) && !('tries' in a.request), '给 App 的进度不带内部说明（note / 规格 / 试过几个）', a.request);
  movieId = a.request.id;
  const [, b] = await call('POST', '/app/requests', { user: 'u_ming000001', body: { src: 'movie', id: 550 } });
  ok(b.joined === 1 && b.request.id === movieId, '同一部第二个人请求：跟上，不重复下', b);
  ok((await mine('u_ming000001')).some(r => r.id === movieId), '第二个人的「我的请求」里也有');
}

/* ── 电影全流程：推送 → 失败换规格 → 下完 → 清洗 → 传输 → 核对 → 删 PikPak → 等发行 → 已发行 ── */
{
  await tick();
  let r = await one(movieId);
  ok(r.stage === 'download' && W.push.length === 1 && W.push[0].tid === 1 && W.push[0].parent === 'AUTO' && W.push[0].src === 'movie',
     '① 推送第一个规格到 /auto', { r, push: W.push });
  const t1 = [...W.tasks.keys()][0];
  W.tasks.get(t1).progress = 40;
  await tick();
  r = (await mine()).find(x => x.id === movieId);
  ok(r.step === 2 && r.pct === 28 && r.label === '等待回应', '② 云下载 40% → STEP 2 / 28%', r);
  W.tasks.get(t1).phase = 'PHASE_TYPE_ERROR';
  const f1 = W.tasks.get(t1).file_id;
  await tick();
  r = await one(movieId);
  ok(r.stage === 'queued' && r.tried === 1 && !W.tasks.has(t1) && W.files.get(f1).trashed, '云下载出错：删任务和文件，换下一个规格', r);
  await tick();
  r = await one(movieId);
  ok(r.stage === 'download' && W.push.length === 2 && W.push[1].tid === 2, '推第二个规格', W.push);
  const t2 = [...W.tasks.keys()][0];
  const f2 = W.tasks.get(t2).file_id;
  finishTask(t2);
  await tick();
  r = await one(movieId);
  ok(r.stage === 'clean', '下完 → 清洗', r);
  await tick();
  r = await one(movieId);
  const big = [...W.files.values()].find(f => f.name === 'Fight.Club.1999.1080p.mkv');
  ok(r.stage === 'copy' && big.parent_id === 'AUTO' && W.files.get(f2).trashed && r.item === 'Fight.Club.1999.1080p.mkv',
     '清洗：最大的视频移到 /auto，原文件夹进回收站', { r, big });
  W.job[88] = { finished: false, success: false, bytes: 500, total: 1000 };
  await tick();
  const tagged = 'Fight.Club.1999.1080p.[auto-m550-r' + movieId + '].mkv';
  ok(big.name === tagged && (await one(movieId)).item === tagged && (await one(movieId)).tag === '[auto-m550-r' + movieId + ']',
     '传之前在 PikPak 上改名：文件名带上追踪码 auto-m550-r<请求编号>（扩展名前面）', { name: big.name, r: await one(movieId) });
  ok(W.tf.some(([op, b]) => op === 'copy' && b.item === tagged && b.kind === 'file'), '④ 触发 webdav → dropbox 复制（文件，用带追踪码的名字）');
  await tick();
  r = (await mine()).find(x => x.id === movieId);
  ok(r.step === 4 && r.pct === 69 && r.label === '等待传输' && r.note === undefined, '传输 50% → STEP 4 / 69%（App 看不到内部说明）', r);
  ok(/50%/.test((await one(movieId)).note), '控制面板看得到「传输到 Dropbox 50%」');
  W.job[88] = { finished: true, success: true, bytes: 1000, total: 1000 };
  await tick();
  ok((await one(movieId)).stage === 'verify', '传完 → 核对');
  await tick();
  ok((await one(movieId)).stage === 'purge', '核对一致 → 删 PikPak');
  await tick();
  r = (await mine()).find(x => x.id === movieId);
  ok(r.stage === 'release' && r.step === 5 && r.pct === 80 && r.label === '最终发行审批', '⑤ 最终发行审批：STEP 5 / 80%', r);
  ok(W.tf.findIndex(([op]) => op === 'verify') < W.tf.findIndex(([op]) => op === 'purge'), '先核对再删除');
  await tick();
  ok((await one(movieId)).stage === 'release', '5 分钟内不去看');
  advance(6 * 60000); await tick();
  ok((await one(movieId)).stage === 'release', '还在 dropbox:/auto → 继续等');
  W.exists.delete(tagged);
  advance(6 * 60000); await tick();
  r = (await mine()).find(x => x.id === movieId);
  ok(r.state === 'done' && r.pct === 100, '人工挪走 → 已发行 100%', r);
}

/* ── 剧集：不完整就降档；标题没写总集数按 TMDB 已播出的核对；改名；传文件夹 ── */
W.versions['tv:1399:2'] = [
  { tid: 10, title: '权力的游戏 第2季 全4集 2160p', mb: 20000, labels: ['4K'], res: '2160p', total: 4, pack: 'full' },
  { tid: 11, title: 'Game of Thrones S02 1080p WEB-DL', mb: 8000, labels: ['1080p'], res: '1080p', total: 0, pack: '?' },
];
let tvId;
{
  const [s, a] = await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'tv', id: 1399, season: 2 } });
  ok(s === 200 && a.request.season === 2, '剧集按季请求', a);
  tvId = a.request.id;
  ok((await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'tv', id: 1399 } }))[0] === 400, '剧集不说第几季 400');
  await tick();
  let t = [...W.tasks.keys()][0];
  finishTask(t);
  W.check.push({ k: 'short', total: 4, vids: 2, have: [1, 2], miss: [3, 4], ongoing: false });
  await tick();
  let r = await one(tvId);
  ok(r.stage === 'check', '剧集下完 → 整理 + 核对', r);
  await tick();
  r = await one(tvId);
  ok(r.stage === 'queued' && r.tried === 1, '缺集 → 降档重试', r);
  const org = W.tf.find(([op]) => op === 'organize');
  ok(org && /全4集/.test(org[1].dir), '先整理文件夹（删垃圾）', org);
  const chk1 = W.tf.filter(([op]) => op === 'check')[0];
  ok(chk1[1].total === 4, '核对用标题里写的总集数', chk1);
  await tick();
  t = [...W.tasks.keys()][0];
  finishTask(t);
  await tick(); await tick();
  r = await one(tvId);
  const chk2 = W.tf.filter(([op]) => op === 'check')[1];
  ok(chk2 && chk2[1].total === 4, '标题没写总集数：按 TMDB 已播出的 4 集核对', chk2);
  ok(r.stage === 'rename', '整季完整 → 改名', r);
  W.job[77] = { finished: false, success: false, bytes: 1, total: 2 };
  await tick();
  r = (await mine('u_bob0000001')).find(x => x.id === tvId);
  ok(r.step === 3 && r.stage === 'rename', '改名中 STEP 3', r);
  // 3.3.9：剧集改名带上季号（传输 919 在名字里认不出季号时用它补 S01）
  const rnTv = W.tf.filter(([op]) => op === 'rename').pop();
  ok(rnTv && rnTv[1].season === 2, '3.3.9：剧集改名带上季号', rnTv && rnTv[1]);
  W.job[77] = { finished: true, success: true, bytes: 2, total: 2 };
  await tick();
  r = await one(tvId);
  ok(r.stage === 'copy' && r.item === 'Game.of.Thrones.S02.1080p.[Full-4]-Cuven®', '改好名 → 传输', r);
  W.verifyOK = false;
  W.job[88] = { finished: true, success: true, bytes: 1, total: 1 };
  await tick(); await tick(); await tick(); await tick();      // 开传输 → 传完 → 核对不一致 → 再核对还不一致
  r = await one(tvId);
  ok(r.stage === 'copy' && /补传 1 个文件/.test(r.note), '两端对不上：先再核对一次，还对不上才补传缺的那 1 个，不删 PikPak', r);
  ok(!W.tf.some(([op, b]) => op === 'purge' && b.item === r.item), '对不上时没有删除');
  W.verifyOK = true;
  await tick(); await tick(); await tick(); await tick();
  r = await one(tvId);
  ok(r.stage === 'release' && W.tf.some(([op, b]) => op === 'copy' && b.kind === 'dir'), '剧集按文件夹传完，等发行', r);
  ok(r.item === 'Game.of.Thrones.S02.1080p.[Full-4]-Cuven®.[auto-tv1399s2-r' + tvId + ']' && W.tf.some(([op, b]) => op === 'copy' && b.item === r.item),
     '剧集文件夹名带上追踪码 auto-tv1399s2-r<请求编号>（剧集带季）', r.item);
}

/* ── 目录 / 详情：带上请求进度 ── */
W.catalog.movie = [{ id: 550, title: '搏击俱乐部', year: '1999', poster: '/p.jpg', vote: 8.4, res: '2160p', hb: 7, rb: 6, own: 0, sid: 'secret' },
                   { id: 600, title: 'B', year: '2001', poster: '', vote: 7, own: 1 }];
W.catalog.tv = [{ id: 1399, title: '权力的游戏', year: '2011', poster: '/g.jpg', vote: 8.5, own: 0 }];
{
  const [s, c] = await call('GET', '/app/catalog?src=all&q=游戏');
  ok(s === 200 && c.items.length === 3 && c.items[0].src === 'movie' && c.items[1].src === 'tv', '目录：电影和剧集交替排', c.items.map(x => x.src));
  ok(!('sid' in c.items[0]), '目录不外露帖子编号');
  ok(c.items[0].req && c.items[0].req.state === 'done' && c.items[1].req && c.items[1].req.step === 5, '目录条目带请求进度', c.items);
  const [, d] = await call('GET', '/app/detail?src=tv&id=1399&season=2');
  ok(d.known === 1 && d.count === 2 && d.seasons.length === 2 && d.req && d.req.id === tvId && d.reqs['2'], '详情：剧集这一季的请求', d);
  const [, d2] = await call('GET', '/app/detail?src=movie&id=777');
  ok(d2.known === 0 && d2.count === 0, '详情：索引里没有的', d2);
  await call('GET', '/app/catalog?src=movie&year=2024&own=hide');
  ok(W.lastCatalogQ && W.lastCatalogQ.get('year') === '2024', '目录：年份转给影片库（全部影片按年份分节）', W.lastCatalogQ && String(W.lastCatalogQ));
  await call('GET', '/app/catalog?src=movie&year=abc');
  ok(W.lastCatalogQ && !W.lastCatalogQ.has('year'), '目录：不像年份的不转', W.lastCatalogQ && String(W.lastCatalogQ));
}

/* ── 限额、刚失败过、面板操作 ── */
{
  for (let i = 0; i < 5; i++) W.versions['movie:' + (700 + i)] = [{ tid: 1, title: 'x', mb: 1, labels: [], res: '1080p' }];
  W.versions['movie:705'] = [{ tid: 1, title: 'x', mb: 1, labels: [], res: '1080p' }];
  for (let i = 0; i < 5; i++) await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 700 + i } });
  const [s, j] = await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 705 } });
  ok(s === 429 && j.cap === 'user', '一个用户同时最多 5 个', j);
  const id700 = (await mine()).find(r => r.tmdb === 700).id;
  const [, c1] = await call('POST', '/admin/api/req', { admin: true, body: { id: id700, act: 'cancel' } });
  ok(c1.request.state === 'cancelled' && c1.request.step === 1, '面板：取消（停在出事的那一步）', c1);
  const [, rt] = await call('POST', '/admin/api/req', { admin: true, body: { id: id700, act: 'retry' } });
  ok(rt.request.state === 'active' && rt.request.stage === 'queued', '面板：重试', rt);
  /* 所有规格都失败 → failed；一天之内再请求拿回那条失败的 */
  W.versions['movie:800'] = [{ tid: 2, title: 'only', mb: 1, labels: [], res: '1080p' }];
  const [, a] = await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'movie', id: 800 } });
  const id800 = a.request.id;
  /* 只推进这一条：把别的往后推 */
  env.DB.db.prepare('UPDATE tj_req SET next = ? WHERE id != ?').run(Date.now() + 86400000 * 9, id800);
  await tick();
  const t = [...W.tasks.values()].find(x => x.file_name.includes('1080p.BluRay'));
  W.tasks.get(t.id).phase = 'PHASE_TYPE_ERROR';
  await tick(); await tick();
  const r = (await mine('u_bob0000001')).find(x => x.id === id800);
  ok(r.state === 'failed' && r.note === undefined && /所有规格都试过了/.test((await one(id800)).note), '所有规格都失败 → 失败（原因只在控制面板里）', r);
  const [, again] = await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'movie', id: 800 } });
  ok(again.failedRecently === 1 && again.request.id === id800, '刚失败过：一天内不重开', again);
  advance(86400000 + 1000);
  const [, later] = await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'movie', id: 800 } });
  ok(later.created === 1 && later.request.id !== id800, '过一天可以重新请求', later);
}

/* ── PikPak 没配账号：下载那一步停下来等，不报错不换规格 ── */
{
  await call('POST', '/admin/api/cfg', { admin: true, body: { pkClear: true } });
  env.DB.db.prepare("UPDATE tj_req SET next = 0 WHERE stage = 'download'").run();
  const before = W.push.length;
  await tick(); await tick();          // 这一轮刚推送进 download 的，下一轮才走到要 PikPak 的那一步
  const st = (await call('GET', '/admin/api/state', { admin: true }))[1];
  const dl = st.reqs.filter(r => r.stage === 'download');
  ok(dl.length && dl.every(r => /PikPak 账号/.test(r.note)) && W.push.length >= before, '没配 PikPak：等，不换规格', dl.map(r => r.note));
  ok(!st.cfg.pkSet, '清掉了 PikPak 账号');
}


/* ══ v2.0 核心：资源位、公平排队、批量轮询、看门狗、作业丢失、熔断、ETag ══
   清空队列重新来，免得前面的请求占着资源位 */
{
  env.DB.db.exec('DELETE FROM tj_req');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('health', 'tick:last')");
  await call('POST', '/admin/api/cfg', { admin: true, body: { pkUser: 'pk@x.com', pkPass: 'pkpass', pkSlots: 2, vpsSlots: 1 } });
  for (const id of [901, 902, 903, 904]) W.versions['movie:' + id] = [{ tid: 2, title: 'Movie ' + id + ' 1080p', mb: 1, labels: [], res: '1080p' }];
  const ids = {};
  for (const id of [901, 902, 903]) ids[id] = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id } }))[1].request.id;
  ids[904] = (await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'movie', id: 904 } }))[1].request.id;
  const st = async () => (await call('GET', '/admin/api/state', { admin: true }))[1];
  const of = (s, tm) => s.reqs.find(r => r.tmdb === tm);

  await tick();
  let s = await st();
  ok(of(s, 901).stage === 'download' && of(s, 904).stage === 'download' && of(s, 902).stage === 'queued' && of(s, 903).stage === 'queued',
     '资源位 2 个：每个人的第一个先上（u_alice00001 的第一部 + u_bob0000001 的那部），u_alice00001 的另外两部排队', s.reqs.map(r => [r.tmdb, r.stage]));
  ok(/PikPak 同时云下载已满/.test(of(s, 902).note) && of(s, 902).errs === 0, '排队等位子不算出错', of(s, 902));
  ok(s.slots.pk.used === 2 && s.slots.pk.max === 2 && of(s, 902).pos === 1 && of(s, 903).pos === 2, '面板：资源位 2 / 2，排队第 1、2 位', { slots: s.slots, p2: of(s, 902).pos, p3: of(s, 903).pos });
  ok((await mine()).every(r => r.note === undefined && r.pos === undefined), 'App 看不到排队细节');

  /* 两部下完 → 清洗 → 传输：VPS 只给 1 个位子，第二部排队 */
  for (const t of [...W.tasks.keys()]) finishTask(t);
  W.copyJobs = [501, 502];
  W.job[501] = { finished: false, success: false, bytes: 100, total: 1000 };
  W.job[502] = { finished: false, success: false, bytes: 200, total: 1000 };
  await tick();          // download → clean（腾出 PikPak 位子：排队的两部推上去）
  s = await st();
  ok(of(s, 902).stage === 'download' && of(s, 903).stage === 'download', '前面的下完腾出位子，排队的接着推', s.reqs.map(r => [r.tmdb, r.stage]));
  await tick();          // clean → copy
  await tick();          // copy：一个开传输，一个排队
  s = await st();
  const copying = s.reqs.filter(r => r.stage === 'copy');
  ok(copying.length === 2 && copying.filter(r => /VPS 同时传输已满/.test(r.note)).length === 1 && s.slots.vps.used === 1,
     'VPS 只给 1 个传输位子：第二部排队', copying.map(r => [r.tmdb, r.note]));
  await call('POST', '/admin/api/cfg', { admin: true, body: { vpsSlots: 2 } });
  await tick();
  s = await st();
  ok(s.slots.vps.used === 2, '位子调成 2：第二部也开始传', s.slots);

  /* 批量轮询：两个传输作业一轮只问一次 */
  const before = W.tf.length;
  W.job[501].bytes = 150; W.job[502].bytes = 260;
  await tick();
  const ops = W.tf.slice(before).map(x => x[0]);
  ok(ops.filter(o => o === 'jobs').length === 1 && !ops.includes('job'), '两个传输作业：一轮只发一次 /api/link/jobs', ops);

  /* 看门狗：501 一小时没有新字节 → 停掉重开；502 的作业丢了（VPS 重启）→ 从断点重开 */
  W.job[502] = { missing: 1, finished: true, success: false, error: 'job not found' };
  W.job[501].bytes = 150;
  advance(61 * 60000);
  W.copyJobs = [601, 602];
  await tick();
  s = await st();
  ok((W.stopped || []).includes(501), '传输一小时没进展：先停掉作业', W.stopped);
  const notes = (await call('GET', '/admin/api/log?id=' + ids[901], { admin: true }))[1].items.map(l => l.msg)
    .concat((await call('GET', '/admin/api/log?id=' + ids[904], { admin: true }))[1].items.map(l => l.msg))
    .concat((await call('GET', '/admin/api/log?id=' + ids[902], { admin: true }))[1].items.map(l => l.msg))
    .concat((await call('GET', '/admin/api/log?id=' + ids[903], { admin: true }))[1].items.map(l => l.msg));
  ok(notes.some(m => /没有进展，停掉重开/.test(m)) && notes.some(m => /作业没了/.test(m)), '日志里写着停掉重开、作业丢了重开', notes.filter(m => /进展|没了/.test(m)));
  const copiesBefore = W.tf.filter(x => x[0] === 'copy').length;
  await tick();
  ok(W.tf.filter(x => x[0] === 'copy').length >= copiesBefore + 2, '两部都重新开了传输（copy 会跳过传完的）');

  /* 熔断：VPS 连着出错 3 次 → 熔断，后面几轮不再去碰它，请求原地等、不算出错 */
  W.tfDown = 99;
  const tickShort = async () => { advance(61000); let pr; await worker.scheduled({}, env, { waitUntil(p){ pr = p; } }); await pr; };
  env.DB.db.prepare("UPDATE tj_req SET next = 0 WHERE stage = 'copy'").run();
  await tickShort();
  s = await st();
  ok(s.health.vps.open > s.now && /523/.test(s.health.vps.err), 'VPS 连着失败：熔断（面板看得到原因）', s.health.vps);
  const callsAtOpen = W.tf.length;
  env.DB.db.prepare("UPDATE tj_req SET next = 0 WHERE stage = 'copy'").run();
  await tickShort();
  s = await st();
  ok(W.tf.length === callsAtOpen, '熔断中：这一轮一次都没去碰 VPS', W.tf.slice(callsAtOpen).map(x => x[0]));
  ok(s.reqs.filter(r => r.stage === 'copy').every(r => /暂时不可用/.test(r.note) && r.state === 'active'), '要用 VPS 的请求原地等，不失败', s.reqs.map(r => [r.stage, r.note, r.errs]));
  W.tfDown = 0;
  advance(3 * 60000);
  await tickShort();
  s = await st();
  ok(!(s.health.vps.open > s.now) && s.health.vps.trips === 0, '到期试探一次，通了就恢复', s.health.vps);

  /* ETag：没变就 304 */
  const get = (tag) => worker.fetch(new Request('https://tj.cuven.us/app/requests', { headers: { 'x-cuven-user': 'u_alice00001', ...(tag ? { 'if-none-match': tag } : {}) } }), env, {});
  const r1 = await get();
  const tag = r1.headers.get('etag');
  const r2 = await get(tag);
  ok(r1.status === 200 && tag && r2.status === 304 && (await r2.text()) === '', '我的请求没变：304 不带正文', { s1: r1.status, tag, s2: r2.status });

  /* 发行检查（只剩一条在等发行时单独问）：不在 /auto 了就是已发行 */
  const rid = ids[903];
  env.DB.db.prepare("UPDATE tj_req SET stage = 'release', next = 0, data = json_set(data, '$.item', 'gone.mkv') WHERE id = ?").run(rid);
  await tickShort();
  s = await st();
  ok(of(s, 903).state === 'done', '发行检查：不在 /auto 了就是已发行', of(s, 903));
}


/* ══ 两端核对（用户：「经常触发两端核对不一致，重新传输」）══ */
{
  env.DB.db.exec('DELETE FROM tj_req');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('health', 'tick:last')");
  W.versions['movie:950'] = [{ tid: 2, title: 'Verify 1080p', mb: 1, labels: [], res: '1080p' }];
  const id = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 950 } }))[1].request.id;
  W.job[88] = { finished: true, success: true, bytes: 1, total: 1 };
  W.copyJobs = [];
  await tick();                                   // 推送
  for (const t of [...W.tasks.keys()]) finishTask(t);
  await tick(); await tick(); await tick();        // 下完 → 清洗 → 开传输
  const copies = () => W.tf.filter(x => x[0] === 'copy');
  const nCopy0 = copies().length;
  await tick();                                   // 传完 → 核对（等 45 秒再核对）
  let r = await one(id);
  ok(r.stage === 'verify' && r.next - Date.now() > 30000, '传完先等一会儿再核对（两边列表刷新）', r);

  /* 列目录失败：没核对成，过会儿再核对，不补传、不算补传次数 */
  W.verifyDown = 1;
  await tick();
  r = await one(id);
  ok(r.stage === 'verify' && copies().length === nCopy0 && /列目录失败|列 Dropbox/.test(r.note), '核对时列目录失败：不当不一致、不补传', r);

  /* 第一次不一致：再核对一次就好了（列表刚刷新）→ 不补传 */
  W.verifySeq = [false, true];
  await tick(); r = await one(id);
  ok(r.stage === 'verify' && /2 分钟后再核对一次/.test(r.note) && copies().length === nCopy0, '第一次不一致：2 分钟后再核对，不马上重传', r);
  await tick(); r = await one(id);
  ok(r.stage === 'purge' && copies().length === nCopy0, '再核对一次就一致了：一次都没重传', r);
  const log = (await call('GET', '/admin/api/log?id=' + id, { admin: true }))[1].items.map(l => l.msg);
  ok(log.some(m => /两端核对一致：2 个文件.*Dropbox 那边多 1 个，不影响/.test(m)), '日志：一致（Dropbox 多出来的不算）', log.slice(0, 4));
  ok(log.some(m => /缺 1 个.*E02\.mkv/.test(m)), '日志：写清楚缺了哪个文件', log.filter(m => /不一致/.test(m)));
}
{
  /* 一直不一致：补传缺的（第一次走 WebDAV，第二次起改从 PikPak 原生接口、只按大小），补传 3 次还不行才停下 */
  env.DB.db.exec('DELETE FROM tj_req');
  W.versions['movie:951'] = [{ tid: 2, title: 'Verify2 1080p', mb: 1, labels: [], res: '1080p' }];
  const id = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 951 } }))[1].request.id;
  await tick();
  for (const t of [...W.tasks.keys()]) finishTask(t);
  await tick(); await tick(); await tick(); await tick();     // → verify
  W.verifySeq = []; W.verifyOK = false;
  const copyArgs = () => W.tf.filter(x => x[0] === 'copy').map(x => x[1]);
  const n0 = copyArgs().length, tf0 = W.tf.length;
  const toCopy = async () => { for (let i = 0; i < 6; i++){ await tick(); if ((await one(id)).stage !== 'verify') break; } };
  await toCopy();
  let r = await one(id);
  ok(r.stage === 'copy' && /补传 1 个文件/.test(r.note), '两次核对都不一致：补传缺的那 1 个', r);
  await tick();                                                 // 开补传
  ok(copyArgs().length === n0 + 1 && !copyArgs()[n0].from, '第一次补传还是从 WebDAV', copyArgs()[n0]);
  await tick(); await toCopy(); await tick();                   // 传完 → 核对两次 → 第二次补传
  const second = copyArgs()[n0 + 1];
  ok(second && second.from === 'pikpak' && second.sizeOnly === 1, '第二次补传改从 PikPak 原生接口、只按大小', second);
  for (let i = 0; i < 12; i++){ await tick(); if ((await one(id)).state === 'failed') break; }
  r = await one(id);
  ok(r.state === 'failed' && /补传 3 次后两端还是对不上（缺 1 个）/.test(r.note), '补传 3 次还对不上：停下，原因写清楚', r);
  ok(!W.tf.slice(tf0).some(([op]) => op === 'purge'), '一直对不上：PikPak 那份没删');
  W.verifyOK = true;
}

/* ══ v2.4：文件抵达 /auto 自动通过最终审核（用户：「当文件抵达 auto 自动通过最终审核，使影片可以播放」）══ */
{
  env.DB.db.exec('DELETE FROM tj_req');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('health', 'tick:last', 'track')");
  await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: true } });
  W.verifyOK = true; W.verifySeq = []; W.copyJobs = [];
  W.job[88] = { finished: true, success: true, bytes: 1, total: 1 };
  W.versions['movie:960'] = [{ tid: 30, title: 'Heat 1995 1080p', mb: 1, labels: [], res: '1080p' }];
  W.versions['movie:961'] = [{ tid: 31, title: 'Ronin 1998 1080p', mb: 1, labels: [], res: '1080p' }];
  W.versions['movie:962'] = [{ tid: 32, title: 'Collateral 2004 1080p', mb: 1, labels: [], res: '1080p' }];
  const req = async (id, user = 'u_alice00001') => (await call('POST', '/app/requests', { user, body: { src: 'movie', id } }))[1].request.id;
  /** 一路推到删完 PikPak（purge 那一轮之后） */
  const toPurged = async (id) => {
    await tick();
    for (const t of [...W.tasks.keys()]) finishTask(t);
    for (let i = 0; i < 10; i++){ await tick(); const r = await one(id); if (r.stage !== 'purge' ? ['release', 'done'].includes(r.stage) : W.tf.some(([op, b]) => op === 'purge' && b.item === r.item)) break; }
    return one(id);
  };
  const logOf = async (id) => (await call('GET', '/admin/api/log?id=' + id, { admin: true }))[1].items.map(l => l.msg);

  /* 抵达 /auto、片库当场就收录了：自动通过最终审核，可以播放 */
  W.lib = { mode: 'on', seen: new Set(), where: {} };
  W.sync = [];
  const a = await req(960);
  const heat = 'Heat.1995.1080p.[auto-m960-r' + a + '].mkv';
  W.lib.seen.add(heat);
  let r = await toPurged(a);
  let app = (await mine()).find(x => x.id === a);
  ok(r.state === 'done' && r.next === 0 && /可以播放（自动通过最终审核）/.test(r.note) && app.state === 'done' && app.pct === 100,
     '文件抵达 /auto：自动通过最终审核，片库当场收录 → 可以播放（App 100%、「立即播放」）', { r, app });
  ok(!W.tf.some(([op, x]) => op === 'exists' && (x.item === heat || (x.items || []).includes(heat))), '不进「最终发行审批」、不等工作人员挪');
  ok(W.sync.some(s => s.items.includes(heat) && s.codes.includes(String(a))), '通过的同时请片库马上收录（带名字和追踪码）', W.sync);
  ok((await logOf(a)).some(m => /文件已抵达 \/auto，自动通过最终审核；片库已收录 → 可以播放了/.test(m)), '日志：抵达 /auto 自动通过最终审核');

  /* 片库还没收录（列表慢几秒）：照样当场通过；之后每分钟催片库，收录了就停 */
  const b = await req(961);
  const ronin = 'Ronin.1998.1080p.[auto-m961-r' + b + '].mkv';
  r = await toPurged(b);
  app = (await mine()).find(x => x.id === b);
  ok(r.state === 'done' && app.pct === 100 && r.next > 0, '片库还没收录：照样当场自动通过（App 100%），留着接着催片库', r);
  ok((await logOf(b)).some(m => /自动通过最终审核；片库还没收录.*每分钟催一次/.test(m)), '日志：片库还没收录，每分钟催一次');
  W.sync = [];
  await tick();
  ok(W.sync.some(s => s.items.includes(ronin)) && (await one(b)).next > 0, '下一轮接着催片库', W.sync);
  W.lib.seen.add(ronin);
  const updated0 = (await mine()).find(x => x.id === b).updated;
  await tick();
  r = await one(b);
  ok(r.next === 0 && (await logOf(b)).some(m => /片库已收录 → 可以播放了/.test(m)), '片库收录了：不再催', r);
  ok((await mine()).find(x => x.id === b).updated === updated0, '催片库只改记录：App 上的时间不跳');

  /* 片库连不上：照样通过、不出错；连上了收录了就停 */
  W.lib.mode = 'down';
  const c3 = await req(962);
  r = await toPurged(c3);
  ok(r.state === 'done' && !r.errs && r.next > 0, '片库连不上：照样自动通过，不算出错，接着催', r);
  W.lib.mode = 'on'; W.lib.seen.add('Collateral.2004.1080p.[auto-m962-r' + c3 + '].mkv');
  advance(2 * 60000); await tick();
  ok((await one(c3)).next === 0, '片库连上、收录了：不再催');

  /* 老版本片库（没有 /api/auto/sync）：照样通过，日志写清楚要等工作人员挪进片库才能播放，不再催 */
  env.DB.db.exec('DELETE FROM tj_req');
  W.lib = { mode: 404, seen: new Set(), where: {} };
  const d = await req(960);
  r = await toPurged(d);
  ok(r.state === 'done' && r.next === 0, '老版本片库：照样自动通过最终审核', r);
  ok((await logOf(d)).some(m => /片库不收录 \/auto.*要等工作人员挪进片库才能播放/.test(m)), '日志写清楚：老版本片库要等工作人员挪进片库才能播放');
  W.sync = [];
  advance(5 * 60000); await tick();
  ok(W.sync.length === 0, '老版本片库：不再催');

  /* 以前停在「最终发行审批」的（升级之前进来的）：下一轮直接通过；好几条一次问完 */
  env.DB.db.exec('DELETE FROM tj_req');
  W.lib = { mode: 'on', seen: new Set(['Heat.1995.1080p.mkv', 'Ronin.1998.1080p.mkv']), where: {} };
  const e1 = await req(960), e2 = await req(961);
  for (const [id, item] of [[e1, 'Heat.1995.1080p.mkv'], [e2, 'Ronin.1998.1080p.mkv']]){
    env.DB.db.prepare("UPDATE tj_req SET stage = 'release', next = 0, data = json_set(data, '$.item', ?, '$.kind', 'file', '$.autoOff', 1) WHERE id = ?").run(item, id);
    W.exists.add(item);
  }
  W.sync = [];
  await tick();
  ok((await one(e1)).state === 'done' && (await one(e2)).state === 'done', '停在最终发行审批的（以前片库不收录时留下的）：下一轮直接通过');
  ok(W.sync.length === 1 && W.sync[0].items.length === 2, '好几条一次问完片库', W.sync);

  /* 面板关掉「自动通过」：照旧等工作人员发行 */
  env.DB.db.exec('DELETE FROM tj_req');
  const [, st] = await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: false } });
  ok(st.cfg.autoReady === false, '面板：可以关掉「文件抵达 /auto 自动通过最终审核」', st.cfg);
  const f1 = await req(960);
  env.DB.db.prepare("UPDATE tj_req SET stage = 'release', next = 0, data = json_set(data, '$.item', 'Heat.1995.1080p.mkv', '$.kind', 'file') WHERE id = ?").run(f1);
  W.sync = [];
  await tick();
  ok(W.sync.length === 0 && (await one(f1)).stage === 'release', '关掉以后：照旧等工作人员发行，不问片库', W.sync);
  await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: true } });
  W.lib.mode = 'on';
  const [, links] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(links.stream && links.stream.ok && links.stream.root === '/auto', '面板「测试连接」：片库收录 /auto', links.stream);
  W.lib.mode = 404;
  const [, links2] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(links2.stream.ok && links2.stream.off, '面板「测试连接」：老版本片库写清楚「不收录 /auto」', links2.stream);
}

/* ══ v2.3：名字里带追踪码，传完以后也能一直追踪（用户：「在文件和文件夹名中带上 auto-tmdb唯一码-内部代码」）══ */
{
  env.DB.db.exec('DELETE FROM tj_req');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('health', 'tick:last', 'track')");
  W.lib = { mode: 'on', seen: new Set(), where: {} };
  W.renames = []; W.sync = [];
  const req = async (id) => (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id } }))[1].request.id;
  const toPurged = async (id) => {
    await tick();
    for (const t of [...W.tasks.keys()]) finishTask(t);
    for (let i = 0; i < 10; i++){ await tick(); const r = await one(id); if (r.stage !== 'purge' ? ['release', 'done'].includes(r.stage) : W.tf.some(([op, b]) => op === 'purge' && b.item === r.item)) break; }
    return one(id);
  };

  /* 片库按追踪码认出来（名字写法对不上也行）；问的时候带着追踪码 */
  const a = await req(960);
  let r = await toPurged(a);
  ok(W.renames.some(([from, to]) => from === 'Heat.1995.1080p.mkv' && to === 'Heat.1995.1080p.[auto-m960-r' + a + '].mkv'), 'PikPak 上改名：扩展名前面加 [auto-m<TMDB>-r<请求编号>]', W.renames);
  ok(W.sync.some(s => s.codes.includes(String(a))), '问片库时带着追踪码（请求编号）', W.sync.slice(-1));
  ok(r.state === 'done' && r.next > 0, '抵达 /auto 自动通过，片库还没收录：接着催', r);
  W.lib.where[String(a)] = { path: '/auto/heat.1995.1080p.[auto-m960-r' + a + '].mkv', auto: true, kind: 'movie' };
  await tick();
  r = await one(a);
  ok(r.state === 'done' && r.next === 0 && !r.home, '片库按追踪码认出来了（名字大小写对不上也行）→ 不再催；还在 /auto 不算归档', r);

  /* 就绪以后接着追踪：工作人员挪进 ram 了 → 面板写去了哪儿；App 上的时间不跳 */
  const updated0 = (await mine()).find(x => x.id === a).updated;
  W.lib.where[String(a)] = { path: '/ram/Heat.1995.1080p.[auto-m960-r' + a + '].mkv', auto: false, kind: 'movie' };
  await tick();
  ok(!(await one(a)).home, '还没到 30 分钟：不去追');
  advance(31 * 60000); await tick();
  r = await one(a);
  ok(r.home === '/ram/Heat.1995.1080p.[auto-m960-r' + a + '].mkv' && (await mine()).find(x => x.id === a).updated === updated0,
     '30 分钟一轮：按追踪码找到它被挪到了 /ram（只改记录，App 上「最近」的时间不跳）', r);
  const log = (await call('GET', '/admin/api/log?id=' + a, { admin: true }))[1].items.map(l => l.msg);
  ok(log.some(m => /工作人员已归档：\/ram\/Heat/.test(m)), '日志：工作人员已归档到哪儿', log.slice(0, 2));
  const nSync = W.sync.length;
  advance(31 * 60000); await tick();
  ok(!W.sync.slice(nSync).some(s => s.codes.includes(String(a))), '找到归宿以后不再追这一条');

  /* 已经被挪走了才第一次问到：一样算就绪，直接记下归宿 */
  const b = await req(961);
  W.lib.where = {};
  r = await toPurged(b);
  W.lib.where[String(b)] = { path: '/ram/Ronin.1998.1080p.[auto-m961-r' + b + '].mkv', auto: false, kind: 'movie' };
  await tick();
  r = await one(b);
  ok(r.state === 'done' && r.next === 0 && /^\/ram\/Ronin/.test(r.home), '催片库时已经被挪进 /ram：按追踪码找到，归宿直接记下', r);

  /* 哪儿都找不到（改了名 / 删了）：连着 6 次才放弃 */
  const c3 = await req(962);
  W.lib.where = {};
  r = await toPurged(c3);
  W.lib.where[String(c3)] = { path: '/auto/x', auto: true, kind: 'movie' };
  await tick();
  ok((await one(c3)).state === 'done', '就绪');
  W.lib.where = {};
  for (let i = 0; i < 5; i++){ advance(31 * 60000); await tick(); }
  ok(!(await one(c3)).home, '找不到 5 次：还在追（片库的列表可能慢）');
  advance(31 * 60000); await tick();
  ok(/找不到了/.test((await one(c3)).home), '连着 6 次哪儿都找不到：不再追踪，面板写清楚', await one(c3));

  /* PikPak 不让改名：照原名传，不耽误 */
  env.DB.db.exec('DELETE FROM tj_req');
  W.renameDeny = true;
  const d = await req(960);
  r = await toPurged(d);
  ok(r.item === 'Heat.1995.1080p.mkv' && r.tag === '' && W.tf.some(([op, x]) => op === 'copy' && x.item === 'Heat.1995.1080p.mkv'), 'PikPak 不让改名：照原名传', r);
  W.renameDeny = false;

  /* 面板关掉追踪码：不改名 */
  env.DB.db.exec('DELETE FROM tj_req');
  const [, st] = await call('POST', '/admin/api/cfg', { admin: true, body: { tagNames: false } });
  ok(st.cfg.tagNames === false, '面板：可以关掉追踪码', st.cfg);
  W.renames = [];
  const e = await req(961);
  r = await toPurged(e);
  ok(W.renames.length === 0 && r.item === 'Ronin.1998.1080p.mkv', '关掉以后不改名', { renames: W.renames, item: r.item });
  await call('POST', '/admin/api/cfg', { admin: true, body: { tagNames: true } });
}

/* ══ v2.5：追踪码优先 —— 新请求先核对片库，片库里已有带这个 TMDB 编号的追踪码就不再下载 ══ */
{
  env.DB.db.exec('DELETE FROM tj_req');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('health', 'tick:last', 'track')");
  W.versions['movie:970'] = [{ tid: 30, title: 'Heat 1995 1080p', mb: 1, labels: [], res: '1080p' }];
  W.versions['movie:971'] = [{ tid: 31, title: 'Ronin 1998 1080p', mb: 1, labels: [], res: '1080p' }];
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: { m970: { path: '/ram/Heat.1995.1080p.[auto-m970-r3].mkv', auto: false, kind: 'movie', ready: true, code: '3' } } };
  W.sync = [];
  const push0 = W.push.length;
  const a = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 970 } }))[1].request.id;
  await tick();
  let r = await one(a);
  const app = (await mine()).find(x => x.id === a);
  ok(r.state === 'done' && /片库里已有/.test(r.note) && app.pct === 100 && W.push.length === push0,
     '片库里已有带这个 TMDB 编号追踪码的那一部：不再推送下载，直接就绪（App 100%、「立即播放」）', { r, push: W.push.length - push0 });
  ok(W.sync.some(s => s.tmdbs.includes('m970')), '核对时问的是追踪码里的 TMDB 那一截（m970）', W.sync);
  ok(r.home === '/ram/Heat.1995.1080p.[auto-m970-r3].mkv', '记下片库里那一部在哪儿', r);
  const log = (await call('GET', '/admin/api/log?id=' + a, { admin: true }))[1].items.map(l => l.msg);
  ok(log.some(m => /片库里已经有了（追踪码 r3，在 \/ram\/Heat/.test(m)), '日志写清楚是哪一条请求加的、在哪儿');

  /* 片库里没有：照常下载；片库连不上：照常下载，不耽误 */
  const b = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 971 } }))[1].request.id;
  W.lib.mode = 'down';
  await tick();
  r = await one(b);
  ok(r.stage === 'download' && W.push.length === push0 + 1, '片库连不上：照常推送下载，不耽误', r);
  W.lib.mode = 404;
}

/* ══════════════════════════════════════════════════════════════════
   2.6：请求中心批量提交、凑满 16 部一起传（16 路并行传输 / 16 路并发核对）、剧集放进 /auto/ram2
   ══════════════════════════════════════════════════════════════════ */
const lastTick = () => JSON.parse(env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'tick:last'").get().v);
const reset26 = () => {
  env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_batch');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('health', 'tick:last', 'track', 'track:cur', 'track:gone', 'track:gcur', 'tf:caps', 'tv:id', 'flow:live', 'st:sub', 'st:try', 'pk:traffic', 'pk:slow', 'pk:rel', 'pk:quota', 'pk:space', 'sp:full', 'tf:space', 'revive')");
  W.batchCalls = []; W.batchRun = {}; W.batchJobs = []; W.bverify = []; W.bpurge = []; W.vbad = new Map(); W.copyWhileBatch = 0; W.nofilter = false;
};
const batchPost = (user, items) => call('POST', '/app/requests/batch', { user, body: { items } });
const flowGet = async (user, tag) => {
  const r = await worker.fetch(new Request('https://tj.cuven.us/app/flow', { headers: { 'x-cuven-user': encodeURIComponent(user), ...(tag ? { 'if-none-match': tag } : {}) } }), env, {});
  return [r.status, r.headers.get('etag'), r.status === 200 ? await r.json() : null];
};

/* ── /app/requests/batch：created / joined / failedRecently / limit / invalid，一组 SQL，不问影片库 ── */
{
  reset26();
  W.caps = ['sub', 'batch']; W.tvName = 'ram2';
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, userCap: 50, globalCap: 200, autoReady: true, tagNames: true } });
  const [, st0] = await call('GET', '/admin/api/state', { admin: true });
  ok(st0.cfg.batch === true && st0.cfg.batchMin === 16 && st0.cfg.batchMax === 16 && st0.cfg.xfers === 16 && st0.cfg.checkers === 16 &&
     st0.cfg.basketMax === 50 && st0.cfg.tvSub === 'ram2' && st0.cfg.batchWait === 30, '2.6 默认：批量开、凑 16 部、16 路传输 / 核对、请求中心最多 50、剧集在 ram2', st0.cfg);
  const lb0 = W.lbCalls;
  const [s, j] = await batchPost('u_alice00001', [
    { src: 'movie', id: 1100, title: '甲<b>', year: 2001, poster: '/a.jpg' },
    { src: 'movie', id: 1101, poster: 'javascript:alert(1)' },
    { src: 'tv', id: 1399, season: 3 },
    { src: 'tv', id: 1399 },                 // 剧集没说第几季
    { src: 'music', id: 5 },                 // 不认得
    { src: 'movie', id: 1100 },              // 篮子里重复的
  ]);
  const res = j.items.map(x => x.result);
  ok(s === 200 && j.bid > 0 && res.join() === 'created,created,created,invalid,invalid,created', '一次提交：每条回结果（认不得的 invalid）', j);
  ok(W.lbCalls === lb0, '一次提交不问影片库（版本留给 ① 去问）', W.lbCalls - lb0);
  const a = j.items[0].request;
  ok(a.stage === 'queued' && a.bid === j.bid && a.title === '甲<b>' && a.year === '2001' && j.items[5].request.id === a.id, '新建的记上 bid、片名年份先用 App 给的占位', a);
  ok(j.items[1].request.poster === '' && j.items[2].request.season === 3, '海报只收路径 / https，剧集带季', j.items[1].request);
  ok(env.DB.db.prepare('SELECT COUNT(*) AS n FROM tj_req WHERE bid = ?').get(j.bid).n === 3, 'D1 里三条，同一个 bid');
  const logs = (await call('GET', '/admin/api/log?id=' + a.id, { admin: true }))[1].items.map(l => l.msg);
  ok(logs.some(m => /u_alice00001 请求添加（请求中心一次提交 3 部）：甲/.test(m)), '日志一条 SQL 写完：谁、一次提交几部', logs);

  /* 同一部别人已经在请求：跟上（users 里加上这个人），bid 是新的一次 */
  const [, k] = await batchPost('u_bob0000001', [{ src: 'movie', id: 1100 }, { src: 'movie', id: 1102 }]);
  ok(k.bid > j.bid && k.items[0].result === 'joined' && k.items[0].request.id === a.id && k.items[1].result === 'created', '已经在进行中的：跟上，不重复下', k);
  const users = JSON.parse(env.DB.db.prepare('SELECT users FROM tj_req WHERE id = ?').get(a.id).users);
  ok(users.join() === 'u_alice00001,u_bob0000001' && (await mine('u_bob0000001')).some(r => r.id === a.id), '跟上的人加进 users，「我的请求」里看得到', users);
  const [, k2] = await batchPost('u_bob0000001', [{ src: 'movie', id: 1100 }]);
  ok(k2.items[0].result === 'joined' && JSON.parse(env.DB.db.prepare('SELECT users FROM tj_req WHERE id = ?').get(a.id).users).length === 2, '再提交一次：不重复加人');

  /* 一天之内失败过的：拿回那条 */
  env.DB.db.prepare("UPDATE tj_req SET stage = 'failed', updated = ? WHERE tmdb = 1101").run(Date.now());
  const [, f] = await batchPost('u_bob0000001', [{ src: 'movie', id: 1101 }]);
  ok(f.items[0].result === 'failedRecently' && f.items[0].request.state === 'failed' &&
     JSON.parse(env.DB.db.prepare('SELECT users FROM tj_req WHERE tmdb = 1101').get().users).includes('u_bob0000001'), '刚失败过：拿回那条失败的（也加上这个人）', f);

  /* 限额：这个人的、全部的 */
  await call('POST', '/admin/api/cfg', { admin: true, body: { userCap: 2 } });
  const [, l] = await batchPost('u_ming000001', [{ src: 'movie', id: 1103 }, { src: 'movie', id: 1104 }, { src: 'movie', id: 1105 }]);
  ok(l.items.map(x => x.result).join() === 'created,created,limit' && l.items[2].cap === 'user' && !l.items[2].request, '超了每个人的限额：limit（cap: user）', l);
  const active = env.DB.db.prepare("SELECT COUNT(*) AS n FROM tj_req WHERE stage NOT IN ('done','failed','cancelled','release')").get().n;
  await call('POST', '/admin/api/cfg', { admin: true, body: { userCap: 50, globalCap: active } });
  const [, g] = await batchPost('u_alice00001', [{ src: 'movie', id: 1106 }]);
  ok(g.items[0].result === 'limit' && g.items[0].cap === 'global', '超了全部的限额：limit（cap: global）', g);
  await call('POST', '/admin/api/cfg', { admin: true, body: { globalCap: 200 } });

  /* 请求篮最多 50 条；空的、没登录、用户名不存在都不收 */
  const many = Array.from({ length: 51 }, (_, i) => ({ src: 'movie', id: 1200 + i }));
  ok((await batchPost('u_alice00001', many))[0] === 400, '一次超过 50 条：400');
  ok((await batchPost('u_alice00001', []))[0] === 400, '空的请求篮：400');
  ok((await call('POST', '/app/requests/batch', { body: { items: [{ src: 'movie', id: 1 }] } }))[0] === 401, '没登录：401');
  ok((await batchPost('mallory', [{ src: 'movie', id: 1 }]))[0] === 401, '用户名不存在：401');
  const [, mx] = await call('POST', '/admin/api/cfg', { admin: true, body: { basketMax: 99, batchMin: 20, batchMax: 99, xfers: 64, tvSub: '../x' } });
  ok(mx.cfg.basketMax === 50 && mx.cfg.batchMax === 16 && mx.cfg.batchMin === 16 && mx.cfg.xfers === 16 && mx.cfg.tvSub === 'ram2', '面板的设置有上限（剧集区名字不对的不收）', mx.cfg);
}

/* ── 端到端：14 部电影 + 4 季剧集一次提交 → 下载 / 清洗（剧集在 /auto/ram2）→ 凑满 16 部一起传 → 一次核对 → 8 个一次删 → 就绪 ── */
{
  reset26();
  W.caps = ['sub', 'batch']; W.tvName = 'ram2';
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchMax: 16, batchWait: 600, pkSlots: 20, vpsSlots: 2,
    xfers: 16, checkers: 16, tvSub: 'ram2', autoReady: true, tagNames: true, userCap: 50, globalCap: 200 } });
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };     // 片库 v25.4：认 /auto/ram2（2.8 起剧集要片库点头才放进去）
  W.sync = []; W.renames = []; W.mkdirs = [];
  W.copyJobs = [];
  W.job[88] = { finished: true, success: true, bytes: 1, total: 1 };
  W.job[77] = { finished: true, success: true, bytes: 2, total: 2 };
  const items = [];
  for (let i = 0; i < 14; i++){
    const tid = 100 + i;
    LAYOUT[tid] = () => ['Movie' + i + '.2020.1080p.BluRay', [['Movie' + i + '.2020.1080p.mkv', 4e9 + i], ['sample.mkv', 1e8]]];
    W.versions['movie:' + (2000 + i)] = [{ tid, title: 'Movie ' + i, mb: 1, labels: [], res: '1080p' }];
    items.push({ src: 'movie', id: 2000 + i, title: 'Movie ' + i });
  }
  [[3001, 1], [3001, 2], [3002, 1], [3003, 1]].forEach(([id, sn], i) => {
    const tid = 200 + i;
    LAYOUT[tid] = () => ['Show.' + id + '.S0' + sn + '.1080p.WEB-DL', [['E01.mkv', 1e9], ['E02.mkv', 1e9], ['E03.mkv', 1e9], ['E04.mkv', 1e9]]];
    W.versions['tv:' + id + ':' + sn] = [{ tid, title: 'Show ' + id + ' S' + sn, mb: 1, labels: [], res: '1080p', total: 4 }];
    items.push({ src: 'tv', id, season: sn });
  });
  const [, sub] = await batchPost('u_alice00001', items);
  ok(sub.items.length === 18 && sub.items.every(x => x.result === 'created'), '请求中心一次提交 18 部（14 部电影 + 4 季剧集）', sub.items.map(x => x.result));
  const ids = sub.items.map(x => x.request.id);
  W.batchJobs = [4101, 4102];
  W.job[4101] = { finished: false, success: false, bytes: 0, total: 16e9 };
  W.job[4102] = { finished: false, success: false, bytes: 0, total: 2e9 };
  let maxF = 0, ticks = 0, sawParked = false, sawReady = false;
  /* over = 这一轮有几个子请求被预算挡回去（c.n 到不了 42 以上，光看 fetches ≤ 42 永远成立）；tfL = 开批那一轮之前传输收到的调用数。
     凑批之前 18 部一起清洗，一轮用满 42 个、最后一步被挡回去下一轮再做是正常的（看调度的先后），这里不查 */
  let tfL = 0;
  const tf0 = W.tf.length, push0 = W.push.length;
  for (; ticks < 40 && !W.batchCalls.length; ticks++){
    for (const t of [...W.tasks.keys()]) finishTask(t);
    tfL = W.tf.length;
    await tick();
    maxF = Math.max(maxF, lastTick().fetches);
    const rd = env.DB.db.prepare("SELECT next, data FROM tj_req WHERE stage = 'ready'").all().filter(x => JSON.parse(x.data).tag !== undefined);
    if (rd.length){ sawReady = true; if (rd.every(x => x.next > Date.now() + 5 * 60000)) sawParked = true; }
  }
  ok(W.batchCalls.length === 1, '清洗好的凑够 16 部：开一批（' + ticks + ' 轮）', { ticks, stages: env.DB.db.prepare('SELECT stage, COUNT(*) n FROM tj_req GROUP BY stage').all() });
  ok(sawReady && sawParked, '等待凑批的加好追踪码以后停着（不用每轮都排上）');
  ok(W.sync.some(x => x.tmdbs.length >= 16), '新请求核对片库：一次问完（不是 18 次）', W.sync.map(x => x.tmdbs.length));
  const bc = W.batchCalls[0];
  ok(bc.items.length === 16 && bc.transfers === 16 && bc.checkers === 16 && /^\d+$/.test(bc.key), 'batch-copy：16 部、Transfers 16、Checkers 16、key = 批次编号', { n: bc.items.length, t: bc.transfers, c: bc.checkers, key: bc.key });
  ok(bc.items.every(x => x.kind === 'dir' ? x.sub === 'ram2' && /^Show\./.test(x.item) : x.sub === '' && /\.mkv$/.test(x.item)) && bc.items.some(x => x.kind === 'dir'),
     '电影在 /auto（sub 空），剧集在 /auto/ram2（sub: ram2）', bc.items);
  ok(bc.items.every(x => /\[auto-(m|tv)\d+(s\d+)?-r\d+\]/.test(x.item)), '一批里的名字都带上了追踪码（在 ready 那一步加的）', bc.items.map(x => x.item));
  const tvId = JSON.parse(env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'tv:id'").get().v);
  const tvPush = W.push.slice(push0).filter(p => p.src === 'tv'), mvPush = W.push.slice(push0).filter(p => p.src === 'movie');
  ok(tvId.name === 'ram2' && tvId.parent === 'AUTO' && W.mkdirs.length === 1 && W.mkdirs[0].parent === 'AUTO' && W.mkdirs[0].name === 'ram2',
     'PikPak 上的 /auto/ram2：问影片库没有就建一个（只建一次，存 tj_kv）', { tvId, mk: W.mkdirs });
  ok(tvPush.length === 4 && tvPush.every(p => p.parent === tvId.id) && mvPush.every(p => p.parent === 'AUTO'), '剧集推进 /auto/ram2，电影照旧推进 /auto', W.push.slice(push0));
  ok(W.renames.some(([from, to]) => /^Show\.3001\.S01/.test(from) && /\[auto-tv3001s1-r\d+\]$/.test(to)), '剧集的追踪码在 /auto/ram2 里加', W.renames.filter(([f]) => /^Show/.test(f)));
  ok(maxF <= 42, '凑批之前每一轮的子请求都没超 42', maxF);
  const lt = lastTick(), opsL = W.tf.slice(tfL).map(x => x[0]), o0 = OVERS.length;
  ok(lt.over === 0 && opsL.filter(o => o === 'batch-copy').length === 1 && lt.batch && lt.batch.items === 16,
     '开批那一轮：一个 batch-copy 开 16 部，没有子请求被预算挡回去', { fetches: lt.fetches, over: lt.over, ops: opsL });

  /* 成员停在 copy、不用每轮排上；多的两部等下一批 */
  const members = env.DB.db.prepare('SELECT id, stage, next, bat FROM tj_req WHERE bat > 0').all();
  const bid1 = members[0].bat;
  ok(members.length === 16 && members.every(x => x.stage === 'copy' && x.bat === bid1 && x.next > Date.now() + 10 * 60000) && String(bid1) === bc.key,
     '16 个成员停在 copy（进度由批次一起改）', members);
  await tick();                                                   // 多的那两部也加好追踪码、停下
  W.job[4101] = { finished: false, success: false, bytes: 8e9, total: 16e9, speed: 50 * 1048576, eta: 160, transfers: 5, totalTransfers: 26 };
  const tfA = W.tf.length;
  await tick();
  const opsA = W.tf.slice(tfA).map(x => x[0]);
  ok(lastTick().due === 0 && opsA.filter(o => o === 'job').length === 1 && opsA.length === 1, '批量传输中：一轮只问一次作业进度，没有别的条目到期', { due: lastTick().due, ops: opsA });
  let app = (await mine()).filter(r => r.batch === bid1);
  ok(app.length === 16 && app.every(r => r.step === 4 && r.pct === 69 && r.label === '等待传输'), '成员的进度一起改：一半 → STEP 4 / 69%（带 batch）', app.map(r => r.pct));
  const waiting = (await mine()).filter(r => r.stage === 'ready');
  /* 2.9 改了这一条的 need（只在智能凑批开着时）：前面什么都没有了，这一批传完下一批就是这两部（2.6 的「前面没有」退路），
     need 说实话是 2；关了智能凑批照旧是固定的 16 */
  ok(waiting.length === 2 && waiting.every(r => r.step === 4 && r.pct === 60 && r.wait && r.wait.ready === 2 && r.wait.need === (SMART ? 2 : 16)), '多的两部等下一批：STEP 4「等待传输」，带 wait', waiting);
  ok(W.copyWhileBatch === 0 && !W.tf.slice(tf0).some(([op]) => op === 'copy'), '批量在传：没有一个单个传输');

  /* /app/flow：凑批进度和正在传的那一批；没变 304；实时进度缓存 5 秒 */
  const nLive = () => W.tf.filter(([op, b]) => op === 'job' && b.detail).length;
  const l0 = nLive();
  const [fs1, ft1, f1] = await flowGet('u_alice00001');
  const [fs2] = await flowGet('u_alice00001', ft1);
  const files = bc.items.reduce((s, x) => s + (x.kind === 'dir' ? 4 : 1), 0);
  /* 2.9 同上：智能凑批开着 need = 2（full 照旧 16，why 写着前面没有了、等这一批传完）；关了是 2.8 的 16、没有 full / why */
  ok(fs1 === 200 && f1.at > 0 && f1.poll === 5 && f1.gate.ready === 2 && f1.gate.mine === 2 &&
     (SMART ? f1.gate.need === 2 && f1.gate.full === 16 && /前面没有.*批量 #\d+ 在传/.test(f1.gate.why)
            : f1.gate.need === 16 && f1.gate.full === undefined && f1.gate.why === undefined) &&
     f1.batch && f1.batch.id === bid1 && f1.batch.stage === 'copy' && f1.batch.items === 16 && f1.batch.mine.length === 16 &&
     f1.batch.bytes === 8e9 && f1.batch.total === 16e9 && f1.batch.pct === 50 && f1.batch.speed === 50 * 1048576 && f1.batch.eta === 160 &&
     f1.batch.files.done === 5 && f1.batch.files.total === files && f1.batch.started > 0, '/app/flow：这一批 16 部、字节 / 速度 / 剩余时间 / 文件数、我的是哪几条，凑批 2 / ' + (SMART ? 2 : 16), f1);
  ok(fs2 === 304, '/app/flow 没变：304', fs2);
  ok(nLive() - l0 === 1, '实时进度缓存 5 秒：两次只问了一次传输 Worker', nLive() - l0);
  const [, , fb] = await flowGet('u_bob0000001');
  ok(fb.batch === null && fb.gate === null && fb.poll === 20 && !/Movie|Show|搏击|权力/.test(JSON.stringify(fb)), '3.1.3 /app/flow：批量、凑批里没有他自己的请求就都不给（自动拉片 / 别人的不广播），20 秒问一次', fb);
  ok((await call('GET', '/app/flow'))[0] === 401, '/app/flow 要登录');

  /* 批量里取消一部：这一批照常跑完 */
  const cancelId = members.find(x => ids.indexOf(x.id) < 14).id;
  const [, cc] = await call('POST', '/admin/api/req', { admin: true, body: { id: cancelId, act: 'cancel' } });
  ok(cc.request.state === 'cancelled' && !(W.stopped || []).includes(4101), '批量里取消一部：这一条取消了，作业照常跑', cc.request);

  /* 传完：成员一起去核对；多的两部开下一批（前面没有了） */
  W.job[4101] = { finished: true, success: true, bytes: 16e9, total: 16e9 };
  const badTv = bc.items.find(x => x.kind === 'dir');
  W.vbad.set('ram2/' + badTv.item, 2);                          // 这一季对不上两次 → 单个补传
  await tick();
  let st = env.DB.db.prepare('SELECT stage, COUNT(*) n FROM tj_req WHERE bat = ? GROUP BY stage').all(bid1);
  ok(st.find(x => x.stage === 'verify').n === 15 && st.find(x => x.stage === 'cancelled').n === 1, '传完：15 个成员一起去核对，取消的那条不核对', st);
  const clog = (await call('GET', '/admin/api/log?id=' + cancelId, { admin: true }))[1].items.map(l => l.msg);
  ok(clog.some(m => /已经取消，不核对、不删；它传到 Dropbox 的那份留在原处/.test(m)), '日志写清楚：取消的那部在 Dropbox 的那份留在原处', clog.slice(0, 3));
  ok(W.batchCalls.length === 2 && W.batchCalls[1].items.length === 2 && W.batchCalls[1].transfers === 16 && lastTick().batch && /前面没有/.test(lastTick().batch.why),
     '上一批传完：多的两部开下一批（前面没有还会清洗好的了）', { calls: W.batchCalls.length, why: lastTick().batch });
  const bid2 = env.DB.db.prepare('SELECT MAX(id) AS id FROM tj_batch').get().id;

  /* 一次核对一批：14 部一致 → 删 PikPak；那一季对不上 → 2 分钟后再核对 */
  const v0 = W.bverify.length, tfV = W.tf.length;
  await tick();
  const lv = lastTick(), opsV = W.tf.slice(tfV).map(x => x[0]);
  ok(lv.over === 0 && lv.fetches < 39 && opsV.filter(o => o === 'batch-verify').length === 1 && opsV.length <= 4,
     '核对那一轮：一个 batch-verify，总共没几个子请求（没碰到预算线、没被掐）', { fetches: lv.fetches, over: lv.over, ops: opsV });
  ok(W.bverify.length === v0 + 1 && W.bverify[v0].items.length === 15 && !W.tf.slice(tfV).some(([op]) => op === 'verify'),
     '核对：15 部一次 batch-verify（没有一个一个核对）', W.bverify.map(b => b.items.length));
  ok(W.bverify[v0].items.filter(x => x.kind === 'dir').every(x => x.sub === 'ram2'), 'batch-verify 里剧集带 sub');
  st = env.DB.db.prepare('SELECT stage, COUNT(*) n FROM tj_req WHERE bat = ? GROUP BY stage').all(bid1);
  ok(st.find(x => x.stage === 'purge').n === 14 && st.find(x => x.stage === 'verify').n === 1, '14 部一致 → 删 PikPak；那一季再核对一次', st);

  /* 删 PikPak：8 个一次（14 部 = 2 次）、云下载任务一次删完、片库一次问完 → 就绪；那一季还是对不上 → 等这一批传完单个补传 */
  const p0 = W.bpurge.length, del0 = W.pkCalls.filter(x => x === 'DELETE /drive/v1/tasks').length, s0 = W.sync.length, tfP = W.tf.length;
  await tick();
  const lp = lastTick(), opsP = W.tf.slice(tfP).map(x => x[0]);
  ok(lp.over === 0 && lp.fetches < 39 && opsP.filter(o => o === 'batch-purge').length === 2 && !opsP.includes('purge'),
     '删除那一轮：两个 batch-purge、没有单个删，没碰到预算线、没被掐', { fetches: lp.fetches, over: lp.over, ops: opsP });
  ok(W.bpurge.length === p0 + 2 && W.bpurge.slice(p0).map(b => b.items.length).join() === '8,6', '删 PikPak：8 个一次 batch-purge（14 部 = 2 次）', W.bpurge.slice(p0).map(b => b.items.length));
  ok(W.pkCalls.filter(x => x === 'DELETE /drive/v1/tasks').length === del0 + 1, '云下载任务一次删完');
  ok(W.sync.slice(s0).filter(x => x.items.length >= 14).length === 1 && W.sync.slice(s0).filter(x => x.items.length === 1).length === 0, '自动通过时问片库：14 部一次问完', W.sync.slice(s0).map(x => x.items.length));
  const done1 = (await mine()).filter(r => r.state === 'done');
  ok(done1.length === 14 && done1.every(r => r.pct === 100), '14 部就绪（App 100%）', done1.length);
  let bad = env.DB.db.prepare('SELECT id, stage, bat, data FROM tj_req WHERE tmdb = ? AND season = ?').get(...(() => { const m = /^Show\.(\d+)\.S0(\d)/.exec(badTv.item); return [+m[1], +m[2]]; })());
  ok(bad.stage === 'copy' && bad.bat === 0, '那一季两次都对不上：离开那一批，单个补传', bad);
  ok(lastTick().fetches <= 42, '核对 / 删除那一轮的子请求没超 42', lastTick().fetches);
  await tick();
  bad = env.DB.db.prepare('SELECT stage, note FROM tj_req WHERE id = ?').get(bad.id);
  ok(bad.stage === 'copy' && /批量 #\d+ 正在传/.test(bad.note) && W.copyWhileBatch === 0, '下一批还在传：单个补传排队等它传完', bad);

  /* 下一批传完：那一季才开始单个补传（带 sub）；之后一个一个核对 / 删除，全部就绪 */
  W.job[4102] = { finished: true, success: true, bytes: 2e9, total: 2e9 };
  const c0 = W.tf.filter(([op]) => op === 'copy').length;
  await tick();
  const solo = W.tf.filter(([op]) => op === 'copy').slice(c0);
  ok(solo.length === 1 && solo[0][1].sub === 'ram2' && solo[0][1].kind === 'dir' && W.copyWhileBatch === 0, '批量都传完了：那一季单个补传（带 sub: ram2）', solo);
  for (let i = 0; i < 15; i++){ await tick(); maxF = Math.max(maxF, lastTick().fetches); if (env.DB.db.prepare("SELECT COUNT(*) n FROM tj_req WHERE stage NOT IN ('done','cancelled')").get().n === 0) break; }
  const fin = env.DB.db.prepare('SELECT stage, COUNT(*) n FROM tj_req GROUP BY stage').all();
  ok(fin.find(x => x.stage === 'done').n === 17 && fin.find(x => x.stage === 'cancelled').n === 1 && fin.length === 2, '17 部全部就绪（取消的那部除外）', fin);
  ok(env.DB.db.prepare('SELECT COUNT(*) n FROM tj_batch WHERE ended = 0').get().n === 0, '两批都收尾了');
  ok(maxF <= 42, '整个流程每一轮的子请求都没超 42', maxF);
  ok(OVERS.length - o0 >= 10 && Math.max(...OVERS.slice(o0)) === 0, '从开批到全部就绪：没有一轮有子请求被预算挡回去（over 一直是 0）', OVERS.slice(o0));
  /* 剧集的每一个传输调用都带 sub: ram2 */
  const tvCalls = W.tf.slice(tf0).filter(([, b]) => b && (/^Show\./.test(b.dir || b.item || '') || (b.items || []).some(x => /^Show\./.test(x && x.item))));
  const ops = new Set(tvCalls.map(([op]) => op));
  ok(tvCalls.length && tvCalls.every(([, b]) => b.items ? b.items.filter(x => /^Show\./.test(x.item)).every(x => x.sub === 'ram2') : b.sub === 'ram2' && (b.to === undefined || b.to === 'ram2')),
     '剧集的每一个传输调用都带 sub: ram2', tvCalls.filter(([, b]) => !(b.items || b.sub === 'ram2')));
  ok(['organize', 'check', 'rename', 'batch-copy', 'batch-verify', 'batch-purge', 'copy', 'verify', 'purge'].every(o => ops.has(o)),
     '（整理、核对整季、改名、批量传输 / 核对 / 删除、单个补传 / 核对 / 删除都覆盖到了）', [...ops]);
  const [, , f3] = await flowGet('u_alice00001');
  ok(f3.batch === null && f3.poll === 20 && f3.gate === null, '都传完了：/app/flow 没有在传的批、没有他等着凑批的，20 秒问一次', f3);
}

/* ── 凑批的几条退路（假时钟）：老版本 App 的等 10 分钟、请求中心的等 30 分钟、这一次提交的都清洗好了、前面没有了、退避很久的不等 ── */
{
  let seq = 0;
  const seedReady = (n, bid = 0) => {
    const out = [];
    for (let i = 0; i < n; i++){
      const tmdb = 5000 + (seq++), t = Date.now();
      const r = env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
        VALUES ('movie', ?, 0, 'seed', '["u_alice00001"]', 'ready', '', ?, ?, ?, ?, ?, ?)`)
        .run(tmdb, JSON.stringify({ item: 'Seed.' + tmdb + '.[auto-m' + tmdb + '-r0].mkv', kind: 'file', tag: '' }), t, t, t, t + 3600e3, bid);
      out.push(Number(r.lastInsertRowid));
    }
    return out;
  };
  /* 前面还在云下载的（有进度、不出错，每 2 分钟看一次） */
  const seedUp = (bid = 0, next = 0) => {
    const tmdb = 5000 + (seq++), task = 'Tup' + tmdb, t = Date.now();
    W.tasks.set(task, { id: task, phase: 'PHASE_TYPE_RUNNING', progress: 50, file_id: 'nofile', file_name: 'up' });
    env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('movie', ?, 0, 'up', '["u_bob0000001"]', 'download', '', ?, ?, ?, ?, ?, ?)`).run(tmdb, JSON.stringify({ task, errs: next ? 3 : 0 }), t, t, t, next, bid);
  };
  const reset = () => { reset26(); for (const k of [...W.tasks.keys()]) if (k.startsWith('Tup')) W.tasks.delete(k); W.caps = ['sub', 'batch']; };
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchMax: 16, batchWait: 30, vpsSlots: 2 } });
  const launched = () => W.batchCalls.length;
  /* 2.9：第几轮开的批、为什么（开批那一轮的 tick:last.batch） */
  const runTicks = async (n) => { let at = 0, why = ''; for (let i = 1; i <= n; i++){ await tick(); if (!at && launched()){ at = i; why = (lastTick().batch || {}).why || ''; } } return { at, why }; };

  /* 老版本 App 一部一部提交的（bid = 0）：前面还有在下载的 → 最多等 10 分钟。
     2.9 曾经改了开着智能凑批时的结果（第 2 轮就开：卡在 50% 的那一部按开始下载以来的平均速度推，停住的时间也揉进速度里，6 分钟起预计 14 分钟）。
     2.9 复查改回 2.8 的结果（两遍都是这两条）：seedUp 那一部 3 分钟就到 50%，之后停住；速度现在量到最后一次有进度为止
     （没看的那几分钟不再乘上 (1 − p) ÷ p，见审查结论 ②），停了 6 分钟还不到「停住了」的 10 分钟（dlQuiet），预计照样赶得上；
     第 3 轮（9 分钟）它已经「该好了还没好」，预计比最晚开批晚 1 分钟，可离最晚开批只剩不到 1 分钟，早开省不了几分钟，
     算它赶得上（smartGain，审查结论 ④）→ 等到 10 分钟。老版本 App 最多就等 10 分钟，停住要 10 分钟才认得出来，这种情形和 2.8 一样 */
  reset(); seedReady(3); seedUp();
  for (let i = 0; i < 3; i++) await tick();
  ok(launched() === 0, '老版本 App 提交的 3 部、前面还有在下载的：先等（9 分钟）', lastTick());
  await tick();
  ok(launched() === 1 && W.batchCalls[0].items.length === 3 && /最早的一部等了 1[0-9] 分钟/.test(lastTick().batch.why), '等了 10 分钟以上：有几部传几部', lastTick().batch);

  /* 请求中心提交的（bid > 0）、这一次提交的还有在下载的 → 等 30 分钟。
     2.9：卡在 50% 的那一部第 5 轮（15 分钟）就不等了 → 那时就开（2.8 干等到 30 分钟）。
     2.9 复查：断言不变，原因换了 —— 以前是停住的时间揉进平均速度、越推越晚，过了最晚开批；现在是最后一次有进度到现在超过 10 分钟 = 停住了 */
  reset(); seedReady(3, 7); seedUp(7);
  if (!SMART){
    for (let i = 0; i < 9; i++) await tick();
    ok(launched() === 0, '请求中心提交的、同一次提交还有在下载的：等（28 分钟）');
    await tick();
    ok(launched() === 1 && /最早的一部等了 3[0-9] 分钟/.test(lastTick().batch.why), '等了 30 分钟以上：有几部传几部', lastTick().batch);
  } else {
    const r = await runTicks(10);
    ok(r.at === 5 && /^智能凑批：/.test(r.why), '2.9 智能凑批：同一次提交还有一部卡在 50%，预计 30 分钟里清洗不好的那一刻就开（第 5 轮），不干等到 30 分钟', r);
    ok(launched() === 1 && W.batchCalls[0].items.length === 3, '2.9：开了就是一批，后面几轮不再开', W.batchCalls.length);
  }

  /* 这一次提交的都清洗好了（别人的提交还在下载）：不用等 */
  reset(); seedReady(3, 9); seedUp(10);
  await tick();
  ok(launched() === 1 && W.batchCalls[0].items.length === 3 && /这一次提交的都清洗好了/.test(lastTick().batch.why), '这一次提交的都清洗好了：马上开（别人的还在下载也不等）', lastTick().batch);

  /* 前面没有还会清洗好的了 / 前面的都在长时间退避 */
  reset(); seedReady(2);
  await tick();
  ok(launched() === 1 && /前面没有/.test(lastTick().batch.why), '前面什么都没有了：马上开', lastTick().batch);
  reset(); seedReady(2); seedUp(0, Date.now() + 3600e3);
  await tick();
  ok(launched() === 1 && /前面没有/.test(lastTick().batch.why), '前面的在退避一小时：不等它', lastTick().batch);

  /* 凑够 16 部：一批 16 部，多的等下一批；一次只跑一批 */
  reset(); seedReady(17); seedUp();
  W.batchJobs = [4201]; W.job[4201] = { finished: false, success: false, bytes: 0, total: 1 };
  await tick();
  ok(launched() === 1 && W.batchCalls[0].items.length === 16 && /凑够 16 部/.test(lastTick().batch.why) &&
     env.DB.db.prepare("SELECT COUNT(*) n FROM tj_req WHERE stage = 'ready'").get().n === 1, '凑够 16 部：一批 16 部，多的那部等下一批', lastTick().batch);
  seedReady(16);
  await tick(); await tick();
  ok(launched() === 1, '一批在传：不开第二批（一次只跑一批）', W.batchCalls.length);

  /* 单个传输还在跑：3.3.7 起看共用预算（rclone 的内存由预算管着，3.1）——一个文件占 1 路、空出 15 路：照开，transfers = 15
     （以前一律等单个传完：线上两部 60 GB 的 REMUX 走 WebDAV 0.1 MB/s，22 部等着开不了批） */
  reset(); seedReady(2);
  env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('movie', 5999, 0, 'solo', '["u_bob0000001"]', 'copy', '', '{"item":"solo.mkv","kind":"file","tag":"","job":501}', 1, 1, 1, ?)`).run(Date.now() + 60e3);
  W.job[501] = { finished: false, success: false, bytes: 1, total: 10 };
  await tick();
  // 3.3.8：在传的单个每分钟问一次进度（next 总在 10 分钟以内）：不算「排队的单个传输」
  ok(launched() === 1 && W.batchCalls[0].transfers === 15, '3.3.7 / 3.3.8：单个传输在跑（每分钟问一次进度）、预算空出 15 路：照开批，transfers = 15', { calls: W.batchCalls, why: lastTick().gate && lastTick().gate.why });
  W.job[501] = { finished: true, success: true, bytes: 10, total: 10 };
  env.DB.db.prepare("UPDATE tj_req SET next = 0 WHERE tmdb = 5999").run();
  await tick(); await tick();
  ok(launched() === 1, '单个传完了：开批');

  /* VPS 熔断中：不开批 */
  reset(); seedReady(2);
  await call('POST', '/admin/api/links', { admin: true, body: {} });          // 面板「测试连接」顺手记下传输 Worker 会什么
  env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('health', ?, 0) ON CONFLICT(k) DO UPDATE SET v = excluded.v")
    .run(JSON.stringify({ vps: { fails: 0, trips: 1, open: Date.now() + 3600e3, err: 'HTTP 523', ok: 0, bad: Date.now() } }));
  const tfB = W.tf.length;
  await tick();
  ok(launched() === 0 && W.tf.length === tfB, 'VPS 熔断中：不开批，一次都不碰 VPS');
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'health'");
  await tick();
  ok(launched() === 1, '熔断过了：开批');

  /* 一次给 4 部加追踪码：/auto 只列一次 */
  reset();
  const ids = [];
  for (let i = 0; i < 4; i++){
    const fid = 'tagf' + i, name = 'Tagme' + i + '.2019.1080p.mkv', tmdb = 5900 + i;
    W.files.set(fid, { id: fid, name, kind: 'drive#file', parent_id: 'AUTO', size: '100', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
    ids.push(Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('movie', ?, 0, 'tag', '["u_alice00001"]', 'ready', '', ?, 1, 1, ?, 0, 0)`).run(tmdb, JSON.stringify({ item: name, kind: 'file', file: fid }), Date.now()).lastInsertRowid));
  }
  const ls0 = W.pkCalls.filter(x => x === 'GET /drive/v1/files').length, pa0 = W.renames.length;
  await tick();
  ok(W.pkCalls.filter(x => x === 'GET /drive/v1/files').length - ls0 === 1 && W.renames.length - pa0 === 4, '4 部一起加追踪码：/auto 这一轮只列一次', { list: W.pkCalls.filter(x => x === 'GET /drive/v1/files').length - ls0 });
  ok(launched() === 1 && W.batchCalls[0].items.every(x => /\[auto-m59\d\d-r\d+\]\.mkv$/.test(x.item)), '加好追踪码的这一轮就开批（前面没有了）', W.batchCalls[0] && W.batchCalls[0].items);

  /* rclone 不认筛选规则（409 nofilter）：这一批退回一个一个传，6 小时内都一个一个传 */
  reset(); seedReady(2);
  W.nofilter = true;
  const c0 = W.tf.filter(([op]) => op === 'copy').length;
  await tick();
  const solo = W.tf.filter(([op]) => op === 'copy').slice(c0);
  const b0 = env.DB.db.prepare('SELECT * FROM tj_batch ORDER BY id DESC LIMIT 1').get();
  ok(solo.length === 2 && b0.ended > 0 && /nofilter/.test(JSON.parse(b0.data).off) && env.DB.db.prepare('SELECT COUNT(*) n FROM tj_req WHERE bat > 0').get().n === 0,
     '409 nofilter：这一批收尾，两部当场退回一个一个传', { solo, b0 });
  const caps = JSON.parse(env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'tf:caps'").get().v);
  ok(caps.nofilter > Date.now() + 5 * 3600e3, '记下 rclone 不认筛选规则（6 小时）', caps);
  const health = JSON.parse(env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'health'").get()?.v || '{}');
  ok(!(health.vps && health.vps.fails), '409 nofilter 不算 VPS 坏了（不进熔断）', health.vps);
  seedReady(2);
  const nb = W.batchCalls.length, c1 = W.tf.filter(([op]) => op === 'copy').length;
  W.copyJobs = [];
  await tick();
  ok(W.batchCalls.length === nb && W.tf.filter(([op]) => op === 'copy').length - c1 >= 1, '之后等着的直接一个一个传，不再试批量');
  W.nofilter = false;
  reset();
}

/* ── 批量传输的看门狗：开作业时 VPS 抖了（同一个 key 再开）、作业号没记下来（认出正在跑的）、一小时没进展、作业丢了 ── */
{
  reset26();
  W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchWait: 600, vpsSlots: 2 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });        // 先记下传输 Worker 会批量
  for (let i = 0; i < 2; i++){
    const t = Date.now();
    env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('movie', ?, 0, 'w', '["u_alice00001"]', 'ready', '', ?, ?, ?, ?, ?, 0)`).run(6200 + i, JSON.stringify({ item: 'W' + i + '.mkv', kind: 'file', tag: '' }), t, t, t, t + 3600e3);
  }
  const bcs = () => W.tf.filter(([op]) => op === 'batch-copy').map(x => x[1]);
  const n0 = bcs().length;
  W.tfDown = 1;                                                 // 开作业的那一下 VPS 抖了
  await tick();
  let b = env.DB.db.prepare('SELECT * FROM tj_batch ORDER BY id DESC LIMIT 1').get();
  ok(bcs().length === n0 + 1 && W.batchCalls.length === 0 && b && !JSON.parse(b.data).job && b.ended === 0 &&
     env.DB.db.prepare("SELECT COUNT(*) n FROM tj_req WHERE stage = 'copy' AND bat = ?").get(b.id).n === 2, '开作业时 VPS 抖了：批次和成员记下了，作业还没开', b);
  W.batchJobs = [4301]; W.job[4301] = { finished: false, success: false, bytes: 100, total: 2e9 };
  await tick();
  b = env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(b.id);
  ok(JSON.parse(b.data).job === 4301 && bcs().slice(n0).every(x => x.key === String(b.id)), '下一轮同一个 key 再开，开成了', bcs().slice(n0).map(x => x.key));
  /* 作业号没记下来（这边超时了，那边其实开了）：同一个 key 再开 → 传输 Worker 认出正在跑的那个，不开第二个 */
  env.DB.db.prepare("UPDATE tj_batch SET data = json_set(data, '$.job', 0, '$.tryAt', 0) WHERE id = ?").run(b.id);
  const calls0 = W.batchCalls.length;
  await tick();
  b = env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(b.id);
  ok(JSON.parse(b.data).job === 4301 && W.batchCalls.length === calls0, '作业号丢了：同一个 key 认出正在跑的作业（reused），没开第二个', JSON.parse(b.data));
  const blog = (await call('GET', '/admin/api/log?id=0', { admin: true }))[1].items.map(l => l.msg);
  ok(blog.some(m => /接上了正在跑的传输作业 4301/.test(m)), '日志：接上了正在跑的作业', blog.slice(0, 3));
  /* 一小时没有新字节：停掉重开（rclone 跳过传完的） */
  await tick();                                                 // 问到 100 字节
  advance(61 * 60000);
  await tick();                                                 // 一小时后还是 100 字节
  ok((W.stopped || []).includes(4301), '批量传输一小时没进展：停掉作业', W.stopped);
  W.job[4301].finished = true;                                  // 停掉了
  W.batchJobs = [4302]; W.job[4302] = { missing: 1, finished: true, success: false, error: 'job not found' };
  await tick();
  b = env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(b.id);
  ok(JSON.parse(b.data).job === 4302 && JSON.parse(b.data).ctries === 1, '停掉以后重开（同一批、同一个 key）', JSON.parse(b.data));
  /* 作业丢了（VPS 重启）：从断点重开 */
  W.batchJobs = [4303]; W.job[4303] = { finished: false, success: false, bytes: 5, total: 2e9 };
  await tick(); await tick();
  b = env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(b.id);
  ok(JSON.parse(b.data).job === 4303 && JSON.parse(b.data).lost === 1, '作业丢了：从断点重开', JSON.parse(b.data));
  const mem = env.DB.db.prepare('SELECT stage FROM tj_req WHERE bat = ?').all(b.id);
  ok(mem.length === 2 && mem.every(x => x.stage === 'copy'), '这期间成员一直停在批量里，没有一个单个传输', mem);
  W.job[4303] = { finished: true, success: true, bytes: 2e9, total: 2e9 };
  await tick();
  ok(env.DB.db.prepare('SELECT COUNT(*) n FROM tj_req WHERE bat = ? AND stage = \'verify\'').get(b.id).n === 2, '传完：一起去核对');
  reset26();
}

/* ── 面板操作：等待凑批的取消 / 重试 / 换规格；批量里的重试；中途关掉批量传输 ── */
{
  reset26();
  W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchWait: 600 } });
  const seed = (tmdb, stage, data, extra = '') => {
    const fid = 'pf' + tmdb, tid = 'pt' + tmdb;
    W.files.set(fid, { id: fid, name: data.item, kind: 'drive#file', parent_id: 'AUTO', size: '1', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
    W.tasks.set(tid, { id: tid, phase: 'PHASE_TYPE_RUNNING', progress: 100, file_id: fid, file_name: data.item });
    W.versions['movie:' + tmdb] = [{ tid: 30, title: 'A', mb: 1, labels: [], res: '1080p' }, { tid: 31, title: 'B', mb: 1, labels: [], res: '1080p' }];
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bat)
      VALUES ('movie', ?, 0, 'p', '["u_alice00001"]', ?, '', ?, 1, 1, 1, ?, ?)`).run(tmdb, stage, JSON.stringify({ file: fid, task: tid, cur: { tid: 30, t: 'A' }, tried: [], vers: W.versions['movie:' + tmdb].map(v => ({ ...v, t: v.title })), versAt: Date.now(), ...data }),
      Date.now() + 3600e3, extra || 0).lastInsertRowid);
  };
  const act = async (id, a) => (await call('POST', '/admin/api/req', { admin: true, body: { id, act: a } }))[1];
  /* 换规格：等待凑批的也能换（PikPak 那份删掉、追踪码忘掉，下一个规格重新加） */
  const s1 = seed(6101, 'ready', { item: 'P1.[auto-m6101-r1].mkv', kind: 'file', tag: '[auto-m6101-r1]' });
  const k1 = await act(s1, 'skip');
  const r1 = JSON.parse(env.DB.db.prepare('SELECT data FROM tj_req WHERE id = ?').get(s1).data);
  ok(k1.request.stage === 'queued' && W.files.get('pf6101').trashed && r1.tag === undefined && r1.tried.includes(30), '等待凑批的换规格：删 PikPak 那份、忘掉追踪码、记下试过', { k1, r1 });
  /* 取消：PikPak 那份删掉；重试从推送那一步重来 */
  const s2 = seed(6102, 'ready', { item: 'P2.[auto-m6102-r2].mkv', kind: 'file', tag: '[auto-m6102-r2]' });
  const c2 = await act(s2, 'cancel');
  ok(c2.request.state === 'cancelled' && W.files.get('pf6102').trashed && !W.tasks.has('pt6102'), '等待凑批的取消：PikPak 上的任务和文件一起删', c2.request);
  const t2 = await act(s2, 'retry');
  ok(t2.request.stage === 'queued' && t2.request.state === 'active', '取消后重试：从推送那一步重来（PikPak 那份已经删了）', t2.request);
  /* 批量里取消的重试：离开那一批，回去等凑批 */
  const s3 = seed(6103, 'cancelled', { item: 'P3.[auto-m6103-r3].mkv', kind: 'file', tag: '[auto-m6103-r3]', batch: 99, lastStage: 'copy' }, 99);
  const t3 = await act(s3, 'retry');
  const r3 = env.DB.db.prepare('SELECT bat, data FROM tj_req WHERE id = ?').get(s3);
  ok(t3.request.stage === 'ready' && r3.bat === 0 && JSON.parse(r3.data).batch === undefined && !t3.request.batch, '批量里取消的重试：离开那一批，回去等凑批', { t3: t3.request, r3 });
  /* 中途关掉批量传输：等着的直接一个一个传 */
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false } });
  W.copyJobs = [];
  const c0 = W.tf.filter(([op]) => op === 'copy').length;
  await tick();
  ok((await one(s3)).stage === 'copy' && W.tf.filter(([op]) => op === 'copy').length > c0 && W.batchCalls.length === 0, '关掉批量传输：等待凑批的直接单个传', await one(s3));
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true } });
  for (const k of ['pt6101', 'pt6102', 'pt6103']) W.tasks.delete(k);
}

/* ── 发行检查（关了自动通过）：剧集区的名字放在 tv 里一起问 ── */
{
  reset26();
  W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: false } });
  const ins = (tmdb, data) => Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES (?, ?, ?, 'r', '["u_alice00001"]', 'release', '', ?, 1, 1, 1, 0)`).run(data.sub ? 'tv' : 'movie', tmdb, data.sub ? 1 : 0, JSON.stringify(data)).lastInsertRowid);
  W.exists = new Set(['Rel.Movie.mkv']); W.existsTv = new Set(['Rel.Show.A']);
  const m = ins(6001, { item: 'Rel.Movie.mkv', kind: 'file', tag: '' });
  const a = ins(6002, { item: 'Rel.Show.A', kind: 'dir', sub: 'ram2', tag: '' });
  const b = ins(6003, { item: 'Rel.Show.B', kind: 'dir', sub: 'ram2', tag: '' });
  const e0 = W.tf.length;
  await tick();
  const ex = W.tf.slice(e0).filter(([op]) => op === 'exists');
  ok(ex.length === 1 && ex[0][1].items.join() === 'Rel.Movie.mkv' && ex[0][1].tv.join() === 'Rel.Show.A,Rel.Show.B', '发行检查一次问完：电影在 items，剧集区的在 tv', ex);
  ok((await one(m)).stage === 'release' && (await one(a)).stage === 'release' && (await one(b)).state === 'done', '还在 dropbox:auto/ram2 的接着等，不在了的已发行');
  env.DB.db.exec('DELETE FROM tj_req');
  await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: true } });
}

/* ── 传输 Worker 是老版本（909：ping 里没有 caps）：剧集照旧放 /auto、一个一个传，什么都不带 sub ── */
{
  reset26();
  W.caps = null;
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true } });
  W.lib = { mode: 404, seen: new Set() };
  W.copyJobs = []; W.job[88] = { finished: true, success: true, bytes: 1, total: 1 };
  const tf0 = W.tf.length, push0 = W.push.length;
  const mv = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 2000 } }))[1].request;
  const tv = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'tv', id: 3002, season: 1 } }))[1].request;
  ok(!mv.bid && !tv.bid, '老版本 App 一部一部提交：没有 bid');
  for (let i = 0; i < 14; i++){
    for (const t of [...W.tasks.keys()]) finishTask(t);
    await tick();
    if ((await one(mv.id)).state === 'done' && (await one(tv.id)).state === 'done') break;
  }
  ok((await one(mv.id)).state === 'done' && (await one(tv.id)).state === 'done', '老版本传输 Worker：照样一部一部传完、就绪', [await one(mv.id), await one(tv.id)]);
  const calls = W.tf.slice(tf0);
  ok(calls.some(([op]) => op === 'ping') && !calls.some(([op]) => op.startsWith('batch-')), '问过 ping，没有 caps：不用批量接口', [...new Set(calls.map(x => x[0]))]);
  ok(calls.every(([, b]) => !b || b.sub === undefined) && W.push.slice(push0).every(p => p.parent === 'AUTO'), '剧集照旧放 /auto，调用里不带 sub', W.push.slice(push0));
  ok(calls.some(([op, b]) => op === 'copy' && b.kind === 'dir') && calls.some(([op, b]) => op === 'copy' && b.kind === 'file'), '电影、剧集都走单个传输');
  const logs = (await call('GET', '/admin/api/log?id=' + mv.id, { admin: true }))[1].items.map(l => l.msg);
  ok(!logs.some(m => /等待凑批/.test(m)), '老版本：不进「等待凑批」');
  W.caps = ['sub', 'batch'];
}

/* ── 2.6 的几处细节：补传先传完再开下一批、加追踪码读回来之前被掐、第二个在传的批次、跟上等待凑批的带 wait ── */
{
  reset26();
  W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchMax: 16, batchWait: 600, vpsSlots: 2, tagNames: true } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });        // 先记下传输 Worker 会批量
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 7000 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, extra.since ?? t, extra.next ?? t + 3600e3, extra.bid ?? 0, extra.bat ?? 0).lastInsertRowid);
  };
  const launched = () => W.batchCalls.length;

  /* 批量里对不上、排着队的单个补传：先开它（每一轮单个先挑路数，不会一批接一批开、它一直排不上）。
     3.3.8 起它开了以后共用预算里还空得出 8 路以上，下一批同一轮也开（以前严格轮流：等它传完才开） */
  for (let i = 0; i < 2; i++) ins('ready', { item: 'Rd' + i + '.mkv', kind: 'file', tag: '' });
  const solo = ins('copy', { item: 'Solo.mkv', kind: 'file', tag: '', vtries: 1, rode: 3 }, { next: 0 });
  W.copyJobs = [91]; W.job[91] = { finished: true, success: true, bytes: 5, total: 5 };
  const c0 = W.tf.filter(([op]) => op === 'copy').length;
  await tick();
  ok(W.tf.filter(([op]) => op === 'copy').length === c0 + 1 && launched() === 1 && W.batchCalls[0].transfers === 15 && W.batchCalls[0].items.length === 2,
     '3.3.8：排着队的补传先开传；它开了以后共用预算还空 15 路，下一批这一轮也开（transfers = 15）', { launched: launched(), calls: W.batchCalls, solo: await one(solo) });
  await tick();
  ok((await one(solo)).stage !== 'copy', '补传传完了：去核对（那一批照传）', { solo: (await one(solo)).stage });
  /* 退避很久的单个传输（一直出错的）不挡着开批 */
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  for (let i = 0; i < 2; i++) ins('ready', { item: 'Rb' + i + '.mkv', kind: 'file', tag: '' });
  ins('copy', { item: 'Stuck.mkv', kind: 'file', tag: '', errs: 4 }, { next: Date.now() + 3600e3 });
  await tick();
  ok(launched() === 1, '退避一小时的单个传输不挡着开批');

  /* 加追踪码：PikPak 改了名、读回来那一下失败（或者子请求用完了）→ 新名字已经记下，下一轮不再改、不拿旧名字去找 */
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  W.files.set('tg1', { id: 'tg1', name: 'Tagcut.2018.1080p.mkv', kind: 'drive#file', parent_id: 'AUTO', size: '10', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
  const tg = ins('ready', { item: 'Tagcut.2018.1080p.mkv', kind: 'file', file: 'tg1' }, { next: 0 });
  const rn0 = W.renames.length;
  W.fileGetDown = 1;
  await tick();
  let d = JSON.parse(env.DB.db.prepare('SELECT data FROM tj_req WHERE id = ?').get(tg).data);
  ok(W.renames.length === rn0 + 1 && /\[auto-m\d+-r\d+\]\.mkv$/.test(d.item) && d.tag === undefined && launched() === 0,
     '改了名、读回来失败：新名字先记下（追踪码还没确认，不开批）', d);
  advance(5 * 60000);
  await tick();
  d = JSON.parse(env.DB.db.prepare('SELECT data FROM tj_req WHERE id = ?').get(tg).data);
  ok(W.renames.length === rn0 + 1 && d.tag && d.item.includes(d.tag) && launched() === 1 && W.batchCalls[0].items[0].item === d.item,
     '下一轮：名字里已经有追踪码，不再改名，用新名字开批', { d, b: W.batchCalls[0] });
  W.fileGetDown = 0;

  /* 面板「推进一轮」和定时任务撞上、开出了第二个在传的批次：前面那一批传完之前不动它（不会被当成传完了去核对），之后再开 */
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  for (let i = 0; i < 2; i++) ins('ready', { item: 'Ra' + i + '.mkv', kind: 'file', tag: '' });
  W.batchJobs = [4501, 4502]; W.job[4501] = { finished: false, success: false, bytes: 1, total: 2e9 }; W.job[4502] = { finished: false, success: false, bytes: 1, total: 1e9 };
  await tick();
  const b1 = env.DB.db.prepare('SELECT id FROM tj_batch ORDER BY id DESC LIMIT 1').get().id;
  const t = Date.now();
  const b2 = Number(env.DB.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[]', '{}', ?, ?)").run(t, t).lastInsertRowid);
  const m2 = ins('copy', { item: 'Second.mkv', kind: 'file', tag: '', batch: b2 }, { bat: b2 });
  await tick();
  ok(env.DB.db.prepare('SELECT stage FROM tj_batch WHERE id = ?').get(b2).stage === 'copy' && (await one(m2)).stage === 'copy' && launched() === 1,
     '第二个在传的批次：前面那一批还在传，原样不动', { b2: env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(b2), m2: (await one(m2)).stage });
  W.job[4501] = { finished: true, success: true, bytes: 2e9, total: 2e9 };
  await tick();
  await tick();
  ok(launched() === 2 && W.batchCalls[1].key === String(b2) && W.batchCalls[1].items.map(x => x.item).join() === 'Second.mkv' && (await one(m2)).stage === 'copy',
     '前面那一批传完：再开第二个（key = 它自己的编号）', { calls: W.batchCalls.map(x => x.key), b1, b2 });

  /* 请求中心提交时跟上了一条在等待凑批的：回包里一样带 wait */
  reset26(); W.caps = ['sub', 'batch'];
  const t2 = Date.now();
  env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('movie', 7900, 0, 'w', '["u_alice00001"]', 'ready', '', '{"item":"W.mkv","kind":"file","tag":""}', ?, ?, ?, ?)`).run(t2, t2, t2, t2 + 3600e3);
  const [, jb] = await batchPost('u_bob0000001', [{ src: 'movie', id: 7900 }]);
  ok(jb.items[0].result === 'joined' && jb.items[0].request.stage === 'ready' && jb.items[0].request.wait && jb.items[0].request.wait.ready === 1 &&
     jb.items[0].request.wait.need === 16 && jb.items[0].request.pct === 60, '跟上等待凑批的：回包带 wait（1 / 16），STEP 4 的 60%', jb.items[0]);
  reset26();
}

/* ── 2.6 一次只跑一批：在传的批次单独查（收尾中的再多也挤不掉它）、排在后面的也在 copy 的成员接着停、库里也挡住第二批 ── */
{
  const PARK = 15 * 60000;                                      // LIMIT.memberPark：batchGate 把成员停这么久
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 8000 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, extra.since ?? t, extra.next ?? t + 3600e3, extra.bid ?? 0, extra.bat ?? 0).lastInsertRowid);
  };
  const newBatch = (stage, data = {}) => {
    const t = Date.now();
    return Number(env.DB.db.prepare('INSERT INTO tj_batch (stage, items, data, created, updated) VALUES (?, ?, ?, ?, ?)').run(stage, '[]', JSON.stringify(data), t, t).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const bstage = (id) => env.DB.db.prepare('SELECT stage, ended FROM tj_batch WHERE id = ?').get(id);
  const running = () => Object.entries(W.batchRun).filter(([, id]) => W.job[id] && W.job[id].finished === false).map(([k]) => k);
  const setup = async () => {
    reset26(); W.caps = ['sub', 'batch'];
    await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchMax: 16, batchWait: 600, vpsSlots: 2, tagNames: true, autoReady: true } });
    await call('POST', '/admin/api/links', { admin: true, body: {} });      // 先记下传输 Worker 会批量
  };

  /* 收尾中的批次 22 批（成员删 PikPak 一直出错，退避 8 小时）+ 正在传的那一批（编号最大）+ 两部等着凑批 + 一条排队的单个补传 */
  await setup();
  const old = [];
  for (let i = 0; i < 22; i++){
    const id = newBatch('purge'); old.push(id);
    if (i < 21) ins('purge', { item: 'Old' + i + '.mkv', kind: 'file', tag: '', errs: 5 }, { bat: id, next: Date.now() + 8 * 3600e3 });
  }
  const t0 = Date.now();
  const run = newBatch('copy', { job: 4601, started: t0, cbAt: t0, cb: 1 });
  W.job[4601] = { finished: false, success: false, bytes: 5e8, total: 2e9 }; W.batchRun[String(run)] = 4601;
  const mem = [0, 1].map(i => ins('copy', { item: 'Run' + i + '.mkv', kind: 'file', tag: '', batch: run }, { bat: run, next: t0 + PARK }));
  for (let i = 0; i < 2; i++) ins('ready', { item: 'Next' + i + '.mkv', kind: 'file', tag: '' });
  const recopy = ins('copy', { item: 'Recopy.mkv', kind: 'file', tag: '', vtries: 1, rode: old[0] }, { next: 0 });
  W.copyJobs = [92]; W.job[92] = { finished: false, success: false, bytes: 1, total: 9 };
  const tfA = W.tf.length;
  await tick();
  const opsA = W.tf.slice(tfA);
  ok(W.batchCalls.length === 0 && opsA.filter(([op, b]) => op === 'job' && b.jobid === 4601).length === 1 && !opsA.some(([op]) => op === 'copy') && W.copyWhileBatch === 0,
     '收尾中的批次有 22 批：正在传的那一批照样认得出（问了它的作业，没开第二批，没开单个传输）', opsA.map(x => x[0]));
  ok(new RegExp('批量 #' + run + ' 正在传').test(row(recopy).note), '排队的单个补传：等正在传的那一批', row(recopy).note);
  ok(bstage(old[21]).stage === 'done' && bstage(old[21]).ended > 0 && bstage(old[0]).stage === 'purge',
     '收尾中的批次一批不漏：最新的那批（成员都走完了）也收尾了，不只看最早的 20 批', { first: bstage(old[0]), last: bstage(old[21]) });
  for (let i = 0; i < 7; i++){ W.job[4601].bytes += 1e8; await tick(); }   // 22 分钟：成员停满 15 分钟醒过来一次
  const polls = W.tf.slice(tfA).filter(([op, b]) => op === 'job' && b.jobid === 4601).length;
  ok(mem.every(id => row(id).stage === 'copy' && row(id).bat === run && row(id).d.batch === run) && polls === 8 && W.batchCalls.length === 0 && W.copyWhileBatch === 0,
     '22 分钟里每轮都问这一批的作业；成员醒过来也接着停着，不提前去核对', { polls, mem: mem.map(row).map(x => x.stage), calls: W.batchCalls.map(x => x.key) });
  W.job[4601] = { finished: true, success: true, bytes: 2e9, total: 2e9 };
  await tick();
  ok(mem.every(id => row(id).stage === 'verify') && bstage(run).stage === 'verify', '这一批传完：成员一起去核对');
  await tick();
  ok(W.tf.some(([op, b]) => op === 'copy' && b.item === 'Recopy.mkv') && W.copyWhileBatch === 0, '没有在传的批了：排队的单个补传才开传');

  /* 排在后面、也在 copy 的第二批（以前面板「推进一轮」撞上定时任务开出来的）：成员按 memberPark 停着、醒过来不提前去核对；
     前面那一批传完时有等着凑批的，也先开第二批的作业，不凑第三批（不会两个作业一起跑） */
  await setup();
  for (let i = 0; i < 2; i++) ins('ready', { item: 'Ra' + i + '.mkv', kind: 'file', tag: '' });
  W.batchJobs = [4501, 4502, 4503];
  for (const j of [4501, 4502, 4503]) W.job[j] = { finished: false, success: false, bytes: 1, total: 1e9 };
  await tick();
  const b1 = env.DB.db.prepare('SELECT MAX(id) AS id FROM tj_batch').get().id;
  const b2 = newBatch('copy');
  const m2 = ins('copy', { item: 'Second.mkv', kind: 'file', tag: '', batch: b2 }, { bat: b2, next: Date.now() + PARK });
  const wait = [0, 1].map(i => ins('ready', { item: 'Rc' + i + '.mkv', kind: 'file', tag: '' }));
  let most = 0;
  for (let i = 0; i < 7; i++){ W.job[4501].bytes += 1e8; await tick(); most = Math.max(most, running().length); }
  const l2 = (await call('GET', '/admin/api/log?id=' + m2, { admin: true }))[1].items.map(l => l.msg);
  ok(row(m2).stage === 'copy' && row(m2).bat === b2 && row(m2).d.batch === b2 && bstage(b2).stage === 'copy' && !l2.some(m => /核对/.test(m)) &&
     W.batchCalls.map(x => x.key).join() === String(b1), '第二批的成员停满 15 分钟醒过来：自己那一批还没开，接着停着（不去核对）', { m2: row(m2), l2 });
  ok(new RegExp('批量 #' + b2 + ' 排队：等批量 #' + b1).test(row(m2).note), '面板上写着第二批在排队', row(m2).note);
  const [, , fw] = await flowGet('u_alice00001');
  ok(fw.batch && fw.batch.id === b1 && fw.batch.stage === 'copy', '/app/flow 给的是正在传的那一批（不是排在后面的）', fw.batch);
  const [, sw] = await call('GET', '/admin/api/state', { admin: true });
  ok(sw.batch && sw.batch.id === b1 && sw.slots.batch === b1, '面板的系统卡也是正在传的那一批', sw.batch);
  W.job[4501] = { finished: true, success: true, bytes: 1e9, total: 1e9 };
  await tick(); most = Math.max(most, running().length);
  ok(W.batchCalls.length === 1 && env.DB.db.prepare("SELECT COUNT(*) n FROM tj_batch WHERE ended = 0 AND stage = 'copy'").get().n === 1 &&
     wait.every(id => row(id).stage === 'ready' && row(id).bat === 0), '第一批传完：等着凑批的不凑第三批（第二批还在 copy）', { calls: W.batchCalls.map(x => x.key), wait: wait.map(row).map(x => x.stage) });
  await tick(); most = Math.max(most, running().length);
  ok(W.batchCalls.length === 2 && W.batchCalls[1].key === String(b2) && running().join() === String(b2), '下一轮开第二批的作业（key = 它自己的编号）', { calls: W.batchCalls.map(x => x.key), running: running() });
  W.job[4502] = { finished: true, success: true, bytes: 1e9, total: 1e9 };
  await tick(); most = Math.max(most, running().length);
  ok(W.batchCalls.length === 3 && W.batchCalls[2].items.map(x => x.item).join() === 'Rc0.mkv,Rc1.mkv' && most === 1,
     '第二批传完：等着的两部这才开第三批；从头到尾同时只有一个批量作业', { calls: W.batchCalls.map(x => x.key), most });

  /* 库里也挡住：凑批时另一边（面板「推进一轮」不拿租约）刚插了一批在 copy 的 → 这边插不进去，不开、不动成员 */
  await setup();
  const rr = [0, 1].map(i => ins('ready', { item: 'Rr' + i + '.mkv', kind: 'file', tag: '' }));
  const prep = env.DB.prepare;
  let racer = 0;
  env.DB.prepare = function (sql){
    if (!racer && /^INSERT INTO tj_batch/.test(sql)){
      const t = Date.now();
      racer = Number(this.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[]', ?, ?, ?)").run(JSON.stringify({ job: 4801, started: t, cbAt: t }), t, t).lastInsertRowid);
      W.job[4801] = { finished: false, success: false, bytes: 1, total: 9 }; W.batchRun[String(racer)] = 4801;
    }
    return prep.call(this, sql);
  };
  try { await tick(); } finally { env.DB.prepare = prep; }
  ok(racer > 0 && W.batchCalls.length === 0 && env.DB.db.prepare('SELECT COUNT(*) n FROM tj_batch WHERE ended = 0').get().n === 1 &&
     rr.every(id => row(id).stage === 'ready' && row(id).bat === 0), '另一边刚开了一批：这边插不进第二批，等着的原样不动', { racer, calls: W.batchCalls.length, rr: rr.map(row) });
  const tfR = W.tf.length;
  await tick();
  ok(W.tf.slice(tfR).some(([op, b]) => op === 'job' && b.jobid === 4801) && W.batchCalls.length === 0, '下一轮：认出那一批在传（问它的作业），照样不开第二批');
}

/* ── 2.6 凑批、/app/flow 的查询走索引：tj_req 不删旧的（就绪、失败的留着追踪、看历史），整张表读一遍很贵（D1 按读了几行算） ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchWait: 600 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const t = Date.now();
  const hist = env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
    VALUES ('movie', ?, 0, 'h', '["u_alice00001"]', ?, '', '{}', 1, 1, 1, 0, ?, ?)`);
  for (let i = 0; i < 300; i++) hist.run(9000 + i, i % 10 ? 'done' : 'failed', i % 3, i % 7);
  for (let i = 0; i < 3; i++) env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
    VALUES ('movie', ?, 0, 'r', '["u_alice00001"]', 'ready', '', ?, ?, ?, ?, ?, 1)`).run(9500 + i, JSON.stringify({ item: 'Ix' + i + '.mkv', kind: 'file', tag: '' }), t, t, t, t + 3600e3);
  env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
    VALUES ('movie', 9600, 0, 'u', '["u_bob0000001"]', 'download', '', '{"task":"nope"}', ?, ?, ?, ?, 1)`).run(t, t, t, t + 6 * 60000);   // 同一次提交还在下载：先不开批
  const seen = [];
  const prep = env.DB.prepare;
  env.DB.prepare = function (sql){ seen.push(sql); return prep.call(this, sql); };
  try { await tick(); await flowGet('u_alice00001'); } finally { env.DB.prepare = prep; }
  const idx = env.DB.db.prepare('PRAGMA index_list(tj_req)').all().map(x => x.name);
  const plans = [...new Set(seen)].filter(s => /\btj_req\b/.test(s) && /^\s*(SELECT|UPDATE)/i.test(s))
    .map(s => [s.replace(/\s+/g, ' ').slice(0, 90), env.DB.db.prepare('EXPLAIN QUERY PLAN ' + s).all().map(x => x.detail)]);
  const scans = plans.filter(([, p]) => p.some(d => /^SCAN tj_req\b/.test(d)));
  ok(idx.includes('tj_req_stage'), 'tj_req 有 stage 的索引（db() 给老库也补上）', idx);
  ok(plans.length >= 8 && !scans.length, '定时任务一轮 + /app/flow 的查询没有一条把 tj_req 整张表读一遍', scans);
  ok(seen.filter(s => /stage = 'ready' ORDER BY since/.test(s)).length === 2, '有加好追踪码的等着：凑批那一步一轮查两次（开头、末尾）');
  seen.length = 0;
  env.DB.db.exec("DELETE FROM tj_req WHERE stage IN ('ready', 'download')");
  env.DB.prepare = function (sql){ seen.push(sql); return prep.call(this, sql); };
  try { await tick(); } finally { env.DB.prepare = prep; }
  ok(seen.filter(s => /stage = 'ready' ORDER BY since/.test(s)).length === 1, '一个等着凑批的都没有：一轮只查一次（末尾不再查）', seen.filter(s => /ready/.test(s)));
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.6 子请求预算：一轮里有调用被预算挡回去，tick:last 记下 over（面板的系统卡也写着），下一轮接着做、不算出错 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, pkSlots: 20 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  /* 下下来的是很深的文件夹（12 个子文件夹、每个下面再 12 个）：清洗一部要列 25 个文件夹，两部一轮做不完 */
  const deep = (tag) => {
    const root = 'deep' + tag, F = (id, name, parent, kind = 'drive#folder', size = '0') =>
      W.files.set(id, { id, name, kind, parent_id: parent, size, phase: 'PHASE_TYPE_COMPLETE', trashed: false });
    F(root, 'Deep.' + tag + '.2020.1080p', 'AUTO');
    F(root + 'v', 'Deep.' + tag + '.2020.1080p.mkv', root, 'drive#file', '5000000000');
    for (let i = 0; i < 12; i++){ F(root + 'a' + i, 'd' + i, root); for (let j = 0; j < 12; j++) F(root + 'a' + i + 'b' + j, 'e' + j, root + 'a' + i); }
    return root;
  };
  const ids = ['A', 'B'].map((tag, i) => Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('movie', ?, 0, 'deep', '["u_alice00001"]', 'clean', '', ?, 1, 1, 1, 0)`).run(9700 + i, JSON.stringify({ file: deep(tag), cur: { tid: 1, t: 'x' }, tried: [] })).lastInsertRowid));
  const st = () => ids.map(id => env.DB.db.prepare('SELECT stage, data FROM tj_req WHERE id = ?').get(id)).map(x => ({ stage: x.stage, errs: JSON.parse(x.data).errs || 0 }));
  await tick();
  const l1 = lastTick(), s1 = st();
  ok(l1.over >= 1 && l1.fetches === 42 && s1.filter(x => x.stage === 'ready').length === 1 && s1.filter(x => x.stage === 'clean').length === 1 && s1.every(x => !x.errs),
     '一轮的子请求用完了：tick:last 记下有几个被挡回去（over），第二部留到下一轮、不算出错', { l1, s1 });
  const [, sp] = await call('GET', '/admin/api/state', { admin: true });
  ok(sp.tick && sp.tick.over === l1.over, '面板的系统卡拿得到 over', sp.tick);
  await tick();
  ok(st().every(x => x.stage === 'ready') && lastTick().over === 0, '下一轮：第二部也清洗好了，没有再被挡', { s: st(), l: lastTick() });
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ══════════════════════════════════════════════════════════════════
   2.7：稳定性 / 性能（每一处修的都有一条回归测试；不修的话这里的检查会失败）
   ══════════════════════════════════════════════════════════════════ */
let seq27 = 0;
const ins27 = (stage, data, extra = {}) => {
  const t = Date.now(), tmdb = extra.tmdb ?? (9800 + (seq27++));
  return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
    VALUES ('movie', ?, 0, 'x', ?, ?, '', ?, ?, ?, ?, ?, ?, ?)`)
    .run(tmdb, extra.users || '["u_alice00001"]', stage, JSON.stringify(data), extra.created ?? t, extra.updated ?? t, extra.since ?? t, extra.next ?? 0,
         extra.bid ?? 0, extra.bat ?? 0).lastInsertRowid);
};
const row27 = (id) => { const x = env.DB.db.prepare('SELECT * FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data), users: JSON.parse(x.users) }; };
const logs27 = (id) => env.DB.db.prepare('SELECT msg FROM tj_log WHERE rid = ? ORDER BY id').all(id).map(x => x.msg);
const tf27 = (op) => W.tf.filter(([o]) => o === op);
/** 跑一次定时任务，回 tick() 的结果（{ busy } / { paused } / 这一轮的统计） */
const cron = async (ms = 0) => { if (ms) advance(ms); let pr; await worker.scheduled({}, env, { waitUntil(p){ pr = p; } }); return pr; };
const PK500 = () => J({ error: 'internal_error', error_code: 500 }, 500);

/* ── 2.7 清洗：挪了视频以后被掐（读回来 500 / 删原文件夹 500）→ 下一轮从视频接着做，不换规格；drop 删不成下一轮再删 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { pkUser: 'pk@x.com', pkPass: 'pkpass', batch: false, autoReady: false, tagNames: true, vpsSlots: 4, pkSlots: 16 } });
  /* 挪进 /auto 以后读回来那一下 PikPak 回 500 */
  const root = pkFolderWith('Clean.One.2001.1080p.BluRay', [['Clean.One.2001.1080p.mkv', 9e9], ['Clean.One.sample.mkv', 1e8], ['ads.url', 10]]);
  const vid = [...W.files.values()].find(f => f.parent_id === root && f.name === 'Clean.One.2001.1080p.mkv');
  const a = ins27('clean', { file: root, fkind: 'dir', cur: { tid: 2, t: 'v2' }, tried: [1], task: 'Tc1' });
  let nMove = 0, failed = 0;
  W.hook = (u, m) => {
    if (u.pathname === '/drive/v1/files:batchMove') nMove++;
    else if (nMove && !failed && m === 'GET' && u.pathname === '/drive/v1/files/' + vid.id){ failed = 1; return PK500(); }
  };
  await tick();
  let r = row27(a);
  ok(failed && r.stage === 'clean' && r.d.file === vid.id && r.d.junk === root && vid.parent_id === 'AUTO' && !W.files.get(root).trashed && r.d.errs === 1,
     '清洗：视频挪进 /auto 以后读回来失败 → 挪之前已经记下视频和原文件夹（不再指着原文件夹）', { stage: r.stage, d: r.d });
  await tick(); W.hook = null;
  r = row27(a);
  ok(r.stage === 'copy' && r.d.item === 'Clean.One.2001.1080p.mkv' && r.d.junk === undefined && W.files.get(root).trashed && !vid.trashed &&
     JSON.stringify(r.d.tried) === '[1]' && nMove === 1 && !logs27(a).some(m => /放弃/.test(m)),
     '下一轮从视频接着做：不再挪（已经在 /auto）、删原文件夹、往下走，没换规格（以前：文件夹里没有视频 → 换规格，视频留在 /auto）', { stage: r.stage, d: r.d, nMove });
  env.DB.db.prepare('DELETE FROM tj_req WHERE id = ?').run(a);

  /* 删原文件夹那一下 PikPak 回 500：以前吞掉（原文件夹一直留在 PikPak），现在这一条停在清洗、下一轮再删 */
  const root2 = pkFolderWith('Clean.Two.2002.1080p.BluRay', [['Clean.Two.2002.1080p.mkv', 8e9], ['junk.txt', 5]]);
  const vid2 = [...W.files.values()].find(f => f.parent_id === root2 && f.name === 'Clean.Two.2002.1080p.mkv');
  const b = ins27('clean', { file: root2, fkind: 'dir', cur: { tid: 2, t: 'v2' }, tried: [], task: 'Tc2' });
  let trashFail = 1;
  W.hook = (u, m, body) => { if (trashFail && u.pathname === '/drive/v1/files:batchTrash' && body.ids.includes(root2)){ trashFail = 0; return PK500(); } };
  await tick();
  r = row27(b);
  ok(!trashFail && r.stage === 'clean' && r.d.junk === root2 && r.d.file === vid2.id && vid2.parent_id === 'AUTO' && !W.files.get(root2).trashed &&
     !logs27(b).some(m => /原文件夹没删掉/.test(m)), '删原文件夹时 PikPak 抖了：不吞掉，这一条停在清洗、记着原文件夹', { stage: r.stage, d: r.d });
  await tick(); W.hook = null;
  r = row27(b);
  ok(r.stage === 'copy' && W.files.get(root2).trashed && r.d.junk === undefined && !vid2.trashed, '下一轮删掉原文件夹再往下走', { stage: r.stage, d: r.d });
  env.DB.prepare('DELETE FROM tj_req WHERE id = ?').bind(b).run();

  /* drop：删云下载任务时 PikPak 回 500 → 以前吞掉（任务接着下、文件留着），现在原地等下一轮再删；「放弃」只记一次 */
  const fd = 'fdrop', td = 'Tdrop';
  W.files.set(fd, { id: fd, name: 'Drop.Me.2003.1080p', kind: 'drive#folder', parent_id: 'AUTO', size: '0', phase: 'PHASE_TYPE_RUNNING', trashed: false });
  W.tasks.set(td, { id: td, phase: 'PHASE_TYPE_ERROR', progress: 10, file_id: fd, file_name: 'Drop.Me.2003.1080p', message: 'bad' });
  const dd = ins27('download', { task: td, file: fd, cur: { tid: 5, t: 'v5' }, tried: [] });
  let delFail = 1;
  W.hook = (u, m) => { if (delFail && u.pathname === '/drive/v1/tasks' && m === 'DELETE'){ delFail = 0; return PK500(); } };
  await tick();
  r = row27(dd);
  ok(!delFail && r.stage === 'download' && W.tasks.has(td) && !W.files.get(fd).trashed && !logs27(dd).some(m => /放弃/.test(m)) && r.d.errs === 1,
     'drop：删云下载任务时 PikPak 抖了 → 不吞掉，这一条原地等下一轮（任务还在、还没记「放弃」）', { stage: r.stage, d: r.d });
  await tick(); W.hook = null;
  r = row27(dd);
  ok(r.stage === 'queued' && !W.tasks.has(td) && W.files.get(fd).trashed && JSON.stringify(r.d.tried) === '[5]' && logs27(dd).filter(m => /^放弃/.test(m)).length === 1,
     '下一轮再删：任务和文件都删了、记下试过，「放弃」只记了一次', { stage: r.stage, d: r.d, logs: logs27(dd) });
}

/* ── 2.7 有人中途跟上：这一轮推进的照样存得进去（跟上不动 rev，定时任务存的时候不写 users） ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false, autoReady: false, vpsSlots: 4 } });
  /* 清洗挪文件的时候 u_bob0000001 从请求中心跟上 */
  const root = pkFolderWith('Join.Clean.2004.1080p.BluRay', [['Join.Clean.2004.1080p.mkv', 7e9], ['x.txt', 1]]);
  const a = ins27('clean', { file: root, fkind: 'dir', cur: { tid: 2, t: 'v2' }, tried: [1] }, { tmdb: 9901 });
  let j1 = null;
  W.hook = async (u) => { if (!j1 && u.pathname === '/drive/v1/files:batchMove') j1 = (await batchPost('u_bob0000001', [{ src: 'movie', id: 9901 }]))[1]; };
  const rev0 = row27(a).rev;
  await tick(); W.hook = null;
  let r = row27(a);
  ok(j1 && j1.items[0].result === 'joined' && r.stage === 'copy' && r.d.item === 'Join.Clean.2004.1080p.mkv' && r.users.join() === 'u_alice00001,u_bob0000001' && r.rev === rev0 + 1,
     '清洗挪文件时 u_bob0000001 跟上：这一轮的结果照样存进去（以前跟上 rev + 1，这一轮的存不进去），u_bob0000001 也在', { j: j1 && j1.items[0].result, stage: r.stage, users: r.users, rev: r.rev - rev0 });
  await tick();
  r = row27(a);
  ok(r.stage === 'copy' && !logs27(a).some(m => /放弃/.test(m)), '下一轮接着传，没有换规格（以前：云下载的文件不见了 → 换规格，视频留在 /auto）', { stage: r.stage, logs: logs27(a) });
  env.DB.db.exec('DELETE FROM tj_req');
  /* 开传输的时候 u_bob0000001 从老版本 App 跟上（POST /app/requests） */
  const b = ins27('copy', { item: 'Join.Copy.mkv', kind: 'file', tag: '' }, { tmdb: 9902 });
  W.copyJobs = [501, 502]; W.job[501] = { finished: false, success: false, bytes: 1, total: 9 }; W.job[502] = { finished: false, success: false, bytes: 1, total: 9 };
  let j2 = null;
  W.hook = async (u) => { if (!j2 && u.pathname === '/api/link/copy') j2 = (await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'movie', id: 9902 } }))[1]; };
  const c0 = tf27('copy').length;
  await tick(); W.hook = null;
  await tick();
  r = row27(b);
  ok(j2 && j2.joined === 1 && tf27('copy').length === c0 + 1 && r.d.job === 501 && r.users.join() === 'u_alice00001,u_bob0000001',
     '开传输时 u_bob0000001 跟上：作业号记下了，下一轮没再开第二个 rclone 作业', { j2: j2 && j2.joined, copies: tf27('copy').length - c0, job: r.d.job, users: r.users });
  W.copyJobs = [];
}

/* ── 2.7 一轮的租约：跑完就还；一轮跑得久（传输调用慢），下一分钟的定时任务、面板「立即跑一轮」都拿不到；截止时刻前不发有副作用的调用 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false, autoReady: false, vpsSlots: 4 } });
  W.verifyOK = true; W.verifySeq = [];
  const y = ins27('verify', { item: 'Lease.Y.mkv', kind: 'file', tag: '' });
  const x = ins27('copy', { item: 'Lease.X.mkv', kind: 'file', tag: '' });
  W.copyJobs = [601, 602]; W.job[601] = { finished: false, success: false, bytes: 1, total: 9 }; W.job[602] = { finished: false, success: false, bytes: 1, total: 9 };
  let inner = null, panel = null, fired = 0;
  W.hook = async (u) => {
    if (u.pathname === '/api/link/verify' && !fired){ advance(21000); return; }      // VPS 慢：核对 21 秒
    if (u.pathname === '/api/link/copy' && !fired){
      fired = 1;                                                                         // 只掐一次（拿到了租约的那一轮自己也会走到这儿）
      advance(40000);                                                                    // 开传输这一下 40 秒：期间下一分钟的定时任务来了，有人点了面板
      inner = await cron();
      panel = (await call('POST', '/admin/api/tick', { admin: true, body: {} }))[1];
    }
  };
  const c0 = tf27('copy').length;
  const outer = await cron(3 * 60000);
  W.hook = null;
  ok(inner && inner.busy === 1 && panel && panel.busy === 1 && outer && outer.done === 2 && tf27('copy').length === c0 + 1 && row27(x).d.job === 601 && row27(y).stage === 'purge',
     '一轮跑了 61 秒：下一分钟的定时任务、面板「立即跑一轮」都拿不到租约（busy），只开了一个传输作业', { inner, panel, done: outer && outer.done, copies: tf27('copy').length - c0, job: row27(x).d.job });
  const a1 = await cron(1000), a2 = await cron(1000);
  ok(!a1.busy && !a2.busy && a2.done !== undefined, '一轮跑完就还租约：1 秒后的下一轮马上拿得到（以前租约 55 秒、不还）', { a1: a1.busy, a2: a2.busy });
  await call('POST', '/admin/api/cfg', { admin: true, body: { paused: true } });
  const p1 = await cron(1000), p2 = (await call('POST', '/admin/api/tick', { admin: true, body: {} }))[1];
  ok(p1.paused === 1 && !p2.busy && !p2.paused && p2.done !== undefined, '暂停时：定时任务不跑；面板「立即跑一轮」只跳过暂停，照样拿租约跑', { p1, p2: p2.done });
  await call('POST', '/admin/api/cfg', { admin: true, body: { paused: false } });

  /* 截止时刻：这一轮在一个只读调用上耗了 45 秒，剩下的不够一个完整的传输调用（60 秒）→ 这一轮不开传输（不会「那边开了、这边超时没收到」），下一轮再开 */
  env.DB.db.exec('DELETE FROM tj_req');
  W.files.set('dl1', { id: 'dl1', name: 'Deadline.2005.1080p.mkv', kind: 'drive#file', parent_id: 'AUTO', size: '5', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
  const z = ins27('copy', { item: 'Deadline.2005.1080p.mkv', kind: 'file', file: 'dl1' });
  let slow = 1;
  W.hook = (u, m) => { if (slow && m === 'GET' && u.pathname === '/drive/v1/files'){ slow = 0; advance(45000); } };
  const c1 = tf27('copy').length;
  await tick(); W.hook = null;
  let r = row27(z);
  ok(!slow && tf27('copy').length === c1 && r.stage === 'copy' && !r.d.job && r.d.tag && r.d.item.includes(r.d.tag) && lastTick().over >= 1 && !r.d.errs,
     '一轮快到截止时刻：追踪码加好了，但不开传输（只剩 50 秒，不够一个 60 秒的传输调用），不算出错', { copies: tf27('copy').length - c1, d: r.d, over: lastTick().over });
  await tick();
  r = row27(z);
  ok(tf27('copy').length === c1 + 1 && r.d.job > 0 && tf27('copy').slice(-1)[0][1].item === r.d.item, '下一轮开传输（用带追踪码的名字），只开一次', { copies: tf27('copy').length - c1, d: r.d });
  W.copyJobs = [];
}

/* ── 2.7 flush：一批写 D1 失败 → 放回去、收尾时再写一遍（以前这几条的进度丢了，下一轮再开一个传输作业） ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false, autoReady: false, vpsSlots: 4 } });
  const k = ins27('copy', { item: 'Flush.K.mkv', kind: 'file', tag: '' });
  W.copyJobs = [701, 702]; W.job[701] = { finished: false, success: false, bytes: 1, total: 9 }; W.job[702] = { finished: false, success: false, bytes: 1, total: 9 };
  const bat = env.DB.batch, prep = env.DB.prepare;
  let failNext = 1;
  env.DB.prepare = function (sql){ const s = prep.call(this, sql); s._sql = sql; return s; };
  env.DB.batch = async function (list){
    if (failNext && list.some(s => /^UPDATE tj_req SET title/.test(s._sql || ''))){ failNext = 0; throw new Error('D1_ERROR: Network connection lost.'); }
    return bat.call(this, list);
  };
  const err0 = console.error; console.error = () => {};
  const c0 = tf27('copy').length;
  try { await tick(); await tick(); }
  finally { env.DB.batch = bat; env.DB.prepare = prep; console.error = err0; }
  const r = row27(k);
  ok(failNext === 0 && tf27('copy').length === c0 + 1 && r.d.job === 701, '一批写 D1 失败：收尾时再写一遍，作业号记下了，下一轮没再开第二个传输', { copies: tf27('copy').length - c0, job: r.d.job });
  W.copyJobs = [];
}

/* ── 2.7 批量：910 回「这一组在跑、作业号没找到」（running: 1）不算出错：记成在传、5 分钟才再接作业号，一天后也不退回单个传输 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchWait: 600, vpsSlots: 2, autoReady: true } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const m = [0, 1].map(i => ins27('ready', { item: 'Jl' + i + '.mkv', kind: 'file', tag: '' }, { next: Date.now() + 3600e3 }));
  const B = () => { const b = env.DB.db.prepare('SELECT * FROM tj_batch ORDER BY id DESC LIMIT 1').get(); return { ...b, d: JSON.parse(b.data) }; };
  W.tfDown = 1;                                                    // 开作业那一下的回答丢了（其实那边开了）
  await tick();
  const key = String(B().id);
  W.batchRun[key] = 4700; W.job[4700] = { finished: false, success: false, bytes: 3e8, total: 2e9 };
  W.batchJobless = true;
  const bc = () => tf27('batch-copy').length, n0 = bc();
  await tick();
  let b = B();
  ok(bc() === n0 + 1 && b.d.running > 0 && !b.d.job && !b.d.err && !b.d.errSince && b.d.tries === 0 && b.ended === 0,
     '910 回 running: 1：记成在传（不再当「传输没给作业号」出错）', b.d);
  const [, st] = await call('GET', '/admin/api/state', { admin: true });
  const [, , fl] = await flowGet('u_alice00001');
  ok(st.batch.jobless === 1 && st.batch.err === '' && st.batch.stage === 'copy' && fl.batch.stage === 'copy' && fl.batch.speed === 0,
     '面板写「传输中（作业号未知）」、不写出错；/app/flow 照样是在传（没有作业号就没有速度）', { panel: st.batch, flow: fl.batch });
  for (let i = 0; i < 4; i++) await tick();
  ok(bc() - n0 === 3, '作业号未知：5 分钟才再接一次（以前每 70 秒一次，VPS 在传 16 路时再列一遍）', bc() - n0);
  advance(25 * 3600e3); await tick(); await tick();
  b = B();
  ok(b.ended === 0 && !b.d.off && W.copyWhileBatch === 0 && m.every(id => row27(id).stage === 'copy' && row27(id).bat === b.id),
     '一天以后也不退回单个传输（以前一天后和还在跑的批量作业一起传）', { d: b.d, copyWhileBatch: W.copyWhileBatch, rows: m.map(row27).map(x => [x.stage, x.bat]) });
  W.batchJobless = false;
  advance(6 * 60000); await tick();
  b = B();
  ok(b.d.job === 4700 && !b.d.running, '传输 Worker 找到作业号了：同一个 key 接上正在跑的那个', b.d);
  W.job[4700] = { finished: true, success: true, bytes: 2e9, total: 2e9 };
  await tick();
  ok(m.every(id => row27(id).stage === 'verify'), '传完：成员一起去核对', m.map(row27).map(x => x.stage));
}

/* ── 2.7 批量进度只往前走：作业丢了重开，rclone 新的一组从 0 算起，成员、App、/app/flow 不从 60% 跳回 5% ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchWait: 600, vpsSlots: 2 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const m = [0, 1].map(i => ins27('ready', { item: 'Pm' + i + '.mkv', kind: 'file', tag: '' }, { next: Date.now() + 3600e3 }));
  W.batchJobs = [4801]; W.job[4801] = { finished: false, success: false, bytes: 1.2e9, total: 2e9 };
  await tick(); await tick();                                     // 开批 → 问到 1.2 / 2 GB
  const pct = () => m.map(id => Math.round(row27(id).pct * 100));
  const app = async () => (await mine()).filter(r => m.includes(r.id)).map(r => r.pct);
  const p1 = pct(), a1 = await app(), f1 = (await flowGet('u_alice00001'))[2].batch;
  W.job[4801] = { missing: 1, finished: true, success: false, error: 'job not found' };           // VPS 重启，作业丢了
  W.batchJobs = [4802]; W.job[4802] = { finished: false, success: false, bytes: 1e8, total: 8e8 }; // 新的一组：只算还缺的 0.8 GB，从 0 算起
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'flow:live'");
  await tick(); await tick(); await tick();                       // 发现丢了 → 重开 → 问到新的一组
  const p2 = pct(), a2 = await app(), f2 = (await flowGet('u_alice00001'))[2].batch;
  ok(p1.join() === '60,60' && f1.pct === 60 && W.batchCalls.length === 2 && p2.join() === '60,60' && a2.join() === a1.join() &&
     f2.pct === 60 && f2.bytes === 1.2e9 && f2.total === 2e9,
     '作业丢了重开、新的一组从 0 算：成员、App、/app/flow 的进度停在 60%（以前跳回 5%）', { p1, p2, a1, a2, f1: [f1.pct, f1.bytes], f2: [f2.pct, f2.bytes] });
}

/* ── 2.7 /app/requests 的 ETag：等着的（下载卡在 40%）每轮存一次也不变；进度变了才变；有人中途跟上，这一轮照样存、updated 留着跟上的那一刻 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, autoReady: true, pkSlots: 16 } });
  const task = 'Tet1';
  W.tasks.set(task, { id: task, phase: 'PHASE_TYPE_RUNNING', progress: 40, file_id: 'nofile', file_name: 'Etag.X' });
  const id = ins27('download', { task, cur: { tid: 1, t: 'v' }, tried: [] }, { tmdb: 9950 });
  const etag = async () => {
    const r = await worker.fetch(new Request('https://tj.cuven.us/app/requests', { headers: { 'x-cuven-user': 'u_alice00001' } }), env, {});
    return [r.headers.get('etag'), (await r.json()).items.find(x => x.id === id)];
  };
  const rev0 = row27(id).rev, tags = [];
  for (let i = 0; i < 4; i++){ await tick(); tags.push(await etag()); }
  ok(new Set(tags.map(x => x[0])).size === 1 && tags.every(x => x[1].pct === 28) && row27(id).rev === rev0 + 4,
     '下载卡在 40%：每轮都存（rev 在涨），App 的 ETag 不变（以前每存一次 updated 就变，拿不到 304）', tags.map(x => x[0]));
  W.tasks.get(task).progress = 60;
  await tick();
  const [t5, v5] = await etag();
  ok(t5 !== tags[3][0] && v5.pct === 32 && v5.updated > tags[3][1].updated, '进度变了（40% → 60%）：ETag 变、updated 跟着变', { v5 });
  let jt = 0;
  W.hook = async (u, m) => {
    if (jt || u.pathname !== '/drive/v1/tasks' || m !== 'GET') return;
    advance(1000); await batchPost('u_bob0000001', [{ src: 'movie', id: 9950 }]);
    jt = env.DB.db.prepare('SELECT updated FROM tj_req WHERE id = ?').get(id).updated;            // 跟上那一刻写进去的 updated
  };
  await tick(); W.hook = null;
  const r = row27(id);
  ok(jt > v5.updated && r.updated === jt && r.users.join() === 'u_alice00001,u_bob0000001' && r.next > jt && r.rev === rev0 + 6,
     '这一轮中途 u_bob0000001 跟上：这一轮照样存进去（next 往后了），updated 留着跟上的那一刻（没被这一轮盖回去）', { jt, updated: r.updated, next: r.next, users: r.users });
}

/* ── 2.7 /app/flow 的实时进度：问 VPS 的那几秒里别人来看直接用上一份（先盖戳），最多等 8 秒 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchWait: 600, vpsSlots: 2 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  [0, 1].forEach(i => ins27('ready', { item: 'Fl' + i + '.mkv', kind: 'file', tag: '' }, { next: Date.now() + 3600e3 }));
  W.batchJobs = [4900]; W.job[4900] = { finished: false, success: false, bytes: 5e8, total: 2e9 };
  await tick(); await tick();                                     // 开批、问一次作业进度（记进 b.d.live）
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'flow:live'");
  advance(10000);
  let calls = 0, release;
  const hold = new Promise(res => { release = res; });
  const timeouts = [], realST = globalThis.setTimeout;
  globalThis.setTimeout = (fn, ms, ...a) => { timeouts.push(ms); return realST(fn, ms, ...a); };
  W.hook = async (u, m, body) => { if (u.pathname === '/api/link/job' && body && body.detail){ calls++; await hold; } };
  let first, rest;
  try {
    first = flowGet('u_alice00001');
    for (let i = 0; i < 200 && !calls; i++) await new Promise(res => setImmediate(res));
    realST(release, 300);                                          // 不放的话以前那样每个都去问、一起挂着
    rest = await Promise.all(Array.from({ length: 5 }, () => flowGet('u_alice00001')));
    first = await first;
  } finally { globalThis.setTimeout = realST; W.hook = null; release(); }
  ok(calls === 1 && first[0] === 200 && rest.every(x => x[0] === 200 && x[2].batch.stage === 'copy' && x[2].batch.bytes === 5e8),
     '6 个人同时看 /app/flow：只问了一次 VPS，问的那几秒里别人用上一份（先盖了戳）', { calls, rest: rest.map(x => x[2] && x[2].batch.bytes) });
  ok(timeouts.includes(8000) && !timeouts.includes(60000), '问实时进度最多等 8 秒（以前跟着传输调用的 60 秒，App 的请求也挂着）', [...new Set(timeouts)]);
}

/* ── 2.7 追踪：按结束时刻往后翻（游标），不再每次都是最新的 40 条：早结束、被工作人员挪走的也追得到 ── */
{
  reset26();
  await call('POST', '/admin/api/cfg', { admin: true, body: { tagNames: true, autoReady: true } });
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {} };
  W.sync = [];
  const t = Date.now(), ids = [];
  for (let i = 0; i < 60; i++){
    const at = t - (60 - i) * 60000;
    ids.push(ins27('done', { item: 'D' + i + '.mkv', kind: 'file', tag: '[auto-m' + (5000 + i) + '-r0]', lib: 1 }, { updated: at, since: at }));
  }
  /* 最早结束的 20 部工作人员挪进 /ram 了，最新的 40 部还在 /auto */
  ids.forEach((id, i) => { W.lib.where[String(id)] = i < 20 ? { path: '/ram/D' + i + '.mkv', auto: false } : { path: '/auto/D' + i + '.mkv', auto: true }; });
  for (let k = 0; k < 4; k++){ advance(31 * 60000); await tick(); }
  const homes = ids.filter(id => row27(id).d.home).length, asked = new Set(W.sync.flatMap(s => s.codes));
  ok(homes === 20 && ids.every(id => asked.has(String(id))) && W.sync.every(s => s.codes.length <= 40),
     '追踪往后翻：60 条都问到了（一次最多 40），最早结束、被挪进 /ram 的 20 条都找到了（以前一直是最新的那 40 条）', { homes, asked: asked.size });
}

/* ── 2.7 改名：910 回 done: 1（上一次其实改完了）→ 不当作业去问，这一轮就往下走 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const id = Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('tv', 9960, 1, 'r', '["u_alice00001"]', 'rename', '', ?, 1, 1, ?, 0)`)
    .run(JSON.stringify({ fname: 'Show.9960.S01.1080p.WEB-DL', fkind: 'dir', sub: 'ram2', cur: { tid: 1, t: 'x' }, tried: [] }), Date.now()).lastInsertRowid);
  W.renameDone = true;
  const tf0 = W.tf.length;
  await tick(); W.renameDone = false;
  const r = row27(id), ops = W.tf.slice(tf0);
  ok(r.stage === 'ready' && r.d.item === 'Show.9960.S01.1080p.[Full-4]-Cuven®' && !r.d.job &&
     !ops.some(([op, b]) => (op === 'job' && b.jobid === 79) || (op === 'jobs' && b.ids.includes(79))),
     '改名回 done: 1：不再记作业号、等 20 秒再问，这一轮就去等凑批', { stage: r.stage, d: r.d, ops: ops.map(x => x[0]) });
}

/* ── 2.7 D1 读的行数：/app/requests 只读进行中的 + 30 天内结束的；面板、每轮挑到期的、libNudge、限额、追踪都走索引，
      库里有了统计（PRAGMA optimize / ANALYZE）以后也一样 ── */
{
  reset26();
  const t = Date.now(), old = t - 60 * 86400e3;
  const hist = env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('movie', ?, 0, 'h', ?, ?, '', '{"tag":"[x]"}', ?, ?, ?, 0)`);
  for (let i = 0; i < 400; i++) hist.run(12000 + i, i % 4 ? '["zed"]' : '["u_alice00001"]', i % 10 ? 'done' : 'failed', old, old, old);
  const recentDone = ins27('done', { item: 'R.mkv', kind: 'file' }, { since: t - 86400e3, updated: t - 86400e3 });
  const act = ins27('download', { task: 'nope' }, { next: t + 3600e3 });
  ins27('queued', {}, { users: '["zed"]', next: t + 3600e3 });
  const cx = ins27('queued', {}, { since: old, next: t + 3600e3 });
  await call('POST', '/admin/api/req', { admin: true, body: { id: cx, act: 'cancel' } });      // 取消：since = 取消的时刻
  const items = await mine();
  ok(items.map(x => x.id).sort((p, q) => p - q).join() === [recentDone, act, cx].sort((p, q) => p - q).join(),
     '/app/requests：我的进行中的 + 30 天内结束的（取消的也算），60 天前结束的不给', items.map(x => [x.id, x.stage]));
  const seen = [], prep = env.DB.prepare;
  env.DB.prepare = function (sql){ seen.push(sql); return prep.call(this, sql); };
  try {
    await mine();
    await call('GET', '/admin/api/state', { admin: true });
    await call('POST', '/app/requests', { user: 'u_bob0000001', body: { src: 'movie', id: 12998 } });      // 限额（单条提交）
    await batchPost('u_alice00001', [{ src: 'movie', id: 12999 }]);                                        // 限额（请求中心）
    advance(31 * 60000); await tick();                                                              // 挑到期的、libNudge、追踪
  } finally { env.DB.prepare = prep; }
  const planOf = (s) => env.DB.db.prepare('EXPLAIN QUERY PLAN ' + s).all().map(x => x.detail);
  const scans = (list) => list.map(s => [s.replace(/\s+/g, ' ').slice(0, 110), planOf(s)]).filter(([, p]) => p.some(d => /^SCAN tj_req\b/.test(d)));
  /* 请求中心按片名键（json_each(?)）找的那几条一次提交只跑一次，不在这里查；面板「最近 200 条」按主键倒着读 200 行（SCAN 但有 LIMIT） */
  const all = [...new Set(seen)].filter(s => /\btj_req\b/.test(s) && /^\s*(SELECT|UPDATE)/i.test(s) && !/json_each\(\?\)/.test(s) &&
    !/^SELECT \* FROM tj_req ORDER BY id DESC LIMIT 200$/.test(s.trim()));
  const hot = all.filter(s => /INDEXED BY/.test(s));
  ok(!scans(all).length, '/app/requests、面板、限额、一轮定时任务的查询没有一条把 tj_req 整张表读一遍（400 行历史）', scans(all));
  ok(['next ASC LIMIT 60', "stage = 'done' AND next > 0", 'UNION ALL', 'COUNT(*)', 'ORDER BY since, id', 'ORDER BY id DESC LIMIT 200'].every(k => hot.some(s => s.includes(k))),
     '每轮挑到期的、libNudge、/app/requests、限额、追踪、面板进行中的那几条都写了 INDEXED BY', hot.map(s => s.replace(/\s+/g, ' ').slice(0, 80)));
  env.DB.db.exec('ANALYZE');
  try {
    ok(!scans(hot).length && hot.every(s => planOf(s).some(d => /USING (COVERING )?INDEX tj_req_(stnext|stage)\b/.test(d))),
       '库里有了统计（ANALYZE）以后照样走 stage 的索引（不改走 tj_req_next、不整张表扫）', hot.map(s => [s.replace(/\s+/g, ' ').slice(0, 60), planOf(s)]));
  } finally { env.DB.db.exec('DELETE FROM sqlite_stat1'); try { env.DB.db.exec('ANALYZE sqlite_schema'); } catch {} }
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ══════════════════════════════════════════════════════════════════
   2.8：用上影片库 v7.2（推送幂等、deadlineMs、409 忙、404 文件夹不在了、论坛 / 登录问题）和传输 Worker 911
   （整理回 left、单项 copy 的 retry: 1、改名作业报原名找不到）。回包里没有这些字段的老版本，前面那些段落照旧跑
   ══════════════════════════════════════════════════════════════════ */
const health28 = () => { const x = env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'health'").get(); return x ? JSON.parse(x.v) : {}; };
const kv28 = (k) => { const x = env.DB.db.prepare('SELECT v FROM tj_kv WHERE k = ?').get(k); return x ? JSON.parse(x.v) : null; };
const insTv28 = (stage, data, tmdb, season = 1) => Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
  VALUES ('tv', ?, ?, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, 0)`).run(tmdb, season, stage, JSON.stringify(data), Date.now(), Date.now(), Date.now()).lastInsertRowid);
const mv28 = (tmdb, tids) => { W.versions['movie:' + tmdb] = tids.map(tid => ({ tid, title: 'V' + tid + ' 1080p', mb: 1, labels: [], res: '1080p' })); };

/* ── 2.8 推送幂等：结果不明（unsure）/ 这一下调用断了 → 记下 pushTry，下一次带 check + btih，影片库认领上一次建成的任务（adopted） ── */
{
  reset26(); W.caps = ['sub', 'batch']; W.pushSeq = [];
  await call('POST', '/admin/api/cfg', { admin: true, body: { pkUser: 'pk@x.com', pkPass: 'pkpass', batch: false, autoReady: false, pkSlots: 16, vpsSlots: 4 } });
  mv28(9810, [40, 41]);
  const a = ins27('queued', { dup: 0 }, { tmdb: 9810 });
  const p0 = W.push.length, n0 = W.pushNew;
  W.pushSeq = ['unsure'];
  await tick();
  let r = row27(a);
  const first = W.push[p0];
  ok(r.stage === 'queued' && r.d.pushTry && r.d.pushTry.tid === 40 && r.d.pushTry.btih === 'bt40' && r.d.pushTry.at > 0 && !(r.d.tried || []).length &&
     first.check === 0 && !first.btih && /结果不明/.test(r.note),
     '推送结果不明（v7.2 回 unsure，其实建成了）：记下 pushTry { tid, btih, at }，不烧规格；第一次推不带 check', { d: r.d, first, note: r.note });
  ok(first.deadlineMs >= 8000 && first.deadlineMs < 40000, '推送带 deadlineMs（8–50 秒之内，比这边等影片库的 40 秒短）', first);
  await tick();
  r = row27(a);
  const second = W.push[p0 + 1];
  ok(second && second.tid === 40 && second.check === 1 && second.btih === 'bt40' && r.stage === 'download' && r.d.task === W.pushRec['AUTO:40'].task &&
     W.pushNew === n0 + 1 && r.d.pushTry === undefined && !(r.d.tried || []).length && logs27(a).some(m => /认领了上一次/.test(m)),
     '下一次推同一个规格带 check: 1 + btih：影片库认领上一次建成的任务（adopted），当推成往下走，只建了一个云下载任务', { second, d: r.d, made: W.pushNew - n0 });
  env.DB.db.prepare('DELETE FROM tj_req WHERE id = ?').run(a);

  /* 推送这一下连不上（影片库其实建成了、回包路上断了）：也记下，下一次带 check（没有 btih） */
  mv28(9811, [42]);
  const b = ins27('queued', { dup: 0 }, { tmdb: 9811 });
  const p1 = W.push.length, n1 = W.pushNew;
  W.pushSeq = ['lost'];
  await tick();
  r = row27(b);
  ok(r.stage === 'queued' && r.d.pushTry && r.d.pushTry.tid === 42 && r.d.pushTry.btih === '' && r.d.errs === 1 && !(r.d.tried || []).length,
     '推送调用暂时性失败（连不上 / 超时）：记下 pushTry（没有 btih），算一次暂时性出错，不烧规格', { d: r.d });
  await tick();
  r = row27(b);
  ok(W.push[p1 + 1] && W.push[p1 + 1].check === 1 && !W.push[p1 + 1].btih && r.stage === 'download' && r.d.task === W.pushRec['AUTO:42'].task &&
     W.pushNew === n1 + 1 && r.d.pushTry === undefined,
     '下一次带 check：认领那边其实建成的任务，没有建第二个', { push: W.push.slice(p1), d: r.d, made: W.pushNew - n1 });
  env.DB.db.prepare('DELETE FROM tj_req WHERE id = ?').run(b);

  /* 版本表刷新过、顺序变了：记着的那个规格（pushTry）先推，先把它对清楚 */
  const c = ins27('queued', { dup: 0, versAt: Date.now(), vers: [{ tid: 44, t: 'V44', mb: 1 }, { tid: 43, t: 'V43', mb: 1 }], pushTry: { tid: 43, btih: 'bt43', at: Date.now() } }, { tmdb: 9812 });
  const p2 = W.push.length;
  await tick();
  r = row27(c);
  ok(W.push[p2] && W.push[p2].tid === 43 && W.push[p2].check === 1 && W.push[p2].btih === 'bt43' && r.stage === 'download' && r.d.cur.tid === 43 && r.d.pushTry === undefined,
     '版本表顺序变了：先推记着的那个规格（带 check），不把可能建成的任务晾在 PikPak 上', { push: W.push[p2], d: r.d });
  env.DB.db.prepare('DELETE FROM tj_req WHERE id = ?').run(c);

  /* 记着的规格已经试过了（面板 / 别处烧掉了）：不再带 check，pushTry 清掉 */
  mv28(9813, [45, 46]);
  const d2 = ins27('queued', { dup: 0, tried: [45], pushTry: { tid: 45, btih: 'bt45', at: Date.now() } }, { tmdb: 9813 });
  const p3 = W.push.length;
  await tick();
  r = row27(d2);
  ok(W.push[p3] && W.push[p3].tid === 46 && W.push[p3].check === 0 && r.stage === 'download' && r.d.pushTry === undefined,
     '记着的规格已经试过了：推下一个，不带 check，pushTry 清掉', { push: W.push[p3], d: r.d });
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 影片库 409（源闸门忙，带 Retry-After）：照 Retry-After 再来（最多 2 分钟），不算熔断、不算出错次数、不记 pushTry ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  mv28(9815, [47]);
  const a = ins27('queued', { dup: 0 }, { tmdb: 9815 });
  const p0 = W.push.length;
  W.busyWait = 7; W.pushSeq = ['busy', 'busy', 'busy', 'busy'];
  const waits = [];
  for (let i = 0; i < 4; i++){ await tick(); waits.push(row27(a).next - Date.now()); }
  let r = row27(a), h = health28().lb || {};
  ok(W.push.length === p0 + 4 && r.stage === 'queued' && !r.d.errs && !(r.d.tried || []).length && r.d.pushTry === undefined && /影片库忙/.test(r.note) &&
     waits.every(w => w > 5000 && w <= 7000),
     '影片库 409 连着 4 次：照 Retry-After（7 秒）再来，不算出错、不烧规格、不记 pushTry', { waits, d: r.d, note: r.note });
  ok(!(h.fails > 0) && !(h.open > Date.now()) && !(h.trips > 0), '409 忙不算影片库熔断的失败（以前 3 次就熔断 2 分钟）', h);
  W.busyWait = 900; W.pushSeq = ['busy'];
  await tick();
  r = row27(a);
  const w = r.next - Date.now();
  ok(w <= 2 * 60000 && w > 2 * 60000 - 5000, 'Retry-After 900 秒：最多等 2 分钟', { w });
  advance(2 * 60000);
  await tick();
  r = row27(a);
  ok(r.stage === 'download' && W.push.length === p0 + 6, '闸门空了：照常推成', { stage: r.stage });
  W.busyWait = 7;
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 推送回 404 gone（剧集区 / auto 被删了）：清掉缓存的文件夹编号（tj_kv 的 auto:id / tv:id），下一次重新找 / 建 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  W.lib.tvSub = 'ram2';                                                           // 片库 v25.4 也认 /auto/ram2（2.8：两边都点头才推进剧集区）
  await call('POST', '/admin/api/links', { admin: true, body: {} });             // 传输 Worker 会 sub（剧集推进 /auto/ram2）
  W.versions['tv:9816:1'] = [{ tid: 48, title: 'Show 9816 S01 全4集 1080p', mb: 1, labels: [], res: '1080p', total: 4 }];
  const t = Date.now();
  env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('auto:id', ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = excluded.exp").run(JSON.stringify({ id: 'AUTO', name: 'auto' }), t + 86400e3);
  env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('tv:id', ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = excluded.exp").run(JSON.stringify({ id: 'RAM2OLD', name: 'ram2', parent: 'AUTO' }), t + 86400e3);
  const a = insTv28('queued', { dup: 0 }, 9816);
  const p0 = W.push.length;
  W.pushSeq = ['gone'];
  await tick();
  let r = row27(a);
  ok(W.push[p0] && W.push[p0].parent === 'RAM2OLD' && !kv28('auto:id') && !kv28('tv:id') && r.stage === 'queued' && !(r.d.tried || []).length &&
     logs27(a).some(m => /文件夹不在了.*清掉缓存/.test(m)),
     '推到已经被删的剧集区（404 gone）：tj_kv 里缓存的 /auto、剧集区编号都清掉，不烧规格', { push: W.push[p0], auto: kv28('auto:id'), tv: kv28('tv:id'), d: r.d });
  await tick();
  r = row27(a);
  const tv = kv28('tv:id');
  ok(tv && tv.id !== 'RAM2OLD' && kv28('auto:id') && W.push[p0 + 1] && W.push[p0 + 1].parent === tv.id && r.stage === 'download' && r.d.sub === 'ram2',
     '下一次重新找到 / 建出剧集区，推进新的文件夹', { tv, push: W.push[p0 + 1], stage: r.stage });
  delete W.lib.tvSub;
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 列 /auto 时回 404 gone（/auto 整个被删了，缓存的编号还指着它）：清掉缓存的编号，不退回 /auto，下一次重新找到 /auto 和剧集区 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  W.lib.tvSub = 'ram2';
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  W.versions['tv:9819:1'] = [{ tid: 54, title: 'Show 9819 S01 全4集 1080p', mb: 1, labels: [], res: '1080p', total: 4 }];
  env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('auto:id', ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = excluded.exp").run(JSON.stringify({ id: 'AUTOGONE', name: 'auto' }), Date.now() + 86400e3);
  const goneQ = [];
  W.hook = (u, m, body) => {
    if (u.host === 'lb.cuven.us' && u.pathname === '/api/pikpak' && (u.searchParams.get('parent') === 'AUTOGONE' || (body && body.parent === 'AUTOGONE'))){
      goneQ.push(u.searchParams.get('do'));
      return J({ error: '文件夹不在了', pk: 1, conf: 0, auth: 0, captcha: 0, gone: 1 }, 404);
    }
  };
  const a = insTv28('queued', { dup: 0 }, 9819);
  const p0 = W.push.length;
  await tick();
  let r = row27(a);
  ok(goneQ.length === 1 && W.push.length === p0 && !kv28('auto:id') && !kv28('tv:id') && r.stage === 'queued' && r.d.sub === undefined && !(r.d.tried || []).length,
     '列 /auto 回 404 gone：缓存的 /auto 编号清掉，这一季不退回 /auto 去推（2.7 当成「剧集区建不了」推进那个已经没了的 /auto）', { goneQ, push: W.push.slice(p0), auto: kv28('auto:id'), d: r.d });
  await tick();
  r = row27(a);
  const tv = kv28('tv:id');
  ok(kv28('auto:id') && kv28('auto:id').id === 'AUTO' && tv && tv.parent === 'AUTO' && W.push[p0] && W.push[p0].parent === tv.id && r.stage === 'download' && r.d.sub === 'ram2',
     '下一次重新找到 /auto 和剧集区，推进剧集区', { auto: kv28('auto:id'), tv, push: W.push[p0] });
  W.hook = null; delete W.lib.tvSub;
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 论坛账号 / PikPak 登录的问题（stop + forum: 1 / 503）：依赖出了问题，原地等，不烧规格、不算出错次数；这一轮后面的也不去推 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  mv28(9817, [49]); mv28(9818, [50]);
  const a = ins27('queued', { dup: 0 }, { tmdb: 9817 }), b = ins27('queued', { dup: 0 }, { tmdb: 9818 });
  const p0 = W.push.length;
  W.pushSeq = ['forum'];
  await tick();
  let ra = row27(a), rb = row27(b);
  ok(W.push.length === p0 + 1 && [ra, rb].every(r => r.stage === 'queued' && !r.d.errs && !(r.d.tried || []).length && /论坛账号/.test(r.note) && r.next - Date.now() > 9 * 60000),
     '论坛账号出了问题（stop + forum: 1）：不烧规格、不算出错，等 10 分钟；这一轮后面那条也不去推', { push: W.push.length - p0, a: [ra.note, ra.d], b: [rb.note, rb.d] });
  env.DB.db.exec("UPDATE tj_req SET next = 0");
  W.pushSeq = ['auth'];
  await tick();
  ra = row27(a); rb = row27(b);
  ok(W.push.length === p0 + 2 && [ra, rb].every(r => r.stage === 'queued' && !r.d.errs && !(r.d.tried || []).length && /PikPak 登录不上/.test(r.note) && r.next - Date.now() > 9 * 60000),
     '503（PikPak 登录不上）：同样原地等，不烧规格、不算出错次数，后面那条也不去推', { push: W.push.length - p0, a: [ra.note, ra.d], b: [rb.note, rb.d] });
  env.DB.db.exec("UPDATE tj_req SET next = 0");
  await tick();
  ok([row27(a), row27(b)].every(r => r.stage === 'download') && W.push.length === p0 + 4, '恢复了：两条都推成', [row27(a).stage, row27(b).stage]);
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 整理（911）回 left > 0：还有垃圾文件没删完 → 下一轮再整理（最多 3 次），然后照常核对 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  W.check = [];
  const a = insTv28('check', { fname: 'Show.9820.S01.1080p.WEB-DL', fkind: 'dir', sub: 'ram2', cur: { tid: 11, t: 'x', total: 4 }, tried: [] }, 9820);
  const o0 = tf27('organize').length, c0 = tf27('check').length;
  W.orgLeft = [37, 0];
  await tick();
  let r = row27(a);
  ok(tf27('organize').length === o0 + 1 && tf27('check').length === c0 && r.stage === 'check' && !r.d.org && r.d.orgN === 1 && /还有 37 个/.test(r.note),
     '整理回 left: 37：r.d.org 先不记、这一轮不核对，下一轮接着删', { d: r.d, note: r.note });
  await tick();
  r = row27(a);
  ok(tf27('organize').length === o0 + 2 && tf27('check').length === c0 + 1 && r.stage === 'rename' && r.d.org === 1 && r.d.orgN === 2,
     '第二次删完了（left: 0）：记下 org，照常核对整季', { d: r.d, stage: r.stage });
  env.DB.db.exec('DELETE FROM tj_req');
  const b = insTv28('check', { fname: 'Show.9821.S01.1080p.WEB-DL', fkind: 'dir', sub: 'ram2', cur: { tid: 11, t: 'x', total: 4 }, tried: [] }, 9821);
  const o1 = tf27('organize').length, c1 = tf27('check').length;
  W.orgLeft = [40, 40, 40, 40];
  for (let i = 0; i < 4; i++){ await tick(); if (row27(b).stage !== 'check') break; }
  r = row27(b);
  ok(tf27('organize').length === o1 + 3 && tf27('check').length === c1 + 1 && r.stage === 'rename' && r.d.org === 1 &&
     logs27(b).some(m => /整理了 3 次还剩 40 个/.test(m)),
     '一直删不完：最多整理 3 次，然后照常核对（日志写着还剩几个）', { org: tf27('organize').length - o1, d: r.d });
  W.orgLeft = [];
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 单项 copy（911）：上一次暂时性失败、没拿到作业号（那边其实开了）→ 这一次带 retry: 1，接上那个作业，不开第二个 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false, autoReady: false, vpsSlots: 4 } });
  const k = ins27('copy', { item: 'Retry.Copy.2008.1080p.mkv', kind: 'file', tag: '' });
  W.copyJobs = [8801, 8802]; W.job[8801] = { finished: false, success: false, bytes: 1, total: 9 };
  W.copyLost = 1;
  const c0 = tf27('copy').length;
  await tick();
  let r = row27(k);
  ok(tf27('copy').length === c0 + 1 && !tf27('copy')[c0][1].retry && r.stage === 'copy' && !r.d.job && r.d.cretry === 1,
     'copy 这一下回包丢了（那边开了 8801）：没有作业号，记下 cretry；平常的 copy 不带 retry', { d: r.d, body: tf27('copy')[c0][1] });
  await tick();
  r = row27(k);
  const again = tf27('copy')[c0 + 1];
  ok(again && again[1].retry === 1 && r.d.job === 8801 && r.d.cretry === undefined && JSON.stringify(W.copyJobs) === '[8802]' &&
     logs27(k).some(m => /接上了上一次/.test(m)),
     '下一次带 retry: 1：传输 Worker 认出还在跑的 8801（reused），接上，没开第二个 rclone 作业', { body: again && again[1], d: r.d, left: W.copyJobs });
  await tick();
  ok(tf27('copy').length === c0 + 2 && row27(k).d.job === 8801, '之后照常问作业进度，不再开', { copies: tf27('copy').length - c0 });
  W.copyJobs = [];
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 改名作业跑完是失败、报原名找不到（directory not found），新名字已经记下了 = 上一次其实挪完了 → 用新名字往下走 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const t = Date.now();
  /* a：作业丢过一次（lost: 1）、这是重发的那个作业 —— 这条测的就是「作业丢了以后重发改名」那条路。
     2.8 复查：以前没写 lost，第一个作业就报找不到也认新名字（那是错的，见下一段）；现在要上一个作业可能已经挪过才认 */
  const a = insTv28('rename', { fname: 'Show.9830.S01.1080p.WEB-DL', newname: 'Show.9830.S01.1080p.[Full-4]-Cuven®', fkind: 'dir', sub: 'ram2', job: 7801, lost: 1, rb: 0, rbAt: t, cur: { tid: 11, t: 'x' }, tried: [] }, 9830);
  const b = insTv28('rename', { fname: 'Show.9831.S01.1080p.WEB-DL', newname: 'Show.9831.S01.1080p.[Full-4]-Cuven®', fkind: 'dir', sub: 'ram2', job: 7802, rb: 0, rbAt: t, cur: { tid: 11, t: 'x' }, tried: [] }, 9831);
  const c = insTv28('rename', { fname: 'Show.9832.S01.1080p.WEB-DL', newname: 'Show.9832.S01.1080p.[Full-4]-Cuven®', fkind: 'dir', sub: 'ram2', job: 7803, rb: 0, rbAt: t, cur: { tid: 11, t: 'x' }, tried: [] }, 9832);
  W.job[7801] = { finished: true, success: false, error: 'directory not found' };
  W.job[7802] = { finished: true, success: false, error: 'job not found' };
  W.job[7803] = { finished: true, success: false, error: 'permission denied' };
  await tick();
  const ra = row27(a), rb = row27(b), rc = row27(c);
  ok(ra.stage === 'ready' && ra.d.item === 'Show.9830.S01.1080p.[Full-4]-Cuven®' && ra.d.fname === ra.d.item && !ra.d.rtries && !ra.d.job &&
     logs27(a).some(m => /上一次其实已经改完了/.test(m)),
     '作业丢过、重发的改名作业报 directory not found、新名字记下了：用新名字往下走（以前重试 3 次判死，文件在新名字底下没人管）', { stage: ra.stage, d: ra.d });
  ok(rb.stage === 'rename' && rb.d.rtries === 1 && rc.stage === 'rename' && rc.d.rtries === 1,
     '别的失败（job not found、没权限）照旧算一次改名出错', { b: [rb.stage, rb.d.rtries], c: [rc.stage, rc.d.rtries] });
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 复查：改名「原名找不到」只在上一个作业可能已经挪过（丢了 / 卡住停掉 / 跑完是别的失败）时才认新名字；
      第一个作业就报找不到 = 原名本来就不在：不认新名字，照 2.7 重试 3 次判死，写清楚原因 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const t = Date.now();
  const NEW = (n) => 'Show.' + n + '.S01.1080p.[Full-4]-Cuven®', OLD = (n) => 'Show.' + n + '.S01.1080p.WEB-DL';
  /* 传输 Worker 的改名：照 rq 里排好的回（'404' = 909 / 910 的模拟同步当场回 directory not found；数字 = 开了这个作业） */
  const rq = [];
  W.hook = (u, m, body) => {
    if (u.host !== 'transfer.cuven.us' || u.pathname !== '/api/link/rename' || !rq.length) return;
    W.tf.push(['rename', body]);
    const x = rq.shift();
    return x === '404' ? J({ error: 'directory not found' }, 404) : J({ name: NEW(body.dir.split('.')[1]), jobid: x, sub: body.to || '' });
  };
  const a = insTv28('rename', { fname: OLD(9860), newname: NEW(9860), fkind: 'dir', sub: 'ram2', job: 7860, rb: 0, rbAt: t, cur: { tid: 11, t: 'x' }, tried: [] }, 9860);
  W.job[7860] = { finished: true, success: false, error: 'directory not found' };
  await tick();
  let r = row27(a);
  ok(r.stage === 'rename' && r.d.rtries === 1 && r.d.fname === OLD(9860) && !r.d.item && !logs27(a).some(m => /上一次其实已经改完了/.test(m)),
     '第一个改名作业就报 directory not found（之前没有作业丢过、停过）：不认新名字，算一次改名出错', { stage: r.stage, d: r.d });
  /* 重发：909 / 910 的模拟同步当场 404、真 rclone 的作业跑完还是找不到 —— 都不认新名字，3 次判死 */
  rq.push('404', 7861, 7862, 7863);
  W.job[7861] = W.job[7862] = W.job[7863] = { finished: true, success: false, error: 'directory not found' };
  for (let i = 0; i < 10 && row27(a).stage === 'rename'; i++){ env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(a); await tick(); }
  r = row27(a);
  ok(r.stage === 'failed' && /改名失败：directory not found/.test(r.note) && r.d.fname === OLD(9860) && !logs27(a).some(m => /上一次其实已经改完了/.test(m)),
     '重发也报找不到（当场 404、作业跑完都算）：不认新名字，3 次后判死、写清楚原名找不到（不会拿一个不存在的新名字去传、去核对）', { stage: r.stage, note: r.note, d: r.d });
  env.DB.db.exec('DELETE FROM tj_req');

  /* 卡住停掉重发，重发的作业报原名找不到 = 停掉之前那个其实挪完了：用新名字往下走 */
  const b = insTv28('rename', { fname: OLD(9861), newname: NEW(9861), fkind: 'dir', sub: 'ram2', job: 7865, rb: 0, rbAt: t - 31 * 60000, cur: { tid: 11, t: 'x' }, tried: [] }, 9861);
  W.job[7865] = { finished: false, success: false, bytes: 0, total: 9 };
  rq.length = 0; rq.push(7866);
  W.job[7866] = { finished: true, success: false, error: 'directory not found' };
  for (let i = 0; i < 6 && row27(b).stage === 'rename'; i++){ env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(b); await tick(); }
  r = row27(b);
  ok((W.stopped || []).includes(7865) && r.stage === 'ready' && r.d.item === NEW(9861) && logs27(b).some(m => /上一次其实已经改完了/.test(m)),
     '改名卡住停掉、重发的作业报原名找不到：停掉的那个其实挪完了，用新名字往下走', { stage: r.stage, d: r.d });
  env.DB.db.exec('DELETE FROM tj_req');

  /* 作业丢过（lost）：重发当场 404（909 / 910 的模拟同步）也认新名字（2.7 起的那条路，照旧） */
  const c = insTv28('rename', { fname: OLD(9862), newname: NEW(9862), fkind: 'dir', sub: 'ram2', job: 0, lost: 1, cur: { tid: 11, t: 'x' }, tried: [] }, 9862);
  rq.length = 0; rq.push('404');
  await tick();
  r = row27(c);
  ok(r.stage === 'ready' && r.d.item === NEW(9862), '作业丢过一次、重发当场回原名找不到：用新名字往下走', { stage: r.stage, d: r.d });
  W.hook = null;
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 复查：推送 200 但回包是空的 / 读到一半断了 / 半截 JSON（那边其实建成了）：当结果不明 —— 不烧规格、不建第二个任务；
      影片库明说 ok: 0（不是 retry）才烧 ── */
{
  reset26(); W.caps = ['sub', 'batch']; W.pushSeq = [];
  await call('POST', '/admin/api/cfg', { admin: true, body: { pkUser: 'pk@x.com', pkPass: 'pkpass', batch: false, autoReady: false, pkSlots: 16, vpsSlots: 4 } });
  for (const [mode, tmdb, tid] of [['bodyerr', 9850, 60], ['empty', 9851, 62], ['cut', 9852, 64], ['othertid', 9854, 68]]){
    mv28(tmdb, [tid, tid + 1]);
    const a = ins27('queued', { dup: 0 }, { tmdb });
    const p0 = W.push.length, n0 = W.pushNew;
    W.pushSeq = [mode];
    await tick();
    let r = row27(a);
    const w = r.next - Date.now();
    ok(r.stage === 'queued' && r.d.pushTry && r.d.pushTry.tid === tid && !(r.d.tried || []).length && !r.d.errs && w > 2 * 60000 && w <= 3 * 60000 &&
       !logs27(a).some(m => /推不了/.test(m)) && W.pushNew === n0 + 1,
       '推送回 200、回包 ' + mode + '：当结果不明（记下 pushTry、3 分钟后再推），不烧规格、不记「推不了」', { mode, d: r.d, w, logs: logs27(a) });
    await tick();
    r = row27(a);
    ok(W.push[p0 + 1] && W.push[p0 + 1].tid === tid && W.push[p0 + 1].check === 1 && r.stage === 'download' && r.d.task === W.pushRec['AUTO:' + tid].task &&
       W.pushNew === n0 + 1 && r.d.pushTry === undefined && !(r.d.tried || []).length,
       '回包 ' + mode + '：下一次带 check 推同一个规格，认领那边建成的任务，只有一个云下载任务', { mode, push: W.push.slice(p0), d: r.d, made: W.pushNew - n0 });
    env.DB.db.prepare('DELETE FROM tj_req WHERE id = ?').run(a);
  }
  /* 影片库明说这一部推不了（ok: 0、不是 retry）：照旧烧这个规格、换下一个 */
  mv28(9853, [66, 67]);
  const b = ins27('queued', { dup: 0 }, { tmdb: 9853 });
  const p1 = W.push.length;
  W.pushSeq = ['bad'];
  await tick();
  let r = row27(b);
  ok(r.stage === 'queued' && (r.d.tried || []).includes(66) && r.d.pushTry === undefined && logs27(b).some(m => /推不了 V66.*没有种子/.test(m)),
     '影片库回 ok: 0（不是 retry）：照旧烧这个规格', { d: r.d, logs: logs27(b) });
  await tick();
  r = row27(b);
  ok(W.push[p1 + 1] && W.push[p1 + 1].tid === 67 && W.push[p1 + 1].check === 0 && r.stage === 'download', '换下一个规格推成', { push: W.push.slice(p1) });
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 复查：推送回 503 + pk（影片库那边 PikPak 登录不上 / 要验证码 / 冷却中：v7.2 只在一开头登录那一下回，任务还没建）——
      不记 pushTry（恢复后不带 check、影片库不用先列一遍任务），不算影片库熔断；5xx 带 pk 也不记；没带 pk 的 5xx 照旧记 ── */
{
  reset26(); W.caps = ['sub', 'batch']; W.pushSeq = [];
  mv28(9855, [70]);
  const a = ins27('queued', { dup: 0 }, { tmdb: 9855 });
  const p0 = W.push.length;
  W.pushSeq = ['auth', 'auth', 'auth', 'auth'];
  for (let i = 0; i < 4; i++){ await tick(); env.DB.db.exec('UPDATE tj_req SET next = 0'); }
  let r = row27(a), h = health28().lb || {};
  ok(W.push.length === p0 + 4 && r.stage === 'queued' && r.d.pushTry === undefined && !r.d.errs && !(r.d.tried || []).length && /PikPak 登录不上/.test(r.note),
     '503 + pk 连着 4 次：不记 pushTry（任务还没建），不算出错、不烧规格', { d: r.d, note: r.note });
  ok(!(h.fails > 0) && !(h.open > Date.now()) && !(h.trips > 0), '503 + pk 不算影片库熔断的失败（影片库好好的，是它那边的 PikPak 登录不上；以前每 10 分钟一次试探就记一次，3 次熔断）', h);
  await tick();
  r = row27(a);
  ok(W.push[p0 + 4] && W.push[p0 + 4].check === 0 && r.stage === 'download', '恢复了：照常推（不带 check）', { push: W.push[p0 + 4], stage: r.stage });
  env.DB.db.exec('DELETE FROM tj_req');

  /* 502 + pk（PikPak 那头连不上，也是登录那一下）：不记 pushTry；照旧算一次暂时性出错 */
  mv28(9856, [71]);
  const b = ins27('queued', { dup: 0 }, { tmdb: 9856 });
  W.pushSeq = ['pk502'];
  await tick();
  r = row27(b);
  ok(r.stage === 'queued' && r.d.pushTry === undefined && r.d.errs === 1 && !(r.d.tried || []).length, '502 + pk：不记 pushTry，照旧算一次暂时性出错', { d: r.d });
  env.DB.db.exec('DELETE FROM tj_req');

  /* 没带 pk 的 5xx（影片库自己出了事，任务可能已经建成）：照旧记 pushTry，下一次带 check 认领 */
  mv28(9857, [72]);
  const c = ins27('queued', { dup: 0 }, { tmdb: 9857 });
  const p2 = W.push.length, n2 = W.pushNew;
  W.pushSeq = ['crash'];
  await tick();
  r = row27(c);
  ok(r.stage === 'queued' && r.d.pushTry && r.d.pushTry.tid === 72, '没带 pk 的 500：照旧记 pushTry', { d: r.d });
  env.DB.db.exec('UPDATE tj_req SET next = 0');
  await tick();
  r = row27(c);
  ok(W.push[p2 + 1] && W.push[p2 + 1].check === 1 && r.stage === 'download' && W.pushNew === n2 + 1, '下一次带 check，认领建成的那个，只有一个任务', { push: W.push.slice(p2), made: W.pushNew - n2 });
  env.DB.db.exec('DELETE FROM tj_req');

  /* 列 /auto 时碰上 503 + pk（缓存的文件夹编号没了，要重新问）：和推送碰上的一样原地等 10 分钟、不算出错、不算熔断；
     这一轮后面那条也不再去问（以前算暂时性出错，每一条都去列一次，3 次熔断） */
  reset26();
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'auto:id'");
  mv28(9858, [73]); mv28(9859, [74]);
  const d = ins27('queued', { dup: 0 }, { tmdb: 9858 }), e = ins27('queued', { dup: 0 }, { tmdb: 9859 });
  const lsQ = [], p3 = W.push.length;
  W.hook = (u) => {
    if (u.host === 'lb.cuven.us' && u.pathname === '/api/pikpak' && u.searchParams.get('do') === 'ls'){
      lsQ.push(1); return J({ error: 'PikPak 登录冷却中，稍后再试', pk: 1, conf: 0, auth: 1, captcha: 0, gone: 0 }, 503);
    }
  };
  await tick();
  const rd = row27(d), re = row27(e);
  h = health28().lb || {};
  ok(lsQ.length === 1 && W.push.length === p3 && [rd, re].every(x => x.stage === 'queued' && !x.d.errs && /PikPak 登录不上/.test(x.note) && x.next - Date.now() > 9 * 60000) &&
     !(h.fails > 0),
     '列 /auto 碰上 503 + pk：原地等 10 分钟、不算出错、不算熔断；这一轮后面那条不再去列', { ls: lsQ.length, d: [rd.note, rd.d.errs], e: [re.note, re.d.errs], h });
  W.hook = null;
  env.DB.db.exec('UPDATE tj_req SET next = 0');
  await tick();
  ok(row27(d).stage === 'download' && row27(e).stage === 'download', '恢复了：两条都推成', [row27(d).stage, row27(e).stage]);
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 影片库 409 是按源排的闸门忙：这一轮后面同一个源排队的也照 Retry-After 一起等，不再去排一次闸门；别的源照常推 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  mv28(9840, [51]); mv28(9841, [52]);
  W.versions['tv:9842:1'] = [{ tid: 53, title: 'Show 9842 S01 全4集 1080p', mb: 1, labels: [], res: '1080p', total: 4 }];
  const a = ins27('queued', { dup: 0 }, { tmdb: 9840 }), b = ins27('queued', { dup: 0 }, { tmdb: 9841 });
  const tv = insTv28('queued', { dup: 0 }, 9842);
  const p0 = W.push.length;
  W.busyWait = 9; W.pushSeq = ['busy'];
  await tick();
  const ra = row27(a), rb = row27(b), rt = row27(tv);
  const pushed = W.push.slice(p0);
  ok(pushed.length === 2 && pushed[0].tid === 51 && pushed[1].tid === 53 && ra.stage === 'queued' && rb.stage === 'queued' && rt.stage === 'download' &&
     !ra.d.errs && !rb.d.errs && /影片库忙/.test(rb.note) && rb.next === ra.next && ra.next - Date.now() > 8000 && ra.next - Date.now() <= 9000,
     '同一轮里电影这个源碰上 409：后面那部电影不再去排闸门、照 Retry-After 一起等，不算出错；剧集（别的源）照常推', { pushed: pushed.map(x => x.tid), a: [ra.note, ra.next - Date.now()], b: [rb.note, rb.next - Date.now()], tv: rt.stage });
  await tick();
  ok(row27(a).stage === 'download' && row27(b).stage === 'download' && W.push.length === p0 + 4, '下一轮两部电影都推成', [row27(a).stage, row27(b).stage]);
  W.busyWait = 7;
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ══════════════════════════════════════════════════════════════════
   2.8 剧集区要片库点头：传输 Worker 会 sub 不够，片库（Stream v25.4+）在 /api/auto/sync 的回包里说它读的剧集区（tvSub）
   和这里的 tvSub 一样，新推的剧集才放 /auto/ram2；老版本（没有 tvSub / 404）、说 ''、说别的名字、还没问到过 → 照旧 /auto
   ══════════════════════════════════════════════════════════════════ */
const stSet28 = (sub, at) => env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('st:sub', ?, 0) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = 0")
  .run(JSON.stringify({ sub, at }));
const stDel28 = () => env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'st:sub'");
/* 数 st:sub 写了几次（没变就不该写）；st:try（复查：顺手问没问成）写了几次，stTryFail = 写 st:try 的时候 D1 出错 */
let stW = 0, stTryW = 0, stTryFail = false;
const prepSt = env.DB.prepare;
env.DB.prepare = function (sql){
  const st = prepSt.call(this, sql);
  if (/^INSERT INTO tj_kv/.test(sql)){
    const b = st.bind;
    st.bind = (...a) => {
      if (a[0] === 'st:sub') stW++;
      if (a[0] === 'st:try'){ stTryW++; if (stTryFail) st.run = async () => { throw new Error('D1：写失败'); }; }
      return b(...a);
    };
  }
  return st;
};
/** 片库收到的「顺手问一次」：不带名字、追踪码、TMDB 编号的 /api/auto/sync */
const bare28 = (from) => W.sync.slice(from).filter(x => !x.items.length && !x.codes.length && !x.tmdbs.length);
/** 一季剧集的样子（推送落成的文件夹、版本表） */
const show28 = (tmdb, tid) => {
  LAYOUT[tid] = () => ['Show.' + tmdb + '.S01.1080p.WEB-DL', [['E01.mkv', 1e9], ['E02.mkv', 1e9], ['E03.mkv', 1e9], ['E04.mkv', 1e9]]];
  W.versions['tv:' + tmdb + ':1'] = [{ tid, title: 'Show ' + tmdb + ' S01 全4集 1080p', mb: 1, labels: [], res: '1080p', total: 4 }];
};
/** 传输收到的、点名这一季的调用（organize / check / rename / copy / verify / purge …） */
const tfFor28 = (from, tmdb) => W.tf.slice(from).filter(([, b]) => JSON.stringify(b || {}).includes('Show.' + tmdb + '.'));
const tvHome28 = () => kv28('tv:id');
const wipe28 = () => { env.DB.db.exec('DELETE FROM tj_req'); for (const t of [...W.tasks.keys()]) finishTask(t); };
const flow28 = () => { W.verifyOK = true; W.verifySeq = []; W.check = []; W.copyJobs = []; W.renameDone = false; W.orgLeft = []; W.copyLost = 0;
  W.tfDown = 0; W.pushSeq = []; W.pushStop = null; W.job[88] = { finished: true, success: true, bytes: 1, total: 1 }; W.job[77] = { finished: true, success: true, bytes: 2, total: 2 }; };

/* ── 片库是老版本（回包没有 tvSub）：剧集推进 /auto，传输调用不带 sub；片库升级（回 tvSub: ram2）以后新推的进 /auto/ram2，
      早推的照它记下的走（不挪）；片库说的没变不写 tj_kv ── */
{
  reset26(); W.caps = ['sub', 'batch']; W.tvName = 'ram2'; flow28();
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false, autoReady: true, tagNames: true, tvSub: 'ram2', pkSlots: 16, vpsSlots: 4 } });
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {} };          // 比 v25.4 老：回包里没有 tvSub
  show28(9850, 60); show28(9851, 61);
  const tf0 = W.tf.length, p0 = W.push.length;
  const a = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'tv', id: 9850, season: 1 } }))[1].request.id;
  stW = 0;
  await tick();
  let ra = row27(a);
  ok(W.push[p0] && W.push[p0].parent === 'AUTO' && ra.stage === 'download' && ra.d.sub === undefined && kv28('st:sub') && kv28('st:sub').sub === '' && stW === 1,
     '片库是老版本（回包没有 tvSub）：传输 Worker 会 sub 也照旧推进 /auto，st:sub 记下 \'\'', { push: W.push[p0], d: ra.d, st: kv28('st:sub'), stW });
  const [, s1] = await call('GET', '/admin/api/state', { admin: true });
  ok(s1.caps.tfSub === 'ram2' && s1.caps.sub === '' && s1.caps.stream === '' && !s1.caps.stOk && s1.caps.stAt > 0,
     '面板：传输 Worker 认得 ram2，片库是老版本 → 剧集先放 /auto', s1.caps);

  /* 片库升级到 v25.4：回 tvSub: ram2 */
  W.lib.tvSub = 'ram2';
  const s0 = W.sync.length;
  stW = 0;
  const b = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'tv', id: 9851, season: 1 } }))[1].request.id;
  for (let i = 0; i < 20; i++){
    for (const t of [...W.tasks.keys()]) finishTask(t);
    await tick();
    if (row27(a).stage === 'done' && row27(b).stage === 'done') break;
  }
  ra = row27(a); const rb = row27(b);
  const tv = tvHome28();
  const pb = W.push.slice(p0).find(p => p.tid === 61);
  ok(ra.stage === 'done' && rb.stage === 'done', '两季都传完、就绪', [ra.stage, ra.note, rb.stage, rb.note]);
  ok(tv && pb && pb.parent === tv.id && tv.name === 'ram2' && rb.d.sub === 'ram2', '片库说 tvSub: ram2 以后：新推的这一季进 /auto/ram2', { tv, pb, sub: rb.d.sub });
  ok(ra.d.sub === undefined, '片库升级之前推的那一季：照它记下的（/auto）走完，不挪', ra.d);
  const ca = tfFor28(tf0, 9850), cb = tfFor28(tf0, 9851);
  const ops = (l) => [...new Set(l.map(x => x[0]))].sort().join();
  ok(['check', 'copy', 'organize', 'purge', 'rename', 'verify'].every(op => ops(ca).includes(op)) && ca.every(([, x]) => x.sub === undefined && x.to === undefined),
     '早推的那一季：整理、核对、改名、传输、核对两端、删 PikPak 都不带 sub', { ops: ops(ca), bad: ca.filter(([, x]) => x.sub !== undefined) });
  ok(['check', 'copy', 'organize', 'purge', 'rename', 'verify'].every(op => ops(cb).includes(op)) && cb.every(([, x]) => x.sub === 'ram2' && (x.to === undefined || x.to === 'ram2')),
     '新推的那一季：每一个传输调用都带 sub: ram2', { ops: ops(cb), bad: cb.filter(([, x]) => x.sub !== 'ram2') });
  ok(W.sync.length - s0 >= 3 && stW === 1 && kv28('st:sub').sub === 'ram2',
     '片库问了好几次、回的都是 ram2：st:sub 只在变的那一下写了一次（没变不写）', { asks: W.sync.length - s0, stW, st: kv28('st:sub') });
  const [, s2] = await call('GET', '/admin/api/state', { admin: true });
  ok(s2.caps.sub === 'ram2' && s2.caps.stream === 'ram2' && s2.caps.stOk, '面板：片库认得 /auto/ram2', s2.caps);
  wipe28();
}

/* ── 片库说 tvSub: ''（v25.4 没开分层）或者别的名字：剧集照旧推进 /auto（tvSub 记下它说的） ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  stSet28('ram2', Date.now());
  show28(9852, 62); show28(9853, 63);
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: '' };
  const p0 = W.push.length;
  const c1 = insTv28('queued', {}, 9852);                             // 新请求：先核对片库（v2.5），顺带拿到 tvSub
  await tick();
  ok(W.push[p0] && W.push[p0].parent === 'AUTO' && row27(c1).d.sub === undefined && kv28('st:sub').sub === '',
     '片库说 tvSub: \'\'（没开分层）：剧集推进 /auto', { push: W.push[p0], st: kv28('st:sub') });
  W.lib.tvSub = 'ram9';
  const c2 = insTv28('queued', {}, 9853);
  await tick();
  const p2 = W.push.slice(p0).find(p => p.tid === 63);
  ok(p2 && p2.parent === 'AUTO' && row27(c2).d.sub === undefined && kv28('st:sub').sub === 'ram9',
     '片库读的是 /auto/ram9（和这里的 ram2 对不上）：剧集推进 /auto', { push: p2, st: kv28('st:sub') });
  const [, s] = await call('GET', '/admin/api/state', { admin: true });
  ok(s.caps.stream === 'ram9' && !s.caps.stOk && s.caps.sub === '' && s.caps.tfSub === 'ram2', '面板拿得到片库说的名字（对不上）', s.caps);
  wipe28(); delete W.lib.tvSub;
}

/* ── 从来没问到过片库 / 6 小时没人问过：推剧集之前、一轮的最后顺手问一次（不带名字），一次调用最多一次；问到了没变不写 ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  show28(9854, 64);
  stDel28();
  const e = insTv28('queued', { dup: 0 }, 9854);                       // 已经核对过片库（dup: 0）：这一条不会再去问片库
  const s0 = W.sync.length, p0 = W.push.length;
  await tick();
  ok(bare28(s0).length === 1 && W.sync.length - s0 === 1 && W.push[p0] && W.push[p0].parent === (tvHome28() || {}).id && row27(e).d.sub === 'ram2',
     '从来没问到过片库：推剧集之前顺手问一次（只问一次），片库说 ram2 → 推进 /auto/ram2', { sync: W.sync.slice(s0), push: W.push[p0], d: row27(e).d });
  wipe28();
  /* 6 小时没人问过（没有新的剧集要推）：一轮的最后顺手问一次；at 旧了顺手更新（这一下写一次），下一轮就不再问 */
  advance(6 * 3600e3);
  const s1 = W.sync.length, at1 = (kv28('st:sub') || {}).at || 0;
  stW = 0;
  await tick();
  ok(bare28(s1).length === 1 && W.sync.length - s1 === 1 && stW === 1 && (kv28('st:sub') || {}).sub === 'ram2' && kv28('st:sub').at > at1,
     '6 小时没人问过片库：定时任务最后顺手问一次（不带名字），旧了的 at 更新一下', { sync: W.sync.slice(s1), stW, st: kv28('st:sub') });
  const s2 = W.sync.length;
  stW = 0;
  await tick(); await tick();
  ok(W.sync.length === s2 && stW === 0, '刚问过：接下来几轮不再问、不写', { sync: W.sync.slice(s2), stW });
  /* 片库回 401（口令对不上）：不算问到了，记着的不动 */
  advance(6 * 3600e3 + 60e3);
  const at2 = (kv28('st:sub') || {}).at;
  W.hook = (u) => u.host === 'stream.cuven.online' && u.pathname === '/api/auto/sync' ? J({ error: 'bad key' }, 401) : null;
  stW = 0;
  const [, l401] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  W.hook = null;
  ok(l401.stream.off && !('tvSub' in l401.stream) && stW === 0 && kv28('st:sub').sub === 'ram2' && kv28('st:sub').at === at2,
     '片库回 401：没问成，st:sub 不动', { stream: l401.stream, st: kv28('st:sub'), stW });
  /* 很老的片库（没有 /api/auto/sync，404）：当成老版本，记 ''；测试连接写清楚 */
  W.lib.mode = 404;
  const [, l404] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(l404.stream.off && l404.stream.tvSub === '' && l404.stream.want === 'ram2' && kv28('st:sub').sub === '', '很老的片库（404）：测试连接回 tvSub \'\'，记下 \'\'（剧集先放 /auto）', l404.stream);
  W.lib.mode = 'on';
  const [, lOn] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(lOn.stream.ok && !lOn.stream.off && lOn.stream.tvSub === 'ram2' && lOn.stream.want === 'ram2' && kv28('st:sub').sub === 'ram2',
     '测试连接：片库回 tvSub ram2，和这里一样（面板写「片库认得 /auto/ram2」）', lOn.stream);
  const html = (await call('GET', '/'))[1];
  ok(typeof html === 'string' && html.includes('片库认得 /auto/') && html.includes('片库是老版本') && html.includes('：剧集先放 /auto') && html.includes('function stLine'),
     '面板：测试连接和传输那一行写着片库认不认剧集区');
  wipe28();
}

/* ── 片库熔断中：不顺手问，用上一次的（旧了也用）；从来没问到过 = 不知道 → /auto ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  show28(9855, 65); show28(9856, 66);
  const old = Date.now() - 7 * 3600e3;
  stSet28('ram2', old);
  const open = { fails: 0, trips: 1, open: Date.now() + 3600e3, err: '片库：HTTP 500', ok: 0, bad: Date.now() };
  env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('health', ?, 0) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = 0").run(JSON.stringify({ stream: open }));
  const f = insTv28('queued', { dup: 0 }, 9855);
  const s0 = W.sync.length, p0 = W.push.length;
  stW = 0;
  await tick();
  ok(W.sync.length === s0 && stW === 0 && kv28('st:sub').at === old && W.push[p0] && W.push[p0].parent === (tvHome28() || {}).id && row27(f).d.sub === 'ram2',
     '片库熔断中：不去问，用上一次记下的（ram2，旧了也用）', { sync: W.sync.slice(s0), stW, st: kv28('st:sub'), push: W.push[p0] });
  stDel28();
  const g = insTv28('queued', { dup: 0 }, 9856);
  await tick();
  const pg = W.push.slice(p0).find(p => p.tid === 66);
  ok(W.sync.length === s0 && pg && pg.parent === 'AUTO' && row27(g).d.sub === undefined && !kv28('st:sub'),
     '片库熔断中、从来没问到过：不知道 → 剧集照旧推进 /auto', { push: pg, st: kv28('st:sub') });
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'health'");
  wipe28();
}

/* ── 一轮的子请求预算用完：不顺手问，记着的不动；下一轮有预算了，推剧集之前再问 ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, pkSlots: 20 } });
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const old = Date.now() - 7 * 3600e3;
  stSet28('ram2', old);
  const deep = (tag) => {
    const root = 'stdeep' + tag, F = (id, name, parent, kind = 'drive#folder', size = '0') =>
      W.files.set(id, { id, name, kind, parent_id: parent, size, phase: 'PHASE_TYPE_COMPLETE', trashed: false });
    F(root, 'StDeep.' + tag + '.2020.1080p', 'AUTO');
    F(root + 'v', 'StDeep.' + tag + '.2020.1080p.mkv', root, 'drive#file', '5000000000');
    for (let i = 0; i < 12; i++){ F(root + 'a' + i, 'd' + i, root); for (let j = 0; j < 12; j++) F(root + 'a' + i + 'b' + j, 'e' + j, root + 'a' + i); }
    return root;
  };
  ['A', 'B'].forEach((tag, i) => env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('movie', ?, 0, 'deep', '["u_alice00001"]', 'clean', '', ?, 1, 1, 1, 0)`).run(9857 + i, JSON.stringify({ file: deep(tag), cur: { tid: 1, t: 'x' }, tried: [] })));
  show28(9859, 67);
  const h = insTv28('queued', { dup: 0 }, 9859);
  const s0 = W.sync.length, p0 = W.push.length;
  stW = 0;
  await tick();
  const l1 = lastTick();
  ok(l1.fetches === 42 && l1.over >= 1 && W.sync.length === s0 && stW === 0 && kv28('st:sub').at === old && row27(h).stage === 'queued',
     '这一轮的子请求用完了：不顺手问片库，st:sub 不动', { l1, sync: W.sync.slice(s0), stW, st: kv28('st:sub'), h: row27(h).stage });
  let n = 0;
  for (; n < 3 && row27(h).stage === 'queued'; n++) await tick();
  const ph = W.push.slice(p0).find(p => p.tid === 67);
  ok(ph && ph.parent === (tvHome28() || {}).id && row27(h).d.sub === 'ram2' && bare28(s0).length === 1 && stW === 1 && kv28('st:sub').at > old,
     '下一轮有预算了：推剧集之前顺手问一次片库（只一次），旧了的 at 更新一下，推进 /auto/ram2', { n, ph, sync: bare28(s0), stW, st: kv28('st:sub') });
  wipe28();
}

/* ══════════════════════════════════════════════════════════════════
   2.8 剧集区要片库点头 · 复查（四处，拿复查之前的版本跑会失败）
   ══════════════════════════════════════════════════════════════════ */
/** 片库收到的不带名字的 /api/auto/sync（W.hook 先接住的那几种回法 W.sync 里没有，自己数） */
const stHook28 = (status, body) => { const h = { asks: 0 };
  W.hook = (u) => u.host === 'stream.cuven.online' && u.pathname === '/api/auto/sync' ? (h.asks++, J(body, status)) : null;
  return h; };

/* ── 复查 1：结果不明的那一次推送记下推到了哪个区（pushTry.sub），带 check 再推照它推。原因 = 影片库 v7.2 只在同一个 parent 里找
      上一次的任务：片库说的中途变了，重新决定就推到另一个区、找不到、建第二个云下载任务，头一个晾在老地方 ── */
{
  reset26(); W.caps = ['sub', 'batch']; W.tvName = 'ram2'; flow28();
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: false, tvSub: 'ram2', pkSlots: 16, vpsSlots: 4 } });
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  await call('POST', '/admin/api/links', { admin: true, body: {} });            // 传输 Worker 会 sub、片库认 ram2
  show28(9860, 70); show28(9861, 71); show28(9862, 72);
  /* 推进 /auto/ram2、回包路上断了（影片库其实建成了）；片库改口说不分层（''）；再推照旧推进 ram2、带 check 认领 */
  const a = insTv28('queued', { dup: 0 }, 9860);
  const p0 = W.push.length, n0 = W.pushNew;
  W.pushSeq = ['lost'];
  await tick();
  let r = row27(a);
  const tv = tvHome28();
  ok(tv && W.push[p0] && W.push[p0].parent === tv.id && r.stage === 'queued' && r.d.pushTry && r.d.pushTry.tid === 70 && r.d.pushTry.sub === 'ram2',
     '复查：推进 /auto/ram2 结果不明，pushTry 记下推到了 ram2', { push: W.push[p0], d: r.d });
  W.lib.tvSub = '';
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(kv28('st:sub').sub === '', '片库改口：不分层（\'\'）', kv28('st:sub'));
  await tick();
  r = row27(a);
  ok(W.push[p0 + 1] && W.push[p0 + 1].parent === tv.id && W.push[p0 + 1].check === 1 && r.stage === 'download' && r.d.sub === 'ram2' &&
     r.d.pushTry === undefined && W.pushNew === n0 + 1 && logs27(a).some(m => /认领了上一次/.test(m)),
     '复查：片库说的变了，再推照上一次的 ram2 推、带 check 认领，只有一个云下载任务（不推到 /auto 再建一个）',
     { push: W.push.slice(p0), d: r.d, made: W.pushNew - n0 });

  /* 反过来：片库是老版本时推进 /auto、结果不明（unsure）；片库升级认 ram2 以后，再推照旧推进 /auto 认领 */
  delete W.lib.tvSub;
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const b = insTv28('queued', { dup: 0 }, 9861);
  const p1 = W.push.length, n1 = W.pushNew;
  W.pushSeq = ['unsure'];
  await tick();
  r = row27(b);
  ok(W.push[p1] && W.push[p1].parent === 'AUTO' && r.d.pushTry && r.d.pushTry.sub === '', '复查：片库是老版本，推进 /auto 结果不明，pushTry 记下 \'\'（/auto）', { push: W.push[p1], d: r.d });
  W.lib.tvSub = 'ram2';
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  await tick();
  r = row27(b);
  ok(W.push[p1 + 1] && W.push[p1 + 1].parent === 'AUTO' && W.push[p1 + 1].check === 1 && r.stage === 'download' && r.d.sub === undefined && W.pushNew === n1 + 1,
     '复查：片库升级认 ram2 了，结果不明的那一季照旧推回 /auto 认领（新推的才进 ram2）', { push: W.push.slice(p1), d: r.d, made: W.pushNew - n1 });

  /* 复查之前记下的 pushTry（没有 sub，那时候只看传输 Worker 就推进了 ram2）；片库是老版本：照那时候的推回 ram2 认领 */
  const c3 = insTv28('queued', { dup: 0 }, 9862);
  const p2 = W.push.length, n2 = W.pushNew;
  W.pushSeq = ['lost'];
  await tick();
  const d3 = row27(c3).d;
  ok(W.push[p2] && W.push[p2].parent === tv.id && d3.pushTry && d3.pushTry.sub === 'ram2', '推进 ram2 结果不明', { push: W.push[p2], d: d3 });
  delete d3.pushTry.sub;
  env.DB.db.prepare('UPDATE tj_req SET data = ? WHERE id = ?').run(JSON.stringify(d3), c3);
  delete W.lib.tvSub;
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  await tick();
  r = row27(c3);
  ok(W.push[p2 + 1] && W.push[p2 + 1].parent === tv.id && W.push[p2 + 1].check === 1 && r.stage === 'download' && r.d.sub === 'ram2' && W.pushNew === n2 + 1,
     '复查：升级之前记下的 pushTry（没有 sub）照传输 Worker 的剧集区推回 ram2 认领，片库是老版本也不推到 /auto 再建一个',
     { push: W.push.slice(p2), d: r.d, made: W.pushNew - n2 });
  wipe28(); W.pushSeq = [];
}

/* ── 复查 2：顺手问片库没问成（401 / 403 不抛错、不熔断；5xx、连不上）记 st:try，30 分钟里不再顺手问。
      原因 = st:sub 一直是旧的 / 空的，一分钟一轮、每一轮最后都要再问一遍（一天 1440 次、每次占这一轮一个子请求） ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  stDel28();
  let h = stHook28(403, { error: 'bad key' });
  stTryW = 0; stW = 0;
  for (let i = 0; i < 5; i++) await tick();
  ok(h.asks === 1 && !kv28('st:sub') && kv28('st:try') && stTryW === 1 && stW === 0,
     '复查：片库回 403，5 轮空转只顺手问了 1 次；st:try 记下（写一次），st:sub 不动', { asks: h.asks, st: kv28('st:sub'), tr: kv28('st:try'), stTryW });
  advance(30 * 60e3);
  await tick();
  ok(h.asks === 2 && stTryW === 2, '30 分钟以后再顺手问一次', { asks: h.asks, stTryW });
  advance(30 * 60e3);
  h = stHook28(500, { error: 'Internal error' });
  for (let i = 0; i < 5; i++) await tick();
  const hs = health28().stream || {};
  ok(h.asks === 1 && !(hs.open > Date.now()) && !kv28('st:sub'),
     '复查：片库 5xx 也是 30 分钟里只顺手问一次（不用等熔断）', { asks: h.asks, stream: hs });
  W.hook = null;
  /* 恢复了：30 分钟后问到了，记下 ram2，接下来不再问 */
  advance(30 * 60e3);
  const s0 = W.sync.length;
  await tick(); await tick();
  ok(bare28(s0).length === 1 && kv28('st:sub') && kv28('st:sub').sub === 'ram2', '片库恢复：30 分钟后问到了，记下 ram2，下一轮不再问', { sync: bare28(s0), st: kv28('st:sub') });
  /* 面板「测试连接」不受 st:try 管：一点就问 */
  stDel28();
  env.DB.db.prepare("INSERT INTO tj_kv (k, v, exp) VALUES ('st:try', ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, exp = excluded.exp")
    .run(JSON.stringify({ at: Date.now(), err: 'x' }), Date.now() + 1800e3);
  const [, l] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(l.stream.tvSub === 'ram2' && kv28('st:sub') && kv28('st:sub').sub === 'ram2', '「测试连接」照样问片库、记下它说的', l.stream);
  env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('st:try', 'health')");
}

/* ── 复查 3：一轮最后的顺手问和追踪一样只在 22 秒之内。原因 = 它的只读超时是 30 秒（只受 95 秒的截止时刻管），一轮已经用了 50 秒、
      片库又慢，这一轮就跑过 60 秒，下一分钟的定时任务拿不到租约 ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const old = Date.now() - 7 * 3600e3;
  stSet28('ram2', old);
  mv28(9863, [73]);
  const m = ins27('queued', { dup: 0 }, { tmdb: 9863 });
  let slow = 1;
  W.hook = (u) => { if (slow && u.host === 'lb.cuven.us' && u.pathname === '/api/link/versions'){ slow = 0; advance(25000); } return null; };
  const s0 = W.sync.length;
  await tick(); W.hook = null;
  const l = lastTick();
  ok(l.ms > 22000 && row27(m).stage === 'download' && bare28(s0).length === 0 && kv28('st:sub').at === old,
     '复查：这一轮已经过了 22 秒，最后不顺手问片库（st:sub 旧了也先不问）', { l, stage: row27(m).stage, sync: bare28(s0), st: kv28('st:sub') });
  await tick();
  ok(bare28(s0).length === 1 && kv28('st:sub').at > old && lastTick().ms < 22000, '下一轮时间够：最后顺手问一次', { sync: bare28(s0), st: kv28('st:sub') });
  wipe28();
}

/* ── 复查 4a：顺手问要给这一轮留 4 个子请求（剩的不到 5 个就不问）：这一轮用到 38–41 个（还没撞上 42）时不问 ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const old = Date.now() - 7 * 3600e3;
  stSet28('ram2', old);
  /* 清洗一部电影 = 5 个子请求 + 列子文件夹（第二层最多 12 个、第三层最多 12 个）：29 + 11 = 40 */
  const deep = (tag, k, m) => {
    const root = 'stbud' + tag, F = (id, name, parent, kind = 'drive#folder', size = '0') =>
      W.files.set(id, { id, name, kind, parent_id: parent, size, phase: 'PHASE_TYPE_COMPLETE', trashed: false });
    F(root, 'StBud.' + tag + '.2020.1080p', 'AUTO');
    F(root + 'v', 'StBud.' + tag + '.2020.1080p.mkv', root, 'drive#file', '5000000000');
    for (let i = 0; i < k; i++) F(root + 'a' + i, 'd' + i, root);
    for (let j = 0; j < m; j++) F(root + 'b' + j, 'e' + j, root + 'a' + (j % k));
    return root;
  };
  [['A', 12, 12], ['B', 6, 0]].forEach(([tag, k, m2], i) => env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
    VALUES ('movie', ?, 0, 'bud', '["u_alice00001"]', 'clean', '', ?, 1, 1, 1, 0)`).run(9866 + i, JSON.stringify({ file: deep(tag, k, m2), cur: { tid: 1, t: 'x' }, tried: [] })));
  const s0 = W.sync.length;
  stW = 0;
  await tick();
  const l = lastTick();
  ok(l.done === 2 && l.fetches >= 38 && l.fetches <= 41 && !l.over && bare28(s0).length === 0 && stW === 0 && kv28('st:sub').at === old,
     '复查：这一轮用了 38–41 个子请求（还没用完）：最后不顺手问片库，留给正事', { l, sync: bare28(s0), st: kv28('st:sub') });
  wipe28();
  await tick();
  ok(bare28(s0).length === 1 && kv28('st:sub').at > old, '下一轮子请求够：最后顺手问一次', { sync: bare28(s0), st: kv28('st:sub'), l: lastTick() });
}

/* ── 复查 4b：一次调用最多顺手问一次。片库回 403、st:try 又写失败（D1 出错）：这一轮两季剧集推之前、一轮最后，一共只问一次 ── */
{
  reset26(); W.caps = ['sub', 'batch']; flow28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: 'ram2' };
  stDel28();
  show28(9864, 74); show28(9865, 75);
  const x = insTv28('queued', { dup: 0 }, 9864), y = insTv28('queued', { dup: 0 }, 9865);
  const h = stHook28(403, { error: 'bad key' });
  stTryFail = true; stTryW = 0;
  const p0 = W.push.length;
  await tick();
  stTryFail = false; W.hook = null;
  const px = W.push.slice(p0);
  ok(px.length === 2 && px.every(p => p.parent === 'AUTO') && h.asks === 1 && stTryW === 1 && !kv28('st:try') && !kv28('st:sub') &&
     row27(x).stage === 'download' && row27(y).stage === 'download',
     '复查：片库回 403（st:try 也没写成），两季剧集推之前、一轮最后一共只顺手问一次；不知道 → 都推进 /auto', { asks: h.asks, px, stTryW, tr: kv28('st:try') });
  wipe28();
}

/* ── 复查 5：片库说 '' 记下为什么（old 老版本 / off 关了 AUTO_FOLDER / flat 没开剧集区），面板照实写，不再一律写「老版本」 ── */
{
  reset26(); W.caps = ['sub', 'batch'];
  stDel28();
  W.lib = { mode: 'on', seen: new Set(), where: {}, found: {}, tvSub: '' };          // v25.4 起、AUTO_TV_SUB=off：明说 ''
  stW = 0;
  const [, l1] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  const [, s1] = await call('GET', '/admin/api/state', { admin: true });
  ok(l1.stream.tvSub === '' && l1.stream.tvWhy === 'flat' && kv28('st:sub').why === 'flat' && s1.caps.stream === '' && s1.caps.stWhy === 'flat' && s1.caps.sub === '',
     '复查：片库明说 \'\'（没开剧集区）：记 why: flat，面板拿得到', { stream: l1.stream, st: kv28('st:sub'), caps: s1.caps });
  W.lib.mode = 'off';
  const [, l2] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(l2.stream.off && l2.stream.tvWhy === 'off' && kv28('st:sub').why === 'off', '复查：片库关了 AUTO_FOLDER：记 why: off', { stream: l2.stream, st: kv28('st:sub') });
  W.lib.mode = 'on'; delete W.lib.tvSub;
  const [, l3] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(l3.stream.tvWhy === 'old' && kv28('st:sub').why === 'old', '复查：回包没有 tvSub：老版本（why: old）', { stream: l3.stream, st: kv28('st:sub') });
  W.lib.mode = 404;
  const [, l4] = await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(l4.stream.tvWhy === 'old' && kv28('st:sub').why === 'old' && stW === 3, '很老的（404）也是老版本；why 变了才写（flat → off → old 三次，404 和上一次一样不写）', { stream: l4.stream, stW });
  W.lib.mode = 'on'; W.lib.tvSub = 'ram2';
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  ok(kv28('st:sub').sub === 'ram2' && kv28('st:sub').why === undefined, '片库认 ram2：不带 why', kv28('st:sub'));
  /* 面板上的 stLine 照实写 */
  const html = (await call('GET', '/'))[1];
  const i = html.indexOf('function stLine('), j = html.indexOf('\nfunction ', i + 1);
  const stLine = new Function('esc', html.slice(i, j) + '\nreturn stLine;')(v => String(v));
  const lOld = stLine('ram2', '', 'old'), lOff = stLine('ram2', '', 'off'), lFlat = stLine('ram2', '', 'flat');
  ok(lOld.includes('片库是老版本') && !lOff.includes('老版本') && lOff.includes('AUTO_FOLDER') && !lFlat.includes('老版本') && lFlat.includes('没开剧集区') &&
     [lOld, lOff, lFlat].every(t => t.includes('剧集先放 /auto')) && stLine('ram2', 'ram2', '').includes('片库认得 /auto/ram2') && !stLine('ram2', '', '').includes('老版本'),
     '复查：面板按 why 写（老版本 / 没开 /auto / 没开剧集区），不再一律写「老版本」', { lOld, lOff, lFlat });
  stDel28();
}
env.DB.prepare = prepSt;

/* ── 2.8 /app/catalog 带 year、没明说 min：min = 0（一年的清单要全部，不是评分 6 分以上的那一小撮）；明说了照旧，不带 year 照旧 6 ── */
{
  await call('GET', '/app/catalog?src=movie&year=2024&own=hide');
  ok(W.lastCatalogQ && W.lastCatalogQ.get('year') === '2024' && W.lastCatalogQ.get('min') === '0', '目录按年份列、没给 min：min = 0（2.7 是 6，整年只剩高分的）', String(W.lastCatalogQ));
  await call('GET', '/app/catalog?src=movie&year=2024&min=6');
  ok(W.lastCatalogQ.get('min') === '6', '按年份列、明说了 min = 6：照旧', String(W.lastCatalogQ));
  await call('GET', '/app/catalog?src=movie');
  ok(W.lastCatalogQ.get('min') === '6' && !W.lastCatalogQ.has('year'), '不带 year、不搜：照旧 min = 6', String(W.lastCatalogQ));
  await call('GET', '/app/catalog?src=movie&year=abc');
  ok(W.lastCatalogQ.get('min') === '6' && !W.lastCatalogQ.has('year'), '不像年份的 year 不算：min 照旧 6', String(W.lastCatalogQ));
}

/* ── 2.8 GET /app/years：App「全部影片」一次拿齐每一年、电影 / 剧集各一份目录第一页 ── */
{
  env.DB.db.exec('DELETE FROM tj_req');
  /* 拨到一个整点刚过（缓存 key 带「这一个小时」，下面拨的几十秒、几分钟不跨小时） */
  advance(3600e3 - (Date.now() % 3600e3) + 1000);
  const Y = new Date(Date.now()).getUTCFullYear();
  /* Cache API（caches.default）：按 cache-control 的 max-age 过期，时钟用假的 */
  const CACHE = new Map(), cops = { match: 0, put: 0 };
  globalThis.caches = { default: {
    async match(k){ cops.match++; const e = CACHE.get(String(k)); return e && e.exp > Date.now() ? new Response(e.body, { headers: e.headers }) : undefined; },
    async put(k, res){ cops.put++; const ma = /max-age=(\d+)/.exec(res.headers.get('cache-control') || ''); const body = await res.text();
                       CACHE.set(String(k), { body, headers: Object.fromEntries(res.headers), exp: Date.now() + (ma ? +ma[1] : 0) * 1000 }); },
  } };
  /* 影片库的目录：每一年每个源一份；电影今年 45 部（两页），别的年份 30 部；剧集每年 3 部。fail = 这几格回 500 */
  const idOf = (s, y, i) => (s === 'tv' ? 60000 : 40000) + (y % 100) * 100 + i;
  const count = (s, y) => s === 'tv' ? 3 : y === Y ? 45 : 30;
  const yq = [], fail = new Set();
  let inflight = 0, peak = 0;
  W.hook = async (u) => {
    if (u.host !== 'lb.cuven.us' || u.pathname !== '/api/catalog' || !u.searchParams.has('year')) return;
    const s = u.searchParams.get('src'), y = +u.searchParams.get('year');
    yq.push(Object.fromEntries(u.searchParams)); W.lbCalls++;
    inflight++; peak = Math.max(peak, inflight);
    await new Promise(r => setTimeout(r, 3));
    inflight--;
    if (fail.has(s + y) || fail.has('*')) return J({ error: 'Internal error' }, 500);
    const n = count(s, y), all = Array.from({ length: n }, (_, i) => ({ id: idOf(s, y, i), title: s + y + '#' + i, year: String(y), poster: '/p' + i + '.jpg',
      vote: 6.1, votes: 9, res: '1080p', hb: 1, rb: 5, own: 0, sid: 'secret' + i, rels: 2, size: '9 GB' }));
    return J({ total: n, hidden: 0, page: 1, pages: Math.ceil(n / 42), items: all.slice(0, 42), src: s });
  };
  /* 请求进度：最早那一年的最后一部电影、去年的最后一部电影、今年的一部剧集。
     2.8 复查：以前只放了最早那一年的（按年份从小到大拼，它排在第 24 个，cap 退回 90 也测不出来）；现在两头各放一部，
     不管按哪个顺序拼，总有一部排在第 90 个以后 */
  const mreq = ins27('copy', { item: 'x.mkv', kind: 'file' }, { tmdb: idOf('movie', Y - 6, 23) });
  const mreq2 = ins27('copy', { item: 'y.mkv', kind: 'file' }, { tmdb: idOf('movie', Y - 1, 23) });
  const treq = insTv28('download', {}, idOf('tv', Y, 1), 1);
  /* 数一下查请求进度的 D1 语句：一个源一次；记下绑进去的参数（json_each 那一个是全部编号） */
  const prep = env.DB.prepare.bind(env.DB);
  let latestQ = 0;
  const binds = [];
  env.DB.prepare = (sql) => {
    const st = prep(sql);
    if (/FROM tj_req WHERE src = \? AND tmdb IN/.test(sql)){
      latestQ++;
      const b = st.bind;
      st.bind = (...a) => { binds.push({ each: /json_each/.test(sql), src: a[0], ids: /json_each/.test(sql) ? JSON.parse(a[1]) : a.slice(1) }); return b.apply(st, a); };
    }
    return st;
  };
  const pend = [];
  const ctx = { waitUntil(p){ pend.push(p); } };
  const years = async (qs = '', tag) => {
    const r = await worker.fetch(new Request('https://tj.cuven.us/app/years' + qs, { headers: tag ? { 'if-none-match': tag } : {} }), env, ctx);
    await Promise.all(pend.splice(0));
    const txt = await r.text();
    return { s: r.status, tag: r.headers.get('etag'), cc: r.headers.get('cache-control'), txt, j: txt ? JSON.parse(txt) : null };
  };

  fail.add('movie' + (Y - 4));
  const lb0 = W.lbCalls;
  let r = await years();
  const ys = Object.keys(r.j.years).map(Number).sort();
  ok(r.s === 200 && ys.length === 7 && ys[0] === Y - 6 && ys[6] === Y && r.j.from === Y - 6 && r.j.to === Y && r.j.per === 24 && r.j.src === 'all' && r.j.at > 0,
     '默认：到今年为止的 7 年，每格 24 部，电影 / 剧集都要', { s: r.s, ys, from: r.j && r.j.from, to: r.j && r.j.to, per: r.j && r.j.per });
  ok(yq.length === 14 && W.lbCalls - lb0 === 14 && new Set(yq.map(q => q.src + q.year)).size === 14 &&
     yq.every(q => q.own === 'hide' && q.min === '0' && q.sort === 'new' && q.page === '1'),
     '一次回齐：每一年每个源问一次影片库的目录第一页，own = hide、min = 0、sort = new', yq.slice(0, 3));
  ok(peak > 1 && peak <= 6, '影片库的目录页并行去问（同时最多 6 个）', { peak });
  const m0 = r.j.years[Y].movie, t0 = r.j.years[Y].tv;
  ok(m0.items.length === 24 && m0.page === 1 && m0.pages === 2 && m0.total === 45 && m0.next === 1 && t0.items.length === 3 && t0.pages === 1 && t0.next === 0,
     '每一格 { items, page, pages, total }：最多 per 部；next = 接着用 /app/catalog 翻哪一页（第一页没给全是 1，没有了是 0）', { m: { ...m0, items: m0.items.length }, t: { ...t0, items: t0.items.length } });
  const it0 = m0.items[0];
  ok(it0.id === idOf('movie', Y, 0) && it0.src === 'movie' && it0.title && it0.year === String(Y) && it0.vote === 6.1 && it0.res === '1080p' && it0.rb === 5 &&
     !('sid' in it0) && !('rels' in it0) && !('size' in it0), '条目和 /app/catalog 一样精简（不外露帖子编号）', it0);
  ok(JSON.stringify(r.j.years[Y - 4].movie) === '{"error":1}' && r.j.years[Y - 4].tv.items.length === 3,
     '影片库那一格没问到：那一格是 { error: 1 }，别的照回（整个回包不失败）', r.j.years[Y - 4]);
  const late = r.j.years[Y - 6].movie.items.find(x => x.id === idOf('movie', Y - 6, 23));
  const late2 = r.j.years[Y - 1].movie.items.find(x => x.id === idOf('movie', Y - 1, 23));
  const tvIt = r.j.years[Y].tv.items.find(x => x.id === idOf('tv', Y, 1));
  ok(late && late.req && late.req.id === mreq && late.req.state === 'active' && late.req.step === 4 && late2 && late2.req && late2.req.id === mreq2 &&
     tvIt && tvIt.req && tvIt.req.id === treq && r.j.years[Y].movie.items.every(x => !x.req),
     '带上请求进度（电影这边一百多部，最早那一年、去年的最后一部都查到：总有一部排在第 90 个以后）', { late: late && late.req, late2: late2 && late2.req, tv: tvIt && tvIt.req });
  ok(latestQ === 2, '请求进度一个源只查一次 D1（不是一年一次）', { latestQ });
  const mb = binds.find(x => x.src === 'movie'), tb = binds.find(x => x.src === 'tv');
  ok(mb && mb.each && mb.ids.length === 6 * 24 && mb.ids[0] === idOf('movie', Y, 0) && mb.ids[mb.ids.length - 1] === idOf('movie', Y - 6, 23) &&
     tb && !tb.each && tb.ids.length === 7 * 3,
     '2.8 复查：电影的 144 个编号全部绑进 json_each（一个都没被 cap 砍掉），新的年份在前（万一被砍，砍的是最早的几年）；剧集 21 个照旧 IN (?…)',
     { movie: mb && { each: mb.each, n: mb.ids.length, first: mb.ids[0], last: mb.ids[mb.ids.length - 1] }, tv: tb && { each: tb.each, n: tb.ids.length } });
  /* 2.8 复查：put 两次 —— 拼好的回包一份，影片库的目录页（一格一份，什么参数都共用）另一份（以前只有回包那一份） */
  const keys0 = [...CACHE.keys()];
  ok(/^W\/"[0-9a-f]{20}"$/.test(r.tag || '') && cops.put === 2 && keys0.some(k => /\/app\/years\?/.test(k)) && keys0.some(k => /\/app\/years\/cells\?/.test(k)),
     '带弱 ETag；拼好的回包放进 Cache API（影片库的目录页另外放一份）', { tag: r.tag, cops, keys0 });

  /* 缓存：有一格没问到的只放 30 秒 */
  const lb1 = W.lbCalls;
  let r2 = await years();
  ok(r2.s === 200 && r2.txt === r.txt && W.lbCalls === lb1 && latestQ === 2, '30 秒内再要：直接用缓存，不问影片库、不查 D1', { lb: W.lbCalls - lb1, latestQ });
  r2 = await years('', r.tag);
  ok(r2.s === 304 && r2.txt === '' && r2.tag === r.tag && W.lbCalls === lb1, '带 If-None-Match、没变：304 不带正文', { s: r2.s });
  ok(r2.s === 304 && (await years('?src=all&from=' + (Y - 6) + '&to=' + Y + '&per=24', r.tag)).s === 304 && W.lbCalls === lb1,
     '把默认值写出来也是同一份缓存');
  fail.clear();
  advance(31000);
  r2 = await years('', r.tag);
  /* 2.8 复查：以前整个回包过期、14 格全部重问；现在只重问没问到的那一格（别的 13 格目录页还新鲜） */
  ok(r2.s === 200 && W.lbCalls === lb1 + 1 && yq[yq.length - 1].src === 'movie' && +yq[yq.length - 1].year === Y - 4 &&
     r2.j.years[Y - 4].movie.items.length === 24 && r2.tag !== r.tag,
     '有格子没问到的 30 秒后过期：只重问那一格（别的目录页还新鲜），补上了（内容变了，ETag 也变）', { s: r2.s, lb: W.lbCalls - lb1 });
  const full = r2;
  advance(200e3);
  const lb2 = W.lbCalls;
  r2 = await years();
  ok(r2.s === 200 && r2.txt === full.txt && W.lbCalls === lb2, '全都问到的放 5 分钟：200 秒后还是缓存', { lb: W.lbCalls - lb2 });
  advance(101e3);
  r2 = await years('', full.tag);
  ok(r2.s === 304 && W.lbCalls === lb2 + 14, '5 分钟过期重拼：内容没变，ETag 不算 at，照样 304', { s: r2.s, lb: W.lbCalls - lb2 });
  advance(3600e3);
  const lb3 = W.lbCalls;
  r2 = await years('', full.tag);
  ok(r2.s === 304 && W.lbCalls === lb3 + 14, '换了一个小时：缓存 key 变了，重新拼', { s: r2.s, lb: W.lbCalls - lb3 });

  /* 参数：最多 8 年（只要最近的 8 年）、per 最多 40、只要一个源 */
  yq.length = 0;
  r = await years('?src=movie&from=2010&to=' + Y + '&per=99');
  const ys2 = Object.keys(r.j.years).map(Number).sort();
  /* 2.8 复查：电影 Y-6…Y 的目录页刚问过（上面换小时那一次），只问多出来的 Y-7 那一格（以前 8 格全问）；
     目录页一格存前 40 部，per 24 那一次问来的照样给得出 40 部 */
  ok(r.s === 200 && ys2.length === 8 && ys2[0] === Y - 7 && r.j.per === 40 && yq.length === 1 && yq[0].src === 'movie' && +yq[0].year === Y - 7 &&
     Object.values(r.j.years).every(c => c.movie && !c.tv) && r.j.years[Y].movie.items.length === 40 && r.j.years[Y - 1].movie.items.length === 30,
     '超过 8 年只要最近的 8 年；per 最多 40；src = movie 只给电影（问过的目录页不再问，只问多出来的那一年）', { ys2, per: r.j.per, calls: yq.length });
  yq.length = 0;
  r = await years('?to=' + (Y - 1) + '&from=' + (Y - 2) + '&per=5&src=tv');
  /* 2.8 复查：这两格剧集的目录页刚问过，不再问（以前换了 from / to / per 就是 2 个新的子请求） */
  ok(Object.keys(r.j.years).length === 2 && r.j.years[Y - 1].tv.items.length === 3 && yq.length === 0, 'from / to / per 照给的（目录页用缓存里的）', { keys: Object.keys(r.j.years), calls: yq.length });
  r = await years('?from=' + Y + '&to=' + (Y - 2) + '&per=2&src=movie');
  ok(r.j.from === Y - 2 && r.j.to === Y && r.j.years[Y].movie.items.length === 2 && r.j.years[Y].movie.next === 1, 'from 比 to 大就对调；per = 2', { from: r.j.from, to: r.j.to });
  /* 2.8 复查：目录页都在缓存里了，先清空（冷的），才测得到一次调用要问齐 16 格 */
  CACHE.clear();
  yq.length = 0;
  r = await years('?src=all&from=' + (Y - 7) + '&to=' + Y + '&per=1');
  ok(r.s === 200 && yq.length === 16 && Object.values(r.j.years).every(c => c.movie.items && c.tv.items),
     '8 年 × 2 个源 = 16 个子请求：都在一次调用的预算里，一格都不缺', { calls: yq.length });

  /* 影片库全都连不上：503（回包不进缓存）；workers.dev 上没有 Cache API：照常现拼。
     2.8 复查：先清空缓存（不然目录页还新鲜，根本不去问）；没问到的格子记 30 秒 —— 这 30 秒里再要照样 503，不再去问影片库
     （以前回包不进缓存，影片库挂着的时候每个人每次都是 14 个子请求） */
  CACHE.clear();
  fail.add('*');
  const lb5 = W.lbCalls;
  r = await years('?per=3');
  ok(r.s === 503 && W.lbCalls === lb5 + 14 && ![...CACHE.keys()].some(k => /\/app\/years\?/.test(k)), '影片库一格都没问到：503，回包不进缓存', { s: r.s, lb: W.lbCalls - lb5 });
  r = await years('?per=5');
  ok(r.s === 503 && W.lbCalls === lb5 + 14, '2.8 复查：没问到的格子 30 秒里不再去问（换了 per 也一样），照样 503', { s: r.s, lb: W.lbCalls - lb5 });
  fail.clear();
  advance(31000);
  r = await years('?per=3');
  ok(r.s === 200 && W.lbCalls === lb5 + 28, '30 秒以后重问，问到了', { s: r.s, lb: W.lbCalls - lb5 });
  delete globalThis.caches;
  const lb4 = W.lbCalls;
  r = await years('?per=3');
  const again = await years('?per=3');
  ok(r.s === 200 && again.s === 200 && W.lbCalls === lb4 + 28 && again.tag === r.tag, '没有 Cache API（workers.dev）：每次现拼，ETag 照样稳定', { lb: W.lbCalls - lb4 });
  ok((await years('?per=3', r.tag)).s === 304, '没有缓存也照样 304');
  ok(r.cc === 'private, max-age=60', 'App 那边最多缓存 1 分钟', r.cc);

  env.DB.prepare = prep;
  W.hook = null;
  env.DB.db.exec('DELETE FROM tj_req');
}

/* ── 2.8 复查：/app/years 照旧不要用户名头（App 问它的时候不带），但换 per / from / to / src 不再每次都去问影片库：
      影片库的目录页一格（源 + 年份）一份，放在 Cache API 的同一条里，什么参数都共用；年份只认今年前后那一段（今年往前 8 年到明年） ── */
{
  env.DB.db.exec('DELETE FROM tj_req');
  advance(3600e3 - (Date.now() % 3600e3) + 1000);
  const Y = new Date(Date.now()).getUTCFullYear();
  const CACHE = new Map();
  globalThis.caches = { default: {
    async match(k){ const e = CACHE.get(String(k)); return e && e.exp > Date.now() ? new Response(e.body, { headers: e.headers }) : undefined; },
    async put(k, res){ const ma = /max-age=(\d+)/.exec(res.headers.get('cache-control') || ''); const body = await res.text();
                       CACHE.set(String(k), { body, headers: Object.fromEntries(res.headers), exp: Date.now() + (ma ? +ma[1] : 0) * 1000 }); },
  } };
  const yq = [];
  W.hook = async (u) => {
    if (u.host !== 'lb.cuven.us' || u.pathname !== '/api/catalog' || !u.searchParams.has('year')) return;
    const s = u.searchParams.get('src'), y = +u.searchParams.get('year');
    yq.push(s + y);
    const all = Array.from({ length: 42 }, (_, i) => ({ id: (s === 'tv' ? 70000 : 50000) + (y % 100) * 100 + i, title: s + y + '#' + i, year: String(y), vote: 7 }));
    return J({ total: 60, hidden: 0, page: 1, pages: 2, items: all, src: s });
  };
  const pend = [];
  const years = async (qs = '') => {
    const r = await worker.fetch(new Request('https://tj.cuven.us/app/years' + qs), env, { waitUntil(p){ pend.push(p); } });
    await Promise.all(pend.splice(0));
    return { s: r.status, j: await r.json() };
  };
  let r = await years();
  ok(r.s === 200 && yq.length === 14, '不带用户名头照样能问（App 问 /app/years 不带 x-cuven-user，要了口令老 App 就退回一年一年问）', { s: r.s, n: yq.length });
  const n0 = yq.length;
  let bad = 0;
  for (let per = 1; per <= 40; per++){
    const x = await years('?per=' + per), cell = x.j.years[Y] && x.j.years[Y].movie;
    if (x.s !== 200 || !cell || cell.items.length !== per || cell.next !== 1 || x.j.per !== per) bad++;
  }
  for (const src of ['movie', 'tv', 'all']) for (let from = Y - 6; from <= Y; from++){
    const x = await years('?src=' + src + '&from=' + from + '&to=' + Y + '&per=' + (3 + from % 9));
    if (x.s !== 200 || Object.keys(x.j.years).length !== Y - from + 1) bad++;
  }
  ok(yq.length === n0 && bad === 0,
     '换 per（1–40）、换源、换窗口（都在问过的年份里）：一次都不再问影片库（以前每换一种就是一次缓存落空、14–16 个子请求）；per / from / to / src 照给的',
     { calls: yq.length - n0, bad });
  /* 年份只认今年往前 8 年到明年：再早 / 再晚的夹到这一段里 */
  r = await years('?from=1990&to=1999&src=movie');
  ok(r.s === 200 && r.j.from === Y - 8 && r.j.to === Y - 8 && Object.keys(r.j.years).join() === String(Y - 8), '1990–1999：夹到这一段的最早一年（今年往前 8 年）', { from: r.j.from, to: r.j.to });
  r = await years('?from=2090&to=2099&src=tv');
  ok(r.s === 200 && r.j.from === Y + 1 && r.j.to === Y + 1, '2090–2099：夹到明年', { from: r.j.from, to: r.j.to });
  /* 把这一段所有的窗口、源、per 都扫一遍：影片库最多被问 10 年 × 2 个源 = 20 次（5 分钟里） */
  for (let to = Y - 8; to <= Y + 1; to++) for (let from = to - 7; from <= to; from++) for (const src of ['all', 'movie', 'tv'])
    await years('?src=' + src + '&from=' + from + '&to=' + to + '&per=' + (1 + (to + from) % 40));
  const cells = new Set(yq);
  ok(yq.length === 20 && cells.size === 20 && [...cells].every(k => +k.slice(-4) >= Y - 8 && +k.slice(-4) <= Y + 1),
     '把今年前后那一段的窗口 × 源 × per 全扫一遍：影片库一共只被问了 20 次（每一格一次），不是每种参数 14–16 次', { calls: yq.length, cells: cells.size });
  /* 5 分钟以后目录页过期：照常重新问（只问要的那几格） */
  advance(301e3);
  const n1 = yq.length;
  r = await years();
  ok(r.s === 200 && yq.length === n1 + 14, '5 分钟以后过期：默认的 7 年 × 2 个源重新问 14 次', { calls: yq.length - n1 });
  W.hook = null;
  delete globalThis.caches;
}

/* ── 2.8.1 按年份列带 ystrict=1：影片库按「任何一个发行帖的年份」筛（实测 year=2020 新的在前第一页 24 部电影里只有 7 部是 2020 年上映的、
      total 虚高），/app/years 的每一格、/app/catalog 带 year 的都要影片库只给这一年上映的；不带 year、不带 year 的搜索、不像年份的照旧不带
      （2.8.1 复查：搜索带了像年份的 year 也带）。
      老版本影片库不认 ystrict（照旧回宽的）：这边原样转，App 照旧在本机按年份筛。
      /app/years 两条缓存 key（目录页一格一份、拼好的回包）带版本号：部署前（tj 2.8）缓存的宽格子、拼好的回包部署后不再用。
      2.8.1 复查：格子不记影片库筛没筛严 —— 先部署影片库 v7.3、再部署 tj 2.8.1 才一次宽的都不给；反过来的话影片库升级以后
      缓存下的宽格子还要用到过期（最多 5 分钟），最后一段钉住这个窗口（README 写清楚了部署顺序） ── */
{
  env.DB.db.exec('DELETE FROM tj_req');
  advance(3600e3 - (Date.now() % 3600e3) + 1000);
  const Y = new Date(Date.now()).getUTCFullYear(), hr = Math.floor(Date.now() / 3600e3);
  const CACHE = new Map();
  globalThis.caches = { default: {
    async match(k){ const e = CACHE.get(String(k)); return e && e.exp > Date.now() ? new Response(e.body, { headers: e.headers }) : undefined; },
    async put(k, res){ const ma = /max-age=(\d+)/.exec(res.headers.get('cache-control') || ''); const body = await res.text();
                       CACHE.set(String(k), { body, headers: Object.fromEntries(res.headers), exp: Date.now() + (ma ? +ma[1] : 0) * 1000 }); },
  } };
  /* 影片库：每一年每个源 30 部，一半是这一年上映的，一半是前一年上映的（这一年又有人发了新的版本，r.ys 里有这一年）。
     strict = 认 ystrict 的影片库（带了就只给这一年上映的那一半，total 也只算它们）；false = 老版本（不认，照旧回宽的） */
  let strict = true;
  const yq = [];
  W.hook = async (u) => {
    if (u.host !== 'lb.cuven.us' || u.pathname !== '/api/catalog' || !u.searchParams.has('year')) return;
    const s = u.searchParams.get('src'), y = +u.searchParams.get('year');
    yq.push(Object.fromEntries(u.searchParams));
    W.lastCatalogQ = u.searchParams;
    const loose = Array.from({ length: 30 }, (_, i) => ({ id: (s === 'tv' ? 90000 : 80000) + (y % 100) * 100 + i, title: s + y + '#' + i,
      year: String(i % 2 ? y - 1 : y), vote: 7 }));
    const items = strict && u.searchParams.get('ystrict') === '1' ? loose.filter(x => +x.year === y) : loose;
    return J({ total: items.length, hidden: 0, page: 1, pages: 1, items, src: s });
  };
  const pend = [];
  const years = async (qs = '') => {
    const r = await worker.fetch(new Request('https://tj.cuven.us/app/years' + qs), env, { waitUntil(p){ pend.push(p); } });
    await Promise.all(pend.splice(0));
    return { s: r.status, j: await r.json() };
  };
  const [, vj] = await call('GET', '/version');
  /* 2.9 改了：VER 是 tj 2.9；3.0 又改成 tj 3.0（下面几条都按 vj.ver 比，部署前的 tj 2.8 缓存照旧不用） */
  ok(vj && vj.ver === 'tj 3.5.18', 'VER 是 tj 3.5.18', vj);

  /* 部署之前（tj 2.8）这一个小时里缓存下的：目录页一格一份（宽的、还新鲜）、默认参数拼好的回包。key 和 2.8 算出来的一模一样。
     影片库已经是认 ystrict 的（strict = true）= README 写的顺序：先影片库 v7.3、再 tj 2.8.1 */
  const oldV = encodeURIComponent('tj 2.8'), base = 'https://tj.cuven.us';
  const stale = {};
  for (const s of ['movie', 'tv']) for (let yr = Y; yr >= Y - 6; yr--)
    stale[s + ':' + yr] = { at: Date.now(), items: [{ id: 1, src: s, title: 'stale', year: String(yr - 3), poster: '', vote: 0, res: '', hb: 0, rb: 0, own: 0 }],
                            n: 1, pages: 9, total: 999 };
  const seed = (k, body) => CACHE.set(k, { body, headers: { 'content-type': 'application/json; charset=utf-8', etag: 'W/"stale"' }, exp: Date.now() + 300e3 });
  seed(base + '/app/years/cells?h=' + hr + '&v=' + oldV, JSON.stringify({ cells: stale }));
  seed(base + '/app/years?src=all&from=' + (Y - 6) + '&to=' + Y + '&per=24&h=' + hr + '&v=' + oldV, JSON.stringify({ years: {}, stale: 1 }));

  let r = await years();
  const cellsOf = (j) => Object.entries(j.years).flatMap(([yr, c]) => Object.entries(c).map(([s, v]) => ({ yr, s, v })));
  ok(r.s === 200 && !r.j.stale && yq.length === 14 && cellsOf(r.j).every(x => x.v.items && x.v.items.every(it => it.title !== 'stale') && x.v.total !== 999),
     '2.8.1：部署前（tj 2.8）缓存的宽格子、拼好的回包都不再用（缓存 key 带版本号，换了）：14 格全部重问影片库', { s: r.s, stale: r.j.stale, calls: yq.length });
  ok(yq.length === 14 && yq.every(q => q.ystrict === '1' && q.own === 'hide' && q.min === '0' && q.sort === 'new' && q.page === '1' && /^\d{4}$/.test(q.year)),
     '2.8.1：/app/years 问影片库的每一格都带 ystrict=1（own / min / sort / page / year 照旧）', yq.slice(0, 2));
  ok(cellsOf(r.j).length === 14 && cellsOf(r.j).every(x => x.v.items.length === 15 && x.v.total === 15 && x.v.items.every(it => it.year === x.yr)),
     '认 ystrict 的影片库：每一格只有这一年上映的，total 也是这一年的（以前一半是前一年的、total 虚高）', cellsOf(r.j).slice(0, 1));
  const keys = [...CACHE.keys()].filter(k => !k.endsWith('&v=' + oldV));
  ok(keys.length === 2 && keys.some(k => /\/app\/years\/cells\?/.test(k)) && keys.some(k => /\/app\/years\?/.test(k)) &&
     keys.every(k => k.endsWith('&v=' + encodeURIComponent(vj.ver))),
     '2.8.1：两条缓存 key（目录页一格一份、拼好的回包）都带新的版本号，和 tj 2.8 的不是同一条', [...CACHE.keys()]);
  yq.length = 0;
  const again = await years();
  ok(again.s === 200 && yq.length === 0 && JSON.stringify(again.j.years) === JSON.stringify(r.j.years), '新的缓存照常用：再要不问影片库', { calls: yq.length });

  /* /app/catalog：带像年份的 year 才带 ystrict=1（翻页、明说 min 也带）；不带 year、不带 year 的搜索、不像年份的照旧不带 */
  yq.length = 0;
  let [s, c] = await call('GET', '/app/catalog?src=all&year=' + (Y - 6));
  ok(s === 200 && yq.length === 2 && yq.every(q => q.ystrict === '1' && q.year === String(Y - 6) && q.min === '0') &&
     c.items.length === 30 && c.total === 30 && c.items.every(x => x.year === String(Y - 6)),
     '2.8.1：/app/catalog 带 year 也带 ystrict=1（电影、剧集两个源都带），认它的影片库只给这一年上映的', { calls: yq, n: c.items && c.items.length, total: c.total });
  [s, c] = await call('GET', '/app/catalog?src=movie&year=' + Y + '&page=2&min=6');
  ok(s === 200 && W.lastCatalogQ.get('ystrict') === '1' && W.lastCatalogQ.get('page') === '2' && W.lastCatalogQ.get('min') === '6',
     '按年份翻页、明说 min：一样带 ystrict=1，page / min 照给的', String(W.lastCatalogQ));
  /* 2.8.1 复查：搜索带了像年份的 year 也带 ystrict=1（只在这一年上映的里搜；影片库 v7.3 带了 q 照样按年份筛）。
     以前 README 写「搜索照旧不带」，代码只看 year 像不像年份 —— 这里把这个行为钉住（App 现在不会把搜索词和 year 一起带） */
  yq.length = 0;
  [s, c] = await call('GET', '/app/catalog?src=all&q=' + encodeURIComponent('游戏') + '&year=' + (Y - 6));
  ok(s === 200 && yq.length === 2 && yq.every(q => q.ystrict === '1' && q.q === '游戏' && q.year === String(Y - 6) && q.min === '0') &&
     c.items.length === 30 && c.items.every(x => x.year === String(Y - 6)),
     '2.8.1 复查：搜索带了像年份的 year 也带 ystrict=1（q、year 照给，min 照旧 0），只在这一年上映的里搜', { calls: yq, n: c.items && c.items.length });
  for (const qs of ['src=movie', 'src=all&q=' + encodeURIComponent('游戏'), 'src=movie&year=abc', 'src=tv&year=1850', 'src=movie&sort=vote&min=7']){
    W.lastCatalogQ = null;
    [s] = await call('GET', '/app/catalog?' + qs);
    ok(s === 200 && W.lastCatalogQ && !W.lastCatalogQ.has('ystrict') && !W.lastCatalogQ.has('year'), '不按年份列（' + qs + '）：照旧不带 ystrict', W.lastCatalogQ && String(W.lastCatalogQ));
  }

  /* 老版本影片库（不认 ystrict，照旧按任何一个发行帖的年份回宽的）：这边原样转，不在这边筛（App 照旧在本机按年份筛），和 2.8 一样 */
  strict = false;
  CACHE.clear();
  yq.length = 0;
  r = await years('?src=movie&per=40');
  const c0 = r.j.years[Y] && r.j.years[Y].movie;
  ok(r.s === 200 && yq.length === 7 && yq.every(q => q.ystrict === '1') && c0 && c0.items.length === 30 && c0.total === 30 &&
     c0.items.filter(x => x.year === String(Y - 1)).length === 15,
     '老版本影片库不认 ystrict：/app/years 照旧原样转回来的（前一年的也在，total 照它给的），App 照旧在本机筛', { calls: yq.length, n: c0 && c0.items.length });
  [s, c] = await call('GET', '/app/catalog?src=movie&year=' + Y);
  ok(s === 200 && c.items.length === 30 && c.total === 30 && c.items.filter(x => x.year === String(Y - 1)).length === 15,
     '老版本影片库：/app/catalog 带 year 也照旧原样转', { n: c.items && c.items.length, total: c.total });

  /* 2.8.1 复查，部署顺序反过来：tj 2.8.1 先上、影片库还是 v7.2（上面那一次：宽的格子已经缓存在 tj 2.8.1 的 key 下），
     然后影片库升级到 v7.3（strict = true），不清缓存。这边版本号没变：宽格子、拼好的回包照旧用到过期为止（最多 5 分钟，一个区域一份）——
     README 因此写「先部署影片库 v7.3、再部署 tj 2.8.1」（以前写「哪个版本先部署都行」不对）；过期以后重问就是这一年上映的，窗口自己关上。
     /app/catalog 这边不缓存，影片库一升级就是严的 */
  strict = true;
  yq.length = 0;
  r = await years('?src=movie&per=40');
  const w0 = r.j.years[Y] && r.j.years[Y].movie;
  ok(r.s === 200 && yq.length === 0 && w0 && w0.items.length === 30 && w0.total === 30 && w0.items.filter(x => x.year === String(Y - 1)).length === 15,
     '反过来部署（tj 2.8.1 先、影片库 v7.3 后）：影片库升级以后，缓存下的宽格子、拼好的回包照旧用（不问影片库）', { calls: yq.length, n: w0 && w0.items.length });
  yq.length = 0;
  r = await years('?src=movie&per=10&from=' + (Y - 2) + '&to=' + Y);
  ok(r.s === 200 && yq.length === 0 && Object.values(r.j.years).every(c => c.movie && c.movie.total === 30 && c.movie.items.length === 10),
     '反过来部署：换个参数（拼好的回包落空）也一样，目录页的格子还是宽的那份', { calls: yq.length });
  [s, c] = await call('GET', '/app/catalog?src=movie&year=' + Y);
  ok(s === 200 && c.items.length === 15 && c.total === 15 && c.items.every(x => x.year === String(Y)),
     '反过来部署：/app/catalog 这边不缓存，影片库一升级就只给这一年上映的', { n: c.items && c.items.length, total: c.total });
  advance(300e3 + 1000);
  yq.length = 0;
  r = await years('?src=movie&per=40');
  ok(r.s === 200 && yq.length === 7 && yq.every(q => q.ystrict === '1') &&
     Object.entries(r.j.years).every(([yr, c]) => c.movie && c.movie.total === 15 && c.movie.items.length === 15 && c.movie.items.every(x => x.year === yr)),
     '反过来部署：5 分钟一过（格子、拼好的回包都过期）重问影片库，每一格只剩这一年上映的 —— 窗口自己关上', { calls: yq.length });

  W.hook = null;
  W.lastCatalogQ = null;
  delete globalThis.caches;
}

/* ══════════════════════════════════════════════════════════════════
   2.9：智能凑批（用户：「有的时候所有用户加起来的请求也没有凑满16个，所以需要智能调整来解决」）
   有效的凑批数 need = clamp(等着的 + 预计赶得上的 + 预计新来的, 1, batchMin)；硬上限（30 分钟 / 老版本 10 分钟）和 2.6 的退路照旧。
   这一段自己开关智能凑批（两遍都跑），最后放回这一遍的样子（SMART）
   ══════════════════════════════════════════════════════════════════ */
{
  const M = 60000;
  let seq = 0;
  const setCfg = (body) => call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchMax: 16, batchWait: 30, vpsSlots: 2, tagNames: true, ...body } });
  const reset29 = async (smart) => {
    reset26(); W.caps = ['sub', 'batch']; W.copyJobs = [];
    for (const k of [...W.tasks.keys()]) if (k.startsWith('Ts')) W.tasks.delete(k);
    await setCfg({ smart });
    await call('POST', '/admin/api/links', { admin: true, body: {} });       // 先记下传输 Worker 会批量（每一轮都一样，不算进下面数的语句）
  };
  /* 等着凑批的（加好了追踪码） */
  const ready29 = (n, bid, since) => {
    const out = [];
    for (let i = 0; i < n; i++){
      const tmdb = 29000 + (seq++), t = Date.now();
      out.push(Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
        VALUES ('movie', ?, 0, 's', '["u_alice00001"]', 'ready', '', ?, ?, ?, ?, ?, ?)`)
        .run(tmdb, JSON.stringify({ item: 'Ready' + tmdb + '.[auto-m' + tmdb + '-r0].mkv', kind: 'file', tag: '' }), t, t, since ?? t, t + 3600e3, bid).lastInsertRowid));
    }
    return out;
  };
  /* 前面还在云下载的：开始下载 ago 以前，PikPak 的进度 p（0 = 还没有进度：不知道多快）；下完了是一个带视频的文件夹，清洗得了。
     2.9 复查：pat = 最后一次进度往上走是多久以前（默认 1 分钟；p = 0 时给了 pat 就是「看过了、还是 0%」） */
  const down29 = (n, bid, ago, p, pat) => {
    const out = [];
    for (let i = 0; i < n; i++){
      const tmdb = 29000 + (seq++), t = Date.now(), name = 'Smart' + tmdb + '.2021.1080p.BluRay', task = 'Ts' + tmdb;
      const fid = pkFolderWith(name, [[name + '.mkv', 3e9]]);
      W.tasks.set(task, { id: task, phase: 'PHASE_TYPE_RUNNING', progress: Math.round(p * 100), file_id: fid, file_name: name });
      const d = { task, file: fid, fname: name, cur: { tid: 1, t: 'x' }, tried: [], ...(p > 0 || pat != null ? { pmax: p, pat: t - (pat ?? M) } : {}) };
      out.push({ task, id: Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
        VALUES ('movie', ?, 0, 'd', '["u_bob0000001"]', 'download', '', ?, ?, ?, ?, 0, ?)`).run(tmdb, JSON.stringify(d), t, t, t - ago, bid).lastInsertRowid) });
    }
    return out;
  };
  /* 2.9 复查：前面一部一直在改名（rclone 作业一直在跑，这一段里不会因为 30 分钟没进展被停掉）：每一轮都「2 分钟就好」，其实一直不好 */
  const ren29 = (bid) => {
    const tmdb = 29000 + (seq++), t = Date.now(), job = 59000 + seq;
    W.job[job] = { finished: false, success: false, bytes: 1, total: 10 };
    env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('tv', ?, 1, 'rn', '["u_bob0000001"]', 'rename', '', ?, ?, ?, ?, 0, ?)`)
      .run(tmdb, JSON.stringify({ fname: 'Ren' + tmdb, fkind: 'dir', org: 1, job, newname: 'Ren' + tmdb + '.S01', rb: 1, rbAt: t + 3600e3, cur: { tid: 1, t: 'x' }, tried: [] }), t, t, t, bid);
    return job;
  };
  /* 来速的历史：n 次提交（每次一部，老版本 App 的 bid = 0；或者同一个 bid），建于最近 span 之内，已经就绪了。
     2.9 复查：bid = 0 的一部一个人（zed0、zed1…），真是 n 个人各提交一次；给了 user 就都是这一个人一部一部提交的（来速里 10 分钟算一次） */
  const hist29 = (n, span, bid = 0, user) => {
    const t = Date.now();
    for (let i = 0; i < n; i++) env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('movie', ?, 0, 'h', ?, 'done', '', '{}', ?, ?, ?, 0, ?)`).run(29000 + (seq++), JSON.stringify([user || 'zed' + i]), t - span + Math.round(span * i / n), t, t, bid);
  };
  const launched = () => W.batchCalls.length;
  const runTicks = async (n) => { let at = 0, why = ''; for (let i = 1; i <= n && !at; i++){ await tick(); if (launched()){ at = i; why = (lastTick().batch || {}).why || ''; } } return { at, why }; };
  /* 2.9 复查：第几轮开的批、开的时候几点、几部、为什么；each(i) = 每一轮之前做点什么（让慢种往前走一点） */
  const runT = async (n, each) => {
    for (let i = 1; i <= n; i++){
      if (each) each(i);
      await tick();
      if (launched()) return { at: i, when: Date.now(), n: W.batchCalls[0].items.length, why: (lastTick().batch || {}).why || '' };
    }
    return { at: 0, n: 0, why: '' };
  };
  /* 慢种：每一轮之前往前走一点（0.5%），一直有进度，不算停住（2.9 复查：10 分钟没有进度算停住了） */
  const slow = (task) => () => { const x = W.tasks.get(task); if (x) x.progress += 0.5; };
  const gate = async () => (await flowGet('u_alice00001'))[2].gate;

  /* ① 所有人加起来只有 5 部、前面什么都没有、最近也没人提交：马上开（2.6 的「前面没有」，两种都一样；有效的凑批数是 5） */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(5, 0);
    const r = await runTicks(1);
    ok(r.at === 1 && W.batchCalls[0].items.length === 5 && /前面没有/.test(r.why), (smart ? '2.9' : '（关了智能凑批）') + '：所有人加起来只有 5 部、前面没有了：第一轮就开 5 部', r);
  }
  /* 一个人刚一次提交了 30 部（同一个 bid，都结束了）：来速算一次提交，不当成「以后每两小时还有 30 部」——照样马上开 */
  await reset29(true);
  hist29(30, 20 * M, 99);
  ready29(3, 7); down29(1, 7, 30 * M, 0.15);             // 同一次提交还有一部要 3 小时：2.6 的两条退路都不成立，看有效的凑批数
  let r = await runTicks(1);
  /* 2.9 复查：「约 3 小时」改成「约 2–3 小时」：速度现在量到最后一次有进度（1 分钟前）为止、再扣掉那以后的几分钟，算出来 2.7 小时
     （以前把没看的那 4 分钟也乘上 (1 − p) ÷ p，3.2 小时） */
  ok(r.at === 1 && W.batchCalls[0].items.length === 3 && /^智能凑批：所有人加起来这会儿只凑得到 3 部（其余 1 部约 [23](\.\d)? 小时后才清洗好）$/.test(r.why),
     '2.9：一次提交 30 部算一次提交（来速不虚高）；前面那一部要 3 小时：不等，马上开 3 部', r);

  /* ② 5 部等着 + 同一次提交还有 3 部在下载、按速度 4 分钟左右下完：等它们，凑成 8 部一起开；App 上是「已凑 5 / 8」 */
  for (const smart of [true, false]){
    await reset29(smart);
    const t0 = Date.now();
    ready29(5, 7); const dl = down29(3, 7, 4 * M, 0.5);
    await tick();
    const g = await gate();
    const fb = (await flowGet('u_bob0000001'))[2].gate;
    const w = (await mine()).filter(x => x.stage === 'ready');
    if (smart){
      ok(launched() === 0 && g.ready === 5 && g.need === 8 && g.full === 16 && /^所有人加起来能凑 8 部：等前面 3 部清洗好（约 \d+ 分钟）$/.test(g.why) &&
         g.launchBy > Date.now() && g.launchBy < t0 + 30 * M && g.launchBy % M === 0,
         '2.9 /app/flow：5 部等着、前面 3 部预计 10 分钟内清洗好 → need 8、full 16、why、launchBy（预计凑满的时刻，早于最晚开批）', g);
      ok(fb === null && w.length === 5 && w.every(x => x.wait && x.wait.ready === 5 && x.wait.need === 8), '3.1.3：别人（自己没有等着凑批的）不给凑批进度；我的请求里等着的 wait 照旧 5 / 8', { fb, w: w.map(x => x.wait) });
      const st = (await call('GET', '/admin/api/state', { admin: true }))[1];
      ok(st.gate.need === 8 && st.gate.full === 16 && st.gate.why === g.why && st.cfg.smart === true, '2.9 面板：凑批 5 / 8、满批 16、为什么、智能凑批开着', st.gate);
    } else {
      ok(launched() === 0 && g.need === 16 && g.full === undefined && g.why === undefined && g.launchBy === g.oldest + 30 * M,
         '（关了智能凑批）/app/flow 和 2.8 一样：need 16、最晚开批，没有 full / why', g);
    }
    for (const x of dl) finishTask(x.task);
    const r2 = await runTicks(4);
    ok(r2.at === 3 && W.batchCalls[0].items.length === 8 && /前面没有/.test(r2.why),
       (smart ? '2.9' : '（关了智能凑批）') + '：那 3 部下完、清洗好、加好追踪码（又过了 3 轮）：8 部一起开，没有先开 5 部的', { r2, n: W.batchCalls.map(b => b.items.length) });
  }

  /* ③ 5 部等着 + 同一次提交还有 3 部在下载、按速度要 3 小时：不等，马上开 5 部（关了智能凑批：干等到 30 分钟） */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(5, 7); down29(3, 7, 30 * M, 0.15);
    const r3 = await runTicks(10);
    /* 2.9 复查：「约 3 小时」→「约 2–3 小时」，原因同上（2.7 小时） */
    if (smart) ok(r3.at === 1 && W.batchCalls[0].items.length === 5 && /^智能凑批：所有人加起来这会儿只凑得到 5 部（其余 3 部约 [23](\.\d)? 小时后才清洗好）$/.test(r3.why),
                  '2.9：前面 3 部要 3 小时才下完：不等它们，第一轮就开 5 部', r3);
    else ok(r3.at === 10 && /最早的一部等了 3\d 分钟/.test(r3.why), '（关了智能凑批）前面 3 部要 3 小时：照 2.8 干等到 30 分钟', r3);
  }

  /* ④ 来得很密（最近 1 小时 64 个人各提交一次）：预计 30 分钟里还会来够，等着凑满 16 部；越往后新来的越赶不上，赶不上了就开（不等到 30 分钟）。
     同样的情形最近没人提交：第一轮就开。
     2.9 复查改了两处：64 次提交原来都是同一个人（zed）一部一部提交的，复查起这算一阵（10 分钟算一次，见下面复查 ⑧），
     改成 64 个人各提交一次（hist29 的 bid = 0 一部一个人），说的还是「来得很密」；
     launchBy 原来断言 = 最晚开批（要靠新来的才凑得满就一律写最晚开批），复查起是预计新来的赶不上了、就开的那一刻（复查 ⑤），
     改成断言它早于最晚开批、和真开的那一轮差不到一轮（3 分钟一轮 + 取整的 1 分钟） */
  await reset29(true);
  hist29(64, 60 * M);
  ready29(6, 7); down29(1, 7, 30 * M, 0.15);
  await tick();
  let g = await gate();
  ok(launched() === 0 && g.need === 16 && /^还差 10 部凑满 16 部：预计还有 \d+ 部新请求$/.test(g.why) && g.launchBy < g.oldest + 30 * M,
     '2.9：来得很密，预计最晚开批之前还会来 10 部以上：等着凑满 16 部（2.9 复查：launchBy 是预计新来的赶不上了的那一刻，早于最晚开批）', g);
  r = await runT(9, slow('Ts' + (29000 + seq - 1)));
  ok(r.at >= 3 && r.at <= 8 && r.n === 6 && /^智能凑批：/.test(r.why),
     '2.9：新来的（从提交到清洗好至少 10 分钟）赶不上最晚开批了 → 就开，不干等到 30 分钟', { at: r.at + 1, why: r.why });
  ok(Math.abs(r.when - g.launchBy) <= 4 * M, '2.9 复查：launchBy 和真开批的时刻差不到一轮（以前写的是最晚开批，晚 8 分钟）',
     { launchBy: new Date(g.launchBy).toISOString(), launched: new Date(r.when).toISOString() });
  await reset29(true);
  ready29(6, 7); down29(1, 7, 30 * M, 0.15);
  r = await runTicks(1);
  ok(r.at === 1 && W.batchCalls[0].items.length === 6, '2.9：同样的情形最近没人提交：第一轮就开 6 部', r);

  /* ⑤ 前面的刚开始下载、还没有进度（不知道多快）→ 照 2.8 当它赶得上，等。
     2.9 复查改了后半段（审查结论 ⑥）：以前断言它们一直 0% 也等满 30 分钟（第 10 轮）——那正是用户说的「等永远不会来的那几部」。
     现在开始下载 10 分钟还是 0% = 停住了（死种），不等：第 3 轮（开始下载 11 分钟）就开。
     硬上限换了一种「一直预计马上就好、其实一直不好」的来测（前面一季一直在改名、每一轮都「2 分钟就好」）：等满 30 分钟（老版本 App 10 分钟）照样开 */
  await reset29(true);
  ready29(3, 7); down29(2, 7, 2 * M, 0);
  await tick();
  g = await gate();
  ok(launched() === 0 && g.need === 5 && g.why === '所有人加起来能凑 5 部：等前面 2 部清洗好' && g.launchBy === g.oldest + 30 * M,
     '2.9：前面 2 部刚开始下载、还没有进度：照 2.8 等它们，need 5，launchBy = 最晚开批', g);
  r = await runTicks(9);
  ok(r.at === 2 && W.batchCalls[0].items.length === 3 && r.why === '智能凑批：所有人加起来这会儿只凑得到 3 部（其余 2 部一时半会儿清洗不好）',
     '2.9 复查：那 2 部开始下载 10 分钟还是 0%（死种）：不再等，第 3 轮就开', { at: r.at + 1, why: r.why });
  await reset29(true);
  ready29(3, 7); ren29(7);
  r = await runTicks(10);
  ok(r.at === 10 && W.batchCalls[0].items.length === 3 && /最早的一部等了 3\d 分钟/.test(r.why), '2.9 硬上限：前面那一部一直「马上就好」，等满 30 分钟照样开（第 10 轮）', r);
  await reset29(true);
  ready29(3, 0); ren29(0);
  r = await runTicks(4);
  ok(r.at === 4 && /最早的一部等了 1\d 分钟/.test(r.why), '2.9 硬上限：老版本 App 一部一部提交的等满 10 分钟照样开', r);

  /* ⑥ 只有 1 部、2 分钟里还有一部清洗好：先不开，等它一起（关了智能凑批：2.6 的「这一次提交的都清洗好了」先开 1 部）。
     到了最晚开批不等 */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(1, 21);
    const tmdb = 29000 + (seq++), fid = 'hz' + tmdb, name = 'Hyst' + tmdb + '.2019.1080p.mkv', t = Date.now();
    W.files.set(fid, { id: fid, name, kind: 'drive#file', parent_id: 'AUTO', size: '100', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
    env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('movie', ?, 0, 'h', '["u_bob0000001"]', 'ready', '', ?, ?, ?, ?, 0, 22)`).run(tmdb, JSON.stringify({ item: name, kind: 'file', file: fid }), t, t, t);
    const r6 = await runTicks(1);
    if (smart) ok(r6.at === 1 && W.batchCalls.length === 1 && W.batchCalls[0].items.length === 2 && /前面没有/.test(r6.why),
                  '2.9：只有 1 部、另一次提交的一部这一轮就加好追踪码：先不开，等它一起开 2 部（不开两个一部的批）', { r6, n: W.batchCalls.map(b => b.items.length) });
    else ok(r6.at === 1 && W.batchCalls[0].items.length === 1 && /这一次提交的都清洗好了/.test(r6.why), '（关了智能凑批）2.6 的样子：先开 1 部', r6);
  }
  await reset29(true);
  ready29(1, 21, Date.now() - 31 * M);
  const tz = Date.now();
  env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
    VALUES ('movie', ?, 0, 'h', '["u_bob0000001"]', 'clean', '', '{"file":"nope","cur":{"tid":1,"t":"x"},"tried":[]}', ?, ?, ?, ?, 22)`).run(29000 + (seq++), tz, tz, tz, tz);
  r = await runTicks(1);
  ok(r.at === 1 && W.batchCalls[0].items.length === 1 && /最早的一部等了 3\d 分钟/.test(r.why), '2.9：只有 1 部、到了最晚开批：不再等「马上清洗好」的那一部（硬上限）', r);

  /* ⑦ 凑批计划存在 tick:last（不多写），定时任务 5 分钟没跑就照 2.8 给（need 16、最晚开批，没有 why） */
  await reset29(true);
  ready29(5, 7); down29(3, 7, 4 * M, 0.5);
  await tick();
  ok(lastTick().gate && lastTick().gate.need === 8 && lastTick().gate.full === 16, '2.9：这一轮的凑批计划跟着 tick:last 存', lastTick().gate);
  advance(6 * M);
  g = await gate();
  ok(g.need === 16 && g.full === 16 && g.why === undefined && g.launchBy === g.oldest + 30 * M, '2.9：计划旧了（定时任务 5 分钟没跑）：照 2.8 给', g);

  /* ⑧ 省：子请求一个不多；D1 语句——在凑（每轮开头、末尾各看一次）一条不多（顶替 2.8 那一条），一批在传 / 单个传输在跑时一轮多一条；
     来速一轮只算一次；新的语句不读整张表 */
  const count = async (smart, seed) => {
    await reset29(smart);
    seed();
    /* 不数一轮末尾那条随机（3%）删旧日志的：两边各自碰运气，和凑批无关。
       2.9 复查：也不数换 PikPak 令牌的（令牌 2 小时一换，假时钟走到哪一轮赶上算哪一轮：那一轮多 1 个子请求、读写 pk:tok 2 条 D1，
       和凑批无关）。复查改了前面几段跑几轮，换令牌正好落在关着的那一遍上，所以这里扣掉 */
    const seen = [], prep = env.DB.prepare, r0 = W.refreshes || 0, s0 = W.signins;
    env.DB.prepare = function (sql){ if (!/^DELETE FROM tj_log WHERE id </.test(sql)) seen.push(sql); return prep.call(this, sql); };
    try { await tick(); } finally { env.DB.prepare = prep; }
    const ref = (W.refreshes || 0) - r0;
    return { n: seen.length - 2 * ref, fetches: lastTick().fetches - ref, signin: W.signins - s0, arrive: seen.filter(s => /MAX\(id\) FROM tj_req/.test(s)).length, seen };
  };
  const shapes = {
    '在凑': () => { ready29(5, 7); down29(3, 7, 4 * M, 0.5); },
    '一批在传': () => {
      ready29(2, 0);
      const t = Date.now();
      const b = Number(env.DB.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[]', ?, ?, ?)")
        .run(JSON.stringify({ job: 4901, started: t, cbAt: t, cb: 1, total: 4e9 }), t, t).lastInsertRowid);
      W.job[4901] = { finished: false, success: false, bytes: 1e9, total: 4e9, speed: 1e7, eta: 600 }; W.batchRun[String(b)] = 4901;
    },
    '单个传输在跑': () => {
      ready29(2, 0);
      // 3.3.7：单个传输在传时看共用预算——三部文件夹补传占 12 路（16 里只空 4 路，不到 8 路）才挡着
      for (const j of [4902, 4903, 4904]){
        env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next)
          VALUES ('movie', ?, 0, 'solo', '["u_bob0000001"]', 'copy', '', ?, 1, 1, 1, ?)`).run(29000 + (seq++), JSON.stringify({ item: 'solo' + j, kind: 'dir', tag: '', job: j }), Date.now() + 3600e3);
        W.job[j] = { finished: false, success: false, bytes: 1, total: 10 };
      }
    },
  };
  for (const [name, seed] of Object.entries(shapes)){
    const off = await count(false, seed), on = await count(true, seed);
    const extra = name === '在凑' ? 0 : 1;
    ok(on.n - off.n === extra && on.fetches === off.fetches && !on.signin && !off.signin && off.arrive === 0 && on.arrive === 1 && launched() === 0,
       '2.9 省（' + name + '）：子请求一样多（' + on.fetches + '），D1 语句多 ' + extra + ' 条，来速只算一次', { on: on.n, off: off.n, fetches: [on.fetches, off.fetches], arrive: on.arrive });
    const fresh = [...new Set(on.seen)].filter(s => !off.seen.includes(s) && /\btj_req\b/.test(s));
    const plans = fresh.map(s => env.DB.db.prepare('EXPLAIN QUERY PLAN ' + s).all().map(x => x.detail));
    ok(fresh.length >= 1 && plans.every(p => !p.some(d => /^SCAN tj_req\b/.test(d)) && p.some(d => /USING INDEX tj_req_stage\b/.test(d))),
       '2.9 省（' + name + '）：新的语句走 stage 的索引、来速按主键取最新几行，不读整张表', plans);
    if (name === '一批在传'){
      g = await gate();
      ok(g.need === 2 && /^前面没有还会清洗好的了；批量 #\d+ 在传，传完再开下一批$/.test(g.why) && g.launchBy >= Date.now() + 9 * M,
         '2.9：一批在传时也算一份下一批的计划：need 2，预计开批不早于这一批传完（还要 10 分钟）', g);
    }
    if (name === '单个传输在跑') ok(/；单个传输在传（空出 4 路，要 8 路），空出来再开$/.test((await gate()).why), '2.9 / 3.3.7：单个传输占满预算：计划里写着在等它（空几路、要几路）', (await gate()).why);
  }

  /* ⑨ 面板：「智能凑批」开关（默认开）、存得住 */
  const [, html] = await call('GET', '/');
  ok(/id="smart" type="checkbox"/.test(html) && /智能凑批/.test(html) && /smart:\$\('smart'\)\.checked/.test(html), '2.9 面板：有「智能凑批」开关，保存时带上');
  ok((await setCfg({ smart: false }))[1].cfg.smart === false && (await setCfg({ smart: true }))[1].cfg.smart === true, '2.9 面板：开关存得住');

  /* ══ 2.9 复查（审查结论十条）：每一条一个回归测试，复查之前的 2.9 在这里每一条都挂（先对着没改的 worker 跑过一遍确认了） ══ */
  /* 排队中的（还没推送）：d = data 里多放的（wait、vers…），next = 下一次推进的时刻 */
  const q29 = (bid, d = {}, next) => {
    const tmdb = 29000 + (seq++), t = Date.now();
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('movie', ?, 0, 'q', '["carol"]', 'queued', '', ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, JSON.stringify({ vers: [], versAt: 0, tried: [], ...d }), t, t, t, next ?? t, bid).lastInsertRowid);
  };
  const vers29 = (tid) => ({ vers: [{ tid, t: 'Heat.1995.1080p.BluRay', mb: 0, size: '', res: '', labels: [], total: 0 }], versAt: Date.now() + 3600e3 });

  /* 复查 ①（停住的下载照旧当赶得上）：同一次提交的一部推了 60 分钟还是 0%（死种）/ 卡在 99%、35 分钟没动；老版本 App 的 3 部等着别人的死种
     → 都第一轮就开，不再等满 30 / 10 分钟。关了智能凑批照 2.8 干等 */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(5, 7); down29(1, 7, 60 * M, 0, 59 * M);
    r = await runT(10);
    if (smart) ok(r.at === 1 && r.n === 5 && r.why === '智能凑批：所有人加起来这会儿只凑得到 5 部（其余 1 部一时半会儿清洗不好）',
                  '2.9 复查：同一次提交的那一部推了 60 分钟还是 0%（死种）：不等它，第一轮就开 5 部', r);
    // 3.0.1 起：一直 0% 满 1 小时的死种先换规格（dlZero），关了智能凑批也不再干等它 30 分钟
    else ok(r.at <= 3 && r.n === 5 && r.why === '前面没有还会清洗好的了', '（关了智能凑批）3.0.1：一直 0% 满 1 小时的死种先换掉，不再干等 30 分钟', r);
  }
  /* 3.0.1：从开始就一直 0% 满 1 小时（死种居多）：换规格，不用等满 2 小时；下过一点的照旧按 2 小时没进度算 */
  {
    await reset29(true);
    const [{ id: dead }] = down29(1, 9, 61 * M, 0, 60 * M);
    const [{ id: slow }] = down29(1, 9, 61 * M, 0.05, 30 * M);
    await runT(1);
    const rowOf = (id) => env.DB.db.prepare('SELECT stage, note FROM tj_req WHERE id = ?').get(id);
    ok(rowOf(dead).stage !== 'download', '3.0.1：一直 0% 满 1 小时 → 换规格（不再等满 2 小时）', rowOf(dead));
    ok(rowOf(slow).stage === 'download', '3.0.1：下过一点、半小时前还在动的 → 照旧等', rowOf(slow));
  }
  await reset29(true);
  ready29(5, 7); down29(1, 7, 60 * M, 0.99, 35 * M);
  r = await runT(10);
  ok(r.at === 1 && r.n === 5 && /（其余 1 部一时半会儿清洗不好）$/.test(r.why), '2.9 复查：卡在 99%、35 分钟没有进度：不等它，第一轮就开', r);
  await reset29(true);
  ready29(3, 0); down29(1, 9, 60 * M, 0, 59 * M);
  r = await runT(4);
  ok(r.at === 1 && r.n === 3 && /^智能凑批：/.test(r.why), '2.9 复查：老版本 App 的 3 部、别人推了 60 分钟还是 0% 的死种：第一轮就开，不等满 10 分钟', r);
  /* 停住要「看过了、还是没进度」：一部 15 分钟前到 50%，可 12 分钟前就该再看、一直没轮上（这一轮也跑过 22 秒、一条都没推进）→
     没看过的那几分钟不算停住，照样等它（审查结论 ① 的改法自己的回归：别把没轮上看的当成死种） */
  await reset29(true);
  ready29(5, 7);
  const sv = down29(1, 7, 20 * M, 0.5, 15 * M);
  env.DB.db.prepare('UPDATE tj_req SET next = ? WHERE id = ?').run(Date.now() + 3.1 * M - 12 * M, sv[0].id);
  { const prep = env.DB.prepare;
    env.DB.prepare = function (sql){ if (/INDEXED BY tj_req_stnext WHERE stage IN/.test(sql)) advance(23000); return prep.call(this, sql); };
    try { await tick(); } finally { env.DB.prepare = prep; } }
  g = await gate();
  ok(launched() === 0 && g.need === 6 && /^所有人加起来能凑 6 部：等前面 1 部清洗好/.test(g.why), '2.9 复查：12 分钟没轮上看的那一部不当成停住，照样等它', g);

  /* 复查 ②（没看的那几分钟也被乘上 (1 − p) ÷ p）：同一次提交 3 部开始 1 分钟就到 10%（照这个速度还要 9 分钟），3 分钟后才又看：
     预计赶得上，等它们，8 部一起开（复查之前算成 38 分钟、当成赶不上，先开了 5 部） */
  await reset29(true);
  ready29(5, 7);
  const lag = down29(3, 7, 0.9 * M, 0.1, -0.1 * M);
  await tick();
  g = await gate();
  ok(launched() === 0 && g.need === 8 && /^所有人加起来能凑 8 部：等前面 3 部清洗好（约 \d+ 分钟）$/.test(g.why),
     '2.9 复查：开始 1 分钟就到 10%、3 分钟没再看：按到最后一次有进度的速度推，预计赶得上，等它们（need 8）', g);
  for (const x of lag) finishTask(x.task);
  r = await runT(4);
  ok(r.at === 3 && r.n === 8 && /前面没有/.test(r.why), '2.9 复查：那 3 部下完、清洗好：8 部一起开，没有先开 5 部', r);

  /* 复查 ③（排队中的一律当赶得上）：
     (a) 排队等 PikPak 的位子（只有 1 个位子，被同一次提交要 3 小时的慢种占着）→ 轮不到，不等 */
  const pk0 = (await call('GET', '/admin/api/state', { admin: true }))[1].cfg.pkSlots;
  await reset29(true); await setCfg({ smart: true, pkSlots: 1 });
  ready29(5, 7); down29(1, 7, 30 * M, 0.15); q29(7, { wait: 'pk' }, Date.now() + 2 * M);
  r = await runT(1);
  ok(r.at === 1 && r.n === 5 && /^智能凑批：所有人加起来这会儿只凑得到 5 部（其余 2 部约 \d(\.\d)? 小时后才清洗好）$/.test(r.why),
     '2.9 复查：排队等 PikPak 位子、位子被要 3 小时的慢种占着：不等它，第一轮就开', r);
  await setCfg({ smart: true, pkSlots: pk0 });
  /* (b) 推送碰上影片库那边的 PikPak 登录不上（503，pushHold 10 分钟一等）：记下 wait: 'hold'，凑批不等它（这一轮末尾就开）；
     恢复了推出去，wait 跟着清掉。关了智能凑批照 2.8 等满 30 分钟（wait 一样记，只是 2.8 的凑批不看它） */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(5, 7);
    const qid = q29(7, vers29(30));
    W.pushSeq = ['auth'];
    r = await runT(10);
    const qd = () => { const x = env.DB.db.prepare('SELECT stage, data FROM tj_req WHERE id = ?').get(qid); return { stage: x.stage, ...JSON.parse(x.data) }; };
    if (smart){
      ok(r.at === 1 && r.n === 5 && /（其余 1 部一时半会儿清洗不好）$/.test(r.why) && qd().wait === 'hold' && qd().stage === 'queued',
         '2.9 复查：推送卡在影片库的 PikPak 账号上（记下 wait: hold）：不等它，这一轮就开 5 部', { r, q: qd() });
      for (let i = 0; i < 4; i++) await tick();
      ok(qd().stage === 'download' && qd().wait === undefined, '2.9 复查：恢复了推出去，wait: hold 清掉了', qd());
    } else ok(r.at === 10 && r.n === 5 && /最早的一部等了 3\d 分钟/.test(r.why), '（关了智能凑批）推送卡住：照 2.8 等满 30 分钟', r);
    W.pushSeq = [];
  }
  /* (c) 离最晚开批不到 10 分钟才提交的新请求（还在排队）：从提交到清洗好至少 10 分钟（和「预计新来的」一样），赶不上，不等它 */
  await reset29(true);
  ready29(5, 7, Date.now() - 20 * M); down29(1, 7, 30 * M, 0.15); q29(9, vers29(31));
  r = await runT(4);
  ok(r.at === 1 && r.n === 5 && /（其余 2 部约 10 分钟后才清洗好）$/.test(r.why), '2.9 复查：离最晚开批 7 分钟才提交的新请求赶不上：不等它，第一轮就开', r);

  /* 复查 ④（离最晚开批只剩几分钟，粗估「只晚一点」的被丢下）：5 部等了 27 分钟，同一次提交的一季在核对整季、预计比最晚开批晚 3 分钟
     → 不为省 3 分钟丢下它：等到最晚开批（赶上了一起走）；预计晚得多（要 3 小时）的照样马上开 */
  await reset29(true);
  ready29(5, 7, Date.now() - 24 * M);
  { const t = Date.now();
    env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid)
      VALUES ('tv', ?, 1, 'ck', '["u_bob0000001"]', 'check', '', '{"cur":{"tid":1,"t":"x"},"tried":[]}', ?, ?, ?, ?, 7)`).run(29000 + (seq++), t, t, t, t + 4 * M); }
  await tick();
  g = await gate();
  ok(launched() === 0 && g.need === 6 && g.why === '所有人加起来能凑 6 部：等前面 1 部清洗好' && g.launchBy === g.oldest + 30 * M,
     '2.9 复查：离最晚开批 3 分钟、那一季预计晚 3 分钟：算它赶得上（need 6），等到最晚开批', g);
  r = await runT(1);
  ok(r.at === 1 && r.n === 5 && /最早的一部等了 30 分钟/.test(r.why), '2.9 复查：最晚开批照样开（那一季没赶上就下一批）', r);
  await reset29(true);
  ready29(5, 7, Date.now() - 24 * M); down29(1, 7, 30 * M, 0.15);
  r = await runT(1);
  ok(r.at === 1 && r.n === 5 && /^智能凑批：/.test(r.why), '2.9 复查：离最晚开批 3 分钟、前面那一部要 3 小时：照样马上开', r);

  /* 复查 ⑤（要靠新来的才凑得满时 launchBy 一律写最晚开批）：见上面 ④ 的 launchBy（预计新来的赶不上的那一刻，和真开的差不到一轮） */

  /* 复查 ⑥（谁的一个死种都让智能凑批整个失灵）：3 部等着 + 同一次提交一部要 3 小时 → 本来第一轮就开；
     再加一个不相干的（bid 9）推了 60 分钟还是 0% 的：照样第一轮就开 */
  await reset29(true);
  ready29(3, 7); down29(1, 7, 30 * M, 0.15); down29(1, 9, 60 * M, 0, 59 * M);
  r = await runT(10);
  ok(r.at === 1 && r.n === 3 && /^智能凑批：所有人加起来这会儿只凑得到 3 部（其余 2 部约 \d(\.\d)? 小时后才清洗好）$/.test(r.why),
     '2.9 复查：别人一个 0% 的死种不再让智能凑批干等 30 分钟', r);

  /* 复查 ⑦（只有 1 部时「等马上清洗好的那一部」没有记性）：另一次提交的一季一直在改名（每一轮都「2 分钟就好」）→
     只先不开一会儿（进等待凑批 4 分钟以内），第 2 轮就开 1 部（复查之前一直等到最晚开批）。关了：2.6 的样子第一轮就开 */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(1, 21);
    const rj = ren29(22);
    /* 问改名作业那一下慢（VPS 忙）：这一轮跑过 22 秒，末尾那一次凑批不再看 —— 审查说的那种，复查之前一直等到最晚开批 */
    W.hook = (u, m, body) => { if (u.pathname === '/api/link/job' && body && body.jobid === rj) advance(23000); return null; };
    r = await runT(10);
    W.hook = null;
    if (smart){
      ok(r.at === 2 && r.n === 1 && /这一次提交的都清洗好了/.test(r.why), '2.9 复查：「马上清洗好」的那一部一直没好：只等一会儿，第 2 轮就开 1 部', r);
    } else ok(r.at === 1 && r.n === 1, '（关了智能凑批）2.6 的样子：第一轮就开 1 部', r);
  }

  /* 复查 ⑧（一个人一部一部提交的一阵被当成好多次提交）：一个人 15 分钟里一部一部提交了 20 部（bid = 0，老版本 App / Windows）：
     来速里 10 分钟算一次，不让后面两个小时的每一批都多等。（64 个人各提交一次照样算 64 次，见上面 ④） */
  await reset29(true);
  hist29(20, 15 * M, 0, 'dora');
  ready29(5, 7); down29(1, 7, 30 * M, 0.15);
  r = await runT(1);
  ok(r.at === 1 && r.n === 5 && /^智能凑批：/.test(r.why), '2.9 复查：一个人一部一部提交的 20 部不算 20 次提交：第一轮就开', r);

  /* 复查 ⑨（头几条 2.9 测试走的都是 2.6 的退路）：智能凑批本身那一条 —— 同一次提交里前面 3 部约 4 分钟好、还有 1 部要 3 小时：
     等那 3 部，到齐了 8 部「智能凑批」开；关了照 2.8 等满 30 分钟。来速再高，前面什么都没有了照样马上开（来速只在等着的提交还有没好的时才让它多等） */
  for (const smart of [true, false]){
    await reset29(smart);
    ready29(5, 7);
    const soon = down29(3, 7, 4 * M, 0.5), far = down29(1, 7, 30 * M, 0.15);
    await tick();
    for (const x of soon) finishTask(x.task);
    r = await runT(10, slow(far[0].task));
    if (smart) ok(r.at === 3 && r.n === 8 && /^智能凑批：所有人加起来这会儿只凑得到 8 部（其余 1 部约 \d(\.\d)? 小时后才清洗好）$/.test(r.why),
                  '2.9 复查：赶得上的 3 部到齐了：8 部按智能凑批开，不等要 3 小时的那一部', r);
    else ok(r.at === 9 && r.n === 8 && /最早的一部等了 3\d 分钟/.test(r.why), '（关了智能凑批）照 2.8 等满 30 分钟（8 部）', r);
  }
  await reset29(true);
  hist29(64, 60 * M);
  ready29(5, 7);
  r = await runT(1);
  ok(r.at === 1 && r.n === 5 && /前面没有/.test(r.why), '2.9 复查：来速再高，前面什么都没有了照样马上开', r);

  /* 复查 ⑩：一批在传、rclone 没给剩余时间：不给 launchBy（复查之前给的是凑满的时刻，可能比这一批传完还早）；
     面板只在计划是新的（有 why）时写「预计」，照 2.8 给的（定时任务没在跑）写「最晚」 */
  await reset29(true);
  ready29(2, 7); down29(1, 7, 2 * M, 0.5, 0);
  { const t = Date.now();
    const b = Number(env.DB.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[]', ?, ?, ?)")
      .run(JSON.stringify({ job: 4903, started: t, cbAt: t, cb: 1, total: 4e9 }), t, t).lastInsertRowid);
    W.job[4903] = { finished: false, success: false, bytes: 1e9, total: 4e9 }; W.batchRun[String(b)] = 4903; }
  await tick();
  g = await gate();
  ok(launched() === 0 && g.need === 3 && /；批量 #\d+ 在传，传完再开下一批$/.test(g.why) && g.launchBy === undefined,
     '2.9 复查：一批在传、不知道它还要多久：不给 launchBy', g);
  W.job[4903] = { finished: true, success: true, bytes: 4e9, total: 4e9 };
  const [, html29] = await call('GET', '/');
  ok(/\(g\.why\?'预计 ':'最晚 '\)/.test(html29), '2.9 复查面板：计划是新的（有 why）才写「预计」，照 2.8 给的写「最晚」');

  await reset29(SMART);
  await setCfg({ smart: SMART, batchWait: 30 });
}

/* ══ 3.0：失败带原因码、「文件夹找不到」自己纠正、没有种子的帖子记下来、能自己好的先不判死、批量操作 ══ */
{
  reset26(); W.caps = ['sub', 'batch']; W.pushSeq = [];
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'");
  await call('POST', '/admin/api/cfg', { admin: true, body: { pkUser: 'pk@x.com', pkPass: 'pkpass', batch: false, autoReady: false, pkSlots: 16, vpsSlots: 4, userCap: 50, globalCap: 200 } });
  const front = () => env.DB.db.exec('UPDATE tj_req SET next = 0');
  /* rclone 的 pikpak 后端：名字里有它会转写的字符就找不到；剧集区按 W.rcSub 找（模拟 /auto 下面有两个 ram2，rclone 找的是另一个） */
  const RCBAD = /[:：|｜\\＼／"＂‛?？*＊<＜>＞]|^\s|[\s.]$/;
  const rcNever = new Set();
  W.rcSub = null;
  const ram2 = [...W.files.values()].find(f => f.parent_id === 'AUTO' && f.name === 'ram2' && f.kind === 'drive#folder' && !f.trashed)
            || (W.files.set('RAM2A', { id: 'RAM2A', name: 'ram2', kind: 'drive#folder', parent_id: 'AUTO', size: '0', phase: 'PHASE_TYPE_COMPLETE', trashed: false }), W.files.get('RAM2A'));
  const area = (sub) => sub ? (W.rcSub || ram2.id) : 'AUTO';
  W.hook = (u, m, body) => {
    if (u.host !== 'transfer.cuven.us') return;
    const op = u.pathname.replace('/api/link/', '');
    if (op !== 'organize' && op !== 'check') return;
    const parent = area(body.sub);
    if (!RCBAD.test(body.dir) && !rcNever.has(body.dir) && [...W.files.values()].some(f => f.parent_id === parent && f.name === body.dir && !f.trashed)) return;
    W.tf.push([op, body]);
    return J({ error: 'error in ListJSON: directory not found' }, 404);
  };
  const dirAt = (name, parent) => { const id = 'H' + (W.seq++); W.files.set(id, { id, name, kind: 'drive#folder', parent_id: parent, size: '0', phase: 'PHASE_TYPE_COMPLETE', trashed: false }); return id; };
  const tvRow = (name, parent, extra = {}, tmdb) => insTv28('check', { fname: name, fkind: 'dir', file: dirAt(name, parent), cur: { tid: 11, t: 'x', total: 4 }, tried: [], ...extra }, tmdb);

  /* a 名字里有全角冒号、竖线、结尾空格（rclone 会转写）· b 记的名字和 PikPak 上的不一样 · c 不在 /auto 里 ·
     d 在剧集区，可 /auto 下面有两个 ram2 · e 文件夹被删了 */
  const a = tvRow('Show：A.S01｜1080p ', 'AUTO', {}, 9901);
  const b = tvRow('Real.Name.S01.1080p', 'AUTO', {}, 9902);
  env.DB.db.prepare('UPDATE tj_req SET data = json_set(data, \'$.fname\', \'Old.Name.S01.1080p\') WHERE id = ?').run(b);
  const cc = tvRow('Moved.S01.1080p', 'X', {}, 9903);
  const twin = dirAt('ram2', 'AUTO'); W.rcSub = twin;
  const dd = tvRow('Twin.S01.1080p', ram2.id, { sub: 'ram2' }, 9904);
  const e = tvRow('Gone.S01.1080p', 'AUTO', { task: '' }, 9905);
  W.files.get(row27(e).d.file).trashed = true;
  await tick();
  let ra = row27(a), rb = row27(b), rc = row27(cc), rd = row27(dd), re = row27(e);
  ok(ra.stage === 'check' && ra.d.fname === 'Show-A.S01-1080p' && W.files.get(ra.d.file).name === 'Show-A.S01-1080p' && ra.d.miss === 1 &&
     logs27(a).some(m => /改名：Show：A\.S01｜1080p\s*→ Show-A\.S01-1080p/.test(m)) && !ra.d.errs,
     '3.0 文件夹找不到：名字里有 rclone 会转写的字符（全角：｜、结尾空格）→ 在 PikPak 上改成安全的名字，不算出错', { d: ra.d, logs: logs27(a) });
  ok(rb.stage === 'check' && rb.d.fname === 'Real.Name.S01.1080p' && logs27(b).some(m => /PikPak 上它叫 Real\.Name/.test(m)),
     '3.0 文件夹找不到：记的名字和 PikPak 上的不一样 → 改用 PikPak 上的名字', rb.d);
  ok(rc.stage === 'check' && W.files.get(rc.d.file).parent_id === 'AUTO' && logs27(cc).some(m => /挪回去/.test(m)),
     '3.0 文件夹找不到：不在 /auto 里 → 挪回去', { d: rc.d, f: W.files.get(rc.d.file) });
  ok(rd.stage === 'check' && !rd.d.sub && W.files.get(rd.d.file).parent_id === 'AUTO' && logs27(dd).some(m => /有 2 个叫 ram2 的文件夹/.test(m)),
     '3.0 文件夹找不到：名字、位置都对，/auto 下面有两个 ram2 → 这一季挪回 /auto、不放剧集区', { d: rd.d, logs: logs27(dd) });
  ok(re.stage === 'queued' && re.d.tried.includes(11) && re.d.missDrops === 1 && /换下一个规格/.test(re.note),
     '3.0 文件夹找不到：PikPak 上也不见了 → 换规格（不是 20 次后失败）', { stage: re.stage, d: re.d });
  front(); await tick();
  ra = row27(a); rb = row27(b); rc = row27(cc); rd = row27(dd);
  ok([ra, rb, rc, rd].every(r => r.stage === 'rename' && !r.d.errs), '3.0：纠正以后下一轮整理、核对整季都过了 → 改名',
     [ra, rb, rc, rd].map(r => [r.stage, r.note, r.d.errs]));
  ok(W.tf.some(([op, x]) => op === 'check' && x.dir === 'Twin.S01.1080p' && !x.sub), '3.0：挪回 /auto 的那一季之后的调用不带 sub');

  /* 名字、位置都对，传输还是找不到（剧集区也只有一个 ram2）= VPS 上 rclone 的 pikpak: 远端和这边登的不是同一个账号（线上实测：换了 PikPak 账号，
     pikpak: 远端还登着旧号）：不换规格、不挪文件，原地等（5、10、20、30 分钟…），hold = pk_mismatch；远端修好了下一次就过；等 8 次还不行失败 pk_mismatch */
  W.rcSub = 'NOPE';                 // 剧集区：rclone 那边哪个 ram2 都看不到（账号不一致），PikPak 上只有一个 ram2
  W.files.get(twin).trashed = true;
  rcNever.add('Never2.S01.1080p');
  const f1 = tvRow('Never.S01.1080p', ram2.id, { sub: 'ram2' }, 9906);
  await tick();
  let rf = row27(f1);
  ok(rf.stage === 'check' && rf.d.sub === 'ram2' && W.files.get(rf.d.file).parent_id === ram2.id && rf.d.mm === 1 && !rf.d.miss && !rf.d.tried.length &&
     rf.next > Date.now() + 4 * 60000 && /pikpak: 远端/.test(rf.note) && rf.d.wait === 'hold',
     '3.0：名字、位置都对、只有一个 ram2，rclone 还是看不到 → 多半是 pikpak: 远端账号不一致：不挪、不换规格，5 分钟后再试', { note: rf.note, d: rf.d });
  const [, stM] = await call('GET', '/admin/api/state', { admin: true });
  ok(stM.reqs.find(x => x.id === f1).hold === 'pk_mismatch', '3.0：面板 / 控制台看得到 hold: pk_mismatch', stM.reqs.find(x => x.id === f1));
  W.rcSub = null;                   // pikpak: 远端修好了
  front(); await tick();
  rf = row27(f1);
  ok(rf.stage === 'rename' && rf.d.wait !== 'hold' && !rf.d.tried.length, '3.0：pikpak: 远端修好了 → 下一次就过，规格一个没烧', { stage: rf.stage, d: rf.d });
  const fm = tvRow('Never2.S01.1080p', 'AUTO', { mm: 8 }, 9910);
  await tick();
  rf = row27(fm);
  ok(rf.stage === 'failed' && rf.d.code === 'pk_mismatch' && !rf.d.tried.length, '3.0：等 8 次还看不到 → 失败 pk_mismatch（不换规格）', { stage: rf.stage, d: rf.d });
  const f2 = tvRow('Never2.S01.1080p', 'AUTO', { miss: 4, missDrops: 2 }, 9907);
  await tick();
  rf = row27(f2);
  ok(rf.stage === 'failed' && rf.d.code === 'dir_missing' && rf.d.lastStage === 'check', '3.0：因为「文件夹找不到」换掉 2 个规格以后还找不到 → 判失败 dir_missing（不把规格烧光、误报没资源）', { stage: rf.stage, d: rf.d });
  W.hook = null;

  /* 改名一直不成：发行名只是个名字，文件夹还在原处、没挪了一半 → 照原名往下传 */
  env.DB.db.exec('DELETE FROM tj_req');
  const g = insTv28('rename', { fname: 'Keep.S01.1080p', newname: 'Keep.S01.1080p.[Full-4]-Cuven®', fkind: 'dir', file: dirAt('Keep.S01.1080p', 'AUTO'), job: 7901, rtries: 2,
                                rb: 0, rbAt: Date.now(), rre: 1, cur: { tid: 11, t: 'x' }, tried: [] }, 9908);
  W.job[7901] = { finished: true, success: false, error: 'permission denied' };
  await tick();
  let rg = row27(g);
  ok(['ready', 'copy'].includes(rg.stage) && rg.d.item === 'Keep.S01.1080p' && logs27(g).some(m => /不按发行命名了/.test(m)),
     '3.0 改名失败 3 次：文件夹还在原处、新名字的不在 → 照原名往下传（以前判失败）', { stage: rg.stage, d: rg.d });
  const g2 = insTv28('rename', { fname: 'Half.S01.1080p', newname: 'Half.S01.1080p.[Full-4]-Cuven®', fkind: 'dir', file: dirAt('Half.S01.1080p', 'AUTO'), job: 7902, rtries: 2,
                                 rb: 0, rbAt: Date.now(), rre: 1, cur: { tid: 11, t: 'x' }, tried: [] }, 9909);
  dirAt('Half.S01.1080p.[Full-4]-Cuven®', 'AUTO');
  W.job[7902] = { finished: true, success: false, error: 'permission denied' };
  await tick();
  rg = row27(g2);
  ok(rg.stage === 'failed' && rg.d.code === 'rename' && /可能挪了一半/.test(rg.note), '3.0 改名失败 3 次、新名字的文件夹也在（可能挪了一半）→ 照旧失败，原因码 rename', { stage: rg.stage, note: rg.note });

  /* 能自己好的失败先不判死：传输出错 3 次 → 30 分钟、60 分钟各自己再来一次，用完了才失败（vps）；Dropbox 满了直接失败 */
  env.DB.db.exec('DELETE FROM tj_req');
  const h = ins27('copy', { item: 'Park.mkv', kind: 'file', tag: '', job: 5101, cstart: Date.now(), ctries: 2, cur: { tid: 1, t: 'x' } });
  W.job[5101] = { finished: true, success: false, error: 'connection reset by peer' };
  await tick();
  let rh = row27(h);
  ok(rh.stage === 'copy' && rh.d.parks === 1 && rh.d.ctries === 0 && rh.next > Date.now() + 25 * 60000 && /30 分钟后自己再试（第 1 \/ 2 次）/.test(rh.note),
     '3.0：传输出错 3 次 → 先不判失败，30 分钟后自己再试', { note: rh.note, d: rh.d });
  for (const [job, n] of [[5102, 2], [5103, 3]]){
    env.DB.db.prepare('UPDATE tj_req SET next = 0, data = json_set(data, \'$.ctries\', 2, \'$.job\', ?) WHERE id = ?').run(job, h);
    W.job[job] = { finished: true, success: false, error: 'connection reset by peer' };
    await tick();
  }
  rh = row27(h);
  ok(rh.stage === 'failed' && rh.d.code === 'vps' && rh.d.parks === 2 && /传输失败：connection reset/.test(rh.note), '3.0：自己再来 2 次还不行 → 失败，原因码 vps', { stage: rh.stage, d: rh.d, note: rh.note });
  const k = ins27('copy', { item: 'Full.mkv', kind: 'file', tag: '', job: 5104, cstart: Date.now(), ctries: 2, cur: { tid: 1, t: 'x' } });
  W.job[5104] = { finished: true, success: false, error: 'upload failed: insufficient_space/' };
  await tick();
  /* 3.4 改了：以前满三次直接失败 dropbox_full（等人）；现在等着，不算出错次数，有空间自己接着 */
  ok(row27(k).stage === 'copy' && row27(k).d.wait === 'space' && row27(k).d.ctries === 2 && !row27(k).d.parks, '3.4：Dropbox 满了 → 等着，不判失败、不算出错次数', row27(k).d);
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'sp:full'");

  /* 没有种子附件 / 磁力链接的帖子：记下来，别的请求不再推它；全是这种的直接失败 nores、一次都不推 */
  env.DB.db.exec('DELETE FROM tj_req');
  mv28(9911, [70, 71]); mv28(9912, [70, 72]); mv28(9913, [70]);
  const push0 = W.push.length;
  const n1 = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 9911 } }))[1].request.id;
  W.pushSeq = ['bad'];
  await tick();
  ok(row27(n1).d.tried.includes(70) && JSON.parse(env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'bad:tid'").get().v)['movie:70'],
     '3.0：影片库说「该帖没有种子附件，也没有磁力链接」→ 记进 bad:tid', row27(n1).d);
  const n2 = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 9912 } }))[1].request.id;
  const n3 = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 9913 } }))[1].request.id;
  front(); await tick();
  const pushed70 = W.push.slice(push0).filter(x => x.tid === 70).length;
  ok(pushed70 === 1 && row27(n2).stage === 'download' && W.push.slice(push0).some(x => x.tid === 72) && logs27(n2).some(m => /跳过 1 个没有种子的帖子/.test(m)),
     '3.0：别的请求不再推这个帖子，直接推下一个规格', { pushed70, n2: row27(n2).stage });
  ok(row27(n3).stage === 'failed' && row27(n3).d.code === 'nores' && /所有规格都试过了/.test(row27(n3).note),
     '3.0：只剩没有种子的帖子 → 一次都不推，直接失败 nores（note 照旧）', { stage: row27(n3).stage, note: row27(n3).note });
  const [, appList] = await call('GET', '/app/requests', { user: 'u_alice00001' });
  const mineF = appList.items.find(x => x.id === n3);
  ok(mineF && mineF.state === 'failed' && !('code' in mineF) && !('note' in mineF), '3.0：App 的接口一个字没动（不带 code）', mineF);

  /* /admin/api/state 的 code / hold；3.0 以前失败的（没存码）按 note 补 */
  const old1 = ins27('failed', { lastStage: 'check' }); env.DB.db.prepare("UPDATE tj_req SET note = '整理并核对整季一直出错：传输：error in ListJSON: directory not found' WHERE id = ?").run(old1);
  const old2 = ins27('failed', { lastStage: 'queued' }); env.DB.db.prepare("UPDATE tj_req SET note = '所有规格都试过了，没有一个能完整下完' WHERE id = ?").run(old2);
  const old3 = ins27('failed', { lastStage: 'queued' }, { since: Date.now() - 20 * 86400000 }); env.DB.db.prepare("UPDATE tj_req SET note = '内部状态出错：x' WHERE id = ?").run(old3);
  const held = ins27('queued', { wait: 'hold' }, { next: Date.now() + 3600e3 }); env.DB.db.prepare("UPDATE tj_req SET note = '影片库推不了：PikPak 空间不够了：Insufficient cloud storage，等它恢复（不换规格）' WHERE id = ?").run(held);
  const [, st] = await call('GET', '/admin/api/state', { admin: true });
  const S = (id) => st.reqs.find(x => x.id === id);
  ok(S(old1).code === 'dir_missing' && S(old2).code === 'nores' && S(n3).code === 'nores' && S(held).code === '' && S(held).hold === 'pk_full' && S(n2).code === '' && S(n2).hold === '',
     '3.0 /admin/api/state：每条多 code（失败的原因码，3.0 以前的按 note 补）、hold（卡在账号 / 依赖上的原因）', [old1, old2, n3, held, n2].map(id => [S(id).code, S(id).hold]));
  for (let i = 0; i < 8; i++) env.DB.db.prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').run(old1, Date.now() + i, 'log ' + i);
  const [fs, fl] = await call('GET', '/admin/api/failed', { admin: true });
  const F = (id) => fl.items.find(x => x.id === id);
  ok(fs === 200 && fl.days === 14 && F(old1) && F(old2) && F(n3) && !F(old3) && !F(held) && F(old1).logs.length === 5 && F(old1).logs[0].msg === 'log 7' &&
     F(old1).code === 'dir_missing' && F(old1).lastStage === 'check' && F(n3).tried === 1 && F(n3).vers === 1 && fl.by.nores === 2,
     '3.0 GET /admin/api/failed：14 天里失败的全部，带 code、note、lastStage、tried、vers、最后 5 条日志', fl);
  const [, fl30] = await call('GET', '/admin/api/failed?days=30', { admin: true });
  ok(fl30.items.some(x => x.id === old3 && x.code === 'internal'), '3.0 /admin/api/failed?days=30：更早的也在', fl30.by);
  ok((await call('GET', '/admin/api/failed', { admin: 'wrong' }))[0] === 401, '3.0 /admin/api/failed 要口令');

  /* POST /admin/api/req 批量：每条照单条的规则，回每条的结果 */
  const [bs, bj] = await call('POST', '/admin/api/req', { admin: true, body: { ids: [old1, old2, 9999999, old1], act: 'retry' } });
  ok(bs === 200 && bj.n === 3 && bj.ok === 2 && bj.results.find(x => x.id === 9999999).status === 404 &&
     row27(old1).stage === 'check' && !row27(old1).d.code && row27(old2).stage === 'queued',
     '3.0 POST /admin/api/req 批量 { ids, act }：一条一条做、重复的只做一次、每条回结果（没有的 404）', bj);
  const [bs2, bj2] = await call('POST', '/admin/api/req', { admin: true, body: { ids: [n2, held], act: 'cancel' } });
  ok(bs2 === 200 && bj2.ok === 2 && row27(n2).stage === 'cancelled' && row27(held).stage === 'cancelled', '3.0 批量取消', bj2);
  const [bs3, bj3] = await call('POST', '/admin/api/req', { admin: true, body: { ids: [n2], act: 'cancel' } });
  ok(bs3 === 200 && bj3.ok === 0 && bj3.results[0].status === 400 && /已经结束了/.test(bj3.results[0].error), '3.0 批量里不能做的那条回它自己的错', bj3);
  ok((await call('POST', '/admin/api/req', { admin: true, body: { ids: [], act: 'now' } }))[0] === 400, '3.0 批量 ids 是空的 400');
  const [s1, j1] = await call('POST', '/admin/api/req', { admin: true, body: { id: old3, act: 'now' } });
  ok(s1 === 200 && j1.ok === 1 && j1.request && j1.request.id === old3, '3.0 单条 { id, act } 照旧', j1);
  ok((await call('POST', '/admin/api/req', { admin: true, body: { id: 9999999, act: 'now' } }))[0] === 404, '3.0 单条没有这条照旧 404');

  /* 下完先把名字改安全：电影（文件夹和挑中的视频）都改 */
  env.DB.db.exec('DELETE FROM tj_req');
  LAYOUT[61] = () => ['Movie：Bad? 1080p ', [['Movie：Bad？.mkv', 5e9]]];
  mv28(9961, [61]);
  const m = (await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 9961 } }))[1].request.id;
  await tick();
  for (const t of [...W.tasks.keys()]) finishTask(t);
  front(); await tick();
  ok(row27(m).stage === 'clean' && row27(m).d.fname === 'Movie-Bad 1080p', '3.0：云下载完成 → 名字里有 rclone 会转写的字符先改掉', row27(m).d);
  front(); await tick();
  ok(row27(m).stage === 'copy' && row27(m).d.item === 'Movie-Bad.mkv', '3.0：清洗挑中的视频名字也改安全', row27(m).d);
  env.DB.db.exec('DELETE FROM tj_req');
  W.pushSeq = [];
}

/* ══ 3.1 共用并行预算：一批收尾时接着开下一批、单个补传按预算开、同时最多 2 批、库里撞车的退路 ══ */
{
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 7600 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, extra.since ?? t - 60000, extra.next ?? t + 3600e3, extra.bid ?? 0, extra.bat ?? 0).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data, next FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const brow = (id) => { const x = env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const copies = () => env.DB.db.prepare("SELECT id FROM tj_batch WHERE ended = 0 AND stage = 'copy' ORDER BY id").all().map(x => x.id);
  /* 一批在传：W.job 带 rclone 的 totalTransfers（一共几个文件）/ transfers（传完几个） */
  const runBatch = (job, files, done, xf = 16, n = 2) => {
    const t = Date.now();
    const id = Number(env.DB.db.prepare('INSERT INTO tj_batch (stage, items, data, created, updated) VALUES (?, ?, ?, ?, ?)')
      .run('copy', '[]', JSON.stringify({ job, xf, started: t, cbAt: t, cb: 1, total: 100e9 }), t, t).lastInsertRowid);
    W.job[job] = { finished: false, success: false, bytes: 5e9, total: 100e9, totalTransfers: files, transfers: done };
    W.batchRun[String(id)] = job;
    const mem = [];
    for (let i = 0; i < n; i++) mem.push(ins('copy', { item: 'B' + id + '-' + i + '.mkv', kind: 'file', tag: '', batch: id }, { bat: id, next: t + 15 * 60000 }));
    return { id, mem };
  };
  const readyN = (n, p) => Array.from({ length: n }, (_, i) => ins('ready', { item: p + i + '.mkv', kind: 'file', tag: '' }));
  const setup = async (extra = {}) => {
    reset26(); W.caps = ['sub', 'batch']; W.copyJobs = []; W.hook = null;
    await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 2, xfers: 16, tagNames: true, autoReady: true, ...extra } });
    await call('POST', '/admin/api/links', { admin: true, body: {} });
  };

  /* 收尾：第一批只剩 2 个文件在传（16 个里传完 14 个）→ 空出 14 路，下一批接着开，transfers = 14 */
  await setup();
  const A = runBatch(5201, 16, 14);
  const r2 = readyN(2, 'Relay');
  W.batchJobs = [5202];
  await tick();
  const ids = copies(), b2 = ids.find(x => x !== A.id);
  ok(W.batchCalls.length === 1 && W.batchCalls[0].transfers === 14 && ids.length === 2 && brow(b2).d.xf === 14 && brow(b2).d.job === 5202 &&
     r2.every(id => row(id).stage === 'copy' && row(id).bat === b2) && /只剩 2 个文件在传，空出 14 路，下一批接着开/.test(brow(b2).d.why),
     '3.1 收尾接力：第一批只剩 2 个文件在传 → 下一批接着开，transfers = 14（空出的路数）', { calls: W.batchCalls, ids, b2: brow(b2) && brow(b2).d });
  /* 成员的说明：接力开的第二批有作业了，成员不再写「排队：等批量 #x 传完再开」 */
  W.job[5202] = { finished: false, success: false, bytes: 1e9, total: 50e9, totalTransfers: 2, transfers: 0 };
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE bat = ?').run(b2);
  await tick();
  ok(r2.every(id => !/排队/.test(row(id).note) && row(id).stage === 'copy'), '3.1：接力开的那一批的成员不写「排队」', r2.map(id => row(id).note));
  const [, st] = await call('GET', '/admin/api/state', { admin: true });
  ok(st.batch && st.batch.id === A.id && Array.isArray(st.batches) && st.batches.map(x => x.id).join() === [A.id, b2].join() &&
     st.batches[0].xf === 16 && st.batches[1].xf === 14 && st.batches[0].files === 16 && st.batches[0].done === 14 && st.slots.budget.used <= 16,
     '3.1 state：batch 照旧是前面那一批；batches 列出在 copy 的全部（xf、文件数、传完几个）', { batch: st.batch, batches: st.batches, budget: st.slots.budget });
  /* 不会开第三批 */
  const r3 = readyN(2, 'Third');
  await tick(); await tick();
  ok(W.batchCalls.length === 1 && copies().length === 2 && r3.every(id => row(id).stage === 'ready'), '3.1：已经两批在 copy → 不开第三批', { calls: W.batchCalls.length, copies: copies() });
  /* 两批在 copy 时 batchDone 正常：第一批传完 → 它的成员去核对，第二批的接着传 */
  W.job[5201] = { finished: true, success: true, bytes: 100e9, total: 100e9 };
  await tick();
  ok(A.mem.every(id => row(id).stage === 'verify') && r2.every(id => row(id).stage === 'copy' && row(id).bat === b2) && brow(A.id).stage === 'verify' && brow(b2).stage === 'copy',
     '3.1：两批在 copy，第一批传完 → 只有它的成员去核对，第二批接着传', { a: A.mem.map(row).map(x => x.stage), b: r2.map(row).map(x => x.stage) });
  W.job[5202] = { finished: true, success: true, bytes: 50e9, total: 50e9 };
  await tick();
  ok(r2.every(id => row(id).stage === 'verify') && brow(b2).stage === 'verify', '3.1：第二批传完 → 它的成员也去核对', r2.map(row).map(x => x.stage));

  /* 预算满（第一批 16 路都在传：实时进度不新鲜 / 不知道几个文件，按 xf 算）→ 和以前一样：单个补传排队、不接力 */
  await setup();
  const F = runBatch(5211, 0, 0);
  const soloF = ins('copy', { item: 'SoloFull.mkv', kind: 'file', tag: '', vtries: 1 }, { next: 0 });
  const rF = readyN(2, 'Full');
  const tfF = W.tf.length;
  await tick();
  ok(!W.tf.slice(tfF).some(([op]) => op === 'copy') && /空出的并行路数不够/.test(row(soloF).note) && W.batchCalls.length === 0 && rF.every(id => row(id).stage === 'ready'),
     '3.1 预算满：单个补传排队（写清楚空几路、要几路）、不接力开下一批', { note: row(soloF).note, calls: W.batchCalls.length });

  /* 两批都大时不超预算：第一批还有 9 个在传（空 7 路）→ 不接力；剩 2 个 → 接力开 14 路；之后单个补传等空出来 */
  await setup();
  const G = runBatch(5221, 16, 7);
  const rG = readyN(2, 'Big');
  W.batchJobs = [5222];
  await tick();
  ok(W.batchCalls.length === 0 && copies().length === 1, '3.1：第一批还有 9 个文件在传（只空 7 路，不到 8 路）→ 不接力', { calls: W.batchCalls.length });
  W.job[5221].transfers = 14;
  await tick();
  W.job[5222] = { finished: false, success: false, bytes: 1, total: 50e9, totalTransfers: 2, transfers: 0 };
  const soloG = ins('copy', { item: 'SoloBig.mkv', kind: 'file', tag: '', vtries: 1 }, { next: 0 });
  const tfG = W.tf.length;
  await tick();
  const [, stG] = await call('GET', '/admin/api/state', { admin: true });
  ok(W.batchCalls.length === 1 && W.batchCalls[0].transfers === 14 && stG.slots.budget.used === 16 && stG.slots.budget.free === 0 &&
     !W.tf.slice(tfG).some(([op]) => op === 'copy') && /空出的并行路数不够/.test(row(soloG).note),
     '3.1：两批一共 16 路（2 + 14），不超预算：单个补传等着', { budget: stG.slots.budget, note: row(soloG).note });

  /* 收尾时单个补传按预算开：第一批只剩 2 个在传 → 文件夹补传（4 路）照开；传输 914 认 transfers 时带上 transfers: 4 */
  await setup();
  runBatch(5231, 16, 14);
  const dirA = ins('copy', { item: 'Season.A', kind: 'dir', tag: '', vtries: 1 }, { next: 0 });
  W.copyJobs = [5232, 5233];
  W.job[5232] = W.job[5233] = { finished: false, success: false, bytes: 1, total: 9 };
  const tfS = W.tf.length;
  await tick();
  const c1 = W.tf.slice(tfS).find(([op, b]) => op === 'copy' && b.item === 'Season.A');
  ok(c1 && c1[1].transfers === undefined && row(dirA).d.job === 5232, '3.1：批量收尾时单个补传（文件夹 4 路）按预算开；传输 Worker 不认 transfers 就不带', c1 && c1[1]);
  W.caps = ['sub', 'batch', 'xf'];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const dirB = ins('copy', { item: 'Season.B', kind: 'dir', tag: '', vtries: 1 }, { next: 0 });
  await tick();
  const c2 = W.tf.slice(tfS).find(([op, b]) => op === 'copy' && b.item === 'Season.B');
  ok(c2 && c2[1].transfers === 4 && row(dirB).d.job === 5233, '3.1：传输 914（caps 有 xf）：文件夹补传带 transfers: 4', c2 && c2[1]);
  const dirC = ins('copy', { item: 'Season.C', kind: 'dir', tag: '', vtries: 1 }, { next: 0 });
  await tick();
  ok(!row(dirC).d.job && /VPS 同时传输已满（2 \/ 2）/.test(row(dirC).note), '3.1：VPS 同时传输照旧最多 vpsSlots 个', row(dirC).note);

  /* 3.1.2（审查）：面板把并行传输调到 4 以下：文件夹补传要的路数封顶到 B（没有批量在传也一样），按 B 路开；以前永远凑不出 4 路 */
  await setup({ xfers: 3 });
  W.caps = ['sub', 'batch', 'xf'];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const dirLow = ins('copy', { item: 'Season.Low', kind: 'dir', tag: '', vtries: 1 }, { next: 0 });
  W.copyJobs = [5251];
  W.job[5251] = { finished: false, success: false, bytes: 1, total: 9 };
  const tfL = W.tf.length;
  await tick();
  const cL = W.tf.slice(tfL).find(([op, b]) => op === 'copy' && b.item === 'Season.Low');
  ok(cL && cL[1].transfers === 3 && row(dirLow).d.job === 5251, '3.1.2：并行传输调到 3：文件夹补传照开、按 3 路开', { call: cL && cL[1], note: row(dirLow).note });

  /* 3.1.3：两批同时在传，他的请求只在第二批里 → /app/flow 给第二批；系统自己的批次（只有自动拉片的）不给 */
  await setup();
  const S1 = runBatch(5261, 16, 14);
  env.DB.db.prepare('UPDATE tj_req SET users = ? WHERE bat = ?').run('["auto"]', S1.id);
  const S2 = runBatch(5262, 16, 0);
  env.DB.db.prepare('UPDATE tj_req SET users = ? WHERE bat = ?').run('["u_Carol0000001"]', S2.id);
  const [, , fc] = await flowGet('u_Carol0000001');
  const [, , fd] = await flowGet('u_ming000001');
  ok(fc.batch && fc.batch.id === S2.id && fc.batch.mine.length === S2.mem.length && fd.batch === null && fd.gate === null,
     '3.1.3 /app/flow：两批在传时给有他的那一批；只有自动拉片的那一批不给任何用户', { carol: fc.batch && fc.batch.id, s2: S2.id, dave: fd });

  /* 库里撞车：这一轮决定接力的时候，另一边刚开了一批（库里在 copy 的已经是两批）→ 这一批不开，等着的留着；撞出来的那一批照常处理 */
  await setup();
  const K = runBatch(5241, 16, 14);
  const rK = readyN(2, 'Clash');
  let other = 0;
  W.hook = (u, m, body) => {
    if (other || u.host !== 'transfer.cuven.us' || u.pathname !== '/api/link/job' || body.jobid !== 5241) return;
    const t = Date.now();
    other = Number(env.DB.db.prepare('INSERT INTO tj_batch (stage, items, data, created, updated) VALUES (?, ?, ?, ?, ?)').run('copy', '[]', '{}', t, t).lastInsertRowid);
  };
  await tick();
  W.hook = null;
  ok(other > 0 && W.batchCalls.length === 0 && rK.every(id => row(id).stage === 'ready' && row(id).bat === 0) && copies().join() === [K.id, other].join(),
     '3.1 库里撞车：在 copy 的批次数和这一轮看到的不一样 → 不插、不开，等着的留着', { other, copies: copies(), calls: W.batchCalls.length });
  await tick();
  ok(brow(other).stage === 'done' && copies()[0] === K.id && copies().length <= 2, '3.1：撞出来的那一批（没有成员）下一轮收尾（之后等着的照常接力，最多两批）', { other: brow(other), copies: copies() });

  /* 补传第一次：批量的作业报 404（WebDAV 打不开来源）→ 直接从 PikPak 原生接口拿 */
  await setup();
  const P = runBatch(5251, 4, 3, 16, 1);
  W.vbad.set('B' + P.id + '-0.mkv', 2);
  W.job[5251] = { finished: true, success: false, error: 'failed to open source object: Not Found', bytes: 1, total: 9 };
  W.copyJobs = [5252]; W.job[5252] = { finished: false, success: false, bytes: 1, total: 9 };
  const tfP = W.tf.length;
  for (let i = 0; i < 6 && !W.tf.slice(tfP).some(([op]) => op === 'copy'); i++){ env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(P.mem[0]); await tick(); }
  const cp = W.tf.slice(tfP).find(([op]) => op === 'copy');
  ok(cp && cp[1].from === 'pikpak' && cp[1].sizeOnly === 1 && row(P.mem[0]).d.vtries === 1,
     '3.1：批量作业报 404（failed to open source object）→ 第一次补传就从 PikPak 原生接口拿（不再先走一遍 WebDAV）', { cp: cp && cp[1], d: row(P.mem[0]).d });
  reset26(); W.caps = ['sub', 'batch']; W.copyJobs = []; W.vbad = new Map();
  await call('POST', '/admin/api/cfg', { admin: true, body: { batchMin: 16, batchWait: 30 } });
}

/* ══ 3.2 多个 Dropbox 目标：开批挑剩得最多、装得下的；都满了不开；已经有 dst 的永远不换；老的、传输不认 dst 时什么都不带 ══ */
{
  let seq = 0;
  const G = 1073741824;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 7400 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, extra.since ?? t - 60000, extra.next ?? t + 3600e3, extra.bid ?? 0, extra.bat ?? 0).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const readyN = (n, p, bytes = 10 * G) => Array.from({ length: n }, (_, i) => ins('ready', { item: p + i + '.mkv', kind: 'file', tag: '', bytes }));
  const sp = (a, b) => [{ remote: 'dropbox:', ok: true, total: 2000 * G, used: 0, free: a * G }, { remote: 'dropbox2:', ok: true, total: 2000 * G, used: 0, free: b * G }];
  const setup = async (caps = ['sub', 'batch', 'dst'], space = sp(100, 500)) => {
    reset26(); W.caps = caps; W.dsts = ['dropbox:', 'dropbox2:']; W.space = space; W.copyJobs = []; W.abouts = 0; W.hook = null; W.drops = []; W.stopped = [];
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'tf:space'");
    await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 2, xfers: 16, tagNames: true, autoReady: true } });
    await call('POST', '/admin/api/links', { admin: true, body: {} });
  };
  const calls = (op) => W.tf.filter(([o]) => o === op).map(([, b]) => b);

  /* 两个目标：挑剩得多的那个（dropbox2 剩 500 GB），整批和成员都记下 */
  await setup();
  const a = readyN(2, 'Two');
  W.batchJobs = [5301]; W.job[5301] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  const [, st] = await call('GET', '/admin/api/state', { admin: true });
  ok(W.batchCalls.length === 1 && W.batchCalls[0].dst === 'dropbox:' && a.every(id => row(id).d.dst === 'dropbox:') &&
     st.batches[0].dst === 'dropbox:' && st.space.length === 2 && st.space[0].primary === 1 && st.space[1].remote === 'dropbox2:' && st.space[1].free === 500 * G &&
     st.space[0].assigned === 20 * G && st.space[1].assigned === 0 && W.abouts === 1,
     '3.3：两个 Dropbox，主的装得下就用主的（备用的剩得再多也不用），整批和成员都记下 dst；state 给 batches[].dst、space', { calls: W.batchCalls.map(x => x.dst), space: st.space });

  /* 主的快满：dropbox 只剩 25 GB（一部 10 GB 要 10 × 1.1 + 20 = 31 GB）→ 用备用的 dropbox2 */
  await setup(undefined, sp(25, 500));
  const near = readyN(2, 'Near');
  W.batchJobs = [5311]; W.job[5311] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].dst === 'dropbox2:' && W.batchCalls[0].items.length === 2 && near.every(id => row(id).d.dst === 'dropbox2:'),
     '3.3：主的装不下（25 GB < 31 GB）→ 用备用的', W.batchCalls.map(x => [x.dst, x.items.length]));

  /* 都满了：不开批，等着的留着；state.spaceFull 写清楚 */
  await setup(undefined, sp(15, 20));
  const f = readyN(2, 'Full');
  await tick();
  const [, sf] = await call('GET', '/admin/api/state', { admin: true });
  ok(W.batchCalls.length === 0 && f.every(id => row(id).stage === 'ready') && /Dropbox 都满了（dropbox: 剩 15\.00 GB，dropbox2: 剩 20\.00 GB）/.test(sf.spaceFull),
     '3.2：一个都装不下 → 不开批，state.spaceFull 写着各剩多少', { calls: W.batchCalls.length, spaceFull: sf.spaceFull });

  /* 补传沿用原来的 dst（哪怕另一个剩得更多）；核对也带它；老请求（没有 dst）核对不带 */
  await setup();
  const re = ins('copy', { item: 'Again.mkv', kind: 'file', tag: '', vtries: 1, dst: 'dropbox:', bytes: 10 * G }, { next: 0 });
  const old = ins('verify', { item: 'Old.mkv', kind: 'file', tag: '' }, { next: 0 });
  const vr = ins('verify', { item: 'Mine.mkv', kind: 'file', tag: '', dst: 'dropbox2:' }, { next: 0 });
  W.copyJobs = [5321]; W.job[5321] = { finished: false, success: false, bytes: 1, total: 9 };
  const tf0 = W.tf.length;
  await tick();
  const cp = W.tf.slice(tf0).filter(([o]) => o === 'copy').map(([, b]) => b);
  const vf = W.tf.slice(tf0).filter(([o]) => o === 'verify').map(([, b]) => b);
  ok(cp.length === 1 && cp[0].dst === 'dropbox:' && row(re).d.dst === 'dropbox:', '3.2：补传沿用原来的 dst（不换成剩得多的）', cp);
  ok(vf.find(b => b.item === 'Old.mkv') && !('dst' in vf.find(b => b.item === 'Old.mkv')) && vf.find(b => b.item === 'Mine.mkv').dst === 'dropbox2:',
     '3.2：核对带各自的 dst；3.2 以前的（没有 dst）不带', vf);

  /* 3.2 以前的补传（没有 dst，已经传到主目标一部分）：照旧不带 dst，不挑新的 */
  const oldRe = ins('copy', { item: 'OldRe.mkv', kind: 'file', tag: '', vtries: 1, bytes: 10 * G }, { next: 0 });
  W.copyJobs = [5323]; W.job[5323] = { finished: false, success: false, bytes: 1, total: 9 };
  await tick();
  ok(!row(oldRe).d.dst && calls('copy').some(b => b.item === 'OldRe.mkv' && !('dst' in b)), '3.2：3.2 以前的补传没有 dst → 照旧不带（不挑新的）', row(oldRe).d);
  /* 单个传输第一次传：按自己的大小挑一个、记下（先把占着 VPS 位子的两条结束掉） */
  env.DB.db.exec("UPDATE tj_req SET stage = 'done', next = 0 WHERE stage = 'copy'");
  const s1 = ins('copy', { item: 'Solo.mkv', kind: 'file', tag: '', vtries: 0, bytes: 10 * G }, { next: 0 });
  W.copyJobs = [5322]; W.job[5322] = { finished: false, success: false, bytes: 1, total: 9 };
  await tick();
  ok(row(s1).d.dst === 'dropbox:' && calls('copy').some(b => b.item === 'Solo.mkv' && b.dst === 'dropbox:'), '3.3：单个传输第一次传之前挑一个目标（主 Dropbox 优先）', row(s1).d);

  /* 发行检查一次问一批：按 dst 分组问 */
  await setup();
  await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: false } });
  const rel = [ins('release', { item: 'R1.mkv', kind: 'file', tag: '', dst: 'dropbox2:' }, { next: 0 }), ins('release', { item: 'R2.mkv', kind: 'file', tag: '', dst: 'dropbox2:' }, { next: 0 }),
               ins('release', { item: 'R3.mkv', kind: 'file', tag: '' }, { next: 0 }), ins('release', { item: 'R4.mkv', kind: 'file', tag: '' }, { next: 0 })];
  W.exists.add('R1.mkv'); W.exists.add('R2.mkv'); W.exists.add('R3.mkv'); W.exists.add('R4.mkv');
  const tfE = W.tf.length;
  await tick();
  const ex = W.tf.slice(tfE).filter(([o]) => o === 'exists').map(([, b]) => b);
  ok(ex.length === 2 && ex.some(b => b.dst === 'dropbox2:' && b.items.join() === 'R1.mkv,R2.mkv') && ex.some(b => !('dst' in b) && b.items.join() === 'R3.mkv,R4.mkv') &&
     rel.every(id => row(id).stage === 'release'), '3.2：发行检查按 dst 分组问（老的不带 dst）', ex);
  await call('POST', '/admin/api/cfg', { admin: true, body: { autoReady: true } });

  /* 传输不认 dst（老版本）：什么都不带，不问剩多少 */
  await setup(['sub', 'batch']);
  readyN(2, 'Old');
  W.batchJobs = [5331]; W.job[5331] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  const [, so] = await call('GET', '/admin/api/state', { admin: true });
  ok(W.batchCalls.length === 1 && !('dst' in W.batchCalls[0]) && W.abouts === 0 && so.space.length === 0 && so.batches[0].dst === '',
     '3.2：传输不认 dst → 什么都不带、不问剩多少（和 3.1 一样）', { call: W.batchCalls[0], abouts: W.abouts });
  /* 只配了一个目标：也一样 */
  await setup(['sub', 'batch', 'dst']); W.dsts = ['dropbox:']; await call('POST', '/admin/api/links', { admin: true, body: {} });
  readyN(2, 'One');
  W.batchJobs = [5341]; W.job[5341] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  ok(W.batchCalls.length === 1 && !('dst' in W.batchCalls[0]) && W.abouts === 1, '3.2：只配了一个目标 → 不带 dst（3.4：也问一次剩多少）', W.batchCalls[0]);

  /* 3.3：定了目标的（进过批、被重试退回凑批的）跟着自己的目标凑批：去 dropbox2 的这一批只有它，别的（去主的）下一批 */
  await setup();
  const pin = ins('ready', { item: 'Pinned.mkv', kind: 'file', tag: '', bytes: 10 * G, dst: 'dropbox2:' }, { next: 0, since: Date.now() - 120000 });
  readyN(2, 'Mate');
  W.batchJobs = [5351]; W.job[5351] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  ok(W.batchCalls.length >= 1 && W.batchCalls[0].dst === 'dropbox2:' && W.batchCalls[0].items.map(x => x.item).join() === 'Pinned.mkv' && row(pin).d.dst === 'dropbox2:',
     '3.3：定了目标的跟着自己的目标凑批，不换目标', { d: row(pin).d, batches: W.batchCalls.map(b => [b.dst, b.items.map(x => x.item)]) });

  /* 3.2.1：目标被从传输设置里拿掉了 → 改回主目标（核对不带 dst），不一直卡在 400 */
  await setup();
  const gone = ins('verify', { item: 'Gone.mkv', kind: 'file', tag: '', dst: 'dropbox9:' }, { next: 0 });
  const tfG = W.tf.length;
  await tick();
  const vg = W.tf.slice(tfG).filter(([o, b]) => o === 'verify' && b.item === 'Gone.mkv').map(([, b]) => b);
  ok(vg.length === 1 && !('dst' in vg[0]) && !row(gone).d.dst, '3.2.1：目标从传输设置里拿掉了 → 改回主目标', { vg, d: row(gone).d });
  /* ══ 3.3 一部剧一组：主的优先、按整组的大小挑；新来的季跟着组走；整组换；有季落在备用没合并 → 不分开放；传到一半满了 → 整组换 ══ */
  const insTv = (stage, tmdb, season, data, extra = {}) => {
    const t = Date.now();
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('tv', ?, ?, 'Show', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, 0, ?)`)
      .run(tmdb, season, stage, JSON.stringify(data), t, t, extra.since ?? t - 60000, extra.next ?? t + 3600e3, extra.bat ?? 0).lastInsertRowid);
  };
  const tvItem = (tmdb, n) => 'Show.' + tmdb + '.S0' + n + '.[auto-tv' + tmdb + 's' + n + '-r1]';
  const due = (...ids) => env.DB.db.exec('UPDATE tj_req SET next = 0 WHERE id IN (' + ids.join(',') + ')');

  /* 一部剧两季等着凑批、第三季还在下载（版本表 30 GB）：整组 50 GB，主的（剩 60 GB，要 55 + 20）装不下 → 整组去备用；同一批里的电影（5 GB）去主的，下一批 */
  await setup(undefined, sp(60, 500));
  insTv('ready', 8101, 1, { item: tvItem(8101, 1), kind: 'dir', tag: '', bytes: 10 * G }, { since: Date.now() - 300000 });
  insTv('ready', 8101, 2, { item: tvItem(8101, 2), kind: 'dir', tag: '', bytes: 10 * G }, { since: Date.now() - 290000 });
  insTv('download', 8101, 3, { cur: { mb: 30 * 1024 } });
  const mv = ins('ready', { item: 'Small.mkv', kind: 'file', tag: '', bytes: 5 * G });
  W.batchJobs = [5401]; W.job[5401] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].dst === 'dropbox2:' && W.batchCalls[0].items.map(x => x.item).sort().join() === [tvItem(8101, 1), tvItem(8101, 2)].join() && row(mv).stage === 'ready',
     '3.3：一部剧按整组（含还在下载的季）挑：主的装不下 → 整组去备用；电影不跟它走', W.batchCalls.map(b => [b.dst, b.items.map(x => x.item)]));

  /* 同一部剧有季已经落在备用里（还没合并）：新来的季跟过去——主的装得下也不分开放 */
  await setup(undefined, sp(60, 500));
  insTv('release', 8102, 1, { item: tvItem(8102, 1), kind: 'dir', tag: '', dst: 'dropbox2:', bytes: 10 * G, purged: 1 });
  const f3 = insTv('copy', 8102, 3, { item: tvItem(8102, 3), kind: 'dir', tag: '', bytes: 30 * G }, { next: 0 });
  W.copyJobs = [5411]; W.job[5411] = { finished: false, success: false, bytes: 1, total: 9 };
  await tick();
  ok(row(f3).d.dst === 'dropbox2:' && calls('copy').some(b => b.item === tvItem(8102, 3) && b.dst === 'dropbox2:'),
     '3.3：同一部剧有季落在备用里 → 新来的季跟过去（主的装得下也不分开）', row(f3).d);

  /* 同一部剧有季在备用里、备用装不下新来的 → 等着，不分开放到主的 */
  await setup(undefined, sp(500, 25));
  insTv('release', 8103, 1, { item: tvItem(8103, 1), kind: 'dir', tag: '', dst: 'dropbox2:', bytes: 10 * G, purged: 1 });
  const w2 = insTv('copy', 8103, 2, { item: tvItem(8103, 2), kind: 'dir', tag: '', bytes: 30 * G }, { next: 0 });
  const tfW = W.tf.length;
  await tick();
  ok(!row(w2).d.dst && /还没合并/.test(row(w2).note) && !W.tf.slice(tfW).some(([o, b]) => o === 'copy' && b.item === tvItem(8103, 2)),
     '3.3：同一部剧有季在备用里、备用装不下 → 等着（不分开放）', { d: row(w2).d, note: row(w2).note });

  /* 整组换：第一季在往主的传（作业在跑），新来的第二季 50 GB 主的装不下 → 第二季去备用，第一季停掉、整个文件夹跟过去，旧的那半份记下等删 */
  await setup(undefined, sp(40, 500));
  const g1 = insTv('copy', 8104, 1, { item: tvItem(8104, 1), kind: 'dir', tag: '', dst: 'dropbox:', dstAt: Date.now() - 600000, bytes: 10 * G, job: 5421,
                                       cstart: Date.now() - 600000, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[5421] = { finished: false, success: false, bytes: 5 * G, total: 10 * G };
  const g2 = insTv('copy', 8104, 2, { item: tvItem(8104, 2), kind: 'dir', tag: '', bytes: 50 * G }, { next: 0 });
  W.copyJobs = [5422, 5423]; W.job[5422] = { finished: false, success: false, bytes: 1, total: 9 }; W.job[5423] = { finished: false, success: false, bytes: 1, total: 9 };
  await tick(); due(g1); await tick();
  ok(row(g2).d.dst === 'dropbox2:' && row(g1).d.dst === 'dropbox2:' && (row(g1).d.drops || []).join() === 'dropbox:' && W.stopped.includes(5421),
     '3.3：主的装不下新来的季 → 整部剧换到备用：在传的那季停掉、整个文件夹重传，旧的那半份记下', { g1: row(g1).d, g2: row(g2).d, stopped: W.stopped });

  /* 传到一半主的满了（insufficient_space）：换到备用（不算出错次数）→ 整个传过去 → 核对一致 → 删旧的那半份；state.spare 列着；合并完成 */
  await setup(undefined, sp(100, 500));
  const FN = 'Fill.[auto-m77-r1].mkv';
  const e1 = ins('copy', { item: FN, kind: 'file', tag: '', dst: 'dropbox:', dstAt: Date.now() - 600000, bytes: 10 * G, job: 5431,
                           cstart: Date.now() - 600000, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[5431] = { finished: true, success: false, bytes: 5 * G, total: 10 * G, error: 'upload failed: path/insufficient_space/..' };
  W.copyJobs = [5432]; W.job[5432] = { finished: true, success: true, bytes: 10 * G, total: 10 * G };
  await tick();
  ok(row(e1).d.dst === 'dropbox2:' && (row(e1).d.drops || []).join() === 'dropbox:' && !row(e1).d.ctries && row(e1).stage === 'copy',
     '3.3：传到一半主的满了 → 整个换到备用（不算出错次数），旧的那半份记下', row(e1).d);
  due(e1); await tick();
  ok(calls('copy').some(b => b.item === FN && b.dst === 'dropbox2:'), '3.3：整个重新传到备用', calls('copy').filter(b => b.item === FN));
  W.verifyOK = true;
  for (let i = 0; i < 4 && !['release', 'done'].includes(row(e1).stage); i++){ due(e1); await tick(); }
  ok(W.drops.some(b => b.item === FN && b.dst === 'dropbox:') && !row(e1).d.drops && ['release', 'done'].includes(row(e1).stage),
     '3.3：新的核对一致以后删掉旧的那个上传过的那份', { drops: W.drops, stage: row(e1).stage, d: row(e1).d });
  const [, sp1] = await call('GET', '/admin/api/state', { admin: true });
  ok(sp1.spare.length === 1 && sp1.spare[0].remote === 'dropbox2:' && sp1.spare[0].landed === 1 && sp1.spare[0].items[0].item === FN,
     '3.3：state.spare：落在备用里、还没合并的', sp1.spare);
  W.exists.add(FN);
  let [st5, m5] = await call('POST', '/admin/api/spare', { admin: true, body: { act: 'merged' } });
  ok(st5 === 200 && m5.merged === 0 && m5.still.length === 1 && m5.still[0].remote === 'dropbox2:' && calls('exists').some(b => b.dst === 'dropbox2:'),
     '3.3：合并完成：还在备用的 /auto 里 → 不记，回给控制台', m5);
  W.exists.delete(FN);
  [st5, m5] = await call('POST', '/admin/api/spare', { admin: true, body: { act: 'merged' } });
  ok(st5 === 200 && m5.merged === 1 && m5.left === 0, '3.3：挪走了 → 记合并完成', m5);
  const [, sp2] = await call('GET', '/admin/api/state', { admin: true });
  ok(!sp2.spare.some(x => x.landed), '3.3：合并完成以后 spare 里没有了', sp2.spare);

  /* 批量传到一半主的满了：没传完的那部整个换到备用（不在主的原地补传），传完的留在主的 */
  await setup(undefined, sp(100, 500));
  const bf = readyN(2, 'BFull');
  W.batchJobs = [5441]; W.job[5441] = { finished: false, success: false, bytes: 1, total: 20 * G };
  await tick();
  W.job[5441] = { finished: true, success: false, bytes: 15 * G, total: 20 * G, error: 'upload failed: path/insufficient_space/..' };
  W.vbad.set('BFull1.mkv', 9);
  for (let i = 0; i < 4 && row(bf[1]).d.dst !== 'dropbox2:'; i++){ due(...bf); await tick(); }
  ok(W.batchCalls[0].dst === 'dropbox:' && row(bf[1]).d.dst === 'dropbox2:' && (row(bf[1]).d.drops || []).join() === 'dropbox:' && row(bf[0]).d.dst === 'dropbox:',
     '3.3：批量传到一半主的满了：没传完的那部整个换到备用，传完的留在主的', { b0: row(bf[0]), b1: row(bf[1]) });
  W.vbad.clear(); W.verifyOK = true;

  reset26(); W.caps = ['sub', 'batch']; W.dsts = null; W.space = null; W.copyJobs = [];
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  await call('POST', '/admin/api/cfg', { admin: true, body: { batchMin: 16, batchWait: 30 } });
}

/* ══ 3.3.1 PikPak 要人机验证（captcha_invalid / unauthenticated）：等着、不算出错次数，state.pkVerify；原生接口下载成功就清掉 ══ */
{
  reset26(); W.copyJobs = [];
  const t0 = Date.now();
  const id = Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
    VALUES ('tv', 9301, 1, 'PkV', '["u_alice00001"]', 'copy', '', ?, ?, ?, ?, 0, 0, 0)`)
    .run(JSON.stringify({ item: 'PkV.S01.[auto-tv9301s1-r1]', kind: 'dir', tag: '', fromPk: 1, vtries: 1, job: 6101, cstart: t0 - 600000, cb: 1, cbAt: t0 }), t0, t0, t0 - 60000).lastInsertRowid);
  W.job[6101] = { finished: true, success: false, bytes: 0, total: 9, error: 'failed to open source object: can\'t download: Error "captcha_invalid" (9): Verification code is invalid' };
  await tick();
  const rowP = () => { const x = env.DB.db.prepare('SELECT stage, note, next, data FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const [, sv] = await call('GET', '/admin/api/state', { admin: true });
  ok(rowP().stage === 'copy' && /人机验证/.test(rowP().note) && !rowP().d.ctries && rowP().next > Date.now() + 25 * 60000 && sv.pkVerify && /captcha_invalid/.test(sv.pkVerify.err),
     '3.3.1：PikPak 要人机验证 → 30 分钟后再试、不算出错次数，state.pkVerify 写着', { r: rowP(), pkVerify: sv.pkVerify });
  env.DB.db.exec('UPDATE tj_req SET next = 0 WHERE id = ' + id);
  advance(28 * 60000);                                             // 3.3.3：被拦以后 30 分钟内走原生接口的都不开
  W.copyJobs = [6102]; W.job[6102] = { finished: true, success: true, bytes: 9, total: 9 };
  await tick();
  env.DB.db.exec('UPDATE tj_req SET next = 0 WHERE id = ' + id);
  await tick();
  const [, sv2] = await call('GET', '/admin/api/state', { admin: true });
  ok(!sv2.pkVerify && ['verify', 'purge', 'release', 'done'].includes(rowP().stage), '3.3.1：原生接口下载成功一次 → 记号清掉', { stage: rowP().stage, pkVerify: sv2.pkVerify });
  env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + id);
}

/* ── 3.3.2：批量改从 PikPak 原生接口读（WebDAV 网关传大文件太慢）：停掉作业、下一轮带 from: pikpak + sizeOnly 重开 ── */
{
  W.caps = [...new Set([...(W.caps || []), 'batch'])]; W.nofilter = false;
  const t0 = Date.now();
  const bid = Number(env.DB.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[]', ?, ?, ?)")
    .run(JSON.stringify({ job: 7777, started: t0, total: 2e9 }), t0, t0).lastInsertRowid);
  W.job[7777] = { finished: false, success: false, bytes: 1e9, total: 2e9, speed: 1e5, transfers: 0, totalTransfers: 1 };
  W.batchRun[String(bid)] = 7777;
  const rid = Number(env.DB.db.prepare("INSERT INTO tj_req (src, tmdb, season, title, stage, data, created, updated, next, bat) VALUES ('movie', 990001, 0, 'Native Test', 'copy', ?, ?, ?, ?, ?)")
    .run(JSON.stringify({ batch: bid, item: 'Native.Test.2020.REMUX [auto-m990001-r1].mkv', kind: 'file' }), t0, t0, t0 + 3600e3, bid).lastInsertRowid);
  const stop0 = (W.stopped || []).length;
  const [s1, j1] = await call('POST', '/admin/api/batch', { admin: true, body: { id: bid, act: 'native' } });
  const bd = JSON.parse(env.DB.db.prepare('SELECT data FROM tj_batch WHERE id = ?').get(bid).data);
  ok(s1 === 200 && j1.from === 'pikpak' && j1.stopped === 7777 && bd.from === 'pikpak' && !bd.job && (W.stopped || []).slice(stop0).includes(7777),
     '3.3.2：批量改从 PikPak 原生接口读 → 停掉正在跑的作业、记下来源', { s1, j1, bd });
  const [, sv] = await call('GET', '/admin/api/state', { admin: true });
  ok((sv.batches || []).some(x => x.id === bid && x.from === 'pikpak'), '3.3.2：state 里这一批写着从原生接口读', (sv.batches || []).map(x => [x.id, x.from]));
  W.job[7777].finished = true;                                     // 传输那头 job/stop 以后作业就结束了
  const calls0 = W.batchCalls.length;
  await tick();
  const nc = W.batchCalls.slice(calls0).find(x => x.key === String(bid));
  ok(nc && nc.from === 'pikpak' && nc.sizeOnly === 1, '3.3.2：下一轮重开，batch-copy 带 from: pikpak、sizeOnly（已经传完的按大小认，不重传）', nc);
  const [s2] = await call('POST', '/admin/api/batch', { admin: true, body: { id: bid, act: 'nope' } });
  const [s3] = await call('POST', '/admin/api/batch', { admin: true, body: { id: 987654, act: 'native' } });
  ok(s2 === 400 && s3 === 404, '3.3.2：不认得的操作回 400、没有这一批回 404', { s2, s3 });
  env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + rid); env.DB.db.exec('DELETE FROM tj_batch WHERE id = ' + bid);
}

/* ══ 3.3.3 批量收尾、PikPak 人机验证时不再把并行路数占满（线上：批量 #21 只剩 1 个 33 GB 的文件 0.1 MB/s，22 部等着开下一批） ══ */
{
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 9330 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, t - 60000, extra.next ?? t + 3600e3, 0, extra.bat ?? 0).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data, next FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const brow = (id) => { const x = env.DB.db.prepare('SELECT * FROM tj_batch WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  /* 一批在传：作业里只剩 1 个文件（totalTransfers 1、transfers 0），xf 16；jobAt = 作业开了多久 */
  const runBatch = (job, d, live, n = 3) => {
    const t = Date.now();
    const id = Number(env.DB.db.prepare('INSERT INTO tj_batch (stage, items, data, created, updated) VALUES (?, ?, ?, ?, ?)')
      .run('copy', '[]', JSON.stringify({ job, xf: 16, started: t - 3600e3, cbAt: t, cb: 1, total: 300e9, ...d }), t, t).lastInsertRowid);
    W.job[job] = { finished: false, success: false, bytes: 1e8, total: 33e9, totalTransfers: 1, transfers: 0, ...live };
    W.batchRun[String(id)] = job;
    const mem = [];
    for (let i = 0; i < n; i++) mem.push(ins('copy', { item: 'T' + id + '-' + i + '.mkv', kind: 'file', tag: '', batch: id }, { bat: id, next: Date.now() + 15 * 60000 }));
    env.DB.db.prepare('UPDATE tj_batch SET items = ? WHERE id = ?').run(JSON.stringify(mem.map(rid => ({ rid }))), id);
    return { id, mem };
  };
  const readyN = (n, p) => Array.from({ length: n }, (_, i) => ins('ready', { item: p + i + '.mkv', kind: 'file', tag: '' }));
  const setup = async () => {
    reset26(); W.caps = ['sub', 'batch']; W.copyJobs = []; W.hook = null; W.nofilter = false;
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:verify'");
    await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 4, xfers: 16, tagNames: true, autoReady: true } });
    await call('POST', '/admin/api/links', { admin: true, body: {} });
  };

  /* 作业刚开（列表可能还没列完）：只剩 1 个也照旧按 xf 算，不接力 */
  await setup();
  runBatch(9401, { jobAt: Date.now() }, { speed: 50e6 });
  readyN(2, 'Fresh');
  W.batchJobs = [9402];
  await tick();
  ok(W.batchCalls.length === 0, '3.3.3：作业刚开、只剩 1 个文件：照旧按 16 路算，不接力（列表可能还没列完）', W.batchCalls);

  /* 作业开了 5 分钟以上、只剩 1 个文件、一个都还没传完：按 1 路算 → 空出 15 路，下一批接着开 */
  await setup();
  const A = runBatch(9411, { jobAt: Date.now() - 4 * 60000 }, { speed: 50e6 });
  const rA = readyN(2, 'Settled');
  W.batchJobs = [9412];
  await tick();
  const bA = env.DB.db.prepare("SELECT id FROM tj_batch WHERE ended = 0 AND stage = 'copy' AND id != ?").get(A.id);
  ok(W.batchCalls.length === 1 && W.batchCalls[0].transfers === 15 && bA && rA.every(id => row(id).bat === bA.id) && /只剩 1 个文件在传，空出 15 路/.test(brow(bA.id).d.why),
     '3.3.3：重开的作业只剩 1 个文件、开了 5 分钟以上 → 按 1 路算，下一批接着开（15 路）', { calls: W.batchCalls, b: bA && brow(bA.id).d });

  /* 3.3.3 以前开的作业（没有 jobAt）：第一次问到进度时记下，5 分钟以后一样按剩几个算 */
  await setup();
  const L = runBatch(9421, {}, { speed: 50e6 });
  readyN(2, 'Legacy');
  W.batchJobs = [9422];
  await tick();
  const jl = brow(L.id).d.jobAt;
  ok(W.batchCalls.length === 0 && jl > 0, '3.3.3：老作业没有 jobAt → 第一次问到进度时记下（这一轮照旧不接力）', { calls: W.batchCalls.length, jobAt: jl });
  advance(4 * 60000);
  await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].transfers === 15, '3.3.3：记下 5 分钟以后 → 按剩几个算，接着开下一批', W.batchCalls);

  /* 拖尾：只剩 1 个文件、0.1 MB/s 还要 90 小时 → 记下开始慢的时候；连着 30 分钟 → 停掉作业，成员去核对（传完的先上线，没传完的单个补传） */
  await setup();
  const T = runBatch(9431, { jobAt: Date.now() - 10 * 60000 }, { speed: 1e5 });
  W.batchJobs = [];
  const st0 = (W.stopped || []).length;
  await tick();
  const s1 = brow(T.id).d.slowAt;
  ok(s1 > 0 && !(W.stopped || []).slice(st0).includes(9431) && brow(T.id).stage === 'copy', '3.3.3 拖尾：只剩 1 个文件、按这会儿的速度要 90 小时 → 先记下，不马上拆', brow(T.id).d);
  advance(31 * 60000);
  W.job[9431].bytes = 3e8;
  await tick();
  const tb = brow(T.id);
  ok((W.stopped || []).slice(st0).includes(9431) && tb.stage !== 'copy' && T.mem.every(id => row(id).stage === 'verify' && !row(id).d.batch),
     '3.3.3 拖尾：连着 30 分钟都这么慢 → 停掉作业，这一批照常核对（传完的先上线，没传完的单个补传）', { stage: tb.stage, d: tb.d, mem: T.mem.map(row).map(x => x.stage) });
  const lg = env.DB.db.prepare("SELECT msg FROM tj_log WHERE msg LIKE ? ORDER BY id DESC LIMIT 1").get('批量 #' + T.id + ' 只剩 1 个文件在传%');
  ok(lg && /0\.1 MB\/s 还要约 \d+ 小时/.test(lg.msg), '3.3.3 拖尾：日志写清楚剩几个、多快、还要多久', lg);

  /* 不拆：速度正常（50 MB/s，11 分钟传完）；这一批就这一部（拆出去也一样慢） */
  await setup();
  const N1 = runBatch(9441, { jobAt: Date.now() - 10 * 60000 }, { speed: 50e6 });
  const N2 = runBatch(9442, { jobAt: Date.now() - 10 * 60000 }, { speed: 1e5 }, 1);
  W.batchJobs = [];
  env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('pk:slow', ?, 0)").run(JSON.stringify({ other: Date.now() }));      // 只看这两条：3.5.2 的先不判
  await tick(); advance(31 * 60000); W.job[9441].bytes = 2e9; W.job[9442].bytes = 2e8; await tick();
  ok(brow(N1.id).stage === 'copy' && brow(N2.id).stage === 'copy' && !brow(N1.id).d.slowAt && brow(N1.id).d.job === 9441 && brow(N2.id).d.flip > 0,      // 3.4.1：就这一部的不拆，但太慢会换一次来源
     '3.3.3 拖尾：速度正常的、这一批就这一部的 → 不拆', { n1: brow(N1.id).d, n2: brow(N2.id).d });

  /* PikPak 要人机验证：走原生接口的补传——被拦以后 30 分钟内都不开；之后一次只放一部去试；试过了（成功）其他的接着开 */
  await setup();
  env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('pk:verify', ?, 0)").run(JSON.stringify({ at: Date.now() - 5 * 60000, err: 'captcha_invalid', rid: 1 }));
  const nat = [ins('copy', { item: 'Nat.A', kind: 'dir', tag: '', fromPk: 1, vtries: 1, webTried: 1 }, { next: 0 }), ins('copy', { item: 'Nat.B', kind: 'dir', tag: '', fromPk: 1, vtries: 1, webTried: 1 }, { next: 0 })];
  const web = ins('copy', { item: 'Web.C', kind: 'dir', tag: '', vtries: 1 }, { next: 0 });
  W.copyJobs = [9451, 9452, 9453];
  W.job[9451] = W.job[9452] = W.job[9453] = { finished: false, success: false, bytes: 0, total: 9 };
  const tf0 = W.tf.length;
  await tick();
  const cp = () => W.tf.slice(tf0).filter(([op]) => op === 'copy').map(([, b]) => b.item);
  ok(cp().join() === 'Web.C' && nat.every(id => !row(id).d.job && /分钟后先让一部去试/.test(row(id).note)),
     '3.3.3：PikPak 被拦 5 分钟：走原生接口的补传都不开（不占路数），走 WebDAV 的照开', { copies: cp(), notes: nat.map(id => row(id).note) });
  advance(26 * 60000);
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id IN (?, ?)').run(...nat);
  await tick();
  const started = nat.filter(id => row(id).d.job);
  const other = nat.find(id => !row(id).d.job);
  ok(started.length === 1 && cp().length === 2 && /正在让另一部去试/.test(row(other).note), '3.3.3：被拦 31 分钟：只放一部去试，另一部等着', { copies: cp(), note: row(other).note });
  W.job[row(started[0]).d.job] = { finished: true, success: true, bytes: 9, total: 9 };
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id IN (?, ?)').run(...nat);
  await tick();
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(other);
  await tick();
  ok(!env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'pk:verify'").get()?.v?.includes('captcha') && row(other).d.job > 0,
     '3.3.3：试的那一部过了（原生接口下载成功）→ 记号清掉，另一部接着开', { other: row(other) });
  env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_batch');
  W.batchJobs = []; W.copyJobs = [];
}

/* ══ 3.3.4 原生接口在等人机验证：只能走原生接口的补传先改走 WebDAV 试一次；人机验证的报错不再记成 404 ══ */
{
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 9460 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, t - 60000, extra.next ?? t + 3600e3, 0, extra.bat ?? 0).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data, next FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  reset26(); W.caps = ['sub', 'batch']; W.copyJobs = []; W.hook = null; W.nofilter = false;
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 4, xfers: 16 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });

  /* 批量作业因为人机验证出错（也带 failed to open source object）：成员去核对，不记 404 */
  const t0 = Date.now();
  const bid = Number(env.DB.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[]', ?, ?, ?)")
    .run(JSON.stringify({ job: 9471, started: t0, cbAt: t0, cb: 1, total: 9e9, jobAt: t0 }), t0, t0).lastInsertRowid);
  W.batchRun[String(bid)] = 9471;
  const m = ins('copy', { item: 'Cap.Movie.[auto-m9471-r1].mkv', kind: 'file', tag: '', batch: bid }, { bat: bid, next: t0 + 3600e3 });
  W.job[9471] = { finished: true, success: false, bytes: 1, total: 9e9, error: 'failed to open source object: can\'t download: Error "captcha_invalid" (9): Verification code is invalid' };
  await tick();
  ok(row(m).stage === 'verify' && !row(m).d.b404, '3.3.4：批量作业因为人机验证出错 → 成员照常核对，不记成 WebDAV 404（补传不会被困在原生接口上）', row(m).d);
  W.job[9472] = { finished: true, success: false, bytes: 1, total: 9e9, error: 'failed to open source object: Not Found: 404 Not Found' };

  /* 只能走原生接口的补传（b404）：原生接口在等人机验证、还没试过 WebDAV → 先走 WebDAV（按大小认），记下试过了 */
  env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('pk:verify', ?, 0)").run(JSON.stringify({ at: Date.now() - 5 * 60000, err: 'captcha_invalid', rid: 1 }));
  const r = ins('copy', { item: 'B404.Show.S01', kind: 'dir', tag: '', fromPk: 1, b404: 1, vtries: 1 }, { next: 0 });
  W.copyJobs = [9481];
  W.job[9481] = { finished: false, success: false, bytes: 0, total: 9 };
  const tf0 = W.tf.length;
  await tick();
  const c1 = W.tf.slice(tf0).find(([op, b]) => op === 'copy' && b.item === 'B404.Show.S01');
  ok(c1 && c1[1].from === undefined && c1[1].sizeOnly === 1 && row(r).d.webTried === 1 && !row(r).d.fromPk && row(r).d.job === 9481,
     '3.3.4：原生接口在等人机验证 → 只能走原生的补传先改走 WebDAV 试一次（sizeOnly，已经传过去的不重传）', { call: c1 && c1[1], d: row(r).d });
  /* WebDAV 也打不开来源 → 回原生接口排队（不算出错次数）；下一轮照人机验证的规矩等着 */
  W.job[9481] = { finished: true, success: false, bytes: 0, total: 9, error: 'failed to open source object: Not Found: 404 Not Found' };
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(r);
  await tick();
  ok(row(r).d.fromPk === 1 && !row(r).d.ctries && !row(r).d.job, '3.3.4：WebDAV 也打不开 → 回原生接口排队，不算出错次数', row(r).d);
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(r);
  const tf1 = W.tf.length;
  await tick();
  ok(!W.tf.slice(tf1).some(([op]) => op === 'copy') && /人机验证/.test(row(r).note) && !row(r).d.job, '3.3.4：试过 WebDAV 的不再来回切，等原生接口', row(r).note);
  /* 3.3.5：原生接口在等人机验证，走原生接口的补传 15 分钟一个字节都没有 → 停掉；下一轮先走一次 WebDAV */
  env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('pk:verify', ?, 0)").run(JSON.stringify({ at: Date.now() - 40 * 60000, err: 'captcha_invalid', rid: 1 }));
  const st = ins('copy', { item: 'Stuck.Native.S01', kind: 'dir', tag: '', fromPk: 1, b404: 1, vtries: 1, job: 9491, cstart: Date.now() - 20 * 60000, cb: 0, cbAt: Date.now() - 20 * 60000 }, { next: 0 });
  W.job[9491] = { finished: false, success: false, bytes: 0, total: 9 };
  const sp0 = (W.stopped || []).length;
  await tick();
  const pkv = JSON.parse(env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'pk:verify'").get().v);
  ok((W.stopped || []).slice(sp0).includes(9491) && !row(st).d.job && Date.now() - pkv.at < 5 * 60000,
     '3.3.5 / 3.3.6：去试原生接口的那一部 15 分钟没有一个字节 → 停掉，被拦的时间记成现在', { d: row(st).d, pkv });
  W.copyJobs = [9492]; W.job[9492] = { finished: false, success: false, bytes: 0, total: 9 };
  const tf2 = W.tf.length;
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(st);
  await tick();
  const c2 = W.tf.slice(tf2).find(([op, b]) => op === 'copy' && b.item === 'Stuck.Native.S01');
  ok(c2 && c2[1].from === undefined && row(st).d.webTried === 1, '3.3.5：停掉以后下一轮先走一次 WebDAV', { call: c2 && c2[1], d: row(st).d });
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:verify'");
  env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_batch');
  W.batchJobs = []; W.copyJobs = [];
}

/* ══ 3.3.7 单个传输在传 / 排队时开批看共用预算；等人机验证的补传不算排队 ══ */
{
  reset26(); W.caps = ['sub', 'batch']; W.copyJobs = []; W.hook = null; W.nofilter = false; W.batchJobs = [9501];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 4, xfers: 16 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const t0 = Date.now();
  const ins = (stage, data, next) => Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, 0, 0)`).run(9500 + Math.floor(Math.random() * 1e6), stage, JSON.stringify(data), t0, t0, t0 - 60000, next).lastInsertRowid);
  const ready = [ins('ready', { item: 'G0.mkv', kind: 'file', tag: '' }, t0 + 3600e3), ins('ready', { item: 'G1.mkv', kind: 'file', tag: '' }, t0 + 3600e3)];
  // 一部走原生接口的补传在等人机验证（5 分钟后再看）：以前算「排队的单个传输」，挡着开批
  ins('copy', { item: 'Wait.Native.S01', kind: 'dir', tag: '', fromPk: 1, webTried: 1, vtries: 1, wait: 'pkverify' }, t0 + 5 * 60000);
  const calls0 = W.batchCalls.length;
  await tick();
  const row = (id) => env.DB.db.prepare('SELECT stage, bat FROM tj_req WHERE id = ?').get(id);
  ok(W.batchCalls.length === calls0 + 1 && ready.every(id => row(id).stage === 'copy' && row(id).bat > 0),
     '3.3.7：在等人机验证的补传不算「排队的单个传输」，不挡开批', { calls: W.batchCalls.slice(calls0), rows: ready.map(row) });
  env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_batch');
  W.batchJobs = []; W.copyJobs = [];
}

/* ══ 3.3.10 名字开头只剩标点（传输 919 以前「许愿吧，精灵」改出来是「，.2160p…」）、还在等待凑批：用中文名补上标题、剧集补 Sxx ══ */
{
  reset26(); W.caps = ['sub', 'batch']; W.copyJobs = []; W.hook = null; W.batchJobs = [];
  await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 16, batchMax: 16, batchWait: 600 } });
  await call('POST', '/admin/api/links', { admin: true, body: {} });
  const bad = '，.2160p.DV.[Full-13][CN-HK-EN]-Cuven®.[auto-tv9701s1-r1]';
  W.files.set('hf1', { id: 'hf1', name: bad, kind: 'drive#folder', parent_id: 'AUTO', size: '10', phase: 'PHASE_TYPE_COMPLETE', trashed: false });
  const t0 = Date.now();
  const id = Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
    VALUES ('tv', 9701, 1, '许愿吧，精灵', '["u_alice00001"]', 'ready', '', ?, ?, ?, ?, 0, 0, 0)`)
    .run(JSON.stringify({ item: bad, kind: 'dir', tag: '[auto-tv9701s1-r1]', file: 'hf1' }), t0, t0, t0).lastInsertRowid);
  W.renames = [];
  await tick();
  const d = JSON.parse(env.DB.db.prepare('SELECT data FROM tj_req WHERE id = ?').get(id).data);
  const want = '许愿吧，精灵.S01.2160p.DV.[Full-13][CN-HK-EN]-Cuven®.[auto-tv9701s1-r1]';
  ok(W.files.get('hf1').name === want && d.item === want && d.headFix === 1 && W.renames.length === 1,
     '3.3.10：名字开头只剩「，」、还在等待凑批 → 用中文名补上标题、剧集补 S01，PikPak 上改一次名', { item: d.item, renames: W.renames });
  const bc = W.batchCalls.find(x => (x.items || []).some(i => i.item === want));
  ok(!W.batchCalls.length || bc, '3.3.10：同一轮就开批的：开批用的是改好的名字', W.batchCalls);
  env.DB.db.exec('UPDATE tj_req SET next = 0 WHERE id = ' + id);
  await tick();
  ok(W.renames.length === 1, '3.3.10：只改一次', W.renames);
  env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + id); W.files.delete('hf1');
}

/* ══ 3.3.11 「要人机验证」自己探原生接口（传输 920 的 pikpak-probe）；PikPak 限速的文件歇一阵再换来源传 ══ */
{
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = 9800 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES ('movie', ?, 0, 'x', '["u_alice00001"]', ?, '', ?, ?, ?, ?, ?, ?, ?)`)
      .run(tmdb, stage, JSON.stringify(data), t, t, t - 60000, extra.next ?? t + 3600e3, 0, extra.bat ?? 0).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data, next FROM tj_req WHERE id = ?').get(id); return { ...x, d: JSON.parse(x.data) }; };
  const pkv = () => { const x = env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'pk:verify'").get(); try { return x && JSON.parse(x.v); } catch { return null; } };
  const setPkv = (v) => env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('pk:verify', ?, 0)").run(JSON.stringify(v));
  const probes = (from) => W.tf.slice(from).filter(([op]) => op === 'pikpak-probe').map(([, b]) => b);
  const setup = async (caps = ['sub', 'batch', 'probe']) => {
    reset26(); W.caps = caps; W.copyJobs = []; W.hook = null; W.nofilter = false; W.batchJobs = []; W.probe = null;
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:verify'");
    await call('POST', '/admin/api/cfg', { admin: true, body: { batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 4, xfers: 16 } });
    await call('POST', '/admin/api/links', { admin: true, body: {} });
  };
  /* 一部走 WebDAV 在传的（被拦过、改走了 WebDAV）：没有走原生接口的 */
  const webRow = (job) => {
    W.job[job] = { finished: false, success: false, bytes: 1e9, total: 2e9, speed: 5e6 };
    return ins('copy', { item: 'Probe.Movie.[auto-m9800-r1].mkv', kind: 'file', tag: '', webTried: 1, vtries: 1, job, cstart: Date.now() - 5 * 60000, cb: 1, cbAt: Date.now() });
  };

  /* 记号挂了 1 小时、没有走原生接口的在传 → 自己探一次：读到了 → 清掉，日志写清楚 */
  await setup();
  setPkv({ at: Date.now() - 60 * 60000, err: 'captcha_invalid', rid: 1 });
  const w1 = webRow(9801);
  let tf0 = W.tf.length;
  await tick();
  const p1 = probes(tf0);
  const lg1 = env.DB.db.prepare("SELECT msg FROM tj_log WHERE msg LIKE 'PikPak 原生接口自检%' ORDER BY id DESC LIMIT 1").get();
  ok(p1.length === 1 && p1[0].item === 'Probe.Movie.[auto-m9800-r1].mkv' && p1[0].kind === 'file' && !pkv() && lg1 && /能下载了（读到 2048 KB）/.test(lg1.msg),
     '3.3.11：「要人机验证」挂了 1 小时、没有走原生接口的在传 → 自己探一次原生接口，读到了就清掉（控制台跟着收）', { p1, pkv: pkv(), lg1 });
  tf0 = W.tf.length;
  await tick();
  ok(probes(tf0).length === 0, '3.3.11：清掉以后不再探', probes(tf0));
  const [, st1] = await call('GET', '/admin/api/state', { admin: true });
  ok(st1.pkVerify === null, '3.3.11：state.pkVerify 跟着没了', st1.pkVerify);

  /* 还拦着 → 被拦的时间记成现在（since 接着用），30 分钟内不再探；过了再探 */
  await setup();
  const since0 = Date.now() - 100 * 60000;
  setPkv({ at: Date.now() - 40 * 60000, since: since0, err: 'captcha_invalid', rid: 1 });
  webRow(9802);
  W.probe = () => ({ ok: 0, verify: 1, error: 'can\'t download: Error "captcha_invalid" (9): Verification code is invalid' });
  tf0 = W.tf.length;
  await tick();
  const v2 = pkv();
  ok(probes(tf0).length === 1 && v2 && Date.now() - v2.at < 5 * 60000 && v2.since === since0 && v2.probeAt === v2.at && /captcha_invalid/.test(v2.err),
     '3.3.11：探了还拦着 → 被拦的时间记成现在，since 接着用（控制台按它算连着被拦了多久）', v2);
  tf0 = W.tf.length;
  await tick(); await tick();
  ok(probes(tf0).length === 0, '3.3.11：还拦着：30 分钟内不再探', probes(tf0).length);
  advance(31 * 60000);
  W.probe = null;
  tf0 = W.tf.length;
  await tick();
  ok(probes(tf0).length === 1 && !pkv(), '3.3.11：过了 30 分钟再探，这次能下载了 → 清掉', { n: probes(tf0).length, pkv: pkv() });

  /* 没探成（VPS 那边出错）：记下探的时间，被拦的时间不动（走原生接口的那一部照旧按 3.3.3 去试） */
  await setup();
  const at3 = Date.now() - 45 * 60000;
  setPkv({ at: at3, err: 'captcha_invalid', rid: 1 });
  webRow(9803);
  W.probe = () => ({ ok: 0, error: '列不出这一项：timeout' });
  await tick();
  const v3 = pkv();
  ok(v3 && v3.at === at3 && v3.probeAt > at3 && /timeout/.test(v3.probeErr), '3.3.11：没探成 → 只记下探的时间，被拦的时间不动', v3);

  /* 有走原生接口的在传：它自己就是在试，不探；传输是老版本（ping 没有 probe）：不探 */
  await setup();
  setPkv({ at: Date.now() - 45 * 60000, err: 'captcha_invalid', rid: 1 });
  W.job[9804] = { finished: false, success: false, bytes: 1e9, total: 2e9, speed: 5e6 };
  ins('copy', { item: 'Native.Try.S01', kind: 'dir', tag: '', fromPk: 1, vtries: 1, job: 9804, cstart: Date.now() - 5 * 60000, cb: 1, cbAt: Date.now() });
  tf0 = W.tf.length;
  await tick();
  ok(probes(tf0).length === 0 && pkv(), '3.3.11：有走原生接口的在传 → 不另外探（它传成功了自己会清）', probes(tf0));
  await setup(['sub', 'batch']);
  setPkv({ at: Date.now() - 45 * 60000, err: 'captcha_invalid', rid: 1 });
  webRow(9805);
  tf0 = W.tf.length;
  await tick();
  ok(probes(tf0).length === 0 && pkv(), '3.3.11：传输是 920 以前的（没有 pikpak-probe）→ 不探，照旧', probes(tf0));

  /* 3.3.1 的被拦：since 记成第一次被拦的时候，连着被拦接着用 */
  await setup();
  const nf = ins('copy', { item: 'Cap.Native.S01', kind: 'dir', tag: '', fromPk: 1, vtries: 1, job: 9806, cstart: Date.now() - 5 * 60000, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9806] = { finished: true, success: false, bytes: 0, total: 9, error: 'failed to open source object: can\'t download: Error "captcha_invalid" (9): Verification code is invalid' };
  await tick();
  const v6 = pkv();
  ok(v6 && v6.since === v6.at && v6.rid === nf && row(nf).d.wait === 'pkverify', '3.3.11：第一次被拦：since = 被拦的时候', v6);

  /* PikPak 限速：单个传输开了 40 分钟，0.1 MB/s，还剩 76 GB → 停掉，歇 4 小时，改走原生接口；不算出错次数 */
  await setup();
  const sl = ins('copy', { item: 'Slow.REMUX.[auto-m9811-r2].mkv', kind: 'file', tag: '', webTried: 1, vtries: 1, job: 9811, cstart: Date.now() - 40 * 60000, cb: 2e8, cbAt: Date.now() }, { next: 0 });
  W.job[9811] = { finished: false, success: false, bytes: 2.4e8, total: 76e9, speed: 1e5 };
  let sp0 = (W.stopped || []).length;
  await tick();
  let d = row(sl).d;
  ok((W.stopped || []).slice(sp0).includes(9811) && !d.job && d.crawl === 1 && d.wait === 'crawl' && d.fromPk === 1 && !d.webTried && !d.ctries
     && Math.abs(d.restUntil - (Date.now() + 4 * 3600e3)) < 5 * 60000 && row(sl).next === d.restUntil && /PikPak 给这个文件限速了（WebDAV 0\.10 MB\/s，照这样还要 \d+(\.\d)? 天）：歇到 \d\d:\d\d 再从原生接口传/.test(row(sl).note),
     '3.3.11：单个传输 0.1 MB/s、还剩 76 GB（要 8 天）→ 停掉，歇 4 小时，下一次改走原生接口；不算出错次数', { d, note: row(sl).note });
  const lg7 = env.DB.db.prepare('SELECT msg FROM tj_log WHERE rid = ? ORDER BY id DESC LIMIT 1').get(sl);
  ok(lg7 && /传输太慢（WebDAV 0\.10 MB\/s，还剩 70\.\d\d GB，照这样要 [\d.]+ 天）：PikPak 给这个文件限速了，停掉，第 1 次歇到 \d\d:\d\d，到时候改走原生接口/.test(lg7.msg), '3.3.11：日志写清楚多慢、还剩多少、歇到几点、换哪个来源', lg7);
  /* 歇着：到点前叫醒也不传（面板「立即」除外） */
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(sl);
  tf0 = W.tf.length;
  await tick();
  ok(!W.tf.slice(tf0).some(([op, b]) => op === 'copy' && b.item === 'Slow.REMUX.[auto-m9811-r2].mkv') && row(sl).d.restUntil === d.restUntil && !row(sl).d.job,
     '3.3.11：歇着的不到点不传（不占路数）', row(sl).d);
  /* 到点：改走原生接口（按大小认） */
  advance(4 * 3600e3);
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(sl);
  W.copyJobs = [9812]; W.job[9812] = { finished: false, success: false, bytes: 0, total: 76e9, speed: 0 };
  tf0 = W.tf.length;
  await tick();
  const c8 = W.tf.slice(tf0).find(([op, b]) => op === 'copy' && b.item === 'Slow.REMUX.[auto-m9811-r2].mkv');
  ok(c8 && c8[1].from === 'pikpak' && c8[1].sizeOnly === 1 && row(sl).d.job === 9812 && !row(sl).d.restUntil && !row(sl).d.wait,
     '3.3.11：歇够了 → 改走原生接口再传（sizeOnly）', { call: c8 && c8[1], d: row(sl).d });
  /* 原生接口也慢：第 2 次歇 8 小时，换回 WebDAV */
  advance(31 * 60000);
  W.job[9812] = { finished: false, success: false, bytes: 6e8, total: 76e9, speed: 3e5 };
  env.DB.db.prepare('UPDATE tj_req SET next = 0 WHERE id = ?').run(sl);
  sp0 = (W.stopped || []).length;
  await tick();
  d = row(sl).d;
  ok((W.stopped || []).slice(sp0).includes(9812) && d.crawl === 2 && !d.fromPk && d.webTried === 1 && Math.abs(d.restUntil - (Date.now() + 8 * 3600e3)) < 5 * 60000,
     '3.3.11：原生接口也慢 → 第 2 次歇 8 小时，换回 WebDAV', d);
  /* 面板「立即」：提前叫醒 */
  W.copyJobs = [9813]; W.job[9813] = { finished: false, success: false, bytes: 0, total: 76e9, speed: 0 };
  await call('POST', '/admin/api/req', { admin: true, body: { id: sl, act: 'now' } });
  tf0 = W.tf.length;
  await tick();
  const c9 = W.tf.slice(tf0).find(([op, b]) => op === 'copy' && b.item === 'Slow.REMUX.[auto-m9811-r2].mkv');
  ok(c9 && c9[1].from === undefined && c9[1].sizeOnly === 1 && row(sl).d.job === 9813, '3.3.11：面板「立即」提前叫醒歇着的，按换好的来源传', { call: c9 && c9[1], d: row(sl).d });

  /* 不停：速度正常的；慢但剩得不多（照这样 8 小时传完）；开了不到 30 分钟的 */
  await setup();
  const fast = ins('copy', { item: 'Fast.mkv', kind: 'file', tag: '', vtries: 1, job: 9821, cstart: Date.now() - 40 * 60000, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9821] = { finished: false, success: false, bytes: 20e9, total: 60e9, speed: 9e6 };
  const small = ins('copy', { item: 'Small.mkv', kind: 'file', tag: '', vtries: 1, job: 9822, cstart: Date.now() - 40 * 60000, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9822] = { finished: false, success: false, bytes: 1e8, total: 3e9, speed: 1e5 };
  const young = ins('copy', { item: 'Young.mkv', kind: 'file', tag: '', vtries: 1, job: 9823, cstart: Date.now() - 20 * 60000, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9823] = { finished: false, success: false, bytes: 1e8, total: 76e9, speed: 1e5 };
  sp0 = (W.stopped || []).length;
  await tick();
  ok(![9821, 9822, 9823].some(j => (W.stopped || []).slice(sp0).includes(j)) && [fast, small, young].every(id => row(id).d.job && !row(id).d.crawl),
     '3.3.11：速度正常的、慢但照这样 12 小时内传完的、开了不到 30 分钟的 → 不停', [fast, small, young].map(id => row(id).d));

  /* 歇着的不算「排队的单个传输」，不挡开批 */
  await setup();
  const t9 = Date.now();
  ins('copy', { item: 'Rest.mkv', kind: 'file', tag: '', vtries: 1, crawl: 1, restUntil: t9 + 5 * 60000, wait: 'crawl', fromPk: 1 }, { next: t9 + 5 * 60000 });
  const rdy = [ins('ready', { item: 'R0.mkv', kind: 'file', tag: '' }), ins('ready', { item: 'R1.mkv', kind: 'file', tag: '' })];
  W.batchJobs = [9831];
  const bc0 = W.batchCalls.length;
  await tick();
  ok(W.batchCalls.length === bc0 + 1 && rdy.every(id => row(id).stage === 'copy' && row(id).bat > 0), '3.3.11：歇着的（限速）不挡开批', { calls: W.batchCalls.slice(bc0), rows: rdy.map(row) });
  env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:verify'");
  env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_batch');
  W.batchJobs = []; W.copyJobs = []; W.probe = null; W.caps = ['sub', 'batch'];
}

/* ══ 3.4 外部的限制不当成自己出错：PikPak 本月下载流量用完、带时间的暂停、Dropbox 配额是硬上限、误判失败的放回去 ══ */
{
  const G = 1073741824, T = 1024 * G, H = 3600e3, M = 60000;
  const OVER = '{"title":"Downstream Traffic 8.67 T has exceeded the limit 4 T","description":"This transfer traffic is much higher than normal usage."}';
  const RC = 'failed to open source object: can\'t download: Error "monthly_download_size_exceeded" (3): ' + OVER;
  let seq = 0;
  const ins = (stage, data, extra = {}) => {
    const t = Date.now(), tmdb = extra.tmdb || 9900 + (seq++);
    return Number(env.DB.db.prepare(`INSERT INTO tj_req (src, tmdb, season, title, users, stage, note, data, created, updated, since, next, bid, bat)
      VALUES (?, ?, 0, 'x', '["u_alice00001"]', ?, ?, ?, ?, ?, ?, ?, 0, ?)`)
      .run('movie', tmdb, stage, extra.note || '', JSON.stringify(data), t, t, extra.since ?? t - 60000, extra.next ?? (stage === 'failed' ? 0 : t + H), extra.bat ?? 0).lastInsertRowid);
  };
  const row = (id) => { const x = env.DB.db.prepare('SELECT stage, bat, note, data, next FROM tj_req WHERE id = ?').get(id); return x && { ...x, d: JSON.parse(x.data) }; };
  const due = (...ids) => env.DB.db.exec('UPDATE tj_req SET next = 0 WHERE id IN (' + ids.join(',') + ')');
  const kv = (k) => { const x = env.DB.db.prepare('SELECT v FROM tj_kv WHERE k = ?').get(k); return x ? JSON.parse(x.v) : null; };
  const setKv = (k, v) => env.DB.db.prepare('INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES (?, ?, 0)').run(k, JSON.stringify(v));
  const state = async () => (await call('GET', '/admin/api/state', { admin: true }))[1];
  const cfg = (body) => call('POST', '/admin/api/cfg', { admin: true, body });
  const copies = (from, name) => W.tf.slice(from).filter(([op, b]) => op === 'copy' && (!name || b.item === name)).map(([, b]) => b);
  const video = (name, parent = 'AUTO', size = 5 * G) => { const id = 'v' + (W.seq++); W.files.set(id, { id, name, kind: 'drive#file', parent_id: parent, size: String(size), phase: 'PHASE_TYPE_COMPLETE', trashed: false }); return id; };
  const setup = async (o = {}) => {
    reset26(); env.DB.db.exec('DELETE FROM tj_log');
    W.caps = ['sub', 'batch', 'dst', 'probe']; W.dsts = o.dsts || ['dropbox:']; W.space = o.space || [{ remote: 'dropbox:', ok: 1, total: 20 * T, used: 1 * T, free: 19 * T }];
    W.copyJobs = []; W.batchJobs = []; W.hook = null; W.over = ''; W.quota = null; W.about = null; W.probe = null; W.verifyOK = true; W.stopped = [];
    await cfg({ pkUser: 'pk@x.com', pkPass: 'pkpass', paused: false, batch: true, batchMin: 2, batchMax: 16, batchWait: 600, vpsSlots: 4, xfers: 16, overTraffic: 'hold', copyHold: null, pkSlots: 16, autoReady: true, tagNames: true });
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:rel'");       // 上一段换过账号的话
    await call('POST', '/admin/api/links', { admin: true, body: {} });
  };

  /* 1–3. 清洗：读单个视频的详情报流量用完 → 从列表里找，照样清洗完、加好追踪码；不开批，不算出错 */
  await setup();
  W.over = OVER;
  const junk = pkFolderWith('Movie.Over.2160p', [['Movie.Over.mkv', 9e9], ['ad.txt', 1]]); W.files.get(junk).phase = 'PHASE_TYPE_COMPLETE';
  const cl = ins('clean', { file: junk, fkind: 'dir', fname: 'Movie.Over.2160p', cur: { tid: 1, t: 'x', mb: 9000 } }, { next: 0 });
  const j2 = pkFolderWith('Movie.Mid.2160p', []); W.files.get(j2).phase = 'PHASE_TYPE_COMPLETE';
  const cl2 = ins('clean', { file: video('Movie.Mid.mkv'), junk: j2, fkind: 'dir', fname: 'Movie.Mid.2160p', errs: 7, errSince: 1, cur: { tid: 2, t: 'y', mb: 5000 } }, { next: 0 });
  await tick(); await tick();
  const t1 = W.tf.length;
  due(cl, cl2); await tick();
  let a = row(cl), b = row(cl2), st = await state();
  ok([a, b].every(x => x.stage === 'ready' && x.d.wait === 'pktraffic' && !x.d.errs && !x.d.tried && /\[auto-m\d+-r\d+\]\.mkv$/.test(x.d.item)) && W.files.get(junk).trashed && W.files.get(j2).trashed
     && /^PikPak 本月下载流量用完了（8\.67 \/ 4 TB），恢复以后自己接着传$/.test(a.note),
     '3.4：流量用完时清洗照常做完（从列表里找，不取下载链接）：挪、删原文件夹、加追踪码，停在等待凑批；不算出错、不换规格', { a, b });
  ok(W.batchCalls.length === 0 && copies(t1).length === 0 && st.pkTraffic && st.pkTraffic.used === Math.round(8.67 * T) && st.pkTraffic.limit === 4 * T && st.pkTraffic.waiting === 2 && st.pkTraffic.src === 'pikpak'
     && st.pkTraffic.since > 0 && st.pkTraffic.nextAt > Date.now() && st.reqs.filter(r => r.hold === 'pk_traffic').length === 2 && st.pkQuota.src === 'error',
     '3.4：流量用完 → 不开批；state.pkTraffic 写着用了多少、上限、几部在等；请求的 hold = pk_traffic', st.pkTraffic);
  ok(/本月下载流量用完了/.test(st.gate.why || '') || !SMART, '3.4：凑批的说明写着在等流量恢复', st.gate);

  /* 探：没到时间不探；到了还用完 → 间隔变长；恢复 → 清掉、叫醒、开批 */
  const asks = () => W.pkCalls.filter(x => /^GET \/drive\/v1\/files\/v|^GET \/drive\/v1\/files\/f/.test(x)).length;
  let n0 = asks();
  await tick();
  ok(asks() === n0, '3.4：没到时间不探', asks() - n0);
  advance(30 * M); await tick();
  const v1 = kv('pk:traffic');
  ok(asks() === n0 + 1 && v1.n === 1 && v1.nextAt > Date.now() + 50 * M, '3.4：到时间探一次（问一个视频的详情，不花流量）；还用完 → 下一次隔 1 小时', { d: asks() - n0, v1 });
  W.over = '';
  advance(62 * M);
  await tick();
  ok(kv('pk:traffic').off > 0 && (await state()).pkTraffic === null, '3.4：恢复了 → 自己清掉记号', kv('pk:traffic'));
  W.batchJobs = [9901]; W.job[9901] = { finished: false, success: false, bytes: 1, total: 9e9 };
  await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].items.length === 1 && [cl, cl2].filter(id => row(id).stage === 'copy' && row(id).d.batch && !row(id).d.wait).length === 1, '3.4.3：恢复以后先放一部去试', W.batchCalls);

  /* 单个传输报流量用完：不耗次数、不换来源；停着；跨月马上探；rclone 报的恢复前再用 pikpak-probe 确认 */
  await setup();
  const fid = video('Solo.mkv');
  const so = ins('copy', { item: 'Solo.mkv', file: fid, kind: 'file', tag: '', vtries: 1, fromPk: 1, ctries: 1, bytes: 5 * G, job: 9911, cstart: Date.now() - H, cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9911] = { finished: true, success: false, bytes: 0, total: 9, error: RC };
  const f0 = ins('failed', { item: 'Bad.mkv', kind: 'file', tag: '', lastStage: 'copy', code: 'vps', parks: 2, bytes: 5 * G, fromPk: 1, vtries: 1, cur: { tid: 1 } },
                 { since: Date.now() - H, note: '传输失败：failed to open source object: can\'t download: Error "monthly_download_size_excee' });
  const f1 = ins('failed', { item: 'Other.mkv', kind: 'file', tag: '', lastStage: 'copy', code: 'vps' }, { since: Date.now() - 5 * M, note: '传输失败：connection reset' });
  const f2 = ins('failed', { item: 'Logged.mkv', kind: 'file', tag: '', lastStage: 'copy', code: 'verify' }, { since: Date.now() - H, note: '补传 3 次后两端还是对不上' });
  env.DB.db.prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').run(f2, Date.now() - H - 5 * M, '传输出错（第 1 次）：' + RC);
  await tick();
  a = row(so);
  ok(a.stage === 'copy' && a.d.wait === 'pktraffic' && a.d.ctries === 1 && !a.d.parks && a.d.fromPk === 1 && !a.d.job && kv('pk:traffic').src === 'rclone', '3.4：rclone 报流量用完 → 等着，不算出错次数、不换来源', a);
  ok(row(f0).d.code === 'pk_traffic' && row(f1).d.code === 'vps' && row(f2).d.code === 'pk_traffic', '3.4：以前因为它判失败的认出来（note 里有、或者失败前的日志里有）；不相干的不动', [f0, f1, f2].map(i => row(i).d.code));
  ok([f0, f2].every(i => row(i).stage === 'failed'), '3.4：流量还没恢复 → 不放回去');
  due(so); let t0 = W.tf.length; await tick();
  ok(!copies(t0).length && row(so).d.wait === 'pktraffic', '3.4：流量用完时叫醒也不开传输');
  W.probe = () => ({ ok: 0, error: RC });
  setKv('pk:traffic', { ...kv('pk:traffic'), nextAt: 0 }); t0 = W.tf.length;
  await tick();
  ok(kv('pk:traffic').at && !kv('pk:traffic').off && W.tf.slice(t0).some(([op]) => op === 'pikpak-probe'), '3.4：rclone 报的：接口说能下了，pikpak-probe 还报用完 → 没恢复（登的不是同一个账号）', kv('pk:traffic'));
  W.probe = null;
  setKv('pk:traffic', { ...kv('pk:traffic'), n: 4, nextAt: Date.now() + 6 * H, probeAt: Date.now() - 40 * 24 * H });
  W.copyJobs = [9912, 9913, 9914]; for (const j of [9912, 9913, 9914]) W.job[j] = { finished: false, success: false, bytes: 1, total: 9 };
  t0 = W.tf.length;
  await tick();
  ok(kv('pk:traffic').off > 0, '3.4：跨月了 → 不等间隔，马上探；恢复', kv('pk:traffic'));
  await tick(); await tick();
  ok(copies(t0, 'Solo.mkv').length === 1 && row(so).d.job > 0, '3.4：恢复 → 接着传', row(so));
  ok(row(f0).stage === 'copy' && row(f0).d.rev === 1 && !row(f0).d.parks && !row(f0).d.code && row(f2).stage === 'copy' && row(f1).stage === 'failed', '3.4：恢复 → 误判失败的放回去，别的失败不动', [f0, f1, f2].map(row));

  /* 3.4.3 分批放行：1 → 再 5 → 不超过并行数；有人请求的在前、小的先；排着的说清楚前面还有几部；中途又报用完 → 停止放行、间隔接着数 */
  const relRun = async (n) => {
    await setup();
    setKv('pk:traffic', { at: Date.now(), since: Date.now() - 9 * H, used: 8 * T, limit: 4 * T, n: 2, nextAt: Date.now(), probeAt: 0, src: 'pikpak' });
    const ids = Array.from({ length: n }, (_, i) => ins('ready', { item: 'Rel' + i + '.mkv', file: video('Rel' + i + '.mkv'), kind: 'file', tag: '', bytes: (n - i) * G, wait: 'pktraffic' }));
    env.DB.db.exec(`UPDATE tj_req SET users = '["admin"]'`);
    if (n) env.DB.db.prepare(`UPDATE tj_req SET users = '["admin","u_alice00001"]' WHERE id = ?`).run(ids[0]);      // 最大的那部有人等
    W.hook = (u, m, body) => { if (u.pathname !== '/api/link/batch-copy') return null; W.tf.push(['batch-copy', body]); W.batchCalls.push(body); const j = 9000 + W.batchCalls.length; W.job[j] = { finished: false, success: false, bytes: 1, total: 50 * G, speed: 9e6, transfers: 0, totalTransfers: body.items.length }; W.batchRun[body.key] = j; return J({ jobid: j, total: 50 * G, files: body.items.length }); };
    return ids;
  };
  let ids = await relRun(24);
  const inCopy = () => ids.filter(i => row(i).stage === 'copy').length;
  await tick();
  let sr = await state();
  const at = (i) => sr.reqs.find(r => r.id === ids[i]);
  ok(kv('pk:traffic').off && inCopy() === 0 && sr.pkTraffic === null && sr.pkRelease.phase === 'probe' && sr.pkRelease.cap === 1 && sr.pkRelease.waiting === 24 && at(0).release.ahead === 0 && at(23).release.ahead === 1 && at(1).release.ahead === 23
     && at(1).note === 'PikPak 流量恢复了，排队放行：前面还有 23 部' && at(1).wait === 'traffic' && !at(1).hold, '3.4.3：恢复 → 不是一起放：排着，写清楚前面还有几部；有人请求的在前，同样的小的先', { rel: sr.pkRelease, a: at(1) });
  await tick(); await tick(); await tick();
  ok(inCopy() === 1 && W.batchCalls.length === 1 && row(ids[0]).stage === 'copy', '3.4.3：先只放 1 部去试（有人等的那部），没读到东西之前不再放', { n: inCopy() });
  W.job[9001].bytes = 2e8;
  await tick();
  ok(inCopy() === 6 && (await state()).pkRelease.phase === 'few', '3.4.3：读到 100 MB 没再报用完 → 再放 5 部', { n: inCopy(), rel: (await state()).pkRelease });
  await tick();
  ok(inCopy() === 6, '3.4.3：这 5 部还没读到东西 → 不再放', inCopy());
  W.job[9002].bytes = 2e8; W.job[9001] = { finished: true, success: true, bytes: 50 * G, total: 50 * G };      // 同时最多两批：试的那批完了才轮得到第三批
  let peak = 0;
  for (let i = 0; i < 6; i++){ await tick(); peak = Math.max(peak, inCopy()); }
  ok(peak > 6 && peak <= 16, '3.4.3：放开以后在传的不超过并行数（16）', { peak, rel: (await state()).pkRelease });
  for (let i = 0; i < 40 && ids.some(x => !['release', 'done'].includes(row(x).stage)); i++){
    for (const j of Object.values(W.batchRun)) if (W.job[j] && !W.job[j].finished) W.job[j] = { finished: true, success: true, bytes: 50 * G, total: 50 * G };
    env.DB.db.exec("UPDATE tj_req SET next = 0 WHERE stage IN ('verify', 'purge')");
    await tick();
  }
  await tick();
  ok(ids.every(x => row(x).stage === 'done') && !kv('pk:rel') && (await state()).pkRelease === null, '3.4.3：全部传完，放行的记号自己收掉', ids.map(x => row(x).stage));

  ids = await relRun(12);
  await tick(); await tick();
  W.job[9001] = { finished: true, success: false, bytes: 0, total: 9, error: RC };
  W.vbad.set(row(ids[0]).d.item, 9);
  await tick();
  sr = await state();
  ok(sr.pkTraffic && !sr.pkRelease && kv('pk:traffic').n === 3 && kv('pk:traffic').nextAt > Date.now() + 3.5 * H && ids.slice(1).every(i => row(i).stage === 'ready' && row(i).d.wait === 'pktraffic' && /用完了/.test(row(i).note)),
     '3.4.3：试的那部又报用完 → 马上停止放行，剩下的照旧等，间隔接着往上数', { t: kv('pk:traffic'), rows: ids.map(i => row(i).d.wait) });
  W.vbad.clear();
  /* 试的那部一直没动静：每 15 分钟多放一部，不会永远卡在一部上 */
  ids = await relRun(12);
  await tick(); await tick(); advance(32 * M); await tick(); await tick();
  ok(inCopy() >= 2 && inCopy() <= 4, '3.4.3：试的那部一直没动静 → 过一阵多放一部', inCopy());
  /* 单个补传也排队，在等空间的不占名额 */
  await relRun(0);
  const rc1 = ins('copy', { item: 'RC1.mkv', file: video('RC1.mkv'), kind: 'file', tag: '', vtries: 1, bytes: G, wait: 'pktraffic' });
  const rc2 = ins('copy', { item: 'RC2.mkv', file: video('RC2.mkv'), kind: 'file', tag: '', vtries: 1, bytes: 2 * G, wait: 'pktraffic' });
  const rc0 = ins('copy', { item: 'RC0.mkv', file: video('RC0.mkv'), kind: 'file', tag: '', vtries: 1, bytes: G / 2, wait: 'auth' });
  W.copyJobs = [9801, 9802, 9803]; for (const j of W.copyJobs) W.job[j] = { finished: false, success: false, bytes: 1, total: G, speed: 9e6 };
  await tick(); await tick(); await tick();
  ok(row(rc1).d.job === 9801 && !row(rc2).d.job && row(rc2).d.wait === 'release' && !row(rc0).d.job, '3.4.3：单个补传也一部一部放；在等别的事的不占名额', [rc0, rc1, rc2].map(row));
  W.hook = null;

  /* 从头到尾：流量用完 → 换 PikPak 账号 → 旧账号上的分批重推 → 下完、清洗 → 分批放行 → 传完 */
  await relRun(0); await cfg({ pkSlots: 3 });
  setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 4, nextAt: Date.now() + 6 * H, probeAt: Date.now(), src: 'pikpak' });
  setKv('auto:id', { id: 'OLD', name: 'auto' });
  W.over = OVER;
  ids = Array.from({ length: 8 }, (_, i) => { W.versions['movie:' + (9700 + i)] = [{ tid: 700 + i, title: 'V' + i, mb: 5000 }, { tid: 800 + i, title: 'W' + i, mb: 5000 }];
    return ins('ready', { item: 'Sw' + i + '.mkv', file: video('Sw' + i + '.mkv', 'OLD'), kind: 'file', tag: '', dup: 0, bytes: 5 * G, wait: 'pktraffic', cur: { tid: 800 + i, t: 'W' + i, mb: 5000 }, tried: [700 + i] }, { tmdb: 9700 + i }); });
  env.DB.db.exec(`UPDATE tj_req SET users = '["admin"]'`); env.DB.db.prepare(`UPDATE tj_req SET users = '["u_alice00001"]' WHERE id = ?`).run(ids[5]);
  const push0 = W.push.length;
  await cfg({ pkUser: 'spare@x.com', pkPass: 'pkpass' });
  W.over = '';                                                     // 新账号没用完
  sr = await state();
  ok(sr.pkTraffic === null && sr.pkRelease.why === 'acct' && sr.pkRelease.repush === 8 && at(5).release.ahead === 0 && at(0).release.why === 'repush' && !JSON.stringify(kv('pk:rel')).includes('@'), '3.4.3：换账号 → 流量记号作废，旧账号上的排队重推，有人请求的先', { rel: sr.pkRelease, r: at(0) });
  let pkPeak = 0, first = 0, copyPeak1 = 0;
  const vis = [];
  for (let i = 0; i < 90 && ids.some(x => row(x).stage !== 'done'); i++){
    await tick();
    const rs = ids.map(row), dl = rs.filter(r => r.stage === 'download').length, cp = rs.filter(r => r.stage === 'copy' && (r.d.job || r.d.batch)).length;
    pkPeak = Math.max(pkPeak, dl + rs.filter(r => r.stage === 'queued').length);
    const ph = (kv('pk:rel') || {}).phase;
    if (ph === 'probe'){ copyPeak1 = Math.max(copyPeak1, cp); }
    if (cp && !first) first = i + 1;
    vis.push([dl, cp, ph]);
    for (const [id, t] of [...W.tasks]) if (t.phase === 'PHASE_TYPE_RUNNING') finishTask(id);
    if (i % 2) for (const j of Object.values(W.batchRun)) if (W.job[j] && !W.job[j].finished) W.job[j] = { finished: true, success: true, bytes: 5 * G, total: 5 * G };
  }
  const pushed = W.push.slice(push0);
  ok(ids.every(x => row(x).stage === 'done') && pushed.length === 8 && pushed.every(p => p.tid >= 800 && p.parent === 'AUTO') && pushed.slice(0, 3).some(p => p.tid === 805), '3.4.3：换号 → 重推（同一个规格、推进新账号的 /auto、每部只推一次）→ 传完，没人插手', { st: ids.map(x => row(x).stage), pushed, vis });
  ok(pkPeak <= 3 && copyPeak1 === 1 && !kv('pk:rel'), '3.4.3：重推不超过 PikPak 位子；传输先放一部；完了记号收掉', { pkPeak, copyPeak1, rel: kv('pk:rel'), vis });
  W.hook = null; W.job = {}; W.batchRun = {};

  /* 3.4.5：换号时有批量停在等流量、有的在核对：都自己重推；人机验证的记号作废 */
  await relRun(0); await cfg({ overTraffic: 'hold' });
  const mk = (n) => { W.versions['movie:' + n] = [{ tid: n, title: 'M' + n, mb: 5000 }]; return n; };
  const nb = (data) => Number(env.DB.db.prepare("INSERT INTO tj_batch (stage, items, data, created, updated) VALUES ('copy', '[{},{}]', ?, ?, ?)").run(JSON.stringify(data), Date.now(), Date.now()).lastInsertRowid);
  setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 4, nextAt: Date.now() + 6 * H, probeAt: Date.now(), src: 'rclone' });
  setKv('pk:verify', { at: Date.now(), since: Date.now(), err: 'x' });
  const b1 = nb({ wait: 'pktraffic', total: 9 }), b2 = nb({ wait: 'pktraffic', started: Date.now() - H, jobAt: Date.now() - H, total: 9 });
  const mem = [mk(9710), mk(9711), mk(9712), mk(9713)].map((n, i) => ins('copy', { item: 'Mb' + n + '.mkv', file: 'gone' + n, kind: 'file', tag: '', dup: 0, bytes: 5 * G, batch: i < 2 ? b1 : b2, cur: { tid: n, t: 'M', mb: 5000 } }, { tmdb: n, bat: i < 2 ? b1 : b2 }));
  const ve = ins('verify', { item: 'Ve.mkv', file: 'gone', kind: 'file', tag: '', dup: 0, bytes: 5 * G, cstart: 1, cur: { tid: mk(9714), t: 'M', mb: 5000 } }, { tmdb: 9714, next: 0 });
  const hk = W.hook;
  W.hook = (u, m, body) => { const none = (x) => /^(Mb|Ve)/.test(x);
    if (u.pathname === '/api/link/verify' && none(body.item)) return J({ error: 'PikPak 那边没有这个文件了：' + body.item, side: 'src' }, 422);
    if (u.pathname === '/api/link/batch-verify' && body.items.some(x => none(x.item))) return J({ results: Object.fromEntries(body.items.map(x => [x.item, { ok: 0, src: { count: 0, bytes: 0, err: 'object not found' }, dst: { count: 0, bytes: 0 } }])) });
    return hk(u, m, body); };
  const pu = W.push.length;
  await cfg({ pkUser: 'third@x.com', pkPass: 'pkpass' });
  ok(!kv('pk:verify') && !kv('pk:traffic') && kv('pk:rel').phase === 'probe', '3.4.5：保存新账号那一刻：流量、人机验证的记号作废，马上进「先放一部试」', kv('pk:rel'));
  for (let i = 0; i < 8; i++) await tick();
  const five = [...mem, ve];
  ok(five.every(i => ['queued', 'download', 'clean', 'ready', 'copy'].includes(row(i).stage) && !(row(i).d.tried || []).length && !/^(Mb|Ve)/.test(row(i).d.item || '')) && new Set(W.push.slice(pu).map(p => p.tid)).size === 5 && W.push.length === pu + 5 && row(ve).d.redo === 1 && !row(mem[0]).d.errs,
     '3.4.5：停着的批量拆开、核对中的来源没了 → 都重推一次，不算试过、不算出错', five.map(row));
  /* 新账号也用完了：探的时候跳过旧账号上的；一条能问的都没有 → 当恢复，先放一部 */
  await relRun(0);
  const od = ins('ready', { item: 'Od.mkv', file: 'gone', kind: 'file', tag: '', acct: 'deadbeef', wait: 'pktraffic' });
  setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 1, limit: 1, n: 0, nextAt: 0, probeAt: Date.now(), src: 'rclone' });
  t0 = W.tf.length; await tick();
  ok(kv('pk:traffic').off && kv('pk:rel').phase === 'probe' && !W.tf.slice(t0).some(([op]) => op === 'pikpak-probe'), '3.4.5：只剩旧账号上的 → 不拿它们探，直接先放一部试', { t: kv('pk:traffic'), od: row(od) });
  W.hook = null; W.job = {}; W.batchRun = {};

  /* 3.5.3 传输 923–928 拒开时的 code */
  await setup();
  let deny = null;
  const refuse = () => { W.hook = (u, m, body) => deny && /\/api\/link\/(copy|batch-copy)$/.test(u.pathname) ? (W.tf.push([u.pathname.split('/').pop(), body]), J(deny, 422)) : null; };
  refuse();
  const inTen = Date.now() + 12 * M;
  deny = { error: 'PikPak 要人机验证（captcha_invalid）：刚被拦过', code: 'pk_verify', from: 'pikpak', retryAt: inTen };
  const pv = ins('copy', { item: 'PV.mkv', kind: 'file', tag: '', vtries: 1, fromPk: 1, webTried: 1, errs: 7, bytes: G }, { next: 0 });
  await tick();
  const at1 = kv('pk:verify').at;
  ok(row(pv).stage === 'copy' && row(pv).d.wait === 'pkverify' && !row(pv).d.errs && at1 && Math.abs(row(pv).next - inTen) < 4 * M && kv('health').vps.fails === 0, '3.5.3：422 pk_verify → 等到它说的时间，不算出错、不计熔断', row(pv));
  for (let i = 0; i < 6; i++){ deny.retryAt = Date.now() + 5 * M; due(pv); await tick(); }
  ok(kv('pk:verify').at === at1 && !row(pv).d.errs, '3.5.3：已经记着「要人机验证」→ 不再往后推时间（自检轮得到）', kv('pk:verify'));
  await setup(); refuse();
  deny = { error: 'x', code: 'pk_verify', from: 'pikpak', retryAt: Date.now() + 10 * M };
  const pb = [0, 1].map(i => ins('ready', { item: 'PB' + i + '.mkv', kind: 'file', tag: '', bytes: G }));
  await tick(); await tick();
  ok(pb.every(i => row(i).d.batch && /人机验证/.test(row(i).note)) && (await state()).batches[0].wait === 'pkverify', '3.5.3：批量碰上 pk_verify → 不拆，等着', pb.map(row));
  deny = null; W.batchJobs = [9995]; W.job[9995] = { finished: false, success: false, bytes: 1, total: 9 };
  advance(12 * M); await tick();
  const sb = (await state()).batches;
  ok((sb[0] || {}).job === 9995 && !(sb[0] || {}).wait, '3.5.3：过了验证 → 同一批接着开', (await state()).batches);
  await setup(); refuse();
  deny = { error: 'dropbox: 装不下：还要传 20.0 GB，只剩 5.0 GB（insufficient_space），没有开传输', code: 'dst_full', need: 20 * G, free: 5 * G, remote: 'dropbox:' };
  const dl = ins('copy', { item: 'DL.mkv', kind: 'file', tag: '', errs: 3, bytes: 20 * G }, { next: 0 });
  await tick();
  ok(row(dl).stage === 'copy' && row(dl).d.wait === 'space' && !row(dl).d.errs && !row(dl).d.ctries && ((kv('sp:full') || {})['dropbox:'] || {}).free === 5 * G, '3.5.3：422 dst_full → 等空间，不算出错', { r: row(dl), f: kv('sp:full') });
  await setup(); refuse();
  const db1 = [0, 1].map(i => ins('ready', { item: 'DB' + i + '.mkv', kind: 'file', tag: '', bytes: 20 * G }));
  await tick();
  ok(db1.every(i => row(i).stage === 'ready' && !row(i).d.batch && !row(i).bat) && env.DB.db.prepare("SELECT COUNT(*) n FROM tj_log WHERE msg LIKE '批量 #% 没开：%装不下%不算出错次数%'").get().n === 2, '3.5.3：整批装不下 → 退回等待凑批，不拆成单个去撞', db1.map(row));
  deny = null;
  /* 两个 Dropbox，主的 about 回 ok: 0（数字）→ 不往那里传 */
  await setup({ dsts: ['dropbox:', 'dropbox2:'], space: [{ remote: 'dropbox:', ok: 0, error: 'expired_access_token' }, { remote: 'dropbox2:', ok: 1, total: 2000 * G, used: 0, free: 2000 * G }] });
  ins('ready', { item: 'Z0.mkv', kind: 'file', tag: '', bytes: G }); ins('ready', { item: 'Z1.mkv', kind: 'file', tag: '', bytes: G });
  await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].dst === 'dropbox2:', '3.5.3：主的 Dropbox 问不成（ok: 0）→ 放到问得到的那个', W.batchCalls);
  /* overTraffic = webdav，可传输把 WebDAV 换成了原生（回包 from: pikpak）：没有 WebDAV 可走，等着，不一分钟一次地撞 */
  await setup(); await cfg({ overTraffic: 'webdav' });
  setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 0, nextAt: Date.now() + 9 * H, probeAt: Date.now(), src: 'rclone' });
  W.hook = (u, m, body) => u.pathname === '/api/link/copy' ? (W.tf.push(['copy', body]), J({ jobid: 9996, from: 'pikpak' })) : null;
  W.job[9996] = { finished: true, success: false, bytes: 0, total: 9, error: RC };
  const al = ins('copy', { item: 'AL.mkv', kind: 'file', tag: '', vtries: 1, bytes: G }, { next: 0 });
  t0 = W.tf.length; for (let i = 0; i < 8; i++){ due(al); await tick(); }
  ok(copies(t0).length === 1 && row(al).d.wait === 'pktraffic' && !kv('pk:traffic').web && (await state()).pkTraffic.webdav === 0, '3.5.3：要的 WebDAV、实际走的原生（from）→ 不记成 WebDAV 被拦，也不来回撞', { n: copies(t0).length, t: kv('pk:traffic'), r: row(al) });
  W.hook = null;

  /* 3.5.6 关联应用的用量：线上 12-22 的真实结构 */
  await setup();
  const real = (used, limit = T) => { const o = { total_assets: 0, assets: 0, size: 0 }, d = { total_assets: 0, assets: used, size: used };
    return { transfer: { download: o }, base: { download: { total_assets: 4 * T, assets: used } }, apps_summary: { offline: { ...o, total_assets: 10995116277760 }, download: { total_assets: limit, assets: used, size: used }, upload: { ...o, total_assets: 274877906944 }, download_daily: o }, clients: [{ offline: o, download: d, upload: o, sessions: [{ offline: o, download: d, upload: o }] }] }; };
  W.quota = real(9105710118720);
  await tick();
  let qa = (await state()).pkQuota;
  ok(qa.apps && qa.apps.used === 9105710118720 && qa.apps.limit === T && qa.apps.at > 0 && qa.apps.free === true && qa.appsRaw === undefined, '3.5.6：关联应用用了多少 / 上限；超 8 倍没量到慢 → free', qa);
  W.quota = real(T * 1.1); W.quota.clients[0].name = 'rclone'; advance(H); await tick();
  qa = (await state()).pkQuota;
  ok(qa.apps && Math.abs(qa.apps.used - T * 1.1) < 2, '3.5.6：下一次读到新的数就换', qa.apps);
  ok(qa.apps && !qa.apps.free, '3.5.6：不到 1.3 倍没有 free', qa.apps);
  setKv('pk:slow', { obs: [[Date.now(), 'webdav', 'r1#0', 90000]] }); W.quota = real(3 * T); advance(H); await tick();
  ok(!(await state()).pkQuota.apps.free, '3.5.6：超了、这一天里量到过慢 → 不说「没真的限」');
  W.quota = real(3 * T, 0); advance(H); await tick();
  ok((await state()).pkQuota.apps === null, '3.5.6：上限是 0 → 不带');
  W.quota = real(3 * T); advance(H); await tick(); delete W.quota.apps_summary; advance(H); await tick();
  ok((await state()).pkQuota.apps === null && (await state()).pkQuota.src === 'pikpak', '3.5.6：字段没了 → 不带，别的照旧');
  W.quota = real(3 * T); advance(H); await tick();
  const had = (await state()).pkQuota.apps; W.quota = null;
  const q0 = kv('pk:quota'); setKv('pk:quota', { ...q0, apps: { ...q0.apps, at: Date.now() - 32 * 24 * H } });
  ok(had && (await state()).pkQuota.apps === null, '3.5.6：跨月了、还没重新读到 → 当没有', had);
  W.quota = null;

  /* 放回去有节奏、有上限 */
  await setup();
  const many = Array.from({ length: 5 }, (_, i) => ins('failed', { item: 'Many' + i + '.mkv', kind: 'file', tag: '', lastStage: 'verify', code: 'pk_traffic', revc: i === 0 ? { pk_traffic: 5 } : {} }, { since: Date.now() - 2 * H + i }));
  await tick();
  ok(many.filter(i => row(i).stage !== 'failed').length === 2 && row(many[0]).stage === 'failed', '3.4：一次最多放两条；次数用完的不再放', many.map(i => row(i).stage));

  /* overTraffic = webdav：走 WebDAV 的照传，走原生接口的先改走 WebDAV */
  await setup(); await cfg({ overTraffic: 'webdav' });
  setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 0, nextAt: Date.now() + 9 * H, src: 'rclone' });
  const wd = ins('copy', { item: 'Web.mkv', kind: 'file', tag: '', vtries: 1, fromPk: 1, bytes: G }, { next: 0 });
  W.copyJobs = [9921]; W.job[9921] = { finished: true, success: false, bytes: 0, total: 9, error: 'failed to open source object: Not Found' };
  t0 = W.tf.length; await tick();
  ok(copies(t0, 'Web.mkv').length === 1 && !copies(t0, 'Web.mkv')[0].from && copies(t0, 'Web.mkv')[0].sizeOnly === 1, '3.4：overTraffic = webdav → 原生接口用完了，改走 WebDAV 接着传', copies(t0));
  due(wd); await tick(); due(wd); t0 = W.tf.length; await tick();
  ok(!copies(t0, 'Web.mkv').length && row(wd).d.wait === 'pktraffic', '3.4：WebDAV 也打不开 → 等恢复，不来回换', row(wd));

  /* 批量因为流量用完停的：缺的等恢复再补，不算补传次数 */
  await setup();
  const bs = [0, 1].map(i => ins('ready', { item: 'BT' + i + '.mkv', kind: 'file', tag: '', bytes: G }));
  W.batchJobs = [9931]; W.job[9931] = { finished: false, success: false, bytes: 1, total: 9 };
  await tick();
  W.job[9931] = { finished: true, success: false, bytes: 1, total: 9, error: RC };
  W.vbad.set('BT1.mkv', 9);
  await tick(); due(...bs); await tick(); due(...bs); await tick();
  ok(row(bs[1]).stage === 'copy' && row(bs[1]).d.wait === 'pktraffic' && !row(bs[1]).d.vtries && !row(bs[1]).d.b404 && !['copy', 'verify'].includes(row(bs[0]).stage), '3.4：批量因为流量用完停的：传完的照常上线，缺的等恢复再补，不算补传次数', bs.map(row));
  W.vbad.clear();

  /* 5. 额度接口：字段宽容，算哪天用完；问不到按传完的估；换账号作废 */
  await setup();
  W.quota = { transfer: { download: { total_assets: String(4 * T), assets: String(T), expire_time: new Date(Date.now() + 9 * 24 * H).toISOString() }, offline: { total_assets: 100, assets: 5 } } };
  await tick();
  W.quota.transfer.download.assets = String(1.5 * T);
  advance(12 * H); await tick();
  const q = (await state()).pkQuota;
  ok(q.src === 'pikpak' && q.used === 1.5 * T && q.limit === 4 * T && Math.abs(q.perDay - T) < 0.02 * T && Math.abs(q.fullAt - (Date.now() + 2.5 * 24 * H)) < 2 * H && q.resetAt > Date.now() && q.offline.used === 5,
     '3.4：额度：已用 / 上限 / 重置时间 / 照现在的速度哪天用完', q);
  /* 线上的样子：transfer 那一层全是 0，数在 base 里；外层的到期时间是会员的，不当成流量重置 */
  await setup();
  W.quota = { transfer: { download: { info: '', total_assets: 0, assets: 0 } }, base: { expire_time: new Date(Date.now() + 20 * 24 * H).toISOString(), download: { total_assets: 4 * T, assets: T } } };
  await tick();
  W.quota.apps_summary = { total: '1099511627776', used: 123, user_id: 'u-998877', list: [{ name: 'rclone', app_id: 'YNxT9w7GMdWvEOKaXXXXXXXXXX', used: '555', email: 'a@b.com', note: 'secret words', expire_time: '2027-01-01T00:00:00Z' }] };
  W.quota.clients = { YNxT9w7GMdWvEOKa: { type: 'webdav', assets: 7, access_token: 'tok', nick: 'someone@x.com' }, title: 'me@x.com' };
  advance(H); await tick();
  const ar = kv('pk:quota').appsRaw;
  ok(JSON.stringify(JSON.parse(ar)) === JSON.stringify({ apps_summary: { total: '1099511627776', used: 123, list: [{ name: 'rclone', used: '555', expire_time: '2027-01-01T00:00:00Z' }] }, clients: { '#1': { type: 'webdav', assets: 7 } } }), '3.5.3：关联应用的用量存一份原样的，编号、口令、邮箱、别的文字都不留', ar);
  const q3 = (await state()).pkQuota;
  ok(q3.src === 'pikpak' && q3.used === T && q3.resetAt === 0 && q3.expireAt > 0 && /transfer/.test(q3.raw), '3.4.3：额度：挨个找有数的那一层；会员到期不当成重置', q3);
  await setup();
  ins('done', { bytes: 3 * G }, { next: 0, since: Date.now() });
  await tick();
  const q2 = (await state()).pkQuota;
  ok(q2.src === 'own' && q2.used === 3 * G && kv('health').pikpak.fails === 0, '3.4：额度接口问不到 → 按这个月传完的估，不算 PikPak 坏了', q2);

  /* PikPak 空间：装不下就先不推，腾出来接着推 */
  await setup();
  W.versions['movie:9990'] = [{ tid: 77, title: 'Big', mb: 90 * 1024, size: '90G' }];
  W.about = { limit: String(1000 * G), usage: String(930 * G) };
  await tick();
  const qd = ins('queued', { dup: 0 }, { tmdb: 9990, next: 0 });
  const p0 = W.push.length; await tick();
  ok(W.push.length === p0 && row(qd).d.wait === 'pkspace' && !row(qd).d.errs && /PikPak 空间不够了（剩 70\.00 GB，这一部要 90\.00 GB）/.test(row(qd).note), '3.4：PikPak 装不下 → 先不推，写清楚差多少', row(qd));
  W.about.usage = String(200 * G); advance(31 * M); await tick(); due(qd); await tick();
  ok(W.push.length === p0 + 1 && row(qd).stage === 'download', '3.4：腾出来了 → 自己接着推', row(qd));

  /* 6. 带时间的暂停：到点自己恢复；不给 pausedHours = 老行为；存别的设置不会把时间弄丢 */
  await setup();
  await cfg({ paused: true, pausedHours: 2 });
  let s6 = await state();
  ok(s6.cfg.paused && Math.abs(s6.pausedUntil - Date.now() - 2 * H) < M && s6.cfg.pausedUntil === s6.pausedUntil && (await cron()).paused === 1, '3.4：{ paused: true, pausedHours: 2 } → pausedUntil', s6.cfg);
  await cfg({ paused: true, grp: 'Cuven®' });
  ok((await state()).pausedUntil === s6.pausedUntil, '3.4：暂停着又存一次别的设置 → 时间还在');
  const r6 = await cron(2 * H + M); s6 = await state();
  ok(!r6.paused && !s6.cfg.paused && s6.pausedUntil === 0 && s6.logs.some(l => /暂停到点了/.test(l.msg)), '3.4：到点 → 定时任务自己恢复，写一条日志', r6);
  await cfg({ paused: true });
  ok((await cron(400 * H)).paused === 1 && (await state()).pausedUntil === 0, '3.4：不给 pausedHours → 一直停到有人关（老行为）');
  await cfg({ paused: false });

  /* 7. Dropbox：只有一个目标，配额是硬上限；装不下的不开传、写清楚差多少，小的照传；有空间自己接着 */
  await setup({ space: [{ remote: 'dropbox:', ok: 1, total: 1000 * G, used: 1003 * G, free: 9e18 }] });
  const big = ins('copy', { item: 'BigD.mkv', kind: 'file', tag: '', bytes: 60 * G }, { next: 0 });
  t0 = W.tf.length; await tick();
  let s7 = await state();
  ok(!copies(t0).length && row(big).d.wait === 'space' && !row(big).d.ctries && s7.space.length === 1 && s7.space[0].free === 0 && s7.space[0].known === 1 && /装不下（剩 0\.00 GB，这一部要 60\.00 GB，还差 \d+\.\d\d GB/.test(row(big).note) && s7.spaceFull,
     '3.4：用量过了配额、rclone 的剩余溢出 → 当剩 0，不开传，写清楚差多少', { r: row(big), space: s7.space });
  W.space[0] = { remote: 'dropbox:', ok: 1, total: 1000 * G, used: 940 * G, free: 60 * G };
  const sm = [ins('ready', { item: 'BigR.mkv', kind: 'file', tag: '', bytes: 60 * G }, { since: Date.now() - 9 * M }), ins('ready', { item: 'S1.mkv', kind: 'file', tag: '', bytes: 5 * G }), ins('ready', { item: 'S2.mkv', kind: 'file', tag: '', bytes: 5 * G })];
  W.batchJobs = [9941]; W.job[9941] = { finished: false, success: false, bytes: 1, total: 9 };
  advance(11 * M); await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].items.map(x => x.item).join() === 'S1.mkv,S2.mkv' && !W.batchCalls[0].dst && row(sm[0]).stage === 'ready', '3.4：装不下的大的等着，不挡后面小的', W.batchCalls);
  W.space[0] = { remote: 'dropbox:', ok: 1, total: 1000 * G, used: 100 * G, free: 900 * G };
  W.job[9941] = { finished: true, success: true, bytes: 9, total: 9 };
  advance(11 * M); due(big); W.copyJobs = [9942]; W.job[9942] = { finished: false, success: false, bytes: 1, total: 9 };
  t0 = W.tf.length; await tick(); due(big); await tick();
  ok(copies(t0, 'BigD.mkv').length === 1, '3.4：腾出来了 → 自己接着传', row(big));

  /* 传到一半 insufficient_space、剩余还说有：歇着，由短到长一次放一部去试（线上：三部剧整份重读了 178 次） */
  await setup();
  const sp = [0, 1, 2].map(i => ins('copy', { item: 'Sp' + i + '.mkv', kind: 'file', tag: '', vtries: 1, bytes: 40 * G, job: 9950 + i, cstart: Date.now() - H, cb: 1, cbAt: Date.now() }, { next: 0 }));
  W.hook = (u, m, body) => u.pathname === '/api/link/copy' ? (W.tf.push(['copy', body]), J({ jobid: 9960 })) : null;
  for (const j of [9950, 9951, 9952, 9960]) W.job[j] = { finished: true, success: false, bytes: 0, total: 40 * G, error: 'upload failed: path/insufficient_space' };
  t0 = W.tf.length;
  for (let i = 0; i < 24 * 2; i++){ advance(27 * M); due(...sp); await tick(); }
  ok(copies(t0).length >= 4 && copies(t0).length <= 8 && sp.every(i => row(i).stage === 'copy' && !row(i).d.ctries && row(i).d.wait === 'space'), '3.4：报满以后一天最多试几次，不再反复整份重读；不算出错', { n: copies(t0).length, full: kv('sp:full') });
  W.job[9960] = { finished: true, success: true, bytes: 40 * G, total: 40 * G };
  t0 = W.tf.length;
  for (let i = 0; i < 16; i++){ advance(27 * M); due(...sp.filter(x => row(x).stage === 'copy')); await tick(); }
  ok(!kv('sp:full')['dropbox:'] && sp.every(i => row(i).stage !== 'copy'), '3.4：试的那一部传成功 → 清掉，剩下的接着传', { full: kv('sp:full'), rows: sp.map(row) });
  W.hook = null;

  /* 没报配额（total 0 / null）= 不知道，不当成满 */
  await setup({ space: [{ remote: 'dropbox:', ok: 1, total: null, used: null, free: null }] });
  const nk = ins('copy', { item: 'NoQuota.mkv', kind: 'file', tag: '', bytes: 60 * G }, { next: 0 });
  W.copyJobs = [9971]; W.job[9971] = { finished: false, success: false, bytes: 1, total: 9 };
  t0 = W.tf.length; await tick();
  s7 = await state();
  ok(copies(t0).length === 1 && s7.space[0].free === null && s7.space[0].known === 0, '3.4：Dropbox 没报配额 → 不知道，照传，state 里 free = null、known = 0', s7.space);

  /* 8. Dropbox 授权出错：等着，不判失败；因为 Dropbox 满判失败的有空间了放回去；反复整份重读的歇着 */
  await setup();
  const au = ins('copy', { item: 'Auth.mkv', kind: 'file', tag: '', ctries: 2, bytes: G, job: 9981, cstart: Date.now(), cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9981] = { finished: true, success: false, bytes: 0, total: 9, error: 'upload failed: This API function operates on a single Dropbox account, but the OAuth 2 access token you provided is for an entire Dropbox Business team.' };
  const df = ins('failed', { item: 'DF.mkv', kind: 'file', tag: '', lastStage: 'verify', code: 'dropbox_full' }, { since: Date.now() - H, note: '传输失败：path/insufficient_space' });
  const bu = ins('copy', { item: 'Burn.mkv', kind: 'file', tag: '', bytes: 10 * G, burn: 25 * G, job: 9982, cstart: Date.now(), cb: 1, cbAt: Date.now() }, { next: 0 });
  W.job[9982] = { finished: true, success: false, bytes: 9 * G, total: 10 * G, error: 'connection reset by peer' };
  await tick();
  ok(row(au).stage === 'copy' && row(au).d.wait === 'auth' && row(au).d.ctries === 2 && /30 分钟后自己再试/.test(row(au).note) && (await state()).reqs.find(r => r.id === au).hold === 'auth', '3.4：Dropbox 授权出错 → 等着，由短到长再试，不判失败', row(au));
  ok(row(df).stage !== 'failed', '3.4：因为 Dropbox 满判失败的，没有报满的目标了 → 放回去', row(df));
  due(bu); await tick();
  ok(row(bu).d.wait === 'burn' && row(bu).d.restUntil > Date.now() + 23 * H && row(bu).stage === 'copy' && /^重下太多次：已经从 PikPak 读了 34\.00 GB（这一部才 10\.00 GB）/.test(row(bu).note), '3.4.1：同一部读掉的超过它 3 倍大小还没传完 → 停下，等 24 小时或人点', row(bu));
  const bs8 = (await state()).reqs.find(r => r.id === bu);
  ok(bs8.wait === 'burn' && bs8.restUntil === row(bu).d.restUntil && (await state()).reqs.find(r => r.id === au).wait === 'auth', '3.4.1：state 每条带 wait、restUntil', bs8);
  due(bu); t0 = W.tf.length; await tick();
  ok(!copies(t0, 'Burn.mkv').length && row(bu).d.wait === 'burn', '3.4.1：没到点不传');
  W.copyJobs = [9983]; W.job[9983] = { finished: false, success: false, bytes: 1, total: 10 * G };
  await call('POST', '/admin/api/req', { admin: true, body: { id: bu, act: 'now' } });
  t0 = W.tf.length; await tick();
  ok(copies(t0, 'Burn.mkv').length === 1 && !row(bu).d.burn, '3.4.1：人点「现在」→ 重新数，接着传', row(bu));

  /* copyHold：停掉自己起的作业，不开新的；放开以后接着 */
  await setup();
  const ch = ins('copy', { item: 'CH.mkv', kind: 'file', tag: '', vtries: 1, bytes: 10 * G, job: 9984, cstart: Date.now(), cb: 2 * G, cbAt: Date.now() }, { next: 0 });
  W.job[9984] = { finished: false, success: false, bytes: 2 * G, total: 10 * G, speed: 9e6 };
  const cb = [0, 1].map(i => ins('ready', { item: 'CB' + i + '.mkv', kind: 'file', tag: '', bytes: G }));
  W.batchJobs = [9985]; W.job[9985] = { finished: false, success: false, bytes: 1, total: 9e9, speed: 9e6 };
  await tick();
  const cr = ins('ready', { item: 'CR.mkv', kind: 'file', tag: '', bytes: G }, { next: 0 });
  await cfg({ copyHold: { why: '烧了一大堆却一个没落地' } });
  due(ch); await tick();
  let sh = await state();
  ok(W.stopped.includes(9984) && W.stopped.includes(9985) && !W.tf.some(([op]) => op === 'stopall') && row(ch).d.wait === 'copyhold' && row(ch).d.burn === 2 * G && !row(ch).d.ctries && sh.cfg.copyHold.why === '烧了一大堆却一个没落地' && sh.cfg.copyHold.at > 0
     && sh.reqs.find(r => r.id === ch).wait === 'hold' && sh.batches[0].wait === 'copyhold' && sh.batches[0].job === 0, '3.4.1：copyHold → 只停自己起的作业，不算出错', { stopped: W.stopped, r: row(ch), b: sh.batches });
  const bc = W.batchCalls.length; t0 = W.tf.length; due(ch); await tick();
  ok(W.batchCalls.length === bc && !copies(t0).length && row(cr).stage === 'ready', '3.4.1：停着时不开新的批量、单个');
  W.job[9984].finished = W.job[9985].finished = true;
  await cfg({ copyHold: null });
  W.copyJobs = [9986]; W.job[9986] = { finished: false, success: false, bytes: 1, total: 9 }; W.batchJobs = [9987]; W.job[9987] = { finished: false, success: false, bytes: 1, total: 9 };
  t0 = W.tf.length; await tick(); await tick();
  ok(W.batchCalls.length > bc && row(cb[0]).stage === 'copy' && (await state()).cfg.copyHold === null && row(ch).next < Date.now() + H && row(ch).d.wait !== 'copyhold', '3.4.1：放开 → 批量用同一个 key 接着开，单个接着排', { n: W.batchCalls.slice(bc), r: row(ch) });

  /* 3.5.6 停作业没停成（503）：作业号留着、每分钟再停、不开第二个；那边说没有了 / 早结束了就清掉 */
  {
    const run = (o = {}) => ({ finished: false, success: false, bytes: 2 * G, total: 10 * G, speed: 9e6, ...o });
    const bjob = () => { const x = env.DB.db.prepare('SELECT stage, data FROM tj_batch ORDER BY id DESC LIMIT 1').get(); return x && { stage: x.stage, d: JSON.parse(x.data) }; };
    const noOpen = () => env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'health'");                // 只看停作业，熔断另有测试
    const beat = async () => { noOpen(); advance(M + 1000); await tick(); };
    const single = (job, o = {}) => ins('copy', { item: 'SF' + job + '.mkv', kind: 'file', tag: '', bytes: 10 * G, job, cstart: Date.now(), cb: 2 * G, cbAt: Date.now(), ...o }, { next: 0 });

    await setup(); W.stopDown = () => true;
    for (const i of [0, 1]) ins('ready', { item: 'SB' + i + '.mkv', kind: 'file', tag: '', bytes: G });
    W.batchJobs = [9701]; W.job[9701] = run(); await tick();
    ok(bjob().d.job === 9701, '3.5.6 停作业：先有一批在传', bjob());
    const s1 = single(9702); W.job[9702] = run();
    await cfg({ copyHold: { why: '换号' } });
    const nStop = (j) => W.tf.filter(([op, b]) => op === 'stop' && b.jobid === j).length;
    let c0 = W.tf.length;
    await beat();
    ok(row(s1).d.job === 9702 && row(s1).d.wait === 'copyhold' && !row(s1).d.burn && bjob().d.job === 9701 && bjob().d.wait === 'copyhold', '3.5.6：刹车时停作业回 503 → 单个、批量的作业号都留着', { r: row(s1), b: bjob() });
    ok(!((await state()).stopFail || []).length, '3.5.6：才一次没停成，面板先不写');
    await beat(); await beat(); await beat();
    let sf = await state(); sf.stopFail = sf.stopFail || [];
    ok(nStop(9701) >= 4 && nStop(9702) >= 4 && !copies(c0).length && W.batchCalls.length === 1, '3.5.6：刹着车也每分钟接着停，不开第二个', { a: nStop(9701), b: nStop(9702) });
    ok(sf.stopFail.length === 2 && sf.stopFail.some(x => x.id === s1 && x.job === 9702 && x.n >= 3) && sf.stopFail.some(x => x.batch > 0 && x.job === 9701) && sf.logs.filter(l => /作业 #9702 停了 3 次还没停掉/.test(l.msg)).length === 1
       && sf.logs.filter(l => /作业 #9701 停了 3 次还没停掉/.test(l.msg)).length === 1, '3.5.6：停了 3 次还不行 → 各记一条事件，state.stopFail 里有', { f: sf.stopFail, l: sf.logs.map(l => l.msg).slice(0, 8) });
    W.stopDown = null; await beat(); await beat(); sf = await state(); sf.stopFail = sf.stopFail || [];
    ok(W.stopped.includes(9701) && W.stopped.includes(9702) && !row(s1).d.job && !row(s1).d.stopFail && row(s1).d.burn === 2 * G && !bjob().d.job && !sf.stopFail.length && !row(s1).d.ctries, '3.5.6：VPS 好了 → 停掉、清号、不算出错', { r: row(s1), b: bjob() });

    /* VPS 重启过 / 早结束了：停还是回 503，可是问得到它不在了 → 清掉，不会永远卡着 */
    for (const [name, o] of [['作业没了', { missing: 1, finished: true }], ['早结束了', { finished: true, success: false }]]){
      await setup(); W.stopDown = () => true;
      const id = single(9703); W.job[9703] = run(o);
      await cfg({ copyHold: { why: '换号' } }); await beat();
      ok(!row(id).d.job && !row(id).d.stopFail && row(id).d.wait === 'copyhold', '3.5.6：停作业回 503、那边' + name + ' → 清号', row(id));
    }

    /* 不在刹车：卡住一小时要停掉重开，没停成 → 不重开、不算一次；停成了才重开 */
    await setup({}); await cfg({ batch: false }); W.stopDown = () => true;
    const s2 = single(9704, { cstart: Date.now() - 3 * H, cbAt: Date.now() - 2 * H }); W.job[9704] = run();
    W.copyJobs = [9705]; W.job[9705] = run();
    c0 = W.tf.length; await beat(); due(s2); await beat();
    ok(row(s2).d.job === 9704 && !row(s2).d.ctries && !copies(c0).length, '3.5.6：卡住的没停成 → 不开第二个、不算次数', row(s2));
    W.stopDown = null; due(s2); await beat(); due(s2); advance(2 * M); await tick();
    ok(W.stopped.includes(9704) && row(s2).d.job === 9705 && row(s2).d.ctries === 1, '3.5.6：停成了 → 照旧重开', row(s2));

    /* 换了 PikPak 账号：旧账号上在传的没停成 → 先不重推；停成了再推 */
    await setup(); W.stopDown = () => true;
    const s3 = single(9706, { acct: 'old-account', cur: { tid: 5, t: 'x', mb: 1000 } }); W.job[9706] = run();
    await beat();
    ok(row(s3).stage === 'copy' && row(s3).d.job === 9706, '3.5.6：换了账号、旧作业没停成 → 先不重推', row(s3));
    W.stopDown = null; due(s3); await beat();
    ok(W.stopped.includes(9706) && row(s3).stage !== 'copy' && !row(s3).d.job, '3.5.6：停成了 → 重推', row(s3));

    /* 面板：批量改来源、从头来，没停成就照实说，什么都不改 */
    await setup(); for (const i of [0, 1]) ins('ready', { item: 'SC' + i + '.mkv', kind: 'file', tag: '', bytes: G });
    W.batchJobs = [9707]; W.job[9707] = run(); await tick(); W.stopDown = () => true; noOpen();
    const bid = env.DB.db.prepare('SELECT id FROM tj_batch ORDER BY id DESC LIMIT 1').get().id;
    const [a1] = await call('POST', '/admin/api/batch', { admin: true, body: { id: bid, act: 'native' } });
    noOpen(); const s4 = single(9708); W.job[9708] = run();
    const [a2] = await call('POST', '/admin/api/req', { admin: true, body: { id: s4, act: 'reset' } });
    ok(a1 === 502 && bjob().d.job === 9707 && !bjob().d.from && a2 === 502 && row(s4).stage === 'copy' && row(s4).d.job === 9708, '3.5.6：面板改来源 / 从头来，没停成 → 502，不动', { a1, a2, b: bjob(), r: row(s4) });
    W.stopDown = null; noOpen();

    /* 取消 / 删掉在传的单个：去停 VPS 上的作业；没停成的记着接着停 */
    const left = () => env.DB.db.prepare("SELECT k, v FROM tj_kv WHERE k LIKE 'stop:%'").all();
    const act = (id, a) => call('POST', '/admin/api/req', { admin: true, body: { id, act: a } });
    const stops = (j) => W.tf.filter(([op, b]) => op === 'stop' && b.jobid === j).length;
    for (const a of ['cancel', 'delete']){
      await setup(); await cfg({ batch: false });
      let id = single(9710, { kind: 'file' }); W.job[9710] = run({ group: 'tjc/SF9710.mkv/1' });
      let [st, j] = await act(id, a);
      ok(st === 200 && j.ok && W.stopped.includes(9710) && !left().length, '3.5.7：' + a + ' 在传的单个 → 马上停掉它的作业', { st, j, s: W.stopped });
      W.stopDown = () => true; id = single(9711); W.job[9711] = run({ group: 'tjc/SF9711.mkv/1' });
      [st, j] = await act(id, a);
      const x = row(id);
      ok(st === 200 && j.ok && (a === 'cancel' ? x.stage === 'cancelled' && x.note === '已取消' : !x) && left().length === 1, '3.5.7：' + a + ' 时没停成 → 照样算办好了，作业号记下来', { st, j, x, l: left() });
      await beat(); await beat(); await beat();
      const s = await state();
      ok(stops(9711) >= 4 && left().length === 1 && (s.stopFail || []).some(f => f.job === 9711 && f.n >= 3), '3.5.7：' + a + ' 留下的作业每分钟接着停，停不掉写出来', { n: stops(9711), f: s.stopFail });
      W.stopDown = null; await beat();
      ok(W.stopped.includes(9711) && !left().length && !((await state()).stopFail || []).length, '3.5.7：' + a + ' 留下的停掉了 → 记录清掉', left());
      /* 自己传完了的、这个号已经是别人的：不停 */
      W.stopDown = () => true;
      for (const n of [9712, 9713, 9714]){ W.job[n] = run({ group: 'tjc/SF' + n + '.mkv/1' }); await act(single(n), a); noOpen(); }
      ok(left().length === 3, '3.5.7：' + a + ' 三条都记下了', left());
      W.stopDown = null; W.stopped = [];
      W.job[9712] = run({ finished: true, success: true }); W.job[9713] = run({ group: 'tjc/别的.mkv/2' });
      const other = single(9714, { item: 'Other.mkv' });
      await beat();
      ok(!left().length && !W.stopped.length && row(other).d.job === 9714, '3.5.7：传完了的、号已经是别人的 → 不去停，记录清掉，用同一个号的别的请求照常传', { l: left(), s: W.stopped, r: row(other) });
    }
    /* 正常传完的、批量里的：取消不碰批量的作业 */
    await setup(); for (const i of [0, 1]) ins('ready', { item: 'SD' + i + '.mkv', kind: 'file', tag: '', bytes: G });
    W.batchJobs = [9720]; W.job[9720] = run(); await tick();
    await act(env.DB.db.prepare("SELECT id FROM tj_req WHERE bat > 0 AND stage = 'copy' LIMIT 1").get().id, 'cancel');
    ok(!W.stopped.length && !left().length && bjob().d.job === 9720, '3.5.7：取消批量里的一部 → 批量的作业照常跑', W.stopped);
    /* 没停掉就又点了重试：带 retry 去接上，不开第二个 */
    await setup(); await cfg({ batch: false }); W.stopDown = () => true;
    const re = single(9721); W.job[9721] = run({ group: 'tjc/SF9721.mkv/1' }); await act(re, 'cancel'); await act(re, 'retry');
    W.copyJobs = [9721]; c0 = W.tf.length; due(re); await beat(); W.stopDown = null; due(re); await beat();
    ok(copies(c0).every(b => b.retry === 1) && copies(c0).length === 1 && row(re).d.job === 9721 && !left().length && !W.stopped.length, '3.5.7：取消没停掉又重试 → 接上原来那个作业，不再停它', { c: copies(c0), r: row(re), l: left() });

    /* 批量在跑、作业号没找到：刹车时按统计组停；老版本传输不认就照旧 */
    for (const old of [0, 1]){
      await setup(); for (const i of [0, 1]) ins('ready', { item: 'SE' + i + '.mkv', kind: 'file', tag: '', bytes: G });
      W.batchJobs = [9722]; W.job[9722] = run(); await tick();
      const b0 = env.DB.db.prepare('SELECT id, data FROM tj_batch ORDER BY id DESC LIMIT 1').get(), g = 'tjb/' + b0.id;
      env.DB.db.prepare('UPDATE tj_batch SET data = ? WHERE id = ?').run(JSON.stringify({ ...JSON.parse(b0.data), job: 0, tryAt: 0 }), b0.id);
      W.batchJobless = 1; await beat();
      ok(bjob().d.running && !bjob().d.job, '3.5.7：批量在跑、作业号没找到', bjob());
      W.stopOld = old; W.stopDown = () => !old; await cfg({ copyHold: { why: '换号' } }); await beat(); await beat();
      if (old) ok(bjob().d.running && bjob().d.wait === 'copyhold' && !(await state()).stopFail?.length && !W.stopped.length, '3.5.7：老版本传输不认按组停 → 照旧，不报错', bjob());
      else {
        ok(bjob().d.running && W.tf.filter(([op, b]) => op === 'stop' && b.group === g).length >= 2, '3.5.7：按组停没停成 → 接着停', bjob());
        W.stopDown = null; await beat();
        ok(W.stopped.includes(g) && !bjob().d.running && bjob().stage === 'copy' && bjob().d.wait === 'copyhold', '3.5.7：按统计组停掉了', { s: W.stopped, b: bjob() });
      }
      W.batchJobless = 0; W.stopOld = 0; W.stopDown = null;
    }
    noOpen();
  }

  /* 3.5.8 用户在「我的请求」里读到什么。每种状态各造一条，按 App 的写法拼出来（App 不显示 hint）；TABLE=1 打印成表 */
  {
    const STEP = ['等待制片商', '等待回应', '等待品质管理', '等待传输', '最终发行审批'], INNER = /PikPak|dropbox|rclone|VPS|WebDAV|Worker|copyHold|作业|远端|网盘|规格|批量|\d+ ?路|流量|人机|授权|\/auto/i;
    const card = (x) => x.state === 'done' ? '已就绪' : x.state === 'failed' ? '未能添加 · 无法添加这部影片。请稍后再试。' : x.state === 'cancelled' ? '已取消' : 'STEP ' + x.step + ' OF 5 · ' + STEP[x.step - 1] + ' · ' + x.pct + '% Complete';
    const top = (f) => f.batch ? '正在传输' + (f.batch.stage === 'verify' ? ' · 正在核对' : f.batch.stage === 'purge' ? ' · 即将完成' : f.batch.speed > 0 || f.batch.eta > 0 ? ' · 剩余…' : ' · 正在估算剩余时间…') : f.gate && f.gate.ready > 0 ? '等待传输 · 即将开始' : '—';
    const reset = Date.now() + 9 * 864e5, d8 = new Date(reset + 8 * H), day = (d8.getUTCMonth() + 1) + ' 月 ' + d8.getUTCDate() + ' 日';
    const over = (r) => setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 0, nextAt: Date.now() + H, probeAt: Date.now(), src: 'pikpak', resetAt: r });
    const slow = (mode) => setKv('pk:slow', { webdav: { since: 1 }, native: { since: 1 }, until: Date.now() + 9e8, mode, obs: [] });
    const base = { item: '可怜的东西.2160p.REMUX.mkv', kind: 'file', tag: '', bytes: 30 * G, cur: { tid: 1, t: 'Poor.Things.2160p.REMUX', mb: 30720 } };
    const batch = (d, n = 1) => Number(env.DB.db.prepare('INSERT INTO tj_batch (stage, items, data, created, updated) VALUES (?, ?, ?, ?, ?)').run('copy', JSON.stringify([{ rid: 1, item: 'x', kind: 'file', sub: '' }]), JSON.stringify({ why: '凑够 1 部', total: 9e9, ...d }), Date.now(), Date.now()).lastInsertRowid);
    const fail = (code, note, days, o = {}) => ['failed', { ...base, code, lastStage: 'copy', revc: { [code]: days }, ...o }, { note, since: Date.now() - H }];
    /* 名字, 阶段, data, 额外的列, 先做什么；want = 卡上、hint、最上面那张卡 */
    const CASES = [
      ['排队', ['queued', {}], null, /STEP 1 OF 5 · 等待制片商/, '', '—'],
      ['下载中', ['download', { ...base, task: 't', pat: Date.now() }], null, /STEP 2 OF 5/, '', '—'],
      ['下载 30 分钟没动', ['download', { ...base, task: 't', pat: Date.now() - H }], null, /STEP 2 OF 5/, 'source', '—'],
      ['清洗、核对整季、改名', ['check', { ...base }], null, /STEP 3 OF 5/, '', '—'],
      ['等凑批', ['ready', { ...base }], null, /STEP 4 OF 5 · 等待传输 · 60%/, 'queue', '等待传输 · 即将开始'],
      ['单个在传', ['copy', { ...base, job: 9730 }], null, /STEP 4 OF 5/, '', '—'],
      ['核对两端', ['verify', { ...base }], null, /STEP 4 OF 5/, '', '—'],
      ['等流量（不知道哪天重置）', ['ready', { ...base, wait: 'pktraffic' }], () => over(0), /STEP 4 OF 5/, '本月的额度用完了，恢复后会自动继续', '—'],
      ['等流量（知道哪天重置）', ['copy', { ...base, wait: 'pktraffic' }], () => over(reset), /STEP 4 OF 5/, '本月的额度用完了，大约 ' + day + '之后会自动继续', '—'],
      ['等流量的批量', ['copy', { ...base, B: { wait: 'pktraffic' } }], () => over(0), /STEP 4 OF 5/, '本月的额度用完了，恢复后会自动继续', '—'],
      ['恢复了排队放行', ['copy', { ...base, wait: 'release' }], null, /STEP 4 OF 5/, 'queue', '—'],
      ['刹车 copyHold', ['copy', { ...base, wait: 'copyhold' }], () => cfg({ copyHold: { why: '换 PikPak 账号' } }), /STEP 4 OF 5/, 'busy', '—'],
      ['刹车时的批量', ['copy', { ...base, B: { wait: 'copyhold' } }], () => cfg({ copyHold: { why: '换 PikPak 账号' } }), /STEP 4 OF 5/, 'busy', '—'],
      ['来源慢，慢慢传', ['copy', { ...base, job: 9731 }], () => slow('trickle'), /STEP 4 OF 5/, 'slow', '—'],
      ['来源慢，停着', ['ready', { ...base, wait: 'pkslow' }], () => slow('hold'), /STEP 4 OF 5/, '最近传输很慢，先排着，恢复后会自动继续', '—'],
      ['Dropbox 满', ['copy', { ...base, wait: 'space' }], null, /STEP 4 OF 5/, 'busy', '—'],
      ['PikPak 满', ['queued', { ...base, wait: 'pkspace' }], null, /STEP 1 OF 5/, 'busy', '—'],
      ['要人机验证', ['copy', { ...base, wait: 'pkverify' }], null, /STEP 4 OF 5/, 'busy', '—'],
      ['口令 / 授权不对', ['copy', { ...base, wait: 'key', fix: '改 LINK_KEY' }], null, /STEP 4 OF 5/, 'busy', '—'],
      ['换号重推', ['queued', { again: 1 }], null, /STEP 1 OF 5/, '', '—'],
      ['限速歇着', ['copy', { ...base, wait: 'crawl', restUntil: Date.now() + 8 * H }], null, /STEP 4 OF 5/, 'busy', '—'],
      ['批量在传', ['copy', { ...base, B: { job: 9732, jobAt: Date.now(), live: { bytes: 1e9, total: 9e9, speed: 9e6, eta: 900, at: Date.now() } } }], null, /STEP 4 OF 5/, '', '正在传输 · 剩余…'],
      ['等片库收录', ['release', { ...base }], null, /STEP 5 OF 5/, '', '—'],
      ['没有资源', fail('nores', '规格都试过了', 0, { lastStage: 'queued' }), null, /未能添加/, 'nores', '—'],
      ['流量失败，3 天后自己再来', fail('pk_traffic', 'PikPak 流量用完', 3), () => over(0), /STEP 4 OF 5/, '本月的额度用完了，恢复后会自动继续', '—'],
      ['Dropbox 满失败，7 天后自己再来', fail('dropbox_full', '传输失败：path/insufficient_space', 4), null, /STEP 4 OF 5/, 'busy', '—'],
      ['真的放弃了', fail('dropbox_full', '传输失败：path/insufficient_space', 9), null, /未能添加/, '', '—'],
      ['已取消', ['cancelled', { lastStage: 'copy' }], null, /已取消/, '', '—'], ['已就绪', ['done', { ...base }], null, /已就绪/, '', '—'],
    ], rowsOut = [];
    for (const [name, [stage, data, extra = {}], before, want, hint, flow] of CASES){
      await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('pk:traffic', 'pk:slow', 'tick:last', 'flow:live')");
      if (before) await before();
      const { B, ...dd } = data, bat = B ? batch(B) : 0;
      W.job[9732] = { finished: false, success: false, bytes: 1e9, total: 9e9, speed: 9e6, eta: 900 };
      ins(stage, { ...dd, ...(bat ? { batch: bat } : {}) }, { since: Date.now() - 6e5, ...extra, bat });
      const x = (await call('GET', '/app/requests', { user: 'u_alice00001' }))[1].items[0], f = (await call('GET', '/app/flow', { user: 'u_alice00001' }))[1];
      rowsOut.push([name, card(x), top(f), x.hint || '—']);
      ok(want.test(card(x)) && top(f) === flow && (/^[a-z]*$/.test(hint) ? (x.hintCode || '') === hint : x.hint === hint), '3.5.8 用户看到的：' + name, { card: card(x), flow: top(f), hint: x.hint, code: x.hintCode });
      ok(!INNER.test((x.hint || '') + (f.gate && f.gate.why || '')) && !('note' in x) && !('spec' in x), '3.5.8 没有内部的话：' + name, { x, f });
      await cfg({ copyHold: null });
    }
    if (process.env.TABLE && process.env.TJ_SMART === undefined) for (const r of rowsOut) console.log('| ' + r.join(' | ') + ' |');
    env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('pk:traffic', 'pk:slow')");

    /* 有人请求的比自动拉片的先：平常开批、流量恢复放行、装不下全部、推送、自己放回去 */
    const sys = (...ids) => env.DB.db.exec("UPDATE tj_req SET users = '[\"admin\"]' WHERE id IN (" + ids.join(',') + ')');
    for (const [how, prep, bytes] of [['平常', async () => {}, 5], ['1 月 1 日流量恢复', async () => setKv('pk:rel', { at: Date.now(), why: 'traffic', phase: 'probe', since: Date.now() }), 60],
      ['Dropbox 装不下全部', async () => {}, 40]]){
      await setup(/装不下/.test(how) ? { space: [{ remote: 'dropbox:', ok: 1, total: 1000 * G, used: 930 * G, free: 70 * G }] } : {});
      const autos = Array.from({ length: 20 }, (_, i) => ins('ready', { item: 'Auto' + i + '.mkv', kind: 'file', tag: '', bytes: 4 * G }, { since: Date.now() - 5 * H }));
      sys(...autos);
      const u = ins('ready', { item: 'User.mkv', kind: 'file', tag: '', bytes: bytes * G }, { since: Date.now() - M });
      await prep(); await cfg({ batchMin: 16 }); W.batchJobs = [9740]; W.job[9740] = { finished: false, success: false, bytes: 1, total: 9e9 };
      await tick(); await tick();
      const first = W.batchCalls[0] ? W.batchCalls[0].items.map(x => x.item) : copies(0).map(x => x.item);
      ok(first.includes('User.mkv') && first.length <= 16, '3.5.8 有人请求的先传：' + how, first);
    }
    await setup(); W.push.length = 0;
    const q = [...Array(70)].map((_, i) => { W.versions['movie:' + (12000 + i)] = [{ tid: 12000 + i, title: 'Q', mb: 1000 }]; return ins('queued', { dup: 0 }, { tmdb: 12000 + i, next: 1, since: Date.now() - H }); });
    sys(...q.slice(0, 68)); await tick();
    ok(W.push.slice(0, 2).map(x => x.tid ?? x).join() === '12068,12069', '3.5.8 有人请求的先推（前面排着 68 部自动拉片）', W.push.slice(0, 4));
    await setup();
  }

  /* 3.5.9 失败的那些：补原因码、片库里已有的标就绪、账户没了的收起来；流量用完时「没资源」照样查索引 */
  {
    const users = (id, ...u) => env.DB.db.prepare('UPDATE tj_req SET users = ? WHERE id = ?').run(JSON.stringify(u), id);
    const F = (o = {}, x = {}) => ins('failed', { lastStage: 'queued', tried: [1], vers: [{ tid: 1 }], ...o }, { note: '所有规格都试过了，没有一个能完整下完', since: Date.now() - 20 * 24 * H, ...x });
    const hour = async () => { env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('tidy2', 'revive', 'health')"); await tick(); };
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k LIKE 'gone:%' OR k LIKE 'u:%'"); const old = W.lib;
    W.lib = { ...W.lib, mode: '', found: {} };
    const f1 = F(), f2 = F({ code: 'nores' }, { tmdb: 9801 }), f3 = F({ code: 'verify', lastStage: 'verify', cstart: 1, revEnd: 1 }, { tmdb: 9802 }), f4 = F({ revEnd: 1 }), f5 = F({ revEnd: 1 }), f6 = F({ revEnd: 1 });
    env.DB.db.exec('UPDATE tj_req SET data = json_set(data, \'$.revEnd\', 1) WHERE id IN (' + [f1, f2].join(',') + ')');
    users(f4, 'mallory', 'u_Mallory000001'); users(f5, 'mallory', 'u_bob0000001'); users(f6, 'admin');
    W.lib.found = { m9801: { path: '/ram/有了.[auto-m9801-r3].mkv', code: 3, kind: 'movie' }, m9802: { path: '/auto/一半.[auto-m9802-r' + f3 + '].mkv', auto: 1, code: f3, kind: 'movie' } };
    const up = env.DB.db.prepare('SELECT updated FROM tj_req WHERE id = ?').get(f1).updated;
    await hour();
    ok(row(f1).d.code === 'nores' && row(f1).stage === 'failed' && env.DB.db.prepare('SELECT updated FROM tj_req WHERE id = ?').get(f1).updated === up, '3.5.9：没记原因码的老失败 → 补上，App 的时间不动', row(f1));
    ok(row(f2).stage === 'done' && /片库里已有/.test(row(f2).note), '3.5.9：片库里已经有了 → 标成已就绪', row(f2));
    ok(row(f3).stage === 'failed', '3.5.9：自己传到一半、核对不上的 → 不拿它那半份当已有', row(f3));
    ok([f4, f5, f6].every(id => row(id).stage === 'failed'), '3.5.9：账户没了只问到一次 → 先不动');
    advance(H); await hour(); ok(row(f4).stage === 'failed', '3.5.9：一小时后再问也不算第二次');
    advance(21 * H); await hour();
    ok(row(f4).stage === 'cancelled' && row(f4).d.nouser === 1 && /账户已经不在了/.test(row(f4).note) && row(f5).stage === 'failed' && row(f6).stage === 'failed', '3.5.9：隔天还是没有 → 收起来；还有一个人在的、站长加的不动', [row(f4), row(f5).stage, row(f6).stage]);
    const [rs] = await call('POST', '/admin/api/req', { admin: true, body: { id: f4, act: 'retry' } });
    ok(rs === 200 && row(f4).stage === 'queued' && !row(f4).d.nouser && !row(f4).d.revEnd, '3.5.9：收起来的面板还能重试', row(f4));
    const [h1] = await call('POST', '/admin/api/req', { admin: true, body: { id: f5, act: 'have' } }), [h2] = await call('POST', '/admin/api/req', { admin: true, body: { id: f4, act: 'have' } });
    ok(h1 === 200 && row(f5).stage === 'done' && h2 === 400 && row(f4).stage === 'queued', '3.5.9：控制台说片库里有 → 已就绪；在进行的不收', { h1, h2 });

    /* 流量用完：没资源的照样看索引，有新规格就接着来；流量失败的不放 */
    await setup(); W.over = OVER; setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 0, nextAt: Date.now() + 99 * H, probeAt: Date.now(), src: 'pikpak' });
    const g1 = F({ code: 'nores' }, { tmdb: 9803 }), g2 = F({ code: 'pk_traffic', lastStage: 'copy' }, { note: 'monthly_download_size_exceeded' });
    W.versions['movie:9803'] = [{ tid: 1, title: 'A', mb: 1000 }, { tid: 98031, title: 'B', mb: 1000 }];
    await hour(); await tick();
    ok(row(g1).stage !== 'failed' && row(g2).stage === 'failed', '3.5.9：流量用完时，没资源的照样查索引、有新规格就接着来；流量失败的等恢复', [row(g1), row(g2).stage]);
    W.over = ''; W.lib = old; env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:traffic' OR k LIKE 'gone:%'");
    await setup();
  }

  /* 3.5.13 App 上的百分比不倒退；知道哪天接着来的给时刻；详情页也问得到「为什么在等」 */
  {
    const app = async (id) => (await call('GET', '/app/requests', { user: 'u_alice00001' }))[1].items.find(x => x.id === id);
    const seen = (x) => [x.stage, x.step, x.pct, x.hintCode || ''].join();
    await setup(); W.versions['movie:9811'] = [{ tid: 1, title: 'A', mb: 1000 }, { tid: 2, title: 'B', mb: 1000 }];
    const a = ins('ready', { item: 'Bad.mkv', file: video('Bad.mkv'), kind: 'file', tag: '', dup: 0, tried: [], cur: { tid: 1, t: 'A', mb: 1000 }, vers: [{ tid: 1, t: 'A', mb: 1000 }, { tid: 2, t: 'B', mb: 1000 }], versAt: Date.now() }, { tmdb: 9811 });
    const a0 = await app(a), [sk, sj] = await call('POST', '/admin/api/req', { admin: true, body: { id: a, act: 'skip' } }), a1 = await app(a);
    ok(sk === 200 && row(a).stage === 'queued' && a0.pct === 60 && seen(a1) === 'ready,4,60,slow' && a1.label === '等待传输' && sj.request.step === 1 && sj.request.pct === 0,
       '3.5.13：换规格回到第 1 步 → App 停在 60%、说一声比平时久，控制台看的还是真的', { a0, a1, r: sj });
    due(a); await tick(); const a2 = await app(a);
    ok(row(a).stage === 'download' && seen(a2) === 'ready,4,60,slow', '3.5.13：重新下载时 App 还停在 60%', [row(a), a2]);
    env.DB.db.prepare("UPDATE tj_req SET stage = 'copy', pct = 0.5 WHERE id = ?").run(a); const a3 = await app(a);
    ok(seen(a3) === 'copy,4,69,', '3.5.13：追上了接着往前走，那句话收掉', a3);

    /* App 上已经说过「未能添加」的，重来从头走 */
    await setup(); W.versions['movie:9812'] = [{ tid: 1, title: 'A', mb: 1000 }];
    const b = ins('failed', { lastStage: 'download', code: 'nores', tried: [1], vers: [{ tid: 1 }], top: ['download', 38] }, { tmdb: 9812, note: '所有规格都试过了', since: Date.now() - 9 * 24 * H });
    const b0 = await app(b); await call('POST', '/admin/api/req', { admin: true, body: { id: b, act: 'reset' } }); const b1 = await app(b);
    ok(b0.state === 'failed' && b1.state === 'active' && b1.pct === 0 && b1.step === 1, '3.5.13：说过「未能添加」的重来 → 从 0% 走', [b0, b1]);
    /* 没说过的（外面的原因，自己会再来）：停在走到过的地方 */
    const c0 = ins('failed', { item: 'C.mkv', kind: 'file', tag: '', lastStage: 'copy', code: 'dropbox_full', revc: { dropbox_full: 0 }, cur: { tid: 1 }, top: ['copy', 72] }, { tmdb: 9813, note: '传输失败：path/insufficient_space', since: Date.now() - M });
    const cv = await app(c0); await call('POST', '/admin/api/req', { admin: true, body: { id: c0, act: 'retry' } }); const cv2 = await app(c0);
    ok(cv.state === 'active' && cv.pct === 72 && cv2.state === 'active' && cv2.pct === 72, '3.5.13：App 上一直当在进行的，重来不倒退', [cv, cv2, row(c0)]);

    /* 等流量：给时刻；详情页（别人请求的那部）带着，目录不带 */
    await setup(); const back = Date.now() + 9 * 24 * H;
    setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 0, nextAt: Date.now() + H, probeAt: Date.now(), src: 'pikpak', resetAt: back });
    W.versions['movie:9814'] = [{ tid: 1, title: 'A', mb: 1000 }]; W.catalog.movie = [{ id: 9814, title: 'D', year: '2026' }];
    const d = ins('ready', { item: 'D.mkv', kind: 'file', tag: '', wait: 'pktraffic' }, { tmdb: 9814 }), dv = await app(d);
    const [, det] = await call('GET', '/app/detail?src=movie&id=9814', { user: 'u_bob0000001' }), [, cat] = await call('GET', '/app/catalog?src=movie&q=D', { user: 'u_bob0000001' });
    ok(dv.hintCode === 'busy' && dv.hintAt === back && det.req.hintCode === 'busy' && det.req.hintAt === back && cat.items.length > 0 && cat.items.every(x => !x.req || !('hintCode' in x.req) && !('hintAt' in x.req)),
       '3.5.13：等流量的给出哪天接着来；详情页也带，目录不带', { dv, det: det.req, cat: cat.items && cat.items[0] });
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'pk:traffic'"); W.catalog.movie = [];
    await setup();
  }

  /* 3.5.10 关联应用的额度先留给有人请求的 */
  {
    const D1 = 24 * H, bj = (t) => new Date(t + 8 * H), sys = (...ids) => env.DB.db.exec("UPDATE tj_req SET users = '[\"admin\"]' WHERE id IN (" + ids.join(',') + ')');
    const to = (day, hour = 12) => { let d = bj(Date.now()), t = Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), day, hour) - 8 * H; if (t <= Date.now()) t = Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, day, hour) - 8 * H; advance(t - Date.now()); };
    const quota = (apps) => setKv('pk:quota', { tryAt: Date.now() + 90 * D1, src: 'pikpak', used: 1 * T, limit: 4 * T, at: Date.now(), ...(apps ? { apps: { limit: T, at: Date.now(), ...apps } } : {}) });
    const clean = () => env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('pk:quota', 'pk:slow', 'pk:traffic', 'pk:rel')");
    const auto = (n, gb, o = {}, x = {}) => { const id = ins('ready', { item: 'AP' + n + '.mkv', kind: 'file', tag: '', bytes: gb * G, ...o }, x); sys(id); return id; };
    const start = async (day, apps, hour) => { await setup(); clean(); to(day, hour); W.about = null; W.space = [{ remote: 'dropbox:', ok: 1, total: 90 * T, used: T, free: 89 * T }]; quota(apps); W.batchJobs = [9760, 9761]; W.job[9760] = W.job[9761] = { finished: false, success: false, bytes: 1, total: 9e12, speed: 9e6 }; };
    const sent = () => W.batchCalls.flatMap(b => b.items.map(x => x.item)).sort();
    const again = async () => { env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'health'"); advance(M + 1000); await tick(); };

    /* 用了 700 GB：自动的还剩 68 GB；60 的进得去，30 的让一让；真人 200 GB 的照传 */
    await start(5, { used: 700 * G }); let a1 = auto(1, 60), a2 = auto(2, 30), u = ins('ready', { item: 'Person.mkv', kind: 'file', tag: '', bytes: 200 * G });
    await again(); let s = await state();
    ok(sent().join() === 'Person.mkv' && [a1, a2].every(id => row(id).d.wait === 'appshold' && row(id).stage === 'ready' && row(id).note === '关联应用的额度先留给有人请求的，月底最后 6 天再传'), '3.5.10：剩的不够 → 有人请求的照传，自动拉片的让一让', { sent: sent(), a: row(a1), u: row(u) });
    ok(s.reqs.find(r => r.id === a1).wait === 'apps' && !s.reqs.find(r => r.id === a1).hold && !s.reqs.find(r => r.id === a1).errs, '3.5.10：state 里 wait = apps，不算出错', s.reqs.find(r => r.id === a1));
    await start(5, { used: 700 * G }); a1 = auto(1, 60); a2 = auto(2, 30); await again();
    ok(sent().join() === 'AP2.mkv' && row(a1).d.wait === 'appshold', '3.5.10：没有人请求的时候，自动的按剩的放（小的先）', sent());
    /* 开了、传完了还没算进用量的也占着 */
    await start(5, { used: 700 * G }); const dn = ins('done', { item: 'Done.mkv', kind: 'file', bytes: 50 * G }, { since: Date.now() + 1 }); a1 = auto(1, 30); await again();
    ok(!sent().length && row(a1).d.wait === 'appshold', '3.5.10：读额度以后传完的也算进去', row(a1)); env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + dn);

    /* 在传的整部算，不按进度扣 */
    await start(5, { used: 700 * G }); const cp = ins('copy', { item: 'Cp.mkv', kind: 'file', tag: '', bytes: 60 * G, job: 9768, cstart: Date.now() - H }, { next: Date.now() + 99 * H }); env.DB.db.exec('UPDATE tj_req SET pct = 0.9 WHERE id = ' + cp);
    a1 = auto(1, 30); await again(); ok(!sent().length && row(a1).d.wait === 'appshold', '3.5.11：在传的整部算，不按进度凭空多出额度', { s: sent(), r: row(a1) }); env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + cp);
    await start(5, { used: 700 * G }); a1 = auto(1, 70); await again();

    /* 等三个星期不判死；到月底最后 6 天放开、不因为等久了马上放弃 */
    for (let i = 0; i < 16; i++){ advance(D1); quota({ used: 760 * G }); due(a1); await tick(); }
    ok(row(a1).stage === 'ready' && row(a1).d.wait === 'appshold' && !row(a1).d.errs, '3.5.10：等了 16 天不算待太久', row(a1));
    to(27); quota({ used: 700 * G }); due(a1); await again(); await again();
    ok(sent().join() === 'AP1.mkv' && row(a1).stage === 'copy' && row(a1).d.wait !== 'appshold', '3.5.10：月底最后 6 天 → 放开', { r: row(a1), s: sent() });

    /* 跨月：按北京月。上个月的 1 T 不算；UTC 月初（北京 1 日 8 点）不再清一次 */
    await start(1, { used: 1.01 * T }, -1); advance(2 * H); a1 = auto(1, 60); await again();
    ok(sent().join() === 'AP1.mkv', '3.5.10：北京跨了月 → 上个月用满的不算', { s: sent(), t: bj(Date.now()).toISOString() });
    await start(1, { used: 760 * G }, 7); advance(2 * H); a1 = auto(1, 60); await again();
    ok(!sent().length && row(a1).d.wait === 'appshold', '3.5.10：北京 1 日 8 点（UTC 月初）用量不当成 0', { s: sent(), t: bj(Date.now()).toISOString() });

    /* 算不准 = 没有这道闸 */
    for (const [name, apps] of [['没有 apps', null], ['上限 0', { used: 5, limit: 0 }], ['上限小得离谱', { used: 5, limit: 1024 }], ['用量不是数', { used: 'x' }], ['用量是负的', { used: -1 }], ['时间在将来', { used: 900 * G, at: Date.now() + 99 * D1 }], ['没有时间', { used: 900 * G, at: 0 }], ['超了 1.3 倍没变慢', { used: 1.5 * T }]]){
      await start(5, apps); a1 = auto(1, 60); await again();
      ok(sent().join() === 'AP1.mkv', '3.5.10：' + name + ' → 当没有这道闸', { s: sent(), r: row(a1) });
    }
    await start(5, { used: 900 * G }); setKv('pk:quota', 'x'); a1 = auto(1, 60); await again(); ok(sent().join() === 'AP1.mkv', '3.5.10：额度记的是坏的 → 当没有这道闸', sent());

    /* 单个传输那一道：不在分批放行也管；真人的不管；有人跟上了马上放 */
    await start(5, { used: 760 * G }); await cfg({ batch: false });
    const c1 = ins('copy', { item: 'ApSolo.mkv', kind: 'file', tag: '', bytes: 60 * G, vtries: 1 }, { next: 0 }), c2 = ins('copy', { item: 'ApSoloP.mkv', kind: 'file', tag: '', bytes: 60 * G }, { next: 0 }); sys(c1);
    W.copyJobs = [9762, 9763]; W.job[9762] = W.job[9763] = { finished: false, success: false, bytes: 1, total: 9e12, speed: 9e6 };
    await again();
    ok(!copies(0, 'ApSolo.mkv').length && row(c1).d.wait === 'appshold' && !row(c1).d.ctries && copies(0, 'ApSoloP.mkv').length === 1, '3.5.10：单个传输也管，真人的照传', { a: row(c1), p: row(c2) });
    env.DB.db.exec("UPDATE tj_req SET users = json_insert(users, '$[#]', 'u_alice00001') WHERE id = " + c1); due(c1); await again();
    ok(copies(0, 'ApSolo.mkv').length === 1 && !row(c1).d.wait, '3.5.10：有人跟上了 → 马上传', row(c1));
    /* 停住的自动拉片不挡真人的批量；App 上也不把它们算进「等着的」 */
    await start(5, { used: 760 * G }); const c3 = ins('copy', { item: 'Solo3.mkv', kind: 'file', tag: '', bytes: 60 * G }, { next: 0 }); sys(c3); await again();
    a1 = auto(1, 60); await again(); const p1 = ins('ready', { item: 'P1.mkv', kind: 'file', tag: '', bytes: 60 * G }); await again();
    ok(sent().join() === 'P1.mkv' && row(c3).d.wait === 'appshold', '3.5.10：停着的自动拉片不挡有人请求的', { s: sent(), c3: row(c3), p1: row(p1) });

    /* 3.5.11 关联应用的数清得晚：真的去问额度接口，上个月 8.28 T、这个月头一天还是 8.28 T */
    const month0 = () => { const d = bj(Date.now()); return Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), 1) - 8 * H; };
    const ask = async (used) => { W.quota = { base: { download: { total_assets: 4 * T, assets: 1 * T } }, apps_summary: { download: { total_assets: T, assets: used } } }; const q = kv('pk:quota') || {}; delete q.tryAt; setKv('pk:quota', q); await tick(); };
    const lag = async (used2, used1 = 8.28 * T) => { await setup(); clean(); W.space = [{ remote: 'dropbox:', ok: 1, total: 90 * T, used: T, free: 89 * T }]; W.batchJobs = [9765, 9766]; for (const j of [9765, 9766]) W.job[j] = { finished: false, success: false, bytes: 1, total: 9e12, speed: 9e6 };
      to(1, -1); await ask(used1); advance(2 * H); await ask(used2); };
    await lag(8.29 * T);
    const l1 = ins('done', { item: 'L1.mkv', kind: 'file', bytes: 750 * G }, { since: month0() + 10 * M }); a1 = auto(1, 60); a2 = auto(2, 10); u = ins('ready', { item: 'Person.mkv', kind: 'file', tag: '', bytes: 60 * G }); await again();
    ok(sent().join() === 'Person.mkv' && row(a1).d.wait === 'appshold' && (await state()).pkQuota.apps.stale === true && !(await state()).pkQuota.apps.free, '3.5.11：新的一个月、关联应用的数还是上个月的 → 不当成没真的限，从月初数起，有人请求的照传', { s: sent(), r: row(a1), q: (await state()).pkQuota.apps });
    env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + l1);
    /* 跨月的时候正在传的：不知道月初以后读了多少，整部算 */
    await lag(8.29 * T); const l2 = ins('copy', { item: 'L2.mkv', kind: 'file', tag: '', bytes: 740 * G, job: 9767, cstart: month0() - H, cbAt: Date.now() }, { next: Date.now() + 99 * H }); env.DB.db.exec('UPDATE tj_req SET pct = 0.9 WHERE id = ' + l2);
    a1 = auto(1, 60); await again(); ok(!sent().length && row(a1).d.wait === 'appshold', '3.5.11：跨月时正在传的整部算进去', { s: sent(), r: row(a1) });
    env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + l2);
    /* 3.5.12 额度接口坏了：手上是这个月的数就一直拦；还是上个月的，过一天才放开 */
    await start(20, { used: 900 * G, at: 0 }); quota({ used: 900 * G, at: Date.now() - 10 * D1 }); a1 = auto(1, 60); await again();
    ok(!sent().length && row(a1).d.wait === 'appshold', '3.5.12：十天没读到新的、手上是这个月的数 → 照旧拦', { s: sent(), r: row(a1) });
    for (const [h, go1] of [[20, 0], [30, 1]]){
      await start(1, null, -1); quota({ used: 0.9 * T }); const q9 = kv('pk:quota'); advance(h * H); setKv('pk:quota', q9);
      const l4 = ins('done', { item: 'L4.mkv', kind: 'file', bytes: 750 * G }, { since: month0() + M }); a1 = auto(1, 60); await again();
      ok(sent().length === go1 && (go1 || row(a1).d.wait === 'appshold'), '3.5.12：手上还是上个月的数，' + h + ' 小时没读到新的 → ' + (go1 ? '放开' : '先按月初数起的拦'), { s: sent(), r: row(a1) });
      env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + l4);
    }
    /* 上个月用了 1 T、北京 1 日 8 点多才清：没清之前自动的等着；清了以后从那一刻数起，月初那几个小时传的不压着这个月 */
    const late = async () => { await lag(1.0 * T, 1.0 * T); return ins('done', { item: 'L3.mkv', kind: 'file', bytes: 750 * G }, { since: month0() + M }); };
    let l3 = await late(); a1 = auto(1, 60); await again(); const st1 = row(a1).d.wait;
    advance(8 * H); await ask(12 * G); await again(); const q3 = kv('pk:quota');
    ok(st1 === 'appshold' && sent().join() === 'AP1.mkv' && q3.appsFellAt > month0() + 8 * H, '3.5.12：没清之前等着；清了以后从掉下来那一刻数起，接着传', { st1, s: sent(), r: row(a1), q3 });
    env.DB.db.exec('DELETE FROM tj_req WHERE id = ' + l3);
    /* 掉下来的时候正在传的：不整部压着（读到的数里有） */
    l3 = await late(); const l6 = ins('copy', { item: 'L6.mkv', kind: 'file', tag: '', bytes: 500 * G, job: 9769, cstart: Date.now() }, { next: Date.now() + 99 * H });
    advance(8 * H); await ask(1 * G); env.DB.db.exec("UPDATE tj_req SET stage = 'done', since = " + (Date.now() + 1) + ' WHERE id = ' + l6); advance(H + 5 * M); await ask(100 * G); a1 = auto(1, 400); await again();
    ok(sent().join() === 'AP1.mkv', '3.5.12：掉下来的时候正在传的，按读到的数算、不整部压着', { s: sent(), r: row(a1), q: kv('pk:quota') });
    env.DB.db.exec('DELETE FROM tj_req WHERE id IN (' + l3 + ',' + l6 + ')');
    /* 清了以后传的照样算：再传 750 GB 就停，appsFellAt 不跟着往后挪 */
    l3 = await late(); advance(8 * H); await ask(1 * G); const f0 = kv('pk:quota').appsFellAt; advance(2 * H);
    const l5 = ins('done', { item: 'L5.mkv', kind: 'file', bytes: 750 * G }, { since: Date.now() - H }); await ask(20 * G); a1 = auto(1, 60); await again();
    ok(kv('pk:quota').appsFellAt === f0 && !sent().length && row(a1).d.wait === 'appshold', '3.5.12：清了以后传的照样算进去，那一刻只记一次', { s: sent(), r: row(a1), q: kv('pk:quota') });
    env.DB.db.exec('DELETE FROM tj_req WHERE id IN (' + l3 + ',' + l5 + ')');
    await lag(8.29 * T); a1 = auto(1, 900); await again();
    advance(2 * H); await ask(5 * G); env.DB.db.exec('UPDATE tj_req SET data = json_set(data, \'$.bytes\', ' + 60 * G + ') WHERE id = ' + a1); await again();
    ok(row(a1).d.wait !== 'appshold' && !(await state()).pkQuota.apps.stale, '3.5.11：掉下来了 → 按读到的数算', row(a1));
    for (let i = 0; i < 3; i++){ advance(D1); await ask(1.5 * T); }
    a1 = auto(3, 60); await again();
    ok(row(a1).d.wait !== 'appshold' && !(await state()).pkQuota.apps.stale && kv('pk:quota').appsFell > 0, '3.5.11：掉下来过以后又超了 1.3 倍没变慢 → 照旧当没真的限', { r: row(a1), q: kv('pk:quota') });
    await lag(1 * G); a1 = auto(1, 60); await again(); ok(sent().join() === 'AP1.mkv', '3.5.11：按时清零的照常传', { s: sent(), q: kv('pk:quota') });
    W.quota = null;

    /* 3.5.11 清零晚几分钟：月初 3 小时里 30 分钟再探（北京、UTC 都算），平时照老间隔 */
    for (const [name, hour, quick] of [['北京 1 日 0 点', 0, 1], ['UTC 1 日 0 点', 8, 1], ['北京 1 日 14 点', 14, 0], ['北京 5 日', 96 + 12, 0]]){
      await setup(); clean(); to(1, hour); W.over = OVER;
      setKv('pk:traffic', { at: Date.now() - 9 * D1, since: Date.now() - 9 * D1, used: 8 * T, limit: 4 * T, n: 5, nextAt: Date.now() + 5 * H, probeAt: Date.now() - H, src: 'pikpak' });
      const e1 = ins('ready', { item: 'E.mkv', kind: 'file', tag: '', bytes: G, file: video('E.mkv'), wait: 'pktraffic' });
      if (!quick) setKv('pk:traffic', { ...kv('pk:traffic'), nextAt: Date.now() });
      advance(5000); await tick(); const v1 = kv('pk:traffic'); W.over = ''; advance(31 * M); await tick(); const v2 = kv('pk:traffic');
      ok(v1.probeAt > 0 && !v1.off && (quick ? v1.nextAt - v1.probeAt === 30 * M && v2.off > 0 : v1.nextAt - v1.probeAt === (hour < 72 ? 2 : 6) * H && !v2.off), '3.5.11：' + name + ' 没恢复 → ' + (quick ? '30 分钟后再探，恢复了马上接着' : '照老间隔'), { v1, v2 });
    }
    clean(); W.over = '';

    /* 站长手动加的算有人请求的；老数据、不带 hand 的当自动的 */
    const add = async (tmdb, o = {}) => { W.versions['movie:' + tmdb] = [{ tid: tmdb, title: 'H', mb: 60 * 1024 }]; return (await call('POST', '/admin/api/add', { admin: true, body: { src: 'movie', id: tmdb, ...o } }))[1]; };
    await start(5, { used: 760 * G });
    const h1 = (await add(12101, { hand: 1 })).request.id, h2 = (await add(12102, { hand: true })).request.id, n1 = (await add(12103)).request.id, n2 = (await add(12104, { hand: 0 })).request.id;
    const [, uj] = await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'movie', id: 12101, hand: 1 } });
    ok(row(h1).d.hand === 1 && row(h2).d.hand === 1 && !row(n1).d.hand && !row(n2).d.hand && uj.joined === 1 && !('hand' in uj.request), '3.5.10：add 带 hand → 记上；不带的不记；App 上看不到', [row(h1).d, row(n1).d]);
    env.DB.db.exec(`UPDATE tj_req SET stage = 'cancelled' WHERE id IN (${[h1, h2, n1, n2].join(',')})`);
    a1 = auto(1, 60); a2 = auto(2, 60, { hand: 1 }); await again();
    ok(sent().join() === 'AP2.mkv' && row(a1).d.wait === 'appshold' && (await state()).reqs.find(r => r.id === a2).hand === 1, '3.5.10：额度不够 → 手动加的照样传，自动的、没有记号的停', { s: sent(), r: row(a1) });
    /* 先自动后手动：记上，下一轮就放；这一轮正拿着旧数据的存回来也盖不掉 */
    await start(5, { used: 760 * G }); a1 = auto(1, 60, {}, { tmdb: 12105 }); await again(); const w0 = row(a1).d.wait;
    const jn = await add(12105, { hand: 1 }); const h3 = row(a1).d.hand;
    await again();
    ok(w0 === 'appshold' && jn.joined === 1 && h3 === 1 && row(a1).d.hand === 1 && sent().join() === 'AP1.mkv', '3.5.10：先自动后手动 → 记上，下一轮就放', { w0, jn, r: row(a1), s: sent() });
    await start(5, { used: 760 * G }); await cfg({ batch: false }); a1 = ins('copy', { item: 'HandS.mkv', kind: 'file', tag: '', bytes: 60 * G }, { next: 0, tmdb: 12106 }); sys(a1); await again();
    const w1 = row(a1); W.copyJobs = [9764]; W.job[9764] = { finished: false, success: false, bytes: 1, total: 9e12, speed: 9e6 }; await add(12106, { hand: 1 }); await again();
    ok(w1.d.wait === 'appshold' && row(a1).d.job === 9764, '3.5.10：停着的单个传输手动加一次 → 下一轮就传', { w1, r: row(a1) });
    await setup(); clean(); const q1 = ins('queued', { dup: 0 }, { tmdb: 12107, next: 1 }); sys(q1); W.versions['movie:12107'] = [{ tid: 12107, title: 'H', mb: 1000 }];
    let mid = 0; W.hook = async () => { if (!mid && W.push.some(x => x.tid === 12107)){ mid = 1; await add(12107, { hand: 1 }); } };
    const prep = env.DB.batch; env.DB.batch = async function (...x){ if (!mid && row(q1).stage === 'queued' && W.push.some(y => y.tid === 12107)){ mid = 1; await add(12107, { hand: 1 }); } return prep.apply(this, x); };
    await tick(); env.DB.batch = prep; W.hook = null;
    ok(mid === 1 && row(q1).stage === 'download' && row(q1).d.hand === 1 && row(q1).d.task, '3.5.10：推进到一半站长手动加 → 这一轮存回来记号还在、进度也在', { mid, r: row(q1) });
    /* 重来、换号重推、从头来：记号都在 */
    const keepH = async (act, id) => { await call('POST', '/admin/api/req', { admin: true, body: { id, act } }); return row(id).d.hand; };
    const k1 = ins('failed', { hand: 1, lastStage: 'copy', item: 'K1.mkv', kind: 'file' }), k2 = ins('ready', { hand: 1, item: 'K2.mkv', kind: 'file' }), k3 = ins('copy', { hand: 1, item: 'K3.mkv', kind: 'file', tag: '', acct: 'old', cur: { tid: 9, t: 'x', mb: 1000 } }, { next: 0 }); sys(k1, k2, k3);
    const kr = [await keepH('retry', k1), await keepH('reset', k2)]; await tick();
    ok(kr.join() === '1,1' && row(k3).d.hand === 1 && row(k3).d.again === 9, '3.5.10：重试、从头来、换号重推以后记号还在', { kr, r: row(k3) });
    clean(); await setup();
  }

  /* 装不下全部：小的先进能多进几部就用小的 */
  await setup({ space: [{ remote: 'dropbox:', ok: 1, total: 1000 * G, used: 940 * G, free: 60 * G }] });
  ins('ready', { item: 'L0.mkv', kind: 'file', tag: '', bytes: 35 * G }, { since: Date.now() - 20 * M });
  for (const i of [1, 2, 3]) ins('ready', { item: 'L' + i + '.mkv', kind: 'file', tag: '', bytes: 10 * G });
  W.batchJobs = [9988]; W.job[9988] = { finished: false, success: false, bytes: 1, total: 9 };
  await cfg({ batchWait: 5 });
  await tick();
  ok(W.batchCalls.length === 1 && W.batchCalls[0].items.map(x => x.item).join() === 'L1.mkv,L2.mkv,L3.mkv', '3.4.1：装不下全部 → 进得多的那一种', W.batchCalls);

  /* 批量太慢：换一次来源；换过还慢 → 停掉单个传；流量用完时不换到原生接口 */
  const slowB = async (over) => {
    await setup(); if (over) await cfg({ overTraffic: 'webdav' });
    const ids = [0, 1, 2, 3].map(i => ins('ready', { item: 'SL' + i + '.mkv', kind: 'file', tag: '', bytes: 20 * G }));
    if (over) setKv('pk:traffic', { at: Date.now(), since: Date.now(), used: 8 * T, limit: 4 * T, n: 0, nextAt: Date.now() + 99 * H, probeAt: Date.now(), src: 'rclone' });
    W.batchJobs = [9990, 9991]; for (const j of [9990, 9991]) W.job[j] = { finished: false, success: false, bytes: 1e9, total: 80 * G, speed: 3e5, transfers: 0, totalTransfers: 4 };
    setKv('pk:slow', { other: Date.now() });            // 只看 3.4.1 这一条：3.5.2 的「整个来源变慢」先不判
    for (let i = 0; i < 12; i++){ for (const j of [9990, 9991]) W.job[j].bytes += 6e7; await tick(); }
    return ids;
  };
  await slowB(false);
  W.job[9990].finished = true;
  await tick();
  ok(W.stopped.includes(9990) && W.batchCalls.length === 2 && W.batchCalls[1].from === 'pikpak' && W.batchCalls[1].sizeOnly === 1, '3.4.1：批量近 30 分钟不到 2 MB/s、还要 3 小时以上 → 换一次来源', { s: W.stopped, c: W.batchCalls.map(x => x.from) });
  for (let i = 0; i < 13; i++){ W.job[9991].bytes += 6e7; await tick(); }
  ok(W.stopped.includes(9991) && W.batchCalls.length === 2 && env.DB.db.prepare('SELECT stage FROM tj_batch ORDER BY id DESC LIMIT 1').get().stage !== 'copy', '3.4.1：换了还慢 → 停掉，去核对，剩下的单个传', W.stopped);
  await slowB(true);
  ok(!W.stopped.includes(9990) && W.batchCalls.length === 1, '3.4.1：流量用完时不换到原生接口', W.stopped);

  /* 换 PikPak 账号：旧账号上的忘掉文件、同一个规格重推，不算试过；以前没记账号的也认得 */
  await setup();
  W.versions['movie:9991'] = [{ tid: 81, title: 'A', mb: 1000 }, { tid: 82, title: 'B', mb: 1000 }];
  const ac = ins('ready', { item: 'Ac.mkv', file: video('Ac.mkv'), kind: 'file', tag: '', dup: 0, cur: { tid: 82, t: 'B', mb: 1000 }, tried: [] }, { tmdb: 9991 });
  await cfg({ pkUser: 'pk2@x.com', pkPass: 'pkpass' });
  const acct0 = row(ac).d.acct;
  due(ac); await tick();
  const mid = row(ac); due(ac); const p9 = W.push.length; await tick();
  ok(/^[0-9a-f]{8}$/.test(acct0) && !JSON.stringify(mid.d).includes('pk') && (mid.stage === 'queued' || mid.stage === 'download') && !mid.d.item && !(mid.d.tried || []).length && row(ac).stage === 'download' && W.push[W.push.length - 1].tid === 82 && row(ac).d.acct && row(ac).d.acct !== acct0,
     '3.4.1：换了 PikPak 账号 → 同一个规格重推，不算试过；只记散列', { acct0, mid, now: row(ac), p: W.push.slice(p9) });

  /* 管理员 force、reset */
  await setup();
  W.versions['movie:9992'] = [{ tid: 83, title: 'A', mb: 1000 }];
  const [, fo] = await call('POST', '/admin/api/add', { admin: true, body: { src: 'movie', id: 9992, force: 1 } });
  ok(fo.created === 1 && row(fo.request.id).d.dup === 0, '3.4.1：管理员添加 force: 1 → 不核对片库里有没有', fo);
  /* 3.4.2 want：标题写着总集数、不到 want 的不要；重取版本表也筛；不是管理员的不认 */
  W.versions['tv:9993:1'] = [{ tid: 84, title: '全4集', mb: 1, total: 4 }, { tid: 85, title: '全8集', mb: 1, total: 8 }, { tid: 86, title: '没写', mb: 1, total: 0 }];
  const [, wa] = await call('POST', '/admin/api/add', { admin: true, body: { src: 'tv', id: 9993, season: 1, force: 1, want: 8 } });
  const wr = () => row(wa.request.id).d;
  const v0 = wr().vers.map(x => x.tid).join();
  env.DB.db.prepare("UPDATE tj_req SET next = 0, data = json_set(data, '$.versAt', 0) WHERE id = ?").run(wa.request.id);
  await tick();
  /* 同一轮里别的请求（9992）也会推，先后不一定：只看这一条推的是哪几个 */
  const pw = W.push.filter(x => x.tid >= 84 && x.tid <= 86);
  ok(v0 === '85,86' && wr().vers.map(x => x.tid).join() === '85,86' && wr().versAt > 0 && wr().want === 8 && pw.length === 1 && pw[0].tid === 85 && (await state()).forceAdd === 1, '3.4.2：want: 8 → 写着全 4 集的不要，重取版本表也筛；state.forceAdd = 1', { v0, d: wr(), p: W.push });
  W.versions['tv:9994:1'] = [{ tid: 87, title: '全4集', mb: 1, total: 4 }];
  const [w4] = await call('POST', '/admin/api/add', { admin: true, body: { src: 'tv', id: 9994, season: 1, force: 1, want: 8 } });
  const [w2, wj] = await call('POST', '/app/requests', { user: 'u_alice00001', body: { src: 'tv', id: 9994, season: 1, force: 1, want: 8 } });
  ok(w4 === 404 && w2 === 200 && row(wj.request.id).d.want === undefined && row(wj.request.id).d.dup === undefined, '3.4.2：都不够 → 404 none；App 用户带 force / want 不认', { w4, w2 });
  const rf = video('Rs.mkv');
  const rs = ins('failed', { item: 'Rs.mkv', file: rf, kind: 'file', tag: '', lastStage: 'copy', code: 'verify', tried: [1, 2], vtries: 3, cur: { tid: 3 } }, { since: Date.now() });
  const [rc] = await call('POST', '/admin/api/req', { admin: true, body: { id: rs, act: 'reset' } });
  const rr = env.DB.db.prepare('SELECT stage, users, data FROM tj_req WHERE id = ?').get(rs), rd = JSON.parse(rr.data);
  ok(rc === 200 && rr.stage === 'queued' && rr.users === '["u_alice00001"]' && rd.tried.length === 0 && !rd.file && !rd.item && !rd.vtries && W.files.get(rf).trashed, '3.4.1：reset → 回到排队、试过的清零、旧文件丢掉、申请人留着', rr);

  /* ══ 3.5.14 下下来的是别的片子：PikPak 一报名字就比；别的写法（英文名、繁体、日文、乱码、别的规格）不误伤 ══ */
  {
    const ask = async (src, id, vers, season) => { W.versions[src + ':' + id + (src === 'tv' ? ':' + (season || 1) : '')] = vers;
      return (await call('POST', '/admin/api/add', { admin: true, body: { src, id, season: season || 1, force: 1 } }))[1].request.id; };
    const put = (tid, name, kids) => { LAYOUT[tid] = () => [name, kids || [['a.mkv', 5e9]]]; };
    const bads = () => kv('bad:tid') || {};
    const AD = '【更多高清影视请访问 www.example.com】';
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.push.length = 0; W.tasks.clear(); W.check = [];

    /* 还在下就认出来：删任务和文件、记下这个帖子、换下一个规格；别的请求也不再推它 */
    const V = [{ tid: 60001, title: '愚者之夜[简繁英字幕].Fool.Night.2026.1080p.NF.WEB-DL 4.66GB', mb: 4772, res: '1080p' }, { tid: 60002, title: '愚者之夜[中文字幕].Fool.Night.2026.720p.WEB-DL 2.10GB', mb: 2150, res: '720p' }];
    put(60001, AD + '方糖之声[中文字幕].The.Sound.of.Sugar.2021.1080p.WEB-DL'); put(60002, AD + '愚者之夜[中文字幕].Fool.Night.2026.720p.WEB-DL');
    const w1 = await ask('movie', 13001, V);
    await tick();
    const t0 = row(w1).d.task, file0 = row(w1).d.file;
    due(w1); await tick();
    let q = row(w1);
    ok(!W.tasks.has(t0) && W.files.get(file0).trashed && q.d.tried.includes(60001) && bads()['movie:60001'].other === 1 && ['queued', 'download'].includes(q.stage)
       && logs27(w1).some(m => /^放弃 愚者之夜.*：下下来的是别的片子（PikPak 上叫 方糖之声.*），这个帖子的种子不对$/.test(m) && !/example/.test(m.split('PikPak 上叫')[1])),
       '3.5.14：还在下、名字是别的片子 → 不等下完就删掉，记下这个帖子，换下一个规格', { q, log: logs27(w1) });
    due(w1); await tick();
    ok(row(w1).stage === 'download' && row(w1).d.cur.tid === 60002, '3.5.14：接着推下一个规格', row(w1));
    for (const t of [...W.tasks.keys()]) finishTask(t);
    due(w1); await tick();
    ok(row(w1).stage === 'clean' && logs27(w1).filter(m => /别的片子/.test(m)).length === 1, '3.5.14：名字对得上的照常往下走', row(w1));
    const w2 = await ask('movie', 13002, V);
    const p0 = W.push.length; due(w2); await tick();
    ok(W.push.slice(p0).every(x => x.tid !== 60001) && row(w2).d.tried.includes(60001) && logs27(w2).some(m => /^跳过 1 个种子不对的帖子（别的请求下过，下来的是别的片子）/.test(m)) && !logs27(w2).some(m => /没有种子的帖子/.test(m)),
       '3.5.14：别的请求不再推这个帖子，日志说的是种子不对，不是没有种子', { p: W.push.slice(p0), log: logs27(w2) });

    /* 下完才看得到名字的（以前就这样当成对的交出去）；只剩这一个规格 → 说没有能下完的 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.tasks.clear();
    const w3 = await ask('movie', 13003, [{ tid: 60003, title: '末世行者[简繁英字幕].The.Dog.Stars.2026.2160p.BluRay 22.35GB', mb: 22886, res: '2160p' }]);
    put(60003, AD + '夜脊[简繁英字幕].The.Spine.of.Night.2021.1080p.BluRay');
    await tick(); W.tasks.get(row(w3).d.task).file_name = '';
    due(w3); await tick(); const mid3 = row(w3);
    finishTask(mid3.d.task); due(w3); await tick();
    ok(mid3.stage === 'download' && bads()['movie:60003'] && logs27(w3).some(m => /下下来的是别的片子（PikPak 上叫 夜脊/.test(m)), '3.5.14：下完才报名字的，下完那一刻比', { mid3, log: logs27(w3) });
    due(w3); await tick();
    ok(row(w3).stage === 'failed' && row(w3).d.code === 'nores' && !W.tf.some(([op, b]) => op === 'copy' && /夜脊/.test(b.item || '')), '3.5.14：只有这一个规格 → 失败 nores，错的片子没有传', row(w3));

    /* 只有一种文字能比的：清晰度、集数、年份里有两样说不拢才算（还不知道多大）；知道多大时看大小 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.tasks.clear();
    const odd = [
      ['tv', '降世神通：七净土[全13集].Avatar.Seven.Havens.S01.1080p.AMZN.WEB-DL 9.49GB', 9718, AD + '银翼杀手2099[杜比视界版本][全8集].2099.S01.2160p.AMZN.WEB-DL', 0],
      ['tv', '古战场传奇：吾血之亲[全10集].Outlander.Blood.of.My.Blood.S02.2160p.WEB-DL 39.41GB', 40356, AD + '师兄啊师兄[第01-169集][国语音轨+中文字幕].2023.1080p.WEB-DL', 0],
      ['tv', '再婚皇后[全10集].The.Remarried.Empress.S01.2160p.DSNP.WEB-DL 59.28GB', 60703, AD + '归还者的魔法要特别[第08集][中文字幕].1080p.CR.WEB-DL', 0],
      ['movie', '起义[简繁英字幕].2026.2160p.BluRay 20.00GB', 20480, '白雪公主和七个小矮人[简繁英字幕].2026.2160p.BluRay', 4 * G],
    ];
    const fine = [
      ['movie', '铁轨的尽头.Where.the.Tracks.End.2023.1080p.NF.WEBRip 5GB', 5120, 'Where.the.Tracks.End.2023.SPANISH.1080p.NF.WEBRip', 0],
      ['movie', '登峰传奇：丹增诺盖[杜比视界版本].Tenzing.2026.2160p.Apple.TV.WEB-DL 20GB', 20480, AD + '登峰传奇：丹增诺盖[简繁英字幕].Tenzing.2026.1080p.ATVP.WEB-DL', 6 * G],
      ['movie', '英国病人[简繁英字幕].The.English.Patient.1996.2160p.BluRay 24GB', 24576, '英國病人.1996.1080p.BluRay', 0],
      ['movie', '蜘蛛侠：英雄无归.Spider-Man.No.Way.Home.2021.2160p 20GB', 20480, 'Spiderman.No.Way.Home.2021.1080p', 9 * G],
      ['movie', '寄生虫.Parasite.2019.1080p.BluRay 12GB', 12288, 'Gisaengchung.2019.KOREAN.1080p.BluRay', 0],
      ['movie', '寄生虫.Parasite.2019.1080p.BluRay 12GB', 12288, 'Gisaengchung.2017.KOREAN.2160p.BluRay', 12.05 * G],
      ['movie', '某部片.Some.Film.2024.2160p 4GB', 4096, 'a94a8fe5ccb19ba61c4c0873d391e987982fbbd3', 9 * G],
      ['movie', '1917[简繁英字幕].1917.2019.2160p.BluRay 20GB', 20480, '1917.2019.1080p.BluRay', 0],
      ['tv', '鬼灭之刃：柱训练篇[全8集].Demon.Slayer.S04.1080p.NF.WEB-DL 9GB', 9216, '[Group] 鬼滅の刃 柱稽古編 [01-08][720p]', 0],
      ['tv', '许愿吧，精灵[全13集].2160p.NF.WEB-DL 59GB', 60416, 'Genie.Make.a.Wish.S01.2025.2160p.NF.WEB-DL', 0],
      ['tv', '爱，死亡和机器人.第四季[全10集].Love.Death.and.Robots.S04.2160p.NF 10GB', 10240, 'LOVE.DEATH.+.ROBOTS.S04.1080p.NF.WEB-DL', 0],
    ];
    const run = async (list, base) => {
      const ids = [];
      for (const [i, [src, title, mb, name]] of list.entries()){ put(base + i, name); ids.push(await ask(src, base + i, [{ tid: base + i, title, mb, res: '', total: Number((/全(\d+)集/.exec(title) || [])[1]) || 0 }])); }
      for (let k = 0; k < 4; k++){
        await tick();
        list.forEach((x, i) => { const t = W.tasks.get(row(ids[i]).d.task); if (t && x[4]) t.file_size = String(Math.round(x[4])); });
        due(...ids);
      }
      return ids.map(id => logs27(id).some(m => /下下来的是别的片子/.test(m)));
    };
    const o1 = await run(odd, 60100), f1b = await run(fine, 60200);
    ok(o1.every(Boolean), '3.5.14：只有中文能比的，清晰度 / 集数 / 大小也说不拢 → 是别的片子', o1);
    ok(f1b.every(x => !x), '3.5.14：只有英文名、别的规格、繁体、日文、连写、译名、乱码 → 都放过', f1b.map((x, i) => x && fine[i][1]).filter(Boolean));

    /* 剧集核对时再看一眼：名字没法比，看集数；名字对得上的不管 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.tasks.clear(); W.check = [];
    const show = async (id, title, total, name, check) => {
      put(id, name, [['S01E01.mkv', 2e9]]);
      const rid = await ask('tv', id, [{ tid: id, title, mb: 9000, total }]);
      await tick(); finishTask(row(rid).d.task); due(rid); await tick();
      const at = row(rid).stage; W.check = [check]; if (at === 'check'){ due(rid); await tick(); }
      W.check = [];
      return { at, r: row(rid), log: logs27(rid) };
    };
    const vv = (k, total, vids, bytes) => ({ k, total, vids, have: [], miss: [], ongoing: false, ...(bytes ? { bytes } : {}) });
    const s1 = await show(60301, '仙人[全12集].1080p.WEB-DL 8.79GB', 12, 'Season.1', vv('ok', 10, 10));
    const s2 = await show(60302, '仙人二[全10集].1080p.WEB-DL 8.79GB', 10, 'Season.1', vv('ok', 10, 338));
    const s3 = await show(60303, '仙人三[全10集].1080p.WEB-DL 8.79GB', 10, 'Season.1', vv('ok', 10, 20));
    const s4 = await show(60304, '日本三国[全12集].Sangoku.S01.1080p.WEB-DL 8.79GB', 12, '日本三国.S01.1080p', vv('ok', 24, 24));
    ok([s1, s2, s3, s4].every(x => x.at === 'check') && s1.log.some(m => /下下来的是别的片子（PikPak 上叫 Season\.1，它自己写着全 10 集，帖子说全 12 集）/.test(m)) && s2.log.some(m => /里面有 338 个视频，帖子说全 10 集/.test(m)) && bads()['tv:60301'] && bads()['tv:60302'],
       '3.5.14：文件夹自己写的集数和帖子说的不一样、视频比集数多出一大截 → 不收', [s1.log, s2.log]);
    ok([s3, s4].every(x => x.r.stage === 'rename' || x.r.stage === 'ready' || x.r.stage === 'copy'), '3.5.14：一集两个文件、名字对得上只是集数多 → 照收', [s3, s4]);
    W.aired['60305:1'] = { total: 10, aired: 10 }; W.aired['60306:1'] = { total: 8, aired: 8 };
    const s5 = await show(60305, '同乐者[全10集].Pluribus.S01.1080p.WEB-DL 8.79GB', 10, '同乐者[全8集].Pluribus.S01.1080p', vv('ok', 8, 8));
    const s6 = await show(60306, '同乐者[全10集].Pluribus.S01.1080p.WEB-DL 8.79GB', 10, '同乐者[全8集].Pluribus.S01.1080p', vv('ok', 8, 8));
    ok(s5.log.some(m => /不完整：文件夹写着全 8 集，帖子说全 10 集/.test(m)) && !bads()['tv:60305'] && !s6.log.some(m => /不完整/.test(m)) && s6.r.stage !== 'queued',
       '3.5.14：是同一部、集数写得少：TMDB 也说播了更多集才当成没下全', [s5.log, s6.log]);
    const s7 = await show(60307, '仙人七[全10集].1080p.WEB-DL 8.79GB', 10, '魔法学院[全10集].1080p', vv('ok', 10, 10, 3 * G));
    ok(s7.log.some(m => /下下来的是别的片子（PikPak 上叫 魔法学院/.test(m)), '3.5.14：核对时知道整季多大了：片名对不上、大小也差得远 → 不收', s7);
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.tasks.clear(); W.check = [];
  }

  /* ══ 3.5.14 等着传的再问一次索引库：以前它把别的片子的帖子认到这一部名下，下来的和帖子对得上，名字比不出来 ══ */
  {
    const asks = () => W.fitAsk || 0;
    const still = async () => { await setup(); await call('POST', '/admin/api/cfg', { admin: true, body: { copyHold: { why: '先不传' } } });      // 不让凑批那一步开一批
      W.hook = (u) => { if (u.pathname === '/api/link/versions'){ W.fitAsk = asks() + 1; if (W.lbOut) return J({ error: 'x' }, 502); } return null; }; };
    await still(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.push.length = 0; W.tasks.clear();
    const G2 = { tid: 60402, title: '超级无敌掌门狗：最强复仇鹅[简繁英字幕].Wallace.Gromit.2024.1080p.WEB-DL 5.00GB', mb: 5120, res: '1080p' };
    const BAD = '敌[简繁字幕].Teki.Cometh.2024.1080p.BluRay';
    LAYOUT[60402] = () => [G2.title.replace(/ [\d.]+GB$/, ''), [['a.mkv', 5e9]]];
    const hold = (id, tid, t, d = {}) => { const f = video(t + '.mkv');
      return [ins('ready', { item: t + '.mkv', file: f, kind: 'file', tag: '', fname: t + '.mkv', cur: { tid, t, mb: 9000 }, vers: [{ tid, t, mb: 9000 }], versAt: Date.now(), ...d }, { src: 'movie', tmdb: id, title: '超级无敌掌门狗：最强复仇鹅', next: 0 }), f]; };
    W.versions['movie:13101'] = [{ tid: 60401, title: BAD, mb: 9000 }, G2];

    /* 老版本的索引库（不带 fit）：照常等着传，6 小时里不再问 */
    const [g1, gf1] = hold(13101, 60401, BAD);
    await tick(); const n1 = asks(); due(g1); await tick();
    ok(n1 === 1 && asks() === 1 && row(g1).stage !== 'queued' && !W.files.get(gf1).trashed && !row(g1).d.versFit, '3.5.14：老版本的索引库说不出来 → 照常等着传，过 6 小时再问', { n1, n: asks(), r: row(g1) });
    /* 新版本说这个帖子是别的片子：删掉、换新的版本表、推对的那个 */
    W.fit = { 'movie:13101': [{ tid: 60401, title: BAD, why: 'other', whyText: '帖子写的是别的片', at: 0 }] };
    W.versions['movie:13101'] = [G2];
    env.DB.db.prepare("UPDATE tj_req SET next = 0, data = json_set(data, '$.fitAt', ?) WHERE id = ?").run(Date.now() - 7 * 36e5, g1);
    await tick(); due(g1); await tick();
    let q = row(g1);
    ok(W.files.get(gf1).trashed && logs27(g1).some(m => /影片库以前把这个帖子认错了，它是别的片子/.test(m)) && q.stage === 'download' && q.d.cur.tid === 60402 && q.d.versFit === 1 && !q.d.fitAt,
       '3.5.14：等着传的那个是别的片子 → 扔掉，按新的版本表推对的那个', { q, log: logs27(g1) });
    ok(W.push.some(x => x.tid === 60402 && x.t === G2.title), '3.5.14：推送带上帖子标题（索引库拿它和种子里的名字比）', W.push);
    /* 推的那张表就是筛过的：清洗好了直接等着传，不再问 */
    const n2 = asks(); for (const t of [...W.tasks.keys()]) finishTask(t);
    for (let k = 0; k < 4; k++){ due(g1); await tick(); }
    ok(asks() === n2 && !['queued', 'download'].includes(row(g1).stage), '3.5.14：版本表来的时候就筛过的不再问', { n2, n: asks(), r: row(g1) });

    /* 没事的问一次就够；说不准的（doubt）不动它；索引库连不上不算错、这一轮只问一次；一轮最多问 3 条 */
    await still(); W.fit = {}; W.fitAsk = 0;
    W.versions['movie:13102'] = [{ tid: 60411, title: 'X', mb: 1 }]; W.versions['movie:13103'] = [{ tid: 60412, title: 'X', mb: 1, doubt: 1 }];
    const [g2] = hold(13102, 60411, '某部片二.2024.1080p'), [g3] = hold(13103, 60412, '某部片三.2024.1080p');
    await tick(); const n3 = asks(); due(g2, g3); await tick();
    ok(n3 === 2 && asks() === 2 && row(g2).d.versFit === 1 && !row(g3).d.versFit && [g2, g3].every(x => row(x).stage !== 'queued'), '3.5.14：没事的记下来；说不准的照常等着传', { n3, n: asks(), a: row(g2).d, b: row(g3).d });
    await still(); W.fit = {}; W.fitAsk = 0; W.lbOut = 1;
    const many = [13111, 13112, 13113, 13114, 13115].map((id, i) => { W.versions['movie:' + id] = [{ tid: 60420 + i, title: 'X', mb: 1 }]; return hold(id, 60420 + i, '某部片' + id + '.2024.1080p')[0]; });
    await tick();
    ok(asks() <= 2 && many.every(x => row(x).stage !== 'queued' && row(x).stage !== 'failed' && !row(x).d.errs), '3.5.14：索引库连不上 → 不算出错，这一轮不再问', { n: asks(), r: many.map(x => row(x)) });
    await still(); W.fit = {}; W.fitAsk = 0; W.lbOut = 0;
    many.length = 0; for (let i = 0; i < 5; i++) many.push(hold(13111 + i, 60420 + i, '某部片' + i + '.2024.1080p')[0]);
    await tick();
    ok(asks() === 3, '3.5.14：一轮最多问 3 条', asks());
    W.hook = null; W.fit = null; W.lbOut = 0;
    await call('POST', '/admin/api/cfg', { admin: true, body: { copyHold: null } });
  }

  /* ══ 3.5.14 名字没有扩展名、其实就是那部片：补上接着走；1 小时一直 0% 的规格过几天再试一次 ══ */
  {
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.renames = [];
    const T5 = '当世界静止时[简繁英字幕].When.the.World.Stands.Still.2026.1080p.DSNP.WEB-DL.DDP.5.1.H.264-GROUP';
    const film = (o = {}) => { const id = video(o.name || T5, o.parent || 'AUTO', o.size ?? 5325043317); Object.assign(W.files.get(id), o.raw || {}); return id; };
    const cur = (tid, mb) => ({ tid, t: T5 + ' 4.91GB', mb: mb ?? 5028 });
    const cl = (file, tid, more) => ins('clean', { file, fkind: 'file', fname: T5, cur: cur(tid), vers: [cur(tid), { tid: tid + 1, t: '第二个', mb: 900 }], versAt: Date.now(), ...more }, { next: 0 });
    const a1 = cl(film(), 61001);                                                                                   // 大小对得上，没写类型
    const a2 = cl(film({ size: 2 * G, raw: { mime_type: 'video/mp4', file_category: 'VIDEO' } }), 61003);            // PikPak 说是 mp4
    const a3 = cl(film({ size: 2 * G, raw: { mime_type: 'application/octet-stream' } }), 61005);                    // 只有四成大，又没说是视频
    const a4 = cl(film({ name: T5 + '.zip' }), 61007);                                                              // 压缩包
    const a5 = cl(film({ size: 3e6, raw: { mime_type: 'video/mp4' } }), 61009);                                     // 广告片
    const fd = pkFolderWith(T5, [[T5, 5325043317], ['最新地址.txt', 100], ['更多影片.mp4', 9e6]]), a6 = cl(fd, 61011, { fkind: 'dir' });     // 文件夹里最大的那个没有扩展名
    W.files.get(fd).phase = 'PHASE_TYPE_COMPLETE';
    const fd8 = pkFolderWith(T5 + ' 2', [[T5 + '.mkv', 5325043317], ['整包', 5.6e9]]), a8 = cl(fd8, 61015, { fkind: 'dir' });                // 有正常的影片，旁边还有一个更大的不知道是什么
    W.files.get(fd8).phase = 'PHASE_TYPE_COMPLETE';
    await tick(); await tick();
    const it = (id) => row(id).d.item || '';
    ok(/H\.264-GROUP\.\[auto-m\d+-r\d+\]\.mkv$/.test(it(a8)) && !logs27(a8).some(m => /没有扩展名/.test(m)), '3.5.14：文件夹里有正常的影片，就不拿旁边那个更大的、不知道是什么的', { r: row(a8), log: logs27(a8) });
    ok(/H\.264-GROUP\.\[auto-m\d+-r\d+\]\.mkv$/.test(it(a1)) && ['ready', 'copy'].includes(row(a1).stage) && logs27(a1).some(m => /^名字没有扩展名，可就是那部片（没有扩展名，没写类型，4\.96 GB）：改名 .*\.mkv$/.test(m)),
       '3.5.14：下来的单个文件没有扩展名、大小和帖子写的一样 → 补上 .mkv 接着走', { r: row(a1), log: logs27(a1) });
    ok(/\.mp4$/.test(it(a2)) && /\.mkv$/.test(it(a6)) && W.files.get(fd).trashed, '3.5.14：PikPak 说是 mp4 的补 .mp4；文件夹里最大的那个没有扩展名的也认', [row(a2), row(a6)]);
    ok([a3, a4, a5].every(id => !it(id) && row(id).d.tried.length >= 1) && logs27(a3).some(m => /下下来的不是视频文件（没有扩展名，application\/octet-stream，2\.00 GB）/.test(m)) && logs27(a4).some(m => /不是视频文件（\.zip，/.test(m)) && logs27(a5).some(m => /不是视频文件（没有扩展名，video\/mp4，0\.00 GB）/.test(m)),
       '3.5.14：小得多的、压缩包、广告片照样不要，日志写明类型和大小', [a3, a4, a5].map(id => logs27(id)));
    W.renameDeny = true;
    const a7 = cl(film(), 61013); await tick();
    W.renameDeny = false;
    ok(!it(a7) && row(a7).d.tried.includes(61013) && logs27(a7).some(m => /PikPak 又不让改名/.test(m)), '3.5.14：PikPak 不让改名 → 换规格，不一直卡着', { r: row(a7), log: logs27(a7) });

    /* 0%：1 天那次不试，3 天、7 天那两次再试；种子不对的、再试时因为别的不行的不再试 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('bad:tid', 'zero:log')"); W.tasks.clear(); W.push.length = 0;
    const D = 24 * H, Z = [{ tid: 62001, title: '花岗岩港甲', mb: 900 }, { tid: 62002, title: '花岗岩港乙', mb: 900 }, { tid: 62003, title: '花岗岩港丙', mb: 900 }];
    W.versions['movie:62000'] = Z;
    setKv('bad:tid', { 'movie:62002': { at: Date.now() + 9 * D, why: '种子是别的片子', other: 1 } });
    const z1 = ins('download', { cur: { tid: 62001, t: '花岗岩港甲', mb: 900 }, vers: Z.map(x => ({ tid: x.tid, t: x.title, mb: x.mb })), versAt: Date.now(), tried: [62002, 62003], zero: [62002], pmax: 0, task: 'TZ' }, { tmdb: 62000, next: 0, since: Date.now() - 61 * M });
    W.tasks.set('TZ', { id: 'TZ', phase: 'PHASE_TYPE_RUNNING', progress: 0, file_id: film({ name: '花岗岩港甲' }), file_name: '花岗岩港甲' });
    await tick(); due(z1); await tick();
    const zr = row(z1);
    ok(zr.stage === 'failed' && zr.d.code === 'nores' && zr.d.zero.join() === '62002,62001', '3.5.14：1 小时一直 0% 换掉的记在 zero 里', zr);
    const look = async (days) => { env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'revive'"); const p0 = W.push.length; advance(days * D); await tick(); await tick(); return W.push.slice(p0).map(x => x.tid).filter(x => x > 62000 && x < 62100); };
    const l1 = await look(1.1), n1 = row(z1).d.revc.nores;
    const l2 = await look(3.1), r2 = row(z1);
    ok(l1.length === 0 && n1 === 1 && l2.join() === '62001' && r2.stage === 'download' && r2.d.cur.tid === 62001 && !r2.d.tried.includes(62001) && logs27(z1).some(m => /自己重来（nores 第 2 \/ 5 次/.test(m)),
       '3.5.14：第二次（3 天）看索引时 0% 的那个再试一次；种子不对的、下过不行的不试', { l1, l2, r2 });
    /* 3.5.15：再试的时候 App 上还是「暂时没有片源」（说过一次就够了）；真下起来才变成进行中 */
    const app62 = async () => { const v = (await call('GET', '/app/requests', { user: 'u_alice00001' }))[1].items.find(x => x.id === z1); return v && [v.stage, v.state, v.hintCode].join('|'); };
    const h1 = await app62(); W.tasks.get(r2.d.task).progress = 4; due(z1); await tick(); const h2 = await app62();
    ok(h1 === 'failed|failed|nores' && /^download\|active/.test(h2) && !row(z1).d.hush, '3.5.15：0% 的再试一次，App 上不动；真下起来了才变成进行中', { h1, h2 });
    /* 这一次是别的原因不行（不是视频）→ 从 zero 里划掉，7 天那次不再试 */
    const zf = W.files.get(W.tasks.get(r2.d.task).file_id); zf.name = 'x.zip'; zf.kind = 'drive#file'; W.tasks.get(r2.d.task).file_name = 'x.zip'; finishTask(r2.d.task);
    due(z1); await tick(); due(z1); await tick(); due(z1); await tick();
    const r3 = row(z1), l3 = await look(7.1);
    ok(r3.stage === 'failed' && !(r3.d.zero || []).includes(62001) && r3.d.tried.includes(62001) && l3.length === 0, '3.5.14：再试时因为别的不行的，之后不再试', { r3, l3 });

    /* 以前的没记在 zero 里：每小时收拾那一次从日志里补，只做一次 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('bad:tid', 'zero:log', 'tidy2')");
    setKv('ext:log', 1);
    const old1 = ins('failed', { code: 'nores', lastStage: 'queued', tried: [63001, 63002], vers: [{ tid: 63001, t: '老的甲' }, { tid: 63002, t: '老的乙' }] }, { since: Date.now() - H });
    for (const m of ['放弃 老的甲：云下载 1 小时还是 0%（多半是死种）', '放弃 老的乙：下下来的不是视频文件']) env.DB.db.prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').run(old1, Date.now() - H, m);
    await tick();
    ok(row(old1).stage === 'failed' && (row(old1).d.zero || []).join() === '63001' && kv('zero:log') === 1, '3.5.14：以前 0% 换掉的从日志里补上', row(old1));

    /* 3.5.15：以前因为名字没有扩展名、当成「不是视频」扔掉的（《当世界静止时》）：放回去再来一次，只做一次。压缩包（日志带类型）、后来又请求过的不放 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('bad:tid', 'tidy2', 'ext:log')"); W.push.length = 0;
    const T64 = n => ({ tid: 64000 + n, title: '老片' + n, mb: 900 });
    const mk64 = (n, msg, x = {}) => { W.versions['movie:' + (64000 + n)] = [T64(n)]; const id = ins('failed', { code: 'nores', lastStage: 'queued', tried: [64000 + n], vers: [{ tid: 64000 + n, t: '老片' + n, mb: 900 }] }, { tmdb: 64000 + n, since: Date.now() - H, ...x }); env.DB.db.prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').run(id, Date.now() - H, '放弃 老片' + n + '：' + msg); return id; };
    const e1 = mk64(1, '下下来的不是视频文件'), e2 = mk64(2, '下下来的不是视频文件（.zip，application/zip，0.90 GB）'), e3 = mk64(3, '云下载 1 小时还是 0%（多半是死种）');
    const e4 = mk64(4, '下下来的不是视频文件'), e5 = ins('done', { lib: 1 }, { tmdb: 64004 });
    await tick(); due(e1); await tick();
    ok(row(e1).stage === 'download' && row(e1).d.cur.tid === 64001 && logs27(e1).some(m => /自己重来：上次下下来的那个文件名字没有扩展名/.test(m)) && kv('ext:log') === 1, '3.5.15：以前没有扩展名被扔掉的自己再来一次', { r: row(e1), log: logs27(e1) });
    ok([e2, e3, e4].every(id => row(id).stage === 'failed') && W.push.every(x => ![64002, 64003, 64004].includes(x.tid)), '3.5.15：压缩包、死种、后来又请求过的不动', [e2, e3, e4].map(row));
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'tidy2'"); const e6 = mk64(6, '下下来的不是视频文件'); await tick();
    ok(row(e6).stage === 'failed', '3.5.15：只做一次', row(e6));
    /* 3.5.18：整理停在一句写错的查询上：记进 oops、状态里看得到；五分钟里同一个错只记一次；断网、预算这类的不记；一天没再错就没有了 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('tidy2', 'zero:log', 'oops')");
    const prep = env.DB.prepare; let bad = 'D1_ERROR: LIKE or GLOB pattern too complex: SQLITE_ERROR';
    const st18 = async () => (await call('GET', '/admin/api/state', { admin: true }))[1].oops;
    env.DB.prepare = function(q){ if (bad && /云下载 1 小时还是 0%/.test(q)) throw new Error(bad); return prep.call(this, q); };
    await tick(); const o1 = await st18(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'tidy2'"); await tick(); const o2 = await st18();
    advance(61 * 60e3); await tick(); const o3 = await st18();
    ok(o1 && o1.length === 1 && o1[0].step === '流量、额度和整理' && o1[0].n === 1 && /too complex/.test(o1[0].msg) && o2[0].n === 1 && o3[0].n === 2 && o3[0].first === o1[0].first, '3.5.18：程序自己的错记下来，状态里看得到', [o1, o2, o3]);
    env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('tidy2', 'oops')"); bad = 'D1_ERROR: D1 DB is overloaded. Requests queued for too long.'; await tick(); const o4 = await st18();
    bad = ''; env.DB.prepare = prep; env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'tidy2'"); await tick();
    ok(o4 === undefined && (await st18()) === undefined && kv('zero:log') === 1, '3.5.18：数据库忙这类自己会好的不记；好了以后照常做完', o4);
    /* 3.5.15：12-03 论坛登录坏了、把所有规格都当成「没有种子附件」烧光的也放回去；那以后真没种子的不放 */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('bad:tid', 'tidy2', 'ext:log')"); W.push.length = 0;
    const bad3 = (n, at) => { const v = [1, 2].map(i => ({ tid: 65000 + n * 10 + i, title: '那天的' + n + i, mb: 900 })); W.versions['movie:' + (65000 + n)] = v; const id = ins('failed', { code: 'nores', lastStage: 'queued', tried: v.map(x => x.tid), vers: v.map(x => ({ tid: x.tid, t: x.title, mb: x.mb })) }, { tmdb: 65000 + n, since: Date.now() - H }); for (const x of v) env.DB.db.prepare('INSERT INTO tj_log (rid, at, msg) VALUES (?, ?, ?)').run(id, at, '推不了 ' + x.title + '：该帖没有种子附件，也没有磁力链接'); return id; };
    const b1 = bad3(1, Date.UTC(2026, 11, 3, 4, 51)), b2 = bad3(2, Date.UTC(2026, 11, 20));
    await tick(); due(b1); await tick();
    ok(row(b1).stage === 'download' && row(b1).d.cur.tid === 65011 && logs27(b1).some(m => /自己重来：上次论坛登录坏了/.test(m)) && row(b2).stage === 'failed', '3.5.15：论坛登录坏了那一阵烧光规格的自己再来一次，真没种子的不动', [row(b1), row(b2), logs27(b1)]);
    /* 3.5.15：片库列不出来的格式：电影换下一个规格；剧集看传输回的 unplay */
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'");
    const t1 = cl(film({ name: T5 + '.ts' }), 61021), t2 = cl(pkFolderWith(T5 + ' 3', [[T5 + '.m2ts', 5325043317], ['x.nfo', 10]]), 61023, { fkind: 'dir' }), t3 = cl(film({ name: T5 + '.MKV' }), 61025);
    W.files.get(row(t2).d.file).phase = 'PHASE_TYPE_COMPLETE';
    await tick(); await tick();
    ok([t1, t2].every(id => !it(id) && row(id).d.tried.length >= 1) && logs27(t1).some(m => /片库放不了这种文件（\.ts）/.test(m)) && logs27(t2).some(m => /片库放不了这种文件（\.m2ts）/.test(m)) && /\.MKV$/.test(it(t3)), '3.5.15：片库列不出来的格式（.ts、.m2ts…）换下一个规格，大写的 .MKV 照收', [t1, t2, t3].map(id => [row(id).stage, logs27(id)]));
    env.DB.db.exec("DELETE FROM tj_kv WHERE k = 'bad:tid'"); W.tasks.clear();
  }

  /* ══ 3.5.14 传完了片库却看不到（传输换了 Dropbox、片库还读旧的）：state.unseen；当「找不到了」的片库又有了就自己接着追 ══ */
  {
    await setup(); env.DB.db.exec('DELETE FROM tj_log');
    const lib0 = W.lib, MB1 = 1048576;
    W.lib = { mode: 'on', seen: new Set(), where: {} };
    /* 传完了、自动通过了、片库还没收录的一季 */
    const fin = (n, o = {}, x = {}) => {
      const id = ins('done', { item: '', kind: 'dir', sub: 'ram2', ready: Date.now(), libTries: 0, bytes: 900 * MB1, ...o }, { next: Date.now() + M, ...x });
      const tag = '[auto-tv' + (252000 + n) + 's1-r' + id + ']', d = row(id).d;
      env.DB.db.prepare("UPDATE tj_req SET src = 'tv', tmdb = ?, season = 1, data = ? WHERE id = ?").run(252000 + n, JSON.stringify({ ...d, item: '第' + n + '部.S01.' + tag, tag }), id);
      return id;
    };
    const go = async (min) => { for (let i = 0; i < min; i += 30){ advance(30 * M + 1000); await tick(); } };
    const t0 = Date.now(), u1 = fin(1); advance(5 * M); const u2 = fin(2);
    advance(M); await tick();
    ok((await state()).unseen === null && row(u1).d.libNo > 0, '3.5.14：刚传完、还不到一小时的：不算看不到', { s: (await state()).unseen, r: row(u1) });
    await go(90);
    let s = await state();
    ok(s.unseen && s.unseen.late.join() === [u1, u2].join(), '3.5.15：还没有比它们晚到又列出来的 → late 里都有', s.unseen);
    const u3 = fin(3); W.lib.where[String(u3)] = { path: '/auto/ram2/' + row(u3).d.item, auto: true, kind: 'tv', ready: true }; await go(30); s = await state();
    ok(row(u3).d.lib > 0 && s.unseen && s.unseen.n === 2 && s.unseen.late.length === 0, '3.5.15：比它们晚到的片库列出来了 → late 是空的（是那两部自己的问题）', { u: s.unseen, r: row(u3) });
    ok(s.unseen && s.unseen.n === 2 && s.unseen.ids.join() === [u1, u2].join() && s.unseen.since === row(u1).d.ready && s.unseen.since - t0 < 1000,
       '3.5.14：一个多小时了、片库正常回答却还是没有 → state.unseen = { n, since, ids }', s.unseen);
    /* 片库问不成、锁着、拿旧回答的：不说 */
    W.lib.mode = 'down'; await go(30); s = await state();
    const down = s.unseen;
    W.lib.mode = 'on'; await go(60); const back = (await state()).unseen;
    W.hook = (u) => u.host === 'stream.cuven.online' ? J({ error: 'locked' }, 423) : null; await go(30); const locked = (await state()).unseen;
    W.hook = null; await go(30); const back2 = (await state()).unseen;
    W.lib.stale = 1; await go(30); const stale = (await state()).unseen; W.lib.stale = 0;
    ok(down === null && back && back.n === 2 && locked === null && back2 && back2.n === 2 && stale === null, '3.5.14：片库连不上、锁着、列不出 Dropbox 拿旧回答的时候不算；好了照样说', { down, back, locked, back2, stale });
    /* 从来没收录过的不当「找不到了」 */
    await go(300);
    ok(!row(u1).d.home && !row(u1).d.tmiss && !logs27(u1).some(m => /找不到追踪码/.test(m)) && (await state()).reqs.find(x => x.id === u1).home === '', '3.5.14：片库从来没收录过的，不当「改了名或删了」', { r: row(u1), log: logs27(u1) });
    /* 片库换过来了：半小时里自己看见，不用等 6 小时一次的催 */
    advance(30 * H); await tick(); await tick();
    ok(row(u1).next > Date.now() + 5 * H && (await state()).unseen.n === 2, '3.5.14：一天以后 6 小时催一次，照样列在 unseen 里', row(u1));
    for (const id of [u1, u2]) W.lib.where[String(id)] = { path: '/auto/ram2/' + row(id).d.item, auto: true, kind: 'tv', ready: true };
    await go(30); s = await state();
    ok(s.unseen === null && [u1, u2].every(id => row(id).d.lib > 0 && row(id).next === 0 && !row(id).d.libNo && logs27(id).some(m => /^片库已收录 → 可以播放了：\/auto\/ram2\//.test(m))),
       '3.5.14：片库读得到以后半小时里自己变成已收录，unseen 清掉', { u: s.unseen, r: row(u1), log: logs27(u1) });

    /* 3.5.16：刚传完就换了 Dropbox：传输那边（新号）一个都没有、片库在原来那个号的 /auto 里列得出这一部 → 算到了，不从 PikPak 再传一遍。片库没列出来的、文件名不一样的、挪到别处的、剧集照旧补 */
    await setup(); W.verifyNone = new Set();
    const vf = (n, where, o = {}) => { const id = ins('verify', { kind: 'file', bytes: 5 * G, cstart: 1, file: 'F' + n, ...o }, { tmdb: 66000 + n, next: 0 }), tag = '[auto-m' + (66000 + n) + '-r' + id + ']', item = 'Swap' + n + '.' + tag + (o.kind === 'dir' ? '' : '.mkv');
      env.DB.db.prepare('UPDATE tj_req SET data = ? WHERE id = ?').run(JSON.stringify({ ...row(id).d, item, tag }), id); W.verifyNone.add(item); if (where) W.lib.where[String(id)] = { auto: true, kind: 'movie', path: '/auto/' + item, ...where(item) }; return id; };
    const v1 = vf(1, () => ({})), v2 = vf(2, null), v3 = vf(3, i => ({ path: '/auto/别的 ' + i })), v4 = vf(4, i => ({ path: '/ram/' + i, auto: false })), v5 = vf(5, () => ({}), { kind: 'dir', sub: 'ram2' });
    await tick();
    ok(['purge', 'done', 'release'].includes(row(v1).stage) && logs27(v1).some(m => /片库在原来那个号的 \/auto 里列得出来：算到了，不重传/.test(m)), '3.5.16：换号之前就传完的，片库列得出来就算到了，不重传', { r: row(v1), log: logs27(v1) });
    ok([v2, v3, v4, v5].every(id => !logs27(id).some(m => /算到了，不重传/.test(m)) && !['purge', 'done', 'release'].includes(row(id).stage)), '3.5.16：片库没列出来的、名字不一样的、不在 /auto 的、剧集照旧补传', [v2, v3, v4, v5].map(id => [row(id).stage, logs27(id)]));
    delete W.verifyNone; W.lib.where = {};

    /* 以前已经当「找不到了」的：3 小时一次一起问；片库从来没收录过的（线上那几部）和收录过又没了的都认，最多看 30 天 */
    await setup(); W.lib.where = {};
    const g1 = fin(11, { home: { gone: 1, at: Date.now() }, tmiss: 6, libTries: 40 }, { next: Date.now() + 5 * H });                             // 从来没收录过，还在 6 小时催一次
    const g2 = fin(12, { home: { gone: 1, at: Date.now() }, tmiss: 6, lib: Date.now() }, { next: 0 });
    const g3 = fin(13, { home: { gone: 1, at: Date.now() }, tmiss: 6, lib: Date.now() }, { next: 0 });
    const g4 = fin(14, { home: { gone: 1, at: Date.now() }, tmiss: 6, lib: Date.now() }, { next: 0, since: Date.now() - 31 * 24 * H });            // 31 天前的
    const many = []; for (let i = 0; i < 105; i++) many.push(fin(100 + i, { home: { gone: 1, at: Date.now() }, tmiss: 6, lib: Date.now() }, { next: 0 }));
    ok((await state()).reqs.find(x => x.id === g1).home === '片库还没收录' && /找不到了/.test((await state()).reqs.find(x => x.id === g2).home), '3.5.14：面板上从来没收录过的写「片库还没收录」');
    W.sync = []; await tick(); await go(150);
    const asks = W.sync.filter(x => x.codes.length > 40);
    ok(asks.length === 1 && asks[0].codes.length === 100 && !asks[0].codes.includes(String(g4)) && row(g2).d.home.gone === 1, '3.5.14：当「找不到了」的一次最多问 100 个、3 小时里只问一次，30 天以前的不问', W.sync.map(x => x.codes.length));
    W.lib.where[String(g1)] = { path: '/auto/ram2/' + row(g1).d.item, auto: true, kind: 'tv', ready: true };
    W.lib.where[String(g2)] = { path: '/auto/ram2/' + row(g2).d.item, auto: true, kind: 'tv', ready: true };
    W.lib.where[String(g3)] = { path: '/ram2/' + row(g3).d.item, auto: false, kind: 'tv', ready: true };
    const upd = env.DB.db.prepare('SELECT updated FROM tj_req WHERE id = ?').get(g2).updated;
    await go(420);
    ok(row(g1).d.lib > 0 && row(g1).next === 0 && !row(g1).d.home && !row(g1).d.tmiss && logs27(g1).some(m => /^片库已收录/.test(m)), '3.5.14：从来没收录过又当成「找不到了」的：片库有了就变成已收录', { r: row(g1), log: logs27(g1) });
    ok(!row(g2).d.home && !row(g2).d.tmiss && logs27(g2).some(m => /又找到了追踪码 .*，接着追踪：\/auto\/ram2\//.test(m)) && row(g3).d.home.path.startsWith('/ram2/') && logs27(g3).some(m => /工作人员已归档：\/ram2\//.test(m)),
       '3.5.14：收录过又没了的：又有了接着追踪；已经挪进片库的记下归宿', { a: row(g2), b: row(g3), l: [logs27(g2), logs27(g3)] });
    ok(env.DB.db.prepare('SELECT updated FROM tj_req WHERE id = ?').get(g2).updated === upd, '3.5.14：重新追踪只改记录，App 上的时间不跳');
    W.lib.where[String(g2)] = { path: '/ram2/' + row(g2).d.item, auto: false, kind: 'tv', ready: true };
    await go(90);
    ok((row(g2).d.home || {}).path === W.lib.where[String(g2)].path, '3.5.14：接着追踪以后工作人员归档了照样认得', row(g2));
    W.lib = lib0; W.hook = null; env.DB.db.exec('DELETE FROM tj_req');
  }

  /* ══ 3.5.14 停用的账户不是没了：失败的请求照旧等着，账户恢复以后接着来 ══ */
  {
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k LIKE 'gone:%' OR k LIKE 'u:%'");
    const P = 'u_Paused000001', Q9 = 'u_Gone00000001', R9 = 'u_Back00000001';
    W.acct = { [P]: 'paused', [R9]: 'active' };
    const fail = (user, x = {}) => { const id = ins('failed', { code: 'nores', lastStage: 'queued', tried: [1], vers: [{ tid: 1, t: 'x' }], revEnd: 1 }, { since: Date.now() - 5 * 24 * H, ...x });
      env.DB.db.prepare('UPDATE tj_req SET users = ? WHERE id = ?').run(JSON.stringify([user]), id); return id; };
    const hour = async () => { env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('tidy2', 'revive', 'health')"); await tick(); };
    const p1 = fail(P), q1 = fail(Q9), r1 = fail(R9);
    setKv('gone:' + R9, { n: 2, at: Date.now() - 3 * 24 * H });                    // 停用那几天问到过两次「没有」，现在恢复了
    let asks = 0; W.hook = (u) => { if (u.host === 'security.cuven.us') asks++; };
    await hour(); await hour();
    ok(asks === 3 && [p1, q1, r1].every(id => row(id).stage === 'failed'), '3.5.14：三个账户各问一次，问过的一天里不重复问', { asks, s: [p1, q1, r1].map(id => row(id).stage) });
    for (let i = 0; i < 9; i++){ advance(24 * H); await hour(); }
    ok(row(p1).stage === 'failed' && !row(p1).d.nouser && row(r1).stage === 'failed' && row(q1).stage === 'cancelled' && row(q1).d.nouser === 1,
       '3.5.14：停用了 9 天的不当「没了」；以前记着没了、现在在的也不收；真没了的照样收起来', [row(p1), row(r1), row(q1)]);
    W.versions['movie:64001'] = [{ tid: 64001, title: '花岗岩港丁', mb: 900 }];
    const [s1] = await call('POST', '/app/requests', { user: P, body: { src: 'movie', id: 64001 } });
    W.acct[P] = 'active';
    setKv('gone:' + P, { n: 1, at: Date.now() });
    const [s2, j2] = await call('POST', '/app/requests', { user: P, body: { src: 'movie', id: 64001 } });
    ok(s1 === 401 && s2 === 200 && j2.created === 1 && kv('gone:' + P) === null, '3.5.14：停用的时候不能加新的，恢复了马上能加；以前问到的「没有」作废', { s1, s2, j2 });
    W.hook = null; W.acct = {}; env.DB.db.exec("DELETE FROM tj_kv WHERE k LIKE 'gone:%' OR k LIKE 'u:%'"); env.DB.db.exec('DELETE FROM tj_req');
  }

  /* ══ 3.5.14 「我的请求」、提交、凑批进度先认人：编号的样子得对、账户得在、一小时再问一次；带登录令牌的以令牌为准；一天新加的有上限 ══ */
  {
    await setup(); env.DB.db.exec("DELETE FROM tj_kv WHERE k LIKE 'gone:%' OR k LIKE 'u:%'"); env.DB.db.exec('DELETE FROM tj_log');
    const A = 'u_Zhao0000001', B9 = 'u_Qian0000001', st = async (m, p, o) => (await call(m, p, o))[0];
    W.acct = { [A]: 'active', [B9]: 'active' };
    const seen5 = ins('ready', { item: 'Z.mkv' }, { next: Date.now() + H });
    env.DB.db.prepare('UPDATE tj_req SET users = ? WHERE id = ?').run('["admin","laowang","u_Nobody000001"]', seen5);
    const reads = async (user, headers) => [await st('GET', '/app/requests', { user, headers }), await st('GET', '/app/flow', { user, headers })];
    const bad = []; for (const u of ['admin', 'laowang', 'u_Nobody000001', 'u_x', '%00']) bad.push(await reads(u), [await st('POST', '/app/requests', { user: u, body: { src: 'movie', id: 550 } }), await st('POST', '/app/requests/batch', { user: u, body: { items: [{ src: 'movie', id: 550 }] } })]);
    ok(bad.flat().every(x => x === 401), '3.5.14：写 admin、老用户名、编的编号 → 看不了也加不了', bad);
    ok((await reads()).join() === '401,401' && (await reads(A)).join() === '200,200' && (await call('GET', '/app/requests', { user: A }))[1].items.length === 0, '3.5.14：没登录的照旧 401，真账户照常看自己的');
    /* 问到「在」的管一小时；账户服务问不成的时候，7 天里问到过的照旧 */
    let asks = 0; W.hook = (u) => { if (u.host === 'security.cuven.us') asks++; };
    await reads(A); W.acct[A] = 'paused'; const c1 = await reads(A), n1 = asks;
    advance(H + M); const c2 = await reads(A);
    ok(n1 === 0 && c1.join() === '200,200' && c2.join() === '401,401' && kv('u:' + A) === null, '3.5.14：问到「在」的一小时里不再问；停用以后最多一小时就进不来（以前 7 天）', { n1, c1, c2 });
    W.acct[A] = 'active'; await reads(A); advance(3 * 24 * H);
    const oops = []; for (const how of [() => J({ error: 'x' }, 503), () => J({ error: 'not_found' }, 404), () => J('<html>'), () => { throw new Error('down'); }]){
      W.hook = (u) => u.host === 'security.cuven.us' ? how() : null; oops.push(await st('GET', '/app/requests', { user: A }), await st('GET', '/app/requests', { user: B9 })); }
    ok(oops.join() === '200,503,200,503,200,503,200,503', '3.5.14：账户服务问不成：7 天里认过的照常用，没认过的回 503 稍后再试', oops);
    W.hook = null; setKv('u:' + A, 1);
    ok((await reads(A)).join() === '200,200' && kv('u:' + A) > 1, '3.5.14：老版本记的「在」（1）重新问一次');

    /* 带登录令牌的（下一版 App）：绑了 SECURITY 才认 */
    const got = []; let down = 0;
    const T5 = (t, u, h) => ({ user: u, headers: { authorization: 'Bearer ' + t, 'user-agent': 'Cuven/99 iPhone', 'cf-connecting-ip': '203.0.113.7', ...h } });
    ok((await st('GET', '/app/requests', T5('tok-b', A))) === 200, '3.5.14：没绑账户服务：令牌当没带，照编号认');
    env.SECURITY = { fetch: async (url, init) => { const h = new Headers(init.headers); got.push([url, h.get('authorization'), h.get('user-agent'), h.get('cf-connecting-ip')]);
      if (down) throw new Error('down');
      const id = { 'Bearer tok-a': A, 'Bearer tok-b': B9 }[h.get('authorization')];
      return id ? J({ user: { id, name: 'x' }, session: {} }) : J({ error: { code: 'unauthorized' } }, 401); } };
    const t1 = [await st('GET', '/app/requests', T5('tok-a', A)), await st('GET', '/app/flow', T5('tok-a', A)), await st('GET', '/app/requests', T5('tok-a', undefined))];
    ok(t1.join() === '200,200,200' && got.length === 1 && got[0].join() === 'https://security.cuven.us/v1/me,Bearer tok-a,Cuven/99 iPhone,203.0.113.7', '3.5.14：带令牌的问一次账户服务，设备的 User-Agent 和 IP 原样带上；5 分钟里不重复问', { t1, got });
    const t2 = [await st('GET', '/app/requests', T5('tok-b', A)), await st('GET', '/app/requests', T5('bad', A)), await st('POST', '/app/requests/batch', { ...T5('tok-b', A), body: { items: [{ src: 'movie', id: 65001 }] } })];
    down = 1; const t3 = [await st('GET', '/app/requests', T5('tok-c', A)), await st('GET', '/app/requests', T5('tok-c', undefined)), await st('GET', '/app/requests', T5('tok-c', 'admin'))]; down = 0;
    W.versions['movie:65002'] = [{ tid: 65002, title: '花岗岩港戊', mb: 900 }];
    const [t4, j4] = await call('POST', '/app/requests', { ...T5('tok-b', undefined), body: { src: 'movie', id: 65002 } });
    ok(t2.join() === '401,401,401' && t3.join() === '200,503,401' && t4 === 200 && JSON.parse(env.DB.db.prepare('SELECT users FROM tj_req WHERE id = ?').get(j4.request.id).users).join() === B9,
       '3.5.14：令牌和编号对不上、令牌不对的不收；账户服务问不成照编号认；加的请求记在令牌那个人名下', { t2, t3, t4, j4 });
    const all5 = JSON.stringify([env.DB.db.prepare('SELECT k, v FROM tj_kv').all(), env.DB.db.prepare('SELECT msg FROM tj_log').all()]);
    ok(!/tok-[abc]/.test(all5), '3.5.14：令牌不存、不进日志');
    delete env.SECURITY;

    /* 一天新加的：100 部；跟上别人的、别人的、站长的不算 */
    env.DB.db.exec('DELETE FROM tj_req');
    for (let i = 0; i < 99; i++){ const id = ins('done', {}, { tmdb: 66000 + i, since: Date.now() - H }); env.DB.db.prepare('UPDATE tj_req SET users = ?, created = ? WHERE id = ?').run(JSON.stringify([A, B9]), Date.now() - H, id); }
    const live5 = ins('queued', {}, { tmdb: 66200, next: Date.now() + 99 * H });
    const add = (user, ...ids) => call('POST', '/app/requests/batch', { user, body: { items: ids.map(id => ({ src: 'movie', id })) } });
    const [, d1] = await add(A, 66200, 66201, 66202), [, d2] = await add(B9, 66203);
    const [s3, j3] = await call('POST', '/app/requests', { user: A, body: { src: 'movie', id: 66204 } });
    ok(d1.items.map(x => x.result + (x.cap || '')).join() === 'joined,created,limitday' && d2.items[0].result === 'created' && s3 === 429 && j3.cap === 'day' && j3.error.startsWith('现在排队的请求太多'),
       '3.5.14：一个账户 24 小时里最多新加 100 部；跟上别人的不算，别人加的不受影响', { d1, d2, s3, j3 });
    W.versions['movie:66205'] = [{ tid: 66205, title: 'x', mb: 1 }]; W.versions['movie:66206'] = [{ tid: 66206, title: 'x', mb: 1 }];
    const [s4] = await call('POST', '/admin/api/add', { admin: true, body: { src: 'movie', id: 66205 } });
    advance(24 * H); const [s5] = await call('POST', '/app/requests', { user: A, body: { src: 'movie', id: 66206 } });
    ok(s4 === 200 && s5 === 200, '3.5.14：站长加的不限；过了一天又能加', { s4, s5 });
    W.acct = {}; W.hook = null; env.DB.db.exec("DELETE FROM tj_kv WHERE k LIKE 'gone:%' OR k LIKE 'u:%'"); env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_log');
  }

  await setup();
  env.DB.db.exec('DELETE FROM tj_req'); env.DB.db.exec('DELETE FROM tj_batch'); env.DB.db.exec("DELETE FROM tj_kv WHERE k IN ('sp:full', 'pk:traffic')");
  W.caps = ['sub', 'batch']; W.dsts = null; W.space = null; W.about = null; W.quota = null; W.copyJobs = []; W.batchJobs = [];
}

/* ── 共用的 D1：别人的表原样不动，自己的表缺的列补上了 ── */
{
  const theirs = env.DB.db.prepare("SELECT v FROM kv WHERE k = 'theirs'").get();
  const kvCols = env.DB.db.prepare('PRAGMA table_info(kv)').all().map(c => c.name);
  const logCols = env.DB.db.prepare('PRAGMA table_info(log)').all().map(c => c.name);
  ok(theirs && theirs.v === 'keep me' && kvCols.join() === 'k,v' && logCols.join() === 'id,line', '共用的 D1：别人的 kv / log 表一点没动', { kvCols, logCols });
  const tjCols = env.DB.db.prepare('PRAGMA table_info(tj_kv)').all().map(c => c.name);
  ok(tjCols.includes('exp'), '缺 exp 列的 tj_kv 自己补上了', tjCols);
}

/* 2.9：开着智能凑批跑完了，再开一个子进程把它关掉（TJ_SMART=0）从头跑一遍：关了就该和 2.8 一模一样，2.8 以前的检查照原样过。
   子进程那一遍的 ✗ 前面加「（关了智能凑批）」，两遍的数加在一起 */
if (!process.env.TJ_SMART){
  const [sub, ...more] = await Promise.all(KIDS);
  const out = String(sub.stdout || '');
  for (const line of out.split('\n')) if (line.startsWith('✗')) console.log('（关了智能凑批）' + line);
  const m = /(\d+) 项通过，(\d+) 项失败/.exec(out);
  if (m){ pass += +m[1]; failN += +m[2]; }
  else { failN++; console.log('✗ 关了智能凑批的那一遍没跑完', String(sub.stderr || '').split('\n').filter(l => !/ExperimentalWarning|trace-warnings/.test(l)).slice(-12).join('\n')); }
  for (const x of more){
    for (const line of x.stdout.split('\n')) if (line.startsWith('✗')) console.log(line);
    const k = /没人看的时候（(\w+)）：(\d+) 项通过，(\d+) 项失败/.exec(x.stdout);
    if (k){ pass += +k[2]; failN += +k[3]; } else { failN++; console.log('✗ 没人看的时候没跑完', x.stderr.slice(-1500)); }
  }
  console.log(`\n智能凑批开着的一遍 + 关了（2.8 的样子）的一遍${m ? '（关了的那一遍：' + m[1] + ' 项通过，' + m[2] + ' 项失败）' : ''}`);
}
console.log(`\n请求添加 Worker：${pass} 项通过，${failN} 项失败`);
process.exit(failN ? 1 : 0);
