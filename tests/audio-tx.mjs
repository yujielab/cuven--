// 转码 Worker（audio-tx/worker.js）：大得离谱的请求不做，真分段照转。不用样片：node tests/audio-tx.mjs
import fs from 'node:fs';
import crypto from 'node:crypto';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 400) : ''); } };
const read = f => fs.readFileSync(new URL('../' + f, import.meta.url));
let made = 0, last = null;                          // 起了几次 WASM：被拒的请求一次都不该起；最近一份
const Inst = WebAssembly.Instance;
WebAssembly.Instance = function (...a) { made++; return last = new Inst(...a); };
globalThis.__TX_WASM = new WebAssembly.Module(read('audio-tx/tx.wasm'));
const src = read('audio-tx/worker.js').toString().replace("import wasm from './tx.wasm';", 'const wasm = globalThis.__TX_WASM;');
const { default: tx, transcode } = await import('data:text/javascript;base64,' + Buffer.from(src).toString('base64'));

/** 主 Worker 发来的样子：u32 头长度 | 头 | 负载 */
const pack = (h, data = new Uint8Array(0)) => {
  const j = Buffer.from(typeof h === 'string' ? h : JSON.stringify(h)), o = Buffer.alloc(4 + j.length + data.length);
  o.writeUInt32BE(j.length, 0); j.copy(o, 4); o.set(data, 4 + j.length); return o;
};
const HEAD = { kind: 6, rate: 48000, ch: 2, bits: 16, extra: null, outCh: 2, bitrate: 256000, s0: 100 * 1536, frames: 188, aus: [] };
/** 16 位立体声 PCM，每块 960 个采样，从采样 a 到 b；波形只用整数算，到哪台机器都一样 */
const pcm = (a, b) => {
  const aus = [], d = Buffer.alloc((b - a) * 4);
  for (let i = a; i < b; i++) { d.writeInt16LE((i * 397 % 24001) - 12000, (i - a) * 4); d.writeInt16LE((i * 211 % 16001) - 8000, (i - a) * 4 + 2); }
  for (let t = a; t < b; t += 960) aus.push([t, 1, Math.min(960, b - t) * 4]);
  return [aus, d];
};
const seg = (over, a, b) => { const [aus, d] = a == null ? [[], undefined] : pcm(a, b); return pack({ ...HEAD, ...over, aus }, d); };
const post = async (body, env, headers) => {
  const c = process.cpuUsage(), r = await tx.fetch(new Request('https://audio-tx/encode', { method: 'POST', body, headers }), env);
  const buf = Buffer.from(await r.arrayBuffer()), d = process.cpuUsage(c);
  return { st: r.status, err: r.headers.get('X-TX-Errors'), buf, n: r.ok ? buf.readUInt32BE(0) : -1, text: r.ok ? '' : buf.toString(), ms: (d.user + d.system) / 1000 };
};
const whole = r => { let t = 4 + r.n * 4; for (let i = 0; i < r.n; i++) t += r.buf.readUInt32BE(4 + i * 4); return t === r.buf.length; };
const sha = b => crypto.createHash('sha1').update(b).digest('hex').slice(0, 12);
/** 一块声音，全是 0 */
const block = (over, n) => pack({ ...HEAD, ...over, aus: [[HEAD.s0, 1, n]] }, Buffer.alloc(n));
/** 一块里 n 帧没有声音的 MP2 / MP3，一帧 size 字节 */
const frames = (over, hd, size, n) => { const d = Buffer.alloc(size * n); for (let i = 0; i < n; i++) d.set(hd, i * size); return pack({ ...HEAD, bits: 0, ...over, aus: [[HEAD.s0, 1, d.length]] }, d); };
/** Vorbis 的头（MKV 里那样三段连着）：采样率写 rate，books 本码本，每本写下来 19 个字节、展开 1 MB */
const vorbis = (rate, books = 1) => {
  const bits = [], w = (v, k) => { for (let i = 0; i < k; i++) bits.push(v / 2 ** i & 1); };
  for (const c of '\x05vorbis') w(c.charCodeAt(0), 8);
  w(books - 1, 8);
  for (let i = 0; i < books; i++) for (const [v, k] of [[0x564342, 24], [16, 16], [16384, 24], [1, 1], [13, 5], [16384, 15], [1, 4], [0, 32], [0, 32], [0, 4], [0, 1], [0, 1]]) w(v, k);
  const id = Buffer.alloc(30), set = Buffer.alloc(Math.ceil(bits.length / 8) + 8);
  id.write('\x01vorbis', 'latin1'); id[11] = 2; id.writeUInt32LE(rate, 12); id[28] = 0xb8; id[29] = 1;
  bits.forEach((x, i) => { set[i >> 3] |= x << (i & 7); });
  return pack({ ...HEAD, kind: 5, bits: 0, extra: Buffer.concat([Buffer.from([2, 30, 16]), id, Buffer.from('\x03vorbis'.padEnd(16, '\0'), 'latin1'), set]).toString('base64'), aus: [[0, 1, 4]] }, Buffer.alloc(4));
};

