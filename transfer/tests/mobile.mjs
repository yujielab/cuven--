// [931] 面板在手机上：不横向溢出、点得到（44×44）、字不小于 13、输入框不会让 iPhone 自动放大；三件常做的事走一遍。
// 真的浏览器打开真的页面，rclone 是假的。没装 Playwright 的机器上跳过（别的组都不需要它）
import http from 'node:http';
import { createRequire } from 'node:module';
import { createHmac } from 'node:crypto';
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
let chromium;
for (const base of [import.meta.url, '/']) { try { ({ chromium } = createRequire(base)('playwright')); break; } catch {} }
if (!chromium) { console.log('- 面板手机版面：跳过（没装 Playwright）'); process.exit(0); }
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };

// ── 假的 rclone ──
const LONG = 'The.Extraordinarily.Long.Series.Name.Without.Any.Spaces.S01E07.2160p.WEB-DL.DDP5.1.Atmos.DV.HDR10Plus.H265-XYZ.mkv';
let REM, JOBS, CF = {}, badDbx = false;
const reset = () => { REM = ['webdav', 'pikpak', 'dropbox', 'dropbox2', 'dropbox3']; JOBS = { 11: { group: 'tjb/41' }, 12: { group: 'tjc/Some.Movie/17' } }; };
reset();
globalThis.fetch = async (url, init) => {
  const u = new URL(url), okj = o => new Response(JSON.stringify(o), { status: 200 });
  if (/dropbox/.test(u.hostname)) return okj(/token/.test(u.pathname) ? { access_token: 'a', refresh_token: 'r', expires_in: 14400, account_id: 'x', uid: '1' } : {});
  const p = u.pathname.slice(1), b = JSON.parse((init && init.body) || '{}');
  const live = Object.entries(JOBS).filter(([, j]) => !j.fin);
  switch (p) {
    case 'core/version': return okj({ version: 'v1.71.0' });
    case 'config/listremotes': return okj({ remotes: REM });
    case 'config/create': REM = REM.concat(b.name); CF[b.name] = { type: b.type, ...b.parameters }; return okj({});
    case 'config/update': CF[b.name] = { ...CF[b.name], ...b.parameters }; return okj({});
    case 'config/delete': REM = REM.filter(x => x !== b.name); delete CF[b.name]; return okj({});
    case 'config/get': if (CF[b.name]) return okj(CF[b.name]); return okj({ type: /drop/.test(b.name) ? 'dropbox' : b.name === 'pikpak' ? 'pikpak' : 'webdav' });
    case 'core/stats': return okj({ bytes: 5e10, totalBytes: 2e11, speed: live.length ? 8e7 : 0, transfers: 1, totalTransfers: 7, transferring: live.filter(([, j]) => !b.group || j.group === b.group)
      .map(([, j]) => ({ name: 'ram2/' + LONG, srcFs: 'webdav:auto', dstFs: 'dropbox:auto', group: j.group, size: 6e10, bytes: 1e10, percentage: 20, speed: 4e7 })) });
    case 'core/memstats': return okj({ Sys: 3e8, HeapReleased: 1e8 });
    case 'job/list': return okj({ jobids: [11, 12], runningIds: live.map(([k]) => +k) });
    case 'operations/size': return okj(b._async ? { jobid: 76 } : { count: 3, bytes: 1e11 });
    case 'sync/copy': JOBS[77] = { group: 'job/77' }; return okj({ jobid: 77 });
    case 'job/status': { if (b.jobid === 76) return okj({ id: 76, finished: true, success: true, error: '', output: { count: 3, bytes: 1e11 } }); const j = JOBS[b.jobid]; return j ? okj({ id: b.jobid, group: j.group, finished: !!j.fin, success: false, startTime: new Date().toISOString(), error: j.fin ? 'context canceled' : '' }) : new Response('{"error":"job not found"}', { status: 500 }); }
    case 'job/stop': if (JOBS[b.jobid]) JOBS[b.jobid].fin = 1; return okj({});
    case 'core/group-list': return okj({ groups: live.map(([, j]) => j.group) });
    case 'operations/about': return okj({ total: 3e12, used: 1e12, free: 2e12 });
    case 'operations/list': if (badDbx && /^dropbox4:/.test(b.fs)) return new Response('{"error":"expired_access_token"}', { status: 500 });
      return okj({ list: [LONG, 'b[全4集].S01'].map(n => ({ Path: n, Name: n, IsDir: true, Size: -1 })) });
  }
  return okj({});
};
const kv = new Map(), CFG = { get: async k => kv.get(k) ?? null, put: async (k, v) => void kv.set(k, v), delete: async k => void kv.delete(k) };
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', CFG, RC_DROPBOX_MORE: 'dropbox3:' };
const srv = http.createServer(async (q, s) => {
  const c = []; for await (const x of q) c.push(x);
  const r = await worker.fetch(new Request(ORG + q.url, { method: q.method, headers: q.headers, body: c.length ? Buffer.concat(c) : undefined }), env);
  s.writeHead(r.status, Object.fromEntries(r.headers)); s.end(Buffer.from(await r.arrayBuffer()));
});
await new Promise(r => srv.listen(0, '127.0.0.1', r));
const ORG = 'http://localhost:' + srv.address().port;
const login = () => { const h = Buffer.from(JSON.stringify({ exp: Date.now() + 2e5, sub: 'x', n: Math.random().toString(36).slice(2) + 'abcdefgh' })).toString('base64url');
  return ORG + '/auth?t=' + h + '.' + createHmac('sha256', 'k').update(h).digest('base64url'); };

