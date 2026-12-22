// v25.34：会改东西的接口要后台的口令；播放、字幕、列文件夹只认片库文件夹里的影片和字幕；
// 强制重列、上映提醒有上限；自检页不写账号是谁的。用一个内存里的 Dropbox 替身：node tests/closed.mjs
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 500) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };

class MemR2 {
  constructor() { this.m = new Map(); }
  async put(k, v) { this.m.set(k, { body: typeof v === 'string' ? v : Buffer.from(v).toString('utf8'), etag: crypto.randomUUID() }); return { etag: this.m.get(k).etag }; }
  async get(k) { const e = this.m.get(k); return e ? { body: { cancel: async () => {} }, etag: e.etag, json: async () => JSON.parse(e.body), text: async () => e.body, customMetadata: {} } : null; }
  async head(k) { const e = this.m.get(k); return e ? { etag: e.etag, customMetadata: {} } : null; }
  async delete(k) { this.m.delete(k); }
  async list({ prefix = '' } = {}) { return { objects: [...this.m.keys()].filter(k => k.startsWith(prefix)).map(key => ({ key, size: 1 })), truncated: false }; }
}
const R2 = new MemR2();
const TOKEN = 'a'.repeat(32), BEARER = { authorization: 'Bearer ' + TOKEN };
// 照生产来：没设 AUTH_SECRET（没有登录这一层），接口自己要守得住
Object.assign(H.env, { ROOT_FOLDER: '/ram', TV_FOLDER: '/ram2', FILE_CACHE: R2, OS_ADMIN_TOKEN: TOKEN, MAIL_TO: 'owner@example.com', RESEND_API_KEY: 'x' });
delete H.env.AUTH_SECRET;

const D = { asked: [], listed: [], deletes: 0, mails: 0 };
const T0 = Date.parse('2026-06-01T00:00:00Z');
const FILES = ['/ram/Alpha.2020.1080p.mkv', '/ram/Alpha.2020.2160p.mkv', '/ram/Alpha.2020.2160p.zh.srt', '/ram2/Show/S01/Show.S01E01.mkv', '/auto/Fresh.2025.mkv',
  '/private/Home.Video.mkv', '/private/notes.srt', '/ram-old/Old.2001.mkv', '/ram/readme.txt'].map((p, i) => ({ '.tag': 'file', name: p.split('/').pop(), path_display: p,
  path_lower: p.toLowerCase(), id: 'id:f' + i, size: 2e9 + i, content_hash: String(i).repeat(64).slice(0, 64), server_modified: new Date(T0).toISOString().replace('.000', ''), client_modified: '2009-01-01T00:00:00Z' }));
