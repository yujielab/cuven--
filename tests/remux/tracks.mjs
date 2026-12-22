// 随手拼的小文件：画面借现成样片的（可能动过手脚），音轨、字幕轨的编码、参数、语言、标志全是随机的。
// 专测「认轨道」那一层：配置盒、CODECS、语言、默认音轨、转码参数，和 Worker 一个字段一个字段对
import { dice, el, num, read, write, ID } from './mkv.mjs';

/** 借画面的样片：编码、帧率、色彩、参数集的放法各不一样 */
export const SOURCES = ['avc', 'raw', 'multi', 'hlg', 'fel', 'mel', 'p5', 'p81', 'p84', 'av1_m', 'av1_m', 'o_nopriv', 'o_nopriv', 'h_annexb', 'a_annexb', 'h_inband', 'a_inband'].map(n => `${n}.mkv`);

/** 参数离谱的（随机字节拼出来的配置）不拿来比：音轨 Swift 标成放不了、JS 照放；裁得比画面还大的，尺寸 JS 写成负数、Swift 写 0 */
export const wild = idx => idx.video.w < 0 || idx.video.h < 0 || idx.audio.some(a => a.ts && !(a.ts >= 1000 && a.ts <= 768000 && a.ch >= 1 && a.ch <= 255));

/** 位写入，高位在前 */
class Bits {
  list = [];
  u(n, v) { for (let i = n - 1; i >= 0; i--) this.list.push(Math.floor(v / 2 ** i) & 1); return this; }
  /** 指数哥伦布码，几个连着写 */
  ue(...vs) { for (const v of vs) { const n = Math.floor(Math.log2(v + 1)); this.u(n, 0).u(n + 1, v + 1); } return this; }
  se(v) { return this.ue(v > 0 ? 2 * v - 1 : -2 * v); }
  random(d, n) { for (; n > 0; n -= 16) this.u(Math.min(n, 16), d.int(2 ** Math.min(n, 16))); return this; }
  bytes(size = 0) { const o = Buffer.alloc(Math.max(size, Math.ceil(this.list.length / 8))); this.list.forEach((b, i) => { o[i >> 3] |= b << (7 - (i & 7)); }); return o; }
}

// ── 参数集：语法对、内容随机的（帧还是样片里的，解不出来也没关系，这里只比两边读出来的参数）──

/** 参数集里不能出现 00 00 0x：垫一个 03 */
function escape(b) {
  const out = [];
  for (const x of b) { if (x <= 3 && out.length > 1 && !out[out.length - 1] && !out[out.length - 2]) out.push(3); out.push(x); }
  return Buffer.from(out);
}

function vui(w, d) {
  const flag = p => { const v = d.hit(p) ? 1 : 0; w.u(1, v); return v; };
  if (flag(0.5)) { const idc = d.pick([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 255, 255]); w.u(8, idc); if (idc === 255) w.u(16, d.pick([0, 1, 8, 4000])).u(16, d.pick([0, 1, 9, 3999])); }
  if (flag(0.2)) flag(0.5);
  if (flag(0.7)) { w.u(3, 5); flag(0.3); if (flag(0.8)) w.u(8, d.pick([1, 2, 9])).u(8, d.pick([1, 2, 14, 16, 18])).u(8, d.pick([0, 1, 2, 9])); }
}

