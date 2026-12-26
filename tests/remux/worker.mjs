// 参照：同一个文件让 Worker 原来的 JS（Stream_v25.js）出一遍，记录的名字和 main.swift 的 dump 对得上
import vm from 'node:vm';

/** 把 JS 里碰网络的几处换成读内存里的文件；转码结果用 fake（main.swift 的 fakeAC3 同一条式子） */
export function stub(X) {
  X.hlsSmallReader = cx => async (a, b) => cx.file.subarray(a, Math.min(cx.file.length - 1, b) + 1);
  // 一截一截地交，长度和什么都对不齐：块、簇头随处断开（跳过跨出缓冲的大块以后，位置曾经记错过）
  X.hlsByteSource = (cx, start, end) => {
    const stop = Math.min(cx.file.length, end + 1);
    let at = start;
    return { close() { at = stop; }, async next() { const value = cx.file.subarray(at, at = Math.min(stop, at + 10007)); return value.length ? { done: false, value } : { done: true }; } };
  };
  X.hlsTxCall = async (cx, body, frames) => {
    const n = new DataView(body.buffer, body.byteOffset).getUint32(0);
    cx.job = { head: JSON.parse(Buffer.from(body.subarray(4, 4 + n)).toString()), payload: Buffer.from(body.subarray(4 + n)) };
    const count = Math.max(0, Math.min(frames, 400) - (cx.k % 3 === 2 ? 1 : 0));
    const samples = Array.from({ length: count }, (_, i) => { const d = fake(cx.k, i); return { dur: 1536, size: d.length, pieces: [d] }; });
    return { samples, clean: true };
  };
  // 名字归界面层管：测试里两边都写轨道名，没有就写语言
  X.hlsAudioLabel = a => a.name || a.lang;
  X.hlsLangName = l => l;
  return X;
}
const fake = (k, n) => new Uint8Array(200 + (k * 7 + n * 13) % 50).fill((k * 31 + n) & 255);
const join = parts => Buffer.concat(parts.map(p => Buffer.from(p.buffer, p.byteOffset, p.length)));
const flat = async gen => { const out = []; for await (const p of gen) for (const x of Array.isArray(p) ? p : [p]) out.push(...(Array.isArray(x) ? x : [x])); return join(out); };

export async function index(X, file) {
  return X.hlsBuildIndex({ size: file.length, read: async (a, b) => file.subarray(a, Math.min(file.length - 1, b) + 1) }, { dv: 'auto', segSec: 6 });
}

/** 一段：视频（带复用音轨），或者单独一条音轨 */
export const segment = (X, cx, idx, k, sel) => flat(X.hlsSegmentParts(cx, idx, k, sel, {}));

/** 一个文件能出的全部东西，一份份给出来（名字、内容） */
export async function* dump(X, file, idx) {
  const cx = { file, linkData: { metadata: { size: file.length } }, env: {} };
  idx.idh = 'ID';
  const map = [{ id: 1, kind: 'v', cfg: idx.video }];
  if (idx.muxed >= 0) map.push({ id: 2, kind: 'a', cfg: idx.audio[idx.muxed] });
  yield ['ranges', JSON.stringify(idx.segs.map((_, k) => { const p = X.hlsSegPlan(idx, k); return [p.start, Math.max(p.start, p.fetchEnd + 1)]; }))];
  yield ['init.v', Buffer.from(X.mp4Init(map, !!idx.video.dv))];
  const usable = idx.audio.map((a, i) => i).filter(i => idx.audio[i].mode === 'copy' || idx.audio[i].mode === 'tx');
  for (const i of usable) yield [`init.${i}`, Buffer.from(X.mp4Init([{ id: 1, kind: 'a', cfg: idx.audio[i] }], false))];
  for (const t of [0, 1]) {
    const env = t ? { AUDIO_TX: { fetch() {} } } : {}, target = X.hlsTarget(idx, env);
    yield [`master.${t}`, X.hlsMaster(idx, [], env, null, null).replaceAll('ID/', '')];
    yield [`v.${t}`, X.hlsMediaPl(idx, 'v/init.mp4', k => `v/${k}.m4s`, target)];
    for (const i of usable) {
      const a = idx.audio[i], n = `${a.mode === 'tx' ? 't' : 'a'}${i}`;
      yield [`a${i}.${t}`, a.mode === 'tx' ? X.hlsMediaPl(idx, `${n}/init.mp4`, k => `${n}/${k}.m4s`, target, X.hlsTxDurs(idx, a)) : X.hlsMediaPl(idx, `${n}/init.mp4`, k => `${n}/${k}.m4s`, target)];
    }
    yield [`s.${t}`, X.hlsMediaPl(idx, null, k => `s/${k}.vtt`, target)];
  }
  for (let k = 0; k < idx.segs.length; k++) {
    yield [`v.${k}.m4s`, await segment(X, cx, idx, k, { video: true, audio: idx.muxed })];
    for (const i of usable) {
      if (idx.audio[i].mode === 'copy') yield [`a${i}.${k}.m4s`, await segment(X, cx, idx, k, { video: false, audio: i })];
      else {
        cx.k = k;
        const out = await flat(X.hlsTxSegmentParts(cx, idx, k, i)), h = cx.job.head;
        yield [`t${i}.${k}.job`, JSON.stringify([h.kind, h.rate, h.ch, h.bits, h.extra || '', h.outCh, h.bitrate, h.s0, h.frames, h.aus])];
        yield [`t${i}.${k}.payload`, cx.job.payload];
        yield [`t${i}.${k}.m4s`, out];
      }
    }
    for (let i = 0; i < idx.subs.length; i++) {
      const blind = { ...idx, subs: idx.subs.map(s => ({ ...s, cues: [] })) };
      yield [`s${i}.${k}.scan`, await X.hlsSubSegment(cx, blind, i, k)];
      yield [`s${i}.${k}.read`, await X.hlsSubSegment(cx, idx, i, k)];
    }
  }
}