const base = globalThis.fetch;
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host === 'api.resend.com') { D.mails++; return Response.json({ id: 'm' }); }
  if (u.host === 'api.themoviedb.org' && u.pathname === '/3/authentication') { D.tmAsked++; if (!D.tm) throw new TypeError('fetch failed'); return Response.json({ success: D.tm === 200 }, { status: D.tm }); }
  if (u.host !== 'api.dropboxapi.com') return base(input, init);
  if (u.pathname === '/oauth2/token') return Response.json({ access_token: 'tok', expires_in: 14400 });
  if (u.pathname === '/2/users/get_current_account') return Response.json({ account_id: 'dbid:x', email: 'someone@example.com', name: { display_name: 'Some One' }, account_type: { '.tag': 'pro' } });
  const b = await req.clone().json().catch(() => ({}));
  if (u.pathname === '/2/files/list_folder') {
    D.listed.push(b.path || '/');
    const dir = String(b.path || '').toLowerCase();
    return Response.json({ entries: FILES.filter(f => f.path_lower.startsWith(dir + '/')), has_more: false, cursor: 'c' });
  }
  if (u.pathname === '/2/files/list_folder/continue') return Response.json({ entries: [], has_more: false, cursor: 'c' });
  if (u.pathname === '/2/files/list_folder/get_latest_cursor') return Response.json({ cursor: 'c' });
  if (u.pathname === '/2/files/get_temporary_link') {
    D.asked.push(b.path);
    const f = FILES.find(x => x.path_lower === String(b.path).toLowerCase() || x.id === b.path);
    return f ? Response.json({ link: 'https://dl.test' + '/Movies/still_hevc.mkv', metadata: { ...f } })
      : new Response(JSON.stringify({ error_summary: 'path/not_found/..' }), { status: 409 });
  }
  if (/delete/.test(u.pathname)) { D.deletes++; return Response.json({ metadata: {} }); }
  return Response.json({});
};
const call = async (u, method = 'GET', headers = {}, body) => {
  const r = await H.worker.fetch(new Request('https://w.test' + u, { method, headers: { 'content-type': 'application/json', ...headers }, body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);
  const text = await r.text().catch(() => '');
  let j = null; try { j = JSON.parse(text); } catch {}
  await settle();
  return { status: r.status, j, text, h: r.headers };
};
const q = encodeURIComponent;
await R2.put('lib-lock/ids.json', JSON.stringify({ at: 1, files: [['/was/Gone.2001.mkv', 'id:f7', '', 1]] }));   // 上次锁定时记下的名单

// ── 片库先热起来
let r = await call('/api/refresh', 'GET', BEARER);
r = await call('/api/all');
ok(r.status === 200 && r.j.videos.some(v => v.path === '/ram/Alpha.2020.2160p.mkv'), '不登录也看得到片库（App 现在就是这样）', r.j && r.j.videos);

// ── 删文件、发信：要后台的口令
for (const [name, h] of [['没带口令', {}], ['口令不对', { authorization: 'Bearer ' + 'b'.repeat(32) }], ['带着登录 Cookie', { Cookie: 'auth=1.x' }]]) {
  r = await call('/api/dupes/prune?confirm=1', 'POST', h);
  ok(r.status === 401 && D.deletes === 0, `删重复：${name} → 401，一个文件都没删`, [r.status, D.deletes]);
}
r = await call('/api/dupes/prune', 'POST');
ok(r.status === 401 && !/gen|summary/.test(r.text), '删重复：没带口令的连要删几个都不说', r.text);
ok((await call('/api/dupes/prune')).status === 405, '删重复：GET 照旧 405');
r = await call('/api/dupes/prune', 'POST', BEARER);
ok(r.status === 428 && r.j.gen && D.deletes === 0, '删重复：后台带着口令来的照旧（还要 confirm）', r.status);
r = await call('/api/dupes?mail=1');
ok(r.status === 401 && D.mails === 0, '发报告：没带口令 → 401，一封都没发', [r.status, D.mails]);
r = await call('/api/dupes');
ok(r.status === 200 && Array.isArray(r.j.groups), '看重复列表：照旧不用口令', r.status);
{
  const tok = H.env.OS_ADMIN_TOKEN; delete H.env.OS_ADMIN_TOKEN;
  ok((await call('/api/dupes/prune?confirm=1', 'POST', BEARER)).status === 404 && D.deletes === 0, '没配后台口令的 Worker：这个接口当没有');
  H.env.OS_ADMIN_TOKEN = tok;
}
r = await call('/dupes');
ok(r.status === 200 && !/dupes\/prune|mail=1/.test(r.text) && /security\.cuven\.us/.test(r.text), '重复列表那一页：只看，清理去后台');
for (const [, src] of r.text.matchAll(/<script>([\s\S]*?)<\/script>/g)) { let good = true; try { new Function(src); } catch { good = false; } ok(good, '重复列表那一页的脚本读得通'); }

// ── 强制重列：5 分钟一次，带口令的不限
const listsOf = async f => { const n = D.listed.length; await f(); return D.listed.length - n; };
r = await call('/api/refresh');
ok(r.status === 200 && !r.j.skipped, '手动刷新：头一次照做', r.j);
let n = await listsOf(async () => { r = await call('/api/refresh'); });
ok(r.status === 200 && r.j.skipped === true && n === 0, '手动刷新：紧跟着再叫不重列', [r.j, n]);
n = await listsOf(async () => { r = await call('/api/refresh', 'GET', BEARER); });
ok(r.status === 200 && !r.j.skipped && n > 0, '手动刷新：后台带着口令来的不限', [r.j, n]);
await call('/api/tv?refresh=1');
n = await listsOf(async () => { r = await call('/api/tv?refresh=1'); });
ok(r.status === 200 && Array.isArray(r.j.series) && n === 0, '剧集表强制重列：紧跟着再叫给现成的', [r.status, n]);

// ── 播放：只认片库文件夹里的影片
const play = async p => { const k = D.asked.length; const x = await call('/stream?path=' + q(p), 'GET', { Range: 'bytes=0-1' }); return [x.status, D.asked.length - k, x.h.get('x-stream-code') || x.text]; };
for (const p of ['/ram/Alpha.2020.2160p.mkv', '/RAM/alpha.2020.2160p.MKV', '/ram2/Show/S01/Show.S01E01.mkv', '/auto/Fresh.2025.mkv']) {
  const x = await play(p); ok(x[0] !== 404 && x[1] >= 1, '能放：' + p, x);
}
for (const p of ['/private/Home.Video.mkv', '/ram-old/Old.2001.mkv', '/ram/../private/Home.Video.mkv', '/ram/readme.txt', '/private/notes.srt', 'ram/Alpha.2020.2160p.mkv', 'id:f5', '/', '/ram']) {
  const x = await play(p); ok(x[0] === 404 && x[1] === 0, '不给（连 Dropbox 都没问）：' + p, x);
}
r = await call('/stream?path=' + q('/private/Home.Video.mkv'));
ok(/moved/.test(r.text), '不给的和「挪走了」一样回，App 会刷新片库', r.text.slice(0, 200));
r = await call(`/hls/0.0.${Buffer.from('/private/Home.Video.mkv').toString('base64url')}/master.m3u8`);
ok(r.status === 404 && /moved/.test(r.text) && !D.asked.includes('/private/Home.Video.mkv'), 'HLS：片库外面的不给', [r.status, r.text.slice(0, 80)]);
r = await call(`/hls/0.0.${Buffer.from('/ram/Alpha.2020.2160p.mkv').toString('base64url')}/info.json`);
ok(!/moved/.test(r.text), 'HLS：片库里的照旧', [r.status, r.text.slice(0, 80)]);
// 片库的文件夹整个换掉以后，App 手里的旧路径：锁定那一刻记着的还认
let gone = await play('/was/Gone.2001.mkv');
ok(gone[0] !== 404 || gone[1] >= 1, '锁定时在片库里的，文件夹换了也按编号找得到', gone);

// ── 字幕
r = await call('/api/subs?path=' + q('/private/Home.Video.mkv'));
ok(r.status === 200 && r.j.subs.length === 0 && !D.listed.includes('/private'), '字幕列表：片库外面的回空，也不去列那个文件夹', [r.j, D.listed.includes('/private')]);
let k = D.asked.length;
r = await call('/api/subs/vtt?path=' + q('/private/notes.srt'));
ok(r.status === 404 && D.asked.length === k, '字幕文件：片库外面的 404', r.status);
k = D.asked.length;
await call('/api/subs/vtt?path=' + q('/ram/Alpha.2020.2160p.zh.srt'));
ok(D.asked.length > k, '字幕文件：片库里的照旧去取');
ok((await call('/api/subs/vtt?path=' + q('/ram/Alpha.2020.2160p.mkv'))).status === 400, '字幕文件：不是字幕的照旧 400');

// ── 列文件夹
r = await call('/api/list?path=' + q('-old'));
ok(r.status === 404 && !D.listed.includes('/ram-old'), '列文件夹：拼不出片库外面的路径', [r.status, D.listed.slice(-3)]);
ok((await call('/api/list?path=' + q('/../private'))).status === 404 && !D.listed.some(p => /private/.test(p)), '列文件夹：.. 不认');
ok((await call('/api/list')).status === 200, '列文件夹：根目录照旧');

// ── 自检页：不写是谁的账号
r = await call('/health');
ok(/Account<\/span><span>✅/.test(r.text) && !/Some One|example\.com|someone/.test(r.text), '自检页只说账号通不通', r.text.match(/Account[^\n]{0,80}/));

// ── 自检页（v25.37）：TMDB 的钥匙真的去问一次，不认了打 ⚠️（后台靠这一行提醒）；一时没答上来的不算坏
const tm = async () => (await call('/health')).text.match(/>TMDB<\/span><span>([^<]*)/)?.[1];
H.env.TMDB_API_KEY = 'tk-secret-1'; D.tm = 401; D.tmAsked = 0;
r = await tm();
ok(/^⚠️ 钥匙不认了（HTTP 401）/.test(r) && !/tk-secret/.test(r), 'TMDB 钥匙被停了：打 ⚠️，不带钥匙', r);
await tm(); ok(D.tmAsked === 1, '十分钟里不重复问', D.tmAsked);
H.env.TMDB_API_KEY = 'tk-secret-2'; D.tm = 200; r = await tm(); ok(r === '✅' && D.tmAsked === 2, '换了钥匙马上重新问', [r, D.tmAsked]);
H.env.TMDB_API_KEY = 'tk-secret-3'; D.tm = 503; r = await tm(); ok(/^✅ 已配（这会儿没问到 TMDB，HTTP 503）/.test(r), 'TMDB 自己出错：不算钥匙坏', r);
H.env.TMDB_API_KEY = 'tk-secret-4'; D.tm = 0; r = await tm(); ok(/^✅ 已配（这会儿没问到 TMDB）/.test(r), '连不上：不算钥匙坏', r);
H.env.TMDB_API_KEY = ''; r = await tm(); ok(/^❌ 未配 TMDB_API_KEY/.test(r), '没填：照旧 ❌', r);

// ── 上映提醒：一个人对一部片只有一份
const remind = (id, action = 'subscribe', email = 'a@example.com') => call('/api/coming-soon/remind', 'POST', {}, { id, title: 'x', email, action });
const kept = () => [...R2.m.keys()].filter(x => x.startsWith('remind/v1/'));
for (let i = 0; i < 5; i++) await remind('12345', i % 2 ? 'unsubscribe' : 'subscribe');
ok(kept().length === 1 && JSON.parse(R2.m.get(kept()[0]).body).action === 'subscribe', '按五下还是一份，最后一次说了算', kept());
await remind('12345', 'subscribe', 'b@example.com'); await remind('cs-2607-a');
ok(kept().length === 3, '别的人、别的片各一份', kept());
ok((await remind('../x')).status === 400 && kept().length === 3, '编号不像样的不收');

{ // v25.38：网页真的发的那种编号（web/index.html 里 id: 'np-' + it.id）收得下。以前（v25.34 起）漏了它，网页上的「加入时邮件提醒我」全被拒收
  const web = (await import('node:fs')).readFileSync(new URL('../web/index.html', import.meta.url), 'utf8'), pre = /id: '([a-z]+-)' \+ it\.id,/.exec(web)?.[1];
  ok(pre === 'np-', '网页发的编号前缀', pre);
  const r = await remind(pre + '1011985'); await settle();
  ok(r.status === 202 && [...R2.m.keys()].some(k => k.startsWith('remind/v1/' + pre + '1011985-')), '网页的编号存得下', r.status);
}

console.log(`${fail ? '✗' : '✓'} 收口 ${pass} 项通过${fail ? `，${fail} 项失败` : ''}`);
process.exit(fail ? 1 : 0);