function hevcSPS(d) {
  const w = new Bits().u(16, 0x4201).u(4, d.int(4)), sub = d.pick([0, 0, 1, 2, 6]), flag = (p = 0.5) => { const v = d.hit(p) ? 1 : 0; w.u(1, v); return v; };
  w.u(3, sub).u(1, d.int(2)).u(2, d.pick([0, 0, 0, 1, 2, 3])).u(1, d.int(2)).u(5, d.pick([1, 2, 4])).random(d, 32).random(d, 16).u(16, d.pick([0, 0xB000])).u(16, 0).u(8, d.pick([93, 120, 150, 153]));
  const has = Array.from({ length: sub }, () => [flag(), flag()]);
  if (sub) w.random(d, 2 * (8 - sub));
  for (const [profile, level] of has) w.random(d, (profile ? 88 : 0) + (level ? 8 : 0));
  const chroma = d.pick([1, 1, 1, 0, 2, 3]), [x, y] = d.pick([[1920, 1088], [3840, 2160], [328, 184], [722, 578]]);
  w.ue(d.int(16), chroma);
  if (chroma === 3) flag();
  w.ue(x, y);
  if (flag()) w.ue(d.int(5), d.int(5), d.int(5), d.int(5));
  const poc = d.int(13);
  w.ue(d.int(5), d.int(5), poc);
  const every = flag();
  for (let i = every ? 0 : sub; i <= sub; i++) w.ue(d.int(6), d.int(6), d.int(3));
  w.ue(0, d.int(3), 0, d.int(3), d.int(4), d.int(4));
  if (flag(0.4) && flag(0.7)) for (let size = 0; size < 4; size++) for (let m = 0; m < 6; m += size === 3 ? 3 : 1) {
    if (!flag()) { w.ue(d.int(m + 1)); continue; }
    if (size > 1) w.se(d.int(20) - 8);
    for (let i = 0; i < Math.min(64, 1 << (4 + (size << 1))); i++) w.se(d.int(9) - 4);
  }
  w.random(d, 2);
  if (flag(0.2)) w.random(d, 8).ue(0, d.int(3)).u(1, 1);
  const sets = d.int(6);
  w.ue(sets);
  for (let i = 0, last = 0; i < sets; i++) {
    if (i && flag(0.5)) {
      w.random(d, 1).ue(d.int(4));
      let n = 0;
      for (let j = 0; j <= last; j++) { const used = flag(0.6); if (used || flag(0.6)) n++; }
      last = n;
    } else { const a = d.int(4), b = d.int(4); w.ue(a, b); last = a + b; for (let j = 0; j < last; j++) w.ue(d.int(4)).random(d, 1); }
  }
  if (flag(0.3)) { const n = d.int(4); w.ue(n); for (let i = 0; i < n; i++) w.random(d, poc + 4 + 1); }
  w.random(d, 2);
  if (flag(0.8)) { vui(w, d); w.random(d, 40); }
  return escape(w.u(1, 1).bytes());
}

function avcSPS(d) {
  const profile = d.pick([66, 77, 88, 100, 100, 118, 128, 44, 110]), w = new Bits().u(8, 0x67).u(8, profile).random(d, 8).u(8, d.pick([31, 40, 51])).ue(d.int(4)), flag = (p = 0.5) => { const v = d.hit(p) ? 1 : 0; w.u(1, v); return v; };
  if ([100, 110, 118, 128, 44].includes(profile)) {
    const chroma = d.pick([1, 1, 0, 2, 3]);
    w.ue(chroma);
    if (chroma === 3) flag();
    w.ue(d.int(3), d.int(3));
    flag();
    if (flag(0.4)) for (let i = 0; i < (chroma === 3 ? 12 : 8); i++) if (flag()) for (let j = 0, last = 8, next = 8; j < (i < 6 ? 16 : 64); j++) if (next) {
      const v = d.hit(0.1) ? -last : d.int(9) - 4;
      w.se(v);
      next = (last + v + 256) % 256;
      if (next) last = next;
    }
  }
  w.ue(d.int(5));
  const poc = d.int(3);
  w.ue(poc);
  if (!poc) w.ue(d.int(5));
  if (poc === 1) { flag(); w.se(-3).se(4); const n = d.int(4); w.ue(n); for (let i = 0; i < n; i++) w.se(d.int(9) - 4); }
  w.ue(d.int(5));
  flag();
  w.ue(119, 67);
  if (!flag(0.8)) flag();
  flag();
  if (flag()) w.ue(0, d.int(3), 0, 4);
  if (flag(0.85)) {
    vui(w, d);
    if (flag(0.3)) w.ue(d.int(5), d.int(5));
    if (flag()) w.random(d, 65);
    const hrd = () => { const n = d.int(3); w.ue(n).random(d, 8); for (let i = 0; i <= n; i++) { w.ue(d.int(900), d.int(900)); flag(); } w.random(d, 20); }, nal = flag(0.3);
    if (nal) hrd();
    const vcl = flag(0.3);
    if (vcl) hrd();
    if (nal || vcl) flag();
    flag();
    if (flag(0.8)) { flag(); w.ue(d.int(3), 1, 9, 9, d.int(7), 4); }
  }
  return escape(w.u(1, 1).bytes());
}