// ── 页面里量 ──
const audit = () => {
  const out = { n: 0, over: [], small: [], font: [], zoom: [] }, W = innerWidth;
  const id = e => e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') + (typeof e.className === 'string' && e.className ? '.' + e.className.trim().split(/\s+/).join('.') : '');
  const vis = e => { const r = e.getBoundingClientRect(), c = getComputedStyle(e); return r.width > 1 && r.height > 1 && c.visibility !== 'hidden' && +c.opacity > .05 && !e.closest('[inert]') && c.pointerEvents !== 'none'; };
  if (document.documentElement.scrollWidth > W) out.over.push('整页 ' + document.documentElement.scrollWidth);
  for (const e of document.body.querySelectorAll('*')) {
    if (e.closest('svg') || !vis(e)) continue;
    if (e.getBoundingClientRect().right > W + 1) out.over.push(id(e));
    // 信息点里的 i 是图标，不是给人读的字
    if (!e.matches('.ii') && [...e.childNodes].some(n => n.nodeType === 3 && n.textContent.trim()) && parseFloat(getComputedStyle(e).fontSize) < 13) out.font.push(id(e));
  }
  for (const e of document.querySelectorAll('button,a[href],input,textarea,[role=button]')) {
    if (!vis(e) || e.disabled) continue;
    out.n++; e.scrollIntoView({ block: 'center' });
    const r = e.getBoundingClientRect(), x = r.x + r.width / 2, y = r.y + r.height / 2;
    const hit = (a, b) => { const h = document.elementFromPoint(a, b); return !!h && (h === e || e.contains(h)); };
    const run = (dx, dy) => { let k = 0; while (k < 30 && hit(x + dx * (k + 1), y + dy * (k + 1))) k++; return k; };
    const w = run(1, 0) + run(-1, 0) + 1, h = run(0, 1) + run(0, -1) + 1;
    if (!hit(x, y) || w < 43 || h < 43) out.small.push(id(e) + ' ' + w + '×' + h);   // 逐像素数，量出来会比实际少 1
    if (/INPUT|TEXTAREA/.test(e.tagName) && parseFloat(getComputedStyle(e).fontSize) < 16) out.zoom.push(id(e));
  }
  return out;
};

