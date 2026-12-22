// watch.cuven.us —「与好友一起看」的房间服务（用户要求 2026-12-18：长按「播放」和好友在各自设备上看同一部片）。
//
// 只转发控制信号、心跳和聊天，不经手视频：每个人照旧从串流服务拉片。
// 每个房间一个 Durable Object（WatchRoom），用 WebSocket 休眠：没人说话时不计时，几乎不花钱。
// 登录：App 带 Cuven 的访问令牌（Authorization: Bearer …），经服务绑定 SECURITY 问账户服务 /v1/me 认人（不另存密钥）。
//
// 接口
//   POST /v1/rooms                建房。{ media: { path, title, poster?, kind, seriesPath?, episode? } } → { code, url, room }
//   GET  /v1/rooms/:code          房间信息（加入前的确认页）
//   GET  /v1/rooms/:code/ws       WebSocket（同上要登录）
//   POST /v1/rooms/:code/invite   @ 邀请：{ to: 用户名或电子邮件 }。账户服务认人、发邀请邮件；记进房间的「已邀请」，推到对方的收件箱
//   GET  /v1/inbox/ws             收件箱 WebSocket（App 在前台时连着）：别人发来的邀请马上弹出；没连着的下次连上时补发（2 小时内有效）
//   GET  /w/:code                 分享出去的链接：落地页，点一下用 cuven://watch/:code 打开 App
//   /v1/admin/test…               后台发起的一起看测试（控制台用，带 X-Watch-Admin；见下面「后台测试」）
//
// 用户定的规则：所有人都能控制播放；有人缓冲时大家一起停，最多等 10 秒；带文字聊天。
// 邀请 2 小时内有效（房间里还有人在看时一直能加入）；最多 8 人。
//
// WebSocket 消息（JSON，字段 t 是类型）
//   客户端 → 服务器
//     hello  { avatar? }                            连上以后第一条（avatar：小头像 JPEG 的 base64，≤ 12 KB，可不带）
//     ping   { c }                                  校时：回 pong { c, s }（s 是服务器毫秒时间）
//     play   { pos } / pause { pos } / seek { pos }  播放、暂停、拖动（pos：秒）
//     buffer { on, pos }                            自己在缓冲 / 缓冲完了
//     media  { media }                              换片（连续剧的下一集）
//     chat   { text }                               文字聊天（≤ 300 字）
//     bye                                           自己离开
//     end                                           发起人结束（所有人）
//   服务器 → 客户端
//     welcome { you, room, members, invited, state, chat, s }    invited：邀请了、还没进来的人
//     invited { member: { uid, name, username, at }, by }      有人被邀请了（等候室里显示「等待加入」）
//     declined { member: { uid, name } }                    被邀请的人点了「×」（这次来不了）
//     state   { state: { playing, pos, at, by, cause } }   at 是服务器毫秒时间：playing 时现在的位置 = pos + (现在 - at) / 1000
//                                                           等够 10 秒还没好（cause timeout）：late 名字、lateIds 设备那一条的 id
//     media   { media, state, by }
//     member  { ev: join | leave | away | back | buffer | ready, member }
//     chat    { msg: { id, from: { id, name }, text, at } }
//     pong    { c, s }
//     ended   { by }
//     error   { code, message }

const MAX_MEMBERS = 8;
const JOIN_WINDOW = 2 * 3600_000;     // 邀请 2 小时内有效
const MAX_AGE = 12 * 3600_000;        // 一个房间最长 12 小时
const EMPTY_GRACE = 10 * 60_000;      // 人都走了 10 分钟后清掉
const AWAY_GRACE = 60_000;            // 掉线 60 秒内回来不算离开
const LIVE_MAX = 40_000;              // 40 秒没有心跳（App 每 10 秒一次）的连接：开播、换集时不等它（挂在后台、早就断了只是还没关）
const BEAT_KEEP = 15_000;             // 心跳隔 15 秒以上才记一次
const BEAT_SLACK = 10_000;            // 所以「最后在的时候」照记着的那次再加 10 秒
const SEEN_KEEP = 32;                 // 进来过的设备最多记 32 台
const WAIT_MAX = 10_000;              // 有人缓冲：大家最多等 10 秒
const WAIT_ALL_MAX = 3 * 60_000;      // 连着的人一个都没好：没有「大家」可以先放，接着等，最多 3 分钟
const WAIT_LATE = 3000;               // 这样等到第一个人好了：再给别人 3 秒
// 同一个人 5 分钟内最多让大家等 2 次，再卡就不等了（自己追）。用户要求 2026-12-20「不要频繁对齐互相卡顿」：以前 2 分钟 3 次，
// 一个人网络不好，所有人一会儿停一下。App 那边卡住 2.5 秒以上才说「在缓冲」（以前 0.6 秒），短的自己跟上
const WAIT_BUDGET = 2;
const WAIT_BUDGET_WINDOW = 300_000;
const CHAT_KEEP = 100;
const CHAT_MAX = 300;
const CHAT_RATE = 5;                  // 每人 10 秒最多 5 条
const AVATAR_MAX = 16_000;            // base64 字符数
// 同步（用户要求 2026-12-18「双方毫秒级同步」）
const LEAD_MIN = 150;                 // 一起开始（准备好了、缓冲好了）：定在稍后的同一时刻，至少留 150 毫秒
const LEAD_MAX = 800;
const LEAD_DEFAULT = 300;             // 还不知道大家网络多快时
const AT_PAST = 5_000;                // 客户端说「我在服务器时间几点按的」：最多信 5 秒前
const AT_FUTURE = 500;

const CODE_RE = /^\d{6}$/;

class HttpError extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

const json = (data, status = 200, headers = {}) =>
  new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...headers } });

function stub(env, code) {
  return env.WATCH.get(env.WATCH.idFromName('room:' + code));
}

function inbox(env, uid) {
  return env.INBOX.get(env.INBOX.idFromName('inbox:' + uid));
}

/** 转给账户服务的请求头：令牌、这个人设备的 User-Agent 和 IP（账户服务认人时要过风控，见下） */
function securityHeaders(request) {
  const headers = { Authorization: request.headers.get('Authorization') || '', 'User-Agent': request.headers.get('User-Agent') || 'Cuven' };
  const ip = request.headers.get('CF-Connecting-IP');
  if (ip) headers['CF-Connecting-IP'] = ip;
  return headers;
}

/** 问账户服务这是谁（令牌由账户服务认；这里只要 id 和名字） */
async function whoami(env, request) {
  const auth = request.headers.get('Authorization') || '';
  if (!/^Bearer\s+\S+/.test(auth)) throw new HttpError(401, 'unauthorized', '请先登录');
  // 账户服务每次认人都会过一遍风控（看 User-Agent、来源 IP）：原样带上这个人设备的。
  // 不带 User-Agent 会被当成「用脚本调接口」直接停用账户（风控规则 client），千万别删
  const headers = securityHeaders(request);
  let res;
  try {
    res = await env.SECURITY.fetch('https://security.cuven.us/v1/me', { headers });
  } catch {
    throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  }
  if (res.status === 401) throw new HttpError(401, 'unauthorized', '登录已过期，请重新登录');
  if (!res.ok) throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  const body = await res.json().catch(() => null);
  const u = body && body.user;
  if (!u || !u.id) throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  return { id: String(u.id), name: String(u.name || '').trim().slice(0, 40) || '朋友' };
}

/** 片子的信息：只收这几样，字段长度有上限 */
function cleanMedia(m) {
  if (!m || typeof m !== 'object') throw new HttpError(400, 'bad_media', '缺少影片信息');
  const path = String(m.path || '').slice(0, 1000);
  const title = String(m.title || '').trim().slice(0, 200);
  if (!path || !title) throw new HttpError(400, 'bad_media', '缺少影片信息');
  const out = { path, title, kind: m.kind === 'episode' ? 'episode' : 'movie' };
  if (m.poster) out.poster = String(m.poster).slice(0, 500);
  if (m.subtitle) out.subtitle = String(m.subtitle).slice(0, 200);
  if (m.seriesPath) out.seriesPath = String(m.seriesPath).slice(0, 1000);
  if (Number.isInteger(m.episode)) out.episode = m.episode;
  if (Number.isFinite(m.duration) && m.duration > 0) out.duration = Math.min(m.duration, 86400);
  return out;
}

