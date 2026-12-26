// 自动回信的本机测试：Miniflare 跑真的 Worker 和 Durable Object；来信是写在这里的原文，转发、回信记下来给这边看，出不了本机。
// 用法：在装了 miniflare（或 wrangler）的目录里 node <这个文件>
import { createRequire } from 'node:module';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const need = createRequire(path.join(process.cwd(), '/')), { Miniflare, convertV4MiniflareOptions: old = o => o } = (() => { try { return need('miniflare'); } catch { return createRequire(need.resolve('wrangler'))('miniflare'); } })();
const here = path.dirname(fileURLToPath(import.meta.url)), source = fs.readFileSync(path.join(here, 'worker.js'), 'utf8');

let pass = 0, fail = 0;
const ok = (c, m, x) => { if (c) { pass++; console.log('  ✓', m); } else { fail++; console.log('  ✗', m, x !== undefined ? JSON.stringify(x).slice(0, 600) : ''); } };

// 把一封信的原文交给 email()，看它做了什么。order：先后次序；fwd、rep：转发、回信时抛什么错
const HARNESS = `
import mail, { Once, why, tongue, langOf, read, words, letter } from './worker.js';
export { Once };
const lat = b => { let s = ''; for (const x of new Uint8Array(b)) s += String.fromCharCode(x); return s; };
export default { async fetch(req, env, ctx) {
  const u = new URL(req.url), q = u.searchParams;
  if (u.pathname === '/lang') { const b = await req.json(); return Response.json(b.map(([subject, body, hint]) => langOf(subject, body, hint ?? ''))); }
  if (u.pathname === '/age') { await env.ONCE.get(env.ONCE.idFromName('all')).age(Number(q.get('ms'))); return new Response('ok'); }
  if (u.pathname === '/book') return Response.json(await env.ONCE.get(env.ONCE.idFromName('all')).book());
  const raw = await req.arrayBuffer(), head = lat(raw).split(/\\r?\\n\\r?\\n/)[0].replace(/\\r?\\n[ \\t]+/g, ' '), headers = new Headers(), order = [], log = [], keep = [console.log, console.error];
  for (const l of head.split(/\\r?\\n/)) { const i = l.indexOf(':'); if (i > 0) headers.append(l.slice(0, i), l.slice(i + 1).trim()); }
  console.log = (...a) => log.push(a.join(' ')); console.error = console.log;
  let reply = null, threw = '';
  const msg = { from: q.get('from') ?? '', to: 'customer@cuven.us', headers, rawSize: raw.byteLength, raw: new Response(raw).body,
    forward: async to => { order.push('转 ' + to); if (q.get('fwd')) throw Object.assign(new Error('x'), { code: q.get('fwd') }); },
    reply: async m => { order.push('回'); if (q.get('rep')) throw Object.assign(new Error('x'), { code: q.get('rep') }); reply = m; } };
  try { await mail.email(msg, q.get('bare') ? {} : env, ctx); } catch (e) { threw = e.message + (e.code ?? ''); }
  [console.log, console.error] = keep;
  return Response.json({ order, reply, threw, log });
} };`;
// 测试要把时间往前拨、看看存了什么：只加在测试用的那一份里
const probe = source.replace('  /** 没发出去的不算回过 */', "  age(ms) { this.sql.exec('UPDATE seen SET at = at - ?', ms); }\n  book() { return { rows: this.sql.exec('SELECT * FROM seen').toArray(), salt: this.salt.length }; }\n\n  /** 没发出去的不算回过 */");
if (probe === source) throw new Error('没找到放测试口子的地方');
const mf = new Miniflare(old({ modules: [{ type: 'ESModule', path: 'main.mjs', contents: HARNESS }, { type: 'ESModule', path: 'worker.js', contents: probe }], compatibilityDate: '2026-12-01', durableObjects: { ONCE: { className: 'Once', useSQLite: true } }, bindings: { OWNER: 'owner@example.net' } }));

const b64 = s => Buffer.from(s).toString('base64').replace(/.{76}/g, '$&\r\n'), qp = b => [...Buffer.from(b)].map(x => (x > 32 && x < 127 && x !== 61 ? String.fromCharCode(x) : '=' + x.toString(16).toUpperCase().padStart(2, '0'))).join('').replace(/.{70}(?!$)(?<!=.?)/g, '$&=\r\n');
let n = 0;
/** 一封信的原文 */
const eml = ({ from = 'ada@example.com', subject = 'Hello', type = 'text/plain; charset=utf-8', how = '', body = 'Hello, I would like to know how to install the app.', more = '', id = `<${++n}@example.com>` } = {}) => Buffer.concat([Buffer.from(`From: Ada <${from}>\r\nTo: customer@cuven.us\r\nSubject: ${subject}\r\n${id ? `Message-ID: ${id}\r\n` : ''}${more}MIME-Version: 1.0\r\nContent-Type: ${type}\r\n${how ? `Content-Transfer-Encoding: ${how}\r\n` : ''}\r\n`), Buffer.isBuffer(body) ? body : Buffer.from(body)]);
const send = async (raw, q = {}) => (await mf.dispatchFetch('http://x/mail?' + new URLSearchParams({ from: 'ada@example.com', ...q }), { method: 'POST', body: raw })).json();
/** 换一个没写过信的人 */
const fresh = (o = {}, q = {}) => { const a = `p${++n}@example.com`; return send(eml({ from: a, ...o }), { from: a, ...q }); };

