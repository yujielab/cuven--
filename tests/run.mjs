// 回归测试：node tests/run.mjs（先跑一次 tests/make-samples.sh 生成样片）
import fs from 'node:fs';
import crypto from 'node:crypto';
import path from 'node:path';
import http from 'node:http';
import { execFileSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import * as H from './harness.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const S = f => path.join(H.SAMPLES, f);
const OUT = path.join(HERE, 'out');
let pass = 0, fail = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log('  ✓', msg); } else { fail++; console.log('  ✗', msg); } };
const ff = (args, opts = {}) => execFileSync('ffmpeg', ['-v', 'error', ...args], { maxBuffer: 1 << 30, ...opts });
const probe = (file, sel) => JSON.parse(execFileSync('ffprobe', ['-v', 'error', '-select_streams', sel, '-show_packets',
  '-show_data_hash', 'MD5', '-show_entries', 'packet=pts,dts,flags,data_hash:stream=time_base', '-show_streams',
  '-of', 'json', file], { maxBuffer: 1 << 30 }).toString());

/** 源轨与输出轨逐包比对：数据哈希、关键帧、PTS（输出整体 +10s） */
function samePackets(src, ssel, out, osel, label, ptsTol = 0.001) {
  const a = probe(src, ssel), b = probe(out, osel);
  const ta = eval(a.streams[0].time_base), tb = eval(b.streams[0].time_base);
  const A = a.packets, B = b.packets;
  let hash = 0, keys = 0, worst = 0, mono = true, order = true;
  for (let i = 0; i < Math.min(A.length, B.length); i++) {
    if (A[i].data_hash !== B[i].data_hash) hash++;
    if (A[i].flags[0] !== B[i].flags[0]) keys++;
    worst = Math.max(worst, Math.abs((B[i].pts * tb - 10) - A[i].pts * ta));
    if (i && +B[i].dts <= +B[i - 1].dts) mono = false;
    if (+B[i].dts > +B[i].pts) order = false;
  }
  ok(A.length === B.length && !hash && !keys && worst <= ptsTol && mono && order,
    `${label}: ${B.length}/${A.length} 包，哈希不符 ${hash}，关键帧不符 ${keys}，最大 ΔPTS ${(worst * 1000).toFixed(2)}ms，DTS 单调 ${mono}，DTS≤PTS ${order}`);
}

console.log('\n■ 杜比视界 RPU（dovi_tool 测试向量）');
{
  const X = await H.internals();
  const rd = f => { const d = new Uint8Array(fs.readFileSync(S('dovi/' + f))); return d.subarray(4); };
  const eq = (x, y) => x.length === y.length && x.every((v, i) => v === y[i]);
  for (const f of ['fel_orig.bin', 'mel_orig.bin', 'profile5.bin', 'profile8.bin']) {
    const R = X.dvRpuParse(X.nalUnescape(rd(f)));
    ok(eq(X.nalEscape(X.dvRpuWrite(R)), rd(f)), `${f} 解析→重写逐字节一致（profile ${X.dvRpuProfile(R.H)}）`);
  }
  let R = X.dvRpuParse(X.nalUnescape(rd('mel_orig.bin'))); X.dvRpuTo81(R, true);
  ok(eq(X.nalEscape(X.dvRpuWrite(R)), rd('mel_to_81.bin')), 'MEL → 8.1 与 dovi_tool 输出逐字节一致');
  R = X.dvRpuParse(X.nalUnescape(rd('fel_orig.bin'))); X.dvRpuTo81(R, false);
  ok(eq(X.nalEscape(X.dvRpuWrite(R)), rd('fel_to_81.bin')), 'FEL → 8.1（保留映射）与 dovi_tool 输出逐字节一致');
}

console.log('\n■ 管线提效：杜比视界转换复用、分片出口不再整段拷贝、令牌复核');
{
  const X = await H.internals();
  const rd = f => new Uint8Array(fs.readFileSync(S('dovi/' + f))).subarray(4);
  const nal = f => { const p = rd(f), n = new Uint8Array(p.length + 2); n[0] = 0x7C; n[1] = 0x01; n.set(p, 2); return n; };
  const eq = (x, y) => x.length === y.length && x.every((v, i) => v === y[i]);
  const fel = nal('fel_orig.bin'), mel = nal('mel_orig.bin');
  const a = X.dvRpuMemo(fel), b = X.dvRpuMemo(new Uint8Array(fel)), c = X.dvRpuMemo(mel), d = X.dvRpuMemo(fel);
  ok(a === b && eq(a, X.dvConvertRpuNal(fel)) && eq(c, X.dvConvertRpuNal(mel)) && !eq(a, c) && eq(d, a),
    '杜比视界：相邻帧同一份 RPU 直接复用上一次的转换结果；换了 RPU 就重新转；结果与逐帧转换逐字节一致');
  const big = new Uint8Array(40000).fill(7), mid = new Uint8Array(9000).fill(3);
  const small = [1, 2, 3].map(n => new Uint8Array(500).fill(n));
  const parts = [small[0], big, small[1], small[2], mid, mid, mid, mid, mid, mid, mid, mid, big];
  const ch = X.hlsChunks(parts);
  ok(eq(X.hlsConcat(ch), X.hlsConcat(parts)) && ch.filter(x => x === big).length === 2 && ch.length < parts.length,
    `分片出口：拼回来逐字节一致；≥ 16KB 的切片原样交出（不拷贝），零碎的攒成块（${parts.length} 片 → ${ch.length} 块）`);
}
{
  const f = '/Movies/avc_zsub.mkv';
  const good = H.token(f);
  const r1 = await H.call(`/hls/${good}/master.m3u8`);
  const [e0, s0, p0] = good.split('.');
  const forged = `${e0}.${(s0[0] === 'a' ? 'b' : 'a') + s0.slice(1)}.${p0}`;
  const r2 = await H.call(`/hls/${forged}/master.m3u8`);
  const exp = Math.floor(Date.now() / 1000) - 10;
  const old = `${exp}.${crypto.createHmac('sha256', H.SECRET).update(`${f}|${exp}`).digest('hex')}.${Buffer.from(f).toString('base64url')}`;
  const r3 = await H.call(`/hls/${old}/master.m3u8`);
  const r4 = await H.call(`/hls/${good}/master.m3u8`);
  ok(r1.status === 200 && r4.status === 200 && r2.status === 401 && r3.status === 401,
    `HLS 令牌验过一次就记住：同一个令牌照常放行（${r4.status}）；改了签名的（${r2.status}）、过期的（${r3.status}）照样拒`);
}

console.log('\n■ 备选音轨顺路：视频那一遍把正在听的备选音轨一起切好，同一段字节只读一遍');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const f = '/Movies/hdr10_multi.mkv';
  const base = `/hls/${H.token(f)}/`;
  const get = async u => Buffer.from(await (await H.call(base + u)).arrayBuffer());
  await settle(); caches.default.m.clear();
  const m = await (await H.call(base + 'master.m3u8')).text();
  const idh = /\n([^/\n]+)\/v\.m3u8/.exec(m)[1];
  const n = ((await (await H.call(`${base}${idh}/v.m3u8`)).text()).match(/\.m4s/g) || []).length;
  // 参照：不走缓存（HLS_PREFETCH=0）时的老路径 —— 这条音轨自己把每段字节读一遍
  H.env.HLS_PREFETCH = '0';
  const ref = [];
  const b0 = H.stats.bytes;
  for (let k = 0; k < n; k++) ref.push(await get(`${idh}/a1/${k}.m4s`));
  for (let k = 0; k < n; k++) await get(`${idh}/v/${k}.m4s`);
  const solo = H.stats.bytes - b0;
  delete H.env.HLS_PREFETCH;
  await settle(); caches.default.m.clear();
  // 像播放器那样：视频段与这条备选音轨的同一段一起要
  const b1 = H.stats.bytes;
  const got = [];
  for (let k = 0; k < n; k++) {
    const [, a] = await Promise.all([get(`${idh}/v/${k}.m4s`), get(`${idh}/a1/${k}.m4s`)]);
    got.push(a);
  }
  await settle();
  const both = H.stats.bytes - b1;
  ok(got.length === n && got.every((b, k) => b.equals(ref[k])), `备选音轨 ${n} 段：顺路切出来的与这条音轨自己读出来的逐字节一致`);
  ok(both < solo * 0.75, `同样一路视频 + 备选音轨，从 Dropbox 读的字节 ${(solo / 1048576).toFixed(1)} MB → ${(both / 1048576).toFixed(1)} MB`);
  await settle(); caches.default.m.clear();
}

console.log('\n■ HEVC HDR10 + 全套音轨 / 字幕');
{
  const r = await H.dump('/Movies/hdr10_multi.mkv', path.join(OUT, 'multi'));
  const o = f => path.join(OUT, 'multi', f);
  ok(/VIDEO-RANGE=PQ/.test(r.master) && /CODECS="hvc1\.2\.4\.L63\.90,ec-3,ac-3,mp4a\.40\.2,fLaC"/.test(r.master), '主列表：PQ、编解码串');
  ok((r.master.match(/TYPE=SUBTITLES/g) || []).length === 4 && (r.master.match(/TYPE=SUBTITLES[^\n]*DEFAULT=YES/g) || []).length === 1,
    '字幕组：2 内封 + 2 外挂，只有一个默认');
  samePackets(S('hdr10_multi.mkv'), 'v:0', o('v.mp4'), 'v:0', 'HEVC 视频');
  samePackets(S('hdr10_multi.mkv'), 'a:0', o('v.mp4'), 'a:0', 'E-AC-3（复用）');
  samePackets(S('hdr10_multi.mkv'), 'a:1', o('a1.mp4'), 'a:0', 'AC-3');
  samePackets(S('hdr10_multi.mkv'), 'a:2', o('a2.mp4'), 'a:0', 'AAC（ffprobe 按 21ms 累加 lacing 时间，容差 2.1ms）', 0.0021);
  samePackets(S('hdr10_multi.mkv'), 'a:3', o('a3.mp4'), 'a:0', 'FLAC');
  const vtt = fs.readdirSync(o('')).filter(f => f.startsWith('s1_')).map(f => fs.readFileSync(o(f), 'utf8')).join('\n');
  ok(vtt.includes('line:8%') && vtt.includes('<i>斜体</i>第三句') && vtt.includes('第二句，逗号, 测试')
    && vtt.includes('X-TIMESTAMP-MAP=MPEGTS:900000'), 'ASS → WebVTT（\\an8 置顶、斜体、正文逗号、时间映射）');
}

console.log('\n■ 杜比视界片源');
for (const [f, re] of [['dv81', /CODECS="hvc1[^"]*",SUPPLEMENTAL-CODECS="dvh1\.08\.03\/db1p"/], ['dv5', /CODECS="dvh1\.05\.03,ec-3"/],
  ['dv7', /CODECS="hvc1[^"]*",SUPPLEMENTAL-CODECS="dvh1\.08\.03\/db1p"/]]) {
  const r = await H.dump(`/Movies/${f}.mkv`, path.join(OUT, f));
  ok(re.test(r.master) && /VIDEO-RANGE=PQ/.test(r.master), `${f}: 信令 ${re.exec(r.master)?.[0]}`);
}
{
  const X = await H.internals();
  const hevc = ff(['-i', path.join(OUT, 'dv7', 'v.mp4'), '-map', '0:v', '-c', 'copy', '-bsf:v', 'hevc_mp4toannexb', '-f', 'hevc', '-']);
  let el = 0, p8 = 0, bad = 0;
  const st = [];
  for (let i = 0; i + 3 < hevc.length; i++) if (hevc[i] === 0 && hevc[i + 1] === 0 && hevc[i + 2] === 1) { st.push(i + 3); i += 2; }
  st.forEach((s, k) => {
    const e = k + 1 < st.length ? st[k + 1] - 3 : hevc.length;
    const t = (hevc[s] >> 1) & 63;
    if (t === 63) el++;
    if (t === 62) { try { if (X.dvRpuProfile(X.dvRpuParse(X.dvRpuPayload(hevc.subarray(s, e))).H) === 8) p8++; else bad++; } catch { bad++; } }
  });
  ok(el === 0 && p8 === 288 && bad === 0, `P7 FEL → 8.1：增强层 NAL 剩 ${el}，profile 8 RPU ${p8}/288，失败 ${bad}`);
}

console.log('\n■ H.264 / AV1 / 字幕 / 异常');
{
  await H.dump('/Movies/avc_zsub.mkv', path.join(OUT, 'avc'));
  samePackets(S('avc_zsub.mkv'), 'v:0', path.join(OUT, 'avc', 'v.mp4'), 'v:0', 'H.264（B 帧金字塔）');
  const z = fs.readdirSync(path.join(OUT, 'avc')).filter(f => f.startsWith('s0_')).map(f => fs.readFileSync(path.join(OUT, 'avc', f), 'utf8')).join('');
  ok(z.includes('中文字幕 第一句'), 'zlib 压缩的内封 ASS 字幕');
  await H.dump('/Movies/av1_hdr.mkv', path.join(OUT, 'av1'));
  samePackets(S('av1_hdr.mkv'), 'v:0', path.join(OUT, 'av1', 'v.mp4'), 'v:0', 'AV1 10bit HDR10');
  const sc = await H.dump('/Movies/subscan.mkv', path.join(OUT, 'scan'));
  const sv = fs.readdirSync(path.join(OUT, 'scan')).filter(f => f.startsWith('s0_')).map(f => fs.readFileSync(path.join(OUT, 'scan', f), 'utf8')).join('');
  ok(sc.playlists.s0 && ['00:00:01.000', '00:00:05.000', '00:00:12.250', '00:00:21.000'].every(t => sv.includes(t)), '字幕没有 Cues 时扫描兜底');
  const nc = await H.call(`/hls/${H.token('/Movies/nocues.mkv')}/master.m3u8`);
  ok(nc.status === 422, `没有 Cues 的文件 → ${nc.status}`);
  const b = `/hls/${H.token('/Movies/hdr10_multi.mkv')}/`;
  // v25.50：接着放的带 ?t=秒：主列表多一行起点，先取的是那一段；不带、写错了、在头尾的和以前一模一样
  {
    const at = async q => (await (await H.call(b + 'master.m3u8' + q)).text());
    const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
    await settle(); caches.default.m.clear();
    const plain = await at('');
    await settle();
    const segs = () => [...caches.default.m.keys()].map(k => /seg2\/[^/]+\/v\/(\d+)$/.exec(k)).filter(Boolean).map(m => +m[1]).sort((x, y) => x - y);
    const first = segs();
    caches.default.m.clear();
    const later = await at('?t=13.5');
    await settle();
    ok(!plain.includes('EXT-X-START') && later.includes('\n#EXT-X-START:TIME-OFFSET=13.500\n') && later.replace('#EXT-X-START:TIME-OFFSET=13.500\n', '') === plain, '接着放：主列表只多一行起点');
    ok(first[0] === 0 && segs().length > 0 && !segs().includes(0), `接着放：先取的是断点那一段 ${first} → ${segs()}`);
    ok((await Promise.all(['?t=0', '?t=1', '?t=abc', '?t=99999', '?t=-5', '?t=1e3', '?t='].map(at))).every(x => x === plain), '写错的、开头的、片尾以后的不算');
  }
  ok((await H.call(b.replace(/\.([0-9a-f]{8})/, '.deadbeef') + 'master.m3u8')).status === 401, '错误签名 → 401');
  ok((await H.call(b + 'zzzz/v.m3u8')).status === 410, '过期播放列表 → 410');
  const idh = /\n([^/\n]+)\/v\.m3u8/.exec(await (await H.call(b + 'master.m3u8')).text())[1];
  const seq = [];
  for (let k = 0; k < 6; k++) seq.push(Buffer.from(await (await H.call(`${b}${idh}/v/${k}.m4s`)).arrayBuffer()));
  let same = true;
  for (const k of [4, 1, 5, 0, 3, 2]) if (!Buffer.from(await (await H.call(`${b}${idh}/v/${k}.m4s`)).arrayBuffer()).equals(seq[k])) same = false;
  ok(same, '乱序请求的分段与顺序请求逐字节一致');
}

console.log('\n■ 参数集：只在码流里 / 没有 CodecPrivate / Annex B 帧（HEVC、H.264、AV1）');
{
  const X = await H.internals();
  const box = (buf, type) => { const i = buf.indexOf(Buffer.from(type)); return i < 4 ? null : buf.subarray(i + 4, i - 4 + buf.readUInt32BE(i - 4)); };
  const codecOf = m => (/CODECS="([^",]+)/.exec(m) || [])[1];
  const ref = { hevc: codecOf((await H.dump('/Movies/hevc_rh.mkv', path.join(OUT, 'ps_ref_hevc'))).master),
    avc: codecOf((await H.dump('/Movies/avc_rh.mkv', path.join(OUT, 'ps_ref_avc'))).master) };
  for (const kind of ['hevc', 'avc']) {
    for (const v of ['inband', 'nopriv', 'annexb']) {
      const f = `${kind}_${v}`, dir = path.join(OUT, 'ps_' + f);
      const r = await H.dump(`/Movies/${f}.mkv`, dir);
      const mp4 = path.join(dir, 'v.mp4');
      const cfg = box(fs.readFileSync(mp4), kind === 'hevc' ? 'hvcC' : 'avcC');
      const p = kind === 'hevc' ? X.hevcParseHvcC(cfg) : X.avcParseAvcC(cfg);
      const have = kind === 'hevc' ? [32, 33, 34].every(t => p.nals.some(n => n.type === t)) : p.sps.length > 0 && p.pps.length > 0;
      const what = { inband: '参数集只在码流里', nopriv: '没有 CodecPrivate', annexb: 'Annex B 帧' }[v];
      ok(have && codecOf(r.master) === ref[kind],
        `${kind === 'hevc' ? 'HEVC' : 'H.264'} ${what}：重建的 ${kind === 'hevc' ? 'hvcC' : 'avcC'} 带齐参数集，CODECS 与标准文件一致（${codecOf(r.master)}）`);
      samePackets(S(`${kind}_rh.mkv`), 'v:0', mp4, 'v:0', `${kind === 'hevc' ? 'HEVC' : 'H.264'} ${what}：视频逐包一致${v === 'annexb' ? '（起始码转回长度前缀）' : ''}`);
      let err = '';
      try { ff(['-xerror', '-i', mp4, '-f', 'null', '-'], { stdio: ['ignore', 'ignore', 'pipe'] }); } catch (e) { err = String(e.stderr || e.message).slice(0, 160); }
      ok(!err, `${kind === 'hevc' ? 'HEVC' : 'H.264'} ${what}：ffmpeg 完整解码无错误${err ? '：' + err : ''}`);
    }
  }
  // AV1：没有 av1C、也没有 MKV 的 Colour —— av1C 与 PQ 都从序列头 OBU 里来
  {
    const refM = (await H.dump('/Movies/av1_hdr.mkv', path.join(OUT, 'ps_ref_av1'))).master;
    const r = await H.dump('/Movies/av1_nopriv.mkv', path.join(OUT, 'ps_av1_nopriv'));
    const mp4 = path.join(OUT, 'ps_av1_nopriv', 'v.mp4');
    const c1 = box(fs.readFileSync(mp4), 'av1C');
    ok(c1 && c1[0] === 0x81 && codecOf(r.master) === codecOf(refM) && /VIDEO-RANGE=PQ/.test(r.master),
      `AV1 没有 av1C 也没有 Colour：序列头里重建 av1C（${codecOf(r.master)}），仍判为 PQ（不会被当成 SDR 播得发灰）`);
    samePackets(S('av1_hdr.mkv'), 'v:0', mp4, 'v:0', 'AV1 没有 av1C：视频逐包一致');
  }
  // 凑不齐参数集：说清缺什么，而不是一句「暂不支持」
  const P = X.hlsParamConfig;
  let msg = '';
  try { P('hevc', { priv: null }, { video: [{ data: new Uint8Array([0, 0, 0, 3, 0x26, 0x01, 0xAF]) }] }); } catch (e) { msg = e.message; }
  ok(/缺 VPS \/ SPS \/ PPS/.test(msg), `参数集哪儿都找不到：报出缺了哪几个（${msg}）`);
  // 不支持的编码：说清是什么
  const u = X.hlsUnsupportedVideo;
  const vfw = new Uint8Array(40); vfw.set([0x57, 0x56, 0x43, 0x31], 16);       // 'WVC1'
  ok(/MPEG-2/.test(u({ codecId: 'V_MPEG2' })) && /VC-1/.test(u({ codecId: 'V_MS/VFW/FOURCC', priv: vfw })) && /VP9/.test(u({ codecId: 'V_VP9' })) && /VLC/.test(u({ codecId: 'V_VP9' })),
    '不支持的编码说清是什么（MPEG-2、VC-1、VP9……）和怎么办');
  // MP4 直连：hev1 只有带齐参数集才改名成 hvc1
  const entry = (cc, arrays) => {
    const e = new Uint8Array(200); e.set([...cc].map(c => c.charCodeAt(0)), 0); e[11] = 1;
    const hv = new Uint8Array(23 + arrays.length * 5); hv[22] = arrays.length;
    arrays.forEach((t, i) => hv.set([0x80 | t, 0, 1, 0, 0], 23 + i * 5));
    e.set([0, 0, 0, 8 + hv.length, 0x68, 0x76, 0x63, 0x43], 78); e.set(hv, 86);
    return e;
  };
  const full = entry('hev1', [32, 33, 34]), bare = entry('hev1', []);
  X.patchSafariMp4Buffer(full); X.patchSafariMp4Buffer(bare);
  ok(String.fromCharCode(...full.subarray(0, 4)) === 'hvc1' && String.fromCharCode(...bare.subarray(0, 4)) === 'hev1',
    'MP4 直连：hvcC 带齐参数集的 hev1 改名 hvc1；参数集只在码流里的不改（改了苹果反而拒播）');
}

console.log('\n■ 管线：并行窗口、边缘缓存预取、半路失败不落半截、字幕借道');
{
  const settle = () => Promise.all(H.pending.splice(0));
  const clear = async () => { await settle(); caches.default.m.clear(); };
  const ids = async b => /\n([^/\n]+)\/v\.m3u8/.exec(await (await H.call(b + 'master.m3u8')).text())[1];
  const file = '/Movies/hdr10_multi.mkv', b = `/hls/${H.token(file)}/`;
  const seg = async (idh, k, host) => Buffer.from(await (await H.call(`${b}${idh}/v/${k}.m4s`, 'GET', {}, host)).arrayBuffer());
  const segKeys = k => [...caches.default.m.keys()].filter(x => x.includes('/seg2/') && x.endsWith(`/v/${k}`) === false && x.includes(`/v/${k}/`));
  const fetchedFor = k => H.stats.ranges.filter(r => starts[k].has(r[1])).length;

  // 参照：关掉预取、默认窗口，逐段现取；顺手记下每段回源的起点
  H.env.HLS_PREFETCH = '0';
  await clear();
  const idh = await ids(b);
  await settle();
  const ref = [], starts = [];
  for (let k = 0; k < 5; k++) {
    H.stats.ranges.length = 0;
    ref.push(await seg(idh, k));
    await settle();
    starts.push(new Set(H.stats.ranges.map(r => r[1])));
  }
  let same = true;
  for (const w of ['1', '5']) {
    H.env.HLS_WINDOW = w;
    await clear();
    for (let k = 0; k < 5; k++) if (!(await seg(idh, k)).equals(ref[k])) same = false;
  }
  delete H.env.HLS_WINDOW;
  ok(same, '并行窗口 1 / 3 / 5 产出的分段逐字节一致');
  delete H.env.HLS_PREFETCH;

  // 第 k 段取完 → 后台取第 k+1 段进缓存；随后的第 k+1 段请求从缓存出、不再回源
  await clear();
  await seg(idh, 2);
  await settle();
  H.stats.ranges.length = 0;
  const s3 = await seg(idh, 3);
  await settle();
  ok(s3.equals(ref[3]) && fetchedFor(3) === 0, `第 2 段取完预取第 3 段：第 3 段从缓存出（回源 ${fetchedFor(3)} 次），逐字节一致`);

  // 第 k+1 段请求到达时预取还在半路（上游放慢）：等它写完从缓存出，不重复回源
  await clear();
  H.net.chunkDelayMs = 4;
  H.stats.ranges.length = 0;
  await seg(idh, 0);
  const s1 = await seg(idh, 1);
  await settle();
  H.net.chunkDelayMs = 0;
  ok(s1.equals(ref[1]) && fetchedFor(1) === starts[1].size, `预取半路来的请求：等它写完从缓存出，逐字节一致，回源 ${fetchedFor(1)} 次（= 一遍 ${starts[1].size} 次）`);

  // 回归：预取半路断流 —— 缓存替身照 workerd 的行为把半截落盘，但没有指针指着它，
  // 之后的请求读不到半截，重新现取出完整的一段
  await clear();
  H.env.STREAM_RESUME_MAX = '0';
  const head2 = Math.min(...starts[2]);
  H.net.fail = (f, s) => f === 'hdr10_multi.mkv' && starts[2].has(s) && s !== head2;
  await seg(idh, 1);
  await settle();
  H.net.fail = null;
  delete H.env.STREAM_RESUME_MAX;
  const halves = segKeys(2).map(x => caches.default.m.get(x).body.byteLength);
  const s2 = await seg(idh, 2);
  await settle();
  ok(halves.length > 0 && halves.every(n => n < ref[2].length) && s2.equals(ref[2]),
    `预取半路失败：缓存里留下半截（${halves.join('/')} < ${ref[2].length} 字节）却读不到，第 2 段重新取出完整且逐字节一致`);
  const again = await seg(idh, 3);
  await settle();
  ok(again.equals(ref[3]), '失败之后预取照常：第 3 段逐字节一致');

  // *.workers.dev 上 Cache API 不生效：不预取、不留缓存
  await clear();
  await seg(idh, 1, 'demo.workers.dev');
  await settle();
  ok(![...caches.default.m.keys()].some(x => x.includes('/seg2/')), '*.workers.dev 上不预取、不写分段缓存');

  // 没有字幕 Cues：字幕分段不再把整段视频字节重读一遍
  const f2 = '/Movies/subscan.mkv', b2 = `/hls/${H.token(f2)}/`;
  H.env.HLS_PREFETCH = '0';
  await clear();
  const idh2 = await ids(b2);
  const vref = [];
  for (let k = 0; k < 5; k++) vref.push(await (await H.call(`${b2}${idh2}/s0/${k}.vtt`)).text());
  const v2ref = [];
  for (let k = 0; k < 5; k++) v2ref.push(Buffer.from(await (await H.call(`${b2}${idh2}/v/${k}.m4s`)).arrayBuffer()));
  delete H.env.HLS_PREFETCH;
  await clear();
  await (await H.call(b2 + 'info.json')).text();
  await settle();
  await (await H.call(`${b2}${idh2}/v/1.m4s`)).arrayBuffer();
  H.stats.ranges.length = 0;
  const t1 = await (await H.call(`${b2}${idh2}/s0/1.vtt`)).text();
  ok(t1 === vref[1] && H.stats.ranges.length === 0, `字幕第 1 段：直接用视频那一遍顺手写好的 VTT，回源 ${H.stats.ranges.length} 次，与扫描结果一致`);
  await settle();
  H.stats.ranges.length = 0;
  const t4 = await (await H.call(`${b2}${idh2}/s0/4.vtt`)).text();
  await settle();
  const n4 = H.stats.ranges.length;
  const v4 = Buffer.from(await (await H.call(`${b2}${idh2}/v/4.m4s`)).arrayBuffer());
  await settle();
  ok(t4 === vref[4] && n4 > 0 && H.stats.ranges.length === n4 && v4.equals(v2ref[4]),
    `先要字幕第 4 段：起一路预取取第 4 段（回源 ${n4} 次），随后的视频请求从缓存出（新增 ${H.stats.ranges.length - n4} 次）、逐字节一致`);
  // 同一段的视频与字幕同时到：只读一遍字节，两边都正确
  await clear();
  await (await H.call(b2 + 'info.json')).text();
  await settle();
  H.net.chunkDelayMs = 3;
  H.stats.ranges.length = 0;
  const [v3, t3] = await Promise.all([
    H.call(`${b2}${idh2}/v/3.m4s`).then(r => r.arrayBuffer()).then(x => Buffer.from(x)),
    H.call(`${b2}${idh2}/s0/3.vtt`).then(r => r.text()),
  ]);
  const n3 = H.stats.ranges.length;
  await settle();
  H.net.chunkDelayMs = 0;
  const one = new Set(H.stats.ranges.filter((r, i) => i < n3).map(r => r[1])).size === n3;
  ok(v3.equals(v2ref[3]) && t3 === vref[3] && one, `同一段的视频与字幕同时请求：字幕等视频那一遍，回源 ${n3} 次不重复，两边都正确`);
  let allSame = true;
  for (let k = 0; k < 5; k++) if ((await (await H.call(`${b2}${idh2}/s0/${k}.vtt`)).text()) !== vref[k]) allSame = false;
  ok(allSame, '借道写出的字幕 VTT 与原扫描路径逐字一致（5 段）');
  await clear();
}

