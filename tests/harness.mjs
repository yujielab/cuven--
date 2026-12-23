// 本地测试台：真实 Worker 代码（../Stream_v25.js）+ 模拟 Dropbox / Cache API。
// 模拟的 Dropbox 把 /Movies/<文件> 映射到 tests/samples/<文件>，下载按 64KB 一块回传（与真实网络分块相近）。
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { Readable } from 'node:stream';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const SAMPLES = path.join(HERE, 'samples');
export const SECRET = 'test-secret';
export const stats = { fetches: 0, bytes: 0, ranges: [] };
/**
 * 上游替身的开关：chunkDelayMs 每 64KB 一块之间停顿多少毫秒（测预取、等待这类时序）；
 * fail(file, start, end) 返回 true 的 Range 交完第一块就断流（测半路失败）
 */
export const net = { chunkDelayMs: 0, fail: null };
/**
 * OpenSubtitles 替身：登录 / 搜索 / 下载。subs 是候选（按 moviehash / tmdb_id / query 命中），
 * files 是 file_id → { text } 或 { bytes }；quota=true 时下载回 406；calls 记下每一次请求
 */
export const os = { calls: [], subs: [], files: {}, quota: false, loginOk: true, loginRate: false, remaining: 99, down: false, token: 'tok-os' };
/**
 * 剧集目录替身：entries 是 Dropbox 风格的文件条目（path_display / name / size / server_modified），
 * 递归列 /ram2 时按 pageSize 分页（0 = 一页给完）；lists 记下 list_folder 被调了几次
 */
export const tv = { entries: [], pageSize: 0, lists: 0 };
/** TMDB 替身：shows = [{ id, name, original, first, logo, seasons: [{ n, air, count, eps: [{ zh, en, overview, still }] }] }]（logo 见 /tv/:id/images）。
 *  测内容语言（Stream v25.25，tests/lang.mjs）用的几样，都可以不写：电影 / 剧集的 overview（中文简介）、overviewEn（英文简介）、
 *  posterEn（英文那一问的海报）、detailGenres: [{ id, zh, en }]（详情里的类型）、credits: { cast: [{ id, zh, en, character, profile }], crew: [{ job, zh, en }] }；
 *  people = [{ id, zh: { name, biography }, en: { name, biography }, birthday, place, profile, credits: [{ id, media_type, zh, en, character, date }] }] */
export const tmdb = { calls: [], shows: [], movies: [], people: [], videos: {}, find: {}, fail: null };   // fail(path, q) → true：这次回 500
/** IMDb GraphQL 替身：status ≠ 200 时照实回那个状态（现实里 Worker 打过去多半是 403）；title = 回给 data.title 的对象 */
export const imdb = { status: 403, calls: 0, title: null };
/* iTunes Search：results 原样回给 /search（不设就 404，等于 iTunes 不可用） */
export const itunes = { results: null, calls: 0 };
/**
 * Apple TV（uts-api）替身：movies = [{ id, title, year, search: {搜索层 images}, details: {详情层 images}, shelves: [详情层的货架（预告片）] }]，
 * shows 是同名的剧集（测「只认电影」）；fail = true 时一律 500；calls 记下每次请求（路径 + 搜索词）
 */
export const uts = { movies: [], shows: [], fail: false, calls: [] };

class MemCache {
  constructor() { this.m = new Map(); }
  key(r) { return typeof r === 'string' ? r : r.url; }
  async match(r) { const e = this.m.get(this.key(r)); return e ? new Response(e.body.slice(0), { status: e.status, headers: e.headers }) : undefined; }
  // 与 workerd 一致：body 中途出错时 put 报错，但已经写进去的那一截照样落进缓存
  async put(r, res) {
    const chunks = [];
    let err = null;
    try { if (res.body) for await (const c of res.body) chunks.push(Buffer.from(c)); } catch (e) { err = e; }
    const b = Buffer.concat(chunks);
    this.m.set(this.key(r), { body: b.buffer.slice(b.byteOffset, b.byteOffset + b.length), status: res.status, headers: [...res.headers] });
    if (err) throw err;
  }
  async delete(r) { return this.m.delete(this.key(r)); }
}
globalThis.caches = { default: new MemCache() };

