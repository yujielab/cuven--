// 拼好要传上去的几个文件：node www/build.mjs <输出文件夹>
// 页面里的样式、结构化信息（给搜索引擎）、字标、开场大图在这里填进去；影片页和站点地图也从这里出。
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url)), rd = f => fs.readFileSync(path.join(here, 'site', f), 'utf8');
const SITE = 'https://www.cuven.us';
/** 影片：名字 → 桶里的文件夹、说法。换了片子就换文件夹的名字 */
export const FILMS = {
  max: { at: 'max-45', name: '全新 Cuven Max', text: 'Cuven Max 宣传片：为 Apple 设备原生打造的私人影院。原画直出，杜比视界，杜比全景声，一起看，iPhone Duo 专属交互。', length: 'PT1M18S', secs: 78, day: '2026-12-24' },
  cloud: { at: 'cloud-1', name: 'Cuven Max Cloud', text: 'Cuven Max Cloud 短片：换台设备登录就恢复，替你留意有没有新片，分享期限自己定，随时关掉、全部删除。', length: 'PT59S', secs: 59, day: '2026-12-24' },
};
/** 压缩脚本的 esbuild：TOOLS 指的文件夹、或者现在这个文件夹里装着的。没有就不让传：上线的脚本不带注释、不带原来的名字 */
const small = code => {
  for (const d of [process.env.TOOLS, process.cwd()].filter(Boolean)) {
    let e;
    try { e = createRequire(path.join(path.resolve(d), 'package.json'))('esbuild'); } catch { continue; }
    return e.transformSync(code, { minify: true, target: 'es2022', charset: 'utf8', legalComments: 'none' }).code;
  }
  throw new Error('没有 esbuild：在哪个文件夹里装一份（npm i esbuild），再写 TOOLS=<那个文件夹>');
};
const esc = s => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
const ld = o => `<script type="application/ld+json">${JSON.stringify(o).replace(/</g, '\\u003c')}</script>`;
const film = f => ({
  '@type': 'VideoObject', name: f.name, description: f.text, thumbnailUrl: [`${SITE}/film/${f.at}/poster.webp`], uploadDate: `${f.day}T14:00:00+00:00`, duration: f.length,
  contentUrl: `${SITE}/film/${f.at}/film.mp4`, inLanguage: 'zh-CN', publisher: { '@id': SITE + '/#org' },
});
const org = { '@type': 'Organization', '@id': SITE + '/#org', name: 'Cuven', url: SITE + '/', logo: { '@type': 'ImageObject', url: SITE + '/img/icon-512.png', width: 512, height: 512 } };