console.log('\n■ OpenSubtitles 自动补字幕（模拟接口）');
{
  /* 后台查询是 info.json 的 waitUntil 里再 waitUntil 出来的：等到队列真正清空 */
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const clear = async () => { await settle(); caches.default.m.clear(); };
  const calls = p => H.os.calls.filter(c => c.path === p);
  /* OpenSubtitles 的文件哈希（独立实现，用来核对 Worker 算的） */
  const mh = f => {
    const b = fs.readFileSync(S(f));
    let h = BigInt(b.length);
    for (const part of [b.subarray(0, 65536), b.subarray(b.length - 65536)]) for (let i = 0; i < 65536; i += 8) h += part.readBigUInt64LE(i);
    return (h & 0xFFFFFFFFFFFFFFFFn).toString(16).padStart(16, '0');
  };
  const tc = t => { const ms = Math.round(t * 1000); const p = (v, n = 2) => String(v).padStart(n, '0'); return `${p(Math.floor(ms / 3600000))}:${p(Math.floor(ms / 60000) % 60)}:${p(Math.floor(ms / 1000) % 60)},${p(ms % 1000, 3)}`; };
  const srt = (lines, dur) => lines.map((t, i) => { const a = 0.4 + i * (dur - 1) / lines.length; return `${i + 1}\n${tc(a)} --> ${tc(a + 0.5)}\n${t}\n`; }).join('\n');
  const SIMP = Array.from({ length: 12 }, (_, i) => `这是第${i + 1}句简体字幕，我们说话没问题`);
  const TRAD = Array.from({ length: 12 }, (_, i) => `這個問題很簡單，第${i + 1}句繁體字幕說話`);
  const master = async f => (await (await H.call(`/hls/${H.token(f)}/master.m3u8`)).text());
  const info = async f => (await H.call(`/hls/${H.token(f)}/info.json`)).json();
  const subLine = (m, re) => m.split('\n').find(l => l.startsWith('#EXT-X-MEDIA:TYPE=SUBTITLES') && re.test(l)) || '';
  const vtt = async (f, m, k = 0) => { const idh = /\n([^/\n]+)\/v\.m3u8/.exec(m)[1]; return (await H.call(`/hls/${H.token(f)}/${idh}/o0/${k}.vtt`)).text(); };
  const reset = () => { H.os.calls.length = 0; H.os.subs = []; H.os.files = {}; H.os.quota = false; };

  // 没配 Key：一次都不调
  await clear(); reset();
  await info('/Movies/dv81.mkv'); await settle();
  let m = await master('/Movies/dv81.mkv');
  ok(!H.os.calls.length && !/o0\.m3u8/.test(m), '没配 OPENSUBTITLES_API_KEY：不调用接口，主列表也没有在线字幕');

  H.env.OPENSUBTITLES_API_KEY = 'test-key'; H.env.OPENSUBTITLES_USERNAME = 'u'; H.env.OPENSUBTITLES_PASSWORD = 'p';
  // 一条字幕都没有的片子：哈希命中的胜过下载量高的、机翻的；帧率对不上让对方换算
  await clear(); reset();
  const h81 = mh('dv81.mkv');
  H.os.subs = [
    { id: 1, file_id: 1001, language: 'zh-cn', moviehash: h81, fps: 25, release: 'Some.Movie.2024.2160p.UHD.BluRay', downloads: 120 },
    { id: 2, file_id: 1002, language: 'zh-cn', query: 'dv81', release: 'Other.Release.720p', downloads: 90000 },
    { id: 3, file_id: 1003, language: 'zh-cn', moviehash: h81, mt: true, downloads: 500 },
  ];
  H.os.files = { 1001: { text: srt(SIMP, 12) }, 1002: { text: srt(['错的那一份'.repeat(2)], 12) }, 1003: { text: srt(['机翻'], 12) } };
  await info('/Movies/dv81.mkv'); await settle();
  // 不带 languages 的是问「都有哪些语言」（v25.17 的目录），另算
  const sc = calls('/subtitles').filter(c => c.q.languages), dl = calls('/download');
  ok(sc.some(c => c.q.moviehash === h81) && sc.some(c => c.q.query === 'dv81'), `先按文件哈希（${h81}）再按片名搜`);
  const keys = c => c.search.split('&').map(kv => kv.split('=')[0]);
  ok(sc.every(c => keys(c).join() === keys(c).sort().join() && Object.values(c.q).every(v => v === v.toLowerCase())) && sc.every(c => c.q.languages === 'en,ze,zh-cn,zh-tw'),
    `查询参数按名字排好、全小写；一条字幕都没有 → 也要英文兜底（${sc[0] && sc[0].q.languages}）`);
  ok(calls('/login').length <= 2 && sc.every(c => c.key === 'test-key' && c.auth === 'Bearer tok-os' && /^CuvenStream v25$/.test(c.ua)), '带 Api-Key / User-Agent，登录后带 token（找字幕、问目录同时起，各登录一次）');
  ok(dl.length === 1 && dl[0].body.file_id === 1001 && dl[0].body.sub_format === 'srt' && dl[0].body.in_fps === 25 && dl[0].body.out_fps === 23.976,
    `挑中哈希命中的那条（不是下载量 9 万的、也不是机翻的），帧率 25 → 23.976 换算：${JSON.stringify(dl[0] && dl[0].body)}`);
  m = await master('/Movies/dv81.mkv');
  const line = subLine(m, /o0\.m3u8/);
  ok(/LANGUAGE="zh-Hans"/.test(line) && /NAME="简体中文-\(智能\)"/.test(line) && /DEFAULT=YES/.test(line), `主列表多了一条在线简体中文，默认打开：${line.replace(/^#EXT-X-MEDIA:/, '').slice(0, 120)}`);
  const v0 = await vtt('/Movies/dv81.mkv', m, 0);
  ok(/^WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000/.test(v0) && v0.includes('这是第1句简体字幕'), '在线字幕分段：带时间映射，内容是下载来的那一份');
  H.os.calls.length = 0;
  await info('/Movies/dv81.mkv'); await master('/Movies/dv81.mkv'); await settle();
  ok(!calls('/subtitles').length && !calls('/download').length, '再开一次：直接用存下的结果，不再搜索、不再花下载配额');

  // 只有英文内封字幕的片子：只要中文；只有繁体 → 逐字转成简体
  await clear(); reset();
  const hsc = mh('subscan.mkv');
  H.os.subs = [
    { id: 10, file_id: 1010, language: 'zh-tw', moviehash: hsc, downloads: 30 },
    { id: 11, file_id: 1011, language: 'en', moviehash: hsc, downloads: 9000 },
  ];
  H.os.files = { 1010: { text: srt(TRAD, 25) } };
  await info('/Movies/subscan.mkv'); await settle();
  ok(calls('/subtitles').filter(c => c.q.languages).every(c => c.q.languages === 'ze,zh-cn,zh-tw'), '已有英文字幕：只找中文');
  m = await master('/Movies/subscan.mkv');
  const v1 = await vtt('/Movies/subscan.mkv', m, 0);
  ok(/NAME="简体中文-\(智能\)"/.test(subLine(m, /o0/)) && v1.includes('这个问题很简单') && !v1.includes('這個'), `只有繁体：转成简体再给（${(v1.split('\n').find(l => /问题/.test(l)) || '').slice(0, 20)}）`);

  // 找不到：记下来，7 天内不再查
  await clear(); reset();
  await info('/Movies/dv5.mkv'); await settle();
  const n1 = calls('/subtitles').length;
  await info('/Movies/dv5.mkv'); m = await master('/Movies/dv5.mkv'); await settle();
  ok(n1 > 0 && calls('/subtitles').length === n1 && !/o0\.m3u8/.test(m) && !calls('/download').length, `没找到：主列表不加，之后不再重复搜索（搜了 ${n1} 次就停）`);

  // 下载配额用完：不加字幕，过后再查
  await clear(); reset();
  const h7 = mh('dv7.mkv');
  H.os.subs = [{ id: 20, file_id: 1020, language: 'zh-cn', moviehash: h7 }];
  H.os.files = { 1020: { text: srt(SIMP, 12) } };
  H.os.quota = true;
  await info('/Movies/dv7.mkv'); await settle();
  m = await master('/Movies/dv7.mkv');
  ok(calls('/download').length === 1 && !/o0\.m3u8/.test(m), '下载配额用完（406）：这次不加，记下等配额重置后再查');

  // 已经有简体：也查一条在线的当备选，但默认仍是自带的那条（在线那条 DEFAULT=NO，起播也不等它）
  await clear(); reset();
  const hz = mh('avc_zsub.mkv');
  H.os.subs = [{ id: 50, file_id: 1050, language: 'zh-cn', moviehash: hz, downloads: 10 }];
  H.os.files = { 1050: { text: srt(SIMP, 12) } };
  const t0 = Date.now();
  m = await master('/Movies/avc_zsub.mkv');
  const firstMs = Date.now() - t0;
  await settle();
  m = await master('/Movies/avc_zsub.mkv');
  const ownLine = m.split('\n').find(l => /TYPE=SUBTITLES/.test(l) && /\/s0\.m3u8/.test(l)) || '';
  const onLine = subLine(m, /o0\.m3u8/);
  ok(calls('/subtitles').length > 0 && /DEFAULT=YES/.test(ownLine) && /NAME="简体中文-\(智能\)"/.test(onLine) && /DEFAULT=NO/.test(onLine),
    `已有简体（认作简体的「中文」内封）：也查一条在线的当备选，默认仍是自带的那条（自带 ${/DEFAULT=YES/.test(ownLine) ? '默认' : '不默认'}，在线 ${/DEFAULT=NO/.test(onLine) ? '备选' : onLine.slice(0, 60)}）`);
  ok(firstMs < 2000, `自带简体的片子起播不等在线字幕（主列表 ${firstMs}ms）`);

  // 只标了「中文」、其实是繁体的外挂字幕：算缺简体；主列表里改标繁体，在线简体默认打开
  await clear(); reset();
  fs.writeFileSync(S('av1_hdr.zh.srt'), srt(TRAD, 12));
  const hav = mh('av1_hdr.mkv');
  H.os.subs = [{ id: 30, file_id: 1030, language: 'zh-cn', moviehash: hav, downloads: 10 }];
  H.os.files = { 1030: { text: srt(SIMP, 12) } };
  await info('/Movies/av1_hdr.mkv'); await settle();
  m = await master('/Movies/av1_hdr.mkv');
  const x0 = subLine(m, /x0\.m3u8/), o0 = subLine(m, /o0\.m3u8/);
  ok(/LANGUAGE="zh-Hant"/.test(x0) && /NAME="繁体中文（备用）"/.test(x0) && /DEFAULT=NO/.test(x0) && /DEFAULT=YES/.test(o0),
    '「中文」外挂抽样认出是繁体：改标繁体中文，在线简体默认打开');
  fs.unlinkSync(S('av1_hdr.zh.srt'));

  // 直连（MP4）：/api/subs 里多一条在线字幕；GBK 编码的字幕照样正确解码
  await clear(); reset();
  const hmp = mh('avc_raw.mp4');
  const gbk = execFileSync('python3', ['-c', 'import sys; sys.stdout.buffer.write(sys.stdin.read().encode("gbk"))'], { input: srt(SIMP, 20) });
  H.os.subs = [{ id: 40, file_id: 1040, language: 'zh-cn', moviehash: hmp, downloads: 5 }];
  H.os.files = { 1040: { bytes: gbk } };
  /* /api/subs 要登录 Cookie（与前端一样）；字幕直链本身靠签名 */
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const list = await (await H.call('/api/subs?path=' + encodeURIComponent('/Movies/avc_raw.mp4'), 'GET', { Cookie: cookie })).json();
  const online = (list.subs || []).find(x => x.online);
  ok(online && online.srclang === 'zh-Hans' && /os=1/.test(online.url), `直连：/api/subs 带上在线字幕（${online && online.label}）`);
  const full = online ? await (await H.call(online.url)).text() : '';
  ok(/^WEBVTT/.test(full) && full.includes('这是第1句简体字幕') && (full.match(/-->/g) || []).length === 12, 'GBK 编码的字幕解码正确，整份 VTT 给 <track> 用');

  // ── 在线字幕自动对齐（内封字幕不动，只给在线那条对时间）──
  const parseT = x => { const m = /(\d+):(\d+):(\d+)[,.](\d+)/.exec(x); return +m[1] * 3600 + +m[2] * 60 + +m[3] + +m[4] / 1000; };
  const cuesOf = text => [...text.matchAll(/(\d+:\d+:\d+[,.]\d+)\s*-->\s*(\d+:\d+:\d+[,.]\d+)/g)].map(m => ({ s: parseT(m[1]), e: parseT(m[2]) }));
  const REF = cuesOf(fs.readFileSync(S('sync_en.srt'), 'utf8'));
  const mkSrt = (cues, txt = i => `第${i + 1}句简体中文，我们说话没问题`) => cues.map((c, i) => `${i + 1}\n${tc(c.s)} --> ${tc(c.e)}\n${txt(i)}\n`).join('\n');
  const move = f => REF.map(c => ({ s: f(c.s), e: f(c.e) }));
  /* 直连那份整条 VTT（时间 = 对齐后的）：与参照逐条比，平均差多少秒 */
  const onlineVtt = async f => {
    const lst = await (await H.call('/api/subs?path=' + encodeURIComponent(f), 'GET', { Cookie: cookie })).json();
    const o = (lst.subs || []).find(x => x.online);
    return o ? (await H.call(o.url)).text() : '';
  };
  const err = text => { const c = cuesOf(text); if (c.length !== REF.length) return Infinity; let e = 0; c.forEach((x, i) => { e += Math.abs(x.s - REF[i].s); }); return e / c.length; };
  /* 每个情形用样片的一份拷贝：在线字幕的记录按文件存（进程内 + R2），同一个文件第二次就直接用上次的了 */
  const copies = [];
  const syncCase = async (label, src, cues, extra = {}) => {
    await clear(); reset();
    const f = `sync-${label}.mkv`;
    fs.copyFileSync(S(src), S(f)); copies.push(S(f));
    const hc = mh(f);
    const subs = (extra.subs || []).map(x => x.moviehash === 'SELF' ? { ...x, moviehash: hc } : x);
    H.os.subs = [{ id: 70, file_id: 1070, language: 'zh-cn', query: `sync-${label}`, ...(extra.main || {}), ...(extra.main && extra.main.moviehash === 'SELF' ? { moviehash: hc } : {}) }, ...subs];
    H.os.files = { 1070: { text: mkSrt(cues) }, ...(extra.files || {}) };
    await info('/Movies/' + f); await settle();
    const inf = await info('/Movies/' + f);
    return { sync: inf.online && inf.online.sync, vtt: await onlineVtt('/Movies/' + f), inf, f };
  };
  let r1 = await syncCase('offset', 'sync_ref.mkv', move(t => t + 3.2));
  ok(r1.sync && r1.sync.applied && r1.sync.segs.length === 1 && Math.abs(r1.sync.segs[0].off + 3.2) < 0.03 && /内封/.test(r1.sync.ref) && err(r1.vtt) < 0.03,
    `在线字幕整体晚 3.2 秒：拿内封英文字幕的时间当参照，偏移 ${r1.sync && r1.sync.segs[0].off}s，对齐后与参照平均差 ${err(r1.vtt).toFixed(3)}s（对上 ${r1.sync && r1.sync.before} → ${r1.sync && r1.sync.after}）`);
  const m1 = await master('/Movies/' + r1.f);
  const seg = await vtt('/Movies/' + r1.f, m1, 2);
  const segC = cuesOf(seg);
  ok(segC.length > 0 && segC.every(c => REF.some(x => Math.abs(x.s - c.s) < 0.03)), `HLS 的在线字幕分段也是对齐后的时间（第 2 段 ${segC.length} 条，都落在参照上）`);
  const lst1 = await (await H.call('/api/subs?path=' + encodeURIComponent('/Movies/' + r1.f), 'GET', { Cookie: cookie })).json();
  const u1 = ((lst1.subs || []).find(x => x.online) || {}).url || '';
  ok(/[?&]v=1070\.[0-9a-z]{3,}(&|$)/.test(u1), `直连的字幕链接带着对齐指纹（${(u1.match(/v=[^&]+/) || [''])[0]}）：换了对齐，浏览器不会拿旧时间`);
  r1 = await syncCase('pal', 'sync_ref.mkv', move(t => (t + 1.5) * 23.976 / 25));
  ok(r1.sync && r1.sync.applied && Math.abs(r1.sync.scale - 25 / 23.976) < 1e-4 && err(r1.vtt) < 0.05,
    `给 25 帧（PAL 加速）版本做的：认出速度比 ${r1.sync && r1.sync.scale.toFixed(5)}，越往后偏得越多的那种也拉回来（平均差 ${err(r1.vtt).toFixed(3)}s）`);
  r1 = await syncCase('cut', 'sync_ref.mkv', REF.map(c => c.s < 90 ? c : { s: c.s + 6.5, e: c.e + 6.5 }));
  ok(r1.sync && r1.sync.applied && r1.sync.segs.length === 2 && err(r1.vtt) < 0.05,
    `中途错开一截（后半段晚 6.5 秒：字幕是给中间多一段的版本做的）：切成两段各自对齐（${r1.sync && r1.sync.segs.map(g => g.off + 's').join(' / ')}，平均差 ${err(r1.vtt).toFixed(3)}s）`);
  r1 = await syncCase('in sync', 'sync_ref.mkv', REF.map(c => ({ s: c.s + 0.04, e: c.e - 0.03 })));
  ok(r1.sync && !r1.sync.applied && r1.sync.why === 'in-sync' && err(r1.vtt) < 0.05, '本来就对得上的：原样不动');
  let seedU = 5; const ru = () => ((seedU = (seedU * 1103515245 + 12345) % 2147483648) / 2147483648);
  const unrel = []; for (let x = 2; unrel.length < 90 && x < 170; x += 0.6 + ru() * 2.5) unrel.push({ s: x, e: x + 0.4 + ru() });
  r1 = await syncCase('unrelated', 'sync_ref.mkv', unrel);
  ok(r1.sync && !r1.sync.applied && cuesOf(r1.vtt).length === unrel.length && Math.abs(cuesOf(r1.vtt)[0].s - unrel[0].s) < 0.01,
    `和这部片对不上的（${r1.sync && r1.sync.why}）：不硬对，原样不动`);
  // 没有内封 / 外挂字幕：拿 OpenSubtitles 上同哈希（为这个文件做的）英文字幕当参照
  r1 = await syncCase('hashref', 'sync_nosub.mkv', move(t => t + 2.25), {
    subs: [{ id: 71, file_id: 1071, language: 'en', moviehash: 'SELF', downloads: 10 }], files: { 1071: { text: mkSrt(REF, i => `Line ${i + 1}`) } } });
  ok(r1.sync && r1.sync.applied && /同哈希/.test(r1.sync.ref) && Math.abs(r1.sync.segs[0].off + 2.25) < 0.03 && err(r1.vtt) < 0.03,
    `片子里没有字幕：拿 OpenSubtitles 上与这个文件哈希一致的英文字幕当参照（偏移 ${r1.sync && r1.sync.segs[0].off}s）`);
  ok(calls('/download').length === 2, '为了对齐多花一次下载配额，只在本地没有参照、选中的又不是为这个文件做的时候');
  // 选中的就是为这个文件做的（哈希一致）：不另花配额找参照
  r1 = await syncCase('selfhash', 'sync_nosub.mkv', REF, { main: { moviehash: 'SELF' },
    subs: [{ id: 73, file_id: 1073, language: 'en', moviehash: 'SELF', downloads: 10 }], files: { 1073: { text: mkSrt(REF, i => `Line ${i + 1}`) } } });
  ok(calls('/download').length === 1 && r1.sync === null, '选中的在线字幕本身哈希一致：不再下载参照，也不对齐');
  copies.forEach(f => { try { fs.unlinkSync(f); } catch (_) {} });
  // 图形字幕（PGS）当参照：只有时刻、不分出现消失
  const I = await H.internals();
  const pgsIdx = { scaleNs: 1e6, subs: [], subRefs: [{ lang: 'en', forced: false, t: REF.flatMap(c => [Math.round(c.s * 1000), Math.round(c.e * 1000)]) }] };
  const pref = I.syncRefFromIdx(pgsIdx);
  const pr = pref && I.subSync(move(t => t + 4), pref.cues, { pointsOnly: pref.pointsOnly });
  ok(pref && pref.pointsOnly && pr.applied && Math.abs(pr.segs[0].off + 4) < 0.03, `内封图形字幕（PGS）只有时刻也能当参照（偏移 ${pr && pr.segs[0].off}s）`);
  const both = I.syncRefFromIdx({ scaleNs: 1e6, subs: [{ forced: true, cues: REF.map(c => [c.s * 1000, (c.e - c.s) * 1000, 0, 0]) }], subRefs: [] });
  ok(both === null, 'forced 字幕（只翻外语对白的那种）不当参照');
  // 长片（合成）：一部片 = 一串说话片段；参照与在线字幕各自从说话片段做出来（各自抖动、拆合、漏译），再给在线那份加上各种错位
  const rng = seed => { let x = seed >>> 0 || 1; return () => { x = (x * 1664525 + 1013904223) >>> 0; return x / 4294967296; }; };
  const gauss = r => Math.sqrt(-2 * Math.log(Math.max(1e-9, r()))) * Math.cos(2 * Math.PI * r());
  const speech = (seed, dur) => {
    const r = rng(seed), out = [];
    for (let t = 20 + r() * 60; t < dur - 30;) {
      for (let i = 0, n = 3 + Math.floor(r() * 25); i < n && t < dur - 30; i++) { const d = 0.7 + r() * 4.5; out.push({ s: t, e: t + d }); t += d + 0.15 + r() * (r() < 0.8 ? 1.5 : 6); }
      t += 4 + r() * (r() < 0.7 ? 40 : 150);
    }
    return out;
  };
  const subsOf = (sp, seed, jit, drop) => {
    const r = rng(seed), out = [];
    for (let i = 0; i < sp.length; i++) {
      if (r() < drop) continue;
      let { s, e } = sp[i];
      if (i + 1 < sp.length && r() < 0.2 && sp[i + 1].s - e < 1 && e - s < 2.5) { e = sp[i + 1].e; i++; }
      const js = s + gauss(r) * jit, je = e + gauss(r) * jit + 0.2;
      if (e - s > 4 && r() < 0.3) { const m = (js + je) / 2; out.push({ s: js, e: m - 0.05 }, { s: m, e: je }); } else out.push({ s: js, e: Math.max(js + 0.4, je) });
    }
    return out;
  };
  const shift = (cues, f) => cues.map(c => { const x = f(c.s), k = (f(c.s + 0.001) - x) / 0.001; return { s: x, e: x + (c.e - c.s) * k }; });
  /* 对齐后，离真实时间 0.3 秒以内的字幕占多少 */
  const good = (tg, truth, r) => { const o = I.syncApply(tg, r); return o.length !== truth.length ? 0 : o.filter((c, i) => Math.abs(c.s - truth[i].s) <= 0.3).length / truth.length; };
  const longCase = (dur, seed, f) => {
    const sp = speech(seed, dur), ref = subsOf(sp, seed + 1, 0.08, 0.05), truth = subsOf(sp, seed + 2, 0.12, 0.1), tg = shift(truth, f);
    const t0 = Date.now(), r = I.subSync(tg, ref);
    return { r, g: good(tg, truth, r), ms: Date.now() - t0, ref };
  };
  let L = longCase(2700, 31, t => t + 0.8 + 1.7 * Math.floor(t / 540));
  ok(L.r.applied && L.r.segs.length >= 4 && L.g >= 0.97,
    `45 分钟一集、每段广告切口都错开一点（5 级台阶）：切成 ${L.r.segs.length} 段（${L.r.segs.map(g => g.off).join(' / ')}），${(L.g * 100).toFixed(1)}% 的字幕回到 0.3 秒以内`);
  L = longCase(7200, 41, t => t < 3300 ? t + 1.2 : t + 39.6);
  ok(L.r.applied && L.r.segs.length === 2 && L.g >= 0.98 && L.ms < 8000,
    `两小时的片子，中间多了 38 秒（加长版做的字幕）：两段 ${L.r.segs.map(g => g.off).join(' / ')}，${(L.g * 100).toFixed(1)}% 回到 0.3 秒以内（算了 ${L.ms} ms）`);
  L = longCase(7200, 51, t => t * 23.976 / 24 + 0.5);
  ok(L.r.applied && Math.abs(L.r.scale - 24 / 23.976) < 1e-6 && L.g >= 0.98,
    `24 帧与 23.976 帧之差（两小时差出 7 秒）：认出速度比 ${L.r.scale.toFixed(5)}，${(L.g * 100).toFixed(1)}% 回到 0.3 秒以内`);
  const other = subsOf(speech(99, 7200), 100, 0.1, 0.05);
  const ru2 = I.subSync(other, L.ref);
  ok(!ru2.applied, `别的片子的字幕（同样密度、同样长）：不对齐（${ru2.why}）`);
  await clear();
  for (const k of ['OPENSUBTITLES_API_KEY', 'OPENSUBTITLES_USERNAME', 'OPENSUBTITLES_PASSWORD']) delete H.env[k];
}

