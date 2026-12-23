// Emby / Jellyfin 客户端（ios/Cuven/External/EmbyClient*.swift、ExternalAddress.swift）：把 Swift 那几份真的编出来跑。
// 不连服务器的部分用录下来的回应和假的服务器（tests/emby/main.swift）；给了 EMBY_URL / JELLYFIN_URL 就再对着真的服务器走一遍：
//   tests/emby/start-jellyfin.sh <目录>、start-emby.sh <目录> 起好服务器、打印出要的那几个环境变量；
//   node tests/emby/remote.mjs <目录>/library/raw 是 .strm 指的那台
// 用法：node tests/emby.mjs；SWIFTC 指定 swiftc；LIBRARY=<目录>/library/media 时连加片、删片一起测；RECORD=1 重录离线用的回应。找不到 swiftc 就跳过
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url)), IOS = path.join(HERE, '../ios/Cuven');
const has = (c, a) => spawnSync(c, a).status === 0;
const swiftc = [process.env.SWIFTC, 'swiftc'].filter(Boolean).find(c => has(c, ['--version']));
if (!swiftc) { console.log('emby: 找不到 swiftc，跳过'); process.exit(0); }

const DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-emby-'));
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x)?.slice(0, 900) : ''); } };

// ── 编出来 ───────────────────────────────────────────────────────
/** 从源码里找出一个声明从哪儿到哪儿 */
function span(s, head) {
  const i = s.indexOf(head);
  if (i < 0) throw new Error('找不到 ' + head);
  let n = 0, j = s.indexOf('{', i);
  for (; j < s.length; j++) { if (s[j] === '{') n++; else if (s[j] === '}' && --n === 0) break; }
  return [i, j + 1];
}
const cut = (file, head) => { const s = fs.readFileSync(path.join(IOS, file), 'utf8'); return s.slice(...span(s, head)) + '\n'; };
// 名字里补的规格，拿 App 自己认规格的那两处来验
let spec = cut('UI/DetailAbout.swift', 'struct MediaSpec');
const [a, b] = span(spec, 'static func series(');       // 这个要用到片库的类型
spec = spec.slice(0, a) + spec.slice(b);
fs.writeFileSync(path.join(DIR, 'App.swift'), 'import Foundation\nfunc L(_ s: String) -> String { s }\n' + cut('Core/FileName.swift', 'enum FileName') + cut('Core/FileName.swift', 'enum AutoTag') + spec);
const X = f => path.join(IOS, 'External', f), parts = fs.readdirSync(path.join(IOS, 'External')).filter(f => /^EmbyClient.*\.swift$/.test(f));
const built = spawnSync(swiftc, ['-swift-version', '5', '-o', path.join(DIR, 'emby'), ...['main', 'offline', 'live'].map(f => path.join(HERE, `emby/${f}.swift`)), path.join(DIR, 'App.swift'),
  X('ExternalModels.swift'), X('ExternalAddress.swift'), ...parts.map(X)], { encoding: 'utf8', env: { ...process.env, TMPDIR: DIR } });
if (built.status !== 0) { console.log(built.stderr || built.stdout); console.log('emby: 编不过'); process.exit(1); }

// ── 不连服务器的 ──────────────────────────────────────────────────
const off = spawnSync(path.join(DIR, 'emby'), ['offline', path.join(HERE, 'emby')], { encoding: 'utf8', timeout: 240000, maxBuffer: 1 << 26 });
const last = /^offline: (\d+) passed, (\d+) failed$/m.exec(off.stdout || '');
process.stdout.write((off.stdout || '').split('\n').filter(l => l.startsWith('✗')).map(l => l + '\n').join(''));
if (last) { pass += +last[1]; fail += +last[2]; } else ok(false, '离线的那部分没有走完', [off.status, off.signal, (off.stderr || '').slice(-600)]);

