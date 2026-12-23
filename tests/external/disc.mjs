// 造光盘镜像（ISO），给 tests/external.mjs 用：UDF 文件系统（DVD 的 1.02、蓝光的 2.50）、蓝光的播放列表和索引、DVD 的说明。
// 造得对不对，由 ffmpeg 的 bluray: 协议（libbluray）另外看一遍，不是自己说了算
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

const B = 2048;
const u16 = (b, v, i) => b.writeUInt16LE(v, i), u32 = (b, v, i) => b.writeUInt32LE(v >>> 0, i);
function crc(d) { let c = 0; for (const x of d) { c ^= x << 8; for (let i = 0; i < 8; i++) c = c & 0x8000 ? (c << 1 ^ 0x1021) & 0xFFFF : c << 1 & 0xFFFF; } return c; }
/** 描述的头：第几种、写在哪儿、校验和 */
function tag(b, id, at, length = b.length - 16) {
  u16(b, id, 0); u16(b, 3, 2); u16(b, 1, 6); u16(b, crc(b.subarray(16, 16 + length)), 8); u16(b, length, 10); u32(b, at, 12);
  let s = 0; for (let i = 0; i < 16; i++) if (i !== 4) s += b[i];
  b[4] = s & 0xFF;
  return b;
}
const name = s => Buffer.concat([Buffer.from([8]), Buffer.from(s, 'latin1')]);
const regid = (b, at, s, rev) => { b.write(s, at + 1, 'latin1'); if (rev) u16(b, rev, at + 24); };
const long = (length, block, part) => { const b = Buffer.alloc(16); u32(b, length, 0); u32(b, block, 4); u16(b, part, 8); return b; };
const short = (length, block) => { const b = Buffer.alloc(8); u32(b, length, 0); u32(b, block, 4); return b; };

/**
 * files：路径 → 内容。bluray：2.50，目录放在 metadata 分区里（散成两截）；不然是 1.02。
 * split：大文件切成这么大一截，中间隔着垃圾；chain：一个描述里最多写几截，写不下的接到下一块
 */