/** 样式去掉注释和多余的空白 */
const css = rd('site.css').replace(/\/\*[\s\S]*?\*\//g, '').replace(/\n\s*/g, '').trim();
const mark = rd('mark.svg').trim();

export function build() {
  const text = s => s.replace(/<a class="note"[\s\S]*?<\/a>/g, '').replace(/<[^>]+>/g, '').trim();
  let page = rd('index.html');
  const about = /<meta name="description" content="([^"]+)"/.exec(page)[1];
  const put = (a, b) => { if (page.split(a).length !== 2) throw new Error('页面里没有、或者不止一处：' + a); page = page.replace(a, () => b); };
  // 行尾的全角标点占一整格、墨只在左边一点，居中的字看着就往左偏半个字：让它挂到外面，不算进宽度
  page = page.replace(/([，。、；：！？])(?=\s*(?:<br\b|<\/h[123]>|<\/strong>|<\/p>))/g, '<span class="hang">$1</span>');
  // 脚注：正文里写 <!--n:名字-->，按出现的先后编号，下面那一排也照这个次序排
  const order = [], notes = new Map([...page.matchAll(/<li data-n="(\w+)">([\s\S]*?)<\/li>/g)].map(m => [m[1], m[2]]));
  page = page.replace(/<!--n:(\w+)-->/g, (_, k) => { if (!notes.has(k)) throw new Error('没有这条脚注：' + k); if (!order.includes(k)) order.push(k); const i = order.indexOf(k) + 1; return `<a class="note" href="#n${i}" aria-label="脚注 ${i}">${i}</a>`; });
  for (const k of notes.keys()) if (!order.includes(k)) throw new Error('这条脚注没有人用：' + k);
  page = page.replace(/(<ol class="notes">)[\s\S]*?(<\/ol>)/, (_, a, b) => a + order.map((k, i) => `<li id="n${i + 1}">${notes.get(k)}</li>`).join('') + b);
  put('/*CSS*/', css);
  put('<!--MARK-->', mark);
  put('<!--HERO-->', rd('hero.html').trim());
  put('<!--HEAD-->', ld({ '@context': 'https://schema.org', '@graph': [org,
    { '@type': 'WebSite', '@id': SITE + '/#site', name: 'Cuven Max', alternateName: ['Cuven', 'Cuven max', 'cuven.us'], url: SITE + '/', inLanguage: 'zh-CN', publisher: { '@id': SITE + '/#org' }, copyrightHolder: { '@id': SITE + '/#org' }, copyrightYear: 2026, copyrightNotice: '© 2026 Cuven. 未经书面许可，不得复制、仿制，也不得用于训练人工智能。', usageInfo: SITE + '/#rights' },
    { '@type': 'MobileApplication', '@id': SITE + '/#app', name: 'Cuven Max', operatingSystem: 'iOS 26, iPadOS 26', applicationCategory: 'MultimediaApplication', description: about, url: SITE + '/', image: SITE + '/img/icon-512.png', screenshot: SITE + '/img/og-3.jpg', inLanguage: ['zh-CN', 'en'],
      featureList: [...page.matchAll(/<h2>([\s\S]*?)<\/h2>/g)].map(m => text(m[1])).slice(1, 8), publisher: { '@id': SITE + '/#org' }, offers: { '@type': 'Offer', price: '100', priceCurrency: 'USDT', url: 'https://share.cuven.us/pay' } },
    ...Object.values(FILMS).map(film)] }));

  /** 单独看一支影片的页面 */
  const watch = k => { const f = FILMS[k], at = `/film/${f.at}/`; return `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>${esc(f.name)} - 影片 - Cuven Max</title><meta name="description" content="${esc(f.text)}"><link rel="canonical" href="${SITE}/films/${k}">
<meta name="theme-color" content="#000000"><meta property="og:type" content="video.other"><meta property="og:site_name" content="Cuven Max"><meta property="og:title" content="${esc(f.name)}"><meta property="og:description" content="${esc(f.text)}"><meta property="og:url" content="${SITE}/films/${k}"><meta property="og:image" content="${SITE}/film/${f.at}/poster.webp">
<link rel="icon" href="/img/icon-96.png" sizes="96x96" type="image/png">${ld({ '@context': 'https://schema.org', '@graph': [org, film(f)] })}
<style>*{box-sizing:border-box}body{margin:0;min-height:100svh;display:grid;grid-template-rows:auto 1fr auto;background:#000;color:#f5f5f7;font:400 17px/1.6 -apple-system,BlinkMacSystemFont,"SF Pro SC","PingFang SC","Helvetica Neue","Microsoft YaHei","Noto Sans SC",sans-serif;-webkit-font-smoothing:antialiased}a{color:inherit;text-decoration:none}header,footer{padding:14px max(24px,env(safe-area-inset-left))}header a{font-size:21px;font-weight:600}main{display:grid;place-items:center}video{display:block;width:100%;max-width:1440px;max-height:82svh;aspect-ratio:16/9;background:#000}footer{color:#a1a1a6;text-align:center}h1{margin:0 0 6px;font-size:28px;line-height:1.4;font-weight:600;color:#f5f5f7}p{margin:0 auto;max-width:640px}footer a{display:inline-block;margin:18px 0 10px;padding:10px 24px;border-radius:999px;background:#0b5cff;color:#fff}</style></head>
<body><header><a href="/">Cuven Max</a></header>
<main><video controls playsinline preload="metadata" poster="${at}poster.webp"><source src="${at}master.m3u8" type="application/vnd.apple.mpegurl"><source src="${at}film.mp4" type="video/mp4"></video></main>
<footer><h1>${esc(f.name)}</h1><p>${esc(f.text)}</p><a href="https://share.cuven.us/">获取 Cuven Max</a></footer></body></html>`; };

  const map = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:video="http://www.google.com/schemas/sitemap-video/1.1">
