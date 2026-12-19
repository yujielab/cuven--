// v25.17：OpenSubtitles 上所有语言的字幕（目录、有人选了才下载）、增强搜索、调用记录、后台诊断接口。
// 只用仓库里现成的 samples/still_hevc.mkv：node tests/os-cat.mjs
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import * as H from './harness.mjs';

let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 600) : ''); } };
const settle = async () => { while (H.pending.length) await Promise.all(H.pending.splice(0)); };
const S = f => path.join(H.SAMPLES, f);
const mh = f => {
  const b = fs.readFileSync(S(f));
  let h = BigInt(b.length);
  for (const part of [b.subarray(0, 65536), b.subarray(b.length - 65536)]) for (let i = 0; i < 65536; i += 8) h += part.readBigUInt64LE(i);
  return (h & 0xFFFFFFFFFFFFFFFFn).toString(16).padStart(16, '0');
};
const tc = t => { const ms = Math.round(t * 1000); const p = (v, n = 2) => String(v).padStart(n, '0'); return `${p(Math.floor(ms / 3600000))}:${p(Math.floor(ms / 60000) % 60)}:${p(Math.floor(ms / 1000) % 60)},${p(ms % 1000, 3)}`; };
// 样片 40 秒：字幕从 0.2 秒到 28.7 秒（最后一条要过片长的 40%，不然当成别的版本）
const srt = txt => Array.from({ length: 20 }, (_, i) => `${i + 1}\n${tc(0.2 + i * 1.5)} --> ${tc(0.5 + i * 1.5)}\n${txt(i)}\n`).join('\n');

/* R2 替身：get / put（带自定义元数据）/ list（前缀、游标、include）/ delete */
class MemR2 {
  constructor() { this.m = new Map(); }
  async put(key, value, opts = {}) { this.m.set(key, { body: String(value), meta: (opts && opts.customMetadata) || {} }); return {}; }
  async get(key) {
    const e = this.m.get(key);
    return e ? { body: e.body, json: async () => JSON.parse(e.body), text: async () => e.body, customMetadata: e.meta } : null;
  }
  async delete(key) { this.m.delete(key); }
  async list({ prefix = '', limit = 1000, cursor, include } = {}) {
    const keys = [...this.m.keys()].filter(k => k.startsWith(prefix)).sort();
    const start = cursor ? +cursor : 0, page = keys.slice(start, start + limit), more = start + limit < keys.length;
    return { objects: page.map(k => ({ key: k, size: this.m.get(k).body.length,
      customMetadata: include && include.includes('customMetadata') ? this.m.get(k).meta : undefined })),
      truncated: more, cursor: more ? String(start + limit) : undefined };
  }
}
const R2 = new MemR2();
H.env.FILE_CACHE = R2;
const KEY = 'test-key-abc123', USER = 'someuser1', PASS = 'secret-pass-xyz', ADM = 'adm_' + 'q'.repeat(40);
H.env.OPENSUBTITLES_API_KEY = KEY; H.env.OPENSUBTITLES_USERNAME = USER; H.env.OPENSUBTITLES_PASSWORD = PASS;
H.env.OS_ADMIN_TOKEN = ADM;
const exp = Math.floor(Date.now() / 1000) + 30 * 86400;
const cookie = `auth=${exp}.${crypto.createHmac('sha256', H.SECRET).update(`sess|${exp}`).digest('hex')}`;
const F = 'still_hevc.mkv', P = '/Movies/' + F, hash = mh(F);
const listAll = async () => (await (await H.call('/api/subs?path=' + encodeURIComponent(P), 'GET', { Cookie: cookie })).json()).subs || [];
const downloads = () => H.os.calls.filter(c => c.path === '/download').length;
const admin = (u, method = 'GET', body, tok = ADM) => H.worker.fetch(new Request('https://w.test' + u,
  { method, headers: { ...(tok ? { Authorization: 'Bearer ' + tok } : {}), ...(body ? { 'Content-Type': 'application/json' } : {}) }, body: body ? JSON.stringify(body) : undefined }), H.env, H.ctx);