// [932] 深色：每一个字对它底下实际的底色（一层层叠出来的）量对比度。正文 4.5；大字、图标、圆标 3。
// 进度条里的百分比不量（底是渐变，量不出来）；停用的、快隐去的不算
const contrast = ()=>{const cv=document.createElement('canvas');cv.width=cv.height=1;const x=cv.getContext('2d',{willReadFrequently:true});const memo={};
 const px=c=>memo[c]||(memo[c]=(()=>{x.clearRect(0,0,1,1);x.fillStyle='#000';x.fillStyle=c;x.fillRect(0,0,1,1);const d=x.getImageData(0,0,1,1).data;return[d[0],d[1],d[2],d[3]/255]})());
 const over=(a,b)=>[0,1,2].map(i=>a[i]*a[3]+b[i]*(1-a[3])).concat(1);const lum=c=>{const f=c.slice(0,3).map(v=>(v/=255)<=.04045?v/12.92:((v+.055)/1.055)**2.4);return .2126*f[0]+.7152*f[1]+.0722*f[2]};
 const page=px(getComputedStyle(document.documentElement).getPropertyValue('--page').trim()||'#fff');const bad={};
 const bgOf=e=>{const st=[];for(let n=e;n&&n!==document.documentElement;n=n.parentElement){const c=getComputedStyle(n),b=px(c.backgroundColor);if(b[3]>0)st.push(b);if(b[3]>=1)break}return st.reverse().reduce((a,b)=>over(b,a),page)};
 const id=e=>(e.id?'#'+e.id:'')+(typeof e.className==='string'&&e.className?'.'+e.className.trim().split(/\s+/).join('.'):'')||e.tagName+' in '+(e.parentElement.id||e.parentElement.className);
 let n=0;for(const e of document.body.querySelectorAll('*')){if(e.closest('svg')&&e.tagName!=='text'||e.closest('[inert],[hidden]')||e.closest(':disabled')||e.matches('.tt-time,.tt-val *,.ts-pct'))continue;const r=e.getBoundingClientRect(),c=getComputedStyle(e);if(r.width<2||r.height<2||c.visibility==='hidden')continue;let op=1;for(let q=e;q;q=q.parentElement)op*=+getComputedStyle(q).opacity;if(op<.6)continue;
  const has=[...e.childNodes].some(n=>n.nodeType===3&&n.textContent.trim())||e.matches('input:not([type=checkbox])');const icon=e.matches('button')&&e.querySelector('svg')&&!e.textContent.trim();if(!has&&!icon)continue;n++;
  const bg=bgOf(e),chk=(col,need,k)=>{const f=over(px(col),bg),a=lum(f),b=lum(bg),v=(Math.max(a,b)+.05)/(Math.min(a,b)+.05);if(v<need)bad[id(e)+k]=v.toFixed(2)+' '+(e.textContent||'').trim().slice(0,12)};
  const fs=parseFloat(c.fontSize),big=fs>=24||fs>=18.6&&+c.fontWeight>=700;chk(e.tagName==='text'?c.fill:c.color,icon||big||e.matches('.ii,.rbadge')?3:4.5,'');if(e.placeholder)chk(getComputedStyle(e,'::placeholder').color,4.5,'::占位')}
 return{n,bad}};