console.log('\n■ 在线字幕服务状态：/api/subs/status（App 账户页「首选字幕」下面那一行）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const clear = async () => { await settle(); caches.default.m.clear(); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async (q = '') => {
    const r = await H.call('/api/subs/status' + q, 'GET', { Cookie: cookie });
    const body = await r.json();
    await settle();
    return { status: r.status, cc: r.headers.get('cache-control'), body };
  };
  const n = p => H.os.calls.filter(c => c.path === p).length;
  // 测试台的缓存不会过期：去掉 1 分钟节流那条（当作已经过了 1 分钟）。缓存键带配置的指纹，按前缀找
  const dropFresh = () => { for (const k of [...caches.default.m.keys()]) if (k.startsWith('https://cache.internal/opensubs-status-v2/') && k.endsWith('/fresh')) caches.default.m.delete(k); };
  await clear(); H.os.calls.length = 0;

  let s = await get();
  ok(s.status === 200 && s.body.state === 'off' && s.body.configured === false && !H.os.calls.length,
    '没配 OPENSUBTITLES_API_KEY：state=off，不去问 OpenSubtitles');
  const anon = await H.call('/api/subs/status');
  ok(anon.status === 401, '没登录的请求：和别的接口一样回登录页（401）');

  H.env.OPENSUBTITLES_API_KEY = 'test-key'; H.env.OPENSUBTITLES_USERNAME = 'u'; H.env.OPENSUBTITLES_PASSWORD = 'p';
  H.os.remaining = 87; H.os.loginOk = true; H.os.down = false;
  s = await get();
  ok(s.body.state === 'ok' && s.body.account === true && s.body.remaining === 87 && s.body.allowed === 100
    && Number.isFinite(s.body.latency) && s.cc === 'no-store',
    `配了账号：问 /infos/user，正常，今天还能下 ${s.body.remaining} / ${s.body.allowed} 条，响应 ${s.body.latency} ms`);
  ok(!/4242|"u"|user_?id|level|leecher/i.test(JSON.stringify(s.body)), '回的只有状态和数字，不带账号名、用户编号、等级');
  const n1 = n('/infos/user');
  s = await get();
  ok(s.body.cached === true && n('/infos/user') === n1, '10 分钟内再问：用缓存，不再去问 OpenSubtitles');
  dropFresh();
  s = await get('?fresh=1');
  ok(!s.body.cached && n('/infos/user') === n1 + 1 && s.body.state === 'ok', '点「重新检测」（fresh=1，上一次真问已过 1 分钟）：真去问一次');
  s = await get('?fresh=1');
  ok(s.body.cached === true && n('/infos/user') === n1 + 1, '1 分钟内再点：不重复去问（节流）');

  /* 存着的 User Access Token 被对方作废（改了密码、在别处登出）：401 → 丢掉旧的、自动重新登录一次、换上新 token 再试 */
  await clear();
  const l0 = n('/login');
  H.os.token = 'tok-os-2';
  s = await get();
  const lastUser = H.os.calls.filter(c => c.path === '/infos/user').pop();
  ok(s.body.state === 'ok' && n('/login') === l0 + 1 && lastUser && lastUser.auth === 'Bearer tok-os-2',
    `token 被作废：401 以后自动重新登录一次，换上新 token 再问（${lastUser && lastUser.auth}）`);
  await clear();
  s = await get();
  ok(s.body.state === 'ok' && n('/login') === l0 + 1, '换上的新 token 记住了：下一次直接用，不再登录');
  H.os.token = 'tok-os';

  await clear(); H.os.remaining = 0;
  s = await get();
  ok(s.body.state === 'quota' && s.body.remaining === 0, '今天的下载额度用完（/infos/user 说剩 0）：state=quota');

  await clear(); H.os.remaining = 50; H.os.down = true;
  s = await get();
  ok(s.body.state === 'error' && /503/.test(s.body.message || ''), `OpenSubtitles 出问题（503）：state=error（${s.body.message}）`);
  H.os.down = false;

  /* 登录被拒：说清是哪一项不对；同一组错账号不反复去登录；改了 Worker 里的任何一项马上重新检测 */
  await clear(); H.env.OPENSUBTITLES_USERNAME = ' someone@example.com '; H.env.OPENSUBTITLES_PASSWORD = 'pw-secret-1'; H.os.loginOk = false;
  const lg0 = n('/login');
  s = await get();
  const lastLogin = H.os.calls.filter(c => c.path === '/login').pop();
  ok(s.body.state === 'auth' && s.body.reason === 'login' && s.body.emailUser === true && n('/login') === lg0 + 1
    && lastLogin && lastLogin.body && lastLogin.body.username === 'someone@example.com',
    `用户名填成了邮箱、登录被拒：state=auth、reason=login、emailUser=true（用户名去掉了前后空格再登录）`);
  ok(/invalid username\/password/.test(s.body.osMessage || '') && !/someone@example\.com|pw-secret-1|test-key/.test(JSON.stringify(s.body)),
    `对方说的原因带回来（${s.body.osMessage}），但拿掉了用户名、密码、API Key`);
  await clear();
  s = await get();
  ok(s.body.state === 'auth' && s.body.reason === 'login' && n('/login') === lg0 + 1,
    '同一组错账号 15 分钟内不再去登录（反复试错没有用，还会被 OpenSubtitles 暂时锁住）：状态照样说清原因');
  const hp = await (await H.call('/health')).text();
  ok(/账号登录被拒（HTTP 401）/.test(hp) && !/invalid|example\.com|pw-secret/.test(hp) && n('/login') === lg0 + 1,
    '健康页（不用登录就能打开）：只说「账号登录被拒」，不写对方的原因、不提用户名，也不为这一页去登录');
  /* v25.39：别的实例后来登上了（R2 里有好的 token）：这个实例用着它，自检页就不再写「被拒」；以前几个小时以后还写着，后台照着发信叫人改密码 */
  { const K = 'opensubs/v1/token.json', was = H.env.FILE_CACHE, saved = JSON.stringify({ token: 'other', base: 'https://api.opensubtitles.com/api/v1', user: 'someone@example.com', exp: Date.now() + 9 * 3600e3 }), now0 = Date.now;
    H.env.FILE_CACHE = { get: async k => k === K ? { json: async () => JSON.parse(saved), text: async () => saved } : null, put: async () => {}, delete: async () => {}, head: async () => null, list: async () => ({ objects: [] }) };
    Date.now = () => now0() + 16 * 60e3; await clear(); await get();
    const hp2 = await (await H.call('/health')).text(); Date.now = now0; H.env.FILE_CACHE = was;
    ok(/OpenSubtitles[\s\S]{0,120}✅ 账号登录/.test(hp2) && !/账号登录被拒/.test(hp2) && n('/login') === lg0 + 1, 'v25.39：被拒过一次、别的实例后来登上了：自检页写「✅ 账号登录」'); if (!/✅ 账号登录/.test(hp2)) console.log((hp2.match(/OpenSubtitles[\s\S]{0,160}/) || [''])[0], n('/login') - lg0); }
  dropFresh();
  s = await get('?fresh=1');
  ok(s.body.state === 'auth' && n('/login') === lg0 + 2, '点「重新检测」（fresh=1）：不管失败记录，真去登录一次');
  H.env.OPENSUBTITLES_USERNAME = 'nobody';
  s = await get();
  ok(!s.body.cached && s.body.state === 'auth' && s.body.reason === 'login' && s.body.emailUser === false && n('/login') === lg0 + 3,
    '改了 Worker 里的用户名：不用旧缓存（缓存键带配置的指纹），马上重新登录；不是邮箱就不报 emailUser');
  H.os.loginOk = true;
  s = await get();
  ok(s.body.state === 'auth' && n('/login') === lg0 + 3, '（配置没变的 10 分钟内还是那个结果）');
  H.env.OPENSUBTITLES_USERNAME = 'u'; H.env.OPENSUBTITLES_PASSWORD = 'p';
  s = await get();
  ok(s.body.state === 'ok' && s.body.remaining === 50, `改对了：下一问就是「正常」（${s.body.state}，还能下 ${s.body.remaining} 条）`);

  await clear(); H.env.OPENSUBTITLES_API_KEY = 'bad-key'; H.env.OPENSUBTITLES_USERNAME = 'u3';
  s = await get();
  ok(s.body.state === 'auth' && s.body.reason === 'key' && /consume/.test(s.body.osMessage || ''),
    `API Key 不对（登录 403，单独用 API Key 问也 403）：reason=key（${s.body.osMessage}）`);
  delete H.env.OPENSUBTITLES_USERNAME; delete H.env.OPENSUBTITLES_PASSWORD;
  s = await get();
  ok(s.body.state === 'auth' && s.body.reason === 'key' && s.body.account === false, '只有 API Key、而且不对：reason=key');
  H.env.OPENSUBTITLES_API_KEY = 'test-key'; H.env.OPENSUBTITLES_USERNAME = 'u4'; H.env.OPENSUBTITLES_PASSWORD = 'p';

  await clear(); H.os.down = true;
  s = await get();
  ok(s.body.state === 'error' && !s.body.reason && /503/.test(s.body.message || ''), `登录时 OpenSubtitles 出问题（503）：算连不上，不说账号不对（${s.body.message}）`);
  H.os.down = false;
  await clear(); H.env.OPENSUBTITLES_USERNAME = 'u5'; H.os.loginRate = true;
  s = await get();
  ok(s.body.state === 'error' && s.body.reason === 'rate', `登录被限流（429）：state=error、reason=rate（${s.body.osMessage}）`);
  H.os.loginRate = false; H.env.OPENSUBTITLES_USERNAME = 'u';

  await clear(); delete H.env.OPENSUBTITLES_USERNAME; delete H.env.OPENSUBTITLES_PASSWORD;
  const f0 = n('/infos/formats');
  s = await get();
  ok(s.body.state === 'ok' && s.body.account === false && n('/infos/formats') === f0 + 1 && s.body.allowed === null,
    `只有 API Key：问 /infos/formats 看通不通；每日额度按出口 IP 算、不知道就不写，剩余次数只用最近一次真实下载回报的（${s.body.remaining}）`);

  /* 真实下载留下的结果：只有 API Key 时，剩余次数看最近一次真实下载回报的；
     下载碰到额度用完（406）：状态缓存当场作废，下一问就是 quota，带上恢复时间 */
  const mh = f => {
    const b = fs.readFileSync(path.join(H.SAMPLES, f));
    let h = BigInt(b.length);
    for (const part of [b.subarray(0, 65536), b.subarray(b.length - 65536)]) for (let i = 0; i < 65536; i += 8) h += part.readBigUInt64LE(i);
    return (h & 0xFFFFFFFFFFFFFFFFn).toString(16).padStart(16, '0');
  };
  const info = async f => (await H.call(`/hls/${H.token(f)}/info.json`)).json();
  const cue = '1\n00:00:00,500 --> 00:00:01,000\n测试\n';
  await clear(); H.os.quota = false;
  H.os.subs = [{ id: 90, file_id: 1090, language: 'zh-cn', moviehash: mh('hevc_inband.mkv') }];
  H.os.files = { 1090: { text: cue } };
  await info('/Movies/hevc_inband.mkv'); await settle();
  ok(n('/download') >= 1, '（准备）只有 API Key 也去下载了一条');
  await clear();
  s = await get();
  ok(s.body.state === 'ok' && s.body.remaining === 99, `只有 API Key：剩余次数用最近一次真实下载回报的（${s.body.remaining}）`);
  H.os.quota = true;
  H.os.subs = [{ id: 91, file_id: 1091, language: 'zh-cn', moviehash: mh('avc_inband.mkv') }];
  H.os.files = { 1091: { text: cue } };
  await info('/Movies/avc_inband.mkv'); await settle();
  s = await get();
  const reset = Date.parse(s.body.resetAt || '');
  ok(s.body.state === 'quota' && s.body.remaining === 0 && reset > Date.now() && reset < Date.now() + 2 * 3600e3,
    `真实下载碰到额度用完：缓存当场作废，状态马上变 quota，恢复时间 ${s.body.resetAt}`);
  H.os.quota = false; H.os.subs = []; H.os.files = {};
  await clear();
  for (const k of ['OPENSUBTITLES_API_KEY', 'OPENSUBTITLES_USERNAME', 'OPENSUBTITLES_PASSWORD']) delete H.env[k];
  H.os.remaining = 99; H.os.calls.length = 0;
}

console.log('\n■ 剧集：/api/tv、/api/tv/episodes、/api/tmdb/season、/api/tmdb?type=tv');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); return { status: r.status, body: await r.json() }; };
  const ST = '/ram2/怪奇物语 Stranger Things S04 [Full-9] 2160p NF WEB-DL DV Atmos';
  const LOU = '/ram2/The.Last.of.Us.S02.2160p.MAX.WEB-DL.DDP5.1.Atmos.DV.H.265';
  const f = (p, size = 1000, at = '2026-01-01T00:00:00Z') => ({ path_display: p, size, server_modified: at });
  H.tv.entries = [
    ...[1, 2, 3, 4, 5].map(i => f(`${ST}/Stranger.Things.S04E0${i}.2160p.mkv`, 5000, `2026-03-0${i}T00:00:00Z`)),
    f(`${ST}/Stranger.Things.S04E03.1080p.mkv`, 2000), f(`${ST}/sample.mkv`, 10), f(`${ST}/Stranger.Things.S04E01.zh.srt`),
    ...[1, 2, 3].map(i => f(`${LOU}/The.Last.of.Us.S02E0${i}.mkv`)),
    f('/ram2/繁花 全30集 4K 国语/第01集.mp4'), f('/ram2/繁花 全30集 4K 国语/第十集.mp4'), f('/ram2/繁花 全30集 4K 国语/第02集.mp4'),
    f('/ram2/Fargo/Season 1/Fargo.S01E01.mkv'), f('/ram2/Fargo/Season 2/Fargo.S02E01.mkv'), f('/ram2/Fargo/Season 2/Fargo.S02E02.mkv'),
    f('/ram2/Fargo/Specials/Fargo.S00E01.mkv'), f('/ram2/Fargo/Season 2/Featurettes/Making.Of.mkv'),
    f('/ram2/Mixed Show/Mixed.Show.S01E01.mkv'), f('/ram2/Mixed Show/Mixed.Show.S01E02.mkv'), f('/ram2/Mixed Show/Mixed.Show.S02E01.mkv'),
    f('/ram2/loose.mkv'),
  ];
  H.tv.pageSize = 4;          // 分页：每页 4 条，翻好几页
  H.tmdb.shows = [
    { id: 100088, name: '最后生还者', original: 'The Last of Us', first: '2023-01-15',
      seasons: [{ n: 1, air: '2023-01-15', count: 9 }, { n: 2, air: '2025-04-13', count: 7 }] },
    { id: 66732, name: '怪奇物语', original: 'Stranger Things', first: '2016-07-15', seasons: [{ n: 4, air: '2022-05-27', count: 9 }] },
    { id: 60622, name: '冰血暴', original: 'Fargo', first: '2014-04-15',
      seasons: [{ n: 1, air: '2014-04-15', count: 10 }, { n: 2, air: '2015-10-12', count: 10,
        eps: [{ zh: '等待达美航空', en: 'Waiting for Dutch', overview: '', still: '/s1.jpg' }, { zh: '在雪地里', en: 'Before the Law', overview: '中文简介', still: '/s2.jpg' }] }] },
  ];
  H.tmdb.movies = [{ id: 275, title: 'Fargo', date: '1996-03-08' }];
  H.env.TMDB_API_KEY = 'tmdb-test';
  delete H.env.TV_FOLDER;

  const t0 = await get('/api/tv');
  await settle();
  const L = t0.body.series || [];
  const by = p => L.find(s => s.path === p);
  ok(t0.status === 200 && L.length === 7, `剧集表：7 部（${L.map(s => s.title + (s.season ? ' S' + s.season : '')).join('、')}），根目录散放的文件不算`);
  const st = by(ST);
  ok(st && st.zh === '怪奇物语' && st.en === 'Stranger Things' && st.season === 4 && st.declared === 9 && st.res === '4K' &&
     st.hdr === 'DV' && st.audio === 'Atmos' && st.brand === 'Netflix' && st.episodes === 5 && st.complete === false && st.title === '怪奇物语',
    '目录名解析：中英名、第 4 季、共 9 集、4K 杜比视界全景声、Netflix；样片与字幕不算集，1080p 重复版合并');
  ok(st && st.tmdbId === 66732 && st.year === '2022' && st.total === 9 && st.added === '2026-03-05T00:00:00Z',
    'TMDB 补上编号、这一季的年份、集数；入库时间取最新那集');
  const lou = by(LOU);
  ok(lou && lou.zh === '最后生还者' && lou.title === '最后生还者' && lou.year === '2025' && lou.tmdbId === 100088 && lou.brand === 'HBO',
    '只有英文名的目录：中文名由 TMDB 补（最后生还者），年份是第二季的 2025 而不是首播的 2023');
  const fh = by('/ram2/繁花 全30集 4K 国语');
  ok(fh && fh.zh === '繁花' && fh.declared === 30 && fh.langs.join() === '国语' && fh.episodes === 3 && fh.complete === false, '中文目录：全 30 集 / 国语，目前 3 集');
  ok(by('/ram2/Fargo/Season 1') && by('/ram2/Fargo/Season 2') && by('/ram2/Fargo/Season 2').episodes === 2 && by('/ram2/Fargo/Season 2').title === '冰血暴',
    'Season 1 / Season 2 子目录各算一季；特别篇与花絮目录不算');
  ok(by('/ram2/Mixed Show#S1') && by('/ram2/Mixed Show#S1').episodes === 2 && by('/ram2/Mixed Show#S2') && by('/ram2/Mixed Show#S2').season === 2,
    '一个目录混着两季：按文件里的季号拆成两张卡');

  const lists = H.tv.lists, calls = H.tmdb.calls.length;
  const t1 = await get('/api/tv');
  await settle();
  ok(t1.body.series.length === 7 && H.tv.lists === lists && H.tmdb.calls.length === calls, '10 分钟内再取：直接用存着的表，不再列目录、不再查 TMDB');

  const e1 = await get('/api/tv/episodes?path=' + encodeURIComponent(ST));
  ok(e1.status === 200 && e1.body.series.id === st.id && e1.body.episodes.map(e => e.ep).join() === '1,2,3,4,5' &&
     e1.body.episodes[2].name === 'Stranger.Things.S04E03.2160p.mkv', '分集表：按集号排，同一集留大的那个版本');
  const e2 = await get('/api/tv/episodes?path=' + encodeURIComponent('/ram2/繁花 全30集 4K 国语'));
  ok(e2.body.episodes.map(e => e.ep).join() === '1,2,10' && e2.body.episodes[2].path === '/ram2/繁花 全30集 4K 国语/第十集.mp4', '「第十集」认成第 10 集');
  const e3 = await get('/api/tv/episodes?path=' + encodeURIComponent('/ram2/没有这部剧'));
  ok(e3.status === 404, '不存在的剧：404');

  const s2 = await get('/api/tmdb/season?id=60622&season=2');
  const eps = s2.body.episodes || [];
  ok(eps.length === 2 && eps[0].name === '等待达美航空' && eps[0].overview === 'EN: Waiting for Dutch' && eps[1].overview === '中文简介' &&
     eps[0].still === 'https://image.tmdb.org/t/p/w780/s1.jpg' && eps[0].runtime === 50, 'TMDB 一季：中文集名，中文简介缺的补英文，剧照 w780');
  const n = H.tmdb.calls.length;
  await get('/api/tmdb/season?id=60622&season=2'); await settle();
  ok(H.tmdb.calls.length === n, '一季的分集信息有缓存');

  const m1 = await get('/api/tmdb?query=Fargo&type=tv&logo=1&year=2015');
  ok(m1.body && m1.body.type === 'tv' && m1.body.id === 60622 && m1.body.posterClean === 'https://image.tmdb.org/t/p/w780/clean.jpg',
    'type=tv：同名电影《冰血暴》(1996) 不会顶掉剧集；第二季的年份也能搜到；带纯净海报');
  const m2 = await get('/api/tmdb?query=Fargo');
  ok(m2.body && m2.body.type === 'movie' && m2.body.id === 275, '不带 type：老规矩，电影优先');

  /* 字标那一问问到了才算数（logoChecked）：「TMDB 上确实没有字标」与「这次没问成」分得清 ——
     前端首页只出有字标的剧集，靠的就是这一点；没问成的那份不进缓存，好了以后再问就有 */
  ok(m1.body.logo === 'https://image.tmdb.org/t/p/w500/logo.png' && m1.body.logoChecked === true, '全量结果带字标，logoChecked = true');
  H.tmdb.shows.push({ id: 777001, name: '没有字标的剧', original: 'No Logo Show', first: '2024-01-01', logo: null, seasons: [{ n: 1, air: '2024-01-01', count: 8 }] },
    { id: 777002, name: '字标那一问出错的剧', original: 'Shaky Logo Show', first: '2024-01-01', seasons: [{ n: 1, air: '2024-01-01', count: 8 }] });
  const nl = await get('/api/tmdb?id=777001&type=tv&logo=1');
  ok(nl.body && nl.body.id === 777001 && nl.body.logo === null && nl.body.logoChecked === true, 'TMDB 上确实没有字标：logo 为空、logoChecked = true');
  H.tmdb.fail = p => p === '/tv/777002/images';
  const sr = await H.call('/api/tmdb?id=777002&type=tv&logo=1', 'GET', { Cookie: cookie });
  const sb = await sr.json(); await settle();
  H.tmdb.fail = null;
  const nCalls = H.tmdb.calls.length;
  const sb2 = (await get('/api/tmdb?id=777002&type=tv&logo=1')).body; await settle();
  ok(sb && sb.id === 777002 && sb.logo === null && sb.logoChecked === false && /max-age=120/.test(sr.headers.get('cache-control') || '')
    && H.tmdb.calls.length > nCalls && sb2.logoChecked === true && !!sb2.logo,
    `字标那一问出错：logoChecked = false、浏览器只留两分钟（${sr.headers.get('cache-control')}）、不进边缘缓存 —— 好了再问就拿到字标`);
  H.tmdb.shows = H.tmdb.shows.filter(x => x.id < 777000);

  // TV 目录不存在 → 空表（前端据此整段不显示），不报错
  H.env.TV_FOLDER = '/nope';
  const t2 = await get('/api/tv');
  await settle();
  ok(t2.status === 200 && Array.isArray(t2.body.series) && t2.body.series.length === 0, 'TV_FOLDER 不存在：回空表');
  delete H.env.TV_FOLDER; delete H.env.TMDB_API_KEY;
  H.tv.entries = []; H.tv.pageSize = 0;
}

console.log('\n■ /auto：传完就能播放（v25.1，用户要求：在 auto 文件夹时就立即可用）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); return { status: r.status, body: await r.json() }; };
  const f = (p, size = 1000, at = '2026-11-20T00:00:00Z') => ({ path_display: p, size, server_modified: at });
  const GOT = '/auto/Game.of.Thrones.S02.1080p.[Full-4]-Cuven®';
  H.tv.entries = [
    f('/auto/Heat.1995.1080p.BluRay.mkv', 9e9),                                         // 直接放着的：电影
    f('/auto/Ronin.1998.2160p/Ronin.1998.2160p.mkv', 8e9), f('/auto/Ronin.1998.2160p/sample.mkv', 10),   // 只装一部片的文件夹：电影
    f(`${GOT}/Game.of.Thrones.S02E01.mkv`), f(`${GOT}/Game.of.Thrones.S02E02.mkv`),       // 好几集：剧集
    f('/auto/Chernobyl.S01.2160p/Chernobyl.S01E01.mkv'),                                 // 只有一个文件但有季号 / 集号：剧集
    f('/auto/Loose.Show.S01E01.mkv'),                                                    // 散放的一集：哪边都不算
    f('/auto/avc_inband.mkv', 5e9),                                                      // 和片库本体同名（测重复影片巡检碰不到 /auto）
    f('/ram2/Fargo/Season 1/Fargo.S01E01.mkv'),
  ];
  H.tmdb.shows = [
    { id: 1399, name: '权力的游戏', original: 'Game of Thrones', first: '2011-04-17', seasons: [{ n: 2, air: '2012-04-01', count: 10 }] },
    { id: 87108, name: '切尔诺贝利', original: 'Chernobyl', first: '2019-05-06', seasons: [{ n: 1, air: '2019-05-06', count: 5 }] },
    { id: 60622, name: '冰血暴', original: 'Fargo', first: '2014-04-15', seasons: [{ n: 1, air: '2014-04-15', count: 10 }] },
  ];
  H.env.TMDB_API_KEY = 'tmdb-test';
  delete H.env.TV_FOLDER; delete H.env.AUTO_FOLDER; delete H.env.AUTO_SYNC_KEY;

  const all = await get('/api/all?refresh=' + Date.now());
  await settle();
  const vp = (all.body.videos || []).map(v => v.path);
  ok(all.status === 200 && vp.includes('/auto/Heat.1995.1080p.BluRay.mkv') && vp.includes('/auto/Ronin.1998.2160p/Ronin.1998.2160p.mkv'),
    '/api/all：/auto 里直接放着的、只装一部片的文件夹里的，都当电影给（不用等挪进片库）');
  ok(!vp.some(p => /sample|Game\.of\.Thrones|Chernobyl|Loose\.Show/.test(p)) && vp.some(p => p.startsWith('/Movies/')),
    '/api/all：样片、剧集的分集、散放的单集不当电影；片库本体照旧都在');

  const tv = await get('/api/tv?refresh=1');
  await settle();
  const sp = (tv.body.series || []).map(x => x.path);
  const got = (tv.body.series || []).find(x => x.path === GOT);
  ok(got && got.season === 2 && got.episodes === 2 && got.tmdbId === 1399 && sp.includes('/auto/Chernobyl.S01.2160p') && sp.includes('/ram2/Fargo/Season 1'),
    `/api/tv：/auto 里的剧集一级文件夹进剧集表（权力的游戏 S2 两集、TMDB 1399），和 /ram2 的放在一起（${sp.join('、')}）`);
  ok(!sp.some(p => /Heat|Ronin/.test(p)), '/api/tv：认成电影的不进剧集表');
  const ep = await get('/api/tv/episodes?path=' + encodeURIComponent(GOT));
  ok(ep.status === 200 && ep.body.episodes.map(e => e.ep).join() === '1,2', '/auto 里的剧集一样有分集表（能直接播）');

  const sync = await H.call('/api/auto/sync?item=' + encodeURIComponent('Heat.1995.1080p.BluRay.mkv') + '&item=' + encodeURIComponent(GOT.slice(6)) +
    '&item=' + encodeURIComponent('Ronin.1998.2160p') + '&item=Nope.mkv&tv=1', 'POST', {});
  const sj = await sync.json(); await settle();
  ok(sync.status === 200 && sj.has['Heat.1995.1080p.BluRay.mkv'] === true && sj.has[GOT.slice(6)] === true && sj.has['Ronin.1998.2160p'] === true && sj.has['Nope.mkv'] === false,
    '/api/auto/sync：不带 Cookie 也能叫（请求添加 Worker 用），电影按文件名、剧集按文件夹名回收录了没有', sj);
  const dup = await get('/api/dupes?minMb=0');
  ok(dup.status === 200 && !JSON.stringify(dup.body.groups || []).includes('/auto/'), '重复影片巡检（会删文件）碰不到 /auto 里的片子');
  const health = await (await H.call('/health', 'GET', {})).text();
  ok(/\/auto（传完就能播放）/.test(health), '健康页有一行 /auto 的情况');

  H.env.AUTO_SYNC_KEY = 'sync-key';
  // v25.5：不带口令的不再 403（App 的「立即播放」兜底就是不带口令的 POST）—— 只有带了、但带错的才 403
  const s403 = await H.call('/api/auto/sync?item=x', 'POST', { 'x-sync-key': 'wrong-key' });
  const sNoKey = await H.call('/api/auto/sync?item=x', 'POST', {});
  const s200 = await H.call('/api/auto/sync?item=x', 'POST', { 'x-sync-key': 'sync-key' });
  ok(s403.status === 403 && sNoKey.status === 200 && s200.status === 200, '配了 AUTO_SYNC_KEY：带错口令 403，带对了 200；不带口令的（App）200（走便宜的那条路）');
  delete H.env.AUTO_SYNC_KEY;

  H.env.AUTO_FOLDER = 'off';
  const off = await (await H.call('/api/auto/sync?item=x', 'POST', {})).json();
  await get('/api/refresh'); await settle();          // 下一次预热（cron / webhook）把 /auto 那一层拿掉，库指纹跟着翻
  const all2 = await get('/api/all?refresh=' + Date.now());
  await settle();
  ok(off.off === 1 && !(all2.body.videos || []).some(v => v.path.startsWith('/auto/')), 'AUTO_FOLDER=off：不收录 /auto，同步接口回 off（请求添加照旧等人挪）');
  delete H.env.AUTO_FOLDER; delete H.env.TMDB_API_KEY;
  H.tv.entries = []; H.tmdb.shows = [];
  await get('/api/tv?refresh=1'); await settle();
}

