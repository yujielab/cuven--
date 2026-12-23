// 小函数的输入和 Worker 的答案：字幕清洗的正则（JS 的正则换成 ICU 最容易走样）、字幕文件解析、RPU 改写、解压、数字格式
import zlib from 'node:zlib';
import { dice } from './mkv.mjs';
import { rpu } from './samples.mjs';
import { inside } from './worker.mjs';

const LISTS = 'SUB_RULES.map(([re, w, lead]) => [re.source, re.flags, String(w), lead ? "1" : "0"])';
const SINGLE = '[SUB_ROLE_COLON, SUB_ROLE_HEAD, SUB_ROLE_GAP, SUB_ROLE_GAP3, SUB_GROUP_LINE, SUB_DRAW, SUB_TALK, SUB_MARK_SHAPE, SUB_SPACED_ONLY, SUB_STOP, SUB_SAY, SUB_STAFF_STYLE]';

// ── 照着一条正则造一个多半能中的串 ──
// 只认这些规则用到的写法；前后断言当空串（造出来的不一定中，两边答案一样就行）

function parse(src) {
  let p = 0;
  const alt = () => { const out = [seq()]; while (src[p] === '|') { p++; out.push(seq()); } return { alt: out }; };
  const seq = () => { const out = []; while (p < src.length && src[p] !== '|' && src[p] !== ')') out.push(times(atom())); return { seq: out }; };
  const escape = () => {
    const c = src[p++];
    if (c === 'u') { const v = parseInt(src.slice(p, p + 4), 16); p += 4; return [[v, v]]; }
    return { d: [[48, 57]], w: [[48, 57], [65, 90], [97, 122], [95, 95]], s: [[32, 32], [9, 9], [0x3000, 0x3000], [32, 32]], S: [[33, 126], [0x4E00, 0x4E40]], D: [[97, 122]], W: [[32, 47]], n: [[10, 10]], t: [[9, 9]],
      b: null, B: null }[c] ?? (c === 'b' || c === 'B' ? null : [[c.charCodeAt(0), c.charCodeAt(0)]]);
  };
  const atom = () => {
    const c = src[p++];
    if (c === '(') {
      let empty = false;
      if (src[p] === '?') { empty = /^\?(?:[=!]|<[=!])/.test(src.slice(p)); p += src[p + 1] === '<' ? 3 : 2; }
      const g = alt();
      p++;
      return empty ? { seq: [] } : g;
    }
    if (c === '[') {
      const not = src[p] === '^', set = [];
      if (not) p++;
      while (src[p] !== ']') {
        let r = src[p] === '\\' ? (p++, escape()) : [[src.charCodeAt(p), src.charCodeAt(p++)]];
        if (src[p] === '-' && src[p + 1] !== ']' && r?.length === 1) { p++; const e = src[p] === '\\' ? (p++, escape())[0][0] : src.charCodeAt(p++); r = [[r[0][0], e]]; }
        set.push(...(r || []));
      }
      p++;
      return { set: not ? [[97, 122], [0x4E00, 0x4E40], [48, 57]].filter(([a, b]) => !set.some(([x, y]) => x <= b && a <= y)).concat([[36, 36]]) : set };
    }
    if (c === '\\') { const r = escape(); return r ? { set: r } : { seq: [] }; }
    if (c === '^' || c === '$') return { seq: [] };
    if (c === '.') return { set: [[97, 122], [0x4E00, 0x4E40], [32, 32]] };
    return { set: [[c.charCodeAt(0), c.charCodeAt(0)]] };
  };
  const times = a => {
    let m, lo = 1, hi = 1;
    if (src[p] === '*') { p++; lo = 0; hi = 4; } else if (src[p] === '+') { p++; hi = 4; } else if (src[p] === '?') { p++; lo = 0; }
    else if ((m = /^\{(\d+)(,?)(\d*)\}/.exec(src.slice(p)))) { p += m[0].length; lo = +m[1]; hi = m[3] ? +m[3] : m[2] ? lo + 3 : lo; } else return a;
    if (src[p] === '?') p++;
    return { of: a, lo, hi };
  };
  return alt();
}
function say(n, d) {
  if (n.alt) return say(d.pick(n.alt), d);
  if (n.seq) return n.seq.map(x => say(x, d)).join('');
  if (n.of) return Array.from({ length: n.lo + d.int(Math.min(n.hi - n.lo, 12) + 1) }, () => say(n.of, d)).join('');
  const [a, b] = d.pick(n.set);
  return String.fromCharCode(a + d.int(b - a + 1));
}

