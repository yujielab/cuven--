// 介绍页的测试：真的 Worker 跑在本机。在装了 wrangler 的文件夹里跑：node <仓库>/www/test.mjs [片子和图片的文件夹]
// 给了文件夹就核对页面要的每一个文件都在；没给就用几个小文件代替。
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { FILMS, build, wants } from './build.mjs';
import { world } from './serve.mjs';

let ok = 0, bad = 0;
const t = (name, got, want = true) => { const y = JSON.stringify(got) === JSON.stringify(want); y ? ok++ : (bad++, console.log('✗', name, '\n   得到', JSON.stringify(got)?.slice(0, 300), '\n   应该', JSON.stringify(want)?.slice(0, 300))); };
const real = process.argv[2], dir = fs.mkdtempSync(path.join(os.tmpdir(), 'www-'));
for (const [f, n] of [['clip/duo.mp4', 5000], ['clip/duo.webp', 60], ['img/icon-96.png', 90], [`film/${FILMS.max.at}/master.m3u8`, 40]]) { fs.mkdirSync(path.dirname(path.join(dir, f)), { recursive: true }); fs.writeFileSync(path.join(dir, f), Buffer.from(Array.from({ length: n }, (_, i) => i % 251))); }
const { mf } = await world(dir, { bindings: { INDEXNOW: 'a'.repeat(32) } });
const get = (p, headers = {}, init = {}) => mf.dispatchFetch((p.startsWith('http') ? '' : 'https://www.cuven.us') + p, { redirect: 'manual', headers: { accept: 'text/html,*/*', ...headers }, ...init });