console.log('\n■ 追踪码：[auto-m550-r13] / [auto-tv1399s2-r14]（v25.2，用户要求：名字里带 auto-tmdb唯一码-内部代码，持续追踪）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); return { status: r.status, body: await r.json() }; };
  const post = async (u, body) => {
    const r = await H.worker.fetch(new Request('https://w.test' + u, { method: 'POST', headers: { 'Content-Type': 'application/json', Cookie: cookie }, body: JSON.stringify(body) }), H.env, H.ctx);
    return { status: r.status, body: await r.json() };
  };
  const f = (p, size = 1000) => ({ path_display: p, size, server_modified: '2026-11-21T00:00:00Z' });
  const SHOW = '/auto/Some.Show.S01.1080p.WEB-DL.[auto-tv777s1-r22]';
  const MOVED_TV = '/ram2/Other Show 2001 1080p [auto-tv778s1-r24]';
  // 被工作人员挪进片库本体（/Movies）的那部：在样片目录里放一个小文件
  const MOVED = 'Moved.Film.2001.1080p.[auto-m950-r23].mkv';
  fs.writeFileSync(path.join(H.SAMPLES, MOVED), Buffer.alloc(2048));
  H.tv.entries = [
    f('/auto/Heat.1995.1080p.BluRay.[auto-m949-r2001].mkv', 9e9),
    f(`${SHOW}/Some.Show.S01E01.mkv`), f(`${SHOW}/Some.Show.S01E02.mkv`),
    f(`${MOVED_TV}/Other.Show.S01E01.mkv`), f(`${MOVED_TV}/Other.Show.S01E02.mkv`),
  ];
  H.tmdb.movies = [{ id: 949, title: '盗火线', en: 'Heat', date: '1995-12-15', query: 'zzz-nothing' },
                   { id: 950, title: '挪走的片', en: 'Moved Film', date: '2001-01-01', query: 'zzz-nothing2' }];
  H.tmdb.shows = [{ id: 777, name: '某部剧', original: 'Nothing Like The Folder', first: '2024-01-01', seasons: [{ n: 1, air: '2024-01-01', count: 8 }] },
                  { id: 778, name: '另一部剧', original: 'Also Unrelated', first: '2001-01-01', seasons: [{ n: 1, air: '2001-01-01', count: 6 }] }];
  H.env.TMDB_API_KEY = 'tmdb-test';
  delete H.env.AUTO_FOLDER; delete H.env.AUTO_SYNC_KEY;

  const tb = await post('/api/tmdb-batch', { queries: [{ name: 'Heat.1995.1080p.BluRay.[auto-m949-r2001].mkv' }] });
  const heat = tb.body['Heat.1995.1080p.BluRay.[auto-m949-r2001].mkv'];
  ok(heat && heat.id === 949 && heat.title === '盗火线' && heat.year === '1995', `带追踪码的文件名直接按 TMDB 编号认（搜索搜不到也认得出；请求编号 r2001 不会被当成年份）：${heat && heat.title} ${heat && heat.year}`);

  const tv = await get('/api/tv?refresh=1');
  await settle();
  const show = (tv.body.series || []).find(x => x.path === SHOW);
  const moved = (tv.body.series || []).find(x => x.path === MOVED_TV);
  ok(show && show.tmdbId === 777 && show.code === '22' && show.season === 1 && show.title === '某部剧' && !/auto-/.test(show.en || ''),
    `剧集文件夹带追踪码：TMDB 编号当场就有（777），中文名按编号取（${show && show.title}），片名里不带追踪码`);
  ok(moved && moved.tmdbId === 778 && moved.year === '2001' && !/auto-/.test(moved.en || ''), '挪进 /ram2 的那一季照样带着追踪码认出来；年份是 2001 不是请求编号');

  await new Promise(r => setTimeout(r, 10_100));       // 同步接口 10 秒内最多真列一次：等上一段的那次过期
  const sync = await H.call('/api/auto/sync?code=2001&code=22&code=23&code=24&code=999', 'POST', {});
  const w = (await sync.json()).where || {};
  await settle();
  ok(w['2001'] && w['2001'].auto === true && w['2001'].kind === 'movie' && /Heat/.test(w['2001'].path), '按追踪码找：还在 /auto 里的电影', w['2001']);
  ok(w['22'] && w['22'].auto === true && w['22'].kind === 'tv' && w['22'].ready === true, '按追踪码找：还在 /auto 里的剧集（认出了 TMDB 编号才算 ready）', w['22']);
  ok(w['23'] && w['23'].auto === false && w['23'].path === '/Movies/' + MOVED, '按追踪码找：已经挪进片库本体的电影，回新位置', w['23']);
  ok(w['24'] && w['24'].auto === false && w['24'].path === MOVED_TV, '按追踪码找：已经挪进 /ram2 的剧集，回新位置', w['24']);
  ok(!('999' in w), '找不到的追踪码不回');

  fs.unlinkSync(path.join(H.SAMPLES, MOVED));
  delete H.env.TMDB_API_KEY;
  H.tv.entries = []; H.tmdb.shows = []; H.tmdb.movies = [];
  await get('/api/tv?refresh=1'); await get('/api/refresh'); await settle();
}

console.log('\n■ 追踪码优先：/auto 里是电影还是剧集先看追踪码；按 TMDB 编号找（v25.3）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); return { status: r.status, body: await r.json() }; };
  const f = (p, size = 1000) => ({ path_display: p, size, server_modified: '2026-11-21T00:00:00Z' });
  const MF = '/auto/Some.Movie.2019.1080p.[auto-m951-r31]';
  const TV1 = '/auto/One.Episode.Special.[auto-tv779s1-r32]';
  H.tv.entries = [
    f(`${MF}/Some.Movie.2019.1080p.CD1.mkv`, 4e9), f(`${MF}/Some.Movie.2019.1080p.mkv`, 9e9), f(`${MF}/Bonus.Clip.mkv`, 2e8),   // 追踪码说电影：几个文件也取最大的那个
    f(`${TV1}/One.Episode.Special.mkv`, 3e9),                                                                                    // 追踪码说剧集：只有一个文件也是一季
    f('/auto/Loose.Show.Episode.[auto-tv780s1-r33].mkv', 1e9),                                                                   // 剧集的追踪码散放着：不当电影
  ];
  H.tmdb.movies = [{ id: 951, title: '某部电影', en: 'Some Movie', date: '2019-01-01', query: 'zzz-n' }];
  H.tmdb.shows = [{ id: 779, name: '特别篇', original: 'Nope', first: '2024-01-01', seasons: [{ n: 1, air: '2024-01-01', count: 1 }] }];
  H.env.TMDB_API_KEY = 'tmdb-test';
  delete H.env.AUTO_FOLDER; delete H.env.AUTO_SYNC_KEY;
  await get('/api/refresh'); await settle();
  const all = await get('/api/all?x=' + Date.now());
  const vp = (all.body.videos || []).map(v => v.path).filter(p => p.startsWith('/auto/'));
  ok(vp.length === 1 && vp[0] === `${MF}/Some.Movie.2019.1080p.mkv`, `[auto-m…] 的文件夹：一定是电影，取最大的那个正片（文件夹里还有 CD1、花絮也不当剧集）：${vp.join('、')}`);
  const tv = await get('/api/tv?refresh=1'); await settle();
  const sp = (tv.body.series || []).map(x => x.path).filter(p => p.startsWith('/auto/'));
  ok(sp.length === 1 && sp[0] === TV1 && (tv.body.series || []).find(x => x.path === TV1).tmdbId === 779,
    `[auto-tv…] 的文件夹：只有一个文件也是剧集的一季（TMDB 779）；散放的剧集追踪码文件哪边都不算：${sp.join('、')}`);

  await new Promise(r => setTimeout(r, 10_100));       // 同步接口 10 秒内最多真列一次
  const s1 = await (await H.call('/api/auto/sync?tmdb=m951&tmdb=tv779s1&tmdb=m1', 'POST', {})).json();
  await settle();
  ok(s1.found && s1.found.m951 && s1.found.m951.code === '31' && s1.found.m951.kind === 'movie' && s1.found.tv779s1 && s1.found.tv779s1.code === '32' && !s1.found.m1,
    '按 TMDB 编号找（m951 / tv779s1）：回片库里带这个码的那一部和它的请求编号；没有的不回', s1.found);

  delete H.env.TMDB_API_KEY;
  H.tv.entries = []; H.tmdb.shows = []; H.tmdb.movies = [];
  await get('/api/tv?refresh=1'); await get('/api/refresh'); await settle();
}

console.log('\n■ /auto/ram2：剧集那一层（v25.4，用户要求：电影路径还是 /auto，剧集改成 /auto/ram2）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); return { status: r.status, body: await r.json() }; };
  const f = (p, size = 1000) => ({ path_display: p, size, server_modified: '2026-11-24T00:00:00Z' });
  const L = '/auto/ram2';
  const A1 = `${L}/Show.A.S01.1080p.WEB-DL.[auto-tv801s1-r42]`;   // 同一部剧的两季：各是一季
  const A2 = `${L}/Show.A.S02.1080p.WEB-DL.[auto-tv801s2-r43]`;
  const B1 = `${L}/Show.B.2024.[auto-tv802s1-r44]`;               // 只有一个文件、文件名没有集号：这一层里照样是一季
  const U1 = `${L}/Untagged.Show.S01.1080p`;                      // 没有追踪码（人手放进来的）：这一层里照样是一季
  const MV = '/auto/New.Movie.2025.1080p.[auto-m960-r41].mkv';    // 电影照旧直接放在 /auto
  const OLD = '/auto/Old.Show.S03.1080p.[auto-tv803s3-r45]';      // 以前的样子：剧集文件夹直接放在 /auto 下面
  const OLDM = '/auto/Old.Movie.2001.1080p';                      // 以前的样子：只装一部片的文件夹
  const nm = p => p.split('/').pop();
  H.tv.entries = [
    f(MV, 8e9),
    f(`${A1}/Show.A.S01E01.mkv`), f(`${A1}/Show.A.S01E02.mkv`),
    f(`${A2}/Show.A.S02E01.mkv`), f(`${A2}/Show.A.S02E02.mkv`), f(`${A2}/Show.A.S02E03.mkv`),
    f(`${B1}/Special.mkv`, 3e9),
    f(`${U1}/Untagged.Show.S01E01.mkv`),
    f(`${L}/Stray.File.mkv`, 2e9),                                 // 散放在这一层的：哪边都不算
    f(`${OLD}/Old.Show.S03E01.mkv`), f(`${OLD}/Old.Show.S03E02.mkv`),
    f(`${OLDM}/Old.Movie.2001.1080p.mkv`, 7e9),
  ];
  H.tmdb.movies = [{ id: 960, title: '新电影', en: 'New Movie', date: '2025-01-01', query: 'zzz-n960' }];
  H.tmdb.shows = [
    { id: 801, name: '甲剧', original: 'Nothing A', first: '2023-01-01', seasons: [{ n: 1, air: '2023-01-01', count: 2 }, { n: 2, air: '2024-01-01', count: 3 }] },
    { id: 802, name: '乙剧', original: 'Nothing B', first: '2024-01-01', seasons: [{ n: 1, air: '2024-01-01', count: 1 }] },
    { id: 803, name: '老剧', original: 'Nothing Old', first: '2019-01-01', seasons: [{ n: 3, air: '2021-01-01', count: 2 }] },
  ];
  H.env.TMDB_API_KEY = 'tmdb-test';
  delete H.env.AUTO_FOLDER; delete H.env.AUTO_SYNC_KEY; delete H.env.AUTO_TV_SUB; delete H.env.TV_FOLDER;

  // 纯函数：分类、条目名、AUTO_TV_SUB
  {
    const X = await H.internals();
    const ents = H.tv.entries.map(e => ({ '.tag': 'file', name: nm(e.path_display), ...e }));
    const c = X.autoClassify('/auto', ents, 'ram2');
    ok([...c.tvSub].sort().join('|') === [A1, A2, B1, U1].map(p => nm(p).toLowerCase()).sort().join('|') && c.tvDir === L,
      `autoClassify：/auto/ram2 下面每个子文件夹各是一季（${[...c.tvSub].join('、')}）`);
    ok(![...c.tv].includes('ram2') && [...c.tv].join() === nm(OLD).toLowerCase(), 'autoClassify：ram2 自己不算一级的剧集文件夹；以前直接放在 /auto 的剧集照旧认');
    ok(c.movies.map(v => v.path).sort().join('|') === [MV, `${OLDM}/Old.Movie.2001.1080p.mkv`].sort().join('|'),
      'autoClassify：电影照旧（直接放着的、只装一部片的文件夹）；ram2 里散放的文件、只有一集的那一季都不当电影');
    const off = X.autoClassify('/auto', ents, '');
    ok([...off.tv].includes('ram2') && !off.tvSub.size, 'AUTO_TV_SUB=off（sub 为空）：和 v25.3 一模一样，不分层');
    const mv = X.autoClassify('/auto', [...ents, { '.tag': 'file', name: 'x.mkv', path_display: `${L}/Moved.Film.[auto-m961-r47]/x.mkv`, size: 9 },
      { '.tag': 'file', name: 'Loose.[auto-m962-r48].mkv', path_display: `${L}/Loose.[auto-m962-r48].mkv`, size: 9 }], 'ram2');
    ok(mv.movies.some(v => /auto-m961/.test(v.path)) && mv.movies.some(v => /auto-m962/.test(v.path)) && !mv.tvSub.has('moved.film.[auto-m961-r47]'),
      '这一层里带 [auto-m…] 的（不该放这儿，放错了也不丢）：照追踪码当电影');
    ok(X.autoTvSub({}) === 'ram2' && X.autoTvSub({ AUTO_TV_SUB: '' }) === 'ram2' && X.autoTvSub({ AUTO_TV_SUB: '/tv/' }) === 'tv' &&
      X.autoTvSub({ AUTO_TV_SUB: 'a/b' }) === 'ram2' && X.autoTvSub({ AUTO_TV_SUB: 'off' }) === '', 'AUTO_TV_SUB：默认 ram2，去掉斜杠，多级的不认，off 关掉');
    const i1 = X.autoItemOf(`${A2}#S2`, '/auto', 'ram2'), i2 = X.autoItemOf('/auto/RAM2/Some.Show', '/auto', 'ram2');
    ok(i1 && i1.name === nm(A2) && i1.sub === 'ram2' && i2 && i2.name === 'Some.Show' && i2.sub === 'RAM2' &&
      X.autoItemOf(L, '/auto', 'ram2') === null && X.autoItemOf(MV, '/auto', 'ram2').name === nm(MV) && X.autoItemOf('/ram2/x', '/auto', 'ram2') === null,
      'autoItemOf：ram2 里的取第二级（不分大小写，#S2 不算进名字），ram2 自己不是条目，/auto 外面的不算');
  }

  await get('/api/refresh'); await settle();
  const all = await get('/api/all?x=' + Date.now());
  const vp = (all.body.videos || []).map(v => v.path).filter(p => p.startsWith('/auto/'));
  ok(vp.sort().join('|') === [MV, `${OLDM}/Old.Movie.2001.1080p.mkv`].sort().join('|'),
    `/api/all：电影照旧直接在 /auto（新旧两种放法都在），/auto/ram2 里的一部都不当电影：${vp.join('、')}`);

  const tv = await get('/api/tv?refresh=1'); await settle();
  const S = tv.body.series || [];
  const by = p => S.find(x => x.path === p);
  const a1 = by(A1), a2 = by(A2), b1 = by(B1);
  ok(a1 && a2 && a1.season === 1 && a2.season === 2 && a1.tmdbId === 801 && a2.tmdbId === 801 && a1.code === '42' && a2.code === '43' &&
    a1.episodes === 2 && a2.episodes === 3 && a1.id !== a2.id && a1.folder === nm(A1),
    `/api/tv：/auto/ram2 下面的子文件夹各是一季（甲剧 S1 两集、S2 三集，追踪码 42 / 43 都在）`);
  ok(b1 && b1.episodes === 1 && b1.tmdbId === 802 && b1.season === 1 && by(U1) && by(U1).episodes === 1,
    '/api/tv：这一层里只有一个文件、没有追踪码的子文件夹也各是一季');
  ok(!S.some(x => x.path.toLowerCase() === L || x.folder === 'ram2' || x.title === 'ram2' || /Stray/.test(x.path)),
    '/api/tv：ram2 这个文件夹自己不是剧；散放在这一层的文件不成一季');
  const old = by(OLD);
  ok(old && old.season === 3 && old.episodes === 2 && old.tmdbId === 803 && old.code === '45', '/api/tv：以前直接放在 /auto 下面的剧集照旧认');
  const ep = await get('/api/tv/episodes?path=' + encodeURIComponent(A2));
  ok(ep.status === 200 && ep.body.episodes.map(e => e.ep).join() === '1,2,3' && ep.body.episodes[0].path === `${A2}/Show.A.S02E01.mkv`,
    '/auto/ram2 里的一季一样有分集表（能直接播）');

  // 放错进这一层的电影（带 [auto-m…]，散放的文件、装着它的文件夹各一部）：ram2 里有了电影，问 ram2 自己也还是 false
  // （v25.3 拿 /auto 下面第一级当名字，这时就会把 ram2 记成收录了）
  const LM = `${L}/Loose.[auto-m962-r48].mkv`, FM = `${L}/Moved.Film.[auto-m961-r47]`;
  H.tv.entries.push(f(LM, 4e9), f(`${FM}/x.mkv`, 5e9));
  const q = [nm(A1), nm(A2), 'ram2/' + nm(B1), 'ram2', nm(OLD), nm(MV), nm(OLDM), 'Nope', nm(LM), nm(FM)].map(n => 'item=' + encodeURIComponent(n)).join('&');
  const sync = await H.call(`/api/auto/sync?tv=1&${q}&code=42&code=43&code=44&code=45&code=41&tmdb=tv801s1&tmdb=tv801s2&tmdb=tv802s1&tmdb=m960`, 'POST', {});
  const sj = await sync.json(); await settle();
  const h = sj.has || {};
  ok(sync.status === 200 && sj.tvSub === 'ram2' && h[nm(A1)] === true && h[nm(A2)] === true && h['ram2/' + nm(B1)] === true &&
    h[nm(OLD)] === true && h[nm(MV)] === true && h[nm(OLDM)] === true && h.ram2 === false && h.Nope === false,
    '/api/auto/sync?item=&tv=1：/auto/ram2 里的按那一季的文件夹名找得到（写成 ram2/名字 也认），ram2 自己是 false，以前的放法照旧', sj.has);
  ok(h[nm(LM)] === true && h[nm(FM)] === true && h.ram2 === false,
    '/api/auto/sync：ram2 里放错的电影按自己的文件名 / 文件夹名算收录了，ram2 自己照样是 false', sj.has);
  H.tv.entries = H.tv.entries.filter(e => e.path_display !== LM && !e.path_display.startsWith(FM + '/'));
  const w = sj.where || {};
  ok(w['42'] && w['42'].path === A1 && w['42'].auto === true && w['42'].kind === 'tv' && w['42'].ready === true &&
    w['43'] && w['43'].path === A2 && w['44'] && w['44'].path === B1 && w['45'] && w['45'].path === OLD && w['41'] && w['41'].kind === 'movie',
    'code=：按追踪码找得到 /auto/ram2 里的每一季（还在 /auto 里、认出了编号）', w);
  const fd = sj.found || {};
  ok(fd.tv801s1 && fd.tv801s1.code === '42' && fd.tv801s2 && fd.tv801s2.code === '43' && fd.tv801s2.path === A2 && fd.tv802s1 && fd.tv802s1.code === '44' && fd.m960 && fd.m960.code === '41',
    'tmdb=：同一部剧的两季各找各的（tv801s1 / tv801s2），电影照旧', fd);
  const health = await (await H.call('/health', 'GET', {})).text();
  ok(/剧集在 \/auto\/ram2/.test(health), '健康页的 /auto 那一行写着剧集那一层在哪儿');

  // 剧集那一层改名（AUTO_TV_SUB=tv）：照样每个子文件夹一季，tv 自己不是剧
  H.env.AUTO_TV_SUB = 'tv';
  const C1 = '/auto/tv/Show.C.[auto-tv804s1-r46]';
  H.tv.entries.push(f(`${C1}/Show.C.S01E01.mkv`), f(`${C1}/Show.C.S01E02.mkv`));
  H.tmdb.shows.push({ id: 804, name: '丙剧', original: 'Nothing C', first: '2025-01-01', seasons: [{ n: 1, air: '2025-01-01', count: 2 }] });
  const tvc = await get('/api/tv?refresh=1'); await settle();
  const Sc = tvc.body.series || [];
  ok(Sc.some(x => x.path === C1 && x.tmdbId === 804 && x.episodes === 2) && !Sc.some(x => x.path.toLowerCase() === '/auto/tv'),
    'AUTO_TV_SUB=tv：/auto/tv 下面的子文件夹各是一季，tv 自己不是剧');
  delete H.env.AUTO_TV_SUB;

  // 这一层就在 TV_FOLDER 里面（TV_FOLDER=/auto/ram2）：本体那一遍已经收了，不重复叠
  const D1 = `${L}/Show.D.2024.[auto-tv805s1-r49]`;               // 两个文件、都没有集号
  H.tv.entries.push(f(`${D1}/Special.mkv`), f(`${D1}/Other.mkv`));
  H.tmdb.shows.push({ id: 805, name: '丁剧', original: 'Nothing D', first: '2024-01-01', seasons: [{ n: 1, air: '2024-01-01', count: 2 }] });
  H.env.TV_FOLDER = L;
  const tvf = await get('/api/tv?refresh=1'); await settle();
  const Sf = tvf.body.series || [];
  ok(Sf.filter(x => x.path === A1).length === 1 && Sf.filter(x => x.path === A2).length === 1 && Sf.some(x => x.path === OLD),
    'TV_FOLDER=/auto/ram2：每一季只出现一次（不重复叠），/auto 下面以前的剧集照旧在');
  // 两遍分到的是同一组（按小写的文件夹名），带集号的重复了分集表也会去掉，只看 A1 / A2 看不出叠没叠；
  // 文件名没有集号的才看得出来：叠了就成了「Special、Special」「Other、Other、Special、Special」
  const sfB = Sf.find(x => x.path === B1), sfD = Sf.find(x => x.path === D1);
  const epB = await get('/api/tv/episodes?path=' + encodeURIComponent(B1)), epD = await get('/api/tv/episodes?path=' + encodeURIComponent(D1));
  ok(sfB && sfB.episodes === 1 && sfD && sfD.episodes === 2 && epB.body.episodes.length === 1 &&
    epD.body.episodes.map(e => e.name).join() === 'Other.mkv,Special.mkv',
    'TV_FOLDER=/auto/ram2：没有集号的那几集也不重复叠（乙剧 1 集、丁剧 2 集，分集表一样）',
    { B1: sfB && sfB.episodes, D1: sfD && sfD.episodes, epD: (epD.body.episodes || []).map(e => e.name) });
  delete H.env.TV_FOLDER;

  delete H.env.TMDB_API_KEY;
  H.tv.entries = []; H.tmdb.shows = []; H.tmdb.movies = [];
  await get('/api/tv?refresh=1'); await get('/api/refresh'); await settle();
}

