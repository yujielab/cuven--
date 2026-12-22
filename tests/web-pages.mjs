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

/* 点头像：账户面板 */
async function account(pg) {
  await pg.click('#headerAvatar');
  await until(pg, () => document.getElementById('sheetMenu').classList.contains('on') && !!document.getElementById('acSignOut'), null, 4000);
}
const store = (pg, keys) => pg.evaluate(ks => Object.fromEntries(ks.map(k => [k, localStorage.getItem(k)])), keys);
const MINE = ['continue_watching_v2', 'play_progress_v1', 'tv_progress_v1', 'search_history_v2', 'cn_query_map_v1', 'cuven_cs_remind_v1'];
/* 一个人用过之后留在本机的东西 */
const used = lib => ({
  continue_watching_v2: { [lib.ms[3].path]: { name: lib.ms[3].name, ts: Date.now() - 60000 }, [lib.ms[4].path]: { name: lib.ms[4].name, ts: Date.now() } },
  play_progress_v1: { [lib.ms[3].path]: { pos: 1800, dur: 7200, ts: Date.now() } },
  tv_progress_v1: { tv0: { ep: 3, name: 'x', ts: Date.now(), seen: [1, 2, 3] } },
  search_history_v2: ['我搜过的词'], cn_query_map_v1: { 我搜过的词: 'Something' }, cuven_cs_remind_v1: ['cs1'],
});

