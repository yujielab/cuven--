// 样片：ffmpeg / mkvmerge 现做，杜比的 RPU 用 Worker 自己的写入器造（tests/remux.mjs 用）
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dice, read, write, ID } from './mkv.mjs';

const TESTS = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');

export function run(cmd, args, ok = [0], env = {}) {
  return new Promise((done, bad) => {
    const p = spawn(cmd, args, { env: { ...process.env, ...env } }), out = [], err = [];
    p.stdout.on('data', x => out.push(x));
    p.stderr.on('data', x => err.push(x));
    p.on('error', bad);
    p.on('close', (code, signal) => {
      const o = Buffer.concat(out), e = Buffer.concat(err).toString();
      if (!ok.includes(code)) bad(Object.assign(new Error(`${path.basename(cmd)} ${signal || code}: ${(e || o.toString()).slice(-800)}\n${args.join(' ').slice(0, 400)}`), { code, signal }));
      else done({ out: o, err: e });
    });
  });
}

/** 同时最多 n 件 */
export async function pool(n, jobs) {
  const list = [...jobs], out = [];
  await Promise.all(Array.from({ length: n }, async () => { while (list.length) { const k = out.length; out.push(null); out[k] = await list.shift()(); } }));
  return out;
}

/** 一份 RPU NAL（带 7C01 头、转义过）。kind：p5 / fel / mel / p81 / second（8.1，扩展元数据里有第二代才有的 L15）；real：像真片里的那样（ffmpeg 会逐项检查），否则写得回去的都行 */
export function rpu(X, kind, seed, real = false) {
  const d = dice(seed), coefLen = real || d.hit(0.8) ? 23 : d.int(33), cdt = real || d.hit(0.9) ? 0 : 1, len = cdt ? 32 : coefLen;
  const u = n => Math.floor(d.num() * 2 ** n), small = () => (d.hit(0.7) ? d.int(4) : d.int(2000));
  const coef = () => ({ i: cdt ? 0 : (d.hit(0.5) ? 1 : -1) * small(), f: u(len) });
  const p7 = kind === 'fel' || kind === 'mel';
  const H = { rpu_type: 2, rpu_format: 18, vdr_rpu_profile: kind === 'p5' ? 0 : 1, vdr_rpu_level: 0, seq: 1, chroma_explicit: 0, cdt, log2_denom: coefLen,
    normalized_idc: 1, full_range: kind === 'p5' ? 1 : 0, ext: true, bl_bit_depth_minus8: 2, el_bit_depth_raw: 2, vdr_bit_depth_minus8: 4,
    spatial_resampling: 0, reserved3: 0, el_spatial_resampling: p7 ? 1 : 0, disable_residual: p7 ? 0 : 1, dm_present: 1, use_prev: 0 };
  const curves = [0, 1, 2].map(() => {
    const n = d.int(8), piv = Array.from({ length: n + 2 }, () => u(10));
    return { n, piv, pieces: Array.from({ length: n + 1 }, () => {
      if (d.hit(0.7)) { const order = d.int(2); return { idc: 0, order, lin: 0, c: Array.from({ length: order + 2 }, coef) }; }
      const order = d.int(3);
      return { idc: 1, order, k0: coef(), c: Array.from({ length: (order + 1) * 7 }, coef) };
    }) };
  });
  const M = { id: 0, cs: 0, cf: 0, curves, nx: d.int(3), ny: d.int(3) };
  if (p7) {
    M.nlq_method = 0;
    M.nlq_pivots = [0, 1023];
    M.nlq = [0, 1, 2].map(() => (kind === 'mel' ? { off: 0, maxI: 1, max: 0, slI: 0, sl: 0, thI: 0, th: 0 }
      : { off: 1 + d.int(1023), maxI: cdt ? 0 : d.int(3), max: u(len), slI: cdt ? 0 : d.int(3), sl: u(len), thI: cdt ? 0 : d.int(3), th: u(len) }));
    if (kind === 'mel' && cdt) for (const q of M.nlq) q.maxI = 0;
  }
  const data = Buffer.from(Array.from({ length: 4000 }, () => (d.hit(0.4) ? 0 : d.int(256))));
  let at = d.int(8);
  const blocks = levels => levels.map(([level, n]) => { const b = { len: n, level, at, bits: n * 8 }; at += n * 8; return b; });
  const D = { compressed: false, ids: [0, 0, d.int(2)], fixed: [16, 16, 16, 16, 16, 16, 16, 16, 16, 32, 32, 32, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 32, 5, 2, 2, 2, 12, 12, 10].map(u) };
  if (real) D.fixed.splice(21, 11, 65535, 0, 0, 0, 12, 0, 0, 1, 62, 3696, 42);
  D.cm29 = blocks([[1, 5], ...Array.from({ length: d.int(4) }, () => [2, 11]), [5, 7], [6, 8]]);
  if (kind === 'second') D.cm40 = blocks([[3, 2], [9, 1], [11, 4], [15, 6 + d.int(20)], [16, 3], [254, 2]]);
  else if (d.hit(0.6)) D.cm40 = blocks([[3, 2], [8, 10 + d.int(8)], [9, 1], [11, 4], [254, 2]]);
  const nal = X.nalEscape(X.dvRpuWrite({ H, M, D, coefLen: len, data, tz: d.hit(0.1) ? 2 : 0 }));
  return Buffer.concat([Buffer.from([0x7C, 0x01]), Buffer.from(nal)]);
}

