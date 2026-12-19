// [915] 多个 Dropbox 目标：设置里的「更多 Dropbox 目标」（存之前核对 rclone 里有没有）、/api/link/* 的 dst、about 的 dropboxes、ping 的 dsts
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const calls = [];
let listFails = 0;
globalThis.fetch = async (url, init) => {
  const p = new URL(url).pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push([p, b]);
  if (init.headers.Authorization !== 'Basic ' + btoa('admin:pw')) return new Response('no', { status: 401 });
  const okj = o => new Response(JSON.stringify(o), { status: 200 });
  switch (p) {
    case 'core/version': return okj({ version: 'v1.71' });
    case 'config/listremotes': return listFails ? new Response('{"error":"boom"}', { status: 500 }) : okj({ remotes: ['webdav', 'pikpak', 'dropbox', 'dropbox2', 'dropbox3', 'dbx3'] });
    case 'operations/about':
      if (b.fs === 'dbx3:') return new Response('{"error":"about: timeout"}', { status: 500 });
      return okj({ total: 2e12, used: b.fs === 'dropbox:' ? 1.5e12 : 1e11, free: b.fs === 'dropbox:' ? 5e11 : 1.9e12 });
    case 'operations/mkdir': return okj({});
    case 'sync/copy': case 'operations/copyfile': return okj({ jobid: 9 });
    case 'core/group-list': return okj({ groups: [] });
    case 'job/list': return okj({ jobids: [] });
    case 'operations/list':
      if (b.opt && b.opt.recurse) return okj({ list: [{ Path: /\/A$/.test(b.fs) ? 'a.mkv' : 'A/a.mkv', Name: 'a.mkv', Size: 5, IsDir: false }] });
      return okj({ list: [{ Path: 'A', Name: 'A', IsDir: true, Size: -1 }] });
    case 'operations/stat': return okj({ item: { Size: 5 } });
    case 'operations/purge': case 'operations/deletefile':
      if (/Gone/.test((b.fs || '') + (b.remote || ''))) return new Response('{"error":"directory not found"}', { status: 404 });
      return okj({});
  }
  return new Response('{"error":"nope"}', { status: 404 });
};
class KV { constructor() { this.m = new Map(); } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
const kv = new KV();
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', CFG: kv };
const call = async (p, b, e = env) => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b || {}) }), e);
  return [r.status, await r.json()];
};
const fsOf = p => calls.filter(([q]) => q === p).map(([, b]) => b.dstFs || b.fs);

// 设置：没设时是空的
let [s, j] = await call('config');
ok(s === 200 && Array.isArray(j.config.more) && j.config.more.length === 0 && j.config.src.more === 'default', '没设：更多 Dropbox 目标是空的', j.config);
[s, j] = await call('config', { set: { more: ['dropbox3', 'x/y:'] } });
ok(s === 400 && /名字:/.test(j.error) && !(await kv.get('tf:cfg')), '格式不对：400，什么都没存', j);
[s, j] = await call('config', { set: { more: ['dropbox3:', 'nope:'] } });
ok(s === 400 && j.missing && j.missing.join() === 'nope:' && /添加 Dropbox/.test(j.error) && !(await kv.get('tf:cfg')), 'rclone 里没有的远端：说清楚哪个、去哪里建，不存', j);
listFails = 1;
[s, j] = await call('config', { set: { more: 'dropbox3:' } });
ok(s >= 400 && /没核对成/.test(j.error) && !(await kv.get('tf:cfg')), '核对不了：不存', j);
listFails = 0;
[s, j] = await call('config', { set: { more: 'dropbox3:, dbx3:，dropbox3:' } });
ok(s === 200 && j.saved === 1 && j.config.more.join() === 'dropbox3:,dbx3:' && j.config.src.more === 'console' && j.config.dropbox === 'dropbox:', '存好了（去重、逗号空格都认），主目标不变', j.config);

// ping
[s, j] = await call('ping');
ok(s === 200 && j.caps.includes('dst') && j.dsts.join() === 'dropbox:,dropbox3:,dbx3:', 'ping：caps 有 dst，dsts 主目标在第一个', j);

