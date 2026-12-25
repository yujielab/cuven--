// captions.cuven.us：没有中文字幕的综艺，把别的语言的字幕翻成简体中文
// （用户要求 2026-12-24「Gemma 4+DeepL 配合 设计一个算法融合翻译」「直接使用融合方案」「直接从英文或其他语言字幕直接→中文」）。
//
// 一次一批，最多 40 句连着的：
//   · DeepL 直译一遍，一两秒，先拿去用；
//   · Gemma 4 先读懂（有谁、梗在哪、哪些叫法要前后一致），再对着原文和直译写最后上屏的那一句；
//   · 交出去之前用代码对一遍：漏了的、留着外文的、丢了数字的，用直译顶上。
// 给 Gemma 的开头：角色、节目卡片（TMDB 的片名、类型、简介、常驻）、这个国家的综艺有什么习惯、这部节目定过的叫法、
// 前一批的原文和定稿、几句示范。记忆只有「叫法」和前一批：让它自己写前情提要试过，写错的会一路错下去。
//
// 每一批一个 Durable Object（CaptionBatch），编号是内容的散列：同一集不管多少人看，只翻一次。
// 额度（CaptionMeter，整个服务一个）：Workers AI 每天免费 10,000 神经元（UTC 零点重来），用到 NEURONS_DAY 就不再叫 Gemma，只给直译；
// DeepL 的免费字数用完了就只靠 Gemma；两样都没有了说没有，App 放原文。不会超出免费额度去花钱。
//
// 接口
//   POST /v1/captions   { lang, lines, show?, prev?, heard?, want } → { key, state, lines?, wait?, last? }
//     lang   原文是什么语言（BCP 47，不知道写 und）；lines：1–40 句，已经去掉标签
//     show   TMDB 上剧集的编号；prev：同一集前一批的 key（接上文用）；heard：手机听写出来的，会有听错的字
//     want   draft：有直译就回；final：等定稿，最多 FINAL_WAIT 秒
//     state  final、draft、none；wait：过几秒再来问；last：今天不会有更好的了，不用再问
//     lines 和问的一一对应：空的是这一句本来就没有话（只有音效），null 是没译成（App 放原文）
//   GET  /v1/health
//
// 登录：App 带 Cuven 的访问令牌，经服务绑定 SECURITY 问账户服务 /v1/me 认人（和房间服务一样，不另存密钥）。
// 不记谁在看什么：存着的只有字幕的原文、译文、节目编号，和账户对不上。日志只写哪一步出了什么错，不写字幕。

const MODEL = '@cf/google/gemma-4-26b-a4b-it';
const VERSION = 1;                      // 提示词大改了就加一：以前翻的不再用
const LINES_MAX = 40, LINE_MAX = 400, TEXT_MAX = 9000, BODY_MAX = 64 * 1024;
const USER_LINES = 3000;                // 一个账户一天最多翻几句新的（翻过的不算）
const NEURONS_DAY = 9500;               // 免费的 10,000 留一点
const ACCOUNT_NEURONS = 3200;           // 一个账户一天最多用掉这么多神经元（约三分之一，一个人占不满）
const NEURONS_BATCH = 60;               // 占位最少按这么多（一批正常用量）
const MAX_TOKENS = 2500;                // 让它写一句一句的，不给它写长文的空间
const NEURON_IN = 9091 / 1e6, NEURON_OUT = 27273 / 1e6;   // 一个字元几个神经元（Gemma 4 26B 的价目）
const estNeurons = chars => Math.ceil(2 * MAX_TOKENS * NEURON_OUT + 2 * chars * NEURON_IN);   // 一批最坏用多少：读、写两趟
const DRAFT_WAIT = 8_000, FINAL_WAIT = 50_000, AI_WAIT = 90_000;
const TRIES = 3;                        // 定稿没做成最多再试几回
const RETRY = 20_000;
const FORGIVE = 6 * 3600_000;           // 没做成的过这么久，又从头算
const TERMS_KEEP = 60;                  // 一部节目最多记几个叫法
const BEFORE = 8;                       // 接上文：前一批最后几句
const CARD_KEEP = 30 * 86400_000;
const KEEP = 180 * 86400_000;           // 这么久没人再要的删掉
const DEEPL_REST = 6 * 3600_000;        // DeepL 说额度用完了：过这么久再试一次
const DAY = 86400_000;

class HttpError extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

const json = (data, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' } });
const sleep = ms => new Promise(r => setTimeout(r, ms));
/** 等一件事，最多等 ms 毫秒；没等到回 undefined（那件事自己接着做） */
const within = (job, ms) => {
  let timer;
  return Promise.race([job, new Promise(r => { timer = setTimeout(r, ms); })]).finally(() => clearTimeout(timer));
};
const hex = async s => [...new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)))].map(b => b.toString(16).padStart(2, '0')).join('');
/** 只写是哪一步、哪一种错：不写字幕，也不写错误的原话 */
const note = (step, e) => console.error('captions:', step, e && (e.status || e.name) || 'error');

