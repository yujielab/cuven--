// v25.15：内嵌图形字幕（PGS）转文字——解码、画图、收认出来的字、进主列表、出字幕。
// 不需要样片：显示集是这里拼出来的，索引是假的。node tests/pgs.mjs
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 500) : ''); } };
const I = await H.internals();

/* ── 拼一个显示集：PCS（一个字块，放在 x=100,y=900）+ PDS（1 = 白、2 = 黑边）+ ODS（8×3：白点、黑边、透明） ── */
const seg = (type, bytes) => [type, bytes.length >> 8, bytes.length & 0xFF, ...bytes];
const u16 = v => [v >> 8, v & 0xFF];
const pcs = (objs) => seg(0x16, [...u16(1920), ...u16(1080), 0x10, ...u16(1), 0x80, 0, 0, objs.length,
  ...objs.flatMap(o => [...u16(o.id), 0, 0, ...u16(o.x), ...u16(o.y)])]);
const pds = seg(0x14, [0, 0, 1, 235, 128, 128, 255, 2, 16, 128, 128, 255]);
// RLE：一行「1 1 2 0 0 0 1 1」→ 1,1,2, 0x00 0x03（3 个透明）, 1,1, 0x00 0x00（行完）；三行一样
const row = [1, 1, 2, 0x00, 0x03, 1, 1, 0x00, 0x00];
const rle = [...row, ...row, ...row];
const ods = (id) => seg(0x15, [...u16(id), 0, 0xC0, 0, 0, rle.length + 4, ...u16(8), ...u16(3), ...rle]);
const set1 = new Uint8Array([...pcs([{ id: 0, x: 100, y: 900 }]), ...pds, ...ods(0), ...seg(0x80, [])]);
const st = { objs: new Map(), pals: new Map() };
const r1 = I.pgsRender(I.pgsParse(set1), st);
ok(r1.ink && r1.w === 8 + 32 && r1.h === 3 + 32, '一个字块：画成 8×3 + 四周留白 16', { w: r1.w, h: r1.h });
const at = (x, y) => r1.ink[(y + 16) * r1.w + (x + 16)];
ok(at(0, 0) === 1 && at(1, 0) === 1 && at(2, 0) === 0 && at(3, 0) === 0 && at(6, 0) === 1 && at(7, 2) === 1,
  '亮的不透明像素是字，黑边和透明的不是', [0, 1, 2, 3, 6, 7].map(x => at(x, 0)));
// 只改位置、不带字块的显示集：接着用前面给的字块（同一批里）
const set2 = new Uint8Array([...pcs([{ id: 0, x: 120, y: 900 }]), ...seg(0x80, [])]);
const r2 = I.pgsRender(I.pgsParse(set2), st);
ok(r2.ink && r2.w === r1.w, '只改位置的显示集：用前面给过的字块和调色板');
// 新的一批里第一个就引用不在的字块：当成「和上一句一样」
const r3 = I.pgsRender(I.pgsParse(set2), { objs: new Map(), pals: new Map() });
ok(r3.missing === true, '字块不在这一批里：missing（App 当成和上一句一样）');
// 消失：PCS 没有字块
const r4 = I.pgsRender(I.pgsParse(new Uint8Array([...pcs([]), ...seg(0x80, [])])), st);
ok(r4.clear === true, '没有字块的显示集：这一刻没有字');
// 两块字（上下两行）拼在一起
const set5 = new Uint8Array([...pcs([{ id: 0, x: 100, y: 900 }, { id: 1, x: 100, y: 960 }]), ...pds, ...ods(0), ...ods(1), ...seg(0x80, [])]);
const r5 = I.pgsRender(I.pgsParse(set5), { objs: new Map(), pals: new Map() });
ok(r5.ink && r5.h === 60 + 3 + 32 && r5.w === 8 + 32, '两块字按位置拼成一张（上下两行）', { w: r5.w, h: r5.h });

