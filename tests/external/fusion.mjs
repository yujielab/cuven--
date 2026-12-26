// 双层的杜比视界在手机上真的合起来（ios/Cuven/External/Engine/EngineFusion.*）：EXTERNAL_ONLY=fusion node tests/external.mjs
// 样片的增强层是真有残差的，RPU 里的曲线、残差系数隔几帧一换。该是什么画面由这里照 ETSI GS CCM 001 V1.1.1 的 5.4 节和附录 B 另算一遍；
// Linux 上解码器换成翻参照的（fusion.swift）、着色器当 C++ 编（soft/）；Mac 上是系统的解码器和显卡。编码器换成无损的：放出来的每一个点都要对得上
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import { HDR, dolby, rpu } from '../remux/samples.mjs';
import { dice } from '../remux/mkv.mjs';
import { frames as units } from '../remux/worker.mjs';

// 真的解码器不一定认太小的
const MAC = process.platform === 'darwin', W = MAC ? 640 : 320, H = W * 9 / 16, RATE = '24000/1001', SECONDS = 11, L = 23, ONE = 2 ** L;

// ── 参照的合成器 ─────────────────────────────────────────────────
const real = c => c.i * ONE + c.f, near = (v, n) => Math.min(n - 1, Math.max(0, v)), clip = v => Math.min(65535, Math.max(0, v));

/** 增强层的一个平面放大一倍（附录 B）：先竖着、再横着，出了边的照最边上的 */
function doubled(p, w, h, luma) {
  const tall = new Int32Array(w * h * 2), out = new Int32Array(w * h * 4), at = (x, y) => p[near(y, h) * w + x];
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    tall[2 * y * w + x] = clip(luma ? (-3 * at(x, y - 2) + 29 * at(x, y - 1) + 111 * at(x, y) - 9 * at(x, y + 1) + 64) >> 7 : (64 * at(x, y - 1) + 192 * at(x, y) + 128) >> 8);
    tall[(2 * y + 1) * w + x] = clip(luma ? (-9 * at(x, y - 1) + 111 * at(x, y) + 29 * at(x, y + 1) - 3 * at(x, y + 2) + 64) >> 7 : (192 * at(x, y) + 64 * at(x, y + 1) + 128) >> 8);
  }
  for (let y = 0; y < h * 2; y++) for (let x = 0; x < w; x++) {
    const r = k => tall[y * w + near(x + k, w)];
    out[y * w * 2 + 2 * x] = r(0);
    out[y * w * 2 + 2 * x + 1] = clip((22 * r(-3) + 94 * r(-2) - 524 * r(-1) + 2456 * r(0) + 2456 * r(1) - 524 * r(2) + 94 * r(3) + 22 * r(4) + 2048) >> 12);
  }
  return out;
}