const b = await chromium.launch();
async function size([W, H]) {
  const at = W + '×' + H + ' ', c = await b.newContext({ viewport: { width: W, height: H }, hasTouch: true, isMobile: true }), p = await c.newPage(), errs = [];
  p.on('pageerror', e => errs.push(e.message));
  await p.goto(login()); await p.waitForSelector('[data-g]', { state: 'attached', timeout: 15000 });
  const tab = async t => { await p.locator('#tabs [data-t=' + t + ']').tap(); await p.waitForTimeout(600); };
  const tap = async s => { await p.locator(s).first().tap({ timeout: 5000 }); await p.waitForTimeout(550); };
  const see = async n => {
    const a = await p.evaluate(audit);
    ok(!a.over.length, at + n + '：不横向溢出', a.over.slice(0, 8)); ok(a.n > 10 && !a.small.length, at + n + '：每个能点的都有 44×44', a.small);
    ok(!a.font.length, at + n + '：字不小于 13', [...new Set(a.font)]); ok(!a.zoom.length, at + n + '：输入框 16 起（小了 iPhone 会放大整页）', a.zoom);
  };
  await tab('trans'); await see('转移'); await tap('[data-o]'); await tap('#nwPk'); await see('转移（文件、登录都展开）');
  await tap('#selSrc'); ok(await p.locator('.pop').evaluate(e => { const r = e.getBoundingClientRect(); return r.left >= 0 && r.right <= innerWidth && r.top >= 0 && r.bottom <= innerHeight; }), at + '下拉在屏幕里');
  await p.touchscreen.tap(8, 12); await p.waitForTimeout(400); ok(!(await p.locator('.pop').count()), at + '点别处能关掉下拉');
  await tab('conf'); await see('配置'); await tap('#addHead');
  for (const v of ['webdav', 'pikpak', 'dropbox']) { await tap('#addType [data-v=' + v + ']'); await see('配置（新建 ' + v + '）'); }
  await tap('#tuneHead'); await tap('#clsHead'); await tap('#remoteChips .trash[data-del]'); await see('配置（全展开、问删不删）');
  const cf = await p.locator('#remoteChips .confirm:not(.collapsed) button').evaluateAll(l => l.map(e => { const r = e.getBoundingClientRect(); return [r.y, r.width, r.height]; }));
  ok(cf.length === 2 && Math.abs(cf[0][0] - cf[1][0]) < 1 && Math.abs(cf[0][1] - cf[1][1]) < 1 && cf[0][2] >= 44, at + '删除确认：两个按钮并排、一样宽', cf);
  await tap('#remoteChips .rekey[data-n=dropbox]'); await p.waitForTimeout(900); await see('配置（重新授权）');
  await tab('dep'); for (const s of ['#deployHead', '#repairHead', '#maintHead']) await tap(s);
  await tap('#rnGo'); await tap('#rnListHead'); await tap('#ogGo'); await see('诊断（全展开、扫过目录）');
  // 说明气泡：每一个都量，正文不能比气泡长还漫出来
  const tips = await p.evaluate(async () => {
    const bad = []; let n = 0;
    for (const t of document.querySelectorAll('[data-tip]')) {
      const pg = t.closest('.tabpage'); if (!pg || !pg.classList.contains('on') || t.closest('[inert]') || !t.offsetWidth) continue;
      t.scrollIntoView({ block: 'center' }); t.click(); await new Promise(r => setTimeout(r, 260)); n++;
      const q = document.querySelector('.pop.tip'), r = q && q.getBoundingClientRect(), cs = q && getComputedStyle(q);
      if (!q || r.left < 0 || r.right > innerWidth || r.top < 0 || r.bottom > innerHeight || (q.scrollHeight > q.clientHeight + 1 && !/auto|scroll/.test(cs.overflowY))) bad.push(t.dataset.tip);
      t.click(); await new Promise(r => setTimeout(r, 170));
    }
    return { n, bad };
  });
  ok(tips.n > 5 && !tips.bad.length, at + '说明气泡装得下自己的字', tips);
  ok(!errs.length, at + '没有脚本错误', errs);
  await c.close();
}
await Promise.all([[402, 874], [466, 678], [360, 740]].map(size));

// ── 从面板自己开一个传输：流向图、曲线、操作胶囊都出来了再量 ──
async function running([W, H]) {
  const at = W + '×' + H + ' 正在传', c = await b.newContext({ viewport: { width: W, height: H }, hasTouch: true, isMobile: true }), p = await c.newPage();
  await p.goto(login()); await p.waitForSelector('[data-g]', { state: 'attached', timeout: 15000 }); await p.waitForTimeout(1500);
  await p.fill('#srcPath', 'auto'); await p.fill('#dstPath', 'auto'); await p.locator('#go').tap();
  await p.waitForFunction(() => /确认/.test(document.getElementById('go').textContent), null, { timeout: 15000 }); await p.locator('#go').tap();
  await p.waitForFunction(() => document.getElementById('totalCard').offsetHeight > 50, null, { timeout: 15000 }); await p.waitForTimeout(4000);
  /* [932] 画图用的颜色写在脚本里：当场切到深色也要重画，切回来还是原来那套 */
  const stops = () => p.evaluate(() => [...document.querySelectorAll('#skDefs stop')].map(s => s.getAttribute('stop-color')).join());
  const s0 = await stops(); await p.emulateMedia({ colorScheme: 'dark' }); await p.waitForTimeout(700); const s1 = await stops();
  const cr = await p.evaluate(contrast); ok(!Object.keys(cr.bad).length, at + '，深色：字都看得清', cr.bad);
  await p.emulateMedia({ colorScheme: 'light' }); await p.waitForTimeout(700);
  ok(s0 && s0 !== s1 && await stops() === s0, at + '：切深浅，流向图跟着重画');
  const a = await p.evaluate(audit);
  ok(!a.over.length, at + '：不横向溢出', a.over); ok(!a.small.length, at + '：每个能点的都有 44×44', a.small);
  const gap = await p.evaluate(() => document.getElementById('route').getBoundingClientRect().top - document.querySelector('#nowBox .card').getBoundingClientRect().bottom);
  ok(gap >= 12, at + '：路线不贴着上面的卡', gap);
  await c.close();
}
await Promise.all([[402, 874], [466, 678]].map(running)); reset();