export function image(files, { bluray = true, split = 0, chain = 0, anchor = 256 } = {}) {
  const start = bluray ? 288 : 260, blocks = [], junk = Buffer.alloc(B, 0xA5);
  // 物理分区里的块
  const place = d => { const at = blocks.length; for (let i = 0; i < Math.max(1, Math.ceil(d.length / B)); i++) { const b = Buffer.alloc(B); d.copy(b, 0, i * B, Math.min(d.length, (i + 1) * B)); blocks.push(b); } return at; };
  const root = { dir: true, kids: new Map() };
  for (const [p, d] of Object.entries(files)) {
    let n = root;
    const parts = p.split('/');
    for (const x of parts.slice(0, -1)) { if (!n.kids.has(x)) n.kids.set(x, { dir: true, kids: new Map() }); n = n.kids.get(x); }
    n.kids.set(parts.at(-1), { data: d });
  }
  const all = [];
  (function walk(n) { all.push(n); for (const k of n.kids?.values() ?? []) walk(k); })(root);
  // 目录那些块写在哪儿：蓝光的在 metadata 分区里，先留出位置
  const table = [], entry = n => n.at ??= table.push(null) - 1;
  const set = table.push(null) - 1;
  table.push(null);
  for (const n of all) entry(n);
  const part = bluray ? 1 : 0, spare = bluray ? 8 : 0;
  if (bluray) for (let i = 0; i < spare; i++) blocks.push(junk);          // 前两块是 metadata 文件自己的描述
  // 目录有多少块，算得出来以后再摆文件；先按多的留
  const room = all.length * 3 + 40, half = Math.ceil(room / 2);
  const where = [];
  if (bluray) {
    where.push([blocks.length, half]); for (let i = 0; i < half; i++) blocks.push(junk);
    blocks.push(junk, junk, junk);
    where.push([blocks.length, room - half]); for (let i = 0; i < room - half; i++) blocks.push(junk);
  } else { where.push([blocks.length, room]); for (let i = 0; i < room; i++) blocks.push(junk); }
  const spot = i => { for (const [a, n] of where) { if (i < n) return a + i; i -= n; } throw new Error('目录放不下'); };

  for (const n of all) {
    if (n.dir) {
      const ids = [[0x0A, '', n.up ?? n]];
      for (const [k, x] of n.kids) { x.up = n; ids.push([x.dir ? 2 : 0, k, x]); }
      const list = ids.map(([flags, s, x]) => {
        const id = s ? name(s) : Buffer.alloc(0), b = Buffer.alloc(38 + id.length + 3 & ~3);
        u16(b, 1, 16); b[18] = flags; b[19] = id.length;
        long(B, entry(x), part).copy(b, 20); id.copy(b, 38);
        return tag(b, 257, 0);
      });
      n.data = Buffer.concat(list);
      n.inside = n.data.length < 1500 && n.kids.size !== 3;               // 有的写在描述里，有的另放
    }
    const fe = Buffer.alloc(B), base = bluray ? 216 : 176;
    let ads = [], form;
    if (n.inside) { form = 3; ads = [n.data]; } else {
      form = bluray && !n.dir ? 1 : 0;
      const each = !n.dir && split && n.data.length > split ? split : n.data.length || 1;
      for (let i = 0; i < n.data.length; i += each) {
        const d = n.data.subarray(i, i + each);
        if (n.dir) {
          const from = table.length;
          for (let j = 0; j < d.length; j += B) { const b = Buffer.alloc(B); d.copy(b, 0, j); table.push(b); }
          ads.push(short(d.length, from));
        } else {
          const at = place(d);
          if (each < n.data.length) blocks.push(junk, junk);
          // 一截最多一百兆，挨着的几截
          for (let j = 0; j < d.length; j += 100 << 20) { const c = Math.min(100 << 20, d.length - j); ads.push(form ? long(c, at + j / B, 0) : short(c, at + j / B)); }
        }
      }
      if (chain && ads.length > chain) {
        const groups = []; for (let i = 0; i < ads.length; i += chain) groups.push(ads.slice(i, i + chain));
        let next = null;
        for (const g of groups.reverse()) {
          if (next !== null) g.push(form ? long((3 << 30 | B) >>> 0, next, part) : short((3 << 30 | B) >>> 0, next));
          if (g === groups.at(-1)) { ads = g; break; }
          const b = Buffer.alloc(B), d = Buffer.concat(g);
          u32(b, d.length, 20); d.copy(b, 24);
          next = table.push(tag(b, 258, 0)) - 1;
        }
      }
    }
    const a = Buffer.concat(ads);
    u16(fe, 4, 20); u16(fe, 1, 24); fe[27] = n.dir ? 4 : 5; u16(fe, form, 34); u16(fe, 1, 48);
    fe.writeBigUInt64LE(BigInt(n.data.length), 56);
    if (bluray) fe.writeBigUInt64LE(BigInt(n.data.length), 64);
    u32(fe, a.length, base - 4); a.copy(fe, base);
    table[n.at] = tag(fe, bluray ? 266 : 261, n.at);
  }
  const fsd = Buffer.alloc(512);
  regid(fsd, 416, '*OSTA UDF Compliant', bluray ? 0x250 : 0x102); long(B, root.at, part).copy(fsd, 400);
  table[set] = Buffer.concat([tag(fsd, 256, set), Buffer.alloc(B - 512)]);
  if (table.length > room) throw new Error(`目录放不下 ${table.length}`);
  table.forEach((b, i) => { if (b) blocks[spot(i)] = b; });
  if (bluray) for (const [i, type] of [[0, 250], [1, 251]]) {
    const fe = Buffer.alloc(B), a = Buffer.concat(where.map(([x, n]) => short(n * B, x)));
    u16(fe, 4, 20); u16(fe, 1, 24); fe[27] = type; fe.writeBigUInt64LE(BigInt(room * B), 56); u32(fe, a.length, 212); a.copy(fe, 216);
    blocks[i] = tag(fe, 266, i);
  }

  const total = start + blocks.length + 2, out = Buffer.alloc(total * B);
  blocks.forEach((b, i) => b.copy(out, (start + i) * B));
  const mark = (s, at) => { out[at * B] = 0; out.write(s, at * B + 1, 'latin1'); out[at * B + 6] = 1; };
  if (bluray) { mark('BEA01', 16); mark('NSR03', 17); mark('TEA01', 18); } else { mark('CD001', 16); mark('BEA01', 17); mark('NSR02', 18); mark('TEA01', 19); }
  const volume = at => {
    const list = [];
    const pvd = Buffer.alloc(512); u16(pvd, 1, 56); u16(pvd, 1, 58); list.push([1, pvd]);
    const pd = Buffer.alloc(512); u32(pd, 2, 16); u16(pd, 1, 20); regid(pd, 24, bluray ? '+NSR03' : '+NSR02'); u32(pd, 1, 184); u32(pd, start, 188); u32(pd, blocks.length, 192); list.push([5, pd]);
    const one = Buffer.from([1, 6, 1, 0, 0, 0]), two = Buffer.alloc(64);
    two[0] = 2; two[1] = 64; regid(two, 4, '*UDF Metadata Partition', 0x250); u16(two, 1, 36); u16(two, 0, 38); u32(two, 0, 40); u32(two, 1, 44); u32(two, 0xFFFFFFFF, 48); u32(two, 32, 52); u16(two, 1, 56);
    const maps = bluray ? Buffer.concat([one, two]) : one, lvd = Buffer.alloc(512);
    u32(lvd, 3, 16); name('CUVEN_TEST').copy(lvd, 84); lvd[84 + 127] = 11; u32(lvd, B, 212); regid(lvd, 216, '*OSTA UDF Compliant', bluray ? 0x250 : 0x102);
    long(B, set, part).copy(lvd, 248); u32(lvd, maps.length, 264); u32(lvd, bluray ? 2 : 1, 268); maps.copy(lvd, 440); list.push([6, lvd]);
    list.push([8, Buffer.alloc(512)]);
    list.forEach(([id, b], i) => tag(b, id, at + i).copy(out, (at + i) * B));
  };
  const first = anchor === 256 ? 32 : 300 + start + 4;
  volume(first < total ? first : 32);
  for (const a of [256, total - 1]) { const b = Buffer.alloc(512); u32(b, 16 * B, 16); u32(b, 32, 20); u32(b, 16 * B, 24); u32(b, 32, 28); tag(b, 2, a).copy(out, a * B); }
  return out;
}

