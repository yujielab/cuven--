// Emby / Jellyfin 客户端（ios/Cuven/External/EmbyClient*.swift、ExternalAddress.swift、ExternalKept.swift，和认片名的 Core/TitleText.swift）：把 Swift 那几份真的编出来跑。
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
fs.writeFileSync(path.join(DIR, 'App.swift'), 'import Foundation\nfunc L(_ s: String) -> String { s }\nfunc L(_ s: String, _ context: String) -> String { s }\n' + cut('Core/FileName.swift', 'enum FileName') + cut('Core/FileName.swift', 'enum AutoTag') + cut('Core/Stores.swift', 'struct WatchEntry')
  + cut('Core/Models.swift', 'extension KeyedDecodingContainer {') + cut('Core/Models.swift', 'struct EpisodeFile:') + spec);
const X = f => path.join(IOS, 'External', f), parts = fs.readdirSync(path.join(IOS, 'External')).filter(f => /^EmbyClient.*\.swift$/.test(f));
const built = spawnSync(swiftc, ['-swift-version', '5', '-o', path.join(DIR, 'emby'), ...['main', 'offline', 'live'].map(f => path.join(HERE, `emby/${f}.swift`)), path.join(DIR, 'App.swift'),
  X('ExternalModels.swift'), X('ExternalAddress.swift'), X('PlexIdentity.swift'), X('ExternalKept.swift'), X('ExternalAutoSkip.swift'), X('ExternalCopy.swift'), X('ExternalNaming.swift'), X('WebDAVClient.swift'), X('WebDAVXML.swift'), path.join(IOS, 'Core/TitleText.swift'), ...parts.map(X)], { encoding: 'utf8', env: { ...process.env, TMPDIR: DIR } });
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

/** 重录离线用的回应（tests/emby/jellyfin.json、emby.json）：一行一个请求。只留客户端读的字段；令牌、编号换成假的。
 *  问的要和 tests/emby/offline.swift 的 recorded 一句不差 */
