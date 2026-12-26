// 两种语言一起看（Stream v25.51）：主列表带 duo=1 才多一条；分段里并出来的，和 App 的 ExternalDuet.swift 一句一句对着看。
//   node tests/duet.mjs
// 样片当场做（ffmpeg、mkvmerge）；没有 swiftc（SWIFTC 可以指定在哪）时，只跳过和 App 对着看的那几项。
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import * as H from './harness.mjs';

const HERE = import.meta.dirname, I = await H.internals();
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 900) : ''); } };
const same = (a, b, n) => ok(JSON.stringify(a) === JSON.stringify(b), n, [a, b]);
const has = c => spawnSync(c, ['-version']).status === 0;
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
const tc = t => new Date(Math.round(t * 1000)).toISOString().slice(11, 23);
const srt = list => list.map((c, i) => `${i + 1}\n${tc(c.s).replace('.', ',')} --> ${tc(c.e).replace('.', ',')}\n${c.text}\n`).join('\n');
/** VTT → 句子 */
const cuesOf = vtt => [...vtt.matchAll(/^(\d\d):(\d\d):([\d.]+) --> (\d\d):(\d\d):([\d.]+)(.*)\n([\s\S]*?)\n(?:\n|$)/gm)]
  .map(m => ({ s: +(m[1] * 3600 + m[2] * 60 + +m[3]).toFixed(3), e: +(m[4] * 3600 + m[5] * 60 + +m[6]).toFixed(3), text: m[8], settings: m[7] }));