const SRT = `1
00:00:01,000 --> 00:00:03,500
Hello <i>world</i> — first line

2
00:00:03,900 --> 00:00:05,200
{\\an8}Second cue\\Nwith two\\hlines & <b>more</b>

3
00:00:05,250 --> 00:00:07,000
字幕由某某字幕组制作
www.example.com

4
00:00:07,900 --> 00:00:08,100
<font color="#ff0000">Across</font> a boundary

5
00:00:09,000 --> 00:00:10,000
- What?
- 3 < 4 > 2

`;
const ASS = `[Script Info]
ScriptType: v4.00+
PlayResX: 384

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1
Style: Staff,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:02.00,Staff,,0,0,0,,翻译 张三
Dialogue: 0,0:00:02.00,0:00:04.00,Default,,0,0,0,,{\\an8}中文字幕 第一句\\N第二行
Dialogue: 0,0:00:03.50,0:00:06.40,Default,,0,0,0,,{\\i1}斜体{\\i0}第二句，逗号, 测试
Dialogue: 1,0:00:03.50,0:00:06.40,Default,,0,0,0,,{\\i1}斜体{\\i0}第二句，逗号, 测试
Dialogue: 0,0:00:07.00,0:00:07.50,Default,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100{\\p0}
Dialogue: 0,0:00:08.00,0:00:09.00,Default,,0,0,0,,{\\b1\\i1}都有{\\b0} 你好吗？
`;

const pic = (o = {}) => ['-f', 'lavfi', '-i', `testsrc2=size=${o.size || '320x180'}:rate=${o.rate || '24000/1001'},${o.vf ? o.vf + ',' : ''}format=${o.fmt || 'yuv420p'}`, '-t', String(o.t || 11)];
export const HDR = 'colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400:hdr10=1';
const x265 = extra => ['-c:v', 'libx265', '-preset', 'ultrafast', '-pix_fmt', /colorprim=bt2020/.test(extra) ? 'yuv420p10le' : 'yuv420p', '-x265-params', `log-level=error:pools=2:${extra}`];

/**
 * 双轨式杜比：基础层、增强层各一条视频轨，按 how 排在一起：
 *   queue 谁的下一块时间早先写谁（mkvmerge 那样：有 B 帧时一串基础层、一串增强层）；lead 增强层的一帧总在基础层的前面；数字：增强层比基础层晚这么多帧
 */
