// .strm 指向的那台「别处的服务器」：按 Range 给一个目录里的文件，来过什么请求照实记在标准输出
// 用法：node remote.mjs <目录> [端口，默认 18090]
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const dir = path.resolve(process.argv[2] || '.'), port = +(process.argv[3] || 18090);
http.createServer((q, r) => {
  const f = path.join(dir, path.normalize(decodeURIComponent(new URL(q.url, 'http://x').pathname)));
  const s = f.startsWith(dir + path.sep) && fs.existsSync(f) && fs.statSync(f);
  const leaked = ['authorization', 'x-emby-token', 'x-emby-authorization', 'cookie'].filter(h => q.headers[h]);
  console.log(q.method, q.url, q.headers.range || '-', leaked.length ? 'LEAK ' + leaked : '', q.headers['user-agent'] || '');
  if (!s || !s.isFile()) { r.writeHead(404); return r.end(); }
  const m = /^bytes=(\d+)-(\d*)$/.exec(q.headers.range || '');
  const a = m ? +m[1] : 0, b = m && m[2] ? Math.min(+m[2], s.size - 1) : s.size - 1;
  if (a >= s.size) { r.writeHead(416, { 'content-range': `bytes */${s.size}` }); return r.end(); }
  r.writeHead(m ? 206 : 200, { 'content-type': 'video/mp4', 'accept-ranges': 'bytes', 'content-length': b - a + 1, ...(m && { 'content-range': `bytes ${a}-${b}/${s.size}` }) });
  if (q.method === 'HEAD') return r.end();
  fs.createReadStream(f, { start: a, end: b }).on('error', () => r.destroy()).pipe(r);
}).listen(port, '127.0.0.1', () => console.log('listening', port));