// ── 健康检查、密钥：和以前一样 ──
const get = async (env, headers) => { const r = await tx.fetch(new Request('https://audio-tx/health', { headers }), env); return [r.status, await r.text()]; };
ok((await get()).join() === '200,cuven audio-tx; key=off; max=2000', '没设密钥：GET 回 200、key=off', await get());
ok((await get({ AUDIO_TX_KEY: 'k1' }))[0] === 401 && (await get({ AUDIO_TX_KEY: 'k1' }, { 'X-Audio-Tx-Key': 'k1' })).join() === '200,cuven audio-tx; key=on; max=2000', '设了密钥：不带 401，带对了 key=on');
ok((await post(seg({}), { AUDIO_TX_KEY: 'k1' })).st === 401 && made === 0, '设了密钥：不带的 POST 照样 401，不动手');

// ── 不像话的：400 / 413，不碰 WASM ──
for (const [n, b, st] of [
  ['帧数超过上限', seg({ frames: 2001 }), 413], ['帧数大得离谱', seg({ frames: 1e9 }), 413],
  ['帧数是 0', seg({ frames: 0 }), 400], ['帧数是负的', seg({ frames: -5 }), 400], ['帧数不是整数', seg({ frames: 1.5 }), 400], ['帧数是字符串', seg({ frames: '188' }), 400], ['没写帧数', seg({ frames: undefined }), 400],
  ['没有音频列表', pack({ ...HEAD, aus: undefined }), 400], ['音频列表里不是数', pack({ ...HEAD, aus: [[0, 1, 'x']] }), 400], ['音频列表里有空的', pack({ ...HEAD, aus: [null] }), 400],
  ['列表比正文长', pack({ ...HEAD, aus: [[0, 1, 4000]] }, Buffer.alloc(100)), 400], ['音频块太多', pack({ ...HEAD, aus: Array(100001).fill([0, 1, 0]) }), 413],
  ['一块大得离谱', pack({ ...HEAD, kind: 13, aus: [[0, 1, 300000]] }, Buffer.alloc(300000)), 413], ['编码不认识', seg({ kind: 99 }), 400], ['采样率不像样', seg({ rate: 1 }), 400], ['起点不是数', seg({ s0: null }), 400],
  ['头不是 JSON', pack('{oops'), 400], ['头是 null', pack('null'), 400], ['头长度比正文还长', Buffer.from([0, 0, 9, 9, 1]), 400], ['正文只有 3 个字节', Buffer.from([1, 2, 3]), 400], ['空的', Buffer.alloc(0), 400],
  ['头长度大得离谱', Buffer.from([0x7f, 0xff, 0xff, 0xff, 1]), 413],
  ['4 kHz 单声道一块 2 MB（八分多钟）', block({ kind: 14, rate: 4000, ch: 1, outCh: 6, bitrate: 640000 }, 2097152), 413], ['4 kHz 单声道一块 300 KB（75 秒）', block({ kind: 14, rate: 4000, ch: 1, outCh: 6, bitrate: 640000 }, 300000), 413],
  ['PCM 一块 3 MB', block({ kind: 11, rate: 96000, ch: 6 }, 3145716), 413], ['MP3 一块里 450 个小帧（32 秒）', frames({ kind: 13, rate: 8000, ch: 1 }, [0xff, 0xe3, 0x18, 0xc4], 72, 450), 413], ['MP2 一块里 220 个小帧（32 秒）', frames({ kind: 12, rate: 8000, ch: 1 }, [0xff, 0xe5, 0x18, 0xc4], 144, 220), 413],
  ['Vorbis 的头里写 1 Hz', vorbis(1), 400], ['编码的号不是整数', block({ kind: 13.5, ch: 1 }, 20000), 400],
]) { const r = await post(b); ok(r.st === st && r.text && r.ms < 200, `${n}：${st}`, [r.st, r.text, r.ms]); }
const lazy = await tx.fetch({ method: 'POST', headers: new Headers({ 'Content-Length': '90000000' }), arrayBuffer: () => { throw new Error('读了正文'); } });
ok(lazy.status === 413, '正文写明 90 MB：没读就 413', lazy.status);
ok(made === 0, '以上一次 WASM 都没起', made);