const ask = async (ns, name, op, data = {}) => (await ns.get(ns.idFromName(name)).fetch('https://do/' + op, { method: 'POST', body: JSON.stringify(data) })).json();
const batch = (env, key, op, data) => ask(env.BATCH, key, op, data);
const meter = (env, op, data) => ask(env.METER, 'meter', op, data);
const showOf = (env, id, op, data) => ask(env.SHOW, 'show:' + VERSION + ':' + id, op, data);

// MARK: 认人

const KNOWN = new Map();                // 令牌的散列 → 谁、信到什么时候
const KNOWN_FOR = 5 * 60_000;

async function whoami(env, request) {
  const auth = request.headers.get('Authorization') || '';
  if (!/^Bearer\s+\S+/.test(auth)) throw new HttpError(401, 'unauthorized', '请先登录');
  const k = await hex(auth), have = KNOWN.get(k);
  if (have && have.until > Date.now()) return have.id;
  // 账户服务每次认人都会过一遍风控（看 User-Agent、来源 IP）：原样带上这个人设备的。
  // 不带 User-Agent 会被当成「用脚本调接口」直接停用账户，千万别删
  const headers = { Authorization: auth, 'User-Agent': request.headers.get('User-Agent') || 'Cuven' };
  const ip = request.headers.get('CF-Connecting-IP');
  if (ip) headers['CF-Connecting-IP'] = ip;
  let res;
  try { res = await env.SECURITY.fetch('https://security.cuven.us/v1/me', { headers }); } catch { throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试'); }
  if (res.status === 401) throw new HttpError(401, 'unauthorized', '登录已过期，请重新登录');
  const u = res.ok ? (await res.json().catch(() => null))?.user : null;
  if (!u?.id) throw new HttpError(502, 'account_unavailable', '账户服务暂时不可用，请稍后再试');
  if (KNOWN.size > 500) KNOWN.clear();
  KNOWN.set(k, { id: String(u.id), until: Date.now() + KNOWN_FOR });
  return String(u.id);
}

// MARK: 请求

async function body(request) {
  if (Number(request.headers.get('Content-Length') || 0) > BODY_MAX) throw new HttpError(413, 'too_large', '内容太多');
  const t = await request.text();
  if (t.length > BODY_MAX) throw new HttpError(413, 'too_large', '内容太多');
  try { return JSON.parse(t); } catch { throw new HttpError(400, 'bad_request', '请求看不懂'); }
}

/** 一批里只收这几样；对不上的整个不要 */
export function clean(b) {
  const bad = () => { throw new HttpError(400, 'bad_request', '请求看不懂'); };
  if (!b || typeof b !== 'object' || !Array.isArray(b.lines) || !b.lines.length || b.lines.length > LINES_MAX) bad();
  if (!b.lines.every(l => typeof l === 'string')) bad();
  // 换行、控制字符变成空格：一句一行，编号才对得上
  const lines = b.lines.map(l => l.replace(/[\u0000-\u001f\u007f\u2028\u2029|｜]+/g, ' ').replace(/ {2,}/g, ' ').trim());
  if (lines.some(l => l.length > LINE_MAX) || lines.reduce((n, l) => n + l.length, 0) > TEXT_MAX) throw new HttpError(413, 'too_large', '内容太多');
  if (!lines.some(Boolean)) bad();
  const lang = typeof b.lang === 'string' && /^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,3}$/.test(b.lang) ? b.lang.toLowerCase() : bad();
  if (/^(zh|yue|cmn|chi|zho)\b/.test(lang)) throw new HttpError(400, 'chinese', '已经是中文');
  const out = { lang, lines, show: Number.isInteger(b.show) && b.show > 0 && b.show < 1e9 ? b.show : 0, heard: b.heard === true };
  if (typeof b.prev === 'string' && /^[0-9a-f]{32}$/.test(b.prev)) out.prev = b.prev;
  return out;
}

/** 同样的内容、同样的上文，同一个编号。正常接着放时上一批的 key 是定死的，还是一个编号；有人拿编造的上文来带偏，只落到他自己那一份 */
export const keyOf = async i => (await hex(JSON.stringify([VERSION, i.lang, i.show, i.heard, i.lines, i.prev || '']))).slice(0, 32);

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    try {
      if (url.pathname === '/v1/health') return json({ ok: true, service: 'cuven-captions', time: Date.now() });
      if (url.pathname === '/v1/captions' && request.method === 'POST') {
        const uid = await whoami(env, request), b = await body(request), input = clean(b), key = await keyOf(input);
        const r = await batch(env, key, 'ask', { uid, input, want: b.want === 'final' ? 'final' : 'draft' });
        return json({ key, ...r }, r.why === 'too_many' ? 429 : 200);
      }
      return json({ error: 'not_found', message: '没有这个接口' }, 404);
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.code, message: e.message }, e.status);
      note('request', e);
      return json({ error: 'internal', message: '字幕服务出错了，请稍后再试' }, 500);
    }
  },
};

// MARK: 一批（Durable Object）

