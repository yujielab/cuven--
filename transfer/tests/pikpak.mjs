// [913] 换 PikPak 账号、两边容量：/api/link/pikpak-auth 重建原生远端、/api/link/pikpak-check 看两边 auto
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const calls = [];
let account = 'old@x.com', createFails = '', noCacheClear = 0;
globalThis.fetch = async (url, init) => {
  const p = new URL(url).pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push([p, b]);
  if (init.headers.Authorization !== 'Basic ' + btoa('admin:pw')) return new Response('no', { status: 401 });
  const okj = o => new Response(JSON.stringify(o), { status: 200 });
  if (p === 'config/create') {
    if (createFails) return new Response(JSON.stringify({ error: createFails }), { status: 500 });
    account = b.parameters.user; return okj({});
  }
  if (p === 'operations/about') return b.fs === 'dropbox:' ? okj({ total: 3e12, used: 2e12, free: 1e12 })
    : new Response('{"error":"about failed: timeout"}', { status: 500 });
  if (p === 'fscache/clear') return noCacheClear ? new Response('{"error":"couldn\'t find method"}', { status: 404 }) : okj({});
  if (p === 'operations/stat') {
    if (b.fs === 'webdav:') return okj({ item: { Path: 'auto', IsDir: true, ID: 'W1' } });
    return okj({ item: account === 'new@x.com' ? { Path: 'auto', IsDir: true, ID: 'NEWID' } : null });
  }
  return new Response('{"error":"nope"}', { status: 404 });
};
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0' };
const call = async (p, b, key = 'k', e = env) => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': key }, body: JSON.stringify(b || {}) }), e);
  return [r.status, await r.json()];
};

let [s, j] = await call('pikpak-check', {}, 'bad');
ok(s === 401, '口令不对：401');
[s, j] = await call('pikpak-check');
ok(s === 200 && j.pikpak.ok === 0 && j.pikpak.exists === 0 && j.webdav.ok === 1 && j.webdav.id === undefined, '旧账号：pikpak 那边 auto 不在，webdav 在', j);
[s, j] = await call('pikpak-auth', { user: 'new@x.com' });
ok(s === 400, '没给密码：400', j);
calls.length = 0;
[s, j] = await call('pikpak-auth', { user: 'new@x.com', pass: 'S3cret!pw' });
ok(s === 200 && j.ok === 1 && j.autoId === 'NEWID' && j.remote === 'pikpak:', '重建原生远端：回 auto 的 ID', j);
const cc = calls.find(([p]) => p === 'config/create');
ok(cc && cc[1].name === 'pikpak' && cc[1].type === 'pikpak' && cc[1].parameters.user === 'new@x.com' && cc[1].parameters.pass === 'S3cret!pw'
   && cc[1].opt.obscure === true && cc[1].opt.nonInteractive === true, 'config/create：type pikpak、obscure、nonInteractive', cc);
ok(calls.some(([p]) => p === 'fscache/clear'), '清掉 rclone 缓存的旧远端');
ok(!JSON.stringify(j).includes('S3cret'), '回包里没有密码');
[s, j] = await call('pikpak-check');
ok(s === 200 && j.pikpak.ok === 1 && j.pikpak.id === 'NEWID' && j.webdav.ok === 1, '换完：pikpak 那边看得到 auto 和 ID', j);
// rclone 太老没有 fscache/clear：照样成功
noCacheClear = 1;
[s, j] = await call('pikpak-auth', { user: 'new@x.com', pass: 'S3cret!pw' });
ok(s === 200 && j.ok === 1, '没有 fscache/clear：照样成功', j);
noCacheClear = 0;
// 失败：错误里带着密码也会被抹掉，最近的错误里也没有
createFails = 'login failed for user new@x.com pass S3cret!pw: invalid';
[s, j] = await call('pikpak-auth', { user: 'new@x.com', pass: 'S3cret!pw' });
ok(s >= 400 && /没重建成/.test(j.error) && !j.error.includes('S3cret'), '失败：说清楚，回包里抹掉密码', j);
createFails = '';
[s, j] = await call('ping');
ok(!JSON.stringify(j).includes('S3cret') && j.errors.some(e => e.path === 'config/create' && e.error === 'PikPak 远端重建失败'), '最近的错误里只记「重建失败」，没有密码', j.errors);
// 账号对、但 auto 不在：ok 0
account = 'other@x.com';
[s, j] = await call('pikpak-auth', { user: 'other@x.com', pass: 'p2' });
ok(s === 200 && j.ok === 0 && j.autoId === '' && /不在/.test(j.error), '建好了但看不到 auto：ok 0、说原因', j);
// 远端名字不对
[s, j] = await call('pikpak-check', {}, 'k', { ...env, RC_PIKPAK: 'pikpak:sub' });
ok(s === 500, 'RC_PIKPAK 不是「名字:」：500', j);

// about：两边容量，一边失败不拖另一边
[s, j] = await call('about', {}, 'bad');
ok(s === 401, 'about：口令不对 401');
[s, j] = await call('about');
ok(s === 200 && j.dropbox.ok === 1 && j.dropbox.total === 3e12 && j.dropbox.used === 2e12 && j.dropbox.free === 1e12 && j.dropbox.trashed === null
   && j.pikpak.ok === 0 && /timeout/.test(j.pikpak.error), 'about：Dropbox 的容量（没回的项是 null），PikPak 失败写 ok 0 和原因', j);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ PikPak 账号 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