// ── 真分段：字节和加上限之前的一样（sha1 是 2026-12-22 改之前的那一版跑出来的） ──
const S = HEAD.s0, E = S + 188 * 1536;
for (const [n, b, want] of [
  ['普通一段（6 秒，188 帧）', seg({}, S - 16800, E + 3328), '5616f4c83c0c'],
  ['声音放到一半就没了（片尾）', seg({}, S - 16800, S + 90000), '482ea6c53015'],
  ['声音晚两秒才有', seg({}, S + 96123, E + 3328), 'bf4e4222ecd8'],
  ['一个音频块都没有：整段静音', seg({}), '1e9e50aafc9d'],
  ['5.1、44.1 kHz', seg({ rate: 44100, outCh: 6, bitrate: 640000 }, S - 16800, E - 40000), '7d245d3abab1'],
]) { const r = await post(b); ok(r.st === 200 && r.n === 188 && r.err === '0' && whole(r) && sha(r.buf) === want, n + '：字节没变', [r.st, r.n, r.err, sha(r.buf)]); }
let r = await post(seg({ frames: 938 }, S - 16800, S + 938 * 1536 + 3328));
ok(r.st === 200 && r.n === 938 && whole(r), '关键帧隔 30 秒的一段（938 帧）照转', [r.st, r.n]);