const WORDS = ['翻译', '校对', '字幕', '张三', 'www.example.com', '@name', '你好吗', '？', '。', '，', '！', 'Hello', 'the', 'Translated by', '仅供学习', '加入我们', 'QQ群', '123456', '～', '★', '[', ']', '<i>', '</i>',
  '&amp;', '&', '<', '>', '-->', '\\N', '\\h', '{\\an8}', '{\\i1}', '{\\i0}', '{\\b1}', '{\\pos(1,2)}', '{\\p1}', '{', '}', '\\', ' ', ' ', '　', '\u00A0', '\u200B', 'ＷＷＷ．ＡＢ．ＣＯＭ', '翻 译', '海 报', '- ', '—', '…', '♪',
  '\uFFFD', 'I\'m', 'yeah', 'ſ', 'K', 'İ', 'ß', 'É', '\t', '\u0085', '\u2028', '\uFEFF', '\u{1F600}', '(', ')', '：', ':', 'm 0 0 l 100 0 ', '#', 'https://t.cn/abc', '.', '1', 'A', '后期', '制作', '出品'];

const mess = (d, n) => Array.from({ length: 1 + d.int(n) }, () => d.pick(WORDS)).join('');
/** 在串上动一刀：大小写、多一个字、少一个字、前后加东西 */
function nick(s, d) {
  const i = d.int(s.length + 1);
  return d.pick([() => s, () => s.toUpperCase(), () => s.toLowerCase(), () => s.slice(0, i) + d.pick(WORDS) + s.slice(i), () => s.slice(0, i) + s.slice(i + 1), () => d.pick(WORDS) + s, () => s + d.pick(WORDS), () => ` ${s} `, () => `【${s}】`,
    () => [...s].map(c => (c > ' ' && c <= '~' && d.hit(0.5) ? String.fromCharCode(c.charCodeAt(0) + 0xFEE0) : c)).join('')])();
}

// ── 整份字幕文件 ──

// 署名卡：几条挨着、互相作证才删的那种（只有职位的一条，名字另起一条）
const CREDITS = ['翻译 张三', '校对 李四', '时间轴 王五', '压制 赵六', '后期 孙七', '特效 郑十', '翻 译', '校 对', '翻译', '张三 李四', '张三', '字幕：某某', '总监 吴九', '制作 @someone', 'Translated by John', 'Subtitles by', 'John Smith', '翻译\n张三',
  '校对 李四\n你在哪里？', '感谢观看', '某某字幕组', 'someone@mail.com', '我们走吧。'];

const FORMAT = 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text';

