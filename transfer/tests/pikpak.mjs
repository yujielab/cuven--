// [913] 换 PikPak 账号、两边容量：/api/link/pikpak-auth 重建原生远端、/api/link/pikpak-check 看两边 auto
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const calls = [];
let account = 'old@x.com', createFails = '', noCacheClear = 0;
/* [920] pikpak-probe：作业怎么结束、读到几个字节、列出来的文件 */
let probeJob = { finished: true, success: true, error: '' }, probeBytes = 51200, probeList = null;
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
  if (p === 'operations/list') {
    if (probeList === 'gone') return new Response('{"error":"directory not found"}', { status: 500 });
    return okj({ list: probeList || [] });
  }
  if (p === 'operations/copyfile') return okj({ jobid: 77 });
  if (p === 'core/version' && probeList) return okj({ version: 'v1.71' });      // [920] 只在 probe 那几条里答（前面的 ping 要的是连不上）
  if (p === 'job/status') return okj({ id: 77, ...probeJob });
  if (p === 'core/stats') return okj({ bytes: probeBytes });
  if (p === 'operations/deletefile' || p === 'core/stats-delete' || p === 'job/stop') return okj({});
  if (p === 'operations/stat') {
    if (b.fs === 'webdav:') return okj({ item: { Path: 'auto', IsDir: true, ID: 'W1' } });
    return okj({ item: account === 'new@x.com' ? { Path: 'auto', IsDir: true, ID: 'NEWID' } : null });
  }
  return new Response('{"error":"nope"}', { status: 404 });
};
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', LINK_PROBE_WAIT_MS: '10' };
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

// [920] pikpak-probe：原生接口现在能不能下载
const probeCalls = () => calls.filter(([p]) => ['operations/list', 'operations/copyfile', 'job/status', 'core/stats', 'operations/deletefile', 'core/stats-delete', 'job/stop'].includes(p));
[s, j] = await call('pikpak-probe', { item: 'Show.S01', kind: 'dir' }, 'bad');
ok(s === 401, 'pikpak-probe：口令不对 401');
// 文件夹：挑最小的非空文件，读最多 2 MB 到内存（不落盘、不写 Dropbox），读完删掉、统计组也删掉
probeList = [{ Path: 'E01.mkv', Name: 'E01.mkv', Size: 9e9 }, { Path: 'Subs/E01.srt', Name: 'E01.srt', Size: 51200 }, { Path: 'empty.nfo', Name: 'empty.nfo', Size: 0 }];
calls.length = 0;
[s, j] = await call('pikpak-probe', { item: 'Show.S01', kind: 'dir' });
const cf = calls.find(([p]) => p === 'operations/copyfile');
ok(s === 200 && j.ok === 1 && j.bytes === 51200, 'pikpak-probe：读完了 → ok 1、读到几个字节', j);
ok(cf && cf[1].srcFs === 'pikpak:auto/Show.S01' && cf[1].srcRemote === 'Subs/E01.srt' && /^:memory:/.test(cf[1].dstFs) && cf[1]._async === true
   && cf[1]._config.MaxTransfer === '2M' && cf[1]._config.CutoffMode === 'hard' && /^tjp\//.test(cf[1]._group), 'pikpak-probe：挑最小的非空文件，从原生 pikpak 读到内存，最多 2 MB', cf && cf[1]);
ok(calls.some(([p, b]) => p === 'operations/deletefile' && /^:memory:/.test(b.fs) && b.remote === cf[1].dstRemote) && calls.some(([p, b]) => p === 'core/stats-delete' && b.group === cf[1]._group)
   && !calls.some(([p]) => p === 'job/stop'), 'pikpak-probe：读完删掉内存里那份和统计组；作业跑完了不用停', probeCalls().map(x => x[0]));
ok(!calls.some(([p, b]) => /dropbox/.test(JSON.stringify(b))), 'pikpak-probe：碰都不碰 Dropbox');
// 单个文件（电影）：就读它；读到 2 MB 上限停下（max transfer）也算能下载
probeJob = { finished: true, success: false, error: 'failed to update memory object: max transfer limit reached as set by --max-transfer' }; probeBytes = 2183232;
calls.length = 0;
[s, j] = await call('pikpak-probe', { item: 'Big.Movie.2026.REMUX.mkv', kind: 'file' });
const cf2 = calls.find(([p]) => p === 'operations/copyfile');
ok(s === 200 && j.ok === 1 && j.bytes === 2183232 && cf2[1].srcFs === 'pikpak:auto' && cf2[1].srcRemote === 'Big.Movie.2026.REMUX.mkv' && !calls.some(([p]) => p === 'operations/list'),
   'pikpak-probe：单个文件读到上限停下 → 也算能下载（不列目录）', { j, cf: cf2 && cf2[1] });
// 剧集区
probeJob = { finished: true, success: true, error: '' }; probeBytes = 51200;
calls.length = 0;
[s, j] = await call('pikpak-probe', { item: 'Show.S02', kind: 'dir', sub: 'ram2' });
ok(s === 200 && j.ok === 1 && calls.find(([p]) => p === 'operations/copyfile')[1].srcFs === 'pikpak:auto/ram2/Show.S02', 'pikpak-probe：剧集区的（sub）照样', j);
// 还要人机验证：ok 0、verify 1（200，不算 VPS 出错）
probeJob = { finished: true, success: false, error: 'failed to open source object: can\'t download: Error "captcha_invalid" (9): Verification code is invalid' }; probeBytes = 0;
[s, j] = await call('pikpak-probe', { item: 'Show.S01', kind: 'dir' });
ok(s === 200 && j.ok === 0 && j.verify === 1 && /captcha_invalid/.test(j.error), 'pikpak-probe：还要人机验证 → ok 0、verify 1（200）', [s, j]);
// 到点还没读完：读到了字节 = 能下载（被限速而已）；一个字节都没有 = 没探成。两种都停掉作业
probeJob = { finished: false, success: false, error: '' }; probeBytes = 300000;
calls.length = 0;
[s, j] = await call('pikpak-probe', { item: 'Show.S01', kind: 'dir' });
ok(s === 200 && j.ok === 1 && j.bytes === 300000 && calls.some(([p, b]) => p === 'job/stop' && b.jobid === 77), 'pikpak-probe：到点还没读完、读到了字节 → 算能下载，停掉作业', [s, j]);
probeBytes = 0;
calls.length = 0;
[s, j] = await call('pikpak-probe', { item: 'Show.S01', kind: 'dir' });
ok(s === 200 && j.ok === 0 && !j.verify && /一个字节都没读到/.test(j.error) && calls.some(([p]) => p === 'job/stop'), 'pikpak-probe：到点一个字节都没有 → 没探成（200、不是 verify），停掉作业', [s, j]);
// 这一项不在了：422；文件夹里没文件：ok 0
probeList = 'gone';
[s, j] = await call('pikpak-probe', { item: 'Gone.S01', kind: 'dir' });
ok(s === 422, 'pikpak-probe：PikPak 上没有这一项了 → 422', [s, j]);
probeList = [{ Path: 'x.nfo', Name: 'x.nfo', Size: 0 }];
[s, j] = await call('pikpak-probe', { item: 'Empty.S01', kind: 'dir' });
ok(s === 200 && j.ok === 0 && /没有文件/.test(j.error), 'pikpak-probe：文件夹里没有文件 → ok 0', [s, j]);
[s, j] = await call('ping');
ok(Array.isArray(j.caps) && j.caps.includes('probe'), 'ping 的 caps 里有 probe（请求添加据此决定探不探）', j.caps);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ PikPak 账号 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