export class CaptionBatch {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.b = undefined;
    this.drafting = null;
    this.working = null;
  }

  async fetch(request) {
    const op = new URL(request.url).pathname.slice(1), q = await request.json();
    if (this.b === undefined) this.b = await this.ctx.storage.get('b') ?? null;
    if (op === 'ask') return json(await this.ask(q));
    // 后一批来接上文
    if (op === 'look') return json(this.b ? { lines: this.b.lines, zh: this.b.final } : {});
    return json({}, 404);
  }

  async ask({ uid, input, want }) {
    // 用量算在正在要的这个人头上：只在内存里记着，不和字幕存在一起
    // 几个人同一刻要的，算头一个的（和下面的句数一样）
    if (!this.working && !this.opening) this.payer = uid;
    if (!this.b) {
      // 几个人同时要同一批的，只算头一个的
      const leave = await (this.opening ??= meter(this.env, 'take', { uid, lines: input.lines.length }).finally(() => { this.opening = null; }));
      if (!leave.ok) return { state: 'none', why: 'too_many', wait: leave.wait, last: true };
      if (!this.b) {
        this.b = { ...input, draft: null, final: null, tries: 0, used: Date.now() };
        await this.ctx.storage.put('b', this.b);
        await this.ctx.storage.setAlarm(Date.now() + KEEP);
      }
    } else if (Date.now() - this.b.used > 7 * DAY) {
      this.b.used = Date.now();
      await this.ctx.storage.put('b', this.b);
    }
    if (this.b.tries && Date.now() - this.b.failed > FORGIVE) this.b.tries = 0;
    if (!this.b.final) {
      const work = this.start();
      await within(want === 'final' ? work : this.drafting, want === 'final' ? FINAL_WAIT : DRAFT_WAIT);
    }
    return this.answer();
  }

  answer() {
    const b = this.b;
    if (b.final) return { state: 'final', lines: b.final };
    // 直译到底了没有：有直译，或者彻底没有（没钥匙、DeepL 说用完了、它不收）
    const settled = !!b.draft || this.noDraft;
    const tomorrow = this.resting, done = b.tries >= TRIES || !!tomorrow;
    // 定稿这辈子不会有了，可直译还在路上：先别说 last，过几秒再来问，别让客户端歇一整小时
    const last = done && settled;
    const more = last ? { last: true, wait: Math.ceil((tomorrow || RETRY) / 1000) } : { wait: this.working || this.drafting ? 5 : Math.ceil(RETRY / 1000) };
    return b.draft ? { state: 'draft', lines: b.draft, ...more } : { state: 'none', ...more };
  }

  /** 直译和定稿都在做着；没人等着了也接着做完 */
  start() {
    if (!this.b.draft && !this.noDraft && !this.drafting && Date.now() >= (this.quiet || 0)) {
      this.drafting = this.draft().catch(e => note('draft', e)).finally(() => {
        this.drafting = null;
        // 没译成、又不是彻底没有的：一分钟里不再问
        if (!this.b.draft && !this.noDraft) this.quiet = Date.now() + 60_000;
      });
    }
    if (!this.working && this.b.tries < TRIES && Date.now() >= (this.again || 0)) {
      this.working = this.finish().catch(async e => {
        note('final', e);
        this.b.tries++;
        this.b.failed = Date.now();
        this.again = Date.now() + RETRY;
        await this.ctx.storage.put('b', this.b);
      }).finally(() => { this.working = null; });
    }
    const all = Promise.all([this.drafting, this.working]);
    this.ctx.waitUntil(all);
    return all;
  }

  async info() {
    const { show, lang } = this.b;
    this.about ??= show ? showOf(this.env, show, 'card', { id: show }).catch(e => { note('card', e); return {}; }) : Promise.resolve({});
    const s = await this.about;
    return { card: s.card || '', land: s.land || base(lang), terms: s.terms || [] };
  }

  async draft() {
    const terms = (await within(this.terms(), 2000)) || [];
    const d = await deepl(this.env, this.b.lang, this.b.lines, terms);
    if (d === false) { this.noDraft = true; return; }   // 彻底没有（没钥匙、用完了、它不收）
    if (!d) return;                                       // 这回没译成，过会儿可能还行
    this.b.draft = d;
    await this.ctx.storage.put('b', this.b);
  }

  async terms() {
    if (!this.b.show) return [];
    const s = await showOf(this.env, this.b.show, 'terms', {}).catch(() => ({}));
    return s.terms || [];
  }

  async finish() {
    const b = this.b, payer = this.payer, chars = b.lines.join('').length, est = estNeurons(chars);
    const leave = await meter(this.env, 'plan', { uid: payer, est });
    if (!leave.ok) { this.resting = leave.wait; await this.drafting; return; }
    this.resting = 0;
    let used = 0;
    try {
      // 没等到、回空的调用也记账（有 usage 按 usage，没有就按最坏估）：不然额度算少了，超出要付钱
      const call = async (system, user) => { try { const r = await gemma(this.env, system, user); used += r.neurons; return r.text; } catch (e) { used += estNeurons(chars); throw e; } };
      const about = await this.info(), before = b.prev ? await batch(this.env, b.prev, 'look').catch(() => ({})) : {};
      const [notes] = await Promise.all([call(readPrompt(b, about), numbered(b.lines)), this.drafting]);
      const read = readNotes(notes, b);
      const text = await call(writePrompt(b, about, read), writeInput(b, read, before));
      const got = parseRows(text);
      // 一半都没写出来：当没做成，过会儿再试
      const want = b.lines.filter(Boolean).length, have = b.lines.filter((l, i) => l && got[i]).length;
      if (have * 2 < want) throw Object.assign(new Error('short'), { status: 'short' });
      b.final = b.lines.map((l, i) => settle(l, got[i], b.draft?.[i]));
      await this.ctx.storage.put('b', b);
      // 整部节目都照着叫的只记名字：普通的词换个地方就不一定这么译。名字留 30 天，没再出现就忘（CaptionShow.learn）
      const names = read.terms.filter(([a]) => !/^[a-z]/.test(a));
      if (b.show && names.length) await showOf(this.env, b.show, 'learn', { terms: names }).catch(() => {});
    } finally {
      await meter(this.env, 'spent', { uid: payer, held: est, neurons: used }).catch(() => {});
    }
  }

  async alarm() {
    this.b ??= await this.ctx.storage.get('b');
    const left = this.b ? this.b.used + KEEP - Date.now() : 0;
    if (left > DAY) return await this.ctx.storage.setAlarm(Date.now() + left);
    this.b = null;
    await this.ctx.storage.deleteAll();
  }
}