async function record(kind, E, root, env) {
  const KEEP = new Set(('Items TotalRecordCount Id Type Name OriginalTitle CollectionType Path Overview DateCreated DateLastMediaAdded PremiereDate ProductionYear CommunityRating RunTimeTicks IndexNumber IndexNumberEnd '
    + 'ParentIndexNumber ChildCount SeriesId SeriesName SeasonId LocationType IsPlaceHolder Genres GenreItems People Role PrimaryImageTag ProviderIds ImageTags BackdropImageTags MediaSources ItemId '
    + 'Container Size IsRemote Protocol VideoType MediaStreams DirectStreamUrl TranscodingUrl SupportsDirectPlay SupportsDirectStream Codec Index Width Height Channels VideoRangeType VideoRange '
    + 'ExtendedVideoType ExtendedVideoSubType Profile AudioSpatialFormat Title DisplayTitle Language IsDefault IsForced IsExternal IsTextSubtitleStream PlaySessionId ErrorCode ServerName Version '
    + 'ProductName AccessToken User Configuration MyMediaExcludes Policy EnableMediaPlayback EnableContentDownloading EnableVideoPlaybackTranscoding EnablePlaybackRemuxing '
    + 'UserData Played PlaybackPositionTicks LastPlayedDate IsFavorite UnplayedItemCount PartCount LocalTrailerCount SpecialFeatureCount ExtraType').split(' '));
  const trim = (v, all) => Array.isArray(v) ? v.slice(0, 40).map(x => trim(x, all)) : v && typeof v === 'object'
    ? Object.fromEntries(Object.entries(v).filter(([k, x]) => (all || KEEP.has(k)) && x !== null && x !== false && !(Array.isArray(x) && !x.length && k !== 'Items')).map(([k, x]) => [k, trim(x, /^(ProviderIds|ImageTags)$/.test(k))])) : v;
  const tape = [], ask = async c => { const r = await E.go({ ...c, as: 'r', tape: true }); if (r.error) throw new Error(`录音 ${c.do}：${r.error}`); tape.push(...r.tape); return r; }, go = async c => (await ask(c)).value;
  const { base } = await go({ do: 'identify', base: root, kind: 'emby' });
  const me = await go({ do: 'signin', kind, base, user: env.VIEWER_USER, pass: env.VIEWER_PASS, device: 'cuven-record' });
  await go({ do: 'libraries' });
  await go({ do: 'resolve', roots: [] });
  await go({ do: 'newest' });
  const list = [];
  for (let at = 0; at != null;) { const p = await ask({ do: 'page', sort: 'added', at }); list.push(...p.value); at = p.next; }
  await go({ do: 'search', text: 'dune' });
  await go({ do: 'matching', wanted: [{ movie: true, tmdb: 438631, names: ['沙丘'], year: 2021 }, { movie: false, tmdb: 95396, names: ['人生切割术'], year: 2022 }, { movie: true, tmdb: 1, names: ['没有这一部'], year: 1990 }] });
  const all = await go({ do: 'titles', ids: list.map(t => t.key) }), films = t => all.find(m => m.movie && m.title === t).files;
  for (const s of all.filter(t => !t.movie)) s.seasons = await go({ do: 'seasons', show: s.key });
  const show = all.find(s => s.title === '人生切割术');
  await go({ do: 'episodes', show, season: show.seasons.find(s => s.number === 1) });
  for (const t of ['沙丘', 'Concert', 'Remote']) await go({ do: 'stream', name: 'r', file: films(t).find(f => /2160p/.test(f.name)) ?? films(t)[0] });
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

  // 从头翻到底，再按编号取全，剧再问有哪几季：这台服务器上有的就是这些
  const turn = async q => {
    const all = [], asks = [];
    for (let at = 0; at != null;) { const r = await E.go({ do: 'page', as: 'v', sort: 'added', ...q, at }); asks.push(...r.requests); if (r.error) return { all, asks, error: r.error }; all.push(...r.value); at = r.next; }
    return { all, asks };
  };
  const titles = async (ids, brief = false) => (await E.go({ do: 'titles', as: 'v', ids, brief })).value ?? [];
  const list = await turn({}), whole = await E.go({ do: 'titles', as: 'v', ids: list.all.map(t => t.key) }), cat = { movies: (whole.value ?? []).filter(t => t.movie), shows: (whole.value ?? []).filter(t => !t.movie) };
  for (const s of cat.shows) s.seasons = (await E.go({ do: 'seasons', as: 'v', show: s.key })).value ?? [];
  const film = t => cat.movies.find(m => m.title === t), show = t => cat.shows.find(s => s.title === t), called = l => (l ?? []).map(t => t.title).sort().join();
  ok(!list.error && !whole.error && list.asks.length === 2 && whole.requests.length === 1, n('翻到底，再按编号取全'), [list.error, whole.error, list.asks.length, whole.requests.length]);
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
  // 沙丘的两个版本各是一个条目，[编号, 文件名]。Emby 4.7 不说哪一份是哪个条目：不带着用户问，几个版本就不并在一起
  const stem = s => s.replace(/\.\w+$/, '');
  let own = (dune.files ?? []).map(f => [jf ? f.source : f.item, stem(f.name)]);
  if (new Set(own.map(o => o[0])).size < 2) own = JSON.parse((await get(`${base}/Items?Recursive=true&IncludeItemTypes=Movie&Fields=Path`, me.value.headers)).body).Items.filter(i => /Dune \(2021\)/.test(i.Path)).map(i => [i.Id, stem(i.Path.split('/').pop())]);
  ok(new Set(own.map(o => o[0])).size === 2 && own.some(o => o[0] === dune.key), n('沙丘的两个版本各有编号'), own);
  // Emby 4.10 换个次序，列表里当头的那个就可能换一个：沙丘的两个版本、并成一部的 Dark 在两块盘上的两个编号
  const keys = l => l.map(t => own.some(o => o[0] === t.key) ? dune.key : t.title === 'Dark' && halves === 1 ? show('Dark').key : t.key).sort().join();
  const date = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/;
  ok([...cat.movies, ...cat.shows].every(m => date.test(m.added ?? '')), n('日期的写法'), [...cat.movies, ...cat.shows].map(m => m.added));

  // 列表里的是简要的：不要音视频轨、演员、简介；文件就是取全了以后的头一份，名字少几样规格
  const light = q => /EnableTotalRecordCount=false/.test(q.url) && !/MediaSources|People|Overview/.test(q.url);
  ok(list.asks.every(light) && list.all.every(t => t.brief && !t.overview && !t.people), n('翻的时候只要画卡片用的那几样'), list.asks.map(q => q.url));
  for (const t of list.all.filter(t => t.movie)) {
    const f = t.files[0], full = cat.movies.find(m => m.key === t.key)?.files[0];
    // .strm 取全了，名字是照它指的那个地址起的
    ok(t.files.length === 1 && f.key === t.key && !f.source && full?.name.startsWith(t.title === 'Remote' ? 'Remote' : stem(f.name)) && full.container === f.container, n('简要的和取全的是同一份文件 ' + t.title), [f, full]);
  }
  // 最新的一小批：两个请求，新的在前
  const top = await E.go({ do: 'newest', as: 'v' }), days = l => (l ?? []).map(t => t.added), falling = l => l.every((d, i) => date.test(d) && (!i || l[i - 1] >= d));
  ok(top.requests.length === 2 && top.requests.every(light) && keys([...top.value.movies, ...top.value.shows]) === keys(list.all) && falling(days(top.value.movies)) && falling(days(top.value.shows)), n('最新的，两个请求'), [top.error, top.requests.length, days(top.value?.movies), days(top.value?.shows)]);
  const few = (await E.go({ do: 'newest', as: 'v', limit: 3 })).value;
  ok(names(days(few?.movies)) === names(days(top.value?.movies).slice(0, 3)) && few?.shows.length === 3, n('只要最新的三部'), [days(few?.movies), days(top.value?.movies)]);
  // 一页四部：不重、不漏，次序和一次取完的一样
  const small = await turn({ limit: 4 });
  ok(small.all.map(t => t.key).join() === list.all.map(t => t.key).join() && small.asks.length === Math.ceil(list.all.length / 4) + 1, n('一页四部地翻'), [small.error, small.asks.length, small.all.map(t => t.title), list.all.map(t => t.title)]);
  // 几种次序
  const order = {};
  for (const sort of ['added', 'released', 'rating', 'name']) { const r = await turn({ sort }); order[sort] = r.all; ok(!r.error && keys(r.all) === keys(list.all), n('换个次序还是那些 ' + sort), [r.error, r.all.map(t => t.title)]); }
  ok(order.rating.slice(0, 2).map(t => t.title).join() === '人生切割术,沙丘', n('按评分'), order.rating.map(t => [t.title, t.rating]));
  const abc = order.name.map(t => t.title).filter(t => /^[A-Z]/.test(t));
  ok(abc.length > 8 && abc.join() === [...abc].sort((a, b) => a.localeCompare(b, 'en')).join(), n('按片名'), order.name.map(t => t.title));
  // 有首映日期的在前，没有的按年份（Jellyfin 12 把样片里写着的制作日期当成了首映，那几部不看）
  const seen = l => order.released.map(t => t.title).filter(t => l.includes(t)).join();
  ok(seen(['人生切割术', '沙丘']) === '人生切割术,沙丘' && seen(['Small', 'Remote', 'Flat', 'Old Film', 'Heat']) === 'Small,Remote,Flat,Old Film,Heat', n('按首映'), order.released.map(t => [t.title, t.year]));
  // 某几年的、某几种类型的
  for (const [q, want] of [[{ years: [2021, 2022] }, 'Small,人生切割术,沙丘'], [{ years: [2021, 2022], shows: false }, 'Small,沙丘'], [{ genres: ['科幻', '剧情'] }, '人生切割术,沙丘'], [{ genres: ['科幻'], movies: false }, called(cat.shows.filter(s => s.genres?.includes('科幻')))], [{ years: [2022], genres: ['剧情'] }, '人生切割术'], [{ years: [1901] }, '']]) {
    const r = await turn(q);
    ok(!r.error && called(r.all) === want && r.asks.every(light), n('只要 ' + JSON.stringify(q)), [r.error, called(r.all), want]);
  }

  // 反着排、片长、最近观看：和平常的一样多，方向对
  const flip = await turn({ sort: 'name', reversed: true });
  ok(!flip.error && keys(flip.all) === keys(list.all) && flip.all[0].title === order.name.at(-1).title, n('片名反着排'), [flip.error, flip.all.map(t => t.title)]);
  for (const sort of ['runtime', 'played']) { const r = await turn({ sort, root: libs.value.find(l => l.name === '电影') }); ok(!r.error && r.all.length > 8 && (sort !== 'runtime' || ['Concert', 'Arrival'].includes(r.all[0].title)), n('按 ' + sort), [r.error, r.all.map(t => t.title)]); }

  // 播放列表（自己建一个，用完删掉）、推荐、随机、主页上排过的
  const tag = '片单 ' + Math.random().toString(36).slice(2, 8), some = ['Heat', '沙丘', 'Arrival'].map(t => film(t).key), post = (p, body) => get(base + p, { ...me.value.headers, 'content-type': 'application/json' }, { method: 'POST', body: JSON.stringify(body ?? {}) });
  const made = JSON.parse((await (jf ? post('/Playlists', { Name: tag, Ids: some, UserId: me.value.user, MediaType: 'Video' }) : post(`/Playlists?Name=${encodeURIComponent(tag)}&Ids=${some.join()}&MediaType=Video&UserId=${me.value.user}`))).body).Id;
  try {
    const r = await E.go({ do: 'lists', as: 'v', name: tag });
    ok(!r.error && r.lists.includes(tag) && r.films.join() === 'Heat,沙丘,Arrival' && r.random === true, n('播放列表照自己的先后，随机一部'), r.error ?? [r.lists, r.films, r.random]);
    if (!jf && version >= 4.1) ok(r.home.includes('latestmedia') && r.mine.length === 0, n('主页没排过'), [r.home, r.mine]);
  } finally { await get(`${base}/Items/${made}`, me.value.headers, { method: 'DELETE' }); }

  // 只选几个库
  const pick = l => libs.value.filter(r => l.includes(r.name));
  for (const [l, m, s, asks] of [[['电影'], cat.movies.length - 1, 0, 1], [['剧集'], 0, all - 1, 1], [['混合'], 1, 1, 2], [['电影', '剧集'], cat.movies.length - 1, all - 1, 2]]) {
    const r = await E.go({ do: 'newest', as: 'v', roots: pick(l) }), p = [];
    ok(r.value?.movies.length === m && r.value.shows.length === s && r.requests.length === asks, n('最新的，只要 ' + l), [r.error, r.value?.movies.length, r.value?.shows.length, r.requests?.length]);
    for (const root of pick(l)) p.push(...(await turn({ root })).all);
    ok(r.value && keys(p) === keys([...r.value.movies, ...r.value.shows]), n('只翻 ' + l), p.map(t => t.title));
  }
  // 选好的库：删了重建的换了编号，按名字认；没有了的说没有了。没选 = 整台；藏起来过的，剩下的那几个
  const resolve = async roots => { const r = await E.go({ do: 'resolve', as: 'v', roots }); return r.error ?? r.value.map(l => l.name).sort().join(); };
  ok(await resolve([{ id: '424242', name: '电影', type: 'movies' }, ...pick(['剧集'])]) === ['电影', '剧集'].sort().join(), n('库的编号变了，按名字认'));
  ok(await resolve([{ id: '424242', name: '没有这个库', type: 'movies' }]) === 'not found', n('选的库没了'));
  ok(await resolve([]) === '', n('没选、没藏过：整台一起问'));
  const mine = `${base}/Users/${me.value.user}`, json = { ...me.value.headers, 'content-type': 'application/json' }, setup = JSON.parse((await get(mine, me.value.headers)).body).Configuration;
  // Emby 自家的设置页记的是 Guid，不是编号
  const views = JSON.parse((await get(mine + '/Views', me.value.headers)).body).Items.filter(v => libs.value.some(l => l.id === v.Id)).map(v => [v.Name, v.Guid ?? v.Id]);
  const hide = async ids => { let r; for (const u of [`${mine}/Configuration`, `${base}/Users/Configuration?userId=${me.value.user}`]) { r = await get(u, json, { method: 'POST', body: JSON.stringify({ ...setup, MyMediaExcludes: ids }) }); if (r.status === 204) break; } return r.status; };
  try {
    const code = await hide(views.filter(v => v[0] === '电影').map(v => v[1])), left = await resolve([]);
    ok(code === 204 && left === ['混合', '剧集'].sort().join(), n('藏起来的库不要'), [code, left]);
    const r = await E.go({ do: 'resolve', as: 'v', roots: [] }), top = r.value && (await E.go({ do: 'newest', as: 'v', roots: r.value })).value;
    ok(top?.movies.length === 1 && top.shows.length === all, n('藏起来的库里的不出现'), [top?.movies.length, top?.shows.length]);
    ok(await hide(views.map(v => v[1])) === 204 && await resolve([]) === 'not found', n('全藏起来了：没有'));
  } finally { ok(await hide(setup.MyMediaExcludes ?? []) === 204 && await resolve([]) === '', n('藏库的设置放回去')); }

  // 搜索：人打的一句话拆开去问，回来再认一遍。Emby 只认每个词的开头；Jellyfin 中间的也认，可是标点得一样
  for (const [text, want] of [['dune', '沙丘'], ['Dune: Part One', '沙丘'], ['DUNE part', jf ? '' : '沙丘'], ['沙丘 2021', '沙丘'], ['沙丘 1984', ''], ['severance', '人生切割术'], ['人生切割术 第二季', '人生切割术'], ['流浪地球 2019', '流浪地球'], ['blade runner 2049', 'Blade Runner 2049'], ['2049', 'Blade Runner 2049'],
    ['地球', jf ? '流浪地球' : ''], ['dark', Array(halves).fill('Dark').join()], ['没有这一部', '']]) {
    const r = await E.go({ do: 'search', as: 'v', text, typed: true });
    ok(!r.error && called(r.value) === want && r.requests.length === 1 && r.requests.every(light), n('搜 ' + text), [r.error, called(r.value), r.requests?.map(q => q.url)]);
  }
  for (const [l, want, asks] of [[['剧集'], '', 1], [['电影', '混合'], '沙丘', 2]]) { const r = await E.go({ do: 'search', as: 'v', text: 'dune', roots: pick(l) }); ok(called(r.value) === want && r.requests.length === asks, n('只在这几个库里搜 ' + l), [r.error, called(r.value), r.requests?.length]); }

  // 有没有这几部。Emby 按编号：电影一句、剧一句，没有编号的再按名字；Jellyfin 只能按名字，一个名字一句
  const wanted = [{ movie: true, tmdb: 438631, names: ['沙丘', 'Dune: Part One'], year: 2021 }, { movie: false, tmdb: 95396, names: ['人生切割术', 'Severance'], year: 2022 }, { movie: true, tmdb: 1, names: ['没有这一部'], year: 1990 }, { movie: true, names: ['Arrival', 'ARRIVAL'], year: 2016 }];
  for (const full of [false, true]) {
    const r = await E.go({ do: 'matching', as: 'v', wanted, full }), l = r.value ?? [], one = l.find(t => t.title === '沙丘');
    ok(called(l) === 'Arrival,人生切割术,沙丘' && r.requests.length === (jf ? 6 : 3) + (full ? 1 : 0), n('有没有这几部' + (full ? '，要全的' : '')), [r.error, called(l), r.requests?.map(q => q.url)]);
    ok(full ? l.every(t => !t.brief && (!t.movie || t.files.every(f => f.source))) && one?.files.length === 2 && one.people?.length === 12 : l.every(t => t.brief), n('有没有这几部：' + (full ? '全的' : '简要的')), one);
  }
  for (const [what, w] of Object.entries({ 年份不对的: { movie: true, names: ['Arrival'], year: 1996 }, 剧拿电影的编号问: { movie: false, tmdb: 438631, names: ['沙丘'], year: 2021 } })) ok(called((await E.go({ do: 'matching', as: 'v', wanted: [w] })).value) === '', n('不是同一部：' + what));

  // 一部片的几个版本各有各的编号，拿哪个来问都是它、问的那一份在最前；先后点开过，清单里也只有一条，用过的键都还在。
  // Jellyfin 10.11 及以前，不当头的那个版本没有自己的片名，写的是文件名：取文件夹名
  const opened = [];
  for (const [id, name] of own) {
    const [f, b] = [await titles([id]), await titles([id], true)];
    ok(f.length === 1 && b.length === 1 && [f[0], b[0]].every(m => m.key === id && m.files[0].key === id && (m.title === '沙丘' || jf && version < 12 && m.title === 'Dune' && m.year === 2021)) && f[0].files[0].name.startsWith(name) && f[0].files[0].name.startsWith(stem(b[0].files[0].name)), n('按另一个版本的编号问 ' + name), [f, b].map(l => l.map(m => [m.key, m.title, m.year, m.files.map(x => [x.key, x.name])])));
    ok(f[0]?.files.length === 2 || jf && version < 12 && f[0]?.brief, n('几个版本都在 ' + name), f[0]?.files.map(x => x.name));
    opened.push(f[0]);
  }
  for (const [x, y] of [[0, 1], [1, 0]]) {
    const k = (await E.go({ do: 'keep', titles: [opened[x], opened[y], opened[x]] })).value?.movies ?? [], files = k[0]?.files ?? [];
    ok(k.length === 1 && k[0].key === opened[x].key && files.length === 2 && files[0].key === k[0].key && new Set(files.map(f => f.key)).size === 2 && opened[x].files.every(f => files.some(g => g.key === f.key && g.name === f.name)), n(`两个版本先后点开过（先 ${own[x][1]}）`), k.map(m => m.files));
  }
  ok((await titles([jf ? 'f'.repeat(32) : '99999', film('Heat').key], true)).map(t => t.title).join() === 'Heat', n('没有了的不在里面'));
  // 并成一部的剧，两块盘上的也各有编号：换个次序，列表里的可能是另一个。一起问都得有，从哪个问都是那几季、那几集
  const twins = [...new Set(Object.values(order).flat().filter(t => t.title === 'Dark').map(t => t.key))], versions = own.map(o => o[0]), many = await titles([...versions, ...twins], true);
  ok(many.map(t => t.key).sort().join() === [...versions, ...twins].sort().join(), n('几个编号一起问，一个都不少'), [many.map(t => t.key), versions, twins]);
  if (halves === 1) {
    const l = [];
    for (const key of twins) { const seasons = (await E.go({ do: 'seasons', as: 'v', show: key })).value; l.push(JSON.stringify([seasons?.map(s => [s.number, s.key, s.count, s.name]), (await E.go({ do: 'episodes', as: 'v', show: { ...show('Dark'), key }, season: seasons[0] })).value?.map(e => e.file.key)])); }
    ok(new Set(l).size === 1, n('从哪个编号问都是那几季、那几集'), l);
  }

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
  // 字幕音轨那一块：有两条音轨的，转码时换着要。一条留着 AC-3，另一条是 TrueHD 转的，听得出换没换
  {
    const s = (await E.go({ do: 'stream', as: 'v', name: 'k', file: film('流浪地球').files[0] })).value, got = [];
    for (const index of [1, 2]) {
      const r = (await E.go({ do: 'sound', as: 'v', name: 'k', index, at: 8 })).value, h = await hls(E, r.transcode, s.headers);
      got.push({ index, sound: r.sound, sounds: r.sounds, ok: h.ok, audio: h.audio, segments: h.count });
      await E.go({ do: 'report', as: 'v', name: 'k', event: 'stopped', converted: true, at: 0 });
    }
    ok(got.every(g => g.sound === g.index && g.ok && /3 6$/.test(g.audio ?? '') && g.sounds.join() === '1,2' && g.segments > 2) && got[0].segments === got[1].segments, n('转码时换音轨'), got);
  }
  await E.go({ do: 'stream', as: 'v', name: 'a', file: film('Arrival').files[0] });
  const say = async (event, sec, more) => { const r = await E.go({ do: 'report', as: 'v', name: 'a', event, at: sec, ...more }); await sleep(250); return r.requests.every(q => q.status === 204); };
  ok(await say('started', 0) && await say('progress', 131.5) && await at() === 131.5, n('放到哪儿了'), await at());
  ok(await say('stopped', 245) && await at() === 245, n('停在哪儿'), await at());
  ok(await say('started', 0) && await say('progress', 0, { paused: true }) && await say('stopped', 0, { converted: true }) && await at() === 245, n('没放起来就关了的，不冲掉记着的位置'), await at());
  // 打开时只问一句；没有服务器给的会话编号（下载在本机的那一份）、带着片长的也记得上
  const once = await E.go({ do: 'stream', as: 'v', name: 'a', file: film('Arrival').files[0], plain: true });
  ok(once.value?.url && !once.value.transcode && once.requests.filter(q => /PlaybackInfo/.test(q.url)).length === 1, n('能直接取的，只问一句'), [once.error, once.requests]);
  ok(await say('started', 0, { bare: true, length: 720 }) && await say('progress', 150, { length: 720 }) && await at() === 150 && await say('stopped', 260, { length: 720 }) && await at() === 260, n('自己编的会话编号'), await at());
  // 在放哪条音轨、字幕：一台上选的，另一台打开时看得到；和文件自己的默认一样的看不出来，当没选过
  {
    await user('w', 'VIEWER', 'cuven-test-w');
    const file = dune.files.find(f => /mkv$/.test(f.name)) ?? dune.files[0], got = [];
    const open = async as => (await E.go({ do: 'stream', as, name: 't' + as, file, plain: true })).value;
    const list = (await open('v'))?.tracks ?? [];
    for (const [audio, subtitle] of [[2, 4], [1, 3], [1, -1], [2, 4], [undefined, undefined]]) {
      await open('v');
      for (const event of ['started', 'progress', 'stopped']) await E.go({ do: 'report', as: 'v', name: 'tv', event, at: 9, audio, subtitle });
      await sleep(400);
      got.push((await open('w'))?.picked?.join() ?? '');
    }
    ok(list.join() === 'a1 en,a2 zh,s3 en,s4 zh-Hans' && got.slice(0, 4).join('|') === `2,4||${jf ? '-9,-1' : ''}|2,4`, n('选过的音轨、字幕，换一台看得到'), [list, got]);
  }
  // 放的是第二个版本：片库里列着的那一部算看过
  const twin = dune.files[1], state = async id => JSON.parse((await get(jf ? `${base}/Items?ids=${id}&userId=${me.value.user}` : `${base}/Users/${me.value.user}/Items?Ids=${id}`, me.value.headers)).body).Items[0].UserData;
  const v2 = await E.go({ do: 'stream', as: 'v', name: 'a', file: twin });
  const unmark = () => get(`${base}/Users/${me.value.user}/PlayedItems/${dune.key}`, me.value.headers, { method: 'DELETE' });
  await unmark();
  ok(v2.value?.entry === dune.key && !(await state(dune.key)).Played && await say('started', 0, { length: 20 }) && await say('progress', 10, { length: 20 }) && await say('stopped', 20) && (await state(dune.key)).Played, n('放第二个版本，片库里那一部算看过'), [v2.error, v2.value?.item, v2.value?.entry, await state(dune.key)]);
  await unmark();

  // 出错
  const none = { key: jf ? 'f'.repeat(32) : '99999', name: 'x.mkv', container: 'mkv' };
  ok((await E.go({ do: 'seasons', as: 'v', show: none.key })).error === 'not found', n('剧没了'));
  ok((await E.go({ do: 'stream', as: 'v', name: 'z', file: none })).error === 'not found', n('条目没了'));
  ok((await E.go({ do: 'stream', as: 'v', name: 'z', file: { ...film('Arrival').files[0], source: jf ? 'e'.repeat(32) : 'mediasource_99999' } })).error === 'not found', n('那一份没了'));
  const two = film('沙丘').files[1], [item, source] = two.key.split('~');
  const bare = await E.go({ do: 'stream', as: 'v', name: 'z', file: { key: two.key, name: two.name, container: 'mp4', item, source } });
  ok(bare.value?.size === two.size && bare.value.transcode, n('只凭编号也放得了'), bare.error ?? bare.value?.size);
  ok(!(await user('d', 'DIRECT', 'cuven-test-d')).error, n('不许转码的用户'));
  const plain = (await E.go({ do: 'stream', as: 'd', name: 'z', file: film('沙丘').files[0] })).value;
  ok(plain?.url && !plain.transcode && (await get(plain.url, { ...plain.headers, Range: 'bytes=0-99' })).status === 206, n('不许转码的用户：只有原文件'), plain && [plain.url, plain.transcode]);
  await E.go({ do: 'forge', as: 'd', token: '0'.repeat(32) });
  for (const q of [{ do: 'libraries' }, { do: 'resolve', roots: [] }, { do: 'newest' }, { do: 'page' }, { do: 'search', text: 'dune' }, { do: 'matching', wanted }, { do: 'titles', ids: [dune.key] }, { do: 'seasons', show: show('Flat').key }, { do: 'stream', name: 'z', file: film('Arrival').files[0] }, { do: 'episodes', show: cat.shows[0], season: cat.shows[0].seasons[0] }]) {
    const r = await E.go({ ...q, as: 'd' });
    // Emby 4.7 的媒体库名单不看令牌
    if (jf || version >= 4.8 || q.do !== 'libraries') ok(r.error === 'sign-in', n('令牌作废 ' + q.do), r.error);
  }

  // 服务器上变了，下一次问就是新的：改资料；加片、删片要动得了片库的文件夹
  const admin = await user('a', 'ADMIN', 'cuven-test-a'), H = { ...admin.value?.headers, 'content-type': 'application/json' }, uid = admin.value?.user;
  const heat = `${base}/Users/${uid}/Items/${film('Heat').key}`, one = async id => (await titles([id]))[0];
  const edit = async text => { const o = JSON.parse((await get(heat, H)).body); o.Overview = text; const r = await get(`${base}/Items/${film('Heat').key}`, H, { method: 'POST', body: JSON.stringify(o) }); await sleep(600); return r.status; };
  const lib = process.env.LIBRARY;
  if (lib && fs.existsSync(path.join(lib, 'movies')) && !admin.error) {
    const scan = async () => {
      await get(`${base}/Library/Refresh`, H, { method: 'POST' });
      for (let i = 0; i < 120; i++) { await sleep(700); const t = JSON.parse((await get(`${base}/ScheduledTasks`, H)).body).find(t => t.Key === 'RefreshLibrary'); if (t?.State === 'Idle') return; }
    };
    const news = async () => { const r = await E.go({ do: 'newest', as: 'v' }); ok(!r.error && r.requests.length === 2, n('再问一次最新的'), r.error); return r.value ?? { movies: [], shows: [] }; };
    const src = path.join(lib, 'mixed/Heat (1995)/Heat (1995).mp4'), add = path.join(lib, 'movies/Added (2020)'), long = path.join(lib, '../raw/jump.mkv');
    await scan();
    const before = await news();
    ok(keys([...before.movies, ...before.shows]) === keys(list.all), n('重新扫了一遍，编号都没变'), [called(before.movies), called(before.shows)]);
    fs.mkdirSync(add, { recursive: true });
    try {
      if (fs.existsSync(long)) fs.copyFileSync(long, path.join(add, 'Added (2020).mkv')); else fs.copyFileSync(src, path.join(add, 'Added (2020).mp4'));
      await scan();
      const now = await news(), added = now.movies.find(m => m.title === 'Added') && await one(now.movies.find(m => m.title === 'Added').key);
      ok(added && now.movies[0].title === 'Added' && now.movies.length === before.movies.length + 1, n('加的那一部在最前'), now.movies.map(m => [m.title, m.added]));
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
        const head = (await news()).movies.find(m => m.title === '沙丘');
        ok(head && (await one(head.key))?.files.length === 3, n('多了一个版本'), head && (await one(head.key))?.files.map(f => f.name));
        // 当头的那个可能换了：原来的几个编号都还问得到。Jellyfin 10.8 的编号跟着种类走，不再当头的那一份换了编号，原来的就没有了
        const l = await titles(own.map(o => o[0]), true), still = own.map(o => o[0]).filter(id => !(jf && version < 12 && id === dune.key));
        ok(l.map(t => t.key).sort().join() === still.sort().join(), n('多了一个版本，原来的编号都还在'), [l.map(t => t.key), own]);
        // 看到一半的是原来当头的那一份：清单里还是一部，它的键还在，还是那个文件
        const k = (await E.go({ do: 'keep', titles: [dune, await one(head.key)] })).value?.movies ?? [], was = dune.files[0], now = k[0]?.files.find(f => f.key === was.key);
        ok(k.length === 1 && k[0].files.length === 3 && new Set(k[0].files.map(f => f.key)).size === 3 && now?.name === was.name && now.size === was.size, n('多了一个版本，看到一半的还是原来那一份'), [was, k.map(m => m.files)]);
        const played = (await E.go({ do: 'stream', as: 'v', name: 'z', file: now ?? was })).value;
        ok(played?.url && played.size === was.size, n('多了一个版本，原来那一份照样放得了'), [played?.size, was.size]);
      } finally { fs.rmSync(third, { force: true }); }
      await scan();
      ok((await one(dune.key))?.files.length === 2, n('少了一个版本'), (await one(dune.key))?.files.map(f => f.name));
      fs.rmSync(add, { recursive: true, force: true });
      await scan();
      const after = await news();
      ok(keys([...after.movies, ...after.shows]) === keys(list.all) && added && (await titles([added.key, dune.key], true)).map(t => t.title).join() === '沙丘', n('删了的那一部'), [called(after.movies), called(after.shows)]);
    } finally { fs.rmSync(add, { recursive: true, force: true }); }
  }
  if (!admin.error) {
    const word = '测试改的 ' + Date.now(), code = await edit(word), now = await one(film('Heat').key);
    ok(now?.overview === word, n('改过的资料'), [code, now?.overview]);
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