/** AV1 的序列头：回整个 OBU */
function av1Header(d) {
  const profile = d.int(3), reduced = d.hit(0.1), w = new Bits().u(3, profile).u(1, 0).u(1, reduced ? 1 : 0), flag = (p = 0.5) => { const v = d.hit(p) ? 1 : 0; w.u(1, v); return v; };
  if (reduced) w.u(5, d.int(24));
  else {
    let model = 0, delay = 0;
    if (flag(0.3)) { w.random(d, 64); if (flag()) { const v = d.int(500), n = Math.floor(Math.log2(v + 1)); w.u(n, 0).u(n + 1, v + 1); } model = flag(); if (model) { delay = d.int(32); w.u(5, delay).random(d, 42); } }
    const initial = flag(0.3), points = d.int(4);
    w.u(5, points);
    for (let i = 0; i <= points; i++) { const level = d.int(24); w.random(d, 12).u(5, level); if (level > 7) flag(); if (model && flag()) w.random(d, 2 * (delay + 1) + 1); if (initial && flag()) w.random(d, 4); }
  }
  const [x, y] = d.pick([[1920, 1080], [3840, 1600], [640, 358]]);
  w.u(4, 12).u(4, 11).u(13, x - 1).u(12, y - 1);
  if (!reduced && flag(0.2)) w.random(d, 7);
  w.random(d, 3);
  if (!reduced) { w.random(d, 4); const hint = flag(0.8); if (hint) w.random(d, 2); const screen = flag() ? 2 : flag(); if (screen && !flag()) flag(); if (hint) w.random(d, 3); }
  w.random(d, 3);
  const high = flag(), twelve = profile === 2 && high ? flag() : 0, mono = profile === 1 ? 0 : flag(0.15);
  const colour = flag(0.7) ? d.pick([[9, 16, 9], [9, 18, 9], [1, 1, 1], [1, 13, 0], [2, 2, 2]]) : null;
  if (colour) for (const v of colour) w.u(8, v);
  if (mono) flag();
  else if (colour?.join() !== '1,13,0') { flag(); let sub = profile === 0; if (profile === 2 && twelve) sub = flag() && flag(); if (sub) w.u(2, d.int(4)); }
  const body = w.random(d, 3).u(1, 1).bytes(), ext = d.hit(0.2);
  return Buffer.concat([Buffer.from([0x0A | (ext ? 4 : 0)]), ...(ext ? [Buffer.from([0x20])] : []), Buffer.from(body.length > 127 ? [body.length & 127 | 128, body.length >> 7] : [body.length]), body]);
}

/** 换成随机的参数集：放在配置盒里，或者只放在第一帧里（要从码流里找出来重建配置盒） */
function rebuild(t, d, blocks) {
  const first = blocks[0], old = first.frames[0], inside = d.hit(0.5), n16 = v => Buffer.from([v >> 8, v & 255]);
  if (/AV1/.test(t.codec)) {
    const obu = av1Header(d);
    first.frames = [Buffer.concat([Buffer.from([0x12, 0]), obu, old])];
    set(t, ID.CodecPrivate, inside ? Buffer.concat([Buffer.from([0x81, d.int(256), d.int(256), 0]), obu]) : d.hit(0.5) ? null : Buffer.from([0x81]));
    return;
  }
  const hevc = /HEVC/.test(t.codec), sps = hevc ? hevcSPS(d) : avcSPS(d), wide = !old.readUInt32BE(0) || old.readUInt32BE(0) === 1 ? null : 4;
  const vps = Buffer.from([0x40, 1, 0x0C, 1, 0xFF, 0xFF]), pps = Buffer.from(hevc ? [0x44, 1, 0xC1, 0x72] : [0x68, 0xEB, 0xE3]), list = hevc ? [[32, vps], [33, sps], [34, pps]] : [[7, sps], [8, pps]];
  if (inside) {
    set(t, ID.CodecPrivate, hevc
      ? Buffer.concat([Buffer.from([1, sps[3], 0x20, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 120, 0xF0, 0, 0xFC, 0xFD, 0xF8, 0xF8, 0, 0, 0x0F, 3]), ...list.flatMap(([ty, x]) => [Buffer.from([0x80 | ty, 0, 1]), n16(x.length), x])])
      : Buffer.concat([Buffer.from([1, sps[1], sps[2], sps[3], 0xFF, 0xE1]), n16(sps.length), sps, Buffer.from([1]), n16(pps.length), pps]));
    return;
  }
  set(t, ID.CodecPrivate, null);
  // 两份编号相同、内容不同的只能留先看到的那份；编号不同的都要，哪怕一样长；一模一样的只留一份
  if (d.hit(0.3)) list.push(hevc ? [33, hevcSPS(d)] : [7, avcSPS(d)]);
  if (d.hit(0.3)) list.push(hevc ? [34, Buffer.from([0x44, 1, 0x41 | d.int(2) << 5, 0x72])] : [8, Buffer.from([0x68, 0x4B | d.int(2) << 5, 0xE3])]);
  if (d.hit(0.3)) list.push(d.pick(list));
  const start = Buffer.from([0, 0, 0, 1]);
  first.frames = [Buffer.concat([...list.flatMap(([, x]) => [wide ? Buffer.concat([Buffer.alloc(2), n16(x.length)]) : start, x]), old])];
}