// MARK: 一部节目（Durable Object）：卡片、定过的叫法

export class CaptionShow {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }

  async fetch(request) {
    const op = new URL(request.url).pathname.slice(1), q = await request.json();
    this.s ??= await this.ctx.storage.get('s') ?? { terms: [] };
    if (op === 'card') {
      if (!this.s.at || Date.now() - this.s.at > CARD_KEEP) await (this.looking ??= this.look(q.id).finally(() => { this.looking = null; }));
      return json({ card: this.s.card, land: this.s.land, terms: this.s.terms });
    }
    if (op === 'terms') return json({ terms: this.s.terms });
    if (op === 'learn') {
      const now = Date.now();
      // 三十天没再出现的丢掉：第一批认错的名字不会永远跟着
      this.s.terms = this.s.terms.filter(t => now - (t[2] || now) < 30 * DAY);
      const at = new Map(this.s.terms.map((t, i) => [t[0].toLowerCase(), i]));
      for (const [a, z] of q.terms || []) {
        const k = a.toLowerCase(), i = at.get(k);
        if (i != null) { this.s.terms[i] = [a, z, now]; continue; }   // 先定下的译法不变，只续上时间
        at.set(k, this.s.terms.push([a, z, now]) - 1);
      }
      // 满了丢最久没用到的，而不是不收新的
      if (this.s.terms.length > TERMS_KEEP) this.s.terms = this.s.terms.sort((x, y) => (y[2] || 0) - (x[2] || 0)).slice(0, TERMS_KEEP);
      await this.ctx.storage.put('s', this.s);
    }
    return json({});
  }

  async look(id) {
    const r = await within(fetch(`${this.env.META}/api/tmdb?id=${id}&type=tv&logo=1`, { headers: { 'User-Agent': 'Cuven-Captions' } }), 6000);
    const m = r?.ok ? await r.json().catch(() => null) : null;
    // 没问到：这回没有卡片，过一会儿再问
    if (!m) return;
    Object.assign(this.s, { at: Date.now(), card: cardOf(m), land: landOf(m) });
    await this.ctx.storage.put('s', this.s);
  }
}

// MARK: 额度（Durable Object，整个服务一个）

export class CaptionMeter {
  constructor(ctx) {
    this.ctx = ctx;
    this.held = 0;
  }

  async fetch(request) {
    const op = new URL(request.url).pathname.slice(1), q = await request.json(), now = Date.now(), day = Math.floor(now / DAY);
    this.m ??= await this.ctx.storage.get('m') ?? {};
    // 换了一天，都从头数
    if (this.m.day !== day) this.m = { day, neurons: 0, lines: {}, spent: {}, deepl: this.m.deepl };
    const m = this.m, wait = (day + 1) * DAY - now, secs = Math.ceil(wait / 1000);
    if (op === 'take') {
      const n = (m.lines[q.uid] || 0) + (q.lines || 0);
      if (n > USER_LINES) return json({ ok: false, wait: secs });
      m.lines[q.uid] = n;
    } else if (op === 'plan') {
      const est = Math.max(NEURONS_BATCH, Math.ceil(Number(q.est) || 0));
      // 整个服务一天的量；重启后 held 归零，靠 m.neurons 兜底
      if (m.neurons + this.held + est > NEURONS_DAY) return json({ ok: false, wait });
      // 一个账户一天最多用掉这么多：一个人占不满大家的
      if (q.uid && (m.spent[q.uid] || 0) + est > ACCOUNT_NEURONS) return json({ ok: false, wait });
      this.held += est;
      return json({ ok: true });
    } else if (op === 'spent') {
      this.held = Math.max(0, this.held - Math.ceil(Number(q.held) || 0));
      const used = Math.max(0, Number(q.neurons) || 0);
      m.neurons += used;
      if (q.uid) m.spent[q.uid] = (m.spent[q.uid] || 0) + used;
    } else if (op === 'deepl') {
      if (q.out) m.deepl = now + DEEPL_REST;
      else return json({ ok: !(m.deepl > now) });
    }
    await this.ctx.storage.put('m', m);
    return json({ ok: true });
  }
}

// MARK: DeepL

