// 网页版「播放和续播」回归：看到第几集、换了位置的片子、优选入口坏了、没网 / 服务器忙 / 片子挪走了、放不出声音 / 画面、画中画、键盘
//   node tests/web-play.mjs                      （需要 playwright；PLAYWRIGHT_PATH 可指定其 index.js）
//   ONLY=入口,画中画 node tests/web-play.mjs     只跑名字里带这几个字的段落
//   WEB_HTML=<旧的 index.html> node tests/web-play.mjs   拿旧页面跑一遍：对应的检查应当变红
// 前半截把页面里的函数原样剪出来配替身跑；后半截开真页面，接口全是本机的假数据（route 拦下，一个请求也不出这台机器）。
// 和 web.mjs 的分工：那边接真的 Worker、看播放本身；这边造各种坏情形。端口随机，两份可以同时跑。
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const html = fs.readFileSync(process.env.WEB_HTML || path.join(HERE, '..', 'web', 'index.html'), 'utf8');
const worker = fs.readFileSync(path.join(HERE, '..', 'Stream_v25.js'), 'utf8');
let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m); } };
const only = (process.env.ONLY || '').split(',').filter(Boolean);
/* 一段出了岔子（页面里没有那个函数、等不到要等的样子）只算这一段没过，后面的照跑 */
async function part(name, fn) {
  if (only.length && !only.some(x => name.includes(x))) return;
  console.log('\n■ ' + name);
  try { await fn(); } catch (e) { ok(false, '没跑完：' + String((e && e.message) || e).split('\n')[0].slice(0, 160)); }
}
const J = JSON.stringify;

/* ═════════════ 前半截：剪出来的函数 ═════════════ */
const cut = (a, end) => {
  const i = html.indexOf(a), e = html.indexOf(end, i);
  if (i < 0 || e < 0) throw new Error('页面里没有 ' + a.trim());
  return html.slice(i, e + end.length);
};
const iife = name => cut(`const ${name} = (() => {`, '\n})();\n');
const func = name => cut(`\nfunction ${name}(`, '\n}\n');

/* 一台「设备」：自己的 localStorage、片库、剧集表；moves = 接口回的对照表（null = 问不到） */
function device({ videos = [], series = [], moves = [], parts = ['continueWatching', 'playProgress', 'tvProgress', 'LibMoves'] } = {}) {
  const store = new Map();
  const localStorage = { getItem: k => (store.has(k) ? store.get(k) : null), setItem: (k, v) => { store.set(k, String(v)); }, removeItem: k => { store.delete(k); } };
  const net = { asked: 0 };
  const fetchJSON = async u => {
    if (!/\/api\/lib\/moves$/.test(u)) throw new Error('没想到会问 ' + u);
    net.asked++;
    if (!moves) throw new Error('连不上');
    return { at: 1, moves };
  };
  const w = new Function('localStorage', 'state', 'fetchJSON', 'API', 'let _tvCache = null;\n' + parts.map(iife).join('\n') + func('tvDone') + func('tvNextEp') +
    `\nreturn { ${parts.join(', ')}, tvDone, tvNextEp, tv(s) { _tvCache = s; } };`)(localStorage, { allVideos: videos.map(p => ({ path: p })) }, fetchJSON, 'https://x.test');
  if (series.length) w.tv(series);
  return Object.assign(w, { net,
    put: (k, v) => store.set(k, J(v)), get: k => JSON.parse(store.get(k) || '{}'),
    /* 和 loadLibrary 里一样：先问，片库到了再搬 */
    async load() { await w.LibMoves.follow(w.LibMoves.ask()); await new Promise(r => setTimeout(r)); } });
}
const E = [1, 2, 3].map(n => ({ ep: n, path: `/ram2/Show.S01/ep${n}.mkv`, name: `Show.S01E0${n}.mkv` }));
const STORES = ['continueWatching', 'playProgress', 'tvProgress'];

await part('看到第几集 · 剪出来的函数', async () => {
  const d = device({ parts: STORES }), at = (n, pos) => d.playProgress.set(E[n - 1].path, pos, 1000);
  const next = () => { const n = d.tvNextEp('s', E); return n.ep.ep + (n.resume ? '重看' : ''); };
  const done = () => [...d.tvDone('s', E)].map(p => +/ep(\d)/.exec(p)[1]).join();
  ok(next() === '1', '没看过：第 1 集');
  d.tvProgress.mark('s', 1, 'x'); at(1, 400);
  ok(next() === '1' && done() === '', `第 1 集看到一半退出来：还是第 1 集，也不算已看（${next()}，已看 [${done()}]）`);
  d.playProgress.remove(E[0].path); d.tvProgress.finish('s', 1);
  ok(next() === '2' && done() === '1', `看到片尾：轮到第 2 集，第 1 集已看（${next()}，已看 [${done()}]）`);
  /* 自动接下一集的顺序：先 mark(2)，再收尾第 1 集 */
  d.tvProgress.mark('s', 2, 'x'); d.tvProgress.finish('s', 1);
  ok(next() === '2' && done() === '1', `自动接上第 2 集、刚开头就关：下次还是第 2 集，不标已看（${next()}，已看 [${done()}]）`);
  at(2, 930);
  ok(next() === '3' && done() === '1,2', '停在 93%（片尾字幕）：算看完，轮到第 3 集');
  d.tvProgress.mark('s', 3, 'x'); d.tvProgress.finish('s', 3);
  ok(next() === '3重看' && done() === '1,2,3', '最后一集也看完了：重看最后一集');
  d.tvProgress.mark('s', 1, 'x'); at(1, 20);
  ok(next() === '1' && done() === '2,3', '回头重看第 1 集、看到一半：接着看它');
});

