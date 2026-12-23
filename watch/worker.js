// watch.cuven.us —「与好友一起看」的房间服务（用户要求 2026-12-18：长按「播放」和好友在各自设备上看同一部片）。
//
// 片库里的影片只转发控制信号、心跳和聊天，不经手视频：每个人照旧从串流服务拉片。
// 发起人自己的 Emby / Jellyfin 上的：没有那台服务器的人，影片由这里拿着发起人交来的令牌去取、转出去（见最后的「一起看借用服务器」）。
// 每个房间一个 Durable Object（WatchRoom），用 WebSocket 休眠：没人说话时不计时，几乎不花钱。
// 登录：App 带 Cuven 的访问令牌（Authorization: Bearer …），经服务绑定 SECURITY 问账户服务 /v1/me 认人（不另存密钥）。
//
// 接口
//   POST /v1/rooms                建房。{ media: { path, title, poster?, kind, seriesPath?, episode? } } → { code, url, room }（url 带着钥匙，见「谁进得来」）
//   GET  /v1/rooms/:code          房间信息（加入前的确认页）。?key= 链接里的钥匙，?x=1 这个 App 会放借来的影片（下一条也收这两样）
//   GET  /v1/rooms/:code/ws       WebSocket（同上要登录）。?d= 设备编号
//   POST /v1/rooms/:code/invite   @ 邀请：{ to: 用户名或电子邮件 }。账户服务认人、发邀请邮件；记进房间的「已邀请」，推到对方的收件箱
//   GET  /v1/inbox/ws             收件箱 WebSocket（App 在前台时连着）：别人发来的邀请马上弹出；没连着的下次连上时补发（2 小时内有效）
//   /v1/servers…、/v1/rooms/:code/share、/v1/rooms/:code/film/…   Cuven 云端：外接服务器的保管、监控、一起看借用（见下面「Cuven 云端」）
//   GET  /w/:code[?key=]          分享出去的链接：落地页，点一下用 cuven://watch/:code[?key=] 打开 App
//   /v1/admin/test…               后台发起的一起看测试（控制台用，带 X-Watch-Admin；见下面「后台测试」）
//
// 用户定的规则：所有人都能控制播放；有人缓冲时大家一起停，最多等 10 秒；带文字聊天。
// 邀请 2 小时内有效（房间里还有人在看时一直能加入）；最多 8 人。
//
// 谁进得来：六位的房间码猜得到。放片库影片的房间照旧有码就能进；放过借来的影片的（room.guarded）只认发起人、被 @ 邀请的、
// 带着完整链接（?key=，128 位）来过的账户，别人看不到是谁、在看什么，也进不来。
// 没见过的人来问（可能在猜码）：同一个网络、同一个账户一分钟最多 30 次，有没有这个房间都一样数（绑定 KNOCK，见 knock）。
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
//     welcome { you, room, members, invited, state, chat, link?, share?, s }    invited：邀请了、还没进来的人；link：完整的邀请链接（知道这个房间的人才有）
//     invited { member: { uid, name, username, at }, by }      有人被邀请了（等候室里显示「等待加入」）
//     declined { member: { uid, name } }                    被邀请的人点了「×」（这次来不了）
//     state   { state: { playing, pos, at, by, cause } }   at 是服务器毫秒时间：playing 时现在的位置 = pos + (现在 - at) / 1000
//                                                           等够 10 秒还没好（cause timeout）：late 名字、lateIds 设备那一条的 id
//     media   { media, state, by }
//     member  { ev: join | leave | away | back | buffer | ready, member }
//     chat    { msg: { id, from: { id, name }, text, at } }
//     pong    { c, s }
//     share   { share: { ticket, items } | null }            借来的影片：这台设备的票和清单；null 是收回了
//     ended   { by }
//     error   { code, message }                              update_required、link_required、full 说完就断开

const MAX_MEMBERS = 8;
const MAX_DEVICES = 5;                // 一个账户最多几台设备一起进来
const JOIN_WINDOW = 2 * 3600_000;     // 邀请 2 小时内有效
const MAX_AGE = 12 * 3600_000;        // 一个房间最长 12 小时
const EMPTY_GRACE = 10 * 60_000;      // 人都走了 10 分钟后清掉
const AWAY_GRACE = 60_000;            // 掉线 60 秒内回来不算离开
const LIVE_MAX = 40_000;              // 40 秒没有心跳（App 每 10 秒一次）的连接：开播、换集时不等它（挂在后台、早就断了只是还没关）
const BEAT_KEEP = 15_000;             // 心跳隔 15 秒以上才记一次
const BEAT_SLACK = 10_000;            // 所以「最后在的时候」照记着的那次再加 10 秒
const SEEN_KEEP = 32;                 // 进来过的设备最多记 32 台
const GUESTS_KEEP = 200;              // 知道这个房间的账户最多记几个（见 guest）
const NOBODY_MAX = 2 * 60_000;        // 借着影片的房间，建好这么久一个人都没进来过：清掉（发起人的 App 半路断了）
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
const LINK_RE = /^[A-Za-z0-9_-]{22}$/;                    // 邀请链接里的钥匙（?key=）
/** 外面来的东西对不对得上：不是字的一律不算（数组、对象会被正则当成字，对上了却存进去一个数组） */
const is = (re, v) => typeof v === 'string' && re.test(v);
/** 等一件事，最多等 ms 毫秒；没等到回 undefined（那件事自己接着做） */
const within = (job, ms) => {
  let timer;
  return Promise.race([job, new Promise(r => { timer = setTimeout(r, ms); })]).finally(() => clearTimeout(timer));
};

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

/** 问房间一句（内部） */
const askRoom = (env, code, op, data) => stub(env, code).fetch('https://room/' + op, { method: 'POST', body: JSON.stringify(data) });

function inbox(env, uid) {
  return env.INBOX.get(env.INBOX.idFromName('inbox:' + uid));
}

const inviteURL = (code, link) => `https://watch.cuven.us/w/${code}${link ? '?key=' + link : ''}`;

/** 链接里的钥匙。写得不对的当没有 */
function linkKey(url) {
  const k = url.searchParams.get('key');
  return is(LINK_RE, k) ? k : undefined;
}

/** 同一个网络：IPv6 一户人家有一整段（/64），只看前一半 */
function network(ip) {
  if (!ip.includes(':')) return ip;
  const [a, b = ''] = ip.split('::').map(x => x.split(':').filter(Boolean));
  return [...a, ...Array(Math.max(0, 8 - a.length - b.length)).fill('0'), ...b].slice(0, 4).join(':');
}

/** 问得太多的挡一下（猜房间码的）。ask(knocked) 去问房间：房间说没见过这个人（425），就按网络和账户各数一次，没超再带着
 *  knocked 问一遍。有没有这个房间都一样数，不然看挡没挡就知道有没有。没有这个绑定、数的时候出错：不挡 */
async function knock(env, request, uid, ask) {
  const r = await ask(false);
  if (r.status !== 425) return r;
  const ip = request.headers.get('CF-Connecting-IP') || '';
  for (const key of [ip && 'ip:' + network(ip), uid && 'uid:' + uid]) {
    if (!key || !env.KNOCK) continue;
    let ok = true;
    try { ok = (await env.KNOCK.limit({ key })).success; } catch {}
    if (!ok) throw new HttpError(429, 'rate_limited', '操作太频繁，请稍后再试');
  }
  return await ask(true);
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

/** 海报只收 TMDB、Apple（片库影片的官方素材）和 Cuven 自己的：别的地址会让房间里每个人的设备去连一台不认识的服务器，也会露出发起人的服务器 */
function cleanPoster(raw) {
  const u = parseURL(raw, 500);
  if (!u || u.protocol !== 'https:' || u.port) return null;
  return u.hostname === 'image.tmdb.org' || under(u.hostname, ['mzstatic.com', 'cuven.us', 'cuven.online']) ? u.href : null;
}

/** 片子的信息：只收这几样，字段长度有上限 */
function cleanMedia(m) {
  if (!m || typeof m !== 'object') throw new HttpError(400, 'bad_media', '缺少影片信息');
  const path = String(m.path || '').slice(0, 1000);
  const title = String(m.title || '').trim().slice(0, 200);
  if (!path || !title) throw new HttpError(400, 'bad_media', '缺少影片信息');
  const out = { path, title, kind: m.kind === 'episode' ? 'episode' : 'movie' };
  const poster = cleanPoster(m.poster);
  if (poster) out.poster = poster;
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
    guarded: '有人邀请你一起看',
    busy: '请稍后再试',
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
    guarded: 'You’re invited to watch together',
    busy: 'Please try again later',
  },
};

async function landing(env, code, request, key) {
  let info = null, busy = false;
  try {
    const r = await knock(env, request, null, knocked => askRoom(env, code, 'public', { key, knocked }));
    if (r.ok) info = await r.json();
  } catch (e) { busy = e instanceof HttpError && e.status === 429; }
  const open = `cuven://watch/${code}${key ? '?key=' + key : ''}`;
  const alive = info && !info.ended;
  const t = LANDING_TEXT[pageLang(request)];
  // 放着借来的影片、手里的链接又不完整：不说是谁、看什么（被 @ 邀请的人点邮件里的链接也是这样，进了 App 认得出 TA）
  const quiet = alive && info.guarded;
  const host = alive && !quiet ? t.host(info.host) : '';
  // 微信、QQ、微博这些 App 里的浏览器打不开别的 App：不自动跳（跳了也没反应），告诉人怎么办（以前只说「先安装 Cuven」，装了的人也卡住）
  const inApp = /MicroMessenger|QQ\/|Weibo|DingTalk|AlipayClient/i.test(request.headers.get('User-Agent') || '');
  const title = busy ? t.busy : !alive ? t.gone : quiet ? t.guarded : t.title(host, info.title);
  const poster = alive && info.poster ? `<img class="poster" src="${esc(info.poster)}" alt="">` : '';
  const body = busy ? `<h1>${esc(t.busy)}</h1>` : alive
    ? `${quiet ? `<h1 class="only">${esc(t.guarded)}</h1>` : `${poster}<h1>${esc(t.heading(host))}</h1><p class="film">${esc(t.film(info.title))}</p>`}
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
.only{margin-bottom:28px}
.film{font-size:19px;margin:0 0 28px;color:#d1d1d6}
.open{display:inline-block;background:#fff;color:#000;text-decoration:none;font-weight:600;padding:14px 34px;border-radius:999px}
.hint{color:#8e8e93;font-size:14px;margin-top:22px}.hint a{color:#64a8ff}
.tip{background:#1c1c1e;border-radius:14px;padding:12px 16px;margin:0 0 22px;font-size:15px;color:#f5f5f7}
</style></head><body><main>${body}</main>
${alive && !inApp ? `<script>setTimeout(function(){location.href=${JSON.stringify(open)}},300)</script>` : ''}
</body></html>`;
  // 同一个地址按浏览器语言出两种字：别让中间的缓存把一种语言的页面给了另一种语言的人（本来就是 no-store，这里写明）
  // no-referrer：链接里的钥匙不带给别的网站
  return new Response(html, { status: busy ? 429 : 200, headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'Content-Language': t.html, 'Vary': 'Accept-Language', 'Referrer-Policy': 'no-referrer' } });
}

