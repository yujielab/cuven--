// 拆、拼 MKV：把一个规矩的文件换成各种少见但合法的写法（lacing、BlockGroup、尺寸未知的簇、头部剥离、没有字幕索引……），
// 编码一次就能测很多种封装。只认 mkvmerge / ffmpeg 写出来的文件，坏文件不归它管
import zlib from 'node:zlib';

export const ID = { EBML: 0x1A45DFA3, Segment: 0x18538067, SeekHead: 0x114D9B74, Info: 0x1549A966, Tracks: 0x1654AE6B, Cues: 0x1C53BB6B,
  Cluster: 0x1F43B675, Tags: 0x1254C367, TrackEntry: 0xAE, TrackNumber: 0xD7, TrackType: 0x83, CodecID: 0x86, CodecPrivate: 0x63A2,
  DefaultDuration: 0x23E383, ContentEncodings: 0x6D80, Timestamp: 0xE7, SimpleBlock: 0xA3, BlockGroup: 0xA0, Block: 0xA1, BlockDuration: 0x9B,
  ReferenceBlock: 0xFB, Void: 0xEC, CRC: 0xBF, Position: 0xA7, PrevSize: 0xAB, TimestampScale: 0x2AD7B1, Duration: 0x4489 };

/** SplitMix32：给定种子每次都一样 */
export function dice(seed) {
  let s = seed >>> 0;
  const r = () => { s = (s + 0x9E3779B9) >>> 0; let z = s; z = Math.imul(z ^ (z >>> 16), 0x21F0AAAD); z = Math.imul(z ^ (z >>> 15), 0x735A2D97); return ((z ^ (z >>> 15)) >>> 0) / 4294967296; };
  return { num: r, int: n => Math.floor(r() * n), hit: p => r() < p, pick: a => a[Math.floor(r() * a.length)] };
}

function vint(b, p, raw) {
  const n = Math.clz32(b[p]) - 23;
  let v = raw ? b[p] : b[p] & (0xFF >> n), ones = (b[p] & (0xFF >> n)) === (0xFF >> n);
  for (let i = 1; i < n; i++) { v = v * 256 + b[p + i]; ones = ones && b[p + i] === 255; }
  return [!raw && ones ? -1 : v, n];
}
const TOP = new Set([ID.SeekHead, ID.Info, ID.Tracks, ID.Cues, ID.Cluster, ID.Tags]);
export function* walk(b, from = 0, to = b.length) {
  for (let p = from; p < to;) {
    const [id, a] = vint(b, p, true), [size, c] = vint(b, p + a), data = p + a + c;
    let end = size < 0 ? to : Math.min(to, data + size);
    // 尺寸未知的簇：到下一个顶层元素为止
    if (size < 0 && id === ID.Cluster) for (const k of walk(b, data, to)) if (TOP.has(k.id)) { end = k.at; break; }
    yield { id, at: p, data, end };
    p = end;
  }
}
const uint = (b, e) => { let v = 0; for (let i = e.data; i < e.end; i++) v = v * 256 + b[i]; return v; };

/** 一个块 → 轨道、相对时间、标志、几帧 */
function block(b, e) {
  const [track, n] = vint(b, e.data), h = e.data + n, flags = b[h + 2], lace = (flags >> 1) & 3;
  let p = h + 3;
  const frames = [];
  if (!lace) frames.push(b.subarray(p, e.end));
  else {
    const count = b[p++] + 1, sizes = [];
    if (lace === 1) for (let i = 1; i < count; i++) { let s = 0, x; do { x = b[p++]; s += x; } while (x === 255); sizes.push(s); }
    if (lace === 3) for (let i = 1, last = 0; i < count; i++) {
      const [v, k] = vint(b, p, true), body = v - 2 ** (7 * k);
      last = i === 1 ? body : last + body - (2 ** (7 * k - 1) - 1);
      p += k;
      sizes.push(last);
    }
    if (lace === 2) for (let i = 1; i < count; i++) sizes.push((e.end - p) / count);
    for (const s of sizes) { frames.push(b.subarray(p, p + s)); p += s; }
    frames.push(b.subarray(p, e.end));
  }
  return { track, rel: b.readInt16BE(h), flags, frames };
}