// dst
calls.length = 0;
[s, j] = await call('copy', { item: 'A', kind: 'dir', dst: 'dropbox3:' });
ok(s === 200 && fsOf('sync/copy')[0] === 'dropbox3,chunk_size=16Mi,batch_mode=sync:auto/A' && fsOf('operations/mkdir')[0] === 'dropbox3:', 'copy dst：建目录、传输都在 dropbox3，分块参数照旧', calls);
calls.length = 0;
[s, j] = await call('copy', { item: 'a.mkv', kind: 'file', dst: 'dbx3:' });
ok(s === 200 && fsOf('operations/copyfile')[0] === 'dbx3,chunk_size=16Mi,batch_mode=sync:auto', 'copy 文件 dst', calls);
calls.length = 0;
[s, j] = await call('copy', { item: 'A', kind: 'dir' });
ok(s === 200 && fsOf('sync/copy')[0] === 'dropbox,chunk_size=16Mi,batch_mode=sync:auto/A' && fsOf('operations/mkdir')[0] === 'dropbox:', '不给 dst：主目标，和 914 一样');
[s, j] = await call('copy', { item: 'A', kind: 'dir', dst: 'evil:' });
ok(s === 400 && /dst 不对/.test(j.error), '不在名单里的 dst：400', j);
[s, j] = await call('copy', { item: 'A', kind: 'dir', dst: 'webdav:' });
ok(s === 400, 'dst 是来源（webdav:）：400');
calls.length = 0;
[s, j] = await call('batch-copy', { key: 'd1', items: [{ item: 'A', kind: 'dir' }], dst: 'dropbox3:' });
ok(s === 200 && fsOf('sync/copy')[0] === 'dropbox3,chunk_size=16Mi,batch_mode=sync:auto' && fsOf('operations/mkdir').every(f => f === 'dropbox3:'), 'batch-copy dst', [s, j, calls.filter(([p]) => p === 'sync/copy' || p === 'operations/mkdir')]);
calls.length = 0;
[s, j] = await call('verify', { item: 'A', kind: 'dir', dst: 'dropbox3:' });
ok(s === 200 && calls.some(([p, b]) => p === 'operations/list' && /^dropbox3:auto\/A/.test(b.fs)) && !calls.some(([p, b]) => p === 'operations/list' && /^dropbox:/.test(b.fs)), 'verify dst：列的是 dropbox3', [j, calls]);
calls.length = 0;
[s, j] = await call('verify', { item: 'a.mkv', kind: 'file', dst: 'dbx3:' });
ok(s === 200 && calls.some(([p, b]) => p === 'operations/stat' && b.fs === 'dbx3:auto'), 'verify 文件 dst', calls);
calls.length = 0;
[s, j] = await call('batch-verify', { items: [{ item: 'A', kind: 'dir' }], dst: 'dropbox3:' });
ok(s === 200 && calls.some(([p, b]) => p === 'operations/list' && /^dropbox3:/.test(b.fs)) && !calls.some(([p, b]) => p === 'operations/list' && /^dropbox:/.test(b.fs)), 'batch-verify dst', [j, calls]);
calls.length = 0;
[s, j] = await call('exists', { items: ['A'], dst: 'dropbox3:' });
ok(s === 200 && calls.some(([p, b]) => p === 'operations/list' && /^dropbox3:/.test(b.fs)) && !calls.some(([p, b]) => /^dropbox:/.test(b.fs || '')), 'exists dst', [j, calls]);

// about
[s, j] = await call('about');
ok(s === 200 && j.dropbox.ok === 1 && j.dropbox.free === 5e11 && j.pikpak && Array.isArray(j.dropboxes) && j.dropboxes.length === 3, 'about：dropbox 还是主目标，多回 dropboxes', j);
ok(j.dropboxes[0].remote === 'dropbox:' && j.dropboxes[1].remote === 'dropbox3:' && j.dropboxes[1].ok === 1 && j.dropboxes[1].free === 1.9e12
   && j.dropboxes[2].remote === 'dbx3:' && j.dropboxes[2].ok === 0 && /timeout/.test(j.dropboxes[2].error), 'about：每个目标一项，一个失败不拖别的', j.dropboxes);
// 清掉
[s, j] = await call('config', { set: { more: '' } });
ok(s === 200 && j.config.more.length === 0, '更多 Dropbox 目标清空', j.config);
await call('config', { set: { more: ['dropbox3:'] } });
[s, j] = await call('config', { reset: true });
ok(s === 200 && j.config.more.length === 0 && j.config.src.more === 'default', 'reset 也清掉', j.config);
[s, j] = await call('copy', { item: 'A', kind: 'dir', dst: 'dropbox3:' });
ok(s === 400, '清掉以后 dropbox3 不能用了');
// 没绑 KV：用变量 RC_DROPBOX_MORE
const bare = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', RC_DROPBOX_MORE: 'dropbox3:' };
[s, j] = await call('ping', {}, bare);
ok(j.dsts.join() === 'dropbox:,dropbox3:', '变量 RC_DROPBOX_MORE 也认', j);