// ── 真的服务器 ────────────────────────────────────────────────────
function live() {
  const p = spawn(path.join(DIR, 'emby'), ['live'], { stdio: ['pipe', 'pipe', 'inherit'] }), wait = [];
  readline.createInterface({ input: p.stdout }).on('line', l => wait.shift()?.(JSON.parse(l)));
  p.on('exit', c => { for (const w of wait) w({ error: 'exit ' + c, requests: [] }); });
  return { go: c => new Promise(r => { wait.push(r); p.stdin.write(JSON.stringify(c) + '\n'); }), end: () => p.stdin.end() };
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
const get = async (u, headers = {}, more = {}) => { const r = await fetch(u, { headers, ...more }); return { status: r.status, headers: r.headers, url: r.url, body: Buffer.from(await r.arrayBuffer()) }; };
const streams = f => JSON.parse(spawnSync('ffprobe', ['-v', 'error', '-show_streams', '-of', 'json', f], { encoding: 'utf8' }).stdout || '{}').streams ?? [];

/** 转码的那一份：主列表、媒体列表、头和头两段，拼起来 ffprobe；列表里的最后一段也得拿得到 */
async function hls(E, master, headers, whole = true) {
  const m = await get(master, headers), text = m.body.toString(), lines = text.split('\n').map(l => l.trim());
  const media = new URL(lines.find(l => l && !l.startsWith('#')) ?? 'none', master).href, p = await get(media, headers), pl = p.body.toString();
  const map = /#EXT-X-MAP:URI="([^"]+)"/.exec(pl)?.[1], segs = pl.split('\n').map(l => l.trim()).filter(l => l && !l.startsWith('#')), parts = [];
  const list = (await E.go({ do: 'trim', list: pl })).value.split('\n').map(l => l.trim()).filter(l => l && !l.startsWith('#'));
  const lists = { media, text: pl, map: map && new URL(map, media).href, times: [...pl.matchAll(/#EXTINF:([\d.]+)/g)].map(x => +x[1]).slice(0, list.length) };
  if (!whole) return lists;
  for (const u of [map, ...segs.slice(0, 2)].filter(Boolean)) parts.push(await get(new URL(u, media).href, headers));
  // 最后两段挨着放；隔一会儿再要最后一段：Emby 4.7 正写着的那一段，催着要会给空的
  const tail = u => get(new URL(u, media).href, headers, { signal: AbortSignal.timeout(30000) }).then(r => r.status === 200 && r.body.length > 1000, () => false);
  if (list.length > 1) { await tail(list.at(-2)); await sleep(700); }
  const last = await tail(list.at(-1));
  const f = path.join(DIR, 'part.' + (map ? 'mp4' : 'ts'));
  fs.writeFileSync(f, Buffer.concat(parts.map(p => p.body)));
  const s = streams(f), v = s.find(s => s.codec_type === 'video'), a = s.find(s => s.codec_type === 'audio');
  return { ok: [m, p, ...parts].every(r => r.status === 200), info: lines.find(l => l.startsWith('#EXT-X-STREAM-INF')), subs: /TYPE=SUBTITLES/.test(text), ended: /ENDLIST/.test(pl), count: segs.length, last, cut: segs.length - list.length, mp4: !!map,
    video: v && [v.codec_name, v.codec_tag_string, v.color_transfer, v.side_data_list?.find(d => d.dv_profile)?.dv_profile].filter(Boolean).join(' '), audio: a && `${a.codec_name} ${a.channels}` };
}

/** 像播放器那样跳着放（EmbyFragments）：每一段的画面、声音各从影片的几秒起。film：原片，里面每到整两秒「嘀」一声——画面对着原片里同一帧看，声音对着「嘀」看 */
async function jumps(E, file, film) {
  // 换一次新的播放会话：前面取过的那些分段，服务器会从旧文件里给
  const s = (await E.go({ do: 'stream', as: 'v', name: 's', file })).value, h = await hls(E, s.transcode, s.headers, false);
  const n = h.times.length, order = [0, n >> 1, (n >> 1) + 1, 1, n - 1], packets = (f, t) => (spawnSync('ffprobe', ['-v', 'error', '-select_streams', t, '-show_entries', 'packet=pts_time,size', '-of', 'csv=p=0', f],
    { encoding: 'utf8', maxBuffer: 1 << 28 }).stdout ?? '').trim().split('\n').map(l => l.split(',').map(Number)).filter(x => x[0] >= -1 && x[1] > 0);
  const r = await E.go({ do: 'mend', as: 'v', name: 's', list: h.media, text: h.text, map: h.map, order, dir: DIR }), source = film ? packets(film, 'v') : [], out = [];
  for (const [k, i] of order.entries()) {
    const f = path.join(DIR, `mend${k}.mp4`), at = h.times.slice(0, i).reduce((a, b) => a + b, 0), v = packets(f, 'v'), a = packets(f, 'a'), one = { i, at, video: v[0]?.[0], audio: a[0]?.[0] };
    one.ok = !r.error && [one.video, one.audio].every(t => Math.abs(t - at) < 12);
    if (film && one.ok) {
      // 样片是一段接一段拼的，接缝上那个关键帧里的参数集会被服务器拿掉，大小就对不上了：换几帧再比
      const same = o => { const size = v.slice(o, o + 8).map(x => x[1]); return source.flatMap((x, j) => size.length === 8 && size.every((s, m) => source[j + m]?.[1] === s) ? [v[o][0] - x[0]] : []); };
      one.picture = [3, 14, 30].map(same).find(x => x.length)?.sort((x, y) => Math.abs(x) - Math.abs(y))[0];
      const b = spawnSync('ffmpeg', ['-v', 'error', '-i', f, '-map', '0:a:0', '-ac', '1', '-ar', '48000', '-f', 's16le', '-'], { maxBuffer: 1 << 28 }).stdout, x = new Int16Array(b.buffer.slice(b.byteOffset, b.byteOffset + (b.length & ~1)));
      let quiet = 0, j = 0; for (; j < x.length && !(Math.abs(x[j]) > 3000 && quiet > 24000); j++) quiet = Math.abs(x[j]) > 3000 ? 0 : quiet + 1;
      const t = one.audio + j / 48000; one.sound = t - Math.round(t / 2) * 2;
      one.ok = Math.abs(one.picture) < 0.05 && Math.abs(one.sound) < 0.06;
    }
    out.push(one); fs.rmSync(f, { force: true });
  }
  await E.go({ do: 'report', as: 'v', name: 's', event: 'stopped', converted: true, at: 0 });
  return out;
}

/** 重录离线用的回应（tests/emby/jellyfin.json、emby.json）：一行一个请求。只留客户端读的字段；令牌、编号换成假的 */
async function record(kind, E, root, env) {
  const KEEP = new Set(('Items TotalRecordCount Id Type Name OriginalTitle CollectionType Path Overview DateCreated PremiereDate ProductionYear CommunityRating RunTimeTicks IndexNumber IndexNumberEnd '
    + 'ParentIndexNumber ChildCount SeriesId SeriesName SeasonId LocationType IsPlaceHolder Genres GenreItems People Role PrimaryImageTag ProviderIds ImageTags BackdropImageTags MediaSources ItemId '
    + 'Container Size IsRemote Protocol VideoType MediaStreams DirectStreamUrl TranscodingUrl SupportsDirectPlay SupportsDirectStream Codec Index Width Height Channels VideoRangeType VideoRange '
    + 'ExtendedVideoType ExtendedVideoSubType Profile AudioSpatialFormat Title DisplayTitle Language IsDefault IsForced IsExternal IsTextSubtitleStream PlaySessionId ErrorCode ServerName Version '
    + 'ProductName AccessToken User MovieCount SeriesCount EpisodeCount').split(' '));
  const trim = (v, all) => Array.isArray(v) ? v.slice(0, 40).map(x => trim(x, all)) : v && typeof v === 'object'
    ? Object.fromEntries(Object.entries(v).filter(([k, x]) => (all || KEEP.has(k)) && x !== null && x !== false && !(Array.isArray(x) && !x.length && k !== 'Items')).map(([k, x]) => [k, trim(x, /^(ProviderIds|ImageTags)$/.test(k))])) : v;
  const tape = [], go = async c => { const r = await E.go({ ...c, as: 'r', tape: true }); tape.push(...r.tape); return r.value; };
  const { base } = await go({ do: 'identify', base: root, kind: 'emby' });
  const me = await go({ do: 'signin', kind, base, user: env.VIEWER_USER, pass: env.VIEWER_PASS, device: 'cuven-record' });
  await go({ do: 'libraries' });
  const cat = await go({ do: 'catalog' }), film = t => cat.movies.find(m => m.title === t).files[0], show = cat.shows.find(s => s.title === '人生切割术');
  await go({ do: 'episodes', show, season: show.seasons.find(s => s.number === 1) });
  for (const t of ['沙丘', 'Concert', 'Remote']) await go({ do: 'stream', name: 'r', file: film(t) });
  const token = /Token="([^"]+)"/.exec(me.headers.Authorization)[1], server = JSON.parse(tape.find(t => t.status === 200).body).Id, seen = new Set();
  const clean = t => t.replaceAll(token, 'TOKEN').replaceAll(me.user, 'USER').replaceAll(server, 'SERVER');
  const lines = tape.map(t => {
    const body = (() => { try { return trim(JSON.parse(t.body)); } catch { return t.body.slice(0, 60); } })();
    // 取原文件的和取转码的是同一个地址：记下是哪一种
    const what = /PlaybackInfo/.test(t.url) ? (t.converted ? ' converted' : ' original') : '';
    return clean(JSON.stringify([`${t.method} ${decodeURIComponent(t.url)}${what}`, t.status, body]));
  }).filter(l => !seen.has(l.split('",')[0]) && seen.add(l.split('",')[0]));
  fs.writeFileSync(path.join(HERE, `emby/${kind}.json`), '[\n' + lines.join(',\n') + '\n]\n');
  console.log(`· 录了 ${lines.length} 条 ${kind} 的回应`);
}

// 片库（tests/emby/make-library.sh）里该有的：片名 → 每份文件的名字
const FILMS = {
  沙丘: ['Dune (2021) [tmdbid-438631] - 2160p HDR HEVC DDP5.1.mkv', 'Dune (2021) [tmdbid-438631] - 1080p H.264 AAC 2.0.mp4'],
  'Blade Runner 2049': ['Blade.Runner.2049.2017.1080p.BluRay.DTS.x264-CUVEN.mkv'], Arrival: ['Arrival.2016.720p.BluRay.DTS.x264.mkv'], 流浪地球: ['流浪地球.2019 1080p HDR HEVC TrueHD 5.1.mkv'],
  Concert: ['Concert.2005.720p.HDTV.MPEG-2 DD2.0.mkv'], 'Old Film': ['Old.Film.1999.DVDRip.XviD-CUVEN 480p MP3 2.0.avi'], Small: ['Small.2022 720p AV1 Opus 2.0.mkv'], Heat: ['Heat (1995) 720p H.264 AAC 2.0.mp4'], Remote: null,
};
const SHOWS = { 人生切割术: { 0: 1, 1: 3, 2: 2 }, Dark: { 1: 2, 2: 1 }, Flat: { 1: 2 }, Chernobyl: { 1: 1 } };

async function server(kind, url, env) {
  const E = live(), n = s => `${kind}: ${s}`, jf = kind === 'jellyfin', other = jf ? 'emby' : 'jellyfin';
  const user = (as, who, device) => E.go({ do: 'signin', as, kind, base, user: env[who + '_USER'], pass: env[who + '_PASS'], device });
  const root = url.replace(/\/emby$/, '');
  let id = await E.go({ do: 'identify', base: root, kind });
  ok(!id.error && id.value.kind === kind && id.value.id && id.value.version, n('认得出'), id.error ?? id.value);
  if (id.error) return E.end();
  const base = id.value.base;
  ok(base === (jf ? root : root + '/emby'), n('地址'), base);
  id = await E.go({ do: 'identify', base: root + '/', kind: other });
  ok(id.value?.kind === kind && id.value.base === base, n('选错了种类也认得出'), id.error ?? id.value);
  const version = parseFloat(id.value?.version), slow = !jf && version < 4.9;        // 老的 Emby 封装十几秒的样片快得自己都反应不过来（报 500），片子长的没事
  console.log(`· ${kind} ${id.value?.version}`);
  ok((await E.go({ do: 'signin', as: 'x', kind, base, user: env.VIEWER_USER, pass: 'not this one' })).error === 'sign-in', n('口令不对'));

  const me = await user('v', 'VIEWER', 'cuven-test-v');
  ok(!me.error, n('登录'), me.error);
  if (me.error) return E.end();
  const libs = await E.go({ do: 'libraries', as: 'v' });
  ok(JSON.stringify(libs.value?.map(l => [l.name, l.type]).sort()) === JSON.stringify([['剧集', 'tvshows'], ['混合', 'mixed'], ['电影', 'movies']].sort()), n('媒体库（没有音乐）'), libs.error ?? libs.value);

  if (process.env.RECORD) await record(kind, E, root, env);

  // 清单
  const c = await E.go({ do: 'catalog', as: 'v' }), cat = c.value ?? { movies: [], shows: [] }, film = t => cat.movies.find(m => m.title === t), show = t => cat.shows.find(s => s.title === t);
  ok(!c.error, n('清单'), c.error);
  // 几个版本里哪个当头一份，各版本的服务器不一样
  const names = l => JSON.stringify([...l].sort());
  for (const [t, files] of Object.entries(FILMS)) ok(film(t) && (!files || names(film(t).files.map(f => f.name)) === names(files)), n('电影 ' + t), film(t)?.files.map(f => f.name) ?? '没有');
  ok(cat.movies.every(m => m.key && m.files.length && m.files[0].key === m.key && m.files.slice(1).every(f => f.key.startsWith(m.key + '~'))), n('编号的写法'), cat.movies.map(m => m.files.map(f => f.key)));
  ok(!film('Empty') && !cat.movies.some(m => m.title.includes('[')), n('空文件夹不算，片名里没有编号'), cat.movies.map(m => m.title));
  const dune = film('沙丘') ?? {};
  ok(dune.tmdb === 438631 && dune.imdb === 'tt1160419' && dune.year === 2021 && dune.original === 'Dune: Part One' && dune.director === 'Denis Villeneuve' && dune.rating === 7.8 && dune.genres?.join() === '科幻,冒险'
    && dune.overview?.startsWith('天赋异禀') && dune.people?.length === 12 && dune.people[0].name === 'Timothée Chalamet' && dune.people[0].role === 'Paul Atreides' && !!dune.images?.poster && !!dune.images?.backdrop && !!dune.images?.logo, n('沙丘的资料'), { ...dune, files: 0 });
  ok(film('Arrival')?.runtime === 12, n('片长'), film('Arrival')?.runtime);
  // 分在两块盘上的 Dark：有的版本不并，是两部各有一半（App 按 TMDB 编号归到一起）
  const halves = cat.shows.filter(s => s.title === 'Dark').length, all = 3 + halves;
  for (const [t, seasons] of Object.entries(SHOWS)) {
    const sum = {};
    for (const s of cat.shows.filter(s => s.title === t).flatMap(s => s.seasons)) sum[s.number] = (sum[s.number] ?? 0) + s.count;
    ok(JSON.stringify(sum) === JSON.stringify(seasons), n('剧 ' + t), sum);
  }
  ok(cat.shows.length === all && (halves === 1 || version < (jf ? 12 : 4.8)) && show('人生切割术')?.tmdb === 95396 && show('Dark')?.tmdb === 70523 && show('Chernobyl')?.year === 2019, n('剧的编号和年份'), cat.shows.map(s => [s.title, s.tmdb, s.year]));
  const p = c.progress ?? [];
  ok(p.at(-1) === 1 && p.every((v, i) => !i || v >= p[i - 1]), n('进度只往前走'), p);
  ok(cat.movies.every(m => /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/.test(m.added ?? '')), n('日期的写法'), cat.movies.map(m => m.added));
  // 刚改过东西的（两分钟内）会多取一次：等它安静下来
  const settle = async () => { for (let i = 0; ; i++) { const r = await E.go({ do: 'catalog', as: 'v', again: true }); if (r.error || i > 8 || r.same && r.requests.length < 4) return r; await sleep(20000); } };
  const again = await settle();
  ok(again.same && again.requests.length <= 3 && again.requests.every(q => q.bytes < 1000), n('没变过的只问三个小请求'), [again.error, again.same, again.requests?.map(q => [q.url.slice(0, 200), q.status, q.bytes])]);
  // 只选几个库
  for (const [names, m, s] of [[['电影'], cat.movies.length - 1, 0], [['剧集'], 0, all - 1], [['混合'], 1, 1], [['电影', '剧集'], cat.movies.length - 1, all - 1]]) {
    const r = await E.go({ do: 'catalog', as: 'v', name: names.join(), roots: libs.value.filter(l => names.includes(l.name)) });
    ok(r.value?.movies.length === m && r.value.shows.length === s, n('只收 ' + names), [r.error, r.value?.movies.length, r.value?.shows.length]);
  }
  ok((await E.go({ do: 'catalog', as: 'v', name: 'gone', roots: [{ id: '424242', name: '没有这个库', type: 'movies' }] })).error === 'not found', n('选的库没了'));

  // 每一季的集
  let eps = [];
  for (const s of cat.shows) for (const q of s.seasons) {
    const r = await E.go({ do: 'episodes', as: 'v', show: s, season: q });
    ok(r.value?.length === q.count && r.value.every((e, i) => !i || e.number > r.value[i - 1].number), n(`${s.title} 第 ${q.number} 季的集`), r.error ?? r.value?.map(e => [e.number, e.file.name]));
    eps.push(...(r.value ?? []).map(e => ({ ...e, show: s.title, season: q.number })));
  }
  const pilot = eps.find(e => e.show === '人生切割术' && e.season === 1 && e.number === 1);
  ok(pilot?.name === 'Good News About Hell' && pilot.overview === '马克升了职。' && pilot.file.name === 'Severance S01E01 720p H.264 DD5.1.mkv' && eps.filter(e => e !== pilot).every(e => !e.name), n('集的名字（没有资料的不给）'), eps.map(e => e.name));
  ok(eps.some(e => e.show === '人生切割术' && e.season === 2 && e.number === 2 && /E02-E03/.test(e.file.name)), n('两集一个文件的按头一集算'));

  // 图：不登录也取得到
  const images = [...cat.movies, ...cat.shows].flatMap(m => [...Object.values(m.images ?? {}), ...(m.seasons ?? []).map(s => s.poster).filter(Boolean)]).concat(eps.map(e => e.still).filter(Boolean));
  const bad = [];
  for (const u of images) { const r = await get(u); if (r.status !== 200 || !/^image\//.test(r.headers.get('content-type') ?? '') || r.body.length < 100) bad.push([r.status, u]); }
  ok(images.length >= 5 && !bad.length && !images.some(u => /api_?key|token/i.test(u)), n(`${images.length} 张图不登录就能取，地址里没有令牌`), bad.slice(0, 3));

  // 取流：两头各取几个字节；转码的那一份取头两段
  const HDR = /^hevc (hvc1|dvh1) smpte2084/, DV = p => jf && version >= 12 ? new RegExp(`^hevc (hvc1|dvh1) smpte2084 ${p}$`) : HDR;
  const want = (t, f) => t === '沙丘' ? /2160p/.test(f.name) ? HDR : /^h264/ : { 流浪地球: HDR, Oppenheimer: DV(8), Wicked: DV(5) }[t] ?? /^h264/;
  for (const m of cat.movies) for (const [i, f] of m.files.entries()) {
    const t = `${m.title}${i ? ' 第 2 份' : ''}`, r = await E.go({ do: 'stream', as: 'v', name: 's', file: f }), s = r.value;
    ok(!r.error && s.url && s.transcode, n('取流 ' + t), r.error ?? [!!s.url, !!s.transcode]);
    if (r.error) continue;
    const from = await get(s.url, { ...s.headers, Range: 'bytes=0-1023' }), size = +(from.headers.get('content-range') ?? '').split('/')[1], end = await get(s.url, { ...s.headers, Range: `bytes=${size - 100}-` });
    // 服务器记着的大小可能是旧的（文件换过、它还没重新读）：差得多才算不对
    ok(from.status === 206 && from.body.length === 1024 && end.status === 206 && end.body.length === 100 && (s.size == null || Math.abs(s.size - size) < 100), n('按 Range 取 ' + t), [from.status, end.status, s.size, size]);
    if (t !== 'Remote') ok(s.size === f.size && Math.abs(s.duration - (['Arrival', 'Concert'].includes(t) ? 720 : 20)) < 1, n('大小和时长 ' + t), [s.size, f.size, s.duration]);
    const h = await hls(E, s.transcode, s.headers);
    if (!slow || m.runtime) ok(h.ok && h.ended && !h.subs && h.count > 1 && want(m.title, f).test(h.video ?? '') && /^(aac|ac3|eac3) /.test(h.audio ?? '') && h.last && h.cut === (!jf && h.mp4 ? 1 : 0), n('转码的那一份 ' + t), h);
    await E.go({ do: 'report', as: 'v', name: 's', event: 'stopped', converted: true, at: 0 });
    if (h.mp4 && m.runtime) { const j = await jumps(E, f); ok(j.every(x => x.ok), n('跳着放，每一段都在影片里的位置 ' + t), j); }
  }

  // 字幕
  const subs = async (t, i = 0) => {
    const r = await E.go({ do: 'stream', as: 'v', name: 's', file: film(t).files[i] }), out = [];
    for (const s of r.value?.subtitles ?? []) { const g = await get(s.url, r.value.headers); out.push([s.ext, s.lang, s.name, s.forced, s.embedded, g.status === 200 && (s.ext === 'ass' ? /^\uFEFF?\[Script Info\]/ : /-->/).test(g.body.toString())]); }
    return JSON.stringify(out.sort());
  };
  let got = await subs('Blade Runner 2049');
  ok(got === JSON.stringify([['srt', 'en', null, true, false, true], ['srt', 'zh-Hans', null, false, false, true]]), n('外挂字幕'), got);
  got = await subs('Concert');
  ok(got === JSON.stringify([['ass', 'zh-Hans', '简体&英文', false, false, true], ['ass', 'zh-Hans', '简体中文', false, true, true], ['srt', null, null, false, false, true], ['srt', 'en', null, false, true, true], ['srt', 'zh-Hant', null, false, false, true]].sort()), n('里面带的字幕也给，做了记号'), got);
  got = await subs('沙丘', film('沙丘').files.findIndex(f => /2160p/.test(f.name)));
  ok(got === JSON.stringify([['ass', 'zh-Hans', '简体中文', false, true, true], ['srt', 'en', null, false, true, true]]), n('里面带的字幕，换一部'), got);

  // 报进度
  const key = film('Arrival').key, at = async () => { const r = await get(jf ? `${base}/Items?ids=${key}&userId=${me.value.user}` : `${base}/Users/${me.value.user}/Items?Ids=${key}`, me.value.headers); return JSON.parse(r.body).Items[0].UserData.PlaybackPositionTicks / 1e7; };
  await E.go({ do: 'stream', as: 'v', name: 'a', file: film('Arrival').files[0] });
  const say = async (event, sec, more) => { const r = await E.go({ do: 'report', as: 'v', name: 'a', event, at: sec, ...more }); await sleep(250); return r.requests.every(q => q.status === 204); };
  ok(await say('started', 0) && await say('progress', 131.5) && await at() === 131.5, n('放到哪儿了'), await at());
  ok(await say('stopped', 245) && await at() === 245, n('停在哪儿'), await at());
  ok(await say('started', 0) && await say('progress', 0, { paused: true }) && await say('stopped', 0, { converted: true }) && await at() === 245, n('没放起来就关了的，不冲掉记着的位置'), await at());

  // 出错
  const none = { key: jf ? 'f'.repeat(32) : '99999', name: 'x.mkv', container: 'mkv' };
  ok((await E.go({ do: 'stream', as: 'v', name: 'z', file: none })).error === 'not found', n('条目没了'));
  ok((await E.go({ do: 'stream', as: 'v', name: 'z', file: { ...film('Arrival').files[0], source: jf ? 'e'.repeat(32) : 'mediasource_99999' } })).error === 'not found', n('那一份没了'));
  const two = film('沙丘').files[1], [item, source] = two.key.split('~');
  const bare = await E.go({ do: 'stream', as: 'v', name: 'z', file: { key: two.key, name: two.name, container: 'mp4', item, source } });
  ok(bare.value?.size === two.size && bare.value.transcode, n('只凭编号也放得了'), bare.error ?? bare.value?.size);
  ok(!(await user('d', 'DIRECT', 'cuven-test-d')).error, n('不许转码的用户'));
  const plain = (await E.go({ do: 'stream', as: 'd', name: 'z', file: film('沙丘').files[0] })).value;
  ok(plain?.url && !plain.transcode && (await get(plain.url, { ...plain.headers, Range: 'bytes=0-99' })).status === 206, n('不许转码的用户：只有原文件'), plain && [plain.url, plain.transcode]);
  await E.go({ do: 'forge', as: 'd', token: '0'.repeat(32) });
  for (const q of [{ do: 'libraries' }, { do: 'catalog' }, { do: 'stream', name: 'z', file: film('Arrival').files[0] }, { do: 'episodes', show: cat.shows[0], season: cat.shows[0].seasons[0] }]) {
    const r = await E.go({ ...q, as: 'd' });
    // Emby 4.7 的媒体库名单不看令牌
    if (jf || version >= 4.8 || q.do !== 'libraries') ok(r.error === 'sign-in', n('令牌作废 ' + q.do), r.error);
  }

  // 变过没有：改资料；加片、删片要动得了片库的文件夹
  const admin = await user('a', 'ADMIN', 'cuven-test-a'), H = { ...admin.value?.headers, 'content-type': 'application/json' }, uid = admin.value?.user;
  const heat = `${base}/Users/${uid}/Items/${film('Heat').key}`;
  const fresh = async what => { const r = await E.go({ do: 'catalog', as: 'v', again: true }); ok(!r.error && !r.same && r.requests.length > 3, n(what), [r.error, r.same, r.requests.length]); return r.value; };
  const edit = async text => { const o = JSON.parse((await get(heat, H)).body); o.Overview = text; const r = await get(`${base}/Items/${film('Heat').key}`, H, { method: 'POST', body: JSON.stringify(o) }); await sleep(600); return r.status; };
  const lib = process.env.LIBRARY;
  if (lib && fs.existsSync(path.join(lib, 'movies')) && !admin.error) {
    const scan = async () => {
      await get(`${base}/Library/Refresh`, H, { method: 'POST' });
      for (let i = 0; i < 120; i++) { await sleep(700); const t = JSON.parse((await get(`${base}/ScheduledTasks`, H)).body).find(t => t.Key === 'RefreshLibrary'); if (t?.State === 'Idle') return; }
    };
    const src = path.join(lib, 'mixed/Heat (1995)/Heat (1995).mp4'), add = path.join(lib, 'movies/Added (2020)'), long = path.join(lib, '../raw/jump.mkv');
    await scan(); await settle();
    await scan();
    const idle = await E.go({ do: 'catalog', as: 'v', again: true });
    ok(idle.same && idle.requests.length <= 3, n('重新扫了一遍、什么都没变'), [idle.error, idle.same, idle.requests?.length]);
    fs.mkdirSync(add, { recursive: true });
    try {
      if (fs.existsSync(long)) fs.copyFileSync(long, path.join(add, 'Added (2020).mkv')); else fs.copyFileSync(src, path.join(add, 'Added (2020).mp4'));
      await scan();
      const added = (await fresh('加了一部认得出'))?.movies.find(m => m.title === 'Added');
      ok(added, n('加的那一部'));
      if (added && fs.existsSync(long)) {
        // 长的 HEVC：Emby 只有这种才转成 fMP4
        const s = (await E.go({ do: 'stream', as: 'v', name: 's', file: added.files[0] })).value, h = await hls(E, s.transcode, s.headers);
        await E.go({ do: 'report', as: 'v', name: 's', event: 'stopped', converted: true, at: 0 });
        const j = await jumps(E, added.files[0], long);
        ok(h.ok && h.mp4 && h.last && j.every(x => x.ok), n('跳着放，画面和声音都对着原片'), [h.ok, h.mp4, h.last, j]);
      }
      const d = path.join(lib, 'movies/Dune (2021) [tmdbid-438631]'), third = path.join(d, 'Dune (2021) [tmdbid-438631] - 720p.mp4');
      try {
        fs.copyFileSync(src, third); await scan();
        ok((await fresh('多了一个版本认得出'))?.movies.find(m => m.title === '沙丘')?.files.length === 3, n('多的那个版本'));
      } finally { fs.rmSync(third, { force: true }); }
      await scan();
      ok((await fresh('少了一个版本认得出'))?.movies.find(m => m.title === '沙丘')?.files.length === 2, n('少的那个版本'));
    } finally { fs.rmSync(add, { recursive: true, force: true }); }
    await scan();
    ok(!(await fresh('删了一部认得出'))?.movies.some(m => m.title === 'Added'), n('删的那一部'));
  }
  if (!admin.error) {
    const word = '测试改的 ' + Date.now(), code = await edit(word), now = await fresh('改了资料认得出');
    ok(now?.movies.find(m => m.title === 'Heat')?.overview === word, n('改过的资料'), [code, now?.movies.find(m => m.title === 'Heat')?.overview]);
  }
  E.end();
}

for (const kind of ['jellyfin', 'emby']) {
  const K = kind.toUpperCase() + '_', url = process.env[K + 'URL'];
  if (!url) continue;
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => k.startsWith(K)).map(([k, v]) => [k.slice(K.length), v]));
  try { await server(kind, url.replace(/\/+$/, ''), env); } catch (e) { ok(false, `${kind}: 没有走完`, String(e?.stack ?? e).slice(0, 600)); }
}
fs.rmSync(DIR, { recursive: true, force: true });
console.log(`emby: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