part('账户面板：名字、设备、退出登录', async () => {
  const lib = makeLib();
  const { pg, S, done } = await start({ lib, ls: used(lib) });
  /* 另外两台设备：一台 App（名字带「 · Cuven」尾巴）、一台很久没用 */
  S.sessions.sx = { ...session(PEOPLE.a), sessionId: 'sx', device: 'iPhone 17 Pro · Cuven', seen: Date.now() - 2 * DAY };
  S.sessions.sy = { ...session(PEOPLE.a), sessionId: 'sy', device: 'Windows · Edge', seen: Date.now() - 5 * DAY };
  served.length = 0;
  await account(pg);
  const sheet = () => pg.evaluate(() => ({ on: document.getElementById('sheetMenu').classList.contains('on'), text: document.getElementById('sheetMenu').innerText.replace(/\s+/g, ' ').trim(), frames: document.querySelectorAll('iframe').length, auth: document.getElementById('tvAuthLayer').classList.contains('is-open') }));
  let s = await sheet();
  ok(s.on && /Alice/.test(s.text) && /a@example\.com/.test(s.text), '点头像：账户面板上是自己的名字和电子邮件', s);
  ok(/登录的设备/.test(s.text) && /退出登录/.test(s.text) && /关闭/.test(s.text), '有登录的设备、退出登录、关闭', s.text);
  ok(!s.frames && !s.auth && !served.some(u => /ac\.html|email=|name=/.test(u)), '没有再套一层网站，名字和邮箱没进请求网址', served);
  await pg.click('#sheetMenu .sheet-cancel');
  ok(await until(pg, () => !document.getElementById('sheetMenu').classList.contains('on')), '点「关闭」收起来');
  await account(pg); await pg.keyboard.press('Escape');
  ok(!(await sheet()).on, '按 Esc 也能收起来');

  await account(pg); await pg.click('#acDevices');
  await until(pg, () => document.querySelectorAll('.ac-dev').length === 3);
  const rows = () => pg.evaluate(() => [...document.querySelectorAll('.ac-dev')].map(r => r.innerText.replace(/\s+/g, ' ').trim()));
  let r = await rows();
  ok(r.length === 3 && /这台设备/.test(r[0]) && /正在使用/.test(r[0]) && !/退出登录/.test(r[0]), '登录的设备：这台排最前，自己没有「退出登录」', r);
  ok(/^iPhone 17 Pro /.test(r[1]) && !/· Cuven/.test(r[1]) && /Cupertino，美国/.test(r[1]) && /2 天前/.test(r[1]), '别的设备：名字去掉尾巴，写着在哪、最近什么时候用过', r[1]);
  await pg.click('.ac-dev:nth-child(2) .ac-out');
  ok(!S.dead.has('sx') && /确认退出/.test((await rows())[1]), '第一下只是问，没有真退出', await rows());
  await pg.click('.ac-dev:nth-child(2) .ac-out');
  await until(pg, () => document.querySelectorAll('.ac-dev').length === 2);
  ok(S.dead.has('sx') && !S.dead.has(S.me.sessionId), '再点一下：那台在后端登出了，这台还在');
  await pg.click('#sheetMenu .sheet-cancel');

  await account(pg); await pg.click('#acSignOut');
  s = await sheet();
  ok(/要退出登录吗/.test(s.text) && /观看进度和搜索记录/.test(s.text) && !/面容 ID/.test(s.text), '退出前先问，并说清进度会一起清除', s.text);
  await pg.click('#sheetMenu .sheet-cancel');
  ok(!!(await store(pg, ['cuven_sec_v1'])).cuven_sec_v1 && !S.dead.has(S.me.sessionId), '点「取消」什么都没变');
  await account(pg); await pg.click('#acSignOut'); await pg.click('#acOut');
  ok(await until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open')), '退出登录：回到登录页');
  await sleep(300);
  ok(S.dead.has(S.me.sessionId), '后端作废了这一次登录');
  let k = await store(pg, [...MINE, 'cuven_sec_v1', 'cuven_sec_drop', 'cuven_login', 'cuven_username', 'cuven_email', 'cuven_avatar_cache_v1']);
  ok(Object.values(k).every(v => v === null), '本机这个人的东西都清掉了', Object.keys(k).filter(x => k[x] !== null));
  ok(await until(pg, () => document.querySelectorAll('#homeRails .section').length > 2 && ![...document.querySelectorAll('.section-header')].some(h => /继续观看/.test(h.textContent))), '底下主页的「继续观看」那排也没了');
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await signIn(pg, 'a@example.com');
  ok(!(await on(pg, '#tvAuthLayer')) && !(await sheet()).on, '再登录能进来');
  await done();
});

part('账户：没网时退出、面容 ID 快速登录', async () => {
  const lib = makeLib();
  /* 隐私同意页没开通知的，这里还能开；开不了的浏览器不出这一行（上一段看过：没有） */
  {
    const { pg, done } = await start({ init: () => {
      window.pushManager = { getSubscription: async () => null };
      window.Notification = class { static get permission() { return 'default'; } static async requestPermission() { window.__asked = 1; return 'denied'; } };
    } });
    await until(pg, () => Notify.state === 'off');
    await account(pg);
    ok(await pg.isVisible('#acNotify'), '通知没开的人：面板里有「开启新片上架通知」');
    await pg.click('#acNotify');
    ok(await until(pg, () => window.__asked && !document.getElementById('acNotify').disabled && /没有授予通知权限/.test(document.getElementById('toast').textContent)), '点了就问权限；没给，说一声、开关还在');
    await done();
  }
  /* 访问令牌过期 + 没网：退出照样成功，后端那边等连上网补 */
  let { pg, S, done } = await start({ lib, ls: used(lib) });
  await pg.evaluate(() => { const s = JSON.parse(localStorage.getItem('cuven_sec_v1')); s.accessUntil = 0; localStorage.setItem('cuven_sec_v1', JSON.stringify(s)); });
  S.down = true;
  await account(pg); await pg.click('#acSignOut'); await pg.click('#acOut');
  await until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));
  await sleep(200);
  let k = await store(pg, ['cuven_sec_v1', 'cuven_sec_drop', 'play_progress_v1']);
  ok(!k.cuven_sec_v1 && !k.play_progress_v1 && k.cuven_sec_drop && !S.dead.has(S.me.sessionId), '没网也能退出：本机清干净，还欠后端的那一下记着', k);
  S.down = false;
  await pg.reload();
  for (let i = 0; i < 30 && !S.dead.has(S.me.sessionId); i++) await sleep(100);
  ok(S.dead.has(S.me.sessionId), '下次打开：把这条登录在后端作废');
  await sleep(200);
  ok((await store(pg, ['cuven_sec_drop'])).cuven_sec_drop === null, '作废了就不再记着');
  await done();

  /* 开着面容 ID 快速登录：多一个「保留」 */
  const quick = { ...used(lib), cuven_faceid_quick: 'a@example.com', 'cuven_webauthn_cred_a@example.com': 'AAAA', cuven_faceid_asked_u_a: '1' };
  ({ pg, S, done } = await start({ lib, ls: quick }));
  await account(pg); await pg.click('#acSignOut'); await pg.click('#acPark');
  await until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));
  await sleep(300);
  k = await store(pg, ['cuven_sec_v1', 'cuven_sec_parked', 'play_progress_v1', 'cuven_faceid_quick']);
  ok(!k.cuven_sec_v1 && k.cuven_sec_parked && k.play_progress_v1 && k.cuven_faceid_quick && !S.dead.has(S.me.sessionId), '选「保留面容 ID 登录」：只在本机停着，后端不登出，进度留着', k);
  await done();
  ({ pg, S, done } = await start({ lib, ls: quick }));
  await account(pg); await pg.click('#acSignOut'); await pg.click('#acOut');
  await until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));
  await sleep(300);
  k = await store(pg, ['cuven_sec_v1', 'cuven_sec_parked', 'play_progress_v1', 'cuven_faceid_quick', 'cuven_webauthn_cred_a@example.com', 'cuven_faceid_asked_u_a']);
  ok(Object.values(k).every(v => v === null) && S.dead.has(S.me.sessionId), '选「退出登录」：后端作废，快速登录也一起关掉', k);
  await done();
});