/** @ 邀请：房间里的人邀请别人。账户服务认被邀请的人（用户名或电子邮件）并发邮件；这里记进房间、推到对方收件箱 */
async function invite(env, request, code) {
  const user = await whoami(env, request);
  const b = await request.json().catch(() => ({}));
  const to = String(b.to || '').trim().slice(0, 254);
  if (!to.replace(/^@+/, '')) throw new HttpError(400, 'bad_to', '输入对方的用户名或电子邮件');
  const check = await knock(env, request, user.id, knocked => askRoom(env, code, 'invite-check', { uid: user.id, knocked }));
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

/** 建房：随机一个没在用的六位码（撞上正在用的就换一个，最多试 8 次），和链接里的钥匙。
 *  不让借影片的（就在这当中关掉了 Cuven 云端）回 { res } */
async function createRoom(env, host, media, extra = {}) {
  const link = b64url(crypto.getRandomValues(new Uint8Array(16)));
  for (let i = 0; i < 8; i++) {
    const code = String(crypto.getRandomValues(new Uint32Array(1))[0] % 1_000_000).padStart(6, '0');
    const res = await askRoom(env, code, 'create', { code, link, host, media, ...extra });
    if (res.status === 409) continue;
    if (res.status === 403) return { res };
    if (!res.ok) throw new HttpError(502, 'create_failed', '一起看服务忙，请稍后再试');
    return { code, link, room: await res.json() };
  }
  throw new HttpError(503, 'busy', '一起看服务忙，请稍后再试');
}

// MARK: 后台测试（用户要求 2026-12-20「允许后台发起一起看测试」）
//
// 控制台（账户服务后台的「一起看测试」）带着 X-Watch-Admin-Key 调，值是两边各存一份的机密 WATCH_ADMIN_KEY。
// （以前叫 X-Watch-Admin，照样认；新名字里有 key，Cloudflare 的日志会自己把它的值遮掉。）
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

/** 带的机密对不对（比哈希、按位比，不因为前面几位对了就快一点） */
async function adminOK(env, request) {
  const key = String(env.WATCH_ADMIN_KEY || '');
  const got = request.headers.get('X-Watch-Admin-Key') || request.headers.get('X-Watch-Admin') || '';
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
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const method = request.method;
    try {
      if (url.pathname === '/v1/health') return json({ ok: true, service: 'cuven-watch', time: Date.now() });
      let m = /^\/w\/(\d{6})\/?$/.exec(url.pathname);
      if (m && method === 'GET') return await landing(env, m[1], request, linkKey(url));

      if (url.pathname === '/v1/rooms' && method === 'POST') {
        const user = await whoami(env, request);
        const b = await readJSON(request);
        const media = cleanMedia(b.media);
        const open = async extra => {
          const { res, code, link, room } = await createRoom(env, user, media, extra);
          return res ? { res } : { body: { code, url: inviteURL(code, link), room } };
        };
        if (b.share != null) return await stay(ctx, openShare(env, user, b.share, media, null, share => open({ share })));
        return json((await open()).body);
      }

      m = /^\/v1\/servers(?:\/([a-z0-9]{1,16}))?$/.exec(url.pathname);
      if (m) return await servers(env, request, url, m[1]);
      m = /^\/v1\/admin\/servers(?:\/([A-Za-z0-9_-]{1,64}))?$/.exec(url.pathname);
      if (m) return await adminServers(env, request, m[1]);
      m = /^\/v1\/rooms\/(\d{6})\/share$/.exec(url.pathname);
      if (m) return await roomShare(env, ctx, request, m[1]);
      m = /^\/v1\/rooms\/(\d{6})\/film\/(\d{1,3})(?:\/subs\/(\d{1,3}))?$/.exec(url.pathname);
      if (m && method === 'GET') return await stay(ctx, film(env, ctx, request, m[1], Number(m[2]), m[3] == null ? null : Number(m[3])));

      m = /^\/v1\/admin\/test(?:\/(\d{6})(?:\/([a-z]+))?)?\/?$/.exec(url.pathname);
      if (m) return await adminTest(env, request, m[1], m[2]);

      m = /^\/v1\/rooms\/(\d{6})$/.exec(url.pathname);
      if (m && method === 'GET') {
        const { id: uid } = await whoami(env, request);
        const me = { uid, key: linkKey(url), lends: url.searchParams.get('x') === '1' };
        return await knock(env, request, uid, knocked => askRoom(env, m[1], 'info', { ...me, knocked }));
      }

      m = /^\/v1\/rooms\/(\d{6})\/ws$/.exec(url.pathname);
      if (m) {
        if ((request.headers.get('Upgrade') || '').toLowerCase() !== 'websocket') throw new HttpError(426, 'upgrade_required', '需要 WebSocket');
        const user = await whoami(env, request);
        // 同一个账户的几台设备（自己的 iPhone、iPad）各算一个人：设备编号在 ?d= 里
        const d = url.searchParams.get('d') || '';
        if (/^[A-Za-z0-9-]{8,64}$/.test(d)) user.device = d;
        // x=1：这个 App 会放借来的影片
        user.lends = url.searchParams.get('x') === '1';
        const h = new Headers(request.headers), key = linkKey(url);
        h.set('X-Watch-User', encodeURIComponent(JSON.stringify(user)));
        h.delete('X-Watch-Key');
        if (key) h.set('X-Watch-Key', key);
        return await knock(env, request, user.id, knocked => {
          h.set('X-Watch-Knocked', knocked ? '1' : '0');
          return stub(env, m[1]).fetch(new Request('https://room/ws', { headers: h }));
        });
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
      if (e instanceof HttpError) return json({ error: e.code, message: e.message, ...e.extra }, e.status);
      // 只写是哪一种错、在哪一行：原话里可能带着用户服务器的地址
      console.error('watch:', e && e.name, String((e && e.stack) || '').split('\n').filter(l => /^\s+at /.test(l)).slice(0, 6).join('\n'));
      return json({ error: 'internal', message: '一起看服务出错了，请稍后再试' }, 500);
    }
  },
};

/** 做到一半对方断开了也接着做完（运行时再留 30 秒）：借出去的名额、转发的那一条不会挂在那里没人收 */
function stay(ctx, job) {
  ctx.waitUntil(job.catch(() => {}));
  return job;
}

// MARK: 房间（Durable Object）

export class WatchRoom {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.room = null;     // { code, link, host: { id, name }, media, created, ended, guarded? }
    this.state = null;    // { playing, pos, at, by: { id, name } | null, cause }
    this.wait = null;     // { ids: [...], until, from }
    this.away = {};       // id → { name, until }
    this.waits = {};      // id → [让大家等的时刻…]（WAIT_BUDGET）
    this.chatTimes = {};  // id → [发言时刻…]（CHAT_RATE）
    this.invited = {};    // 账户 → { uid, name, username, at, by }：邀请了、还没进来的人
    this.guests = [];     // 知道这个房间的账户（被 @ 邀请的、带着完整链接来过的），见「谁进得来」
    this.share = undefined; // 借来的服务器（解开以后只放内存；undefined：还没从存储里读）。见「借来的影片」
    this.lent = null;     // 借的是哪一笔：{ lid, uid }（不加密：share 解不开了也收得回）
    this.recalled = [];   // 保管那边说收回的（lid）：正在交上来、还没算数的，到时候不认
    this.busy = false;    // 正在建（借影片的要先去保管那边记一笔）
    this.seen = {};       // 设备那一条的 id → 最后一次打招呼的时刻：进来过的（重连、服务重启后都能回来，回来算「回来」不算新加入）
    ctx.blockConcurrencyWhile(async () => {
      const v = await ctx.storage.get(['room', 'state', 'wait', 'away', 'invited', 'seen', 'guests', 'lent']);
      this.room = v.get('room') || null;
      this.state = v.get('state') || null;
      this.wait = v.get('wait') || null;
      this.away = v.get('away') || {};
      this.invited = v.get('invited') || {};
      this.seen = v.get('seen') || {};
      this.guests = v.get('guests') || [];
      this.lent = v.get('lent') || null;
    });
  }

  // MARK: HTTP（外面那个 Worker 转进来的）

  async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path === '/create') {
      const b = await request.json();
      if (this.busy || (this.room && !this.room.ended && Date.now() < this.room.created + MAX_AGE)) return json({ error: 'in_use' }, 409);
      this.busy = true;
      try {
        // 借影片的：先在保管那边写上是哪个房间，才算数
        const no = b.share ? await this.bind(b.share, b.code) : null;
        if (no) return no;
        await this.dropShare();       // 到期了、还没来得及清的
        await this.ctx.storage.deleteAll();
        const now = Date.now();
        this.room = { code: b.code, link: b.link, host: b.host, media: b.media, created: now, ended: false };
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
        this.guests = [];
        this.usage = null;
        if (b.share && !(await this.setShare(b.share))) {
          this.room = null;
          await this.ctx.storage.deleteAll();
          return json(NOT_AGREED, 403);
        }
        await this.persist();
        await this.schedule();
        return json(this.publicRoom());
      } finally { this.busy = false; }
    }
    if (path === '/invite-check') {
      // 能不能从这个房间邀请别人：房间还在、邀请人在房间里（发起人、在线的、掉线还没过 60 秒的）
      const b = await request.json();
      if (this.stranger(b.uid, this.guest(b.uid), b.knocked)) return knockFirst();
      if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
      if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
      if (!this.joinable(null)) return json({ error: 'expired', message: '邀请已过期' }, 410);
      const uid = String(b.uid || '');
      const inRoom = String(this.room.host.id) === uid || this.members().some(m => (m.uid || m.id) === uid) || Object.values(this.away).some(a => a.uid === uid);
      if (!inRoom) return json({ error: 'not_member', message: '先加入这次一起看，才能邀请别人' }, 403);
      if (this.seats().length >= MAX_MEMBERS) return json(FULL, 409);
      const avatar = await this.ctx.storage.get('avatar:' + uid);
      return json({ media: this.room.media, avatar: avatar || null });
    }
    if (path === '/invited') {
      const b = await request.json();
      const u = b.user || {};
      if (!this.room || this.room.ended || !u.id) return json({ ok: false });
      // 自己也只是猜着码进来的，不能替别人作保
      if (this.guest(b.by && b.by.id)) await this.allow(u.id);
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
      const b = await request.json(), known = await this.known(b.uid, b.key);
      if (this.stranger(b.uid, known, b.knocked)) return knockFirst();
      if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
      if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
      if (!this.joinable(null)) return json({ error: 'expired', message: '邀请已过期' }, 410);
      if (this.room.guarded && !known) {
        if (b.lends) return json(LINK_FIRST, 403);
        // 老版本的 App 不会带链接里的钥匙，也不显示接口说的话：把话写在片名的位置上
        return json({ room: { code: this.room.code, host: { id: '', name: '朋友' }, media: { path: '-', title: '请先更新 Cuven', kind: 'movie' }, created: this.room.created, joinUntil: this.room.created + JOIN_WINDOW, started: false },
          members: [], state: { playing: false, pos: 0, at: Date.now(), by: null, cause: 'created', seq: 1 }, s: Date.now() });
      }
      return json({ room: this.publicRoom(), members: this.members().map(m => ({ id: m.id, name: m.name })), state: this.state, s: Date.now() });
    }
    if (path === '/public') {
      const b = await request.json(), known = await this.known(null, b.key);
      if (this.stranger(null, known, b.knocked)) return knockFirst();
      if (!this.room) return json({ ended: true });
      const ended = this.room.ended || !this.joinable(null);
      if (this.room.guarded && !known) return json({ ended, guarded: true });
      return json({ ended, host: this.room.host.name, title: this.room.media.title, poster: this.room.media.poster || null, count: this.members().length });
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
    if (path.startsWith('/share-') || path.startsWith('/film')) return this.lend(path.slice(1), await request.json());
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
        await this.dropShare();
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

  // MARK: 谁进得来

  /** 知道这个房间的账户：发起人、被 @ 邀请的、带着完整链接来过的 */
  guest(uid) {
    return !!this.room && uid != null && (String(this.room.host.id) === String(uid) || this.guests.includes(String(uid)));
  }

  /** 同上，或者这一次带着对的钥匙 */
  async known(uid, key) {
    const room = this.room, link = room && room.link;
    return this.guest(uid) || (!!link && is(LINK_RE, key) && (await same(link, key)) && this.room === room);
  }

  /** 记下这个账户：以后光凭房间码就能回来（重开 App、换一台设备） */
  async allow(uid) {
    if (!this.room || this.guest(uid)) return;
    this.guests = [...this.guests, String(uid)].slice(-GUESTS_KEEP);
    await this.ctx.storage.put('guests', this.guests);
  }

  /** 没见过的人（可能在猜房间码）：外面先数一下，没超再带着 knocked 来问一遍（见 knock） */
  stranger(uid, known, knocked) {
    return !known && !knocked && (uid == null || !Object.keys(this.seen).some(id => id === String(uid) || id.startsWith(uid + ':')));
  }

  async accept(request) {
    let user;
    try { user = JSON.parse(decodeURIComponent(request.headers.get('X-Watch-User') || '')); } catch { user = null; }
    if (!user || !user.id) return json({ error: 'unauthorized', message: '请先登录' }, 401);
    const known = await this.known(user.id, request.headers.get('X-Watch-Key'));
    // 从这里到接上为止一口气做完，中间不等：等的时候房间会变
    if (this.stranger(user.id, known, request.headers.get('X-Watch-Knocked') === '1')) return knockFirst();
    if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
    if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
    // 房间里的「一个人」是一台设备：账户 + 设备编号（同一个账户的几台设备可以一起进来）
    const key = user.device ? `${user.id}:${user.device}` : String(user.id);
    if (!this.joinable(key)) return json({ error: 'expired', message: '邀请已过期' }, 410);
    // 老版本的 App 放不了借来的影片；只知道房间码的不让进（见「谁进得来」）
    const no = this.lent && !user.lends ? UPDATE_FIRST : !this.room.guarded || known ? null : user.lends ? LINK_FIRST : UPDATE_FIRST;
    const [client, server] = Object.values(new WebSocketPair());
    if (no) {
      server.accept();
      this.send(server, no);
      server.close(4003, no.code);
      return new Response(null, { status: 101, webSocket: client });
    }
    // 掉线 60 秒内等着回来的人也占着位置（以前他的位置被新来的人占了，回来时说房间已满）
    const taken = this.seats(), back = taken.includes(key), mine = this.seats(user.id);
    if ((!back && taken.length >= MAX_MEMBERS) || (!mine.includes(key) && mine.length >= MAX_DEVICES)) return json(FULL, 409);
    // 同一台设备重连：旧的那条关掉（不算离开）
    let before = 0, swapped = false;
    for (const old of this.ctx.getWebSockets(key)) {
      try {
        const a = old.deserializeAttachment() || {};
        if (!a.left && !a.replaced) { before = Math.max(before, a.seenAt || a.joined || 0); swapped = true; }
        old.serializeAttachment({ ...a, replaced: true });
        old.close(4001, 'replaced');
      } catch {}
    }
    this.ctx.acceptWebSocket(server, [key]);
    // back：回来的，还没打招呼也占着原来的位置；before：顶掉的那条最后一次心跳（见 freezeIfUnwatched）
    server.serializeAttachment({ id: key, uid: String(user.id), name: user.name, buffering: false, hello: false, joined: Date.now(), ...(user.lends ? { lends: true } : {}), ...(back ? { back: true } : {}), ...(before ? { before } : {}) });
    if (known) await this.allow(user.id);
    // 顶掉的那条手里的票作废，新的连接拿新的
    if (swapped) await this.dropTicket(key);
    return new Response(null, { status: 101, webSocket: client });
  }

  // MARK: WebSocket（休眠 API）

  async webSocketMessage(ws, raw) {
    if (typeof raw !== 'string' || raw.length > 64_000) return;
    let msg;
    try { msg = JSON.parse(raw); } catch { return; }
    const me = ws.deserializeAttachment();
    if (!me || me.left || !this.room) return;
    const now = Date.now();
    if (this.room.ended) {
      this.send(ws, { t: 'ended', by: null });
      return;
    }
    // 没打招呼的不在名单里：别人看不见 TA，TA 也动不了
    if (!me.hello && msg.t !== 'hello' && msg.t !== 'ping') return;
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
        // 接上的时候还没算进人数：同时来的几个都接上了，到这里再看一次坐不坐得下
        const taken = this.seats();
        if (!taken.includes(me.id) && taken.length >= MAX_MEMBERS) {
          this.send(ws, FULL);
          ws.serializeAttachment({ ...me, left: true });
          try { ws.close(4009, 'full'); } catch {}
          return;
        }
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
        delete me.back;
        const ids = Object.keys(this.seen);
        if (ids.length > SEEN_KEEP) for (const k of ids.sort((x, y) => this.seen[x] - this.seen[y]).slice(0, ids.length - SEEN_KEEP)) delete this.seen[k];
        ws.serializeAttachment({ ...me, hello: true, seenAt: now });
        me.hello = true;
        await this.persist();
        const chat = (await this.ctx.storage.get('chat')) || [];
        this.send(ws, { t: 'welcome', you: { id: me.id, uid: me.uid || me.id, name: me.name }, room: this.publicRoom(), members: await this.memberList(true), invited: Object.values(this.invited), state: this.state, chat, ...(this.guest(uid) && this.room.link ? { link: inviteURL(this.room.code, this.room.link) } : {}), ...(await this.shareFor(me.id, uid)), s: now });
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
        const share = await this.loadShare();
        if (media.path.startsWith('ext:') && !(share && share.items.some(i => i.path === media.path))) {
          this.send(ws, { t: 'error', code: 'not_shared', message: '无法一起看这部影片。' });
          return;
        }
        this.room.media = media;
        this.room.started = true;
        this.loadWait(0, me, 'media', now);
        this.broadcast({ t: 'media', media, state: this.state, by: { id: me.id, name: me.name } });
        // 清单太长、只发了一截的：换到哪儿，把那前后的补上
        if (share && share.windowed) await this.sendShare();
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
        await this.dropTicket(me.id);
        await this.left(me, ws);
        // 发起人走了（没有别的设备还在）：借出来的收回。只是掉线、锁屏的不收
        if (this.isHost(me) && ![...this.members(), ...Object.values(this.away)].some(a => this.isHost(a))) await this.dropShare(true);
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
        await this.dropShare();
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
    // 接上了却没打过招呼的：没算进来过，也就不占「等 TA 回来」的位置
    if (!me.hello && !me.back) return;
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
    // 借着影片却一直没人进来过（建好那一刻发起人的 App 就断了）：别占着名额、别留着令牌
    const nobody = this.lent && !Object.keys(this.seen).length && now >= this.room.created + NOBODY_MAX;
    if (this.room.ended || nobody || now > this.room.created + MAX_AGE) {
      if (!this.room.ended) {
        this.room.ended = true;
        this.broadcast({ t: 'ended', by: null });
        for (const s of this.ctx.getWebSockets()) { try { s.close(1000, 'ended'); } catch {} }
      }
      return await this.forget();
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
        await this.dropTicket(id);
        this.broadcast({ t: 'member', ev: 'leave', member: { id, name: a.name } });
      }
    }
    if (changed) {
      this.freezeIfEmpty();
      await this.persist();
    }
    if (!this.members().length && !Object.keys(this.away).length) {
      const emptySince = (await this.ctx.storage.get('emptySince')) || now;
      if (now - emptySince >= EMPTY_GRACE && now > this.room.created + JOIN_WINDOW) return await this.forget();
      await this.ctx.storage.put('emptySince', emptySince);
    } else {
      await this.ctx.storage.delete('emptySince');
    }
    await this.schedule();
  }

  /** 清掉：存的、内存里的都不留。先当没有这个房间再删：还没断干净的（转发着的报用量）不会又写进来 */
  async forget() {
    await this.dropShare();
    await this.clearInvites();
    this.room = null;
    this.usage = null;
    this.guests = [];
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
  }

  async schedule() {
    if (!this.room) return;
    const now = Date.now();
    const times = [this.room.created + MAX_AGE];
    if (this.lent && !Object.keys(this.seen).length) times.push(this.room.created + NOBODY_MAX);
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

  // MARK: 借来的影片
  //
  // share（加密存）：{ server: { kind, base, serverId, userId, token }, items, lid, uid, tickets: { 设备那一条的 id: 票 }, dead? }。
  // 服务器那几样只在这里和取片的那个 Worker 之间走，不进 publicRoom()、广播、后台测试的视图。
  // 算数以前先去保管那边写上是哪个房间（bind）：关掉 Cuven 云端时照着它来收（share-end）。写的时候、写完以后关掉的都收得到。

  owner() { return `room:${this.room.code}:${this.room.created}`; }

  isHost(a) { return String(a.uid || a.id) === String(this.room.host.id); }

  async loadShare() {
    if (this.share === undefined) {
      const blob = this.room ? await this.ctx.storage.get('share') : null;
      const v = blob ? await unseal(this.env, this.owner(), 'share|' + this.owner(), blob) : null;
      if (this.share === undefined) this.share = v;
    }
    return this.share;
  }

  /** 一次一次地存：两次叠在一起时，后写进去的不会是先前那一份 */
  saveShare() {
    const save = async () => {
      const v = this.share;
      if (!v) return;
      const blob = await seal(this.env, this.owner(), 'share|' + this.owner(), v);
      if (this.share === v) await this.ctx.storage.put({ share: blob, lent: this.lent });       // 加密的这一会儿里收回了：别写回去
    };
    const p = (this.saving || Promise.resolve()).then(save);
    this.saving = p.catch(() => {});
    return p;
  }

  /** 去保管那边写上借给了哪个房间。回 null 是写上了；不让借的，回那边的话 */
  async bind(v, code) {
    try {
      const r = await toVault(this.env, v.uid, 'loan-bind', { lid: v.lid, code });
      return r.ok ? null : r;
    } catch { return json({ error: 'cloud_unavailable', message: 'Cuven 云端暂时不可用' }, 503); }
  }

  /** 换上这一份。就在这当中被收回的：回 false */
  async setShare(v) {
    if (this.recalled.includes(v.lid)) return false;
    const share = { ...v, tickets: {}, windowed: JSON.stringify(v.items.map(listed)).length > SHARE_TEXT };
    this.share = share;
    this.lent = { lid: v.lid, uid: v.uid };
    this.room.guarded = true;
    await this.saveShare();
    return this.share === share;
  }

  /** 收回：先把存的、内存里的、票都清掉，再去把令牌登出。tell：告诉房间里的人（结束时不用） */
  async dropShare(tell = false) {
    const v = await this.loadShare(), lent = this.lent;
    this.share = this.lent = null;
    if (!lent) return;
    await this.ctx.storage.delete(['share', 'lent']);
    if (tell) this.broadcast({ t: 'share', share: null });
    this.ctx.waitUntil(Promise.allSettled([v && signOut(this.env, v.server), toVault(this.env, lent.uid, 'loan-end', { lid: lent.lid })]));
  }

  async dropTicket(id) {
    const v = await this.loadShare();
    if (!v || !v.tickets[id]) return;
    delete v.tickets[id];
    await this.saveShare();
  }

  /** 给这台设备的那一份：它的票和清单（没有借来的、只知道房间码的是空的） */
  async shareFor(id, uid) {
    const v = this.guest(uid) ? await this.loadShare() : null;
    if (!v) return {};
    if (!v.tickets[id]) {
      v.tickets[id] = b64url(crypto.getRandomValues(new Uint8Array(32)));
      await this.saveShare();
      if (this.share !== v) return {};
    }
    let items = v.items.map(listed);
    if (v.windowed) {
      const at = Math.max(0, v.items.findIndex(i => i.path === this.room.media.path));
      items = items.slice(Math.max(0, at - SHARE_NEAR), at + SHARE_NEAR + 1);
    }
    return { share: { ticket: v.tickets[id], items } };
  }

  async sendShare() {
    for (const ws of this.ctx.getWebSockets()) {
      const a = ws.deserializeAttachment();
      if (!a || !a.hello || a.left || a.replaced) continue;
      const s = await this.shareFor(a.id, a.uid || a.id);
      if (s.share) this.send(ws, { t: 'share', ...s });
    }
  }

  /** 这张票是哪台设备、哪个账户的：连着的，或者掉线 60 秒以内的。每一张都比完，不因为对上了就快一点 */
  async holder(ticket) {
    const v = await this.loadShare();
    if (!v || !this.room || this.room.ended || Date.now() > this.room.created + MAX_AGE) return null;
    const now = Date.now(), here = new Map(Object.entries(this.away).filter(([, a]) => a.until > now).map(([id, a]) => [id, a.uid || id]));
    for (const m of this.members()) here.set(m.id, m.uid || m.id);
    let who = null;
    for (const [id, t] of Object.entries(v.tickets)) {
      const hit = await same(t, String(ticket));
      if (hit && here.has(id)) who = { id, uid: here.get(id) };
    }
    return this.share === v ? who : null;
  }

  async lend(op, b) {
    if (op === 'share-end' && b.lid) {
      // 保管那边说的（关掉了 Cuven 云端）。正在交上来、还没算数的也记着：到时候不认
      this.recalled = [...this.recalled, b.lid].slice(-20);
      if (this.lent && this.lent.lid === b.lid) await this.dropShare(true);
      return json({ ok: true });
    }
    if (op.startsWith('share-')) {
      const uid = b.uid ?? (b.share && b.share.uid);
      if (this.stranger(uid, this.guest(uid), b.knocked)) return knockFirst();
      const no = () => {
        if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
        if (this.room.ended || Date.now() > this.room.created + MAX_AGE) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
        return String(this.room.host.id) === String(uid) ? null : json({ error: 'not_host', message: '只有发起人能这样做' }, 403);
      };
      if (no()) return no();
      if (op === 'share-end') await this.dropShare(true);
      if (op === 'share-put') {
        await this.loadShare();
        const refused = (await this.bind(b.share, this.room.code)) || no();
        if (refused) return refused;
        const old = this.share, lent = this.lent, kept = await this.setShare(b.share);
        if (lent && lent.lid !== b.share.lid && (kept || this.lent !== lent)) {
          const again = old && old.server.base === b.share.server.base && old.server.token === b.share.server.token;
          this.ctx.waitUntil(Promise.allSettled([old && !again && signOut(this.env, old.server), toVault(this.env, lent.uid, 'loan-end', { lid: lent.lid })]));
        }
        if (!kept) return json(NOT_AGREED, 403);
        await this.persist();
        // 放不了的、只知道房间码的，请出去
        for (const ws of this.ctx.getWebSockets()) {
          const a = ws.deserializeAttachment();
          if (!a || a.left || a.replaced) continue;
          const why = !a.lends ? UPDATE_FIRST : this.guest(a.uid || a.id) ? null : LINK_FIRST;
          if (!why) continue;
          this.send(ws, why);
          ws.serializeAttachment({ ...a, left: true });
          try { ws.close(4003, why.code); } catch {}
          if (a.hello || a.back) await this.left(a);
        }
        await this.sendShare();
      }
      return json({ ok: true });
    }
    const u = await this.used(), who = await this.holder(b.ticket), v = this.share, now = Date.now();
    if (op === 'film-meter') {
      // 房间已经清掉了：什么也不再写
      if (!this.room) return json({ ok: false }, 403);
      const n = whole(b.bytes, 1e13) || 0, f = u.flows[b.flow], uid = who ? who.uid : f && f.uid;
      if (uid) (u.each[uid] || (u.each[uid] = { reqs: 0, bytes: 0 })).bytes += n;
      u.bytes += n;
      // 要跳去别的网站（网盘的直链）：一天只去这么多家
      const far = !b.out || u.outs.includes(b.out) || (u.outs.length < FILM_SITES && !!u.outs.push(b.out));
      if (b.done) delete u.flows[b.flow];
      else if (who) u.flows[b.flow] = { key: who.id, uid: who.uid, at: now };
      await this.ctx.storage.put('usage', u);
      if (b.dead && v && who) { v.dead = true; await this.saveShare(); }
      return json({ ok: true }, b.done || (who && far && u.bytes < FILM_ROOM_BYTES && u.each[who.uid].bytes < FILM_BYTES) ? 200 : 403);
    }
    if (!who || !v) return json({ error: 'share_ticket', message: '一起看已结束。' }, 401);
    const item = v.items[b.n], sub = b.k == null ? null : item && item.subs[b.k];
    if (!item || (b.k != null && !sub)) return json({ error: 'not_found', message: '没有这部影片' }, 404);
    if (v.dead) return json({ error: 'share_failed', message: '无法读取影片，请稍后再试' }, 502);
    const mine = u.each[who.uid] || (u.each[who.uid] = { reqs: 0, bytes: 0 });
    if (mine.reqs >= FILM_REQS || mine.bytes >= FILM_BYTES || u.bytes >= FILM_ROOM_BYTES) return json({ error: 'share_limit', message: '这次一起看用的流量太多了' }, 429);
    // 这么久没报过用量的那条：取片的那头早就断了
    for (const [k, f] of Object.entries(u.flows)) if (now - f.at > FLOW_DEAD) delete u.flows[k];
    const flows = Object.values(u.flows);
    if (flows.length >= FILM_ROOM_FLOWS || flows.filter(f => f.uid === who.uid).length >= FILM_ACCOUNT_FLOWS || flows.filter(f => f.key === who.id).length >= FILM_FLOWS) return json({ error: 'share_busy', message: '同时读取的太多了，请稍后再试' }, 429);
    const flow = crypto.randomUUID();
    u.flows[flow] = { key: who.id, uid: who.uid, at: now };
    mine.reqs++;
    await this.ctx.storage.put('usage', u);
    const url = v.server.base + (sub ? `/Videos/${item.item}/${item.source}/Subtitles/${sub.index}/0/Stream.${sub.ext}` : item.file);
    return json({ url, kind: v.server.kind, token: v.server.token, flow, outs: u.outs });
  }

  /** 用了多少：每个账户按这一场算（重新连上、换设备不清零），整个房间和跳去过哪几家（outs，只记哈希）按天算；flows 是正在转的几条 */
  async used() {
    const u = this.usage || (await this.ctx.storage.get('usage')) || { each: {}, flows: {}, outs: [], bytes: 0 };
    if (!this.usage) this.usage = u;
    const today = day(Date.now());
    if (this.usage.day !== today) Object.assign(this.usage, { day: today, bytes: 0, outs: [] });
    return this.usage;
  }

  // MARK: 人

  /** 占着位置的设备：连着的、掉线 60 秒内等着回来的、回来了还没打招呼的。uid：只数这个账户的（接上了还没打招呼的也算） */
  seats(uid) {
    const ids = new Set(Object.keys(this.away));
    for (const ws of this.ctx.getWebSockets()) {
      const a = ws.deserializeAttachment();
      if (a && !a.left && !a.replaced && (a.hello || a.back || uid != null)) ids.add(a.id);
    }
    return uid == null ? [...ids] : [...ids].filter(id => id === String(uid) || id.startsWith(uid + ':'));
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

/** 不让进的几句话：接口回的、连上以后说的是同一份 */
const refusal = (code, message) => ({ t: 'error', code, error: code, message });
const UPDATE_FIRST = refusal('update_required', '请先更新 Cuven，再加入这次一起看。');
const LINK_FIRST = refusal('link_required', '邀请链接不完整。请让对方重新发给你。');
const FULL = refusal('full', `房间已满（最多 ${MAX_MEMBERS} 人）`);
const NOT_AGREED = { error: 'consent_required', message: '还没有同意 Cuven 云端' };
const knockFirst = () => new Response(null, { status: 425 });

/** 借来的一条，给房间里的人看的样子 */
const listed = (i, n) => ({ n, path: i.path, name: i.name, container: i.container, size: i.size, duration: i.duration, subs: i.subs.map((t, k) => ({ n: k, ext: t.ext, lang: t.lang, name: t.name })) });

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

// MARK: Cuven 云端：外接服务器（用户自己的 Emby / Jellyfin / WebDAV）的保管、监控、遥测，和一起看借用
//
// 用户要求：「允许后台监控 用户的emby和其他第三方服务器」「允许用户授权第三方服务器遥测和同步数据到Cuven云端储存」
// 「允许用户分享emby库凭证和一起看的影片地址给Cuven后台」——只给 Cuven 后台，不给一起看的其他人；「一键同意」，关掉就全删。
//
//   PUT    /v1/servers                 记下同意 { consent: { version, at, withdrawn? } }（关掉过的：withdrawn 要带对最后一次关掉的时刻）
//   GET    /v1/servers[?secrets=1]     名单、状态、新加入的（secrets：换设备恢复，带地址和口令，不带令牌，一天 10 次）
//   DELETE /v1/servers                 关掉：全部删掉，只留关掉的时刻
//   PUT    /v1/servers/:id             一台（整条盖掉）
//   DELETE /v1/servers/:id?at=         移除一台，留墓碑（编号 → 时刻）
//   POST   /v1/servers/events          遥测（最多 50 条）
//   GET    /v1/admin/servers[/:账户]    后台界面用（X-Watch-Admin-Key）：只有种类、版本、状态、错误码
//   DELETE /v1/admin/servers/:账户      这个账户注销了：和 TA 自己关掉一样，全部删掉
//   PUT / DELETE /v1/rooms/:code/share            换一份 / 收回（只有发起人）
//   GET    /v1/rooms/:code/film/:n[/subs/:k]      借来的影片、字幕（X-Watch-Token：welcome、share 里给的票）
//
// 存的都用 AES-256-GCM 加密；钥匙从机密 VAULT_KEY 按账户（房间）派生。没有这个机密：这几条接口回 503，别的照常。
// 服务器的地址、名字、用户、令牌、编号不写日志、不进错误、不发给房间里的人。

const BODY_MAX = 64 * 1024;             // 请求体
const JSON_DEPTH = 8;
const JSON_NODES = 8000;
const SERVERS_MAX = 20;                 // 一个账户几台
const LINES_MAX = 10;
const ROOTS_MAX = 200;
const REMOVED_MAX = 200;                // 墓碑最多留几条
const WRITES_DAY = 200;                 // 一个账户一天写几次
const POSTS_DAY = 200;                  // 一天交几次遥测
const SECRETS_DAY = 10;                 // 一天恢复几次
const EVENTS_KEEP = 200;
const EVENTS_POST = 50;
const ERRORS_DAYS = 30;                 // 合计留几天
const ERRORS_KINDS = 3000;              // 一天最多几种错（防有人灌）
const ERRORS_ACCOUNT = 60;              // 其中一个账户最多几种（一个人灌不满）
const CHECK_EVERY = 6 * 3600_000;       // 每台 6 小时查一次
const CHECK_SPREAD = 20 * 60_000;       // 错开
const CHECK_SOON = 5_000;               // 刚加的、换了地址或令牌的
const CHECK_GAP = 10 * 60_000;          // 刚查过的，改了也不马上再查
const CHECK_RETRY = [3600_000, 3 * 3600_000, 6 * 3600_000];   // 连不上以后
const CHECK_BLOCKED = 24 * 3600_000;    // 被拦的
const CHECKS_DAY = 160;                 // 一个账户一天最多查几回
const IDLE_MAX = 30 * 86400_000;        // 这么久没有 App 来过：停下
const NO_KEY_WAIT = 3600_000;           // 机密不见了：一小时看一次，不一直醒着
const OWED_RETRY = [60_000, 5 * 60_000, 30 * 60_000, 3600_000];     // 关掉时没说成的（收回、删合计里的），隔多久再说
const RECALL_TIMEOUT = 10_000;
const SMALL_TIMEOUT = 10_000;
const HOPS_MAX = 5;                     // 跳转最多跟几次
const LOANS_MAX = 3;                    // 一个账户同时几个房间在借
const LOANS_DAY = 60;                   // 一天借几回（验不过的也算：不能拿来到处试地址）
const FILM_ITEMS = 200;
const FILM_SUBS = 60;
const FILM_FLOWS = 6;                   // 一台设备同时几条
const FILM_ACCOUNT_FLOWS = 12;          // 一个账户
const FILM_ROOM_FLOWS = 24;
const FILM_REQS = 100_000;              // 一个账户在一个房间里最多要几次
const FILM_BYTES = 250e9;               // 一个账户在一个房间里最多多少（一部 4K 原盘约 100 GB）
const FILM_ROOM_BYTES = 800e9;          // 一个房间一天最多转发多少
const FILM_CHECK = 15_000;              // 转发着的，多久报一次用量（收回了就掐断）
const FILM_CHECK_BYTES = 64e6;
const FILM_STALE = 45_000;              // 这么久没报成：不知道是不是收回了，也掐断
const FLOW_DEAD = 50_000;               // 房间这么久没听见它报：当它早断了
const FILM_IDLE = 60_000;               // 对方服务器这么久不出声：断开
const FILM_SITES = 40;                  // 一个房间一天最多跟着跳到几家别的网站（网盘的直链）：不能拿来到处取东西
const SUBS_MAX = 12 * 1024 * 1024;
const SHARE_TEXT = 30_000;              // 清单比这长：只发正在放的前后各 30 集
const SHARE_NEAR = 30;
const CLOUD_AGENT = 'CuvenMax-Cloud/1';

const KINDS = new Set(['emby', 'jellyfin', 'webdav']);
const ID_RE = /^[0-9a-f]{8}$/;
const KEY_RE = /^[A-Za-z0-9-]{1,64}$/;                    // 媒体服务器上的编号
const TOKEN_RE = /^[A-Za-z0-9._~+/=-]{8,512}$/;
const VERSION_RE = /^\d{1,4}(\.\d{1,6}){0,3}$/;

const vault = (env, uid) => env.VAULT.get(env.VAULT.idFromName('vault:' + uid));
const day = now => Math.floor(now / 86400_000);
const word = (v, max) => (typeof v === 'string' ? v.slice(0, max * 4).replace(/[\p{Cc}\p{Cf}\u2028\u2029]/gu, ' ').replace(/ {2,}/g, ' ').trim().slice(0, max) : '');
const whole = (v, max) => (Number.isSafeInteger(v) && v >= 0 && v <= max ? v : null);

// MARK: 请求体

/** 读一段，超过 max 就不读了（回 null） */
async function readLimited(res, max) {
  if (Number(res.headers.get('Content-Length')) > max) { try { await res.body?.cancel(); } catch {} return null; }
  if (!res.body) return new Uint8Array();
  const reader = res.body.getReader(), parts = [];
  let n = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    n += value.byteLength;
    if (n > max) { try { await reader.cancel(); } catch {} return null; }
    parts.push(value);
  }
  const out = new Uint8Array(n);
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.byteLength; }
  return out;
}

