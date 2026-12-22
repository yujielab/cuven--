// [932] 给已有的 Dropbox 重新授权：先换成、再替掉旧的。中间哪一步没成，原来的那个一点不动。
// 假的 rclone 照源码来：config/update 只改给的项；统计里带 srcFs / dstFs；拿着旧令牌的作业续期时会把旧令牌写回设置
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const load = async q => (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href + '?' + q)).default;
let worker = await load('a');
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const okj = o => new Response(JSON.stringify(o), { status: 200 }), bad = (m, s = 500) => new Response(JSON.stringify({ error: m, input: { token: 'SECRET-IN-INPUT' } }), { status: s });
const tokOf = n => JSON.stringify({ access_token: 'AT-' + n, token_type: 'bearer', refresh_token: 'RT-' + n, expiry: '2099-01-01T00:00:00Z' });
const OLD = () => ({ type: 'dropbox', client_id: 'cid', client_secret: 'csec', token: tokOf('old'), chunk_size: '96Mi', root_namespace: '777', impersonate: 'old@example.com' });
let RC, JOBS, H, calls, seen;                           // H：这一次哪里坏
const reset = () => { RC = { dropbox: OLD(), dropbox3: OLD(), webdav: { type: 'webdav' }, pikpak: { type: 'pikpak' } }; JOBS = {}; H = {}; calls = []; };
const TMP = () => Object.keys(RC).filter(k => k.startsWith('cuven-dbx-'));
const good = c => /AT-(new|team)/.test(c.token || '');
globalThis.fetch = async (url, init) => {
  const u = new URL(url), body = typeof init.body === 'string' ? init.body : '';
  if (u.hostname === 'api.dropbox.com') {
    const q = new URLSearchParams(body); calls.push(['oauth', q.get('code')]);
    if (init.headers.Authorization !== 'Basic ' + btoa('cid:csec')) return bad('invalid_client', 400);
    if (q.get('code') === 'USER') return okj({ access_token: 'AT-new', refresh_token: 'RT-new', expires_in: 14400, account_id: 'x' });
    if (q.get('code') === 'TEAM') return okj({ access_token: 'AT-team', refresh_token: 'RT-team', expires_in: 14400, team_id: 't' });
    if (q.get('code') === 'WEAK') return okj({ access_token: 'AT-weak', refresh_token: 'RT-weak', expires_in: 14400, account_id: 'x' });
    return bad('invalid_grant', 400);
  }
  if (u.hostname === 'api.dropboxapi.com') {
    const p = u.pathname.slice(3), pf = { team_member_id: 'dbmid:B', email: 'boss@example.com' };
    if (p === 'team/token/get_authenticated_admin') return okj({ admin_profile: pf });
    if (p === 'team/members/get_info_v2') return okj({ members_info: [{ '.tag': 'member_info', profile: pf }] });
    return okj({});
  }
  const p = u.pathname.slice(1), b = JSON.parse(body || '{}'); calls.push([p, b]);
  if (H.down && H.down(p, b)) throw new TypeError('network');
  const nm = String(b.fs || b.name || '').replace(/:.*$/, '');
  const live = Object.entries(JOBS).filter(([, j]) => !j.fin);
  switch (p) {
    case 'core/version': return okj({ version: 'v1.72.0' });
    case 'config/listremotes': return okj({ remotes: Object.keys(RC) });
    case 'config/get': return okj(RC[b.name] || {});
    case 'config/create': if (H.create) return bad('disk full boss@example.com'); RC[b.name] = Object.assign({ type: b.type }, b.parameters); return okj({});
    case 'config/update': {
      if (H.update === 'refuse') return bad('could not save');
      if (!RC[b.name]) return bad("couldn't find type field in config");
      for (const [k, v] of Object.entries(b.parameters)) if (v === '') delete RC[b.name][k]; else RC[b.name][k] = v;
      if (H.clobber && good(b.parameters)) delete RC[b.name].chunk_size;
      if (H.update === 'lost') { H.update = ''; throw new TypeError('network'); }
      return okj({});
    }
    case 'config/delete': if (H.keepTmp) return bad('busy'); delete RC[b.name]; return okj({});
    case 'operations/list': {
      if (H.listMain && nm === 'dropbox') return bad('expired_access_token/ boss@example.com');
      return good(RC[nm] || {}) || !/dropbox|cuven-dbx/.test(nm) ? okj({ list: [] }) : bad('couldn\'t list: missing_scope');
    }
    case 'core/stats': return okj({ transferring: live.filter(([, j]) => j.dst).map(([, j]) => ({ name: 'a/' + j.file, group: j.group, dstFs: j.dst, srcFs: 'webdav:auto' })) });
    case 'job/list': return okj({ jobids: [], runningIds: live.map(([k]) => +k) });
    case 'job/status': { const j = JOBS[b.jobid]; return j ? okj({ id: b.jobid, group: j.group, finished: !!j.fin }) : bad('job not found'); }
    case 'job/stop': if (JOBS[b.jobid] && !JOBS[b.jobid].stuck) JOBS[b.jobid].fin = 1; return okj({});
    case 'operations/about': return okj({ total: 10, used: 1, free: 9 });
  }
  return okj({});
};
const mkEnv = () => { const kv = new Map(); return { kv, LINK_KEY: 'k', VPS_PASS: 'pw', VPS_MEM_MB: '4096', RC_DROPBOX_MORE: 'dropbox3:',
  CFG: { get: async k => kv.get(k) ?? null, put: async (k, v) => void kv.set(k, String(v)), delete: async k => void kv.delete(k) } }; };