const base = lang => lang.split('-')[0];
const xmlOut = s => s.replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]));
const xmlIn = s => s.replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;|&apos;/g, "'").replace(/&amp;/g, '&').replace(/\s+/g, ' ').trim();

/** 整批放在一份 XML 里一起译：分开译的话前后接不上。没有译成的是 null */
export async function deepl(env, lang, lines, terms) {
  const key = (env.DEEPL_KEY || '').trim();
  if (!key) return false;
  if (!(await meter(env, 'deepl', {})).ok) return false;
  const names = terms.map(([a, z]) => `${a}=${z}`), style = ['口语化，像中文综艺字幕，短'];
  let line = '';
  // 一条最多三百个字
  for (const n of names) { if (line.length + n.length > 280) break; line += (line ? '，' : '人名、叫法：') + n; }
  if (line) style.push(line);
  const ask = { target_lang: 'ZH-HANS', tag_handling: 'xml', text: [lines.map((l, i) => (l ? `<p id="${i}">${xmlOut(l)}</p>` : '')).join('')] };
  if (lang !== 'und') ask.source_lang = base(lang).toUpperCase();
  const go = extra => within(fetch(`https://${key.endsWith(':fx') ? 'api-free' : 'api'}.deepl.com/v2/translate`, {
    method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'DeepL-Auth-Key ' + key }, body: JSON.stringify({ ...ask, ...extra }),
  }), 20_000);
  let r = await go({ model_type: 'quality_optimized', custom_instructions: style });
  // 有的语言不认「怎么译」那几句：不带着再来一次
  if (r?.status === 400) r = await go({});
  if (r?.status === 456) { await meter(env, 'deepl', { out: true }); return false; }
  if (!r?.ok) { note('deepl', { status: r?.status || 'timeout' }); return r && r.status >= 400 && r.status < 500 && r.status !== 429 ? false : null; }
  const text = (await r.json().catch(() => null))?.translations?.[0]?.text;
  if (typeof text !== 'string') return null;
  const got = {};
  for (const m of text.matchAll(/<p id="(\d+)">([\s\S]*?)<\/p>/g)) got[m[1]] = xmlIn(m[2]);
  return lines.map((l, i) => (l ? unlabel(l, got[i] || '') || null : ''));
}

// MARK: Gemma

async function gemma(env, system, user) {
  const go = async () => {
    const r = await within(env.AI.run(MODEL, {
      messages: [{ role: 'system', content: system }, { role: 'user', content: user }],
      temperature: 0.3, max_tokens: MAX_TOKENS, chat_template_kwargs: { enable_thinking: false },
    }), AI_WAIT);
    const text = r?.choices?.[0]?.message?.content ?? r?.response, u = r?.usage || {};
    if (typeof text !== 'string' || !text.trim()) throw Object.assign(new Error('empty'), { status: r ? 'empty' : 'timeout' });
    return { text, neurons: u.neurons || (u.prompt_tokens || 0) * NEURON_IN + (u.completion_tokens || 0) * NEURON_OUT };
  };
  try { return await go(); } catch (e) {
    note('gemma', e);
    if (e.status === 'timeout') throw e;   // 等太久多半是它忙，马上重来只会雪上加霜
    await sleep(1500);
    return await go();
  }
}

// MARK: 提示词

const LANGS = { en: '英语', ko: '韩语', ja: '日语', th: '泰语', es: '西班牙语', fr: '法语', de: '德语', pt: '葡萄牙语', it: '意大利语', ru: '俄语', vi: '越南语', id: '印尼语', ms: '马来语', ar: '阿拉伯语', tr: '土耳其语', nl: '荷兰语', sv: '瑞典语', da: '丹麦语', nb: '挪威语', no: '挪威语', fi: '芬兰语', pl: '波兰语', hi: '印地语', tl: '他加禄语', fil: '他加禄语' };
const said = lang => LANGS[base(lang)] || '外语';

const ROLE = {
  ko: '你是做了十五年韩国综艺的老字幕，看过上千期，成员一开口就知道谁要倒霉。',
  ja: '你是做了十五年日本综艺的老字幕，装傻、吐槽、冷场一听就懂，关西腔也难不倒你。',
  en: '你是做了十五年英美综艺的老字幕，英国人的阴阳怪气、美国人的夸张都摸得透。',
};
const ROLE_ANY = '你是做了十五年各国综艺的老字幕。', ROLE_ALL = '观众都是冲着你的字幕来的：短、准、有味儿，像身边的朋友在说话。你最烦翻译腔。';