console.log('\n■ v25.5：/api/auto/sync 与剧集表 —— /auto 没变不重扫不重写、TMDB 不重复查、跨 isolate 一致、Dropbox 限流先用旧回答');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  // 这一段的时间可以往前拨（memo / 新鲜度）；只用新开的模块实例（一个实例 = 一个 isolate），不碰 H.worker，结束时还原
  const realNow = Date.now; let off = 0; Date.now = () => realNow() + off;
  const WURL = pathToFileURL(path.join(HERE, '..', 'Stream_v25.js')).href;
  let isoN = 0;
  const iso = async () => (await import(`${WURL}?v255=${++isoN}`)).default;
  // R2 / KV 替身：put 回 etag、head 带 customMetadata（和真绑定一样）
  const r2 = () => {
    const m = new Map(), st = { get: 0, head: 0, put: 0, bytes: 0, keys: [], got: [] }; let n = 0;
    const meta = v => ({ etag: v.etag, httpEtag: `"${v.etag}"`, uploaded: v.at, size: v.body.length, customMetadata: { ...v.cm } });
    return { m, st,
      json: k => (m.get(k) ? JSON.parse(m.get(k).body) : null),
      async get(k) { st.get++; st.got.push(k); const v = m.get(k); return v ? { ...meta(v), json: async () => JSON.parse(v.body), text: async () => v.body } : null; },
      async head(k) { st.head++; const v = m.get(k); return v ? meta(v) : null; },
      async put(k, body, o = {}) { st.put++; st.bytes += String(body).length; st.keys.push(k);
        const v = { body: String(body), etag: 'e' + (++n), at: new Date(), cm: { ...(o.customMetadata || {}) } }; m.set(k, v); return meta(v); },
      async delete(k) { m.delete(k); } };
  };
  const kv = () => { const m = new Map(); return { m,
    async get(k, o) { const v = m.get(k); return v == null ? null : (o && (o === 'json' || o.type === 'json')) ? JSON.parse(v) : v; },
    async put(k, v) { m.set(k, String(v)); } }; };
  const mkEnv = (extra = {}) => { const e = { ...H.env, FILE_CACHE: r2(), LIB_STATE: kv() }; delete e.AUTH_SECRET; return Object.assign(e, extra); };
  // 数 Dropbox 列目录（按目录）、TMDB；hook 可以改回包 / 拖慢
  const baseFetch = globalThis.fetch;
  const net = { by: {}, hook: null };
  globalThis.fetch = async (input, init = {}) => {
    const req = input instanceof Request ? input : new Request(input, init);
    const u = new URL(req.url);
    let k = u.host;
    if (u.host === 'api.dropboxapi.com' && u.pathname.startsWith('/2/files/list_folder')) {
      const b = await req.clone().json().catch(() => ({}));
      k = 'list:' + (b.cursor ? 'continue' : String(b.path || '').toLowerCase());
    }
    net.by[k] = (net.by[k] || 0) + 1;
    if (net.hook) { const r = await net.hook(u, k, req); if (r) return r; }
    return baseFetch(req);
  };
  const reset = (...envs) => { net.by = {}; H.tmdb.calls.length = 0; for (const e of envs) Object.assign(e.FILE_CACHE.st, { get: 0, head: 0, put: 0, bytes: 0, keys: [], got: [] }); };
  const call = async (W, E, u, method = 'GET', headers = {}, { wait = true } = {}) => {
    const t0 = realNow();
    const r = await W.fetch(new Request('https://w.test' + u, { method, headers }), E, H.ctx);
    const out = { status: r.status, ms: realNow() - t0, ra: r.headers.get('Retry-After'), body: await r.json().catch(() => null) };
    if (wait) await settle();
    return out;
  };
  const f = (p, size = 1e9, at = '2026-11-24T00:00:00Z') => ({ path_display: p, size, server_modified: at });
  const nm = p => p.split('/').pop();
  const TVK = 'tv/list-v1.json', SNAPK = 'file-list-v2.json';
  const autoSeasons = j => ((j && j.series) || []).filter(s => s.path.startsWith('/auto/')).map(s => s.path);
  const season = (i, eps = 2) => {
    const dir = `/auto/ram2/Batch.Show.${i}.S01.1080p.WEB-DL.[auto-tv${900 + i}s1-r${500 + i}]`;
    if (!H.tmdb.shows.some(x => x.id === 900 + i)) H.tmdb.shows.push({ id: 900 + i, name: '批量剧' + i, original: 'Batch ' + i, first: '2024-01-01', seasons: [{ n: 1, air: '2024-01-01', count: eps }] });
    return { dir, name: nm(dir), files: Array.from({ length: eps }, (_, e) => f(`${dir}/Batch.Show.${i}.S01E0${e + 1}.mkv`)) };
  };
  const movie = i => ({ path: `/auto/Batch.Movie.${i}.2024.1080p.[auto-m${700 + i}-r${600 + i}].mkv`, code: String(600 + i) });
  const LIB = [f('/ram2/Fargo/Season 1/Fargo.S01E01.mkv'), f('/ram2/Fargo/Season 1/Fargo.S01E02.mkv')];
  H.tv.pageSize = 0; H.tmdb.shows = []; H.tmdb.movies = [];
  delete H.env.TV_FOLDER; delete H.env.AUTO_FOLDER; delete H.env.AUTO_SYNC_KEY; delete H.env.AUTO_TV_SUB;

  try {
    // ── stream-1：/auto 没变的那一下催促只列一次 /auto，不重扫剧集目录、不写 R2；只问 code= / tmdb= 的不列 Dropbox ──
    {
      const E = mkEnv({ TMDB_API_KEY: 'tmdb-test' });
      const A = await iso();
      H.tv.entries = [...LIB];
      await call(A, E, '/api/all'); await call(A, E, '/api/tv?refresh=1');            // cron 已经热过：快照 + 剧集表都在 R2
      const S = [0, 1, 2, 3].map(i => season(i)), M = [0, 1].map(movie);
      H.tv.entries.push(...S.flatMap(s => s.files), ...M.map(m => f(m.path, 8e9)));     // 一批落地
      const q = [...S.map(s => s.name), ...M.map(m => nm(m.path))].map(n => 'item=' + encodeURIComponent(n)).join('&') + '&tv=1&code=500&code=600';
      reset(E);
      const s1 = await call(A, E, '/api/auto/sync?' + q, 'POST');
      const tm1 = H.tmdb.calls.filter(c => /^\/tv\/90\d$/.test(c.path)).length;
      ok(s1.status === 200 && Object.values(s1.body.has).every(Boolean) && net.by['list:/ram2'] === 1 && E.FILE_CACHE.st.keys.includes(SNAPK) && E.FILE_CACHE.st.keys.includes(TVK),
        `刚落地：/auto 变了 → 剧集目录重扫一次、快照和剧集表各写一次，${Object.keys(s1.body.has).length} 个都收录了`, { by: net.by, keys: E.FILE_CACHE.st.keys });
      ok(tm1 === 4, `带追踪码的新一季只查一次 TMDB（mtById 取回来的详情直接用，不原样再取一遍）：4 季 ${tm1} 次`);
      off += 30_000; reset(E);
      E.OS_ADMIN_TOKEN = 'a'.repeat(32);                                     // 强制重列：没口令的 5 分钟一次（还要在 R2 记一笔），后台的不限
      await call(A, E, '/api/tv?refresh=1', 'GET', { authorization: 'Bearer ' + E.OS_ADMIN_TOKEN });   // 像 cron 那样整棵重扫一遍：内容没变
      ok(net.by['list:/ram2'] === 1 && !E.FILE_CACHE.st.keys.includes(TVK), '剧集表重扫一遍、内容没变：不重写 R2 里那 1–2 MB（cron 每分钟一轮，以前每轮都写）', E.FILE_CACHE.st.keys);
      off += 61_000; reset(E);
      const s2 = await call(A, E, '/api/auto/sync?' + q, 'POST');
      const lists = Object.entries(net.by).filter(([k]) => k.startsWith('list:'));
      ok(s2.status === 200 && Object.values(s2.body.has).every(Boolean) && s2.body.where['500'] && s2.body.where['600'] &&
        lists.length === 1 && net.by['list:/auto'] === 1 && E.FILE_CACHE.st.put === 0 && !E.FILE_CACHE.st.got.some(k => k === SNAPK || k === TVK) && !H.tmdb.calls.length,
        `一分钟后的催促（什么都没变）：只列一次 /auto，剧集目录不重扫、R2 不写也不读整份（${E.FILE_CACHE.st.head} 次 head）、不查 TMDB`, { by: net.by, r2: E.FILE_CACHE.st });
      off += 11_000; reset(E);
      const s3 = await call(A, E, '/api/auto/sync?code=500&code=601&tmdb=tv900s1&tmdb=m701', 'POST');
      ok(s3.status === 200 && s3.body.where['500'] && s3.body.where['601'] && s3.body.found.tv900s1 && s3.body.found.m701 &&
        !Object.keys(net.by).some(k => k.startsWith('list:')) && E.FILE_CACHE.st.put === 0,
        '只问 code= / tmdb= 的（去重、追踪）：不列 Dropbox，查快照和存着的剧集表', { by: net.by });
    }

    // ── stream-2：TMDB 慢（超过同步接口等的 3.5 秒）：后台那一轮不把还没查完的再查一遍；查完的存进 R2 ──
    {
      const E = mkEnv({ TMDB_API_KEY: 'tmdb-test' });
      const B = await iso();
      H.tv.entries = [...LIB];
      await call(B, E, '/api/tv?refresh=1');
      const S = Array.from({ length: 12 }, (_, i) => season(20 + i));
      H.tv.entries.push(...S.flatMap(s => s.files));
      reset(E);
      net.hook = async (u) => { if (u.host === 'api.themoviedb.org') await new Promise(r => setTimeout(r, 1300)); };
      const s = await call(B, E, '/api/auto/sync?tv=1&' + S.map(x => 'item=' + encodeURIComponent(x.name)).join('&'), 'POST', {}, { wait: false });
      await settle(); net.hook = null;
      const tm = H.tmdb.calls.filter(c => /^\/tv\/9\d\d$/.test(c.path)).map(c => c.path);
      const stored = E.FILE_CACHE.json(TVK);
      ok(s.status === 200 && Object.values(s.body.has).every(Boolean) && s.ms < 6000, `TMDB 每次 1.3 秒：同步接口照样 ${s.ms}ms 回答（带追踪码的不等 TMDB）`);
      ok(tm.length === 12 && new Set(tm).size === 12, `12 季、TMDB 慢到同步接口等不完：每季只查一次（共 ${tm.length} 次；以前 24–48 次）`);
      ok(stored && S.every(x => (stored.meta['#tv:' + x.name.match(/auto-tv(\d+)s1/)[1] + '|1'] || {}).id > 0),
        '等不完的那几季查完以后补进表里、存进 R2（别的 isolate 不用再查）');
    }

    // ── stream-3：一个 isolate 同步了，另一个 isolate 的 /api/tv 马上看得到；扫得慢的旧那一轮不拿旧的 /auto 盖掉新表 ──
    {
      const E = mkEnv();
      const [A, B, C0, D] = [await iso(), await iso(), await iso(), await iso()];
      H.tv.entries = [...LIB, f('/auto/Old.Movie.2001.mkv', 5e9)];
      const S = season(40);
      await call(A, E, '/api/tv?refresh=1');
      H.tv.entries.push(...S.files);
      const sb = await call(B, E, '/api/auto/sync?tv=1&item=' + encodeURIComponent(S.name), 'POST');
      off += 21_000;                                                         // App 接着来拉 /api/tv（每个 isolate 20 秒和 R2 对一次）
      const ta = await call(A, E, '/api/tv');
      ok(sb.body.has[S.name] === true && autoSeasons(ta.body).includes(S.dir), 'B 同步完（请求添加据此告诉用户「可以播放」）：A 的 /api/tv 20 秒内就列出这一季（不用等满 10 分钟）');

      // C0：/auto 列过一次（落地前），它的剧集表那一轮在剧集目录上卡住；这时 B 同步、存了新表；C0 那一轮扫完再存
      H.tv.entries = H.tv.entries.filter(e => !e.path_display.startsWith(S.dir));
      off += 20 * 60_000;
      await call(C0, E, '/api/tv?refresh=1');                                // C0：落地前的表 + 落地前那份 /auto（_autoMem）
      let release, hit; const gate = new Promise(r => { release = r; }), gateHit = new Promise(r => { hit = r; }); let armed = true;
      net.hook = async (u, k) => { if (armed && k === 'list:/ram2') { armed = false; hit(); await gate; } };
      off += 11 * 60_000 - 5_000;                                           // C0 的表过期了（> 10 分钟），/auto 那份还在 15 秒里
      await call(C0, E, '/api/refresh', 'GET', {}, { wait: false });          // 预热顺手列 /auto（落地前）
      await call(C0, E, '/api/tv', 'GET', {}, { wait: false });              // 后台那一轮开始：卡在剧集目录上
      await Promise.race([gateHit, new Promise(r => setTimeout(r, 5000))]); armed = false;
      await new Promise(r => setTimeout(r, 20));
      H.tv.entries.push(...S.files);                                         // 这时落地
      const sb2 = await call(B, E, '/api/auto/sync?tv=1&item=' + encodeURIComponent(S.name), 'POST', {}, { wait: false });
      release(); await settle(); net.hook = null;
      const stored = E.FILE_CACHE.json(TVK);
      const td = await call(D, E, '/api/tv');
      ok(sb2.body.has[S.name] === true && stored.series.some(x => x.path === S.dir) && autoSeasons(td.body).includes(S.dir),
        'C0 那一轮（落地前开始、拿着落地前的 /auto）比 B 晚存：R2 里的表照样有这一季，新 isolate 的 /api/tv 也有', { stored: stored.series.map(x => x.path) });
    }

    // ── stream-4：同步接口改 /auto 那一层时用 R2 里现在那份快照，不拿 30 秒的内存副本把别处刚写的改动盖回去 ──
    {
      const E = mkEnv();
      const [A, C, D] = [await iso(), await iso(), await iso()];
      const FILM = 'Moved.Film.2002.1080p.[auto-m951-r951].mkv';
      H.tv.entries = [...LIB, f('/auto/' + FILM, 8e9), f('/auto/Other.Movie.2003.mkv', 8e9)];
      const a0 = await call(A, E, '/api/all');
      fs.writeFileSync(path.join(H.SAMPLES, FILM), Buffer.alloc(2048));    // 工作人员把它从 /auto 挪进片库
      H.tv.entries = H.tv.entries.filter(e => !e.path_display.endsWith(FILM));
      try {
        await call(C, E, '/api/refresh');                                    // 别的 isolate 的预热：R2 快照里它在 /Movies
        H.tv.entries.push(f('/auto/New.Arrival.2024.mkv', 8e9));             // 又落地一部：A 这次同步要改 /auto 那一层、写快照
        reset(E);
        const s = await call(A, E, `/api/auto/sync?item=New.Arrival.2024.mkv&code=951`, 'POST');   // A 的内存副本还是 30 秒内的那份
        const snap = E.FILE_CACHE.json(SNAPK);
        const all = await call(D, E, '/api/all');
        const inA0 = (a0.body.videos || []).some(v => v.path === '/auto/' + FILM);
        const allP = (all.body.videos || []).map(v => v.path);
        ok(inA0 && E.FILE_CACHE.st.keys.includes(SNAPK) && snap.videos.some(v => v.path === '/Movies/' + FILM) && snap.auto.videos.some(v => /New\.Arrival/.test(v.path)) &&
          allP.includes('/Movies/' + FILM) && allP.includes('/auto/New.Arrival.2024.mkv') && s.body.has['New.Arrival.2024.mkv'] === true &&
          s.body.where['951'] && s.body.where['951'].path === '/Movies/' + FILM && s.body.where['951'].auto === false,
          'A 同步、改写 /auto 那一层时 R2 里已经是挪过之后的快照：写回去的是它（片子在 /Movies，没被 A 的旧副本抹掉），追踪码也回新位置', { where: s.body.where, all: allP.filter(p => /Moved|Arrival/.test(p)) });
      } finally { fs.unlinkSync(path.join(H.SAMPLES, FILM)); }
    }

    // ── stream-5：Dropbox 出错 / 限流：先回上一次的回答（stale），记住别再去撞；剧集目录列不出来，电影的回答照样给 ──
    {
      const E = mkEnv();
      const F = await iso();
      H.tv.entries = [...LIB, f('/auto/Heat.1995.mkv', 9e9)];
      const ok0 = await call(F, E, '/api/auto/sync?item=Heat.1995.mkv&tv=1', 'POST');
      off += 11_000;
      net.hook = async (u, k) => (k === 'list:/auto' ? new Response('busy', { status: 503 }) : null);
      reset(E);
      const e1 = await call(F, E, '/api/auto/sync?item=Heat.1995.mkv&tv=1', 'POST');
      const n1 = net.by['list:/auto'] || 0;
      const e2 = await call(F, E, '/api/auto/sync?item=Heat.1995.mkv&tv=1', 'POST');
      ok(ok0.status === 200 && e1.status === 200 && e1.body.stale === 1 && e1.body.has['Heat.1995.mkv'] === true && e2.status === 200 && e2.body.stale === 1 &&
        n1 === 2 && (net.by['list:/auto'] || 0) === 2, `Dropbox 503：回上一次的回答（200 + stale），不是 503；下一次不再去列（/auto 一共列了 ${net.by['list:/auto']} 次）`);

      const G = await iso();
      net.hook = null; await call(G, E, '/api/auto/sync?item=Heat.1995.mkv', 'POST');
      off += 11_000; reset(E);
      net.hook = async (u, k) => (k === 'list:/auto' ? new Response('{"error_summary":"too_many_requests/"}', { status: 429, headers: { 'Retry-After': '300' } }) : null);
      const r1 = await call(G, E, '/api/auto/sync?item=Heat.1995.mkv', 'POST');
      ok(r1.status === 200 && r1.body.stale === 1 && r1.ms < 3000 && net.by['list:/auto'] === 1,
        `Dropbox 429 Retry-After: 300：不空等两次 10 秒（${r1.ms}ms），回上一次的回答，接下来 5 分钟不再去列`);

      const K = await iso();
      net.hook = null; await call(K, E, '/api/auto/sync?item=Heat.1995.mkv&tv=1', 'POST');
      const S = season(50), M = movie(50);
      H.tv.entries.push(...S.files, f(M.path, 8e9));
      off += 11_000; reset(E);
      net.hook = async (u, k) => (k === 'list:/ram2' ? new Response('{"error_summary":"too_many_requests/"}', { status: 429, headers: { 'Retry-After': '300' } }) : null);
      const r2 = await call(K, E, `/api/auto/sync?tv=1&item=${encodeURIComponent(nm(M.path))}&item=${encodeURIComponent(S.name)}`, 'POST');
      ok(r2.status === 200 && r2.body.has[nm(M.path)] === true && r2.ms < 3000,
        `只有剧集目录 429（tv=1）：电影的回答照样给（${r2.ms}ms，不是 503）`, r2.body.has);

      const N = await iso(), E2 = mkEnv();
      net.hook = async (u, k) => (k === 'list:/auto' ? new Response('busy', { status: 503 }) : null);
      const r3 = await call(N, E2, '/api/auto/sync?item=Heat.1995.mkv', 'POST');
      ok(r3.status === 503 && +r3.ra >= 1, `一次都没答过、Dropbox 又列不出来：才回 503（Retry-After: ${r3.ra}）`);
      net.hook = null;
    }

    // ── stream-6：剧集表后台重扫时 /auto 列不出来：/auto 里的那几季照旧留在表里（和电影那一层一样先用上一份） ──
    {
      const E = mkEnv();
      const T = await iso();
      const S = [60, 61, 62].map(i => season(i));
      H.tv.entries = [...LIB, ...S.flatMap(s => s.files)];
      const t0 = await call(T, E, '/api/tv?refresh=1');
      off += 11 * 60_000;
      net.hook = async (u, k) => (k === 'list:/auto' ? new Response('busy', { status: 503 }) : null);
      await call(T, E, '/api/tv');                                            // 过期 → 后台重扫，/auto 503
      net.hook = null;
      const t1 = await call(T, E, '/api/tv');
      const stored = E.FILE_CACHE.json(TVK);
      ok(autoSeasons(t0.body).length === 3 && autoSeasons(t1.body).length === 3 && t1.body.at > t0.body.at &&
        stored.series.filter(x => x.path.startsWith('/auto/')).length === 3,
        `/auto 503 的那一轮重扫：/auto 的 3 季照旧在表里（${autoSeasons(t1.body).length}），存进 R2 的也是`);
    }

    // ── stream-7：配了 AUTO_SYNC_KEY 也不挡 App（不带口令的走便宜的路）；只收 POST ──
    {
      const exp = Math.floor(realNow() / 1000) + 3600;
      const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
      const E = mkEnv({ AUTO_SYNC_KEY: 'sync-key', AUTH_SECRET: H.SECRET });
      const P = await iso();
      H.tv.entries = [...LIB, f('/auto/Heat.1995.mkv', 9e9)];
      const g = await call(P, E, '/api/auto/sync?item=Heat.1995.mkv', 'GET');
      const bad = await call(P, E, '/api/auto/sync?item=Heat.1995.mkv', 'POST', { 'x-sync-key': 'nope' });
      const good = await call(P, E, '/api/auto/sync?item=Heat.1995.mkv&tv=1', 'POST', { 'x-sync-key': 'sync-key' });
      const S = season(70);
      H.tv.entries.push(...S.files);
      off += 31_000; reset(E);
      const app = await call(P, E, '/api/auto/sync?tv=1&item=' + encodeURIComponent(S.name), 'POST', {}, { wait: false });
      const app2 = await call(P, E, '/api/auto/sync?tv=1&item=' + encodeURIComponent(S.name), 'POST', {}, { wait: false });
      await settle();
      const lists = net.by['list:/auto'] || 0;
      const tv = await call(P, E, '/api/tv', 'GET', { Cookie: cookie });
      ok(g.status === 405 && bad.status === 403 && good.status === 200 && app.status === 200 && app2.status === 200 && lists === 1,
        `配了 AUTO_SYNC_KEY：GET ${g.status}、口令错 ${bad.status}、口令对 ${good.status}；App（不带口令、没登录）${app.status} 不再 403，30 秒内只真列一次 /auto（${lists}）`);
      ok(app.body.has[S.name] === false && autoSeasons(tv.body).includes(S.dir),
        '不带口令的：剧集目录不在前台重扫（这一次回 false），交给后台那一轮 —— 之后 /api/tv 就有这一季');
      off += 31_000; reset(E);
      const S2 = season(71); H.tv.entries.push(...S2.files);
      const ck = await call(P, E, '/api/auto/sync?tv=1&item=' + encodeURIComponent(S2.name), 'POST', { Cookie: cookie });
      ok(ck.status === 200 && ck.body.has[S2.name] === true, '带登录 Cookie 的（AUTH_SECRET 开着时）：和带口令一样，当场重扫、回 true');
    }
  } finally {
    globalThis.fetch = baseFetch;
    Date.now = realNow;
    net.hook = null;
    await settle();
    H.tv.entries = []; H.tmdb.shows = []; H.tmdb.movies = [];
  }
}

console.log('\n■ 预告片：IMDb 直链优先，被拒时退到 TMDB 登记的 YouTube 官方预告');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); return { status: r.status, cc: r.headers.get('cache-control'), body: await r.json() }; };
  H.env.TMDB_API_KEY = 'tmdb-test';
  const mp4 = 'https://imdb-video.media-imdb.com/vi1/1080.mp4?Expires=1794453949&Signature=x';
  H.imdb.status = 200; H.imdb.calls = 0;
  H.imdb.title = { id: 'tt0111161', titleText: { text: 'The Shawshank Redemption' }, releaseYear: { year: 1994 }, plot: null, images: { edges: [] },
    primaryVideos: { edges: [{ node: { id: 'vi1', name: { value: 'Trailer' }, runtime: { value: 120 }, contentType: { displayName: { value: 'Trailer' } },
      thumbnail: null, playbackURLs: [{ displayName: { value: '1080p' }, videoMimeType: 'MP4', url: mp4 }] } }] } };
  const r0 = await get('/api/imdb/video?id=tt0111161&stills=0');
  ok(r0.body.video && r0.body.video.best === mp4 && r0.body.yt === null && /max-age=21600/.test(r0.cc), 'IMDb 给得出直链：照旧用直链 MP4（缓存 6 小时，短于签名有效期）');

  H.imdb.status = 403; H.imdb.calls = 0;
  H.tmdb.find.tt15239678 = { movie_results: [{ id: 693134 }], tv_results: [] };
  H.tmdb.videos['movie/693134'] = [
    { iso_639_1: 'en', key: 'Way9Dexny3w', site: 'YouTube', size: 1080, type: 'Trailer', official: true, published_at: '2023-12-21T00:00:00.000Z', name: 'Official Trailer 3' },
    { iso_639_1: 'en', key: 'U2Qp5pL3ovA', site: 'YouTube', size: 2160, type: 'Teaser', official: true, published_at: '2023-05-03T00:00:00.000Z', name: 'Teaser' },
    { iso_639_1: 'zh', key: 'zhTrailer01', site: 'YouTube', size: 1080, type: 'Trailer', official: true, published_at: '2024-02-01T00:00:00.000Z', name: '终极预告' },
    { iso_639_1: 'en', key: 'fanTrailer1', site: 'YouTube', size: 2160, type: 'Trailer', official: false, published_at: '2024-03-01T00:00:00.000Z', name: 'Fan made' },
    { iso_639_1: 'en', key: '123456789ab', site: 'Vimeo', size: 1080, type: 'Trailer', official: true, published_at: '2024-03-01T00:00:00.000Z', name: 'Vimeo' },
  ];
  const t0 = Date.now();
  const r1 = await get('/api/imdb/video?id=tt15239678&stills=0');
  ok(r1.body.video === null && r1.body.yt && r1.body.yt.key === 'zhTrailer01' && r1.body.yt.official && H.imdb.calls === 1 && Date.now() - t0 < 3000,
    `IMDb 回 403：退到 TMDB 的官方预告（${r1.body.yt && r1.body.yt.name}，${Date.now() - t0}ms，不等满超时）`);
  ok(/max-age=259200/.test(r1.cc), '只有 YouTube 预告的回包缓存 3 天');

  H.tmdb.videos['movie/27205'] = [{ iso_639_1: 'en', key: 'YoHD9XEInc0', site: 'YouTube', size: 1080, type: 'Trailer', official: true, published_at: '2010-05-01T00:00:00.000Z', name: 'Trailer' }];
  const c0 = H.tmdb.calls.length;
  const r2 = await get('/api/imdb/video?id=tt1375666&tmdb=27205&type=movie&stills=0');
  ok(r2.body.yt && r2.body.yt.key === 'YoHD9XEInc0' && H.imdb.calls === 1 && H.tmdb.calls.length - c0 === 1,
    'IMDb 刚拒绝过：下一部不再去问它；带着 TMDB 编号只要一次请求');

  await settle();
  const c1 = H.tmdb.calls.length;
  const r3 = await get('/api/imdb/video?id=tt15239678&stills=0');
  ok(r3.body.yt && r3.body.yt.key === 'zhTrailer01' && H.tmdb.calls.length === c1, '同一部再问：走缓存');

  H.tmdb.movies = [{ id: 275, title: 'Fargo', date: '1996-03-08' }];
  H.tmdb.videos['movie/275'] = [{ iso_639_1: 'en', key: 'h2tY82z3xXU', site: 'YouTube', size: 480, type: 'Trailer', official: true, published_at: '2016-01-01T00:00:00.000Z', name: 'Trailer' }];
  const r4 = await get('/api/imdb/video?query=Fargo&year=1996&stills=0');
  ok(r4.body.yt && r4.body.yt.key === 'h2tY82z3xXU', '只有片名和年份：TMDB 搜到再取预告');
  const r5 = await get('/api/imdb/video?query=NoSuchFilm&stills=0');
  ok(r5.status === 200 && r5.body.video === null && r5.body.yt === null, '查无此片：空回包，前端退回剧照');
  await settle();
  delete H.env.TMDB_API_KEY;
}