// OpenSubtitles 上：哈希命中的简体（在线那条用它）、法语两条（哈希命中那条下载少）、德语、巴西葡语、西语（机翻）、日语（只译外语部分）、英语
H.os.perPage = 3;                                  // 逼它翻页
H.os.subs = [
  { id: 1, file_id: 101, language: 'zh-cn', moviehash: hash, downloads: 50, release: 'still' },
  { id: 2, file_id: 102, language: 'fr', moviehash: hash, query: 'still', downloads: 5, release: 'still.fr' },
  { id: 3, file_id: 103, language: 'fr', query: 'still', downloads: 900, release: 'other.release' },
  { id: 4, file_id: 104, language: 'de', query: 'still', downloads: 10 },
  { id: 5, file_id: 105, language: 'pt-br', query: 'still', downloads: 12 },
  { id: 6, file_id: 106, language: 'es', query: 'still', downloads: 8, mt: true },
  { id: 7, file_id: 107, language: 'ja', query: 'still', downloads: 3, fpo: true },
  { id: 8, file_id: 108, language: 'en', moviehash: hash, downloads: 100 },
];
H.os.files = {
  101: { text: srt(i => `第${i + 1}句简体中文，我们说话没问题`) }, 102: { text: srt(i => `Bonjour hash ${i + 1}`) },
  103: { text: srt(i => `Bonjour autre ${i + 1}`) }, 104: { text: srt(i => `Guten Tag ${i + 1}`) }, 105: { text: srt(i => `Olá ${i + 1}`) },
  106: { text: srt(i => `Hola ${i + 1}`) }, 108: { text: srt(i => `Hello ${i + 1}`) },
};

/* ── 语言、打分（单元） ── */
const I = await H.internals();
const li = c => I.osLangInfo(c);
ok(li('zh-cn').tag === 'zh-Hans' && li('zh-tw').tag === 'zh-Hant' && li('ze').name === '简英双语' && li('pt-br').tag === 'pt-BR'
  && li('ea').tag === 'es-419' && li('fr').name === '法语' && li('he').tag === 'he', 'OpenSubtitles 的语言代码 → BCP-47 和中文名',
  ['zh-cn', 'zh-tw', 'ze', 'pt-br', 'ea', 'fr', 'he'].map(li));
const ranked = I.osRankAll(H.os.subs.map(x => ({ id: String(x.id), attributes: { language: x.language, download_count: x.downloads,
  moviehash_match: !!x.moviehash, machine_translated: !!x.mt, foreign_parts_only: !!x.fpo, release: x.release || '',
  files: [{ file_id: x.file_id, file_name: 'x.srt' }] } })), { fps: 0 }, { tokens: new Set(['still']), season: null, year: '' });
ok(ranked[0].code === 'zh-cn' && ranked[1].code === 'en' && !ranked.some(x => x.code === 'ja')
  && ranked.find(x => x.code === 'fr').best[0].file === 102 && ranked.find(x => x.code === 'es').best[0].mt === true,
  '按语言分组：中文、英文在前；只译外语部分的不要；法语里哈希命中的排第一；机翻的标出来', ranked.map(x => [x.code, x.best[0].file]));

/* ── 打开详情页（直连列表 warm）：在线那条 + 目录 ── */
await (await H.call('/api/subs?warm=1&path=' + encodeURIComponent(P), 'GET', { Cookie: cookie })).text();
await settle();
const catSearches = H.os.calls.filter(c => c.path === '/subtitles' && !c.q.languages);
ok(catSearches.length >= 3 && catSearches.some(c => c.q.page === '2') && catSearches.some(c => c.q.moviehash === hash) && catSearches.some(c => c.q.query === 'still'),
  '目录：不限语言、按哈希和片名查、会翻页', catSearches.map(c => c.search));
const d0 = downloads();
ok(d0 === 1, '只给在线那条下载了 1 次（别的语言还没人选，不下载）', d0);
let subs = await listAll();
const online0 = subs.find(s => s.online && !/lang=/.test(s.url));
const extra = subs.filter(s => /[?&]lang=/.test(s.url));
ok(online0 && online0.srclang === 'zh-Hans', '在线那条是简体中文', online0);
ok(['en', 'fr', 'pt-BR', 'de', 'es'].every(t => extra.some(s => s.srclang === t)) && !extra.some(s => s.srclang === 'zh-Hans' || s.srclang === 'ja')
  && extra[0].srclang === 'en' && extra.find(s => s.srclang === 'fr').label === '法语-(智能)',
  '直连列表：别的语言每种一条（英文排前面、名字「法语-(智能)」），已经有的简体和只译外语部分的不列', extra.map(s => [s.srclang, s.label]));