/** 每一帧换成几个假的 NAL：长度前缀 1、2、4 字节或者起始码（0），配置盒里写的那个未必对 */
function repack(t, d, blocks) {
  const hevc = /HEVC/.test(t.codec), n = d.pick([1, 2, 2, 4, 0]), types = hevc ? [2, 38, 42, 70, 78, 124, 126] : [0x41, 0x65, 0x06, 0x09, 0x01];
  for (const b of blocks) {
    b.frames = [Buffer.concat(Array.from({ length: 1 + d.int(4) }, () => {
      const x = noise(d, 6 + d.int(n === 1 ? 200 : 400)), head = Buffer.alloc(n || 4);
      [x[0], x[1]] = [d.pick(types), 1];
      if (n) head.writeUIntBE(x.length, 0, n); else head[3] = 1;
      return Buffer.concat([head, x]);
    }))];
  }
  const priv = t.kids.find(k => k.id === ID.CodecPrivate), at = hevc ? 21 : 4;
  if (!priv || priv.data.length <= at) return;
  const c = Buffer.from(priv.data);
  c[at] = c[at] & 0xFC | d.pick([(n || 4) - 1, (n || 4) - 1, 3, 1, 0, 2]);
  set(t, ID.CodecPrivate, c);
}

/** 一个 E-AC-3 子流的头（后面补 0 到帧长）：type 0 = 独立，1 = 依附（7.1 的后两声道） */
function eac3(d, type, id, o) {
  const size = 16 + 2 * d.int(200), w = new Bits().u(16, 0x0B77).u(2, type).u(3, id).u(11, size / 2 - 1).u(2, o.fscod);
  w.u(2, o.blocks).u(3, o.acmod).u(1, o.lfe).u(5, 16);
  const flag = p => { const v = d.hit(p) ? 1 : 0; w.u(1, v); return v; }, fill = n => w.u(n, d.int(2 ** Math.min(n, 30)));
  for (let i = 0; i < (o.acmod ? 1 : 2); i++) { fill(5); if (flag(0.3)) fill(8); }
  if (type === 1 && flag(0.7)) fill(16);
  if (flag(0.4)) {
    if (o.acmod > 2) fill(2);
    if (o.acmod & 1 && o.acmod > 2) fill(6);
    if (o.acmod & 4) fill(6);
    if (o.lfe && flag(0.5)) fill(5);
    if (type === 0) {
      for (let i = 0; i < (o.acmod ? 1 : 2); i++) if (flag(0.4)) fill(6);
      if (flag(0.4)) fill(6);
      const mix = d.int(4);
      w.u(2, mix);
      if (mix === 1) fill(5);
      if (mix === 2) fill(12);
      if (mix === 3) { w.u(5, 1); for (let i = 0; i < 3; i++) fill(8); }
      if (o.acmod < 2) for (let i = 0; i < (o.acmod ? 1 : 2); i++) if (flag(0.4)) fill(14);
      if (flag(0.3)) for (let k = 0; k < [1, 2, 3, 6][o.blocks]; k++) if (!o.blocks || flag(0.5)) fill(5);
    }
  }
  if (flag(0.4)) {
    fill(5);
    if (o.acmod === 2) fill(4);
    if (o.acmod >= 6) fill(2);
    for (let i = 0; i < (o.acmod ? 1 : 2); i++) if (flag(0.4)) fill(8);
    if (o.fscod !== 3) fill(1);
  }
  if (type === 0 && o.blocks !== 3) fill(1);
  if (type === 2 && (o.blocks === 3 || flag(0.5))) fill(6);
  // 全景声的标记在附加信息里
  if (o.joc) w.u(1, 1).u(6, 1).u(7, 0).u(1, 1).u(8, o.joc); else if (flag(0.2)) { w.u(6, 2); fill(24); } else w.u(1, 0);
  return w.bytes(size).subarray(0, size);
}