console.log('\n■ 片名匹配：文件名 → TMDB（候选打分、校验、宁缺毋滥）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const clear = async () => { await settle(); caches.default.m.clear(); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const batch = async (names, logo = false) => {
    const r = await H.worker.fetch(new Request('https://w.test/api/tmdb-batch', { method: 'POST', headers: { 'Content-Type': 'application/json', Cookie: cookie },
      body: JSON.stringify({ queries: names.map(name => ({ name, logo })) }) }), H.env, H.ctx);
    await settle();
    return r.json();
  };
  const one = async (name, logo) => (await batch([name], logo))[name];
  H.env.TMDB_API_KEY = 'tmdb-test';
  H.tmdb.shows = [{ id: 7001, name: '某部冷门剧', original: 'Some Obscure Film', first: '1990-01-01',
    seasons: [{ n: 1, air: '1990-01-01', count: 8 }, { n: 9, air: '2015-03-01', count: 8 }] }];
  H.tmdb.movies = [
    // 同名不同年 + 续集：「Dune」三部都会被搜出来，最热门的是续集
    { id: 841, query: 'dune', title: '沙丘', en: 'Dune', date: '1984-12-14', pop: 40, votes: 3000 },
    { id: 438631, query: 'dune', title: '沙丘', en: 'Dune', date: '2021-09-15', pop: 120, votes: 12000, backdrop: '/b438631.jpg' },
    { id: 693134, query: 'dune part two', q: ['dune'], title: '沙丘2', en: 'Dune: Part Two', date: '2024-02-27', pop: 300, votes: 6000 },
    // 片名本身带年份
    { id: 335984, query: 'blade runner 2049', title: '银翼杀手2049', en: 'Blade Runner 2049', date: '2017-10-04', pop: 80 },
    { id: 78, query: 'blade runner', q: ['blade runner 2049'], title: '银翼杀手', en: 'Blade Runner', date: '1982-06-25', pop: 90 },
    { id: 464052, query: 'wonder woman 1984', title: '神奇女侠1984', en: 'Wonder Woman 1984', date: '2020-12-16', pop: 60 },
    { id: 297762, query: 'wonder woman', q: ['wonder woman 1984'], title: '神奇女侠', en: 'Wonder Woman', date: '2017-05-30', pop: 70 },
    // 续集号
    { id: 10193, query: 'toy story 3', title: '玩具总动员3', en: 'Toy Story 3', date: '2010-06-16', pop: 50 },
    { id: 301528, query: 'toy story 4', q: ['toy story 3'], title: '玩具总动员4', en: 'Toy Story 4', date: '2019-06-19', pop: 90 },
    // 中英文名都在文件名里；前作更热门、也会被搜出来
    { id: 842675, query: 'the wandering earth ii', q: ['流浪地球2'], title: '流浪地球2', en: 'The Wandering Earth II', original: '流浪地球2', lang: 'zh', date: '2023-01-22', pop: 40 },
    { id: 535167, query: 'the wandering earth', q: ['the wandering earth ii', '流浪地球2'], title: '流浪地球', en: 'The Wandering Earth', original: '流浪地球', lang: 'zh', date: '2019-02-05', pop: 90 },
    // 原名不是英文：只能靠英文名认
    { id: 496243, query: 'parasite', title: '寄生虫', en: 'Parasite', original: '기생충', lang: 'ko', countries: ['KR'], date: '2019-05-30' },
    // 罗马音文件名：搜得到，但中英文名、原名都对不上 → 取别名表才认得出
    { id: 372058, query: 'kimi no na wa', title: '你的名字。', en: 'Your Name.', original: '君の名は。', lang: 'ja', date: '2016-08-26', aka: ['Kimi no Na wa.'] },
    // TMDB 上没有海报
    { id: 900001, query: 'no art film', title: '没有海报的片子', en: 'No Art Film', date: '2011-01-01', poster: null },
    { id: 900002, query: 'shaky', title: '网络抖动', en: 'Shaky', date: '2012-01-01' },
  ];
  await clear();
  let r = await batch(['Dune.1984.1080p.BluRay.mkv', 'Dune.mkv', 'Dune.Part.Two.2024.2160p.WEB-DL.DV.mkv']);
  ok(r['Dune.1984.1080p.BluRay.mkv']?.id === 841 && r['Dune.mkv']?.id === 438631 && r['Dune.Part.Two.2024.2160p.WEB-DL.DV.mkv']?.id === 693134,
    `同名不同年 / 续集：《沙丘》1984 → ${r['Dune.1984.1080p.BluRay.mkv']?.year}、不带年份 → ${r['Dune.mkv']?.year}（片名一样里票数最多的，不是更热门的续集）、《沙丘2》→ ${r['Dune.Part.Two.2024.2160p.WEB-DL.DV.mkv']?.year}`);
  r = await batch(['Blade.Runner.2049.2017.2160p.UHD.BluRay.x265-GRP.mkv', 'Wonder.Woman.1984.2020.1080p.WEB-DL.mkv']);
  ok(r['Blade.Runner.2049.2017.2160p.UHD.BluRay.x265-GRP.mkv']?.id === 335984 && r['Wonder.Woman.1984.2020.1080p.WEB-DL.mkv']?.id === 464052,
    `片名里的年份留在片名里：${r['Blade.Runner.2049.2017.2160p.UHD.BluRay.x265-GRP.mkv']?.title}、${r['Wonder.Woman.1984.2020.1080p.WEB-DL.mkv']?.title}（原来会截成《银翼杀手》《神奇女侠》）`);
  r = await batch(['Toy.Story.3.mkv']);
  ok(r['Toy.Story.3.mkv']?.id === 10193, `续集号对不上的不认：Toy.Story.3 → ${r['Toy.Story.3.mkv']?.title}（更热门的 4 也被搜出来了）`);
  r = await batch(['流浪地球2.The.Wandering.Earth.II.2023.2160p.WEB-DL.H265.mkv', 'Parasite.2019.1080p.mkv']);
  ok(r['流浪地球2.The.Wandering.Earth.II.2023.2160p.WEB-DL.H265.mkv']?.id === 842675 && r['Parasite.2019.1080p.mkv']?.id === 496243 && r['Parasite.2019.1080p.mkv']?.title === '寄生虫',
    `中英文名都用上：${r['流浪地球2.The.Wandering.Earth.II.2023.2160p.WEB-DL.H265.mkv']?.title}；原名是韩文的靠英文名认：${r['Parasite.2019.1080p.mkv']?.title}`);
  const para = r['Parasite.2019.1080p.mkv'];
  ok(para?.original_language === 'ko' && Array.isArray(para?.origin_country),
    `简要结果带原始语言（${para?.original_language}，App「首选音轨 · 自然」按它挑原声；电影的搜索结果没有出品地区：${JSON.stringify(para?.origin_country)}）`);
  const paraFull = await one('Parasite.2019.1080p.mkv', true);
  ok(paraFull?.original_language === 'ko' && JSON.stringify(paraFull?.origin_country) === '["KR"]',
    `全量结果从详情里补上出品地区：${paraFull?.original_language} / ${JSON.stringify(paraFull?.origin_country)}`);
  H.tmdb.calls.length = 0;
  r = await batch(['Kimi.no.Na.wa.2016.BluRay.1080p.mkv']);
  ok(r['Kimi.no.Na.wa.2016.BluRay.1080p.mkv']?.id === 372058 && H.tmdb.calls.some(c => c.path === '/movie/372058' && /alternative_titles/.test(c.q.append_to_response || '')),
    `罗马音文件名：取别名表认出《${r['Kimi.no.Na.wa.2016.BluRay.1080p.mkv']?.title}》`);
  // v25.41：「原名 AKA 英文名」、年份写了两遍、片名和规格词同名、The Director's Cut、「某某 1」—— 以前都认不出，App 里看不到
  H.tmdb.movies.push(
    { id: 1220564, query: 'The Secret Agent', title: '密探', original: 'O Agente Secreto', lang: 'pt', date: '2025-09-10', q: ['O Agente Secreto'] },
    { id: 1317437, query: 'The Bridge', title: 'The Bridge', date: '2024-03-01', votes: 3 },
    { id: 1081012, query: 'Aftermath', title: '爆裂崩塌', date: '2024-11-14', votes: 90, aka: ['The Bridge'] },
    { id: 1280738, query: 'The Furious', en: 'The Furious', title: '火遮眼', original: '火遮眼', lang: 'zh', date: '2026-06-12' },
    { id: 814889, query: 'Never Let Go', title: '千万别松手', date: '2024-09-18' },
    { id: 1202479, query: 'Opus', title: '致命著作', date: '2025-03-13' },
    { id: 753342, query: 'Napoleon', title: '拿破仑', date: '2023-11-22', votes: 3000 },
    { id: 472521, query: 'Napoleon The', title: 'Napoleon: The Ticket', date: '2016-01-01' },
    { id: 20353, query: 'Some Franchise', title: '某系列', date: '2010-07-08' });
  const v41 = { 'O Agente Secreto AKA The Secret Agent 2025 FRA V2 BluRay 2160p DTS-HDMA5.1-GRP.mkv': 1220564,
    'The.Bridge.AKA.Aftermath.2024.Bluray.2160p.DTS-HDMA5.1-GRP.mkv': 1081012, 'The Furious AKA Huo zhe yan 2025 USA BluRay REMUX UHD-GRP.mkv': 1280738,
    'Never.Let.Go.2024.2024.1080p.BluRay.x264-GRP.mkv': 814889, 'Opus.2025.2160p.iTunes.WEB-DL.DDP.5.1-GRP.mkv': 1202479,
    'Napoleon.The.Directors.Cut.1080p.ATVP.WEB-DL.H265-GRP.mkv': 753342, 'Some.Franchise.1.2010.UHD.BluRay.2160p-GRP.mkv': 20353 };
  r = await batch(Object.keys(v41));
  if (!Object.entries(v41).every(([n, id]) => r[n]?.id === id)) console.log('   ', JSON.stringify(Object.fromEntries(Object.keys(v41).map(n => [n.slice(0, 30), r[n] && r[n].id]))));
  ok(Object.entries(v41).every(([n, id]) => r[n]?.id === id), 'v25.41：两个名字的、年份写两遍的、和规格词同名的、导演剪辑版、「某某 1」都认得对', Object.fromEntries(Object.keys(v41).map(n => [n.slice(0, 30), r[n] && r[n].id])));
  r = await batch(['Nobody Knows AKA Neither Does Anyone 2025 BluRay 1080p-GRP.mkv', 'Some.Franchise.1.2015.1080p-GRP.mkv']);
  ok(Object.values(r).filter(x => x && typeof x === 'object').length === 0, 'v25.41：两个名字都搜不到的、去掉 1 以后年份对不上的，照旧算没有', r);
  H.tmdb.calls.length = 0;
  r = await batch(['Some.Obscure.Film.2015.1080p.mkv', 'Movie.Name.2019.1080p-sample.mkv', 'Totally.Unknown.Thing.2020.mkv']);
  ok(r['Some.Obscure.Film.2015.1080p.mkv'] === null && r['Totally.Unknown.Thing.2020.mkv'] === null,
    '电影认不上时不拿剧集顶：同名老剧那年播过一季也不认（首播 1990 ≠ 2015）；搜不到的就是没有（null）');
  ok(r['Movie.Name.2019.1080p-sample.mkv'] === null && !H.tmdb.calls.some(c => /movie name/i.test(c.q.query || '')), '样片 / 预告 / 花絮：直接回没有，不去搜');
  r = await batch(['No.Art.Film.2011.mkv']);
  ok(r['No.Art.Film.2011.mkv'] && r['No.Art.Film.2011.mkv'].id === 900001 && r['No.Art.Film.2011.mkv'].poster === null, 'TMDB 上没有海报：认得出，但 poster 为空（前端据此不显示）');
  await clear();
  H.itunes.results = [{ trackName: 'No Art Film', releaseDate: '2011-03-01T00:00:00Z', artworkUrl100: 'https://is1.mzstatic.com/image/thumb/a/100x100bb.jpg' }];
  r = await batch(['No.Art.Film.2011.mkv']);
  ok(/mzstatic/.test(r['No.Art.Film.2011.mkv']?.poster || ''), 'TMDB 没有海报时用 iTunes 补一张（片名、年份对得上的那条）');
  await clear();
  H.itunes.results = [{ trackName: 'No Art Film 2', releaseDate: '2016-03-01T00:00:00Z', artworkUrl100: 'https://is1.mzstatic.com/image/thumb/b/100x100bb.jpg' },
    { trackName: 'Something Else', releaseDate: '2011-03-01T00:00:00Z', artworkUrl100: 'https://is1.mzstatic.com/image/thumb/c/100x100bb.jpg' }];
  r = await batch(['No.Art.Film.2011.mkv']);
  ok(r['No.Art.Film.2011.mkv']?.poster === null, 'iTunes 只有续集 / 别的片子：不拿来顶（原来取第一条）');
  await clear();
  H.itunes.results = [{ trackName: 'Dune', releaseDate: '2021-10-22T00:00:00Z', artworkUrl100: 'https://is1.mzstatic.com/image/thumb/d/100x100bb.jpg' }];
  const full = await one('Dune.1984.1080p.BluRay.mkv', true);
  ok(full && full.id === 841 && !/mzstatic/.test(full.poster || '') && full.artworkSource === 'tmdb',
    '详情页：iTunes 搜到的是 2021 版 → 不换海报（TMDB 认的是 1984 版）');
  await clear();
  H.itunes.results = [{ trackName: 'Dune', releaseDate: '2021-10-22T00:00:00Z', artworkUrl100: 'https://is1.mzstatic.com/image/thumb/e/100x100bb.jpg' }];
  const full2 = await one('Dune.2021.2160p.mkv', true);
  ok(full2 && /mzstatic/.test(full2.poster || '') && /image\.tmdb\.org/.test(full2.backdrop || ''),
    '对得上的 iTunes 海报照用，但横向背景仍是 TMDB 的剧照（iTunes 只有竖版海报）');
  H.itunes.results = null;
  // TMDB 出错：这一项不回（不是 null），也不缓存；好了以后正常认
  await clear();
  H.tmdb.fail = (path, q) => /shaky/i.test(q.query || '');
  r = await batch(['Shaky.2012.mkv', 'Parasite.2019.1080p.mkv']);
  ok(!('Shaky.2012.mkv' in r) && r['Parasite.2019.1080p.mkv']?.id === 496243, 'TMDB 出错的那一项不回（前端过会儿再问），别的照常');
  H.tmdb.fail = null;
  r = await batch(['Shaky.2012.mkv']);
  ok(r['Shaky.2012.mkv']?.id === 900002, '出错那次没被当成「没有」缓存下来：恢复后正常认出');
  // 单条接口：剧集按编号取（剧集表认好的那部）
  const byId = await (await H.call('/api/tmdb?id=7001&type=tv&logo=1', 'GET', { Cookie: cookie })).json();
  ok(byId && byId.id === 7001 && byId.type === 'tv' && byId.title === '某部冷门剧', `/api/tmdb?id=&type=tv：按编号取，不再按名字重认（${byId && byId.title}）`);
  ok(byId?.original_language === 'en' && JSON.stringify(byId?.origin_country) === '["US"]',
    `剧集带原始语言与出品地区：${byId?.original_language} / ${JSON.stringify(byId?.origin_country)}`);
  delete H.env.TMDB_API_KEY; H.tmdb.movies = []; H.tmdb.shows = [];
  await clear();
}

console.log('\n■ v25.6：/api/tmdb-batch 按 TMDB 编号批量取（App「可申请」那一行：背景、字标一次拿齐）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const clear = async () => { await settle(); caches.default.m.clear(); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const batchRaw = async queries => {
    const r = await H.worker.fetch(new Request('https://w.test/api/tmdb-batch', { method: 'POST', headers: { 'Content-Type': 'application/json', Cookie: cookie },
      body: JSON.stringify({ queries }) }), H.env, H.ctx);
    await settle();
    return { status: r.status, ra: r.headers.get('Retry-After'), cc: r.headers.get('Cache-Control'), body: await r.json() };
  };
  const batch = async queries => (await batchRaw(queries)).body;
  const single = async qs => { const r = await H.call('/api/tmdb?' + qs, 'GET', { Cookie: cookie }); const j = await r.json(); await settle(); return j; };
  // 键排好序再比（两边是同一段代码拼出来的，顺序本来就一样；排序只是让比较不依赖这一点）
  const canon = v => JSON.stringify(v, (k, x) => x && typeof x === 'object' && !Array.isArray(x)
    ? Object.fromEntries(Object.entries(x).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))) : x);
  const keysOf = r => Object.keys(r).filter(k => !k.startsWith('__')).sort();
  const fcImages = {
    logos: [{ file_path: '/fc-logo.png', iso_639_1: 'en', aspect_ratio: 4 }],
    posters: [{ file_path: '/fc-titled.jpg', iso_639_1: 'en', vote_average: 9 }, { file_path: '/fc-clean.jpg', iso_639_1: null, vote_average: 6 }],
    backdrops: [{ file_path: '/fc-bd-clean.jpg', iso_639_1: null, vote_average: 7, width: 3840, height: 2160, aspect_ratio: 1.778 },
      { file_path: '/fc-bd-en.jpg', iso_639_1: 'en', vote_average: 8 }],
  };
  H.env.TMDB_API_KEY = 'tmdb-test';
  H.itunes.results = null;
  H.tmdb.movies = [{ id: 550, title: '搏击俱乐部', en: 'Fight Club', date: '1999-10-15', query: 'zzz-fight-club', backdrop: '/b550.jpg', countries: ['US', 'DE'], images: fcImages },
                   { id: 949, title: '盗火线', en: 'Heat', date: '1995-12-15', query: 'zzz-heat' }];
  H.tmdb.shows = [{ id: 1399, name: '权力的游戏', original: 'Game of Thrones', first: '2011-04-17', seasons: [{ n: 1, air: '2011-04-17', count: 10 }], logo: '/got-logo.png' }];

  // ① 回的东西和单条接口 /api/tmdb?id=&type=[&logo=1] 一模一样（各自冷启动取一遍再比）
  await clear();
  const s = { mb: await single('id=550&type=movie'), mf: await single('id=550&type=movie&logo=1'),
              tb: await single('id=1399&type=tv'), tf: await single('id=1399&type=tv&logo=1') };
  await clear();
  const rb = await batch([{ id: 550, type: 'movie' }, { id: 1399, type: 'tv' }]);
  await clear();
  const rf = await batch([{ id: 550, type: 'movie', logo: true }, { id: 1399, type: 'tv', logo: true }]);
  ok(s.mb?.id === 550 && s.tb?.id === 1399 && JSON.stringify(keysOf(rb)) === '["movie:550","tv:1399"]' && rb.__match === 2 && rb.__byId === 1
    && canon(rb['movie:550']) === canon(s.mb) && canon(rb['tv:1399']) === canon(s.tb),
    `按编号取（简要）：键 movie:550 / tv:1399，值和 /api/tmdb?id=&type= 一模一样（${rb['movie:550']?.title} / ${rb['tv:1399']?.title}）；回包带 __byId: 1`);
  ok(rb['movie:550']?.logo === null && !('logoChecked' in rb['movie:550']) && !('backdropClean' in rb['movie:550']) && !('posterClean' in rb['movie:550']),
    '不带 logo：和单条接口不带 logo=1 一样，没有字标那几项');
  const fm = rf['movie:550'], ft = rf['tv:1399'];
  ok(canon(fm) === canon(s.mf) && canon(ft) === canon(s.tf), '按编号取（logo: true）：值和 /api/tmdb?id=&type=&logo=1 一模一样');
  ok(fm?.logo === 'https://image.tmdb.org/t/p/w500/fc-logo.png' && fm.logoChecked === true && fm.backdropClean === 'https://image.tmdb.org/t/p/w1280/fc-bd-clean.jpg'
    && fm.posterClean === 'https://image.tmdb.org/t/p/w780/fc-clean.jpg' && fm.backdrop === 'https://image.tmdb.org/t/p/w1280/b550.jpg' && fm.imdb === 'tt550'
    && ft?.logo === 'https://image.tmdb.org/t/p/w500/got-logo.png' && ft.logoChecked === true && ft.posterClean === 'https://image.tmdb.org/t/p/w780/clean.jpg',
    `logo: true 带上字标、无字背景、纯净海报（电影 ${fm?.logo && 'logo'} / ${fm?.backdropClean && 'backdropClean'} / ${fm?.posterClean && 'posterClean'}；剧集 logo / posterClean）`);

  // ② 同一个边缘缓存键：批接口取过的单条接口直接用，单条接口取过的批接口也直接用
  H.tmdb.calls.length = 0;
  const again = await single('id=550&type=movie&logo=1'), againTv = await single('id=1399&type=tv&logo=1');
  ok(H.tmdb.calls.length === 0 && canon(again) === canon(s.mf) && canon(againTv) === canon(s.tf), '批接口取过的：单条接口走缓存（0 次 TMDB）');
  await clear();
  await single('id=1399&type=tv&logo=1'); await single('id=550&type=movie');
  H.tmdb.calls.length = 0;
  const warm = await batch([{ id: 1399, type: 'tv', logo: true }, { id: 550, type: 'movie' }]);
  ok(H.tmdb.calls.length === 0 && canon(warm['tv:1399']) === canon(s.tf) && canon(warm['movie:550']) === canon(s.mb), '单条接口取过的：批接口走缓存（0 次 TMDB）');

  // ③ 编号 / 类型不对：那个键回 null，不去问 TMDB；什么都没带的照旧不理
  H.tmdb.calls.length = 0;
  const bad = await batch([{ id: 0, type: 'movie' }, { id: -5, type: 'tv' }, { id: 'abc', type: 'movie' }, { id: 12.5, type: 'movie' },
    { id: 550, type: 'person' }, { id: 550 }, { type: 'tv' }, { id: 550, type: 'MOVIE' }, { id: 1e12, type: 'movie' }, { id: '0550', type: 'movie' },
    { id: { x: 1 }, type: 'tv' }, 'movie:550', null, {}, { logo: true }, 42]);
  const badKeys = ['movie:0', 'tv:-5', 'movie:abc', 'movie:12.5', 'person:550', ':550', 'tv:', 'MOVIE:550', 'movie:1000000000000', 'movie:0550', 'tv:'].sort();
  ok(JSON.stringify(keysOf(bad)) === JSON.stringify([...new Set(badKeys)].sort()) && keysOf(bad).every(k => bad[k] === null) && H.tmdb.calls.length === 0,
    `编号不是正整数 / 类型不是 movie、tv：那个键回 null（${keysOf(bad).length} 个），0 次 TMDB；字符串、null、空对象不回键`);

  // ④ TMDB 上没有这个编号：null，照旧写缓存（第二次不再问）
  H.tmdb.calls.length = 0;
  const nf = await batch([{ id: 999999, type: 'movie' }, { id: 888888, type: 'tv', logo: true }]);
  const n1 = H.tmdb.calls.length;
  const nf2 = await batch([{ id: 999999, type: 'movie' }, { id: 888888, type: 'tv', logo: true }]);
  ok('movie:999999' in nf && nf['movie:999999'] === null && nf['tv:888888'] === null && n1 === 2 && H.tmdb.calls.length === n1 && nf2['movie:999999'] === null,
    'TMDB 上没有这部（404）：回 null 并写缓存，第二次 0 次 TMDB');

  // ⑤ TMDB 出错：这个键不回、不写缓存；字标那一问没问成的半份也不回（复查 ②），不进缓存
  await clear();
  H.tmdb.fail = p => p === '/movie/550';
  const er = await batch([{ id: 550, type: 'movie' }, { id: 1399, type: 'tv' }]);
  H.tmdb.fail = null;
  const er2 = await batch([{ id: 550, type: 'movie' }]);
  ok(!('movie:550' in er) && er['tv:1399']?.id === 1399 && er2['movie:550']?.id === 550, 'TMDB 出错的那个键不回（App 过会儿再问），别的照常；恢复后正常取到（出错那次没被缓存成「没有」）');
  await clear();
  H.tmdb.fail = p => p === '/movie/550/images';
  const half = await batchRaw([{ id: 550, type: 'movie', logo: true }]);
  H.tmdb.fail = null;
  H.tmdb.calls.length = 0;
  const whole = await batch([{ id: 550, type: 'movie', logo: true }]);
  ok(!('movie:550' in half.body) && half.status === 503 && whole['movie:550']?.logoChecked === true
    && H.tmdb.calls.some(c => c.path === '/movie/550/images'),
    '字标那一问没问成：这个键不回（复查 ②：以前照回 logoChecked: false 的半份，App 会记 30 天；这批只有它 → 503），不进缓存，下次重问拿到字标');

  // ⑥ 同一个键问了几次：只取一次；有一条要字标就取全量（编号写成字符串 "550" 也认）
  await clear();
  H.tmdb.calls.length = 0;
  const dd = await batch([{ id: 550, type: 'movie' }, { id: '550', type: 'movie', logo: true }, { id: 550, type: 'movie' }]);
  ok(JSON.stringify(keysOf(dd)) === '["movie:550"]' && dd['movie:550']?.logoChecked === true && canon(dd['movie:550']) === canon(s.mf)
    && H.tmdb.calls.filter(c => c.path === '/movie/550/images').length === 1 && H.tmdb.calls.filter(c => c.path === '/movie/550').length === 2,
    '同一个编号问了三次：只取一次（按编号 1 次 + 详情 1 次 + 字标 1 次），有一条要 logo 就回全量');

  // ⑦ 和文件名的混在一批：文件名那条照旧；带 name 的一律按文件名认（同时带 id 也是）；只带文件名的批次回包照旧（只多 __byId）
  const NAME = 'Heat.1995.1080p.BluRay.[auto-m949-r2001].mkv', SAMPLE = 'Movie.Name.2019.1080p-sample.mkv';
  const mx = await batch([{ name: NAME }, { id: 1399, type: 'tv', logo: true }, { name: SAMPLE }, { name: 'Fight.Club.1999.mkv', id: 1399, type: 'tv' }]);
  ok(mx[NAME]?.id === 949 && mx['tv:1399']?.id === 1399 && mx[SAMPLE] === null && mx['Fight.Club.1999.mkv'] === null
    && JSON.stringify(keysOf(mx)) === JSON.stringify(['Fight.Club.1999.mkv', NAME, SAMPLE, 'tv:1399'].sort()),
    '文件名、编号混在一批：各回各的键；带 name 的照旧按文件名认（同时带的 id 不理）');
  const old = await batch([{ name: NAME, logo: false }, { name: SAMPLE }]);
  ok(JSON.stringify(Object.keys(old).sort()) === JSON.stringify([NAME, SAMPLE, '__byId', '__match'].sort()) && old[NAME]?.id === 949 && old.__match === 2,
    '老网页 / 老 App 只带文件名：键和值照旧（只多一个 __byId 记号，App 和网页都不看 __ 开头的键）');

  // ⑧ 整批最多 80 条（文件名、编号一起算）
  H.tmdb.calls.length = 0;
  const cap = await batch([...Array.from({ length: 80 }, (_, i) => ({ id: 0, type: 'x' + i })), { id: 550, type: 'movie' }, { name: NAME }]);
  ok(keysOf(cap).length === 80 && !('movie:550' in cap) && !(NAME in cap) && H.tmdb.calls.length === 0, '整批最多 80 条：第 81 条起不答（编号、文件名一起算）');

  // ⑨ 并发和文件名那条路一样：同一时刻最多 6 部在问
  await clear();
  const real = globalThis.fetch;
  let inflight = 0, peak = 0;
  globalThis.fetch = async (input, init) => {
    if (new URL(typeof input === 'string' ? input : input.url).host !== 'api.themoviedb.org') return real(input, init);
    inflight++; peak = Math.max(peak, inflight);
    try { await new Promise(r => setTimeout(r, 15)); return await real(input, init); } finally { inflight--; }
  };
  let par;
  try { par = await batch(Array.from({ length: 24 }, (_, i) => ({ id: 70000 + i, type: i % 2 ? 'tv' : 'movie' }))); }
  finally { globalThis.fetch = real; }
  ok(keysOf(par).length === 24 && keysOf(par).every(k => par[k] === null) && peak === 6, `24 部一批：并发上限 6（同一时刻最多 ${peak} 个 TMDB 请求在途）`);

  // ⑩ App 那一行的真实用法：24 部（12 部电影 + 12 部剧）一次要齐背景和字标；80 部也不会被预算截掉
  H.tmdb.movies = Array.from({ length: 40 }, (_, i) => ({ id: 80000 + i, title: '电影' + i, en: 'Film ' + i, date: '2020-01-01', query: 'zzz-' + i,
    backdrop: `/bd${80000 + i}.jpg`, images: { logos: [{ file_path: `/lg${80000 + i}.png`, iso_639_1: 'zh', aspect_ratio: 3 }], posters: [], backdrops: [] } }));
  H.tmdb.shows = Array.from({ length: 40 }, (_, i) => ({ id: 90000 + i, name: '剧' + i, original: 'Show ' + i, first: '2021-01-01', seasons: [{ n: 1, air: '2021-01-01', count: 8 }] }));
  const row = n => Array.from({ length: n }, (_, i) => ({ id: i % 2 ? 90000 + (i >> 1) : 80000 + (i >> 1), type: i % 2 ? 'tv' : 'movie', logo: true }));
  await clear();
  H.tmdb.calls.length = 0;
  const r24 = await batch(row(24));
  ok(keysOf(r24).length === 24 && keysOf(r24).every(k => r24[k]?.logo && r24[k].backdrop && r24[k].logoChecked === true) && H.tmdb.calls.length === 24 * 4,
    `一行 24 部（电影 + 剧集）一个请求：背景、字标全齐（${H.tmdb.calls.length} 次 TMDB = 每部 4 次，原来要 24 个 /api/tmdb 请求）`);
  await clear();
  const r80 = await batch(row(80));
  ok(keysOf(r80).length === 80 && keysOf(r80).every(k => r80[k]?.logoChecked === true), '80 部都要字标：全部回答（预算 700 够 80 × 4）');

  delete H.env.TMDB_API_KEY; H.tmdb.movies = []; H.tmdb.shows = []; H.tmdb.fail = null;
  await clear();
}

