#!/usr/bin/env node
// 外接影片库的本机换封装（ios/Cuven/External/Remux，MKV → fMP4 HLS）和 Worker 原来的 JS（Stream_v25.js）逐字节对照。
//   SWIFTC=/路径/swiftc node tests/remux.mjs [放样片的目录]
// 要 swiftc、ffmpeg（libx264 / libx265 / libsvtav1）、ffprobe、mkvmerge；缺了就说一声、不算失败。
// 不给目录就用临时目录，跑完删掉；给了目录，样片和编好的程序下次接着用。
// 环境变量：SEEDS 随机封装几份（默认 21）、MIX 随机拼的音轨字幕轨几份（250）、CALLS 小函数每种几次（800）、FUZZ 每个文件改坏几份（300）、SEED 起始种子（1）
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { internals } from './harness.mjs';
import { read, write } from './remux/mkv.mjs';
import { make, pool, rpu, run } from './remux/samples.mjs';
import * as texts from './remux/texts.mjs';
import * as tracks from './remux/tracks.mjs';
import * as W from './remux/worker.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url)), REMUX = path.join(HERE, '..', 'ios/Cuven/External/Remux');
const { SWIFTC = 'swiftc' } = process.env, env = (k, d) => (process.env[k] ? +process.env[k] : d);
const SEEDS = env('SEEDS', 21), MIX = env('MIX', 250), CALLS = env('CALLS', 800), FUZZ = env('FUZZ', 300), SEED = env('SEED', 1);

const DIR = process.argv[2] ? path.resolve(process.argv[2]) : fs.mkdtempSync(path.join(os.tmpdir(), 'remux-'));
fs.mkdirSync(DIR, { recursive: true });
if (!process.argv[2]) process.on('exit', () => fs.rmSync(DIR, { recursive: true, force: true }));
// 编译器每跑一次都在 TMPDIR 里留个空目录：让它留在这边，跟着一起删
const TEMP = { TMPDIR: DIR };

for (const [cmd, flag] of [[SWIFTC, '--version'], ['ffmpeg', '-version'], ['ffprobe', '-version'], ['mkvmerge', '--version']]) {
  const r = spawnSync(cmd, [flag], { env: { ...process.env, ...TEMP } });
  if (r.error || r.status) { console.log(`跳过：没有 ${cmd}`); process.exit(0); }
}

let fail = 0;
const born = Date.now(), at = f => path.join(DIR, f);
const ok = (good, name, note = '') => { if (!good) fail++; console.log(`${good ? '  ✓' : '  ✗'} ${name}${note !== '' ? '  ' + note : ''}`); };
const since = () => `${((Date.now() - born) / 1000).toFixed(1)}s`;

// ── 编译、做样片（一起进行）──

/** 源文件没变就用上次编好的 */
async function build() {
  // 同一个目录里别的几份（MP4 改写、音频转码）各有各的测试
  const files = [...['RemuxTypes', 'RemuxBits', 'Matroska', 'DolbyVision', 'RemuxVideo', 'RemuxAudioTracks', 'FMP4', 'RemuxIndex', 'RemuxMux', 'RemuxSegment', 'RemuxTranscode', 'RemuxPlaylist',
    'RemuxSubtitles', 'SubtitleText', 'SubtitleClean', 'Inflate'].map(f => path.join(REMUX, `${f}.swift`)), path.join(REMUX, '../Engine/EngineCaptions.swift'), ...['main.swift', 'stress.swift'].map(f => path.join(HERE, 'remux', f))];
  const hash = crypto.createHash('sha256');
  for (const f of files) hash.update(fs.readFileSync(f));
  const out = at(`remux-${hash.digest('hex').slice(0, 12)}`);
  if (!fs.existsSync(out)) {
    await run(SWIFTC, ['-swift-version', '5', '-O', '-j4', '-module-name', 'remuxtest', '-o', out + '.new', ...files], [0], TEMP);
    fs.renameSync(out + '.new', out);
  }
  return out;
}

const X = W.stub(await internals());
const [bin, all] = await Promise.all([build(), make(DIR, X, SEEDS)]);
console.log(`编译 + ${all.length} 份样片  ${since()}`);

// ── 每个样片的每一段，逐字节 ──

const total = { files: 0, segments: 0, records: 0, bytes: 0, ties: 0 }, indexes = new Map();
const count = r => { total.files++; total.segments += r.idx.segs.length; for (const k of ['records', 'bytes', 'ties']) total[k] += r[k]; };
const dumped = async (name, seed = SEED) => { const rec = at(`${name}.rec`); await run(bin, ['dump', at(name), rec, String(seed)]); const b = fs.readFileSync(rec); fs.rmSync(rec); return b; };