/** AC-3 帧。extra：后面再跟一个依附子流（蓝光的 DD+ 7.1 就是这样，前半是普通 AC-3）——帧长要写对 */
function ac3(d, extra) {
  const code = extra ? 0 : d.int(3), size = extra ? d.int(8) : d.int(38), w = new Bits().u(16, 0x0B77).u(16, d.int(65536)).u(2, code).u(6, size).u(5, d.pick([8, 8, 6, 9])).u(3, d.int(8));
  const acmod = d.int(8);
  w.u(3, acmod);
  if (acmod & 1 && acmod !== 1) w.u(2, d.int(4));
  if (acmod & 4) w.u(2, d.int(4));
  if (acmod === 2) w.u(2, d.int(4));
  w.u(1, d.int(2));
  if (!extra) return w.bytes(400);
  return Buffer.concat([w.bytes([32, 40, 48, 56][size >> 1] * 4), eac3(d, 1, 0, { fscod: 0, blocks: 3, acmod: 2 + d.int(6), lfe: 0, joc: d.hit(0.5) ? 16 : 0 })]);
}

const noise = (d, n) => Buffer.from(Array.from({ length: n }, () => d.int(256)));
const RATES = [48000, 44100, 32000, 96000, 88200, 24000, 22050, 16000, 192000, 8000, 11025, 7350, 64000, 12000, 47999, 48000, 48000, 44100];

/** 一条音轨：[CodecID, CodecPrivate, 每帧多少毫秒, 造一帧] */
function audio(d, rate, ch) {
  const asc = () => {
    const w = new Bits(), type = d.pick([2, 2, 2, 5, 29, 1, 4, 32, 42]);
    if (type > 30) w.u(5, 31).u(6, type - 32); else w.u(5, type);
    const i = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350].indexOf(rate);
    if (i < 0 || d.hit(0.1)) w.u(4, 15).u(24, rate); else w.u(4, i);
    w.u(4, d.int(8));
    if (type === 5 || type === 29) w.u(4, d.int(13)).u(5, 2);
    return w.u(3, 0).bytes(d.pick([0, 0, 5]));
  };
  const flac = () => { const block = d.pick([4096, 4608, 1152, 192]), w = new Bits().u(8, d.pick([0, 0x80, 0, 1])).u(24, 34).u(16, block).u(16, d.hit(0.7) ? block : 4096).u(24, 0).u(24, 0).u(20, rate).u(3, (ch || 1) - 1 & 7).u(5, d.pick([15, 23, 7])).u(36, 1000);
    return Buffer.concat([d.hit(0.9) ? Buffer.from('fLaC') : Buffer.alloc(0), w.bytes(38), noise(d, d.int(30))]); };
  const flacFrame = () => { const code = d.int(16), b = noise(d, 40); b[0] = 0xFF; b[1] = 0xF8 | d.int(2); b[2] = code << 4 | 9; b[4] = d.pick([5, 0xC3, 0xE1]); b[5] = 0x85; return b; };
  const alac = () => { const b = Buffer.alloc(24); b.writeUInt32BE(d.pick([4096, 4096, 1024]), 0); b[5] = 16; b[9] = ch || 2; b.writeUInt32BE(rate, 20); return d.hit(0.3) ? Buffer.concat([Buffer.from([0, 0, 0, 36]), Buffer.from('alac'), Buffer.alloc(4), b]) : b; };
  const e = { fscod: d.pick([0, 0, 0, 1, 2, 3]), blocks: d.pick([3, 3, 3, 0, 1, 2]), acmod: d.int(8), lfe: d.int(2), joc: d.hit(0.4) ? d.pick([16, 12, 0, 1, 255]) : 0 };
  const priv = () => d.pick([null, noise(d, 1 + d.int(60))]), any = () => noise(d, 1 + d.int(200)), pcm = bits => () => noise(d, Math.floor(rate / 100) * Math.max(1, ch) * (bits >> 3) || 8);
  const bits = d.pick([0, 8, 16, 24, 32, 20]);
  return d.pick([
    () => [d.pick(['A_EAC3', 'A_EAC3', 'A_AC3']), null, 32, () => Buffer.concat([eac3(d, d.pick([0, 0, 0, 0, 2]), 0, e), ...(d.hit(0.3) ? [eac3(d, 1, 0, { ...e, joc: 0 })] : []), ...(d.hit(0.1) ? [eac3(d, 0, 1, e)] : [])])],
    () => { const extra = d.hit(0.3); return [d.pick(['A_AC3', 'A_AC3', 'A_EAC3']), null, 32, () => ac3(d, extra)]; },
    () => ['A_AAC', d.hit(0.9) ? asc() : priv(), 21, any],
    () => [d.pick(['A_AAC/MPEG4/LC', 'A_AAC/MPEG4/LC/SBR', 'A_AAC/MPEG2/MAIN', 'A_AAC/MPEG4/SSR', 'A_AAC/MPEG4/LTP']), d.hit(0.8) ? null : asc(), 21, any],
    () => ['A_FLAC', d.hit(0.9) ? flac() : priv(), 85, flacFrame],
    () => ['A_ALAC', d.hit(0.95) ? alac() : noise(d, d.int(24)), 85, any],
    () => [d.pick(['A_DTS', 'A_DTS/EXPRESS', 'A_DTS/LOSSLESS']), null, 10, any],
    () => [d.pick(['A_TRUEHD', 'A_MLP']), null, 5, any],
    () => ['A_OPUS', priv(), 20, any],
    () => ['A_VORBIS', priv(), 20, any],
    () => [d.pick(['A_MPEG/L3', 'A_MPEG/L2', 'A_MPEG/L1']), null, 24, any],
    () => [d.pick(['A_PCM/INT/LIT', 'A_PCM/INT/BIG', 'A_PCM/FLOAT/IEEE']), null, 10, pcm(bits), bits],
    () => [d.pick(['A_MS/ACM', 'A_QUICKTIME', 'A_WAVPACK4', 'A_REAL/COOK', 'A_', '']), priv(), 20, any],
  ])();
}

