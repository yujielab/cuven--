// 网页版的登录、账户、浏览、搜索、详情、返回（播放器和续播在 web.mjs）。Playwright + Chromium
//   node tests/web-pages.mjs              （需要 playwright；PLAYWRIGHT_PATH 可指定其 index.js）
//   node tests/web-pages.mjs 闸门 账户     只跑名字里带这些字的几段
// 页面全在本机开：照 tools/tv-deploy/worker.js 托管 web/ 的三个文件（别的路径一律回 index.html），
// security.cuven.us、stream.cuven.online、图片、iTunes 都是这里的假回包，其余网址一律拦下 —— 一个字节都不出本机。
// 人和片都是编的
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const WEB = path.join(HERE, '..', 'web');
let pw;
try { pw = await import(process.env.PLAYWRIGHT_PATH || 'playwright'); } catch { console.log('跳过：没有 playwright'); process.exit(0); }
const { chromium, devices } = pw.default || pw;
let pass = 0, fail = 0;
const ok = (c, m, got) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m, got === undefined ? '' : '（得到 ' + JSON.stringify(got) + '）'); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));

/* ══ 本机托管 ══ */
const FILES = { '/': 'index.html', '/pair.js': 'pair.js', '/pair-density.png': 'pair-density.png' };
const TYPES = { html: 'text/html; charset=utf-8', js: 'text/javascript; charset=utf-8', png: 'image/png' };
const served = [];                              // 要过哪些路径（不该再有 ac.html）
const EVIL = {};                                // 别的网站的页面（另一个端口，见「消息」那一段）
const srv = http.createServer((q, r) => {
  const p = new URL(q.url, 'http://x').pathname;
  if (EVIL[p]) { r.writeHead(200, { 'Content-Type': TYPES.html }); r.end(EVIL[p]); return; }
  served.push(q.url);
  const f = FILES[p] || 'index.html';
  r.writeHead(200, { 'Content-Type': TYPES[f.split('.').pop()], 'Cache-Control': 'no-store' });
  r.end(fs.readFileSync(path.join(WEB, f)));
});
await new Promise(r => srv.listen(0, r));
const PORT = srv.address().port, ORIGIN = `http://127.0.0.1:${PORT}/`;

/* ══ 假图片 ══ */
const crc32 = buf => { let crc = 0xffffffff; for (const x of buf) { let c = (crc ^ x) & 0xff; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; crc = (crc >>> 8) ^ c; } return (crc ^ 0xffffffff) >>> 0; };
const chunk = (type, data) => { const len = Buffer.alloc(4), crc = Buffer.alloc(4), td = Buffer.concat([Buffer.from(type), data]); len.writeUInt32BE(data.length); crc.writeUInt32BE(crc32(td)); return Buffer.concat([len, td, crc]); };
function png(w, h, rgb) {
  const head = Buffer.alloc(13); head.writeUInt32BE(w, 0); head.writeUInt32BE(h, 4); head[8] = 8; head[9] = 2;
  const row = Buffer.alloc(1 + w * 3); for (let x = 0; x < w; x++) rgb.forEach((v, k) => { row[1 + x * 3 + k] = v; });
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', head), chunk('IDAT', zlib.deflateSync(Buffer.concat(Array(h).fill(row)))), chunk('IEND', Buffer.alloc(0))]);
}
const POSTER = png(200, 300, [60, 110, 190]), WIDE = png(320, 180, [150, 70, 60]), LOGO = png(240, 80, [240, 240, 240]);