export function read(b) {
  const film = { tracks: [], blocks: [], scale: 1000000, duration: 0 };
  const segment = [...walk(b)].find(e => e.id === ID.Segment);
  for (const e of walk(b, segment.data, segment.end)) {
    if (e.id === ID.Info) for (const c of walk(b, e.data, e.end)) {
      if (c.id === ID.TimestampScale) film.scale = uint(b, c);
      if (c.id === ID.Duration) film.duration = c.end - c.data === 4 ? b.readFloatBE(c.data) : b.readDoubleBE(c.data);
    }
    if (e.id === ID.Tracks) for (const t of walk(b, e.data, e.end)) {
      if (t.id !== ID.TrackEntry) continue;
      const kids = [...walk(b, t.data, t.end)].map(c => ({ id: c.id, data: b.subarray(c.data, c.end) }));
      const num = id => kids.find(c => c.id === id)?.data.reduce((v, x) => v * 256 + x, 0) ?? 0;
      film.tracks.push({ kids, number: num(ID.TrackNumber), type: num(ID.TrackType), codec: kids.find(c => c.id === ID.CodecID).data.toString() });
    }
    if (e.id !== ID.Cluster) continue;
    let time = 0;
    for (const c of walk(b, e.data, e.end)) {
      if (c.id === ID.Timestamp) time = uint(b, c);
      let x, duration = -1, key;
      if (c.id === ID.SimpleBlock) { x = block(b, c); key = !!(x.flags & 0x80); }
      if (c.id === ID.BlockGroup) {
        key = true;
        for (const g of walk(b, c.data, c.end)) {
          if (g.id === ID.Block) x = block(b, g);
          if (g.id === ID.BlockDuration) duration = uint(b, g);
          if (g.id === ID.ReferenceBlock) key = false;
        }
      }
      if (x) film.blocks.push({ track: x.track, time: time + x.rel, key, duration, frames: x.frames });
    }
  }
  return film;
}

// ── 拼 ──

const bytes = (v, n) => { const o = Buffer.alloc(n); for (let i = n - 1; i >= 0; i--) { o[i] = v % 256; v = Math.floor(v / 256); } return o; };
const small = v => { let n = 1; while (v >= 256 ** n) n++; return bytes(v, n); };
/** 尺寸字段：n 个字节；v 是 -1 = 未知 */
function size(v, n = 0) {
  if (!n) { n = 1; while (v >= 2 ** (7 * n) - 1) n++; }
  const o = v < 0 ? Buffer.alloc(n, 255) : bytes(v, n);
  o[0] = v < 0 ? 0xFF >> (n - 1) : o[0] | 0x80 >> (n - 1);
  return o;
}
export const el = (id, data, n) => Buffer.concat([small(id), size(data.length, n), data]);
export const num = (id, v, n) => el(id, n ? bytes(v, n) : small(v));

function laced(frames, mode) {
  const n = frames.length - 1, head = [Buffer.from([n])];
  if (mode === 1) for (let i = 0; i < n; i++) { const s = frames[i].length; head.push(Buffer.alloc(Math.floor(s / 255), 255), Buffer.from([s % 255])); }
  if (mode === 3) for (let i = 0; i < n; i++) {
    const s = frames[i].length;
    if (!i) { head.push(size(s)); continue; }
    const d = s - frames[i - 1].length;
    let k = 1;
    while (Math.abs(d) > 2 ** (7 * k - 1) - 2) k++;
    const o = bytes(d + 2 ** (7 * k - 1) - 1, k);
    o[0] |= 0x80 >> (k - 1);
    head.push(o);
  }
  return Buffer.concat([...head, ...frames]);
}

/** 各帧开头相同的几个字节 */
function prefix(frames, most = 6) {
  let n = frames.length ? Math.min(most, ...frames.map(f => f.length)) : 0;
  for (const f of frames) for (let i = 0; i < n; i++) if (f[i] !== frames[0][i]) n = i;
  return n > 0 ? Buffer.from(frames[0].subarray(0, n)) : null;
}

/**
 * o 里写要哪种写法（不写就是最规矩的）：
 *   lace {轨道类型: 1 xiph | 2 固定 | 3 ebml}、groups（0…1，用 BlockGroup 的比例）、strip [轨道类型]、zlib（字幕）、encrypted（视频）
 *   unknown（簇的尺寸未知；'segment' 连 Segment 也是）、relative（Cues 里写不写块的位置）、subCues（字幕有没有索引；'time' = 只写到簇）
 *   cues 'front' | 'end' | 'second'（登记在第二个 SeekHead 里）| 'lost'（哪儿都没登记）| 'none'、noise（夹 Void、CRC-32、PrevSize…）
 *   opens（哪条轨的关键帧开新簇，不写就是头一条视频轨）、additions 'first' | 'last'（每个组都带附加数据，排在块前面还是后面）、shift（整体后移，单位 ms）、scale（时间单位换成几纳秒）、jitter（视频时间戳抖一抖，ms）、gaps（音频丢几帧）、blocks（一个簇最多几个块）、attach（附件多大）、pad（每个簇里垫多少）、track(t) 改轨道
 */