/** 收 JSON：64 KB 以内、不太深、东西不太多 */
async function readJSON(request) {
  const raw = await readLimited(request, BODY_MAX);
  if (!raw) throw new HttpError(413, 'too_large', '内容太多');
  let v;
  try { v = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(raw)); } catch { throw new HttpError(400, 'bad_json', '内容看不懂'); }
  if (!v || typeof v !== 'object' || Array.isArray(v)) throw new HttpError(400, 'bad_json', '内容看不懂');
  let left = JSON_NODES;
  const walk = (x, depth) => {
    if (--left < 0 || depth > JSON_DEPTH) throw new HttpError(400, 'bad_json', '内容看不懂');
    if (x && typeof x === 'object') for (const y of Array.isArray(x) ? x : Object.values(x)) walk(y, depth + 1);
  };
  walk(v, 0);
  return v;
}

// MARK: 地址

const OWN_HOSTS = ['cuven.us', 'cuven.online', 'workers.dev'];
const HOME_HOSTS = ['local', 'internal', 'lan', 'home.arpa', 'localhost', 'localdomain', 'home', 'corp', 'intranet', 'private'];
const under = (host, list) => list.some(d => host === d || host.endsWith('.' + d));

/** 写法对不对：http / https，不带用户名口令、不带 #，没有空白、反斜杠、控制字符。对的回 URL */
function parseURL(raw, max) {
  if (typeof raw !== 'string' || !raw || raw.length > max || /[\s\\#\p{Cc}\p{Cf}]/u.test(raw) || !/^https?:\/\/[^/]/i.test(raw)) return null;
  let u;
  try { u = new URL(raw); } catch { return null; }
  if ((u.protocol !== 'http:' && u.protocol !== 'https:') || u.username || u.password || u.hash || !u.hostname) return null;
  if (/^[^/]*\/\/[^/?]*@/.test(raw)) return null;            // 「https://@host」：解析以后看不出来
  return u;
}

/** 云端去得了的地址：不收 IP（十进制、八进制、十六进制的，URL 已经换成了点分的）、只在家里的名字、Cuven 自己的服务。
 *  CLOUD_TEST_ORIGINS 只有本机测试时才有（写明哪几个「协议://主机:端口」），线上没有这个变量 */
function publicURL(raw, env, max = 500) {
  const u = parseURL(raw, max);
  if (!u) return null;
  if (typeof env.CLOUD_TEST_ORIGINS === 'string' && env.CLOUD_TEST_ORIGINS.split(',').includes(u.origin)) return u;
  const h = u.hostname.toLowerCase();
  if (h.startsWith('[') || h.endsWith('.') || !h.includes('.') || !/[a-z]/.test(h.slice(h.lastIndexOf('.') + 1))) return null;
  return under(h, HOME_HOSTS) || under(h, OWN_HOSTS) ? null : u;
}

/** 服务器的地址（base）：没有查询串，结尾没有 / */
function cleanBase(raw) {
  const u = parseURL(raw, 500);
  if (!u || raw.includes('?') || under(u.hostname.toLowerCase().replace(/\.+$/, ''), OWN_HOSTS)) return null;
  return (u.origin + u.pathname).replace(/\/+$/, '');
}

/** 同一家：主机名的最后两节（com.cn、co.uk 这样的三节）加端口。网盘的直链每次可能落在不同的节点上，算同一家 */
function site(u) {
  const p = u.hostname.toLowerCase().split('.');
  return p.slice(p.at(-1).length === 2 && /^(com|net|org|gov|edu|co|ac|ne|or)$/.test(p.at(-2)) ? -3 : -2).join('.') + ':' + u.port;
}

/** 去别人的服务器：自己跟跳转，每一跳都重新过地址那一关；换了主机、端口、协议就不带令牌（secret）；https 不跟到 http。
 *  far(哪一家)：要跳到别的主机去之前问一声，回 false 就不去。
 *  回 { res, own }：own = 还在原来那台上。连不上、不许去、太慢的回 null。错误里可能有地址，一概不往外抛 */
async function reach(env, raw, { method = 'GET', headers = {}, secret = {}, timeout = SMALL_TIMEOUT, hops = HOPS_MAX, abort = new AbortController(), far } = {}) {
  let u = publicURL(raw, env, 2000);
  if (!u) return null;
  const home = u.origin;
  let own = true;
  const timer = setTimeout(() => abort.abort(), timeout);
  try {
    for (let i = 0; ; i++) {
      const res = await fetch(u.href, { method, redirect: 'manual', cache: 'no-store', signal: abort.signal, headers: { 'User-Agent': CLOUD_AGENT, ...headers, ...(own ? secret : {}) } });
      if (![301, 302, 303, 307, 308].includes(res.status)) return { res, own };
      try { await res.body?.cancel(); } catch {}
      const to = res.headers.get('Location');
      if (i >= hops || !to || to.length > 4096 || (method !== 'GET' && method !== 'PROPFIND')) return null;
      let next;
      try { next = publicURL(new URL(to, u).href, env, 4096); } catch { return null; }
      if (!next || /[\\\p{Cc}]/u.test(to) || (u.protocol === 'https:' && next.protocol !== 'https:')) return null;
      if (next.origin !== home) {
        own = false;                                            // 出去了就不再给，绕回来也不给
        if (far && !(await far(site(next)))) return null;
      }
      u = next;
    }
  } catch { return null; } finally { clearTimeout(timer); }
}

/** 问一句小的：回 { code, own, data, wall }；连不上是 null。wall：人机验证那一页 */
async function ask(env, url, opt = {}) {
  const abort = new AbortController();
  const r = await reach(env, url, { ...opt, abort });
  if (!r) return null;
  const timer = setTimeout(() => abort.abort(), SMALL_TIMEOUT);
  let data = null;
  try {
    const raw = await readLimited(r.res, 1 << 20);
    if (raw && raw.length) data = JSON.parse(new TextDecoder().decode(raw));
  } catch {} finally { clearTimeout(timer); }
  return { code: r.res.status, own: r.own, data, wall: !!r.res.headers.get('cf-mitigated') };
}

/** 带令牌的头。只写令牌，不写客户端和设备：写了，服务器会把用户那台 iPhone 在设备名单里的名字改掉（Emby 4.10、Jellyfin 12 上量过） */
function pass(kind, token) {
  const h = { Authorization: `MediaBrowser Token="${token}"` };
  if (kind !== 'jellyfin') h['X-Emby-Token'] = token;
  return h;
}

// MARK: 加密

const utf8 = s => new TextEncoder().encode(s);
const b64url = bytes => btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

function vaultKey(env) {
  try {
    const raw = Uint8Array.from(atob(String(env.VAULT_KEY || '')), c => c.charCodeAt(0));
    return raw.length === 32 ? raw : null;
  } catch { return null; }
}

function needCloud(env) {
  if (!vaultKey(env) || !env.VAULT) throw new HttpError(503, 'cloud_unavailable', 'Cuven 云端暂时不可用');
}

const derived = new Map();
async function sealKey(env, owner) {
  const id = env.VAULT_KEY + '|' + owner;
  if (!derived.has(id)) {
    const raw = vaultKey(env);
    if (!raw) throw new HttpError(503, 'cloud_unavailable', 'Cuven 云端暂时不可用');
    if (derived.size > 500) derived.clear();
    const from = await crypto.subtle.importKey('raw', raw, 'HKDF', false, ['deriveKey']);
    derived.set(id, await crypto.subtle.deriveKey({ name: 'HKDF', hash: 'SHA-256', salt: utf8('cuven-vault-1'), info: utf8(owner) },
      from, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']));
  }
  return derived.get(id);
}

/** 存的样子：第 1 个字节是版本（1），12 字节随机数，后面是密文。what 是「用途 | 账户 | 编号」：挪到别处就解不开 */
async function seal(env, owner, what, value) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const c = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: utf8(what) }, await sealKey(env, owner), utf8(JSON.stringify(value))));
  const out = new Uint8Array(13 + c.length);
  out[0] = 1; out.set(iv, 1); out.set(c, 13);
  return out;
}