const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

/** 分享出去的链接点开的那一页：谁邀请你看什么、「在 Cuven 里打开」（不给人看房间码：用户要求「移除房间号概念」） */
/** 邀请页用哪种语言：照浏览器的 Accept-Language，规则和 App 的「跟随系统」一样 —— 排在前面的先碰到中文就是中文，先碰到英文就是英文，
 *  两样都没有（日语、法语……）用英文。没带这个头的（抓链接预览的爬虫）照旧是中文 */
function pageLang(request) {
  const tags = String(request.headers.get('Accept-Language') || '').split(',').map((part, i) => {
    const [tag, ...params] = part.split(';').map(x => x.trim().toLowerCase());
    const q = params.find(x => x.startsWith('q='));
    const w = q ? Number(q.slice(2)) : 1;
    return { tag, q: Number.isFinite(w) ? w : 0, i };
  }).filter(t => t.tag && t.tag !== '*' && t.q > 0).sort((a, b) => b.q - a.q || a.i - b.i);
  for (const { tag } of tags) {
    if (tag === 'zh' || tag.startsWith('zh-')) return 'zh';
    if (tag === 'en' || tag.startsWith('en-')) return 'en';
  }
  return tags.length ? 'en' : 'zh';
}

/** 邀请页上的字（中文 / 英文）。片名照房间里传的（App 传的是中文名）；没有名字的账户（「朋友」）英文写 A friend */
const LANDING_TEXT = {
  zh: {
    html: 'zh-CN',
    title: (host, film) => `${host} 邀请你一起看《${film}》`,
    heading: host => `${host} 邀请你一起看`,
    film: film => `《${film}》`,
    host: name => name,
    tip: '点右上角的「···」，选择「在 Safari 中打开」，再点「在 Cuven 里打开」。',
    open: '在 Cuven 里打开',
    hint: '没有反应？先安装 Cuven，再回来点一次「在 Cuven 里打开」。',
    download: '下载 Cuven',
    gone: '这个邀请已失效',
    goneHint: '一起看已经结束，或者邀请已超过 2 小时。请对方重新邀请你。',
  },
  en: {
    html: 'en',
    title: (host, film) => `${host} invited you to watch “${film}”`,
    heading: host => `${host} invited you to watch`,
    film: film => film,
    host: name => (name === '朋友' ? 'A friend' : name),
    tip: 'Tap ··· in the top-right corner, choose Open in Safari, then tap Open in Cuven.',
    open: 'Open in Cuven',
    hint: 'Nothing happened? Install Cuven first, then come back and tap Open in Cuven again.',
    download: 'Get Cuven',
    gone: 'This invite is no longer valid',
    goneHint: 'Watch Together has ended, or the invite is more than 2 hours old. Ask your friend to invite you again.',
  },
};

async function landing(env, code, request) {
  let info = null;
  try {
    const r = await stub(env, code).fetch('https://room/public');
    if (r.ok) info = await r.json();
  } catch {}
  const open = `cuven://watch/${code}`;
  const alive = info && !info.ended;
  const t = LANDING_TEXT[pageLang(request)];
  const host = alive ? t.host(info.host) : '';
  // 微信、QQ、微博这些 App 里的浏览器打不开别的 App：不自动跳（跳了也没反应），告诉人怎么办（以前只说「先安装 Cuven」，装了的人也卡住）
  const inApp = /MicroMessenger|QQ\/|Weibo|DingTalk|AlipayClient/i.test(request.headers.get('User-Agent') || '');
  const title = alive ? t.title(host, info.title) : t.gone;
  const poster = alive && info.poster ? `<img class="poster" src="${esc(info.poster)}" alt="">` : '';
  const body = alive
    ? `${poster}<h1>${esc(t.heading(host))}</h1><p class="film">${esc(t.film(info.title))}</p>
       ${inApp ? `<p class="tip">${esc(t.tip)}</p>` : ''}
       <a class="open" href="${esc(open)}">${esc(t.open)}</a>
       <p class="hint">${inApp ? '' : `${esc(t.hint)}<br>`}<a href="https://share.cuven.us">${esc(t.download)}</a></p>`
    : `<h1>${esc(t.gone)}</h1><p class="hint">${esc(t.goneHint)}</p>`;
  const html = `<!doctype html><html lang="${t.html}"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>${esc(title)}</title><meta property="og:title" content="${esc(title)}">
${alive && info.poster ? `<meta property="og:image" content="${esc(info.poster)}">` : ''}
<style>
:root{color-scheme:dark}
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0b0b0c;color:#f5f5f7;
font:16px/1.5 -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif;text-align:center}
main{padding:40px 28px;max-width:420px}
.poster{width:180px;aspect-ratio:2/3;object-fit:cover;border-radius:16px;box-shadow:0 20px 60px rgba(0,0,0,.6);margin-bottom:24px}
h1{font-size:22px;margin:0 0 6px;font-weight:700}
.film{font-size:19px;margin:0 0 28px;color:#d1d1d6}
.open{display:inline-block;background:#fff;color:#000;text-decoration:none;font-weight:600;padding:14px 34px;border-radius:999px}
.hint{color:#8e8e93;font-size:14px;margin-top:22px}.hint a{color:#64a8ff}
.tip{background:#1c1c1e;border-radius:14px;padding:12px 16px;margin:0 0 22px;font-size:15px;color:#f5f5f7}
</style></head><body><main>${body}</main>
${alive && !inApp ? `<script>setTimeout(function(){location.href=${JSON.stringify(open)}},300)</script>` : ''}
</body></html>`;
  // 同一个地址按浏览器语言出两种字：别让中间的缓存把一种语言的页面给了另一种语言的人（本来就是 no-store，这里写明）
  return new Response(html, { headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'Content-Language': t.html, 'Vary': 'Accept-Language' } });
}

/** @ 邀请：房间里的人邀请别人。账户服务认被邀请的人（用户名或电子邮件）并发邮件；这里记进房间、推到对方收件箱 */
async function invite(env, request, code) {
  const user = await whoami(env, request);
  const b = await request.json().catch(() => ({}));
  const to = String(b.to || '').trim().slice(0, 254);
  if (!to.replace(/^@+/, '')) throw new HttpError(400, 'bad_to', '输入对方的用户名或电子邮件');
  const room = stub(env, code);
  const check = await room.fetch('https://room/invite-check', { method: 'POST', body: JSON.stringify({ uid: user.id }) });
  if (!check.ok) return check;
  const { media, avatar } = await check.json();
  let res;
  try {
    res = await env.SECURITY.fetch('https://security.cuven.us/v1/watch/invite', {
      method: 'POST',
      headers: { ...securityHeaders(request), 'Content-Type': 'application/json' },
      body: JSON.stringify({ to, code, title: media.title }),
    });
  } catch {
    throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  }
  const body = await res.json().catch(() => null);
  if (!res.ok) {
    if (body && body.error && res.status < 500) return json({ error: body.error, message: body.message || '邀请没有发出去' }, res.status);
    throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  }
  const who = body && body.user;
  if (!who || !who.id) throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  const invitee = { id: String(who.id), name: String(who.name || '').slice(0, 40) || '朋友', username: who.username || null };
  const online = await deliverInvite(env, code, { id: user.id, name: user.name, ...(avatar ? { avatar } : {}) }, media, invitee);
  return json({ ok: true, user: invitee, mailed: !!body.mailed, online: online > 0 });
}

/** 邀请送到对方：房间记进「已邀请」（等候室里显示等待加入），对方的收件箱推一张邀请卡（App 在前台马上弹出来）。
 *  回对方有几台设备连着收件箱 */