const fetchPanel = q => worker.fetch(new Request(ORG + '/api/panel', { method: 'POST', headers: { ...q.headers(), cookie: CK }, body: q.postData() }), env);
// ── [932] 深色，和当场切换 ──
async function dark([W, H]) {
  const at = W + '×' + H + ' 深色 ', c = await b.newContext({ viewport: { width: W, height: H }, hasTouch: true, isMobile: true, colorScheme: 'dark' }), p = await c.newPage(), errs = [];
  p.on('pageerror', e => errs.push(e.message));
  await p.goto(login()); await p.waitForSelector('[data-g]', { state: 'attached', timeout: 15000 }); await p.waitForTimeout(1500);
  const tap = async s => { await p.locator(s).first().tap({ timeout: 5000 }); await p.waitForTimeout(600); };
  const see = async n => { const r = await p.evaluate(contrast); ok(r.n > 10 && !Object.keys(r.bad).length, at + n + '：字都看得清', r.bad); };
  const sheet = () => p.evaluate(() => { const g = (s, k) => getComputedStyle(document.querySelector(s))[k]; return [g('.ws .card', 'backgroundColor'), g('.ws .inp', 'backgroundColor'), g('body', 'color'), getComputedStyle(document.documentElement).colorScheme]; });
  await tap('[data-o]'); await see('转移'); await tap('#selSrc'); await see('下拉'); await p.touchscreen.tap(8, 12); await p.waitForTimeout(400);
  await tap('#tabs [data-t=conf]'); await tap('#addHead'); await tap('#addType [data-v=dropbox]'); await tap('#tuneHead'); await tap('#clsHead'); await tap('#remoteChips .trash[data-del]'); await see('配置（全展开、问删不删）');
  await tap('#remoteChips .rekey[data-n=dropbox]'); await see('重新授权');
  await tap('#tabs [data-t=dep]'); for (const s of ['#deployHead', '#repairHead', '#maintHead', '#rnGo', '#rnListHead', '#ogGo']) await tap(s); await see('诊断（代码块、改名列表）');
  ok((await p.locator('#rnRun').boundingBox()).height < 60, at + '「重命名」按钮不是一大块');
  await p.locator('[data-tip=depcheck]').scrollIntoViewIfNeeded(); await tap('[data-tip=depcheck]'); await see('说明气泡'); await p.touchscreen.tap(8, 12);
  const d = await sheet(); await p.emulateMedia({ colorScheme: 'light' }); await p.waitForTimeout(600); const l = await sheet();
  ok(l[0] === 'rgb(255, 255, 255)' && l[1] === 'rgb(255, 255, 255)' && d[0] !== l[0] && d[1] !== l[1] && d[2] !== l[2] && d[3] === 'light dark', at + '系统一换，当场跟着换；浅色还是白的', { d, l });
  ok(!errs.length, at + '没有脚本错误', errs); await c.close();
}
await Promise.all([[402, 874], [466, 678]].map(dark)); reset();

