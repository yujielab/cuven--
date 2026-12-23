// 「快速添加」（/v1/pool）的本机测试：Miniflare 跑真的 Worker + Durable Object，账户服务和外面的 Emby / Jellyfin 都是替身，
// Worker 发出去的每一个请求都落到 net() 里，出不了本机。
// 用法：node watch/test-pool.mjs watch/worker.js（test.mjs 会一起跑它；ONLY=<字> 只跑名字里有它的几段）
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
const { Miniflare, Response } = createRequire(path.join(process.cwd(), '/'))('miniflare');

const source = fs.readFileSync(process.argv[2], 'utf8');
let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 8000) => { for (const end = Date.now() + ms; ;) { const v = await f(); if (v || Date.now() > end) return v; await sleep(40); } };
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const KEY = Buffer.alloc(32, 7).toString('base64'), ADMIN = 'test-admin-key-0123456789abcdef';

/** 只给测试用的一扇窗：倒出存储；让池子坏几次；在「记下要往哪儿交」和「真的去交」中间停一下。线上的代码里没有 */
function windowed(s) {
  const put = (a, more, before) => { if (s.split(a).length !== 2) throw new Error('没找到 ' + a); s = s.replace(a, () => (before ? more + a : a + more)); };
  const dump = "return new Response(JSON.stringify([...(await this.ctx.storage.list())], (k, v) => (v instanceof Uint8Array ? 'bytes:' + v.toBase64() : v)));\n";
  put('  async act(op, b) {\n', "    if (op === 'dump') " + dump + "    if (op === 'age') { await this.ctx.storage.put('quota', this.quota = { ...this.quota, day: 1 }); return json({}); }\n");
  put('  async answer(op, b) {\n', "    if (op === 'dump') " + dump + "    if (op === 'trouble') { this.trouble = b; return json({}); }\n    if (this.trouble && this.trouble.op === op && this.trouble.times-- > 0) throw new Error('trouble');\n");
  put("  return await askPool(env, pool, libraries.length ? 'give' : 'list', ", '  if (GIVE_PAUSE) await new Promise(r => setTimeout(r, GIVE_PAUSE));\n', true);
  return s + '\nconst GIVE_PAUSE = 0;\n';
}
function quick(s, over) {
  for (const [name, v] of Object.entries(over)) {
    const re = new RegExp(`^const ${name} = [^;]+;`, 'm');
    if (!re.test(s)) throw new Error('没找到 ' + name);
    s = s.replace(re, `const ${name} = ${v};`);
  }
  return s;
}

// ———— 薄清单：照约定另写一份，不用 Worker 里的 ————
/** [编号, 剧?, TMDB, 靠片名认的?, 年份, 有海报?, 片名] */
const varint = v => { const out = []; let x = BigInt(v); do { const b = Number(x % 128n); x /= 128n; out.push(x ? b + 128 : b); } while (x); return out; };
const bitmap = l => Array.from({ length: Math.ceil(l.length / 8) }, (_, i) => l.slice(i * 8, i * 8 + 8).reduce((n, x, j) => n + (x ? 2 ** j : 0), 0));
function bytesOf(items, how) {
  const ids = items.map(i => String(i[0]));
  how ??= ids.every(k => /^(0|[1-9]\d*)$/.test(k) && BigInt(k) < 2n ** 53n) ? 0 : ids.every(k => /^[0-9a-f]{32}$/.test(k)) ? 1 : 2;
  const keys = how === 0 ? ids.flatMap((k, i) => { const d = BigInt(k) - (i ? BigInt(ids[i - 1]) : 0n); return varint(d >= 0n ? d * 2n : -d * 2n - 1n); })
    : how === 1 ? ids.flatMap(k => [...Buffer.from(k, 'hex')]) : ids.flatMap(k => [...varint(k.length), ...Buffer.from(k)]);
  return [1, ...varint(items.length), how, ...keys, ...bitmap(items.map(i => i[1])), ...items.flatMap(i => varint(i[2] || 0)), ...bitmap(items.map(i => i[3])),
    ...items.filter(i => !i[2]).flatMap(i => { const t = Buffer.from(i[6] ?? 'x'); return [...varint(i[4] || 0), i[5] ? 1 : 0, ...varint(t.length), ...t]; })];
}
const b64 = bytes => Buffer.from(bytes).toString('base64url'), pack = (items, how) => b64(bytesOf(items, how));
const topOf = items => createHash('sha256').update(items.slice(0, 60).map(i => i[0]).join(',')).digest('hex').slice(0, 8);
/** 拆出编号来（看先后用） */
function ids(list) {
  const b = Buffer.from(list, 'base64url');
  let at = 1;
  const num = () => { let v = 0n, m = 1n; for (;;) { const x = b[at++]; v += BigInt(x % 128) * m; m *= 128n; if (x < 128) return v; } };
  const n = Number(num()), how = b[at++], out = [];
  for (let i = 0, last = 0n; i < n; i++) {
    if (how === 0) { const z = num(); last += z % 2n ? -(z + 1n) / 2n : z / 2n; out.push(String(last)); }
    else if (how === 1) { out.push(b.subarray(at, at + 16).toString('hex')); at += 16; }
    else { const l = Number(num()); out.push(b.subarray(at, at + l).toString()); at += l; }
  }
  return out;
}
/** 几部有编号的电影：编号 a、a-1…（最新加入的在前） */
const films = (a, n) => Array.from({ length: n }, (_, i) => [a - i, 0, 50_000 + a - i, 0]);

// ———— 外面的世界 ————
const hosts = new Map(), wire = [];
async function net(req) {
  const u = new URL(req.url), h = Object.fromEntries(req.headers);
  wire.push({ url: req.url, host: u.host, path: u.pathname + u.search, h });
  const f = hosts.get(u.origin);
  return f ? await f(u, h, req) : new Response('error code: 1016', { status: 530 });
}
const J = (v, status = 200, headers = {}) => new Response(JSON.stringify(v), { status, headers: { 'Content-Type': 'application/json', ...headers } });
const LIBS = [['3', '电影', 'movies'], ['5', '剧集', 'tvshows'], ['7', '混合', ''], ['9', '音乐', 'music'], ['11', '家庭视频', 'homevideos'], ['12', 'MV', 'musicvideos'], ['13', '合集', 'boxsets']].map(([Id, Name, CollectionType]) => ({ Id, Name, CollectionType, Type: 'CollectionFolder' }))
  .concat([{ Id: '14', Name: '播放列表', Type: 'ManualPlaylistsFolder' }, { Id: '../x', Name: '编号不对', CollectionType: 'movies' }]);
