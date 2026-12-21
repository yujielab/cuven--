// 内容语言（Stream v25.25）：node tests/lang.mjs（不用样片）
// /api/tmdb、/api/tmdb-batch、/api/tmdb/season、/api/tmdb/person 带 lang=en 时回英文那一份；不带、或者别的值，回包和以前一样。
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log('  ✓', msg); } else { fail++; console.log('  ✗', msg); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
const exp = Math.floor(Date.now() / 1000) + 3600;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const get = async u => { const r = await H.call(u, 'GET', { Cookie: cookie }); const body = await r.json(); await settle(); return { status: r.status, cc: r.headers.get('cache-control') || '', body }; };
const post = async body => {
  const r = await H.worker.fetch(new Request('https://w.test/api/tmdb-batch', { method: 'POST', headers: { 'Content-Type': 'application/json', Cookie: cookie },
    body: JSON.stringify(body) }), H.env, H.ctx);
  const j = await r.json(); await settle();
  return { status: r.status, body: j };
};
/** 从这一刻起问了 TMDB 哪些（路径 + 语言） */
const since = n => H.tmdb.calls.slice(n).map(c => c.path + (c.q.language ? ' ' + c.q.language : ''));
const clear = () => { globalThis.caches.default.m.clear(); H.tmdb.calls.length = 0; };

H.env.TMDB_API_KEY = 'tmdb-test';
H.tmdb.movies = [
  { id: 949, title: '盗火线', query: 'Heat', date: '1995-12-15', overview: '中文简介：盗火线', overviewEn: 'A group of professional bank robbers.', posterEn: '/heat-en.jpg',
    backdrop: '/heat-bd.jpg', genres: [28, 80], detailGenres: [{ id: 28, zh: '动作', en: 'Action' }, { id: 80, zh: '犯罪', en: 'Crime' }, { id: 4242, zh: '新类型', en: 'New Genre' }],
    images: { logos: [{ file_path: '/heat-zh.png', iso_639_1: 'zh', aspect_ratio: 3 }, { file_path: '/heat-en.png', iso_639_1: 'en', aspect_ratio: 4 }],
      posters: [{ file_path: '/heat-clean.jpg', iso_639_1: null, vote_average: 5 }],
      backdrops: [{ file_path: '/bd-n.jpg', iso_639_1: null, vote_average: 6 }, { file_path: '/bd-zh.jpg', iso_639_1: 'zh', vote_average: 9 }, { file_path: '/bd-en.jpg', iso_639_1: 'en', vote_average: 8 }] },
    credits: { cast: [{ id: 1, zh: '阿尔·帕西诺', en: 'Al Pacino', character: 'Vincent Hanna', profile: '/ap.jpg' }], crew: [{ job: 'Director', zh: '迈克尔·曼', en: 'Michael Mann' }] } },
  { id: 550, title: '搏击俱乐部', query: 'Fight Club', date: '1999-10-15', overview: '中文简介：搏击俱乐部', overviewEn: '',
    images: { logos: [{ file_path: '/fc-zh.png', iso_639_1: 'zh', aspect_ratio: 3 }, { file_path: '/fc-null.png', iso_639_1: null, aspect_ratio: 2 }], posters: [], backdrops: [] } },
  { id: 12345, title: '寄生虫', query: 'Parasite', en: 'Parasite', original: '기생충', lang: 'ko', date: '2019-05-30', countries: ['KR'], overview: '中文简介：寄生虫', overviewEn: 'All unemployed.' },
];
H.tmdb.shows = [
  { id: 1399, name: '权力的游戏', original: 'Game of Thrones', first: '2011-04-17', overview: '中文简介：权游', overviewEn: 'Seven noble families.',
    credits: { cast: [{ id: 2, zh: '艾米莉亚·克拉克', en: 'Emilia Clarke', character: 'Daenerys' }], crew: [{ job: 'Executive Producer', zh: '大卫·贝尼奥夫', en: 'David Benioff' }] },
    seasons: [{ n: 1, air: '2011-04-17', count: 10, eps: [{ zh: '凛冬将至', en: 'Winter Is Coming', overview: '中文第一集', still: '/s1.jpg' }, { zh: '国王大道', en: 'The Kingsroad', overview: '', still: null }] }] },
];
H.tmdb.people = [
  { id: 1, zh: { name: '阿尔·帕西诺', biography: '中文生平' }, en: { name: 'Al Pacino', biography: 'An American actor.' }, birthday: '1940-04-25', place: 'New York City, New York, USA', profile: '/ap.jpg',
    credits: [{ id: 949, media_type: 'movie', zh: '盗火线', en: 'Heat', character: 'Vincent Hanna', date: '1995-12-15' }, { id: 1399, media_type: 'tv', zh: '权力的游戏', en: 'Game of Thrones', character: 'Guest', date: '2011-04-17' }] },
  { id: 2, zh: { name: '某位演员', biography: '只有中文生平' }, en: { name: 'Some Actor', biography: '' }, credits: [] },
];
H.itunes.results = null;

console.log('\n■ /api/tmdb?lang=en：简要结果');
{
  clear();
  const zh = await get('/api/tmdb?query=Heat&year=1995');
  let n = H.tmdb.calls.length;
  const en = await get('/api/tmdb?query=Heat&year=1995&lang=en');
  ok(zh.body.lang === undefined && zh.body.overview === '中文简介：盗火线' && zh.body.poster.endsWith('/m.jpg'), '不带 lang：中文简介、中文那一问的海报，回包里没有 lang');
  ok(en.body.lang === 'en' && en.body.id === 949 && en.body.title === '盗火线' && en.body.en === 'Heat', `带 lang=en：同一部（${en.body.id}），title 还是中文名，en 是英文名，回包带 lang: 'en'`);
  ok(en.body.overview === 'A group of professional bank robbers.' && en.body.poster === 'https://image.tmdb.org/t/p/w342/heat-en.jpg', '简介、海报是英文那一问的');
  ok(en.body.genres.join() === zh.body.genres.join() && en.body.year === zh.body.year && en.body.match === zh.body.match && en.body.original_title === zh.body.original_title,
    `类型名（${en.body.genres.join(' / ')}）、年份、原名、匹配分和中文那份一样`);
  ok(since(n).join() === '/movie/949 en-US', `中文的简要结果已经在缓存里：只多问 1 次 TMDB（${since(n).join('、')}）`);
  n = H.tmdb.calls.length;
  const en2 = await get('/api/tmdb?query=Heat&year=1995&lang=en');
  const zh2 = await get('/api/tmdb?query=Heat&year=1995');
  ok(H.tmdb.calls.length === n && en2.body.lang === 'en' && zh2.body.lang === undefined && zh2.body.overview === '中文简介：盗火线', '两份各存各的缓存：再问都不碰 TMDB，互不顶掉');

  clear();
  const cold = await get('/api/tmdb?query=Parasite&year=2019&type=movie&lang=en');
  ok(cold.body.lang === 'en' && cold.body.title === '寄生虫' && cold.body.en === 'Parasite' && cold.body.original_title === '기생충' && cold.body.overview === 'All unemployed.',
    '缓存是空的：先照原样认一次，再问英文（韩语片：title 中文名、en 英文名、original_title 原名）');
  n = H.tmdb.calls.length;
  const after = await get('/api/tmdb?query=Parasite&year=2019&type=movie');
  ok(H.tmdb.calls.length === n && after.body.title === '寄生虫' && after.body.lang === undefined && after.body.overview === '中文简介：寄生虫', '认的那一次照原样存了中文的简要结果：之后不带 lang 来问直接命中');

  const fb = await get('/api/tmdb?id=550&type=movie&lang=en');
  ok(fb.body.lang === 'en' && fb.body.en === 'Fight Club' && fb.body.overview === '中文简介：搏击俱乐部', '按编号取：en 补上了英文名；没有英文简介的留中文简介');
  const none = await get('/api/tmdb?query=No%20Such%20Film&lang=en');
  ok(none.status === 200 && none.body === null, '认不出的片：照旧回 null');
  for (const v of ['zh', 'zh-CN', 'fr', '']) {
    const r = await get('/api/tmdb?query=Heat&year=1995&lang=' + v);
    if (r.body.lang !== undefined || r.body.overview !== '中文简介：盗火线') { ok(false, `lang=${v} 应当和不带一样`); break; }
    if (v === '') ok(true, 'lang=zh / zh-CN / fr / 空：和不带一样（只认 en）');
  }
}

console.log('\n■ /api/tmdb?logo=1&lang=en：全量结果');
{
  clear();
  await get('/api/tmdb?query=Heat&year=1995');          // 片库列表先问过简要结果（App 里总是这样）
  const zh = await get('/api/tmdb?query=Heat&year=1995&logo=1');
  const n = H.tmdb.calls.length;
  const en = await get('/api/tmdb?query=Heat&year=1995&logo=1&lang=en');
  ok(zh.body.logo.endsWith('/heat-zh.png') && zh.body.cast[0].name === '阿尔·帕西诺' && zh.body.director === '迈克尔·曼' && zh.body.lang === undefined, '不带 lang：中文字标、中文演职员（和以前一样）');
  ok(en.body.logo === 'https://image.tmdb.org/t/p/w500/heat-en.png' && en.body.logoAspect === 4 && en.body.logoChecked === true, '英文那一份：字标先用英文的');
  ok(en.body.cast[0].name === 'Al Pacino' && en.body.cast[0].id === 1 && en.body.director === 'Michael Mann', '演员、导演是英文名（编号不变）');
  ok(en.body.genres.join() === '动作,犯罪,New Genre' && en.body.runtime === 120 && en.body.imdb === 'tt949', `类型名按编号查成中文（表里没有的编号留它自己的名字）：${en.body.genres.join(' / ')}；时长、IMDb 编号照有`);
  ok(en.body.stills.map(s => s.url.split('/').pop()).join() === 'bd-n.jpg,bd-en.jpg,bd-zh.jpg' && zh.body.stills.map(s => s.url.split('/').pop()).join() === 'bd-n.jpg,bd-zh.jpg,bd-en.jpg',
    '剧照：没字的先，再英文的、中文的（不带 lang 照旧：没字的、中文的、英文的）');
  ok(since(n).join() === '/movie/949 en-US,/movie/949/images,/movie/949/credits en-US', `中文的简要结果在缓存里时 3 次 TMDB（${since(n).join('、')}）：详情那一问和按编号那一问并成一次`);
  const fc = await get('/api/tmdb?id=550&type=movie&logo=1&lang=en');
  ok(fc.body.logo.endsWith('/fc-null.png'), '没有英文字标：用不带语言的那枚，中文的排最后');

  // iTunes：英文那一份只查美区
  H.itunes.results = [{ trackName: 'Heat', releaseDate: '1995-12-15', artworkUrl100: 'https://is1.mzstatic.com/x/100x100bb.jpg', trackId: 9 }];
  const seen = [];
  const realFetch = globalThis.fetch;
  globalThis.fetch = (input, init) => { const u = new URL(typeof input === 'string' ? input : input.url); if (u.host === 'itunes.apple.com') seen.push(u.searchParams.get('country')); return realFetch(input, init); };
  clear();
  const it = await get('/api/tmdb?query=Heat&year=1995&logo=1&lang=en');
  const enOnly = seen.join();
  seen.length = 0;
  await get('/api/tmdb?query=Heat&year=1995&logo=1');
  globalThis.fetch = realFetch;
  H.itunes.results = null;
  ok(enOnly === 'us' && it.body.artworkSource === 'itunes' && seen.sort().join() === 'cn,us', `iTunes 海报：英文那一份只查美区（${enOnly}），不带 lang 照旧中国区 + 美区（${seen.join('、')}）`);

  // 半份（字标那一问没问成）照旧不进长缓存
  clear();
  H.tmdb.fail = p => p === '/movie/949/images';
  const half = await get('/api/tmdb?query=Heat&year=1995&logo=1&lang=en');
  H.tmdb.fail = null;
  const full = await get('/api/tmdb?query=Heat&year=1995&logo=1&lang=en');
  ok(half.body.logoChecked === false && /max-age=120/.test(half.cc) && full.body.logoChecked === true && !!full.body.logo, '字标那一问出错：半份（logoChecked: false）只留两分钟、不进边缘缓存，好了再问就全了');
  // 英文那一问出错：502，不缓存
  clear();
  await get('/api/tmdb?query=Heat&year=1995');
  H.tmdb.fail = (p, q) => q.language === 'en-US';
  const bad = await get('/api/tmdb?query=Heat&year=1995&lang=en');
  H.tmdb.fail = null;
  const good = await get('/api/tmdb?query=Heat&year=1995&lang=en');
  ok(bad.status === 502 && good.status === 200 && good.body.lang === 'en', '英文那一问 TMDB 出错：502、不缓存，好了再问就有');
  // 缓存里的中文结果指着一个 TMDB 上已经没有的编号：回中文那份、标上 lang
  clear();
  await get('/api/tmdb?query=Parasite&year=2019&type=movie');
  const keep = H.tmdb.movies;
  H.tmdb.movies = keep.filter(x => x.id !== 12345);
  const gone = await get('/api/tmdb?query=Parasite&year=2019&type=movie&lang=en');
  H.tmdb.movies = keep;
  ok(gone.status === 200 && gone.body.lang === 'en' && gone.body.title === '寄生虫' && gone.body.overview === '中文简介：寄生虫', 'TMDB 上这个编号没了（中文结果是缓存里的）：回中文那份，不回 null（App 不会把片藏掉）');
}

console.log('\n■ /api/tmdb-batch：请求体带 lang');
{
  clear();
  const names = [{ name: 'Heat.1995.1080p.BluRay.mkv' }, { name: 'Fight.Club.1999.mkv' }, { name: 'Nope.Nothing.2001.mkv' }, { name: 'sample.mkv' }];
  const zh = await post({ queries: names });
  let n = H.tmdb.calls.length;
  const en = await post({ queries: names, lang: 'en' });
  ok(zh.body.__lang === undefined && zh.body['Heat.1995.1080p.BluRay.mkv'].lang === undefined && zh.body['Heat.1995.1080p.BluRay.mkv'].overview === '中文简介：盗火线', '不带 lang：回包没有 __lang，每条照旧');
  ok(en.body.__lang === 'en' && en.body.__match === 2 && en.body.__byId === 1, '带 lang: \'en\'：回包多一个记号 __lang: \'en\'（__match、__byId 照有）');
  const h = en.body['Heat.1995.1080p.BluRay.mkv'];
  ok(h.lang === 'en' && h.title === '盗火线' && h.en === 'Heat' && h.overview === 'A group of professional bank robbers.', '文件名那条路：title 中文、en 英文、简介英文');
  ok(en.body['Nope.Nothing.2001.mkv'] === null && en.body['sample.mkv'] === null, '认不出的、样片：照旧 null');
  ok(since(n).filter(x => x.endsWith('zh-CN')).length === 0 && since(n).filter(x => x.endsWith('en-US')).length === 2, `中文那一批问过了：英文这一批每部只多 1 次（${since(n).join('、')}）`);
  n = H.tmdb.calls.length;
  const again = await post({ queries: names, lang: 'en' });
  ok(H.tmdb.calls.length === n && again.body['Heat.1995.1080p.BluRay.mkv'].lang === 'en', '英文那一批有缓存');

  clear();
  const ids = [{ id: 949, type: 'movie', logo: true }, { id: 1399, type: 'tv' }, { id: 424242, type: 'movie' }];
  const e2 = await post({ queries: ids, lang: 'en' });
  ok(e2.body['movie:949'].lang === 'en' && e2.body['movie:949'].en === 'Heat' && e2.body['movie:949'].logo.endsWith('/heat-en.png') && e2.body['movie:949'].cast[0].name === 'Al Pacino',
    '编号那条路（带字标）：en 有英文名（中文那份这里是空的）、英文字标、英文演员');
  ok(e2.body['tv:1399'].lang === 'en' && e2.body['tv:1399'].title === '权力的游戏' && e2.body['tv:1399'].en === 'Game of Thrones' && e2.body['tv:1399'].overview === 'Seven noble families.', '剧集按编号取：title 中文、en 英文、简介英文');
  ok(e2.body['movie:424242'] === null, 'TMDB 上没有的编号：照旧 null');
  const z2 = await post({ queries: [{ id: 949, type: 'movie' }] });
  ok(z2.body['movie:949'].en === '' && z2.body['movie:949'].lang === undefined, '不带 lang 按编号取：照旧（en 是空的）');
  // 带追踪码的文件名（请求添加自动上架的）：按编号取，英文那一份 en 有英文名
  const tag = await post({ queries: [{ name: 'Heat.1995.2160p.[auto-m949-r2001].mkv' }], lang: 'en' });
  const t = tag.body['Heat.1995.2160p.[auto-m949-r2001].mkv'];
  ok(t && t.lang === 'en' && t.id === 949 && t.title === '盗火线' && t.en === 'Heat', '带追踪码的文件名：按编号取，title 中文、en 英文');
  // 英文那一问出错：这个键不回（App 过会儿再问），不写缓存
  clear();
  await post({ queries: [{ name: 'Heat.1995.1080p.BluRay.mkv' }] });
  H.tmdb.fail = (p, q) => q.language === 'en-US';
  const bad = await post({ queries: [{ name: 'Heat.1995.1080p.BluRay.mkv' }, { name: 'sample.mkv' }], lang: 'en' });
  H.tmdb.fail = null;
  const good = await post({ queries: [{ name: 'Heat.1995.1080p.BluRay.mkv' }], lang: 'en' });
  ok(!('Heat.1995.1080p.BluRay.mkv' in bad.body) && bad.body['sample.mkv'] === null && good.body['Heat.1995.1080p.BluRay.mkv'].lang === 'en', '英文那一问出错：这个键不回、不写缓存，再问就有');
}

console.log('\n■ /api/tmdb/season、/api/tmdb/person：lang=en');
{
  clear();
  const zh = await get('/api/tmdb/season?id=1399&season=1');
  const en = await get('/api/tmdb/season?id=1399&season=1&lang=en');
  ok(zh.body.lang === undefined && zh.body.episodes[0].name === '凛冬将至' && zh.body.episodes[0].overview === '中文第一集' && zh.body.episodes[1].overview === 'EN: The Kingsroad',
    '不带 lang：中文集名，中文简介缺的补英文（和以前一样）');
  ok(en.body.lang === 'en' && en.body.episodes.map(e => e.name).join() === 'Winter Is Coming,The Kingsroad' && en.body.episodes[0].overview === 'EN: Winter Is Coming' &&
     en.body.episodes[0].still === 'https://image.tmdb.org/t/p/w780/s1.jpg', '带 lang=en：英文集名、英文简介，剧照照旧');
  const n = H.tmdb.calls.length;
  await get('/api/tmdb/season?id=1399&season=1&lang=en'); await get('/api/tmdb/season?id=1399&season=1');
  ok(H.tmdb.calls.length === n, '两份各有缓存');

  const pz = await get('/api/tmdb/person?id=1');
  const pe = await get('/api/tmdb/person?id=1&lang=en');
  ok(pz.body.lang === undefined && pz.body.name === '阿尔·帕西诺' && pz.body.biography === '中文生平' && pz.body.credits[1].title === '盗火线', '演员，不带 lang：中文名、中文生平、中文片名');
  ok(pe.body.lang === 'en' && pe.body.name === 'Al Pacino' && pe.body.biography === 'An American actor.' && pe.body.credits.map(c => c.title).join() === 'Game of Thrones,Heat' &&
     pe.body.credits[1].id === 949 && pe.body.place_of_birth === 'New York City, New York, USA', '演员，lang=en：英文名、英文生平、作品是英文片名（编号不变）');
  const p2 = await get('/api/tmdb/person?id=2&lang=en');
  ok(p2.body.name === 'Some Actor' && p2.body.biography === '只有中文生平', '没有英文生平：回落中文的');
}

console.log(`\n${fail ? '✗' : '✓'} ${pass} 项通过${fail ? `，${fail} 项失败` : ''}`);
process.exit(fail ? 1 : 0);