// ── 蓝光自己的几张表（高位在前） ─────────────────────────────────
const n = (v, size) => { const b = Buffer.alloc(size); for (let i = size - 1, x = v; i >= 0; i--, x = Math.floor(x / 256)) b[i] = x % 256; return b; };
const cat = (...l) => Buffer.concat(l.map(x => typeof x === 'string' ? Buffer.from(x, 'latin1') : Array.isArray(x) ? Buffer.from(x) : x));
const sized = (d, size = 4) => cat(n(d.length, size), d);

/** items：{ clip, from, to（45 kHz）, angles, joined（和前一段无缝接着）, audio（这一段另有一套声音） }；audio / text：[[pid, coding, 语言]]；marks：[[第几段, 45 kHz]] */
export function playlist(items, { audio = [], text = [], marks = [], video = [0x1011, 0x1B] } = {}) {
  const stream = (pid, about) => cat(sized(cat([1], n(pid, 2), n(0, 6)), 1), sized(about, 1));
  const table = own => sized(cat(n(0, 2), [1, own.length, text.length, 0, 0, 0, 0, 0], n(0, 4), stream(video[0], cat([video[1], 0x61], n(0, 3))),
    ...own.map(([p, c, l]) => stream(p, cat([c, 0x61], l))), ...text.map(([p, l]) => stream(p, cat([0x90], l, [0])))), 2);
  const list = items.map(i => sized(cat(i.clip, 'M2TS', n((i.angles ? 0x10 : 0) | (i.joined ? 5 : 1), 2), [0], n(i.from, 4), n(i.to, 4), n(0, 8), [0, 0], n(0, 2),
    ...i.angles ? [cat([i.angles + 1, 0], ...Array.from({ length: i.angles }, () => cat('09999', 'M2TS', [0])))] : [], table(i.audio ?? audio)), 2));
  const play = sized(cat(n(0, 2), n(items.length, 2), n(0, 2), ...list)), mark = sized(cat(n(marks.length, 2), ...marks.map(([i, t]) => cat([0, 1], n(i, 2), n(t, 4), n(0xFFFF, 2), n(0, 4)))));
  const app = sized(cat([0, 1], n(0, 2), n(0, 8), n(0, 2)));
  return cat('MPLS0200', n(40 + app.length, 4), n(40 + app.length + play.length, 4), n(0, 4), n(0, 20), app, play, mark);
}

