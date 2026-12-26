// 假的 plex.tv 和假的 Plex 服务器：回应的样子、状态码照官方的接口说明（developer.plex.tv/pms）。故意严：
// · 没写客户端编号的 400，令牌不对的 401（账户的令牌拿来问服务器也是 401），没说要 JSON 的给 XML；
// · 分页只认 X-Plex-Container-Start / Size，不写的最多给 LIMIT 条；写了 limit 的不说一共多少；
// · 取文件要先问过 decision（同一个会话编号），没问过的 503；在外面、又没有订阅的 403；
// · 不认识的参数、地址记进 odd，测试最后要是空的
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

export const CLIENT = 'x-plex-client-identifier', TOKEN = 'x-plex-token';

/** 库：每部电影、每一集都是 file 那一份 */
export function library(file) {
  const size = fs.statSync(file).size, name = path.basename(file), t0 = 1_760_000_000;
  const media = (id, more = {}, parts = 1) => ({
    id, duration: 60_000 * parts, bitrate: 8000, width: 3840, height: 1600, aspectRatio: 2.35, audioChannels: 6, audioCodec: 'eac3', videoCodec: 'hevc', videoResolution: '4k', container: 'mkv', videoFrameRate: '24p',
    Part: Array.from({ length: parts }, (_, i) => ({ id: id * 10 + i, key: `/library/parts/${id * 10 + i}/${t0}/file.mkv`, duration: 60_000, file: `/data/${id}/${name.replace(/\.mkv$/, '')}${parts > 1 ? ` - cd${i + 1}` : ''}.mkv`, size, container: 'mkv' })), ...more,
  });
  const movie = (id, title, year, tmdb, more = {}) => ({
    ratingKey: String(id), key: `/library/metadata/${id}`, guid: `plex://movie/5d${id}`, type: 'movie', title, year, summary: `${title}的简介`, rating: 5.1, audienceRating: 7.8, duration: 60_000, addedAt: t0 + id, updatedAt: t0 + id,
    originallyAvailableAt: `${year}-05-0${1 + id % 9}`, thumb: `/library/metadata/${id}/thumb/${t0 + id}`, art: `/library/metadata/${id}/art/${t0 + id}`, librarySectionID: 1, librarySectionTitle: '电影',
    Genre: [{ id: 11 + id % 2, tag: id % 2 ? '科幻' : '剧情' }], Media: [media(id * 100)], Guid: tmdb ? [{ id: `imdb://tt00${id}000` }, { id: `tmdb://${tmdb}` }] : [], ...more,
  });
  const movies = Array.from({ length: 130 }, (_, i) => movie(1001 + i, `片${String(i + 1).padStart(3, '0')}`, 2000 + i % 25, 5001 + i));
  // 两个版本；带片头片尾、章节、演员、预告片、外挂字幕
  Object.assign(movies[0], { title: '甲片', originalTitle: 'Alpha', Media: [media(100100, { id: 100100 }), media(100101, { width: 1920, height: 800, videoResolution: '1080', videoCodec: 'h264', editionTitle: '加长版' })] });
  movies[1].Media = [media(100200, {}, 2)]; movies[1].duration = 120_000; movies[1].title = '两段片';
  movies[2].viewCount = 1; movies[2].lastViewedAt = t0 + 500;
  delete movies[3].Guid; movies[3].guid = 'com.plexapp.agents.themoviedb://777?lang=zh';
  const home = [movie(3001, '生日', 2024, null, { librarySectionID: 3, subtype: 'clip', guid: 'com.plexapp.agents.none://a', addedAt: t0 + 9000 })];
  const show = { ratingKey: '2001', key: '/library/metadata/2001/children', type: 'show', title: '乙剧', year: 2022, summary: '一部剧', audienceRating: 8.2, index: 1, childCount: 2, leafCount: 5, viewedLeafCount: 1, addedAt: t0 + 10, updatedAt: t0 + 10,
    thumb: `/library/metadata/2001/thumb/${t0}`, art: `/library/metadata/2001/art/${t0}`, originallyAvailableAt: '2022-01-02', librarySectionID: 2, Genre: [{ id: 21, tag: '悬疑' }], Guid: [{ id: 'tmdb://8801' }] };
  const other = { ...show, ratingKey: '2050', key: '/library/metadata/2050/children', title: '丙剧', leafCount: 1, viewedLeafCount: 0, addedAt: t0 + 20, Guid: [{ id: 'tmdb://8802' }], Genre: [{ id: 22, tag: '喜剧' }] };
  const season = (id, n, leaves, seen) => ({ ratingKey: String(id), key: `/library/metadata/${id}/children`, parentRatingKey: '2001', type: 'season', title: n ? `第 ${n} 季` : '特别篇', index: n, leafCount: leaves, viewedLeafCount: seen, addedAt: t0, thumb: `/library/metadata/${id}/thumb/${t0}`, parentTitle: '乙剧', librarySectionID: 2 });
  const seasons = [season(2010, 0, 1, 0), season(2011, 1, 3, 1), season(2012, 2, 1, 0)];
  const episode = (id, s, n, more = {}) => ({ ratingKey: String(id), key: `/library/metadata/${id}`, parentRatingKey: String(2010 + s), grandparentRatingKey: '2001', type: 'episode', title: `集${n}`, grandparentTitle: '乙剧', parentIndex: s, index: n, summary: '这一集', duration: 60_000,
    addedAt: t0 + 100 + id, originallyAvailableAt: '2022-02-02', thumb: `/library/metadata/${id}/thumb/${t0}`, grandparentThumb: show.thumb, grandparentArt: show.art, librarySectionID: 2, Media: [media(id * 100)], ...more });
  const episodes = [episode(2101, 0, 1), episode(2111, 1, 1, { viewCount: 1, lastViewedAt: t0 + 900 }), episode(2112, 1, 2), episode(2113, 1, 3), episode(2121, 2, 1)];
  const clip = (id, subtype, own = true) => ({ ratingKey: String(id), key: `/library/metadata/${id}`, type: 'clip', subtype, title: subtype === 'trailer' ? '预告' : '花絮', duration: 60_000, thumb: `/library/metadata/${id}/thumb/${t0}`, Media: [own ? media(id * 100) : { id, Part: [{ id, key: '/services/iva/assets/9/video.mp4' }] }] });
  const extras = [clip(4001, 'trailer'), clip(4002, 'behindTheScenes'), clip(4003, 'trailer', false)];
  return { size, file, movies, home, shows: [show, other], seasons, episodes, extras, t0 };
}

