// Cuven 直播转播 Worker（live.cuven.us）。用户要求（2026-12-15）：「自研转播，支持尽可能多的 iptv」「转播服务通过 cloudflare worker」。
//
//   GET /v/<通行证>/<随便一个名字>
//
// 通行证是账户服务（security.cuven.us）签的：AES-GCM 加密的 { u: 源站地址, a: User-Agent, r: Referer, e: 过期时间（秒） }，
// 钥匙是机密 LIVE_KEY（两边一样）。这里解得开、没过期，才去源站取：
//   · 取回来是 HLS 播放列表（不管扩展名和 content-type，看开头是不是 #EXTM3U）：把里面每一个地址（子列表、分段、
//     EXT-X-KEY / EXT-X-MAP / EXT-X-MEDIA 这些 URI="…"）都换成这里的地址，各自再签一张通行证（相对地址按跳转以后的地址算）；
//   · 别的（分段、密钥、init）原样转过去，带上 Range。
// 源站要的 User-Agent、Referer 由这里补上；App 那头只看得到 live.cuven.us 和一串加密的通行证，源站地址和账号密码都看不到。

const UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';
const enc = new TextEncoder();
const dec = new TextDecoder();
const MAX_LIST = 8 * 1024 * 1024;

const CORS = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, HEAD, OPTIONS',
  'access-control-allow-headers': 'range',
  'access-control-expose-headers': 'content-length, content-range, accept-ranges',
};

function fromB64url(s) {
  const pad = s.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((s.length + 3) % 4);
  const bin = atob(pad);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function b64url(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

let keyCache = null;
function key(env) {
  const raw = env.LIVE_KEY || '';
  if (!keyCache || keyCache.raw !== raw) {
    const bytes = fromB64url(raw);
    if (bytes.length < 32) throw new Error('LIVE_KEY');
    keyCache = { raw, key: crypto.subtle.importKey('raw', bytes.slice(0, 32), 'AES-GCM', false, ['encrypt', 'decrypt']) };
  }
  return keyCache.key;
}

async function open(env, token) {
  try {
    const b = fromB64url(token);
    if (b.length < 29) return null;
    const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: b.slice(0, 12) }, await key(env), b.slice(12));
    const t = JSON.parse(dec.decode(pt));
    return typeof t.u === 'string' && typeof t.e === 'number' ? t : null;
  } catch {
    return null;
  }
}

async function seal(env, t) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await key(env), enc.encode(JSON.stringify(t))));
  const out = new Uint8Array(12 + ct.length);
  out.set(iv);
  out.set(ct, 12);
  return b64url(out);
}

// 同一个分段在直播列表里会反复出现（每次刷新只多一两段）：签过的记住，少做加密
const sealed = new Map();
async function sealCached(env, t) {
  const k = `${t.e}|${t.a || ''}|${t.r || ''}|${t.u}`;
  const hit = sealed.get(k);
  if (hit) return hit;
  const v = await seal(env, t);
  if (sealed.size > 20000) sealed.clear();
  sealed.set(k, v);
  return v;
}

const nameOf = u => {
  try {
    const last = new URL(u).pathname.split('/').filter(Boolean).pop() || 'x';
    return encodeURIComponent(decodeURIComponent(last).replace(/[^\w.\-]+/g, '_').slice(-60)) || 'x';
  } catch {
    return 'x';
  }
};

function reply(body, status, headers = {}) {
  return new Response(body, { status, headers: { ...CORS, 'cache-control': 'no-store', ...headers } });
}

/** 播放列表里的地址都换成这里的 */
async function rewrite(env, text, base, t, origin) {
  const mk = async uri => {
    let abs;
    try {
      abs = new URL(uri.trim(), base).toString();
    } catch {
      return uri;
    }
    if (!/^https?:/i.test(abs)) return uri;
    return `${origin}/v/${await sealCached(env, { u: abs, a: t.a, r: t.r, e: t.e })}/${nameOf(abs)}`;
  };
  const out = [];
  for (const line of text.split(/\r?\n/)) {
    if (!line.trim()) {
      out.push(line);
    } else if (line.startsWith('#')) {
      if (/URI="/i.test(line)) {
        let res = line;
        for (const m of line.matchAll(/URI="([^"]*)"/gi)) {
          if (!m[1] || /^(skd|data|urn):/i.test(m[1])) continue;
          res = res.replace(m[0], `URI="${await mk(m[1])}"`);
        }
        out.push(res);
      } else {
        out.push(line);
      }
    } else {
      out.push(await mk(line));
    }
  }
  return out.join('\n');
}

