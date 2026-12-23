// 本机音频转码（ios/Cuven/External/Remux/RemuxAudio.swift + ios/Vendor/CuvenTx/）和云端那份（audio-tx/worker.js + tx.wasm）比对：
//   SWIFTC=/路径/swiftc node tests/remux-audio.mjs [别的.mkv …]
// 要 Linux、ffmpeg（带 libx264 / libopus / libvorbis / libmp3lame）、mkvmerge、gcc、nasm、swiftc。跑一遍五到八分钟（头一次还要编库、做样片）。
// 样片、单子、编出来的东西放 REMUX_AUDIO_DIR（默认 tests/out/remux-audio，不进仓库）；FFMPEG_TARBALL 指一份现成的源码包就不下载。
// 单子不是自己拼的：拿主 Worker（Stream_v25.js）里真的 hlsBuildIndex / hlsTxSegmentParts 切，回包也走真的转码 Worker
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url)), ROOT = path.join(HERE, '..');
const DIR = path.resolve(process.env.REMUX_AUDIO_DIR || path.join(HERE, 'out/remux-audio'));
const SWIFTC = process.env.SWIFTC || 'swiftc';
const read = f => fs.readFileSync(path.join(ROOT, f));
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) { pass++; console.log('  ✓', n); } else { fail++; console.log('  ✗', n, x !== undefined ? JSON.stringify(x).slice(0, 600) : ''); } };
const run = (cmd, args, opt = {}) => execFileSync(cmd, args, { maxBuffer: 1 << 30, stdio: ['ignore', 'pipe', 'inherit'], ...opt });
const ff = (...a) => run('ffmpeg', ['-hide_banner', '-v', 'error', '-y', ...a]);
fs.mkdirSync(DIR, { recursive: true });