function file(d, make) {
  const ass = d.hit(0.4), vtt = !ass && d.hit(0.3), n = 1 + d.int(60), lines = [], mark = make();
  const stamp = (t, f) => { const h = Math.floor(t / 3600), m = Math.floor(t / 60) % 60, s = Math.floor(t) % 60, ms = Math.floor(t * 1000) % 1000, p = v => String(v).padStart(2, '0');
    return f === 'ass' ? `${h}:${p(m)}:${p(s)}.${p(Math.floor(ms / 10))}` : `${f === 'vtt' && !h ? '' : p(h) + ':'}${p(m)}:${p(s)}${f === 'vtt' ? '.' : ','}${String(ms).padStart(3, '0')}`; };
  // 写坏的时间：多一位、少一位、夹了空格
  const odd = s => { if (d.hit(0.95)) return s; const i = d.int(s.length + 1); return d.pick([() => s.slice(0, i) + d.int(10) + s.slice(i), () => s.slice(0, i) + s.slice(i + 1), () => s.slice(0, i) + d.pick([' ', '.', ':', '-']) + s.slice(i)])(); };
  const cards = d.hit(0.4);
  const talk = () => (cards && d.hit(0.6) ? d.pick(CREDITS) : d.hit(0.15) ? mark : d.hit(0.4) ? d.pick(['你在哪里？', '我不知道，', 'where are you going', 'I said no.', '走吧。', '- 好的\n- 谢谢']) : d.hit(0.5) ? make() : mess(d, 4));
  let t = d.num() * 20;
  const eol = d.pick(['\n', '\n', '\r\n', '\r']);
  if (ass) lines.push('[Script Info]', 'Title: x', '', '[V4+ Styles]', 'Format: Name', 'Style: Default', '', d.pick(['[Events]', '[events]']),
    d.pick([FORMAT, FORMAT, 'Format: Start,End,Style,Text', 'Format: Marked, Start, End, Style, Actor, Text']));
  else if (vtt) lines.push('WEBVTT - x', '');
  const cols = ass ? lines[lines.length - 1].slice(8).split(',').map(x => x.trim().toLowerCase()) : null;
  // 没写 Format 的按标准的顺序
  if (ass && lines[lines.length - 1] === FORMAT && d.hit(0.3)) lines.pop();
  for (let i = 0, len = 3; i < n; i++) {
    if (!cards || d.hit(0.4)) len = d.pick([0.5, 1, 2.2, 3, 9, 0]);
    const a = t, b = t + len;
    t += d.hit(cards ? 0.4 : 0.2) ? 0 : d.pick([0.4, 1, 3, 11, 60, 200]) * d.num() + (d.hit(0.6) ? len : 0);
    const text = talk();
    if (ass) lines.push(`${d.hit(0.95) ? 'Dialogue' : 'Comment'}: ` + cols.map(c => ({ start: odd(stamp(a, 'ass')), end: odd(stamp(b, 'ass')), style: d.pick(['Default', 'Default', 'Staff', '字幕组', 'Note']), name: d.pick(['', '', 'Credits']), actor: '',
      text: text.replace(/\n/g, d.pick(['\\N', '\\n'])) })[c] ?? '0').join(','));
    else lines.push(...(d.hit(0.9) ? [String(i + 1)] : []), `${odd(stamp(a, vtt ? 'vtt' : 'srt'))}${d.pick([' --> ', ' --> ', ' -->  ', '-->', ' -> '])}${odd(stamp(b, vtt ? 'vtt' : 'srt'))}${vtt && d.hit(0.3) ? ' line:0% align:start' : ''}`, ...text.split('\n'), ...(d.hit(0.95) ? [''] : []));
  }
  return { ext: ass ? d.pick(['ass', 'ssa']) : vtt ? 'vtt' : 'srt', text: lines.join(eol) };
}
/** 双字节编码：把每一对字节解一遍，倒过来就是编码表。有编不了的字回 null */
const tables = {};
function legacy(s, name) {
  const table = tables[name] ||= (() => {
    const m = new Map(), t = new TextDecoder(name);
    for (let a = 0x81; a < 0xFF; a++) for (let b = 0x40; b < 0xFF; b++) { const c = t.decode(Uint8Array.of(a, b)); if (c.length === 1 && c !== '\uFFFD' && !m.has(c)) m.set(c, [a, b]); }
    return m;
  })(), out = [];
  for (const c of s) { if (c < '\x80') out.push(c.charCodeAt(0)); else if (table.has(c)) out.push(...table.get(c)); else return null; }
  return Buffer.from(out);
}
function encode(s, d) {
  const le = Buffer.from(s, 'utf16le');
  return d.pick([() => Buffer.from(s), () => legacy(s, 'gb18030') || Buffer.from(s), () => Buffer.from('\uFEFF' + s), () => Buffer.concat([Buffer.from([0xFF, 0xFE]), le]), () => Buffer.concat([Buffer.from([0xFE, 0xFF]), Buffer.from(le).swap16()])])();
}
// Worker 不认、这边多认的几种：答案是同一份内容写成 UTF-8 时的
const KANA = ['どこにいるの？', 'わたしは知らない。', 'さあ、行こう。', 'ありがとうございます。', '彼はもう帰ってしまった'], TRAD = ['你在哪裡？我們都在等你。', '我不知道這是為什麼，他們沒有說。', '這個時候我們應該怎麼樣？', '對不起，我來晚了，請你過來。', '他說的都是對的，你也要小心。'];