console.log('\n■ v25.6 复查：按编号批量取 —— 全批没答出来回 503、半份不回、文件名的键不盖编号的键');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const clear = async () => { await settle(); caches.default.m.clear(); };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const batchRaw = async queries => {
    const r = await H.worker.fetch(new Request('https://w.test/api/tmdb-batch', { method: 'POST', headers: { 'Content-Type': 'application/json', Cookie: cookie },
      body: JSON.stringify({ queries }) }), H.env, H.ctx);
    await settle();
    return { status: r.status, ra: r.headers.get('Retry-After'), cc: r.headers.get('Cache-Control'), cors: r.headers.get('Access-Control-Allow-Origin'), body: await r.json() };
  };
  /* 现在发出去的 App 怎么读这一回（照 ios/Cuven/Core/CatalogArt.swift 的 flush、API.swift 的 MetaBatch 写的）：
     非 2xx → 这一批记「这次没问成」，1 分钟后再问；2xx 但问的键一个都没有（__ 开头的键解码时就丢了）→ 当成旧版后端、关批量 10 分钟；
     否则回了的键（值是什么都算）记本机 30 天、不再问，没回的 1 分钟后再问 */
  const appRead = (r, keys) => r.status < 200 || r.status >= 300 ? 'retry' : keys.some(k => !k.startsWith('__') && k in r.body) ? 'ok' : 'batch-off';
  const searched = () => H.tmdb.calls.filter(c => /^\/search\//.test(c.path)).length;
  const img = n => ({ logos: [{ file_path: `/lg${n}.png`, iso_639_1: 'zh', aspect_ratio: 3 }], posters: [], backdrops: [{ file_path: `/bdc${n}.jpg`, iso_639_1: null }] });
  H.env.TMDB_API_KEY = 'tmdb-test';
  H.itunes.results = null;
  H.tmdb.movies = [{ id: 550, title: '搏击俱乐部', en: 'Fight Club', date: '1999-10-15', query: 'zzz-fight-club', backdrop: '/b550.jpg', images: img(550) },
                   { id: 551, title: '片子551', en: 'Film 551', date: '2001-01-01', query: 'zzz-551', backdrop: '/b551.jpg', images: img(551) },
                   { id: 552, title: '片子552', en: 'Film 552', date: '2002-01-01', query: 'zzz-552', backdrop: '/b552.jpg', images: img(552) },
                   { id: 949, title: '盗火线', en: 'Heat', date: '1995-12-15', query: 'zzz-heat', images: img(949) }];
  H.tmdb.shows = [{ id: 1399, name: '权力的游戏', original: 'Game of Thrones', first: '2011-04-17', seasons: [{ n: 1, air: '2011-04-17', count: 10 }] }];

  // ① 全批编号都没答出来：503 + Retry-After（不是只有记号的 200 —— App 看不到 __byId，会当成旧版后端关批量 10 分钟）
  await clear();
  H.tmdb.fail = p => p === '/movie/550';
  const one = await batchRaw([{ id: 550, type: 'movie', logo: true }]);
  ok(one.status === 503 && one.ra === '60' && one.cc === 'no-store' && one.cors === '*' && !('movie:550' in one.body) && one.body.__byId === 1
    && appRead(one, ['movie:550']) === 'retry',
    `一张卡、按编号取那一问 TMDB 出错两次：回 ${one.status} + Retry-After ${one.ra}（不缓存、带 CORS 头），App 读成「这次没问成」1 分钟后再问，批量不关（以前 200 只有记号 → App 关批量 10 分钟、逐张问 /api/tmdb）`);
  H.tmdb.fail = p => /^\/movie\/55[012]$/.test(p);
  const three = await batchRaw([{ id: 550, type: 'movie', logo: true }, { id: 551, type: 'movie', logo: true }, { id: 552, type: 'movie', logo: true }]);
  H.tmdb.fail = null;
  const back = await batchRaw([{ id: 550, type: 'movie', logo: true }, { id: 551, type: 'movie', logo: true }, { id: 552, type: 'movie', logo: true }]);
  ok(three.status === 503 && appRead(three, ['movie:550', 'movie:551', 'movie:552']) === 'retry'
    && back.status === 200 && ['movie:550', 'movie:551', 'movie:552'].every(k => back.body[k]?.logoChecked === true),
    '一批三张全没问成：也是 503；TMDB 好了再问一批全回（503 那次什么都没缓存）');
  await clear();
  H.tmdb.fail = p => p === '/movie/551';
  const part = await batchRaw([{ id: 550, type: 'movie', logo: true }, { id: 551, type: 'movie', logo: true }]);
  H.tmdb.fail = null;
  const nf = await batchRaw([{ id: 999999, type: 'movie', logo: true }]);
  const bad = await batchRaw([{ id: 0, type: 'movie' }]);
  ok(part.status === 200 && part.body['movie:550']?.id === 550 && !('movie:551' in part.body) && appRead(part, ['movie:550', 'movie:551']) === 'ok'
    && nf.status === 200 && 'movie:999999' in nf.body && nf.body['movie:999999'] === null && appRead(nf, ['movie:999999']) === 'ok'
    && bad.status === 200 && bad.body['movie:0'] === null,
    '有一个键答得出就照常 200：答出来的回、没问成的不回；TMDB 上没有这部（null）、编号不对（null）也算答出来');
  await clear();
  H.tmdb.fail = () => true;
  const oldAll = await batchRaw([{ name: 'Some.Film.2012.mkv' }, { name: 'Other.Film.2013.mkv', logo: true }]);
  const mixAll = await batchRaw([{ name: 'Some.Film.2012.mkv' }, { id: 550, type: 'movie' }]);
  H.tmdb.fail = null;
  ok(oldAll.status === 200 && JSON.stringify(Object.keys(oldAll.body).sort()) === '["__byId","__match"]' && mixAll.status === 503,
    '只带文件名的批次（老网页、老 App）全没问成：照旧 200、只有记号，不走 503；文件名、编号混着的全没问成才 503');

  // ② 带 logo 按编号取、字标那一问没问成的半份：这个键不回（App 会把回了的半份记 30 天）；/api/tmdb 和文件名那条路照旧回半份
  await clear();
  H.tmdb.calls.length = 0;
  H.tmdb.fail = p => p === '/movie/551/images';
  const row = await batchRaw([{ id: 550, type: 'movie', logo: true }, { id: 551, type: 'movie', logo: true }, { id: 1399, type: 'tv', logo: true }]);
  const askedImg = H.tmdb.calls.filter(c => c.path === '/movie/551/images').length;
  H.tmdb.fail = null;
  ok(row.status === 200 && !('movie:551' in row.body) && askedImg === 2 && row.body['movie:550']?.logoChecked === true && row.body['tv:1399']?.logoChecked === true
    && appRead(row, ['movie:550', 'movie:551', 'tv:1399']) === 'ok',
    '一行里一部的字标那一问超时 / 出错两次：这部不回（App 1 分钟后再问，不把没字标、带字背景的半份记 30 天），别的照回');
  H.tmdb.calls.length = 0;
  const row2 = await batchRaw([{ id: 551, type: 'movie', logo: true }]);
  ok(row2.status === 200 && row2.body['movie:551']?.logoChecked === true && row2.body['movie:551'].logo === 'https://image.tmdb.org/t/p/w500/lg551.png'
    && row2.body['movie:551'].backdropClean === 'https://image.tmdb.org/t/p/w1280/bdc551.jpg' && H.tmdb.calls.some(c => c.path === '/movie/551/images'),
    '再问一次：半份没进缓存，重问拿到字标和无字背景');
  await clear();
  H.tmdb.fail = p => p === '/movie/550/images' || p === '/movie/949/images';
  const st = await H.call('/api/tmdb?id=550&type=movie&logo=1', 'GET', { Cookie: cookie });
  const sj = await st.json();
  const HEAT = 'Heat.1995.1080p.BluRay.[auto-m949-r2001].mkv';
  const byName = await batchRaw([{ name: HEAT, logo: true }]);
  const brief = await batchRaw([{ id: 550, type: 'movie' }]);
  H.tmdb.fail = null;
  await settle();
  ok(st.status === 200 && sj?.id === 550 && sj.logoChecked === false && sj.logo === null && /max-age=120/.test(st.headers.get('Cache-Control') || '')
    && byName.status === 200 && byName.body[HEAT]?.id === 949 && byName.body[HEAT].logoChecked === false
    && brief.status === 200 && brief.body['movie:550']?.id === 550 && !('logoChecked' in brief.body['movie:550']),
    '只改编号这条路：/api/tmdb?id=&logo=1 照旧回半份（logoChecked: false，浏览器只留两分钟），文件名那条路照旧回半份，不带 logo 的不问字标、照常回');

  // ③ 文件名的键和编号的键撞上：这个键归编号那条，文件名那条不查；文件名是记号的也不查；只带文件名的照旧
  await clear();
  H.tmdb.calls.length = 0;
  const c1 = await batchRaw([{ name: 'movie:550' }, { id: 550, type: 'movie' }]);
  const s1 = searched();
  await clear();
  H.tmdb.calls.length = 0;
  const c2 = await batchRaw([{ id: 550, type: 'movie' }, { name: 'movie:550', logo: true }, { name: 'person:7' }, { id: 7, type: 'person' }]);
  const s2 = searched();
  ok(c1.status === 200 && c1.body['movie:550']?.id === 550 && c1.body['movie:550'].title === '搏击俱乐部' && s1 === 0
    && c2.body['movie:550']?.id === 550 && !('logoChecked' in c2.body['movie:550']) && c2.body['person:7'] === null && s2 === 0,
    `文件名正好是 "movie:550"、同一批又按编号问了它：值是按编号取到的《${c1.body['movie:550']?.title}》（以前文件名那条后查完、回 null 把它盖掉），文件名那条不去搜（${s1 + s2} 次搜索）；不合法的编号键也一样`);
  H.tmdb.calls.length = 0;
  const marks = await batchRaw([{ name: '__byId' }, { name: '__match', logo: true }, { name: HEAT }]);
  ok(marks.status === 200 && marks.body.__byId === 1 && marks.body.__match === 2 && marks.body[HEAT]?.id === 949
    && JSON.stringify(Object.keys(marks.body).sort()) === JSON.stringify([HEAT, '__byId', '__match'].sort()) && searched() === 0
    && H.tmdb.calls.length === 1 && H.tmdb.calls[0].path === '/movie/949',
    '文件名正好是 __byId / __match：不查（键是记号，以前也是查完被记号盖掉），只花 1 次 TMDB（带追踪码那条）');
  await clear();
  H.tmdb.calls.length = 0;
  const alone = await batchRaw([{ name: 'movie:550' }]);
  ok(alone.status === 200 && 'movie:550' in alone.body && alone.body['movie:550'] === null && searched() > 0,
    '只带文件名、没有按编号问同一个键："movie:550" 照旧按文件名认（搜不到 → null）');

  delete H.env.TMDB_API_KEY; H.tmdb.movies = []; H.tmdb.shows = []; H.tmdb.fail = null;
  await clear();
}

console.log('\n■ 字幕清洗：字幕组、发布 / 来源声明、网址、广告');
{
  const X = await H.internals();
  const D = 6000;                                                     // 片长 100 分钟
  const cue = (s, text) => ({ s, e: s + 2, text, settings: '' });
  const head = ['本字幕由XX字幕组翻译制作\n仅供学习交流，请于下载后24小时内删除', '翻译：张三  校对：李四', '人人影视原创翻译', '【YYeTs】',
    '-=TLF=-', 'www.zimuku.la 字幕库', 'Subtitles by explosiveskull', '中英字幕', 'Movie.2019.1080p.BluRay.x264-SPARKS', '@破烂熊字幕组',
    'Translated by: Jane Doe', '时间轴：王五', 'Sync and corrected by elderman', '微信公众号：电影字幕'];
  const keepHead = ['我们出发吧', '<i>Previously on...</i>', '- Where are you going?\n- Home.', '♪ 夜色多美好 ♪'];
  const mid = ['我们公司出品的东西都很好', '翻译一下这句话', '伊甸园里有一棵树', 'Email me at john@example.com', 'This book was translated by my father',
    '他是这家工作室的老板', '2019年我们在北京', 'Mr.Smith is here.', '你愿意加入我们吗？', '我在淘宝上买的', 'A telegram for you, sir.',
    '这仅供参考', '未经授权不得入内', 'I stand corrected by the facts.', '关注我的公众号', 'His mistake was corrected by the teacher.'];
  const dropMid = ['Visit www.badsite.com for more subs', 'QQ群：123456789', 'Please rate this subtitle at www.osdb.link/abc', '本片仅供学习交流'];
  const tail = ['Advertise your product or brand here\ncontact www.OpenSubtitles.org today', 'Support us and become VIP member\nto remove all ads from www.OpenSubtitles.org', '压制：CMCT'];
  const cues = [
    ...head.map((t, i) => cue(1 + i * 3, t)), ...keepHead.map((t, i) => cue(60 + i * 3, t)),
    ...mid.map((t, i) => cue(3000 + i * 3, t)), ...dropMid.map((t, i) => cue(3100 + i * 3, t)),
    cue(3200, '好的\n字幕组招募翻译 QQ群123456'),
    ...tail.map((t, i) => cue(D - 100 + i * 3, t)),
  ];
  const out = X.subClean(cues, D);
  const texts = out.map(c => c.text);
  const gone = [...head, ...dropMid, ...tail].filter(t => texts.includes(t) || texts.some(x => t.split('\n').some(l => x.includes(l) && l.length > 4)));
  ok(!gone.length, `片头片尾的署名 / 声明 / 广告、正片里的网址与引流全部删掉（${head.length + dropMid.length + tail.length} 条）${gone.length ? '；漏了：' + gone.join(' | ') : ''}`);
  const lost = [...keepHead, ...mid].filter(t => !texts.includes(t));
  ok(!lost.length, `台词一条不误删（片头的对白、正片里提到「出品」「翻译」「伊甸园」、邮箱、Mr.Smith…）${lost.length ? '；误删：' + lost.join(' | ') : ''}`);
  ok(texts.includes('好的'), '一条里混着广告行：只删那一行，台词留下');
  const vtt = X.hlsVtt(cues.filter(c => c.s > 2900 && c.s < 3300), D);
  ok(vtt.includes('伊甸园里有一棵树') && !vtt.includes('osdb') && !vtt.includes('QQ群'), 'HLS 分段 VTT 走同一套清洗');
  const ass = '[Script Info]\nScriptType: v4.00+\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n' +
    'Dialogue: 0,0:00:01.00,0:00:05.00,Staff,,0,0,0,,本片由 Cuven 校对\n' +
    'Dialogue: 0,0:00:06.00,0:00:08.00,Default,,0,0,0,,你好\n' +
    'Dialogue: 0,0:00:09.00,0:00:11.00,Note,,0,0,0,,注：双关语\n';
  const pc = X.hlsParseSubFile(ass, '.ass').map(c => c.text);
  ok(pc.join('|') === '你好|注：双关语', 'ASS 里 Staff 样式的署名整条不要；译注（Note）留着');
  // 直连外挂字幕：/api/subs/vtt 输出已清洗
  const srt = [['00:00:01,000', '00:00:04,000', '本字幕由XX字幕组翻译\nwww.example-subs.com'], ['00:00:05,000', '00:00:07,000', '你好'],
    ['00:00:08,000', '00:00:10,000', '再见']].map((c, i) => `${i + 1}\n${c[0]} --> ${c[1]}\n${c[2]}\n`).join('\n');
  fs.writeFileSync(S('clean_case.zh.srt'), srt);
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const v = await (await H.call('/api/subs/vtt?path=' + encodeURIComponent('/Movies/clean_case.zh.srt'), 'GET', { Cookie: cookie })).text();
  fs.unlinkSync(S('clean_case.zh.srt'));
  ok(/^WEBVTT/.test(v) && v.includes('你好') && v.includes('再见') && !/字幕组|example-subs/.test(v), '直连的外挂字幕（/api/subs/vtt）也清洗过');
}

console.log('\n■ 增强型字幕清洗（c2）：水印、署名块、全角网址、绘图指令、分段不误删');
{
  const X = await H.internals();
  const D = 6000;
  const cue = (s, text, d = 2) => ({ s, e: s + d, text, settings: '' });
  const keepT = (out, t) => out.some(c => c.text === t);
  // ① 新认得的：全角网址、新版 OpenSubtitles 广告、资源来源、机翻声明、ASS 绘图指令、乱码
  const dropAny = ['更多美剧请访问 ＷＷＷ．ＹＹＥＴＳ．ＣＯＭ', 'Do you want subtitles for any video?\n-=[ ai.OpenSubtitles.com ]=-',
    'OpenSubtitles recommends using Nord VPN\nfrom 3.49 USD/month ----> osdb.link/vpn', 'Watch any video online with Open-SUBTITLES\nFree Browser extension: osdb.link/ext',
    'm 0 0 l 100 0 100 100 0 100', '��� ��', '【@影视工厂】'];
  const dropEdge = ['Resync for WEB-DL by Fenrir', 'Subtitles improved by Lu', '本资源来自XX论坛', '机翻，如有错误欢迎指正', '转载请注明出处', '扫码关注我们'];
  const mid = 3000;
  const c1 = [...dropAny.map((t, i) => cue(mid + i * 5, t)), ...dropEdge.map((t, i) => cue(30 + i * 20, t)), cue(mid + 200, '我们出发吧')];
  const o1 = X.subClean(c1, D);
  const left = [...dropAny, ...dropEdge].filter(t => o1.some(c => t.split('\n').some(l => c.text.includes(l))));
  ok(!left.length && keepT(o1, '我们出发吧'), `全角网址、新版 OpenSubtitles 广告、资源来源、机翻声明、ASS 绘图指令、乱码都删掉${left.length ? '；漏了：' + left.join(' | ') : ''}`);

  // ② 水印：同一行跟着整部片反复出现（第二行），全片都删；高频台词一条不动
  const c2 = [];
  for (let i = 0; i < 40; i++) c2.push(cue(300 + i * 130, `第${i}句台词`));
  for (let i = 0; i < 8; i++) c2[i * 5].text += '\n★影视工厂★';
  for (let i = 0; i < 10; i++) c2.push(cue(320 + i * 500, '好的'));
  for (let i = 0; i < 6; i++) c2.push(cue(340 + i * 800, 'Thank you.'));
  for (let i = 0; i < 4; i++) c2.push(cue(360 + i * 1200, '我是这家工作室的老板'));
  const o2 = X.subClean(c2, D);
  ok(!o2.some(c => c.text.includes('影视工厂')) && o2.filter(c => /^第\d+句台词$/.test(c.text)).length === 40,
    '水印（「★影视工厂★」跟着 8 条台词贯穿全片）：全片删掉，那 8 条台词本身留着');
  ok(o2.filter(c => c.text === '好的').length === 10 && o2.filter(c => c.text === 'Thank you.').length === 6 && o2.filter(c => c.text === '我是这家工作室的老板').length === 4,
    '高频台词（好的 ×10、Thank you. ×6、「我是这家工作室的老板」×4）不会被当成水印');

  // ③ 署名块：片头一串署名里夹着的弱信号一起删；紧跟在后面的对白不动。挂得久的片尾鸣谢删，久的开场旁白留着
  const c3 = [cue(2, '翻译：张三'), cue(5, '感谢所有成员的辛勤付出'), cue(8, '时间轴：王五'), cue(40, '我们出发吧'),
    cue(D - 30, '感谢收看', 15), cue(10, '很久很久以前，在一个遥远的地方', 12), cue(mid, '感谢大家的支持')];
  const o3 = X.subClean(c3, D);
  ok(!keepT(o3, '感谢所有成员的辛勤付出') && !keepT(o3, '翻译：张三') && keepT(o3, '我们出发吧'), '片头署名块里夹着的「感谢所有成员的辛勤付出」随整块删掉；后面的对白留着');
  ok(!keepT(o3, '感谢收看') && keepT(o3, '很久很久以前，在一个遥远的地方') && keepT(o3, '感谢大家的支持'),
    '片尾挂了 15 秒的「感谢收看」删掉；开场 12 秒的旁白、正片里的「感谢大家的支持」都留着');

  // ④ 像台词的行只靠弱信号：减一分，片头也不删
  const o4 = X.subClean([cue(20, '你愿意加入我们吗？'), cue(26, '关注我的公众号吧'), cue(32, 'Email me at john@example.com')], D);
  ok(o4.length === 3, '片头的「你愿意加入我们吗？」「关注我的公众号吧」、邮箱：像台词，不删');

  // ⑤ HLS 分段（partial）：c1 曾把每一段的前 6 / 后 6 条当片头片尾（门槛 3 分），正片台词被误删
  const win = [cue(mid, '你好'), cue(mid + 2, '这家工作室出品的片子'), cue(mid + 4, '好看吗'), cue(mid + 6, '还行')];
  const v5 = X.hlsVtt(win, D);
  ok(v5.includes('这家工作室出品的片子'), 'HLS 分段只按时间认片头片尾：正片中间「这家工作室出品的片子」（3 分）不再被误删');
  const v5b = X.hlsVtt([cue(20, '这家工作室出品'), cue(22, '你好')], D);
  ok(!v5b.includes('这家工作室出品') && v5b.includes('你好'), '片头那一段照旧按片头的门槛删');

  // ⑥ ASS 里 {\p1} 画的矢量图形：解析后只剩一串路径指令 → 删
  const ass = '[Script Info]\nScriptType: v4.00+\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n' +
    'Dialogue: 0,0:10:00.00,0:10:05.00,Default,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}\n' +
    'Dialogue: 0,0:10:06.00,0:10:08.00,Default,,0,0,0,,你好\n';
  const pa = X.subClean(X.hlsParseSubFile(ass, '.ass'), D).map(c => c.text);
  ok(pa.join('|') === '你好', 'ASS 的矢量绘图（{\\p1} m 0 0 l …）不进字幕');
}