/** 单独取一部时才有的 */
const deep = { '1001': (t0) => ({
  Role: [{ id: 501, tag: '演员甲', role: '主角', thumb: 'https://metadata-static.plex.tv/people/1.jpg' }], Director: [{ id: 502, tag: '导演乙' }],
  Image: [{ type: 'coverPoster', url: `/library/metadata/1001/thumb/${t0}` }, { type: 'clearLogo', url: `/library/metadata/1001/clearLogo/${t0}` }],
}) };
const streams = part => [
  { id: part * 10 + 1, streamType: 1, codec: 'hevc', index: 0, width: 3840, height: 1600, bitDepth: 10, colorTrc: 'smpte2084', DOVIPresent: true, DOVIProfile: 8, DOVIBLCompatID: 1, default: true, displayTitle: '4K DoVi/HDR10 (HEVC Main 10)' },
  { id: part * 10 + 2, streamType: 2, codec: 'eac3', index: 1, channels: 6, languageTag: 'en', languageCode: 'eng', selected: true, extendedDisplayTitle: 'English (EAC3 5.1 Atmos)' },
  { id: part * 10 + 3, streamType: 3, codec: 'srt', key: `/library/streams/${part * 10 + 3}`, languageTag: 'zh', languageCode: 'chi', title: '简体' },
  { id: part * 10 + 4, streamType: 3, codec: 'pgs', index: 2, languageTag: 'en', languageCode: 'eng' }];