export function write(film, o = {}, seed = 1) {
  const d = dice(seed), relative = o.relative ?? true;
  const tracks = film.tracks.map(t => ({ ...t, kids: t.kids.filter(k => k.id !== ID.ContentEncodings), strip: null }));
  let list = film.blocks.map(b => ({ ...b }));
  for (const t of tracks) {
    const encode = (algo, settings) => t.kids.push({ id: ID.ContentEncodings, data: el(0x6240, Buffer.concat([num(0x5031, 0), num(0x5032, 1), num(0x5033, 0),
      el(0x5034, Buffer.concat([num(0x4254, algo), ...(settings ? [el(0x4255, settings)] : [])]))])) });
    const mine = list.filter(b => b.track === t.number);
    if (o.strip?.includes(t.type)) {
      const p = prefix(mine.flatMap(b => b.frames));
      if (p) { encode(3, p); for (const b of mine) b.frames = b.frames.map(f => f.subarray(p.length)); }
    } else if (o.zlib && t.type === 17) {
      encode(0);
      for (const b of mine) b.frames = b.frames.map(f => zlib.deflateSync(f, { level: d.int(10), strategy: d.pick([0, 4]) }));
    }
    if (o.encrypted && t.type === 1) t.kids.push({ id: ID.ContentEncodings, data: el(0x6240, Buffer.concat([num(0x5033, 1), el(0x5035, num(0x47E1, 5))])) });
    o.track?.(t, { num, small });
  }
  const type = Object.fromEntries(tracks.map(t => [t.number, t.type])), main = tracks.find(t => t.type === 1)?.number;
  if (o.gaps) list = list.filter((b, i) => type[b.track] !== 2 || i < 20 || !d.hit(0.03));
  if (o.jitter) for (const b of list) if (type[b.track] === 1) b.time += d.int(o.jitter * 2 + 1) - o.jitter;
  for (const b of list) b.time = Math.max(0, b.time + (o.shift || 0));
  const scale = o.scale || film.scale, unit = film.scale / scale;
  if (unit !== 1) for (const b of list) { b.time = Math.round(b.time * unit); if (b.duration > 0) b.duration = Math.round(b.duration * unit); }
  // lacing：同一条轨连着的几块并成一块（时间是第一帧的）
  if (o.lace) {
    const open = {}, out = [];
    for (const b of list) {
      const mode = o.lace[type[b.track]], p = open[b.track];
      if (mode && p && p.frames.length < p.most && (mode !== 2 || p.frames[0].length === b.frames[0].length) && b.frames.length === 1) { p.frames.push(b.frames[0]); continue; }
      if (mode && b.frames.length === 1) { b.frames = [...b.frames]; b.most = 1 + d.int(8); open[b.track] = b; }
      out.push(b);
    }
    list = out;
  }

  const head = el(ID.EBML, Buffer.concat([num(0x4286, 1), num(0x42F7, 1), num(0x42F2, 4), num(0x42F3, 8), el(0x4282, Buffer.from(o.docType || 'matroska')),
    num(0x4287, 4), num(0x4285, 2)]));
  const noise = () => o.noise && d.hit(0.15) ? [el(ID.Void, Buffer.alloc(d.int(300)))] : [];
  const duration = Buffer.alloc(8);
  duration.writeDoubleBE((film.duration + (o.shift || 0)) * unit);
  const info = el(ID.Info, Buffer.concat([num(ID.TimestampScale, scale), ...(o.noDuration ? [] : [el(ID.Duration, duration)]), el(0x4D80, Buffer.from('t')), el(0x5741, Buffer.from('t'))]));
  // 附件（字体、封面）常有几 MB，夹在轨道和第一个簇之间
  const table = Buffer.concat([el(ID.Tracks, Buffer.concat(tracks.map(t => el(ID.TrackEntry, Buffer.concat(t.kids.map(k => el(k.id, k.data))))))), ...(o.attach ? [el(0x1941A469, Buffer.alloc(o.attach, 0xA3))] : [])]);

  // 簇
  const clusters = [], points = [];
  let cur = null, blocks = 0;
  const wide = () => (o.noise && d.hit(0.3) ? 4 + d.int(5) : 0);
  for (const b of list) {
    const isKey = b.track === main && b.key;
    const full = cur && (blocks >= (o.blocks || 400) || Math.abs(b.time - cur.time) > 30000 || (o.unaligned ? d.hit(0.01) : b.track === (o.opens ?? main) && b.key));
    if (!cur || full) { cur = { time: b.time, parts: [], size: 0 }; clusters.push(cur); blocks = 0;
      if (o.noise && d.hit(0.5)) add(el(ID.CRC, Buffer.alloc(4)));
      add(num(ID.Timestamp, b.time, d.pick([0, 4, 8])));
      if (o.noise && d.hit(0.5)) add(num(ID.PrevSize, 1234, 4));
      if (o.pad) add(el(ID.Void, Buffer.alloc(o.pad)));
    }
    for (const n of noise()) add(n);
    blocks++;
    // 原来就 lace 好的块长度多半不一样，写不成「固定大小」
    let mode = b.frames.length > 1 ? o.lace?.[type[b.track]] || 3 : 0;
    if (mode === 2 && b.frames.some(f => f.length !== b.frames[0].length)) mode = 1;
    const group = b.duration >= 0 || d.hit(o.groups || 0);
    const body = Buffer.concat([size(b.track, d.hit(0.05) ? 2 : 0), Buffer.from([0, 0, (group || !b.key ? 0 : 0x80) | mode << 1]), mode ? laced(b.frames, mode) : b.frames[0]]);
    body.writeInt16BE(b.time - cur.time, body.length - (mode ? laced(b.frames, mode).length : b.frames[0].length) - 3);
    const at = cur.size;
    if (!group) add(el(ID.SimpleBlock, body, wide()));
    else {
      const kids = [el(ID.Block, body, wide()), ...(b.duration >= 0 ? [num(ID.BlockDuration, b.duration)] : []), ...(b.key ? [] : [el(ID.ReferenceBlock, Buffer.from([0xD8]))])];
      // 附加数据里放一串像「块」元素的字节：认块只能按层级走，不能扫。
      // 放在块前面的要短：Worker 只在组的头 48 字节里找块（additions = 'first' 时不管它，专门测 Swift）
      if ((o.noise && d.hit(0.3)) || o.additions) {
        const at = o.additions === 'first' ? 0 : o.additions ? 1 : d.int(kids.length + 1);
        kids.splice(at, 0, el(0x75A1, el(0xA6, Buffer.concat([num(0xEE, 1), el(0xA5, Buffer.alloc(o.additions ? 200 : d.int(at ? 60 : 20), 0xA1))]))));
      }
      add(el(ID.BlockGroup, Buffer.concat(kids), wide()));
    }
    const cue = isKey ? !(o.fewCues && points.length && d.hit(0.5)) : type[b.track] === 17 && (o.subCues ?? true);
    if (cue) points.push({ time: b.time, track: b.track, cluster: clusters.length - 1, at: relative && (isKey || o.subCues !== 'time') ? at : -1,
      duration: b.duration >= 0 && d.hit(0.7) ? b.duration : -1 });
  }
  function add(x) { cur.parts.push(x); cur.size += x.length; }

  const built = clusters.map(c => Buffer.concat([small(ID.Cluster), o.unknown ? size(-1, d.pick([1, 8])) : size(c.size, d.pick([0, 4, 8])), ...c.parts]));
  points.sort((x, y) => x.time - y.time);
  /** base：第一个簇在 Segment 里的位置。位置都是定长写的：先拿 0 量一遍多长也行 */
  const cues = base => {
    const place = [];
    for (const b of built) { place.push(base); base += b.length; }
    return el(ID.Cues, Buffer.concat(points.map(p => el(0xBB, Buffer.concat([num(0xB3, p.time, 4), el(0xB7, Buffer.concat([num(0xF7, p.track),
      num(0xF1, place[p.cluster], 5), ...(p.at >= 0 ? [num(0xF0, p.at, 4)] : []), ...(p.duration >= 0 ? [num(0xB2, p.duration, 3)] : [])]))])))));
  };
  const seek = pairs => el(ID.SeekHead, Buffer.concat(pairs.map(([id, at]) => el(0x4DBB, Buffer.concat([el(0x53AB, small(id)), num(0x53AC, at, 6)])))), 4);
  const sum = list => list.reduce((n, x) => n + x.length, 0);
  const where = o.cues || 'end', gap = o.noise ? [el(ID.Void, Buffer.alloc(100 + d.int(5000)))] : [], tags = el(ID.Tags, Buffer.alloc(0));
  let all;
  if (where === 'front') {
    const at = sum([seek([[ID.Cues, 0]]), ...gap, info, table]);
    all = [seek([[ID.Cues, at]]), ...gap, info, table, cues(at + cues(0).length), ...built, tags];
  } else {
    // 开头的 SeekHead 登记 Info、Tracks，再加 Cues（或者只指向文件尾的第二个 SeekHead）
    const listed = where === 'end' || where === 'second', n = sum([seek(Array(listed ? 3 : 2).fill([ID.Cues, 0])), ...gap]);
    const base = n + sum([info, table]), end = base + sum(built), c = cues(base);
    const first = [[ID.Info, n], [ID.Tracks, n + info.length], ...(where === 'end' ? [[ID.Cues, end]] : where === 'second' ? [[ID.SeekHead, end + c.length]] : [])];
    all = [seek(first), ...gap, info, table, ...built, ...(where === 'none' ? [] : [c]), ...(where === 'second' ? [seek([[ID.Cues, end]])] : []), ...(where === 'lost' ? [] : [tags])];
  }
  return Buffer.concat([head, small(ID.Segment), o.unknown === 'segment' ? size(-1, 8) : size(sum(all), 8), ...all]);
}
