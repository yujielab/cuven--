// 装成各种脾气的 WebDAV 服务器：要不要登录、哪种登录、把文件跳到网盘直链、传一半就断、不认 Range。most：同时最多有几个请求没答完
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';

const xml = s => s.replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[c]);
const hash = (alg, s) => crypto.createHash(/^sha-?256/i.test(alg) ? 'sha256' : 'md5').update(s).digest('hex');

export class Dav {
  /**
   * files：{ '电影/沙丘.mkv': 本机的路径 }（样片很小，清单里报大一点，不然当成预告片跳过了）；auth：none / basic / digest；alg：MD5、SHA-256；rotate：一道题答几次就换；
   * cdn：文件跳到别的主机，uses：一条直链能用几次；cut：每个回应传这么多字节就断；ranges = false：不认 Range；fail(路径, 从第几个字节) 回 503 之类的：这一回服务器不行；tls：{ key, cert } 就用 https；tag：文件的 ETag（换了一份就换一个）
   */
  constructor(files, o = {}) {
    Object.assign(this, { files, prefix: '/dav', auth: 'basic', user: '用户', pass: 'p:ä "密码"', alg: 'MD5', rotate: 5, uses: 4, ranges: true }, o);
    this.log = [];
    this.open = new Set();
    this.nonces = new Map();
    this.links = new Map();
    this.gone = new Set();
  }

  async listen() {
    const up = (h, host) => new Promise(r => {
      const s = this.tls ? https.createServer(this.tls, h) : http.createServer(h);
      s.keepAliveTimeout = 2000;
      s.listen(0, '127.0.0.1', () => r([s, `http${this.tls ? 's' : ''}://${host}:${s.address().port}`]));
    });
    [this.server, this.origin] = await up((q, r) => this.dav(q, r), '127.0.0.1');
    if (this.cdn) [this.store, this.far] = await up((q, r) => this.direct(q, r), 'localhost');
    return this;
  }

  get address() { return this.origin + this.prefix; }
  close() { for (const s of [this.server, this.store]) { s?.closeAllConnections(); s?.close(); } }