let count = 0;
/** 一台假的 Emby / Jellyfin。person：加一个人，各有各的令牌、权限、看得见的库；over：按路径改它怎么回；others：拿别人的编号来问时怎么回 */
function server(origin, { kind = 'emby', id = 'srv' + ++count + 'abcdef0123', libs = LIBS, others = 'refuse' } = {}) {
  const s = { origin, kind, id, libs, others, people: [], over: {} };
  s.person = ({ see = null, policy = {} } = {}) => {
    const p = { userId: 'usr' + ++count + 'fedcba98', token: 'tok-' + ++count + '-abcdef01', see, policy: { IsDisabled: false, BlockedTags: [], AllowedTags: [], IncludeTags: [], BlockUnratedItems: [], MaxParentalRating: null, ...policy } };
    s.people.push(p);
    p.login = { kind, base: origin + (kind === 'emby' ? '/emby' : ''), serverId: id, userId: p.userId, token: p.token };
    return p;
  };
  hosts.set(origin, async (u, h, req) => {
    for (const [k, f] of Object.entries(s.over)) if (u.pathname.includes(k)) { const r = await f(u, h, req); if (r) return r; }
    const p = u.pathname.replace(/^\/emby(?=\/)/, '');
    if (p === '/System/Info/Public') return J({ Id: s.id, Version: kind === 'emby' ? '4.10.3.0' : '12.4.0', ServerName: 'Grandma NAS' });
    const got = /Token="([^"]+)"/.exec(h.authorization || '')?.[1], me = s.people.find(x => x.token === got);
    if (!me) return new Response('Access token is invalid', { status: 401 });
    const [, want, views] = /^\/Users\/([^/]+)(\/Views)?$/.exec(p) || (kind === 'jellyfin' && p === '/UserViews' ? [0, u.searchParams.get('userId'), true] : []);
    if (!want) return new Response('x', { status: 404 });
    let who = me;
    if (want !== me.userId) {
      if (s.others === 'refuse' || (views && s.others === 'look')) return new Response('Forbidden', { status: 403 });
      if (s.others === 'look') who = s.people.find(x => x.userId === want);
    }
    return views ? J({ Items: s.libs.filter(l => !who.see || who.see.includes(l.Id)) }) : J({ Id: who.userId, Name: 'grandpa', Policy: who.policy });
  });
  return s;
}

// ———— 起 Worker ————
const logs = [];
let tick = 0;
function start(script, { bindings = {}, knocks = 1000, pool = true, dir } = {}) {
  const sql = className => ({ className, useSQLite: true });
  const mf = new Miniflare({
    modules: true, script, compatibilityDate: '2026-07-01', compatibilityFlags: ['global_fetch_strictly_public', 'enable_request_signal'],
    durableObjects: { WATCH: sql('WatchRoom'), INBOX: sql('WatchInbox'), VAULT: sql('ServerVault'), SERVERS: sql('ServerIndex'), ...(pool ? { POOL: sql('ServerPool') } : {}) },
    ...(dir ? { durableObjectsPersist: dir } : {}),
    bindings: { WATCH_ADMIN_KEY: ADMIN, VAULT_KEY: KEY, ...bindings },
    ratelimits: { KNOCK: { namespace_id: '1', simple: { limit: knocks, period: 60 } } },
    outboundService: net,
    handleRuntimeStdio(out, err) { for (const s of [out, err]) s.on('data', d => logs.push(String(d))); },
    serviceBindings: { SECURITY: async req => {
      const t = /^Bearer u-(\w+)/.exec(req.headers.get('Authorization') || '');
      return t ? J({ user: { id: 'acc_' + t[1], name: t[1] } }) : J({ error: 'unauthorized' }, 401);
    } },
  });
  const c = {
    mf,
    async call(method, p, who, body, headers = {}) {
      const r = await mf.dispatchFetch('https://watch.cuven.us' + p, { method, headers: { ...(who ? { Authorization: 'Bearer u-' + who } : {}), ...headers }, ...(body == null ? {} : { body: typeof body === 'string' ? body : JSON.stringify(body) }) });
      const raw = await r.text();
      let data = null;
      try { data = JSON.parse(raw); } catch {}
      return { status: r.status, raw, data, err: data?.error, libs: data?.libraries };
    },
    consent(who, version = 2, withdrawn) { return c.call('PUT', '/v1/servers', who, { consent: { version, at: Date.now(), withdrawn } }); },
    /** 把一台交给保管处（时刻一次比一次新）、移除 */
    save(who, login, over = {}) { return c.call('PUT', '/v1/servers/ab12cd34', who, { ...login, name: 'Grandma NAS', username: 'grandpa', password: 'hunter2 horse', version: '4.10.3.0', updated: Date.now() + ++tick, lan: false, ...over }); },
    remove(who) { return c.call('DELETE', '/v1/servers/ab12cd34?at=' + (Date.now() + ++tick), who); },
    /** 同意、交一台 */
    async join(who, login, over) { await c.consent(who); return await c.save(who, login, over); },
    find: (who, login) => c.call('POST', '/v1/pool/find', who, { server: login }),
    open: (who, login) => c.call('POST', '/v1/pool/open', who, { server: login }),
    look: (who, at = 'ab12cd34') => c.call('GET', '/v1/pool/' + at, who),
    /** 交几个库：{ 库: [几条] }；end：这几个库就这么多 */
    give: (who, libs, end = false, at = 'ab12cd34') => c.call('PUT', '/v1/pool/' + at, who, { libraries: Object.entries(libs).map(([id, l]) => ({ id, end, list: Array.isArray(l) ? pack(l) : l })) }),
    async inside(ns, name, op, data = {}) { const n = await mf.getDurableObjectNamespace(ns); return await n.get(n.idFromName(name)).fetch('https://in/' + op, { method: 'POST', body: JSON.stringify(data) }); },
    async dump(ns, name) { return Object.fromEntries(await (await c.inside(ns, name, 'dump')).json()); },
    vault: who => c.dump('VAULT', 'vault:acc_' + who),
    /** 这个人往哪个池交过 */
    async pool(who, at = 'ab12cd34') { return (await c.vault(who)).pools?.[at]?.pool; },
  };
  return c;
}

const base = windowed(source);
const M = start(quick(base, { SMALL_TIMEOUT: 1500, CHECK_SOON: 3600_000 }));      // 监控不来掺和：数得清去问了几次
const asked = (s, from = 0) => wire.slice(from).filter(x => x.host === new URL(s.origin).host);

