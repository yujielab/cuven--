/**
 * cuven audio-tx —— DTS / TrueHD / Opus / Vorbis / MP2 / MP3 / PCM → AC-3 转码 Worker
 * ────────────────────────────────────────────────────────────────
 * 主 Worker（Stream_v25.js）通过 Service Binding `AUDIO_TX`、或者公网地址（变量 `AUDIO_TX_URL`，
 * 本 Worker 挂自定义域名）调用它，把一个 HLS 分段
 * 所需的源音频帧发过来，这里在 WASM（精简 libavcodec + libswresample）里解码、
 * 对齐到全局 AC-3 帧网格、编码，回传 AC-3 帧。
 *
 * 分段之间无缝的关键：
 *   · 输出帧 n 覆盖采样 [anchor + n·1536, anchor + (n+1)·1536)，与哪个请求生成无关
 *   · AC-3 编码器固有 256 采样延迟 → 从网格起点 G 之前 1280 采样开始喂 PCM，
 *     丢掉第一帧（预热），之后每帧都恰好落在网格上，且 MDCT 重叠区用的是真实采样
 *   · 主 Worker 会多读一段越过分段边界的音频，保证本段最后一帧的重叠区同样真实
 *
 * 请求：POST，正文 = u32(头长度) | 头 JSON | 各帧负载首尾相接
 *   头 = { kind, rate, ch, bits, extra(b64|null), outCh, bitrate, s0, frames, aus:[[t, key, size]...] }
 *   t 为该帧起点（输出采样率下的采样序号，已吸附到源帧网格）
 *   aus 可以是空的：声音比画面短的片子，片尾几段一个音频块都没有，回整段静音
 * 响应：u32(帧数) | u32 × 帧数（各帧字节数） | AC-3 帧首尾相接
 * 不像话的请求（头解不开、对不上正文、帧数或正文大得离谱、一块声音解出来太长）：400 / 413，不碰 WASM
 */
import wasm from './tx.wasm';

/* 一次最多干多少活。帧数是调用方写的，公网地址又可能没设密钥：以前一百多个字节写上 2000 帧，就要白烧二十几秒 CPU。
   正常一段 6 秒、约 188 帧；关键帧隔得远的片子，一段能有半分钟（约 940 帧）。主 Worker 一段最多取 64 MB 音频，等 15 秒 */
const MAX_FRAMES = 2000;                     // 48 kHz 是 64 秒
const MAX_BODY = 72 * 1048576, MAX_HEAD = 4 * 1048576;
const MAX_AUS = 100000;                      // 音频块：TrueHD 一秒 1200 块，64 秒约 77000
const MAX_LEAD = 60 * 48000;                 // 音频比这一段早开始多少（平常不到半秒）：早得离谱的不解到底
const MAX_WASM = 96 * 1048576;               // WASM 的内存：一上来 32 MB，正常的片子用不到 40 MB。实例一共只有 128 MB
/* PCM 一个采样几个字节。和 tx.c 的 pick_decoder 对着：那边加一种，这里也要加（漏了按 1 个字节算，只会挡多） */
const PCM_BYTES = { 6: 2, 7: 3, 8: 4, 9: 4, 10: 2, 11: 3, 14: 1 };

let inst = null;
function instance() {
  if (inst) return inst;
  let mem = null;
  const view = () => new DataView(mem.buffer);
  // 只有 libc 的少量 WASI 依赖：日志已静音，时钟 / 环境变量给最小实现即可
  const wasi = {
    fd_write: (fd, iovs, n, nw) => { const v = view(); let t = 0; for (let i = 0; i < n; i++) t += v.getUint32(iovs + i * 8 + 4, true); v.setUint32(nw, t, true); return 0; },
    fd_close: () => 0, fd_seek: () => 0, fd_read: () => 0, fd_fdstat_get: () => 0,
    environ_sizes_get: (c, s) => { view().setUint32(c, 0, true); view().setUint32(s, 0, true); return 0; },
    environ_get: () => 0,
    clock_time_get: (id, prec, out) => { view().setBigUint64(out, BigInt(Date.now()) * 1000000n, true); return 0; },
    proc_exit: code => { throw new Error(`wasm exit ${code}`); },
  };
  const imports = { wasi_snapshot_preview1: new Proxy(wasi, { get: (o, k) => o[k] || (() => 0) }) };
  /* 内存每长一次，WASM 都来说一声：过了线就停手，这一份实例扔掉。动手之前算不出来的靠它（Vorbis 头里的码本，5 KB 能展开成
     270 MB）；以前一直长，整个实例被掐掉，同一实例上别人的转码一起断 */
  const grown = () => { if (mem.buffer.byteLength > MAX_WASM) throw new Error('out of memory'); };
  const env = new Proxy({}, { get: (o, k) => (k === 'emscripten_notify_memory_growth' ? grown : () => 0) });
  const i = new WebAssembly.Instance(wasm, { ...imports, env });
  mem = i.exports.memory;
  if (i.exports._initialize) i.exports._initialize();
  inst = i.exports;
  return inst;
}