/* ══ 假片库：movies 部电影、series 部剧 ══ */
const WORDS = ['Silent', 'River', 'Golden', 'Harbor', 'Winter', 'Crimson', 'Shadow', 'Echo', 'Paper', 'Broken', 'Hidden', 'Electric', 'Velvet', 'Iron', 'Distant', 'Lonely', 'Burning', 'Frozen', 'Secret', 'Midnight'];
const ZH = ['寂静', '河流', '金色', '港湾', '冬日', '深红', '暗影', '回声', '纸片', '破碎', '隐秘', '电光', '丝绒', '钢铁', '远方', '孤独', '燃烧', '冰封', '秘密', '午夜'];
const DAY = 86400000;
function movie(i) {
  const a = i % 20, b = Math.floor(i / 20) % 20, year = 1990 + (i * 7) % 36;
  const name = `${WORDS[a]}.${WORDS[b]}.${i}x.${year}.2160p.BluRay.REMUX.HEVC-GRP.mkv`;
  return { i, id: 1000 + i, year, name, path: '/Movies/' + name, title: ZH[a] + ZH[b] + i + '号', en: `${WORDS[a]} ${WORDS[b]} ${i}x` };
}
function makeLib(movies = 60, series = 6) {
  const ms = Array.from({ length: movies }, (_, i) => movie(i));
  const at = i => new Date(Date.now() - (i + 1) * DAY * 0.9).toISOString();
  return {
    ms, root: '/Movies',
    videos: ms.map((m, i) => ({ name: m.name, path: m.path, type: 'file', size: 4e10, modified: at(i), added: at(i) })),
    tv: Array.from({ length: series }, (_, i) => ({
      id: 'tv' + i, folder: `剧集${i}.Show.${i}.S01.2023.2160p`, path: `/ram2/剧集${i}.Show.${i}.S01.2023.2160p`, title: `剧集${i}号`, zh: `剧集${i}号`, en: `Show ${i}`,
      season: 1, seasonLabel: '第 1 季', year: 2016 + (i % 10), res: '4K', hdr: 'DV', langs: ['国语'], full: true, declared: 8, total: 8, tmdbId: 9000 + i, episodes: 8, added: at(i),
    })),
  };
}
const img = f => 'https://image.tmdb.org/t/p/w500/' + f;
const meta = (m, full) => ({
  id: m.id, title: m.title, en: m.en, original_title: m.en, original_language: 'en', year: String(m.year), release_date: m.year + '-05-05', type: 'movie', match: 100, genres: ['剧情'],
  poster: img(`p${m.i}.jpg`), backdrop: img(`b${m.i}.jpg`), overview: '这是第 ' + m.i + ' 部的简介。', rating: 5 + (m.i * 13 % 45) / 10, logo: null, cast: [], stills: [],
  ...(full ? { logo: img(`l${m.i}.png`), logoAspect: 3, logoChecked: true, runtime: 120, director: '导演' + m.i,
    cast: Array.from({ length: 5 }, (_, k) => ({ id: 50000 + m.i * 10 + k, name: '演员' + m.i + '之' + k, character: '角色' + k, profile_path: null })) } : {}),
});

/* ══ 假账户后端 ══ */
const PEOPLE = { a: { id: 'u_a', name: 'Alice', email: 'a@example.com' }, b: { id: 'u_b', name: 'Bob', email: 'b@example.com' } };
let serial = 0;
const session = u => { const n = ++serial; return { user: u, sessionId: 's' + n + '_' + u.id, accessToken: 'at' + n, refreshToken: 'rt' + n, expiresIn: 900 }; };

/* ══ 开一个浏览器身份 ══
   login：已经登录好的那个人（'a' / 'b'）；ageDays：登录标记是几天前的；consent：同意过隐私；ls：别的本机存档；
   opts：newContext 的参数；init：页面脚本之前先跑的；S.api['/路径']：换掉某个接口的假回包（回 undefined = 照旧） */