const localPath = p => path.join(SAMPLES, p.replace(/^\/Movies\/?/, ''));
const meta = p => {
  const st = fs.statSync(localPath(p));
  return { name: path.basename(p), path_display: p, size: st.size, rev: 'r' + Math.floor(st.mtimeMs),
    content_hash: crypto.createHash('sha1').update(p + st.mtimeMs).digest('hex') };
};
globalThis.fetch = async (input, init = {}) => {
  const req = input instanceof Request ? input : new Request(input, init);
  const u = new URL(req.url);
  if (u.host === 'api.dropboxapi.com' && u.pathname === '/oauth2/token') return Response.json({ access_token: 'tok', expires_in: 14400 });
  if (u.host === 'api.dropboxapi.com' && u.pathname === '/2/files/get_temporary_link') {
    const { path: p } = await req.json();
    if (!fs.existsSync(localPath(p))) return new Response('not found', { status: 409 });
    return Response.json({ link: 'https://dl.mock/f?p=' + encodeURIComponent(p), metadata: meta(p) });
  }
  if (u.host === 'api.dropboxapi.com' && (u.pathname === '/2/files/list_folder' || u.pathname === '/2/files/list_folder/continue')) {
    const body = await req.clone().json();
    const tvPage = from => {
      const all = tv.entries.filter(e => e.path_display.toLowerCase().startsWith(tv.prefix));
      const n = tv.pageSize || all.length || 1;
      const entries = all.slice(from, from + n).map(e => ({ '.tag': 'file', size: 1000, server_modified: '2026-01-01T00:00:00Z', ...e, name: e.path_display.split('/').pop() }));
      return Response.json({ entries, has_more: from + n < all.length, cursor: 'tv:' + (from + n) });
    };
    if (u.pathname.endsWith('/continue') && String(body.cursor).startsWith('tv:')) { tv.lists++; return tvPage(+String(body.cursor).slice(3)); }
    // 剧集树只管 /Movies 以外的递归列目录（/api/all 列片库也是递归的，照旧交给下面那段）
    if (body.recursive && !/^\/movies(\/|$)/i.test(body.path || '')) {
      tv.lists++;
      tv.prefix = String(body.path || '').toLowerCase() + '/';
      if (!tv.entries.some(e => e.path_display.toLowerCase().startsWith(tv.prefix)))
        return Response.json({ error_summary: 'path/not_found/..', error: { '.tag': 'path', path: { '.tag': 'not_found' } } }, { status: 409 });
      return tvPage(0);
    }
  }
  if (u.host === 'api.dropboxapi.com' && u.pathname === '/2/files/list_folder') {
    const { path: p } = await req.json();
    const dir = localPath(p || '/Movies');
    const entries = fs.readdirSync(dir).filter(f => fs.statSync(path.join(dir, f)).isFile())
      .map(f => ({ '.tag': 'file', ...meta(`${p || '/Movies'}/${f}`) }));
    return Response.json({ entries, has_more: false, cursor: 'c' });
  }
  if (u.host === 'api.opensubtitles.com') {
    const p = u.pathname.replace(/^\/api\/v1/, '');
    const body = req.method === 'POST' ? await req.clone().json().catch(() => null) : null;
    os.calls.push({ method: req.method, path: p, search: u.search.slice(1), q: Object.fromEntries(u.searchParams), body,
      key: req.headers.get('api-key'), ua: req.headers.get('user-agent'), auth: req.headers.get('authorization') });
    if (!req.headers.get('api-key')) return Response.json({ message: 'missing api key' }, { status: 401 });
    // API Key 不对：OpenSubtitles 一律 403
    if (req.headers.get('api-key') === 'bad-key') return Response.json({ message: 'You cannot consume this service' }, { status: 403 });
    if (os.down) return Response.json({ message: 'service unavailable' }, { status: 503 });
    if (p === '/infos/user') {
      if (req.headers.get('authorization') !== `Bearer ${os.token}`) return Response.json({ message: 'unauthorized' }, { status: 401 });
      return Response.json({ data: { allowed_downloads: 100, remaining_downloads: os.remaining, downloads_count: 100 - os.remaining,
        level: 'Sub leecher', user_id: 4242, vip: false, ext_installed: false } });
    }
    if (p === '/infos/formats') return Response.json({ data: { output_formats: ['srt', 'vtt', 'ass'] } });
    if (p === '/login') {
      if (os.loginRate) return Response.json({ message: 'Throttle limit reached. Retry later.' }, { status: 429 });
      // 被拒时回包里带上用户名（测 Worker 回给 App 之前把它拿掉）
      return os.loginOk ? Response.json({ token: os.token, base_url: 'api.opensubtitles.com', user: { allowed_downloads: 100 } })
        : Response.json({ message: `Error, invalid username/password (${body && body.username})`, status: 401 }, { status: 401 });
    }
    if (p === '/subtitles') {
      // os.slow(q) → 这一次多等多少毫秒（目录、中文那条一快一慢）
      const slow = os.slow && os.slow(Object.fromEntries(u.searchParams));
      if (slow) await new Promise(r => setTimeout(r, slow));
      // 不带 languages：所有语言（v25.17 的目录）；os.perPage：每页几条（测翻页）
      const q = Object.fromEntries(u.searchParams), langs = q.languages ? q.languages.split(',') : null;
      const all = os.subs.filter(x => (!langs || langs.includes(x.language)) && (
        (q.moviehash && x.moviehash === q.moviehash) || (q.tmdb_id && String(x.tmdb_id) === q.tmdb_id) ||
        (q.parent_tmdb_id && String(x.parent_tmdb_id) === q.parent_tmdb_id) || (q.imdb_id && String(x.imdb_id) === q.imdb_id) ||
        (q.query && (x.query || '').toLowerCase() === q.query)));
      const per = os.perPage || 60, page = Math.max(1, +(q.page || 1)), pages = Math.max(1, Math.ceil(all.length / per));
      const data = all.slice((page - 1) * per, page * per)
        .map(x => ({ id: String(x.id), type: 'subtitle', attributes: {
          language: x.language, download_count: x.downloads || 0, fps: x.fps || 0, release: x.release || '',
          moviehash_match: !!(q.moviehash && x.moviehash === q.moviehash), machine_translated: !!x.mt, ai_translated: !!x.ai,
          from_trusted: !!x.trusted, foreign_parts_only: !!x.fpo, hearing_impaired: false, feature_details: x.feature || {},
          files: [{ file_id: x.file_id, file_name: (x.release || 'sub') + '.srt' }] } }));
      return Response.json({ total_count: all.length, total_pages: pages, page, per_page: per, data });
    }
    if (p === '/download') {
      if (os.quota) return Response.json({ message: 'You have downloaded your allowed 20 subtitles for 24h', reset_time_utc: new Date(Date.now() + 3600e3).toISOString() }, { status: 406 });
      return Response.json({ link: `https://dl.os.mock/${body && body.file_id}.srt`, file_name: 'sub.srt', requests: 1, remaining: os.dlRemaining ?? 99, message: '', reset_time: '', reset_time_utc: '' });
    }
    return Response.json({ message: 'not found' }, { status: 404 });
  }
  if (u.host === 'api.themoviedb.org') {
    const p = u.pathname.replace(/^\/3/, ''), q = Object.fromEntries(u.searchParams);
    tmdb.calls.push({ path: p, q });
    if (!q.api_key) return Response.json({ status_message: 'Invalid API key' }, { status: 401 });
    if (tmdb.fail && tmdb.fail(p, q)) return Response.json({ status_message: 'Internal error' }, { status: 500 });
    const show = id => tmdb.shows.find(x => String(x.id) === String(id));
    const zhQ = q.language === 'zh-CN';
    const credits = x => ({
      cast: ((x.credits && x.credits.cast) || []).map((c, i) => ({ id: c.id, name: zhQ ? c.zh : c.en, character: c.character || '', profile_path: c.profile || null, order: i })),
      crew: ((x.credits && x.credits.crew) || []).map(c => ({ job: c.job, name: zhQ ? c.zh : c.en })),
    });
    const brief = x => ({ id: x.id, name: q.language === 'zh-CN' ? x.name : x.original, original_name: x.original, first_air_date: x.first,
      original_language: x.lang || 'en', origin_country: x.countries || ['US'],
      poster_path: !zhQ && x.posterEn ? x.posterEn : `/p${x.id}.jpg`, backdrop_path: `/b${x.id}.jpg`,
      overview: (zhQ ? x.overview : x.overviewEn) || '', vote_average: 8 });
    if (p === '/search/tv') {
      const ql = (q.query || '').toLowerCase();
      const res = tmdb.shows.filter(x => [x.name, x.original, ...(x.q || [])].some(n => n && n.toLowerCase() === ql) &&
        (!q.year || x.first.startsWith(q.year) || x.seasons.some(se => (se.air || '').startsWith(q.year))));
      return Response.json({ results: res.map(brief) });
    }
    /* 电影：zh-CN 回中文名，en-US 回英文名（x.en，没写就是文件里那个英文名 x.query）；original_title 是原名。
       x.q：这部片还会被哪些搜索词搜到（真 TMDB 是模糊搜索 ——「Dune」会同时搜出 1984、2021 与《沙丘2》）；
       排序按 x.pop 从高到低（模拟「热门的错片排在第一」）；x.poster === null 表示 TMDB 上没有海报；
       x.aka：别名表 / 各语言译名（罗马音、繁体等，拿不准时才去取） */
    const movieEn = x => x.en || x.original || x.query || x.title;
    const movieBrief = x => ({ id: x.id, title: q.language === 'zh-CN' ? x.title : movieEn(x), original_title: x.original || movieEn(x),
      original_language: x.lang || 'en', release_date: x.date, poster_path: x.poster === null ? null : (!zhQ && x.posterEn ? x.posterEn : (x.poster || '/m.jpg')),
      backdrop_path: x.backdrop, overview: (zhQ ? x.overview : x.overviewEn) || '', vote_average: x.rating || 7, vote_count: x.votes != null ? x.votes : 100, popularity: x.pop || 0,
      genre_ids: x.genres || [18] });
    const detailGenres = x => (x.detailGenres ? x.detailGenres.map(g => ({ id: g.id, name: zhQ ? g.zh : g.en })) : [{ name: '剧情' }]);
    if (p === '/search/movie') {
      const ql = (q.query || '').toLowerCase();
      const res = tmdb.movies.filter(x => [x.query || x.title, ...(x.q || [])].some(n => String(n).toLowerCase() === ql)
        && (!q.year || String(x.date || '').startsWith(q.year)))
        .sort((a, b) => (b.pop || 0) - (a.pop || 0));
      return Response.json({ results: res.map(movieBrief) });
    }
    let mm = /^\/movie\/(\d+)$/.exec(p);
    if (mm) {
      const x = tmdb.movies.find(z => String(z.id) === mm[1]);
      if (!x) return Response.json({ status_message: 'not found' }, { status: 404 });
      return Response.json({ ...movieBrief(x), runtime: 120, genres: detailGenres(x), imdb_id: 'tt' + x.id,
        origin_country: x.countries || ['US'], production_countries: (x.countries || ['US']).map(c => ({ iso_3166_1: c, name: c })),
        alternative_titles: { titles: (x.aka || []).map(t => ({ iso_3166_1: 'JP', title: t })) },
        translations: { translations: [{ iso_639_1: 'zh', data: { title: x.title } }, { iso_639_1: 'en', data: { title: movieEn(x) } }] } });
    }
    /* x.images：这部电影的 /movie/:id/images（logos / posters / backdrops 原样回）；没写的照旧 404（字标那一问没问成） */
    mm = /^\/movie\/(\d+)\/images$/.exec(p);
    if (mm) {
      const x = tmdb.movies.find(z => String(z.id) === mm[1]);
      if (x && x.images) return Response.json(x.images);
    }
    mm = /^\/movie\/(\d+)\/credits$/.exec(p);
    if (mm) {
      const x = tmdb.movies.find(z => String(z.id) === mm[1]);
      if (x && x.credits) return Response.json(credits(x));
    }
    /* 演员（Stream v25.25 的测试用）：/person/:id、/person/:id/combined_credits，按 language 回中文 / 英文那一份 */
    mm = /^\/person\/(\d+)(\/combined_credits)?$/.exec(p);
    if (mm) {
      const x = tmdb.people.find(z => String(z.id) === mm[1]);
      if (!x) return Response.json({ status_message: 'not found' }, { status: 404 });
      if (mm[2]) return Response.json({ cast: (x.credits || []).map(c => ({ id: c.id, media_type: c.media_type, character: c.character || '',
        ...(c.media_type === 'tv' ? { name: zhQ ? c.zh : c.en, first_air_date: c.date } : { title: zhQ ? c.zh : c.en, release_date: c.date }) })) });
      const t = (zhQ ? x.zh : x.en) || {};
      return Response.json({ id: x.id, name: t.name || '', biography: t.biography || '', birthday: x.birthday || null, deathday: null,
        place_of_birth: x.place || null, known_for_department: 'Acting', profile_path: x.profile || null });
    }
    let m = /^\/(movie|tv)\/(\d+)\/videos$/.exec(p);
    if (m) return Response.json({ id: +m[2], results: (tmdb.videos[m[1] + '/' + m[2]] || [])
      .filter(v => (q.include_video_language || 'en').split(',').includes(v.iso_639_1 === null ? 'null' : v.iso_639_1)) });
    m = /^\/find\/(tt\d+)$/.exec(p);
    if (m) return Response.json(tmdb.find[m[1]] || { movie_results: [], tv_results: [] });
    m = /^\/tv\/(\d+)$/.exec(p);
    if (m && show(m[1])) {
      const x = show(m[1]);
      return Response.json({ ...brief(x), seasons: x.seasons.map(se => ({ season_number: se.n, air_date: se.air, episode_count: se.count })),
        genres: detailGenres(x), episode_run_time: [50], external_ids: { imdb_id: 'tt' + x.id } });
    }
    m = /^\/tv\/(\d+)\/season\/(\d+)$/.exec(p);
    if (m && show(m[1])) {
      const se = show(m[1]).seasons.find(z => z.n === +m[2]);
      if (!se) return Response.json({ status_message: 'not found' }, { status: 404 });
      const zh = q.language === 'zh-CN';
      return Response.json({ name: `第 ${se.n} 季`, episodes: (se.eps || []).map((e, i) => ({ episode_number: i + 1,
        name: zh ? e.zh : e.en, overview: zh ? (e.overview || '') : 'EN: ' + e.en, still_path: e.still || null, runtime: 50, air_date: se.air })) });
    }
    /* x.logo：这部剧的字标文件（默认 /logo.png）；null = TMDB 上没有字标 */
    m = /^\/tv\/(\d+)\/images$/.exec(p);
    if (m && show(m[1])) return Response.json({ logos: show(m[1]).logo === null ? [] : [{ file_path: show(m[1]).logo || '/logo.png', iso_639_1: 'zh', aspect_ratio: 3 }],
      posters: [{ file_path: '/titled.jpg', iso_639_1: 'en', vote_average: 9 }, { file_path: '/clean.jpg', iso_639_1: null, vote_average: 5 }], backdrops: [] });
    m = /^\/tv\/(\d+)\/credits$/.exec(p);
    if (m && show(m[1])) return Response.json(credits(show(m[1])));
    return Response.json({ status_message: 'not found' }, { status: 404 });
  }
  if (u.host === 'uts-api.itunes.apple.com') {
    const term = u.searchParams.get('searchTerm') || '';
    uts.calls.push(u.pathname + (term ? '?' + term : ''));
    if (uts.fail) return new Response('upstream error', { status: 500 });
    if (u.pathname === '/uts/v3/search') {
      const fold = x => String(x || '').toLowerCase().replace(/[^a-z0-9]+/g, '');
      const items = [...uts.shows.map(x => ({ ...x, type: 'Show' })), ...uts.movies.map(x => ({ ...x, type: 'Movie' }))]
        .filter(x => fold(x.title).includes(fold(term)))
        .map(x => ({ type: x.type, id: x.id, title: x.title, releaseDate: x.year ? `${x.year}-06-01T00:00:00Z` : undefined, images: x.search || {} }));
      return Response.json({ data: { canvas: { shelves: [{ items }] } } });
    }
    const mm = /^\/uts\/v3\/movies\/(.+)$/.exec(u.pathname);
    const mv = mm && uts.movies.find(x => x.id === mm[1]);
    if (mv) return Response.json({ data: { content: { title: mv.title, images: mv.details || {} }, canvas: { shelves: mv.shelves || [] } } });
    return Response.json({ errors: [{ message: 'not found' }] }, { status: 404 });
  }
  if (u.host === 'itunes.apple.com' && itunes.results) {
    itunes.calls++;
    return Response.json({ resultCount: itunes.results.length, results: itunes.results });
  }
  if (u.host === 'api.graphql.imdb.com') {
    imdb.calls++;
    if (imdb.status !== 200) return new Response('<html><body>403 Forbidden</body></html>', { status: imdb.status, headers: { 'Content-Type': 'text/html' } });
    return Response.json({ data: { title: imdb.title } });
  }
  if (u.host === 'audio.test' && audioTx.worker) {
    audioTx.calls++;
    return audioTx.worker.fetch(req, { AUDIO_TX_KEY: audioTx.key });
  }
  if (u.host === 'dl.os.mock') {
    const f = os.files[u.pathname.slice(1).replace(/\.srt$/, '')];
    if (!f) return new Response('gone', { status: 404 });
    return new Response(f.bytes || f.text, { headers: { 'Content-Type': 'application/x-subrip' } });
  }
  if (u.host === 'dl.mock') {
    const file = localPath(u.searchParams.get('p'));
    const size = fs.statSync(file).size;
    const m = /bytes=(\d+)-(\d*)/.exec(req.headers.get('Range') || '');
    const start = m ? +m[1] : 0, end = m && m[2] ? Math.min(size - 1, +m[2]) : size - 1;
    stats.fetches++; stats.bytes += end - start + 1; stats.ranges.push([path.basename(file), start, end]);
    let body = Readable.toWeb(fs.createReadStream(file, { start, end, highWaterMark: 65536 }));
    if (net.chunkDelayMs > 0) {
      const ms = net.chunkDelayMs;
      body = body.pipeThrough(new TransformStream({ async transform(c, ctl) { await new Promise(r => setTimeout(r, ms)); ctl.enqueue(c); } }));
    }
    if (net.fail && net.fail(path.basename(file), start, end)) {
      let n = 0;
      body = body.pipeThrough(new TransformStream({ transform(c, ctl) { if (n++) ctl.error(new Error('injected upstream failure')); else ctl.enqueue(c); } }));
    }
    return new Response(body, { status: m ? 206 : 200, headers: { 'Content-Range': `bytes ${start}-${end}/${size}` } });
  }
  return new Response('blocked in test', { status: 404 });
};