async function deliverInvite(env, code, from, media, invitee, extra = {}) {
  await stub(env, code).fetch('https://room/invited', { method: 'POST', body: JSON.stringify({ user: invitee, by: { id: from.id, name: from.name } }) });
  const now = Date.now();
  const card = {
    id: crypto.randomUUID(), code,
    from,
    // path、seriesPath：对方的 App 拿它在自己的片库里认出这一部，按自己的界面语言显示片名（传的 title 是中文名）；老版本不认，照旧显示 title
    media: { title: media.title, subtitle: media.subtitle, poster: media.poster, kind: media.kind, path: media.path, seriesPath: media.seriesPath },
    to: { id: invitee.id, name: invitee.name },
    at: now, expires: now + JOIN_WINDOW,
    ...extra,
  };
  const push = await inbox(env, invitee.id).fetch('https://inbox/push', { method: 'POST', body: JSON.stringify(card) });
  return push.ok ? (await push.json()).online : 0;
}

/** 建房：随机一个没在用的六位码（撞上正在用的就换一个，最多试 8 次） */
async function createRoom(env, host, media, extra = {}) {
  for (let i = 0; i < 8; i++) {
    const code = String(crypto.getRandomValues(new Uint32Array(1))[0] % 1_000_000).padStart(6, '0');
    const res = await stub(env, code).fetch('https://room/create', { method: 'POST', body: JSON.stringify({ code, host, media, ...extra }) });
    if (res.status === 409) continue;
    if (!res.ok) throw new HttpError(502, 'create_failed', '一起看服务忙，请稍后再试');
    return { code, room: await res.json() };
  }
  throw new HttpError(503, 'busy', '一起看服务忙，请稍后再试');
}

// MARK: 后台测试（用户要求 2026-12-20「允许后台发起一起看测试」）
//
// 控制台（账户服务后台的「一起看测试」）带着 X-Watch-Admin 调，值是两边各存一份的机密 WATCH_ADMIN_KEY。
// 没设这个机密、或带的不对：这组接口当不存在（404）。
// 测试房间的发起人是「Cuven 测试」（TEST_HOST：不是真账户，也不连 WebSocket）。后台的每一下操作，房间里的人收到的
// 和真人按的一样：开始播放、播放 / 暂停 / 拖动、换集、缓冲（试「有人卡住大家一起等」）、发消息、结束。
// 只认后台建的测试房间（room.test）：别人的一起看，这组接口看不到也动不了。
//   POST /v1/admin/test                  建测试房间：{ media, to?: { id, name, username? }, playing?, pos? } → { code, url, room, invited }
//                                        playing：建成「已经在放」（从 pos 秒开始），试中途加入；to：顺手邀请（推到收件箱，不发邮件）
//   GET  /v1/admin/test/:code            现在的样子：人（缓冲、和时间线差多少毫秒、来回时间、最后一次心跳）、播放状态和位置、在等谁、已邀请、最近的聊天
//   POST /v1/admin/test/:code/:action    start { pos? } · play { pos? } · pause { pos? } · seek { pos } · media { media } ·
//                                        buffer · ready · chat { text } · invite { to } · end
const TEST_HOST = { id: 'cuven-test', name: 'Cuven 测试' };
const ADMIN_ACTIONS = new Set(['start', 'play', 'pause', 'seek', 'media', 'buffer', 'ready', 'chat', 'end']);

/** 带的 X-Watch-Admin 对不对（比哈希、按位比，不因为前面几位对了就快一点） */
async function adminOK(env, request) {
  const key = String(env.WATCH_ADMIN_KEY || '');
  const got = request.headers.get('X-Watch-Admin') || '';
  if (key.length < 24 || !got) return false;
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([crypto.subtle.digest('SHA-256', enc.encode(got)), crypto.subtle.digest('SHA-256', enc.encode(key))]);
  if (typeof crypto.subtle.timingSafeEqual === 'function') return crypto.subtle.timingSafeEqual(a, b);
  const x = new Uint8Array(a), y = new Uint8Array(b);
  let d = 0;
  for (let i = 0; i < x.length; i++) d |= x[i] ^ y[i];
  return d === 0;
}

/** 后台给的被邀请人（账户服务认好的）：{ id, name, username? } */
function cleanPerson(p) {
  if (!p || typeof p !== 'object' || !p.id) return null;
  return { id: String(p.id).slice(0, 64), name: String(p.name || '').trim().slice(0, 40) || '朋友', username: p.username ? String(p.username).slice(0, 40) : null };
}

async function adminTest(env, request, code, action) {
  const missing = () => json({ error: 'not_found', message: '没有这个接口' }, 404);
  if (!(await adminOK(env, request))) return missing();
  const method = request.method;
  if (!code) {
    if (method !== 'POST') return missing();
    const b = await request.json().catch(() => ({}));
    const media = cleanMedia(b.media);
    const to = cleanPerson(b.to);
    const { code: c, room } = await createRoom(env, { ...TEST_HOST }, media, { test: true, playing: b.playing === true, pos: clampPos(b.pos) });
    const online = to ? await deliverInvite(env, c, { ...TEST_HOST }, media, to, { test: true }) : 0;
    return json({ code: c, url: `https://watch.cuven.us/w/${c}`, room, invited: to ? { user: to, online: online > 0 } : null });
  }
  const room = stub(env, code);
  if (!action) return method === 'GET' ? await room.fetch('https://room/admin-info') : missing();
  if (method !== 'POST') return missing();
  const b = await request.json().catch(() => ({}));
  if (action === 'invite') {
    const to = cleanPerson(b.to);
    if (!to) throw new HttpError(400, 'bad_to', '缺少要邀请的人');
    const info = await room.fetch('https://room/admin-info');
    if (!info.ok) return info;
    const v = await info.json();
    if (v.room.ended) throw new HttpError(410, 'ended', '这次一起看已经结束了');
    const online = await deliverInvite(env, code, { ...TEST_HOST }, v.room.media, to, { test: true });
    return json({ ok: true, user: to, online: online > 0 });
  }
  if (!ADMIN_ACTIONS.has(action)) return json({ error: 'not_found', message: '没有这个操作' }, 404);
  return await room.fetch('https://room/admin', { method: 'POST', body: JSON.stringify({ ...b, action }) });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const method = request.method;
    try {
      if (url.pathname === '/v1/health') return json({ ok: true, service: 'cuven-watch', time: Date.now() });
      let m = /^\/w\/(\d{6})\/?$/.exec(url.pathname);
      if (m && method === 'GET') return await landing(env, m[1], request);

      if (url.pathname === '/v1/rooms' && method === 'POST') {
        const user = await whoami(env, request);
        const b = await request.json().catch(() => ({}));
        const media = cleanMedia(b.media);
        const { code, room } = await createRoom(env, user, media);
        return json({ code, url: `https://watch.cuven.us/w/${code}`, room });
      }

      m = /^\/v1\/admin\/test(?:\/(\d{6})(?:\/([a-z]+))?)?\/?$/.exec(url.pathname);
      if (m) return await adminTest(env, request, m[1], m[2]);

      m = /^\/v1\/rooms\/(\d{6})$/.exec(url.pathname);
      if (m && method === 'GET') {
        await whoami(env, request);
        return await stub(env, m[1]).fetch('https://room/info');
      }

      m = /^\/v1\/rooms\/(\d{6})\/ws$/.exec(url.pathname);
      if (m) {
        if ((request.headers.get('Upgrade') || '').toLowerCase() !== 'websocket') throw new HttpError(426, 'upgrade_required', '需要 WebSocket');
        const user = await whoami(env, request);
        // 同一个账户的几台设备（自己的 iPhone、iPad）各算一个人：设备编号在 ?d= 里
        const d = url.searchParams.get('d') || '';
        if (/^[A-Za-z0-9-]{8,64}$/.test(d)) user.device = d;
        const h = new Headers(request.headers);
        h.set('X-Watch-User', encodeURIComponent(JSON.stringify(user)));
        return await stub(env, m[1]).fetch(new Request('https://room/ws', { headers: h }));
      }
      m = /^\/v1\/rooms\/(\d{6})\/invite$/.exec(url.pathname);
      // 一定要 await：不然里面抛的错（没登录、找不到人）绕过下面的 catch，变成 500
      if (m && method === 'POST') return await invite(env, request, m[1]);

      if (url.pathname === '/v1/inbox/ws') {
        if ((request.headers.get('Upgrade') || '').toLowerCase() !== 'websocket') throw new HttpError(426, 'upgrade_required', '需要 WebSocket');
        const user = await whoami(env, request);
        return await inbox(env, user.id).fetch(new Request('https://inbox/ws', { headers: request.headers }));
      }
      return json({ error: 'not_found', message: '没有这个接口' }, 404);
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.code, message: e.message }, e.status);
      console.error('watch:', e && (e.stack || e.message));
      return json({ error: 'internal', message: '一起看服务出错了，请稍后再试' }, 500);
    }
  },
};