// ── 一、整条路：主列表、二级列表、分段 ─────────────────────────────────
if (has('ffmpeg') && spawnSync('mkvmerge', ['--version']).status === 0) {
  fs.mkdirSync(H.SAMPLES, { recursive: true });
  const at = f => path.join(H.SAMPLES, f), run = (c, a) => execFileSync(c, a, { stdio: ['ignore', 'ignore', 'inherit'], env: { ...process.env, LC_ALL: 'C.UTF-8' } });
  const N = 60, DUR = 185;
  // 中文一句 2.6 秒，原文早 0.2 秒、短一点；第 20 句中文管着两句原文，第 30 句原文管着两句中文；都有跨着分段的
  const zh = Array.from({ length: N }, (_, i) => ({ s: 1 + i * 3, e: 3.6 + i * 3, text: `第 ${i} 句：我们说的话` }));
  const en = zh.flatMap((c, i) => i === 20 ? [{ s: c.s - 0.2, e: c.s + 1.1, text: 'First half,' }, { s: c.s + 1.1, e: c.e - 0.2, text: 'second half.' }]
    : i === 31 ? [] : [{ s: c.s - 0.2, e: i === 30 ? c.e + 3 : c.e - 0.3, text: `What they said\nin line ${i}` }]);
  const ja = en.map(c => ({ ...c, text: 'これは日本語のセリフです' })), off = en.map(c => ({ ...c, s: +(c.s * 1.9 + 40).toFixed(3), e: +(c.s * 1.9 + 40.4).toFixed(3) }));
  for (const [n, l] of Object.entries({ zh, en, ja, off, few: en.slice(0, 12) })) fs.writeFileSync(at(`duet_${n}.srt`), srt(l));
  run('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', `testsrc2=size=320x180:rate=24:duration=${DUR}`, '-f', 'lavfi', '-i', `sine=frequency=440:duration=${DUR}`,
    '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '48', '-c:a', 'aac', '-ac', '2', at('duet_raw.mp4')]);
  const film = (name, audio, ...subs) => run('mkvmerge', ['-q', '-o', at(name + '.mkv'), '--language', `1:${audio}`, at('duet_raw.mp4'),
    ...subs.flatMap(([f, lang, title, ...more]) => ['--language', `0:${lang}`, ...title ? ['--track-name', `0:${title}`] : [], ...more, at(`duet_${f}.srt`)])]);
  film('duet_two', 'eng', ['en', 'eng', ''], ['zh', 'chi', '简体中文'], ['ja', 'jpn', '']);
  film('duet_ja', 'jpn', ['zh', 'chi', '简体中文'], ['en', 'eng', ''], ['ja', 'jpn', '']);
  film('duet_off', 'eng', ['zh', 'chi', '简体中文'], ['off', 'eng', '']);
  film('duet_none', 'eng', ['zh', 'chi', '中英双语'], ['en', 'eng', ''], ['zh', 'chi', '简体中文', '--forced-display-flag', '0:yes']);
  film('duet_blind', 'eng', ['zh', 'chi', '简体中文', '--cues', '0:none'], ['en', 'eng', '']);
  film('duet_few', 'eng', ['zh', 'chi', '简体中文'], ['few', 'eng', '']);
  film('duet_side', 'eng', ['en', 'eng', '']);
  fs.copyFileSync(at('duet_zh.srt'), at('duet_side.chs.srt'));
  film('duet_wrong', 'eng', ['en', 'eng', '']);
  fs.writeFileSync(at('duet_wrong.chs.srt'), srt(off.map((c, i) => ({ ...c, text: `第 ${i} 句` }))));

  const base = f => `/hls/${H.token(`/Movies/${f}.mkv`)}/`, text = async u => (await H.call(u)).text();
  const lines = m => m.split('\n').filter(l => /TYPE=SUBTITLES/.test(l)), duet = m => lines(m).find(l => /LANGUAGE="mul"/.test(l)) ?? '';
  const uri = l => /URI="([^"]+)\.m3u8"/.exec(l)?.[1] ?? '';
  const clear = async () => { await settle(); caches.default.m.clear(); };
  /** 每一段的句子 */
  const all = async (f, u) => {
    const list = (await text(base(f) + u + '.m3u8')).split('\n').filter(l => l.endsWith('.vtt')), out = [];
    for (const l of list) out.push(cuesOf(await text(base(f) + u.replace(/[^/]+$/, '') + l)));
    return out;
  };
  /** 分段里的句子去重接起来 */
  const flat = segs => [...new Map(segs.flat().map(c => [`${c.s}|${c.text}`, c])).values()];

  const plain = await text(base('duet_two') + 'master.m3u8'), two = await text(base('duet_two') + 'master.m3u8?duo=1'), line = duet(two);
  ok(/LANGUAGE="mul",NAME="简体中文 \+ English",DEFAULT=NO,AUTOSELECT=YES,FORCED=NO,URI="[^"]+\/d-s1-s0\.m3u8"/.test(line), '多一条「简体中文 + English」', lines(two));
  same(two.replace(line + '\n', ''), plain, '主列表只多这一行');
  ok(lines(two).indexOf(line) === lines(two).findIndex(l => /LANGUAGE="zh-Hans"/.test(l)) + 1, '紧跟在那条中文后面', lines(two));
  ok((await Promise.all(['', '?duo=0', '?duo=', '?duo=2', '?DUO=1', '?dv=auto'].map(q => text(base('duet_two') + 'master.m3u8' + q)))).every(m => m === plain), '没说认得的：一个字节都不变');
  const later = await text(base('duet_two') + 'master.m3u8?duo=1&t=60');
  ok(later.includes('#EXT-X-START:TIME-OFFSET=60.000') && duet(later) === line, '和接着放的 t 一起带');
  same(await text(base('duet_two') + uri(line) + '.m3u8'), (await text(base('duet_two') + uri(line).replace(/d-.*/, 's1') + '.m3u8')).replaceAll('s1/', 'd-s1-s0/'), '二级列表：和单独那条中文一样的分段');

  // 分段：和整份并的一样；跨着两段的那句两段里一样
  await clear();
  const n0 = H.stats.fetches, segs = await all('duet_two', uri(line)), used = H.stats.fetches - n0;
  const want = JSON.parse(JSON.stringify(I.duetJoin(zh.map(c => ({ ...c, settings: '' })), en.map(c => ({ ...c, settings: '' })))));
  same(flat(segs), want, '整部放下来：每句都在，时间照中文的');
  ok(segs.flat().length > want.length && segs.every((l, k) => l.every(c => want.some(w => w.s === c.s && w.text === c.text))), '跨着两段的那句：两段里一样', segs.flat().length);
  same([want[20].text, want[30].text, want[31].text, want[5].text], ['第 20 句：我们说的话\nFirst half,\nsecond half.', '第 30 句：我们说的话\nWhat they said in line 30', '第 31 句：我们说的话\nWhat they said in line 30', '第 5 句：我们说的话\nWhat they said in line 5'], '一对二、二对一、折行接回去');
  await clear();
  const n1 = H.stats.fetches;
  for (const s of ['s1', 's0']) await all('duet_two', uri(line).replace(/d-.*/, s));
  const alone = H.stats.fetches - n1;
  ok(used <= alone, '读的次数不比分开看两条多', { used, alone });
  await settle();
  const n2 = H.stats.fetches;
  await all('duet_two', uri(line)); await settle();
  await all('duet_two', uri(line));
  ok(H.stats.fetches - n2 <= used, '放过的从缓存出', [H.stats.fetches - n2, used]);

  // 挑哪两条
  const pick = async f => { const l = duet(await text(base(f) + 'master.m3u8?duo=1')); return l && `${/NAME="([^"]+)"/.exec(l)[1]} ${uri(l).split('/').pop()}`; };
  same(await pick('duet_ja'), '简体中文 + 日本語 d-s0-s2', '日语片：和日语');
  same(await pick('duet_off'), '', '时间对不上的不列');
  same(await pick('duet_none'), '', '已经是双语的、强制的不算');
  same(await pick('duet_blind'), '', '没有索引的不为它扫整段');
  same(await pick('duet_few'), '', '没几句的不算');
  same(await pick('duet_side'), '简体中文 + English d-x0-s0', '一条在旁边，一条在影片里');
  const side = duet(await text(base('duet_side') + 'master.m3u8?duo=1'));
  same(flat(await all('duet_side', uri(side))), want, '旁边那条取来再并，一样');
  same(await pick('duet_wrong'), '简体中文 + English d-x0-s0', '旁边的还没取，时间不知道：先列着');
  const wrong = flat(await all('duet_wrong', uri(duet(await text(base('duet_wrong') + 'master.m3u8?duo=1')))));
  ok(wrong.length > 20 && wrong.every(c => /^第 \d+ 句$/.test(c.text)), '取来才知道对不上：只给中文', wrong.slice(0, 3));

  // 在线找来的那条中文 + 影片里的英文
  Object.assign(H.env, { OPENSUBTITLES_API_KEY: 'k', OPENSUBTITLES_USERNAME: 'u', OPENSUBTITLES_PASSWORD: 'p' });
  H.os.subs = [{ id: 1, file_id: 11, language: 'zh-cn', query: 'duet two', downloads: 9, release: 'duet' }, { id: 1, file_id: 11, language: 'zh-cn', query: 'duet alone', downloads: 9, release: 'duet' }];
  H.os.files = { 11: { text: srt(zh) } };
  film('duet_alone', 'eng', ['en', 'eng', '']);
  await clear();
  await text(base('duet_alone') + 'info.json'); await settle();
  const online = await text(base('duet_alone') + 'master.m3u8?duo=1'), found = duet(online);
  ok(/NAME="简体中文 \+ English".*\/d-o0-s0\.m3u8/.test(found), '找来的中文 + 影片里的英文', lines(online));
  if (found) same(flat(await all('duet_alone', uri(found))).map(c => c.text), want.map(c => c.text), '找来的那条也并得对');
  for (const k of ['OPENSUBTITLES_API_KEY', 'OPENSUBTITLES_USERNAME', 'OPENSUBTITLES_PASSWORD']) delete H.env[k];

  // 出错、写错的
  const idh = uri(line).split('/')[0], seg = u => H.call(`${base('duet_two')}${idh}/${u}`);
  await clear();
  await text(base('duet_two') + 'info.json');
  const log = console.error, go = globalThis.fetch;
  console.error = () => {}; globalThis.fetch = async () => { throw new Error('down'); };
  const broken = await seg('d-s1-s0/9.vtt'), words = await broken.text();
  console.error = log; globalThis.fetch = go;
  ok(broken.status === 200 && !words.includes('-->') && broken.headers.get('Cache-Control') === 'no-store', '读不出来：空的，不留着', [broken.status, words]);
  ok(cuesOf(await (await seg('d-s1-s0/9.vtt')).text()).length > 0, '过会儿再要就有了');
  const codes = [];
  for (const u of ['d-s1-s9.m3u8', 'd-s9-s0/1.vtt', 'd-g1-s0.m3u8', 'd-s0-s0.m3u8', 'd-s1.m3u8', 'd-o1-s0.m3u8', 'd-s1-s0-s2.m3u8', 'd-s1-s0/9999.vtt', 'd-s1-s0/x.vtt']) codes.push((await seg(u)).status);
  ok(codes.every(c => c === 404), '写错的地址', codes);
  const missing = await seg('d-o0-s0/3.vtt');
  ok(missing.status === 200 && missing.headers.get('Cache-Control') === 'no-store' && !(await missing.text()).includes('-->'), '在线那条的记录不在：空的');
} else console.log('duet: 没有 ffmpeg 或 mkvmerge，整条路跳过');

