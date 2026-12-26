// www.cuven.us：Cuven Max 的介绍页。页面、脚本打包在这个 Worker 里；片子和图片在 R2 桶 cuven-www（绑定 MEDIA）。
//   /                 介绍页
//   /films/<名字>      单独看一支影片（没有脚本时的去处，也让搜索引擎认得出这是影片）
//   /film/… /clip/… /img/…   桶里的文件：名字带版本，存一年；支持 Range（iPhone 放视频一定要）
//   /robots.txt /sitemap.xml /<钥匙>.txt   给搜索引擎的；/.well-known/tdmrep.json：不得用来训练人工智能（机器可读）
// 说明见 www/README.md；文件由 www/build.mjs 拼好再传。
import PAGE from './index.html';
import JS from './site.txt';
import REEL from './reel.txt';
import CLOUD from './cloud.txt';
import FILM_MAX from './film-max.html';
import FILM_CLOUD from './film-cloud.html';
import SITEMAP from './sitemap.xml';

const SITE = 'https://www.cuven.us';
const LOST = '<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex"><title>没有这一页 - Cuven Max</title><style>body{margin:0;min-height:100svh;display:grid;place-content:center;gap:14px;text-align:center;color:#1d1d1f;font:400 19px/1.6 -apple-system,BlinkMacSystemFont,"PingFang SC","Microsoft YaHei",sans-serif}h1{margin:0;font-size:40px;line-height:1.3}a{color:#0b5cff;text-decoration:none}</style><h1>这一页，还没开演。</h1><div><a href="/">回到 Cuven Max</a></div>';
const KIND = { mp4: 'video/mp4', m4s: 'video/mp4', m3u8: 'application/vnd.apple.mpegurl', webp: 'image/webp', jpg: 'image/jpeg', png: 'image/png', svg: 'image/svg+xml' };
const SAFE = {
  'strict-transport-security': 'max-age=31536000; includeSubDomains',
  'x-content-type-options': 'nosniff',
  'tdm-reservation': '1',
  'tdm-policy': 'https://www.cuven.us/#rights',
  'x-robots-tag': 'noai, noimageai',
  'referrer-policy': 'strict-origin-when-cross-origin',
  // cloudflareinsights：Cloudflare 自带的访问统计（域名设置里开着，自己插进页面的）
  'content-security-policy': "default-src 'none'; script-src 'self' https://static.cloudflareinsights.com; style-src 'unsafe-inline'; img-src 'self' data:; media-src 'self' blob:; connect-src 'self' https://cloudflareinsights.com; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
};
/** 搜索引擎照常收录；拿去训练模型的，一家一家写明不行。欧盟 2019/790 号指令要求用机器能读的方式声明，所以响应头（tdm-reservation）和 tdmrep.json 也写着 */
const TRAIN = ['GPTBot', 'ClaudeBot', 'anthropic-ai', 'Google-Extended', 'Applebot-Extended', 'CCBot', 'Bytespider', 'TikTokSpider', 'Meta-ExternalAgent', 'FacebookBot', 'Amazonbot', 'cohere-ai', 'cohere-training-data-crawler', 'AI2Bot', 'Diffbot', 'ImagesiftBot', 'Omgilibot', 'PanguBot', 'Timpibot', 'Webzio-Extended', 'img2dataset'];
const POLICY = SITE + '/#rights';
const ROBOTS = `${TRAIN.map(b => 'User-agent: ' + b).join('\n')}\nDisallow: /\n\nUser-agent: *\nContent-Signal: search=yes, ai-train=no\nAllow: /\n\nSitemap: ${SITE}/sitemap.xml\n`;
/** 小的整个存进边缘缓存；影片几十 MB，一次只要几秒的一段，直接从桶里取那一段 */
const KEEP = 16e6;

const text = (body, type, age, status = 200) => new Response(body, { status, headers: { 'content-type': type + '; charset=utf-8', 'cache-control': `public, max-age=${age}` } });
/** 脚本：地址里的指纹对得上这一版的存一年；对不上（刚换版，这个机房还是另一版）的不让存 */
const mark = (from, name) => new RegExp(`/${name}\\.js\\?h=(\\w+)`).exec(from)?.[1];
const script = (body, url, want) => { const h = url.searchParams.get('h'), r = text(body, 'text/javascript', h ? 31536000 : 600); if (h) r.headers.set('cache-control', h === want ? 'public, max-age=31536000, immutable' : 'no-store'); return r; };
const page = (body, status = 200) => { const r = text(body, 'text/html', 0, status); r.headers.set('cache-control', status === 200 ? 'public, max-age=0, must-revalidate' : 'no-store'); return r; };