await part('看到第几集 · 以前留下的老记录', async () => {
  const d = device({ parts: STORES }), old = (ep, seen) => d.put('tv_progress_v1', { s: { ep, name: '', ts: 1, seen } });
  old(2, [1, 2]); d.put('play_progress_v1', { [E[1].path]: { pos: 400, dur: 1000, ts: 1 } });
  ok(d.tvNextEp('s', E).ep.ep === 2, '还有进度的：停在那一集');
  ok([...d.tvDone('s', E)].join() === E[0].path, '老记录里一开播就记下的「已看」：还有进度的不算');
  d.put('play_progress_v1', {});
  ok(d.tvNextEp('s', E).ep.ep === 3, '没有进度的：照以前的规矩，下一集');
  old(3, [1, 2, 3]);
  const n = d.tvNextEp('s', E);
  ok(n.ep.ep === 3 && n.resume, '老记录停在最后一集：重看');
});

await part('换了位置 · 电影', async () => {
  const A = '/ram/Old/Movie.mkv', B = '/ram/New/Movie.mkv', P = { pos: 90, dur: 180, ts: 5 }, C = { name: 'Movie.mkv', ts: 5 };
  const made = (o, prog, cw) => { const d = device(o); d.put('play_progress_v1', prog); d.put('continue_watching_v2', cw); return d; };
  let d = made({ videos: [B], moves: [[A, B]] }, { [A]: P }, { [A]: C });
  await d.load();
  ok(J(d.get('play_progress_v1')) === J({ [B]: P }) && J(Object.keys(d.get('continue_watching_v2'))) === J([B]), '续播位置和「继续观看」都跟到新位置');
  d = made({ videos: [B], moves: [[A, B]] }, { [A]: P, [B]: { pos: 150, dur: 180, ts: 9 } }, { [A]: C, [B]: { name: 'Movie.mkv', ts: 9 } });
  await d.load();
  ok(d.get('play_progress_v1')[B].pos === 150 && d.get('continue_watching_v2')[B].ts === 9 && !d.get('play_progress_v1')[A], '新位置上看得更晚：听新的，旧的不要了');
  d = made({ videos: [B], moves: [[A, B]] }, { [A]: P, [B]: { pos: 20, dur: 180, ts: 2 } }, { [A]: C, [B]: { name: 'Movie.mkv', ts: 2 } });
  await d.load();
  ok(d.get('play_progress_v1')[B].pos === 90 && d.get('continue_watching_v2')[B].ts === 5, '旧位置上看得更晚：用旧的那份盖上去');
  const same = async (o, m) => { d = made(o, { [A]: P }, { [A]: C }); await d.load(); ok(!!d.get('play_progress_v1')[A] && !!d.get('continue_watching_v2')[A], m); };
  await same({ videos: [A, B], moves: [[A, B]] }, '旧位置还在片库里：不动');
  await same({ videos: ['/ram/Other.mkv'], moves: [[A, B]] }, '新位置不在片库里：不动');
  await same({ videos: [B], moves: null }, '问不到对照表：记录原样留着');
  d = device({ videos: [B], moves: [[A, B]] }); await d.load();
  ok(d.net.asked === 0, '本机一条记录都没有：不问');
});

await part('换了位置 · 剧集', async () => {
  /* 编号照后端的算：fnv1a 从 Stream_v25.js 里剪 */
  const i = worker.indexOf('\nfunction fnv1a('), fnv1a = new Function(worker.slice(i, worker.indexOf('\n}\n', i) + 3) + 'return fnv1a;')();
  const S = (p, season = 1) => ({ id: 'tv-' + fnv1a(p.toLowerCase()), path: p, season });
  const ep = (dir, n, s = 1) => `${dir}/Show.S0${s}E0${n}.mkv`;
  const from = '/auto/ram2/Show 第一季', to = '/ram2/剧/Show.S01', a = S(from), b = S(to);
  const rec = (n, ts, seen, fin, s = 1) => ({ ep: n, name: `Show.S0${s}E0${n}.mkv`, ts, seen, fin });
  const moves = [1, 2, 3].map(n => [ep(from, n), ep(to, n)]);
  let d = device({ series: [b], moves });
  d.put('tv_progress_v1', { [a.id]: rec(2, 5, [1], 0) }); d.put('play_progress_v1', { [ep(from, 2)]: { pos: 400, dur: 1000, ts: 5 } });
  await d.load();
  let t = d.get('tv_progress_v1');
  ok(!t[a.id] && t[b.id] && t[b.id].ep === 2 && t[b.id].seen.join() === '1', `季目录换了：看到第几集跟过去（${J(t[b.id])}）`);
  ok(!!d.get('play_progress_v1')[ep(to, 2)] && d.tvNextEp(b.id, [1, 2, 3].map(n => ({ ep: n, path: ep(to, n) }))).ep.ep === 2, '那一集看到哪也跟过去：打开还是第 2 集');
  d = device({ series: [b], moves });
  d.put('tv_progress_v1', { [a.id]: rec(1, 5, [1], 1), [b.id]: rec(3, 9, [2], 0) });
  await d.load(); t = d.get('tv_progress_v1');
  ok(t[b.id].ep === 3 && t[b.id].ts === 9 && [...t[b.id].seen].sort().join() === '1,2' && !t[a.id], '新位置上看得更晚：听新的，看完的集合在一起');
  /* 一个文件夹装着两季（后端拆成 #S1、#S2），整理时分成两个文件夹 */
  const mix = '/ram2/Show 全集', s2 = '/ram2/Show.S02', o1 = S(mix + '#S1', 1), o2 = S(mix + '#S2', 2), n1 = S(to, 1), n2 = S(s2, 2);
  d = device({ series: [n1, n2], moves: [1, 2].flatMap(n => [[ep(mix, n), ep(to, n)], [ep(mix, n, 2), ep(s2, n, 2)]]) });
  d.put('tv_progress_v1', { [o1.id]: rec(1, 5, [], 0), [o2.id]: rec(2, 6, [1], 0, 2) });
  await d.load(); t = d.get('tv_progress_v1');
  ok(t[n1.id] && t[n1.id].ep === 1 && t[n2.id] && t[n2.id].ep === 2 && Object.keys(t).length === 2, '一个文件夹装着两季、分成两个：两季各跟各的');
  d = device({ series: [a], moves });
  d.put('tv_progress_v1', { [a.id]: rec(2, 5, [1], 0) });
  await d.load();
  ok(!!d.get('tv_progress_v1')[a.id], '旧目录还在：不动');
});