/** keys：[[45 kHz, 第几个 192 字节的包]] */
export function clip(pid, keys, packets, from, to) {
  const coarse = [], fine = [];
  for (const [t, p] of keys) {
    const c = [t >>> 18 & 0x3FFE, p], last = coarse.at(-1);
    if (!last || last[1] !== c[0] || Math.floor(last[2] / 0x20000) !== Math.floor(p / 0x20000)) coarse.push([fine.length, c[0], p]);
    fine.push([t >>> 8 & 0x7FF, p & 0x1FFFF]);
  }
  const map = cat(n(4 + coarse.length * 8, 4), ...coarse.map(([f, t, p]) => cat(n(f * 0x4000 + t, 4), n(p, 4))), ...fine.map(([t, p]) => n(t * 0x20000 + p, 4)));
  const bits = (1n << 34n) | BigInt(coarse.length) << 18n | BigInt(fine.length), head = Buffer.alloc(8);
  head.writeBigUInt64BE(bits);
  const cpi = sized(cat(n(1, 2), [0, 1], n(pid, 2), head.subarray(2), n(14, 4), map));
  const info = sized(cat(n(0, 2), [1, 1], n(0, 4), n(6_000_000, 4), n(packets, 4), n(0, 128), n(0, 2)));
  const seq = sized(cat([0, 1], n(0, 4), [1, 0], n(0x1001, 2), n(0, 4), n(from, 4), n(to, 4)));
  const prog = sized(cat([0, 1], n(0, 4), n(0x100, 2), [1, 0], n(pid, 2), sized(cat([0x1B, 0x61], n(0, 3)), 1)));
  const a = 40 + info.length, b = a + seq.length, c = b + prog.length, d = c + cpi.length;
  return cat('HDMV0200', n(a, 4), n(b, 4), n(c, 4), n(d, 4), n(0, 4), n(0, 12), info, seq, prog, cpi, sized(n(0, 2)));
}

/** index.bdmv：libbluray 靠它认得出是蓝光 */
export function index() {
  const play = cat(n(0x40000000, 4), n(0, 2), n(0, 2), n(0, 4)), app = sized(cat([0x20, 0x61], n(0, 32)));
  return cat('INDX0200', n(40 + app.length, 4), n(0, 4), n(0, 24), app, sized(cat(play, play, n(1, 2), n(0x40000000, 4), n(0, 2), n(0, 2), n(0, 4))));
}

/** 一段 M2TS 里的关键帧、头尾：[[45 kHz, 第几个包]]、第一帧、最后一帧完了（45 kHz） */
export function look(file) {
  const out = execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'packet=pts,pos,flags,duration', '-of', 'csv=p=0', file], { encoding: 'utf8', maxBuffer: 1 << 28 });
  const l = out.trim().split('\n').map(x => x.split(',')).filter(x => x[0] !== 'N/A').map(([t, d, pos, f]) => ({ t: +t, d: +d || 3754, pos: +pos, key: f.includes('K') }));
  const times = l.map(x => x.t).sort((a, b) => a - b);
  return { keys: l.filter(x => x.key && x.pos >= 0).map(x => [Math.floor(x.t / 2), Math.floor(x.pos / 192)]), from: Math.floor(times[0] / 2), to: Math.floor((times.at(-1) + l[0].d) / 2), packets: fs.statSync(file).size / 192 };
}

// ── DVD ─────────────────────────────────────────────────────────
/** VTS_xx_0.IFO：声音、字幕的语言，字幕的颜色。audio：[[哪种, 语言]]，text：[[语言, 宽屏的编号, 加黑边的编号]] */
export function info(audio, text) {
  const b = Buffer.alloc(4 * B);
  b.write('DVDVIDEO-VTS', 0, 'latin1'); b.writeUInt32BE(1, 0xCC);
  b.writeUInt16BE(audio.length, 0x202);
  audio.forEach(([kind, l], i) => { b[0x204 + i * 8] = kind << 5 | 4; b.write(l, 0x206 + i * 8, 'latin1'); });
  b.writeUInt16BE(text.length, 0x254);
  text.forEach(([l], i) => { b[0x256 + i * 6] = 1; b.write(l, 0x258 + i * 6, 'latin1'); });
  // 两段节目：长的那段才算
  const t = B, one = 24, two = 24 + 0x100;
  b.writeUInt16BE(2, t); b.writeUInt32BE(two + 0x100, t + 4); b.writeUInt32BE(one, t + 12); b.writeUInt32BE(two, t + 20);
  b[t + one + 5] = 0x01; b[t + two + 4] = 0x01; b[t + two + 5] = 0x35;
  audio.forEach((_, i) => { b[t + two + 0x0C + i * 2] = 0x80 | i; });
  text.forEach(([, wide, letter], i) => { b[t + two + 0x1C + i * 4] = 0x80 | wide; b[t + two + 0x1D + i * 4] = wide; b[t + two + 0x1E + i * 4] = letter; b[t + two + 0x1F + i * 4] = wide; });
  for (let i = 0; i < 16; i++) { b[t + two + 0xA5 + i * 4] = 16 + i * 14; b[t + two + 0xA6 + i * 4] = 128; b[t + two + 0xA7 + i * 4] = 128; }
  return b;
}