function b64(s) { const b = atob(s); const u = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i); return u; }

export function transcode(X, h, data) {
  const heap = () => new Uint8Array(X.memory.buffer);
  const put = u8 => { const p = X.tx_alloc(Math.max(1, u8.length)); heap().set(u8, p); return p; };
  const extra = h.extra ? b64(h.extra) : null;
  const ep = extra ? put(extra) : 0;
  const tx = X.tx_open(h.kind, h.rate, h.ch, h.bits || 0, ep, extra ? extra.length : 0, h.outCh, h.bitrate);
  if (ep) X.tx_dealloc(ep);
  if (!tx) throw new Error('decoder/encoder init failed');
  const FS = X.tx_frame_size(tx);
  const need = h.frames + 1;                 // +1 = 预热帧（丢弃）
  const target = h.s0 - 1280;                // 编码器 256 延迟 + 一整帧预热
  let started = false, skipLeft = 0, made = 0, off = 0, got = 0;
  const buf = X.tx_alloc(65536);
  let cap = 65536, bp = buf;
  /* 补一帧静音，马上编掉。攒几百帧一起编的话，编码器每吃一帧都把队列里剩下的往前挪一遍：帧数翻一倍，时间翻四倍
     （1000 帧 8 秒，一帧一帧来不到 0.2 秒）。编码器看到的采样一样，出来的字节也一样 */
  const quiet = () => {
    X.tx_tail(tx, Math.max(0, FS - X.tx_pcm_len(tx)));
    if (X.tx_encode(tx, 1) !== 1) throw new Error('encode failed');
    made++;
  };
  try {
    for (const [t, key, size] of h.aus) {
      const au = data.subarray(off, off + size);
      off += size;
      if (made >= need) break;
      // TrueHD / MLP 只能从 major sync（MKV 关键帧）开始解
      if (!started && (h.kind === 2 || h.kind === 3) && !key) continue;
      // 声音比这一段晚开始（中间缺了一截）：整帧的静音先编掉，剩下不到一帧的下面补在前头
      while (!started && made < need && t - target - made * FS >= FS) quiet();
      if (made >= need) break;
      if (size > cap) { X.tx_dealloc(bp); cap = size + 4096; bp = X.tx_alloc(cap); }
      heap().set(au, bp);
      const n = X.tx_decode(tx, bp, size);
      if (n < 0 || n > 4 * 48000) throw new Error('decode failed');      // 一块解出来超过 4 秒的不是正经片子
      if (!started) {
        if (n === 0) continue;
        started = true;
        const d = target + made * FS - t;    // 正：先丢掉多出来的采样；负：前面补静音
        if (d < 0) X.tx_pad(tx, -d); else skipLeft = Math.min(d, 1e9);     // 那边是 32 位整数，再大就成负的、一个也不丢
      }
      if (skipLeft) skipLeft -= X.tx_skip(tx, skipLeft);
      if (!skipLeft) made += X.tx_encode(tx, need - made);
      if ((got += n) > need * FS + MAX_LEAD) break;
    }
    // 一帧都没解出来（坏数据）或源音频提前结束（片尾）：队尾补静音把帧凑齐，时间轴不断
    if (skipLeft) X.tx_skip(tx, skipLeft);
    while (made < need) quiet();
    const nf = X.tx_nframes(tx);
    const sizes = new Uint32Array(X.memory.buffer, X.tx_sizes(tx), nf).slice();
    const out = heap().slice(X.tx_out(tx), X.tx_out(tx) + X.tx_out_len(tx));
    // 丢掉预热帧
    const first = nf > 0 ? sizes[0] : 0;
    const keep = sizes.slice(1, 1 + h.frames);
    const body = new Uint8Array(4 + keep.length * 4 + keep.reduce((a, b) => a + b, 0));
    const dv = new DataView(body.buffer);
    dv.setUint32(0, keep.length);
    keep.forEach((s, i) => dv.setUint32(4 + i * 4, s));
    body.set(out.subarray(first, first + keep.reduce((a, b) => a + b, 0)), 4 + keep.length * 4);
    return { body, errors: X.tx_errors(tx) };
  } finally {
    X.tx_dealloc(bp);
    X.tx_close(tx);
  }
}

