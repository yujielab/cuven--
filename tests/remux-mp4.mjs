// MP4 直接放（ios/Cuven/External/Remux/RemuxMP4.swift）：把 Swift 那份真的编出来，做出来的虚拟文件和 Worker 自己的函数逐字节比对，
// 再用 ffmpeg 解一遍看画面变没变，最后随机改坏几千份，看崩不崩、卡不卡。
// 用法：node tests/remux-mp4.mjs [样片放在哪]；SWIFTC 指定 swiftc，FUZZ 指定改坏多少份（默认 6000），
// ONLY=worker / texts / rest 只跑一部分（样片做好以后可以几部分同时跑）。
// 要 ffmpeg（libx264、libx265、libsvtav1、libxvid）；找不到 swiftc 或 ffmpeg 就跳过
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFile, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { internals } from './harness.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const has = (c, a) => spawnSync(c, a).status === 0;
const swiftc = [process.env.SWIFTC, 'swiftc'].filter(Boolean).find(c => has(c, ['--version']));
if (!swiftc || !has('ffmpeg', ['-version'])) { console.log('remux-mp4: 找不到 swiftc 或 ffmpeg，跳过'); process.exit(0); }

const keep = process.argv[2], part = p => !process.env.ONLY || process.env.ONLY === p;
const DIR = keep ? path.resolve(keep) : fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-mp4-'));
fs.mkdirSync(DIR, { recursive: true });
const at = f => path.join(DIR, f);
/** 几份几份同时做（每份都是另开的 ffmpeg，一个接一个要好几分钟） */
const sh = (c, a) => new Promise(r => execFile(c, a, { encoding: 'utf8', maxBuffer: 1 << 28 }, (e, stdout, stderr) => r({ status: e ? e.code ?? 1 : 0, stdout, stderr })));
const pool = async (list, fn, n = Math.max(2, Math.min(6, os.cpus().length))) => { const q = [...list.entries()]; await Promise.all(Array.from({ length: n }, async () => { for (let x; (x = q.shift());) await fn(x[1], x[0]); })); };

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 700) : ''); } };

// ── 样片 ─────────────────────────────────────────────────────────
function ff(out, args) {
  if (fs.existsSync(at(out))) return at(out);
  const r = spawnSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', ...args, at('part-' + out)], { encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`ffmpeg ${out}: ${r.stderr}`);
  fs.renameSync(at('part-' + out), at(out));
  return at(out);
}
const pic = (sec = 3, size = '320x180', fmt = 'yuv420p') => ['-f', 'lavfi', '-i', `testsrc2=size=${size}:rate=24000/1001,format=${fmt}`, '-t', String(sec)];
const tone = (hz, ch = '5.1') => ['-f', 'lavfi', '-i', `sine=${hz}:sample_rate=48000,aformat=channel_layouts=${ch}`];
const x265 = (extra = '') => ['-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', `log-level=error:keyint=24:min-keyint=24:bframes=3${extra}`];
const FAST = ['-movflags', '+faststart'];

// 盒子树：样片在这上面改（和 Swift、Worker 那两份各写各的），改完按新的位置重写块偏移
const INSIDE = { moov: 0, trak: 0, mdia: 0, minf: 0, stbl: 0, mvex: 0, stsd: 8 };
function parse(b, from = 0, to = b.length, parent = '') {
  const out = [];
  for (let o = from; o + 8 <= to;) {
    let n = b.readUInt32BE(o), h = 8;
    if (n === 1) { n = Number(b.readBigUInt64BE(o + 8)); h = 16; } else if (n === 0) n = to - o;
    const type = b.toString('latin1', o + 4, o + 8);
    const skip = parent === 'stsd' ? (/^(hev1|hvc1|dvhe|dvh1|avc1|avc3)$/.test(type) ? 78 : undefined) : INSIDE[type];
    const x = { type, at: o, h, size: n };
    if (skip === undefined) x.data = Buffer.from(b.subarray(o + h, o + n));
    else { x.pre = Buffer.from(b.subarray(o + h, o + h + skip)); x.kids = parse(b, o + h + skip, o + n, type); }
    out.push(x);
    o += n;
  }
  return out;
}
const len = x => x.raw ? x.raw.length : x.h + (x.hole ?? (x.data ? x.data.length : x.pre.length + x.kids.reduce((s, k) => s + len(k), 0)));
function bytes(x) {
  if (x.raw) return x.raw;
  const n = len(x), head = Buffer.alloc(x.h);
  if (x.h === 16) { head.writeUInt32BE(1); head.writeBigUInt64BE(BigInt(n), 8); } else head.writeUInt32BE(n);
  head.write(x.type, 4, 'latin1');
  return Buffer.concat([head, ...(x.hole !== undefined ? [] : x.data ? [x.data] : [x.pre, ...x.kids.map(bytes)])]);
}
const get = (x, p) => p.split('/').reduce((n, t) => n && n.kids.find(k => k.type === t), x);
const kind = t => get(t, 'mdia/hdlr').data.toString('latin1', 8, 12);
const traks = (top, k) => top.find(x => x.type === 'moov').kids.filter(x => x.type === 'trak' && (!k || kind(x) === k));
const entry = t => get(t, 'mdia/minf/stbl/stsd').kids[0];
const table = t => get(t, 'mdia/minf/stbl').kids.find(x => x.type === 'stco' || x.type === 'co64');
const offsets = x => Array.from({ length: x.data.readUInt32BE(4) }, (_, i) => x.type === 'stco' ? x.data.readUInt32BE(8 + i * 4) : Number(x.data.readBigUInt64BE(8 + i * 8)));