/* ── 名字和语言：CHS / CHT / ENG 优先于「粤语」 ── */
ok(I.pgsLang({ name: 'CHS（粤语）', lang: 'yue' }) === 'zh-Hans' && I.pgsLabel({ name: 'CHS（粤语）' }, 'zh-Hans') === '简体中文（粤语）', 'CHS（粤语）→ 简体中文（粤语）');
ok(I.pgsLang({ name: 'CHT（国语）', lang: 'zh-Hant' }) === 'zh-Hant' && I.pgsLabel({ name: 'CHT（国语）' }, 'zh-Hant') === '繁体中文（国语）', 'CHT（国语）→ 繁体中文（国语）');
ok(I.pgsLang({ name: 'ENG', lang: 'en' }) === 'en', 'ENG → 英语');
ok(I.pgsLang({ name: '', lang: 'zh' }, { lines: ['這個問題很簡單', '說話'] }) === 'zh-Hant', '只写了「中文」的：按认出来的字认繁简');

/* ── 收认出来的字、列表、主列表、字幕 ── */
const store = new Map();
const env = { ...H.env, FILE_CACHE: {
  async get(k) { return store.has(k) ? { json: async () => JSON.parse(store.get(k)) } : null; },
  async put(k, v) { store.set(k, v); } } };
const track = { num: 6, lang: 'yue', name: 'CHS（粤语）', forced: false, def: false, strip: null, zlib: false,
  cues: [[1000, 0, 0], [3000, 0, 0], [3500, 0, 0], [5000, 0, 0], [9000, 0, 0]] };       // 毫秒（scaleNs = 1e6）
const idx = { pgs: [track], scaleNs: 1e6, dur: 20, idh: 'testidh', subs: [], segs: [[0, 0, 0]], durs: [20] };
const cx = { env, ctx: H.ctx, identity: 'hash-pgs-test', size: 1 };
const call = async (q, method = 'GET', body) => {
  const r = await I.hlsPgs(cx, idx, new URL('https://w.test/hls/x/pgs.json' + q), new Request('https://w.test/x', method === 'POST' ? { method, body } : {}));
  return [r.status, await r.json()];
};
let [s, j] = await call('');
ok(s === 200 && j.dur === 20000 && j.tracks.length === 1 && j.tracks[0].label === '简体中文（粤语）' && j.tracks[0].have === 0 && j.tracks[0].n === 5,
  '列表：轨道名、语言、几个显示集、还没认过', j);
[s, j] = await call('?track=6', 'POST', JSON.stringify({ lines: ['一', '二'] }));
ok(s === 400 && /条数不对/.test(j.error), '条数不对 → 400', j);
[s, j] = await call('?track=6', 'POST', JSON.stringify({ lines: ['', '', '', '', ''] }));
ok(s === 422, '一句字都没有 → 422', j);
[s, j] = await call('?track=9', 'POST', JSON.stringify({ lines: [] }));
ok(s === 404, '没有这条轨 → 404', j);
const lines = ['第一句 <b>粗</b>', '', '第二句\n第二行\n第三行\n第四行', '第二句\n第二行\n第三行', ''];
[s, j] = await call('?track=6', 'POST', JSON.stringify({ lines }));
ok(s === 200 && j.ok === 1 && j.n === 3, '条数对、有字 → 存下', j);
[s, j] = await call('?track=6', 'POST', JSON.stringify({ lines: ['别人的', '', '', '', ''] }));
ok(s === 200 && j.kept === 1, '已经有了：不覆盖（先到先得）', j);
[s, j] = await call('');
ok(j.tracks[0].have === 1, '列表：认过了', j.tracks);
const rec = await I.pgsLoad(env, (await I.osKeyOf(cx.identity)) + '-6');
ok(rec && rec.lines[0] === '第一句 粗' && rec.lines[2] === '第二句\n第二行\n第三行', '存的字去掉了尖括号、最多 3 行', rec && rec.lines);
const cues = I.pgsCues(idx, track, rec);
ok(cues.length === 2 && cues[0].s === 1 && cues[0].e === 3 && cues[1].s === 3.5 && cues[1].e === 9,
  '字幕：出现到下一个显示集；挨着的同一句接成一条（3.5 → 5 → 9）', cues);