/** 解不开（换了钥匙、坏了、不认得的版本）当没有 */
async function unseal(env, owner, what, blob) {
  try {
    if (!blob || blob[0] !== 1) return null;
    const p = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: blob.slice(1, 13), additionalData: utf8(what) }, await sealKey(env, owner), blob.slice(13));
    return JSON.parse(new TextDecoder().decode(p));
  } catch { return null; }
}

/** 两串字一样不一样，用的时间不随内容变 */
async function same(a, b) {
  const [x, y] = await Promise.all([crypto.subtle.digest('SHA-256', utf8(a)), crypto.subtle.digest('SHA-256', utf8(b))]);
  const p = new Uint8Array(x), q = new Uint8Array(y);
  let d = 0;
  for (let i = 0; i < p.length; i++) d |= p[i] ^ q[i];
  return d === 0;
}

// MARK: 保管的接口

function cleanServer(b) {
  const bad = () => new HttpError(400, 'bad_server', '服务器信息不对');
  if (!KINDS.has(b.kind)) throw bad();
  const base = cleanBase(b.base);
  if (!base) throw bad();
  if ((b.lines != null && (!Array.isArray(b.lines) || b.lines.length > LINES_MAX)) || (b.roots != null && (!Array.isArray(b.roots) || b.roots.length > ROOTS_MAX))) throw bad();
  const mark = v => (typeof v === 'string' && /^[0-9a-f]{64}$/i.test(v) ? v.toLowerCase() : undefined);
  // 口令照原样存（前后的空格也算数），只限长短
  const secret = (v, max) => { if (v == null) return undefined; if (typeof v !== 'string' || v.length > max) throw bad(); return v; };
  const id = v => { if (v == null || v === '') return undefined; if (typeof v !== 'string' || !KEY_RE.test(v)) throw bad(); return v; };
  if (b.token != null && b.token !== '' && !is(TOKEN_RE, b.token)) throw bad();
  const updated = whole(b.updated, 1e14);
  if (updated == null) throw bad();
  const lines = (b.lines || []).map(l => { const at = l && cleanBase(l.base); if (!at) throw bad(); return { base: at, name: word(l.name, 80) || undefined, trusted: mark(l.trusted) }; });
  const roots = (b.roots || []).map(r => {
    // WebDAV 的「库」是文件夹：编号就是路径
    const k = r && typeof r.id === 'string' && r.id.length <= 1000 && !/\p{Cc}/u.test(r.id) ? r.id : '';
    if (!k) throw bad();
    return { id: k, name: word(r.name, 200), type: word(r.type, 40) || undefined };
  });
  return { kind: b.kind, name: word(b.name, 120), base, lines: lines.length ? lines : undefined, username: secret(b.username, 300), password: secret(b.password, 1000),
    token: b.token || undefined, userId: id(b.userId), serverId: id(b.serverId), version: is(VERSION_RE, b.version) ? b.version : undefined,
    trusted: mark(b.trusted), roots: roots.length ? roots : undefined, added: whole(b.added, 1e14) ?? undefined, updated, lan: b.lan === true };
}