await part('清缓存 · 剪出来的函数', async () => {
  const store = new Map(['continue_watching_v2', 'play_progress_v1', 'tv_progress_v1', 'some_cache'].map(k => [k, '1']));
  const box = m => ({ key: i => [...m.keys()][i], get length() { return m.size; }, removeItem: k => m.delete(k) });
  new Function('localStorage', 'sessionStorage', cut('const CACHE_KEEP = new Set([', '\n]);\n') + func('sweepLocalCaches') + 'sweepLocalCaches();')(box(store), box(new Map()));
  ok([...store.keys()].join() === 'continue_watching_v2,play_progress_v1,tv_progress_v1', `留下的：${[...store.keys()].join('、')}`);
});

/* ═════════════ 后半截：真页面 ═════════════ */
let pw = null;
try { pw = await import(process.env.PLAYWRIGHT_PATH || 'playwright'); } catch { console.log('\n没有 playwright：后半截跳过'); }
if (pw && !fs.existsSync(path.join(HERE, 'samples', 'long.mp4'))) { console.log('\n没有样片（tests/make-samples.sh 生成）：后半截跳过'); pw = null; }
if (pw) {
  const { chromium } = pw.default || pw;
  const API = 'https://stream.cuven.online', EDGE = 'https://edge.test', DIR = '/ram2/Show.S01', M = '/Movies/movie.mp4';
  const eps = ['long.mp4', 'long_ep2.mp4', 'long.mp4', 'long_ep2.mp4'].map((f, i) => ({ ep: i + 1, path: `${DIR}/ep${i + 1}.mp4`, name: `Show.S01E0${i + 1}.1080p.mp4`, f }));
  const film = (p, f, name) => ({ path: p, name: name || p.split('/').pop(), size: 1e9, modified: '2026-12-01T00:00:00Z', added: '2026-12-01T00:00:00Z', f });
  /* 假接口：videos / eps 是片库里现在有什么（f = 用哪个样片顶），edge 是优选入口怎么坏，say(路径, 片子) 给出一个状态码就照它回，
     slow = 名字里带这几个字的片子晚 2.5 秒才回 */
  const base = () => ({ gen: '1', videos: [film(M, 'long.mp4', 'Some.Movie.2021.1080p.mp4')], eps, moves: [], edge: 'ok', say: null, slow: '', down: false, info: { ok: true }, log: [] });
  let F = base();
  const CORS = { 'access-control-allow-origin': '*', 'access-control-expose-headers': '*' };
  const json = (o, status = 200) => ({ status, headers: { ...CORS, 'content-type': 'application/json', 'cache-control': 'no-store' }, body: J(o) });
  function answer(u, h) {
    const p = u.pathname, q = u.searchParams.get('path') || '', bad = F.say && F.say(p, q);
    if (bad) return json({ error: bad === 404 ? 'moved' : 'busy' }, bad);
    if (p === '/api/gen') return json({ gen: F.gen, feat: '1', hero: '1' });
    if (p === '/api/all') return json({ root: '/Movies', videos: F.videos, folders: [] });
    const one = { id: 'show-1', path: DIR, folder: 'Show.S01', title: '测试剧', zh: '测试剧', en: 'Test Show', season: 1, seasonLabel: '第 1 季', year: '2025', episodes: F.eps.length, total: F.eps.length };
    if (p === '/api/tv') return json({ series: [one] });
    if (p === '/api/tv/episodes') return json({ series: one, episodes: F.eps });
    if (p === '/api/lib/moves') return json({ at: 1, moves: F.moves });
    if (p === '/api/stream-sign') return json({ exp: null, sig: null, hls: /\.mkv$/i.test(q) ? '/hls/0.0.' + Buffer.from(q).toString('base64url') + '/master.m3u8' : null });
    if (p === '/api/subs') return json({ subs: [] });
    if (/^\/hls\/.*\/info\.json$/.test(p)) return json(F.info);
    if (p.startsWith('/stream/')) {
      const hit = [...F.videos, ...F.eps].find(v => v.path === q);
      if (!hit) return json({ error: 'moved' }, 404);
      const all = fs.readFileSync(path.join(HERE, 'samples', hit.f)), m = /bytes=(\d+)-(\d*)/.exec(h.range || ''), a = m ? +m[1] : 0, b = m && m[2] ? Math.min(all.length - 1, +m[2]) : all.length - 1;
      return { status: m ? 206 : 200, headers: { ...CORS, 'content-type': /\.mkv$/.test(hit.f) ? 'video/x-matroska' : 'video/mp4', 'accept-ranges': 'bytes', ...(m ? { 'content-range': `bytes ${a}-${b}/${all.length}` } : {}) }, body: all.subarray(a, b + 1) };
    }
    return json({ error: 'not found' }, 404);
  }
  const srv = http.createServer((q, r) => { const home = new URL(q.url, 'http://x').pathname === '/'; r.writeHead(home ? 200 : 404, { 'Content-Type': 'text/html; charset=utf-8' }); r.end(home ? html : ''); });
  await new Promise(r => srv.listen(0, '127.0.0.1', r));
  const ORIGIN = `http://127.0.0.1:${srv.address().port}/`;
  const browser = await chromium.launch({ args: ['--mute-audio'] });
  const errors = [], V = '#nativePlayer video';
  const sleep = ms => new Promise(r => setTimeout(r, ms));

  /* seed：进站前先放进 localStorage 的记录；edge：记着的入口；apple：冒充 Safari（MKV 走 HLS、有系统全屏） */
  async function enter({ seed = {}, edge = '', apple = false } = {}) {
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 } });
    await ctx.addInitScript(([seed, edge, apple]) => {
      if (!sessionStorage.getItem('__in')) {
        sessionStorage.setItem('__in', '1');
        localStorage.setItem('cuven_login', '1');
        localStorage.setItem('cuven_login_ts', String(Date.now()));
        localStorage.setItem('cuven_privacy_consent_v1', JSON.stringify({ v: '2026-12-25', ts: Date.now() }));
        localStorage.setItem('cuven_edge_v1', JSON.stringify({ host: edge || 'stream.cuven.online', ts: Date.now() }));
        for (const k in seed) localStorage.setItem(k, JSON.stringify(seed[k]));
      }
      if (apple) {
        Object.defineProperty(Navigator.prototype, 'vendor', { get: () => 'Apple Computer, Inc.' });
        const can = HTMLMediaElement.prototype.canPlayType;
        HTMLMediaElement.prototype.canPlayType = function (t) { return /mpegurl/i.test(t) ? 'maybe' : can.call(this, t); };
        const P = HTMLVideoElement.prototype;
        P.webkitEnterFullscreen = function () { if (this.readyState < 1) throw new DOMException('no metadata', 'InvalidStateError'); this.__fs = true; };
        P.webkitExitFullscreen = function () { if (!this.__fs) return; this.__fs = false; this.dispatchEvent(new Event('webkitendfullscreen')); };
        Object.defineProperty(P, 'webkitDisplayingFullscreen', { configurable: true, get() { return !!this.__fs; } });
      }
    }, [seed, edge, apple]);
    await ctx.route('**/*', async route => {
      const url = route.request().url();
      if (url.startsWith(ORIGIN)) return route.continue();
      const u = new URL(url), at = u.origin === EDGE;
      if (u.origin !== API && !at) return route.abort();
      F.log.push((at ? 'edge ' : '') + u.pathname);
      if (F.down) return route.abort('internetdisconnected');
      if (at && F.edge === 'refused') return route.abort('connectionrefused');
      if (at && F.edge === 'hang') return;                    /* 一直不回 */
      if (F.slow && u.pathname.startsWith('/stream/') && url.includes(F.slow)) await sleep(2500);
      await route.fulfill(answer(u, route.request().headers())).catch(() => {});
    });
    const pg = await ctx.newPage();
    pg.on('pageerror', e => errors.push(e.message));
    await open(pg);
    return pg;
  }
  async function open(pg) {
    await pg.goto(ORIGIN);
    await pg.waitForFunction(() => typeof playVideo === 'function' && typeof Player === 'object');
    if (await pg.$('#wc-cta')) { await pg.click('#wc-cta'); await pg.waitForSelector('#wc-root', { state: 'detached', timeout: 20000 }); }
    await until(pg, () => state.allVideos.length > 0);
    await pg.evaluate(() => tvEnsureList().then(() => 1));
  }
  const st = pg => pg.evaluate(() => {
    const r = document.getElementById('nativePlayer'), v = r && r.querySelector('video'), s = r && r.querySelector('.np-state');
    const src = (v && v.getAttribute('src')) || '', ls = k => JSON.parse(localStorage.getItem(k) || '{}'), a = document.activeElement;
    return {
      on: !!(r && r.classList.contains('on')), src, t: v ? v.currentTime : 0, paused: v ? v.paused : true,
      msg: s && !s.hidden ? r.querySelector('.np-msg').textContent : '', btn: s && !s.hidden ? [...r.querySelectorAll('.np-btn')].map(b => b.textContent).join() : '',
      loader: !!(r && !r.querySelector('.np-load').hidden), tip: r ? r.querySelector('.np-tip').textContent : '',
      focus: a === v ? 'video' : a.id || a.tagName, pip: !!document.pictureInPictureElement,
      label: (document.querySelector('#detailPlay span') || {}).textContent || '', seen: [...document.querySelectorAll('.ep-tile.done .ep-badge')].map(x => x.textContent).join(),
      prog: ls('play_progress_v1'), tv: ls('tv_progress_v1'), cw: Object.keys(ls('continue_watching_v2')), edge: ls('cuven_edge_v1'),
    };
  });
  /* 时限给得宽：机器忙的时候开播、解码都会慢好几倍，只有真的等不到才会等满 */
  const until = (pg, fn, arg, ms = 40000) => pg.waitForFunction(fn, arg, { timeout: ms });
  /* 等到这个文件真的放起来了 */
  const going = (pg, name, t = 0.4, ms) => until(pg, ([s, n, t]) => { const v = document.querySelector(s); return v && decodeURIComponent(v.getAttribute('src') || '').includes(n) && v.currentTime > t && !v.seeking; }, [V, name, t], ms);
  const said = (pg, re, ms) => until(pg, re => { const s = document.querySelector('#nativePlayer .np-state'); return s && !s.hidden && new RegExp(re).test(s.textContent); }, re.source, ms);
  const srcOf = (pg, ms) => until(pg, s => { const v = document.querySelector(s); return v && v.getAttribute('src'); }, V, ms).then(h => h.jsonValue());
  const seek = (pg, t) => pg.evaluate(([s, t]) => { const v = document.querySelector(s); v.currentTime = t < 0 ? v.duration + t : t; }, [V, t]);
  const shut = pg => until(pg, () => !document.querySelector('#nativePlayer.on'));
  const quit = async pg => { await pg.evaluate(() => Player.close()); await shut(pg); await sleep(250); };
  const openShow = async pg => { await pg.evaluate(d => openSeries(d), DIR); await pg.waitForSelector('#detailPlay'); await sleep(300); };
  const closeShow = async pg => { await pg.evaluate(() => closeDetail()); await sleep(700); };
  const play = (pg, v) => pg.evaluate(v => playVideo(v.path, v.name), v);
  const done = pg => pg.context().close();

  await part('连看以后的详情页', async () => {
    F = base();
    const pg = await enter();
    await openShow(pg);
    let s = await st(pg);
    ok(s.label === '播放第 1 集' && !s.seen, `没看过：${s.label}`);
    await pg.click('#detailPlay'); await going(pg, 'ep1.'); await seek(pg, 61); await going(pg, 'ep1.', 61.2); await quit(pg);
    s = await st(pg);
    ok(s.label === '继续看第 1 集' && !s.seen, `第 1 集看到 1:01 退出：按钮就地改成「${s.label}」，没标已看${s.seen}`);
    await closeShow(pg); await openShow(pg); s = await st(pg);
    ok(s.label === '继续看第 1 集', `关掉详情页再打开：${s.label}`);
    await pg.click('#detailPlay'); await going(pg, 'ep1.', 61);
    ok(true, '点下去从 1:01 接着放');
    await seek(pg, -1); await going(pg, 'ep2.'); await quit(pg); s = await st(pg);
    ok(s.label === '继续看第 2 集' && s.seen === '第 1 集 · 已看', `第 1 集放完自动接第 2 集、开头就退出：${s.label}，标着「${s.seen}」`);
    await pg.click('#detailPlay'); await going(pg, 'ep2.'); s = await st(pg);
    ok(s.tv['show-1'].ep === 2, '底下的按钮按下去放的是第 2 集，记录没有退回第 1 集');
    await seek(pg, -1); await going(pg, 'ep3.'); await seek(pg, 91); await going(pg, 'ep3.', 91.2); await quit(pg); s = await st(pg);
    ok(s.label === '继续看第 3 集' && s.tv['show-1'].seen.join() === '1,2', `连看到第 3 集 1:31 退出：${s.label}`);
    /* 「更多 → 播放」和大按钮是同一件事 */
    await pg.click('#detailMore'); await pg.waitForSelector('#sheetMenu.on'); await sleep(350);
    await pg.click('#sheetBody .sheet-btn'); await going(pg, 'ep3.', 91);
    await seek(pg, -1); await going(pg, 'ep4.'); s = await st(pg);
    ok(!s.cw.length && s.tv['show-1'].ep === 4, `「更多 → 播放」：接着第 3 集放、放完接第 4 集，没混进电影的「继续观看」（${J(s.cw)}）`);
    await done(pg);
  });

  await part('优选入口坏了 · 连不上', async () => {
    F = Object.assign(base(), { edge: 'refused' });
    const pg = await enter({ edge: 'edge.test' });
    await play(pg, F.videos[0]); await going(pg, 'movie');
    let s = await st(pg);
    ok(s.src.startsWith(API + '/stream/') && F.log.some(x => x.startsWith('edge /stream')), '记着的入口连不上：自己换回默认入口放出来');
    ok(s.edge.host === 'stream.cuven.online', `把它忘掉了（记着的是 ${s.edge.host}）`);
    await quit(pg); F.log = []; await open(pg);
    await play(pg, F.videos[0]); await going(pg, 'movie');
    ok(!F.log.some(x => x.startsWith('edge ')), '刷新以后不再碰坏的那个');
    const left = await pg.evaluate(() => 6 * 3600e3 - (Date.now() - JSON.parse(localStorage.getItem('cuven_edge_v1')).ts));
    ok(left > 0 && left <= 600e3, `过一会儿再打开就重新测（还差 ${Math.round(left / 1000)} 秒）`);
    await done(pg);
  });
  await part('优选入口坏了 · 一直不回', async () => {
    F = Object.assign(base(), { edge: 'hang' });
    const pg = await enter({ edge: 'edge.test' });
    let t0 = Date.now(); await play(pg, F.videos[0]); await going(pg, 'movie');
    ok((await st(pg)).src.startsWith(API), `直连的片子：${((Date.now() - t0) / 1000).toFixed(0)} 秒后换到默认入口`);
    await done(pg);
    F.videos.push(film('/Movies/a.mkv', 'nocues.mkv'));
    const ap = await enter({ apple: true, edge: 'edge.test' });
    t0 = Date.now(); await play(ap, F.videos[1]);
    const u = await srcOf(ap);
    ok(u.startsWith(API + '/hls/'), `Safari（模拟）放 MKV、索引一直不回：${((Date.now() - t0) / 1000).toFixed(0)} 秒后换到默认入口`);
    await done(ap);
  });

  await part('起播时服务器忙 / 放不了', async () => {
    F = base();
    const pg = await enter();
    await openShow(pg); await pg.click('#detailPlay'); await going(pg, 'ep1.');
    let n = 0;
    F.say = (p, q) => (p.startsWith('/stream/') && q.includes('ep2') && ++n <= 2 ? 503 : 0);
    await seek(pg, -1); await going(pg, 'ep2.');
    ok(n >= 2, `连看接第 2 集时服务器回了 503：自己再试，接着放（回了 ${Math.min(n, 2)} 次 503）`);
    await quit(pg); await closeShow(pg);
    F.say = p => (p.startsWith('/stream/') ? 503 : 0);
    await play(pg, F.videos[0]); await said(pg, /重试/);
    let s = await st(pg);
    ok(/服务器正忙/.test(s.msg) && !/解码|格式/.test(s.msg), `一直 503：「${s.msg}」`);
    F.say = null; await pg.click('.np-btn'); await going(pg, 'movie');
    ok(true, '服务器好了，点「重试」就放');
    await quit(pg);
    F.say = p => (p.startsWith('/stream/') ? 503 : 0);
    await play(pg, F.videos[0]); await sleep(700); await quit(pg); F.say = null; await sleep(3500); s = await st(pg);
    ok(!s.on && !s.src, '等着重试的时候关掉：不会又自己放起来');
    F.videos.push(film('/Movies/hevc.mkv', 'hevc_rh.mkv'));
    await play(pg, F.videos[1]); await said(pg, /重试/); s = await st(pg);
    ok(/不支持这部影片的格式/.test(s.msg), `真是格式放不了：「${s.msg}」`);
    await done(pg);
  });

  await part('没网', async () => {
    F = base();
    const pg = await enter(), net = async on => { F.down = !on; await pg.context().setOffline(!on); };
    await play(pg, F.videos[0]); await going(pg, 'movie'); await quit(pg);
    const off = async () => { await net(false); await play(pg, F.videos[0]); await until(pg, () => /网络已断开，恢复后自动继续/.test(document.querySelector('#nativePlayer .np-tip').textContent)); };
    await off();
    let s = await st(pg);
    ok(s.on && s.loader && !s.msg && s.btn === '重试', `断网时点播放：停在加载画面上，「${s.tip}」`);
    await net(true); await going(pg, 'movie');
    ok(!(await st(pg)).btn, '网络回来：自己接着放');
    await quit(pg); await off(); await quit(pg); await net(true); await sleep(1500); s = await st(pg);
    ok(!s.on && !s.src, '等网的时候关掉：网络回来不会又自己放起来');
    await done(pg);
  });

  await part('片子挪走了', async () => {
    const B = '/Movies/2021/movie.mp4', ts = Date.now();
    F = base();
    const pg = await enter({ seed: { play_progress_v1: { [M]: { pos: 70, dur: 180, ts } }, continue_watching_v2: { [M]: { name: 'movie.mp4', ts } } } });
    F.videos = [film(B, 'long.mp4')]; F.moves = [[M, B]]; F.gen = '2';           /* 页面开着的时候挪的 */
    await play(pg, { path: M, name: 'movie.mp4' }); await going(pg, B, 70);
    ok(true, '页面开着时挪走的：按对照表换到新位置，从 1:10 接着放');
    await until(pg, b => state.allVideos.some(v => v.path === b), B);
    await sleep(300); await quit(pg);
    let s = await st(pg);
    ok(J(s.cw) === J([B]) && !!s.prog[B], `片库跟着刷新，「继续观看」指着新位置（${J(s.cw)}）`);
    F.videos = [film('/Movies/other.mp4', 'long.mp4')]; F.moves = [];
    await play(pg, { path: B, name: 'movie.mp4' }); await said(pg, /不在片库里/); s = await st(pg);
    ok(s.btn === '返回' && !/解码|格式/.test(s.msg), `真的没有了：「${s.msg}」[${s.btn}]`);
    await pg.click('.np-btn'); await shut(pg);
    await done(pg);
  });

  await part('换了位置 · 打开首页', async () => {
    const A = '/ram/Old/Some.Movie.2021.1080p.mp4', B = '/ram/New/Some.Movie.2021.1080p.mp4', ts = Date.now();
    F = Object.assign(base(), { videos: [film(B, 'long.mp4')] });
    const pg = await enter({ seed: { play_progress_v1: { [A]: { pos: 90, dur: 180, ts } }, continue_watching_v2: { [A]: { name: 'x.mp4', ts } } } });
    const card = ms => pg.waitForSelector('.card[data-removable="1"]', { timeout: ms }).then(c => c.getAttribute('data-path')).catch(() => '');
    F.moves = [[A, B]]; F.say = p => (p === '/api/all' ? 503 : 0);
    await open(pg);
    ok(J((await st(pg)).cw) === J([A]), '片库拉不到、用本地副本开张：记录先不动');
    F.say = null; await open(pg);
    const c = await card(6000);
    ok(c === B, `拿到新片库：首页「继续观看」里还有它（${c || '没有卡'}）`);
    await play(pg, F.videos[0]); await going(pg, B, 90);
    ok(true, '点开从 1:30 接着放');
    await done(pg);
  });

  await part('拖到片尾再拖回来', async () => {
    F = base();
    const pg = await enter();
    const tap = async t => { await seek(pg, t); await until(pg, s => !document.querySelector(s).seeking, V); await pg.evaluate(s => document.querySelector(s).pause(), V); await sleep(250); };
    await play(pg, F.videos[0]); await going(pg, 'movie'); await tap(-8);
    ok(!(await st(pg)).cw.length, '停在片尾：从「继续观看」里拿掉');
    await tap(70); await quit(pg);
    let s = await st(pg);
    ok(s.cw.length === 1 && Math.abs(s.prog[M].pos - 70) < 2, `拖回 1:10 再关：又在「继续观看」里（${J(s.cw)}）`);
    await play(pg, F.videos[0]); await going(pg, 'movie', 70);
    await pg.evaluate(p => continueWatching.remove(p), M); await tap(75); await quit(pg); s = await st(pg);
    ok(!s.cw.length, '放着的时候自己从「继续观看」里移除的：不会又冒出来');
    await done(pg);
  });

  await part('放不出声音 / 画面', async () => {
    F = base();
    F.videos.push(...[['dts.mkv', 'dts_only.mkv'], ['dts2.mkv', 'dts_only.mkv'], ['aac.mkv', 'nocues.mkv'], ['hevc.mkv', 'hdr10_multi.mkv'], ['dts.mp4', 'dts_only.mkv']].map(([p, f]) => film('/Movies/' + p, f)));
    const pg = await enter(), [, dts, dts2, aac, hevc, dts4] = F.videos;
    await play(pg, aac); await going(pg, 'aac', 5);
    ok(!(await st(pg)).msg, '有声音的（AAC）：什么也不说');
    await quit(pg); await play(pg, dts); await said(pg, /声音/);
    let s = await st(pg);
    ok(!s.paused && s.t > 2 && /Safari|App/.test(s.msg) && s.btn === '知道了', `DTS：片子照放，说一声「${s.msg}」[${s.btn}]`);
    await until(pg, t => document.querySelector('#nativePlayer video').currentTime > t + 0.5, s.t);
    const at = await pg.evaluate(() => {
      const r = document.querySelector('.np-state').getBoundingClientRect(), m = document.querySelector('.np-msg').getBoundingClientRect(), x = document.querySelector('.np-x').getBoundingClientRect();
      const e = document.elementFromPoint(r.width / 2, r.height * 0.8);
      return { hit: e && e.tagName, bottom: +(m.bottom / innerHeight).toFixed(2), gap: Math.round(m.top - x.bottom) };
    });
    ok(at.hit === 'VIDEO' && at.bottom < 0.35 && at.gap >= 0, `那句话在上方、不挡关闭键，底下的画面和控件照样点得到（${J(at)}）`);
    await pg.click('.np-btn'); s = await st(pg);
    ok(!s.msg && s.focus === 'video', '点「知道了」就收起来，键盘还归视频');
    await quit(pg); await play(pg, dts2); await said(pg, /声音/);
    ok(true, '关掉以后再开一部：照样说');
    await quit(pg); await play(pg, hevc); await said(pg, /重试/); s = await st(pg);
    ok(/不支持这部影片的格式/.test(s.msg) && !s.src, `HEVC 只有声音、没有画面：停下来说明「${s.msg}」`);
    await done(pg);
    const ap = await enter({ apple: true });
    await play(ap, dts4); await going(ap, 'dts.mp4', 6);
    ok(!(await st(ap)).msg, 'Safari（模拟）：不受影响');
    await done(ap);
  });

  await part('Safari（模拟）· 索引没拿到', async () => {
    F = base(); F.videos.push(film('/Movies/a.mkv', 'nocues.mkv'), film('/Movies/b.mkv', 'nocues.mkv'));
    const pg = await enter({ apple: true }), info = () => F.log.filter(x => /info\.json$/.test(x)).length;
    const warm = async n => { await pg.evaluate(v => { Player.prewarm(v.path, v.name); }, F.videos[1]); for (let i = 0; i < 40 && info() < n; i++) await sleep(100); await sleep(200); };
    let n = 0; F.say = p => (/info\.json$/.test(p) && ++n === 1 ? 503 : 0);
    await warm(1); await warm(2);
    ok(info() === 2, `打开详情页那一下没拿到：不留着，再打开时重新问（问了 ${info()} 次）`);
    F.videos.push(film('/Movies/c.mkv', 'nocues.mkv')); n = 0;
    await play(pg, F.videos[3]);
    ok(/\/hls\/.*master\.m3u8$/.test(await srcOf(pg)), '点播放时才碰上一次 503：自己再问，不退回 MKV 直链');
    await quit(pg); F.say = p => (/info\.json$/.test(p) ? 503 : 0);
    await play(pg, F.videos[2]); await said(pg, /重试/);
    const s = await st(pg);
    ok(/服务器正忙/.test(s.msg), `一直忙：「${s.msg}」（以前叫 Safari 用户「请用 Safari」）`);
    await quit(pg); await done(pg);
    F.say = null; F.edge = 'refused'; F.log = [];
    const p2 = await enter({ apple: true, edge: 'edge.test' });
    await play(p2, F.videos[1]);
    const u = await srcOf(p2);
    ok(u.startsWith(API + '/hls/') && F.log.some(x => /^edge .*info\.json/.test(x)), `入口坏了：换默认入口拿索引、放片（${u.slice(0, 34)}…）`);
    await done(p2);
  });

  await part('画中画里接下一集', async () => {
    F = base();
    const pg = await enter();
    await openShow(pg); await pg.click('#detailPlay'); await going(pg, 'ep1.');
    await pg.evaluate(s => document.querySelector(s).requestPictureInPicture().then(() => 1), V);
    await pg.evaluate(() => document.exitFullscreen()); await shut(pg);
    await seek(pg, -1); await going(pg, 'ep2.'); await sleep(300);
    let s = await st(pg);
    ok(s.pip && !s.on && !s.paused, `自动接上第 2 集：小窗里接着放，没盖住正在看的页面（盖着 ${s.on}）`);
    ok(s.label === '继续看第 2 集', `底下详情页的按钮跟上了：${s.label}`);
    F.say = (p, q) => (p.startsWith('/stream/') && q.includes('ep3') ? 404 : 0);
    await seek(pg, -1); await said(pg, /不在片库里/); s = await st(pg);
    ok(s.on, `下一集放不了：打开播放层说明「${s.msg}」`);
    await pg.click('.np-btn'); await shut(pg); s = await st(pg);
    ok(!s.src && !s.pip, '点「返回」：真的关掉，不留一个空的小窗');
    F.say = null; F.slow = 'ep4.';
    await pg.evaluate(e => tvPlayEp('show-1', e[2], e), eps); await going(pg, 'ep3.');
    await pg.evaluate(s => document.querySelector(s).requestPictureInPicture().then(() => 1), V);
    await pg.evaluate(() => document.exitFullscreen()); await shut(pg);
    await seek(pg, -1); await until(pg, s => /ep4\./.test(decodeURIComponent(document.querySelector(s).src)), V);
    const quiet = !(await st(pg)).on;
    await pg.evaluate(() => document.exitPictureInPicture()); await until(pg, () => document.querySelector('#nativePlayer.on')); s = await st(pg);
    ok(quiet && s.loader, '下一集还没放出来就点了小窗的「还原」：打开播放层，盖着加载画面等它');
    await going(pg, 'ep4.'); await until(pg, () => document.querySelector('#nativePlayer .np-load').hidden); s = await st(pg);
    ok(s.on && !s.paused, '放出来了，加载画面自己收走');
    await done(pg);
  });

  await part('键盘', async () => {
    F = base();
    const pg = await enter();
    await openShow(pg); await pg.click('#detailPlay'); await going(pg, 'ep1.', 1);
    const v = () => pg.evaluate(s => { const v = document.querySelector(s); return { p: v.paused, t: v.currentTime }; }, V);
    await pg.keyboard.press('Space'); await sleep(200);
    ok((await v()).p, '开播后按空格：暂停');
    const a = await v(); await pg.keyboard.press('ArrowRight'); await sleep(300); const b = await v();
    ok(b.t - a.t > 1, `按右方向键：快进（${a.t.toFixed(1)} → ${b.t.toFixed(1)}）`);
    const edge = await pg.evaluate(s => { const c = getComputedStyle(document.querySelector(s)); return c.borderRadius + ' ' + c.boxShadow; }, V);
    ok(edge === '0px none', `按过键以后画面四角不露白（圆角、焦点环：${edge}）`);
    await quit(pg);
    ok((await st(pg)).focus === 'detailPlay', '关掉以后焦点回到「播放」按钮');
    await closeShow(pg);
    await pg.evaluate(() => { document.activeElement.blur(); window.__hero = 0; const f = window.nextHero; window.nextHero = function () { window.__hero++; return f.apply(this, arguments); }; });
    await play(pg, F.videos[0]); await going(pg, 'movie'); await pg.keyboard.press('ArrowRight'); await sleep(150);
    ok(await pg.evaluate(() => window.__hero === 0), '在首页点开的片子：方向键不会同时翻底下的首页大图');
    await quit(pg);
    ok((await st(pg)).focus === 'BODY', '本来就没有焦点的：不留在藏起来的视频上');
    await done(pg);
  });

  ok(!errors.length, `页面无脚本错误${errors.length ? '：' + errors.slice(0, 3).join(' | ') : ''}`);
  await browser.close(); srv.closeAllConnections(); srv.close();
}
console.log(`\n${fail ? '✗' : '✓'} ${pass} 通过，${fail} 失败`);
process.exit(fail ? 1 : 0);