/** 一幅：bl、el 是 yuv420p10le 的整帧；el 没有的只映射。回 yuv420p10le */
export function compose({ M }, bl, el, w = W, h = H) {
  const cw = w / 2, ch = h / 2, n = w * h, c = cw * ch, out = new Uint16Array(n + 2 * c), Y = bl.subarray(0, n), C = [bl.subarray(n, n + c), bl.subarray(n + c, n + 2 * c)];
  const curves = M.curves.map(v => { let s = 0; const pivots = v.piv.map(d => (s += d)); return { pivots, pieces: v.pieces }; });
  const piece = (k, s) => { const { pivots, pieces } = curves[k]; let i = 0; while (i < pieces.length - 1 && s >= pivots[i + 1]) i++; return pieces[i]; };
  const inside = (k, s) => Math.min(Math.max(s, curves[k].pivots[0]), curves[k].pivots.at(-1));
  // 多项式：逐个值算一遍，位宽照规范（放大到 2^20，最后落在 16 位）
  const poly = curves.map((_, k) => Array.from({ length: 1024 }, (_, s) => {
    const q = piece(k, s);
    if (q.idc) return -1;
    let v = 0n;
    q.c.forEach((x, i) => { v += BigInt(real(x)) * (BigInt(inside(k, s)) ** BigInt(i) << BigInt(20 - 10 * i)); });
    v = (v < 0n ? 0n : v) >> BigInt(4 + L);
    return v > 65535n ? 65535 : Number(v);
  }));
  const residual = [0, 1, 2].map(k => {
    const q = M.nlq?.[k], out = new Int32Array(2048);
    if (!q || !el) return out;
    const T = q.thI * ONE + q.th, S = q.slI * ONE + q.sl, R = (q.maxI * ONE + q.max) * 2;
    for (let e = 0; e < 2048; e++) {
      const d = e - q.off, sign = Math.sign(d);
      if (d) out[e] = Math.floor(Math.min(R, Math.max(-R, (d * 2 - sign) * S + sign * T * 2)) / 2 ** (L - 15));
    }
    return out;
  });
  const join = (v, r) => Math.min(1023, (Math.max(0, v + r) + 32) >> 6);
  const ew = w / 2, eh = h / 2, en = ew * eh, up = el ? [doubled(el.subarray(0, en), ew, eh, true), doubled(el.subarray(en, en + en / 4), ew / 2, eh / 2, false), doubled(el.subarray(en + en / 4), ew / 2, eh / 2, false)] : null;
  for (let i = 0; i < n; i++) out[i] = join(poly[0][Y[i]], up ? residual[0][Math.min(2047, up[0][i])] : 0);
  // 色度的多元回归要亮度缩小一半的那一份：左中右 1:2:1，再上下两行平均
  const low = new Uint16Array(c), row = (x, y) => (Y[y * w + Math.max(0, 2 * x - 1)] + 2 * Y[y * w + 2 * x] + Y[y * w + 2 * x + 1] + 2) >> 2;
  for (let y = 0; y < ch; y++) for (let x = 0; x < cw; x++) low[y * cw + x] = (row(x, 2 * y) + row(x, 2 * y + 1) + 1) >> 1;
  const down = v => Math.floor(v / 2 ** 20);
  for (let i = 0; i < c; i++) {
    const a = inside(0, low[i]), b = inside(1, C[0][i]), d = inside(2, C[1][i]);
    const t = [a * 1024, b * 1024, d * 1024, a * b, a * d, b * d];
    t.push(down(t[3] * t[2]));
    const t2 = [a * a, b * b, d * d, ...t.slice(3).map(v => down(v * v))], t3 = t.map((v, j) => down(v * t2[j])), all = [...t, ...t2, ...t3];
    for (const k of [1, 2]) {
      const s = C[k - 1][i], q = piece(k, s);
      let v = poly[k][s];
      if (q.idc) {
        v = real(q.k0) * 2 ** 20;
        q.c.forEach((x, j) => { v += real(x) * all[j]; });
        v = Math.min(65535, Math.floor(Math.max(0, v) / 2 ** (4 + L)));
      }
      out[n + (k - 1) * c + i] = join(v, up ? residual[k][Math.min(2047, up[k][i])] : 0);
    }
  }
  return out;
}

// ── 样片 ─────────────────────────────────────────────────────────