let env = mkEnv();
const out = [];                                           // 所有回包、KV、日志：最后查一遍有没有漏出去的
const log = console.log; for (const k of ['warn', 'error', 'info']) console[k] = (...a) => out.push(a.join(' '));
const callOn = async (w, p, b) => {
  const r = await w.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b || {}) }), env, { waitUntil: x => void Promise.resolve(x).catch(() => {}) });
  const t = await r.text(); out.push(t); return [r.status, JSON.parse(t)];
};
const call = (p, b) => callOn(worker, p, b);
const re = b => call('dropbox-auth', Object.assign({ remote: 'dropbox' }, b));
const start = async (w = worker) => (await callOn(w, 'dropbox-auth', { remote: 'dropbox', start: 1 }))[1].id;
const same = (a, b) => JSON.stringify(Object.entries(a).sort()) === JSON.stringify(Object.entries(b).sort());
const fresh = async () => { reset(); out.push(JSON.stringify([...env.kv])); env = mkEnv(); worker = await load(Math.random()); };
let s, j, id;
const now0 = Date.now.bind(Date); let skew = 0; Date.now = () => now0() + skew;      // 往后拨

// ── 顺利 ──
reset();
[s, j] = await re({ start: 1 });
ok(s === 200 && j.id && j.client_id === 'cid' && !/csec/.test(JSON.stringify(j)), '先问：回编号和 App Key，不回 Secret', j);
[s, j] = await re({ id: j.id, code: 'USER' });
ok(s === 200 && j.ok === 1 && j.state === 'done', '换好了', j);
ok(RC.dropbox.token.includes('AT-new') && RC.dropbox.chunk_size === '96Mi' && RC.dropbox.type === 'dropbox' && RC.dropbox.client_secret === 'csec', '只换了令牌，别的设置还在', RC.dropbox);
ok(!RC.dropbox.impersonate && !RC.dropbox.root_namespace, '换成个人号：旧的成员身份、root_namespace 不留', RC.dropbox);
ok(!TMP().length && same(RC.dropbox3, OLD()), '临时的删了，另一个 Dropbox 没碰', Object.keys(RC));
const ord = calls.map(c => c[0] + (c[1] && (c[1].name || c[1].fs) ? ' ' + String(c[1].name || c[1].fs).replace(/cuven-dbx-\w+/, 'TMP') : ''));
ok(ord.indexOf('config/create TMP') < ord.indexOf('operations/list TMP:') && ord.indexOf('operations/list TMP:') < ord.indexOf('config/update dropbox') && ord.indexOf('config/update dropbox') < ord.indexOf('operations/list dropbox:')
  && ord.filter(x => x === 'config/update dropbox').length === 1 && !ord.includes('config/delete dropbox') && !ord.includes('config/create dropbox'), '次序：建临时的 → 读 → 一次替换 → 再读；从头到尾没删过原来的', ord);
await fresh(); id = await start(); [s, j] = await re({ id, code: 'TEAM' });
ok(j.state === 'done' && j.team === 1 && RC.dropbox.impersonate === 'boss@example.com' && !RC.dropbox.root_namespace, '团队令牌：以管理员身份、写个人文件夹', j);