/** 一批调用：[名字, 输入, 答案]；答案是函数的，拿 Swift 的回答自己判 */
export function make(X, count, seed) {
  const d = dice(seed), out = [], add = (op, input, answer) => out.push([`${out.length} ${op}`, Buffer.isBuffer(input) ? input : Buffer.from(input), answer]);
  const lists = [...inside(X, `[...${LISTS}, ...${SINGLE}.map(re => [re.source, re.flags])]`)].map(x => [...x]);
  add('rules', '', got => {
    const mine = JSON.parse(got), norm = s => s.replace(/\\\//g, '/');
    const bad = mine.findIndex((m, i) => m[4] !== 'ok' || norm(m[0]) !== norm(lists[i]?.[0] || '') || m[1].replace('g', '') !== lists[i][1].replace('g', '') || (lists[i][2] && (m[2] !== lists[i][2] || m[3] !== lists[i][3])));
    return mine.length !== lists.length ? `条数 ${mine.length} / ${lists.length}` : bad >= 0 ? `第 ${bad} 条不一样：${JSON.stringify(mine[bad])} / ${JSON.stringify(lists[bad])}` : '';
  });
  const trees = lists.map(([src]) => parse(src));
  const sample = () => say(d.pick(trees), d);
  const rules = inside(X, 'SUB_RULES').map(r => r[0]);
  const ascii = s => s.toWellFormed();
  // 每条规则都造够
  for (let i = 0; i < trees.length * 6 + count; i++) {
    const s = ascii(nick(i < trees.length * 6 ? say(trees[i % trees.length], d) : d.hit(0.6) ? sample() : mess(d, 8), d));
    add('match', s, rules.map(re => (re.test(s) ? 1 : 0)).join(''));
    const cont = d.int(2), line = s.replace(/\n/g, ' '), x = X.subLineInfo(line, !!cont);
    add(`score ${cont}`, line, `${x.n} ${x.role} ${x.head} ${x.t}`);
  }
  for (let i = 0; i < count; i++) {
    const s = ascii(mess(d, 14)), a = X.hlsAssText(s), u = X.subUnAss(s);
    if (/[\u0001\u0002]/.test(s)) continue;
    add('escape', s, X.hlsVttEscape(s));
    add('ass', s, (a.settings ? '^' : '-') + a.text);
    add('plain', s, (u.top ? '^' : '-') + u.text);
  }
  for (let i = 0; i < count / 2; i++) {
    const f = file(d, () => ascii(nick(sample(), d)).replace(/\n/g, ' ')), bytes = encode(ascii(f.text), d), dur = d.pick([0, 0, 600, 5400]);
    const cues = X.subClean(X.hlsParseSubFile(X.decodeSubtitleBytes(new Uint8Array(bytes)), '.' + f.ext), dur);
    add(`parse ${f.ext} ${dur}`, bytes, cues.map(c => `${Math.round(c.s * 1000)} ${Math.round(c.e * 1000)} [${c.settings || ''}] ${c.text}\n`).join(''));
  }
  for (let i = 0; i < count / 8; i++) {
    const [say, code] = d.pick([[TRAD, 'big5'], [KANA, 'shift_jis'], [[...KANA, ...TRAD, 'Hello there, my friend.', '走吧。'], 'utf-16']]);
    let t = 0;
    const s = Array.from({ length: 4 + d.int(30) }, (_, n) => { t += 2 + d.int(5); return `${n + 1}\n00:0${Math.floor(t / 60)}:${String(t % 60).padStart(2, '0')},000 --> 00:0${Math.floor(t / 60)}:${String(t % 60).padStart(2, '0')},900\n${d.pick(say)}\n`; }).join('\n');
    const le = Buffer.from(s, 'utf16le'), bytes = code === 'utf-16' ? d.pick([le, Buffer.from(le).swap16()]) : legacy(s, code);
    add('parse srt 0', bytes, X.subClean(X.hlsParseSubFile(s, '.srt'), 0).map(c => `${Math.round(c.s * 1000)} ${Math.round(c.e * 1000)} [${c.settings || ''}] ${c.text}\n`).join(''));
  }
  // RPU：四种档位各若干，再加改坏的（改完把 CRC 补对，让它坏在里面）
  for (let i = 0; i < count; i++) {
    let nal = rpu(X, d.pick(['p5', 'fel', 'mel', 'p81']), d.int(1 << 30));
    if (d.hit(0.4)) {
      const raw = Buffer.from(X.dvRpuPayload(nal));
      for (let n = 1 + d.int(3); n > 0; n--) raw[d.int(d.hit(0.5) ? Math.min(40, raw.length) : raw.length)] ^= 1 << d.int(8);
      let end = raw.length;
      while (end > 0 && !raw[end - 1]) end--;
      if (end > 8 && d.hit(0.9)) { raw[end - 1] = 0x80; raw[0] = 0x19; raw.writeUInt32BE(X.hlsCrc32(raw, 1, end - 5), end - 5); }
      nal = Buffer.concat([Buffer.from([0x7C, 1]), Buffer.from(X.nalEscape(raw))]);
      if (d.hit(0.1)) nal = nal.subarray(0, d.int(nal.length));
    }
    if (d.hit(0.1)) nal = Buffer.concat([Buffer.from(d.pick([[0, 0, 0, 1], [0, 0, 1], [0, 0, 1, 1]])), nal]);
    let answer = 'x';
    try { answer = Buffer.from(X.dvConvertRpuNal(new Uint8Array(nal))); } catch {}
    add('rpu', nal, answer);
  }
  for (let i = 0; i < count; i++) {
    const s = d.hit(0.3) ? Buffer.from(Array.from({ length: d.int(3000) }, () => d.int(256))) : Buffer.from(mess(d, d.pick([3, 40, 4000])));
    let z = zlib.deflateSync(s, { level: d.int(10), strategy: d.pick([0, 1, 2, 3, 4]), memLevel: 1 + d.int(9), windowBits: 9 + d.int(7) });
    if (d.hit(0.3)) z = z.subarray(0, d.int(z.length));
    else if (d.hit(0.3)) z[d.int(z.length)] ^= 1 << d.int(8);
    // 改坏了、但照样解得出原文的（码表多写了没用的项），收不收都行
    let answer = got => (got === 'x' || got === s.toString() ? '' : 'js    报错');
    try { answer = zlib.inflateSync(z); } catch {}
    add('inflate', z, answer);
  }
  const numbers = Array.from({ length: 2000 }, () => (d.hit(0.3) ? d.int(20000) / 1000 : d.hit(0.3) ? (d.int(4000) * 2 + 1) / 16 : d.num() * 10 ** d.int(5)));
  add('fixed', numbers.join(' '), numbers.map(v => v.toFixed(3)).join(' '));
  return out;
}
