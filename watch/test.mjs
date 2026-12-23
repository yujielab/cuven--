// 一起看房间服务的本机测试：Miniflare 跑真的 Worker + Durable Object（WebSocket 休眠），账户服务用一个替身。
// 用法：在装了 miniflare 的文件夹里（npm i miniflare@4），node <仓库>/watch/test.mjs <仓库>/watch/worker.js
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
const { Miniflare } = createRequire(path.join(process.cwd(), '/'))('miniflare');    // miniflare 装在哪个文件夹，就在哪个文件夹里跑

// 「Cuven 云端」那一半在 test-cloud.mjs：同时跑，最后一起报。快速添加（test-pool.mjs）等它跑完再跑：它里面有几处掐着时间的，怕挤
const run = file => new Promise(done => {
  const p = spawn(process.execPath, [new URL(file, import.meta.url).pathname, path.resolve(process.argv[2])], { stdio: ['ignore', 'pipe', 'inherit'] });
  let out = '';
  p.stdout.on('data', d => { out += d; });
  p.on('close', code => done({ code, out }));
});
const cloud = run('./test-cloud.mjs'), pool = cloud.then(() => run('./test-pool.mjs'));

const script = fs.readFileSync(process.argv[2], 'utf8');
const seenUA = [];
const users = { 'tok-a': { id: 'u1', name: 'Solomon', username: 'solomon', email: 'a@example.com' }, 'tok-b': { id: 'u2', name: '小明', username: 'xiaoming', email: 'b@example.com' }, 'tok-c': { id: 'u3', name: '小红', username: 'xiaohong', email: 'c@example.com' } };
const invitesSent = [];
const mf = new Miniflare({
  modules: true,
  script,
  compatibilityDate: '2026-08-01',
  durableObjects: { WATCH: 'WatchRoom', INBOX: 'WatchInbox' },
  bindings: { WATCH_ADMIN_KEY: 'test-admin-key-0123456789abcdef' },
  serviceBindings: {
    SECURITY: async req => {
      seenUA.push(req.headers.get('User-Agent') || '');
      const t = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/, '');
      const u = users[t];
      if (!u) return new Response(JSON.stringify({ error: 'unauthorized' }), { status: 401 });
      const p = new URL(req.url).pathname;
      if (p === '/v1/watch/invite') {
        // 账户服务的替身：按用户名或电子邮件认人（真的在 secinv 里测过）
        const b = await req.json();
        invitesSent.push(b);
        const q = String(b.to).replace(/^@+/, '').toLowerCase();
        const target = Object.values(users).find(x => x.username === q || x.email === q);
        if (!target) return new Response(JSON.stringify({ error: 'not_found', message: '找不到这个人' }), { status: 404 });
        if (target.id === u.id) return new Response(JSON.stringify({ error: 'self', message: '不能邀请自己' }), { status: 400 });
        return new Response(JSON.stringify({ user: { id: target.id, name: target.name, username: target.username }, mailed: true }));
      }
      return new Response(JSON.stringify({ user: { id: u.id, name: u.name } }));
    },
  },
});

let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));

async function connectInbox(tok) {
  const res = await mf.dispatchFetch('https://watch.cuven.us/v1/inbox/ws', { headers: { Upgrade: 'websocket', Authorization: 'Bearer ' + tok, 'User-Agent': 'Cuven%20max/840 CFNetwork' } });
  if (res.status !== 101) return { status: res.status };
  const ws = res.webSocket;
  const inbox = [];
  ws.addEventListener('message', e => inbox.push(JSON.parse(e.data)));
  ws.accept();
  return { ws, inbox, status: 101, send: o => ws.send(JSON.stringify(o)),
    async next(t, ms = 2000) {
      const end = Date.now() + ms;
      while (Date.now() < end) {
        const i = inbox.findIndex(m => m.t === t);
        if (i >= 0) return inbox.splice(i, 1)[0];
        await sleep(20);
      }
      return null;
    } };
}

async function connect(code, tok, dev) {
  const res = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code}/ws${dev ? '?d=' + dev : ''}`, { headers: { Upgrade: 'websocket', Authorization: 'Bearer ' + tok, 'User-Agent': 'Cuven%20max/836 CFNetwork/3826 Darwin/25.0.0' } });
  if (res.status !== 101) return { status: res.status, body: await res.text() };
  const ws = res.webSocket;
  const inbox = [];
  ws.addEventListener('message', e => inbox.push(JSON.parse(e.data)));
  ws.accept();
  const c = { ws, inbox, status: 101,
    send: o => ws.send(JSON.stringify(o)),
    async next(t, ms = 2000) {
      const end = Date.now() + ms;
      while (Date.now() < end) {
        const i = inbox.findIndex(m => m.t === t);
        if (i >= 0) return inbox.splice(i, 1)[0];
        await sleep(20);
      }
      return null;
    } };
  return c;
}

const media = { path: '/Movies/Predator Badlands (2025).mkv', title: '铁血战士：杀戮之地', poster: 'https://image.tmdb.org/t/p/w500/x.jpg', kind: 'movie', duration: 6420 };

console.log('■ 建房、信息、落地页');
let r = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media }) });
const created = await r.json();
ok(r.status === 200 && /^\d{6}$/.test(created.code) && created.url.startsWith(`https://watch.cuven.us/w/${created.code}?key=`), `建房 ${created.code}`);
const code = created.code;
r = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', body: JSON.stringify({ media }) });
ok(r.status === 401, '没登录不能建房');
r = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code}`, { headers: { Authorization: 'Bearer tok-b' } });
const info = await r.json();
ok(r.status === 200 && info.room.media.title === media.title && info.room.host.name === 'Solomon', '房间信息：片名、发起人');
r = await mf.dispatchFetch(`https://watch.cuven.us/w/${code}`);
const page = await r.text();
ok(r.status === 200 && page.includes('Solomon 邀请你一起看') && page.includes(`cuven://watch/${code}`), '落地页：谁邀请、打开 App 的链接');
r = await mf.dispatchFetch(`https://watch.cuven.us/w/000001`);
ok((await r.text()).includes('邀请已失效'), '不存在的房间：落地页说已失效');
{
  // 落地页的语言照浏览器的 Accept-Language（和 App「跟随系统」一个规则）；没带这个头的照旧是中文
  const get = async (lang, c = code) => {
    const res = await mf.dispatchFetch(`https://watch.cuven.us/w/${c}`, { headers: lang == null ? {} : { 'Accept-Language': lang } });
    return { res, html: await res.text() };
  };
  let p = await get('en-US,en;q=0.9');
  ok(p.html.includes('<html lang="en">') && p.html.includes('<title>Solomon invited you to watch “铁血战士：杀戮之地”</title>') && p.html.includes('>Open in Cuven</a>')
    && p.html.includes('>Get Cuven</a>') && p.html.includes(`cuven://watch/${code}`) && !/邀请你|里打开|下载/.test(p.html),
    '落地页（英文浏览器）：整页英文，片名照房间里传的');
  ok(p.res.headers.get('Content-Language') === 'en' && /Accept-Language/i.test(p.res.headers.get('Vary') || '') && p.res.headers.get('Cache-Control') === 'no-store',
    '落地页：写明语言，按 Accept-Language 分，不缓存');
  p = await get('zh-CN,zh;q=0.9,en;q=0.8');
  ok(p.html === page && p.res.headers.get('Content-Language') === 'zh-CN', '落地页（中文浏览器）：和没带 Accept-Language 的一字不差');
  ok((await get('en;q=0.5, zh-TW;q=0.9')).html === page, '落地页：按 q 排，中文在前就是中文');
  ok((await get('fr-FR,fr;q=0.9,zh;q=0.2,en;q=0.3')).html.includes('invited you to watch'), '落地页：法语在前，后面先碰到英文 → 英文');
  ok((await get('ja-JP')).html.includes('invited you to watch'), '落地页：中英文都没有（日语）→ 英文');
  ok((await get('*')).html === page && (await get('')).html === page && (await get('en;q=0')).html === page, '落地页：只有 *、空的、q=0 的 → 照旧中文');
  p = await get('en-GB', '000001');
  ok(p.html.includes('<h1>This invite is no longer valid</h1>') && !p.html.includes('已失效'), '不存在的房间（英文浏览器）：英文的「已失效」');
}