const greet = pg => pg.evaluate(() => { const e = document.getElementById('wc-greetSub'); return e ? e.textContent : null; });
const loginUp = pg => until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));

part('换人登录：上一个人的东西不留给下一个人', async () => {
  const lib = makeLib();
  /* Alice 用过；她这条登录在别处被退出了；Bob 接着登录 */
  let { pg, S, done } = await start({ lib, ls: { ...used(lib), cuven_avatar_cache_v1: { username: 'Alice', avatar: { type: 'default', id: 2 }, ts: Date.now() } }, enter: false });
  await pg.evaluate(() => { const s = JSON.parse(localStorage.getItem('cuven_sec_v1')); s.accessUntil = 0; localStorage.setItem('cuven_sec_v1', JSON.stringify(s)); });
  S.dead.add(S.me.sessionId);
  await pg.reload(); await loginUp(pg);
  let k = await store(pg, MINE);
  ok(Object.values(k).every(Boolean), '被登出的那一刻先不清（多半还是同一个人回来）', k);
  await signIn(pg, 'b@example.com').catch(() => {});
  await until(pg, () => typeof Player === 'object' && CuvenID.user() && CuvenID.user().name === 'Bob' && !document.getElementById('tvAuthLayer').classList.contains('is-open'), null, 20000);
  ok(/Bob/.test(await greet(pg) || '') , '欢迎页写的是 Bob', await greet(pg));
  await welcome(pg);
  k = await store(pg, [...MINE, 'cuven_username', 'cuven_email', 'cuven_last_user_id']);
  ok(MINE.every(x => k[x] === null), 'Alice 的继续观看、进度、搜索记录、提醒都清掉了', MINE.filter(x => k[x]));
  ok(k.cuven_username === 'Bob' && k.cuven_email === 'b@example.com' && k.cuven_last_user_id === 'u_b', '本机存的名字和邮箱是 Bob 的', k);
  await until(pg, () => document.querySelectorAll('#homeRails .section').length > 2);
  ok(await pg.evaluate(() => ![...document.querySelectorAll('.section-header')].some(h => /继续观看/.test(h.textContent)) && /Bob/.test(document.getElementById('headerAvatar').getAttribute('aria-label'))), '主页没有 Alice 的「继续观看」，头像标签是 Bob');
  await account(pg);
  ok(/Bob/.test(await pg.innerText('#sheetBody')) && !/Alice/.test(await pg.innerText('#sheetBody')), '账户面板也是 Bob');
  /* 载入那一刻的快照还是别人的，也不拿来用：上线提醒登记的是现在登录的这个人的邮箱 */
  let sent = null;
  S.api['/api/coming-soon/remind'] = ({ body }) => { sent = body; return { ok: true }; };
  await pg.evaluate(() => { Object.assign(profile, { name: 'Alice', email: 'a@example.com' }); csRemindToggle({ id: 'cs9', title: '某部' }); });
  await sleep(300);
  ok(sent && sent.email === 'b@example.com', '上线提醒登记的是现在登录的人的邮箱', sent);
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();

  /* 同一个人重新登录：都留着 */
  ({ pg, S, done } = await start({ lib, ls: used(lib) }));
  await pg.evaluate(() => { const s = JSON.parse(localStorage.getItem('cuven_sec_v1')); s.accessUntil = 0; localStorage.setItem('cuven_sec_v1', JSON.stringify(s)); });
  S.dead.add(S.me.sessionId);
  await pg.evaluate(() => CuvenID.authed('GET', '/v1/devices')); await loginUp(pg);
  await signIn(pg, 'a@example.com');
  k = await store(pg, MINE);
  ok(Object.values(k).every(Boolean), '同一个人重新登录：进度都还在', Object.keys(k).filter(x => !k[x]));
  await done();

  /* 两个标签页：一边退出，另一边也回登录页；一边登录好，另一边不用再登 */
  let x = await start({ lib, ls: used(lib) });
  const p2 = await x.ctx.newPage();
  await p2.goto(ORIGIN); await p2.waitForFunction(() => typeof Player === 'object'); await welcome(p2);
  await account(x.pg); await x.pg.click('#acSignOut'); await x.pg.click('#acOut');
  ok(await loginUp(p2), '一个标签页退出登录：另一个也回到登录页');
  await signIn(x.pg, 'a@example.com');
  ok(await until(p2, () => isTVLoggedIn() && !document.getElementById('tvAuthLayer').classList.contains('is-open')), '那边登录好了：这边的登录页自己收起来');
  await x.done();
});

