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
  if (consent) seed.cuven_privacy_consent_v1 = { v: '2026-12-25', at: new Date().toISOString() };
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
      case '/api/all': return J({ root: S.lib.root, videos: S.lib.videos, folders: S.lib.folders || [] });
      case '/api/list': return J({ items: S.lib.videos.slice(0, 30) });
      case '/api/tv': return J({ series: S.lib.tv });
      case '/api/tmdb-batch': {
        const q = body.queries || [], r = { __match: 2 };
        S.batches.push(q.map(x => (body.image_language ? '图:' : '名:') + x.name + (x.logo ? ':logo' : '')));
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
  pg.on('pageerror', e => S.errors.push(e.message + String(e.stack || '').split('\n').slice(1, 3).join(' ←')));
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
  const said = await pg.evaluate(() => document.getElementById('pgSheet').textContent);
  ok(/年满 18 岁/.test(said) && /customer@cuven\.us/.test(said) && !/14 周岁|端到端|Cuven Inc|International Limited|个人信息保护法|TMDB/.test(said), '说明是现在的规定：18 岁、写信的地址；旧的那几样都不在了');
  await pg.click('#pgDisclose');
  const open = await until(pg, () => { const p = document.getElementById('pgPanel'), last = p.querySelector('h3:last-of-type'); return p.offsetHeight > 600 && p.offsetHeight >= p.scrollHeight - 2 && last.getBoundingClientRect().height > 0; });
  const links = await pg.evaluate(() => [...document.querySelectorAll('#pgPanel a')].map(a => a.href));
  ok(open && ['mailto:customer@cuven.us', 'https://www.cuven.us/trust#places', 'https://www.cuven.us/privacy'].every(x => links.includes(x)), '「阅读完整隐私说明」点得开，写信的地址、名单、官网那页都能点', links);
  for (const id of ['pgPrivacy', 'pgCross']) await tick(pg, id);
  ok(!(await gate(pg)).agree, '隐私三项差一项还是进不去');
  await tick(pg, 'pgAge');
  g = await gate(pg);
  ok(g.agree, '勾满隐私三项就能进', g);
  await pg.click('#pgAgree');
  ok(await until(pg, () => !document.getElementById('pgSheet').classList.contains('on')), '点「同意并进入」：收起来');
  const c = await saved(pg);
  ok(c && c.v === '2026-12-25' && c.scopes.privacy && c.scopes.age && c.scopes.notifications === false, '照实记：隐私三项同意，通知没开', c);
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
const MINE = ['continue_watching_v2', 'play_progress_v1', 'tv_progress_v1', 'search_history_v2', 'cuven_cs_remind_v1'];
/* 一个人用过之后留在本机的东西 */
const used = lib => ({
  continue_watching_v2: { [lib.ms[3].path]: { name: lib.ms[3].name, ts: Date.now() - 60000 }, [lib.ms[4].path]: { name: lib.ms[4].name, ts: Date.now() } },
  play_progress_v1: { [lib.ms[3].path]: { pos: 1800, dur: 7200, ts: Date.now() } },
  tv_progress_v1: { tv0: { ep: 3, name: 'x', ts: Date.now(), seen: [1, 2, 3] } },
  search_history_v2: ['我搜过的词'], cuven_cs_remind_v1: ['cs1'],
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
  ok(/要退出登录吗/.test(s.text) && /观看进度留在这台设备上/.test(s.text) && !/面容 ID/.test(s.text), '退出前先问，并说清进度还在', s.text);
  await pg.click('#sheetMenu .sheet-cancel');
  ok(!!(await store(pg, ['cuven_sec_v1'])).cuven_sec_v1 && !S.dead.has(S.me.sessionId), '点「取消」什么都没变');
  await account(pg); await pg.click('#acSignOut'); await pg.click('#acOut');
  ok(await until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open')), '退出登录：回到登录页');
  await sleep(300);
  ok(S.dead.has(S.me.sessionId), '后端作废了这一次登录');
  let k = await store(pg, ['cuven_sec_v1', 'cuven_sec_drop', 'cuven_login', 'cuven_username', 'cuven_email', 'cuven_avatar_cache_v1']);
  ok(Object.values(k).every(v => v === null), '本机的令牌、名字、邮箱、头像都清掉了', Object.keys(k).filter(x => k[x] !== null));
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await signIn(pg, 'a@example.com');
  k = await store(pg, MINE);
  ok(!(await on(pg, '#tvAuthLayer')) && !(await sheet()).on && Object.values(k).every(Boolean), '再登录能进来，观看进度都还在', Object.keys(k).filter(x => !k[x]));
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
  ok(!k.cuven_sec_v1 && k.cuven_sec_drop && !S.dead.has(S.me.sessionId), '没网也能退出：本机不再登录着，还欠后端的那一下记着', k);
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
  k = await store(pg, ['cuven_sec_v1', 'cuven_sec_parked', 'cuven_faceid_quick', 'cuven_webauthn_cred_a@example.com', 'cuven_faceid_asked_u_a']);
  ok(Object.values(k).every(v => v === null) && S.dead.has(S.me.sessionId), '选「退出登录」：后端作废，快速登录也一起关掉', k);
  await done();
});

const greet = pg => pg.evaluate(() => { const e = document.getElementById('wc-greetSub'); return e ? e.textContent : null; });
const loginUp = pg => until(pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));

part('换人登录：上一个人的收起来，换回来还在', async () => {
  const lib = makeLib();
  const BOX = ['cuven_mine_u_a', 'cuven_mine_u_b'];
  const cards = pg => pg.evaluate(() => document.querySelectorAll('#view-home .card[data-removable="1"]').length);
  /* 登录成另一个人：页面自己重新载入，停在欢迎页 */
  const swapTo = async (pg, email, name) => {
    await signIn(pg, email).catch(() => {});
    await until(pg, n => typeof Player === 'object' && CuvenID.user() && CuvenID.user().name === n && !document.getElementById('tvAuthLayer').classList.contains('is-open') && !!document.getElementById('wc-cta'), name, 20000);
  };
  const leave = async pg => { await account(pg); await pg.click('#acSignOut'); await pg.click('#acOut'); await loginUp(pg); };
  /* Alice 用过；她这条登录在别处被退出了；Bob 接着登录 */
  let { pg, S, done } = await start({ lib, ls: { ...used(lib), cuven_avatar_cache_v1: { username: 'Alice', avatar: { type: 'default', id: 2 }, ts: Date.now() } }, enter: false });
  await pg.evaluate(() => { const s = JSON.parse(localStorage.getItem('cuven_sec_v1')); s.accessUntil = 0; localStorage.setItem('cuven_sec_v1', JSON.stringify(s)); });
  ok((await store(pg, ['cuven_last_user_id'])).cuven_last_user_id === 'u_a', '旧版本升级上来、已经登录着的：第一次打开就记下这些存档是谁的');
  S.dead.add(S.me.sessionId);
  await pg.reload(); await loginUp(pg);
  const hers = await store(pg, MINE);
  ok(Object.values(hers).every(Boolean), '被登出的那一刻不动（多半还是同一个人回来）', hers);
  await swapTo(pg, 'b@example.com', 'Bob');
  ok(/Bob/.test(await greet(pg) || '') , '欢迎页写的是 Bob', await greet(pg));
  await welcome(pg);
  let k = await store(pg, [...MINE, 'cuven_username', 'cuven_email', 'cuven_last_user_id']);
  ok(MINE.every(x => k[x] === null), 'Alice 的继续观看、进度、搜索记录、提醒都不给 Bob', MINE.filter(x => k[x]));
  ok(k.cuven_username === 'Bob' && k.cuven_email === 'b@example.com' && k.cuven_last_user_id === 'u_b', '本机存的名字和邮箱是 Bob 的', k);
  await until(pg, () => document.querySelectorAll('#homeRails .section').length > 2);
  ok(await cards(pg) === 0 && await pg.evaluate(() => /Bob/.test(document.getElementById('headerAvatar').getAttribute('aria-label'))), '主页没有 Alice 的「继续观看」，头像标签是 Bob', await cards(pg));
  await account(pg);
  ok(/Bob/.test(await pg.innerText('#sheetBody')) && !/Alice/.test(await pg.innerText('#sheetBody')), '账户面板也是 Bob');
  /* 载入那一刻的快照还是别人的，也不拿来用：上线提醒登记的是现在登录的这个人的邮箱 */
  let sent = null;
  S.api['/api/coming-soon/remind'] = ({ body }) => { sent = body; return { ok: true }; };
  await pg.evaluate(() => { Object.assign(profile, { name: 'Alice', email: 'a@example.com' }); csRemindToggle({ id: 'cs9', title: '某部' }); });
  await sleep(300);
  ok(sent && sent.email === 'b@example.com', '上线提醒登记的是现在登录的人的邮箱', sent);
  await pg.click('#sheetMenu .sheet-cancel');

  /* Bob 看了一部，退出再登录：他的不动。清缓存也不许动 Alice 收着的 */
  await pg.evaluate(m => { continueWatching.mark(m.path, m.name); playProgress.set(m.path, 600, 7200); }, { path: lib.ms[7].path, name: lib.ms[7].name });
  const his = await store(pg, MINE);
  await pg.evaluate(() => { sweepLocalCaches(); localStorage.setItem('__seeded', '1'); });
  await leave(pg); await signIn(pg, 'b@example.com'); await sleep(200);
  k = await store(pg, [...MINE, ...BOX]);
  ok(k.continue_watching_v2 === his.continue_watching_v2 && k.play_progress_v1 === his.play_progress_v1 && k.cuven_mine_u_a && !k.cuven_mine_u_b, 'Bob 退出再登录：他自己的不动；清过缓存，Alice 的还收着', k);
  /* 换回 Alice */
  await leave(pg); await swapTo(pg, 'a@example.com', 'Alice');
  ok(/Alice/.test(await greet(pg) || ''), '换回来：欢迎页写的是 Alice');
  await welcome(pg); await until(pg, () => document.querySelectorAll('#homeRails .section').length > 2);
  k = await store(pg, [...MINE, ...BOX]);
  ok(MINE.every(x => k[x] === hers[x]) && !k.cuven_mine_u_a && k.cuven_mine_u_b, 'Alice 的一样不少都回来了，Bob 的收着', MINE.filter(x => k[x] !== hers[x]));
  ok(await cards(pg) === 2, '主页的「继续观看」又是她的两部', await cards(pg));
  /* 存储满了，收不进去：宁可先不换，也不弄丢 */
  await pg.evaluate(() => sessionStorage.setItem('full', '1'));
  await pg.context().addInitScript(() => { const set = Storage.prototype.setItem; Storage.prototype.setItem = function (k, v) { if (sessionStorage.getItem('full') && /^cuven_mine_/.test(k)) throw new Error('QuotaExceededError'); return set.call(this, k, v); }; });
  await leave(pg); await swapTo(pg, 'b@example.com', 'Bob');
  k = await store(pg, [...MINE, ...BOX]);
  ok(MINE.every(x => k[x] === hers[x]) && k.cuven_mine_u_b, '存储满了收不进去：Alice 的一样没丢', MINE.filter(x => k[x] !== hers[x]));
  await pg.evaluate(() => sessionStorage.removeItem('full')); await pg.reload(); await pg.waitForFunction(() => typeof Player === 'object');
  k = await store(pg, [...MINE, ...BOX]);
  ok(k.cuven_mine_u_a && !k.cuven_mine_u_b && k.play_progress_v1 === his.play_progress_v1, '下次打开再换过来', k);
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();

  /* 同一个人重新登录：都留着 */
  ({ pg, S, done } = await start({ lib, ls: used(lib) }));
  await pg.evaluate(() => { const s = JSON.parse(localStorage.getItem('cuven_sec_v1')); s.accessUntil = 0; localStorage.setItem('cuven_sec_v1', JSON.stringify(s)); });
  S.dead.add(S.me.sessionId);
  await pg.evaluate(() => CuvenID.authed('GET', '/v1/devices')); await loginUp(pg);
  await signIn(pg, 'a@example.com');
  k = await store(pg, [...MINE, 'cuven_mine_u_a']);
  ok(MINE.every(x => k[x]) && !k.cuven_mine_u_a, '同一个人重新登录：进度都还在', MINE.filter(x => !k[x]));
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
  for (const [touch, want, w] of [[5, 'iPad · Safari', 820], [0, 'Mac · Safari', 1280], [5, 'iPhone · Safari', 390]]) {
    const x = await start({ login: null, opts: { userAgent: UA, viewport: { width: w, height: 844 }, screen: { width: w, height: 844 } }, init: `Object.defineProperty(navigator, 'maxTouchPoints', { get: () => ${touch} })`, api: { '/v1/pair/open': ({ body }) => { names.push(body.device); return { ok: true, id: 'p' + names.length, secret: 'x', poll: 'y', ttl: 120 }; },
      '/v1/pair/wait': async () => { await sleep(1500); return { status: 'open' }; }, '/v1/pair/cancel': () => ({ ok: true }) } });
    await x.pg.evaluate(() => new Promise((ok, bad) => { const s = document.createElement('script'); s.src = '/pair.js'; s.onload = ok; s.onerror = bad; document.head.appendChild(s); }));
    const open = dev => x.pg.evaluate(async d => { const c = CuvenPair.login({ api: 'https://security.cuven.us/v1', device: d ? CuvenID.device() : undefined }); await new Promise(r => setTimeout(r, 400)); c.stop(); }, dev);
    await open(true); await open(false);
    ok(names.length === 2 && names[0].name === want && names[0].platform === 'web' && names[1] === want, (!touch ? 'Mac 还是 Mac' : w > 500 ? 'iPad 报的是 iPad' : 'iPhone 开着桌面版网站：报的是 iPhone') + '；扫码页自己换一团时也带着平台', names);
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
  await done();

  /* 页面自己登录成功时发的那一条照样收得到 */
  const x = await start({ login: null });
  await until(x.pg, () => document.getElementById('tvAuthLayer').classList.contains('is-open'));
  await signIn(x.pg, 'b@example.com');
  ok(await until(x.pg, () => isTVLoggedIn() && /Bob/.test(document.getElementById('headerAvatar').getAttribute('aria-label')) && document.querySelectorAll('#homeRails .section').length > 2), '真的登录：进得来，主页出来了');
  await x.done();
});

/* 哪几层开着、历史停在哪一格 */
const layers = pg => pg.evaluate(() => {
  const on = id => document.getElementById(id).classList.contains('on');
  return { sheet: on('sheetMenu'), detail: on('detailView'), search: on('searchView'), sub: PageBack.on, tab: state.currentTab, view: (history.state && history.state.view) || '' };
});
const back = async pg => { await pg.evaluate(() => history.back()); await sleep(450); };
/* 搜一个词，点开第一部 */
async function searchOpen(pg, word) {
  await pg.evaluate(() => openSearch());
  await pg.fill('#searchInput', word);
  await until(pg, () => document.querySelectorAll('#searchBody .card').length > 1);
  await sleep(300);
  const n = await pg.evaluate(() => document.querySelectorAll('#searchBody .card').length);
  await pg.click('#searchBody .card');
  await until(pg, () => document.getElementById('detailView').classList.contains('on') && !!document.querySelector('#detailContent .play-btn, #detailContent button'));
  await sleep(500);
  return n;
}
const year = async (pg, y) => { await pg.evaluate(y => openYearLibrary(y), y); await until(pg, () => PageBack.on && !state.navBusy); await sleep(150); };

part('后退：一下只退一层', async () => {
  const lib = makeLib(120);
  const { pg, S, done } = await start({ lib, opts: devices['iPhone 13'] });
  await until(pg, () => document.querySelectorAll('#homeRails .section').length > 4);
  const n = await searchOpen(pg, 'Silent');
  await back(pg);
  let l = await layers(pg);
  const s = await pg.evaluate(() => ({ q: document.getElementById('searchInput').value, n: document.querySelectorAll('#searchBody .card').length }));
  ok(!l.detail && l.search && s.q === 'Silent' && s.n === n, '搜索里点开一部，后退：回到搜索，词和结果都在', { l, s, n });
  await back(pg);
  l = await layers(pg);
  ok(!l.search && l.tab === 'home' && !l.sub, '再后退：搜索收起，回到主页', l);
  await back(pg);
  ok((await layers(pg)).tab === 'home' && await pg.evaluate(() => typeof Player === 'object'), '主页上再后退：还在这个网站里');

  await year(pg, 2011);
  await pg.evaluate(() => openSearch()); await pg.fill('#searchInput', 'Silent'); await sleep(400);
  await pg.click('#nsCancel'); await sleep(500);
  l = await layers(pg);
  ok(!l.search && l.sub && l.tab === 'library', '年份页上搜索再点「取消」：年份页还在', l);
  await pg.evaluate(() => openSearch()); await sleep(300); await pg.focus('#searchInput'); await pg.keyboard.press('Escape'); await sleep(500);
  l = await layers(pg);
  ok(!l.search && l.sub, '年份页上搜索时按 Esc：只收搜索', l);
  await searchOpen(pg, 'Silent'); await pg.keyboard.press('Escape'); await sleep(500);
  l = await layers(pg);
  ok(!l.detail && l.search && l.sub, '搜索上面开着详情按 Esc：只关详情', l);
  await pg.keyboard.press('Escape'); await sleep(500);
  l = await layers(pg);
  ok(!l.search && l.sub, '再按一下：只收搜索，年份页还在', l);
  await back(pg); await until(pg, () => !state.navBusy);
  l = await layers(pg);
  ok(!l.sub && l.tab === 'home', '年份页上后退：回主页', l);

  /* 弹层盖着详情 */
  const f = lib.ms[5];
  const film = async () => { await pg.evaluate(m => openDetail(m.path, m.name), { path: f.path, name: f.name }); await until(pg, () => !!document.getElementById('detailNavMore') && !!document.querySelector('#detailContent button')); await sleep(300); };
  await film(); await pg.click('#detailNavMore'); await sleep(300);
  await back(pg);
  l = await layers(pg);
  ok(!l.sheet && l.detail && l.view === 'detail', '详情上开着菜单，后退：只收菜单', l);
  await back(pg);
  l = await layers(pg);
  ok(!l.detail && l.tab === 'home', '再后退：详情关了', l);
  await film(); await pg.click('#detailNavMore'); await sleep(300); await pg.keyboard.press('Escape'); await sleep(300);
  l = await layers(pg);
  ok(!l.sheet && l.detail, '按 Esc 也只收菜单', l);
  await pg.click('#detailNavBack'); await sleep(500);
  /* 主页上开着账户面板 */
  await account(pg); await back(pg);
  l = await layers(pg);
  ok(!l.sheet && l.tab === 'home', '主页上开着账户面板，后退：收起面板', l);
  await film(); await back(pg);
  l = await layers(pg);
  ok(!l.detail && l.tab === 'home', '之后开详情再后退：一下就关', l);
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();
});

part('安卓：从屏幕边上滑返回', async () => {
  const lib = makeLib(40);
  /* 系统接管手势的顺序：先给页面 touchstart、几下 touchmove，再 touchcancel，然后后退 */
  const swipe = async (ctx, pg, x) => {
    const c = await ctx.newCDPSession(pg), at = (type, x) => c.send('Input.dispatchTouchEvent', { type, touchPoints: x == null ? [] : [{ x, y: 380 }] });
    const dir = x < 100 ? 1 : -1;
    await at('touchStart', x); for (const d of [6, 14, 24]) { await at('touchMove', x + d * dir); await sleep(12); }
    await at('touchCancel'); await back(pg); await c.detach();
  };
  const film = pg => pg.evaluate(m => { openDetail(m.path, m.name); }, { path: lib.ms[5].path, name: lib.ms[5].name }).then(() => sleep(600));
  let { ctx, pg, S, done } = await start({ lib, opts: devices['Pixel 7'] });
  const w = devices['Pixel 7'].viewport.width;
  for (const [x, side] of [[4, '左'], [w - 4, '右']]) {
    await film(pg); await swipe(ctx, pg, x);
    ok(!(await layers(pg)).detail, '安卓从' + side + '边滑返回：详情一次就关');
    await sleep(300);
  }
  await pg.evaluate(() => openSearch()); await sleep(400); await swipe(ctx, pg, 4);
  ok(!(await layers(pg)).search, '搜索也是');
  await pg.evaluate(m => playVideo(m.path, m.name), { path: lib.ms[5].path, name: lib.ms[5].name }); await until(pg, () => Player.isOpen()); await sleep(300);
  await swipe(ctx, pg, 4);
  ok(await pg.evaluate(() => !Player.isOpen()), '播放器也是');
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();
  ({ ctx, pg, S, done } = await start({ lib, opts: devices['iPhone 13'] }));
  await film(pg); await swipe(ctx, pg, 4);
  ok((await layers(pg)).detail, 'iPhone 的 Safari 标签页：边上误滑照旧不算后退');
  await done();
});

/* 屏中间是主页的哪一段、它离屏顶多远 */
const midSec = pg => pg.evaluate(() => {
  const s = [...document.querySelectorAll('#homeRails > .section')].find(x => { const r = x.getBoundingClientRect(); return r.top < innerHeight / 2 && r.bottom > innerHeight / 2; });
  return s ? { key: s.querySelector('.year-pill[data-year]') ? s.querySelector('.year-pill[data-year]').dataset.year : s.textContent.slice(0, 8), top: Math.round(s.getBoundingClientRect().top) } : { key: '大图', top: Math.round(-scrollY) };
});
/* 像人一样一路翻下去（段落都真画过一遍），停在某一年 */
async function goYear(pg, y) {
  for (let i = 0; i < 24; i++) {
    if (await pg.evaluate(y => { const p = document.querySelector('.year-pill[data-year="' + y + '"]'); return !!p && p.getBoundingClientRect().top < innerHeight * 1.2; }, y)) break;
    await pg.evaluate(() => scrollBy({ top: innerHeight * 0.8, behavior: 'instant' })); await sleep(60);
  }
  await pg.evaluate(y => document.querySelector('.year-pill[data-year="' + y + '"]').scrollIntoView({ block: 'center', behavior: 'instant' }), y);
  await sleep(500);
  return midSec(pg);
}
const tab = async (pg, id) => { await pg.evaluate(id => document.getElementById(id).click(), id); await until(pg, () => !state.navBusy); await sleep(350); };
const near = (a, b) => a.key === b.key && Math.abs(a.top - b.top) <= 12;
/* 片库换了一版（加一部新片、删几部），页面回到前台来问 */
async function update(pg, S, change) {
  change(); S.gen = 'g' + Math.random();
  const n = S.hits.filter(h => /\/api\/gen/.test(h)).length;
  await pg.evaluate(() => LibSync.probe(true));
  for (let i = 0; i < 40 && S.hits.filter(h => /\/api\/gen/.test(h)).length === n; i++) await sleep(100);
  await sleep(700);
}
const added = (lib, y) => { const i = lib.ms.length + 1000, m = { ...movie(i), year: y, i: 5 }; m.name = 'New.Film.' + i + 'x.' + y + '.2160p.BluRay.REMUX.HEVC-GRP.mkv'; m.path = '/Movies/' + m.name; lib.ms.push(m); lib.videos = [{ name: m.name, path: m.path, type: 'file', size: 4e10, modified: new Date().toISOString(), added: new Date().toISOString() }, ...lib.videos]; return m; };
const away = async pg => { await pg.evaluate(() => { state.bgEnterAt = Date.now() - 6 * 60000; document.dispatchEvent(new Event('visibilitychange')); }); await sleep(700); };

part('位置：主页去了别处再回来，还在原来那一年', async () => {
  for (const [who, opts] of [['手机', devices['iPhone 13']], ['电脑', {}]]) {
    const lib = makeLib(300, 8);
    lib.folders = [{ name: '某个文件夹', path: '/Movies/某个文件夹', type: 'folder' }];
    const { pg, S, done } = await start({ lib, opts });
    await until(pg, () => document.querySelectorAll('.year-pill[data-year]').length > 20);
    await sleep(600);
    const at = await goYear(pg, 2015);
    await tab(pg, 'navLib'); await tab(pg, 'navHome');
    let now = await midSec(pg);
    ok(at.key === '2015' && near(at, now), who + '：去资料库再回来', { at, now });
    await goYear(pg, 2015);
    const at2 = await midSec(pg);
    await pg.evaluate(() => document.querySelector('.year-pill[data-year="2015"]').click()); await until(pg, () => PageBack.on && !state.navBusy); await sleep(300);
    await pg.evaluate(() => scrollTo(0, 300)); await sleep(100);
    await pg.click('#pageBack'); await until(pg, () => state.currentTab === 'home' && !state.navBusy); await sleep(400);
    now = await midSec(pg);
    ok(near(at2, now), who + '：从年份页点返回', { at2, now });
    /* 早先在上面开过详情，翻下来以后片库更新、或者锁屏 6 分钟 */
    await pg.evaluate(() => scrollTo(0, 700)); await sleep(200);
    await pg.evaluate(m => openDetail(m.path, m.name), { path: lib.ms[5].path, name: lib.ms[5].name }); await sleep(600);
    await pg.click('#detailNavBack'); await sleep(600);
    const at3 = await goYear(pg, 2009);
    await update(pg, S, () => added(lib, 2018)); await sleep(500);
    now = await midSec(pg);
    ok(near(at3, now) && await pg.evaluate(() => state.allVideos.length === 301), who + '：片库更新了一版', { at3, now });
    await away(pg);
    now = await midSec(pg);
    ok(near(at3, now), who + '：锁屏 6 分钟回来', { at3, now });
    /* 文件夹页 */
    await pg.evaluate(() => { const c = document.querySelector('[data-folder-path]'); c.scrollIntoView({ block: 'center' }); }); await sleep(400);
    const at4 = await midSec(pg);
    await pg.evaluate(() => document.querySelector('[data-folder-path]').click()); await until(pg, () => PageBack.on && document.querySelectorAll('#view-home .card').length > 10); await sleep(300);
    await pg.evaluate(() => scrollTo(0, 400)); await away(pg);
    ok(await pg.evaluate(() => PageBack.on && !document.getElementById('homeRails') && Math.abs(scrollY - 400) < 3), who + '：文件夹页放了 6 分钟，还是文件夹页');
    await update(pg, S, () => added(lib, 2017));
    ok(await pg.evaluate(() => PageBack.on && !document.getElementById('homeRails')), who + '：文件夹页开着时片库更新，先不动');
    await pg.click('#pageBack');
    const swapped = await until(pg, () => state.allVideos.length === 302); await sleep(500);
    now = await midSec(pg);
    ok(near(at4, now) && swapped, who + '：退出文件夹页回到原处，新的一版这时换上', { at4, now });
    ok(!S.errors.length, who + '：没有脚本错误', S.errors);
    await done();
  }
});

part('位置：资料库、年份页在片库更新时不跳', async () => {
  const lib = makeLib(200, 4);
  const { pg, S, done } = await start({ lib, opts: devices['iPhone 13'] });
  await until(pg, () => document.querySelectorAll('#homeRails .section').length > 4);
  await tab(pg, 'navLib');
  /* 眼前是哪一部、离屏顶多远 */
  const film = () => pg.evaluate(() => { const c = [...document.querySelectorAll('.sc-chapter')].find(x => { const r = x.getBoundingClientRect(); return r.top < innerHeight / 2 && r.bottom > innerHeight / 2; }); return c ? { path: c.dataset.path, top: Math.round(c.getBoundingClientRect().top), i: [...c.parentNode.querySelectorAll('.sc-chapter')].indexOf(c) } : null; });
  for (let i = 0; i < 16; i++) { await pg.evaluate(() => scrollBy({ top: innerHeight * 0.9, behavior: 'instant' })); await sleep(130); }
  await sleep(500);
  const at = await film();
  const seen = await pg.evaluate(() => [...document.querySelectorAll('.sc-chapter')].map(c => c.dataset.path));
  ok(at && at.i >= 4, '资料库翻到第几部', at);
  let fresh;
  await update(pg, S, () => { fresh = added(lib, 2025); });
  let now = await film();
  ok(now.path === at.path && Math.abs(now.top - at.top) <= 4 && await pg.evaluate(() => state.allVideos.length === 200), '停在资料库中间时片库更新：先不动', { at, now });
  /* 去一趟主页（这时换上新的一版，还删掉了已经翻过去的两部），再回来 */
  const gone = [seen[1], seen[2]];
  lib.videos = lib.videos.filter(v => !gone.includes(v.path)); S.gen = 'g-del';
  await tab(pg, 'navHome');
  ok(await until(pg, () => state.allVideos.length === 199), '离开资料库：新的一版换上了');
  await tab(pg, 'navLib'); await sleep(500);
  now = await film();
  const after = await pg.evaluate(() => [...document.querySelectorAll('.sc-chapter')].map(c => c.dataset.path));
  ok(now && now.path === at.path && Math.abs(now.top - at.top) <= 12, '再回资料库：还是那一部', { at, now });
  ok(!gone.some(p => after.includes(p)) && !after.includes(fresh.path) && after.length === seen.length - 2, '删掉的两部不在了，更新的那部还没排进来', { before: seen.length, after: after.length });
  const dup = await (async () => { for (let i = 0; i < 6; i++) { await pg.evaluate(() => scrollBy({ top: innerHeight * 1.5, behavior: 'instant' })); await sleep(220); } return pg.evaluate(() => { const a = [...document.querySelectorAll('.sc-chapter')].map(c => c.dataset.path); return { n: a.length, uniq: new Set(a).size }; }); })();
  ok(dup.n > after.length && dup.n === dup.uniq, '接着往下翻：一部不重', dup);
  await pg.evaluate(() => scrollTo(0, 0)); await sleep(300);
  await tab(pg, 'navHome'); await tab(pg, 'navLib'); await sleep(400);
  ok(await pg.evaluate(() => document.querySelector('.sc-chapter').dataset.path) === fresh.path, '回到顶上再进来：最新的那部排在第一');

  /* 从主页进年份页，不丢资料库翻到的地方；年份页开着时片库更新 */
  for (let i = 0; i < 6; i++) { await pg.evaluate(() => scrollBy({ top: innerHeight * 0.9, behavior: 'instant' })); await sleep(130); }
  await sleep(300);
  const at2 = await film();
  await tab(pg, 'navHome');
  await year(pg, 2011);
  await pg.evaluate(() => scrollTo(0, 260)); await sleep(150);
  const y1 = await pg.evaluate(() => ({ y: Math.round(scrollY), n: document.querySelectorAll('.yl-row, .yl-list > *').length }));
  await update(pg, S, () => added(lib, 2011));
  const y2 = await pg.evaluate(() => ({ y: Math.round(scrollY), n: document.querySelectorAll('.yl-row, .yl-list > *').length }));
  ok(y1.y > 100 && y1.y === y2.y && y1.n === y2.n, '年份页开着时片库更新：不滚回顶上', { y1, y2 });
  await pg.click('#pageBack'); await until(pg, () => state.currentTab === 'home' && !state.navBusy);
  ok(await until(pg, () => state.allVideos.length === 200), '退出年份页：新的一版换上了');
  await tab(pg, 'navLib'); await sleep(500);
  now = await film();
  ok(now && at2 && now.path === at2.path && Math.abs(now.top - at2.top) <= 12, '再去资料库：还在先前那一部，没被年份页的位置盖掉', { at2, now });
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();
});

/* 首页「最新加入」那一排里这一部的卡：片名、图 */
const newest = pg => pg.evaluate(() => { document.querySelector('.section-newest').scrollIntoView({ block: 'center' }); });
const drawn = (pg, m, ms) => until(pg, n => { const c = [...document.querySelectorAll('.section-newest .card')].find(x => x.dataset.name === n); return !!c && !!c.querySelector('img.main-img.loaded'); }, m.name, ms);
const cardOf = (pg, m) => pg.evaluate(n => {
  const c = [...document.querySelectorAll('.section-newest .card')].find(x => x.dataset.name === n);
  if (!c) return null;
  const i = c.querySelector('img.main-img');
  return { title: (c.querySelector('.card-title, .card-overlay-title') || {}).textContent, img: i ? i.src.split('/').pop() : '' };
}, m.name);
const find = (pg, word) => pg.evaluate(async w => {
  runSearch(w); await new Promise(r => setTimeout(r, 60));
  return [...document.querySelectorAll('#searchBody .card')].map(c => c.dataset.name);
}, word);

part('片名和海报：过几天核对一次，改对的当次就对', async () => {
  const lib = makeLib(120, 4), ago = n => Date.now() - n * DAY;
  const [near, late, gone] = lib.ms, deep = lib.ms.filter(m => m.year === 1990)[2];
  /* 本机存的是早先那一版：全库的中文名，外加几部的资料。都没有记写入时间（老格式） */
  const stale = () => {
    const cn = {}, tm = {};
    lib.ms.forEach(m => { cn[m.name] = { t: m.title, y: String(m.year), a: ago(1) }; });
    for (const m of [near, deep]) {                                             // 认错的：昨天还看过
      cn[m.name].t = '末世行者' + m.i;
      for (const k of ['', ':logo']) tm[m.name + k] = { ...meta(m, !!k), id: 1, title: '末世行者' + m.i, overview: '另一部的简介', poster: img('pwrong.jpg'), backdrop: img('bwrong.jpg'), _t: ago(1) };
    }
    for (const k of ['', ':logo']) {
      tm[late.name + k] = { ...meta(late, !!k), poster: null, _t: ago(1) };      // 四天前还没有海报的
      tm[gone.name + k] = { ...meta(gone, !!k), _t: ago(1) };                    // 早先认得、这回后端说没有的
    }
    tm['tv:#9000'] = { id: 9000, title: '错的剧名', year: '2023', poster: img('pwrong.jpg'), backdrop: img('bwrong.jpg'), logo: img('lwrong.png'), logoChecked: true, type: 'tv', genres: [], cast: [], stills: [], _t: ago(1) };
    return { cn_title_index_v2: cn, tmdb_cache_v8: tm, art_none_v1: { [late.name]: ago(4) } };
  };
  const warm = async pg => { await pg.evaluate(() => { openSearch(); }); await until(pg, () => cnWarm.left() === 0, null, 20000); };
  const metaOf = (m, logo) => (m === gone ? null : meta(m, logo));

  const online = async () => {
    const { pg, S, done } = await start({ lib, ls: stale() });
    S.metaOf = metaOf;
    await newest(pg); for (const m of [near, late, gone]) await drawn(pg, m);
    let c = await cardOf(pg, near);
    ok(c && c.title === near.title && c.img === 'b0.jpg', '认错的那部：这次打开卡上就是对的片名和海报', c);
    c = await cardOf(pg, late);
    ok(c && c.img === 'b1.jpg', '当时没海报、现在有了的：排出来了，有海报', c);
    c = await cardOf(pg, gone);
    ok(c && c.title === gone.title && c.img === 'b2.jpg', '早先认得、这回说没有的：不当真，卡还在', c);
    await pg.evaluate(m => openDetail(m.path, m.name), { path: near.path, name: near.name });
    await until(pg, () => !!document.querySelector('#detailPlay'));
    ok(await pg.evaluate(() => /这是第 0 部的简介/.test(document.getElementById('detailContent').textContent)), '详情也是对的那部');
    await pg.click('#detailNavBack'); await sleep(500);
    await warm(pg);
    ok((await find(pg, deep.title)).includes(deep.name), '没在屏上的那部：按对的片名搜得到');
    ok(!(await find(pg, '末世行者')).length, '按错的片名搜不到了', await find(pg, '末世行者'));
    ok((await find(pg, late.title)).includes(late.name) && (await find(pg, gone.title)).includes(gone.name), '另外两部也搜得到');
    ok(S.hits.some(h => /\/api\/tmdb\?.*id=9000/.test(h)), '剧集的资料也核对了');
    /* 「没有」的那部也要记下核对过了（等它存进本机，存盘有 0.8 秒的延后） */
    ok(await until(pg, n => { const c = JSON.parse(localStorage.tmdb_cache_v8 || '{}'); return [n, n + ':logo'].every(k => c[k] && Date.now() - c[k]._w < 120000) && !state.tmdbInFlight.size; }, gone.name, 15000), '说没有的那部也算核对过，不会每次都问');
    await sleep(1500);
    const first = new Set(S.batches.flat()); S.batches.length = 0; S.hits.length = 0;
    await pg.reload(); await pg.waitForFunction(() => typeof Player === 'object'); await welcome(pg);
    await newest(pg); for (const m of [near, late, gone]) await drawn(pg, m);
    await warm(pg); await sleep(1200);
    const again = [...S.batches.flat().filter(x => /^名:/.test(x) || first.has(x)), ...S.hits.filter(h => /\/api\/tmdb\?/.test(h))];
    ok(!again.length, '马上再打开一次：问过的一条都不重问', again);
    ok(!S.errors.length, '没有脚本错误', S.errors);
    await done();
  };
  const offline = async () => {
    /* 问不到（后端挂着）、问了不回：照旧用旧的，不是空白 */
    const x = await start({ lib, ls: stale(), api: { '/api/tmdb-batch': ({ route, S }) => (S.metaDown ? (route.abort('failed'), true) : undefined), '/api/tmdb': ({ route, S }) => (S.metaDown ? (route.abort('failed'), true) : undefined) }, enter: false });
    x.S.metaDown = true; x.S.metaOf = metaOf; await welcome(x.pg);
    await newest(x.pg); await drawn(x.pg, near, 8000);
    let c = await cardOf(x.pg, near);
    ok(c && c.title === '末世行者0' && c.img === 'bwrong.jpg', '后端没答上来：先用旧的', c);
    await warm(x.pg).catch(() => {}); await sleep(1200);
    x.S.metaDown = false;
    await x.pg.reload(); await x.pg.waitForFunction(() => typeof Player === 'object'); await welcome(x.pg);
    await warm(x.pg);
    ok((await find(x.pg, near.title)).includes(near.name) && (await find(x.pg, deep.title)).includes(deep.name), '下次打开照样去核对（没问到的不算核对过）');
    await x.done();
  };
  const slow = async () => {
    const x = await start({ lib, ls: stale(), api: { '/api/tmdb-batch': () => new Promise(() => {}) } });
    await newest(x.pg);
    const t0 = Date.now(), got = await drawn(x.pg, near, 9000);
    ok(got && Date.now() - t0 < 7000, '一直不回话：两三秒后先用旧的', Date.now() - t0);
    await x.done();
    /* 后端在，可一条都答不上来（TMDB 正出错） */
    let n = 0;
    const y = await start({ lib, api: { '/api/tmdb-batch': () => { n++; return { __match: 2 }; } } });
    await y.pg.evaluate(() => { openSearch(); });
    await sleep(9000);
    const n1 = n; await sleep(3500);
    ok(n1 > 2 && n === n1, '一条都答不上来：试三回就停，不会一秒一遍问下去', { n1, n });
    await y.done();
  };
  await online();
  await Promise.all([offline(), slow()]);
});

part('海报：断一下网，回来自己补上', async () => {
  const lib = makeLib(200, 0);
  /* 屏上电影卡几张、几张有图 */
  const row = pg => pg.evaluate(() => {
    const cs = [...document.querySelectorAll('#homeRails .year-section .card')].filter(c => { const r = c.getBoundingClientRect(); return r.top < innerHeight && r.bottom > 0 && r.left < innerWidth && r.right > 0; });
    return { n: cs.length, img: cs.filter(c => { const i = c.querySelector('img.main-img'); return i && i.complete && i.naturalWidth; }).length, bad: cs.filter(c => { const i = c.querySelector('img.main-img'); return i && i.complete && !i.naturalWidth; }).length, ph: cs.filter(c => c.querySelector('.fallback')).length };
  });
  const roll = async (pg, y) => { await pg.evaluate(y => document.querySelector('.year-pill[data-year="' + y + '"]').scrollIntoView({ block: 'center', behavior: 'instant' }), y); await sleep(1500); };
  const all = (pg, ms) => until(pg, () => {
    const cs = [...document.querySelectorAll('#homeRails .year-section .card')].filter(c => { const r = c.getBoundingClientRect(); return r.top < innerHeight && r.bottom > 0 && r.left < innerWidth && r.right > 0; });
    return cs.length > 2 && cs.every(c => { const i = c.querySelector('img.main-img'); return i && i.complete && i.naturalWidth; });
  }, null, ms);

  /* 真的断网：资料、图都要不到 */
  const { ctx, pg, S, done } = await start({ lib });
  await until(pg, () => document.querySelectorAll('.year-pill[data-year]').length > 20);
  S.down = true; await ctx.setOffline(true);
  await roll(pg, 2005);
  await until(pg, () => {                                                       // 等到真的问过、没问到
    const cs = [...document.querySelectorAll('#homeRails .year-section .card')].filter(c => { const r = c.getBoundingClientRect(); return r.top < innerHeight && r.bottom > 0 && r.left < innerWidth && r.right > 0; });
    return cs.length > 2 && cs.every(c => negHas(c.dataset.name));
  }, null, 20000);
  let r = await row(pg);
  ok(r.n > 2 && !r.img, '断网时滚到的那几排：没有图', r);
  S.down = false; await ctx.setOffline(false);
  ok(await all(pg, 15000), '网络一恢复就补上了', await row(pg));

  /* 只是图片服务器一时连不上：没有「网络已恢复」那一下 */
  const pics = () => S.hits.filter(h => h.startsWith('img ')).length, p0 = pics();
  S.imgDown = true;
  await roll(pg, 1995);
  r = await row(pg);
  for (let i = 0; i < 60 && pics() - p0 < r.n; i++) await sleep(200);           // 等到图真的要过、没要到
  let held = null;                                                              // 断开之前就预先取好的那一两张照常有图，别的都得是占位
  for (let i = 0; i < 60 && !held; i++) { r = await row(pg); if (r.ph > 2 && !r.bad && r.ph + r.img === r.n) held = r; else await sleep(200); }
  ok(!!held, '图没下来：放回占位，不是一块空白', r);
  S.imgDown = false;
  ok(await all(pg, 18000), '过几秒自己再要一次，补上了', await row(pg));

  /* 一直要不到：三次为止 */
  const n = await pg.evaluate(async () => {
    const el = document.createElement('div'); el.dataset.fn = 'x'; document.body.appendChild(el);
    const real = window.setTimeout, waits = []; window.setTimeout = (f, ms) => { waits.push(ms); return 0; };
    for (let i = 0; i < 6; i++) posterLoader.again(el);
    window.setTimeout = real; el.remove();
    return waits;
  });
  ok(JSON.stringify(n) === '[5000,20000,100000]', '一直要不到的：隔 5、20、100 秒，三次为止', n);
  ok(!S.errors.length, '没有脚本错误', S.errors);
  await done();
});

part('演员：在资料库中搜索', async () => {
  const lib = makeLib(80, 6), [m1, m2, m3] = [lib.ms[5], lib.ms[40], lib.ms[71]];
  const asked = [];
  const { pg, S, done } = await start({ lib, api: { '/api/tmdb/person': ({ u }) => { asked.push(u.searchParams.get('id')); return { id: 1337, name: '某演员', credits: [
    ...[m2, m3].map(m => ({ id: m.id, media_type: 'movie', title: m.title, date: m.year + '-05-05' })),
    { id: 9002, media_type: 'tv', title: '剧集2号', date: '2018-01-01' }, { id: 77777, media_type: 'movie', title: '库里没有的', date: '1999-01-01' },
    { id: 88888, media_type: 'movie', title: lib.ms[9].title, date: (lib.ms[9].year - 20) + '-01-01' }] }; } } });
  S.metaOf = (m, logo) => { const d = meta(m, logo); if (logo) d.cast.unshift({ id: 1337, name: '某演员', character: '主角', profile_path: null }); return d; };
  const look = () => pg.evaluate(() => ({ head: (document.querySelector('#searchBody .search-result-count') || {}).textContent || '', films: [...document.querySelectorAll('#searchBody .card[data-name]')].map(c => c.dataset.name), tv: [...document.querySelectorAll('#searchBody [data-tv-path]')].map(c => c.dataset.tvPath), empty: !!document.querySelector('#searchBody .empty') }));
  const right = x => x.films.length === 3 && [m1, m2, m3].every(m => x.films.includes(m.name)) && x.tv.length === 1 && x.tv[0] === lib.tv[2].path;
  await pg.evaluate(m => openDetail(m.path, m.name), { path: m1.path, name: m1.name });
  await until(pg, () => !!document.querySelector('#castStrip .cast-card-small')); await sleep(400);
  await pg.click('#castStrip .cast-card-small'); await sleep(500);
  await pg.click('#sheetBody .sheet-btn');
  const listed = () => until(pg, () => /某演员/.test((document.querySelector('#searchBody .search-result-count') || {}).textContent || '') && document.querySelectorAll('#searchBody .card[data-name]').length > 1);
  await listed();
  let x = await look();
  ok(right(x) && asked.join() === '1337', '列出库里有他的那几部，连刚才那部', x);
  /* 后台补到中文名会把搜索重跑一遍：不能又盖成「未找到」 */
  await pg.evaluate(() => { runSearch(document.getElementById('searchInput').value); });
  x = await look();
  ok(right(x), '重搜一遍还是这几部', x);
  await back(pg);
  let l = await layers(pg);
  ok(!l.search && !l.detail && l.tab === 'home', '后退：搜索收起，回主页', l);

  /* 从搜索结果里点进来的，再去搜演员 */
  await searchOpen(pg, m1.title);
  await until(pg, () => !!document.querySelector('#castStrip .cast-card-small'));
  await pg.click('#castStrip .cast-card-small'); await sleep(500); await pg.click('#sheetBody .sheet-btn');
  await listed();
  x = await look();
  ok(right(x), '从搜索结果点进来的也一样', x);
  await pg.fill('#searchInput', m2.title); await sleep(500);
  x = await look();
  ok(x.films.length === 1 && x.films[0] === m2.name, '改搜别的词：照常按片名搜', x);

  /* 另一个译名：让后端认一下，拿英文名对 */
  S.api['/api/tmdb'] = ({ u }) => (u.searchParams.get('query') === '别的译名' ? meta(m3) : u.searchParams.get('query') === '没有这个' ? null : undefined);
  await pg.fill('#searchInput', '别的译名');
  await until(pg, () => /别的译名/.test((document.querySelector('#searchBody .search-result-count') || {}).textContent || ''));
  x = await look();
  ok(x.films.includes(m3.name) && x.head.includes(m3.en), '另一个译名：按原名找到了', x);
  await pg.fill('#searchInput', '没有这个');
  await until(pg, () => /没有这个/.test((document.querySelector('#searchBody .empty') || {}).textContent || '')); await sleep(900);
  ok((await look()).empty && !/没有这个/.test((await store(pg, ['cn_query_map_v1'])).cn_query_map_v1 || ''), '没认出来的不存成永久的');
  ok(await pg.evaluate(() => document.querySelector('#navSearch .ns-ph').textContent) === '搜索电影、剧集', '搜索框里不写「提问」');
  ok(!S.errors.length, '没有脚本错误', S.errors);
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