console.log('■ 加入、成员、播放同步');
const A = await connect(code, 'tok-a');
A.send({ t: 'hello', avatar: 'AAAA' });
let w = await A.next('welcome');
ok(w && w.you.id === 'u1' && w.members.length === 1 && w.state.playing === false, 'Solomon 进来：welcome 带房间、成员、状态');
const B = await connect(code, 'tok-b');
B.send({ t: 'hello' });
w = await B.next('welcome');
ok(w && w.members.length === 2 && w.members.some(m => m.id === 'u1' && m.avatar === 'AAAA'), '小明进来：看到 Solomon（带头像）');
let ev = await A.next('member');
ok(ev && ev.ev === 'join' && ev.member.name === '小明', 'Solomon 收到「小明加入了」');

A.send({ t: 'ping', c: 123 });
let pong = await A.next('pong');
ok(pong && pong.c === 123 && Math.abs(pong.s - Date.now()) < 2000, '校时 ping / pong');

console.log('    UA:', [...new Set(seenUA)].join(' / '));
ok(seenUA.length > 0 && seenUA.every(u => u) && seenUA.includes('Cuven%20max/836 CFNetwork/3826 Darwin/25.0.0'), `问账户服务时带着设备的 User-Agent（不会被风控当成脚本）：${seenUA[seenUA.length - 1]}`);