const ERROR_CODES = new Set(['address', 'unreachable', 'local network denied', 'certificate', 'sign-in', 'forbidden', 'not a server', 'not found', 'bad response',
  'sign-in denied', 'blocked', 'challenge', 'playback refused', 'download refused', 'stream limit', 'no stream', 'cancelled']);

/** 遥测的一条：只收契约里那几项，每一项都过白名单；认不出的不收，别的照记 */
function cleanEvent(e, now) {
  if (!e || typeof e !== 'object' || !KINDS.has(e.kind) || !['login', 'browse', 'open', 'play', 'download'].includes(e.what) || typeof e.ok !== 'boolean') return null;
  const tag = v => (typeof v === 'string' && /^[a-z0-9_-]{1,16}$/.test(v) ? v : undefined);
  const c = typeof e.code === 'string' ? e.code : '';
  const code = ERROR_CODES.has(c) || /^http \d{3}$/.test(c) ? c : c.startsWith('unsupported') ? 'unsupported' : c ? 'other' : undefined;
  const at = whole(e.at, 1e14);
  return { server: is(ID_RE, e.server) ? e.server : undefined, kind: e.kind, version: is(VERSION_RE, e.version) ? e.version : undefined,
    at: at == null || at > now || at < now - 7 * 86400_000 ? now : at, what: e.what, ok: e.ok, ms: whole(e.ms, 600_000) ?? undefined, code: e.ok ? undefined : code || 'other',
    how: ['direct', 'remux', 'engine', 'server'].includes(e.how) ? e.how : undefined, container: tag(e.container), video: tag(e.video), audio: tag(e.audio) };
}

/** 问一声保管那边（内部） */
async function toVault(env, uid, op, data = {}) {
  const r = await vault(env, uid).fetch('https://vault/' + op, { method: 'POST', body: JSON.stringify({ ...data, uid }) });
  return r;
}

async function servers(env, request, url, tail) {
  const method = request.method;
  const missing = () => json({ error: 'not_found', message: '没有这个接口' }, 404);
  const { id: uid } = await whoami(env, request);
  // 关掉（全部删掉）不用钥匙：机密没了也删得掉
  if (!tail && method === 'DELETE') return await toVault(env, uid, 'withdraw');
  needCloud(env);
  if (!tail) {
    if (method === 'GET') return await toVault(env, uid, 'list', { secrets: url.searchParams.get('secrets') === '1' });
    if (method !== 'PUT') return missing();
    const c = (await readJSON(request)).consent;
    const at = c && whole(c.at, 1e14);
    if (!c || c.version !== 1 || !at) throw new HttpError(400, 'bad_consent', '缺少同意的记录');
    return await toVault(env, uid, 'consent', { at, withdrawn: whole(c.withdrawn, 1e14) });
  }
  if (tail === 'events') {
    if (method !== 'POST') return missing();
    const b = await readJSON(request);
    if (!Array.isArray(b.events) || b.events.length > EVENTS_POST) throw new HttpError(400, 'bad_events', '内容看不懂');
    const now = Date.now();
    const app = typeof b.app === 'string' && /^[0-9A-Za-z.()+ -]{1,24}$/.test(b.app) ? b.app : undefined;
    return await toVault(env, uid, 'events', { events: b.events.map(e => cleanEvent(e, now)).filter(Boolean).map(e => ({ ...e, app })) });
  }
  if (!ID_RE.test(tail)) return missing();
  if (method === 'PUT') return await toVault(env, uid, 'put', { id: tail, server: cleanServer(await readJSON(request)) });
  if (method === 'DELETE') {
    const at = Number(url.searchParams.get('at'));
    return await toVault(env, uid, 'remove', { id: tail, at: whole(at, 1e14) || Date.now() });
  }
  return missing();
}

async function adminServers(env, request, uid) {
  const gone = uid && request.method === 'DELETE';
  if (!(await adminOK(env, request)) || (request.method !== 'GET' && !gone) || !env.VAULT) return json({ error: 'not_found', message: '没有这个接口' }, 404);
  if (uid) return await toVault(env, uid, gone ? 'withdraw' : 'admin');
  return await env.SERVERS.get(env.SERVERS.idFromName('servers')).fetch('https://servers/view');
}

// MARK: 保管（Durable Object，每个账户一个）
//
// 存的：consent、withdrawn、uid、seen（App 最后来的时候）、removed（墓碑）、quota（今天用了几次）、loans（借出去的房间）、events（最近 200 条遥测），
// 每台一条 s:（全部内容，加密）、n:（新加入的，加密）、m:（种类、版本、状态、下次什么时候查；没有地址和名字）。
// 关掉以后只剩 withdrawn（关掉的时刻）、当天的次数（过了今天就删），和没说成的 owed（哪几个房间还没收回来、合计里那一行还没删；说成了就删）。