/** 索引里要一致的那些字段：JS 的，和 Swift 存成 JSON 的 */
const theirs = idx => {
  const v = idx.video;
  return [idx.dur, idx.durs, idx.bw.peak, idx.bw.avg, idx.muxed, [v.codecs, v.supp || null, v.range, v.w, v.h, v.dw, v.fps || null],
    [v.dv?.v2 ? 2 : null, v.layer ? [v.layer.num, v.layer.nalLen, !!v.layer.annexB, v.layer.strip || null] : null],
    idx.audio.map(a => [a.mode === 'tx' ? 'transcode' : a.mode, a.codecs || null, a.ch, a.joc || null, a.lang, a.name || '', !!a.def, !!a.commentary]),
    idx.subs.map(s => [s.lang, s.name || '', !!s.def, !!s.forced, !!s.hi])];
};
const ours = x => {
  const v = x.video;
  return [x.duration, x.durations, x.peakBandwidth, x.averageBandwidth, x.muxed ?? -1, [v.codecs, v.supplemental ?? null, v.range, v.width, v.height, v.displayWidth, v.fps ?? null],
    [(v.dolby && v.dvVersion) ?? null, v.layer ? [v.layer.number, v.layer.nalLength, v.layer.annexB, v.layer.strip ?? null] : null],
    x.audio.map(a => [a.mode, a.codecs ?? null, a.channels, a.joc ?? null, a.lang, a.name, a.isDefault, a.commentary]),
    x.subs.map(s => [s.lang, s.name, s.isDefault, s.forced, s.hearingImpaired])];
};

/**
 * 一块里装了几帧的，后面几帧的时间 JS 拿浮点数一帧一帧累加，Swift 存的是整数纳秒。两处全看那一点毛刺，差了不算错：
 * 正好压在「要到这里为止」上的最后一帧算不算进来；正好在源帧网格两格中间的往哪边吸。别的都要一样。回差了几处、末尾差几个字节
 */
function tie(a, b, A) {
  const [x, y] = [a, b].map(s => JSON.parse(s)), [long, short] = x[9].length > y[9].length ? [x[9], y[9]] : [y[9], x[9]], step = A.tx.frameNs * A.ts / 1e9 || 0;
  if (JSON.stringify(x.slice(0, 9)) !== JSON.stringify(y.slice(0, 9)) || long.length > short.length + 1) return null;
  const moved = short.filter((u, j) => u[0] !== long[j][0]).length, extra = long[short.length];
  if (moved > 24 || short.some((u, j) => u[1] !== long[j][1] || u[2] !== long[j][2] || (u[0] !== long[j][0] && Math.abs(Math.abs(u[0] - long[j][0]) - step) > 1))) return null;
  if (extra && Math.abs(extra[0] - (x[7] + x[8] * 1536 + 256 + 3072)) > step + 1) return null;
  return { count: moved + (extra ? 1 : 0), bytes: extra ? extra[2] : 0 };
}