/** 哪个国家的节目，有什么习惯 */
const HABITS = {
  ko: '韩国综艺：不是亲戚也叫哥、姐，最小的叫老幺，对导演、编剧、前辈很客气，译成中文里自然的叫法。年纪小的突然毕恭毕敬，多半是在讨好、求饶或者挖苦。输了就没饭吃、睡外面、受罚；大家互相拆台，吹牛的马上被打脸，同一句大话会反复拿出来笑。',
  ja: '日本综艺：搞笑组合一个装傻、一个吐槽。装傻的一本正经说歪理，吐槽的马上顶回去，要短、要冲，像「哪有啊！」「你够了」「关那个什么事」。关西腔译成冲一点的普通话，不用方言。很客气的话有时是反话，道歉常是打圆场。',
  en: '英美综艺：英国人爱用客气话挖苦，lovely、cheers、bless、to be fair 常是反话；love、darling、sweetheart、mate 是随口叫的，译成「亲爱的」「哥们」或者省掉。美国人夸张直接。话说一半就停，是说不下去了或者心虚。双关常拿食物、天气、交通开涮。',
};
/** 各种语言的行话。节目是韩国的、字幕是英文的，也照字幕的语言给 */
const WORDS = {
  ko: '행님、형、오빠＝哥，누나、언니＝姐，막내＝老幺，선배님＝前辈，PD님、감독님＝导演，분량＝镜头，통편집＝整段剪掉，본방 사수＝锁定首播，예능감＝综艺感，몰카＝整蛊，오디오 물리다＝几个人抢着说，사다리 타기＝画鬼脚，대박＝绝了，실화냐＝真的假的，콜＝成交，땡＝错／时间到，헐＝啊这，인정＝服，노답＝没救了',
  ja: '番宣＝来宣传作品，カンペ＝提词板，巻いて＝抓紧时间，押してる＝超时了，前室＝候场室，尺＝时长，ロケ＝外景，スベる＝冷场，オチ＝包袱，ネタ＝段子（在寿司店是鱼料），ドッキリ＝整蛊，罰ゲーム＝惩罚，ノーカン＝不算，ガチ＝来真的，逆張り＝反着押，うまい＝接得妙（不一定是好吃）',
  en: "I'm dead＝笑死，no cap＝真的，roast＝损人，dude、bro、man＝哥们，my bad＝怪我，here we go＝又来了，he's toast＝他完了，that's on me＝这事怪我，on the clock＝计时开始，confessional＝单独采访，eliminated＝淘汰，shotgun＝抢副驾",
};
/** 示范：别的节目里的几句，学味道用 */
const SHOTS = {
  ko: ['전문가님, 그거 문 아니고 벽이에요. → 专家老师，那是墙，不是门', '봤지? 이게 바로 실력이야, 실력. → 看见没？这就叫实力', '와, 대단하시다. 소 뒷걸음질 치다 쥐 잡으셨네. → 哇，真厉害，瞎猫碰上死耗子', '아니, 열쇠를 찾으랬더니 왜 열을 세고 있어요? → 让你找钥匙，你数数是要死啊？', '야, 피디야, 힌트 하나 줘봐. 아니... 주십시오, 피디님. → 喂导演，给个提示！…求您了导演'],
  ja: ['おう、ええよ。わし、若い頃この辺の女の子みんな泣かしとったからな → 行啊，想当年这条街的姑娘都为我哭', '借金でやろ？ → 是被你借钱借哭的吧？', '自分の話やのに「知らんけど」て何やねん → 你自己的事，什么叫“我瞎说的啊”', 'お父さん、後ろ後ろ！奥さん、めっちゃ笑顔で立ってはるで → 大叔，看后面！你太太笑得可灿烂了', '…いや、今も世界一べっぴんです。どうか、どうか撮り直してください → ……我老婆天下第一美！求您重拍一条吧'],
  en: ["Relax, everyone. I've done forty of these. → 都别慌，我可是刷过四十个密室的人", 'Forty? You got lost in the car park. → 四十个？你刚在停车场都迷路了', "Mate, it's an escape room. It's hardly going to be open, is it? → 兄弟，这是密室，门还能开着？", "Brilliant. Twenty minutes in and we've found a sock. → 真棒，二十分钟，就找着一只袜子", 'Priya, my darling, my angel, would you please ask them for a clue? → 普丽娅，好姐姐，求您去要个提示呗'],
};

const LANDS = { KR: 'ko', JP: 'ja', US: 'en', GB: 'en', AU: 'en', CA: 'en', NZ: 'en', IE: 'en' };
const PLACES = { KR: '韩国', JP: '日本', US: '美国', GB: '英国', AU: '澳大利亚', CA: '加拿大', NZ: '新西兰', IE: '爱尔兰', TH: '泰国', FR: '法国', DE: '德国', ES: '西班牙', IT: '意大利', BR: '巴西', IN: '印度', NL: '荷兰', SE: '瑞典' };
const flat = (s, n) => String(s ?? '').replace(/\s+/g, ' ').trim().slice(0, n);

/** 哪个国家的节目：看出品地，没有就看原声是什么语言 */
export const landOf = m => (Array.isArray(m.origin_country) ? m.origin_country : []).map(c => LANDS[c]).find(Boolean) || flat(m.original_language, 3).toLowerCase() || '';

/** 节目卡片：片名、哪国、类型、简介、常驻 */
export function cardOf(m) {
  const title = flat(m.title, 60), own = flat(m.original_title, 60), out = [];
  const place = (Array.isArray(m.origin_country) ? m.origin_country : []).map(c => PLACES[c]).filter(Boolean).slice(0, 2).join('、');
  const kinds = (Array.isArray(m.genres) ? m.genres : []).filter(g => typeof g === 'string').slice(0, 4).join('、');
  if (title || own) out.push(`《${title || own}》${own && own !== title ? `（原名 ${own}）` : ''}${place || kinds ? '，' + place + kinds + '节目' : ''}。`);
  if (m.overview) out.push('讲的是：' + flat(m.overview, 220));
  const cast = (Array.isArray(m.cast) ? m.cast : []).map(c => flat(c?.name, 30)).filter(Boolean).slice(0, 10);
  if (cast.length) out.push('常驻：' + cast.join('、') + '。');
  return out.join('\n');
}