/** 读开头几个字节看是不是播放列表；是的话整个读完，不是的话连着开头一起往下传 */
async function sniff(body) {
  const reader = body.getReader();
  const chunks = [];
  let n = 0;
  while (n < 16) {
    const { value, done } = await reader.read();
    if (done) break;
    chunks.push(value);
    n += value.length;
  }
  const head = new Uint8Array(n);
  let o = 0;
  for (const c of chunks) {
    head.set(c, o);
    o += c.length;
  }
  const isList = dec.decode(head.subarray(0, 16)).replace(/^﻿/, '').trimStart().startsWith('#EXTM3U');
  if (isList) {
    const parts = [head];
    let size = n;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      parts.push(value);
      size += value.length;
      if (size > MAX_LIST) throw new Error('播放列表太大');
    }
    const all = new Uint8Array(size);
    let p = 0;
    for (const c of parts) {
      all.set(c, p);
      p += c.length;
    }
    return { list: dec.decode(all) };
  }
  const stream = new ReadableStream({
    start(c) {
      if (head.length) c.enqueue(head);
    },
    async pull(c) {
      const { value, done } = await reader.read();
      if (done) c.close();
      else c.enqueue(value);
    },
    cancel(reason) {
      return reader.cancel(reason);
    },
  });
  return { stream };
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (req.method === 'OPTIONS') return reply(null, 204);
    if (url.pathname === '/' || url.pathname === '/health') return reply(JSON.stringify({ ok: true, service: 'cuven-live' }), 200, { 'content-type': 'application/json' });
    const m = /^\/v\/([A-Za-z0-9_-]{24,8192})(?:\/[^/]*)?$/.exec(url.pathname);
    if (!m) return reply('没有这个地址', 404, { 'content-type': 'text/plain; charset=utf-8' });
    if (req.method !== 'GET' && req.method !== 'HEAD') return reply('不支持这个方法', 405, { 'content-type': 'text/plain; charset=utf-8' });
    if ((env.LIVE_KEY || '').length < 43) return reply('转播还没配置好', 503, { 'content-type': 'text/plain; charset=utf-8' });
    const t = await open(env, m[1]);
    if (!t) return reply('通行证不对', 403, { 'content-type': 'text/plain; charset=utf-8' });
    if (t.e * 1000 < Date.now()) return reply('通行证过期了', 410, { 'content-type': 'text/plain; charset=utf-8' });

    const headers = new Headers({ 'user-agent': t.a || UA, accept: '*/*' });
    if (t.r) {
      headers.set('referer', t.r);
      try {
        headers.set('origin', new URL(t.r).origin);
      } catch {
        /* Referer 不是网址就不带 Origin */
      }
    }
    const range = req.headers.get('range');
    if (range) headers.set('range', range);
    let up;
    try {
      up = await fetch(t.u, { headers, redirect: 'follow', cache: 'no-store' });
    } catch (e) {
      return reply(`连不上源站：${e && e.message ? e.message : e}`, 502, { 'content-type': 'text/plain; charset=utf-8' });
    }
    if (!up.ok || !up.body) {
      await up.body?.cancel();
      return reply(`源站回了 ${up.status}`, up.status >= 400 ? up.status : 502, { 'content-type': 'text/plain; charset=utf-8' });
    }
    let got;
    try {
      got = await sniff(up.body);
    } catch (e) {
      return reply(`读源站出错：${e && e.message ? e.message : e}`, 502, { 'content-type': 'text/plain; charset=utf-8' });
    }
    if (got.list !== undefined) {
      const text = await rewrite(env, got.list, up.url || t.u, t, url.origin);
      return reply(req.method === 'HEAD' ? null : text, 200, { 'content-type': 'application/vnd.apple.mpegurl' });
    }
    const out = { ...CORS, 'cache-control': 'private, max-age=30' };
    for (const h of ['content-type', 'content-length', 'content-range', 'accept-ranges', 'last-modified', 'etag']) {
      const v = up.headers.get(h);
      if (v) out[h] = v;
    }
    if (req.method === 'HEAD') {
      await got.stream.cancel();
      return new Response(null, { status: up.status, headers: out });
    }
    return new Response(got.stream, { status: up.status, headers: out });
  },
};
