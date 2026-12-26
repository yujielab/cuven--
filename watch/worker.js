// watch.cuven.us —「与好友一起看」的房间服务（用户要求 2026-12-18：长按「播放」和好友在各自设备上看同一部片）。
//
// 片库里的影片只转发控制信号、心跳和聊天，不经手视频：每个人照旧从串流服务拉片。
// 用户自己的 Emby / Jellyfin 上的：没有那台服务器的人，影片由这里拿着分享的人交来的令牌去取、转出去（见最后的「分享」）。
// 每个房间一个 Durable Object（WatchRoom），用 WebSocket 休眠：没人说话时不计时，几乎不花钱。
// 登录：App 带 Cuven 的访问令牌（Authorization: Bearer …），经服务绑定 SECURITY 问账户服务 /v1/me 认人（不另存密钥）。
//
// 接口
//   POST /v1/rooms                建房。{ media: { path, title, poster?, kind, seriesPath?, episode? }, key? } → { code, url, room }（url 带着钥匙，见「谁进得来」）
//                                 key：放的是分享的影片，是哪一份（见「分享」）
//   GET  /v1/rooms/:code          房间信息（加入前的确认页）。?key= 链接里的钥匙，?x=2 这个 App 会放分享的影片（下一条也收这两样）
//   GET  /v1/rooms/:code/ws       WebSocket（同上要登录）。?d= 设备编号
//   POST /v1/rooms/:code/invite   @ 邀请：{ to: 用户名或电子邮件 }。账户服务认人、发邀请邮件；记进房间的「已邀请」，推到对方的收件箱
//   GET  /v1/inbox/ws             收件箱 WebSocket（App 在前台时连着）：别人发来的邀请马上弹出；没连着的下次连上时补发（2 小时内有效）
//   PUT  /v1/rooms/:code/share    换成另一份分享 { key }（只有发起人）
//   /v1/servers…、/v1/shares…、/v1/share…、/v1/pool…   Cuven 云端：外接服务器的保管、监控、分享、快速添加（见下面「Cuven 云端」）
//   GET  /w/:code[?key=]          一起看的邀请链接：落地页，点一下用 cuven://watch/:code[?key=] 打开 App
//   GET  /s?key=[&w=房间码]        分享的链接：正一起看着的（w）进那个房间，不然就是那部影片。用 cuven://share?key=[&w=] 打开 App
//   /v1/admin/test…               后台发起的一起看测试（控制台用，带 X-Watch-Admin；见下面「后台测试」）
//
// 用户定的规则：所有人都能控制播放；有人缓冲时大家一起停，最多等 10 秒；带文字聊天。
// 邀请 2 小时内有效（房间里还有人在看时一直能加入）；最多 8 人。
//
// 谁进得来：六位的房间码猜得到。放片库影片的房间照旧有码就能进；放过分享的影片的（room.guarded）只认发起人、被 @ 邀请的、
// 带着完整链接（?key=）来过的账户，别人看不到是谁、在看什么，也进不来。
// 光有那一份分享的钥匙不算：它到处能发，拿着它试房间码就进来了。放着分享的房间，链接里的那把另外封着房间自己的钥匙（见 shareKey）。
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
//     share   { share: { id, key } | null }                  放的是哪一份分享（App 拿 key 去 GET /v1/share 要清单和票）；null 是对方停止分享了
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
const LINK_RE = /^[A-Za-z0-9_-]{22}$/;                    // 房间自己的钥匙（邀请链接的 ?key=）
const SHARE_RE = /^[A-Za-z0-9_-]{50,260}$/;               // 分享的钥匙（见「分享」）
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

/** 哪台设备（App 自己编的号）。写得不对的当没说 */
const deviceID = v => (is(/^[A-Za-z0-9-]{8,64}$/, v) ? v : '');

/** 这个账户的别的设备去看一眼：什么变了（NUDGE_RE 那几样）。说不成就算了，它们回到前台时自己会看 */
const nudge = (env, uid, what, dev = '') => within(inbox(env, uid).fetch('https://inbox/nudge', { method: 'POST', body: JSON.stringify({ what, dev }) }), SAY_TIMEOUT).catch(() => {});

const inviteURL = (code, link) => `https://watch.cuven.us/w/${code}${link ? '?key=' + link : ''}`;
const shareURL = (key, code) => `https://watch.cuven.us/s?key=${key}${code ? '&w=' + code : ''}`;

/** 链接里的钥匙。写得不对的当没有 */
function linkKey(url) {
  const k = url.searchParams.get('key');
  return is(LINK_RE, k) || is(SHARE_RE, k) ? k : undefined;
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
  for (const key of [ip && 'ip:' + network(ip), uid && 'uid:' + uid]) if (key) await slowly(env, key);
  return await ask(true);
}

async function slowly(env, key) {
  let ok = true;
  try { if (env.KNOCK) ok = (await env.KNOCK.limit({ key })).success; } catch {}
  if (!ok) throw new HttpError(429, 'rate_limited', '操作太频繁，请稍后再试');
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
    share: {
      title: (host, film) => `${host} 分享给你《${film}》`,
      heading: host => `${host} 分享给你`,
      gone: '这个分享已失效',
      goneHint: '对方停止了分享，或者已经过期。请对方重新发给你。',
    },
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
    share: {
      title: (host, film) => `${host} shared “${film}” with you`,
      heading: host => `${host} shared with you`,
      gone: 'This link is no longer valid',
      goneHint: 'Your friend stopped sharing, or the link has expired. Ask your friend to send it again.',
    },
    busy: 'Please try again later',
  },
};

/** 一起看的邀请（/w/:code） */
async function landing(env, code, request, key) {
  let info = null, busy = false;
  try {
    const r = await knock(env, request, null, knocked => askRoom(env, code, 'public', { key, knocked }));
    if (r.ok) info = await r.json();
  } catch (e) { busy = e instanceof HttpError && e.status === 429; }
  return landingPage(request, { info: info && !info.ended ? info : null, busy, open: `cuven://watch/${code}${key ? '?key=' + key : ''}` });
}

/** 分享的链接（/s）：带着房间码、那个房间还开着的，是一起看的邀请；不然就是那部影片 */
async function shareLanding(env, request, url) {
  const key = linkKey(url), at = await readKey(env, key), code = is(CODE_RE, url.searchParams.get('w')) ? url.searchParams.get('w') : null;
  const ask = async r => { try { const v = await (await r).json(); return v && !v.ended && !v.error && !v.guarded ? v : null; } catch { return null; } };
  const party = at && code ? await ask(askRoom(env, code, 'public', { key })) : null;
  const info = party || (at ? await ask(toVault(env, at.owner, 'share-public', { sid: at.sid })) : null);
  return landingPage(request, { info, shared: !party, open: `cuven://share?key=${key}${code ? '&w=' + code : ''}` });
}