async function media(req, env, ctx, path) {
  const kind = KIND[path.split('.').pop()], key = path.slice(1);
  if (!kind) return null;
  const at = SITE + path, range = req.headers.get('range'), cache = caches.default, asks = new Headers();
  for (const k of ['range', 'if-none-match', 'if-modified-since']) if (req.headers.has(k)) asks.set(k, req.headers.get(k));
  const hit = await cache.match(new Request(at, { headers: asks }));
  if (hit) return hit;
  const o = await env.MEDIA.get(key, { range: req.headers, onlyIf: req.headers }).catch(e => { if (/range/i.test(e.message)) return 'range'; throw e; });
  if (o === 'range') return new Response(null, { status: 416, headers: { 'content-range': 'bytes */*' } });
  if (!o) return null;
  const h = new Headers({ 'content-type': kind, 'cache-control': 'public, max-age=31536000, immutable', 'accept-ranges': 'bytes', etag: o.httpEtag, 'last-modified': o.uploaded.toUTCString() });
  if (!('body' in o)) return new Response(null, { status: 304, headers: h });
  if (o.size <= KEEP) ctx.waitUntil((async () => {
    const all = await env.MEDIA.get(key);
    if (all) { const k = new Headers(h); k.set('content-length', String(all.size)); await cache.put(at, new Response(all.body, { headers: k })); }
  })().catch(e => console.error('cache', e.message)));
  if (range && o.range) {
    const from = o.range.offset ?? o.size - o.range.suffix, len = o.range.length ?? o.size - from;
    h.set('content-range', `bytes ${from}-${from + len - 1}/${o.size}`);
    h.set('content-length', String(len));
    return new Response(o.body, { status: 206, headers: h });
  }
  h.set('content-length', String(o.size));
  return new Response(o.body, { headers: h });
}

async function route(req, env, ctx) {
  const url = new URL(req.url), path = url.pathname;
  // 不带 www 的、别的写法都归到一个地址：搜索引擎只认一份
  if (url.hostname === 'cuven.us') return Response.redirect(SITE + path + url.search, 301);
  switch (path) {
    case '/': return page(PAGE);
    case '/index.html': return Response.redirect(SITE + '/', 301);
    case '/site.js': return script(JS, url, mark(PAGE, 'site'));
    case '/reel.js': return script(REEL, url, mark(JS, 'reel'));
    case '/cloud.js': return script(CLOUD, url, mark(JS, 'cloud'));
    case '/films/max': return page(FILM_MAX);
    case '/films/cloud': return page(FILM_CLOUD);
    case '/robots.txt': return text(ROBOTS, 'text/plain', 3600);
    case '/.well-known/tdmrep.json': return text(JSON.stringify([{ location: '/', 'tdm-reservation': 1, 'tdm-policy': POLICY }]), 'application/json', 3600);
    case '/sitemap.xml': return text(SITEMAP, 'application/xml', 3600);
    case '/favicon.ico': return media(req, env, ctx, '/img/icon-96.png');
  }
  if (env.INDEXNOW && path === `/${env.INDEXNOW}.txt`) return text(env.INDEXNOW, 'text/plain', 3600);
  if (/^\/(film|clip|img)\/[\w./-]+$/.test(path) && !path.includes('..')) { const r = await media(req, env, ctx, path); if (r) return r; }
  return page(LOST, 404);
}

export default {
  async fetch(req, env, ctx) {
    if (req.method !== 'GET' && req.method !== 'HEAD') return new Response(null, { status: 405, headers: { allow: 'GET, HEAD' } });
    let r;
    try { r = await route(req, env, ctx); }
    catch (e) { console.error('www', e?.stack ?? e); r = text('出了点问题，请稍后再试', 'text/plain', 0, 500); }
    const out = new Response(req.method === 'HEAD' ? null : r.body, r);
    for (const [k, v] of Object.entries(SAFE)) out.headers.set(k, v);
    return out;
  },
};