export class ServerVault {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.line = Promise.resolve();
    this.quota = null;
  }

  /** 改东西的一个一个来：加密要等，等的时候别的请求会插进来 */
  lock(work) {
    const p = this.line.then(work);
    this.line = p.catch(() => {});
    return p;
  }

  async fetch(request) {
    const op = new URL(request.url).pathname.slice(1);
    const b = await request.json();
    try {
      return await this.lock(() => this.act(op, b));
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.code, message: e.message, ...e.extra }, e.status);
      throw e;
    }
  }

  /** 今天用了几次；过了一天从头数 */
  async counts() {
    const today = day(Date.now()), q = this.quota || (await this.ctx.storage.get('quota'));
    return this.quota = q && q.day === today ? q : { day: today };
  }

  /** 今天第几次；超了回 false。关掉再打开不清零 */
  async spend(what, max) {
    const q = await this.counts();
    if ((q[what] || 0) >= max) return false;
    q[what] = (q[what] || 0) + 1;
    await this.ctx.storage.put('quota', q);
    return true;
  }

  /** 这种错今天报过就照收；没报过的算一种，一个账户一天只有那么多种 */
  async fresh(kind) {
    if (((await this.counts()).said || []).includes(kind)) return true;
    if (!(await this.spend('kinds', ERRORS_ACCOUNT))) return false;
    this.quota.said = [...(this.quota.said || []), kind];
    await this.ctx.storage.put('quota', this.quota);
    return true;
  }

  async need(consented = true) {
    const v = await this.ctx.storage.get(['consent', 'withdrawn', 'seen']);
    if (consented && !v.get('consent')) {
      const e = new HttpError(403, 'consent_required', '还没有同意 Cuven 云端');
      e.extra = { withdrawn: v.get('withdrawn') || null };
      throw e;
    }
    return { consent: v.get('consent') || null, withdrawn: v.get('withdrawn') || null, seen: v.get('seen') || 0 };
  }

  /** App 来过：一小时记一次；停了 30 天以上的接着查 */
  async visit(seen) {
    const now = Date.now();
    if (now - seen < 3600_000) return;
    await this.ctx.storage.put('seen', now);
    if (now - seen >= IDLE_MAX) await this.schedule();
  }

  async metas() {
    return new Map([...(await this.ctx.storage.list({ prefix: 'm:' }))].map(([k, v]) => [k.slice(2), v]));
  }

  async act(op, b) {
    const s = this.ctx.storage, now = Date.now(), uid = b.uid;
    const slow = () => new HttpError(429, 'rate_limited', '今天的次数用完了，明天再试');
    switch (op) {
      case 'consent': {
        const { consent, withdrawn } = await this.need(false);
        // 关掉过的：说得出最后一次是什么时候关的，才是看见它关了、又点了同意。不比两台设备的钟——钟快的那台会把关掉的又打开
        if (!consent && withdrawn && b.withdrawn !== withdrawn) return json({ error: 'withdrawn', message: 'Cuven 云端已经关闭', withdrawn, now }, 409);
        if (!(await this.spend('writes', WRITES_DAY))) throw slow();
        await s.put({ uid, consent: { version: 1, at: Math.max(Math.min(b.at, now), (withdrawn || 0) + 1, consent ? consent.at : 0) }, seen: now });
        await s.delete('withdrawn');
        await this.schedule();
        return json({ ok: true });
      }
      case 'put': {
        const { seen } = await this.need();
        const rec = { ...b.server, updated: Math.min(b.server.updated, now + 60_000) };
        const id = b.id, all = await this.metas(), old = all.get(id);
        const removed = (await s.get('removed')) || {};
        if (removed[id] && rec.updated <= removed[id]) return json({ error: 'removed', message: '这台服务器已经移除' }, 409);
        if (old && rec.updated < old.updated) return json({ error: 'older', message: '云端的比这份新' }, 409);
        if (!old && all.size >= SERVERS_MAX) throw new HttpError(409, 'too_many', `最多保存 ${SERVERS_MAX} 台服务器`);
        if (!(await this.spend('writes', WRITES_DAY))) throw slow();
        // 只在家里连得上的（App 说的，或者地址一看就是）：云端不去查
        const lan = rec.lan || !publicURL(rec.base, this.env);
        const was = old ? await unseal(this.env, uid, `server|${uid}|${id}`, await s.get('s:' + id)) : null;
        const moved = !was || was.base !== rec.base || was.token !== rec.token || old.lan !== lan;
        const m = { kind: rec.kind, version: rec.version || (old && old.version) || null, updated: rec.updated, lan, rev: crypto.randomUUID(),
          status: lan ? { state: 'lan', since: old && old.lan ? old.status.since : now, checked: 0 } : old && !old.lan ? old.status : { state: 'unknown', since: now, checked: 0 },
          tries: moved ? 0 : old.tries || 0, bad: moved ? false : !!old.bad, turn: (old && old.turn) || 0,
          next: lan ? 0 : !moved ? old.next : Math.max(now + CHECK_SOON, old && old.status.checked ? old.status.checked + CHECK_GAP : 0) };
        const blob = await seal(this.env, uid, `server|${uid}|${id}`, rec);
        if (removed[id]) { delete removed[id]; await s.put('removed', removed); }
        // 换成了另一台：以前那台的片名不留
        if (was && was.serverId !== rec.serverId) await s.delete('n:' + id);
        await s.put({ ['s:' + id]: blob, ['m:' + id]: m, uid });
        await this.visit(seen);
        await this.schedule();
        await this.report(uid);
        return json({ ok: true });
      }
      case 'remove': {
        const { seen } = await this.need();
        const id = b.id, at = Math.min(b.at, now + 60_000), old = await s.get('m:' + id);
        // 移除以后又在别处改过、加回来过的，比这次移除新：不删
        if (old && old.updated > at) return json({ error: 'older', message: '云端的比这份新' }, 409);
        const removed = (await s.get('removed')) || {};
        // 云端没有这一台：墓碑已经有了的什么也不写，没有的记上（别的设备以后不会再交上来），算写一次。有这一台的，次数用完了也删得掉
        if (!old && removed[id] >= at) return json({ ok: true });
        if (!old && !(await this.spend('writes', WRITES_DAY))) throw slow();
        removed[id] = Math.max(at, removed[id] || 0);
        const keep = Object.entries(removed).sort((x, y) => y[1] - x[1]).slice(0, REMOVED_MAX);
        await s.delete(['s:' + id, 'm:' + id, 'n:' + id]);
        await s.put('removed', Object.fromEntries(keep));
        const events = (await s.get('events')) || [], left = events.filter(e => e.server !== id);
        if (left.length !== events.length) await s.put('events', left);
        await this.visit(seen);
        await this.schedule();
        await this.report(uid);
        return json({ ok: true });
      }
      case 'list': {
        const { consent, withdrawn, seen } = await this.need(false);
        if (consent) await this.visit(seen);
        if (b.secrets && consent && !(await this.spend('secrets', SECRETS_DAY))) throw slow();
        const out = [];
        for (const [id, m] of consent ? await this.metas() : []) {
          const rec = await unseal(this.env, uid, `server|${uid}|${id}`, await s.get('s:' + id));
          if (!rec) continue;
          const news = (await unseal(this.env, uid, `news|${uid}|${id}`, await s.get('n:' + id))) || [];
          const { token, ...full } = rec;
          out.push({ ...(b.secrets ? full : {}), id, kind: m.kind, name: rec.name, updated: m.updated, status: m.status, news });
        }
        return json({ consent, withdrawn: consent ? null : withdrawn, servers: out, removed: consent ? (await s.get('removed')) || {} : {} });
      }
      case 'withdraw': {
        const { consent, withdrawn } = await this.need(false);
        const at = consent || !withdrawn ? Math.max(now, consent ? consent.at + 1 : 0) : withdrawn;
        if (consent || !withdrawn) {
          const all = await s.list(), q = this.quota || all.get('quota');
          // 欠着没说成的：哪几个房间要收回来、合计里那一行要删
          const loans = { ...(all.get('owed') || {}).loans, ...Object.fromEntries(Object.entries(all.get('loans') || {}).filter(([, l]) => l.code)) };
          // 次数留到今天过完（只有数字）：关掉再打开不清零
          this.quota = q && q.day === day(now) ? Object.fromEntries(Object.entries(q).filter(([, n]) => typeof n === 'number')) : null;
          this.told = null;
          // 删旧的、写新的一起交：半路断了也不会只做一半。从这一刻起什么都不剩了，后面的说不成也有闹钟接着说
          const keys = [...all.keys()], batch = [];
          for (let i = 0; i < keys.length; i += 128) batch.push(s.delete(keys.slice(i, i + 128)));
          batch.push(s.put({ withdrawn: at, owed: { uid, loans, index: true, tries: 0, next: now }, ...(this.quota ? { quota: this.quota } : {}) }), s.setAlarm(now + OWED_RETRY[0]));
          await Promise.all(batch);
        }
        await this.settle();
        await this.schedule();
        return json({ ok: true, withdrawn: at });
      }
      case 'events': {
        const { seen } = await this.need();
        if (!(await this.spend('posts', POSTS_DAY))) throw slow();
        await this.visit(seen);
        if (b.events.length) {
          await s.put('events', ((await s.get('events')) || []).concat(b.events).slice(-EVENTS_KEEP));
          const bad = [];
          for (const e of b.events) if (!e.ok && e.code !== 'cancelled') {
            const x = [e.kind, short(e.version), e.what, e.code];
            if (await this.fresh(x.join('|'))) bad.push(x);
          }
          if (bad.length) await this.tell('errors', { errors: bad });
        }
        return new Response(null, { status: 204 });
      }
      case 'admin': {
        const { consent, withdrawn } = await this.need(false);
        const events = (await s.get('events')) || [], list = [];
        // 不带编号：WebDAV 的编号是拿地址和用户名算的
        for (const [id, m] of await this.metas()) {
          const errors = new Map();
          for (const e of events) if (e.server === id && !e.ok) {
            const k = `${e.what}|${e.code}`, x = errors.get(k) || { what: e.what, code: e.code, count: 0, at: 0 };
            x.count++; x.at = Math.max(x.at, e.at); errors.set(k, x);
          }
          list.push({ kind: m.kind, version: m.version, state: m.status.state, ms: m.status.ms ?? null, since: m.status.since, checked: m.status.checked,
            errors: [...errors.values()].sort((x, y) => y.at - x.at).slice(0, 10) });
        }
        return json({ consent, withdrawn: consent ? null : withdrawn, servers: list });
      }
      // 一起看借用：先占一个名额；验过了，房间自己来写上是哪个房间（bound），才算数。没写上的两分钟后名额还回来
      case 'loan': {
        await this.need();
        const loans = Object.fromEntries(Object.entries((await s.get('loans')) || {}).filter(([, l]) => now - l.at < (l.bound ? MAX_AGE + EMPTY_GRACE : 120_000)));
        // 同一个房间换一份：不另占名额
        if (Object.values(loans).filter(l => !b.code || l.code !== b.code).length >= LOANS_MAX) throw new HttpError(429, 'too_many', `最多同时发起 ${LOANS_MAX} 场一起看`);
        if (!(await this.spend('loans', LOANS_DAY))) throw slow();
        const lid = crypto.randomUUID();
        // 给已经有的房间换一份的，这时就知道是哪个房间：这当中关掉了，照样叫得到它
        loans[lid] = { code: b.code || null, at: now };
        await s.put('loans', loans);
        return json({ lid });
      }
      case 'loan-bind': {
        await this.need();
        const loans = (await s.get('loans')) || {};
        if (!loans[b.lid]) throw new HttpError(403, 'consent_required', '还没有同意 Cuven 云端');
        loans[b.lid] = { ...loans[b.lid], code: b.code, bound: true };
        await s.put('loans', loans);
        return json({ ok: true });
      }
      case 'loan-end': {
        const loans = await s.get('loans');
        if (loans && loans[b.lid]) { delete loans[b.lid]; await s.put('loans', loans); }
        return json({ ok: true });
      }
      default:
        return json({ error: 'not_found' }, 404);
    }
  }

  // MARK: 关掉以后

  /** 关掉时欠着的：正借着的收回来，合计里那一行删掉（又同意了的，换成现在的）。没说成的记着，隔一会儿再说，说成为止 */
  async settle() {
    const s = this.ctx.storage, owed = await s.get('owed');
    if (!owed) return;
    // 房间自己早就到期清掉了的，不用再收
    const lent = Object.entries(owed.loans).filter(([, l]) => Date.now() - l.at < MAX_AGE + EMPTY_GRACE);
    const back = await Promise.all(lent.map(([lid, l]) => this.recall(l.code, lid)));
    const loans = Object.fromEntries(lent.filter((x, i) => !back[i]));
    const index = owed.index && !((await s.get('consent')) ? await this.report(owed.uid) : await this.tell('drop', { uid: owed.uid }));
    if (!index && !Object.keys(loans).length) await s.delete('owed');
    else await s.put('owed', { uid: owed.uid, loans, index, tries: owed.tries + 1, next: Date.now() + OWED_RETRY[Math.min(owed.tries, OWED_RETRY.length - 1)] });
  }

  /** 叫那个房间把借的还回来。说成了回 true */
  async recall(code, lid) {
    try {
      const r = await within(askRoom(this.env, code, 'share-end', { lid }), RECALL_TIMEOUT);
      return !!r && r.ok;
    } catch { return false; }
  }

  // MARK: 监控

  async schedule() {
    const s = this.ctx.storage, now = Date.now(), v = await s.get(['consent', 'seen', 'owed', 'quota']), times = [];
    if (v.get('owed')) times.push(v.get('owed').next);
    if (v.get('consent')) {
      const least = vaultKey(this.env) ? 0 : now + NO_KEY_WAIT;
      if (now - (v.get('seen') || 0) < IDLE_MAX) for (const m of (await this.metas()).values()) if (!m.lan && m.next) times.push(Math.max(m.next, least));
    } else if (v.get('quota')) times.push((day(now) + 1) * 86400_000 + Math.floor(Math.random() * CHECK_SPREAD));
    if (!times.length) return s.deleteAlarm();
    await s.setAlarm(Math.max(now + 500, Math.min(...times)));
  }

  async alarm() {
    const s = this.ctx.storage;
    // 先记下「查过了」再去问：半路断了不会一遍遍重来
    const jobs = await this.lock(async () => {
      const now = Date.now(), v = await s.get(['consent', 'seen', 'uid', 'owed', 'quota']), out = [];
      if (v.get('owed') && v.get('owed').next <= now) await this.settle();
      if (!v.get('consent') && v.get('quota') && v.get('quota').day !== day(now)) { await s.delete('quota'); this.quota = null; }
      if (!v.get('consent') || !vaultKey(this.env) || now - (v.get('seen') || 0) >= IDLE_MAX) return out;
      for (const [id, m] of await this.metas()) {
        if (m.lan || !m.next || m.next > now) continue;
        m.next = now + CHECK_EVERY + Math.floor(Math.random() * CHECK_SPREAD);
        await s.put('m:' + id, m);
        if (!(await this.spend('checks', CHECKS_DAY))) continue;
        const uid = v.get('uid'), rec = await unseal(this.env, uid, `server|${uid}|${id}`, await s.get('s:' + id));
        if (rec) out.push({ uid, id, m, rec });
      }
      return out;
    });
    const work = async () => { for (let j; (j = jobs.pop());) await this.check(j).catch(() => {}); };
    const uid = jobs.length ? jobs[0].uid : null;
    await Promise.all([work(), work(), work(), work()]);
    await this.lock(async () => {
      await this.schedule();
      if (uid && (await s.get('consent'))) await this.report(uid, true);
    });
  }

  /** 查一台，最多两个小请求。结果写回去之前再看一眼：这当中移除了、换了、关掉了的不写 */
  async check({ uid, id, m, rec }) {
    const env = this.env, began = Date.now();
    let state, version = m.version, news = null, bad = m.bad, turn = m.turn;
    let r = rec.kind === 'webdav' ? await ask(env, rec.base, { method: 'PROPFIND', headers: { Depth: '0' } }) : await ask(env, rec.base + '/System/Info/Public', { headers: { Accept: 'application/json' } });
    const ms = Date.now() - began;
    if (!r) state = 'down';
    else if (r.wall || r.code === 403) state = 'blocked';
    else if (r.code >= 500) state = 'down';
    else if (rec.kind === 'webdav' || r.code === 429) state = 'up';
    else if (r.code === 401) state = 'signin';
    // 应的不是这台（域名换了主人、停在别的页面上）：当连不上，令牌更不能给
    else if (r.code !== 200 || !r.data || typeof r.data.Id !== 'string' || (rec.serverId && r.data.Id.toLowerCase() !== rec.serverId.toLowerCase())) state = 'down';
    else {
      state = 'up';
      if (is(VERSION_RE, r.data.Version)) version = r.data.Version;
      const roots = (rec.roots || []).filter(x => ['movies', 'tvshows', 'mixed', undefined].includes(x.type) && KEY_RE.test(x.id));
      const wanted = !(rec.roots || []).length || roots.length;
      if (!bad && rec.token && rec.userId && rec.serverId && wanted && rec.base.startsWith('https:')) {
        // 挑过几个库的，一次问一个，轮着来
        const root = roots.length ? roots[turn++ % roots.length] : null;
        const q = new URLSearchParams({ Recursive: 'true', IncludeItemTypes: 'Movie,Series', SortBy: 'DateCreated,SortName', SortOrder: 'Descending', Limit: '20',
          Fields: 'ProviderIds,ProductionYear,DateCreated', EnableUserData: 'false', EnableImages: 'false', EnableTotalRecordCount: 'false', ...(root ? { ParentId: root.id } : {}),
          ...(rec.kind === 'jellyfin' ? { userId: rec.userId } : {}) });
        r = await ask(env, `${rec.base}${rec.kind === 'jellyfin' ? '/Items' : `/Users/${rec.userId}/Items`}?${q}`, { headers: { Accept: 'application/json' }, secret: pass(rec.kind, rec.token) });
        if (r && r.own && r.code === 401) bad = true;
        else if (r && r.own && (r.wall || r.code === 403)) state = 'blocked';
        else if (r && r.own && r.code === 200 && r.data && Array.isArray(r.data.Items)) news = r.data.Items.slice(0, 20).map(cleanNews).filter(Boolean);
      }
      if (bad && state === 'up') state = 'signin';
    }
    await this.lock(async () => {
      const s = this.ctx.storage, now = Date.now();
      const v = await s.get(['consent', 'm:' + id]), cur = v.get('m:' + id);
      if (!v.get('consent') || !cur || cur.rev !== m.rev) return;
      const tries = state === 'down' ? cur.tries + 1 : 0;
      const wait = state === 'down' ? CHECK_RETRY[Math.min(tries, CHECK_RETRY.length) - 1] : state === 'blocked' ? CHECK_BLOCKED : CHECK_EVERY;
      const next = { ...cur, version, bad, turn, tries, next: now + wait + Math.floor(Math.random() * Math.min(CHECK_SPREAD, wait / 6)),
        status: { state, since: cur.status.state === state ? cur.status.since : now, checked: now, ...(r && state !== 'down' ? { ms } : {}), ...(version ? { version } : {}) } };
      if (news && news.length) {
        const old = (await unseal(this.env, uid, `news|${uid}|${id}`, await s.get('n:' + id))) || [];
        const seen = new Set(), list = [...news, ...old].filter(x => !seen.has(x.key) && seen.add(x.key)).sort((a, b) => b.added - a.added).slice(0, 20);
        await s.put('n:' + id, await seal(this.env, uid, `news|${uid}|${id}`, list));
      }
      await s.put('m:' + id, next);
    });
  }

  /** 合计那边：这个账户有哪几种、什么版本、在线没有。没变就不说。说成了回 true */
  async report(uid, checked = false) {
    const rows = [...(await this.metas()).values()].map(m => [m.kind, short(m.version), m.status.state]);
    const text = JSON.stringify(rows);
    if (this.told === text && !checked) return true;
    const ok = await this.tell('account', { uid, rows, checked });
    this.told = ok ? text : null;
    return ok;
  }

  async tell(op, data) {
    try {
      const said = this.env.SERVERS.get(this.env.SERVERS.idFromName('servers')).fetch('https://servers/' + op, { method: 'POST', body: JSON.stringify(data) });
      const r = await within(said, RECALL_TIMEOUT);
      return !!r && r.ok;
    } catch { return false; }
  }
}