// ── 哪一步没成，原来的都一点不动 ──
for (const [n, at, code, h] of [
  ['授权码不对', 'code', 'NOPE', {}], ['VPS 存不下临时的', 'create', 'USER', { create: 1 }], ['新授权读不了', 'test', 'WEAK', {}],
  ['替换没写进去', 'swap', 'USER', { update: 'refuse' }], ['换上以后读不了 → 换回去', 'verify', 'USER', { listMain: 1 }], ['别的设置被冲掉 → 换回去', 'verify', 'USER', { clobber: 1 }]]) {
  await fresh(); id = await start(); H = h; [s, j] = await re({ id, code });
  ok(j.ok === 0 && j.state === 'failed' && j.at === at && j.kept === 1 && /原来的/.test(j.error), n + '：说清楚哪一步', j);
  ok(same(RC.dropbox, OLD()) && !TMP().length, n + '：原来的一点没动，临时的清了', [RC.dropbox, Object.keys(RC)]);
}
await fresh(); id = await start(); H = { update: 'lost' }; [s, j] = await re({ id, code: 'USER' });
ok(j.state === 'done' && RC.dropbox.token.includes('AT-new'), '替换的回包丢了、其实写成了：认得出来，不退回去', j);
await fresh(); id = await start(); { let hit = 0; H = { down: (p, b) => { if (p === 'config/update') hit = 1; return hit && p !== 'config/update'; } }; }
[s, j] = await re({ id, code: 'USER' });
ok(s === 502 && j.state === 'ready' && j.retry === 1 && TMP().length === 1, '换到一半 VPS 没了：不乱说，临时的留着', j);
H = {}; await new Promise(r => setTimeout(r, 2100)); [s, j] = await re({ id });
ok(j.state === 'done' && RC.dropbox.token.includes('AT-new') && RC.dropbox.chunk_size === '96Mi' && !TMP().length, 'VPS 回来了再点一次：接着做完，不用再拿授权码', j);
[s, j] = await re({ id }); ok(j.state === 'done', '做完了再问：还是做完了');

// ── 有作业在用 ──
await fresh(); JOBS = { 5: { group: 'tjb/9', dst: 'dropbox,chunk_size=48Mi:auto', file: 'x.mkv' }, 6: { group: 'tjb/10', dst: 'dropbox3:auto', file: 'y.mkv' } };
id = await start(); [s, j] = await re({ id, code: 'USER' });
ok(j.state === 'inuse' && j.n === 1 && j.jobs[0] === 'x.mkv' && same(RC.dropbox, OLD()), '有作业在用：先不换，说是哪个；用别的 Dropbox 的不算', j);
[s, j] = await call('copy', { item: 'A.mkv' }); ok(j.code !== 'switching', '还没选的时候：照常开新的', j);
[s, j] = await re({ id, wait: 1 });
ok(j.state === 'waiting' && !JOBS[5].fin && same(RC.dropbox, OLD()), '传完再换：等着，不停它', j);
[s, j] = await call('copy', { item: 'A.mkv' }); ok(s === 503 && j.code === 'switching' && j.retry === 1, '等的时候不开新的（不然永远等不完）', j);
[s, j] = await call('copy', { item: 'A.mkv', dst: 'dropbox3:' }); ok(j.code !== 'switching', '传到别的 Dropbox 的照常', j);
[s, j] = await call('verify', { item: 'A.mkv', kind: 'file' }); ok(j.code !== 'switching', '等的时候核对照做：先传完的几批不会拖到换完再去新号里核对', j);
/* [936] 最后一个也传完了：再等 4 分钟（请求添加核对完）才换。页面 10 秒问一次 */
JOBS[5].fin = 1; [s, j] = await re({ id, wait: 1 });
ok(j.state === 'waiting' && j.settle === 1 && j.n === 0 && /都传完了，等请求添加核对完就换，还要大约 4 分钟/.test(j.error) && same(RC.dropbox, OLD()), '刚传完：先不换，等核对', j);
[s, j] = await call('batch-verify', { items: [{ item: 'A.mkv', kind: 'file' }] }); ok(j.code !== 'switching', '这时候核对的还是原来的号', j);
[s, j] = await call('copy', { item: 'A.mkv' }); ok(s === 503 && j.code === 'switching', '这时候也不开新的', j);
const wait10 = async n => { for (let i = 0; i < n; i++) { skew += 10000; [s, j] = await re({ id, wait: 1 }); if (j.state !== 'waiting') return i + 1; } return 0; };
ok(await wait10(20) === 0 && /大约 1 分钟/.test(j.error), '三分多钟：还在等', j);
skew += 120000; [s, j] = await re({ id, wait: 1 }); ok(j.state === 'waiting' && /大约 4 分钟/.test(j.error), '页面断过两分钟（这中间可能又开过新的）：从头数', j);
ok(await wait10(30) === 24, '满 4 分钟就换', j);
ok(j.state === 'done' && RC.dropbox.token.includes('AT-new') && calls.filter(c => c[0] === 'oauth').length === 1, '换上了，授权码只用了一次', j);
[s, j] = await call('copy', { item: 'A.mkv' }); ok(j.code !== 'switching', '换完马上能开新的', j);
await fresh(); JOBS = { 5: { group: 'tjb/9', dst: 'dropbox{Ab1}:auto', file: 'x.mkv' }, 6: { group: 'tjb/10', dst: 'dropbox3:auto', file: 'y.mkv' }, 7: { group: 'tjc/Z/1' } };
id = await start(); [s, j] = await re({ id, code: 'USER' }); ok(j.state === 'inuse' && j.n === 2, '还在列文件的也算在用', j);
[s, j] = await re({ id, stop: 1 });
ok(j.state === 'done' && JOBS[5].fin && JOBS[7].fin && !JOBS[6].fin, '停掉再换：只停用它的，别的 Dropbox 的接着传', [j, JOBS]);
await fresh(); JOBS = { 5: { group: 'tjb/9', dst: 'dropbox:auto', file: 'x.mkv' } }; id = await start(); await re({ id, code: 'USER' });
[s, j] = await re({ id, cancel: 1 }); ok(same(RC.dropbox, OLD()) && !TMP().length && !JOBS[5].fin, '不换了：临时的删掉，作业没停', j);
[s, j] = await re({ id, stop: 1 }); ok(j.state === 'failed' && same(RC.dropbox, OLD()) && !JOBS[5].fin, '不换了以后再叫：不会换，也不会去停作业', j);