/** 一批小函数一次跑完，回名字 → 结果 */
async function call(list) {
  fs.writeFileSync(at('calls.in'), W.records.write(list));
  await run(bin, ['calls', at('calls.in'), at('calls.out')]);
  const got = new Map(W.records.read(fs.readFileSync(at('calls.out'))));
  for (const f of ['calls.in', 'calls.out']) fs.rmSync(at(f));
  return got;
}

async function compare(name) {
  const data = fs.readFileSync(at(name)), r = await W.differ(X, data, await dumped(name));
  if (name.includes('!')) return r.refused && !r.bad.length ? '' : `该报错的没报：${r.bad.join(' ') || 'JS 和 Swift 都打得开'}`;
  if (r.refused) return `打不开：${r.refused}`;
  count(r);
  indexes.set(name, { idx: r.idx, data, got: /^(fel|bl|second|two_|w_holes|w_angle|w_second)/.test(name) && r.got });
  return r.bad.slice(0, 4).join('\n    ');
}

console.log('── 和 Worker 对照 ──');
await pool(4, all.map(name => async () => { let bad; try { bad = await compare(name); } catch (e) { bad = e.message; } if (bad) ok(false, name, bad); }));
ok(total.files === all.filter(n => !n.includes('!')).length && total.records > 1000 && total.ties < 5, '样片的每一段都一样', `${total.files} 个文件、${total.segments} 段、${total.records} 份输出、${(total.bytes / 1e6).toFixed(0)} MB（差在浮点毛刺上的 ${total.ties} 处）  ${since()}`);

// ── 双轨式杜比、第二代 ──

{
  const film = n => { const { idx, got } = indexes.get(n); return { v: JSON.parse(got.get('index')).video, init: got.get('init.v'), frames: idx.segs.flatMap((_, k) => W.frames(got.get(`v.${k}.m4s`))) }; };
  // 一帧的 NAL：种类、内容
  const nals = f => { const l = []; for (let p = 0; p < f.length; p += 4 + f.readUInt32BE(p)) l.push({ type: (f[p + 4] >> 1) & 63, data: f.subarray(p + 4, p + 4 + f.readUInt32BE(p)) }); return l; };
  const same = (a, b) => a.time === b.time && a.offset === b.offset && a.flags === b.flags && a.data.equals(b.data), one = film('fel.mkv'), plain = film('bl.mkv');
  for (const n of [...indexes.keys()].filter(n => n.startsWith('two_'))) {
    const two = film(n), off = one.frames.filter((f, i) => !two.frames[i] || !same(f, two.frames[i])).length;
    ok(two.v.layer?.number === 7 && two.v.supplemental && two.frames.length === one.frames.length && !off, `${n}：和单轨的 7 档出来的一样`, off ? `${off} 帧不一样` : `${two.frames.length} 帧`);
  }
  const holes = film('w_holes.mkv').frames, bare = holes.filter(f => nals(f.data).at(-1).type !== 62).length, kept = holes.filter((f, i) => same(f, one.frames[i])).length;
  ok(holes.length === one.frames.length && !bare && kept > holes.length * 0.5, '增强层断了的，每一帧还是都有 RPU', `${kept} 帧是自己的，${holes.length - kept} 帧借旁边的`);
  const angle = film('w_angle.mkv');
  ok(!angle.v.layer && !angle.v.supplemental && angle.frames.length === plain.frames.length && angle.frames.every((f, i) => same(f, plain.frames[i])), '第二条视频轨不是增强层的，不碰');
  // 配置盒里兼容编号后面那 12 位原样带着；没写、但 RPU 里有 L15 的只认出来，不替它写上
  const box = b => b.subarray(b.indexOf('dvvC') + 4).subarray(0, 6).toString('hex'), flagged = film('w_second.mkv'), quiet = film('second.mkv');
  ok(flagged.v.dvVersion === 2 && /1601$/.test(box(flagged.init)), '配置盒里写着第二代的', box(flagged.init));
  ok(quiet.v.dvVersion === 2 && /1000$/.test(box(quiet.init)) && !one.v.dvVersion, '只在 RPU 里看得出来的第二代', box(quiet.init));
}

// ── 随手拼的小文件：各种编码、参数、语言的音轨和字幕轨 ──