part('登录页：被登出的原因、30 天没打开、iPad 的名字', async () => {
  const lib = makeLib();
  const subs = pg => pg.evaluate(() => ({ si: document.getElementById('cvlSiSub').textContent, pair: document.getElementById('cvlPairSub').textContent, st: document.getElementById('cvlSiStatus').textContent, user: document.getElementById('cvlUser').value }));
  let { pg, S, done } = await start({ lib });
  S.dead.add(S.me.sessionId); S.disabled = true;
  await pg.evaluate(() => { const s = JSON.parse(localStorage.getItem('cuven_sec_v1')); s.accessUntil = 0; localStorage.setItem('cuven_sec_v1', JSON.stringify(s)); });
  await pg.evaluate(() => CuvenID.authed('GET', '/v1/devices')); await loginUp(pg);
  let t = await subs(pg);
  ok(/已停用/.test(t.si) && /已停用/.test(t.pair) && !/这个账户/.test(t.si), '一打开就写着原因，扫码和输邮箱两页都有', t);
  await pg.fill('#cvlUser', 'b@example.com');
  await until(pg, () => !document.getElementById('cvlPassWrap').hidden);
  t = await subs(pg);
  ok(!/停用/.test(t.si + t.pair + t.st) && /Bob/.test(t.st), '来登录的是另一个人：不把上一个人的原因算到他头上', t);
  await pg.reload(); await loginUp(pg); await sleep(200);
  ok(/已停用/.test((await subs(pg)).si), '还没登录就刷新：原因还在');
  await signIn(pg, 'a@example.com').catch(() => {});
  ok(await pg.evaluate(() => sessionStorage.getItem('cuven_signout_notice') === null), '登录成功就不再提');
  await done();

  /* 30 天没打开 */
  ({ pg, S, done } = await start({ lib, ageDays: 31, ls: used(lib), enter: false }));
  await loginUp(pg); await until(pg, () => !document.getElementById('cvlPassWrap').hidden);
  t = await subs(pg);
  ok(t.user === 'a@example.com' && /Alice/.test(t.st), '30 天没打开：电子邮件那一格填的是邮箱，不是名字', t);
  const old = S.me.sessionId;
  await signIn(pg, 'a@example.com');
  for (let i = 0; i < 30 && !S.dead.has(old); i++) await sleep(100);
  ok(S.dead.has(old), '重新登录后，旧的那条登录在后端作废（设备清单里不会多一台）');
  ok(!!(await store(pg, ['play_progress_v1'])).play_progress_v1, '还是同一个人：进度没动');
  await done();

  /* iPad 的 Safari：UA 写 Macintosh，有触摸屏 */
  const UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15';
  const names = [];
  for (const [touch, want] of [[5, 'iPad · Safari'], [0, 'Mac · Safari']]) {
    const x = await start({ login: null, opts: { userAgent: UA }, init: `Object.defineProperty(navigator, 'maxTouchPoints', { get: () => ${touch} })`, api: { '/v1/pair/open': ({ body }) => { names.push(body.device); return { ok: true, id: 'p' + names.length, secret: 'x', poll: 'y', ttl: 120 }; },
      '/v1/pair/wait': async () => { await sleep(1500); return { status: 'open' }; }, '/v1/pair/cancel': () => ({ ok: true }) } });
    await x.pg.evaluate(() => new Promise((ok, bad) => { const s = document.createElement('script'); s.src = '/pair.js'; s.onload = ok; s.onerror = bad; document.head.appendChild(s); }));
    const open = dev => x.pg.evaluate(async d => { const c = CuvenPair.login({ api: 'https://security.cuven.us/v1', device: d ? CuvenID.device() : undefined }); await new Promise(r => setTimeout(r, 400)); c.stop(); }, dev);
    await open(true); await open(false);
    ok(names.length === 2 && names[0].name === want && names[0].platform === 'web' && names[1] === want, (touch ? 'iPad 报的是 iPad' : 'Mac 还是 Mac') + '；扫码页自己换一团时也带着平台', names);
    names.length = 0;
    ok(await x.pg.evaluate(() => { const p = document.querySelector('.cvl-foot p').textContent; return !/同步/.test(p) && /网页版的观看进度只保存在这台设备上/.test(p); }), '登录页那句话说的是实情');
    await x.done();
  }
  ok(/device: ID\.device\(\),/.test(src.slice(src.indexOf('pairCtl = P.login({'), src.indexOf('onApproved: function'))), '页面把自己的设备交给了 pair.js');
});