console.log('■ 开始播放：大家准备好了一起放');
A.send({ t: 'start', pos: 0 });
let st = await B.next('state');
ok(st && !st.state.playing && st.state.cause === 'start' && st.state.pos === 0, '小明收到：先准备、停在起点');
await A.next('state');
B.send({ t: 'start', pos: 50 });
A.send({ t: 'loaded', path: media.path });
st = await B.next('state', 500);
ok(!st, 'Solomon 好了、小明还没好：接着等（已经开始了，第二个人点的「开始」不算）');
B.send({ t: 'loaded', path: media.path });
st = await A.next('state');
ok(st && st.state.playing && st.state.pos === 0 && st.state.cause === 'resume', '都准备好了：一起从头放');
await B.next('state');
r = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code}`, { headers: { Authorization: 'Bearer tok-b' } });
ok((await r.json()).room.started === true, '房间信息：已经开始');

A.send({ t: 'play', pos: 12.5 });
let sa = await A.next('state'), sb = await B.next('state');
ok(sb && sb.state.playing && sb.state.pos === 12.5 && sb.state.by.name === 'Solomon' && sa, '播放：所有人都收到（谁按的）');
B.send({ t: 'pause', pos: 20 });
sa = await A.next('state');
ok(sa && !sa.state.playing && sa.state.pos === 20 && sa.state.by.name === '小明', '小明暂停：Solomon 跟着停（所有人都能控制）');
B.send({ t: 'seek', pos: 300 });
sa = await A.next('state');
ok(sa && !sa.state.playing && sa.state.pos === 300 && sa.state.cause === 'seek', '拖动：停着的还是停着、位置跳过去');
await B.next('state'); await B.next('state'); await B.next('state');

console.log('■ 毫秒级同步：编号、回声、按下的时刻、一起开始的时刻');
A.inbox.length = 0; B.inbox.length = 0;
const tPress = Date.now() - 800;
A.send({ t: 'play', pos: 40, at: tPress, id: 'cmd-a1' });
sa = await A.next('state'); sb = await B.next('state');
ok(sa && sa.state.id === 'cmd-a1' && sb && sb.state.id === 'cmd-a1', '带回这一下的编号（按的人认得出自己的回声）');
ok(sb && sb.state.at === tPress && sb.state.pos === 40 && sb.state.playing, '放着的时间线用按下的那一刻（客户端带的服务器时间），不是服务器收到的时刻');
const seq1 = sb && sb.state.seq;
B.send({ t: 'pause', pos: 41.2, at: Date.now() - 100, id: 'cmd-b1' });
sa = await A.next('state'); await B.next('state');
ok(sa && sa.state.seq === seq1 + 1 && !sa.state.playing && sa.state.pos === 41.2 && Math.abs(sa.state.at - Date.now()) < 1000, '状态编号一次加一；暂停用停下的位置');
A.send({ t: 'play', pos: 41.2, at: Date.now() + 60_000, id: 'bad id!' });
sa = await A.next('state'); await B.next('state');
ok(sa && Math.abs(sa.state.at - Date.now()) < 1000 && sa.state.id === undefined, '带来的时刻离谱（1 分钟后）、编号不合格：用服务器收到的时刻、不带编号');
A.send({ t: 'ping', c: 1, r: 400, d: 12 });
await A.next('pong');
B.send({ t: 'ping', c: 2, r: 60, d: -7 });
let pb = await B.next('pong');
ok(pb && pb.sync && pb.sync.u1 === 12 && pb.sync.u2 === undefined, `pong 带上别人和房间差多少（小明看到 Solomon 差 ${pb && pb.sync && pb.sync.u1} 毫秒，不带自己的）`);
A.send({ t: 'ping', c: 3, r: 400, d: null });
await A.next('pong');
B.send({ t: 'ping', c: 4 });
pb = await B.next('pong');
ok(pb && pb.sync && pb.sync.u1 === undefined, '没在放（d 为 null）：不再带');
A.inbox.length = 0; B.inbox.length = 0;

console.log('■ 有人缓冲：大家等，最多 10 秒');
A.send({ t: 'play', pos: 300 });
await A.next('state'); await B.next('state');
await sleep(300);
B.send({ t: 'buffer', on: true, pos: 300.3 });
sa = await A.next('state');
ok(sa && !sa.state.playing && sa.state.cause === 'wait' && sa.state.by.name === '小明' && sa.state.pos > 300 && sa.state.pos < 301, `小明卡住：大家停在 ${sa && sa.state.pos.toFixed(2)} 秒等他`);
ev = await A.next('member');
ok(ev && ev.ev === 'buffer' && ev.member.name === '小明', 'Solomon 看到小明在缓冲');
B.send({ t: 'buffer', on: false });
sa = await A.next('state');
const ahead = sa ? sa.state.at - Date.now() : -1;
ok(sa && sa.state.playing && sa.state.cause === 'resume', '小明好了：一起接着放');
ok(ahead > 200 && ahead <= 340, `不是收到就放：定在 ${Math.round(ahead)} 毫秒后的同一时刻（最慢那台来回 400 毫秒 → 留 320 毫秒）`);
await B.next('state'); await B.next('state');

// 小明又卡住、一直没好：10 秒后其他人继续（他好了再自己追上）
B.inbox.length = 0; A.inbox.length = 0;
B.send({ t: 'buffer', on: true, pos: 0 });
sa = await A.next('state');
ok(sa && sa.state.cause === 'wait', '小明又卡住：大家先等');
const t0 = Date.now();
sa = await A.next('state', 14000);
ok(sa && sa.state.playing && sa.state.cause === 'timeout' && Date.now() - t0 > 9000 && sa.state.late && sa.state.late[0] === '小明', `说出没好的是小明；等了 ${((Date.now() - t0) / 1000).toFixed(1)} 秒还没好：其他人继续放`);
ok(sa && Array.isArray(sa.state.lateIds) && sa.state.lateIds[0] === 'u2', '也带上没好的人的 id（小明那台认得出是自己：「你的网络较慢…」）');
B.send({ t: 'buffer', on: false });
A.inbox.length = 0; B.inbox.length = 0;

console.log('■ 换集：大家准备好下一集再一起放');
const ep2 = { path: '/TV/Show/S01E02.mkv', title: '某剧', kind: 'episode', seriesPath: '/TV/Show', episode: 2, subtitle: '第 2 集' };
B.send({ t: 'media', media: ep2 });
const ma = await A.next('media');
ok(ma && ma.media.path === ep2.path && !ma.state.playing && ma.state.cause === 'media' && ma.by.name === '小明', '小明换到第 2 集：大家先准备');
await B.next('media');
A.send({ t: 'media', media: ep2 });
ok(!(await B.next('media', 400)), '同一集第二个人再报：不重来');
A.send({ t: 'loaded', path: ep2.path });
B.send({ t: 'loaded', path: '/wrong.mkv' });
ok(!(await A.next('state', 400)), '报的不是这一集：还在等');
B.send({ t: 'loaded', path: ep2.path });
const sx = await A.next('state');
ok(sx && sx.state.playing && sx.state.pos === 0, '都准备好第 2 集：一起从头放');
await B.next('state');
A.inbox.length = 0; B.inbox.length = 0;

console.log('■ 聊天');
B.send({ t: 'chat', text: '  这段好看！  ' });
let ca = await A.next('chat');
ok(ca && ca.msg.text === '这段好看！' && ca.msg.from.name === '小明', '聊天：大家都收到（去掉首尾空白）');
for (let i = 0; i < 6; i++) B.send({ t: 'chat', text: 'x' + i });
const err = await B.next('error');
ok(err && err.code === 'chat_rate', '聊天发太快：第 6 条被拦');

console.log('■ 掉线、重连、离开');
A.inbox.length = 0; B.inbox.length = 0;
const C = await connect(code, 'tok-c');
C.send({ t: 'hello' });
w = await C.next('welcome');
ok(w && w.chat.length >= 1 && w.members.length === 3, '小红进来：带着之前的聊天记录');
await A.next('member'); await B.next('member');
C.ws.close(4002, 'drop');
ev = await A.next('member');
ok(ev && ev.ev === 'away' && ev.member.name === '小红', '小红掉线：大家看到「暂时离开」');
const C2 = await connect(code, 'tok-c');
C2.send({ t: 'hello' });
w = await C2.next('welcome');
ev = await A.next('member');
ok(w && ev && ev.ev === 'back', '小红 60 秒内回来：算回来、不算新加入');
C2.send({ t: 'bye' });
ev = await A.next('member');
ok(ev && ev.ev === 'leave' && ev.member.name === '小红', '小红自己离开：大家看到「离开了」');

console.log('■ 同一个账户的两台设备');
A.inbox.length = 0; B.inbox.length = 0;
const A2 = await connect(code, 'tok-a', 'ipad-0000-1111');
A2.send({ t: 'hello', device: 'iPad' });
w = await A2.next('welcome');
ok(w && w.you.uid === 'u1' && w.you.id === 'u1:ipad-0000-1111' && w.members.some(m => m.id === 'u1') && w.members.some(m => m.id === 'u1:ipad-0000-1111' && m.device === 'iPad'),
   'Solomon 的 iPad 也进来：和他的 iPhone 各算一个，都在房间里');
ev = await A.next('member');
ok(ev && ev.ev === 'join' && ev.member.uid === 'u1' && ev.member.device === 'iPad' && !(await A.next('error', 200)), 'iPhone 那台没被挤掉，看到 iPad 加入');
A2.send({ t: 'bye' });
ev = await A.next('member');
ok(ev && ev.ev === 'leave' && ev.member.id === 'u1:ipad-0000-1111', 'iPad 离开：只走了 iPad');
A.inbox.length = 0; B.inbox.length = 0;

console.log('■ 结束');
B.inbox.length = 0;
B.send({ t: 'end' });
const e1 = await B.next('error');
ok(e1 && e1.code === 'not_host', '不是发起人不能结束');
A.send({ t: 'end' });
const endB = await B.next('ended');
ok(endB && endB.by.name === 'Solomon', '发起人结束：所有人收到');
r = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code}`, { headers: { Authorization: 'Bearer tok-b' } });
ok(r.status === 410, '结束以后：房间信息说已经结束');
const late = await connect(code, 'tok-c');
ok(late.status === 410, '结束以后不能再加入');