/** Swift 出的一份份记录（字节）和 JS 逐字节比。bad 是空的就全一样 */
export async function differ(X, file, bytes) {
  const got = new Map(records.read(bytes)), r = { bad: [], idx: null, got, refused: '', records: 0, bytes: 0, ties: 0 }, left = new Set(got.keys());
  try { r.idx = await index(X, file); } catch (e) { r.refused = e.message; }
  if (r.refused || got.has('error')) {
    if (!r.refused || !got.has('error')) r.bad.push(`JS ${r.refused || '打得开'}，Swift ${got.get('error') || '打得开'}`);
    return r;
  }
  const [a, b] = [theirs(r.idx), ours(JSON.parse(got.get('index')))].map(x => JSON.stringify(x));
  if (a !== b) r.bad.push(`索引\n    js    ${a}\n    swift ${b}`);
  left.delete('index');
  let odd = null;
  for await (const [key, d] of dump(X, file, r.idx)) {
    const want = Buffer.from(d), have = got.get(key), m = /^t(\d+)\.\d+\.(job|payload)$/.exec(key);
    left.delete(key);
    r.records++;
    r.bytes += want.length;
    if (have?.equals(want)) continue;
    if (have && m?.[2] === 'job' && (odd = tie(have.toString(), want.toString(), r.idx.audio[m[1]]))) { r.ties += odd.count; continue; }
    if (have && m?.[2] === 'payload' && Math.abs(have.length - want.length) === odd?.bytes && have.subarray(0, want.length).equals(want.subarray(0, have.length))) continue;
    let i = 0;
    while (have && i < have.length && i < want.length && have[i] === want[i]) i++;
    const near = x => (/\.(mp4|m4s|payload)$|^init/.test(key) ? x?.subarray(Math.max(0, i - 8), i + 24).toString('hex') : JSON.stringify(x?.subarray(Math.max(0, i - 80), i + 80).toString()));
    r.bad.push(`${key}：第 ${i} 字节起不一样（js ${want.length}，swift ${have?.length ?? '没有'}）\n    js    ${near(want)}\n    swift ${near(have)}`);
  }
  if (left.size) r.bad.push(`Swift 多出 ${[...left].join(' ')}`);
  return r;
}

export const records = {
  write(list) {
    const word = n => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };
    return Buffer.concat(list.flatMap(([n, d]) => { const a = Buffer.from(n), b = Buffer.from(d); return [word(a.length), a, word(b.length), b]; }));
  },
  read(b) {
    const out = [];
    for (let p = 0; p < b.length;) {
      const n = b.readUInt32BE(p), name = b.toString('utf8', p + 4, p + 4 + n), m = b.readUInt32BE(p + 4 + n);
      out.push([name, b.subarray(p + 8 + n, p + 8 + n + m)]);
      p += 8 + n + m;
    }
    return out;
  },
};

/** 视频轨分片里的每一帧：解码时刻、显示时刻减它、标志、内容 */
export function frames(b) {
  const out = [], boxes = (from, to) => { const l = []; for (let p = from; p < to; p += b.readUInt32BE(p)) l.push({ type: b.toString('latin1', p + 4, p + 8), at: p, data: p + 8, end: p + b.readUInt32BE(p) }); return l; };
  for (const moof of boxes(0, b.length)) if (moof.type === 'moof') for (const t of boxes(moof.data, moof.end)) if (t.type === 'traf') {
    const { tfhd, tfdt, trun } = Object.fromEntries(boxes(t.data, t.end).map(k => [k.type, k.data]));
    if (b.readUInt32BE(tfhd + 4) !== 1) continue;
    let time = Number(b.readBigUInt64BE(tfdt + 4)), at = moof.at + b.readInt32BE(trun + 8);
    for (let i = 0, p = trun + 12; i < b.readUInt32BE(trun + 4); i++, p += 16) {
      const size = b.readUInt32BE(p + 4);
      out.push({ time, flags: b.readUInt32BE(p + 8), offset: b.readInt32BE(p + 12), data: b.subarray(at, at + size) });
      time += b.readUInt32BE(p);
      at += size;
    }
  }
  return out;
}

export const inside = (X, code) => vm.runInContext(code, X);