const browser = await chromium.launch({ args: ['--disable-gpu', '--disable-3d-apis'] });
const live = new Set();
async function start({ login = 'a', ageDays = 0, consent = true, ls = {}, opts = {}, init = null, lib = makeLib(), api = {}, enter = true } = {}) {
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 }, ...opts });
  live.add(ctx);
  const S = { lib, api, hits: [], calls: [], sessions: {}, dead: new Set(), errors: [], blocked: [], down: false, imgDown: false, batches: [], gen: 'g1' };
  const grant = u => { const s = session(u); S.sessions[s.sessionId] = s; return s; };
  S.me = login ? grant(PEOPLE[login]) : null;
  const seed = { ...ls, cuven_edge_v1: { host: 'stream.cuven.online', ts: Date.now() } };
  if (consent) seed.cuven_privacy_consent_v1 = { v: '2026-07-18', at: new Date().toISOString() };
  if (S.me) Object.assign(seed, {
    cuven_sec_v1: { refresh: { token: S.me.refreshToken, nonce: null, sessionId: S.me.sessionId, userId: S.me.user.id }, user: S.me.user, access: S.me.accessToken, accessUntil: Date.now() + 800000, method: 'password' },
    cuven_login: '1', cuven_login_ts: String(Date.now() - ageDays * DAY), cuven_username: S.me.user.name, cuven_email: S.me.user.email, cuven_user_id: S.me.user.id,
  }, ls);
  await ctx.addInitScript(d => {
    if (localStorage.getItem('__seeded')) return;
    localStorage.setItem('__seeded', '1');
    for (const k in d) localStorage.setItem(k, typeof d[k] === 'string' ? d[k] : JSON.stringify(d[k]));
  }, seed);
  if (init) await ctx.addInitScript(init);

  const CORS = { 'access-control-allow-origin': '*', 'access-control-allow-headers': '*', 'access-control-allow-methods': '*' };
  await ctx.route('**/*', async route => {
    const rq = route.request(), u = new URL(rq.url());
    if (u.port === String(PORT) || u.protocol === 'data:' || u.protocol === 'blob:') return route.continue();
    const J = (o, status = 200) => route.fulfill({ status, headers: { ...CORS, 'content-type': 'application/json' }, body: JSON.stringify(o) });
    if (rq.method() === 'OPTIONS') return route.fulfill({ status: 204, headers: CORS });
    if (S.down) return route.abort('internetdisconnected');
    let body = {}; try { body = JSON.parse(rq.postData() || '{}'); } catch { }
    if (api[u.pathname]) { const r = await api[u.pathname]({ u, body, route, J, S }); if (r !== undefined) return r === true ? undefined : J(r); }
    if (u.host === 'security.cuven.us') {
      const tok = (rq.headers().authorization || '').replace('Bearer ', '');
      const own = Object.values(S.sessions).find(s => s.accessToken === tok && !S.dead.has(s.sessionId));
      S.calls.push({ m: rq.method(), p: u.pathname, body, sid: own ? own.sessionId : '' });
      const out = () => J({ error: 'signed_out', message: '这台设备已经登出，请重新登录' }, 401);
      const who = Object.values(PEOPLE).find(x => x.email === body.email);
      switch (u.pathname) {
        case '/v1/auth/lookup': return J({ exists: !!who, name: who ? who.name : '', disabled: false });
        case '/v1/auth/login': return who && body.password === 'Passw0rd!' ? J(grant(who)) : J({ error: 'wrong_credentials' }, 401);
        case '/v1/auth/refresh': {
          const s = Object.values(S.sessions).find(x => x.refreshToken === body.refreshToken);
          if (!s || S.dead.has(s.sessionId)) return S.disabled ? J({ error: 'account_disabled', message: '这个账户已停用' }, 401) : out();
          const n = session(s.user); n.sessionId = s.sessionId; S.sessions[s.sessionId] = n; return J(n);
        }
        case '/v1/auth/logout': if (!own) return out(); S.dead.add(own.sessionId); return J({ ok: true });
        case '/v1/data/profile': return own ? J({ value: { avatar: { type: 'default', id: own.user.id === 'u_a' ? 2 : 5 } } }) : out();
        case '/v1/devices': return own ? J({ devices: Object.values(S.sessions).filter(s => s.user.id === own.user.id && !S.dead.has(s.sessionId)).map(s => ({
          id: s.sessionId, current: s.sessionId === own.sessionId, method: 'password', name: s.device || 'Mac · Safari', platform: 'web', app: 'Cuven Web', country: 'US', city: 'Cupertino', createdAt: Date.now() - DAY, lastSeenAt: s.seen || Date.now() })) }) : out();
      }
      if (u.pathname.startsWith('/v1/devices/')) { if (!own) return out(); S.dead.add(decodeURIComponent(u.pathname.split('/').pop())); return J({ ok: true }); }
      if (u.pathname.startsWith('/v1/avatars/')) return route.fulfill({ status: 200, headers: { ...CORS, 'content-type': 'image/png' }, body: POSTER });
      return J({ error: 'not_found' }, 404);
    }
    if (u.host === 'image.tmdb.org') {
      S.hits.push('img ' + u.pathname);
      if (S.imgDown) return route.abort('failed');
      const f = u.pathname.split('/').pop();
      return route.fulfill({ status: 200, headers: { ...CORS, 'content-type': 'image/png' }, body: f[0] === 'l' ? LOGO : f[0] === 'p' ? POSTER : WIDE });
    }
    if (u.host !== 'stream.cuven.online') { S.blocked.push(u.host + u.pathname); return route.abort('blockedbyclient'); }
    S.hits.push(rq.method() + ' ' + u.pathname + u.search);
    const byName = n => S.lib.ms.find(m => m.name === n);
    switch (u.pathname) {
      case '/api/gen': return J({ gen: S.gen, feat: 'f1', hero: 'h1', count: S.lib.videos.length, ts: Date.now() });
      case '/api/all': return J({ root: S.lib.root, videos: S.lib.videos, folders: [] });
      case '/api/tv': return J({ series: S.lib.tv });
      case '/api/tmdb-batch': {
        const q = body.queries || [], r = { __match: 2 };
        S.batches.push(q.map(x => x.name));
        for (const x of q) { const m = byName(x.name); r[x.name] = m ? (S.metaOf ? S.metaOf(m, x.logo) : meta(m, x.logo)) : null; if (r[x.name] === undefined) delete r[x.name]; }
        return J(r);
      }
      case '/api/tmdb': {
        if (u.searchParams.get('type') === 'tv') {
          const i = +u.searchParams.get('id') - 9000;
          return J({ id: 9000 + i, title: '剧集' + i + '号', year: '2023', release_date: '2023-03-03', poster: img(`ptv${i}.jpg`), backdrop: img(`btv${i}.jpg`), overview: '剧集简介', type: 'tv', logo: img(`ltv${i}.png`), logoAspect: 3, logoChecked: true, genres: ['剧情'], cast: [], stills: [] });
        }
        const qq = u.searchParams.get('query') || '', m = S.lib.ms.find(x => x.en === qq || x.title === qq);
        return J(m ? meta(m, u.searchParams.get('logo') === '1') : null);
      }
      case '/api/tmdb/season': return J({ episodes: Array.from({ length: 8 }, (_, k) => ({ ep: k + 1, name: '第 ' + (k + 1) + ' 集标题', overview: '这一集的简介', still: img(`s${k}.jpg`), runtime: 45 })) });
      case '/api/tv/episodes': {
        const s = S.lib.tv.find(x => x.path === u.searchParams.get('path'));
        return s ? J({ series: s, episodes: Array.from({ length: s.episodes }, (_, k) => ({ ep: k + 1, path: s.path + `/E${k + 1}.mkv`, name: `Show.S01E0${k + 1}.2160p.mkv`, epTitle: '' })) }) : J({ error: 'nf' }, 404);
      }
      case '/api/atv/hero': return J({ heroes: S.lib.videos.slice(0, 5).map(v => { const m = byName(v.name); return { path: v.path, name: v.name, title: m.title, year: String(m.year), poster: img(`ph${m.i}.jpg`), background: img(`bh${m.i}.jpg`), image: img(`bh${m.i}.jpg`), logo: img(`l${m.i}.png`) }; }) });
      case '/api/imdb/video': return J({ id: null, video: null, stills: [], yt: null });
      case '/api/stream-sign': return J({ token: 'none', hls: null, url: null });
    }
    return J({ error: 'nf' }, 404);
  });

  const pg = await ctx.newPage();
  pg.on('pageerror', e => S.errors.push(e.message));
  await pg.goto(ORIGIN);
  await pg.waitForFunction(() => typeof playVideo === 'function' && typeof Player === 'object', null, { timeout: 20000 });
  if (enter && login) await welcome(pg);
  const done = async () => { live.delete(ctx); await ctx.close(); };
  return { ctx, pg, S, done };
}
/* 欢迎页（已登录的人每次打开都有）：点「确认并继续」 */
async function welcome(pg) {
  if (await pg.$('#wc-cta')) { await pg.click('#wc-cta'); await pg.waitForSelector('#wc-root', { state: 'detached', timeout: 20000 }); }
}
const until = (pg, fn, arg, ms = 12000) => pg.waitForFunction(fn, arg, { timeout: ms }).then(() => true, () => false);
const on = (pg, sel) => pg.evaluate(s => { const e = document.querySelector(s); return !!e && (e.classList.contains('on') || e.classList.contains('is-open')); }, sel);
/* 登录页（没有 WebGL：一进来就是账户密码那一页） */
async function signIn(pg, email, password = 'Passw0rd!') {
  await pg.fill('#cvlUser', email);
  await until(pg, () => !document.getElementById('cvlPassWrap').hidden);
  await pg.fill('#cvlPass', password);
  await pg.click('#cvlSiBtn');
  await until(pg, () => !document.getElementById('tvAuthLayer').classList.contains('is-open'), null, 20000);
}