console.log('■ @ 邀请：认人、记进房间、推到对方的收件箱');
r = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media }) });
const code3 = (await r.json()).code;
const H = await connect(code3, 'tok-a');
H.send({ t: 'hello', avatar: 'QUJD' });
await H.next('welcome');
const inboxC = await connectInbox('tok-c');
const first = await inboxC.next('invites');
ok(inboxC.status === 101 && first && Array.isArray(first.list) && first.list.length === 0, '小红的收件箱连上：现在没有邀请');
inboxC.ws.send('{"t":"ping"}');
ok(!!(await inboxC.next('pong')), '收件箱心跳：运行时直接回 pong');
const inv = async (tok, to) => { const res = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code3}/invite`, { method: 'POST', headers: { Authorization: 'Bearer ' + tok, 'Content-Type': 'application/json' }, body: JSON.stringify({ to }) }); return { status: res.status, j: await res.json() }; };
let iv = await inv('tok-a', '@XiaoHong');
ok(iv.status === 200 && iv.j.user.id === 'u3' && iv.j.user.name === '小红' && iv.j.mailed === true && iv.j.online === true, 'Solomon @XiaoHong：认出小红、发了邮件、她在线', JSON.stringify(iv.j));
ok(invitesSent.length && invitesSent[invitesSent.length - 1].code === code3 && invitesSent[invitesSent.length - 1].title === media.title, '账户服务收到的是这个房间的房间码和片名（不是客户端随便填的）');
let card = await inboxC.next('invite');
ok(card && card.invite.code === code3 && card.invite.from.name === 'Solomon' && card.invite.from.avatar === 'QUJD' && card.invite.media.title === media.title && card.invite.expires > Date.now(), '小红马上收到邀请：谁、哪部片、头像、有效期', JSON.stringify(card));
ok(card && card.invite.media.path === media.path && !('seriesPath' in card.invite.media), '邀请卡带着片子的路径（对方的 App 拿它按自己的界面语言显示片名）；电影没有 seriesPath');
let ev2 = await H.next('invited');
ok(ev2 && ev2.member.uid === 'u3' && ev2.member.name === '小红' && ev2.by.name === 'Solomon', '房间里看到「已邀请 小红」');
let unauth = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code3}/invite`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ to: '@xiaohong' }) });
ok(unauth.status === 401 && (await unauth.json()).error === 'unauthorized', '没登录邀请：401「请先登录」（不是 500）');
unauth = await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code3}/invite`, { method: 'POST', headers: { Authorization: 'Bearer tok-a', 'Content-Type': 'application/json' }, body: JSON.stringify({ to: '' }) });
ok(unauth.status === 400, '没写邀请谁：400');
iv = await inv('tok-a', '@nobody_here');
ok(iv.status === 404 && iv.j.message === '找不到这个人', '没有这个人：说找不到');
iv = await inv('tok-a', 'a@example.com');
ok(iv.status === 400 && iv.j.error === 'self', '邀请自己：不行');
iv = await inv('tok-b', '@xiaohong');
ok(iv.status === 403 && iv.j.error === 'not_member', '不在房间里的人不能从这个房间邀请别人');
const inboxC2 = await connectInbox('tok-c');
const later = await inboxC2.next('invites');
ok(later && later.list.length === 1 && later.list[0].code === code3, '小红另一台设备后连上：补上这条邀请');
const G = await connect(code3, 'tok-b');
G.send({ t: 'hello' });
let wg = await G.next('welcome');
ok(wg && wg.invited.length === 1 && wg.invited[0].uid === 'u3', '后进来的人看到「已邀请 小红、等待加入」');
const Cm = await connect(code3, 'tok-c');
Cm.send({ t: 'hello' });
await Cm.next('welcome');
const G2 = await connect(code3, 'tok-b', 'dev-xm-0000-2');
G2.send({ t: 'hello' });
wg = await G2.next('welcome');
ok(wg && wg.invited.length === 0, '小红进来了：不再算「等待加入」');
inboxC.send({ t: 'dismiss', code: code3 });
const rm1 = await inboxC.next('removed'), rm2 = await inboxC2.next('removed');
ok(rm1 && rm2 && rm1.code === code3, '小红点了加入：她所有设备上的这条邀请都收起来');
const inboxC3 = await connectInbox('tok-c');
const after = await inboxC3.next('invites');
ok(after && after.list.length === 0, '再连上：收件箱空了');
for (const c of [H, G, Cm, G2]) c.send({ t: 'bye' });

console.log('■ 回绝、快速重连算回来、结束时收起邀请');
r = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media }) });
const code4 = (await r.json()).code;
const H4 = await connect(code4, 'tok-a');
H4.send({ t: 'hello' });
await H4.next('welcome');
const inv4 = async to => (await mf.dispatchFetch(`https://watch.cuven.us/v1/rooms/${code4}/invite`, { method: 'POST', headers: { Authorization: 'Bearer tok-a', 'Content-Type': 'application/json' }, body: JSON.stringify({ to }) })).status;
const inboxB = await connectInbox('tok-b');
await inboxB.next('invites');
ok(await inv4('@xiaoming') === 200, 'Solomon 邀请小明');
const cardB = await inboxB.next('invite');
ok(cardB && cardB.invite.to && cardB.invite.to.id === 'u2', '邀请卡记着邀请的是谁（回绝时告诉房间）');
await H4.next('invited');
inboxB.send({ t: 'dismiss', code: code4, declined: true });
const dec = await H4.next('declined');
ok(dec && dec.member.uid === 'u2' && dec.member.name === '小明', '小明点了「×」：房间里看到「小明 这次来不了」');
ok(!!(await inboxB.next('removed')), '小明所有设备上的这条也收起来');
const H4b = await connect(code4, 'tok-a', 'ipad-0000-0004');
H4b.send({ t: 'hello' });
const w4 = await H4b.next('welcome');
ok(w4 && w4.invited.length === 0, '回绝以后：房间里不再显示「等待加入 小明」');
H4b.send({ t: 'bye' });
await H4.next('member'); await H4.next('member');
ok(await inv4('@xiaoming') === 200, '再邀请一次小明');
await inboxB.next('invite'); await H4.next('invited');
inboxB.send({ t: 'dismiss', code: code4 });
await inboxB.next('removed');
ok(!(await H4.next('declined', 400)), '只是收起（不是「×」）：房间里不说来不了');
const B4 = await connect(code4, 'tok-b');
B4.send({ t: 'hello' });
await B4.next('welcome');
ev = await H4.next('member');
ok(ev && ev.ev === 'join' && ev.member.name === '小明', '小明进来：算新加入');
const B4b = await connect(code4, 'tok-b');
B4b.send({ t: 'hello' });
ok(!!(await B4b.next('welcome')), '小明这台快速重连（旧连接还没断就连上了）');
ev = await H4.next('member');
ok(ev && ev.ev === 'back', `快速重连算「回来」，不再说一次加入了（收到 ${ev && ev.ev}）`);
const inboxC4 = await connectInbox('tok-c');
await inboxC4.next('invites');
ok(await inv4('@xiaohong') === 200, '邀请小红（她还没来）');
const cardC = await inboxC4.next('invite');
ok(cardC && cardC.invite.code === code4, '小红收到邀请');
H4.send({ t: 'end' });
const rmC = await inboxC4.next('removed');
ok(rmC && rmC.code === code4, '发起人结束：小红那边的邀请马上收起（不用点了才知道已结束）');
const inboxC5 = await connectInbox('tok-c');
const listC = await inboxC5.next('invites');
ok(listC && !listC.list.some(i => i.code === code4), '小红再连上：没有这条了');