// ── 二、随机的一批，几句几句并和整份并的一样 ──────────────────────────
let seed = 20261224;
const rnd = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff, int = n => Math.floor(rnd() * n), one = l => l[int(l.length)];
const ZH = ['你好', '我们走吧', '- 你来了\n- 来了', '好\nOK', '你好\nHello there my friend', '你好\nこんにちは', '<i>再见</i>', '<i>再见</i>\n<i>See you later</i>', '他说 yes and no', '等等\n안녕하세요', '甲&amp;乙\nR&amp;D', '第一行\n第二行'];
const EN = ['Hello', 'What they\nsaid', '- Yes.\n- No.', '– Yes.\n– No.', '- Only one\nline', 'one\n-two', ' trim \n\u3000me\u00a0\n', '\u200bzero\n\twidth\u200b', '', 'Café\ncafe\u0301 noir', 'こんにちは', 'talk', 'talk', '<i>Hi</i>', 'a\n\nb', '我们'];
/** 一条：每句的头尾落在 0.001 上；有重叠的、同一刻的、极短的 */
const track = (words, n, shift = 0) => {
  let t = rnd() * 5; const out = [];
  for (let i = 0; i < n; i++) {
    const long = one([0.001, 0.4, 1.2, 2.5, 2.5, 4, 9]);
    const s = Math.round((t + shift + (rnd() - 0.5) * 0.6) * 1000) / 1000;
    if (s >= 0) out.push({ s, e: Math.round((s + long * (0.6 + rnd() * 0.8)) * 1000) / 1000, text: one(words), settings: rnd() < 0.15 ? ' line:8%' : '' });
    if (rnd() > 0.15) t += one([0, 1, 2.5, 3, 5]);
  }
  return rnd() < 0.2 ? out.sort(() => rnd() - 0.5) : out;
};
const like = (list, words) => list.filter(() => rnd() > 0.15).map(c => ({ s: Math.max(0, Math.round((c.s + (rnd() - 0.5) * 0.8) * 1000) / 1000), e: Math.round((c.e + 0.4 + rnd()) * 1000) / 1000, text: one(words), settings: rnd() < 0.1 ? ' line:8%' : '' }));
const pairs = Array.from({ length: 400 }, (_, i) => { const zh = track(ZH, int(60)); return { zh, other: i % 3 ? like(zh, EN) : track(EN, int(60)) }; });
pairs.push({ zh: [], other: [] }, { zh: track(ZH, 30), other: [] }, { zh: [], other: track(EN, 30) });
const J = x => JSON.parse(JSON.stringify(x));
const mine = pairs.map(p => ({ fit: I.duetFit(p.zh, p.other), dual: [I.duetDualAll(p.zh), I.duetDualAll(p.other)], out: J(I.duetJoin(p.zh, p.other)) }));
{
  let bad = null, checked = 0;
  const side = (list, seen) => ({ times: list, read: async ix => { seen.n += ix.length; return ix.map(i => list[i]); } });
  for (const [n, p] of pairs.entries()) {
    const end = Math.max(1, ...p.zh.map(c => c.e)), idx = { scaleNs: 1e6, dur: end, segs: [] }, seen = { n: 0 };
    for (let t = 0; t < end; t += 6) idx.segs.push([0, 0, t * 1000]);
    // 先后、重复的和主列表里别的字幕一样收拾（hlsVtt）
    const whole = mine[n].fit >= 0.6 ? mine[n].out : [...p.zh];
    for (let k = 0; k < idx.segs.length && !bad; k++) {
      const [a, b] = I.hlsSegWindow(idx, k);
      const got = await I.hlsDuetSegment(idx, side(p.zh, seen), side(p.other, seen), k), want = I.hlsVtt([...whole].sort((x, y) => x.s - y.s).filter(c => c.s < b && c.e > a), end, { cleaned: true });
      checked++;
      if (got !== want) bad = { n, k, got, want };
    }
  }
  ok(!bad && checked > 1500, '一段一段并的，和整份并好再切的一个字不差', bad ?? checked);
}
const texts = [...ZH, ...EN, '你好\nHi', '你好\nHi there', '好\n12 34', '好\ne\u0301e\u0301 a\u0301a\u0301', '好\n&amp;nbsp;', '\n好\n\nHello you', '漢字\nПривет всем', '好\na b c d'];
const names = ['中英双语', '简体&英文', 'chs&eng', 'CHS+ENG', 'Simplified Chinese + English', '简体/繁体', 'English & French', '简体中文', 'AC3 + DTS', '', '＆', '繁體＆English', '简体/', 'Bilingual', '国粤双语', '简英', 'English/Cantonese'];

