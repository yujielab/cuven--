/* 控制面板在手机上：不横向溢出、按得到（44）、字不小于 13、弹层关得掉、三件常做的事走得通（3.5.7）。
   node request/tests/panel.mjs        SHOTS=目录 顺便存截图；没装 Playwright 就跳过 */
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
let chromium;
try { ({ chromium } = createRequire(import.meta.url)('playwright')); } catch { console.log('- 面板手机版：没有 Playwright，跳过'); process.exit(0); }
const src = readFileSync(process.env.TJ_WORKER || new URL('../worker.js', import.meta.url), 'utf8');
const i = src.indexOf('const PANEL = `') + 14, html = (0, eval)(src.slice(i, src.indexOf('</html>`;', i) + 8));
let pass = 0, bad = 0;
const ok = (c, name, x) => { if (c) pass++; else { bad++; console.log('✗ ' + name, x === undefined ? '' : JSON.stringify(x).slice(0, 700)); } };
const now = Date.now(), T = 2 ** 40, H = 3600e3;
const long = '【高清影视之家发布 www.example.com】可怜的东西[简繁英字幕].Poor.Things.2023.V2.2160p.iT.WEB-DL.H265.HDR.DDP5.1.Atmos-QuickIO.[auto-m792307-r173].mkv';
const why = 'PikPak 本月下载流量用完了（8.67 / 4.00 TB），恢复以后自己接着传';
const req = (id, o) => ({ id, src: 'movie', tmdb: 7000 + id, season: 0, title: '可怜的东西 ' + id, state: 'active', step: 4, label: '等待传输', pct: 60, created: now - 9e6, note: why, next: now + 6e5,
  cur: long, item: long, sub: '', bat: 0, bid: 12, home: '', tried: 1, vers: 9, users: ['u_AbCdEfGh1234567890', 'admin'], errs: 0, wait: 'traffic', hold: 'pk_traffic', need: '', auto: null, ...o });
const state = () => ({ ver: 'tj 3.5.7', now, health: { lb: {}, vps: { open: now + 1e5, err: '传输：问作业时连不上 VPS', bad: now - 1e5 }, pikpak: {}, stream: {} },
  slots: { pk: { used: 3, max: 16 }, vps: { used: 1, max: 4 }, batch: 26 }, tick: { at: now - 3e4, done: 3, due: 9, fetches: 22, over: 0, ms: 9000 }, queued: 4,
  gate: { ready: 9, need: 16, full: 16, oldest: now - 1e7, why: '流量用完了，先不开批' }, batch: { id: 26, stage: 'copy', items: 5, bytes: 3e10, total: 9e10, pct: 33, speed: 9e6, eta: 6000, why: '最早的一部等了 144 分钟' },
  caps: { known: 1, batch: 1, sub: 'ram2', tfSub: 'ram2', stream: 'ram2', stAt: now - 1e6 }, spaceFull: 'dropbox: 装不下（剩 60.00 GB，这一部要 81.00 GB）：有空间自己接着传',
  stopFail: [{ id: 0, batch: 26, job: 9701, n: 4, since: now, err: '传输：连不上 VPS' }],
  pkTraffic: { text: why, used: 8.67 * T, limit: 4 * T, waiting: 44, nextAt: now + 4 * H, resetAt: now + 240 * H, mode: 'hold' }, pkRelease: null, pausedUntil: 0,
  pkSlow: { src: 'all', mode: 'trickle', total: 900 * 1024, lanes: 9, waiting: 0, why: '关联应用（rclone、WebDAV）这个月的 1 T 用完了，PikPak 会慢到 1 月 1 日' },
  pkQuota: { src: 'pikpak', used: 8.67 * T, limit: 4 * T, resetAt: now + 240 * H, fullAt: 0, apps: { used: 8.28 * T, limit: T, at: now, free: true } },
  cfg: { pkUser: 'pk***@example.com', pkSet: true, pkToken: { exp: now + 5e6 }, tpl: 'rel', lang: 'en', grp: 'Cuven®', userCap: 50, globalCap: 200, pkSlots: 16, vpsSlots: 4, batch: true, smart: true, batchMin: 16,
    batchMax: 16, batchWait: 30, xfers: 16, checkers: 16, basketMax: 50, tvSub: 'ram2', autoReady: true, tagNames: true, paused: false },
  env: { LB_BASE: 'https://lb.example.com', LB_GATE: 1, TRANSFER_BASE: 'https://transfer.example.com', LINK_KEY: 1, AUTO_DIR: 'auto', STREAM_BASE: 'https://stream.example.com' },
  reqs: [req(1, { step: 2, pct: 30, label: '等待回应' }), req(2, { title: 'Supercalifragilisticexpialidocious'.repeat(4), need: '在传输设置里重新授权 Dropbox', hold: 'auth' }),
    req(3, { state: 'failed', note: '传输失败：path/insufficient_space', auto: { at: 0, n: 3, max: 3 }, need: '腾出 Dropbox 空间' }), req(4, { state: 'done', pct: 100 })],
  logs: Array.from({ length: 30 }, (_, k) => ({ at: now - k * 1e5, rid: k, msg: '传输停了：' + long })) });