const NAMES = ['', '', '', 'English', '国语', '粤语', '繁體中文', '简体', 'Traditional', 'CHS', 'cht&eng', 'Commentary by', '导演评论', '解说', 'a "b" c', 'GB', 'SC', 'tc', 'TCx', 'Cantonese', 'Surround 5.1', '  空格  ', '换\n行'];
const LANGS = ['', 'eng', 'chi', 'zho', 'jpn', 'und', 'ENG', 'fre', 'fra', 'xyz', 'yue', 'zh', 'nob', 'fil', 'en-US'];

/** 换掉某个子元素（没有就加） */
const set = (t, id, data) => { t.kids = t.kids.filter(k => k.id !== id); if (data) t.kids.push({ id, data }); };
const float = (v, d) => { const b = Buffer.alloc(d.hit(0.5) ? 4 : 8); if (b.length === 4) b.writeFloatBE(v); else b.writeDoubleBE(v); return b; };
const int = v => { let n = 1; while (v >= 256 ** n) n++; const b = Buffer.alloc(n); for (let i = n - 1; i >= 0; i--) { b[i] = v % 256; v = Math.floor(v / 256); } return b; };

function label(t, d) {
  const lang = d.pick(LANGS), name = d.pick(NAMES);
  set(t, 0x22B59C, lang ? Buffer.from(lang) : null);
  set(t, 0x22B59D, d.hit(0.15) ? Buffer.from(d.pick(['zh-Hans', 'zh-Hant', 'pt-BR', 'zh', 'yue-Hans', 'en'])) : null);
  // 有的封装器在字符串后面垫 0
  set(t, 0x536E, name ? Buffer.from(name + d.pick(['', '', '', '\0', '\0\0'])) : null);
  for (const [id, p] of [[0x88, 0.5], [0x55AA, 0.15], [0x55AF, 0.1], [0x55AB, 0.1]]) set(t, id, d.hit(0.6) ? Buffer.from(d.hit(0.05) ? [] : [d.hit(p) ? 1 : 0]) : null);
}