{
  const films = tracks.SOURCES.map(n => read(fs.readFileSync(at(n)))), list = Array.from({ length: MIX }, (_, i) => [`${i} film ${SEED * 10000 + i}`, tracks.make(films, SEED * 10000 + i)]);
  const got = await call(list), sum = { opened: 0, refused: 0, wild: 0, records: 0, ties: 0 }, kinds = new Set();
  let bad = '';
  for (const [name, file] of list) {
    const r = await W.differ(X, file, got.get(name));
    if (r.idx && tracks.wild(r.idx)) { sum.wild++; continue; }
    if (r.bad.length) bad ||= `${name}（比如）\n    ${r.bad.slice(0, 3).join('\n    ')}`;
    sum[r.refused ? 'refused' : 'opened']++;
    sum.records += r.records;
    sum.ties += r.ties;
    for (const a of r.idx?.audio || []) kinds.add(`${a.codecId} ${a.mode}`);
  }
  ok(!bad && sum.wild + sum.ties < 5 + MIX * 0.1, '随机拼的轨道也都一样', bad || `${sum.opened} 个文件、${kinds.size} 种音轨、${sum.records} 份输出（差在浮点毛刺上的 ${sum.ties} 处），两边都打不开的 ${sum.refused} 个，参数离谱不比的 ${sum.wild} 个  ${since()}`);
}

// ── ffmpeg 拼起来解一遍：没有报错，帧数、时间和源文件一致 ──

console.log('── 解码 ──');
async function decode(name) {
  const got = new Map(W.records.read(await dumped(name, SEED + 1))), idx = JSON.parse(got.get('index')), film = read(indexes.get(name).data), bad = [];
  const sides = [['v', 'init.v', idx.video.number], ...idx.audio.flatMap((a, i) => (a.mode === 'copy' ? [[`a${i}`, `init.${i}`, a.number]] : []))];
  for (const [side, init, number] of sides) {
    const out = at(`${name}.${side}.mp4`);
    fs.writeFileSync(out, Buffer.concat([got.get(init), ...idx.durations.map((_, k) => got.get(`${side}.${k}.m4s`))]));
    const played = await run('ffmpeg', ['-v', 'warning', '-xerror', '-i', out, '-map', '0', '-enc_time_base:v', '1:90000', '-f', 'null', '-']).catch(e => ({ err: e.message }));
    if (played.err.trim()) bad.push(`${side} 解码：${played.err.trim().slice(0, 300)}`);
    const seen = JSON.parse((await run('ffprobe', ['-v', 'error', '-select_streams', side === 'v' ? 'v' : 'a', '-show_entries', 'packet=pts_time', '-of', 'json', out])).out).packets.map(p => +p.pts_time - 10).sort((a, b) => a - b);
    const frames = film.blocks.filter(b => b.track === number), count = frames.reduce((n, b) => n + b.frames.length, 0), times = frames.map(b => b.time * film.scale / 1e9).sort((a, b) => a - b);
    if (seen.length !== count) bad.push(`${side} 有 ${seen.length} 帧，源文件 ${count} 帧`);
    // 视频逐帧比时间（时间戳本来是毫秒的，吸到帧网格上最多挪一点）；音频只看头尾
    const off = side === 'v' ? Math.max(...times.map((t, i) => Math.abs(t - seen[i]))) : Math.abs(times[0] - seen[0]);
    if (!(off < 0.012)) bad.push(`${side} 时间差了 ${(off * 1000).toFixed(1)} 毫秒`);
    fs.rmSync(out);
    decoded.sides++;
    decoded.frames += seen.length;
  }
  return bad.join('\n    ');
}
const decoded = { sides: 0, frames: 0 }, named = [...indexes.keys()].filter(n => !/^(r\d|w_vfr|w_cut|two_|w_holes|w_angle)/.test(n));
await pool(4, named.map(n => async () => { let bad; try { bad = await decode(n); } catch (e) { bad = e.message; } if (bad) ok(false, n, bad); }));
ok(decoded.sides > 50, 'ffmpeg 解得开，帧数和时间对得上', `${named.length} 个文件、${decoded.sides} 条、${decoded.frames} 帧  ${since()}`);

// ── 组里「块」不排第一：Worker 会漏掉这样的块，Swift 不该漏 ──

{
  const film = read(fs.readFileSync(at('fel.mkv'))), out = [];
  for (const additions of ['last', 'first']) {
    fs.writeFileSync(at('order.mkv'), write(film, { groups: 1, additions }));
    out.push(new Map(W.records.read(await dumped('order.mkv'))));
  }
  fs.rmSync(at('order.mkv'));
  const same = [...out[0]].filter(([k, d]) => /\.m4s$/.test(k) && out[1].get(k)?.equals(d) && d.length > 1000).length;
  ok(same >= 6, '附加数据排在块前面，出来的一样', `${same} 份`);
}

// ── 字幕散在很多簇里：一段要去好多处读，同时最多四个请求 ──