function edit(src, dst, fn) {
  if (fs.existsSync(at(dst))) return at(dst);
  let top = parse(fs.readFileSync(src));
  top = fn(top) || top;
  let p = 0;
  for (const x of top) { x.to = p; p += len(x); }
  const move = o => { const m = top.find(x => x.type === 'mdat' && o >= x.at + x.h && o < x.at + x.size); return m ? o - m.at + m.to : o; };
  for (const t of traks(top)) {
    const x = table(t), list = offsets(x).map(move), w = x.type === 'stco' ? 4 : 8;
    x.data = Buffer.concat([x.data.subarray(0, 8), Buffer.alloc(list.length * w)]);
    list.forEach((v, i) => (w === 4 ? x.data.writeUInt32BE(v, 8 + i * 4) : x.data.writeBigUInt64BE(BigInt(v), 8 + i * 8)));
  }
  const fd = fs.openSync(at('part-' + dst), 'w');
  fs.ftruncateSync(fd, p);
  for (const x of top) { const b = bytes(x); fs.writeSync(fd, b, 0, b.length, x.to); }
  fs.closeSync(fd);
  fs.renameSync(at('part-' + dst), at(dst));
  return at(dst);
}
/** hvcC 里只留下 keep 这几种（一个都不留 = 参数集只在码流里） */
function sets(t, keep = []) {
  const c = entry(t).kids.find(x => x.type === 'hvcC'), b = c.data, out = [];
  for (let p = 23, a = 0; a < b[22]; a++) {
    const from = p, n = b.readUInt16BE(p + 1);
    p += 3;
    for (let i = 0; i < n; i++) p += 2 + b.readUInt16BE(p);
    if (keep.includes(b[from] & 63)) out.push(b.subarray(from, p));
  }
  c.data = Buffer.concat([b.subarray(0, 22), Buffer.from([out.length]), ...out]);
}
const flags = (t, v) => { get(t, 'tkhd').data[3] = v; };
const name = (t, n) => { entry(t).type = n; };
/** 杜比视界的配置盒 */
function dolby(t, profile, level, compat, { el = 0, bl = 1 } = {}) {
  const d = Buffer.alloc(24);
  d[0] = 1; d[2] = profile << 1 | level >> 5; d[3] = (level & 31) << 3 | 4 | el << 1 | bl; d[4] = compat << 4;
  entry(t).kids.push({ type: profile > 7 ? 'dvvC' : 'dvcC', h: 8, data: d });
}
const front = top => { const m = top.find(x => x.type === 'moov'); return [...top.filter(x => x.type === 'ftyp'), m, ...top.filter(x => x.type !== 'ftyp' && x !== m)]; };
const back = top => { const m = top.find(x => x.type === 'moov'); return [...top.filter(x => x !== m), m]; };
/** stco 换成 co64 */
const wide = top => { for (const t of traks(top)) { const x = table(t), list = offsets(x); if (x.type === 'co64') continue; x.type = 'co64'; x.data = Buffer.concat([x.data.subarray(0, 8), Buffer.alloc(list.length * 8)]); list.forEach((v, i) => x.data.writeBigUInt64BE(BigInt(v), 8 + i * 8)); } };
const bare = t => { const e = entry(t); e.kids = e.kids.filter(x => x.type !== 'colr'); };

const cases = [];
/**
 * file：样片；want：结果里要对上的几项；fixed：该不该修；same = false：和 Worker 有意不一样（为什么写在 why）；
 * alone：修好的 hvcC 单独够不够用（把码流里的参数集去掉再解一遍）；check：虚拟文件里还要看什么；lost：藏起来的是第几条音轨（苹果解不了的）
 */
const add = (file, want = {}, o = {}) => cases.push({ file, want, fixed: false, same: true, ...o });
const HIDE = n => ({ fixed: true, same: false, why: '苹果解不了的音轨藏起来', lost: n });

