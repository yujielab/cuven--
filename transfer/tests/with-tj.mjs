// [927] 和「请求添加」的联合测试：真的 transfer/worker.js + 真的 request/worker.js（3.5.1 起），两边走各自真的 /api/link/*。
// 假的只有最外面一层：VPS 上的 rclone rc、PikPak、Dropbox、影片库、片库、D1 / KV。以前两边都是拿假的对方来测的。
// 找的是「各自都对、合起来不对」：字段名、单位、空值、状态码、谁先谁后。
//   TJ_WORKER=路径  换一份请求添加（默认仓库里的）；ONLY=名字里的字 只跑几条；LOUD=1 打印日志
// 时间是假的：定时器排着队，两边都没事做了才把钟拨到下一个，所以几天的事几秒跑完
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const here = path.dirname(fileURLToPath(import.meta.url));
const TJ = path.resolve(process.env.TJ_WORKER || path.join(here, '..', '..', 'request', 'worker.js'));
const TJSRC = readFileSync(TJ, 'utf8');
/* 要请求添加认得传输拒开时的 code 才会过的三条：它还没改（3.5.1）就列出来，不算这边失败 */
const TJ_CODES = /'pk_verify'/.test(TJSRC); let owed = 0;
if (!/SW_OPS/.test(TJSRC)) { console.log('- 和请求添加的联合测试：跳过（仓库里的请求添加还不到 3.5.1，用 TJ_WORKER 指一份）'); process.exit(0); }
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x === undefined ? '' : JSON.stringify(x).slice(0, 1800)); } };
const M = 60e3, H = 3600e3, D = 24 * H, G = 1073741824;

/* ── 假时钟 + 定时器 ── */
let CLOCK = Date.UTC(2026, 11, 21, 0, 0, 0), seqT = 1; const T0 = CLOCK; Date.now = () => CLOCK;
const RealDate = Date; const imm = setImmediate; const timers = new Map(); let pumping = false;
const pump = () => { if (pumping) return; pumping = true; let idle = 0; const step = () => {
  if (!timers.size) { pumping = false; return; }
  if (++idle < 4) return imm(step);
  idle = 0; let best = null; for (const [id, t] of timers) if (!best || t.at < best[1].at) best = [id, t];
  timers.delete(best[0]); CLOCK = Math.max(CLOCK, best[1].at); best[1].fn(...best[1].args); imm(step); }; imm(step); };