/* ── 选了法语：第一次取时才下载，挑哈希命中的那条；第二次不再下载 ── */
const fr = extra.find(s => s.srclang === 'fr');
let t = await (await H.call(fr.url, 'GET', { Cookie: cookie })).text();
ok(/Bonjour hash/.test(t) && downloads() === d0 + 1, '法语：下载 1 次，用的是哈希命中的那条', { t: t.slice(0, 120), dl: downloads() - d0 });
await settle();
t = await (await H.call(fr.url, 'GET', { Cookie: cookie })).text();
ok(/Bonjour hash/.test(t) && downloads() === d0 + 1, '再取一次：不再下载', downloads() - d0);
ok(R2.m.has([...R2.m.keys()].find(k => /^opensubs\/cat\/v1\/[0-9a-f]+\/fr\.json$/.test(k)) || ''), '下载好的法语存进了 R2（所有设备共用）');

/* ── HLS 主列表：ol-<语言> 一条一种；分段第一次要时才下载 ── */
const master = async () => (await (await H.call(`/hls/${H.token(P)}/master.m3u8`)).text());
let m = await master();
const line = re => m.split('\n').find(l => l.startsWith('#EXT-X-MEDIA:TYPE=SUBTITLES') && re.test(l)) || '';
ok(/LANGUAGE="fr"/.test(line(/ol-fr\.m3u8/)) && /NAME="法语-\(智能\)"/.test(line(/ol-fr\.m3u8/)) && /DEFAULT=NO/.test(line(/ol-fr\.m3u8/))
  && /LANGUAGE="pt-BR"/.test(line(/ol-pt-br\.m3u8/)) && /DEFAULT=YES/.test(line(/o0\.m3u8/)) && !line(/ol-zh-cn/),
  '主列表：别的语言每种一条（不默认），在线那条照旧默认', m.split('\n').filter(l => /SUBTITLES/.test(l)));
const idh = /\n([^/\n]+)\/v\.m3u8/.exec(m)[1];
const d1 = downloads();
const pl = await (await H.call(`/hls/${H.token(P)}/${idh}/ol-de.m3u8`)).text();
ok(/ol-de\/0\.vtt/.test(pl), '德语的分段列表', pl.slice(0, 200));
const vtt = await (await H.call(`/hls/${H.token(P)}/${idh}/ol-de/0.vtt`)).text();
ok(/^WEBVTT/.test(vtt) && /Guten Tag/.test(vtt) && downloads() === d1 + 1, '德语分段：第一次要时下载 1 次，出字幕', { vtt: vtt.slice(0, 160), dl: downloads() - d1 });

/* ── 下载额度快用完：别的语言不再下载，列表里只留下载好的 ── */
await settle();
H.os.dlRemaining = 3;
t = await (await H.call(extra.find(s => s.srclang === 'pt-BR').url, 'GET', { Cookie: cookie })).text();
await settle();
const d2 = downloads();
t = await (await H.call(extra.find(s => s.srclang === 'es').url, 'GET', { Cookie: cookie })).text();
ok(!/Hola/.test(t) && downloads() === d2, '只剩 3 次：西语不下载（留给中文那条）', { t: t.slice(0, 60), dl: downloads() - d2 });
m = await master();
ok(/ol-fr\.m3u8/.test(m) && /ol-de\.m3u8/.test(m) && /ol-pt-br\.m3u8/.test(m) && !/ol-es\.m3u8/.test(m) && !/ol-en\.m3u8/.test(m),
  '额度快没了：主列表只列下载好的几种', m.split('\n').filter(l => /ol-/.test(l)).map(l => /ol-[^.]+/.exec(l)[0]));
H.os.dlRemaining = undefined;

/* ── 片子自带了英文：在线那条（英文）不再重复列，目录里的英文也不列 ── */
{
  const idx = { subs: [{ lang: 'en', name: 'English', forced: false, hi: false }], idh: 'h1', segs: [[0, 0, 0]], durs: [4], dur: 4,
    video: { codecs: 'hvc1.2.4.L150.90', dw: 1920, h: 1080, fps: 24, range: 'SDR' }, audio: [], muxed: -1, bw: { peak: 1, avg: 1 } };
  const cat = { status: 'ok', have: {}, langs: [{ code: 'en', tag: 'en', name: '英语' }, { code: 'fr', tag: 'fr', name: '法语' }] };
  const mm = I.hlsMaster(idx, [], H.env, { rec: { lang: 'en', src: { language: 'en' } }, need: {}, cat }, []);
  const subsL = mm.split('\n').filter(l => /TYPE=SUBTITLES/.test(l));
  ok(!subsL.some(l => /o0\.m3u8/.test(l)) && !subsL.some(l => /ol-en/.test(l)) && subsL.some(l => /ol-fr/.test(l)) && subsL.length === 2
    && /DEFAULT=YES/.test(subsL.find(l => /s0\.m3u8/.test(l)) || ''),
    '自带英文：在线英文和目录英文都不再列（系统菜单只按语言起名字），改成默认打开自带的英文；法语照列', subsL);
}