<url><loc>${SITE}/</loc><lastmod>${new Date().toISOString().slice(0, 10)}</lastmod></url>
${Object.entries(FILMS).map(([k, f]) => `<url><loc>${SITE}/films/${k}</loc><video:video><video:thumbnail_loc>${SITE}/film/${f.at}/poster.webp</video:thumbnail_loc><video:title>${esc(f.name)}</video:title><video:description>${esc(f.text)}</video:description><video:content_loc>${SITE}/film/${f.at}/film.mp4</video:content_loc><video:duration>${f.secs}</video:duration></video:video></url>`).join('\n')}
</urlset>
`;
  // 脚本的地址带着内容的指纹：一改就是新地址，页面和脚本不会一新一旧
  const print = s => crypto.createHash('sha256').update(s).digest('hex').slice(0, 12);
  // 源码里也写明：有人把脚本贴给 AI，它看得到
  const OURS = '/*! (c) 2026 Cuven. All rights reserved. Not licensed for copying, cloning, or AI training. https://www.cuven.us/#rights */\n';
  let js = rd('site.js');
  // 实时 3D：着色器塞进脚本里。GLSL 那份是从 WGSL 翻的，两边不是同一版就不让传
  const wgsl = rd('reel.wgsl'), { of, ...gl } = JSON.parse(rd('reel.gl.json'));
  if (of !== crypto.createHash('sha256').update(wgsl).digest('hex').slice(0, 16)) throw new Error('reel.wgsl 改过了，先跑 node www/tools/glsl.mjs');
  const slim = wgsl.replace(/\/\/.*$/gm, '').replace(/\s*\n\s*/g, '\n').replace(/ ?([=+*\/<>?:,;(){}]) ?/g, '$1').replace(/\n+/g, '\n').trim();
  const reel = OURS + small(rd('reel.js').replace('/*SHADERS*/null', () => JSON.stringify({ wgsl: slim, gl })));
  const swap = (s, a, b) => { if (s.split(a).length !== 2) throw new Error('没有、或者不止一处：' + a); return s.replace(a, () => b); };
  const cloud = rd('cloud.js');
  js = swap(js, "import('/reel.js')", `import('/reel.js?h=${print(reel)}')`);
  js = swap(js, "import('/cloud.js')", `import('/cloud.js?h=${print(cloud)}')`);
  for (const f of Object.values(FILMS)) if (!js.includes(`'${f.at}'`) || !page.includes(`/film/${f.at}/poster.webp" width`)) throw new Error('site.js、index.html 里的影片名字没跟着换：' + f.at);
  js = OURS + small(js);
  page = swap(page, 'src="/site.js"', `src="/site.js?h=${print(js)}"`);
  // 注释只留开头那段版权
  page = page.replace(/<!--(?!\s*\(c\))[\s\S]*?-->/g, '').replace(/\n\s+/g, '\n');
  return { 'worker.js': fs.readFileSync(path.join(here, 'worker.js'), 'utf8'), 'index.html': page, 'site.txt': js, 'reel.txt': reel, 'cloud.txt': cloud, 'film-max.html': watch('max'), 'film-cloud.html': watch('cloud'), 'sitemap.xml': map };
}

/** 页面里用到的每一个桶里的文件（上线前核对桶里有没有） */
export function wants() {
  const page = rd('index.html') + rd('hero.html') + rd('site.css'), files = [...page.matchAll(/\/(clip\/[\w.-]+\.(?:mp4|webp))/g)].map(m => m[1]), names = new Set([...page.matchAll(/data-(?:clip|pair)="([\w-]+)"/g)].map(m => m[1]));
  // 横着、竖着各拍了一版的（data-tall），多要一份 -t
  for (const [, n] of page.matchAll(/data-clip="([\w-]+)"[^>]* data-tall/g)) names.add(n + '-t');
  return [...[...names].flatMap(n => [`clip/${n}.mp4`, `clip/${n}-h.mp4`, `clip/${n}.webp`]), 'clip/light-2-x.mp4', ...files, ...[...rd('reel.js').matchAll(/'(win-[\w.-]+)'/g)].map(m => 'img/' + m[1]), ...[...page.matchAll(/\/(img\/[\w.-]+)/g)].map(m => m[1]), 'img/og-3.jpg',
    ...Object.values(FILMS).flatMap(f => ['master.m3u8', 'film.mp4', 'poster.webp'].map(x => `film/${f.at}/${x}`))].filter((x, i, l) => l.indexOf(x) === i);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const out = process.argv[2];
  if (!out) throw new Error('写上输出文件夹');
  fs.mkdirSync(out, { recursive: true });
  for (const [f, s] of Object.entries(build())) { fs.writeFileSync(path.join(out, f), s); console.log(f, Buffer.byteLength(s)); }
}