function samples() {
  const aac = ['-c:a', 'aac', '-ac', '2'];
  const one = tone(440);
  // H.264：不用修
  add(ff('avc-fast.mp4', [...pic(), ...one, '-c:v', 'libx264', '-preset', 'veryfast', '-level', '4.0', ...aac, '-shortest', '-metadata:s:a:0', 'language=jpn', ...FAST]),
    { playable: true, audioPlayable: true, needsAV1: false, fragmented: false, quicktime: false, codecs: 'avc1.640028', frameRate: 24000 / 1001,
      tracks: [{ kind: 'vide', format: 'avc1', width: 320, height: 180, enabled: true, decodable: true }, { kind: 'soun', format: 'mp4a', channels: 2, lang: 'jpn', enabled: true, decodable: true }] });
  add(ff('avc-end.mp4', [...pic(), ...one, '-c:v', 'libx264', '-preset', 'ultrafast', ...aac, '-shortest']), { playable: true });
  add(ff('avc-10bit.mp4', [...pic(1, '320x180', 'yuv420p10le'), '-c:v', 'libx264', '-preset', 'ultrafast']), { playable: false, audioPlayable: true });
  add(ff('avc-422.mp4', [...pic(1, '320x180', 'yuv422p'), '-c:v', 'libx264', '-preset', 'ultrafast']), { playable: false });
  add(ff('avc-lossless.mp4', [...pic(1), '-c:v', 'libx264', '-preset', 'ultrafast', '-qp', '0']), { playable: false });
  // HEVC：ffmpeg 自己写的 hev1 / hvc1，moov 在前、在后
  for (const [tag, fixed] of [['hvc1', false], ['hev1', true]]) for (const [where, more] of [['fast', FAST], ['end', []]])
    add(ff(`${tag}-${where}.mp4`, [...pic(), ...one, ...x265(), '-tag:v', tag, ...aac, '-shortest', ...more]),
      { playable: true, codecs: 'hvc1.1.6.L60.90', tracks: [{ format: 'hvc1', decodable: true }, {}] }, { fixed });
  // 参数集每个关键帧都带一份的底片；后面几种都从它改出来
  const src = ff('src.mp4', [...pic(), ...one, ...x265(':repeat-headers=1'), '-tag:v', 'hev1', ...aac, '-shortest']);
  const hdr = ff('src-pq.mp4', [...pic(2, '640x360', 'yuv420p10le'), ...one, ...x265(':repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1'),
    '-color_primaries', 'bt2020', '-color_trc', 'smpte2084', '-colorspace', 'bt2020nc', '-tag:v', 'hvc1', ...aac, '-shortest', ...FAST]);
  const hlg = ff('src-hlg.mp4', [...pic(1, '640x360', 'yuv420p10le'), ...x265(':repeat-headers=1:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc'),
    '-color_primaries', 'bt2020', '-color_trc', 'arib-std-b67', '-colorspace', 'bt2020nc', '-tag:v', 'hvc1', ...FAST]);
  add(hdr, { range: 'PQ', playable: true, codecs: 'hvc1.2.4.L63.90' });
  add(hlg, { range: 'HLG' });
  add(edit(hdr, 'pq-nocolr.mp4', top => bare(traks(top, 'vide')[0])), { range: 'PQ' });
  add(edit(hlg, 'hlg-nocolr.mp4', top => bare(traks(top, 'vide')[0])), { range: 'HLG' });
  // hvcC 是空的 / 缺一样
  const good = { playable: true, tracks: [{ format: 'hvc1', decodable: true }, {}] };
  const PS = { fixed: true, alone: true };
  add(edit(src, 'ps-end.mp4', top => { sets(traks(top, 'vide')[0]); return back(top); }), good, PS);
  add(edit(src, 'ps-fast.mp4', top => { sets(traks(top, 'vide')[0]); return front(top); }), good, PS);
  add(edit(src, 'ps-hvc1.mp4', top => { sets(traks(top, 'vide')[0]); name(traks(top, 'vide')[0], 'hvc1'); return front(top); }), good, PS);
  add(edit(src, 'ps-no-pps.mp4', top => { sets(traks(top, 'vide')[0], [32, 33, 39]); return front(top); }), good, PS);
  add(edit(src, 'ps-only-sei.mp4', top => { sets(traks(top, 'vide')[0], [39]); return front(top); }), good, PS);
  add(edit(src, 'ps-co64.mp4', top => { sets(traks(top, 'vide')[0]); wide(top); return front(top); }), good, PS);
  add(edit(src, 'ps-wide.mp4', top => { sets(traks(top, 'vide')[0]); top.find(x => x.type === 'moov').h = 16; traks(top)[0].h = 16; return front(top); }), good, PS);
  add(edit(src, 'ps-mdat-first.mp4', top => {                    // 媒体数据在 moov 两边都有
    sets(traks(top, 'vide')[0]);
    const m = top.find(x => x.type === 'mdat'), all = traks(top).flatMap(t => offsets(table(t))).sort((x, y) => x - y);
    const half = all[all.length >> 1] - m.at - m.h;
    return [...top.filter(x => x.type === 'ftyp'), { ...m, data: m.data.subarray(0, half), size: m.h + half }, top.find(x => x.type === 'moov'),
      { ...m, at: m.at + half, data: m.data.subarray(half), size: m.size - half }];
  }), good, PS);
  add(edit(hdr, 'ps-pq.mp4', top => { const v = traks(top, 'vide')[0]; sets(v); name(v, 'hev1'); bare(v); }), { ...good, range: 'PQ' }, PS);
  // 前面垫一个 free：开头那一截超过 64 KB 就不放内存
  for (const [n, k] of [['ps-pad.mp4', 3 << 10], ['ps-pad-big.mp4', 1200 << 10]])
    add(edit(src, n, top => { sets(traks(top, 'vide')[0]); const f = front(top); f.splice(1, 0, { type: 'free', h: 8, data: Buffer.alloc(k, 7) }); return f; }), good, PS);
  // 加密用的辅助数据的偏移（saio）也要跟着移，32 位、64 位、带类型的三种写法
  add(edit(src, 'ps-saio.mp4', top => {
    sets(traks(top, 'vide')[0]);
    const f = front(top), to = f[0].size + 5000, w = (v, ...n) => Buffer.concat([Buffer.from([v, 0, 0, n.length > 2 ? 1 : 0]), ...n.map(([k, x]) => { const b = Buffer.alloc(k); b.writeUIntBE(x, k - 4, 4); return b; })]);
    get(traks(top, 'vide')[0], 'mdia/minf/stbl').kids.push({ type: 'saio', h: 8, data: w(0, [4, 1], [4, to]) }, { type: 'saio', h: 8, data: w(1, [4, 1], [8, to]) },
      { type: 'saio', h: 8, data: w(0, [4, 0x63656e63], [4, 0], [4, 2], [4, 9], [4, to]) });
    return f;
  }), good, PS);
  // 视频轨停用
  add(edit(src, 'off-ps.mp4', top => { const v = traks(top, 'vide')[0]; sets(v); flags(v, 0); return front(top); }), good, PS);
  add(edit(src, 'off-hev1.mp4', top => { flags(traks(top, 'vide')[0], 2); return back(top); }), { ...good, tracks: [{ format: 'hvc1', enabled: true }, { enabled: true }] }, { fixed: true });
  add(edit(at('avc-fast.mp4'), 'off-avc.mp4', top => flags(traks(top, 'vide')[0], 0)), { playable: true, tracks: [{ format: 'avc1', enabled: true }, {}] }, { fixed: true });
  add(edit(at('avc-end.mp4'), 'off-avc-end.mp4', top => flags(traks(top, 'vide')[0], 0)), { playable: true }, { fixed: true });
  // 杜比视界。x265 把自己的参数写成一段 2 KB 多的 SEI，ffmpeg 会放进 hvcC：先去掉，Worker 那边才看得见后面的杜比配置（它只找 600 字节）
  const HLG84 = { same: false, why: '8.4 档苹果规定写 hvc1' };
  const dv = (n, from, fn, want, o = {}) => add(edit(from, n, top => { const v = traks(top, 'vide')[0]; if (!o.sei) sets(v, [32, 33, 34]); fn(v); return front(top); }), want, { fixed: true, ...o });
  dv('dv5-dvhe.mp4', hdr, v => { name(v, 'dvhe'); dolby(v, 5, 6, 0); }, { dvProfile: 5, range: 'PQ', codecs: 'dvh1.05.06', tracks: [{ format: 'dvh1' }, {}], playable: true });
  dv('dv5-ps.mp4', hdr, v => { sets(v); name(v, 'dvhe'); dolby(v, 5, 6, 0); flags(v, 0); }, { dvProfile: 5, codecs: 'dvh1.05.06', playable: true }, { alone: true });
  dv('dv5-hev1-ps.mp4', hdr, v => { sets(v); name(v, 'hev1'); dolby(v, 5, 6, 0); }, { codecs: 'dvh1.05.06' }, { alone: true });
  dv('dv81-hvc1.mp4', hdr, v => dolby(v, 8, 6, 1), { dvProfile: 8, range: 'PQ', codecs: 'dvh1.08.06', playable: true });
  dv('dv82-hvc1.mp4', at('hvc1-fast.mp4'), v => dolby(v, 8, 3, 2), { range: 'SDR', codecs: 'dvh1.08.03' });
  dv('dv84-hev1.mp4', hlg, v => { name(v, 'hev1'); bare(v); dolby(v, 8, 7, 4); }, { range: 'HLG', dvProfile: 8, codecs: 'hvc1.2.4.L63.90', tracks: [{ format: 'hvc1' }] }, HLG84);
  dv('dv81-dvh1.mp4', hdr, v => { name(v, 'dvh1'); dolby(v, 8, 6, 1); }, { codecs: 'dvh1.08.06' }, { fixed: false });
  dv('dv81-sei.mp4', hdr, v => { name(v, 'hev1'); dolby(v, 8, 6, 1); }, { codecs: 'dvh1.08.06' }, { sei: true, same: false, why: 'dvvC 在 600 字节以外' });
  // 7 档、4 档单轨：叫 hvc1，杜比的配置盒藏起来，和一份普通的 HDR10 没有两样
  const plain = { same: false, why: '7 档单轨当普通 HEVC 放', check: b => !b.includes('dvcC') && b.includes('hvc1') && !b.includes('dvh1') };
  dv('dv7-hev1.mp4', hdr, v => { name(v, 'hev1'); dolby(v, 7, 6, 6, { el: 1 }); }, { dvProfile: 7, range: 'PQ', codecs: 'hvc1.2.4.L63.90', playable: true }, plain);
  dv('dv7-hvc1.mp4', hdr, v => dolby(v, 7, 6, 6, { el: 1 }), { codecs: 'hvc1.2.4.L63.90', playable: true }, plain);
  dv('dv7-dvhe-ps.mp4', hdr, v => { sets(v); name(v, 'dvhe'); dolby(v, 7, 6, 6, { el: 1 }); }, { codecs: 'hvc1.2.4.L63.90', playable: true }, { ...plain, alone: true });
  dv('dv4-dvhe.mp4', at('hvc1-fast.mp4'), v => { name(v, 'dvhe'); dolby(v, 4, 3, 2, { el: 1 }); }, { dvProfile: 4, range: 'SDR', codecs: 'hvc1.1.6.L60.90', playable: true }, plain);
  // 双轨的 7 档：第二条视频轨是单独的增强层，关着；第一条照修，它不打开
  add(edit(hdr, 'dv7-dual.mp4', top => {
    const m = top.find(x => x.type === 'moov'), v = traks(top, 'vide')[0], el = parse(bytes(v))[0];
    name(v, 'hev1'); sets(v); name(el, 'dvhe'); sets(el, []); dolby(el, 7, 6, 6, { el: 1, bl: 0 }); flags(el, 2);
    m.kids.splice(m.kids.indexOf(v) + 1, 0, el);
  }), { playable: true, tracks: [{ format: 'hvc1', enabled: true }, { format: 'dvh1', enabled: false, decodable: false }, {}] }, PS);
  // 第一帧里没有参数集：补不了，原样放
  add(edit(at('hev1-fast.mp4'), 'ps-none.mp4', top => sets(traks(top, 'vide')[0])), { playable: false, tracks: [{ format: 'hev1', decodable: false }, {}] });
  // 一层样本入口两份：补参数集不做，改名照改
  add(edit(at('hev1-fast.mp4'), 'two-entries.mp4', top => { const s = get(traks(top, 'vide')[0], 'mdia/minf/stbl/stsd'); s.kids.push(s.kids[0]); s.pre.writeUInt32BE(2, 4); }), good, { fixed: true });
  // 好几条音轨、文字、章节
  add(ff('audio.mp4', [...pic(2), ...tone(440), ...tone(550, '7.1'), ...x265(), '-tag:v', 'hev1', '-map', '0:v', ...'1:a 1:a 1:a 1:a 1:a 1:a 1:a 2:a 1:a'.split(' ').flatMap(m => ['-map', m]),
    '-strict', '-2', '-c:a:0', 'aac', '-c:a:1', 'ac3', '-c:a:2', 'eac3', '-c:a:3', 'flac', '-c:a:4', 'alac', '-c:a:5', 'libopus', '-c:a:6', 'libmp3lame', '-ac:a:6', '2', '-c:a:7', 'aac', '-c:a:8', 'dca',
    '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=chi', '-t', '2', ...FAST]), {
    playable: true, audioPlayable: true, tracks: [{ format: 'hvc1' }, { format: 'mp4a', channels: 6, lang: 'eng', enabled: true, decodable: true }, { format: 'ac-3', channels: 6, lang: 'chi', enabled: false, decodable: true },
      { format: 'ec-3', channels: 6, decodable: true }, { format: 'fLaC', channels: 6, decodable: true }, { format: 'alac', channels: 6, decodable: true }, { format: 'Opus', channels: 6, decodable: true },
      { format: 'mp4a', codec: 'mp4a.6B', decodable: true }, { format: 'mp4a', codec: 'mp4a.40.2', channels: 8, decodable: true }], silent: false }, HIDE(8));
  // E-AC-3 的 7.1（5.1 加一路附属流）：ffmpeg 编不出来，把配置盒换成真片子里的写法
  add(edit(at('audio.mp4'), 'ec3-71.mp4', top => {
    const e = entry(traks(top, 'soun')[2]), i = e.data.indexOf('dec3') - 4;
    e.data = Buffer.concat([e.data.subarray(0, i), Buffer.from('0000000e6465633314 00200f0202'.replace(' ', ''), 'hex'), e.data.subarray(i + e.data.readUInt32BE(i))]);
  }), { tracks: t => t[3].format === 'ec-3' && t[3].channels === 8 }, HIDE(8));
  add(ff('dts.mp4', [...pic(1), ...one, '-c:v', 'libx264', '-preset', 'ultrafast', '-strict', '-2', '-c:a', 'dca', '-t', '1']), { playable: true, audioPlayable: false, silent: true, tracks: [{}, { codec: 'mp4a.A9', decodable: false }] });
  // 默认那条是 DTS，后面跟着一条 AAC（关着的）：DTS 藏起来，AAC 打开。moov 在前在后都一样；分片的两条都不动
  const both = [...pic(1), ...one, ...tone(660), '-map', '0:v', '-map', '1:a', '-map', '2:a', '-c:v', 'libx264', '-preset', 'ultrafast', '-strict', '-2', '-c:a:0', 'dca', '-c:a:1', 'aac', '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=chi', '-t', '1'];
  const rest = { playable: true, audioPlayable: true, silent: true, tracks: [{ format: 'avc1' }, { codec: 'mp4a.40.2', lang: 'chi', enabled: true, decodable: true }] };
  add(ff('dts-aac.mp4', both), rest, HIDE(0));
  add(ff('dts-aac-fast.mp4', [...both, ...FAST]), rest, HIDE(0));
  add(ff('dts-aac-frag.mp4', [...both, '-movflags', '+frag_keyframe+empty_moov+default_base_moof']), { fragmented: true, silent: true, tracks: [{}, { decodable: false, enabled: true }, { decodable: true, enabled: false }] });
  // MOV：时间码轨、PCM、Macintosh 的语言编号
  add(ff('tc.mov', [...pic(2), ...one, ...x265(), '-tag:v', 'hev1', '-c:a', 'pcm_s24le', '-timecode', '01:00:00:00', '-metadata:s:a:0', 'language=jpn', '-shortest']),
    { playable: true, audioPlayable: true, tracks: [{ format: 'hvc1', lang: undefined }, { lang: 'jpn', decodable: true, channels: 6 }, { kind: 'tmcd', format: 'tmcd' }] }, { fixed: true });
  add(ff('eng.mov', [...pic(1), ...one, '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'pcm_s16le', '-ac', '1', '-metadata:s:a:0', 'language=eng', '-shortest']), { quicktime: true, tracks: [{}, { lang: 'eng', channels: 1, codec: 'sowt' }] });
  add(edit(at('avc-fast.mp4'), 'elng.mp4', top => { const m = get(traks(top, 'soun')[0], 'mdia'); m.kids.splice(1, 0, { type: 'elng', h: 8, data: Buffer.from('\0\0\0\0zh-Hant\0') }); }), { tracks: [{}, { lang: 'zh-Hant' }] });
  add(ff('aac.mov', [...pic(1), ...one, '-c:v', 'prores_ks', '-c:a', 'aac', '-ac', '2', '-shortest']), { playable: true, audioPlayable: true, tracks: [{}, { format: 'mp4a', codec: 'mp4a.40.2', channels: 2, decodable: true }] });
  add(edit(ff('src-tc.mov', [...pic(2), ...one, ...x265(':repeat-headers=1'), '-tag:v', 'hev1', '-c:a', 'pcm_s16le', '-timecode', '01:00:00:00', '-shortest']),
    'ps-tc.mov', top => { sets(traks(top, 'vide')[0]); return front(top); }), { playable: true, tracks: [{ format: 'hvc1' }, {}, { kind: 'tmcd' }] }, PS);
  // 分片
  const FRAG = ['-movflags', '+frag_keyframe+empty_moov+default_base_moof'];
  const cut = ff('frag.mp4', [...pic(), ...one, ...x265(':repeat-headers=1'), '-tag:v', 'hev1', ...aac, '-shortest', ...FRAG]);
  add(cut, { fragmented: true, playable: true, tracks: [{ format: 'hvc1' }, {}] }, { fixed: true });
  // 分片里的位置都是相对的（default_base_moof），样片可以随便改大小；真的文件不一定，所以不补
  add(edit(cut, 'frag-ps.mp4', top => sets(traks(top, 'vide')[0])), { fragmented: true, playable: false });
  add(edit(cut, 'frag-off.mp4', top => flags(traks(top, 'vide')[0], 0)), { fragmented: true, playable: true, tracks: [{ enabled: true, format: 'hvc1' }, {}] }, { fixed: true, same: false, why: '分片的也打开停用的视频轨' });
  // 上面这些随便搭配：每一份都要和 Worker 一样
  let s = 20261222;
  const any = n => { s = Math.imul(s ^ s >>> 15, 0x2c1b3c6d) + 0x9e3779b9 | 0; return ((s ^ s >>> 13) >>> 0) % n; };
  for (let i = 0; i < 120; i++) {
    const from = [src, hdr, at('src-tc.mov'), at('hvc1-end.mp4')][any(4)], box = (n, k) => ({ type: n, h: 8, data: Buffer.alloc(k, any(200)) });
    const real = from !== at('hvc1-end.mp4');       // 码流里带着参数集的才补得成
    edit(from, `mix${i}.mp4`, top => {
      const v = traks(top, 'vide')[0], stbl = get(v, 'mdia/minf/stbl'), moov = top.find(x => x.type === 'moov');
      name(v, ['hev1', 'hvc1', 'dvhe', 'dvh1'][any(4)]);
      if (any(3)) sets(v, [[], [32], [33, 34], [32, 33, 34], [34]][real ? any(5) : 3]);
      if (any(3) === 0) { sets(v, [[], [32, 33, 34]][real ? any(2) : 1]); dolby(v, ...[[5, 6, 0], [8, 6, 1], [8, 7, 4], [8, 3, 2]][any(4)]); }
      if (any(3) === 0) flags(v, [0, 2, 4][any(3)]);
      if (any(3) === 0) wide(top);
      for (const x of [moov, v, get(v, 'mdia'), stbl]) if (any(5) === 0) x.h = 16;
      if (any(3) === 0) stbl.kids.splice(1 + any(stbl.kids.length), 0, box('sgpd', any(300)));
      if (any(3) === 0) moov.kids.splice(any(moov.kids.length + 1), 0, box('udta', any(3000)));
      if (any(4) === 0) entry(v).kids.unshift(box('pasp', 8));
      if (any(2)) top = front(top); else top = back(top);
      if (any(3) === 0) top.splice(1, 0, box(any(2) ? 'free' : 'skip', any(90000)));
      if (any(4) === 0) top.push(box('free', any(90000)));
      return top;
    });
    const b = fs.readFileSync(at(`mix${i}.mp4`)), k = b.indexOf('dvvC');
    add(at(`mix${i}.mp4`), { audioPlayable: true, playable: true }, { fixed: undefined, alone: false, ...(k > 0 && b[k + 8] >> 4 === 4 ? HLG84 : {}) });
  }
  // 别的编码
  add(ff('av1.mp4', [...pic(1, '320x180', 'yuv420p10le'), '-c:v', 'libsvtav1', '-preset', '12', '-svtav1-params', 'lp=2']), { playable: true, needsAV1: true, codecs: 'av01.0.00M.10' });
  add(ff('mpeg4.mp4', [...pic(1), '-c:v', 'mpeg4']), { playable: true, codecs: 'mp4v.20.1' });
  add(ff('xvid-asp.mp4', [...pic(1), '-c:v', 'libxvid', '-bf', '2', '-flags', '+qpel']), { playable: false });
  add(ff('mpeg2.mp4', [...pic(1), '-c:v', 'mpeg2video']), { playable: false, codecs: 'mp4v.61' });
  add(ff('vp9.mp4', [...pic(1), '-c:v', 'libvpx-vp9', '-deadline', 'realtime', '-cpu-used', '8']), { playable: false });
  // moov 大过 64 KB：要读第二次
  const long = ff('src-long.mp4', ['-f', 'lavfi', '-i', 'color=c=navy:size=64x64:rate=60', '-t', '400', ...x265(':repeat-headers=1'), '-tag:v', 'hev1']);
  add(edit(long, 'long-end.mp4', top => { sets(traks(top, 'vide')[0]); return back(top); }), { playable: true, frameRate: 60 }, PS);
  add(edit(long, 'long-fast.mp4', top => { sets(traks(top, 'vide')[0]); return front(top); }), { playable: true }, PS);
  add(edit(long, 'long-ok.mp4', top => { name(traks(top, 'vide')[0], 'hvc1'); return front(top); }), { playable: true });
  // 毫秒精度的时间戳：间隔不齐，要算平均
  add(ff('ms.mp4', [...pic(8), ...x265(), '-tag:v', 'hvc1', '-video_track_timescale', '1000']), { frameRate: v => Math.abs(v - 23.976) < 0.05 });
  // SPS 前面那些长短不定的字段：换着花样编，不写 colr，看 VUI 里的传输特性读不读得对
  const vui = [':ref=5:b-adapt=2:rc-lookahead=10', ':temporal-layers=3', ':scaling-list=default', ':sar=4\\:3:overscan=show:videoformat=pal', ':sar=1000\\:999', ':no-amp=1:no-sao=1:tu-intra-depth=3',
    ':bframes=8:rc-lookahead=20:b-pyramid=1:open-gop=1', ':display-window=0,2,0,2:hrd=1:vbv-maxrate=2000:vbv-bufsize=2000', ':ctu=16:min-cu-size=8:max-tu-size=16', ':uhd-bd=0:hdr10=1:chromaloc=2'];
  vui.forEach((v, i) => {
    const pq = i % 2 === 0, f = ff(`src-vui${i}.mp4`, [...pic(1, i % 3 ? '322x182' : '1920x1080', i % 4 === 3 ? 'yuv422p10le' : 'yuv420p10le'), '-frames:v', '12', ...x265(`:colorprim=bt2020:transfer=${pq ? 'smpte2084' : 'arib-std-b67'}:colormatrix=bt2020nc${v}`), '-tag:v', 'hvc1']);
    add(edit(f, `vui${i}.mp4`, top => bare(traks(top, 'vide')[0])), { range: pq ? 'PQ' : 'HLG' });
  });
  // 大过 32 MB 的 moov：只读开头 4 MB，改名照改；补参数集不做
  const fat = (n, fn) => edit(at('hev1-fast.mp4'), n, top => { fn(top); top.find(x => x.type === 'moov').kids.push({ type: 'udta', h: 8, data: Buffer.alloc(33 << 20, 1) }); return front(top); });
  add(fat('fat-hev1.mp4', () => {}), good, { fixed: true });
  add(fat('fat-off.mp4', top => flags(traks(top, 'vide')[0], 0)), { ...good, tracks: [{ format: 'hvc1', enabled: true }, {}] }, { fixed: true, same: false, why: 'Worker 不碰超过 24 MB 的 moov' });
  add(fat('fat-ps.mp4', top => sets(traks(top, 'vide')[0])), { playable: false });
  // moov 末尾垫着零、垫着读不懂的东西
  const tail = (top, b) => { sets(traks(top, 'vide')[0]); top.find(x => x.type === 'moov').kids.push({ raw: b }); return front(top); };
  add(edit(src, 'junk-4.mp4', top => tail(top, Buffer.alloc(4))), good, PS);
  add(edit(src, 'junk-zero.mp4', top => tail(top, Buffer.alloc(24))), good, { ...PS, same: false, why: 'moov 末尾垫着一串 0' });
  add(edit(src, 'junk-ff.mp4', top => tail(top, Buffer.alloc(24, 255))), { playable: false, tracks: [{ format: 'hev1', decodable: false }, {}] });
  // 超过 4 GB：稀疏文件，中间是一个空的 free
  const gap = (top, n) => { const f = front(top); f.splice(2, 0, { type: 'free', h: 16, hole: n }); return f; };
  add(edit(src, 'big-co64.mp4', top => { sets(traks(top, 'vide')[0]); wide(top); return gap(top, 4600 * 1048576); }), good, { ...PS, big: true });
  add(edit(src, 'big-end.mp4', top => { sets(traks(top, 'vide')[0]); wide(top); const m = back(top); m.splice(1, 0, { type: 'free', h: 16, hole: 4600 * 1048576 }); return m; }), good, { ...PS, big: true });
  // 32 位的偏移加上 Δ 就装不下了：不修，原样放
  add(edit(src, 'big-overflow.mp4', top => {
    sets(traks(top, 'vide')[0]);
    const f = front(top), before = len(f[0]) + len(f[1]) + 16, last = Math.max(...traks(top).flatMap(t => offsets(table(t)))) - top.find(x => x.type === 'mdat').at;
    f.splice(2, 0, { type: 'free', h: 16, hole: 0xffffffff - 60 - last - before });
    return f;
  }), { playable: false, tracks: [{ format: 'hev1', decodable: false }, {}] }, { big: true });
}
samples();

// ── 编出来 ───────────────────────────────────────────────────────
const bin = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-mp4-bin-')), 't');
{
  const c = spawnSync(swiftc, ['-swift-version', '5', '-O', '-o', bin, path.join(HERE, 'remux-mp4/main.swift'),
    ...['RemuxTypes', 'RemuxMP4', 'RemuxMP4Text'].map(f => path.join(HERE, `../ios/Cuven/External/Remux/${f}.swift`))], { encoding: 'utf8' });
  ok(c.status === 0 && !/warning:/.test(c.stderr), '编得过，没有警告', c.stderr);
  if (c.status !== 0) process.exit(1);
}

// ── 和 Worker 自己的函数逐字节比 ─────────────────────────────────
const W = await internals();
const size = f => fs.statSync(f).size;
function slice(f, a, b) {
  const fd = fs.openSync(f), out = Buffer.alloc(Math.max(0, Math.min(b, size(f)) - a));
  try { return out.subarray(0, fs.readSync(fd, out, 0, out.length, a)); } finally { fs.closeSync(fd); }
}
/** Worker 会出的虚拟文件：多大、[a, b) 是什么 */
async function worker(f) {
  const n = size(f), r = await W.psfixBuild(async (a, b) => new Uint8Array(slice(f, a, b + 1)), n);
  // 不进 psfix 的：/stream 一边出一边改名
  if (!r.plan) return { why: r.no, size: n, slice: (a, b) => { const u = new Uint8Array(slice(f, a, b)); W.patchSafariMp4Buffer(u); return Buffer.from(u); } };
  const { s, n: old, d, moov } = r.plan, e = s + moov.length;
  return { why: r.what, size: n + d, slice: (a, b) => Buffer.concat([slice(f, Math.min(a, s), Math.min(b, s)),
    Buffer.from(moov.subarray(Math.max(0, a - s), Math.max(0, b - s))), slice(f, Math.max(a, e) - d, Math.max(b, e) - d)]) };
}
/** 每一帧解出来的画面和声音（MD5）；报了错也算不一样 */
const hash = async (f, map = ['-map', '0:v', '-map', '0:a?'], more = []) => {
  const r = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-threads', '2', '-i', f, ...map, ...more, '-f', 'framehash', '-hash', 'md5', '-']);
  return { frames: r.stdout.split('\n').filter(l => l && l[0] !== '#'), err: r.stderr.trim() };
};
/** 原来的画面和声音，藏起来的那条不算 */
const kept = c => ['-map', '0:v', '-map', '0:a?', ...c?.lost === undefined ? [] : ['-map', `-0:a:${c.lost}`]];
const match = (want, got) => typeof want === 'function' ? want(got)
  : typeof want === 'number' && !Number.isInteger(want) ? Math.abs(want - got) < 1e-6
    : want && typeof want === 'object' ? !!got && Object.keys(want).every(k => match(want[k], got[k])) && (!Array.isArray(want) || want.length === got.length) : want === got;

const virtual = c => at('virtual-' + path.basename(c.file));
const run = spawnSync(bin, ['run'], { input: cases.map(c => `${c.file}\t${part('worker') ? virtual(c) : ''}\n`).join(''), encoding: 'utf8', maxBuffer: 1 << 28 });
const got = run.stdout.split('\n').filter(l => l.startsWith('{')).map(l => JSON.parse(l));
ok(got.length === cases.length, '每一份都有结果', [got.length, cases.length, run.stdout.slice(-300), run.stderr.slice(-300)]);

let compared = 0, decoded = 0;
if (part('worker')) await pool(cases, async (c, i) => {
  const g = got[i], n = path.basename(c.file), v = virtual(c);
  if (!g) return;
  ok(!g.error, `${n}：读得出来`, g.error);
  if (g.error) return;
  ok(!g.ranges, `${n}：随便取一段都对得上`, g.ranges);
  ok(match(c.want, g), `${n}：说明对`, { want: c.want, got: { ...g, file: undefined, pieces: undefined, reads: undefined } });
  if (c.fixed === undefined) c.fixed = !!g.patch;
  ok(c.fixed === !!g.patch, `${n}：${c.fixed ? '要修' : '不用修'}`, g.patch);
  if (!c.fixed) ok(g.virtualSize === g.size && g.pieces.length === 1 && g.pieces[0] === `f0-${g.size}`, `${n}：原样一整截`, g.pieces);
  ok(g.reads.length <= 5 && g.reads.reduce((s, [, k]) => s + k, 0) < 5 << 20, `${n}：只读文件头`, g.reads);
  // 大文件只比两头：中间是空的
  const w = await worker(c.file), M = 4 << 20;
  const same = g.virtualSize === w.size && [[0, M], [Math.max(0, w.size - M), w.size]].every(([a, b]) => slice(v, a, b).equals(w.slice(a, b)));
  ok(same === c.same, `${n}：${c.same ? '和 Worker 逐字节一样' : '和 Worker 有意不一样（' + c.why + '）'}`, { worker: w.why, size: [w.size, g.virtualSize] });
  if (same) compared++;
  if (c.check) ok(c.check(fs.readFileSync(v)), `${n}：虚拟文件里的写法对`);
  if (!c.fixed) return;
  // 画面、声音一帧不变；补好的 hvcC 单独就够用（苹果只看它，码流里的那份不认）
  const a = await hash(c.file, kept(c)), b = await hash(v);
  ok(a.frames.length > 0 && a.frames.join() === b.frames.join() && !b.err, `${n}：解出来一帧不变`, { frames: [a.frames.length, b.frames.length], err: b.err });
  decoded += b.frames.length;
  if (c.alone) {
    const x = at('alone-' + n);
    const r = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-i', v, '-map', '0:v:0', '-c', 'copy', '-tag:v', 'hvc1', '-bsf:v', 'filter_units=remove_types=32-34', x]);
    const only = await hash(x, ['-map', '0:v:0']), first = await hash(c.file, ['-map', '0:v:0']);
    const md5 = h => h.frames.map(l => l.split(',').pop().trim()).join();
    ok(r.status === 0 && first.frames.length > 0 && md5(only) === md5(first) && !only.err, `${n}：只靠 hvcC 里的参数集也解得出来`, { n: [first.frames.length, only.frames.length], err: r.stderr + only.err });
    fs.rmSync(x, { force: true });
  }
});
if (part('worker')) for (const c of cases) fs.rmSync(virtual(c), { force: true });

// ── 加字幕轨 ─────────────────────────────────────────────────────
if (part('texts')) {
  const zh = [[0.5, 1.25, '你好，世界'], [1, 1.8, '叠在一起的一句'], [2, 2.6, '第一行\n第二行 <不是标签> & 😀']], en = [[0, 0.7, 'Hello.'], [0.7, 1.9, 'Right after.'], [2.2, 900, 'Longer than the film']];
  fs.writeFileSync(at('texts.json'), JSON.stringify([{ lang: 'zh-Hans', name: '简体（外挂）', isDefault: true, lines: zh }, { lang: 'en', name: '', lines: en }, { lang: 'fr', name: 'none', lines: [] },
    { lang: 'und', name: 'Forced', forced: true, lines: [[1, 2, 'SIGN']] }]));
  // 自己带着字幕轨的：编号、分组要接得上
  fs.writeFileSync(at('own.srt'), '1\n00:00:00,200 --> 00:00:01,000\nOwn track\n');
  ff('own-subs.mp4', ['-i', at('avc-end.mp4'), '-i', at('own.srt'), '-map', '0', '-map', '1', '-c', 'copy', '-c:s', 'mov_text', '-metadata:s:s:0', 'language=jpn', ...FAST]);
  const files = ['avc-fast.mp4', 'avc-end.mp4', 'hev1-fast.mp4', 'hvc1-end.mp4', 'ps-fast.mp4', 'ps-end.mp4', 'ps-co64.mp4', 'ps-wide.mp4', 'ps-mdat-first.mp4', 'ps-pad-big.mp4', 'ps-saio.mp4', 'off-ps.mp4', 'dv5-ps.mp4',
    'dv7-dual.mp4', 'audio.mp4', 'tc.mov', 'eng.mov', 'junk-4.mp4', 'junk-zero.mp4', 'own-subs.mp4', 'av1.mp4', 'long-fast.mp4', 'big-co64.mp4', 'big-end.mp4'];
  // 加不了的照原样
  const not = ['frag.mp4', 'big-overflow.mp4', 'fat-ps.mp4', 'junk-ff.mp4'];
  const r = spawnSync(bin, ['run'], { input: [...files, ...not].map(f => `${at(f)}\t${at('texts-' + f)}\t${at('texts.json')}\n`).join(''), encoding: 'utf8', maxBuffer: 1 << 28 });
  const out = r.stdout.split('\n').filter(l => l.startsWith('{')).map(l => JSON.parse(l));
  ok(out.length === files.length + not.length, '加字幕：每一份都有结果', [out.length, r.stderr.slice(-300)]);
  const srt = (f, i) => sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-i', f, '-map', `0:s:${i}`, '-f', 'srt', '-']);
  const clock = s => { const [h, m, x] = s.replace(',', '.').split(':'); return h * 3600 + m * 60 + +x; };
  const cues = t => t.trim().split(/\n\n(?=\d+\n)/).filter(Boolean).map(b => { const l = b.split('\n'), [a, z] = l[1].split(' --> ').map(clock); return [a, z, l.slice(2).join('\n')]; });
  const probe = async f => JSON.parse((await sh('ffprobe', ['-v', 'error', '-show_streams', '-show_format', '-of', 'json', f])).stdout || '{}');
  await pool(files, async (f, i) => {
    const g = out[i], v = at('texts-' + f);
    ok(g && !g.error && !g.ranges && g.tail > 0, `${f}：加上了字幕，随便取一段都对得上`, g && { ...g, pieces: undefined });
    if (!g || g.error) return;
    const a = await probe(at(f)), b = await probe(v);
    // 藏起来的那条（苹果解不了的音轨）不算
    a.streams = a.streams.filter(s => s.codec_name !== 'dts');
    const subs = b.streams.filter(s => s.codec_name === 'mov_text'), own = a.streams.filter(s => s.codec_name === 'mov_text').length, mine = subs.slice(own);
    const len = +a.format.duration, few = len < 1.01;        // 一秒的样片里没有第三条
    ok(mine.length === (few ? 2 : 3) && b.streams.length === a.streams.length + mine.length && new Set(mine.map(s => s.id)).size === mine.length && !b.streams.slice(0, -mine.length).some(s => mine.some(m => m.id === s.id)), `${f}：多了三条，编号不重`, b.streams.map(s => [s.codec_name, s.id]));
    ok(mine.map(s => s.tags?.language).join() === (few ? 'zho,eng' : 'zho,eng,und') && mine.map(s => s.disposition.default).join() === (few ? '1,0' : '1,0,0'), `${f}：语言、默认对`, mine.map(s => [s.tags, s.disposition.default]));
    // ffmpeg 不读轨道的名字：自己看 moov 里的盒子
    const moov = slice(v, g.patch.at, g.patch.at + g.memory), trak = moov.lastIndexOf('trak', moov.indexOf('zh-Hans\0'));
    ok(moov.subarray(trak).includes('name简体（外挂）') && moov.subarray(trak).includes('简体（外挂）\0'), `${f}：名字对`);
    ok(Math.abs(+b.format.duration - len) < 0.05 && mine.every(s => +s.duration <= len + 0.05), `${f}：片子没变长`, [len, b.format.duration, mine.map(s => s.duration)]);
    ok(g.tracks.slice(-mine.length).every(t => t.kind === 'sbtl' && t.format === 'tx3g') && g.tracks.at(-mine.length).lang === 'zh-Hans', `${f}：说明里也有`, g.tracks.slice(-3));
    // 时间切成一段一段的：叠着的那一会儿两句都在；比片子长的切掉
    const want = [[[0.5, 1, '你好，世界'], [1, 1.25, '你好，世界\n叠在一起的一句'], [1.25, 1.8, '叠在一起的一句'], [2, 2.6, zh[2][2]]], [[0, 0.7, 'Hello.'], [0.7, 1.9, 'Right after.'], [2.2, 900, en[2][2]]], [[1, 2, 'SIGN']]];
    for (const [k, w] of want.slice(0, mine.length).entries()) {
      const t = await srt(v, own + k), got = cues(t.stdout.replace(/\r/g, '').replace(/<\/?font[^>]*>/g, ''));
      const cut = w.filter(c => c[0] < len - 0.0015).map(c => [c[0], Math.min(c[1], len), c[2]]);
      ok(got.length === cut.length && got.every((c, j) => Math.abs(c[0] - cut[j][0]) < 0.02 && Math.abs(c[1] - cut[j][1]) < 0.06 && c[2] === cut[j][2]), `${f}：第 ${k + 1} 条字幕对`, { got, cut, err: t.stderr.slice(0, 200) });
    }
    if (own) ok(/Own track/.test((await srt(v, 0)).stdout), `${f}：自己的字幕还在`);
    const x = await hash(at(f), kept(cases.find(c => c.file === at(f)))), y = await hash(v);
    ok(x.frames.length > 0 && x.frames.join() === y.frames.join(), `${f}：加了字幕，画面声音一帧不变`, [x.frames.length, y.frames.length, y.err.slice(0, 200)]);
  });
  not.forEach((f, i) => { const g = out[files.length + i], c = got[cases.findIndex(c => path.basename(c.file) === f)]; ok(g && !g.tail && !g.error && g.virtualSize === c?.virtualSize, `${f}：加不了，照原样放`, g && { ...g, pieces: undefined }); });
  for (const f of [...files, ...not]) fs.rmSync(at('texts-' + f), { force: true });
}

// ── 不是 MP4 的、没有 moov 的 ────────────────────────────────────
if (part('rest')) {
  const whole = fs.readFileSync(at('avc-end.mp4')), bad = {
    'empty.mp4': Buffer.alloc(0), 'tiny.mp4': whole.subarray(0, 40), 'text.mp4': Buffer.from('<html>404 Not Found</html>'.repeat(20)),
    'mkv.mp4': Buffer.concat([Buffer.from('1a45dfa3a342868101', 'hex'), Buffer.alloc(4000, 0x42)]),
    'cut.mp4': whole.subarray(0, whole.length >> 1), 'no-moov.mp4': whole.subarray(0, whole.lastIndexOf('moov') - 4),
  };
  for (const [n, b] of Object.entries(bad)) fs.writeFileSync(at(n), b);
  const r = spawnSync(bin, ['run'], { input: Object.keys(bad).map(n => at(n) + '\t\n').join(''), encoding: 'utf8' });
  const out = r.stdout.split('\n').filter(Boolean).map(l => JSON.parse(l));
  Object.keys(bad).forEach((n, i) => ok(/^damaged/.test(out[i]?.error || ''), `${n}：说是坏的`, out[i]));
}

// ── 读到一半出错、取消、大小报得离谱 ─────────────────────────────
if (part('rest')) {
  const r = spawnSync(bin, ['edges', ...['ps-fast.mp4', 'ps-end.mp4', 'long-fast.mp4', 'long-end.mp4', 'avc-fast.mp4', 'hev1-end.mp4', 'frag.mp4', 'tc.mov', 'dv7-dual.mp4'].map(at)], { encoding: 'utf8', timeout: 60_000 });
  ok(r.status === 0 && /^edges \d+/m.test(r.stdout), '读到一半出错、取消、大小报得离谱', [r.status, r.signal, r.stdout, r.stderr.slice(-600)]);
}

// ── 随机改坏 ─────────────────────────────────────────────────────
if (part('rest')) {
  const count = +(process.env.FUZZ || 6000), jobs = Math.max(1, Math.min(4, os.cpus().length));
  const seeds = ['ps-fast.mp4', 'ps-end.mp4', 'ps-co64.mp4', 'ps-wide.mp4', 'audio.mp4', 'tc.mov', 'aac.mov', 'frag.mp4', 'dv5-ps.mp4', 'dv7-dual.mp4', 'av1.mp4', 'avc-fast.mp4', 'mpeg4.mp4', 'pq-nocolr.mp4'].map(at);
  const { spawn } = await import('node:child_process');
  const t = Date.now();
  const all = await Promise.all(Array.from({ length: jobs }, (_, j) => new Promise(done => {
    const p = spawn(bin, ['fuzz', String(1 + j * 10_000_000), String(Math.ceil(count / jobs)), ...seeds]);
    let out = '', err = '';
    p.stdout.on('data', d => { out += d; });
    p.stderr.on('data', d => { err += d; });
    const kill = setTimeout(() => p.kill('SIGKILL'), 600_000);
    p.on('close', code => { clearTimeout(kill); done({ code, out, err }); });
  })));
  const sum = [0, 0, 0];
  let slow = 0;
  for (const r of all) {
    const m = /^fuzz (\d+) (\d+) (\d+) (\d+)/m.exec(r.out);
    ok(r.code === 0 && m, '改坏的文件：不崩、不卡、字节对得上', [r.code, r.out.slice(-400), r.err.slice(-600)]);
    if (m) { [1, 2, 3].forEach(k => { sum[k - 1] += +m[k]; }); slow = Math.max(slow, +m[4]); }
  }
  ok(slow < 2000, '改坏的文件：最慢的一份也很快', slow);
  console.log(`· 改坏 ${sum[0] + sum[2]} 份：读得出 ${sum[0]}（修了 ${sum[1]}），说是坏的 ${sum[2]}，最慢 ${slow} ms，共 ${((Date.now() - t) / 1000).toFixed(1)} 秒`);
}

console.log(`· ${cases.length} 份样片：${compared} 份和 Worker 逐字节一样，解了 ${decoded} 帧`);
fs.rmSync(path.dirname(bin), { recursive: true, force: true });
if (!keep) fs.rmSync(DIR, { recursive: true, force: true });
console.log(`remux-mp4: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