// ── 三件常做的事，数点几下 ──
const c = await b.newContext({ viewport: { width: 402, height: 874 }, hasTouch: true, isMobile: true }), p = await c.newPage();
let taps = 0; const tap = async s => { taps++; await p.locator(s).first().tap({ timeout: 5000 }); await p.waitForTimeout(500); };
const lands = s => p.waitForFunction(s, null, { timeout: 15000 }).then(() => true, () => false);
await p.goto(login()); await p.waitForSelector('[data-g]', { timeout: 15000 });
const CK = (await c.cookies()).map(x => x.name + '=' + x.value).join('; ');
ok(await p.evaluate(() => { const r = document.querySelector('[data-g]').getBoundingClientRect(); return r.top > 0 && r.bottom < innerHeight; }), '一打开就看得见在传什么，不用点');
await tap('[data-g]'); await tap('[data-g]');
ok(await lands(() => document.querySelectorAll('[data-g]').length === 1) && taps === 2, '停一个：点两下（第二下是确认）', taps);
taps = 0; await tap('#nwAll'); await tap('#nwAll');
ok(await lands(() => !document.querySelectorAll('[data-g]').length) && taps === 2 && Object.values(JOBS).every(j => j.fin), '全部停止：点两下', taps);
const addDbx = async () => {
  await p.fill('#dCid', 'key'); await p.fill('#dCsec', 'secret'); await p.fill('#dCode', 'code');
  ok(await p.locator('#dLink').isVisible(), '填了 App Key 就给出授权页'); await tap('#dAdd');
  await lands(() => /测试通过/.test(document.getElementById('dMsg').textContent) || !document.getElementById('eToast').hidden); await p.waitForTimeout(900);
  return p.evaluate(() => { const e = document.getElementById('dMsg'), r = e.getBoundingClientRect(), d = document.getElementById('tabs').getBoundingClientRect(); return { t: e.textContent, seen: r.top > 60 && r.bottom <= d.top }; });
};
taps = 0; await tap('#tabs [data-t=conf]'); await tap('#addHead'); await tap('#addType [data-v=dropbox]');
let m = await addDbx();
ok(/创建成功（dropbox4:）.*测试通过/.test(m.t) && m.seen && taps === 4, '新的 Dropbox 授权：建完当场测，结果看得见（点 4 下，填 3 格）', { m, taps });
REM = REM.filter(x => x !== 'dropbox4'); await p.reload(); await p.waitForTimeout(2500); badDbx = true;
await tap('#tabs [data-t=conf]'); await tap('#addHead'); await tap('#addType [data-v=dropbox]'); m = await addDbx();
const et = await p.locator('#eToast').innerText();                 // 出错统一弹在坞上面
ok(/授权已过期/.test(et) && !/测试通过/.test(m.t) && await p.locator('#eToast').isVisible(), '授权不能用：当场说授权不行', { et, m });
await tap('#etClose'); ok(!(await p.locator('#eToast').isVisible()), '提示关得掉');
// ── [932] 给已有的 Dropbox 重新授权 ──
reset(); badDbx = false; CF.dropbox = { type: 'dropbox', client_id: 'cid', client_secret: 'sec', token: 'OLD', chunk_size: '96Mi' };
const said = re => p.waitForFunction(x => new RegExp(x).test(document.getElementById('reMsg').textContent), re, { timeout: 25000 }).then(() => true, () => false);
await p.goto(login()); await p.waitForTimeout(2500); await tap('#tabs [data-t=conf]');
ok(await p.locator('.rekey:visible').count() === 2, '只有能换的 Dropbox 有「重新授权」（锁住的、别的类型没有）');
taps = 0; await tap('.rekey[data-n=dropbox]'); await p.locator('#reLink').waitFor({ timeout: 8000 });
ok(/client_id=cid&/.test(await p.locator('#reLink').getAttribute('href')) && !(await p.locator('#reApp').isVisible()), '授权页直接给出来，App Key / Secret 不用再填');
await p.fill('#reCode', 'code'); await tap('#reGo');
ok(await said('正在用 dropbox') && CF.dropbox.token === 'OLD' && await p.locator('#reStop').isVisible() && await p.locator('#reWait').isVisible(), '有作业在用：先不换，两个选择');
await tap('#reStop'); ok(await said('换好了') && CF.dropbox.token !== 'OLD' && CF.dropbox.chunk_size === '96Mi' && taps === 3, '停掉再换：换好了（点 3 下，填 1 格）', { taps, m: await p.locator('#reMsg').textContent() });
ok(!REM.some(x => /cuven-dbx/.test(x)), '临时的不留'); ok(!/cuven-dbx/.test(await p.locator('#remoteChips').innerText()), '列表里看不到临时的');
CF.dropbox.token = 'OLD'; JOBS = {}; await tap('.rekey[data-n=dropbox]'); await p.waitForTimeout(600); await p.fill('#reCode', 'code');
let cutN = 0; await p.route('**/api/panel', async rt => {                  // 交上去了、回包没回来：手机断网
  if (/"code"/.test(rt.request().postData() || '')) { cutN++; fetchPanel(rt.request()); return rt.abort('internetdisconnected'); } return rt.continue(); });
await tap('#reGo'); ok(await said('换好了') && CF.dropbox.token !== 'OLD' && cutN === 1, '交授权码的时候断了网：服务器做完，页面自己接上，码不重复交', { cutN, m: await p.locator('#reMsg').textContent() });
ok(await p.evaluate(() => [...document.querySelectorAll('input[type=text]')].every(e => e.getAttribute('autocapitalize') === 'off')), '输入框不自动大写');
await b.close(); srv.close();
console.log(fail ? `✗ 面板手机版面 ${pass} 项通过，${fail} 项失败` : `✓ 面板手机版面 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