/** Vorbis 的采样率写在它自己的头里（\x01vorbis、版本 4 字节、声道数 1 字节，接着就是）。写成 1 Hz 的话，一小块也要插成一个多小时 */
function vorbisRate(extra) {
  let s = '';
  try { s = atob(extra || ''); } catch {}
  for (let i = s.indexOf('\x01vorbis'); i >= 0; i = s.indexOf('\x01vorbis', i + 1)) {
    let r = 0;
    for (let j = 15; j >= 12; j--) r = r * 256 + s.charCodeAt(i + j);
    if (!(r >= 4000 && r <= 768000)) return false;
  }
  return true;
}

/** 动手之前先看请求像不像话。像话回 null，不像话回 [状态码, 原因] */
function refuse(h, left) {
  if (!h || !(Number.isInteger(h.kind) && h.kind >= 1 && h.kind <= 14) || !Number.isInteger(h.frames) || h.frames < 1 || !Number.isFinite(h.s0) || !Array.isArray(h.aus)) return [400, 'bad header'];
  const pcm = h.kind >= 6 && h.kind !== 12 && h.kind !== 13;       // 采样率只有 PCM 照头里写的来，别的看码流
  if (pcm ? !(h.rate >= 4000 && h.rate <= 768000) : h.kind === 5 && !vorbisRate(h.extra)) return [400, 'bad sample rate'];
  if (h.frames > MAX_FRAMES) return [413, `too many frames: ${h.frames} > ${MAX_FRAMES}`];
  if (h.aus.length > MAX_AUS) return [413, 'too many audio blocks'];
  /* 一块最大几个字节，按它解出来有多长算。以前只管字节数，「不超过 4 秒」是解完了才看：4 kHz 单声道的 PCM，2 MB 是八分多钟，
     插成 48 kHz 5.1 要 1 GB 内存。
     · PCM 平常一块不到一秒：最多 4 秒，比 192 kHz 还密的按 192 kHz 的 4 秒算
     · MP2 / MP3 平常一块就一帧，最大 1.7 KB。可是一块里塞几千帧会一口气全解了：16 KB 最多 16 秒
     · 别的一块只解一帧；TrueHD 能塞很多小的，拿静音塞满了试过是 10 秒 */
  const most = pcm ? Math.min(2097152, 4 * Math.min(h.rate, 192000) * (PCM_BYTES[h.kind] || 1) * (h.ch > 0 ? h.ch : 2)) : h.kind >= 12 ? 16384 : 262144;
  let sum = 0;
  for (const a of h.aus) {
    if (!a || !(a[2] >= 0)) return [400, 'bad audio list'];
    if (a[2] > most) return [413, 'audio block too large'];
    sum += a[2];
  }
  return sum > left ? [400, 'audio list does not match the data'] : null;
}

/* 公网地址调用时的共享密钥：配了 AUDIO_TX_KEY（Secret），请求头 X-Audio-Tx-Key 必须是同一个值，否则 401 ——
   挂在自定义域名上谁都能访问，不设密钥等于把转码 CPU 白送给外人。走 Service Binding 时可以不设 */
function keyOk(request, env) {
  const want = env && env.AUDIO_TX_KEY ? String(env.AUDIO_TX_KEY) : '';
  if (!want) return true;
  const got = request.headers.get('X-Audio-Tx-Key') || '';
  if (got.length !== want.length) return false;
  let d = 0;
  for (let i = 0; i < want.length; i++) d |= got.charCodeAt(i) ^ want.charCodeAt(i);
  return d === 0;
}

export default {
  async fetch(request, env) {
    if (!keyOk(request, env)) return new Response('unauthorized', { status: 401 });
    // GET：健康检查。告诉主 Worker 这边有没有在校验密钥（它据此在 /health 上提示）、一次最多几帧
    if (request.method !== 'POST') return new Response(`cuven audio-tx; key=${env && env.AUDIO_TX_KEY ? 'on' : 'off'}; max=${MAX_FRAMES}`, { status: 200 });
    if (+request.headers.get('Content-Length') > MAX_BODY) return new Response('body too large', { status: 413 });
    const buf = new Uint8Array(await request.arrayBuffer());
    const hl = buf.length < 4 ? 0 : new DataView(buf.buffer, buf.byteOffset).getUint32(0);
    if (buf.length > MAX_BODY || hl > MAX_HEAD) return new Response('body too large', { status: 413 });
    let h = null;
    try { h = JSON.parse(new TextDecoder().decode(buf.subarray(4, 4 + hl))); } catch {}
    const no = refuse(h, buf.length - 4 - hl);
    if (no) return new Response(no[1], { status: no[0] });
    try {
      const { body, errors } = transcode(instance(), h, buf.subarray(4 + hl));
      return new Response(body, { headers: { 'Content-Type': 'application/octet-stream', 'X-TX-Errors': String(errors) } });
    } catch (e) {
      inst = null;                            // 实例状态可能已损坏：下次重建
      return new Response(String(e && e.message || e), { status: 500 });
    }
  },
};