// 影片：几条字幕、几条音轨随便凑
const LANG = ['zh-Hans', 'zh-Hans', 'zh', 'zh-Hant', 'yue', 'yue-Hans', 'en', 'en', 'en', 'ja', 'fr', 'und', 'mul'];
const NAMES = ['', '', '', '', '简体中文', 'English', 'SDH', '简英双语', 'Commentary', '评论', '简体&英文'];
const films = Array.from({ length: 500 }, () => {
  const beat = track(['x'], 40).sort((a, b) => a.s - b.s), tracks = [], n = 1 + int(5);
  const ticks = l => l.map((c, i) => [Math.round(c.s * 1000), rnd() < 0.05 ? -1 : Math.round((c.e - c.s) * 1000), 7, rnd() < 0.002 ? -1 : i]);
  for (let i = 0; i < n; i++) tracks.push({ id: 's' + i, lang: one(LANG), name: one(NAMES), forced: rnd() < 0.1, hi: rnd() < 0.2, times: ticks(rnd() < 0.7 ? beat : track(['x'], one([5, 19, 20, 40]))) });
  if (rnd() < 0.4) tracks.push({ id: 'o0', lang: one(['zh-Hans', 'zh-Hant', 'en']), name: one(['简体中文-(智能)', '简英双语-(智能)']), forced: false, hi: false, cues: (rnd() < 0.8 ? beat : track(['x'], 30)).map(c => ({ ...c, text: one(rnd() < 0.8 ? ['一句', 'a line'] : ZH) })) });
  for (let j = int(3); j > 0; j--) tracks.push({ id: 'x' + (j - 1), lang: one(LANG.slice(0, 10)), name: one(['简体中文（备用）', 'English（备用）', '简英双语（备用）']), forced: false, hi: false });
  if (rnd() < 0.3) tracks.push({ id: 'ol-en', lang: 'en', name: '英语-(智能)', forced: false, hi: false });
  return { audio: Array.from({ length: int(4) }, () => one(['en', 'zh', 'ja', 'und', 'yue', 'fr', 'zh-Hans'])), tracks, shown: rnd() < 0.7 ? int(tracks.length) : null };
});
const picked = films.map(f => {
  const own = f.tracks.filter(t => t.times), idx = { scaleNs: 1e6, audio: f.audio.map(lang => ({ lang })), pgs: [], subs: own.map(t => ({ lang: t.lang, name: t.name, cues: t.times })) };
  const subs = f.tracks.map(t => ({ uri: `ID/${t.id}.m3u8`, lang: t.lang, name: t.name, forced: t.forced, hi: t.hi }));
  const r = I.hlsDuetPick(idx, subs, f.shown == null ? null : subs[f.shown], 0, new Map(f.tracks.filter(t => t.cues).map(t => [t.id, t.cues])));
  return r && { a: r.a, b: r.b, name: r.name };
});
ok(picked.filter(Boolean).length > 100 && picked.filter(x => !x).length > 50, '凑得成的、凑不成的都有', picked.filter(Boolean).length);
// 认好字的图形字幕：只有这边有（App 不为它现认）
{
  const beat = Array.from({ length: 40 }, (_, i) => [i * 4000, -1, 3, i]), g = { num: 7, name: 'CHS', cues: beat }, idx = { scaleNs: 1e6, audio: [{ lang: 'en' }], pgs: [g], subs: [{ lang: 'en', name: '', cues: beat.map(c => [c[0] + 200, 3000, 3, c[3]]) }] };
  const subs = [{ uri: 'ID/s0.m3u8', lang: 'en', name: '' }, { uri: 'ID/g7.m3u8', lang: 'zh-Hans', name: '简体中文' }], cues = (w, n) => new Map([['g7', I.pgsCues(idx, { ...g, name: n }, { lines: beat.map((_, i) => w(i)) })]]);
  same(I.hlsDuetPick(idx, subs, subs[1], 0, cues(i => `第 ${i} 句`))?.a, 'g7', '认好字的图形字幕也能当中文那条');
  same([I.hlsDuetPick(idx, subs, subs[1], 0, cues(i => `第 ${i} 句\nwhat they said`)), I.hlsDuetPick(idx, subs, subs[1], 0, new Map())], [null, null], '内容已经是双语的、字还没认好的不算');
}

