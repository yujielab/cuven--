// 一起看房间服务的本机测试：Miniflare 跑真的 Worker + Durable Object（WebSocket 休眠），账户服务用一个替身。
// 用法：npm i miniflare@4 && node watch/test.mjs watch/worker.js
import { Miniflare } from 'miniflare';
import fs from 'node:fs';

const script = fs.readFileSync(process.argv[2], 'utf8');
const seenUA = [];
const users = { 'tok-a': { id: 'u1', name: 'Solomon' }, 'tok-b': { id: 'u2', name: '小明' }, 'tok-c': { id: 'u3', name: '小红' } };
const mf = new Miniflare({
  modules: true,
  script,
  compatibilityDate: '2026-08-01',
  durableObjects: { WATCH: 'WatchRoom' },
  serviceBindings: {
    SECURITY: async req => {
      seenUA.push(req.headers.get('User-Agent') || '');
      const t = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/, '');
      const u = users[t];
      return u ? new Response(JSON.stringify({ user: u })) : new Response(JSON.stringify({ error: 'unauthorized' }), { status: 401 });
    },
  },
});

let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));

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
ok(r.status === 200 && /^\d{6}$/.test(created.code) && created.url.endsWith('/w/' + created.code), `建房 ${created.code}`);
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
ok(sa && sa.state.playing && sa.state.cause === 'resume', '小明好了：一起接着放');
await B.next('state'); await B.next('state');

// 小明又卡住、一直没好：10 秒后其他人继续（他好了再自己追上）
B.inbox.length = 0; A.inbox.length = 0;
B.send({ t: 'buffer', on: true, pos: 0 });
sa = await A.next('state');
ok(sa && sa.state.cause === 'wait', '小明又卡住：大家先等');
const t0 = Date.now();
sa = await A.next('state', 14000);
ok(sa && sa.state.playing && sa.state.cause === 'timeout' && Date.now() - t0 > 9000 && sa.state.late && sa.state.late[0] === '小明', `说出没好的是小明；等了 ${((Date.now() - t0) / 1000).toFixed(1)} 秒还没好：其他人继续放`);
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

console.log('■ 满员');
r = await mf.dispatchFetch('https://watch.cuven.us/v1/rooms', { method: 'POST', headers: { Authorization: 'Bearer tok-a' }, body: JSON.stringify({ media }) });
const code2 = (await r.json()).code;
for (let i = 0; i < 8; i++) users['t' + i] = { id: 'x' + i, name: 'P' + i };
const crowd = [];
for (let i = 0; i < 8; i++) { const c = await connect(code2, 't' + i); c.send({ t: 'hello' }); await c.next('welcome'); crowd.push(c); }
users['t9'] = { id: 'x9', name: 'P9' };
const ninth = await connect(code2, 't9');
ok(ninth.status === 409 && /最多 8 人/.test(ninth.body), '第 9 个人：房间已满');

console.log(`\n${pass} 通过，${fail} 失败`);
await mf.dispose();
process.exit(fail ? 1 : 0);