// ── 两个页面、留下的临时远端 ──
await fresh(); JOBS = { 5: { group: 'tjb/9', dst: 'dropbox:auto', file: 'x.mkv' } };
const a = await start(), w2 = await load('two'), b2 = await start(w2);
[s, j] = await re({ id: a, code: 'USER' }); ok(j.state === 'inuse', '第一个页面准备好了');
[s, j] = await callOn(w2, 'dropbox-auth', { remote: 'dropbox', id: b2, code: 'TEAM' });
ok(j.at === 'lock' && j.code === 'switching' && calls.filter(c => c[0] === 'oauth').length === 1, '第二个页面被挡住，授权码没浪费', j);
[s, j] = await re({ id: a, stop: 1 }); ok(j.state === 'done' && RC.dropbox.token.includes('AT-new'), '第一个照样换成', j);
await fresh(); const oldId = (Date.now() - 3600e3).toString(36) + 'abcdefgh', newId = Date.now().toString(36) + 'abcdefgh';
RC['cuven-dbx-' + oldId] = OLD(); RC['cuven-dbx-' + newId] = OLD(); await start();
ok(TMP().join() === 'cuven-dbx-' + newId, '下次打开：没人要的清掉，刚建的（可能是另一个页面的）不动', TMP());
await fresh(); id = await start(); H = { keepTmp: 1 }; [s, j] = await re({ id, code: 'USER' }); ok(j.state === 'done' && j.left === 1, '临时的没删掉：照实说', j);
H = {}; await call('dropbox-auth', { tidy: 1 }); ok(!TMP().length && RC.dropbox.token.includes('AT-new'), '下次打开就清掉', TMP());
await fresh(); JOBS = { 5: { group: 'tjb/9', dst: 'dropbox:auto', file: 'x.mkv' } }; id = await start(); await re({ id, code: 'USER' });
[s, j] = await call('config', {}); ok(!JSON.stringify(j).includes('cuven-dbx-'), '设置里的远端列表不带临时的', j.remotes);

// ── 不该做的 ──
await fresh();
[s, j] = await call('dropbox-auth', { remote: 'dropbox2', start: 1 }); ok(s === 400, '锁住的分类账号：不行', j);
[s, j] = await call('dropbox-auth', { remote: 'webdav', start: 1 }); ok(s === 400 && /不是 Dropbox/.test(j.error), '不是 Dropbox 的：不行', j);
[s, j] = await re({ id: '../x', code: 'USER' }); ok(s === 400 && same(RC.dropbox, OLD()), '编号乱写：不行', j);
let r = await worker.fetch(new Request('https://transfer.cuven.us/api/panel', { method: 'POST', body: JSON.stringify({ op: 'dropbox-auth', body: { remote: 'dropbox', start: 1 } }) }), env);
ok(r.status === 401, '没登录：不行');
[s, j] = await call('ping'); ok(j.caps.includes('reauth'), 'ping 的 caps 有 reauth');

out.push(JSON.stringify([...env.kv]));
const leak = out.filter(x => /AT-|RT-|csec|boss@example|old@example|SECRET-IN/.test(x));
ok(!leak.length, '令牌、Secret、邮箱：回包、KV、日志里都没有', leak.slice(0, 3));
log(fail ? `✗ 重新授权 ${pass} 项通过，${fail} 项失败` : `✓ 重新授权 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