globalThis.setTimeout = (fn, ms, ...args) => { const id = seqT++; timers.set(id, { at: CLOCK + (Number(ms) || 0), fn, args }); pump(); return id; };
globalThis.clearTimeout = id => { timers.delete(id); };
const noisy = console.error; console.error = (...a) => { if (process.env.LOUD) noisy(...a); };
let SEED = 7; Math.random = () => (SEED = (SEED * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;

class D1 {
  constructor() { this.db = new DatabaseSync(':memory:'); }
  prepare(sql) { const db = this.db, st = { a: [], bind(...x) { st.a = x; return st; }, async first() { return db.prepare(sql).get(...st.a) ?? null; }, async all() { return { results: db.prepare(sql).all(...st.a) }; },
    async run() { const r = db.prepare(sql).run(...st.a); return { meta: { changes: Number(r.changes), last_row_id: Number(r.lastInsertRowid) } }; } }; return st; }
  async batch(l) { const o = []; for (const s of l) o.push(await s.run()); return o; }
}
/* KV：lag > 0 时读到的是 lag 毫秒以前的（别处写的最多晚一分钟看到） */
class KV {
  constructor() { this.m = new Map(); this.lag = 0; }
  async get(k) { const h = (this.m.get(k) || []).filter(x => x[0] <= CLOCK - this.lag); return h.length ? h[h.length - 1][1] : null; }
  async put(k, v) { (this.m.get(k) || this.m.set(k, []).get(k)).push([CLOCK, String(v)]); }
  async delete(k) { (this.m.get(k) || this.m.set(k, []).get(k)).push([CLOCK, null]); }
}
const J = (o, s = 200, h = {}) => new Response(JSON.stringify(o), { status: s, headers: { 'content-type': 'application/json', ...h } });
const OVER = 'monthly_download_size_exceeded: Downstream Traffic 4.10 T has exceeded the limit 4 T';
const jwt = u => 'h.' + Buffer.from(JSON.stringify({ sub: 'ID-' + u })).toString('base64url') + '.s';
const PW = { 'a@x.com': 'pa', 'b@x.com': 'pb' }, WD = { wda: 'a@x.com', wdb: 'b@x.com' };
const userOf = t => { try { return JSON.parse(Buffer.from(String(t).split('.')[1], 'base64url')).sub.slice(3); } catch { return ''; } };
const base = p => p.split('/').pop();
/* rclone 的 glob（和 batch.mjs 那份一样）：\ 转义，** 跨层，[..] 字符类，{a,b} 任选，开头 / 锚在根上 */
function globRe(rule) {
  let s = rule, anch = false, re = '', i = 0; if (s[0] === '/') { anch = true; s = s.slice(1); }
  const lit = ch => ch.replace(/[.*+?^${}()|[\]\\\/]/g, '\\$&');
  while (i < s.length) { const ch = s[i];
    if (ch === '\\') { re += lit(s[i + 1] || ''); i += 2; } else if (ch === '*') { if (s[i + 1] === '*') { re += '.*'; i += 2; } else { re += '[^/]*'; i++; } }
    else if (ch === '?') { re += '[^/]'; i++; } else if (ch === '[') { const j = s.indexOf(']', i); re += s.slice(i, j + 1); i = j + 1; }
    else if (ch === '{') { const j = s.indexOf('}', i); re += '(?:' + s.slice(i + 1, j).split(',').map(lit).join('|') + ')'; i = j + 1; } else { re += lit(ch); i++; } }
  return new RegExp((anch ? '^' : '(?:^|/)') + re + '$', 'i');
}
const keep = f => { const rs = ((f || {}).FilterRule || []).map(r => [r[0] === '+', globRe(r.slice(2))]); return p => { for (const [inc, re] of rs) if (re.test(p)) return inc; return true; }; };

async function world(opt = {}) {
  const w = { f: {}, seq: 1, tids: {}, pushes: [], read: 0, tfLog: [], opened: [], maxRun: 0, wrongSrc: 0 };
  const drives = w.drives = {}; const id = p => p + w.seq++;
  const drive = u => drives[u] || (() => { const d = drives[u] = { files: new Map(), tasks: new Map(), f: {} }; d.auto = id('A'); d.files.set(d.auto, { id: d.auto, name: 'auto', kind: 'drive#folder', parent_id: '', size: '0', phase: 'PHASE_TYPE_COMPLETE' }); return d; })();
  drive('a@x.com'); drive('b@x.com'); w.lbAcct = 'a@x.com';
  const kids = (d, p) => [...d.files.values()].filter(f => f.parent_id === p && !f.trashed);
  const at = (d, p) => { let cur = { id: '', kind: 'drive#folder' }; for (const s of p.split('/').filter(Boolean)) { cur = kids(d, cur.id).find(f => f.name.toLowerCase() === s.toLowerCase()); if (!cur) return null; } return cur; };
  const walk = (d, f, pre = '') => f.kind !== 'drive#folder' ? [[pre, Number(f.size)]] : kids(d, f.id).flatMap(x => walk(d, x, pre ? pre + '/' + x.name : x.name));
  const live = (d, f) => { for (let x = f; x; x = d.files.get(x.parent_id)) if (x.trashed) return false; return true; };

  /* ── VPS：rclone rc（1.72：有 runningIds；opt.old = 1.71 没有） ── */
  const R = w.R = { conf: { pikpak: { type: 'pikpak', user: 'a@x.com', pass: 'O(pa)', token: JSON.stringify({ access_token: jwt('a@x.com') }) }, webdav: { type: 'webdav', url: 'x', user: 'wda', pass: 'O(x)' }, dropbox: { type: 'dropbox', token: 'x' } },
    jobs: new Map(), next: 1, born: CLOCK, groups: [], dbx: new Map(), dirs: new Set(), cap: 10240 * G, speed: 100 * 1048576 };
  w.restart = () => { for (const j of R.jobs.values()) settle(j); R.jobs = new Map(); R.next = 1; R.groups = []; R.born = CLOCK; };
  const used = () => [...R.dbx.values()].reduce((s, x) => s + x, 0);
  const split = fs => { const i = fs.indexOf(':'); return [fs.slice(0, i).split(',')[0], fs.slice(i + 1).replace(/^\/+|\/+$/g, '')]; };
  const acct = n => { const c = R.conf[n] || {}; return c.type === 'webdav' ? WD[c.user] : c.token ? userOf(JSON.parse(c.token).access_token) : ''; };
  const isDbx = n => /^dropbox/.test(n);
  const ls = (n, p) => { if (isDbx(n)) { const o = [...R.dbx].filter(([k]) => k === p || k.startsWith(p + '/')).map(([k, s]) => [k === p ? '' : k.slice(p.length + 1), s]); return o.length || R.dirs.has(p) ? o : null; }
    if (!acct(n)) return null; const d = drive(acct(n)), f = at(d, p); return f && (f.kind === 'drive#folder') ? walk(d, f) : f ? [['', Number(f.size)]] : null; };
  /* 作业按时间往前走：一个一个文件传，传完的马上落进 Dropbox */
  function settle(j) {
    if (j.finished || !j.files) return;
    const left = Math.max(0, (CLOCK - j.t) / 1000 * R.speed); j.t = CLOCK; let budget = left;
    if (j.stop) return done(j, 'context canceled');
    const sick = () => { const d = j.src !== 'pikpak' ? {} : drive(acct('pikpak')).f; return d.traffic ? "failed to open source object: can't download: Error " + OVER : d.captcha ? 'failed to open source object: can\'t download: Error "captcha_invalid" (9): Verification code is invalid' : w.f.jobErr ? 'connection reset by peer' : ''; };
    while (budget > 0 && j.files.length) {
      const f = j.files[0];
      if (!f.got) { const e = sick(); if (e) { j.lastError = e; j.files.shift(); continue; } }
      const n = Math.min(budget, f.size - f.got); f.got += n; j.bytes += n; w.read += n; budget -= n;
      if (f.got >= f.size) { j.files.shift(); if (used() + f.size > R.cap) { j.lastError = 'batch upload failed: path/insufficient_space/..'; continue; } R.dbx.set(f.to, f.size); j.n++; }
    }
    if (!j.files.length) done(j, j.lastError || '');
  }
  const done = (j, e) => { j.finished = true; j.error = e; if (e) j.lastError = j.lastError || e; j.success = !e; j.end = CLOCK; j.files = []; };
  const spawn = (jid, b, list, src) => { const j = { group: b._group || 'job/' + jid, src: split(src)[0], srcFs: src, dstFs: b.dstFs, files: list, bytes: 0, n: 0, all: list.length, total: list.reduce((s, f) => s + f.size, 0), t: CLOCK, at: CLOCK, start: CLOCK };
    R.jobs.set(jid, j); w.opened.push({ group: j.group, dst: b.dstFs, src, at: CLOCK, acct: acct(j.src), size: j.total, cfg: b._config }); w.maxRun = Math.max(w.maxRun, [...R.jobs.values()].filter(x => x.files && !x.finished).length); return j; };
  const rcErr = (m, s = 500) => J({ error: m, input: { pass: 'LEAK' }, status: s }, s);
  const rclone = (p, b, auth) => {
    if (w.f.vps) return new Response('<html>523 cloudflare</html>', { status: 523 });
    if (auth !== 'Basic ' + btoa('admin:pw')) return new Response('no', { status: 401 });
    const jid = R.next++; R.jobs.set(jid, { group: b._group || 'job/' + jid, finished: true, success: true, bytes: 0, start: CLOCK, end: CLOCK });
    for (const j of R.jobs.values()) settle(j);
    if (b._async && !R.groups.includes(b._group || 'job/' + jid)) R.groups.push(b._group || 'job/' + jid);
    const o = x => J(x, 200, { 'x-rclone-jobid': String(jid) }), res = x => b._async ? o({ jobid: jid }) : o(x);
    const end = (e) => { const j = R.jobs.get(jid); if (e) { j.success = false; j.error = e; j.lastError = e; } return b._async ? o({ jobid: jid }) : e ? rcErr(e, /not found/.test(e) ? 404 : 500) : o({}); };
    const [n, root] = b.fs ? split(b.fs) : ['', ''], full = [root, b.remote].filter(Boolean).join('/');
    if (b.fs && b.fs !== '/' && b.fs[0] !== ':' && n && !R.conf[n]) return rcErr("didn't find section in config file (\"" + n + '")');
    switch (p) {
      case 'core/version': return o({ version: opt.old ? 'v1.71.0' : 'v1.72.0' });
      case 'core/memstats': return o({ Sys: 2e8, HeapReleased: 1e8 }); case 'debug/set-soft-memory-limit': case 'core/gc': case 'fscache/clear': case 'core/stats-delete': return o({});
      case 'config/listremotes': return o({ remotes: Object.keys(R.conf) }); case 'config/get': return o({ ...(R.conf[b.name] || {}) }); case 'config/delete': delete R.conf[b.name]; return o({});
      case 'config/create': { const c = R.conf[b.name] = { type: b.type }; for (const [k, v] of Object.entries(b.parameters)) c[k] = k === 'pass' && !b.opt.noObscure ? 'O(' + v + ')' : v;
        if (b.type !== 'pikpak' || c.token) return end(); if (w.f.badLogin || c.pass !== 'O(' + PW[c.user] + ')') return end('failed to retrieve token: invalid_account_or_password'); c.token = JSON.stringify({ access_token: jwt(c.user) }); return end(); }
      case 'core/group-list': return o({ groups: R.groups });
      case 'job/list': return o({ jobids: [...R.jobs.keys()], ...(opt.old ? {} : { runningIds: [...R.jobs].filter(([k, j]) => !j.finished || k === jid).map(([k]) => k) }) });
      case 'job/status': { const j = R.jobs.get(b.jobid); return !j ? rcErr('job not found') : o({ id: b.jobid, group: j.group, finished: !!j.finished, success: !!j.success, error: j.error || '', endTime: j.end ? new Date(j.end).toISOString() : '0001-01-01T00:00:00Z' }); }
      case 'job/stop': { const j = R.jobs.get(b.jobid); if (!j) return rcErr('job not found'); if (j.files && !w.f.stuck) { j.stop = 1; settle(j); } return o({}); }
      case 'job/stopgroup': for (const j of R.jobs.values()) if (j.group === b.group && j.files) { j.stop = 1; settle(j); } return o({});
      case 'core/stats': { const js = [...R.jobs.values()].filter(j => b.group ? j.group === b.group : true), run = js.filter(j => !j.finished), s = k => js.reduce((q, j) => q + (j[k] || 0), 0);
        const tr = run.filter(j => j.files[0]).map(j => ({ name: j.files[0].rel, group: j.group, srcFs: j.srcFs, dstFs: j.dstFs, size: j.files[0].size, bytes: j.files[0].got, percentage: 1, speed: R.speed, speedAvg: R.speed }));
        const le = js.map(j => j.lastError).filter(Boolean).pop();
        return o({ bytes: s('bytes'), totalBytes: s('total'), speed: run.length ? R.speed : 0, transfers: s('n'), totalTransfers: s('all'), errors: le ? 1 : 0, ...(le ? { lastError: le } : {}), elapsedTime: (CLOCK - R.born) / 1000, eta: run.length ? 60 : null, ...(tr.length ? { transferring: tr } : {}) }); }
      case 'core/transferred': return o({ transferred: [] });
      case 'operations/about': if (isDbx(n)) { if (w.f.dbxAuth && n === 'dropbox') return rcErr("couldn't fetch token: invalid_grant: maybe token expired?"); const u = used(); return o(w.f.dbxBlank ? { total: 0, used: 0, free: 0 } : { total: R.cap, used: u, free: u > R.cap ? 9223372036854775807 : R.cap - u }); } return o({ total: 1e13, used: 1e12, free: 9e12 });
      case 'operations/mkdir': if (isDbx(n)) R.dirs.add(full); else { const d = drive(acct(n)); let par = ''; for (const s of full.split('/')) { let f = kids(d, par).find(x => x.name === s); if (!f) { f = { id: id('D'), name: s, kind: 'drive#folder', parent_id: par, size: '0', phase: 'PHASE_TYPE_COMPLETE' }; d.files.set(f.id, f); } par = f.id; } } return res({});
      case 'operations/rmdir': { const d = drive(acct(n)), f = at(d, full); if (!f) return rcErr('directory not found', 404); f.trashed = true; return o({}); }
      case 'operations/list': { const l = ls(n, full); if (!l) return rcErr('error in ListJSON: directory not found', 404); const k = keep(b._filter);
        if ((b.opt || {}).recurse) return o({ list: l.filter(([q]) => k(q)).map(([q, s]) => ({ Path: q, Name: base(q), Size: s })) });
        const top = new Map(l.map(([q, s]) => [q.split('/')[0], q.includes('/') ? -1 : s])); if (!isDbx(n)) kids(drive(acct(n)), at(drive(acct(n)), full).id).forEach(f => top.has(f.name) || top.set(f.name, -1));
        return o({ list: [...top].map(([q, s]) => ({ Path: q, Name: q, Size: s, IsDir: s < 0 })) }); }
      case 'operations/stat': { if (b.fs === '/root') return o({ item: null }); let it = null;
        if (isDbx(n)) it = R.dbx.has(full) ? { Size: R.dbx.get(full) } : ls(n, full) ? { Size: -1, IsDir: true } : null; else { const d = drive(acct(n)), f = at(d, full); if (f) it = { ID: f.id, Size: f.kind === 'drive#folder' ? -1 : Number(f.size), IsDir: f.kind === 'drive#folder' }; }
        return res({ item: it && { Path: b.remote, Name: b.remote, ...it } }); }
      case 'operations/purge': case 'operations/deletefile': if (n === '' || b.fs[0] === ':') return o({});
        if (isDbx(n)) { const l = ls(n, full); if (!l) return rcErr('directory not found', 404); for (const [q] of l) R.dbx.delete(q ? full + '/' + q : full); return o({}); }
        { const d = drive(acct(n)), f = at(d, full); if (!f) return rcErr(p.endsWith('purge') ? 'directory not found' : 'object not found', 404); if (/movie|show|rel|\[auto-/i.test(f.name)) w.lastPurge = { acct: acct(n), name: f.name }; f.trashed = true; return o({}); }
      case 'sync/move': { const [a, ap] = split(b.srcFs), [, bp] = split(b.dstFs), d = drive(acct(a)), f = at(d, ap); if (!f) return end('directory not found'); f.name = base(bp); const par = at(d, bp.split('/').slice(0, -1).join('/')); if (par) f.parent_id = par.id; return end(); }
      case 'sync/copy': { const [a, ap] = split(b.srcFs), [, dp] = split(b.dstFs), l = ls(a, ap); if (!l) return end('error reading source root directory: directory not found'); const k = keep(b._filter);
        spawn(jid, b, l.filter(([q]) => k(q)).map(([q, s]) => ({ rel: q, to: dp + '/' + q, size: s, got: 0 })).filter(f => R.dbx.get(f.to) !== f.size), b.srcFs); return o({ jobid: jid }); }
      case 'operations/copyfile': { const [a, ap] = split(b.srcFs), d = acct(a) ? drive(acct(a)) : null, f = d && at(d, ap + '/' + b.srcRemote);
        if (b.dstFs[0] === ':') { const e = d.f.traffic ? OVER : d.f.captcha ? 'captcha_invalid: Verification code is invalid' : f ? '' : 'object not found'; end(e); R.jobs.get(jid).bytes = e ? 0 : 2097152; return o({ jobid: jid }); }
        if (!f) return end('object not found'); const to = split(b.dstFs)[1] + '/' + b.dstRemote; spawn(jid, b, R.dbx.get(to) === Number(f.size) ? [] : [{ rel: b.srcRemote, to, size: Number(f.size), got: 0 }], b.srcFs); return o({ jobid: jid }); }
    }
    return rcErr('unknown ' + p, 404);
  };

  /* ── 外面的世界 ── */
  const bg = []; const ctx = { waitUntil: p => bg.push(p), passThroughOnException() {} };
  w.kv = new KV(); w.tfEnv = { LINK_KEY: 'l', VPS_PASS: 'pw', CFG: w.kv, ...(opt.tf || {}) };
  globalThis.fetch = async (url, init = {}) => {
    const u = new URL(url), p = u.pathname, m = (init.method || 'GET').toUpperCase(), body = init.body ? JSON.parse(init.body) : null;
    if (u.host.startsWith('vps2.')) return rclone(p.slice(1), body || {}, init.headers.Authorization);
    if (u.host === 'transfer.cuven.us') { const { signal, ...i } = init; const r = await w.tf.fetch(new Request(url, i), w.tfEnv, ctx), t = await r.text(); const op = p.replace('/api/link/', ''); w.tfLog.push({ at: CLOCK, op, body, status: r.status, j: JSON.parse(t) }); if (process.env.LOUD) noisy(((CLOCK - T0) / M).toFixed(1), op, JSON.stringify(body).slice(0, 160), r.status, t.slice(0, 260)); return new Response(t, r); }
    if (u.host === 'lb.cuven.us') { const d = drive(w.lbAcct);
      if (p === '/api/link/versions') { const k = u.searchParams.get('src') + ':' + u.searchParams.get('id'); return w.tids[k] ? J({ title: 'T' + k.replace(':', ''), year: '2020', poster: '/p.jpg', items: w.tids[k] }) : J({ error: '没有' }, 404); }
      if (p === '/api/pikpush') { const it = body.items[0], par = d.files.get(body.parent), tv = u.searchParams.get('src') === 'tv'; if (!par || !live(d, par)) return J({ error: '目标文件夹不在了', gone: 1, items: [] }, 404);
        const v = Object.values(w.tids).flat().find(x => x.tid === it.tid), fid = id('F'), name = (tv ? 'Show.' : 'Movie.') + it.tid + (tv ? '.S01' : '.2020') + '.1080p.WEB-DL', size = v.mb * 1048576;
        d.files.set(fid, { id: fid, name, kind: 'drive#folder', parent_id: body.parent, size: '0', phase: 'PHASE_TYPE_RUNNING' });
        for (const [n, s] of tv ? [[name.replace('.S01', '.S01E01') + '.mkv', size / 2], [name.replace('.S01', '.S01E02') + '.mkv', size / 2], ['www.ads.url', 9]] : [[name + '.mkv', size], ['ad.txt', 9]]) { const f = id('v'); d.files.set(f, { id: f, name: n, kind: 'drive#file', parent_id: fid, size: String(s), phase: 'PHASE_TYPE_COMPLETE' }); }
        const task = id('T'); d.tasks.set(task, { id: task, phase: 'PHASE_TYPE_RUNNING', progress: 0, file_id: fid, file_name: name, at: CLOCK }); w.pushes.push({ tid: it.tid, acct: w.lbAcct, at: CLOCK }); return J({ items: [{ tid: it.tid, ok: 1, task, name, file: fid, fileName: name }], ok: 1, stop: '' }); }
      const par = u.searchParams.get('parent') || ''; if (u.searchParams.get('do') === 'mkdir') { const x = id('D'); d.files.set(x, { id: x, name: body.name, kind: 'drive#folder', parent_id: body.parent, size: '0', phase: 'PHASE_TYPE_COMPLETE' }); return J({ id: x, name: body.name }); }
      if (par && !d.files.has(par)) return J({ error: '文件夹不在了', gone: 1 }, 404); return J({ folders: kids(d, par).filter(f => f.kind === 'drive#folder').map(f => ({ id: f.id, name: f.name })) }); }
    if (u.host === 'stream.cuven.online') { if (p === '/api/tmdb/season') return J({ episodes: [{ ep: 1, air_date: '2020-01-01' }, { ep: 2, air_date: '2020-01-02' }] });
      const names = new Set([...R.dbx.keys()].flatMap(k => k.split('/'))); return J({ ok: true, root: '/auto', has: Object.fromEntries(u.searchParams.getAll('item').map(n => [n, names.has(n)])), where: {}, found: {}, tvSub: 'ram2' }); }
    if (u.host === 'user.mypikpak.com') return p.endsWith('/captcha/init') ? J({ captcha_token: 'ct' }) : p.endsWith('/signin') ? PW[body.username] === body.password ? J({ access_token: jwt(body.username), refresh_token: 'RT-' + body.username, sub: 'S', expires_in: 7200 }) : J({ error: 'invalid_account_or_password' }, 400) : J({ access_token: jwt(body.refresh_token.slice(3)), refresh_token: body.refresh_token, expires_in: 7200 });
    if (u.host === 'api-drive.mypikpak.com') { const d = drive(userOf(String((init.headers || {}).authorization || '').slice(7)));
      if (p === '/drive/v1/about') return J({ quota: { limit: String(10240 * G), usage: String(100 * G) } }); if (p === '/vip/v1/quantity/list') return J({ transfer: { download: { total_assets: 0, assets: 0 } } });
      if (p === '/drive/v1/tasks' && m === 'GET') { for (const [k, t] of [...d.tasks]) { t.progress = Math.min(99, (CLOCK - t.at) / (10 * M) * 100); if (CLOCK - t.at >= 10 * M) { d.tasks.delete(k); const f = d.files.get(t.file_id); if (f) f.phase = 'PHASE_TYPE_COMPLETE'; } } return J({ tasks: [...d.tasks.values()] }); }
      if (p === '/drive/v1/tasks') { for (const k of u.searchParams.getAll('task_ids')) { const t = d.tasks.get(k); d.tasks.delete(k); if (t && u.searchParams.get('delete_files') === 'true') { const f = d.files.get(t.file_id); if (f) f.trashed = true; } } return J({}); }
      if (p.startsWith('/drive/v1/files/')) { const f = d.files.get(decodeURIComponent(p.slice(16))); if (!f) return J({ error: 'file_not_found', error_code: 3 }, 404); if (m === 'PATCH') { f.name = body.name; return J(f); } if (d.f.traffic && f.kind === 'drive#file') return J({ error: 'monthly_download_size_exceeded', error_code: 3, error_description: OVER }, 400); return J({ ...f, trashed: !live(d, f) }); }
      if (p === '/drive/v1/files') return J({ files: kids(d, u.searchParams.get('parent_id') || '') }); if (p.endsWith(':batchMove')) { for (const k of body.ids) d.files.get(k).parent_id = body.to.parent_id; return J({}); } if (p.endsWith(':batchTrash')) { for (const k of body.ids) { const f = d.files.get(k); if (f) f.trashed = true; } return J({}); } }
    throw new Error('没模拟的地址 ' + url);
  };
  const v = world.n = (world.n || 0) + 1;
  w.tf = (await import(pathToFileURL(path.join(here, '..', 'worker.js')).href + '?w=' + v)).default; w.tj = (await import(pathToFileURL(TJ).href + '?w=' + v)).default;
  w.env = { DB: new D1(), ADMIN_KEY: 'k', LB_GATE: 'g', LINK_KEY: 'l' };
  w.api = async (p, b) => (await w.tj.fetch(new Request('https://tj/' + p, { method: b ? 'POST' : 'GET', headers: { 'content-type': 'application/json', 'x-admin-key': 'k' }, body: b ? JSON.stringify(b) : undefined }), w.env, ctx)).json();
  w.link = async (op, b) => { const r = await fetch('https://transfer.cuven.us/api/link/' + op, { method: 'POST', headers: { 'x-cuven-link': 'l' }, body: JSON.stringify(b || {}) }); return [r.status, await r.json()]; };
  await w.api('admin/api/cfg', { pkUser: 'a@x.com', pkPass: 'pa', batchWait: 10, ...(opt.cfg || {}) });
  w.add = (n, gb, src = 'movie') => { w.tids[src + ':' + n] = [{ tid: n * 10, title: '规格 1080p', mb: gb * 1024, res: '1080p', labels: [], total: src === 'tv' ? 2 : 0 }, { tid: n * 10 + 1, title: '规格 720p', mb: gb * 512, res: '720p', labels: [], total: src === 'tv' ? 2 : 0 }]; return w.api('admin/api/add', { src, id: n, season: 1 }); };
  w.tick = async () => { CLOCK = Math.floor(CLOCK / M) * M + M; await w.tj.scheduled({}, w.env, ctx); while (bg.length) await Promise.all(bg.splice(0)); };
  w.rows = () => w.env.DB.db.prepare('SELECT * FROM tj_req ORDER BY id').all().map(r => ({ ...r, d: JSON.parse(r.data) }));
  w.logs = i => w.env.DB.db.prepare('SELECT msg FROM tj_log' + (i == null ? '' : ' WHERE rid = ' + i) + ' ORDER BY id').all().map(x => x.msg);
  w.run = async (max, until) => { const t = CLOCK; while (CLOCK - t < max && !until(w)) await w.tick(); return (CLOCK - t) / M; };
  w.all = s => x => { const r = x.rows(); return r.length > 0 && r.every(y => y.stage === s); };
  w.brief = () => w.rows().map(r => [r.id, r.stage, r.note, r.d.code, r.d.wait, r.d.errs, r.d.vtries, r.d.ctries, r.d.lost]);
  /* 控制台换号：叫传输换，问到有结果；换成了过 gap 分钟再把新账号存进请求添加和影片库 */
  w.swap = async (user, gap = 0, more = {}) => { let [s, j] = await w.link('pikpak-auth', { user, pass: more.pass || PW[user], mkauto: 1, ...more }); for (let i = 0; i < 30 && ['switching', 'waiting'].includes(j.state); i++) { await w.tick(); [s, j] = await w.link('pikpak-auth-status', { id: j.id }); }
    if (j.state === 'done') { for (let i = 0; i < gap; i++) await w.tick(); w.lbAcct = user; await w.api('admin/api/cfg', { pkUser: user, pkPass: PW[user] }); } return j; };
  w.pulls = () => Math.max(...Object.values(w.pushes.reduce((a, p) => ({ ...a, [p.acct + p.tid]: (a[p.acct + p.tid] || 0) + 1 }), {})));
  w.bad = () => w.tfLog.filter(x => x.status >= 400).map(x => x.op + ' ' + x.status + ' ' + (x.j.code || '') + ' ' + String(x.j.error).slice(0, 90));
  return w;
}
const tell = w => ({ rows: w.brief(), bad: [...new Set(w.bad())].slice(-8), log: w.logs().slice(-14) });
const NEED = ['人机验证（只剩原生接口）', '请求添加记着的剩余是旧的', '两个 Dropbox，主的授权坏了'];
const only = process.env.ONLY, T = async (name, fn) => { const f0 = fail; if (only && !name.includes(only)) return; try { await fn(n => name + '：' + n); } catch (e) { ok(false, name + ' 抛错', String(e && e.stack || e).slice(0, 900)); }
  if (!TJ_CODES && NEED.includes(name) && fail > f0) { owed += fail - f0; fail = f0; console.log('  ↑ 要请求添加那边改（认 422 的 code、about 的 ok: 0），不算传输这边失败'); } };
const landed = (w, n) => [...w.R.dbx.keys()].filter(k => k.startsWith('auto/')).length === n;
const settleAll = (w, n) => { const [a, b] = ['a@x.com', 'b@x.com'].map(u => [...w.drives[u].files.values()].filter(f => !f.trashed && /^(Movie|Show)/.test(f.name) && f.parent_id === w.drives[u].auto).length); return a + b === n; };

/* ══ 一部电影、一季剧，从推送到清理 ══ */
for (const old of [0, 1]) await T('一部电影 + 一季剧' + (old ? '（rclone 1.71）' : ''), async t => {
  const w = await world({ old }); await w.add(1, 20); await w.add(2, 10, 'tv'); const min = await w.run(6 * H, w.all('done'));
  ok(w.all('done')(w) && landed(w, 3), t('都到了'), { min, dbx: [...w.R.dbx], ...tell(w) });
  ok(w.bad().length === 0, t('一路没有一个 4xx / 5xx'), w.bad());
  ok(settleAll(w, 0) && w.pulls() === 1 && Math.abs(w.read / G - 30) < 0.1, t('PikPak 那份清掉了，每样只下一次'), { read: w.read / G });
  ok(w.rows().every(r => !r.d.burn) && ![...w.R.dbx.keys()].some(k => /ads|ad\.txt/.test(k)), t('没多读，广告没传过去'));
});
await T('一批', async t => {
  const w = await world(); for (let i = 1; i <= 6; i++) await w.add(i, 10); const min = await w.run(8 * H, w.all('done')); const bc = w.tfLog.filter(x => x.op === 'batch-copy');
  ok(w.all('done')(w) && landed(w, 6) && bc.some(x => x.body.items.length >= 5), t('一起传完'), { min, bc: bc.map(x => [x.status, x.body.items.length]), ...tell(w) });
  ok(w.bad().length === 0 && Math.abs(w.read / G - 60) < 0.1, t('没有出错、没有重读'), { bad: w.bad(), read: w.read / G });
  ok(bc[0].j.total === 60 * G && bc[0].j.transfers === 10, t('总字节对得上；1 GB 机器实际只开 10 路'), bc[0].j);
});

/* ══ 传到一半换 PikPak 账号 ══ */
const midway = async (n = 3, opt) => { const w = await world(opt); w.R.speed = 20 * 1048576; for (let i = 1; i <= n; i++) await w.add(i, 20); await w.run(4 * H, x => x.opened.length && [...x.R.jobs.values()].some(j => j.files && !j.finished && j.bytes > 5 * G)); return w; };
for (const [name, gap, more, opt] of [['马上存', 0, {}], ['5 分钟后才存', 5, {}], ['40 分钟后才存', 40, {}], ['WebDAV 一起换', 2, { webdavUser: 'wdb', webdavPass: 'x' }], ['1.71', 2, {}, { old: 1 }]]) await T('传到一半换号（' + name + '）', async t => {
  const w = await midway(3, opt); const t0 = CLOCK, r0 = w.read, j = await w.swap('b@x.com', gap, more);
  ok(j.state === 'done' && j.ok === 1, t('换成了'), j);
  const min = await w.run(12 * H, w.all('done'));
  ok(w.all('done')(w) && landed(w, 3), t('在新账号上重推、传完'), { min, ...tell(w) });
  ok(!w.opened.some(o => o.at > t0 + M && o.acct === 'a@x.com'), t('换完没有一个作业去旧账号上拿'), w.opened.filter(o => o.at > t0));
  ok(w.rows().every(r => !r.d.code && !(r.d.tried || []).length) && !w.logs().some(l => /换下一个规格|放弃 /.test(l)), t('没有换规格、没有判失败'), w.logs().filter(l => /规格|放弃/.test(l)));
  ok(w.pushes.filter(p => p.acct === 'b@x.com').length <= 3 && w.read - r0 <= 61 * G, t('每部最多重推一次、重读一次'), { pushes: w.pushes, read: (w.read - r0) / G });
  if (gap < 40) ok(!w.logs().some(l => /出错（第/.test(l)), t('一次出错都没记'), w.logs().filter(l => /出错/.test(l)));
  const src = w.tfLog.filter(x => x.op === 'ping').pop();
  if (more.webdavUser) { const [, p] = await w.link('ping'); ok(p.source === 'webdav', t('认出 WebDAV 是同一个账号，切回去'), p.source); }
});
for (const stage of ['download', 'clean', 'check', 'rename', 'verify', 'purge']) await T('走到「' + stage + '」时换号', async t => {
  const w = await world(); await w.add(1, 20); await w.add(2, 10, 'tv'); await w.run(6 * H, x => x.rows().some(r => r.stage === stage)); const j = await w.swap('b@x.com', 3); const min = await w.run(14 * H, w.all('done'));
  ok(j.state === 'done' && w.all('done')(w) && landed(w, 3), t('都传完'), { min, ...tell(w) });
  ok(!w.logs().some(l => /换下一个规格|放弃 |判失败/.test(l)) && !w.logs().some(l => /出错（第/.test(l)), t('没有换规格、没有记出错'), w.logs().filter(l => /规格|放弃|出错/.test(l)));
});
await T('换过去再换回来', async t => {
  const w = await midway(3); await w.swap('b@x.com', 2); for (let i = 0; i < 25; i++) await w.tick(); const j = await w.swap('a@x.com', 2); const min = await w.run(14 * H, w.all('done'));
  ok(j.state === 'done' && w.all('done')(w) && landed(w, 3), t('传完'), { min, ...tell(w) }); ok((await w.link('ping'))[1].source === 'webdav' && !Object.values(w.drives).some(d => [...d.files.values()].some(f => /^cuven-check/.test(f.name) && !f.trashed)), t('来源切回 WebDAV，认账号的空文件夹不留在两个网盘上'), Object.entries(w.drives).map(([u, d]) => [u, [...d.files.values()].filter(f => /^cuven-check/.test(f.name) && !f.trashed).length]));
});
await T('换不成', async t => {
  const w = await midway(3); const j = await w.swap('b@x.com', 0, { pass: 'wrong' });
  ok(j.state === 'failed' && j.kept === 1, t('密码错：没换'), j); const min = await w.run(6 * H, w.all('done'));
  ok(w.all('done')(w) && landed(w, 3) && w.pulls() === 1 && Math.abs(w.read / G - 60) < 0.5, t('在传的没受影响'), { min, read: w.read / G, ...tell(w) });
});
await T('作业停不下来', async t => {
  const w = await midway(3); w.f.stuck = 1; let [s, j] = await w.link('pikpak-auth', { user: 'b@x.com', pass: 'pb', mkauto: 1 });
  for (let i = 0; i < 14; i++) await w.tick(); w.f.stuck = 0; [s, j] = await w.link('pikpak-auth-status');
  ok(j.state === 'failed' && j.code === 'busy' && w.R.conf.pikpak.user === 'a@x.com', t('10 分钟停不下来：作废，还是旧账号'), j);
  const min = await w.run(8 * H, w.all('done')); ok(w.all('done')(w) && landed(w, 3) && w.pulls() === 1, t('接着传完'), { min, ...tell(w) });
  ok(!w.logs().some(l => /出错（第/.test(l)), t('等的时候不算出错'), w.logs().filter(l => /出错/.test(l)));
});
await T('换到一半坏了退回旧账号', async t => {
  const w = await midway(3); await w.link('pikpak-auth', { user: 'b@x.com', pass: 'pb', mkauto: 1 });
  const st = JSON.parse(await w.kv.get('tf:swap')), a = { type: 'pikpak', user: 'a@x.com', pass: 'O(pa)', token: JSON.stringify({ access_token: jwt('a@x.com') }) };
  w.R.conf['cuven-pikpak-prev'] = a; w.R.conf.pikpak = { type: 'pikpak' }; await w.kv.delete('tf:src'); await w.kv.put('tf:swap', JSON.stringify({ ...st, step: 'restore', ended: 0, lease: 0 }));      // 就在这时候控制台重启，没人问了
  const min = await w.run(8 * H, w.all('done'));
  ok(w.R.conf.pikpak.user === 'a@x.com' && w.all('done')(w) && landed(w, 3) && w.pulls() === 1, t('请求添加平常的调用顺手把它退完，接着传'), { min, ...tell(w) });
});

/* ══ webdavIs: checking ══ */
await T('WebDAV 还在认', async t => {
  const w = await world(); await w.swap('b@x.com'); await w.add(1, 20); await w.add(2, 20); const min = await w.run(6 * H, w.all('done'));
  ok(w.all('done')(w) && landed(w, 2) && w.opened.every(o => /^pikpak:/.test(o.src) && o.acct === 'b@x.com'), t('走原生接口传完'), { min, o: w.opened, ...tell(w) });
  ok(w.tfLog.filter(x => /copy/.test(x.op) && x.status === 200).every(x => x.j.from === 'pikpak') && w.opened.every(o => o.cfg.SizeOnly || !/sync/.test(o.src)), t('回包说清楚用的是原生'), w.tfLog.filter(x => /copy/.test(x.op)).map(x => x.j));
});

/* ══ rclone 重启、作业全丢；作业号从头数 ══ */
for (const [name, n, every] of [['一次', 3, 0], ['每 12 分钟一次、连着 5 次', 3, 12]]) await T('rclone 重启（' + name + '）', async t => {
  const w = await midway(n); w.restart(); for (let i = 0; i < (every ? 4 : 0); i++) { for (let k = 0; k < every; k++) await w.tick(); w.restart(); }
  const min = await w.run(14 * H, w.all('done'));
  ok(w.all('done')(w) && landed(w, n) && w.pulls() === 1, t('从断点接着传完'), { min, read: w.read / G, ...tell(w) });
  ok(!w.logs().some(l => /核对不一致/.test(l)), t('作业号从头数：没把别人的作业当成自己传完了'), w.logs().filter(l => /不一致|丢|没了/.test(l)));
});
await T('rclone 重启后作业号正好被别的调用占了', async t => {
  const w = await midway(3); const b = JSON.parse(w.env.DB.db.prepare('SELECT data FROM tj_batch').get().data); w.restart(); while (w.R.next < b.job + 3) await w.link('exists', { items: ['x'] });
  const min = await w.run(14 * H, w.all('done')); ok(w.all('done')(w) && landed(w, 3), t('传完'), { min, ...tell(w) });
  ok(w.logs().some(l => /作业没了/.test(l)) && !w.logs().some(l => /核对不一致/.test(l)), t('认得出那不是自己的作业'), w.logs().filter(l => /不一致|没了|传完/.test(l)));
});
await T('改名的时候 rclone 重启', async t => {
  const w = await world(); await w.add(2, 10, 'tv'); await w.run(4 * H, x => x.rows()[0].stage === 'rename' && x.rows()[0].d.job); const was = w.rows()[0].d.job; w.drives['a@x.com'].files.get(w.rows()[0].d.file).name = w.rows()[0].d.fname; w.restart(); while (w.R.next < was + 3) await w.link('exists', { items: ['x'] });
  const min = await w.run(6 * H, w.all('done')); ok(w.all('done')(w) && landed(w, 2) && w.pulls() === 1 && !w.logs().some(l => /出错/.test(l)), t('照样走完'), { min, ...tell(w) });
});

/* ══ 部署那一刻：旧版传输开的作业、存的状态，新版接不接得上（TF_FROM=旧版 worker.js 的路径，不给就跳过） ══ */
if (process.env.TF_FROM) for (const [name, n, tv, until] of [['在传', 3, 0, x => [...x.R.jobs.values()].some(j => j.files && !j.finished && j.bytes > 5 * G)], ['在改名', 0, 1, x => x.rows()[0].stage === 'rename' && x.rows()[0].d.job], ['等流量重置', 2, 0, x => x.rows().some(r => r.d.wait === 'pktraffic')]]) await T('换版本（' + name + '）', async t => {
  const w = await world(); const now = w.tf; w.tf = (await import(pathToFileURL(path.resolve(process.env.TF_FROM)).href + '?w=' + world.n)).default; w.R.speed = 20 * 1048576;
  if (name === '等流量重置') { w.drives['a@x.com'].f.traffic = 1; await w.api('admin/api/cfg', { overTraffic: 'hold' }); const s = w.R.conf; s.webdav = { ...s.pikpak }; w.tfEnv.RC_WEBDAV = 'pikpak:'; }
  for (let i = 1; i <= n; i++) await w.add(i, 20); if (tv) await w.add(9, 10, 'tv'); await w.run(4 * H, until); const o = w.opened.length, was = w.tf; for (let i = 0; i < 6; i++) { w.tf = i % 2 ? was : now; await w.tick(); } w.tf = now;       // 部署那几分钟新旧两版轮着答
   if (name === '等流量重置') { await w.run(H, () => false); w.drives['a@x.com'].f.traffic = 0; }
  const min = await w.run(2 * D, w.all('done')); ok(w.all('done')(w) && landed(w, n + 2 * tv) && w.pulls() === 1, t('接着走完'), { min, ...tell(w) });
  ok(!w.logs().some(l => /出错（第|换下一个规格/.test(l)) && (name !== '在传' || w.opened.length === o), t('没有出错、没有多开作业'), { log: w.logs().filter(l => /出错|规格|没了/.test(l)), o, n: w.opened.length });
});

/* ══ 传输的 KV 读到旧的 ══ */
await T('KV 晚一分钟', async t => {
  const w = await midway(3); w.kv.lag = 60e3; const j = await w.swap('b@x.com', 2); const min = await w.run(12 * H, w.all('done'));
  ok(w.R.conf.pikpak.user === 'b@x.com' && w.R.conf.pikpak.token && !Object.keys(w.R.conf).some(k => /^cuven/.test(k)), t('远端没写坏'), w.R.conf); ok(w.all('done')(w) && landed(w, 3), t('传完'), { min, j, ...tell(w) });
});

/* ══ 连不上 ══ */
await T('VPS 连不上 1 小时', async t => {
  const w = await midway(3); const r0 = w.read; w.f.vps = 1; const t0 = CLOCK; while (CLOCK - t0 < H) await w.tick(); w.f.vps = 0; const min = await w.run(6 * H, w.all('done'));
  ok(w.all('done')(w) && landed(w, 3) && w.pulls() === 1 && w.read <= 60.5 * G, t('好了以后接着，不重下'), { min, read: w.read / G, ...tell(w) });
  ok(min < 90, t('恢复后很快接上'), min);
});

/* ══ 外部限制：流量、人机验证、空间 ══ */
await T('流量用完（原生接口）', async t => {
  const w = await world(); await w.swap('b@x.com'); w.drives['b@x.com'].f.traffic = 1; for (let i = 1; i <= 3; i++) await w.add(i, 20); await w.run(30 * H, () => false);
  ok(w.read < G && w.rows().every(r => ['ready', 'copy'].includes(r.stage) && r.d.wait === 'pktraffic'), t('都在等流量，没有烧'), { read: w.read / G, opened: w.opened.length, ...tell(w) });
  ok(!w.logs().some(l => /出错（第/.test(l)), t('不算出错'), w.logs().filter(l => /出错/.test(l)).slice(0, 5));
  w.drives['b@x.com'].f.traffic = 0; const min = await w.run(2 * D, w.all('done')); ok(w.all('done')(w) && landed(w, 3), t('重置以后自己接着传完'), { min, ...tell(w) });
});
await T('人机验证（只剩原生接口）', async t => {
  const w = await world(); await w.swap('b@x.com'); w.drives['b@x.com'].f.captcha = 1; for (let i = 1; i <= 3; i++) await w.add(i, 20); await w.run(20 * H, () => false);
  ok(w.rows().every(r => ['ready', 'copy'].includes(r.stage) && !r.d.code), t('20 小时：等着，没判失败'), { opened: w.opened.length, ...tell(w) });
  ok(!w.logs().some(l => /出错（第/.test(l)), t('不算出错'), w.logs().filter(l => /出错（第/.test(l)).slice(-6));
  w.drives['b@x.com'].f.captcha = 0; const min = await w.run(D, w.all('done')); ok(w.all('done')(w) && landed(w, 3), t('过了验证自己接着传完'), { min, ...tell(w) });
});
await T('Dropbox 满了', async t => {
  const w = await world(); w.R.cap = 15 * G; w.R.dbx.set('old/x', 14 * G); for (let i = 1; i <= 3; i++) await w.add(i, 20); await w.run(20 * H, () => false);
  ok(w.read < 21 * G && w.rows().every(r => ['ready', 'copy'].includes(r.stage) && !r.d.code), t('等空间，没有反复下'), { read: w.read / G, ...tell(w) });
  ok(!w.logs().some(l => /出错（第/.test(l)), t('不算出错'), w.logs().filter(l => /出错（第/.test(l)).slice(-6));
  w.R.cap = 10240 * G; const min = await w.run(D, w.all('done')); ok(w.all('done')(w) && landed(w, 3), t('腾出空间自己接着传完'), { min, ...tell(w) });
});
await T('Dropbox 传到一半满了', async t => {
  const w = await midway(3); w.R.cap = 21 * G; await w.run(10 * H, () => false); const r1 = w.read;
  ok(r1 < 90 * G && w.rows().every(r => !r.d.code && r.stage !== 'failed'), t('10 小时没有反复整份下'), { read: r1 / G, ...tell(w) });
  ok(!w.logs().some(l => /出错（第/.test(l)), t('不算出错'), w.logs().filter(l => /出错（第/.test(l)).slice(-6));
  w.R.cap = 10240 * G; const min = await w.run(D, w.all('done')); ok(w.all('done')(w) && landed(w, 3), t('腾出空间传完'), { min, read: w.read / G, ...tell(w) });
});
await T('请求添加记着的剩余是旧的', async t => {
  const w = await world(); await w.add(1, 20); await w.run(6 * H, x => x.rows()[0].stage === 'clean'); await w.link('about'); w.env.DB.db.prepare("INSERT OR REPLACE INTO tj_kv (k, v) VALUES ('tf:space', ?)").run(JSON.stringify({ at: CLOCK + 20 * M, list: [{ remote: 'dropbox:', ok: 1, total: 1e13, used: 0, free: 1e13 }] })); w.R.cap = 5 * G;
  await w.run(12 * H, () => false); ok(w.read === 0 && !w.rows()[0].d.code && !w.logs().some(l => /出错（第/.test(l)), t('传输拒开的 422 dst_full：等空间，不算出错'), tell(w));
  w.R.cap = 10240 * G; const min = await w.run(D, w.all('done')); ok(w.all('done')(w), t('腾出空间传完'), { min, ...tell(w) });
});
await T('两个 Dropbox，主的授权坏了', async t => {
  const w = await world({ tf: { RC_DROPBOX_MORE: 'dropbox3:' } }); w.R.conf.dropbox3 = { type: 'dropbox', token: 'x' }; w.f.dbxAuth = 1; await w.add(1, 20); const min = await w.run(6 * H, w.all('done'));
  ok(w.opened.length && w.opened.every(o => /^dropbox3/.test(o.dst)), t('放到问得到的那个'), { o: w.opened, min, ...tell(w) });
});
await T('刚被拦过流量、请求添加还不知道', async t => {
  const w = await world(); await w.swap('b@x.com'); await w.kv.put('tf:wait', JSON.stringify({ pikpak: { at: CLOCK + 25 * M, used: 4.1 * 1024 ** 4, limit: 4 * 1024 ** 4 } })); await w.add(1, 20); let seen = 0; await w.run(3 * H, x => { if (x.rows()[0].d.wait === 'pktraffic' || x.logs().some(l => /4\.1 \/ 4 TB/.test(l))) seen = 1; return x.all('done')(x); });
  ok(seen && w.all('done')(w) && !w.logs().some(l => /出错（第/.test(l)), t('传输拒开的 422：当流量用完等着，探通了接着传'), tell(w));
  ok(w.logs().some(l => /4\.1 \/ 4 TB/.test(l)), t('用了多少、上限多少也传得过去'), w.logs().filter(l => /流量/.test(l)));
});
await T('Dropbox 剩多少问不到', async t => {
  const w = await world(); w.f.dbxBlank = 1; await w.add(1, 20); const min = await w.run(6 * H, w.all('done')); ok(w.all('done')(w) && landed(w, 1), t('不当成满，照传'), { min, ...tell(w) });
});
console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 和请求添加的联合测试 ${pass} 项全部通过${owed ? '，' + owed + ' 项等请求添加改' : ''}`);
process.exit(fail ? 1 : 0);