console.log('■ 缓冲、重连、换集的边界');
const show1 = { path: '/TV/Show/S01E01.mkv', title: '某剧', kind: 'episode', seriesPath: '/TV/Show', episode: 1, subtitle: '第 1 集' };
const show2 = { path: '/TV/Show/S01E02.mkv', title: '某剧', kind: 'episode', seriesPath: '/TV/Show', episode: 2, subtitle: '第 2 集' };
async function playingRoom() {
  const rr = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media: show1 }) });
  const c = (await rr.json()).code;
  const PA = await connect(c, 'tok-a', 'devA-00000001'); PA.send({ t: 'hello' }); await PA.next('welcome');
  const PB = await connect(c, 'tok-b', 'devB-00000001'); PB.send({ t: 'hello' }); await PB.next('welcome');
  await PA.next('member');
  PA.send({ t: 'start', pos: 0 }); await PA.next('state'); await PB.next('state');
  PA.send({ t: 'loaded', path: show1.path }); PB.send({ t: 'loaded', path: show1.path });
  await PA.next('state'); await PB.next('state');
  PA.inbox.length = 0; PB.inbox.length = 0;
  return { c, PA, PB };
}
{
  const { c, PA, PB } = await playingRoom();
  await sleep(300);
  PB.send({ t: 'buffer', on: true, pos: 0.2 });
  const w1 = await PA.next('state');
  ok(w1 && w1.state.cause === 'wait', '小明卡住：大家等他');
  const PB2 = await connect(c, 'tok-b', 'devB-00000001'); PB2.send({ t: 'hello' }); await PB2.next('welcome');
  await PA.next('member');
  const t1 = Date.now();
  PB2.send({ t: 'buffer', on: false });
  const r1 = await PA.next('state', 3000);
  ok(r1 && r1.state.cause === 'resume' && Date.now() - t1 < 1500, `小明重连以后说「好了」：马上接着放（以前被当成重复的，大家等满 10 秒还怪他网络慢；用了 ${Date.now() - t1} 毫秒）`);
  for (const x of [PA, PB2]) x.send({ t: 'bye' });
}
{
  const { PA, PB } = await playingRoom();
  await sleep(300);
  PB.send({ t: 'buffer', on: true, pos: 0.2 });
  await PA.next('state'); await PB.next('state');
  PA.send({ t: 'media', media: show2 });
  const m2 = await PB.next('media');
  ok(m2 && m2.state.cause === 'media', '小明卡着时换到第 2 集：大家先准备');
  await PA.next('media');
  PA.send({ t: 'loaded', path: show2.path });
  await sleep(200);
  PB.send({ t: 'buffer', on: false });
  ok(!(await PA.next('state', 1200)), '小明旧的那一集缓冲好了说「好了」：不算准备好了第 2 集，接着等他');
  PB.send({ t: 'loaded', path: show2.path });
  const s2 = await PA.next('state');
  ok(s2 && s2.state.playing && s2.state.pos === 0, '小明准备好第 2 集：一起放');
  for (const x of [PA, PB]) x.send({ t: 'bye' });
}

{
  const { PA, PB } = await playingRoom();
  for (let k = 0; k < 2; k++) {
    await sleep(300);
    PB.send({ t: 'buffer', on: true, pos: 0.2 + k });
    await PA.next('state');
    PB.send({ t: 'buffer', on: false });
    await PA.next('state');
    PA.inbox.length = 0; PB.inbox.length = 0;
  }
  await sleep(300);
  PB.send({ t: 'buffer', on: true, pos: 3 });
  const third = await PA.next('state', 800);
  ok(!third, '同一个人 5 分钟里第 3 次卡住：不再让大家停下等（他自己追上），别人不跟着卡');
  for (const x of [PA, PB]) x.send({ t: 'bye' });
}

console.log('■ 人都走了：时间线停住');
{
  const { c, PA, PB } = await playingRoom();
  await sleep(1200);
  PA.send({ t: 'bye' });
  await PB.next('member');
  PB.send({ t: 'bye' });
  await sleep(300);
  const late4 = await connect(c, 'tok-c');
  late4.send({ t: 'hello' });
  const wl = await late4.next('welcome');
  ok(wl && wl.state.playing === false && wl.state.pos > 0.5 && wl.state.pos < 5, `后来的人进来：停在大家走时的地方（${wl && wl.state.pos.toFixed(2)} 秒），不是一进来就跳到很后面`);
  late4.send({ t: 'bye' });
}

console.log('■ 落地页：微信里打开');
{
  const rr = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media }) });
  const c = (await rr.json()).code;
  let pg = await (await mf.dispatchFetch(`https://watch.cuven.us/w/${c}`, { headers: { 'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 MicroMessenger/8.0.50' } })).text();
  ok(pg.includes('在 Safari 中打开') && !pg.includes('<script>'), '微信里：说怎么在 Safari 里打开，不自动跳（跳了也没反应）');
  pg = await (await mf.dispatchFetch(`https://watch.cuven.us/w/${c}`, { headers: { 'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Version/26.0 Mobile/15E148 Safari/604.1' } })).text();
  ok(!pg.includes('在 Safari 中打开') && pg.includes('<script>') && pg.includes('<title>Solomon 邀请你一起看'), 'Safari 里：照旧自动打开 App；标题里名字后面有空格');
}

