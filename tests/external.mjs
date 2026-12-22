// 外接影片从连上服务器到放完的整条路（ios/Cuven/External/）：
//   SWIFTC=/路径/swiftc node tests/external.mjs
// 把 App 里那几个文件和一个小程序（external/main.swift）一起编，本机代理换成它自己的；WebDAV 服务器由 external/dav.mjs 装。
// 查的是：登录（Basic、Digest）、口令不外泄、跳到网盘直链、传一半断掉、原文件和放出来的一帧不差、外挂字幕、拖动进度、服务器转码那条路的字幕。
// 在 Mac 上跑时，每一样再用系统的播放器（AVPlayer）放一遍，另外多查自签证书和 HEVC HDR10：这些 Linux 上没有。
// 各家服务器的目录、认名字、Emby / Jellyfin 的接口、MKV 和 MP4 的细节各有自己的测试。没有 swiftc 或 ffmpeg 就跳过。
//   EXTERNAL_DIR：样片放哪儿（默认临时目录，跑完删掉），下次接着用；EXTERNAL_BIN：用编好的小程序，不重编
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { execFile, spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { Dav } from './external/dav.mjs';

const MAC = process.platform === 'darwin';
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
  const sources = [...list(EXT).filter(f => !(MAC ? /External(Playback|Shelf|Store)\.swift$/ : /External(Playback|Route|Shelf|Store)\.swift$/).test(f)), ...list(path.join(EXT, 'Remux')), ...list(path.join(HERE, 'external'))];
  const r = await sh(swiftc, ['-swift-version', '5', '-Onone', '-module-name', 'external', '-module-cache-path', at('mc'), '-o', bin, ...sources], 300_000);
  ok(r.code === 0, '编得过', r.err.split('\n').filter(l => /error:/.test(l)).slice(0, 6));
  if (r.code !== 0) finish();
}
const srt = list => list.map(([a, b, t], i) => { const c = s => new Date(s * 1000).toISOString().slice(11, 23).replace('.', ','); return `${i + 1}\r\n${c(a)} --> ${c(b)}\r\n${t}\r\n`; }).join('\r\n');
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
    sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', ...x264, '-c:a', 'ac3', '-f', 'hls', '-hls_time', '4', '-hls_playlist_type', 'vod', '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', 'fm-init.mp4', '-hls_segment_filename', at('fm%d.m4s'), at('fm.m3u8')]),
    ...!MAC ? [] : [
      // 没有字幕、三种音轨、10 位的 HDR10；和手机拍的那种 MOV
      sh('ffmpeg', [...base, '-map', '0:v', '-map', '1:a', '-map', '2:a', '-map', '1:a', '-c:v', 'libx265', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p10le', '-b:v', '3M', '-g', '48',
        '-color_primaries', 'bt2020', '-color_trc', 'smpte2084', '-colorspace', 'bt2020nc', '-x265-params', 'log-level=error:pools=2:hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400',
        '-c:a:0', 'eac3', '-ac:a:0', '6', '-c:a:1', 'flac', '-c:a:2', 'aac', '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=jpn', '-metadata:s:a:2', 'language=fre', at('hdr.mkv')]),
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
  constructor() {
    // Mac 上按中文系统来：轨道的名字是系统按系统语言起的
    this.p = spawn(bin, MAC ? ['-AppleLanguages', '(zh-Hans)'] : [], { stdio: ['pipe', 'pipe', 'ignore'], env: clean });
    this.n = 0; this.wait = new Map();
    readline.createInterface({ input: this.p.stdout }).on('line', l => { let j; try { j = JSON.parse(l); } catch { return; } this.wait.get(j.id)?.(j); this.wait.delete(j.id); });
    this.p.on('exit', (c, s) => { this.dead = `exit ${c} ${s}`; for (const f of this.wait.values()) f({ error: this.dead }); });
  }
  ask(op, o = {}, wait = 45_000) {
    const id = ++this.n;
    return new Promise(r => {
      if (this.dead) return r({ error: this.dead });
      const t = setTimeout(() => { this.wait.delete(id); r({ error: 'no answer' }); }, wait);
      this.wait.set(id, j => { clearTimeout(t); r(j); });
      this.p.stdin.write(JSON.stringify({ op, id, ...o }) + '\n');
    });
  }
  end() { this.p.stdin.end(); }
}