// MARK: 房间（Durable Object）

export class WatchRoom {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.room = null;     // { code, host: { id, name }, media, created, ended }
    this.state = null;    // { playing, pos, at, by: { id, name } | null, cause }
    this.wait = null;     // { ids: [...], until, from }
    this.away = {};       // id → { name, until }
    this.waits = {};      // id → [让大家等的时刻…]（WAIT_BUDGET）
    this.chatTimes = {};  // id → [发言时刻…]（CHAT_RATE）
    this.invited = {};    // 账户 → { uid, name, username, at, by }：邀请了、还没进来的人
    this.seen = {};       // 设备那一条的 id → 最后一次打招呼的时刻：进来过的（重连、服务重启后都能回来，回来算「回来」不算新加入）
    ctx.blockConcurrencyWhile(async () => {
      const v = await ctx.storage.get(['room', 'state', 'wait', 'away', 'invited', 'seen']);
      this.room = v.get('room') || null;
      this.state = v.get('state') || null;
      this.wait = v.get('wait') || null;
      this.away = v.get('away') || {};
      this.invited = v.get('invited') || {};
      this.seen = v.get('seen') || {};
    });
  }

  // MARK: HTTP（外面那个 Worker 转进来的）

  async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path === '/create') {
      const b = await request.json();
      const now = Date.now();
      if (this.room && !this.room.ended && now < this.room.created + MAX_AGE) return json({ error: 'in_use' }, 409);
      await this.ctx.storage.deleteAll();
      this.room = { code: b.code, host: b.host, media: b.media, created: now, ended: false };
      this.state = { playing: false, pos: 0, at: now, by: null, cause: 'created', seq: 1 };
      if (b.test === true) {
        // 后台测试的房间：只有后台那组接口认得它。可以建成「已经在放」（从 pos 秒开始）：试中途加入，进来就跟上正在放的地方
        this.room.test = true;
        if (b.playing === true) {
          this.room.started = true;
          this.state = { playing: true, pos: clampPos(b.pos), at: now, by: { id: String(b.host.id), name: b.host.name }, cause: 'play', seq: 1 };
        }
      }
      this.wait = null;
      this.away = {};
      this.invited = {};
      this.seen = {};
      await this.persist();
      await this.schedule();
      return json(this.publicRoom());
    }
    if (path === '/invite-check') {
      // 能不能从这个房间邀请别人：房间还在、邀请人在房间里（发起人、在线的、掉线还没过 60 秒的）
      const b = await request.json();
      if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
      if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
      if (!this.joinable(null)) return json({ error: 'expired', message: '邀请已过期' }, 410);
      const uid = String(b.uid || '');
      const inRoom = String(this.room.host.id) === uid || this.members().some(m => (m.uid || m.id) === uid) || Object.values(this.away).some(a => a.uid === uid);
      if (!inRoom) return json({ error: 'not_member', message: '先加入这次一起看，才能邀请别人' }, 403);
      if (this.occupied() >= MAX_MEMBERS) return json({ error: 'full', message: `房间已满（最多 ${MAX_MEMBERS} 人）` }, 409);
      const avatar = await this.ctx.storage.get('avatar:' + uid);
      return json({ media: this.room.media, avatar: avatar || null });
    }
    if (path === '/invited') {
      const b = await request.json();
      const u = b.user || {};
      if (!this.room || this.room.ended || !u.id) return json({ ok: false });
      if (!this.members().some(m => (m.uid || m.id) === u.id)) {
        this.invited[u.id] = { uid: u.id, name: u.name, username: u.username || null, at: Date.now(), by: b.by || null };
        const keep = Object.values(this.invited).sort((x, y) => y.at - x.at).slice(0, 16);
        this.invited = Object.fromEntries(keep.map(x => [x.uid, x]));
        await this.persist();
        this.broadcast({ t: 'invited', member: this.invited[u.id], by: b.by || null });
      }
      return json({ ok: true });
    }
    if (path === '/declined') {
      // 被邀请的人在收件箱里点了「×」：从「已邀请」里拿掉，告诉房间里的人
      const b = await request.json().catch(() => ({}));
      const uid = String(b.uid || '');
      const inv = this.invited[uid];
      if (!this.room || this.room.ended || !inv) return json({ ok: false });
      delete this.invited[uid];
      await this.persist();
      this.broadcast({ t: 'declined', member: { uid, name: inv.name } });
      return json({ ok: true });
    }
    if (path === '/info') {
      if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
      if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
      if (!this.joinable(null)) return json({ error: 'expired', message: '邀请已过期' }, 410);
      return json({ room: this.publicRoom(), members: this.members().map(m => ({ id: m.id, name: m.name })), state: this.state, s: Date.now() });
    }
    if (path === '/public') {
      if (!this.room) return json({ ended: true });
      return json({ ended: this.room.ended || !this.joinable(null), host: this.room.host.name, title: this.room.media.title, poster: this.room.media.poster || null, count: this.members().length });
    }
    if (path === '/admin-info' || path === '/admin') {
      // 后台测试（见上面「后台测试」）：只认后台建的测试房间
      if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
      if (!this.room.test) return json({ error: 'not_test', message: '只能看、只能动后台建的测试房间' }, 403);
      if (path === '/admin') {
        const b = await request.json().catch(() => ({}));
        try {
          await this.adminAct(String(b.action || ''), b);
        } catch (e) {
          if (e instanceof HttpError) return json({ error: e.code, message: e.message }, e.status);
          throw e;
        }
      }
      return json(await this.adminView());
    }
    if (path === '/ws') return this.accept(request);
    return json({ error: 'not_found' }, 404);
  }

  /** 后台看测试房间：人（缓冲、和时间线差多少、来回时间、最后一次心跳）、播放状态和现在的位置、在等谁、已邀请、最近的聊天 */
  async adminView() {
    const now = Date.now();
    const members = [];
    for (const a of this.members()) {
      members.push({ id: a.id, uid: a.uid || a.id, name: a.name, device: a.label || null, buffering: !!a.buffering,
        rtt: Number.isFinite(a.rtt) ? a.rtt : null, drift: Number.isFinite(a.drift) ? a.drift : null,
        seenAt: a.seenAt || a.joined || null, joined: a.joined || null });
    }
    for (const [id, a] of Object.entries(this.away)) members.push({ id, uid: a.uid || id, name: a.name, device: a.label || null, away: true, until: a.until });
    const chat = ((await this.ctx.storage.get('chat')) || []).slice(-20);
    return {
      room: { ...this.publicRoom(), ended: !!this.room.ended, test: true },
      state: this.state,
      position: this.state ? Math.round(expected(this.state, now) * 1000) / 1000 : 0,
      wait: this.wait ? { ids: this.wait.ids, until: this.wait.until, load: !!this.wait.load } : null,
      members, invited: Object.values(this.invited), chat, s: now,
    };
  }

  /** 后台的一下操作：房间里的人收到的和真人按的一样（是谁按的：TEST_HOST）。不对的操作抛 HttpError */
  async adminAct(action, b) {
    if (this.room.ended) throw new HttpError(410, 'ended', '这次一起看已经结束了');
    const now = Date.now();
    const me = { id: String(this.room.host.id), name: this.room.host.name };
    switch (action) {
      case 'start': {
        if (this.room.started) throw new HttpError(409, 'started', '已经开始了');
        this.room.started = true;
        this.loadWait(clampPos(b.pos), me, 'start', now);
        // 没人在（或者连着的都早就没了心跳）：不用等谁准备好，直接放
        if (!this.wait.ids.length) {
          await this.resume('resume');
        } else {
          this.broadcast({ t: 'state', state: this.state });
          await this.persist();
        }
        break;
      }
      case 'play':
      case 'pause':
      case 'seek': {
        const given = b.pos != null && b.pos !== '' && Number.isFinite(Number(b.pos));
        if (action === 'seek' && !given) throw new HttpError(400, 'bad_pos', '要跳到第几秒');
        const pos = given ? clampPos(b.pos) : clampPos(expected(this.state, now));
        const playing = action === 'play' ? true : action === 'pause' ? false : (this.wait ? true : this.state.playing);
        this.wait = null;
        this.room.started = true;
        // 后台这边没有播放器：开始放定在稍后的同一时刻（和等大家准备好一样留出最慢那台收到的时间），大家到点一起放
        this.setState({ playing, pos, at: playing ? now + this.lead() : now, by: me, cause: action });
        this.broadcast({ t: 'state', state: this.state });
        await this.persist();
        break;
      }
      case 'media': {
        const media = cleanMedia(b.media);
        if (this.room.media && media.path === this.room.media.path) throw new HttpError(409, 'same_media', '已经是这一集了');
        this.room.media = media;
        this.room.started = true;
        this.loadWait(0, me, 'media', now);
        this.broadcast({ t: 'media', media, state: this.state, by: me });
        if (!this.wait.ids.length) await this.resume('resume');
        else await this.persist();
        break;
      }
      case 'buffer': {
        // 「Cuven 测试」卡住了：大家停在现在的地方等它，最多 10 秒（试「有人缓冲时大家一起停」）
        if (!this.state.playing || this.wait) throw new HttpError(409, 'not_playing', '正在播放时才能试缓冲');
        const pos = clampPos(expected(this.state, now));
        this.wait = { ids: [me.id], until: now + WAIT_MAX, from: pos };
        this.setState({ playing: false, pos, at: now, by: me, cause: 'wait' });
        this.broadcast({ t: 'member', ev: 'buffer', member: me });
        this.broadcast({ t: 'state', state: this.state });
        await this.persist();
        break;
      }
      case 'ready': {
        if (!this.wait || !this.wait.ids.includes(me.id)) throw new HttpError(409, 'not_waiting', '大家没有在等「Cuven 测试」');
        this.broadcast({ t: 'member', ev: 'ready', member: me });
        this.wait.ids = this.wait.ids.filter(x => x !== me.id);
        if (!this.wait.ids.length) await this.resume('resume');
        else await this.persist();
        break;
      }
      case 'chat': {
        const text = String(b.text || '').replace(/\s+/g, ' ').trim().slice(0, CHAT_MAX);
        if (!text) throw new HttpError(400, 'empty', '写点什么再发');
        const item = { id: crypto.randomUUID(), from: me, text, at: now };
        const chat = ((await this.ctx.storage.get('chat')) || []).concat(item).slice(-CHAT_KEEP);
        await this.ctx.storage.put('chat', chat);
        this.broadcast({ t: 'chat', msg: item });
        return;
      }
      case 'end': {
        this.room.ended = true;
        await this.persist();
        this.broadcast({ t: 'ended', by: me });
        for (const s of this.ctx.getWebSockets()) { try { s.close(1000, 'ended'); } catch {} }
        await this.ctx.storage.setAlarm(Date.now() + 60_000);
        await this.clearInvites();
        return;
      }
      default:
        throw new HttpError(404, 'not_found', '没有这个操作');
    }
    await this.schedule();
  }

  publicRoom() {
    const r = this.room;
    return { code: r.code, host: r.host, media: r.media, created: r.created, joinUntil: r.created + JOIN_WINDOW, started: !!r.started };
  }

  /** 还能不能加入：没结束、没超过最长时间；邀请 2 小时内有效，房间里有人时一直能进；
   *  进来过的（重连；服务更新后大家同时断开、房间里一时没人）随时能回来 */
  joinable(userId) {
    const r = this.room;
    if (!r || r.ended) return false;
    const now = Date.now();
    if (now > r.created + MAX_AGE) return false;
    if (userId && (this.members().some(m => m.id === userId) || this.away[userId] || this.seen[userId])) return true;
    return now < r.created + JOIN_WINDOW || this.members().length > 0;
  }

  async accept(request) {
    let user;
    try { user = JSON.parse(decodeURIComponent(request.headers.get('X-Watch-User') || '')); } catch { user = null; }
    if (!user || !user.id) return json({ error: 'unauthorized', message: '请先登录' }, 401);
    if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
    if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
    // 房间里的「一个人」是一台设备：账户 + 设备编号（同一个账户的几台设备可以一起进来）
    const key = user.device ? `${user.id}:${user.device}` : String(user.id);
    if (!this.joinable(key)) return json({ error: 'expired', message: '邀请已过期' }, 410);
    // 掉线 60 秒内等着回来的人也占着位置（以前他的位置被新来的人占了，回来时说房间已满）
    const back = this.members().some(m => m.id === key) || !!this.away[key];
    if (!back && this.occupied() >= MAX_MEMBERS) {
      return json({ error: 'full', message: `房间已满（最多 ${MAX_MEMBERS} 人）` }, 409);
    }
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    // 同一台设备重连：旧的那条关掉（不算离开）
    let before = 0;
    for (const old of this.ctx.getWebSockets(key)) {
      try {
        const a = old.deserializeAttachment() || {};
        if (!a.left && !a.replaced) before = Math.max(before, a.seenAt || a.joined || 0);
        old.serializeAttachment({ ...a, replaced: true });
        old.close(4001, 'replaced');
      } catch {}
    }
    this.ctx.acceptWebSocket(server, [key]);
    // before：顶掉的那条最后一次心跳（见 freezeIfUnwatched）
    server.serializeAttachment({ id: key, uid: String(user.id), name: user.name, buffering: false, hello: false, joined: Date.now(), ...(before ? { before } : {}) });
    return new Response(null, { status: 101, webSocket: client });
  }

  // MARK: WebSocket（休眠 API）

  async webSocketMessage(ws, raw) {
    if (typeof raw !== 'string' || raw.length > 64_000) return;
    let msg;
    try { msg = JSON.parse(raw); } catch { return; }
    const me = ws.deserializeAttachment();
    if (!me || !this.room) return;
    const now = Date.now();
    if (this.room.ended) {
      this.send(ws, { t: 'ended', by: null });
      return;
    }
    switch (msg.t) {
      case 'ping': {
        // 这台设备量到的来回时间（r，毫秒）、和房间的时间线差多少（d，毫秒；没在放时 null）：记在连接上
        // （一起开始时按最慢的那台留时间；回 pong 时带上别人的 d，面板上显示大家同步得怎样）。不多发消息
        const next = { ...me };
        let changed = false;
        const rtt = Number(msg.r);
        if (msg.r != null && Number.isFinite(rtt) && rtt >= 0 && rtt < 10_000 && Math.abs((me.rtt ?? -1e9) - rtt) >= 10) { next.rtt = Math.round(rtt); changed = true; }
        // 最后一次心跳（开播、换集时不等早就没动静的连接；都没动静了时间线停在那时）：隔 15 秒以上才记一次
        if (!me.seenAt || now - me.seenAt >= BEAT_KEEP) { next.seenAt = now; changed = true; }
        const d = Number(msg.d);
        if (msg.d === null && me.drift != null) { delete next.drift; changed = true; }
        else if (msg.d != null && Number.isFinite(d) && Math.abs(d) < 3_600_000 && Math.round(d) !== me.drift) { next.drift = Math.round(d); changed = true; }
        if (changed) ws.serializeAttachment(next);
        this.send(ws, { t: 'pong', c: msg.c, s: now, sync: this.syncMap(ws) });
        return;
      }
      case 'hello': {
        const avatar = typeof msg.avatar === 'string' && msg.avatar.length <= AVATAR_MAX && /^[A-Za-z0-9+/=]+$/.test(msg.avatar) ? msg.avatar : null;
        if (avatar) await this.ctx.storage.put('avatar:' + (me.uid || me.id), avatar);
        const label = typeof msg.device === 'string' ? msg.device.replace(/[^\p{L}\p{N} ]/gu, '').slice(0, 20) : '';
        if (label) me.label = label;
        // 回来（不是新加入）：掉线 60 秒内、这条连接打过招呼、或者以前进来过（快速重连时旧连接已被顶掉，服务更新后大家同时断开）
        const back = !!this.away[me.id] || me.hello || !!this.seen[me.id];
        delete this.away[me.id];
        const uid = me.uid || me.id;
        const wasInvited = !!this.invited[uid];
        if (wasInvited) delete this.invited[uid];
        this.seen[me.id] = now;
        const idle = this.freezeIfUnwatched(me, now);
        delete this.room.emptyAt;
        delete me.before;
        const ids = Object.keys(this.seen);
        if (ids.length > SEEN_KEEP) for (const k of ids.sort((x, y) => this.seen[x] - this.seen[y]).slice(0, ids.length - SEEN_KEEP)) delete this.seen[k];
        ws.serializeAttachment({ ...me, hello: true, seenAt: now });
        me.hello = true;
        await this.persist();
        const chat = (await this.ctx.storage.get('chat')) || [];
        this.send(ws, { t: 'welcome', you: { id: me.id, uid: me.uid || me.id, name: me.name }, room: this.publicRoom(), members: await this.memberList(true), invited: Object.values(this.invited), state: this.state, chat, s: now });
        this.broadcast({ t: 'member', ev: back ? 'back' : 'join', member: await this.memberCard(me, true) }, ws);
        if (idle) this.broadcast({ t: 'state', state: this.state }, ws);
        await this.schedule();
        // 被 @ 邀请的人进来了：他所有设备上的那条邀请都收起来（App 自己也会收；这里兜底，比如从邀请链接进来的）
        if (wasInvited) await this.clearInbox(uid);
        return;
      }
      case 'start': {
        // 等候室里有人点了「开始播放」：大家先把片子准备好、停在起点，都好了（或者等够 10 秒）一起放
        if (this.room.started) return;
        this.room.started = true;
        this.loadWait(clampPos(msg.pos), me, 'start', now);
        this.broadcast({ t: 'state', state: this.state });
        await this.persist();
        await this.schedule();
        return;
      }
      case 'loaded': {
        // 这个人的播放器把这一集准备好了
        if (!this.wait || !this.wait.load || !this.wait.ids.includes(me.id)) return;
        if (msg.path && this.room.media && msg.path !== this.room.media.path) return;
        this.wait.ids = this.wait.ids.filter(x => x !== me.id);
        await this.oneReady(now);
        return;
      }
      case 'play':
      case 'pause':
      case 'seek': {
        const pos = clampPos(msg.pos);
        const playing = msg.t === 'play' ? true : msg.t === 'pause' ? false : (this.wait ? true : this.state.playing);
        // 放着时的时间线用按的那一刻（客户端换算成服务器时间带过来，at）：比服务器收到时早半个来回，别人不会因此慢半拍
        const at = playing ? clampAt(msg.at, now) : now;
        this.wait = null;
        this.room.started = true;
        // id：这一下操作的编号，原样带回去（按的那台认得出自己的回声）
        this.setState({ playing, pos, at, by: { id: me.id, name: me.name }, cause: msg.t }, cleanID(msg.id));
        // 先发再存：播放状态不用等写盘确认（写盘时发出去的消息会被一起拦着）
        this.broadcast({ t: 'state', state: this.state });
        await this.persist();
        await this.schedule();
        return;
      }
      case 'buffer': {
        const on = !!msg.on;
        // 开播 / 换集时大家在准备（load）：只等 loaded，不看缓冲（以前旧片源缓冲好了那一句「好了」会把还没准备好的人也算进去，提前开播）
        const bw = this.wait && !this.wait.load ? this.wait : null;
        const inWait = !!(bw && bw.ids.includes(me.id));
        // 重连上的新连接一开始算「没在缓冲」：它说「好了」时房间还在等它，照样算数（以前被当成重复的，大家白等 10 秒还怪他网络慢）
        if (on === !!me.buffering && !(!on && inWait)) return;
        ws.serializeAttachment({ ...me, buffering: on });
        this.broadcast({ t: 'member', ev: on ? 'buffer' : 'ready', member: { id: me.id, name: me.name } }, ws);
        if (on) {
          const playing = this.state.playing || !!bw;
          const times = (this.waits[me.id] || []).filter(x => now - x < WAIT_BUDGET_WINDOW);
          if (playing && times.length < WAIT_BUDGET) {
            times.push(now);
            this.waits[me.id] = times;
            if (!this.wait) {
              // 大家停在他卡住的地方（比服务器算的位置早，最多早 5 秒），等他最多 10 秒
              const at = expected(this.state, now);
              const his = Number.isFinite(Number(msg.pos)) ? clampPos(msg.pos) : at;
              const pos = Math.min(at, Math.max(at - 5, his));
              this.wait = { ids: [me.id], until: now + WAIT_MAX, from: pos };
              this.setState({ playing: false, pos, at: now, by: { id: me.id, name: me.name }, cause: 'wait' });
              this.broadcast({ t: 'state', state: this.state });
            } else if (bw && !bw.ids.includes(me.id)) {
              bw.ids.push(me.id);
            }
            await this.persist();
            await this.schedule();
          }
        } else if (bw) {
          bw.ids = bw.ids.filter(x => x !== me.id);
          await this.oneReady(now);
        }
        return;
      }
      case 'media': {
        let media;
        try { media = cleanMedia(msg.media); } catch { return; }
        // 播完时每个人的播放器都会自己接下一集：第一个说的算，后面同一集的不再重来
        if (this.room.media && media.path === this.room.media.path) return;
        this.room.media = media;
        this.room.started = true;
        this.loadWait(0, me, 'media', now);
        this.broadcast({ t: 'media', media, state: this.state, by: { id: me.id, name: me.name } });
        await this.persist();
        await this.schedule();
        return;
      }
      case 'chat': {
        const text = String(msg.text || '').replace(/\s+/g, ' ').trim().slice(0, CHAT_MAX);
        if (!text) return;
        const times = (this.chatTimes[me.id] || []).filter(x => now - x < 10_000);
        if (times.length >= CHAT_RATE) {
          this.send(ws, { t: 'error', code: 'chat_rate', message: '发得太快了，稍等一下' });
          return;
        }
        times.push(now);
        this.chatTimes[me.id] = times;
        const item = { id: crypto.randomUUID(), from: { id: me.id, name: me.name }, text, at: now };
        const chat = ((await this.ctx.storage.get('chat')) || []).concat(item).slice(-CHAT_KEEP);
        await this.ctx.storage.put('chat', chat);
        this.broadcast({ t: 'chat', msg: item });
        return;
      }
      case 'bye':
        delete this.seen[me.id];
        ws.serializeAttachment({ ...me, left: true });
        try { ws.close(1000, 'bye'); } catch {}
        await this.left(me, ws);
        return;
      case 'end': {
        if ((me.uid || me.id) !== String(this.room.host.id)) {
          this.send(ws, { t: 'error', code: 'not_host', message: '只有发起人能结束一起看' });
          return;
        }
        this.room.ended = true;
        await this.persist();
        this.broadcast({ t: 'ended', by: { id: me.id, name: me.name } });
        for (const s of this.ctx.getWebSockets()) { try { s.close(1000, 'ended'); } catch {} }
        await this.ctx.storage.setAlarm(Date.now() + 60_000);
        await this.clearInvites();
        return;
      }
      default:
        return;
    }
  }

  async webSocketClose(ws, code) {
    const me = ws.deserializeAttachment();
    if (!me || me.left || me.replaced || !this.room || this.room.ended) return;
    try { ws.close(code === 1005 ? 1000 : code, 'closed'); } catch {}
    // 掉线：60 秒内回来不算离开（先告诉大家「暂时离开」）
    this.away[me.id] = { name: me.name, uid: me.uid || me.id, label: me.label || '', until: Date.now() + AWAY_GRACE };
    if (this.wait && this.wait.ids.includes(me.id)) {
      this.wait.ids = this.wait.ids.filter(x => x !== me.id);
      if (!this.wait.ids.length) await this.resume('resume');
    }
    // 这一下以后没有别人连着了：记下什么时候开始没人在看（60 秒后还没人回来，时间线停在这一刻，见 freezeIfEmpty；有人回来就作废）
    if (!this.members().some(m => m.id !== me.id)) this.room.emptyAt = lastHeard(me, Date.now());
    await this.persist();
    this.broadcast({ t: 'member', ev: 'away', member: { id: me.id, name: me.name } });
    await this.schedule();
  }

  async webSocketError(ws) {
    await this.webSocketClose(ws, 1011);
  }

  async left(me) {
    delete this.away[me.id];
    if (this.wait && this.wait.ids.includes(me.id)) {
      this.wait.ids = this.wait.ids.filter(x => x !== me.id);
      if (!this.wait.ids.length) await this.resume('resume');
    }
    this.freezeIfEmpty();
    await this.persist();
    this.broadcast({ t: 'member', ev: 'leave', member: { id: me.id, name: me.name } });
    await this.schedule();
  }

  /** 等的人都好了（或者等够 10 秒）：从停下的地方接着放。等够 10 秒的那次带上还没好的人的名字。
   *  不是「收到就放」：定在稍后的同一时刻（at 在将来，留够最慢那台收到消息的时间），大家停在同一格、到点同时放 */
  async resume(cause) {
    const now = Date.now();
    const pos = this.wait ? this.wait.from : this.state.pos;
    const lateIds = cause === 'timeout' && this.wait ? this.wait.ids.slice(0, MAX_MEMBERS) : [];
    const late = lateIds.map(id => this.nameOf(id)).filter(Boolean);
    this.wait = null;
    this.setState({ playing: true, pos, at: now + this.lead(), by: null, cause });
    if (late.length) this.state.late = late.slice(0, 3);
    // 没好的人认得出是自己（「你的网络较慢，大家先继续播放了」）
    if (lateIds.length) this.state.lateIds = lateIds;
    this.broadcast({ t: 'state', state: this.state });
    await this.persist();
  }

  /** 又有一个人好了：都好了就一起放。10 秒早就过了、一个都没好才接着等到现在的（见 alarm）：再给别人 3 秒，
   *  只慢一两秒的那位不至于还是错过开头 */
  async oneReady(now) {
    if (!this.wait.ids.length) return this.resume('resume');
    if (this.wait.over) {
      delete this.wait.over;
      this.wait.until = now + WAIT_LATE;
      await this.persist();
      return this.schedule();
    }
    return this.persist();
  }

  /** 人都走了（没有连着的、也没有掉线等着回来的）：时间线停在最后一个人断开的那一刻。
   *  以前接着「放」，后来进来的人（还在邀请有效期里）一进来就跳到几十分钟以后；后来停在 60 秒等完的那一刻，
   *  一个人看着、手机一锁就断开的，回来平白少看一分钟 */
  freezeIfEmpty() {
    if (this.members().length || Object.keys(this.away).length || !this.state || !this.state.playing) return;
    const now = Math.min(this.room.emptyAt || Infinity, Date.now());
    this.wait = null;
    this.setState({ playing: false, pos: clampPos(expected(this.state, now)), at: now, by: null, cause: 'pause' });
  }

  /** 有人连上时：房间说「在放」，可一分钟以上没有一台设备有心跳——都锁了屏、App 被系统挂起，连接却还挂着没断
   *  （两个人约好歇一会儿，各自锁屏）。其实没人在看：停在最后还有人的那一刻，不让回来的人少看这一段 */
  freezeIfUnwatched(me, now) {
    if (this.room.test || this.wait || !this.state || !this.state.playing) return false;
    let last = Math.max(this.room.emptyAt || 0, me.before || 0, this.state.at || 0);
    for (const a of this.members()) if (a.id !== me.id) last = Math.max(last, a.seenAt || a.joined || 0);
    for (const a of Object.values(this.away)) last = Math.max(last, a.until - AWAY_GRACE);
    if (now - last < AWAY_GRACE) return false;
    const at = this.room.emptyAt === last ? last : last + BEAT_SLACK;
    this.setState({ playing: false, pos: clampPos(expected(this.state, at)), at, by: null, cause: 'pause' });
    return true;
  }

  /** 一起开始要留多久（毫秒）：最慢那台的单程（来回的一半）再加 120 毫秒余量，150～800 */
  lead() {
    let worst = -1;
    for (const a of this.members()) if (Number.isFinite(a.rtt)) worst = Math.max(worst, a.rtt);
    if (worst < 0) return LEAD_DEFAULT;
    return Math.round(Math.min(LEAD_MAX, Math.max(LEAD_MIN, worst / 2 + 120)));
  }

  /** 换一个播放状态：编号（seq）加一，客户端据此丢掉过时的；id 是引起它的那一下操作 */
  setState(s, id) {
    this.state = { ...s, seq: ((this.state && this.state.seq) || 0) + 1 };
    if (id) this.state.id = id;
    return this.state;
  }

  /** 别人和房间的时间线差多少（毫秒）：{ 设备那一条的 id: 差 }，没在放的不带 */
  syncMap(except) {
    const out = {};
    for (const ws of this.ctx.getWebSockets()) {
      if (ws === except) continue;
      const a = ws.deserializeAttachment();
      if (!a || !a.hello || a.left || a.replaced) continue;
      if (Number.isFinite(a.drift)) out[a.id] = a.drift;
    }
    return out;
  }

  /** 开播、换集：连着的人都把片子准备好（停在 pos）再一起放，最多等 10 秒 */
  loadWait(pos, me, cause, now) {
    // 40 秒没有心跳的连接（挂在后台、网络早断了只是还没关）不等：不然大家每次都白等 10 秒
    const ids = this.members().filter(a => a.id === me.id || now - (a.seenAt || a.joined || 0) < LIVE_MAX).map(a => a.id);
    this.wait = { ids, until: now + WAIT_MAX, from: pos, load: true };
    this.setState({ playing: false, pos, at: now, by: { id: me.id, name: me.name }, cause });
  }

  nameOf(id) {
    for (const ws of this.ctx.getWebSockets()) {
      const a = ws.deserializeAttachment();
      if (a && a.id === id) return a.name;
    }
    if (this.away[id]) return this.away[id].name;
    // 后台测试的「Cuven 测试」不连 WebSocket：等够 10 秒还没好时，名字照样写得出来
    return this.room && this.room.test && id === String(this.room.host.id) ? this.room.host.name : null;
  }

  // MARK: 闹钟：缓冲等够了、掉线的人没回来、空房间、到期

  async alarm() {
    if (!this.room) return;
    const now = Date.now();
    if (this.room.ended || now > this.room.created + MAX_AGE) {
      if (!this.room.ended) {
        this.room.ended = true;
        this.broadcast({ t: 'ended', by: null });
        for (const s of this.ctx.getWebSockets()) { try { s.close(1000, 'ended'); } catch {} }
      }
      await this.clearInvites();
      await this.ctx.storage.deleteAlarm();
      await this.ctx.storage.deleteAll();
      this.room = null;
      return;
    }
    if (this.wait && now >= this.wait.until) {
      // 连着的人一个都没好（冷片源、同一个源站慢）：没有「大家」可以先放，接着等，有一个好了再给别人 3 秒就放（最多 3 分钟）。
      // 以前照样「先放」：谁也没在看，开头就这么过去了
      const live = this.members().filter(a => now - (a.seenAt || a.joined || 0) < LIVE_MAX);
      const since = this.wait.since || (this.wait.since = this.wait.until - WAIT_MAX);
      if (live.length && live.every(a => this.wait.ids.includes(a.id)) && now - since < WAIT_ALL_MAX) {
        this.wait.until = now + 1500;
        this.wait.over = true;
        await this.persist();
      } else {
        await this.resume('timeout');
      }
    }
    let changed = false;
    for (const [id, a] of Object.entries(this.away)) {
      if (now >= a.until) {
        delete this.away[id];
        changed = true;
        this.broadcast({ t: 'member', ev: 'leave', member: { id, name: a.name } });
      }
    }
    if (changed) {
      this.freezeIfEmpty();
      await this.persist();
    }
    if (!this.members().length && !Object.keys(this.away).length) {
      const emptySince = (await this.ctx.storage.get('emptySince')) || now;
      if (now - emptySince >= EMPTY_GRACE && now > this.room.created + JOIN_WINDOW) {
        await this.clearInvites();
        await this.ctx.storage.deleteAlarm();
        await this.ctx.storage.deleteAll();
        this.room = null;
        return;
      }
      await this.ctx.storage.put('emptySince', emptySince);
    } else {
      await this.ctx.storage.delete('emptySince');
    }
    await this.schedule();
  }

  async schedule() {
    if (!this.room) return;
    const now = Date.now();
    const times = [this.room.created + MAX_AGE];
    if (this.wait) times.push(this.wait.until);
    for (const a of Object.values(this.away)) times.push(a.until);
    if (!this.members().length) times.push(Math.max(now + EMPTY_GRACE, this.room.created + JOIN_WINDOW));
    else times.push(now + 30 * 60_000);
    const next = Math.max(now + 1000, Math.min(...times));
    await this.ctx.storage.setAlarm(next);
  }

  async persist() {
    await this.ctx.storage.put({ room: this.room, state: this.state, wait: this.wait, away: this.away, invited: this.invited, seen: this.seen });
  }

  /** 这个账户所有设备上、这个房间的那条邀请收起来 */
  async clearInbox(uid) {
    if (!this.room) return;
    try { await inbox(this.env, uid).fetch('https://inbox/remove', { method: 'POST', body: JSON.stringify({ code: this.room.code }) }); } catch {}
  }

  /** 一起看结束了（或到期、清掉了）：还没进来的人收件箱里的邀请都收起来（以前留着，点了才说已结束） */
  async clearInvites() {
    const uids = Object.keys(this.invited);
    if (!uids.length) return;
    this.invited = {};
    if (this.room) await this.ctx.storage.put('invited', {});
    await Promise.allSettled(uids.map(uid => this.clearInbox(uid)));
  }

  // MARK: 人

  /** 占着位置的人：连着的，加上掉线 60 秒内等着回来的 */
  occupied() {
    const present = this.members();
    return present.length + Object.keys(this.away).filter(id => !present.some(m => m.id === id)).length;
  }

  /** 连着的人（打过招呼的；同一个人只算一次） */
  members() {
    const seen = new Map();
    for (const ws of this.ctx.getWebSockets()) {
      const a = ws.deserializeAttachment();
      if (!a || a.left || a.replaced || !a.hello) continue;
      seen.set(a.id, a);
    }
    return [...seen.values()];
  }

  /** 一个人的卡片：设备那一条（id）、账户（uid）、名字、设备（同一个账户进来几台时界面上用来分）、头像（按账户存） */
  async memberCard(a, withAvatar) {
    const card = { id: a.id, uid: a.uid || a.id, name: a.name };
    if (a.label) card.device = a.label;
    if (withAvatar) {
      const av = await this.ctx.storage.get('avatar:' + card.uid);
      if (av) card.avatar = av;
    }
    return card;
  }

  async memberList(withAvatar) {
    const out = [];
    for (const a of this.members()) out.push({ ...(await this.memberCard(a, withAvatar)), buffering: !!a.buffering });
    for (const [id, a] of Object.entries(this.away)) out.push({ ...(await this.memberCard({ id, ...a }, withAvatar)), away: true });
    return out;
  }

  send(ws, data) {
    try { ws.send(JSON.stringify(data)); } catch {}
  }

  broadcast(data, except) {
    const s = JSON.stringify(data);
    for (const ws of this.ctx.getWebSockets()) {
      if (ws === except) continue;
      const a = ws.deserializeAttachment();
      if (!a || !a.hello || a.left || a.replaced) continue;
      try { ws.send(s); } catch {}
    }
  }
}