{
  const film = read(fs.readFileSync(at('avc.mkv'))), sub = film.tracks.find(t => t.type === 17).number, blocks = [];
  let next = 100;
  for (const b of film.blocks) {
    if (b.track === sub) continue;
    for (; next <= b.time; next += 300) blocks.push({ track: sub, time: next, key: true, duration: 250, frames: [Buffer.from(`第 ${next} 句`)] });
    blocks.push(b);
  }
  film.blocks = blocks;
  const data = write(film, { blocks: 8, pad: 90000 });
  fs.writeFileSync(at('spread.mkv'), data);
  const most = +(await run(bin, ['dump', at('spread.mkv'), at('spread.rec'), String(SEED)])).out, r = await W.differ(X, data, fs.readFileSync(at('spread.rec')));
  for (const f of ['spread.mkv', 'spread.rec']) fs.rmSync(at(f));
  ok(!r.refused && !r.bad.length && most === 4, '字幕散在很多簇里', r.refused || r.bad[0] || `同时 ${most} 个请求`);
}

// ── 小函数 ──

console.log('── 字幕清洗、解析、RPU、解压 ──');
{
  const list = texts.make(X, CALLS, SEED), times = {}, bad = {}, got = await call(list);
  for (const [name, input, want] of list) {
    const op = name.split(' ')[1], a = got.get(name), why = typeof want === 'function' ? want(a.toString()) : a?.equals(Buffer.from(want)) ? '' : 'js    ' + JSON.stringify(want.toString().slice(0, 400));
    times[op] = (times[op] || 0) + 1;
    if (why) (bad[op] ||= []).push(`${name}\n    输入  ${JSON.stringify(input.toString().slice(0, 400))}\n    ${why}\n    swift ${JSON.stringify(a?.toString().slice(0, 400))}`);
  }
  for (const [op, n] of Object.entries(times)) ok(!bad[op], op, bad[op] ? `${bad[op].length} / ${n} 不一样，比如\n    ${bad[op][0]}` : `${n} 次`);
}

// ── 改坏的文件：不崩、不卡 ──

console.log(`── 坏文件  ${since()} ──`);
{
  const files = ['multi.mkv', 'fel.mkv', 'lace_e.mkv', 'w_unknown.mkv', 'av1_m.mkv', 'a_annexb.mkv', 'w_strip.mkv', 'web.webm', 'two_time.mkv'], sum = { opened: 0, refused: 0, stopped: 0, clean: 0, slowest: 0 };
  let crashed = '';
  await pool(4, files.map((f, i) => async () => {
    try {
      const r = JSON.parse((await run(bin, ['fuzz', at(f), String(FUZZ), String(SEED * 1000 + i)])).out);
      for (const k of Object.keys(sum)) sum[k] = k === 'slowest' ? Math.max(sum[k], r[k]) : sum[k] + r[k];
    } catch (e) { crashed += `\n    ${f}：${e.message}`; }
  }));
  ok(!crashed && sum.slowest < 5000, `${files.length * FUZZ} 份坏文件`, crashed || `打不开 ${sum.refused}，半路停下 ${sum.stopped} 段，拆完 ${sum.clean} 段，最慢 ${sum.slowest} 毫秒`);
}

// ── 一段 100 Mbit/s 的 4K：75 MB ──

console.log(`── 性能  ${since()} ──`);
{
  // 七档杜比那份接两遍，第二遍开头那一段的每帧塞大：增强层占一成多，都是随机字节
  const film = read(fs.readFileSync(at('fel.mkv'))), again = film.blocks.map(b => ({ ...b, time: b.time + 11011 }));
  const nal = (type, n) => { const b = crypto.randomBytes(n + 4); b.writeUInt32BE(n); b[4] = type << 1; b[5] = 1; return b; };
  film.blocks.push(...again);
  film.duration = 22022;
  for (const b of film.blocks) if (b.track === 1 && b.time >= 11000 && b.time < 17010) b.frames = [Buffer.concat([b.frames[0], nal(1, 450000), nal(63, 72000)])];
  fs.writeFileSync(at('fat.mkv'), write(film));
  // 让 glibc 用完就把内存还回去：不然量到的是分配器留着备用的，不是真在用的
  const p = JSON.parse((await run(bin, ['perf', at('fat.mkv')], [0], { MALLOC_ARENA_MAX: '1', MALLOC_MMAP_THRESHOLD_: '131072', MALLOC_TRIM_THRESHOLD_: '131072' })).out), mb = n => (n / 1e6).toFixed(1);
  ok(p.segment > 70e6 && p.cpu < 1, `${mb(p.segment)} MB 的一段`, `CPU ${(p.cpu * 1000).toFixed(0)} 毫秒，出 ${mb(p.out)} MB`);
  ok(p.memory < p.fragment * 1.35, '内存', `最多多占 ${mb(p.memory)} MB，最大一片 ${mb(p.fragment)} MB`);
  const bad = await compare('fat.mkv');
  ok(!bad, '和 Worker 一样', bad);
  fs.rmSync(at('fat.mkv'));
}

console.log(fail ? `\n${fail} 项不对  ${since()}` : `\n全部通过  ${since()}`);
process.exit(fail ? 1 : 0);