// ── 一块声音最多 4 秒，动手之前按字节数算：每个采样几个字节要和 tx.c 里挑的解码器一样 ──
const pcms = [...read('audio-tx/tx.c').toString().matchAll(/case (\d+): return avcodec_find_decoder\(AV_CODEC_ID_PCM_[SUF](\d+)/g)].map(m => [+m[1], m[2] / 8]);
ok(pcms.length === 7, 'tx.c 里有 7 种 PCM', pcms);
for (const [kind, by] of pcms) {
  const four = 4 * 48000 * by, a = await post(block({ kind, ch: 1 }, four)), b = await post(block({ kind, ch: 1 }, four + by));
  ok(a.st === 200 && a.n === 188 && whole(a) && b.st === 413, `PCM ${kind}：4 秒的一块照转，多一个采样就不做`, [a.st, a.text, b.st]);
}
for (const [n, b] of [
  ['24 位 96 kHz 5.1，一块一秒', block({ kind: 11, rate: 96000, ch: 6, outCh: 6, bitrate: 640000 }, 1728000)], ['24 位 48 kHz 7.1，一块一秒', block({ kind: 7, ch: 8, outCh: 6, bitrate: 640000 }, 1152000)],
  ['16 位 192 kHz 立体声，一块一秒半', block({ rate: 192000 }, 1152000)], ['没写声道数：当两声道', block({ ch: 0 }, 768000)],
  ['MP3 320 kbps，一块 16 帧', frames({ kind: 13 }, [0xff, 0xfb, 0xe4, 0x04], 960, 16)], ['MP2 384 kbps，一块 14 帧', frames({ kind: 12 }, [0xff, 0xfd, 0xe4, 0x04], 1152, 14)],
]) { const r = await post(b); ok(r.st === 200 && r.n === 188 && r.err === '0' && whole(r), n + '：照转', [r.st, r.n, r.err, r.text]); }

// ── 动手之前算不出来的：WASM 的内存过了 96 MB 就停手，这一份扔掉，下一个请求照常 ──
const used = () => last.exports.memory.buffer.byteLength / 1048576;
ok(used() < 60, '正常的不用多少内存', used());
{ const n = made, a = await post(vorbis(48000, 256)); ok(a.st === 500 && a.text === 'out of memory' && used() < 100, 'Vorbis 头里 256 本大码本（5 KB 展开成 270 MB）：停手', [a.st, a.text, used()]);
  const b = await post(seg({}, S - 16800, E + 3328)); ok(b.st === 200 && sha(b.buf) === '5616f4c83c0c' && made > n && used() === 32, '下一个请求换一份新的，字节没变', [b.st, sha(b.buf), made - n, used()]); }

// ── 到顶的也不费 CPU：以前补几百帧静音，帧数翻一倍、时间翻四倍，2000 帧要二十几秒 ──
r = await post(seg({ frames: 2000, outCh: 6, bitrate: 640000 }));
ok(r.st === 200 && r.n === 2000 && whole(r) && r.ms < 6000, '2000 帧静音：几百毫秒', [r.st, r.n, r.ms]);
r = await post(seg({ frames: 2000, outCh: 6, bitrate: 640000 }, S + 1900 * 1536, S + 1910 * 1536));
ok(r.st === 200 && r.n === 2000 && whole(r) && r.ms < 6000, '声音最后才有：前面 1900 帧静音也是', [r.st, r.n, r.ms]);

// ── 音频比这一段早得离谱：不会一直解下去，解出来的也都丢掉（丢多少写过了 32 位，以前一个都不丢，队列越攒越长） ──
{ const [aus, d] = pcm(0, 80 * 48000); r = await post(pack({ ...HEAD, s0: 1e12, aus }, d)); }
ok(r.st === 200 && r.n === 188 && sha(r.buf) === '1e9e50aafc9d' && r.ms < 6000, '早了二百多天的 80 秒音频：回整段静音', [r.st, r.n, sha(r.buf), r.ms]);
let dec = 0, q = 0, nf = 0;
const mem = { buffer: new ArrayBuffer(1 << 20) };
const X = { memory: mem, tx_alloc: () => 1024, tx_dealloc: () => {}, tx_open: () => 1, tx_close: () => {}, tx_frame_size: () => 1536, tx_decode: () => { dec++; q += 48000; return 48000; },
  tx_skip: (t, n) => { n = Math.min(n, q); q -= n; return n; }, tx_pad: (t, n) => { q += n; return n; }, tx_tail: (t, n) => { q += n; return n; }, tx_pcm_len: () => q,
  tx_encode: (t, max) => { let n = 0; while (q >= 1536 && n < max) { q -= 1536; n++; } nf += n; return n; }, tx_nframes: () => nf, tx_sizes: () => 4096, tx_out: () => 65536, tx_out_len: () => 0, tx_errors: () => 0 };
const far = Array.from({ length: 5000 }, (_, i) => [i * 48000, 1, 1]);
transcode(X, { ...HEAD, s0: 1e12, aus: far }, new Uint8Array(5000));
ok(dec > 60 && dec < 80 && nf === 189, '5000 秒的音频，这一段在很久以后：解一分多钟就停，回静音', [dec, nf]);

// ── 主 Worker 发得出来的，都在上限里 ──
const lib = read('Stream_v25.js').toString(), num = re => +(re.exec(lib) || [])[1], me = read('audio-tx/worker.js').toString();
const secMax = num(/const hlsSegTarget = env => envInt\(env\.HLS_SEG_SEC, \d+, \d+, (\d+)\);/), mb = num(/if \(total > (\d+) \* 1048576\) break;/);
ok(secMax > 0 && Math.ceil((secMax + 0.5) * 48000 / 1536) * 4 < 2000 && /const MAX_FRAMES = 2000;/.test(me), '分段时长设到最大，也不到上限的四分之一', secMax);
ok(mb > 0 && mb + 4 <= +/const MAX_BODY = (\d+) \* 1048576/.exec(me)[1], '主 Worker 一段最多取的音频，加上头，装得下', mb);

console.log(`${fail ? '✗' : '✓'} 转码 Worker ${pass} 项通过${fail ? `，${fail} 项失败` : ''}`);
process.exit(fail ? 1 : 0);