console.log('■ 满员');
r = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media }) });
const code2 = (await r.json()).code;
for (let i = 0; i < 8; i++) users['t' + i] = { id: 'x' + i, name: 'P' + i };
const crowd = [];
for (let i = 0; i < 8; i++) { const c = await connect(code2, 't' + i); c.send({ t: 'hello' }); await c.next('welcome'); crowd.push(c); }
users['t9'] = { id: 'x9', name: 'P9' };
const ninth = await connect(code2, 't9');
ok(ninth.status === 409 && /最多 8 人/.test(ninth.body), '第 9 个人：房间已满');
crowd[3].ws.close(4002, 'drop');
await crowd[0].next('member');
const tenth = await connect(code2, 't9');
ok(tenth.status === 409, '有人掉线（60 秒内等着回来）：他的位置不给新来的人');
const p3back = await connect(code2, 't3');
p3back.send && p3back.send({ t: 'hello' });
ok(p3back.status === 101 && !!(await p3back.next('welcome')), '掉线的人回来：进得来（以前位置被占了，说房间已满）');

console.log('■ 后台发起的一起看测试');
{
  const ADMIN = 'test-admin-key-0123456789abcdef';
  const admin = (path, body, key = ADMIN) => mf.dispatchFetch('https://watch.cuven.us' + path, {
    method: body === undefined ? 'GET' : 'POST', headers: key ? { 'X-Watch-Admin': key } : {}, body: body === undefined ? undefined : JSON.stringify(body) });
  const ep = { path: '/TV/Show/S01E02.mkv', title: '第 2 集', kind: 'episode', seriesPath: '/TV/Show', episode: 2 };
  let rr = await admin('/v1/admin/test/123456', undefined, null);
  ok(rr.status === 404 && (await rr.json()).error === 'not_found', '没带密钥看房间：这组接口当不存在（404）');
  rr = await admin('/v1/admin/test', { media }, null);
  ok(rr.status === 404, '没带 X-Watch-Admin：404');
  rr = await admin('/v1/admin/test', { media }, 'wrong-key-wrong-key-wrong-key');
  ok(rr.status === 404, '密钥不对：404');

  const IB = await connectInbox('tok-b');
  await IB.next('invites');
  rr = await admin('/v1/admin/test', { media, to: { id: 'u2', name: '小明', username: 'xiaoming' } }, ADMIN);
  const made = await rr.json();
  ok(rr.status === 200 && /^\d{6}$/.test(made.code) && made.room.host.name === 'Cuven 测试' && made.invited.user.id === 'u2' && made.invited.online === true,
    `建测试房间 ${made.code}：发起人「Cuven 测试」，邀请了小明（他的收件箱连着）`);
  const T = made.code;
  const card = await IB.next('invite');
  ok(card && card.invite.code === T && card.invite.from.id === 'cuven-test' && card.invite.test === true && card.invite.media.title === media.title,
    '小明的收件箱马上收到邀请（发起人 Cuven 测试，标着 test）');
  let view = await (await admin(`/v1/admin/test/${T}`, undefined, ADMIN)).json();
  ok(view.room.test === true && view.invited.some(x => x.uid === 'u2') && view.members.length === 0 && view.state.playing === false, '后台看房间：测试房间、已邀请小明、还没人进来');

  const TB = await connect(T, 'tok-b', 'dev-b-0001');
  TB.send({ t: 'hello', device: 'iPhone' });
  const tw = await TB.next('welcome');
  ok(tw && tw.room.host.id === 'cuven-test' && tw.state.playing === false && tw.invited.length === 0, '小明进来：发起人是 Cuven 测试，「已邀请」里没有他自己了');
  TB.send({ t: 'end' });
  const notHost = await TB.next('error');
  ok(notHost && notHost.code === 'not_host', '房间里的人结束不了测试房间（只有后台能结束）');

  rr = await admin(`/v1/admin/test/${T}/start`, { pos: 0 }, ADMIN);
  let s1 = await TB.next('state');
  ok(rr.status === 200 && s1 && s1.state.cause === 'start' && s1.state.playing === false, '后台点开始：小明那边先准备（停在起点）');
  TB.send({ t: 'loaded', path: media.path });
  s1 = await TB.next('state');
  ok(s1 && s1.state.playing === true && s1.state.cause === 'resume', '小明准备好了：一起放');
  rr = await admin(`/v1/admin/test/${T}/start`, {}, ADMIN);
  ok(rr.status === 409, '已经开始了：不能再开始一次');

  await sleep(300);
  rr = await admin(`/v1/admin/test/${T}/pause`, {}, ADMIN);
  s1 = await TB.next('state');
  ok(rr.status === 200 && s1 && s1.state.playing === false && s1.state.cause === 'pause' && s1.state.by.name === 'Cuven 测试' && s1.state.pos > 0,
    `后台暂停：停在现在放到的地方（${s1 && s1.state.pos.toFixed(2)} 秒），是「Cuven 测试」按的`);
  rr = await admin(`/v1/admin/test/${T}/seek`, { pos: 120 }, ADMIN);
  s1 = await TB.next('state');
  ok(s1 && s1.state.pos === 120 && s1.state.playing === false, '后台拖到 120 秒：停着的还停着');
  rr = await admin(`/v1/admin/test/${T}/seek`, {}, ADMIN);
  ok(rr.status === 400, '拖动不带秒数：400');
  const t0 = Date.now();
  rr = await admin(`/v1/admin/test/${T}/play`, {}, ADMIN);
  s1 = await TB.next('state');
  ok(s1 && s1.state.playing === true && s1.state.pos === 120 && s1.state.at > t0, '后台播放：从 120 秒、定在稍后的同一时刻一起放');

  rr = await admin(`/v1/admin/test/${T}/buffer`, {}, ADMIN);
  const bm = await TB.next('member');
  s1 = await TB.next('state');
  ok(bm && bm.ev === 'buffer' && bm.member.id === 'cuven-test' && s1 && s1.state.cause === 'wait' && s1.state.playing === false, '后台试缓冲：大家停下等「Cuven 测试」');
  rr = await admin(`/v1/admin/test/${T}/ready`, {}, ADMIN);
  s1 = await TB.next('state');
  ok(rr.status === 200 && s1 && s1.state.playing === true && s1.state.cause === 'resume', '「Cuven 测试」好了：接着一起放');
  rr = await admin(`/v1/admin/test/${T}/ready`, {}, ADMIN);
  ok(rr.status === 409, '没在等它时说好了：409');

  rr = await admin(`/v1/admin/test/${T}/chat`, { text: '  测试  消息 ' }, ADMIN);
  const cm = await TB.next('chat');
  ok(cm && cm.msg.text === '测试 消息' && cm.msg.from.name === 'Cuven 测试', '后台发消息：房间里看到「Cuven 测试」说的话');

  rr = await admin(`/v1/admin/test/${T}/media`, { media: ep }, ADMIN);
  const mm = await TB.next('media');
  ok(mm && mm.media.path === ep.path && mm.state.cause === 'media', '后台换集：大家准备下一集');
  TB.send({ t: 'loaded', path: ep.path });
  s1 = await TB.next('state');
  ok(s1 && s1.state.playing === true && s1.state.pos === 0, '准备好了：下一集从头一起放');

  TB.send({ t: 'ping', c: 1, r: 80, d: 35 });
  await TB.next('pong');
  view = await (await admin(`/v1/admin/test/${T}`, undefined, ADMIN)).json();
  const vb = view.members.find(x => x.uid === 'u2');
  ok(vb && vb.device === 'iPhone' && vb.rtt === 80 && vb.drift === 35 && view.state.playing === true && view.position >= 0 && view.chat.length === 1,
    `后台看房间：小明（iPhone）来回 ${vb && vb.rtt} 毫秒、差 ${vb && vb.drift} 毫秒，正在放，有一条消息`);

  rr = await admin(`/v1/admin/test/${T}/fly`, {}, ADMIN);
  ok(rr.status === 404, '没有的操作：404');

  const IC = await connectInbox('tok-c');
  await IC.next('invites');
  rr = await admin(`/v1/admin/test/${T}/invite`, { to: { id: 'u3', name: '小红' } }, ADMIN);
  const inv3 = await IC.next('invite');
  ok(rr.status === 200 && inv3 && inv3.invite.code === T && inv3.invite.from.name === 'Cuven 测试', '后台再邀请小红：她的收件箱收到');
  const ti = await TB.next('invited');
  ok(ti && ti.member.uid === 'u3', '房间里看到「已邀请」小红');

  rr = await admin(`/v1/admin/test/${T}/end`, {}, ADMIN);
  const en = await TB.next('ended');
  ok(rr.status === 200 && en && en.by.id === 'cuven-test', '后台结束：房间里的人收到「结束了」');
  const gone3 = await IC.next('removed');
  ok(gone3 && gone3.code === T, '还没进来的小红：收件箱里的邀请收起来');
  rr = await admin(`/v1/admin/test/${T}/play`, {}, ADMIN);
  ok(rr.status === 410, '结束了以后：不能再操作（410）');
  for (const x of [IB, IC]) x.ws.close();

  // 已经在放的测试房间：中途加入，进来就跟上
  rr = await admin('/v1/admin/test', { media, playing: true, pos: 300 }, ADMIN);
  const live = await rr.json();
  ok(live.room.started === true && live.invited === null, '建「已经在放」的测试房间（不邀请人）');
  await sleep(400);
  const TC = await connect(live.code, 'tok-c');
  TC.send({ t: 'hello' });
  const lw = await TC.next('welcome');
  ok(lw && lw.state.playing === true && lw.state.pos === 300 && lw.s - lw.state.at >= 300, '中途加入：房间正在从 300 秒往后放，进来就跟上');
  TC.send({ t: 'bye' });

  // 没人在时点开始：不用等谁，直接放
  rr = await admin('/v1/admin/test', { media }, ADMIN);
  const empty = (await rr.json()).code;
  rr = await admin(`/v1/admin/test/${empty}/start`, {}, ADMIN);
  view = await rr.json();
  ok(view.state.playing === true && view.state.cause === 'resume' && view.wait === null, '没人在时点开始：直接放，不空等 10 秒');

  // 别人的（真的）一起看：后台看不到也动不了
  rr = await admin(`/v1/admin/test/${code}`, undefined, ADMIN);
  ok(rr.status === 403, '真人的房间：后台看不了（403）');
  rr = await admin(`/v1/admin/test/${code}/pause`, {}, ADMIN);
  ok(rr.status === 403, '真人的房间：后台动不了（403）');
  rr = await admin('/v1/admin/test/123456', undefined, ADMIN);
  ok(rr.status === 404, '没有的房间：404');
  rr = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media, test: true, playing: true }) });
  const plain = await rr.json();
  rr = await admin(`/v1/admin/test/${plain.code}`, undefined, ADMIN);
  ok(rr.status === 403 && plain.room.started === false, 'App 建房时带 test：不算测试房间，也不会建成在放');
}