function twin(film, el, how) {
  const number = 7, head = el.tracks[0], other = { ...head, number, kids: head.kids.map(k => (k.id === ID.TrackNumber ? { ...k, data: Buffer.from([number]) } : k)) };
  const main = film.tracks[0].number, bl = film.blocks.filter(b => b.track === main), extra = el.blocks.filter(b => b.track === head.number).map(b => ({ ...b, track: number }));
  let blocks = [];
  if (how === 'queue') {
    const lanes = [bl, extra, film.blocks.filter(b => b.track !== main)].map(l => [...l]);
    while (lanes.some(l => l.length)) blocks.push(lanes.filter(l => l.length).reduce((a, b) => (b[0].time < a[0].time ? b : a)).shift());
  } else {
    let n = 0;
    for (const b of film.blocks) {
      if (b.track !== main) { blocks.push(b); continue; }
      const i = n++;
      if (how === 'lead') blocks.push(extra[i], b); else blocks.push(b, extra[i - how]);
    }
    if (how !== 'lead') blocks.push(...extra.slice(extra.length - how));
    blocks = blocks.filter(Boolean);
  }
  return { ...film, tracks: [film.tracks[0], other, ...film.tracks.slice(1)], blocks };
}

/** 给一条 HEVC 码流的每一帧接上 RPU，三帧一换（真片里同一个镜头的几帧一样）；el：前面再加一个增强层的 NAL。first：RPU 的种子 */
export function dolby(X, src, kind, { el = false, first = 1000 } = {}) {
  const parts = [], start = Buffer.from([0, 0, 0, 1]), nals = [];
  for (let i = 0; i + 3 < src.length; i++) if (!src[i] && !src[i + 1] && src[i + 2] === 1) { nals.push(i + 3); i += 2; }
  let open = false, n = 0;
  const close = () => {
    if (el) parts.push(start, Buffer.from([0x7E, 0x01, 0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0, 0, 3, 0, 0xB0, n & 127 | 1]));
    parts.push(start, rpu(X, kind, first + Math.floor(n++ / 3), true));
    open = false;
  };
  nals.forEach((s, k) => {
    let e = k + 1 < nals.length ? nals[k + 1] - 3 : src.length;
    while (e > s && !src[e - 1]) e--;
    const type = (src[s] >> 1) & 63;
    if (open && (type < 32 ? src[s + 2] & 0x80 : type <= 40 && type !== 38)) close();
    parts.push(start, src.subarray(s, e));
    if (type < 32) open = true;
  });
  close();
  return Buffer.concat(parts);
}

