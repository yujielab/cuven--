import http from 'node:http';
import { spawnSync, spawn } from 'node:child_process';
const seen = {};
const s = http.createServer((q, r) => {
  const k = q.url; seen[k] = (seen[k] || 0) + 1;
  r.writeHead(401, { 'WWW-Authenticate': k.startsWith('/basic') ? 'Basic realm="dav"' : 'Digest realm="dav", qop="auth", algorithm=MD5, nonce="abc", opaque="x"', 'Content-Length': 2 });
  r.end('no');
});
s.listen(0, '127.0.0.1', () => {
  const p = spawn(process.argv[2], [`http://127.0.0.1:${s.address().port}`], { stdio: 'inherit' });
  p.on('exit', () => { console.log(JSON.stringify(seen, null, 1)); s.close(); s.closeAllConnections(); });
});