export function plexServer(L, S, account) {
  const log = [], odd = [], sessions = new Map(), all = () => [...L.movies, ...L.home, ...L.shows, ...L.seasons, ...L.episodes, ...L.extras];
  let spin = 1;
  const find = id => all().find(i => i.ratingKey === id);
  const known = new Set(['type', 'sort', 'includeGuids', 'limit', 'unwatched', 'unwatchedLeaves', 'resolution', 'episode.resolution', 'year', 'genre', 'checkFiles', 'includeMarkers', 'includeChapters', 'includeExtras', 'query', 'sectionId', 'excludeAllLeaves', 'count',
    'identifier', 'key', 'ratingKey', 'state', 'time', 'duration', 'offline', 'updated', 'X-Plex-Session-Identifier', 'url', 'width', 'height', 'minSize', 'upscale', 'format', 'quality',
    'path', 'mediaIndex', 'partIndex', 'directPlay', 'directStream', 'directStreamAudio', 'hasMDE', 'protocol', 'location', 'subtitles', 'transcodeSessionId', 'maxVideoBitrate', 'X-Plex-Client-Profile-Extra', 'X-Plex-Client-Profile-Name']);
  const server = http.createServer((q, r) => {
    const u = new URL(q.url, 'http://x'), p = u.pathname, a = u.searchParams, h = q.headers, base = { Date: new Date().toUTCString() };
    const end = (code, v, more = {}) => { r.writeHead(code, { 'content-type': 'application/json', ...base, ...more }); r.end(v === undefined ? '' : JSON.stringify(v)); };
    if (p !== '/__') log.push(`${q.method} ${p}${u.search}`);
    if (S.down) return q.socket.destroy();
    if (S.starting) return end(503, { Response: { code: 503, title: 'Maintenance', state: 'genericStartup' } }, { 'Retry-After': '1' });
    if (p === '/identity') return end(200, { MediaContainer: { size: 0, claimed: true, machineIdentifier: S.machine, version: '1.43.6.1' } });
    if (!h[CLIENT] || h['x-plex-product'] !== 'Cuven Max' || h['x-plex-platform'] !== 'iOS') return end(400);
    if (h[TOKEN] !== S.token || S.sour) return end(401);
    for (const k of a.keys()) if (!known.has(k)) odd.push(`${p} ${k}`);

    // 文件
    let m = p.match(/^\/library\/parts\/(\d+)\/\d+\/file\.mkv$/);
    if (m) {
      const sid = a.get('X-Plex-Session-Identifier') ?? h['x-plex-session-identifier'];
      if (S.away) return end(403);
      if (S.busy) return end(509);
      if (!sessions.get(sid)?.direct) return end(503);
      const range = h.range?.match(/^bytes=(\d+)-(\d*)$/), from = range ? +range[1] : 0, to = Math.min(range?.[2] ? +range[2] : L.size - 1, L.size - 1);
      r.writeHead(range ? 206 : 200, { ...base, 'content-type': 'video/x-matroska', 'content-length': to - from + 1, 'accept-ranges': 'bytes', ...range ? { 'content-range': `bytes ${from}-${to}/${L.size}` } : {} });
      return fs.createReadStream(L.file, { start: from, end: to }).pipe(r);
    }
    m = p.match(/^\/library\/streams\/(\d+)\.(\w+)$/);
    if (m) { if (m[1].endsWith('4')) return end(501); r.writeHead(200, base); return r.end('1\n00:00:01,000 --> 00:00:02,000\n你好\n'); }
    if (p === '/photo/:/transcode') {
      // 取原图的那一下要自己带令牌
      const from = new URL(a.get('url'), 'http://x');
      if (a.get('url').startsWith('/') && from.searchParams.get('X-Plex-Token') !== S.token) return end(403);
      if (S.nophoto) return end(500);
      r.writeHead(200, { ...base, 'content-type': 'image/' + (a.get('format') === 'png' ? 'png' : 'jpeg') }); return r.end(`${from.pathname} ${a.get('width')}x${a.get('height')} ${a.get('format')} ${a.get('minSize')}`);
    }
    if (/^\/library\/metadata\/\d+\/(thumb|art|clearLogo)\/\d+$/.test(p)) { r.writeHead(200, { ...base, 'content-type': 'image/jpeg' }); return r.end('raw ' + p); }

    // 转出来的一段：头里的参数集写着 BT.709（ExternalShade 看的就是它）
    const made = /^\/video\/:\/transcode\/universal\/session\/1\/base\/(index\.m3u8|header|\d+\.m4s)$/.exec(p)?.[1];
    if (made) return r.writeHead(200, base), r.end(made === 'index.m3u8' ? '#EXTM3U\n#EXT-X-MAP:URI="header"\n#EXTINF:30,\n00000.m4s\n#EXTINF:30,\n00001.m4s\n#EXT-X-ENDLIST\n'
      : made === 'header' ? Buffer.concat([Buffer.from('avcC'), Buffer.from('01640028ffe1001c67640028acd9405005bb016a020202800000030080000019078c18cb01000468ef8fcb', 'hex')]) : Buffer.alloc(64));
    if (p === '/video/:/transcode/universal/start.m3u8') return sessions.get(a.get('X-Plex-Session-Identifier'))?.hls ? (r.writeHead(200, base), r.end('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nsession/1/base/index.m3u8\n')) : end(400);
    if (!/json/.test(h.accept ?? '')) { r.writeHead(200, { 'content-type': 'text/xml' }); return r.end('<?xml version="1.0"?><MediaContainer size="0"/>'); }
    // 列表：照 X-Plex-Container-* 切
    const page = (l, { key = 'Metadata', more = {} } = {}) => {
      if (a.has('limit')) l = l.slice(0, +a.get('limit'));
      const start = +(h['x-plex-container-start'] ?? 0), size = Math.min(+(h['x-plex-container-size'] ?? S.cap ?? 1000), S.cap ?? 1000), cut = l.slice(start, start + size);
      end(200, { MediaContainer: { size: cut.length, offset: start, totalSize: l.length, allowSync: true, ...more, [key]: cut } });
    };
    const plain = i => { const { Guid, ...x } = i; return a.get('includeGuids') === '1' && Guid ? { ...x, Guid } : x; };
    if (a.has('sort') && !/^(random|(titleSort|addedAt|episode\.addedAt|originallyAvailableAt|audienceRating|lastViewedAt|duration)(:desc)?)$/.test(a.get('sort'))) odd.push(`sort ${a.get('sort')}`);
    if (a.get('sort') === 'random' && S.norandom) return end(400);
    const query = l => {
      const t = +a.get('type'), n = { 1: 'movie', 2: 'show', 4: 'episode' }[t];
      l = l.filter(i => i.type === n);
      if (a.get('unwatched') === '1') l = l.filter(i => !i.viewCount);
      if (a.get('unwatched') === '0') l = l.filter(i => i.viewCount);
      if (a.get('unwatchedLeaves') === '1') l = l.filter(i => i.viewedLeafCount < i.leafCount);
      if (a.has('year')) l = l.filter(i => a.get('year').split(',').includes(String(i.year)));
      if (a.has('genre')) l = l.filter(i => i.Genre?.some(g => a.get('genre').split(',').includes(String(g.id))));
      if (a.has('resolution')) l = l.filter(i => i.Media?.some(x => x.videoResolution === a.get('resolution')));
      if (a.get('sort') === 'random') { spin = (spin * 7 + 3) % 1009; const i = l.length ? spin % l.length : 0; return [...l.slice(i), ...l.slice(0, i)].map(plain); }
      const [by, dir] = (a.get('sort') ?? 'titleSort').split(':'), k = { titleSort: 'title', 'episode.addedAt': 'addedAt' }[by] ?? by;
      return [...l].sort((x, y) => (x[k] < y[k] ? -1 : x[k] > y[k] ? 1 : 0) * (dir === 'desc' ? -1 : 1)).map(plain);
    };
    const sections = [{ key: '1', type: 'movie', title: '电影', agent: 'tv.plex.agents.movie', hidden: 0 }, { key: '2', type: 'show', title: '剧集', agent: 'tv.plex.agents.series', hidden: 0 },
      { key: '3', type: 'movie', title: '家庭录像', agent: 'com.plexapp.agents.none', hidden: 0 }, { key: '4', type: 'artist', title: '音乐', agent: 'tv.plex.agents.music' }];
    const inside = id => [...L.movies, ...L.home, ...L.shows, ...L.episodes].filter(i => String(i.librarySectionID) === id);
    if (p === '/library/sections/all') return page(sections, { key: 'Directory' });
    if (p === '/library/all') return page(query([...L.movies, ...L.home, ...L.shows, ...L.episodes]));
    if ((m = p.match(/^\/library\/sections\/(\d+)\/all$/))) return page(query(inside(m[1])));
    if ((m = p.match(/^\/library\/sections\/(\d+)\/genre$/))) { const g = new Map(inside(m[1]).flatMap(i => i.Genre ?? []).map(x => [x.id, x.tag])); return page([...g].map(([id, tag]) => ({ key: S.longgenre ? `/library/sections/${m[1]}/all?genre=${id}` : String(id), title: tag, fastKey: `/library/sections/${m[1]}/all?genre=${id}` })), { key: 'Directory' }); }
    if (p === '/hubs/search') {
      const s = a.get('query'), hit = l => l.filter(i => i.title.includes(s) || (i.originalTitle ?? '').toLowerCase().includes(s.toLowerCase())).slice(0, +(a.get('limit') ?? 3)).map(({ Guid, Media, ...i }) => i), films = hit(L.movies), shows = hit(L.shows);
      if (!films.length && !shows.length) return end(404);
      return end(200, { MediaContainer: { size: 3, Hub: [{ hubIdentifier: 'show', type: 'show', size: shows.length, Directory: shows }, { hubIdentifier: 'movie', type: 'movie', size: films.length, Metadata: films }, { hubIdentifier: 'actor', type: 'actor', size: 1, Directory: [{ key: '/library/sections/1/all?actor=501', id: 501, tag: s }] }] } });
    }
    if (p === '/hubs/continueWatching') {
      const l = [...L.movies, ...L.episodes].filter(i => i.viewOffset && !i.hiddenFrom), next = L.episodes.find(i => i.index && !i.viewCount && !i.viewOffset && i.parentIndex === 1);
      return end(200, { MediaContainer: { size: 1, Hub: [{ hubIdentifier: 'home.continue', type: 'mixed', size: l.length, Metadata: [...l, ...next ? [next] : []].slice(0, +a.get('count')).map(plain) }] } });
    }
    if (p === '/library/people/501') return page([{ id: 501, tag: '演员甲', type: 'person', summary: '生平' }], { key: 'Directory' });
    if (p === '/library/people/501/media') return page([L.movies[0], L.shows[0]].map(plain));
    if ((m = p.match(/^\/library\/metadata\/([\d,]+)$/))) {
      const l = m[1].split(',').map(find).filter(Boolean).map(i => {
        const x = { ...plain(i), ...deep[i.ratingKey]?.(L.t0) };
        if (x.Media) x.Media = x.Media.map(v => ({ ...v, Part: v.Part.map(f => ({ ...f, Stream: streams(f.id) })) }));
        if (a.get('includeMarkers') === '1' && i.ratingKey === '1001') x.Marker = [{ id: 1, type: 'intro', startTimeOffset: 5000, endTimeOffset: 15000 }, { id: 2, type: 'commercial', startTimeOffset: 20000, endTimeOffset: 28000 }, { id: 3, type: 'credits', startTimeOffset: 40000, endTimeOffset: 45000 }, { id: 4, type: 'credits', startTimeOffset: 50000, endTimeOffset: 60000, final: true }];
        if (a.get('includeChapters') === '1' && i.ratingKey === '1001') x.Chapter = [{ index: 1, startTimeOffset: 0, endTimeOffset: 30000, tag: '开头' }, { index: 2, startTimeOffset: 30000, endTimeOffset: 60000, tag: '后来' }];
        if (a.get('includeExtras') === '1' && i.ratingKey === '1001') x.Extras = { size: L.extras.length, Metadata: L.extras };
        return x;
      });
      return l.length ? page(l) : end(404);
    }
    if ((m = p.match(/^\/library\/metadata\/(\d+)\/(children|allLeaves|similar|extras)$/))) {
      if (!find(m[1])) return end(404);
      if (m[2] === 'similar') return page(L.movies.slice(5, 5 + +(a.get('count') ?? 200)).map(plain));
      if (m[2] === 'extras') return page(m[1] === '1001' ? L.extras : []);
      const l = m[2] === 'allLeaves' ? L.episodes.filter(e => e.grandparentRatingKey === m[1]) : [...L.seasons, ...L.episodes].filter(e => e.parentRatingKey === m[1]);
      return page(m[2] === 'children' && find(m[1]).type === 'show' && a.get('excludeAllLeaves') !== '1' ? [{ key: `/library/metadata/${m[1]}/allLeaves`, title: '所有集' }, ...l] : l);
    }
    if (p === '/video/:/transcode/universal/decision') {
      const i = find(a.get('path')?.split('/').pop()), v = i?.Media?.[+a.get('mediaIndex')], f = v?.Part?.[+a.get('partIndex')], sid = a.get('X-Plex-Session-Identifier');
      if (!f || !sid) return end(400);
      const direct = a.get('directPlay') === '1' && a.get('hasMDE') === '1' && !S.nodirect, can = a.get('protocol') === 'hls' && /add-transcode-target/.test(a.get('X-Plex-Client-Profile-Extra') ?? '') && !S.notranscode;
      sessions.set(sid, { direct, hls: !direct && can });
      const how = direct ? 'directplay' : 'transcode';
      return end(200, { MediaContainer: { size: 1, generalDecisionCode: direct ? 1000 : can ? 1001 : 2000, directPlayDecisionCode: direct ? 1000 : 3000, transcodeDecisionCode: direct ? undefined : can ? 1001 : 2000, Metadata: [{ ...i, Media: [{ ...v, selected: true, Part: [{ ...f, decision: how, selected: true }] }] }] } });
    }
    // 改的
    const writes = m => S.old ? q.method === 'GET' : q.method === m;
    if (writes('POST') && p === '/:/timeline') {
      const i = find(a.get('ratingKey')); if (!i || a.get('key') !== `/library/metadata/${i.ratingKey}`) return end(400);
      if (a.has('time')) { const t = +a.get('time'), d = +a.get('duration'); if (d && t / d >= 0.9) { i.viewCount = (i.viewCount ?? 0) + 1; delete i.viewOffset; } else i.viewOffset = t; i.lastViewedAt = +(a.get('updated') ?? Math.floor(Date.now() / 1000)); delete i.hiddenFrom; }
      if (a.get('state') === 'stopped') sessions.delete(a.get('X-Plex-Session-Identifier'));
      return end(200, { MediaContainer: { size: 0, ...S.ended ? { terminationCode: 2006, terminationText: S.ended } : {} } });
    }
    if (writes('PUT') && (p === '/:/scrobble' || p === '/:/unscrobble')) {
      const i = find(a.get('key')); if (!i || a.get('identifier') !== 'com.plexapp.plugins.library') return end(400);
      for (const x of [i, ...L.episodes.filter(e => [e.parentRatingKey, e.grandparentRatingKey].includes(i.ratingKey))]) { x.viewCount = p === '/:/scrobble' ? (x.viewCount ?? 0) + 1 : 0; delete x.viewOffset; if (x.viewCount) x.lastViewedAt = Math.floor(Date.now() / 1000); }
      return end(200);
    }
    if (q.method === 'PUT' && p === '/actions/removeFromContinueWatching') { const i = find(a.get('ratingKey')); if (i) i.hiddenFrom = true; return end(i ? 200 : 404); }
    if (!S.old) odd.push(`${q.method} ${p}`);
    end(404);
  });
  return { server, log, odd, sessions, find };
}

