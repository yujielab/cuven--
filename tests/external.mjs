// 外接影片从连上服务器到放完的整条路（ios/Cuven/External/）：
//   SWIFTC=/路径/swiftc node tests/external.mjs
// 把 App 里那几个文件和一个小程序（external/main.swift）一起编，本机代理换成它自己的；WebDAV 服务器由 external/dav.mjs 装。
// 查的是：TS、AVI、WMV… 由引擎拆的那条路，登录（Basic、Digest）、口令不外泄、跳到网盘直链、传一半断掉、原文件和放出来的一帧不差、外挂字幕、拖动进度、服务器转码那条路的字幕。
// 在 Mac 上跑时，每一样再用系统的播放器（AVPlayer）放一遍，另外多查自签证书、几种音轨、大文件读得慢时按不按得住：这些 Linux 上没有。
// 各家服务器的目录、认名字、Emby / Jellyfin 的接口、MKV 和 MP4 的细节各有自己的测试。没有 swiftc 或 ffmpeg 就跳过。
//   EXTERNAL_DIR：样片放哪儿（默认临时目录，跑完删掉），下次接着用；EXTERNAL_BIN：用编好的小程序，不重编；EXTERNAL_ONLY=engine / discs / layers / fusion / copies / tracks / online / refused / heads / ahead：只查引擎、光盘镜像、双层的杜比视界、两层合起来、下载好的 TS 和 AVI、字幕音轨、在线字幕、被拒的那一段
//   CUVENTX_LIB：libCuvenTx.a 在哪个目录（ios/Vendor/CuvenTx/build.sh 编的，Mac 上 CUVENTX_SLICES=macosx），有就连本机转音轨一起查
//   CUVENVX_LIB：libCuvenVx.a 在哪个目录（ios/Vendor/CuvenVx/build.sh，同上），有就连 TS、AVI、WMV… 一起查
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { execFile, spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { Dav } from './external/dav.mjs';
import { WORDS, sup } from './external/caption.mjs';
import * as Disc from './external/disc.mjs';
import { ahead } from './external/ahead.mjs';
import { fusion } from './external/fusion.mjs';
import { HDR, dolby } from './remux/samples.mjs';
import { frames as units } from './remux/worker.mjs';

const MAC = process.platform === 'darwin', LIB = process.env.CUVENTX_LIB && path.resolve(process.env.CUVENTX_LIB), VX = process.env.CUVENVX_LIB && path.resolve(process.env.CUVENVX_LIB);
const HERE = path.dirname(fileURLToPath(import.meta.url)), EXT = path.join(HERE, '../ios/Cuven/External');
const swiftc = [process.env.SWIFTC, 'swiftc'].find(c => c && spawnSync(c, ['--version']).status === 0);
if (!swiftc && !process.env.EXTERNAL_BIN || spawnSync('ffmpeg', ['-version']).status !== 0) { console.log('external 0 0（没有 swiftc 或 ffmpeg，跳过）'); process.exit(0); }
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x === undefined ? '' : JSON.stringify(x).slice(0, 900)); } };
const DIR = process.env.EXTERNAL_DIR ? path.resolve(process.env.EXTERNAL_DIR) : fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-external-')), at = f => path.join(DIR, f);
fs.mkdirSync(DIR, { recursive: true });
const clean = { ...process.env, no_proxy: '*', http_proxy: '', HTTP_PROXY: '', https_proxy: '', HTTPS_PROXY: '' };
const sh = (c, a, timeout = 60_000) => new Promise(r => execFile(c, a, { encoding: 'utf8', maxBuffer: 1 << 28, timeout, env: clean }, (e, out, err) => r({ code: e ? e.code ?? e.signal : 0, out, err })));

// ── 编、做样片（同时） ───────────────────────────────────────────
const bin = process.env.EXTERNAL_BIN || at('external');
async function build() {
  if (process.env.EXTERNAL_BIN) return;
  const list = d => fs.readdirSync(d).filter(f => f.endsWith('.swift')).map(f => path.join(d, f));
  // 只有 App 里才有的那几个不编：界面、存储、系统的播放器。写回应的那个（ExternalRoute）要 Network 框架，Mac 上才有
  const sources = [...list(EXT).filter(f => !(MAC ? /(External(Playback|Parts|More|Share|Gift|Shelf|Store(\+\w+)?|Browse|Cloud\w*|Pages|Pool\w*)|EmbyClient\+(State|Share))\.swift$/ : /(External(Playback|Parts|More|Share|Gift|Route|Shelf|Store(\+\w+)?|Browse|Cloud\w*|Pages|Pool\w*)|EmbyClient\+(State|Share))\.swift$/).test(f)), ...list(path.join(EXT, 'Remux')), ...list(path.join(EXT, 'Engine')), ...list(path.join(HERE, 'external')), path.join(EXT, '../Core/TitleText.swift')];
  // 两层合成要的：着色器当 C++ 编一遍（Linux 上没有显卡），和无损的编码器
  const soft = VX && await sh(['c++', path.join(path.dirname(swiftc), 'clang++')].find(c => spawnSync(c, ['--version']).status === 0), ['-std=c++17', '-O2', '-w', '-x', 'c++', '-I', path.join(HERE, 'external/soft'), '-c', path.join(HERE, 'external/soft/fusion.cpp'), '-o', at('fusion.o')]);
  if (soft) ok(soft.code === 0, '两层合成：着色器当 C++ 编得过', soft.err.split('\n').filter(l => /error/.test(l)).slice(0, 6));
  const r = await sh(swiftc, ['-swift-version', '5', '-Onone', '-module-name', 'external', '-module-cache-path', at('mc'), '-o', bin, ...sources,
    ...LIB ? ['-I', path.join(HERE, '../ios/Vendor/CuvenTx/include'), '-L', LIB, '-lCuvenTx', '-lm'] : [],
    ...VX ? ['-I', path.join(HERE, '../ios/Vendor/CuvenVx/include'), '-L', VX, '-lCuvenVx', '-lm', at('fusion.o'), ...MAC ? ['-lc++'] : ['-lpthread', '-lstdc++']] : []], 300_000);
  ok(r.code === 0, '编得过', r.err.split('\n').filter(l => /error:/.test(l)).slice(0, 6));
  if (r.code !== 0) finish();
}
const srt = list => list.map(([a, b, t], i) => { const c = s => new Date(s * 1000).toISOString().slice(11, 23).replace('.', ','); return `${i + 1}\r\n${c(a)} --> ${c(b)}\r\n${t}\r\n`; }).join('\r\n');
/** 系统的播放器打不开的：声音是哪几条；whole = 画面原样拷，一个像素都不差 */
const ODD = { 'film.ts': { audio: ['zh', 'en'], how: 'ac-3 copy,aac copy', whole: true }, 'film.m2ts': { audio: ['en'], how: 'ec-3 copy', whole: true }, 'film.avi': { audio: [''], how: 'mp3 transcode' },
  'film.wmv': { audio: ['en'], how: 'wmav2 transcode' }, 'film.vob': { audio: [''], how: 'ac-3 copy' } };
/** 图形字幕：[从, 到, [[第几句, 从上往下多少], …]]。有跨着分段的、上下各一句的、隔了很久的、同一张图又来一次的 */
const SCREENS = [[1, 2.5, [[0, 620]]], [4.5, 9.25, [[1, 610]]], [12, 14, [[2, 40], [3, 620]]], [31, 33, [[0, 620]]]];
/** 认出来的标点可能是半角的 */
const plain = s => s.replace(/\s/g, '').replace(/,/g, '，');
/** 哪个文件里有哪几条图形字幕（语言） */
const PICTURES = { 'pictures.mkv': ['zh-Hans', 'en'], 'pictures.m2ts': ['und'], 'pictures.vob': ['und'] };
const LINES = Array.from({ length: 18 }, (_, i) => [i * 2 + 0.5, i * 2 + 2, `第 ${i + 1} 句：这是说话的内容，我们来看看`]);
async function media() {
  if (fs.existsSync(at('done'))) return;
  fs.writeFileSync(at('own.srt'), srt(LINES.map(([a, b], i) => [a, b, `Line number ${i + 1}`])));
  fs.writeFileSync(at('zh.srt'), srt(LINES));
  fs.writeFileSync(at('en.srt'), srt(LINES.map(([a, b], i) => [a, b, `This is what they said <i>there</i> & then, number ${i + 1}`])));
  // 网上下来的简体字幕常是 GBK 的
  await sh('sh', ['-c', 'iconv -f UTF-8 -t GB18030 "$1" > "$2"', 'sh', at('zh.srt'), at('gbk.srt')]);
  const pic = ['-f', 'lavfi', '-i', 'testsrc2=size=960x540:rate=24000/1001', '-f', 'lavfi', '-i', 'sine=440:sample_rate=48000', '-f', 'lavfi', '-i', 'sine=660:sample_rate=48000'];
  const base = ['-hide_banner', '-loglevel', 'error', '-y', ...pic, '-i', at('own.srt'), '-t', '36', '-threads', '2'];
  const x264 = ['-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '48', '-b:v', '3M'];
  const all = await Promise.all([
    sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', '-map', '2:a', '-map', '3:s', ...x264, '-c:a', 'ac3', '-ac', '6', '-c:s', 'srt', '-metadata:s:a:0', 'language=chi', '-metadata:s:a:1', 'language=eng', '-metadata:s:s:0', 'language=eng', at('film.mkv')]),
    sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', '-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', 'log-level=error:pools=2', '-b:v', '2M', '-tag:v', 'hev1', '-c:a', 'aac', at('film.mp4')]),
    // 服务器转码出来的样子：Emby 的 TS 从第 10 秒起，Jellyfin 的 fMP4 从 0 起
    sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', ...x264, '-bf', '0', '-c:a', 'ac3', '-output_ts_offset', '10', '-muxdelay', '0', '-muxpreload', '0', '-f', 'hls', '-hls_time', '4', '-hls_playlist_type', 'vod', '-hls_segment_filename', at('ts%d.ts'), at('ts.m3u8')]),
    sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', ...x264, '-c:a', 'ac3', '-f', 'hls', '-hls_time', '4', '-hls_playlist_type', 'vod', '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', 'fm-init.mp4', '-hls_segment_filename', at('fm%d.mp4'), at('fm.m3u8')]),
    // 要转成 AC-3 的几种音轨；声音用噪声：错开几个采样都比得出来
    ...!LIB ? [] : [sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=960x540:rate=24000/1001', '-f', 'lavfi', '-i', 'anoisesrc=color=pink:seed=3:sample_rate=48000:amplitude=0.4,pan=5.1|FL=c0|FR=0.8*c0|FC=0.5*c0|LFE=0.2*c0|BL=0.3*c0|BR=0.3*c0', '-t', '36',
      '-map', '0:v', '-map', '1:a', '-map', '1:a', '-map', '1:a', '-map', '1:a', ...x264, '-strict', '-2', '-c:a:0', 'dca', '-b:a:0', '1509k', '-c:a:1', 'truehd', '-c:a:2', 'libopus', '-b:a:2', '384k', '-c:a:3', 'pcm_s24le',
      ...['eng', 'jpn', 'fre', 'chi'].flatMap((l, i) => [`-metadata:s:a:${i}`, `language=${l}`]), at('sound.mkv')])],
    ...!VX ? [] : [
      ['film.ts', '-map', '2:a', ...x264, '-bf', '2', '-c:a:0', 'ac3', '-ac:a:0', '6', '-c:a:1', 'aac', '-metadata:s:a:0', 'language=chi', '-metadata:s:a:1', 'language=eng', '-f', 'mpegts'],
      ['film.m2ts', '-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', 'log-level=error:pools=2:keyint=48', '-b:v', '2M', '-c:a', 'eac3', '-ac', '6', '-metadata:s:a:0', 'language=eng', '-mpegts_m2ts_mode', '1', '-f', 'mpegts'],
      ['film.avi', '-c:v', 'mpeg4', '-vtag', 'XVID', '-bf', '2', '-b:v', '4M', '-c:a', 'libmp3lame', '-b:a', '192k'],
      ['film.wmv', '-c:v', 'wmv2', '-b:v', '4M', '-c:a', 'wmav2', '-b:a', '192k', '-metadata:s:a:0', 'language=eng'],
      ['film.vob', '-c:v', 'mpeg2video', '-bf', '2', '-b:v', '6M', '-maxrate', '8M', '-bufsize', '4M', '-c:a', 'ac3', '-f', 'vob'],
    ].map(([f, ...a]) => sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', ...a, at(f)])),
    // 图形字幕：MKV 里 PGS 和 VobSub 各一条（简体、英文），蓝光的 M2TS、DVD 的 VOB 里各一条
    ...!VX ? [] : [(async () => {
      fs.writeFileSync(at('own.sup'), sup(SCREENS));
      const from = [...base.slice(0, -6), '-itsoffset', '1', '-fix_sub_duration', '-i', at('own.sup'), '-t', '36', '-map', '0:v', '-map', '1:a', '-map', '3:s', '-threads', '2'];
      const all = await Promise.all([
        sh('ffmpeg', [...from, '-map', '3:s', ...x264, '-c:a', 'ac3', '-c:s:0', 'copy', '-c:s:1', 'dvdsub', '-metadata:s:s:0', 'language=chi', '-metadata:s:s:0', 'title=简体', '-metadata:s:s:1', 'language=eng', at('pictures.mkv')]),
        sh('ffmpeg', [...from, ...x264, '-c:a', 'ac3', '-c:s', 'copy', '-mpegts_m2ts_mode', '1', '-f', 'mpegts', at('pictures.m2ts')]),
        sh('ffmpeg', [...from, '-c:v', 'mpeg2video', '-b:v', '6M', '-maxrate', '8M', '-bufsize', '4M', '-c:a', 'ac3', '-c:s', 'dvdsub', '-f', 'vob', at('pictures.vob')]),
      ]);
      return all.find(r => r.code !== 0) || all[0];
    })()],
    ...!MAC ? [] : [
      // 没有字幕、三种音轨、10 位的 HEVC（不做 HDR 的：没有 HDR 屏幕的 Mac 不肯放，-11868）；和手机拍的那种 MOV
      sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', '-map', '2:a', '-map', '1:a', '-c:v', 'libx265', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p10le', '-b:v', '3M', '-g', '48', '-x265-params', 'log-level=error:pools=2',
        '-c:a:0', 'eac3', '-ac:a:0', '6', '-c:a:1', 'flac', '-c:a:2', 'aac', '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=jpn', '-metadata:s:a:2', 'language=fre', at('ten.mkv')]),
      sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', '-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', 'log-level=error:pools=2', '-b:v', '2M', '-tag:v', 'hvc1', '-c:a', 'aac', at('phone.mov')]),
    ],
  ]);
  ok(all.every(r => r.code === 0), '样片做得出来', all.map(r => r.err.slice(0, 200)));
  if (all.every(r => r.code === 0)) fs.writeFileSync(at('done'), '');
}
function finish() {
  if (!process.env.EXTERNAL_DIR) fs.rmSync(DIR, { recursive: true, force: true });
  console.log(`external ${pass} ${fail}`);
  process.exit(fail ? 1 : 0);
}

// ── 小程序：一行一条命令 ─────────────────────────────────────────
class App {
  static all = new Set();
  constructor() {
    this.p = spawn(bin, [], { stdio: ['pipe', 'pipe', 'ignore'], env: clean });
    this.n = 0; this.wait = new Map();
    App.all.add(this);
    this.p.stdin.on('error', () => {});
    readline.createInterface({ input: this.p.stdout }).on('line', l => { let j; try { j = JSON.parse(l); } catch { return; } this.wait.get(j.id)?.(j); this.wait.delete(j.id); });
    this.p.on('exit', (c, s) => { this.dead = `exit ${c} ${s}`; App.all.delete(this); for (const f of this.wait.values()) f({ error: this.dead }); });
  }
  ask(op, o = {}, wait = 45_000) {
    const id = ++this.n;
    return new Promise(r => {
      if (this.dead) return r({ error: this.dead });
      const t = setTimeout(async () => { this.wait.delete(id); r({ error: 'no answer', ...op === 'state' ? {} : { state: await this.state() } }); }, wait);
      this.wait.set(id, j => { clearTimeout(t); r(j); });
      this.p.stdin.write(JSON.stringify({ op, id, ...o }) + '\n');
    });
  }
  /** 手上有什么：正等着谁（认字、编码器）、哪几个请求还没答完，各等了几秒 */
  async state() { const { doing, asks, error } = await this.ask('state', {}, 5000); return error ?? { doing, asks: asks.slice(0, 12), more: Math.max(0, asks.length - 12) }; }
  /** 走不下去了：说是哪一步、手上有什么（Mac 上连每条线程停在哪儿），关掉它——等着它的跟着断，别的接着查 */
  async stuck(what, why) {
    ok(false, what, [why, await this.state()]);
    if (this.dead) return;
    const f = at('stacks.txt');
    if (MAC && (await sh('sample', [`${this.p.pid}`, '1', '-mayDie', '-file', f])).code === 0) console.log(fs.readFileSync(f, 'utf8').split('Call graph:')[1]?.split('Total number in stack')[0].split('\n').slice(0, 500).map(l => l.slice(0, 170)).join('\n'));
    this.p.kill('SIGKILL');
  }
  end() { this.p.stdin.end(); }
}
/** 一部片一步一步地走：step('做什么') 说一声到哪儿了，每一步都有时限（秒）。过了、断了，说得出是哪一步 */
async function steps(app, title, f) {
  let now, timer, late;
  const over = new Promise((_, no) => { late = no; });
  const step = (name, seconds = 90) => { now = name; clearTimeout(timer); if (seconds) timer = setTimeout(() => late(`${seconds} 秒还没完`), seconds * 1000); };
  step('打开');
  try { return await Promise.race([f(step), over]); } catch (e) { await app.stuck(`${title}：卡在「${now}」`, String(e)); } finally { clearTimeout(timer); }
}
/** 一部分半路断了：说是哪一部分、几个程序手上有什么，别的部分接着查 */
async function part(f) {
  try { await f(); } catch (e) { ok(false, `${f.name}：半路断了`, [String(e?.stack ?? e).split('\n').slice(0, 3).join(' '), ...await Promise.all([...App.all].map(a => a.state()))]); }
}