function landingPage(request, { info, busy = false, shared = false, open }) {
  const all = LANDING_TEXT[pageLang(request)], t = shared ? { ...all, ...all.share } : all;
  // 放着分享的影片、手里的链接又不完整：不说是谁、看什么（被 @ 邀请的人点邮件里的链接也是这样，进了 App 认得出 TA）
  const quiet = !!info && !!info.guarded;
  const host = info && !quiet ? t.host(info.host) : '';
  // 微信、QQ、微博这些 App 里的浏览器打不开别的 App：不自动跳（跳了也没反应），告诉人怎么办（以前只说「先安装 Cuven」，装了的人也卡住）
  const inApp = /MicroMessenger|QQ\/|Weibo|DingTalk|AlipayClient/i.test(request.headers.get('User-Agent') || '');
  const title = busy ? t.busy : !info ? t.gone : quiet ? t.guarded : t.title(host, info.title);
  const poster = info && info.poster ? `<img class="poster" src="${esc(info.poster)}" alt="">` : '';
  const body = busy ? `<h1>${esc(t.busy)}</h1>` : info
    ? `${quiet ? `<h1 class="only">${esc(t.guarded)}</h1>` : `${poster}<h1>${esc(t.heading(host))}</h1><p class="film">${esc(t.film(info.title))}</p>`}
       ${inApp ? `<p class="tip">${esc(t.tip)}</p>` : ''}
       <a class="open" href="${esc(open)}">${esc(t.open)}</a>
       <p class="hint">${inApp ? '' : `${esc(t.hint)}<br>`}<a href="https://www.cuven.us/download">${esc(t.download)}</a></p>`
    : `<h1>${esc(t.gone)}</h1><p class="hint">${esc(t.goneHint)}</p>`;
  const html = `<!doctype html><html lang="${t.html}"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>${esc(title)}</title><meta property="og:title" content="${esc(title)}">
${info && info.poster ? `<meta property="og:image" content="${esc(info.poster)}">` : ''}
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
${info && !inApp ? `<script>setTimeout(function(){location.href=${JSON.stringify(open)}},300)</script>` : ''}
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
  const { media, avatar, share } = await check.json();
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
  // 放的是分享的影片：邀请跟着那一份的期限，散场以后点开还能看
  let gift = {};
  if (share) {
    const r = await toVault(env, share.owner, 'share-public', { sid: share.sid }).catch(() => null), v = r && r.ok ? await r.json() : null;
    if (v && !v.ended) gift = { key: await shareKey(env, share), expires: Math.min(v.until || Infinity, Date.now() + GIFT_CARD) };
  }
  const online = await deliverInvite(env, code, { id: user.id, name: user.name, ...(avatar ? { avatar } : {}) }, media, invitee, gift);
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

/** 建房：随机一个没在用的六位码（撞上正在用的就换一个，最多试 8 次），和链接里的钥匙 */
async function createRoom(env, host, media, extra = {}) {
  const link = b64url(crypto.getRandomValues(new Uint8Array(16)));
  for (let i = 0; i < 8; i++) {
    const code = String(crypto.getRandomValues(new Uint32Array(1))[0] % 1_000_000).padStart(6, '0');
    const res = await askRoom(env, code, 'create', { code, link, host, media, ...extra });
    if (res.status === 409) continue;
    if (!res.ok) throw new HttpError(502, 'create_failed', '一起看服务忙，请稍后再试');
    return { code, link, room: await res.json() };
  }
  throw new HttpError(503, 'busy', '一起看服务忙，请稍后再试');
}

/** 一起看放的是哪一份分享：钥匙对不对、这个人打不打得开、这一部在不在里面。打不开的回 { res } */
async function shareFor(env, user, key, path) {
  needCloud(env);
  // 每次都要改写分享的人那边的一条：和打开分享的一起数
  await slowly(env, 'share:' + user.id);
  const share = await readKey(env, key);
  if (!share) throw invalid();
  const r = await toVault(env, share.owner, 'share-open', { sid: share.sid, who: user, path });
  if (!r.ok) return { res: r };
  if ((await r.json()).fresh) await noted(env, user.id, share);
  return { share: { owner: share.owner, sid: share.sid } };
}

/** 对方那边刚写上 TA 打开过：TA 的收件箱也记一条，「朋友分享的」列得出来，注销时找得到。就在这当中注销了的，马上去拿掉 */
async function noted(env, uid, at, dev = '') {
  const r = await inbox(env, uid).fetch('https://inbox/gift', { method: 'POST', body: JSON.stringify({ owner: at.owner, sid: at.sid, dev }) });
  if (!(await r.json()).closed) return;
  for (let i = 0; i < 3; i++) {
    const x = await toVault(env, at.owner, 'share-leave', { sid: at.sid, who: uid, closed: true }).catch(() => null);
    if (x && x.ok) break;
  }
  throw gone();
}

/** 在保管那边写上这一份正在哪个房间里放（停止分享时告诉他们）。就在这当中停了的：这就告诉 */
async function placed(env, user, share, code) {
  try {
    const r = await toVault(env, share.owner, 'share-room', { sid: share.sid, code, who: user.id });
    if (r.status === 410) await askRoom(env, code, 'share-end', { sid: share.sid });
  } catch {}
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
      if (url.pathname === '/s' && method === 'GET') return await shareLanding(env, request, url);

      if (url.pathname === '/v1/rooms' && method === 'POST') {
        const user = await whoami(env, request);
        const b = await readJSON(request);
        const media = cleanMedia(b.media);
        // 老版本的 App（令牌直接交给房间）
        if (b.share != null) throw new HttpError(426, UPDATE_FIRST.code, UPDATE_FIRST.message);
        const { share, res } = b.key != null ? await shareFor(env, user, b.key, media.path) : {};
        if (res) return res;
        const { code, link, room } = await createRoom(env, user, media, { share });
        if (share) await placed(env, user, share, code);
        return json({ code, url: share ? shareURL(await shareKey(env, share, link), code) : inviteURL(code, link), room });
      }

      m = /^\/v1\/servers(?:\/([a-z0-9]{1,16}))?$/.exec(url.pathname);
      if (m) return await servers(env, request, url, m[1]);
      m = /^\/v1\/admin\/servers(?:\/([A-Za-z0-9_-]{1,64}))?$/.exec(url.pathname);
      if (m) return await adminServers(env, request, m[1]);
      m = /^\/v1\/shares(?:\/([A-Za-z0-9_-]{1,40}))?$/.exec(url.pathname);
      if (m) return await shares(env, ctx, request, m[1]);
      m = /^\/v1\/share(?:\/([A-Za-z0-9_-]{16}))?$/.exec(url.pathname);
      if (m) return await gifts(env, request, url, m[1]);
      m = /^\/v1\/pool\/([a-z0-9]{1,16})$/.exec(url.pathname);
      if (m) return await pools(env, request, m[1]);
      m = /^\/v1\/share\/film\/(\d{1,6})(?:\/subs\/(\d{1,3}))?$/.exec(url.pathname);
      if (m && method === 'GET') return await stay(ctx, film(env, ctx, request, Number(m[1]), m[2] == null ? null : Number(m[2])));
      m = /^\/v1\/rooms\/(\d{6})\/share$/.exec(url.pathname);
      if (m && method === 'PUT') return await roomShare(env, request, m[1]);

      m = /^\/v1\/admin\/test(?:\/(\d{6})(?:\/([a-z]+))?)?\/?$/.exec(url.pathname);
      if (m) return await adminTest(env, request, m[1], m[2]);

      m = /^\/v1\/rooms\/(\d{6})$/.exec(url.pathname);
      if (m && method === 'GET') {
        const { id: uid } = await whoami(env, request);
        const me = { uid, key: linkKey(url), lends: url.searchParams.get('x') === '2' };
        return await knock(env, request, uid, knocked => askRoom(env, m[1], 'info', { ...me, knocked }));
      }

      m = /^\/v1\/rooms\/(\d{6})\/ws$/.exec(url.pathname);
      if (m) {
        if ((request.headers.get('Upgrade') || '').toLowerCase() !== 'websocket') throw new HttpError(426, 'upgrade_required', '需要 WebSocket');
        const user = await whoami(env, request);
        // 同一个账户的几台设备（自己的 iPhone、iPad）各算一个人：设备编号在 ?d= 里
        const d = url.searchParams.get('d') || '';
        if (/^[A-Za-z0-9-]{8,64}$/.test(d)) user.device = d;
        // x=2：这个 App 会放分享的影片（1 是令牌跟着房间走的那一版，不认了）
        user.lends = url.searchParams.get('x') === '2';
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
        const q = new URLSearchParams(['x', 'n', 'd', 'm', 'e'].filter(k => url.searchParams.has(k)).map(k => [k, url.searchParams.get(k).slice(0, 64)]));
        return await inbox(env, user.id).fetch(new Request('https://inbox/ws?' + q, { headers: request.headers }));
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

/** 做到一半对方断开了也接着做完（运行时再留 30 秒）：新换来的令牌、转发的那一条不会挂在那里没人收 */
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
    this.share = null;    // 放的是哪一份分享：{ owner, sid }。影片不经过这里，见「分享」
    this.lent = [];       // 这次一起看放过的那几份：带着哪一份的链接来的都认
    this.seen = {};       // 设备那一条的 id → 最后一次打招呼的时刻：进来过的（重连、服务重启后都能回来，回来算「回来」不算新加入）
    ctx.blockConcurrencyWhile(async () => {
      const v = await ctx.storage.get(['room', 'state', 'wait', 'away', 'invited', 'seen', 'guests', 'share']);
      this.room = v.get('room') || null;
      this.state = v.get('state') || null;
      this.wait = v.get('wait') || null;
      this.away = v.get('away') || {};
      this.invited = v.get('invited') || {};
      this.seen = v.get('seen') || {};
      this.guests = v.get('guests') || [];
      ({ now: this.share, all: this.lent } = v.get('share') || { now: null, all: [] });
    });
  }

  // MARK: HTTP（外面那个 Worker 转进来的）

  async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path === '/create') {
      const b = await request.json();
      if (this.room && !this.room.ended && Date.now() < this.room.created + MAX_AGE) return json({ error: 'in_use' }, 409);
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
      this.share = null;
      this.lent = [];
      await this.ctx.storage.deleteAll();
      if (b.share) await this.setShare(b.share);
      await this.persist();
      await this.schedule();
      return json(this.publicRoom());
    }
    if (path === '/invite-check') {
      // 能不能从这个房间邀请别人：房间还在、邀请人在房间里（发起人、在线的、掉线还没过 60 秒的）。
      // 半路放起分享的：只知道房间码的还算在线、刚掉线的那一会儿也不行，不然请一下自己就拿到了钥匙
      const b = await request.json();
      if (this.stranger(b.uid, this.guest(b.uid), b.knocked)) return knockFirst();
      if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
      if (this.room.ended) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
      if (!this.joinable(null)) return json({ error: 'expired', message: '邀请已过期' }, 410);
      const uid = String(b.uid || '');
      const inRoom = String(this.room.host.id) === uid || this.members().some(m => (m.uid || m.id) === uid) || Object.values(this.away).some(a => a.uid === uid);
      if (!inRoom || (this.room.guarded && !this.guest(uid))) return json({ error: 'not_member', message: '先加入这次一起看，才能邀请别人' }, 403);
      if (this.seats().length >= MAX_MEMBERS) return json(FULL, 409);
      const avatar = await this.ctx.storage.get('avatar:' + uid);
      return json({ media: this.room.media, avatar: avatar || null, share: this.share });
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
    if (path === '/share-put') return this.switchShare(await request.json());
    if (path === '/share-end') {
      // 保管那边说的：对方停止分享了
      const { sid } = await request.json();
      if (this.room && this.lent.some(x => x.sid === sid)) {
        this.lent = this.lent.filter(x => x.sid !== sid);
        const now = this.share && this.share.sid === sid;
        if (now) this.share = null;
        await this.saveShare();
        if (now) this.broadcast({ t: 'share', share: null, link: await this.link() });
      }
      return json({ ok: true });
    }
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

  // MARK: 谁进得来

  /** 知道这个房间的账户：发起人、被 @ 邀请的、带着完整链接来过的 */
  guest(uid) {
    return !!this.room && uid != null && (String(this.room.host.id) === String(uid) || this.guests.includes(String(uid)));
  }

  /** 同上，或者这一次带着对的钥匙（房间自己的，或者封着它的、放过的那几份分享的） */
  async known(uid, key) {
    const room = this.room;
    if (!room || this.guest(uid)) return !!room;
    if (is(LINK_RE, key)) return !!room.link && (await same(room.link, key)) && this.room === room;
    const at = this.lent.length ? await readKey(this.env, key) : null;
    return !!at && is(LINK_RE, at.room) && (await same(at.room, room.link)) && this.room === room && this.lent.some(x => x.sid === at.sid);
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
    // 老版本的 App 放不了分享的影片；只知道房间码的不让进（见「谁进得来」）
    const no = this.share && !user.lends ? UPDATE_FIRST : !this.room.guarded || known ? null : user.lends ? LINK_FIRST : UPDATE_FIRST;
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
    // back：回来的，还没打招呼也占着原来的位置；before：顶掉的那条最后一次心跳（见 freezeIfUnwatched）
    server.serializeAttachment({ id: key, uid: String(user.id), name: user.name, buffering: false, hello: false, joined: Date.now(), ...(user.lends ? { lends: true } : {}), ...(back ? { back: true } : {}), ...(before ? { before } : {}) });
    if (known) await this.allow(user.id);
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
        const known = this.guest(uid), given = known ? await this.given() : {}, link = known && this.room.link ? { link: await this.link() } : {};
        this.send(ws, { t: 'welcome', you: { id: me.id, uid: me.uid || me.id, name: me.name }, room: this.publicRoom(), members: await this.memberList(true), invited: Object.values(this.invited), state: this.state, chat, ...link, ...given, s: now });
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
        if (media.path.startsWith('ext:') && !(await this.holds(media.path))) {
          this.send(ws, { t: 'error', code: 'not_shared', message: '无法一起看这部影片。' });
          return;
        }
        // 问的这一会儿里，结束了、别人先换过去了
        if (!this.room || this.room.ended || this.room.media.path === media.path) return;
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
    if (this.room.ended || now > this.room.created + MAX_AGE) {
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

  /** 清掉：存的、内存里的都不留 */
  async forget() {
    await this.clearInvites();
    this.room = this.share = null;
    this.guests = [];
    this.lent = [];
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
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

  /** 这个账户所有设备上、这个房间的那条邀请收起来。over：一起看结束了（放的是分享的影片，那一份还看得了的，邀请留着） */
  async clearInbox(uid, over = false) {
    if (!this.room) return;
    try { await inbox(this.env, uid).fetch('https://inbox/remove', { method: 'POST', body: JSON.stringify({ code: this.room.code, over }) }); } catch {}
  }

  /** 一起看结束了（或到期、清掉了）：还没进来的人收件箱里的邀请都收起来（以前留着，点了才说已结束） */
  async clearInvites() {
    const uids = Object.keys(this.invited);
    if (!uids.length) return;
    this.invited = {};
    if (this.room) await this.ctx.storage.put('invited', {});
    await Promise.allSettled(uids.map(uid => this.clearInbox(uid, true)));
  }

  // MARK: 放的是分享的影片
  //
  // 房间只记着是哪一份（谁的、编号），影片、票都不经过这里：进来的人各自拿着钥匙去要（见最后的「分享」）。
  // 房间结束、发起人走了，分享照旧；停不停由分享的人决定。

  async setShare(share) {
    this.share = share;
    this.lent = [...this.lent.filter(x => x.sid !== share.sid), share].slice(-LENT_KEEP);
    this.room.guarded = true;
    await this.saveShare();
  }

  saveShare() { return this.ctx.storage.put('share', { now: this.share, all: this.lent }); }

  /** 给房间里的人的那把钥匙 */
  async given() {
    const v = this.share;
    return v ? { share: { id: v.sid, key: await shareKey(this.env, v) } } : {};
  }

  /** 完整的邀请链接。放的是分享的影片：带着那一份的钥匙（封着这个房间的），散场以后点开就是那部影片 */
  async link() {
    const { code, link } = this.room, v = this.share;
    return v ? shareURL(await shareKey(this.env, v, link), code) : inviteURL(code, link);
  }

  /** 放着的那一份里有没有这一部 */
  async holds(path) {
    const v = this.share;
    try { return !!v && (await toVault(this.env, v.owner, 'share-has', { sid: v.sid, path })).ok; } catch { return false; }
  }

  /** 换成另一份（只有发起人） */
  async switchShare({ uid, share, knocked }) {
    if (this.stranger(uid, this.guest(uid), knocked)) return knockFirst();
    if (!this.room) return json({ error: 'not_found', message: '没有这个房间' }, 404);
    if (this.room.ended || Date.now() > this.room.created + MAX_AGE) return json({ error: 'ended', message: '这次一起看已经结束了' }, 410);
    if (String(this.room.host.id) !== String(uid)) return json({ error: 'not_host', message: '只有发起人能这样做' }, 403);
    await this.setShare(share);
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
    this.broadcast({ t: 'share', ...(await this.given()), link: await this.link() });
    return json({ ok: true });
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
const knockFirst = () => new Response(null, { status: 425 });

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
// 一起看结束了 / 到期了：房间叫 /remove，也收起来；带着分享的钥匙（key）的留着，写上 over：那一份还看得了，点开就是那部影片。
// gifts：打开过的别人的分享（谁的、编号）。换一台设备、重装了，「朋友分享的」还在。太早的不列了（past），只为了注销时找得到。
// 账户注销了（/closing）：收件箱清空，打开过的那些，从对方的「谁打开过」里把名字拿掉（见 closed）。
// 自己的几台设备互相叫一声（带 n=1、d=设备 的那几条连接，老版本的 App 收不到这两样）：
// · peers{n}：还有几台别的设备连着，有人来、有人走时说；是 0 的不用发 changed；
// · changed{what}：刚写过哪几份（进度、想看、服务器……），转给别的设备，它们马上去拉。只有这几个固定的词和服务器的 8 位编号，
//   没有片名、路径、地址，也不存。服务器、分享变了的由保管那边来说（/nudge）。
// 一台叫另一台放片、当它的遥控器（再带上 m=名字：这台能被叫到）：
// · peers 里多一份 list：现在叫得到的是哪几台（编号、名字；e 是它在 Emby、Jellyfin 那里的设备编号，App 用来不把同一台列两遍）；
// · cast{to, do, …}：转给那一台，to 换成 from。do 是 play（放哪一部、从第几秒）、pause、resume、seek、stop、ask（放到哪儿了）、state（回话）。
//   只在这个账户自己的几台之间转，不存、不写日志；那台不在了回 do: gone。
// 心跳 {"t":"ping"} 由运行时直接回 {"t":"pong"}，不叫醒这个对象：一直连着也几乎不花钱。

const INBOX_KEEP = 20;
const GIFTS_MAX = 50;
const PAST_MAX = 1000;                  // 不再列的那些记多少份
const SHUT_KEEP = 10 * 60_000;          // 注销以后，这么久以内什么都不再收
const INBOX_ALIVE = 90_000;             // App 15 秒一次心跳：这么久没有的那条早断了，不算「还有别的设备」
const NUDGES_MIN = 30;                  // 一条连接一分钟最多叫几次
/** 说得出口的只有这几样；state：这台媒体服务器上看到哪儿变了 */
const NUDGE_RE = /^(?:watchlist|progress|playback|preferences|external|servers|shares|gifts|state:[0-9a-f]{8})$/;
const CASTS_MIN = 90;                   // 一条连接一分钟最多转几句：遥控着的隔 3 秒问一次，拖进度、连着按也够
const CASTS = new Set(['play', 'pause', 'resume', 'seek', 'stop', 'ask', 'state']);

/** 一台对另一台说的那一句，只留认得的几样。写得不对的回 null */
function castOf(m) {
  const path = v => (typeof v === 'string' && v && v.length <= 1000 && !/\p{Cc}/u.test(v) ? v : undefined);
  const time = v => (Number.isFinite(v) && v >= 0 && v < 1e6 ? v : undefined);
  if (!CASTS.has(m.do) || (m.do === 'play' && !path(m.path))) return null;
  return { do: m.do, k: whole(m.k, 1e9) ?? undefined, s: whole(m.s, 1e9) ?? undefined, path: path(m.path), series: path(m.series), ep: whole(m.ep, 1e6) ?? undefined,
    at: time(m.at), len: time(m.len), on: is(/^[a-z]{2,12}$/, m.on) ? m.on : undefined };
}

export class WatchInbox {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.invites = [];
    this.gifts = [];
    this.said = new WeakMap();   // 连接 → 这一分钟说过几次（一种话一格）。睡着了就忘掉也不要紧：睡得着说明没在一直说
    try { ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('{"t":"ping"}', '{"t":"pong"}')); } catch {}
    ctx.blockConcurrencyWhile(async () => {
      const v = await ctx.storage.get(['invites', 'gifts', 'shut']);
      this.invites = v.get('invites') || [];
      this.gifts = v.get('gifts') || [];
      this.shut = v.get('shut') || 0;       // 账户注销的时刻
    });
  }

  live() {
    const now = Date.now();
    return this.invites.filter(i => i.expires > now);
  }

  /** 存下列着的，连同不再列的（add：让出位置的、早过期了的、TA 说不要了的）：对方那边还记着 TA，注销时要去拿掉。again：又打开了的不用另记 */
  async file(add, again) {
    const s = this.ctx.storage, had = (await s.get('past')) || [];
    const past = [...add.map(({ owner, sid }) => ({ owner, sid })), ...had.filter(g => g.sid !== again && !add.some(x => x.sid === g.sid))].slice(0, PAST_MAX);
    await Promise.all([s.put({ gifts: this.gifts, ...(past.length ? { past } : {}) }), ...(had.length && !past.length ? [s.delete('past')] : [])]);
  }

  /** 给这条连接看的样子。老版本的 App（不带 x=2）不认得分享：只有 2 小时内的、没结束的 */
  shown(ws, i) {
    if (!i.key || (ws.deserializeAttachment() || {}).full) return i;
    const { key, over, ...card } = i, expires = i.at + JOIN_WINDOW;
    return over || expires <= Date.now() ? null : { ...card, expires };
  }

  async fetch(request) {
    const { pathname: path, searchParams } = new URL(request.url);
    // 注销了的：正在路上的邀请、刚打开的分享都不再收（刚打开的那一份，叫的人去把名字拿掉）
    if (this.shut && path === '/push') return json({ ok: true, online: 0 });
    if (this.shut && path === '/gift') return json({ closed: true });
    if (path === '/push') {
      const card = await request.json();
      this.invites = [card, ...this.live().filter(i => i.code !== card.code)].slice(0, INBOX_KEEP);
      await this.ctx.storage.put('invites', this.invites);
      await this.schedule();
      this.broadcast(ws => ({ t: 'invite', invite: this.shown(ws, card) }));
      return json({ ok: true, online: this.ctx.getWebSockets().length });
    }
    if (path === '/remove') {
      // 房间说的：一起看结束了（over） / 他已经进去了——这条收起来
      const b = await request.json().catch(() => ({}));
      const code = String(b.code || ''), card = this.invites.find(i => i.code === code);
      if (card) {
        const kept = b.over === true && !!card.key;
        this.invites = kept ? this.live().map(i => (i === card ? { ...i, over: true } : i)) : this.live().filter(i => i.code !== code);
        await this.ctx.storage.put('invites', this.invites);
        this.broadcast(ws => ({ t: kept && (ws.deserializeAttachment() || {}).full ? 'over' : 'removed', code }));
      }
      return json({ ok: true });
    }
    if (path === '/gift') {
      const { owner, sid, dev } = await request.json();
      if (!this.gifts.some(g => g.sid === sid)) {
        const all = [{ owner, sid, at: Date.now() }, ...this.gifts];
        this.gifts = all.slice(0, GIFTS_MAX);
        await this.file(all.slice(GIFTS_MAX), sid);
        this.relay(['gifts'], dev);
      }
      return json({ ok: true });
    }
    if (path === '/closing') {
      // 账户注销了。先问（不带 done）打开过的是哪几份，邀请当场清掉，从这一刻起什么都不再收；从对方那边拿掉了的（done）再划掉。
      // 一份不剩：只留注销的时刻，十分钟后也删掉
      const { done } = await request.json(), s = this.ctx.storage, past = (await s.get('past')) || [];
      if (!done) {
        this.invites = [];
        this.shut = Date.now();
        await Promise.all([s.delete('invites'), s.put('shut', this.shut)]);
        return json({ gifts: [...this.gifts, ...past].map(({ owner, sid }) => ({ owner, sid })) });
      }
      const rest = past.filter(g => !done.includes(g.sid));
      this.gifts = this.gifts.filter(g => !done.includes(g.sid));
      const left = this.gifts.length + rest.length;
      if (left) await s.put({ gifts: this.gifts, past: rest });
      else {
        await Promise.all([s.deleteAlarm(), s.deleteAll()]);
        await Promise.all([s.put('shut', this.shut), s.setAlarm(this.shut + SHUT_KEEP)]);
        for (const ws of this.ctx.getWebSockets()) try { ws.close(1000, 'closed'); } catch {}
      }
      return json({ left });
    }
    if (path === '/gifts') {
      // drop：不要了的（left）、对方停止分享了的、早过期了的（past：那一份还在，对方那边还记着 TA）
      const { drop = [], past = [], left, dev } = await request.json(), gone = this.gifts.filter(g => drop.includes(g.sid));
      if (gone.length) {
        this.gifts = this.gifts.filter(g => !gone.includes(g));
        await this.file(gone.filter(g => left || past.includes(g.sid)));
        // left：人自己说不要了的
        if (left) this.relay(['gifts'], dev);
      }
      return json({ gifts: this.gifts, gone });
    }
    if (path === '/nudge') {
      const { what, dev } = await request.json();
      this.relay(what, dev);
      return json({ ok: true });
    }
    if (path === '/ws') {
      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      this.ctx.acceptWebSocket(server);
      const dev = searchParams.get('n') === '1' ? deviceID(searchParams.get('d')) : '', name = dev && word(searchParams.get('m'), 40), e = searchParams.get('e');
      server.serializeAttachment({ full: searchParams.get('x') === '2', ...(dev ? { dev, at: Date.now() } : {}), ...(name ? { name, ...(is(/^[0-9a-f]{16}$/, e) ? { e } : {}) } : {}) });
      server.send(JSON.stringify({ t: 'invites', list: this.live().map(i => this.shown(server, i)).filter(Boolean) }));
      if (dev) this.peers();
      return new Response(null, { status: 101, webSocket: client });
    }
    return json({ error: 'not_found' }, 404);
  }

  async webSocketMessage(ws, raw) {
    let msg;
    const size = raw.byteLength ?? raw.length;
    if (size > 3000) return;
    try { msg = JSON.parse(typeof raw === 'string' ? raw : new TextDecoder().decode(raw)); } catch { return; }
    if (!msg || typeof msg !== 'object') return;
    if (msg.t === 'cast') return this.cast(ws, msg);
    if (size > 1000) return;
    if (msg.t === 'changed') return this.changed(ws, msg.what);
    if (msg.t === 'dismiss' && typeof msg.code === 'string') {
      const card = this.invites.find(i => i.code === msg.code);
      const before = this.invites.length;
      this.invites = this.live().filter(i => i.code !== msg.code);
      if (this.invites.length !== before) await this.ctx.storage.put('invites', this.invites);
      this.broadcast(() => ({ t: 'removed', code: msg.code }));
      // 「×」（这次来不了）：告诉房间，邀请的人那边不再一直显示「等待加入」
      if (msg.declined === true && card && card.to && card.to.id && CODE_RE.test(msg.code)) {
        try { await stub(this.env, msg.code).fetch('https://room/declined', { method: 'POST', body: JSON.stringify({ uid: card.to.id }) }); } catch {}
      }
    }
  }

  async webSocketClose(ws, code) {
    try { ws.close(code === 1005 ? 1000 : code, 'closed'); } catch {}
    if ((ws.deserializeAttachment() || {}).dev) this.peers(ws);
  }

  async webSocketError(ws) {
    try { ws.close(1011, 'error'); } catch {}
    if ((ws.deserializeAttachment() || {}).dev) this.peers(ws);
  }

  /** 认得 changed 的那几条连接，各是哪台设备，后连上的在后。早断了、只是还没关的不算 */
  near(gone) {
    const now = Date.now(), out = [];
    for (const ws of this.ctx.getWebSockets()) {
      const { dev, at, name, e } = ws.deserializeAttachment() || {};
      if (!dev || ws === gone || ws.readyState > 1) continue;
      const heard = this.ctx.getWebSocketAutoResponseTimestamp(ws);
      if (now - Math.max(at, heard ? heard.getTime() : 0) < INBOX_ALIVE) out.push({ ws, dev, at, name, e });
    }
    return out.sort((a, b) => a.at - b.at);
  }

  /** 告诉每台设备还有几台别的连着；叫得动的（带了名字的）再说是哪几台 */
  peers(gone) {
    const all = this.near(gone);
    for (const { ws, dev, name } of all) {
      const rest = all.filter(x => x.dev !== dev), n = new Set(rest.map(x => x.dev)).size;
      // 同一台重连、断的那条还没关：只列一次，用后来的那条
      const list = name && [...new Map(rest.filter(x => x.name).map(x => [x.dev, { id: x.dev, name: x.name, e: x.e }])).values()].slice(0, 20);
      try { ws.send(JSON.stringify({ t: 'peers', n, ...(list ? { list } : {}) })); } catch {}
    }
  }

  /** 这条连接这一分钟里，这种话说得太多了没有 */
  much(ws, kind, max) {
    const now = Date.now(), all = this.said.get(ws) || {}, one = all[kind] && now - all[kind].at < 60_000 ? all[kind] : { at: now, times: 0 };
    this.said.set(ws, { ...all, [kind]: one });
    return ++one.times > max;
  }

  /** 一台叫另一台放片、当它的遥控器：转一句，不存、不写日志 */
  cast(ws, msg) {
    const me = ws.deserializeAttachment() || {}, to = deviceID(msg.to), say = castOf(msg);
    if (!me.name || !to || to === me.dev || !say || this.much(ws, 'cast', CASTS_MIN)) return;
    const there = this.near().filter(x => x.dev === to && x.name), line = JSON.stringify({ t: 'cast', from: me.dev, ...say });
    for (const x of there) try { x.ws.send(line); } catch {}
    // 那台不在了（关了 App、断了网）：马上说，不让人干等
    if (!there.length && say.do !== 'state') try { ws.send(JSON.stringify({ t: 'cast', from: to, do: 'gone', k: say.k })); } catch {}
  }

  /** 叫一声别的设备。dev：是哪台改的，不叫它自己 */
  relay(what, dev) {
    const to = this.near().filter(x => x.dev !== dev);
    for (const { ws } of to) try { ws.send(JSON.stringify({ t: 'changed', what })); } catch {}
    return to.length;
  }

  changed(ws, what) {
    const { dev } = ws.deserializeAttachment() || {};
    if (!dev || !Array.isArray(what) || what.length > 20) return;
    const list = [...new Set(what.filter(x => is(NUDGE_RE, x)))].slice(0, 12);
    if (!list.length || this.much(ws, 'changed', NUDGES_MIN)) return;
    // 别的都走了：告诉它，别再发了
    if (!this.relay(list, dev)) try { ws.send('{"t":"peers","n":0}'); } catch {}
  }

  async schedule() {
    const next = Math.min(...this.live().map(i => i.expires));
    if (Number.isFinite(next)) await this.ctx.storage.setAlarm(next + 1000);
  }

  async alarm() {
    // 注销过的，到时候连这个记号也不留
    if (this.shut && !this.gifts.length && Date.now() >= this.shut + SHUT_KEEP) {
      this.shut = 0;
      await this.ctx.storage.deleteAll();
      return;
    }
    this.invites = this.live();
    if (this.invites.length) {
      await this.ctx.storage.put('invites', this.invites);
      await this.schedule();
    } else {
      await this.ctx.storage.delete('invites');
    }
  }

  broadcast(what) {
    for (const ws of this.ctx.getWebSockets()) {
      try { ws.send(JSON.stringify(what(ws))); } catch {}
    }
  }
}

// MARK: Cuven 云端：外接服务器（用户自己的 Emby / Jellyfin / WebDAV）的保管、监控、遥测，和分享、快速添加
//
// 用户要求：「允许后台监控 用户的emby和其他第三方服务器」「允许用户授权第三方服务器遥测和同步数据到Cuven云端储存」
// 「允许用户分享emby库凭证和一起看的影片地址给Cuven后台」——只给 Cuven 后台，不给一起看的其他人；「一键同意」，关掉就全删。
// 「由分享人自行决定是否撤回分享令牌，令牌永久保存在Cuven云供用户分发，默认分享的一起看令牌为5天有效期允许用户调整期限5天/7天/30天/永久」（见最后的「分享」）
//
//   PUT    /v1/servers                 记下同意 { consent: { version: 1 | 2, at, withdrawn? } }（关掉过的：withdrawn 要带对最后一次关掉的时刻；快速添加要第 2 版）
//   GET    /v1/servers[?secrets=1]     名单、状态、新加入的（secrets：换设备恢复，带地址和口令，不带令牌，一天 10 次）
//   DELETE /v1/servers                 关掉：全部删掉，只留关掉的时刻
//   PUT    /v1/servers/:id             一台（整条盖掉）
//   DELETE /v1/servers/:id?at=         移除一台，留墓碑（编号 → 时刻）
//                                      （改名单、分享的几个请求带 X-Watch-Device：叫别的设备来拿时不叫它自己）
//   POST   /v1/servers/events          遥测（最多 50 条）
//   GET    /v1/admin/servers[/:账户]    后台界面用（X-Watch-Admin-Key）：只有种类、版本、状态、错误码
//   DELETE /v1/admin/servers/:账户      这个账户注销了：和 TA 自己关掉一样，全部删掉；收件箱清空，别人的分享里不再写着 TA 打开过。
//                                      503 是还有没说成的，隔一会儿再叫一次
//   POST   /v1/shares                  分享一部（一季）{ share: { consent: 1, server, film, items }, days } → { share }。同一部还有效的接着用那一份，
//                                      只补新的几集。409 login_needed：App 另外登录一次，带上令牌（server.token）再来；没有 film 的只换令牌
//   GET    /v1/shares                  我分享的（带链接、有效期、谁打开过）
//   PUT    /v1/shares/:id              改有效期 { days: 5 | 7 | 30 | 0 }（0 是永久；从现在算起，过期了的又能看）
//   DELETE /v1/shares/:id              停止分享：链接、手里的票马上都没用了
//   GET    /v1/share?key=[&d=设备]      打开别人分享的：影片、清单、这台设备的票。不带 key 是全部收到过的
//   DELETE /v1/share/:id               收到的，不要了
//   GET    /v1/share/film/:n[/subs/:k] 影片、字幕（X-Watch-Token：票）
//   POST   /v1/pool/find               快速添加（见最后）：这台服务器有没有人交过 { server: { kind, base, serverId } } → { found }
//   POST   /v1/pool/open               拉下来 { server: { kind, base, serverId, userId, token } | { id } } → { libraries: [{ id, name, type, at?, list? }] }
//   GET    /v1/pool/:id                池里有什么（:id 是保管着的那台）→ { libraries: { <库>: { at, n, top } } }
//   PUT    /v1/pool/:id                交上来 { libraries: [{ id, end, list }] } → 同上
//
// 存的都用 AES-256-GCM 加密；钥匙从机密 VAULT_KEY 按账户派生。没有这个机密：这几条接口回 503，别的照常。
// 服务器的地址、名字、用户、令牌、它自己的编号（serverId）不写日志、不进错误、不发给收到分享的人。
// 发过去的只有 App 用的那 8 位（拿它自己的编号算的散列）：收到的人在同一台上也有账户的，App 靠它认出来。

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
const SPARE_LINES = 3;                  // 主要的那条连不上时，最多再问几条别的
const CHECK_BLOCKED = 24 * 3600_000;    // 被拦的
const CHECKS_DAY = 160;                 // 一个账户一天最多查几回
const IDLE_MAX = 30 * 86400_000;        // 这么久没有 App 来过：停下
const NO_KEY_WAIT = 3600_000;           // 机密不见了：一小时看一次，不一直醒着
const OWED_RETRY = [60_000, 5 * 60_000, 30 * 60_000, 3600_000];     // 关掉时没说成的（删合计里的那一行），隔多久再说
const SAY_TIMEOUT = 10_000;
const SMALL_TIMEOUT = 10_000;
const HOPS_MAX = 5;                     // 跳转最多跟几次
const TERMS = [5, 7, 30, 0];            // 分享的有效期（天）：默认第一个；0 是永久
const TERM_DAY = 86400_000;
const SHARES_MAX = 100;                 // 一个账户最多几份
const SHARES_DAY = 60;                  // 一天分享几回（验不过的也算：不能拿来到处试地址）
const GUESTS_MAX = 50;                  // 一份最多几个账户打开
const GUESTS_TELL = 200;                // 停止、改有效期时，最多去跟几个打开过的账户说
const LENT_KEEP = 20;                   // 一次一起看里换过的，最多记几份
const ROOMS_ACCOUNT = 4;                // 一份正在哪几个房间里放：每个账户只记最近几个，谁也挤不掉别人的
const ROOMS_KEEP = 100;                 // …一共记几个
const ROOMS_TELL = 400;                 // 停的时候最多去跟几个房间说（关掉云端是所有的份一起）：一次能往外问的有限，还要登出
const LOGIN_TRUST = 10 * 60_000;        // 刚验过的登录，这么久以内不再验
const TICKET_MAX = 12 * 3600_000;       // 一张票用多久（到了再换一张）
const GIFT_CARD = 30 * 86400_000;       // 带着分享的邀请最多留多久
const OVER_KEEP = 30 * 86400_000;       // 过期这么久的，收到的人那边不再问
const CLOSE_MAX = 400;                  // 一个账户注销，一次最多去跟几份分享说
const CLOSE_TIME = 5000;                // …最多说多久（账户服务等 8 秒）
const FILM_ITEMS = 200;                 // 一次交几条
const ITEMS_KEEP = 400;                 // 一份里最多几条、多少字节（一季一季地补）：先丢最早交的
const ITEMS_TEXT = 300_000;
const SHARES_TEXT = 8e6;                // 一个账户的合起来多少字节：列名单、停止、关掉都要一起读进内存
const FILM_SUBS = 60;
const FILM_FLOWS = 6;                   // 一台设备同时几条
const FILM_ACCOUNT_FLOWS = 12;          // 一个账户（同一个人分享的几份合着算）
const FILM_SHARE_FLOWS = 24;            // 一份
const FILM_REQS = 100_000;              // 一个账户一天在一份里最多要几次
const FILM_BYTES = 250e9;               // …最多多少（一部 4K 原盘约 100 GB）
const FILM_SHARE_BYTES = 800e9;         // 一份一天最多转发多少
const FILM_OWNER_BYTES = 2.4e12;        // 一个人分享出去的，一天一共最多多少
const FILM_CHECK = 15_000;              // 转发着的，多久报一次用量（停止分享了就掐断）
const FILM_CHECK_BYTES = 64e6;
const FILM_STALE = 45_000;              // 这么久没报成：不知道是不是停了，也掐断
const FLOW_DEAD = 50_000;               // 这么久没听见它报：当它早断了
const FILM_IDLE = 60_000;               // 对方服务器这么久不出声：断开
const FILM_SITES = 40;                  // 一份一天最多跟着跳到几家别的网站（网盘的直链）：不能拿来到处取东西
const SUBS_MAX = 12 * 1024 * 1024;
const POOL_BODY = 200 * 1024;           // 快速添加：交上来的请求体
const POOL_GIVE = 40;                   // 一次最多交几个库
const POOL_ITEMS = 300;                 // 一个库最多几条
const POOL_LIBS = 60;                   // 一池最多几个库
const POOL_OPENS_DAY = 40;              // 一个账户一天拉几次、交几次（验不过的也算：不能拿来到处试地址）
const POOL_PUTS_DAY = 100;
const POOL_LOOKS_DAY = 100;             // 只看池里有什么、要去问服务器的（12 小时以内验过的不用问，不算）
const POOL_TRUST = 12 * 3600_000;       // 验过的人，这么久以内交东西不再验
const POOL_KEEP = 60 * 86400_000;       // 一个库这么久没人再交过：删掉
const POOL_GONE = 3600_000;             // 走了的人的代号再记这么久：还在路上的那一次不收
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

/** 收 JSON：64 KB 以内（max：另有说法的）、不太深、东西不太多 */
async function readJSON(request, max = BODY_MAX) {
  const raw = await readLimited(request, max);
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

/** 存的样子：第 1 个字节是版本（1），12 字节随机数，后面是密文。what 是「用途 | 账户 | 编号」：挪到别处就解不开。
 *  value 是一段字节的照原样封，解的时候 raw 写 true */
async function seal(env, owner, what, value) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const c = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: utf8(what) }, await sealKey(env, owner), value instanceof Uint8Array ? value : utf8(JSON.stringify(value))));
  const out = new Uint8Array(13 + c.length);
  out[0] = 1; out.set(iv, 1); out.set(c, 13);
  return out;
}

/** 解不开（换了钥匙、坏了、不认得的版本）当没有 */
async function unseal(env, owner, what, blob, raw = false) {
  try {
    if (!blob || blob[0] !== 1) return null;
    const p = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: blob.slice(1, 13), additionalData: utf8(what) }, await sealKey(env, owner), blob.slice(13));
    return raw ? new Uint8Array(p) : JSON.parse(new TextDecoder().decode(p));
  } catch { return null; }
}

/** 封成一段字，放在链接、请求头里：只有这里写得出、解得开。不用另外存 */
const pack = async (env, what, value) => b64url(await seal(env, what, what, value));
async function unpack(env, what, text) {
  let raw;
  try { raw = Uint8Array.from(atob(text.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0)); } catch { return null; }
  return await unseal(env, what, what, raw);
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

const alike = (a, b) => JSON.stringify(a) === JSON.stringify(b);

/** App 的 ExternalPath.hash，一字不差：名单里不写地址，拿它说是哪一条线路 */
function mark(text) {
  const cap = (1n << 64n) - 1n;
  let h = 0xcbf29ce484222325n;
  for (const b of utf8(text.normalize('NFC'))) h = ((h ^ BigInt(b)) * 0x100000001b3n) & cap;
  h ^= h >> 33n; h = (h * 0xff51afd7ed558ccdn) & cap;
  h ^= h >> 33n; h = (h * 0xc4ceb9fe1a85ec53n) & cap;
  h ^= h >> 33n;
  return h.toString(16).padStart(16, '0');
}

/** 给 App 看的状态：存的是第几条线路，给出去的是那条地址的散列 */
function shownStatus({ line, ...status }, rec) {
  const l = line == null ? null : (rec.lines || [])[line];
  return l ? { ...status, line: mark(l.base) } : status;
}

/** 问一声保管那边（内部） */
async function toVault(env, uid, op, data = {}) {
  const r = await vault(env, uid).fetch('https://vault/' + op, { method: 'POST', body: JSON.stringify({ ...data, uid }) });
  return r;
}

async function servers(env, request, url, tail) {
  const method = request.method;
  const missing = () => json({ error: 'not_found', message: '没有这个接口' }, 404);
  const { id: uid } = await whoami(env, request), dev = deviceID(request.headers.get('X-Watch-Device'));
  // 关掉（全部删掉）不用钥匙：机密没了也删得掉
  if (!tail && method === 'DELETE') return await toVault(env, uid, 'withdraw');
  needCloud(env);
  if (!tail) {
    if (method === 'GET') return await toVault(env, uid, 'list', { secrets: url.searchParams.get('secrets') === '1' });
    if (method !== 'PUT') return missing();
    const c = (await readJSON(request)).consent;
    const at = c && whole(c.at, 1e14);
    if (!c || (c.version !== 1 && c.version !== 2) || !at) throw new HttpError(400, 'bad_consent', '缺少同意的记录');
    return await toVault(env, uid, 'consent', { version: c.version, at, withdrawn: whole(c.withdrawn, 1e14) });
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
  if (method === 'PUT') {
    // proved：App 刚拿这个令牌问过，服务器认
    const b = await readJSON(request);
    return await toVault(env, uid, 'put', { id: tail, server: cleanServer(b), proved: b.proved === true, dev });
  }
  if (method === 'DELETE') {
    const at = Number(url.searchParams.get('at'));
    return await toVault(env, uid, 'remove', { id: tail, at: whole(at, 1e14) || Date.now(), dev });
  }
  return missing();
}

/** 账户注销了：保管着的全部删掉，收件箱清空，TA 打开过的别人的分享里把名字、用量、在哪个房间放过都拿掉。
 *  没说完、有没说成的回 503：账户服务隔一小时再叫一次。说完一批就划掉一批，下次从剩下的接着来 */
async function closed(env, uid) {
  const r = await toVault(env, uid, 'withdraw'), from = Date.now();
  if (!r.ok) return r;
  const box = async b => (await inbox(env, uid).fetch('https://inbox/closing', { method: 'POST', body: JSON.stringify(b) })).json();
  const { gifts } = await box({});
  // 别人的分享都是封着的：机密不在的时候解不开，不能当成已经拿掉了
  if (gifts.length) needCloud(env);
  let left = gifts.length;
  for (let i = 0; i < gifts.length && i < CLOSE_MAX && Date.now() - from < CLOSE_TIME; i += 20) {
    const some = gifts.slice(i, i + 20), told = await Promise.all(some.map(g => toVault(env, g.owner, 'share-leave', { sid: g.sid, who: uid, closed: true }).then(x => x.ok, () => false)));
    left = (await box({ done: some.filter((_, k) => told[k]).map(g => g.sid) })).left;
  }
  if (!gifts.length) left = (await box({ done: [] })).left;
  if (left) throw new HttpError(503, 'busy', '还有没清完的，请稍后再试');
  return r;
}

async function adminServers(env, request, uid) {
  const gone = uid && request.method === 'DELETE';
  if (!(await adminOK(env, request)) || (request.method !== 'GET' && !gone) || !env.VAULT) return json({ error: 'not_found', message: '没有这个接口' }, 404);
  if (gone) return await closed(env, uid);
  if (uid) return await toVault(env, uid, 'admin');
  return await env.SERVERS.get(env.SERVERS.idFromName('servers')).fetch('https://servers/view');
}

// MARK: 保管（Durable Object，每个账户一个）
//
// 存的：consent、withdrawn、uid、seen（App 最后来的时候）、removed（墓碑）、quota（今天用了几次）、events（最近 200 条遥测），
// 每台一条 s:（全部内容，加密）、n:（新加入的，加密）、m:（种类、版本、状态、下次什么时候查；没有地址和名字）。
// 分享（见最后）：每份一条 h:（影片、清单、谁打开过，加密）、u:（今天用了多少），每台服务器一条 k:（另外登录的那个令牌，加密）。
// 快速添加（见最后）：每台一条 p:（验过的：看得见哪几个库，加密），pools（哪台往哪个池交过、在那里用哪个代号：两串看不出是谁、是哪台的字）。
// 关掉以后只剩 withdrawn（关掉的时刻）、当天的次数（过了今天就删），和没说成的 owed（合计里那一行、池里交过的还没删；说成了就删）。

export class ServerVault {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.line = Promise.resolve();
    this.quota = null;
    this.opened = new Map();   // 解开了的分享、登录
    this.gen = 0;              // 分享、登录改过几次（见 peek）
    this.usage = new Map();    // 编号 → 今天用了多少
    this.flows = new Map();    // 正在转的
    this.shut = false;         // 正在全部删掉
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
      // 取影片的不排队：前面可能有一件在等网络
      return await (op.startsWith('film') ? this.film(op, b) : this.lock(() => this.act(op, b)));
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.code, message: e.message, ...e.extra }, e.status);
      throw e;
    }
  }

  /** 今天用了几次；过了一天从头数 */
  async counts() {
    const q = this.quota || (await this.ctx.storage.get('quota')), today = day(Date.now());
    this.quota = this.quota || q;
    return this.quota = this.quota && this.quota.day === today ? this.quota : { day: today };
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

  /** 同意过没有。least：同意到第几版才算；false 是没同意过也行 */
  async need(least = 1) {
    const v = await this.ctx.storage.get(['consent', 'withdrawn', 'seen']);
    if (least && !(v.get('consent')?.version >= least)) {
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
        // 同意过第 2 版的，别的设备上旧的 App 再交一次第 1 版来：不退回去
        await s.put({ uid, consent: { version: Math.max(b.version, consent ? consent.version : 0), at: Math.max(Math.min(b.at, now), (withdrawn || 0) + 1, consent ? consent.at : 0) }, seen: now });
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
        const moved = !was || was.base !== rec.base || was.token !== rec.token || old.lan !== lan || (old.bad && b.proved);
        // 换过线路的名单：上次通的是第几条不作数了
        const status = old && { ...old.status, ...(was && alike(was.lines, rec.lines) ? {} : { line: undefined }) };
        const m = { kind: rec.kind, version: rec.version || (old && old.version) || null, updated: rec.updated, lan, rev: crypto.randomUUID(),
          status: lan ? { state: 'lan', since: old && old.lan ? old.status.since : now, checked: 0 } : old && !old.lan ? status : { state: 'unknown', since: now, checked: 0 },
          tries: moved ? 0 : old.tries || 0, bad: moved ? false : !!old.bad, turn: (old && old.turn) || 0,
          next: lan ? 0 : !moved ? old.next : Math.max(now + CHECK_SOON, old && old.status.checked ? old.status.checked + CHECK_GAP : 0) };
        const blob = await seal(this.env, uid, `server|${uid}|${id}`, rec);
        if (removed[id]) { delete removed[id]; await s.put('removed', removed); }
        // 换成了另一台：以前那台的片名不留
        if (was && was.serverId !== rec.serverId) await s.delete('n:' + id);
        // 换了地址、换成了另一台：以前那个池里交过的删掉。验过的结果只认这一条没改过
        const other = !was || was.kind !== rec.kind || was.base !== rec.base || was.serverId !== rec.serverId;
        await s.delete('p:' + id);
        const owes = await this.leave(uid, other ? [id] : [], { ['s:' + id]: blob, ['m:' + id]: m, uid });
        await this.visit(seen);
        if (owes) await this.settle();
        await this.schedule();
        await this.report(uid);
        // 令牌、版本是各台设备自己的：只换了它们，别的设备不用来拿
        const shared = r => ({ ...r, token: 0, userId: 0, version: 0, added: 0, updated: 0 });
        if (!was || !alike(shared(was), shared(rec))) this.say(uid, ['servers'], b.dev);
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
        await s.delete(['s:' + id, 'm:' + id, 'n:' + id, 'p:' + id]);
        const owes = await this.leave(uid, [id], { removed: Object.fromEntries(keep) });
        await this.stop(uid, (await this.shares(uid)).filter(h => h.server === id), [id]);
        const events = (await s.get('events')) || [], left = events.filter(e => e.server !== id);
        if (left.length !== events.length) await s.put('events', left);
        await this.visit(seen);
        if (owes) await this.settle();
        await this.schedule();
        await this.report(uid);
        this.say(uid, ['servers'], b.dev);
        return json({ ok: true });
      }
      case 'list': {
        const { consent, withdrawn, seen } = await this.need(false);
        if (consent) await this.visit(seen);
        if (b.secrets && consent && !(await this.spend('secrets', SECRETS_DAY))) throw slow();
        const out = [], broken = consent ? await this.broken(uid) : [];
        for (const [id, m] of consent ? await this.metas() : []) {
          const rec = await unseal(this.env, uid, `server|${uid}|${id}`, await s.get('s:' + id));
          if (!rec) continue;
          const news = (await unseal(this.env, uid, `news|${uid}|${id}`, await s.get('n:' + id))) || [];
          const { token, ...full } = rec;
          // relogin：分享用的那个登录，服务器不认了，要 App 重新登录一次
          out.push({ ...(b.secrets ? full : {}), id, kind: m.kind, name: rec.name, updated: m.updated, status: shownStatus(m.status, rec), news, ...(broken.includes(id) ? { relogin: true } : {}) });
        }
        return json({ consent, withdrawn: consent ? null : withdrawn, servers: out, removed: consent ? (await s.get('removed')) || {} : {} });
      }
      case 'withdraw': {
        const { consent, withdrawn } = await this.need(false);
        const at = consent || !withdrawn ? Math.max(now, consent ? consent.at + 1 : 0) : withdrawn;
        if (consent || !withdrawn) {
          const list = await this.shares(uid), logins = await this.logins(uid);
          // 从这一刻起，转着影片的也什么都不再写
          this.shut = true;
          try {
            const all = await s.list(), q = this.quota || all.get('quota'), pools = [...(all.get('owed')?.pools || []), ...Object.values(all.get('pools') || {})];
            // 次数留到今天过完（只有数字）：关掉再打开不清零
            this.quota = q && q.day === day(now) ? Object.fromEntries(Object.entries(q).filter(([, n]) => typeof n === 'number')) : null;
            this.told = null;
            // 删旧的、写新的一起交：半路断了也不会只做一半。从这一刻起什么都不剩了，后面的说不成也有闹钟接着说
            await Promise.all([...this.wipe([...all.keys()]), s.put({ withdrawn: at, owed: { uid, pools, tries: 0, next: now }, ...(this.quota ? { quota: this.quota } : {}) }), s.setAlarm(now + OWED_RETRY[0])]);
          } finally { this.shut = false; }
          this.farewell(logins, list);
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
      case 'share-ready': {
        // 分享之前：有没有现成的登录。没有的（App 也没带新的来）请它另外登录一次，这不算次数；别的都算，不用再验的也算。
        // 存着的令牌只给登录时的那台：地址、编号、用户有一样不同的，当没有
        const mark = await this.mark(b.server), k = await this.peek(uid, 'k:' + b.server);
        const login = k && !k.dead && k.userId === b.userId && k.base === b.base && k.serverId === b.serverId ? k : null;
        if (!login && !b.fresh) throw new HttpError(409, 'login_needed', '需要重新登录此服务器');
        if (!(await this.spend('shares', SHARES_DAY))) throw slow();
        return json({ login, mark });
      }
      case 'share-put': {
        if (b.mark !== await this.mark(b.server.id)) throw gone();
        const { token, base, kind, id, userId, serverId } = b.server, old = await this.peek(uid, 'k:' + id);
        // 验的是存着的那个，这当中登出了、换了新的：不写回去
        if (!b.fresh && (!old || old.token !== token)) throw new HttpError(409, 'login_needed', '需要重新登录此服务器');
        // 只换登录的：那台一份分享都没有了，留着没人用
        if (!b.film && !(await this.shares(uid)).some(h => h.server === id)) throw gone();
        const set = { ['k:' + id]: { kind, base, serverId, userId, token, checked: b.checked } };
        let h = null, drop = [];
        if (b.film) {
          const all = await this.shares(uid), was = all.find(x => x.film.path === b.film.path), live = was && !over(was, now) ? was : null;
          // 过期了的那一份换成新的：以前发出去的链接不会跟着又能看（想让它又能看，改有效期）
          if (was && !live) drop.push(was);
          const until = b.days ? now + b.days * TERM_DAY : null, longer = live && (live.expires == null || (until != null && live.expires >= until));
          // 同一条（路径一样）照新的，编号不变；新交的排到最后，太多了先丢最早交的
          const items = new Map((live ? live.items : []).map(i => [i.path, i]));
          let next = live ? live.next : 0;
          for (const i of b.items) {
            const same = items.get(i.path);
            items.delete(i.path);
            items.set(i.path, { ...i, n: same ? same.n : next++ });
          }
          const bytes = v => utf8(JSON.stringify(v)).length, sizes = [...items.values()].map(i => [i, bytes(i)]);
          let size = sizes.reduce((n, x) => n + x[1], bytes(b.film));
          while (sizes.length > ITEMS_KEEP || (size > ITEMS_TEXT && sizes.length > b.items.length)) size -= sizes.shift()[1];
          // 放不下了：过期的让出位置，最早过期的先让
          const rest = all.filter(x => x !== was), late = rest.filter(x => over(x, now)).sort((x, y) => x.expires - y.expires);
          const full = () => (!was && rest.length >= SHARES_MAX ? `最多分享 ${SHARES_MAX} 部` : rest.reduce((n, x) => n + x.size, size) > SHARES_TEXT ? '分享的内容太多了，请先停止分享几部' : null);
          for (let why; (why = full());) {
            if (!late.length) throw new HttpError(409, 'too_many', why);
            drop.push(late[0]);
            rest.splice(rest.indexOf(late.shift()), 1);
          }
          h = { sid: live ? live.sid : b64url(crypto.getRandomValues(new Uint8Array(12))), server: id, kind, by: b.by, film: b.film, items: sizes.map(x => x[0]), size, next,
            created: live ? live.created : now, days: longer ? live.days : b.days, expires: longer ? live.expires : until, guests: live ? live.guests : {}, rooms: live ? live.rooms : [] };
          set['h:' + h.sid] = h;
        }
        await this.keep(uid, set, drop.flatMap(x => ['h:' + x.sid, 'u:' + x.sid]));
        if (old && old.token !== token) this.farewell([old], []);
        // 让出位置的是别的服务器的：那台可能一份分享都没有了
        if (drop.some(x => x.server !== id)) await this.stop(uid, []);
        if (h) this.say(uid, ['shares'], b.dev);
        return json({ ok: true, ...(h ? { share: await this.mine(uid, h) } : {}) });
      }
      case 'shares': {
        const { consent, withdrawn } = await this.need(false), list = consent ? await this.shares(uid) : [];
        return json({ consent, withdrawn: consent ? null : withdrawn, shares: await Promise.all(list.sort((x, y) => y.created - x.created).map(h => this.mine(uid, h))) });
      }
      case 'share-days': {
        await this.need();
        const h = await this.peek(uid, 'h:' + b.sid);
        if (!h) throw gone();
        if (!(await this.spend('writes', WRITES_DAY))) throw slow();
        const next = { ...h, days: b.days, expires: b.days ? now + b.days * TERM_DAY : null };
        await this.keep(uid, { ['h:' + h.sid]: next });
        this.say(uid, ['shares'], b.dev);
        this.sayGuests([h]);
        return json({ ok: true, share: await this.mine(uid, next) });
      }
      case 'share-drop': {
        const h = await this.peek(uid, 'h:' + b.sid);
        if (h) { await this.stop(uid, [h]); this.say(uid, ['shares'], b.dev); }
        else await Promise.all(this.wipe(['h:' + b.sid, 'u:' + b.sid]));       // 解不开了的也删得掉
        return json({ ok: true });
      }
      case 'share-public': {
        const h = await this.peek(uid, 'h:' + b.sid);
        return json(!h || over(h, now) ? { ended: true } : { host: h.by.name, title: h.film.title, poster: h.film.poster || null, until: h.expires });
      }
      case 'share-has': {
        const h = await this.live(uid, b.sid);
        return json({ ok: true }, h.items.some(i => i.path === b.path) ? 200 : 404);
      }
      case 'share-open': {
        // 有人打开：记下是谁（分享的人看得到，影片只给记着的人）
        const h = await this.live(uid, b.sid, b.again), { id, name } = b.who, known = own(h.guests, id);
        if (b.path && !h.items.some(i => i.path === b.path)) throw invalid();
        if (id !== uid && (!known || h.guests[id].name !== name)) {
          if (!known && Object.keys(h.guests).length >= GUESTS_MAX) throw new HttpError(403, 'share_full', '打开这个分享的人太多了');
          await this.keep(uid, { ['h:' + h.sid]: { ...h, guests: { ...h.guests, [id]: { name, at: known ? h.guests[id].at : now } } } });
        }
        return json({ own: id === uid, fresh: id !== uid && !known, share: { id: h.sid, server: h.server, kind: h.kind, by: h.by, film: h.film, items: h.items.map(listed), days: h.days, expires: h.expires } });
      }
      case 'share-leave': {
        // closed：TA 注销了，在哪个房间里放过、用了多少也不留（不管名字还在不在）。自己说不要了的照记：退出去再打开，用量不能从头算
        const h = await this.peek(uid, 'h:' + b.sid), rooms = h && b.closed ? h.rooms.filter(r => r.who !== b.who) : h && h.rooms;
        if (h && (own(h.guests, b.who) || rooms.length !== h.rooms.length)) {
          const { [b.who]: left, ...guests } = h.guests;
          await this.keep(uid, { ['h:' + h.sid]: { ...h, guests, rooms } });
        }
        if (h && b.closed) await this.unuse(b.sid, b.who);
        return json({ ok: true });
      }
      case 'share-room': {
        // 正在哪个房间里放：停止分享时去说一声。就在这当中注销了的，不再写
        const h = await this.live(uid, b.sid);
        if (b.who !== uid && !own(h.guests, b.who)) throw gone();
        const all = [...h.rooms.filter(r => r.code !== b.code && now - r.at < MAX_AGE), { code: b.code, at: now, who: b.who }];
        const rooms = all.filter((r, i) => all.slice(i).filter(x => x.who === r.who).length <= ROOMS_ACCOUNT).slice(-ROOMS_KEEP);
        await this.keep(uid, { ['h:' + h.sid]: { ...h, rooms } });
        return json({ ok: true });
      }
      case 'pool-login': {
        // 快速添加：同意到第 2 版了没有、今天还有没有次数。有编号的，给出存着的登录和 12 小时以内验过的结果（看得见哪几个库）；没有的是 App 自己带着登录来
        await this.need(2);
        const out = {};
        if (b.id) {
          const m = await s.get('m:' + b.id), rec = m && await unseal(this.env, uid, `server|${uid}|${b.id}`, await s.get('s:' + b.id));
          if (!rec) throw poolNo('bad_pool');
          // 只在家里连得上的不去问；服务器已经不认的令牌也不再拿去问，等 App 交新的来
          if (m.lan || m.bad) throw poolNo(m.lan ? 'pool_unreachable' : 'pool_refused');
          const seen = await unseal(this.env, uid, `views|${uid}|${b.id}`, await s.get('p:' + b.id));
          const { kind, base, serverId, userId, token } = rec;
          Object.assign(out, { server: { kind, base, serverId, userId, token }, rev: m.rev, views: seen && seen.rev === m.rev && now - seen.at < POOL_TRUST ? seen.views : null });
        }
        const most = { opens: POOL_OPENS_DAY, puts: POOL_PUTS_DAY, looks: out.views ? 0 : POOL_LOOKS_DAY }[b.count];
        if (most && !(await this.spend(b.count, most))) throw slow();
        return json(out);
      }
      case 'pool-keep': {
        // 验过了：记下看得见哪几个库。要交东西的（pool）先记下往哪个池交、在那里用哪个代号，再去交——关掉时才知道去哪儿删。
        // 验着的这会儿移除了、改过、关掉了的，不算
        await this.need(2);
        const m = await s.get('m:' + b.id), pools = (await s.get('pools')) || {};
        if (!m || m.rev !== b.rev) throw poolNo('bad_pool');
        const p = b.pool ? pools[b.id] || { pool: b.pool, who: b64url(crypto.getRandomValues(new Uint8Array(12))) } : null;
        await s.put({ ...(b.views ? { ['p:' + b.id]: await seal(this.env, uid, `views|${uid}|${b.id}`, { rev: b.rev, at: now, views: b.views }) } : {}), ...(p ? { pools: { ...pools, [b.id]: p } } : {}) });
        return json(p || {});
      }
      default:
        return json({ error: 'not_found' }, 404);
    }
  }

  // MARK: 关掉以后

  /** 关掉、移除、换地址时欠着的：合计里那一行删掉（又同意了的，换成现在的），池里交过的删掉。没说成的记着，隔一会儿再说，说成为止 */
  async settle() {
    const s = this.ctx.storage, owed = await s.get('owed');
    if (!owed) return;
    const [told, ...gone] = await Promise.all([(await s.get('consent')) ? this.report(owed.uid) : this.tell('drop', { uid: owed.uid }), ...(owed.pools || []).map(p => this.forget(p))]);
    const pools = (owed.pools || []).filter((_, i) => !gone[i]);
    if (told && !pools.length) await s.delete('owed');
    else await s.put('owed', { uid: owed.uid, pools, tries: owed.tries + 1, next: Date.now() + OWED_RETRY[Math.min(owed.tries, OWED_RETRY.length - 1)] });
  }

  /** 不再往这几台的池里交了：记成欠着的，和别的（set）一起写进去——半路断了，闹钟到了也接着说。回有没有要说的 */
  async leave(uid, ids, set) {
    const s = this.ctx.storage, now = Date.now(), v = await s.get(['pools', 'owed']), pools = v.get('pools') || {}, out = ids.filter(id => pools[id]).map(id => pools[id]);
    if (!out.length) { await s.put(set); return false; }
    for (const id of ids) delete pools[id];
    await Promise.all([s.put({ ...set, pools, owed: { uid, pools: [...(v.get('owed')?.pools || []), ...out], tries: 0, next: now } }), s.setAlarm(now + OWED_RETRY[0])]);
    return true;
  }

  /** 去一个池里说一声：这个代号交的都删掉。说成了回 true */
  async forget({ pool, who }) {
    try {
      const r = await within(askPool(this.env, pool, 'forget', { who }), SAY_TIMEOUT);
      return !!r && r.ok;
    } catch { return false; }
  }

  // MARK: 分享（见最后）

  /** 解开一条（h: 分享，k: 登录），记在内存里。等着解开的这一会儿里改过的，重新读：停止分享以后，不会拿着旧的接着给 */
  async peek(uid, key) {
    for (;;) {
      if (this.opened.has(key)) return this.opened.get(key);
      const gen = this.gen, v = await unseal(this.env, uid, `${key}|${uid}`, await this.ctx.storage.get(key));
      if (gen !== this.gen) continue;
      if (this.opened.size > 200) this.opened.clear();
      this.opened.set(key, v);
      return v;
    }
  }

  /** 存几条、删几条，一起交；内存里的同时换掉 */
  async keep(uid, set, drop = []) {
    const out = Object.fromEntries(await Promise.all(Object.entries(set).map(async ([k, v]) => [k, await seal(this.env, uid, `${k}|${uid}`, v)])));
    const jobs = [...this.wipe(drop), this.ctx.storage.put(out)];
    for (const [k, v] of Object.entries(set)) this.opened.set(k, v);
    await Promise.all(jobs);
  }

  /** 删掉几条（一次最多 128 条），内存里的也不留 */
  wipe(keys) {
    const jobs = [];
    for (let i = 0; i < keys.length; i += 128) jobs.push(this.ctx.storage.delete(keys.slice(i, i + 128)));
    this.gen++;
    for (const k of keys) { this.opened.delete(k); this.usage.delete(k.slice(2)); }
    return jobs;
  }

  async every(uid, prefix) {
    const keys = [...(await this.ctx.storage.list({ prefix })).keys()], out = [];
    for (const k of keys) { const v = await this.peek(uid, k); if (v) out.push([k.slice(2), v]); }
    return out;
  }

  async shares(uid) { return (await this.every(uid, 'h:')).map(x => x[1]); }
  async logins(uid) { return (await this.every(uid, 'k:')).map(x => x[1]); }

  /** 同意的是哪一次、这台什么时候移除过：去验的那一会儿里关掉又打开、移除了的，验完认得出来 */
  async mark(server) {
    const { consent } = await this.need();
    return `${consent.at}|${((await this.ctx.storage.get('removed')) || {})[server] || 0}`;
  }

  /** 还有效的那一份。again：收件箱来问的，早过期了、可这一份还在的（kept）说一声 */
  async live(uid, sid, again) {
    const h = await this.peek(uid, 'h:' + sid), now = Date.now();
    if (!h || over(h, now)) throw gone(!!h && now - h.expires < OVER_KEEP, !!h && again === true);
    return h;
  }

  /** 哪几台服务器的登录不认了，却还有正分享着的 */
  async broken(uid) {
    const dead = (await this.every(uid, 'k:')).filter(([, k]) => k.dead).map(([id]) => id), now = Date.now();
    if (!dead.length) return dead;
    const live = (await this.shares(uid)).filter(h => !over(h, now)).map(h => h.server);
    return dead.filter(id => live.includes(id));
  }

  /** 给分享的人自己看的 */
  async mine(uid, h) {
    const k = await this.peek(uid, 'k:' + h.server);
    return { id: h.sid, url: shareURL(await shareKey(this.env, { owner: uid, sid: h.sid })), server: h.server, film: h.film, days: h.days, expires: h.expires, created: h.created,
      people: Object.values(h.guests).sort((x, y) => x.at - y.at).map(g => g.name), ...(!k || k.dead ? { relogin: true } : {}) };
  }

  /** 停止分享这几份：先从存的、内存里的拿掉，正转着的下一次报用量时就掐断。哪台服务器一份分享都没有了，令牌也不留 */
  async stop(uid, list, servers = list.map(h => h.server)) {
    const left = new Set((await this.shares(uid)).filter(h => !list.some(x => x.sid === h.sid)).map(h => h.server));
    const idle = [...new Set([...servers, ...(await this.every(uid, 'k:')).map(([id]) => id)])].filter(id => !left.has(id)), logins = [];
    for (const id of idle) logins.push(await this.peek(uid, 'k:' + id));
    await Promise.all(this.wipe([...list.flatMap(h => ['h:' + h.sid, 'u:' + h.sid]), ...idle.map(id => 'k:' + id)]));
    this.farewell(logins.filter(Boolean), list);
  }

  /** 删掉以后：把用不着的令牌登出，告诉正放着的房间。令牌已经不存了，说不成也只试这一回（App 自己还会登出一次） */
  farewell(logins, list) {
    this.sayGuests(list.filter(h => !over(h, Date.now())));
    const now = Date.now(), rooms = list.flatMap(h => h.rooms.filter(r => now - r.at < MAX_AGE).map(r => ({ ...r, sid: h.sid }))).sort((x, y) => y.at - x.at).slice(0, ROOMS_TELL);
    this.ctx.waitUntil(Promise.allSettled([...logins.map(k => signOut(this.env, k)), ...rooms.map(r => within(askRoom(this.env, r.code, 'share-end', { sid: r.sid }), SAY_TIMEOUT))]));
  }

  /** 这个账户的别的设备（dev 是刚改的那台）；打开过这几份的人，各自「朋友分享的」跟着变 */
  say(uid, what, dev) { this.ctx.waitUntil(nudge(this.env, uid, what, dev)); }
  sayGuests(list) {
    for (const id of [...new Set(list.flatMap(h => Object.keys(h.guests)))].slice(0, GUESTS_TELL)) this.say(id, ['gifts']);
  }

  /** 一份今天用了多少 */
  async used(sid) {
    const v = this.usage.get(sid) || (await this.ctx.storage.get('u:' + sid)), today = day(Date.now());
    let u = this.usage.get(sid) || v;
    if (!u || u.day !== today) u = { day: today, bytes: 0, outs: [], each: {} };
    this.usage.set(sid, u);
    return u;
  }

  /** 注销了的：这一份的用量里不留 TA，记着的是哪一天的都一样 */
  async unuse(sid, who) {
    const key = 'u:' + sid, kept = await this.ctx.storage.get(key), u = this.usage.get(sid) || kept;
    if (!u || !(own(u.each, who) || own(kept ? kept.each : {}, who))) return;
    delete u.each[who];
    await this.ctx.storage.put(key, u);
  }

  /** 取影片的来问去哪儿取（film）、报用了多少（film-meter）。每一次都重新看这一份还在不在、过期没有、这个人打开过没有 */
  async film(op, b) {
    const { uid, sid, who, dev } = b;
    let h, k, u, q, gen;
    do {
      gen = this.gen;
      h = await this.peek(uid, 'h:' + sid);
      k = h && (await this.peek(uid, 'k:' + h.server));
      u = await this.used(sid);
      q = await this.counts();
    } while (gen !== this.gen || this.usage.get(sid) !== u || this.quota !== q);
    // 从这里到写进去为止，中间不等
    const now = Date.now(), may = !!h && !this.shut && !over(h, now) && (who === uid || own(h.guests, who));
    if (op === 'film-meter') {
      if (b.done || !may) this.flows.delete(b.flow); else this.flows.set(b.flow, { sid, who, dev, at: now });
      // 停止分享了：什么也不再写
      if (!h || this.shut) return json({ ok: false }, 403);
      // 名字已经不在了的（正看着的时候注销）：只算进合计，不再替 TA 记一条
      const n = whole(b.bytes, 1e13) || 0, mine = own(u.each, who) ? u.each[who] : { reqs: 0, bytes: 0 };
      if (who === uid || own(h.guests, who)) u.each[who] = mine;
      mine.bytes += n; u.bytes += n; q.film = (q.film || 0) + n;
      // 要跳去别的网站（网盘的直链）：一天只去这么多家
      const far = !b.out || u.outs.includes(b.out) || (u.outs.length < FILM_SITES && !!u.outs.push(b.out));
      await this.ctx.storage.put({ ['u:' + sid]: u, quota: q });
      if (b.dead && k) this.ctx.waitUntil(this.lock(() => this.refused(uid, h.server, k)));
      return json({ ok: true }, b.done || (may && far && mine.bytes < FILM_BYTES && u.bytes < FILM_SHARE_BYTES && q.film < FILM_OWNER_BYTES) ? 200 : 403);
    }
    if (!may) throw gone();
    const item = h.items.find(i => i.n === b.n), sub = b.k == null ? null : item && item.subs[b.k];
    if (!item || (b.k != null && !sub)) return json({ error: 'not_found', message: '没有这部影片' }, 404);
    if (!k || k.dead) return json({ error: 'share_failed', message: '无法读取影片，请稍后再试' }, 502);
    const mine = own(u.each, who) ? u.each[who] : (u.each[who] = { reqs: 0, bytes: 0 });
    if (mine.reqs >= FILM_REQS || mine.bytes >= FILM_BYTES || u.bytes >= FILM_SHARE_BYTES || (q.film || 0) >= FILM_OWNER_BYTES) return json({ error: 'share_limit', message: '今天用的流量太多了，明天再试' }, 429);
    // 这么久没报过用量的那条：取片的那头早就断了
    for (const [id, f] of this.flows) if (now - f.at > FLOW_DEAD) this.flows.delete(id);
    const all = [...this.flows.values()], flows = all.filter(f => f.sid === sid);
    if (flows.length >= FILM_SHARE_FLOWS || all.filter(f => f.who === who).length >= FILM_ACCOUNT_FLOWS || flows.filter(f => f.who === who && f.dev === dev).length >= FILM_FLOWS) {
      return json({ error: 'share_busy', message: '同时读取的太多了，请稍后再试' }, 429);
    }
    const flow = crypto.randomUUID();
    this.flows.set(flow, { sid, who, dev, at: now });
    mine.reqs++;
    await this.ctx.storage.put('u:' + sid, u);
    const url = k.base + (sub ? `/Videos/${item.item}/${item.source}/Subtitles/${sub.index}/0/Stream.${sub.ext}` : item.file);
    return json({ url, base: k.base, userId: k.userId, kind: k.kind, token: k.token, flow, outs: u.outs });
  }

  /** 服务器不认这个令牌了：不再拿它去问，等分享的人的 App 重新登录一次 */
  async refused(uid, server, login) {
    const k = await this.peek(uid, 'k:' + server);
    if (k && k.token === login.token && !k.dead) await this.keep(uid, { ['k:' + server]: { ...k, dead: true } });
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

  /** 主要的那条连不上：存着的别的外网地址按先后问，头一条通的、还是这台的是第几条；都不通是 null。不带令牌 */
  async spare(rec) {
    if (rec.kind === 'webdav' || !rec.serverId) return null;
    const list = (rec.lines || []).map((l, i) => ({ ...l, i })).filter(l => l.base !== rec.base && !l.trusted && publicURL(l.base, this.env));
    for (const l of list.slice(0, SPARE_LINES)) {
      const r = await ask(this.env, l.base + '/System/Info/Public', { headers: { Accept: 'application/json' } });
      if (r && r.code === 200 && r.data && typeof r.data.Id === 'string' && r.data.Id.toLowerCase() === rec.serverId.toLowerCase()) return l.i;
    }
    return null;
  }

  /** 查一台，最多两个小请求（主要的那条连不上时另外再问几条线路）。结果写回去之前再看一眼：这当中移除了、换了、关掉了的不写 */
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
    const line = state === 'down' ? await this.spare(rec) : null;
    await this.lock(async () => {
      const s = this.ctx.storage, now = Date.now();
      const v = await s.get(['consent', 'm:' + id]), cur = v.get('m:' + id);
      if (!v.get('consent') || !cur || cur.rev !== m.rev) return;
      const tries = state === 'down' ? cur.tries + 1 : 0;
      const wait = state === 'down' ? CHECK_RETRY[Math.min(tries, CHECK_RETRY.length) - 1] : state === 'blocked' ? CHECK_BLOCKED : CHECK_EVERY;
      const next = { ...cur, version, bad, turn, tries, next: now + wait + Math.floor(Math.random() * Math.min(CHECK_SPREAD, wait / 6)),
        status: { state, since: cur.status.state === state ? cur.status.since : now, checked: now, ...(r && state !== 'down' ? { ms } : {}), ...(version ? { version } : {}), ...(line == null ? {} : { line }) } };
      // 在线没有变了、有新加入的：开着的那几台设备马上知道。头一次查的不说
      let fresh = cur.status.checked > 0 && (cur.status.state !== state || cur.status.line !== next.status.line);
      if (news && news.length) {
        const old = (await unseal(this.env, uid, `news|${uid}|${id}`, await s.get('n:' + id))) || [];
        const seen = new Set(), list = [...news, ...old].filter(x => !seen.has(x.key) && seen.add(x.key)).sort((a, b) => b.added - a.added).slice(0, 20);
        fresh ||= old.length > 0 && list.some(x => !old.some(o => o.key === x.key));
        await s.put('n:' + id, await seal(this.env, uid, `news|${uid}|${id}`, list));
      }
      await s.put('m:' + id, next);
      if (fresh) this.say(uid, ['servers']);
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
      const r = await within(said, SAY_TIMEOUT);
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

// MARK: 分享
//
// 用户把自己 Emby / Jellyfin 上的一部（一季）分享给朋友：在服务器上另外登录一次，那个令牌和清单存在 TA 自己的保管里（ServerVault）；
// 没有这台服务器的人从这里拿影片：后台拿着令牌去取，一边收一边转出去，不留存。停不停、多久有效都由分享的人决定，和一起看结束没有不相干。
//
// 钥匙（链接里的 ?key=）：封好的「哪个账户的哪一份」，只有这里写得出。拿着它、登录着的人都打得开（最多 50 个账户），打开过的记着。
// 票（X-Watch-Token）：封好的「哪一份、谁、哪台设备、到几点」。每次取影片都回保管那边看这一份还在不在：停止分享了，钥匙和票马上都没用了。
// 收到的人只看得到影片叫什么、清单（第几条、文件名、大小、字幕）和分享的人的名字；看不到地址、账户、令牌。

const invalid = () => new HttpError(400, 'share_invalid', '无法分享这部影片');
/** expired：只是过期了（对方改一下有效期，又能看） */
const gone = (expired, kept) => Object.assign(new HttpError(410, 'share_gone', '这个分享已失效'), { extra: { ...(expired ? { expired } : {}), ...(kept ? { kept } : {}) } });
const over = (h, now) => h.expires != null && now >= h.expires;
const own = (o, k) => Object.prototype.hasOwnProperty.call(o, k);

/** 一份分享的钥匙：同一份要多少把有多少把。room：房间自己的钥匙，只封在那个房间的链接里；没有它的打得开分享，进不了房间 */
const shareKey = (env, { owner, sid }, room) => pack(env, '*links', { o: owner, s: sid, r: room });
async function readKey(env, key) {
  const v = is(SHARE_RE, key) ? await unpack(env, '*links', key) : null;
  return v && typeof v.o === 'string' && typeof v.s === 'string' ? { owner: v.o, sid: v.s, room: v.r } : null;
}

/** 清单里的一条，给收到的人看的样子 */
const listed = i => ({ n: i.n, path: i.path, name: i.name, container: i.container, size: i.size, duration: i.duration, ep: i.ep, last: i.last, label: i.label, title: i.title,
  subs: i.subs.map((t, k) => ({ n: k, ext: t.ext, lang: t.lang, name: t.name })) });

const SUB_EXTS = new Set(['srt', 'ass', 'ssa', 'vtt']);

/** 播放清单、网页、字幕、图片：分享的是影片，要这些做什么 */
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

/** 交上来的一份。没有 film：只是换一个新的登录 */
function cleanShare(s, env) {
  if (!s || typeof s !== 'object') throw invalid();
  if (s.consent !== 1) throw new HttpError(403, 'consent_required', '还没有同意 Cuven 云端');
  const v = s.server, f = s.film;
  if (!v || typeof v !== 'object' || (v.kind !== 'emby' && v.kind !== 'jellyfin') || !is(ID_RE, v.id) || !is(KEY_RE, v.serverId) || !is(KEY_RE, v.userId) || (v.token != null && !is(TOKEN_RE, v.token))) throw invalid();
  const base = cleanBase(v.base);
  if (!base) throw invalid();
  if (!publicURL(base, env)) throw new HttpError(422, 'share_unreachable', 'Cuven 云端无法连接此服务器，无法分享。');
  const server = { id: v.id, kind: v.kind, base, serverId: v.serverId, userId: v.userId, token: v.token || null };
  if (f == null && v.token) return { server };
  const prefix = `ext:${v.id}/`, paths = new Set();
  const path = p => { if (typeof p !== 'string' || p.length > 200 || !p.startsWith(prefix) || p.length === prefix.length || /[\p{Cc}\\]/u.test(p)) throw invalid(); return p; };
  if (!f || typeof f !== 'object' || !word(f.title, 200) || !Array.isArray(s.items) || !s.items.length || s.items.length > FILM_ITEMS) throw invalid();
  // 一部电影，或者一季（路径同 App 里的）
  const film = { path: path(f.path), title: word(f.title, 200), original: word(f.original, 200) || undefined, year: whole(f.year, 3000) || undefined, tmdb: whole(f.tmdb, 1e9) || undefined,
    overview: word(f.overview, 1000) || undefined, poster: cleanPoster(f.poster) || undefined };
  const items = s.items.map(i => {
    if (!i || typeof i !== 'object' || paths.has(path(i.path))) throw invalid();
    paths.add(i.path);
    if (!is(KEY_RE, i.item) || !is(/^[A-Za-z0-9_-]{1,80}$/, i.source)) throw invalid();
    if (i.subs != null && (!Array.isArray(i.subs) || i.subs.length > FILM_SUBS)) throw invalid();
    return { path: i.path, item: i.item, source: i.source, file: cleanFile(i.file), name: word(i.name, 255).replace(/[/\\]/g, ' '),
      container: is(/^[a-z0-9]{1,12}$/i, i.container) ? i.container.toLowerCase() : '', size: whole(i.size, 1e13) || 0,
      duration: Number.isFinite(i.duration) && i.duration > 0 ? Math.min(i.duration, 86400) : 0,
      ep: whole(i.ep, 1e6) ?? undefined, last: whole(i.last, 1e6) ?? undefined, label: word(i.label, 100) || undefined, title: word(i.title, 200) || undefined,
      subs: (i.subs || []).map(t => {
        if (!t || whole(t.index, 9999) == null || !SUB_EXTS.has(t.ext)) throw invalid();
        return { index: t.index, ext: t.ext, lang: is(/^[A-Za-z0-9-]{1,35}$/, t.lang) ? t.lang : '', name: word(t.name, 100) };
      }) };
  });
  return { server, film, items };
}

/** 真的连一下：在不在、是不是这台、令牌行不行（两个小请求） */
async function verifyShare(env, { server: v }) {
  const info = await ask(env, v.base + '/System/Info/Public', { headers: { Accept: 'application/json' } });
  if (info && (info.code === 401 || info.code === 403 || info.wall)) throw new HttpError(422, 'share_refused', '服务器拒绝了 Cuven 云端，无法分享。');
  if (!info || info.code !== 200 || !info.own) throw new HttpError(422, 'share_unreachable', 'Cuven 云端无法连接此服务器，无法分享。');
  if (!info.data || typeof info.data.Id !== 'string' || info.data.Id.toLowerCase() !== v.serverId.toLowerCase()) throw new HttpError(422, 'share_mismatch', '连到的不是这台服务器，无法分享。');
  const me = await ask(env, `${v.base}/Users/${v.userId}`, { headers: { Accept: 'application/json' }, secret: pass(v.kind, v.token) });
  if (!me || !me.own || (me.code !== 200 && ![400, 401, 403, 404].includes(me.code))) throw new HttpError(422, 'share_unreachable', 'Cuven 云端无法连接此服务器，无法分享。');
  if (me.code !== 200 || !me.data || String(me.data.Id).replace(/-/g, '').toLowerCase() !== v.userId.replace(/-/g, '').toLowerCase()) throw new HttpError(422, 'share_refused', '服务器拒绝了 Cuven 云端，无法分享。');
}

/** 登出一个令牌（只试两次；App 自己也会登出一次兜底） */
async function signOut(env, v) {
  for (let i = 0; i < 2; i++) {
    const r = await ask(env, v.base + '/Sessions/Logout', { method: 'POST', secret: pass(v.kind, v.token) });
    if (r && r.code < 500 && r.code !== 429) return;
  }
}

/** 我分享的 */
async function shares(env, ctx, request, sid) {
  const method = request.method, user = await whoami(env, request);
  // 停止分享不用钥匙：机密没了也停得掉
  const dev = deviceID(request.headers.get('X-Watch-Device'));
  if (sid && method === 'DELETE') return await toVault(env, user.id, 'share-drop', { sid, dev });
  needCloud(env);
  if (!sid && method === 'GET') return await toVault(env, user.id, 'shares');
  if (!sid && method === 'POST') return await stay(ctx, offer(env, user, await readJSON(request), dev));
  if (!sid || method !== 'PUT') return json({ error: 'not_found', message: '没有这个接口' }, 404);
  const { days } = await readJSON(request);
  if (!TERMS.includes(days)) throw new HttpError(400, 'bad_days', '有效期不对');
  return await toVault(env, user.id, 'share-days', { sid, days, dev });
}

/** 分享一部（一季）。App 先不带令牌来问：有现成的登录就用它，没有的请它登录一次再来。真的连一下，连得上才算 */
async function offer(env, user, b, dev) {
  const v = cleanShare(b.share, env), fresh = !!v.server.token;
  const r = await toVault(env, user.id, 'share-ready', { server: v.server.id, userId: v.server.userId, base: v.server.base, serverId: v.server.serverId, fresh });
  if (!r.ok) return r;
  const { login, mark } = await r.json(), server = fresh ? v.server : { ...v.server, token: login.token };
  let checked = login ? login.checked : 0;
  if (fresh || Date.now() - checked > LOGIN_TRUST) {
    checked = Date.now();
    try { await verifyShare(env, { server }); } catch (e) {
      // 存着的那个，服务器不认了：换一个新的来
      if (!fresh && e.code === 'share_refused') throw new HttpError(409, 'login_needed', '需要重新登录此服务器');
      throw e;
    }
  }
  const put = await toVault(env, user.id, 'share-put', { mark, fresh, server, checked, film: v.film, items: v.items, by: { name: user.name }, days: TERMS.includes(b.days) ? b.days : TERMS[0], dev });
  // 就在这当中关掉了 Cuven 云端、移除了这台：新登录的没人用了，登出
  if (fresh && [403, 410].includes(put.status)) await signOut(env, server);
  return put;
}

/** 分享给我的：打开一份（key）、全部收到过的、不要了（sid） */
async function gifts(env, request, url, sid) {
  const user = await whoami(env, request);
  const box = async (op, data = {}) => (await inbox(env, user.id).fetch('https://inbox/' + op, { method: 'POST', body: JSON.stringify(data) })).json();
  if (sid && request.method === 'DELETE') {
    const { gone } = await box('gifts', { drop: [sid], left: true, dev: deviceID(request.headers.get('X-Watch-Device')) });
    for (const g of gone) await toVault(env, g.owner, 'share-leave', { sid: g.sid, who: user.id }).catch(() => {});
    return json({ ok: true });
  }
  if (sid || request.method !== 'GET') return json({ error: 'not_found', message: '没有这个接口' }, 404);
  needCloud(env);
  await slowly(env, 'share:' + user.id);
  const d = url.searchParams.get('d') || '', dev = /^[A-Za-z0-9-]{8,64}$/.test(d) ? d : '';
  const open = async (at, again) => {
    const r = await toVault(env, at.owner, 'share-open', { sid: at.sid, who: user, again });
    if (!r.ok) return { r };
    const { share, own, fresh } = await r.json();
    // 点开链接的每次都记（收件箱里可能已经不列了）；刷新时名字本来就在，又写了一遍的才要看是不是正在注销
    if (again ? fresh : !own) await noted(env, user.id, at, dev);
    return { share: { ...share, own, key: await shareKey(env, at), ticket: await pack(env, '*tickets', { o: at.owner, s: at.sid, u: user.id, d: dev, e: Date.now() + TICKET_MAX }) } };
  };
  if (url.searchParams.has('key')) {
    const at = await readKey(env, url.searchParams.get('key'));
    if (!at) throw gone();
    const { r, share } = await open(at);
    return r || json({ share });
  }
  const past = [], list = await Promise.all((await box('gifts')).gifts.map(async g => {
    try {
      const { r, share } = await open(g, true);
      if (share) return share;
      // 对方停止分享了的、过期很久的，不再问；刚过期的留着（对方可能改有效期）；别的是这会儿问不出来
      const e = r.status === 410 ? await r.json() : null;
      if (e && e.kept) past.push(g.sid);
      return { id: g.sid, ...(e ? { gone: e.expired ? 'expired' : 'stopped' } : {}) };
    } catch { return { id: g.sid }; }
  }));
  const drop = list.filter(x => x.gone === 'stopped').map(x => x.id);
  if (drop.length) await box('gifts', { drop, past });
  return json({ shares: list });
}

/** 一起看换成另一份（发起人） */
async function roomShare(env, request, code) {
  const user = await whoami(env, request), { key } = await readJSON(request);
  const { share, res } = await shareFor(env, user, key);
  if (res) return res;
  const r = await knock(env, request, user.id, knocked => askRoom(env, code, 'share-put', { uid: user.id, share, knocked }));
  if (r.ok) await placed(env, user, share, code);
  return r;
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

async function film(env, ctx, request, n, k) {
  needCloud(env);
  const t = await unpack(env, '*tickets', (request.headers.get('X-Watch-Token') || '').slice(0, 600));
  if (!t || !(t.e > Date.now())) return filmError(401, 'share_ticket', '请重新打开这部影片');
  const range = k == null ? cleanRange(request.headers.get('Range')) : null;
  if (range === false) return filmError(416, 'bad_range', '无法读取这一段');
  const who = { sid: t.s, who: t.u, dev: t.d }, g = await toVault(env, t.o, 'film', { ...who, n, k });
  if (!g.ok) return filmError(g.status, ...Object.values(await g.json()).slice(0, 2));
  const { url, base, userId, kind, token, flow, outs } = await g.json();
  const meter = async data => (await toVault(env, t.o, 'film-meter', { ...who, ...data, flow })).ok;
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
      const out = [...new Uint8Array(await crypto.subtle.digest('SHA-256', utf8(t.s + '|' + name)))].slice(0, 8).map(b => b.toString(16).padStart(2, '0')).join('');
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
    // 说令牌不行：可能只是这一条不给，当成坏了的话这台的分享就全停了。再问一句自己是谁，那里也不认才算，以后不再拿它去问
    if (res.status === 401) {
      const me = await ask(env, `${base}/Users/${userId}`, { headers: { Accept: 'application/json' }, secret: pass(kind, token) });
      return broken(!!me && me.own && me.code === 401);
    }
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

/** 一边收一边转。每隔一会儿报一次用量：停止分享了、超了，对方服务器很久不出声，或者一直报不成（不知道是不是停了），就掐断。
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
    if (asking) await within(asking, SAY_TIMEOUT);
    await within(meter({ bytes: bytes - told, done: true }), SAY_TIMEOUT).catch(() => {});
  }
}

// MARK: 快速添加
//
// 用户接上一台 Emby / Jellyfin 时，App 把它本来就取到的「哪个库里有哪几部、怎么排」交一份来；别人再接同一台，从这里直接拉，不用等那台服务器。
// 云端自己不去扫。一台服务器的一个域名一个池（ServerPool）：同一个 serverId 会出现在别人克隆出来的另一台上，所以域名也算进去；几条线路就是几池。
//
// 库很大，存得越少越好：片名、海报、字标是公开的资料，App 按 TMDB 编号另外拿，池里只有编号和先后。没有编号、也认不出来的才带片名和年份（见 readList）。
// 只给登录得上那台服务器的人，只给 TA 在那台上看得见的库；账户有分级、标签限制的不给也不收（见 member）。
// 池里只记着一个代号，看不出是谁交的；关掉、移除、换了地址的，保管那边拿着代号来删（见 ServerVault.settle）。

const POOL_NO = { bad_pool: [400, '内容看不懂'], pool_restricted: [403, '这个账户有观看限制，不能快速添加'], pool_empty: [404, 'Cuven 云端还没有这台服务器的影片'],
  pool_unreachable: [422, 'Cuven 云端无法连接此服务器'], pool_refused: [422, '服务器拒绝了 Cuven 云端'] };
const poolNo = code => new HttpError(POOL_NO[code][0], code, POOL_NO[code][1]);

/** 问一个池一句（内部） */
const askPool = (env, pool, op, data = {}) => env.POOL.get(env.POOL.idFromName('pool:' + pool)).fetch('https://pool/' + op, { method: 'POST', body: JSON.stringify(data) });

/** 哪个池：同一台算出来都一样，反过来看不出是哪一台。反代把好几台放在一个域名的不同目录下的，那一段也算进去：不然随便放一台假的就混进来了。
 *  结尾的 /emby 是 Emby 自己的别名，不算 */
async function poolName(env, { kind, base, serverId }) {
  const u = new URL(base), from = await crypto.subtle.importKey('raw', vaultKey(env), 'HKDF', false, ['deriveKey']);
  const key = await crypto.subtle.deriveKey({ name: 'HKDF', hash: 'SHA-256', salt: utf8('cuven-vault-1'), info: utf8('*pools') }, from, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign']);
  return b64url(new Uint8Array(await crypto.subtle.sign('HMAC', key, utf8(`pool|${kind}|${serverId.toLowerCase()}|${u.host}${u.pathname.replace(/(\/emby)?\/?$/i, '')}`))));
}

/** 哪一台。只有 Emby / Jellyfin、https、云端去得了的。full：带着登录 */
function cleanPoolServer(v, env, full = false) {
  if (!v || typeof v !== 'object' || (v.kind !== 'emby' && v.kind !== 'jellyfin') || !is(KEY_RE, v.serverId) || (full && (!is(KEY_RE, v.userId) || !is(TOKEN_RE, v.token)))) throw poolNo('bad_pool');
  const base = cleanBase(v.base);
  if (!base) throw poolNo('bad_pool');
  if (publicURL(base, env)?.protocol !== 'https:') throw poolNo('pool_unreachable');
  return { kind: v.kind, base, serverId: v.serverId, userId: v.userId, token: v.token };
}

/** 库的种类。没写的是混着放的；家庭视频、音乐视频、合集这些不收 */
const POOL_TYPES = new Map([['movies', 'movies'], ['tvshows', 'tvshows'], ['', 'mixed'], ['mixed', 'mixed'], ['unknown', 'mixed']]);
/** 有一样写着，这个账户就看不全：TA 交的会把别人的顶掉，别人的又不该给 TA 看。ExcludedSubFolders 是 Emby 的：一个库里挑掉几个文件夹 */
const POOL_LIMITS = ['MaxParentalRating', 'BlockedTags', 'AllowedTags', 'IncludeTags', 'BlockUnratedItems', 'ExcludedSubFolders'];

/** 验人：拿 TA 自己的令牌去问那台服务器。回 TA 看得见的库 [{ id, name, type }]，先后照服务器的。是这台了才给令牌 */
async function member(env, v) {
  const get = (path, secret) => ask(env, v.base + path, { headers: { Accept: 'application/json' }, secret });
  const good = (r, no = [401, 403]) => {
    if (r && (r.wall || no.includes(r.code))) throw poolNo('pool_refused');
    if (!r || !r.own || r.code !== 200 || !r.data) throw poolNo('pool_unreachable');
    return r.data;
  };
  const { Id } = good(await get('/System/Info/Public')), key = pass(v.kind, v.token), plainID = x => String(x).replace(/-/g, '').toLowerCase();
  if (typeof Id !== 'string' || Id.toLowerCase() !== v.serverId.toLowerCase()) throw poolNo('pool_unreachable');
  const views = async () => {
    // Jellyfin 10.8 还没有 /UserViews
    const r = v.kind === 'jellyfin' ? await get('/UserViews?userId=' + v.userId, key) : { code: 404 };
    return r && r.code === 404 ? await get(`/Users/${v.userId}/Views`, key) : r;
  };
  const [who, seen] = await Promise.all([get('/Users/' + v.userId, key), views()]);
  const me = good(who, [400, 401, 403, 404]), p = me.Policy;
  if (plainID(me.Id) !== plainID(v.userId) || p?.IsDisabled) throw poolNo('pool_refused');
  // 没写 Policy 的看不出有没有限制：当有
  if (!p || typeof p !== 'object' || POOL_LIMITS.some(k => (Array.isArray(p[k]) ? p[k].length : p[k] != null && p[k] !== false && p[k] !== ''))) throw poolNo('pool_restricted');
  const list = good(seen).Items, out = new Map();
  if (!Array.isArray(list)) throw poolNo('pool_unreachable');
  for (const i of list.slice(0, ROOTS_MAX)) {
    // 频道、播放列表也列在这里，没写种类的不一定是混合库
    if (!i || !is(KEY_RE, i.Id) || !['CollectionFolder', 'UserView', 'Folder'].includes(i.Type ?? 'Folder')) continue;
    const type = POOL_TYPES.get(String(i.CollectionType ?? '').toLowerCase());
    if (type) out.set(i.Id, { id: i.Id, name: word(i.Name, 200), type });
  }
  return [...out.values()];
}

/** 薄清单（一个库里有哪几部、怎么排）拆开：[{ k 编号, show, tmdb, named, year, art, title }]。写得不对的整份不要。
 *    1 字节 版本 1；varint 几条；1 字节 编号的写法（0 十进制的，和上一条的差；1 32 位十六进制的，各 16 字节；2 别的，长度 + 字）；编号；
 *    位图 是不是剧；每条一个 varint：TMDB 编号，0 是没有；位图 这个编号是靠片名认出来的；
 *    没有编号的那几条，每条：varint 年份、1 字节 有没有海报、varint 长度 + 片名
 *  varint 是 7 位一组、低位在前，会超过 32 位；位图也是低位在前 */
function readList(raw) {
  const bad = () => poolNo('bad_pool'), most = BigInt(Number.MAX_SAFE_INTEGER);
  let at = 0;
  const take = n => { if (at + n > raw.length) throw bad(); return raw.subarray(at, at += n); };
  const big = () => { for (let v = 0n, s = 0n; ; s += 7n) { const [b] = take(1); v |= BigInt(b & 127) << s; if (b < 128) return v; if (s > 56n) throw bad(); } };
  const num = (max = most) => { const v = big(); if (v > max) throw bad(); return Number(v); };
  if (take(1)[0] !== 1) throw bad();
  const n = num(BigInt(POOL_ITEMS)), [how] = take(1), keys = [];
  for (let i = 0, last = 0n; i < n; i++) {
    if (how === 0) {
      const d = big();
      last += d & 1n ? -(d + 1n) / 2n : d / 2n;
      if (last < 0n || last > most) throw bad();
      keys.push(String(last));
    } else keys.push(how === 1 ? take(16).toHex() : String.fromCharCode(...take(num(64n))));
  }
  if (how > 2 || new Set(keys).size !== n || !keys.every(k => KEY_RE.test(k))) throw bad();
  const bits = () => { const m = take(Math.ceil(n / 8)); return keys.map((_, i) => (m[i >> 3] >> (i & 7)) & 1); };
  const shows = bits(), tmdb = keys.map(() => num()), named = bits();
  const out = keys.map((k, i) => {
    if (tmdb[i]) return { k, show: shows[i], tmdb: tmdb[i], named: named[i] };
    const year = num(), [art] = take(1), text = take(num(600n));
    let title;
    try { title = word(new TextDecoder('utf-8', { fatal: true }).decode(text), 600); } catch {}
    if (named[i] || art > 1 || !title) throw bad();
    return { k, show: shows[i], tmdb: 0, named: 0, year: year > 3000 ? 0 : year, art, title };
  });
  if (at !== raw.length) throw bad();
  return out;
}

/** 合好的写回去，同一种样子；编号挑最省的写法 */
function writeList(items) {
  const out = [1], num = v => { let x = BigInt(v); for (; x > 127n; x >>= 7n) out.push(Number(x & 127n) | 128); out.push(Number(x)); };
  const bits = k => { for (let i = 0; i < items.length; i += 8) out.push(items.slice(i, i + 8).reduce((b, x, j) => b | (x[k] << j), 0)); };
  const all = f => items.every(i => f(i.k)), how = all(k => /^(0|[1-9]\d{0,15})$/.test(k) && Number.isSafeInteger(Number(k))) ? 0 : all(k => /^[0-9a-f]{32}$/.test(k)) ? 1 : 2;
  num(items.length);
  out.push(how);
  let last = 0n;
  for (const { k } of items) {
    if (how === 0) { const d = BigInt(k) - last; last += d; num(d < 0n ? -2n * d - 1n : 2n * d); }
    else if (how === 1) out.push(...Uint8Array.fromHex(k));
    else { num(k.length); out.push(...utf8(k)); }
  }
  bits('show');
  for (const i of items) num(i.tmdb);
  bits('named');
  for (const i of items) if (!i.tmdb) { const t = utf8(i.title); num(i.year); out.push(i.art); num(t.length); out.push(...t); }
  return Uint8Array.from(out);
}

/** 压、解 */
const flate = async (bytes, how) => new Uint8Array(await new Response(new Blob([bytes]).stream().pipeThrough(how)).arrayBuffer());

/** 请求里的那一串字换成字节 */
function listBytes(text) {
  try { if (is(/^[A-Za-z0-9_-]+$/, text)) return Uint8Array.fromBase64(text, { alphabet: 'base64url' }); } catch {}
  throw poolNo('bad_pool');
}

/** 合并：新交的（从头数的一段）放最前面，后面接原来那份。接得上的（新交的最后三条原来也有，先后没变、挨在一起），原来那份从那儿往后留：
 *  在它前面、这次却没有的，已经从服务器上拿掉了。接不上的，原来的整个接在后面：剧添了一集会从很后面跳到最前面，
 *  只看一条，碰上跳过来的就把中间还在的都丢了 */
function merge(fresh, old) {
  const sent = new Set(fresh.map(i => i.k)), place = new Map(old.map((i, n) => [i.k, n])), tail = fresh.slice(-3).map(i => place.get(i.k));
  const joins = tail.length === 3 && tail.every((p, n) => p != null && (!n || p > tail[n - 1])) && tail[2] - tail[0] < 10;
  return [...fresh, ...old.slice(joins ? tail[2] + 1 : 0).filter(i => !sent.has(i.k))].slice(0, POOL_ITEMS);
}

/** 交上来的几个库 { id, end, list }，有一个写得不对就整次不收。没有名字、种类：给谁看就照谁自己看得见的写（见 member） */
function cleanGive({ libraries: l }) {
  if (!Array.isArray(l) || !l.length || l.length > POOL_GIVE || new Set(l.map(x => x?.id)).size !== l.length) throw poolNo('bad_pool');
  return l.map(x => {
    if (!is(KEY_RE, x?.id)) throw poolNo('bad_pool');
    readList(listBytes(x.list));
    return { id: x.id, end: x.end === true, list: x.list };
  });
}

async function pools(env, request, tail) {
  const method = request.method, { id: uid } = await whoami(env, request);
  needCloud(env);
  if (!env.POOL) throw new HttpError(503, 'cloud_unavailable', 'Cuven 云端暂时不可用');
  if (tail === 'find' && method === 'POST') {
    await slowly(env, 'pool:' + uid);
    // 两边一起问，省一趟；没同意过的，池那边说的不要
    const v = cleanPoolServer((await readJSON(request)).server, env);
    const [r, found] = await Promise.all([toVault(env, uid, 'pool-login'), poolName(env, v).then(n => askPool(env, n, 'find'))]);
    return r.ok ? found : r;
  }
  if (tail === 'open' && method === 'POST') {
    const { server } = await readJSON(request), id = server?.id ?? null;
    if (id != null && !is(ID_RE, id)) throw poolNo('bad_pool');
    const given = id == null ? cleanPoolServer(server, env, true) : null, r = await toVault(env, uid, 'pool-login', { id, count: 'opens' });
    if (!r.ok) return r;
    // 每次都现问：先后、名字照 TA 这会儿看到的
    const v = given || cleanPoolServer((await r.json()).server, env, true), views = await member(env, v);
    return await askPool(env, await poolName(env, v), 'open', { views });
  }
  if (!ID_RE.test(tail) || (method !== 'GET' && method !== 'PUT')) return json({ error: 'not_found', message: '没有这个接口' }, 404);
  const give = method === 'PUT' ? cleanGive(await readJSON(request, POOL_BODY)) : [], r = await toVault(env, uid, 'pool-login', { id: tail, count: method === 'PUT' ? 'puts' : 'looks' });
  if (!r.ok) return r;
  const { server, rev, views: known } = await r.json(), v = cleanPoolServer(server, env, true), views = known || await member(env, v), pool = await poolName(env, v);
  const ids = views.map(x => x.id), libraries = give.filter(l => ids.includes(l.id));
  if (known && !libraries.length) return await askPool(env, pool, 'list', { ids });
  const k = await toVault(env, uid, 'pool-keep', { id: tail, rev, views: known ? null : views, pool: libraries.length ? pool : null });
  if (!k.ok) return k;
  return await askPool(env, pool, libraries.length ? 'give' : 'list', { ids, libraries, who: (await k.json()).who });
}

// 存的：每个库一条 l:（谁交的——只是一个代号，什么时候、几条、前 60 条编号的散列；清单压过再加密），走了的代号一条 x:（什么时候走的）。
// 没有地址、名字、账户。一个库 60 天没人再交过就删，什么都不剩了整个清空。

export class ServerPool {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.line = Promise.resolve();
    this.owner = '*pool|' + ctx.id;
  }

  /** 一个一个来（同 ServerVault） */
  lock(work) {
    const p = this.line.then(work);
    this.line = p.catch(() => {});
    return p;
  }

  async fetch(request) {
    const op = new URL(request.url).pathname.slice(1), b = await request.json();
    try {
      return await this.lock(() => this.answer(op, b));
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.code, message: e.message }, e.status);
      throw e;
    }
  }

  async answer(op, b) {
    const s = this.ctx.storage, now = Date.now(), libs = new Map([...(await s.list({ prefix: 'l:' }))].filter(([, l]) => now - l.at < POOL_KEEP).map(([k, l]) => [k.slice(2), l]));
    const brief = () => json({ libraries: Object.fromEntries(b.ids.filter(id => libs.has(id)).map(id => { const { at, n, top } = libs.get(id); return [id, { at, n, top }]; })) });
    switch (op) {
      case 'find':
        return json({ found: [...libs.values()].some(l => l.n) });
      case 'list':
        return brief();
      case 'open': {
        const out = [];
        let any = false;
        for (const v of b.views) {
          const l = libs.get(v.id), list = l && await this.read(v.id, l);
          out.push(list ? { ...v, at: l.at, list: list.toBase64({ alphabet: 'base64url', omitPadding: true }) } : v);
          any ||= !!list && l.n > 0;
        }
        if (!any) throw poolNo('pool_empty');
        return json({ libraries: out });
      }
      case 'give': {
        // 正交着的时候移除了、换了地址、关掉了：那边已经来说过，不收
        if (await s.get('x:' + b.who)) throw poolNo('bad_pool');
        const set = {};
        for (const { id, end, list } of b.libraries) {
          const had = libs.get(id), fresh = readList(listBytes(list));
          // 一条都没有、又没说「就这么多」的等于没交。满了的不收新的库，原来的照收
          if ((!fresh.length && !end) || (!had && libs.size >= POOL_LIBS)) continue;
          const old = had && !end ? await this.read(id, had) : null, items = old ? merge(fresh, readList(old)) : fresh;
          const top = new Uint8Array(await crypto.subtle.digest('SHA-256', utf8(items.slice(0, 60).map(i => i.k).join(',')))).toHex().slice(0, 8);
          libs.set(id, set['l:' + id] = { who: b.who, at: now, n: items.length, top, list: await seal(this.env, this.owner, `list|${this.ctx.id}|${id}`, await flate(writeList(items), new CompressionStream('deflate-raw'))) });
        }
        await s.put(set);
        await this.tidy();
        return brief();
      }
      case 'forget':
        await Promise.all([s.delete([...libs].filter(([, l]) => l.who === b.who).map(([id]) => 'l:' + id)), s.put('x:' + b.who, now)]);
        await this.tidy();
        return json({ ok: true });
      default:
        return json({ error: 'not_found' }, 404);
    }
  }

  /** 一个库的清单（还没拆开的字节）。解不开的当没有 */
  async read(id, l) {
    const z = await unseal(this.env, this.owner, `list|${this.ctx.id}|${id}`, l.list, true);
    return z && await flate(z, new DecompressionStream('deflate-raw'));
  }

  /** 到期的删掉，定好下次什么时候再看 */
  async tidy() {
    const s = this.ctx.storage, now = Date.now(), drop = [];
    let next = Infinity;
    for (const [k, v] of await s.list()) {
      const end = k.startsWith('l:') ? v.at + POOL_KEEP : v + POOL_GONE;
      if (end <= now) drop.push(k); else next = Math.min(next, end);
    }
    for (let i = 0; i < drop.length; i += 128) await s.delete(drop.slice(i, i + 128));
    if (next < Infinity) return await s.setAlarm(next);
    await s.deleteAlarm();
    await s.deleteAll();
  }

  alarm() { return this.lock(() => this.tidy()); }
}