const opening = (b, a) => [
  (ROLE[a.land] || ROLE[base(b.lang)] || ROLE_ANY) + ROLE_ALL,
  a.card || HABITS[a.land] ? '先看清楚这是什么节目，后面都按它来理解：\n' + [a.card, HABITS[a.land]].filter(Boolean).join('\n') : '',
  WORDS[base(b.lang)] ? '常见的说法：' + WORDS[base(b.lang)] + '。' : '',
].filter(Boolean).join('\n');

const numbered = lines => lines.map((l, i) => (l ? `${i}|${l}` : '')).filter(Boolean).join('\n');
const known = a => a.terms.slice(0, 40).map(([x, z]) => `${x}＝${z}`).join('，') || '还没有';

/** ① 读懂。听写出来的先把听错的字改过来 */
export function readPrompt(b, a) {
  const fix = b.heard
    ? `下面是一段${said(b.lang)}综艺对白的语音识别结果，按先后编号：不写是谁说的，有几处听错了（同音、近音的词，人名写成了普通词，词断错了）。先通读，弄清楚在说什么、谁在跟谁说话，把听错的地方按前后文想明白，再写下面四样，别的不写：\n#句\n编号|这一句本来说的话（没听错的照抄，还是${said(b.lang)}）\n`
    : `下面是一段${said(b.lang)}综艺字幕，按先后编号。先通读，弄清楚在说什么、谁在跟谁说话，再写下面三样给翻译用，别的不写：\n`;
  return opening(b, a) + '\n\n' + fix + `#人物
名字|身份、跟谁一伙、什么脾气|中文里该是什么口气
#梗
第几句（几句的用逗号隔开）|好笑在哪，接的是前面什么|中文怎么说才好笑
#叫法
原文|中文（人名、节目名、环节、外号、反复出现的说法；一样只写一次，照已经定好的来）
每样最多 8 行，没有的空着。已经定好的叫法：${known(a)}`;
}

/** ② 写。直译只供核对 */
export function writePrompt(b, a, r) {
  const shots = SHOTS[base(b.lang)] || SHOTS.en, terms = [...a.terms.slice(0, 40), ...r.terms].map(([x, z]) => `${x}＝${z}`);
  return opening(b, a) + `

你来写最后上屏的简体中文字幕。每一句有：原文；直译＝机器译的初稿（意思多半是准的，但生硬、丢笑点，双关、人名、省掉的主语有时会错，和原文对不上时信原文）。
- 意思以原文和前后文为准。先看懂谁在跟谁说话、是在损人还是求人，再下笔。俚语、反话、固定说法译成中国人平时真会这么说的话，不照字面。
- 双关、谐音、反复出现的梗：照下面「梗」里的思路，前后用同一个说法；中文里不成立的，换成一样好笑的说法。不加括号，不解释。
- 口语、短、有情绪，一句尽量不超过 18 个字；能省的主语、「的」「了」「一下」都省掉；不要「您」「将」「进行」「非常」这类书面话，除非人物故意客气。
- 数字、名字、结果、谁对谁，一个都不能丢。食物、职业、节目里的叫法用中国人常用的，不留外文。
- 原文开头的「名字:」是告诉你谁在说话，译文里不写。只有音效、动作说明的那一句，写「-」。
- 一句对一句，编号不变，不合并、不漏。一句话拆在连着的几个编号里的，译文也照着拆开，连起来要通顺。
人物：${r.who.length ? '\n' + r.who.join('\n') : '没写'}
梗：${r.gags.length ? '\n' + r.gags.join('\n') : '没有'}
叫法：${terms.length ? [...new Set(terms)].join('，') : '没有'}
示范（别的节目的，学它的味道）：
${shots.join('\n')}

每句一行，写成「编号|字幕」，别的都不写。`;
}

/** ②的正文：前一批最后几句（接上文），要写的这些。听写的、改过字的那几句不带直译：直译照的是听错的字 */
export function writeInput(b, r, before) {
  const n = before.lines?.length || 0, old = [];
  for (let i = Math.max(0, n - BEFORE); i < n; i++) if (before.lines[i]) old.push(before.lines[i] + (before.zh?.[i] ? ' → ' + before.zh[i] : ''));
  const rows = b.lines.map((l, i) => {
    if (!l) return '';
    const now = r.lines[i] || l, d = now === l ? b.draft?.[i] : '';
    return `${i}|原文：${now}` + (d ? `｜直译：${d}` : '');
  }).filter(Boolean);
  return (old.length ? `前面刚放过的，只供接上文，不要写：\n${old.join('\n')}\n\n要写的：\n` : '') + rows.join('\n');
}

// MARK: 看它写了什么