// [916] dropbox2 是分类账号，锁着：设置里哪一项都不能填它（rclone 里明明有也不行），变量里写了也不认，dst 用它 400
kv.m.clear();
[s, j] = await call('config', { set: { more: ['dropbox2:'] } });
ok(s === 400 && /锁定/.test(j.error) && !(await kv.get('tf:cfg')), '更多 Dropbox 填 dropbox2：400（锁定），不存', j);
[s, j] = await call('config', { set: { more: 'dropbox3:, Dropbox2' } });
ok(s === 400 && /锁定/.test(j.error), '大小写、少冒号也认得出来', j);
[s, j] = await call('config', { set: { dropbox: 'dropbox2:' } });
ok(s === 400 && /锁定/.test(j.error) && !(await kv.get('tf:cfg')), '主目标填 dropbox2：400', j);
[s, j] = await call('config', { set: { pikpak: 'DROPBOX2:' } });
ok(s === 400 && /锁定/.test(j.error), 'pikpak 填 dropbox2：400', j);
const lockedEnv = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', RC_DROPBOX_MORE: 'dropbox2:,dropbox3:' };
[s, j] = await call('ping', {}, lockedEnv);
ok(j.dsts.join() === 'dropbox:,dropbox3:', '变量里写了 dropbox2：不认', j);
[s, j] = await call('copy', { item: 'A', kind: 'dir', dst: 'dropbox2:' }, lockedEnv);
ok(s === 400 && /dst 不对/.test(j.error), 'dst 用 dropbox2：400', j);
calls.length = 0;
[s, j] = await call('pikpak-auth', { user: 'u@x.com', pass: 'p' }, { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', RC_PIKPAK: 'dropbox2:' });
ok(s >= 400 && !calls.some(([p]) => p === 'config/create'), 'pikpak-auth 不会去重建 dropbox2', [s, j]);

// [917] drop：删某个 Dropbox 上的一项（只删带追踪码的；已经没了算删掉了）
const lk = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', RC_DROPBOX_MORE: 'dropbox3:' };
calls.length = 0;
[s, j] = await call('drop', { item: 'Show.S01.[auto-tv12s1-r7]', kind: 'dir', sub: 'ram2', dst: 'dropbox3:' }, lk);
ok(s === 200 && j.ok === 1 && calls.some(([p, b]) => p === 'operations/purge' && b.fs === 'dropbox3:auto/ram2/Show.S01.[auto-tv12s1-r7]' && b.remote === ''), 'drop 文件夹：在 dst 那个 Dropbox 上 purge 那一项', [j, calls]);
calls.length = 0;
[s, j] = await call('drop', { item: 'Film.[auto-m9-r3].mkv', kind: 'file', dst: 'dropbox3:' }, lk);
ok(s === 200 && calls.some(([p, b]) => p === 'operations/deletefile' && b.fs === 'dropbox3:auto' && b.remote === 'Film.[auto-m9-r3].mkv'), 'drop 文件：deletefile', calls);
[s, j] = await call('drop', { item: 'Gone.[auto-m9-r4]', kind: 'dir', dst: 'dropbox3:' }, lk);
ok(s === 200 && j.gone === 1, 'drop：已经没了算删掉了', j);
calls.length = 0;
[s, j] = await call('drop', { item: 'My Own Folder', kind: 'dir', dst: 'dropbox3:' }, lk);
ok(s === 400 && /追踪码/.test(j.error) && !calls.some(([p]) => p === 'operations/purge'), 'drop：没有追踪码的一律不删', j);
[s, j] = await call('drop', { item: 'X.[auto-m9-r5]', kind: 'dir', dst: 'evil:' }, lk);
ok(s === 400 && /dst 不对/.test(j.error), 'drop：dst 不在名单里 400', j);
[s, j] = await call('ping', {}, lk);
ok(j.caps.includes('drop'), 'ping 的 caps 有 drop', j.caps);

console.log(fail ? `✗ ${pass} 通过，${fail} 失败` : `✓ 多个 Dropbox 目标 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