// 主列表：认好字的图形字幕轨在内封那一档，简体中文默认；在线的英文那条还在、不默认
const pg = await I.pgsReady(cx, idx);
ok(pg.length === 1 && pg[0].label === '简体中文（粤语）' && pg[0].lang === 'zh-Hans', '主列表用：认好字的那几条', pg);
const fakeIdx = { ...idx, video: { codecs: 'hvc1.2.4.L150.90', dw: 1920, h: 1080, fps: 24, range: 'SDR' }, audio: [], muxed: -1,
  bw: { peak: 1, avg: 1 } };
const os = { rec: { lang: 'en', src: { language: 'en' } } };
let m = '';
try { m = I.hlsMaster(fakeIdx, [], env, os, pg); } catch (e) { m = 'ERR ' + e.message; }
const line = re => m.split('\n').find(l => l.startsWith('#EXT-X-MEDIA:TYPE=SUBTITLES') && re.test(l)) || '';
ok(/NAME="简体中文（粤语）"/.test(line(/g6\.m3u8/)) && /LANGUAGE="yue-Hans"/.test(line(/g6\.m3u8/)) && /DEFAULT=YES/.test(line(/g6\.m3u8/))
   && /DEFAULT=NO/.test(line(/o0\.m3u8/)), '主列表：「简体中文（粤语）」默认打开（LANGUAGE yue-Hans），在线英文不默认', m.split('\n').filter(l => /SUBTITLES/.test(l)));

// v25.16：系统菜单只按 LANGUAGE 起名字——粤语那几条标成 yue-Hans / yue-Hant，和国语的分得开；默认打开的还是轨道顺序里第一条简体
ok(I.pgsTag({ name: 'CHS（粤语）', lang: 'yue' }, 'zh-Hans') === 'yue-Hans' && I.pgsTag({ name: 'CHT（粤语）', lang: 'zh' }, 'zh-Hant') === 'yue-Hant'
   && I.pgsTag({ name: 'CHS（国语）', lang: 'zh' }, 'zh-Hans') === 'zh-Hans' && I.pgsTag({ name: 'ENG', lang: 'en' }, 'en') === 'en', '粤语的标 yue-Hans / yue-Hant，别的不变');
const five = [['CHS（粤语）', 'yue', 'zh-Hans'], ['CHS（国语）', 'zh', 'zh-Hans'], ['CHT（国语）', 'zh', 'zh-Hant'], ['CHT（粤语）', 'yue', 'zh-Hant'], ['ENG', 'en', 'en']]
  .map(([name, base, lang], i) => ({ num: 6 + i, lang, tag: I.pgsTag({ name, lang: base }, lang), label: I.pgsLabel({ name }, lang), forced: false }));
let m5 = '';
try { m5 = I.hlsMaster(fakeIdx, [], env, os, five); } catch (e) { m5 = 'ERR ' + e.message; }
const l5 = n => m5.split('\n').find(l => l.startsWith('#EXT-X-MEDIA:TYPE=SUBTITLES') && l.includes(`/g${n}.m3u8`)) || '';
ok(/LANGUAGE="yue-Hans"/.test(l5(6)) && /DEFAULT=YES/.test(l5(6)) && /LANGUAGE="zh-Hans"/.test(l5(7)) && /DEFAULT=NO/.test(l5(7))
   && /LANGUAGE="zh-Hant"/.test(l5(8)) && /LANGUAGE="yue-Hant"/.test(l5(9)) && /LANGUAGE="en"/.test(l5(10)) && /NAME="繁体中文（粤语）"/.test(l5(9)),
   '五条：各自的 LANGUAGE、名字照旧，CHS（粤语）默认打开', m5.split('\n').filter(l => /SUBTITLES/.test(l)));

console.log(fail ? `✗ 图形字幕：${pass} 项通过，${fail} 项失败` : `✓ 图形字幕 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