export const env = { AUTH_SECRET: SECRET, DROPBOX_REFRESH_TOKEN: 'x', DROPBOX_APP_KEY: 'x', DROPBOX_APP_SECRET: 'x', ROOT_FOLDER: '/Movies' };
export const pending = [];
export const ctx = { waitUntil(p) { pending.push(Promise.resolve(p).catch(() => {})); }, passThroughOnException() {} };
export const worker = (await import(path.join(HERE, '..', 'Stream_v25.js'))).default;

export function token(p) {
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const sig = crypto.createHmac('sha256', SECRET).update(`${p}|${exp}`).digest('hex');
  return `${exp}.${sig}.${Buffer.from(p).toString('base64url')}`;
}
export const call = (url, method = 'GET', headers = {}, host = 'w.test') =>
  worker.fetch(new Request(`https://${host}${url}`, { method, headers }), env, ctx);

/** 把 ../audio-tx 作为 Service Binding 挂上（tx.wasm 存在时） */
/** 转码 Worker 的公网地址替身（AUDIO_TX_URL = https://audio.test）：key = 它那边配的 AUDIO_TX_KEY，calls 记次数 */
export const audioTx = { worker: null, key: '', calls: 0 };
export async function bindAudioTx() {
  const dir = path.join(HERE, '..', 'audio-tx');
  globalThis.__TX_WASM = new WebAssembly.Module(fs.readFileSync(path.join(dir, 'tx.wasm')));
  const src = fs.readFileSync(path.join(dir, 'worker.js'), 'utf8').replace("import wasm from './tx.wasm';", 'const wasm = globalThis.__TX_WASM;');
  fs.writeFileSync(path.join(HERE, '_txworker.mjs'), src);
  const tx = (await import(path.join(HERE, '_txworker.mjs'))).default;
  audioTx.worker = tx;
  env.AUDIO_TX = { fetch: (url, init) => tx.fetch(new Request(url, init)) };
}