part('消息：别的网站冒充不了登录、登出', async () => {
  const { ctx, pg, S, done } = await start();
  /* 另一个网站（换个主机名 = 不同源）里点一下，把网页版开成弹出窗口，再往里发消息 */
  EVIL['/evil'] = '<!doctype html><button onclick="w=window.open(\'' + ORIGIN + '\')">开</button>';
  const evil = await ctx.newPage();
  await evil.goto('http://localhost:' + PORT + '/evil');
  const [pop] = await Promise.all([ctx.waitForEvent('page'), evil.click('button')]);
  await pop.waitForFunction(() => typeof Player === 'object' && typeof isTVLoggedIn === 'function');
  await sleep(600);
  const look = () => pop.evaluate(() => ({ logged: isTVLoggedIn(), label: document.getElementById('headerAvatar').getAttribute('aria-label'), sec: !!localStorage.getItem('cuven_sec_v1'), name: localStorage.getItem('cuven_username') }));
  const before = await look();
  await evil.evaluate(() => { for (const d of [{ type: 'account:logout' }, { type: 'account:close' }, { type: 'facescan:complete', username: '骗子写的话' }]) w.postMessage(d, '*'); });
  await sleep(500);
  let now = await look();
  ok(before.logged && now.logged && now.sec && !S.dead.size && now.name === 'Alice', '外面发来「登出」：还登录着，后端没有登出', now);
  ok(/Alice/.test(now.label) && !/骗子/.test(now.label), '外面发来「登录成功」：名字没被改掉', now.label);
  await pop.evaluate(() => { for (const d of [{ type: 'account:logout' }, { type: 'facescan:complete', username: '骗子写的话' }]) window.postMessage(d, '*'); });
  await sleep(300);
  now = await look();
  ok(now.logged && /Alice/.test(now.label), '页面里也不再听这几种消息', now);
  await done();

  /* 没有真的登录：光有事件进不来 */
  const x = await start({ login: null });
  await until(x.pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));
  await x.pg.evaluate(() => window.dispatchEvent(new CustomEvent('facescan:complete', { detail: { result: 'verify-success', username: '骗子写的话' } })));
  await sleep(300);
  ok(await x.pg.evaluate(() => !isTVLoggedIn() && document.getElementById('tvAuthLayer').classList.contains('is-open')), '本机没有登录令牌：登录页还在');
  await signIn(x.pg, 'b@example.com');
  ok(await until(x.pg, () => isTVLoggedIn() && /Bob/.test(document.getElementById('headerAvatar').getAttribute('aria-label')) && document.querySelectorAll('#homeRails .section').length > 2), '真的登录：进得来，主页出来了');
  await x.done();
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