  /** 口令对不对：true / false；没带是 null */
  check(q) {
    const h = q.headers.authorization;
    if (!h) return null;
    if (this.auth === 'basic') return h === 'Basic ' + Buffer.from(`${this.user}:${this.pass}`).toString('base64');
    if (!h.startsWith('Digest ')) return false;
    const f = Object.fromEntries([...h.slice(7).matchAll(/(\w+)=(?:"((?:[^"\\]|\\.)*)"|([^,\s]+))/g)].map(m => [m[1], (m[2] ?? m[3]).replace(/\\(.)/g, '$1')]));
    const n = this.nonces.get(f.nonce);
    if (n === undefined || n >= this.rotate) return 'stale';
    const a1 = hash(this.alg, `${this.user}:my dav:${this.pass}`), a2 = hash(this.alg, `${q.method}:${f.uri}`);
    if (f.username !== this.user || f.uri !== q.url || f.response !== hash(this.alg, `${a1}:${f.nonce}:${f.nc}:${f.cnonce}:auth:${a2}`)) return false;
    this.nonces.set(f.nonce, n + 1);
    return true;
  }

  note(q, side) {
    const h = q.headers.authorization, e = { side, method: q.method, url: q.url, auth: h?.split(' ')[0], cookie: q.headers.cookie, token: q.headers['x-emby-token'], range: q.headers.range };
    this.log.push(e);
    return e;
  }

  dav(q, r) {
    this.now = (this.now ?? 0) + 1;
    this.most = Math.max(this.most ?? 0, this.now);
    r.on('close', () => { this.now--; });
    const e = this.note(q, 'dav'), say = (code, h = {}, body = '') => { e.code = code; r.writeHead(code, { 'Content-Length': Buffer.byteLength(body), ...h }); r.end(q.method === 'HEAD' ? '' : body); };
    q.resume();
    if (this.auth !== 'none') {
      const c = this.check(q);
      if (c !== true) {
        const nonce = crypto.randomUUID();
        this.nonces.set(nonce, 0);
        return say(401, { 'WWW-Authenticate': this.auth === 'basic' ? 'Basic realm="dav"' : `Digest realm="my dav", qop="auth", algorithm=${this.alg}, nonce="${nonce}", opaque="a,b"${c === 'stale' ? ', stale=true' : ''}` }, 'no');
      }
    }
    if (!q.url.startsWith(this.prefix)) return say(404);
    const p = decodeURIComponent(q.url.split('?')[0].slice(this.prefix.length)).replace(/^\/|\/$/g, ''), names = Object.keys(this.files);
    if (q.method === 'PROPFIND') {
      const inside = p ? p + '/' : '', kids = [...new Set(names.filter(n => n.startsWith(inside)).map(n => n.slice(inside.length).split('/')[0]))];
      if (!kids.length) return say(404);
      const item = path => {
        const f = this.files[path], s = f && fs.statSync(f), href = this.prefix + '/' + path.split('/').map(encodeURIComponent).join('/') + (f || !path ? '' : '/');
        return `<D:response><D:href>${xml(href)}</D:href><D:propstat><D:prop><D:resourcetype>${f ? '' : '<D:collection/>'}</D:resourcetype>${f ? `<D:getcontentlength>${s.size + (/\.(mkv|mp4|mov|ts|avi|iso)$/.test(path) ? 9e8 : 0)}</D:getcontentlength><D:getlastmodified>${s.mtime.toUTCString()}</D:getlastmodified>` : ''}</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>`;
      };
      return say(207, { 'Content-Type': 'application/xml; charset=utf-8' }, `<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">${[p, ...(q.headers.depth === '0' ? [] : kids.map(k => inside + k))].map(item).join('')}</D:multistatus>`);
    }
    const f = this.files[p];
    if (!f || this.gone.has(p)) return say(404);
    if (this.cdn) {
      const key = crypto.randomUUID();
      this.links.set(key, { f, left: this.uses });
      return say(302, { Location: `${this.far}/d/${key}`, 'Set-Cookie': 'session=1' });
    }
    this.send(f, q, r, e);
  }

  /** 网盘直链：用几次就作废 */
  direct(q, r) {
    const e = this.note(q, 'cdn'), l = this.links.get(q.url.slice(3));
    if (!l || l.left-- <= 0) { e.code = 403; r.writeHead(403); return r.end('expired'); }
    this.send(l.f, q, r, e);
  }

  send(f, q, r, e) {
    // lag：每个请求隔这么多毫秒才答（离得远的服务器）
    if (this.lag && !e.lagged) { e.lagged = true; return void setTimeout(() => this.send(f, q, r, e), this.lag); }
    const size = fs.statSync(f).size, m = this.ranges && /^bytes=(\d+)-(\d*)$/.exec(q.headers.range || '');
    const a = m ? +m[1] : 0, b = m && m[2] ? Math.min(+m[2], size - 1) : size - 1;
    const bad = this.fail?.(q.url, a);
    if (bad) { e.code = bad; r.writeHead(bad, { 'Content-Length': 0 }); return r.end(); }
    if (a >= size) { e.code = 416; r.writeHead(416, { 'Content-Range': `bytes */${size}` }); return r.end(); }
    e.code = m ? 206 : 200;
    r.writeHead(e.code, { 'Content-Type': 'application/octet-stream', 'Content-Length': b - a + 1, ...(this.tag ? { ETag: `"${this.tag}"` } : {}), ...(m ? { 'Content-Range': `bytes ${a}-${b}/${size}` } : {}) });
    if (q.method === 'HEAD') return r.end();
    const to = this.cut ? Math.min(b, a + this.cut - 1) : b, s = fs.createReadStream(f, { start: a, end: to });
    this.open.add(e);
    e.sent = 0;
    s.on('data', d => { e.sent += d.length; });
    r.on('close', () => { this.open.delete(e); s.destroy(); });
    if (to < b) { s.on('data', d => { if (!r.write(d)) { s.pause(); r.once('drain', () => s.resume()); } }); s.on('end', () => setTimeout(() => r.destroy(), 20)); } else s.pipe(r);
  }
}