function picture(t, d, blocks) {
  const priv = t.kids.find(k => k.id === ID.CodecPrivate), old = t.kids.find(k => k.id === 0xE0)?.data;
  label(t, d);
  const fresh = d.hit(0.5), codec = /HEVC|AVC/.test(t.codec);
  if (codec && d.hit(0.2)) repack(t, d, blocks);
  if (fresh) rebuild(t, d, blocks);
  else if (d.hit(0.2)) set(t, ID.CodecPrivate, null);
  else if (priv && d.hit(0.3)) {
    const b = Buffer.from(priv.data);
    for (let i = 1 + d.int(4); i > 0; i--) b[d.int(b.length)] ^= 1 << d.int(8);
    set(t, ID.CodecPrivate, d.hit(0.2) ? b.subarray(0, d.int(b.length)) : b);
  }
  if (d.hit(0.6)) set(t, ID.DefaultDuration, d.hit(0.15) ? null : int(d.pick([41708333, 41666666, 40000000, 33366666, 33333333, 20000000, 16683333, 16666666, 8341666, 8333333, 66666666, 83333333, 41700000, 41000000, 1e9])));
  // 尺寸、色彩两处都有：封装里写了听封装的，没写的看参数集
  if (fresh && d.hit(0.5)) set(t, 0xE0, null);
  else if (d.hit(0.5)) {
    const [w, h] = d.pick([[320, 180], [1920, 1080], [3840, 2160], [1920, 804], [720, 576], [0, 0], [4096, 2160], [320, 0]]), kids = [];
    if (d.hit(0.9)) kids.push(num(0xB0, w), num(0xBA, h));
    if (d.hit(0.5)) kids.push(num(0x54B0, d.pick([w, 1024, 853, 16, 0, 70000])), num(0x54BA, d.pick([h, 576, 480, 9, 1])));
    if (d.hit(0.2)) kids.push(num(0x54B2, d.int(4)));
    if (d.hit(0.7)) {
      const col = [], pick = (id, list, p = 0.8) => { if (d.hit(p)) col.push(num(id, d.pick(list))); };
      pick(0x55B1, [9, 1, 2, 0, 10]);
      pick(0x55BA, [16, 18, 1, 2, 14, 6]);
      pick(0x55BB, [9, 1, 2, 12]);
      pick(0x55B9, [1, 2, 0, 3], 0.5);
      pick(0x55BC, [1000, 0, 4000, 65535], 0.4);
      pick(0x55BD, [400, 0, 100], 0.4);
      if (d.hit(0.5)) col.push(el(0x55D0, Buffer.concat([0x55D1, 0x55D2, 0x55D3, 0x55D4, 0x55D5, 0x55D6, 0x55D7, 0x55D8].filter(() => d.hit(0.95)).map(id => el(id, float(d.num(), d))).concat(
        d.hit(0.9) ? [el(0x55D9, float(d.pick([1000, 4000, 10000, 0.5]), d))] : [], d.hit(0.9) ? [el(0x55DA, float(d.pick([0.0001, 0.005, 0, 0.05]), d))] : []))));
      kids.push(el(0x55B0, Buffer.concat(col)));
    }
    set(t, 0xE0, Buffer.concat(kids));
  } else if (old && d.hit(0.1)) set(t, 0xE0, null);
  if (d.hit(0.3)) {
    const profile = d.pick([5, 7, 8, 8, 4, 9, 10]), level = d.int(64), cfg = Buffer.alloc(24);
    cfg.set([d.pick([1, 1, 0, 2]), d.int(2), profile << 1 | level >> 5, (level & 31) << 3 | d.int(8), d.pick([0, 1, 2, 4, 6]) << 4 | d.int(16)]);
    set(t, 0x41E4, Buffer.concat([num(0x41F0, 2), num(0x41E7, d.pick([0x64766343, 0x64767643, 0x64767743, 5])), el(0x41ED, d.hit(0.9) ? cfg : cfg.subarray(0, d.int(6)))]));
  }
  if (d.hit(0.2)) set(t, 0x41E4, null);
  // 参数集在帧里：也动几位
  if (d.hit(0.2)) for (const b of blocks.slice(0, 3)) { const f = Buffer.from(b.frames[0]); for (let i = d.int(4); i > 0; i--) f[d.int(Math.min(f.length, 120))] ^= 1 << d.int(8); b.frames = [f]; }
}