// ── 三、和 App 的对着看 ───────────────────────────────────────────────
const swiftc = [process.env.SWIFTC, 'swiftc'].find(c => c && spawnSync(c, ['--version']).status === 0);
if (swiftc) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-duet-')), bin = path.join(dir, 'duet'), ext = path.join(HERE, '../ios/Cuven/External'), remux = path.join(ext, 'Remux');
  // ExternalText.swift 里别的要的东西太多，只剪出用到的两个
  const text = fs.readFileSync(path.join(ext, 'ExternalText.swift'), 'utf8'), labels = path.join(dir, 'names.swift');
  fs.writeFileSync(labels, 'import Foundation\n' + ['ExternalTrackName', 'ExternalTongue'].map(n => new RegExp(`^enum ${n} \\{[\\s\\S]*?^\\}`, 'm').exec(text)[0]).join('\n'));
  const made = spawnSync(swiftc, ['-swift-version', '5', '-Onone', '-module-name', 'duet', '-module-cache-path', path.join(dir, 'mc'), '-o', bin, path.join(HERE, 'duet/main.swift'),
    path.join(ext, 'ExternalDuet.swift'), path.join(ext, 'Engine/EngineCaptions.swift'), labels, ...fs.readdirSync(remux).filter(f => f.endsWith('.swift')).map(f => path.join(remux, f))], { encoding: 'utf8', timeout: 300_000 });
  ok(made.status === 0, '编得过', (made.stderr ?? '').split('\n').filter(l => /error:/.test(l)).slice(0, 5));
  const r = made.status === 0 && spawnSync(bin, { input: JSON.stringify({ pairs, texts, names, films }), encoding: 'utf8', maxBuffer: 1 << 28, timeout: 120_000 });
  let app = null;
  try { app = JSON.parse(r.stdout); } catch { if (r) ok(false, 'App 那边跑得完', r.stderr?.slice(-400)); }
  if (app) {
    const key = c => [c.s, c.e, c.text, c.settings], first = (a, b) => { const i = a.findIndex((x, i) => JSON.stringify(x) !== JSON.stringify(b[i])); return i < 0 ? null : { i, worker: a[i], app: b[i] }; };
    const w = mine.map(p => [p.fit, p.dual, p.out.map(key)]), s = app.pairs.map(p => [p.fit, p.dual, p.out.map(key)]);
    ok(w.length === s.length && !first(w, s), `${w.length} 对字幕：并出来的、对得上几成，两边一样`, first(w, s));
    const t = texts.map(x => I.duetDual(x)), n = names.map(x => I.duetDualName(x));
    ok(!first(t, app.texts), '哪一句已经是双语，两边一样', first(t, app.texts));
    ok(!first(n, app.names), '哪个名字写着双语，两边一样', first(n, app.names));
    const f = app.films.map(x => x && { a: x.a, b: x.b, name: x.name }), d = first(picked, picked.map((_, i) => f[i] ?? null));
    ok(!d, `${films.length} 部影片：挑的是哪两条、叫什么，两边一样`, d && { ...d, film: { ...films[d.i], tracks: films[d.i].tracks.map(({ times, cues, ...x }) => x) } });
  }
  fs.rmSync(dir, { recursive: true, force: true });
} else console.log('duet: 没有 swiftc，和 App 对着看的跳过');

await settle();
console.log(fail ? `✗ 两种语言一起看：${pass} 项通过，${fail} 项失败` : `✓ 两种语言一起看 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