const look = () => {
  const W = innerWidth, seen = e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; }, nm = e => (e.id ? '#' + e.id : e.tagName + ':' + (e.textContent || '').trim().slice(0, 14));
  const inScroll = e => { for (let x = e.parentElement; x; x = x.parentElement) if (/auto|scroll|hidden/.test(getComputedStyle(x).overflowX)) return true; return false; };
  const all = [...document.querySelectorAll('body *')].filter(seen);
  return { wide: document.documentElement.scrollWidth > W, over: all.filter(e => !inScroll(e) && (e.getBoundingClientRect().right > W + 1 || e.getBoundingClientRect().left < -1)).map(nm).slice(0, 6),
    small: all.filter(e => e.matches('button,input,select,.spec')).filter(e => { const r = (e.type === 'checkbox' ? e.closest('label') : e).getBoundingClientRect(); return r.height < 43.5 || r.width < 43.5; }).map(nm).slice(0, 8),
    tiny: all.filter(e => [...e.childNodes].some(n => n.nodeType === 3 && n.data.trim()) && parseFloat(getComputedStyle(e).fontSize) < 13).map(nm).slice(0, 8),
    zoom: all.filter(e => e.matches('input:not([type=checkbox]),select') && parseFloat(getComputedStyle(e).fontSize) < 16).map(nm) };
};
const fine = (m) => !m.wide && !m.over.length && !m.small.length && !m.tiny.length && !m.zoom.length;
const b = await chromium.launch();
const SIZES = [['phone', 402, 874, { top: 59, bottom: 34, left: 0, right: 0 }], ['duo', 466, 678, { top: 0, bottom: 21, left: 0, right: 64 }], ['small', 320, 568, {}], ['land', 874, 402, { left: 59, right: 59, bottom: 21 }]];
await Promise.all(SIZES.flatMap(z => ['dark', 'light'].map(m => [...z, m])).map(async ([n, w, h, ins, mode]) => {
  const x = await b.newContext({ viewport: { width: w, height: h }, deviceScaleFactor: 1, isMobile: true, hasTouch: true, colorScheme: mode }), p = await x.newPage(), at = n + ' ' + mode + '：';
  await (await x.newCDPSession(p)).send('Emulation.setSafeAreaInsetsOverride', { insets: ins }).catch(() => {});
  const errs = [], posts = []; let st = state(), down = false, taps = 0;
  p.on('pageerror', e => errs.push(e.message)); p.on('dialog', d => { errs.push('系统弹窗：' + d.message()); d.dismiss(); });
  await p.route('**/*', r => {
    const u = new URL(r.request().url()), op = u.pathname.split('/admin/api/')[1];
    if (u.pathname === '/') return r.fulfill({ contentType: 'text/html;charset=utf-8', body: html });
    if (down) return r.abort();
    if (r.request().method() === 'POST'){ const body = r.request().postDataJSON(); posts.push([op, body]); if (op === 'cfg') Object.assign(st.cfg, body); return r.fulfill({ json: op === 'cfg' ? st : { ok: 1 } }); }
    return r.fulfill({ json: op === 'log' ? { items: st.logs } : op === 'state' ? st : {} });
  });
  const tap = (s) => { taps++; return p.tap(s, { timeout: 3000 }); }, shot = (k) => process.env.SHOTS ? p.screenshot({ path: process.env.SHOTS + '/' + [n, mode, k].join('-') + '.png' }) : null;
  try {
    await p.goto('https://tj.test/'); await p.waitForSelector('#key');
    let m = await p.evaluate(look); ok(fine(m), at + '登录页', m); await shot('login');
    await p.fill('#key', 'k'); await tap('#enter'); await p.waitForSelector('#traf .big');
    for (const t of ['home', 'reqs', 'set', 'log']){
      await tap('#tabs [data-t=' + t + ']'); m = await p.evaluate(look); ok(fine(m), at + '页签 ' + t, m); await shot(t);
      const e = await p.evaluate(() => { scrollTo(0, 1e6); const c = [...document.querySelectorAll('main > *')].filter(x => x.getBoundingClientRect().height).pop().getBoundingClientRect(); return [c.bottom, document.querySelector('#tabs').getBoundingClientRect().top]; });
      ok(e[0] <= e[1] + 1, at + t + ' 滑到底不被页签挡住', e); if (process.env.SHOTS && t !== 'log') await shot(t + '-end');
    }
    /* ② 流量：打开就在第一页 */
    await tap('#tabs [data-t=home]');
    const tr = await p.textContent('#traf'); ok(/用完了，先停着/.test(tr) && /8\.67 TB \/ 4\.00 TB（217%）/.test(tr) && /额度重置/.test(tr) && /900 KB\/s/.test(tr) && /44 部/.test(tr), at + '流量和限速', tr);
    /* ③ 暂停 2 下、恢复 1 下 */
    taps = 0; await tap('#pause'); await p.waitForTimeout(60); m = await p.evaluate(look); ok(fine(m), at + '确认弹层', m); await shot('confirm');
    ok(!posts.some(x => x[0] === 'cfg'), at + '没确认不暂停'); await tap('#dyes'); await p.waitForFunction(() => /已暂停/.test(document.querySelector('#run').textContent));
    ok(taps === 2 && JSON.stringify(posts.at(-1)) === '["cfg",{"paused":true}]', at + '暂停', posts); await tap('#pause'); await p.waitForFunction(() => /在跑/.test(document.querySelector('#run').textContent));
    ok(taps === 3 && JSON.stringify(posts.at(-1)) === '["cfg",{"paused":false}]', at + '恢复', posts);
    /* ① 看卡在哪、重试：页签 → 要留意 → 重试 */
    taps = 0; await tap('#tabs [data-t=reqs]'); await tap('#chips [data-f=care]');
    ok(await p.locator('#reqs tr').count() === 2 && /要你处理：腾出 Dropbox 空间/.test(await p.textContent('#reqs')), at + '要留意的只有两条，写着要做什么');
    await tap('#reqs [data-a=retry]'); await p.waitForFunction(() => /重试了/.test(document.querySelector('#toast').textContent));
    ok(taps === 3 && posts.some(x => x[0] === 'req' && x[1].id === 3 && x[1].act === 'retry'), at + '三下重试', posts); await shot('retry');
    if (w >= 400) ok(await p.evaluate(() => new Set([...document.querySelectorAll('#chips button')].map(e => e.offsetTop)).size) === 1, at + '筛选排成一行');
    /* 名字点一下展开，刷新以后还开着 */
    await tap('#reqs .spec'); await p.evaluate(() => load()); await p.waitForTimeout(80); ok(await p.locator('#reqs .spec.open').count() === 1, at + '展开的名字刷新后还开着');
    /* 日志弹层：装得下、关得掉（按钮、点外面、返回键） */
    for (const how of ['btn', 'out', 'esc']){
      await tap('#reqs [data-a=log]'); await p.waitForSelector('#dlg[open]'); await p.waitForTimeout(60);
      const d = await p.evaluate(() => { const r = document.querySelector('#dlg').getBoundingClientRect(); return [r.top, r.bottom, innerHeight]; }); m = await p.evaluate(look);
      ok(fine(m) && d[0] >= 0 && d[1] <= d[2] + 1, at + '日志弹层', { m, d }); if (how === 'btn') await shot('sheet');
      if (how === 'btn') await tap('#dno'); else if (how === 'out') await p.touchscreen.tap(w / 2, 6); else await p.keyboard.press('Escape');
      ok(!(await p.locator('#dlg[open]').count()), at + '弹层关得掉：' + how);
    }
    await tap('#reqs [data-a=delete]'); await tap('#dno'); ok(!posts.some(x => x[1].act === 'delete'), at + '删除点「不了」就不删');
    /* 设置：改了出现保存条；键盘弹出来（矮了 300）时输入框看得见、底下两条让开 */
    await tap('#tabs [data-t=set]'); await tap('#batchWait'); await p.setViewportSize({ width: w, height: Math.max(180, h - 300) }); await p.fill('#batchWait', '77'); await p.locator('#batchWait').scrollIntoViewIfNeeded();
    const f = await p.evaluate(() => { const r = document.querySelector('#batchWait').getBoundingClientRect(), t = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2); return { id: t && t.id, tabs: document.querySelector('#tabs').getBoundingClientRect().height }; });
    ok(f.id === 'batchWait' && !f.tabs, at + '键盘不挡输入框', f); await p.evaluate(() => document.activeElement.blur()); await p.setViewportSize({ width: w, height: h });
    m = await p.evaluate(look); ok(fine(m), at + '有保存条的时候', m); await shot('save'); await tap('#save2'); await p.waitForFunction(() => !DIRTY); ok(posts.at(-1)[0] === 'cfg' && posts.at(-1)[1].batchWait === '77', at + '保存', posts.at(-1));
    /* 断网：留着上一次的，写一条，不弹窗 */
    down = true; await p.evaluate(() => load()); await tap('#tabs [data-t=home]'); ok(await p.locator('#net').isVisible() && /TB/.test(await p.textContent('#traf')), at + '断网留着上一次的'); down = false;
    await p.evaluate(() => load()); await p.waitForTimeout(80); ok(!(await p.locator('#net').isVisible()), at + '连上了提示收掉');
  } catch (e){ ok(false, at + '走不下去', String(e.message).split('\n').slice(0, 4)); }
  ok(!errs.length, at + '没有脚本错误、系统弹窗', errs); await x.close();
}));
/* 电脑：一页全在，没有页签 */
{ const p = await b.newPage({ viewport: { width: 1280, height: 900 } });
  await p.addInitScript(() => localStorage.setItem('tjkey', 'k'));
  await p.route('**/*', r => new URL(r.request().url()).pathname === '/' ? r.fulfill({ contentType: 'text/html;charset=utf-8', body: html }) : r.fulfill({ json: state() }));
  await p.goto('https://tj.test/'); await p.waitForSelector('#sys .pill').catch(() => {});
  const v = await p.evaluate(() => ['tabs', 'sys', 'list', 'saveCfg', 'log', 'logout'].map(k => { const e = document.getElementById(k); return e && e.getBoundingClientRect().height ? 1 : 0; }).join('') + (document.documentElement.scrollWidth > innerWidth ? '溢出' : ''));
  ok(v === '011111', '电脑上一页全在、没有页签', v); if (process.env.SHOTS) await p.screenshot({ path: process.env.SHOTS + '/desk.png', fullPage: true }); }
await b.close();
console.log(`面板手机版：${pass} 项通过，${bad} 项失败`);
process.exit(bad ? 1 : 0);