/** 这台设备最后在的时候：连接刚断开就是现在；40 秒没有心跳的（App 早就被系统挂起、断了网，连接过一会儿才关）是最后一次心跳 */
function lastHeard(a, now) {
  const seen = a.seenAt || a.joined || now;
  return now - seen < LIVE_MAX ? now : seen + BEAT_SLACK;
}

function clampPos(v) {
  const n = Number(v);
  return Number.isFinite(n) ? Math.min(Math.max(0, n), 86400) : 0;
}

function expected(state, now) {
  // at 可能在将来（定好了一起开始的时刻）：没到点就还在 pos
  return state.playing ? state.pos + Math.max(0, now - state.at) / 1000 : state.pos;
}

/** 客户端带来的「服务器时间几点」：5 秒前到 0.5 秒后之间才信，不然用服务器收到的时刻 */
function clampAt(v, now) {
  const n = Number(v);
  return v != null && Number.isFinite(n) && n >= now - AT_PAST && n <= now + AT_FUTURE ? n : now;
}

function cleanID(v) {
  return typeof v === 'string' && /^[A-Za-z0-9-]{1,40}$/.test(v) ? v : undefined;
}

// MARK: 收件箱（Durable Object，每个账户一个）
//
// App 在前台时连着（GET /v1/inbox/ws）：有人 @ 邀请就马上收到 invite；连上时先收到还有效的那些（invites）。
// 进了房间或点「×」：dismiss → 这个账户所有设备上的那一条都收起来（removed）；「×」带 declined，房间里会看到「这次来不了」。
// 一起看结束了 / 到期了：房间叫 /remove，也收起来。
// 心跳 {"t":"ping"} 由运行时直接回 {"t":"pong"}，不叫醒这个对象：一直连着也几乎不花钱。