const short = v => (typeof v === 'string' ? v.split('.').slice(0, 2).join('.') : '');

function cleanNews(i) {
  if (!i || typeof i !== 'object' || !KEY_RE.test(String(i.Id)) || (i.Type !== 'Movie' && i.Type !== 'Series')) return null;
  const ids = i.ProviderIds && typeof i.ProviderIds === 'object' ? i.ProviderIds : {};
  const tmdb = Number(ids.Tmdb ?? ids.TMDB ?? ids.tmdb), added = Date.parse(i.DateCreated);
  const title = word(i.Name, 200);
  if (!title) return null;
  return { key: String(i.Id), kind: i.Type === 'Movie' ? 'movie' : 'show', ...(whole(tmdb, 1e9) ? { tmdb } : {}), title,
    ...(whole(i.ProductionYear, 3000) ? { year: i.ProductionYear } : {}), added: Number.isFinite(added) && added > 0 ? added : 0 };
}

// MARK: 全体的合计（Durable Object，只有一个）：后台界面看它。没有地址、名字、片名

export class ServerIndex {
  constructor(ctx) { this.ctx = ctx; }

  async fetch(request) {
    const s = this.ctx.storage, op = new URL(request.url).pathname.slice(1), now = Date.now();
    if (op === 'view') return json(await this.view());
    const b = await request.json();
    if (op === 'account') {
      if (b.rows.length) await s.put('a:' + b.uid, b.rows);
      else await s.delete('a:' + b.uid);
      if (b.checked) await s.put('checked', now);
    } else if (op === 'drop') {
      await s.delete('a:' + b.uid);
    } else if (op === 'errors') {
      const d = day(now), sum = new Map();
      for (const e of b.errors) { const k = `e:${d}:${e.join('|')}`; sum.set(k, (sum.get(k) || 0) + 1); }
      await this.ctx.blockConcurrencyWhile(async () => {
        const old = await s.get([...sum.keys()]);
        let kinds = (await s.get('kinds')) || { d, n: 0 };
        if (kinds.d !== d) {
          kinds = { d, n: 0 };
          // 新的一天：30 天以前的删掉
          for (const k of (await s.list({ prefix: 'e:' })).keys()) if (Number(k.split(':')[1]) <= d - ERRORS_DAYS) await s.delete(k);
        }
        for (const [k, n] of sum) {
          if (!old.has(k) && ++kinds.n > ERRORS_KINDS) continue;
          await s.put(k, (old.get(k) || 0) + n);
        }
        await s.put('kinds', kinds);
      });
    }
    return json({ ok: true });
  }

  async view() {
    const s = this.ctx.storage, kinds = {}, states = {}, versions = new Map(), errors = new Map(), since = day(Date.now()) - ERRORS_DAYS;
    const accounts = await s.list({ prefix: 'a:' });
    let servers = 0;
    for (const rows of accounts.values()) for (const [kind, version, state] of rows) {
      servers++;
      kinds[kind] = (kinds[kind] || 0) + 1;
      states[state] = (states[state] || 0) + 1;
      if (version) versions.set(`${kind}|${version}`, (versions.get(`${kind}|${version}`) || 0) + 1);
    }
    for (const [k, n] of await s.list({ prefix: 'e:' })) {
      const [, d, ...rest] = k.split(':');
      if (Number(d) > since) errors.set(rest.join(':'), (errors.get(rest.join(':')) || 0) + n);
    }
    const top = m => [...m].sort((a, b) => b[1] - a[1]).slice(0, 200);
    return { accounts: accounts.size, servers, kinds, states, checked: (await s.get('checked')) || null,
      versions: top(versions).map(([k, count]) => { const [kind, version] = k.split('|'); return { kind, version, count }; }),
      errors: top(errors).map(([k, count]) => { const [kind, version, what, code] = k.split('|'); return { kind, version, what, code, count }; }) };
  }
}

// MARK: 一起看借用服务器
//
// 发起人把自己服务器上另外登录的一个令牌交给房间；没有这台服务器的人从这里拿影片：后台拿着令牌去取，一边收一边转出去，不留存。
// 房间里的人只看得到一张票和清单（第几条、文件名、大小、字幕）。

const invalid = () => new HttpError(400, 'share_invalid', '无法一起看这部影片');
const SUB_EXTS = new Set(['srt', 'ass', 'ssa', 'vtt']);

/** 播放清单、网页、字幕、图片：借的是影片，要这些做什么 */
const NOT_FILM_EXT = /^(?:m3u8?|mpd|xml|x?html?|json|js|css|txt|nfo|srt|ass|ssa|vtt|sub|idx|smi|ttml|dfxp|lrc|jpe?g|png|webp|gif|bmp|svg|tiff?|avif|heic|ico)$/i;

/** App 取流得到的地址（去掉前面的 base 和令牌）：只认这一种写法（/Videos/<编号>/stream 或 original），拼回去的也只有认得的那几项。
 *  不收 /Items/<编号>/Download：那个什么东西都下得来，不只是影片 */
function cleanFile(raw) {
  const m = typeof raw === 'string' && raw.length <= 600 && /^((?:\/emby)?\/Videos\/[A-Za-z0-9-]{1,64}\/(stream|original)(?:\.([A-Za-z0-9]{1,8}))?)(?:\?([A-Za-z0-9_.=&-]*))?$/i.exec(raw);
  if (!m || m[0] !== raw || NOT_FILM_EXT.test(m[3] || '')) throw invalid();
  const q = new Map();
  for (const part of m[4] ? m[4].split('&') : []) {
    const p = /^([A-Za-z]+)=([A-Za-z0-9_.-]{1,128})$/.exec(part), k = p && p[1].toLowerCase();
    if (!p || !['static', 'mediasourceid', 'container', 'tag'].includes(k) || q.has(k) || (k === 'container' && NOT_FILM_EXT.test(p[2]))) throw invalid();
    q.set(k, part);
  }
  // 没写 static=true 的，服务器会去转码
  if (m[2].toLowerCase() === 'stream' && !/=true$/i.test(q.get('static') || '')) throw invalid();
  return m[1] + (q.size ? '?' + [...q.values()].join('&') : '');
}

function cleanShare(s, env) {
  if (!s || typeof s !== 'object') throw invalid();
  if (s.consent !== 1) throw new HttpError(403, 'consent_required', '还没有同意 Cuven 云端');
  const v = s.server;
  if (!v || typeof v !== 'object' || (v.kind !== 'emby' && v.kind !== 'jellyfin') || !is(KEY_RE, v.serverId) || !is(KEY_RE, v.userId) || !is(TOKEN_RE, v.token)) throw invalid();
  const base = cleanBase(v.base);
  if (!base) throw invalid();
  if (!publicURL(base, env)) throw new HttpError(422, 'share_unreachable', 'Cuven 云端无法连接此服务器，无法一起看。');
  if (!Array.isArray(s.items) || !s.items.length || s.items.length > FILM_ITEMS) throw invalid();
  const paths = new Set(), prefix = String((s.items[0] || {}).path).slice(0, 13);
  if (!/^ext:[0-9a-f]{8}\/$/.test(prefix)) throw invalid();
  const items = s.items.map(i => {
    if (!i || typeof i !== 'object' || typeof i.path !== 'string' || i.path.length > 200 || !i.path.startsWith(prefix) || i.path.length === prefix.length || /[\p{Cc}\\]/u.test(i.path) || paths.has(i.path)) throw invalid();
    paths.add(i.path);
    if (!is(KEY_RE, i.item) || !is(/^[A-Za-z0-9_-]{1,80}$/, i.source)) throw invalid();
    if (i.subs != null && (!Array.isArray(i.subs) || i.subs.length > FILM_SUBS)) throw invalid();
    return { path: i.path, item: i.item, source: i.source, file: cleanFile(i.file), name: word(i.name, 255).replace(/[/\\]/g, ' '),
      container: is(/^[a-z0-9]{1,12}$/i, i.container) ? i.container.toLowerCase() : '', size: whole(i.size, 1e13) || 0,
      duration: Number.isFinite(i.duration) && i.duration > 0 ? Math.min(i.duration, 86400) : 0,
      subs: (i.subs || []).map(t => {
        if (!t || whole(t.index, 9999) == null || !SUB_EXTS.has(t.ext)) throw invalid();
        return { index: t.index, ext: t.ext, lang: is(/^[A-Za-z0-9-]{1,35}$/, t.lang) ? t.lang : '', name: word(t.name, 100) };
      }) };
  });
  return { server: { kind: v.kind, base, serverId: v.serverId, userId: v.userId, token: v.token }, items };
}