/** 「编号|字幕」一行一句 */
export function parseRows(text) {
  const out = {};
  for (const l of String(text || '').split('\n')) {
    const m = /^\s*[[（(]?(\d{1,3})[\]）)]?\s*[|｜:：.、]\s*(.+?)\s*$/.exec(l);
    if (m && out[m[1]] === undefined) out[m[1]] = m[2];
  }
  return out;
}

const plain = s => s.toLowerCase().replace(/[\s\p{P}\p{S}]+/gu, '');
/** 两句有多像（0…1）：两个字两个字地比 */
export function alike(a, b) {
  const pairs = s => { const p = plain(s), m = new Map(); for (let i = 0; i < p.length - 1; i++) m.set(p.slice(i, i + 2), (m.get(p.slice(i, i + 2)) || 0) + 1); return [m, Math.max(0, p.length - 1)]; };
  const [x, n] = pairs(a), [y, k] = pairs(b);
  if (!n || !k) return plain(a) === plain(b) ? 1 : 0;
  let hit = 0;
  for (const [g, c] of x) hit += Math.min(c, y.get(g) || 0);
  return 2 * hit / (n + k);
}

export function readNotes(text, b) {
  const part = {};
  let now = null;
  for (const l of String(text || '').split('\n')) {
    const h = /^\s*#+\s*(句|人物|梗|叫法)/.exec(l);
    if (h) { now = part[h[1]] ??= []; continue; }
    if (now && l.trim()) now.push(l.trim());
  }
  // 有时把格式那一行也抄了一遍
  const list = (k, n) => (part[k] || []).filter(l => l.split(/[|｜]/).length > n && !/^(名字|原文|第几句|编号)/.test(l)).slice(0, 8).map(l => l.slice(0, 160));
  const rows = b.heard ? parseRows((part['句'] || []).join('\n')) : {};
  return {
    // 改过的和听到的差得太远：多半串了行，不要
    lines: b.lines.map((l, i) => (l && rows[i] && alike(l, rows[i]) >= 0.45 ? rows[i].slice(0, LINE_MAX) : l)),
    who: list('人物', 1),
    gags: list('梗', 2).map(l => '第 ' + l.replace(/[|｜]/, ' 句：').replace(/[|｜]/, ' 可以说：')),
    terms: list('叫法', 1).map(l => l.split(/[|｜]/).map(x => x.replace(/（[^）]*）|\([^)]*\)/g, '').trim()).slice(0, 2)).filter(([a, z]) => a && z && a.length <= 40 && /^[\p{Script=Han}·]{2,8}$/u.test(z)),
  };
}

/** 译文里有没有不该有的：别的文字，或者整句没译 */
export function isForeign(z) {
  if (/[\u3040-\u30fa\u30fd-\u30ff\uac00-\ud7af\u0e00-\u0e7f\u0400-\u04ff\u0600-\u06ff]/.test(z)) return true;
  const han = (z.match(/\p{Script=Han}/gu) || []).length, words = z.match(/[A-Za-z]{2,}/g) || [];
  return words.length >= 3 && words.join('').length > han * 2;
}

const DIGITS = { 零: 0, 〇: 0, 一: 1, 二: 2, 两: 2, 三: 3, 四: 4, 五: 5, 六: 6, 七: 7, 八: 8, 九: 9 };
/** 原文里两位以上的数字，译文里没有（阿拉伯数字、一个个写的汉字、几十几百几万都算有） */
export function lostNumber(l, z) {
  const spoken = z.replace(/[零〇一二两三四五六七八九]/g, c => DIGITS[c]);
  return (l.replace(/(\d),(?=\d{3})/g, '$1').match(/\d{2,}/g) || []).some(n => !z.replace(/,/g, '').includes(n) && !spoken.includes(n) && !/[十百千万亿半]/.test(z));
}

/** 原文开头是「名字: 」才剥（全大写、至多三个首字母大写的词、或八个字以内的韩日文；冒号后面不是数字，时间、比分、任务不算） */
const nameLabel = /^(?:[A-Z][A-Z0-9 .'’-]{0,23}|(?:[\p{Lu}][\p{L}'’-]*[ ]){0,2}[\p{Lu}][\p{L}'’-]*|[\p{Script=Hangul}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Han}]{1,8})[:：](?!\d)\s*\S/u;
const unlabel = (l, z) => (nameLabel.test(l) ? z.replace(/^[^:：]{1,16}[:：](?!\d)\s*/, '') : z);
const tidy = s => String(s || '').replace(/^\s*(字幕|译文|定稿)\s*[:：]\s*/, '').replace(/^[「『“"]([^「」『』“”"]*)[」』”"]$/, '$1').trim();

/** 最后上屏的那一句：写的那一句过得去就用它，不然用直译；都不行是 null */
export function settle(l, got, draft) {
  if (!l) return '';
  const raw = tidy(got);
  if (/^[-—–]+$/.test(raw)) return '';
  // 「- 」是两个人各说一句时才有的
  const z = /^[-—–]/.test(l) ? raw : raw.replace(/^[-—–]+\s*(?=\p{Script=Han})/u, ''), d = draft && !isForeign(draft) ? draft : null;
  if (!z || isForeign(z) || z.length > 60) return d;
  return d && lostNumber(l, z) && !lostNumber(l, d) ? d : z;
}