/** 一份真有残差的 RPU：亮度几段多项式，色度有多项式的、有一到三次的多元回归，残差的零点、步长、死区都不一样 */
export function full(X, seed) {
  const d = dice(seed), R = X.dvRpuParse(X.nalUnescape(rpu(X, 'fel', seed, true).subarray(2)));
  const coef = v => { const i = Math.floor(v); return { i, f: Math.min(ONE - 1, Math.round((v - i) * ONE)) }; }, wave = d.num() * 6, small = n => (d.num() - 0.5) * n;
  const pivots = n => {
    const lo = d.int(65), hi = 1023 - d.int(65), at = new Set();
    while (at.size < n) at.add(lo + 8 + d.int(hi - lo - 16));
    const all = [lo, ...[...at].sort((a, b) => a - b), hi];
    return all.map((v, i) => (i ? v - all[i - 1] : v));
  };
  const curve = (n, make) => { const piv = pivots(n); let s = 0; return { n, piv, pieces: Array.from({ length: n + 1 }, (_, i) => { s += piv[i]; return make(s / 1024, (s + piv[i + 1]) / 1024); }) }; };
  // 一条平滑的曲线，一段一段用二次、一次式去贴
  const f = x => x + 0.04 * Math.sin(5 * x + wave), bend = (a, b) => {
    if (d.hit(0.3)) { const k = (f(b) - f(a)) / (b - a); return { idc: 0, order: 0, lin: 0, c: [coef(f(a) - k * a), coef(k)] }; }
    const m = (a + b) / 2, k1 = (f(m) - f(a)) / (m - a), k2 = ((f(b) - f(m)) / (b - m) - k1) / (b - a);
    return { idc: 0, order: 1, lin: 0, c: [coef(f(a) - k1 * a + k2 * a * m), coef(k1 - k2 * (a + m)), coef(k2)] };
  };
  const mix = k => () => {
    const order = d.int(3), c = Array.from({ length: (order + 1) * 7 }, (_, i) => (i === k ? 1 + small(0.1) : small(i < 7 ? 0.08 : 0.04)));
    return { idc: 1, order, k0: coef(small(0.03)), c: c.map(coef) };
  };
  R.H.log2_denom = R.coefLen = L;
  R.M.curves = [curve(d.int(8), bend), ...[1, 2].map(k => (d.hit(0.3) ? curve(d.int(3), bend) : curve(d.hit(0.6) ? 0 : 1 + d.int(3), d.hit(0.8) ? mix(k) : (a, b) => (d.hit(0.5) ? mix(k)() : bend(a, b)))))];
  R.M.nlq = [0, 1, 2].map(() => ({ off: 512 + d.int(9) - 4, maxI: 0, max: ONE / 8, slI: 0, sl: (1 + d.int(4)) * 2 ** (L - 12), thI: 0, th: d.hit(0.5) ? 0 : 2 ** (L - 13) }));
  // 末尾填充的零字节，封装器会照规矩去掉：一开始就不带
  R.tz = 0;
  return Buffer.concat([Buffer.from([0x7C, 0x01]), Buffer.from(X.nalEscape(X.dvRpuWrite(R)))]);
}

/** 一条裸的 HEVC → 一帧一帧，每帧几个 NAL */
function split(src) {
  const at = [], out = [];
  for (let i = 0; i + 3 < src.length; i++) if (!src[i] && !src[i + 1] && src[i + 2] === 1) { at.push(i + 3); i += 2; }
  let open = false;
  at.forEach((s, k) => {
    let e = k + 1 < at.length ? at[k + 1] - 3 : src.length;
    while (e > s && !src[e - 1]) e--;
    const type = src[s] >> 1 & 63, picture = type < 32;
    if (!out.length || open && (picture ? src[s + 2] & 0x80 : type <= 39)) { out.push([]); open = false; }
    if (picture) open = true;
    out.at(-1).push(src.subarray(s, e));
  });
  return out;
}

const start = Buffer.from([0, 0, 0, 1]), size = n => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; }, type = n => n[0] >> 1 & 63;
const annex = list => Buffer.concat(list.flat().flatMap(n => [start, n]));