console.log('■ 没人在看时（各个时限缩短到四十分之一）');
{
  // 同一份代码，只把时限改短：60 秒 → 1.5 秒，40 秒 → 1 秒，10 秒 → 0.25 秒（闹钟最快一秒一次）……
  let fast = script;
  const short = (name, v) => {
    const re = new RegExp(`^const ${name} = [^;]+;`, 'm');
    if (!re.test(fast)) throw new Error('没找到 ' + name);
    fast = fast.replace(re, `const ${name} = ${v};`);
  };
  short('AWAY_GRACE', 1500); short('LIVE_MAX', 1000); short('BEAT_KEEP', 300); short('BEAT_SLACK', 250);
  short('WAIT_MAX', 1000); short('WAIT_ALL_MAX', 6000); short('WAIT_LATE', 1200);
  const mf2 = new Miniflare({ modules: true, script: fast, compatibilityDate: '2026-08-01', durableObjects: { WATCH: 'WatchRoom', INBOX: 'WatchInbox' },
    serviceBindings: { SECURITY: async req => {
      const u = users[(req.headers.get('Authorization') || '').replace(/^Bearer\s+/, '')];
      return u ? new Response(JSON.stringify({ user: { id: u.id, name: u.name } })) : new Response('{}', { status: 401 });
    } } });
  const H = tok => ({ Authorization: 'Bearer ' + tok, 'User-Agent': 'Cuven%20max/965 CFNetwork' });
  const room = async () => (await (await mf2.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: H('tok-a'), body: JSON.stringify({ media }) })).json()).code;
  const open = async (c, tok, dev) => {
    const res = await mf2.dispatchFetch(`https://watch.cuven.us/v1/rooms/${c}/ws?d=${dev}`, { headers: { ...H(tok), Upgrade: 'websocket' } });
    const ws = res.webSocket, inbox = [];
    ws.addEventListener('message', e => inbox.push(JSON.parse(e.data)));
    ws.accept();
    const me = { ws, inbox, send: o => ws.send(JSON.stringify(o)), beat: null,
      async next(t, f = () => true, ms = 2500) { const end = Date.now() + ms; while (Date.now() < end) { const i = inbox.findIndex(m => m.t === t && f(m)); if (i >= 0) return inbox.splice(i, 1)[0]; await sleep(15); } return null; },
      beats() { this.beat = setInterval(() => { try { ws.send('{"t":"ping","c":1}'); } catch {} }, 250); return this; },
      quiet() { clearInterval(this.beat); return this; } };
    me.send({ t: 'hello' });
    me.welcome = await me.next('welcome');
    return me;
  };
  const look = async c => { const o = await (await mf2.dispatchFetch(`https://watch.cuven.us/v1/rooms/${c}`, { headers: H('tok-a') })).json(); return { ...o.state, now: o.state.playing ? o.state.pos + Math.max(0, o.s - o.state.at) / 1000 : o.state.pos, n: o.members.length }; };
  const playing = async (c, ...who) => {
    who[0].send({ t: 'start', pos: 600 });
    for (const w of who) { await w.next('state', m => m.state.cause === 'start'); w.send({ t: 'loaded', path: media.path }); }
    for (const w of who) await w.next('state', m => m.state.playing);
  };

  await Promise.all([
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats();
      await playing(c, a);
      await sleep(1000);
      a.quiet().ws.close(1000, 'gone');
      await sleep(200);
      const cut = await look(c);
      ok(cut.playing, '一个人断开：60 秒内先不停（回来就接着）');
      await sleep(3200);
      const st = await look(c);
      ok(!st.playing && Math.abs(st.now - 601.1) < 0.7, `没回来：停在断开的那一刻（${st.now.toFixed(1)} 秒，断开时约 601），不多走等他的那 60 秒`);
      const b = await open(c, 'tok-a', 'dev-a-0001');
      ok(!b.welcome.state.playing && b.welcome.state.pos === st.pos, '他回来：还在那儿');
      b.ws.close();
    })(),
    (async () => {
      const c = await room();
      let a = (await open(c, 'tok-a', 'dev-a-0001')).beats();
      await playing(c, a);
      await sleep(900);
      a.quiet().ws.close(1000, 'net');
      await sleep(500);
      a = (await open(c, 'tok-a', 'dev-a-0001')).beats();
      ok(a.welcome.state.playing && a.welcome.state.cause === 'resume', '断一下马上回来：房间接着放，不停');
      await sleep(2600);
      ok((await look(c)).playing, '回来以后一直有心跳：过了那 60 秒也不停');
      a.quiet().ws.close();
    })(),
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats(), b = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      await playing(c, a, b);
      await sleep(1000);
      // 两个人都锁了屏：心跳停了，连接却都还挂着
      a.quiet(); b.quiet();
      await sleep(3500);
      ok((await look(c)).now > 603.5, '连接都没断：服务器这会儿还以为在放');
      const a2 = (await open(c, 'tok-a', 'dev-a-0001')).beats();
      const st = a2.welcome.state;
      ok(!st.playing && st.cause === 'pause' && Math.abs(st.pos - 601.1) < 0.8, `先回来的那位：停在大家锁屏的时候（${st.pos.toFixed(1)} 秒），不跳到很后面`);
      const b2 = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      ok(!b2.welcome.state.playing && b2.welcome.state.pos === st.pos, '后回来的那位：也在那儿');
      for (const x of [a2, b2]) x.quiet().ws.close();
    })(),
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats(), b = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      await playing(c, a, b);
      b.quiet();
      await sleep(2600);
      const b2 = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      ok(b2.welcome.state.playing && (await look(c)).now > 602, '有一个人一直在看：另一位锁屏回来，房间照样往前走，跟上他');
      for (const x of [a, b2]) x.quiet().ws.close();
    })(),
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats(), b = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      a.send({ t: 'start', pos: 0 });
      await a.next('state', m => m.state.cause === 'start');
      const early = await a.next('state', m => m.state.playing, 2600);
      ok(!early, '两个人都还没准备好：等够了也不先放（没有人能放）');
      a.send({ t: 'loaded', path: media.path });
      const s = await a.next('state', m => m.state.playing, 3000);
      ok(s && s.state.cause === 'timeout' && s.state.pos === 0 && s.state.lateIds.length === 1, '有一个人好了：再等一小会儿就从开头放，另一位自己追上');
      for (const x of [a, b]) x.quiet().ws.close();
    })(),
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats(), b = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      a.send({ t: 'start', pos: 0 });
      await a.next('state', m => m.state.cause === 'start');
      await sleep(1800);
      a.send({ t: 'loaded', path: media.path });
      await sleep(700);
      b.send({ t: 'loaded', path: media.path });
      const s = await a.next('state', m => m.state.playing, 2000);
      ok(s && s.state.cause === 'resume' && !s.state.lateIds, '等够了才先后好的两个人：慢一点的那位也赶上开头（一起放，没有人被落下）');
      for (const x of [a, b]) x.quiet().ws.close();
    })(),
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats(), b = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      await playing(c, a, b);
      a.send({ t: 'buffer', on: true, pos: 600.2 }); b.send({ t: 'buffer', on: true, pos: 600.2 });
      await a.next('state', m => m.state.cause === 'wait');
      ok(!(await a.next('state', m => m.state.playing, 2500)), '两个人一起卡住：不往前走');
      a.send({ t: 'buffer', on: false }); b.send({ t: 'buffer', on: false });
      const s = await a.next('state', m => m.state.playing, 2000);
      ok(s && s.state.pos < 601, `都好了：从卡住的地方接着放（${s && s.state.pos.toFixed(1)} 秒）`);
      b.send({ t: 'buffer', on: true, pos: 601 });
      await a.next('state', m => m.state.cause === 'wait');
      const t = await a.next('state', m => m.state.playing, 2600);
      ok(t && t.state.cause === 'timeout' && t.state.lateIds.length === 1, '只有一个人卡住：照旧等够 10 秒就先放');
      for (const x of [a, b]) x.quiet().ws.close();
    })(),
    (async () => {
      const c = await room();
      const a = (await open(c, 'tok-a', 'dev-a-0001')).beats(), b = (await open(c, 'tok-b', 'dev-b-0001')).beats();
      a.send({ t: 'start', pos: 0 });
      await a.next('state', m => m.state.cause === 'start');
      const s = await a.next('state', m => m.state.playing, 9500);
      ok(s && s.state.cause === 'timeout', '一直都没好：最多等 3 分钟，还是放（不会永远停着）');
      for (const x of [a, b]) x.quiet().ws.close();
    })(),
  ]);
  await mf2.dispose();
}

console.log(`\n${pass} 通过，${fail} 失败`);
await mf.dispose();
const c = await cloud, q = await pool;
console.log('\n■■ Cuven 云端\n' + c.out + '\n■■ 快速添加\n' + q.out);
process.exit(fail || c.code || q.code ? 1 : 0);
