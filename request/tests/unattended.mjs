// 没人看的时候（3.5）：node request/tests/unattended.mjs [cases | soak]
// 模拟的外部世界是「会动」的：云下载、传输要花时间，文件有大小，故障可以开关。全程只跑定时任务，不碰任何管理接口（除了一开始填账号）。
// cases = 每一种故障从坏掉到自己恢复；soak = 30 天长跑，随机混故障。run.mjs 会一起跑这两样。
import { DatabaseSync } from 'node:sqlite';
let pass = 0, failN = 0;
const ok = (c, name, x) => { if (c) pass++; else { failN++; console.log('✗', name, x === undefined ? '' : JSON.stringify(x).slice(0, 1500)); } };
const realNow = Date.now, T0 = Math.floor(realNow() / 3600e3) * 3600e3;
let CLOCK = T0;
Date.now = () => CLOCK;
let SEED = Number(process.env.SEED) || 7;
const rnd = () => (SEED = (SEED * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
const mathRandom = Math.random; Math.random = rnd;
const M = 60e3, H = 3600e3, D = 24 * H, G = 1073741824;
const quiet = console.error; console.error = (...a) => { if (process.env.LOUD) quiet(...a); };

/** 线上的 D1：LIKE / GLOB 一个模式最多 50 个字节，超了就报错（本地的 SQLite 是 5 万）。照线上的来：3.5.15 有一句写长了，本地全过、线上每次都停在那儿 */
const d1Like = (sql) => { for (const m of String(sql).matchAll(/\b(?:LIKE|GLOB)\s+'((?:[^']|'')*)'/gi)) if (Buffer.byteLength(m[1]) > 50) throw new Error('D1_ERROR: LIKE or GLOB pattern too complex: SQLITE_ERROR'); };
class D1 {
  constructor(w){ this.db = new DatabaseSync(':memory:'); this.w = w; }
  prepare(sql){
    d1Like(sql);
    const db = this.db, st = { args: [], bind(...a){ st.args = a; return st; },
      async first(){ return db.prepare(sql).get(...st.args) ?? null; }, async all(){ return { results: db.prepare(sql).all(...st.args) }; },
      async run(){ const r = db.prepare(sql).run(...st.args); return { meta: { changes: Number(r.changes), last_row_id: Number(r.lastInsertRowid) } }; } };
    return st;
  }
  async batch(l){ if (this.w.f.d1) throw new Error('D1_ERROR: database is locked'); const o = []; for (const s of l) o.push(await s.run()); return o; }
}
const J = (o, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { 'content-type': 'application/json' } });
const OVER = '{"title":"Downstream Traffic 4.10 T has exceeded the limit 4 T"}';

/** 一个新的世界 */
async function world(){
  const w = { f: {}, files: new Map(), tasks: new Map(), dbx: new Map(), jobs: new Map(), seq: 1, pushes: [], read: 0, tids: {}, landed: [], opened: 0 };
  const newAuto = () => { w.auto = 'A' + w.seq++; w.files.set(w.auto, { id: w.auto, name: 'auto', kind: 'drive#folder', parent_id: '', size: '0', phase: 'PHASE_TYPE_COMPLETE', trashed: false }); };
  newAuto();
  const live = (f) => { for (let x = f; x; x = w.files.get(x.parent_id)) if (x.trashed) return false; return true; };
  const kids = (p) => [...w.files.values()].filter(f => f.parent_id === p && !f.trashed);
  const inAuto = (name, sub) => { const p = sub ? (kids(w.auto).find(f => f.name === sub) || {}).id : w.auto; return p && kids(p).find(f => f.name === name); };
  const bytesOf = (f) => f.kind === 'drive#folder' ? kids(f.id).reduce((s, x) => s + bytesOf(x), 0) : Number(f.size);
  const key = (x) => (x.sub ? x.sub + '/' : '') + x.item;
  const used = () => [...w.dbx.values()].reduce((a, b) => a + b, 0);
  w.killAuto = () => { w.files.get(w.auto).trashed = true; newAuto(); };
  w.restart = () => { for (const j of w.jobs.values()) j.lost = 1; };
  /* 开一个传输作业：50 MB/s（w.f.slow = 'webdav' | 'all'：那个来源每个文件 100 KB/s）；开的那一刻来源不在就报找不到 */
  /* w.f.slowAll = 1：整个账号一共 100 KB/s，在传的几路分 */
  const lanes = () => Math.max(1, [...w.jobs.values()].filter(j => j.parts && !j.res && !j.lost && !j.stop).reduce((a, j) => a + j.left, 0));
  const rate = (j) => w.f.stall ? 0 : w.f.slow === 'all' && w.f.slowAll ? 100 * 1024 * j.left / w.lanes : w.f.slow === 'all' || w.f.slow === 'webdav' && j.from !== 'pikpak' || w.f.slow === 'native' && j.from === 'pikpak' ? (w.f.kbps || 100) * 1024 * j.left : 50 * 1048576;
  const move = (j) => { if (!j.res && !j.lost && !j.stop){ j.pos = Math.min(j.total, (j.pos || 0) + rate(j) * (CLOCK - (j.seen || j.at)) / 1000); w.busy = (w.busy || 0) + (CLOCK - (j.seen || j.at)) * j.left / H; if (rate(j) < 1e7) w.crawl = (w.crawl || 0) + (CLOCK - (j.seen || j.at)) * j.left / H; } j.seen = CLOCK; return j.pos || 0; };
  w.advance = () => { w.lanes = lanes(); for (const j of w.jobs.values()) if (!j.res) move(j); };
  const open = (items, from) => {
    w.opened++;
    const id = w.seq++, parts = items.map(x => { const f = inAuto(x.item, x.sub); return { k: key(x), size: f ? bytesOf(f) : -1 }; });
    const need = parts.filter(p => p.size > 0 && w.dbx.get(p.k) !== p.size).reduce((s, p) => s + p.size, 0);
    const left = Math.max(1, parts.filter(p => p.size > 0 && w.dbx.get(p.k) !== p.size).length);
    w.jobs.set(id, { id, at: CLOCK, parts, total: need, from: from || 'webdav', left });
    w.from = { ...(w.from || {}), [from || 'webdav']: ((w.from || {})[from || 'webdav'] || 0) + 1 };
    return id;
  };
  const poll = (id) => {
    const j = w.jobs.get(id);
    if (!j || j.lost) return { finished: false, missing: true };
    if (j.res) return j.res;
    if (j.cut) return (j.res = { finished: true, success: false, error: 'sync/copy: context canceled', bytes: 1e8, total: j.total });
    const bytes = Math.round(move(j)), sp = rate(j);
    const end = (error, b) => { w.read += b; return (j.res = { finished: true, success: !error, error: error || '', bytes: b, total: j.total, speed: 0, transfers: error ? 0 : j.parts.length, totalTransfers: j.parts.length }); };
    if (w.f.traffic) return end('failed to open source object: can\'t download: Error "monthly_download_size_exceeded" (3): ' + OVER, 0);
    if (w.f.captcha) return end('can\'t download: Error "captcha_invalid" (9): Verification code is invalid', 0);
    if (w.f.dbxAuth) return end('upload failed: expired_access_token/', 0);
    if (w.f.jobErr) return end('connection reset by peer', Math.min(bytes, 1e8));
    if (j.parts.some(p => p.size < 0)) return end('error reading source: directory not found', 0);
    if (w.f.full) return end('upload failed: path/insufficient_space', bytes);
    if (j.stop) return end('job stopped', bytes);
    if (bytes < j.total || CLOCK - j.at < 30e3 || w.f.stall) return { finished: false, success: false, bytes: w.f.stall ? 0 : bytes, total: j.total, speed: w.f.stall ? 0 : sp, transfers: 0, totalTransfers: j.parts.length, eta: 60 };
    for (const p of j.parts) w.dbx.set(p.k, w.f.badCopy ? p.size - 1 : p.size);
    return end('', j.total);
  };
  w.fetch = async (url, init = {}) => {
    const u = new URL(url), p = u.pathname, m = (init.method || 'GET').toUpperCase(), body = init.body ? JSON.parse(init.body) : null;
    if (u.host === 'lb.cuven.us'){
      if (w.f.lb401) return J({ error: '口令不正确' }, 401);
      if (w.f.lb500) return J({ error: 'boom' }, 500);
      if (w.f.lbHold) return J({ error: 'PikPak 登录冷却中', pk: 1, auth: 1 }, 503);
      if (p === '/api/link/versions'){
        const k = u.searchParams.get('src') + ':' + u.searchParams.get('id'), items = w.tids[k];
        return items ? J({ title: 'T' + k, year: '2020', poster: '/p.jpg', items }) : J({ error: '没有' }, 404);
      }
      if (p === '/api/pikpush'){
        const it = body.items[0], par = w.files.get(body.parent);
        if (!par || !live(par)) return J({ error: '目标文件夹不在了', gone: 1, items: [] }, 404);
        const v = Object.values(w.tids).flat().find(x => x.tid === it.tid), tv = u.searchParams.get('src') === 'tv';
        const fid = 'F' + w.seq++, name = 'Rel.' + it.tid + (tv ? '.S01' : '.2020') + '.1080p', size = v.mb * 1048576;
        w.files.set(fid, { id: fid, name, kind: 'drive#folder', parent_id: body.parent, size: '0', phase: 'PHASE_TYPE_RUNNING', trashed: false });
        for (const [n, s] of tv ? [['E01.mkv', size / 2], ['E02.mkv', size / 2]] : [[name + '.mkv', size], ['ad.txt', 9]]){ const id = 'v' + w.seq++; w.files.set(id, { id, name: n, kind: 'drive#file', parent_id: fid, size: String(Math.round(s)), phase: 'PHASE_TYPE_COMPLETE', trashed: false }); }
        const task = 'T' + w.seq++;
        w.tasks.set(task, { id: task, phase: 'PHASE_TYPE_RUNNING', progress: 0, file_id: fid, file_name: name, at: CLOCK, dead: v.dead });
        w.pushes.push({ tid: it.tid, at: CLOCK });
        return J({ items: [{ tid: it.tid, ok: 1, task, name, file: fid, fileName: name }], ok: 1, stop: '' });
      }
      if (p === '/api/pikpak'){
        const par = u.searchParams.get('parent') || '';
        if (u.searchParams.get('do') === 'mkdir'){ const id = 'D' + w.seq++; w.files.set(id, { id, name: body.name, kind: 'drive#folder', parent_id: body.parent, size: '0', phase: 'PHASE_TYPE_COMPLETE', trashed: false }); return J({ id, name: body.name }); }
        if (par && (!w.files.get(par) || !live(w.files.get(par)))) return J({ error: '文件夹不在了', gone: 1 }, 404);
        return J({ folders: kids(par).filter(f => f.kind === 'drive#folder').map(f => ({ id: f.id, name: f.name })) });
      }
    }
    if (u.host === 'transfer.cuven.us'){
      const op = p.replace('/api/link/', '');
      if (w.f.tf401) return J({ error: '口令不对' }, 401);
      if (w.f.tf502) return J({ error: 'HTTP 523' }, 502);
      if (w.f.sw && ['copy', 'batch-copy', 'rename', 'organize', 'check', 'verify', 'batch-verify', 'purge', 'batch-purge', 'pikpak-probe'].includes(op)){ w.sw = (w.sw || 0) + 1; return J({ code: 'switching', retry: 1, error: '在换 PikPak 账号，换完再来' }, 503); }
      if (w.f.remote && op !== 'ping') return J({ error: 'didn\'t find section in config file ("pikpak")' }, 422);
      const f = body.item ? inAuto(body.item, body.sub) : null;
      const cmp = (x) => { const s = inAuto(x.item, x.sub), d = w.dbx.get(key(x)); const src = s ? bytesOf(s) : 0, n = s && d === src;
        return { ok: n ? 1 : 0, src: s ? { count: 1, bytes: src } : { count: 0, bytes: 0, err: 'object not found' }, dst: { count: d ? 1 : 0, bytes: d || 0 }, missing: d ? [] : ['x'], missingCount: d ? 0 : 1, differ: [], differCount: d && !n ? 1 : 0, extra: 0 }; };
      switch (op){
        case 'ping': return J({ ok: 1, caps: ['sub', 'batch', 'xf', 'dst', 'drop', 'probe'], tv: 'ram2', dsts: ['dropbox:'] });
        case 'about': { const t = 10240 * G; return J({ dropboxes: [{ remote: 'dropbox:', ok: 1, total: t, used: w.f.fullKnown ? t + 1 : Math.min(used(), 5000 * G), free: w.f.fullKnown ? 9e18 : t - Math.min(used(), 5000 * G) }] }); }
        case 'organize': case 'check': case 'rename': {
          const d = inAuto(body.dir, body.sub);
          if (!d || w.f.blind) return J({ error: 'error in ListJSON: directory not found' }, 422);
          if (op === 'organize') return J({ deleted: [], failed: [] });
          if (op === 'check') return J({ k: 'ok', total: 2, vids: 2, miss: [], bytes: bytesOf(d) });
          if (w.f.rename) return J({ error: 'rename refused' }, 422);
          const name = 'Show.' + body.dir.replace(/^Show\./, ''); d.name = name; const id = w.seq++; w.jobs.set(id, { id, res: { finished: true, success: true, bytes: 1, total: 1 } }); return J({ name, jobid: id });
        }
        case 'copy': return J({ jobid: open([body], body.from) });
        case 'batch-copy': {
          const old = [...w.jobs.values()].find(j => j.key === body.key && !j.lost && !j.res && !j.stop);
          if (old) return J({ jobid: old.id, reused: true });
          const id = open(body.items, body.from), j = w.jobs.get(id); j.key = body.key; return J({ jobid: id, total: j.total, files: j.parts.length });
        }
        case 'job': return J(poll(body.jobid)); case 'jobs': return J({ jobs: Object.fromEntries(body.ids.map(i => [i, poll(i)])) });
        case 'stop': { const j = w.jobs.get(body.jobid); if (j && !j.stop && !j.res){ w.read += move(j); j.stop = 1; w.stops = (w.stops || 0) + 1; } return J({ ok: 1 }); }
        case 'pikpak-probe': return J(w.f.traffic ? { ok: 0, error: 'monthly_download_size_exceeded: ' + OVER } : w.f.captcha ? { ok: 0, verify: 1, error: 'captcha_invalid' } : (w.probes = (w.probes || 0) + 1, CLOCK += ['all', 'native'].includes(w.f.slow) && !w.f.fastProbe ? 20e3 : 2e3, { ok: 1, bytes: ['all', 'native'].includes(w.f.slow) && !w.f.fastProbe ? 1900000 : 2097152 }));
        case 'verify': { const r = cmp(body); return r.src.err ? J({ error: 'PikPak 那边没有这个文件了：' + body.item, side: 'src' }, 422) : J(r); }
        case 'batch-verify': return J({ results: Object.fromEntries(body.items.map(x => [key(x), cmp(x)])) });
        case 'purge': if (w.f.purge) return J({ error: 'permission denied' }, 422); if (f) f.trashed = true; w.landed.push(key(body)); return J({ ok: 1 });
        case 'batch-purge': return J({ results: Object.fromEntries(body.items.map(x => { if (w.f.purge) return [key(x), { error: 'permission denied' }]; const g = inAuto(x.item, x.sub); if (g) g.trashed = true; w.landed.push(key(x)); return [key(x), { ok: 1 }]; })) });
        case 'drop': w.dbx.delete(key(body)); if (w.f.badCopy === 'once') w.f.badCopy = 0; return J({ ok: 1 });
        case 'exists': return J({ exists: body.items ? {} : 0 });
      }
      return J({ error: 'tf 404 ' + op }, 404);
    }
    if (u.host === 'stream.cuven.online'){
      if (p === '/api/tmdb/season') return J({ episodes: [{ ep: 1, air_date: '2020-01-01' }, { ep: 2, air_date: '2020-01-02' }] });
      if (w.f.lib401) return J({ error: 'locked' }, 401);
      if (w.f.lib500) return J({ error: 'x' }, 500);
      const names = new Set([...w.dbx.keys()].map(k => k.split('/').pop()));
      return J({ ok: true, root: '/auto', has: Object.fromEntries(u.searchParams.getAll('item').map(n => [n, names.has(n)])), where: {}, found: {}, tvSub: 'ram2' });
    }
    if (u.host === 'user.mypikpak.com'){
      if (p.endsWith('/captcha/init')) return J({ captcha_token: 'ct' });
      if (w.f.pkLogin) return J({ error: 'invalid_account_or_password' }, 400);
      return J({ access_token: 'AT', refresh_token: 'RT', sub: 'S', expires_in: 7200 });
    }
    if (u.host === 'api-drive.mypikpak.com'){
      if (w.f.pk500) return J({ error: 'internal' }, 500);
      if (w.f.pkLogin) return J({ error: 'unauthenticated', error_code: 16 }, 401);
      if (p === '/drive/v1/about') return J({ quota: { limit: String(10240 * G), usage: String(w.f.pkFull ? 10239 * G : 100 * G) } });
      if (p === '/vip/v1/quantity/list') return J({ transfer: { download: { total_assets: 0, assets: 0 } }, ...(w.f.apps ? { apps_summary: { download: { total_assets: 1099511627776, assets: w.f.apps * 1099511627776 } }, clients: [] } : {}) });
      if (p === '/drive/v1/tasks' && m === 'GET'){
        for (const [id, t] of [...w.tasks]) if (!t.dead){ t.progress = Math.min(99, (CLOCK - t.at) / (20 * M) * 100); if (CLOCK - t.at >= 20 * M){ w.tasks.delete(id); const f = w.files.get(t.file_id); if (f) f.phase = 'PHASE_TYPE_COMPLETE'; } }
        return J({ tasks: [...w.tasks.values()] });
      }
      if (p === '/drive/v1/tasks'){ for (const id of u.searchParams.getAll('task_ids')){ const t = w.tasks.get(id); w.tasks.delete(id); if (t && u.searchParams.get('delete_files') === 'true'){ const f = w.files.get(t.file_id); if (f) f.trashed = true; } } return J({}); }
      if (p.startsWith('/drive/v1/files/')){
        const f = w.files.get(decodeURIComponent(p.slice(16)));
        if (!f) return J({ error: 'file_not_found', error_code: 3 }, 404);
        if (m === 'PATCH'){ f.name = body.name; return J(f); }
        if (w.f.traffic && f.kind === 'drive#file') return J({ error: 'monthly_download_size_exceeded', error_code: 3, error_description: OVER }, 400);
        return J({ ...f, trashed: !live(f) });
      }
      if (p === '/drive/v1/files') return J({ files: kids(u.searchParams.get('parent_id')) });
      if (p.endsWith(':batchMove')){ for (const id of body.ids) w.files.get(id).parent_id = body.to.parent_id; return J({}); }
      if (p.endsWith(':batchTrash')){ for (const id of body.ids){ const f = w.files.get(id); if (f) f.trashed = true; } return J({}); }
    }
    if (u.host === 'security.cuven.us') return J({ exists: true, known: true });
    throw new Error('unexpected ' + url);
  };
  globalThis.fetch = w.fetch;
  w.env = { DB: new D1(w), ADMIN_KEY: 'k', LB_GATE: 'g', LINK_KEY: 'l' };
  w.worker = (await import((process.env.TJ_WORKER || '../worker.js') + '?w=' + (world.n = (world.n || 0) + 1))).default;      // 每个世界一份新的模块（登录失败的冷却这些记在内存里）
  w.api = async (path, b, h = { 'x-admin-key': 'k' }) => (await w.worker.fetch(new Request('https://tj/' + path, { method: b ? 'POST' : 'GET', headers: { 'content-type': 'application/json', ...h }, body: b ? JSON.stringify(b) : undefined }), w.env, {})).json();
  await w.api('admin/api/cfg', { pkUser: 'p@x.com', pkPass: 'pw', batchWait: 10 });
  w.add = (n, tids, src = 'movie') => { w.tids[src + ':' + n] = tids; return w.api('admin/api/add', { src, id: n, season: 1 }); };
  /** App 上的「我的请求」。3.5.14 起要真账户才看得到，这里的请求都是面板加的：借一个人的名字看一眼再还回去 */
  w.mine = async () => {
    const own = (u) => w.env.DB.db.prepare('UPDATE tj_req SET users = ?').run(JSON.stringify([u]));
    own('u_Viewer000001');
    try { return (await w.api('app/requests', null, { 'x-cuven-user': 'u_Viewer000001' })).items; } finally { own('admin'); }
  };
  w.tick = async (min) => { CLOCK += min * M; w.advance(); let pr; await w.worker.scheduled({}, w.env, { waitUntil(x){ pr = x; } }); await pr; };
  w.rows = () => w.env.DB.db.prepare('SELECT * FROM tj_req').all().map(r => ({ ...r, d: JSON.parse(r.data) }));
  w.count = (t) => w.env.DB.db.prepare('SELECT COUNT(*) n FROM ' + t).get().n;
  w.logs = (id) => w.env.DB.db.prepare('SELECT msg FROM tj_log WHERE rid = ? ORDER BY id').all(id).map(x => x.msg);
  /** 跑到都结束或者到点；回用了几小时 */
  w.until = async (days, step = 5) => { const t = CLOCK; while (CLOCK - t < days * D && w.rows().some(r => r.stage !== 'done')) await w.tick(step); return (CLOCK - t) / H; };
  return w;
}
const mb = (g) => g * 1024;
const V = (n, g, k = 1) => Array.from({ length: k }, (_, i) => ({ tid: n * 10 + i, title: '规格' + i, mb: mb(g), total: 0 }));
const std = async (w, k = 2) => { for (const n of [1, 2, 3]) await w.add(n, V(n, 5 + n, k)); await w.add(4, V(4, 12, k).map(x => ({ ...x, total: 2 })), 'tv'); };
const brief = (w) => w.rows().map(r => [r.id, r.stage, r.note, r.d.code, r.d.wait, r.d.revc]);
const maxPull = (w) => Math.max(...Object.values(w.pushes.reduce((a, p) => ({ ...a, [p.tid]: (a[p.tid] || 0) + 1 }), {})));

/* ══ 每一种故障：坏掉 → 自己恢复，没有人插手 ══
   [名字, 故障, 什么时候坏（'start' 一开始 / 阶段名 = 有一条走到这一步时）, 坏几小时, 好了以后最多几天全部传完, 同一个规格最多拉几次] */
const CASES = [
  ['影片库换了口令', 'lb401', 'start', 60, 1, 1], ['影片库 5xx', 'lb500', 'start', 40, 1.2, 1], ['影片库那边 PikPak 登录不上', 'lbHold', 'start', 60, 1, 1],
  ['传输换了口令（在传的时候）', 'tf401', 'copy', 60, 1.5, 1], ['VPS 连不上', 'tf502', 'copy', 40, 1.5, 1], ['VPS 连不上（核对的时候）', 'tf502', 'verify', 30, 1.5, 1],
  ['rclone 远端名字变了', 'remote', 'copy', 48, 2, 1], ['PikPak 登录不上', 'pkLogin', 'download', 60, 1, 1], ['PikPak 5xx', 'pk500', 'download', 30, 1.5, 1],
  ['PikPak 流量用完', 'traffic', 'copy', 24 * 9, 1, 1], ['PikPak 要人机验证', 'captcha', 'copy', 30, 1.5, 1], ['PikPak 空间满', 'pkFull', 'start', 50, 1, 1],
  ['Dropbox 满（配额看得到）', 'fullKnown', 'start', 24 * 5, 1.5, 1], ['Dropbox 满（只有传的时候报）', 'full', 'copy', 24 * 3, 1.5, 1], ['Dropbox 授权失效 / 换号', 'dbxAuth', 'copy', 24 * 9, 3, 1],
  ['传输作业一直出错', 'jobErr', 'copy', 24 * 2, 3.5, 1], ['传输卡住不动', 'stall', 'copy', 24, 4, 1], ['rclone 看不到 PikPak 的文件夹', 'blind', 'check', 40, 4, 1],
  ['改名被拒', 'rename', 'rename', 5, 2, 1], ['PikPak 那份清不掉', 'purge', 'purge', 24 * 20, 2, 1], ['D1 写不进去', 'd1', 'copy', 3, 1, 1], ['片库 5xx', 'lib500', 'start', 40, 1, 1],
];
async function cases(){
  for (const [name, f, when, hours, days, pulls] of CASES){
    const w = await world();
    if (when === 'start') w.f[f] = 1;
    if (f.startsWith('lb')){ w.f[f] = 0; await std(w); w.f[f] = 1; } else await std(w);
    if (when !== 'start'){ const t = CLOCK; while (CLOCK - t < D && !w.rows().some(r => r.stage === when)) await w.tick(2); w.f[f] = 1; }
    const t = CLOCK, r0 = w.read, o0 = w.opened;
    while (CLOCK - t < hours * H) await w.tick(hours > 48 ? 20 : 7);
    const st = await w.api('admin/api/state'), burnt = (w.read - r0) / G;
    w.f[f] = 0;
    const used = await w.until(days);
    const rs = w.rows();
    ok(rs.length === 4 && rs.every(r => r.stage === 'done') && w.dbx.size === 4 && maxPull(w) <= pulls && burnt < 33 * 5,
       '没人看：' + name + ' ' + hours + ' 小时 → 好了以后 ' + days + ' 天内全部传完', { used, pulls: maxPull(w), burnt, opened: w.opened - o0, rows: brief(w), log: w.logs(rs.find(r => r.stage !== 'done')?.id || 1).slice(-8) });
    if (['lb401', 'tf401', 'remote', 'pkLogin'].includes(f)) ok(st.reqs.some(r => r.need && r.wait === 'auth'), '没人看：' + name + '：等的时候说清楚要人做什么', st.reqs.map(r => [r.stage, r.wait, r.need, r.note]));
  }
  /* 3.5.1 换号（传输 925）：传到一半停掉作业 → 503 switching 几分钟 → 换完（旧文件都看不到了）→ 过 3 分钟这边才存新账号 → 重推 → 传完 */
  for (const [how, single] of [['作业报 context canceled', 0], ['作业没了', 0], ['单个传输', 1], ['老传输，没有 switching，一步换完', 0]]){
    const w = await world();
    if (single) await w.api('admin/api/cfg', { batch: false });
    for (const n of [1, 2, 3, 4]) await w.add(n, V(n, 30, 2));
    await w.add(5, V(5, 12, 2).map(x => ({ ...x, total: 2 })), 'tv');
    while (!w.rows().some(r => r.stage === 'copy' && (r.d.job || r.d.batch))) await w.tick(1);
    await w.tick(1); await w.tick(1);
    const old = /老传输/.test(how);
    if (!old) w.f.sw = 1; for (const j of w.jobs.values()) if (!j.res) old ? 0 : how === '作业没了' ? j.lost = 1 : j.cut = 1;
    let bad = 0, notes = 0; const why = [];
    const look = () => { for (const r of w.rows()){ if (r.d.ctries || r.d.vtries || r.d.errs || r.d.lost > 1 || r.stage === 'failed' || (r.d.tried || []).length){ bad++; why.push([r.id, r.stage, r.note, r.d]); } if (/正在换 PikPak 账号/.test(r.note)) notes++; }
      const h = JSON.parse(w.env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'health'").get().v).vps; if (h.fails || h.trips || h.open) bad++; };
    if (!old) for (let i = 0; i < 8; i++){ await w.tick(1); look(); }
    const hit = w.sw, a = await w.mine();
    w.killAuto(); w.tasks.clear(); w.f.sw = 0;
    if (!old) for (let i = 0; i < 3; i++){ await w.tick(1); look(); }
    await w.api('admin/api/cfg', { pkUser: 'spare@x.com', pkPass: 'pw' });
    for (let i = 0; i < 5; i++){ await w.tick(1); look(); }
    const used = await w.until(2);
    ok(w.rows().every(r => r.stage === 'done') && w.dbx.size === 5 && maxPull(w) <= 2 && (old || hit >= 2 && hit <= 16 && notes > 0) && !bad && !/PikPak/.test(JSON.stringify(a)),
       '没人看：传到一半换 PikPak 账号（' + how + '）→ 等着、换完重推、传完；出错次数、熔断都没动', { used, bad, why, hit, notes, r: brief(w), log: w.logs(1).slice(-14) });
  }
  /* 一下子的事：VPS 重启、/auto 被删、租约没还、Dropbox 上同名但大小不对、规格全是死种后来有了新的 */
  let w = await world(); await std(w);
  while (!w.rows().some(r => r.stage === 'copy')) await w.tick(2);
  w.restart(); await w.until(1);
  ok(w.rows().every(r => r.stage === 'done') && maxPull(w) === 1, '没人看：VPS 重启、作业全没了 → 接着传完', brief(w));

  w = await world(); await std(w);
  while (!w.rows().some(r => ['ready', 'copy'].includes(r.stage))) await w.tick(2);
  w.killAuto(); await w.until(2);
  ok(w.rows().every(r => r.stage === 'done') && maxPull(w) <= 2, '没人看：PikPak 的 /auto 整个被删 → 重新建、同一个规格重推一次、传完', { pulls: w.pushes.length, r: brief(w) });

  w = await world(); await std(w);
  await w.tick(2);
  w.env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('tick', 'dead', ?)").run(CLOCK + 120000);
  await w.until(1);
  ok(w.rows().every(r => r.stage === 'done'), '没人看：一轮跑到一半被掐、租约没还 → 两分钟后自己过期，接着跑', brief(w));

  w = await world(); w.f.badCopy = 'once'; await w.add(1, V(1, 8, 2)); await w.until(5, 10);
  ok(w.rows()[0].stage === 'done' && maxPull(w) === 1 && w.read < 6 * 8 * G, '没人看：Dropbox 上同名的那份大小一直不对 → 1 小时后删掉它重传，传完', { r: brief(w), read: w.read / G, log: w.logs(1).slice(-12) });

  w = await world(); await w.add(1, [{ tid: 11, title: '死种', mb: 5000, dead: 1 }]);
  await w.until(0.5, 10);
  const app = async () => (await w.mine())[0];
  const nr = w.rows()[0], a1 = await app();
  ok(nr.stage === 'failed' && nr.d.code === 'nores' && a1.state === 'failed' && a1.hintCode === 'nores', '没人看：唯一的规格是死种 → 失败（没资源），App 上照实说', { r: brief(w), a1 });
  w.tids['movie:1'].push({ tid: 12, title: '新帖', mb: 5000 });
  await w.until(5, 15);
  ok(w.rows()[0].stage === 'done' && w.pushes.map(p => p.tid).join() === '11,12', '没人看：索引里后来有了新规格 → 自己重来，死种不再拉', { r: brief(w), p: w.pushes });

  /* 片库锁着 / 口令对不上：照样上架，过两天解开还会补催 */
  w = await world(); w.f.lib401 = 1; await w.add(1, V(1, 5)); await w.until(1);
  for (let i = 0; i < 24 * 3; i++) await w.tick(60);
  ok(!(w.rows()[0].d.lib > 0) && w.rows()[0].next > 0, '没人看：片库锁着 3 天 → 还在催（以前一天就停、口令对不上当场就停）', w.rows()[0].d);
  w.f.lib401 = 0; for (let i = 0; i < 8; i++) await w.tick(60);
  ok(w.rows()[0].d.lib > 0 && !w.rows()[0].next, '没人看：解开以后自己补上', w.rows()[0].d);

  /* copyHold 到点自己放开；后来又有新请求的旧失败不再动 */
  w = await world(); await std(w); await w.api('admin/api/cfg', { copyHold: { why: '测试' } });
  for (let i = 0; i < 20; i++) await w.tick(60);
  ok(!w.rows().some(r => r.stage === 'done') && w.opened === 0, '没人看：copyHold 停着时不传', brief(w));
  await w.until(1);
  ok(w.rows().every(r => r.stage === 'done'), '没人看：copyHold 24 小时自己放开，接着传完', brief(w));

  w = await world(); await w.add(1, V(1, 5));
  w.env.DB.db.prepare("INSERT INTO tj_req (src, tmdb, season, title, stage, note, data, created, updated, since) VALUES ('movie', 1, 0, 'x', 'failed', '', ?, 1, 1, ?)").run(JSON.stringify({ code: 'vps', lastStage: 'copy' }), CLOCK);
  w.env.DB.db.exec('UPDATE tj_req SET id = 0 WHERE stage = \'failed\'');
  for (let i = 0; i < 60; i++) await w.tick(30);
  ok(w.rows().find(r => r.id === 0).stage === 'failed' && w.rows().find(r => r.id === 0).d.revEnd === 1 && w.pushes.length === 1, '没人看：同一部后来有了新请求 → 旧的失败不再重来，不拉两份', w.rows());

  /* 一直不修：40 天。不烧流量、说清楚要人做什么、不会永远在 active */
  await Promise.all([]);
  for (const [name, f] of [['流量一直不恢复', 'traffic'], ['传输口令一直不对', 'tf401'], ['Dropbox 一直满', 'full'], ['传输一直出错', 'jobErr']]){
    w = await world(); await w.add(1, V(1, 20)); w.f[f] = 1;
    let old = 0;
    for (let i = 0; i < 40 * 24; i++){ await w.tick(60); const r = w.rows()[0]; if (!['done', 'failed'].includes(r.stage)) old = Math.max(old, CLOCK - r.since); }
    const s = (await w.api('admin/api/state')).reqs[0], a = (await w.mine())[0];
    const lim = f === 'traffic' ? 35 : 14;
    ok(old <= (lim + 0.2) * D && w.read <= 20 * G * 12 && maxPull(w) === 1 && (s.state === 'failed' ? s.need || s.auto.at : s.wait) && !/PikPak|Dropbox|rclone|VPS|规格/.test(JSON.stringify(a)),
       '没人看：' + name + ' 40 天 → 同一步最多 ' + lim + ' 天、读的有上限、说得清在等什么、App 看不到内部信息', { days: old / D, read: w.read / G, pulls: maxPull(w), s: [s.stage, s.note, s.wait, s.need, s.auto], a });
  }
}

/* ══ 30 天长跑：每天来 8 部左右，随机混故障 ══ */
async function soak(){
  const w = await world(), kinds = ['lb401', 'lb500', 'lbHold', 'tf401', 'tf502', 'remote', 'pkLogin', 'pk500', 'traffic', 'captcha', 'pkFull', 'fullKnown', 'full', 'dbxAuth', 'jobErr', 'stall', 'blind', 'rename', 'purge', 'd1', 'lib401', 'lib500'];
  const start = CLOCK, on = new Map(), hit = {}, STEP = 12;
  let n = 100, wipes = 0, oldest = 0, maxKv = 0, maxLog = 0, asked = 0;
  while (CLOCK - start < 30 * D){
    if (rnd() < 8 / (1440 / STEP) && !w.f.lb401 && !w.f.lb500 && !w.f.lbHold){
      n++; asked++;
      const tv = rnd() < 0.3, k = 1 + Math.floor(rnd() * 3);
      await w.add(n, V(n, 2 + Math.floor(rnd() * 30), k).map((x, i) => ({ ...x, total: tv ? 2 : 0, dead: i < k - 1 && rnd() < 0.25 ? 1 : 0 })), tv ? 'tv' : 'movie');
    }
    if (rnd() < 2.5 / (1440 / STEP)){ const f = kinds[Math.floor(rnd() * kinds.length)]; w.f[f] = 1; hit[f] = (hit[f] || 0) + 1; on.set(f, CLOCK + (f === 'd1' ? rnd() * 2 * H : 0.5 * H + rnd() * rnd() * 30 * H)); }
    if (!w.f.slow && rnd() < 0.15 / (1440 / STEP)){ w.f.slow = ['webdav', 'native', 'all'][Math.floor(rnd() * 3)]; w.f.slowAll = rnd() < 0.5 ? 1 : 0; hit['slow:' + w.f.slow] = 1; on.set('slow', CLOCK + rnd() * 4 * D); }
    if (rnd() < 0.4 / (1440 / STEP)) w.restart();
    if (rnd() < 0.05 / (1440 / STEP)){ w.killAuto(); wipes++; }
    for (const [f, t] of [...on]) if (CLOCK > t){ w.f[f] = 0; on.delete(f); }
    await w.tick(STEP);
    if (Math.floor((CLOCK - start) / H) !== Math.floor((CLOCK - start - STEP * M) / H)){
      maxKv = Math.max(maxKv, w.count('tj_kv')); maxLog = Math.max(maxLog, w.count('tj_log'));
      for (const r of w.rows()) if (!['done', 'failed', 'cancelled'].includes(r.stage)) oldest = Math.max(oldest, CLOCK - r.since);
    }
  }
  w.f = {};
  const mid = w.rows().filter(r => r.stage !== 'done').length;
  /* 之后 12 天没有新故障：该传完的都传完 */
  const t1 = CLOCK; while (CLOCK - t1 < 12 * D && w.rows().some(r => r.stage !== 'done')) await w.tick(30);
  const rs = w.rows(), by = rs.reduce((a, r) => ({ ...a, [r.stage]: (a[r.stage] || 0) + 1 }), {}), left = rs.filter(r => r.stage !== 'done');
  const per = w.pushes.reduce((a, p) => ({ ...a, [p.tid]: (a[p.tid] || 0) + 1 }), {}), sizes = [...w.dbx.values()].reduce((a, b) => a + b, 0);
  const dup = w.landed.length - new Set(w.landed).size;
  if (process.env.LOUD) console.log({ asked, mid, by, wipes, hit, oldest: oldest / D, maxKv, maxLog, read: w.read / G, landed: sizes / G, ticks: (CLOCK - start) / M });
  ok(asked > 150 && Object.keys(hit).length >= 18, '长跑：来了 ' + asked + ' 部，混了 ' + Object.keys(hit).length + ' 种故障', hit);
  ok(!left.some(r => r.stage !== 'failed'), '长跑：最后没有一条还卡在进行中', left.map(r => [r.id, r.stage, r.note]));
  ok(left.every(r => r.d.code === 'nores'), '长跑：没传完的只有真没资源的', left.map(r => [r.id, r.d.code, r.note, r.d.revc, w.logs(r.id).slice(-4)]));
  ok(left.length <= asked * 0.03, '长跑：' + asked + ' 部里没传完的不到 3%', by);
  ok(oldest <= 14.1 * D, '长跑：没有一条在同一步待超过 14 天', oldest / D);
  ok(Object.values(per).every(x => x <= 1 + 2) && Object.values(per).filter(x => x > 1).length <= wipes * 60, '长跑：同一个规格只有 /auto 被删时才重推，最多 2 次', { wipes, per: Object.entries(per).filter(([, x]) => x > 1) });
  const tags = [...w.dbx.keys()].map(k => (/r\d+\]/.exec(k) || [k])[0]);
  ok(dup === 0 && new Set(tags).size === tags.length && w.dbx.size === by.done, '长跑：Dropbox 上一部只有一份', { dup, dbx: w.dbx.size, done: by.done });
  ok(w.read < sizes * 2.5, '长跑：从 PikPak 读的总量不到落地的 2.5 倍', { read: w.read / G, landed: sizes / G });
  ok(maxKv < 60 && maxLog < 6500 && w.count('tj_batch') <= 510, '长跑：tj_kv、tj_log、tj_batch 行数有上限', { maxKv, maxLog, b: w.count('tj_batch') });
}
/* ══ 3.5.2 「关联应用」只能用 25% 的下载流量：1 月 5 日起某个来源（或者两个）每个文件只有 100 KB/s，2 月 1 日恢复 ══ */
async function slowMonth(src, acct){
  CLOCK = Date.UTC(2027, 0, 1); SEED = 11;
  const w = await world(), feb = Date.UTC(2027, 1, 1), from = Date.UTC(2027, 0, 5);
  let n = 500, asked = 0, days = 0, s0 = null;
  const done = () => w.rows().filter(r => r.stage === 'done').length, snap = () => ({ landed: [...w.dbx.values()].reduce((a, x) => a + x, 0), done: done(), read: w.read, opened: w.opened, busy: w.busy || 0, crawl: w.crawl || 0, from: { ...w.from }, probes: w.probes || 0 });
  let firstDone = 0, reported = null;
  while (CLOCK < feb - 15 * M){
    if (rnd() < 4 / 96){ n++; asked++; await w.add(n, V(n, 2 + Math.floor(rnd() * 30), 2)); }
    if (!w.f.slow && CLOCK >= from){ w.f.slow = src; w.f.slowAll = acct ? 1 : 0; s0 = snap(); }
    await w.tick(15);
    if (s0 && !firstDone && done() > s0.done) firstDone = CLOCK - from;
    if (s0 && !reported){ const st = await w.api('admin/api/state'); if (st.pkSlow && st.pkSlow.src === src) reported = { after: (CLOCK - from) / H, ...st.pkSlow }; }
  }
  const s1 = snap(), state = await w.api('admin/api/state'), rows1 = w.rows();
  w.f.slow = 0;
  const landed = [...w.dbx.values()].reduce((a, x) => a + x, 0) - (s0.landed || 0), used = await w.until(12, 15), G1 = (x) => Math.round(x / G);
  const out = { src, limit: acct ? '整个账号' : '每个文件', mode: state.pkSlow && state.pkSlow.mode, total: state.pkSlow && state.pkSlow.total, landedGB: G1(landed), wastedGB: G1(s1.read - s0.read - landed), asked, before: s0.done, inSlow: s1.done - s0.done, waiting: rows1.filter(r => r.stage !== 'done').length, readGB: G1(s1.read - s0.read), jobs: s1.opened - s0.opened,
    slotHours: Math.round(s1.busy - s0.busy), crawlHours: Math.round(s1.crawl - s0.crawl), from: { webdav: (s1.from.webdav || 0) - (s0.from.webdav || 0), pikpak: (s1.from.pikpak || 0) - (s0.from.pikpak || 0) }, probes: s1.probes - s0.probes, reported, drainHours: Math.round(used), pull: maxPull(w), left: w.rows().filter(r => r.stage !== 'done').length };
  if (process.env.LOUD) console.log(JSON.stringify(out));
  return { w, out, state, rows1 };
}
const what = process.argv[2] || 'all';
async function slows(){
  const a = await slowMonth('webdav'), x = a.out;
  ok(x.inSlow + x.before >= x.asked - 6 && x.jobs <= x.asked * 1.2 && x.crawlHours <= 6 && x.pull === 1 && !x.left && x.reported && a.state.pkSlow && a.state.pkSlow.src === 'webdav' && a.state.pkSlow.until === Date.UTC(2027, 1, 1),
     '没人看：WebDAV 从 5 日起慢到下月 1 日 → 都改走原生接口，一个月照样传完，不一条一条地试', x);
  ok(a.w.env.DB.db.prepare("SELECT v FROM tj_kv WHERE k = 'pk:slow'").get().v.includes('"webdav":0'), '没人看：到了下月 1 日，变慢的记号自己作废');
  /* 3.5.4 每个文件限 100 KB/s：几路合起来够快 → 慢慢传 */
  const f = await slowMonth('all'), z = f.out;
  ok(z.inSlow >= 90 && z.wastedGB <= 10 && z.jobs <= z.inSlow * 1.3 && z.pull === 1 && !z.left && z.mode === 'trickle' && z.total > 800 * 1024 && f.state.pkSlow.lanes >= 8
     && f.rows1.every(r => !r.d.ctries && !r.d.errs && !r.d.code), '没人看：两个来源都慢、每个文件限的 → 量出来合起来够快，慢慢传，不停、不重开、不白读', { ...z, s: f.state.pkSlow });
  /* 整个账号限 100 KB/s：几路合起来还是那么多 → 停着 */
  const b = await slowMonth('all', 1), y = b.out;
  ok(y.mode === 'hold' && y.total < 200 * 1024 && y.jobs <= 45 && y.readGB <= 40 && y.crawlHours <= 140 && y.probes <= 32 && y.pull === 1 && b.state.pkSlow && b.state.pkSlow.src === 'all' && b.state.pkSlow.waiting > 60 && b.state.pkSlow.nextAt > 0
     && b.rows1.filter(r => ['ready', 'copy'].includes(r.stage)).every(r => !r.d.ctries && !r.d.errs), '没人看：两个来源都慢、整个账号限的 → 停着等、每天试一次，不占路数、不来回重读、不算出错', { ...y, s: b.state.pkSlow });
  ok(y.left === 0 && y.drainHours <= 48, '没人看：2 月 1 日恢复 → 分批放行，两天内把积压的传完', y);
  const c = await slowMonth('native');
  ok(c.out.inSlow + c.out.before >= c.out.asked - 6 && c.out.crawlHours <= 2, '没人看：只有原生接口慢 → 照常走 WebDAV', c.out);
  /* 3.5.5 在传的一直不到 4 路：量满 1 小时按手上的数定，不会一直停在 measure（控制台量满 2 小时就不等了） */
  for (const [name, n, kbps, want, batch] of [['只有 1 部、100 KB/s（开满 16 路够 1 MB/s）', 1, 100, 'trickle'], ['只有 1 批 1 部、100 KB/s', 1, 100, 'trickle', 1], ['只有 1 部、20 KB/s（开满也不够）', 1, 20, 'hold'], ['2 部、20 KB/s', 2, 20, 'hold'], ['一部都没有', 0, 100, 'trickle']]){
    CLOCK = Date.UTC(2027, 0, 5);
    const w = await world(); if (!batch) await w.api('admin/api/cfg', { batch: false });
    for (let i = 1; i <= n; i++) await w.add(i, V(i, 30));
    if (n) while (w.rows().filter(r => r.stage === 'copy').length < n) await w.tick(1);
    w.f.slow = 'all'; w.f.kbps = kbps;
    const t = CLOCK, m = { since: t };
    w.env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v, exp) VALUES ('pk:slow', ?, 0)").run(JSON.stringify({ webdav: m, native: m, until: Date.UTC(2027, 1, 1), obs: [], mode: 'measure', win: [], moved: 0, nextAt: t + D, why: 'x' }));
    let min = 0, mode = 'measure';
    while (min < 110 && mode === 'measure'){ await w.tick(1); min++; mode = (await w.api('admin/api/state')).pkSlow.mode; }
    ok(mode === want && min <= 80, '没人看：量总速度时' + name + ' → 一个多小时内定下来：' + want, { mode, min, s: (await w.api('admin/api/state')).pkSlow });
    for (let i = 0; i < 12; i++) await w.tick(1);
    if (want === 'hold') ok(w.stops >= 1 && w.rows().every(r => !r.d.ctries && !r.d.errs), '没人看：' + name + '：停着等，不算出错', brief(w));
  }
  /* 3.5.6 关联应用的额度当线索 */
  const one = async (n, f) => {
    CLOCK = Date.UTC(2027, 0, 5);
    const w = await world(); Object.assign(w.f, f); await w.api('admin/api/cfg', { batch: false });
    await w.tick(1); for (let i = 1; i <= n; i++) await w.add(i, V(i, 30));
    while (w.rows().filter(r => r.stage === 'copy' && r.d.job).length < Math.min(n, 2)) await w.tick(1);
    w.f.slow = f.src || 'all';
    let min = 0, s = null; while (min < 28 && !s){ await w.tick(1); min++; s = (await w.api('admin/api/state')).pkSlow; }
    return { w, min, s };
  };
  let e = await one(1, { apps: 1.01 });
  ok(e.s && e.s.src === 'all' && e.s.cause === 'apps' && e.s.why === '关联应用（rclone、WebDAV）这个月的 1 T 用完了，PikPak 会慢到 2 月 1 日' && e.min <= 25, '没人看：关联应用到上限、一部慢、掐表也慢 → 直接认，写清楚慢到哪天', { min: e.min, s: e.s });
  e.w.f.apps = 0.5; for (let i = 0; i < 70; i++) await e.w.tick(1);
  ok(e.s && (await e.w.api('admin/api/state')).pkSlow === null, '没人看：后来又有额度了（买了加量）→ 自己收掉', (await e.w.api('admin/api/state')).pkSlow);
  e = await one(1, { apps: 0.5 }); ok(!e.s, '没人看：没到上限、只有一部慢 → 照老规矩攒够了再说', e.s);
  e = await one(1, { apps: 2, src: 'webdav' }); ok(!e.s, '没人看：到上限、WebDAV 一部慢、可原生接口掐表快 → 不认成额度用完', e.s);
  e = await one(4, { apps: 0.5 }); ok(e.s && !e.s.cause && !/关联应用/.test(e.s.why), '没人看：没到上限也慢 → 认得慢，但不说成额度用完', e.s);
  /* 慢在 VPS 往 Dropbox 那一段（原生接口读得快）：不怪来源 */
  CLOCK = Date.UTC(2027, 0, 1);
  const w = await world(); await std(w); w.f.slow = 'all'; w.f.fastProbe = 1;
  for (let i = 0; i < 24 * 12; i++) await w.tick(10);
  const s = await w.api('admin/api/state'), stuck = w.rows().filter(r => r.d.wait === 'pkslow').length;
  w.f.slow = 0; await w.until(4);
  ok(!(s.pkSlow && s.pkSlow.src === 'all') && !stuck && w.rows().every(r => r.stage === 'done'), '没人看：传得慢但原生接口读得快（慢在 Dropbox 那头）→ 不当成来源变慢、不停下来', { p: s.pkSlow, stuck, r: brief(w) });
}
if (what === 'slow') process.argv[3] ? await slowMonth(process.argv[3], process.argv[4]) : await slows();
if (['all', 'cases'].includes(what)) await cases();
if (['all', 'soak'].includes(what)) await soak();
console.log(`没人看的时候（${what}）：${pass} 项通过，${failN} 项失败`);
process.exit(failN ? 1 : 0);