/** 每条轨道一包一包的内容：原文件的和放出来的该一样 */
async function packets(url) {
  const r = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-i', url, '-map', '0:v', '-map', '0:a', '-c', 'copy', '-f', 'framehash', '-hash', 'md5', '-']);
  const by = new Map();
  for (const l of r.out.split('\n')) { if (!l || l[0] === '#') continue; const c = l.split(',').map(s => s.trim()); by.set(c[0], [...(by.get(c[0]) || []), c[5]]); }
  return { tracks: [...by.values()].map(t => t.join()), n: [...by.values()].map(t => t.length), err: r.err.replace(/^.*(Can't support the subtitle|webvtt).*$/gm, '').trim() };
}
const get = async (u, o) => { const r = await fetch(u, o), b = Buffer.from(await r.arrayBuffer()); return { code: r.status, type: r.headers.get('content-type'), b, text: b.toString() }; };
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
const NAMES = { zh: '中文', 'zh-Hans': '简体中文', en: '英语', ja: '日语', fr: '法语', und: '未知语言', '': '未知' };
async function watch(app, url, title, { audio = [''], subs = {}, size = '960,540' } = {}) {
  if (!MAC) return;
  const [one, two = one] = Object.keys(subs);
  const steps = [{ play: 5, subtitle: one }, { seek: 20, play: 4.5, audio: audio[1] }, { seek: 8.3, play: 4.5, subtitle: two }];
  const mine = turn.then(() => app.ask('screen', { url, steps }, 150_000));
  turn = mine.catch(() => {});
  const r = await mine, t = `AVPlayer ${title}`;
  if (process.env.EXTERNAL_LOUD) console.log(t, JSON.stringify(r));
  ok(r.ready && !r.error, `${t}：肯放`, r);
  if (!r.ready) return;
  ok(Math.abs(r.duration - 36) < 0.3 && r.size?.join() === size, `${t}：时长、画面大小对`, [r.duration, r.size]);
  ok(!r.errors.length, `${t}：一条错误都没记`, r.errors);
  ok(r.audible.length === audio.length && audio.every(l => r.audible.some(a => a.lang.startsWith(l) && a.playable)), `${t}：音轨都在，都放得了`, r.audible);
  // MP4 里每条字幕，系统都另列一条「只出强制字幕」的，App 不列它
  const legible = r.legible.filter(a => !a.forced);
  ok(legible.length === Object.keys(subs).length && Object.keys(subs).every(l => legible.some(a => a.lang.startsWith(l))), `${t}：字幕都在`, r.legible);
  ok([...r.audible, ...legible].every(a => a.name === NAMES[a.lang]), `${t}：轨道的名字`, [...r.audible, ...legible].map(a => [a.lang, a.name]));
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
        const c = new AbortController(), r = await fetch(u, { signal: c.signal }).catch(() => null);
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
  const app = new App(), dav = await new Dav(FILES, { cdn: true }).listen(), t = '网盘直链';
  const f = await enter(app, dav, t);
  const o = await plays(app, dav, f.mkv, 'mkv', t);
  await plays(app, dav, f.mp4, 'mp4', t);
  await watch(app, o.url, t, { audio: ['zh', 'en'], subs: { zh: LINES, en: OWN } });
  const far = dav.log.filter(e => e.side === 'cdn');
  ok(far.length > 4 && !far.some(e => e.auth || e.cookie), `${t}：口令、Cookie 不带给别的主机`, far.slice(0, 3));
  ok(far.some(e => e.code === 403), `${t}：直链真的作废过`);
  app.end(); dav.close();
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

// ── 服务器转码那条路：字幕的时间跟着画面 ─────────────────────────
async function relay() {
  const secret = 'tok-123', seen = [];
  const s = http.createServer((q, r) => {
    const u = new URL(q.url, 'http://x'), n = path.basename(u.pathname);
    seen.push({ url: q.url, token: q.headers['x-emby-token'] });
    if (n === 'master.m3u8') {
      const k = u.searchParams.get('k');
      return r.end(`#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="theirs",URI="theirs.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=5000000,CODECS="avc1.42c01f,ac-3",SUBTITLES="subs"\n${k}.m3u8?api_key=${secret}&k=${k}\n#EXT-X-STREAM-INF:BANDWIDTH=5000000\nsecond.m3u8\n`);
    }
    const f = at(n);
    if (!fs.existsSync(f)) { r.writeHead(404); return r.end(); }
    r.end(fs.readFileSync(f));
  });
  await new Promise(r => s.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${s.address().port}`, app = new App();
  await Promise.all([['ts', 900_000], ['fm', 0]].map(async ([k, want]) => {
    const o = await app.ask('raw', { transcode: `${base}/videos/7/master.m3u8?k=${k}&ApiKey=${secret}`, headers: { 'X-Emby-Token': secret }, duration: 36, subtitles: [{ url: `${base}/en.srt`, ext: 'srt', lang: 'en' }, { url: `${base}/gbk.srt`, ext: 'srt' }] });
    ok(!o.error && o.how === 'server', `转码 ${k}：打得开`, o);
    if (o.error) return;
    const m = (await get(o.url)).text, subs = media_(m);
    ok(!m.includes(secret) && !m.includes('second') && !m.includes('theirs'), `转码 ${k}：令牌不进列表，只留第一档，字幕换成我们的`, m);
    ok(subs.map(x => `${x.LANGUAGE} ${x.DEFAULT}`).join() === 'en NO,zh-Hans YES' && /SUBTITLES="sub"/.test(m) && !/SUBTITLES="subs"/.test(m), `转码 ${k}：字幕列对了`, m);
    const [p, c] = await Promise.all([packets(o.url), cues(new URL(subs[1].URI, o.url).href)]);
    ok(p.n.length === 2 && p.n[0] > 800 && !p.err, `转码 ${k}：放得完`, p.n.concat(p.err.slice(0, 200)));
    ok(near(c.cues, LINES) && Math.abs(c.clock - want) <= 9000, `转码 ${k}：字幕一句不差，时间跟着画面`, [c.clock, c.cues.slice(0, 2)]);
    await watch(app, o.url, `转码 ${k}`, { subs: { zh: LINES, en: THERE } });
  }));
  ok(seen.filter(e => !/srt/.test(e.url)).every(e => e.token === secret), '转码：令牌放在请求头里', seen.filter(e => e.token !== secret).slice(0, 3));
  app.end(); s.closeAllConnections(); s.close();
}

// ── 只在 Mac 上 ──────────────────────────────────────────────────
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
  const app = new App(), dav = await new Dav({ '电影/Tenet (2020)/Tenet.2020.2160p.HDR.HEVC.mkv': at('hdr.mkv'), '电影/Home (2019)/Home.2019.mov': at('phone.mov') }).listen();
  await app.ask('find', { kind: 'webdav', address: dav.address });
  await app.ask('signin', { user: dav.user, password: dav.pass });
  const c = (await app.ask('catalog')).catalog, of = t => c?.movies.find(m => m.title === t)?.files[0];
  const o = await app.ask('open', { file: of('Tenet') }), m = await app.ask('open', { file: of('Home') });
  ok(o.index?.range === 'PQ' && o.index.audio.map(a => a.mode).join() === 'copy,copy,copy', 'HDR10：认得出来，三条音轨都原样放', o);
  ok(m.how === 'file' && /file\.mov$/.test(m.url), 'MOV：原样放', m);
  // 没有 HDR 屏幕的 Mac 不肯放只有 HDR 一档的（-11868；手机都放得了）：主列表里不写 VIDEO-RANGE 再放，查的是分段和三种音轨
  const sdr = http.createServer(async (q, r) => {
    const x = await get(new URL('.' + q.url, o.url));
    r.writeHead(x.code, { 'Content-Type': x.type });
    r.end(q.url.endsWith('master.m3u8') ? x.text.replace(/,VIDEO-RANGE=\w+/g, '') : x.b);
  });
  await new Promise(r => sdr.listen(0, '127.0.0.1', r));
  await watch(app, `http://127.0.0.1:${sdr.address().port}/master.m3u8`, 'HDR10', { audio: ['en', 'ja', 'fr'] });
  await watch(app, m.url, 'MOV');
  app.end(); dav.close(); sdr.closeAllConnections(); sdr.close();
}

await Promise.all([basic(), digest(), redirect()]);
await Promise.all([rough(), odd(), relay()]);
if (MAC) await Promise.all([certificate(), rich()]);
finish();