async function make({ sh, at }, X) {
  const name = f => at(`fusion-${f}`), ff = (...a) => sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', ...a]);
  // 帧的先后写死，两层才一样；关键帧是开放的（CRA），跳过去时后面有几帧解不开
  const x265 = extra => ['-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', `log-level=error:pools=2:keyint=24:min-keyint=24:scenecut=0:b-adapt=0:bframes=4:b-pyramid=1:open-gop=1:${extra}`];
  const all = [];
  if (!fs.existsSync(name('el.hevc'))) {
    all.push(...await Promise.all([
      ff('-f', 'lavfi', '-i', `testsrc2=size=${W}x${H}:rate=${RATE}:duration=${SECONDS},noise=alls=12:allf=t:all_seed=5,format=yuv420p10le`, ...x265(`crf=20:${HDR}`), name('bl.hevc')),
      ff('-f', 'lavfi', '-i', `nullsrc=size=${W / 2}x${H / 2}:rate=${RATE}:duration=${SECONDS},format=yuv420p10le,geq=lum='512+140*sin(X/7+N/5)*cos(Y/9-N/11)+random(1)*40':cb='512+90*sin(Y/6+N/4)':cr='512-90*cos(X/8-N/6)'`, ...x265('crf=18'), name('el.hevc')),
    ]));
  }
  const layers = ['bl', 'el'].map(k => split(fs.readFileSync(name(`${k}.hevc`)))), rpus = layers[0].map((_, i) => full(X, 4000 + Math.floor(i / 5)));
  // 单路的：增强层的每个 NAL 外面包两个字节；双路的：RPU 在增强层里
  fs.writeFileSync(name('one.hevc'), annex(layers[0].map((l, i) => [...l, ...layers[1][i].map(n => Buffer.concat([Buffer.from([0x7E, 0x01]), n])), rpus[i]])));
  fs.writeFileSync(name('two.hevc'), annex(layers[1].map((l, i) => [...l, rpus[i]])));
  fs.writeFileSync(name('mel.hevc'), dolby(X, fs.readFileSync(name('bl.hevc')), 'mel', { el: true }));
  all.push(...await Promise.all(['bl', 'el', 'one', 'two', 'mel'].map(k => sh('mkvmerge', ['-q', '-o', name(`${k}.mkv`), name(`${k}.hevc`)]))));
  const tone = ['-f', 'lavfi', '-t', String(SECONDS), '-i', 'sine=440:sample_rate=48000'], both = ['-i', name('bl.mkv'), '-i', name('two.mkv'), ...tone, '-map', '0:v', '-map', '1:v', '-map', '2:a', '-c:v', 'copy'];
  all.push(...await Promise.all([
    ff('-i', name('one.mkv'), ...tone, '-map', '0:v', '-map', '1:a', '-c:v', 'copy', '-c:a', 'ac3', name('film.mkv')),
    ff(...both, '-c:a', 'ac3', name('two-film.mkv')),
    ff(...both, '-c:a', 'ac3', '-streamid', '1:4117', '-mpegts_m2ts_mode', '1', '-muxdelay', '0', '-output_ts_offset', '600', '-f', 'mpegts', name('two.m2ts')),
    ff('-i', name('one.mkv'), ...tone, '-map', '0:v', '-map', '1:a', '-c:v', 'copy', '-c:a', 'aac', '-strict', 'unofficial', name('one.mp4')),
    ...['bl', 'el'].map(k => ff('-i', name(`${k}.hevc`), '-fps_mode', 'passthrough', '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', name(`${k}.yuv`))),
  ]));
  // 增强层走到一半没了的
  const torn = fs.readFileSync(name('two.m2ts')), half = Math.floor(torn.length / 384) * 192;
  for (let p = half; p < torn.length; p += 192) if ((torn.readUInt16BE(p + 5) & 0x1FFF) === 0x1015) torn.writeUInt16BE(torn.readUInt16BE(p + 5) & 0xE000 | 0x1FFF, p + 5);
  fs.writeFileSync(name('torn.m2ts'), torn);

  // 解码的先后 → 显示的先后；给 App 那边翻的参照：每一帧那几片的校验、是第几幅
  const probe = await sh('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'packet=pts', '-of', 'csv=p=0', name('bl.mkv')]);
  const pts = probe.out.trim().split('\n').map(l => +l.split(',')[0]), sorted = [...pts].sort((a, b) => a - b), rank = pts.map(t => sorted.indexOf(t));
  const sum = l => { const vcl = l.filter(n => type(n) < 32); const b = Buffer.concat(vcl.flatMap(n => [size(n.length), n])); return { crc: X.hlsCrc32(b, 0, b.length), type: type(vcl[0]) }; };
  fs.writeFileSync(name('ref.json'), JSON.stringify({ width: W, height: H, base: name('bl.yuv'), extra: name('el.yuv'), rank, layers: layers.map(l => l.map(sum)) }));
  return { all, rpus, rank, orphans: layers[0].map(l => [8, 9].includes(sum(l).type)) };
}

// ── 查 ───────────────────────────────────────────────────────────
export async function fusion({ App, Dav, ok, sh, at, get, steps }) {
  // 借 Worker 写 RPU 的那几个函数。harness 一装上就把 fetch 换成不联网的：换回来
  const { fetch } = globalThis, X = await (await import('../harness.mjs')).internals();
  globalThis.fetch = fetch;
  const { all, rpus, rank } = await make({ sh, at }, X), name = f => at(`fusion-${f}`);
  ok(all.every(r => r.code === 0), '两层合成：样片做得出来', all.map(r => r.err.slice(0, 200)).filter(Boolean));
  const [bl, el] = ['bl', 'el'].map(k => { const b = fs.readFileSync(name(`${k}.yuv`)); return new Uint16Array(b.buffer, b.byteOffset, b.length / 2); }), n = bl.length / (W * H * 1.5), count = rank.length;
  ok(n === count && el.length * 4 === bl.length && count > 250, '两层合成：参照解得出来', [n, count, el.length, bl.length]);
  const by = []; rank.forEach((r, i) => { by[r] = rpus[i]; });
  const known = new Map(), parsed = r => { if (!known.has(r)) known.set(r, X.dvRpuParse(X.nalUnescape(r.subarray(2)))); return known.get(r); };
  const one = (a, k, m) => a.subarray(k * m, (k + 1) * m), base = k => one(bl, k, W * H * 1.5), extra = k => one(el, k, W * H * 1.5 / 4);
  const whole = by.map((r, k) => compose(parsed(r), base(k), extra(k)));

  const files = ['film.mkv', 'two-film.mkv', 'two.m2ts', 'one.mp4', 'torn.m2ts', 'mel.mkv'], dav = await new Dav(Object.fromEntries(files.map(f => [f, name(f)]))).listen(), pixels = W * H * 1.5;
  /** 放一遍：每一帧的时刻、RPU、画面。order：先要哪一段 */
  const play = async (app, f, tag, { order = l => l, fuse = true } = {}) => {
    const o = await app.ask('raw', { url: `${dav.address}${f}`, user: dav.user, password: dav.pass, transcoding: true, fuse });
    if (o.error || !o.index) return { o, list: [], starts: [], pictures: new Uint16Array() };
    const master = (await get(o.url)).text, lines = (await get(new URL('v.m3u8', o.url))).text.split('\n'), segments = lines.filter(l => l && l[0] !== '#'), got = [];
    for (const k of order(segments.map((_, k) => k))) { const r = await get(new URL(segments[k], o.url)).catch(() => null); got[k] = r?.code === 200 ? r.b : Buffer.alloc(0); }
    const head = (await get(new URL(/URI="([^"]+)"/.exec(lines.find(l => /EXT-X-MAP/.test(l)))[1], o.url))).b, out = name(`out-${tag}.yuv`), mp4 = name(`out-${tag}.mp4`);
    fs.writeFileSync(mp4, Buffer.concat([head, ...got]));
    const r = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-i', mp4, '-map', '0:v', '-fps_mode', 'passthrough', '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', out]), b = fs.readFileSync(out), list = got.flatMap(units).map(x => {
      const l = [];
      for (let p = 0; p + 4 < x.data.length; p += 4 + x.data.readUInt32BE(p)) l.push(x.data.subarray(p + 4, p + 4 + x.data.readUInt32BE(p)));
      return { at: x.time + x.offset, key: x.flags, types: l.map(type), rpu: l.find(n => type(n) === 62) };
    });
    for (const x of [mp4, out]) fs.rmSync(x);
    await app.ask('close', { token: o.token });
    return { o, dolby: /SUPPLEMENTAL-CODECS="dvh1\.08\.\d\d\/db1p"/.test(master), codecs: /CODECS="([^"]+)"/.exec(master)?.[1], starts: got.map(b => units(b).length), list: list.sort((a, b) => a.at - b.at), pictures: new Uint16Array(b.buffer, b.byteOffset, b.length / 2), err: r.err.slice(0, 300) };
  };
  /** 两幅差多少：最多差几档、几个点不一样、亮度几个点不一样 */
  const differ = (a, b) => {
    let worst = 0, off = 0, luma = 0;
    for (let i = 0; i < pixels; i++) { const d = Math.abs(a[i] - b[i]); if (d) { off++; if (d > worst) worst = d; if (i < W * H) luma++; } }
    return { worst, off, luma };
  };
  /** 和参照比：亮度是查表的，一点都不能差；色度的多元回归在显卡上是浮点，参照是整数，零星几个点可以差一档 */
  const check = (t, p) => {
    const frames = p.pictures.length / pixels, all = Array.from({ length: Math.min(frames, count) }, (_, k) => differ(one(p.pictures, k, pixels), whole[k]));
    const wrong = all.flatMap((d, k) => (d.luma || d.worst > 1 || d.off > pixels * 0.002 ? [k] : []));
    ok(p.o.fused === true && p.dolby && /^hvc1\.2\./.test(p.codecs) && frames === count && p.list.length === count && !wrong.length,
      `两层合成 ${t}：每一幅都和照规范算的一样`, [p.o.error ?? p.o.fused, p.o.refused, p.dolby, p.codecs, frames, p.list.length, wrong.slice(0, 12), all[wrong[0] ?? 0], p.err]);
    const rate = p.list[1]?.at - p.list[0]?.at, steady = p.list.every((x, i) => Math.abs(x.at - p.list[0].at - i * rate) <= 2), rpu = p.list.filter((x, i) => !x.rpu?.equals(Buffer.from(X.dvConvertRpuNal(by[i])))).length;
    ok(steady && !rpu && p.list.every(x => x.types.at(-1) === 62 && !x.types.includes(63)), `两层合成 ${t}：时刻不差，每一帧带着自己的那份 8.1 的 RPU`, [steady, rpu, p.list.slice(0, 3).map(x => [x.at, x.types])]);
    const keys = p.list.filter(x => x.key === p.list[0].key).length;
    ok(keys === p.starts.length, `两层合成 ${t}：每段只有开头那一帧是关键帧`, [p.starts, keys]);
  };
  const back = l => [...l].reverse(), plain = p => Buffer.from(p.pictures.buffer, p.pictures.byteOffset, p.pictures.byteLength);

  /** 一样一个小程序，几样同时查 */
  const jobs = [], job = (t, rules, f) => jobs.push(async () => {
    const app = new App();
    await steps(app, `两层合成 ${t}`, async () => {
      await app.ask('fusion', { ref: name('ref.json'), shader: fileURLToPath(new URL('../../ios/Cuven/External/Engine/EngineFusion.metal', import.meta.url)), least: 0, ...rules });
      await f(app, t.replace(/\W/g, '') + jobs.length + Math.random().toString(36).slice(2, 8));
    });
    app.end();
  });
  const clean = async (app, t, want) => {
    const r = await app.ask('fused');
    ok(r.faults?.length === 0 && Object.entries(want).every(([k, f]) => f(r[k])), `两层合成 ${t}：送去解的不缺、不多、不乱`, r);
  };
  for (const f of ['film.mkv', 'two-film.mkv', 'two.m2ts', 'one.mp4']) job(f, {}, async (app, tag) => {
    check(f, await play(app, f, tag));
    // 试合一次，从头放一次；手上压着的不越积越多
    await clean(app, f, { alone: v => v === 0, sessions: v => v === 2, held: v => v > 4 && v < 12 });
  });
  for (const f of ['film.mkv', 'two-film.mkv', 'two.m2ts']) job(`${f} 倒着一段一段要`, {}, async (app, tag) => {
    check(`${f} 倒着一段一段要`, await play(app, f, tag, { order: back }));
    await clean(app, `${f} 倒着`, { alone: v => v === 0 });
  });
  job('解码器半路没了三回', { lose: [70, 71, 150] }, async (app, tag) => {
    check('解码器半路没了三回', await play(app, 'film.mkv', tag));
    await clean(app, '解码器半路没了', { sessions: v => v === 5 });
  });
  job('增强层走到一半没了', {}, async (app, tag) => {
    const p = await play(app, 'torn.m2ts', tag), r = await app.ask('fused');
    // 前一半照合；后一半只有基础层，照最后那份 RPU 映射
    const joined = [], bare = [];
    for (let k = 0; k < p.pictures.length / pixels; k++) { const a = one(p.pictures, k, pixels), d = differ(a, whole[k]); if (!d.luma && d.worst <= 1) joined.push(k); else bare.push(k); }
    const last = parsed(by[Math.max(...joined)]), wrong = bare.filter(k => { const d = differ(one(p.pictures, k, pixels), compose(last, base(k), null)); return d.luma || d.worst > 1; });
    ok(p.o.fused && p.list.length === count && joined.length > count * 0.4 && bare.length > count * 0.4 && r.alone === bare.length && !wrong.length, '两层合成：增强层走到一半没了，后面的只映射', [p.o.fused, p.list.length, joined.length, bare.length, r, wrong.slice(0, 8)]);
  });
  // 合不了的、跟不上的：照旧只换封装，和没叫合的一样
  for (const [t, f, rules, why] of [['只有元数据的（MEL）', 'mel.mkv', {}, undefined], ['跟不上的', 'film.mkv', { least: 1e6 }, 'Slow()'], ['开不了工的', 'film.mkv', { dead: true }, undefined], ['头一幅就合不成的', 'two.m2ts', { broken: 1 }, 'Broken()']]) job(t, rules, async (app, tag) => {
    const a = await play(app, f, tag), b = await play(app, f, tag, { fuse: false });
    ok(!a.o.fused && a.o.refused === why && a.dolby && a.list.length === count && plain(a).equals(plain(b)), `两层合成：${t}照旧放`, [a.o.error ?? a.o.fused, a.o.refused, a.dolby, a.list.length, b.list.length]);
  });
  job('半路合不下去', { broken: 120 }, async (app, tag) => {
    const p = await play(app, 'film.mkv', tag), { failed } = await app.ask('fused');
    ok(p.o.fused === true && failed === 'Broken()' && p.list.length < count, '两层合成：半路合不下去的叫一声', [p.o.fused, failed, p.list.length]);
  });
  // 硬件编码器编的就不是一个点不差了：看差得多不多
  if (MAC) job('硬件编码器', { real: true }, async (app, tag) => {
    const p = await play(app, 'film.mkv', tag), r = await app.ask('fused'), n = p.pictures.length / pixels, noise = Array.from({ length: Math.min(n, count) }, (_, k) => {
      const a = one(p.pictures, k, pixels), b = whole[k];
      let s = 0;
      for (let i = 0; i < W * H; i++) s += (a[i] - b[i]) ** 2;
      return 10 * Math.log10(1023 ** 2 / Math.max(1e-6, s / (W * H)));
    });
    console.log('硬件编码器：', JSON.stringify([p.o.error ?? p.o.fused, p.o.refused, p.codecs, n, r.speed, Math.min(...noise).toFixed(1), (noise.reduce((a, b) => a + b, 0) / n).toFixed(1)]));
    ok(p.o.fused === true && p.dolby && n === count && Math.min(...noise) > 32, '两层合成：真的硬件编码器编出来的也对得上', [p.o.error ?? p.o.fused, p.o.refused, n, Math.min(...noise), p.err]);
  });
  await Promise.all(Array.from({ length: 4 }, async () => { while (jobs.length) await jobs.shift()(); }));
  dav.close();
}