/** 真的连一下：在不在、是不是这台、令牌行不行（两个小请求） */
async function verifyShare(env, { server: v }) {
  const info = await ask(env, v.base + '/System/Info/Public', { headers: { Accept: 'application/json' } });
  if (info && (info.code === 401 || info.code === 403 || info.wall)) throw new HttpError(422, 'share_refused', '服务器拒绝了 Cuven 云端，无法一起看。');
  if (!info || info.code !== 200 || !info.own) throw new HttpError(422, 'share_unreachable', 'Cuven 云端无法连接此服务器，无法一起看。');
  if (!info.data || typeof info.data.Id !== 'string' || info.data.Id.toLowerCase() !== v.serverId.toLowerCase()) throw new HttpError(422, 'share_mismatch', '连到的不是这台服务器，无法一起看。');
  const me = await ask(env, `${v.base}/Users/${v.userId}`, { headers: { Accept: 'application/json' }, secret: pass(v.kind, v.token) });
  if (!me || !me.own || (me.code !== 200 && ![400, 401, 403, 404].includes(me.code))) throw new HttpError(422, 'share_unreachable', 'Cuven 云端无法连接此服务器，无法一起看。');
  if (me.code !== 200 || !me.data || String(me.data.Id).replace(/-/g, '').toLowerCase() !== v.userId.replace(/-/g, '').toLowerCase()) throw new HttpError(422, 'share_refused', '服务器拒绝了 Cuven 云端，无法一起看。');
}

/** 登出借来的令牌（只试两次；App 自己也会登出一次兜底） */
async function signOut(env, v) {
  for (let i = 0; i < 2; i++) {
    const r = await ask(env, v.base + '/Sessions/Logout', { method: 'POST', secret: pass(v.kind, v.token) });
    if (r && r.code < 500 && r.code !== 429) return;
  }
}

/** 占名额 → 验 → 交给房间（房间先在保管那边写上是哪个房间，才算数）。没借成的把名额还回去 */
async function openShare(env, user, raw, media, code, put) {
  needCloud(env);
  const share = cleanShare(raw, env);
  if (media && !share.items.some(i => i.path === media.path)) throw invalid();
  const r = await toVault(env, user.id, 'loan', { code });
  if (!r.ok) return r;
  const { lid } = await r.json(), back = () => toVault(env, user.id, 'loan-end', { lid });
  let done;
  try {
    await verifyShare(env, share);
    done = await put({ ...share, lid, uid: user.id });
  } catch (e) {
    await back();
    throw e;
  }
  if (done.body) return json(done.body);
  // 就在这当中关掉了 Cuven 云端、房间结束了：验过的令牌没人用了，登出。云端那边一时出错的（5xx）不登出：房间可能还用着同一个
  await Promise.all([back(), done.res.status < 500 && signOut(env, share.server)]);
  return done.res;
}

async function roomShare(env, ctx, request, code) {
  const user = await whoami(env, request), method = request.method;
  const first = op => knock(env, request, user.id, knocked => askRoom(env, code, op, { uid: user.id, knocked }));
  if (method === 'DELETE') return await first('share-end');
  if (method !== 'PUT') return json({ error: 'not_found', message: '没有这个接口' }, 404);
  needCloud(env);
  const b = await readJSON(request);
  const check = await first('share-check');
  if (!check.ok) return check;
  return await stay(ctx, openShare(env, user, b.share, null, code, async share => {
    const res = await askRoom(env, code, 'share-put', { share, knocked: true });
    return res.ok ? { body: { ok: true } } : { res };
  }));
}

const FILM_HEADERS = { 'X-Content-Type-Options': 'nosniff', 'Content-Disposition': 'attachment', 'Content-Security-Policy': "default-src 'none'; sandbox", 'Cache-Control': 'private, no-store' };
const filmError = (status, code, message, headers = {}) => json({ error: code, message }, status, { ...FILM_HEADERS, ...headers });

/** 要哪一段：只收一段。没写是 null，写错了是 false */
function cleanRange(raw) {
  if (raw == null) return null;
  const m = /^bytes=(?:(\d{1,15})-(\d{0,15})|-(\d{1,15}))$/.exec(raw);
  return m && (m[3] ? Number(m[3]) > 0 : !m[2] || Number(m[2]) >= Number(m[1])) ? raw : false;
}

/** 头上这一段是不是纯文字（没有控制字符，又是对的 UTF-8）：网页、清单、接口的回答。影片的头上一定有不是字的 */
function plain(bytes) {
  for (const b of bytes) if (b === 127 || (b < 32 && b !== 9 && b !== 10 && b !== 12 && b !== 13)) return false;
  try { new TextDecoder('utf-8', { fatal: true }).decode(bytes, { stream: true }); return true; } catch { return false; }
}

async function film(env, ctx, request, code, n, k) {
  needCloud(env);
  const ticket = request.headers.get('X-Watch-Token') || '';
  if (!/^[A-Za-z0-9_-]{43}$/.test(ticket)) return filmError(401, 'share_ticket', '一起看已结束。');
  const range = k == null ? cleanRange(request.headers.get('Range')) : null;
  if (range === false) return filmError(416, 'bad_range', '无法读取这一段');
  const g = await askRoom(env, code, 'film', { ticket, n, k });
  if (!g.ok) return filmError(g.status, ...Object.values(await g.json()).slice(0, 2));
  const { url, kind, token, flow, outs } = await g.json();
  const meter = async data => (await askRoom(env, code, 'film-meter', { ...data, flow, ticket })).ok;
  const abort = new AbortController();
  // 看的人走了：对方服务器那头也马上停
  request.signal?.addEventListener('abort', () => abort.abort());
  // 从这里到交给 pump 为止，不管怎么结束都说一声「这条没了」
  const done = (answer, dead) => { ctx.waitUntil(meter({ bytes: 0, done: true, dead }).catch(() => {})); abort.abort(); return answer; };
  const broken = dead => done(filmError(502, 'share_failed', '无法读取影片，请稍后再试'), dead);
  try {
    const headers = { Accept: '*/*', 'Accept-Encoding': 'identity' };
    if (range) headers.Range = range;
    const same = request.headers.get('If-Range') || '';
    if (range && /^(?:"[\x21\x23-\x7e]{1,200}"|[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT)$/.test(same)) headers['If-Range'] = same;
    // 跳到别的主机（网盘的直链）：字幕不跟；影片一天只跟这么多家
    const far = async name => {
      if (k != null) return false;
      const out = [...new Uint8Array(await crypto.subtle.digest('SHA-256', utf8(code + '|' + name)))].slice(0, 8).map(b => b.toString(16).padStart(2, '0')).join('');
      return outs.includes(out) || await meter({ bytes: 0, out });
    };
    const got = await reach(env, url, { headers, secret: pass(kind, token), timeout: 30_000, abort, far });
    if (!got) return broken();
    const { res, own } = got, h = res.headers, type = (h.get('Content-Type') || '').toLowerCase();
    const span = /^bytes (?:(\d{1,15})-(\d{1,15})\/(\d{1,15}|\*)|\*\/(\d{1,15}))$/.exec(h.get('Content-Range') || '');
    // 别的主机除了内容还回了什么，一概不往外说：不然谁都能借它去探别的网站
    if (!own && ![200, 206, 416].includes(res.status)) return broken();
    if (res.status === 404 || res.status === 429 || res.status >= 500) {
      const wait = /^\d{1,4}$/.test(h.get('Retry-After') || '') ? { 'Retry-After': h.get('Retry-After') } : {};
      return done(filmError(res.status > 599 ? 502 : res.status, 'share_failed', '无法读取影片，请稍后再试', wait));
    }
    if (res.status === 416 && range) return done(new Response(null, { status: 416, headers: { ...FILM_HEADERS, ...(span && span[4] ? { 'Content-Range': `bytes */${span[4]}` } : {}) } }));
    // 服务器说这个令牌不行了：停下，不再拿它去问
    if (res.status === 401) return broken(true);
    if (![200, 206].includes(res.status) || (res.status === 206 && !range) || !res.body) return broken();
    // 明说是网页、接口的回答、播放清单的：不是影片，也不是字幕
    if ((k == null ? /html|json|xml|mpegurl|dash\+|javascript/ : /html|json/).test(type)) return broken();
    if (k != null) {
      // 字幕多长不一定写着，收着转着；超过 12 MB 掐断
      if (Number(h.get('Content-Length')) > SUBS_MAX) return broken();
      const { readable, writable } = new IdentityTransformStream();
      ctx.waitUntil(pump(res.body.getReader(), writable, { abort, meter, max: SUBS_MAX }));
      return new Response(readable, { headers: { ...FILM_HEADERS, 'Content-Type': 'text/plain' } });
    }
    if (!['', 'identity'].includes((h.get('Content-Encoding') || '').toLowerCase())) return broken();
    let length = Number(h.get('Content-Length') || NaN);
    if (res.status === 206) {
      if (!span || span[1] == null || Number(span[2]) < Number(span[1])) return broken();
      const from = /^bytes=(\d+)-/.exec(range);
      if (from && Number(from[1]) !== Number(span[1])) return broken();
      length = Number(span[2]) - Number(span[1]) + 1;
    }
    if (!Number.isSafeInteger(length) || length < 0) return broken();
    const reader = res.body.getReader(), head = [];
    if (length >= 64 && (res.status === 200 || Number(span[1]) === 0)) {
      // 从头开始的，先看一眼
      const timer = setTimeout(() => abort.abort(), FILM_IDLE);
      let first = new Uint8Array();
      while (first.length < 64) {
        const r = await reader.read();
        if (r.done) break;
        head.push(r.value);
        const more = new Uint8Array(first.length + r.value.length);
        more.set(first); more.set(r.value, first.length);
        first = more;
      }
      clearTimeout(timer);
      if (plain(first)) return broken();
    }
    const headersOut = { ...FILM_HEADERS, 'Content-Type': 'application/octet-stream', 'Accept-Ranges': res.status === 206 || h.get('Accept-Ranges') === 'bytes' ? 'bytes' : 'none' };
    if (res.status === 206) headersOut['Content-Range'] = `bytes ${span[1]}-${span[2]}/${span[3]}`;
    const etag = h.get('ETag') || '';
    if (/^(W\/)?"[A-Za-z0-9_+=:.-]{1,200}"$/.test(etag)) headersOut.ETag = etag;
    const { readable, writable } = new FixedLengthStream(length);
    ctx.waitUntil(pump(reader, writable, { abort, meter, head }));
    return new Response(readable, { status: res.status, headers: headersOut });
  } catch {
    return broken();
  }
}

/** 一边收一边转。每隔一会儿报一次用量：收回了、超了，对方服务器很久不出声，或者一直报不成（不知道是不是收回了），就掐断。
 *  head：已经读出来的头几块；max：最多转多少 */
async function pump(reader, writable, { abort, meter, head = [], max = Infinity }) {
  const writer = writable.getWriter();
  let bytes = 0, told = 0, next = FILM_CHECK_BYTES, waiting = false, heard = Date.now(), sure = heard, asking = null, halt;
  const halted = new Promise(r => { halt = r; });
  const stop = () => { abort.abort(); writer.abort('stopped').catch(() => {}); halt(); };
  const tell = () => asking || (asking = (async () => {
    const n = bytes - told;
    try {
      const go = await meter({ bytes: n });
      told += n; sure = Date.now();
      if (!go) stop();
    } catch {} finally { asking = null; }
  })());
  const timer = setInterval(() => {
    const now = Date.now();
    if ((waiting && now - heard > FILM_IDLE) || now - sure > FILM_STALE) stop(); else tell();
  }, FILM_CHECK);
  try {
    for (;;) {
      let value = head.shift();
      if (!value) {
        waiting = true; heard = Date.now();
        const r = await reader.read();
        waiting = false;
        if (r.done) break;
        value = r.value;
      }
      bytes += value.byteLength;
      if (bytes > max) throw new Error('too big');
      // 转得快的多问几次：等它回话再接着转（问不出来的，上面那个钟会叫停）
      if (bytes > next) { next = bytes + FILM_CHECK_BYTES; await Promise.race([tell(), halted]); }
      await writer.write(value);
    }
    await writer.close();
  } catch {
    stop();
  } finally {
    clearInterval(timer);
    if (asking) await within(asking, RECALL_TIMEOUT);
    await within(meter({ bytes: bytes - told, done: true }), RECALL_TIMEOUT).catch(() => {});
  }
}