/** 在 dir 里做出全部样片，回文件名；名字带 ! 的是该报错的 */
export async function make(dir, X, seeds) {
  const at = f => path.join(dir, f), have = f => fs.existsSync(at(f));
  // 先写成别的名字，做完再改名：半途断掉的不会被下次当成做好的
  const once = async (out, job) => { if (have(out)) return; const part = at(`part.${out}`); await job(part); fs.renameSync(part, at(out)); };
  const ff = (out, ...a) => once(out, f => run('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', ...a, f]));
  const mux = (out, ...a) => once(out, f => run('mkvmerge', ['-q', '-o', f, ...a.map(x => (/^@/.test(x) ? at(x.slice(1)) : x))], [0, 1]));
  fs.writeFileSync(at('en.srt'), SRT);
  fs.writeFileSync(at('zh.ass'), ASS);

  // 声音：每个声道不同频率的 5.1，几种编码一次出齐
  const tone = [440, 660, 880, 330, 550, 110].map((hz, i) => `sine=${hz}:sample_rate=48000:duration=11[s${i}]`).join(';') + ';[s0][s1][s2][s3][s4][s5]join=inputs=6:channel_layout=5.1[a]';
  await ff('a.wav', '-filter_complex', tone, '-map', '[a]', '-c:a', 'pcm_s24le');
  const sound = (out, ...a) => () => ff(out, '-i', at('a.wav'), ...a);
  await pool(4, [
    sound('a.eac3', '-c:a', 'eac3', '-b:a', '640k'), sound('a.ac3', '-c:a', 'ac3', '-b:a', '448k'), sound('a44.ac3', '-ar', '44100', '-ac', '2', '-c:a', 'ac3', '-b:a', '192k'),
    sound('a.m4a', '-ac', '2', '-c:a', 'aac', '-b:a', '128k'), sound('a.flac', '-ac', '2', '-c:a', 'flac'), sound('alac.m4a', '-ac', '2', '-c:a', 'alac'),
    sound('a.dts', '-c:a', 'dca', '-strict', '-2', '-b:a', '1509k'), sound('a.thd', '-c:a', 'truehd', '-strict', '-2'), sound('a.opus', '-ac', '2', '-c:a', 'libopus', '-b:a', '96k'),
    sound('a.ogg', '-ac', '2', '-c:a', 'libvorbis'), sound('a.mp3', '-ac', '2', '-c:a', 'libmp3lame'), sound('a.mp2', '-ac', '2', '-c:a', 'mp2'),
    () => ff('hdr.hevc', ...pic({ fmt: 'yuv420p10le' }), ...x265(`keyint=48:min-keyint=48:bframes=4:b-pyramid=1:open-gop=1:${HDR}`)),
    () => ff('quarter.hevc', ...pic({ fmt: 'yuv420p10le', size: '160x90' }), ...x265('keyint=48:min-keyint=48:bframes=4:b-pyramid=1:open-gop=1')),
    () => ff('hlg.hevc', ...pic({ fmt: 'yuv420p10le', rate: '50', t: 7 }), ...x265('keyint=50:min-keyint=50:bframes=3:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc')),
    () => ff('rh.hevc', ...pic({ rate: '25', t: 7, size: '322x182' }), ...x265('keyint=25:min-keyint=25:bframes=3:repeat-headers=1')),
    () => ff('avc.mp4', ...pic({ rate: '25', vf: 'setsar=8/9' }), '-f', 'lavfi', '-i', 'sine=frequency=500:sample_rate=44100', '-t', '11', '-c:v', 'libx264', '-preset', 'veryfast', '-bf', '3',
      '-x264-params', 'b-pyramid=normal:keyint=50:min-keyint=50:threads=2', '-c:a', 'aac', '-b:a', '96k'),
    () => ff('rh.h264', ...pic({ rate: '25', t: 7, size: '322x182' }), '-c:v', 'libx264', '-preset', 'veryfast', '-bf', '3', '-g', '25', '-f', 'h264'),
    () => ff('av1.mkv', ...pic({ rate: '30000/1001', fmt: 'yuv420p10le', t: 7 }), '-f', 'lavfi', '-i', 'sine=frequency=700:sample_rate=48000', '-t', '7', '-c:v', 'libsvtav1', '-preset', '12', '-g', '60',
      '-pix_fmt', 'yuv420p10le', '-color_primaries', 'bt2020', '-color_trc', 'smpte2084', '-colorspace', 'bt2020nc', '-c:a', 'libopus', '-b:a', '64k', '-f', 'matroska'),
    () => ff('raw.mkv', ...pic({ rate: '60', t: 7, size: '318x178' }), '-f', 'lavfi', '-i', 'sine=frequency=300:sample_rate=32000', '-t', '7', ...x265('keyint=60:min-keyint=30:bframes=3'), '-c:a', 'aac', '-b:a', '64k', '-f', 'matroska'),
    () => ff('old!.mkv', ...pic({ t: 3 }), '-c:v', 'mpeg2video', '-f', 'matroska'),
  ]);

  // 杜比：7 档的带着增强层
  const inject = (out, kind, el, from = kind === 'p84' ? 'hlg.hevc' : 'hdr.hevc') => {
    if (!have(out)) fs.writeFileSync(at(out), dolby(X, fs.readFileSync(at(from)), kind === 'p84' ? 'p81' : kind, { el }));
  };
  inject('p5.hevc', 'p5');
  inject('fel.hevc', 'fel', true);
  inject('mel.hevc', 'mel', true);
  inject('p81.hevc', 'p81');
  inject('p84.hevc', 'p84');
  inject('second.hevc', 'second');
  // 双轨式的增强层：四分之一大小的画面，每一帧的 RPU 和 fel.hevc 里的一样
  inject('el.hevc', 'fel', false, 'quarter.hevc');

  const subs = ['--language', '0:eng', '--track-name', '0:English, "quoted"', '@en.srt', '--language', '0:chi', '--track-name', '0:简体中文', '@zh.ass'];
  await pool(4, [
    // 各种音轨都有，两种封装器各一份
    () => mux('multi.mkv', '@hdr.hevc', '--language', '0:eng', '--track-name', '0:English 5.1', '@a.eac3', '--language', '0:jpn', '@a.ac3', '--language', '0:fre', '@a.m4a', '--language', '0:ger',
      '@a.flac', '--language', '0:spa', '@a.dts', '--language', '0:ita', '@a.thd', '--language', '0:kor', '@a.opus', '--language', '0:chi', '--track-name', '0:粤语 Commentary', '@a44.ac3', ...subs,
      '--language', '0:eng', '--forced-track', '0:yes', '--compression', '0:zlib', '@en.srt'),
    () => ff('ff.mkv', '-i', at('avc.mp4'), '-i', at('a.wav'), '-i', at('alac.m4a'), '-i', at('a.mp3'), '-i', at('a.ogg'), '-i', at('a.mp2'), '-i', at('a.eac3'), '-i', at('a.flac'), '-i', at('en.srt'), '-i', at('zh.ass'),
      ...Array.from({ length: 10 }, (_, i) => ['-map', String(i)]).flat(), '-c', 'copy', '-c:s:0', 'srt', '-c:s:1', 'ass', '-metadata:s:a:0', 'language=eng', '-metadata:s:s:1', 'language=chi', '-f', 'matroska'),
    () => mux('avc.mkv', '@avc.mp4', '@a.ac3', '--compression', '0:zlib', '--language', '0:chi', '--track-name', '0:繁體', '@zh.ass'),
    () => mux('lace_x.mkv', '--engage', 'lacing_xiph', '--engage', 'no_simpleblocks', '@avc.mp4', '@a.mp3', '@a.opus', '--cues', '0:none', '@en.srt'),
    () => mux('lace_e.mkv', '--engage', 'lacing_ebml', '--engage', 'no_cue_relative_position', '@avc.mp4', '@a.ogg', '@a.dts', '@en.srt'),
    () => mux('noseek.mkv', '--engage', 'no_meta_seek', '--engage', 'no_cue_duration', '--cluster-length', '900ms', '@avc.mp4', '@a.eac3', '@en.srt'),
    () => mux('dts.mkv', '-A', '@avc.mp4', '--language', '0:eng', '@a.dts'),
    () => ff('web.webm', '-i', at('av1.mkv'), '-c', 'copy', '-f', 'webm'),
    () => mux('av1_m.mkv', '@av1.mkv', '@a.m4a'),
    () => mux('hlg.mkv', '@hlg.hevc', '@a.flac'),
    ...['p5', 'fel', 'mel', 'p81', 'p84', 'second'].map(k => () => mux(`${k}.mkv`, `@${k}.hevc`, '@a.eac3')),
    () => mux('bl.mkv', '@hdr.hevc', '@a.eac3'),
    () => mux('el.mkv', '@el.hevc'),
    () => mux('rh_h.mkv', '@rh.hevc'),
    () => mux('rh_a.mkv', '--default-duration', '0:25fps', '@rh.h264'),
    () => mux('nocues!.mkv', '--no-cues', '@avc.mp4'),
    () => mux('sound!.mkv', '@a.ac3'),
  ]);
  for (const [a, b] of [['rh_h.mkv', 'h'], ['rh_a.mkv', 'a'], ['av1.mkv', 'o'], ['fel.mkv', 'd']]) if (!have(`${b}_nopriv.mkv`)) await run('node', [path.join(TESTS, 'mkv-variants.mjs'), at(a), at(b)]);

  // 自己拼的：同一份编码，换各种写法
  const film = name => read(fs.readFileSync(at(name)));
  const own = (name, from, o, seed, part = 1) => { if (have(name)) return; const b = write(typeof from === 'string' ? film(from) : from(), o, seed); fs.writeFileSync(at(name), b.subarray(0, Math.floor(b.length * part))); };
  own('w_locked!.mkv', 'avc.mkv', { encrypted: true });
  own('w_strip.mkv', 'multi.mkv', { strip: [1, 2, 17], lace: { 2: 3 }, relative: false, cues: 'front' }, 3);
  own('w_unknown.mkv', 'fel.mkv', { unknown: 'segment', groups: 0.3, cues: 'lost', noise: true }, 4);
  own('w_vfr.mkv', 'avc.mkv', { jitter: 7, noDuration: true, subCues: false, shift: 83, gaps: true, track: t => { t.kids = t.kids.filter(k => k.id !== ID.DefaultDuration); } }, 5);
  own('w_split.mkv', 'multi.mkv', { unaligned: true, blocks: 60, relative: false, unknown: true, lace: { 2: 1 }, fewCues: true, subCues: 'time' }, 6);
  own('w_fonts.mkv', 'avc.mkv', { attach: 900000, cues: 'second', noise: true }, 9);
  // 传了一半的：索引在前面，后头没了
  own('w_cut.mkv', 'fel.mkv', { cues: 'front' }, 7, 0.7);
  own('w_cut2.mkv', 'lace_e.mkv', { cues: 'front', relative: false, unknown: 'segment', groups: 0.5 }, 8, 0.45);
  // 双轨式杜比 7 档。出来的画面要和单轨的 fel.mkv 一样（tests/remux.mjs）
  const two = (name, how, o, seed) => own(name, () => twin(film('bl.mkv'), film('el.mkv'), how), o, seed);
  two('two_queue.mkv', 'queue', {}, 11);
  two('two_time.mkv', 'queue', { relative: false, unknown: true, groups: 0.5, noise: true }, 12);
  two('two_lead.mkv', 'lead', { opens: 7, strip: [1] }, 13);
  two('two_lag.mkv', 9, { relative: false, cues: 'front' }, 14);
  two('two_near.mkv', 0, { groups: 1 }, 15);
  // 增强层中间断了一截、后半没了；第二条视频轨不是增强层的
  const gone = f => ({ ...f, blocks: f.blocks.filter(b => b.track !== 7 || b.time < 3000 || (b.time > 5000 && b.time < 8000)) });
  own('w_holes.mkv', () => gone(twin(film('bl.mkv'), film('el.mkv'), 'queue')), {}, 16);
  own('w_angle.mkv', () => twin(film('bl.mkv'), film('rh_h.mkv'), 'queue'), {}, 17);
  // 第二代：配置盒里写着的（功能标志的最高一位，再带一位压缩标志）
  own('w_second.mkv', 'p81.mkv', { track: t => {
    for (const k of t.kids) if (k.id === 0x41E4) {
      const p = k.data.findIndex((_, i) => k.data.subarray(i, i + 4).equals(Buffer.from('dvvC')));
      const at = k.data.indexOf(Buffer.from([0x41, 0xED])) + 3;
      if (p < 0 || at < 3) throw new Error('mkvmerge 没写杜比的配置盒');
      k.data = Buffer.from(k.data);
      k.data[at + 4] |= 0x06;
      k.data[at + 5] = 0x01;
    }
  } }, 18);
  for (let seed = 1; seed <= seeds; seed++) {
    const d = dice(seed * 7919), from = ['multi.mkv', 'ff.mkv', 'avc.mkv', 'av1_m.mkv', 'fel.mkv', 'h_annexb.mkv', 'lace_e.mkv'][seed % 7];
    own(`r${seed}.mkv`, from, {
      lace: d.hit(0.6) ? { 2: 1 + d.int(3) } : undefined, groups: d.pick([0, 0, 0.3, 1]), strip: d.pick([undefined, [2], [1, 2], [17]]), zlib: d.hit(0.5),
      unknown: d.pick([false, false, true, 'segment']), relative: d.hit(0.6), subCues: d.pick([true, true, false, 'time']), cues: d.pick(['end', 'end', 'front', 'second', 'lost']),
      noise: d.hit(0.5), shift: d.pick([0, 0, 83, 1000, 2]), jitter: d.pick([0, 0, 1, 9]), gaps: d.hit(0.3), blocks: d.pick([0, 30, 200]), unaligned: d.hit(0.4), fewCues: d.hit(0.3),
      noDuration: d.hit(0.2), docType: d.pick(['matroska', 'webm']), scale: d.pick([0, 0, 0, 100000, 333333]),
    }, seed);
  }
  return fs.readdirSync(dir).filter(f => /\.(mkv|webm)$/.test(f) && !f.startsWith('part.'));
}