// ── 两边的名单 ──
console.log('■ 名单');
{
  const names = f => (/--enable-decoder=(\S+)/.exec(read(f)) || [])[1]?.split(',').sort().join();
  ok(names('audio-tx/build.sh') && names('audio-tx/build.sh') === names('ios/Vendor/CuvenTx/build.sh'), '解码器：云端和本机编的是同一份名单', [names('audio-tx/build.sh'), names('ios/Vendor/CuvenTx/build.sh')]);
  const inC = [...read('audio-tx/tx.c').toString().matchAll(/^EXPORT [^\n(]*?\b(tx_\w+)\(/gm)].map(m => m[1]).sort();
  const inH = [...read('ios/Vendor/CuvenTx/include/CuvenTx/CuvenTx.h').toString().matchAll(/\b(tx_\w+)\(/g)].map(m => m[1]).sort();
  ok(inC.length === 18 && inC.join() === inH.join(), 'tx.c 露出来的函数，头文件里一个不差', [inC, inH]);
}

// ── 编 ──
console.log('■ 编');
/** 编一份库和测试壳。asm = false：不用汇编，和 WASM 走的是同一份 C，拿来逐字节比 */
function build(name, flags) {
  const lib = path.join(DIR, 'lib-' + name), exe = path.join(DIR, 'run-' + name);
  run('bash', [path.join(ROOT, 'ios/Vendor/CuvenTx/build.sh')], { env: { ...process.env, CUVENTX_OUT: lib, CUVENTX_FLAGS: flags }, stdio: 'inherit' });
  run(SWIFTC, ['-swift-version', '5', '-O', '-warnings-as-errors', '-I', path.join(ROOT, 'ios/Vendor/CuvenTx/include'), '-L', path.join(lib, 'linux'), '-lCuvenTx', '-lm',
    path.join(ROOT, 'ios/Cuven/External/Remux/RemuxTypes.swift'), path.join(ROOT, 'ios/Cuven/External/Remux/RemuxAudio.swift'), path.join(HERE, 'remux-audio/main.swift'), '-o', exe]);
  return exe;
}
const EXE = build('asm', ''), PLAIN = build('c', '--disable-asm');
{
  const none = path.join(DIR, 'run-none'), main = path.join(DIR, 'none');
  fs.mkdirSync(main, { recursive: true });
  fs.writeFileSync(path.join(main, 'main.swift'), `let job = RemuxAudioJob(kind: 6, rate: 48000, channels: 2, bits: 16, extra: nil, outChannels: 2, bitrate: 256000, start: 0, frames: 1, units: [], payload: .init())
do { _ = try RemuxAudio.encode(job) } catch { print(RemuxAudio.isAvailable, error) }\n`);
  run(SWIFTC, ['-swift-version', '5', '-warnings-as-errors', path.join(ROOT, 'ios/Cuven/External/Remux/RemuxTypes.swift'), path.join(ROOT, 'ios/Cuven/External/Remux/RemuxAudio.swift'), path.join(main, 'main.swift'), '-o', none]);
  ok(run(none, []).toString().trim() === 'false unavailable', '没有那个库：照样编得过，isAvailable 是 false，encode 抛 unavailable');
}
for (const l of run(EXE, ['rules']).toString().trim().split('\n')) ok(l.startsWith('true '), l.replace(/^\w+ /, ''));

// ── 主 Worker、转码 Worker ──
globalThis.__TX_WASM = new WebAssembly.Module(read('audio-tx/tx.wasm'));
const load = async (name, src) => { const f = path.join(DIR, name); fs.writeFileSync(f, src); return import(f); };
const { default: tx } = await load('tx-worker.mjs', read('audio-tx/worker.js').toString().replace("import wasm from './tx.wasm';", 'const wasm = globalThis.__TX_WASM;'));
globalThis.caches = { default: { match: async () => undefined, put: async () => {} } };
const cut = /function hlsByteSource\(cx, start, end, onBytes = null\) \{/;
const lib = read('Stream_v25.js').toString();
if (!cut.test(lib)) throw new Error('hlsByteSource 换了写法：这里要跟着改');
const W = await load('stream.mjs', lib.replace(cut, m => m + ' if (cx.bytes) return cx.bytes(start, end);') + '\nexport { hlsBuildIndex, hlsTxSegmentParts, hlsTxBounds };\n');

/** 一个文件里每条要转码的音轨、每一段：单子存成 x.job，转码 Worker 的回包存成 x.wasm；whole = 整条轨当一段切 */
async function jobs(file, dir, name) {
  const buf = fs.readFileSync(file), u8 = new Uint8Array(buf.buffer, buf.byteOffset, buf.length);
  const idx = await W.hlsBuildIndex({ size: u8.length, read: async (a, b) => u8.slice(a, b + 1) }, { segSec: 6, dv: 'auto' });
  const bytes = (a, b) => { let at = a; return { async next() { if (at > b) return { done: true }; const v = u8.subarray(at, Math.min(at + 65536, b + 1)); at += v.length; return { done: false, value: v }; }, close() {} }; };
  const tracks = [];
  for (let i = 0; i < idx.audio.length; i++) {
    const a = idx.audio[i];
    if (a.mode !== 'tx') continue;
    const T = { id: `${name}-${String(i).padStart(2, '0')}`, stream: i, name: a.name || a.tx.srcCodec, ch: a.ch, rate: a.ts, anchor: a.anchor, segs: [] };
    for (const [ix, whole] of [[idx, false], [{ ...idx, segs: [idx.segs[0]] }, true]]) {
      for (let k = 0; k < ix.segs.length; k++) {
        const f = path.join(whole ? dir + '-whole' : dir, `${T.id}-${String(k).padStart(3, '0')}`);
        const env = { AUDIO_TX: { async fetch(url, init) {
          fs.writeFileSync(f + '.job', init.body);
          const r = await tx.fetch(new Request(url, init), {}), body = Buffer.from(await r.arrayBuffer());
          if (r.ok) { fs.writeFileSync(f + '.wasm', body); T.errors = (T.errors || 0) + +r.headers.get('X-TX-Errors'); }
          else console.log('  转码 Worker 不做：', f, r.status, body.toString());
          return new Response(body, r);
        } } };
        for await (const _ of W.hlsTxSegmentParts({ env, bytes }, ix, k, i)) { /* 只要单子 */ }
        if (whole) T.whole = f; else T.segs.push(f);
      }
    }
    tracks.push(T);
  }
  return tracks;
}

// ── 样片：每个声道一个频率的正弦，加一点噪声 ──
console.log('■ 样片、切单子');
const SEC = 25, S = f => path.join(DIR, f);
const tone = (ch, rate, sec = SEC) => {
  const hz = [440, 660, 880, 60, 550, 1100, 1430, 1870].slice(0, ch);
  return ['-f', 'lavfi', '-i', `aevalsrc=${hz.map((f, i) => `0.22*sin(2*PI*${f}*t)+0.03*sin(2*PI*${f * 7.3}*t)*sin(2*PI*0.7*t)+0.002*(random(${i})-0.5)`).join('|')}:c=${{ 1: 'mono', 2: 'stereo', 6: '5.1', 8: '7.1' }[ch]}:s=${rate}:d=${sec}`];
};
/** [名字, 声道, 采样率, 编码参数, 输入参数] */
const TRACKS = [
  ['DTS 5.1', 6, 48000, ['dca', '-strict', '-2', '-b:a', '1509k', '-channel_layout', '5.1(side)']],
  ['DTS 2.0', 2, 48000, ['dca', '-strict', '-2', '-b:a', '768k']],
  ['TrueHD 5.1', 6, 48000, ['truehd', '-strict', '-2', '-channel_layout', '5.1(side)']],
  ['TrueHD 2.0', 2, 48000, ['truehd', '-strict', '-2']],
  ['TrueHD 5.1 96k', 6, 96000, ['truehd', '-strict', '-2', '-channel_layout', '5.1(side)']],
  ['MLP 5.1', 6, 48000, ['mlp', '-strict', '-2']],
  ['Opus 2.0', 2, 48000, ['libopus', '-b:a', '160k']],
  ['Opus 5.1', 6, 48000, ['libopus', '-b:a', '384k', '-mapping_family', '1']],
  ['Vorbis 2.0', 2, 48000, ['libvorbis', '-q:a', '6']],
  ['Vorbis 5.1', 6, 44100, ['libvorbis', '-q:a', '6']],
  ['PCM s16 2.0', 2, 44100, ['pcm_s16le']],
  ['PCM s24 5.1', 6, 48000, ['pcm_s24le']],
  ['PCM s24be 7.1', 8, 48000, ['pcm_s24be']],
  ['PCM f32 1.0', 1, 32000, ['pcm_f32le']],
  ['PCM u8 2.0', 2, 48000, ['pcm_u8']],
  ['MP2 2.0', 2, 48000, ['mp2', '-b:a', '256k']],
  ['MP3 2.0', 2, 44100, ['libmp3lame', '-b:a', '256k']],
  ['晚 1.3 秒才有 DTS', 6, 48000, ['dca', '-strict', '-2', '-b:a', '1509k', '-channel_layout', '5.1(side)'], ['-itsoffset', '1.3']],
  ['晚 3.7 秒才有 TrueHD', 2, 48000, ['truehd', '-strict', '-2'], ['-itsoffset', '3.7']],
  ['只有前 9 秒 PCM', 2, 48000, ['pcm_s16le'], [], 9],
];
if (!fs.existsSync(S('a.mkv'))) {
  const inputs = [], maps = [], codecs = [];
  TRACKS.forEach(([name, ch, rate, c, pre = [], sec], i) => {
    inputs.push(...pre, ...tone(ch, rate, sec));
    maps.push('-map', `${i + 1}:a`);
    codecs.push(`-c:a:${i}`, c[0], ...c.slice(1).map(x => (/^-(b:a|q:a|channel_layout|mapping_family)$/.test(x) ? `${x.replace(':a', '')}:a:${i}` : x)), `-metadata:s:a:${i}`, `title=${name}`);
  });
  ff('-f', 'lavfi', '-i', `testsrc2=size=320x180:rate=24:duration=${SEC}`, ...inputs, '-map', '0:v', ...maps,
    '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '48', '-keyint_min', '48', '-sc_threshold', '0', ...codecs, S('a.mkv'));
  run('mkvmerge', ['-q', '-o', S('b.mkv'), S('a.mkv')]);
}
const J = S('jobs');
for (const d of [J, J + '-whole']) { fs.rmSync(d, { recursive: true, force: true }); fs.mkdirSync(d); }
const FILES = [['a', S('a.mkv')], ['b', S('b.mkv')], ...process.argv.slice(2).map((f, i) => [`x${i}`, f])];
const all = [];
for (const [n, f] of FILES) for (const t of await jobs(f, J, n)) all.push({ ...t, file: f });
const count = d => fs.readdirSync(d).filter(f => f.endsWith('.job')).length;
ok(all.length >= TRACKS.length * 2 && all.every(t => t.segs.every(f => fs.existsSync(f + '.wasm'))), `${all.length} 条音轨、${count(J)} 段（ffmpeg 和 mkvmerge 各封一份）`, all.map(t => [t.id, t.name, t.segs.length]));

// ── 逐段比 ──
const parse = b => { const n = b.readUInt32BE(0), sizes = [], frames = []; let p = 4 + n * 4; for (let i = 0; i < n; i++) { const s = b.readUInt32BE(4 + i * 4); sizes.push(s); frames.push(b.subarray(p, p + s)); p += s; } return { sizes, frames, whole: p === b.length }; };
const f32 = b => new Float32Array(b.buffer.slice(b.byteOffset, b.byteOffset + (b.length & ~3)));
/** 几段的帧接起来解成 PCM（交错的） */
const decode = (files, ext, ch) => { const f = S('tmp.ac3'); fs.writeFileSync(f, Buffer.concat(files.flatMap(x => parse(fs.readFileSync(`${x}.${ext}`)).frames))); return f32(ff('-f', 'ac3', '-i', f, '-ac', String(ch), '-f', 'f32le', '-')); };
/** 信噪比（dB），一模一样是 Infinity。from / to 是采样序号；b 比 a 晚 shift 个采样 */
const snr = (a, b, ch, from = 0, to = Math.min(a.length, b.length) / ch, shift = 0) => { let s = 0, e = 0; for (let i = from * ch; i < to * ch; i++) { s += a[i] * a[i]; e += (a[i] - b[i + shift * ch]) ** 2; } return e === 0 ? Infinity : 10 * Math.log10(Math.max(s, 1e-12) / e); };
const show = v => (v === Infinity ? '一样' : `${v.toFixed(1)} dB`);

for (const [exe, title] of [[PLAIN, '不用汇编（和 WASM 同一份 C）'], [EXE, '用汇编（手机上那样）']]) {
  console.log(`■ 逐段和云端比：${title}`);
  for (const d of [J, J + '-whole']) run(exe, ['all', d]);
  let same = 0, frames = 0, bad = [];
  for (const t of all) for (const f of [...t.segs, t.whole]) {
    const a = parse(fs.readFileSync(f + '.wasm')), b = parse(fs.readFileSync(f + '.swift'));
    if (!b.whole || a.sizes.join() !== b.sizes.join()) bad.push(f);
    a.frames.forEach((x, i) => { frames++; if (b.frames[i] && x.equals(b.frames[i])) same++; });
  }
  const say = `${frames} 帧里 ${same} 帧逐字节相同（${(same / frames * 100).toFixed(1)}%）`;
  ok(!bad.length && (exe === EXE || same === frames), `帧数、每帧的字节数全都一样；${say}`, bad);
  if (exe === PLAIN) continue;
  // 汇编和 C 的浮点舍入差一点点，编码器偶尔就挑了另一种比特分配：那一帧换了一份量化噪声，差别和 AC-3 自己的噪声一般大。
  // 所以不要求逐字节一样，下面再拿原声比：两边离原声一样远
  const near = all.map(t => [t.id, t.name, snr(decode(t.segs, 'wasm', t.ch), decode(t.segs, 'swift', t.ch), t.ch)]).sort((x, y) => x[2] - y[2]);
  ok(near[0][2] > 50, `解出来的 PCM：${near.length} 条轨里 ${near.filter(x => x[2] > 60).length} 条在 60 dB 以上，最差 ${show(near[0][2])}（${near[0][1]}）`, near.map(x => [x[0], x[1], show(x[2])]));
}

// ── 接缝：一段一段转的，和整条一口气转的比；两边离原声多远 ──
console.log('■ 接缝、离原声多远');
/* 主 Worker 的时刻是照 MKV 里的毫秒数来的：没标帧长的音轨，每一段的起点会差零点几毫秒（云端也一样，不归转码管）。
   这里要看的是时刻准的时候接不接得上，所以按每一帧真正的长度重算一遍时刻，再切成同样的段 */
const E = S('exact');
for (const d of [E, E + '-whole']) { fs.rmSync(d, { recursive: true, force: true }); fs.mkdirSync(d); }
const open = f => { const b = fs.readFileSync(f), n = b.readUInt32BE(0); return { h: JSON.parse(b.subarray(4, 4 + n)), data: b.subarray(4 + n) }; };
async function put(f, h, data) {
  const j = Buffer.from(JSON.stringify(h)), n = Buffer.alloc(4);
  n.writeUInt32BE(j.length);
  const body = Buffer.concat([n, j, data]);
  fs.writeFileSync(f + '.job', body);
  const r = await tx.fetch(new Request('https://tx/encode', { method: 'POST', body }), {});
  if (!r.ok) throw new Error(`转码 Worker ${r.status}：${f}`);
  fs.writeFileSync(f + '.wasm', Buffer.from(await r.arrayBuffer()));
}
for (const t of all) {
  const { h, data } = open(t.whole + '.job'), up = t.rate / h.rate, bytes = { 6: 2, 7: 3, 8: 4, 9: 4, 10: 2, 11: 3, 14: 1 }[h.kind];
  // Vorbis 每个包长短不一，问 ffprobe（头一个包不出声音）；别的编码每帧一样长
  const vorbis = h.kind === 5 && [0, ...run('ffprobe', ['-v', 'error', '-select_streams', `a:${t.stream}`, '-show_entries', 'frame=nb_samples', '-of', 'csv=p=0', t.file]).toString().trim().split(/\s+/).map(x => parseInt(x, 10))];
  const len = (size, i) => (vorbis ? vorbis[i] ?? 0 : bytes ? size / bytes / h.ch * up : { 1: 512 * up, 2: t.rate / 1200, 3: t.rate / 1200, 4: 960, 12: 1152 * up, 13: 1152 * up }[h.kind]);
  const at = [], start = new Map();
  let clock = h.aus[0][0], byte = 0;
  h.aus.forEach((a, i) => { at.push(Math.round(clock)); start.set(byte, i); clock += len(a[2], i); byte += a[2]; });
  t.exact = [];
  for (const f of t.segs) {
    const s = open(f + '.job'), i0 = start.get(data.indexOf(s.data.subarray(0, 6000))), to = path.join(E, path.basename(f));
    if (i0 === undefined) throw new Error(`${f} 在整条里找不到`);
    await put(to, { ...s.h, aus: s.h.aus.map((a, i) => [at[i0 + i], a[1], a[2]]) }, s.data);
    t.exact.push(to);
  }
  t.exactWhole = path.join(E + '-whole', t.id);
  await put(t.exactWhole, { ...h, aus: h.aus.map((a, i) => [at[i], a[1], a[2]]) }, data);
}
for (const d of [E, E + '-whole']) run(EXE, ['all', d]);
for (const t of all) {
  const ch = t.ch, mine = decode(t.exact, 'swift', ch), whole = decode([t.exactWhole], 'swift', ch), cloud = decode(t.exact, 'wasm', ch);
  // 接缝左右各 256 个采样，和一口气转的差多少
  let c = 0, seam = Infinity;
  for (const f of t.exact.slice(0, -1)) { c += parse(fs.readFileSync(f + '.swift')).sizes.length * 1536; seam = Math.min(seam, snr(whole, mine, ch, c - 256, c + 256)); }
  // 原声的头一个采样该落在第 late 个（声音比画面晚开始的，前面是静音）
  const src = f32(ff('-i', t.file, '-map', `0:a:${t.stream}`, '-af', `aformat=channel_layouts=${{ 1: 'mono', 2: 'stereo', 6: '5.1(side)' }[ch]}`, '-ar', String(t.rate), '-f', 'f32le', '-'));
  const late = open(t.exactWhole + '.job').h.aus[0][0] - open(t.exact[0] + '.job').h.s0, from = late + 12288, end = Math.min(src.length / ch + late, mine.length / ch) - 12288;
  // 真落下来差了几个采样：在开头 2 秒以后找最像的
  const lag = x => { let best = [Infinity, 0]; for (let d = -1500; d <= 1500; d++) { let e = 0; for (let i = late + 96000; i < late + 98048; i++) e += (x[i * ch] - src[(i - late + d) * ch]) ** 2; if (e < best[0]) best = [e, d]; } return best[1]; };
  const d = lag(mine), far = [mine, cloud].map(x => snr(x, src, ch, from, end, d - late));
  ok(mine.length === whole.length && seam > 45 && snr(whole, mine, ch) > 45 && d === 0 && lag(cloud) === 0 && far[0] > 35 && Math.abs(far[0] - far[1]) < 0.3,
    `${t.id} ${t.name}：分段和整条 ${show(snr(whole, mine, ch))}，接缝处最差 ${show(seam)}；离原声 ${show(far[0])}（云端 ${show(far[1])}），和原声错开 ${d} 个采样`, [mine.length, whole.length, lag(cloud)]);
}

// ── 乱来、内存、并发 ──
console.log('■ 坏数据、内存、并发');
{
  const N = +(process.env.FUZZ || 600);
  const p = spawnSync(EXE, ['fuzz', J, String(N), '7'], { maxBuffer: 1 << 26 });
  const r = p.status === 0 ? JSON.parse(p.stdout) : { status: p.status, signal: p.signal, err: String(p.stderr).slice(-400) };
  ok(p.status === 0 && r.bad === 0 && r.ok > N / 2 && r.slowest < 3000 && r.most < 200,
    `${N} 份改坏的单子：没崩，${r.ok} 份照样出了正好的帧数，其余抛错 ${JSON.stringify(r.refused)}；最慢 ${r.slowest?.toFixed(0)} 毫秒，一份最多多占 ${r.most?.toFixed(0)} MB`, r);
  const mb = JSON.parse(run(EXE, ['soak', J, '400']));
  ok(mb.at(-1) - mb[mb.length >> 1] < 8, `连着转 400 段，内存不涨：${mb[0].toFixed(0)} → ${mb[mb.length >> 1].toFixed(0)} → ${mb.at(-1).toFixed(0)} MB`, mb);
  let wrong = 0, total = 0;
  for (let i = 0; i < 4; i++) { const x = JSON.parse(run(EXE, ['race', J, '4'])); wrong += x.wrong.length; total += x.jobs; }
  ok(wrong === 0, `一起来就 4 条线程同时转（4 个新进程，共 ${total} 段）：和一段一段转的逐字节相同`, wrong);
}

// ── 快慢 ──
console.log('■ 快慢（一个核）');
for (const name of ['DTS 5.1', 'TrueHD 5.1', 'TrueHD 5.1 96k', 'Opus 5.1', 'PCM s24 5.1']) {
  const t = all.find(x => x.name === name), f = t.segs[2], n = parse(fs.readFileSync(f + '.swift')).sizes.length, sec = n * 1536 / t.rate;
  const [a, b] = [EXE, PLAIN].map(e => +run('taskset', ['-c', '0', e, 'speed', f + '.job', '9']));
  console.log(`  ${name}：一段 ${sec.toFixed(1)} 秒，${a.toFixed(1)} 毫秒，${(sec * 1000 / a).toFixed(0)} 倍速（不用汇编 ${(sec * 1000 / b).toFixed(0)} 倍速）`);
}

console.log(`${fail ? '✗' : '✓'} 本机音频转码 ${pass} 项通过${fail ? `，${fail} 项失败` : ''}`);
process.exit(fail ? 1 : 0);