/** 读小程序给的：一分钟没读完就是卡住了，别拿半截去比 */
const read = async (c, a) => { const r = await sh(c, a); if (r.code === 'SIGTERM') throw new Error(`${c} 一分钟没读完`); return r; };
/** 每条轨道一包一包的内容：原文件的和放出来的该一样 */
async function packets(url) {
  const r = await read('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-i', url, '-map', '0:v', '-map', '0:a', '-c', 'copy', '-f', 'framehash', '-hash', 'md5', '-']);
  const by = new Map();
  for (const l of r.out.split('\n')) { if (!l || l[0] === '#') continue; const c = l.split(',').map(s => s.trim()); by.set(c[0], [...(by.get(c[0]) || []), c[5]]); }
  return { tracks: [...by.values()].map(t => t.join()), n: [...by.values()].map(t => t.length), err: r.err.replace(/^.*(Can't support the subtitle|webvtt).*$/gm, '').trim() };
}
/** 一个请求最多等一分钟，没答完说是哪一个（fetch 自己要等五分钟，还只说一句 fetch failed） */
const limit = () => AbortSignal.timeout(60_000);
const get = async (u, o) => {
  try {
    const r = await fetch(u, { signal: limit(), ...o }), b = Buffer.from(await r.arrayBuffer());
    return { code: r.status, type: r.headers.get('content-type'), b, text: b.toString() };
  } catch (e) { throw new Error(`${new URL(u).pathname} ${e.name === 'TimeoutError' ? '一分钟没答完' : `断了：${e.cause?.message ?? e.message}`}`); }
};
const clock = s => { const [h, m, x] = s.split(':'); return h * 3600 + m * 60 + +x; };
/** 一份 HLS 字幕列表里的全部对白：[起, 止, 文字]，跨段的合成一条 */
async function cues(list) {
  const l = (await get(list)).text, seen = new Map();
  let map;
  for (const s of l.split('\n').filter(x => x && x[0] !== '#')) {
    const t = (await get(new URL(s, list))).text;
    map ??= /MPEGTS:(\d+)/.exec(t)?.[1];
    for (const b of t.split('\n\n').slice(1)) { const [time, ...text] = b.trim().split('\n'), m = /([\d:.]+) --> ([\d:.]+)/.exec(time); if (m) seen.set(m[1] + text, [clock(m[1]), clock(m[2]), text.join('\n')]); }
  }
  return { cues: [...seen.values()].sort((a, b) => a[0] - b[0]), clock: +map };
}
const media_ = t => [...t.matchAll(/^#EXT-X-MEDIA:TYPE=SUBTITLES.*$/gm)].map(([l]) => Object.fromEntries([...l.matchAll(/([A-Z-]+)=(?:"([^"]*)"|([^,]*))/g)].map(m => [m[1], m[2] ?? m[3]])));

await Promise.all([build(), media()]);
const original = { mkv: await packets(at('film.mkv')), mp4: await packets(at('film.mp4')) };
const FILES = {
  '电影/沙丘 (2021)/沙丘.2021.1080p.BluRay.x264.mkv': at('film.mkv'), '电影/沙丘 (2021)/沙丘.2021.1080p.BluRay.x264.srt': at('gbk.srt'),
  '电影/Arrival (2016)/Arrival 2016 #1080p 100% [x265] a+b.mp4': at('film.mp4'), '电影/Arrival (2016)/Arrival 2016 #1080p 100% [x265] a+b.srt': at('zh.srt'),
  '电影/Arrival (2016)/Arrival 2016 #1080p 100% [x265] a+b.en.srt': at('en.srt'),
};

/** 连上、登录、收清单；回那两部的文件 */
async function enter(app, dav, title) {
  const f = await app.ask('find', { kind: 'webdav', address: dav.address.replace('http://', '') });
  ok(f.kind === 'webdav' && f.base === dav.address && f.exposed === false, `${title}：找得到，地址补全`, f);
  if (dav.auth !== 'none') {
    const from = dav.log.length, bad = await app.ask('signin', { user: dav.user, password: 'wrong' });
    ok(bad.error === 'sign-in', `${title}：密码不对说得清`, bad);
    // OpenList 错五次就锁五分钟：一次登录最多答错一回
    ok(dav.log.slice(from).filter(e => e.auth && e.code === 401).length <= 1, `${title}：密码不对只试一回`, dav.log.slice(from));
  }
  const s = await app.ask('signin', { user: dav.user, password: dav.pass });
  ok(!s.error && s.token === false, `${title}：登录得上`, s);
  const c = (await app.ask('catalog')).catalog, by = t => c?.movies.find(m => m.title === t);
  ok(c?.movies.length === 2 && by('沙丘')?.year === 2021 && by('Arrival')?.year === 2016, `${title}：清单对`, c?.movies);
  return { mkv: by('沙丘')?.files[0], mp4: by('Arrival')?.files[0] };
}
/** 打开、整部放一遍：和原文件一包不差 */
async function plays(app, dav, file, kind, title) {
  const o = await app.ask('open', { file });
  ok(!o.error && o.how === (kind === 'mkv' ? 'remux' : 'file'), `${title}：打得开`, o);
  if (o.error) return o;
  const p = await packets(o.url), want = original[kind];
  ok(p.tracks.length === want.tracks.length && want.tracks.every(t => p.tracks.includes(t)) && !p.err, `${title}：放出来和原文件一包不差`, { want: want.n, got: p.n, err: p.err.slice(0, 300) });
  return o;
}
/** 只在 Mac 上：系统的播放器放一遍，一个一个来。subs：语言 → 该说的话；audio：有哪几种语言的音轨（空的 = 没写） */
let turn = Promise.resolve();
const NAMES = { zh: '中文', 'zh-Hans': '简体中文', en: '英语', ja: '日语', fr: '法语', und: '未知语言' };
async function watch(app, url, title, { audio = [''], subs = {}, size = '960,540' } = {}) {
  if (!MAC) return;
  const [one, two = one] = Object.keys(subs);
  const steps = [{ play: 5, subtitle: one }, { seek: 20, play: 4.5, audio: audio[1] }, { seek: 8.3, play: 4.5, subtitle: two }];
  const mine = turn.then(() => app.ask('screen', { url, steps }, 150_000));
  turn = mine.catch(() => {});
  const r = await mine, t = `AVPlayer ${title}`;
  if (r.error === 'no answer') return app.stuck(`${t}：放完`, '150 秒没答');
  if (process.env.EXTERNAL_LOUD) console.log(t, JSON.stringify(r), /m3u8/.test(url) ? (await get(url)).text.match(/^#EXT-X-MEDIA.*$/gm)?.join('\n') : '');
  ok(r.ready && !r.error, `${t}：肯放`, r);
  if (!r.ready) return;
  ok(Math.abs(r.duration - 36) < 0.3 && r.size?.join() === size, `${t}：时长、画面大小对`, [r.duration, r.size]);
  ok(!r.errors.length, `${t}：一条错误都没记`, r.errors);
  ok(r.audible.length === audio.length && audio.every(l => r.audible.some(a => a.lang.startsWith(l) && a.playable)), `${t}：音轨都在，都放得了`, r.audible);
  // MP4 里每条字幕，系统都另列一条「只出强制字幕」的，App 不列它
  const legible = r.legible.filter(a => !a.forced);
  ok(legible.length === Object.keys(subs).length && Object.keys(subs).every(l => legible.some(a => a.lang.startsWith(l))), `${t}：字幕都在`, r.legible);
  ok([...r.audible, ...legible].every(a => !a.lang || a.name === NAMES[a.lang]), `${t}：轨道的名字`, [...r.audible, ...legible].map(a => [a.lang, a.name]));
  for (const [i, s] of r.steps.entries()) {
    const n = `${t}：第 ${i + 1} 步`, lines = subs[i < 2 ? one : two];
    ok(s.to - s.from >= steps[i].play - 0.1 && Math.abs(s.from - (steps[i].seek ?? 0)) < 0.3, `${n}，从该在的地方放起`, s);
    ok(s.different > 30 && s.spread > 50, `${n}，画面在动`, { ...s, said: undefined });
    if (lines) {
      const all = s.said.map(([at, x]) => [at, x.trim()]);
      ok(all.length && all.every(([at, x]) => lines.some(([a, b, y]) => x === y && at > a - 0.3 && at < b + 0.3))
        && lines.filter(([a, b]) => a > s.from + 0.4 && b < s.to - 0.4).every(l => all.some(([, x]) => x === l[2])), `${n}，字幕到点就出`, { from: s.from, to: s.to, said: s.said });
    }
  }
}
const OWN = LINES.map(([a, b], i) => [a, b, `Line number ${i + 1}`]), THERE = LINES.map(([a, b], i) => [a, b, `This is what they said there & then, number ${i + 1}`]);
const near = (got, want) => got.length === want.length && got.every((c, i) => Math.abs(c[0] - want[i][0]) < 0.03 && Math.abs(c[1] - want[i][1]) < 0.03 && c[2] === want[i][2]);

// ── Basic：明文的 http 上先不带口令问；两种文件；字幕；拖动 ──────
async function basic() {
  const app = new App(), dav = await new Dav(FILES).listen(), t = 'Basic';
  const f = await enter(app, dav, t);
  ok(dav.log[0].auth === undefined, `${t}：头一次不带口令`, dav.log[0]);
  const o = await plays(app, dav, f.mkv, 'mkv', `${t} MKV`);
  const master = (await get(o.url)).text, subs = media_(master);
  ok(!master.includes('沙丘') && !master.includes(dav.origin), 'MKV：列表里没有文件名、没有服务器地址', master);
  ok(subs.map(s => s.LANGUAGE).join() === 'en,zh-Hans' && subs.map(s => s.DEFAULT).join() === 'NO,YES' && subs[1].NAME === '简体中文', 'MKV：自带的在前，旁边的 GBK 字幕认出是简体、默认打开', subs);
  const [own, side] = await Promise.all(subs.map(s => cues(new URL(s.URI, o.url).href)));
  ok(near(side.cues, LINES), 'MKV：外挂字幕一句不差', side.cues);
  ok(near(own.cues, OWN), 'MKV：自带字幕一句不差', own.cues);
  await seeking(o.url);
  await watch(app, o.url, 'MKV', { audio: ['zh', 'en'], subs: { zh: LINES, en: OWN } });
  const m = await plays(app, dav, f.mp4, 'mp4', `${t} MP4`);
  const probe = JSON.parse((await sh('ffprobe', ['-v', 'error', '-show_streams', '-of', 'json', m.url])).out || '{}').streams || [];
  ok(probe[0]?.codec_tag_string === 'hvc1' && probe.slice(2).map(s => `${s.codec_tag_string} ${s.tags.language} ${s.disposition.default}`).join() === 'tx3g eng 0,tx3g zho 1', 'MP4：hev1 改成 hvc1，两条外挂字幕成了轨道，中文的默认', probe.map(s => [s.codec_tag_string, s.tags, s.disposition?.default]));
  const said = (await sh('ffmpeg', ['-v', 'error', '-i', m.url, '-map', '0:s:1', '-f', 'webvtt', '-'])).out;
  ok(LINES.every(l => said.includes(l[2])), 'MP4：字幕的内容对', said.slice(0, 300));
  const tail = await get(m.url, { headers: { Range: 'bytes=-100' } });
  ok(tail.code === 206 && tail.type === 'video/mp4' && tail.b.length === 100, 'MP4：能只要末尾一截', [tail.code, tail.type, tail.b.length]);
  await watch(app, m.url, 'MP4', { subs: { zh: LINES, en: THERE } });
  // 关掉以后一条连接都不留
  const b1 = await app.ask('close', { token: o.token }), b2 = await app.ask('close', { token: m.token });
  await new Promise(r => setTimeout(r, 300));
  ok(b2.busy === 0 && dav.open.size === 0, '关掉以后不再从服务器读', [b1.busy, b2.busy, dav.open.size]);
  dav.gone.add('电影/沙丘 (2021)/沙丘.2021.1080p.BluRay.x264.mkv');
  ok((await app.ask('open', { file: f.mkv })).error === 'not found', '文件没了说得清');
  app.end(); dav.close();
}

/** 拖来拖去：乱着要、要一半就断、好几样同时要，内容都和一段段顺着要的一样 */
async function seeking(url) {
  const list = async n => (await get(new URL(n, url))).text.split('\n').filter(l => l && l[0] !== '#');
  const names = [...await list('v.m3u8'), ...await list('a1.m3u8')], first = {};
  for (const n of names) first[n] = (await get(new URL(n, url))).b;
  ok(names.length > 8 && Object.values(first).every(b => b.length > 1000), 'MKV：每一段都有内容', names.map(n => first[n].length));
  let seed = 7;
  const any = n => { seed = (seed * 48271) % 2147483647; return seed % n; };
  const wrong = [];
  await Promise.all(Array.from({ length: 4 }, async () => {
    for (let i = 0; i < 14; i++) {
      const n = names[any(names.length)], u = new URL(n, url);
      if (any(3) === 0) {
        const c = new AbortController(), r = await fetch(u, { signal: AbortSignal.any([c.signal, limit()]) }).catch(() => null);
        await r?.body?.getReader().read().catch(() => {});
        c.abort();
      } else { const r = await get(u); if (r.code !== 200 || !r.b.equals(first[n])) wrong.push([n, r.code, r.b.length, first[n].length]); }
    }
  }));
  ok(!wrong.length, 'MKV：拖来拖去，内容不变', wrong);
}

// ── Digest：题目用几次就换；密码从不原样发出去 ───────────────────
async function digest() {
  await Promise.all(['MD5', 'SHA-256'].map(async alg => {
    const app = new App(), dav = await new Dav(FILES, { auth: 'digest', alg, user: 'cuven' }).listen(), t = `Digest ${alg}`;
    const f = await enter(app, dav, t);
    await plays(app, dav, f.mp4, 'mp4', t);
    if (alg === 'MD5') await plays(app, dav, f.mkv, 'mkv', t);
    ok(!dav.log.some(e => e.auth === 'Basic'), `${t}：密码从不原样发出去`);
    app.end(); dav.close();
  }));
}

// ── 跳到网盘直链：口令不跟过去；直链用几次就作废，要回来重新拿 ──
async function redirect() {
  // 文件头留着不再去要以后，总共要的次数少了：直链用两次就作废，才真的碰得上
  const app = new App(), dav = await new Dav(FILES, { cdn: true, uses: 2 }).listen(), t = '网盘直链';
  const f = await enter(app, dav, t);
  const o = await plays(app, dav, f.mkv, 'mkv', t);
  await plays(app, dav, f.mp4, 'mp4', t);
  await watch(app, o.url, t, { audio: ['zh', 'en'], subs: { zh: LINES, en: OWN } });
  const far = dav.log.filter(e => e.side === 'cdn');
  ok(far.length > 4 && !far.some(e => e.auth || e.cookie), `${t}：口令、Cookie 不带给别的主机`, far.slice(0, 3));
  ok(far.some(e => e.code === 403), `${t}：直链真的作废过`);
  app.end(); dav.close();
}

// ── 读文件时直链被拒、限流、一次只给一小截 ─────────────────
async function refused() {
  const app = new App(), film = fs.readFileSync(at('film.mkv')), log = [];
  /** 一台服务器：how(第几次, 请求) 回 [状态, 头]，不回的照 Range 给；most：一次最多给多少 */
  const host = async (side, how, most = Infinity) => {
    let n = 0;
    const s = http.createServer((q, r) => {
      const [code, head] = how(++n, q) ?? [], e = { side, url: q.url, code: code ?? 206, at: Date.now() };
      log.push(e);
      if (code) { r.writeHead(code, head); return r.end('no'); }
      const [, a, b] = /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? 'bytes=0-'), from = +a, to = Math.min(b ? +b + 1 : film.length, film.length, from + most);
      r.writeHead(206, { 'content-range': `bytes ${from}-${to - 1}/${film.length}`, 'content-length': to - from, 'content-type': 'video/x-matroska' });
      r.end(film.subarray(from, to));
    });
    await new Promise(r => s.listen(0, '127.0.0.1', r));
    s.url = `http://127.0.0.1:${s.address().port}`;
    return s;
  };
  const all = [], start = async (...a) => { const s = await host(...a); all.push(s); return s; };
  const open = async (url, more = {}) => { const from = log.length, t = Date.now(), o = await app.ask('raw', { url: `${url}/film.mkv`, ...more }); return { o, ms: Date.now() - t, asks: log.slice(from) }; };
  const codes = a => a.map(e => e.side + e.code).join();

  for (const bad of [401, 403, 404, 410]) {
    const far = await start('远', n => n === 1 ? [bad] : null), own = await start('近', () => [302, { Location: `${far.url}/d` }]), r = await open(own.url);
    ok(r.o.how === 'remux' && codes(r.asks).startsWith(`近302,远${bad},近302,远206`), `直链头一次回 ${bad}：再要一次就好`, [r.o, codes(r.asks)]);
  }
  let far = await start('远', () => [403]), own = await start('近', () => [302, { Location: `${far.url}/d` }]), r = await open(own.url);
  ok(r.o.error === 'http 403' && r.asks.filter(e => e.side === '远').length === 3, '直链一直回 403：三次为止，不当成账户没权限', [r.o, codes(r.asks)]);
  own = await start('近', () => [403]); r = await open(own.url);
  ok(r.o.error === 'forbidden' && r.asks.length === 1, '自己的服务器说没权限：就是没权限', [r.o, codes(r.asks)]);
  for (const code of [429, 500, 502, 503]) {
    own = await start('近', n => n === 1 ? [code] : null); r = await open(own.url);
    ok(r.o.how === 'remux' && r.asks[1].at - r.asks[0].at > 900, `取文件头一次回 ${code}：歇一下再要`, [r.o, codes(r.asks)]);
  }
  own = await start('近', n => n === 1 ? [429, { 'Retry-After': '3' }] : null); r = await open(own.url);
  ok(r.o.how === 'remux' && r.asks[1].at - r.asks[0].at > 2900, '说了等 3 秒：等够', [r.o, r.ms]);
  own = await start('近', () => [429, { 'Retry-After': '60' }]); r = await open(own.url);
  ok(r.o.error === 'http 429' && r.asks.length === 1, '说了等一分钟：不等，先交差', [r.o, codes(r.asks)]);
  // 写在回应里的直链：作废了换新的。原来那个只问一遍
  const old = await start('旧', () => [403]), fresh = await start('新', () => null); r = await open(old.url, { base: own.url, renew: `${fresh.url}/film.mkv` });
  ok(r.o.how === 'remux' && r.asks.filter(e => e.side === '旧').length <= 1 + 2 && r.asks.some(e => e.side === '新'), '直链作废了，换服务器新给的', [r.o, codes(r.asks)]);
  // 一次最多给 256 KB：读完整部不白等。放着放着被限流的，照它说的等，不密集地试
  own = await start('近', () => null, 256 << 10); r = await open(own.url);
  const list = (await get(new URL((await get(r.o.url)).text.split('\n').find(l => l && l[0] !== '#'), r.o.url))).text.split('\n').filter(l => l && l[0] !== '#'), t = Date.now(), from = log.length;
  for (const s of list) ok((await get(new URL(s, r.o.url))).code === 200, '一次只给一小截：每一段都有');
  ok(log.length - from > 10 && Date.now() - t < (log.length - from) * 150, '一次只给一小截：接着要，不白等', [log.length - from, Date.now() - t]);
  let shut = false;
  own = await start('近', () => shut ? (shut = false, [429, { 'Retry-After': '2' }]) : null, 256 << 10); r = await open(own.url);
  const two = (await get(new URL((await get(r.o.url)).text.split('\n').find(l => l && l[0] !== '#'), r.o.url))).text.split('\n').filter(l => l && l[0] !== '#');
  shut = true;
  const n = log.length, seg = await get(new URL(two.at(-1), r.o.url)), no = log.slice(n).findIndex(e => e.code === 429);
  ok(seg.code === 200 && no >= 0 && log[n + no + 1].at - log[n + no].at > 1900, '放着时被限流：照它说的等', [seg.code, codes(log.slice(n))]);
  app.end(); for (const s of all) s.close();
}

// ── 每个回应传一截就断；不认 Range 的；不用登录的 ────────────────
async function rough() {
  const app = new App(), dav = await new Dav(FILES, { cut: 1_500_000 }).listen(), t = '老是断';
  const f = await enter(app, dav, t);
  await plays(app, dav, f.mkv, 'mkv', t);
  await plays(app, dav, f.mp4, 'mp4', t);
  app.end(); dav.close();
}
async function odd() {
  const app = new App(), dav = await new Dav(FILES, { ranges: false, auth: 'none', prefix: '' }).listen();
  const f = await enter(app, dav, '不用登录');
  ok((await app.ask('open', { file: f.mkv })).error === 'unsupported no ranges', '不认 Range 的说放不了');
  app.end(); dav.close();
}

// ── 登录的密码在 POST 的正文里：同一台服务器换个路径的跟着走，别的主机不给 ──
async function post() {
  const got = [], serve = async f => {
    const s = http.createServer((q, r) => { let b = ''; q.on('data', d => { b += d; }); q.on('end', () => f(q, r, b)); });
    await new Promise(r => s.listen(0, '127.0.0.1', r));
    return s;
  };
  const other = await serve((q, r, b) => { got.push([q.method, q.url, b]); r.end('{}'); });
  await Promise.all([`http://127.0.0.1:${other.address().port}/x`, '/new/login'].map(async to => {
    const s = await serve((q, r, b) => {
      const p = q.url.split('?')[0].toLowerCase();
      if (p === '/system/info/public') return r.end('{"ProductName":"Jellyfin Server","Version":"10.10.7","ServerName":"NAS","Id":"abc"}');
      if (p === '/users/authenticatebyname') { r.writeHead(307, { Location: to }); return r.end(); }
      if (p === '/new/login' && q.method === 'POST' && b.includes('p@ss')) return r.end('{"User":{"Id":"u1"},"AccessToken":"t1"}');
      r.writeHead(404); r.end();
    });
    const app = new App();
    await app.ask('find', { kind: 'jellyfin', address: `http://127.0.0.1:${s.address().port}` });
    const l = await app.ask('signin', { user: 'me', password: 'p@ss' });
    // Linux 的 URLSession 跟着跳时不带正文：这一条只在 Mac 上看
    if (to[0] === '/') { if (MAC) ok(l.token === true && l.userId === 'u1', '登录：同一台服务器换了路径，跟着走', l); }
    else ok(l.error === 'bad response' && !got.length, '登录：让跳到别的主机去的，密码不送过去', [l, got.map(g => g.slice(0, 2))]);
    app.end(); s.close();
  }));
  other.close();
}

// ── 服务器转码那条路：字幕的时间跟着画面 ─────────────────────────
async function relay() {
  const secret = 'tok-123', seen = [], lost = [], blank = [];
  const s = http.createServer((q, r) => {
    const u = new URL(q.url, 'http://x'), n = path.basename(u.pathname);
    seen.push({ url: q.url, token: q.headers['x-emby-token'], range: q.headers.range });
    if (n === 'master.m3u8') {
      const k = u.searchParams.get('k');
      return r.end(`#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="theirs",URI="theirs.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=5000000,CODECS="avc1.42c01f,ac-3",SUBTITLES="subs"\n${k}.m3u8?api_key=${secret}&k=${k}\n#EXT-X-STREAM-INF:BANDWIDTH=5000000\nsecond.m3u8\n`);
    }
    const f = at(n);
    if (!fs.existsSync(f)) { r.writeHead(404); return r.end(); }
    // Emby 有时就是不回：这一段头一次要，晾着
    if (n === 'fm3.mp4' && !lost.length) return lost.push(n);
    // 最后一段刚开始写：回一个空的
    if (n === 'ts8.ts' && blank.push(n) === 1) { r.writeHead(200, { 'Content-Length': 0 }); return r.end(); }
    // Jellyfin 认 Range
    const b = fs.readFileSync(f), [, from, to] = /^bytes=(\d+)-(\d*)$/.exec(q.headers.range ?? '') ?? [];
    if (from) r.writeHead(206, { 'Content-Range': `bytes ${from}-${to || b.length - 1}/${b.length}` });
    r.end(from ? b.subarray(+from, to ? +to + 1 : b.length) : b);
  });
  await new Promise(r => s.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${s.address().port}`, app = new App();
  await Promise.all([['ts', 900_000], ['fm', 0]].map(async ([k, want]) => {
    const o = await app.ask('raw', { transcode: `${base}/videos/7/master.m3u8?k=${k}&ApiKey=${secret}`, headers: { 'X-Emby-Token': secret, 'X-Emby-Authorization': 'x' }, duration: 36, subtitles: [{ url: `${base}/en.srt`, ext: 'srt', lang: 'en' }, { url: `${base}/gbk.srt`, ext: 'srt' }] });
    ok(!o.error && o.how === 'server', `转码 ${k}：打得开`, o);
    if (o.error) return;
    const m = (await get(o.url)).text, subs = media_(m);
    ok(!m.includes(secret) && !m.includes('second') && !m.includes('theirs'), `转码 ${k}：令牌不进列表，只留第一档，字幕换成我们的`, m);
    ok(subs.map(x => `${x.LANGUAGE} ${x.DEFAULT}`).join() === 'en NO,zh-Hans YES' && /SUBTITLES="sub"/.test(m) && !/SUBTITLES="subs"/.test(m), `转码 ${k}：字幕列对了`, m);
    const [p, c] = await Promise.all([packets(o.url), cues(new URL(subs[1].URI, o.url).href)]);
    ok(p.n.length === 2 && p.n[0] > 800 && !p.err, `转码 ${k}：放得完`, p.n.concat(p.err.slice(0, 200)));
    ok(near(c.cues, LINES) && Math.abs(c.clock - want) <= 9000, `转码 ${k}：字幕一句不差，时间跟着画面`, [c.clock, c.cues.slice(0, 2)]);
    await watch(app, o.url, `转码 ${k}`, { subs: { zh: LINES, en: THERE } });
    // 隔空播放时局域网里也连得上：拿到令牌的不能借用户的登录去问别的
    ok((await get(new URL('h/Users/Me', o.url))).code === 404 && !seen.some(e => /Users/.test(e.url)), `转码 ${k}：列表里没写过的地址不转`);
  }));
  // 在线字幕：一样列进来。没有文件可读，按编号、片长找
  const net = await new Finder({ late: 1, subs: [MAIN], texts: { '': vttOf(NET) } }).listen();
  const o = await app.ask('raw', { transcode: `${base}/videos/7/master.m3u8?k=ts&ApiKey=${secret}`, headers: { 'X-Emby-Token': secret }, duration: 36, subtitles: [{ url: `${base}/en.srt`, ext: 'srt', lang: 'en' }], online: { url: net.url, tmdb: 5, name: 'a.WEB-DL.mkv' } });
  const l = media_((await get(o.url)).text), c = await cues(new URL(l[0].URI, o.url).href);
  ok(l.map(x => `${x.LANGUAGE} ${x.NAME} ${x.DEFAULT}`).join() === 'zh-Hans 简体中文-(智能) YES,en 英语（备用） NO,mul 简体中文 + English NO' && near(c.cues, NET) && Math.abs(c.clock - 900_000) <= 9000, '转码：在线字幕也列、时间跟着画面', [l, c.clock, c.cues.slice(0, 2)]);
  const both = await cues(new URL(l[2].URI, o.url).href);
  ok(both.cues.length === NET.length && both.cues.every((x, i) => Math.abs(x[0] - NET[i][0]) < 0.01 && x[2].startsWith(NET[i][2])) && both.cues.filter(x => /\nThis is what they said/.test(x[2])).length > 12 && Math.abs(both.clock - 900_000) <= 9000, '转码：两种语言并成的那条', [both.clock, both.cues.slice(0, 3)]);
  ok(JSON.stringify(net.lists[0].q) === JSON.stringify({ kind: 'movie', id: '5', dur: '36', rel: 'web' }) && net.gets.length === 2, '转码：按编号、片长找', net.log.map(e => e.q));
  net.close();
  ok(seen.every(e => e.token === secret), '转码：令牌放在请求头里', seen.filter(e => e.token !== secret).slice(0, 3));
  ok(!seen.some(e => /\/fm\S*\.mp4/.test(e.url) && e.range), '转码 fm：要改时间的都整份要', seen.filter(e => e.range).slice(0, 5));
  ok(lost.length === 1, '转码：有一段头一次没有回应，再要一次', lost);
  ok(blank.length > 1, '转码：最后一段头一次是空的，等一下再要', blank);
  if (process.env.EXTERNAL_LOUD) console.log('转码：服务器收到', seen.length, '次请求，只要一截的', JSON.stringify(seen.filter(e => e.range).map(e => [path.basename(e.url.split('?')[0]), e.range])));
  app.end(); s.closeAllConnections(); s.close();
}

// ── MP4 的文件头：看过一遍就留着，播放器来要、再打开时都不再去要 ──
async function heads() {
  const app = new App(), log = [], files = {}, md5 = b => crypto.createHash('md5').update(b).digest('hex'), whole = async u => md5((await get(u)).b);
  const span = async (u, range) => { const r = await fetch(u, { signal: limit(), headers: { range } }); return { b: Buffer.from(await r.arrayBuffer()), size: +r.headers.get('content-range').split('/')[1] }; };
  const s = http.createServer((q, r) => {
    const f = files[path.basename(q.url)], n = f.length, m = /bytes=(\d+)-(\d*)/.exec(q.headers.range || ''), a = m ? +m[1] : 0, b = m && m[2] ? Math.min(+m[2], n - 1) : n - 1;
    const e = { a, sent: 0 }; log.push(e);
    r.writeHead(m ? 206 : 200, { 'accept-ranges': 'bytes', 'content-length': b - a + 1, ...(m && { 'content-range': `bytes ${a}-${b}/${n}` }) });
    r.end(f.subarray(a, b + 1)); e.sent = b - a + 1;
  });
  await new Promise(r => s.listen(0, '127.0.0.1', r));
  // moov 在前、在后；要修（hev1）、不用修；moov 比开头那一截（64 KB、512 KB）大的
  const film = fs.readFileSync(at('film.mp4')), box = (t, n) => { const b = Buffer.alloc(n); b.writeUInt32BE(n); b.write(t, 4); return b; };
  const top = []; for (let o = 0; o < film.length;) { const n = film.readUInt32BE(o); top.push({ t: film.toString('latin1', o + 4, o + 8), at: o, n }); o += n; }
  const moov = top.find(x => x.t === 'moov'), own = film.subarray(moov.at, moov.at + moov.n), fine = Buffer.from(own); fine.write('hvc1', fine.indexOf('hev1'), 'latin1');
  // 把 moov 撑大：末尾垫一个 free 盒子
  const fat = Buffer.concat([own, box('free', 700_000)]); fat.writeUInt32BE(fat.length);
  const swap = m => Buffer.concat([film.subarray(0, moov.at), m, film.subarray(moov.at + moov.n)]);
  Object.assign(files, { 'tail.mp4': film, 'fine.mp4': swap(fine), 'fat.mp4': swap(fat) });
  await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-i', at('film.mp4'), '-c', 'copy', '-movflags', '+faststart', at('front.mp4')]);
  files['front.mp4'] = fs.readFileSync(at('front.mp4'));
  for (const n of Object.keys(files)) {
    const url = `http://127.0.0.1:${s.address().port}/${n}`, size = files[n].length;
    const plain = await app.ask('raw', { url }), want = await whole(plain.url);
    let o = await app.ask('raw', { url, size, notes: true });
    const seen = (await get(plain.url)).b, m = seen.indexOf('moov') - 4, e = m + seen.readUInt32BE(m);
    // 播放器开头这么问：前两个字节（看多大），再要 moov
    log.length = 0;
    const two = await span(o.url, 'bytes=0-1'), back = await span(o.url, `bytes=${m}-${e - 1}`);
    ok(two.size === seen.length && back.b.equals(seen.subarray(m, e)) && log.length === 0, `${n}：播放器来要文件头，从手上给`, log);
    ok(await whole(o.url) === want, `${n}：整份一个字节不差`);
    log.length = 0;
    o = await app.ask('raw', { url, size, notes: true });
    ok(o.how && log.length === 0, `${n}：再打开，一个请求都不发`, [o, log]);
    ok(await whole(o.url) === want, `${n}：再打开也一个字节不差`);
    // 服务器没说多大的：读一次开头，知道多大以后还是用存着的
    log.length = 0;
    await app.ask('raw', { url, notes: true });
    ok(log.length === 1, `${n}：不知道多大的只问开头一次`, log);
  }
  // 服务器还没扫到、文件其实换过了：真去读时认得出来，丢掉记着的，再打开照新的放
  const url = `http://127.0.0.1:${s.address().port}/fine.mp4`, size = files['fine.mp4'].length;
  files['fine.mp4'] = Buffer.concat([files['front.mp4'], box('free', 4096)]);
  let o = await app.ask('raw', { url, size, notes: true });
  await get(o.url).catch(() => {});
  o = await app.ask('raw', { url, size, notes: true });
  const now = await app.ask('raw', { url });
  ok(o.how && await whole(o.url) === await whole(now.url), '文件换过了：再打开照新的放', o);
  s.close(); s.closeAllConnections?.();
}

// ── 字幕、音轨、章节、m3u8（取不到的字幕只问一次、忙的隔一会儿再来、.sup、换音轨、转发 .strm 指到的列表） ──
async function tracks() {
  const app = new App(), hits = [], busy = new Set(), delay = { 'slow.srt': 1500 };
  let most = 0, now = 0;
  const vtt = fs.readFileSync(at('en.srt')), key = crypto.randomBytes(16), iv = Buffer.alloc(16);
  const s = http.createServer(async (q, r) => {
    const u = new URL(q.url, 'http://x'), n = path.basename(u.pathname);
    hits.push({ n, t: Date.now(), q: q.url, h: q.headers, host: 'a' });
    const say = (c, b = '', h = {}) => { r.writeHead(c, h); r.end(b); };
    if (/^(gone|deny|empty|busy|wait|slow|ok|m\d+)\b/.test(n)) {
      if (busy.has(n)) ok(false, '一条字幕同时来了两个请求', n);
      busy.add(n); most = Math.max(most, ++now);
      await new Promise(f => setTimeout(f, delay[n] ?? 60));
      busy.delete(n); now--;
      if (n === 'gone.srt') return say(404);
      if (n === 'deny.srt') return say(403);
      if (n === 'empty.srt') return say(200);
      if (n === 'busy.srt') return say(503);
      if (n === 'wait.srt' && hits.filter(h => h.n === n).length === 1) return say(429, '', { 'Retry-After': '2' });
      return say(200, vtt);
    }
    if (n === 'master.m3u8') return say(200, '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=5000000,CODECS="avc1.42c01f,ac-3"\nfm.m3u8\n');
    // .strm 指到的：主列表两档，地址是相对的、要带签名；分段在别的主机上，加了密；密钥又是一个相对地址
    if (n === 'live') return say(200, `#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nlow/list?sign=1&api_key=theirs\n#EXT-X-STREAM-INF:BANDWIDTH=5000000\n../list?sign=1&api_key=theirs\n`);
    if (n === 'list') return u.searchParams.get('api_key') === 'theirs' ? say(200, fs.readFileSync(at('ts.m3u8'), 'utf8').replace(/^#EXTINF/m, `#EXT-X-KEY:METHOD=AES-128,URI="key.bin?k=1",IV=0x${iv.toString('hex')}\n$&`)
      .replace(/^(ts\d+)\.ts$/gm, `http://localhost:${far.address().port}/cdn/$1.ts?t=9`)) : say(403);
    if (n === 'plain.m3u8') return say(200, fs.readFileSync(at('ts.m3u8')));
    if (n === 'key.bin') return say(200, key);
    const f = at(n);
    return fs.existsSync(f) ? say(200, fs.readFileSync(f)) : say(404);
  });
  const far = http.createServer((q, r) => {
    const n = path.basename(new URL(q.url, 'http://x').pathname);
    hits.push({ n, h: q.headers, q: q.url, host: 'b' });
    const c = crypto.createCipheriv('aes-128-cbc', key, iv);
    r.end(Buffer.concat([c.update(fs.readFileSync(at(n))), c.final()]));
  });
  await Promise.all([s, far].map(x => new Promise(r => x.listen(0, '127.0.0.1', r))));
  const base = `http://127.0.0.1:${s.address().port}`, many = n => hits.filter(h => h.n === n).length, sleep = ms => new Promise(r => setTimeout(r, ms));
  const sub = (n, lang = 'en') => ({ url: `${base}/${n}`, ext: n.split('.').pop(), lang }), dav = await new Dav({ 'a.mkv': at('film.mkv'), 'a.mp4': at('film.mp4') }, { auth: 'none' }).listen();
  const list = async u => { const l = (await get(u)).text.split('\n').filter(x => x && x[0] !== '#'); return l.map(x => new URL(x, u).href); };
  const said = async u => (await get(u)).text.includes('This is what they said');

  // 本机换封装的、转发转码的：同一套
  for (const [title, from] of [['换封装', { url: dav.address + '/a.mkv' }], ['转码', { transcode: base + '/master.m3u8' }]]) {
    hits.length = 0;
    const tag = `?${title.length}`, o = await app.ask('raw', { ...from, duration: 36, pauses: [0.3, 0.4, 0.5], subtitles: ['gone.srt', 'deny.srt', 'empty.srt', 'busy.srt', 'wait.srt', 'ok.srt'].map(n => ({ ...sub(n), url: `${base}/${n}${tag}` })) });
    const m = media_((await get(o.url)).text).filter(x => /^x/.test(x.URI)), url = m.map(x => new URL(x.URI, o.url).href);
    if (title === '转码') await get((await list((await list(o.url))[0]))[0]);
    ok(m.length === 6, `${title}：六条都列`, m);
    const segs = await Promise.all(url.map(list));
    // 播放器一段接一段地来要，默认的那条已经先取着了
    for (const i of [0, 1, 2]) for (let k = 0; k < 6; k++) await get(segs[i][k % segs[i].length]);
    ok(['gone.srt', 'deny.srt', 'empty.srt'].every(n => many(n) === 1), `${title}：没有的、不给的、空的，只问一次`, [many('gone.srt'), many('deny.srt'), many('empty.srt')]);
    for (let k = 0; k < 14; k++) { await get(segs[3][0]); await sleep(150); }
    const b = hits.filter(h => h.n === 'busy.srt').map(h => h.t), gap = b.slice(1).map((t, i) => t - b[i]);
    ok(b.length === 4 && gap[0] >= 300 && gap[1] >= 400 && gap[2] >= 500, `${title}：服务器忙，最多再要三次，一次比一次隔得久`, gap);
    await get(segs[4][0]); await sleep(1200);
    ok(!(await said(segs[4][0])) && many('wait.srt') === 1, `${title}：限流时照它说的等`, many('wait.srt'));
    await sleep(1000);
    ok(await said(segs[4][0]) && many('wait.srt') === 2, `${title}：到时候再要就有了`, many('wait.srt'));
    ok((await Promise.all([0, 0, 0].map(() => said(segs[5][0])))).every(Boolean) && many('ok.srt') === 1, `${title}：几段一起来要，只取一次`, many('ok.srt'));
  }

  // MP4：默认的先取，一次两条，最多等四秒；没赶上的后面接着取，再打开就有
  hits.length = 0; most = 0;
  for (let i = 0; i < 9; i++) delay[`m${i}.srt`] = 1300;
  let t0 = Date.now(), o = await app.ask('raw', { url: dav.address + '/a.mp4', subtitles: [...Array(8).keys()].map(i => sub(`m${i}.srt`, ['fr', 'en', 'zh-Hant', 'de', 'zh-Hans', 'it', 'es', 'ja'][i])) });
  const spent = Date.now() - t0, probe = async u => JSON.parse((await sh('ffprobe', ['-v', 'error', '-show_streams', '-of', 'json', u])).out).streams.filter(x => x.codec_type === 'subtitle').length;
  // 头两条是一起发的，谁先到不一定
  ok(hits.slice(0, 2).map(h => h.n).sort().join() === 'm2.srt,m4.srt' && hits.slice(2, 4).map(h => h.n).join() === 'm1.srt,m0.srt' && most === 2, 'MP4：默认的先取，再繁体、英文，一次两条', [hits.map(h => h.n), most]);
  const first = await probe(o.url);
  ok(spent < 5500 && first >= 4 && first < 8, 'MP4：最多等四秒', [spent, first]);
  await sleep(2500);
  o = await app.ask('raw', { url: dav.address + '/a.mp4', subtitles: [...Array(8).keys()].map(i => sub(`m${i}.srt`, ['fr', 'en', 'zh-Hant', 'de', 'zh-Hans', 'it', 'es', 'ja'][i])) });
  ok(await probe(o.url) === 8 && hits.length === 8, 'MP4：后面接着取，再打开就全了，不重复要', [await probe(o.url), hits.length]);
  hits.length = 0;
  o = await app.ask('raw', { url: dav.address + '/a.mp4', subtitles: ['busy.srt', 'gone.srt', 'ok.srt', 'm8.srt'].map((n, i) => ({ ...sub(n, ['zh-Hans', 'zh-Hant', 'en', 'fr'][i]), url: `${base}/${n}?mp4` })) });
  ok(!o.error && many('busy.srt') === 1 && hits.length <= 3, 'MP4：服务器忙就不再往下要，也不重试', hits.map(h => h.n));

  // 图形字幕的外挂：要哪一段认哪一段
  if (VX) {
    hits.length = 0;
    for (const from of [{ url: dav.address + '/a.mkv' }, { transcode: base + '/master.m3u8' }]) {
      o = await app.ask('raw', { ...from, duration: 36, subtitles: [{ url: `${base}/own.sup?${from.url ? 1 : 2}`, ext: 'sup', lang: 'zh-Hans' }] });
      const m = media_((await get(o.url)).text).filter(x => /^x/.test(x.URI));
      ok(m.length === 1 && !hits.some(h => h.n === 'own.sup' && h.q.endsWith(from.url ? '1' : '2')), '.sup：列出来，没人选就不取', m);
      if (from.transcode) await get((await list((await list(o.url))[0]))[0]);
      const c = await cues(new URL(m[0].URI, o.url).href), want = SCREENS.map(([a, b]) => [a, b]);
      ok(want.every(([a, b]) => c.cues.some(x => Math.abs(x[0] - a) < 0.05 && Math.abs(x[1] - b) < 0.05 && (MAC || /zh-Hans/.test(x[2])))), '.sup：每一屏都认出来，时间对', c.cues);
    }
    ok(many('own.sup') === 2, '.sup：整份只取一次', many('own.sup'));
  }

  // 章节
  const chapters = [{ start: 0, name: 'One "x"' }, { start: 3, kind: 'introStart' }, { start: 12.5 }, { start: 30, name: '尾声' }];
  for (const from of [{ url: dav.address + '/a.mkv' }, { transcode: base + '/master.m3u8' }, { url: base + '/plain.m3u8', list: true }]) {
    o = await app.ask('raw', { ...from, duration: 36, chapters });
    const l = /^#EXT-X-SESSION-DATA:DATA-ID="com\.apple\.hls\.chapters",URI="([^"]+)"$/m.exec((await get(o.url)).text), j = l && await get(new URL(l[1], o.url));
    const c = j && JSON.parse(j.text);
    ok(j?.type === 'application/json' && c.length === 3 && c.map(x => x['start-time']).join() === '0,12.5,30' && Math.abs(c[2].duration - 6) < 0.2 && c[0].titles[0].title === 'One "x"' && c[1].titles[0].title === '第 2 章', '章节写进主列表，片头的标记不算', c);
  }

  // 转码：文件里的几条音轨都列上；选了别的，告诉外面，换一份从新的地址接上，取好的字幕不重新取
  hits.length = 0;
  const sounds = [{ index: 1, lang: 'en', name: 'TrueHD 7.1', channels: 8 }, { index: 2, lang: 'zh', channels: 6 }, { index: 4, lang: 'en', name: 'TrueHD 7.1', channels: 2 }];
  o = await app.ask('raw', { transcode: base + '/master.m3u8?AudioStreamIndex=2', duration: 36, sounds, subtitles: [{ ...sub('ok.srt'), url: base + '/ok.srt?sound' }] });
  const voices = async u => [...(await get(u)).text.matchAll(/^#EXT-X-MEDIA:TYPE=AUDIO.*$/gm)].map(([l]) => [/NAME="([^"]*)"/.exec(l)[1], /DEFAULT=(\w+)/.exec(l)[1], /URI="([^"]*)"/.exec(l)?.[1] ?? '-'].join(' '));
  ok((await voices(o.url)).join() === 'TrueHD 7.1 NO y1.m3u8,中文 · 5.1 YES -,TrueHD 7.1 (2) NO y4.m3u8' && /,AUDIO="aud"/.test((await get(o.url)).text), '几条音轨都列，正在放的那条在画面里', await voices(o.url));
  await get((await list((await list(o.url))[0]))[0]);
  const wait = get(new URL('y4.m3u8', o.url));
  await sleep(300);
  ok((await app.ask('picked')).picked.join() === '4', '选了别的：告诉外面是哪一条', await app.ask('picked'));
  const text = (await list(new URL('x0.m3u8', o.url).href))[0];
  ok(await said(text), '换之前字幕有');
  const next = await app.ask('choose', { token: o.token, transcode: base + '/master.m3u8?StartTimeTicks=100000000&AudioStreamIndex=4' });
  ok((await wait).code === 404 && (await voices(next.url)).map(v => v.split(' ').at(-2)).join() === 'NO,NO,YES', '换好了：正在放的是新的那条，旧的不再等', await voices(next.url));
  await get((await list((await list(next.url))[0]))[0]);
  ok(await said((await list(new URL('x0.m3u8', next.url).href))[0]) && many('ok.srt') === 1, '换了以后字幕还在，不重新取', many('ok.srt'));
  ok(hits.some(h => /StartTimeTicks=100000000/.test(h.q)), '从现在的位置转起');
  o = await app.ask('raw', { transcode: base + '/master.m3u8?AudioStreamIndex=2', duration: 36, sounds });
  await app.ask('drop', { token: o.token, sound: 4 });
  ok((await voices(o.url)).length === 2 && (await get(new URL('y4.m3u8', o.url))).code === 404, '服务器给不了的那条不再列');
  o = await app.ask('raw', { transcode: base + '/master.m3u8?AudioStreamIndex=1', duration: 36, sounds: sounds.slice(0, 1) });
  ok(!/TYPE=AUDIO/.test((await get(o.url)).text), '只有一条音轨的照原来的');

  // .strm 指到 m3u8 的：自适应、相对地址、别的主机、加密的都放得完；口令不跟到别的主机去
  hits.length = 0;
  o = await app.ask('raw', { url: base + '/p/live', list: true, duration: 36, headers: { Referer: 'https://ref.example/', Cookie: 'c=1' } });
  const master = (await get(o.url)).text, p = await packets(o.url);
  ok(o.how === 'list' && master.match(/STREAM-INF/g).length === 2 && !/https?:/.test(master), 'm3u8：几档都留着，都经本机', master);
  ok(p.n.length >= 2 && p.n[0] > 800 && !/40\d|Error|Invalid/.test(p.err), 'm3u8：加密的分段在别的主机上，也放得完', p.n.concat(p.err.slice(0, 300)));
  ok(hits.length > 8 && hits.every(h => h.h.referer === 'https://ref.example/') && hits.filter(h => h.host === 'a').every(h => h.h.cookie === 'c=1') && hits.filter(h => h.host === 'b').length > 5 && hits.filter(h => h.host === 'b').every(h => !h.h.cookie), 'm3u8：要的头都带，Cookie 不给别的主机', hits.slice(0, 3));
  ok((await get(new URL('o0/secret', o.url))).code === 404 && (await get(new URL('h/other', o.url))).code === 404, 'm3u8：没写过的地址不转');
  o = await app.ask('raw', { url: base + '/plain.m3u8', list: true, duration: 36, subtitles: [sub('zh.srt', 'zh-Hans')] });
  const l = media_((await get(o.url)).text), c = await (async () => { await packets(o.url); return cues(new URL(l[0].URI, o.url).href); })();
  ok(l.length === 1 && near(c.cues, LINES) && Math.abs(c.clock - 900_000) <= 9000, 'm3u8：只有一层列表的，外挂字幕照样有，时间跟着画面', [l, c.clock, c.cues.slice(0, 2)]);

  // 接着放的，主列表里写上从哪一秒起；别处的列表自己写了的照它的，不写第二行（写两行播放器整个不认）。
  // 转码的一段段地来：时间花在等它转出来的，是服务器转不过来；花在传的，是网慢。刚开始转那一下总要等，不算
  const calm = http.createServer(async (q, r) => {
    const u = new URL(q.url, 'http://x'), how = u.searchParams.get('how') ?? '', n = +/(\d)\.ts$/.exec(u.pathname)?.[1];
    if (u.pathname === '/master.m3u8') return r.end(`#EXTM3U\n${how === 'own' ? '#EXT-X-START:TIME-OFFSET=2\n' : ''}#EXT-X-STREAM-INF:BANDWIDTH=1000000\nv.m3u8?how=${how}\n`);
    if (u.pathname === '/v.m3u8') return r.end('#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n' + [0, 1, 2, 3].map(i => `#EXTINF:3,\n${i}.ts?how=${how}\n`).join('') + '#EXT-X-ENDLIST\n');
    if (how === 'server' || n === 0) await sleep(1300);
    r.writeHead(200, { 'content-type': 'video/mp2t', 'content-length': '4000' });
    for (let i = 0; i < 4; i++) { r.write(Buffer.alloc(1000)); if (how === 'net') await sleep(400); }
    r.end();
  });
  const from = await new Promise(r => calm.listen(0, '127.0.0.1', () => r(`http://127.0.0.1:${calm.address().port}`)));
  const begins = async (kind, how) => { const o = await app.ask('raw', { ...kind, duration: 36 }); return [...(await get(o.url + '?t=12.500')).text.matchAll(/^#EXT-X-START:TIME-OFFSET=(.*)$/gm)].map(x => x[1]).join(); };
  ok(await begins({ transcode: from + '/master.m3u8' }) === '12.500' && await begins({ url: from + '/master.m3u8', list: true }) === '12.500' && await begins({ url: from + '/master.m3u8?how=own', list: true }) === '2', '从哪一秒起：只写一行');
  const lates = await Promise.all(['server', 'net', 'fine'].map(async how => {
    const o = await app.ask('raw', { transcode: `${from}/master.m3u8?how=${how}`, duration: 12 }), l = await list((await list(o.url))[0]), out = [];
    for (const u of l) { await get(u); out.push((await app.ask('late', { token: o.token })).late); }
    return out.join();
  }));
  ok(lates.join('|') === 'false,false,true,true|false,false,false,false|false,false,false,false', '服务器转不过来，还是网慢', lates);

  app.end(); dav.close(); for (const x of [s, far, calm]) { x.closeAllConnections(); x.close(); }
}

// ── 本机转成 AC-3 的音轨：声音和原文件对得上，段和段接得严 ───────
const RATE = 48000;
const wave = async (u, map) => {
  const f = at(`${crypto.randomUUID()}.raw`), r = await sh('ffmpeg', ['-v', 'error', '-y', '-i', u, '-map', map, '-af', 'pan=mono|c0=c0', '-f', 'f32le', f]);
  const b = fs.existsSync(f) ? fs.readFileSync(f) : Buffer.alloc(0);
  fs.rmSync(f, { force: true });
  return { err: r.err.trim(), v: new Float32Array(b.buffer.slice(b.byteOffset, b.byteOffset + (b.length & ~3))) };
};
/** 转出来的一条（分段列表 u）和原来的（文件 src 里的 map）对不对得齐：每一段都一样早晚，段和段接得严。样片的声音是噪声，错开几个采样就不像了 */
async function aligned(t, u, src, map, seconds = 36) {
  const long = [...(await get(u)).text.matchAll(/#EXTINF:([\d.]+)/g)].map(m => Math.round(m[1] * RATE)), [a, b] = await Promise.all([wave(u, '0:a'), wave(src, map)]);
  ok(!a.err && Math.abs(a.v.length - seconds * RATE) < 3200 && long.length > 4, `${t}：整条解得开，不长不短`, [a.err.slice(0, 200), a.v.length, long]);
  const like = (at, d, N) => {
    let xy = 0, xx = 0, yy = 0;
    for (let k = 0; k < N; k++) { const x = a.v[at + k] || 0, y = b.v[at + d + k] || 0; xy += x * y; xx += x * x; yy += y * y; }
    return xy / Math.sqrt(xx * yy || 1);
  };
  // 每段正中间取一截，在原来的声音里找它在哪儿：差几个采样、有多像
  const starts = long.map((_, k) => long.slice(0, k).reduce((x, y) => x + y, 0));
  const off = long.map((l, k) => {
    let best = [0, -1];
    for (let d = -480; d <= 480; d++) { const x = like(starts[k] + (l >> 1), d, 6000); if (x > best[1]) best = [d, x]; }
    return best;
  });
  // 整条早晚不到 1 毫秒没关系（文件里的时间就只写到毫秒），每段得一样。接缝前后各 5 毫秒：少一帧、多一截都不像了
  const all = off.map(x => x[0]).sort((x, y) => x - y)[off.length >> 1], seams = starts.slice(1).map(s => like(s - 240, all, 480));
  if (process.env.EXTERNAL_LOUD) console.log(t, JSON.stringify(off.map(([d, l]) => [d, +l.toFixed(3)])), JSON.stringify(seams.map(x => +x.toFixed(3))));
  ok(Math.abs(all) <= 48 && off.every(([d, l]) => Math.abs(d - all) <= 1 && l > 0.9), `${t}：每一段都是原来的声音，对得一样齐`, off);
  ok(seams.every(x => x > 0.9), `${t}：段和段接得严`, seams);
}
async function sound() {
  const app = new App(), dav = await new Dav({ '电影/Dunkirk (2017)/Dunkirk.2017.1080p.DTS.mkv': at('sound.mkv') }).listen(), t = '本机转音轨';
  await app.ask('find', { kind: 'webdav', address: dav.address });
  await app.ask('signin', { user: dav.user, password: dav.pass });
  const o = await app.ask('open', { file: (await app.ask('catalog')).catalog?.movies[0]?.files[0], transcoding: true });
  ok(o.index?.audio.map(a => `${a.codec} ${a.mode}`).join() === 'dts transcode,truehd transcode,opus transcode,pcm transcode', `${t}：打得开`, o);
  if (o.error) return;
  await Promise.all(['DTS', 'TrueHD', 'Opus', 'PCM'].map((n, i) => aligned(`${t} ${n}`, new URL(`t${i}.m3u8`, o.url).href, at('sound.mkv'), `0:a:${i}`)));
  await watch(app, o.url, t, { audio: ['en', 'ja', 'fr', 'zh'] });
  app.end(); dav.close();
}

// ── TS、AVI、WMV…：引擎拆。原样拷的一个像素都不差；重新编码的一帧不少、看着一样；乱着取也接得上 ──
async function engine() {
  const app = new App(), dav = await new Dav(Object.fromEntries([...Object.keys(ODD), ...Object.keys(PICTURES)].map(f => [f, at(f)]))).listen();
  if (MAC) console.log('Vision 认字', JSON.stringify(await app.ask('eyes')));
  const frames = async u => (await read('ffmpeg', ['-v', 'error', '-i', u, '-map', '0:v', '-fps_mode', 'passthrough', '-pix_fmt', 'yuv420p', '-f', 'framehash', '-hash', 'md5', '-'])).out.split('\n').filter(l => l && l[0] !== '#').map(l => l.split(',').at(-1).trim());
  const times = async (u, s) => (await read('ffprobe', ['-v', 'error', '-select_streams', s, '-show_entries', 'packet=pts_time', '-of', 'csv=p=0', u])).out.trim().split('\n').map(parseFloat).sort((x, y) => x - y);
  await Promise.all(Object.entries(ODD).map(([f, want]) => steps(app, `引擎 ${f}`, async step => {
    const t = `引擎 ${f}`, o = await app.ask('raw', { url: `${dav.address}${f}`, user: dav.user, password: dav.pass, transcoding: true });
    ok(o.engine && o.index?.audio.map(a => `${a.codec} ${a.mode}`).join() === (LIB || !/transcode/.test(want.how) ? want.how : ''), `${t}：打得开`, o);
    if (o.error) return;
    step('整部读一遍');
    const [v, a, src] = await Promise.all([times(new URL('v.m3u8', o.url).href, 'v:0'), times(o.url, 'a:0'), times(at(f), 'v:0')]);
    const jumps = (l, step) => l.slice(1).map((x, i) => [l[i], x - l[i]]).filter(([, d]) => Math.abs(d - step) > 0.003);
    ok(v.length === src.length && !jumps(v, 1001 / 24000).length, `${t}：一帧不少，不快不慢`, [v.length, src.length, jumps(v, 1001 / 24000).slice(0, 5)]);
    ok(Math.abs(a.at(-1) - v.at(-1)) < 0.2 && !jumps(a, a[2] - a[1]).length, `${t}：声音一样长，中间没断`, [a[0], a.at(-1), v[0], v.at(-1), jumps(a, a[2] - a[1]).slice(0, 5)]);
    step('对画面');
    if (want.whole) {
      const [x, y] = await Promise.all([frames(new URL('v.m3u8', o.url).href), frames(at(f))]);
      ok(x.length > 800 && x.join() === y.join(), `${t}：画面一个像素都不差`, [x.length, y.length]);
      if (f === 'film.ts') { step('拖来拖去'); await seeking(o.url); }
    } else {
      // Linux 上没有手机的编码器，换成一个缩小的：拿一样大小的比
      const [w, h] = (await read('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0', o.url])).out.split('\n')[0].split(',').map(Number), k = Math.max(1, Math.floor(960 / w));
      const some = async (u, x) => {
        const p = at(`${f}-${x}.gray`);
        await read('ffmpeg', ['-v', 'error', '-y', '-i', u, '-map', '0:v', '-vf', "select='not(mod(n,20))',format=gray", '-fps_mode', 'passthrough', '-f', 'rawvideo', p]);
        const b = fs.readFileSync(p);
        fs.rmSync(p);
        return b;
      };
      const [x, y] = await Promise.all([some(new URL('v.m3u8', o.url).href, 'a'), some(at(f), 'b')]), n = Math.floor(x.length / w / h);
      let off = 0;
      for (let i = 0; i < n; i++) for (let r = 0; r < h; r += 3) for (let c = 0; c < w; c += 3) off += Math.abs(x[(i * h + r) * w + c] - y[(i * 540 + r * k) * 960 + c * k]);
      off /= n * Math.ceil(h / 3) * Math.ceil(w / 3);
      if (process.env.EXTERNAL_LOUD) console.log(t, `${w}x${h}`, '平均差', off.toFixed(3), JSON.stringify(o.index));
      ok(n === 44 && off < (MAC ? 5 : 0.5), `${t}：看着和原来的一样`, [n, off]);
      // 跳着取：每一段都解得开，头一幅就是关键帧
      step('跳着取');
      const list = (await get(new URL('v.m3u8', o.url))).text.split('\n').filter(l => l && l[0] !== '#'), init = (await get(new URL('v/init.mp4', o.url))).b;
      for (const n of [list.length - 1, 2, 4]) {
        const p = at(`${f}-${n}.mp4`);
        fs.writeFileSync(p, Buffer.concat([init, (await get(new URL(list[n], o.url))).b]));
        const x = await sh('ffprobe', ['-v', 'error', '-count_frames', '-show_entries', 'stream=nb_read_frames:packet=flags', '-of', 'csv=p=0', p]);
        ok(!x.err.trim() && /^K/.test(x.out.trim()) && +x.out.trim().split('\n').at(-1) >= 1, `${t}：第 ${n} 段单独解得开`, [x.err.slice(0, 200), x.out.slice(0, 40)]);
        fs.rmSync(p, { force: true });
      }
    }
    // 排着队等前面几部放完，时限在 watch 里
    step('AVPlayer 放', 0);
    await watch(app, o.url, t, { audio: want.audio });
    step('关掉');
    await app.ask('close', { token: o.token });
  })));
  await Promise.all(Object.entries(PICTURES).map(([f, tracks]) => steps(app, `图形字幕 ${f}`, async step => {
    const t = `图形字幕 ${f}`, o = await app.ask('raw', { url: `${dav.address}${f}`, user: dav.user, password: dav.pass, transcoding: true });
    const list = o.error ? [] : media_((await get(o.url)).text);
    ok(list.map(x => x.LANGUAGE).join() === tracks.join(), `${t}：列在字幕菜单里`, o.error ? o : list);
    if (list.length !== tracks.length) return;
    step('画面、字幕一段一段要');
    // 没人读画面的话，跟着画面拆出来的那种字幕只能等：和放的时候一样，画面、字幕一起要
    const [, ...got] = await Promise.all([get(new URL('v.m3u8', o.url).href).then(async r => { for (const s of r.text.split('\n').filter(x => x && x[0] !== '#')) await get(new URL(s, new URL('v.m3u8', o.url))); }),
      ...list.map(x => cues(new URL(x.URI, o.url).href))]);
    for (const [i, { cues: c }] of got.entries()) {
      if (process.env.EXTERNAL_LOUD) console.log(t, i, JSON.stringify(c));
      // 跨段的那句，前一段还不知道它什么时候消失：接起来看。Linux 上的假认字回的是「宽x高 语言」
      const one = c.reduce((l, x) => { const p = l.findLast(y => y[2] === x[2]); if (p && Math.abs(p[1] - x[0]) < 0.002) p[1] = x[1]; else l.push([...x]); return l; }, []);
      const want = SCREENS.flatMap(([a, b, l]) => l.map(([k]) => [a, b, MAC && tracks[i] !== 'en' ? WORDS[k].text : `${WORDS[k].box.join('x')} ${tracks[i]}`]));
      ok(one.length === want.length && one.every(([a, b, x], k) => Math.abs(a - want[k][0]) < 0.05 && Math.abs(b - want[k][1]) < 0.05 && (MAC && tracks[i] === 'en' || plain(x) === plain(want[k][2]))), `${t}：第 ${i + 1} 条，到点就出，认得对`, c);
    }
    if (f === 'pictures.mkv') {
      // 拖来拖去时好几段一起来：认字是堵着等的，占满了公用的线程就连画面也没人答
      step('两条字幕、画面，每一段一起要');
      const parts = async u => (await Promise.all(['v.m3u8', ...list.map(x => x.URI)].map(async n => (await get(new URL(n, u))).text.split('\n').filter(l => l && l[0] !== '#').map(l => new URL(l, new URL(n, u)).href)))).flat();
      const n = await app.ask('raw', { url: `${dav.address}${f}`, user: dav.user, password: dav.pass, transcoding: true }), one = [];
      for (const u of await parts(o.url)) one.push((await get(u)).b);
      const all = await Promise.all((await parts(n.url)).map(async u => (await get(u)).b));
      ok(all.length > 20 && all.length === one.length && all.every((b, i) => b.equals(one[i])), `${t}：一起要和一段一段要一样`, [all.length, one.length, all.map(b => b.length)]);
      await app.ask('close', { token: n.token });
    }
    step('关掉');
    await app.ask('close', { token: o.token });
  })));
  const b = await app.ask('busy');
  await new Promise(r => setTimeout(r, 300));
  ok(b.busy === 0 && dav.open.size === 0, '引擎：关掉以后不再从服务器读', [b.busy, dav.open.size]);
  app.end(); dav.close();
}

// ── 光盘镜像（ISO）：镜像里的正片自己找出来放 ─────────────────────
async function discs() {
  // 正片分成三段，各有各的时间，接起来是 36 秒
  const clips = [[0, 12.012, 600], [12.012, 26.026, 600], [26.026, 36.036, 77.5]].map(([a, b, from], i) => ({ a, b, from, file: at(`disc-${i}.m2ts`) }));
  await Promise.all(clips.filter(c => !fs.existsSync(c.file)).map(({ a, b, from, file }) => sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y',
    '-f', 'lavfi', '-i', `testsrc2=size=960x540:rate=24000/1001,trim=${a}:${b},setpts=PTS-STARTPTS`, ...[440, 660].flatMap(f => ['-f', 'lavfi', '-i', `sine=${f}:sample_rate=48000,atrim=${a}:${b},asetpts=PTS-STARTPTS`]),
    '-map', '0:v', '-map', '1:a', '-map', '2:a', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '24', '-bf', '2', '-b:v', '6M', '-c:a', 'ac3', '-b:a', '192k', '-mpegts_m2ts_mode', '1', '-muxdelay', '0', '-output_ts_offset', String(from), '-f', 'mpegts', file])));
  const l = clips.map(c => Disc.look(c.file)), film = {}, more = { audio: [[0x1100, 0x81, 'zho'], [0x1101, 0x81, 'eng']], marks: [[0, l[0].from], [1, l[1].from + 90000], [2, l[2].from]] };
  const item = (i, from = l[i].from, to = l[i].to) => ({ clip: `0000${i + 1}`, from, to }), whole = [item(0), item(1), item(2)];
  film['BDMV/index.bdmv'] = Disc.index();
  l.forEach((x, i) => { film[`BDMV/STREAM/0000${i + 1}.m2ts`] = fs.readFileSync(clips[i].file); film[`BDMV/CLIPINF/0000${i + 1}.clpi`] = Disc.clip(0x1011, x.keys, x.packets, x.from, x.to); });
  film['BDMV/PLAYLIST/00800.mpls'] = Disc.playlist(whole, more);
  // 最长的是同一小段放六十遍的菜单；一样长的还有只有一条声音的、没有章节的；有一份说的那一段根本没有
  const traps = { 'BDMV/PLAYLIST/01627.mpls': Disc.playlist(Array(60).fill(item(2)), more), 'BDMV/PLAYLIST/00799.mpls': Disc.playlist(whole, { ...more, audio: more.audio.slice(0, 1) }),
    'BDMV/PLAYLIST/00700.mpls': Disc.playlist(whole, { audio: more.audio }), 'BDMV/PLAYLIST/00900.mpls': Disc.playlist([{ ...item(0, l[0].from, l[0].from + 90 * 45000), clip: '00099' }], more) };
  // 另外编的：一段没有声音的片头，一段和正片一样长、编法不同的；还有把头两段的声音三帧装一包的（ffmpeg 平常就这么装；最后一包也装满，后两帧要等下一段的声音来了才出得来）
  const x264 = (name, a, b, size, more, sound) => fs.existsSync(at(name)) || sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', `testsrc2=size=${size}:rate=24000/1001,trim=${a}:${b},setpts=PTS-STARTPTS`,
    ...sound ? [440, 660].flatMap(f => ['-f', 'lavfi', '-i', `sine=${f}:sample_rate=48000,atrim=${a}:${b},asetpts=PTS-STARTPTS`]) : [], '-map', '0:v', ...sound ? ['-map', '1:a', '-map', '2:a'] : [], '-c:v', 'libx264', '-preset', 'veryfast', '-pix_fmt', 'yuv420p', '-g', '24', ...more,
    '-c:a', 'ac3', '-b:a', '192k', '-mpegts_m2ts_mode', '1', '-muxdelay', '0', '-output_ts_offset', '600', '-f', 'mpegts', at(name)]);
  await Promise.all([x264('disc-logo.m2ts', 0, 2.5025, '640x360', ['-b:v', '1M'], false), x264('disc-odd.m2ts', 26.026, 36.036, '960x540', ['-refs', '3', '-b:v', '4M'], true),
    ...[0, 1].map(i => fs.existsSync(at(`disc-pack${i}.m2ts`)) || sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-copyts', '-i', clips[i].file, '-map', '0', '-c', 'copy', ...i ? [] : ['-frames:a:0', '375', '-frames:a:1', '375'], '-mpegts_m2ts_mode', '1', '-f', 'mpegts', at(`disc-pack${i}.m2ts`)])),
    // 只有 DTS 的一条，声音用噪声：错开几个采样都比得出来
    !LIB || fs.existsSync(at('disc-dts.m2ts')) || sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24000/1001', '-i', at('sound.mkv'), '-t', '36', '-map', '0:v', '-map', '1:a:0', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '24', '-b:v', '1M',
      '-c:a', 'copy', '-mpegts_m2ts_mode', '1', '-muxdelay', '0', '-output_ts_offset', '11.65', '-f', 'mpegts', at('disc-dts.m2ts')])]);
  const part = (name, clip) => { const x = Disc.look(at(name)); return { [`BDMV/STREAM/${clip}.m2ts`]: fs.readFileSync(at(name)), [`BDMV/CLIPINF/${clip}.clpi`]: Disc.clip(0x1011, x.keys, x.packets, x.from, x.to), item: { clip, from: x.from, to: x.to } }; };
  const { item: logo, ...withLogo } = part('disc-logo.m2ts', '00010'), { item: odd, ...withOdd } = part('disc-odd.m2ts', '00011'), { item: p0, ...with0 } = part('disc-pack0.m2ts', '00020'), { item: p1, ...with1 } = part('disc-pack1.m2ts', '00021'), dts = LIB && part('disc-dts.m2ts', '00030');
  // 从两个关键帧中间切进，早两秒切出
  const mid = Math.floor((l[0].keys[2][0] + l[0].keys[3][0]) / 2), vob = fs.readFileSync(at('film.vob')), half = Math.floor(vob.length / 4096) * 2048;
  const locked = Buffer.from(film['BDMV/STREAM/00002.m2ts']);
  for (let i = 0; i < locked.length; i++) if (i % 6144 >= 16) locked[i] ^= 0x5A;
  const plain = Disc.image(film), images = {
    'bluray.iso': Disc.image({ ...film, ...traps }, { split: 1 << 20, chain: 6 }), 'cut.iso': Disc.image({ ...film, 'BDMV/PLAYLIST/00800.mpls': Disc.playlist([item(0, mid), item(1, l[1].keys[2][0], l[1].to - 90000), item(2)], more) }),
    // 索引、列表都没有的：放最大的那一段。外面多套一层文件夹
    'bare.iso': Disc.image({ 'Disc 1/BDMV/STREAM/00001.m2ts': film['BDMV/STREAM/00001.m2ts'], 'Disc 1/BDMV/STREAM/00002.m2ts': film['BDMV/STREAM/00002.m2ts'] }),
    'dvd.iso': Disc.image({ 'VIDEO_TS/VTS_01_0.IFO': Disc.info([[0, 'en']], []), 'VIDEO_TS/VTS_01_1.VOB': vob.subarray(0, 80 << 10), 'VIDEO_TS/VTS_02_0.IFO': Disc.info([[0, 'zh']], [['en', 0, 1]]),
      'VIDEO_TS/VTS_02_0.VOB': vob.subarray(0, 60 << 10), 'VIDEO_TS/VTS_02_1.VOB': vob.subarray(0, half), 'VIDEO_TS/VTS_02_2.VOB': vob.subarray(half) }, { bluray: false }),
    'loose.iso': Disc.image({ 'readme.txt': Buffer.from('hi'), 'Movie/film.mkv': fs.readFileSync(at('film.mkv')) }, { bluray: false, split: 700 << 10, chain: 5 }),
    'locked.iso': Disc.image({ 'BDMV/STREAM/00002.m2ts': locked, 'BDMV/CLIPINF/00002.clpi': film['BDMV/CLIPINF/00002.clpi'], 'BDMV/PLAYLIST/00001.mpls': Disc.playlist([item(1)], more) }),
    // 发行商的片头没有声音、是另外编的：不要它。第 3 段另外编的：和正片一样长，留着
    'logo.iso': Disc.image({ ...film, ...withLogo, 'BDMV/PLAYLIST/00800.mpls': Disc.playlist([{ ...logo, audio: [] }, item(0), { ...item(1), joined: true }, { ...item(2), joined: true }, { ...logo, audio: [] }], { ...more, marks: more.marks.map(([i, t]) => [i + 1, t]) }) }),
    'mixed.iso': Disc.image({ ...film, ...withOdd, 'BDMV/PLAYLIST/00800.mpls': Disc.playlist([item(0), item(1), odd], more) }),
    'packed.iso': Disc.image({ ...with0, ...with1, 'BDMV/PLAYLIST/00800.mpls': Disc.playlist([p0, { ...p1, joined: true }], more) }),
    ...dts ? { 'dts.iso': Disc.image({ ...(({ item, ...x }) => x)(dts), 'BDMV/PLAYLIST/00800.mpls': Disc.playlist([dts.item], { audio: [[0x1100, 0x82, 'eng']] }) }) } : {},
    // 说明写在离目录很远的地方
    'far.iso': Disc.image({ 'VIDEO_TS/VTS_02_1.VOB': vob, 'VIDEO_TS/VTS_02_0.IFO': Disc.info([[0, 'zh']], []) }, { bluray: false }),
    'plain.iso': plain, 'empty.iso': Disc.image({ 'readme.txt': Buffer.from('hi') }), 'torn.iso': plain.subarray(0, 700 << 10), 'junk.iso': Buffer.concat([plain.subarray(0, 40 * 2048), crypto.randomBytes(2 << 20)]),
  };
  // 存心做的：文件说自己大得没边，内容又写在描述里
  const huge = Buffer.from(images['dvd.iso']);
  for (let i = 260 * 2048; i < 400 * 2048; i += 2048) if (huge.readUInt16LE(i) === 261 && huge[i + 27] === 5) { huge.writeUInt16LE(3, i + 34); huge.writeBigUInt64LE(0x7FFFFFFFFFFFFFFFn, i + 56); }
  images['huge.iso'] = huge;
  for (const [f, b] of Object.entries(images)) fs.writeFileSync(at(f), b);
  const app = new App(), dav = await new Dav(Object.fromEntries(Object.keys(images).map(f => [f, at(f)]))).listen();
  const open = async f => { const o = await app.ask('raw', { url: `${dav.address}${f}`, user: dav.user, password: dav.pass, transcoding: true }); o.asks = dav.log.filter(e => e.url.includes(f) && e.code === 206).length; return o; };
  const frames = async (u, map = '0:v') => (await read('ffmpeg', ['-v', 'error', '-i', u, '-map', map, '-fps_mode', 'passthrough', '-pix_fmt', 'yuv420p', '-f', 'framehash', '-hash', 'md5', '-'])).out.split('\n').filter(x => x && x[0] !== '#').map(x => x.split(',').at(-1).trim());
  const times = async (u, s) => (await read('ffprobe', ['-v', 'error', '-select_streams', s, '-show_entries', 'packet=pts_time', '-of', 'csv=p=0', u])).out.trim().split('\n').map(parseFloat).sort((x, y) => x - y);
  const jumps = (list, step) => list.slice(1).map((x, i) => [list[i], x - list[i]]).filter(([, d]) => Math.abs(d - step) > 0.003), parts = await Promise.all(clips.map(c => frames(c.file)));
  const same = async (f, want, langs = 'zh,en') => {
    const t = `光盘 ${f}`, o = await open(f);
    ok(o.engine && o.index?.audio.map(a => a.lang).join() === langs, `${t}：打得开，声音的语言对`, o);
    if (o.error) return o;
    const v = new URL('v.m3u8', o.url).href, [got, vt, a] = await Promise.all([frames(v), times(v, 'v:0'), times(o.url, 'a:0')]);
    ok(got.length === want.length && got.join() === want.join(), `${t}：画面一个像素都不差，接口上不多不少`, [got.length, want.length, got.findIndex((x, i) => x !== want[i])]);
    ok(!jumps(vt, 1001 / 24000).length && !jumps(a, 0.032).length && Math.abs(a.at(-1) - vt.at(-1)) < 0.1, `${t}：时间接得上，声音不断`, [jumps(vt, 1001 / 24000).slice(0, 4), jumps(a, 0.032).slice(0, 4), a.at(-1), vt.at(-1)]);
    return o;
  };
  await Promise.all([
    steps(app, '光盘 bluray.iso', async step => {
      step('整部读一遍');
      const o = await same('bluray.iso', parts.flat());
      if (o.error) return;
      ok(Math.abs(o.index.duration - 36.036) < 0.001 && o.asks <= 9, '光盘：片长照播放列表，没跑多少趟', [o.index.duration, o.asks]);
      const c = JSON.parse((await get(new URL('chapters.json', o.url))).text);
      ok(c.map(x => Math.round(x['start-time'] ?? x.start)).join() === '0,14,26', '光盘：章节', c);
      step('拖来拖去');
      await seeking(o.url);
      step('AVPlayer 放', 0);
      await watch(app, o.url, '光盘', { audio: ['zh', 'en'] });
    }),
    steps(app, '光盘 cut.iso', async step => { step('整部读一遍'); await same('cut.iso', [...parts[0].slice(48), ...parts[1].slice(48, 288), ...parts[2]]); }),
    steps(app, '光盘 bare.iso', async step => { step('整部读一遍'); await same('bare.iso', parts[1], 'und,und'); }),
    steps(app, '光盘 dvd.iso', async step => {
      step('整部读一遍');
      const o = await open('dvd.iso'), v = o.error ? [] : await times(new URL('v.m3u8', o.url).href, 'v:0'), src = await times(at('film.vob'), 'v:0');
      ok(o.engine && o.index?.audio.map(a => a.lang).join() === 'zh' && v.length === src.length && !jumps(v, 1001 / 24000).length, '光盘 dvd.iso：放的是正片，一帧不少', [o, v.length, src.length]);
    }),
    steps(app, '光盘 loose.iso', async step => {
      step('整部读一遍');
      const o = await open('loose.iso'), p = o.error ? { tracks: [] } : await packets(o.url);
      ok(p.tracks.length === original.mkv.tracks.length && original.mkv.tracks.every(x => p.tracks.includes(x)), '光盘 loose.iso：里面放着的 MKV，一包不差', o.error ? o : [p.n, original.mkv.n]);
    }),
    steps(app, '光盘 logo.iso', async step => {
      step('整部读一遍');
      const o = await same('logo.iso', parts.flat());
      if (!o.error) ok(Math.abs(o.index.duration - 36.036) < 0.001 && JSON.parse((await get(new URL('chapters.json', o.url))).text).map(x => Math.round(x['start-time'] ?? x.start)).join() === '0,14,26', '光盘 logo.iso：片头不要，章节跟着挪', o.index);
    }),
    steps(app, '光盘 mixed.iso', async step => {
      step('整部读一遍');
      const o = await open('mixed.iso'), v = o.error ? [] : await times(new URL('v.m3u8', o.url).href, 'v:0');
      ok(o.index?.video !== undefined && v.length === 864 && !jumps(v, 1001 / 24000).length, '光盘 mixed.iso：几段不是一起编的，重新编一遍，一帧不少', [o, v.length, jumps(v, 1001 / 24000).slice(0, 4)]);
      const [w] = o.error ? [] : (await read('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width', '-of', 'csv=p=0', o.url])).out.split('\n');
      ok(+w > 0 && +w !== 960 || MAC, '光盘 mixed.iso：真的是重新编的（Linux 上的编码器缩小了）', w);
    }),
    steps(app, '光盘 packed.iso', async step => { step('整部读一遍'); await same('packed.iso', (await Promise.all([0, 1].map(i => frames(at(`disc-pack${i}.m2ts`))))).flat()); }),
    ...dts ? [steps(app, '光盘 dts.iso', async step => {
      step('对声音');
      const o = await open('dts.iso');
      ok(o.index?.audio.map(a => `${a.codec} ${a.mode} ${a.lang}`).join() === 'dts transcode en', '光盘 dts.iso：打得开', o);
      if (!o.error) await aligned('光盘里的 DTS', new URL('t0.m3u8', o.url).href, at('disc-dts.m2ts'), '0:a:0');
    })] : [],
    steps(app, '光盘：半路断网', async step => {
      step('读说明时服务器不行');
      // 读到一半的不能当成读全了；也不能说成「不支持这种格式」
      const about = images['far.iso'].indexOf('DVDVIDEO-VTS'), set = Math.floor(about / 65536) * 65536;
      dav.fail = (u, a) => u.includes('far.iso') && a === set || u.includes('plain.iso') && a >= 512 << 10 ? 503 : 0;
      const [one, meta] = await Promise.all([open('far.iso'), open('plain.iso')]);
      ok(/503/.test(one.error ?? ''), '光盘 far.iso：说明没读到，是服务器的错', one);
      ok(/503/.test(meta.error ?? ''), '光盘 plain.iso：目录没读到，是服务器的错', meta);
      dav.fail = null;
      const two = await open('far.iso');
      ok(two.index?.audio.map(a => a.lang).join() === 'zh', '光盘 far.iso：再来一次就全了', two);
    }),
    steps(app, '光盘：放不了的', async step => {
      step('一个一个打开');
      const want = { 'locked.iso': /encrypted/, 'empty.iso': /unsupported/, 'torn.iso': /unsupported/, 'junk.iso': /unsupported/, 'huge.iso': /unsupported/ };
      for (const [f, e] of Object.entries(want)) { const o = await open(f); ok(e.test(o.error ?? ''), `光盘 ${f}：说得清，不闪退`, o); }
    }),
  ]);
  app.end(); dav.close();
}

// ── 双层的杜比视界（7 档）：放出来都是 8.1，RPU 一帧不错 ──────────
async function layers() {
  // 借 Worker 写 RPU 的那几个函数。harness 一装上就把 fetch 换成不联网的：换回来
  const { fetch } = globalThis, X = await (await import('./harness.mjs')).internals(), cut = [0, 1], name = (k, i) => at(`layer-${k}${i}`);
  globalThis.fetch = fetch;
  // 两段各自编：基础层 320x180，增强层四分之一大。一样的 RPU，一份和基础层装在一起（单路），一份在增强层里（双路）
  await Promise.all(cut.flatMap(i => [['bl', '320x180'], ['el', '160x90']].map(async ([k, size]) => {
    const f = name(k, `${i}.hevc`);
    if (!fs.existsSync(f)) await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', `testsrc2=size=${size}:rate=24000/1001,trim=${i * 11}:${i * 11 + 11},setpts=PTS-STARTPTS,format=yuv420p10le`,
      '-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', `log-level=error:pools=2:keyint=24:min-keyint=24:bframes=4:b-pyramid=1:${HDR}`, f]);
    const kind = i ? 'mel' : 'fel', first = 1000 + i * 1000, src = fs.readFileSync(f);
    if (k === 'el') fs.writeFileSync(name('two', `${i}.hevc`), dolby(X, src, kind, { first })); else fs.writeFileSync(name('one', `${i}.hevc`), dolby(X, src, kind, { first, el: true }));
  })));
  // 裸的码流没有时间：先装成 MKV
  await Promise.all(cut.flatMap(i => ['bl', 'one', 'two'].map(k => sh('mkvmerge', ['-q', '-o', name(k, `${i}.mkv`), name(k, `${i}.hevc`)]))));
  const base = ['-hide_banner', '-loglevel', 'error', '-y'], tone = ['-f', 'lavfi', '-t', '11', '-i', 'sine=440:sample_rate=48000'], ts = i => ['-c:v', 'copy', '-c:a', 'ac3', '-mpegts_m2ts_mode', '1', '-muxdelay', '0', '-output_ts_offset', i ? '77.5' : '600', '-f', 'mpegts'];
  const made = await Promise.all([
    ...cut.map(i => sh('ffmpeg', [...base, '-i', name('bl', `${i}.mkv`), '-i', name('two', `${i}.mkv`), ...tone, '-map', '0:v', '-map', '1:v', '-map', '2:a', '-streamid', '1:4117', ...ts(i), name('two', `${i}.m2ts`)])),
    sh('ffmpeg', [...base, '-i', name('one', '0.mkv'), ...tone, '-map', '0:v', '-map', '1:a', ...ts(0), name('one', '0.m2ts')]),
    sh('ffmpeg', [...base, '-i', name('one', '0.mkv'), ...tone, '-i', at('own.srt'), '-t', '11', '-map', '0:v', '-map', '1:a', '-map', '2:s', '-c:v', 'copy', '-c:a', 'aac', '-c:s', 'mov_text', '-strict', 'unofficial', name('one', '0.mp4')]),
    sh('ffmpeg', [...base, '-i', name('bl', '0.mkv'), '-i', name('two', '0.mkv'), ...tone, '-map', '0:v', '-map', '1:v', '-map', '2:a', '-c:v', 'copy', '-c:a', 'aac', '-strict', 'unofficial', name('two', '0.mp4')]),
  ]);
  ok(made.every(r => r.code === 0), '双层的样片做得出来', made.map(r => r.err.slice(0, 200)));
  const parts = cut.map(i => Disc.look(name('two', `${i}.m2ts`))), film = { 'BDMV/index.bdmv': Disc.index() };
  parts.forEach((x, i) => { film[`BDMV/STREAM/0000${i + 1}.m2ts`] = fs.readFileSync(name('two', `${i}.m2ts`)); film[`BDMV/CLIPINF/0000${i + 1}.clpi`] = Disc.clip(0x1011, x.keys, x.packets, x.from, x.to); });
  film['BDMV/PLAYLIST/00800.mpls'] = Disc.playlist(parts.map((x, i) => ({ clip: `0000${i + 1}`, from: x.from, to: x.to })), { audio: [[0x1100, 0x81, 'eng']], video: [0x1011, 0x24] });
  fs.writeFileSync(at('layers.iso'), Disc.image(film));
  // 增强层走到一半没了的
  const torn = fs.readFileSync(name('two', '0.m2ts')), half = Math.floor(torn.length / 384) * 192;
  for (let p = half; p < torn.length; p += 192) if ((torn.readUInt16BE(p + 5) & 0x1FFF) === 0x1015) torn.writeUInt16BE(torn.readUInt16BE(p + 5) & 0xE000 | 0x1FFF, p + 5);
  fs.writeFileSync(name('torn', '0.m2ts'), torn);

  const files = ['layer-one0.mkv', 'layer-one1.mkv', 'layer-one0.m2ts', 'layer-two0.m2ts', 'layer-torn0.m2ts', 'layer-one0.mp4', 'layer-two0.mp4', 'layers.iso'];
  const app = new App(), dav = await new Dav(Object.fromEntries(files.map(f => [f, at(f)]))).listen();
  /** 每一帧：显示的时刻、画面和 RPU 那几个 NAL（参数集、分隔符各家封装器写得不一样，不比）。order：先放哪一段 */
  const play = async (f, order = l => l) => {
    const o = await app.ask('raw', { url: `${dav.address}${f}`, user: dav.user, password: dav.pass, transcoding: true });
    if (o.error || !o.index) return { o, all: [] };
    const dolby = /SUPPLEMENTAL-CODECS="dvh1\.08\.\d\d\/db1p"/.test((await get(o.url)).text), list = (await get(new URL('v.m3u8', o.url))).text.split('\n').filter(l => l && l[0] !== '#'), got = [];
    for (const k of order(list.map((_, k) => k))) got[k] = units((await get(new URL(list[k], o.url))).b);
    const all = got.flat().map(x => {
      const d = x.data, l = [];
      for (let p = 0; p + 4 < d.length; p += 4 + d.readUInt32BE(p)) { const t = d[p + 4] >> 1 & 63; if (t < 32 || t === 62) l.push(d.subarray(p + 4, p + 4 + d.readUInt32BE(p))); }
      return { at: x.time + x.offset, key: x.flags, data: Buffer.concat(l), rpu: (l.at(-1)?.[0] >> 1 & 63) === 62 };
    });
    await app.ask('close', { token: o.token });
    return { o, dolby, all };
  };
  const plain = await Promise.all(files.slice(0, 2).map(f => play(f))), rate = plain[0].all[1].at - plain[0].all[0].at;
  const same = (t, { o, dolby, all }, want) => {
    const off = want.filter((x, i) => !all[i] || all[i].at !== x.at || !all[i].data.equals(x.data)).length;
    ok(dolby && all.length === want.length && !off, `双层 ${t}：是杜比视界 8.1，每一帧和单轨 MKV 的一样`, [o.error ?? o.how, dolby, all.length, want.length, off]);
  };
  ok(plain.every(p => p.dolby && p.all.length > 250 && p.all.every(x => x.rpu)) && rate > 0, '双层：参照的那份每帧都有 RPU', plain.map(p => p.all.length));
  const back = l => [...l].reverse();
  await steps(app, '双层', async step => {
    for (const f of ['layer-one0.m2ts', 'layer-two0.m2ts', 'layer-one0.mp4', 'layer-two0.mp4']) { step(f); same(f, await play(f), plain[0].all); }
    step('MP4 自己的字幕');
    // 字幕是跟着画面拆出来的：和放的时候一样，一起要
    const o = await app.ask('raw', { url: `${dav.address}layer-one0.mp4`, user: dav.user, password: dav.pass, transcoding: true }), [sub] = media_((await get(o.url)).text), v = new URL('v.m3u8', o.url);
    const [said] = await Promise.all([sub && cues(new URL(sub.URI, o.url).href), (async () => { for (const s of (await get(v)).text.split('\n').filter(l => l && l[0] !== '#')) await get(new URL(s, v)); })()]);
    ok(near(said?.cues ?? [], OWN.filter(l => l[0] < 11)), '双层 MP4：自带的字幕也在，一句不差', said?.cues ?? o);
    await app.ask('close', { token: o.token });
    step('倒着放');
    same('layer-two0.m2ts 倒着一段一段要', await play('layer-two0.m2ts', back), plain[0].all);
    step('光盘');
    const shift = plain[0].all.length * 1001, both = [...plain[0].all, ...plain[1].all.map(x => ({ ...x, at: x.at + shift }))];
    same('layers.iso', await play('layers.iso'), both);
    same('layers.iso 倒着一段一段要', await play('layers.iso', back), both);
    step('断了一半');
    const { all } = await play('layer-torn0.m2ts'), kept = all.filter((x, i) => x.data.equals(plain[0].all[i]?.data)).length;
    ok(all.length === plain[0].all.length && all.every(x => x.rpu) && kept > all.length * 0.4 && kept < all.length, '双层：增强层半路没了，后面的帧接着用最后那份 RPU', [all.length, kept]);
  });
  app.end(); dav.close();
}

// ── 只在 Mac 上 ──────────────────────────────────────────────────
/** 几百 MB 的文件、播放器收得慢：收够了就按住，不全堆在内存里；接着要时从按住的地方接上，不重新来。停得比请求的超时（25 秒）久 */
async function slow() {
  const MB = 1 << 20, n = 400, big = at('big.mp4'), head = Buffer.alloc(16), block = Buffer.alloc(MB), want = crypto.createHash('md5'), got = crypto.createHash('md5');
  // 样片末尾再接一个大的 mdat：放不到，读得到
  fs.copyFileSync(at('film.mp4'), big);
  head.writeUInt32BE(1); head.write('mdat', 4, 'latin1'); head.writeBigUInt64BE(BigInt(16 + n * MB), 8);
  const fd = fs.openSync(big, 'a');
  fs.writeSync(fd, head);
  for (let i = 0; i < n; i++) { block.fill(`${i}`.padStart(8, '0')); fs.writeSync(fd, block); want.update(block); }
  fs.closeSync(fd);
  const app = new App(), dav = await new Dav({ '电影/Big (2020)/Big.2020.mp4': big }).listen(), t = '大文件、读得慢';
  await app.ask('find', { kind: 'webdav', address: dav.address });
  await app.ask('signin', { user: dav.user, password: dav.pass });
  const o = await app.ask('open', { file: (await app.ask('catalog')).catalog?.movies[0]?.files[0] });
  ok(o.how === 'file', `${t}：打得开`, o);
  const r = await new Promise((y, no) => http.get(o.url, { headers: { Range: 'bytes=0-' } }, y).on('error', no)), from = +r.headers['content-length'] - n * MB;
  const weigh = async () => Math.round(+(await sh('ps', ['-o', 'rss=', '-p', `${app.p.pid}`])).out / 1024);
  let at_ = 0, held;
  r.on('data', d => {
    if (at_ + d.length > from) got.update(d.subarray(Math.max(0, from - at_)));
    at_ += d.length;
    if (held || at_ < 60 * MB) return;
    held = true;
    r.pause();
    setTimeout(async () => { held = { read: at_, sent: Math.max(...dav.log.map(e => e.sent || 0)), rss: await weigh() }; r.resume(); }, 32_000);
  });
  await new Promise(y => { r.on('end', y); r.on('error', y); r.on('close', y); setTimeout(y, 90_000); });
  const asked = dav.log.filter(e => e.sent > 20 * MB);
  if (process.env.EXTERNAL_LOUD) console.log(t, JSON.stringify({ held, read: at_, rss: await weigh(), asked }));
  ok(held?.sent - held?.read < 150 * MB, `${t}：停着的时候没有一直往下收`, held);
  ok(at_ === from + n * MB && got.digest('hex') === want.digest('hex'), `${t}：接着读，内容一个字节不差`, [at_, from + n * MB]);
  // 停过了请求的超时，系统会把连接断掉：从停下的地方再要一次，不重下
  ok(asked.length <= 2 && asked.reduce((x, e) => x + e.sent, 0) < (n + 40) * MB, `${t}：从停下的地方接上，没有从头再来`, asked);
  app.end(); dav.close();
  fs.rmSync(big, { force: true });
}
/** 自签证书：先不连，把指纹给人看；点了信任才连；换了证书再问 */
async function certificate() {
  const make = n => {
    spawnSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', at(`key${n}.pem`), '-out', at(`cert${n}.pem`), '-days', '30', '-subj', `/CN=nas${n}.local`]);
    return { key: fs.readFileSync(at(`key${n}.pem`)), cert: fs.readFileSync(at(`cert${n}.pem`)) };
  };
  const mark = c => new crypto.X509Certificate(c.cert).fingerprint256.replaceAll(':', '').toLowerCase();
  const [a, b] = [make(1), make(2)], app = new App(), dav = await new Dav(FILES, { tls: a }).listen(), at_ = { kind: 'webdav', address: dav.address };
  const first = await app.ask('find', at_);
  ok(first.error === 'certificate' && first.mark === mark(a) && !dav.log.length, '自签证书：没点信任以前不连，指纹对得上', [first, mark(a), dav.log.length]);
  const found = await app.ask('find', { ...at_, trusted: first.mark });
  ok(found.base === dav.address, '自签证书：信任以后连得上', found);
  const s = await app.ask('signin', { user: dav.user, password: dav.pass }), c = (await app.ask('catalog')).catalog;
  ok(!s.error && c?.movies.length === 2, '自签证书：登录、清单照常', [s, c?.movies?.length]);
  const o = await plays(app, dav, c.movies.find(m => m.title === '沙丘').files[0], 'mkv', '自签证书');
  await watch(app, o.url, '自签证书', { audio: ['zh', 'en'], subs: { zh: LINES, en: OWN } });
  dav.server.setSecureContext(b);
  dav.server.closeAllConnections();
  const again = await app.ask('find', { ...at_, trusted: first.mark });
  ok(again.error === 'certificate' && again.mark === mark(b), '换了证书：再问一次，给的是新的指纹', [again, mark(b)]);
  app.end(); dav.close();
}
async function rich() {
  const app = new App(), dav = await new Dav({ '电影/Tenet (2020)/Tenet.2020.2160p.HEVC.mkv': at('ten.mkv'), '电影/Home (2019)/Home.2019.mov': at('phone.mov') }).listen();
  await app.ask('find', { kind: 'webdav', address: dav.address });
  await app.ask('signin', { user: dav.user, password: dav.pass });
  const c = (await app.ask('catalog')).catalog, of = t => c?.movies.find(m => m.title === t)?.files[0];
  const o = await app.ask('open', { file: of('Tenet') }), m = await app.ask('open', { file: of('Home') });
  ok(o.index?.audio.map(a => `${a.codec} ${a.mode}`).join() === 'ec-3 copy,flac copy,aac copy', 'HEVC 10 位：三条音轨都原样放', o);
  ok(m.how === 'file' && /file\.mov$/.test(m.url), 'MOV：原样放', m);
  await watch(app, o.url, 'HEVC 10 位', { audio: ['en', 'ja', 'fr'] });
  await watch(app, m.url, 'MOV');
  app.end(); dav.close();
}

/** 下到本机再放：直链过期的、中途换了文件的、口令不跟到别的主机去；下好了服务器关着也放得一模一样 */
/** 要过引擎的（TS、AVI）下载好了：服务器关了，从本机那一份放，和在线放时一样 */
async function engineKept() {
  const names = { 沙丘: ['沙丘 (2021)/沙丘.2021.1080p.ts', 'film.ts'], Arrival: ['Arrival (2016)/Arrival.2016.avi', 'film.avi'] };
  const app = new App(), dav = await new Dav(Object.fromEntries(Object.values(names).map(([n, f]) => [n, at(f)])), { auth: 'none' }).listen();
  await app.ask('find', { kind: 'webdav', address: dav.address });
  await app.ask('signin', { user: '', password: '' });
  const c = (await app.ask('catalog')).catalog, all = [];
  for (const [title, [, f]] of Object.entries(names)) await steps(app, `留在本机 ${f}`, async step => {
    const file = c?.movies.find(m => m.title === title)?.files[0], dir = at('kept-' + f);
    fs.rmSync(dir, { recursive: true, force: true });
    const live = await app.ask('open', { file, transcoding: true });
    step('在线读一遍');
    const want = live.url ? await packets(live.url) : live;
    step('下载');
    all.push([f, dir, want, await app.ask('keep', { file, dir, piece: 1_500_000 })]);
    if (live.token) await app.ask('close', { token: live.token });
  });
  dav.close();
  await Promise.all(all.map(([f, dir, want, k]) => steps(app, `从本机放 ${f}`, async step => {
    const o = await app.ask('kept', { dir, transcoding: true });
    step('读一遍');
    const p = o.url ? await packets(o.url) : { n: [] };
    // 重新编码的每次出来的字节不一定一样：只比有几包
    ok(k.whole && o.engine && p.n.length > 1 && p.n.join() === want.n?.join() && (f !== 'film.ts' || p.tracks.join() === want.tracks.join()) && !p.err, `服务器关了，从本机放 ${f}：和在线放时一样`, [k, o, p.n, want.n, p.err]);
  })));
  app.end();
}

async function kept() {
  const piece = 1_500_000, dir = n => { const d = at('kept-' + n); fs.rmSync(d, { recursive: true, force: true }); return d; };
  const enterQuietly = async (files, o) => {
    const app = new App(), dav = await new Dav(files, o).listen();
    await app.ask('find', { kind: 'webdav', address: dav.address });
    await app.ask('signin', dav.auth === 'none' ? { user: '', password: '' } : { user: dav.user, password: dav.pass });
    const c = (await app.ask('catalog')).catalog, of = t => c?.movies.find(m => m.title === t)?.files[0];
    return { app, dav, mkv: of('沙丘'), mp4: of('Arrival') };
  };
  const size = f => fs.statSync(at(f)).size;

  // 自己的服务器：Digest 每一截现算；记号、大小都对得上
  const a = await enterQuietly(FILES, { auth: 'digest', user: 'cuven', tag: 'v1' }), home = { mkv: dir('mkv'), mp4: dir('mp4') };
  for (const k of ['mkv', 'mp4']) {
    const r = await a.app.ask('keep', { file: a[k], dir: home[k], piece });
    ok(r.whole && r.got === Math.ceil(size('film.' + k) / piece) && !r.away, `下载 ${k}：一截不少`, r);
    const d = await a.app.ask('alike', { file: a[k], dir: home[k] }, 90_000);
    ok(d.different?.length === 0, `下载 ${k}：从本机读和从服务器读一模一样`, d);
  }
  ok(!a.dav.log.some(e => e.auth === 'Basic'), '下载：Digest 的密码不原样发出去');
  const saved = ['mkv', 'mp4'].map(k => fs.readFileSync(path.join(home[k], 'film.json'), 'utf8')).join();
  ok(!saved.includes(a.dav.pass) && !saved.includes('cuven') && !/https?:|127\.0/.test(saved), '下载：本机存的清单里没有口令、没有地址', saved);
  // 在线放一遍留着比；再从本机放：服务器开着也不碰它，关了照样
  const live = await a.app.ask('open', { file: a.mkv }), want = media_((await get(live.url)).text), lines = await Promise.all(want.map(s => cues(new URL(s.URI, live.url).href)));
  const asked = a.dav.log.length, first = await a.app.ask('kept', { dir: home.mkv });
  ok(first.how === 'remux' && a.dav.log.length === asked, '从本机放：服务器开着也不问它', [first, a.dav.log.slice(asked)]);
  a.dav.close();
  for (const k of ['mkv', 'mp4']) {
    const o = await a.app.ask('kept', { dir: home[k] }), p = o.url ? await packets(o.url) : { tracks: [] }, src = original[k];
    ok(o.how === (k === 'mkv' ? 'remux' : 'file') && p.tracks.length === src.tracks.length && src.tracks.every(t => p.tracks.includes(t)) && !p.err, `服务器关了，从本机放 ${k}：和原文件一包不差`, [o, p.n, src.n, p.err]);
    if (k === 'mp4') { ok(o.subtitles?.length === 2, '从本机放 mp4：旁边的两份字幕也在', o.subtitles); continue; }
    const got = media_((await get(o.url)).text), said = await Promise.all(got.map(s => cues(new URL(s.URI, o.url).href)));
    ok(got.length === 2 && JSON.stringify(got) === JSON.stringify(want) && JSON.stringify(said) === JSON.stringify(lines), '从本机放 mkv：字幕的名字、默认、每一句和在线放时一样', got);
  }
  a.app.end();

  // 网盘直链：用几次就作废，重新问、接着下；口令、令牌都不跟过去
  const b = await enterQuietly(FILES, { cdn: true }), far = dir('far');
  const r = await b.app.ask('keep', { file: b.mkv, dir: far, piece, headers: { 'X-Emby-Token': 'tok-9' } });
  const cdn = b.dav.log.filter(e => e.side === 'cdn');
  ok(r.whole && r.away && r.finds > 2 && r.said.every(s => s === '403 wrong') && r.got === r.pieces, '下载：直链作废了重新问，接着下，一截不重下', r);
  ok(cdn.length > r.pieces && !cdn.some(e => e.auth || e.cookie || e.token), '下载：口令、Cookie、令牌不带给别的主机', cdn.filter(e => e.auth || e.cookie || e.token).slice(0, 3));
  b.app.end(); b.dav.close();

  // 令牌另有一个头的：服务器只看 Authorization 也行，交给后台会话的就只带它
  const t = await enterQuietly(FILES, { auth: 'none' }), slim = dir('slim'), from = t.dav.log.length;
  const h = { Authorization: 'MediaBrowser Token="tok-9"', 'X-Emby-Token': 'tok-9' }, k = await t.app.ask('keep', { file: t.mkv, dir: slim, piece, headers: h });
  const sent = t.dav.log.slice(from).filter(e => e.url.endsWith('.mkv')).slice(-k.pieces);
  ok(k.whole && sent.length === k.pieces && sent.every(e => e.auth === 'MediaBrowser' && !e.token), '下载：只带标准的那个口令头', [k, sent.slice(0, 2)]);
  t.app.end(); t.dav.close();

  // 下到一半服务器上换了一份：一样大的看 ETag，大小变了的看大小；从头下，两份不混
  for (const [title, swap] of [['一样大', d => { d.tag = 'v2'; }], ['大小变了', d => { d.files = { ...d.files, [Object.keys(FILES)[0]]: at('film.mp4') }; }]]) {
    const c = await enterQuietly({ ...FILES }, { tag: 'v1' }), d = dir('swap');
    const half = await c.app.ask('keep', { file: c.mkv, dir: d, piece, limit: 3 });
    swap(c.dav);
    const rest = await c.app.ask('keep', { file: c.mkv, dir: d, piece }), now = fs.readFileSync(at(title === '一样大' ? 'film.mkv' : 'film.mp4'));
    const joined = () => { const v = path.join(d, rest.version); return Buffer.concat(fs.readdirSync(v).sort((x, y) => parseInt(x) - parseInt(y)).map(f => fs.readFileSync(path.join(v, f)))); };
    ok(!half.whole && half.got === 3 && rest.whole && rest.version !== half.version && rest.got === rest.pieces && joined().equals(now), `下到一半换了一份（${title}）：从头下，两份不混`, [half, rest]);
    c.app.end(); c.dav.close();
  }

  // 不认 Range 的：切不成几截，说下不了
  const n = await enterQuietly(FILES, { ranges: false });
  ok((await n.app.ask('keep', { file: n.mkv, dir: dir('whole'), piece })).error === 'unsupported no ranges', '下载：不认 Range 的下不了');
  n.app.end(); n.dav.close();
}

// ── 在线字幕：由片库服务去找、清洗，这边只报编号、指纹、片长、自己的字幕什么时候出 ──
/** 装的片库服务：subs 是列表，texts 是「语言代码 → 整份 VTT」，late：头几次说还在下载 */
class Finder {
  constructor(o) { Object.assign(this, { subs: [], texts: {}, late: 0, code: 200, slow: 0, log: [] }, o); }
  async listen() {
    this.s = http.createServer(async (q, r) => {
      const u = new URL(q.url, 'http://x'), parts = [];
      for await (const c of q) parts.push(c);
      const e = { path: u.pathname, q: Object.fromEntries(u.searchParams), method: q.method, body: parts.length ? JSON.parse(Buffer.concat(parts)) : null, raw: q.url + JSON.stringify(q.headers) + Buffer.concat(parts) };
      this.log.push(e);
      const say = (code, body) => { r.writeHead(code, { 'Content-Type': 'application/json' }); r.end(typeof body === 'string' ? body : JSON.stringify(body)); };
      if (this.code !== 200) return say(this.code, { error: 'not found' });
      if (e.path === '/api/subs/ext') { await new Promise(f => setTimeout(f, this.slow)); return say(200, { subs: this.subs, pending: false }); }
      if (e.path !== '/api/subs/ext/vtt') return say(404, {});
      if (this.late-- > 0) return say(404, { error: 'none', pending: true });
      const t = this.texts[e.q.lang || ''];
      return t ? say(200, t) : say(404, { error: 'none', pending: false });
    });
    await new Promise(f => this.s.listen(0, '127.0.0.1', f));
    this.url = `http://127.0.0.1:${this.s.address().port}`;
    return this;
  }
  get lists() { return this.log.filter(e => e.path === '/api/subs/ext'); }
  get gets() { return this.log.filter(e => e.path === '/api/subs/ext/vtt'); }
  close() { this.s.close(); this.s.closeAllConnections?.(); }
}
const vttOf = list => 'WEBVTT\n\n' + list.map(([a, b, t]) => { const c = s => new Date(s * 1000).toISOString().slice(11, 23); return `${c(a)} --> ${c(b)}\n${t}\n`; }).join('\n');
const MAIN = { id: '', srclang: 'zh-Hans', label: '简体中文-(智能)', main: true, ready: true }, NET = LINES.map(([a, b], i) => [a, b, `网上找来的第 ${i + 1} 句，已经洗干净了`]);
/** OpenSubtitles 的文件指纹 */
const print = f => { const b = fs.readFileSync(f); let h = BigInt(b.length); for (const p of [b.subarray(0, 65536), b.subarray(b.length - 65536)]) for (let i = 0; i < 65536; i += 8) h += p.readBigUInt64LE(i); return (h & 0xffffffffffffffffn).toString(16).padStart(16, '0'); };
async function online() {
  const main = MAIN, one = (id, srclang, label) => ({ id, srclang, label: `${label}-(智能)` }), menu = async u => media_((await get(u)).text).map(s => `${s.LANGUAGE} ${s.NAME} ${s.DEFAULT}`);
  const app = new App(), dav = await new Dav(FILES).listen(), f = await enter(app, dav, '在线字幕');
  const about = { tmdb: 438631, name: '沙丘.2021.1080p.BluRay.x264.mkv', duration: 36 };

  // MKV：自带英文、旁边一份简体。找来的中文排在前面、默认打开；旁边的成了备用；已经有的语言不再列
  let s = await new Finder({ late: 2, texts: { '': vttOf(NET), fr: vttOf(LINES.map(([a, b], i) => [a, b, `Bonjour ${i + 1}`])) },
    subs: [main, one('en', 'en', '英语'), one('zh-tw', 'zh-Hant', '繁体中文'), one('fr', 'fr', '法语'), one('pt-br', 'pt-BR', '葡萄牙语（巴西）'), { id: 'xx' }, { srclang: 'de', label: '德语' }] }).listen();
  let o = await app.ask('open', { file: f.mkv, online: { url: s.url, ...about } });
  ok((await menu(o.url)).join() === 'en 英语 NO,zh-Hans 简体中文-(智能) YES,zh-Hans 简体中文（备用） NO,zh-Hant 繁体中文-(智能) NO,fr 法语-(智能) NO,pt-BR 葡萄牙语（巴西）-(智能) NO', '在线字幕：菜单的先后、默认', await menu(o.url));
  const list = media_((await get(o.url)).text), text = i => cues(new URL(list[i].URI, o.url).href);
  ok(near((await text(1)).cues, NET), '在线字幕：那边还在下载时再来取，内容、时间都对', (await text(1)).cues.slice(0, 3));
  ok(near((await text(2)).cues, LINES) && near((await text(0)).cues, OWN), '旁边的、自带的照样在');
  ok(s.gets.length === 3 && s.gets.every(e => !e.q.lang) && s.lists.length === 1, '只取默认的那条，取到了不再取', s.log.map(e => [e.path, e.q.lang]));
  ok((await text(4)).cues.length === LINES.length && s.gets.length === 4 && s.gets[3].q.lang === 'fr', '别的语言：选了才去取', s.gets.map(e => e.q.lang));
  const q = s.lists[0].q, want = { kind: 'movie', id: '438631', hash: print(at('film.mkv')), dur: '36', rel: 'bluray' };
  ok(JSON.stringify(q) === JSON.stringify(want), '在线字幕：报的是编号、指纹、片长、哪一种片源', { q, want });
  ok(s.gets.every(e => e.q.fps === '23.976' && e.q.hash === want.hash), '取的时候再加上帧率', s.gets[0].q);
  ok(!s.log.some(e => /沙丘|Dune|x264|1080p|\.mkv|%E6%B2%99/i.test(decodeURIComponent(e.raw)) || e.raw.includes(new URL(dav.address).port) || e.raw.includes(dav.pass)), '在线字幕：服务器地址、文件名、口令都没有发出去', s.log[0].raw);
  await app.ask('close', { token: o.token });

  // 服务还没有这个功能、连不上：和没有在线字幕时一样
  for (const [t, x] of [['没有这个功能', await new Finder({ code: 404 }).listen()], ['连不上', { url: 'http://127.0.0.1:9', close() {} }]]) {
    o = await app.ask('open', { file: f.mkv, online: { url: x.url, ...about } });
    ok((await menu(o.url)).join() === 'en 英语 NO,zh-Hans 简体中文 YES', `在线字幕：${t}，照旧`, await menu(o.url));
    x.close();
  }
  // 答得慢的不拖住开播
  const slow = await new Finder({ slow: 9000, subs: [main] }).listen(), t0 = Date.now();
  o = await app.ask('open', { file: f.mkv, online: { url: slow.url, ...about } });
  ok(Date.now() - t0 < 4500 && (await menu(o.url)).join() === 'en 英语 NO,zh-Hans 简体中文 YES', '在线字幕：答得慢的不等', [Date.now() - t0, await menu(o.url)]);
  slow.close(); s.close();

  // MP4：中文那条做成文件里的轨道；别的语言不列
  s = await new Finder({ subs: [main, one('fr', 'fr', '法语')], texts: { '': vttOf(NET) } }).listen();
  o = await app.ask('open', { file: f.mp4, online: { url: s.url, tmdb: 329865, name: '', duration: 36 } });
  const tracks = async u => (JSON.parse((await sh('ffprobe', ['-v', 'error', '-show_streams', '-select_streams', 's', '-of', 'json', u])).out || '{}').streams || []).map(x => `${x.tags.language} ${x.disposition.default}`).join();
  ok(await tracks(o.url) === 'zho 1,eng 0,zho 0' && s.gets.length === 1, 'MP4：找来的中文成了轨道、默认打开', [await tracks(o.url), s.gets.length]);
  ok((await sh('ffmpeg', ['-v', 'error', '-i', o.url, '-map', '0:s:0', '-f', 'webvtt', '-'])).out.includes(NET[5][2]), 'MP4：内容对');
  s.close();

  // 一条字幕都没有、也没有中文：开英文那条
  const bare = at('bare.mkv');
  if (!fs.existsSync(bare)) await sh('ffmpeg', ['-v', 'error', '-y', '-i', at('film.mkv'), '-map', '0:v', '-map', '0:a:0', '-c', 'copy', bare]);
  s = await new Finder({ subs: [one('ja', 'ja', '日语'), one('en', 'en', '英语')], texts: { en: vttOf(OWN) } }).listen();
  const d2 = await new Dav({ 'b.mkv': bare, 'b.mp4': at('film.mp4') }, { auth: 'none' }).listen();
  o = await app.ask('raw', { url: d2.address + '/b.mkv', online: { url: s.url, imdb: 'tt1160419', season: 2, episode: 3, name: 'Show.S02E03.WEB-DL.EXTENDED.mkv' } });
  ok((await menu(o.url)).join() === 'ja 日语-(智能) NO,en 英语-(智能) YES', '一条字幕都没有的：默认开英文', await menu(o.url));
  ok(JSON.stringify(s.lists[0].q) === JSON.stringify({ kind: 'tv', imdb: 'tt1160419', s: '2', e: '3', hash: print(bare), rel: 'web,extended' }), '一集：季、集', s.lists[0].q);
  o = await app.ask('raw', { url: d2.address + '/b.mp4', online: { url: s.url, tmdb: 1 } });
  ok(await tracks(o.url) === 'eng 1', '一条字幕都没有的 MP4：也一样', await tracks(o.url));
  s.close();

  // 自己的字幕够多：把每句什么时候报过去，好对齐；只有时刻，没有字
  const talk = at('talk.mkv'), many = Array.from({ length: 60 }, (_, i) => [i * 0.55 + 0.2, i * 0.55 + 0.6, `Secret words ${i + 1}`]);
  if (!fs.existsSync(talk)) {
    fs.writeFileSync(at('talk.srt'), srt(many));
    await sh('ffmpeg', ['-v', 'error', '-y', '-i', at('film.mkv'), '-i', at('talk.srt'), '-map', '0:v', '-map', '0:a:0', '-map', '1:s', '-c', 'copy', '-metadata:s:s:0', 'language=eng', talk]);
  }
  s = await new Finder({ subs: [main], texts: { '': vttOf(NET) } }).listen();
  d2.files['t.mkv'] = talk;
  o = await app.ask('raw', { url: d2.address + '/t.mkv', online: { url: s.url, tmdb: 1 } });
  const two = media_((await get(o.url)).text);
  await cues(new URL(two[1].URI, o.url).href);
  const b = s.gets[0];
  ok(b.method === 'POST' && b.q.own === '1' && Object.keys(b.body).sort().join() === 'e,s' && b.body.s.length === 60 && many.every(([x, y], i) => Math.abs(b.body.s[i] - x * 1000) < 15 && Math.abs(b.body.e[i] - y * 1000) < 15) && !b.raw.includes('Secret'),
    '自己的字幕每句什么时候：报过去对齐，没有字', b && { q: b.q, s: b.body?.s?.slice(0, 4), e: b.body?.e?.slice(0, 4), n: b.body?.s?.length });

  // 找过、没有能用的：空着，不一遍遍问
  s.texts = {};
  o = await app.ask('raw', { url: d2.address + '/t.mkv', online: { url: s.url, tmdb: 1 } });
  const before = s.gets.length, empty = await cues(new URL(media_((await get(o.url)).text)[1].URI, o.url).href);
  ok(!empty.cues.length && s.gets.length === before + 1, '没有能用的：空着，只问一次', [empty.cues.length, s.gets.length - before]);

  // 打开详情页：只查目录
  ok((await app.ask('warm', { online: { url: s.url, tmdb: 9 } })).ready === true && JSON.stringify(s.lists.at(-1).q) === JSON.stringify({ kind: 'movie', id: '9', warm: '1' }), '详情页：只报编号', s.lists.at(-1).q);
  const n = s.log.length;
  ok((await app.ask('warm', { online: { url: s.url } })).ready === false && s.log.length === n, '认不出是哪一部：不问');
  // 下载好的：找来的中文也存着一份。没有网、服务器移除了，菜单里照样有、照样默认打开，不再去问
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-online-'));
  for (const [file, name] of [[f.mkv, 'mkv'], [f.mp4, 'mp4']]) {
    const at = path.join(dir, name);
    await app.ask('keep', { file, dir: at, piece: 1 << 20 });
    await app.ask('found', { dir: at, lang: 'zh-Hans', label: '简体中文-(智能)', text: vttOf(NET) });
    o = await app.ask('kept', { dir: at });
    if (name === 'mp4') { ok(await tracks(o.url) === 'zho 1,eng 0,zho 0', '下载好的 MP4：存着的在线字幕默认打开', await tracks(o.url)); continue; }
    ok((await menu(o.url)).join() === 'en 英语 NO,zh-Hans 简体中文-(智能) YES,zh-Hans 简体中文（备用） NO', '下载好的 MKV：存着的在线字幕排在前面、默认打开，旁边的是备用', await menu(o.url));
    const l = media_((await get(o.url)).text);
    ok(near((await cues(new URL(l[1].URI, o.url).href)).cues, NET) && near((await cues(new URL(l[2].URI, o.url).href)).cues, LINES), '内容都对');
  }
  fs.rmSync(dir, { recursive: true, force: true });
  s.close(); d2.close(); app.end(); dav.close();
}

/** 两种语言并成一条：影片里的两条、一条在里一条在外；跨着分段的那句两段里一样；没人选就不去取；时间对不上的只给中文 */
async function duet() {
  const app = new App(), unit = await app.ask('unit');
  ok(unit.passed > 50 && !unit.wrong?.length, '并字幕、对编号的小函数', unit.error ?? unit.wrong);
  // 每两秒一句，正好压着分段的边
  const say = Array.from({ length: 30 }, (_, i) => [i * 2 + 0.3, i * 2 + 2.1]);
  const zh = say.map(([a, b], i) => [a, b, `第 ${i + 1} 句：这是说话的内容`]), en = say.map(([a, b], i) => [a + 0.2, b + 0.1, `This is line number ${i + 1}`]);
  fs.writeFileSync(at('duo.zh.srt'), srt(zh)); fs.writeFileSync(at('duo.en.srt'), srt(en)); fs.writeFileSync(at('duo.far.srt'), srt(zh.map(([a, , t]) => [a + 1.92, a + 2.18, t])));
  const r = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24', '-f', 'lavfi', '-i', 'sine=440:sample_rate=48000', '-i', at('duo.en.srt'), '-i', at('duo.zh.srt'), '-t', '62', '-map', '0:v', '-map', '1:a', '-map', '2:s', '-map', '3:s',
    '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '48', '-c:a', 'aac', '-c:s', 'srt', '-metadata:s:a:0', 'language=eng', '-metadata:s:s:0', 'language=eng', '-metadata:s:s:1', 'language=chi', '-metadata:s:s:1', 'title=简体', at('duo-raw.mkv')]);
  // 索引里要写着每句字幕在哪儿：mkvmerge 才写
  const m = r.code ? r : await sh('mkvmerge', ['-q', '-o', at('duo.mkv'), at('duo-raw.mkv')]), one = m.code ? m : await sh('mkvmerge', ['-q', '-o', at('duo-en.mkv'), '-s', '2', at('duo-raw.mkv')]);
  if (m.code === 'ENOENT') { app.end(); return; }
  ok(m.code === 0 && one.code === 0, '双语：样片做得出来', [m.err, m.out, one.out]);
  const dav = await new Dav({ 'both.mkv': at('duo.mkv'), 'en.mkv': at('duo-en.mkv'), 'zh.srt': at('duo.zh.srt'), 'far.srt': at('duo.far.srt'), 'en.srt': at('duo.en.srt'), 'film.mp4': at('film.mp4') }, { auth: 'none' }).listen();
  const menu = async u => media_((await get(u)).text), sub = (n, lang) => ({ url: `${dav.address}/${n}`, ext: 'srt', lang }), names = l => l.map(s => `${s.LANGUAGE} ${s.NAME} ${s.DEFAULT}`).join();
  const whole = c => c.length === 30 && c.every((x, i) => Math.abs(x[0] - zh[i][0]) < 0.01 && Math.abs(x[1] - zh[i][1]) < 0.01 && x[2] === `${zh[i][2]}\n${en[i][2]}`);
  let o = await app.ask('raw', { url: dav.address + '/both.mkv' }), l = o.error ? [] : await menu(o.url);
  ok(names(l) === 'en 英语 NO,zh-Hans 简体 YES,mul 简体中文 + English NO', '双语：影片里的两条', o.error ?? l);
  let c = l[2] ? (await cues(new URL(l[2].URI, o.url).href)).cues : [];
  ok(whole(c), '双语：时间照中文的，中文在上，跨段的两段里一样', c.slice(0, 4));
  o = await app.ask('raw', { url: dav.address + '/en.mkv', subtitles: [sub('zh.srt', 'zh-Hans')] }); l = o.error ? [] : await menu(o.url);
  ok(names(l) === 'en 英语 NO,zh-Hans 简体中文 YES,mul 简体中文 + English NO', '双语：一条在影片里，一条在旁边', o.error ?? l);
  ok(!dav.log?.some(e => /zh\.srt/.test(e.url ?? e.path ?? '')), '双语：没人选就不去取');
  c = l[2] ? (await cues(new URL(l[2].URI, o.url).href)).cues : [];
  ok(whole(c), '双语：里外各一条', c.slice(0, 4));
  o = await app.ask('raw', { url: dav.address + '/en.mkv', subtitles: [{ ...sub('far.srt', 'zh-Hans') }] }); l = o.error ? [] : await menu(o.url);
  c = l[2] ? (await cues(new URL(l[2].URI, o.url).href)).cues : [];
  ok(l.length === 3 && c.length > 25 && c.every(x => /^第 \d+ 句：这是说话的内容$/.test(x[2])), '双语：时间对不上的只给中文', [l.length, c.slice(0, 3)]);
  // MP4：两份都在手上了才有
  o = await app.ask('raw', { url: dav.address + '/film.mp4', subtitles: [sub('zh.srt', 'zh-Hans'), sub('en.srt', 'en')] });
  const s = JSON.parse((await sh('ffprobe', ['-v', 'error', '-show_streams', '-of', 'json', o.url])).out || '{}').streams?.filter(x => x.codec_type === 'subtitle').map(x => x.tags?.language) ?? [];
  const t = (await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-i', o.url, '-map', '0:s:2', '-f', 'srt', '-'])).out;
  ok(s.join() === 'zho,eng,mul' && /第 1 句：这是说话的内容\r?\nThis is line number 1/.test(t), '双语：MP4 多一条轨', o.error ?? [s, t.slice(0, 200)]);
  app.end(); dav.close();
}

const reading = () => ahead({ App, ok, sh, at, get, VX }), joined = () => fusion({ App, Dav, ok, sh, at, get, steps });
if (process.env.EXTERNAL_ONLY === 'ahead') { await part(reading); finish(); }
if (process.env.EXTERNAL_ONLY === 'duet') { await part(duet); finish(); }
if (process.env.EXTERNAL_ONLY === 'heads') { await part(heads); finish(); }
if (process.env.EXTERNAL_ONLY === 'tracks') { await part(tracks); finish(); }
if (process.env.EXTERNAL_ONLY === 'online') { await part(online); finish(); }
if (process.env.EXTERNAL_ONLY === 'refused') { await part(refused); finish(); }
if (process.env.EXTERNAL_ONLY === 'discs') { if (VX) await part(discs); finish(); }
if (process.env.EXTERNAL_ONLY === 'layers') { if (VX) await part(layers); finish(); }
if (process.env.EXTERNAL_ONLY === 'fusion') { if (VX) await part(joined); finish(); }
if (!['engine', 'copies'].includes(process.env.EXTERNAL_ONLY)) {
  await Promise.all([basic, digest, redirect].map(part));
  await Promise.all([rough, odd, post, relay, online, refused].map(part));
  await part(kept);
  await part(tracks);
  await part(duet);
  await part(heads);
  await part(reading);
  if (LIB) await part(sound);
}
if (VX) { if (process.env.EXTERNAL_ONLY !== 'copies') { await part(engine); await part(discs); await part(layers); await part(joined); } await part(engineKept); }
if (MAC) await Promise.all([certificate, rich].map(part));
if (MAC) await part(slow);
finish();