/* ══ 各段 ══ */
const parts = [];
const part = (name, fn) => parts.push({ name, fn });
const src = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');

part('隐私闸门：通知是可选的', async () => {
  const gate = pg => pg.evaluate(() => ({ on: document.getElementById('pgSheet').classList.contains('on'), agree: !document.getElementById('pgAgree').disabled,
    hint: document.getElementById('pgHint').textContent, row: !!document.getElementById('pgNotifyGroup').offsetHeight, label: document.getElementById('pgNotifyLabel').textContent }));
  const tick = async (pg, id) => { await pg.locator('#' + id).evaluate(e => e.closest('label').click()); };
  const saved = pg => pg.evaluate(() => JSON.parse(localStorage.getItem('cuven_privacy_consent_v1') || 'null'));

  /* 没有推送的浏览器（Chrome / Edge / Firefox / 安卓） */
  let { pg, S, done } = await start({ consent: false });
  await until(pg, () => document.getElementById('pgSheet').classList.contains('on'));
  await until(pg, () => Notify.state === 'unsupported');
  let g = await gate(pg);
  ok(g.on && !g.agree, '没同意过：弹出来，一项没勾时进不去', g);
  ok(!g.row, '这个浏览器没有推送：通知那一组不出现', g);
  for (const id of ['pgPrivacy', 'pgCross']) await tick(pg, id);
  ok(!(await gate(pg)).agree, '隐私三项差一项还是进不去');
  await tick(pg, 'pgAge');
  g = await gate(pg);
  ok(g.agree, '勾满隐私三项就能进', g);
  await pg.click('#pgAgree');
  ok(await until(pg, () => !document.getElementById('pgSheet').classList.contains('on')), '点「同意并进入」：收起来');
  const c = await saved(pg);
  ok(c && c.v === '2026-07-18' && c.scopes.privacy && c.scopes.age && c.scopes.notifications === false, '照实记：隐私三项同意，通知没开', c);
  await pg.reload(); await pg.waitForFunction(() => typeof Player === 'object'); await welcome(pg); await sleep(500);
  ok(!(await gate(pg)).on, '再打开不再问');
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();

  /* iPhone 的 Safari 标签页：要先加到主屏幕 */
  ({ pg, done } = await start({ consent: false, opts: devices['iPhone 13'] }));
  await until(pg, () => document.getElementById('pgSheet').classList.contains('on') && Notify.state === 'need-install' && document.getElementById('pgNotify').disabled);
  for (const id of ['pgPrivacy', 'pgCross', 'pgAge']) await tick(pg, id);
  g = await gate(pg);
  ok(g.agree && g.row && /可选/.test(g.label), 'iPhone 标签页：通知那一行写着可选，不勾也能进', g);
  await done();

  /* 有推送、但通知被拒绝了：勾了也退回来，照样能进 */
  ({ pg, done } = await start({ consent: false, init: () => {
    window.pushManager = { getSubscription: async () => null, subscribe: async () => { throw new Error('x'); } };
    window.Notification = class { static get permission() { return window.__perm || 'default'; } static async requestPermission() { window.__perm = 'denied'; return 'denied'; } };
  } }));
  await until(pg, () => document.getElementById('pgSheet').classList.contains('on') && Notify.state === 'off');
  for (const id of ['pgPrivacy', 'pgCross', 'pgAge', 'pgNotify']) await tick(pg, id);
  await until(pg, () => !document.getElementById('pgNotify').disabled && !document.getElementById('pgNotify').checked);
  g = await gate(pg);
  ok(g.agree && g.row, '通知权限被拒绝：开关退回去，「同意并进入」照样能点', g);
  await done();
});

const only = process.argv.slice(2);
const T0 = Date.now();
for (const p of parts) {
  if (only.length && !only.some(k => p.name.includes(k))) continue;
  console.log('\n' + p.name);
  try { await p.fn(); } catch (e) { fail++; console.log('  ✗ 这一段跑断了：', String(e && e.stack || e).slice(0, 700)); }
  for (const c of live) { live.delete(c); await c.close().catch(() => {}); }
}
await browser.close(); srv.close();
console.log(`\n${pass} 过，${fail} 不过（${((Date.now() - T0) / 1000).toFixed(0)} 秒）`);
process.exit(fail ? 1 : 0);
