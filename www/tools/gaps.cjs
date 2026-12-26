// 量一整页从上到下每两样东西之间空多少：字按墨迹算（行高里多出来的不算字），一行一处，一列一种屏幕。
// 先开着 serve.mjs，再 node www/tools/gaps.cjs [网址]（要 playwright）。同一类的空隙，一种屏幕上只该有一个数，都是 site.css 开头那几档
const { chromium } = require('playwright');
const SIZES = [['电脑', 1440, 900], ['小电脑', 1280, 720], ['iPad横', 1180, 820], ['Duo展横', 951, 543], ['iPad竖', 820, 1180], ['Duo展竖', 669, 825], ['Duo折横', 594, 368], ['手机', 393, 852], ['Duo折竖', 382, 580]];
(async () => {
  const url = process.argv[2] ?? 'http://127.0.0.1:8790/', b = await chromium.launch({ args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist'] }), rows = new Map();
  await Promise.all(SIZES.map(async ([name, w, h], c) => {
    const m = w < 1100, p = await (await b.newContext({ viewport: { width: w, height: h }, isMobile: m, hasTouch: m, locale: 'zh-CN' })).newPage();
    await p.addInitScript(() => Object.defineProperty(navigator, 'gpu', { value: undefined }));
    await p.goto(url, { waitUntil: 'load' });
    await p.addStyleTag({ content: '.js .rise>*{opacity:1!important;transform:none!important;transition:none!important}.title{animation:none!important;transform:none!important}' });
    await p.waitForTimeout(500);
    const r = await p.evaluate(() => {
      const seen = e => { const q = e.getBoundingClientRect(), s = getComputedStyle(e); return q.width > 1 && q.height > 1 && s.display !== 'none' && s.visibility !== 'hidden'; };
      /** 一块字：最上面一行、最下面一行的墨迹 */
      const ink = e => {
        const fs = parseFloat(getComputedStyle(e).fontSize), l = [], walk = document.createTreeWalker(e, NodeFilter.SHOW_TEXT);
        for (let t; (t = walk.nextNode());) { if (!t.data.trim() || t.parentElement.closest('.note,[hidden],.by-hand,.by-mouse') && !seen(t.parentElement)) continue; const g = document.createRange(); g.selectNodeContents(t); const f = parseFloat(getComputedStyle(t.parentElement).fontSize); if (t.parentElement.closest('.note')) continue; for (const q of g.getClientRects()) if (q.width > 1) l.push({ mid: (q.top + q.bottom) / 2, f }); }
        if (!l.length) return null; const a = l.reduce((x, y) => (y.mid < x.mid ? y : x)), z = l.reduce((x, y) => (y.mid > x.mid ? y : x));
        return { top: a.mid - a.f * .46 + scrollY, bottom: z.mid + z.f * .46 + scrollY, fs };
      };
      const box = e => { const q = e.getBoundingClientRect(); return { top: q.top + scrollY, bottom: q.bottom + scrollY }; };
      const TEXT = 'h1,h2,h3,p,figcaption,.lead,.eyebrow', out = [];
      const of = e => ((e.matches(TEXT) || e.matches('strong,b,li span')) && !e.matches('.title-go,.door-go') ? ink(e) : box(e));
      /** 一串东西，一个接一个量 */
      const run = (where, list) => { const l = list.filter(x => x && x[1] && seen(x[1])).map(([n, e, side]) => ({ n, at: side ? { top: box(e)[side], bottom: box(e)[side] } : of(e) })).filter(x => x.at); for (let i = 1; i < l.length; i++) out.push([where, `${l[i - 1].n} → ${l[i].n}`, Math.round(l[i].at.top - l[i - 1].at.bottom)]); };
      const $ = (s, r = document) => r.querySelector(s), ch = [...document.querySelectorAll('.chapter')], phone = innerWidth <= 734;
      ch.forEach((s, i) => {
        const g = $('.gallery', s), t = [['小标题', $('.eyebrow', s)], ['大标题', $('.title h2', s)], ['看影片', $('.title-go a', s)]], next = ch[i + 1]?.querySelector('.portal') ?? document.querySelector('.tech');
        run('章 ' + $('.eyebrow', s).textContent, [phone && ['章顶', $('.portal', s), 'top'], ...t, phone && ['大画面', $('.stage', s)]]);
        run('章 ' + $('.eyebrow', s).textContent, [['大画面', phone ? $('.stage', s) : $('.portal', s), 'bottom'], ['正文', $('.copy p', s)], ['细节标题', $('.head h2', s)], ['卡片', $('.shot', g)], ['卡片下的字', $('figcaption', g)], ['箭头', $('.paddles', g)], ['下一章', next, 'top']]);
      });
      const T = $('.tech'), side = [...document.querySelectorAll('.tech-side')];
      run('技术', [['章顶', T, 'top'], ['小标题', $('.eyebrow', T)], ['大标题', $('.tech-head h2')], ['导语', $('.tech-head .lead')], ['亮度片', $('.tech-wide')], ['小标', $('.tech-mid h3')], ['正文', $('.tech-mid p')], ['杜比全景声', side[0]], ['点下去', side[1]], ['3D', $('.gl .reel')], ['两段', $('.tech-two h3')], ['两段正文', $('.tech-two p')]]); run('技术', [['两段最后', [...document.querySelectorAll('.tech-two p')].at(-1)], ['连这一页', $('.gl .made h3')], ['连这一页正文', $('.gl .made p')], ['三个数', $('.stats')], ['章底', T, 'bottom']]);
      if (phone) for (const s of side) run('技术 手机竖排', [['画面', $('.tech-art', s)], ['小标', $('h3', s)], ['正文', $('p', s)]]);
      const V = $('.values'), P = $('.price'), gv = $('.gallery', V), why = [...document.querySelectorAll('.why>li')];
      run('隐私', [['章顶', V, 'top'], ['小标题', $('.eyebrow', V)], ['大标题', $('h2', V)], ['导语', $('.lead', V)], ['卡片', $('.shot', gv)], ['卡片下的字', $('figcaption', gv)], ['箭头', $('.paddles', gv)], ['价格小标题', $('.eyebrow', P)]]);
      run('价格', [['小标题', $('.eyebrow', P)], ['大标题', $('h2', P)], ['导语', $('.lead', P)], ['格子', why[0]]]);
      run('价格', [['格子', why.at(-1)], ['最后一句', $('.why-end')], ['去处', $('.door.get')], ['两支片子', $('.door.films')], ['页脚', $('.foot')]]);
      const bk = $('.why .back'); run('退款卡', [['卡顶', bk, 'top'], ['标题', $('strong', bk)], ['一段', $('p', bk)], ['敢这么说', $('.dare', bk)], ['六条', bk.querySelector(':scope>ul b')], ['六条的话', bk.querySelector(':scope>ul span')]]); run('退款卡', [['最后一条', [...bk.querySelectorAll(':scope>ul span')].at(-1)], ['卡底', bk, 'bottom']]);
      const G = $('.door.get'), F = $('.door.films'); run('获取', [['卡顶', G, 'top'], ['标题', $('h2', G)], ['一段', $('p', G)], ['地区', $('.door-note', G)], ['按钮', $('.door-go', G)], phone ? ['图标', $('img', G)] : null, ['卡底', G, 'bottom']]);
      run('两支片子', [['卡顶', F, 'top'], ['标题', $('h2', F)], ['一句', $('p', F)], ['封面', $('img', F)], ['片名', $('li span', F)]]); run('两支片子', [['最后一个片名', [...F.querySelectorAll('li span')].at(-1)], ['卡底', F, 'bottom']]);
      run('开场', [['字标', $('.intro .mark')], ['一句', $('.intro p')], phone ? ['按钮', $('.intro-go')] : null, ['屏底', $('.pin'), 'bottom']]);
      return out;
    });
    const n = new Map(); for (const [a, k, v] of r) { let key = a + ' ｜ ' + k; const t = (n.get(key) ?? 0) + 1; n.set(key, t); if (t > 1) key += ' ' + t; if (!rows.has(key)) rows.set(key, Array(SIZES.length).fill('')); rows.get(key)[c] = v; }
    await p.close();
  }));
  const pad = (s, n) => { s = String(s); let w = 0; for (const ch of s) w += ch.charCodeAt(0) > 255 ? 2 : 1; return s + ' '.repeat(Math.max(1, n - w)); };
  console.log(pad('', 52) + SIZES.map(s => pad(s[0], 9)).join('')); for (const [k, v] of rows) console.log(pad(k, 52) + v.map(x => pad(x, 9)).join(''));
  await b.close();
})();