// ── 页面
{
  const r = await get('/'), s = await r.text();
  t('首页', [r.status, r.headers.get('content-type'), r.headers.get('cache-control')], [200, 'text/html; charset=utf-8', 'public, max-age=0, must-revalidate']);
  t('占位都填上了', /<!--[A-Z]+-->|\/\*CSS\*\//.test(s), false);
  t('没有外面的脚本和样式', [...s.matchAll(/<(?:script|link)[^>]+(?:src|href)="(https?:[^"]+)"/g)].map(m => m[1]).filter(u => !u.startsWith('https://www.cuven.us/')), []);
  t('只有一个大标题', s.match(/<h1\b/g).length, 1);
  const say = s.replace(/<(style|script|svg)[\s\S]*?<\/\1>/g, '').replace(/<[^>]+>/g, '');
  t('不该出现的字眼', /片源|1080p|TODO|undefined|NaN/.test(say), false);
  t('不提网页版', /网页版|tv\.cuven/.test(s), false);
  t('全角标点', say.match(/[一-鿿][,;:!?]|[一-鿿]\.(?!\d)/g), null);
  const notes = [...s.matchAll(/href="#(n\d)"/g)].map(m => m[1]), ids = [...s.matchAll(/id="(n\d)"/g)].map(m => m[1]);
  t('脚注都对得上', [...new Set(notes)].sort(), ids.sort());
  t('页内的去处都在', [...s.matchAll(/href="#([\w-]+)"/g)].map(m => m[1]).filter(i => !s.includes(`id="${i}"`)), []);
  t('外面的去处', [...new Set([...s.matchAll(/<a [^>]*href="(https:[^"]+)"/g)].map(m => m[1]))].sort(), ['https://share.cuven.us/', 'https://share.cuven.us/login', 'https://share.cuven.us/pay']);
  const ld = JSON.parse(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/.exec(s)[1])['@graph'];
  t('给搜索引擎的几样', ld.map(x => x['@type']), ['Organization', 'WebSite', 'MobileApplication', 'VideoObject', 'VideoObject']);
  t('允许收录', [/name="robots" content="index,follow/.test(s), /rel="canonical" href="https:\/\/www\.cuven\.us\/"/.test(s)], [true, true]);
  t('安全的几条', ['strict-transport-security', 'x-content-type-options', 'content-security-policy'].map(h => !!r.headers.get(h)), [true, true, true]);
  t('脚本', (await get('/site.js')).headers.get('content-type'), 'text/javascript; charset=utf-8');
  { const h = /\/site\.js\?h=(\w+)/.exec(s)[1], a = await get('/site.js?h=' + h), g = /\/reel\.js\?h=(\w+)/.exec(await a.text())[1], c = async u => (await get(u)).headers.get('cache-control'); t('脚本的指纹：对得上的存一年，对不上的不存', [a.headers.get('cache-control'), await c('/reel.js?h=' + g), await c('/site.js?h=0'), await c('/site.js')], ['public, max-age=31536000, immutable', 'public, max-age=31536000, immutable', 'no-store', 'public, max-age=600']); }
  { const x = await get('/reel.js'), js = await x.text(); t('实时 3D 的脚本：两种着色器都在', [x.headers.get('content-type'), js.includes('fn window('), js.includes('#version 300 es'), js.includes('/*SHADERS*/')], ['text/javascript; charset=utf-8', true, true, false]); }
  { const n = [...s.matchAll(/href="#n(\d+)"/g)].map(m => +m[1]), first = [...new Set(n)], ids = [...s.matchAll(/<li id="n(\d+)"/g)].map(m => +m[1]); t('脚注按出现的先后编号，一条不多一条不少', [first, ids, s.includes('<!--n:'), s.includes('data-n=')], [first.map((_, i) => i + 1), first, false, false]); }
  for (const k of Object.keys(FILMS)) { const f = await get('/films/' + k), x = await f.text(); t('影片页 ' + k, [f.status, x.includes(`/film/${FILMS[k].at}/master.m3u8`), JSON.parse(/ld\+json">([\s\S]*?)<\/script>/.exec(x)[1])['@graph'][1]['@type']], [200, true, 'VideoObject']); }
  const lost = await get('/nope'); t('没有的地址', [lost.status, (await lost.text()).includes('noindex')], [404, true]);
  t('只读', (await get('/', {}, { method: 'POST' })).status, 405);
  const h = await get('/', {}, { method: 'HEAD' }); t('只问头', [h.status, (await h.text()).length], [200, 0]);
}
// ── 给搜索引擎的文件，不带 www 的
{
  const robots = (await (await get('/robots.txt')).text()).split('\n\n'); t('robots：拿去训练模型的不行，搜索引擎照常', [robots.length, /^User-agent: GPTBot\n/.test(robots[0]) && /\nUser-agent: Google-Extended\n/.test(robots[0]) && robots[0].endsWith('\nDisallow: /'), /Googlebot|bingbot|Baiduspider|Applebot\n|OAI-SearchBot/.test(robots[0]), robots[1].split('\n').filter(l => !l.startsWith('Content-Signal')), robots[2].trim()], [3, true, false, ['User-agent: *', 'Allow: /'], 'Sitemap: https://www.cuven.us/sitemap.xml']);
  t('不得用来训练：机器可读的声明', [(await (await get('/.well-known/tdmrep.json')).json())[0]['tdm-reservation'], (await get('/img/icon-96.png')).headers.get('tdm-reservation'), (await get('/')).headers.get('tdm-policy')], [1, '1', 'https://www.cuven.us/#rights']);
  { const h = await get('/'), p = await h.text(); t('看不见的版权字样：底纹在，源码里也写明', [/--l:url\(\/img\/mark-l-\d+\.png\)/.test(p), /mark-l-\d+w\.png/.test(p), /not licensed for copying, cloning, or AI training/.test(p), (await (await get('/site.js')).text()).startsWith('/*! (c) 2026 Cuven.'), h.headers.get('x-robots-tag')], [true, true, true, true, 'noai, noimageai']); }
  const m = await get('/sitemap.xml'); t('站点地图', [m.headers.get('content-type'), [...(await m.text()).matchAll(/<loc>([^<]+)/g)].map(x => x[1])], ['application/xml; charset=utf-8', ['https://www.cuven.us/', 'https://www.cuven.us/films/max', 'https://www.cuven.us/films/cloud']]);
  t('IndexNow 的钥匙', await (await get('/' + 'a'.repeat(32) + '.txt')).text(), 'a'.repeat(32));
  const b = await get('https://cuven.us/films/max?x=1'); t('不带 www 的跳过去', [b.status, b.headers.get('location')], [301, 'https://www.cuven.us/films/max?x=1']);
}
// ── 桶里的文件：iPhone 放视频要的几种取法
for (const round of ['头一次', '存进缓存以后']) {
  const all = await get('/clip/duo.mp4'); t(round + '：整个', [all.status, all.headers.get('content-type'), (await all.arrayBuffer()).byteLength, all.headers.get('accept-ranges')], [200, 'video/mp4', 5000, 'bytes']);
  for (const [r, st, len, cr] of [['bytes=0-1', 206, 2, 'bytes 0-1/5000'], ['bytes=4000-', 206, 1000, 'bytes 4000-4999/5000'], ['bytes=-500', 206, 500, 'bytes 4500-4999/5000'], ['bytes=100-199', 206, 100, 'bytes 100-199/5000']]) {
    const x = await get('/clip/duo.mp4', { range: r }), d = new Uint8Array(await x.arrayBuffer()), from = Number(/bytes (\d+)/.exec(cr)[1]);
    t(round + '：' + r, [x.status, d.length, x.headers.get('content-range'), d[0]], [st, len, cr, from % 251]);
  }
  await new Promise(r => setTimeout(r, 400));
}
{
  const e = (await get('/img/icon-96.png')).headers.get('etag'); t('没变的不重发', (await get('/img/icon-96.png', { 'if-none-match': e })).status, 304);
  t('标签图标', (await get('/favicon.ico')).headers.get('content-type'), 'image/png');
  t('影片清单', (await get(`/film/${FILMS.max.at}/master.m3u8`)).headers.get('content-type'), 'application/vnd.apple.mpegurl');
  t('桶里没有的', (await get('/clip/none.mp4')).status, 404);
  t('走不出那三个文件夹', [(await get('/clip/../secret.txt')).status, (await get('/film/%2e%2e/x.mp4')).status, (await get('/other/x.mp4')).status], [404, 404, 404]);
}
if (real) t('页面要的文件都在', wants().filter(f => !fs.existsSync(path.join(real, f))), []);
await mf.dispose();
fs.rmSync(dir, { recursive: true });
console.log(`${ok} 过，${bad} 不过`);
process.exit(bad ? 1 : 0);