/** 取一个文件的全部 HLS 产物：主列表、各媒体列表、init+分段拼成的 mp4、字幕 VTT */
export async function dump(file, out) {
  fs.rmSync(out, { recursive: true, force: true });
  fs.mkdirSync(out, { recursive: true });
  const base = `/hls/${token(file)}/`;
  const master = await (await call(base + 'master.m3u8')).text();
  fs.writeFileSync(path.join(out, 'master.m3u8'), master);
  const uris = [...master.matchAll(/URI="([^"]+)"/g)].map(m => m[1])
    .concat(master.split('\n').filter(l => l && !l.startsWith('#')));
  const result = { master, playlists: {} };
  for (const u of uris) {
    const pl = await (await call(base + u)).text();
    const dir = u.replace(/[^/]+$/, ''), name = u.split('/').pop().replace('.m3u8', '');
    const map = /#EXT-X-MAP:URI="([^"]+)"/.exec(pl);
    const segs = pl.split('\n').filter(l => l && !l.startsWith('#'));
    const parts = [];
    if (map) parts.push(Buffer.from(await (await call(base + dir + map[1])).arrayBuffer()));
    for (const s of segs) {
      const r = await call(base + dir + s);
      if (r.status !== 200) throw new Error(`${u} ${s}: HTTP ${r.status} ${await r.text()}`);
      const b = Buffer.from(await r.arrayBuffer());
      if (s.endsWith('.vtt')) fs.writeFileSync(path.join(out, `${name}_${s.split('/').pop()}`), b);
      else parts.push(b);
    }
    if (parts.length) fs.writeFileSync(path.join(out, `${name}.mp4`), Buffer.concat(parts));
    result.playlists[name] = { text: pl, segments: segs.length };
  }
  await Promise.all(pending);
  return result;
}

/** 从 Worker 源码里取内部函数（RPU 解析等），给单元测试用 */
export async function internals() {
  const vm = await import('node:vm');
  const src = fs.readFileSync(path.join(HERE, '..', 'Stream_v25.js'), 'utf8')
    .replace(/^export default \{/m, 'globalThis.__worker = {') + '\n;globalThis.__k = { HLS_VER, HLS_IDX_CACHE };';
  const c = vm.createContext({ TextDecoder, TextEncoder, btoa, atob, console, Request, Response, Headers, URL,
    URLSearchParams, crypto: globalThis.crypto, setTimeout, clearTimeout, AbortController, AbortSignal, ReadableStream,
    DecompressionStream, Blob, caches: globalThis.caches, fetch: globalThis.fetch });
  vm.runInContext(src, c);
  return c;
}