console.log('\n■ 字幕清洗 c3：SRT 里残留的 ASS 写法、排开的职位、广告合作与联系方式、博彩 / 盗版站');
{
  const X = await H.internals();
  const D = 6000, mid = 3000;
  const cue = (s, text, d = 2) => ({ s, e: s + d, text, settings: '' });
  const has = (out, t) => out.some(c => c.text === t);
  const leak = (out, list) => list.filter(t => out.some(c => t.split('\n').some(l => l.length > 1 && c.text.includes(l))));
  const pad = Array.from({ length: 8 }, (_, i) => cue(mid + 1000 + i * 5, `第${i}句`));      // 垫在后面：最后 6 条算片尾
  const shot1 = '翻\\h译\nblossomoon\\h\\h\\h大头小波\\h\\h一只小蜜蜂啊\\h\\h不求富贵只求大鱼大肉';
  const shot2 = '片头推广合作洽谈\\h请联系普罗米修斯邮箱\\hPLMXS2016@GmaiL.com';

  // ① ASS 转出来的 SRT：\h、\N、{\an8} 留在文字里
  const tc = s => `00:${String(Math.floor(s / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')},000`;
  const srt = [[60, '{\\an8}你好\\h世界\\N第二行'], [70, '{\\fad(200,200)\\c&HFFFFFF&}再见'], [80, '{\\p1}m 0 0 l 100 0 100 100{\\p0}'], [90, '我们出发吧']]
    .map(([s, t], i) => `${i + 1}\n${tc(s)} --> ${tc(s + 2)}\n${t}\n`).join('\n');
  const pc = X.hlsParseSubFile(srt, '.srt');
  ok(pc.length === 3 && pc[0].text === '你好 世界\n第二行' && pc[0].settings === ' line:8%' && pc[1].text === '再见' && pc[1].settings === '' && pc[2].text === '我们出发吧',
    `SRT 里的 \\h → 空格、\\N → 换行、{\\an8} → 顶部、别的标签去掉、{\\p1} 画的图形不要（${JSON.stringify(pc.map(c => c.text))}）`);
  const fr = X.hlsSubFrameText('srt', new TextEncoder().encode('{\\an8}你好\\h世界\\N第二行'));
  ok(fr.text === '你好 世界\n第二行' && fr.settings === ' line:8%', 'MKV 里的文本字幕轨（S_TEXT/UTF8）同样处理');
  const old = X.subClean([cue(mid, '你好\\h世界'), cue(mid + 5, '好的')], D);
  ok(old.length === 2 && old[0].text === '你好 世界' && old[1].text === '好的', '早先存下的字幕条里还带着 \\h：清洗时兜一遍');

  // ② 截图里的两条：片头、正片中间、HLS 分段都删干净
  const o2 = X.subClean([cue(20, shot1, 5), cue(30, shot2, 5), cue(60, '我们出发吧'), cue(mid, shot1, 5), cue(mid + 10, shot2, 5), cue(mid + 20, '好的')], D);
  ok(o2.length === 2 && has(o2, '我们出发吧') && has(o2, '好的'), `「翻\\h译 + 一串名字」「片头推广合作洽谈…请联系…邮箱」在片头与正片中间都整条删掉（剩 ${JSON.stringify(o2.map(c => c.text))}）`);
  const v2 = X.hlsVtt([cue(mid, shot1, 5), cue(mid + 10, shot2, 5), cue(mid + 20, '你好\\h世界')], D);
  ok(!/\\h|blossomoon|大头小波|PLMXS|推广合作/.test(v2) && v2.includes('你好 世界'), 'HLS 分段（内封字幕逐段洗）同样删掉，留下的台词里 \\h 变成空格');

  // ③ 职位：只有职位的一行 + 下面的名字；一串没有冒号的职位行；名字另起一条、时间一样
  const c3 = [cue(5, '校 对\n张三  李四', 4), cue(10, '翻译 王五'), cue(13, '时间轴 赵六'), cue(16, '后期 钱七'),
    cue(30, '特效', 5), cue(30, '小明  小红', 5), cue(30, '快跑！', 5),
    cue(50, '制作\n某某某', 3), cue(100, '后期 再说'), cue(120, '我们出发吧'),
    cue(mid, '翻译'), cue(mid + 5, '== sync, corrected by elderman ==\n@elder_man'), cue(mid + 10, '后期 再说'), cue(mid + 15, '制作'), ...pad];
  const o3 = X.subClean(c3, D).filter(c => !pad.includes(c));
  const want3 = ['快跑！', '后期 再说', '我们出发吧', '翻译', '后期 再说', '制作'];
  ok(o3.map(c => c.text).join('|') === want3.join('|'),
    `「校 对 / 张三 李四」、连着三条「翻译 王五」、和「特效」同时出现的名字都删；同时的对白「快跑！」、单独一句「后期 再说」、正片里一句「翻译」留着（剩 ${JSON.stringify(o3.map(c => c.text))}）`);

  // 认不出的职位（「海 报」）：排开写的小标题只算弱信号，挨着署名卡才删（连同下面的名字）；台词里强调语气的「不 可 能」留着
  const o3b = X.subClean([cue(5, '翻 译\n张三', 4), cue(10, '海 报\n李四', 4), cue(15, '鸣 谢\n王五  赵六', 4), cue(60, '不 可 能'), cue(63, '我 不 信\n真的'), cue(mid, '不 可 能'), ...pad], D)
    .filter(c => !pad.includes(c));
  ok(o3b.map(c => c.text).join('|') === '不 可 能|我 不 信\n真的|不 可 能', `署名卡后面紧跟着的「海 报 / 李四」「鸣 谢 / 王五 赵六」一起删；「不 可 能」「我 不 信」留着（剩 ${JSON.stringify(o3b.map(c => c.text))}）`);

  // ④ 新认得的广告：正片中间也删
  const dropAny = ['广告合作请联系QQ：12345678', '商务合作：abc@qq.com', '澳门金沙娱乐城 注册送彩金', '性感荷官 在线发牌', '澳门娱乐城 真人荷官', '最新电影下载 电影天堂 dytt8', '更多高清电影 www 。abc 。com',
    '微信：abc12345', '本字幕严禁用于商业用途', '请勿转载', 'Downloaded from\nYTS.MX', 'Official YIFY movies site:\nYTS.MX',
    'Watch Movies, TV Series and Live Sports\nSignup Here -> WWW.ADMITME.APP', 'AmericasCardroom.com brings poker back\nMillion Dollar Sunday Tournament every Sunday',
    'Fixed & Synced by bozxphd'];
  const dropEdge = ['片头广告位招租', '关注B站账号：某某字幕', 'PLMXS2016@GmaiL.com', '在线观看 高清下载', '简体中文', 'abc点com'];
  const o4 = X.subClean([...dropEdge.map((t, i) => cue(20 + i * 20, t)), ...dropAny.map((t, i) => cue(mid + i * 20, t)), cue(mid + 500, '好的')], D);
  const left = leak(o4, [...dropAny, ...dropEdge]);
  ok(!left.length && has(o4, '好的'), `推广 / 商务合作、联系方式、QQ / 微信号、博彩、盗版站、躲过滤的网址、YTS、「请勿转载」等 ${dropAny.length + dropEdge.length} 条都删掉${left.length ? '；漏了：' + left.join(' | ') : ''}`);

  // ⑤ 不误删：片头的台词里提到合作、邮箱、微信、B 站；正片里像广告字眼的台词；接着上一行说的「corrected by」
  const keepEdge = ['我们来谈谈商务合作吧', '请联系我的律师', '把你的邮箱给我', '我中了六合彩', '加我微信吧', '他在B站有个频道', '翻译一下这句话', '特效做得真好',
    '这是我的邮箱 abc@163.com', '一 二 三', '你的QQ号是多少？', 'The essay was\ncorrected by the teacher.', '中文字幕 第一句',
    '在线观看的人数破了纪录', '免费下载的东西别乱点', '提取码是多少', '商务合作的事明天再谈', 'YouTube频道订阅破百万了', '购买正版软件', 'Sign up here.'];
  const keepMid = ['他玩时时彩输光了', '那个美女荷官是谁', '任何人不得盗用公款', '注册送货地址', '这里有企鹅20000只', '电报：速归', '电影天堂', '我们有业务合作', '去娱乐城玩两把', '请留下联系电话'];
  const o5 = X.subClean([...keepEdge.map((t, i) => cue(20 + i * 15, t)), ...keepMid.map((t, i) => cue(mid + i * 15, t)),
    cue(mid + 300, 'His homework was'), cue(mid + 302, 'corrected by the teacher.'), ...pad], D);
  const lost = [...keepEdge, ...keepMid, 'His homework was', 'corrected by the teacher.'].filter(t => !has(o5, t));
  ok(!lost.length, `${keepEdge.length + keepMid.length + 2} 条台词一条不误删（商务合作、邮箱、微信、六合彩、跨行 / 跨条的 corrected by…）${lost.length ? '；误删：' + lost.join(' | ') : ''}`);

  // ⑥ 端到端：内封的文本字幕轨（ASS 转出来的 SRT）经 HLS 出来
  const f = '/Movies/srt_left.mkv';
  if (fs.existsSync(S('srt_left.mkv'))) {
    const m = await (await H.call(`/hls/${H.token(f)}/master.m3u8`)).text();
    const idh = /\n([^/\n]+)\/v\.m3u8/.exec(m)[1];
    const pl = await (await H.call(`/hls/${H.token(f)}/${idh}/s0.m3u8`)).text();
    const n = (pl.match(/\.vtt/g) || []).length;
    let all = '';
    for (let k = 0; k < n; k++) all += await (await H.call(`/hls/${H.token(f)}/${idh}/s0/${k}.vtt`)).text();
    ok(n > 0 && all.includes('你好 世界\n第二行') && / line:8%\n你好/.test(all) && all.includes('我们出发吧') && !/\\h|\\N|\{|翻|blossomoon|推广|PLMXS/.test(all),
      `内封文本字幕轨 ${n} 段：署名与广告两条不出现，台词里没有 \\h / \\N / {\\an8}`);
  } else ok(false, '缺样片 srt_left.mkv：重跑一次 tests/make-samples.sh');
}

// ⑦ 外挂字幕的 HLS 分段：整份洗一次再按段取 —— 水印（每段只露一次）也认得出
console.log('\n■ 外挂字幕 HLS 分段走整份清洗');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  await settle(); caches.default.m.clear();
  const tc = s => { const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), x = s % 60; return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}:${x.toFixed(3).padStart(6, '0').replace('.', ',')}`; };
  const lines = [];
  for (let i = 0; i < 30; i++) lines.push([5 + i * 5.8, `第${i}句` + (i % 6 === 0 ? '\n【@字幕工厂】' : '')]);
  fs.writeFileSync(S('sync_nosub.zh.srt'), lines.map(([a, t], i) => `${i + 1}\n${tc(a)} --> ${tc(a + 2)}\n${t}\n`).join('\n'));
  try {
    const f = '/Movies/sync_nosub.mkv';
    const m = await (await H.call(`/hls/${H.token(f)}/master.m3u8`)).text();
    const idh = /\n([^/\n]+)\/v\.m3u8/.exec(m)[1];
    const pl = await (await H.call(`/hls/${H.token(f)}/${idh}/x0.m3u8`)).text();
    const n = (pl.match(/\.vtt/g) || []).length;
    let all = '';
    for (let k = 0; k < n; k++) all += await (await H.call(`/hls/${H.token(f)}/${idh}/x0/${k}.vtt`)).text();
    const said = new Set(all.match(/第\d+句/g) || []).size;          // 跨段的那条两段都有，按句数
    ok(n > 3 && said === 30 && !all.includes('字幕工厂'), `外挂字幕 ${n} 段：30 句台词都在，跟着台词出现 5 次的「【@字幕工厂】」一条不剩`);
  } finally { fs.unlinkSync(S('sync_nosub.zh.srt')); await settle(); caches.default.m.clear(); }
}

console.log('\n■ Apple TV 素材索引：片库里的电影优先用 Apple TV 的图（POST /api/atv/art）');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const img = (w, h, tag) => ({ url: `https://is1.mock/${tag}/{w}x{h}sr.{f}`, width: w, height: h });
  H.uts.movies = [
    { id: 'umc.cmc.dune2', title: 'Dune: Part Two', year: 2024,
      search: { shelfImage: img(1920, 1080, 'dune-shelf'), shelfImageBackground: img(1920, 1080, 'dune-bg') },
      details: { coverArt: img(2000, 3000, 'dune-cover'), contentImageTall: img(1680, 3636, 'dune-tall'),
                 contentLogo: img(1000, 300, 'dune-logo'), posterArt: img(3840, 2160, 'dune-poster16') } },
    // 只有详情层的图（没有 2:3 海报、搜索层也没有背景）：竖版 + 16:9 带字（coverArt16X9）+ 干净背景（posterArt）
    { id: 'umc.cmc.arrival', title: 'Arrival', year: 2016,
      search: {}, details: { contentImageTall: img(1680, 3636, 'arr-tall'), coverArt16X9: img(1920, 1080, 'arr-16'), posterArt: img(1920, 1080, 'arr-bg') } },
    { id: 'umc.cmc.solaris', title: 'Solaris', year: 1972, search: { shelfImage: img(1920, 1080, 'sol') }, details: {} },
    ...Array.from({ length: 9 }, (_, i) => ({ id: 'umc.cmc.batch' + i, title: 'Batch Film ' + i, year: 2020,
      search: { shelfImage: img(1920, 1080, 'b' + i) }, details: { contentLogo: img(800, 200, 'bl' + i) } })),
    { id: 'umc.cmc.flaky', title: 'Flaky Film', year: 2021, search: { shelfImage: img(1920, 1080, 'flaky') }, details: {} },
    { id: 'umc.cmc.twin', title: 'Twin Film', year: 2022, search: { shelfImage: img(1920, 1080, 'twin') }, details: {} },
  ];
  H.uts.shows = [{ id: 'umc.cmc.prophecy', title: 'Dune: Prophecy', year: 2024, search: { shelfImage: img(1920, 1080, 'show') } }];
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const art = async (items, qs = '?w=1280&pw=600&f=webp', method = 'POST', raw) => {
    const r = await H.worker.fetch(new Request('https://w.test/api/atv/art' + qs, method === 'POST'
      ? { method, body: raw ?? JSON.stringify({ items }), headers: { 'Content-Type': 'application/json', Cookie: cookie } }
      : { method, headers: { Cookie: cookie } }), H.env, H.ctx);
    const body = r.status === 200 ? await r.json() : null;
    await settle();
    return { status: r.status, body };
  };
  const searches = () => H.uts.calls.filter(c => c.startsWith('/uts/v3/search')).length;

  H.uts.calls.length = 0;
  const r1 = await art([
    { k: '/Movies/Dune.Part.Two.2024.mkv', t: ['Dune: Part Two', 'Dune Part Two'], y: 2024 },
    { k: '/Movies/Arrival.2016.mkv', t: ['Arrival'], y: 2016 },
    { k: '/Movies/Unknown.2020.mkv', t: ['Totally Unknown Film'], y: 2020 },
    { k: '/Movies/中文片.mkv', t: ['流浪地球'], y: 2019 },
    { k: '/Movies/Solaris.2002.mkv', t: ['Solaris'], y: 2002 },
    { k: '/Movies/Prophecy.2024.mkv', t: ['Dune: Prophecy'], y: 2024 },
  ]);
  const it = r1.body?.items || {};
  const d = it['/Movies/Dune.Part.Two.2024.mkv'], a = it['/Movies/Arrival.2016.mkv'];
  ok(r1.status === 200 && d && d.id === 'umc.cmc.dune2' && d.year === 2024
    && d.poster === 'https://is1.mock/dune-cover/600x900sr.webp' && d.tall === 'https://is1.mock/dune-tall/600x1299sr.webp'
    && d.wide === 'https://is1.mock/dune-shelf/1280x720sr.webp' && d.background === 'https://is1.mock/dune-bg/1280x720sr.webp'
    && d.logo === 'https://is1.mock/dune-logo/1000x300sr.png',
    `对上的电影：2:3 海报、竖版、16:9 带片名、16:9 背景、字标都按请求的尺寸展开（${JSON.stringify(d)}）`);
  ok(a && a.poster === null && a.tall === 'https://is1.mock/arr-tall/600x1299sr.webp'
    && a.wide === 'https://is1.mock/arr-16/1280x720sr.webp' && a.background === 'https://is1.mock/arr-bg/1280x720sr.webp' && a.logo === null,
    '只有详情层的图：没有 2:3 海报就是 null，16:9 退到 coverArt16X9，背景退到 posterArt');
  ok(!it['/Movies/Unknown.2020.mkv'] && !it['/Movies/Solaris.2002.mkv'] && !it['/Movies/Prophecy.2024.mkv'] && !it['/Movies/中文片.mkv']
    && !(r1.body?.pending || []).length,
    'Apple TV 上没有的、年份差太多的（2002 对 1972）、同名的是剧集不是电影、只有中文名的：都不回，也不算待查（前端用 TMDB）');
  ok(!H.uts.calls.some(c => c.includes('流浪地球')), '只有中文名的不去搜（商店是英文区）');

  const before = H.uts.calls.length;
  const r2 = await art([
    { k: '/Movies/Dune.Part.Two.2024.mkv', t: ['Dune: Part Two'], y: 2024 },
    { k: '/Movies/Unknown.2020.mkv', t: ['Totally Unknown Film'], y: 2020 },
    { k: '/Movies/Dune.Part.Two.2160p.mkv', t: ['Dune: Part Two'], y: 2024 },
  ], '?w=1920&pw=400&f=jpg');
  ok(H.uts.calls.length === before && r2.body.items['/Movies/Dune.Part.Two.2160p.mkv']?.poster === 'https://is1.mock/dune-cover/400x600sr.jpg'
    && r2.body.items['/Movies/Dune.Part.Two.2024.mkv']?.wide === 'https://is1.mock/dune-shelf/1920x1080sr.jpg' && !r2.body.items['/Movies/Unknown.2020.mkv'],
    '再问一次：对上的和没有的都记住了，不再打 Apple；同一部片的另一个版本直接用同一份；尺寸和格式按这次请求现场展开');

  const batch = Array.from({ length: 9 }, (_, i) => ({ k: `/Movies/Batch.${i}.mkv`, t: ['Batch Film ' + i], y: 2020 }));
  const s0 = searches();
  const b1 = await art(batch);
  const b2 = await art(batch);
  ok(Object.keys(b1.body.items).length === 6 && b1.body.pending.length === 3
    && Object.keys(b2.body.items).length === 9 && !b2.body.pending.length && searches() - s0 === 9
    && b2.body.items['/Movies/Batch.8.mkv']?.logo === 'https://is1.mock/bl8/1000x250sr.png',
    `一次最多新查 6 部，其余回 pending；再问一次补齐，每部只搜一次（${b1.body.pending.length} 待查 → ${b2.body.pending.length}，搜索 ${searches() - s0} 次）`);

  H.uts.fail = true;
  const f1 = await art([{ k: '/Movies/Flaky.mkv', t: ['Flaky Film'], y: 2021 }]);
  H.uts.fail = false;
  const f2 = await art([{ k: '/Movies/Flaky.mkv', t: ['Flaky Film'], y: 2021 }]);
  ok(f1.body.pending.includes('/Movies/Flaky.mkv') && !f1.body.items['/Movies/Flaky.mkv'] && f2.body.items['/Movies/Flaky.mkv']?.wide,
    'Apple 接口出错：这部回 pending（不记成「没有」），接口好了再问就对上');

  const t0 = searches();
  const tw = await art([
    { k: '/Movies/Twin.A.mkv', t: ['Twin Film'], y: 2022 },
    { k: '/Movies/Twin.B.mkv', t: ['Twin Film'], y: 2022 },
  ]);
  ok(tw.body.items['/Movies/Twin.A.mkv'] && tw.body.items['/Movies/Twin.B.mkv'] && searches() - t0 === 1, '同一批里同名同年的两个文件只搜一次，两个都回');

  const g = await art(null, '', 'GET');
  const bad = await art(null, '', 'POST', '{not json');
  ok(g.status === 405 && bad.status === 400, `GET 回 405、坏 JSON 回 400（${g.status} / ${bad.status}）`);
  H.uts.movies = []; H.uts.shows = []; H.uts.calls.length = 0;
}

console.log('\n■ Apple TV 预告片：Apple 给了时长和画面就带上（App 的预告片卡），没给就只有名字和地址');
{
  const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
  const img = (w, h, tag) => ({ url: `https://is1.mock/${tag}/{w}x{h}{c}.{f}`, width: w, height: h });
  const hls = n => `https://play.mock/${n}/master.m3u8`;
  H.uts.movies = [{
    id: 'umc.cmc.pumpkin', title: 'Pumpkin Patch', year: 2025,
    search: { shelfImage: img(1920, 1080, 'pk-shelf'), shelfImageBackground: img(1920, 1080, 'pk-bg') },
    details: { contentLogo: img(1000, 300, 'pk-logo') },
    shelves: [{ items: [
      { type: 'Preview', title: 'Official Trailer', duration: 148, images: { previewFrame: img(3840, 2160, 'pk-frame') },
        playables: [{ assets: { hlsUrl: hls('t1') } }] },
      { type: 'Preview', title: 'Teaser', playables: [{ assets: { hlsUrl: hls('t2') } }] },
      { type: 'Preview', title: 'Clip (ms)', playables: [{ duration: 61000, assets: { hlsUrl: hls('t3') } }] },
      { type: 'Preview', title: 'No stream', playables: [{ assets: {} }] },
    ] }],
  }];
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
  const r = await H.worker.fetch(new Request('https://w.test/api/atv/lookup?title=' + encodeURIComponent('Pumpkin Patch') + '&w=1280&f=jpg',
    { headers: { Cookie: cookie } }), H.env, H.ctx);
  const body = r.status === 200 ? await r.json() : null;
  await settle();
  const t = body?.trailers || [];
  ok(r.status === 200 && t.length === 3, `只回放得了的三段（${r.status}，${t.length} 段）`);
  ok(t[0]?.duration === 148 && t[0]?.image === 'https://is1.mock/pk-frame/1280x720sr.jpg',
    `第一段带时长与 16:9 画面（${t[0]?.duration}，${t[0]?.image}）`);
  ok(t[1] && !('duration' in t[1]) && !('image' in t[1]) && t[1].hls === hls('t2'), '没给时长和画面的那一段只有名字和地址');
  ok(t[2]?.duration === 61, `毫秒的时长换成秒（${t[2]?.duration}）`);
  H.uts.movies = []; H.uts.calls.length = 0;
}

console.log('\n■ ffmpeg 作为 HLS 客户端（HTTP）');
{
  const srv = http.createServer(async (req, res) => {
    const r = await H.worker.fetch(new Request('http://' + req.headers.host + req.url), H.env, H.ctx);
    res.writeHead(r.status, Object.fromEntries(r.headers));
    if (r.body) for await (const c of r.body) res.write(c);
    res.end();
  });
  await new Promise(r => srv.listen(18181, '127.0.0.1', r));
  const url = `http://127.0.0.1:18181/hls/${H.token('/Movies/hdr10_multi.mkv')}/master.m3u8`;
  const md5 = args => execFileSync('sh', ['-c', `ffmpeg -v error ${args} -map 0:v:0 -f framemd5 - | grep -v '^#' | awk -F, '{print $6}' | md5sum`]).toString();
  // ffmpeg 解 HLS 会阻塞事件循环，所以放进子进程里跑
  const run = cmd => new Promise(res => import('node:child_process').then(cp => cp.exec(cmd, { maxBuffer: 1 << 30 }, (e, o) => res(o))));
  const viaHls = await run(`ffmpeg -v error -i '${url}' -map 0:v:0 -f framemd5 - | grep -v '^#' | awk -F, '{print $6}' | md5sum`);
  ok(viaHls === md5(`-i '${S('hdr10_multi.mkv')}'`), '经 HLS 解码的每帧 MD5 与直接解码源文件一致');
  srv.close();
}

if (fs.existsSync(path.join(HERE, '..', 'audio-tx', 'tx.wasm'))) {
  console.log('\n■ DTS / TrueHD / Opus → AC-3 转码');
  const health = async () => (await H.call('/health')).text();
  const h0 = await health();
  await H.bindAudioTx();
  const h1 = await health();
  ok(/DTS \/ TrueHD<\/span><span>— 未配置（绑定 AUDIO_TX 或设 AUDIO_TX_URL/.test(h0) && /DTS \/ TrueHD<\/span><span>✅ 已绑定，转码 Worker 在线/.test(h1),
    '健康页：转码 Worker 绑没绑、在不在线，一眼看得到（还有 TMDB / OpenSubtitles / 剧集目录 / 访问保护）');
  const b = `/hls/${H.token('/Movies/hdr10_multi.mkv')}/`;
  const m = await (await H.call(b + 'master.m3u8')).text();
  for (const [i, label] of [[4, 'DTS'], [5, 'TrueHD'], [6, 'Opus']]) {
    const uri = new RegExp(`URI="([^"]*t${i}\\.m3u8)"`).exec(m)?.[1];
    if (!uri) { ok(false, `${label} 转码音轨未出现在主列表`); continue; }
    const dir = uri.replace(/[^/]+$/, '');
    const pl = await (await H.call(b + uri)).text();
    const durs = pl.split('\n').filter(l => l.startsWith('#EXTINF')).map(l => parseFloat(l.slice(8)));
    const parts = [Buffer.from(await (await H.call(b + dir + `t${i}.mp4`)).arrayBuffer())];
    for (let k = 0; k < durs.length; k++) parts.push(Buffer.from(await (await H.call(`${b}${dir}t${i}/${k}.m4s`)).arrayBuffer()));
    const f = path.join(OUT, `t${i}.mp4`);
    fs.writeFileSync(f, Buffer.concat(parts));
    const pcm = args => { const b = ff([...args, '-ac', '2', '-ar', '48000', '-f', 'f32le', '-']); return new Float32Array(b.buffer, b.byteOffset, b.length >> 2); };
    const ref = pcm(['-i', S('hdr10_multi.mkv'), '-map', `0:a:${i}`]), got = pcm(['-i', f]);
    // 首尾各 0.25s 不计：测试信号在 t=0 突然起振，AC-3 对这种瞬态的预回声与分段无关
    const n = (Math.min(ref.length, got.length) >> 1) - 12000, skip = 12000;
    const e = new Float64Array(n), r = new Float64Array(n);
    for (let j = skip; j < n; j++) for (let c = 0; c < 2; c++) { const d = ref[2 * j + c] - got[2 * j + c]; e[j] += d * d; r[j] += ref[2 * j + c] ** 2; }
    const sum = (a, x, y) => { let s = 0; for (let j = x; j < y; j++) s += a[j]; return s; };
    const snr = 10 * Math.log10(sum(r, skip, n) / Math.max(1e-15, sum(e, skip, n)));
    const wins = [];
    for (let w = skip; w + 512 <= n; w += 512) wins.push(sum(e, w, w + 512) / 512);
    const median = wins.slice().sort((a, b) => a - b)[wins.length >> 1] || 1e-15;
    let t = 0, worst = 0, seams = 0;
    for (const d of durs.slice(0, -1)) {
      t += d;
      const c = Math.round(t * 48000);
      if (c - 256 > skip && c + 256 < n) { seams++; worst = Math.max(worst, sum(e, c - 256, c + 256) / 512 / median); }
    }
    ok(snr > 50 && seams === durs.length - 1 && worst < 4,
      `${label} → AC-3：SNR ${snr.toFixed(1)} dB（零偏移对齐），${seams} 个接缝处误差 / 中位误差 最大 ${worst.toFixed(2)}`);
  }
}

if (H.audioTx.worker) {
  console.log('\n■ 转码 Worker 走公网地址（AUDIO_TX_URL + AUDIO_TX_KEY，不用 Service Binding）');
  const b = `/hls/${H.token('/Movies/hdr10_multi.mkv')}/`;
  const m = await (await H.call(b + 'master.m3u8')).text();
  const u4 = new RegExp('URI="([^"]*t4\\.m3u8)"').exec(m)[1];
  const seg = b + u4.replace(/[^/]+$/, '') + 't4/1.m4s';
  const ref = Buffer.from(await (await H.call(seg)).arrayBuffer());           // Service Binding 转出来的那份
  const bound = H.env.AUDIO_TX;
  delete H.env.AUDIO_TX;
  H.env.AUDIO_TX_URL = 'https://audio.test/'; H.env.AUDIO_TX_KEY = 'k-test-123';
  H.audioTx.key = 'k-test-123'; H.audioTx.calls = 0;
  caches.default.m.clear();                                                    // 清掉边缘缓存：这次必须真的去转
  const got = await H.call(seg);
  const viaUrl = Buffer.from(await got.arrayBuffer());
  ok(got.status === 200 && H.audioTx.calls > 0 && viaUrl.length > 1000 && viaUrl.equals(ref),
    `经公网地址转码：输出与 Service Binding 逐字节一致（${viaUrl.length} 字节，${H.audioTx.calls} 次调用）`);
  const health = async () => (await H.call('/health')).text();
  ok(/DTS \/ TrueHD<\/span><span>✅ 经 audio\.test，转码 Worker 在线，密钥一致/.test(await health()), '健康页：经 audio.test、在线、密钥一致');
  H.audioTx.key = 'another-key'; caches.default.m.clear();
  const bad = await H.call(seg);
  ok(bad.status === 502 && /密钥不对/.test(await health()), `两边密钥不一样：转码分段失败（${bad.status}），健康页直说「密钥不对」`);
  H.audioTx.key = '';
  ok(/没配 AUDIO_TX_KEY/.test(await health()), '转码 Worker 没配密钥：健康页提醒公网地址谁都能调');
  delete H.env.AUDIO_TX_KEY;
  H.audioTx.key = 'k-test-123';
  ok(/密钥不对/.test(await health()), '主 Worker 没带密钥、转码 Worker 要密钥：一样报「密钥不对」');
  H.env.AUDIO_TX = bound; delete H.env.AUDIO_TX_URL; H.audioTx.key = '';
}

console.log(`\n${fail ? '✗' : '✓'} ${pass} 通过，${fail} 失败`);
process.exit(fail ? 1 : 0);