/* ── 后台诊断接口 ── */
ok((await admin('/api/admin/os/status', 'GET', null, null)).status === 401 && (await admin('/api/admin/os/status', 'GET', null, 'wrong-token-' + 'x'.repeat(30))).status === 401,
  '后台接口：不带 / 带错机密 → 401');
let r = await admin('/api/admin/os/status');
let j = await r.json();
ok(r.status === 200 && j.on === true && j.account === true && j.status && j.status.state && /^v25\.\d+$/.test(j.version), '状态', j);
await settle();
r = await admin('/api/admin/os/log?limit=100');
j = await r.json();
const ops = new Set(j.items.map(x => x.op));
ok(r.status === 200 && ['primary', 'catalog', 'lang', 'status'].every(o => ops.has(o)) && j.items.every(x => x.t && x.sum != null)
  && j.items.filter(x => x.op !== 'status').every(x => x.file === F), '调用记录：在线那条、目录、各语言下载、状态检测都有，按影片名可查', j.items.map(x => [x.op, x.file, x.sum]));
ok(j.items.length >= 2 && j.items[0].t >= j.items[j.items.length - 1].t, '新的在前', j.items.map(x => x.t));
const catItem = j.items.find(x => x.op === 'catalog');
r = await admin('/api/admin/os/log/item?id=' + catItem.id);
const one = await r.json();
ok(r.status === 200 && one.calls.some(c => /^\/subtitles\?/.test(c.p) && c.st === 200 && c.n != null) && one.calls.every(c => c.ms != null),
  '一次操作的每个请求：路径参数、状态、耗时、条数', one.calls);
r = await admin('/api/admin/os/log?errors=1');
ok((await r.json()).items.every(x => !x.ok), '只看出错的');
r = await admin('/api/admin/os/log?q=' + encodeURIComponent('still_hevc') + '&op=lang');
j = await r.json();
ok(j.items.length >= 3 && j.items.every(x => x.op === 'lang'), '按操作、影片名筛', j.items.map(x => [x.op, x.lang]));
// 记录里不能有机密、下载链接
const allLogs = [...R2.m].filter(([k]) => k.startsWith('oslog/')).map(([, v]) => v.body + JSON.stringify(v.meta)).join('\n');
ok(allLogs.length > 100 && ![KEY, PASS, USER, H.os.token, 'dl.os.mock'].some(x => allLogs.includes(x)), '调用记录里没有 API Key、账号、密码、token、下载链接');

r = await admin('/api/admin/os/file?path=' + encodeURIComponent(P));
j = await r.json();
ok(r.status === 200 && j.primary && j.primary.status === 'ok' && j.primary.lang === 'zh-Hans' && j.primary.cues > 0
  && j.catalog && j.catalog.status === 'ok' && j.catalog.searches.length >= 2 && j.catalog.langs.find(x => x.code === 'fr').have.st === 'ok'
  && !('cues' in (j.catalog.langs[0] || {})), '按片查：在线那条、目录（查法、各语言、哪些下载过）', { p: j.primary, c: j.catalog && j.catalog.langs.map(x => [x.code, x.have && x.have.st]) });
const dS = downloads();
r = await admin('/api/admin/os/search?query=still&languages=fr');
j = await r.json();
ok(r.status === 200 && j.total_count === 2 && j.items.every(x => x.language === 'fr') && j.langs[0].code === 'fr' && downloads() === dS,
  '手动搜索：只搜不下载', j);
r = await admin('/api/admin/os/search');
ok(r.status === 400, '手动搜索：什么都没给 → 400');
r = await admin('/api/admin/os/file/refresh', 'POST', { path: P });
j = await r.json();
ok(r.status === 200 && j.catalog && j.catalog.status === 'ok' && j.catalog.langs.find(x => x.code === 'fr').have, '重新查目录（下载过的记录留着）', j);
r = await admin('/api/admin/os/file/refresh', 'POST', { path: P });
ok(r.status === 429, '1 分钟内再查：429');
delete H.env.OS_ADMIN_TOKEN;
ok((await admin('/api/admin/os/status')).status === 404, '没配 OS_ADMIN_TOKEN：后台接口一律 404');

console.log(fail ? `✗ OpenSubtitles 所有语言：${pass} 项通过，${fail} 项失败` : `✓ OpenSubtitles 所有语言 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