const INBOX_KEEP = 20;

export class WatchInbox {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.invites = [];
    try { ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('{"t":"ping"}', '{"t":"pong"}')); } catch {}
    ctx.blockConcurrencyWhile(async () => {
      this.invites = (await ctx.storage.get('invites')) || [];
    });
  }

  live() {
    const now = Date.now();
    return this.invites.filter(i => i.expires > now);
  }

  async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path === '/push') {
      const card = await request.json();
      this.invites = [card, ...this.live().filter(i => i.code !== card.code)].slice(0, INBOX_KEEP);
      await this.ctx.storage.put('invites', this.invites);
      await this.schedule();
      this.broadcast({ t: 'invite', invite: card });
      return json({ ok: true, online: this.ctx.getWebSockets().length });
    }
    if (path === '/remove') {
      // 房间说的：一起看结束了 / 他已经进去了——这条收起来
      const b = await request.json().catch(() => ({}));
      const code = String(b.code || '');
      if (this.invites.some(i => i.code === code)) {
        this.invites = this.live().filter(i => i.code !== code);
        await this.ctx.storage.put('invites', this.invites);
        this.broadcast({ t: 'removed', code });
      }
      return json({ ok: true });
    }
    if (path === '/ws') {
      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      this.ctx.acceptWebSocket(server);
      server.send(JSON.stringify({ t: 'invites', list: this.live() }));
      return new Response(null, { status: 101, webSocket: client });
    }
    return json({ error: 'not_found' }, 404);
  }

  async webSocketMessage(ws, raw) {
    let msg;
    try { msg = JSON.parse(typeof raw === 'string' ? raw : new TextDecoder().decode(raw)); } catch { return; }
    if (msg.t === 'dismiss' && typeof msg.code === 'string') {
      const card = this.invites.find(i => i.code === msg.code);
      const before = this.invites.length;
      this.invites = this.live().filter(i => i.code !== msg.code);
      if (this.invites.length !== before) await this.ctx.storage.put('invites', this.invites);
      this.broadcast({ t: 'removed', code: msg.code });
      // 「×」（这次来不了）：告诉房间，邀请的人那边不再一直显示「等待加入」
      if (msg.declined === true && card && card.to && card.to.id && CODE_RE.test(msg.code)) {
        try { await stub(this.env, msg.code).fetch('https://room/declined', { method: 'POST', body: JSON.stringify({ uid: card.to.id }) }); } catch {}
      }
    }
  }

  async webSocketClose(ws, code) {
    try { ws.close(code === 1005 ? 1000 : code, 'closed'); } catch {}
  }

  async webSocketError(ws) {
    try { ws.close(1011, 'error'); } catch {}
  }

  async schedule() {
    const next = Math.min(...this.live().map(i => i.expires));
    if (Number.isFinite(next)) await this.ctx.storage.setAlarm(next + 1000);
  }

  async alarm() {
    this.invites = this.live();
    if (this.invites.length) {
      await this.ctx.storage.put('invites', this.invites);
      await this.schedule();
    } else {
      await this.ctx.storage.deleteAll();
    }
  }

  broadcast(data) {
    const s = JSON.stringify(data);
    for (const ws of this.ctx.getWebSockets()) {
      try { ws.send(s); } catch {}
    }
  }
}
