// [921] Dropbox Business 团队令牌：about 碰上「整个团队的令牌」自己补上 impersonate（找授权的管理员、照 rclone 的路验权限、
// config/update + fscache/clear、再问一次），缺权限说缺哪个、不改 rclone，10 分钟内不重试；面板「添加 Dropbox」认出团队令牌带上 impersonate。
// rclone rc 和 Dropbox 的接口都是模拟的：团队令牌的远端没设 impersonate 时，about 回 Dropbox 原话的那条错
import { pathToFileURL, fileURLToPath } from 'node:url';
import { createHmac, randomBytes } from 'node:crypto';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };

const TEAM_ERR = 'about call failed: Error in call to API function "users/get_space_usage": This API function operates on a single Dropbox account, but the OAuth 2 access token you provided is for an entire Dropbox Business team.';
const SECRET = 'CSEC-very-secret', RT = 'RT-refresh-secret';
// rclone 里的远端：team = 用团队令牌建的；令牌早就过期（要先续）
const RC = {
  dropbox: { type: 'dropbox', client_id: 'cid', client_secret: SECRET, team: 1,
             token: JSON.stringify({ access_token: 'AT-old', token_type: 'bearer', refresh_token: RT, expiry: '2020-01-01T00:00:00Z' }) },
  dropbox3: { type: 'dropbox', client_id: 'cid', client_secret: SECRET, team: 1,
              token: JSON.stringify({ access_token: 'AT-live', token_type: 'bearer', refresh_token: RT, expiry: '2099-01-01T00:00:00.123456789Z' }) },
  dropbox4: { type: 'dropbox', client_id: 'cid', client_secret: SECRET,
              token: JSON.stringify({ access_token: 'AT-user', token_type: 'bearer', refresh_token: RT, expiry: '2099-01-01T00:00:00Z' }) }
};
const IMP = {};                      // 远端 → config/update 写进去的 impersonate
const DBX = { teamInfo: true, membersRead: true, teamData: true, refreshOk: true,
  members: [{ profile: { team_member_id: 'dbmid:BOSS', email: 'boss@example.com', status: { '.tag': 'active' } }, role: { '.tag': 'team_admin' } }] };