/** 一份小文件（几十 KB）。films：样片拆好的，挑一份借画面 */
export function make(films, seed) {
  const d = dice(seed), film = d.pick(films), v = film.tracks.find(t => t.type === 1), out = { ...film, tracks: [], blocks: [] };
  const track = { ...v, kids: v.kids.map(k => ({ ...k })) }, pictures = film.blocks.filter(b => b.track === v.number);
  // 后面的帧只留个头：认轨道只看前几帧
  const mine = pictures.map((b, i) => ({ ...b, frames: [i < 6 || i % 40 === 0 ? b.frames[0].subarray(0, 9000) : b.frames[0].subarray(0, 24)] }));
  if (d.hit(0.75)) picture(track, d, mine);
  out.tracks.push(track);
  out.blocks.push(...mine);
  let number = 20;
  for (let i = d.int(6); i > 0; i--) {
    const rate = d.pick(RATES), ch = d.pick([2, 6, 2, 1, 8, 3, 0, 7]), [codec, priv, ms, frame, bits = d.pick([0, 0, 16, 24])] = audio(d, rate, ch), t = { kids: [], type: 2, codec, number: number++ };
    t.kids.push({ id: ID.TrackNumber, data: int(t.number) }, { id: ID.TrackType, data: Buffer.from([2]) }, { id: ID.CodecID, data: Buffer.from(codec) });
    if (priv) t.kids.push({ id: ID.CodecPrivate, data: priv });
    if (d.hit(0.95)) t.kids.push({ id: 0xE1, data: Buffer.concat([...(d.hit(0.95) ? [el(0xB5, float(rate, d))] : []), ...(d.hit(0.2) ? [el(0x78B5, float(rate * d.pick([1, 2]), d))] : []), ...(d.hit(0.95) ? [num(0x9F, ch)] : []), ...(bits ? [num(0x6264, bits)] : [])]) });
    if (d.hit(0.3)) t.kids.push({ id: ID.DefaultDuration, data: int(Math.round(ms * 1e6 + d.int(1000) - 500)) });
    label(t, d);
    out.tracks.push(t);
    const start = d.pick([0, 0, 0, 40, 500]);
    if (d.hit(0.95)) for (let time = start; time < 7000; time += ms * d.pick([1, 1, 1, 1, 2]) * 4) out.blocks.push({ track: t.number, time: Math.round(time), key: true, duration: -1, frames: d.hit(0.3) ? [frame(), frame()] : [frame()] });
  }
  for (let i = d.int(4); i > 0; i--) {
    const codec = d.pick(['S_TEXT/UTF8', 'S_TEXT/UTF8', 'S_TEXT/ASS', 'S_TEXT/SSA', 'S_ASS', 'S_TEXT/WEBVTT', 'S_TEXT/ASCII', 'S_HDMV/PGS', 'S_VOBSUB', 'S_TEXT/USF']), t = { kids: [], type: 17, codec, number: number++ };
    t.kids.push({ id: ID.TrackNumber, data: int(t.number) }, { id: ID.TrackType, data: Buffer.from([17]) }, { id: ID.CodecID, data: Buffer.from(codec) });
    label(t, d);
    out.tracks.push(t);
    for (let time = d.int(900); time < 11000; time += 200 + d.int(4000)) out.blocks.push({ track: t.number, time, key: true, duration: d.hit(0.9) ? d.int(3000) : -1,
      frames: [Buffer.from(/ASS|SSA/.test(codec) ? `${i},0,${d.pick(['Default', 'Staff'])},,0,0,0,,${d.pick(['{\\an8}你好', 'Hello, there', '翻译：张三', '{\\i1}a{\\i0}'])}` : d.pick(['Hello', '<i>Hi</i> & bye', '翻译：李四\nwww.x.com', 'a\n\nb', '', '\uFEFFbom', 'nul\0\0', '\0']))] });
  }
  // 画面照解码顺序排：有 B 帧的时间戳不是一路往上的
  let latest = 0;
  const order = new Map(out.blocks.map(b => [b, b.track === v.number ? (latest = Math.max(latest, b.time)) : b.time]));
  out.blocks.sort((a, b) => order.get(a) - order.get(b) || a.track - b.track);
  if (d.hit(0.3)) out.tracks.reverse();
  // 剥了头的 FLAC 不比：每帧多长要从帧头里读，Worker 忘了把剥掉的字节补回去
  const flac = out.tracks.some(t => t.codec === 'A_FLAC');
  return write(out, { lace: d.hit(0.3) ? { 2: 1 + d.int(3) } : undefined, strip: d.pick([undefined, undefined, flac ? [1] : [2], [1], [17]]), zlib: d.hit(0.3), relative: d.hit(0.7), subCues: d.pick([true, true, false, 'time']),
    groups: d.pick([0, 0, 0.5]), shift: d.pick([0, 0, 83]), jitter: d.pick([0, 0, 1]), noDuration: d.hit(0.1), cues: d.pick(['end', 'front']) }, seed);
}