// ── 次序、转发
{
  const r = await fresh();
  ok(r.order.join() === '转 owner@example.net,回' && !r.threw, '先转给收信的人，再回信', r);
  ok(r.reply.from.email === 'customer@cuven.us' && r.reply.from.name === 'Cuven' && r.reply.subject === 'Re: Hello', '从 customer@cuven.us 回，标题接着原来的', r.reply);
  ok(r.reply.headers['Auto-Submitted'] === 'auto-replied' && r.reply.headers['X-Auto-Response-Suppress'] === 'All' && Object.keys(r.reply.headers).every(k => /^(X-.*|Auto-Submitted|Content-Language)$/.test(k)), '写明是自动信；带的头都是准许带的', r.reply.headers);
  const f = await fresh({}, { fwd: 'E_DELIVERY_FAILED' });
  ok(f.order.join() === '转 owner@example.net' && f.threw && !f.reply, '转不成：把错误抛出去（对方会重投），也不回信', f);
  const o = await fresh({}, { bare: '1' });
  ok(o.threw.includes('OWNER') && !o.order.length, '不知道转给谁：抛错，信不会丢', o);
  const e = await fresh({}, { rep: 'E_TEMPORARY_AUTHENTICATION_ERROR' });
  ok(!e.threw && e.order[0].startsWith('转') && e.log.some(l => l.includes('没回成：E_TEMPORARY')), '回不成（比如验不明身份）：信照样转到了，不报错', e);
}
// ── 五种话、写了些什么
{
  const want = { zh: ['您好，我想问一下怎么安装，什么时候可以签好？', '/support', '通常不会超过 72 小时', '自动回信'], 'zh-Hant': ['您好，我想請問怎麼安裝，什麼時候會簽好？', '/zh-hant/support', '通常不會超過 72 小時', '自動回信'], en: ['Hello, how long does signing take after I pay?', '/en/support', 'usually within 72 hours', 'automatic reply'], ja: ['インストールの方法を教えてください。よろしくお願いします。', '/ja/support', '72時間以内', '自動返信'], ko: ['설치 방법을 알려 주세요. 감사합니다.', '/ko/support', '72시간 이내', '자동으로'] };
  for (const [l, [body, at, hours, auto]] of Object.entries(want)) {
    const r = await fresh({ body: b64(body), how: 'base64', subject: `=?UTF-8?B?${Buffer.from(body.slice(0, 12)).toString('base64')}?=` }), t = r.reply?.text ?? '', h = r.reply?.html ?? '';
    ok(t.includes(`https://www.cuven.us${at}\n`) && t.includes(hours) && t.includes(auto) && h.includes(`href="https://www.cuven.us${at}"`) && h.includes(hours) && h.includes(auto) && r.reply.subject === 'Re: ' + body.slice(0, 12).trim(), `用 TA 的话回：${l}`, r.reply ?? r);
    ok(!/真人|客服人员|24 ?小时在线|agent|representative/i.test(t) && /Cuven\n$/.test(t), `……不假装真人（${l}）`, t);
  }
}
// ── 编码、拆信
{
  const zh = '您好，请问付款以后多久可以安装？', gbk = Buffer.from('c4fabac3a3accf EBCECABAB6BFEED2D4BAF3B6E0BEC3BFC9D2D4B0B2D7B0A3BF'.replace(/ /g, ''), 'hex');
  const cases = {
    'QP 的正文': [{ body: qp(zh), how: 'quoted-printable' }, '/support'],
    'GBK 的正文': [{ body: gbk, type: 'text/plain; charset=gb2312', how: '8bit' }, '/support'],
    '两种格式一起的，只有网页那份有字': [{ type: 'multipart/alternative; boundary="b1"', body: `--b1\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n\r\n--b1\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n${b64('<html><head><style>.a{color:red}</style></head><body><p>付款以后多久可以安装？</p></body></html>')}\r\n--b1--` }, '/support'],
    '套了两层、带附件的': [{ type: 'multipart/mixed; boundary=out', body: `--out\r\nContent-Type: multipart/alternative; boundary="in"\r\n\r\n--in\r\nContent-Type: text/plain; charset="utf-8"\r\n\r\n설치가 안 됩니다. 도와주세요.\r\n--in--\r\n--out\r\nContent-Type: text/plain; name="log.txt"\r\nContent-Disposition: attachment; filename="log.txt"\r\n\r\nerror error error\r\n--out--` }, '/ko/support'],
    '正文是空的，看标题': [{ body: '', subject: `=?UTF-8?Q?${qp('インストールできません').replace(/=\r\n/g, '')}?=` }, '/ja/support'],
    '网页里用数字写的汉字': [{ type: 'text/html; charset=us-ascii', body: `<p>${[...'您好，请问怎么退款'].map(c => `&#x${c.codePointAt(0).toString(16)};`).join('')}</p>` }, '/support'],
    '很大的附件：只看前一段': [{ type: 'multipart/mixed; boundary=z', body: `--z\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n請問為什麼打不開？\r\n--z\r\nContent-Type: image/png\r\nContent-Transfer-Encoding: base64\r\n\r\n${'A'.repeat(3e6)}\r\n--z--` }, '/zh-hant/support'],
    '写坏了的信': [{ type: 'multipart/mixed', body: '\u0000\u0001garbage' }, '/en/support'],
  };
  for (const [k, [o, at]] of Object.entries(cases)) { const r = await fresh(o); ok(r.reply?.text.includes(`https://www.cuven.us${at}\n`), k, r.reply?.text.slice(0, 80) ?? r); }
}
// ── 认语言的难处
{
  const L = [
    ['Re: 您的订单', '好的，谢谢。', 'zh'], ['', 'How do I install it?\n\n发自我的 iPhone', 'en'], ['', '发自我的 iPhone', 'zh'], ['', 'ok\n\n從我的 iPhone 傳送', 'zh-Hant'], ['安裝問題', 'hi', 'zh-Hant'],
    ['Re: 您的订单已签好', 'Thanks, it works now.\n\nOn Fri, Dec 25, 2026 at 9:00 AM Cuven <customer@cuven.us> wrote:\n> 您的订单已经签好\n> 请打开安装页', 'en'],
    ['Re: 您的订单已签好', '\n\n在 2026年12月25日，Cuven 写道：\n> 您的订单已经签好', 'zh'], ['', '我的 Cuven Max 打不开 Emby server, error 500 internal server error, please help', 'zh'],
    ['', '你好，我想退款', 'zh'], ['', '你好，我想退款', 'zh-Hant', 'chen@mail.tw'], ['', '超喜欢の播放器，怎么购买の', 'zh'], ['', '返金の方法を教えて', 'ja'], ['', 'Здравствуйте, как установить?', 'en'], ['', 'Bonjour, comment installer ?', 'en'], ['', '', 'en'], ['???', '123', 'en'],
    ['質問です', '東京都内での利用について質問があります。', 'ja'], ['', '返金の件', 'ja'], ['', '質問の件', 'ja', 'sato@example.co.jp'], ['', '利用規約確認の件、至急対応願います', 'ja'], ['', '想退訂，謝謝', 'zh-Hant'], ['', '謝謝你，已經可以用了', 'zh-Hant'], ['', '谢谢，已经可以用了', 'zh'], ['', '안녕하세요\n\nSent from my iPhone', 'ko'],
  ];
  const got = await (await mf.dispatchFetch('http://x/lang', { method: 'POST', body: JSON.stringify(L.map(([s, b, , h]) => [s, b, h])) })).json();
  L.forEach(([s, b, w], i) => ok(got[i] === w, `认语言：${JSON.stringify((b || s).slice(0, 26))} → ${w}`, got[i]));
}
// ── 不该回的
{
  const no = {
    '退信（信封是空的）': [{}, { from: '' }], '自动信': [{ more: 'Auto-Submitted: auto-generated\r\n' }], '别人的自动回信': [{ more: 'Auto-Submitted: auto-replied\r\n' }], '群发的': [{ more: 'Precedence: bulk\r\n' }], '邮件列表': [{ more: 'List-Id: <a.example.com>\r\n' }], '订阅的信': [{ more: 'List-Unsubscribe: <https://example.com/u>\r\n' }],
    '不想收自动回信的': [{ more: 'X-Auto-Response-Suppress: OOF, AutoReply\r\n' }], '投递报告': [{ type: 'multipart/report; report-type=delivery-status; boundary=x', body: '--x--' }], '没有编号的': [{ id: '' }], '来回太多的': [{ more: `References: ${Array.from({ length: 95 }, (_, i) => `<${i}@x>`).join(' ')}\r\n` }],
  };
  for (const [k, [o, q]] of Object.entries(no)) { const r = await fresh(o, q); ok(r.order.join() === '转 owner@example.net' && !r.reply && !r.threw, `不回、照转：${k}`, r); }
  for (const a of ['no-reply@example.com', 'noreply@example.com', 'mailer-daemon@example.com', 'postmaster@example.com', 'bounce-123@example.com', 'team@cuven.us', 'a@mail.cuven.us']) { const r = await send(eml({ from: a }), { from: a }); ok(r.order.length === 1, `不回、照转：${a}`, r); }
  const r = await send(eml({ from: 'news@shop.example' }), { from: 'x+1@mailer.example' }); ok(r.order.length === 1, '信封和信里写的不是同一个人：不回', r);
  for (const a of ['newton@example.com', 'system.li@example.org'.replace('system', 'sys'), 'alerta@example.com', 'root66fan@example.com']) { const x = await send(eml({ from: a }), { from: a }); ok(x.order.length === 2, `名字碰巧像机器的，照回：${a}`, x); }
  const x = await fresh({ more: 'Auto-Submitted: no\r\n' }); ok(x.order.length === 2, '写着 Auto-Submitted: no 的是人写的，照回', x);
  // 私人信箱自己加的：不是群发
  for (const id of ['12345678:user:proton', 'i8a9b4c2d:Fastmail', 'rr0801122700000000000000000000000000:zu08011227:ZohoMail']) { const y = await fresh({ more: `Feedback-ID: ${id}\r\n` }); ok(y.order.length === 2, `私人信箱带的 Feedback-ID，照回：${id.slice(0, 24)}`, y); }
}
// ── 一天一封
{
  const a = 'once@example.com', go = (more = '', q = {}) => send(eml({ from: a, more }), { from: a, ...q }), age = ms => mf.dispatchFetch('http://x/age?ms=' + ms), H = 36e5;
  const r = [await go(), await go(), await send(eml({ from: a }), { from: 'Once@Example.com' })];
  ok(r[0].order.length === 2 && r[1].order.length === 1 && r[2].order.length === 1, '同一个人一天只回一封（大小写不同也是同一个），每一封都照转', r.map(x => x.order));
  await age(23 * H); ok((await go()).order.length === 1, '二十三小时后：还不回'); await age(2 * H); ok((await go()).order.length === 2, '过了一天：再写新的一封，再回');
  await age(25 * H); ok((await go('In-Reply-To: <x@y>\r\n')).order.length === 1, '接着上一封往下聊的：第二天也不回'); await age(14 * 24 * H); ok((await go('In-Reply-To: <x@y>\r\n')).order.length === 2, '……两个星期没来信了，再回一封');
  const b = 'two@example.com', both = await Promise.all([1, 2, 3, 4].map(() => send(eml({ from: b }), { from: b }))); ok(both.filter(x => x.order.length === 2).length === 1, '同时来四封，也只回一封', both.map(x => x.order.length));
  const c = 'back@example.com', p = await send(eml({ from: c }), { from: c, rep: 'E_DELIVERY_FAILED' }), s = await send(eml({ from: c }), { from: c }); ok(p.order.length === 2 && !p.reply && s.reply, '没回成的不算回过，下一封照回', [p, s.order]);
  const d = await fresh({ more: 'In-Reply-To: <first@cuven.us>\r\n' }); ok(d.order.length === 2, '头一次写信来、是回我们那封信的：回');
  const book = await (await mf.dispatchFetch('http://x/book')).json(); ok(book.rows.length > 2 && book.rows.every(x => /^[0-9a-f]{32}$/.test(x.who) && Object.keys(x).length === 2) && book.salt === 72, '存下来的只有指纹和时间', book.rows[0]);
}
// ── 标题
{
  const s = async subject => (await fresh({ subject })).reply?.subject, enc = t => `=?utf-8?B?${Buffer.from(t).toString('base64')}?=`;
  ok(await s(enc('Re: 回复：退款')) === 'Re: 退款', '前面叠着的 Re、回复 收成一个', await s(enc('Re: 回复：退款')));
  ok(await s('') === 'We have received your message', '没有标题的：给一个', await s(''));
  const evil = await s(enc('hi\r\nBcc: x@example.com')); ok(!/[\r\n]/.test(evil) && evil.startsWith('Re: hi'), '标题里夹带的换行去掉，塞不进别的头', evil);
  const long = await s(enc('长'.repeat(300))); ok(Array.from(long).length === 164, '太长的标题截短', long.length);
  const two = await s(`${enc('安装以后')}\r\n ${enc('打不开')}`); ok(two === 'Re: 安装以后打不开', '分成两截写的标题接得上', two);
}
await mf.dispose();
console.log(`自动回信：${pass} 通过，${fail} 失败`);
process.exit(fail ? 1 : 0);