const GOOD = new Set(['Bearer AT-new', 'Bearer AT-live', 'Bearer AT-fresh']);
let calls = [];
const okj = o => new Response(JSON.stringify(o), { status: 200 });
const miss = s => new Response(JSON.stringify({ error_summary: 'missing_scope/.', error: { '.tag': 'missing_scope', required_scope: s } }), { status: 401 });
globalThis.fetch = async (url, init) => {
  const u = new URL(url), h = init.headers || {};
  const body = typeof init.body === 'string' ? init.body : '';
  if (u.hostname === 'api.dropbox.com') {          // OAuth：换码 / 续令牌
    const q = new URLSearchParams(body);
    calls.push(['oauth', q.get('grant_type')]);
    if (h.Authorization !== 'Basic ' + btoa('cid:' + SECRET)) return new Response('{"error":"invalid_client"}', { status: 400 });
    if (q.get('grant_type') === 'refresh_token')
      return DBX.refreshOk && q.get('refresh_token') === RT ? okj({ access_token: 'AT-new', token_type: 'bearer', expires_in: 14400 })
        : new Response('{"error":"invalid_grant","error_description":"refresh token is malformed"}', { status: 400 });
    if (q.get('code') === 'TEAMCODE') return okj({ access_token: 'AT-fresh', token_type: 'bearer', expires_in: 14400, refresh_token: 'RT2', team_id: 'dbtid:T', uid: '1', scope: 'members.read team_data.member files.content.write' });
    if (q.get('code') === 'USERCODE') return okj({ access_token: 'AT-user2', token_type: 'bearer', expires_in: 14400, refresh_token: 'RT3', account_id: 'dbid:U', uid: '2' });
    return new Response('{"error":"invalid_grant"}', { status: 400 });
  }
  if (u.hostname === 'api.dropboxapi.com') {
    const p = u.pathname.replace(/^\/2\//, ''), b = body ? JSON.parse(body) : null;
    calls.push(['dbx', p, h['Dropbox-API-Select-User'] || '']);
    if (!GOOD.has(h.Authorization)) return new Response('{"error_summary":"expired_access_token/","error":{".tag":"expired_access_token"}}', { status: 401 });
    switch (p) {
      case 'team/token/get_authenticated_admin':
        if (body) return new Response('bad body', { status: 400 });
        return DBX.teamInfo ? okj({ admin_profile: { team_member_id: 'dbmid:BOSS', email: 'boss@example.com', status: { '.tag': 'active' } } }) : miss('team_info.read');
      case 'team/members/list': return DBX.membersRead ? okj({ members: DBX.members, has_more: false }) : miss('members.read');
      case 'team/members/get_info_v2':
        if (!DBX.membersRead) return miss('members.read');
        return okj({ members_info: b.members.map(m => DBX.members.some(x => x.profile.email === m.email)
          ? { '.tag': 'member_info', profile: DBX.members.find(x => x.profile.email === m.email).profile, roles: [] } : { '.tag': 'id_not_found', id_not_found: m.email }) });
      case 'users/get_space_usage':
        if (!h['Dropbox-API-Select-User']) return new Response('{"error_summary":"team token"}', { status: 400 });
        return DBX.teamData ? okj({ used: 5, allocation: { '.tag': 'team', used: 5, allocated: 10 } }) : miss('team_data.member');
    }
    return new Response('{}', { status: 404 });
  }
  // rclone rc
  const p = u.pathname.slice(1), b = JSON.parse(init.body || '{}');
  calls.push(['rc', p, b]);
  if (h.Authorization !== 'Basic ' + btoa('admin:pw')) return new Response('no', { status: 401 });
  const name = String(b.fs || b.name || '').replace(/:.*$/, '');
  switch (p) {
    case 'core/version': return okj({ version: 'v1.71' });
    case 'config/listremotes': return okj({ remotes: Object.keys(RC).concat(['webdav', 'pikpak', 'dropbox2']) });
    case 'config/get': { const r = RC[b.name]; if (!r) return okj({}); const { team, ...cf } = r; return okj(Object.assign(cf, IMP[b.name] ? { impersonate: IMP[b.name] } : {})); }
    case 'config/update': IMP[b.name] = b.parameters.impersonate; return okj({});
    case 'config/create': return okj({});
    case 'fscache/clear': return okj({});
    case 'operations/about':
      if (RC[name] && RC[name].team && !IMP[name]) return new Response(JSON.stringify({ error: TEAM_ERR }), { status: 500 });
      if (name === 'pikpak') return okj({ total: 6e12, used: 1e12, free: 5e12 });
      return okj({ total: 1e13, used: 4e12, free: 6e12 });
  }
  return new Response('{"error":"nope"}', { status: 404 });
};
class KV { constructor() { this.m = new Map(); } async get(k) { return this.m.has(k) ? this.m.get(k) : null; } async put(k, v) { this.m.set(k, String(v)); } async delete(k) { this.m.delete(k); } }
const kv = new KV();
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', LINK_MIN_MB: '0', CFG: kv, RC_DROPBOX_MORE: 'dropbox3:,dropbox4:' };
const call = async (p, b) => {
  const r = await worker.fetch(new Request('https://transfer.cuven.us/api/link/' + p, { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: JSON.stringify(b || {}) }), env);
  return [r.status, await r.json()];
};
const realNow = Date.now; let skew = 0; Date.now = () => realNow() + skew;
const rcCalls = p => calls.filter(c => c[0] === 'rc' && c[1] === p);
const leak = s => [SECRET, RT, 'AT-old', 'AT-new', 'AT-live', 'boss@example.com'].filter(x => s.includes(x));

// ── 1. about：两个团队令牌的远端都自己补上，普通的不动 ──
let [s, j] = await call('about');
const d0 = j.dropboxes || [];
ok(s === 200 && d0.length === 3 && d0[0].remote === 'dropbox:' && d0[0].ok === 1 && d0[0].total === 1e13 && d0[0].free === 6e12 && d0[0].team === 1,
   'about：主目标的团队令牌补上以后读到用量，标 team: 1', d0[0]);
ok(d0[1].remote === 'dropbox3:' && d0[1].ok === 1 && d0[1].team === 1, 'about：更多目标里的团队令牌也补上', d0[1]);
ok(d0[2].remote === 'dropbox4:' && d0[2].ok === 1 && !d0[2].team, 'about：普通令牌的远端照旧', d0[2]);
ok(j.dropbox.ok === 1 && j.dropbox.team === 1 && j.pikpak.ok === 1 && !j.pikpak.team, 'about：dropbox 字段还是主目标，PikPak 不碰', j);
ok(IMP.dropbox === 'boss@example.com' && IMP.dropbox3 === 'boss@example.com' && !IMP.dropbox4, 'config/update 写进授权管理员的邮箱', IMP);
const up = rcCalls('config/update');
ok(up.length === 2 && up.every(c => Object.keys(c[2].parameters).join() === 'impersonate' && c[2].opt && c[2].opt.nonInteractive === true),
   'config/update 只改 impersonate，nonInteractive', up.map(c => c[2]));
ok(rcCalls('fscache/clear').length === 2, '每补一个清一次 rclone 的远端缓存');
ok(calls.filter(c => c[0] === 'oauth' && c[1] === 'refresh_token').length === 1, '过期的令牌先续（只有 dropbox 的过期了）');
ok(calls.some(c => c[0] === 'dbx' && c[1] === 'users/get_space_usage' && c[2] === 'dbmid:BOSS'), '以成员身份问过一次用量（Dropbox-API-Select-User）');
ok(!calls.some(c => c[0] === 'dbx' && c[1] === 'team/members/list'), '有 team_info.read：直接问授权的管理员，不列成员');
ok(leak(JSON.stringify(j)).length === 0, '回包里没有令牌、密钥、邮箱', leak(JSON.stringify(j)));
let [, pj] = await call('ping');
ok(leak(JSON.stringify(pj.errors || [])).length === 0, '最近的错误里没有令牌、密钥、邮箱', pj.errors);

// ── 2. 补好以后：about 直接读到，不再读设置 ──
calls = [];
[s, j] = await call('about');
ok(s === 200 && j.dropboxes.every(x => x.ok === 1 && !x.team) && rcCalls('config/get').length === 0, '补好以后：直接读到，不再碰设置', j.dropboxes);

// ── 3. 缺 members.read：说缺哪个、去哪儿改，不改 rclone ──
RC.dropbox5 = Object.assign({}, RC.dropbox3);
env.RC_DROPBOX_MORE = 'dropbox5:';
DBX.membersRead = false;
calls = [];
[s, j] = await call('about');
let e5 = (j.dropboxes || []).find(x => x.remote === 'dropbox5:') || {};
ok(e5.ok === 0 && e5.team === 1 && /members\.read/.test(e5.error) && /App Console/.test(e5.error) && /重新授权/.test(e5.error) && !IMP.dropbox5 && rcCalls('config/update').length === 0,
   '缺 members.read：说缺哪个，rclone 不改', e5);
ok(e5.code === 'team', '924：团队令牌缺权限 = team', e5);
// 10 分钟内不再试
calls = [];
DBX.membersRead = true;
[s, j] = await call('about');
e5 = (j.dropboxes || []).find(x => x.remote === 'dropbox5:') || {};
ok(e5.ok === 0 && /members\.read/.test(e5.error) && rcCalls('config/get').length === 0, '10 分钟内不再试：回上一次的原因', e5);
// 过了 10 分钟：权限补好了，这次补上
skew += 11 * 60 * 1000;
calls = [];
[s, j] = await call('about');
e5 = (j.dropboxes || []).find(x => x.remote === 'dropbox5:') || {};
ok(e5.ok === 1 && e5.team === 1 && IMP.dropbox5 === 'boss@example.com', '过了 10 分钟再试：补上了', e5);

// ── 4. 缺 team_data.member（以成员身份那一步） ──
RC.dropbox6 = Object.assign({}, RC.dropbox3);
env.RC_DROPBOX_MORE = 'dropbox6:';
DBX.teamData = false;
[s, j] = await call('about');
let e6 = (j.dropboxes || []).find(x => x.remote === 'dropbox6:') || {};
ok(e6.ok === 0 && /team_data\.member/.test(e6.error) && !IMP.dropbox6, '缺 team_data.member：说缺哪个，rclone 不改', e6);
DBX.teamData = true;

// ── 5. 没勾 team_info.read：列成员，只有一位管理员就是它；不止一位就说清楚 ──
RC.dropbox7 = Object.assign({}, RC.dropbox3);
env.RC_DROPBOX_MORE = 'dropbox7:';
DBX.teamInfo = false;
DBX.members.push({ profile: { team_member_id: 'dbmid:M2', email: 'm2@example.com', status: { '.tag': 'active' } }, role: { '.tag': 'member_only' } });
calls = [];
[s, j] = await call('about');
let e7 = (j.dropboxes || []).find(x => x.remote === 'dropbox7:') || {};
ok(e7.ok === 1 && IMP.dropbox7 === 'boss@example.com' && calls.some(c => c[0] === 'dbx' && c[1] === 'team/members/list'), '没有 team_info.read：列成员，唯一的管理员就是它', e7);
RC.dropbox8 = Object.assign({}, RC.dropbox3);
env.RC_DROPBOX_MORE = 'dropbox8:';
DBX.members.push({ profile: { team_member_id: 'dbmid:A2', email: 'a2@example.com', status: { '.tag': 'active' } }, role: { '.tag': 'team_admin' } });
[s, j] = await call('about');
let e8 = (j.dropboxes || []).find(x => x.remote === 'dropbox8:') || {};
ok(e8.ok === 0 && /不止一位管理员/.test(e8.error) && /team_info\.read/.test(e8.error) && !IMP.dropbox8, '不止一位管理员：要 team_info.read，不乱选', e8);
DBX.teamInfo = true;

// ── 6. 令牌续不上：说清楚，不改 ──
RC.dropbox9 = Object.assign({}, RC.dropbox);
env.RC_DROPBOX_MORE = 'dropbox9:';
DBX.refreshOk = false;
[s, j] = await call('about');
let e9 = (j.dropboxes || []).find(x => x.remote === 'dropbox9:') || {};
ok(e9.code === 'auth', '924：令牌续不上 = auth，要重新授权', e9);
ok(e9.ok === 0 && /续不上/.test(e9.error) && !IMP.dropbox9 && leak(e9.error).length === 0, '令牌续不上：说清楚、不漏密钥', e9);
DBX.refreshOk = true;

// ── 7. 补上了 rclone 还不认（老 rclone 缓存着）：说清楚 ──
RC.dropbox10 = Object.assign({}, RC.dropbox3);
env.RC_DROPBOX_MORE = 'dropbox10:';
const realUpdate = IMP;
let stuck = true;
const f0 = globalThis.fetch;
globalThis.fetch = async (url, init) => {
  const u = new URL(url);
  if (stuck && u.pathname === '/operations/about' && /dropbox10/.test(init.body)) return new Response(JSON.stringify({ error: TEAM_ERR }), { status: 500 });
  return f0(url, init);
};
[s, j] = await call('about');
let e10 = (j.dropboxes || []).find(x => x.remote === 'dropbox10:') || {};
ok(e10.ok === 0 && e10.team === 1 && /还没换过来/.test(e10.error) && realUpdate.dropbox10 === 'boss@example.com', '补上了 rclone 还不认：说过几分钟再看', e10);
globalThis.fetch = f0;

// ── 8. 面板「添加 Dropbox」：团队令牌带上 impersonate；普通令牌不带；缺权限 400 ──
const b64u = b => Buffer.from(b).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const pass_ = (key, o) => { const hh = b64u(JSON.stringify(o)); return hh + '.' + b64u(createHmac('sha256', key).update(hh).digest()); };
const tkt = pass_('k', { exp: realNow() + skew + 4 * 60 * 1000, sub: 'owner', n: randomBytes(12).toString('hex') });
let r = await worker.fetch(new Request('https://transfer.cuven.us/auth?t=' + tkt, { redirect: 'manual' }), env);
const ck = ((r.headers.get('set-cookie') || '').match(/tf_s=([^;]*)/) || [])[1];
ok(r.status === 302 && ck, '拿到面板会话', r.status);
const tokx = async (code) => {
  const rr = await worker.fetch(new Request('https://transfer.cuven.us/api/dropbox/token', { method: 'POST',
    headers: { 'content-type': 'application/json', cookie: 'tf_s=' + ck, origin: 'https://transfer.cuven.us' },
    body: JSON.stringify({ code: code, client_id: 'cid', client_secret: SECRET }) }), env);
  return [rr.status, await rr.json()];
};
[s, j] = await tokx('TEAMCODE');
ok(s === 200 && j.impersonate === 'boss@example.com' && JSON.parse(j.token).access_token === 'AT-fresh', '团队令牌：回 impersonate（授权的管理员）', j.impersonate);
[s, j] = await tokx('USERCODE');
ok(s === 200 && !('impersonate' in j) && JSON.parse(j.token).access_token === 'AT-user2', '个人令牌：照旧，不带 impersonate', j);
DBX.membersRead = false;
[s, j] = await tokx('TEAMCODE');
ok(s === 400 && j.team === 1 && /members\.read/.test(j.error) && !j.token, '团队令牌缺 members.read：400，说缺哪个，不给令牌', j);
DBX.membersRead = true;

// ── 9. 面板的脚本还能解析（团队令牌那几行在模板字符串里） ──
r = await worker.fetch(new Request('https://transfer.cuven.us/', { headers: { cookie: 'tf_s=' + ck } }), env);
const html = await r.text();
const scripts = [...html.matchAll(/<script(?![^>]*\bsrc=)[^>]*>([\s\S]*?)<\/script>/g)].map(m => m[1]);
let parsed = 0, perr = '';
for (const sc of scripts) { try { new Function(sc); parsed++; } catch (e) { perr = e.message; } }
ok(r.status === 200 && scripts.length > 0 && parsed === scripts.length && /prm\.impersonate = d\.impersonate/.test(html) && /team_data\.member/.test(html),
   '面板：脚本都能解析，带着 impersonate 和团队账号的说明', perr);

Date.now = realNow;
console.log(fail ? `✗ 团队令牌 ${pass} 项通过，${fail} 项失败` : `✓ 团队令牌 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