const parts = {
  async '交上来，别人直接拉'() {
    const s = server('https://nas.example.com'), a = s.person(), b = s.person(), movies = films(1204, 4), shows = [[88, 1, 1399, 0], [87, 1, 0, 0, 2026, 1, '剧一']];
    await M.join('ann', a.login); await M.consent('ben');
    ok(same((await M.find('ben', b.login)).data, { found: false }) && (await M.open('ben', b.login)).err === 'pool_empty' && same((await M.look('ann')).data, { libraries: {} }), '还没有人交过：没有');
    const r = await M.give('ann', { 3: movies, 5: shows }), at = r.libs?.[3]?.at;
    ok(r.status === 200 && Math.abs(at - Date.now()) < 5000 && same(r.libs, { 3: { at, n: 4, top: topOf(movies) }, 5: { at, n: 2, top: topOf(shows) } }) && same((await M.look('ann')).libs, r.libs), '交上来：回每个库什么时候、几条、前 60 条的散列');
    ok(same((await M.find('ben', { kind: 'emby', base: 'https://NAS.example.com', serverId: s.id.toUpperCase() })).data, { found: true }), '有了。结尾带不带 /emby、大小写不一样，都是同一台');
    const o = await M.open('ben', b.login);
    ok(same(o.libs, [{ id: '3', name: '电影', type: 'movies', at, list: pack(movies) }, { id: '5', name: '剧集', type: 'tvshows', at, list: pack(shows) }, { id: '7', name: '混合', type: 'mixed' }]), '另一个人登录得上：照 TA 自己看到的先后和名字，一条不差；没交过的库也列着。音乐、家庭视频、合集、播放列表不在里面');
    await M.save('ben', b.login);
    ok(same((await M.open('ben', { id: 'ab12cd34' })).libs, o.libs), '保管处里已经有的那台：用存着的登录');
    ok((await M.open('ann', { id: 'ab12cd35' })).err === 'bad_pool' && (await M.look('ann', 'ab12cd35')).err === 'bad_pool' && (await M.give('ann', { 3: movies }, false, 'ab12cd35')).err === 'bad_pool', '保管处里没有的那台：不行');
    const more = await M.call('PUT', '/v1/pool/ab12cd34', 'ann', { libraries: [{ id: '3', name: 'x', type: 'music', end: false, list: pack(movies), extra: { a: 1 } }] });
    ok(more.status === 200 && more.libs[3].top === topOf(movies) && same((await M.open('ben', b.login)).libs.map(l => l.name + l.type), ['电影movies', '剧集tvshows', '混合mixed']), '多带了名字、种类：不看');
    ok((await M.look(null)).status === 401 && (await M.call('DELETE', '/v1/pool/ab12cd34', 'ann')).status === 404 && (await M.call('GET', '/v1/pool/find', 'ann')).status === 404 && (await M.call('GET', '/v1/pool/zz', 'ann')).status === 404, '没登录 401；没有的接口 404');
    ok(wire.filter(x => x.path.includes('/Users/')).every(x => x.h['user-agent'] === 'CuvenMax-Cloud/1' && !/Device=/.test(x.h.authorization)) && asked(s).every(x => !/Items/.test(x.path)), '报自己的名字；只问是谁、看得见哪几个库，不去翻库');
    // 存着什么
    const name = await M.pool('ann'), dump = await M.dump('POOL', 'pool:' + name), text = JSON.stringify(dump), v = JSON.stringify(await M.vault('ann'));
    ok(Object.keys(dump).sort().join() === 'l:3,l:5' && Object.keys(dump['l:3']).sort().join() === 'at,list,n,top,who' && /^bytes:A[Q-Za-f]/.test(dump['l:3'].list) && ![s.id, a.userId, a.token, 'nas.example', '剧一', '电影', 'acc_', 'ann'].some(x => text.includes(x)), '池里只有代号、时刻、几条、散列和密文：搜不到地址、令牌、名字、片名、账户');
    ok(![s.id, a.userId, a.token, 'nas.example', '电影', '剧集'].some(x => v.includes(x)) && /"p:ab12cd34":"bytes:/.test(v), '保管处记着的看得见哪几个库，也是密文');
    ok(dump['l:3'].who === dump['l:5'].who && /^[A-Za-z0-9_-]{16}$/.test(dump['l:3'].who) && !name.includes('nas'), '是谁交的：一个随便起的代号');
  },

  async '薄清单：几种写法'() {
    const s = server('https://format.example.com'), a = s.person(), who = 'fay';
    await M.join(who, a.login);
    const back = async (items, how) => { const r = await M.give(who, { 3: pack(items, how) }, true); return r.status === 200 && r.libs[3].top === topOf(items) && (await M.open(who, a.login)).libs[0].list; };
    // 约定里的那个例子：App 那边照着对
    const example = [[1204, 0, 27205, 0], [1198, 1, 101, 1], [990017, 0, 0, 0, 0, 0, 'Film é'], [12, 0, 550, 0]];
    ok(await back(example) === 'AQQA6BILptp46ex4AsXUAWUApgQCAAAHRmlsbSDDqQ' && topOf(example) === 'cab89df6', '例子：' + pack(example) + ' ' + topOf(example));
    const hex = Array.from({ length: 9 }, (_, i) => [createHash('md5').update('x' + i).digest('hex'), i % 2, i % 3 ? 7e9 + i : 0, i % 3 === 1, 1999, 1, '片 ' + i]);
    ok(await back(hex) === pack(hex) && bytesOf(hex)[2] === 1, 'Jellyfin 的 32 位编号：各 16 个字节');
    const big = [['9007199254740991', 0, 9007199254740991, 1], ['0', 1, 1, 0], ['9007199254740990', 0, 2 ** 40, 0]];
    ok(await back(big) === pack(big), '很大的数：一位不差');
    const odd = [['007', 0, 5, 0], ['Ab-9', 1, 6, 0], ['9007199254740992', 0, 7, 0], ['8', 0, 8, 0]];
    ok(await back(odd) === pack(odd) && bytesOf(odd)[2] === 2, '有前导 0 的、别的写法混着的');
    ok(await back(films(500, 9), 2) === pack(films(500, 9)), '用费地方的写法交来的：换成最省的存');
    ok(await back([[1, 0, 0, 0, 2020, 1, 'a\u0000b\u202ec\n d'], [2, 0, 0, 0, 99999, 0, '好'.repeat(200)]]) === pack([[1, 0, 0, 0, 2020, 1, 'a b c d'], [2, 0, 0, 0, 0, 0, '好'.repeat(200)]]), '片名里的控制字符去掉；年份不像话的当不知道；600 个字节的片名收得下');
    await M.give(who, { 5: films(1, 1) });
    ok(await back([]) === 'AQAA', '空的库：就是没有');
    // 写错的
    const good = bytesOf(films(9, 2)), t = (...x) => bytesOf([[1, 0, 0, 0, 0, 0, 'abc']]).slice(0, -6).concat(x), bad = {
      没有: undefined, 空的: '', 不是字: 5, 数组: [pack(films(9, 2))], 别的字符: pack(films(9, 2)) + '*', 标准的base64: 'AQ+/', 版本不对: b64([2, ...good.slice(1)]), 多一个字节: b64([...good, 0]), 少一个字节: b64(good.slice(0, -1)), 只有版本: b64([1]),
      写着很多条: b64([1, 0xff, 0xff, 3, 0]), 三百零一条: pack(films(9999, 301)), 编号重复: pack([[5, 0, 1, 0], [6, 0, 2, 0], [5, 0, 3, 0]]), 编号是负的: b64([1, 1, 0, 1, 0, 1, 0]), 编号太大: pack([['9007199254740992', 0, 1, 0]], 0), TMDB太大: pack([[1, 0, 2n ** 53n, 0]]),
      数没有头: b64([1, 1, 0, ...Array(12).fill(255), 0]), 写法不认得: b64([1, 1, 3, 1, 65, 0, 1, 0]), 编号是网址: pack([['https://x', 0, 1, 0]], 2), 编号带控制字符: pack([['a\n', 0, 1, 0]], 2), 编号空的: pack([['', 0, 1, 0]], 2), 编号太长: pack([['a'.repeat(65), 0, 1, 0]], 2),
      没有编号却说是认出来的: pack([[1, 0, 0, 1, 0, 0, 'a']]), 海报不是一或零: b64(t(0, 2, 1, 97)), 片名空的: b64(t(0, 0, 0)), 片名只有控制字符: b64(t(0, 0, 2, 1, 2)), 片名不是UTF8: b64(t(0, 0, 2, 0xc3, 0x28)), 片名太长: pack([[1, 0, 0, 0, 0, 0, 'a'.repeat(601)]]) };
    ok((await back(films(9, 2))) && good.length > 8 && b64(t(0, 0, 3, 97, 98, 99)) === pack([[1, 0, 0, 0, 0, 0, 'abc']]), '（对照：没写错的收）');
    const before = (await M.look(who)).raw, codes = [];
    for (const [k, list] of Object.entries(bad)) { const r = await M.call('PUT', '/v1/pool/ab12cd34', who, { libraries: [{ id: '5', end: true, list: pack(films(7, 1)) }, { id: '3', end: true, list }] }); if (r.status !== 400 || r.err !== 'bad_pool') codes.push(k + ' ' + r.status); }
    ok(!codes.length && (await M.look(who)).raw === before, `写错的 ${Object.keys(bad).length} 种：整次不收，别的库也不写 ${codes.join('；')}`);
    await M.inside('VAULT', 'vault:acc_' + who, 'age');
    const shape = [{}, { libraries: null }, { libraries: [] }, { libraries: {} }, { libraries: [null] }, { libraries: ['3'] }, { libraries: [{ list: pack(films(1, 1)) }] }, { libraries: [{ id: '../3', list: pack(films(1, 1)) }] }, { libraries: [{ id: ['3'], list: pack(films(1, 1)) }] }, { libraries: Array(2).fill({ id: '3', list: pack(films(1, 1)) }) },
      { libraries: Array.from({ length: 41 }, (_, i) => ({ id: String(i), list: pack(films(1, 1)) })) }];
    ok((await Promise.all(shape.map(b => M.call('PUT', '/v1/pool/ab12cd34', who, b)))).every(r => r.err === 'bad_pool') && (await M.look(who)).raw === before, '不成样子的、同一个库交两遍的、一次 41 个库的：不收');
    const huge = await M.call('PUT', '/v1/pool/ab12cd34', who, { libraries: [{ id: '3', end: true, list: 'A'.repeat(201 * 1024) }] });
    ok(huge.status === 413 && huge.err === 'too_large' && (await M.call('POST', '/v1/pool/open', who, { server: a.login, x: 'x'.repeat(70_000) })).status === 413, '一次最多 200 KB；别的几条照旧 64 KB');
    // 名字很长、一条编号都没有的：最大的样子也存得下
    const full = i => Array.from({ length: 200 }, (_, n) => [`${i}-${n}-${'k'.repeat(40)}`, 0, 0, 0, 2020, 1, '名'.repeat(199)]);
    const one = await M.give(who, { 7: full(1) }, true), two = await M.give(who, { 7: full(2) });
    ok(one.status === 200 && two.libs[7].n === 300 && same(ids((await M.open(who, a.login)).libs[2].list), full(2).concat(full(1).slice(0, 100)).map(x => x[0])), '最大的样子：两次交满 300 条，读得回来');
  },

  async '合并'() {
    const s = server('https://merge.example.com'), a = s.person(), who = 'mia', list = async (id = '3') => ids((await M.open(who, { id: 'ab12cd34' })).libs.find(l => l.id === id).list), of = l => l.map(i => String(i[0]));
    await M.join(who, a.login);
    await M.give(who, { 3: films(100, 50) });
    await M.give(who, { 3: films(103, 10) });
    ok(same(await list(), of(films(103, 53))), '新的一段放前面，原来的接着，不重复');
    const less = films(103, 10).filter(i => i[0] !== 101 && i[0] !== 97);
    await M.give(who, { 3: less });
    ok(same(await list(), of(films(103, 53).filter(i => i[0] !== 101 && i[0] !== 97))), '新的一段里该有却没有的：服务器上拿掉了，丢掉');
    await M.give(who, { 3: films(900, 20) });
    ok(same((await list()).slice(0, 21), [...of(films(900, 20)), '103']), '一条都对不上：原来的整个接在后面');
    await M.give(who, { 3: films(900, 5) }, true);
    ok(same(await list(), of(films(900, 5))), 'end：就这么多，整个换掉');
    await M.give(who, { 3: films(5000, 300) }); await M.give(who, { 3: films(5010, 20) });
    ok((await M.look(who)).libs[3].n === 300 && same(await list(), of(films(5010, 300))), '最多 300 条，丢最后面的');
    // 剧添了一集，从很后面跳到最前面
    const show = n => [n, 1, 60_000 + n, 0], old = Array.from({ length: 300 }, (_, i) => show(i + 1)), now = [show(200), ...old.slice(0, 59)];
    await M.give(who, { 5: old }); await M.give(who, { 5: now });
    ok(same(await list('5'), of([show(200), ...old.filter(i => i[0] !== 200)])), '剧从第 200 位跳到最前面：中间的都还在，不重复');
    await M.give(who, { 5: [show(300), ...old.slice(0, 9), ...old.slice(10, 20)] });
    ok(same(await list('5'), of([show(300), ...old.slice(0, 9), ...old.slice(10, 20), ...old.slice(20, 299).filter(i => i[0] !== 200)])), '……同时又拿掉了一部：只丢那一部');
    // 跳过来的正好排在这一段的末尾，或者只交了一两条：接不上，一部都不丢
    await M.give(who, { 5: old }, true);
    const jumped = [...Array.from({ length: 19 }, (_, i) => show(1001 + i)), show(150)];
    await M.give(who, { 5: jumped });
    ok(same(await list('5'), of([...jumped, ...old.filter(i => i[0] !== 150)]).slice(0, 300)), '跳到前面的排在最后一条：中间还在的不丢');
    await M.give(who, { 5: old }, true); await M.give(who, { 5: [show(250)] });
    ok(same(await list('5'), of([show(250), ...old.filter(i => i[0] !== 250)])), '只交了一条：不拿它当界线');
    // 没说完的空清单
    const was = (await M.look(who)).raw;
    await M.give(who, { 3: [] });
    ok((await M.look(who)).raw === was, '空的、又没说就这么多：等于没交');
    await M.give(who, { 3: [], 5: [] }, true);
    ok(same(Object.values((await M.look(who)).libs).map(l => l.n), [0, 0]) && !(await M.find(who, a.login)).data.found && (await M.open(who, a.login)).err === 'pool_empty', '库空了：记着是空的；全是空的就当没有');
  },

  async '只给登录得上的人'() {
    const s = server('https://gate.example.com'), a = s.person(), b = s.person(), who = 'gil', open = login => M.open('hal', { ...b.login, ...login });
    await M.join(who, a.login); await M.give(who, { 3: films(9, 9) }); await M.consent('hal');
    ok((await open({})).status === 200, '（对照：登录得上的拉得到）');
    ok((await open({ token: 'tok-guessed-00000' })).err === 'pool_refused', '令牌不对：不给');
    for (const [others, why] of [['refuse', '服务器不许'], ['own', '回的是令牌自己那个人'], ['look', '看得到那个人，看不到 TA 的库（Jellyfin）']]) { s.others = others; ok((await open({ userId: a.userId })).err === 'pool_refused', '拿别人的编号来，' + why + '：不给'); }
    const from = wire.length;
    ok((await open({ serverId: 'srvsomebodyelse' })).err === 'pool_unreachable' && asked(s, from).length === 1 && !asked(s, from)[0].h.authorization, '不是这台：不给，令牌也没交出去');
    // 服务器怎么说不行
    const says = { 401: 'pool_refused', 403: 'pool_refused', 500: 'pool_unreachable', 404: 'pool_refused' };
    for (const p of ['/System/', '/Users/' + b.userId, '/Views']) for (const [code, want] of Object.entries(says)) {
      s.over = { [p]: u => (p === '/Users/' + b.userId && u.pathname.endsWith('/Views') ? null : new Response('no', { status: Number(code) })) };
      const r = await open({}), expect = code === '404' && p !== '/Users/' + b.userId ? 'pool_unreachable' : want;
      if (r.status !== 422 || r.err !== expect) ok(false, `${p} 回 ${code}：${r.err}`);
    }
    s.over = { '/System/': () => new Response('<html>Just a moment', { status: 403, headers: { 'cf-mitigated': 'challenge' } }) };
    const wall = await open({});
    s.over = { '/Users/': () => new Response('<html>Just a moment', { status: 503, headers: { 'cf-mitigated': 'challenge' } }) };
    ok(wall.err === 'pool_refused' && (await open({})).err === 'pool_refused', '401、403、404、500、人机验证：都不给');
    s.over = { '/Users/': () => new Response('<html>hi') };
    const page = await open({});
    s.over = { '/Views': () => J({ Items: 'x' }) };
    ok(page.err === 'pool_unreachable' && (await open({})).err === 'pool_unreachable', '回的不是该有的东西：不给');
    s.over = { '/System/': async () => { await sleep(3000); return null; } };
    ok((await open({})).err === 'pool_unreachable' && (await open({ base: 'https://gone.example.com' })).err === 'pool_unreachable', '太慢的、连不上的：不等');
    // 跳转
    hosts.set('https://evil.example.net', u => J(u.pathname.includes('System') ? { Id: s.id } : u.pathname.includes('Views') ? { Items: LIBS } : { Id: b.userId, Policy: {} }));
    const at = wire.length, away = {};
    for (const p of ['/System/', '/Users/' + b.userId, '/Views']) { s.over = { [p]: u => new Response(null, { status: 302, headers: { Location: 'https://evil.example.net' + u.pathname } }) }; away[p] = (await open({})).err; }
    const there = wire.slice(at).filter(x => x.host === 'evil.example.net');
    ok(Object.values(away).every(e => e === 'pool_unreachable') && there.length >= 3 && there.every(x => !x.h.authorization && !x.h['x-emby-token'] && !JSON.stringify(x).includes(b.token)), '跳到别的主机：不算，令牌没跟过去');
    s.over = {};
    // 只记着保管处里有这一台，不等于登录得上
    await M.consent('ivy'); await M.save('ivy', { ...b.login, token: 'tok-guessed-00001' });
    ok((await M.look('ivy')).err === 'pool_refused' && (await M.give('ivy', { 3: films(1, 1) }, true)).err === 'pool_refused' && (await M.look(who)).libs[3].n === 9, '登录不上的：池里有哪几个库也看不到，也交不进来');
  },

  async '只给看得见的库；有限制的不给也不收'() {
    const s = server('https://some.example.com'), a = s.person(), kid = s.person({ see: ['5', '9'] }), who = 'jon';
    await M.join(who, a.login); await M.give(who, { 3: films(9, 9), 5: films(20, 5), 9: films(30, 3), 11: films(40, 4), 99: films(50, 5) });
    ok(same(Object.keys((await M.look(who)).libs), ['3', '5']), '只收看得见的电影、剧、混合库：音乐、家庭视频、没有的库丢掉');
    await M.join('kim', kid.login);
    const r = await M.open('kim', kid.login);
    ok(same(r.libs.map(l => [l.id, !!l.list]), [['5', true]]) && same(Object.keys((await M.look('kim')).libs), ['5']), '只看得见一个库的人：只拿得到那一个，也只知道有那一个');
    ok(same(Object.keys((await M.give('kim', { 3: films(1, 1), 5: films(21, 1) }, true)).libs), ['5']) && (await M.look(who)).libs[3].n === 9 && (await M.look(who)).libs[5].n === 1, '看不见的库也改不了');
    const none = s.person({ see: ['7'] });
    ok((await M.open('kim', none.login)).err === 'pool_empty', '看得见的库都没人交过：和没有一样');
    const limits = { 分级: { MaxParentalRating: 10 }, 分级是零: { MaxParentalRating: 0 }, 屏蔽的标签: { BlockedTags: ['x'] }, 只许的标签: { AllowedTags: ['kids'] }, 只许的标签Emby: { IncludeTags: ['kids'] }, 没分级的不许: { BlockUnratedItems: ['Movie'] }, 一个库里挑掉几个文件夹: { ExcludedSubFolders: ['1_2'] } }, bad = [];
    const n = JSON.stringify((await M.look(who)).libs);
    for (const [k, policy] of Object.entries(limits)) {
      const p = s.person({ policy }), w = 'lim' + Object.keys(limits).indexOf(k);
      await M.join(w, p.login);
      const got = [await M.open(w, p.login), await M.open(w, { id: 'ab12cd34' }), await M.look(w), await M.give(w, { 3: films(1, 1) }, true)];
      if (!got.every(x => x.status === 403 && x.err === 'pool_restricted') || (await M.vault(w)).pools) bad.push(k);
    }
    ok(!bad.length && JSON.stringify((await M.look(who)).libs) === n, '账户有限制的：拉不到、看不到有什么、也不收 ' + bad);
    const off = s.person({ policy: { IsDisabled: true } }), blank = s.person();
    blank.policy = undefined;
    ok((await M.open('kim', off.login)).err === 'pool_refused' && (await M.open('kim', blank.login)).err === 'pool_restricted', '停用的账户不行；服务器没说有没有限制：当有');
  },

  async 'Jellyfin'() {
    const s = server('https://jf.example.com', { kind: 'jellyfin', id: 'a'.repeat(32), libs: [{ Id: 'b'.repeat(32), Name: '电影', CollectionType: 'movies', Type: 'CollectionFolder' }, { Id: 'c'.repeat(32), Name: '混合', Type: 'CollectionFolder' }] }), a = s.person(), b = s.person(), key = 'd'.repeat(32);
    await M.join('lea', a.login); await M.give('lea', { ['b'.repeat(32)]: [[key, 0, 603, 0]], ['c'.repeat(32)]: [[key, 1, 0, 0, 2001, 0, '混着的']] }); await M.consent('max');
    const got = await M.open('max', b.login);
    ok(same(got.libs?.map(l => l.type), ['movies', 'mixed']) && got.libs.every(l => l.list) && asked(s).some(x => x.path === '/UserViews?userId=' + b.userId) && !asked(s).some(x => x.path.endsWith('/Views')) && asked(s).every(x => !x.h['x-emby-token']), '用 /UserViews 问；没写种类的是混合库');
    s.over = { '/UserViews': () => new Response('x', { status: 404 }) };
    ok(same((await M.open('max', b.login)).libs, got.libs), '老版本没有这一条：换旧的问');
    s.over = { '/UserViews': () => new Response('x', { status: 502 }) };
    const from = wire.length;
    ok((await M.open('max', b.login)).err === 'pool_unreachable' && !asked(s, from).some(x => x.path.endsWith('/Views')), '别的错：不换');
  },

  async '哪个池：地址、编号、种类'() {
    const s = server('https://one.example.com'), a = s.person(), twin = server('https://two.example.org', { id: s.id }), t = twin.person(), who = 'ned', has = async over => (await M.find(who, { ...a.login, ...over })).data.found;
    await M.join(who, a.login); await M.give(who, { 3: films(9, 9) });
    ok(await has({}) && await has({ base: s.origin }) && await has({ base: s.origin + ':443/EMBY/' }), '同一台');
    ok(!(await has(t.login)) && !(await has({ base: s.origin + ':8443' })) && !(await has({ kind: 'jellyfin' })) && !(await has({ serverId: 'other' })), '别的域名、端口、种类、编号：另一个池');
    ok((await M.open(who, t.login)).err === 'pool_empty', '编号一样、域名不一样的（别人克隆出来的）：拿不到');
    ok(!(await has({ base: s.origin + '/someone/emby' })) && !(await has({ base: s.origin + '/someone' })), '一个域名下另一个目录里的：另一个池');
    const n = wire.length, no = async (login, want) => { const r = [await M.find(who, { ...a.login, ...login }), await M.open(who, { ...a.login, ...login })]; return r.every(x => x.err === want) ? '' : JSON.stringify(login) + r.map(x => x.err || x.status); };
    const far = ['http://one.example.com', 'https://127.0.0.1', 'https://192.168.1.2:8920', 'https://8.8.8.8', 'https://[::1]', 'https://2130706433', 'https://nas.local', 'https://nas', 'https://x.lan', 'https://localhost'], ours = ['https://watch.cuven.us', 'https://CUVEN.us/emby', 'https://a.cuven.online', 'https://x.workers.dev', 'https://u:p@one.example.com', 'https://one.example.com/?x=1', 'ftp://one.example.com', 'one.example.com', '', null, {}];
    const slips = [...await Promise.all(far.map(b => no({ base: b }, 'pool_unreachable'))), ...await Promise.all(ours.map(b => no({ base: b }, 'bad_pool'))), ...await Promise.all([{ kind: 'webdav' }, { kind: 'plex' }, { serverId: '' }, { serverId: 'a/b' }, { serverId: ['x'] }].map(x => no(x, 'bad_pool')))].filter(Boolean);
    const sent = () => wire.slice(n).filter(x => x.host === 'one.example.com' || !x.host.includes('.example.'));
    ok(!slips.length && !sent().length, 'http、IP、家里的、Cuven 自己的、写错的：都不收，一个请求也没发出去 ' + slips.join('；'));
    const bad = await Promise.all([null, 'x', {}, { id: 'AB12CD34' }, { id: '../x' }, { id: {} }, { ...a.login, token: 'a\r\nb: ccccc' }, { ...a.login, token: null }, { ...a.login, userId: '../x' }].map(x => M.open('ned2', x)));
    ok(bad.every(r => r.err === 'bad_pool'), '登录写得不对：不收');
    await M.join('oz', a.login, { base: 'http://one.example.com' }); const plain = [await M.look('oz'), await M.give('oz', { 3: films(1, 1) }), await M.open('oz', { id: 'ab12cd34' })];
    await M.save('oz', a.login, { lan: true }); plain.push(await M.look('oz'));
    ok(plain.every(r => r.err === 'pool_unreachable') && !sent().length, '保管着的是 http 的、只在家里连得上的：不去问');
  },

  async '同意到第几版'() {
    const s = server('https://agree.example.com'), a = s.person(), all = w => Promise.all([M.find(w, a.login), M.open(w, a.login), M.open(w, { id: 'ab12cd34' }), M.look(w), M.give(w, { 3: films(3, 3) })]), no = l => l.every(r => r.status === 403 && r.err === 'consent_required');
    const n = wire.length;
    ok(no(await all('pam')) && !Object.keys(await M.vault('pam')).length, '没同意过：都不行，什么也没存');
    await M.consent('pam', 1); await M.save('pam', a.login);
    ok(no(await all('pam')) && !asked(s, n).length && (await M.call('GET', '/v1/servers', 'pam')).data.servers.length === 1, '只同意到第 1 版（以前点的）：保管照常，快速添加不行，也没去问那台服务器');
    await M.consent('pam', 2);
    ok((await M.give('pam', { 3: films(3, 3) })).status === 200 && (await M.call('GET', '/v1/servers', 'pam')).data.consent.version === 2, '同意到第 2 版：行了');
    await M.consent('pam', 1);
    ok((await M.call('GET', '/v1/servers', 'pam')).data.consent.version === 2 && (await M.look('pam')).status === 200, '别的设备上旧的 App 又交一次第 1 版：不退回去');
    const w = (await M.call('DELETE', '/v1/servers', 'pam')).data.withdrawn;
    ok(no(await all('pam')) && (await M.look('pam')).data.withdrawn === w, '关掉了：都不行，说得出是什么时候关的');
    await M.consent('pam', 1, w); await M.save('pam', a.login);
    ok(no(await all('pam')), '关掉以后只重新同意第 1 版：还是不行');
    ok((await Promise.all([3, 0, '2', [2], null].map(v => M.consent('pam', v)))).every(r => r.err === 'bad_consent'), '不认得的版本：不收');
  },

  async '移除、换地址、关掉、注销：只删这个人交的'() {
    const s = server('https://gone1.example.com'), alt = server('https://gone2.example.com', { id: s.id }), a = s.person(), b = s.person(), who = 'quin';
    alt.people.push(...s.people);
    await M.join('rex', b.login);
    const left = async () => Object.keys((await M.look('rex')).libs).join(), both = async () => { await M.join(who, a.login); await M.give(who, { 3: films(9, 9), 5: films(8, 8), 7: films(7, 7) }); await M.give('rex', { 5: films(8, 8) }); return await left(); };
    const cut = {
      移除: () => M.remove(who),
      换了线路: () => M.save(who, { ...a.login, base: alt.origin + '/emby' }),
      换成了另一台: () => M.save(who, { ...a.login, serverId: 'srvanother' }),
      后台替注销的账户删: () => M.call('DELETE', '/v1/admin/servers/acc_' + who, null, null, { 'X-Watch-Admin-Key': ADMIN }),
    };
    for (const [k, f] of Object.entries(cut)) {
      // 注销、移除过的再来一次
      const w = (await M.vault(who)).withdrawn;
      if (w) await M.consent(who, 2, w);
      const was = await both(), r = await f(), v = await M.vault(who);
      ok(was === '3,5,7' && r.status === 200 && await left() === '5' && !v.owed && !Object.keys(v.pools || {}).length && !v['p:ab12cd34'], `${k}：TA 交的删掉，别人后来交的留着；保管处也不再记着`);
    }
    const off = (await M.vault(who)).withdrawn;
    await M.consent(who, 2, off);
    ok(await both() === '3,5,7', '（重新打开，再交）');
    const w = (await M.call('DELETE', '/v1/servers', who)).data.withdrawn;
    ok(await left() === '5' && Object.keys(await M.vault(who)).sort().join() === 'quota,withdrawn', '关掉：TA 交的删掉，保管处只剩关掉的时刻和次数');
    await M.consent(who, 2, w);
    ok((await M.look(who)).err === 'bad_pool' && await both() === '3,5,7' && await left() === '3,5,7', '再打开：服务器和清单都要重新交，交了又有');
    await M.save(who, a.login, { name: '改个名字' });
    ok(await left() === '3,5,7', '只改了名字、令牌：不用删');
    const name = await M.pool('rex');
    await M.call('DELETE', '/v1/servers', who); await M.call('DELETE', '/v1/servers', 'rex');
    ok(!Object.keys(await M.dump('POOL', 'pool:' + name)).some(k => k.startsWith('l:')), '都走了：池里一个库都没有');
  },

  async '池子一时说不上话：过一会儿再说'() {
    const c = start(quick(base, { SMALL_TIMEOUT: 1500, OWED_RETRY: '[500, 700]', SAY_TIMEOUT: 1500, POOL_GONE: 600 })), s = server('https://later.example.com'), a = s.person(), b = s.person();
    await c.join('sue', a.login); await c.join('tom', b.login);
    await c.give('sue', { 3: films(9, 9), 7: films(7, 7) }); await c.give('tom', { 5: films(8, 8) });
    const name = await c.pool('sue'), left = async () => Object.keys((await c.look('tom')).libs).join(), trouble = (op, times) => c.inside('POOL', 'pool:' + name, 'trouble', { op, times });
    await trouble('forget', 2);
    const r = await c.remove('sue'), owed = (await c.vault('sue')).owed;
    ok(r.status === 200 && await left() === '3,5,7' && owed.pools.length === 1 && owed.pools[0].pool === name, '移除照样成功，记着还欠一句');
    ok(await until(async () => await left() === '5') && await until(async () => !(await c.vault('sue')).owed), '过一会儿自己再说，说成了就不再记着');
    await c.save('sue', a.login); await c.give('sue', { 3: films(9, 9) });
    await trouble('forget', 2);
    const w = (await c.call('DELETE', '/v1/servers', 'sue')).data.withdrawn;
    ok(w > 0 && await left() === '3,5' && Object.keys(await c.vault('sue')).sort().join() === 'owed,quota,withdrawn' && !JSON.stringify(await c.vault('sue')).includes('later.example'), '关掉时也一样：别的都删光了，只剩要去说的那一句');
    // 说成以前又打开、又交了：晚到的那一句只删以前的
    await c.consent('sue', 2, w); await c.save('sue', a.login); await c.give('sue', { 7: films(6, 6) });
    ok(await until(async () => await left() === '5,7') && await until(async () => !(await c.vault('sue')).owed), '这当中又打开、又交了新的：只删以前交的');
    ok(await until(async () => !Object.keys(await c.dump('POOL', 'pool:' + name)).some(k => k.startsWith('x:'))), '走了的代号过一会儿也删');
    // 交的时候池子坏了
    await trouble('give', 1);
    const e = await c.give('sue', { 3: films(1, 1) });
    ok(e.status === 500 && same(Object.keys(e.data), ['error', 'message']) && (await c.give('sue', { 3: films(1, 1) })).status === 200, '交的时候池子坏了：不说为什么，再交就好');
    await c.mf.dispose();
  },

  async '正交着的时候：移除、关掉、换了'() {
    const s = server('https://during.example.com'), a = s.person(), b = s.person(), gate = p => { let go; const seen = new Promise(r => { s.over[p] = async () => { r(); await new Promise(done => { go = done; }); return null; }; }); return { seen, go: () => { s.over = {}; go(); } }; };
    await M.join('uma', b.login);
    const cut = { 移除: w => M.remove(w), 关掉: w => M.call('DELETE', '/v1/servers', w), 换了地址: w => M.save(w, a.login, { base: 'https://elsewhere.example.com' }) };
    const left = async () => Object.keys((await M.look('uma')).libs).join();
    for (const [i, [k, f]] of Object.entries(cut).entries()) {
      const w = 'val' + i;
      await M.join(w, a.login);
      const g = gate('/Views'), going = M.give(w, { 3: films(3, 3) });
      await g.seen; await f(w); g.go();
      const r = await going, v = await M.vault(w);
      ok(r.status >= 400 && ['bad_pool', 'consent_required'].includes(r.err) && !await left() && !v['p:ab12cd34'] && !v.pools, `正验着时${k}：不收，什么也没记 ${r.err}`);
    }
    // 已经记下、还没交到
    const c = start(quick(base, { GIVE_PAUSE: 500 }));
    await c.join('uma', b.login);
    for (const [i, [k, f]] of Object.entries({ 移除: w => c.remove(w), 关掉: w => c.call('DELETE', '/v1/servers', w) }).entries()) {
      const w = 'wes' + i;
      await c.join(w, a.login);
      const going = c.give(w, { 3: films(3, 3) });
      await until(() => c.pool(w)); await f(w);
      const r = await going;
      ok(r.err === 'bad_pool' && !Object.keys((await c.look('uma')).libs).length, `已经在路上时${k}：晚到的不收 ${r.err}`);
    }
    await c.mf.dispose();
  },

  async '验过的记 12 小时'() {
    const c = start(quick(base, { POOL_TRUST: 1200, CHECK_SOON: 3600_000 })), s = server('https://trust.example.com'), a = s.person(), who = 'xia', times = async f => { const n = wire.length; await f(); return asked(s, n).length; };
    await c.join(who, a.login);
    const n = [await times(() => c.look(who)), await times(() => c.give(who, { 3: films(3, 3) })), await times(() => c.look(who))];
    ok(same(n, [3, 0, 0]), '问过一次（三个小请求），接着看、交都不再问 ' + n);
    ok(await times(() => c.open(who, { id: 'ab12cd34' })) === 3 && await times(() => c.open(who, a.login)) === 3, '拉的时候每次都现问');
    await sleep(1300);
    ok(await times(() => c.give(who, { 3: films(4, 4) })) === 3 && await times(() => c.give(who, { 3: films(5, 5) })) === 0, '过了时候：再问一次');
    await c.save(who, a.login);
    ok(await times(() => c.look(who)) === 3, '那一条改过：重新问');
    // 看得见的库少了：过了时候就不再给
    a.see = ['5'];
    ok(same(Object.keys((await c.look(who)).libs), ['3']), '（12 小时以内照上次问到的）');
    await sleep(1300);
    ok(!Object.keys((await c.look(who)).libs).length, '服务器不再让 TA 看那个库：过了时候也看不到了');
    // 监控已经知道令牌不行了：不再拿去问
    const old = start(quick(base, { CHECK_SOON: 50 })), b = s.person();
    await old.consent(who); s.over = { '/Items': () => new Response('no', { status: 401 }) };
    await old.save(who, b.login);
    await until(async () => (await old.call('GET', '/v1/servers', who)).data.servers[0].status.state === 'signin');
    ok(await times(async () => ok((await old.look(who)).err === 'pool_refused' && (await old.open(who, { id: 'ab12cd34' })).err === 'pool_refused', '监控那边令牌已经不认了：不行')) === 0, '……也不再拿它去问');
    await old.mf.dispose(); await c.mf.dispose();
  },

  async '一天几次；猜的数着'() {
    const c = start(quick(base, { POOL_OPENS_DAY: 3, POOL_PUTS_DAY: 4, POOL_LOOKS_DAY: 2, CHECK_SOON: 3600_000 }), { knocks: 5 }), s = server('https://limit.example.com'), a = s.person(), who = 'yan';
    await c.join(who, a.login); await c.give(who, { 3: films(3, 3) });
    const opens = [];
    for (const login of [a.login, { ...a.login, token: 'tok-wrong-000000' }, { id: 'ab12cd34' }, a.login]) opens.push((await c.open(who, login)).err || 'ok');
    ok(same(opens, ['ok', 'pool_refused', 'ok', 'rate_limited']), '拉：验不过的也算，满了 429 ' + opens);
    const puts = [];
    for (let i = 0; i < 4; i++) puts.push((await c.give(who, { 3: films(3 + i, 3) })).err || 'ok');
    ok(same(puts, ['ok', 'ok', 'ok', 'rate_limited']) && (await c.look(who)).status === 200 && (await c.look(who)).status === 200 && (await c.look(who)).status === 200, '交：满了 429；验过的看一眼不算');
    await c.consent('zed'); await c.save('zed', { ...a.login, token: 'tok-wrong-000000' });
    const looks = [], n = wire.length;
    for (let i = 0; i < 4; i++) looks.push((await c.look('zed')).err);
    ok(same(looks, ['pool_refused', 'pool_refused', 'rate_limited', 'rate_limited']) && asked(s, n).length === 6, '验不过的一遍遍来看：也有上限，不会一直去敲那台服务器');
    await c.inside('VAULT', 'vault:acc_' + who, 'age');
    ok((await c.open(who, a.login)).status === 200, '过了一天：重新数');
    const w = (await c.call('DELETE', '/v1/servers', 'zed')).data.withdrawn;
    await c.consent('zed', 2, w); await c.save('zed', { ...a.login, token: 'tok-wrong-000000' });
    ok((await c.look('zed')).status === 429, '关掉再打开：次数不清零');
    const finds = [];
    for (let i = 0; i < 7; i++) finds.push((await c.find(who, { ...a.login, serverId: 'guess' + i })).status);
    ok(finds.filter(x => x === 429).length === 2 && finds.slice(0, 5).every(x => x === 200), '问有没有：一分钟就那么多次 ' + finds);
    await c.mf.dispose();
    const say = { POOL_OPENS_DAY: '40', POOL_PUTS_DAY: '100', POOL_GIVE: '40', POOL_ITEMS: '300', POOL_LIBS: '60', POOL_BODY: '200 * 1024', POOL_TRUST: '12 * 3600_000', POOL_KEEP: '60 * 86400_000' };
    ok(Object.entries(say).every(([k, v]) => source.includes(`const ${k} = ${v};`)), '真的上限和约定的一样');
  },

  async '60 天没人交过；最多 60 个库'() {
    const c = start(quick(base, { POOL_KEEP: 4000, POOL_LIBS: 4 })), s = server('https://sixty.example.com', { libs: Array.from({ length: 6 }, (_, i) => ({ Id: String(i + 1), Name: 'L' + i, CollectionType: 'movies', Type: 'CollectionFolder' })) }), a = s.person(), who = 'abe', has = async () => Object.keys((await c.look(who)).libs).join();
    await c.join(who, a.login);
    await c.give(who, Object.fromEntries([1, 2, 3, 4, 5, 6].map(i => [i, films(9, 9)])));
    ok(await has() === '1,2,3,4', '满了：多的不收');
    await sleep(2200);
    ok((await c.give(who, { 5: films(9, 9), 2: films(10, 9), 3: films(10, 9) })).status === 200 && await has() === '1,2,3,4', '满了以后：原来的照收，新的还是不收');
    await sleep(1900);
    const name = await c.pool(who);
    ok(await has() === '2,3' && same((await c.open(who, a.login)).libs.map(l => !!l.list), [false, true, true, false, false, false]), '到了日子没人再交过的库：不给了');
    ok(await until(async () => Object.keys(await c.dump('POOL', 'pool:' + name)).filter(k => k.startsWith('l:')).join() === 'l:2,l:3', 3000), '……闹钟到了真的删掉');
    await c.give(who, { 5: films(9, 9) });
    ok(await has() === '2,3,5', '空出来了：新的收');
    ok(await until(async () => !Object.keys(await c.dump('POOL', 'pool:' + name)).length, 6000), '一直没人来：整个清空');
    await c.mf.dispose();
  },

  async '很多库、很多人同时交'() {
    const s = server('https://many.example.com', { libs: Array.from({ length: 70 }, (_, i) => ({ Id: String(i + 1), Name: 'L' + i, CollectionType: 'movies', Type: 'CollectionFolder' })) }), a = s.person(), who = 'cat', some = (from, n, l) => Object.fromEntries(Array.from({ length: n }, (_, i) => [from + i, l]));
    await M.join(who, a.login);
    const one = await M.give(who, some(1, 40, films(400, 300))), two = await M.give(who, some(41, 30, films(9, 9)));
    ok(Object.keys(one.libs).length === 40 && Object.keys(two.libs).length === 60 && !two.libs[61] && (await M.open(who, a.login)).libs.filter(l => l.list).length === 60, '一次 40 个满的库收得下；一池 60 个，多的不收');
    const others = Array.from({ length: 10 }, (_, i) => 'dee' + i);
    await Promise.all(others.map(w => M.join(w, s.person().login)));
    await Promise.all(others.map((w, i) => M.give(w, { [i + 1]: films(500 + i, 5), 11: films(400 + i, 3) })));
    const libs = (await M.look(who)).libs;
    ok(others.every((_, i) => libs[i + 1].top === topOf([...films(500 + i, 5), ...films(400, 300)])) && libs[11].n >= 298, '十个人同时交：一个都没丢');
    await Promise.all(others.map(w => M.call('DELETE', '/v1/servers', w)));
    ok(same(Object.keys((await M.look(who)).libs).map(Number), Array.from({ length: 49 }, (_, i) => i + 12)), '十个人同时关掉：各删各的，剩下的都是第一个人的');
  },

  async '没有 POOL、没有 VAULT_KEY'() {
    const s = server('https://bare.example.com'), a = s.person(), all = c => Promise.all([c.find('bea', a.login), c.open('bea', a.login), c.look('bea'), c.give('bea', { 3: films(1, 1) })]), no = l => l.every(r => r.status === 503 && r.err === 'cloud_unavailable');
    const c = start(base, { pool: false });
    ok((await c.join('bea', a.login)).status === 200 && no(await all(c)), '没有绑 POOL：快速添加 503，保管照常');
    ok((await c.save('bea', { ...a.login, base: 'https://bare2.example.com' })).status === 200 && (await c.remove('bea')).status === 200 && (await c.call('DELETE', '/v1/servers', 'bea')).status === 200 && Object.keys(await c.vault('bea')).sort().join() === 'quota,withdrawn', '……换地址、移除、关掉都照常');
    await c.mf.dispose();
    // 交过以后机密没了：关掉照样去池里删
    const dir = fs.mkdtempSync(path.join(process.cwd(), 'pool-'));
    let d = start(base, { dir });
    await d.join('bea', a.login); await d.give('bea', { 3: films(9, 9) });
    const name = await d.pool('bea');
    ok(Object.keys(await d.dump('POOL', 'pool:' + name)).join() === 'l:3', '（交了一个库）');
    await d.mf.dispose();
    d = start(base, { dir, bindings: { VAULT_KEY: '' } });
    ok(no(await all(d)) && (await d.call('DELETE', '/v1/servers', 'bea')).status === 200 && !(await d.dump('POOL', 'pool:' + name))['l:3'], '机密不见了：快速添加 503；关掉照样去池里删掉');
    await d.mf.dispose();
    fs.rmSync(dir, { recursive: true });
  },
};

// 各段用各自的账户、各自的假服务器：一起跑
await Promise.all(Object.entries(parts).filter(([k]) => !process.env.ONLY || k.includes(process.env.ONLY)).map(async ([name, f]) => {
  try { await f(); console.log('■', name); } catch (e) { fail++; console.log('  ✗', name, e.stack); }
}));
ok(!/example\.(com|net|org)|hunter2|tok-|acc_|usr\d|srv\d|剧一|电影/.test(logs.join('')), '日志里没有地址、令牌、片名、账户');
console.log(`\n快速添加：${pass} 通过，${fail} 失败`);
await M.mf.dispose();
process.exit(fail ? 1 : 0);