/** plex.tv 那一半：登录、账户、有哪几台 */
export function plexTV(S, list) {
  const pins = new Map(), log = [];
  const server = http.createServer((q, r) => {
    const u = new URL(q.url, 'http://x'), p = u.pathname, h = q.headers, end = (code, v) => { r.writeHead(code, { 'content-type': 'application/json' }); r.end(v === undefined ? '' : JSON.stringify(v)); };
    log.push(`${q.method} ${p}`);
    if (!h[CLIENT] || !h['x-plex-product'] || !/json/.test(h.accept ?? '')) return end(400, { errors: [{ code: 1000, message: 'X-Plex-Client-Identifier is missing' }] });
    if (q.method === 'POST' && p === '/api/v2/pins') {
      if (u.searchParams.get('strong') !== 'true') return end(400);
      const pin = { id: 900 + pins.size, code: 'c0de' + pins.size, product: h['x-plex-product'], trusted: false, clientIdentifier: h[CLIENT], expiresIn: 1800, authToken: null };
      pins.set(String(pin.id), pin); return end(201, pin);
    }
    const m = p.match(/^\/api\/v2\/pins\/(\d+)$/);
    if (m) {
      const pin = pins.get(m[1]); if (!pin || pin.clientIdentifier !== h[CLIENT] || S.expired) return end(404);
      pin.asked = (pin.asked ?? 0) + 1;
      if (S.claims && pin.asked >= S.claims) pin.authToken = S.account;
      const { asked, ...v } = pin; return end(200, v);
    }
    if (h[TOKEN] !== S.account) return end(401);
    if (p === '/api/v2/user') return end(200, { id: 7, uuid: 'u7', username: 'me', friendlyName: '我' });
    if (q.method === 'DELETE' && p === '/api/v2/users/signout') { S.left = '1'; return end(204); }
    if (p === '/api/v2/resources') { if (u.searchParams.get('includeHttps') !== '1') return end(400); return end(200, list()); }
    end(404);
  });
  return { server, log };
}
